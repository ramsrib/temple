import Foundation
import XCTest
@testable import TempleCore
@testable import TempleRemoteHost
import TempleTestSupport

/// A host's side of `wait` and `read` (docs/designs/agent-sessions.md):
/// the scripts run here with the local shell, as a host would run them.
final class RemoteConversationTests: XCTestCase {
    private let id = "502dbaf1-4ae5-4f7c-ab0f-53dfb69d6efd"

    private func human(_ text: String) -> String {
        #"{"type":"user","origin":{"kind":"human"},"message":{"role":"user","content":"\#(text)"}}"#
    }
    private let turnEnd = #"{"type":"system","subtype":"turn_duration"}"#

    private func jsonl(_ host: RemoteScriptsTests.StandIn, _ path: String, from: Int64, max: Int) async throws -> RemoteConversation.Answer? {
        let exec = LocalShellExec(path: nil, environment: host.environment)
        let output = try await exec.run(script: RemoteConversation.jsonlScript, args: [path, String(from), String(max)],
                                        deadline: 10)
        XCTAssertEqual(output.status, 0)
        return RemoteConversation.parseJSONL(output.data, agent: .claude)
    }

    func testTheJSONLScriptReadsWholeLinesFromWhereItIsAsked() async throws {
        let host = RemoteScriptsTests.StandIn()
        let first = human("first") + "\n"
        let second = human("second, with a \\n inside") + "\n"
        let body = first + second + turnEnd + "\n" + #"{"type":"system","subt"#
        let file = host.tree.write("t.jsonl", body).path
        let size = Int64(body.utf8.count)

        guard case .read(let all)? = try await jsonl(host, file, from: 0, max: 1 << 20) else { return XCTFail() }
        XCTAssertEqual(all.start, 0)
        XCTAssertEqual(all.end, size)
        XCTAssertEqual(all.events.map(\.kind), [.message, .message, .turnEnd], "the unfinished last line is not read")
        XCTAssertEqual(all.events.map(\.position), [0, Int64(first.utf8.count), Int64((first + second).utf8.count)])

        // From the start of the second line: it is kept.
        guard case .read(let tail)? = try await jsonl(host, file, from: Int64(first.utf8.count), max: 1 << 20) else {
            return XCTFail()
        }
        XCTAssertEqual(tail.events.map(\.text).first, "second, with a \n inside")
        XCTAssertEqual(tail.events.count, 2)

        // A window that begins mid-line skips to the next whole line.
        guard case .read(let window)? = try await jsonl(host, file, from: 0, max: Int(size) - 5) else { return XCTFail() }
        XCTAssertEqual(window.start, 5)
        XCTAssertEqual(window.events.first?.text, "second, with a \n inside")

        // Only the end: no events, and the end is the size (a send's mark).
        guard case .read(let end)? = try await jsonl(host, file, from: 0, max: 1) else { return XCTFail() }
        XCTAssertEqual(end.end, size)
        XCTAssertEqual(end.events, [])
    }

    func testAMissingTranscriptIsMissing() async throws {
        let host = RemoteScriptsTests.StandIn()
        let answer = try await jsonl(host, host.home + "/none.jsonl", from: 0, max: 100)
        XCTAssertEqual(answer, .missing)
    }

    func testTheAnswersAreStrict() {
        XCTAssertNil(RemoteConversation.parseJSONL(Data("conv\t10\t0\t0\nabc".utf8), agent: .claude), "no done")
        XCTAssertNil(RemoteConversation.parseJSONL(Data("conv\tx\t0\t0\n\ndone\n".utf8), agent: .claude))
        XCTAssertNil(RemoteConversation.parseJSONL(Data("hello\n".utf8), agent: .claude))
        XCTAssertEqual(RemoteConversation.parseJSONL(Data("unreadable\tno\n".utf8), agent: .claude), .unreadable("no"))
    }

    func testInteractiveConversationAndRefreshedLocateRecoverBeforeTheBreakerExpires() async throws {
        let box = RemoteSourceTests.Box()
        let path = box.claude(id, lines: [human("hello")])
        let exec = RemoteSourceTests.Watching(box.exec)
        let provider = RemoteSourceTests.Provider(exec)
        let source = RemoteSessionSource(host: RemoteSourceTests.host, provider: provider)
        let locator = TranscriptLocator(host: source.host, path: path)
        let background = LocateRequest(id: id, agent: .claude)
        let interactive = LocateRequest(id: id, agent: .claude, refresh: true)

        func tripBreaker() async {
            exec.broken = true
            for _ in 0..<3 { _ = try? await source.locate([background]) }
            exec.broken = false
            do {
                _ = try await source.locate([background])
                XCTFail("The background lookup should still be blocked")
            } catch let LocateError.transport(message) {
                XCTAssertTrue(message.contains("next try at"), message)
            } catch {
                XCTFail("Unexpected lookup failure: \(error)")
            }
        }

        await tripBreaker()
        let read = try await source.conversation(locator, agent: .claude, from: nil, maxBytes: 4096)
        XCTAssertEqual(read.events.map(\.text), ["hello"])
        await tripBreaker()
        let located = try await source.locate([interactive])
        XCTAssertEqual(located.candidates[id]?.first?.locator, locator)
    }

