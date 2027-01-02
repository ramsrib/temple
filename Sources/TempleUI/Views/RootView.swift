import SwiftUI

/// The window content: native split (sidebar + main), plus the ⌘K palette
/// overlay, keyboard handling, and live theme.
public struct RootView: View {
    @EnvironmentObject var model: AppModel

    public init() {}

    public var body: some View {
        // A window-level ZStack so the ⌘K palette centers over the WHOLE window
        // (Spotlight-style), not just the detail pane.
        ZStack {
            SidebarSplit(column: model.sidebarColumn)
            .background(KeyCatcher())
            // AppKit spring-loads sidebar items: a drag hovering the collapsed
            // edge, or a force click on it, pops the sidebar open behind the
            // model's back. See SidebarSpringLoading.swift.
            .background(SidebarSpringLoadingDisabler())
            // See OverlayActiveKey: hover fills below a panel must stand down
            // (an environment value, unlike allowsHitTesting, doesn't make
            // SwiftUI rewrap the split view and break its titlebar inset).
            .environment(\.overlayActive, model.overlayPresented)
            // The project control belongs at the FAR end of the title bar, not
            // among the tabs: the tabs are the sessions inside this project, so a
            // project control sitting among them reads as one of them.

            if model.commandPalettePresented {
                paletteOverlay
            }
            if model.newSessionPickerPresented {
                newSessionPickerOverlay
            }
            if model.projectSwitcherPresented {
                projectSwitcherOverlay
            }
            if model.tabSwitcherPresented {
                tabSwitcherOverlay
            }
            if model.shortcutsPresented {
                shortcutsOverlay
            }
            if let quitHUD = model.quitHUD {
                ZStack {
                    if model.isQuittingHUD {
                        // AppKit-backed click shield over the split view while
                        // Temple is draining so clicks cannot mutate tabs after
                        // `prepareForQuit()` freezes the saved tab set.
                        OverlayBackdrop {}
                    }
                    QuitHUD(state: quitHUD)
                }
                .allowsHitTesting(model.isQuittingHUD)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(20)
            }
        }
        .animation(.easeOut(duration: 0.14), value: model.quitHUD == nil)
        .tint(Palette.accent)              // neutral accent everywhere (no blue)
        // Concrete resolved scheme (never `nil`): on macOS SwiftUI, passing
        // `.preferredColorScheme(nil)` after `.light`/`.dark` leaves the window
        // stuck on the prior override until focus leaves and returns.
        .preferredColorScheme(model.resolvedColorScheme)
        // Dev-only: `kill -USR2 <pid>` toggles the sidebar exactly as ⌘B does
        // (WindowSnapshot installs the hook; inert without TEMPLE_SNAPSHOT_DIR).
        .onReceive(WindowSnapshot.debugPublisher(for: .templeDebugToggleSidebar)) { _ in
            withAnimation { model.toggleSidebar() }
        }
        // Dev-only, same gate: TEMPLE_SNAPSHOT_PRESENT=palette|history|history-host|open-by-id|archived|shortcuts|picker|…
        // opens the ⌘K palette, the History tab or its Archived scope once the
        // window has settled, so it can be snapshotted without a key chord.
        .onAppear {
            let env = ProcessInfo.processInfo.environment
            guard env["TEMPLE_SNAPSHOT_DIR"] != nil, let panel = env["TEMPLE_SNAPSHOT_PRESENT"] else { return }
            // Through the paths the keys use (⌘K toggles a panel, ⌘Y and ⌘⇧Y
            // open the tab), so the snapshot shows the real presentation —
            // panel exclusivity, switcher cancellation — not a bare flag flip.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                switch panel {
                case "palette": if !model.commandPalettePresented { model.toggleCommandPalette() }
                case "history": model.openSessions.openHistory()
                // History states no key chord can be posted to reach: a
                // selection deep in the list (pinned day header, lit rows and
                // the bar), and the import confirmation over it.
                case "history-selection", "history-import":
                    model.openSessions.openHistory()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        model.history.moveCursorToEnd(top: false)
                        model.history.moveCursor(by: -6, extend: true)
                        if panel == "history-import" { model.history.requestImport() }
                    }
                // A host's History page (the first enabled host), and the
                // Open a session by id sheet on it.
                case "history-host":
                    model.openSessions.openHistory()
                    if let host = model.remoteHostIDs.first { model.history.page = .host(host) }
                case "open-by-id":
                    model.openSessionByID(host: model.remoteHostIDs.first ?? .local)
                case "board": model.showBoard()
                case "board-combined":
                    model.showBoard()
                    if model.board.snapshot.grouped { model.board.toggleGrouping() }
                case "board-display": model.showBoard(); DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.board.displayPresented = true }
                case "board-schedule", "board-schedule-time":
                    model.showBoard(); model.board.compose(in: BoardState.inProgress, project: model.board.snapshot.projects.first)
                    model.board.composer?.text = "Check the nightly run and fix what failed"
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { model.board.chooseSchedule(); if panel == "board-schedule-time" { model.board.composer?.picksTime = true } }
                case "board-writing": model.showBoard(); model.board.compose(in: BoardState.later)
                case "board-tooltip":
                    model.showBoard()
                    model.board.moveSelection(.right) { _, _ in nil }
                    model.board.moveSelection(.right) { _, _ in nil }
                    model.board.togglePeek()
                case "settings": model.openSessions.openSettings()
                case "hosts", "hosts-add": model.showHostsManager()
                // Keys pressed in Settings' fields, delivered in-process, to
                // prove the page's own key handling fires (SettingsKeysProbe).
                case "settings-keys": SettingsKeysProbe.run(model: model)
                // A press-and-drag on a sidebar session row, in-process.
                case "drag-session": SessionDragProbe.run(model: model)
                case "archived": model.showArchived()
                case "shortcuts": if !model.shortcutsPresented { model.toggleShortcuts() }
                case "quit-hold":
                    model.setQuitHUDForSnapshot(.holding(startedAt: Date().addingTimeInterval(-0.5), duration: 0.85))
                case "quit-draining":
                    model.setQuitHUDForSnapshot(.quitting(detail: "Stopping 3 agents…"))
                // The hold-a-key switchers, held: no ⌃ or ⌘ release arrives,
                // so they stay up for the shot (and nothing is committed).
                case "tab-switcher": model.advanceTabSwitcher(by: 1)
                case "project-switcher": model.advanceProjectSwitcher(by: 1, heldCommand: true)
                // Held, with the selection walked to the last tile: on a row
                // wider than the window, the scrolled end of it.
                case "project-switcher-end":
                    model.advanceProjectSwitcher(by: -1, heldCommand: true)
                // The ⌘N picker, and the same with its last row selected
                // ("Choose Folder…" with no host): its selection is the
                // view's own state, reached only by keys, so ↓ is delivered
                // in-process (SettingsKeysProbe), never to the system.
                case "picker", "picker-choose-folder":
                    if !model.newSessionPickerPresented { model.toggleNewSessionPicker() }
                    guard panel == "picker-choose-folder" else { break }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        for _ in 0..<60 { SettingsKeysProbe.press(.down) }
                    }
                default: break
                }
            }
        }
        // AppKit hands initial key focus to the first text field it finds
        // and can re-seat it while the window settles, so a single async
        // clear leaves a gap where fast launch typing lands in a field.
        // Sweep the first second instead, dropping any strays that got in.
        // (The sidebar search field this was written for is no longer in the
        // tree at launch; the sweep stays for whatever field is first now,
        // and costs nothing when none is.)
        .onAppear {
            // Verify the agent CLIs (runs `claude --version` &c). Started from the UI,
            // not from AppModel.init, so building a model in a test doesn't shell out.
            // Launches before it lands fall back to the shell's own answer — see
            // `ToolchainModel.launchPath`.
            model.toolchain.detect()
            model.usage.start()

            let sweep = LaunchFocusSweep()
            // A click is deliberate focus — the sweep must stand down for
            // good, or it would clear a field the user just chose (and any
            // text typed into it) up to a second into the app's life.
            sweep.monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]) { event in
                MainActor.assumeIsolated { sweep.cancel() }
                return event
            }
            for delay in [0.0, 0.1, 0.25, 0.5, 1.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                    defer { if delay == 1.0 { sweep.cancel() } }  // last tick retires the monitor
                    // An open palette or find bar means the focus is wanted.
                    guard !sweep.cancelled,
                          !model.panelPresented,
                          !(model.activeTerminalFind?.isPresented ?? false) else { return }
                    let window = NSApp.keyWindow ?? NSApp.mainWindow ?? NSApp.windows.first
                    if window?.firstResponder is NSTextView {  // field editor == a focused text field
                        window?.makeFirstResponder(nil)
                        if !model.searchText.isEmpty { model.searchText = "" }
                    }
                }
            }
        }
        // Guard against interrupting a busy agent on ⌘W / chip ✕ (supersedes the
        // no-prompt close in UX.md).
        .alert(pendingCloseTitle, isPresented: pendingCloseBinding) {
            Button("Cancel", role: .cancel) { model.openSessions.cancelPendingClose() }
            // Return confirms (the user explicitly asked to close); Esc cancels.
            // No .destructive role: its red pressed-state flashes on activation,
            // which reads as a glitch against the monochrome chrome.
            Button("Close") { model.openSessions.confirmPendingClose() }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Its agent is still working — closing will interrupt it.")
        }
        // Restart, when the agent is working or has commands running
        // (Mentes 339281ee): Return restarts (unless the host couldn't be
        // asked), Esc cancels.
        .alert(model.openSessions.pendingRestartTab.map { RestartCopy.title($0.agent) } ?? "Restart?",
               isPresented: Binding(get: { model.openSessions.pendingRestart != nil },
                                    set: { if !$0 { model.openSessions.cancelRestart() } })) {
            Button("Cancel", role: .cancel) { model.openSessions.cancelRestart() }
            if model.openSessions.pendingRestart.map({ RestartCopy.restartIsDefault($0.commands, mayBeWorking: $0.mayBeWorking) }) ?? true {
                Button("Restart") { model.openSessions.confirmRestart() }
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Restart") { model.openSessions.confirmRestart() }
            }
        } message: {
            if let question = model.openSessions.pendingRestart, let tab = model.openSessions.pendingRestartTab {
                Text(RestartCopy.message(tab.agent, working: question.working, mayBeWorking: question.mayBeWorking,
                                         commands: question.commands, host: tab.host))
            }
        }
        // A working agent on a host: Detach (the default; it keeps working
        // there) or Stop, decided in the tab's own prompt.
        .alert(pendingRemoteCloseTitle, isPresented: pendingRemoteCloseBinding) {
            Button("Detach") { model.openSessions.remoteTabs.confirmDetach() }
                .keyboardShortcut(.defaultAction)
            Button("Stop") { model.openSessions.remoteTabs.confirmStop() }
            Button("Cancel", role: .cancel) { model.openSessions.remoteTabs.cancelClose() }
        } message: {
            if let tab = model.openSessions.pendingRemoteCloseTab {
                Text(tab.cutOffWhileRunning ? RemoteCopy.cutOffMessage(tab.host.rawValue, session: model.tabDisplayTitle(tab))
                     : model.openSessions.chipMayBeRunning(tab) ? RemoteCopy.chipMayBeRunningMessage(tab.host.rawValue)
                     : model.openSessions.workingIsUncertain(tab) ? RemoteCopy.mayStillBeWorkingMessage(tab.host.rawValue)
                     : RemoteCopy.stillWorkingMessage(tab.host.rawValue))
            }
        }
        // While the hosts manager is up it presents Running sessions over
        // itself; one window holds one sheet at a time.
        .sheet(item: Binding(get: { model.hostsManagerPresented ? nil : model.remoteSessionsSheet },
                             set: { model.remoteSessionsSheet = $0 })) { request in
            RemoteSessionsSheet(sheet: model.sessionsSheetModel(request))
                .environmentObject(model)
                .remoteSheet(model)
        }
        .sheet(isPresented: $model.hostsManagerPresented) {
            HostsManagerSheet(hosts: model.remoteHosts)
                .environmentObject(model)
                .remoteSheet(model)
        }
        .sheet(item: $model.remoteFolderSheet) { request in
            RemoteFolderSheet(sheet: model.folderSheetModel(request))
                .environmentObject(model)
                .remoteSheet(model)
        }
        .sheet(item: $model.openByIDSheet) { request in
            OpenByIDSheetView(sheet: model.openByIDSheetModel(request))
                .environmentObject(model)
                .remoteSheet(model)
        }
    }

    private var pendingRemoteCloseBinding: Binding<Bool> {
        Binding(
            get: { model.openSessions.pendingRemoteCloseTabID != nil },
            set: { if !$0 { model.openSessions.remoteTabs.cancelClose() } })
    }

    private var pendingRemoteCloseTitle: String {
        guard let tab = model.openSessions.pendingRemoteCloseTab else { return "" }
        // Just reattached, or never opened this run, and nothing has said
        // yet: "may still be working".
        return model.openSessions.workingIsUncertain(tab) || model.openSessions.chipMayBeRunning(tab) || tab.cutOffWhileRunning
            ? RemoteCopy.mayStillBeWorking(tab.host.rawValue, agent: tab.agent)
            : RemoteCopy.stillWorking(tab.host.rawValue, agent: tab.agent)
    }

    private var pendingCloseBinding: Binding<Bool> {
        Binding(
            get: { model.openSessions.pendingCloseTabID != nil },
            set: { if !$0 { model.openSessions.cancelPendingClose() } })
    }

    private var pendingCloseTitle: String {
        guard let tab = model.openSessions.pendingCloseTab else { return "Close session?" }
        let name: String
        if let key = tab.sessionKey, let custom = model.overlay.customName(for: key) {
            name = custom
        } else {
            name = tab.title
        }
        return "Close “\(name)”?"
    }

    /// ⌘P switcher: shaped like macOS ⌘⇥, so it sits vertically centred and
    /// horizontally centred over the detail pane, not the window: centred on
    /// the window it sat off to the sidebar's side and, sized to the window,
    /// crossed the sidebar's edge (UX audit, 2026-12). Bounded by that room,
    /// as ⌘/ is by the height: a row of tiles wider than the window grew
    /// this window-level stack, and the terminal under it widened with it.
    private var projectSwitcherOverlay: some View {
        GeometryReader { geo in
            PaneRegion(layout: model.paneLayout,
                       sidebar: model.sidebarColumn) { sidebarWidth in
                let room = PaneLayout.room(windowWidth: geo.size.width, sidebarWidth: sidebarWidth,
                                           minimumRoom: ProjectSwitcherHUD.minimumRoom,
                                           margin: ProjectSwitcherHUD.windowMargin)
                ZStack {
                    OverlayBackdrop { model.cancelProjectSwitcher() }
                        .ignoresSafeArea()
                    PanelHost {
                        ProjectSwitcherHUD(maxWidth: max(200, room.maxWidth))
                            .environmentObject(model)
                    }
                    .fixedSize()
                    .frame(width: room.width)
                    .padding(.leading, room.leading)
                    .frame(width: geo.size.width, alignment: .leading)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity)
    }

    /// ⌃⇥ switcher: top-anchored like ⌘K (Spotlight-high on laptop windows,
    /// smoothly centred vertically on tall monitor windows via
    /// `PaneLayout.overlayTopInset`, owner 2026-12-09), and centred
    /// horizontally over the detail pane like every other floating panel
    /// (re-centring on the window when the sidebar is hidden). ⌘P stays
    /// vertically centred like macOS ⌘⇥ and centres horizontally over the
    /// detail pane as well.
    private var tabSwitcherOverlay: some View {
        GeometryReader { geo in
            PaneRegion(layout: model.paneLayout,
                       sidebar: model.sidebarColumn) { sidebarWidth in
                ZStack(alignment: .top) {
                    OverlayBackdrop { model.cancelTabSwitcher() }
                        .ignoresSafeArea()
                    PanelHost {
                        TabSwitcherHUD()
                            .environmentObject(model)
                    }
                    .fixedSize()
                    .padding(.leading, PaneLayout.cardLeading(windowWidth: geo.size.width,
                                                              sidebarWidth: sidebarWidth,
                                                              cardWidth: TabSwitcherHUD.width,
                                                              margin: Self.overlayMargin))
                    .frame(width: geo.size.width, alignment: .leading)
                    .padding(.top, PaneLayout.overlayTopInset(windowHeight: geo.size.height,
                                                              margin: Self.overlayMargin))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity)
    }

    /// ⌘/ reference card, same overlay pattern as the palette. Bounded by
    /// the window's height (`ShortcutsView.maxHeight`): an overlay taller
    /// than the window grows this window-level stack, and the split view
    /// under it moves up into the title bar. Centred over the detail pane
    /// where it fits there (centred on the window it left ~40 pt on the
    /// sidebar's side and ~260 pt on the other; UX audit, 2026-12), else as
    /// near that as the window's margins allow.
    private var shortcutsOverlay: some View {
        GeometryReader { geo in
            PaneRegion(layout: model.paneLayout,
                       sidebar: model.sidebarColumn) { sidebarWidth in
                ZStack {
                    OverlayBackdrop { model.shortcutsPresented = false }
                        .ignoresSafeArea()
                    PanelHost(focus: model.overlayFocus, token: model.overlayFocus.token) {
                        ShortcutsView(defaultAgent: model.settings.defaultAgent,
                                      otherAgent: model.alternateAgent,
                                      projectAgents: model.commandAgents,
                                      maxHeight: max(200, geo.size.height - 2 * ShortcutsView.windowMargin))
                    }
                    .fixedSize()
                    .padding(.leading, PaneLayout.cardLeading(windowWidth: geo.size.width,
                                                              sidebarWidth: sidebarWidth,
                                                              cardWidth: ShortcutsView.cardWidth,
                                                              margin: ShortcutsView.windowMargin))
                    .frame(width: geo.size.width, alignment: .leading)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity)
    }

    /// How far down the space under the title bar the top edge of ⌘K, ⌘N
    /// and ⌃⇥ sits: Spotlight's height, about a fifth of the way down the
    /// whole window (Raycast sits higher still). It was 35%, which with a
    /// full list put the card's middle below the window's.
    static let spotlightAnchor: CGFloat = 0.15

    /// Minimum clearance from the window's horizontal edges for pane-centred
    /// floating overlays (⌘K, ⌘N, ⌃⇥).
    static let overlayMargin: CGFloat = 24

    /// Full-window backdrop; the palette's TOP edge is anchored so the card
    /// grows downward as results change instead of bouncing its top edge.
    /// Adapts vertically via `PaneLayout.overlayTopInset` (Spotlight-high on
    /// laptop windows, centred on tall monitor windows), and centres
    /// horizontally over the detail pane (re-centring when the sidebar hides).
    private var paletteOverlay: some View {
        GeometryReader { geo in
            let topInset = PaneLayout.overlayTopInset(windowHeight: geo.size.height,
                                                      margin: Self.overlayMargin)
            let availableHeight = max(240, geo.size.height - topInset - Self.overlayMargin)
            PaneRegion(layout: model.paneLayout,
                       sidebar: model.sidebarColumn) { sidebarWidth in
                ZStack(alignment: .top) {
                    OverlayBackdrop { model.commandPalettePresented = false }
                        .ignoresSafeArea()
                    PanelHost(focus: model.overlayFocus, token: model.overlayFocus.token) {
                        CommandPaletteView(maxHeight: availableHeight)
                            .environmentObject(model)
                            .tint(Palette.accent)
                    }
                    .fixedSize()
                    .padding(.leading, PaneLayout.cardLeading(windowWidth: geo.size.width,
                                                              sidebarWidth: sidebarWidth,
                                                              cardWidth: CommandPaletteView.width,
                                                              margin: Self.overlayMargin))
                    .frame(width: geo.size.width, alignment: .leading)
                    .padding(.top, topInset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity)
    }

    /// ⌘N / ⌥⌘N — the project picker for a new session; ⌘K's chrome and
    /// pane-centred placement exactly.
    private var newSessionPickerOverlay: some View {
        GeometryReader { geo in
            let topInset = PaneLayout.overlayTopInset(windowHeight: geo.size.height,
                                                      margin: Self.overlayMargin)
            let availableHeight = max(240, geo.size.height - topInset - Self.overlayMargin)
            PaneRegion(layout: model.paneLayout,
                       sidebar: model.sidebarColumn) { sidebarWidth in
                ZStack(alignment: .top) {
                    OverlayBackdrop { model.newSessionPickerPresented = false }
                        .ignoresSafeArea()
                    PanelHost(focus: model.overlayFocus, token: model.overlayFocus.token) {
                        NewSessionPickerView(maxHeight: availableHeight)
                            .environmentObject(model)
                            .tint(Palette.accent)
                    }
                    .fixedSize()
                    .padding(.leading, PaneLayout.cardLeading(windowWidth: geo.size.width,
                                                              sidebarWidth: sidebarWidth,
                                                              cardWidth: CommandPaletteView.width,
                                                              margin: Self.overlayMargin))
                    .frame(width: geo.size.width, alignment: .leading)
                    .padding(.top, topInset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .transition(.opacity)
    }
}

/// State for the launch focus sweep: one flag and the click monitor that
/// retires it (a class so the monitor callback and the delayed ticks share
/// mutations).
@MainActor
private final class LaunchFocusSweep {
    var cancelled = false
    var monitor: Any?

    func cancel() {
        cancelled = true
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// The floating panels are drawn by the window's ROOT SwiftUI layer, but the
/// split view's columns are AppKit subviews — and AppKit routes clicks and
/// hover to subviews first, so a purely drawn panel is visible yet
/// untouchable: every event lands on the launcher beneath it (only the
/// palette's NSView-backed text field ever responded). Both overlay layers
/// therefore need REAL NSViews: a backdrop that swallows events (click =
/// dismiss), and a nested hosting view that carries the panel itself.
/// Where the detail pane is, for the window-level floating overlays that centre
/// horizontally on it (⌘K, ⌘N, ⌃⇥, ⌘P, ⌘/). Only the sidebar's width is
/// needed: the pane is the rest of the window. Its own object, published apart
/// from `AppModel`, so a sidebar drag redraws the open overlay and nothing else.
@MainActor
final class PaneLayout: ObservableObject {
    /// The sidebar column's width as last laid out.
    @Published private(set) var sidebarWidth: CGFloat = 0

    func record(sidebarWidth width: CGFloat) {
        if abs(width - sidebarWidth) >= 0.5 { sidebarWidth = width }
    }

    /// The leading x of a card `cardWidth` wide: centred over the pane (from
    /// `sidebarWidth` to the window's edge) when it fits there with `margin`
    /// each side, else pulled toward the window's centre just far enough to
    /// keep `margin` from the window's sides, and centred on the window when
    /// even that is too narrow.
    static func cardLeading(windowWidth: CGFloat, sidebarWidth: CGFloat,
                            cardWidth: CGFloat, margin: CGFloat) -> CGFloat {
        guard cardWidth + 2 * margin < windowWidth else { return (windowWidth - cardWidth) / 2 }
        let paneMid = sidebarWidth + (windowWidth - sidebarWidth) / 2
        let centred = paneMid - cardWidth / 2
        return min(max(centred, margin), windowWidth - margin - cardWidth)
    }

    /// Top inset for top-anchored panels (`⌘K`, `⌘N`, `⌃⇥`) so the top edge
    /// stays put as results filter while adapting to display/window height:
    /// - Laptop-height windows (`<= 960 pt`): 15% top anchor (Spotlight-style).
    /// - Tall monitor windows (`>= 1260 pt`): vertically centred around a
    ///   typical ~440 pt panel so it doesn't cling to the ceiling.
    /// - Smooth linear blend in between (e.g. 16" laptop).
    static func overlayTopInset(windowHeight: CGFloat,
                                referencePanelHeight: CGFloat = 440,
                                margin: CGFloat = 24) -> CGFloat {
        let topAligned = windowHeight * RootView.spotlightAnchor
        let centred = max(topAligned, (windowHeight - referencePanelHeight) / 2)
        let blend = min(max((windowHeight - 960) / (1260 - 960), 0), 1)
        let raw = topAligned + (centred - topAligned) * blend
        let maxTop = max(margin, windowHeight - 360 - margin)
        return min(raw, maxTop)
    }

    /// The region a card of variable width (⌘P's row of tiles) is centred
    /// in, and the widest it may be: the pane less its margins when that
    /// leaves at least `minimumRoom`, else the window less its margins.
    struct Room: Equatable {
        var leading: CGFloat
        var width: CGFloat
        var maxWidth: CGFloat
    }

    static func room(windowWidth: CGFloat, sidebarWidth: CGFloat,
                     minimumRoom: CGFloat, margin: CGFloat) -> Room {
        let paneWidth = windowWidth - sidebarWidth
        if sidebarWidth > 0, paneWidth - 2 * margin >= minimumRoom {
            return Room(leading: sidebarWidth, width: paneWidth, maxWidth: paneWidth - 2 * margin)
        }
        return Room(leading: 0, width: windowWidth, maxWidth: windowWidth - 2 * margin)
    }
}

/// Hands its content where the pane is, watching the sidebar's width itself
/// so only the overlay redraws as it changes.
private struct PaneRegion<Content: View>: View {
    @ObservedObject var layout: PaneLayout
    @ObservedObject var sidebar: SidebarColumn
    @ViewBuilder let content: (_ sidebarWidth: CGFloat) -> Content

    var body: some View {
        content(sidebar.visibility.isSidebarHidden ? 0 : layout.sidebarWidth)
    }
}

/// The split view, and all of the window that hears of the sidebar's coming
/// and going besides what asks for it.
private struct SidebarSplit: View {
    @ObservedObject var column: SidebarColumn

    var body: some View {
        TempleSplitView(columnVisibility: $column.visibility) { MainContentView() }
    }
}

private struct OverlayBackdrop: NSViewRepresentable {
    let dismiss: () -> Void

    /// A click on the backdrop is "put the panel away", in the band too.
    final class BackdropView: NSView, TitleBandControl {
        var dismiss: () -> Void = {}
        override func mouseDown(with event: NSEvent) { dismiss() }
    }

    func makeNSView(context: Context) -> BackdropView {
        let view = BackdropView()
        view.dismiss = dismiss
        return view
    }

    func updateNSView(_ view: BackdropView, context: Context) {
        view.dismiss = dismiss
    }
}

/// See OverlayBackdrop. `clipsToBounds = false` keeps the panel's soft
/// shadow, which extends past the hosting view's intrinsic bounds.
private struct PanelHost<Content: View>: NSViewRepresentable {
    /// A panel that takes typing (⌘K, ⌘N, ⌘/) hands its view to
    /// OverlayFocus with its presentation token, whose field then takes the
    /// keyboard: on mount, and again whenever the token changes for this
    /// same host (a close and reopen SwiftUI coalesced keeps the view). The
    /// switchers own the keyboard through the key router.
    var focus: OverlayFocus?
    var token = 0
    @ViewBuilder let content: () -> Content

    func makeCoordinator() -> PanelHandOver { PanelHandOver() }

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let view = PanelHostingView(rootView: content())
        let handOver = context.coordinator
        view.whenReady = { [weak view] in if let view { handOver.ready(view) } }
        self.handOver(view, handOver)
        view.sizingOptions = .intrinsicContentSize
        view.clipsToBounds = false
        // A floating panel wants no safe-area participation — and on macOS 26
        // the default (tracking the window's safe areas) sets up a feedback
        // loop: every constraint pass re-invalidates this hosting view's safe
        // area, which requests another pass, until AppKit's loop detector
        // ("more Update Constraints passes than views") kills the app. The
        // shortcuts card crashed on ⌘/ from exactly this, via
        // NSHostingView.invalidateSafeAreaInsets in the crash backtrace.
        view.safeAreaRegions = []
        return view
    }

    func updateNSView(_ view: NSHostingView<Content>, context: Context) {
        view.rootView = content()
        handOver(view, context.coordinator)
    }

    private func handOver(_ view: NSView, _ handOver: PanelHandOver) {
        guard let focus else { return }
        handOver.update(view, token: token, focus: focus)
    }
}

/// A panel's hosting view that says when it is ready for its field to take
/// the keyboard: in a window, or laid out (SwiftUI has built more of it).
/// Told a turn later, outside the layout pass.
final class PanelHostingView<Content: View>: NSHostingView<Content>, TitleBandControl {
    var whenReady: (@MainActor () -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        announceReady()
    }

    override func layout() {
        super.layout()
        announceReady()
    }

    private func announceReady() {
        guard window != nil, let whenReady else { return }
        DispatchQueue.main.async { MainActor.assumeIsolated(whenReady) }
    }
}

/// Installs an app-local key monitor for Temple's shortcuts (UX "Keyboard
/// shortcuts"). Centralized here so menu/window defaults never fight the tab
/// keybindings (⌘W closes the *tab*, not the window).
struct KeyCatcher: NSViewRepresentable {
    @EnvironmentObject var model: AppModel

    func makeNSView(context: Context) -> NSView {
        context.coordinator.model = model
        context.coordinator.install()
        let view = InitialFocusDenier()
        // The same view holds the keyboard for a panel until its field
        // takes it (OverlayFocus).
        model.overlayFocus.attach(inert: view)
        return view
    }

    /// AppKit seats initial keyboard focus on the first text field in the
    /// key-view loop — the sidebar search. The launch sweep (RootView.onAppear)
    /// then clears it, which used to be invisible; macOS 26 pops a completions
    /// dropdown the instant a field is focused, so the transient seat now
    /// flashes UI. Refuse the initial seat outright — the sweep stays as the
    /// backstop for AppKit re-seating focus while the window settles.
    final class InitialFocusDenier: OverlayInertResponder {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.initialFirstResponder = nil
            if window.firstResponder is NSTextView {
                window.makeFirstResponder(nil)
            }
        }
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.model = model
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.remove()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        weak var model: AppModel?
        private var monitor: Any?
        /// The ⌘P switcher lands when ⌘ comes back up (the ⌘⇥ gesture), and a
        /// modifier release is a flagsChanged event, not a keyDown.
        private var flagsMonitor: Any?
        private var resignObserver: NSObjectProtocol?

        /// Keycodes whose keyDown we swallowed. Their keyUp must be swallowed
        /// too: the terminal surface forwards releases to libghostty, and a
        /// release for a key Ghostty never saw pressed is a phantom event to
        /// any client that tracks key state (kitty keyboard protocol).
        private var pendingKeyUps = Set<UInt16>()
        /// Keycode currently held for "Hold ⌘Q to Quit" (matched on layout
        /// character at keyDown, tracked by physical keyCode for keyUp).
        private var heldQuitKeyCode: UInt16?
        /// Keys the ⌘P switcher took (the P that opened it included), each
        /// until its own keyUp.
        private var switcherKeyCodes = Set<UInt16>()

        func install() {
            // The closure hands back a Bool, not the event: an NSEvent is not
            // Sendable, and returning it through `assumeIsolated` warned on
            // every build.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                let passThrough: Bool = MainActor.assumeIsolated {
                    guard let self, let model = self.model else { return true }
                    return self.passesThrough(event, model)
                }
                return passThrough ? event : nil
            }
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let model = self.model else { return }
                    if (model.isHoldingToQuit || model.quitKeyPhysicallyHeld),
                       !event.modifierFlags.contains(.command) {
                        self.heldQuitKeyCode = nil
                        model.releaseHoldToQuit()
                    }
                    // Commit AFTER this release event reaches the focused
                    // surface: committing here would move focus synchronously,
                    // and the surface that saw the modifier press would never
                    // see its release — Ghostty then holds a stale pressed
                    // modifier for that terminal. Deferred one turn, the
                    // release lands first and the switch follows.
                    if model.projectSwitcherPresented, !event.modifierFlags.contains(.command) {
                        DispatchQueue.main.async { model.commandReleasedForSwitcher() }
                    }
                    if model.tabSwitcherPresented, !event.modifierFlags.contains(.control) {
                        DispatchQueue.main.async { model.controlReleasedForTabSwitcher() }
                    }
                    // A Return/click commit parked while its modifier was
                    // still held lands here, once the release has reached
                    // the focused surface.
                    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                    DispatchQueue.main.async { model.flagsChangedForDeferredLanding(flags) }
                }
                return event   // always passed through; see the key monitor above
            }
            // A modifier released while another app is frontmost never reaches our
            // monitor, and the switcher would still be up when Temple came back.
            resignObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model?.cancelProjectSwitcher()
                    self?.model?.cancelTabSwitcher()
                    self?.heldQuitKeyCode = nil
                    self?.switcherKeyCodes.removeAll()
                    self?.model?.cancelQuitHUD()
                    // A parked landing's modifier release will never reach the
                    // monitor now — but the user did choose a destination.
                    self?.model?.performDeferredLandingNow()
                    // KeyUps released while another app is frontmost never
                    // reach the monitor; drop the IOUs or the next innocent
                    // press of those keys loses its release.
                    self?.pendingKeyUps.removeAll()
                }
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            monitor = nil
            flagsMonitor = nil
            resignObserver = nil
        }

        /// The key monitor's verdict on a keyDown or keyUp: true sends it on
        /// to the responder chain (the terminal), false swallows it. Not
        /// private: tests send real key events through it.
        @MainActor
        func passesThrough(_ event: NSEvent, _ model: AppModel) -> Bool {
            if event.type == .keyUp {
                if heldQuitKeyCode == event.keyCode {
                    heldQuitKeyCode = nil
                    model.releaseHoldToQuit()
                }
                switcherKeyCodes.remove(event.keyCode)
                return pendingKeyUps.remove(event.keyCode) == nil
            }
            // A key the ⌘P switcher took keeps its repeats until it comes
            // up, however the switcher then closed (a digit that landed it,
            // or ⌘ let go while P or a digit is still down): they would
            // otherwise type into the terminal it landed on. While the
            // switcher is up its repeats still reach it (held P walks). A
            // fresh press of such a key forgets it, in case its keyUp never
            // came.
            if switcherKeyCodes.contains(event.keyCode), !model.projectSwitcherPresented {
                if event.isARepeat { return false }
                switcherKeyCodes.remove(event.keyCode)
            }
            let switcherWasUp = model.projectSwitcherPresented
            if handle(event, model) {
                pendingKeyUps.insert(event.keyCode)
                if switcherWasUp || model.projectSwitcherPresented { switcherKeyCodes.insert(event.keyCode) }
                return false
            }
            return true
        }

        /// Whether Temple used the key (the monitor then swallows it). Not
        /// private: tests send real key events through it.
        @MainActor
        func handle(_ event: NSEvent, _ model: AppModel) -> Bool {
            // Once Temple is actively draining to quit, swallow keys so no new
            // tabs, shortcuts, or duplicate ⌘Q presses race with shutdown.
            if model.isQuittingHUD { return true }

            // A confirmation dialog owns the keyboard — pass everything through
            // so Return/Esc reach the alert instead of our shortcuts.
            if model.openSessions.pendingCloseTabID != nil { return false }
            if model.openSessions.pendingRemoteCloseTabID != nil { return false }
            // A remote sheet owns every key: Return in the folder sheet's
            // field is the field's (its Start), never the sidebar's "open
            // the highlighted row" beneath it, which takes Return while no
            // tab is active. Shortcuts do not act on the window behind it.
            // Only remote's sheets (each marked `remoteSheet`): every other
            // key path is as it was before remote.
            if model.remoteFolderSheet != nil || model.remoteSessionsSheet != nil || model.openByIDSheet != nil
                || model.hostsManagerPresented
                || !model.openRemoteSheets.isEmpty { return false }

            // History's import sheet and its failure alert own the keyboard
            // the same way. Asked first, so no binding below (⌘W, ⌘Y, ⌘K…)
            // can act on the page under the sheet.
            let historyRoute = model.historyActive ? self.historyRoute(event, model) : nil
            if historyRoute == .toSheet { return false }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let cmd = flags.contains(.command)
            let ctrl = flags.contains(.control)
            let shift = flags.contains(.shift)
            let option = flags.contains(.option)
            // `charactersIgnoringModifiers` drops ⌥ and ⌃ (only ⇧ survives),
            // so every binding below checks them itself: an unchecked "f"
            // took ⌃⌘F, the system's Enter Full Screen. Caps lock without ⇧
            // is the plain key.
            let rawChars = event.charactersIgnoringModifiers ?? ""
            let chars = shift ? rawChars : rawChars.lowercased()

            // Esc cancels an in-progress Hold ⌘Q countdown immediately.
            if model.isHoldingToQuit, event.keyCode == 53 {
                heldQuitKeyCode = nil
                model.cancelQuitHUD()
                return true
            }

            // While the switcher is up it OWNS the keyboard, exactly like ⌘⇥:
            // ⌘P walks it, arrows walk it, Return lands, Esc leaves you where you
            // were, a digit moves the highlight to the tile with that badge — and nothing else
            // fires. Without this, ⌘W would close a tab and ⌘K would open a
            // palette behind the HUD. The digit is matched by character, as
            // ⌘1–9 is, with or without ⌘ (the switcher may have been opened
            // from the menu, ⌘ up); ⌥ and ⌃ are refused, since ⌥ makes a digit
            // into another character on some layouts.
            if model.projectSwitcherPresented {
                // A decimal digit of any script, not `Int(_:)`: an Arabic or
                // Persian number row types ٤ or ۴. Not `wholeNumberValue`
                // alone, which also reads French-PC's unshifted ² as 2.
                if !option, !ctrl, chars.unicodeScalars.count == 1,
                   let scalar = chars.unicodeScalars.first, scalar.properties.numericType == .decimal,
                   let n = chars.first?.wholeNumberValue, (0...9).contains(n) {
                    model.selectProjectSwitcher(number: n)
                    return true
                }
                switch event.keyCode {
                case 35:  // p
                    if cmd { model.advanceProjectSwitcher(by: shift ? -1 : 1) }
                case 53: model.cancelProjectSwitcher()                    // esc
                case 36, 76: model.commitProjectSwitcher()                // return
                case 123: model.advanceProjectSwitcher(by: -1)            // ←
                case 124: model.advanceProjectSwitcher(by: 1)             // →
                default: break
                }
                return true
            }

            // While the tab switcher is up it owns the keyboard, exactly like
            // the ⌘P block above: ⌃⇥ walks it, arrows walk it, Return lands,
            // Esc leaves you where you were.
            if model.tabSwitcherPresented {
                switch event.keyCode {
                case 48: model.advanceTabSwitcher(by: shift ? -1 : 1)     // tab
                case 53: model.cancelTabSwitcher()                        // esc
                case 36, 76: model.commitTabSwitcher()                    // return
                case 125, 124: model.advanceTabSwitcher(by: 1)            // ↓ →
                case 126, 123: model.advanceTabSwitcher(by: -1)           // ↑ ←
                default: break
                }
                return true
            }

            // ⌃⇥ / ⌃⇧⇥ — the tab switcher (keyCode 48 = tab): walks open tabs
            // most-recently-visited first, so one tap-and-release bounces to
            // the tab you were just on. Terminals never see ⌃⇥ anyway — Tab IS
            // ⌃I, so the combination has no escape sequence to forward.
            if ctrl && !cmd && !option && event.keyCode == 48 {
                // Direction is deliberately NOT passed here: a fresh press of
                // either chord opens on the previously visited tab (the
                // bounce). Shift only steers the walk in the presented block
                // above — honoring it here would send a quick ⌃⇧⇥ tap to the
                // oldest tab again.
                model.advanceTabSwitcher(by: 1)
                return true
            }

            // ⌘⇧[ / ⌘⇧] — previous / next tab, as in every Mac tabbed app;
            // ⌥⌘[ / ⌥⌘] — previous / next project. Matched on the character
            // the layout gives (⇧ makes it "{" / "}"), as the menu's key
            // equivalents are, never on a key position: on a German layout
            // the US "]" key is "+".
            if cmd && !ctrl && shift != option {
                let step: (() -> Void)? = switch (shift, chars) {
                case (true, "}"), (true, "]"): model.openSessions.selectNextTab
                case (true, "{"), (true, "["): model.openSessions.selectPreviousTab
                case (false, "]"): model.openSessions.selectNextProject
                case (false, "["): model.openSessions.selectPreviousProject
                default: nil
                }
                if let step { step(); return true }
            }


            // Esc always dismisses overlays, wherever focus is (the palette's
            // own .onKeyPress only fires while its field is focused).
            if event.keyCode == 53,
               model.commandPalettePresented
                || model.newSessionPickerPresented || model.shortcutsPresented || model.footerMenuPresented {
                model.commandPalettePresented = false
                model.newSessionPickerPresented = false
                model.shortcutsPresented = false
                model.footerMenuPresented = false
                return true
            }

            // ⇥ / ⇧⇥ while ⌘N is open cycles the agent before AppKit's
            // NSTextView field editor can consume Tab for key-view movement.
            if !ctrl && !cmd && !option && event.keyCode == 48,
               model.newSessionPickerPresented {
                model.cycleNewSessionPickerAgent(by: shift ? -1 : 1)
                return true
            }

            // The History tab: its list owns arrows, Return and Esc, and a few
            // ⌘ keys mean "this page" while it is the active tab — unless
            // another text field has the keyboard (HistoryKeys).
            if case .history(let command)? = historyRoute, !model.panelPresented {
                return performHistory(command, model, undoManager: event.window?.undoManager)
            }

            // The Board: arrows, Return, Space, Esc and ⌘⌫ act on its cards,
            // unless a text field has the keyboard (BoardKeys).
            if model.boardActive, !model.panelPresented {
                if model.board.composer?.picksTime == true,
                   !model.board.editingScheduleTime,
                   let command = BoardKeys.calendar(keyCode: event.keyCode, modifiers: event.modifierFlags) {
                    BoardKeys.perform(command, on: model.board, undoManager: nil)
                    return true
                }
                // Its other panel (Display) closes by Esc itself.
                if model.board.panelOpen { return false }
                // Its question (stop a working agent?) owns the keyboard.
                if model.board.question != nil { return false }
                // An input method composing a word has Esc and Return first.
                let editor = event.window?.firstResponder as? NSTextView
                if editor?.hasMarkedText() != true,
                   let command = BoardKeys.route(keyCode: event.keyCode, modifiers: event.modifierFlags,
                                                 editing: editor != nil, writing: editor.map(model.board.geometry.holds) ?? false,
                                                 message: model.board.composer != nil && model.board.renaming == nil && !model.board.searchFocused,
                                                 control: model.board.composer?.control != nil) {
                    BoardKeys.perform(command, on: model.board, undoManager: event.window?.undoManager)
                    return true
                }
            }

            // Sidebar browse (UX "Select vs. open"): arrow keys move the highlight,
            // Enter opens it — but ONLY while no terminal is focused, so a live
            // agent still owns its arrow keys.
            let browsing = model.openSessions.activeTab == nil
                && !model.commandPalettePresented
                && !model.newSessionPickerPresented
                && !model.shortcutsPresented
                && !model.footerMenuPresented
            // ⇧ with an arrow in a field (the sidebar search) selects text.
            let selectingText = shift && event.window?.firstResponder is NSTextView
            if browsing && !cmd && !ctrl && !selectingText {
                switch event.keyCode {
                case 125: model.moveHighlight(by: 1); return true    // ↓
                case 126: model.moveHighlight(by: -1); return true   // ↑
                case 36, 76: model.openHighlighted(); return true    // return / enter
                default: break
                }
            }

            guard cmd, !ctrl else { return false }

            // Chrome-style "Hold ⌘Q to Quit": prefer the Command-translated
            // `characters` (so Dvorak-QWERTY ⌘'s ⌘X isn't mistaken for ⌘Q via
            // its unmodified `q`), falling back to `chars` only when empty.
            let quitChar = (event.characters?.isEmpty == false ? event.characters! : chars).lowercased()
            if !option && !shift && quitChar == "q" {
                if !event.isARepeat {
                    heldQuitKeyCode = event.keyCode
                    model.beginHoldToQuit(keyCode: event.keyCode)
                }
                return true
            }

            // ⌥ means "the other agent": ⌥⌘T and ⌥⌘N are ⌘T and ⌘N with it.
            // No other ⌥⌘ chord is Temple's.
            if option {
                switch chars {
                case "t":
                    model.newSessionAlternateAgent(); return true
                case "n":
                    model.toggleNewSessionPicker(alternateAgent: true); return true
                default:
                    return false
                }
            }

            switch chars {
            case "T":
                model.openSessions.reopenLastClosedTab(); return true
            case "t":
                model.newSessionDefaultAgentFromShortcut()
                return true
            case "w":
                model.openSessions.requestCloseActiveTab(); return true
            case "n":
                model.toggleNewSessionPicker(); return true
            case "o":
                model.openProjectFolder(); return true
            case "H":   // ⌘⇧H — home; plain ⌘H stays the system Hide
                model.openSessions.showHome(); return true
            case "f":
                // Find in the terminal or Board. With no terminal or Board
                // showing the key falls through to the menu item (History uses
                // it; elsewhere it is disabled); sidebar search is a click.
                // Under a floating panel the key is swallowed: the panel owns
                // the keyboard, and the bar must not take focus beneath it.
                if model.panelPresented { return true }
                if model.boardActive { model.findInActiveTerminal(); return true }
                guard let find = model.activeTerminalFind else { return false }
                find.open(); return true
            case "g", "G":
                // Walk the matches from wherever the keyboard is — the find
                // field or the terminal itself.
                if model.panelPresented { return true }
                guard let find = model.activeTerminalFind, find.isPresented else { return false }
                if shift { find.previous() } else { find.next() }
                return true
            case "k", "P":   // ⌘⇧P is the command palette in Cursor and VS Code
                model.toggleCommandPalette(); return true
            case "y", "Y":   // ⌘⇧Y — History's Archived scope; ⌘Y (caps lock too) the History tab
                if shift { model.showArchived() } else { model.showHistory() }
                return true
            case "p":
                model.advanceProjectSwitcher(by: 1); return true
            case "/":
                model.toggleShortcuts(); return true
            // ⌘⇧B — the Board; ⌘B (caps lock too) — the sidebar, the VS Code /
            // ChatGPT convention (supersedes UX.md's ⌘\)
            case "b", "B":
                if shift { model.showBoard() } else { withAnimation { model.toggleSidebar() } }
                return true
            case ",":
                model.openSessions.openSettings(); return true
            case "r":   // ⌘R on the Settings tab: check the agents again (History's is above)
                guard model.openSessions.activeTab?.kind == .settings else { return false }
                model.toolchain.detect(); return true
            case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                if let n = Int(chars) { model.openSessions.selectTab(index: n) }
                return true
            default:
                return false
            }
        }

        /// Where a key goes while History is the active tab (HistoryKeys).
        /// Its keys are taken here, not by the view, so they work whether
        /// History's search field has focus or nothing does: arrows and Return
        /// drive the list even while typing a query, as the old overlay's did,
        /// while the field keeps every key that edits or selects its text.
        /// Any other field keeps all its keys — a field editor that is not
        /// History's search belongs to the sidebar search or a chip rename.
        @MainActor
        private func historyRoute(_ event: NSEvent, _ model: AppModel) -> HistoryKeyRoute {
            let history = model.history
            let window = event.window
            let sheetAttached = history.pendingImport != nil || history.importFailure != nil
                || window?.attachedSheet != nil || window?.sheetParent != nil
            let editor = window?.firstResponder as? NSTextView
            let focus: HistoryKeyFocus = editor == nil ? .none
                : history.searchFieldFocused ? .historySearch : .foreignField
            return HistoryKeys.route(
                keyCode: event.keyCode,
                characters: event.charactersIgnoringModifiers ?? "",
                modifiers: event.modifierFlags,
                focus: focus,
                sheetAttached: sheetAttached)
        }

        /// Returns whether the key was used (a ⌘C with nothing selected is not).
        @MainActor
        private func performHistory(_ command: HistoryKeyCommand, _ model: AppModel, undoManager: UndoManager?) -> Bool {
            switch HistoryKeys.perform(command, on: model.history, undoManager: undoManager) {
            case .handled: return true
            case .notHandled: return false
            case .leave:
                model.openSessions.returnToPreviousTab()
                return true
            case .copy(let text):
                copyToPasteboard(text)
                return true
            }
        }
    }
}

/// The window's split view: the sidebar and `detail`, at the window's size
/// whatever the panes ask for. `RootView` and the window tests build it.
///
/// A layout modifier that asks for a view's ideal size anywhere in the
/// detail pane (`.fixedSize(horizontal: false, vertical: true)` on a
/// wrapping banner; `.allowsHitTesting` on the overlay panels once too)
/// made SwiftUI size the whole split view to its columns' ideal height:
/// the sidebar's full list, 4,796 pt for twenty rows in a 652 pt window
/// (measured, `SidebarTitlebarInsetTests`). The window showed the middle
/// of it, so the sidebar's rows sat under the title bar and the traffic
/// lights. It was read for a long time as the split view losing its
/// titlebar inset (Mentes 085c868a). A fixed frame on the split view does
/// not help (the representable reports its own size); giving each column
/// the window's height as its IDEAL height does: asked for ideal sizes,
/// the columns answer with the window.
struct TempleSplitView<Detail: View>: View {
    @Binding var columnVisibility: NavigationSplitViewVisibility
    @ViewBuilder var detail: () -> Detail

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            NavigationSplitView(columnVisibility: $columnVisibility) {
                SidebarView()
                    .frame(minHeight: 0, idealHeight: height, maxHeight: .infinity)
                    .navigationSplitViewColumnWidth(min: 240, ideal: 310, max: 420)
            } detail: {
                detail()
                    .frame(minHeight: 0, idealHeight: height, maxHeight: .infinity)
            }
            .navigationSplitViewStyle(.balanced)
            .frame(width: proxy.size.width, height: height)
        }
    }
}
