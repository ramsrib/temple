import SwiftUI
import UniformTypeIdentifiers
import TempleCore

/// The left rail: Pinned, project disclosure groups, footer; search unfolds
/// under the band from the title-bar magnifier. The full browse index — a
/// row here is browsable (click opens); arrow keys only highlight (select ≠
/// open).
struct SidebarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The blocks' and hosts' folds are `model.sidebarFolds`, so the arrow
    /// keys walk only what is on screen.
    private var collapsedHosts: Set<HostID> { model.sidebarFolds.collapsedHosts }
    /// Hoisted out of `SessionRow` so ~150 sidebar rows don't each attach two
    /// `.alert(...)` modifiers to the view graph.
    @State private var renamingSession: Session?
    @State private var draftName = ""
    @State private var draftSeed = ""
    @State private var stoppingSession: Session?

    var body: some View {
        VStack(spacing: 0) {
            if searchOpen {
                header
            }
            sessionList
                // Over a notice, the list's last row fades out rather than
                // ending sliced mid-letter on the notice's edge (UX audit,
                // 2026-12). A bottom gradient overlay matches the opaque
                // sidebar background without forcing an offscreen `.mask`
                // compositing pass over the entire scroll view, and keeps
                // `sessionList`'s identity and scroll position intact.
                .overlay(alignment: .bottom) {
                    if model.autoArchiveNotice != nil || model.remoteNotice != nil {
                        LinearGradient(colors: [Palette.tabStripBackground.opacity(0), Palette.tabStripBackground],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 20)
                            .allowsHitTesting(false)
                    }
                }
            if let notice = model.autoArchiveNotice {
                AutoArchiveNoticeBar(notice: notice,
                                     view: { model.viewAutoArchived() },
                                     undo: { model.undoAutoArchive() },
                                     dismiss: { model.dismissAutoArchiveNotice() })
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            if let notice = model.remoteNotice {
                RemoteNoticeBar(notice: notice,
                                showTitle: model.remoteNoticeAction(notice),
                                show: { model.actOnRemoteNotice(notice) },
                                dismiss: { model.dismissRemoteNotice() })
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            Divider().opacity(0.4)
            footer
        }
        .animation(.easeOut(duration: 0.18), value: model.autoArchiveNotice)
        .animation(.easeOut(duration: 0.18), value: model.remoteNotice)
        // The column's width, for the overlays centred over the detail pane
        // beside it (⌘K, ⌘N, ⌃⇥, ⌘P, ⌘/). A background reader: no layout of its own.
        .background(GeometryReader { geo in
            Color.clear
                .onAppear { model.paneLayout.record(sidebarWidth: geo.size.width) }
                .onChange(of: geo.size.width) { _, width in model.paneLayout.record(sidebarWidth: width) }
        })
        // One surface with the tab strip: the page is a panel on it (PageFrame).
        .background(Palette.tabStripBackground)
        // The rail's actions live in the title bar, where a Mac app keeps
        // them (Finder, Mail, Notes) — not in a row of their own over the
        // list. The magnifier unfolds the search field under the band; the
        // folder opens a project Temple has never seen (a different act from
        // a project row's `+`, which starts a session). The system sidebar
        // toggle is replaced by our own: it is the one item whose glass
        // capsule we cannot switch off, and one capsuled button beside two
        // bare ones read as a mistake. Ours is the same glyph and the same
        // action as the View menu's own Toggle Sidebar (⌘B, `TempleCommands`
        // already replaces the system menu item), so nothing is lost.
        .toolbar(removing: .sidebarToggle)
        .toolbar { toolbarItems }
        .alert("Rename session", isPresented: Binding(
            get: { renamingSession != nil },
            set: { if !$0 { renamingSession = nil } })) {
            TextField("Name", text: $draftName)
            // Saved only if it was changed: the field opens on what the row
            // shows, and saving "Untitled Session" (or the agent's title)
            // as typed would make it the session's name for good.
            Button("Save") {
                if let session = renamingSession, draftName != draftSeed {
                    model.renameSession(session.id, to: draftName)
                }
                renamingSession = nil
            }
            Button("Cancel", role: .cancel) { renamingSession = nil }
        }
        .alert(stopQuestion?.title ?? "", isPresented: Binding(
            get: { stoppingSession != nil },
            set: { if !$0 { stoppingSession = nil } })) {
            // Cancel is the default; Stop ends the agent (keep .destructive so
            // macOS guarantees Return never stops a working remote agent).
            Button("Stop", role: .destructive) {
                if let session = stoppingSession {
                    model.openSessions.remoteTabs.stopSession(sessionID: session.sessionID, host: session.host)
                }
                stoppingSession = nil
            }
            Button("Cancel", role: .cancel) { stoppingSession = nil }
                .keyboardShortcut(.defaultAction)
        } message: {
            if let message = stopQuestion?.message {
                Text(message)
            }
        }
    }

    private func beginRename(_ session: Session) {
        draftName = model.displayTitle(session)
        draftSeed = draftName
        renamingSession = session
    }

    private var stopQuestion: (title: String, message: String)? {
        guard let session = stoppingSession else { return nil }
        return model.openSessions.remoteTabs.stopQuestion(host: session.host, agent: session.agent ?? .claude,
                                                          title: model.displayTitle(session), sessionID: session.sessionID,
                                                          resumable: model.resumability(session.id))
    }

    /// The rail's three toolbar items, ours including the sidebar toggle,
    /// at the trailing edge of the sidebar's section of the band. On macOS
    /// 26 they opt out of the shared glass capsule: AppKit never draws it
    /// over the sidebar material, only once the items have slid into the
    /// bare band, and forming it compacts their spacing in one unanimated
    /// step — a jolt after the slide. Measured frame by frame; a capsule in
    /// both states is not on offer.
    @ToolbarContentBuilder
    private var toolbarItems: some ToolbarContent {
        // Flexible space first: the group sits at the trailing edge of the
        // sidebar's section, by the divider, where Notes and Mail keep the
        // toggle. Without it they hugged the traffic lights.
        ToolbarItem(placement: .automatic) { Spacer() }
        // One item holding both, not two items: separate items — and
        // a ToolbarItemGroup with the capsule off — lay out at the standard
        // ~44pt pitch and read as unrelated. Related actions on the Mac pack
        // into one control (Xcode's navigator switcher); this is that.
        if #available(macOS 26, *) {
            railActions.sharedBackgroundVisibility(.hidden)
        } else {
            railActions
        }
    }

    private var railActions: some ToolbarContent {
        ToolbarItem(placement: .automatic) {
            // No "open a project folder" button here: it sat one slip from
            // the toggle, and a rare action that opens a modal panel beside
            // the most-clicked control in the window got hit by mistake
            // (2026-10-02). It lives on ⌘O, the File menu, ⌘N's picker and
            // the project switcher.
            HStack(spacing: 0) {
                Button {
                    // A hidden rail with search still open: the magnifier
                    // must reveal, not toggle — toggling closed the search the
                    // user was trying to reach and wiped their query.
                    if model.sidebarVisibility.isSidebarHidden || !searchOpen {
                        openSearch()
                    } else {
                        closeSearch()
                    }
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .help("Search sessions")
                SidebarViewOptionsMenu()
                SidebarToggle(model: model, column: model.sidebarColumn)
            }
            // Toolbar-style hover pills on each button, without item padding:
            // ~36pt pitch against the ~44pt of separate items. The small
            // control size gets nearer Xcode's switcher but pins the glyphs
            // at 11pt and ignores an explicit font, so regular it is.
            .buttonStyle(.accessoryBar)
            .imageScale(.large)
        }
    }

    // MARK: Header

    @State private var searchOpen = false
    @State private var searchFocused = false
    @State private var searchFocusToken = 0
    @State private var searchControl: NSControl?

    /// The search field, shown under the title-bar band while search is open.
    /// It folds away when the field is empty and loses focus — nothing typed
    /// means nothing to keep.
    private var header: some View {
        searchField
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 4)
            .onChange(of: searchFocused) { _, focused in
                if !focused && model.searchText.isEmpty { closeSearch() }
            }
            .onChange(of: model.searchText) { _, text in
                // The palette (and the launch focus sweep) clear the query from
                // outside; the field should not stay unfolded over an empty
                // query it isn't editing.
                if text.isEmpty && !searchFocused { closeSearch() }
            }
    }

    private func openSearch() {
        let revealing = model.sidebarVisibility.isSidebarHidden
        withAnimation(.easeOut(duration: 0.15)) {
            searchOpen = true
            // The magnifier survives in the band when the sidebar is
            // collapsed; a search you cannot see is not open. Bring the
            // rail back with the field.
            if revealing {
                model.openSessions.activeTab?.surface?.holdResizeForAnimation()
                model.sidebarVisibility = .all
            }
        }
        // Take focus from a live terminal the same way every other field
        // does (FieldFocus): a plain focus assignment leaves the terminal
        // as first responder, and typing keeps reaching the agent. The
        // focus itself lands a turn later, once the field exists — or, when
        // the column is still sliding in, after it has: a claim on a field
        // inside a hidden split pane does not take, and an unfocused empty
        // field never triggers its own fold.
        if revealing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard searchOpen else { return }
                FieldFocus.claim { searchFocusToken += 1 }
            }
        } else {
            FieldFocus.claim { searchFocusToken += 1 }
        }
    }

    private func closeSearch() {
        model.searchText = ""
        searchFocused = false
        if let control = searchControl, let window = control.window,
           window.firstResponder === control.currentEditor() {
            window.makeFirstResponder(nil)
        }
        withAnimation(.easeInOut(duration: 0.15)) { searchOpen = false }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            NoAutoFillSearchInput(
                placeholder: "Search",
                text: $model.searchText,
                fontSize: 13,
                accessibilityLabel: "Search sessions",
                focusToken: searchFocusToken,
                onFocusChange: { isFocused, control in
                    searchFocused = isFocused
                    if let control { searchControl = control }
                },
                onExitCommand: { closeSearch() }
            )
            Button(action: closeSearch) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Clear and close search")
        }
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        // A fade only: a slide from the top edge would draw over the title
        // bar band, the very artifact the disclosure fix removed.
        .transition(.opacity)
    }

    // MARK: List

    /// A plain scroll of rows, not a `List`. The `.sidebar` List is an AppKit
    /// source list whose row height comes from the system "Sidebar icon size"
    /// through SwiftUI's own delegate — `defaultMinListRowHeight`,
    /// `controlSize` and the table's `rowHeight` were each tried and none
    /// moved a row. Owning the layout makes the row pitch ours to set, and
    /// retires the negative row insets that used to fight the List's indent.
    private var sessionList: some View {
        // The reader adds no layout of its own: the scroll view stays the
        // column's content, as the titlebar inset needs (AGENTS.md).
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                // A plain VStack, not Lazy: under `withAnimation`, a LazyVStack
                // animates children it re-creates from its own origin, so a
                // collapsing project's rows flew up over the header to the top
                // edge before they vanished. The rail is capped (projects and
                // rows per project), so laying every row out is cheap.
                VStack(alignment: .leading, spacing: 0) {
                    if !model.pinnedSessions.isEmpty {
                        groupLabel("Pinned")
                        ForEach(model.pinnedSessions) { session in
                            SessionRow(session: session, onRename: beginRename, onConfirmStop: { stoppingSession = $0 })
                                .padding(.leading, ProjectDisclosure.childInset)
                        }
                    }

                    // ONE displayProjects pass per body: every access refilters and
                    // resorts all sessions, and this body re-runs on every publish.
                    let allProjects = model.displayProjects
                    let openFilterActive = model.sidebarOptions.openOnly
                        && model.searchText.trimmingCharacters(in: .whitespaces).isEmpty
                    if allProjects.isEmpty && !model.isLoading {
                        if openFilterActive {
                            HStack(spacing: 6) {
                                Text("No open sessions")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Button("Show closed") { model.setSidebarOpenOnly(false) }
                                    .buttonStyle(.neutralLink)
                                    .font(.system(size: 12))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                        } else {
                            Text(model.searchText.isEmpty ? "No sessions yet" : "No matches")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 4)
                        }
                    }
                    // One block per machine when grouped by machine, else one:
                    // each lists its shown projects, then, expanded, the ones
                    // its fold row reveals (AppModel.sidebarBlocks).
                    let blocks = model.sidebarBlocks(allProjects)
                    ForEach(Array(blocks.enumerated()), id: \.element.id) { blockIndex, block in
                        if let host = block.host {
                            MachineHeading(host: host, expanded: !collapsedHosts.contains(host), isFirst: blockIndex == 0) {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    model.sidebarFolds.toggle(host, in: \.collapsedHosts)
                                }
                            }
                        }
                        // A folded host hides its projects whole, as a folded
                        // project hides its rows.
                        if !(block.host.map { collapsedHosts.contains($0) } ?? false) {
                            let expanded = model.sidebarFolds.expandedBlocks.contains(block.id)
                            let projects = expanded ? block.shown + block.folded : block.shown
                            ForEach(Array(projects.enumerated()), id: \.element.id) { index, project in
                                ProjectDisclosure(project: project, isFirst: blockIndex == 0 && index == 0,
                                                  showsHost: block.host == nil, underHost: block.host != nil && index == 0,
                                                  onRename: beginRename, onConfirmStop: { stoppingSession = $0 })
                                    .transition(.opacity)
                            }
                            if !block.folded.isEmpty {
                                // The fold is a row in the project headers' own style
                                // (chevron column, tracked uppercase label, rule to the
                                // edge, the group gap above): it folds project GROUPS,
                                // so it speaks the groups' language, the way a project
                                // header folds its rows. Collapsed it ends its block,
                                // "N MORE PROJECTS" with the chevron pointing right;
                                // expanded, what it folded sits above it, after the
                                // projects already shown, and it reads "SHOW FEWER
                                // PROJECTS" with the chevron down, the way a project's
                                // "Show fewer" ends its list. The count is the whole
                                // label, as in the per-project "Show N more".
                                let hidden = block.folded.count
                                let noun = hidden == 1 ? "project" : "projects"
                                ProjectsFoldHeader(
                                    title: expanded ? "Show fewer projects" : "\(hidden) more \(noun)",
                                    spoken: expanded ? "Show fewer projects" : "Show \(hidden) more \(noun)",
                                    expanded: expanded,
                                    // Nothing shown under a host's heading (every
                                    // project is quiet, or folded): the row hangs
                                    // off the heading as a first project would.
                                    underHost: block.host != nil && projects.isEmpty
                                ) {
                                    model.sidebarFolds.toggle(block.id, in: \.expandedBlocks)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 8)
            }
            // With "Show scroll bars: Always" set in System Settings, AppKit gives
            // the scroll view a legacy scroller: a permanent ~15pt bar with a
            // track, running the full height beside every row. Setting
            // scrollerStyle on the NSScrollView does not stick (AppKit re-applies
            // the system style on layout), so the indicator is removed outright —
            // the sidebar is a short list you can see the extent of, not a
            // document you navigate by scroll position.
            .scrollIndicators(.never)
            .clipped()
            // Nothing in the list moves while the pointer is over it.
            .onHover { model.sidebarPointerInside = $0 }
            .background(SidebarScrollers())
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sessions")
            // History's "Show in Sidebar". A row folded away (a collapsed
            // project, past its Show more, or a project past the cap) has no
            // view to scroll to; the highlight still marks it.
            .onChange(of: model.sidebarReveal) { _, reveal in
                guard let reveal else { return }
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(Self.rowScrollID(reveal.session), anchor: .center)
                }
            }
            // Smoothly bring the newly active project (and its sessions below
            // its header) into view whenever projects switch outside the rail.
            .onChange(of: model.sidebarProjectReveal) { _, reveal in
                guard let reveal else { return }
                let target = Self.projectScrollID(reveal.project)
                if reduceMotion {
                    proxy.scrollTo(target, anchor: .top)
                } else {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                }
            }
        }
    }

    /// A project row's scroll target. Pinned copies of a row carry none, so a
    /// reveal lands on the row inside its project.
    /// The session's id on its host: the same id on two hosts is two rows.
    static func rowScrollID(_ session: SessionKey) -> String { "sidebar-row:\(session.host.rawValue)/\(session.id)" }

    /// A project header's scroll target, used to scroll the active project and
    /// its sessions into view on project switch.
    static func projectScrollID(_ project: ProjectKey) -> String {
        "sidebar-project:\(project.host.rawValue)/\(project.path)"
    }

    /// A group heading without a disclosure, in the project headers' language.
    private func groupLabel(_ title: String) -> some View {
        HStack(spacing: 10) {
            Text(title.uppercased())
                .font(.system(size: 11, weight: .medium))
                .tracking(1.4)
                .foregroundStyle(.secondary)
            Rectangle().fill(Palette.hairline).frame(height: 1)
        }
        .padding(.leading, ProjectDisclosure.labelInset)
        .padding(.trailing, 4)
        .frame(height: 28)
        .padding(.top, 12)
        // The List's Section used to announce this as a heading; the
        // stack has to say so itself.
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: Footer

    /// A gear that opens a MENU — a bare gear button that jumped straight to
    /// a Settings tab read as broken (a gear promises choices). The menu pops
    /// UPWARD, right-aligned over the window: the gear sits in the window's
    /// bottom corner, and a default drop-down spilled outside the window.
    private var footer: some View {
        // One line. The bar earns its place as the edge the list stops at —
        // content scrolling clean off the window's bottom feels unfinished —
        // so it holds only what has to be always visible: the meters and the
        // gear. (A single-user app has nothing to say with an avatar.)
        // Meters on the right beside the gear, where they were before the
        // Sep 22 redesign put them on the left: the footer's left edge sits
        // under the project headers and reads as part of the list, and the
        // meters are status, not content — they belong with the gear.
        HStack(spacing: 4) {
            Spacer()
            UsageMeterView(usage: model.usage)
            FooterGearButton(model: model)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(height: 36)
    }
}

/// Temple archived sessions nobody can resume any more, their transcript or
/// their folder gone (ADR-030): said once, at the foot of the rail the rows
/// left from, with View (History's Archived scope, narrowed to exactly these)
/// and Undo. Not a timer: it stays until Undo, × or the end of the run, and is
/// still there when a hidden sidebar comes back.
private struct AutoArchiveNoticeBar: View {
    let notice: AppModel.AutoArchiveNotice
    let view: () -> Void
    let undo: () -> Void
    let dismiss: () -> Void

    /// Two rows, so the sentence never shares a line with its verbs: the
    /// message (two lines at most) and the dismiss on top, View and Undo
    /// under it at the trailing edge.
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Text(notice.message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(notice.help)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss notice")
            }
            HStack(spacing: 12) {
                Spacer(minLength: 0)
                Button("View", action: view)
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 11.5))
                Button("Undo", action: undo)
                    .buttonStyle(.neutralLink)
                    .font(.system(size: 11.5))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.surfaceFill))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.hairline))
    }
}

