import AppKit
import Foundation
import GhosttyKit
import TempleTerminalAPI

/// One-per-process libghostty runtime.
///
/// Owns the global `ghostty_app_t` + its `ghostty_config_t`, pumps the tick loop
/// (driven by libghostty's `wakeup_cb`), and fans C callbacks (`action_cb`,
/// `close_surface_cb`) back out to the Swift `GhosttySurfaceView` that owns each
/// `ghostty_surface_t`.
///
/// Modeled on Ghostty's own `Ghostty.App` (macos/Sources/Ghostty, MIT) and the
/// cmux standalone embed (manaflow-ai/cmux, MIT); see docs/BUILDING-GHOSTTY.md.
///
/// libghostty is render-owning (ADR-003): a surface is handed a host `NSView`
/// and drives its own Metal render loop into it. The host only ticks and
/// forwards input; it never draws.
@MainActor
public final class GhosttyApp {
    static let logger = TempleTerminalLog.logger

    /// The process-wide runtime. Created on first access; there is exactly one.
    public static let shared = GhosttyApp()

    /// Appearance used to seed the runtime's config on first access. The
    /// factory sets this before creating the first surface so the terminal is
    /// born matching the app theme (UX "Theme").
    public static var initialAppearance: TerminalAppearance = .default

    /// Where the generated `ghostty.conf` is written. The app's factory sets
    /// it to Temple's state directory (`TEMPLE_STATE_DIR`, or Application
    /// Support/Temple) before the first access; anything that does not say
    /// (tests, terminal-demo) gets a directory of its own under /tmp, so it
    /// never rewrites the installed app's file.
    public static var configDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        .appendingPathComponent("temple-ghostty-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)

    /// The generated config file, in `configDirectory`.
    static var configFileURL: URL { configDirectory.appendingPathComponent("ghostty.conf") }

    public enum Readiness {
        case loading, ready, error
    }

    public private(set) var readiness: Readiness = .loading

    /// The libghostty app handle. `nil` until ready / after shutdown.
    private(set) var app: ghostty_app_t?
    private var config: ghostty_config_t?
    /// What the runtime config was last built from. `update(appearance:)` is
    /// called once per open surface on every appearance change; only the first
    /// call may rebuild (a file write + `ghostty_app_update_config`, which every
    /// surface then re-derives from).
    private var appliedAppearance: TerminalAppearance?

    /// Routes surface-targeted C callbacks back to the owning view.
    /// Keyed by the raw `ghostty_surface_t` pointer.
    private var surfaces: [OpaquePointer: Weak<GhosttySurfaceView>] = [:]

    private init() {
        // libghostty requires a one-time global init before any config/app.
        if ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv) != GHOSTTY_SUCCESS {
            Self.logger.critical("ghostty_init failed")
            readiness = .error
            return
        }

        // Build a clean embedded configuration owned by Temple. We deliberately
        // skip the user's standalone Ghostty config (default/recursive files)
        // and CLI args — Temple's embedded terminal must match Temple's theme
        // (UX "Theme"), not the user's terminal emulator.
        guard let cfg = Self.makeConfig(appearance: Self.initialAppearance) else {
            Self.logger.critical("ghostty config creation failed")
            readiness = .error
            return
        }
        self.config = cfg

        var runtime = ghostty_runtime_config_s(
            userdata: Unmanaged.passUnretained(self).toOpaque(),
            supports_selection_clipboard: false,
            wakeup_cb: { ud in GhosttyApp.onWakeup(ud) },
            action_cb: { app, target, action in GhosttyApp.onAction(app, target: target, action: action) },
            read_clipboard_cb: { ud, loc, state, mimes, mimesLen, list in
                GhosttyApp.onReadClipboard(ud, location: loc, state: state, mimes: mimes, mimesLen: mimesLen, list: list) },
            confirm_read_clipboard_cb: { ud, confirm, state, req in
                GhosttyApp.onConfirmReadClipboard(ud, confirm: confirm, state: state, request: req) },
            write_clipboard_cb: { ud, loc, content, len, confirm in GhosttyApp.onWriteClipboard(ud, location: loc, content: content, len: len, confirm: confirm) },
            close_surface_cb: { ud, processAlive in GhosttyApp.onCloseSurface(ud, processAlive: processAlive) }
        )

        guard let app = ghostty_app_new(&runtime, cfg) else {
            Self.logger.critical("ghostty_app_new failed")
            readiness = .error
            return
        }
        self.app = app
        ghostty_app_set_focus(app, true)
        readiness = .ready
        Self.logger.info("libghostty runtime ready")
    }

