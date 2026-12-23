import Foundation
import os
import Security

// Subscription usage for Claude and Codex. Since ADR-059 each CLI is asked
// first (ClaudeUsageProbe.swift, CodexLiveUsage.swift); what is here is the
// fallback when it can't be:
//
//   Claude : live read of the undocumented OAuth usage endpoint
//            (GET api.anthropic.com/api/oauth/usage) using the Claude Code
//            OAuth token from the Keychain / ~/.claude (ADR-035). The only
//            path that can need a Keychain prompt.
//   Codex  : the most recent rate-limit snapshot Codex persists into its
//            rollout logs — free, but only as fresh as the last Codex turn.
//
// Caveat that shapes everything here: the endpoint is undocumented and the
// log shape is Codex's private business; either can change under us. Every
// reader returns nil on any surprise — the meter degrades to absence, never
// to an error surface.

public struct UsageWindow: Equatable, Sendable {
    public let pct: Double
    /// Bounded, so a surprising value from a CLI or a header can never trap
    /// an `Int(_:)` conversion downstream.
    public init(pct: Double) { self.pct = pct.isNaN ? 0 : min(max(pct, 0), 1000) }
}

public struct ScopedUsage: Equatable, Sendable {
    public let label: String
    public let pct: Double
    public init(label: String, pct: Double) {
        self.label = label
        self.pct = UsageWindow(pct: pct).pct
    }
}

/// Which of the card's windows a Codex window of this length is (ADR-059).
/// Only the lengths the card has words for: a month is not "Weekly", nor two
/// hours "5-hour". Used by the live read and the snapshot alike.
public enum CodexWindowLength {
    case fiveHour, weekly

    public init?(minutes: Double) {
        switch minutes {
        case 240...360: self = .fiveHour
        case (6 * 24 * 60)...(8 * 24 * 60): self = .weekly
        default: return nil
        }
    }
}

public struct ClaudeUsage: Equatable, Sendable {
    /// Where a reading came from (ADR-059). The meter paces itself by it:
    /// a setup-token's reading costs a model token, the others nothing.
    public enum Source: Equatable, Sendable {
        /// Claude Code's own `get_usage`.
        case claudeCode
        /// A setup-token's one-token request, read from the reply's headers.
        case quotaHeaders
        /// The usage endpoint, with the token Temple read itself (ADR-035).
        case endpoint
    }

    public let plan: String?
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    public let scoped: [ScopedUsage]
    /// Extra-usage credit spend, when enabled (pct of the monthly limit).
    public let creditsPct: Double?
    public let source: Source

    public init(plan: String?, fiveHour: UsageWindow?, weekly: UsageWindow?,
                scoped: [ScopedUsage], creditsPct: Double?, source: Source = .endpoint) {
        self.plan = plan
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.scoped = scoped
        self.creditsPct = creditsPct
        self.source = source
    }
}

public struct CodexUsage: Equatable, Sendable {
    public let plan: String?
    /// When the snapshot was written (the rollout file's mtime); nil for a
    /// live read, which is as of now.
    public let capturedAt: Date?
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?
    /// Read from Codex just now (`account/rateLimits/read`), not from the
    /// last turn's snapshot in its logs.
    public let live: Bool

    public init(plan: String?, capturedAt: Date?,
                fiveHour: UsageWindow?, weekly: UsageWindow?, live: Bool = false) {
        self.plan = plan
        self.capturedAt = capturedAt
        self.fiveHour = fiveHour
        self.weekly = weekly
        self.live = live
    }
}

// MARK: - Claude (live endpoint)

public enum ClaudeUsageReader {
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    /// The endpoint 401s/429s without a claude-code User-Agent; only the
    /// shape matters, not the exact version.
    static let userAgent = "claude-code/2.1.201"
    static let keychainService = "Claude Code-credentials"