/// A session on a host was left running: said once, at the foot of the
/// rail, with a link to the host's "Running sessions on <host>" (named in
/// full) and dismiss. Not a timer; it stays until the link, × or the end of
/// the run. A line that says something is still running is orange, as
/// every such line is.
private struct RemoteNoticeBar: View {
    let notice: RemoteNotice
    let showTitle: String?
    let show: () -> Void
    let dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 6) {
                Text(notice.message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(notice.saysStillRunning ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
                    .lineLimit(4)
                Spacer(minLength: 4)
                Button(action: dismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .frame(width: 14, height: 14)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss notice")
            }
            if let showTitle {
                HStack(spacing: 12) {
                    Spacer(minLength: 0)
                    Button(action: show) {
                        Text(showTitle)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                            .multilineTextAlignment(.trailing)
                    }
                    .buttonStyle(.neutralLink)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.surfaceFill))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.hairline))
    }
}

/// Compact subscription usage: one headline percentage per agent (the most
/// constrained window). Click for the full card — per-window severity bars —
/// which also refreshes. Renders NOTHING until a reader succeeds, so
/// machines without a subscription login never see it.
private struct UsageMeterView: View {
    @ObservedObject var usage: UsageMeterModel
    @State private var showingCard = false
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    var body: some View {
        let headlines: [(agent: Agent, pct: Int)] = [
            usage.claudeHeadlinePct.map { (Agent.claude, $0) },
            usage.codexHeadlinePct.map { (Agent.codex, $0) },
            usage.geminiHeadlinePct.map { (Agent.antigravity, $0) },
        ].compactMap { $0 }
        // Numbers, or nothing. The footer is glanced at all day: a stale
        // number is easy to ignore, and anything that pulls the eye — a
        // glyph, a color — is not, least of all for something the user may
        // not be able to fix. What went wrong is in the card, opened on
        // purpose, and in the usage log file (UsageLog) for later.
        if !headlines.isEmpty {
            let spoken = headlines.map { "\($0.agent.displayName) \($0.pct)%" }.joined(separator: ", ")
            Button {
                usage.manualRefresh()   // the card should show fresh numbers
                showingCard = true
            } label: {
                HStack(spacing: 5) {
                    ForEach(Array(headlines.enumerated()), id: \.element.agent) { index, headline in
                        if index > 0 {
                            Text("·").font(.system(size: 10)).foregroundStyle(.tertiary)
                        }
                        HStack(spacing: 3) {
                            AgentBadge(agent: headline.agent, size: 10)
                            percent(headline.pct)
                        }
                    }
                }
                .padding(.horizontal, 6)
                .frame(height: 22)
                .background(hovering || showingCard ? Palette.hoverFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { rawHovering = $0 }
            .help(usage.headlineHelp ?? "View subscription usage")
            .accessibilityLabel("Subscription usage")
            .accessibilityValue(spoken)
            // Dev-only, the snapshot gate's: TEMPLE_SNAPSHOT_PRESENT=usage-card
            // opens the card once the meter first shows, for a snapshot.
            .onAppear {
                let env = ProcessInfo.processInfo.environment
                guard env["TEMPLE_SNAPSHOT_DIR"] != nil, env["TEMPLE_SNAPSHOT_PRESENT"] == "usage-card" else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { showingCard = true }
            }
            .popover(isPresented: $showingCard, arrowEdge: .bottom) {
                UsageCard(usage: usage)
                    .popoverTheme()
            }
        }
    }

    private func percent(_ pct: Int) -> some View {
        Text("\(pct)%")
            .font(.system(size: 11))
            .foregroundStyle(UsageSeverity.color(pct: Double(pct), resting: .secondary))
    }
}

/// ccmeter's severity bands: fine → orange at 80 → red at 95.
private enum UsageSeverity {
    static func color(pct: Double, resting: Color = .green) -> Color {
        if pct >= 95 { return .red }
        if pct >= 80 { return .orange }
        return resting
    }
}

/// The rich readout the tooltip could never be (tooltips are plain text):
/// a section per provider, a severity-colored bar per window.
private struct UsageCard: View {
    @ObservedObject var usage: UsageMeterModel
    @State private var spinDegrees = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Silence means live: the stale line appears only once the
            // reader has missed enough polls that the numbers can't be
            // trusted. Two definitive states are named at once, each with
            // its remedy: permission is one click away — the refresh control
            // is the one that may ask — and a rejected token needs a sign-in.
            let attention: String? = usage.claudeNeedsPermission
                ? "Temple needs permission to read the Claude Code sign-in. Refresh to allow."
                : usage.claudeSignInStale ? "Sign-in rejected. Run claude auth login." : nil
            // What Claude Code said instead of figures (ADR-059). Facts about
            // the sign-in, not failures: only signed out asks for anything.
            let claudeNote: String? = usage.claudeSignedOut
                ? "Claude Code is not signed in on this Mac. Run claude auth login in a terminal."
                : usage.claudeNoPlanLimits.map(Self.claudeNoPlanLimitsLine)
            if let claudeNote {
                section(agent: .claude, name: "Claude", plan: nil, rows: [],
                        footnote: claudeNote, showsRefresh: true, footnoteWarns: usage.claudeSignedOut)
            } else if let claude = usage.claude {
                section(agent: .claude, name: "Claude", plan: claude.plan?.capitalized,
                        rows: claudeRows(claude),
                        footnote: attention.map { $0 + (usage.claudeUpdatedAt.map { " Read \(RelativeTime.string(from: $0))." } ?? "") }
                            ?? usage.claudeStaleSince.map {
                                "Couldn't refresh. Read \(RelativeTime.string(from: $0))."
                            },
                        showsRefresh: true,
                        footnoteWarns: attention != nil || usage.claudeStaleSince != nil)
            } else if let attention {
                // Started without figures: nothing to chart, still something to say.
                section(agent: .claude, name: "Claude", plan: nil, rows: [],
                        footnote: attention, showsRefresh: true, footnoteWarns: true)
            }
            let claudeShown = usage.claude != nil || attention != nil || claudeNote != nil
            let codexNote = usage.codexNotice.flatMap(Self.codexLine)
            let codexShown = usage.codex != nil || codexNote != nil
            if claudeShown && codexShown {
                Divider()
            }
            if let codexNote {
                section(agent: .codex, name: "Codex", plan: nil, rows: [],
                        footnote: codexNote, showsRefresh: !claudeShown,
                        footnoteWarns: usage.codexNotice == .signedOut)
            } else if let codex = usage.codex {
                // A live reading is silent until it stops being live; a
                // snapshot says how old it is, always.
                section(agent: .codex, name: "Codex", plan: CodexPlanName.label(for: codex.plan),
                        rows: codexRows(codex),
                        footnote: codex.live
                            ? usage.codexStaleSince.map { "Couldn't refresh. Read \(RelativeTime.string(from: $0))." }
                            : codex.capturedAt.map { "As of the last Codex turn, \(RelativeTime.string(from: $0))" },
                        showsRefresh: !claudeShown,
                        footnoteWarns: codex.live && usage.codexStaleSince != nil)
            }
            // Signed out shows its advice with or without figures, as
            // Claude's does: the card is open because another meter has a
            // number, and this is where the remedy belongs.
            if usage.gemini != nil || usage.geminiSignedOut {
                let gemini = usage.gemini ?? GeminiUsage(groups: [])
                if claudeShown || codexShown { Divider() }
                // Titled by the logo beside it (a "Gemini" heading by the
                // Antigravity mark read as another app), each quota group a
                // subheading, so Antigravity's Claude and GPT models are not
                // taken for the Claude subscription above (cold read, 2026-12).
                section(agent: .antigravity, name: "Antigravity", plan: nil,
                        rows: [],
                        groups: gemini.shownGroups.map { ($0.isGemini ? "Gemini models" : $0.name, windowRows($0)) },
                        footnote: usage.geminiSignedOut
                            ? "Antigravity is signed out. Start an Antigravity session to sign in."
                                + (usage.geminiUpdatedAt.map { " Read \(RelativeTime.string(from: $0))." } ?? "")
                            : usage.geminiStaleSince.map { "Couldn't refresh. Read \(RelativeTime.string(from: $0))." },
                        showsRefresh: !claudeShown && !codexShown,
                        footnoteWarns: usage.geminiSignedOut || usage.geminiStaleSince != nil)
            }
        }
        .padding(16)
        .frame(width: 264)
    }

