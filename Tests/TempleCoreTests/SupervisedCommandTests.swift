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
}