    public enum Outcome: Equatable, Sendable {
        /// No token anywhere: no Keychain item carries one and there is no
        /// credentials file. The caller stops asking for the rest of the run
        /// (a sign-in lands in the Keychain without any action here, and the
        /// refresh control re-arms it).
        case noCredentials
        /// A token exists but Temple may not read it without a Keychain
        /// prompt, and this read was not allowed to raise one. Only an
        /// explicit refresh (interactive) can clear it; the card says so.
        case needsPermission
        /// Had a token, endpoint didn't answer usefully — retry later, this
        /// path never prompts anyone. `status` is the HTTP status, nil when
        /// the request never got an answer; 200 means the body did not parse.
        case endpointFailure(status: Int?)
        /// The endpoint said 401: the token is expired or revoked, and only a
        /// new Claude Code sign-in will change that. Retrying is free but
        /// pointless, and the user needs to be told which.
        case unauthorized
        /// The endpoint said 429: it is rate-limited server-side, so the
        /// caller should back off well past the normal poll interval.
        case rateLimited
        case usage(ClaudeUsage)
        /// Claude Code says its sign-in is an API key, or another provider
        /// than Anthropic: there are no plan limits to show (ADR-059).
        case noPlanLimits(NoPlanLimitsReason)
        /// Claude Code says it is not signed in. Unlike `noCredentials`, this
        /// came from the CLI, which never prompts, so polls carry on and a
        /// sign-in shows up by itself.
        case signedOut
        /// Deliberately not asked this time (a setup-token's paced read, a
        /// demo's fallback): not a miss.
        case notAsked
        /// The CLI could not be asked and the in-process fallback was held
        /// back (its breaker, ADR-035): a miss, as a skipped poll is.
        case fallbackHeld

        /// True for every outcome that came back from the endpoint or from
        /// Claude Code — the sign-in was read, whatever the answer.
        public var credentialsWereRead: Bool {
            switch self {
            case .usage, .unauthorized, .rateLimited, .endpointFailure, .noPlanLimits, .signedOut: return true
            case .noCredentials, .needsPermission, .notAsked, .fallbackHeld: return false
            }
        }
    }

    /// `interactive` allows the Keychain prompt. Unattended polls pass false:
    /// an item Temple may not read then fails instead of prompting, and the
    /// prompt is raised only by the explicit refresh control, where the
    /// user is looking.
    ///
    /// Unattended polls reuse the token the last lookup found until it
    /// nears its own expiry or the endpoint refuses it, rather than reading
    /// the Keychain every five minutes. Every read is a chance to need a
    /// prompt, and a grant does not last: a one-time "Allow" is spent by the
    /// read it answers, and "Always Allow" is gone the next time Claude Code
    /// rewrites the item on a token refresh (2026-10-02/05 in usage.log,
    /// each loss within minutes of the old token's expiry). Seen 2026-10-02
    /// and 10-15: the click's read was allowed, the poll two seconds later
    /// read again and was refused, and the user was asked twice.
    ///
    /// The click never reuses: it is the user asking for now, and a new
    /// sign-in must not wait out the old token's lifetime. What it reads
    /// replaces what was kept, and a click that reads nothing leaves nothing
    /// kept — a token from before an account change must not outlive the
    /// click that failed to find the new one.
    public static func read(interactive: Bool) async -> Outcome {
        var refused: String?
        if interactive {
            forgetReusableCredentials()
        } else if let cached = reusableCredentials() {
            UsageLog.info("claude credentials: reusing the token read earlier; \(expiryDescription(cached.expiresAt))")
            let outcome = await fetchUsage(cached)
            guard case .unauthorized = outcome else { return outcome }
            // Refused: the CLI may already have refreshed it, so the store
            // is read now rather than reporting a dead sign-in for a poll.
            forget(cached)
            refused = cached.token
            UsageLog.info("claude credentials: the reused token was refused (401); reading the keychain again")
        }
        switch await loadCredentials(interactive: interactive) {
        case .found(let creds):
            // The store still holds the token the endpoint just refused:
            // that is the answer, and asking again would only repeat it.
            if creds.token == refused { return .unauthorized }
            let outcome = await fetchUsage(creds)
            // A refused token is never kept: a later poll must read the
            // store again, or a new sign-in would go unseen.
            if case .unauthorized = outcome { forget(creds) } else { remember(creds) }
            return outcome
        case .needsPermission: return .needsPermission
        case .none: return .noCredentials
        }
    }

    /// The endpoint, replaceable so tests can answer without the network.
    nonisolated(unsafe) static var fetchUsage: (Credentials) async -> Outcome = { await fetch(with: $0) }