    /// The card's own refresh: the meter click already refreshes on the way
    /// in, but the card stays open while you watch a window drain. Lives IN
    /// the first section's header row, in the same trailing column as the
    /// percentages — an overlay can only eyeball that alignment; sharing the
    /// column makes it structural. The fetch usually finishes in
    /// milliseconds, so the arrow spins a full turn as the click's
    /// acknowledgment.
    private var refreshButton: some View {
        Button {
            // The one control that may raise a Keychain prompt: it is the
            // explicit ask, and the stale line it sits beside is what sent the
            // user here. Opening the card must not do this.
            usage.manualRefresh(retryingCredentials: true)
            withAnimation(.easeInOut(duration: 0.7)) { spinDegrees += 360 }
        } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(spinDegrees))
                .frame(width: 18, height: 18, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Refresh now")
    }

    // Each says on which machine and, where the person may want their
    // plan's limits instead, how to get them (cold read, docs/copy-review.md).
    static func claudeNoPlanLimitsLine(_ reason: NoPlanLimitsReason) -> String {
        switch reason {
        case .apiKey:
            return "Claude Code uses an API key on this Mac, so there are no plan limits to show. To use your plan, remove the key and run claude auth login."
        case .otherProvider(let name):
            return "Claude Code uses \(name ?? "a provider other than Anthropic") on this Mac, so there are no plan limits to show."
        }
    }

