import SwiftUI
import AppKit
import TempleCore
import TempleTerminalAPI

/// The History tab: every session Temple or the disk knows about, by day,
/// one status per row (ADR-031) — and the one door through which outside
/// sessions join (Import) and archived ones come back (Restore).
///
/// Built on `ScrollView` + `LazyVStack` with the selection held in
/// `HistoryModel`, not on `List`: `List` has never been used under
/// `MainContentView`, and a detail-pane view that makes SwiftUI rewrap the
/// split view silently breaks the sidebar's titlebar inset (AGENTS.md). For
/// the same reason nothing here uses `.fixedSize`, `.allowsHitTesting` or
/// `layoutPriority`; the selection bar floats in a `ZStack` over the list,
/// the banner is a plain row.
///
/// The page observes `HistoryModel` only, not the app model: every row is
/// prepared by the projection, so drawing one looks nothing up.
///
/// Keys (arrows, Return, Esc, ⌘A/⌘I/⌘R/⌘C/⌘F/⌘⌫) are handled by RootView's
/// KeyCatcher while this tab is active (HistoryKeys). Arrows, Return and Esc
/// drive the list from the search field too; the field keeps every key that
/// edits or selects its text (⌘A included), and the list's ⌘A/⌘C/⌘⌫ act on
/// rows once a click on a row, or Tab, has taken the keyboard out of the
/// field. Every key stands aside when some other field (sidebar search, a
/// chip rename) has it.
struct HistoryTabView: View {
    @ObservedObject var history: HistoryModel
    @Environment(\.undoManager) private var undoManager

    @FocusState private var searchFocused: Bool
    /// The detail pane's width — what it offers, never what the page's own
    /// content would like — nil until measured (`PageWidthMemory`).
    @State private var width: CGFloat? = PageWidthMemory.last

    /// The page caps at this width and centres beyond it.
    static let pageWidth = PageChrome.pageWidth
    static let gutter = PageChrome.gutter
    /// A row's own inset; the list column is this much wider than the header
    /// column so row text lines up with the title above it.
    static let rowInset: CGFloat = 12
    static let rowHeight: CGFloat = 34
    /// The sticky day header. A row the keyboard moves to is scrolled clear
    /// of it, not merely onto the screen underneath it.
    static let dayHeaderHeight: CGFloat = 30

    /// How the toolbar lays out, by the pane's width: one row when it fits
    /// (1000 pt and up); else search on its own row with the scope and the
    /// filters under it; under 692 pt the two filter menus become one. The
    /// compact scope control is 344 pt, the narrowest at which "Not in
    /// Temple" is not cut, and 692 is where it, both menus, their spacing
    /// and the gutters still fit.
    enum Tier: Equatable { case narrow, compact, wide }

    static func tier(paneWidth: CGFloat) -> Tier {
        paneWidth < 692 ? .narrow : paneWidth < 1000 ? .compact : .wide
    }

    /// The project and branch column of a row, by the pane's width: hidden
    /// under 600 pt, a fixed width otherwise, so it truncates before the
    /// title does and never pushes the status column out. Wide, it is 180
    /// pt, as it always was, and 240 pt only while a project on a host is
    /// listed (`hostListed`), so "name @host" fits.
    static func metaWidth(paneWidth: CGFloat, hostListed: Bool = false) -> CGFloat? {
        paneWidth < 600 ? nil : paneWidth < 1000 ? 120 : hostListed ? 240 : 180
    }

    private var paneWidth: CGFloat { width ?? PageChrome.pageWidth }
    private var tier: Tier { Self.tier(paneWidth: paneWidth) }

