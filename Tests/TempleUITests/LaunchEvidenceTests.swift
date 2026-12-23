import XCTest
@testable import TempleCore
@testable import TempleUI
import TempleTerminalAPI

/// What a launch may claim about where it ran (ADR-029, Track B D4/E4): a
/// folder is recorded tab-sourced only when the launch itself reports
/// entering it, after a started spawn; a launcher failure is shown however
/// long the process lived; nothing is inferred from exit codes or from
/// `start()` returning.
@MainActor
final class LaunchEvidenceTests: XCTestCase {
    private func model(_ launcher: any HostLauncher, factory: FakeTerminalSurfaceFactory? = nil)
        -> (OpenSessionsModel, FakeTerminalSurfaceFactory) {
        let factory = factory ?? FakeTerminalSurfaceFactory()
        let model = OpenSessionsModel(surfaceFactory: factory, appearanceProvider: { .default },
            runtime: SessionRuntimeController(), registry: InMemoryProcessRegistry(),
            persistence: UserDefaultsTabPersistence(defaults: Fixture.uniqueDefaults()),
            launcherForHost: { _ in launcher })
        model.earlyExitGraceSeconds = 0   // every exit is "late": only a launcher failure keeps a tab
        return (model, factory)
    }

    /// A session running already on this Mac, in a terminal or another
    /// Temple: nothing starts, nothing is recorded, and the tab asks
    /// (ADR-069).
    func testASessionRunningAlreadyIsAskedAboutBeforeItIsResumedHere() throws {
        let (model, factory) = model(ScriptedLauncher(reports: false))
        var opened = 0
        model.openedHandler = { _ in opened += 1; return .joined }
        var asked: [String] = []
        var answer = RunningCheck.running(.app("Ghostty"))
        model.runningHere = { agent, id, _ in asked.append("\(agent.rawValue) \(id)"); return answer }
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        XCTAssertEqual(tab.alreadyRunning?.check, .running(.app("Ghostty")))
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(opened, 0)
        XCTAssertEqual(asked, ["claude s"])

        answer = .unknown(reason: "the process list couldn't be read")
        model.checkRunningAgain(tab)
        XCTAssertEqual(tab.alreadyRunning?.check, answer)
        XCTAssertTrue(factory.created.isEmpty)

        model.openEvenIfRunning(tab)
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(asked.count, 2, "the answer is not asked about again")
    }

    func testANewSessionIsNotLookedFor() {
        let (model, factory) = model(ScriptedLauncher(reports: false))
        model.runningHere = { _, _, _ in XCTFail("nothing can be running it"); return .notSeen }
        model.newSession(agent: .claude, project: ProjectKey(host: .local, path: "/p"))
        XCTAssertEqual(factory.created.count, 1)
    }

    /// What the band and the command line say, whole.
    func testTheQuestionSaysWhereItRuns() {
        let box = HostID(rawValue: "box")
        let tail = " Opening it in this tab too starts a second agent on the same conversation and files."
        XCTAssertEqual(RemoteCopy.alreadyRunning(.temple, host: .local), "This session is already running in another Temple on this Mac." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunning(.app("Ghostty"), host: .local), "This session is already running in Ghostty on this Mac." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunning(.temple, host: box), "This session is already running in Temple on box." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunning(.tmux, host: box), "This session is already running in tmux on box." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunning(.ssh, host: box), "This session is already running in an ssh shell on box." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunning(.unnamed, host: box), "This session is already running on box." + tail)
        XCTAssertEqual(RemoteCopy.alreadyRunningCLIRefusal(.unknown(reason: "timed out."), host: box),
                       "Temple couldn't check whether this session is already running on box. (timed out) "
                       + "A tab for it is open in Temple, where you can choose; --force opens it anyway.")
    }

