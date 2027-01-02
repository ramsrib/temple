import Combine
import Foundation
import SwiftUI
import TempleCore

/// One card as drawn.
struct BoardCard: Equatable, Identifiable {
    /// What the ring beside the title says.
    enum Status: Equatable {
        case notStarted, idle, working
        /// It finished while you were elsewhere, and says so itself.
        case finished
        /// It asks something, or rang and didn't say why.
        case needsYou
        case exited, done
    }

    let id: BoardCardID
    var title: String
    var agent: Agent?
    var project: ProjectKey?
    var status: Status
    /// Open in a tab. A closed session's card is a step quieter.
    var hasTab: Bool
    /// The agent itself says it is working, which is when its mark moves
    /// anywhere in the app (`SessionTab.agentReportsWorking`).
    var reportsWorking = false
    var color: TabColorMark?
    /// "Not started", "Used 2d ago" ("Active" was read as the agent's doing,
    /// not the person's: cold read, 2026-12-28).
    var age: String
    /// The same on the card, as the sidebar puts it: "2d".
    var brief: String
    /// What a blocked agent asks, in its own words.
    var question: String?
    /// A message Temple sends by itself at a time.
    var scheduled = false

    /// The one thing worth saying about cards that are out of sight.
    static func standout(_ cards: [BoardCard]) -> Status? {
        let statuses = Set(cards.map(\.status))
        return [.needsYou, .finished, .working].first(where: statuses.contains)
    }
}

/// The Board as drawn: columns of cards, already ordered and filtered.
struct BoardSnapshot: Equatable {
    struct Group: Equatable, Identifiable {
        let project: ProjectKey?
        let folded: Bool
        let cards: [BoardCard]
        var id: String { project.map { "\($0.host.rawValue)\u{1F}\($0.path)" } ?? "" }
    }

    struct Column: Equatable, Identifiable {
        let id: String
        let name: String
        let collapsed: Bool
        let showsLastMessages: Bool
        /// One group, with no heading, unless grouped by project.
        let groups: [Group]
        var cards: [BoardCard] { groups.flatMap(\.cards) }
        /// The cards on screen: not those in a folded group.
        var shown: [BoardCard] { groups.filter { !$0.folded }.flatMap(\.cards) }
        var count: Int { groups.reduce(0) { $0 + $1.cards.count } }
        var canDelete: Bool { !BoardState.fixed.contains(id) }
    }

    /// Precomputed card and status counts for one project bar, so scrolling
    /// never rescans every card in the snapshot.
    struct ProjectSummary: Equatable {
        var count = 0
        var needsYou = 0
        var finished = 0
        var working = 0

        func count(for status: BoardCard.Status) -> Int {
            switch status {
            case .needsYou: needsYou
            case .finished: finished
            case .working: working
            default: 0
            }
        }
    }

    var columns: [Column] = []
    /// Every project with a card, for the filter.
    var projects: [ProjectKey] = []
    /// What is worth knowing about each, whatever the filter hides: an agent
    /// that needs the person, one that finished, one at work.
    var standouts: [ProjectKey: BoardCard.Status] = [:]
    /// Card and standout-status counts per project (nil = No Project).
    var projectSummaries: [ProjectKey?: ProjectSummary] = [:]
    var grouped = false
    var hidesEmptyColumns = false

    /// A project's cards, whatever their column.
    func cards(of project: ProjectKey?) -> [BoardCard] { columns.flatMap(\.cards).filter { $0.project == project } }

    func card(_ id: BoardCardID) -> BoardCard? {
        columns.lazy.flatMap(\.cards).first { $0.id == id }
    }

    func column(of id: BoardCardID) -> Column? {
        columns.first { $0.groups.contains { $0.cards.contains { $0.id == id } } }
    }
}

/// The Board page (ADR-071): sessions as cards in columns the person arranges.
///
/// The column is theirs, the ring on the card is the agent's: what an agent
/// is doing never moves a card, except that giving a session in Needs Reply or
/// Later new work brings it back to In Progress. It reads `session_state` rows and open tabs, and
/// writes only its own `ui_state` value; opening, closing and archiving go
/// through the same model calls the sidebar and the tab strip use.
@MainActor
public final class BoardModel: ObservableObject {
    @Published private(set) var snapshot = BoardSnapshot()
    @Published private(set) var selection: Set<BoardCardID> = []
    /// Where ⇧-click and the arrows start from.
    private(set) var cursor: BoardCardID?
    /// Only these projects' cards; empty is all of them. Not saved: a filter
    /// left on would hide work.
    @Published var filter: Set<ProjectKey> = [] {
        didSet {
            guard filter != oldValue else { return }
            // Its project is no longer shown: the message waits there as a
            // draft, and the page says so, for it is out of sight.
            if let project = composer?.project, !filter.isEmpty, !filter.contains(project), keepUnfinished() {
                say("Draft saved in \(project.name)")
            }
            selection = []
            refresh()
        }
    }
    @Published var composer: Composer?
    /// The Display panel, under its button in the header.
    @Published var displayPresented = false
    private var scheduleTimer: Timer?
    @Published var renaming: Renaming?
    @Published private(set) var notice: Notice?
    @Published var question: DoneQuestion?
    @Published var lastMessages: [BoardCardID: Said] = [:]
    /// Live search filter (`⌘F` or magnifier in the Board header).
    @Published var searchPresented = false
    @Published var searchQuery = "" { didSet { if oldValue != searchQuery { refresh() } } }
    @Published private(set) var searchFocusSerial = 0
    /// Last `searchFocusSerial` claimed by `BoardSearchField`, so remounting
    /// the field on a tab switch never steals focus from an open composer.
    var lastClaimedSearchFocusSerial = 0
    /// True while the Board's search field owns keyboard focus, so composer
    /// key routing ignores Return/Tab/Esc typed in search.
    var searchFocused = false {
        didSet { if searchFocused { keepUnfinished() } }
    }
    /// True while the Schedule popover's custom time field has focus, so
    /// calendar arrow keys edit the typed time instead of moving days.
    var editingScheduleTime = false
    /// Grouped cells expanded past `BoardLayout.groupedCellCap`.
    struct CellKey: Hashable { var project: ProjectKey?; var column: String }
    @Published var expandedCells: Set<CellKey> = []

