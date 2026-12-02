import Foundation
import TempleCore

/// What a remote source needs from its host for one query: an exec (the
/// host's connection with its resolved PATH) and, per requested id and
/// agent, where that session's transcripts are. Production is
/// `RemoteSessions`; tests hand one over directly.
public protocol RemoteTranscriptProvider: Sendable {
    /// Throws when the host can't be asked at all (its settings changed,
    /// ssh couldn't read its configuration): a transport failure.
    func transcriptContext(sessionIDs: [String], refresh: Bool) async throws -> RemoteTranscriptContext
    /// A query failed in transit: the next one resolves the environment again.
    func transportFailed() async
}

public struct RemoteTranscriptContext: Sendable {
    public var exec: RemoteExec
    /// Per id and agent: where to look. A missing entry is a root Temple
    /// doesn't know, which is never searched (and never absence).
    public var roots: [String: [Agent: RemoteTranscriptRoot]]
    public init(exec: RemoteExec, roots: [String: [Agent: RemoteTranscriptRoot]]) {
        self.exec = exec; self.roots = roots
    }
}

/// A host's transcripts, read by known path over ssh (docs/designs/
/// remote-ssh.md section 6, phase 2). The v1 answers for what it cannot
/// know stand: no catalog, no live changes, `complete` always empty (a
/// `find` over ssh is not an audited listing), folder evidence unknown and
/// absence never proven, so a remote row is never dimmed, tagged or
/// auto-archived for a missing transcript. What it adds is `locate` and
/// `read`: a row that lacks a title, folder or date fills from its own
/// transcript, through the engine like any host's.
///
/// - `locate` looks up only the ids it is asked for (rows Temple has), in
///   one exec per call, `find` narrowed to those names under each
///   session's own root; nothing else on the host is listed.
/// - `read` is one exec (a second only when the format asks for a wider
///   head, or a Claude identity needs more than the first window); a file
///   whose opening and closing stats differ is read again, three times,
///   then `.changedDuringRead`.
/// - Transport failure is never absence: both throw `.transport`.
/// - One actor per host: two execs at a time, locates arriving within
///   250 ms answered by one exec, and a circuit breaker (three transport
///   failures in a row, then nothing is spawned for ten minutes; an
///   explicit open's `refresh` gets through once).
public struct RemoteSessionSource: HostSessionSource {
    public let host: HostID
    public var capabilities: Set<HostCapability> { [] }
    let access: RemoteTranscriptAccess?

    /// A source that reads nothing (no provider): every locate is empty
    /// and every read a transport failure.
    public init(host: HostID) {
        precondition(!host.isLocal)
        self.host = host
        access = nil
    }

    public init(host: HostID, provider: RemoteTranscriptProvider, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(host: host, provider: provider, now: now, responseBudget: RemoteTranscripts.responseBudget)
    }

    init(host: HostID, provider: RemoteTranscriptProvider, now: @escaping @Sendable () -> Date, responseBudget: Int) {
        precondition(!host.isLocal)
        self.host = host
        access = RemoteTranscriptAccess(host: host, provider: provider, now: now, responseBudget: responseBudget)
    }

    public func catalog(_ query: CatalogQuery) -> AsyncThrowingStream<CatalogBatch, Error> {
        let name = host.rawValue
        return AsyncThrowingStream { continuation in
            continuation.yield(.storeFailed(agent: nil, message: "Temple doesn't list sessions on \(name)."))
            continuation.finish()
        }
    }

    /// Identity on a host is `RemoteSessions`' (the process tree, or the
    /// user's yes); the seam's adoption window proves nothing here.
    public func adopt(_ request: AdoptionRequest) async throws -> AdoptionResult { .incomplete }

    /// Nothing ever changes from here; the stream ends with its consumer.
    public func changes() -> AsyncThrowingStream<SourceChange, Error> {
        AsyncThrowingStream { _ in }
    }

    public func locate(_ requests: [LocateRequest]) async throws -> LocateResult {
        guard let access else { return LocateResult(coverage: 0, candidates: [:], complete: [], sharedRevision: [:]) }
        return try await access.locate(requests)
    }

    public func read(_ locator: TranscriptLocator, agent: Agent, expecting id: String,
                     facts: Bool) async throws -> TranscriptRead {
        guard let access else {
            throw TranscriptReadError.transport("Temple doesn't read transcripts on \(host.rawValue).")
        }
        guard locator.host == host else { throw TranscriptReadError.unreadable("not a transcript on \(host.rawValue)") }
        return try await access.read(locator, agent: agent, expecting: id, facts: facts)
    }

