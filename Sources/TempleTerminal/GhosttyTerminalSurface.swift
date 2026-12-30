import AppKit
import Foundation
import GhosttyKit
import TempleTerminalAPI

/// Production `TerminalSurface` backed by libghostty (ADR-003).
///
/// Adapts `GhosttySurfaceView` + the `GhosttyApp` runtime to the
/// `TempleTerminalAPI` protocol. This is the fuse: swapping
/// `StubTerminalSurfaceFactory` for `GhosttyTerminalSurfaceFactory` in the app is
/// a one-line change (see `GhosttyTerminalSurfaceFactory`).
@MainActor
public final class GhosttyTerminalSurface: TerminalSurface {
    private let ghosttyView: GhosttySurfaceView
    private var appearance: TerminalAppearance

    public var view: NSView { ghosttyView }
    public weak var delegate: TerminalSurfaceDelegate?

    public private(set) var processState: TerminalProcessState = .notStarted {
        didSet {
            guard processState != oldValue else { return }
            delegate?.surface(self, didChangeState: processState)
        }
    }

    public init(app: GhosttyApp? = nil, appearance: TerminalAppearance = .default) {
        self.appearance = appearance
        self.ghosttyView = GhosttySurfaceView(app: app ?? .shared, appearance: appearance)
        wireCallbacks()
    }

    private func wireCallbacks() {
        ghosttyView.onTitle = { [weak self] title in
            guard let self else { return }
            self.delegate?.surface(self, didUpdateTitle: title)
        }
        ghosttyView.onStandInTitle = { [weak self] title in
            guard let self else { return }
            self.delegate?.surface(self, didUpdateStandInTitle: title)
        }
        ghosttyView.onBell = { [weak self] in
            guard let self else { return }
            self.delegate?.surfaceDidRing(self)
        }
        ghosttyView.onNotification = { [weak self] title, body in
            guard let self else { return }
            self.delegate?.surface(self, didPostNotification: title, body: body)
        }
        ghosttyView.onProgramStatus = { [weak self] report in
            guard let self else { return }
            self.delegate?.surface(self, didReportProgramStatus: report)
        }
        ghosttyView.onSubmitInput = { [weak self] in
            guard let self else { return }
            self.delegate?.surfaceDidSubmitInput(self)
        }
        ghosttyView.onInput = { [weak self] in
            guard let self else { return }
            self.delegate?.surfaceDidReceiveInput(self)
        }
        ghosttyView.onSuspendKey = { [weak self] in
            guard let self else { return }
            self.delegate?.surfaceDidReceiveSuspendKey(self)
        }
        ghosttyView.onFiles = { [weak self] files in
            guard let self else { return nil }
            guard let delegate = self.delegate else { return files.map(\.path) }
            return await delegate.surface(self, pathsToType: files)
        }
        ghosttyView.onImageNotSaved = { [weak self] error in
            guard let self else { return }
            self.delegate?.surface(self, couldNotSaveImage: error)
        }
        ghosttyView.onLink = { [weak self] link in
            guard let self else { return }
            self.delegate?.surface(self, didClickLink: link)
        }
        ghosttyView.onChildExited = { [weak self] code in
            self?.markExited(status: code)
        }
        ghosttyView.onCloseRequest = { [weak self] _ in
            // libghostty wants the surface closed (process gone, or an in-terminal
            // close). A Temple session tab is 1:1 with a live agent (ADR-010), so
            // either way the surface's lifecycle is over: report exit.
            self?.markExited(status: 0)
        }
        ghosttyView.onSearchStarted = { [weak self] needle in
            guard let self else { return }
            self.delegate?.surface(self, didStartSearch: needle)
        }
        ghosttyView.onSearchEnded = { [weak self] in
            guard let self else { return }
            self.delegate?.surfaceDidEndSearch(self)
        }
        ghosttyView.onSearchTotal = { [weak self] total in
            guard let self else { return }
            self.delegate?.surface(self, didUpdateSearchTotal: total)
        }
        ghosttyView.onSearchSelected = { [weak self] selected in
            guard let self else { return }
            self.delegate?.surface(self, didUpdateSearchSelected: selected)
        }
    }

    private func markExited(status: Int32) {
        if case .exited = processState { return }
        processState = .exited(status: status)
    }

    // MARK: TerminalSurface

    public func start(_ command: TerminalCommand) throws {
        guard case .notStarted = processState else { return }
        let commandLine = Self.shellCommand(from: command.argv)
        try ghosttyView.startSurface(
            command: commandLine,
            workingDirectory: command.cwd.isEmpty ? nil : command.cwd,
            env: command.env)
        // libghostty owns the PTY and does not expose the child pid, so we report
        // a placeholder pid. Exit is detected via the child-exit / close callbacks.
        processState = .running(pid: 0)
    }