    /// A tab's Claude went into this session with `/resume`, and then the
    /// session is opened: it runs in this Temple, not in another one.
    func testASessionRunningInThisTemplesOtherTabIsSaidToBeThere() throws {
        let id = "a9ae6380-1111-4222-8333-444455556666"
        let facts = RunningFacts(table: [
            ProcessEntry(pid: 10, parent: 1, arguments: ["/Applications/Temple.app/Contents/MacOS/Temple"]),
            ProcessEntry(pid: 20, parent: 10, arguments: ["claude"]),
        ], claimed: [20: .some(id)])
        let (model, factory) = model(ScriptedLauncher(reports: false))
        model.runningHere = { agent, id, _ in facts.check(agent: agent, sessionID: id, own: .init(app: 10, tabs: [20])) }
        model.openSession(Fixture.session(id, project: "/p"))
        let check = try XCTUnwrap(model.activeTab?.alreadyRunning?.check)
        XCTAssertTrue(factory.created.isEmpty)
        guard case .running(let place) = check else { return XCTFail("\(check)") }
        let said = "This session is already running in another tab of this Temple. "
            + "Opening it in this tab too starts a second agent on the same conversation and files."
        XCTAssertEqual(RemoteCopy.alreadyRunning(place, host: .local), said)
        XCTAssertEqual(RemoteCopy.alreadyRunningCLIRefusal(check, host: .local),
                       said + " A tab for it is open in Temple, where you can choose; --force opens it anyway.")
    }

    func testAHostThatCannotReportRecordsNothingEvenAfterASuccessfulStart() throws {
        let launcher = ScriptedLauncher(reports: false)
        let (model, factory) = model(launcher)
        var recorded: [String] = []
        model.launchDirectoryHandler = { _, path in recorded.append(path) }
        model.openSession(Fixture.session("s", project: "/p"))
        model.drainLaunchResults()
        XCTAssertEqual(factory.created.count, 1)
        XCTAssertEqual(model.activeTab?.activity, .running)
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertNil(model.activeTab?.launchObservation?.directory)
    }

    func testTheFolderIsRecordedOnlyAfterTheSpawnStartsAndOnlyWhenReported() throws {
        let launcher = ScriptedLauncher()
        let (model, _) = model(launcher)
        var recorded: [String] = []
        model.launchDirectoryHandler = { _, path in recorded.append(path) }
        // A report that is available before the spawn starts is held, not lost and not early.
        launcher.queuedBeforeStart = [.directoryEstablished("/p")]
        model.openSession(Fixture.session("s", project: "/p"))
        XCTAssertEqual(recorded, ["/p"])
        XCTAssertEqual(model.activeTab?.launchObservation?.directory, "/p")
        let source = try XCTUnwrap(launcher.sources.last)
        XCTAssertFalse(source.stopped)
    }

    func testAFailedStartRecordsNothingAndReleasesTheLaunch() throws {
        let launcher = ScriptedLauncher()
        let factory = FakeTerminalSurfaceFactory()
        factory.configure = { $0.startError = CocoaError(.executableNotLoadable) }
        let (model, _) = model(launcher, factory: factory)
        var recorded: [String] = []
        model.launchDirectoryHandler = { _, path in recorded.append(path) }
        launcher.queuedBeforeStart = [.directoryEstablished("/p")]
        model.openSession(Fixture.session("s", project: "/p"))
        XCTAssertTrue(recorded.isEmpty)
        XCTAssertTrue(try XCTUnwrap(launcher.sources.last).stopped)
        XCTAssertTrue(model.activeTab?.commandWasSuspect ?? false)
    }

    func testALauncherFailureKeepsTheTabWithItsReasonHoweverLateTheExit() throws {
        let launcher = ScriptedLauncher()
        let (model, factory) = model(launcher)
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        let source = try XCTUnwrap(launcher.sources.last)
        source.push(.failed(.cdFailed, message: "Temple couldn't enter the folder /p."))
        source.notifyNow()
        try XCTUnwrap(factory.created.last).simulateExit(status: 1)
        XCTAssertTrue(model.tabs.contains { $0.id == tab.id }, "not auto-closed")
        XCTAssertEqual(tab.launchFailure?.category, .cdFailed)
        XCTAssertEqual(tab.activity, .exited(status: 1))
        XCTAssertFalse(tab.commandWasSuspect, "the command was not at fault")
        XCTAssertTrue(source.stopped, "the launch is over and its marker gone")
    }

