import SwiftUI
import TempleCore

/// One built-in action runnable from ⌘K (either by typing its name or via `>`).
struct PaletteCommand: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    let shortcut: String?
    /// Words matching outside `>` mode (word-prefix, min 3 chars). Empty means
    /// title words only; `commandModeOnly` hides sensitive/noisy commands unless
    /// the user explicitly enters `>` mode.
    let keywords: [String]
    var commandModeOnly: Bool = false
    /// Panel-opening commands (⌘N, ⌘/) close the palette themselves so
    /// OverlayFocus performs a clean panel-to-panel hand-over without dropping
    /// the original focus target.
    var closesPaletteBeforeRun: Bool = true
    let run: @MainActor () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

/// ⌘K global quick-open + command palette (U8): ranked title match over the
/// whole index, plus built-in Temple commands (word-prefix match or via `>`).
struct CommandPaletteView: View {
    @EnvironmentObject var model: AppModel
    /// Available vertical budget inside the window below the top anchor so
    /// the footer never clips below shorter windows (e.g. 600 pt).
    var maxHeight: CGFloat = .infinity
    @State private var query = ""
    @State private var cursor = PaletteCursor()
    /// Activity reorders the open-session list without AppModel publishing
    /// (B9): the open palette redraws itself when what it shows would change.
    @StateObject private var recency = RecencyRefresh()
    /// Held as `@State` (not `@StateObject`) so flipping `hoverGate.enabled`
    /// only redraws the child rows observing it and never reranks the panel.
    @State private var hoverGate = PointerHoverGate()
    /// Bumped whenever the active tab's derived `canRestart` eligibility flips.
    @State private var activeTabTick = 0
    @FocusState private var fieldFocused: Bool

    private var results: [Session] { Self.results(query, model: model) }
    private var commands: [PaletteCommand] {
        _ = activeTabTick
        return Self.commands(query, model: model)
    }

    static func isCommandMode(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(">")
    }

    static func results(_ query: String, model: AppModel) -> [Session] {
        guard !isCommandMode(query) else { return [] }
        return Array(model.paletteResults(query).prefix(40))
    }

