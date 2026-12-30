import SwiftUI
import AppKit
import TempleCore
import TempleTerminalAPI

/// The History tab: a native macOS left-to-right 3-pane layout
/// (Facet Rail -> Session List -> Card Inspector) per machine, with instant
/// SQLite-first rendering, paginated display slicing, and lazy transcript
/// previews.
///
/// Built on `ScrollView` + `LazyVStack` with the selection held in
/// `HistoryModel`, not on `List`: `List` has never been used under
/// `MainContentView`, and a detail-pane view that makes SwiftUI rewrap the
/// split view silently breaks the sidebar's titlebar inset (AGENTS.md). For
/// the same reason nothing here uses `.fixedSize`, `.allowsHitTesting` or
/// `layoutPriority`.
///
/// Keys (arrows, Return, Esc, ⌘A/⌘I/⌘R/⌘C/⌘F/⌘⌫) are handled by RootView's
/// KeyCatcher while this tab is active (HistoryKeys).
struct HistoryTabView: View {
    @ObservedObject var history: HistoryModel
    @Environment(\.undoManager) private var undoManager

    @State private var searchFocused = false
    @State private var searchFocusToken = 0
    @State private var width: CGFloat? = PageWidthMemory.last
    @State private var widthSettling: DispatchWorkItem?

    /// Explicit user overrides for rail/inspector visibility; nil follows
    /// responsive pane-width rules so narrow windows never crush titles.
    @State private var facetRailOverride: Bool?
    @State private var inspectorOverride: Bool?
    @State private var twoLineRows = false

    /// Incremental display cap: keeps SwiftUI's section layout instant even
    /// when History holds thousands of sessions, growing automatically as the
    /// user scrolls or navigates by keyboard.
    @State private var displayLimit = Self.pageBatchSize

    static let pageBatchSize = 150
    static let pageWidth = PageChrome.pageWidth
    static let gutter = PageChrome.gutter
    static let rowInset: CGFloat = 10
    static let rowHeight: CGFloat = 34
    static let dayHeaderHeight: CGFloat = 28

    /// Layout tier helper kept for layout-contract tests.
    enum Tier: Equatable { case narrow, compact, wide }

    static func tier(paneWidth: CGFloat) -> Tier {
        paneWidth < 692 ? .narrow : paneWidth < 1000 ? .compact : .wide
    }

    static func metaWidth(paneWidth: CGFloat, hostListed: Bool = false) -> CGFloat? {
        paneWidth < 600 ? nil : paneWidth < 1000 ? 120 : hostListed ? 240 : 180
    }

    static func filterLabel(agent: Agent?, project: ProjectKey?, membership: String? = nil) -> String {
        let names = [agent?.displayName, project?.displayName, membership].compactMap { $0 }
        return names.isEmpty ? "Filter" : names.joined(separator: " · ")
    }

    private var paneWidth: CGFloat { width ?? 1160 }

    private var showFacetRail: Bool {
        if let override = facetRailOverride { return override }
        return paneWidth >= 1020
    }

    private var showInspector: Bool {
        if let override = inspectorOverride { return override }
        return paneWidth >= 760
    }

    private var facetRailWidth: CGFloat { 196 }

    private var inspectorWidth: CGFloat {
        paneWidth >= 1220 ? 372 : 332
    }

    private var listColumnWidth: CGFloat {
        paneWidth
            - (showFacetRail ? facetRailWidth + 1 : 0)
            - (showInspector ? inspectorWidth + 1 : 0)
    }