    /// The record can land without its notification having been delivered
    /// yet; the exit reads it synchronously before deciding.
    func testTheExitDrainsAReportThatHasNotBeenNotifiedYet() throws {
        let launcher = ScriptedLauncher()
        let (model, factory) = model(launcher)
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        try XCTUnwrap(launcher.sources.last).push(.failed(.cdFailed, message: "No folder."))
        try XCTUnwrap(factory.created.last).simulateExit(status: 1)
        XCTAssertTrue(model.tabs.contains { $0.id == tab.id })
        XCTAssertEqual(tab.launchFailure?.message, "No folder.")
    }

    func testAnOrdinaryExitAfterTheFolderWasEnteredClosesAsBefore() throws {
        let launcher = ScriptedLauncher()
        let (model, factory) = model(launcher)
        model.openSession(Fixture.session("s", project: "/p"))
        try XCTUnwrap(launcher.sources.last).push(.directoryEstablished("/p"))
        try XCTUnwrap(factory.created.last).simulateExit(status: 1)
        XCTAssertTrue(model.tabs.isEmpty, "an agent that ran and exited closes its tab")
        XCTAssertTrue(try XCTUnwrap(launcher.sources.last).stopped)
    }

    func testAClosedTabsLaunchIsReleasedAndItsLateReportsGoNowhere() throws {
        let launcher = ScriptedLauncher()
        let (model, _) = model(launcher)
        var recorded: [String] = []
        model.launchDirectoryHandler = { _, path in recorded.append(path) }
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        let source = try XCTUnwrap(launcher.sources.last)
        let channel = try XCTUnwrap(tab.launchResult)
        model.closeTab(tab.id)
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertTrue(source.stopped)
        XCTAssertTrue(channel.isClosed)
        source.push(.directoryEstablished("/p"))
        source.notifyNow()
        channel.drain()
        XCTAssertTrue(recorded.isEmpty)
    }

    func testCodexAdoptionRecordsTheReportedFolderWhicheverComesFirst() throws {
        for reportFirst in [true, false] {
            let launcher = ScriptedLauncher()
            let (model, _) = model(launcher)
            var recorded: [String: String] = [:]
            model.launchDirectoryHandler = { key, path in recorded[key.id] = path }
            let tab = model.newSession(agent: .codex, project: Fixture.key("/p"))
            let source = try XCTUnwrap(launcher.sources.last)
            if reportFirst { source.push(.directoryEstablished("/p")); source.notifyNow() }
            XCTAssertTrue(recorded.isEmpty, "no id yet")
            model.adopt(sessionID: "codex-id", for: tab.id)
            if !reportFirst {
                XCTAssertTrue(recorded.isEmpty, "adopted before the launch reported: nothing to record yet")
                source.push(.directoryEstablished("/p")); source.notifyNow()
            }
            XCTAssertEqual(recorded, ["codex-id": "/p"], "reportFirst=\(reportFirst)")
        }
    }

    func testABlameVerdictComesFromTheHostsAvailability() throws {
        let launcher = ScriptedLauncher()
        launcher.available = .unavailable(reason: "not found")
        let (model, factory) = model(launcher)
        model.earlyExitGraceSeconds = 60
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        try XCTUnwrap(factory.created.last).simulateExit(status: 127)
        XCTAssertTrue(tab.commandWasSuspect)
        launcher.available = .available
        XCTAssertTrue(tab.commandWasSuspect, "frozen at death")
    }

    func testALauncherThatProvesTheFolderGoneSpawnsNothing() throws {
        let launcher = ScriptedLauncher()
        launcher.missing = true
        let (model, factory) = model(launcher)
        model.openSession(Fixture.session("s", project: "/gone"))
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(model.activeTab?.launchPreparationError, "The folder /gone no longer exists.")
        XCTAssertEqual(model.activeTab?.activity, .exited(status: -1))
    }

