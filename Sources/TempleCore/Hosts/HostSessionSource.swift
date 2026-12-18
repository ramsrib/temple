import Foundation

public enum HostCapability: Hashable, Sendable {
    case liveChanges, revealInFinder, catalog
}

/// Transcript operations for one host: primitives only. Failures never
/// prove absence. `locate` lists and stats (no identity reads), `read` is
/// one bounded read (identity, facts when asked, the post-read signature),
/// and `changes`, `catalog`, `adopt` and `directoryEvidence` complete the
/// seam. The state machine that drives them is `SessionEngine`, identical
/// for every host; the agent formats are `TempleCore/Formats`, the same for
/// every host too.
public protocol HostSessionSource: Sendable {
    var host: HostID { get }
    var capabilities: Set<HostCapability> { get }
    /// The whole store, a thread at a time, for browsing (History). Each
    /// thread's file is picked by member resolution's rule *before* anything
    /// is read (`TranscriptCandidates.catalogThreads` / `catalogPick`), and a
    /// file yields a summary only once its recorded identity is the thread's.
    ///
    /// A source may keep summaries between calls (ADR-032); how is its own
    /// business, but what it emits must be what a fresh read of the picked
    /// file would produce now: a kept summary is used only while the file's
    /// signature — by the host's own stat, change time included where the
    /// host has one — is the one its read started and ended with, and shared
    /// inputs are applied fresh (`TranscriptFormat.withShared`), never kept.
    /// Nothing a catalog keeps is membership: it never fills or proves
    /// anything about a Temple row.
    ///
    /// The stream ends with `.completed` naming the agents whose listing
    /// finished and whose every thread was then decided, with the ids each
    /// such listing found a transcript file for (whether or not it read);
    /// a cancelled read, a failed listing or a transport failure leaves its
    /// agents out.
    func catalog(_ query: CatalogQuery) -> AsyncThrowingStream<CatalogBatch, Error>
    func adopt(_ request: AdoptionRequest) async throws -> AdoptionResult
    func changes() -> AsyncThrowingStream<SourceChange, Error>

    /// Listing and stat for these ids, in one round trip. Candidates carry
    /// their role (`TranscriptCandidates`); a hint whose file is gone is not
    /// a candidate. Throws `LocateError.transport` only; a listing that
    /// failed leaves its agent out of `complete` instead.
    func locate(_ requests: [LocateRequest]) async throws -> LocateResult
    /// One read of one file: identity (bounded), and when `facts` and the
    /// identity verified, facts from bounded bytes (at most one wider head)
    /// with the agent's shared inputs. Throws `TranscriptReadError`.
    func read(_ locator: TranscriptLocator, agent: Agent, expecting id: String, facts: Bool) async throws -> TranscriptRead
    /// One session by an id a person typed, per agent (`SessionLookup`).
    /// Throws `LocateError.transport` only. The default builds it from
    /// `locate` and `read`.
    func lookup(id: String) async throws -> SessionLookup
    /// Owning-host directory evidence, by whatever transport the host uses;
    /// unknown must not be treated as missing.
    func directoryEvidence(_ path: String) async -> DirectoryEvidence
    /// Proof, taken now, that these sessions have no transcript of `agent`
    /// on this host (ADR-030): one fresh, audited listing of the agent's
    /// store (ADR-032's rule, not any kept map), a wait as long as the
    /// host's change stream takes to report, and what it reported over that
    /// whole span, judged by `AbsenceProof.decide`. Nothing the host or an
    /// engine keeps between calls stands in for it.
    func proveAbsent(ids: Set<String>, agent: Agent) async -> AbsenceProof
    /// The app is quitting: stop observing for good (end every change
    /// stream, stop the file events) and return once that is done, so
    /// nothing of the source's runs on into `exit()`. A source with nothing
    /// running in the background has nothing to do (the default).
    func shutDown() async
    /// The session a running agent process has loaded, from the files it
    /// holds open (ADR-043).
    func identifyProcess(_ request: ProcessIdentityRequest) async -> ProcessIdentity
    /// The end of one transcript as messages, replies and turn ends
    /// (`ConversationFormat`), for the command line's `wait` and `read`:
    /// from `from` (a position an earlier read returned as its `end`, or
    /// nil for the end alone), never more than `maxBytes` of it, the newest
    /// kept. The caller has verified the file's identity (`read`). Throws
    /// `TranscriptReadError`.
    func conversation(_ locator: TranscriptLocator, agent: Agent, from: Int64?, maxBytes: Int) async throws -> ConversationRead
}

