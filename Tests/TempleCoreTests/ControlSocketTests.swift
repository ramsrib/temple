import XCTest
import Darwin
@testable import TempleCore

/// The command line's socket (ADR-034): one request, one answer, one
/// process serving a state directory, and nothing left behind or stolen.
final class ControlSocketTests: XCTestCase {
    private var directory: URL!
    private var socket: URL { directory.appendingPathComponent("c.sock") }

    override func setUpWithError() throws {
        // `sun_path` is 104 bytes: keep the path short.
        directory = URL(fileURLWithPath: "/private/tmp/tc-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private struct StartFailed: Error { let failure: ControlServer.StartFailure }

    private func serve(deadline: TimeInterval = ControlServer.handlerDeadline,
                       _ answer: @escaping @Sendable (ControlRequest) async -> ControlResponse) throws -> ControlServer {
        switch ControlServer.start(at: socket, deadline: deadline, handler: { request, _ in await answer(request) }) {
        case .success(let server): return server
        case .failure(let failure): throw StartFailed(failure: failure)
        }
    }

    func testARequestGetsItsAnswer() throws {
        let server = try serve { request in
            ControlResponse(session: ControlSession(id: request.id, cli: .codex, project: "/p", title: request.term ?? "",
                                                    state: .running, focused: true))
        }
        defer { server.stop() }
        let response = try ControlClient.send(ControlRequest(.sessionsGet, id: "abc", term: "hello"), socket: socket, timeout: 5)
        XCTAssertEqual(response.session?.id, "abc")
        XCTAssertEqual(response.session?.title, "hello")
        var info = stat()
        XCTAssertEqual(lstat(socket.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600, "only this user may connect")
    }

    func testNothingListeningIsNotRunning() {
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 1)) {
            XCTAssertEqual($0 as? ControlClientError, .notRunning)
        }
    }

    /// The installed Temple and a dev build can share a state directory:
    /// the second never takes the first one's socket.
    func testASecondServerLeavesTheFirstAlone() throws {
        let first = try serve { _ in ControlResponse(projects: []) }
        defer { first.stop() }
        guard case .failure(.alreadyServed) = ControlServer.start(at: socket, handler: { _, _ in ControlResponse() }) else {
            return XCTFail("a second server must not listen")
        }
        XCTAssertNotNil(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5).projects)
    }

