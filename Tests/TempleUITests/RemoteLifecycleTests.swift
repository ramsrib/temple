import XCTest
import Foundation
@testable import TempleCore
@testable import TempleUI
import TempleTerminalAPI

/// A host whose answers a test scripts: a small model of the run store, so
/// the tab side (open, exit, close, quit) is driven through the state table
/// (docs/designs/remote-ssh.md sections 3 and 5) without a network.
@MainActor
final class FakeRemoteHost: RemoteSessionHost {
    struct Run: Equatable {
        var handle: String
        var sessionID: String
        var attachment = 1
        var ended = false
        var leftRunning: RemoteLeftRunningReason?
        var resume: Bool
        var confirmed = false
        var dismissed = false
    }

    let hostName: String
    var runs: [Run] = []
    private var counter = 0

    var collectResult: RemoteLaunchOutcome = .ok(directory: "/home/u/project")
    var liveness: RemoteLiveness = .present
    var stopResult: RemoteStopResult = .stopped
    /// What `runningCommands` answers (Restart's question).
    var commands: RunningCommands = .found([])
    var commandChecks: [String] = []
    /// Holds a command check until released.
    var commandsGate: (() async -> Void)?
    /// Per run, over `stopResult`.
    var stopResults: [String: RemoteStopResult] = [:]
    /// Holds a stop until released (a quit's hung query), by handle; a
    /// held stop that is cancelled throws, as one with no answer does.
    var stopGate: ((String) async -> Void)?
    var openError: Error?
    /// Fails `open` only (a fresh run or resume), not `reattach`.
    var freshOpenError: Error?
    /// An ordinary open that finds the run live, reserves it, then fails
    /// attaching (a restored tab after a sleep).
    var openAttachPreparationError: String?
    var openGate: (() async -> Void)?
    /// Holds only the opens of one session.
    var openGateBySession: [String: () async -> Void] = [:]
    /// Holds an exit check until released.
    var exitGate: (() async -> Void)?
    var diagnosticsText: String?
    var decision = false
    var decisionChecked = true
    var diagnosticsGate: (() async -> Void)?
    var collectGate: (() async -> Void)?
    private(set) var retired = false

    private(set) var opens: [(sessionID: String, resume: Bool, directory: String, resumeAnyway: Bool, startNew: Bool,
                              resumeUnconfirmed: Bool)] = []
    private(set) var collects: [String] = []
    private(set) var stops: [(handle: String, fromAttachedTab: Bool)] = []
    private(set) var leftRunningCalls: [(handle: String, reason: RemoteLeftRunningReason)] = []
    private(set) var abandoned: [String] = []
    private(set) var unproven: [String] = []
    private(set) var kept: [String] = []
    private(set) var discarded: [String] = []

    /// What `readPeerTemple` answers, and how many times it was asked.
    var peerRead: PeerRead = .noTemple
    var peerGate: (() async -> Void)?
    private(set) var peerReads = 0

    init(_ name: String) { hostName = name }

    func readPeerTemple() async -> PeerRead {
        peerReads += 1
        await peerGate?()
        return peerRead
    }

    func availability(_ agent: Agent) -> LaunchAvailability { .available }
    func prepare(_ spec: AgentLaunchSpec) throws -> AgentLaunch { throw HostLaunchError.preparation("async only") }

    func live(_ sessionID: String) -> Int? { runs.lastIndex { $0.sessionID == sessionID && !$0.ended && !$0.dismissed } }

    /// Each open's `freshEnvironment` (Restart, ADR-049), by session.
    private(set) var freshOpens: [(sessionID: String, fresh: Bool)] = []
    /// What the host says of a session about to be resumed there (ADR-069):
    /// anything but `.notSeen` stops a creation, unless asked for anyway.
    var runningCheck: RunningCheck = .notSeen
    /// Holds only the already-running check (`!evenIfRunning`).
    var runningCheckGate: (() async -> Void)?
    /// Each open's `evenIfRunning`.
    private(set) var evenIfRunningOpens: [Bool] = []
    func open(agent: Agent, sessionID: String, resume: Bool, directory: String, resumeAnyway: Bool,
              startNew: Bool, resumeUnconfirmed: Bool, freshEnvironment: Bool,
              prompt: String?, evenIfRunning: Bool) async throws -> RemoteOpenResult {
        evenIfRunningOpens.append(evenIfRunning)
        if resume, !startNew, !resumeAnyway, !evenIfRunning, live(sessionID) == nil, !decision || resumeUnconfirmed {
            if let runningCheckGate { await runningCheckGate() }
            if runningCheck != .notSeen {
                opens.append((sessionID, resume, directory, resumeAnyway, startNew, resumeUnconfirmed))
                freshOpens.append((sessionID, freshEnvironment))
                if let openGate { await openGate() }
                return .alreadyRunning(runningCheck)
            }
        }
        return try await open(agent: agent, sessionID: sessionID, resume: resume, directory: directory, resumeAnyway: resumeAnyway,
                              startNew: startNew, resumeUnconfirmed: resumeUnconfirmed, freshEnvironment: freshEnvironment,
                              prompt: prompt)
    }

    func open(agent: Agent, sessionID: String, resume: Bool, directory: String, resumeAnyway: Bool,
              startNew: Bool, resumeUnconfirmed: Bool, freshEnvironment: Bool) async throws -> RemoteOpenResult {
        opens.append((sessionID, resume, directory, resumeAnyway, startNew, resumeUnconfirmed))
        freshOpens.append((sessionID, freshEnvironment))
        if let openGate { await openGate() }
        if let gate = openGateBySession[sessionID] { await gate() }
        if let openError { throw openError }
        if let freshOpenError { throw freshOpenError }
        if let index = live(sessionID), !resumeAnyway, !startNew {
            runs[index].attachment += 1
            if let openAttachPreparationError {
                throw RemoteReattachFailure(handle: runs[index].handle, attachment: runs[index].attachment,
                                            message: openAttachPreparationError)
            }
            runs[index].leftRunning = nil
            return .plan(RemoteOpenPlan(handle: runs[index].handle, attachment: runs[index].attachment, creating: false,
                                        command: TerminalCommand(argv: ["ssh", "attach", runs[index].handle], cwd: "/Users/me"),
                                        displayArgv: ["claude", "--resume", sessionID],
                                        evidenceDirectory: "/home/u/evidence",
                                        stage: stageAfterSpawn ? "stage-\(runs[index].handle)" : nil))
        }
        if decision, resume, !startNew, !resumeAnyway, !resumeUnconfirmed { return .needsDecision(checked: decisionChecked) }
        counter += 1
        let run = Run(handle: "h\(counter)", sessionID: sessionID, resume: resume && !startNew)
        runs.append(run)
        return .plan(RemoteOpenPlan(handle: run.handle, attachment: 1, creating: true,
                                    command: TerminalCommand(argv: ["ssh", "create", run.handle], cwd: "/Users/me"),
                                    displayArgv: ["claude", run.resume ? "--resume" : "--session-id", sessionID],
                                    stage: stageAfterSpawn ? "stage-\(run.handle)" : nil))
    }

    private(set) var reattaches: [String] = []
    var reattachGate: (() async -> Void)?
    /// A reattach that reserves the run's next attachment, then fails its
    /// preparation (the real one's staging over a half-down connection).
    var reattachPreparationError: String?
    /// After that reservation, another client reserves the run too.
    var anotherClientAttachesDuringPreparation = false
    func reattach(agent: Agent, sessionID: String, directory: String, handle: String) async throws -> RemoteOpenResult {
        reattaches.append(handle)
        if let reattachGate { await reattachGate() }
        if let openError { throw openError }
        if let reattachPreparationError, let index = runs.firstIndex(where: { $0.handle == handle }) {
            runs[index].attachment += 1
            let reserved = runs[index].attachment
            if anotherClientAttachesDuringPreparation { runs[index].attachment += 1 }
            throw RemoteReattachFailure(handle: handle, attachment: reserved, message: reattachPreparationError)
        }
        guard let index = runs.firstIndex(where: { $0.handle == handle && $0.sessionID == sessionID && !$0.ended && !$0.dismissed }) else {
            // A pending run identified meanwhile serves the session too.
            if let index = pending.firstIndex(where: { $0.handle == handle && $0.sessionID == sessionID && !$0.ended && !$0.dismissed }) {
                pending[index].attachment += 1
                return .plan(RemoteOpenPlan(handle: handle, attachment: pending[index].attachment, creating: false,
                                            command: TerminalCommand(argv: ["ssh", "attach", handle], cwd: "/Users/me"),
                                            displayArgv: ["codex"], evidenceDirectory: "/home/u/evidence"))
            }
            // A known end is one; a dismissed, untracked or another
            // session's run says nothing about the agent.
            let known = runs.first { $0.handle == handle }.map { $0.sessionID == sessionID && !$0.dismissed && $0.ended }
                ?? pending.first { $0.handle == handle }.map { $0.sessionID == sessionID && !$0.dismissed && $0.ended }
            return known == true ? .ended : .unavailable
        }
        runs[index].attachment += 1
        runs[index].leftRunning = nil
        return .plan(RemoteOpenPlan(handle: handle, attachment: runs[index].attachment, creating: false,
                                    command: TerminalCommand(argv: ["ssh", "attach", handle], cwd: "/Users/me"),
                                    displayArgv: ["claude", "--resume", sessionID],
                                    evidenceDirectory: "/home/u/evidence",
                                    stage: stageAfterSpawn ? "stage-\(handle)" : nil))
    }

    func abandon(_ handle: String) async { abandoned.append(handle) }
    func collect(_ handle: String) async -> RemoteLaunchOutcome {
        collects.append(handle)
        if let collectGate { await collectGate() }
        return collectResult
    }
    func diagnostics(_ handle: String) async -> String? {
        if let diagnosticsGate { await diagnosticsGate() }
        return diagnosticsText
    }
    /// What `markCreationUnproven` answers: nil, or why the creation was
    /// recorded failed instead (its launch never reached the host).
    var unsentReason: String?
    func markCreationUnproven(_ handle: String) async -> String? {
        unproven.append(handle)
        return unsentReason
    }

    /// Staging after the spawn: plans carry a stage when `stageAfterSpawn`.
    var stageAfterSpawn = false
    var stageResult: RemoteStageResult = .staged
    var stageGate: (() async -> Void)?
    private(set) var stages: [String] = []
    func stage(_ name: String) async -> RemoteStageResult {
        stages.append(name)
        if let stageGate { await stageGate() }
        // An answer that had already arrived: the gate decides what shows.
        return stageResult
    }

    var discardGate: (() async -> Void)?
    var discardError: Error?
    func discard(sessionID: String) async throws {
        discarded.append(sessionID)
        if let discardGate { await discardGate() }
        if let discardError { throw discardError }
        for index in runs.indices where runs[index].sessionID == sessionID { runs[index].dismissed = true }
    }

    /// What the run's last client's command wrote, consumed by the read.
    var clientExitStatus: Int32?
    private(set) var statusReads: [(String, Int)] = []
    func clientExitStatus(_ handle: String, attachment: Int) async -> Int32? {
        statusReads.append((handle, attachment))
        defer { clientExitStatus = nil }
        return clientExitStatus
    }