    func testTheHeaderShowsTheAgentsArgvNotTheWrapper() throws {
        let markers = URL(fileURLWithPath: "/private/tmp/temple-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: markers) }
        let launcher = LocalHostLauncher(binaryPath: { _ in "/bin/claude" }, folderEvidence: { _ in .unknown }, markerDirectory: markers)
        let (model, factory) = model(launcher)
        model.openSession(Fixture.session("s", project: "/p"))
        let tab = try XCTUnwrap(model.activeTab)
        XCTAssertEqual(tab.displayArgv, ["/bin/claude", "--resume", "s"])
        XCTAssertEqual(tab.command?.argv.first, "/usr/bin/env")
        XCTAssertEqual(factory.created.last?.startedCommand?.agentArgv, tab.displayArgv)
        model.closeTab(tab.id)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: markers.path), [], "closing the tab removed its marker")
    }

    // MARK: The local marker

    func testTheMarkerReadsCompleteRecordsOnlyAndEachOnce() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/temple-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = try XCTUnwrap(LocalLaunchMarker(directory: directory, folder: "/f"))
        let handle = try XCTUnwrap(FileHandle(forWritingAtPath: marker.path))
        handle.write(Data("ok".utf8))
        XCTAssertEqual(marker.poll(), [], "a record still being written waits for its newline")
        handle.write(Data("\nfailed\tcd\t1\nunknown\n".utf8))
        let events = marker.poll()
        XCTAssertEqual(events.first, .directoryEstablished("/f"))
        guard case .failed(.cdFailed, _) = events.last, events.count == 2 else { return XCTFail("\(events)") }
        XCTAssertEqual(marker.poll(), [], "coalesced notifications deliver nothing twice")
        try handle.close()
        marker.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTheMarkerNotifiesWhenTheWrapperWrites() async throws {
        let directory = URL(fileURLWithPath: "/private/tmp/temple-markers-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let launch = try LocalHostLauncher(folderEvidence: { _ in .unknown }, markerDirectory: directory)
            .prepare(AgentLaunchSpec(agent: .claude, mode: .new(sessionID: "x"), directory: "/f", host: .local))
        let channel = try XCTUnwrap(launch.result)
        let delivered = expectation(description: "event")
        var events: [LaunchEvent] = []
        channel.onEvent = { event in
            events.append(event)
            if case .directoryEstablished = event { delivered.fulfill() }
        }
        let marker = try XCTUnwrap(launch.command.launchMarker)
        // What the shell's `printf 'ok\n' > "$2"` does: truncate, write.
        try Data("ok\n".utf8).write(to: URL(fileURLWithPath: marker))
        await fulfillment(of: [delivered], timeout: 3)
        XCTAssertEqual(events, [.directoryEstablished("/f")])
        channel.finish()
        XCTAssertEqual(events, [.directoryEstablished("/f"), .finished])
        channel.finish()
        channel.cancel()
        XCTAssertEqual(events.count, 2, "finishing twice reports nothing twice")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker))
    }

    func testTheLocalLaunchersAvailabilityIsTheToolchainsShortReason() {
        let fresh = ToolchainModel(resolve: { ToolchainResolution(agent: $0, installs: [], chosen: nil) },
                                   probe: { _, _ in (version: "1.2.3", failure: nil, details: nil) })
        XCTAssertEqual(fresh.launchAvailability(.claude), .available, "unknown is not a failure")
        let launcher = LocalHostLauncher(availability: { $0 == .codex ? .unavailable(reason: "not found") : .available }, folderEvidence: { _ in .unknown })
        XCTAssertEqual(launcher.availability(.codex), .unavailable(reason: "not found"))
        XCTAssertEqual(launcher.availability(.claude), .available)
    }
}

/// A launcher whose result channel the test drives.
@MainActor
private final class ScriptedLauncher: HostLauncher {
    var reports = true
    var missing = false
    var available: LaunchAvailability = .available
    var queuedBeforeStart: [LaunchEvent] = []
    private(set) var sources: [ScriptedSource] = []
    init(reports: Bool = true) { self.reports = reports }
    func prepare(_ spec: AgentLaunchSpec) throws -> AgentLaunch {
        if missing { throw HostLaunchError.directoryMissing(spec.directory) }
        let argv = spec.agent.resumeArgv(sessionID: "x")
        guard reports else { return AgentLaunch(command: TerminalCommand(argv: argv, cwd: spec.directory), displayArgv: argv, result: nil) }
        let source = ScriptedSource()
        sources.append(source)
        let channel = LaunchResultChannel(source: source)
        for event in queuedBeforeStart { source.push(event) }
        source.notifyNow()
        return AgentLaunch(command: TerminalCommand(argv: argv, cwd: spec.directory), displayArgv: argv, result: channel)
    }
    func availability(_ agent: Agent) -> LaunchAvailability { available }
}