    public func transcriptTail(_ locator: TranscriptLocator, agent: Agent,
                               matching signature: TranscriptSignature) async -> TranscriptTail? {
        guard locator.host == host, agent != .antigravity else { return nil }
        return await access?.transcriptTail(locator, agent: agent, matching: signature)
    }

    /// The listing's own answer per store decides "not found": only a
    /// store root that was there and listed to the end can say it. Remote
    /// `complete` stays empty for the engine; this asks the listing itself.
    public func lookup(id: String) async throws -> SessionLookup {
        guard let access else { throw LocateError.transport("Temple doesn't read transcripts on \(host.rawValue).") }
        let listed = try await access.lookupListing(id)
        var agents: [Agent: AgentLookup] = [:]
        for agent in Agent.allCases {
            let entry = listed[agent] ?? ([], .storeUnknown)
            agents[agent] = try await SessionLookup.resolve(id: id, agent: agent, candidates: entry.candidates,
                                                            listed: entry.shortfall, source: self)
        }
        return SessionLookup(agents: agents)
    }

    public func directoryEvidence(_ path: String) async -> DirectoryEvidence { .unknown }

    public func proveAbsent(ids: Set<String>, agent: Agent) async -> AbsenceProof { .unproven }

    public func shutDown() async { await access?.shutDown() }

    /// What this source has spawned and parsed, for tests and diagnostics.
    public var counters: RemoteTranscriptCounters { access?.counters.value ?? RemoteTranscriptCounters() }
}

public extension RemoteSessionSource {
    /// The production source: the host's own `RemoteSessions` (its
    /// connection, PATH, environment and runs).
    @MainActor init(sessions: RemoteSessions) {
        self.init(host: sessions.host, provider: SessionsTranscriptProvider(sessions: sessions))
    }
}

struct SessionsTranscriptProvider: RemoteTranscriptProvider {
    let sessions: RemoteSessions
    func transcriptContext(sessionIDs: [String], refresh: Bool) async throws -> RemoteTranscriptContext {
        try await sessions.transcriptContext(sessionIDs: sessionIDs, refresh: refresh)
    }
    func transportFailed() async { await sessions.enrichmentTransportFailed() }
}

public struct RemoteTranscriptCounters: Sendable, Equatable {
    /// Locate execs (each one `find` round trip).
    public var listings = 0
    /// Read execs, wider ones included.
    public var reads = 0
    public var widerReads = 0
    public var parses = 0
    /// Calls answered by the open breaker without spawning anything.
    public var refused = 0
    public init() {}
}

final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var counters = RemoteTranscriptCounters()
    var value: RemoteTranscriptCounters { lock.withLock { counters } }
    func update(_ body: (inout RemoteTranscriptCounters) -> Void) { lock.withLock { body(&counters) } }
}

