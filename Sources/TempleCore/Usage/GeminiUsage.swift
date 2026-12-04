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
        /// agy says the sign-in has no 5-hour or weekly windows (a Google
        /// Workspace account): affirmative, not a guess from odd output.
        case noQuotaWindows
        /// No answer this agy can give: no `usage` subcommand (before
        /// 1.5.22), or it would not start. Repeats until agy changes.
        case unsupported(String)
        /// No usable answer this time: a timeout, a crash, output that did
        /// not parse. May not repeat.
        case failed(String)
    }

    /// agy takes a second or two; a cold start longer.
    static let timeout: TimeInterval = 20
    /// The stubs' only channel back: where they record an attempt.
    static let markerVariable = "TEMPLE_AGY_SIGN_IN_ATTEMPT"

    /// Run `agy usage --json` with the agy at `agyPath`. Blocks for as long
    /// as agy takes: call it from a dispatch queue.
    ///
    /// agy 1.5.24 says "Please sign in" and exits when it can't read its
    /// sign-in, but older ones, and per ccmeter possibly agy outside ssh,
    /// open a Google sign-in in a browser and wait. A poll must never do
    /// that. agy opens URLs by running `open` (`xdg-open` on Linux) found on
    /// its PATH (Go's pkg/browser; seen in the 1.5.24 binary), and `agy
    /// usage` has no reason to open anything, so stubs first on its PATH
    /// record the attempt and do nothing else; the runner then stops the agy
    /// it launched. An agy that ran `/usr/bin/open` by path would get past
    /// them; none does today.
    public static func read(agyPath: String) -> Outcome {
        let fm = FileManager.default
        // A PATH entry can't hold a colon; the system temporary folder never
        // does, but a TMPDIR could.
        var base = fm.temporaryDirectory
        if base.path.contains(":") { base = URL(fileURLWithPath: "/private/tmp", isDirectory: true) }
        let guardDir = base.appendingPathComponent("temple-agy-usage-\(UUID().uuidString)", isDirectory: true)
        let marker = guardDir.appendingPathComponent("sign-in-attempted")
        defer { try? fm.removeItem(at: guardDir) }
        do {
            try fm.createDirectory(at: guardDir, withIntermediateDirectories: true)
            for opener in ["open", "xdg-open"] {
                let stub = guardDir.appendingPathComponent(opener)
                // The marker's path comes in the environment, never spliced
                // into the script.
                try "#!/bin/sh\n: > \"$\(markerVariable)\"\nexit 0\n".write(to: stub, atomically: true, encoding: .utf8)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
            }
        } catch {
            return .failed("could not prepare the sign-in guard: \(error.localizedDescription)")
        }
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = guardDir.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
        environment[markerVariable] = marker.path

        let result: SupervisedCommand.Result
        do {
            result = try SupervisedCommand.run(agyPath, ["usage", "--json"], timeout: timeout,
                                               environment: environment, currentDirectory: guardDir,
                                               stop: { fm.fileExists(atPath: marker.path) })
        } catch {
            return .unsupported("agy could not be started: \(error.localizedDescription)")
        }
        if result.stopped { return .notSignedIn }
        if result.timedOut { return .failed("agy usage did not answer within \(Int(timeout))s") }
        if result.truncated { return .failed("agy usage wrote more than expected") }
        let (outcome, fromSuccessEnvelope) = parseDetailed(result.output)
        // A success envelope counts only from an agy that ended well. Its own
        // errors (exit 1, "Error: …") are answers whatever the status.
        if fromSuccessEnvelope, result.status != 0 {
            return .failed("agy usage printed a reply but exited \(result.status.map(String.init) ?? "abnormally")")
        }
        return outcome
    }

    /// The first agy with `agy usage` (ccmeter, 2026-12-04). An older one is
    /// never run for usage: what it makes of `usage --json` is unknown, and
    /// it might take "usage" for a prompt.
    public static let minimumVersion = [1, 5, 22]

    /// Whether `version` (agy's `--version`, e.g. "1.5.24" or "agy 1.5.24")
    /// has `usage`; nil when it can't be read, which the caller treats as a
    /// yes: the guard and the parser still stand.
    public static func supportsUsage(version: String) -> Bool? {
        guard let range = version.range(of: #"\d+\.\d+\.\d+"#, options: .regularExpression) else { return nil }
        let parts = version[range].split(separator: ".").compactMap { Int($0) }
        return !parts.lexicographicallyPrecedes(minimumVersion)
    }

    /// What agy's output says. stdout and stderr arrive interleaved: the
    /// JSON envelope is one line, agy's own errors are lines starting
    /// "Error:".
    public static func parse(_ output: String) -> Outcome { parseDetailed(output).outcome }

    /// The outcome, and whether it came from a SUCCESS envelope (which only
    /// a clean exit may stand behind).
    static func parseDetailed(_ output: String) -> (outcome: Outcome, fromSuccessEnvelope: Bool) {
        let (outcome, success) = parseEnvelope(output)
        return (outcome, success)
    }

    private static func parseEnvelope(_ output: String) -> (Outcome, Bool) {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        for line in lines where line.hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let status = object["status"] as? String else { continue }
            guard status == "SUCCESS" else {
                return (classify(error: (object["error"] as? String) ?? status), false)
            }
            guard let command = object["command"] as? [String: Any], command["name"] as? String == "usage" else { continue }
            guard let data = command["data"] as? [String: Any], let rawGroups = data["groups"] as? [Any] else {
                return (.failed("agy usage replied without a list of groups"), true)
            }
            var groups: [GeminiQuotaGroup] = []
            for raw in rawGroups {
                switch group(raw) {
                case .some(.some(let group)): groups.append(group)
                case .some(.none): continue                      // no windows: a Workspace group
                case .none: return (.failed("agy usage listed a group it did not describe"), true)
                }
            }
            // No windows only from groups that were all well formed and
            // windowless (a Workspace account's): affirmative, not a guess.
            if groups.isEmpty, rawGroups.isEmpty { return (.failed("agy usage listed no groups"), true) }
            return (groups.isEmpty ? .noQuotaWindows : .usage(GeminiUsage(groups: groups)), true)
        }
        if let error = lines.first(where: { $0.lowercased().hasPrefix("error:") }) {
            return (classify(error: String(error.dropFirst("error:".count)).trimmingCharacters(in: .whitespaces)), false)
        }
        // Help text: an agy without `usage`. Anything else (silence, broken
        // JSON) may not repeat.
        if lines.first(where: { !$0.isEmpty })?.lowercased().hasPrefix("usage:") == true {
            return (.unsupported("agy printed its help, not usage"), false)
        }
        return (.failed(lines.first.map { "agy usage gave no JSON: \($0.prefix(140))" } ?? "agy usage printed nothing"), false)
    }

    /// agy 1.5.24's words: `agy usage` says "Please sign in to view account
    /// usage", print mode "authentication required".
    static func classify(error: String) -> Outcome {
        let lower = error.lowercased()
        if lower.contains("please sign in") || lower.contains("authentication required") { return .notSignedIn }
        if lower.contains("no quota summary") { return .noQuotaWindows }
        if lower.contains("unknown command") || lower.contains("unknown flag") {
            return .unsupported("agy usage: \(error)")
        }
        return .failed("agy usage: \(error.split(whereSeparator: \.isNewline).first.map(String.init) ?? error)")
    }

    /// One group, with a used-percent per window. `.some(nil)`: a well-formed
    /// group with neither a 5-hour nor a weekly bucket (a Workspace account's
    /// per-model buckets). `nil`: malformed (not an object, no list of
    /// buckets, a window with no fraction, a boolean, out of 0...1), which is
    /// a failed read, not an empty one.
    static func group(_ any: Any) -> GeminiQuotaGroup?? {
        guard let dict = any as? [String: Any], let buckets = dict["buckets"] as? [[String: Any]] else { return nil }
        var malformed = false
        func window(_ name: String) -> UsageWindow? {
            guard let bucket = buckets.first(where: { $0["window"] as? String == name }) else { return nil }
            guard let number = bucket["remaining_fraction"] as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  (0...1).contains(number.doubleValue) else {
                malformed = true
                return nil
            }
            return UsageWindow(pct: (1 - number.doubleValue) * 100)
        }
        let fiveHour = window("5h"), weekly = window("weekly")
        // A windowless group drops good figures as another account's, so it
        // must look like one: every bucket an object with a real fraction
        // (a Workspace account's per-model buckets), not `{}`.
        let described = buckets.allSatisfy { bucket in
            guard let number = bucket["remaining_fraction"] as? NSNumber else { return false }
            return CFGetTypeID(number) != CFBooleanGetTypeID() && (0...1).contains(number.doubleValue)
        }
        if malformed || !described { return nil }
        guard fiveHour != nil || weekly != nil else { return .some(nil) }
        return .some(GeminiQuotaGroup(name: (dict["name"] as? String) ?? "Gemini", fiveHour: fiveHour, weekly: weekly))
    }
}