    var body: some View {
        // The pane is measured from outside the page, by what it offers: a
        // reader in the page's own background reported the page's inflated
        // width once its content overflowed, the toolbar never compacted, and
        // the oversized page pushed the split view (and the sidebar) left.
        // Clipped, so nothing on the page can ever widen the pane.
        GeometryReader { pane in
            VStack(alignment: .leading, spacing: 0) {
                column(top, inset: Self.gutter)
                content
            }
            .frame(width: pane.size.width, height: pane.size.height, alignment: .top)
            .clipped()
            .onAppear { recordWidth(pane.size.width) }
            .onChange(of: pane.size.width) { _, new in recordWidth(new) }
        }
        // The split view's own detail grey is not windowBackgroundColor, which
        // the sticky day headers are painted in: in dark the headers showed as
        // a lighter band. Paint the page so the two agree by construction —
        // keeping `ignoresSafeAreaEdges: []` so the page background never
        // covers MainContentView's titlebar tab trough and hairline above it.
        .background(Palette.panelBackground, ignoresSafeAreaEdges: [])
        .onAppear {
            history.activate()
            FieldFocus.claim { searchFocused = true }
        }
        .onDisappear {
            history.searchFieldFocused = false
            history.deactivate()
        }
        // The key router tells this field from any other by this flag.
        .onChange(of: searchFocused) { _, focused in
            history.searchFieldFocused = focused
            // By now the field's editor is the first responder: its delegate
            // is History's search control, which Restore's ⌘Z needs to tell
            // from every other field (HistoryModel.searchControl).
            let window = NSApp.keyWindow ?? NSApp.mainWindow
            if focused, let control = (window?.firstResponder as? NSTextView)?.delegate as? NSControl {
                history.searchControl = control
            }
        }
        .onChange(of: history.focusSearchRequest) {
            FieldFocus.claim { searchFocused = true }
        }
        // A click on a row, or Tab from the field: the list has the keyboard,
        // taken from whichever field held it (HistoryListFocus).
        .onChange(of: history.focusListRequest) {
            searchFocused = false
            HistoryListFocus.take(in: NSApp.keyWindow)
        }
        .alert(history.pendingImport?.title ?? "",
               isPresented: Binding(get: { history.pendingImport != nil },
                                    set: { if !$0 { history.cancelImport() } }),
               presenting: history.pendingImport) { request in
            Button("Cancel", role: .cancel) { history.cancelImport() }
            Button(request.confirmLabel) {
                Task { await history.confirmImport(request, undoManager: undoManager) }
            }
            .keyboardShortcut(.defaultAction)
        } message: { request in
            Text(request.message)
        }
        .alert(history.importFailure?.title ?? "",
               isPresented: Binding(get: { history.importFailure != nil },
                                    set: { if !$0 { history.importFailure = nil } }),
               presenting: history.importFailure) { _ in
            Button("OK") { history.importFailure = nil }
                .keyboardShortcut(.defaultAction)
        } message: { failure in
            Text(failure.message)
        }
    }

    private func recordWidth(_ measured: CGFloat) {
        PageWidthMemory.last = measured
        if width != measured { width = measured }
    }

    /// One centred, capped column — the header's and the list's widths agree,
    /// and so does Settings' (PageChrome's `pageColumn`).
    private func column<V: View>(_ view: V, inset: CGFloat) -> some View {
        view.pageColumn(pageWidth: width, inset: inset)
    }

    // MARK: Header & toolbar