    var isSearching: Bool { !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func openSearch() {
        keepUnfinished()
        peek = nil
        searchPresented = true
        searchFocusSerial += 1
    }

    func closeSearch() {
        searchFocused = false
        searchQuery = ""
        searchPresented = false
        if let window = geometry.root?.window, window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
    }

    func expandCell(project: ProjectKey?, column: String) {
        expandedCells.insert(CellKey(project: project, column: column))
    }

    /// What a transcript's end says about a session.
    struct Said: Equatable {
        var you: String?, reply: String?
        /// Nil on the main branch: it would be on nearly every card.
        var branch: String?
    }
    /// Asks the page to bring a card into view.
    @Published private(set) var reveal: Reveal?
    /// The page's tooltip is asked for by key (Space) for the selected card.
    @Published var peek: BoardCardID?

    /// The card being written, or a not-started one being edited.
    struct Composer: Equatable {
        var column: String
        var editing: String?
        var text = ""
        var project: ProjectKey?
        var agent: Agent
        /// Opened from the +, at the end of the column, or from its heading.
        /// The box is where the button was, and the card stays there.
        var atTop = false
        /// In the large box over the page.
        var expanded = false
        /// What the button will do. Choosing one does nothing by itself.
        var outcome = Outcome.draft
        /// The panel with the day and time is open from the clock.
        var picksTime = false { didSet { if picksTime { picksHour = false } } }
        /// The arrows are on its hours, not its days.
        var picksHour = false
        /// Where ⇥ has gone; nil is the text, which keeps the caret and takes
        /// whatever is typed.
        var control: Control?
    }

    /// What ⇥ goes to under a message, in the order it is drawn.
    enum Control { case agent, project, time, action }

    struct Renaming: Equatable {
        /// One opening of the field: one that is closing must not finish the
        /// one opened after it.
        let id = UUID()
        var column: String
        var isNew: Bool
    }
    struct Notice: Equatable { var text: String; var offersUndo: Bool; let serial: Int }
    struct Reveal: Equatable { let card: BoardCardID; let serial: Int }

    /// Moving to Done would stop agents that are working.
    struct DoneQuestion: Equatable {
        var cards: [BoardCardID]
        var slot: BoardState.Slot
        var working: [String]
        /// The same, by session: the answer is about these and no others.
        var named: Set<SessionKey> = []
        /// One of them is on a host, where Temple can't always tell.
        var uncertain = false
        var title: String {
            let verb = uncertain ? "may still be" : working.count == 1 ? "is still" : "are still"
            return working.count == 1 ? "This agent \(verb) working" : "\(working.count) agents \(verb) working"
        }
        var message: String {
            working.count == 1 ? "Moving “\(working[0])” to Done stops it."
                : "Moving these to Done stops them: " + working.map { "“\($0)”" }.joined(separator: ", ") + "."
        }
    }

    private(set) var state = BoardState()
    /// Where the page's cards and columns are on screen, and the drag that
    /// moves them. Kept here so its scroll positions outlive the page's view.
    let geometry = BoardGeometry()
    private(set) lazy var drag = BoardDrag(board: self)
    private unowned let app: AppModel
    private var cancellables: Set<AnyCancellable> = []
    private var clock: Timer?
    private var refreshScheduled = false
    private var serial = 0
    private var noticeTask: Task<Void, Never>?
    /// A drag holds the cards still: what changes meanwhile shows when it ends.
    var held = false { didSet { if oldValue, !held { refresh() } } }
    /// Planned cards whose agent is starting, by tab: the card stays saved
    /// until the agent has its first message, so a launch that fails loses
    /// nothing the person wrote.
    private var starting: [UUID: String] = [:]
    /// Planned cards that became sessions this run (an undo doesn't bring
    /// them back as not started).
    private var startedCards: Set<String> = []
    /// Sent messages whose agent was seen running, and since when it is not.
    private var sentLive: Set<SessionKey> = []
    private var sentGone: [SessionKey: ContinuousClock.Instant] = [:]
    private var checking: [SessionKey: Task<Void, Never>] = [:]
    var sentGrace: Duration = .seconds(5)
    /// Agents that ended before their session had an id, since when.
    private var endedNameless: [UUID: ContinuousClock.Instant] = [:]
    /// Tabs started from a card whose session id is not known yet: the
    /// column their card had.
    private var tabColumns: [UUID: String] = [:]
    /// Sessions on their way to Done: shown there while their agent stops,
    /// and archived once it has (never from under their own tab).
    private var finishing: [SessionKey: Task<Void, Never>] = [:]
    var finishTimeout: Duration = .seconds(25)
    static let key = "board"

    init(app: AppModel) {
        self.app = app
        geometry.onScroll = { [weak self] in if self?.peek != nil { self?.peek = nil } }
        load()
        // Overlay changes (colors, pins, renames) and tab additions/removals/
        // session-ID adoptions always refresh close bookkeeping even while
        // hidden; noisy title/activity ticks only wake Board when shown or
        // when launches/sends are settling.
        app.overlay.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        app.objectWillChange.receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefreshIfNeeded() }.store(in: &cancellables)
        app.openSessions.$tabs
            .map { tabs in
                Publishers.MergeMany(tabs.filter { $0.kind == .session }.map { $0.$sessionID.map { _ in () } })
                    .prepend(())
            }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &cancellables)
        app.openSessions.$tabs
            .map { Publishers.MergeMany($0.map { $0.objectWillChange.map { _ in () } }) }
            .switchToLatest()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleRefreshIfNeeded() }.store(in: &cancellables)
        app.openSessions.workStartedHandler = { [weak self] key in self?.workStarted(key) }
        app.openSessions.willCloseTabHandler = { [weak self] key in self?.recordOpenColumn(key) }
    }

    /// The page is on screen: nothing is worked out while it is not.
    /// The pointer is over the page: no project changes places under it.
    var pointerInside = false { didSet { if oldValue, !pointerInside { refresh() } } }
    private(set) var shown = false
    /// The last `reveal` the page acted on: coming back to it doesn't scroll
    /// to an old one again.
    var revealed = 0

    // MARK: Saving

    private func load() {
        guard let text = app.uiState.string(Self.key) else { return }
        do {
            state = try BoardState.decode(text)
        } catch {
            // Kept beside the new one, never written over: it holds cards the
            // person wrote.
            TempleUILog.db.error("board not readable, starting over: \(String(describing: error), privacy: .public)")
            app.uiState.write(text, Self.key + "_unreadable")
        }
    }

    private func save(_ next: BoardState) {
        guard next != state else { return }
        state = next
        do { app.uiState.write(try next.encoded(), Self.key) } catch {
            TempleUILog.db.error("board not saved: \(String(describing: error), privacy: .public)")
        }
    }

    /// A change to how the page is looked at: saved, not undoable.
    private func adjust(_ change: (inout BoardState) -> Void) {
        var next = state
        change(&next)
        save(next)
        refresh()
    }

    // MARK: The snapshot

    /// The page came to the front, or left it. Its ages are kept current only
    /// while it shows.
    func shownChanged(_ shown: Bool) {
        clock?.invalidate(); clock = nil
        self.shown = shown
        guard shown else { peek = nil; return }
        refresh()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    /// Avoid waking Board refresh on routine terminal title/activity ticks while
    /// the Board page is not on screen and no launches/sends are in flight.
    private func scheduleRefreshIfNeeded() {
        guard shown || !starting.isEmpty || !state.sent.isEmpty || !tabColumns.isEmpty else { return }
        scheduleRefresh()
    }

    /// Working agents retitle about once a second: many changes, one pass.
    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    func refresh() {
        settleStarts()
        guard !held, shown else { return }
        let next = makeSnapshot()
        if next != snapshot { snapshot = next }
        let known = Set(next.columns.flatMap(\.cards).map(\.id))
        if !selection.isSubset(of: known) { selection.formIntersection(known) }
        if let peek, !known.contains(peek) { self.peek = nil }
        readLastMessages()
    }

    /// The row as it is now, with what the engine last found of its
    /// transcript. (`AppModel.sessions` is rebuilt a moment after a write, so
    /// a card just archived would flash back to where it was.)
    private func session(_ key: SessionKey) -> Session? {
        app.overlay.rows[key].map { Session(state: $0, resolution: app.presentedByID[key]?.resolution) }
    }

    private func facts(_ session: Session, hasTab: Bool) -> BoardState.Facts {
        .init(archived: session.state.archived,
              archivedAt: session.archivedByTemple ? nil : session.state.archivedAt,
              lastUsed: session.sortDate, hasTab: hasTab, marked: app.overlay.color(for: session.id) != nil,
              asks: state.asking.contains(session.id))
    }

    /// Every card on the Board and its column, unfiltered.
    private func placedCards(now: Date) -> [String: [(card: BoardCard, date: Date)]] {
        var columns: [String: [(card: BoardCard, date: Date)]] = [:]
        var tabs: [SessionKey: SessionTab] = [:]
        for tab in app.openSessions.tabs where tab.kind == .session {
            if let key = tab.sessionKey {
                tabs[key] = tab
            } else if !app.openSessions.isProjectArchived(tab.projectKey) {
                let id = BoardCardID.tab(tab.id)
                let planned = starting[tab.id].flatMap { id in state.planned.first { $0.id == id } }
                columns[tabColumns[tab.id] ?? BoardState.inProgress, default: []].append((BoardCard(
                    id: id, title: planned?.text ?? app.tabDisplayTitle(tab), agent: tab.agent,
                    project: tab.projectPath.isEmpty ? nil : tab.projectKey, status: Self.status(tab), hasTab: true, reportsWorking: tab.agentReportsWorking,
                    color: nil, age: "Used just now", brief: "now", question: Self.question(tab)), tab.spawnedAt ?? now))
            }
        }
        for session in app.overlay.rows.keys.compactMap(session) {
            if let project = session.project, app.overlay.isProjectArchived(project) { continue }
            let tab = tabs[session.id]
            let ending = finishing[session.id] != nil
            guard let column = ending ? BoardState.done
                : state.column(of: session.id, facts(session, hasTab: tab != nil), now: now) else { continue }
            let done = column == BoardState.done
            let used = session.sortDate
            columns[column, default: []].append((BoardCard(
                id: .session(session.id), title: app.displayTitle(session), agent: session.agent,
                project: session.project, status: done ? .done : tab.map(Self.status) ?? .idle,
                hasTab: tab != nil && !done, reportsWorking: !done && tab?.agentReportsWorking == true,
                color: app.overlay.color(for: session.id).flatMap(TabColorMark.init(rawValue:)),
                age: Self.age(used, now: now), brief: used > .distantPast ? RelativeTime.compact(from: used, now: now) : Self.age(used, now: now),
                question: done ? nil : tab.flatMap(Self.question)),
                done ? state.doneAt[session.id] ?? session.state.archivedAt ?? used : used))
        }
        let hidden = Set(starting.values)
        for planned in state.planned where !hidden.contains(planned.id) {
            let column = state.columns.contains { $0.id == planned.column } && planned.column != BoardState.done
                ? planned.column : BoardState.later
            columns[column, default: []].append((BoardCard(
                id: .planned(planned.id), title: planned.text, agent: planned.agent, project: planned.project,
                status: .notStarted, hasTab: false, color: nil,
                age: planned.sendsAt.map { "Scheduled for \(Self.when($0, now: now))" } ?? "Draft",
                brief: planned.sendsAt.map { Self.when($0, now: now) } ?? "Draft", question: nil, scheduled: planned.sendsAt != nil), planned.createdAt))
        }
        return columns
    }

    /// A column's whole list in its order, whatever the filter hides.
    private func order(in column: String, _ placed: [String: [(card: BoardCard, date: Date)]]) -> [BoardCardID] {
        BoardState.arranged((placed[column] ?? []).map { ($0.card.id, $0.date) },
                            order: state.columns.first { $0.id == column }?.order ?? [])
    }

    /// The sidebar's project order, so a project is where it is there. Under
    /// the pointer the projects shown keep their places, as in the sidebar,
    /// and one that is new takes its own among them.
    private func projectOrder(_ projects: Set<ProjectKey>) -> [ProjectKey] {
        let rank = Dictionary(app.sidebarProjectOrder.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        func before(_ a: ProjectKey, _ b: ProjectKey) -> Bool {
            let (left, right) = (rank[a] ?? .max, rank[b] ?? .max)
            return left == right ? a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending : left < right
        }
        let sorted = projects.sorted(by: before)
        guard pointerInside else { return sorted }
        var order = snapshot.projects.filter(projects.contains)
        for project in sorted where !order.contains(project) {
            order.insert(project, at: order.firstIndex { before(project, $0) } ?? order.endIndex)
        }
        return order
    }

    private func makeSnapshot() -> BoardSnapshot {
        let placed = placedCards(now: app.now())
        let allPlaced = placed.values.flatMap { $0 }
        let projects = projectOrder(Set(allPlaced.compactMap(\.card.project)))
        // One project alone has nothing to be told apart from: its columns
        // scroll by themselves.
        let grouped = state.groupsByProject && filter.count != 1
        let terms = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        let searching = !terms.isEmpty
        let builtColumns: [BoardSnapshot.Column] = state.columns.map { column in
            let cards = Dictionary((placed[column.id] ?? []).map { ($0.card.id, $0.card) }, uniquingKeysWith: { a, _ in a })
            let list = order(in: column.id, placed).compactMap { cards[$0] }.filter { card in
                guard filter.isEmpty || card.project.map(filter.contains) == true else { return false }
                guard !terms.isEmpty else { return true }
                return matchesSearch(card, terms: terms)
            }
            let groups: [BoardSnapshot.Group]
            if grouped {
                let byProject = Dictionary(grouping: list, by: \.project)
                groups = (projects.map(Optional.some) + [nil]).compactMap { project in
                    byProject[project].map { cards in
                        .init(project: project,
                              folded: searching ? false : (project.map(state.foldedProjects.contains) ?? false),
                              cards: cards)
                    }
                }
            } else {
                groups = list.isEmpty ? [] : [.init(project: nil, folded: false, cards: list)]
            }
            return .init(id: column.id, name: column.name, collapsed: column.collapsed,
                         showsLastMessages: column.showsLastMessages, groups: groups)
        }
        var summaries: [ProjectKey?: BoardSnapshot.ProjectSummary] = [:]
        for column in builtColumns {
            for group in column.groups {
                for card in group.cards {
                    var summary = summaries[card.project] ?? BoardSnapshot.ProjectSummary()
                    summary.count += 1
                    switch card.status {
                    case .needsYou: summary.needsYou += 1
                    case .finished: summary.finished += 1
                    case .working: summary.working += 1
                    default: break
                    }
                    summaries[card.project] = summary
                }
            }
        }
        let standouts = Dictionary(grouping: allPlaced.map(\.card).filter { $0.project != nil },
                                   by: { $0.project! }).compactMapValues(BoardCard.standout)
        return BoardSnapshot(columns: builtColumns, projects: projects, standouts: standouts,
                             projectSummaries: summaries, grouped: grouped,
                             hidesEmptyColumns: state.hidesEmptyColumns)
    }

    private func matchesSearch(_ card: BoardCard, terms: [String]) -> Bool {
        let said = lastMessages[card.id]
        let haystacks: [String] = [
            card.title,
            card.question,
            said?.reply,
            said?.branch,
            card.project?.displayName,
            card.agent?.displayName
        ].compactMap { $0?.lowercased() }
        return terms.allSatisfy { term in haystacks.contains { $0.contains(term) } }
    }

    static func status(_ tab: SessionTab) -> BoardCard.Status {
        switch tab.activity {
        case .running: .working
        case .idle: .idle
        case .needsAttention: tab.programStatus.map { [.done, .idle].contains($0.report.state) } == true ? .finished : .needsYou
        case .exited: .exited
        }
    }

    private static func question(_ tab: SessionTab) -> String? {
        guard tab.activity == .needsAttention, let report = tab.programStatus?.report, report.state == .blocked,
              let message = report.message?.trimmingCharacters(in: .whitespacesAndNewlines), !message.isEmpty else { return nil }
        return message
    }

    static func age(_ date: Date, now: Date) -> String {
        guard date > .distantPast else { return "Nothing sent yet" }
        let age = RelativeTime.compact(from: date, now: now)
        return age == "now" ? "Used just now" : "Used \(age) ago"
    }

    // MARK: Last messages

    private var reading: [BoardCardID: Date] = [:]

    /// Reads the ends of the shown cards' transcripts, each again only once
    /// its session has been used since. One after the other: it is most of
    /// the Board at the first look, and some may be on a host.
    private func readLastMessages() {
        guard shown else { return }
        // Needs Reply and Later are told apart by it, hidden or not.
        for column in snapshot.columns where !column.collapsed || [BoardState.needsReply, BoardState.later].contains(column.id) {
            for card in column.shown {
                guard let key = card.id.session, let session = session(key), reading[card.id] != session.sortDate,
                      session.transcript != nil else { continue }   // not found yet: asked again when it is
                reading[card.id] = session.sortDate
                toRead.append(card.id)
            }
        }
        guard reader == nil, !toRead.isEmpty else { return }
        reader = Task { [weak self] in
            // Shown together: each change draws the whole page again, and one
            // per session had a Board of a hundred stutter for seconds. A slow
            // host still shows what there is every so often.
            var read: [BoardCardID: Said] = [:], since = ContinuousClock.now
            while let id = self?.nextToRead() {
                if let said = await self?.conversation(id) { read[id] = said }
                if ContinuousClock.now - since > .seconds(2) { self?.take(read); read = [:]; since = .now }
            }
            self?.reader = nil
            self?.take(read)
        }
    }

    func take(_ read: [BoardCardID: Said]) {
        let next = lastMessages.merging(read) { $1 }
        guard next != lastMessages else { return }
        lastMessages = next
        // Only write BoardState and rebuild the snapshot when `asking` actually
        // changes; otherwise updating `lastMessages` alone refreshes just the
        // cards whose reply or branch changed.
        var asking = state.asking
        for (id, said) in read {
            guard let key = id.session else { continue }
            if Self.asks(said.reply) { asking.insert(key) } else { asking.remove(key) }
        }
        asking.formIntersection(app.overlay.rows.keys)
        if asking != state.asking {
            adjust { $0.asking = asking }
        }
    }

    /// Whether a reply ends by asking for an answer. It looks at the end only:
    /// a question further up is usually answered below it. It can be wrong,
    /// and a card in the wrong column is dragged out of it.
    static func asks(_ reply: String?) -> Bool {
        guard let reply else { return false }
        let end = String(reply.split(separator: "\n").filter { !$0.contains("://") }.suffix(3).joined(separator: "\n").suffix(400)).lowercased()
        return end.range(of: #"\?(?=["'”’)\]\s]|$)"#, options: .regularExpression) != nil
            || ["need your", "needs your", "needs a decision", "your call", "let me know", "tell me", "waiting on you", "from you"].contains(where: end.contains)
    }

    private var toRead: [BoardCardID] = []
    private var reader: Task<Void, Never>?
    private func nextToRead() -> BoardCardID? { toRead.isEmpty ? nil : toRead.removeFirst() }

    /// The last thing the person said in a session and the agent's answer,
    /// as plain text, and the branch it was on. Parsing runs off the main actor.
    func conversation(_ card: BoardCardID) async -> Said? {
        guard let key = card.session, let session = session(key), let agent = session.agent,
              let locator = session.transcript else { return nil }
        let updatedAt = session.sortDate
        let readConversation = app.history.readConversation
        return await Self.loadSaid(locator: locator, agent: agent, updatedAt: updatedAt,
                                   readConversation: readConversation)
    }

    private nonisolated static func loadSaid(
        locator: TranscriptLocator,
        agent: Agent,
        updatedAt: Date,
        readConversation: @escaping @Sendable (TranscriptLocator, Agent, Int) async -> ConversationRead?
    ) async -> Said? {
        guard let preview = await HistoryTranscriptPreviewLoader.shared.load(
            locator: locator, agent: agent, updatedAt: updatedAt,
            readConversation: readConversation) else { return nil }
        func last(_ role: HistoryConversationTurn.Role) -> String? {
            preview.recentTurns.last { $0.role == role }.map { Self.plain($0.text) }
        }
        return Said(you: last(.user), reply: last(.assistant),
                    branch: preview.branch.flatMap { ["main", "master", "HEAD"].contains($0) ? nil : $0 })
    }

    /// Markdown's marks taken out: a card has no room to draw them.
    nonisolated static func plain(_ text: String) -> String {
        var lines: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { continue }
            while line.hasPrefix("#") { line.removeFirst() }
            if line.hasPrefix("- ") || line.hasPrefix("* ") { line = String(line.dropFirst(2)) }
            line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                .trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Selection

    enum Click { case plain, command, shift }

    func select(_ id: BoardCardID, _ click: Click = .plain) {
        peek = nil
        switch click {
        case .plain:
            selection = [id]; cursor = id
        case .command:
            if selection.remove(id) == nil { selection.insert(id) }
            cursor = id
        case .shift:
            guard let cursor, let column = snapshot.column(of: id), column.shown.contains(where: { $0.id == cursor }) else {
                return select(id)
            }
            let ids = column.shown.map(\.id)
            guard let from = ids.firstIndex(of: cursor), let to = ids.firstIndex(of: id) else { return }
            selection = Set(ids[min(from, to)...max(from, to)])
        }
    }

    func clearSelection() { if !selection.isEmpty { selection = [] }; peek = nil }

    /// The selection when `id` is in it, else `id` alone, in screen order:
    /// what a right-click or a drag that starts on `id` is about.
    func targets(of id: BoardCardID) -> [BoardCardID] {
        guard selection.contains(id) else { return [id] }
        return selectedInOrder
    }

    var selectedInOrder: [BoardCardID] {
        snapshot.columns.filter { !$0.collapsed }.flatMap(\.shown).map(\.id).filter(selection.contains)
    }

    enum Direction { case up, down, left, right }

    /// The arrows. Sideways lands on the card at about the same height
    /// (`nearest`, answered by the page), past empty and collapsed columns.
    func moveSelection(_ direction: Direction, nearest: (BoardCardID, [BoardCardID]) -> BoardCardID?) {
        let columns = snapshot.columns.filter { !$0.collapsed && !$0.shown.isEmpty }
        guard let cursor, selection.contains(cursor),
              let at = columns.firstIndex(where: { $0.shown.contains { $0.id == cursor } }) else {
            if let first = columns.first?.shown.first { select(first.id); show(first.id) }
            return
        }
        let ids = columns[at].shown.map(\.id), row = ids.firstIndex(of: cursor) ?? 0
        let wasPeeking = peek != nil
        let next: BoardCardID? = switch direction {
        case .up: row > 0 ? ids[row - 1] : nil
        case .down: row + 1 < ids.count ? ids[row + 1] : nil
        case .left, .right:
            columns.indices.contains(at + (direction == .left ? -1 : 1))
                ? {
                    let targetCol = columns[at + (direction == .left ? -1 : 1)]
                    let other = targetCol.shown.map(\.id)
                    if let hit = nearest(cursor, other) { return hit }
                    if snapshot.grouped {
                        let currentProject = columns[at].shown[row].project
                        if let sameGroup = targetCol.groups.first(where: { !$0.folded && $0.project == currentProject })?.cards,
                           !sameGroup.isEmpty {
                            let groupRow = columns[at].groups.first(where: { !$0.folded && $0.project == currentProject })?
                                .cards.firstIndex(where: { $0.id == cursor }) ?? 0
                            return sameGroup[min(groupRow, sameGroup.count - 1)].id
                        }
                    }
                    return other[min(row, other.count - 1)]
                }() : nil
        }
        guard let next else { return }
        select(next)
        show(next)
        if wasPeeking { peek = next }
    }

    private func show(_ id: BoardCardID) {
        ensureCellExpanded(for: id)
        serial += 1
        reveal = Reveal(card: id, serial: serial)
    }

    func ensureCellExpanded(for id: BoardCardID) {
        guard snapshot.grouped else { return }
        for column in snapshot.columns {
            for group in column.groups where !group.folded {
                if let idx = group.cards.firstIndex(where: { $0.id == id }), idx >= BoardLayout.groupedCellCap {
                    expandedCells.insert(CellKey(project: group.project, column: column.id))
                    return
                }
            }
        }
    }

    /// The Board was opened from a session's tab: its card is the selected
    /// one, in view.
    func returned(from tab: SessionTab?) {
        shownChanged(true)
        guard let tab, tab.kind == .session else { return }
        let id = tab.sessionKey.map(BoardCardID.session) ?? .tab(tab.id)
        guard let column = snapshot.column(of: id), !column.collapsed, column.shown.contains(where: { $0.id == id }) else { return }
        select(id)
        show(id)
    }

    /// Esc: the tooltip, then the selection. Never away from the page: it is
    /// a place to stay, and ⌃⇥ is the way back.
    /// A field left open without the keyboard goes first.
    func escape() {
        if renaming != nil || composer != nil { stopWriting() }
        else if peek != nil { peek = nil }
        else if !selection.isEmpty { clearSelection() }
        else if searchPresented || !searchQuery.isEmpty { closeSearch() }
    }

    func togglePeek() {
        guard let cursor, selection == [cursor] else { return }
        peek = peek == cursor ? nil : cursor
    }

    // MARK: Opening

    func openSelected() {
        guard let cursor, selection.contains(cursor) else { return }
        open(cursor)
    }

    func open(_ id: BoardCardID) {
        peek = nil
        switch id {
        // Nothing has been sent, so there is no session to open.
        case .planned(let planned): edit(planned)
        case .tab(let tab): app.openSessions.activate(tabID: tab)
        case .session(let key):
            guard finishing[key] == nil, let session = session(key) else { return }
            if session.canResume {
                app.openSessions.openSession(session)
            } else if let tab = app.openSessions.openTab(for: key) {
                app.openSessions.activate(tab)
            } else {
                say("Temple doesn’t know which folder this session ran in, so it can’t open it.")
            }
        }
    }

    /// Send a card's text to a new agent, in the background: the person stays
    /// on the Board, where the card shows it.
    /// `due`: Temple sends it, at its time. Until it has gone it counts as
    /// missed, so one that can't go is said like any other.
    func start(_ id: String, due: Bool = false) {
        guard let card = state.planned.first(where: { $0.id == id }), !starting.values.contains(id) else { return }
        guard app.canStartSession(on: card.project.host) else {
            let host = card.project.host
            say("\(host.isLocal ? "This Mac" : "The host “\(host.rawValue)”") can’t start a session right now.")
            return
        }
        // Its time is over before its agent runs: a quit or a crash on the way
        // must not leave one that has gone to go again.
        adjust { state in
            guard let at = state.planned.firstIndex(where: { $0.id == id }) else { return }
            state.planned[at].missedAt = due ? state.planned[at].sendsAt : nil
            state.planned[at].sendsAt = nil
        }
        let title = card.text
        let tab = app.openSessions.newSession(agent: card.agent, project: card.project, prompt: card.text, background: true)
        guard app.openSessions.tabs.contains(where: { $0 === tab }) else { return }
        starting[tab.id] = id
        if card.column != BoardState.later { tabColumns[tab.id] = card.column }
        // Until the transcript has a title, the card's own words stand in.
        if let key = tab.sessionKey { app.openSessions.titleHintHandler?(key, title) }
        refresh()
    }

    /// What became of the agents being started. One that has its message is a
    /// session, and its card with it; one whose tab went first leaves the
    /// card as it was.
    private func settleStarts() {
        settleSent()
        settleClosed()
        for (tabID, planned) in starting {
            guard let tab = app.openSessions.tabs.first(where: { $0.id == tabID }) else {
                objectWillChange.send()   // `missed` may have one more
                starting[tabID] = nil; tabColumns[tabID] = nil
                continue
            }
            guard tab.launchPrompt == nil else {
                // It never ran (no such command, a missing folder): the tab
                // says why, and the card is there to start again.
                if tab.activity.isExited {
                    didNotStart(tab)
                }
                continue
            }
            // Codex and Antigravity name their session a moment later, also
            // when they have ended by then: given long enough that a message
            // which did arrive isn't offered to be sent again.
            guard let key = tab.sessionKey else {
                guard tab.activity.isExited, tab.remote?.mayBeRunning != true else { continue }
                guard let ended = endedNameless[tabID] else {
                    endedNameless[tabID] = .now
                    Task { [weak self, sentGrace] in
                        try? await Task.sleep(for: sentGrace * 6 + .milliseconds(20))
                        self?.refresh()
                    }
                    continue
                }
                if ContinuousClock.now - ended >= sentGrace * 6 { didNotStart(tab) }
                continue
            }
            var next = state
            if let at = next.planned.firstIndex(where: { $0.id == planned }) {
                app.openSessions.titleHintHandler?(key, next.planned[at].text)
                next.planned[at].column = tabColumns[tabID] ?? next.planned[at].column
            }
            next.started(planned: planned, as: key)
            save(next)
            startedCards.insert(planned)
            starting[tabID] = nil; tabColumns[tabID] = nil
        }
        // A tab moved by hand before it had an id keeps the column it was
        // given.
        for (tabID, column) in tabColumns where starting[tabID] == nil {
            guard let tab = app.openSessions.tabs.first(where: { $0.id == tabID }) else {
                tabColumns[tabID] = nil
                continue
            }
            guard let key = tab.sessionKey else { continue }
            var next = state
            next.placements[key] = column
            save(next)
            tabColumns[tabID] = nil
        }
    }

    /// The card has the message again, and is the only one to send it: the
    /// tab, started again, must not send it too.
    private func didNotStart(_ tab: SessionTab) {
        if app.openSessions.activeTab !== tab { say("An agent couldn’t start. Open its session to see why.") }
        tab.launchPrompt = nil
        objectWillChange.send()   // `missed` may have one more
        starting[tab.id] = nil; tabColumns[tab.id] = nil; endedNameless[tab.id] = nil
    }

    /// The column each open session is in: closing its tab changes when it
    /// was last used, and with that where it would go.
    private var openColumns: [SessionKey: String] = [:]

    /// Snapshot an open tab's live column right before `closeTab` touches its
    /// recency, so a tab that went quiet while the Board was hidden still
    /// files to Later / Needs Reply instead of Done.
    private func recordOpenColumn(_ key: SessionKey) {
        guard !app.openSessions.isQuitting, let session = session(key) else { return }
        openColumns[key] = state.column(of: key, facts(session, hasTab: true), now: app.now())
    }

    /// Closing a session's tab, from anywhere, is being done with it, unless
    /// it was kept for later.
    private func settleClosed() {
        guard !app.openSessions.isQuitting else { return }
        let tabs = app.openSessions.tabs.filter { $0.sessionKey != nil }
        let open = Set(tabs.compactMap(\.sessionKey))
        var next = state
        for (key, column) in openColumns where !open.contains(key) {
            if let session = session(key) {
                // While the Board was hidden, an idle open tab may have crossed
                // the 3-day quiet threshold into Later / Needs Reply since
                // `openColumns` was last recorded: re-evaluate before filing.
                let fresh = next.column(of: key, facts(session, hasTab: true), now: app.now())
                let from = (column == BoardState.inProgress && fresh != nil && fresh != BoardState.inProgress) ? fresh! : column
                next.closed(key, from: from, now: app.now())
            }
            openColumns[key] = nil
        }
        for key in open where next.placements[key] == BoardState.done && finishing[key] == nil {
            next.placements[key] = nil; next.doneAt[key] = nil
        }
        for tab in tabs where !app.openSessions.closingTabIDs.contains(tab.id) && tab.remote?.phase != .stopping {
            guard let key = tab.sessionKey, let session = session(key) else { continue }
            openColumns[key] = next.column(of: key, facts(session, hasTab: true), now: app.now())
        }
        save(next)
    }

    /// What became of the messages given to agents. Only the transcript can
    /// say one arrived; until it does, the text is kept. With its agent gone
    /// and nothing written, it is a draft again. The file is read a moment
    /// after it is written, and at launch a while after, so an agent that is
    /// not there is given that long.
    private func settleSent() {
        guard !app.openSessions.isQuitting else { return }
        for sent in state.sent where checking[sent.key] == nil {
            let key = sent.key
            if mayStillTake(key) { sentLive.insert(key); sentGone[key] = nil } else if sentGone[key] == nil { sentGone[key] = .now }
            let locator = transcript(key)
            let wait = sentLive.contains(key) ? sentGrace : sentGrace * 6
            let gone = sentGone[key].map { ContinuousClock.now - $0 }
            guard locator != nil || gone.map({ $0 >= wait }) == true else {
                if gone != nil { checking[key] = lookAgain(key, after: wait) }
                continue
            }
            checking[key] = Task { [weak self] in
                guard let arrival = await self?.arrival(of: sent, in: locator), let self else { return }
                self.checking[key] = nil
                self.settle(sent, arrival)
                guard self.state.sent.contains(where: { $0.key == key }) else { return self.refresh() }
                // Soon for an agent about to take it; seldom for a file
                // that can't be read.
                self.checking[key] = self.lookAgain(key, after: arrival == .unknown ? self.sentGrace * 6 : min(self.sentGrace, .seconds(2)))
            }
        }
    }

    private func lookAgain(_ key: SessionKey, after wait: Duration) -> Task<Void, Never> {
        Task { [weak self] in
            try? await Task.sleep(for: wait + .milliseconds(20))
            self?.checking[key] = nil
            self?.refresh()
        }
    }

    /// Where a session's transcript is, or was when last seen: at launch the
    /// engine hasn't looked yet.
    private func transcript(_ key: SessionKey) -> TranscriptLocator? {
        session(key)?.transcript ?? app.overlay.rows[key]?.transcriptPath.map { TranscriptLocator(host: key.host, path: $0) }
    }

    private enum Arrival { case arrived, missing, unknown }

    /// The session was started with the message, so anything said in it means
    /// the message was taken.
    private func arrival(of sent: BoardState.Sent, in locator: TranscriptLocator?) async -> Arrival {
        if let locator {
            guard let read = await app.history.readConversation(locator, sent.message.agent, 512 * 1024) else { return .unknown }
            return read.events.isEmpty && read.start == 0 ? .missing : .arrived
        }
        // Temple only forgets a session it proved never started.
        guard app.overlay.rows[sent.key] != nil else { return .missing }
        let proof = await app.proveAbsence(sent.key.host, sent.message.agent, [sent.key.id])
        return proof.proves(sent.key.id) ? .missing : .unknown
    }

    private func settle(_ sent: BoardState.Sent, _ arrival: Arrival) {
        let key = sent.key
        var next = state
        next.sent.removeAll { $0.key == key }
        if arrival != .arrived {
            // Its agent may be about to take it, or its transcript is there
            // and can't be read now (a host that is away): asked again.
            guard !mayStillTake(key), let gone = sentGone[key].map({ ContinuousClock.now - $0 }), gone >= sentGrace else { return }
            if arrival == .unknown, transcript(key) != nil || gone < sentGrace * 6 { return }
            next.planned.append(sent.message)
            startedCards.remove(sent.message.id)
            if arrival == .unknown {
                say("A message may not have been sent. It’s a draft again: check its session first.")
            } else if sent.message.missedAt == nil {
                say("Message not sent. It’s a draft again.")
            }
        }
        sentGone[key] = nil; sentLive.remove(key)
        save(next)
    }

    /// Its agent runs, or may on a host that is out of reach.
    private func mayStillTake(_ key: SessionKey) -> Bool {
        if let tab = app.openSessions.openTab(for: key), tab.hasLiveProcess || tab.remote?.mayBeRunning == true { return true }
        return !key.host.isLocal && app.openSessions.remoteTabs.hasRun(sessionID: key.id, host: key.host)
    }

    private func workStarted(_ key: SessionKey) {
        var next = state
        next.workStarted(key)
        save(next)
        scheduleRefresh()
    }

    // MARK: Changes, with undo

    /// One undoable change: the arrangement before and after, and what it did
    /// to sessions and tabs.
    private struct Change {
        var before: BoardState
        var after: BoardState
        /// Moved to Done: their agents stopped and tabs closed.
        var finished: [SessionKey] = []
        /// Out of Done: taken out of the archive.
        var restored: [SessionKey] = []
        /// Sessions whose tab this closed; undo puts the tab back, not running.
        var closedTabs: [Session] = []
    }

    private func register(_ change: Change, name: String, undoManager: UndoManager?, undoing: Bool = true) {
        guard let undoManager else { return }
        undoManager.registerUndo(withTarget: self) { [weak undoManager] board in
            MainActor.assumeIsolated {
                board.notice = nil
                // Its agent has been given work since: asked about again, as a
                // move to Done is.
                let working = undoing ? [] : change.finished.filter(board.isWorking)
                guard working.isEmpty else {
                    return board.ask(change.finished.map(BoardCardID.session), at: .top, working: working)
                }
                if undoing { board.revert(change) } else { board.reapply(change) }
                board.armSchedule()   // a time may be back
                board.register(change, name: name, undoManager: undoManager, undoing: !undoing)
                board.refresh()
            }
        }
        undoManager.setActionName(name)
    }

    private func revert(_ change: Change) {
        for key in change.finished {
            finishing.removeValue(forKey: key)?.cancel()
        }
        for key in change.restored {
            // Opened since: never archived from under its tab or its agent.
            if session(key).map({ app.archiveBlocker($0) == nil }) ?? true {
                app.overlay.setArchived(true, session: key)
            } else {
                say("“\(title(key))” is open, so it wasn’t archived.")
            }
        }
        for session in change.closedTabs { app.openSessions.addInertTab(for: session) }
        save(change.before.restored(over: state, from: change.after, started: startedCards, starting: Set(starting.values)))
    }

    private func reapply(_ change: Change) {
        for key in change.restored { app.overlay.setArchived(false, session: key) }
        var after = change.after
        for session in change.closedTabs where !change.finished.contains(session.id) {
            let key = session.id
            // Given work since: its tab stays open, and its card where it is.
            guard !isWorking(key) else { after.placements[key] = change.before.placements[key]; after.doneAt[key] = change.before.doneAt[key]; continue }
            closeTab(key)
        }
        save(after.restored(over: state, from: change.before, started: startedCards, starting: Set(starting.values)))
        change.finished.forEach(finish)
    }

    /// Move cards to a column. Moving to Done asks first when it would stop a
    /// working agent (`confirmed` once it was asked).
    func move(_ cards: [BoardCardID], to column: String, at slot: BoardState.Slot = .top,
              undoManager: UndoManager?, confirmed: Bool = false) {
        guard let target = state.columns.first(where: { $0.id == column }) else { return }
        let placed = placedCards(now: app.now())
        let shown = order(in: column, placed)
        var moving = cards
        if column == BoardState.done {
            // Only a session can be done: a card with no agent run yet is
            // deleted instead, and an agent still starting is not finished.
            moving = cards.filter { $0.session != nil }
            guard !moving.isEmpty else {
                return say(cards.allSatisfy { $0.planned != nil }
                    ? "Drafts can’t go in Done. Delete it instead." : "This agent is still starting.")
            }
            let arriving = moving.filter { !shown.contains($0) }.compactMap(\.session)
            let working = arriving.filter(isWorking)
            if !confirmed, !working.isEmpty { return ask(moving, at: slot, working: working) }
        }
        // A tab with no session id yet can change column, for this run.
        for case .tab(let id) in moving { tabColumns[id] = column }
        var change = Change(before: state, after: state)
        change.after.place(moving.filter { if case .tab = $0 { false } else { true } }, in: column, at: slot, shown: shown, now: app.now())
        let arrived = moving.filter { !shown.contains($0) }
        if column == BoardState.done {
            change.finished = arrived.compactMap(\.session)
            change.closedTabs = change.finished.filter { app.openSessions.openTab(for: $0) != nil }.compactMap(session)
        } else {
            change.restored = arrived.compactMap(\.session).filter(app.overlay.isArchived)
        }
        guard change.after != change.before || !change.finished.isEmpty || !change.restored.isEmpty else { return refresh() }
        reapply(change)
        register(change, name: arrived.isEmpty ? "Reorder Cards" : "Move to \(target.name)", undoManager: undoManager)
        refresh()
        if !change.finished.isEmpty {
            clearSelection()
            say(change.finished.count == 1 ? "Moved to Done" : "\(change.finished.count) sessions moved to Done",
                undo: undoManager != nil)
        }
    }

    private func ask(_ cards: [BoardCardID], at slot: BoardState.Slot, working: [SessionKey]) {
        question = DoneQuestion(cards: cards, slot: slot, working: working.map(title), named: Set(working),
                                uncertain: working.contains { key in
                                    app.openSessions.openTab(for: key).map { $0.activity != .running } ?? true })
    }

    func answerDone(_ question: DoneQuestion, undoManager: UndoManager?) {
        self.question = nil
        // One given work while the question was up was not in it.
        let working = question.cards.compactMap(\.session).filter(isWorking)
        guard question.named.isSuperset(of: working) else { return ask(question.cards, at: question.slot, working: working) }
        move(question.cards, to: BoardState.done, at: question.slot, undoManager: undoManager, confirmed: true)
    }

    private func isWorking(_ key: SessionKey) -> Bool {
        guard let tab = app.openSessions.openTab(for: key) else {
            return !key.host.isLocal && app.openSessions.remoteTabs.hasRun(sessionID: key.id, host: key.host)
        }
        // Cut off from its host, it works on there and nothing here says so.
        if tab.cutOffWhileRunning { return true }
        if app.openSessions.isAtRestNow(tab) { app.openSessions.settleNow(tab) }
        return (tab.hasLiveProcess && tab.activity == .running) || app.openSessions.chipMayBeRunning(tab)
    }

    private func title(_ key: SessionKey) -> String { session(key).map(app.displayTitle) ?? Session.untitled }

    private func closeTab(_ key: SessionKey) {
        if let tab = app.openSessions.openTab(for: key) { app.openSessions.closeTab(tab.id) }
    }

    /// Stop a session's agent and close its tab. The card is in Done once
    /// both are gone; if the agent won't stop, it goes back.
    private func finish(_ key: SessionKey) {
        finishing[key]?.cancel()
        if !key.host.isLocal, app.openSessions.remoteTabs.hasRun(sessionID: key.id, host: key.host) {
            app.openSessions.remoteTabs.stopSession(sessionID: key.id, host: key.host)
        } else {
            closeTab(key)
        }
        func archivable() -> Bool { session(key).map { app.archiveBlocker($0) == nil } ?? true }
        guard !archivable() else { return }
        let deadline = ContinuousClock.now + finishTimeout
        finishing[key] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled else { return }
                if self.session(key).map({ self.app.archiveBlocker($0) == nil }) ?? true {
                    self.finishing[key] = nil
                    return self.refresh()
                }
                if ContinuousClock.now > deadline {
                    self.finishing[key] = nil
                    self.refresh()
                    return self.say("“\(self.title(key))” didn’t stop, so it isn’t in Done.")
                }
            }
        }
    }

    /// The tabs among these cards that can close without stopping work.
    func closableTabs(_ cards: [BoardCardID]) -> [SessionKey] {
        cards.compactMap(\.session).filter { app.openSessions.openTab(for: $0) != nil && !isWorking($0) }
    }

    /// Close tabs, keeping their cards where they are.
    func closeTabs(_ keys: [SessionKey], undoManager: UndoManager?) {
        // One card is the tab strip's own close, which asks when it's working.
        if keys.count == 1, isWorking(keys[0]), let tab = app.openSessions.openTab(for: keys[0]) {
            // Cut off from its host, the strip's close stops it unasked.
            if tab.cutOffWhileRunning { app.openSessions.pendingRemoteCloseTabID = tab.id } else { app.openSessions.requestClose(tabID: tab.id) }
            return
        }
        let closing = closableTabs(keys.map(BoardCardID.session))
        guard !closing.isEmpty else { return }
        var change = Change(before: state, after: state)
        change.closedTabs = closing.compactMap(session)
        // Closed here, a card kept for later stays where it is; one in
        // progress is done.
        for key in closing where change.after.placements[key] == nil {
            guard let column = snapshot.column(of: .session(key))?.id, column != BoardState.inProgress else { continue }
            change.after.placements[key] = column
        }
        for key in closing { change.after.closed(key, now: app.now()) }
        reapply(change)
        register(change, name: closing.count == 1 ? "Close Tab" : "Close Tabs", undoManager: undoManager)
        refresh()
        say(closing.count == 1 ? "Tab closed"
            : "\(closing.count) tabs closed", undo: undoManager != nil)
    }

    private func arrange(_ name: String, undoManager: UndoManager?, _ edit: (inout BoardState) -> Void) {
        var change = Change(before: state, after: state)
        edit(&change.after)
        guard change.after != change.before else { return }
        save(change.after)
        register(change, name: name, undoManager: undoManager)
        refresh()
    }

    // MARK: Columns

    func addColumn() {
        finishRenaming(nil, undoManager: nil)
        // Saved only once it is named: until then nothing has been added.
        renaming = Renaming(column: "", isNew: true)
    }

    /// The name field's Return (or losing the keyboard), or Esc with nil.
    /// `opening`: the field that says so; it only ever finishes itself.
    func finishRenaming(_ name: String?, opening: UUID? = nil, undoManager: UndoManager?) {
        guard let renaming, opening == nil || opening == renaming.id else { return }
        self.renaming = nil
        guard let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return }
        if renaming.isNew {
            arrange("Add Column", undoManager: undoManager) { $0.addColumn(named: name) }
        } else {
            arrange("Rename Column", undoManager: undoManager) { state in
                if let at = state.columns.firstIndex(where: { $0.id == renaming.column }) { state.columns[at].name = name }
            }
        }
    }

    func deleteColumn(_ id: String, undoManager: UndoManager?) {
        guard let column = snapshot.columns.first(where: { $0.id == id }), column.canDelete else { return }
        let count = (placedCards(now: app.now())[id] ?? []).count
        arrange("Delete Column", undoManager: undoManager) { $0.deleteColumn(id) }
        for (tab, at) in tabColumns where at == id { tabColumns[tab] = nil }
        let start = state.columns.first { $0.id == BoardState.later }?.name ?? "Later"
        say("Column “\(column.name)” deleted." + (count == 0 ? "" : count == 1 ? " Its card moved to \(start)."
            : " Its \(count) cards moved to \(start)."), undo: undoManager != nil)
    }

    func moveColumn(_ id: String, to index: Int, undoManager: UndoManager?) {
        arrange("Move Column", undoManager: undoManager) { $0.moveColumn(id, to: index) }
    }

    /// As a person asks for it, from the page: the others make room.
    func showColumn(_ id: String, _ show: Bool) {
        guard state.columns.contains(where: { $0.id == id && $0.collapsed == show }) else { return }
        withAnimation(.easeInOut(duration: 0.2)) { toggleCollapsed(id) }
    }

    func showAllColumns() {
        withAnimation(.easeInOut(duration: 0.2)) {
            adjust { state in for index in state.columns.indices { state.columns[index].collapsed = false } }
        }
    }

    func toggleCollapsed(_ id: String) {
        if composer?.column == id { keepUnfinished() }
        if let column = snapshot.columns.first(where: { $0.id == id }) { selection.subtract(column.cards.map(\.id)) }
        adjust { state in
            if let at = state.columns.firstIndex(where: { $0.id == id }) { state.columns[at].collapsed.toggle() }
        }
    }

    func toggleLastMessages(_ id: String) {
        adjust { state in
            if let at = state.columns.firstIndex(where: { $0.id == id }) { state.columns[at].showsLastMessages.toggle() }
        }
    }

    /// A click on a project shows it alone, and on the one shown alone, all
    /// of them again. ⌘-click adds it or takes it out, as on cards.
    func toggleFilter(_ project: ProjectKey, adding: Bool) {
        filter = adding ? filter.symmetricDifference([project]) : filter == [project] ? [] : [project]
    }

    func toggleGrouping() { adjust { $0.groupsByProject.toggle() } }

    func toggleHidesEmptyColumns() {
        withAnimation(.easeInOut(duration: 0.2)) { adjust { $0.hidesEmptyColumns.toggle() } }
    }

    var allProjectsFolded: Bool {
        !snapshot.projects.isEmpty && snapshot.projects.allSatisfy(state.foldedProjects.contains)
    }

    var anyProjectFolded: Bool {
        snapshot.projects.contains(where: state.foldedProjects.contains)
    }

    func collapseAllProjects() {
        withAnimation(.easeOut(duration: 0.2)) { fold(Set(snapshot.projects)) }
    }

    func expandAllProjects() {
        withAnimation(.easeOut(duration: 0.2)) { fold([]) }
    }

    func scrollToColumn(_ id: String) {
        geometry.reveal(.column(id))
    }

    func toggleProject(_ project: ProjectKey) {
        fold(state.foldedProjects.symmetricDifference([project]))
    }

    /// ⌥-click on a project's bar, as on a disclosure triangle in Finder:
    /// every project goes the way this one does.
    func toggleAllProjects(like project: ProjectKey) {
        fold(state.foldedProjects.contains(project) ? [] : Set(snapshot.projects))
    }

    func foldOthers(than project: ProjectKey) { fold(Set(snapshot.projects).subtracting([project])) }

    private func fold(_ projects: Set<ProjectKey>) {
        selection = selection.filter { id in snapshot.card(id)?.project.map { !projects.contains($0) } ?? true }
        adjust { $0.foldedProjects = projects }
    }

    // MARK: Cards written here

    /// Where a new card's agent would run, unless the person picks another.
    private var defaultProject: ProjectKey? {
        app.launcherDefaultProjectKey.flatMap { app.canStartSession(on: $0.host) ? $0 : nil } ?? projectChoices.first
    }

    var projectChoices: [ProjectKey] {
        app.visibleRowProjects.map(\.key).filter { app.canStartSession(on: $0.host) }
    }

    func agents(for project: ProjectKey?) -> [Agent] { app.agents(on: project?.host ?? .local) }

    func compose(in column: String, project: ProjectKey? = nil, atTop: Bool = false) {
        // The project they are looking at, also when nothing can start there
        // now: a message must not go to another one unasked.
        let project = project ?? (filter.count == 1 ? filter.first : nil) ?? defaultProject
        keepUnfinished()
        composer = Composer(column: column, project: project, agent: agents(for: project).first ?? .claude, atTop: atTop,
                            outcome: column != BoardState.later && state.sendsNewMessages ? .send : .draft)
        unfoldComposer()
    }

    /// From a project's bar, which is in no column: where work goes, or the
    /// first column in sight.
    func compose(for project: ProjectKey) {
        let shown = snapshot.columns.filter { !$0.collapsed && $0.id != BoardState.done }
        guard let column = shown.first(where: { $0.id == BoardState.inProgress }) ?? shown.first else { return }
        compose(in: column.id, project: project)
    }

    /// What can be done with a written message.
    enum Outcome: Equatable { case draft, send, schedule(Date) }

    /// Schedule was chosen: at the time it had, or the next full hour. The
    /// clock beside the button then has it, and that is where it is changed.
    func chooseSchedule() {
        guard let composer else { return }
        if case .schedule = composer.outcome { return }
        let soon = app.now().addingTimeInterval(1800)
        self.composer?.outcome = .schedule(Calendar.current.nextDate(after: soon, matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? soon)
    }

    // MARK: A message by keyboard

    /// Our own ⇥: the Mac's goes to buttons only with a system setting on.
    private var controls: [Control] {
        guard let composer else { return [] }
        let scheduled = if case .schedule = composer.outcome { true } else { false }
        return [.agent] + (composerNamesProject || composer.expanded ? [.project] : []) + (scheduled ? [.time] : []) + [.action]
    }

    func moveControl(by step: Int) {
        let stops = [nil] + controls.map(Optional.some)
        let at = stops.firstIndex(of: composer?.control) ?? 0
        composer?.control = stops[(at + step + stops.count) % stops.count]
    }

    func changeControl(by step: Int) {
        guard let composer, let control = composer.control else { return }
        func next<T: Equatable>(_ all: [T], _ now: T?) -> T? {
            guard !all.isEmpty else { return nil }
            guard let at = all.firstIndex(where: { $0 == now }) else { return all.first }
            return all[(at + step + all.count) % all.count]
        }
        switch control {
        case .agent: if let agent = next(agents(for: composer.project), composer.agent) { self.composer?.agent = agent }
        case .project: if let project = next(projectChoices, composer.project) { chooseProject(project) }
        case .time: self.composer?.picksTime = true
        case .action:
            let now = switch composer.outcome { case .draft: 0; case .send: 1; case .schedule: 2 }
            switch next([0, 1, 2], now) {
            case 0: self.composer?.outcome = .draft
            case 1: self.composer?.outcome = .send
            default: chooseSchedule()
            }
        }
    }

    func pressControl(undoManager: UndoManager?) {
        switch composer?.control {
        case .time: composer?.picksTime = true
        case .action: commitComposer(undoManager: undoManager)
        case .agent, .project, nil: composer?.control = nil   // chosen: back to the text
        }
    }

    /// A step in the calendar: a day or a week, or half an hour.
    func moveTime(_ direction: Direction) {
        guard let composer, composer.picksTime else { return }
        let date = if case .schedule(let date) = composer.outcome { date } else { app.now() }
        let step = direction == .left || direction == .up ? -1 : 1, across = direction == .left || direction == .right
        guard !composer.picksHour || !across else { self.composer?.picksHour = direction == .right; return }
        self.composer?.outcome = .schedule(Self.moved(date, days: composer.picksHour ? 0 : across ? step : 7 * step,
                                                      halfHours: composer.picksHour ? step : 0, now: app.now()))
    }

    func chooseProject(_ key: ProjectKey) {
        composer?.project = key
        // The other machine may not have the same agents.
        let agents = agents(for: key)
        if let agent = composer?.agent, !agents.contains(agent), let first = agents.first { composer?.agent = first }
        unfoldComposer()
    }

    /// `date` moved in the calendar, never into the past: that day's next
    /// half hour instead, and no move at all to a day that is over.
    static func moved(_ date: Date, days: Int = 0, halfHours: Int = 0, now: Date) -> Date {
        let calendar = Calendar.current
        guard let day = calendar.date(byAdding: .day, value: days, to: date),
              let moved = calendar.date(byAdding: .minute, value: halfHours * 30, to: day) else { return date }
        if moved > now { return moved }
        guard days != 0, calendar.isDate(moved, inSameDayAs: now) else { return date }
        let half = 1800.0
        return Date(timeIntervalSince1970: (now.timeIntervalSince1970 / half).rounded(.down) * half + half)
    }

    /// A panel of the page's has the keyboard.
    var panelOpen: Bool { displayPresented || composer?.picksTime == true }

    /// The box closes without its button (Esc, or another box opening): what
    /// is in it is kept as a draft, never thrown away. Whatever was chosen in
    /// the menu, nothing is sent or scheduled by this. A message with a time
    /// keeps it only as it was: changed, it may be half written, and must not
    /// go out by itself.
    /// True when there was something to keep.
    @discardableResult
    private func keepUnfinished() -> Bool {
        guard let composer else { return false }
        // A draft belongs to a project; one is better than losing the text.
        if composer.project == nil {
            self.composer?.project = projectChoices.first ?? ProjectKey(host: .local, path: NSHomeDirectory())
        }
        let text = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let was = composer.editing.flatMap { id in state.planned.first { $0.id == id } }
        let same = was.map { $0.text == text && $0.project == composer.project && $0.agent == composer.agent } ?? false
        commitComposer(same ? was?.sendsAt.map(Outcome.schedule) ?? .draft : .draft, undoManager: nil)
        self.composer = nil
        // Emptied, it keeps its words but not its time.
        if text.isEmpty, let was, was.sendsAt != nil { removeSchedule(was.id, undoManager: nil) }
        if !same, was?.sendsAt != nil { say("Not scheduled any more. It’s a draft now.") }
        return !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Temple is quitting: a message still in the box is there as a draft next
    /// time. Everything else was saved as it was made.
    func prepareForQuit() { keepUnfinished() }

    /// ×: a new message is dropped, with a way back; a draft being edited
    /// stays as it was.
    func discardWriting(undoManager: UndoManager?) {
        guard let composer else { return }
        let before = Set(state.planned.map(\.id))
        if composer.editing == nil { commitComposer(.draft, undoManager: nil) }
        self.composer = nil
        let dropped = state.planned.map(\.id).filter { !before.contains($0) }
        if !dropped.isEmpty { deleteCards(dropped, undoManager: undoManager) }
    }

    /// A card is never written inside a collapsed project.
    func unfoldComposer() {
        guard snapshot.grouped, let project = composer?.project, state.foldedProjects.contains(project) else { return }
        toggleProject(project)
    }

    func edit(_ id: String) {
        guard composer?.editing != id else { return }
        keepUnfinished()
        guard let card = state.planned.first(where: { $0.id == id }), !starting.values.contains(id) else { return }
        composer = Composer(column: card.column, editing: id, text: card.text, project: card.project, agent: card.agent,
                            outcome: card.sendsAt.map(Outcome.schedule) ?? .draft)
    }

    /// Does what the button says, or `instead`.
    func commitComposer(_ instead: Outcome? = nil, undoManager: UndoManager?) {
        guard let written = composer, let project = written.project else { return }
        let text = written.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var outcome = instead ?? written.outcome
        // Its button pressed once that time is past: now, not a missed one.
        if instead == nil, case .schedule(let date) = outcome { outcome = .schedule(max(date, app.now())) }
        composer = nil
        if let editing = written.editing {
            arrange("Edit Card", undoManager: undoManager) { state in
                guard let at = state.planned.firstIndex(where: { $0.id == editing }) else { return }
                state.planned[at].text = text; state.planned[at].project = project; state.planned[at].agent = written.agent
                state.planned[at].missedAt = nil
                switch outcome {
                case .schedule(let date): state.planned[at].sendsAt = date
                // Also when it can't go now: not later by itself, then.
                case .draft, .send: state.planned[at].sendsAt = nil
                }
            }
            if outcome == .send { start(editing) }
            armSchedule()
            return
        }
        // The next new message starts with what was done with this one. A
        // time is for one message, and Later is for what is not sent.
        if instead == nil, written.column != BoardState.later {
            if outcome == .send { adjust { $0.sendsNewMessages = true } }
            if outcome == .draft { adjust { $0.sendsNewMessages = false } }
        }
        var card = BoardState.Planned(text: text, project: project, agent: written.agent, column: written.column, createdAt: app.now())
        if case .schedule(let date) = outcome { card.sendsAt = date }
        let shown = order(in: written.column, placedCards(now: app.now()))
        arrange("New Session", undoManager: undoManager) { state in
            state.planned.append(card)
            state.place([.planned(card.id)], in: written.column, at: written.atTop ? .top : .bottom, shown: shown)
        }
        select(.planned(card.id))
        if outcome == .send { start(card.id) }
        armSchedule()
    }

    // MARK: Scheduled messages

    func removeSchedule(_ id: String, undoManager: UndoManager?) {
        arrange("Remove Schedule", undoManager: undoManager) { state in
            guard let at = state.planned.firstIndex(where: { $0.id == id }) else { return }
            state.planned[at].sendsAt = nil
        }
        armSchedule()
    }

    /// Looks again at least once a minute while anything is scheduled: a
    /// timer set for the hour itself is late after a sleep or a clock change,
    /// and a host that is away may be back. Runs with the page closed too.
    func armSchedule(after least: TimeInterval = 0) {
        scheduleTimer?.invalidate(); scheduleTimer = nil
        guard let next = state.planned.filter({ !starting.values.contains($0.id) }).compactMap(\.sendsAt).min() else { return }
        let wait = next.timeIntervalSince(app.now())
        let timer = Timer(timeInterval: max(least, wait <= 0 ? (least > 0 ? least : 60) : min(wait, 60), 0.05), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendDue() }
        }
        RunLoop.main.add(timer, forMode: .common)
        scheduleTimer = timer
    }

    /// Each is sent once: its time comes off before its agent starts, so one
    /// that can't run is a draft again, not a loop. One whose host is away
    /// stays scheduled.
    func sendDue() {
        // An agent started now would be stopped at once, its message spent:
        // it goes out at the next launch.
        guard !app.openSessions.isQuitting else { return }
        returnMissed()
        let now = app.now()
        for card in state.planned where !starting.values.contains(card.id) {
            guard let date = card.sendsAt, date <= now, app.canStartSession(on: card.project.host) else { continue }
            // Being rewritten: sent when that is done.
            if composer?.editing == card.id { continue }
            start(card.id, due: true)
        }
        armSchedule()
    }

    /// How late one may still go out by itself: over a restart, or a short
    /// sleep. Later than that the day has moved on without it.
    static let lateness: TimeInterval = 600

    /// Those whose time went by with Temple closed, the Mac asleep or their
    /// host away are drafts again, and the person is told (`missed`).
    func returnMissed() {
        let late = Set(state.planned.filter { card in
            guard let date = card.sendsAt, !starting.values.contains(card.id), composer?.editing != card.id else { return false }
            return app.now().timeIntervalSince(date) > Self.lateness
        }.map(\.id))
        guard !late.isEmpty else { return }
        adjust { state in
            for at in state.planned.indices where late.contains(state.planned[at].id) {
                state.planned[at].missedAt = state.planned[at].sendsAt
                state.planned[at].sendsAt = nil
            }
        }
    }

    /// Not sent, and the person has not said they know.
    var missed: [BoardState.Planned] {
        let starting = Set(starting.values)
        return state.planned.filter { $0.missedAt != nil && !starting.contains($0.id) }
    }

    func dismissMissed() {
        let known = Set(missed.map(\.id))
        adjust { state in for at in state.planned.indices where known.contains(state.planned[at].id) { state.planned[at].missedAt = nil } }
    }

    /// The Board with them selected, wherever they are on it.
    func showMissed() {
        let cards = missed
        guard !cards.isEmpty else { return }
        app.showBoard()
        if !filter.isEmpty, !cards.allSatisfy({ filter.contains($0.project) }) { filter = [] }
        dismissMissed()
        for card in cards {
            if let column = snapshot.column(of: .planned(card.id)), column.collapsed { toggleCollapsed(column.id) }
            if snapshot.grouped, state.foldedProjects.contains(card.project) { toggleProject(card.project) }
        }
        clearSelection()
        for card in cards { select(.planned(card.id), .command) }
        show(.planned(cards[0].id))
    }

    /// Parses a user-typed clock time (e.g. "2:28 AM", "14:28", "2:28", "2pm")
    /// onto `day`'s calendar date. Returns nil when unparseable or at/before `now`.
    static func parseScheduleTime(_ raw: String, on day: Date, now: Date, calendar: Calendar = .current) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        var body = trimmed
        var meridiem: String?
        if body.hasSuffix("am") || body.hasSuffix("pm") {
            meridiem = String(body.suffix(2))
            body = String(body.dropLast(2)).trimmingCharacters(in: .whitespaces)
        } else if body.hasSuffix("a") || body.hasSuffix("p") {
            meridiem = body.hasSuffix("a") ? "am" : "pm"
            body = String(body.dropLast()).trimmingCharacters(in: .whitespaces)
        }
        let hour: Int
        let minute: Int
        var hasLeadingZero = false
        let normalized = body.replacingOccurrences(of: ".", with: ":")
        if normalized.contains(":") {
            let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) else { return nil }
            hasLeadingZero = parts[0].count == 2 && parts[0].hasPrefix("0")
            hour = h; minute = m
        } else if normalized.allSatisfy(\.isNumber) {
            if normalized.count <= 2, let h = Int(normalized) {
                hasLeadingZero = normalized.count == 2 && normalized.hasPrefix("0")
                hour = h; minute = 0
            } else if normalized.count == 3 || normalized.count == 4,
                      let h = Int(normalized.dropLast(2)), let m = Int(normalized.suffix(2)) {
                hasLeadingZero = normalized.count == 4 && normalized.hasPrefix("0")
                hour = h; minute = m
            } else {
                return nil
            }
        } else {
            return nil
        }
        guard (0...59).contains(minute) else { return nil }
        let hour24: Int
        if let meridiem {
            guard (1...12).contains(hour) else { return nil }
            hour24 = meridiem == "am" ? (hour == 12 ? 0 : hour) : (hour == 12 ? 12 : hour + 12)
        } else {
            guard (0...23).contains(hour) else { return nil }
            if hour == 0 || hour > 12 || hasLeadingZero {
                hour24 = hour
            } else {
                // Ambiguous 1-12 without AM/PM: preserve the current day's AM/PM first,
                // or choose the next upcoming half of the day if the current one is past.
                let basePM = calendar.component(.hour, from: day) >= 12
                let sameHalf = basePM ? (hour == 12 ? 12 : hour + 12) : (hour == 12 ? 0 : hour)
                let otherHalf = basePM ? (hour == 12 ? 0 : hour) : (hour == 12 ? 12 : hour + 12)
                if let candidate = calendar.date(bySettingHour: sameHalf, minute: minute, second: 0, of: day), candidate > now {
                    return candidate
                }
                hour24 = otherHalf
            }
        }
        guard let candidate = calendar.date(bySettingHour: hour24, minute: minute, second: 0, of: day),
              candidate > now else { return nil }
        return candidate
    }

    /// "Today", "Tomorrow", or "Mon, Jan 5".
    static func dayLabel(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return "Today" }
        if let next = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: next) { return "Tomorrow" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "Today, 3:00 PM", "Tomorrow, 9:00 AM", "Mon, Jan 5, 9:00 AM".
    static func when(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        "\(dayLabel(date, now: now, calendar: calendar)), \(date.formatted(date: .omitted, time: .shortened))"
    }

    /// `when` for a narrow place: Today and Tomorrow as they are, and a day
    /// of one's own choosing without its weekday.
    static func shortWhen(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: date)).day ?? 0
        guard !(0...1).contains(days) else { return when(date, now: now, calendar: calendar) }
        return "\(date.formatted(.dateTime.month(.abbreviated).day())), \(date.formatted(date: .omitted, time: .shortened))"
    }

    /// The times offered without a picker.
    static func suggestedTimes(now: Date, calendar: Calendar = .current) -> [(name: String, date: Date)] {
        var times = [(name: "In 1 hour", date: now.addingTimeInterval(3600))]
        func at(_ hour: Int, _ day: Date) -> Date? { calendar.date(bySettingHour: hour, minute: 0, second: 0, of: day) }
        if let evening = at(18, now), evening.timeIntervalSince(now) > 3600 { times.append((name: "This evening", date: evening)) }
        if let day = calendar.date(byAdding: .day, value: 1, to: now), let morning = at(9, day) {
            times.append((name: "Tomorrow morning", date: morning))
        }
        return times
    }

    /// Whether the box must say which project: where the page already does,
    /// it doesn't.
    var composerNamesProject: Bool { !snapshot.grouped && filter.count != 1 }

    /// Esc in a field: a column's name stays as it was, a message is kept as
    /// a draft.
    /// The large box goes back to the small one, with what was written.
    func stopWriting() {
        if renaming == nil, composer?.expanded == true { composer?.expanded = false; return }
        if renaming != nil { renaming = nil }
        else if composer != nil { keepUnfinished() }
        else if searchPresented || isSearching { closeSearch() }
    }

    func deleteCards(_ ids: [String], undoManager: UndoManager?) {
        arrange(ids.count == 1 ? "Delete Draft" : "Delete Drafts", undoManager: undoManager) { $0.deletePlanned(Set(ids)) }
        say(ids.count == 1 ? "Draft deleted" : "\(ids.count) drafts deleted", undo: undoManager != nil)
    }

    // MARK: Notices

    private func say(_ text: String, undo: Bool = false) {
        serial += 1
        let said = Notice(text: text, offersUndo: undo, serial: serial)
        notice = said
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled, self?.notice == said else { return }
            self?.notice = nil
        }
    }
}
