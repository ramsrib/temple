import Foundation
import XCTest
import TempleCore
@testable import TempleLocalHost

/// Whether a session is already running where it is about to be opened
/// (ADR-069): the judgement, from facts as this Mac and a host give them.
final class RunningCheckTests: XCTestCase {
    private let id = "a9ae6380-1111-4222-8333-444455556666"
    private let other = "b97f70a6-1111-4222-8333-444455556666"

    private func entry(_ pid: Int32, _ parent: Int32, _ line: String) -> ProcessEntry {
        ProcessEntry(pid: pid, parent: parent, arguments: line.split(separator: " ").map(String.init))
    }

    private func check(_ agent: Agent, _ table: [ProcessEntry], claimed: [Int32: String?] = [:], holders: Set<Int32> = [],
                       elsewhere: Set<Int32> = [], unread: [String] = [], own: RunningFacts.Own? = nil) -> RunningCheck {
        RunningFacts(table: table, claimed: claimed, holders: holders, elsewhere: elsewhere, unread: unread)
            .check(agent: agent, sessionID: id, own: own)
    }

    // MARK: Claude Code

    func testAResumedClaudeIsFoundAndPlaced() {
        let claude = "/Users/me/.local/bin/claude --dangerously-skip-permissions --resume \(id)"
        let places: [(String, RunningPlace)] = [
            ("/Applications/Temple.app/Contents/MacOS/Temple", .temple),
            ("/Applications/Ghostty.app/Contents/MacOS/ghostty", .app("Ghostty")),
            ("/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper", .app("Visual Studio Code")),
            ("tmux -L temple -f /dev/null new-session -s temple-abc", .temple),
            ("tmux: server (/tmp/tmux-1000/temple)", .temple),
            ("tmux new -s work", .tmux),
            ("sshd: me@pts/0", .ssh),
            ("/usr/lib/systemd/systemd --user", .unnamed),
        ]
        for (parent, place) in places {
            let table = [entry(1, 0, "/sbin/launchd"), entry(10, 1, parent), entry(11, 10, "-zsh"), entry(12, 11, claude)]
            XCTAssertEqual(check(.claude, table), .running(place), parent)
        }
    }

    /// Its own word follows `/clear` and `/resume`; its command line doesn't.
    func testClaudesOwnWordBeatsItsCommandLine() {
        let moved = [entry(12, 1, "claude --resume \(id)")]
        XCTAssertEqual(check(.claude, moved, claimed: [12: .some(other)]), .notSeen)
        let arrived = [entry(12, 1, "claude --session-id \(other)")]
        XCTAssertEqual(check(.claude, arrived, claimed: [12: .some(id.uppercased())]), .running(.unnamed))
        // A file its process left behind, its pid now another program's.
        XCTAssertEqual(check(.claude, [entry(12, 1, "/usr/bin/vim notes")], claimed: [12: .some(id)]), .notSeen)
        XCTAssertEqual(check(.claude, [entry(13, 1, "claude")], claimed: [12: .some(id)]), .notSeen)
    }

    func testAClaudeThatCannotBeAskedIsUnknown() {
        let table = [entry(12, 1, "claude")]
        guard case .unknown = check(.claude, table, claimed: [12: nil]) else { return XCTFail("not absence") }
        XCTAssertEqual(check(.claude, table, unread: ["sessions can't be read"]), .unknown(reason: "sessions can't be read"))
        // Found is found, whatever else couldn't be read.
        XCTAssertEqual(check(.claude, [entry(12, 1, "claude --resume \(id)")], unread: ["x"]), .running(.unnamed))
    }

    /// A command line that only mentions the session runs nothing.
    func testOnlyTheAgentItselfCounts() {
        let table = [entry(5, 1, "tmux new-session claude --resume \(id)"), entry(6, 1, "ssh mac-work claude --resume \(id)"),
                     entry(7, 1, "grep -r \(id) /Users/me/.claude"), entry(8, 1, "codex resume \(id)")]
        XCTAssertEqual(check(.claude, table), .notSeen)
    }

    // MARK: Codex and Antigravity

    func testCodexIsFoundByItsOpenRolloutOrItsCommandLine() {
        XCTAssertEqual(check(.codex, [entry(9, 1, "node /opt/homebrew/bin/codex resume \(id)")]), .running(.unnamed))
        XCTAssertEqual(check(.codex, [entry(9, 5, "codex")], holders: [9]), .running(.unnamed))
        XCTAssertEqual(check(.codex, [entry(9, 5, "codex resume \(id)")], elsewhere: [9]), .notSeen, "/new left it")
        let desktop = [entry(4, 1, "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"),
                       entry(9, 4, "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex app-server")]
        XCTAssertEqual(check(.codex, desktop, holders: [9]), .running(.app("ChatGPT")))
        // The shared background server is what a new `codex resume` joins.
        XCTAssertEqual(check(.codex, [entry(9, 1, "codex app-server --listen unix://")], holders: [9]), .notSeen)
    }