    /// A Temple that crashed leaves its socket file; the next one replaces it.
    func testAStaleSocketIsReplaced() throws {
        let stale = try XCTUnwrap(ControlSocket.address(socket.path))
        let fd = ControlSocket.newSocket()
        var address = stale
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        XCTAssertEqual(bound, 0)
        close(fd)  // gone without unlinking: nothing answers
        XCTAssertTrue(FileManager.default.fileExists(atPath: socket.path))
        let server = try serve { _ in ControlResponse(projects: []) }
        defer { server.stop() }
        XCTAssertNotNil(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5).projects)
    }

    func testSomethingElseAtThePathIsNeverRemoved() throws {
        try Data("keep".utf8).write(to: socket)
        guard case .failure(.failed) = ControlServer.start(at: socket, handler: { _, _ in ControlResponse() }) else {
            return XCTFail("a regular file is not a stale socket")
        }
        XCTAssertEqual(try Data(contentsOf: socket), Data("keep".utf8))
    }

    /// Ownership is the lock, not whether a connect works: with the socket
    /// file gone (or a full accept queue), the holder is still the owner.
    func testTheLockDecidesWhoServesNotAConnect() throws {
        let first = try serve { _ in ControlResponse() }
        unlink(socket.path)
        guard case .failure(.alreadyServed) = ControlServer.start(at: socket, handler: { _, _ in ControlResponse() }) else {
            return XCTFail("the lock is held: nobody else may take the socket")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path), "and nobody else made one")
        first.stop()
        let next = try serve { _ in ControlResponse(projects: []) }
        defer { next.stop() }
        XCTAssertNotNil(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5).projects)
    }

    func testEveryStopReturnsOnlyOnceCleanupIsDone() throws {
        let server = try serve { _ in ControlResponse() }
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            server.stop()
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.socket.path))
        }
        guard case .success(let next) = ControlServer.start(at: socket, handler: { _, _ in ControlResponse() }) else {
            return XCTFail("ownership was released")
        }
        next.stop()
    }

    func testStoppingRemovesTheSocketAndAnswersNothingMore() throws {
        let server = try serve { _ in ControlResponse() }
        server.stop()
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socket.path))
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 1)) {
            XCTAssertEqual($0 as? ControlClientError, .notRunning)
        }
    }

    /// An agent Temple launches must not inherit the socket.
    func testSocketsAreCloseOnExec() {
        let fd = ControlSocket.newSocket()
        defer { close(fd) }
        XCTAssertGreaterThanOrEqual(fd, 0)
        let flags = fcntl(fd, F_GETFD)
        XCTAssertGreaterThanOrEqual(flags, 0)
        XCTAssertNotEqual(flags & FD_CLOEXEC, 0)
    }

    func testAStalledRequestIsAnsweredAtItsDeadline() throws {
        let server = try serve(deadline: 0.2) { _ in
            try? await Task.sleep(for: .seconds(5))
            return ControlResponse(projects: [])
        }
        defer { server.stop() }
        let started = Date()
        let response = try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5)
        XCTAssertEqual(response.error?.code, .refused)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    /// A request that committed to a change is answered by its handler,
    /// however late; one whose deadline passed first may not commit.
    func testTheDeadlineAndACommitAreExclusive() throws {
        let late = ControlServer.start(at: socket, deadline: 0.2, handler: { _, commit in
            XCTAssertTrue(commit.commit())
            try? await Task.sleep(for: .seconds(0.6))
            return ControlResponse(projects: [])
        })
        guard case .success(let server) = late else { return XCTFail("\(late)") }
        XCTAssertNotNil(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5).projects,
                        "committed: the handler's answer, not a timeout")
        server.stop()

        let committed = Expectation()
        let expired = ControlServer.start(at: socket, deadline: 0.2, handler: { _, commit in
            try? await Task.sleep(for: .seconds(0.6))
            committed.value = commit.commit()
            return ControlResponse(projects: [])
        })
        guard case .success(let second) = expired else { return XCTFail("\(expired)") }
        defer { second.stop() }
        let answer = try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5)
        XCTAssertEqual(answer.error?.code, .refused)
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertEqual(committed.value, false, "too late to change anything")
    }

    private final class Expectation: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool?
        var value: Bool? {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    func testStoppingClosesARequestStillWaiting() throws {
        let server = try serve { _ in
            try? await Task.sleep(for: .seconds(5))
            return ControlResponse()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { server.stop() }
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 3)) {
            XCTAssertEqual($0 as? ControlClientError, .transport("Temple did not answer"))
        }
    }

    /// The other direction: an answer in another version is not read as ours.
    func testAnAnswerFromAnotherProtocolIsRefused() throws {
        let server = try serve { _ in
            var response = ControlResponse(projects: [])
            response.version = ControlProtocol.version + 1
            return response
        }
        defer { server.stop() }
        XCTAssertThrowsError(try ControlClient.send(ControlRequest(.projectsList), socket: socket, timeout: 5)) {
            guard case .mismatch(let message) = $0 as? ControlClientError else { return XCTFail("\($0)") }
            XCTAssertTrue(message.contains("command speaks protocol \(ControlProtocol.version) and Temple speaks \(ControlProtocol.version + 1)"), message)
            XCTAssertTrue(message.hasSuffix("Use the temple command that ships with this Temple."), message)
        }
    }

    /// abra 0.3.1 asks `sessions.focused` in protocol 5; it is unchanged
    /// since, so it is answered rather than refused.
    func testAVersionFiveFocusedRequestIsAnswered() throws {
        let server = try serve { request in
            XCTAssertEqual(request.command, .sessionsFocused)
            return ControlResponse()
        }
        defer { server.stop() }
        var request = ControlRequest(.sessionsFocused)
        request.version = 5
        let response = try ControlClient.send(request, socket: socket, timeout: 5)
        XCTAssertNil(response.error)
    }

    /// Protocol 6: sessions carry a handle and an activity, refusals a
    /// reason, and `wait`, `read` and `send` exist; a command that speaks 5
    /// is refused, not handed a reply it fails on.
    func testProtocolSixRefusesAVersionFiveCommand() throws {
        XCTAssertEqual(ControlProtocol.version, 6)
        let server = try serve { _ in XCTFail("a version-5 request must not reach the handler"); return ControlResponse() }
        defer { server.stop() }
        var request = ControlRequest(.sessionsList)
        request.version = 5
        let response = try ControlClient.send(request, socket: socket, timeout: 5)
        XCTAssertEqual(response.error?.code, .invalid)
        XCTAssertTrue(response.error?.message.contains("speaks protocol 5 and Temple speaks 6") == true,
                      response.error?.message ?? "")
    }

    /// Every key and value on the socket is snake_case, and dates are ISO
    /// 8601, as `--json` prints them: abra reads the socket directly.
    func testTheWireIsSnakeCase() throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let session = ControlSession(id: "s1", handle: "t-1", host: "", cli: .claude, project: "/p", title: "t",
                                     state: .exited, focused: true, activity: .exited, resumeCommand: ["claude", "--resume", "s1"], transcript: "/t.jsonl",
                                     exitStatus: 0, lastMessageAt: "2027-01-15T08:00:00Z",
                                     lastNotification: .init(title: "n", body: "b", at: at),
                                     programStatus: .init(state: "idle", at: at))
        let response = ControlResponse(session: session, screenLines: ["a"])
        let data = try ControlProtocol.encoder().encode(response)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["version", "session", "screen_lines"])
        let fields = try XCTUnwrap(object["session"] as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["id", "handle", "host", "cli", "project", "title", "state", "activity",
                                          "focused", "resume_command", "transcript", "exit_status", "last_message_at",
                                          "last_notification", "program_status"])
        XCTAssertEqual((fields["last_notification"] as? [String: Any])?["at"] as? String, "2027-01-15T08:00:00Z")
        XCTAssertEqual(try ControlProtocol.decoder().decode(ControlResponse.self, from: data), response)

        let failure = try ControlProtocol.encoder().encode(ControlResponse.failure(.notFound, "none"))
        let error = try XCTUnwrap((JSONSerialization.jsonObject(with: failure) as? [String: Any])?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "not_found")
        let refused = try ControlProtocol.encoder().encode(ControlResponse.failure(.refused, "no", reason: .notConnected))
        let reason = try XCTUnwrap((JSONSerialization.jsonObject(with: refused) as? [String: Any])?["error"] as? [String: Any])
        XCTAssertEqual(Set(reason.keys), ["code", "message", "reason"])
        XCTAssertEqual(reason["reason"] as? String, "not_connected")
        let opening = try ControlProtocol.encoder().encode(ControlResponse.failure(.refused, "still opening", reason: .opening))
        let openingError = try XCTUnwrap((JSONSerialization.jsonObject(with: opening) as? [String: Any])?["error"] as? [String: Any])
        XCTAssertEqual(openingError["reason"] as? String, "opening")

        let waited = ControlResponse(session: session, reason: .stopped,
                                     messages: [ControlMessage(role: .assistant, text: "done", at: at)])
        let waitObject = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(waited))
                                       as? [String: Any])
        XCTAssertEqual(Set(waitObject.keys), ["version", "session", "reason", "messages"])
        let message = try XCTUnwrap((waitObject["messages"] as? [[String: Any]])?.first)
        XCTAssertEqual(Set(message.keys), ["role", "text", "at"])
        XCTAssertEqual(message["role"] as? String, "assistant")

        let send = ControlRequest(.sessionsSend, id: "t-1", text: "hi")
        let sendObject = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(send))
                                       as? [String: Any])
        XCTAssertEqual(sendObject["command"] as? String, "sessions.send")
        XCTAssertEqual(Set(sendObject.keys), ["version", "command", "id", "text"])

        let request = ControlRequest(.sessionsFocused, screen: true)
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(request)) as? [String: Any])
        XCTAssertEqual(sent["command"] as? String, "sessions.focused")
        XCTAssertEqual(sent["screen"] as? Bool, true)
        let read = try ControlProtocol.decoder().decode(
            ControlRequest.self, from: Data(#"{"version":6,"command":"sessions.focused","screen":true}"#.utf8))
        XCTAssertEqual(read, request)
    }

    func testAnotherProtocolIsRefusedNotGuessedAt() throws {
        let server = try serve { _ in XCTFail("another version must not reach the handler"); return ControlResponse() }
        defer { server.stop() }
        for version in [ControlProtocol.version + 1, ControlProtocol.version - 1] {
            var request = ControlRequest(.projectsList)
            request.version = version
            let response = try ControlClient.send(request, socket: socket, timeout: 5)
            XCTAssertEqual(response.error?.code, .invalid)
        }
    }

    /// A pending Codex session has no id yet, and says so.
    func testAPendingSessionEncodesANullID() throws {
        let pending = ControlSession(id: nil, cli: .codex, project: "/p", title: "New Codex session", state: .running,
                                     focused: false)
        let json = String(decoding: try ControlProtocol.encoder().encode(pending), as: UTF8.self)
        XCTAssertTrue(json.contains("\"id\":null"), json)
        XCTAssertEqual(try ControlProtocol.decoder().decode(ControlSession.self, from: Data(json.utf8)), pending)
    }

    func testFoldersCompareResolved() throws {
        XCTAssertTrue(ControlPaths.sameFolder("/tmp", "/private/tmp"))
        XCTAssertEqual(ControlPaths.canonical("x/../y", relativeTo: "/a"), "/a/y")
        XCTAssertEqual(ControlPaths.canonical(".", relativeTo: directory.path), directory.path)
    }

    /// A client waiting `answerWindow` outlasts every answer a server running
    /// on time gives: the deadline's, the committed grace's, and the write.
    func testTheAnswerWindowCoversEveryTimerTheServerRuns() {
        XCTAssertGreaterThan(ControlServer.answerWindow,
                             ControlServer.handlerDeadline + ControlServer.committedGrace + ControlServer.transferDeadline)
    }
}
