import XCTest
@testable import TempleCore

/// What a restart would end (Mentes 339281ee): the shells under the agent
/// whose parent is not a shell, each named by what it runs. Agent helpers
/// that are not shells (caffeinate, MCP servers) are not commands.
final class BackgroundCommandsTests: XCTestCase {
    private func entry(_ pid: Int32, _ parent: Int32, _ args: String...) -> ProcessEntry {
        ProcessEntry(pid: pid, parent: parent, arguments: args)
    }

    func testShellsUnderTheAgentAreItsCommandsAndItsHelpersAreNot() {
        let table = [
            entry(100, 1, "/Users/u/.local/bin/claude"),
            entry(101, 100, "caffeinate", "-i", "-t", "300"),
            entry(102, 100, "node", "/opt/mcp/server.js"),
            entry(103, 100, "/bin/zsh", "-c", "source snapshot.sh && eval 'npm run dev'"),
            entry(104, 103, "npm", "run", "dev"),
            entry(105, 104, "node", "vite"),
            entry(106, 100, "-zsh", "-c", "wait"),
            entry(200, 1, "/bin/zsh"),
        ]
        XCTAssertEqual(BackgroundCommands.under(100, in: table), ["npm run dev", "wait"])
        XCTAssertEqual(BackgroundCommands.under(200, in: table), [])
    }

    /// Codex behind its npm launcher: the shells sit two levels down, and
    /// a shell's own subshell is not another command.
    func testShellsDeeperInTheTreeCountOnce() {
        let table = [
            entry(10, 1, "node", "/usr/lib/node_modules/@openai/codex/bin/codex.js"),
            entry(11, 10, "/usr/lib/node_modules/@openai/codex/vendor/codex"),
            entry(12, 11, "bash", "-lc", "cargo watch"),
            entry(13, 12, "bash", "-c", "inner"),
            entry(14, 13, "cargo", "watch", "-x", "test"),
        ]
        XCTAssertEqual(BackgroundCommands.under(10, in: table), ["cargo watch -x test"])
    }

    func testLongCommandsAreOneShortLine() {
        let long = String(repeating: "x", count: 200)
        let table = [entry(1, 0, "agent"), entry(2, 1, "sh", "-c", "loop"), entry(3, 2, "tool", long)]
        let line = BackgroundCommands.under(1, in: table)[0]
        XCTAssertEqual(line.count, 80)
        XCTAssertTrue(line.hasSuffix("…"))
    }

    func testTheNameComesFromArgvZero() {
        XCTAssertEqual(entry(1, 0, "-zsh").name, "zsh")
        XCTAssertEqual(entry(1, 0, "/bin/bash", "-c", "x").name, "bash")
        XCTAssertEqual(ProcessEntry(pid: 1, parent: 0, arguments: []).name, "")
    }
}
