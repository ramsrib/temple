import XCTest
@testable import TempleCore
@testable import TempleUI
@testable import TempleLocalHost
import TempleTestSupport

/// The command line for agents (docs/designs/agent-sessions.md): `new`
/// with a first message, handles, `send`, `wait` and `read`, each answered
/// from the tab and its transcript.
@MainActor
final class ControlAgentsTests: XCTestCase {
    private var root: URL!
    private var factory: FakeTerminalSurfaceFactory!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/temple-agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        factory = FakeTerminalSurfaceFactory()
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func model(_ source: FakeHostSource = FakeHostSource(host: .local)) throws -> AppModel {
        let hosts = HostRegistry(entries: [.init(source: source,
                                                 launcher: LocalHostLauncher(folderEvidence: { _ in .unknown }))])
        let app = AppModel(surfaceFactory: factory, database: try TempleDB.inMemory(),
                           settings: SettingsStore(defaults: Fixture.uniqueDefaults()), hostRegistry: hosts)
        app.start()
        return app
    }

    private func ask(_ app: AppModel, _ request: ControlRequest) async -> ControlResponse {
        await app.handleControl(request)
    }

    private func line(_ record: String) -> String { record + "\n" }
    private func human(_ id: String, _ text: String) -> String {
        #"{"type":"user","sessionId":"\#(id)","origin":{"kind":"human"},"message":{"role":"user","content":"\#(text)"}}"#
    }
    private func reply(_ id: String, _ text: String) -> String {
        #"{"type":"assistant","sessionId":"\#(id)","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"#
    }
    private func turnEnd(_ id: String) -> String { #"{"type":"system","sessionId":"\#(id)","subtype":"turn_duration"}"# }

    // MARK: new

    func testNewPutsThePromptOnTheAgentsCommandLineOnce() async throws {
        let app = try model()
        let answer = await ask(app, ControlRequest(.sessionsNew, directory: root.path, cli: .claude,
                                                   prompt: "-start with a dash"))
        let session = try XCTUnwrap(answer.session)
        let id = try XCTUnwrap(session.id)
        XCTAssertTrue(session.handle.hasPrefix("t-"))
        let argv = try XCTUnwrap(factory.created.last?.startedCommand?.agentArgv)
        XCTAssertEqual(Array(argv.suffix(4)), ["--session-id", id, "--", "-start with a dash"])
        let tab = try XCTUnwrap(app.controlTab(session.handle, host: nil))
        XCTAssertNil(tab.launchPrompt, "spent at the spawn: a restart resumes without it")
        XCTAssertEqual(tab.conversation.mark, 0, "its turn is awaited from the transcript's start")
        XCTAssertFalse(tab.startedNothing, "the session has a message")
    }

    func testAntigravityTakesThePromptAsItsOwnFlag() async throws {
        let app = try model()
        _ = await ask(app, ControlRequest(.sessionsNew, directory: root.path, cli: .antigravity, prompt: "hello"))
        let argv = try XCTUnwrap(factory.created.last?.startedCommand?.agentArgv)
        XCTAssertEqual(argv.last, "--prompt-interactive=hello")
        XCTAssertFalse(argv.contains("--"))
    }

    func testNewRefusesAPromptTooLong() async throws {
        let app = try model()
        let long = String(repeating: "x", count: AppModel.maxMessageBytes + 1)
        let answer = await ask(app, ControlRequest(.sessionsNew, directory: root.path, cli: .claude, prompt: long))
        XCTAssertEqual(answer.error?.reason, .tooLong)
        XCTAssertTrue(app.openSessions.tabs.filter { $0.kind == .session }.isEmpty, "nothing started")
    }

    func testBackgroundLeavesTheWindowWhereItWas() async throws {
        let app = try model()
        let first = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/first"))
        let answer = await ask(app, ControlRequest(.sessionsNew, directory: root.path, cli: .claude, prompt: "go",
                                                   background: true))
        XCTAssertTrue(app.openSessions.activeTab === first, "still on the tab it was on")
        let tab = try XCTUnwrap(app.controlTab(try XCTUnwrap(answer.session?.handle), host: nil))
        XCTAssertTrue(tab.hasSurface, "its agent started anyway")
        XCTAssertNotNil(factory.created.last?.startedCommand)
    }

    func testHandlesNameTheTabInEveryVerb() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        tab.activity = .idle
        let listAnswer = await ask(app, ControlRequest(.sessionsList))
        let listed = try XCTUnwrap(listAnswer.sessions)
        XCTAssertEqual(listed.map(\.handle), [tab.handle])
        let got = await ask(app, ControlRequest(.sessionsGet, id: tab.handle))
        XCTAssertEqual(got.session?.id, tab.sessionID)
        let missing = await ask(app, ControlRequest(.sessionsGet, id: "t-00000000-0000-0000-0000-000000000000"))
        XCTAssertEqual(missing.error?.code, .notFound)
        let closed = await ask(app, ControlRequest(.sessionsClose, id: tab.handle))
        XCTAssertNil(closed.error)
        XCTAssertNil(app.controlTab(tab.handle, host: nil))
    }