    public func release() {
        ghosttyView.closeSurface()
    }

    public func focus() {
        // Deferred + retried on mount: a surface spawned by this very click is not
        // in a window yet, and AppKit hands the responder to whatever was clicked
        // after we return. See GhosttySurfaceView.requestFocus().
        ghosttyView.requestFocus()
    }

    public func apply(_ appearance: TerminalAppearance) {
        self.appearance = appearance
        // Runtime-wide config (font size/family, theme pair) + per-surface
        // light/dark resolution. Idempotent across surfaces.
        GhosttyApp.shared.update(appearance: appearance)
        ghosttyView.apply(appearance)
    }

    /// Polite exit: ask libghostty to close the surface, which closes the PTY and
    /// signals the child (SIGHUP) so it can flush its session file and exit
    /// (ADR-010). libghostty's C API does not expose the child pid, so a direct
    /// SIGTERM is not available; PTY close is the graceful equivalent.
    public func requestGracefulExit() {
        guard case .running = processState, let surface = ghosttyView.surface else { return }
        ghostty_surface_request_close(surface)
    }

    /// Escalation: tear the surface down immediately. Freeing the surface closes
    /// the PTY and reaps the child. (True SIGKILL-by-pid is not exposed by
    /// libghostty; surface teardown is the forceful path.)
    public func terminate() {
        ghosttyView.closeSurface()
        if case .running = processState {
            processState = .exited(status: SIGKILL)
        } else if case .notStarted = processState {
            processState = .exited(status: SIGKILL)
        }
    }

    // MARK: Search

    /// `search:<needle>` — libghostty's own binding syntax. The needle rides in
    /// the action string verbatim: the parser takes everything after the colon,
    /// so spaces and punctuation search as typed.
    public func search(_ needle: String) {
        ghosttyView.performBindingAction("search:\(needle)")
    }

    public func navigateSearch(_ direction: TerminalSearchDirection) {
        ghosttyView.performBindingAction(
            direction == .next ? "navigate_search:next" : "navigate_search:previous")
    }

    public func endSearch() {
        ghosttyView.performBindingAction("end_search")
    }

    public func typeMessage(_ text: String, stillWanted: @escaping @MainActor (TypingStep) -> Bool) async -> TypedMessage {
        await ghosttyView.typeMessage(text, stillWanted: stillWanted)
    }

    public func holdResizeForAnimation() {
        ghosttyView.holdResizeForAnimation()
    }

    public func visibleLines() -> [String] {
        guard let surface = ghosttyView.surface else { return [] }
        let selection = ghostty_selection_s(
            top_left: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_TOP_LEFT, x: 0, y: 0),
            bottom_right: ghostty_point_s(tag: GHOSTTY_POINT_VIEWPORT, coord: GHOSTTY_POINT_COORD_BOTTOM_RIGHT, x: 0, y: 0),
            rectangle: true
        )
        var out = ghostty_text_s()
        guard ghostty_surface_read_text(surface, selection, &out) else { return [] }
        defer { ghostty_surface_free_text(surface, &out) }
        guard let ptr = out.text, out.text_len > 0 else { return [] }
        let bytes = UnsafeBufferPointer(
            start: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self),
            count: Int(out.text_len)
        )
        return Self.screenLines(String(decoding: bytes, as: UTF8.self))
    }

    /// The screen's text as lines: blank ones dropped, and the spaces a
    /// terminal UI pads a row with trimmed from the end (indentation kept).
    nonisolated static func screenLines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            var end = line.endIndex
            while end > line.startIndex, line[line.index(before: end)].isWhitespace {
                end = line.index(before: end)
            }
            return end == line.startIndex ? nil : String(line[..<end])
        }
    }

    /// Build a shell command line from argv, quoting each element so paths with
    /// spaces and other metacharacters survive libghostty's shell parsing.
    nonisolated static func shellCommand(from argv: [String]) -> String? {
        ShellQuoting.commandLine(argv)
    }
}

/// Drop-in `TerminalSurfaceFactory` for the fuse. See `GhosttyTerminalSurface`.
public struct GhosttyTerminalSurfaceFactory: TerminalSurfaceFactory {
    /// `configDirectory`: where the runtime's generated `ghostty.conf` goes —
    /// the app passes its state directory, so `TEMPLE_STATE_DIR` covers it.
    /// Required, so neither entry point can forget it (AGENTS.md).
    public init(configDirectory: URL) {
        GhosttyApp.configDirectory = configDirectory
    }
    public func makeSurface(appearance: TerminalAppearance) -> TerminalSurface {
        // Seed the runtime config before the first `GhosttyApp.shared` access
        // so the first surface is born matching the app theme.
        GhosttyApp.initialAppearance = appearance
        return GhosttyTerminalSurface(appearance: appearance)
    }
}