    private(set) var exitChecks = 0
    /// What the next exit checks answer, in order (then `liveness`).
    var livenessAnswers: [RemoteLiveness] = []
    func exitCheck(_ handle: String) async -> RemoteLiveness {
        exitChecks += 1
        if let exitGate { await exitGate() }
        let liveness = livenessAnswers.isEmpty ? self.liveness : livenessAnswers.removeFirst()
        let ended = liveness == .absent || liveness == .hostRestarted || liveness == .serverGone
        if ended, let index = runs.firstIndex(where: { $0.handle == handle }) { runs[index].ended = true }
        if ended, let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].ended = true }
        return liveness
    }

    func attachment(of handle: String) async -> Int? {
        runs.first { $0.handle == handle }?.attachment ?? pending.first { $0.handle == handle }?.attachment
    }

    func stop(_ handle: String, fromAttachedTab: Bool) async throws -> RemoteStopResult {
        stops.append((handle, fromAttachedTab))
        if let stopGate { await stopGate(handle) }
        let stopResult = stopResults[handle] ?? self.stopResult
        // An answer that arrives after a cancellation is still an answer
        // (the real stop writes it); the caller's gate decides what shows.
        if stopResult == .stopped, let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].ended = true }
        guard let index = runs.firstIndex(where: { $0.handle == handle }) else { return stopResult }
        switch stopResult {
        case .stopped: runs[index].ended = true
        case .leftRunning(let reason, _): runs[index].leftRunning = reason
        case .unrecorded: break
        }
        return stopResult
    }

    func runningCommands(_ handle: String) async -> RunningCommands {
        commandChecks.append(handle)
        if let commandsGate { await commandsGate() }
        return commands
    }

    func leaveRunning(_ handle: String, reason: RemoteLeftRunningReason) async {
        leftRunningCalls.append((handle, reason))
        if let index = runs.firstIndex(where: { $0.handle == handle }), !runs[index].ended { runs[index].leftRunning = reason }
    }

    func hasLiveRun(sessionID: String) -> Bool { live(sessionID) != nil }
    var liveRunGate: (() async -> Void)?
    /// The run store could not be read: the lookup throws this.
    var liveRunError: Error?
    func liveRunHandle(sessionID: String) async throws -> String? {
        if let liveRunGate { await liveRunGate() }
        if let liveRunError { throw liveRunError }
        return live(sessionID).map { runs[$0].handle }
    }
    func manualStopCommand(handle: String) -> String { "tmux -L temple kill-session -t temple-\(handle)" }
    var tracked: (sessions: [RemoteTrackedSession], checked: Bool) = ([], true)
    var trackedGate: (() async -> Void)?
    func trackedSessions() async -> (sessions: [RemoteTrackedSession], checked: Bool) {
        if let trackedGate { await trackedGate() }
        return tracked
    }
    func keep(_ handle: String) async { kept.append(handle) }
    var unnoticed = 0
    /// Unnoticed runs whose tab was connected when Temple quit.
    var unnoticedQuit = 0
    /// Their handles, when a test names them (else made up from the counts).
    var unnoticedQuitHandles: [String]?
    var hostAnswers = true
    var contactGate: (() async -> Void)?
    func contactLeftRunning() async -> (closed: [String], quit: [String])? {
        if let contactGate { await contactGate() }
        guard hostAnswers else { return nil }
        return ((0..<unnoticed).map { "closed-\($0)" },
                unnoticedQuitHandles ?? (0..<unnoticedQuit).map { "quit-\($0)" })
    }
    func noticeLeftRunning() async { unnoticed = 0; unnoticedQuit = 0 }
    var folder: RemoteFolderCheck = .missing
    var folderGate: (() async -> Void)?
    func checkFolder(_ path: String) async -> RemoteFolderCheck {
        if let folderGate { await folderGate() }
        return folder
    }
    /// What `copyFile` answers for each file (`/host/tmp/<name>` by default).
    var copyResult: ((URL) -> RemoteFileCopy)?
    var copyGate: (() async -> Void)?
    private(set) var copies: [URL] = []
    func copyFile(_ file: URL, handle: String, attachment: Int) async -> RemoteFileCopy {
        copies.append(file)
        if let copyGate { await copyGate() }
        return copyResult?(file) ?? .copied(path: "/host/tmp/" + file.lastPathComponent)
    }
    func retire() { retired = true }

    // MARK: Codex identity

    /// A pending Codex run as the fake keeps it.
    struct Pending: Equatable {
        var handle: String
        var directory: String
        var agent: Agent = .codex
        var sessionID: String?
        var attachment = 1
        var ended = false
        var dismissed = false
        var tabClosed = false
        var typed = false
        var claimed = false
        var joined = false
    }
    var pending: [Pending] = []
    private var pendingCounter = 0
    var pendingOpenGate: (() async -> Void)?
    private(set) var pendingOpens: [(handle: String?, directory: String)] = []
    private(set) var pendingOpenAgents: [Agent] = []
    func openPending(agent: Agent, handle: String?, directory: String,
                     freshEnvironment: Bool) async throws -> RemotePendingOpenResult {
        pendingOpens.append((handle, directory))
        pendingOpenAgents.append(agent)
        if let pendingOpenGate { await pendingOpenGate() }
        if let openError { throw openError }
        guard let handle else {
            pendingCounter += 1
            let run = Pending(handle: "p\(pendingCounter)", directory: directory, agent: agent)
            pending.append(run)
            return .plan(RemoteOpenPlan(handle: run.handle, attachment: 1, creating: true,
                                        command: TerminalCommand(argv: ["ssh", "create", run.handle], cwd: "/Users/me"),
                                        displayArgv: ["codex"]))
        }
        guard let index = pending.firstIndex(where: { $0.handle == handle && !$0.dismissed }) else {
            throw RemoteRunNotTracked(message: "Temple no longer tracks this session on \(hostName).")
        }
        if let id = pending[index].sessionID { return .identified(id, directory: pending[index].directory) }
        if pending[index].ended { return .ended }
        pending[index].attachment += 1
        pending[index].tabClosed = false
        return .plan(RemoteOpenPlan(handle: handle, attachment: pending[index].attachment, creating: false,
                                    command: TerminalCommand(argv: ["ssh", "attach", handle], cwd: "/Users/me"),
                                    displayArgv: ["codex"], evidenceDirectory: "/home/u/evidence"))
    }

    /// What the next identity checks answer (then `identityResult`).
    var identityAnswers: [RemoteIdentity] = []
    var identityResult: RemoteIdentity = .inconclusive("no session file is open right now", lasting: false, ended: false)
    var identityGate: (() async -> Void)?
    private(set) var identifies: [String] = []
    func identify(_ handle: String) async -> RemoteIdentity {
        identifies.append(handle)
        let answer = identityAnswers.isEmpty ? identityResult : identityAnswers.removeFirst()
        if let identityGate { await identityGate() }
        claim(answer, handle)
        return answer
    }

    private func claim(_ answer: RemoteIdentity, _ handle: String) {
        if case .adopted(let id, _) = answer, let index = pending.firstIndex(where: { $0.handle == handle }) {
            pending[index].sessionID = id
            pending[index].claimed = true
        }
    }

    /// The run store, as a hand-over obligation holds it: kept (and
    /// written) whatever becomes of this host's registry entry. Fails as
    /// many times as `ledgerFailures` says.
    var ledgerFailures = 0
    var ledgerGate: (() async -> Void)?
    private(set) var ledgerWrites: [String] = []
    final class Ledger: RemoteRunLedger {
        weak var host: FakeRemoteHost?
        init(_ host: FakeRemoteHost) { self.host = host }
        func markTabClosed(_ handle: String, sessionID: String) async throws {
            guard let host else { return }
            host.ledgerWrites.append(handle)
            if let gate = host.ledgerGate { await gate() }
            if host.ledgerFailures > 0 {
                host.ledgerFailures -= 1
                throw CocoaError(.fileWriteUnknown)
            }
            // As the store's statement: only while the run holds that claim.
            if let run = host.pending.first(where: { $0.handle == handle }), run.sessionID != sessionID { return }
            host.closedPending.append(handle)
            if let index = host.pending.firstIndex(where: { $0.handle == handle }) { host.pending[index].tabClosed = true }
        }
    }
    var ledgerOverride: RemoteRunLedger?
    func runLedger() -> RemoteRunLedger? { ledgerOverride ?? Ledger(self) }

    private(set) var inputs: [String] = []
    /// How many input writes fail before one is written.
    var inputFailures = 0
    func recordInput(_ handle: String) async throws {
        inputs.append(handle)
        if inputFailures > 0 {
            inputFailures -= 1
            throw CocoaError(.fileWriteUnknown)
        }
        if let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].typed = true }
    }

    var suggestionsResult: RemoteSuggestions = .candidates([])
    var suggestionsGate: (() async -> Void)?
    private(set) var suggestionLookups: [String] = []
    /// As the host does: a declined candidate is never offered again for
    /// its run (opt-in, so older tests keep their fixed answers).
    var excludesDeclined = false
    /// Answers for the next lookups, in order, each with its own gate
    /// (then `suggestionsResult`).
    var suggestionsQueue: [(gate: (() async -> Void)?, answer: RemoteSuggestions)] = []
    func suggestions(_ handle: String) async -> RemoteSuggestions {
        suggestionLookups.append(handle)
        if !suggestionsQueue.isEmpty {
            let next = suggestionsQueue.removeFirst()
            if let gate = next.gate { await gate() }
            return next.answer
        }
        if let suggestionsGate { await suggestionsGate() }
        guard excludesDeclined, case .candidates(let found) = suggestionsResult else { return suggestionsResult }
        let declined = Set(declines.filter { $0.handle == handle }.map(\.path))
        return .candidates(found.filter { !declined.contains($0.rolloutPath) })
    }

    var confirmResult: RemoteIdentity?
    var confirmGate: (() async -> Void)?
    private(set) var confirms: [(handle: String, sessionID: String)] = []
    /// Temple's own yeses (`automatic`), apart from the user's.
    private(set) var automaticConfirms: [(handle: String, sessionID: String)] = []
    func confirm(_ handle: String, suggestion: RemoteSuggestion, automatic: Bool) async -> RemoteIdentity {
        if automatic {
            automaticConfirms.append((handle, suggestion.sessionID))
        } else {
            confirms.append((handle, suggestion.sessionID))
        }
        if let confirmGate { await confirmGate() }
        // As the store's claim: never automatic for a run with a decline.
        if automatic, declines.contains(where: { $0.handle == handle }) {
            return .inconclusive("that session was declined for this one", lasting: false, ended: false)
        }
        let answer = confirmResult ?? .adopted(suggestion.sessionID, directory: suggestion.directory)
        claim(answer, handle)
        return answer
    }

    var declineError: Error?
    var declineGate: (() async -> Void)?
    var declines: [(handle: String, path: String)] = []
    func decline(_ handle: String, rolloutPath: String) async throws {
        declines.append((handle, rolloutPath))
        if let declineGate { await declineGate() }
        if let declineError { throw declineError }
    }

    var releaseAction: ((String, String) async throws -> Void)?
    private(set) var released: [(handle: String, sessionID: String)] = []
    func releaseClaim(_ handle: String, sessionID: String) async throws {
        released.append((handle, sessionID))
        if let releaseAction { try await releaseAction(handle, sessionID) }
        if let index = pending.firstIndex(where: { $0.handle == handle }) {
            pending[index].sessionID = nil
            pending[index].claimed = false
        }
        unjoined.removeAll { $0.handle == handle }
    }

    private(set) var joinedMarks: [String] = []
    func markJoined(_ handle: String) async throws {
        joinedMarks.append(handle)
        if let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].joined = true }
    }

    var unjoined: [(handle: String, sessionID: String, directory: String?)] = []
    var unjoinedAgent: Agent = .codex
    func unjoinedClaims() async -> [(handle: String, sessionID: String, agent: Agent, directory: String?)] {
        unjoined.map { ($0.handle, $0.sessionID, unjoinedAgent, $0.directory) }
    }

    var pendingRunsAnswer: (() -> [RemotePendingRun])?
    var pendingRunsGate: (() async -> Void)?
    func pendingRuns() async -> [RemotePendingRun] {
        if let pendingRunsGate { await pendingRunsGate() }
        if let pendingRunsAnswer { return pendingRunsAnswer() }
        return pending.filter { ($0.sessionID == nil || $0.claimed) && !$0.dismissed && !$0.tabClosed }
            .map { RemotePendingRun(handle: $0.handle, agent: $0.agent, directory: $0.directory, ended: $0.ended,
                                    sessionID: $0.claimed ? $0.sessionID : nil, typed: $0.typed, joined: $0.joined) }
    }

    fileprivate(set) var closedPending: [String] = []
    var closePendingError: Error?
    func closePendingTab(_ handle: String) async throws {
        closedPending.append(handle)
        if let closePendingError { throw closePendingError }
        if let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].tabClosed = true }
    }

    var dismissRunError: Error?
    var dismissRunGate: (() async -> Void)?
    private(set) var dismissedRuns: [String] = []
    func dismissRun(_ handle: String) async throws {
        dismissedRuns.append(handle)
        if let dismissRunGate { await dismissRunGate() }
        if let dismissRunError { throw dismissRunError }
        if let index = pending.firstIndex(where: { $0.handle == handle }) { pending[index].dismissed = true }
    }
}

@MainActor
final class RemoteLifecycleTests: XCTestCase {
    let hostID = HostID(rawValue: "box")
    var remote: FakeRemoteHost!
    var factory: FakeTerminalSurfaceFactory!
    var model: OpenSessionsModel!
    var persistence: UserDefaultsTabPersistence!
    var rows: [SessionKey: Session] = [:]
    var recordedDirectories: [(String, HostID, String)] = []
    var notices: [String] = []

    override func setUp() async throws {
        remote = FakeRemoteHost("box")
        factory = FakeTerminalSurfaceFactory()
        persistence = UserDefaultsTabPersistence(defaults: Fixture.uniqueDefaults())
        makeModel()
    }

    func makeModel(launcher: ((HostID) -> (any HostLauncher)?)? = nil) {
        let remote = self.remote!
        let host = hostID
        model = OpenSessionsModel(surfaceFactory: factory, appearanceProvider: { .default },
            runtime: SessionRuntimeController(gracefulTimeout: 0.3), registry: InMemoryProcessRegistry(),
            persistence: persistence,
            launcherForHost: launcher ?? { $0 == host ? remote : nil })
        model.earlyExitGraceSeconds = 0.5
        model.remoteTabs.recordPollDelays = [0.01]
        model.settleDelaySeconds = 60
        model.sessionRow = { [weak self] in self?.rows[$0] }
        model.launchDirectoryHandler = { [weak self] key, directory in self?.recordedDirectories.append((key.id, key.host, directory)) }
        model.remoteTabs.noticeHandler = { [weak self] _, message in self?.notices.append(message) }
    }

