import Foundation
import TempleCore

/// One card on the Board: a session, a card written down but not started, or
/// a tab whose agent has not told Temple its session id yet.
public enum BoardCardID: Hashable, Sendable {
    case session(SessionKey)
    case planned(String)
    /// Never saved: a tab lives as long as this run.
    case tab(UUID)

    public var session: SessionKey? { if case .session(let key) = self { key } else { nil } }
    public var planned: String? { if case .planned(let id) = self { id } else { nil } }
}

/// What the person arranged on the Board (ADR-071): its columns, which card
/// they put where, and the cards not started yet. The sessions themselves
/// stay `session_state` rows; nothing here is a fact about one.
///
/// Saved as one JSON value in `ui_state`, as the sidebar's hand-made order
/// is, so the page can be changed or dropped without a schema change.
struct BoardState: Codable, Equatable {
    /// The columns every board has. They can be renamed and moved, not deleted:
    /// cards nobody placed have to go somewhere, and Done is the archive.
    /// Needs Reply and Blocked can be deleted: what would land in Needs Reply
    /// is then in Later.
    static let inProgress = "in_progress", needsReply = "needs_reply", blocked = "blocked", later = "later", done = "done"
    static let fixed: Set<String> = [inProgress, later, done]

    struct Column: Codable, Equatable, Identifiable {
        var id: String
        var name: String
        var collapsed = false
        var showsLastMessages = true
        /// The order the person gave its cards, top first; empty until they
        /// arrange it, and then the column goes by last use.
        var order: [BoardCardID] = []

        init(id: String, name: String) { self.id = id; self.name = name }

        enum CodingKeys: String, CodingKey {
            case id, name, collapsed, order
            case showsLastMessages = "shows_last_messages"
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            collapsed = try values.decodeIfPresent(Bool.self, forKey: .collapsed) ?? false
            showsLastMessages = try values.decodeIfPresent(Bool.self, forKey: .showsLastMessages) ?? true
            order = try values.decodeIfPresent([SavedCard].self, forKey: .order)?.compactMap(\.id) ?? []
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            try values.encode(name, forKey: .name)
            try values.encode(collapsed, forKey: .collapsed)
            try values.encode(showsLastMessages, forKey: .showsLastMessages)
            try values.encode(order.compactMap(SavedCard.init), forKey: .order)
        }
    }

    /// A card written on the Board whose agent has not been started: `text`
    /// is what the agent will be told first.
    struct Planned: Codable, Equatable, Identifiable {
        var id: String
        var text: String
        var project: ProjectKey
        var agent: Agent
        var column: String
        var createdAt: Date
        /// When Temple sends it by itself; nil in a draft.
        var sendsAt: Date?
        /// The time it had, when that went by without it being sent. The
        /// person has not been told until this is nil again.
        var missedAt: Date?

        enum CodingKeys: String, CodingKey {
            case id, text, host, directory, agent, column
            case createdAt = "created_at", sendsAt = "sends_at", missedAt = "missed_at"
        }

