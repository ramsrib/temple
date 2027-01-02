import SwiftUI
import Combine
import AppKit
import TempleCore
import TempleTerminalAPI

/// Root coordinator: owns the index, settings, theme, open tabs, lifecycle,
/// notifications, and the seams to Tracks C/T. Everything the views observe
/// hangs off here.
@MainActor
public final class AppModel: ObservableObject {
    /// Default project limit exposed for future Settings integration; no
    /// Settings UI row is wired yet.
    public static let projectCap = 8

    // Data
    /// Member presentation, independent of transcript availability, in the
    /// order and grouping of the last build, with each row's current value.
    /// After the rank freeze, activity moves no row and the rail shows none:
    /// a recency-only change updates `presentedByID` alone — no build, no
    /// publish — and consumers that show recency (the palette, the picker,
    /// the launcher, the archive) read it here when they next draw.
    public var sessions: [Session] { builtSessions.map { presentedByID[$0.id] ?? $0 } }
    public var rowProjects: [SessionRowProject] {
        builtRowProjects.map { project in
            SessionRowProject(key: project.key, sessions: project.sessions.map { presentedByID[$0.id] ?? $0 })
        }
    }
    /// The last build's result. Published by hand, and only when a build
    /// changes it.
    private var builtSessions: [Session] = []
    private var builtRowProjects: [SessionRowProject] = []
    private var applyingEngineSnapshot = false
    private var rowPresentationDirty = false
    /// Diagnostic work count, including builds whose values compare equal.
    private(set) var sessionPresentationBuildCount = 0
    private var rowPresentationScheduled = false
    /// Keyed by session: the same id on two hosts is two rows (ADR-041).
    private(set) var presentedByID: [SessionKey: Session] = [:]
    private(set) var rowPresentationSortCount = 0
    private(set) var rowProjectBuildCount = 0