@MainActor
private final class ScriptedSource: LaunchResultSource {
    private var pending: [LaunchEvent] = []
    private var notify: (@MainActor () -> Void)?
    private(set) var stopped = false
    func start(notify: @escaping @MainActor () -> Void) { self.notify = notify }
    func poll() -> [LaunchEvent] { defer { pending.removeAll() }; return pending }
    func stop() { stopped = true; notify = nil }
    func push(_ event: LaunchEvent) { pending.append(event) }
    func notifyNow() { notify?() }
}

/// This Mac's launcher proves a folder gone from its own `stat(2)` before
/// anything spawns (it replaced the old synchronous directory-evidence path).
@MainActor
final class LocalFolderEvidenceTests: XCTestCase {
    func testPrepareRefusesAFolderThisMacProvesGoneAndOnlyThatOne() throws {
        let root = URL(fileURLWithPath: "/private/tmp/temple-prepare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = LocalHostLauncher(binaryPath: { _ in "/bin/claude" }, markerDirectory: root.appendingPathComponent("markers"))
        let gone = root.appendingPathComponent("gone").path
        XCTAssertThrowsError(try launcher.prepare(AgentLaunchSpec(agent: .claude, mode: .new(sessionID: "s"), directory: gone, host: .local))) {
            XCTAssertEqual($0 as? HostLaunchError, .directoryMissing(gone))
        }
        let file = root.appendingPathComponent("a-file")
        try Data().write(to: file)
        XCTAssertThrowsError(try launcher.prepare(AgentLaunchSpec(agent: .claude, mode: .new(sessionID: "s"), directory: file.path, host: .local)))
        let present = try launcher.prepare(AgentLaunchSpec(agent: .claude, mode: .new(sessionID: "s"), directory: root.path, host: .local))
        present.result?.cancel()
        XCTAssertEqual(LocalHostLauncher.statEvidence(root.path), .exists)
        XCTAssertEqual(LocalHostLauncher.statEvidence(gone), .missing)
        XCTAssertEqual(LocalHostLauncher.statEvidence(file.path + "/below"), .missing, "ENOTDIR proves it gone")
    }

    /// The same answer as the session source: a folder on a drive that is
    /// not plugged in, reached directly or through a symlink, is not gone.
    /// The launch goes ahead behind the wrapper, whose own `cd` decides.
    func testPrepareDoesNotCallAFolderOnAnUnpluggedVolumeGone() throws {
        let root = URL(fileURLWithPath: "/private/tmp/temple-prepare-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = LocalHostLauncher(binaryPath: { _ in "/bin/claude" }, markerDirectory: root.appendingPathComponent("markers"))
        let volume = "/Volumes/temple-unmounted-\(UUID().uuidString)"
        let link = root.appendingPathComponent("drive")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: volume)
        for folder in [volume + "/project", link.appendingPathComponent("project").path] {
            XCTAssertEqual(LocalHostLauncher.statEvidence(folder), .unknown, folder)
            let launch = try launcher.prepare(AgentLaunchSpec(agent: .claude, mode: .new(sessionID: "s"), directory: folder, host: .local))
            XCTAssertEqual(launch.command.launchFolder, folder, "the wrapper still enters it, or reports")
            launch.result?.cancel()
        }
    }
}

/// A new Antigravity tab learns its id from the lock its own process holds,
/// once the launch reports that process (ADR-043); Codex's rollout
/// reconciler is never asked.
@MainActor
final class AntigravityAdoptionTests: XCTestCase {
    private let id = "502dbaf1-4ae5-4f7c-ab0f-53dfb69d6efd"
    private let started = ProcessStart(seconds: 100, microseconds: 1)

