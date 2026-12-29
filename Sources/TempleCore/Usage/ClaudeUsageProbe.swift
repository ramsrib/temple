import Foundation

// Claude subscription usage, as Claude Code itself reports it (ADR-059).
//
// Temple runs the `claude` its sessions run, in print mode with stream-json
// in and out, and asks over Claude Code's control channel: `initialize`
// (which says which sign-in the CLI is using) and `get_usage` (the plan's
// windows, read by the CLI with its own sign-in). Claude Code reads its own
// Keychain item, which always trusts it, and refreshes an expired token
// itself, so Temple never holds the token. One prompt can still appear: a
// locked login Keychain makes Claude Code's own read ask for its password,
// attributed to `security`, and the probe then runs out of time. So a probe
// that times out is not run on Temple's own again for an hour
// (`stalledProbeHold`); the in-process read, which never prompts, stands in.
// No model request is made: nothing is sent but the two control requests.
//
// What 2.1.340 answers (2026-12-09):
//   login        account {email, organization, subscriptionType: "Claude Team"}
//                get_usage {rate_limits_available: true, subscription_type:
//                "team", rate_limits: {five_hour, seven_day, limits[],
//                extra_usage, ...}} (the usage endpoint's own shape)
//   signed out   account {tokenSource: "none", apiProvider: "firstParty"}
//   API key      account {tokenSource: "claude.ai", apiKeySource:
//                "ANTHROPIC_API_KEY", apiProvider: "firstParty"}
//   setup-token  account {tokenSource: "CLAUDE_CODE_OAUTH_TOKEN", ...}
//   (all three)  get_usage {rate_limits_available: false}
//
// `get_usage` is marked experimental by Anthropic. A CLI without it, or one
// that answers in a shape this does not know, is a failed probe, and the
// caller falls back to reading the sign-in itself.

/// Which sign-in the CLI reported in its `initialize` answer.
public struct ClaudeAccountReport: Equatable, Sendable {
    public let tokenSource: String?
    public let apiKeySource: String?
    public let apiProvider: String?
    public let subscriptionType: String?

    public init(tokenSource: String?, apiKeySource: String?, apiProvider: String?, subscriptionType: String?) {
        self.tokenSource = tokenSource
        self.apiKeySource = apiKeySource
        self.apiProvider = apiProvider
        self.subscriptionType = subscriptionType
    }

    /// What usage there is to show for this sign-in, once `get_usage` had
    /// none. Decided in the CLI's own precedence: an API key beats every
    /// token, and a provider other than Anthropic has no plan at all.
    public enum Route: Equatable, Sendable {
        /// A setup-token from `claude setup-token`: it may run models but not
        /// read usage, so the windows come from a model reply's headers.
        case setupToken
        /// An API key, or Bedrock, Vertex or another provider: no plan limits.
        case noPlanLimits(NoPlanLimitsReason)
        case signedOut
        /// A sign-in that should have usage and returned none this time.
        case retryLater
    }

    /// Claude Code's `apiProvider` values, by the names their makers use.
    static let providerNames = ["bedrock": "Amazon Bedrock", "vertex": "Google Vertex AI", "foundry": "Microsoft Foundry"]

    public var route: Route {
        if let provider = apiProvider, !provider.isEmpty, provider != "firstParty" {
            return .noPlanLimits(.otherProvider(ClaudeAccountReport.providerNames[provider]))
        }
        if let key = apiKeySource, !key.isEmpty { return .noPlanLimits(.apiKey) }
        switch tokenSource {
        case "CLAUDE_CODE_OAUTH_TOKEN": return .setupToken
        case "none": return .signedOut
        case nil, "claude.ai": return .retryLater
        // ANTHROPIC_AUTH_TOKEN (a gateway's bearer), an apiKeyHelper: not a
        // plan's sign-in.
        default: return .noPlanLimits(.apiKey)
        }
    }
}

public enum NoPlanLimitsReason: Equatable, Sendable {
    /// An API key or another bearer token Claude Code sends instead of a login.
    case apiKey
    /// Bedrock, Vertex or another provider than Anthropic; its name when known.
    case otherProvider(String?)
}