    /// Built-in commands matching `query`. Empty query returns none so plain
    /// ⌘K stays a fast open-session switcher. `>` lists every command (and
    /// filters by substring). Outside `>` mode, requires ≥3 chars and matches
    /// word prefixes only (never triggering Keychain-sensitive actions).
    @MainActor
    static func commands(_ query: String, model: AppModel) -> [PaletteCommand] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !OpenByIDSheetModel.isSessionID(trimmed) else { return [] }
        let commandOnly = trimmed.hasPrefix(">")
        let needle = (commandOnly ? String(trimmed.dropFirst()) : trimmed)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let all = allCommands(model: model)
        if commandOnly {
            if needle.isEmpty { return all }
            let terms = needle.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
            return all.filter { command in
                let haystack = ([command.title] + command.keywords).joined(separator: " ").lowercased()
                return terms.allSatisfy { haystack.contains($0) }
            }
        }
        guard needle.count >= 3 else { return [] }
        let terms = needle.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        return all.filter { command in
            guard !command.commandModeOnly else { return false }
            let words = ([command.title] + command.keywords)
                .joined(separator: " ")
                .lowercased()
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
            return terms.allSatisfy { term in words.contains { $0.hasPrefix(term) } }
        }
    }

    @MainActor
    private static func allCommands(model: AppModel) -> [PaletteCommand] {
        let defaultAgent = model.settings.defaultAgent.displayName
        var list: [PaletteCommand] = [
            PaletteCommand(id: "cmd.new-session", title: "New \(defaultAgent) Session in Project…", symbol: "folder.badge.plus",
                           shortcut: "⌘N", keywords: ["picker"], closesPaletteBeforeRun: false) {
                model.toggleNewSessionPicker()
            },
            PaletteCommand(id: "cmd.open-folder", title: "Open Project Folder…", symbol: "folder",
                           shortcut: "⌘O", keywords: ["directory"]) {
                model.openProjectFolder()
            },
            PaletteCommand(id: "cmd.board", title: "Board", symbol: "rectangle.split.3x1",
                           shortcut: "⌘⇧B", keywords: ["kanban", "columns", "organize"]) {
                model.showBoard()
            },
            PaletteCommand(id: "cmd.history", title: "Session History", symbol: "clock.arrow.circlepath",
                           shortcut: "⌘Y", keywords: ["history", "import"]) {
                model.showHistory()
            },
            PaletteCommand(id: "cmd.archived", title: "Archived Sessions", symbol: "archivebox",
                           shortcut: "⌘⇧Y", keywords: ["archive", "restore"]) {
                model.showArchived()
            },
            PaletteCommand(id: "cmd.settings", title: "Settings", symbol: "gearshape",
                           shortcut: "⌘,", keywords: ["preferences"]) {
                model.openSessions.openSettings()
            },
            PaletteCommand(id: "cmd.toggle-sidebar",
                           title: model.sidebarVisibility.isSidebarHidden ? "Show Sidebar" : "Hide Sidebar",
                           symbol: "sidebar.leading", shortcut: "⌘B", keywords: ["sidebar", "toggle"]) {
                withAnimation { model.toggleSidebar() }
            },
            PaletteCommand(id: "cmd.toggle-open-only",
                           title: model.sidebarOptions.openOnly ? "Show Closed Sessions in Sidebar" : "Hide Closed Sessions in Sidebar",
                           symbol: "line.3.horizontal.decrease", shortcut: nil, keywords: ["filter", "sidebar"]) {
                model.setSidebarOpenOnly(!model.sidebarOptions.openOnly)
            },
            PaletteCommand(id: "cmd.home", title: "Home", symbol: "house",
                           shortcut: "⌘⇧H", keywords: ["launcher"]) {
                model.openSessions.showHome()
            },
            PaletteCommand(id: "cmd.shortcuts", title: "Keyboard Shortcuts", symbol: "keyboard",
                           shortcut: "⌘/", keywords: ["hotkeys"], closesPaletteBeforeRun: false) {
                model.toggleShortcuts()
            },
            PaletteCommand(id: "cmd.open-by-id", title: "Open Session by ID…", symbol: "arrow.uturn.forward.circle",
                           shortcut: nil, keywords: ["uuid"]) {
                model.openSessionByID()
            },
            // Only in `>` mode: manualRefresh(retryingCredentials: true) can
            // raise a Keychain prompt, so casual session queries must never run it.
            PaletteCommand(id: "cmd.refresh-usage", title: "Refresh Agent Usage Limits", symbol: "gauge.with.needle",
                           shortcut: nil, keywords: ["quota", "subscription"], commandModeOnly: true) {
                model.usage.manualRefresh(retryingCredentials: true)
            },
        ]
        if let tab = model.openSessions.activeTab, model.openSessions.canRestart(tab) {
            let tabID = tab.id
            // Scoped to `tabID` so switching tabs can never resolve a stale
            // Restart selection to a different tab.
            list.insert(PaletteCommand(id: "cmd.restart.\(tabID.uuidString)", title: RestartCopy.menuItem(tab.agent),
                                       symbol: "arrow.clockwise", shortcut: nil,
                                       keywords: ["restart", "reload"]) {
                model.openSessions.requestRestart(tabID: tabID)
            }, at: 0)
        }
        // ADR-036: remote UI appears only when a host is enabled.
        if !model.remoteHostIDs.isEmpty {
            list.append(PaletteCommand(id: "cmd.manage-hosts", title: "Manage Hosts…", symbol: "server.rack",
                                       shortcut: nil, keywords: ["hosts", "remote", "ssh"]) {
                model.showHostsManager()
            })
        }
        return list
    }

    @MainActor
    static func execute(_ command: PaletteCommand, model: AppModel) {
        if command.closesPaletteBeforeRun {
            model.commandPalettePresented = false
        }
        command.run()
    }

    /// Return: runs the highlighted command (never falling through if a
    /// selected command disappeared), opens the highlighted session (found by
    /// its id uncapped), or hands off to History / Open by ID.
    /// Outside `>` mode, a query with no matching sessions defaults to History
    /// rather than unexpectedly executing a keyword-matched command.
    @MainActor
    static func submit(_ cursor: PaletteCursor, query: String, model: AppModel) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let commands = Self.commands(query, model: model)
        if let cmdID = cursor.selectedCommandID {
            // Revalidate exact selection; if it disappeared since last draw,
            // consume Return without running a different command or session.
            guard let cmd = commands.first(where: { $0.id == cmdID }) else { return }
            execute(cmd, model: model)
            return
        }
        if isCommandMode(query) {
            guard let cmd = commands.first else { return }
            execute(cmd, model: model)
            return
        }
        let all = model.paletteResults(query)
        if !trimmed.isEmpty, all.isEmpty || cursor.onHistoryRow {
            if OpenByIDSheetModel.isSessionID(trimmed) { model.openPastedSessionID(trimmed) }
            else { model.searchHistory(trimmed) }
            return
        }
        let session: Session?
        if let id = cursor.selectedID {
            session = all.first { $0.id == id }
        } else {
            session = all.first
        }
        guard let session else { return }
        model.openPaletteResult(session)
    }

    var body: some View {
        // One ranking pass per render: the palette re-renders on every title
        // tick while it's open, and a typed query ranks the whole index.
        let results = self.results
        let commands = self.commands
        let commandMode = Self.isCommandMode(query)
        let selection = cursor.index(in: results)
        let selectedCommand = cursor.selectedCommandID
            ?? (commandMode ? commands.first?.id : nil)
        let historyRow = !trimmedQuery.isEmpty && !commandMode
        let historyRowSelected = cursor.onHistoryRow
            || (historyRow && results.isEmpty && selectedCommand == nil)
        let totalRows = results.count + commands.count
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                TextField("Jump to a session or type > for commands…", text: $query)
                    .plainCommandField()
                    .font(.system(size: 20))
                    .focused($fieldFocused)
                    .onChange(of: fieldFocused) { _, isFocused in
                        if isFocused { OverlayFocus.suppressActiveFieldEditor(in: NSApp.keyWindow) }
                    }
                    .onSubmit(openSelected)
                    .onChange(of: query) {
                        hoverGate.suppress()
                        cursor = PaletteCursor()
                        cursor.anchor(in: self.results, commands: self.commands, commandMode: Self.isCommandMode(query))
                        watchRecency()
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Divider()

            if totalRows == 0, historyRow {
                // ⌘K only knows Temple's sessions. Its dead end points at the
                // door: the one row opens History already searching for it.
                SearchHistoryRow(query: trimmedQuery, selected: true, hoverGate: hoverGate) { searchHistory() }
                    .frame(height: Self.rowHeight)
                    .padding(.vertical, Self.listPadding)
            } else if totalRows == 0 {
                Text(commandMode ? "No matching commands" : "No open sessions")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            } else {
                ScrollViewReader { proxy in
                    // Hug the rows (a ScrollView greedily fills its proposal,
                    // leaving dead space under short result lists); scroll
                    // only past the cap — budgeted against `maxHeight` so the
                    // pinned History row and footer never fall below a 600 pt window.
                    let pinnedHistory = historyRow && !results.isEmpty
                    let listBudget = Self.listHeightBudget(maxHeight: maxHeight, pinnedHistoryRow: pinnedHistory)
                    let desiredList = CGFloat(totalRows + (historyRow && results.isEmpty ? 1 : 0)) * Self.rowHeight + 2 * Self.listPadding
                    ScrollView {
                        // A plain VStack (≤40 cheap rows): LazyVStack left
                        // already-materialized rows with a stale `selected`
                        // highlight when arrowing (two rows lit at once).
                        VStack(spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, session in
                                PaletteResultRow(session: session,
                                                 selected: idx == selection,
                                                 hoverGate: hoverGate) {
                                    cursor.select(session)
                                    openSelected()
                                }
                                .frame(height: Self.rowHeight)
                                .id(AnyHashable(session.id))
                            }
                            if historyRow, results.isEmpty {
                                // Outside `>` mode, History stays first when no
                                // session matches so Return still searches History.
                                SearchHistoryRow(query: trimmedQuery, selected: historyRowSelected,
                                                 hoverGate: hoverGate) { searchHistory() }
                                    .frame(height: Self.rowHeight)
                                    .id(AnyHashable("temple.palette.history"))
                            }
                            ForEach(commands) { command in
                                PaletteCommandRow(command: command,
                                                  selected: command.id == selectedCommand,
                                                  hoverGate: hoverGate) {
                                    // Route clicks through the same exact-ID
                                    // validation Return uses so a stale row
                                    // can never fire after eligibility changed.
                                    var picked = PaletteCursor()
                                    picked.selectCommand(command.id)
                                    Self.submit(picked, query: query, model: model)
                                }
                                .frame(height: Self.rowHeight)
                                .id(AnyHashable(command.id))
                            }
                        }
                        .padding(.vertical, Self.listPadding)
                    }
                    .frame(height: min(desiredList, listBudget))
                    // No scroller: with "Show scroll bars: Always" (or a mouse attached) it
                    // took a strip at the right edge, and the rows' highlight sat
                    // twice as far from the right side as the left, clipped square
                    // until the first scroll. The half row at the bottom says more
                    // are below; the keys and the wheel scroll it.
                    .scrollIndicators(.never)
                    .onChange(of: cursor) {
                        if let cmdID = cursor.selectedCommandID {
                            proxy.scrollTo(AnyHashable(cmdID), anchor: .center)
                        } else if cursor.onHistoryRow, results.isEmpty {
                            proxy.scrollTo(AnyHashable("temple.palette.history"), anchor: .center)
                        } else if !cursor.onHistoryRow, let id = cursor.selectedID {
                            proxy.scrollTo(AnyHashable(id), anchor: .center)
                        }
                    }
                }
                if historyRow, !results.isEmpty {
                    Divider()
                    // Archived and outside sessions are never in ⌘K, so a
                    // query always has a way on to History: the last row,
                    // under the list rather than in it, so it never scrolls
                    // away. ↓ past the last result reaches it.
                    SearchHistoryRow(query: trimmedQuery, selected: historyRowSelected,
                                     hoverGate: hoverGate) { searchHistory() }
                        .frame(height: Self.rowHeight)
                        .padding(.vertical, Self.listPadding)
                }
            }
            Divider()
            PanelFooterHint(text: Self.footerHint(commandMode: commandMode, commandSelected: selectedCommand != nil))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .frame(width: Self.width)
        .panelChrome()
        .background {
            if let tab = model.openSessions.activeTab, tab.kind == .session {
                ActiveTabRestartObserver(openSessions: model.openSessions, tab: tab) { activeTabTick &+= 1 }
            }
        }
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                hoverGate.pointerMoved(to: point)
            }
        }
        // The field takes the keyboard when it mounts, and gives it back when
        // the palette goes: OverlayFocus owns both (a terminal holding the
        // responder is a raw AppKit view SwiftUI focus cannot take it from).
        .onAppear {
            hoverGate.suppress()
            // The highlight is a session from the first draw on, never "row 0".
            cursor.anchor(in: results, commands: commands, commandMode: commandMode)
            watchRecency()
        }
        // A redraw can drop the highlighted session or command (its tab closed
        // or exited): re-anchor so the highlight always matches a live row.
        .onChange(of: results.map(\.id)) {
            cursor.anchor(in: results, commands: commands, commandMode: commandMode)
        }
        .onChange(of: commands.map(\.id)) {
            cursor.anchor(in: results, commands: commands, commandMode: commandMode)
        }
        // ⇧ with an arrow is the field's: it selects text.
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            hoverGate.suppress()
            move(1); return .handled
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            hoverGate.suppress()
            move(-1); return .handled
        }
        .onKeyPress(.escape) { model.commandPalettePresented = false; return .handled }
    }

    /// Fixed row height so the list height is exact. One line a row, the
    /// ⌃⇥ switcher's (design audit, 2026-11: the same sessions were two-line
    /// rows here and one-line rows there).
    private static let rowHeight: CGFloat = TabSwitcherHUD.rowHeight
    /// Symmetric vertical breathing room between the search divider, the
    /// inset row pills, and the bottom edge of the panel.
    private static let listPadding: CGFloat = 6
    /// Nine and a half rows before the list scrolls: the half row says
    /// there are more.
    private static let listCap: CGFloat = rowHeight * 9.5 + 2 * listPadding
    /// ⌘N's width too: the two are visual siblings.
    static let width: CGFloat = 680

    /// Chrome reserved above/below the scrolling list: header (~60 pt),
    /// footer (~34 pt), dividers (2 pt), plus the pinned History row (55 pt)
    /// when shown.
    static func listHeightBudget(maxHeight: CGFloat, pinnedHistoryRow: Bool) -> CGFloat {
        guard maxHeight.isFinite else { return listCap }
        let chrome: CGFloat = 96 + (pinnedHistoryRow ? rowHeight + 2 * listPadding + 1 : 0)
        return max(rowHeight * 2, min(listCap, maxHeight - chrome))
    }

    /// The key legend at the panel's foot, as the switchers' "Release ⌃ to
    /// switch" is: derives the Return verb from whether a command row is
    /// selected so ordinary searches that highlight a command still read
    /// "↩ to run".
    static func footerHint(commandMode: Bool, commandSelected: Bool = false) -> String {
        if commandMode {
            return "↑↓ to move · ↩ to run · esc to close"
        }
        let returnVerb = commandSelected ? "↩ to run" : "↩ to open"
        return "↑↓ to move · \(returnVerb) · > for commands · esc to close"
    }

    private func move(_ delta: Int) {
        let commandMode = Self.isCommandMode(query)
        cursor.move(delta, in: results, commands: commands, historyRow: !trimmedQuery.isEmpty && !commandMode)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Watch what this query shows: a typed search orders closed sessions
    /// by their activity (ties in rank), which moves while the palette is
    /// open. Open sessions follow visits, which do not. Restarted per query.
    private func watchRecency() {
        let query = self.query
        recency.watch(model.overlay) { [weak model] in
            AnyHashable(model.map { Self.results(query, model: $0).map(\.id) } ?? [])
        }
    }

    private func openSelected() {
        Self.submit(cursor, query: query, model: model)
    }

    /// A whole session id opens it (Open a session by id); anything else
    /// searches History.
    private func searchHistory() {
        if OpenByIDSheetModel.isSessionID(trimmedQuery) { model.openPastedSessionID(trimmedQuery) }
        else { model.searchHistory(trimmedQuery) }
    }
}

