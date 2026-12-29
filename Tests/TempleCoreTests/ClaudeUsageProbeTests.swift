import XCTest
@testable import TempleCore

/// Claude usage from Claude Code itself (ADR-059): the answers it gives, what
/// each sign-in decides, and the order the meter's read falls back in.
final class ClaudeUsageProbeTests: XCTestCase {
    // MARK: Fixtures, in the shape claude 2.1.340 answers (2026-12-09)

    private func line(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func initialize(_ account: [String: Any]) -> String {
        line(["type": "control_response",
              "response": ["subtype": "success", "request_id": ClaudeUsageProbe.initializeID,
                           "response": ["commands": [], "models": [], "account": account]]])
    }

    private func usage(_ body: [String: Any]) -> String {
        line(["type": "control_response",
              "response": ["subtype": "success", "request_id": ClaudeUsageProbe.usageID, "response": body]])
    }

    private var teamLimits: [String: Any] {
        ["five_hour": ["utilization": 20, "utilization_precise": 19.7, "resets_at": "2026-12-09T15:00:00Z"],
         "seven_day": ["utilization": 20, "utilization_precise": 19.3, "resets_at": "2026-12-14T09:00:00Z"],
         "seven_day_opus": NSNull(),
         "extra_usage": ["is_enabled": true, "monthly_limit": 500_000, "used_credits": 0, "utilization": NSNull()],
         "limits": [
            ["kind": "five_hour", "percent": 20, "scope": NSNull(), "is_active": true],
            ["kind": "seven_day_scoped", "percent": 4,
             "scope": ["model": ["id": NSNull(), "display_name": "Fable"], "surface": NSNull()]],
         ]]
    }

    private let login: [String: Any] = ["email": "someone@example.com", "organization": "Example",
                                        "subscriptionType": "Claude Team", "apiProvider": "firstParty"]
    private let noWindows: [String: Any] = ["session": [:], "rate_limits_available": false]

    // MARK: Parsing

    func testALoginsWindowsAreRead() {
        let output = [
            #"{"type":"system","subtype":"init"}"#,
            initialize(login),
            usage(["subscription_type": "team", "rate_limits_available": true, "rate_limits": teamLimits]),
        ].joined(separator: "\n")
        guard case .usage(let reading) = ClaudeUsageProbe.parse(output) else { return XCTFail("expected usage") }
        XCTAssertEqual(reading.fiveHour?.pct, 20)
        XCTAssertEqual(reading.weekly?.pct, 20)
        XCTAssertEqual(reading.plan, "team")
        XCTAssertEqual(reading.scoped, [ScopedUsage(label: "Fable", pct: 4)])
        XCTAssertEqual(reading.source, .claudeCode)
    }

    func testTheAnswersMayComeInEitherOrderAmongOtherLines() {
        let output = [
            "Warning: something on stderr",
            usage(["subscription_type": "max", "rate_limits_available": true, "rate_limits": teamLimits]),
            "",
            initialize(login),
        ].joined(separator: "\n")
        guard case .usage = ClaudeUsageProbe.parse(output) else { return XCTFail("expected usage") }
    }

    func testEachSignInWithoutWindowsSaysWhy() {
        let cases: [([String: Any], ClaudeAccountReport.Route)] = [
            (["tokenSource": "none", "apiProvider": "firstParty"], .signedOut),
            (["tokenSource": "claude.ai", "apiKeySource": "ANTHROPIC_API_KEY", "apiProvider": "firstParty"], .noPlanLimits(.apiKey)),
            (["tokenSource": "CLAUDE_CODE_OAUTH_TOKEN", "apiProvider": "firstParty"], .setupToken),
            // An API key beats a setup-token, as in the CLI.
            (["tokenSource": "CLAUDE_CODE_OAUTH_TOKEN", "apiKeySource": "ANTHROPIC_API_KEY"], .noPlanLimits(.apiKey)),
            (["apiProvider": "bedrock"], .noPlanLimits(.otherProvider("Amazon Bedrock"))),
            (["tokenSource": "CLAUDE_CODE_OAUTH_TOKEN", "apiProvider": "vertex"], .noPlanLimits(.otherProvider("Google Vertex AI"))),
            (["apiProvider": "someday"], .noPlanLimits(.otherProvider(nil))),
            (["tokenSource": "ANTHROPIC_AUTH_TOKEN", "apiProvider": "firstParty"], .noPlanLimits(.apiKey)),
            // A login that had no windows this time.
            (login, .retryLater),
        ]
        for (account, route) in cases {
            let output = initialize(account) + "\n" + usage(noWindows) + "\n"
            guard case .noWindows(let report) = ClaudeUsageProbe.parse(output) else {
                XCTFail("expected noWindows for \(account)"); continue
            }
            XCTAssertEqual(report.route, route, "\(account)")
        }
    }

    func testAnswersItCannotUseAreFailures() {
        let unknownRequest = line(["type": "control_response",
                                   "response": ["subtype": "error", "request_id": ClaudeUsageProbe.usageID,
                                                "error": "Unsupported control request subtype: get_usage"]])
        let outputs = [
            "",                                                                   // nothing
            initialize(login),                                                    // no get_usage answer
            initialize(login) + "\n" + unknownRequest,                            // an older CLI
            initialize(login) + "\n" + usage(["something": "else"]),              // a shape it doesn't know
            initialize(login) + "\n" + usage(["rate_limits_available": true, "rate_limits": ["five_hour": NSNull()]]),
            usage(noWindows),                                                     // no windows and no account report
        ]
        for output in outputs {
            guard case .failed = ClaudeUsageProbe.parse(output) else { XCTFail("expected failed for \(output)"); continue }
        }
    }

    func testBothAnswersMustBeOnFinishedLines() {
        let both = initialize(login) + "\n" + usage(noWindows)
        XCTAssertFalse(ClaudeUsageProbe.answeredBoth(Data(both.utf8)), "the last line is still being written")
        XCTAssertTrue(ClaudeUsageProbe.answeredBoth(Data((both + "\n").utf8)))
        XCTAssertFalse(ClaudeUsageProbe.answeredBoth(Data((initialize(login) + "\n").utf8)))
    }

    /// The real conversation, against a stand-in that reads its requests the
    /// way claude does and answers only once both are in.
    func testAConversationWithAStandIn() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("claude-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("claude")
        let answers = initialize(["tokenSource": "none", "apiProvider": "firstParty"]) + "\n" + usage(noWindows)
        try """
        #!/bin/sh
        # Fails unless asked the way Temple must ask.
        case "$*" in *"--input-format stream-json"*"--no-session-persistence"*) ;; *) echo "bad args: $*"; exit 2;; esac
        [ "$ENABLE_CLAUDEAI_MCP_SERVERS" = false ] || { echo "MCP servers left on"; exit 2; }
        read first; read second
        case "$first$second" in *initialize*get_usage*) ;; *) echo "bad requests"; exit 2;; esac
        cat <<'EOF'
        \(answers)
        EOF
        # Stays until its input ends, as claude does.
        cat >/dev/null
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let started = Date()
        let result = ClaudeUsageProbe.run(claudePath: script.path, environment: ["PATH": "/usr/bin:/bin"])
        guard case .noWindows(let report) = result else { return XCTFail("expected noWindows, got \(result)") }
        XCTAssertEqual(report.route, .signedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "it ends once answered, not at the timeout")
    }

    // MARK: A setup-token's headers

    func testQuotaHeadersAreFractions() {
        let reading = ClaudeQuotaHeaders.parse(headers: [
            "anthropic-ratelimit-unified-5h-utilization": "0.42",
            "anthropic-ratelimit-unified-7d-utilization": "0.07",
        ])
        XCTAssertEqual(reading?.fiveHour?.pct ?? 0, 42, accuracy: 0.001)
        XCTAssertEqual(reading?.weekly?.pct ?? 0, 7, accuracy: 0.001)
        XCTAssertEqual(reading?.source, .quotaHeaders)
        XCTAssertNil(ClaudeQuotaHeaders.parse(headers: ["anthropic-ratelimit-unified-5h-utilization": "n/a"]))
        XCTAssertNil(ClaudeQuotaHeaders.parse(headers: [:]))
    }

    func testTheQuotaRequest() async {
        let saved = ClaudeQuotaHeaders.send
        defer { ClaudeQuotaHeaders.send = saved }
        nonisolated(unsafe) var sent: [URLRequest] = []
        nonisolated(unsafe) var answer: (status: Int, headers: [String: String])? =
            (200, ["anthropic-ratelimit-unified-5h-utilization": "0.5"])
        ClaudeQuotaHeaders.send = { request in sent.append(request); return answer }

        guard case .usage(let reading) = await ClaudeQuotaHeaders.read(token: "tok") else { return XCTFail("expected usage") }
        XCTAssertEqual(reading.fiveHour?.pct, 50)
        XCTAssertEqual(sent.first?.value(forHTTPHeaderField: "Authorization"), "Bearer tok")
        XCTAssertEqual(sent.first?.value(forHTTPHeaderField: "anthropic-beta"), "oauth-2025-04-20")
        let body = sent.first?.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        XCTAssertEqual(body?["max_tokens"] as? Int, 1)

        answer = (429, ["anthropic-ratelimit-unified-7d-utilization": "1.0"])
        guard case .usage(let full) = await ClaudeQuotaHeaders.read(token: "tok") else { return XCTFail("a full window still reads") }
        XCTAssertEqual(full.weekly?.pct, 100)
        answer = (401, [:])
        guard case .unauthorized = await ClaudeQuotaHeaders.read(token: "tok") else { return XCTFail("expected unauthorized") }
        answer = nil
        guard case .endpointFailure(nil) = await ClaudeQuotaHeaders.read(token: "tok") else { return XCTFail("expected a failure") }
    }

    // MARK: The meter's read, in order

    private final class Calls: @unchecked Sendable {
        var probes = 0
        var quotaTokens: [String] = []
        var keychainReads: [Bool] = []
    }

    private func withSource(probe: ClaudeUsageProbe.Result, environment: [String: String] = [:],
                            _ body: (Calls) async -> Void) async {
        let saved = (ClaudeUsageSource.probe, ClaudeUsageSource.quotaHeaders,
                     ClaudeUsageSource.keychainRead, ClaudeUsageSource.environment)
        defer {
            (ClaudeUsageSource.probe, ClaudeUsageSource.quotaHeaders,
             ClaudeUsageSource.keychainRead, ClaudeUsageSource.environment) = saved
        }
        ClaudeUsageSource.probeHeldUntil = nil
        defer { ClaudeUsageSource.probeHeldUntil = nil }
        let calls = Calls()
        let reading = ClaudeUsage(plan: nil, fiveHour: UsageWindow(pct: 1), weekly: nil, scoped: [], creditsPct: nil)
        ClaudeUsageSource.probe = { _, _ in calls.probes += 1; return probe }
        ClaudeUsageSource.quotaHeaders = { calls.quotaTokens.append($0); return .usage(reading) }
        ClaudeUsageSource.keychainRead = { calls.keychainReads.append($0); return .needsPermission }
        ClaudeUsageSource.environment = { environment }
        await body(calls)
    }

    private func request(interactive: Bool = false, path: String? = "/usr/local/bin/claude") -> ClaudeUsageSource.Request {
        ClaudeUsageSource.Request(interactive: interactive, claudePath: path)
    }

    func testFiguresFromClaudeNeedNoKeychain() async {
        let reading = ClaudeUsage(plan: "team", fiveHour: UsageWindow(pct: 3), weekly: nil, scoped: [], creditsPct: nil,
                                  source: .claudeCode)
        await withSource(probe: .usage(reading)) { calls in
            guard case .usage(reading) = await ClaudeUsageSource.read(request()) else { return XCTFail("expected usage") }
            XCTAssertEqual(calls.keychainReads, [])
            XCTAssertEqual(calls.quotaTokens, [])
        }
    }

    func testASetupTokenIsReadFromTheSessionsOwnEnvironment() async {
        let report = ClaudeAccountReport(tokenSource: "CLAUDE_CODE_OAUTH_TOKEN", apiKeySource: nil,
                                         apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .noWindows(report), environment: ["CLAUDE_CODE_OAUTH_TOKEN": "setup-tok"]) { calls in
            guard case .usage = await ClaudeUsageSource.read(request()) else { return XCTFail("expected usage") }
            XCTAssertEqual(calls.quotaTokens, ["setup-tok"])
            XCTAssertEqual(calls.keychainReads, [], "never the Keychain's login: it may be another account")
        }
        // The CLI said setup-token but Temple's environment has none: no request.
        await withSource(probe: .noWindows(report), environment: [:]) { calls in
            guard case .endpointFailure = await ClaudeUsageSource.read(request()) else { return XCTFail("expected a failure") }
            XCTAssertEqual(calls.quotaTokens, [])
            XCTAssertEqual(calls.keychainReads, [])
        }
    }

    func testAnAPIKeyOrSignedOutSendsNothing() async {
        let apiKey = ClaudeAccountReport(tokenSource: "claude.ai", apiKeySource: "ANTHROPIC_API_KEY",
                                         apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .noWindows(apiKey), environment: ["CLAUDE_CODE_OAUTH_TOKEN": "tok"]) { calls in
            let outcome = await ClaudeUsageSource.read(request())
            XCTAssertEqual(outcome, .noPlanLimits(.apiKey))
            XCTAssertEqual(calls.quotaTokens, [])
            XCTAssertEqual(calls.keychainReads, [])
        }
        let signedOut = ClaudeAccountReport(tokenSource: "none", apiKeySource: nil, apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .noWindows(signedOut)) { calls in
            let outcome = await ClaudeUsageSource.read(request())
            XCTAssertEqual(outcome, .signedOut)
            XCTAssertEqual(calls.keychainReads, [])
        }
    }

    func testOnlyAProbeThatCouldNotAskFallsBackToTheKeychain() async {
        await withSource(probe: .failed("no get_usage", account: nil)) { calls in
            _ = await ClaudeUsageSource.read(request(interactive: true))
            XCTAssertEqual(calls.keychainReads, [true], "the click's permission passes through")
        }
        await withSource(probe: .failed("unused", account: nil)) { calls in
            _ = await ClaudeUsageSource.read(request(path: nil))
            XCTAssertEqual(calls.probes, 0)
            XCTAssertEqual(calls.keychainReads, [false])
        }
        // The CLI reported a login and then failed: the login is what the
        // Keychain holds, so reading it is reading the same sign-in.
        await withSource(probe: .failed("timeout", account: loginReport)) { calls in
            _ = await ClaudeUsageSource.read(request())
            XCTAssertEqual(calls.keychainReads, [false])
        }
    }

    /// A probe that ran out of time (a locked Keychain asking for its
    /// password) is not run on Temple's own again for an hour: each run
    /// would put the prompt up again. The refresh control runs it anyway.
    func testAProbeThatTimedOutIsHeldBackFromUnattendedReads() async {
        await withSource(probe: .timedOut("claude did not answer within 20s", account: nil)) { calls in
            _ = await ClaudeUsageSource.read(request())
            XCTAssertEqual(calls.probes, 1)
            XCTAssertEqual(calls.keychainReads, [false], "the in-process read stands in, never prompting")
            _ = await ClaudeUsageSource.read(request())
            XCTAssertEqual(calls.probes, 1, "held back")
            XCTAssertEqual(calls.keychainReads, [false, false])
            _ = await ClaudeUsageSource.read(request(interactive: true))
            XCTAssertEqual(calls.probes, 2, "a person's refresh runs it")
            let saved = ClaudeUsageSource.uptime
            defer { ClaudeUsageSource.uptime = saved }
            let now = saved()
            ClaudeUsageSource.uptime = { now + ClaudeUsageSource.stalledProbeHold + 1 }
            _ = await ClaudeUsageSource.read(request())
            XCTAssertEqual(calls.probes, 3, "after the hold, as before")
        }
    }

    private var loginReport: ClaudeAccountReport {
        ClaudeAccountReport(tokenSource: nil, apiKeySource: nil, apiProvider: "firstParty", subscriptionType: "Claude Team")
    }

    /// The reviews' case: an older CLI rejects get_usage after reporting a
    /// setup-token or API key. The Keychain's login may be another account.
    func testAFailedProbeStillGoesByItsAccountReport() async {
        let setupToken = ClaudeAccountReport(tokenSource: "CLAUDE_CODE_OAUTH_TOKEN", apiKeySource: nil,
                                             apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .failed("too old", account: setupToken), environment: ["CLAUDE_CODE_OAUTH_TOKEN": "tok"]) { calls in
            guard case .usage = await ClaudeUsageSource.read(request()) else { return XCTFail("expected usage") }
            XCTAssertEqual(calls.quotaTokens, ["tok"])
            XCTAssertEqual(calls.keychainReads, [])
        }
        let apiKey = ClaudeAccountReport(tokenSource: "claude.ai", apiKeySource: "ANTHROPIC_API_KEY",
                                         apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .failed("too old", account: apiKey)) { calls in
            let outcome = await ClaudeUsageSource.read(request())
            XCTAssertEqual(outcome, .noPlanLimits(.apiKey))
            XCTAssertEqual(calls.keychainReads, [])
        }
    }

    func testAnEmptyAccountReportIsNoReport() {
        let output = initialize([:]) + "\n" + line(["type": "control_response",
            "response": ["subtype": "error", "request_id": ClaudeUsageProbe.usageID, "error": "Unsupported"]]) + "\n"
        guard case .failed(_, let account) = ClaudeUsageProbe.parse(output) else { return XCTFail("expected failed") }
        XCTAssertNil(account)
    }

    func testOnlyAReportNamingAPlanOverridesTheEnvironment() async {
        let bare = ClaudeAccountReport(tokenSource: nil, apiKeySource: nil, apiProvider: "firstParty", subscriptionType: nil)
        await withSource(probe: .failed("timeout", account: bare), environment: ["CLAUDE_CODE_OAUTH_TOKEN": "tok"]) { calls in
            _ = await ClaudeUsageSource.read(request())
            XCTAssertEqual(calls.keychainReads, [], "no plan named: the login is not proven")
        }
    }

    func testWithNoAccountReportASetupTokenInTheEnvironmentKeepsTheKeychainShut() async {
        for variable in ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CONFIG_DIR"] {
            await withSource(probe: .failed("timeout", account: nil), environment: [variable: "1"]) { calls in
                guard case .endpointFailure = await ClaudeUsageSource.read(request()) else { return XCTFail(variable) }
                XCTAssertEqual(calls.keychainReads, [], variable)
            }
        }
    }

    func testTheFallbackCanBeHeldBack() async {
        await withSource(probe: .failed("timeout", account: nil)) { calls in
            let outcome = await ClaudeUsageSource.read(.init(interactive: false, claudePath: "/x/claude", allowKeychain: false))
            XCTAssertEqual(outcome, .notAsked, "a demo: not read, and not a miss")
            let held = await ClaudeUsageSource.read(.init(interactive: false, claudePath: "/x/claude", allowKeychain: false,
                                                          keychainHeldByBreaker: true))
            XCTAssertEqual(held, .fallbackHeld, "the breaker: not read, and a miss")
            XCTAssertEqual(calls.keychainReads, [])
            XCTAssertEqual(calls.probes, 2, "the CLI is still asked")
        }
    }

    /// Paced from when the paid request was sent, whatever it answered.
    func testTheTimersSetupTokenReadIsPacedFromTheRequest() async {
        let report = ClaudeAccountReport(tokenSource: "CLAUDE_CODE_OAUTH_TOKEN", apiKeySource: nil,
                                         apiProvider: "firstParty", subscriptionType: nil)
        let saved = ClaudeUsageSource.quotaRequestedAt
        defer { ClaudeUsageSource.quotaRequestedAt = saved }
        ClaudeUsageSource.quotaRequestedAt = nil
        await withSource(probe: .noWindows(report), environment: ["CLAUDE_CODE_OAUTH_TOKEN": "tok"]) { calls in
            ClaudeUsageSource.quotaHeaders = { calls.quotaTokens.append($0); return .endpointFailure(status: 200) }
            let timer = ClaudeUsageSource.Request(interactive: false, claudePath: "/x/claude", paceSetupToken: true)
            _ = await ClaudeUsageSource.read(timer)
            let second = await ClaudeUsageSource.read(timer)
            XCTAssertEqual(second, .notAsked, "a failed paid read still starts the interval")
            XCTAssertEqual(calls.quotaTokens.count, 1)
            _ = await ClaudeUsageSource.read(request())   // a click
            XCTAssertEqual(calls.quotaTokens.count, 2)
            ClaudeUsageSource.quotaRequestedAt = ProcessInfo.processInfo.systemUptime - ClaudeUsageSource.setupTokenInterval - 1
            _ = await ClaudeUsageSource.read(timer)
            XCTAssertEqual(calls.quotaTokens.count, 3)
        }
    }

    func testPercentagesAreBounded() {
        XCTAssertEqual(UsageWindow(pct: .infinity).pct, 1000)
        XCTAssertEqual(UsageWindow(pct: .nan).pct, 0)
        XCTAssertEqual(UsageWindow(pct: 1e300).pct, 1000)
        XCTAssertEqual(UsageWindow(pct: -3).pct, 0)
        XCTAssertEqual(ClaudeQuotaHeaders.parse(headers: ["anthropic-ratelimit-unified-5h-utilization": "1e308"])?.fiveHour?.pct, 1000)
    }
}