    // MARK: Configuration (theme + font follow the app, U9/U10)

    /// Rebuild the config for a new appearance and push it to the runtime —
    /// all live surfaces re-derive their config (font size, theme pair).
    /// The light/dark palette itself is resolved per surface via
    /// `ghostty_surface_set_color_scheme`.
    public func update(appearance: TerminalAppearance) {
        guard let app, appearance != appliedAppearance,
              let cfg = Self.makeConfig(appearance: appearance) else { return }
        appliedAppearance = appearance
        ghostty_app_update_config(app, cfg)
        ghostty_app_set_color_scheme(
            app,
            appearance.colorScheme == .dark ? GHOSTTY_COLOR_SCHEME_DARK : GHOSTTY_COLOR_SCHEME_LIGHT)
        if let old = config { ghostty_config_free(old) }
        config = cfg
    }

    private static func makeConfig(appearance: TerminalAppearance) -> ghostty_config_t? {
        guard let cfg = ghostty_config_new() else { return nil }
        if let path = writeConfigFile(appearance: appearance) {
            path.withCString { ghostty_config_load_file(cfg, $0) }
        }
        ghostty_config_finalize(cfg)
        return cfg
    }

    /// libghostty only loads config from files, so persist Temple's generated
    /// config alongside its other app state.
    private static func writeConfigFile(appearance: TerminalAppearance) -> String? {
        var lines = [
            "# Generated by Temple — rewritten on every launch/theme change; do not edit.",
            // The RESOLVED theme is baked in (not a light:/dark: conditional
            // pair — libghostty's conditional resolution at surface creation
            // proved unreliable in the embed; a dark app got a light
            // terminal). Theme switches rebuild this config and push it via
            // ghostty_app_update_config.
            "theme = \(appearance.colorScheme == .dark ? "Adwaita Dark" : "Adwaita")",
            "font-size = \(Int(appearance.fontSize.rounded()))",
            "window-padding-x = 8",
            "window-padding-y = 6",
            // Every hovered link is reported, printed URLs as well as embedded
            // ones: a ⌘-click over a program that has the mouse is opened from
            // that report (GhosttySurfaceView). libghostty's default, pinned.
            "link-previews = true",
            // Temple owns process lifecycle (ADR-010); no ghostty-side prompts.
            "confirm-close-surface = false",
            // OSC 52 writes reach the Mac clipboard without asking: a session
            // on a host copies through tmux's `set-clipboard on` this way
            // (docs/designs/remote-ssh.md section 4). libghostty's default,
            // pinned so it cannot drift. A program's read is another matter:
            // it reaches `onConfirmReadClipboard`, which denies it.
            "clipboard-write = allow",
            // The left ⌥ is Meta, so the agents' ⌥ shortcuts arrive (Claude
            // Code's ⌥P model picker, Codex's ⌥R, ⌥B/⌥F word moves); the
            // right ⌥ still types ⌥-characters, which non-US layouts need
            // (# is ⌥3 on a UK keyboard). Takes effect through
            // `GhosttySurfaceView.keyDown`'s translation step (ADR-037).
            "macos-option-as-alt = left",
            // Selecting text copies it to the Mac clipboard, as every Temple
            // through v0.16 did: there, libghostty's macOS default (`true`)
            // fell back to the standard clipboard, since Temple has no
            // selection clipboard. Ghostty 1.4 made the macOS default `none`;
            // pinned so the upgrade changes nothing a person relies on.
            "copy-on-select = clipboard",
            // libghostty's default selects the word under a right-click for
            // the app's menu. Temple has no menu there, and a selection is
            // copied (above), so the click only replaced the clipboard
            // (ADR-066). A program that has the mouse still gets the click.
            "right-click-action = ignore",
        ]
        if let family = appearance.fontFamily, !family.isEmpty {
            lines.append("font-family = \(family)")
        }
        do {
            let url = configFileURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            return url.path
        } catch {
            logger.error("failed to write ghostty config: \(String(describing: error))")
            return nil
        }
    }