    static func codexLine(_ notice: CodexLiveUsage.Outcome) -> String? {
        switch notice {
        case .signedOut: return "Codex is not signed in on this Mac. Run codex login in a terminal."
        case .noPlanLimits(.apiKey):
            return "Codex uses an API key on this Mac, so there are no plan limits to show. To use your ChatGPT plan, run codex login."
        case .noPlanLimits(.otherProvider):
            return "Codex uses a provider other than OpenAI on this Mac, so there are no plan limits to show."
        case .spendOnly: return "Codex uses a pay-as-you-go provider on this Mac, so there are no plan limits to show."
        case .usage, .failed: return nil
        }
    }

    private func claudeRows(_ claude: ClaudeUsage) -> [(String, Double)] {
        var rows: [(String, Double)] = []
        if let window = claude.fiveHour { rows.append(("5-hour", window.pct)) }
        if let window = claude.weekly { rows.append(("Weekly", window.pct)) }
        for scope in claude.scoped { rows.append((scope.label, scope.pct)) }
        if let credits = claude.creditsPct { rows.append(("Credits", credits)) }
        return rows
    }

    private func windowRows(_ group: GeminiQuotaGroup) -> [(String, Double)] {
        var rows: [(String, Double)] = []
        if let window = group.fiveHour { rows.append(("5-hour", window.pct)) }
        if let window = group.weekly { rows.append(("Weekly", window.pct)) }
        return rows
    }

    private func codexRows(_ codex: CodexUsage) -> [(String, Double)] {
        var rows: [(String, Double)] = []
        if let window = codex.fiveHour { rows.append(("5-hour", window.pct)) }
        if let window = codex.weekly { rows.append(("Weekly", window.pct)) }
        return rows
    }

    @ViewBuilder
    private func section(agent: Agent, name: String, plan: String?,
                         rows: [(String, Double)],
                         groups: [(title: String, rows: [(String, Double)])] = [],
                         footnote: String?,
                         showsRefresh: Bool, footnoteWarns: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                AgentBadge(agent: agent, size: 12)
                Text(name)
                    .font(.system(size: 12, weight: .semibold))
                if let plan {
                    Text(plan)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
                if showsRefresh {
                    Spacer(minLength: 8)
                    refreshButton
                        .frame(width: 36, alignment: .trailing)
                }
            }
            usageRows(rows)
            // A further quota under the same plan (Antigravity's Claude and
            // GPT models): its name, then its own windows.
            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                Text(group.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                usageRows(group.rows)
            }
            if let footnote {
                // Codex's as-of line is a fact about how its numbers work, so
                // it sits quiet with everything else that isn't asking
                // for attention. A failed refresh is not that: the rows above
                // it are wrong, and a note nobody reads is how this stayed
                // invisible in the first place.
                Text(footnote)
                    .font(.system(size: 10))
                    .foregroundStyle(footnoteWarns ? AnyShapeStyle(Color.orange)
                                                   : AnyShapeStyle(Palette.quietText))
            }
        }
    }
}

extension UsageCard {
    fileprivate func usageRows(_ rows: [(String, Double)]) -> some View {
        ForEach(rows, id: \.0) { label, pct in
            HStack(spacing: 8) {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 58, alignment: .leading)
                UsageBar(pct: pct)
                Text("\(Int(pct.rounded()))%")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(UsageSeverity.color(pct: pct, resting: .primary))
                    .frame(width: 36, alignment: .trailing)
            }
        }
    }
}

/// One window's fill against its cap — green until 80, orange until 95, red.
private struct UsageBar: View {
    let pct: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(UsageSeverity.color(pct: pct))
                    .frame(width: max(5, geo.size.width * min(pct, 100) / 100))
            }
        }
        .frame(height: 5)
    }
}

/// Footer settings button opening a themed popover cleanly above the gear,
/// matching the adjacent usage card and titlebar project menu.
private struct FooterGearButton: View {
    @ObservedObject var model: AppModel
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { (rawHovering || model.footerMenuPresented) && !overlayActive }

    var body: some View {
        Button { model.footerMenuPresented.toggle() } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 12.5))
                .foregroundStyle(hovering ? .primary : .secondary)
                .frame(width: 22, height: 22)
                .background(hovering ? Palette.hoverFill : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { rawHovering = $0 }
        .help("Settings and more")
        .accessibilityLabel("Settings")
        .popover(isPresented: $model.footerMenuPresented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 1) {
                FooterMenuRow(title: "Settings…", symbol: "gearshape", shortcut: "⌘,") {
                    model.footerMenuPresented = false
                    model.openSessions.openSettings()
                }
                FooterMenuRow(title: "Keyboard Shortcuts", symbol: "keyboard", shortcut: "⌘/") {
                    model.footerMenuPresented = false
                    model.toggleShortcuts()
                }
                Divider().padding(.vertical, 4)
                FooterMenuRow(title: "About Temple", symbol: "info.circle", shortcut: nil) {
                    model.footerMenuPresented = false
                    WorkingAppIcon.showAbout()
                }
            }
            .padding(6)
            .frame(width: 214)
            .popoverTheme()
        }
    }
}