public struct LocateRequest: Sendable, Equatable {
    public let id: String
    public let agent: Agent?
    public let hint: TranscriptLocator?
    /// An explicit open: the listing is refreshed rather than trusted.
    public let refresh: Bool
    public init(id: String, agent: Agent? = nil, hint: TranscriptLocator? = nil, refresh: Bool = false) {
        self.id = id; self.agent = agent; self.hint = hint; self.refresh = refresh
    }
}

/// What a stat says about a file. `identity` is the host's file identity
/// (an inode); 0 means the host has none, and then a same-size rewrite is
/// seen only as a new `modifiedAt`.
public struct TranscriptSignature: Hashable, Sendable {
    public let modifiedAt: Date
    public let size: Int
    public let identity: UInt64
    public init(modifiedAt: Date, size: Int, identity: UInt64) {
        self.modifiedAt = modifiedAt; self.size = size; self.identity = identity
    }
}

public enum CandidateStat: Hashable, Sendable {
    case present(TranscriptSignature)
    case missing
    case unreadable
}

public struct TranscriptCandidate: Hashable, Sendable {
    public let locator: TranscriptLocator
    public let agent: Agent
    public let role: CandidateRole
    public let stat: CandidateStat
    public init(locator: TranscriptLocator, agent: Agent, role: CandidateRole, stat: CandidateStat) {
        self.locator = locator; self.agent = agent; self.role = role; self.stat = stat
    }
}

public struct LocateResult: Sendable {
    /// The source's coverage generation: it moves when the source can no
    /// longer vouch for what it observed (a dropped event stream, a remount).
    public let coverage: UInt64
    /// Per requested id, in the order they are to be tried.
    public let candidates: [String: [TranscriptCandidate]]
    /// Agents whose listing completed; any other agent failed to list, and
    /// nothing about it proves absence.
    public let complete: Set<Agent>
    /// Per agent with shared inputs: bumps whenever those inputs change.
    public let sharedRevision: [Agent: UInt64]
    public init(coverage: UInt64, candidates: [String: [TranscriptCandidate]], complete: Set<Agent>, sharedRevision: [Agent: UInt64]) {
        self.coverage = coverage; self.candidates = candidates; self.complete = complete; self.sharedRevision = sharedRevision
    }
}

public struct TranscriptRead: Sendable {
    public let identity: TranscriptVerification
    /// Facts, when asked for and the identity verified; nil when the bytes
    /// state no session (identity is still reported).
    public let summary: TranscriptSummary?
    /// The file as it stood after the read.
    public let signature: TranscriptSignature
    public let bytesRead: Int
    /// The revision of the shared inputs these facts used (nil when none were).
    public let sharedRevision: UInt64?
    public init(identity: TranscriptVerification, summary: TranscriptSummary?, signature: TranscriptSignature,
                bytesRead: Int, sharedRevision: UInt64?) {
        self.identity = identity; self.summary = summary; self.signature = signature
        self.bytesRead = bytesRead; self.sharedRevision = sharedRevision
    }
}

public enum TranscriptReadError: Error, Equatable {
    case missing
    case unreadable(String)
    case transport(String)
    /// The file kept changing while it was read; nothing consistent to return.
    case changedDuringRead
}

public enum LocateError: Error, Equatable {
    case transport(String)
}

public struct CatalogQuery: Sendable {
    public let agents: Set<Agent>
    public let newestFirst: Bool
    public let batchSize: Int
    public init(agents: Set<Agent> = Set(Agent.allCases), newestFirst: Bool = true, batchSize: Int = 200) {
        self.agents = agents; self.newestFirst = newestFirst; self.batchSize = max(1, batchSize)
    }
}

/// What a catalog reports, in order: one `listed`, any number of
/// `storeFailed` and `sessions`, then — only when the read ran to its end —
/// one `completed`.
public enum CatalogBatch: Sendable, Equatable {
    case listed(total: Int)
    /// A store (or, with no agent, the whole host) could not be listed.
    case storeFailed(agent: Agent?, message: String)
    case sessions([TranscriptSummary], read: Int, total: Int)
    /// Completed-enumeration evidence, one mapping: its keys are the agents
    /// whose listing finished — exhaustively, passing over nothing a
    /// transcript could be in — and whose every thread was emitted or
    /// decided against; only within them may a consumer drop a summary this
    /// read did not emit. An agent whose listing failed, skipped a place a
    /// transcript could be, or whose store root is not there (an unmounted
    /// volume proves nothing gone, ADR-030) is not a key; a read that was
    /// cancelled or lost its transport sends none.
    ///
    /// Each value: every session id that agent's listing found a transcript
    /// file named for, whatever reading it came to — a summary, a partial
    /// one, an exclusion, a failed or unreadable read, another session's
    /// identity — spelled by `TranscriptFormat.candidateKey`. A missing
    /// summary is not absence; absence is an id missing from an agent's
    /// set (`provesNoTranscript`). An agent with no set proves nothing.
    case completed(candidates: [Agent: Set<String>])
}