/// The palette's highlight, held as a session id rather than a row index:
/// the list can reorder between a draw and Return (activity after the rank
/// freeze redraws nothing), and an index would then open whichever session
/// slid into that row. The highlight drawn and the session Return opens are
/// both `selected(in:)` of the same id.
///
/// Below the results, a typed query has one more row, "Search history for
/// …" (`onHistoryRow`); it is reached with ↓ from the last result and left
/// with ↑.
struct PaletteCursor: Equatable {
    private(set) var selectedID: SessionKey?
    /// A built-in command row is highlighted instead of a session.
    private(set) var selectedCommandID: String?
    /// The trailing "Search history for …" row is highlighted, not a session.
    private(set) var onHistoryRow = false

    /// The highlighted result row: the selected session where it is listed,
    /// else the first; nil while a command or the history row has the highlight.
    func index(in results: [Session]) -> Int? {
        guard !results.isEmpty, !onHistoryRow, selectedCommandID == nil else { return nil }
        return selectedID.flatMap { id in results.firstIndex { $0.id == id } } ?? 0
    }

    func selected(in results: [Session]) -> Session? { index(in: results).map { results[$0] } }

    /// Pin the highlight to the session (or command) it is drawn on.
    /// If a previously selected command disappears (e.g. active tab changed or
    /// exited while `> restart` was open), its stale ID is kept rather than
    /// silently reassigned to another command: nothing highlights and Return
    /// does nothing until the user moves or edits the query.
    mutating func anchor(in results: [Session], commands: [PaletteCommand] = [], commandMode: Bool = false) {
        if let cmd = selectedCommandID {
            // Keep both live and stale command IDs intact; never silently
            // substitute another command (such as another tab's Restart).
            _ = cmd
            return
        }
        if commandMode {
            onHistoryRow = false
            selectedID = nil
            selectedCommandID = commands.first?.id
            return
        }
        guard !onHistoryRow else { return }
        if !results.isEmpty {
            selectedID = selected(in: results)?.id
        } else {
            selectedID = nil
        }
    }

