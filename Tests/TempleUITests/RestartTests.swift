import XCTest
@testable import TempleUI
import TempleCore

/// Restart (Mentes 339281ee): the agent stops and the same session starts
/// again in the same tab, through the launch every open uses, so it gets
/// the environment a new tab would. It asks first when the agent is
/// working or has commands running.
@MainActor
final class RestartTests: XCTestCase {
    /// The agent's pid, as the launch reports it (`.agentProcess`); a fake
    /// surface's launch reports none, so the tests set it.
    private static let agentPID: Int32 = 4242

    private func open(_ factory: FakeTerminalSurfaceFactory, commands: [String]? = []) -> (OpenSessionsModel, SessionTab) {
        let model = Fixture.openModel(factory: factory)
        model.runningCommandsHere = { _ in commands }
        model.openSession(Fixture.session("a", project: "/p/a"))
        let tab = model.tabs[0]
        tab.activity = .idle
        tab.agentPID = Self.agentPID
        return (model, tab)
    }

    private func argv(_ surface: FakeTerminalSurface) -> [String] {
        surface.startedCommand?.argv ?? []
    }

    func testAnIdleAgentWithNothingRunningRestartsInPlaceAtOnce() throws {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory)
        XCTAssertTrue(model.canRestart(tab))
        let first = factory.created[0]

        model.requestRestart(tabID: tab.id)