    private final class ScriptedIdentity: CodexAdopting {
        var answers: [ProcessIdentity]
        var asked: [ProcessIdentityRequest] = []
        var reconciled = 0
        init(_ answers: [ProcessIdentity]) { self.answers = answers }
        func reconcile(host: HostID, projectPath: String, startedAt: Date,
                       adopt: @escaping (String, TranscriptLocator?) -> Void) { reconciled += 1 }
        func identifyProcess(host: HostID, _ request: ProcessIdentityRequest) async -> ProcessIdentity {
            asked.append(request)
            return answers.isEmpty ? .ended : answers.removeFirst()
        }
    }

    private func model(_ identity: ScriptedIdentity, events: [LaunchEvent]) -> OpenSessionsModel {
        let launcher = ScriptedLauncher()
        launcher.queuedBeforeStart = events
        let model = OpenSessionsModel(surfaceFactory: FakeTerminalSurfaceFactory(), appearanceProvider: { .default },
            runtime: SessionRuntimeController(), registry: InMemoryProcessRegistry(), reconciler: identity,
            persistence: UserDefaultsTabPersistence(defaults: Fixture.uniqueDefaults()),
            launcherForHost: { _ in launcher })
        model.processAdoptionInterval = 0.01
        model.processFollowInterval = 0.01
        return model
    }