    mutating func select(_ session: Session) {
        selectedID = session.id
        selectedCommandID = nil
        onHistoryRow = false
    }

    mutating func selectCommand(_ id: String) {
        selectedCommandID = id
        selectedID = nil
        onHistoryRow = false
    }

    /// - Parameter historyRow: the trailing history row is showing.
    /// Row order:
    /// - When `results` is non-empty: `[sessions..., commands..., (historyRow)]`
    /// - When `results` is empty and `historyRow` is true: `[historyRow, commands...]`
    ///   (so History stays first and Return searches History by default).
    mutating func move(_ delta: Int, in results: [Session], commands: [PaletteCommand] = [], historyRow: Bool = false) {
        let total = results.count + commands.count + (historyRow ? 1 : 0)
        guard total > 0 else { return }
        let historyFirst = results.isEmpty && historyRow
        let current: Int
        if historyFirst {
            if let cmd = selectedCommandID, let idx = commands.firstIndex(where: { $0.id == cmd }) {
                current = 1 + idx
            } else {
                current = 0
            }
        } else if onHistoryRow {
            current = results.count + commands.count
        } else if let cmd = selectedCommandID, let idx = commands.firstIndex(where: { $0.id == cmd }) {
            current = results.count + idx
        } else if let idx = index(in: results) {
            current = idx
        } else {
            current = 0
        }
        let next = max(0, min(total - 1, current + delta))
        if historyFirst {
            if next == 0 {
                selectedID = nil
                selectedCommandID = nil
                onHistoryRow = true
            } else {
                selectCommand(commands[next - 1].id)
            }
        } else if next < results.count {
            select(results[next])
        } else if next < results.count + commands.count {
            selectCommand(commands[next - results.count].id)
        } else {
            selectedID = nil
            selectedCommandID = nil
            onHistoryRow = true
        }
    }
}