private struct FooterMenuRow: View {
    let title: String
    let symbol: String
    let shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(width: 15)
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(hovering ? Palette.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A project's expander: a quiet text line that continues the list it sits
/// in, not a control of its own. "Show N more" and "Show fewer" are both this,
/// so they cannot drift apart in size, tone or height.
private func sidebarExpander(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action)
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .frame(height: 26)
}

/// The rail-level fold over the projects past the cap, set exactly like a
/// project header (`ProjectDisclosure.headerLabel`: the 12pt chevron column,
/// the 11pt tracked uppercase label, the hairline to the trailing edge, 28pt
/// tall, the 12pt group gap above) because it folds groups the way a header
/// folds rows. What keeps it from reading as one more project: the label is a
/// count or a verb, never a name; the pointer lifts the label a tone (a header
/// shows its `+` instead, which this row has no use for); and to VoiceOver it
/// is a button that says what it does, not a header. A real `Button`, so the
/// keyboard reaches it and it reports as one; the plain style keeps the
/// header's look.
private struct ProjectsFoldHeader: View {
    /// What is drawn, uppercased like a project name.
    let title: String
    /// What VoiceOver says: the action in full ("Show 10 more projects").
    let spoken: String
    /// Chevron down (the projects are out) or right (they are folded away).
    let expanded: Bool
    /// First under a machine heading: the small gap a first project takes.
    var underHost = false
    let action: () -> Void
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 12)
                Text(title.uppercased())
                    .font(.system(size: 11, weight: .medium))
                    .tracking(1.4)
                    .foregroundStyle(hovering ? .primary : .secondary)
                    .lineLimit(1)
                    // The label is the control's whole meaning; the rule is
                    // decoration and gives way first (the rail is narrow).
                    .layoutPriority(1)
                Rectangle()
                    .fill(Palette.hairline)
                    .frame(minWidth: 0, maxHeight: 1)
                    .frame(height: 1)
                    .padding(.leading, 4)
            }
            .frame(height: 28)
            // Whole row is the control (chevron, label, rule, empty space),
            // like a header's tap target.
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
        .padding(.top, underHost ? 4 : 12)
        .onHover { rawHovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
        .accessibilityLabel(spoken)
    }
}

