import XCTest
import TempleCore
@testable import TempleRemoteHost

/// A run's processes on its host, as `ps` prints them on Linux and macOS.
final class ProcessListingTests: XCTestCase {
    func testTheHostsTableParses() {
        let answer = ProcessListing.parse("""
        pane 4100
            1     0 /sbin/init
         4100     1 claude --resume s1
         4200  4100 /bin/bash -c npm run dev
        """)
        XCTAssertEqual(answer, .listed(root: 4100, table: [
            ProcessEntry(pid: 1, parent: 0, arguments: ["/sbin/init"]),
            ProcessEntry(pid: 4100, parent: 1, arguments: ["claude", "--resume", "s1"]),
            ProcessEntry(pid: 4200, parent: 4100, arguments: ["/bin/bash", "-c", "npm", "run", "dev"]),
        ]))
    }

    func testAGonePaneAndAnUnreadableAnswer() {
        XCTAssertEqual(ProcessListing.parse("gone\n"), .gone)
        XCTAssertEqual(ProcessListing.parse(""), .failed("the host's answer was empty"))
        XCTAssertEqual(ProcessListing.parse("what\n"), .failed("the host's answer couldn't be read"))
    }

    /// The script itself, on this Mac's sh with a tmux stand-in.
    func testTheScriptFindsThePaneAndListsProcesses() async throws {
        let bin = FileManager.default.temporaryDirectory.appendingPathComponent("plist-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bin) }
        let tmux = bin.appendingPathComponent("tmux")
        try "#!/bin/sh\necho \(getpid())\n".write(to: tmux, atomically: true, encoding: .utf8)
        chmod(tmux.path, 0o755)
        let exec = LocalShellExec(path: bin.path + ":/usr/bin:/bin", environment: [:])
        guard case .listed(let root, let table) = await ProcessListing.run(session: "t1", socket: nil, using: exec) else {
            return XCTFail("expected a listing")
        }
        XCTAssertEqual(root, getpid())
        XCTAssertTrue(table.contains { $0.pid == getpid() })
    }
}