    /// Free the runtime. After this the app must not be used. Idempotent.
    public func shutdown() {
        surfaces.removeAll()
        // A free held for the end of a tick must not outlive the app it
        // belongs to; nothing can be spawned after this, so no drain is needed.
        for entry in pendingReleases { freeSurface(entry.surface) }
        pendingReleases.removeAll()
        pendingSpawns.removeAll()
        if let app {
            ghostty_app_free(app)
            self.app = nil
        }
        if let config {
            ghostty_config_free(config)
            self.config = nil
        }
        readiness = .loading
    }

    // MARK: Tick loop

    /// True while libghostty's mailbox is draining (inside `ghostty_app_tick`,
    /// or the drain that follows a free). Its callbacks — child exited, close
    /// surface, set title — run on that stack, and so does everything the host
    /// does in response, including closing tabs and spawning their neighbours.
    private(set) var isTicking = false
    /// Surfaces whose free is waiting for the current drain to end, each with
    /// the object libghostty will still call back into until then (the view
    /// its `userdata` points at: close-surface and clipboard callbacks reach it
    /// directly, not through the registry).
    private var pendingReleases: [(surface: ghostty_surface_t, owner: AnyObject?)] = []
    /// Surface creations requested while draining; run once every freed
    /// address has had its leftover messages dropped.
    private var pendingSpawns: [(Bool) -> Void] = []
    /// What creates a native surface. Test seam; production calls libghostty.
    /// The config is passed by value: the struct only carries pointers the
    /// caller keeps alive for the call, and handing `&cfg` through a
    /// closure-typed property did not deliver the same bytes (measured — the
    /// surface came back nil until the call was made on a local copy).
    var newSurface: (ghostty_app_t, ghostty_surface_config_s) -> ghostty_surface_t? = { app, cfg in
        var cfg = cfg
        return ghostty_surface_new(app, &cfg)
    }
    /// What "free" and "drain" do. Test seams; production frees and ticks.
    var freeSurface: (ghostty_surface_t) -> Void = { ghostty_surface_free($0) }
    lazy var drainMailbox: () -> Void = { [weak self] in
        guard let self, let app = self.app else { return }
        ghostty_app_tick(app)
    }

    /// Pump libghostty. Called on the main thread in response to `wakeup_cb`.
    func tick() {
        guard !isTicking else { return }   // the drain itself no-ops without an app
        runTick(drainMailbox)
    }

    /// Run `body` as a tick: surfaces released inside it are held until it
    /// returns, then freed and drained; creations requested inside it run
    /// after that. All before this returns.
    func runTick(_ body: () -> Void) {
        isTicking = true
        body()
        isTicking = false
        flushReleases()
    }

    /// Free a surface without letting its queued messages reach a successor.
    ///
    /// libghostty queues surface messages (a title, say) tagged with the raw
    /// surface pointer and validates them on drain by pointer equality against
    /// the live list. A message queued by surface A, drained after A was freed
    /// and B allocated at the same address, is delivered to B. The sequence
    /// that made it happen here: a child-exited callback (inside a tick) closes
    /// the tab, which frees A and selects a neighbour, which spawns B — all
    /// before the drain reaches A's message.
    ///
    /// Three rules close the window, together (ADR-021):
    /// - A free never happens inside a drain: while A is alive its address
    ///   cannot be reused.
    /// - Every free is followed by a drain. Once `ghostty_surface_free`
    ///   returns, A's IO thread is joined and can queue nothing more, so the
    ///   drain finds A gone from the live list and drops what was left.
    /// - Nothing is created while a drain is on the stack (`spawn`): the
    ///   drain's own callbacks close tabs and spawn neighbours, and a spawn in
    ///   there could take A's address before A's leftovers were popped.
    ///
    /// `owner` is retained until the free: libghostty calls back into it
    /// through the surface's userdata until the surface is gone.
    func release(_ surface: ghostty_surface_t, keeping owner: AnyObject?) {
        pendingReleases.append((surface, owner))
        if !isTicking { flushReleases() }
    }

    /// Create a surface now, or once the current drain has finished and every
    /// release it triggered has been freed and drained. `create` is told which
    /// happened: a failure now can be thrown to the caller, a failure later
    /// has no caller left and must be reported another way. Returns whether
    /// it ran now.
    @discardableResult
    func spawn(_ create: @escaping (_ deferred: Bool) -> Void) -> Bool {
        if isTicking {
            pendingSpawns.append(create)
            return false
        }
        create(false)
        return true
    }