public enum ClaudeUsageProbe {
    public enum Result: Equatable, Sendable {
        case usage(ClaudeUsage)
        /// The CLI answered, with no windows for its sign-in.
        case noWindows(ClaudeAccountReport)
        /// No usable answer: the CLI would not start, timed out, has no
        /// `get_usage`, or answered in a shape this does not know. The
        /// account report, when `initialize` gave one, still says which
        /// sign-in the CLI uses, so a fallback never reads another.
        case failed(String, account: ClaudeAccountReport?)
        /// The CLI ran out of time: as `failed`, and its unattended runs are
        /// held back, since a locked Keychain's prompt is the likely cause
        /// and each run would put it up again.
        case timedOut(String, account: ClaudeAccountReport?)
    }

    /// A cold start takes a few seconds; a warm one under one.
    static let timeout: TimeInterval = 20
    /// The `initialize` answer alone is ~47 KB (2.1.340): it lists every
    /// command, model and agent.
    static let outputLimit = 4 * 1024 * 1024

    static let initializeID = "temple-initialize"
    static let usageID = "temple-usage"

    /// Print mode, stream-json both ways, and nothing of the user's that would
    /// run: no hooks, no MCP servers (claude.ai's included), no session saved.
    static let arguments = [
        "-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
        "--no-session-persistence", "--strict-mcp-config", "--settings", #"{"disableAllHooks":true}"#,
    ]

    static var requests: Data {
        let lines = [
            #"{"type":"control_request","request_id":"\#(initializeID)","request":{"subtype":"initialize"}}"#,
            #"{"type":"control_request","request_id":"\#(usageID)","request":{"subtype":"get_usage","skip_behaviors":true}}"#,
        ]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// Run the `claude` at `claudePath` with `environment` (Temple's own,
    /// which is what its sessions get) and ask. Blocks for as long as the CLI
    /// takes: call it from a dispatch queue.
    public static func run(claudePath: String, environment: [String: String]) -> Result {
        var environment = environment
        environment["ENABLE_CLAUDEAI_MCP_SERVERS"] = "false"
        // A folder with no project in it: no CLAUDE.md, no project settings.
        let directory = FileManager.default.temporaryDirectory
        let result: SupervisedCommand.Result
        do {
            result = try SupervisedCommand.run(claudePath, arguments, timeout: timeout, limit: outputLimit,
                                               environment: environment, currentDirectory: directory,
                                               input: requests,
                                               answered: { answeredBoth($0) })
        } catch {
            return .failed("claude could not be started: \(error.localizedDescription)", account: nil)
        }
        if result.truncated { return .failed("claude wrote more than expected", account: nil) }
        let parsed = parse(result.output)
        if result.timedOut, !result.answered, case .failed(_, let account) = parsed {
            return .timedOut("claude did not answer within \(Int(timeout))s", account: account)
        }
        return parsed
    }

    /// Whether both answers are in, each on a finished line. Cheap enough to
    /// run on every tick: it only looks for the two request ids, which
    /// appear nowhere else (the requests are not echoed back).
    static func answeredBoth(_ output: Data) -> Bool {
        guard let end = output.lastIndex(of: UInt8(ascii: "\n")) else { return false }
        let finished = String(decoding: output[..<end], as: UTF8.self)
        return finished.contains(usageID) && finished.contains(initializeID)
    }

    /// What the CLI's output says. Pure. One JSON object per line; anything
    /// else (a warning on stderr, a system message) is passed over.
    public static func parse(_ output: String) -> Result {
        var account: ClaudeAccountReport?
        var usage: [String: Any]?
        var usageError: String?
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  object["type"] as? String == "control_response",
                  let response = object["response"] as? [String: Any],
                  let id = response["request_id"] as? String else { continue }
            let success = response["subtype"] as? String == "success"
            let body = response["response"] as? [String: Any]
            switch id {
            case initializeID:
                guard success else { continue }
                let raw = body?["account"] as? [String: Any] ?? [:]
                let report = ClaudeAccountReport(tokenSource: raw["tokenSource"] as? String,
                                                 apiKeySource: raw["apiKeySource"] as? String,
                                                 apiProvider: raw["apiProvider"] as? String,
                                                 subscriptionType: raw["subscriptionType"] as? String)
                // A report that says nothing is no report.
                if report.tokenSource != nil || report.apiKeySource != nil || report.apiProvider != nil
                    || report.subscriptionType != nil { account = report }
            case usageID:
                if success, let body { usage = body } else { usageError = (response["error"] as? String) ?? "an error" }
            default: continue
            }
        }
        if let usageError {
            // A CLI without `get_usage` says so here. Its words are not
            // logged: only whether it named the request as unsupported.
            let unsupported = usageError.lowercased().contains("unsupported") || usageError.lowercased().contains("unknown")
            return .failed(unsupported ? "claude has no get_usage (too old)" : "claude refused get_usage", account: account)
        }
        guard let usage else { return .failed("claude gave no get_usage answer", account: account) }
        guard let available = usage["rate_limits_available"] as? Bool else {
            return .failed("claude get_usage answered in a shape Temple does not know", account: account)
        }
        if available {
            guard let limits = usage["rate_limits"] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: limits),
                  let parsed = ClaudeUsageReader.parse(data, plan: usage["subscription_type"] as? String,
                                                       source: .claudeCode),
                  parsed.fiveHour != nil || parsed.weekly != nil
            else { return .failed("claude get_usage reported limits Temple could not read", account: account) }
            return .usage(parsed)
        }
        // No windows: which sign-in that is decides what to show, so an
        // answer without the account report is not one.
        guard let account else { return .failed("claude gave no account report with an empty get_usage", account: nil) }
        return .noWindows(account)
    }
}