    // MARK: Token reuse

    /// A token this close to its expiry is read again: Claude Code refreshes
    /// the item shortly before the old one lapses (usage.log, 2026-10-02:
    /// the last good read at "expires in 6m", the rewrite a few minutes on).
    static let reuseMargin: TimeInterval = 5 * 60
    /// How long a token with no recorded expiry is kept. Claude Code always
    /// writes one; a store without it gives no other sign of going stale, so
    /// this bounds how long an account change can go unseen by the polls —
    /// an hour, at the cost of one Keychain read an hour.
    static let reuseWithoutExpiry: TimeInterval = 60 * 60
    private static let reusable = OSAllocatedUnfairLock<(creds: Credentials, readAt: Date)?>(initialState: nil)

    static func reusableCredentials(now: Date = Date()) -> Credentials? {
        reusable.withLock { kept in
            guard let entry = kept else { return nil }
            let fresh = expiryDate(entry.creds.expiresAt).map { $0.timeIntervalSince(now) > reuseMargin }
                ?? (now.timeIntervalSince(entry.readAt) < reuseWithoutExpiry)
            if fresh { return entry.creds }
            kept = nil
            return nil
        }
    }

    private static func remember(_ creds: Credentials, now: Date = Date()) {
        reusable.withLock { $0 = (creds, now) }
    }

    /// Only the token that was refused: a read that finished in between may
    /// have put a newer one there.
    private static func forget(_ creds: Credentials) {
        reusable.withLock { if $0?.creds.token == creds.token { $0 = nil } }
    }

    static func forgetReusableCredentials() {
        reusable.withLock { $0 = nil }
    }

    /// Tests: keep a token as if it had been read at `readAt`.
    static func rememberForTesting(_ creds: Credentials, readAt: Date) {
        remember(creds, now: readAt)
    }

    private static func fetch(with creds: Credentials) async -> Outcome {
        var request = URLRequest(url: usageURL, timeoutInterval: 15)
        request.setValue("Bearer \(creds.token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode
        else { return .endpointFailure(status: nil) }
        switch status {
        case 200:
            guard let usage = parse(data, plan: creds.plan) else {
                UsageLog.info("claude usage: 200 but the body did not parse (\(data.count) bytes)")
                return .endpointFailure(status: 200)
            }
            return .usage(usage)
        case 401: return .unauthorized
        case 429: return .rateLimited
        default: return .endpointFailure(status: status)
        }
    }

    /// Pure mapping of the endpoint's JSON — tolerant: absent fields drop out.
    /// Claude Code's `get_usage` answers `rate_limits` in the same shape.
    public static func parse(_ data: Data, plan: String?, source: ClaudeUsage.Source = .endpoint) -> ClaudeUsage? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }

        func window(_ any: Any?) -> UsageWindow? {
            // No figure, no reading: a missing utilization is not 0%.
            guard let dict = any as? [String: Any], let pct = dict["utilization"] as? Double else { return nil }
            return UsageWindow(pct: pct)
        }

        // Model/surface-scoped caps (e.g. Fable) live only in `limits[]`.
        var scoped: [ScopedUsage] = []
        for limit in root["limits"] as? [[String: Any]] ?? [] {
            guard let kind = limit["kind"] as? String, kind.hasSuffix("_scoped") else { continue }
            let scope = limit["scope"] as? [String: Any]
            let model = (scope?["model"] as? [String: Any])?["display_name"] as? String
            let label = model ?? (scope?["surface"] as? String) ?? "scoped"
            scoped.append(ScopedUsage(label: label, pct: (limit["percent"] as? Double) ?? 0))
        }

        var creditsPct: Double?
        if let extra = root["extra_usage"] as? [String: Any],
           extra["is_enabled"] as? Bool == true {
            creditsPct = UsageWindow(pct: (extra["utilization"] as? Double) ?? 0).pct
        }

