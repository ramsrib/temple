import XCTest
@testable import TempleCore

/// Asks this Mac's real `claude` and `codex` (ADR-059). Opt-in, never in a
/// casual run: `TEMPLE_LIVE_USAGE=1 swift test --filter LiveUsageCheckTests`,
/// with `TEMPLE_LIVE_CLAUDE` / `TEMPLE_LIVE_CODEX` naming the binaries.
/// Prints only what kind of answer came and the percentages: no account.
final class LiveUsageCheckTests: XCTestCase {
    private var environment: [String: String] { ProcessInfo.processInfo.environment }

    override func setUpWithError() throws {
        try XCTSkipUnless(environment["TEMPLE_LIVE_USAGE"] == "1", "set TEMPLE_LIVE_USAGE=1 to ask the real CLIs")
    }

    func testClaude() throws {
        let path = try XCTUnwrap(environment["TEMPLE_LIVE_CLAUDE"], "TEMPLE_LIVE_CLAUDE names the claude to ask")
        let started = Date()
        let result = ClaudeUsageProbe.run(claudePath: path, environment: environment)
        let took = String(format: "%.1fs", Date().timeIntervalSince(started))
        switch result {
        case .usage(let usage):
            print("LIVE claude: usage in \(took): 5h \(usage.fiveHour?.pct ?? -1)% weekly \(usage.weekly?.pct ?? -1)% scoped \(usage.scoped.count)")
        case .noWindows(let account):
            print("LIVE claude: no windows in \(took), route \(account.route)")
        case .failed(let reason):
            XCTFail("LIVE claude failed in \(took): \(reason)")
        case .timedOut(let reason, _):
            XCTFail("LIVE claude timed out in \(took): \(reason)")
        }
    }

    /// The meter's whole read, as Temple runs it. With a setup-token in the
    /// environment this makes one one-token request.
    func testClaudeSource() async throws {
        let path = try XCTUnwrap(environment["TEMPLE_LIVE_CLAUDE"], "TEMPLE_LIVE_CLAUDE names the claude to ask")
        let outcome = await ClaudeUsageSource.read(.init(interactive: false, claudePath: path))
        switch outcome {
        case .usage(let usage):
            print("LIVE claude source: usage from \(usage.source): 5h \(usage.fiveHour?.pct ?? -1)% weekly \(usage.weekly?.pct ?? -1)%")
        default:
            print("LIVE claude source: \(outcome)")
        }
    }

    func testCodex() async throws {
        let path = try XCTUnwrap(environment["TEMPLE_LIVE_CODEX"], "TEMPLE_LIVE_CODEX names the codex to ask")
        let socket = CodexLiveUsage.daemonSocketPath(environment: environment)
        if FileManager.default.fileExists(atPath: socket) {
            let started = Date()
            let outcome = CodexLiveUsage.readViaDaemon(socketPath: socket)
            print("LIVE codex daemon in \(String(format: "%.1fs", Date().timeIntervalSince(started))): \(describe(outcome))")
        } else {
            print("LIVE codex daemon: no socket")
        }
        let started = Date()
        let outcome = CodexLiveUsage.readViaAppServer(codexPath: path, environment: environment)
        print("LIVE codex app-server in \(String(format: "%.1fs", Date().timeIntervalSince(started))): \(describe(outcome))")
        if case .failed(let reason) = outcome { XCTFail(reason) }
    }

    private func describe(_ outcome: CodexLiveUsage.Outcome?) -> String {
        switch outcome {
        case .usage(let usage)?:
            return "usage, plan \(CodexPlanName.label(for: usage.plan) ?? "-"), 5h \(usage.fiveHour?.pct ?? -1)% weekly \(usage.weekly?.pct ?? -1)%"
        case let other?: return "\(other)"
        case nil: return "no server"
        }
    }
}