// MARK: - A setup-token's usage, from a model reply's headers

/// A token from `claude setup-token` may run models but not read usage
/// (`get_usage` and the usage endpoint both refuse it). What does still come
/// back is the subscription's own accounting: Anthropic puts
/// `anthropic-ratelimit-unified-*` headers on every reply to a subscription
/// request. So ask for one token, as Claude Code's own quota check and
/// ccmeter do, and read the headers. Each read costs one token of a small
/// model, so the caller polls this less often (ADR-059).
public enum ClaudeQuotaHeaders {
    static let messagesURL = URL(string: "https://api.anthropic.com/v1/messages")!
    /// ccmeter's probe model; answered 200 on 2026-12-09. A model that is
    /// retired answers 404, which is logged as such.
    static let model = "claude-haiku-4-5-20251001"
    /// The environment variable Claude Code reads a setup-token from.
    public static let tokenVariable = "CLAUDE_CODE_OAUTH_TOKEN"

    /// The request, replaceable so tests answer without the network.
    nonisolated(unsafe) static var send: (URLRequest) async -> (status: Int, headers: [String: String])? = { request in
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            if let key = key as? String, let value = value as? String { headers[key.lowercased()] = value }
        }
        return (http.statusCode, headers)
    }

    public static func read(token: String) async -> ClaudeUsageReader.Outcome {
        var request = URLRequest(url: messagesURL, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(ClaudeUsageReader.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(#"{"model":"\#(model)","max_tokens":1,"messages":[{"role":"user","content":"quota"}]}"#.utf8)
        guard let (status, headers) = await send(request) else { return .endpointFailure(status: nil) }
        // A 429 still carries the headers (the window is full): read them.
        if let usage = parse(headers: headers) { return .usage(usage) }
        switch status {
        case 401: return .unauthorized
        case 429: return .rateLimited
        default: return .endpointFailure(status: status)
        }
    }

    /// The five-hour and weekly windows, as 0–1 fractions in the headers.
    /// Pure; nil when neither is there.
    static func parse(headers: [String: String]) -> ClaudeUsage? {
        func window(_ key: String) -> UsageWindow? {
            guard let raw = headers["anthropic-ratelimit-unified-\(key)-utilization"],
                  let fraction = Double(raw.trimmingCharacters(in: .whitespaces)), fraction.isFinite else { return nil }
            return UsageWindow(pct: fraction * 100)
        }
        let fiveHour = window("5h"), weekly = window("7d")
        guard fiveHour != nil || weekly != nil else { return nil }
        return ClaudeUsage(plan: nil, fiveHour: fiveHour, weekly: weekly, scoped: [], creditsPct: nil,
                           source: .quotaHeaders)
    }
}

// MARK: - Where the Claude figures come from

/// The Claude meter's read, in order (ADR-059): ask Claude Code; if it has no
/// windows, let its account report say why; if it can't be asked at all, read
/// the sign-in in-process as before (ADR-035), which is the only path that
/// can need a Keychain prompt.
public enum ClaudeUsageSource {
    public struct Request: Sendable {
        /// The explicit refresh control: the in-process fallback may prompt.
        public let interactive: Bool
        /// The `claude` Temple's sessions run, or nil while none is known.
        public let claudePath: String?
        /// Whether the in-process fallback may run. Off in a demo (it reads
        /// the real sign-in) and while its breaker is tripped (ADR-035): the
        /// CLI is still asked then, only the fallback waits for a click.
        public let allowKeychain: Bool
        /// Why it may not: true for the breaker, whose skips are misses.
        public let keychainHeldByBreaker: Bool
        /// The five-minute poll: a setup-token's paid read waits out
        /// `setupTokenInterval`. A click or coming back reads at once.
        public let paceSetupToken: Bool

        public init(interactive: Bool, claudePath: String?, allowKeychain: Bool = true,
                    keychainHeldByBreaker: Bool = false, paceSetupToken: Bool = false) {
            self.interactive = interactive
            self.claudePath = claudePath
            self.allowKeychain = allowKeychain
            self.keychainHeldByBreaker = keychainHeldByBreaker
            self.paceSetupToken = paceSetupToken
        }
    }

    /// A setup-token's read is a model request, so the five-minute poll makes
    /// one at most this often, counted from when the last one was sent,
    /// whatever it answered.
    public static let setupTokenInterval: TimeInterval = 15 * 60
    /// When the last paid read was sent, in uptime (a clock set back must
    /// not stretch the interval). Checked and set under the lock, so two
    /// readers can't both pass.
    nonisolated(unsafe) static var quotaRequestedAt: TimeInterval?
    private static let quotaLock = NSLock()
    nonisolated(unsafe) static var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// True, and the time taken, when a paid read may be sent now.
    static func claimQuotaRequest(paced: Bool) -> Bool {
        quotaLock.lock()
        defer { quotaLock.unlock() }
        let now = uptime()
        if paced, let sent = quotaRequestedAt, now - sent < setupTokenInterval { return false }
        quotaRequestedAt = now
        return true
    }

    /// Variables with which Claude Code signs in with something other than
    /// the Keychain login. With one set and no account report, the login
    /// may be another account, so the fallback does not read it.
    /// CLAUDE_CONFIG_DIR is here too: it picks another profile, whose
    /// sign-in the in-process reader cannot tell from the default's.
    static let nonLoginVariables = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN",
                                    "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY",
                                    "CLAUDE_CONFIG_DIR"]

    /// Seams, so tests decide what each step answers.
    nonisolated(unsafe) static var probe: (_ claudePath: String, _ environment: [String: String]) async -> ClaudeUsageProbe.Result = { path, environment in
        // A dispatch queue, not the cooperative pool: the probe blocks for
        // as long as the CLI takes.
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .utility).async {
                done.resume(returning: ClaudeUsageProbe.run(claudePath: path, environment: environment))
            }
        }
    }
    nonisolated(unsafe) static var quotaHeaders: (_ token: String) async -> ClaudeUsageReader.Outcome = { await ClaudeQuotaHeaders.read(token: $0) }
    nonisolated(unsafe) static var keychainRead: (_ interactive: Bool) async -> ClaudeUsageReader.Outcome = { await ClaudeUsageReader.read(interactive: $0) }
    /// Temple's own environment: the one its sessions are started with.
    nonisolated(unsafe) static var environment: () -> [String: String] = { ProcessInfo.processInfo.environment }

    /// How long a probe that ran out of time keeps the CLI from being run
    /// on Temple's own. A locked login Keychain makes Claude Code ask for its
    /// password, so every unattended run would put the prompt up again; the
    /// refresh control, a person's click, runs it whatever the hold.
    public static let stalledProbeHold: TimeInterval = 60 * 60
    /// Until when (uptime) unattended reads skip the CLI.
    nonisolated(unsafe) static var probeHeldUntil: TimeInterval?
    private static let holdLock = NSLock()

    static func probeHeld() -> Bool {
        holdLock.lock()
        defer { holdLock.unlock() }
        guard let until = probeHeldUntil else { return false }
        if uptime() < until { return true }
        probeHeldUntil = nil
        return false
    }

    static func setProbeHold(_ on: Bool) {
        holdLock.lock()
        defer { holdLock.unlock() }
        probeHeldUntil = on ? uptime() + stalledProbeHold : nil
    }

    public static func read(_ request: Request) async -> ClaudeUsageReader.Outcome {
        let environment = environment()
        guard let path = request.claudePath else {
            return await fallback(request, environment: environment, account: nil)
        }
        if !request.interactive, probeHeld() {
            UsageLog.info("claude usage: claude timed out recently (a locked Keychain asks for its password); not run on Temple's own for now")
            return await fallback(request, environment: environment, account: nil)
        }
        var result = await probe(path, environment)
        switch result {
        case .timedOut(let reason, let account):
            setProbeHold(true)
            UsageLog.notice("claude usage: \(reason); claude is not run on Temple's own for \(Int(stalledProbeHold / 60)) minutes")
            result = .failed(reason, account: account)
        case .usage, .noWindows:
            // Only an answer proves the CLI can read its sign-in again.
            setProbeHold(false)
        case .failed:
            break
        }
        switch result {
        case .usage(let usage):
            UsageLog.info("claude credentials: read by claude itself (get_usage)")
            return .usage(usage)
        case .noWindows(let account):
            if account.route == .retryLater {
                UsageLog.info("claude usage: claude reported no windows for its sign-in this time")
                return .endpointFailure(status: nil)
            }
            return await answer(account.route, request: request, environment: environment)
        case .failed(let reason, let account):
            // The account report still decides: a setup-token, an API key or
            // a signed-out CLI is never answered with the Keychain's login.
            if let account, account.route != .retryLater {
                UsageLog.info("claude usage: \(reason); going by its account report")
                return await answer(account.route, request: request, environment: environment)
            }
            UsageLog.info("claude usage: \(reason)")
            return await fallback(request, environment: environment, account: account)
        case .timedOut:
            preconditionFailure("turned into .failed above")
        }
    }

    private static func answer(_ route: ClaudeAccountReport.Route, request: Request,
                               environment: [String: String]) async -> ClaudeUsageReader.Outcome {
        switch route {
        case .setupToken:
            guard let token = environment[ClaudeQuotaHeaders.tokenVariable], !token.isEmpty else {
                return .endpointFailure(status: nil)
            }
            guard claimQuotaRequest(paced: request.paceSetupToken) else {
                UsageLog.info("claude usage: a setup-token is read every \(Int(setupTokenInterval / 60)) minutes; not yet")
                return .notAsked
            }
            UsageLog.info("claude credentials: a setup-token; reading a reply's usage headers")
            return await quotaHeaders(token)
        case .noPlanLimits(let reason): return .noPlanLimits(reason)
        case .signedOut: return .signedOut
        case .retryLater: return .endpointFailure(status: nil)
        }
    }

    /// The in-process read (ADR-035), only where it reads the sign-in the
    /// CLI uses: the CLI reported a login, or reported nothing and nothing
    /// in the environment points elsewhere.
    private static func fallback(_ request: Request, environment: [String: String],
                                 account: ClaudeAccountReport?) async -> ClaudeUsageReader.Outcome {
        guard request.allowKeychain else { return request.keychainHeldByBreaker ? .fallbackHeld : .notAsked }
        // Only a report naming a plan proves the CLI uses the Keychain login,
        // and only the default profile's: another one is never read here.
        if !(environment["CLAUDE_CONFIG_DIR"] ?? "").isEmpty {
            UsageLog.info("claude usage: CLAUDE_CONFIG_DIR names another profile; the Keychain is not read")
            return .endpointFailure(status: nil)
        }
        if account?.subscriptionType == nil,
           let variable = nonLoginVariables.first(where: { !(environment[$0] ?? "").isEmpty }) {
            UsageLog.info("claude usage: \(variable) is set, so the Keychain login may be another account; not read")
            return .endpointFailure(status: nil)
        }
        UsageLog.info("claude usage: reading the sign-in directly")
        return await keychainRead(request.interactive)
    }
}