    private var top: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.top, PageChrome.top)
                .padding(.bottom, 18)
            toolbar
            if history.justArchivedChip != nil || history.filteredProjectIsArchived {
                narrowedLine
                    .padding(.top, 8)
            }
            if let host = history.page.host {
                peerLine(host)
            } else if let hosts = bridgeHosts {
                // This Mac: "Not here? Look on …" when a search found
                // little. Open Session by ID… is in the header, beside
                // Refresh: on a line of its own it sat orphaned under the
                // filters.
                HStack(spacing: 8) {
                    bridgeLine(hosts)
                    Spacer(minLength: 0)
                }
                .padding(.top, 8)
            }
            if case .reading(let read, let total) = history.readState {
                readingLine(read: read, total: total)
                    .padding(.top, 8)
            }
            ForEach(history.storeFailures, id: \.self) { failure in
                failureBanner(failure)
                    .padding(.top, 8)
            }
        }
        .padding(.bottom, 10)
    }

    private var header: some View {
        PageHeader(title: "History", subtitle: Text(subtitle)) { EmptyView() }
    }

    /// What is in the box, not what is showing. A host's page says whose
    /// list it is and when it was read, in one phrasing.
    private var subtitle: String {
        if let host = history.page.host {
            let name = host.displayName
            let state = history.peerPages[host]
            if state?.reading == true { return "Sessions on \(name) · reading its Temple…" }
            guard let state, let at = state.readAt, state.listing != nil else { return "Sessions on \(name)" }
            var line = "Sessions on \(name) · from its Temple, read \(PageChrome.relative(at, now: Date()))"
            if let skipped = state.listing?.skipped, skipped > 0 {
                line += " · \(skipped.formatted()) not listed: no folder or agent recorded"
            }
            return line
        }
        // No counts (design audit, 2026-11): they repeated the tabs, and the
        // list says how much there is.
        return "Every \(Agent.allCases.map(\.displayName).formatted(.list(type: .and))) session on this Mac"
    }

    /// Search, the two tabs, Filter and More (design audit, 2026-11: seven
    /// controls on two rows became four on one). Only the narrowest pane
    /// takes a second row.
    @ViewBuilder
    private var toolbar: some View {
        let hosted = !history.enabledHosts().isEmpty
        // A host's page has the machine menu and wider tabs: under 1000 pt
        // one row doesn't hold them (676 pt of controls in 644).
        if tier == .narrow || (hosted && tier == .compact) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if hosted { pageMenu }
                    searchField(minWidth: 160)
                }
                HStack(spacing: 8) {
                    scopePicker
                    Spacer(minLength: 8)
                    filterMenu
                    moreMenu
                }
            }
        } else {
            HStack(spacing: tier == .wide ? 10 : 8) {
                if hosted { pageMenu }
                searchField(minWidth: 160)
                scopePicker
                filterMenu
                moreMenu
            }
        }
    }

    /// What isn't a filter and isn't used every visit: when the list was
    /// read, reading it again, and opening a session by its id. They were a
    /// line of bold text over the toolbar.
    private var moreMenu: some View {
        Menu {
            if history.page.host == nil, let last = history.lastUpdated {
                Text("Updated \(PageChrome.relative(last, now: Date()))")
            }
            Button("Refresh") { history.refresh() }
                .keyboardShortcut("r", modifiers: .command)
            if history.page.host == nil {
                Divider()
                Button("Open Session by ID…") { history.openByID(.local) }
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuIndicator(.hidden)
        .modifier(FlatToolbarMenu(width: 34))
        .help("More")
    }

    private func searchField(minWidth: CGFloat) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            // Debounced into `history.query` by the model: a projection per
            // keystroke resets the selection under fast typing for nothing.
            TextField("Search history", text: $history.draft)
                .plainCommandField()
                .font(.system(size: 13))
                .focused($searchFocused)
                .onChange(of: searchFocused) { _, isFocused in
                    if isFocused { OverlayFocus.suppressActiveFieldEditor(in: NSApp.keyWindow) }
                }
            if !history.draft.isEmpty {
                Button {
                    history.clearSearch()
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .frame(minWidth: minWidth, maxWidth: .infinity)
        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    /// Two tabs: everything, and what is put away (design audit, 2026-11).
    /// In Temple and Not in Temple are in Filter: they named Temple's own
    /// bookkeeping, and most days nearly every session is in Temple. Either
    /// of them is a narrowing of All, so All stays lit. Picking a tab clears
    /// the "Archived just now" chip.
    private var scopePicker: some View {
        FlatSegmentedPicker(label: "Show",
                            selection: Binding(get: { history.scope == .archived ? .archived : .all },
                                               set: { history.pickScope($0) }),
                            options: [HistoryScope.all, .archived],
                            optionTitle: { [page = history.page] in $0.label(on: page) },
                            width: history.page.host != nil ? 210 : 170,
                            // The lit tab clicked again: All drops In Temple or Not in
                            // Temple, Archived the "Archived just now" chip.
                            onReselect: { history.pickScope($0) })
    }

    /// Whose sessions the page shows: this Mac's (History as it always
    /// was) or a host's, which reads that host's Temple when chosen. Only
    /// with a host enabled; no host is contacted to build it.
    private var pageMenu: some View {
        Menu {
            Picker("", selection: $history.page) {
                Text("This Mac").tag(HistoryPage.thisMac)
                Divider()
                ForEach(history.enabledHosts(), id: \.self) { host in
                    if history.noTempleHosts.contains(host) {
                        Text("\(host.displayName)    no Temple, open by id only").tag(HistoryPage.host(host))
                    } else {
                        Text(host.displayName).tag(HistoryPage.host(host))
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Text(pageMenuTitle).lineLimit(1)
        }
        .menuIndicator(.visible)
        // Grows with the host's name (the search field beside it gives way),
        // up to what the wide row has at its narrowest (944 pt: 190 + 220 +
        // 390 + 110 + gaps); a longer name is in full in the subtitle and
        // the tooltip.
        .modifier(FlatToolbarMenu(width: min(190, max(130, Self.textWidth(pageMenuTitle) + 44))))
        .help(history.page.host.map { "Showing the sessions in Temple on \($0.displayName). Choose whose sessions to show." }
              ?? "Whose sessions to show: this Mac's, or the sessions in Temple on a host")
    }

    private var pageMenuTitle: String { history.page.host?.displayName ?? "This Mac" }

    /// A label's width at the toolbar menus' 12.5 pt.
    static func textWidth(_ text: String) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12.5)]).width)
    }

    /// On This Mac, a search that finds little points at the hosts whose
    /// Temple may have it. Nothing is contacted until one is clicked.
    private var bridgeHosts: [HostID]? {
        guard !history.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              history.visibleRows.count <= 3 else { return nil }
        let hosts = history.enabledHosts().filter { !history.noTempleHosts.contains($0) }
        return hosts.isEmpty ? nil : hosts
    }

    private func bridgeLine(_ hosts: [HostID]) -> some View {
        HStack(spacing: 6) {
            Text("Not here? Look on")
            ForEach(Array(hosts.enumerated()), id: \.element) { index, host in
                if index > 0 { separator }
                Button(host.displayName) { history.page = .host(host) }
                    .buttonStyle(.neutralLink)
                    .help("Show the sessions in Temple on \(host.displayName)")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    /// A host's page: what reading its Temple came to when it listed
    /// nothing, above this Mac's own rows for the host (never in their
    /// place), and the way to open a session by id.
    @ViewBuilder
    private func peerLine(_ host: HostID) -> some View {
        let name = host.displayName
        let problem = history.peerPages[host]?.problem
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let problem {
                Text(Self.peerProblem(problem, host: name))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                Spacer(minLength: 0)
            }
            openByIDLink(host)
        }
        .font(.system(size: 11.5))
        .foregroundStyle(.secondary)
        .padding(.top, 8)
    }

    /// File ▸ Open Session by ID…, on this page's machine.
    private func openByIDLink(_ host: HostID) -> some View {
        Button("Open Session by ID…") { history.openByID(host) }
            .buttonStyle(.neutralLink)
            .font(.system(size: 11.5))
            .help(host.isLocal ? "Open a session on this Mac by its ID"
                  : "Open a session on \(host.displayName) by its ID, when this list doesn't show it")
    }

    /// The design's lines (section 1, Failures), one per answer.
    static func peerProblem(_ problem: PeerRead, host: String) -> String {
        switch problem {
        case .listed: ""
        case .noTemple: "No Temple on \(host), so its sessions can't be listed. You can still open one by id."
        case .noReader: "Temple can't list sessions on \(host): sqlite3 isn't installed there. You can still open one by id."
        case .needsOpen: "Temple on \(host) needs to be opened once before its sessions can be read."
        case .incompatible: "Temple on \(host) keeps its sessions in a form this version can't read. Updating Temple on both Macs usually fixes this."
        case .tooLarge: "Temple on \(host) has too many sessions to list here, so none are shown. You can still open one by id."
        case .unreadable(let line): "Temple on \(host) couldn't be read: \(line). Refresh to try again."
        case .unreachable(let line): "Couldn't reach \(host): \(line)"
        }
    }

    /// Counts are over every row, not the filtered view.
    private var agentPicker: some View {
        Picker("", selection: $history.agentFilter) {
            Text("Any agent").tag(Agent?.none)
            ForEach(Agent.allCases, id: \.self) { agent in
                Text("\(agent.displayName) (\((history.agentCounts[agent] ?? 0).formatted()))")
                    .tag(Agent?.some(agent))
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    private var projectPicker: some View {
        Picker("", selection: $history.projectKeyFilter) {
            Text("Any project").tag(ProjectKey?.none)
            ForEach(history.projects, id: \.key) { project in
                Text("\(project.displayName) — \(project.parentFolder)")
                    .tag(ProjectKey?.some(project.key))
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    /// Agent, project and Temple membership in one menu, labelled with what
    /// is filtered ("Claude Code · raven") or "Filter".
    private var filterMenu: some View {
        Menu {
            Section("Agent") { agentPicker }
            Section("Project") { projectPicker }
            Section("Sessions") { membershipPicker }
        } label: {
            Text(Self.filterLabel(agent: history.agentFilter, project: history.projectKeyFilter,
                                  membership: membershipFilter?.label(on: history.page)))
                .lineLimit(1)
        }
        .menuIndicator(.visible)
        .modifier(FlatToolbarMenu(width: 110))
    }

    /// In Temple or Not in Temple, when one of them narrows the page.
    private var membershipFilter: HistoryScope? {
        history.scope == .inTemple || history.scope == .notInTemple ? history.scope : nil
    }

    private var membershipPicker: some View {
        Picker("", selection: Binding(get: { membershipFilter },
                                      set: { history.pickScope($0 ?? .all) })) {
            Text("Any session").tag(HistoryScope?.none)
            ForEach([HistoryScope.inTemple, .notInTemple]) { scope in
                Text(scope.label(on: history.page)).tag(HistoryScope?.some(scope))
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }

    static func filterLabel(agent: Agent?, project: ProjectKey?, membership: String? = nil) -> String {
        let names = [agent?.displayName, project?.displayName, membership].compactMap { $0 }
        return names.isEmpty ? "Filter" : names.joined(separator: " · ")
    }

    /// The "Archived just now" chip and the archived project's Restore, each
    /// where one applies. ("Showing 173 of 3,812" went with the counts.)
    private var narrowedLine: some View {
        HStack(spacing: 6) {
            if let chip = history.justArchivedChip {
                HStack(spacing: 4) {
                    Text("Archived just now · \(chip.count.formatted())")
                    Button {
                        history.clearChip()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .frame(width: 12, height: 12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Palette.controlFill, in: Capsule())
                .help("The sessions Temple archived during this run. Clear it to see everything archived.")
            }
            if let project = history.projectKeyFilter, history.filteredProjectIsArchived {
                if history.justArchivedChip != nil { separator }
                Text("\(project.displayName) is archived")
                separator
                Button("Restore project") { history.restoreProject(project, undoManager: undoManager) }
                    .buttonStyle(.neutralLink)
                    .help("Puts \(project.displayName) back in the sidebar with every session you have not archived yourself.")
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }

    private var separator: some View {
        Text("·").foregroundStyle(.tertiary)
    }

    private func readingLine(read: Int, total: Int?) -> some View {
        HStack(spacing: 6) {
            ProgressView()
                .controlSize(.mini)
            Text(total.map { "Reading sessions on disk… \(read.formatted()) of \($0.formatted())" }
                 ?? "Reading sessions on disk…")
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    /// Surfaces the store's error as thrown; never diagnoses it (AGENTS.md).
    private func failureBanner(_ failure: HistoryModel.StoreFailure) -> some View {
        let failed = Set(history.storeFailures.filter { $0.host == failure.host }.map(\.agent))
        let others = Agent.allCases.filter { !failed.contains($0) }
        let byAgent = history.snapshot.counts.hostAgents[failure.host] ?? [:]
        let shown = others.reduce(0) { $0 + (byAgent[$1] ?? 0) }
        let names = others.map(\.displayName).formatted(.list(type: .and))
        let place = failure.host.isLocal ? "" : " on \(failure.host.displayName)"
        var text = "Couldn't read the \(failure.agent.displayName) session store\(place): \(failure.message)"
        if !others.isEmpty { text += " Showing \(shown.formatted()) \(names) sessions." }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
            Text(text)
                .font(.system(size: 12))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline))
    }

    // MARK: List

    /// The bar floats over whichever is showing, list or empty state: an
    /// import can empty the view it was made from ("Not in Temple", all of it
    /// imported), and its Undo must not go with the rows.
    private var content: some View {
        ZStack(alignment: .bottom) {
            if history.visibleRows.isEmpty {
                column(emptyState, inset: Self.gutter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            } else {
                list
            }
            bottomBar
        }
    }

    private var list: some View {
        let actions = HistoryRowActions(history: history)
        let metaWidth = Self.metaWidth(paneWidth: paneWidth,
                                       hostListed: history.visibleRows.contains { !$0.host.isLocal })
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(history.groups) { group in
                        Section {
                            ForEach(group.sessions) { session in
                                HistoryPageRow(inputs: history.rowInputs(session), metaWidth: metaWidth, actions: actions)
                                    .equatable()
                                    // A target reaching one header above the
                                    // row: scrolling it into view clears the
                                    // sticky header as well (see scrollRequest).
                                    .background(alignment: .bottom) {
                                        Color.clear
                                            .frame(height: Self.rowHeight + Self.dayHeaderHeight)
                                            .id(Self.headroomID(session.id))
                                    }
                                    .id(session.id)
                            }
                        } header: {
                            HistoryHeader(title: group.title)
                                .padding(.horizontal, Self.rowInset - 14)
                                .frame(height: Self.dayHeaderHeight)
                                .background(Palette.panelBackground)
                        }
                    }
                }
                .padding(.bottom, 72)   // the bar never sits over the last row for good
                .pageColumn(pageWidth: width, inset: Self.gutter - Self.rowInset)
            }
            .thinScrollers()
            .onChange(of: history.scrollRequest) {
                guard let id = history.cursorID else { return }
                // The row itself first: it may be far off and not yet laid
                // out (⌘↑, ⌥↓). Then its headroom target, a turn later once
                // the row exists: moving up, the minimal scroll that shows the
                // row leaves it under the sticky day header; showing the
                // header's height above it as well puts it just below.
                proxy.scrollTo(id)
                DispatchQueue.main.async { proxy.scrollTo(Self.headroomID(id)) }
            }
        }
    }

    /// The row's scroll target one header above it; distinct from the row's own id.
    struct Headroom: Hashable { let key: HistoryKey }
    static func headroomID(_ key: HistoryKey) -> Headroom { Headroom(key: key) }

    // MARK: Selection bar

    @ViewBuilder
    private var bottomBar: some View {
        Group {
            switch history.bottomBar {
            case .notice(let notice)?:
                noticeBar(notice)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            case .selection?:
                selectionBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            case nil:
                EmptyView()
            }
        }
        .padding(.horizontal, Self.gutter - Self.rowInset)
        .frame(maxWidth: Self.pageWidth)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 14)
        .animation(.easeOut(duration: 0.18), value: history.selection.count >= 2)
        .animation(.easeOut(duration: 0.18), value: history.notice)
    }

    /// Counted once per selection change (`selectionSummary`), never by
    /// walking the rows here.
    private var selectionBar: some View {
        let summary = history.selectionSummary
        // A conflicting row's session is in Temple too, elsewhere.
        let inTemple = summary.count - summary.importable
        return barChrome {
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    Text("\(summary.count.formatted()) selected")
                        .font(.system(size: 12, weight: .semibold))
                    if summary.allArchived {
                        Text(" · all archived").foregroundStyle(.secondary)
                    } else if summary.archived > 0 {
                        Text(" · \(summary.archived.formatted()) archived").foregroundStyle(.secondary)
                    } else if summary.importable == 0 {
                        Text(" · all in Temple").foregroundStyle(.secondary)
                    } else if inTemple > 0 {
                        Text(" · \(inTemple.formatted()) already in Temple").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12))
                HStack(spacing: 10) {
                    if summary.allArchived { keyHint("↩", "restore \(summary.count.formatted())") }
                    if summary.archivable { keyHint("⌘⌫", "archive") }
                    if summary.importable > 0 { keyHint("⌘I", "import") }
                    keyHint("esc", "deselect")
                }
                Spacer(minLength: 8)
                Button("Deselect") { history.clearSelection() }
                    .buttonStyle(.temple)
                if summary.archived > 0 {
                    Button("Restore \(summary.archived.formatted())") { history.restoreSelected(undoManager: undoManager) }
                        .buttonStyle(.temple)
                }
                if summary.archivable {
                    Button("Archive \(summary.count.formatted())") { history.archiveSelected(undoManager: undoManager) }
                        .buttonStyle(.temple)
                }
                if summary.importable > 0 {
                    Button("Import \(summary.importable.formatted())…") { history.requestImport() }
                        .buttonStyle(.temple)
                }
            }
        }
    }

    private func noticeBar(_ notice: HistoryModel.Notice) -> some View {
        barChrome {
            HStack(spacing: 10) {
                Text(notice.text)
                    .font(.system(size: 12, weight: .semibold))
                Spacer(minLength: 8)
                if notice.offersUndo {
                    Button {
                        undoManager?.undo()
                    } label: {
                        HStack(spacing: 4) {
                            Text("Undo").fontWeight(.semibold)
                            Text("⌘Z").foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 12))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func barChrome<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(.horizontal, 14)
            .frame(height: 44)
            // On a page painted panelBackground the bar was page-on-page in
            // dark, carried only by a shadow that 50-grey swallows: give it a
            // surface of its own, under the content.
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.panelBackground)
                    RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Palette.surfaceFill)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
    }

    private func keyHint(_ key: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(.system(size: 10, weight: .medium))
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 4))
            Text(label)
                .font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
    }

    // MARK: Empty states

    private var emptyState: some View {
        VStack(spacing: 6) {
            if let empty = emptyCopy {
                Text(empty.title)
                    .font(.system(size: 13, weight: .medium))
                if let detail = empty.detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if let action = empty.action {
                    Button(action.label, action: action.perform)
                        .buttonStyle(.neutralLink)
                        .font(.system(size: 12))
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 60)
    }

    /// An empty page's copy. A title is a phrase and ends without a period;
    /// a detail is sentences and keeps theirs.
    private struct EmptyCopy {
        let title: String
        var detail: String?
        var action: (label: String, perform: () -> Void)?
    }

    private var emptyCopy: EmptyCopy? {
        if let host = history.page.host, history.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let name = host.displayName
            let state = history.peerPages[host]
            if history.allRows.isEmpty {
                // Reading, or a line above says what the read came to.
                if state?.reading == true || state?.problem != nil { return nil }
                return EmptyCopy(title: "No sessions on \(name)",
                                 detail: "\(name)'s Temple lists none, and Temple here has none there.")
            }
            if history.scope == .notInTemple, history.agentFilter == nil, history.projectKeyFilter == nil {
                return EmptyCopy(title: "Every session in Temple on \(name) is on this Mac too")
            }
        }
        // Rows stream in under the reading line; a first read with nothing yet
        // is not "no sessions".
        if history.allRows.isEmpty, history.isReading || history.lastUpdated == nil { return nil }
        let query = history.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            let filters = activeFilterNames
            return EmptyCopy(
                title: "No sessions match “\(query)”" + (filters.isEmpty ? "" : " in \(filters.joined(separator: " · "))"),
                action: ("Clear search", { history.clearSearch() }))
        }
        if history.allRows.isEmpty {
            return EmptyCopy(
                title: "No sessions yet",
                detail: "Sessions you run with \(Agent.allCases.map(\.displayName).formatted(.list(type: .or))), here or in any terminal, appear here.")
        }
        let otherFilters = history.agentFilter != nil || history.projectKeyFilter != nil
        if history.scope == .archived {
            if history.justArchivedChip != nil {
                return EmptyCopy(title: "None of the sessions archived just now are still archived",
                                 action: ("Show all archived", { history.clearChip() }))
            }
            if !otherFilters {
                return EmptyCopy(
                    title: "Nothing archived",
                    detail: "Archive a session from its sidebar menu, or select rows here and choose Archive. Temple also archives sessions whose transcript or folder is gone.")
            }
            return EmptyCopy(
                title: "No archived sessions in \(activeFilterNames.filter { $0 != HistoryScope.archived.label }.joined(separator: " · "))",
                action: ("Show all archived", {
                    history.agentFilter = nil
                    history.projectKeyFilter = nil
                }))
        }
        if !otherFilters, history.scope == .notInTemple {
            return EmptyCopy(
                title: "Everything on disk is in Temple",
                detail: "Sessions from other terminals appear here the next time this page refreshes.")
        }
        if !otherFilters, history.scope == .inTemple {
            return EmptyCopy(
                title: "Nothing in Temple yet",
                detail: "Open or import a session and it will be listed here.")
        }
        return EmptyCopy(
            title: "No sessions in \(activeFilterNames.joined(separator: " · "))",
            action: ("Show all", {
                history.scope = .all
                history.agentFilter = nil
                history.projectKeyFilter = nil
            }))
    }

    /// The knobs that are turned, in the words the controls use.
    private var activeFilterNames: [String] {
        var names: [String] = []
        if history.scope != .all { names.append(history.scope.label) }
        if let agent = history.agentFilter { names.append(agent.displayName) }
        if let project = history.projectKeyFilter { names.append(project.displayName) }
        return names
    }
}

/// What a row does. Held, never observed, and left out of the row's
/// equality: the row re-renders for what it shows, not for who it calls.
private struct HistoryRowActions {
    let history: HistoryModel
}

/// One line per session, 34pt: time · badge · title [· condition tag]
/// [· activity] · project and branch · status. In Temple reads at full
/// strength and ends in the gate mark; archived and outside rows step back a
/// tone and end in a quiet Restore or Import. The status column is a fixed
/// width, so a row changing state never moves its neighbours.
///
/// Every input is a prepared value (`HistoryModel.RowInputs`) and the view
/// is `Equatable` (applied with `.equatable()`), so a body re-run of the page
/// skips the rows whose inputs did not change. Nothing here observes the
/// history or app model, formats a date, or looks anything up.
private struct HistoryPageRow: View, Equatable {
    @Environment(\.undoManager) private var undoManager
    let inputs: HistoryModel.RowInputs
    /// The project and branch column's width; nil hides it (a narrow pane).
    let metaWidth: CGFloat?
    let actions: HistoryRowActions

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs && lhs.metaWidth == rhs.metaWidth }

    /// The status column's width, on every row whether or not it shows anything.
    static let statusWidth: CGFloat = 56

    private var session: HistoryRow { inputs.row }
    private var history: HistoryModel { actions.history }
    private var inTemple: Bool { session.standing == .inTemple }

    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    /// Mouse tracking fires by rect through a floating panel (⌘K etc.).
    private var hovering: Bool { rawHovering && !overlayActive }

    /// True when the trailing status slot holds an interactive button (Restore
    /// or Import), which must sit outside the row's double-click recognizer.
    private var statusHasButton: Bool {
        guard !inputs.justImported else { return false }
        switch session.standing {
        case .archived, .outside: return true
        case .inTemple, .conflict: return false
        }
    }

    private func attachRowGestures<V: View>(_ view: V) -> some View {
        view
            .contentShape(Rectangle())
            .onTapGesture {
                history.requestListFocus()
                history.click(session.id, modifier: Self.clickModifier())
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded { history.primaryAction(session, undoManager: undoManager) })
    }

    var body: some View {
        HStack(spacing: 0) {
            attachRowGestures(
                HStack(spacing: 10) {
                Text(session.timeText)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
                    .frame(width: 44, alignment: .leading)
                if let agent = session.agent {
                    AgentBadge(agent: agent, size: 13).opacity(inTemple ? 1 : 0.55)
                }
                HStack(spacing: 6) {
                    Text(session.title)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // A member whose transcript is gone steps back like an
                        // outside row: the state reads before the tag does.
                        .foregroundStyle(inTemple && !session.transcriptMissing
                                         ? Color.primary : Color.primary.opacity(0.72))
                    // Not on an archived row: there the tag was on every
                    // line, and the row's tooltip and Restore say the same.
                    if let tag = session.conditionTag, !session.isArchived {
                        Text(tag.label)
                            .font(.system(size: 11))
                            // Secondary, a step down: tertiary was too faint in dark.
                            .foregroundStyle(Color.secondary.opacity(0.8))
                            .lineLimit(1)
                            .help(session.tagTooltip ?? "")
                    }
                    // Another Temple's marks, as what they are. Neither gates
                    // anything: a session may run in two places.
                    if let peer = session.peer {
                        if peer.tabThere {
                            Text("In a tab on \(peer.host.displayName)")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                                .help("Temple on \(peer.host.displayName) has a saved tab for this session. It may still be running there; opening it here runs it in a second place.")
                        }
                        if peer.archivedThere {
                            Text("Archived on \(peer.host.displayName)")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.secondary.opacity(0.8))
                                .lineLimit(1)
                                .help("Archived in Temple on \(peer.host.displayName). That doesn't change anything here.")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let metaWidth {
                    meta.frame(width: metaWidth, alignment: .trailing)
                }
            }
            .padding(.trailing, 10)
            )
            // A FixedSlot, not a frame: a row whose status draws nothing
            // (the ordinary in-Temple row with no tab open) dropped a framed
            // empty view, and its project name moved 66 pt right of every
            // other row's (UX audit, 2026-12). Non-button slots share the row's
            // click/double-click target so ordinary rows have no dead trailing
            // area, while Restore and Import stay outside the double-click
            // recognizer so double-clicking them never also runs primaryAction.
            if statusHasButton {
                FixedSlot(width: Self.statusWidth) {
                    status(lit: inputs.selected || hovering)
                }
            } else {
                attachRowGestures(
                    FixedSlot(width: Self.statusWidth) {
                        status(lit: inputs.selected || hovering)
                    }
                    .frame(maxHeight: .infinity)
                )
            }
        }
        .padding(.horizontal, HistoryTabView.rowInset)
        .frame(height: HistoryTabView.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(inputs.selected ? Palette.selectionFill : hovering ? Palette.hoverFill : Color.clear))
        .overlay(alignment: .leading) {
            if let mark = session.colorMark {
                Capsule().fill(mark.color).frame(width: 3).padding(.vertical, 6)
            }
        }
        .onHover { rawHovering = $0 }
        // An archived row's tag is not drawn; what it said is here.
        .help(session.isArchived && session.conditionTag != nil
              ? [session.rowTooltip, session.tagTooltip ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
              : session.rowTooltip)
        .contextMenu { contextMenu }
    }

    /// Where the session lives, at the right as in ⌘K and ⌃⇥. The branch
    /// went (design audit, 2026-11): a fourth gray on the line, and not
    /// what a session is looked up by.
    private var meta: some View {
        Text(session.projectName)
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
        // A fixed width (`metaWidth`), not frame(maxWidth:) and not a layout
        // priority: maxWidth is greedy (the row's HStack handed this column
        // half the leftover width and titles cut off beside empty space), and
        // layout priorities are on AGENTS.md's list of detail-pane modifiers
        // that have broken the sidebar's titlebar inset.
    }

    /// The row's relationship, or its primary verb; never a condition (that
    /// is the tag after the title).
    @ViewBuilder
    private func status(lit: Bool) -> some View {
        switch session.standing {
        case _ where inputs.justImported:
            Text("Imported")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        case .archived:
            Button("Restore") { history.restore([session], undoManager: undoManager) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(lit ? Color.primary : Color.secondary.opacity(0.7))
                .help(session.statusTooltip ?? "")
        case .inTemple:
            // The ordinary case carries no mark (design audit, 2026-11): on
            // nearly every row it said nothing. Only the exceptions end in
            // something: Restore, Import, the faint mark of a conflict. A
            // session open in a tab ends in its state, at the row's right
            // edge as in the sidebar (it sat mid-row, after the title).
            if let activity = inputs.activity {
                ActivityDot(state: activity)
            }
        case .conflict(let conflict):
            // Its id is Temple's on another host or as another agent: shown
            // as the catalog has it, and not importable from here. The mark,
            // faint, says "in Temple, just not from here" — a dimmed "Import"
            // read as a disabled button worth trying again.
            TempleMark(size: 11, tint: Color(nsColor: .quaternaryLabelColor))
                .help(conflict.message)
        case .outside:
            Button("Import") { history.requestImport([session]) }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(lit ? Color.primary : Color.secondary.opacity(0.7))
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        if session.isArchived {
            Button("Open") { history.open(session) }
                .disabled(!session.canResume)
            Button("Restore") { history.restore([session], undoManager: undoManager) }
            if session.projectArchived, let project = session.project {
                Button("Restore project \(project.displayName)") {
                    history.restoreProject(project, undoManager: undoManager)
                }
            }
        } else {
            // Members without a directory have no rail row, so History also
            // owns an archive route. Open tabs must be closed first, as in the rail.
            Button("Open") { history.open(session) }
                .disabled(!session.canResume)
            if session.canArchive {
                Button("Archive") { history.archive(session, undoManager: undoManager) }
            }
            if let conflict = session.conflict {
                Button("Import into Temple…") {}.disabled(true)
                Text(conflict.message)
            } else if !session.isMember {
                Button("Import into Temple…") { history.requestImport([session]) }
            }
        }
        Divider()
        // A row that cannot resume (no folder or agent) has no command.
        if session.hasResumeCommand {
            Button("Copy resume command") {
                copyToPasteboard(session.resumeArgv.joined(separator: " "))
            }
        }
        Button("Copy session ID") { copyToPasteboard(session.sessionID) }
        if let url = session.localURL {
            Button("Reveal session file in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        }
        Divider()
        // The sidebar groups rows by folder: a row without one is not there.
        if inTemple, session.project != nil {
            Button("Show in sidebar") { history.showInSidebar(SessionKey(id: session.sessionID, host: session.host)) }
        }
        if let project = session.project {
            Button("Show only \(project.displayName)") { history.showOnly(project: project) }
        }
    }

    private static func clickModifier() -> HistoryModel.ClickModifier {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) { return .command }
        if flags.contains(.shift) { return .shift }
        return .none
    }
}

/// The toolbar's pop-up menus in the same flat shape as its search field.
private struct FlatToolbarMenu: ViewModifier {
    let width: CGFloat

    func body(content: Content) -> some View {
        content
            .menuStyle(.borderlessButton)
            .font(.system(size: 12.5))
            .padding(.horizontal, 9)
            .frame(width: width, height: 28)
            .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Gives History's list the keyboard: whatever text field holds it lets go,
/// History's own search or any other (the sidebar search, a rename), so the
/// list's ⌘A, ⌘C, ⌘⌫ and ⇧-arrows act on rows (HistoryKeys). Clearing
/// History's focus binding alone left another field's editor in charge.
/// Never while a floating panel holds the keyboard (ADR-033): the panel
/// decides where it goes.
@MainActor
enum HistoryListFocus {
    @discardableResult
    static func take(in window: NSWindow?) -> Bool {
        guard !OverlayKeyboard.isHeld, let window, window.firstResponder is NSTextView else { return false }
        return window.makeFirstResponder(nil)
    }
}