/// Observes the active tab's derived `canRestart(tab)` eligibility across both
/// `tab` and `openSessions` (including `restartingTabIDs`, `isProvisional`,
/// `remote.handle`, `hasLiveProcess`), notifying only when the Boolean flips.
private struct ActiveTabRestartObserver: View {
    @ObservedObject var openSessions: OpenSessionsModel
    @ObservedObject var tab: SessionTab
    let onChange: () -> Void
    @State private var lastEligible: Bool?

    var body: some View {
        let eligible = openSessions.canRestart(tab)
        Color.clear
            .onAppear { lastEligible = eligible }
            .onChange(of: eligible) { _, next in
                if lastEligible != next {
                    lastEligible = next
                    onChange()
                }
            }
    }
}

/// ⌘K's last row for a typed query: "Search history for “x”". Lit like a
/// selected result when it is what Return does: always when nothing matches
/// (it is the only row), else when the cursor is on it.
private struct SearchHistoryRow: View {
    let query: String
    let selected: Bool
    @ObservedObject var hoverGate: PointerHoverGate
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        // A pasted session id: open that session, here or on a host.
        let isID = OpenByIDSheetModel.isSessionID(query)
        HStack(spacing: 10) {
            Image(systemName: isID ? "arrow.uturn.forward.circle" : "clock.arrow.circlepath")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(isID ? "Open session \(query.prefix(8))…" : "Search history for “\(query)”")
                .font(.system(size: 15))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .panelRow(selected: selected, hovering: hovering && hoverGate.enabled)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: action)
    }
}