public extension CatalogBatch {
    /// The agents a `.completed` covers; nil for any other batch.
    var completedAgents: Set<Agent>? {
        if case .completed(let candidates) = self { return Set(candidates.keys) }
        return nil
    }

    /// For a `.completed` batch: true when `agent`'s listing completed and
    /// found no transcript file for `id` at all — the one proof that a
    /// session has no transcript on this host. False when a file was there
    /// (however it read) or the agent's listing did not complete; nil for
    /// any other batch. The id is compared in the agent's candidate
    /// spelling, so a spelling the agent itself would read as the same
    /// session never proves absence.
    func provesNoTranscript(id: String, agent: Agent) -> Bool? {
        guard case .completed(let candidates) = self else { return nil }
        guard let found = candidates[agent] else { return false }
        return !found.contains(TranscriptFormats.format(for: agent).candidateKey(id))
    }
}

public struct AdoptionRequest: Sendable {
    public let directory: String
    public let startedAt: Date
    public let window: TimeInterval
    public init(directory: String, startedAt: Date, window: TimeInterval = 5) {
        self.directory = directory; self.startedAt = startedAt; self.window = window
    }
}

public enum AdoptionResult: Sendable, Equatable {
    case adopted(id: String, locator: TranscriptLocator)
    case ambiguous, none, incomplete
}

public enum SourceChange: Sendable, Equatable {
    /// Transcripts were written, created or removed. Locators are always
    /// present; ids are what the file names say (possibly none).
    case transcripts(ids: Set<String>, locators: Set<TranscriptLocator>)
    /// The source can no longer vouch for what it observed before.
    case coverageReset(coverage: UInt64)
    /// An agent's shared inputs changed (Codex: history.jsonl, session_index.jsonl).
    case sharedFacts(Agent, revision: UInt64)
}

/// Optional measurement surface; transcript operations do not depend on it.
/// A source reports what only it can count (parses, enumerations, wider
/// heads, shared-input transfers); the engine adds its own counters.
public protocol HostSourceDiagnostics: Sendable {
    var isMonitoring: Bool { get }
    var metrics: EngineMetrics { get }
}

public enum DirectoryEvidence: Sendable, Equatable {
    case exists, missing, unknown
}

public extension HostSessionSource {
    func shutDown() async {}
    /// No host but this Mac can read a process (ADR-043).
    func identifyProcess(_ request: ProcessIdentityRequest) async -> ProcessIdentity { .unsupported }
    func conversation(_ locator: TranscriptLocator, agent: Agent, from: Int64?, maxBytes: Int) async throws -> ConversationRead {
        throw TranscriptReadError.unreadable("Temple can't read this host's conversations.")
    }
}

/// When a process started, as the kernel records it: with its pid, the
/// process's identity (a pid can be reused, a start time with it cannot).
public struct ProcessStart: Hashable, Sendable {
    public let seconds: UInt64
    public let microseconds: UInt64
    public init(seconds: UInt64, microseconds: UInt64) { self.seconds = seconds; self.microseconds = microseconds }
}

/// Which session a running agent process has loaded (ADR-043).
public struct ProcessIdentityRequest: Sendable, Equatable {
    public let agent: Agent
    public let pid: Int32
    /// The start time an earlier answer reported, so a reused pid is caught.
    public let started: ProcessStart?
    /// The session the asker already has, if any: whether it has begun is
    /// not read again.
    public let current: String?
    public init(agent: Agent, pid: Int32, started: ProcessStart?, current: String? = nil) {
        self.agent = agent; self.pid = pid; self.started = started; self.current = current
    }
}

public enum ProcessIdentity: Sendable, Equatable {
    /// The process holds exactly this session's lock open. `createdAt` is
    /// when its transcript came to be, if known: a session older than the
    /// launch was loaded, not created by it. `begun`: something was asked
    /// in it (Antigravity's `/clear` and a lone slash command make an empty
    /// one at once, ADR-050); always true for the request's `current`.
    case session(id: String, locator: TranscriptLocator, createdAt: Date?, started: ProcessStart, begun: Bool = true)
    /// The process is running and has no session loaded yet.
    case none(started: ProcessStart)
    /// The process is gone, or the pid is another process's now.
    case ended
    /// It could not be told (several locks, a read that failed): ask again.
    /// `started` when the process itself was read.
    case inconclusive(String, started: ProcessStart?)
    /// This host cannot read processes, or the agent has no such lock.
    case unsupported
}
