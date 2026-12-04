import Foundation

// Gemini subscription usage, as the Antigravity CLI reports it (ADR-047).
//
// Temple asks `agy usage --json` (agy 1.5.22+), which reads the account's
// quota without starting a conversation or spending any. agy reads its own
// sign-in, so Temple never touches agy's Keychain item or token, and never
// speaks to Google's quota endpoint itself: the same rule as the toolchain,
// run the binary and report what it says. ccmeter reads the endpoint first
// and falls back to agy; Temple only does the second half.
//
// What agy answers (1.5.24, seen 2026-12-04):
//   a Google AI plan  {"status":"SUCCESS","command":{"name":"usage","data":
//                     {"groups":[{"name":"Gemini Models","buckets":[{"window":
//                     "weekly","remaining_fraction":0.97,...},{"window":"5h",...}]},
//                     {"name":"Claude and GPT models",...}]}}} on stdout
//   signed out        "Error: Please sign in to view account usage. ..." on stderr
//   Google Workspace  "Error: no quota summary is available for this account"
//   agy before 1.5.22 no `usage` subcommand: help text or an unknown command
//
// Like the other readers, every surprise degrades to absence.

public struct GeminiQuotaGroup: Equatable, Sendable {
    /// agy's own name for it: "Gemini Models", "Claude and GPT models".
    public let name: String
    public let fiveHour: UsageWindow?
    public let weekly: UsageWindow?

    public init(name: String, fiveHour: UsageWindow?, weekly: UsageWindow?) {
        self.name = name
        self.fiveHour = fiveHour
        self.weekly = weekly
    }

    /// The Gemini group: the plan's own models, shown even when untouched.
    public var isGemini: Bool { name.lowercased().hasPrefix("gemini") }

    /// Any of it spent. The other groups (Claude and GPT through Antigravity)
    /// show only then, as in ccmeter: an untouched group is two rows of 0%.
    public var isUsed: Bool { (fiveHour?.pct ?? 0) > 0 || (weekly?.pct ?? 0) > 0 }
}

public struct GeminiUsage: Equatable, Sendable {
    /// In agy's order, which puts the Gemini group first.
    public let groups: [GeminiQuotaGroup]

    public init(groups: [GeminiQuotaGroup]) { self.groups = groups }

    /// The groups worth a row: Gemini's, and any other that has been used.
    public var shownGroups: [GeminiQuotaGroup] { groups.filter { $0.isGemini || $0.isUsed } }
}

public enum GeminiUsageReader {
    public enum Outcome: Equatable, Sendable {
        case usage(GeminiUsage)
        /// agy can't read its sign-in: signed out, or it tried to open a
        /// browser sign-in and Temple stopped it.
        case notSignedIn
        /// The sign-in has no 5-hour or weekly windows to show (a Google
        /// Workspace account), or agy listed none.
        case noQuotaWindows
        /// No usable answer: an agy without the subcommand, a timeout, a
        /// launch failure. The reason is for the log.
        case failed(String)
    }

    /// agy takes a second or two; a cold start longer.
    static let timeout: TimeInterval = 20

    /// Run `agy usage --json` with the agy at `agyPath`. Blocks for as long
    /// as agy takes: call it off the main thread.
    ///
    /// agy 1.5.24 says "Please sign in" and exits when it can't read its
    /// sign-in, but older ones, and ccmeter's notes say possibly agy outside
    /// ssh, start a Google sign-in instead: they `open` a browser tab and
    /// wait. A poll every five minutes must never do that. `agy usage` has no
    /// reason to open anything, so `open` and `xdg-open` stubs first on its
    /// PATH record the attempt and stop agy, and the answer is `.notSignedIn`.
    public static func read(agyPath: String) -> Outcome {
        let fm = FileManager.default
        let guardDir = fm.temporaryDirectory.appendingPathComponent("temple-agy-usage-\(UUID().uuidString)", isDirectory: true)
        let marker = guardDir.appendingPathComponent("sign-in-attempted")
        defer { try? fm.removeItem(at: guardDir) }
        do {
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true)
            for opener in ["open", "xdg-open"] {
                let stub = guardDir.appendingPathComponent(opener)
                let script = "#!/bin/sh\n: > '\(marker.path)'\nkill \"$PPID\" 2>/dev/null\nexit 0\n"
                try script.write(to: stub, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            }
        } catch {
            return .failed("could not prepare the sign-in guard: \(error.localizedDescription)")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = guardDir.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")

        let result: CommandCapture.Result
        do {
            result = try CommandCapture.launch(agyPath, ["usage", "--json"], timeout: timeout,
                                               environment: environment, currentDirectory: guardDir,
                                               exitGrace: 0.3)
        } catch {
            return .failed("agy could not be launched: \(error)")
        }
        if fm.fileExists(atPath: marker.path) { return .notSignedIn }
        let outcome = parse(result.output)
        if result.timedOut, case .failed = outcome { return .failed("agy usage did not answer within \(Int(timeout))s") }
        return outcome
    }

    /// What agy's output says. stdout and stderr arrive interleaved
    /// (`CommandCapture`): the JSON envelope is one line, agy's own errors
    /// are lines starting "Error:".
    public static func parse(_ output: String) -> Outcome {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        for line in lines where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let status = object["status"] as? String else { continue }
            guard status == "SUCCESS" else {
                return classify(error: (object["error"] as? String) ?? status)
            }
            guard let command = object["command"] as? [String: Any], command["name"] as? String == "usage",
                  let data = command["data"] as? [String: Any],
                  let rawGroups = data["groups"] as? [Any] else { continue }
            let groups = rawGroups.compactMap(group)
            return groups.isEmpty ? .noQuotaWindows : .usage(GeminiUsage(groups: groups))
        }
        if let error = lines.first(where: { $0.lowercased().hasPrefix("error:") }) {
            return classify(error: String(error.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces))
        }
        return .failed(lines.first.map { "agy usage gave no JSON: \($0.prefix(140))" } ?? "agy usage printed nothing")
    }

    /// agy 1.5.24's words: `agy usage` says "Please sign in to view account
    /// usage", print mode "authentication required".
    static func classify(error: String) -> Outcome {
        let lower = error.lowercased()
        if lower.contains("please sign in") || lower.contains("authentication required") { return .notSignedIn }
        if lower.contains("no quota summary") { return .noQuotaWindows }
        return .failed("agy usage: \(error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error)")
    }

    /// One group, with a used-percent per window; nil when it has neither a
    /// 5-hour nor a weekly window (a Workspace account's per-model buckets).
    static func group(_ any: Any) -> GeminiQuotaGroup? {
        guard let dict = any as? [String: Any] else { return nil }
        let buckets = (dict["buckets"] as? [[String: Any]]) ?? []
        func window(_ name: String) -> UsageWindow? {
            guard let bucket = buckets.first(where: { $0["window"] as? String == name }),
                  let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue,
                  remaining.isFinite else { return nil }
            return UsageWindow(pct: min(100, max(0, (1 - remaining) * 100)))
        }
        let fiveHour = window("5h"), weekly = window("weekly")
        guard fiveHour != nil || weekly != nil else { return nil }
        return GeminiQuotaGroup(name: (dict["name"] as? String) ?? "Gemini", fiveHour: fiveHour, weekly: weekly)
    }
}