    // MARK: Antigravity

    func testAnOversizedAntigravityStepKeepsItsTextPrefix() async throws {
        let store = AntigravityRemoteTests.Store()
        let limit = ConversationFormat.textLimit
        let message = String(repeating: "x", count: limit * 3)
        try store.conversation(id, prompt: message, at: nil)
        let host = RemoteSourceTests.host
        let source = RemoteSessionSource(host: host, provider: RemoteSourceTests.Provider(store.exec))
        let locator = TranscriptLocator(host: host, path: store.database(id))

        let read = try await source.conversation(locator, agent: .antigravity, from: nil, maxBytes: limit)
        XCTAssertEqual(read.events.map(\.kind), [.message])
        XCTAssertEqual(read.events.first?.text, String(message.prefix(limit)) + "…")
    }

    func testAntigravityBudgetKeepsTheNewestContiguousRowsAndReportsTheirStart() async throws {
        let store = AntigravityRemoteTests.Store()
        try store.conversation(id, prompt: "older", at: nil)
        let large = AntigravityRemoteTests.Store.hex(AntigravityRemoteTests.Store.userStep(
            String(repeating: "x", count: 512), at: nil))
        let small = AntigravityRemoteTests.Store.hex(AntigravityRemoteTests.Store.userStep("newest", at: nil))
        try SQLiteFile.exec(store.database(id), [
            "INSERT INTO steps VALUES (2, 14, x'\(large)')",
            "INSERT INTO steps VALUES (3, 14, x'\(small)')",
            "INSERT INTO steps VALUES (4, 101, x'00')",
        ])
        let host = RemoteSourceTests.host
        let source = RemoteSessionSource(host: host, provider: RemoteSourceTests.Provider(store.exec),
                                         now: { Date() }, responseBudget: 256)
        let locator = TranscriptLocator(host: host, path: store.database(id))

        let read = try await source.conversation(locator, agent: .antigravity, from: nil, maxBytes: 4096)
        XCTAssertEqual(read.events.map(\.text), ["newest"])
        XCTAssertEqual(read.start, 3)
        XCTAssertEqual(read.end, 5)
    }

    func testAnAntigravityConversationsStepsAndStatus() async throws {
        let store = AntigravityRemoteTests.Store()
        try store.conversation(id, prompt: "Reply with ok", at: Date(timeIntervalSince1970: 1_795_553_744))
        let reply = AntigravityRemoteTests.Store.hex([0xa2, 0x01, 0x04, 0x0a, 0x02] + Array("ok".utf8))
        try SQLiteFile.exec(store.database(id), ["INSERT INTO steps VALUES (2, 15, x'\(reply)')",
                                                            "INSERT INTO steps VALUES (3, 101, x'00')"])
        try store.summary(id, title: "Ok", folder: "/home/u/app")
        let provider = RemoteSourceTests.Provider(store.exec, roots: [.antigravity: RemoteTranscriptRoot(.unset, base: nil)!])
        let source = RemoteSessionSource(host: HostID(rawValue: "box"), provider: provider)
        let located = try await source.locate([LocateRequest(id: id, agent: .antigravity)])
        let locator = try XCTUnwrap(located.candidates[id]?.first?.locator)

        // A summary without a status (an older agy): the read is whole, the turn unknown.
        let unknown = try await source.conversation(locator, agent: .antigravity, from: nil, maxBytes: 1 << 16)
        XCTAssertEqual(unknown.events.map(\.kind), [.message, .reply])
        XCTAssertEqual(unknown.events.map(\.text), ["Reply with ok", "ok"])
        XCTAssertEqual(unknown.end, 4, "one past the last step")
        XCTAssertNil(unknown.running)

        try SQLiteFile.exec(store.summaries, [
            "ALTER TABLE conversation_summaries ADD COLUMN status text NOT NULL DEFAULT ''",
            "UPDATE conversation_summaries SET status = 'CASCADE_RUN_STATUS_IDLE'",
        ])
        let tail = try await source.conversation(locator, agent: .antigravity, from: 2, maxBytes: 1 << 16)
        XCTAssertEqual(tail.events.map(\.text), ["ok"], "from the mark on")
        let idle = try await source.conversation(locator, agent: .antigravity, from: 1, maxBytes: 1 << 16)
        XCTAssertEqual(idle.running, false)
        let verdict = ConversationProgress.verdict(idle, agent: .antigravity, after: 1)
        XCTAssertTrue(verdict.stopped)
        XCTAssertEqual(verdict.replies.map(\.text), ["ok"])

        // A send's mark reads no steps, however long the conversation.
        let mark = try await source.conversation(locator, agent: .antigravity, from: nil, maxBytes: 1)
        XCTAssertEqual(mark.events, [])
        XCTAssertEqual(mark.end, 4)
    }
}