    private func scheduleRowPresentation() {
        guard !rowPresentationScheduled else { return }
        rowPresentationScheduled = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rowPresentationScheduled = false
                if self.rowPresentationDirty { self.rebuildSessions() }
            }
        }
    }

    private var latestEngineSnapshot: SessionsSnapshot?

    func receiveEngineSnapshot(_ snapshot: SessionsSnapshot) {
        if let latestEngineSnapshot, snapshot.generation < latestEngineSnapshot.generation { return }
        let resolutionsChanged = latestEngineSnapshot?.resolutions != snapshot.resolutions
        let previousMemberships = latestEngineSnapshot?.memberships
        latestEngineSnapshot = snapshot
        applyingEngineSnapshot = true
        overlay.applyFacts(snapshot.facts)
        applyingEngineSnapshot = false
        if rowPresentationDirty || resolutionsChanged { rebuildSessions() }
        // A verdict, or the membership a verdict is about, changed.
        if resolutionsChanged || previousMemberships != snapshot.memberships { armArchiveSweep() }
        // An archived row is not resolved (the engine does not watch it),
        // so it is not waited for.
        if !sidebarRanksFrozen && builtSessions.allSatisfy({ row in
            if row.state.archived { return true }
            switch snapshot.resolutions[row.id] {
            case .loaded, .confirmedAbsent, .unreadable, .mismatch: return true
            default: return false
            }
        }) { freezeSidebarRanks() }
        openSessions.refreshExitedResumeDiagnoses()
    }

    /// Facts, membership and resolution changes (and, before the freeze,
    /// activity) use a full recomputation. There is no incremental sorted
    /// sequence or project membership cache to maintain.
    private func rebuildSessions() {
        rowPresentationDirty = false
        sessionPresentationBuildCount += 1
        let rows = overlay.rows.values.map { Session(state: $0, resolution: latestEngineSnapshot?.resolutions[$0.key]) }
        rowPresentationSortCount += 1
        let next = rows.sorted(by: Self.moreRecentRow)
        let grouped = Dictionary(grouping: next.filter { $0.project != nil }) { $0.project! }
        rowProjectBuildCount += grouped.count
        rowPresentationSortCount += 1
        let projects = grouped.map { SessionRowProject(key: $0.key, sessions: $0.value) }
            .sorted(by: SessionRowProject.moreRecent)
        // Compared with what was last presented, current values included
        // (so before `presentedByID` moves on): a build that reproduces it
        // publishes nothing.
        let sessionsChanged = next != sessions
        let projectsChanged = projects != rowProjects
        if sessionsChanged || projectsChanged { objectWillChange.send() }
        presentedByID = Dictionary(uniqueKeysWithValues: next.map { ($0.id, $0) })
        builtSessions = next
        builtRowProjects = projects
        // A hint stands in only until the row's title fact is filled.
        // (A title that names nothing is not one: `Session.ownTitle`.)
        let titled = titleHints.keys.filter { id in overlay.rows[id].map { Session(state: $0).ownTitle != nil } ?? false }
        for id in titled { titleHints[id] = nil }
        extendRowRanks()
        // A fill can bring activity with it (a title and a date at once):
        // the sidebar takes its order again a beat later, as for activity.
        noteRecencyForSidebar()
        openSessions.rowsChanged()
        if sessionsChanged { history.rowsChanged() }
    }

    /// After the freeze, activity is not a rebuild: the row's current value
    /// is kept for whoever reads it, and the sidebar takes its order again a
    /// beat later, unless the pointer is over it (`requestSidebarRefresh`).
    /// A row not yet presented waits for the build its own change already
    /// asked for.
    private func applyRecency(_ id: SessionKey) {
        guard presentedByID[id] != nil, let state = overlay.rows[id] else { return }
        presentedByID[id] = Session(state: state, resolution: latestEngineSnapshot?.resolutions[id])
        noteRecencyForSidebar()
    }

    private static func moreRecentRow(_ lhs: Session, _ rhs: Session) -> Bool {
        lhs.sortDate == rhs.sortDate ? lhs.id < rhs.id : lhs.sortDate > rhs.sortDate
    }

    private(set) var sidebarRanksFrozen = false
    private var sidebarRankingStarted = false
    /// A one-shot scheduler seam: tests deliver the deadline without waiting.
    var scheduleSidebarFreeze: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, action in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { action() } }
    }

    func beginSidebarRanking() {
        guard !sidebarRankingStarted else { return }
        sidebarRankingStarted = true
        scheduleSidebarFreeze(3) { [weak self] in self?.freezeSidebarRanks() }
    }

    private func freezeSidebarRanks() {
        guard !sidebarRanksFrozen else { return }
        if rowPresentationDirty { rebuildSessions() }
        sidebarRanksFrozen = true
        extendRowRanks()
        holdOpenGroup()
        startSidebarClock()
        objectWillChange.send()
    }

    // MARK: Sidebar order: live, but held under the pointer

    /// The rail's View Options. Each setter writes only its own key.
    @Published public private(set) var sidebarOptions: SidebarOptions
    /// What the sidebar has folded away. Kept here, not in the views, so
    /// the arrow keys walk the rows on screen (Mentes 9cd57d57): from view
    /// state, the model walked every project's sessions, and ↓ past the
    /// last visible row highlighted one inside a fold. Not persisted.
    @Published public var sidebarFolds = SidebarFolds()
    public func setSidebarSort(_ sort: SidebarOptions.Sort) {
        guard sidebarOptions.sort != sort else { return }
        sidebarOptions.sort = sort
        uiState.write(sort.rawValue, UIStateStore.SidebarKey.sort)
    }
    public func setSidebarGrouping(_ grouping: SidebarOptions.Grouping) {
        guard sidebarOptions.grouping != grouping else { return }
        sidebarOptions.grouping = grouping
        uiState.write(grouping.rawValue, UIStateStore.SidebarKey.grouping)
    }
    public func setSidebarSessionSort(_ sort: SidebarOptions.SessionSort) {
        guard sidebarOptions.sessionSort != sort else { return }
        sidebarOptions.sessionSort = sort
        uiState.write(sort.rawValue, UIStateStore.SidebarKey.sessionSort)
    }
    public func setSidebarOpenOnly(_ openOnly: Bool) {
        guard sidebarOptions.openOnly != openOnly else { return }
        sidebarOptions.openOnly = openOnly
        // Off is the shipped default: the key goes rather than holding "0".
        uiState.write(openOnly ? "1" : nil, UIStateStore.SidebarKey.openOnly)
    }

    // MARK: Custom session order

    /// Each project's dragged order of its closed sessions, by session id
    /// (a project is on one host, so the id alone is unique in it). Kept in
    /// `UIStateStore` as one JSON value; a project with no entry was never
    /// arranged.
    @Published public private(set) var sessionOrder: [ProjectKey: [String]] = [:]

    private static func sessionOrderKey(_ key: ProjectKey) -> String { "\(key.host.rawValue)\u{1F}\(key.path)" }

    private func loadSessionOrder() {
        guard let text = uiState.string(UIStateStore.SidebarKey.sessionOrder),
              let stored = try? JSONDecoder().decode([String: [String]].self, from: Data(text.utf8)) else { return }
        var order: [ProjectKey: [String]] = [:]
        for (key, ids) in stored {
            let parts = key.split(separator: "\u{1F}", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            order[ProjectKey(host: HostID(rawValue: String(parts[0])), path: String(parts[1]))] = ids
        }
        sessionOrder = order
    }

    private func saveSessionOrder() {
        let stored = Dictionary(uniqueKeysWithValues: sessionOrder.map { (Self.sessionOrderKey($0.key), $0.value) })
        guard let data = try? JSONEncoder().encode(stored) else { return }
        uiState.write(String(decoding: data, as: UTF8.self), UIStateStore.SidebarKey.sessionOrder)
    }

    /// A session dragged onto another of its group in the same project (open
    /// among open, closed among closed): it lands above (`before`) or below
    /// it. What was on screen becomes the order, the move applied, and the
    /// session sort becomes Custom. Tabs keep their own order (owner: the
    /// sidebar's order and the tab strip's are different things).
    public func moveSession(_ id: SessionKey, before target: SessionKey) { placeSession(id, target) { $0 } }
    public func moveSession(_ id: SessionKey, after target: SessionKey) { placeSession(id, target) { $0 + 1 } }
    private func placeSession(_ id: SessionKey, _ target: SessionKey, slot: (Int) -> Int) {
        guard id != target, let project = presentedByID[id]?.project, presentedByID[target]?.project == project,
              let shown = sidebarProjects(matching: "", includeClosed: true).first(where: { $0.key == project }) else { return }
        let group = sidebarOpenGroup()
        let open = group.isOpen(id)
        guard group.isOpen(target) == open else { return }
        let shownGroup = shown.sessions.filter { group.isOpen($0.id) == open }.map(\.sessionID)
        var ids = shownGroup
        guard let from = ids.firstIndex(of: id.id) else { return }
        ids.remove(at: from)
        guard let to = ids.firstIndex(of: target.id).map(slot) else { return }
        ids.insert(id.id, at: min(to, ids.count))
        // Already there: nothing is written and the sort stays.
        guard ids != shownGroup else { return }
        if sidebarOptions.sessionSort != .custom {
            // Becoming Custom: what is on screen becomes the order for
            // every project and both groups, so the one row dragged is the
            // only thing that moves (a group never seeded fell back to its
            // old custom order, or to activity).
            for other in sidebarProjects(matching: "", includeClosed: true) {
                let openIDs = other.sessions.filter { group.isOpen($0.id) }.map(\.sessionID)
                let closedIDs = other.sessions.filter { !group.isOpen($0.id) }.map(\.sessionID)
                sessionOrder[other.key] = Self.merge(visibleOrder: openIDs + closedIDs, into: sessionOrder[other.key] ?? [])
            }
        }
        // Sessions the list doesn't show now (archived) keep their slots.
        sessionOrder[project] = Self.merge(visibleOrder: ids, into: sessionOrder[project] ?? [])
        saveSessionOrder()
        setSidebarSessionSort(.custom)
    }

    /// A session row is in hand in the sidebar (`ProjectDisclosure`'s
    /// reorder gesture): background order changes wait, as for a project
    /// drag, and land when it ends.
    var sessionReorderActive = false {
        didSet {
            guard oldValue, !sessionReorderActive, sidebarRefreshPending, !sidebarPointerInside else { return }
            requestSidebarRefresh()
        }
    }

    /// A person's rename: their own act, so a Name sort takes the new name
    /// at once, hold or not (a title the transcript fills waits for it).
    public func renameSession(_ id: SessionKey, to name: String) {
        overlay.rename(id, to: name)
        if let row = overlay.rows[id] {
            let session = presentedByID[id] ?? Session(state: row)
            let renamed = Session(state: row, resolution: session.resolution)
            heldSortKeys[id] = HeldSortKey(name: displayTitle(renamed), started: Self.startDate(renamed))
            objectWillChange.send()
        }
    }

    /// When a session began, as well as Temple knows: the transcript's own
    /// first entry, else when Temple first saw it, else its activity.
    static func startDate(_ session: Session) -> Date {
        session.state.startedAt ?? session.state.joinedAt ?? session.sortDate
    }

    /// A project's closed sessions in the session sort. Recent Activity is
    /// the held order the rows arrived in; the others are stable on their
    /// own, so nothing in them moves under the pointer but an edit.
    private func sortedRest(_ rest: [Session], in project: ProjectKey) -> [Session] {
        switch sidebarOptions.sessionSort {
        case .recentActivity:
            return rest
        case .name:
            let name = { (s: Session) in self.heldSortKeys[s.id]?.name ?? self.displayTitle(s) }
            return rest.sorted { lhs, rhs in
                let order = name(lhs).localizedStandardCompare(name(rhs))
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
        case .dateStarted:
            let started = { (s: Session) in self.heldSortKeys[s.id]?.started ?? Self.startDate(s) }
            return rest.sorted { lhs, rhs in
                let (l, r) = (started(lhs), started(rhs))
                return l == r ? lhs.id < rhs.id : l > r
            }
        case .custom:
            let stored = sessionOrder[project] ?? []
            let rank = Dictionary(stored.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            // Never placed: above the placed ones, newest first (`rest` is
            // in activity order), as with projects.
            return rest.filter { rank[$0.sessionID] == nil }
                + rest.filter { rank[$0.sessionID] != nil }.sorted { rank[$0.sessionID]! < rank[$1.sessionID]! }
        }
    }

    /// The pointer is over the rail's list. While it is, nothing moves: a
    /// row that was going to move (a tab opened or closed, an agent wrote)
    /// waits, and every waiting move lands when the pointer leaves. Mail
    /// holds new messages the same way. Until 0.8.5 the order was frozen at
    /// launch for the whole run, which kept open sessions scattered among
    /// closed ones.
    public var sidebarPointerInside = false {
        didSet {
            guard oldValue != sidebarPointerInside, !sidebarPointerInside, sidebarRefreshPending else { return }
            // Through the request, so a project drag still holds it.
            requestSidebarRefresh()
        }
    }
    private var sidebarRefreshPending = false
    /// Which sessions sat in their project's open group when the order was
    /// last taken, and which sessions it knew of: one that opens or closes
    /// while the order is held keeps its place; one that appears while it is
    /// held (a new session) goes where it belongs.
    private var heldOpen = Set<SessionKey>()
    private var heldKnown = Set<SessionKey>()
    /// Each open session's place among the tabs when the order was taken:
    /// held too, or closing a tab under the pointer would reorder the rest.
    private var heldTabRank: [SessionKey: Int] = [:]
    /// Which sessions counted as recent when the order was taken: a row
    /// that only crossed into the window changes what a project lists
    /// though no order moved.
    private var heldRecent = Set<SessionKey>()
    /// The ages rows showed when the order was taken: activity
    /// that moves no row still changes what one says ("2h" to "now").
    private var heldAges: [SessionKey: String] = [:]
    /// Each row's name and start as the order was taken: the Name and Date
    /// Started sorts read these, so a title or a start filled in the
    /// background moves nothing under the pointer; the next refresh (the
    /// fill asks for one) takes the new values.
    private var heldSortKeys: [SessionKey: HeldSortKey] = [:]
    private struct HeldSortKey: Equatable { let name: String; let started: Date }

    /// Something that moves rows happened. Before the startup freeze the
    /// order is live already.
    func requestSidebarRefresh() {
        guard sidebarRanksFrozen else { return }
        guard !sidebarPointerInside, draggedProjectKey == nil, !sessionReorderActive else {
            sidebarRefreshPending = true
            return
        }
        refreshSidebarOrder()
    }

    /// Takes the order again from current activity and open tabs.
    private func refreshSidebarOrder() {
        sidebarRefreshPending = false
        guard sidebarRanksFrozen else { return }
        let before = (frozenProjectOrder, frozenSessionOrder, heldOpen, heldTabRank, heldRecent, heldAges, heldSortKeys)
        // Whole sorts, not `place` one by one (quadratic in a project's
        // sessions): every row is re-ranked from scratch.
        let projects = rowProjects
        frozenProjectOrder = projects.sorted(by: SessionRowProject.moreRecent).map(\.key)
        knownProjectKeys = Set(frozenProjectOrder)
        frozenSessionOrder = [:]
        knownSessionIDs = [:]
        for project in projects {
            let ids = project.sessions.sorted(by: Self.moreRecentRow).map(\.id)
            frozenSessionOrder[project.key] = ids
            knownSessionIDs[project.key] = Set(ids)
        }
        holdOpenGroup()
        if before.0 != frozenProjectOrder || before.1 != frozenSessionOrder || before.2 != heldOpen
            || before.3 != heldTabRank || before.4 != heldRecent || before.5 != heldAges
            || before.6 != heldSortKeys {
            objectWillChange.send()
        }
    }

    private func holdOpenGroup() {
        let open = openSessions.openSessionKeysInTabOrder
        heldOpen = Set(open)
        heldTabRank = Dictionary(open.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        heldKnown = Set(presentedByID.keys)
        let cutoff = now().addingTimeInterval(-SidebarOptions.recentWindow)
        let recent = presentedByID.values.filter { $0.sortDate >= cutoff }
        heldRecent = Set(recent.map(\.id))
        let clock = now()
        // Every row's, not only the recent ones': pinned rows, search
        // results and rows revealed by Show older show an age too.
        heldAges = presentedByID.mapValues { RelativeTime.compact(from: $0.sortDate, now: clock) }
        heldSortKeys = presentedByID.mapValues { HeldSortKey(name: displayTitle($0), started: Self.startDate($0)) }
    }

    /// Time alone moves the rail: ages tick ("5m" to "6m") and rows leave
    /// the recent window. A slow clock asks for the order again, through
    /// the same hold; it publishes only when something shown changed.
    private var sidebarClock: Timer?
    private func startSidebarClock() {
        guard sidebarClock == nil else { return }
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.requestSidebarRefresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        sidebarClock = timer
    }

    /// Whether a session sits in its project's open group: open now, or,
    /// while the order is held, open when it was taken.
    public func inSidebarOpenGroup(_ id: SessionKey) -> Bool {
        if sidebarRanksFrozen, heldKnown.contains(id) { return heldOpen.contains(id) }
        return openSessions.openTab(for: id) != nil
    }

    /// Whether a closed session counts as recent: within the window now, or,
    /// while the order is held, when it was taken (so nothing appears or
    /// leaves under the pointer).
    public func inSidebarRecent(_ session: Session) -> Bool {
        if sidebarRanksFrozen, heldKnown.contains(session.id) { return heldRecent.contains(session.id) }
        return session.sortDate >= now().addingTimeInterval(-SidebarOptions.recentWindow)
    }

    /// The same question for a whole projection, with this moment's open
    /// tabs and their order looked up once.
    private func sidebarOpenGroup() -> (isOpen: (SessionKey) -> Bool, rank: (SessionKey) -> Int) {
        let live = openSessions.openSessionKeysInTabOrder
        let liveRank = Dictionary(live.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        guard sidebarRanksFrozen else {
            return ({ liveRank[$0] != nil }, { liveRank[$0] ?? .max })
        }
        let (heldOpen, heldKnown, heldTabRank) = (self.heldOpen, self.heldKnown, self.heldTabRank)
        return ({ heldKnown.contains($0) ? heldOpen.contains($0) : liveRank[$0] != nil },
                { heldKnown.contains($0) ? heldTabRank[$0] ?? .max : (liveRank[$0] ?? .max) })
    }

    /// Activity is frequent (every transcript write): moves it causes are
    /// gathered and taken once a beat later.
    private var recencyRefreshScheduled = false
    var scheduleSidebarRecencyRefresh: (@escaping @MainActor () -> Void) -> Void = { action in
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { action() } }
    }
    private func noteRecencyForSidebar() {
        guard sidebarRanksFrozen, !recencyRefreshScheduled else { return }
        recencyRefreshScheduled = true
        scheduleSidebarRecencyRefresh { [weak self] in
            guard let self else { return }
            self.recencyRefreshScheduled = false
            self.requestSidebarRefresh()
        }
    }

    /// Row recency stays live until initial resolution completes or the
    /// startup deadline fires. A project or session first seen after that
    /// takes its place by recency among the frozen ones: a new session lands
    /// on top, but an old row that only now learned its folder does not.
    private var frozenProjectOrder: [ProjectKey] = []
    private var frozenSessionOrder: [ProjectKey: [SessionKey]] = [:]
    private var knownProjectKeys = Set<ProjectKey>()
    private var knownSessionIDs: [ProjectKey: Set<SessionKey>] = [:]

    private func extendRowRanks() {
        guard sidebarRanksFrozen else { return }
        let activity = Dictionary(rowProjects.map { ($0.key, $0.lastActivity) }, uniquingKeysWith: { first, _ in first })
        let keys = rowProjects.map(\.key).filter { !knownProjectKeys.contains($0) }
        Self.place(keys, into: &frozenProjectOrder) { activity[$0] ?? .distantPast }
        knownProjectKeys.formUnion(keys)
        for project in rowProjects {
            let known = knownSessionIDs[project.key] ?? []
            let ids = project.sessions.map(\.id).filter { !known.contains($0) }
            Self.place(ids, into: &frozenSessionOrder[project.key, default: []]) {
                presentedByID[$0]?.sortDate ?? .distantPast
            }
            knownSessionIDs[project.key, default: []].formUnion(ids)
        }
    }

    /// Each newcomer goes before the first frozen entry less recent than it.
    private static func place<Key>(_ newcomers: [Key], into order: inout [Key], date: (Key) -> Date) {
        for key in newcomers.sorted(by: { date($0) > date($1) }) {
            let when = date(key)
            order.insert(key, at: order.firstIndex { date($0) < when } ?? order.endIndex)
        }
    }

    public var visibleRows: [Session] {
        sessions.filter { !$0.state.archived && !($0.project.map { overlay.isProjectArchived($0) } ?? false) }
    }
    public var visibleRowProjects: [SessionRowProject] {
        rowProjects.compactMap { project in
            guard !overlay.isProjectArchived(project.key) else { return nil }
            let rows = project.sessions.filter { !$0.state.archived }
            return rows.isEmpty ? nil : SessionRowProject(key: project.key, sessions: rows)
        }.sorted(by: SessionRowProject.moreRecent)
    }

    private func orderedRowProjects(_ projects: [SessionRowProject]) -> [SessionRowProject] {
        let byKey = Dictionary(uniqueKeysWithValues: projects.map { ($0.key, $0) })
        let placed = Set(overlay.projectKeyOrder)
        let order = sidebarRanksFrozen ? frozenProjectOrder : projects.map(\.key)
        return order.filter { !placed.contains($0) }.compactMap { byKey[$0] }
            + overlay.projectKeyOrder.compactMap { byKey[$0] }
    }

    @Published public var isLoading = true

    // MARK: Archive sweep (ADR-030)

    /// The sweep's clock (tests move it).
    var now: () -> Date = Date.init
    /// A cancellable one-shot scheduler for the sweep. Off (never fires)
    /// until the app turns it on (`enableArchiveSweep`): a model built by a
    /// test or a tool archives nothing behind its back. Tests that sweep
    /// install their own.
    var archiveSweepScheduler: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { _, _ in {} }
    /// The owning host's answer about a folder: nothing is known until the
    /// app turns the sweep on.
    var folderEvidence: (ProjectKey) async -> DirectoryEvidence = { _ in .unknown }
    /// The owning host's proof that sessions have no transcript of an agent,
    /// taken now (`HostSessionSource.proveAbsent`): nothing is proven until
    /// the app turns the sweep on.
    var proveAbsence: @Sendable (HostID, Agent, Set<String>) async -> AbsenceProof = { _, _, _ in .unproven }
    /// A cancellable one-shot timer for the sweep's slow schedule (hourly)
    /// and its retries after a proof that was not quiescent. Off until the
    /// app turns the sweep on.
    var sweepTimer: (TimeInterval, @escaping @MainActor () -> Void) -> () -> Void = { _, _ in {} }
    /// The slow sweep: verdicts can stand still while the disk changes.
    static let periodicSweepInterval: TimeInterval = 3600
    /// After a proof that was not quiescent (sessions being written while
    /// the sweep listed), the next tries: a few, spaced, then the hourly
    /// sweep. Never a tight loop.
    static let proofRetryDelays: [TimeInterval] = [15, 60, 300]
    private var pendingPeriodicSweep: (() -> Void)?
    private var pendingProofRetry: (() -> Void)?
    private var proofRetries = 0

    /// The app's own sweep: a real timer and each host's folder evidence.
    /// Called by the one view both entry points show (`StartupRootView`),
    /// before `start()`.
    public func enableArchiveSweep() {
        archiveSweepScheduler = SessionOverlayStore.schedule
        sweepTimer = SessionOverlayStore.schedule
        let hosts = hostBox
        folderEvidence = { key in await hosts.value.entry(for: key.host)?.source.directoryEvidence(key.path) ?? .unknown }
        proveAbsence = { host, agent, ids in await hosts.value.entry(for: host)?.source.proveAbsent(ids: ids, agent: agent) ?? .unproven }
        armPeriodicSweep()
    }

    /// Every hour, a sweep whether or not a verdict moved.
    func armPeriodicSweep() {
        pendingPeriodicSweep?()
        pendingPeriodicSweep = sweepTimer(Self.periodicSweepInterval) { [weak self] in
            guard let self else { return }
            self.pendingPeriodicSweep = nil
            self.armArchiveSweep()
            self.armPeriodicSweep()
        }
    }

    /// A proof that could not be taken quietly is tried again later, a
    /// bounded number of times; a sweep whose proofs were all quiet resets it.
    private func retryProofsIfNeeded(_ proofs: [AutoArchivePolicy.ProofKey: AbsenceProof]) {
        guard proofs.values.contains(where: { $0.exhaustive && !$0.quiescent }) else { proofRetries = 0; return }
        guard pendingProofRetry == nil, proofRetries < Self.proofRetryDelays.count else { return }
        let delay = Self.proofRetryDelays[proofRetries]
        proofRetries += 1
        pendingProofRetry = sweepTimer(delay) { [weak self] in
            self?.pendingProofRetry = nil
            self?.armArchiveSweep()
        }
    }
    private var pendingArchiveSweep: (() -> Void)?
    /// The sweep in flight, if any: it awaits folder evidence before it plans.
    private(set) var archiveSweep: Task<Void, Never>?
    /// How long verdicts and row changes coalesce before one sweep: the
    /// upgrade burst settles inside one drain, so it is one notice.
    static let archiveSweepDelay: TimeInterval = 1

    /// What one or more sweeps archived, and why, until Undo, × or the end
    /// of the run.
    public struct AutoArchiveNotice: Equatable {
        public let entries: [AutoArchiveEntry]
        public var memberships: [MembershipRef] { entries.map(\.ref) }
        public var count: Int { entries.count }

        /// "3 sessions archived: no transcript on disk", "…: folder gone",
        /// "…: transcript or folder gone".
        public var message: String {
            let reasons = Set(entries.map(\.reason))
            let why = reasons == [.transcriptMissing] ? "no transcript on disk"
                : reasons == [.folderMissing] ? "folder gone" : "transcript or folder gone"
            return "\(count == 1 ? "1 session" : "\(count.formatted()) sessions") archived: \(why)"
        }

        public var help: String {
            let reasons = Set(entries.map(\.reason))
            let without = reasons == [.transcriptMissing] ? "a transcript on disk"
                : reasons == [.folderMissing] ? "its folder" : "a transcript on disk or its folder"
            return "Without \(without) a session can't resume. View lists them in History; Restore brings one back, Undo brings them all back."
        }
    }
    @Published public private(set) var autoArchiveNotice: AutoArchiveNotice?

    /// A verdict or a row changed, the app came forward, or it started:
    /// plan once the burst settles. Already armed, it waits for the timer it
    /// has; quitting, it arms nothing (the next launch sweeps again).
    func armArchiveSweep() {
        guard pendingArchiveSweep == nil, !openSessions.isQuitting else { return }
        pendingArchiveSweep = archiveSweepScheduler(Self.archiveSweepDelay) { [weak self] in
            guard let self else { return }
            self.pendingArchiveSweep = nil
            let previous = self.archiveSweep
            self.archiveSweep = Task { @MainActor [weak self] in
                await previous?.value
                await self?.runArchiveSweep()
            }
        }
    }

    /// Gather the folder evidence the plan needs (only for rows that pass
    /// every other guard and whose transcript does not already decide it,
    /// so a handful of stats), then plan over in-memory state as it stands
    /// and write. Not the user's action, so nothing is registered on the
    /// window's undo stack: Undo lives on the notice. The writes' own row
    /// changes arm one more sweep, which finds nothing left to do.
    private func runArchiveSweep() async {
        guard !openSessions.isQuitting else { return }
        let folders = AutoArchivePolicy.foldersToCheck(
            rows: overlay.rows.values, snapshot: latestEngineSnapshot,
            openSessions: Set(openSessions.openSessionKeysInTabOrder), now: now())
        var evidence: [ProjectKey: DirectoryEvidence] = [:]
        for folder in folders { evidence[folder] = await folderEvidence(folder) }
        guard !openSessions.isQuitting else { return }
        // The transcript proofs last, right before the writes: one per host
        // and agent, for the rows the engine hints are gone (ADR-030). Every
        // host's proofs run at once, and each host's archives are written as
        // soon as its own proofs are in, so a slow host does not widen the
        // window after another host's proof.
        let requests = AutoArchivePolicy.proofRequests(
            rows: overlay.rows.values, snapshot: latestEngineSnapshot,
            openSessions: Set(openSessions.openSessionKeysInTabOrder), now: now())
        let hosts = Set(AutoArchivePolicy.candidates(rows: overlay.rows.values,
                                                     openSessions: Set(openSessions.openSessionKeysInTabOrder),
                                                     now: now()).map(\.ref.host))
        let prove = proveAbsence
        var allProofs: [AutoArchivePolicy.ProofKey: AbsenceProof] = [:]
        await withTaskGroup(of: (HostID, [AutoArchivePolicy.ProofKey: AbsenceProof]).self) { group in
            for host in hosts {
                let asks = requests.filter { $0.key.host == host }.mapValues { Set($0.keys) }
                group.addTask {
                    await withTaskGroup(of: (AutoArchivePolicy.ProofKey, AbsenceProof).self) { agents in
                        for (key, ids) in asks { agents.addTask { (key, await prove(key.host, key.agent, ids)) } }
                        var proofs: [AutoArchivePolicy.ProofKey: AbsenceProof] = [:]
                        for await (key, proof) in agents { proofs[key] = proof }
                        return (host, proofs)
                    }
                }
            }
            for await (host, proofs) in group {
                allProofs.merge(proofs) { $1 }
                writeArchives(host: host, proofs: proofs, requested: requests, folders: evidence)
            }
        }
        retryProofsIfNeeded(allProofs)
    }

    /// One host's archives, planned on the state as it is now — a tab
    /// opened, a pin, a restore or a leave during the checks is seen here
    /// (and the write's own guards catch what another connection did) —
    /// and written in one transaction.
    private func writeArchives(host: HostID, proofs: [AutoArchivePolicy.ProofKey: AbsenceProof],
                               requested: [AutoArchivePolicy.ProofKey: [String: MembershipRef]],
                               folders: [ProjectKey: DirectoryEvidence]) {
        guard !openSessions.isQuitting else { return }
        let at = now()
        let entries = AutoArchivePolicy.plan(
            rows: overlay.rows.values, snapshot: latestEngineSnapshot, proofs: proofs, requested: requested,
            folders: folders, openSessions: Set(openSessions.openSessionKeysInTabOrder), now: at, host: host)
        guard !entries.isEmpty else { return }
        let idleBefore = at.addingTimeInterval(-AutoArchivePolicy.idleAfter)
        // A row that was never a session (Temple created it, nothing was ever
        // sent, no transcript was ever seen) is dropped, as its tab's close
        // would have dropped it, not archived: there is nothing to restore
        // and nothing to tell (ADR-038).
        let (dropped, archivable) = AutoArchivePolicy.partition(entries, rows: overlay.rows)
        let discarded = overlay.discardNeverStarted(dropped.map(\.ref), idleBefore: idleBefore)
        if !discarded.isEmpty {
            TempleUILog.db.notice("dropped \(discarded.count, privacy: .public) sessions that never started")
            discarded.forEach { openSessions.forgetClosedTabs(session: $0) }
        }
        let archived = Set(overlay.autoArchive(archivable, idleBefore: idleBefore))
        guard !archived.isEmpty else { return }
        let done = archivable.filter { archived.contains($0.ref.key) }
        let folderCount = done.filter { $0.reason == .folderMissing }.count
        TempleUILog.db.notice("auto-archived \(done.count, privacy: .public) sessions: \(done.count - folderCount, privacy: .public) without a transcript, \(folderCount, privacy: .public) without a folder")
        // A straggling batch joins the line already showing: one notice, one Undo.
        let shown = autoArchiveNotice?.entries ?? []
        let known = Set(shown.map(\.ref))
        autoArchiveNotice = AutoArchiveNotice(entries: shown + done.filter { !known.contains($0.ref) })
    }

    /// The notice's Undo: exactly the memberships it archived, where they
    /// still carry Temple's archive, come back kept.
    public func undoAutoArchive() {
        guard let notice = autoArchiveNotice else { return }
        autoArchiveNotice = nil
        let restored = overlay.restoreTempleArchives(notice.memberships)
        TempleUILog.db.notice("restored \(restored.count, privacy: .public) auto-archived sessions (undo)")
    }

    public func dismissAutoArchiveNotice() {
        autoArchiveNotice = nil
    }

    /// A session on a host was left running (at a close, or found at
    /// launch): one line at the foot of the rail, with Show.
    @Published public var remoteNotice: RemoteNotice?
    /// Notices that arrived while one was showing (two hosts answering at
    /// launch, a close's notice during the launch line): each shows in
    /// turn, when the one before is dismissed or acted on.
    var queuedRemoteNotices: [RemoteNotice] = []
    /// Runs whose stop was confirmed this run, per host: a count line never
    /// says one of them is still running.
    var stoppedRemoteHandles: [HostID: Set<String>] = [:]
    /// Hosts removed from Temple this run (by name): a tab still open for
    /// one says so at once. Adding the host again takes it out.
    @Published public internal(set) var removedRemoteHosts: Set<HostID> = []
    /// The host names Temple had when the list last changed.
    var knownRemoteHostNames: Set<String> = []
    /// "Running sessions on <host>", when shown.
    @Published public var remoteSessionsSheet: RemoteSessionsRequest?
    /// The Hosts manager's Running sessions group, filled in place (round
    /// 3): live like the sheet while the manager shows it, so its answers
    /// pass the gate.
    @Published var hostsManagerSessions: RemoteSessionsRequest?
    /// The hosts manager (`HostsManagerSheet`).
    @Published public var hostsManagerPresented = false
    public func showHostsManager(adding: Bool = false, selecting host: String? = nil) {
        commandPalettePresented = false
        hostsManagerStartsAdding = adding
        hostsManagerStartsOn = host
        hostsManagerPresented = true
    }
    /// A host clicked in Settings' list: the manager opens on it.
    @Published var hostsManagerStartsOn: String?
    /// Settings' Add Host… with no host yet: the manager opens on Add host.
    @Published var hostsManagerStartsAdding = false
    /// Open or Show Tab in Running sessions: the tab is the point, so a
    /// hosts manager under that sheet goes too, after the sheet has.
    func tabShownFromSessionsSheet() {
        guard hostsManagerPresented else { return }
        DispatchQueue.main.async { [weak self] in self?.hostsManagerPresented = false }
    }
    /// The folder sheet for a new session on a host, when shown.
    @Published public var remoteFolderSheet: RemoteFolderRequest?
    /// Open a session by id, on This Mac or a host
    /// (docs/designs/open-existing-sessions.md section 5).
    @Published public var openByIDSheet: OpenByIDRequest?
    /// Remote's sheets that are up (the Hosts card's form and Test
    /// connection, a tab's confirmation, the two above): the key catcher
    /// leaves every key to them (`remoteSheet`).
    var openRemoteSheets: Set<UUID> = []

    // Sidebar UI state (U1)
    @Published public var searchText = ""
    @Published public var highlightedID: SessionKey?
    /// A row's title until its transcript's own arrives, by session id: the
    /// first prompt of the candidate the user said yes to for a new Codex
    /// session on a host. Display only: never written to the row or any
    /// store, and dropped once the row has a title fact.
    @Published private(set) var titleHints: [SessionKey: String] = [:]

    /// Whether the sidebar shows. Its own object, watched by the few views
    /// that need it: as a `@Published` here, ⌘B had every row and tab in the
    /// window built again, which stopped the slide it starts.
    let sidebarColumn: SidebarColumn
    public var sidebarVisibility: NavigationSplitViewVisibility {
        get { sidebarColumn.visibility }
        set { sidebarColumn.visibility = newValue }
    }
    /// The one definition of what ⌘B does. Both callers — the key handler and
    /// the View menu item — go through here: when this lived inline in two
    /// places, both spelled the test as `== .all`, and both were wrong the same
    /// way (see `isSidebarHidden`). A second copy is a second chance to get it
    /// wrong, and neither copy was reachable from a test.
    public func toggleSidebar() {
        openSessions.activeTab?.surface?.holdResizeForAnimation()
        sidebarVisibility = sidebarVisibility.isSidebarHidden ? .all : .detailOnly
    }

    /// ⌘O: a folder Temple has never seen, opened as a new session with the
    /// default agent. The menu item, the key handler and the project
    /// switcher's "Open project…" all come through here.
    public func openProjectFolder() {
        // The chooser is modal: a panel left up beneath it would still claim
        // the keyboard, and Esc would go to the panel before the chooser.
        commandPalettePresented = false
        newSessionPickerPresented = false
        shortcutsPresented = false
        cancelProjectSwitcher()
        cancelTabSwitcher()
        presentFolderChooser { [weak self] project in
            self?.openSessions.newSessionDefaultAgent(project: project)
        }
    }

    /// Runs the folder chooser (modal); a test stands in for it.
    var presentFolderChooser: (@escaping (ProjectKey) -> Void) -> Void = { then in chooseProjectFolder(then) }

    @Published public var commandPalettePresented = false { didSet { panelsChanged() } }
    @Published public var newSessionPickerPresented = false { didSet { panelsChanged() } }

    /// Owns the keyboard while a panel is up, from the call that presents it
    /// (`OverlayFocus`).
    public let overlayFocus = OverlayFocus()

    private func panelsChanged() {
        overlayFocus.panelChanged(to: newSessionPickerPresented ? .picker
            : commandPalettePresented ? .palette : shortcutsPresented ? .shortcuts : nil)
    }

    // ⌘P project switcher (ProjectSwitcherHUD) — modelled on ⌘⇥, not on ⌘K:
    // switching projects is picking from a handful you are holding in your head,
    // not searching. Hold ⌘, tap P to walk the most-recently-used list, release
    // to commit. Sessions get the search palette; projects get the switcher.
    @Published public var projectSwitcherPresented = false
    /// The highlighted project, held as a PATH rather than an index: a project's
    /// last tab can exit while the switcher is up, and an index into a list that
    /// shrank under you lands on the wrong project (or silently on none).
    @Published public var projectSwitcherKeySelection: ProjectKey?
    /// True when ⌘ was down as the switcher opened. Only then does releasing ⌘
    /// commit — otherwise opening it from the menu (mouse, no ⌘ held) would
    /// be committed by the next unrelated modifier press.
    @Published public private(set) var switcherArmedByCommand = false

    // ⌃⇥ tab switcher (TabSwitcherHUD) — the same gesture one level down:
    // hold ⌃, tap ⇥ to walk the most-recently-visited tabs, release to land.
    // One tap-and-release bounces to the tab you were just on.
    @Published public var tabSwitcherPresented = false
    /// Held as a tab ID, not an index — a tab can close while the switcher is
    /// up, and an index into a list that shrank lands on the wrong tab.
    @Published public var tabSwitcherSelection: SessionTab.ID?
    /// Same arming rule as the ⌘P switcher, for ⌃.
    private var tabSwitcherArmedByControl = false
    @Published public var shortcutsPresented = false { didSet { panelsChanged() } }

    /// The find bar of the terminal on screen, if a terminal is showing
    /// (⌘F / ⌘G). Sidebar search has no shortcut — it is a click away.
    public var activeTerminalFind: TerminalFindModel? {
        guard let tab = openSessions.activeTab, tab.kind == .session, tab.hasSurface else { return nil }
        return tab.find
    }

    /// A floating panel is up (⌘K / ⌘N / ⌘/): it owns the keyboard,
    /// so find must not open — or claim focus — underneath it.
    /// Where the detail pane is, for the overlays centred on it (⌘/, ⌘P).
    /// Not published here: the sidebar's width changes on every frame of a
    /// drag, and only an open overlay cares.
    let paneLayout = PaneLayout()

    public var panelPresented: Bool {
        commandPalettePresented
            || newSessionPickerPresented || shortcutsPresented
    }

    /// True while any floating panel or switcher (⌘K / ⌘N / ⌘P / ⌃⇥ / ⌘/)
    /// covers the window: shared between RootView and the titlebar accessory's
    /// separate NSHostingView roots so hover never bleeds through.
    public var overlayPresented: Bool {
        panelPresented || projectSwitcherPresented || tabSwitcherPresented || isQuittingHUD
    }

    /// Whether a tab's terminal has the keyboard: Temple is the active app
    /// and the terminal is its key window's first responder, not ⌘K's
    /// field, the find bar, a sheet or a sidebar field (`sessions.focused`).
    /// Tests replace it.
    var terminalHasKeyboard: (SessionTab) -> Bool = { tab in
        guard NSApp.isActive, let view = tab.surface?.view, let window = view.window,
              window.isKeyWindow else { return false }
        return window.firstResponder === view
    }

    /// The History tab is on screen: ⌘F, ⌘R, ⌘A, arrows and Esc are its.
    public var boardActive: Bool { openSessions.activeTab?.kind == .board }

    public var historyActive: Bool {
        openSessions.activeTab?.kind == .history
    }

    /// ⌘F: the terminal's find bar — or, on History / Board (no terminal to
    /// find in), that page's own search field.
    public func findInActiveTerminal() {
        guard !panelPresented else { return }
        if historyActive {
            history.requestSearchFocus()
            return
        }
        if boardActive {
            board.openSearch()
            return
        }
        activeTerminalFind?.open()
    }

    /// Menu mirror of ⌘G / ⌘⇧G: acts only while the bar is open, exactly like
    /// the key handler, so the two paths never disagree.
    public func navigateActiveTerminalFind(_ direction: TerminalSearchDirection) {
        guard let find = activeTerminalFind, find.isPresented else { return }
        direction == .next ? find.next() : find.previous()
    }

    // Sub-models
    public let settings: SettingsStore
    let uiState: UIStateStore
    public let overlay: SessionOverlayStore
    public let openSessions: OpenSessionsModel
    public let notifications: NotificationController
    /// Subscription usage for the sidebar footer (see UsageMeterModel).
    /// Inert until start() — tests never hit the network.
    public let usage = UsageMeterModel()
    /// Which `claude`/`codex` this machine actually has, and which of them run.
    public let toolchain: ToolchainModel
    /// The History tab: every session on disk, read on demand (ADR-027).
    public let history: HistoryModel
    /// The Board page (ADR-071).
    public private(set) lazy var board = BoardModel(app: self)

    // Seams (Track C)
    /// Where the database lives; nil for an in-memory one. Startup
    /// housekeeping happens beside it and nowhere else.
    let databaseDirectory: URL?
    /// One engine per registry host, merged by current row ownership.
    let engineSet: EngineSet
    /// The registry as it stands: this Mac, plus every enabled remote host
    /// (`rebuildRemoteHosts`); with none enabled, this Mac alone.
    public var hostRegistry: HostRegistry { hostBox.value }
    let hostBox: HostRegistryBox
    /// The Hosts connection manager (Settings): remote is invisible until
    /// it holds an enabled host.
    let remoteHosts: RemoteHostsModel
    /// Makes terminals outside tabs (the Test connection sheet's).
    let surfaceFactory: TerminalSurfaceFactory
    /// Remote hosts this model registered (never ones a caller passed in),
    /// with the record each was registered from.
    private var managedRemoteHosts: [HostID: RemoteHostRecord] = [:]
    /// Bumped each time a host is registered (added, or re-added after an
    /// edit or a removal): what was read from an earlier registration is
    /// not this one's (History's peer rows).
    private var remoteHostGenerations: [HostID: Int] = [:]
    /// A wake or a network change asks hosts again about tabs whose
    /// connection failed while they could not tell; watched only while a
    /// host is enabled.
    private lazy var connectivityWatcher = ConnectivityWatcher { [weak self] in
        self?.openSessions.remoteTabs.connectivityMayHaveChanged()
    }
    private let makeEngine: (any HostSessionSource) -> any HostEngine

    private var cancellables: Set<AnyCancellable> = []
    private var themeObserver: NSObjectProtocol?
    private var activationObserver: NSObjectProtocol?
    /// A window back from the Dock shows its tab again (ADR-075).
    private var deminiaturizeObserver: NSObjectProtocol?
    /// The command line's socket (ADR-034); the app's alone, never a test's.
    var controlServer: ControlServer?
    /// How long `sessions open` waits for a host to decide an open before
    /// answering that the tab is still opening (tests shorten it).
    var launchDecisionTimeout: Duration = .seconds(5)
    /// `sessions new --name` for tabs still waiting for their id.
    var pendingNameWatches: [UUID: AnyCancellable] = [:]
    var controlTerminationObserver: NSObjectProtocol?
    public init(surfaceFactory: TerminalSurfaceFactory = StubTerminalSurfaceFactory(),
                engines: [any HostEngine]? = nil,
                registry: ProcessRegistry? = nil,
                reconciler: CodexAdopting? = nil,
                persistence: TabPersistence? = nil,
                database: TempleDB,
                settings: SettingsStore? = nil,
                overlay: SessionOverlayStore? = nil,
                hostRegistry: HostRegistry? = nil,
                remoteHosts: RemoteHostsModel? = nil) {
        // Defaults that touch @MainActor types are built here (not as default
        // arguments, which evaluate in a nonisolated context).
        let settings = settings ?? SettingsStore(defaults: SettingsKeysProbe.scratchDefaults() ?? TempleState.settingsDefaults)
        let overlay = overlay ?? SessionOverlayStore(db: database)
        let uiState = UIStateStore(db: database)
        let registry = registry ?? DBProcessRegistry(db: database)
        let persistence = persistence ?? DBTabPersistence(db: database)
        let toolchain = ToolchainModel()
        toolchain.override = { [weak settings] in settings?.overridePath(for: $0) ?? "" }
        toolchain.arguments = { [weak settings] in settings?.extraArgs(for: $0) ?? [] }
        self.toolchain = toolchain
        // A demo (`TEMPLE_ANTIGRAVITY_ROOT` set) asks only an agy its own
        // settings name: the installed one would show the real account's quota.
        let demo = ProcessInfo.processInfo.environment["TEMPLE_ANTIGRAVITY_ROOT"] != nil
        usage.geminiAgyPath = { [weak toolchain, weak settings] in
            if demo, settings?.overridePath(for: .antigravity).isEmpty ?? true { return nil }
            guard let toolchain, let path = toolchain.runnablePath(for: .antigravity) else { return nil }
            // An agy known to predate `agy usage` is never asked (ADR-047).
            if let version = toolchain.runnableVersion(for: .antigravity),
               GeminiUsageReader.supportsUsage(version: version) == false { return nil }
            return path
        }
        // Claude and Codex usage come from the CLIs the sessions run
        // (ADR-059). A demo asks only a CLI its own settings name, as for agy:
        // the installed one would show the real account's usage. Without a
        // CLI, Claude falls back to its in-process read and Codex to its
        // (demo) rollout-log snapshot.
        let claudeDemo = ProcessInfo.processInfo.environment["TEMPLE_CLAUDE_ROOT"] != nil
        let codexDemo = ProcessInfo.processInfo.environment["TEMPLE_CODEX_ROOT"] != nil
        usage.claudePath = { [weak toolchain, weak settings] in
            if claudeDemo, settings?.overridePath(for: .claude).isEmpty ?? true { return nil }
            return toolchain?.runnablePath(for: .claude)
        }
        usage.codexPath = { [weak toolchain, weak settings] in
            if codexDemo, settings?.overridePath(for: .codex).isEmpty ?? true { return nil }
            return toolchain?.runnablePath(for: .codex)
        }
        usage.toolchainReported = { [weak toolchain] in toolchain?.lastChecked != nil }
        // The background server under the real CODEX_HOME answers for the
        // real account, whichever codex the demo names.
        usage.codexBackgroundServer = !codexDemo
        // Nor does a demo read the real Claude sign-in in-process.
        usage.claudeKeychainAllowed = !claudeDemo
        // Only an agy the gate turned away is worth a new detection on a
        // click: the version it went by may be from before an upgrade.
        usage.geminiLookAgain = { [weak toolchain] in
            guard let toolchain, !toolchain.isDetecting, toolchain.runnablePath(for: .antigravity) != nil,
                  let version = toolchain.runnableVersion(for: .antigravity),
                  GeminiUsageReader.supportsUsage(version: version) == false else { return }
            toolchain.detect()
        }

        let hosts = hostRegistry ?? HostRegistry(localLauncher: LocalHostLauncher(
            binaryPath: { toolchain.launchPath(for: $0) },
            extraArgs: { settings.extraArgs(for: $0) }, availability: { toolchain.launchAvailability($0) }))
        let hostBox = HostRegistryBox(hosts)
        self.hostBox = hostBox
        self.surfaceFactory = surfaceFactory
        self.remoteHosts = remoteHosts ?? RemoteHostsModel(defaults: settings.defaults)
        let makeEngine: (any HostSessionSource) -> any HostEngine = { SessionEngine(source: $0, database: database) }
        self.makeEngine = makeEngine
        let engineSet = EngineSet(engines: engines ?? hosts.entries.map { makeEngine($0.source) })
        let reconciler = reconciler ?? CodexAdopter(registry: { hostBox.value })
        self.settings = settings
        self.overlay = overlay
        self.uiState = uiState
        self.sidebarColumn = SidebarColumn(uiState)
        self.sidebarOptions = uiState.sidebarOptions(customByDefault: !overlay.projectKeyOrder.isEmpty)
        self.engineSet = engineSet
        self.databaseDirectory = database.fileURL?.deletingLastPathComponent()
        self.notifications = NotificationController()
        self.history = HistoryModel(overlay: overlay, catalog: { hostBox.value.catalog() },
            directoryEvidence: { key in await hostBox.value.entry(for: key.host)?.source.directoryEvidence(key.path) ?? .unknown })


        let runtime = SessionRuntimeController()
        let settingsRef = settings
        // appearanceProvider is set after self is available (see wiring below).
        var resolveAppearance: () -> TerminalAppearance = { .default }
        self.openSessions = OpenSessionsModel(
            surfaceFactory: surfaceFactory,
            appearanceProvider: { resolveAppearance() },
            runtime: runtime,
            registry: registry,
            reconciler: reconciler,
            persistence: persistence,
            defaultAgent: { settingsRef.defaultAgent },
            launcherForHost: { hostBox.value.entry(for: $0)?.launcher },
            directoryEvidence: { key in await hostBox.value.entry(for: key.host)?.source.directoryEvidence(key.path) ?? .unknown })

        // Now self is fully initialized — finish wiring the closures & observers.
        loadSessionOrder()
        resolveAppearance = { [weak self] in
            self?.currentAppearance() ?? .default
        }
        overlay.onOwnershipMismatch = { [weak engineSet] key in engineSet?.reconcileMembership(key.id, host: key.host) }
        rebuildSessions()
        overlay.rowChanges
            .sink { [weak self] change in
                guard let self else { return }
                if change.recencyOnly && self.sidebarRanksFrozen {
                    self.applyRecency(change.id)
                    return
                }
                self.rowPresentationDirty = true
                if !change.recencyOnly {
                    // Off the once-a-second activity path: only a change
                    // the plan could read (a flag, a keep, membership).
                    self.armArchiveSweep()
                }
                guard !self.applyingEngineSnapshot else { return }
                if change.recencyOnly {
                    self.scheduleRowPresentation()
                } else {
                    self.rebuildSessions()
                }
            }
            .store(in: &cancellables)
        wire()
        wireHistory(database: database)
        wireBoard()
        knownRemoteHostNames = Set(self.remoteHosts.records.map(\.name))
        self.remoteHosts.onChange = { [weak self] in
            self?.noteRemovedRemoteHosts()
            self?.rebuildRemoteHosts()
        }
        rebuildRemoteHosts()
        overlayFocus.focusActiveTerminal = { [weak self] in self?.openSessions.focusActiveTerminal() }
        // NB: detection is NOT started here. It runs real binaries (`claude --version`),
        // and `AppModel` is constructed by tests — which must not shell out to whatever
        // CLIs happen to be on the machine. `RootView` starts it when the UI appears.
    }

    private func wire() {
        // U7: route attention → native notification.
        openSessions.attentionHandler = { [weak self] tab, title, body in
            guard let self else { return }
            let message = body.isEmpty ? title : body
            self.notifications.post(projectName: tab.projectKey.displayName,
                                    sessionTitle: overlayTitle(tab: tab),
                                    session: tab.sessionKey,
                                    body: message)
        }
        // U7: notification click → focus that session's tab.
        notifications.onActivateSession = { [weak self] sessionID, host in
            self?.activateNotified(sessionID, host: host)
        }
        // The agent renamed itself → remember it, so the sidebar and ⌘K track a
        // long session instead of showing the prompt it opened with an hour ago.
        openSessions.titleHandler = { [weak self] key, title in
            self?.overlay.recordGeneratedTitle(title, for: key)
        }
        openSessions.runningHere = { LocalHostLauncher.runningCheck($0, sessionID: $1, tabs: $2) }
        // Whatever a tab runs is a Temple session from then on — including one
        // resumed from elsewhere, which is how it joins the sidebar.
        openSessions.openedHandler = { [weak self] open in
            guard let self else { return .joined }
            let key = SessionKey(id: open.id, host: open.host)
            let result = self.overlay.join(key, via: open.via, agent: open.agent, locator: open.locator,
                                           carrying: open.carried)
            guard result.conflict == nil else { return result }
            // Durably: History's Undo Import must keep a session that was
            // opened since, even once its tab is closed (TempleDB.leave
            // keeps a row with last_opened_at set).
            if open.via == .opened { self.overlay.recordOpened(key) }
            // A session found gone and opened again: its line is no news.
            if !open.host.isLocal { self.reconcileRemoteNotices(host: open.host) }
            if let engine = self.engineSet.engine(for: open.host) {
                if case .loaded = engine.latestSnapshot?.resolutions[open.id] { return result }
                Task { await engine.requestResolution(open.id) }
            }
            return result
        }
        openSessions.touchHandler = { [weak self] key, at in self?.overlay.touch(key, at: at) }
        openSessions.remoteTabs.noticeHandler = { [weak self] host, message in
            self?.showRemoteNotice(RemoteNotice(host: host, message: message, kind: .closed))
        }
        openSessions.remoteTabs.runEndedHandler = { [weak self] host, handle in
            self?.remoteRunEnded(host: host, handle: handle)
        }
        openSessions.remoteTabs.sessionGoneHandler = { [weak self] host, sessionID in
            self?.remoteSessionGone(host: host, sessionID: sessionID)
        }
        openSessions.remoteTabs.runAttachedHandler = { [weak self] host, _ in self?.remoteRunAttached(host: host) }
        openSessions.remoteTabs.gate.sheetIsActive = { [weak self] id in
            self?.remoteSessionsSheet?.id == id || self?.remoteFolderSheet?.id == id
                || self?.hostsManagerSessions?.id == id
        }
        openSessions.remoteTabs.rowIncarnation = { [weak self] id in self?.overlay.rows[id]?.incarnation }
        openSessions.remoteTabs.rowLastOpened = { [weak self] id in self?.overlay.rows[id]?.lastOpenedAt }
        openSessions.remoteTabs.discardHandler = { [weak self] key, incarnation, lastOpenedAt in
            // One transaction under (id, host, incarnation): the row goes,
            // or (the user made it theirs: named, pinned, colored) is
            // archived, reversibly. A membership replaced since, through
            // any connection, is another session's and is left alone. A
            // failed write throws, and the caller says so.
            guard let self else { return }
            // An Open since Discard was chosen (`lastOpenedAt` moved)
            // leaves the row as it is.
            _ = try self.overlay.discardRemoteSession(key, incarnation: incarnation, lastOpenedAt: lastOpenedAt)
            self.openSessions.forgetClosedTabs(session: key)
        }
        // ⌘T then close without typing: the minted id never got a transcript,
        // and its row would read "New Claude session" forever. The tab's
        // process is gone by now; only a fresh, completed absence from the
        // owning engine lets the row go — never a cached verdict. When in
        // doubt the stray row stays: deleting one the user cares about is
        // the worse mistake. The tab says nothing was sent this run; the
        // row says whether the session ever started (Temple created it and
        // no transcript was ever seen for it), so a chip restored across a
        // relaunch goes the same way, and a session with a transcript on
        // record is never even asked about.
        openSessions.unstartedHandler = { [weak self] key in
            guard let self, self.overlay.rows[key] != nil,
                  let engine = self.engineSet.engine(for: key.host) else { return }
            // Decided on durable state: this process's own activity on the
            // row is written first (a touch still pending from the spawn),
            // then the row is read from the database rather than this
            // store's view of it, which another process on the same file
            // (a person's restore in the installed Temple beside a dev
            // build) does not update. The whole boundary
            // (AutoArchivePolicy.neverStarted) is read here and rechecked in
            // the statement; the close itself touches nothing for an unused
            // tab, so no write of this close's own can spend a keep after
            // this read.
            self.overlay.flushPendingTouch(key)
            guard let row = self.overlay.storedRow(key),
                  AutoArchivePolicy.neverStarted(row),
                  let incarnation = row.incarnation else { return }
            // The proof is for this membership (the engine re-reads the row
            // and answers for it or for none), and so is the drop: a row
            // that left and joined again is another session, not this one.
            let ref = MembershipRef(id: key.id, host: key.host, incarnation: incarnation)
            Task { @MainActor [weak self] in
                guard await engine.confirmAbsence(ref) else {
                    TempleUILog.db.notice("unstarted session \(key.id, privacy: .public) on \(key.host.rawValue, privacy: .public) kept: absence not confirmed")
                    return
                }
                // A tab of it opened meanwhile (⌘⇧T while the check was out)
                // keeps it, whatever the saved tab set says: another process
                // saving its own tabs replaces this one's saved set.
                guard let self, self.openSessions.openTab(for: key) == nil,
                      self.overlay.discardUnstartedCreation(ref) else { return }
                self.openSessions.forgetClosedTabs(session: key)
            }
        }
        openSessions.keyboardHeldByField = { NSApp.keyWindow?.firstResponder is NSText }
        // The tmux rule, for ⌘T as for the launcher and ⌘N: no session
        // starts on a host whose last test proved tmux unusable.
        openSessions.canStartOnHost = { [weak self] host in
            host.isLocal || self?.remoteTmuxProblem(host) == nil
        }
        openSessions.launchDirectoryHandler = { [weak self] key, cwd in
            self?.overlay.observeLaunchDirectory(key, cwd)
        }
        openSessions.titleHintHandler = { [weak self] id, title in
            // `id` is the session (its id on its host).
            guard let self, self.overlay.rows[id].map({ Session(state: $0).ownTitle == nil }) ?? true else { return }
            self.titleHints[id] = title
        }
        // A resume failure uses this member's completed resolution. A newly
        // launched or unreadable transcript never acquires a missing verdict.
        openSessions.sessionKnown = { [weak self] key in
            guard let self else { return nil }
            switch self.latestEngineSnapshot?.resolutions[key] {
            case .loaded: return true
            case .confirmedAbsent: return false
            default: return nil
            }
        }
        openSessions.sessionRow = { [weak self] id in
            self?.presentedByID[id]
        }
        openSessions.isArchived = { [weak self] key in
            self?.overlay.isArchived(key) ?? false
        }
        openSessions.isProjectArchived = { [weak self] key in
            self?.overlay.isProjectArchived(key) ?? false
        }

        // Sidebar highlight follows the active session tab (UX "Select vs.
        // open"), and that tab's id as it changes: a new Codex session has
        // none until it is identified, so no row is selected meanwhile (the
        // last tab's row stayed selected), and its row is the moment it
        // has one. A utility tab (Settings, History) leaves it as it was.
        // The tab is resolved when the id is EMITTED, not a run-loop turn
        // later (see below).
        openSessions.$activeTabID
            .map { [weak self] tabID -> AnyPublisher<SessionKey??, Never> in
                guard let tabID, let tab = self?.openSessions.tabs.first(where: { $0.id == tabID }),
                      tab.kind == .session else { return Just(SessionKey??.none).eraseToAnyPublisher() }
                // A tab's host never changes: its id, on that host.
                let host = tab.host
                return tab.$sessionID.map { SessionKey??.some($0.map { SessionKey(id: $0, host: host) }) }.eraseToAnyPublisher()
            }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] selection in
                guard case .some(let sid) = selection else { return }
                self?.highlightedID = sid
            }
            .store(in: &cancellables)
        openSessions.$activeTabID
            .receive(on: RunLoop.main)
            .sink { [weak self] tabID in
                // Resolve the EMITTED id, not `activeTab`: delivery is a run-loop
                // turn late, and two activations in one turn (open A, land on B)
                // would both see B — leaving A archived and B untouched.
                guard let self, let tabID,
                      let tab = self.openSessions.tabs.first(where: { $0.id == tabID })
                else { return }
                // Opening is the one thing that un-hides: you went looking
                // for it, so it belongs back in the rail. Disk activity does
                // NOT — a session resumed in another terminal must stay put
                // away. It brings back that one session, never the rest of an
                // archived project (ADR-031): the project's mask is taken
                // apart into its other sessions' own flags, as Restore does.
                // Not on the undo stack: undo would re-archive a row whose
                // tab is open.
                let key = tab.sessionKey
                let masked = self.overlay.isProjectArchived(tab.projectKey)
                if let key, self.overlay.isArchived(key) || masked {
                    _ = self.overlay.restoreSessions([key], unmasking: masked ? [tab.projectKey] : [])
                } else if masked {
                    // A new session in an archived project: the project's
                    // other sessions stay away.
                    _ = self.overlay.restoreSessions([], unmasking: [tab.projectKey])
                }
            }
            .store(in: &cancellables)
        openSessions.$activeProjectKey
            .removeDuplicates()
            .dropFirst()
            .filter { [weak self] _ in !(self?.suppressingSidebarProjectScroll ?? true) }
            .receive(on: RunLoop.main)
            .sink { [weak self] project in
                guard let self, let project, self.openSessions.activeProjectKey == project else { return }
                self.revealProjectInSidebarIfOpen(project)
            }
            .store(in: &cancellables)
        // Live appearance (U9/U10), from the settings that change it and nothing
        // else. Re-applying is a config rewrite pushed to every terminal, and it
        // used to run on *any* settings change, so each key typed in an agent's
        // Command or Arguments field re-tinted every open terminal and
        // re-rendered the whole window. The Settings page observes the store
        // itself; the rest of the app hears only what it reads. The font family
        // is a text field: apply it once typing pauses, not per letter.
        // (`$x` fires on willSet; the main-loop hop reads the new value.)
        Publishers.Merge3(
            settings.$fontSize.removeDuplicates().dropFirst().map { _ in () },
            settings.$theme.removeDuplicates().dropFirst().map { _ in () },
            settings.$fontFamily.removeDuplicates().dropFirst()
                .debounce(for: .milliseconds(400), scheduler: RunLoop.main).map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.applyAppearance()
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
        // The menu bar and the shortcuts card name the agents ⌘ and ⌥⌘ start.
        settings.$defaultAgent.removeDuplicates().dropFirst().map { _ in () }
            .merge(with: settings.$chosenSecondAgent.removeDuplicates().dropFirst().map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // Pins / renames re-publish so the computed sidebar views refresh.
        overlay.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        openSessions.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // A session opening or closing moves its row between its project's
        // open group and the rest (held while the pointer is over the rail).
        // A tab is a reference: one that learns its session (a pending
        // Codex tab adopting its row) changes no array, so each tab's
        // session id is watched too. Ordered, so a tab reorder lands as well.
        openSessions.$tabs
            .map { tabs in
                Publishers.MergeMany(tabs.filter { $0.kind == .session }.map { tab in
                    tab.$sessionID.map { _ in () }
                })
                .prepend(())
            }
            .switchToLatest()
            // The subscription's own first value, dropped where it is made:
            // after the hop it would read tabs opened since, and drop them.
            .dropFirst()
            .receive(on: RunLoop.main)
            .compactMap { [weak self] in self?.openSessions.openSessionKeysInTabOrder }
            .removeDuplicates()
            .sink { [weak self] _ in self?.requestSidebarRefresh() }
            .store(in: &cancellables)
        // Detection lands asynchronously — Settings and the launcher banner want it.
        toolchain.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.usage.toolchainChanged()   // the Gemini meter's agy may now be known
            }
            .store(in: &cancellables)
    }

    /// The History tab's hands: how it opens a row and what it must not undo
    /// out from under a tab. Its view state lives as long as the tab does.
    private func wireHistory(database: TempleDB) {
        history.openSession = { [weak self] session in
            self?.openSessions.openSession(session)
        }
        history.hasOpenTab = { [weak self] key in
            self?.openSessions.openTab(for: SessionKey(id: key.sessionID, host: key.host)) != nil
        }
        history.memberRows = { [weak self] in self?.sessions ?? [] }
        history.archiveMember = { [weak self] in self?.archiveSession($0, undoManager: $1) }
        history.archiveMembers = { [weak self] in self?.archiveSessions($0, undoManager: $1, changed: $2) }
        history.restoreMembers = { [weak self] in
            self?.restoreSessions($0, undoManager: $1, changed: $2) ?? RestoreReport(restored: 0, undoable: false)
        }
        history.restoreProjectAction = { [weak self] in self?.restoreProject($0, undoManager: $1) }
        history.showInSidebar = { [weak self] in self?.showInSidebar($0) }
        history.openMember = { [weak self] in self?.openSessions.openSession($0) }
        history.readPeer = { [weak self] host in await self?.remoteHost(host)?.readPeerTemple() }
        history.hostConfiguration = { [weak self] host in
            guard let self, self.remoteHost(host) != nil else { return nil }
            return self.remoteHostGenerations[host] ?? 0
        }
        history.resumeSession = { [weak self] in self?.openSessions.resume($0) ?? false }
        history.enabledHosts = { [weak self] in self?.remoteHostIDs ?? [] }
        history.openByID = { [weak self] host in self?.openSessionByID(host: host) }
        history.readConversation = { [hostBox] locator, agent, maxBytes in
            guard let source = hostBox.value.entry(for: locator.host)?.source else { return nil }
            return try? await source.conversation(locator, agent: agent, from: nil, maxBytes: maxBytes)
        }
        history.refreshStalenessInterval = 30
        var historyWasOpen = false
        openSessions.$tabs
            .sink { [weak self] tabs in
                let open = tabs.contains { $0.kind == .history }
                if historyWasOpen, !open { self?.history.reset() }
                historyWasOpen = open
            }
            .store(in: &cancellables)
        // The active tab moving off History ends any replay of its commands at
        // once, in the same call: not when the page disappears a turn later.
        openSessions.$activeTabID
            .sink { [weak self] id in
                guard let self else { return }
                let tab = id.flatMap { id in self.openSessions.tabs.first { $0.id == id } }
                if tab?.kind != .history { self.history.cancelPendingCommands() }
            }
            .store(in: &cancellables)
        // History's dots and its Archive offer read which sessions have a tab
        // and what each is doing: a small map, kept current here, instead of
        // the page observing the whole app model.
        openSessions.$tabs
            .map { tabs in
                Publishers.MergeMany(tabs.filter { $0.kind == .session }.map { tab in
                    tab.$activity.map { _ in () }.merge(with: tab.$sessionID.map { _ in () })
                })
                .prepend(())
            }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] in self?.publishOpenTabs() }
            .store(in: &cancellables)
    }

    /// The Board hears of the page coming and going as it happens, so its
    /// first frame is its cards, and which tab it was opened from.
    private func wireBoard() {
        _ = board   // it hears of new work whether or not its page is open
        openSessions.$activeTabID
            .sink { [weak self] id in
                guard let self else { return }
                let next = id.flatMap { id in self.openSessions.tabs.first { $0.id == id } }
                let current = self.openSessions.activeTab   // the one being left
                if next?.kind == .board {
                    if !self.board.shown { self.board.returned(from: current) }
                } else if self.board.shown {
                    self.board.shownChanged(false)
                }
            }
            .store(in: &cancellables)
        // Saved as the tabs are: what is there at quit is what comes back.
        openSessions.$tabs.map { _ in () }.merge(with: openSessions.$activeTabID.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                guard let self, !self.openSessions.isQuitting, self.boardTabRestored else { return }
                let value = self.openSessions.boardTab.map { $0.id == self.openSessions.activeTabID ? "active" : "open" }
                if self.uiState.string(UIStateStore.Key.boardTab) != value { self.uiState.write(value, UIStateStore.Key.boardTab) }
            }
            .store(in: &cancellables)
    }
    private var boardTabRestored = false

    /// ⌘⇧B, View ▸ Board. Like ⌘Y it only ever goes there.
    public func showBoard() {
        putFloatingPanelsAway()
        openSessions.openBoard()
    }

    private func publishOpenTabs() {
        var open: [SessionKey: ActivityState] = [:]
        for tab in openSessions.tabs where tab.kind == .session {
            guard let id = tab.sessionID else { continue }
            open[SessionKey(id: id, host: tab.host)] = tab.activity
        }
        history.openTabsChanged(open)
    }

    /// ⌘K's way on to History: the palette's last row for any typed query,
    /// "Search history for …", opens History already narrowed to it.
    /// It asks in the All scope, as ⌘K's search does; an earlier visit's
    /// scope, filters and chip give way.
    public func searchHistory(_ query: String) {
        commandPalettePresented = false
        history.cancelPendingCommands()
        history.page = .thisMac
        history.resetFilters()
        history.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        openSessions.openHistory()
    }

    /// Asks the sidebar to scroll a row into view. A serial, so asking for
    /// the same row twice scrolls twice (the user may have scrolled away).
    public struct SidebarReveal: Equatable {
        public let session: SessionKey
        let serial: Int
    }
    @Published public private(set) var sidebarReveal: SidebarReveal?

    /// Asks the sidebar (when open) to scroll the active project's header and
    /// sessions into view after an external project switch (⌘P, titlebar
    /// dropdown, ⌘K, ⌘N, etc.).
    public struct SidebarProjectReveal: Equatable {
        public let project: ProjectKey
        let serial: Int
    }
    @Published public private(set) var sidebarProjectReveal: SidebarProjectReveal?
    private var suppressingSidebarProjectScroll = false

    /// Run a sidebar-originated action (clicking a row or a project header's
    /// `+`) without auto-scrolling the sidebar out from under the pointer.
    public func withoutSidebarProjectScroll(_ body: () -> Void) {
        let was = suppressingSidebarProjectScroll
        suppressingSidebarProjectScroll = true
        defer { suppressingSidebarProjectScroll = was }
        body()
    }

    private func revealProjectInSidebarIfOpen(_ project: ProjectKey) {
        guard !sidebarVisibility.isSidebarHidden,
              searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        sidebarProjectReveal = SidebarProjectReveal(
            project: project,
            serial: (sidebarProjectReveal?.serial ?? 0) + 1
        )
    }

    /// History's "Show in Sidebar": light the row in the rail and scroll it
    /// into view, opening the rail if it is hidden. The user stays where they
    /// are.
    public func showInSidebar(_ id: SessionKey) {
        highlightedID = id
        let request = SidebarReveal(session: id, serial: (sidebarReveal?.serial ?? 0) + 1)
        guard sidebarVisibility.isSidebarHidden else {
            sidebarReveal = request
            return
        }
        openSessions.activeTab?.surface?.holdResizeForAnimation()
        sidebarVisibility = .all
        // A scroll inside a column still sliding in does not take; ask once
        // it is there (the sidebar search's reveal waits the same way).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.sidebarReveal = request
        }
    }

    private func overlayTitle(tab: SessionTab) -> String { sessionTabTitle(tab) }

    /// A session tab's name in chrome: the user's rename, then the title the
    /// row recorded, then the tab's own title — which for a restored chip is
    /// the title it was saved with, and for a new tab says what it is. The
    /// row's placeholder ("New Claude session") never beats a real title.
    func sessionTabTitle(_ tab: SessionTab) -> String {
        // The row's title is judged with the tab's agent where the row has
        // none (a legacy row): its "Claude Code" is no name either.
        if let key = tab.sessionKey, let row = presentedByID[key],
           let title = row.state.customName ?? OpenSessionsModel.named(row.state.title, agent: row.agent ?? tab.agent,
                                                                       directory: row.directory ?? tab.projectPath) { return title }
        // Everywhere a tab is named (chips, ⌃⇥, notifications, the command
        // line): a tab title that names nothing reads as the rows do.
        return tab.agent.isPlaceholderTitle(tab.title, directory: tab.projectPath) ? Session.untitled : tab.title
    }

    // MARK: Remote hosts

    /// The registry follows the enabled host list: an added host gets its
    /// entry and engine, a removed one loses both, this Mac is untouched.
    /// Registration never waits for, or depends on, a test.
    func rebuildRemoteHosts() {
        let wanted = remoteHosts.registeredHosts
        let wantedByHost = Dictionary(wanted.map { ($0.host, $0) }, uniquingKeysWith: { first, _ in first })
        // Removed, or edited (a new address is a new connection): the old
        // entry and engine go. Their sessions keep running on the host.
        for (host, record) in managedRemoteHosts where wantedByHost[host] != record {
            // Its connection context goes first: queries cancelled, opens and
            // results invalidated, clients detached.
            openSessions.remoteTabs.retireHost(host)
            hostBox.value = hostBox.value.removing(host)
            engineSet.remove(host: host)
            managedRemoteHosts.removeValue(forKey: host)
            // Nothing of a host that is gone stays on screen: its notice and
            // any sheet asked for it (no remote UI without an enabled host).
            dropRemoteNotices(host: host)
            if remoteSessionsSheet?.host == host { remoteSessionsSheet = nil }
            // The manager's inline listing was asked of the old connection.
            if hostsManagerSessions?.host == host { endRunningSessionsInManager() }
            if remoteFolderSheet?.host == host { remoteFolderSheet = nil }
            if openByIDSheet?.host == host { openByIDSheet = nil }
            // What History read from it is not the host any more.
            history.hostConfigurationChanged(host)
            if history.page == .host(host), wantedByHost[host] == nil { history.page = .thisMac }
        }
        for record in wanted where managedRemoteHosts[record.host] == nil {
            // A host the caller registered itself (tests) is theirs.
            guard hostBox.value.entry(for: record.host) == nil else { continue }
            let name = record.name
            let entry = HostRegistry.Entry.remote(record, availability: { [weak remoteHosts] agent in
                remoteHosts?.availability(of: name, agent: agent) ?? .available
            }, extraArgs: { [weak settings] agent in settings?.extraArgs(for: agent) ?? [] },
               stateDirectory: databaseDirectory ?? TempleState.directory,
               onReachability: { [weak self] value in
                // An edited host's old connection says nothing of the new one.
                guard let self, self.managedRemoteHosts[record.host] == record else { return }
                self.remoteHosts.recordReachability(value, for: name)
            })
            hostBox.value = hostBox.value.adding(entry)
            engineSet.add(makeEngine(entry.source))
            managedRemoteHosts[record.host] = record
            remoteHostGenerations[record.host, default: 0] += 1
            openSessions.hostAvailable(record.host)
        }
        if managedRemoteHosts.isEmpty { connectivityWatcher.stop() } else { connectivityWatcher.start() }
        attachRemoteProjectState()
    }

    /// A host's projects keep their masks and order in the remote store.
    /// It is attached once a host is enabled, or at launch when the store
    /// is already there (hosts were set up before); otherwise never, so
    /// with no host nothing remote is opened, read or created.
    private func attachRemoteProjectState() {
        guard overlay.remoteProjectState == nil else { return }
        let directory = databaseDirectory ?? TempleState.directory
        guard remoteHosts.hasHosts || RemoteProjectStateStore.exists(in: directory) else { return }
        overlay.remoteProjectState = RemoteProjectStateStore(stateDirectory: directory)
    }

    // MARK: Lifecycle

    public func start() {
        beginSidebarRanking()
        applyAppearance()
        openSessions.restore()
        if let saved = uiState.string(UIStateStore.Key.boardTab) { openSessions.restoreBoard(active: saved == "active") }
        boardTabRestored = true
        retireIndexCacheOnce()
        contactHostsWithSessionsLeftRunning()
        // Pending Codex sessions on hosts come back as chips from their runs;
        // a claim whose core join never happened is joined (phase 1b).
        openSessions.remoteTabs.restorePending(hosts: remoteHostIDs)
        // The Board's scheduled messages go out whatever page is in front,
        // and one that missed its time is said at once.
        board.returnMissed()
        board.armSchedule(after: 5)
        engineSet.start { [weak self] snapshot in
            // Every snapshot lands here; republishing an unchanged flag
            // re-renders everything that observes the model.
            if self?.isLoading == true { self?.isLoading = false }
            self?.receiveEngineSnapshot(snapshot)
        }
        // A folder can go while Temple is in the background: look again when
        // the app comes forward, and once at launch (ADR-030).
        armArchiveSweep()
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.armArchiveSweep()
                    self?.openSessions.remoteTabs.windowCameForward()
                }
            }
        deminiaturizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.openSessions.remoteTabs.windowCameForward() }
            }
        // U10: follow macOS appearance live when theme == .system.
        themeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.applyAppearance()
                    self.objectWillChange.send()
                }
            }
    }

    /// The pre-ADR-029 launch cache is obsolete: rows in SQLite are the launch
    /// path. It is removed once, not on every launch — an older Temple still
    /// installed beside this one rebuilds and relies on it, and deleting it
    /// each time would cold-start that build on every one of its launches.
    /// It lives beside the database, so a model on an in-memory database
    /// (every test that does not ask for a file) touches no state directory.
    private func retireIndexCacheOnce() {
        guard let directory = databaseDirectory else { return }
        let marker = directory.appendingPathComponent(".index-cache-retired")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        try? FileManager.default.removeItem(at: directory.appendingPathComponent("index-cache.json"))
        FileManager.default.createFile(atPath: marker.path, contents: nil)
    }

    /// Graceful drain window for local agents during quit (overridden in tests).
    var quitDrainTimeout: TimeInterval = 3.0
    /// How long a quit waits for the engines and their sources to stop
    /// before replying anyway: a stuck host must never make Temple
    /// unquittable. Hitting it is logged.
    var engineShutdownTimeout: TimeInterval = 2
    /// Told once a quit starts draining (the working icon, ADR-057).
    var quitStarted: (() -> Void)?

    /// Chrome-style "Hold ⌘Q to Quit" confirmation and live drain progress HUD.
    public enum QuitHUDState: Equatable {
        /// Brief reminder shown when the user taps and releases ⌘Q early.
        case hint
        /// User is actively holding ⌘Q; the bar fills over `duration`.
        case holding(startedAt: Date, duration: TimeInterval)
        /// Quit is underway and Temple is stopping agents / saving sessions.
        case quitting(detail: String)
    }

    @Published public private(set) var quitHUD: QuitHUDState?

    /// How long ⌘Q must be held before triggering termination (overridden in tests).
    var quitHoldDuration: TimeInterval = 0.85
    /// How long the "Hold ⌘Q to Quit" reminder lingers after an early tap-release.
    var quitHintDuration: TimeInterval = 0.75
    /// Footer gear Settings/Shortcuts/About popover visibility. Exposed on the
    /// model so `KeyCatcher` does not route arrows/Return to the sidebar behind it.
    @Published public var footerMenuPresented = false
    /// Upper bound on waiting for a still-held ⌘Q key to be released after
    /// drain finishes (prevents stray ⌘Q repeats from quitting the app behind
    /// Temple while ensuring a missed key-up can never stall quit).
    var quitKeyReleaseTimeout: TimeInterval = 1.5
    /// True while the user is still physically holding ⌘Q from a Hold-to-Quit
    /// gesture, including across the transition into `.quitting`.
    public private(set) var quitKeyPhysicallyHeld = false
    private var quitKeyCode: UInt16?
    /// Live hardware check for whether both Command and the initiating Q key
    /// are still physically down (guards against missed keyUp during menu/drag
    /// tracking and tracks release across modal alerts; overridden in tests).
    var isQuitChordPhysicallyDown: (_ keyCode: UInt16) -> Bool = { keyCode in
        NSEvent.modifierFlags.contains(.command)
            && CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(keyCode))
    }
    /// Quit action invoked once the ⌘Q hold completes (overridden in tests).
    /// Must NEVER run inside a Swift `MainActor` `Task` OR a `DispatchQueue.main`
    /// block: `NSApp.terminate` blocks synchronously in a nested CFRunLoop
    /// waiting for `reply(toApplicationShouldTerminate:)`, which starves both
    /// `DispatchQueue.main` and `MainActor` Tasks (including `drainAll`) and
    /// deadlocks quit. Firing directly from a `RunLoop.main` `Timer` keeps
    /// both executors completely free during the nested RunLoop.
    var triggerQuit: () -> Void = { NSApplication.shared.terminate(nil) }

    private var quitHoldTimer: Timer?
    private var quitHintTimer: Timer?

    public var isHoldingToQuit: Bool {
        if case .holding = quitHUD { return true }
        return false
    }

    public var isQuittingHUD: Bool {
        if case .quitting = quitHUD { return true }
        return false
    }

    /// Start the Chrome-style Hold ⌘Q countdown on initial keyDown.
    public func beginHoldToQuit(keyCode: UInt16? = nil) {
        guard !isQuittingHUD, !isHoldingToQuit else { return }
        quitKeyPhysicallyHeld = true
        quitKeyCode = keyCode
        quitHintTimer?.invalidate()
        quitHintTimer = nil
        quitHoldTimer?.invalidate()
        let duration = max(0, quitHoldDuration)
        quitHUD = .holding(startedAt: Date(), duration: duration)
        // Scheduled as a RunLoop.main Timer (NOT a MainActor Task or
        // DispatchQueue.main block) so neither serial executor is occupied
        // when `NSApp.terminate` spins its nested RunLoop waiting for drain.
        let timer = Timer(timeInterval: duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.completeHoldToQuit()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        quitHoldTimer = timer
    }

    /// User released Q or ⌘: clear the physical-hold flag (unblocking exit if
    /// drain already finished), and if still in the countdown, cancel
    /// termination and leave the "Hold ⌘Q to Quit" hint briefly.
    public func releaseHoldToQuit() {
        quitKeyPhysicallyHeld = false
        quitKeyCode = nil
        guard isHoldingToQuit else { return }
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        quitHUD = .hint
        let hintDuration = max(0, quitHintDuration)
        quitHintTimer?.invalidate()
        let timer = Timer(timeInterval: hintDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.quitHUD == .hint else { return }
                self.quitHUD = nil
                self.quitHintTimer = nil
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        quitHintTimer = timer
    }

    /// Dismiss the hold/hint HUD immediately (Esc or app resignation). Never
    /// clears an active `.quitting` drain indicator.
    public func cancelQuitHUD() {
        quitKeyPhysicallyHeld = false
        quitKeyCode = nil
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        quitHintTimer?.invalidate()
        quitHintTimer = nil
        if !isQuittingHUD {
            quitHUD = nil
        }
    }

    /// Clear the visual hold HUD before presenting the modal "agent is still
    /// working" alert, preserving physical ⌘Q tracking in case the user is
    /// still holding it when they confirm Quit.
    public func dismissQuitHUDForAlert() {
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        quitHintTimer?.invalidate()
        quitHintTimer = nil
        if !isQuittingHUD {
            quitHUD = nil
        }
    }

    private func isQuitChordStillHeld() -> Bool {
        guard quitKeyPhysicallyHeld else { return false }
        if let code = quitKeyCode, !isQuitChordPhysicallyDown(code) {
            quitKeyPhysicallyHeld = false
            quitKeyCode = nil
            return false
        }
        return true
    }

    /// Dev-only snapshot helper (`TEMPLE_SNAPSHOT_PRESENT=quit-hold|quit-draining`).
    func setQuitHUDForSnapshot(_ state: QuitHUDState) {
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        quitHintTimer?.invalidate()
        quitHintTimer = nil
        quitHUD = state
    }

    private func completeHoldToQuit() {
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        guard isHoldingToQuit else { return }
        // Guard against a missed key-up during menu/window-drag tracking: if
        // either ⌘ or Q is already physically up, cancel instead of quitting.
        guard isQuitChordStillHeld() else {
            quitHUD = nil
            return
        }
        triggerQuit()
        // If termination was cancelled (e.g. alert dismissed) without entering
        // drainForQuit, drop any lingering hold state.
        if isHoldingToQuit {
            quitHUD = nil
        }
    }

    /// App-quit drain (ADR-010) → returns true once all surfaces are down.
    /// `completion` (the reply to AppKit) always comes asynchronously, after
    /// the engines and their sources have stopped (or the timeout passed),
    /// so nothing of theirs is running into `exit()`.
    public func drainForQuit(completion: @escaping () -> Void) {
        quitHoldTimer?.invalidate()
        quitHoldTimer = nil
        quitHintTimer?.invalidate()
        quitHintTimer = nil
        // The command line is answered no more: what it could change is
        // being frozen for the next launch.
        controlServer?.stop()
        // A sweep still coalescing is dropped; the next launch redoes it.
        pendingArchiveSweep?()
        pendingArchiveSweep = nil
        // The last title an agent gave itself may still be coalescing.
        overlay.flushPendingTitles()
        overlay.flushPendingTouches()
        board.prepareForQuit()
        // Freeze the open-tab set BEFORE the agents start dying, so their exits
        // can't be mistaken for "the agent finished" and close the tabs we are
        // meant to reopen next launch.
        openSessions.prepareForQuit()
        // Temple's icon stops shimmering: exits no longer reach the tabs.
        quitStarted?()
        // Local agents drain gracefully; agents on hosts detach or are
        // stopped inside the same window (docs/designs/remote-ssh.md
        // section 5). The engine barrier below is unchanged; the remote
        // store's writes happen as each stop completes, so none waits on it.
        let plan = openSessions.quitDrainPlan()
        let runningLocal = plan.graceful.filter {
            if case .running = $0.processState { return true }
            return false
        }.count
        let remoteStops = openSessions.remoteTabs.operations.stopsOutstanding
        let initialDetail: String
        if runningLocal > 0 {
            initialDetail = runningLocal == 1 ? "Stopping 1 agent…" : "Stopping \(runningLocal) agents…"
        } else if remoteStops > 0 {
            initialDetail = "Stopping remote sessions…"
        } else {
            initialDetail = "Saving sessions…"
        }
        quitHUD = .quitting(detail: initialDetail)
        SessionRuntimeController(gracefulTimeout: quitDrainTimeout)
            .drainAll(graceful: plan.graceful, detach: plan.detach,
                      remote: openSessions.remoteTabs.operations) { [self] in
            quitHUD = .quitting(detail: "Saving sessions…")
            // Final barrier for writes queued while the processes drained.
            overlay.flushPendingTitles()
            overlay.flushPendingTouches()
            // No engine snapshot is applied after this call; the engines
            // and their sources then stop, and the reply waits for them.
            engineSet.stopListening()
            let timeout = engineShutdownTimeout
            Task { @MainActor [self] in
                // The remote store's writes (stop outcomes, left-running
                // flags) share the engines' deadline and never extend it.
                let deadline = Date().addingTimeInterval(timeout)
                async let enginesStopped = self.engineSet.shutDown(timeout: timeout)
                async let remoteWritten = self.openSessions.remoteTabs.operations.waitForAll(until: deadline)
                if await !enginesStopped {
                    TempleUILog.lifecycle.error("quit: the engines did not stop within \(timeout, privacy: .public) s; quitting anyway")
                }
                if await !remoteWritten {
                    TempleUILog.lifecycle.error("quit: remote operations were still writing at the deadline; quitting anyway")
                }
                // Nothing from the stopped engines is written after this.
                self.overlay.applyFacts([:])
                // If the user is still physically holding ⌘Q from Hold-to-Quit,
                // wait briefly for them to lift ⌘ or Q before exiting so macOS
                // does not deliver ⌘Q key-repeats to the app behind Temple.
                if self.isQuitChordStillHeld() {
                    self.quitHUD = .quitting(detail: "Release ⌘Q")
                    let releaseDeadline = Date().addingTimeInterval(self.quitKeyReleaseTimeout)
                    while self.isQuitChordStillHeld() && Date() < releaseDeadline {
                        try? await Task.sleep(nanoseconds: 25_000_000)
                    }
                }
                completion()
            }
        }
    }

    // MARK: Theme (U10)

    /// Resolve the effective light/dark scheme (System → the live macOS value).
    public func resolvedScheme() -> TerminalAppearance.ColorScheme {
        switch effectiveTheme {
        case .light: return .light
        case .dark: return .dark
        case .system:
            // When `NSApp.appearance` still holds a previous Light/Dark
            // override (e.g. a view re-rendering before `applyAppearance()`
            // clears it), `NSApp.effectiveAppearance` reflects that stale
            // override rather than macOS's actual theme — check the system
            // default directly in that case.
            if NSApplication.shared.appearance != nil {
                return UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark" ? .dark : .light
            }
            let name = NSApplication.shared.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            return name == .darkAqua ? .dark : .light
        }
    }

    /// Concrete SwiftUI color scheme (`.light` or `.dark`, never `nil`).
    /// Passing `nil` to `.preferredColorScheme` on macOS does not clear a
    /// prior `.light`/`.dark` override on the hosting window, leaving views
    /// stuck in the old theme until the window loses and regains focus.
    public var resolvedColorScheme: ColorScheme {
        resolvedScheme() == .dark ? .dark : .light
    }

    public func currentAppearance() -> TerminalAppearance {
        settings.appearance(scheme: resolvedScheme())
    }

    /// The theme in force: the user's setting, unless a dev-only snapshot run
    /// forces one. `TEMPLE_SNAPSHOT_APPEARANCE=dark|light` is read once and
    /// never persisted — the setting would write the settings domain. Every appearance path resolves through here, so the
    /// override cannot be undone by the next `applyAppearance()` or by
    /// RootView's `preferredColorScheme`, both of which read the setting.
    public var effectiveTheme: ThemePreference { Self.forcedTheme ?? settings.theme }

    static let forcedTheme: ThemePreference? = {
        let env = ProcessInfo.processInfo.environment
        guard env["TEMPLE_SNAPSHOT_DIR"] != nil else { return nil }
        switch env["TEMPLE_SNAPSHOT_APPEARANCE"] {
        case "dark": return .dark
        case "light": return .light
        default: return nil
        }
    }()

    /// Push the theme to AppKit chrome + every open terminal surface.
    public func applyAppearance() {
        let target = effectiveTheme.nsAppearance
        NSApplication.shared.appearance = target
        // Clear or update every window's explicit NSAppearance so SwiftUI's
        // prior `.preferredColorScheme` stamp cannot stick when returning to
        // `.system`, and trigger an immediate redraw of titlebar + split chrome.
        for window in NSApplication.shared.windows {
            window.appearance = target
            window.contentView?.superview?.needsDisplay = true
            window.viewsNeedDisplay = true
        }
        let appearance = currentAppearance()
        for surface in openSessions.allSurfaces {
            surface.apply(appearance)
        }
    }

    public func transcriptURL(for id: SessionKey) -> URL? {
        presentedByID[id]?.transcript?.localURL
    }

    public func resumeArgv(for tab: SessionTab) -> [String] {
        guard let key = tab.sessionKey else { return [] }
        if let row = presentedByID[key] { return SessionLauncher.resumeArgv(row) }
        return tab.agent.resumeArgv(sessionID: key.id)
    }

    // MARK: Opening by id (palette / notifications)

    public func openSession(_ key: SessionKey) {
        if let row = presentedByID[key] {
            openSessions.openSession(row)
            return
        }
        let engine = engineSet.engine(for: key.host)
        if let tab = openSessions.sessionTab(for: key) {
            if let engine { Task { await engine.requestResolution(key.id) } }
            openSessions.activate(tab)
            return
        }
        if overlay.isTempleSession(key), let engine { Task { await engine.requestResolution(key.id) } }
    }

    /// A notification's click. One posted by an older build names only the
    /// id: it opens the session only when exactly one host has that id, in
    /// a row or a tab, and otherwise does nothing rather than guess.
    func activateNotified(_ sessionID: String, host: HostID?) {
        if let host { openSession(SessionKey(id: sessionID, host: host)); return }
        let hosts = Set(overlay.rows.keys.filter { $0.id == sessionID }.map(\.host))
            .union(openSessions.tabs.compactMap(\.sessionKey).filter { $0.id == sessionID }.map(\.host))
        guard hosts.count == 1, let only = hosts.first else {
            TempleUILog.notifications.notice("notification for \(sessionID, privacy: .public) not opened: \(hosts.count, privacy: .public) hosts have it")
            return
        }
        openSession(SessionKey(id: sessionID, host: only))
    }

    /// Catalog actions prefer durable row facts when the session is a member.
    public func resumeArgv(for session: TranscriptSummary) -> [String] {
        if let row = presentedByID[SessionKey(id: session.id, host: session.locator.host)] {
            return SessionLauncher.resumeArgv(row)
        }
        return session.agent.resumeArgv(sessionID: session.id)
    }

    /// The project the launcher should default to (last active, else first indexed).
    public var launcherDefaultProjectKey: ProjectKey? {
        openSessions.activeProjectKey
            ?? visibleRowProjects.first?.key
    }

    // MARK: Sidebar data (U1)

    public func displayTitle(_ session: Session) -> String {
        if session.state.customName == nil, session.ownTitle == nil, let hint = titleHints[session.id],
           session.agent?.isPlaceholderTitle(hint, directory: session.directory) != true { return hint }
        return session.displayTitle
    }
    public func resumeArgv(for session: Session) -> [String] { SessionLauncher.resumeArgv(session) }

    public func displayTitle(_ session: TranscriptSummary) -> String {
        overlay.displayTitle(for: session)
    }

    /// A tab's display title everywhere chrome shows one (chips, ⌃⇥ switcher):
    /// the user's custom name wins; provisional tabs say they are starting.
    /// A session on a host that ended before Temple learned its id says it
    /// ended; one typed into while Temple asks which session it is shows its
    /// title plain, since the tab's band carries that question.
    public func tabDisplayTitle(_ tab: SessionTab) -> String {
        if let utility = tab.kind.utilityTitle { return utility }
        let title = sessionTabTitle(tab)
        if tab.remote?.phase == .endedPending { return "\(title) (ended)" }
        if tab.remote != nil, tab.inputSubmitted { return title }
        // An Antigravity tab stays provisional until its first prompt (its
        // conversation does not exist before), while the agent is ready.
        return tab.isProvisional && tab.agent != .antigravity ? "\(title) (starting…)" : title
    }

    public func projectName(_ key: ProjectKey) -> String { key.displayName }

    public func projectName(_ path: String) -> String {
        path.isEmpty ? "—" : (path as NSString).lastPathComponent
    }

    /// Projects for the sidebar (in-memory search over the cached non-noise
    /// set), sessions in the launch-frozen order — not live recency.
    public var displayProjects: [SessionRowProject] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        let projects = sidebarProjects(matching: q)
        // Grouped again with the hints in, so a pending project on a host
        // joins its host's group instead of opening a second one on top.
        return q.isEmpty ? grouped(withLaunchFolderHints(projects)) : projects
    }

    /// A session started on a host has its project heading at once, from
    /// the folder its tab was given (what the user typed), until its pane
    /// reports the folder it entered: a display hint only. Nothing here is
    /// written to the row or any store; the pane's folder still wins, is
    /// what the tab moves to and what the row records, and only then is
    /// the project a real one. A pending Codex tab (no row yet) gets the
    /// heading alone; a row with no folder yet is shown under it. Hints sit
    /// on top, as a new session does, and are not in the project order
    /// (`orderedVisibleProjectKeys`), so no drag or Move can persist one.
    private func withLaunchFolderHints(_ projects: [SessionRowProject]) -> [SessionRowProject] {
        var placed = projects
        var hints: [SessionRowProject] = []
        for tab in openSessions.tabs where tab.kind == .session && tab.remote != nil && !tab.projectPath.isEmpty {
            let row = tab.sessionKey.flatMap { presentedByID[$0] }
            if let row, row.project != nil || row.state.archived { continue }
            let key = tab.projectKey
            if let index = placed.firstIndex(where: { $0.key == key }) {
                if let row, !placed[index].sessions.contains(where: { $0.id == row.id }) {
                    placed[index] = SessionRowProject(key: key, sessions: [row] + placed[index].sessions)
                }
            } else if let index = hints.firstIndex(where: { $0.key == key }) {
                if let row, !hints[index].sessions.contains(where: { $0.id == row.id }) {
                    hints[index] = SessionRowProject(key: key, sessions: [row] + hints[index].sessions)
                }
            } else {
                hints.append(SessionRowProject(key: key, sessions: row.map { [$0] } ?? []))
            }
        }
        return hints + placed
    }

    /// Each project's sessions: its open group first (in tab order), then the
    /// rest by activity. With Open Only and no search, only the open group.
    /// `includeClosed`: Open Only does not apply (a session drag's own
    /// list, which a search can show closed rows from).
    private func sidebarProjects(matching q: String, includeClosed: Bool = false) -> [SessionRowProject] {
        let projects = sidebarRanksFrozen ? rowProjects : visibleRowProjects
        let group = sidebarOpenGroup()
        let openOnly = q.isEmpty && sidebarOptions.openOnly && !includeClosed
        let filtered: [SessionRowProject] = projects.compactMap { project in
            guard !overlay.isProjectArchived(project.key) else { return nil }
            let ordered = sidebarRanksFrozen
                ? (frozenSessionOrder[project.key] ?? []).compactMap { presentedByID[$0] }.filter { $0.project == project.key }
                : project.sessions
            let rows = ordered.filter { !$0.state.archived && (q.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(q)) }
            // Open sessions first, in the session sort as the closed ones
            // are: the sidebar's order is its own, not the tab strip's
            // (owner, round 3).
            let open = sortedRest(rows.filter { group.isOpen($0.id) }, in: project.key)
            let rest = openOnly ? [] : sortedRest(rows.filter { !group.isOpen($0.id) }, in: project.key)
            let shown = open + rest
            return shown.isEmpty ? nil : SessionRowProject(key: project.key, sessions: shown)
        }
        return grouped(sorted(filtered))
    }

    /// Projects in the View Options' sort.
    private func sorted(_ projects: [SessionRowProject]) -> [SessionRowProject] {
        switch sidebarOptions.sort {
        case .custom:
            return orderedRowProjects(projects)
        case .recentActivity:
            guard sidebarRanksFrozen else { return projects }
            let byKey = Dictionary(uniqueKeysWithValues: projects.map { ($0.key, $0) })
            let held = frozenProjectOrder.compactMap { byKey[$0] }
            // Every project is placed by the build that brought it; one that
            // somehow wasn't still shows, after the held ones.
            let placed = Set(held.map(\.key))
            return held + projects.filter { !placed.contains($0.key) }
        case .name:
            return projects.sorted { lhs, rhs in
                let order = lhs.key.name.localizedStandardCompare(rhs.key.name)
                if order != .orderedSame { return order == .orderedAscending }
                return Self.machineOrder(lhs.key.host, rhs.key.host)
            }
        }
    }

    /// Grouped by machine: this Mac's projects first, then each host's by
    /// name, each block in the sort's order.
    private func grouped(_ projects: [SessionRowProject]) -> [SessionRowProject] {
        guard sidebarOptions.grouping == .machine else { return projects }
        let hosts = projects.map(\.key.host).reduce(into: [HostID]()) { if !$0.contains($1) { $0.append($1) } }
        return hosts.sorted(by: Self.machineOrder).flatMap { host in projects.filter { $0.key.host == host } }
    }

    static func machineOrder(_ lhs: HostID, _ rhs: HostID) -> Bool {
        if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
        return lhs.rawValue.localizedStandardCompare(rhs.rawValue) == .orderedAscending
    }

    /// The sidebar's project order ignoring the search field — what the Move
    /// items in a project's context menu act on. Reordering while a search
    /// hides half the rail must not persist an order derived from that
    /// half-list.
    /// Every project in the order the sidebar has it now (its sort, and held
    /// while the pointer is over it), with those Open Only leaves out.
    /// Computed without sorting every project's sessions: callers (Board) only
    /// need the project order.
    var sidebarProjectOrder: [ProjectKey] {
        let projects = sidebarRanksFrozen ? rowProjects : visibleRowProjects
        let active = projects.filter { project in
            guard !overlay.isProjectArchived(project.key) else { return false }
            if sidebarRanksFrozen {
                return (frozenSessionOrder[project.key] ?? []).contains { id in
                    guard let row = presentedByID[id], row.project == project.key else { return false }
                    return !row.state.archived
                }
            }
            return project.sessions.contains { !$0.state.archived }
        }
        return grouped(sorted(active)).map(\.key)
    }

    public var orderedVisibleProjectKeys: [ProjectKey] { sidebarProjects(matching: "").map(\.key) }

    /// The project header being dragged, from grab to drop. Drop targets read
    /// it to refuse a project dropped onto itself; the header in hand dims.
    @Published public private(set) var draggedProjectKey: ProjectKey?
    private var projectDragWatch: Timer?

    /// A header drag begins. SwiftUI's drop delegates report enters, moves and
    /// drops — but nothing for a drag that ENDS elsewhere: released over the
    /// terminal, or cancelled with Escape. Left alone, the insertion line and
    /// the "a drag is in flight" flag outlive the drag. So the drag is watched
    /// from the source side: the button coming up, wherever that happens, ends
    /// it. Common modes, because AppKit runs a drag in the event-tracking mode.
    public func beginProjectDrag(_ key: ProjectKey) {
        endProjectDrag()
        draggedProjectKey = key
        let watch = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, NSEvent.pressedMouseButtons == 0 else { return }
                self.endProjectDrag()
            }
        }
        RunLoop.main.add(watch, forMode: .common)
        projectDragWatch = watch
    }

    /// Drop landed, drag cancelled, or button released off any target: all
    /// three come here, so no state can survive the gesture.
    public func endProjectDrag() {
        projectDragWatch?.invalidate()
        projectDragWatch = nil
        draggedProjectKey = nil
        projectDropOwner = nil
        if projectDropSlot != nil { projectDropSlot = nil }
        if sidebarRefreshPending, !sidebarPointerInside { refreshSidebarOrder() }
    }

    /// Where the dragged project would land if released now — ONE slot for the
    /// whole rail, not a flag per project. Per-row state left lines behind: a
    /// row that never got its exit callback (rows re-created under the pointer
    /// as the drop reorders them) kept drawing its line after the drop.
    public struct ProjectDropSlot: Equatable {
        public let key: ProjectKey
        public var path: String { key.path }
        public let edge: Edge
        public init(key: ProjectKey, edge: Edge) { self.key = key; self.edge = edge }
    }
    @Published public var projectDropSlot: ProjectDropSlot?
    /// Which drop target row last wrote the slot. Every row of a project shares
    /// the project's path, and a row's exit callback can arrive AFTER the next
    /// row's enter — so exits clear the slot only if they still own it.
    public var projectDropOwner: String?

    /// Drop on a project's header: the dragged project lands just above it.
    public func moveProject(_ key: ProjectKey, before target: ProjectKey) { place(key) { $0.firstIndex(of: target) } }
    public func moveProject(_ key: ProjectKey, after target: ProjectKey) { place(key) { $0.firstIndex(of: target).map { $0 + 1 } } }
    private func place(_ key: ProjectKey, slot: ([ProjectKey]) -> Int?) {
        // The screen's order, folded projects after each block's shown ones:
        // a drop is read against what the person sees. The sort's own order
        // put folded projects between shown ones, so a drop on a visible
        // project could be a no-op, or move a hidden one into view.
        // Closed projects too: a search lists them under Open Only, and a
        // drop on one must find it.
        var keys = sidebarBlocks(sidebarProjects(matching: "", includeClosed: true))
            .flatMap { $0.shown + $0.folded }.map(\.key)
        guard let from = keys.firstIndex(of: key) else { return }
        keys.remove(at: from)
        guard let to = slot(keys), to != from else { return }
        keys.insert(key, at: to)
        overlay.setProjectKeyOrder(Self.merge(visibleOrder: keys, into: overlay.projectKeyOrder))
        // A project put somewhere by hand is a custom order, whatever the
        // sort was: what was on screen becomes the order, the move applied.
        setSidebarSort(.custom)
    }

    /// Persist the WHOLE visible list — a move is a statement about where this
    /// project sits relative to all the others, and leaving half of them
    /// unplaced would let the frozen order pull them back past it — but never
    /// at the expense of projects the user can't see right now. An archived
    /// project keeps the slot it was placed in: the visible paths
    /// are rewritten in their new order through the slots they already hold,
    /// hidden paths stay where they are, and visible paths placed for the first
    /// time go on the end. Otherwise archiving a project and moving any other
    /// would silently un-place it, and it would come back "new", on top.
    static func merge<Key: Hashable>(visibleOrder: [Key], into stored: [Key]) -> [Key] {
        let visible = Set(visibleOrder)
        var next = visibleOrder.makeIterator()
        var merged = stored.map { visible.contains($0) ? next.next()! : $0 }
        while let remaining = next.next() { merged.append(remaining) }
        return merged
    }

    /// Projects rendered in the collapsed sidebar. Search bypasses the cap, and
    /// an active project outside it is appended so an opened session stays visible.
    public var cappedDisplayProjects: [SessionRowProject] { capped(displayProjects) }

    /// Cap applied to an already-computed `displayProjects` — the sidebar body
    /// computes that list ONCE and derives everything from it, because each
    /// `displayProjects` access refilters and resorts every session and view
    /// bodies re-evaluate on every publish.
    public func capped(_ all: [SessionRowProject]) -> [SessionRowProject] {
        guard searchText.trimmingCharacters(in: .whitespaces).isEmpty else {
            return all
        }
        // Which projects show, not their order (the sort keeps that): every
        // project with a session open, then closed ones up to `projectCap`
        // (owner, 2026-11-29). A fixed count over the whole list hid
        // projects held open in tabs behind "N more" while a project idle
        // for a week showed, and under Name it kept the alphabet's first.
        // "Open" is the sidebar's own open group, held still under the
        // pointer, so closing a tab from the sidebar doesn't pull its
        // project out from under it.
        // A tab whose agent has not reported a session yet (a new Codex tab
        // has no row) makes its project open too. Only those: a tab with a
        // session goes through the held open group, so opening one doesn't
        // move projects under the pointer.
        var kept = alwaysShown(all)
        // Closed projects fill in recency, except under Custom, where the
        // person's own order is the priority: a project dragged to the top
        // is one they expect to see. Recent Activity's list order is recency;
        // Name ranks by the same held order, so the two sorts pick the same
        // projects and neither changes them under the pointer.
        let fill: [SessionRowProject]
        if sidebarOptions.sort == .name {
            let rank = Dictionary(uniqueKeysWithValues: recencyOrder(all).enumerated().map { ($1, $0) })
            fill = all.sorted { rank[$0.key, default: .max] < rank[$1.key, default: .max] }
        } else {
            fill = all
        }
        // Grouped by machine, each machine fills on its own: one count over
        // the whole list kept this Mac's projects, which come first, and
        // cut every host's, heading and all.
        let byMachine = sidebarOptions.grouping == .machine
        var counts: [HostID?: Int] = [:]
        for project in all where kept.contains(project.key) {
            counts[byMachine ? project.key.host : nil, default: 0] += 1
        }
        // Only a project with something recent fills, except under Custom.
        // A quiet one shown to make up the count was a heading over a lone
        // "Show N older" (owner, 2026-12-03: "what's the point?"); it waits
        // behind "N more projects" with the rest. Under Custom the person
        // placed it, so their order still decides. Recent is the held
        // reading, so nothing leaves under the pointer.
        let quietFills = sidebarOptions.sort == .custom
        for project in fill where !kept.contains(project.key) {
            let bucket: HostID? = byMachine ? project.key.host : nil
            // The count first: a full machine scans no sessions.
            if counts[bucket, default: 0] < Self.projectCap,
               quietFills || project.sessions.contains(where: inSidebarRecent) {
                kept.insert(project.key)
                counts[bucket, default: 0] += 1
            }
        }
        // In the list's own order: the sort decides where each one sits.
        return all.filter { kept.contains($0.key) }
    }

    /// The projects the cap never folds: those with a session open (the
    /// held open group), with a tab whose agent has no session yet, and the
    /// active one.
    private func alwaysShown(_ all: [SessionRowProject]) -> Set<ProjectKey> {
        let group = sidebarOpenGroup()
        var kept = Set(all.filter { $0.sessions.contains { group.isOpen($0.id) } }.map(\.key))
        kept.formUnion(openSessions.tabs.filter { $0.kind == .session && $0.sessionKey == nil }.map(\.projectKey))
        if let activeKey = openSessions.activeProjectKey { kept.insert(activeKey) }
        return kept
    }

    /// Whether the sidebar would show `key` where a drop at `edge` of
    /// `target` puts it, so a drag shows a line only where the project will
    /// land (Mentes 9cd57d57). Two places it can't: among a block's folded
    /// projects, for one the cap always shows (an open project dropped
    /// there was shown above them again), and in another machine's block,
    /// which grouping by machine puts it straight back out of.
    public func projectDropHolds(_ key: ProjectKey, at edge: Edge, of target: ProjectKey) -> Bool {
        guard key != target else { return false }
        let all = displayProjects
        let blocks = sidebarBlocks(all)
        guard let block = blocks.first(where: { ($0.shown + $0.folded).contains { $0.key == target } }) else { return false }
        guard (block.shown + block.folded).contains(where: { $0.key == key }) else { return false }
        guard let index = block.folded.firstIndex(where: { $0.key == target }) else { return true }
        // Before the first folded project is after the last shown one.
        let amongFolded = edge == .bottom || index > 0
        return !(amongFolded && alwaysShown(all).contains(key))
    }

    /// The sidebar's project list as blocks: one per machine when grouped
    /// by machine and any project is on a host, else one. Each block lists
    /// the projects `capped` keeps, then the ones it folds away, each part
    /// in the sort's order. Expanding a block shows its folded projects
    /// after its shown ones, under its own fold row, so nothing already on
    /// screen moves (owner, 2026-11-29): inserted in sort order, they
    /// pushed down every project below the first one, since open projects
    /// always show and the folded ones are no longer the list's tail.
    public func sidebarBlocks(_ all: [SessionRowProject]) -> [SidebarProjectBlock] {
        let kept = Set(capped(all).map(\.key))
        let byMachine = sidebarOptions.grouping == .machine && all.contains { !$0.key.host.isLocal }
        var blocks: [SidebarProjectBlock] = []
        for project in all {
            let host: HostID? = byMachine ? project.key.host : nil
            if blocks.last?.host != host || blocks.isEmpty {
                blocks.append(SidebarProjectBlock(host: host, shown: [], folded: []))
            }
            if kept.contains(project.key) {
                blocks[blocks.count - 1].shown.append(project)
            } else {
                blocks[blocks.count - 1].folded.append(project)
            }
        }
        return blocks
    }

    /// Projects most recent first: the held order while the sidebar's ranks
    /// are held (the order Recent Activity lists), else by activity.
    private func recencyOrder(_ projects: [SessionRowProject]) -> [ProjectKey] {
        guard sidebarRanksFrozen else { return projects.sorted(by: SessionRowProject.moreRecent).map(\.key) }
        let present = Set(projects.map(\.key))
        let held = frozenProjectOrder.filter(present.contains)
        let placed = Set(held)
        return held + projects.sorted(by: SessionRowProject.moreRecent).map(\.key).filter { !placed.contains($0) }
    }

    /// Number of projects hidden by the default cap; search always reports zero.
    public var hiddenProjectsCount: Int { hiddenCount(displayProjects) }

    public func hiddenCount(_ all: [SessionRowProject]) -> Int {
        guard searchText.trimmingCharacters(in: .whitespaces).isEmpty else { return 0 }
        return all.count - capped(all).count
    }

    /// Pinned section: user-pinned sessions, search filtered (pins are in-memory).
    public var pinnedSessions: [Session] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        return visibleRows.filter { $0.project != nil && $0.state.pinned && (q.isEmpty || $0.displayTitle.localizedCaseInsensitiveContains(q)) }
    }

    /// The rows on screen, in the screen's order: Pinned, then each
    /// block's shown projects and, with its fold open, its folded ones; a
    /// folded host, a folded project and the rows past a project's "Show
    /// N older" are skipped, as the sidebar skips them.
    public var highlightableSessions: [Session] {
        let folds = sidebarFolds
        let blocks = sidebarBlocks(displayProjects).filter { block in
            !(block.host.map(folds.collapsedHosts.contains) ?? false)
        }
        let projects = blocks.flatMap { folds.expandedBlocks.contains($0.id) ? $0.shown + $0.folded : $0.shown }
        return pinnedSessions + projects.filter { !folds.collapsedProjects.contains($0.key) }.flatMap { project in
            let rows = sidebarRows(project)
            return rows.open + rows.closed
        }
    }

    /// What a project lists: its open group whole, then (with no search)
    /// the closed sessions active in the last week, in the session sort, up
    /// to six rows in all; each "Show N older" reveals ten more in the same
    /// sort. A search lists every match, six first.
    public func sidebarRows(_ project: SessionRowProject) -> (open: [Session], closed: [Session], hidden: Int) {
        let extra = sidebarFolds.extraRows[project.key] ?? 0
        let limit = SidebarOptions.rowsBeforeShowMore
        let sessions = project.sessions
        let openCount = sessions.prefix { inSidebarOpenGroup($0.id) }.count
        let open = Array(sessions.prefix(openCount))
        let rest = Array(sessions.dropFirst(openCount))
        if !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
            let shown = Array(sessions.prefix(limit + extra))
            let closed = Array(shown.dropFirst(min(openCount, shown.count)))
            return (Array(shown.prefix(openCount)), closed, sessions.count - shown.count)
        }
        let recent = rest.filter { inSidebarRecent($0) }
        let base = Array(recent.prefix(max(0, limit - openCount)))
        let listed = Set(base.map(\.id))
        let more = rest.filter { !listed.contains($0.id) }.prefix(extra)
        // In the sort's order, whichever of them are listed.
        let shownIDs = listed.union(more.map(\.id))
        let closed = rest.filter { shownIDs.contains($0.id) }
        return (open, closed, rest.count - closed.count)
    }

    public func moveHighlight(by delta: Int) {
        let list = highlightableSessions
        guard !list.isEmpty else { return }
        if let current = highlightedID, let idx = list.firstIndex(where: { $0.id == current }) {
            let next = max(0, min(list.count - 1, idx + delta))
            highlightedID = list[next].id
        } else {
            highlightedID = delta >= 0 ? list.first?.id : list.last?.id
        }
    }

    /// Enter / double-click: open the highlighted session (UX "Select vs. open").
    public func openHighlighted() {
        guard let id = highlightedID,
              let session = highlightableSessions.first(where: { $0.id == id }) else { return }
        withoutSidebarProjectScroll {
            openSessions.openSession(session)
        }
    }

    // MARK: Command palette (U8)

    /// Empty query = a switcher over the OPEN sessions only, in the order
    /// you visited them, the one on screen first: the order ⌃⇥ walks. An
    /// agent's own activity does not move a session here; it used to, and a
    /// session working in the background then sat above the one you had just
    /// read. Browsing everything on disk is the History tab's job (⌘Y).
    /// Typing searches every Temple session: open matches first, best match
    /// first, equal matches in that same visit order; closed ones after, by
    /// their last activity, the only recency a closed session has.
    public func paletteResults(_ query: String) -> [Session] {
        let rows = visibleRows
        var visitRank: [SessionKey: Int] = [:]
        for tab in openSessions.tabsByRecency where tab.kind == .session {
            if let key = tab.sessionKey, visitRank[key] == nil { visitRank[key] = visitRank.count }
        }
        let open = rows.filter { visitRank[$0.id] != nil }
        let byVisit: (Session, Session) -> Bool = { visitRank[$0.id]! < visitRank[$1.id]! }
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return open.sorted(by: byVisit)
        }
        return SessionRowSearch.rank(open, query: query, ties: byVisit)
            + SessionRowSearch.rank(rows.filter { visitRank[$0.id] == nil }, query: query)
    }

    /// A palette row can open when its tab is already there or its row knows
    /// the agent and folder to resume in.
    public func canOpenFromPalette(_ session: Session) -> Bool {
        openSessions.openTab(for: session.id) != nil || session.canResume
    }

    /// Return on a palette row. A row with no folder cannot be resumed — it
    /// used to close the palette and do nothing — so it goes to History,
    /// narrowed to that one session, where it can be seen and archived.
    public func openPaletteResult(_ session: Session) {
        commandPalettePresented = false
        if let tab = openSessions.mostRecentTab(for: session.id) {
            openSessions.activate(tab)
        } else if session.canResume {
            openSessions.openSession(session)
        } else {
            showInHistory(session.id)
        }
    }

    /// Whether `host` currently has a History page to jump to: always true for
    /// This Mac, and true for a remote host while it is still enabled.
    public func canShowInHistory(host: HostID) -> Bool {
        host.isLocal || history.enabledHosts().contains(host)
    }

    /// History, narrowed to one session: where a row with no folder can be
    /// seen and archived (⌘K's Return on such a row, a folderless chip's
    /// "Show in History"). Filters left from an earlier visit give way —
    /// "Not in Temple", another agent or project would hide the session.
    /// The session's own host's page (ADR-041): the same id on another
    /// host is another session, and is not shown for it.
    public func showInHistory(_ session: SessionKey) {
        guard canShowInHistory(host: session.host) else { return }
        history.cancelPendingCommands()
        history.page = session.host.isLocal ? .thisMac : .host(session.host)
        history.resetFilters()
        history.query = session.id
        openSessions.openHistory()
    }

    // MARK: Archive

    /// Whether the user has ever arranged the sidebar by hand.
    public var hasManualProjectOrder: Bool { !overlay.projectKeyOrder.isEmpty }

    /// Archive from the sidebar is one click with no confirmation, so it must be
    /// one keystroke to take back: ⌘Z through the window's undo manager (Edit ▸
    /// Undo Archive Session), with redo registered as the undo runs. The pin the
    /// archive dropped comes back with the session.
    public func archiveSession(_ id: SessionKey, undoManager: UndoManager?) {
        archiveSessions([id], undoManager: undoManager)
    }

    /// Several at once (History's selection bar) as one undo step, by the
    /// same path. `changed` hears each undo (false) and redo (true).
    public func archiveSessions(_ ids: [SessionKey], undoManager: UndoManager?,
                                changed: @escaping @MainActor (Bool) -> Void = { _ in }) {
        let pinned = Set(ids.filter { overlay.isPinned($0) })
        for id in ids { overlay.setArchived(true, session: id) }
        registerUndo(undoManager, name: ids.count == 1 ? "Archive Session" : "Archive Sessions") { [overlay] in
            for id in ids {
                overlay.setArchived(false, session: id)
                if pinned.contains(id), !overlay.isPinned(id) { overlay.togglePin(id) }
            }
            changed(false)
        } redo: { [overlay] in
            for id in ids { overlay.setArchived(true, session: id) }
            changed(true)
        }
    }

    /// A dead tab whose transcript is gone (the failure header's Archive):
    /// the tab goes first — a row is never archived from under its own tab —
    /// then the row, by the same undoable path the sidebar uses. Undo brings
    /// the row back, not the dead tab.
    /// A chip that cannot open for want of a folder offers Archive in its
    /// header when its session is Temple's: History will not archive a
    /// session with an open tab, so the header's Archive closes the chip
    /// first (`closeAndArchive`).
    public func offersArchiveForUnknownDirectory(_ tab: SessionTab) -> Bool {
        guard tab.launchPreparationError == OpenSessionsModel.unknownDirectoryMessage,
              let key = tab.sessionKey else { return false }
        return overlay.isTempleSession(key)
    }

    public func closeAndArchive(_ tab: SessionTab, undoManager: UndoManager?) {
        guard let key = tab.sessionKey else { return }
        openSessions.closeTab(tab.id)
        archiveSession(key, undoManager: undoManager)
    }

    public func archiveProject(_ key: ProjectKey, undoManager: UndoManager?) {
        overlay.setProjectArchived(true, key: key)
        registerUndo(undoManager, name: "Archive Project") { [overlay] in
            overlay.setProjectArchived(false, key: key)
        } redo: { [overlay] in
            overlay.setProjectArchived(true, key: key)
        }
    }

    /// Restore from History (ADR-031): each session comes back on its own,
    /// including one whose project is archived (the rest of the project stays
    /// away), as one undo step. Undo puts every touched row back exactly as
    /// it was: a Temple archive stays Temple's, with its reason and date, and
    /// a project mask the restore took apart goes back on. `changed` hears
    /// each undo (false) and redo (true).
    /// History hands over the memberships its rows show (id, host,
    /// incarnation); the write restores only those, as Redo does.
    /// Reports what the write did: how many sessions came back, and whether
    /// an undo step was registered for it (none when nothing changed).
    /// `changed` hears each undo and redo with the same report.
    @discardableResult
    public func restoreSessions(_ memberships: [MembershipRef], undoManager: UndoManager?,
                                changed: @escaping @MainActor (RestoreChange) -> Void = { _ in }) -> RestoreReport {
        guard let record = overlay.restore(memberships), !record.isEmpty else { return RestoreReport(restored: 0, undoable: false) }
        let restored = record.restored
        registerRestoreUndo(undoManager, name: restored.count == 1 ? "Restore Session" : "Restore Sessions",
                            memberships: restored, record: record, changed: changed)
        return RestoreReport(restored: restored.count, undoable: undoManager != nil)
    }

    /// What a Restore, or its Redo, actually did.
    public struct RestoreReport: Equatable, Sendable {
        public let restored: Int
        /// This operation put a step on the undo stack.
        public let undoable: Bool
    }

    /// An undo of a Restore, or a redo with what it restored.
    public enum RestoreChange: Equatable, Sendable {
        case undone
        case redone(RestoreReport)
    }

    /// A session's current membership, restored (tools and tests).
    public func restoreSession(_ id: SessionKey, undoManager: UndoManager?) {
        guard let row = overlay.rows[id], let incarnation = row.incarnation else { return }
        restoreSessions([MembershipRef(id: id.id, host: id.host, incarnation: incarnation)], undoManager: undoManager)
    }

    private func registerRestoreUndo(_ undoManager: UndoManager?, name: String, memberships: [MembershipRef],
                                     record: SessionOverlayStore.RestoreRecord,
                                     changed: @escaping @MainActor (RestoreChange) -> Void) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { [weak undoManager] model in
            MainActor.assumeIsolated {
                model.overlay.revert(record)
                changed(.undone)
                guard let undoManager else { return }
                undoManager.registerUndo(withTarget: model) { [weak undoManager] model in
                    MainActor.assumeIsolated {
                        // Redo restores the same memberships, afresh, and records
                        // afresh, so the next undo reverts what this redo found. A
                        // membership that left and joined again since is not the
                        // one restored: it is skipped, and so is its project.
                        guard let again = model.overlay.restore(memberships), !again.isEmpty else {
                            changed(.redone(RestoreReport(restored: 0, undoable: false)))
                            return
                        }
                        model.registerRestoreUndo(undoManager, name: name, memberships: again.restored,
                                                  record: again, changed: changed)
                        changed(.redone(RestoreReport(restored: again.restored.count, undoable: true)))
                    }
                }
                undoManager.setActionName(name)
            }
        }
        undoManager.setActionName(name)
    }

    /// Restore project: the mask comes off, and every session in it that is
    /// not itself archived comes back with it.
    public func restoreProject(_ key: ProjectKey, undoManager: UndoManager?) {
        overlay.setProjectArchived(false, key: key)
        registerUndo(undoManager, name: "Restore Project") { [overlay] in
            overlay.setProjectArchived(true, key: key)
        } redo: { [overlay] in
            overlay.setProjectArchived(false, key: key)
        }
    }

    /// Undo and redo as a pair that re-register each other, so ⌘Z / ⌘⇧Z can
    /// bounce as many times as the user likes.
    private func registerUndo(_ undoManager: UndoManager?, name: String,
                              undo: @escaping @MainActor () -> Void,
                              redo: @escaping @MainActor () -> Void) {
        guard let undoManager else { return }
        // Weak: the manager retains this handler, so a strong capture of the
        // manager here would keep it — and the overlay — alive for good.
        undoManager.registerUndo(withTarget: self) { [weak undoManager] model in
            MainActor.assumeIsolated {
                undo()
                guard let undoManager else { return }
                model.registerUndo(undoManager, name: name, undo: redo, redo: undo)
            }
        }
        undoManager.setActionName(name)
    }

    /// ⌘Y and View ▸ Session History: open the History tab, or focus it if
    /// it is open. A command that names a place goes there, so pressed on
    /// History it changes nothing; ⌃Tab or Esc is the way back. A floating
    /// panel is put away first, as every presenter does: over History, that
    /// is all ⌘Y does. (It used to go back to the previous tab when pressed
    /// on History, a leftover from the overlay it replaced; ADR-028.)
    public func showHistory() {
        putFloatingPanelsAway()
        openSessions.openHistory()
    }

    /// ⌘⇧Y and View ▸ Session History's Archived sibling: History in the
    /// Archived scope, with search, agent and project filters left as they
    /// are (ADR-031). Like ⌘Y it only ever goes there: on History already
    /// showing Archived it changes nothing but a floating panel.
    public func showArchived() {
        putFloatingPanelsAway()
        // The machine's page stays: each page is one machine's (ADR-041).
        if history.scope != .archived {
            history.cancelPendingCommands()
            history.scope = .archived
        }
        openSessions.openHistory()
    }

    /// Every floating panel and switcher, put away. A tab command does this
    /// before it navigates, so nothing is left floating over its page.
    private func putFloatingPanelsAway() {
        commandPalettePresented = false
        newSessionPickerPresented = false
        shortcutsPresented = false
        cancelProjectSwitcher()
        cancelTabSwitcher()
    }

    /// The auto-archive notice's View: History in the Archived scope,
    /// narrowed by the "Archived just now" chip to exactly the notice's
    /// memberships. Filters left from an earlier visit give way. The notice
    /// has done its job and goes: History's chip carries the set from here,
    /// and Restore there is the way back.
    public func viewAutoArchived() {
        guard let notice = autoArchiveNotice else { return }
        autoArchiveNotice = nil
        history.cancelPendingCommands()
        history.page = .thisMac
        history.query = ""
        history.resetFilters()
        history.scope = .archived
        history.justArchivedChip = HistoryModel.JustArchivedChip(memberships: Set(notice.memberships))
        openSessions.openHistory()
    }

    /// A sidebar project header's "Show in History": every session of the
    /// project, archived ones one segment away.
    public func showInHistory(project key: ProjectKey) {
        history.cancelPendingCommands()
        history.page = key.host.isLocal ? .thisMac : .host(key.host)
        history.query = ""
        history.resetFilters()
        history.projectKeyFilter = key
        openSessions.openHistory()
    }

    public func toggleCommandPalette() {
        let presenting = !commandPalettePresented
        commandPalettePresented = presenting
        guard presenting else { return }
        newSessionPickerPresented = false
        shortcutsPresented = false
        cancelProjectSwitcher()
        cancelTabSwitcher()
    }

    /// Which agent the ⌘N picker will launch — published so cycling via ⇥ /
    /// badge click immediately redraws the badge, placeholder, and VoiceOver
    /// label in sync with what Return will launch.
    @Published public private(set) var newSessionPickerAgent: Agent = .claude

    /// ⌘/ — the shortcuts card, exclusive with the other panels like all of
    /// them. Every presenter (key monitor, menu bar, launcher row) must come
    /// through here, or a click can stack two panels.
    public func toggleShortcuts() {
        let presenting = !shortcutsPresented
        shortcutsPresented = presenting
        guard presenting else { return }
        commandPalettePresented = false
        newSessionPickerPresented = false
        cancelProjectSwitcher()
        cancelTabSwitcher()
    }

    /// The agents `host` can run, the default agent first (the row most
    /// clicks want), then the second agent Settings names. Every host runs
    /// every agent Temple knows; whether one is installed there is the
    /// launcher's `availability`.
    public func agents(on host: HostID) -> [Agent] {
        let leading = [settings.defaultAgent, settings.secondAgent]
        return leading + Agent.allCases.filter { !leading.contains($0) }
    }

    /// What ⌘T and ⌥⌘T start in a project on `host`: the first two of
    /// `agents(on:)`. A third agent has no key; it is in the menus.
    public func keyedAgents(on host: HostID) -> (primary: Agent, alternate: Agent) {
        let list = agents(on: host)
        return (list[0], list.count > 1 ? list[1] : list[0])
    }

    /// The key that starts `agent` in a project on `host`, if it has one.
    public func newSessionKey(for agent: Agent, on host: HostID) -> NewSessionKey? {
        let keyed = keyedAgents(on: host)
        if agent == keyed.primary { return .primary }
        return agent == keyed.alternate ? .alternate : nil
    }

    public enum NewSessionKey { case primary, alternate
        public var label: String { self == .primary ? "⌘T" : "⌥⌘T" }
    }

    /// The agent ⌥ asks for in ⌥⌘N, and in ⌥⌘T with no active project: the
    /// second on this Mac.
    public var alternateAgent: Agent { keyedAgents(on: .local).alternate }

    /// Whether a new session may be launched on `host`: its launcher is
    /// registered and tmux (for a remote host) has not been proven unusable.
    public func canStartSession(on host: HostID) -> Bool {
        hostRegistry.entry(for: host) != nil && openSessions.canStartOnHost(host)
    }

    /// The project ⌘T / ⌥⌘T target: the active project when a session project
    /// is active, else on Home the launcher's default project if its host can
    /// start a session. Never falls back while Settings or History is active.
    public var shortcutProjectKey: ProjectKey? {
        if let active = openSessions.activeProjectKey { return active }
        guard openSessions.activeTab == nil, let home = launcherDefaultProjectKey,
              canStartSession(on: home.host) else { return nil }
        return home
    }

    /// What the menu bar's ⌘T and ⌥⌘T items start in the target project.
    public var commandAgents: (primary: Agent, alternate: Agent) {
        keyedAgents(on: shortcutProjectKey?.host ?? .local)
    }

    /// ⌘T — new default-agent session in the active project, or on Home in
    /// Home's default project. If an active project's host refuses launches
    /// (removed host or unusable tmux), keeps the active tab selected without
    /// creating a failed tab.
    public func newSessionDefaultAgentFromShortcut() {
        if let active = openSessions.activeProjectKey {
            guard canStartSession(on: active.host) else {
                TempleUILog.launch.notice("new session refused on \(active.host.rawValue, privacy: .public): host unavailable")
                return
            }
            _ = openSessions.newSessionDefaultAgent(project: active)
            return
        }
        guard openSessions.activeTab == nil, let home = shortcutProjectKey else {
            openSessions.showHome()
            return
        }
        _ = openSessions.newSessionDefaultAgent(project: home)
    }

    /// ⌥⌘T — ⌘T with the other agent: same target resolution and host gate as
    /// ⌘T. With no target project, asks where with the ⌥⌘N picker.
    public func newSessionAlternateAgent() {
        guard !openSessions.isQuitting else { return }
        if let active = openSessions.activeProjectKey {
            guard canStartSession(on: active.host) else {
                TempleUILog.launch.notice("alternate new session refused on \(active.host.rawValue, privacy: .public): host unavailable")
                return
            }
            openSessions.newSession(agent: keyedAgents(on: active.host).alternate, project: active)
            return
        }
        guard openSessions.activeTab == nil, let home = shortcutProjectKey else {
            return toggleNewSessionPicker(alternateAgent: true)
        }
        openSessions.newSession(agent: keyedAgents(on: home.host).alternate, project: home)
    }

    /// ⌘N — pick a project, start a new session in it with the default agent.
    /// ⌥⌘N (`alternateAgent`) — same picker, the OTHER agent: ⌥ is the
    /// "other agent" modifier, as in ⌥⌘T.
    public func toggleNewSessionPicker(alternateAgent: Bool = false) {
        let agent = alternateAgent ? self.alternateAgent : settings.defaultAgent
        // Re-invoking while up: same agent dismisses (a toggle); the other
        // shortcut retargets the open panel instead of blinking it.
        if newSessionPickerPresented, newSessionPickerAgent == agent {
            newSessionPickerPresented = false
            return
        }
        newSessionPickerAgent = agent
        newSessionPickerPresented = true
        commandPalettePresented = false
        shortcutsPresented = false
        cancelProjectSwitcher()
        cancelTabSwitcher()
    }

    /// ⇥ / ⇧⇥ or a click on the agent's mark in the open ⌘N picker: the next
    /// (or previous) agent, in the + menu's order. The panel's own keys while
    /// it has the keyboard, never a global binding (AGENTS.md), and never a
    /// bare ⌥: that composes accented letters in the field.
    public func cycleNewSessionPickerAgent(by delta: Int = 1) {
        guard newSessionPickerPresented else { return }
        let order = agents(on: .local)
        guard order.count > 1 else { return }
        let index = order.firstIndex(of: newSessionPickerAgent) ?? 0
        newSessionPickerAgent = order[(index + delta % order.count + order.count) % order.count]
    }

    /// Projects for the ⌘N picker: every non-noise project in scope, most recent
    /// activity first (live recency, like the palettes); typing filters on
    /// the folder name or any path component.
    public func projectPickerResults(_ query: String) -> [SessionRowProject] {
        let projects = visibleRowProjects
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return projects }
        return projects.filter { $0.path.localizedCaseInsensitiveContains(q) }
    }

    // MARK: ⌘P project switcher

    /// What the switcher walks: the projects you have work open in, most recently
    /// used first — the same set the app switcher shows for running apps.
    public var switchableProjectKeys: [ProjectKey] { openSessions.projectKeysByRecency }

    /// ⌘P pressed. First press opens the switcher already on the PREVIOUS project,
    /// so a tap-and-release bounces between two projects the way ⌘⇥ does; further
    /// presses walk the list while ⌘ stays down. With one project open it
    /// still opens, on that project, as ⌘⇥ does with one app: a shortcut
    /// that did nothing read as broken (owner, 2026-12-14). Releasing there
    /// stays put.
    public func advanceProjectSwitcher(by delta: Int, heldCommand: Bool = true) {
        let projects = switchableProjectKeys
        guard !projects.isEmpty else { return }

        if projectSwitcherPresented {
            let current = projectSwitcherKeySelection.flatMap { projects.firstIndex(of: $0) } ?? 0
            projectSwitcherKeySelection = projects[(current + delta + projects.count) % projects.count]
        } else {
            // Panels are mutually exclusive (same rule as ⌘K/⌘N/⌘/): the
            // HUD must not stack over an open palette.
            commandPalettePresented = false
            newSessionPickerPresented = false
            shortcutsPresented = false
            cancelTabSwitcher()
            deferredLanding = nil
            projectSwitcherPresented = true
            switcherArmedByCommand = heldCommand
            projectSwitcherKeySelection = projects.count == 1
                ? projects[0]
                : projects[delta > 0 ? 1 : projects.count - 1]
        }
    }

    /// The projects the switcher's digits name, in order: the digit is the
    /// tile's position, 0 to 9. Most-recent-first puts the project you are
    /// in on the first tile, so from a session tab 0 is "stay here" (it
    /// works but is not drawn: a digit on where you already are says
    /// nothing) and 1–9 reach the nine projects after it. From Home or a
    /// utility tab the first tile is the last project used, and 0 goes
    /// there, as releasing on that tile does. An eleventh tile on has no digit and is
    /// reached by scrolling and clicking, or by ⌘P (owner, 2026-12-13).
    public var projectSwitcherNumbered: [ProjectKey] {
        Array(switchableProjectKeys.prefix(10))
    }

    /// Whether the switcher draws its digits. Only with three projects or
    /// more besides the one you are in: the switcher opens on tile 1, and
    /// tile 2 is one more tap of P, so in a shorter row a digit is never
    /// quicker than P and is only noise (owner, 2026-12-14). The digits
    /// work either way, and when drawn they are there from the first frame.
    public var projectSwitcherShowsDigits: Bool { switchableProjectKeys.count >= 4 }

    /// A digit pressed while the switcher is up moves the highlight to the
    /// tile with that badge, as P and the arrows move it: letting go of ⌘
    /// lands, so another digit can still change the choice. Landing on the
    /// key itself meant switching while ⌘ was down, which either waited
    /// for the release behind a closed switcher (felt broken, owner
    /// 2026-12-13) or moved focus under a held ⌘. A switcher opened without
    /// ⌘ held has no release to wait for, so there the digit lands. A digit
    /// no tile carries does nothing.
    public func selectProjectSwitcher(number: Int) {
        guard projectSwitcherPresented else { return }
        let numbered = projectSwitcherNumbered
        guard numbered.indices.contains(number) else { return }
        projectSwitcherKeySelection = numbered[number]
        if !switcherArmedByCommand { commitProjectSwitcher() }
    }

    /// ⌘ came back up. Only lands the switcher if ⌘ is what opened it.
    public func commandReleasedForSwitcher() {
        guard projectSwitcherPresented, switcherArmedByCommand else { return }
        commitProjectSwitcher()
    }

    /// Go where the highlight is (⌘ released, Return, or a click on a tile).
    public func commitProjectSwitcher() {
        guard projectSwitcherPresented else { return }
        let selection = projectSwitcherKeySelection
        cancelProjectSwitcher()
        // Landing where you already are only closes the switcher: activating
        // the tab again would focus its terminal and take the keyboard from
        // a Find field you were typing in. Every quick ⌘P with one project
        // open lands here.
        if let active = openSessions.activeTab, active.kind == .session, active.projectKey == selection { return }
        // The project may have closed its last tab while the switcher was up.
        guard let selection, openSessions.openProjectKeys.contains(selection) else { return }
        land(releasing: .command) { [openSessions] in
            guard openSessions.openProjectKeys.contains(selection) else { return }
            openSessions.activateProject(selection)
        }
    }

    // MARK: Landing a switcher (balanced modifier delivery)

    /// A landing parked because the arming modifier was still physically held
    /// at commit time (Return, or a click on a row). Moving focus right then
    /// would send the modifier's eventual release to the DESTINATION surface,
    /// leaving the source terminal holding a press it never sees released —
    /// so the activation waits for the physical release instead.
    private var deferredLanding: (flag: NSEvent.ModifierFlags, land: () -> Void)?

    /// Seam: physical modifier state (tests inject; real code asks AppKit).
    var heldModifiers: () -> NSEvent.ModifierFlags = {
        NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
    }

    private func land(releasing flag: NSEvent.ModifierFlags, _ activate: @escaping () -> Void) {
        if heldModifiers().contains(flag) {
            deferredLanding = (flag, activate)
        } else {
            activate()
        }
    }

    /// Every flagsChanged passes through here (after the release event has
    /// been dispatched): performs a parked landing once its modifier is up.
    public func flagsChangedForDeferredLanding(_ flags: NSEvent.ModifierFlags) {
        guard let deferred = deferredLanding, !flags.contains(deferred.flag) else { return }
        deferredLanding = nil
        deferred.land()
    }

    /// The app deactivated mid-hold: the release will never reach our monitor,
    /// but the user did choose a destination — land it now rather than lose it.
    public func performDeferredLandingNow() {
        guard let deferred = deferredLanding else { return }
        deferredLanding = nil
        deferred.land()
    }

    public func cancelProjectSwitcher() {
        projectSwitcherPresented = false
        projectSwitcherKeySelection = nil
        switcherArmedByCommand = false
    }

    // MARK: ⌃⇥ tab switcher

    /// What the switcher walks: every open tab, most recently visited first.
    public var switchableTabs: [SessionTab] {
        openSessions.tabsByRecency
    }

    /// ⌃⇥ pressed. First press opens the switcher already on the PREVIOUS tab,
    /// so a tap-and-release bounces between two tabs the way ⌘⇥ does; further
    /// presses walk the list while ⌃ stays down.
    public func advanceTabSwitcher(by delta: Int, heldControl: Bool = true) {
        let list = switchableTabs
        // On the home page no tab is active, so list[0] is not "where we
        // are" — it IS the last-visited tab, the bounce target. Anchoring on
        // a live active tab keeps both cases honest: from a tab, slot 0 is
        // the current tab and the walk starts at slot 1; from home, slot 0
        // is the destination — and a single open tab is then enough to go.
        let anchor = openSessions.activeTabID == nil ? 0 : 1
        guard list.count > anchor else { return }

        if tabSwitcherPresented {
            let current = tabSwitcherSelection.flatMap { sel in list.firstIndex { $0.id == sel } } ?? 0
            tabSwitcherSelection = list[(current + delta + list.count) % list.count].id
        } else {
            // Panels are mutually exclusive (same rule as ⌘K/⌘N/⌘/).
            commandPalettePresented = false
            newSessionPickerPresented = false
            shortcutsPresented = false
            cancelProjectSwitcher()
            // A fresh walk supersedes a landing still parked on a held
            // modifier — committing both would activate two tabs in a row.
            deferredLanding = nil
            tabSwitcherPresented = true
            tabSwitcherArmedByControl = heldControl
            // A fresh press opens on the previously visited tab regardless of
            // direction: a quick tap of ⌃⇥ OR ⌃⇧⇥ must bounce between the two
            // most recent tabs (⌃⇧⇥ starting at the list's tail sent a tap to
            // the OLDEST tab, reshuffling recency on every landing). Direction
            // only matters for later presses while ⌃ holds the switcher open —
            // where stepping back onto the current tab and releasing is a
            // deliberate no-op, the ⌘⇥ way of bailing out of a walk.
            tabSwitcherSelection = list[anchor].id
        }
    }

    /// ⌃ came back up. Only lands the switcher if ⌃ is what opened it.
    public func controlReleasedForTabSwitcher() {
        guard tabSwitcherPresented, tabSwitcherArmedByControl else { return }
        commitTabSwitcher()
    }

    /// Go where the highlight is (⌃ released, Return, or a click on a row).
    public func commitTabSwitcher() {
        guard tabSwitcherPresented else { return }
        let selection = tabSwitcherSelection
        cancelTabSwitcher()
        // The tab may have closed while the switcher was up.
        guard let selection,
              openSessions.tabs.contains(where: { $0.id == selection }) else { return }
        land(releasing: .control) { [openSessions] in
            // ...and it can close again between parking and landing.
            guard let tab = openSessions.tabs.first(where: { $0.id == selection }) else { return }
            openSessions.activate(tab)
        }
    }

    public func cancelTabSwitcher() {
        tabSwitcherPresented = false
        tabSwitcherSelection = nil
        tabSwitcherArmedByControl = false
    }

}