    private func settle(_ condition: @autoclosure () -> Bool, timeout: TimeInterval = 3, _ message: String = "",
                        file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private func openRow(_ id: String = "s1", directory: String = "/home/u/project") async -> SessionTab {
        let row = Fixture.row(id, project: directory, host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = model.activeTab!
        await settle(tab.hasLiveProcess, "the tab connects")
        return tab
    }

    /// "Running in a tab" in Running sessions on <host> means this Temple has a live
    /// tab of the run (sol round 1), not that tmux counts a client: the
    /// run of a connected tab is open here; another run, attached from a
    /// terminal or another Temple, is Running; once the tab goes, so does
    /// "In a tab".
    func testInATabMeansALiveTabHere() async throws {
        let tab = await openRow()
        let handle = try XCTUnwrap(tab.remote?.handle)
        func label(_ handle: String) -> String {
            RemoteCopy.trackedState(.present(attached: true),
                                    openHere: model.remoteTabs.hasLiveTab(handle: handle, host: hostID))
        }
        XCTAssertEqual(label(handle), "Running in a tab")
        XCTAssertEqual(label("elsewhere"), "Running", "attached, but not by this Temple")
        XCTAssertFalse(model.remoteTabs.hasLiveTab(handle: handle, host: HostID(rawValue: "other")))
        model.remoteTabs.detach(tab.id)
        await settle(!self.model.tabs.contains { $0 === tab })
        XCTAssertEqual(label(handle), "Running", "detached: running, open nowhere here")
    }

    // MARK: Files dropped or pasted

    /// The agent on the host reads files there: a dropped screenshot is
    /// copied first and the host's path is what gets typed; the tab says
    /// "Copying…" meanwhile and nothing once it is done.
    func testADroppedFileIsCopiedToTheHostAndItsPathThereIsTyped() async throws {
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        let gate = Gate()
        remote.copyGate = { await gate.wait() }
        let files = [URL(fileURLWithPath: "/Users/me/Desktop/shot.png"), URL(fileURLWithPath: "/Users/me/log.txt")]
        var typed: [String]??
        Task { @MainActor in typed = .some(await surface.simulateFiles(files)) }
        await settle(!self.remote.copies.isEmpty)
        XCTAssertEqual(tab.fileCopy?.state, .copying)
        XCTAssertEqual(tab.fileCopy?.names, ["shot.png", "log.txt"])
        await gate.open()
        await settle(typed != nil)
        XCTAssertEqual(typed, .some(["/host/tmp/shot.png", "/host/tmp/log.txt"]))
        XCTAssertEqual(remote.copies, files)
        XCTAssertNil(tab.fileCopy, "done: nothing more to say")
        XCTAssertTrue(tab.fileCopyFailures.isEmpty)
    }

    /// A copy that fails types nothing (never a path that isn't there) and
    /// says why; the files after it are not sent.
    func testAFailedCopyTypesNothingAndSaysWhy() async throws {
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        remote.copyResult = { _ in .failed("only 10 of 20 bytes arrived") }
        let typed = await surface.simulateFiles([URL(fileURLWithPath: "/a.png"), URL(fileURLWithPath: "/b.png")])
        XCTAssertNil(typed)
        XCTAssertEqual(remote.copies.count, 1)
        XCTAssertEqual(tab.fileCopyFailures.map(\.state), [.failed("only 10 of 20 bytes arrived")])
        // A second failure waits behind the first rather than replacing it.
        _ = await surface.simulateFiles([URL(fileURLWithPath: "/c.png")])
        XCTAssertEqual(tab.fileCopyFailures.map(\.names), [["a.png"], ["c.png"]])
        XCTAssertEqual(tab.fileCopyFailures.map(\.total), [2, 1])
        XCTAssertNil(tab.fileCopy)
        XCTAssertEqual(RemoteCopy.copyFailed("a.png", of: 2, to: "box"),
                       "Couldn't copy a.png to box, so none of the 2 files were added to your prompt.")
        XCTAssertEqual(RemoteCopy.copyFailed("the image", of: 1, to: "box"),
                       "Couldn't copy the image to box. Your prompt is unchanged.")
    }

    /// The tab's client ended while the file went (a detach, a dropped
    /// connection): nothing is typed into a terminal with no agent behind it.
    func testACopyThatOutlivesItsConnectionTypesNothing() async throws {
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        let gate = Gate()
        remote.copyGate = { await gate.wait() }
        var typed: [String]??
        Task { @MainActor in typed = .some(await surface.simulateFiles([URL(fileURLWithPath: "/a.png")])) }
        await settle(!self.remote.copies.isEmpty)
        surface.simulateExit(status: 0)
        XCTAssertNil(tab.fileCopy, "the copy was let go with its client")
        await gate.open()
        await settle(typed != nil)
        XCTAssertEqual(typed, .some(nil))
        XCTAssertTrue(tab.fileCopyFailures.isEmpty, "nothing said about a copy nobody waits for")
    }

    /// An image with no file of its own is "the image", not Temple's name for it.
    func testAPastedImageIsCalledTheImage() {
        let spilled = FileManager.default.temporaryDirectory.appendingPathComponent("Temple/dropped-images/1F2E/image.png")
        XCTAssertEqual(RemoteTabController.copyName(spilled), "the image")
        XCTAssertEqual(RemoteTabController.copyName(URL(fileURLWithPath: "/Users/me/dropped-images/diagram.png")),
                       "diagram.png", "a folder of the person's own with that name")
        XCTAssertEqual(RemoteTabController.copyName(URL(fileURLWithPath: "/Users/me/shot.png")), "shot.png")
        XCTAssertEqual(RemoteCopy.copyingFiles(["the image"], to: "box"),
                       "Copying the image to box, then adding its path to your prompt…")
    }

    /// A tab on this Mac types this Mac's paths, as before; nothing is copied.
    func testALocalTabTypesThisMacsPaths() async throws {
        let local = LocalHostLauncher(binaryPath: { _ in "/bin/claude" }, extraArgs: { _ in [] },
                                      folderEvidence: { _ in .unknown })
        makeModel(launcher: { [hostID, remote] in $0 == hostID ? remote : ($0.isLocal ? local : nil) })
        let row = Fixture.row("l1", project: "/tmp", host: .local)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        let typed = await surface.simulateFiles([URL(fileURLWithPath: "/Users/me/shot one.png")])
        XCTAssertEqual(typed, ["/Users/me/shot one.png"])
        XCTAssertTrue(remote.copies.isEmpty)
        XCTAssertNil(tab.fileCopy)

        // An image that couldn't be written to a file says so on the tab,
        // until dismissed (Mentes 5153534b).
        surface.simulateImageNotSaved("The disk is full.")
        XCTAssertEqual(tab.fileCopyFailures.map(\.state), [.imageNotSaved("The disk is full.")])
        XCTAssertEqual(tab.fileCopyFailures.map(\.names), [["the image"]])
    }

    // MARK: Links

    /// Links the person clicks, handed to a stand-in for the Mac.
    private final class Opened {
        var opened: [String] = [], asked: [String] = [], answers = true
        @MainActor func opener(app: String?) -> LinkOpener {
            LinkOpener(open: { self.opened.append($0.absoluteString); return self.answers },
                       reveal: { _ in }, appName: { _ in app },
                       ask: { _, app, _, open in self.asked.append(app); open() })
        }
    }

    /// A web link in a tab on a host opens on this Mac; a file or a
    /// `localhost` address there can't, and the tab says so until another
    /// link is clicked or the note is dismissed (ADR-065).
    func testALinkInATabOnAHostOpensHereOrSaysWhyNot() async throws {
        let mac = Opened()
        model.linkOpener = mac.opener(app: nil)
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        let host = RemoteCopy.displayHost(hostID.rawValue)
        surface.simulateLinkClick("/etc/hosts")
        XCTAssertEqual(tab.linkNote, LinkNote(.fileElsewhere(name: "hosts", machine: host)))
        surface.simulateLinkClick("http://localhost:3000")
        XCTAssertEqual(tab.linkNote, LinkNote(.addressElsewhere(address: "http://localhost:3000", machine: host)))
        XCTAssertEqual(mac.opened, [])
        surface.simulateLinkClick("https://example.com/docs")
        XCTAssertEqual(mac.opened, ["https://example.com/docs"])
        XCTAssertNil(tab.linkNote, "the last click's answer, not an earlier one's")
        surface.simulateLinkClick("nobody:x")
        XCTAssertEqual(tab.linkNote, LinkNote(.noApp("nobody:x")))
    }

    func testALinkInALocalTabOpensThisMacsFilesAndAsksAboutOtherApps() throws {
        let mac = Opened()
        let local = LocalHostLauncher(binaryPath: { _ in "/bin/claude" }, extraArgs: { _ in [] },
                                      folderEvidence: { _ in .unknown })
        makeModel(launcher: { [hostID, remote] in $0 == hostID ? remote : ($0.isLocal ? local : nil) })
        model.linkOpener = mac.opener(app: "Editor")
        let row = Fixture.row("l1", project: "/etc", host: .local)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        surface.simulateLinkClick("./hosts:3")
        XCTAssertEqual(mac.opened, ["file:///etc/hosts"], "from the tab's own folder")
        surface.simulateLinkClick("editor://file/x")
        XCTAssertEqual(mac.asked, ["Editor"])
        XCTAssertEqual(mac.opened.last, "editor://file/x")
        mac.answers = false
        surface.simulateLinkClick("https://example.com")
        XCTAssertEqual(tab.linkNote, LinkNote(.noApp("https://example.com")), "macOS refused it: say so")
    }

    // MARK: Open

    func testANewSessionCreatesThenItsOKAppliesTheCanonicalFolderEverywhere() async throws {
        let tab = model.newSession(agent: .claude, project: Fixture.key("~/project", host: hostID))
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.first?.resume, false)
        XCTAssertEqual(remote.opens.first?.directory, "~/project")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
        XCTAssertEqual(tab.remote?.creating, true)
        XCTAssertEqual(tab.displayArgv, ["claude", "--session-id", tab.sessionID!])
        await settle(!self.recordedDirectories.isEmpty, "the pane's ok is collected")
        // One operation: the row, the tab, its project, recency, the next save.
        XCTAssertEqual(recordedDirectories.first?.2, "/home/u/project")
        XCTAssertEqual(tab.projectPath, "/home/u/project")
        XCTAssertEqual(model.activeProjectKey, Fixture.key("/home/u/project", host: hostID))
        XCTAssertEqual(model.projectKeysByRecency, [Fixture.key("/home/u/project", host: hostID)])
        XCTAssertEqual(persistence.load().first?.projectPath, "/home/u/project")
    }

    func testAnAttachClaimsNoFolder() async throws {
        remote.runs = [.init(handle: "old", sessionID: "s1", resume: false)]
        let tab = await openRow()
        XCTAssertEqual(tab.remote?.creating, false)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "old"])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(remote.collects.isEmpty, "an attach runs no pane and produces no record")
        XCTAssertEqual(recordedDirectories.map(\.2), ["/home/u/evidence"], "only the creation's persisted evidence")
    }

    func testARefusedOpenSpawnsNothingAndSaysWhy() async throws {
        remote.openError = HostLaunchError.preparation("Temple couldn't record this session before starting it: disk full")
        let row = Fixture.row("s1", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(tab.launchPreparationError != nil)
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(tab.launchPreparationError, "Temple couldn't record this session before starting it: disk full")
    }

    func testARemovedHostIsNotSetUpAndIsNeverAsked() async throws {
        makeModel(launcher: { _ in nil })
        let row = Fixture.row("s1", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        XCTAssertEqual(tab.launchPreparationError, "box is not in Temple's hosts, so this session can't open. Add the host in Settings.")
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertTrue(remote.opens.isEmpty)
    }

    func testAClosedTabDuringTheOpenAbandonsTheCreation() async throws {
        let row = Fixture.row("s1", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        model.closeTab(tab.id)
        await settle(!self.remote.abandoned.isEmpty || !self.remote.opens.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(factory.created.isEmpty, "nothing spawns for a tab that went")
        XCTAssertEqual(remote.abandoned, ["h1"])
    }

    // MARK: Exit

    func testExitPresentKeepsTheTabDisconnectedAndOpeningAgainAttaches() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        // Open again: an attach, never a creation (bound to the run).
        model.openSession(rows[SessionKey(id: "s1", host: hostID)]!)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.count, 1)
        XCTAssertEqual(remote.reattaches, ["h1"])
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
        XCTAssertEqual(remote.runs.count, 1)
    }

    /// The host answers and nothing settles it (rare now: the host side
    /// settles a restart and a lost server). Opening again is attach-only;
    /// the band's one button, Resume, starts a new run under the host's
    /// look for a copy already running (ADR-069), with no sheet (ADR-075).
    /// The old run is kept, so its Stop still reaches it.
    func testExitUnknownOffersResumeWhichStartsANewRunUnderTheLookAndKeepsTheOld() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "protocol version mismatch")
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .unknown(reason: "protocol version mismatch"))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.created.count, 1, "nothing on its own")
        XCTAssertEqual(RemoteCopy.unknown("box", agent: .claude, reason: "x"),
                       "Can't tell if Claude Code is still running on box. If it is, Resume asks before starting a second one.")
        // Opening again is attach-only.
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
        factory.created.last?.simulateExit(status: 1)
        await settle(tab.remote?.phase == .unknown(reason: "protocol version mismatch"))
        model.remoteTabs.resumeAnyway(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.last?.resumeAnyway, true)
        XCTAssertEqual(remote.opens.last?.resume, true)
        XCTAssertEqual(remote.evenIfRunningOpens.last, false, "the host looks for a running copy first")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h2"])
        XCTAssertFalse(remote.runs[0].ended, "the old run is kept, so Stop still reaches it")
    }

    // MARK: Reattach on Temple's own

    /// ssh's 255 is the connection failing (a sleep, a network change):
    /// with the session there, the tab is back in it on its own, by an
    /// attach that is not a person's open.
    func testAConnectionFailureWhoseSessionIsThereReattachesOnItsOwn() async throws {
        var opened = 0
        model.openedHandler = { _ in opened += 1; return .joined }
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "reattached")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
        XCTAssertEqual(remote.opens.count, 1, "not an open: an attach bound to the run the tab was in")
        XCTAssertEqual(remote.reattaches, ["h1"])
        XCTAssertEqual(tab.remote?.automatic, true)
        XCTAssertEqual(opened, 1, "a reattach of Temple's own is not a person's open")
        XCTAssertEqual(remote.runs.count, 1)
    }

    /// After a sleep the old connection can be half-down: the reattach's
    /// preparation fails. The tab keeps its run and says it can't tell
    /// (Reconnect in its band), is asked about again, and comes back to
    /// the same run once the host answers, with no relaunch (2026-11-16:
    /// it used to drop the run, leaving no Reconnect and no retry).
    func testAReattachWhosePreparationFailsKeepsTheRunAndRecovers() async throws {
        model.remoteTabs.recheckDelays = [0.05, 0.05, 0.05]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        remote.openError = NSError(domain: "test", code: 1,
                                   userInfo: [NSLocalizedDescriptionKey: "Didn't answer within 10 seconds"])
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.reattaches.count == 1 && tab.remote?.phase != .opening && tab.remote?.phase != .checking,
                     "the reattach was tried and failed")
        XCTAssertEqual(tab.remote?.handle, "h1", "the tab keeps its run")
        XCTAssertNil(tab.launchPreparationError, "not the dead-end launch failure")
        XCTAssertEqual(tab.remote?.phase, .waiting(reason: "Didn't answer within 10 seconds"))
        XCTAssertEqual(tab.remote?.attachment, remote.runs[0].attachment, "the reserved attachment, so its checks are not stale")
        // The network is back: the recheck finds the run and attaches to it.
        remote.openError = nil
        await settle(tab.hasLiveProcess, "recovered on its own")
        XCTAssertEqual(remote.reattaches, ["h1", "h1"])
        XCTAssertEqual(remote.opens.count, 1, "never a new run")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
    }

    /// The failure carries the attachment this reattach reserved: another
    /// client that reserved the run after it is not taken for this tab's.
    func testAFailedReattachKeepsItsOwnReservationNotALaterClients() async throws {
        model.remoteTabs.recheckDelays = []
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        remote.reattachPreparationError = "Didn't answer"
        remote.anotherClientAttachesDuringPreparation = true
        let before = remote.runs[0].attachment
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.reattaches.count == 1 && tab.remote?.phase != .opening && tab.remote?.phase != .checking)
        XCTAssertEqual(tab.remote?.attachment, before + 1, "its own reservation")
        XCTAssertEqual(remote.runs[0].attachment, before + 2, "the other client's is newer")
    }

    /// A person's Reconnect whose run proved ended goes on to an ordinary
    /// open; that open failing is a launch failure, not a failed reattach
    /// of the ended run (which would be rechecked and closed as finished).
    func testAFailedOpenAfterAProvenEndIsALaunchFailureNotAReattach() async throws {
        model.remoteTabs.recheckDelays = [0.02]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        remote.runs[0].ended = true
        remote.freshOpenError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "No space left"])
        model.remoteTabs.reconnect(tab)
        await settle(tab.launchPreparationError != nil, "said as the open's failure")
        XCTAssertNil(tab.remote)
        XCTAssertEqual(tab.launchPreparationError, "No space left")
        XCTAssertTrue(model.tabs.contains { $0 === tab }, "not closed as a finished session")
    }

    /// A failed reattach stays eligible for wake and network-change
    /// recovery after its schedule is spent.
    func testAFailedReattachRecoversOnANetworkChangeAfterItsSchedule() async throws {
        model.remoteTabs.recheckDelays = []
        model.remoteTabs.recheckTriggerDelay = 0.01
        model.remoteTabs.recheckTriggerMinimumInterval = 0
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        remote.reattachPreparationError = "Didn't answer"
        factory.created.last?.simulateExit(status: 0)
        await settle({ if case .waiting? = tab.remote?.phase { return true }; return false }())
        remote.reattachPreparationError = nil
        model.remoteTabs.connectivityMayHaveChanged()
        await settle(tab.hasLiveProcess, "the network change reattached it")
        XCTAssertEqual(remote.opens.count, 1)
    }

    /// A host that keeps saying "present" while every attach fails is not
    /// retried at the first delay forever: each failure takes the schedule
    /// up where the last left it, so it runs out.
    func testRepeatedPreparationFailuresRunTheScheduleOutOnce() async throws {
        model.remoteTabs.recheckDelays = [0.02, 0.02, 0.02]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        remote.reattachPreparationError = "Didn't answer"
        factory.created.last?.simulateExit(status: 0)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(remote.reattaches.count, 4, "the first, then one per delay at most: \(remote.reattaches.count)")
        XCTAssertEqual(tab.remote?.preparationFailures, remote.reattaches.count)
        XCTAssertEqual(tab.remote?.phase, .waiting(reason: "Didn't answer"))
    }

    /// The schedule is spent by checks, not by failed attaches: a run that
    /// answers "can't tell" a few times, then "present" to an attach that
    /// fails again, goes on with what is left of the schedule, never
    /// starts it over (sol, final review).
    func testAFailedAttachAfterRechecksContinuesTheScheduleNotRestartsIt() async throws {
        model.remoteTabs.recheckDelays = [0.03, 0.03, 0.03, 0.03]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        let checksBefore = remote.exitChecks
        remote.clientExitStatus = 255
        remote.reattachPreparationError = "Didn't answer"
        // The exit's verdict, then three rechecks: two can't tell, one present.
        remote.livenessAnswers = [.present, .unknown(reason: "no answer"), .unknown(reason: "no answer"), .present]
        remote.liveness = .unknown(reason: "no answer")
        factory.created.last?.simulateExit(status: 0)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(remote.reattaches.count, 2, "the exit's reattach and the recheck's")
        XCTAssertEqual(remote.exitChecks - checksBefore, 1 + 4, "the exit's check, then the schedule once: \(remote.exitChecks - checksBefore)")
        guard case .unknown? = tab.remote?.phase else { return XCTFail("still Unknown with Reconnect") }
    }

    /// An ordinary open (a restored tab, the sidebar) that finds the run
    /// live and fails attaching keeps the tab bound to that run.
    func testAnOrdinaryOpenThatFailsAttachingToALiveRunKeepsIt() async throws {
        model.remoteTabs.recheckDelays = [0.05]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        // As a relaunch leaves it: a tab with no remote state.
        tab.remote = nil
        tab.dropSurface()
        remote.openAttachPreparationError = "Didn't answer"
        model.ensureSurface(for: tab)
        await settle({ if case .waiting? = tab.remote?.phase { return true }; return false }(), "can't tell, bound to the run")
        XCTAssertEqual(tab.remote?.handle, "h1")
        XCTAssertEqual(tab.remote?.attachment, remote.runs[0].attachment)
        XCTAssertNil(tab.launchPreparationError)
        remote.openAttachPreparationError = nil
        await settle(tab.hasLiveProcess, "the recheck reattached")
        XCTAssertEqual(remote.runs.count, 1, "never a second run")
    }

    /// An attach whose local terminal fails to start leaves the run alone:
    /// Disconnected, with Reconnect, never "failed to start".
    func testAnAttachWhoseTerminalFailsToStartShowsReconnect() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        factory.configure = { $0.startError = NSError(domain: "pty", code: 1) }
        model.remoteTabs.reconnect(tab)
        await settle(self.remote.reattaches.count == 1 && tab.remote?.phase == .disconnected && !tab.hasLiveProcess)
        XCTAssertFalse(remote.runs[0].ended)
        factory.configure = { _ in }
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess, "Reconnect works")
    }

    /// The same failure on a person's Reconnect leaves Reconnect working:
    /// pressed again once the host answers, it attaches.
    func testAPersonsReconnectThatFailsCanBePressedAgain() async throws {
        model.remoteTabs.recheckDelays = []
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)   // a clean detach: Disconnected
        await settle(tab.remote?.phase == .disconnected, "disconnected")
        remote.openError = NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "Connection reset"])
        model.remoteTabs.reconnect(tab)
        await settle({ if case .waiting? = tab.remote?.phase { return true }; return false }(), "can't tell, with Reconnect")
        remote.openError = nil
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess, "the second Reconnect attaches")
        XCTAssertEqual(remote.reattaches, ["h1", "h1"])
        XCTAssertEqual(remote.opens.count, 1)
    }

    /// 125 is Temple's staged launch that never arrived (it travels over
    /// the connection): with the run still there, a reattach on its own,
    /// as for ssh's 255.
    func testAStagedLaunchThatNeverArrivedReattachesLikeAConnectionFailure() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 125
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "reattached")
        XCTAssertEqual(remote.reattaches, ["h1"])
        XCTAssertEqual(remote.opens.count, 1)
    }

    /// Another client attached to the run while this tab's check was out:
    /// the check's verdict is stale and not applied, but the tab must not
    /// stay Checking (no band, no way out): it shows Disconnected, whose
    /// Reconnect works.
    func testAStaleVerdictLeavesTheTabWithReconnectNotStuckChecking() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.runs[0].attachment += 1   // another Temple attached to this run
        remote.clientExitStatus = 255
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks == 1 && tab.remote?.phase != .checking, "left Checking")
        XCTAssertEqual(tab.remote?.phase, .disconnected)
        XCTAssertEqual(model.remoteTabs.gate.suppressed[.exitVerdict], 1, "the stale verdict itself is still refused")
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess, "Reconnect attaches")
        XCTAssertEqual(remote.opens.count, 1)
    }

    /// A clean end of the client (a detach from the host's side) is not a
    /// connection failure: the tab stays Disconnected with Reconnect, and
    /// a wake asks nothing for it.
    func testACleanDetachIsNotReattached() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        model.remoteTabs.recheckTriggerDelay = 0.01
        model.remoteTabs.connectivityMayHaveChanged()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(remote.exitChecks, 1)
        XCTAssertFalse(tab.hasLiveProcess)
    }

    /// A reattach of Temple's own that finds the session gone is the end
    /// (the tab closes, as a finished agent's does), never a resume.
    func testAReattachThatFindsNothingNeverResumes() async throws {
        var touches = 0
        model.touchHandler = { _, _ in touches += 1 }
        var gone: [String] = []
        model.remoteTabs.sessionGoneHandler = { _, id in gone.append(id) }
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 1)
        await settle(!self.model.tabs.contains { $0 === tab })
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.created.count, 2, "no resume")
        XCTAssertEqual(remote.opens.count, 1)
        XCTAssertEqual(touches, 1, "the person's open touched the row; Temple's own reattach and its end did not")
        XCTAssertEqual(gone, ["s1"], "said once, by session: no longer running there")
    }

    /// Temple's own attach ending before any sign of life is the last one
    /// on its own: the band's Reconnect is the way, and clears it.
    func testAReattachThatEndsBeforeAnySignOfLifeStopsTrying() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(factory.created.count, 2, "not tried again on its own")
        XCTAssertEqual(tab.remote?.automaticAttachFailed, true)
        model.remoteTabs.connectivityMayHaveChanged()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.created.count, 2)
        // A person's Reconnect clears it: the next failure reattaches again.
        model.remoteTabs.reconnect(tab)
        await settle(self.factory.created.count == 3 && tab.hasLiveProcess)
        XCTAssertEqual(tab.remote?.automatic, false)
        XCTAssertEqual(tab.remote?.automaticAttachFailed, false)
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 4 && tab.hasLiveProcess, "reattached again")
    }

    /// While the host cannot tell, it is asked again on the schedule; once
    /// it says the session is there, the tab is back in it.
    func testWhileTheHostCannotTellItIsAskedAgainUntilItCan() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "ssh: connect to host box port 22: Network is unreachable")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 3)
        XCTAssertEqual(tab.remote?.phase, .waiting(reason: "ssh: connect to host box port 22: Network is unreachable"))
        remote.liveness = .present
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "reattached once the host answered")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
    }

    // MARK: A session that is running there already (ADR-069)

    /// A row opened where the host won't start it.
    private func askedRow() -> SessionTab {
        let row = Fixture.row("s1", project: "/home/u/project", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        return model.activeTab!
    }

    func testASessionRunningThereAlreadyIsAskedAboutNotOpened() async throws {
        remote.runningCheck = .running(.temple)
        let tab = askedRow()
        await settle(tab.alreadyRunning != nil)
        XCTAssertEqual(tab.alreadyRunning?.check, .running(.temple))
        XCTAssertNil(tab.remote)
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertTrue(remote.runs.isEmpty)
        // Opening the tab again looks again, and still starts nothing.
        model.activate(tabID: tab.id)
        await settle(self.remote.opens.count == 2 && tab.alreadyRunning != nil)
        XCTAssertTrue(remote.runs.isEmpty)
        model.openEvenIfRunning(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(remote.evenIfRunningOpens, [false, false, true])
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
    }

    func testOnceTheOtherCopyIsGoneCheckAgainOpensTheSession() async throws {
        remote.runningCheck = .unknown(reason: "this host has neither /proc nor lsof")
        let tab = askedRow()
        await settle(tab.alreadyRunning != nil)
        remote.runningCheck = .notSeen
        model.checkRunningAgain(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(remote.evenIfRunningOpens, [false, false])
    }

    func testClosingTheAskingTabAsksTheHostNothing() async throws {
        remote.runningCheck = .running(.app("Ghostty"))
        let tab = askedRow()
        await settle(tab.alreadyRunning != nil)
        model.requestClose(tabID: tab.id)
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertNil(model.pendingRemoteCloseTabID)
        XCTAssertTrue(remote.stops.isEmpty)
    }

    /// "Open anyway" after "Try to resume" carries that answer: it does not
    /// ask about the transcript again.
    func testOpenAnywayKeepsWhatTheOpenWasFor() async throws {
        remote.decision = true; remote.decisionChecked = false
        remote.runningCheck = .running(.tmux)
        let tab = askedRow()
        await settle(tab.remote?.phase == .needsDecision(checked: false))
        model.remoteTabs.resumeUnconfirmed(tab)
        await settle(tab.alreadyRunning != nil)
        model.openEvenIfRunning(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.last?.resumeUnconfirmed, true)
    }

    // MARK: Waiting for a host that isn't answering (ADR-068)

    /// A tab whose host stopped answering, with its schedule spent.
    private func waitingTab(_ delays: [TimeInterval] = [0.02], interval: TimeInterval = 0.05) async throws -> SessionTab {
        model.remoteTabs.recheckDelays = delays
        model.remoteTabs.waitingInterval = interval
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "Operation timed out")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .waiting(reason: "Operation timed out"))
        return tab
    }

    /// No answer proves nothing, so it never ends: the host is asked past
    /// the schedule, and the tab is back in its session once it answers.
    func testAHostThatIsNotAnsweringIsAskedUntilItAnswers() async throws {
        let tab = try await waitingTab()
        await settle(self.remote.exitChecks >= 6, "asked on after the schedule's one turn")
        XCTAssertEqual(tab.remote?.phase, .waiting(reason: "Operation timed out"))
        XCTAssertEqual(tab.remote?.mayBeRunning, true, "a close still tries to stop it")
        XCTAssertEqual(tab.remote?.recheckSpent, 1, "only the schedule's own turns count")
        XCTAssertEqual(RemoteCopy.waiting("box"), "Reconnecting to box\u{2026}")
        XCTAssertFalse(RemoteCopy.waitingReasonShown("Operation timed out"), "the band's own sentence says it")
        XCTAssertFalse(RemoteCopy.waitingReasonShown("Didn't answer within 5 seconds."))
        XCTAssertTrue(RemoteCopy.waitingReasonShown("Permission denied (publickey)."), "waiting won't mend it")
        XCTAssertTrue(RemoteCopy.waitingReasonShown("Host key verification failed."))
        remote.liveness = .present
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "h1"])
        XCTAssertEqual(remote.opens.count, 1)
        XCTAssertEqual(remote.runs.count, 1)
    }

    /// Nothing starts a second agent from there, not even a sheet that was
    /// already up when the host stopped answering.
    func testAWaitingTabCannotBeResumedAnyway() async throws {
        let tab = try await waitingTab(interval: 10)
        model.remoteTabs.resumeAnyway(tab)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(remote.opens.count, 1)
        XCTAssertEqual(remote.runs.count, 1)
        // Reconnect Now attaches to the same run.
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.reattaches, ["h1"])
        XCTAssertEqual(remote.opens.count, 1)
    }

    /// The host answers, but nothing settles it: now Temple can't tell,
    /// and says that instead, asked no more.
    func testAWaitingTabWhoseHostAnswersWithoutTellingBecomesUnknown() async throws {
        let tab = try await waitingTab()
        remote.liveness = .unknown(reason: "no server running on /tmp/tmux-1000/temple")
        await settle(tab.remote?.phase == .unknown(reason: "no server running on /tmp/tmux-1000/temple"))
        try await Task.sleep(for: .milliseconds(100))
        let checks = remote.exitChecks
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(remote.exitChecks, checks, "a host that answered is not asked forever")
    }

    /// A waiting tab on screen is asked about sooner than one that isn't.
    func testAWaitingTabOnScreenIsAskedAtTheShownInterval() async throws {
        model.remoteTabs.shownWaitingInterval = 0.05
        let tab = try await waitingTab([0.02], interval: 10)
        await settle(self.remote.exitChecks >= 5, "asked at the shown interval, not the 10 s one")
        XCTAssertEqual(tab.remote?.phase, .waiting(reason: "Operation timed out"))
    }

    /// Whatever ended the client: the band promises to reconnect.
    func testATabWaitsHoweverItsClientEnded() async throws {
        model.remoteTabs.recheckDelays = [0.02]
        model.remoteTabs.waitingInterval = 0.05
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "Operation timed out")
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .waiting(reason: "Operation timed out") && self.remote.exitChecks >= 3)
        remote.liveness = .present
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.reattaches, ["h1"])
    }

    /// A wake or a network change asks at once, and the host's removal
    /// ends the waiting.
    func testAWakeAsksAWaitingHostAndItsRemovalEndsTheWaiting() async throws {
        model.remoteTabs.recheckTriggerDelay = 0.01
        model.remoteTabs.recheckTriggerMinimumInterval = 0
        let tab = try await waitingTab([10], interval: 0.05)
        XCTAssertEqual(remote.exitChecks, 1)
        model.remoteTabs.connectivityMayHaveChanged()
        await settle(self.remote.exitChecks == 2)
        model.remoteTabs.recheckDelays = []
        model.remoteTabs.connectivityMayHaveChanged()
        await settle(self.remote.exitChecks >= 5)
        model.remoteTabs.retireHost(hostID)
        let checks = remote.exitChecks
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertLessThanOrEqual(remote.exitChecks, checks + 1, "one may have been out")
        XCTAssertEqual(tab.remote?.phase, .disconnected, "it no longer says it will reconnect")
    }

    /// A connection that kept dropping, on a host now not answering, is
    /// asked at the steady interval only.
    func testAFlappingConnectionIsAskedOnlyAtTheSteadyInterval() async throws {
        model.remoteTabs.recheckDelays = [0.01, 0.01, 0.01]
        model.remoteTabs.waitingInterval = 0.3
        model.remoteTabs.shortLivedAttachBudget = 1
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        remote.liveness = .unreachable(reason: "Operation timed out")
        remote.clientExitStatus = 255
        let before = remote.exitChecks
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .waiting(reason: "Operation timed out"))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(remote.exitChecks - before, 1, "not on the schedule")
        await settle(self.remote.exitChecks - before >= 2, "but not given up")
    }

    /// The schedule is bounded: with the host still unable to tell at its
    /// end, the tab stays Unknown with its answers, asked no more; a wake
    /// or a network change asks again, at once.
    func testTheQuestionEndsWithTheScheduleAndAWakeAsksAgain() async throws {
        model.remoteTabs.recheckDelays = [0.05, 0.05]
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "no server running on /tmp/tmux-1000/temple")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks == 3)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(remote.exitChecks, 3, "the exit's check and the schedule's two")
        XCTAssertEqual(tab.remote?.phase, .unknown(reason: "no server running on /tmp/tmux-1000/temple"))
        XCTAssertNil(tab.remote?.recheckOperation)
        model.remoteTabs.recheckTriggerDelay = 0.01
        remote.liveness = .present
        model.remoteTabs.connectivityMayHaveChanged()
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
    }

    /// A later check that finds the session gone is the end: the tab
    /// closes, as a finished agent's does.
    func testALaterCheckThatFindsTheSessionGoneClosesTheTab() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        remote.liveness = .absent
        await settle(!self.model.tabs.contains { $0 === tab })
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertTrue(remote.runs[0].ended)
    }

    /// A person's open ends the schedule: nothing of it reaches the tab.
    func testAPersonsOpenEndsTheSchedule() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 40)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        model.remoteTabs.reconnect(tab)
        await settle(tab.hasLiveProcess)
        let checks = remote.exitChecks
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(remote.exitChecks, checks, "asked no more")
    }

    /// The quit ends it too: nothing is asked or attached from then on.
    func testTheQuitEndsTheSchedule() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 40)
        _ = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        model.prepareForQuit()
        let checks = remote.exitChecks
        remote.liveness = .present
        _ = await drain()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(remote.exitChecks, checks)
        XCTAssertEqual(factory.created.count, 1)
    }

    /// A Stop from Running sessions on a tab whose state the host could not
    /// give ends the question: nothing reattaches while the stop is out,
    /// and a confirmed stop closes the tab.
    func testAStopOnAnUnknownTabRevokesTheReattach() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 100)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        let hold = Gate()
        remote.stopGate = { _ in await hold.wait() }
        var outcome: RemoteStopResult?
        model.remoteTabs.stopTracked(handle: "h1", host: hostID, agent: .claude) { outcome = $0 }
        XCTAssertEqual(tab.remote?.phase, .stopping)
        remote.liveness = .present
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(factory.created.count, 1, "nothing reattaches while the stop is out")
        await hold.open()
        await settle(outcome == .stopped)
        await settle(!self.model.tabs.contains { $0 === tab })
    }

    /// A Stop chosen while the exit check is still out owns the tab: a late
    /// "present" neither takes its band nor reattaches it.
    func testALateVerdictDoesNotReattachATabBeingStopped() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        let check = Gate(), stop = Gate()
        remote.exitGate = { await check.wait() }
        remote.stopGate = { _ in await stop.wait() }
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .checking)
        model.remoteTabs.close(tab, .stop)
        XCTAssertEqual(tab.remote?.phase, .stopping)
        await check.open()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(tab.remote?.phase, .stopping)
        await stop.open()
        await settle(!self.model.tabs.contains { $0 === tab })
    }

    /// Retiring the host (removed or edited) ends the question for good: a
    /// wake after it asks nothing of the host that replaced it.
    func testRetiringTheHostClearsTheReattach() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 100)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        model.remoteTabs.retireHost(hostID)
        let checks = remote.exitChecks
        model.remoteTabs.recheckTriggerDelay = 0.01
        remote.liveness = .present
        model.remoteTabs.connectivityMayHaveChanged()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(remote.exitChecks, checks)
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(tab.remote?.connectionFailed, false)
    }

    /// A connection that keeps dropping: Temple's own reattach stops after
    /// a few clients that each lived under a minute, title or not.
    func testAFlappingConnectionExhaustsTheReattach() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        for round in 1...3 {
            remote.clientExitStatus = 255
            factory.created.last?.simulateExit(status: 0)
            await settle(self.factory.created.count == round + 1 && tab.hasLiveProcess, "reattach \(round)")
            factory.created.last?.simulateTitle("tmux")
            await settle(tab.remote?.evidenceSeen == true)
        }
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(factory.created.count, 4, "three short-lived clients, then no more on its own")
        XCTAssertEqual(tab.remote?.automaticAttachFailed, true)
    }

    /// Wakes and path updates come in bursts: one restart of the schedule
    /// per interval, the rest dropped.
    func testTriggersInABurstAskOnce() async throws {
        model.remoteTabs.recheckDelays = [10]
        model.remoteTabs.recheckTriggerDelay = 0.01
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .unknown(reason: "deadline"))
        for _ in 1...5 { model.remoteTabs.connectivityMayHaveChanged() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(remote.exitChecks, 2, "the exit's check and one for the burst")
    }

    /// A Stop chosen while Temple's own reattach is out owns the tab: the
    /// open's answer spawns nothing, and the stop decides the tab.
    func testAStopDuringAReattachOwnsTheTab() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        let hold = Gate()
        remote.reattachGate = { await hold.wait() }
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.reattaches == ["h1"], "the reattach is out")
        XCTAssertEqual(tab.remote?.phase, .opening)
        XCTAssertEqual(tab.remote?.handle, "h1", "the run is the tab's from the start")
        let stop = Gate()
        remote.stopGate = { _ in await stop.wait() }
        var outcome: RemoteStopResult?
        model.remoteTabs.stopTracked(handle: "h1", host: hostID, agent: .claude) { outcome = $0 }
        XCTAssertEqual(tab.remote?.phase, .stopping)
        // The open answers while the stop is still out: nothing spawns,
        // and the tab is still the stop's.
        await hold.open()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(factory.created.count, 1, "the open's answer spawned nothing")
        XCTAssertEqual(tab.remote?.phase, .stopping)
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        await stop.open()
        await settle(outcome == .stopped)
        await settle(!self.model.tabs.contains { $0 === tab })
    }

    /// A late "absent" for a tab whose Stop was chosen meanwhile never
    /// resumes it (as a person's early attach that found nothing would).
    func testALateAbsentDoesNotResumeATabBeingStopped() async throws {
        remote.runs = [.init(handle: "old", sessionID: "s1", resume: false)]
        let tab = await openRow()
        let check = Gate(), stop = Gate()
        remote.exitGate = { await check.wait() }
        remote.stopGate = { _ in await stop.wait() }
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 1)
        await settle(tab.remote?.phase == .checking)
        model.remoteTabs.close(tab, .stop)
        XCTAssertEqual(tab.remote?.phase, .stopping)
        await check.open()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(factory.created.count, 1, "no resume")
        await stop.open()
        await settle(!self.model.tabs.contains { $0 === tab })
    }

    /// A Stop that failed before the late verdict arrives still owns the
    /// tab: the verdict does not start a reattach over its outcome.
    func testALateVerdictAfterAFailedStopReattachesNothing() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        let check = Gate()
        remote.exitGate = { await check.wait() }
        remote.liveness = .present
        remote.clientExitStatus = 255
        remote.stopResult = .leftRunning(.hostDidNotAnswer, detail: "ssh: timed out")
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .checking)
        model.remoteTabs.close(tab, .stop)
        await settle({ if case .stopFailed? = tab.remote?.phase { return true }; return false }())
        await check.open()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(factory.created.count, 1)
        if case .stopFailed? = tab.remote?.phase {} else { XCTFail("the stop's outcome stays: \(String(describing: tab.remote?.phase))") }
    }

    /// A run the reattach cannot have (dismissed meanwhile) says nothing
    /// about the agent: the tab waits for a person, and no line claims
    /// the session is gone.
    func testAReattachRefusedForAnUntrackedRunLeavesTheTabDisconnected() async throws {
        var gone: [String] = []
        model.remoteTabs.sessionGoneHandler = { _, id in gone.append(id) }
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        let hold = Gate()
        remote.reattachGate = { await hold.wait() }
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.reattaches == ["h1"])
        remote.runs[0].dismissed = true
        await hold.open()
        await settle(tab.remote?.phase == .unknown(reason: RemoteCopy.runNoLongerTracked), "neither running nor gone is claimed")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        XCTAssertTrue(gone.isEmpty)
        XCTAssertTrue(notices.isEmpty)
    }

    /// A person's Reconnect is bound to the run the tab was in: from
    /// Unknown (here, a run Temple no longer tracks) it attaches or does
    /// nothing, counting as their open; Resume anyway is the way out.
    func testAPersonsReconnectFromUnknownNeverCreates() async throws {
        var opened = 0
        model.openedHandler = { _ in opened += 1; return .joined }
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unknown(reason: "deadline")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .unknown(reason: "deadline"))
        remote.runs[0].dismissed = true
        model.remoteTabs.reconnect(tab)
        await settle(tab.remote?.phase == .unknown(reason: RemoteCopy.runNoLongerTracked))
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(remote.reattaches, ["h1"], "bound to the run")
        XCTAssertEqual(remote.opens.count, 1, "no open that could create")
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(opened, 2, "the person's Reconnect is their open")
        // The sidebar's click and the command line's open are the same
        // open, by the tab's state, not by the button.
        model.openSession(rows[SessionKey(id: "s1", host: hostID)]!)
        await settle(self.remote.reattaches.count == 2)
        model.focusOrReconnect(tab)
        await settle(self.remote.reattaches.count == 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(remote.opens.count, 1)
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(tab.remote?.phase, .unknown(reason: RemoteCopy.runNoLongerTracked))
        // Resume anyway: the deliberate creation.
        model.remoteTabs.resumeAnyway(tab)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.last?.resumeAnyway, true)
    }

    /// A person's Reconnect of a Disconnected tab whose run has ended since
    /// is their open of the session, as any: it resumes.
    func testAPersonsReconnectOfAnEndedRunResumesAsAnOpenDoes() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        remote.runs[0].ended = true
        model.remoteTabs.reconnect(tab)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        XCTAssertEqual(remote.reattaches, ["h1"], "asked for the run first")
        XCTAssertEqual(remote.opens.count, 2, "then the ordinary open")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h2"])
    }

    func testAnAgentThatFinishedClosesItsTab() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 0)
        await settle(!self.model.tabs.contains { $0 === tab })
    }

    func testAnAttachThatFindsNothingResumesOnce() async throws {
        remote.runs = [.init(handle: "old", sessionID: "s1", resume: false)]
        let tab = await openRow()
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 1)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "a new run, resumed")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
        XCTAssertEqual(remote.opens.last?.resume, true)
        // The new run's own early end does not resume again.
        factory.created.last?.simulateExit(status: 1)
        await settle(tab.remote?.phase == .exitedEarly)
        XCTAssertEqual(factory.created.count, 2)
    }

    // MARK: A host that restarted (ADR-068)

    /// The connection drops as the host goes down; once it is back, its
    /// boot proves the session ended. A tab that isn't on screen stays,
    /// resumes nothing, and resumes the session once shown (ADR-075).
    func testAHostThatRestartedKeepsTheTabWhichResumesWhenShown() async throws {
        var gone = 0
        model.remoteTabs.sessionGoneHandler = { _, _ in gone += 1 }
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "Operation timed out")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        model.showHome()
        remote.liveness = .hostRestarted
        await settle(tab.remote?.phase == .hostRestarted)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        XCTAssertEqual(factory.created.count, 1, "nothing resumed while it isn't shown")
        XCTAssertEqual(gone, 0)
        XCTAssertEqual(tab.remote?.mayBeRunning, false)
        XCTAssertEqual(RemoteCopy.hostRestarted("box", agent: .claude), "box restarted, so Claude Code stopped. Your conversation is saved.")
        model.activate(tabID: tab.id)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h2"])
        XCTAssertEqual(remote.opens.last?.resume, true)
        XCTAssertEqual(remote.opens.last?.resumeAnyway, false, "an ordinary open: the run is Ended")
    }

    /// The tab on screen when the restart is found resumes at once.
    func testAHostThatRestartedResumesTheTabOnScreenAtOnce() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "Operation timed out")
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        remote.liveness = .hostRestarted
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "resumed with no click")
        XCTAssertEqual(remote.opens.last?.resume, true)
        XCTAssertEqual(remote.opens.last?.resumeAnyway, false)
    }

    /// A server gone while the connection was down, with nothing running
    /// the session: as a restart, the tab stays and resumes when shown.
    func testAServerGoneWhileDisconnectedResumesTheTabOnScreen() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .serverGone
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "resumed with no click")
        XCTAssertEqual(remote.opens.last?.resume, true)
        XCTAssertEqual(RemoteCopy.serverGone("box", agent: .claude),
                       "Claude Code stopped while Temple couldn't reach box. Your conversation is saved.")
    }

    /// One the person saw end (the client exited cleanly, as after /exit)
    /// closes as any finished agent's tab does, server or no server.
    func testAServerGoneUnderThePersonsEyesClosesTheTab() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .serverGone
        factory.created.last?.simulateExit(status: 0)
        await settle(!self.model.tabs.contains { $0 === tab })
        XCTAssertEqual(factory.created.count, 1, "nothing resumed")
    }

    /// Temple's own reattach that the person then worked in: their /exit
    /// later, a clean end of the server's last session, is theirs, and the
    /// tab closes; nothing comes back (ADR-075).
    func testAnExitAfterTemplesOwnReattachIsThePersonsAndNothingComesBack() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.reattaches == ["h1"] && tab.hasLiveProcess, "reattached on its own")
        model.remoteTabs.titleArrived(tab)
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .serverGone
        remote.clientExitStatus = 0
        factory.created.last?.simulateExit(status: 0)
        await settle(!self.model.tabs.contains { $0 === tab })
        XCTAssertEqual(remote.opens.count, 1, "nothing resumed")
    }

    /// The person's /exit seconds after opening the tab, of the server's
    /// last session: the attach reached the session, so nothing resumes.
    func testAQuickExitOfThePersonsOwnOpenResumesNothing() async throws {
        let tab = await openRow()
        model.remoteTabs.titleArrived(tab)
        remote.liveness = .serverGone
        factory.created.last?.simulateExit(status: 0)
        await settle(!self.model.tabs.contains { $0 === tab } || tab.remote?.phase == .exitedEarly)
        XCTAssertEqual(factory.created.count, 1, "nothing resumed")
    }

    /// A clean end whose first check finds the host silent is still the
    /// person's when a later check finds the server gone.
    func testACleanEndThatWaitedIsStillThePersonsWhenTheServerIsFoundGone() async throws {
        model.remoteTabs.recheckDelays = Array(repeating: 0.05, count: 20)
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .unreachable(reason: "Operation timed out")
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.exitChecks >= 2)
        remote.liveness = .serverGone
        await settle(!self.model.tabs.contains { $0 === tab })
        XCTAssertEqual(factory.created.count, 1, "nothing resumed")
    }

    /// A selected tab in a window nobody can see (hidden, minimized) is not
    /// on screen: it resumes when the window comes back.
    func testNothingResumesInAWindowNobodyCanSee() async throws {
        var visible = false
        model.remoteTabs.windowOnScreen = { visible }
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .hostRestarted
        remote.clientExitStatus = 255
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .hostRestarted)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(factory.created.count, 1)
        visible = true
        model.remoteTabs.windowCameForward()
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "resumed once seen")
    }

    /// A restored tab opened after the restart: the attach finds no server,
    /// the boot proves the end, and the session resumes in place, once.
    func testAnAttachToARestartedHostResumesOnce() async throws {
        remote.runs = [.init(handle: "old", sessionID: "s1", resume: false)]
        let tab = await openRow()
        remote.liveness = .hostRestarted
        factory.created.last?.simulateExit(status: 1)
        await settle(self.factory.created.count == 2 && tab.hasLiveProcess, "resumed")
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
        XCTAssertEqual(remote.opens.last?.resume, true)
        factory.created.last?.simulateExit(status: 1)
        await settle(tab.remote?.phase == .hostRestarted, "never twice on its own")
        XCTAssertEqual(factory.created.count, 2)
    }

    /// Closing such a tab stops nothing: there is nothing to stop.
    func testClosingATabOfARestartedHostAsksTheHostNothing() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        model.showHome()
        remote.liveness = .hostRestarted
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .hostRestarted)
        model.closeTab(tab.id)
        await settle(!self.model.tabs.contains { $0 === tab })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty)
    }

    func testAPaneThatCouldNotEnterItsFolderShowsTheFailure() async throws {
        remote.collectResult = .failedCD(directory: "/gone")
        let tab = await openRow(directory: "/gone")
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .failedToStart(directory: "/gone"))
        XCTAssertEqual(tab.launchFailure?.message, "Temple couldn't enter the folder /gone on box.")
        XCTAssertTrue(recordedDirectories.isEmpty)
    }

    func testANothingCollectedCreationIsUnproven() async throws {
        remote.collectResult = .nothing
        let tab = await openRow()
        factory.created.last?.simulateExit(status: 1)
        await settle(tab.remote?.phase != .checking)
        XCTAssertEqual(remote.unproven, ["h1"])
    }

    func testAnExitCheckForAnOlderAttachmentIsDropped() async throws {
        let gate = Gate()
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        remote.exitGate = { await gate.wait() }
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .checking)
        // The user reopens meanwhile: the run gets a newer attachment.
        remote.runs[0].attachment += 1
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.tabs.contains { $0 === tab }, "a late absence for an older attachment closes nothing")
    }

    // MARK: Close

    func testClosingAnIdleTabStopsItNowFromTheTabAndTheTabGoes() async throws {
        let tab = await openRow()
        tab.activity = .idle
        let surface = try XCTUnwrap(factory.created.last)
        model.requestClose(tabID: tab.id)
        XCTAssertNil(model.pendingRemoteCloseTabID, "no prompt for an idle agent")
        XCTAssertTrue(surface.didTerminate, "Temple's own client goes first")
        XCTAssertFalse(model.tabs.contains { $0 === tab })
        await settle(self.remote.stops.count == 1)
        XCTAssertEqual(remote.stops.first?.fromAttachedTab, true)
        XCTAssertTrue(remote.runs[0].ended)
        XCTAssertTrue(notices.isEmpty)
    }

    func testAStopNotConfirmedLeavesItRunningWithOneNotice() async throws {
        remote.stopResult = .leftRunning(.hostDidNotAnswer, detail: "ssh: connect to host box: Operation timed out")
        let tab = await openRow()
        tab.activity = .idle
        model.closeTab(tab.id)
        await settle(!self.notices.isEmpty)
        // The notice names the session (its tab is gone).
        XCTAssertEqual(notices, ["\u{201C}Title\u{201D} wasn't stopped: box didn't answer when you closed its tab. It may still be running."])
        remote.stopResult = .leftRunning(.anotherClientAttached, detail: nil)
        let other = await openRow("s2")
        other.activity = .idle
        model.closeTab(other.id)
        await settle(self.notices.count == 2)
        XCTAssertEqual(notices.last, "\u{201C}Title\u{201D} wasn't stopped: another terminal is attached to it. It may still be running.")
    }

    /// B2: ⌘W closes a running tab as at rest early only on positive
    /// evidence that its agent has done nothing this spawn: a spawn that
    /// started it (a launch or a resume, never a reattach), nothing typed
    /// since, no title bringing it back from rest, and its title quiet (a
    /// reopen whose resume went quiet, a trust screen). Anything
    /// after a Return waits for the settle timer, then asks: an answered
    /// prompt, a long tool call with an unrelated retitle, an agent that
    /// never retitles; so does a title still moving. Quit is unchanged: a
    /// running tab is detached there, never stopped.
    func testCloseIsAtRestEarlyOnlyWhenNothingWasDoneSinceTheSpawn() async throws {
        model.titleQuietWindow = 0.15
        func quiet() async throws { try await Task.sleep(for: .milliseconds(250)) }
        func asks(_ tab: SessionTab, _ message: String, line: UInt = #line) {
            model.requestClose(tabID: tab.id)
            XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id, message, line: line)
            model.remoteTabs.cancelClose()
            XCTAssertTrue(model.tabs.contains { $0 === tab }, line: line)
        }
        // Reopened, its resume booting, then quiet: at rest, stopped.
        let resumed = await openRow("s1")
        XCTAssertEqual(resumed.activity, .running, "a spawn boots into running")
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateTitle("⠙ project")
        surface.simulateTitle("project")
        try await quiet()
        model.requestClose(tabID: resumed.id)
        XCTAssertNil(model.pendingRemoteCloseTabID, "a resumed agent that did nothing is at rest")
        XCTAssertFalse(model.tabs.contains { $0 === resumed })
        await settle(self.remote.stops.count == 1)

        // A trust screen: no title, nothing typed, quiet.
        let trust = await openRow("s2")
        try await quiet()
        model.requestClose(tabID: trust.id)
        XCTAssertNil(model.pendingRemoteCloseTabID)

        // An answered prompt: asks until the timer has settled it.
        let answered = await openRow("s3")
        let answeredSurface = try XCTUnwrap(factory.created.last)
        answeredSurface.simulateSubmitInput()
        answeredSurface.simulateTitle("⠋ project")
        answeredSurface.simulateTitle("Reply ok | project")
        try await quiet()
        asks(answered, "after a Return, a quiet title is no evidence")

        // A long tool call: an unrelated retitle, then a held title.
        let tool = await openRow("s4")
        let toolSurface = try XCTUnwrap(factory.created.last)
        toolSurface.simulateSubmitInput()
        toolSurface.simulateTitle("running cargo test")
        try await quiet()
        asks(tool, "a long tool call is working")

        // An agent that never retitles.
        let silent = await openRow("s5")
        try XCTUnwrap(factory.created.last).simulateSubmitInput()
        try await quiet()
        asks(silent, "a Return with no title since is working")

        // Woke itself from rest (a title after a bell), then held its title.
        model.ringGraceSeconds = -1
        let woke = await openRow("s6")
        let wokeSurface = try XCTUnwrap(factory.created.last)
        wokeSurface.simulateBell()
        XCTAssertEqual(woke.activity, .idle)
        wokeSurface.simulateTitle("✳ Working")
        XCTAssertEqual(woke.activity, .running)
        try await quiet()
        asks(woke, "work it took up on its own is work")

        // A title still moving, nothing typed: working.
        let busy = await openRow("s7")
        try XCTUnwrap(factory.created.last).simulateTitle("⠋ project")
        asks(busy, "a moving title is working")

        // Quit keeps the timer's reading: the answered, quiet tab is
        // detached (its surface returned), not stopped.
        let stopsBefore = remote.stops.count
        XCTAssertNotNil(model.remoteTabs.quitPlan(for: answered))
        XCTAssertNotNil(model.remoteTabs.quitPlan(for: tool))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(remote.stops.count, stopsBefore, "quit stops nothing that ran this spawn")
    }

    /// Input other than a plain Return (keypad Enter, a single key, a
    /// paste, IME or dropped text) bars an early rest on a host too: the
    /// first prompt may have gone that way.
    func testAnyInputSinceTheSpawnBarsAnEarlyRest() async throws {
        model.titleQuietWindow = 0.15
        let tab = await openRow("s1")
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateInput()
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(tab.activity, .running, "input changes no activity")
        XCTAssertFalse(model.isAtRestNow(tab))
        model.requestClose(tabID: tab.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id)
        model.remoteTabs.cancelClose()
        // A spawn that starts the agent again (a resume) starts afresh.
        model.markSpawned(tab)
        XCTAssertTrue(model.isAtRestNow(tab))
    }

    /// On a host, a mouse-only answer (a click tmux passes on, as it does
    /// with `mouse on`) bars an early rest; an uncaptured click does not.
    func testAMouseOnlyAnswerBarsAnEarlyRestOnAHost() async throws {
        model.titleQuietWindow = 0.15
        let answered = await openRow("s1")
        try XCTUnwrap(factory.created.last).simulateClick(captured: true)
        let focused = await openRow("s2")
        try XCTUnwrap(factory.created.last).simulateClick(captured: false)
        try await Task.sleep(for: .milliseconds(250))
        model.requestClose(tabID: answered.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, answered.id)
        model.remoteTabs.cancelClose()
        model.requestClose(tabID: focused.id)
        XCTAssertNil(model.pendingRemoteCloseTabID)
    }

    /// On a host: a wake with a stand-in title (this Mac's home, from
    /// tmux's empty title) runs the tab again, a close asks, and quit
    /// detaches it rather than stopping it; the tab's title is untouched.
    func testAStandInTitleWakeOnAHostIsWork() async throws {
        model.titleQuietWindow = 0.15
        model.ringGraceSeconds = -1
        let tab = await openRow("s1")
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateTitle("Agent title")
        surface.simulateBell()
        XCTAssertEqual(tab.activity, .idle)
        surface.simulateStandInTitle(NSHomeDirectory())
        XCTAssertEqual(tab.activity, .running)
        XCTAssertEqual(tab.title, "Agent title")
        try await Task.sleep(for: .milliseconds(250))
        model.requestClose(tabID: tab.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id)
        model.remoteTabs.cancelClose()
        XCTAssertNotNil(model.remoteTabs.quitPlan(for: tab), "quit detaches it")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty)
    }

    /// A reattach is no evidence of rest: detached while working, then
    /// reopened (an attach to the run, which still runs), a static title
    /// quiet past the window: ⌘W asks, as before the early rule.
    func testAReattachToAWorkingRunIsNeverAtRestEarly() async throws {
        model.titleQuietWindow = 0.15
        let tab = await openRow("s1")
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateSubmitInput()
        surface.simulateTitle("✳ Running the tests")
        model.requestClose(tabID: tab.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id)
        model.remoteTabs.confirmDetach()
        XCTAssertFalse(model.tabs.contains { $0 === tab })
        let again = await openRow("s1")
        XCTAssertEqual(again.remote?.creating, false, "an attach to the run still running")
        try XCTUnwrap(factory.created.last).simulateTitle("✳ Running the tests")
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(model.isAtRestNow(again))
        model.requestClose(tabID: again.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, again.id, "a reattach keeps the timer, then the prompt")
        model.remoteTabs.cancelClose()
        XCTAssertTrue(remote.stops.isEmpty)
    }

    /// A tab reattached a moment ago reads as running before anything has
    /// said whether its agent works: its close prompt says it "may still be
    /// working" (Temple can't tell yet), until input, a wake or the settle
    /// timer's reading. A tab whose spawn started the agent never does.
    func testAJustReattachedTabMayStillBeWorking() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: true)]
        let tab = await openRow()
        XCTAssertEqual(tab.remote?.handle, "kept", "attached to the running agent")
        XCTAssertEqual(tab.activity, .running)
        XCTAssertTrue(model.workingIsUncertain(tab))
        XCTAssertEqual(RemoteCopy.mayStillBeWorking("box", agent: .claude), "Claude Code may still be working on box.")
        XCTAssertEqual(RemoteCopy.mayStillBeWorking("box", agent: .codex), "Codex may still be working on box.")
        XCTAssertEqual(RemoteCopy.mayStillBeWorkingMessage("box"),
                       "Temple reattached to it a moment ago and can't tell yet. Detach leaves it running on box; Stop ends it.")
        // The Stop question says the same, by session and by run.
        let uncertain = model.remoteTabs.stopQuestion(host: hostID, agent: .claude, title: "Title", sessionID: "s1",
                                                      resumable: .kept)
        XCTAssertEqual(uncertain.title, "Stop \u{201C}Title\u{201D} on box?")
        XCTAssertEqual(uncertain.message, "Claude Code may still be working on it; Temple reconnected a moment ago and can't tell yet. "
                       + "Stopping ends it, interrupting anything it is doing, and closes its tab. Its conversation is kept: resume it later from its row in the sidebar.")
        XCTAssertEqual(model.remoteTabs.stopQuestion(host: hostID, agent: .claude, title: "Title", handle: "kept",
                                                     resumable: .unknown).message,
                       "Claude Code may still be working on it; Temple reconnected a moment ago and can't tell yet. "
                       + "Stopping ends it, interrupting anything it is doing, and closes its tab. Temple doesn't know whether it can be resumed afterwards.", "unknown: said so, not claimed either way")
        model.surfaceDidReceiveInput(try XCTUnwrap(tab.surface))
        XCTAssertFalse(model.workingIsUncertain(tab), "input since: the usual reading")
        XCTAssertEqual(model.remoteTabs.stopQuestion(host: hostID, agent: .claude, title: "Title", sessionID: "s1",
                                                     resumable: .kept).message,
                       "Claude Code is working on it. Stopping ends it, interrupting anything it is doing, and closes its tab. Its conversation is kept: resume it later from its row in the sidebar.")

        let created = await openRow("s2")
        XCTAssertEqual(remote.runs.last?.handle, created.remote?.handle)
        XCTAssertFalse(model.workingIsUncertain(created), "a spawn that started the agent is not a reattach")
    }

    /// Restart on a host (Mentes 339281ee): the run is stopped, then the
    /// session opens again in the same tab as a new run; commands the
    /// agent has running there ask first, and so does a host Temple
    /// couldn't ask.
    func testRestartStopsTheRunAndOpensTheSessionAgainInTheSameTab() async throws {
        let tab = await openRow()
        tab.activity = .idle
        let firstHandle = try XCTUnwrap(tab.remote?.handle)
        XCTAssertTrue(model.canRestart(tab))

        remote.commands = .found(["npm run dev"])
        model.requestRestart(tabID: tab.id)
        await settle(self.model.pendingRestart != nil)
        XCTAssertEqual(model.pendingRestart?.commands, .found(["npm run dev"]))
        XCTAssertEqual(remote.commandChecks, [firstHandle])
        model.cancelRestart()
        XCTAssertTrue(remote.stops.isEmpty)

        remote.commands = .found([])
        model.requestRestart(tabID: tab.id)
        await settle(tab.remote?.handle != nil && tab.remote?.handle != firstHandle && tab.hasLiveProcess,
                     "a new run in the same tab")
        XCTAssertEqual(remote.stops.map(\.handle), [firstHandle])
        XCTAssertEqual(remote.freshOpens.map(\.fresh), [false, true], "the restart's open reads the host's PATH again")
        XCTAssertEqual(tab.remote?.freshEnvironment, false, "spent by the creation it was made into")
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        XCTAssertEqual(model.tabs.filter { $0.kind == .session }.count, 1)

        remote.commands = .unknown(reason: "ssh: connect to host box port 22: Connection refused")
        model.requestRestart(tabID: tab.id)
        await settle(self.model.pendingRestart != nil)
        XCTAssertEqual(model.pendingRestart?.commands, .unknown(reason: "ssh: connect to host box port 22: Connection refused"))
    }

    /// Restart's fresh login environment belongs to its own tab's open
    /// (sol round 4): another tab whose run is created while the restart's
    /// open is out launches as usual.
    func testRestartsFreshEnvironmentIsNotSpentByAnotherTab() async throws {
        let tab = await openRow()
        tab.activity = .idle
        remote.commands = .found([])
        let restartGate = Gate()
        remote.openGateBySession["s1"] = { await restartGate.wait() }
        model.requestRestart(tabID: tab.id)
        await settle(self.remote.freshOpens.count == 2, "the restart's open is out")
        let other = Fixture.row("s2", project: "/home/u/other", host: hostID)
        rows[other.id] = other
        model.openSession(other)
        let otherTab = try XCTUnwrap(model.activeTab)
        await settle(otherTab.hasLiveProcess, "the other tab's run is created first")
        await restartGate.open()
        await settle(tab.hasLiveProcess, "then the restart's")
        XCTAssertEqual(remote.freshOpens.filter { $0.sessionID == "s2" }.map(\.fresh), [false])
        XCTAssertEqual(remote.freshOpens.filter { $0.sessionID == "s1" }.map(\.fresh), [false, true])
        XCTAssertNotEqual(otherTab.remote?.freshEnvironment, true)
    }

    /// A decision the restart's open asks for keeps the request for the
    /// open its answer makes, and the request lasts until the run answers.
    func testRestartsFreshEnvironmentCarriesThroughADecision() async throws {
        let tab = await openRow()
        tab.activity = .idle
        tab.inputSubmitted = true
        remote.commands = .found([])
        remote.decision = true
        model.requestRestart(tabID: tab.id)
        await settle(tab.remote?.phase == .needsDecision(checked: true), "the restart asks")
        XCTAssertEqual(tab.remote?.freshEnvironment, true)
        model.remoteTabs.startNewSession(tab)
        await settle(tab.hasLiveProcess, "the answer's open spawns")
        XCTAssertEqual(remote.freshOpens.map(\.fresh), [false, true, true])
        XCTAssertEqual(tab.remote?.freshEnvironment, false, "spent by the creation it was made into")
    }

    /// The restart's open attaches to a run another client started
    /// meanwhile (sol rounds 5 and 6): an attach never spends the request,
    /// whatever the tab shows, so a creation after it (the attach failed,
    /// the run ended) still launches with the login environment as it is
    /// now.
    func testRestartsFreshEnvironmentOutlivesAnUnconfirmedAttach() async throws {
        model.earlyExitGraceSeconds = 30
        let tab = await openRow()
        tab.activity = .idle
        remote.commands = .found([])
        let restartGate = Gate()
        remote.openGateBySession["s1"] = { await restartGate.wait() }
        model.requestRestart(tabID: tab.id)
        await settle(self.remote.freshOpens.count == 2, "the restart's open is out")
        remote.runs.append(.init(handle: "elsewhere", sessionID: "s1", resume: true))
        await restartGate.open()
        await settle(tab.remote?.handle == "elsewhere" && tab.hasLiveProcess, "the open attaches")
        factory.created.last?.simulateTitle("tmux")
        XCTAssertEqual(tab.remote?.freshEnvironment, true, "an attach never spends it")
        remote.liveness = .absent
        factory.created.last?.simulateExit(status: 0)
        await settle(self.remote.freshOpens.count > 2, "a later open of this tab")
        XCTAssertEqual(remote.freshOpens.last?.fresh, true)
    }

    /// Restart from Running sessions on <host>, for a run no tab here
    /// shows: the tab opens on that run and then asks, since a reattached
    /// agent may still be working. Confirming stops that run.
    func testRestartFromTheListOpensTheRunAndThenAsks() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: true)]
        let row = Fixture.row("s1", project: "/home/u/project", host: hostID)
        rows[row.id] = row
        XCTAssertTrue(model.offersRestartFromList(sessionID: "s1", host: hostID, handle: "kept"))
        var opened = 0
        XCTAssertTrue(model.restartFromList(sessionID: "s1", host: hostID, handle: "kept") {
            opened += 1
            self.model.openSession(row)
            return true
        })
        XCTAssertEqual(opened, 1)
        await settle(self.model.pendingRestart != nil, "the attach asks")
        let question = try XCTUnwrap(model.pendingRestart)
        XCTAssertTrue(question.mayBeWorking)
        XCTAssertFalse(question.working)
        XCTAssertEqual(remote.commandChecks, ["kept"])
        XCTAssertTrue(model.restartOnAttach.isEmpty, "spent")
        model.confirmRestart()
        await settle(self.remote.stops.map(\.handle) == ["kept"], "the run it was about is stopped")
    }

    /// A tab here showing another run of the session (kept by Resume
    /// anyway): the list offers no Restart for this one, and asking anyway
    /// neither opens nor restarts anything.
    func testRestartFromTheListLeavesATabShowingAnotherRunAlone() async throws {
        let tab = await openRow()
        let shown = try XCTUnwrap(tab.remote?.handle)
        XCTAssertTrue(model.offersRestartFromList(sessionID: "s1", host: hostID, handle: shown))
        XCTAssertFalse(model.offersRestartFromList(sessionID: "s1", host: hostID, handle: "other"))
        var opened = false
        XCTAssertFalse(model.restartFromList(sessionID: "s1", host: hostID, handle: "other") { opened = true; return true })
        XCTAssertFalse(opened)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(model.pendingRestart)
        XCTAssertTrue(remote.commandChecks.isEmpty)
        XCTAssertTrue(remote.stops.isEmpty)
    }

    /// The tab's run changed while the command check was out: the answer is
    /// about a run the tab no longer shows, so nothing is asked or restarted.
    func testARestartCheckForAReplacedRunIsDropped() async throws {
        let gate = Gate()
        let tab = await openRow()
        tab.activity = .idle
        remote.commands = .found([])
        remote.commandsGate = { await gate.wait() }
        model.requestRestart(tabID: tab.id)
        model.requestRestart(tabID: tab.id)
        tab.remote?.handle = "replaced"
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(remote.commandChecks.count, 1, "one check per tab at a time")
        XCTAssertNil(model.pendingRestart)
        XCTAssertTrue(remote.stops.isEmpty)
    }

    func testClosingAWorkingTabAsksDetachOrStop() async throws {
        let tab = await openRow()
        tab.activity = .running
        model.requestClose(tabID: tab.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id)
        XCTAssertNil(model.pendingCloseTabID)
        model.remoteTabs.cancelClose()
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        // Detach: the client goes, the agent keeps working, nothing is stopped.
        model.requestClose(tabID: tab.id)
        model.remoteTabs.confirmDetach()
        XCTAssertFalse(model.tabs.contains { $0 === tab })
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty)
        XCTAssertFalse(remote.runs[0].ended)
    }

    func testStopFromTheWorkingPromptKeepsTheTabUntilTheOutcome() async throws {
        let gate = Gate()
        remote.stopGate = { _ in await gate.wait() }
        let tab = await openRow()
        tab.activity = .running
        model.requestClose(tabID: tab.id)
        model.remoteTabs.confirmStop()
        XCTAssertEqual(tab.remote?.phase, .stopping)
        XCTAssertTrue(model.tabs.contains { $0 === tab })
        await gate.open()
        await settle(!self.model.tabs.contains { $0 === tab })
        // Unconfirmed: the tab is kept with the uncertainty line.
        let second = await openRow("s2")
        second.activity = .running
        remote.stopGate = nil
        remote.stopResult = .leftRunning(.stopNotAcknowledged, detail: "Didn't answer within 10 seconds.")
        model.requestClose(tabID: second.id)
        model.remoteTabs.confirmStop()
        await settle({ if case .stopFailed = second.remote?.phase { return true }; return false }())
        XCTAssertEqual(second.remote?.phase, .stopFailed(
            "Temple couldn't stop Claude Code on box: Didn't answer within 10 seconds. It may still be running."))
    }

    func testClosingADisconnectedTabStopsWithNoTempleClientAttached() async throws {
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(600))
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        model.closeTab(tab.id)
        XCTAssertFalse(model.tabs.contains { $0 === tab })
        await settle(self.remote.stops.count == 1)
        XCTAssertEqual(remote.stops.first?.fromAttachedTab, false)
    }

    func testStopOnHostFromARowWithoutATab() async throws {
        remote.runs = [.init(handle: "h9", sessionID: "s9", resume: true)]
        rows[SessionKey(id: "s9", host: hostID)] = Fixture.row("s9", project: "/p", host: hostID)
        XCTAssertTrue(model.remoteTabs.hasRun(sessionID: "s9", host: hostID))
        model.remoteTabs.stopSession(sessionID: "s9", host: hostID)
        await settle(self.remote.stops.count == 1)
        XCTAssertEqual(remote.stops.first?.fromAttachedTab, false)
        await settle(!self.model.remoteTabs.hasRun(sessionID: "s9", host: hostID))
    }

    // MARK: Ownership

    private func drain(timeout: TimeInterval = 0.5) async -> TimeInterval {
        let plan = model.quitDrainPlan()
        let done = expectation(description: "drained")
        let started = Date()
        SessionRuntimeController(gracefulTimeout: timeout).drainAll(graceful: plan.graceful, detach: plan.detach,
                                                                    remote: model.remoteTabs.operations) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        return Date().timeIntervalSince(started)
    }

    /// A close's stop is owned past the tab: the quit waits for it inside
    /// its window and, at the deadline, records it left running.
    func testAClosesStopInFlightIsOwnedThroughTheQuit() async throws {
        let gate = Gate()
        remote.stopGate = { _ in await gate.wait() }
        let tab = await openRow()
        tab.activity = .idle
        model.closeTab(tab.id)
        XCTAssertFalse(model.tabs.contains { $0 === tab })
        await settle(self.remote.stops.count == 1)
        XCTAssertEqual(model.remoteTabs.operations.stopsOutstanding, 1)
        model.prepareForQuit()
        let elapsed = await drain()
        XCTAssertLessThan(elapsed, 1.5)
        await settle(self.remote.leftRunningCalls.count == 1)
        XCTAssertEqual(remote.leftRunningCalls.first?.reason, .quitDeadline)
        let written = await model.remoteTabs.operations.waitForAll(until: Date().addingTimeInterval(1))
        XCTAssertFalse(written, "the hung stop is still owned (its answer, if it came, would be written)")
        await gate.open()
        let finished = await model.remoteTabs.operations.waitForAll(until: Date().addingTimeInterval(2))
        XCTAssertTrue(finished)
    }

    /// Quit stops no agent on a host, working or idle: every live client
    /// is detached at once with no exit input, nothing is stopped or
    /// flagged, and with only hosts' tabs the drain does not wait out the
    /// window. The tab set is frozen for the next launch, where each comes
    /// back as a tab.
    func testTheQuitDetachesEveryAgentOnAHostWorkingOrIdle() async throws {
        let working = await openRow("w")
        working.activity = .running
        let idle = await openRow("i")
        idle.activity = .idle
        let attention = await openRow("a")
        attention.activity = .needsAttention
        let surfaces = try [working, idle, attention].map { try XCTUnwrap($0.surface as? FakeTerminalSurface) }
        model.prepareForQuit()
        let plan = model.quitDrainPlan()
        XCTAssertEqual(plan.detach.count, 3, "every live client is detached")
        XCTAssertTrue(plan.graceful.isEmpty)
        let elapsed = await drain(timeout: 2)
        for surface in surfaces {
            XCTAssertTrue(surface.didTerminate, "its client goes at once")
            XCTAssertFalse(surface.didRequestGracefulExit, "no exit input reaches the agent through tmux")
        }
        XCTAssertLessThan(elapsed, 1, "nothing to wait for on a host")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(remote.stops.isEmpty, "nothing is stopped, idle included")
        // Not a stop: each is flagged only as detached at the quit, for the
        // next launch's notice ("from before you quit").
        XCTAssertEqual(remote.leftRunningCalls.map(\.reason), [.detachedAtQuit, .detachedAtQuit, .detachedAtQuit])
        XCTAssertEqual(Set(remote.leftRunningCalls.map(\.handle)), Set(remote.runs.map(\.handle)))
        XCTAssertTrue(remote.runs.allSatisfy { !$0.ended })
        XCTAssertEqual(model.tabs.count, 3, "the tab set is frozen for the next launch")
    }

    /// A client that had already ended (the agent idle or working there)
    /// is left as it is: no stop, no query.
    func testAQuitLeavesADisconnectedAgentAlone() async throws {
        let idle = await openRow("i")
        idle.activity = .idle
        let working = await openRow("w")
        working.activity = .running
        try await Task.sleep(for: .milliseconds(600))
        idle.surface.map { ($0 as? FakeTerminalSurface)?.simulateExit(status: 0) }
        working.surface.map { ($0 as? FakeTerminalSurface)?.simulateExit(status: 0) }
        await settle(idle.remote?.phase == .disconnected && working.remote?.phase == .disconnected)
        model.prepareForQuit()
        XCTAssertTrue(model.quitDrainPlan().detach.isEmpty)
        _ = await drain()
        XCTAssertTrue(remote.stops.isEmpty)
        XCTAssertTrue(remote.leftRunningCalls.isEmpty)
    }

    /// Local agents keep their whole graceful window, exactly as before
    /// remote, with hosts' clients detached beside them.
    func testLocalAgentsKeepTheWholeWindowBesideDetachedHosts() async throws {
        let remote = self.remote!, host = hostID
        let local = LocalHostLauncher(binaryPath: { "/bin/" + $0.binaryName }, folderEvidence: { _ in .unknown })
        makeModel(launcher: { $0 == host ? remote : $0.isLocal ? local : nil })
        let onHost = await openRow("w")
        onHost.activity = .running
        let localTab = model.newSession(agent: .claude, project: Fixture.key("/p/local"))
        let localSurface = try XCTUnwrap(localTab.surface as? FakeTerminalSurface)
        model.prepareForQuit()
        let elapsed = await drain(timeout: 0.6)
        XCTAssertTrue(localSurface.didRequestGracefulExit)
        XCTAssertGreaterThanOrEqual(elapsed, 0.55, "the local window is not cut short, as in v0.5.2")
        XCTAssertTrue((onHost.surface as? FakeTerminalSurface)?.didTerminate == true)
        XCTAssertTrue(remote.stops.isEmpty)
    }

    func testAQuitWithNothingStillCompletesAsynchronously() {
        var completed = false
        SessionRuntimeController(gracefulTimeout: 0.2).drainAll(graceful: [], detach: [], remote: RemoteOperations()) {
            completed = true
        }
        XCTAssertFalse(completed, "never synchronously")
    }

    /// A host removed or edited: its operations are cancelled (a stop is
    /// recorded left running), its open is not spawned even when its answer
    /// comes, and its connected clients are detached.
    func testRetiringAHostCancelsItsWorkAndDetachesItsClients() async throws {
        let connected = await openRow("c")
        let surface = try XCTUnwrap(connected.surface as? FakeTerminalSurface)
        let openGate = Gate()
        remote.openGate = { await openGate.wait() }
        let row = Fixture.row("o", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let opening = try XCTUnwrap(model.activeTab)
        let stopGate = Gate()
        remote.stopGate = { _ in await stopGate.wait() }
        model.remoteTabs.stopSession(sessionID: "c", host: hostID)
        await settle(self.remote.stops.count == 1)
        model.remoteTabs.retireHost(hostID)
        XCTAssertTrue(remote.retired)
        XCTAssertTrue(surface.didTerminate)
        await settle(self.remote.leftRunningCalls.count == 1)
        XCTAssertEqual(remote.leftRunningCalls.first?.reason, .stopNotAcknowledged)
        await openGate.open()
        await stopGate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(opening.surface, "an open answered for a retired host spawns nothing")
        XCTAssertEqual(factory.created.count, 1)
    }

    /// A remote open answers after the activation that asked for it (a
    /// local spawn is synchronous, so `activate` focuses it; here the
    /// surface does not exist yet): the surface takes the keyboard when it
    /// arrives, as long as its tab is still the one on screen. Seen: a new
    /// session on a host opened with Claude running and nothing focused,
    /// a click in the terminal needed before typing.
    func testASurfaceSpawnedAfterItsActivationTakesTheKeyboard() async throws {
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        XCTAssertEqual(surface.focusCount, 1, "the tab shown while it connected gets the keyboard once connected")

        // A tab that connects behind another leaves the keyboard alone.
        let openGate = Gate()
        remote.openGate = { await openGate.wait() }
        let row = Fixture.row("behind", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let behind = try XCTUnwrap(model.activeTab)
        model.activate(tab)
        await openGate.open()
        await settle(behind.hasLiveProcess, "the tab connects")
        let behindSurface = try XCTUnwrap(behind.surface as? FakeTerminalSurface)
        XCTAssertEqual(behindSurface.focusCount, 0, "not on screen: no claim")
        XCTAssertEqual(surface.focusCount, 2, "the tab switched back to was focused by its activation")

        // A connect slow enough for the person to start typing in a field
        // (the sidebar's search) meanwhile: their later intent wins.
        let fieldGate = Gate()
        remote.openGate = { await fieldGate.wait() }
        let typingRow = Fixture.row("typing", project: "/p", host: hostID)
        rows[typingRow.id] = typingRow
        model.openSession(typingRow)
        let typing = try XCTUnwrap(model.activeTab)
        model.keyboardHeldByField = { true }
        await fieldGate.open()
        await settle(typing.hasLiveProcess, "the tab connects")
        XCTAssertEqual(try XCTUnwrap(typing.surface as? FakeTerminalSurface).focusCount, 0, "a field has the keyboard")
    }

    func testAFinalCollectionAfterACloseChangesNothing() async throws {
        let gate = Gate()
        remote.exitGate = { await gate.wait() }
        remote.collectResult = .nothing
        let tab = await openRow()
        try await Task.sleep(for: .milliseconds(100))
        remote.collectResult = .ok(directory: "/home/u/late")
        factory.created.last?.simulateExit(status: 0)
        model.closeTab(tab.id)
        await gate.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(recordedDirectories.contains { $0.2 == "/home/u/late" })
    }

    // MARK: Staging after the spawn (first contact)

    /// The launch is staged after the tab connects; a refusal ends the
    /// client at once, and the exit says why (the creation was recorded
    /// failed by the host side, so the collection says so).
    func testALaunchThatCouldNotBeStagedEndsItsClientAndSaysWhy() async throws {
        remote.stageAfterSpawn = true
        remote.stageResult = .failed("~/.temple/launch isn't a private folder of this account's")
        // What the host side's collection says once it recorded the failure.
        remote.collectResult = .failedLaunch("the launch couldn't be prepared: ~/.temple/launch isn't a private folder of this account's")
        let row = Fixture.row("s1", project: "/home/u/project", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(factory.created.last?.didTerminate == true, "the client ends rather than wait out its own deadline")
        XCTAssertEqual(remote.stages, ["stage-h1"])
        await settle(tab.remote?.phase == .failedToStart(directory: tab.projectPath))
        XCTAssertTrue(tab.launchFailure?.message.hasPrefix("Temple couldn't start this session on box:") == true,
                      tab.launchFailure?.message ?? "")
    }

    /// A tab that ends before its launch was ever staged ran nothing there:
    /// the host side records the creation failed, and the tab says so.
    func testATabThatEndsBeforeItsLaunchWasStagedSaysNothingStarted() async throws {
        remote.stageAfterSpawn = true
        remote.stageGate = { try? await Task.sleep(for: .seconds(30)) }
        remote.collectResult = .nothing
        remote.unsentReason = "the connection ended before Temple could prepare the launch"
        let tab = await openRow()
        (tab.surface as? FakeTerminalSurface)?.simulateExit(status: 255)
        await settle(tab.remote?.phase == .failedToStart(directory: tab.projectPath))
        XCTAssertEqual(remote.unproven, ["h1"])
        XCTAssertTrue(tab.launchFailure?.message.contains("the connection ended before Temple could prepare the launch") == true)
        XCTAssertNil(tab.remote?.stageOperation, "the staging was cancelled with the client")
    }

    // MARK: Unconfirmed conversations, diagnostics

    func testAnUnconfirmedConversationOffersStartANewSessionOrDiscard() async throws {
        remote.decision = true
        var discardedRows: [String] = []
        model.remoteTabs.rowIncarnation = { "inc-\($0)" }
        model.remoteTabs.discardHandler = { key, _, _ in discardedRows.append(key.id) }
        let row = Fixture.row("u", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(tab.remote?.phase == .needsDecision(checked: true))
        XCTAssertTrue(factory.created.isEmpty, "never resumed blindly")
        model.remoteTabs.startNewSession(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.last?.startNew, true)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
        // Discard instead, on another.
        let other = Fixture.row("v", project: "/p", host: hostID)
        rows[other.id] = other
        model.openSession(other)
        let second = try XCTUnwrap(model.activeTab)
        await settle(second.remote?.phase == .needsDecision(checked: true))
        model.remoteTabs.discard(second)
        XCTAssertFalse(model.tabs.contains { $0 === second })
        await settle(discardedRows == ["v"])
        XCTAssertEqual(remote.discarded, ["v"])
    }

    /// Discard does nothing once a quit has begun: the frozen tab set would
    /// keep the tab while its row went, and a saved tab with no row comes
    /// back as a tab on this Mac. The band is there again next launch.
    func testDiscardDoesNothingOnceAQuitHasBegun() async throws {
        remote.decision = true
        var discardedRows: [String] = []
        model.remoteTabs.rowIncarnation = { "inc-\($0)" }
        model.remoteTabs.discardHandler = { key, _, _ in discardedRows.append(key.id) }
        let row = Fixture.row("v", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(tab.remote?.phase == .needsDecision(checked: true))
        model.prepareForQuit()
        _ = model.quitDrainPlan()
        model.remoteTabs.discard(tab)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(model.tabs.contains { $0 === tab }, "the frozen set keeps it, and so does the window")
        XCTAssertTrue(discardedRows.isEmpty, "the row stays")
        XCTAssertTrue(remote.discarded.isEmpty)
        XCTAssertTrue(persistence.load().contains { $0.sessionID == "v" })
    }

    /// The row's disposition is durable work too: a write that fails is
    /// said, never swallowed.
    func testADispositionThatFailsIsSaid() async throws {
        remote.decision = true
        model.remoteTabs.rowIncarnation = { "inc-\($0)" }
        model.remoteTabs.discardHandler = { _, _, _ in throw CocoaError(.fileWriteUnknown) }
        var notices: [String] = []
        model.remoteTabs.noticeHandler = { _, text in notices.append(text) }
        let row = Fixture.row("w", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(tab.remote?.phase == .needsDecision(checked: true))
        model.remoteTabs.discard(tab)
        await settle(!notices.isEmpty)
        XCTAssertEqual(remote.discarded, ["w"])
        XCTAssertEqual(notices.count, 1)
    }

    func testTypedInputConfirmsNothing() async throws {
        let tab = await openRow()
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        model.surfaceDidSubmitInput(surface)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.runs.allSatisfy { !$0.confirmed }, "Return at an ssh or trust prompt proves nothing")
    }

    func testCouldNotCheckOffersResumeToo() async throws {
        remote.decision = true
        remote.decisionChecked = false
        let row = Fixture.row("u", project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        let tab = try XCTUnwrap(model.activeTab)
        await settle(tab.remote?.phase == .needsDecision(checked: false))
        model.remoteTabs.resumeUnconfirmed(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(remote.opens.last?.resumeUnconfirmed, true)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "create", "h1"])
    }

    func testAnAgentThatFailsAtOnceShowsWhatItPrinted() async throws {
        remote.liveness = .absent
        remote.diagnosticsText = "\u{1b}[2J\u{1b}[1;31mError:\u{1b}[0m No conversation found with session ID: s1\r\n\u{1b}]0;title\u{07}"
        let tab = await openRow()
        factory.created.last?.simulateExit(status: 1)
        await settle(!(tab.remote?.diagnostics ?? []).isEmpty)
        XCTAssertEqual(tab.remote?.phase, .exitedEarly)
        XCTAssertEqual(tab.remote?.diagnostics, ["Error: No conversation found with session ID: s1"])
    }

    /// The failing agent was the server's only session: the server went too,
    /// the check can't tell (Unknown), and what it printed is still shown.
    func testAFailureThatTookTheServerStillShowsWhatItPrinted() async throws {
        remote.liveness = .unknown(reason: "no server running on /tmp/tmux-1000/temple")
        remote.diagnosticsText = "No conversation found with session ID: s1\r\n"
        let tab = await openRow()
        factory.created.last?.simulateExit(status: 1)
        await settle(!(tab.remote?.diagnostics ?? []).isEmpty)
        XCTAssertEqual(tab.remote?.phase, .unknown(reason: "no server running on /tmp/tmux-1000/temple"))
        XCTAssertEqual(tab.remote?.diagnostics, ["No conversation found with session ID: s1"])
    }

    func testAnAttachReplaysThePersistedEvidence() async throws {
        remote.runs = [.init(handle: "old", sessionID: "s1", resume: false)]
        _ = await openRow()
        await settle(self.recordedDirectories.contains { $0.2 == "/home/u/evidence" })
    }

    func testWorkingCountsAreLocalOnlyAndNameTheHosts() async throws {
        let tab = await openRow()
        tab.activity = .running
        XCTAssertEqual(model.workingTabs.count, 1)
        XCTAssertEqual(model.localWorkingTabs.count, 0)
        XCTAssertEqual(model.remoteConnectedHosts, ["box"])
        tab.activity = .idle
        XCTAssertEqual(model.remoteConnectedHosts, ["box"], "an idle one keeps running too")
        let prompt = TempleAppDelegate.quitPrompt(workingCount: 1, remoteHosts: ["box", "jet"])
        XCTAssertEqual(prompt.title, "An agent on this Mac is still working.")
        XCTAssertTrue(prompt.message.hasPrefix("Quitting interrupts it; its session reopens next launch"))
        XCTAssertTrue(prompt.message.hasSuffix(
            "Sessions on box and jet keep running; their tabs reconnect when you open them next launch."))
        // With no host connected, the prompt reads as it always did.
        let local = TempleAppDelegate.quitPrompt(workingCount: 2, remoteHosts: [])
        XCTAssertEqual(local.title, "2 agents are still working.")
        XCTAssertEqual(local.message, "Quitting interrupts them. Their sessions reopen next launch, "
                       + "but whatever they are doing right now stops here.")
        XCTAssertEqual(TempleAppDelegate.quitPrompt(workingCount: 1, remoteHosts: []).title, "An agent is still working.")
    }

    // MARK: Restore

    func testARemoteTabRestoresUnderItsRowsHostAndAttachesOnActivation() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        persistence.save([PersistedTab(sessionID: "s1", host: hostID, agent: .claude, projectPath: "/home/u/project", title: "T", isActive: false)])
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        model.restore()
        let tab = try XCTUnwrap(model.tabs.first)
        XCTAssertEqual(tab.host, hostID)
        XCTAssertFalse(tab.hasSurface, "an inert chip")
        model.activate(tab)
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", "kept"])
        // A stopped session's chip starts a new run with resume.
        remote.runs[0].ended = true
        model.closeTab(tab.id)
        persistence.save([PersistedTab(sessionID: "s1", host: hostID, agent: .claude, projectPath: "/home/u/project", title: "T", isActive: true)])
        makeModel()
        model.restore()
        await settle(self.model.activeTab?.hasLiveProcess == true)
        XCTAssertEqual(remote.opens.last?.resume, true)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv.prefix(2), ["ssh", "create"])
    }

    // MARK: Restored chips (the remote audit, 2026-10-26)

    private func saveChip(active: Bool = false) {
        persistence.save([PersistedTab(sessionID: "s1", host: hostID, agent: .claude, projectPath: "/home/u/project", title: "T", isActive: active)])
    }

    /// A restored chip not opened this run, whose session still has a run
    /// on its host: Temple can't tell whether its agent is working, so its
    /// close asks, as a reattached tab's does. Detach leaves the run; Stop
    /// stops it by row, with no Temple client to detach first. A chip of a
    /// session whose run ended closes at once, as before.
    func testClosingARestoredChipWithALiveRunAsksThenStopsByRow() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        saveChip()
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        XCTAssertFalse(chip.hasSurface)
        XCTAssertTrue(model.chipMayBeRunning(chip))
        model.requestClose(tabID: chip.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, chip.id, "asked: the run may be working")
        model.remoteTabs.confirmDetach()
        XCTAssertTrue(model.tabs.isEmpty)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty, "Detach leaves it running")

        saveChip()
        makeModel()
        model.restore()
        let again = try XCTUnwrap(model.tabs.first)
        model.requestClose(tabID: again.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, again.id)
        model.remoteTabs.confirmStop()
        XCTAssertTrue(model.tabs.isEmpty, "the chip goes; the stop is owned by the controller")
        await settle(self.remote.stops.count == 1, "stopped by row")
        XCTAssertEqual(remote.stops.first?.handle, "kept")
        XCTAssertEqual(remote.stops.first?.fromAttachedTab, false, "no Temple client was attached")
        XCTAssertTrue(remote.runs[0].ended)

        saveChip()
        makeModel()
        model.restore()
        let ended = try XCTUnwrap(model.tabs.first)
        XCTAssertFalse(model.chipMayBeRunning(ended), "its run ended")
        model.requestClose(tabID: ended.id)
        XCTAssertNil(model.pendingRemoteCloseTabID)
        XCTAssertTrue(model.tabs.isEmpty, "closed at once, as a chip always was")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(remote.stops.count, 1, "nothing more was stopped")
    }

    /// A chip's Stop is one owned stop from the moment it is asked for, the
    /// run's lookup included: a quit that begins before the lookup answers
    /// lets it run inside the quit's window, as any stop a close started.
    func testAChipStopIsOwnedFromTheMomentItIsAsked() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        saveChip()
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        let lookup = Gate(), looking = Gate()
        remote.liveRunGate = { await looking.open(); await lookup.wait() }
        model.requestClose(tabID: chip.id)
        model.remoteTabs.confirmStop()
        XCTAssertTrue(model.tabs.isEmpty)
        await looking.wait()
        // The quit's cancellations happen while the lookup is still out: a
        // query would be cancelled here, and the stop never started.
        model.prepareForQuit()
        let plan = model.quitDrainPlan()
        await lookup.open()
        let done = expectation(description: "drained")
        SessionRuntimeController(gracefulTimeout: 0.5).drainAll(graceful: plan.graceful, detach: plan.detach,
                                                                remote: model.remoteTabs.operations) { done.fulfill() }
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(remote.stops.map(\.handle), ["kept"], "the stop ran inside the quit's window")
        XCTAssertTrue(remote.runs[0].ended)
    }

    /// A chip's Stop whose run Temple could not look up (the run store
    /// unreadable) is said once as a stop that did not happen, never taken
    /// for "nothing to stop": the chip is gone, and nothing is retried.
    func testAChipStopWhoseLookupFailedIsSaidOnce() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        saveChip()
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        remote.liveRunError = CocoaError(.fileReadUnknown)
        model.requestClose(tabID: chip.id)
        model.remoteTabs.confirmStop()
        XCTAssertTrue(model.tabs.isEmpty)
        await settle(self.notices.count == 1, "said once")
        XCTAssertTrue(notices[0].hasPrefix("“Title” wasn't stopped: Temple couldn't read its record of sessions on box ("), notices[0])
        XCTAssertTrue(notices[0].hasSuffix("It may still be running."))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty)
    }

    /// A chip's Stop cancelled before its run was known (the host removed,
    /// the quit's window closed) is still recorded as a stop that did not
    /// happen once the lookup answers, and the run is never stopped late.
    func testAChipStopCancelledBeforeItsRunWasKnownIsRecorded() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        saveChip()
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        let lookup = Gate(), looking = Gate()
        remote.liveRunGate = { await looking.open(); await lookup.wait() }
        model.requestClose(tabID: chip.id)
        model.remoteTabs.confirmStop()
        await looking.wait()
        model.remoteTabs.operations.expireStops()
        await lookup.open()
        await settle(self.remote.leftRunningCalls.map(\.0) == ["kept"], "recorded once the run is known")
        XCTAssertEqual(remote.leftRunningCalls.first?.1, .quitDeadline)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(remote.stops.isEmpty, "never stopped after the cancellation")
    }

    /// A creation detached before its launch reached the host is recorded
    /// (failed if never sent, so the next open creates again; unproven if
    /// it may have run, so the next open only attaches): nothing is stopped.
    func testDetachingACreationBeforeItsLaunchReachedTheHostRecordsIt() async throws {
        remote.stageAfterSpawn = true
        let hold = Gate()
        remote.stageGate = { await hold.wait() }
        let tab = model.newSession(agent: .claude, project: Fixture.key("~/project", host: hostID))
        await settle(tab.hasLiveProcess)
        XCTAssertEqual(tab.remote?.creating, true)
        tab.activity = .running
        model.requestClose(tabID: tab.id)
        XCTAssertEqual(model.pendingRemoteCloseTabID, tab.id)
        model.remoteTabs.confirmDetach()
        await settle(!self.model.tabs.contains { $0 === tab })
        await settle(self.remote.unproven == ["h1"], "the creation's outcome is recorded at the detach")
        XCTAssertTrue(remote.stops.isEmpty, "Detach stops nothing")
        await hold.open()
    }

    /// The quit records the same for a creation it catches mid-launch,
    /// beside the detached-at-quit flag, so the next launch's open does not
    /// attach for good to a session that never existed.
    func testAQuitRecordsACreationWhoseLaunchMayNotHaveReachedTheHost() async throws {
        remote.stageAfterSpawn = true
        let hold = Gate()
        remote.stageGate = { await hold.wait() }
        let tab = model.newSession(agent: .claude, project: Fixture.key("~/project", host: hostID))
        await settle(tab.hasLiveProcess)
        model.prepareForQuit()
        _ = await drain()
        XCTAssertEqual(remote.unproven, ["h1"])
        XCTAssertEqual(remote.leftRunningCalls.map(\.0), ["h1"], "flagged at the quit as before")
        XCTAssertTrue(remote.stops.isEmpty)
        await hold.open()
    }

    /// A local restored chip is never asked about: there is no run.
    func testALocalRestoredChipClosesAtOnce() throws {
        persistence.save([PersistedTab(sessionID: "l1", agent: .claude, projectPath: "/p", title: "T", isActive: false)])
        rows[.local("l1")] = Fixture.row("l1", project: "/p")
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        XCTAssertFalse(model.chipMayBeRunning(chip))
        model.requestClose(tabID: chip.id)
        XCTAssertNil(model.pendingRemoteCloseTabID)
        XCTAssertTrue(model.tabs.isEmpty)
    }

    /// A saved tab whose row is archived restores as an inert chip, the
    /// active one included: the launch opens nothing (an open is what
    /// brings an archived row back); a click still opens it.
    func testAnArchivedActiveTabRestoresInert() async throws {
        remote.runs = [.init(handle: "kept", sessionID: "s1", resume: false)]
        let open = Fixture.row("s1", project: "/home/u/project", host: hostID).state
        rows[SessionKey(id: "s1", host: hostID)] = Session(state: SessionState(
            id: open.id, pinned: false, archived: true, customName: nil, color: nil, generatedTitle: nil,
            lastOpenedAt: nil, joinedVia: open.joinedVia, joinedAt: nil, agent: open.agent, host: open.host,
            directory: open.directory, directorySource: open.directorySource, title: open.title,
            lastActiveAt: open.lastActiveAt))
        saveChip(active: true)
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        XCTAssertNil(model.activeTabID, "the active chip stays inert")
        XCTAssertEqual(model.activeProjectKey, chip.projectKey, "its project is still the one shown")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(chip.hasSurface)
        XCTAssertTrue(remote.opens.isEmpty, "nothing attached at launch")
        model.activate(chip)
        await settle(chip.hasLiveProcess, "a click opens it")
    }

    /// So does the active tab of an archived project: launching would
    /// unmask the project (ADR-031) by opening it.
    func testAnArchivedProjectsActiveTabRestoresInert() async throws {
        rows[SessionKey(id: "s1", host: hostID)] = Fixture.row("s1", project: "/home/u/project", host: hostID)
        model.isProjectArchived = { _ in true }
        saveChip(active: true)
        model.restore()
        let chip = try XCTUnwrap(model.tabs.first)
        XCTAssertNil(model.activeTabID, "the active chip stays inert")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(chip.hasSurface)
        XCTAssertTrue(remote.opens.isEmpty, "nothing attached at launch")
    }

    /// The command line's open, like the sidebar's click, reconnects a tab
    /// on a host whose client ended, instead of only bringing it forward.
    func testFocusOrReconnectReattachesADisconnectedTab() async throws {
        let tab = await openRow()
        let handle = try XCTUnwrap(tab.remote?.handle)
        try await Task.sleep(for: .milliseconds(600))
        remote.liveness = .present
        // A detach (a clean end), which Temple leaves to the person.
        factory.created.last?.simulateExit(status: 0)
        await settle(tab.remote?.phase == .disconnected)
        let spawned = factory.created.count
        model.focusOrReconnect(tab)
        await settle(tab.hasLiveProcess, "reconnected")
        XCTAssertEqual(factory.created.count, spawned + 1)
        XCTAssertEqual(factory.created.last?.startedCommand?.argv, ["ssh", "attach", handle], "an attach, never a creation")
        model.focusOrReconnect(tab)
        XCTAssertEqual(factory.created.count, spawned + 1, "a connected tab only comes forward")
    }

    /// ⌘T applies the tmux rule as the launcher and ⌘N do: a host whose
    /// last test proved tmux unusable starts nothing, and no row is minted.
    func testCommandTObeysTheTmuxRule() {
        model.canStartOnHost = { $0.isLocal }
        XCTAssertNil(model.newSessionDefaultAgent(project: ProjectKey(host: hostID, path: "/home/u/p")))
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertNotNil(model.newSessionDefaultAgent(project: Fixture.key("/p")), "this Mac is never refused")
    }

    func testACodexRowWithAnIDResumes() async throws {
        let row = Fixture.row("c1", agent: .codex, project: "/p", host: hostID)
        rows[row.id] = row
        model.openSession(row)
        await settle(self.model.activeTab?.hasLiveProcess == true)
        XCTAssertEqual(remote.opens.last?.sessionID, "c1")
    }
}

/// A one-shot gate a test opens.
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