/// One built-in command row in ⌘K.
private struct PaletteCommandRow: View {
    let command: PaletteCommand
    let selected: Bool
    @ObservedObject var hoverGate: PointerHoverGate
    let run: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: command.symbol)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(command.title)
                .font(.system(size: 15, weight: selected ? .medium : .regular))
                .lineLimit(1)
            Spacer(minLength: 8)
            if let shortcut = command.shortcut {
                Text(shortcut)
                    .font(.system(size: 12))
                    .foregroundStyle(Palette.quietText)
            }
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .panelRow(selected: selected, hovering: hovering && hoverGate.enabled)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: run)
    }
}

/// One palette result. Hover shows its own subtle fill without moving the
/// keyboard selection — the pointer resting on a row must never change what
/// Return opens mid-typing.
private struct PaletteResultRow: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let session: Session
    let selected: Bool
    @ObservedObject var hoverGate: PointerHoverGate
    let open: () -> Void

    @State private var hovering = false

    var body: some View {
        // A row with no folder opens History instead of a tab: it says so,
        // dimmed, rather than looking like a session Return would resume.
        let openable = model.canOpenFromPalette(session)
        let openTab = model.openSessions.openTab(for: session.id)
        // The ⌃⇥ switcher's line: badge, title, where it lives, then its state
        // at the trailing edge (matching SessionRow, TabSwitcherHUD and History).
        HStack(spacing: 8) {
            Group {
                if let agent = session.agent {
                    if let openTab {
                        ObservingTab(openTab) { tab in
                            WorkingMark(agent: agent, size: 16, working: tab.agentReportsWorking)
                                .grayscale(tab.activity.isExited ? 1 : 0)
                        }
                    } else {
                        AgentBadge(agent: agent, size: 16)
                    }
                }
            }
            .frame(width: 18)
            // The title takes every point the project name doesn't need
            // (TitleMetaLayout): a 260 pt flexible frame on the name cut
            // titles off ~200 pt short of it (UX audit, 2026-12).
            TitleMetaLayout(spacing: 12, metaCap: 260) {
                Text(model.displayTitle(session))
                    .font(.system(size: 15, weight: selected ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Group {
                    if let project = session.project {
                        ProjectNameLabel(key: project, font: .system(size: 13), hostFont: .system(size: 12),
                                         nameStyle: AnyShapeStyle(.secondary))
                    } else {
                        Text(openable ? "No project" : "No folder on record · opens in History")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
            }
            // The trailing 10pt dot slot on every row (open and closed), so
            // project names share one trailing column in mixed lists.
            FixedSlot(width: 10, height: 10) {
                if let openTab {
                    ObservingTab(openTab) { tab in
                        let moving = WorkingMark.moves(working: tab.agentReportsWorking, reduceMotion: reduceMotion)
                        if tab.activity.showsDot && !(tab.activity == .running && moving) {
                            ActivityDot(state: tab.activity, size: 8)
                        }
                    }
                }
            }
        }
        .opacity(openable ? 1 : 0.55)
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .panelRow(selected: selected, hovering: hovering && hoverGate.enabled, mark: TabColorMark.color(for: session.id, in: model))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: open)
    }
}