    private func settle(_ until: @escaping () -> Bool) async {
        for _ in 0..<200 where !until() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    func testANewTabAdoptsTheConversationItsProcessHoldsOnceItHasOne() async throws {
        let locator = TranscriptLocator(localURL: URL(fileURLWithPath: "/s/conversations/\(id).db"))
        let identity = ScriptedIdentity([.none(started: started), .none(started: started),
                                         .session(id: id, locator: locator, createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { opens.append($0); return .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        XCTAssertTrue(tab.isProvisional)
        await settle { tab.sessionID != nil }
        XCTAssertEqual(tab.sessionID, id)
        XCTAssertFalse(tab.isProvisional)
        XCTAssertEqual(opens.map(\.agent), [.antigravity])
        XCTAssertEqual(opens.first?.via, .created)
        XCTAssertEqual(identity.asked.prefix(3).map(\.pid), [4242, 4242, 4242])
        XCTAssertEqual(identity.asked.prefix(3).map(\.started), [nil, started, started], "later asks carry the start time, so a reused pid is caught")
        XCTAssertEqual(identity.reconciled, 0, "Codex's rollout reconciler is never asked")
        XCTAssertEqual(tab.agentPID, 4242, "Restart's command check looks under it")
    }

    /// Every agent's tab on this Mac keeps its launch's pid, for Restart;
    /// only Antigravity's is watched for its conversation.
    func testAClaudeTabKeepsItsAgentsPidAndIsNotWatched() async {
        let identity = ScriptedIdentity([])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        let tab = model.newSession(agent: .claude, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.agentPID != nil }
        XCTAssertEqual(tab.agentPID, 4242)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(identity.asked.isEmpty)
    }

    /// A new tab whose process holds a conversation it may not take (another
    /// agent's id on this host) stays new and keeps watching: a later
    /// conversation of its own is adopted.
    func testANewTabThatWasRefusedKeepsWatching() async {
        let a = ProcessIdentity.session(id: id, locator: locator(id), createdAt: Date(), started: started)
        let b = ProcessIdentity.session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started)
        let identity = ScriptedIdentity([a, a, b])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [String] = []
        model.openedHandler = { open in
            opens.append(open.id)
            return open.id == self.id ? .refused(.agent(.claude)) : .joined
        }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.cleared }
        XCTAssertEqual(tab.sessionID, cleared)
        XCTAssertFalse(tab.isProvisional)
        XCTAssertEqual(opens, [id, cleared], "the refused one was asked about once")
    }

    func testAConversationOlderThanTheLaunchJoinsAsOpened() async {
        let locator = TranscriptLocator(localURL: URL(fileURLWithPath: "/s/conversations/\(id).db"))
        let identity = ScriptedIdentity([.session(id: id, locator: locator, createdAt: Date(timeIntervalSinceNow: -3600), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { opens.append($0); return .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID != nil }
        XCTAssertEqual(opens.first?.via, .opened, "an in-TUI resume loaded it; this launch did not create it")
    }

    func testAConversationWhoseCreationCantBeToldIsNotClaimedAsCreated() async {
        let locator = TranscriptLocator(localURL: URL(fileURLWithPath: "/s/conversations/\(id).db"))
        let identity = ScriptedIdentity([.session(id: id, locator: locator, createdAt: nil, started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { opens.append($0); return .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID != nil }
        XCTAssertEqual(opens.first?.via, .opened)
    }

    func testAJoinThatFailedToBeWrittenBindsNothingAndIsTriedAgain() async {
        let locator = TranscriptLocator(localURL: URL(fileURLWithPath: "/s/conversations/\(id).db"))
        let answer = ProcessIdentity.session(id: id, locator: locator, createdAt: Date(), started: started)
        let identity = ScriptedIdentity([answer, answer])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var attempts = 0
        model.openedHandler = { _ in
            attempts += 1
            return attempts == 1 ? .failed(CocoaError(.fileWriteUnknown)) : .joined
        }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID != nil }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(tab.sessionID, id)
        XCTAssertEqual(identity.asked.prefix(2).map(\.started), [nil, started], "the second ask is pinned to the first answer's process")
    }

    func testAnEndedProcessStopsTheAskingAndNoPidMeansNoAsking() async {
        let identity = ScriptedIdentity([.none(started: started), .ended])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { identity.asked.count >= 2 }
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(identity.asked.count, 2)
        XCTAssertNil(tab.sessionID)

        let silent = ScriptedIdentity([])
        let unreported = self.model(silent, events: [.directoryEstablished("/p")])
        _ = unreported.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(silent.asked.isEmpty, "no pid reported: nothing to ask about, the tab stays provisional")
    }

    // MARK: Following /clear (ADR-050)

    private let cleared = "7c1e0a52-93d4-4b8e-9f0a-2d6b1e5c8a31"

    private func locator(_ id: String) -> TranscriptLocator {
        TranscriptLocator(localURL: URL(fileURLWithPath: "/s/conversations/\(id).db"))
    }

    func testABoundTabFollowsTheConversationItsProcessLoadsAfterClear() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started),
                                         .session(id: id, locator: locator(id), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        var folders: [SessionKey: String] = [:]
        model.openedHandler = { opens.append($0); return .joined }
        model.launchDirectoryHandler = { folders[$0] = $1 }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.cleared }
        XCTAssertEqual(tab.sessionID, cleared, "the tab is the conversation its process has loaded now")
        XCTAssertEqual(opens.map(\.id), [id, cleared], "the new conversation is joined before the tab moves")
        XCTAssertEqual(opens.last?.via, .created)
        XCTAssertEqual(folders[SessionKey(id: cleared, host: .local)], "/p", "the launch's folder is the new row's too")
        XCTAssertEqual(tab.transcriptHint, locator(cleared), "the old conversation's file is not read for the new one")
        await settle { identity.answers.isEmpty && identity.asked.count >= 4 }
        XCTAssertEqual(identity.asked.count, 4, "asked until the process ended")
    }

    func testAResumedTabIsWatchedTooAndAnInTUIResumeJoinsAsOpened() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(timeIntervalSinceNow: -7200), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(timeIntervalSinceNow: -3600), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { opens.append($0); return .joined }
        XCTAssertTrue(model.resume(ResumeRequest(host: .local, agent: .antigravity, id: id, locator: nil,
                                                 title: "t", launchDirectory: "/p")))
        let tab = try? XCTUnwrap(model.tabs.first { $0.sessionID == id })
        await settle { tab?.sessionID == self.cleared }
        XCTAssertEqual(tab?.sessionID, cleared)
        XCTAssertEqual(opens.filter { $0.id == id }.count, 1, "its own conversation is joined by the resume, not again by the watch")
        XCTAssertEqual(opens.last?.id, cleared)
        XCTAssertEqual(opens.last?.via, .opened, "an older conversation was loaded, not created")
    }

    func testAConversationNothingWasAskedInIsNeitherAdoptedNorFollowedUntilSomethingIs() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started, begun: false),
                                         .session(id: id, locator: locator(id), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started, begun: false),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started, begun: false)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { opens.append($0); return .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { identity.asked.count >= 5 }
        XCTAssertEqual(tab.sessionID, id, "adopted once something was asked; a /clear with nothing asked yet is not followed")
        XCTAssertEqual(opens.map(\.id), [id], "no empty row is made for it")
        XCTAssertEqual(identity.asked[1].current, nil)
        XCTAssertEqual(identity.asked[2].current, id, "asks name the conversation the tab has, which is never read again")
    }

    func testADeclinedConversationIsAskedAboutAgainAfterTheProcessMovesAway() async {
        let a = ProcessIdentity.session(id: id, locator: locator(id), createdAt: Date(), started: started)
        let b = ProcessIdentity.session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started)
        let identity = ScriptedIdentity([a, b, b, a, b])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [String] = []
        // Refused at the 2nd ask, accepted at the 5th. Decided by the ask
        // count, not a flag the test flips after seeing the 4th: asks run
        // every 10ms, so the 5th could come (and be refused) first.
        model.openedHandler = { open in
            opens.append(open.id)
            return open.id == self.cleared && identity.asked.count < 5 ? .refused(.agent(.claude)) : .joined
        }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.cleared }
        XCTAssertEqual(tab.sessionID, cleared)
        XCTAssertEqual(opens, [id, cleared, cleared], "asked once while it stayed loaded, and again after it came back")
    }

    func testAnotherTabShowingTheConversationDeclinesIt() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [String] = []
        model.openedHandler = { opens.append($0.id); return .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.id }
        XCTAssertTrue(model.resume(ResumeRequest(host: .local, agent: .antigravity, id: cleared, locator: nil,
                                                 title: "other", launchDirectory: "/p")))
        let joinedBefore = opens.count
        XCTAssertEqual(model.follow(sessionID: cleared, for: tab.id, locator: locator(cleared), via: .opened), .declined)
        XCTAssertEqual(tab.sessionID, id, "two tabs never show one conversation")
        XCTAssertEqual(opens.count, joinedBefore, "nothing joined for it")
    }