    func testASessionKeyHasTheHandleAndActivityKeys() throws {
        let session = ControlSession(id: "a", handle: "t-x", host: "", cli: .claude, project: "/p", title: "t",
                                     state: .running, focused: false, activity: .working)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(session)) as? [String: Any])
        XCTAssertEqual(object["handle"] as? String, "t-x")
        XCTAssertEqual(object["activity"] as? String, "working")
    }

    // MARK: send

    func testSendTypesTheCleanedMessage() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let answer = await ask(app, ControlRequest(.sessionsSend, id: tab.handle,
                                                   text: "one\r\ntwo\u{1B}[201~\u{9B}three\u{7F}\n\n"))
        XCTAssertEqual(answer.sent, true)
        XCTAssertEqual(answer.session?.activity, .working)
        XCTAssertEqual(factory.created.last?.typedMessages, ["one\ntwo[201~three"])
        XCTAssertEqual(tab.conversation.mark, 0, "no transcript yet: everything after it is the answer")
    }

    func testSendRefusesWhatCannotTakeAMessage() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, app: "claude-code"))
        try await settle { tab.programStatus != nil }
        let blocked = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "hi"))
        XCTAssertEqual(blocked.error?.reason, .blocked)
        surface.simulateExit(status: 1)
        try await settle { !tab.hasLiveProcess }
        let exited = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "hi"))
        XCTAssertEqual(exited.error?.reason, .exited)
        XCTAssertEqual(surface.typedMessages, [], "nothing typed")
        let empty = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "\u{1B}\n"))
        XCTAssertEqual(empty.error?.code, .invalid)
    }

    func testAQuestionBegunBeforeReturnStopsTheSend() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let surface = try XCTUnwrap(factory.created.last)
        surface.betweenPasteAndReturn = {
            surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, app: "claude-code"))
        }
        let answer = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "go"))
        XCTAssertEqual(answer.error?.reason, .blocked)
        XCTAssertEqual(surface.typedMessages, [], "no Return")
        XCTAssertNil(tab.conversation.mark, "nothing awaited: it was not sent")
    }

    func testTwoSendsBeforeTheTranscriptGrowsAreBothAwaited() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let transcript = line(human(id, "a")) + line(reply(id, "b")) + line(turnEnd(id))
        tab.transcriptHint = source.write("claude/\(id).jsonl", agent: .claude, data: Data(transcript.utf8))
        _ = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "one"))
        _ = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "two"))
        XCTAssertEqual(tab.conversation.mark, Int64(transcript.utf8.count))
        XCTAssertEqual(tab.conversation.expecting, 2, "the first one's turn does not answer the second")
    }

    func testAMessageNotYetInTheTranscriptStaysAwaited() {
        // A sent while a tool runs; the tool's record moves the end before
        // A is written; B sent then: both are awaited from A's mark.
        var tracking = SessionTab.ConversationTracking()
        tracking.sent(at: 100)
        tracking.sent(at: 150)
        XCTAssertEqual(tracking.mark, 100)
        XCTAssertEqual(tracking.expecting, 2)
        // Once A was seen, B is awaited from where the transcript ended.
        tracking.messageAt = 120
        tracking.sent(at: 300)
        XCTAssertEqual(tracking.mark, 300)
        XCTAssertEqual(tracking.expecting, 1)
        // A read pinned the last message after where B's own read ended:
        // B is awaited past it.
        tracking.messageAt = 320
        tracking.sent(at: 310)
        XCTAssertEqual(tracking.mark, 321)
    }

    func testAnAnsweredMessageThenAnAgentTurnIsWork() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let path = "claude/\(id).jsonl"
        var transcript = line(human(id, "a")) + line(reply(id, "b")) + line(turnEnd(id))
        tab.transcriptHint = source.write(path, agent: .claude, data: Data(transcript.utf8))
        _ = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "q"))
        transcript += line(human(id, "q")) + line(reply(id, "answer")) + line(turnEnd(id))
        _ = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let done = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5))
        XCTAssertEqual(done.reason, .stopped)
        // A background task's end wakes it into a turn of its own.
        transcript += #"{"type":"user","sessionId":"\#(id)","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification/>"}}"# + "\n"
        _ = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let got = await ask(app, ControlRequest(.sessionsGet, id: tab.handle))
        XCTAssertEqual(got.session?.activity, .working, "the answered message is not the agent's state now")
    }

    func testAWaitEndsWhenItsTabShowsAnotherSession() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        tab.conversation.sent(at: nil)
        let waiting = Task { await self.ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5)) }
        try await Task.sleep(for: .milliseconds(200))
        tab.sessionID = UUID().uuidString.lowercased()
        let answer = await waiting.value
        XCTAssertEqual(answer.reason, .closed, "the session it waited for is no longer in that tab")
    }

    func testReadOfATranscriptThatCannotBeReadIsNotEmpty() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let path = "claude/\(id).jsonl"
        tab.transcriptHint = source.write(path, agent: .claude, data: Data(line(human(id, "a")).utf8))
        source.setUnreadable(path)
        let refused = await ask(app, ControlRequest(.sessionsRead, id: tab.handle))
        XCTAssertEqual(refused.error?.reason, .transcriptUnavailable)
        let screen = await ask(app, ControlRequest(.sessionsRead, id: tab.handle, screen: true))
        XCTAssertNil(screen.error, "the screen is still shown")
        XCTAssertEqual(screen.messages, [])
        XCTAssertEqual(screen.truncated, true)
    }

    func testAnExpiredSendTypesNothing() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let commit = ControlCommit()
        _ = commit.expire()
        _ = await app.handleControl(ControlRequest(.sessionsSend, id: tab.handle, text: "hi"), commit: commit)
        XCTAssertEqual(factory.created.last?.typedMessages, [])
    }

    // MARK: wait and read

    func testWaitAnswersWhenTheTurnAfterTheMessageEnds() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let path = "claude/\(id).jsonl"
        var transcript = line(human(id, "earlier")) + line(reply(id, "old answer")) + line(turnEnd(id))
        tab.transcriptHint = source.write(path, agent: .claude, data: Data(transcript.utf8))

        let sent = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "next"))
        XCTAssertEqual(sent.sent, true)
        XCTAssertEqual(tab.conversation.mark, Int64(transcript.utf8.count))

        let early = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 0.6))
        XCTAssertEqual(early.reason, .timeout, "the old turn's end is not the answer")

        transcript += line(human(id, "next")) + line(reply(id, "new answer"))
        _ = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let running = await ask(app, ControlRequest(.sessionsGet, id: tab.handle))
        XCTAssertEqual(running.session?.activity, .working)

        let waiting = Task { await self.ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 10)) }
        try await Task.sleep(for: .milliseconds(300))
        transcript += line(turnEnd(id))
        _ = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let done = await waiting.value
        XCTAssertEqual(done.reason, .stopped)
        XCTAssertEqual(done.messages?.map(\.text), ["new answer"])
        XCTAssertEqual(done.session?.activity, .stopped)

        let listed = await ask(app, ControlRequest(.sessionsList)).sessions
        XCTAssertEqual(listed?.first?.activity, .stopped, "ls says what the last read found")

        let read = await ask(app, ControlRequest(.sessionsRead, id: id, limit: 3))
        XCTAssertEqual(read.messages?.map(\.text), ["old answer", "next", "new answer"])
        XCTAssertEqual(read.messages?.map(\.role), [.assistant, .user, .assistant])
        XCTAssertEqual(read.truncated, false)
    }

    func testAZeroTimeoutChecksOnce() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let transcript = line(human(id, "q")) + line(reply(id, "a")) + line(turnEnd(id))
        tab.transcriptHint = source.write("claude/\(id).jsonl", agent: .claude, data: Data(transcript.utf8))
        tab.conversation.sent(at: 0, text: "q")
        let answer = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 0))
        XCTAssertEqual(answer.reason, .stopped, "0 checks once, it doesn't skip the check")
        XCTAssertEqual(answer.messages?.map(\.text), ["a"])
    }

    func testABlockedReportThatClearsBySelfIsNoAnswer() async throws {
        // Antigravity, measured: "Sign in required" for the second it takes
        // to sign itself in at launch, then on with the prompt.
        let app = try model()
        app.openSessions.blockedSettle = .seconds(1)
        let tab = app.openSessions.newSession(agent: .antigravity, project: Fixture.key("/p"))
        let surface = try XCTUnwrap(factory.created.last)
        tab.conversation.mark = 0
        surface.simulateProgramStatus(.init(state: .blocked, kind: .auth, app: "antigravity"))
        try await settle { tab.programStatus != nil }
        let waiting = Task { await self.ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 2)) }
        try await Task.sleep(for: .milliseconds(300))
        surface.simulateProgramStatus(.init(state: .working, app: "antigravity"))
        let answer = await waiting.value
        XCTAssertEqual(answer.reason, .timeout)
    }

    func testWaitEndsWhenTheAgentAsksOrExitsOrTheTabCloses() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let surface = try XCTUnwrap(factory.created.last)
        app.openSessions.blockedSettle = .milliseconds(300)
        tab.conversation.mark = 0
        surface.simulateProgramStatus(.init(state: .blocked, kind: .question, app: "claude-code"))
        try await settle { tab.programStatus != nil }
        let blocked = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5))
        XCTAssertEqual(blocked.reason, .blocked)

        surface.simulateExit(status: 0)
        try await settle { !tab.hasLiveProcess }
        let exited = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5))
        XCTAssertEqual(exited.reason, .exited)

        let other = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        other.conversation.mark = 0
        let waiting = Task { await self.ask(app, ControlRequest(.sessionsWait, ids: [other.handle], timeout: 5)) }
        try await Task.sleep(for: .milliseconds(200))
        app.openSessions.closeTab(other.id)
        let closed = await waiting.value
        XCTAssertEqual(closed.reason, .closed)
        XCTAssertEqual(closed.session?.handle, other.handle)
    }

    func testANewSessionWithNothingToDoHasStopped() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let answer = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5))
        XCTAssertEqual(answer.reason, .stopped)
        XCTAssertEqual(answer.messages, [])
    }

    func testASlowReadHoldsUpNeitherTheOtherSessionNorTheDeadline() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let slow = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/slow"))
        let id = try XCTUnwrap(slow.sessionID)
        slow.transcriptHint = source.write("claude/\(id).jsonl", agent: .claude, data: Data(line(human(id, "go")).utf8))
        slow.conversation.sent(at: 0)
        let gate = FakeGate()
        source.readGate = gate
        defer { gate.open() }
        let started = Date()
        let alone = await ask(app, ControlRequest(.sessionsWait, ids: [slow.handle], timeout: 0.5))
        XCTAssertEqual(alone.reason, .timeout)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "the deadline does not wait for a read")
        let idle = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/idle"))
        let either = await ask(app, ControlRequest(.sessionsWait, ids: [slow.handle, idle.handle], timeout: 5))
        XCTAssertEqual(either.reason, .stopped)
        XCTAssertEqual(either.session?.handle, idle.handle)
    }

    func testATranscriptThatCannotBeReadIsNoAnswer() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let path = "claude/\(id).jsonl"
        tab.transcriptHint = source.write(path, agent: .claude,
                                          data: Data((line(human(id, "a")) + line(turnEnd(id))).utf8))
        source.setUnreadable(path)
        let waited = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 0.6))
        XCTAssertEqual(waited.reason, .timeout, "not a new session with nothing to do")
        let sent = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "next"))
        XCTAssertEqual(sent.error?.reason, .transcriptUnavailable)
        XCTAssertEqual(factory.created.last?.typedMessages, [], "nothing typed")
    }

    func testMessagesSentBeforeTheTranscriptAreAwaitedInTurn() async throws {
        let source = FakeHostSource(host: .local)
        let app = try model(source)
        let answer = await ask(app, ControlRequest(.sessionsNew, directory: root.path, cli: .claude, prompt: "first"))
        let handle = try XCTUnwrap(answer.session?.handle)
        let tab = try XCTUnwrap(app.controlTab(handle, host: nil))
        let sent = await ask(app, ControlRequest(.sessionsSend, id: handle, text: "second"))
        XCTAssertEqual(sent.sent, true)
        XCTAssertEqual(tab.conversation.mark, 0)
        XCTAssertEqual(tab.conversation.expecting, 2)
        let id = try XCTUnwrap(tab.sessionID)
        let path = "claude/\(id).jsonl"
        var transcript = line(human(id, "first")) + line(reply(id, "one")) + line(turnEnd(id))
        tab.transcriptHint = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let early = await ask(app, ControlRequest(.sessionsWait, ids: [handle], timeout: 0.6))
        XCTAssertEqual(early.reason, .timeout, "the first turn answers the first message only")
        transcript += line(human(id, "second")) + line(reply(id, "two")) + line(turnEnd(id))
        _ = source.write(path, agent: .claude, data: Data(transcript.utf8))
        let done = await ask(app, ControlRequest(.sessionsWait, ids: [handle], timeout: 5))
        XCTAssertEqual(done.reason, .stopped)
        XCTAssertEqual(done.messages?.map(\.text), ["two"])
    }

    func testAnErrorReportedAfterTheMessageEndsTheWait() async throws {
        let app = try model()
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let surface = try XCTUnwrap(factory.created.last)
        surface.simulateProgramStatus(.init(state: .error, kind: nil, app: "claude-code"))
        try await settle { tab.programStatus != nil }
        _ = await ask(app, ControlRequest(.sessionsSend, id: tab.handle, text: "go"))
        let before = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 0.6))
        XCTAssertEqual(before.reason, .timeout, "an error from before the message answers nothing")
        surface.simulateProgramStatus(.init(state: .error, kind: nil, app: "claude-code"))
        try await settle { (tab.programStatus?.at ?? .distantPast) > (tab.conversation.sentAt ?? .distantFuture) }
        let failed = await ask(app, ControlRequest(.sessionsWait, ids: [tab.handle], timeout: 5))
        XCTAssertEqual(failed.reason, .failed)
        XCTAssertEqual(failed.messages, [])
    }

    func testWaitNamesAnUnknownTab() async throws {
        let app = try model()
        let answer = await ask(app, ControlRequest(.sessionsWait, ids: ["t-nope"]))
        XCTAssertEqual(answer.error?.code, .notFound)
    }

    // MARK: Helpers

    private func settle(_ condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(3)
        while try !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