        return ClaudeUsage(plan: plan,
                           fiveHour: window(root["five_hour"]),
                           weekly: window(root["seven_day"]),
                           scoped: scoped,
                           creditsPct: creditsPct,
                           source: source)
    }

    // MARK: Credentials

    struct Credentials: Sendable {
        let token: String
        let expiresAt: Double?
        let plan: String?
    }

    enum CredentialLookup {
        case found(Credentials)
        /// At least one item carries a token but reading it needs a prompt
        /// this lookup was not allowed to raise.
        case needsPermission
        case none
    }

    /// The Claude Code OAuth token: Keychain first (the CLI refreshes it in
    /// place there), file fallback. Claude Code leaves token-less STUB items
    /// behind under the same service name, and a plain service lookup can
    /// return a stub — so enumerate the service variants and take the most
    /// recently written item that actually carries a token.
    ///
    /// Newest first, and the walk stops at the first token: every item read
    /// can be its own Keychain prompt, and the stubs are long-lived. Seen
    /// 2026-10-02: two July stubs ahead of the live item meant three prompts
    /// per click, the user approved the two that held nothing, and the one
    /// with the token was refused. An item that needs a prompt also stops
    /// the walk: falling back to an older item would answer with a token
    /// the CLI no longer refreshes, and after a Deny it would raise the next
    /// dialog behind the one just refused.
    ///
    /// In-process through the Security framework, not the `security` CLI:
    /// the CLI's Keychain prompts are attributed to `security`, so "Always
    /// Allow" never sticks to Temple, and a child blocked on an unanswered
    /// prompt needed a runner with deadlines, signals and pid races to keep
    /// it from freezing the meter for the life of the process. Here the
    /// prompt is Temple's own, and unattended polls disable it outright.
    /// The Security framework calls the lookup makes, as one replaceable
    /// unit: tests inject failures (a switch that cannot be set, a getter
    /// that fails) and prove no Keychain query follows.
    struct KeychainAccess {
        var setInteractionAllowed: (Bool) -> OSStatus
        var interactionAllowed: () -> Bool?
        var copyMatching: (CFDictionary) -> (status: OSStatus, result: CFTypeRef?)
        var credentialsFile: URL

        static let live = KeychainAccess(
            setInteractionAllowed: { setKeychainInteractionAllowed($0) },
            interactionAllowed: { keychainInteractionAllowed() },
            copyMatching: { query in
                var result: CFTypeRef?
                let status = SecItemCopyMatching(query, &result)
                return (status, result)
            },
            credentialsFile: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".claude/.credentials.json"))
    }
    nonisolated(unsafe) static var keychain = KeychainAccess.live

    /// Every lookup runs here, one at a time: the interaction switch below
    /// is process-wide, and two lookups with different policies interleaved
    /// would set each other's. The model's in-flight guard is not relied on.
    private static let lookupQueue = DispatchQueue(label: "com.sriramb.temple.claude-credentials", qos: .utility)

    static func loadCredentials(interactive: Bool) async -> CredentialLookup {
        await withCheckedContinuation { continuation in
            lookupQueue.async { continuation.resume(returning: lookupCredentials(interactive: interactive)) }
        }
    }

    private static func lookupCredentials(interactive: Bool) -> CredentialLookup {
        // Process-wide, so it is set for exactly this lookup and put back
        // the way it was. Deprecated, and the only switch that applies to
        // login-keychain items — the per-query kSecUseAuthenticationUI
        // covers the data-protection keychain alone (SecItem.h).
        //
        // An unattended lookup that cannot establish "no prompts" does
        // not read at all: a read that might prompt is the failure this
        // whole path exists to prevent. It reports the same state a
        // denied item does, so the card sends the user to the one control
        // that may ask. The interactive lookup is the user's own click;
        // it proceeds, and puts the switch back to the system default if
        // the previous value could not be read.
        let previous = keychain.interactionAllowed()
        if previous == nil, !interactive {
            UsageLog.notice("claude credentials: could not read the keychain interaction setting; not reading unattended")
            return .needsPermission
        }
        let set = keychain.setInteractionAllowed(interactive)
        if set != errSecSuccess {
            UsageLog.notice("claude credentials: could not set keychain interaction to \(interactive) (OSStatus \(set))\(interactive ? "" : "; not reading unattended")")
            if !interactive { return .needsPermission }
        }
        defer { _ = keychain.setInteractionAllowed(previous ?? true) }

        // Attributes only — never touches a secret, never prompts.
        let listQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var candidates: [(service: String, account: String, modified: Date?)] = []
        let listing = keychain.copyMatching(listQuery as CFDictionary)
        if listing.status == errSecSuccess, let items = listing.result as? [[String: Any]] {
            for item in items {
                guard let service = item[kSecAttrService as String] as? String,
                      service.hasPrefix(keychainService) else { continue }
                candidates.append((service, item[kSecAttrAccount as String] as? String ?? "",
                                   item[kSecAttrModificationDate as String] as? Date))
            }
        }
        // The CLI rewrites the live item in place on every token refresh;
        // stubs keep the date they were left behind. Undated items go last.
        candidates.sort { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
        if candidates.isEmpty { candidates.append((keychainService, "", nil)) }

        var tokenless = 0
        for (service, account, _) in candidates {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecMatchLimit as String: kSecMatchLimitOne,
                kSecReturnData as String: true,
            ]
            if !account.isEmpty { query[kSecAttrAccount as String] = account }
            let answer = keychain.copyMatching(query as CFDictionary)
            switch answer.status {
            case errSecSuccess:
                guard let data = answer.result as? Data, let creds = parseCredentials(data) else {
                    tokenless += 1
                    continue
                }
                // Which item won, and whether its token is already past its
                // own expiry, is the fact a dead meter turns on — and the
                // model never sees it. One line per read; never the token,
                // never the account (a username or address). The service
                // name is a fixed label plus an opaque suffix.
                UsageLog.info("claude credentials: keychain item \(service) chosen, newest with a token (\(candidates.count) enumerated, \(tokenless) newer without one); \(expiryDescription(creds.expiresAt))")
                return .found(creds)
            case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
                // A transition worth keeping: notice level persists, info does not.
                UsageLog.notice("claude credentials: keychain item \(service) needs a prompt Temple was \(interactive ? "denied (OSStatus \(answer.status))" : "not allowed to raise") (\(candidates.count) enumerated, \(tokenless) newer without a token); the explicit refresh control asks")
                return .needsPermission
            default:
                continue
            }
        }

        // ~/.claude/.credentials.json — the canonical store off-macOS.
        guard let data = try? Data(contentsOf: keychain.credentialsFile), let creds = parseCredentials(data) else {
            UsageLog.notice("claude credentials: none — \(candidates.count) keychain item(s) enumerated, none with a token, and no credentials file")
            return .none
        }
        UsageLog.info("claude credentials: from ~/.claude/.credentials.json; \(expiryDescription(creds.expiresAt))")
        return .found(creds)
    }

    /// Long deprecated (the header says 10.10) and still the only switch that
    /// governs prompts for login-keychain items. Wrapped so the one
    /// deprecation lives here, with the reason. The status is returned, not
    /// swallowed: a set that failed means an unattended poll could prompt.
    @available(macOS, deprecated: 10.10, message: "the only interaction switch that applies to login-keychain items")
    private static func setKeychainInteractionAllowed(_ allowed: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(allowed)
    }

    /// nil when the setting could not be read; the caller decides what that
    /// means for the lookup at hand.
    @available(macOS, deprecated: 10.10, message: "paired with the setter above")
    private static func keychainInteractionAllowed() -> Bool? {
        var allowed: DarwinBoolean = true
        return SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess ? allowed.boolValue : nil
    }

    /// "expires in 3h 12m" / "expired 2d 4h ago" / "no expiry recorded".
    /// Claude Code writes `expiresAt` in epoch milliseconds; a value small
    /// enough to be seconds is read as seconds.
    static func expiryDescription(_ expiresAt: Double?, now: Date = Date()) -> String {
        guard let expiry = expiryDate(expiresAt) else { return "no expiry recorded" }
        let delta = expiry.timeIntervalSince(now)
        let magnitude = abs(delta)
        let text: String
        switch magnitude {
        case ..<3600: text = "\(Int(magnitude / 60))m"
        case ..<86_400: text = "\(Int(magnitude / 3600))h \(Int(magnitude.truncatingRemainder(dividingBy: 3600) / 60))m"
        default: text = "\(Int(magnitude / 86_400))d \(Int(magnitude.truncatingRemainder(dividingBy: 86_400) / 3600))h"
        }
        return delta >= 0 ? "expires in \(text)" : "expired \(text) ago"
    }

    static func expiryDate(_ expiresAt: Double?) -> Date? {
        guard let expiresAt else { return nil }
        return Date(timeIntervalSince1970: expiresAt > 1e11 ? expiresAt / 1000 : expiresAt)
    }

    /// Pure: the `claudeAiOauth` payload both credential stores carry.
    static func parseCredentials(_ data: Data) -> Credentials? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let oauth = root["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String, !token.isEmpty
        else { return nil }
        return Credentials(token: token,
                           expiresAt: oauth["expiresAt"] as? Double,
                           plan: oauth["subscriptionType"] as? String)
    }

}