    func testNothingMovesOnceQuittingStarts() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        model.openedHandler = { _ in .joined }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.id }
        model.prepareForQuit()
        XCTAssertNil(model.follow(sessionID: cleared, for: tab.id, locator: locator(cleared), via: .created))
        XCTAssertEqual(tab.sessionID, id, "the tab set is frozen once quitting starts")
    }

    func testARefusedConversationIsNotFollowedOrAskedAboutAgain() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var opens: [SessionOpen] = []
        model.openedHandler = { open in
            opens.append(open)
            return open.id == self.cleared ? .refused(.agent(.claude)) : .joined
        }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { identity.asked.count >= 4 }
        XCTAssertEqual(tab.sessionID, id, "another agent's id on this host: the tab stays where it was")
        XCTAssertEqual(opens.map(\.id), [id, cleared], "declined once, not joined again while it stays loaded")
    }

    func testAFailedWriteIsTriedAgainBeforeTheTabMoves() async {
        let identity = ScriptedIdentity([.session(id: id, locator: locator(id), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started),
                                         .session(id: cleared, locator: locator(cleared), createdAt: Date(), started: started)])
        let model = model(identity, events: [.directoryEstablished("/p"), .agentProcess(pid: 4242)])
        var attempts = 0
        model.openedHandler = { open in
            guard open.id == self.cleared else { return .joined }
            attempts += 1
            return attempts == 1 ? .failed(CocoaError(.fileWriteUnknown)) : .joined
        }
        let tab = model.newSession(agent: .antigravity, project: ProjectKey(host: .local, path: "/p"))
        await settle { tab.sessionID == self.cleared }
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(tab.sessionID, cleared)
    }
}
