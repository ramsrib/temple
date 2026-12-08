import Foundation

/// One host engine's full state, published whole: every member's resolution
/// and, for each member whose row still lacks something a transcript can
/// supply, the facts the engine currently authorizes for it. A snapshot is
/// state, never an event: a newer one replaces an older one entirely, so a
/// consumer that only ever sees the latest loses nothing.
public struct EngineSnapshot: Equatable, Sendable {
    public let generation: UInt64
    public let resolutions: [String: MemberResolution]
    public let facts: [String: AuthorizedFacts]
    /// Which membership each resolution describes (the engine's host and the
    /// row's incarnation, as the engine read it). A verdict is about that
    /// membership only: after a leave and rejoin under the same id it says
    /// nothing about the new one until the engine publishes again. Absent
    /// for a member whose row has no incarnation (or an engine without a
    /// database).
    public let memberships: [String: MembershipRef]
    public init(generation: UInt64, resolutions: [String: MemberResolution],
                facts: [String: AuthorizedFacts] = [:], memberships: [String: MembershipRef] = [:]) {
        self.generation = generation
        self.resolutions = resolutions
        self.facts = facts
        self.memberships = memberships
    }
}

public extension EngineSnapshot {
    /// The facts keyed by session: an engine's ids are its host's (ADR-041).
    /// Each entry's own locator names the host it was authorized on.
    var keyedFacts: [SessionKey: AuthorizedFacts] {
        Dictionary(uniqueKeysWithValues: facts.map { (SessionKey(id: $0.key, host: $0.value.locator.host), $0.value) })
    }
}

/// Every host engine's latest snapshot as one, keyed by session (ADR-041):
/// the same id on two hosts is two sessions, each from its own host's
/// engine. What the app consumes.
public struct SessionsSnapshot: Equatable, Sendable {
    public let generation: UInt64
    public let resolutions: [SessionKey: MemberResolution]
    public let facts: [SessionKey: AuthorizedFacts]
    /// Which membership each resolution describes (see `EngineSnapshot`).
    public let memberships: [SessionKey: MembershipRef]
    public init(generation: UInt64, resolutions: [SessionKey: MemberResolution],
                facts: [SessionKey: AuthorizedFacts] = [:], memberships: [SessionKey: MembershipRef] = [:]) {
        self.generation = generation
        self.resolutions = resolutions
        self.facts = facts
        self.memberships = memberships
    }
}

/// Transcript facts the engine stands behind for one membership, at one point
/// of its work. The consumer persists them only while the latest snapshot
/// still carries the same `authorization` for the id: a snapshot without
/// them, or with another authorization, revokes them — and any write still
/// pending or retrying for them is dropped, never applied late.
public struct AuthorizedFacts: Equatable, Sendable {
    /// Moves on every invalidation the engine knows of: a stop/start (run
    /// epoch), anything that made its work on the member stale (operation
    /// revision: coverage reset, reconnect, shared-fact change, explicit
    /// refresh, candidate replacement, a transcript event, a membership
    /// change) and the membership itself (incarnation, checked again in SQL).
    public struct Authorization: Hashable, Sendable {
        public let runEpoch: UInt64
        public let opRevision: UInt64
        public let incarnation: String
        public init(runEpoch: UInt64, opRevision: UInt64, incarnation: String) {
            self.runEpoch = runEpoch; self.opRevision = opRevision; self.incarnation = incarnation
        }
    }

    public let authorization: Authorization
    public var incarnation: String { authorization.incarnation }
    /// The verified transcript; becomes the row's hint.
    public let locator: TranscriptLocator
    public let agent: Agent
    /// The file version the facts describe.
    public let signature: TranscriptSignature
    /// The source coverage the facts were read under.
    public let coverage: UInt64
    /// The shared-input revision the summary's titles were read at (nil: none used).
    public let sharedRevision: UInt64?
    /// Parsed facts; nil when only the hint (verified locator and agent) is
    /// authorized — a complete row whose recorded path moved.
    public let summary: TranscriptSummary?

    public init(authorization: Authorization, locator: TranscriptLocator, agent: Agent,
                signature: TranscriptSignature, coverage: UInt64, sharedRevision: UInt64?,
                summary: TranscriptSummary?) {
        self.authorization = authorization; self.locator = locator; self.agent = agent
        self.signature = signature; self.coverage = coverage; self.sharedRevision = sharedRevision
        self.summary = summary
    }

    /// The core fields these facts can fill (`SessionCore(filling:)`).
    public var suppliedFields: Set<SessionCoreField> {
        guard let summary else { return [] }
        var fields: Set<SessionCoreField> = [.agent]
        if summary.lastEntryAt != nil { fields.insert(.lastActiveAt) }
        if summary.cwd != nil { fields.insert(.directory) }
        // A title fact that itself names nothing (a first prompt of "Claude
        // Code") fills nothing: it would only replace one such title with
        // another, and keep the title wanted for ever.
        if let title = summary.titleFact, !summary.agent.isPlaceholderTitle(title, directory: summary.cwd) {
            fields.insert(.title)
        }
        if summary.createdAt != nil { fields.insert(.startedAt) }
        return fields
    }

    /// Whether persisting these facts could still change this row: a NULL
    /// field they supply, or a hint (path or agent) the row does not have.
    public func wouldChange(_ row: SessionState) -> Bool {
        if row.transcriptPath != locator.path || row.agent == nil { return true }
        // The title is judged as the fill judges it, against the row's own
        // folder ("claude: <folder>" names nothing only in that folder).
        if let summary, SessionState.fillsTitle(summary.titleFact, over: row.title, agent: row.agent ?? agent,
                                                 directory: row.directory ?? summary.cwd) { return true }
        return !suppliedFields.subtracting([.title]).isDisjoint(with: row.missingCoreFields)
    }
}

public extension SessionState {
    /// A row's title a transcript may fill: none, or one that names nothing
    /// (`Agent.isPlaceholderTitle`), such as the "Claude Code" a resumed
    /// Claude titled its tab with before Temple ignored it. Such a title is
    /// shown as no title already; a recorded fact is never worse.
    static func titleIsMissing(_ title: String?, agent: Agent?, directory: String?) -> Bool {
        guard let title else { return true }
        return agent?.isPlaceholderTitle(title, directory: directory) ?? false
    }

    /// Whether a fill may write `incoming` over a row title of `current`:
    /// the row's names nothing and the incoming one names something.
    static func fillsTitle(_ incoming: String?, over current: String?, agent: Agent?, directory: String?) -> Bool {
        guard let incoming else { return false }
        return titleIsMissing(current, agent: agent, directory: directory)
            && !titleIsMissing(incoming, agent: agent, directory: directory)
    }

    /// The core fields a transcript could still fill (NULL in the row, or a
    /// title that names nothing).
    var missingCoreFields: Set<SessionCoreField> {
        var missing: Set<SessionCoreField> = []
        if agent == nil { missing.insert(.agent) }
        if directory == nil { missing.insert(.directory) }
        if Self.titleIsMissing(title, agent: agent, directory: directory) { missing.insert(.title) }
        if lastActiveAt == nil { missing.insert(.lastActiveAt) }
        if startedAt == nil { missing.insert(.startedAt) }
        return missing
    }
}