        XCTAssertNil(model.pendingRestart)
        XCTAssertTrue(first.didRequestGracefulExit, "the agent was asked to end, as Close does")
        XCTAssertEqual(model.tabs.map(\.id), [tab.id], "the same tab, not a new one")
        XCTAssertEqual(factory.created.count, 2, "a new launch")
        XCTAssertTrue(tab.surface === factory.created[1])
        XCTAssertTrue(tab.hasLiveProcess)
        XCTAssertTrue(argv(factory.created[1]).joined(separator: " ").contains("a"), "the same session")
        XCTAssertEqual(first.releaseCount, 1, "the old terminal is let go")
        XCTAssertNil(tab.agentPID, "the old agent's pid went with its terminal")
    }

    /// A new session the person sent something to resumes what that
    /// started; one that sent nothing starts its new session again.
    func testARestartResumesOnceSomethingWasSent() throws {
        let factory = FakeTerminalSurfaceFactory()
        let model = Fixture.openModel(factory: factory)
        model.runningCommandsHere = { _ in [] }
        let tab = model.newSession(agent: .claude, project: ProjectKey(host: .local, path: "/p/new"))
        tab.activity = .idle
        tab.agentPID = Self.agentPID
        let id = try XCTUnwrap(tab.sessionID)
        XCTAssertFalse(tab.isResume)

        model.requestRestart(tabID: tab.id)
        XCTAssertFalse(tab.isResume, "nothing sent: the new session starts again")
        XCTAssertTrue(argv(factory.created[1]).contains(id))

        factory.created[1].simulateSubmitInput()
        tab.activity = .idle
        tab.agentPID = Self.agentPID
        model.requestRestart(tabID: tab.id)
        XCTAssertTrue(tab.isResume, "something sent: it resumes")
        XCTAssertTrue(argv(factory.created[2]).contains("--resume"), "\(argv(factory.created[2]))")
        XCTAssertTrue(argv(factory.created[2]).contains(id))
    }

    func testAWorkingAgentAsksFirst() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory)
        tab.activity = .running

        model.requestRestart(tabID: tab.id)

        XCTAssertEqual(model.pendingRestart?.tabID, tab.id)
        XCTAssertEqual(model.pendingRestart?.working, true)
        XCTAssertEqual(model.pendingRestart?.mayBeWorking, false)
        XCTAssertEqual(model.pendingRestart?.commands, .found([]))
        XCTAssertFalse(factory.created[0].didRequestGracefulExit)
        model.confirmRestart()
        XCTAssertNil(model.pendingRestart)
        XCTAssertEqual(factory.created.count, 2)
    }

    func testCommandsStillRunningAskFirstAndCancelLeavesItAlone() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory, commands: ["npm run dev"])

        model.requestRestart(tabID: tab.id)

        XCTAssertEqual(model.pendingRestart?.working, false)
        XCTAssertEqual(model.pendingRestart?.commands, .found(["npm run dev"]))
        model.cancelRestart()
        XCTAssertNil(model.pendingRestart)
        XCTAssertFalse(factory.created[0].didRequestGracefulExit)
        XCTAssertEqual(factory.created.count, 1)
    }

    /// Temple couldn't look (no pid from the launch, or an unreadable
    /// process table): it asks, and Restart isn't the default answer.
    func testUnknownCommandsAskFirst() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory)
        tab.agentPID = nil
        model.requestRestart(tabID: tab.id)
        XCTAssertEqual(model.pendingRestart?.commands, .unknown(reason: "its process isn't known"))
        XCTAssertFalse(RestartCopy.restartIsDefault(model.pendingRestart!.commands))
        model.cancelRestart()

        let (other, otherTab) = open(FakeTerminalSurfaceFactory(), commands: nil)
        other.requestRestart(tabID: otherTab.id)
        XCTAssertEqual(other.pendingRestart?.commands, .unknown(reason: "the process list couldn't be read"))
        XCTAssertEqual(factory.created.count, 1, "nothing restarted")
    }

    /// The question is about the agent that ran when it was asked: an
    /// answer after a new launch replaced it restarts nothing.
    func testAnAnswerAboutAReplacedLaunchRestartsNothing() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory, commands: ["npm run dev"])
        model.requestRestart(tabID: tab.id)
        XCTAssertNotNil(model.pendingRestart)
        factory.created[0].terminate()
        tab.dropSurface()
        model.ensureSurface(for: tab)
        XCTAssertEqual(factory.created.count, 2)
        XCTAssertTrue(model.canRestart(tab))

        model.confirmRestart()
        XCTAssertNil(model.pendingRestart)
        XCTAssertFalse(factory.created[1].didRequestGracefulExit)
        XCTAssertEqual(factory.created.count, 2)
    }

    /// A restart the running-sessions list asked for happens on the attach
    /// to that run, in time, once.
    func testARestartAskedFromTheListIsSpentOnItsAttach() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory)
        let later = Date().addingTimeInterval(60)
        model.restartOnAttach[tab.id] = .init(handle: "run-1", until: later)
        XCTAssertFalse(model.takeRestartOnAttach(tab, handle: "run-2"), "another run")
        XCTAssertFalse(model.takeRestartOnAttach(tab, handle: "run-1"), "spent by the first attach")
        model.restartOnAttach[tab.id] = .init(handle: "run-1", until: Date().addingTimeInterval(-1))
        XCTAssertFalse(model.takeRestartOnAttach(tab, handle: "run-1"), "too late")
        model.restartOnAttach[tab.id] = .init(handle: "run-1", until: later)
        XCTAssertTrue(model.takeRestartOnAttach(tab, handle: "run-1"))
        XCTAssertTrue(model.restartOnAttach.isEmpty)
    }

    /// A Codex session resumes on restart even with nothing sent from this
    /// tab: Codex named it itself, so there is a conversation to resume.
    func testAnAdoptedCodexSessionResumes() throws {
        let factory = FakeTerminalSurfaceFactory()
        let model = Fixture.openModel(factory: factory, reconciler: ImmediateReconciler(id: "codex-123"))
        model.runningCommandsHere = { _ in [] }
        let tab = model.newSession(agent: .codex, project: ProjectKey(host: .local, path: "/p/c"))
        XCTAssertEqual(tab.sessionID, "codex-123")
        tab.activity = .idle
        tab.agentPID = Self.agentPID
        XCTAssertTrue(model.canRestart(tab))
        model.requestRestart(tabID: tab.id)
        XCTAssertTrue(tab.isResume)
        XCTAssertTrue(argv(factory.created.last!).contains("codex-123"), "\(argv(factory.created.last!))")
    }

    /// A tab closed while its restart waits for the agent to end closes.
    func testClosingDuringARestartCloses() {
        let factory = FakeTerminalSurfaceFactory()
        factory.configure = { $0.behavior = .hung }
        let (model, tab) = open(factory)
        model.requestRestart(tabID: tab.id)
        XCTAssertFalse(model.canRestart(tab), "one restart at a time")
        model.closeTab(tab.id)
        factory.created[0].simulateExit()
        XCTAssertTrue(model.tabs.isEmpty)
        XCTAssertEqual(factory.created.count, 1)
    }

    func testATabWithNoAgentRunningOrNoIDCannotRestart() {
        let factory = FakeTerminalSurfaceFactory()
        let (model, tab) = open(factory)
        let codex = model.newSession(agent: .codex, project: ProjectKey(host: .local, path: "/p/c"))
        XCTAssertFalse(model.canRestart(codex), "a new Codex tab learns its id later")
        factory.created[0].terminate()
        XCTAssertFalse(model.canRestart(tab))
    }

    /// This Mac's process table, for real: a shell under the "agent"
    /// running `sleep` is one command.
    func testThisMacsProcessTreeFindsACommandUnderAnAgent() throws {
        let agent = Process()
        agent.executableURL = URL(fileURLWithPath: "/bin/sh")
        agent.arguments = ["-c", "/bin/sh -c 'sleep 30; true'; true"]
        try agent.run()
        defer { agent.terminate() }
        var commands: [String]? = []
        let deadline = Date().addingTimeInterval(5)
        while commands?.isEmpty != false, Date() < deadline {
            commands = LocalHostLauncher.runningCommands(under: agent.processIdentifier)
            if commands?.isEmpty != false { Thread.sleep(forTimeInterval: 0.05) }
        }
        XCTAssertEqual(commands, ["sleep 30"])
        XCTAssertEqual(LocalHostLauncher.runningCommands(under: Int32.max - 1), [], "no such process: nothing")
        XCTAssertNil(LocalHostLauncher.runningCommands(under: 0), "no pid: Temple couldn't look")
    }

    func testTheQuestionSaysWhatItEnds() {
        XCTAssertEqual(RestartCopy.menuItem(.claude), "Restart Claude Code")
        XCTAssertEqual(RestartCopy.title(.claude), "Restart Claude Code in this tab?")
        XCTAssertEqual(RestartCopy.message(.claude, working: true, commands: .found(["npm run dev", "gh run watch 1"]), host: .local),
                       "Claude Code is still working. Restarting cuts off what it is doing. "
                       + "Whatever it was in the middle of will be lost, and you will need to ask it again.\n\n"
                       + "Claude Code started 2 commands that are still running. Restarting may stop them too, depending on how they were started; "
                       + "the restarted session can't see the output of any that keep running, or stop them:\n• npm run dev\n• gh run watch 1\n\n"
                       + "Restarting stops Claude Code and starts the same session again in this tab, "
                       + "so it reads its saved login and settings afresh. Environment variables are not read again: a change in your shell profile doesn't reach it.")
        let many = (1...7).map { "job \($0)" }
        XCTAssertTrue(RestartCopy.message(.codex, working: false, commands: .found(many), host: .local)
            .contains("• job 5\nand 2 more"))
        let box = HostID(rawValue: "box")
        XCTAssertEqual(RestartCopy.message(.claude, working: false, commands: .unknown(reason: "Connection refused"), host: box),
                       "Temple couldn't check what Claude Code has running on box: Connection refused. "
                       + "Restarting needs to reach box too, so it may not work. If it can't, Claude Code may still be running on box. "
                       + "This tab will stay open, no longer connected to Claude Code, with a note that it couldn't be stopped.\n\n"
                       + "Restarting stops Claude Code on box and starts the same session again in this tab, "
                       + "with box's environment as it is now: a login token changed since it started is picked up, for one.")
        XCTAssertEqual(RestartCopy.message(.claude, working: false, commands: .unknown(reason: "the process list couldn't be read"),
                                           host: .local).components(separatedBy: "\n\n").first,
                       "Temple couldn't check whether Claude Code has commands running: the process list couldn't be read. "
                       + "Restarting may stop any commands Claude Code started, depending on how they were started.")
        XCTAssertEqual(RestartCopy.message(.claude, working: false, mayBeWorking: true, commands: .found([]), host: box)
                        .components(separatedBy: "\n\n").first,
                       "Claude Code may still be working: Temple connected to it a moment ago and can't tell yet. "
                       + "Restarting cuts off anything it is doing. "
                       + "Anything it was in the middle of will be lost, and you will need to ask it again.")
        XCTAssertFalse(RestartCopy.restartIsDefault(.unknown(reason: "x")))
        XCTAssertTrue(RestartCopy.restartIsDefault(.found(["sleep 1"])))
        XCTAssertFalse(RestartCopy.restartIsDefault(.found([]), mayBeWorking: true), "can't tell: Cancel is the default")
    }
}