/// The per-host actor behind `RemoteSessionSource`.
actor RemoteTranscriptAccess {
    let host: HostID
    let provider: RemoteTranscriptProvider
    let now: @Sendable () -> Date
    nonisolated let counters = CounterBox()

    /// The most one read may print (head, tail and shared lines), enforced
    /// on the host before anything is printed: a session past it is that
    /// session's `.unreadable`, never the host's transport failure.
    let responseBudget: Int

    init(host: HostID, provider: RemoteTranscriptProvider, now: @escaping @Sendable () -> Date,
         responseBudget: Int = RemoteTranscripts.responseBudget) {
        self.host = host; self.provider = provider; self.now = now; self.responseBudget = responseBudget
    }

    // MARK: Breaker

    static let breakerThreshold = 3
    static let breakerPause: TimeInterval = 10 * 60
    private var failures = 0
    private var failingSince: Date?
    private var nextTry: Date?
    /// The coverage generation: moves on the first listing after a
    /// transport failure (what was seen before can't be vouched for).
    private var coverage: UInt64 = 1
    private var lostTransport = false

    /// Whether a query may spawn now; the breaker's words when not.
    private func admit(bypass: Bool) throws {
        guard let nextTry, now() < nextTry, !bypass else { return }
        counters.update { $0.refused += 1 }
        throw Breaker.tripped(message(until: nextTry))
    }

    private func message(until next: Date) -> String {
        let since = failingSince ?? next
        let today = now()
        return "\(host.rawValue) unreachable since \(Self.clock(since, today: today)); next try at \(Self.clock(next, today: today))"
    }

    /// A time, with the date when it falls on another day than `today`.
    static func clock(_ date: Date, today: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = Calendar.current.isDate(date, inSameDayAs: today) ? .none : .short
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    enum Breaker: Error { case tripped(String) }

    private func succeeded() {
        failures = 0; failingSince = nil; nextTry = nil
    }

    /// Charged only when the work was not cancelled: a cancellation (a
    /// quit, the last caller leaving) can surface as any error on the way
    /// (a refused `ssh -G`, a killed exec) and says nothing about the host.
    private func transportFailed() async {
        guard !Task.isCancelled else { return }
        failures += 1
        if failingSince == nil { failingSince = now() }
        lostTransport = true
        if failures >= Self.breakerThreshold { nextTry = now().addingTimeInterval(Self.breakerPause) }
        await provider.transportFailed()
    }

    // MARK: Two execs at a time

    static let concurrency = 2
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    private func acquire() async {
        if running < Self.concurrency { running += 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }

    private func release() {
        if waiting.isEmpty { running -= 1 } else { waiting.removeFirst().resume() }
    }

    // MARK: Locate

    static let coalescing: Duration = .milliseconds(250)
    typealias Waiter = CheckedContinuation<Result<LocateResult, Error>, Never>

    /// Locates answered by one exec: collecting for 250 ms from the first,
    /// then listing. Each waiter keeps its own requests, and its answer is
    /// built from them (its agents, its hints) out of the shared listing.
    /// Unanswered waiters are resumed exactly once, with that answer, a
    /// cancellation, or the quit.
    private final class Batch {
        let id = UUID()
        var waiters: [UUID: (requests: [LocateRequest], continuation: Waiter)] = [:]
        var task: Task<Void, Never>?
        var requests: [LocateRequest] { waiters.values.flatMap(\.requests) }
    }
    /// The batch still collecting, if any.
    private var collecting: Batch?
    /// Every batch not yet answered, collecting or listing.
    private var batches: [UUID: Batch] = [:]
    private var shut = false
    /// Each listed Codex file's canonical home, for the shared inputs a read
    /// of it takes.
    private var codexHomes: [RemotePath: RemotePath] = [:]

    func locate(_ requests: [LocateRequest]) async throws -> LocateResult {
        guard !shut else { throw LocateError.transport("Temple is quitting") }
        let waiter = UUID()
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enlist(requests, waiter: waiter, continuation)
            }
        } onCancel: {
            Task { await self.abandon(waiter) }
        }
        return try result.get()
    }

    private func enlist(_ requests: [LocateRequest], waiter: UUID, _ continuation: Waiter) {
        guard !shut else { return continuation.resume(returning: .failure(LocateError.transport("Temple is quitting"))) }
        guard !Task.isCancelled else { return continuation.resume(returning: .failure(Self.cancelled)) }
        let batch: Batch
        if let current = collecting {
            batch = current
        } else {
            batch = Batch()
            collecting = batch
            batches[batch.id] = batch
            batch.task = Task { [weak self] in
                try? await Task.sleep(for: Self.coalescing)
                await self?.flush(batch)
            }
        }
        batch.waiters[waiter] = (requests, continuation)
    }

    static let cancelled = LocateError.transport("the lookup was cancelled")

    /// A caller went away: it is answered now, and a batch nobody waits for
    /// any more is cancelled (its exec killed if one runs).
    private func abandon(_ waiter: UUID) {
        guard let batch = batches.values.first(where: { $0.waiters[waiter] != nil }),
              let entry = batch.waiters.removeValue(forKey: waiter) else { return }
        entry.continuation.resume(returning: .failure(Self.cancelled))
        if batch.waiters.isEmpty {
            if collecting === batch { collecting = nil }
            batch.task?.cancel()
        }
    }

    /// The batch's one listing, in the batch's own task, so a quit (or the
    /// last caller leaving) cancels the exec in flight and its ssh process
    /// is killed rather than left to run on.
    private func flush(_ batch: Batch) async {
        if collecting === batch { collecting = nil }
        let listed: Result<Listing, Error>
        if shut {
            listed = .failure(LocateError.transport("Temple is quitting"))
        } else if Task.isCancelled || batch.waiters.isEmpty {
            listed = .failure(Self.cancelled)
        } else {
            do { listed = .success(try await listing(batch.requests)) } catch { listed = .failure(error) }
        }
        batches[batch.id] = nil
        let waiters = batch.waiters.values
        batch.waiters.removeAll()
        for waiter in waiters {
            waiter.continuation.resume(returning: listed.map { answer(waiter.requests, from: $0) })
        }
    }

    /// The quit: every batch cancelled and its callers answered, then this
    /// returns only once each batch's own task has finished, so nothing of
    /// the source's runs on past the engine's shutdown.
    func shutDown() async {
        shut = true
        collecting = nil
        var tasks: [Task<Void, Never>] = []
        for batch in batches.values {
            batch.task?.cancel()
            if let task = batch.task { tasks.append(task) }
            let waiters = batch.waiters.values
            batch.waiters.removeAll()
            for waiter in waiters { waiter.continuation.resume(returning: .failure(LocateError.transport("Temple is quitting"))) }
        }
        batches.removeAll()
        for task in tasks { await task.value }
    }

    private struct Group: Hashable {
        let agent: Agent
        let root: RemoteTranscriptRoot
    }

    /// One exec's listing, for every request of a batch.
    private struct Listing {
        let context: RemoteTranscriptContext
        let groups: [Group]
        let answer: RemoteTranscripts.LocateAnswer
        let coverage: UInt64
    }

    /// Admission, then the permit, then admission and cancellation again
    /// (the breaker may have tripped, or the callers gone, while it waited).
    private func admitted<E: Error>(bypass: Bool, cancelled: E, _ wrap: (String) -> E) async throws -> Void {
        do { try admit(bypass: bypass) } catch Breaker.tripped(let words) { throw wrap(words) }
        await acquire()
        do {
            try admit(bypass: bypass)
            if Task.isCancelled { throw cancelled }
        } catch Breaker.tripped(let words) {
            release()
            throw wrap(words)
        } catch {
            release()
            throw error
        }
    }

    private func listing(_ requests: [LocateRequest]) async throws -> Listing {
        let refresh = requests.contains(where: \.refresh)
        // Only ids that can be named on a host.
        let named = requests.filter { RemoteQuoting.isSafeToken($0.id) }
        let ids = Array(Set(named.map(\.id))).sorted()
        try await admitted(bypass: refresh, cancelled: Self.cancelled) { LocateError.transport($0) }
        defer { release() }
        let context: RemoteTranscriptContext
        do {
            context = try await provider.transcriptContext(sessionIDs: ids, refresh: refresh)
        } catch {
            await transportFailed()
            throw LocateError.transport(error.localizedDescription)
        }
        var groups: [Group] = []
        var members: [Group: [String]] = [:]
        for request in named {
            for agent in request.agent.map({ [$0] }) ?? Agent.allCases {
                guard let root = context.roots[request.id]?[agent] else { continue }
                let group = Group(agent: agent, root: root)
                if members[group] == nil { groups.append(group) }
                if members[group]?.contains(request.id) != true { members[group, default: []].append(request.id) }
            }
        }
        // A hint is stat'ed only when it is a normal absolute path on this
        // host; whether it lies in a store is decided once the roots are known.
        let hints = Array(Set(named.flatMap { request -> [RemotePath] in
            guard let hint = request.hint, hint.host == host, Self.isNormal(RemotePath(hint.path)) else { return [] }
            // An Antigravity conversation's version is its database and its
            // log together: the log is stat'ed with it.
            if hint.path.hasSuffix(".db") { return [RemotePath(hint.path), RemotePath(hint.path + "-wal")] }
            return [RemotePath(hint.path)]
        })).sorted()
        var args: [String] = []
        for group in groups {
            args += [group.agent.rawValue, group.root.state, group.root.value.string, group.root.base.string,
                     members[group, default: []].joined(separator: " ")]
        }
        args += ["--"] + hints.map(\.string)
        counters.update { $0.listings += 1 }
        let output: RemoteOutput
        do {
            output = try await context.exec.run(script: RemoteTranscripts.locateScript, args: args,
                                                deadline: RemoteTranscripts.locateDeadline)
        } catch {
            await transportFailed()
            throw LocateError.transport(error.localizedDescription)
        }
        guard output.reachedCommand, output.status == 0,
              let answer = RemoteTranscripts.parseLocate(output.data, groups: groups.count) else {
            await transportFailed()
            throw LocateError.transport(Self.failureLine(output, what: "the lookup"))
        }
        succeeded()
        if lostTransport { lostTransport = false; coverage &+= 1 }
        return Listing(context: context, groups: groups, answer: answer, coverage: coverage)
    }

    /// Open by id's listing: one refreshed exec for this id, every agent,
    /// outside the coalesced batches (a person is waiting on exactly this),
    /// with each agent's candidates and, when its store was not there and
    /// listed to the end, why. An id no host could name has nothing to
    /// list.
    func lookupListing(_ id: String) async throws -> [Agent: (candidates: [TranscriptCandidate], shortfall: LookupUncertainty?)] {
        guard !shut else { throw LocateError.transport("Temple is quitting") }
        let request = LocateRequest(id: id, refresh: true)
        // An id no host could name is no id: never "not found", and the
        // host isn't asked (the sheet takes whole ids only).
        guard RemoteQuoting.isSafeToken(id) else { throw LocateError.transport("“\(id)” isn't a session id.") }
        let listing = try await listing([request])
        var result: [Agent: (candidates: [TranscriptCandidate], shortfall: LookupUncertainty?)] = [:]
        for agent in Agent.allCases {
            let shortfall: LookupUncertainty?
            if let root = listing.context.roots[id]?[agent],
               let index = listing.groups.firstIndex(of: Group(agent: agent, root: root)) {
                switch listing.answer.roots[index] {
                case .ok?:
                    if listing.answer.noStore.contains(index) { shortfall = .noStore }
                    else if case .files? = listing.answer.lists[index] { shortfall = nil }
                    else { shortfall = .listingFailed }
                case RemoteTranscripts.RootOutcome.none?: shortfall = .noStore
                case .failed?: shortfall = .listingFailed
                case .unknown?, nil: shortfall = .storeUnknown
                }
            } else {
                shortfall = .storeUnknown
            }
            result[agent] = (candidates(request, agent: agent, listing), shortfall)
        }
        return result
    }

    /// One caller's answer from the shared listing: its own ids, agents and
    /// hints.
    private func answer(_ requests: [LocateRequest], from listing: Listing) -> LocateResult {
        var candidates: [String: [TranscriptCandidate]] = [:]
        for request in requests {
            var list: [TranscriptCandidate] = []
            if RemoteQuoting.isSafeToken(request.id) {
                for agent in request.agent.map({ [$0] }) ?? Agent.allCases {
                    list += self.candidates(request, agent: agent, listing)
                }
            }
            candidates[request.id] = list
        }
        return LocateResult(coverage: listing.coverage, candidates: candidates, complete: [], sharedRevision: [:])
    }

    private func candidates(_ request: LocateRequest, agent: Agent, _ listing: Listing) -> [TranscriptCandidate] {
        guard let root = listing.context.roots[request.id]?[agent],
              let index = listing.groups.firstIndex(of: Group(agent: agent, root: root)),
              case .ok(let canonical)? = listing.answer.roots[index],
              case .files(let files)? = listing.answer.lists[index] else { return [] }
        let format = TranscriptFormats.format(for: agent)
        let store = Self.store(canonical, agent: agent)
        var stats: [RemotePath: CandidateStat] = [:]
        for file in files where Self.accepts(file.path, store: store, agent: agent) { stats[file.path] = file.stat }
        // Antigravity: each database's log, listed beside it.
        var logs: [RemotePath: CandidateStat] = [:]
        if agent == .antigravity {
            for file in files where file.path.bytes.reversed().starts(with: Array(".db-wal".utf8).reversed()) {
                logs[RemotePath(bytes: Array(file.path.bytes.dropLast(4)))] = file.stat
            }
        }
        // The row's recorded path, when it is one this agent's store would
        // hold (as the local store's `acceptsTranscript` decides).
        var hintPath: RemotePath?
        if let hint = request.hint.map({ ($0.host, RemotePath($0.path)) }), hint.0 == host, Self.isNormal(hint.1),
           Self.accepts(hint.1, store: store, agent: agent), let stat = listing.answer.hints[hint.1] {
            hintPath = hint.1
            if stats[hint.1] == nil { stats[hint.1] = stat }
            if agent == .antigravity, logs[hint.1] == nil, let log = listing.answer.hints[hint.1.appending("-wal")] {
                logs[hint.1] = log
            }
        }
        if agent == .antigravity {
            // The version a read reports: the database and its log combined
            // (`AntigravityRemote.combined`); a log that is there but can't
            // be stat'ed leaves the version unknown.
            for (path, stat) in stats {
                guard case .present(let main) = stat else { continue }
                switch logs[path] {
                case .present(let log)?: stats[path] = .present(AntigravityRemote.combined(main, log))
                case .unreadable?: stats[path] = .unreadable
                case .missing?, nil: break
                }
            }
        }
        let hintPresent = hintPath.map { stats[$0] != .missing } ?? false
        var list: [TranscriptCandidate] = []
        // The seam's rule takes Strings; each assignment's path keeps the
        // bytes it was given (a String keeps its scalars), and is looked up
        // by those bytes again.
        let listed = files.map(\.path).filter { Self.accepts($0, store: store, agent: agent) }.sorted()
        for assignment in TranscriptCandidates.assign(id: request.id, format: format, listed: listed.map(\.string),
                                                     hint: hintPath?.string, hintPresent: hintPresent) {
            let path = RemotePath(assignment.path)
            let stat = stats[path] ?? .missing
            // A hint whose file is gone is no candidate.
            if assignment.role == .hinted, stat == .missing { continue }
            if agent == .codex { remember(codexHome: canonical, for: path) }
            list.append(TranscriptCandidate(locator: TranscriptLocator(host: host, path: assignment.path),
                                            agent: agent, role: assignment.role, stat: stat))
        }
        return list
    }

    /// The agent's store under a canonical root: `<root>/projects/`,
    /// `<root>/sessions/` or `<root>/conversations/` (`/projects/` for a
    /// root of `/`).
    static func store(_ root: RemotePath, agent: Agent) -> RemotePath {
        let folder: String
        switch agent {
        case .claude: folder = "/projects/"
        case .codex: folder = "/sessions/"
        case .antigravity: folder = "/conversations/"
        }
        return RemotePath(bytes: root.bytes == [slash] ? [] : root.bytes).appending(folder)
    }

    /// A normal absolute path: no empty, `.` or `..` component, so its
    /// place is what its spelling says. Every path this source lists is
    /// one; a hint that is not is never looked at. Judged on UTF-8 bytes,
    /// as the host's kernel reads a path: Characters would hide a `..`
    /// behind a combining mark after its slash, and fold precomposed and
    /// decomposed spellings the host keeps apart.
    static func isNormal(_ path: RemotePath) -> Bool {
        let bytes = path.bytes
        guard bytes.first == slash, bytes.count > 1, bytes.last != slash else { return false }
        return !bytes.dropFirst().split(separator: slash, omittingEmptySubsequences: false)
            .contains { $0.isEmpty || $0.elementsEqual([dot]) || $0.elementsEqual([dot, dot]) }
    }

    private static let slash = UInt8(ascii: "/"), dot = UInt8(ascii: ".")

    /// Whether a transcript path is one the agent's store holds, as the
    /// local stores' `acceptsTranscript` decides: inside the store, normal,
    /// and the agent's shape (Claude: `<store>/<folder>/<id>.jsonl`; Codex:
    /// a `rollout-*.jsonl` anywhere below `sessions`; Antigravity:
    /// `<store>/<uuid>.db`). Bytes throughout, as `isNormal`.
    static func accepts(_ path: RemotePath, store: RemotePath, agent: Agent) -> Bool {
        let bytes = path.bytes, prefix = store.bytes
        let suffix = Array((agent == .antigravity ? ".db" : ".jsonl").utf8)
        guard isNormal(path), bytes.count > prefix.count, bytes.starts(with: prefix),
              bytes.reversed().starts(with: suffix.reversed()) else { return false }
        let inside = bytes[prefix.count...].split(separator: slash, omittingEmptySubsequences: false)
        switch agent {
        case .claude: return inside.count == 2
        case .codex: return inside.last?.starts(with: Array("rollout-".utf8)) == true
        case .antigravity: return inside.count == 1 && AntigravityFormat().name(path: path.string) != nil
        }
    }

    private func remember(codexHome: RemotePath, for path: RemotePath) {
        if codexHomes.count > 4096 { codexHomes.removeAll() }
        codexHomes[path] = codexHome
    }

    static func failureLine(_ output: RemoteOutput, what: String) -> String {
        if !output.reachedCommand || output.status != 0 {
            return output.firstErrorLine ?? "ssh exited with status \(output.status)"
        }
        return "\(what)'s answer was cut short"
    }

    // MARK: Read

    static let attempts = 3

    func read(_ locator: TranscriptLocator, agent: Agent, expecting id: String, facts: Bool) async throws -> TranscriptRead {
        guard !shut else { throw TranscriptReadError.transport("Temple is quitting") }
        do { try admit(bypass: false) } catch Breaker.tripped(let words) { throw TranscriptReadError.transport(words) }
        if agent == .antigravity { return try await readAntigravity(locator, expecting: id, facts: facts) }
        let format = TranscriptFormats.format(for: agent)
        let window = TranscriptBytes.defaultWindow
        var headBytes = window
        if case .firstLine(let cap) = format.identityScan { headBytes = max(headBytes, cap) }
        // Shared inputs (Codex), the session's lines only, from its own home.
        let path = RemotePath(locator.path)
        let home = facts && agent == .codex ? codexHomes[path] ?? Self.codexHome(of: path) : nil
        let shareID = RemoteQuoting.isSafeToken(id) ? id : ""
        var changes = 0
        var widened = false
        while true {
            let answer = try await readOnce(locator.path, headBytes: headBytes, window: window, facts: facts,
                                            home: home.flatMap { shareID.isEmpty ? nil : $0.string } ?? "", id: shareID)
            let bytes: RemoteTranscripts.ReadBytes
            switch answer {
            case .missing: throw TranscriptReadError.missing
            case .unreadable(let why): throw TranscriptReadError.unreadable(why)
            case .bytes(let read): bytes = read
            }
            guard bytes.opening == bytes.closing else {
                changes += 1
                if changes >= Self.attempts { throw TranscriptReadError.changedDuringRead }
                continue
            }
            let size = bytes.closing.size
            guard let identity = try RemoteTranscripts.identity(format, head: bytes.head, size: size, expecting: id) else {
                // Undecided in the first window: the identity scan's full cap.
                if case .lines(let cap) = format.identityScan, headBytes < cap { headBytes = cap; continue }
                throw TranscriptReadError.unreadable("the transcript's identity couldn't be read")
            }
            var used = identity.bytesRead
            var summary: TranscriptSummary?
            if facts, identity.verdict == .verified {
                let head = Data(bytes.head.prefix(window))
                var transcript = TranscriptBytes(head: head, tail: bytes.tail, fileSize: size, window: window)
                let name = format.name(path: locator.path)
                let shared = format.sharedFacts(bytes.shared)
                var parsed = format.facts(transcript, name: name, locator: locator, modifiedAt: bytes.closing.modifiedAt,
                                          shared: shared)
                if case .needsWiderHead(let wider) = parsed {
                    if bytes.head.count < min(wider, size), headBytes < wider, !widened {
                        // One more exec, for the wider head.
                        widened = true
                        headBytes = wider
                        counters.update { $0.widerReads += 1 }
                        continue
                    }
                    transcript = transcript.with(widerHead: Data(bytes.head.prefix(wider)))
                    used += min(wider, bytes.head.count)
                    parsed = format.facts(transcript, name: name, locator: locator, modifiedAt: bytes.closing.modifiedAt,
                                          shared: shared)
                }
                counters.update { $0.parses += 1 }
                used += head.count + (bytes.tail?.count ?? 0) + bytes.shared.values.reduce(0) { $0 + $1.count }
                if case .summary(let value) = parsed { summary = value }
            }
            return TranscriptRead(identity: identity.verdict, summary: summary, signature: bytes.closing,
                                  bytesRead: used, sharedRevision: nil)
        }
    }

    /// An Antigravity conversation: its rows, read by the host's own
    /// SQLite (`AntigravityRemote`), handed to the format as one record, as
    /// the local store does. A database whose stats moved during the read,
    /// or that was busy, is read again, three times, then
    /// `.changedDuringRead`.
    private func readAntigravity(_ locator: TranscriptLocator, expecting id: String, facts: Bool) async throws -> TranscriptRead {
        let format = AntigravityFormat()
        let path = RemotePath(locator.path)
        guard let name = format.name(path: locator.path), Self.isNormal(path) else {
            throw TranscriptReadError.unreadable("not an Antigravity conversation")
        }
        // The summaries file beside the conversations folder.
        let parts = path.bytes.split(separator: Self.slash, omittingEmptySubsequences: false)
        let root = Array(parts.dropLast(2).joined(separator: [Self.slash]))
        let summaries = RemotePath(bytes: root).appending("/conversation_summaries.db")
        var changes = 0
        while true {
            let answer = try await readAntigravityOnce(locator.path, summaries: summaries.string, id: name.threadID, facts: facts)
            switch answer {
            case .missing: throw TranscriptReadError.missing
            case .unreadable(let why): throw TranscriptReadError.unreadable(why)
            case .busy:
                changes += 1
                if changes >= Self.attempts { throw TranscriptReadError.changedDuringRead }
            case .rows(let opening, let closing, let record):
                guard opening == closing else {
                    changes += 1
                    if changes >= Self.attempts { throw TranscriptReadError.changedDuringRead }
                    continue
                }
                let identityLine = AntigravityFormat.Record(ids: record.ids, summary: nil, firstUserStep: nil).encoded()
                let verdict = format.identity(lines: [identityLine], expecting: id)
                var summary: TranscriptSummary?
                var used = identityLine.count
                if facts, verdict == .verified {
                    let data = record.encoded()
                    used = data.count
                    let bytes = TranscriptBytes(head: data, tail: nil, fileSize: data.count,
                                                window: max(data.count + 1, TranscriptBytes.defaultWindow))
                    counters.update { $0.parses += 1 }
                    if case .summary(let value) = format.facts(bytes, name: name, locator: locator,
                                                                 modifiedAt: closing.modifiedAt, shared: .empty) {
                        summary = value
                    }
                }
                return TranscriptRead(identity: verdict, summary: summary, signature: closing, bytesRead: used,
                                      sharedRevision: nil)
            }
        }
    }

    private func readAntigravityOnce(_ path: String, summaries: String, id: String,
                                     facts: Bool) async throws -> AntigravityRemote.ReadAnswer {
        try await admitted(bypass: false, cancelled: TranscriptReadError.transport("the read was cancelled")) {
            TranscriptReadError.transport($0)
        }
        defer { release() }
        let context: RemoteTranscriptContext
        do { context = try await provider.transcriptContext(sessionIDs: [], refresh: false) } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        counters.update { $0.reads += 1 }
        let output: RemoteOutput
        do {
            output = try await context.exec.run(script: AntigravityRemote.readProgram,
                                                args: [path, summaries, id, facts ? "1" : "0"],
                                                deadline: AntigravityRemote.readDeadline)
        } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        guard output.reachedCommand, output.status == 0, let answer = AntigravityRemote.parseRead(output.data, id: id) else {
            await transportFailed()
            throw TranscriptReadError.transport(Self.failureLine(output, what: "the read"))
        }
        succeeded()
        return answer
    }

    func transcriptTail(_ locator: TranscriptLocator, agent: Agent, matching signature: TranscriptSignature) async -> TranscriptTail? {
        let limit = TranscriptTail.window + 1
        guard case .bytes(let read)? = try? await readOnce(locator.path, headBytes: 0, window: limit,
                                                           facts: false, home: "", id: "", tailOnly: true),
              read.opening == signature, read.closing == signature, read.head.isEmpty,
              let tail = read.tail, tail.count == min(read.closing.size, limit) else { return nil }
        return TranscriptFormats.format(for: agent).conversationTail(tail, startsAtBeginning: tail.count == read.closing.size)
    }

    private func readOnce(_ path: String, headBytes: Int, window: Int, facts: Bool, home: String,
                          id: String, tailOnly: Bool = false) async throws -> RemoteTranscripts.ReadAnswer {
        try await admitted(bypass: false, cancelled: TranscriptReadError.transport("the read was cancelled")) {
            TranscriptReadError.transport($0)
        }
        defer { release() }
        let context: RemoteTranscriptContext
        do { context = try await provider.transcriptContext(sessionIDs: [], refresh: false) } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        counters.update { $0.reads += 1 }
        let output: RemoteOutput
        let mode = tailOnly ? "2" : (facts ? "1" : "0")
        do {
            output = try await context.exec.run(script: RemoteTranscripts.readScript,
                                                args: [path, String(headBytes), String(window), mode, home, id,
                                                       String(responseBudget)],
                                                deadline: RemoteTranscripts.readDeadline)
        } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        guard output.reachedCommand, output.status == 0, let answer = RemoteTranscripts.parseRead(output.data) else {
            await transportFailed()
            throw TranscriptReadError.transport(Self.failureLine(output, what: "the read"))
        }
        succeeded()
        return answer
    }

    /// A rollout's Codex home from its path's own shape
    /// (`<home>/sessions/YYYY/MM/DD/rollout-….jsonl`), for a file no
    /// listing named; nil for any other shape.
    static func codexHome(of path: RemotePath) -> RemotePath? {
        guard isNormal(path) else { return nil }
        let parts = path.bytes.split(separator: slash, omittingEmptySubsequences: false)
        guard parts.count >= 7, parts[parts.count - 1].starts(with: Array("rollout-".utf8)),
              parts[parts.count - 5].elementsEqual(Array("sessions".utf8)) else { return nil }
        let digits = { (part: ArraySlice<UInt8>, count: Int) in part.count == count && part.allSatisfy { (0x30...0x39).contains($0) } }
        guard digits(parts[parts.count - 4], 4), digits(parts[parts.count - 3], 2), digits(parts[parts.count - 2], 2) else { return nil }
        let home = Array(parts[..<(parts.count - 5)].joined(separator: [slash]))
        return home.isEmpty ? nil : RemotePath(bytes: home)
    }
}