/// A project as a Codex-style disclosure group (default expanded) with a
/// per-project "Show more".
private struct ProjectDisclosure: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.undoManager) private var undoManager
    let project: SessionRowProject
    /// Only the dev-only fold hook reads this.
    var isFirst = false
    /// Off under a machine heading, which already names the machine.
    var showsHost = true
    /// The first project under a host's heading: it hangs off the host
    /// (a small gap above) rather than standing a group apart.
    var underHost = false
    let onRename: (Session) -> Void
    let onConfirmStop: (Session) -> Void
    private var topGap: CGFloat { underHost ? 4 : Self.headerGap }
    private var headerHeight: CGFloat { topGap + ProjectHeaderTitle.lineHeight }
    /// Folded or not, and the rows revealed by Show older, are the model's
    /// (`sidebarFolds`), so the arrow keys skip what a fold hides.
    private var expanded: Bool { !model.sidebarFolds.collapsedProjects.contains(project.key) }
    private func toggleExpanded() { model.sidebarFolds.toggle(project.key, in: \.collapsedProjects) }
    @State private var rawHeaderHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var headerHovering: Bool { rawHeaderHovering && !overlayActive }

    private var extra: Int { model.sidebarFolds.extraRows[project.key] ?? 0 }
    private func setExtra(_ value: Int) { model.sidebarFolds.extraRows[project.key] = value == 0 ? nil : value }

    private static let batch = 10

    private var layout: (open: [Session], closed: [Session], hidden: Int) { model.sidebarRows(project) }

    /// Session rows indent one shallow step: the badge starts under the
    /// project label's first letter (header: 4pt padding + 12pt chevron column
    /// + 6pt gap = 22; row: this inset + its own 10pt padding), so the title
    /// sits one badge width inside the heading. Manual header + rows because
    /// DisclosureGroup's child outline indent is fixed and much deeper.
    static let childInset: CGFloat = 12

    /// The project label's column: the header's 4pt padding, its 12pt chevron
    /// column and the 6pt gap. The Pinned label and the rail-level "Show N
    /// more projects" line up on it.
    static let labelInset: CGFloat = 4 + 12 + 6

    /// Where a project dragged over THIS one would land: a line above the
    /// header (before) or under the last visible row (after). Read from the
    /// model's single slot so only one line exists in the whole rail.
    private var dropIndicator: Edge? {
        model.projectDropSlot?.key == project.key ? model.projectDropSlot?.edge : nil
    }

    private func hasFooterRow(hidden: Int) -> Bool { hidden > 0 || extra > 0 }

    /// This project is the one being dragged: the whole group fades, not just
    /// its header — the thing in hand is the project.
    private var inHand: Bool { model.draggedProjectKey == project.key }

    var body: some View {
        header
        // The disclosure: rows leave the tree when collapsed — nothing is
        // built or laid out for a folded project — and the group clips, so
        // the reveal and the fold both happen inside the group's own box,
        // under its header. Departing rows keep their last frame while they
        // fade, and the shrinking clip swallows them from the bottom. (The
        // previous measure-then-frame approach kept collapsed rows alive at
        // zero height and painted one stale frame on every height change.)
        VStack(alignment: .leading, spacing: 0) {
            if expanded {
                rows
            }
        }
        .clipped()
        // A drag in hand when the app goes inactive or this project leaves
        // the list ends there, saving nothing.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            endReorder()
        }
        .onDisappear { endReorder() }
        // Dev-only (WindowSnapshot): fold/unfold the first project so the
        // animation can be captured frame by frame without a click. Only the
        // first disclosure of a snapshot run subscribes; every other one gets
        // an empty publisher, so production pays nothing per project.
        .onReceive(WindowSnapshot.debugPublisher(for: .templeDebugToggleFirstProject, enabled: isFirst)) { _ in
            withAnimation(.easeInOut(duration: 0.18)) { toggleExpanded() }
        }
    }

    @ViewBuilder
    private var rows: some View {
            let layout = self.layout
            let footer = hasFooterRow(hidden: layout.hidden)
            let open = arranged(layout.open), closed = arranged(layout.closed)
            let lastID = (closed.last ?? open.last)?.id
            // The open sessions first, at full strength with their activity
            // dot; the closed ones follow in gray with their age (SessionRow).
            // Same pitch throughout, no box and no gap. Each group is in the
            // session sort, and each reorders by dragging within itself.
            ForEach(open) { session in
                row(session, group: open, isLast: session.id == lastID, footer: footer)
            }
            ForEach(closed) { session in
                row(session, group: closed, isLast: session.id == lastID, footer: footer)
            }
            if footer {
                HStack(spacing: 10) {
                    if layout.hidden > 0 {
                        // The count is the whole label: it says how deep the
                        // project goes, so a click on a 53-session project is
                        // no surprise. "Older": what is folded is outside the
                        // last week, or past the first rows. Each click
                        // reveals one batch.
                        sidebarExpander("Show \(layout.hidden) older") { setExtra(extra + Self.batch) }
                    }
                    if extra > 0 {
                        sidebarExpander("Show fewer") { setExtra(0) }
                    }
                }
                // Starts on the session title column, under the row text — a
                // continuation of the list, not a control of its own. Spans
                // the row so it drops (and draws its insertion line) across
                // the same width as a session row, not just under the button.
                .padding(.leading, Self.childInset + 31)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(inHand ? 0.4 : 1)
                .transition(.opacity)
                .onDrop(of: [Self.dragType], delegate: dropDelegate(row: "footer", edge: .bottom))
                .overlay(alignment: .bottom) {
                    if dropIndicator == .bottom { dropLine }
                }
            }
    }

    /// One session row: the project's drop target (for a dragged project),
    /// and its own drag to reorder within its group.
    @ViewBuilder
    private func row(_ session: Session, group: [Session], isLast: Bool, footer: Bool) -> some View {
        let inHandRow = reorder?.id == session.id
        SessionRow(session: session, onRename: onRename, onConfirmStop: onConfirmStop)
            .padding(.leading, Self.childInset)
            // The row in hand rides on the pointer, lifted by an opaque card
            // and a shadow (no scaling: it blurs the title); the others keep
            // their slots and glide aside as its slot moves.
            .background {
                if inHandRow {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Palette.panelBackground)
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.hairline))
                        .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                        .padding(.leading, Self.childInset)
                }
            }
            .offset(y: inHandRow ? reorder?.offset ?? 0 : 0)
            .zIndex(inHandRow ? 2 : 0)
            .animation(reorder != nil && !inHandRow ? .easeInOut(duration: 0.16) : nil,
                       value: reorder?.proposed)
            .background(Color.clear.id(SidebarView.rowScrollID(session.id)))
            .opacity(inHand ? 0.4 : 1)
            .transition(.opacity)
            // A press that moves 4 pt is a drag; one that doesn't is the
            // row's click (open the session). High priority so the row's
            // button doesn't take the press first.
            .highPriorityGesture(reorderGesture(session, group: group))
            .onDrop(of: [Self.dragType], delegate: dropDelegate(row: session.sessionID, edge: .bottom))
            .overlay(alignment: .bottom) {
                if dropIndicator == .bottom, !footer, isLast { dropLine }
            }
    }

    // MARK: Reorder sessions

    /// A session row in hand (round 3, after astra's review): an in-app
    /// gesture, as the tab strip's, not system drag-and-drop. That was a
    /// data transfer between drop targets; it needed a declared type, a
    /// preview handed to the system, and drop delegates each redrawing the
    /// rail, and it lagged and missed. Here the row follows the pointer,
    /// the others slide aside, and the order is written once, on release.
    struct Reorder: Equatable {
        let id: SessionKey
        /// The group in hand (the open or the closed rows), as it was.
        let original: [SessionKey]
        /// The same group with the row in hand at its current slot.
        var proposed: [SessionKey]
        /// The row's distance from its current slot, so it stays under the pointer.
        var offset: CGFloat
        var cancelled = false
    }
    @State private var reorder: Reorder?
    @State private var reorderWatch: Any?

    /// The rows of one group, in the drag's proposed order while one of them
    /// is in hand.
    private func arranged(_ rows: [Session]) -> [Session] {
        guard let reorder, rows.contains(where: { $0.id == reorder.id }) else { return rows }
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        return reorder.proposed.compactMap { byID[$0] }
    }

    private func reorderGesture(_ session: Session, group: [Session]) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .global)
            .onChanged { value in
                if reorder == nil {
                    // A group of one has nowhere to go.
                    guard group.count > 1 else { return }
                    let ids = group.map(\.id)
                    reorder = Reorder(id: session.id, original: ids, proposed: ids, offset: 0)
                    model.sessionReorderActive = true
                    watchReorder()
                }
                propose(session, group: group, value)
            }
            .onEnded { value in
                // From where it was let go, not the last move seen.
                propose(session, group: group, value)
                guard let done = reorder, done.id == session.id else { return }
                if !done.cancelled, done.proposed != done.original,
                   let at = done.proposed.firstIndex(of: done.id) {
                    // Written once: above the row now below it, or below the
                    // one above it at the end.
                    if at + 1 < done.proposed.count {
                        model.moveSession(done.id, before: done.proposed[at + 1])
                    } else {
                        model.moveSession(done.id, after: done.proposed[at - 1])
                    }
                }
                endReorder()
            }
    }

    /// Where the row in hand would land for this pointer position. Off the
    /// sidebar sideways it would land nowhere: the row goes back, and a
    /// release there changes nothing (it comes out again if the pointer
    /// returns). A group that changed under the drag (a session opened,
    /// closed or archived) ends it: the slots it was counting are gone.
    private func propose(_ session: Session, group: [Session], _ value: DragGesture.Value) {
        guard var current = reorder, current.id == session.id, !current.cancelled,
              let from = current.original.firstIndex(of: session.id) else { return }
        guard Set(group.map(\.id)) == Set(current.original) else {
            current.cancelled = true
            current.proposed = current.original
            current.offset = 0
            reorder = current
            return
        }
        guard abs(value.translation.width) <= Self.reorderReach else {
            current.proposed = current.original
            current.offset = 0
            withAnimation(.easeInOut(duration: 0.16)) { reorder = current }
            return
        }
        let to = SessionReorderMath.slot(from: from, count: current.original.count,
                                         translation: value.translation.height, rowHeight: Self.rowHeight)
        var proposed = current.original
        proposed.remove(at: from)
        proposed.insert(session.id, at: to)
        current.proposed = proposed
        current.offset = SessionReorderMath.offset(from: from, to: to, count: current.original.count,
                                                   translation: value.translation.height, rowHeight: Self.rowHeight)
        reorder = current
    }

    /// How far sideways the pointer can stray and still be reordering: past
    /// it the pointer is off the list or well on its way (the sidebar is
    /// 240 to 360 pt wide).
    static let reorderReach: CGFloat = 160

    /// The row settles into its slot; the gesture's watchers go. Safe to
    /// call twice: every way a drag can end comes here.
    private func endReorder() {
        if reorder != nil {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { reorder = nil }
            model.sessionReorderActive = false
        }
        if let monitor = reorderWatch { NSEvent.removeMonitor(monitor) }
        reorderWatch = nil
    }

    /// For this gesture only. Escape puts the row back (the key still goes
    /// on to whatever has focus once nothing is in hand). And a gesture the
    /// system cancels never reaches onEnded (the tab strip's lesson): the
    /// row would stay lifted, the sidebar's order held and Escape swallowed
    /// for good. Every drag ends with a mouse-up here or the app going
    /// inactive, so both end whatever onEnded didn't, saving nothing.
    private func watchReorder() {
        if let monitor = reorderWatch { NSEvent.removeMonitor(monitor) }
        reorderWatch = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseUp]) { event in
            if event.type == .leftMouseUp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { endReorder() }
                return event
            }
            guard event.keyCode == 53, reorder != nil else { return event }
            reorder?.cancelled = true
            reorder?.proposed = reorder?.original ?? []
            reorder?.offset = 0
            return nil
        }
    }

    /// Every session row's height (SessionRow's frame).
    static let rowHeight: CGFloat = 32

    // MARK: Drag to reorder

    /// The drag payload is a private, in-process type — never plain text — so a
    /// drop that misses the rail cannot paste a path into a live terminal.
    static let dragType = UTType(exportedAs: "com.sriramb.temple.project-order")
    /// The gap above a heading, inside its hit shape and drop target.
    static let headerGap: CGFloat = 12

    /// The insertion line: where the dragged project will land if released now.
    private var dropLine: some View {
        Capsule()
            .fill(Palette.accent)
            .frame(height: 2)
            .padding(.horizontal, 6)
    }

    /// `edge` is where a drop on this row lands the project: `.top` = before
    /// this project, `.bottom` = after it. nil lets the header decide by which
    /// half the pointer is in — the collapsed case, where the header is the
    /// only row this project has.
    private func dropDelegate(row: String, edge: Edge?) -> ProjectDropDelegate {
        ProjectDropDelegate(model: model, target: project.key, row: "\(project.key.host.rawValue):\(project.path)#\(row)") { point in
            edge ?? (point.y < headerHeight / 2 ? .top : .bottom)
        }
    }

    /// Right-click a project header: the folder itself (the session row has its
    /// copies/reveal group; this is the project's), then put it away. Reordering
    /// is a drag — the header is the handle — so there are no Move items.
    @ViewBuilder
    private var headerContextMenu: some View {
        if let url = project.localDirectoryURL {
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        Button("Copy path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(project.path, forType: .string)
        }
        Button("Show in History") { model.showInHistory(project: project.key) }
        if !project.key.host.isLocal, model.remoteHost(project.key.host) != nil {
            // What Temple started on that host and still runs there, with
            // Open and Stop: reachable from the project, not only from
            // Settings.
            // Only for an enabled host.
            Button(RemoteCopy.sessionsOnMenuItem(project.key.host.rawValue)) {
                model.showRemoteSessions(project.key.host)
            }
            Button("Manage Hosts…") { model.showHostsManager() }
        }
        Divider()
        if hasOpenTabs {
            // Named rather than merely greyed out, like the session row's item.
            Button("Close tabs to archive") {}
                .disabled(true)
        } else {
            Button("Archive project") {
                model.archiveProject(project.key, undoManager: undoManager)
            }
        }
    }

    private var hasOpenTabs: Bool {
        model.openSessions.tabs.contains { $0.kind == .session && $0.projectKey == project.key }
    }

    private var header: some View {
        headerLabel
        // The group in hand fades: the chip under the pointer is the project
        // now, and the gap it leaves is where it came from.
        .opacity(inHand ? 0.4 : 1)
        .padding(.horizontal, 4)
        // The gap between groups belongs to the header — inside its hit
        // shape, its drop target and its measured height — so a project
        // dragged down the rail never crosses a dead band where the
        // insertion line blinks off. It also puts the "before this project"
        // line in the gap, where an insertion between groups reads right.
        .padding(.top, topGap)
        // No hover pill: a filled pill under a rule-style heading fought the
        // rule. Hover shows the `+`; the label's tone lifts a step instead.
        .animation(.easeOut(duration: 0.12), value: headerHovering)
        // Whole row toggles the disclosure (name, icon, empty space) —
        // matching the chevron. The `+` overlay keeps its own action.
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            switch phase {
            case .active: rawHeaderHovering = true
            case .ended: rawHeaderHovering = false
            }
        }
        .onTapGesture { withAnimation(.easeInOut(duration: 0.18)) { toggleExpanded() } }
        .contextMenu { headerContextMenu }
        .overlay(alignment: .topTrailing) {
            // Quiet until the pointer is on the row, like Finder's "Hide".
            // Mounted only while hovering so every idle project header doesn't
            // allocate an AppKit `NewSessionMenuButton` NSView up front.
            if headerHovering {
                NewSessionMenu(project: project.key) { point, bounds in
                    guard let point else { rawHeaderHovering = false; return }
                    // Reconcile against the full project header rect (the button
                    // sits vertically centered at the header's trailing edge) so
                    // dismissing with Esc while hovering the project name keeps
                    // the `+` visible, while clicking away clears hover cleanly.
                    // The list has 6pt horizontal padding per side.
                    let headerWidth = max(200, model.paneLayout.sidebarWidth - 12)
                    let headerRect = CGRect(
                        x: bounds.maxX - headerWidth,
                        y: bounds.midY - headerHeight / 2,
                        width: headerWidth,
                        height: headerHeight
                    )
                    rawHeaderHovering = headerRect.contains(point)
                }
                .frame(height: headerHeight, alignment: .trailing)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.12), value: headerHovering)
        .background(Color.clear.id(SidebarView.projectScrollID(project.key)))
        // The header is the drag handle. Dropping on a header lands the
        // dragged project above it; when this project is collapsed, the lower
        // half of the header means below it instead (it has no body to drop on).
        .onDrag {
            model.beginProjectDrag(project.key)
            let provider = NSItemProvider()
            provider.registerDataRepresentation(
                forTypeIdentifier: Self.dragType.identifier, visibility: .ownProcess
            ) { completion in
                completion(Data(project.path.utf8), nil)
                return nil
            }
            return provider
        } preview: {
            // What follows the pointer. The default preview snapshots the whole
            // row — and with a flexible rule inside, sizes to nothing, so the
            // drag was invisible. A chip of its own, set like the header it
            // was lifted from, so the thing in hand looks like what you picked up.
            Text(project.name.uppercased())
                .font(.system(size: 11, weight: .medium))
                .tracking(1.4)
                .foregroundStyle(.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Palette.panelBackground, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline))
            .fixedSize()
        }
        .onDrop(of: [Self.dragType], delegate: dropDelegate(row: "header", edge: expanded ? .top : nil))
        .overlay(alignment: .top) {
            if dropIndicator == .top { dropLine }
        }
        .overlay(alignment: .bottom) {
            if dropIndicator == .bottom, !expanded { dropLine }
        }
    }

    /// The group heading, in the launcher's section language: an uppercase,
    /// letter-spaced label trailed by a hairline rule — one vocabulary across
    /// the rail and the home pane. A small chevron leads it and rotates with
    /// the disclosure. No folder glyph: every entry here is a folder. A
    /// project on a host says the host on the same line, after the name:
    /// one line for every heading, local or not.
    private var headerLabel: some View {
        let title = showsHost ? ProjectHeaderTitle(project.key)
            : ProjectHeaderTitle(name: project.key.name.uppercased(), host: nil)
        return ProjectHeadingLine(title: title, expanded: expanded, hovering: headerHovering)
        // A project on a host says where it is: `host:/absolute/path`. A
        // project on this Mac has no tooltip, as before remote.
        .helpIfAny(ProjectHeaderTitle.help(project.key))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(project.name)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(expanded ? "expanded" : "collapsed")
    }
}