// MARK: - Codex (rollout-log snapshot)

public enum CodexUsageReader {
    /// The demo's store first, so `make demo` stays inside its fake store;
    /// then CODEX_HOME, the home the live read asks about (ADR-059), so a
    /// fallback never shows another profile's snapshot.
    public static func defaultSessionsRoot() -> URL {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["TEMPLE_CODEX_ROOT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".codex", isDirectory: true)
        return base.appendingPathComponent("sessions", isDirectory: true)
    }

    public static func read(sessionsRoot: URL = defaultSessionsRoot()) -> CodexUsage? {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: sessionsRoot,
                                             includingPropertiesForKeys: [.contentModificationDateKey])
        else { return nil }

        var files: [(url: URL, mtime: Date)] = []
        for case let url as URL in enumerator
        where url.pathExtension == "jsonl" || CodexFormat.isCompressed(path: url.path) {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            files.append((url, mtime))
        }
        files.sort { $0.mtime > $1.mtime }

        for (url, mtime) in files.prefix(25) {
            guard let text = text(of: url) else { continue }
            if let usage = latestSnapshot(inFileText: text, capturedAt: mtime) {
                return usage
            }
        }
        return nil
    }

    /// A rollout's text; nil when it can't be read whole. After a week
    /// without Codex every rollout is a compressed one.
    private static func text(of url: URL) -> String? {
        guard CodexFormat.isCompressed(path: url.path) else { return try? String(contentsOf: url, encoding: .utf8) }
        return (try? ZstdFile.contents(of: url)).flatMap { String(data: $0, encoding: .utf8) }
    }