    private func flushReleases() {
        guard !isTicking else { return }
        while !pendingReleases.isEmpty {
            let batch = pendingReleases
            pendingReleases.removeAll()
            for entry in batch { freeSurface(entry.surface) }
            // The drain's own callbacks may release more; the loop picks
            // those up, and each round frees before it drains.
            isTicking = true
            drainMailbox()
            isTicking = false
        }
        // Only now may anything be created: every freed address has had its
        // leftovers dropped, and the owners above are released with `batch`.
        let spawns = pendingSpawns
        pendingSpawns.removeAll()
        for create in spawns { create(true) }
    }

    func setFocus(_ focused: Bool) {
        guard let app else { return }
        ghostty_app_set_focus(app, focused)
    }

    // MARK: Surface registry

    func register(_ view: GhosttySurfaceView, for surface: ghostty_surface_t) {
        surfaces[OpaquePointer(surface)] = Weak(view)
    }

    func unregister(surface: ghostty_surface_t) {
        surfaces.removeValue(forKey: OpaquePointer(surface))
    }

    private func view(for surface: ghostty_surface_t?) -> GhosttySurfaceView? {
        guard let surface else { return nil }
        return surfaces[OpaquePointer(surface)]?.value
    }

    // MARK: C trampolines
    //
    // These are C function pointers and cannot capture context. libghostty
    // invokes `action_cb` / `close_surface_cb` synchronously from within
    // `ghostty_app_tick`, which we only ever call on the main thread, so it is
    // safe to assume main-actor isolation. `wakeup_cb` may fire from an IO
    // thread, so it only schedules a tick.

    private static func onWakeup(_ userdata: UnsafeMutableRawPointer?) {
        DispatchQueue.main.async {
            GhosttyApp.shared.tick()
        }
    }

    private static func onAction(
        _ app: ghostty_app_t?,
        target: ghostty_target_s,
        action: ghostty_action_s
    ) -> Bool {
        MainActor.assumeIsolated {
            GhosttyApp.shared.handle(target: target, action: action)
        }
    }

    private static func onCloseSurface(_ userdata: UnsafeMutableRawPointer?, processAlive: Bool) {
        // `userdata` is the per-surface userdata we set in the surface config:
        // an unretained pointer to the owning GhosttySurfaceView.
        guard let userdata else { return }
        MainActor.assumeIsolated {
            let view = Unmanaged<GhosttySurfaceView>.fromOpaque(userdata).takeUnretainedValue()
            view.handleCloseRequest(processAlive: processAlive)
        }
    }

    // Clipboard: minimal, functional implementations. Each callback receives the
    // per-surface userdata (an unretained pointer to the owning view).
    private static func surfaceView(from userdata: UnsafeMutableRawPointer?) -> GhosttySurfaceView? {
        guard let userdata else { return nil }
        return Unmanaged<GhosttySurfaceView>.fromOpaque(userdata).takeUnretainedValue()
    }