        init(id: String = UUID().uuidString.lowercased(), text: String, project: ProjectKey, agent: Agent,
             column: String, createdAt: Date, sendsAt: Date? = nil) {
            self.id = id; self.text = text; self.project = project; self.agent = agent
            self.column = column; self.createdAt = createdAt; self.sendsAt = sendsAt
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            text = try values.decode(String.self, forKey: .text)
            project = ProjectKey(host: HostID(rawValue: try values.decodeIfPresent(String.self, forKey: .host) ?? ""),
                                 path: try values.decode(String.self, forKey: .directory))
            agent = try values.decode(Agent.self, forKey: .agent)
            column = try values.decodeIfPresent(String.self, forKey: .column) ?? BoardState.later
            createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt) ?? .distantPast
            sendsAt = try values.decodeIfPresent(Date.self, forKey: .sendsAt)
            missedAt = try values.decodeIfPresent(Date.self, forKey: .missedAt)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(id, forKey: .id)
            try values.encode(text, forKey: .text)
            try values.encode(project.host.rawValue, forKey: .host)
            try values.encode(project.path, forKey: .directory)
            try values.encode(agent, forKey: .agent)
            try values.encode(column, forKey: .column)
            try values.encode(createdAt, forKey: .createdAt)
            try values.encodeIfPresent(sendsAt, forKey: .sendsAt)
            try values.encodeIfPresent(missedAt, forKey: .missedAt)
        }
    }

    /// A message given to an agent, kept until the session's transcript shows
    /// it arrived: an agent that starts and ends without taking it (a login
    /// that ran out) must not be the end of the only copy.
    struct Sent: Codable, Equatable {
        var key: SessionKey
        var message: Planned

        enum CodingKeys: String, CodingKey { case sessionID = "session_id", host, message }

        init(key: SessionKey, message: Planned) { self.key = key; self.message = message }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            key = SessionKey(id: try values.decode(String.self, forKey: .sessionID),
                             host: HostID(rawValue: try values.decode(String.self, forKey: .host)))
            message = try values.decode(Planned.self, forKey: .message)
        }

        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(key.id, forKey: .sessionID)
            try values.encode(key.host.rawValue, forKey: .host)
            try values.encode(message, forKey: .message)
        }
    }

    /// A session as saved.
    private struct SavedSession: Codable {
        var sessionID: String
        var host: String
        enum CodingKeys: String, CodingKey { case sessionID = "session_id", host }
    }

    /// A project as saved.
    private struct SavedProject: Codable {
        var host: String
        var directory: String
    }

    var columns: [Column] = BoardState.shippedColumns
    /// The column a person put each session in. A session with none goes by
    /// last use (`column(of:)`).
    var placements: [SessionKey: String] = [:]
    /// When each session in Done got there: closed or moved there by hand.
    var doneAt: [SessionKey: Date] = [:]
    var planned: [Planned] = []
    var sent: [Sent] = []
    /// Sessions whose agent's last reply asks the person something, as last
    /// read: kept so their cards are in place when the Board next opens.
    var asking: Set<SessionKey> = []
    /// What the button under a new message does: the one of the two the
    /// person chose last.
    var sendsNewMessages = false
    var groupsByProject = true
    /// Hide columns that currently have zero cards (except during drag/compose).
    var hidesEmptyColumns = false
    /// Projects collapsed while the Board is grouped by project: a project is
    /// one panel across every column, so it folds as one.
    var foldedProjects: Set<ProjectKey> = []

    static let shippedColumns = [Column(id: inProgress, name: "In Progress"), Column(id: needsReply, name: "Needs Reply"),
                                 Column(id: blocked, name: "Blocked"), Column(id: later, name: "Later"), Column(id: done, name: "Done")]

    init() {}

    // MARK: Saved form

    /// A card as saved: `{"session_id", "host"}` or `{"planned_id"}`.
    private struct SavedCard: Codable {
        var sessionID: String?
        var host: String?
        var plannedID: String?
        var column: String?
        var doneAt: Date?

        enum CodingKeys: String, CodingKey {
            case host, column
            case sessionID = "session_id", plannedID = "planned_id", doneAt = "done_at"
        }

        init?(_ card: BoardCardID) {
            switch card {
            case .session(let key): sessionID = key.id; host = key.host.rawValue
            case .planned(let id): plannedID = id
            case .tab: return nil
            }
        }

        init(_ key: SessionKey, column: String, doneAt: Date?) {
            sessionID = key.id; host = key.host.rawValue; self.column = column; self.doneAt = doneAt
        }

        var id: BoardCardID? {
            if let sessionID { return .session(SessionKey(id: sessionID, host: HostID(rawValue: host ?? ""))) }
            return plannedID.map(BoardCardID.planned)
        }
    }

    enum CodingKeys: String, CodingKey {
        case columns, placements, planned, sent, asking
        case sendsNewMessages = "sends_new_messages"
        case groupsByProject = "groups_by_project", hidesEmptyColumns = "hides_empty_columns", foldedProjects = "folded_projects"
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        columns = try values.decodeIfPresent([Column].self, forKey: .columns) ?? Self.shippedColumns
        for (index, shipped) in Self.shippedColumns.enumerated()
        where Self.fixed.contains(shipped.id) && !columns.contains(where: { $0.id == shipped.id }) {
            columns.insert(shipped, at: min(index, columns.count))
        }
        for saved in try values.decodeIfPresent([SavedCard].self, forKey: .placements) ?? [] {
            if case .session(let key)? = saved.id, let column = saved.column { placements[key] = column; doneAt[key] = saved.doneAt }
        }
        planned = try values.decodeIfPresent([Planned].self, forKey: .planned) ?? []
        sent = try values.decodeIfPresent([Sent].self, forKey: .sent) ?? []
        asking = Set((try values.decodeIfPresent([SavedSession].self, forKey: .asking) ?? [])
            .map { SessionKey(id: $0.sessionID, host: HostID(rawValue: $0.host)) })
        sendsNewMessages = try values.decodeIfPresent(Bool.self, forKey: .sendsNewMessages) ?? false
        groupsByProject = try values.decodeIfPresent(Bool.self, forKey: .groupsByProject) ?? true
        hidesEmptyColumns = try values.decodeIfPresent(Bool.self, forKey: .hidesEmptyColumns) ?? false
        foldedProjects = Set((try values.decodeIfPresent([SavedProject].self, forKey: .foldedProjects) ?? [])
            .map { ProjectKey(host: HostID(rawValue: $0.host), path: $0.directory) })
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(columns, forKey: .columns)
        try values.encode(placements.sorted { $0.key < $1.key }.map { SavedCard($0.key, column: $0.value, doneAt: doneAt[$0.key]) }, forKey: .placements)
        try values.encode(planned, forKey: .planned)
        try values.encode(sent, forKey: .sent)
        try values.encode(asking.sorted().map { SavedSession(sessionID: $0.id, host: $0.host.rawValue) }, forKey: .asking)
        try values.encode(sendsNewMessages, forKey: .sendsNewMessages)
        try values.encode(groupsByProject, forKey: .groupsByProject)
        try values.encode(hidesEmptyColumns, forKey: .hidesEmptyColumns)
        try values.encode(foldedProjects.map { SavedProject(host: $0.host.rawValue, directory: $0.path) }
            .sorted { ($0.host, $0.directory) < ($1.host, $1.directory) }, forKey: .foldedProjects)
    }

    static func decode(_ text: String) throws -> BoardState {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BoardState.self, from: Data(text.utf8))
    }

    func encoded() throws -> String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    // MARK: Where a card is

    /// How long a session stays in Done.
    static let recentWindow: TimeInterval = 7 * 24 * 3600
    /// How long an open session nobody placed is in progress after its last
    /// use: Friday's work is still there on Monday.
    static let quietAfter: TimeInterval = 3 * 24 * 3600

    /// What decides an unplaced session's column.
    struct Facts {
        var archived = false
        /// When the person archived it; nil when Temple did, or before Temple
        /// kept the date.
        var archivedAt: Date?
        var lastUsed: Date
        var hasTab = false
        /// The person gave it a colour: it matters, so it doesn't go quiet.
        var marked = false
        /// The agent's last reply asks the person something.
        var asks = false
    }

    /// The column a session is in, or nil when it is not on the Board.
    ///
    /// Done is what the person finished with in the last week: moved there,
    /// its tab closed, or archived. Otherwise the column they put it in.
    /// Otherwise, with its tab open, In Progress until it has been quiet for
    /// three days, and then Needs Reply if its agent is left with a question,
    /// or Later.
    func column(of key: SessionKey, _ facts: Facts, now: Date) -> String? {
        if facts.archived {
            guard let at = facts.archivedAt, now.timeIntervalSince(at) < Self.recentWindow else { return nil }
            return Self.done
        }
        if let placed = placements[key], placed != Self.done, columns.contains(where: { $0.id == placed }) { return placed }
        guard facts.hasTab else {
            return now.timeIntervalSince(doneAt[key] ?? facts.lastUsed) < Self.recentWindow ? Self.done : nil
        }
        if facts.marked || now.timeIntervalSince(facts.lastUsed) < Self.quietAfter { return Self.inProgress }
        return facts.asks && columns.contains { $0.id == Self.needsReply } ? Self.needsReply : Self.later
    }

    /// A column's cards, top first: the order the person gave them, with
    /// cards that arrived since above it, the newest first.
    static func arranged(_ cards: [(id: BoardCardID, date: Date)], order: [BoardCardID]) -> [BoardCardID] {
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let arrived = cards.filter { rank[$0.id] == nil }.sorted { $0.date > $1.date }.map(\.id)
        return arrived + cards.map(\.id).filter { rank[$0] != nil }.sorted { rank[$0]! < rank[$1]! }
    }

    // MARK: Changes

    /// Where in a column cards land.
    enum Slot: Equatable {
        case top
        case bottom
        case before(BoardCardID)
    }

    /// Put cards in a column. `shown` is that column's whole list as it is on
    /// screen (unfiltered), which the new order is written from. Cards already
    /// there only change places: a session that got there by last use still
    /// leaves the same way.
    mutating func place(_ cards: [BoardCardID], in column: String, at slot: Slot, shown: [BoardCardID], now: Date = Date()) {
        guard let index = columns.firstIndex(where: { $0.id == column }) else { return }
        let moving = Set(cards), already = Set(shown)
        var list = shown.filter { !moving.contains($0) }
        let at: Int = switch slot {
        case .top: 0
        case .bottom: list.count
        case .before(let id): list.firstIndex(of: id) ?? list.count
        }
        list.insert(contentsOf: cards, at: at)
        for other in columns.indices { columns[other].order.removeAll(where: moving.contains) }
        columns[index].order = list
        for card in cards where !already.contains(card) {
            switch card {
            case .session(let key): placements[key] = column; doneAt[key] = column == Self.done ? now : nil
            case .planned(let id):
                if let at = planned.firstIndex(where: { $0.id == id }) { planned[at].column = column }
            case .tab: break
            }
        }
    }

    /// The session's tab was closed: the person is done with it, unless they
    /// put it somewhere to keep.
    /// `column`: where it was, for one nobody placed.
    mutating func closed(_ key: SessionKey, from column: String = inProgress, now: Date) {
        guard (placements[key] ?? column) == Self.inProgress else {
            if placements[key] == nil { placements[key] = column }
            return
        }
        placements[key] = Self.done; doneAt[key] = now
    }

    /// The session got new work from the person: answered, or taken up
    /// again. Blocked and the person's own columns keep their cards.
    mutating func workStarted(_ key: SessionKey) {
        guard let placed = placements[key], [Self.later, Self.needsReply, Self.done].contains(placed) else { return }
        placements[key] = nil; doneAt[key] = nil
        for index in columns.indices { columns[index].order.removeAll { $0 == .session(key) } }
    }

    /// A planned card became `key`. It keeps its place, unless it was in
    /// Later or Needs Reply, which starting it takes it out of.
    mutating func started(planned id: String, as key: SessionKey) {
        guard let card = planned.first(where: { $0.id == id }) else { return }
        planned.removeAll { $0.id == id }
        sent.append(Sent(key: key, message: card))
        let stays = ![Self.later, Self.needsReply, Self.done].contains(card.column)
            && columns.contains { $0.id == card.column }
        if stays { placements[key] = card.column }
        for index in columns.indices {
            guard let at = columns[index].order.firstIndex(of: .planned(id)) else { continue }
            if stays { columns[index].order[at] = .session(key) } else { columns[index].order.remove(at: at) }
        }
    }

    /// A new column, before Done when Done is last.
    @discardableResult
    mutating func addColumn(named name: String) -> String {
        let column = Column(id: "column-" + UUID().uuidString.lowercased(), name: name)
        columns.insert(column, at: columns.last?.id == Self.done ? columns.count - 1 : columns.count)
        return column.id
    }

    /// Its cards go to Later.
    mutating func deleteColumn(_ id: String) {
        guard !Self.fixed.contains(id) else { return }
        columns.removeAll { $0.id == id }
        for (key, column) in placements where column == id { placements[key] = Self.later }
        for index in planned.indices where planned[index].column == id { planned[index].column = Self.later }
    }

    mutating func moveColumn(_ id: String, to index: Int) {
        guard let from = columns.firstIndex(where: { $0.id == id }) else { return }
        let column = columns.remove(at: from)
        columns.insert(column, at: max(0, min(index, columns.count)))
    }

    mutating func deletePlanned(_ ids: Set<String>) {
        planned.removeAll { ids.contains($0.id) }
        for index in columns.indices {
            columns[index].order.removeAll { $0.planned.map(ids.contains) ?? false }
        }
    }

    /// This arrangement put back by an undo or a redo. `other` is the one on
    /// the change's far side: only what differs between the two is put back,
    /// so a draft kept by Esc, a message sent or a card moved by new work
    /// since stays as it is now. How the page is looked at (hidden columns,
    /// collapsed projects) stays too, and a card started since does not come
    /// back as not started. One being started (`starting`) stays: until its
    /// agent has the words, the card is the only place they are.
    func restored(over current: BoardState, from other: BoardState, started: Set<String>, starting: Set<String> = []) -> BoardState {
        var next = current
        if columns.map(\.id) != other.columns.map(\.id) { next.columns = columns }
        for index in next.columns.indices {
            let id = next.columns[index].id
            func column(_ state: BoardState) -> Column? { state.columns.first { $0.id == id } }
            guard let live = column(current) else { continue }
            next.columns[index] = live
            if let mine = column(self), let far = column(other) {
                if mine.name != far.name { next.columns[index].name = mine.name }
                if mine.order != far.order { next.columns[index].order = mine.order }
            }
        }
        for key in Set(placements.keys).union(other.placements.keys) where placements[key] != other.placements[key] {
            next.placements[key] = placements[key]; next.doneAt[key] = doneAt[key]
        }
        for id in Set((planned + other.planned).map(\.id)) {
            func card(_ state: BoardState) -> Planned? { state.planned.first { $0.id == id } }
            let mine = card(self)
            // Its agent has the words by now, or is about to.
            guard mine != card(other), !starting.contains(id) else { continue }
            if let at = next.planned.firstIndex(where: { $0.id == id }) {
                guard let mine else {
                    // Written in since: those words are nowhere else.
                    if next.planned[at].text == card(other)?.text { next.planned.remove(at: at) }
                    continue
                }
                // Never went: as it is now, not as it was first written.
                guard let far = card(other) else { continue }
                // Part by part: a move put back must not bring old words, or
                // a time that was taken off since.
                if mine.column != far.column { next.planned[at].column = mine.column }
                if mine.text != far.text, next.planned[at].text == far.text { next.planned[at].text = mine.text }
                if mine.project != far.project { next.planned[at].project = mine.project }
                if mine.agent != far.agent { next.planned[at].agent = mine.agent }
                if mine.missedAt != far.missedAt { next.planned[at].missedAt = mine.missedAt }
                // A time is for the message it was set for: these words, to
                // this agent, in this project.
                let now = next.planned[at]
                if mine.sendsAt != far.sendsAt, mine.sendsAt == nil
                    || (now.text == mine.text && now.project == mine.project && now.agent == mine.agent) {
                    next.planned[at].sendsAt = mine.sendsAt
                }
            } else if let mine, card(other) == nil {
                next.planned.append(mine)
            }
        }
        next.deletePlanned(started)
        return next
    }
}