/// A project heading's one line: the chevron, the name, on a host its `HostTag`,
/// then the rule to the edge. Room gives way in this order: the rule, down
/// to `ruleMinimum`; then the host, from the middle; the name last. Each
/// is its own child of one stack with its own priority: grouped, the name
/// and host split the line evenly with the rule at equal priority, and the
/// host showed only "…" with room to spare (computer-use pass on 99eb8e8).
/// A local heading keeps the rule at the name's priority with no minimum,
/// exactly as before remote.
struct ProjectHeadingLine: View {
    let title: ProjectHeaderTitle
    let expanded: Bool
    let hovering: Bool
    /// Tests only: the laid-out widths of the name and the host.
    var measured: ((_ name: CGFloat, _ host: CGFloat?) -> Void)?

    /// The least of the rule a host's heading keeps before its host gives way.
    /// With the rule's lead-in (none on a host's heading) it leaves the
    /// `+`'s glyph clear of the host on hover, and room for the whole
    /// tag of masterblaster-mentes at the default sidebar width.
    static let ruleMinimum: CGFloat = 11

    var body: some View {
        let remote = title.hostLabel != nil
        HStack(spacing: 6) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(expanded ? 90 : 0))
                .frame(width: 12)
            // Hand-rolled, not Label(_, systemImage:): a Label picks up the
            // sidebar label style, which dims with window key-state — making
            // project titles the ONLY thing in the app that reacts to focus
            // changes. Plain Text renders like the session rows and holds.
            Text(title.name)
                .font(.system(size: 11, weight: .medium))
                .tracking(1.4)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .background(measure(\.name))
            if let host = title.hostLabel {
                // A tag, not a title: lowercase as the host spells it,
                // unspaced, a step quieter than the name, and giving way
                // before the name, from the middle so "-mentes" survives.
                HostTag(host: host)
                    .background(measure(\.host))
                    .layoutPriority(-1)
            }
            Rectangle()
                .fill(Palette.hairline)
                .frame(height: 1)
                .frame(minWidth: remote ? Self.ruleMinimum : 0)
                // A host's heading spends no lead-in: the stack's own gap
                // after the host matches the one before it, and the 4 pt
                // went to the tag's computer (cold read, 2026-12-04).
                .padding(.leading, remote ? 0 : 4)
                // A host's heading never changes width on hover: making room
                // for the `+` squeezed the host and re-truncated it
                // mid-animation. The `+` sits over the rule's end, and the
                // rule's last 18 pt are masked out under it instead.
                .mask(alignment: .trailing) {
                    HStack(spacing: 0) {
                        Rectangle()
                        Color.clear.frame(width: hovering && remote ? 18 : 0)
                    }
                }
                // A local heading leaves the `+` room on hover, as before.
                .padding(.trailing, hovering && !remote ? 22 : 0)
                .layoutPriority(remote ? -2 : 0)
        }
        .frame(height: ProjectHeaderTitle.lineHeight)
        .onPreferenceChange(Widths.self) { widths in
            guard let measured, let name = widths.name else { return }
            measured(name, widths.host)
        }
    }

    /// A width reported only when a test asks for it.
    @ViewBuilder
    private func measure(_ part: WritableKeyPath<Widths, CGFloat?>) -> some View {
        if measured != nil {
            GeometryReader { geo in
                Color.clear.preference(key: Widths.self, value: {
                    var widths = Widths(); widths[keyPath: part] = geo.size.width; return widths
                }())
            }
        }
    }

    private struct Widths: PreferenceKey, Equatable {
        var name: CGFloat?
        var host: CGFloat?
        static let defaultValue = Widths()
        static func reduce(value: inout Widths, nextValue: () -> Widths) {
            let next = nextValue()
            value.name = next.name ?? value.name
            value.host = next.host ?? value.host
        }
    }
}

/// One row of a project, as a drop target for another project's header. Every
/// row writes the model's single drop slot, so the insertion line appears
/// exactly once, on the edge the drop would use.
private struct ProjectDropDelegate: DropDelegate {
    let model: AppModel
    let target: ProjectKey
    /// This row's identity, distinct from every other row of the same project.
    let row: String
    /// Which edge a pointer at this location (row coordinates) means.
    let edge: (CGPoint) -> Edge

