import XCTest
@testable import TempleCore

/// The unattended runner (ADR-047 review): it always comes back, promptly,
/// and leaves nothing behind.
final class SupervisedCommandTests: XCTestCase {
    private func sh(_ script: String, timeout: TimeInterval = 10, limit: Int = 64 * 1024,
                    stop: @escaping () -> Bool = { false }) throws -> (SupervisedCommand.Result, TimeInterval) {
        let started = Date()
        let result = try SupervisedCommand.run("/bin/sh", ["-c", script], timeout: timeout, limit: limit, stop: stop)
        return (result, Date().timeIntervalSince(started))
    }

    func testOutputAndStatus() throws {
        let (result, _) = try sh("echo out; echo err >&2; exit 4")
        XCTAssertEqual(result.status, 4)
        XCTAssertTrue(result.output.contains("out") && result.output.contains("err"))
        XCTAssertFalse(result.timedOut || result.stopped || result.truncated)
    }

    /// Closed its output, ignores SIGTERM, keeps running: the old teardown
    /// waited on the reader's signal, skipped SIGKILL and hung.
    func testATermIgnoringProcessWithClosedOutputIsKilled() throws {
        let (result, took) = try sh("trap '' TERM; exec >&- 2>&-; while :; do sleep 0.1; done", timeout: 0.5)
        XCTAssertTrue(result.timedOut)
        XCTAssertNil(result.status)
        XCTAssertLessThan(took, 4)
    }

    func testTheOutputCapStopsItAtOnce() throws {
        let (result, took) = try sh("trap '' TERM; yes", timeout: 10, limit: 4096)
        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.output.utf8.count, 4096)
        XCTAssertLessThan(took, 4)
    }

    func testStopEndsItAtOnce() throws {
        let flag = FileManager.default.temporaryDirectory.appendingPathComponent("stop-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: flag) }
        let (result, took) = try sh("sleep 0.2; : > '\(flag.path)'; sleep 30",
                                    stop: { FileManager.default.fileExists(atPath: flag.path) })
        XCTAssertTrue(result.stopped)
        XCTAssertNil(result.status)
        XCTAssertLessThan(took, 4)
    }

    /// A helper holding the pipe: the answer comes promptly, and no
    /// descriptor stays open on this side however long the helper lives.
    func testAHelperHoldingThePipeLeavesNothingOpen() throws {
        func openDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let before = openDescriptors()
        for _ in 0..<5 {
            let (result, took) = try sh("echo answer; (sleep 30) & exit 0")
            XCTAssertEqual(result.status, 0)
            XCTAssertTrue(result.output.contains("answer"))
            XCTAssertLessThan(took, 3)
        }
        XCTAssertLessThanOrEqual(openDescriptors(), before + 1, "a descriptor per run was left open")
    }

    // MARK: A conversation over stdin

    /// Without `answered`, the input is written and stdin closed at once.
    func testInputIsWrittenAndClosed() throws {
        let result = try SupervisedCommand.run("/bin/cat", [], timeout: 5, input: Data("one\ntwo\n".utf8))
        XCTAssertEqual(result.output, "one\ntwo\n")
        XCTAssertEqual(result.status, 0)
        XCTAssertFalse(result.answered)
    }

    /// Exits on end of input before answering, as `codex app-server` does:
    /// stdin stays open until the answer is in, then closes, and the command
    /// ends by itself well inside the timeout.
    func testStdinStaysOpenUntilAnswered() throws {
        let script = "read line; sleep 0.3; echo \"got:$line\"; while read rest; do :; done; exit 0"
        let started = Date()
        let result = try SupervisedCommand.run("/bin/sh", ["-c", script], timeout: 10, input: Data("ask\n".utf8),
                                               answered: { String(decoding: $0, as: UTF8.self).contains("got:ask\n") })
        XCTAssertTrue(result.answered)
        XCTAssertEqual(result.status, 0, "it saw its input end and exited by itself")
        XCTAssertFalse(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    /// Answered, then ignores the end of its input: torn down after the
    /// grace, and still reported as answered, not timed out.
    func testAnAnsweredCommandThatStaysIsEnded() throws {
        let started = Date()
        let result = try SupervisedCommand.run("/bin/sh", ["-c", "echo done; exec sleep 30"], timeout: 20,
                                               input: Data("x\n".utf8), answered: { !$0.isEmpty }, closeGrace: 0.3)
        XCTAssertTrue(result.answered)
        XCTAssertFalse(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    func testANeverAnsweredConversationTimesOut() throws {
        let result = try SupervisedCommand.run("/bin/sh", ["-c", "while read l; do :; done"], timeout: 0.5,
                                               input: Data("x\n".utf8), answered: { _ in false })
        XCTAssertTrue(result.timedOut)
        XCTAssertFalse(result.answered)
    }

    /// More than a pipe holds, to a command that starts reading late: all
    /// of it arrives, fed from the supervised loop.
    func testASlowReaderGetsAllItsInput() throws {
        let big = Data(repeating: UInt8(ascii: "a"), count: 300 * 1024)
        let result = try SupervisedCommand.run("/bin/sh", ["-c", "sleep 0.3; wc -c"], timeout: 10, input: big)
        XCTAssertEqual(result.output.trimmingCharacters(in: .whitespacesAndNewlines), "\(300 * 1024)")
    }

    /// A command that never reads: the deadline still holds.
    func testANonReaderCannotHoldTheRunner() throws {
        let big = Data(repeating: UInt8(ascii: "a"), count: 300 * 1024)
        let started = Date()
        let result = try SupervisedCommand.run("/bin/sh", ["-c", "exec sleep 30"], timeout: 0.5, input: big)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 4)
    }

    /// Exits without reading: writing to it must not raise SIGPIPE here.
    func testACommandThatReadsNothingDoesNotTakeUsDown() throws {
        let big = Data(repeating: UInt8(ascii: "a"), count: 256 * 1024)
        let result = try SupervisedCommand.run("/usr/bin/true", [], timeout: 5, input: big)
        XCTAssertEqual(result.status, 0)
    }
}