    /// The LAST rate-limits record in the file (the most recent turn) — pure.
    public static func latestSnapshot(inFileText text: String, capturedAt: Date?) -> CodexUsage? {
        var last: [String: Any]?
        for line in text.split(separator: "\n") {
            guard line.contains("\"rate_limits\""),
                  let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)),
                  let limits = findRateLimits(obj) else { continue }
            last = limits
        }
        guard let last else { return nil }

        // Bucket by each window's own duration, NOT by slot: `primary` and
        // `secondary` are just slots, and OpenAI has changed what lives in
        // them mid-session (2026-07-12: dropped the 5h cap server-side, the
        // weekly window moved into `primary`). Positional reads rendered the
        // weekly figure as a 5-hour window "resetting in 6 days".
        var fiveHour: UsageWindow?
        var weekly: UsageWindow?
        for slot in ["primary", "secondary"] {
            guard let window = last[slot] as? [String: Any] else { continue }
            guard let pct = window["used_percent"] as? Double else { continue }
            switch (window["window_minutes"] as? Double).flatMap(CodexWindowLength.init(minutes:)) {
            case .fiveHour?: fiveHour = UsageWindow(pct: pct)
            case .weekly?: weekly = UsageWindow(pct: pct)
            case nil: continue
            }
        }
        guard fiveHour != nil || weekly != nil else { return nil }
        return CodexUsage(plan: last["plan_type"] as? String,
                          capturedAt: capturedAt,
                          fiveHour: fiveHour, weekly: weekly)
    }

    /// Depth-first search for a `rate_limits` object anywhere in the record.
    private static func findRateLimits(_ any: Any) -> [String: Any]? {
        guard let dict = any as? [String: Any] else {
            if let array = any as? [Any] {
                for element in array {
                    if let found = findRateLimits(element) { return found }
                }
            }
            return nil
        }
        if let limits = dict["rate_limits"] as? [String: Any] { return limits }
        for value in dict.values {
            if let found = findRateLimits(value) { return found }
        }
        return nil
    }
}