    var body: some View {
        GeometryReader { pane in
            VStack(alignment: .leading, spacing: 0) {
                topBar
                Divider().overlay(Palette.hairline.opacity(0.75))

                HStack(spacing: 0) {
                    if showFacetRail {
                        HistoryFacetRailView(inputs: facetRailInputs, history: history)
                            .equatable()
                            .frame(width: facetRailWidth)
                        Rectangle()
                            .fill(Palette.hairline.opacity(0.65))
                            .frame(width: 1)
                    }

                    centerColumn

                    if showInspector {
                        Rectangle()
                            .fill(Palette.hairline.opacity(0.65))
                            .frame(width: 1)
                        HistoryInspectorView(history: history)
                            .frame(width: inspectorWidth)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(width: pane.size.width, height: pane.size.height, alignment: .top)
            .clipped()
            .onAppear { recordWidth(pane.size.width, immediate: true) }
            .onChange(of: pane.size.width) { _, new in recordWidth(new, immediate: false) }
        }
        // Keep `ignoresSafeAreaEdges: []` so the page background never covers
        // MainContentView's titlebar tab trough and hairline above it.
        .background(Palette.panelBackground, ignoresSafeAreaEdges: [])
        .onAppear {
            history.activate()
            FieldFocus.claim { searchFocusToken += 1 }
        }
        .onDisappear {
            history.searchFieldFocused = false
            history.deactivate()
        }
        .onChange(of: history.focusSearchRequest) {
            FieldFocus.claim { searchFocusToken += 1 }
        }
        .onChange(of: history.focusListRequest) {
            searchFocused = false
            HistoryListFocus.take(in: NSApp.keyWindow)
        }
        // Reset the incremental display window whenever the query changes so
        // new filter results always start fast and crisp at the top.
        .onChange(of: history.snapshot.query) { _, _ in
            displayLimit = Self.pageBatchSize
        }
        .onChange(of: history.snapshot.visibleRows.prefix(20).map(\.id)) { _, _ in
            prewarmVisiblePreviews()
        }
        .onAppear {
            prewarmVisiblePreviews()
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

    private func recordWidth(_ measured: CGFloat, immediate: Bool) {
        PageWidthMemory.last = measured
        widthSettling?.cancel()
        let pointerDragging = (NSEvent.pressedMouseButtons & 1) != 0
        if immediate || width == nil || (NSApp.keyWindow?.inLiveResize ?? false) || pointerDragging {
            if width != measured { width = measured }
            return
        }
        guard width != measured else { return }
        // Debounce rapid animated width ticks (e.g. ⌘B sidebar slide) so
        // History does not rebuild all 3 panes on every frame of the slide.
        let work = DispatchWorkItem {
            if width != measured { width = measured }
        }
        widthSettling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    private func prewarmVisiblePreviews() {
        let items: [(locator: TranscriptLocator, agent: Agent, updatedAt: Date)] = history.visibleRows.prefix(20).compactMap { row in
            guard row.host.isLocal, let locator = row.transcriptLocator, let agent = row.agent else { return nil }
            return (locator, agent, row.updatedAt)
        }
        HistoryTranscriptPreviewLoader.shared.prewarm(items, readConversation: history.readConversation)
    }

    private var facetRailInputs: HistoryFacetRailView.Inputs {
        HistoryFacetRailView.Inputs(
            page: history.page,
            scope: history.scope,
            projectKeyFilter: history.projectKeyFilter,
            agentFilter: history.agentFilter,
            timeRangeFilter: history.timeRangeFilter,
            colorFilter: history.colorFilter,
            hasActiveFacets: history.hasActiveFacets,
            facets: history.snapshot.facetCounts,
            projects: history.projects,
            allCount: history.allRows.count,
            visibleCount: history.visibleRows.count
        )
    }

    // MARK: - Top Bar (Single 48pt Row)

    private var topBar: some View {
        let hosted = !history.enabledHosts().isEmpty
        return HStack(spacing: 8) {
            // Filter rail toggle (with quiet active-filter dot when collapsed)
            Button {
                facetRailOverride = !showFacetRail
            } label: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(showFacetRail ? Color.primary : Palette.quietText)
                        .frame(width: 30, height: 30)
                        .background(
                            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                                .fill(showFacetRail ? Palette.hoverFill : Color.clear)
                        )
                    if !showFacetRail && history.hasActiveFacets {
                        Circle()
                            .fill(Color.primary)
                            .frame(width: 5, height: 5)
                            .offset(x: -5, y: 5)
                    }
                }
            }
            .buttonStyle(.plain)
            .help(showFacetRail ? "Hide Filters" : "Show Filters")

            // Host switcher: always visible in top bar when remote hosts exist,
            // and never shown when no remote hosts are enabled.
            if hosted {
                hostMenu
            }

            // Tokenized search field
            tokenizedSearchField

            // Inspector toggle
            Button {
                inspectorOverride = !showInspector
            } label: {
                Image(systemName: "sidebar.right")
                    .font(.system(size: 13))
                    .foregroundStyle(showInspector ? Color.primary : Palette.quietText)
                    .frame(width: 30, height: 30)
                    .background(
                        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                            .fill(showInspector ? Palette.hoverFill : Color.clear)
                    )
            }
            .buttonStyle(.plain)
            .help(showInspector ? "Hide Inspector" : "Show Inspector")

            moreMenu
        }
        .padding(.horizontal, 12)
        .frame(height: 48)
        .background(Palette.panelBackground)
    }

    private var hostMenu: some View {
        let title = history.page.host?.displayName ?? "This Mac"
        let isOffline = history.page.host.flatMap { host -> Bool in
            if case .unreachable = history.peerPages[host]?.problem { return true }
            return false
        } ?? false

        return Menu {
            Picker("", selection: $history.page) {
                Text("This Mac").tag(HistoryPage.thisMac)
                Divider()
                ForEach(history.enabledHosts(), id: \.self) { host in
                    if history.noTempleHosts.contains(host) {
                        Text("\(host.displayName) — no Temple, open by ID only").tag(HistoryPage.host(host))
                    } else {
                        Text(host.displayName).tag(HistoryPage.host(host))
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if isOffline {
                    Text("Unreachable")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Palette.controlFill, in: Capsule())
                }
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline.opacity(0.75)))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .frame(maxWidth: 200)
        .help(history.page.host.map { "Showing sessions on \($0.displayName). Switch machine." }
              ?? "Switch between This Mac and your remote hosts")
    }

    private var tokenizedSearchField: some View {
        let chips = activeFilterChips
        let isOfflineRemote = history.page.host.flatMap { host -> Bool in
            if case .unreachable = history.peerPages[host]?.problem { return true }
            return false
        } ?? false
        let placeholder: String = {
            if !chips.isEmpty { return "Search within filters…" }
            if let host = history.page.host, isOfflineRemote {
                return "Search last-read sessions on \(host.displayName)…"
            }
            return "Search sessions…"
        }()

        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(Palette.quietText)

            if !chips.isEmpty {
                HStack(spacing: 4) {
                    ForEach(chips) { chip in
                        FilterTokenChip(chip: chip)
                    }
                }
            }

            ZStack(alignment: .leading) {
                if history.draft.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 13))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                }
                HistorySearchField(
                    text: $history.draft,
                    focusToken: searchFocusToken,
                    onFocusChange: { focused, control in
                        searchFocused = focused
                        history.searchFieldFocused = focused
                        if focused, let control {
                            history.searchControl = control
                        }
                    }
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: 20)

            if case .reading(let read, let total) = history.readState {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(total.map { "\(read.formatted())/\($0.formatted())" } ?? "Loading…")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Palette.quietText)
                }
            } else if !history.draft.isEmpty || !chips.isEmpty {
                let count = history.visibleRows.count
                Text("\(count.formatted()) \(count == 1 ? "session" : "sessions")")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
                    .lineLimit(1)
            }

            if !history.draft.isEmpty || !chips.isEmpty {
                Button {
                    history.clearSearch()
                    history.resetFilters()
                    FieldFocus.claim { searchFocusToken += 1 }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.quietText)
                }
                .buttonStyle(.plain)
                .help("Clear search and filters")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(searchFocused ? Palette.panelBackground : Palette.controlFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .strokeBorder(searchFocused ? Palette.hairline : Color.clear)
        )
    }

    fileprivate struct ActiveChip: Identifiable {
        let id: String
        let key: String?
        let value: String
        let colorMark: TabColorMark?
        let remove: () -> Void
    }

    private var activeFilterChips: [ActiveChip] {
        var result: [ActiveChip] = []
        if let justArchived = history.justArchivedChip {
            result.append(ActiveChip(id: "justArchived", key: nil, value: "Archived just now · \(justArchived.count)", colorMark: nil) {
                history.clearChip()
            })
        } else if history.scope != .all {
            let viewLabel: String = {
                if history.page.host != nil { return history.scope.label(on: history.page) }
                switch history.scope {
                case .all: return "All"
                case .inTemple: return "In Temple"
                case .archived: return "Archived"
                case .notInTemple: return "Outside Temple"
                }
            }()
            result.append(ActiveChip(id: "scope", key: "View", value: viewLabel, colorMark: nil) {
                history.pickScope(.all)
            })
        }
        if let project = history.projectKeyFilter {
            result.append(ActiveChip(id: "project", key: "Project", value: project.displayName, colorMark: nil) {
                history.projectKeyFilter = nil
                history.branchFilter = nil
            })
        }
        if let branch = history.branchFilter {
            result.append(ActiveChip(id: "branch", key: "Branch", value: branch, colorMark: nil) {
                history.branchFilter = nil
            })
        }
        if let agent = history.agentFilter {
            result.append(ActiveChip(id: "agent", key: "Agent", value: agent.displayName, colorMark: nil) {
                history.agentFilter = nil
            })
        }
        if history.timeRangeFilter != .any {
            result.append(ActiveChip(id: "time", key: "When", value: history.timeRangeFilter.label, colorMark: nil) {
                history.timeRangeFilter = .any
            })
        }
        if let color = history.colorFilter {
            result.append(ActiveChip(id: "color", key: nil, value: color.label, colorMark: color) {
                history.colorFilter = nil
            })
        }
        return result
    }

    private var moreMenu: some View {
        Menu {
            if history.page.host == nil, let last = history.lastUpdated {
                Text("Updated \(PageChrome.relative(last, now: Date()))")
            }
            Button("Refresh") { history.refresh() }
                .keyboardShortcut("r", modifiers: .command)
            Divider()
            Button {
                twoLineRows.toggle()
            } label: {
                HStack {
                    Text("2-line preview rows")
                    if twoLineRows { Image(systemName: "checkmark") }
                }
            }
            Divider()
            Button("Open Session by ID…") {
                history.openByID(history.page.host ?? .local)
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13))
                .foregroundStyle(Palette.quietText)
                .frame(width: 30, height: 30)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 30, height: 30)
        .help("More options")
    }