    func testAntigravityIsFoundByItsLock() {
        XCTAssertEqual(check(.antigravity, [entry(9, 5, "/Users/me/.local/bin/agy")], holders: [9]), .running(.unnamed))
        XCTAssertEqual(check(.antigravity, [entry(9, 5, "agy --conversation=\(id)")]), .running(.unnamed))
    }

    func testAFilesNameGivesItsSession() {
        XCTAssertEqual(SessionFileName.sessionID(.codex, path: "/h/.codex/sessions/2026/12/20/rollout-2026-12-20T10-00-00-\(id).jsonl"), id)
        XCTAssertEqual(SessionFileName.sessionID(.codex, path: "/h/rollout-2026-12-20T10-00-00-\(id)_\(other).jsonl"), id)
        XCTAssertEqual(SessionFileName.sessionID(.antigravity, path: "/h/.gemini/antigravity-cli/presence/\(id).lock"), id)
        XCTAssertNil(SessionFileName.sessionID(.antigravity, path: "/h/other/\(id).lock"))
        XCTAssertNil(SessionFileName.sessionID(.codex, path: "/h/.codex/history.jsonl"))
    }

    // MARK: This Temple's own

    func testOnlyWhatRunsInAnOpenTabOfThisTempleCounts() {
        let own = RunningFacts.Own(app: 10, tabs: [20])
        let app = entry(10, 1, "/Applications/Temple.app/Contents/MacOS/Temple")
        // A tab closed a moment ago, its agent on its way out.
        XCTAssertEqual(check(.claude, [app, entry(21, 10, "claude --resume \(id)")], claimed: [21: .some(id)], own: own), .notSeen)
        // A tab that started on this session and has left it.
        XCTAssertEqual(check(.claude, [app, entry(20, 10, "claude --resume \(id)")], own: own), .notSeen)
        // A tab whose agent went into it (`/resume` typed there).
        XCTAssertEqual(check(.claude, [app, entry(20, 10, "claude")], claimed: [20: .some(id)], own: own), .running(.ownTab))
    }

    // MARK: Read from this Mac

    func testClaudesFilesAreReadAndAnUnreadableFolderIsNotEmpty() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("running-\(UUID().uuidString)")
        let sessions = root.appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        defer { chmod(sessions.path, 0o700); try? FileManager.default.removeItem(at: root) }
        try Data(#"{"pid":12,"sessionId":"\#(id)","cwd":"/p"}"#.utf8).write(to: sessions.appendingPathComponent("12.json"))
        try Data(#"{"pid":13,"#.utf8).write(to: sessions.appendingPathComponent("13.json"))
        try Data("k".utf8).write(to: sessions.appendingPathComponent("12.abc.key"))
        XCTAssertEqual(try LocalRunningCheck.claims(in: sessions).get(), [12: .some(id), 13: nil])
        XCTAssertEqual(try LocalRunningCheck.claims(in: root.appendingPathComponent("none")).get(), [:])
        chmod(sessions.path, 0)
        XCTAssertThrowsError(try LocalRunningCheck.claims(in: sessions).get())
    }

    /// Real processes: one that names the session, and one that holds its
    /// file, seen as another Temple's look would see them (`app` not ours).
    func testRealProcessesAreSeen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("running-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func agent(_ name: String, _ script: String, _ arguments: [String] = []) throws -> Process {
            let program = root.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(at: program, withDestinationURL: URL(fileURLWithPath: "/bin/bash"))
            let process = Process()
            process.executableURL = program
            process.arguments = ["-c", script, name] + arguments
            try process.run()
            return process
        }
        let rollout = root.appendingPathComponent("rollout-2026-12-20T10-00-00-\(id).jsonl")
        let claude = try agent("claude", "sleep 30; :", ["--resume", id])
        let codex = try agent("codex", "exec 3>'\(rollout.path)'; echo; sleep 30; :")
        defer { claude.terminate(); codex.terminate() }
        let roots = LocalRunningCheck.Roots(claude: root)
        func look(_ agent: Agent, _ id: String) -> RunningCheck {
            LocalRunningCheck.run(agent: agent, sessionID: id, tabs: [], roots: roots, app: -1)
        }
        func seen(_ agent: Agent) -> Bool {
            for _ in 0..<100 {
                if case .running = look(agent, id) { return true }
                usleep(50_000)
            }
            return false
        }
        XCTAssertTrue(seen(.claude))
        XCTAssertTrue(seen(.codex))
        XCTAssertEqual(look(.claude, other), .notSeen)
        XCTAssertEqual(look(.codex, other), .notSeen)
        // Ours, and in no open tab: a closed tab's, on its way out.
        XCTAssertEqual(LocalRunningCheck.run(agent: .claude, sessionID: id, tabs: [], roots: roots), .notSeen)
    }
}
