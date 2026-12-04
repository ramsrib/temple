import XCTest
@testable import TempleCore

/// `agy usage --json` as Temple reads it (ADR-047): its answers as agy 1.5.24
/// gave them on 2026-12-04, and the process side with stub agy scripts.
final class GeminiUsageTests: XCTestCase {
    /// A Google AI plan's answer, verbatim from agy 1.5.24 (the Mac mini).
    static let planAnswer = #"""
{"conversation_id":"","status":"SUCCESS","response":"Gemini Models\tWeekly Limit Remaining\t97%\t2026-12-11T08:12:40Z\nGemini Models\tFive Hour Limit Remaining\t95%\t2026-12-04T19:52:12Z\nClaude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z\nClaude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z\n","duration_seconds":0,"num_turns":0,"usage":{"input_tokens":0,"output_tokens":0,"thinking_tokens":0,"cache_read_tokens":0,"total_tokens":0},"command":{"name":"usage","data":{"description":"Within each group, models share a weekly limit and a 5-hour limit. Quota is consumed proportionally to the cost of the tokens. Thus, limits will last longer with shorter tasks or using more cost-effective models. The 5-hour limit smooths out aggregate demand to fairly distribute global capacity across all users, while your weekly limit is tied directly to your individual tier.","groups":[{"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen, Orchestrator (Neon), Orchestrator (Carbon), Orchestrator (Argon)","buckets":[{"id":"gemini-weekly","name":"Weekly Limit Remaining","description":"You have used some of your weekly limit, it will fully refresh in 6 days, 16 hours.","window":"weekly","remaining_fraction":0.9711324572563171,"reset_time":"2026-12-11T08:12:40Z"},{"id":"gemini-5h","name":"Five Hour Limit Remaining","description":"You have used some of your 5-hour limit, it will fully refresh in 3 hours, 42 minutes.","window":"5h","remaining_fraction":0.9539744257926941,"reset_time":"2026-12-04T19:52:12Z"}]},{"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5","buckets":[{"id":"3p-weekly","name":"Weekly Limit Remaining","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},{"id":"3p-5h","name":"Five Hour Limit Remaining","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
"""#

    func testAPlanAnswerReadsAsUsedPercentPerWindow() throws {
        guard case .usage(let usage) = GeminiUsageReader.parse(Self.planAnswer) else {
            return XCTFail("the plan answer did not parse")
        }
        XCTAssertEqual(usage.groups.map(\.name), ["Gemini Models", "Claude and GPT models"])
        let gemini = usage.groups[0]
        XCTAssertTrue(gemini.isGemini)
        XCTAssertEqual(try XCTUnwrap(gemini.weekly?.pct), 2.886, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(gemini.fiveHour?.pct), 4.60, accuracy: 0.01)
        // The Claude and GPT group is untouched here: listed, not shown.
        XCTAssertFalse(usage.groups[1].isUsed)
        XCTAssertEqual(usage.shownGroups.map(\.name), ["Gemini Models"])
    }

    func testAnotherGroupShowsOnceUsed() {
        let used = GeminiUsage(groups: [
            GeminiQuotaGroup(name: "Gemini Models", fiveHour: UsageWindow(pct: 0), weekly: UsageWindow(pct: 0)),
            GeminiQuotaGroup(name: "Claude and GPT models", fiveHour: UsageWindow(pct: 12), weekly: nil),
        ])
        XCTAssertEqual(used.shownGroups.map(\.name), ["Gemini Models", "Claude and GPT models"],
                       "the Gemini group shows even untouched")
    }

    func testAgysOwnErrors() {
        XCTAssertEqual(GeminiUsageReader.parse("Error: Please sign in to view account usage. Launch the CLI without arguments to sign in.\n"),
                       .notSignedIn)
        XCTAssertEqual(GeminiUsageReader.parse("Error: no quota summary is available for this account\n"), .noQuotaWindows)
        XCTAssertEqual(GeminiUsageReader.parse(#"{"status":"ERROR","error":"authentication required. Run 'agy' to log in"}"#),
                       .notSignedIn)
    }

    /// A Workspace sign-in's buckets carry no window, so no group is kept.
    func testGroupsWithoutWindowsAreNoQuota() {
        let workspace = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"All Models","buckets":[{"id":"gemini-4-neon","remaining_fraction":0.9}]}]}}}"#
        XCTAssertEqual(GeminiUsageReader.parse(workspace), .noQuotaWindows)
    }

    /// Only agy's own help or an unknown command says "no `usage` here";
    /// silence or another reply may not repeat.
    func testOnlyHelpOrAnUnknownCommandIsUnsupported() {
        guard case .unsupported = GeminiUsageReader.parse("Usage: agy [options]\n  -p, --print  ...\n") else {
            return XCTFail("help text was not unsupported")
        }
        guard case .unsupported = GeminiUsageReader.parse("Error: unknown command \"usage\" for \"agy\"\n") else {
            return XCTFail("an unknown command was not unsupported")
        }
        for transient in ["", "{\"status\":\"SUC", #"{"status":"SUCCESS","response":"hi","command":{"name":"chat"}}"#, "panic: oops\n"] {
            guard case .failed = GeminiUsageReader.parse(transient) else {
                return XCTFail("\(transient.debugDescription) was not a passing failure")
            }
        }
    }

    func testTheVersionThatHasUsage() {
        XCTAssertEqual(GeminiUsageReader.supportsUsage(version: "1.5.24"), true)
        XCTAssertEqual(GeminiUsageReader.supportsUsage(version: "agy 1.5.22"), true)
        XCTAssertEqual(GeminiUsageReader.supportsUsage(version: "2.0.0"), true)
        XCTAssertEqual(GeminiUsageReader.supportsUsage(version: "1.5.21"), false)
        XCTAssertEqual(GeminiUsageReader.supportsUsage(version: "1.4.99"), false)
        XCTAssertNil(GeminiUsageReader.supportsUsage(version: "dev build"))
    }

    /// "No windows" needs well-formed, windowless groups; anything less is a
    /// failed read that keeps the figures.
    func testMalformedGroupsAreFailuresNotNoWindows() {
        for groups in ["[null]", #"[{"name":"Gemini Models","buckets":"bad"}]"#, #"[{"name":"Gemini Models"}]"#, "[]",
                       #"[{"name":"All Models","buckets":[{}]}]"#, #"[{"name":"All Models","buckets":[{"remaining_fraction":true}]}]"#] {
            let answer = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":"# + groups + "}}}"
            guard case .failed = GeminiUsageReader.parse(answer) else { return XCTFail("groups \(groups) was not a failure") }
        }
        let noData = #"{"status":"SUCCESS","command":{"name":"usage"}}"#
        guard case .failed = GeminiUsageReader.parse(noData) else { return XCTFail("a reply without groups was not a failure") }
    }

    /// A window agy names but does not describe is a failed read: it must
    /// not clear good figures as "no windows" would, or show a made-up one.
    func testAMalformedWindowIsAFailureNotNoWindows() {
        for fraction in ["null", "true", "false", "1.5", "-0.1", "\"0.5\""] {
            let answer = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"5h","remaining_fraction":"# + fraction + "}]}]}}}"
            guard case .failed = GeminiUsageReader.parse(answer) else {
                return XCTFail("remaining_fraction \(fraction) was not a failure")
            }
        }
        let missing = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Gemini Models","buckets":[{"window":"weekly"}]}]}}}"#
        guard case .failed = GeminiUsageReader.parse(missing) else { return XCTFail("a missing fraction was not a failure") }
    }

    /// A stray stderr line beside the envelope (they arrive interleaved).
    func testTheEnvelopeIsFoundAmongOtherLines() {
        guard case .usage = GeminiUsageReader.parse("warning: something\n" + Self.planAnswer + "\n") else {
            return XCTFail("the envelope was not found")
        }
    }

    // MARK: Running agy

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("gemini-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func stubAgy(_ body: String) throws -> String {
        let path = dir.appendingPathComponent("agy").path
        try ("#!/bin/sh\n" + body).write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testReadAsksForUsageAsJSON() throws {
        let args = dir.appendingPathComponent("args").path
        let answer = dir.appendingPathComponent("answer.json")
        try Self.planAnswer.write(to: answer, atomically: true, encoding: .utf8)
        let agy = try stubAgy("printf '%s\\n' \"$@\" > '\(args)'\ncat '\(answer.path)'\n")
        guard case .usage = GeminiUsageReader.read(agyPath: agy) else { return XCTFail("no usage") }
        XCTAssertEqual(try String(contentsOfFile: args, encoding: .utf8), "usage\n--json\n")
    }

    /// An agy that goes for a browser sign-in is stopped before any browser
    /// opens: directly, from a shell it started, or by exec'ing into `open`.
    func testASignInAttemptIsStoppedAndReadAsSignedOut() throws {
        let url = "'https://accounts.google.com/o/oauth2/auth?redirect=antigravity.google'"
        for body in ["open \(url)\nsleep 30\n",
                     "sh -c \"open \(url)\"\nsleep 30\n",
                     "exec open \(url)\n"] {
            let agy = try stubAgy(body)
            let started = Date()
            XCTAssertEqual(GeminiUsageReader.read(agyPath: agy), .notSignedIn, body)
            XCTAssertLessThan(Date().timeIntervalSince(started), 5, "agy was left waiting: \(body)")
        }
    }

    /// A helper agy leaves behind holding the pipe must not turn a good
    /// answer into a timeout.
    func testAHelperHoldingThePipeDoesNotDelayTheAnswer() throws {
        let answer = dir.appendingPathComponent("answer.json")
        try Self.planAnswer.write(to: answer, atomically: true, encoding: .utf8)
        let agy = try stubAgy("cat '\(answer.path)'\n(sleep 30) &\nexit 0\n")
        let started = Date()
        guard case .usage = GeminiUsageReader.read(agyPath: agy) else { return XCTFail("no usage") }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// Usage printed by an agy that then failed is not an answer.
    func testUsageFromAFailedRunIsNotAnAnswer() throws {
        let answer = dir.appendingPathComponent("answer.json")
        try Self.planAnswer.write(to: answer, atomically: true, encoding: .utf8)
        let agy = try stubAgy("cat '\(answer.path)'\nexit 3\n")
        guard case .failed = GeminiUsageReader.read(agyPath: agy) else { return XCTFail("a failed run's usage was kept") }
    }

    /// Not even "no windows" from a reply an agy failed behind.
    func testNoWindowsFromAFailedRunIsNotAnAnswer() throws {
        let workspace = #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"All Models","buckets":[{"id":"x","remaining_fraction":0.9}]}]}}}"#
        let agy = try stubAgy("echo '\(workspace)'\nexit 2\n")
        guard case .failed = GeminiUsageReader.read(agyPath: agy) else { return XCTFail("a failed run's reply was kept") }
    }

    /// agy's own error exits 1 and is still an answer.
    func testAgysErrorExitIsStillAnAnswer() throws {
        let agy = try stubAgy("echo 'Error: Please sign in to view account usage.' >&2\nexit 1\n")
        XCTAssertEqual(GeminiUsageReader.read(agyPath: agy), .notSignedIn)
    }

    func testAnAgyThatCannotStartIsUnsupported() {
        guard case .unsupported = GeminiUsageReader.read(agyPath: dir.appendingPathComponent("missing").path) else {
            return XCTFail("a missing agy read as an answer")
        }
    }
}