    /// A read of the clipboard: the person's paste, or (through
    /// `confirm_read_clipboard_cb`) a program's. Temple serves plain text
    /// only, the one representation it ever hands over.
    private static func onReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        state: UnsafeMutableRawPointer?,
        mimes: UnsafePointer<UnsafePointer<CChar>?>?,
        mimesLen: Int,
        list: Bool
    ) -> ghostty_clipboard_read_result_e {
        var wantsText = false
        if let mimes {
            for i in 0..<mimesLen where mimes[i].map({ GhosttySurfaceView.isTextMime(String(cString: $0)) }) == true {
                wantsText = true
            }
        }
        return MainActor.assumeIsolated {
            guard location == GHOSTTY_CLIPBOARD_STANDARD,
                  let view = surfaceView(from: userdata), view.surface != nil else { return GHOSTTY_CLIPBOARD_READ_UNSUPPORTED }
            guard wantsText || list else { return GHOSTTY_CLIPBOARD_READ_UNAVAILABLE }
            // The person's ⌘V of a file, or of an image with no text: handed
            // over as files (copied first on a tab on another machine). This
            // request is answered at once with nothing, and as handled, so
            // the key is not passed on to the program as well (a paste
            // binding that went unperformed would be, under kitty's
            // keyboard protocol). Not for a listing (kitty's paste mode
            // asks what the clipboard holds): the program would get a paste
            // event and the path typed as well.
            if !list, view.isHandlingKey,
               let pasted = GhosttySurfaceView.pasted(from: GhosttySurfaceView.clipboard()) {
                view.deliverClipboard("", state: state, confirmed: false)
                switch pasted {
                case .files(let files): view.handOff(files)
                case .imageNotSaved(let error): view.reportImageNotSaved(error)
                }
                return GHOSTTY_CLIPBOARD_READ_STARTED
            }
            // Answered even when there is no text: an empty paste is nothing
            // to libghostty, and a program's read still reaches the confirm
            // step, so its denial is the empty reply OSC 52 expects instead
            // of no reply at all. A listing names text only if there is some.
            let str = GhosttySurfaceView.clipboard().string(forType: .string) ?? ""
            view.deliverClipboard(str, state: state, confirmed: false, listing: list, hasText: !str.isEmpty)
            return GHOSTTY_CLIPBOARD_READ_STARTED
        }
    }

    /// A read libghostty wants confirmed. The person's own paste (one that
    /// paste protection stopped, say a multi-line one into a shell) is
    /// confirmed: they pressed ⌘V, and Temple has no prompt to ask again.
    /// A program's read (OSC 52, kitty's clipboard protocol) is denied:
    /// confirming it would hand the Mac's clipboard to whatever runs in the
    /// tab, or to any output it prints, without asking anyone.
    /// Only the person's own paste is confirmed; every program read
    /// (OSC 52, kitty, a listing of what the clipboard holds) is denied.
    static func confirmsRead(_ request: ghostty_clipboard_request_e) -> Bool {
        request == GHOSTTY_CLIPBOARD_REQUEST_PASTE
    }

    private static func onConfirmReadClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        confirm: UnsafePointer<ghostty_clipboard_confirm_s>?,
        state: UnsafeMutableRawPointer?,
        request: ghostty_clipboard_request_e
    ) {
        let text: String? = confirm.flatMap { pointer in
            let c = pointer.pointee
            guard let contents = c.contents else { return nil }
            for i in 0..<c.contents_len {
                let content = contents[i]
                guard let mime = content.mime, GhosttySurfaceView.isTextMime(String(cString: mime)) else { continue }
                guard content.len > 0, let data = content.data else { return "" }
                return String(decoding: Data(bytes: data, count: content.len), as: UTF8.self)
            }
            return nil
        }
        MainActor.assumeIsolated {
            guard let view = surfaceView(from: userdata) else { return }
            if confirmsRead(request), let text {
                view.deliverClipboard(text, state: state, confirmed: true)
            } else {
                view.denyClipboard(state: state)
            }
        }
    }

    private static func onWriteClipboard(
        _ userdata: UnsafeMutableRawPointer?,
        location: ghostty_clipboard_e,
        content: UnsafePointer<ghostty_clipboard_content_s>?,
        len: Int,
        confirm: Bool
    ) {
        // The text representation, by its length (the data is binary-safe
        // and not NUL-terminated).
        guard let content, len > 0,
              let text = (0..<len).lazy.map({ content[$0] }).first(where: {
                  $0.mime.map { GhosttySurfaceView.isTextMime(String(cString: $0)) } == true
              }),
              let data = text.data else { return }
        let value = String(decoding: Data(bytes: data, count: text.len), as: UTF8.self)
        MainActor.assumeIsolated {
            let pb = GhosttySurfaceView.clipboard()
            pb.clearContents()
            pb.setString(value, forType: .string)
        }
    }

    // MARK: Action dispatch

    private func handle(target: ghostty_target_s, action: ghostty_action_s) -> Bool {
        switch target.tag {
        case GHOSTTY_TARGET_SURFACE:
            return handleSurface(target.target.surface, action: action)
        default:
            // App-level actions (new window/tab, quit, …) are the host UI's job;
            // Track T does not drive window management.
            return false
        }
    }

    private func handleSurface(_ surface: ghostty_surface_t?, action: ghostty_action_s) -> Bool {
        guard let view = view(for: surface) else { return false }
        switch action.tag {
        case GHOSTTY_ACTION_SET_TITLE:
            if let cstr = action.action.set_title.title {
                view.handleTitle(String(cString: cstr))
            }
            return true

        case GHOSTTY_ACTION_PWD:
            view.handlePwd(action.action.pwd.pwd.map { String(cString: $0) } ?? "")
            return true

        case GHOSTTY_ACTION_RING_BELL:
            view.handleBell()
            return true

        case GHOSTTY_ACTION_DESKTOP_NOTIFICATION:
            let n = action.action.desktop_notification
            let title = n.title.map { String(cString: $0) } ?? ""
            let body = n.body.map { String(cString: $0) } ?? ""
            view.handleNotification(title: title, body: body)
            return true

        case GHOSTTY_ACTION_PROGRAM_STATUS:
            guard let report = Self.programStatus(action.action.program_status) else { return false }
            view.handleProgramStatus(report)
            return true

        case GHOSTTY_ACTION_SHOW_CHILD_EXITED:
            view.handleChildExited(code: Int32(bitPattern: action.action.child_exited.exit_code))
            return true

        // A clicked link. On macOS libghostty never opens one itself: declined
        // here, the click does nothing (ADR-065). The other kinds are files
        // libghostty wrote (its config, a screen dump), which it opens.
        case GHOSTTY_ACTION_OPEN_URL:
            let open = action.action.open_url
            guard open.kind == GHOSTTY_ACTION_OPEN_URL_KIND_OSC8 || open.kind == GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN
            else { return false }
            view.handleLink(Self.string(open.url, Int(open.len)))
            return true

        case GHOSTTY_ACTION_MOUSE_OVER_LINK:
            let link = action.action.mouse_over_link
            view.handleHoveredLink(Self.string(link.url, link.len))
            return true

        case GHOSTTY_ACTION_MOUSE_SHAPE:
            view.handleMouseShape(action.action.mouse_shape)
            return true

        // Find in terminal. libghostty does the matching; these tell the host
        // what to show. A negative count means "none" (Ghostty.App does the same).
        case GHOSTTY_ACTION_START_SEARCH:
            view.handleSearchStarted(needle: action.action.start_search.needle.map { String(cString: $0) })
            return true

        case GHOSTTY_ACTION_END_SEARCH:
            view.handleSearchEnded()
            return true

        case GHOSTTY_ACTION_SEARCH_TOTAL:
            let total = action.action.search_total.total
            view.handleSearchTotal(total >= 0 ? Int(total) : nil)
            return true

        case GHOSTTY_ACTION_SEARCH_SELECTED:
            let selected = action.action.search_selected.selected
            view.handleSearchSelected(selected >= 0 ? Int(selected) : nil)
            return true

        default:
            return false
        }
    }
}