    // MARK: - Center Column (Banners + Paginated List + Footer)

    private var centerColumn: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                VStack(spacing: 0) {
                    banners
                    if history.visibleRows.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    } else {
                        sessionList
                    }
                }
                if let notice = history.notice {
                    noticeToast(notice)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.16), value: history.notice)

            Divider().overlay(Palette.hairline.opacity(0.65))
            listFooter
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.panelBackground)
    }

    @ViewBuilder
    private var banners: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let project = history.projectKeyFilter, history.filteredProjectIsArchived {
                HStack(spacing: 8) {
                    Text("\(project.displayName) is archived.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Restore project") {
                        history.restoreProject(project, undoManager: undoManager)
                    }
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.hairline.opacity(0.75)))
            }

            if let host = history.page.host {
                peerBanner(host)
            }

            ForEach(history.storeFailures, id: \.self) { failure in
                failureBanner(failure)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, hasBanners ? 8 : 0)
        .padding(.bottom, hasBanners ? 4 : 0)
    }

    private var hasBanners: Bool {
        (history.projectKeyFilter != nil && history.filteredProjectIsArchived)
            || (history.page.host.map {
                let st = history.peerPages[$0]
                return st?.problem != nil || st?.reading == true || st?.readAt != nil
            } ?? false)
            || !history.storeFailures.isEmpty
    }

    @ViewBuilder
    private func peerBanner(_ host: HostID) -> some View {
        let state = history.peerPages[host]
        if state?.reading == true {
            HStack(spacing: 8) {
                ProgressView().controlSize(.mini)
                Text("Reading sessions from \(host.displayName)…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.hairline.opacity(0.75)))
        } else if let problem = state?.problem {
            HStack(alignment: .center, spacing: 10) {
                Text(Self.peerProblem(problem, host: host.displayName))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Retry") { history.refresh() }
                    .buttonStyle(.temple)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.hairline.opacity(0.75)))
        } else if let at = state?.readAt, let listing = state?.listing {
            HStack(spacing: 6) {
                Text("From \(host.displayName)'s Temple · read \(PageChrome.relative(at, now: Date()))")
                if listing.skipped > 0 {
                    Text("· \(listing.skipped.formatted()) not listed: no folder or agent recorded")
                }
                Spacer(minLength: 0)
            }
            .font(.system(size: 11))
            .foregroundStyle(Palette.quietText)
            .padding(.horizontal, 6)
        }
    }

    static func peerProblem(_ problem: PeerRead, host: String) -> String {
        switch problem {
        case .listed: ""
        case .noTemple: "No Temple on \(host), so its sessions can't be listed. You can still open one by ID."
        case .noReader: "Temple can't list sessions on \(host): sqlite3 isn't installed there. You can still open one by ID."
        case .needsOpen: "Temple on \(host) needs to be opened once before its sessions can be read."
        case .incompatible: "Temple on \(host) keeps its sessions in a form this version can't read. Updating Temple on both Macs usually fixes this."
        case .tooLarge: "Temple on \(host) has too many sessions to list here, so none are shown. You can still open one by ID."
        case .unreadable(let line): "Temple on \(host) couldn't be read: \(line). Refresh to try again."
        case .unreachable(let line): "Couldn't reach \(host): \(line)"
        }
    }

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
        .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Palette.hairline))
    }

    // MARK: - Paginated Session List

    /// Slices the already-grouped snapshot to `displayLimit` rows so SwiftUI
    /// lays out ~10 day sections instead of 250+ on initial open.
    private var displayedGroups: (groups: [HistoryRowDayGroup], remaining: Int) {
        let total = history.visibleRows.count
        guard total > displayLimit else { return (history.groups, 0) }
        var remainingBudget = displayLimit
        var sliced: [HistoryRowDayGroup] = []
        for group in history.groups {
            guard remainingBudget > 0 else { break }
            if group.sessions.count <= remainingBudget {
                sliced.append(group)
                remainingBudget -= group.sessions.count
            } else {
                let end = group.sessions.index(group.sessions.startIndex, offsetBy: remainingBudget)
                sliced.append(HistoryRowDayGroup(day: group.day, title: group.title,
                                                 sessions: group.sessions[group.sessions.startIndex..<end]))
                remainingBudget = 0
            }
        }
        return (sliced, max(0, total - displayLimit))
    }

    private var sessionList: some View {
        let actions = HistoryRowActions(history: history)
        let query = history.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageData = displayedGroups
        let showProjectColumn = listColumnWidth >= 420
        let projectColWidth: CGFloat = listColumnWidth >= 560 ? 118 : 88

        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(pageData.groups) { group in
                        Section {
                            ForEach(group.sessions) { session in
                                let matchHint = query.isEmpty ? nil : session.matchHint(for: query)
                                HistoryListRow(
                                    inputs: history.rowInputs(session),
                                    matchHint: matchHint,
                                    twoLineMode: twoLineRows,
                                    projectWidth: showProjectColumn ? projectColWidth : nil,
                                    actions: actions
                                )
                                .equatable()
                                .id(session.id)
                            }
                        } header: {
                            daySectionHeader(group.title)
                        }
                    }

                    if pageData.remaining > 0 {
                        HStack {
                            Spacer(minLength: 0)
                            Button("Load more (\(pageData.remaining.formatted()) older)") {
                                displayLimit += Self.pageBatchSize
                            }
                            .buttonStyle(.temple)
                            .onAppear {
                                displayLimit += Self.pageBatchSize
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 14)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, history.notice != nil ? 64 : 18)
            }
            .scrollIndicators(.never)
            .onChange(of: history.scrollRequest) {
                guard let id = history.cursorID else { return }
                if let idx = history.snapshot.indexByKey[id], idx >= displayLimit {
                    displayLimit = idx + 50
                }
                DispatchQueue.main.async {
                    proxy.scrollTo(id)
                }
            }
        }
    }

    private func daySectionHeader(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.quietText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .frame(height: Self.dayHeaderHeight)
        .background(Palette.panelBackground)
    }

    // MARK: - List Footer & Toast

    private var listFooter: some View {
        let count = history.selection.count
        let hint: String = {
            if history.visibleRows.isEmpty { return "⌘F Search" }
            if count > 1 {
                let archivePart = history.selectionSummary.archivable ? " · ⌘⌫ Archive" : ""
                return "⇧↑↓ Extend\(archivePart) · Esc Deselect"
            }
            if let first = history.selectedRows.first {
                var parts = ["↑↓ Move"]
                if first.canResume {
                    let verb = first.isArchived ? "Restore & Open" : !first.isMember ? "Import & Open" : "Open"
                    parts.append("↩ \(verb)")
                }
                parts.append("⌘F Search")
                if first.canArchive { parts.append("⌘⌫ Archive") }
                return parts.joined(separator: " · ")
            }
            return "↑↓ Move · ⌘F Search"
        }()

        return HStack(spacing: 8) {
            Text(hint)
                .font(.system(size: 11))
                .foregroundStyle(Palette.quietText)
                .lineLimit(1)
            Spacer(minLength: 0)
            if !showFacetRail && history.visibleRows.count > 0 {
                Text("\(history.visibleRows.count.formatted()) shown")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
    }

    private func noticeToast(_ notice: HistoryModel.Notice) -> some View {
        HStack(spacing: 10) {
            Text(notice.text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
            if notice.offersUndo {
                Button {
                    undoManager?.undo()
                } label: {
                    HStack(spacing: 4) {
                        Text("Undo").fontWeight(.semibold)
                        Text("⌘Z").foregroundStyle(Palette.quietText)
                    }
                    .font(.system(size: 11.5))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Palette.controlFill, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 36)
        .background(Palette.floatingSurface, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
    }

    // MARK: - Empty States & Zero-Result Recovery

    private var emptyState: some View {
        let query = history.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let broader = history.hasActiveFacets && !query.isEmpty ? history.snapshot.facetCounts.broaderSearchCount : 0
        let bridgeHosts = history.page.host == nil && !query.isEmpty
            ? history.enabledHosts().filter { !history.noTempleHosts.contains($0) }
            : []

        return VStack(spacing: 8) {
            if let copy = emptyCopy(query: query, broader: broader) {
                Text(copy.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                if let detail = copy.detail {
                    Text(detail)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 380)
                }
                HStack(spacing: 8) {
                    if broader > 0 {
                        let onlyProject = history.projectKeyFilter != nil && history.scope == .all
                            && history.agentFilter == nil && history.branchFilter == nil
                            && history.timeRangeFilter == .any && history.colorFilter == nil
                        let matchWord = broader == 1 ? "match" : "matches"
                        Button(onlyProject
                            ? "Search all projects (\(broader.formatted()) \(matchWord))"
                            : "Search without filters (\(broader.formatted()) \(matchWord))") {
                            history.resetFilters()
                        }
                        .buttonStyle(.templePrimary)
                    }
                    if let action = copy.action {
                        Button(action.label, action: action.perform)
                            .buttonStyle(.temple)
                    }
                }
                .padding(.top, 4)

                if !bridgeHosts.isEmpty {
                    HStack(spacing: 6) {
                        Text("Not here? Look on")
                        ForEach(Array(bridgeHosts.enumerated()), id: \.element) { idx, host in
                            if idx > 0 { Text("·").foregroundStyle(.tertiary) }
                            Button(host.displayName) { history.page = .host(host) }
                                .buttonStyle(.neutralLink)
                        }
                    }
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 72)
    }

    private struct EmptyCopy {
        let title: String
        var detail: String?
        var action: (label: String, perform: () -> Void)?
    }

    private func emptyCopy(query: String, broader: Int) -> EmptyCopy? {
        if let host = history.page.host, query.isEmpty {
            let name = host.displayName
            let state = history.peerPages[host]
            if history.allRows.isEmpty {
                if state?.reading == true || state?.problem != nil { return nil }
                return EmptyCopy(title: "No sessions on \(name)",
                                 detail: "\(name)'s Temple lists none, and Temple here has none there.")
            }
            if history.scope == .notInTemple && !otherNonScopeFacets {
                return EmptyCopy(title: "Every session in Temple on \(name) is on this Mac too")
            }
        }
        if history.allRows.isEmpty, history.isReading || history.lastUpdated == nil { return nil }
        if !query.isEmpty {
            let names = activeFilterNames
            let title = names.isEmpty
                ? "No matches for “\(query)”"
                : "No matches for “\(query)” in \(names.joined(separator: " · "))"
            let detail: String = {
                if broader > 0 {
                    return "\(broader.formatted()) \(broader == 1 ? "session matches" : "sessions match") “\(query)” outside your active filters."
                }
                if !names.isEmpty {
                    return showFacetRail ? "Try a different keyword or clear a filter on the left."
                        : "Try a different keyword or clear an active filter chip above."
                }
                return "Try a shorter phrase or a different keyword."
            }()
            return EmptyCopy(title: title, detail: detail, action: ("Clear search", { history.clearSearch() }))
        }
        if history.allRows.isEmpty {
            return EmptyCopy(
                title: "No sessions yet",
                detail: "Sessions you run with \(Agent.allCases.map(\.displayName).formatted(.list(type: .or))), here or in any terminal, appear here.")
        }
        if history.scope == .archived {
            if history.justArchivedChip != nil {
                return EmptyCopy(title: "None of the sessions archived just now are still archived",
                                 action: ("Show all archived", { history.clearChip() }))
            }
            if !otherNonScopeFacets {
                return EmptyCopy(
                    title: "Nothing archived",
                    detail: "Archive a session from its menu or select rows here and press ⌘⌫. Temple also archives sessions whose file or folder is gone.")
            }
        }
        if history.scope == .notInTemple && !otherNonScopeFacets {
            return EmptyCopy(
                title: "Everything on disk is in Temple",
                detail: "Sessions started outside Temple appear here after a refresh.")
        }
        return EmptyCopy(
            title: "No sessions match these filters",
            detail: "Clear one or more filters to see the rest of your history.",
            action: ("Reset filters", { history.resetFilters() }))
    }

    private var otherNonScopeFacets: Bool {
        history.agentFilter != nil || history.projectKeyFilter != nil || history.branchFilter != nil
            || history.timeRangeFilter != .any || history.colorFilter != nil
    }

    private var activeFilterNames: [String] {
        var names: [String] = []
        if history.scope != .all { names.append(history.scope.label(on: history.page)) }
        if let project = history.projectKeyFilter { names.append(project.displayName) }
        if let branch = history.branchFilter { names.append(branch) }
        if let agent = history.agentFilter { names.append(agent.displayName) }
        if history.timeRangeFilter != .any { names.append(history.timeRangeFilter.label) }
        if let color = history.colorFilter { names.append(color.label) }
        return names
    }
}

// MARK: - Token Chip

private struct FilterTokenChip: View {
    let chip: (id: String, key: String?, value: String, colorMark: TabColorMark?, remove: () -> Void)

    init(chip: HistoryTabView.ActiveChip) {
        self.chip = (chip.id, chip.key, chip.value, chip.colorMark, chip.remove)
    }

    var body: some View {
        HStack(spacing: 4) {
            if let mark = chip.colorMark {
                Circle()
                    .fill(mark.color)
                    .frame(width: 7, height: 7)
            } else if let key = chip.key {
                Text("\(key):")
                    .foregroundStyle(Palette.quietText)
            }
            Text(chip.value)
                .fontWeight(.medium)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button(action: chip.remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(Palette.quietText)
                    .frame(width: 13, height: 13)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove filter")
        }
        .font(.system(size: 11.5))
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .frame(height: 22)
        .background(Palette.selectionFill.opacity(0.85), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline.opacity(0.7)))
    }
}

// MARK: - List Row (Equatable for fast scroll)

private struct HistoryRowActions {
    let history: HistoryModel
}

private struct HistoryListRow: View, Equatable {
    @Environment(\.undoManager) private var undoManager
    let inputs: HistoryModel.RowInputs
    let matchHint: HistoryMatchHint?
    let twoLineMode: Bool
    let projectWidth: CGFloat?
    let actions: HistoryRowActions

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.inputs == rhs.inputs
            && lhs.matchHint == rhs.matchHint
            && lhs.twoLineMode == rhs.twoLineMode
            && lhs.projectWidth == rhs.projectWidth
    }

    static let statusSlotWidth: CGFloat = 16

    private var session: HistoryRow { inputs.row }
    private var history: HistoryModel { actions.history }
    private var inTemple: Bool { session.standing == .inTemple }
    private var isDimmed: Bool { !inTemple || session.transcriptMissing }

    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    private var secondLine: (prefix: String?, text: String)? {
        if let hint = matchHint {
            switch hint {
            case .branch(let b): return ("Branch ·", b)
            case .message(let m): return ("Message ·", m)
            }
        }
        if twoLineMode, let preview = session.lastMessagePreview, !preview.isEmpty {
            return (nil, preview)
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 9) {
                if let agent = session.agent {
                    AgentBadge(agent: agent, size: 13)
                        .opacity(isDimmed && !inputs.selected ? 0.58 : 1)
                }

                HStack(spacing: 6) {
                    Text(session.title)
                        .font(.system(size: 13, weight: inputs.selected ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(isDimmed && !inputs.selected ? Color.secondary : Color.primary)

                    if let tag = session.conditionTag {
                        Text(tag.pillLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .lineLimit(1)
                            .help(session.tagTooltip ?? "")
                    }
                    if let peer = session.peer {
                        if peer.tabThere {
                            Text("In a tab on \(peer.host.displayName)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .lineLimit(1)
                        }
                        if peer.archivedThere {
                            Text("Archived on \(peer.host.displayName)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let projectWidth {
                    Text(session.projectName)
                        .font(.system(size: 12))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(width: projectWidth, alignment: .trailing)
                }

                Text(session.timeText)
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(inputs.selected ? Color.secondary : Palette.quietText)
                    .frame(width: 44, alignment: .trailing)

                FixedSlot(width: Self.statusSlotWidth) {
                    trailingStatusGlyph
                }
            }

            if let sub = secondLine {
                HStack(spacing: 5) {
                    if let prefix = sub.prefix {
                        Text(prefix)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(sub.text)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.leading, 22)
            }
        }
        .padding(.horizontal, HistoryTabView.rowInset)
        .padding(.vertical, secondLine == nil ? 0 : 7)
        .frame(minHeight: HistoryTabView.rowHeight)
        .background(
            RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                .fill(inputs.selected ? Palette.selectionFill : hovering ? Palette.hoverFill : Color.clear)
        )
        .overlay(alignment: .leading) {
            if let mark = session.colorMark {
                Capsule()
                    .fill(mark.color)
                    .frame(width: 3)
                    .padding(.vertical, 7)
                    .padding(.leading, 1)
            }
        }
        .overlay {
            RowMouseDownCatcher(
                onMouseDown: { modifier in
                    history.requestListFocusIfNeeded()
                    history.click(session.id, modifier: modifier)
                },
                onDoubleClick: {
                    history.primaryAction(session, undoManager: undoManager)
                },
                onHover: { isHovering in
                    if rawHovering != isHovering { rawHovering = isHovering }
                }
            )
        }
        .contentShape(Rectangle())
        .contextMenu { rowContextMenu }
    }

    @ViewBuilder
    private var trailingStatusGlyph: some View {
        if inputs.justImported {
            Image(systemName: "checkmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
        } else if let activity = inputs.activity {
            ActivityDot(state: activity)
        } else {
            switch session.standing {
            case .inTemple:
                EmptyView()
            case .archived:
                Image(systemName: "archivebox")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.quietText)
                    .help(session.statusTooltip ?? "Archived")
            case .outside:
                Image(systemName: "terminal")
                    .font(.system(size: 10.5))
                    .foregroundStyle(Palette.quietText)
                    .help(session.host.isLocal ? "Not in Temple" : "Only on \(session.host.displayName)")
            case .conflict(let conflict):
                TempleMark(size: 11, tint: Color(nsColor: .quaternaryLabelColor))
                    .help(conflict.message)
            }
        }
    }

    /// Standard macOS context menu: right-clicking a row inside a multi-selection
    /// acts on the whole selection; right-clicking any other row acts on that row.
    @ViewBuilder
    private var rowContextMenu: some View {
        if inputs.selected && history.selection.count > 1 {
            let rows = history.selectedRows
            let summary = history.selectionSummary
            let copyable = rows.filter(\.hasResumeCommand)
            Text("\(rows.count.formatted()) sessions selected")
            if summary.archivableCount > 0 {
                Button("Archive \(summary.archivableCount) \(summary.archivableCount == 1 ? "session" : "sessions")") {
                    if summary.archivable {
                        history.archiveSelected(undoManager: undoManager)
                    } else {
                        history.archiveArchivableSelected(undoManager: undoManager)
                    }
                }
            }
            if summary.archived > 0 {
                Button("Restore \(summary.archived) \(summary.archived == 1 ? "session" : "sessions")") {
                    history.restoreSelected(undoManager: undoManager)
                }
            }
            if summary.importable > 0 {
                Button("Import \(summary.importable) into Temple…") {
                    history.requestImport()
                }
            }
            if !copyable.isEmpty {
                Divider()
                Button("Copy \(copyable.count) terminal \(copyable.count == 1 ? "command" : "commands")") {
                    copyToPasteboard(copyable.map { $0.resumeArgv.joined(separator: " ") }.joined(separator: "\n"))
                }
            }
            if rows.contains(where: \.isMember) {
                Menu("Color mark") {
                    ForEach(TabColorMark.allCases) { mark in
                        Button(mark.label) { history.setColor(mark, for: rows) }
                    }
                    Divider()
                    Button("Clear color") { history.setColor(nil, for: rows) }
                }
            }
            Divider()
            Button("Clear selection") { history.clearSelection() }
        } else {
            singleContextMenu
        }
    }

    @ViewBuilder
    private var singleContextMenu: some View {
        let openTitle = session.isArchived ? "Restore & Open" : !session.isMember ? "Import & Open" : "Open Session"
        Button(openTitle) { history.open(session) }
            .disabled(!session.canResume)

        if session.isArchived {
            Button("Restore") { history.restore([session], undoManager: undoManager) }
            if session.projectArchived, let project = session.project {
                Button("Restore project \(project.displayName)") {
                    history.restoreProject(project, undoManager: undoManager)
                }
            }
        } else {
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
        if session.hasResumeCommand {
            Button("Copy terminal command") {
                copyToPasteboard(session.resumeArgv.joined(separator: " "))
            }
        }
        Button("Copy session ID") { copyToPasteboard(session.sessionID) }

        if session.host.isLocal {
            if let url = session.localURL {
                Button("Reveal session file in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            if let project = session.project {
                Button("Reveal folder in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path) }
            }
        } else if let project = session.project {
            Button("Copy folder path") { copyToPasteboard(project.path) }
        }

        if session.isMember {
            Divider()
            Menu("Color mark") {
                ForEach(TabColorMark.allCases) { mark in
                    Button {
                        history.setColor(mark, for: [session])
                    } label: {
                        HStack {
                            Text(mark.label)
                            if session.colorMark == mark { Image(systemName: "checkmark") }
                        }
                    }
                }
                if session.colorMark != nil {
                    Divider()
                    Button("Clear color") { history.setColor(nil, for: [session]) }
                }
            }
        }

        Divider()
        if inTemple, session.project != nil {
            Button("Show in sidebar") { history.showInSidebar(SessionKey(id: session.sessionID, host: session.host)) }
        }
        if let project = session.project {
            Button("Show only \(project.displayName)") { history.showOnly(project: project) }
        }
    }
}

/// Native borderless `NSTextField` for History's search bar.
///
/// Prevents macOS 15/26/27's AutoFill/QuickType suggestion dropdown flash by:
/// 1. Setting `isAutomaticTextCompletionEnabled = false` on the `NSTextField`
///    itself (SwiftUI `TextField` leaves it `true`, so AppKit copies `true`
///    into the shared field editor on every `becomeFirstResponder`).
/// 2. Leaving `placeholderString = nil` (placeholder is drawn by SwiftUI
///    underneath, giving `AutoFillViewService` no text to match heuristics on).
/// 3. Pre-suppressing the window's field editor *before* `super.becomeFirstResponder()`
///    so completions and Writing Tools are disabled before focus lands.
private struct HistorySearchField: NSViewRepresentable {
    @Binding var text: String
    let focusToken: Int
    let onFocusChange: (Bool, NSControl?) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NoAutoFillTextField {
        let field = NoAutoFillTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderString = nil
        field.contentType = nil
        field.isAutomaticTextCompletionEnabled = false
        field.allowsEditingTextAttributes = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.onFocusChange = { [weak field, weak coordinator = context.coordinator] focused in
            DispatchQueue.main.async {
                coordinator?.parent.onFocusChange(focused, focused ? field : nil)
            }
        }
        return field
    }

    func updateNSView(_ field: NoAutoFillTextField, context: Context) {
        context.coordinator.parent = self
        field.isAutomaticTextCompletionEnabled = false
        if field.stringValue != text {
            field.stringValue = text
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            if let window = field.window, window.firstResponder !== field.currentEditor() {
                window.makeFirstResponder(field)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: HistorySearchField
        var lastFocusToken: Int = 0

        init(_ parent: HistorySearchField) {
            self.parent = parent
            self.lastFocusToken = parent.focusToken
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                OverlayFocus.suppressFieldEditorPopups(for: field)
                parent.onFocusChange(true, field)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange(false, nil)
        }
    }

    final class NoAutoFillTextField: NSTextField {
        var onFocusChange: ((Bool) -> Void)?

        override func becomeFirstResponder() -> Bool {
            isAutomaticTextCompletionEnabled = false
            contentType = nil
            if let editor = window?.fieldEditor(true, for: self) as? NSTextView {
                OverlayFocus.suppressFieldEditorPopups(editor)
            }
            let accepted = super.becomeFirstResponder()
            if accepted {
                OverlayFocus.suppressFieldEditorPopups(for: self)
                onFocusChange?(true)
            }
            return accepted
        }

        override func textDidEndEditing(_ notification: Notification) {
            super.textDidEndEditing(notification)
            onFocusChange?(false)
        }
    }
}

/// Fires row selection immediately on AppKit `mouseDown` (like `NSTableView`)
/// rather than waiting ~100ms for SwiftUI's `mouseUp` tap/button recognizer.
/// Mounted as an `.overlay` so every pixel of the row (including badge and
/// tag regions) catches clicks reliably, while leaving `scrollWheel` and
/// `rightMouseDown` (`.contextMenu`) untouched.
private struct RowMouseDownCatcher: NSViewRepresentable {
    let onMouseDown: (HistoryModel.ClickModifier) -> Void
    let onDoubleClick: () -> Void
    let onHover: (Bool) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onMouseDown = onMouseDown
        view.onDoubleClick = onDoubleClick
        view.onHover = onHover
        return view
    }

    func updateNSView(_ nsView: CatcherView, context: Context) {
        nsView.onMouseDown = onMouseDown
        nsView.onDoubleClick = onDoubleClick
        nsView.onHover = onHover
    }

    final class CatcherView: NSView {
        var onMouseDown: ((HistoryModel.ClickModifier) -> Void)?
        var onDoubleClick: (() -> Void)?
        var onHover: ((Bool) -> Void)?
        private var trackingArea: NSTrackingArea?

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let existing = trackingArea { removeTrackingArea(existing) }
            let area = NSTrackingArea(
                rect: .zero,
                options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            trackingArea = area
        }

        override func mouseEntered(with event: NSEvent) {
            onHover?(true)
        }

        override func mouseExited(with event: NSEvent) {
            onHover?(false)
        }

        override func mouseDown(with event: NSEvent) {
            let flags = event.modifierFlags
            if flags.contains(.control) {
                super.mouseDown(with: event)
                return
            }
            let modifier: HistoryModel.ClickModifier = flags.contains(.command) ? .command
                : flags.contains(.shift) ? .shift : .none
            if modifier == .none, event.clickCount == 2 {
                onDoubleClick?()
            } else {
                onMouseDown?(modifier)
            }
        }
    }
}

/// Gives History's list the keyboard: whatever text field holds it lets go,
/// History's own search or any other (the sidebar search, a rename), so the
/// list's ⌘A, ⌘C, ⌘⌫ and ⇧-arrows act on rows (HistoryKeys).
@MainActor
enum HistoryListFocus {
    @discardableResult
    static func take(in window: NSWindow?) -> Bool {
        guard !OverlayKeyboard.isHeld, let window, window.firstResponder is NSTextView else { return false }
        return window.makeFirstResponder(nil)
    }
}
