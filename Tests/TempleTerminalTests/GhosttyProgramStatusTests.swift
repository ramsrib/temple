import AppKit
import XCTest
import TempleTerminalAPI
@testable import TempleTerminal

/// Program status (OSC 7501) through the real engine, with Temple's patch
/// (Patches/ghostty/0001, ADR-052): the support query is answered, so the
/// agents that probe first report at all, and every valid report reaches
/// the surface's delegate as sent.
@MainActor
final class GhosttyProgramStatusTests: XCTestCase {
    private final class Recorder: TerminalSurfaceDelegate {
        var reports: [ProgramStatusReport] = []
        func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState) {}
        func surface(_ surface: TerminalSurface, didUpdateTitle title: String) {}
        func surfaceDidRing(_ surface: TerminalSurface) {}
        func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String) {}
        func surface(_ surface: TerminalSurface, didReportProgramStatus report: ProgramStatusReport) {
            reports.append(report)
        }
    }

    /// Runs `script` (with `$1` a file it may write) in a real surface,
    /// until `until` holds or 3 s pass.
    private func run(_ script: String, recorder: Recorder, until: (String) -> Bool) throws -> String {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("temple-7501-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("in").path
        let surface = GhosttyTerminalSurface(app: GhosttyApp.shared, appearance: .default)
        surface.delegate = recorder
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        try surface.start(TerminalCommand(argv: ["/bin/sh", "-c", script, "sh", out], cwd: "/"))
        defer { surface.terminate() }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")
        var received = ""
        let deadline = Date().addingTimeInterval(3)
        while !until(received), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            received = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        }
        return received
    }

    /// Claude Code and Antigravity report only after a reply to the query.
    /// The reply is the fixed list of what Temple accepts, ended as the
    /// query was.
    func testTheSupportQueryIsAnswered() throws {
        let script = #"stty raw -echo; printf '\033]7501;?\033\\'; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#
        let received = try run(script, recorder: Recorder(), until: { $0.contains("kinds=") && $0.hasSuffix("\\") })
        XCTAssertEqual(received,
                       "\u{1B}]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\u{1B}\\")

        let bel = #"stty raw -echo; printf '\033]7501;?\007'; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#
        let belReply = try run(bel, recorder: Recorder(), until: { $0.hasSuffix("\u{07}") })
        XCTAssertTrue(belReply.hasPrefix("\u{1B}]7501;?:states="), belReply.debugDescription)
        XCTAssertTrue(belReply.hasSuffix("\u{07}"), "ended as the query was: \(belReply.debugDescription)")
    }

    func testReportsReachTheDelegateAsSent() throws {
        let recorder = Recorder()
        // msg is "needs approval to run rm", title "Bash"; then a child
        // record; then three the spec refuses (unknown state, a message that
        // decodes to a control character, no state); then a clear.
        let script = #"""
        printf '\033]7501;state=working:app=claude-code:progress=40\033\\'
        printf '\033]7501;state=blocked:kind=permission:app=claude-code:title=QmFzaA==:msg=bmVlZHMgYXBwcm92YWwgdG8gcnVuIHJt\033\\'
        printf '\033]7501;state=working:id=agent/explore\033\\'
        printf '\033]7501;state=sleeping\033\\'
        printf '\033]7501;state=done:msg=YQdi\033\\'
        printf '\033]7501;app=claude-code\033\\'
        printf '\033]7501;state=clear\033\\'
        printf 'end' > "$1"
        sleep 5
        """#
        _ = try run(script, recorder: recorder, until: { $0 == "end" })
        let deadline = Date().addingTimeInterval(2)
        while recorder.reports.count < 4, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        XCTAssertEqual(recorder.reports, [
            ProgramStatusReport(state: .working, progress: 40, app: "claude-code"),
            ProgramStatusReport(state: .blocked, kind: .permission, app: "claude-code", title: "Bash",
                                message: "needs approval to run rm"),
            ProgramStatusReport(state: .working, id: "agent/explore"),
            ProgramStatusReport(state: .clear),
        ])
    }

    /// The reports each agent sent when captured on 2026-12-05 through a
    /// pty that answered the query (Claude Code 2.1.337 with
    /// CLAUDE_CODE_DISABLE_TERMINAL_TITLE unset, Codex 0.174.0, Antigravity
    /// 1.5.25), byte for byte, terminators included: Claude Code and
    /// Antigravity end with BEL, Codex with ST. Codex reports without
    /// asking first.
    func testEachAgentsCapturedReportsArriveAsSent() throws {
        let claude = [
            #"\033]7501;state=idle:app=claude-code\007"#,
            #"\033]7501;state=working:app=claude-code\007"#,
            #"\033]7501;state=working:app=claude-code:msg=Q3JlYXRpbmcgZW1wdHkgZmlsZSB0ZW1wbGUtb3NjNzUwMS50eHQ=\007"#,
            #"\033]7501;state=blocked:app=claude-code:kind=permission:msg=YXBwcm92ZSBCYXNoOiB0b3VjaCB0ZW1wbGUtb3NjNzUwMS50eHQ=\007"#,
            #"\033]7501;state=idle:app=claude-code\007"#,
        ]
        let codex = [
            #"\033]7501;state=idle:app=codex\033\\"#,
            #"\033]7501;state=working:app=codex\033\\"#,
            #"\033]7501;state=blocked:app=codex:kind=permission\033\\"#,
            #"\033]7501;state=idle:app=codex\033\\"#,
            #"\033]7501;state=clear\033\\"#,
        ]
        let antigravity = [
            #"\033]7501;state=blocked:kind=permission:app=antigravity:msg=VHJ1c3QgdGhpcyBmb2xkZXI/\007"#,
            #"\033]7501;state=idle:app=antigravity\007"#,
            #"\033]7501;state=working:app=antigravity\007"#,
            #"\033]7501;state=done:app=antigravity:msg=UmFuIGB0b3VjaCAvdG1wL29zYzc1MDEtYWd5LnR4dGAgKFtvc2M3NTAxLWFneS50eHRdKGZpbGU6Ly8vdG1wL29zYzc1MDEtYWd5LnR4dCkpLCBleGl0ZWQgd2l0aCBjb2RlIDAu\007"#,
        ]
        let recorder = Recorder()
        let script = (claude + codex + antigravity).map { "printf '\($0)'" }.joined(separator: "\n")
            + "\nprintf end > \"$1\"\nsleep 5"
        _ = try run(script, recorder: recorder, until: { $0 == "end" })
        let deadline = Date().addingTimeInterval(2)
        while recorder.reports.count < 14, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }

        let done = "Ran `touch /tmp/osc7501-agy.txt` ([osc7501-agy.txt](file:///tmp/osc7501-agy.txt)), exited with code 0."
        XCTAssertEqual(recorder.reports, [
            .init(state: .idle, app: "claude-code"),
            .init(state: .working, app: "claude-code"),
            .init(state: .working, app: "claude-code", message: "Creating empty file temple-osc7501.txt"),
            .init(state: .blocked, kind: .permission, app: "claude-code", message: "approve Bash: touch temple-osc7501.txt"),
            .init(state: .idle, app: "claude-code"),
            .init(state: .idle, app: "codex"),
            .init(state: .working, app: "codex"),
            .init(state: .blocked, kind: .permission, app: "codex"),
            .init(state: .idle, app: "codex"),
            .init(state: .clear),
            .init(state: .blocked, kind: .permission, app: "antigravity", message: "Trust this folder?"),
            .init(state: .idle, app: "antigravity"),
            .init(state: .working, app: "antigravity"),
            .init(state: .done, app: "antigravity", message: done),
        ])
    }
}