extension GhosttyApp {
    /// A copy of `length` bytes libghostty lends for the callback's duration.
    static func string(_ bytes: UnsafePointer<CChar>?, _ length: Int) -> String {
        guard let bytes, length > 0 else { return "" }
        return String(decoding: UnsafeRawBufferPointer(start: bytes, count: length), as: UTF8.self)
    }

    /// A program status action as Temple's report. The text pointers are
    /// valid only during the callback, so everything is copied here.
    static func programStatus(_ c: ghostty_action_program_status_s) -> ProgramStatusReport? {
        let state: ProgramStatusReport.State
        switch c.state {
        case GHOSTTY_PROGRAM_STATUS_IDLE: state = .idle
        case GHOSTTY_PROGRAM_STATUS_WORKING: state = .working
        case GHOSTTY_PROGRAM_STATUS_DONE: state = .done
        case GHOSTTY_PROGRAM_STATUS_BLOCKED: state = .blocked
        case GHOSTTY_PROGRAM_STATUS_ERROR: state = .error
        case GHOSTTY_PROGRAM_STATUS_CLEAR: state = .clear
        default: return nil
        }
        let kind: ProgramStatusReport.Kind?
        switch c.kind {
        case GHOSTTY_PROGRAM_STATUS_KIND_PERMISSION: kind = .permission
        case GHOSTTY_PROGRAM_STATUS_KIND_QUESTION: kind = .question
        case GHOSTTY_PROGRAM_STATUS_KIND_AUTH: kind = .auth
        default: kind = nil
        }
        func text(_ p: UnsafePointer<CChar>?) -> String? {
            guard let p else { return nil }
            let s = String(cString: p)
            return s.isEmpty ? nil : s
        }
        let t = c.text?.pointee
        return ProgramStatusReport(
            state: state, kind: kind, progress: c.progress >= 0 ? Int(c.progress) : nil,
            id: text(t?.id) ?? "", app: text(t?.app), title: text(t?.title), message: text(t?.message))
    }
}

/// Weak wrapper for the surface registry.
final class Weak<T: AnyObject> {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