    /// Called on every pointer move; the whole rail re-renders on a publish,
    /// so write only when the slot actually changes.
    /// False where the sidebar couldn't keep the project (the model says
    /// why): no line is drawn and a release there does nothing.
    private func show(_ info: DropInfo) -> Bool {
        // No drag in flight (the drop already landed) — a straggling update
        // must not resurrect the line the drop just cleared.
        guard let dragged = model.draggedProjectKey else { return false }
        let edge = edge(info.location)
        guard model.projectDropHolds(dragged, at: edge, of: target) else {
            if model.projectDropOwner == row {
                model.projectDropOwner = nil
                model.projectDropSlot = nil
            }
            return false
        }
        let slot = AppModel.ProjectDropSlot(key: target, edge: edge)
        model.projectDropOwner = row
        if model.projectDropSlot != slot { model.projectDropSlot = slot }
        return true
    }

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: [ProjectDisclosure.dragType])
            && model.draggedProjectKey != nil
            && model.draggedProjectKey != target
    }

    func dropEntered(info: DropInfo) { _ = show(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: show(info) ? .move : .forbidden)
    }

    func dropExited(info: DropInfo) {
        // Only clear our own line: entering the next row — including another
        // row of this same project — may already have claimed the slot, and
        // the exit for this one can arrive after that.
        guard model.projectDropOwner == row else { return }
        model.projectDropOwner = nil
        model.projectDropSlot = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        guard let path = model.draggedProjectKey else { return false }
        let holds = model.projectDropHolds(path, at: edge(info.location), of: target)
        model.endProjectDrag()
        // Updates queued before the mouse-up can land after this returns.
        DispatchQueue.main.async { model.endProjectDrag() }
        guard holds else { return false }
        switch edge(info.location) {
        case .top: model.moveProject(path, before: target)
        default: model.moveProject(path, after: target)
        }
        return true
    }
}

/// The right-aligned `+` on a project row → an agent picker for THAT project
/// (UX §New session, per-project entry; rows built by `NewSessionMenuBuilder`).
/// Quiet until hover; monochrome. Its own AppKit click target so it never
/// toggles the disclosure and its agent marks always render on macOS 26/27.
private struct NewSessionMenu: View {
    @EnvironmentObject var model: AppModel
    let project: ProjectKey
    var onMenuClosed: (_ localPointer: NSPoint?, _ buttonBounds: NSRect) -> Void = { _, _ in }
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    private static let plusImage: NSImage = {
        let image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New session")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold)) ?? NSImage()
        image.isTemplate = true
        return image
    }()

    var body: some View {
        NewSessionMenuButton(
            model: model,
            project: project,
            image: Self.plusImage,
            tint: hovering ? .labelColor : .secondaryLabelColor,
            circularHitTest: false,
            trailingAligned: false,
            accessibilityTitle: "New session in \(project.displayName)",
            suppressSidebarProjectScroll: true,
            onMenuClosed: { point, bounds in
                rawHovering = point.map { bounds.contains($0) } ?? false
                onMenuClosed(point, bounds)
            }
        )
        .frame(width: 18, height: 18)
        .onHover { rawHovering = $0 }
        .help("New session in \(project.displayName)")
    }
}

/// What a project's heading says, on one line for every project: the
/// folder's name, uppercase in the section language; and for a project on a
/// host, `@host` after it, as the host spells itself (never uppercased,
/// never folded into the name, where truncation would cut it off first).
/// The owner found an earlier second line for the host read like a session
/// row under the heading.
struct ProjectHeaderTitle: Equatable {
    let name: String
    /// The host as it spells itself, or nil for this Mac.
    let host: String?

    /// The heading's height, local or not.
    static let lineHeight: CGFloat = 28

    init(name: String, host: String?) { self.name = name; self.host = host }

    init(_ key: ProjectKey) {
        name = key.name.uppercased()
        host = key.host.isLocal ? nil : key.host.rawValue
    }

    /// The host, drawn as a `HostTag` after the name, or nil on this Mac.
    var hostLabel: String? { host }

    /// The tooltip: `host:/path` on a host, nothing here.
    static func help(_ key: ProjectKey) -> String { key.host.isLocal ? "" : "\(key.host.rawValue):\(key.path)" }
}

private extension View {
    /// A tooltip only when there is something to say: none at all (not an
    /// empty one) otherwise.
    @ViewBuilder
    func helpIfAny(_ text: String) -> some View {
        if text.isEmpty { self } else { help(text) }
    }
}


/// A host's heading when the sidebar is grouped by host: a title over its
/// projects, not another project label (round 3: the two read as peers).
/// The machine's glyph takes the chevron column, so the host's name starts
/// on the project names' column and nothing moves right; the fold chevron
/// sits at the trailing edge, so a host is name-then-control where a
/// project is control-then-label-then-rule. Every host after the first has
/// a full-width rule above it, and its first project hangs right under it.
private struct MachineHeading: View {
    @EnvironmentObject var model: AppModel
    let host: HostID
    let expanded: Bool
    var isFirst = false
    let toggle: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            if !isFirst {
                Rectangle()
                    .fill(Palette.hairline)
                    .frame(height: 1)
                    .padding(.top, 20)
                    .padding(.bottom, 4)
            }
            Button(action: toggle) {
                HStack(spacing: 6) {
                    Image(systemName: host.isLocal ? "laptopcomputer" : "server.rack")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Text(host.isLocal ? "This Mac" : host.rawValue)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .frame(width: 12)
                        .padding(.trailing, 10)
                }
                .padding(.leading, 4)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.top, isFirst ? 8 : 0)
        .contextMenu {
            if !host.isLocal {
                Button(RemoteCopy.sessionsOnMenuItem(host.rawValue)) { model.showRemoteSessions(host) }
            }
            Button("Manage Hosts…") { model.showHostsManager() }
        }
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
    }
}

/// The rail's View Options: how projects and the sessions in them are
/// sorted, whether only open sessions show, and grouping by host. The
/// filter glyph Mail and Notes use for the same job.
struct SidebarViewOptionsMenu: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        let filterEffective = model.sidebarOptions.openOnly
            && model.searchText.trimmingCharacters(in: .whitespaces).isEmpty
        return Menu {
            Picker("Sort Projects By", selection: binding(\.sort, model.setSidebarSort)) {
                ForEach(SidebarOptions.Sort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Picker("Sort Sessions By", selection: binding(\.sessionSort, model.setSidebarSessionSort)) {
                ForEach(SidebarOptions.SessionSort.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.inline)
            Divider()
            Toggle("Hide Closed Sessions", isOn: Binding(
                get: { model.sidebarOptions.openOnly }, set: { model.setSidebarOpenOnly($0) }))
            // Hosts are remote UI: with no host enabled there is one
            // machine and nothing to group (ADR-036).
            if !model.remoteHostIDs.isEmpty {
                Toggle("Group by Host", isOn: Binding(
                    get: { model.sidebarOptions.grouping == .machine },
                    set: { model.setSidebarGrouping($0 ? .machine : .project) }))
            }
        } label: {
            Image(systemName: filterEffective
                  ? "line.3.horizontal.decrease.circle.fill"
                  : "line.3.horizontal.decrease")
        }
        .menuIndicator(.hidden)
        .help(filterEffective
              ? "View options (showing open sessions only)"
              : "View options: sort, filter and group the sidebar")
    }

    private func binding<Value>(_ path: KeyPath<SidebarOptions, Value>,
                                _ set: @escaping (Value) -> Void) -> Binding<Value> {
        Binding(get: { model.sidebarOptions[keyPath: path] }, set: { set($0) })
    }
}

/// A closed session dropped on another closed session of the same project:
/// above it in the row's upper half, below it in the lower.

/// Where a dragged session row lands: its group's slot under the pointer,
/// clamped to the group (open rows stay with open ones, closed with closed).
enum SessionReorderMath {
    static func slot(from: Int, count: Int, translation: CGFloat, rowHeight: CGFloat) -> Int {
        guard count > 0, rowHeight > 0 else { return from }
        let moved = Int((translation / rowHeight).rounded())
        return min(max(from + moved, 0), count - 1)
    }

    /// The row's offset from its slot: the pointer's travel less the slots
    /// it has moved, kept inside the group's span.
    static func offset(from: Int, to: Int, count: Int, translation: CGFloat, rowHeight: CGFloat) -> CGFloat {
        let lowest = -CGFloat(from) * rowHeight, highest = CGFloat(count - 1 - from) * rowHeight
        let travel = min(max(translation, lowest), highest)
        return travel - CGFloat(to - from) * rowHeight
    }
}


/// The toggle, by itself: its tooltip is all in the rail that changes with it.
private struct SidebarToggle: View {
    let model: AppModel
    @ObservedObject var column: SidebarColumn

    var body: some View {
        Button {
            withAnimation { model.toggleSidebar() }
        } label: {
            Image(systemName: "sidebar.leading")
        }
        .help(column.visibility.isSidebarHidden ? "Show Sidebar" : "Hide Sidebar")
    }
}
