import Foundation
import XCTest
import TempleLocalHost

/// `SuspendedAgent` against a real process on a real terminal (`script`
/// gives it one, with no shell above it, as a tab does). The stand-in does
/// what Claude Code does on ⌃Z: line mode, SIGTSTP to itself, and its UI
/// back on SIGCONT.
final class SuspendedAgentTests: XCTestCase {
    private var root: URL!
    private var process: Process?

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/temple-suspend-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        FileManager.default.createFile(atPath: root.appendingPathComponent("quit").path, contents: nil)
        process?.waitUntilExit()
        try FileManager.default.removeItem(at: root)
    }

    private func waitFor(_ name: String) throws -> String {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let text = try? String(contentsOf: root.appendingPathComponent(name), encoding: .utf8), text.hasSuffix("\n") {
                return text.trimmingCharacters(in: .newlines)
            }
            usleep(20_000)
        }
        throw NSError(domain: "SuspendedAgentTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(name) never appeared"])
    }

    func testAnAgentThatSuspendedItselfIsContinuedAndARunningOneIsLeftAlone() throws {
        let agent = """
        cd "$1"
        trap 'stty -icanon -echo; echo yes > resumed' CONT
        stty -icanon -echo
        echo $$ > running
        n=0
        while [ ! -e quit ] && [ $n -lt 600 ]; do
          if [ -e suspend ]; then rm suspend; stty icanon echo; kill -TSTP $$; echo yes > suspended; fi
          sleep 0.05; n=$((n+1))
        done
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
        process.arguments = ["-q", "/dev/null", "/bin/sh", "-c", agent, "agent", root.path]
        process.standardInput = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        self.process = process

        let pid = try XCTUnwrap(Int32(waitFor("running")))
        XCTAssertFalse(SuspendedAgent.resume(pid), "its UI is up: nothing to continue")

        FileManager.default.createFile(atPath: root.appendingPathComponent("suspend").path, contents: nil)
        // Written after the SIGTSTP: the system dropped the stop.
        _ = try waitFor("suspended")
        XCTAssertTrue(SuspendedAgent.resume(pid))
        _ = try waitFor("resumed")
        XCTAssertFalse(SuspendedAgent.resume(pid), "back in its UI")
    }

    func testAProcessThatIsGoneOrHasNoTerminalIsNotSignalled() throws {
        XCTAssertFalse(SuspendedAgent.resume(0))
        XCTAssertFalse(SuspendedAgent.resume(-1))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        XCTAssertFalse(SuspendedAgent.resume(process.processIdentifier))
    }
}
