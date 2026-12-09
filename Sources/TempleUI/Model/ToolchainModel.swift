import Foundation
import TempleCore

/// Which agent CLIs this machine has, which one Temple will launch, and what's
/// wrong with the others — kept live for Settings and the launcher banner.
///
/// Nothing here is ever persisted. Detection is recomputed each launch and lives
/// only in memory, precisely so it can never be mistaken later for something the
/// user chose (see `SettingsStore`). The user's choice is the override, and the
/// override always wins — Temple's job is then to *verify* it and say so if it's
/// broken, not to quietly substitute its own answer.
///
/// Detection runs a process per install (`--version`), so it happens off the main
/// thread and off the launch path: a session opened before detection settles uses
/// the shell's own answer, and the verified one takes over the moment it lands.
@MainActor
public final class ToolchainModel: ObservableObject {
    @Published public private(set) var resolutions: [Agent: ToolchainResolution] = [:]
    /// The result of running the user's override, when they've set one.
    @Published public private(set) var overrideChecks: [Agent: AgentInstall] = [:]
    /// The CLI's objection to the user's extra arguments, if it raised one. Only
    /// ever a complaint — see `AgentToolchain.check`, a silent pass proves nothing.
    @Published public private(set) var argumentComplaints: [Agent: ArgumentComplaint] = [:]
    @Published public private(set) var isDetecting = false
    /// The agents whose own settings are being re-checked (`recheckUserSettings`).
    /// Per agent: committing Claude's Command must not put "Checking…" under
    /// Codex, whose verdict is still about the path it shows.
    @Published public private(set) var agentsBeingChecked: Set<Agent> = []
    /// A re-check of the user's own settings is in flight, for any agent.
    public var isCheckingUserSettings: Bool { !agentsBeingChecked.isEmpty }

    public func isCheckingUserSettings(for agent: Agent) -> Bool { agentsBeingChecked.contains(agent) }
    /// When the last detection landed — what Settings' "Checked 2 min ago" reads.
    @Published public private(set) var lastChecked: Date?
    /// When the scheduled retry will run, while one is scheduled (`retryIfFlawed`).
    /// Shown, so a verdict that changes by itself is seen to have been rechecked.
    @Published public private(set) var nextRetryAt: Date?

    /// What the user typed in Settings, if anything.
    public var override: (Agent) -> String = { _ in "" }
    /// The extra arguments the user wants on every launch.
    public var arguments: (Agent) -> [String] = { _ in [] }

    private let resolve: @Sendable (Agent) -> ToolchainResolution
    private let probe: @Sendable (String, [String]) -> (version: String?, failure: String?, details: String?)

    public init(resolve: @escaping @Sendable (Agent) -> ToolchainResolution = { AgentToolchain.resolve($0) },
                probe: @escaping @Sendable (String, [String]) -> (version: String?, failure: String?, details: String?)
                    = { AgentToolchain.probe($0, arguments: $1) }) {
        self.resolve = resolve
        self.probe = probe
    }

    /// Probing is slow and runs off the main actor, so answers can come back out of
    /// order: a startup detection that began before the user typed an override can
    /// land *after* the recheck that found the override broken, and clobber it — the
    /// warning vanishes while the broken override is still what we launch. Every
    /// publication therefore carries the generation it was computed from, and a stale
    /// one is dropped.
    ///
    /// Two counters, because the two halves go stale for different reasons: the
    /// machine's installs (`detectGeneration`) and what the user typed
    /// (`userGeneration`). A slow detect can still publish its resolutions even if the
    /// user has since edited a field — it just may not publish its view of that field.
    private var detectGeneration = 0
    private var userGeneration = 0

    /// A verdict that came from a probe that failed to run, or timed out, is
    /// retried on this schedule, then left alone. The first exec of a freshly
    /// downloaded binary by a freshly installed app can fail while macOS
    /// evaluates it (Gatekeeper, provenance); measured 2026-09-26: Temple
    /// 0.3.0's first launch probed claude 2.1.283 one second after install,
    /// got a launch error, and — with detection run once and never again —
    /// launched a 2025 npm relic for every new session until Settings was
    /// opened. A verdict must not outlive the moment that produced it.
    var retryDelays: [TimeInterval] = [10, 30, 60]
    private var retriesUsed = 0
    private var retryTask: Task<Void, Never>?

    /// Detect from scratch; a caller's request also restarts the retry budget.
    public func detect() {
        retriesUsed = 0
        retryTask?.cancel()
        retryTask = nil
        nextRetryAt = nil
        runDetection()
    }

    private func runDetection() {
        guard !isDetecting else { return }
        isDetecting = true
        detectGeneration += 1
        userGeneration += 1
        let detectGen = detectGeneration
        let userGen = userGeneration
        let resolve = self.resolve
        let probe = self.probe
        // Read the user's settings on the main actor; the probing happens off it.
        let overrides = currentOverrides()
        let arguments = currentArguments()
        // A plain dispatch queue, NOT `Task.detached`: probing blocks a thread for as
        // long as the CLI takes to answer, and Swift's cooperative pool has one thread
        // per core. Parking blocking work there starves every other task in the process
        // — including the hop back to the main actor that publishes this very result.
        Self.work.async {
            let found = Agent.allCases.reduce(into: [Agent: ToolchainResolution]()) { acc, agent in
                acc[agent] = resolve(agent)
            }
            let checked = Self.check(overrides, with: probe)
            let complaints = Self.complaints(about: arguments,
                                             launchPaths: Self.healthyLaunchPaths(overrides: overrides,
                                                                                  overrideChecks: checked,
                                                                                  resolutions: found),
                                             with: probe)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if detectGen == self.detectGeneration {
                    self.resolutions = found
                    self.isDetecting = false
                    self.lastChecked = Date()
                    self.logVerdicts(found)
                    self.retryIfFlawed(found)
                }
                guard userGen == self.userGeneration else {
                    // The user edited a field while we were probing, so their verdict
                    // was computed against a toolchain we hadn't resolved yet: with no
                    // known binary, `complaints` had nothing to ask, and its empty
                    // result would read as "your arguments are fine" forever. Now that
                    // the installs ARE known, redo the user's half against them.
                    self.recheckUserSettings()
                    return
                }
                self.overrideChecks = checked
                self.argumentComplaints = complaints
                self.agentsBeingChecked = []
            }
        }
    }

    /// Serial: two detections at once would only make the machine slower, and their
    /// results are ordered by generation anyway.
    private static let work = DispatchQueue(label: "com.sriramb.temple.toolchain", qos: .userInitiated)

    /// One persisted line per verdict, so the next "why did it launch THAT"
    /// is answerable from `log show` days later.
    private func logVerdicts(_ found: [Agent: ToolchainResolution]) {
        for agent in Agent.allCases {
            guard let resolution = found[agent], !resolution.installs.isEmpty else { continue }
            if let chosen = resolution.chosen {
                TempleUILog.launch.notice("toolchain: \(agent.rawValue, privacy: .public) → \(chosen.path, privacy: .public) (\(chosen.version ?? "?", privacy: .public))")
            } else {
                TempleUILog.launch.notice("toolchain: \(agent.rawValue, privacy: .public) — nothing runs")
            }
            for install in resolution.installs where install.failure != nil {
                TempleUILog.launch.notice("toolchain: \(agent.rawValue, privacy: .public) skipped \(install.path, privacy: .public): \(install.failure ?? "", privacy: .public)")
            }
        }
    }

    /// Flawed: something on the PATH was skipped ahead of what was chosen, or
    /// installs exist and none ran. Both are what a failed probe looks like.
    private func retryIfFlawed(_ found: [Agent: ToolchainResolution]) {
        let flawed = found.values.contains {
            !$0.shadowedFailures.isEmpty || ($0.chosen == nil && !$0.installs.isEmpty)
        }
        guard flawed, retriesUsed < retryDelays.count else { return }
        let delay = retryDelays[retriesUsed]
        retriesUsed += 1
        TempleUILog.launch.notice("toolchain: a probe failed; detecting again in \(Int(delay), privacy: .public)s")
        nextRetryAt = Date().addingTimeInterval(delay)
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.nextRetryAt = nil
            self.runDetection()
        }
    }

    private func currentOverrides() -> [Agent: String] {
        Agent.allCases.reduce(into: [Agent: String]()) { acc, agent in
            let path = override(agent)
            if !path.isEmpty { acc[agent] = path }
        }
    }

    private func currentArguments() -> [Agent: [String]] {
        Agent.allCases.reduce(into: [Agent: [String]]()) { acc, agent in
            let args = arguments(agent)
            if !args.isEmpty { acc[agent] = args }
        }
    }

    /// The binary we'd launch for each agent — but *only* where that binary is
    /// known to work.
    ///
    /// A broken binary fails every invocation, including the one we'd use to ask
    /// "do you accept these flags?". Asking anyway makes the CLI's crash look like an
    /// objection to the user's arguments, and Settings ends up accusing a perfectly
    /// good `--dangerously-skip-permissions` of causing a crash it had nothing to do
    /// with. One fault, one report — the binary's.
    nonisolated private static func healthyLaunchPaths(overrides: [Agent: String],
                                                       overrideChecks: [Agent: AgentInstall],
                                                       resolutions: [Agent: ToolchainResolution]) -> [Agent: String] {
        Agent.allCases.reduce(into: [Agent: String]()) { acc, agent in
            if let override = overrides[agent] {
                if overrideChecks[agent]?.isUsable == true { acc[agent] = override }
            } else {
                acc[agent] = resolutions[agent]?.chosen?.path   // `chosen` is usable by construction
            }
        }
    }

    nonisolated private static func complaints(
        about arguments: [Agent: [String]],
        launchPaths: [Agent: String],
        with probe: @Sendable (String, [String]) -> (version: String?, failure: String?, details: String?)
    ) -> [Agent: ArgumentComplaint] {
        arguments.reduce(into: [Agent: ArgumentComplaint]()) { acc, entry in
            guard let path = launchPaths[entry.key] else { return }
            let result = probe(path, entry.value)
            guard let failure = result.failure else { return }   // silence proves nothing; only complaints count
            acc[entry.key] = ArgumentComplaint(arguments: entry.value,
                                               binary: path,
                                               failure: failure,
                                               details: result.details)
        }
    }

    nonisolated private static func check(_ overrides: [Agent: String],
                                          with probe: @Sendable (String, [String]) -> (version: String?, failure: String?, details: String?))
    -> [Agent: AgentInstall] {
        overrides.reduce(into: [Agent: AgentInstall]()) { acc, entry in
            let result = probe(entry.value, [])
            acc[entry.key] = AgentInstall(path: entry.value,
                                          origin: .knownLocation,
                                          version: result.version,
                                          failure: result.failure,
                                          details: result.details)
        }
    }

    public func resolution(for agent: Agent) -> ToolchainResolution? { resolutions[agent] }

    /// The override's health, when one is set — `nil` when the user hasn't chosen.
    ///
    /// The verdict is keyed to the exact path it was made about, so a check goes
    /// stale the instant the user edits the field. Showing a green tick against a
    /// path we never ran would be worse than showing nothing.
    public func overrideCheck(for agent: Agent) -> AgentInstall? {
        let path = override(agent)
        guard !path.isEmpty,
              let check = overrideChecks[agent],
              check.path == path else { return nil }
        return check
    }

    /// The CLI's objection to this agent's arguments, keyed to the exact arguments
    /// *and the exact binary* it objected to — so editing either invalidates the
    /// verdict rather than leaving a complaint standing against something the user has
    /// already changed. One CLI's "unexpected argument" says nothing about another's.
    public func argumentComplaint(for agent: Agent) -> ArgumentComplaint? {
        guard let complaint = argumentComplaints[agent],
              complaint.arguments == arguments(agent),
              complaint.binary == launchPath(for: agent) else { return nil }
        return complaint
    }

    /// Re-run just the user's own settings (on commit of a Settings field) — no need
    /// to re-probe every install on the machine to answer "does this one work?".
    ///
    /// `agent` is the one whose field changed, and the only one shown as
    /// checking; nil (a detection that landed after an edit) checks them all.
    /// Every agent is re-probed either way — it is cheap, and a newer check
    /// replaces an older one wholesale (`userGeneration`), so the agents still
    /// waiting on the dropped one stay marked until this one lands.
    public func recheckUserSettings(for agent: Agent? = nil) {
        userGeneration += 1
        agentsBeingChecked.formUnion(agent.map { [$0] } ?? Set(Agent.allCases))
        let userGen = userGeneration
        let probe = self.probe
        let overrides = currentOverrides()
        let arguments = currentArguments()
        let resolutions = self.resolutions
        Self.work.async {
            let checked = Self.check(overrides, with: probe)
            let complaints = Self.complaints(about: arguments,
                                             launchPaths: Self.healthyLaunchPaths(overrides: overrides,
                                                                                  overrideChecks: checked,
                                                                                  resolutions: resolutions),
                                             with: probe)
            Task { @MainActor [weak self] in
                guard let self, userGen == self.userGeneration else { return }
                self.overrideChecks = checked
                self.argumentComplaints = complaints
                self.agentsBeingChecked = []
            }
        }
    }

    /// What Settings says beneath the Command field, or `nil` when no override is
    /// set. Four states and no others — and none of them a judgment about *why*:
    /// a failure is the CLI's (or the OS's) own words.
    public func overrideVerdict(for agent: Agent) -> OverrideVerdict? {
        guard !override(agent).isEmpty else { return nil }
        // A check for this exact path is in flight, or has never landed (startup).
        guard !isCheckingUserSettings(for: agent), let check = overrideCheck(for: agent) else { return .checking }
        guard let failure = check.failure else { return .runs(version: check.version) }
        if failure.hasPrefix(AgentToolchain.launchFailurePrefix) {
            return .couldNotLaunch(reason: String(failure.dropFirst(AgentToolchain.launchFailurePrefix.count)),
                                   details: check.details)
        }
        return .doesNotRun(failure: failure, details: check.details)
    }

    /// What Temple will launch for each agent, one fragment per agent — the
    /// Settings page's subtitle. `nil` while nothing at all has landed yet.
    public func summary() -> [ToolchainSummaryPart]? {
        let parts = Agent.allCases.map { summaryPart(for: $0) }
        if parts.allSatisfy({ $0.state == .checking }) { return nil }
        return parts
    }

    private func summaryPart(for agent: Agent) -> ToolchainSummaryPart {
        let name = agent.displayName
        if let verdict = overrideVerdict(for: agent) {
            switch verdict {
            case .checking:
                return ToolchainSummaryPart(agent: agent, text: "\(name): checking…", state: .checking)
            case .runs(let version):
                return ToolchainSummaryPart(agent: agent,
                                            text: [name, AgentInstall.versionNumber(in: version)].compactMap { $0 }
                                                .joined(separator: " "),
                                            state: .runs)
            case .doesNotRun, .couldNotLaunch:
                return ToolchainSummaryPart(agent: agent, text: "\(name): doesn't run", state: .broken)
            }
        }
        guard let resolution = resolutions[agent] else {
            return ToolchainSummaryPart(agent: agent, text: "\(name): checking…", state: .checking)
        }
        if let chosen = resolution.chosen {
            return ToolchainSummaryPart(agent: agent, text: [name, chosen.versionNumber].compactMap { $0 }.joined(separator: " "),
                                        state: .runs)
        }
        if resolution.installs.isEmpty {
            return ToolchainSummaryPart(agent: agent, text: "\(name) not found", state: .missing)
        }
        return ToolchainSummaryPart(agent: agent, text: "\(name): doesn't run", state: .broken)
    }

    /// The binary to launch. The user's override outranks detection — including a
    /// broken override, which we launch anyway and complain about loudly. Silently
    /// substituting our own pick for theirs is how a tool loses trust.
    public func launchPath(for agent: Agent) -> String {
        let override = override(agent)
        if !override.isEmpty { return override }
        if let chosen = resolutions[agent]?.chosen { return chosen.path }
        return LoginShellEnvironment.locate(agent.binaryName) ?? agent.binaryName
    }

    /// A binary for this agent known to run, for Temple's own questions to it
    /// (the Gemini meter's `agy usage`): the user's command unless it is known
    /// broken, else the detected one. nil while detection hasn't landed or
    /// nothing runs, where `launchPath` would still name something to try.
    public func runnablePath(for agent: Agent) -> String? {
        let override = override(agent)
        if !override.isEmpty { return overrideCheck(for: agent)?.isUsable == false ? nil : override }
        return resolutions[agent]?.chosen?.path
    }

    /// What `runnablePath`'s binary said to `--version`, when it has been asked.
    public func runnableVersion(for agent: Agent) -> String? {
        if !override(agent).isEmpty { return overrideCheck(for: agent)?.version }
        return resolutions[agent]?.chosen?.version
    }

    /// Nothing we know of is wrong with *how* we'd launch this agent: the binary we
    /// picked runs, the user's override (if they set one) runs, and the CLI raised no
    /// objection to their arguments.
    ///
    /// This is what tells an agent that died at launch apart from an agent Temple
    /// launched wrongly. A `claude` that starts, parses its flags, and says "no
    /// conversation found with session ID …" did not fail to start — it started and
    /// told us something. Sending that user to Settings to check a command that is
    /// provably fine wastes their time, and teaches them to ignore the warning for the
    /// day the command really *is* the problem.
    ///
    /// Unknowns count as fine: while detection is still in flight, or when the user
    /// pinned a path we haven't probed, we take their word rather than accuse them.
    public func canLaunch(_ agent: Agent) -> Bool {
        if argumentComplaint(for: agent) != nil { return false }
        if let check = overrideCheck(for: agent) { return check.isUsable }
        if !override(agent).isEmpty { return true }          // their explicit choice, unprobed
        guard let resolution = resolutions[agent] else { return true }   // detection hasn't landed
        return resolution.chosen != nil
    }

    /// This Mac's launcher's answer to "can this agent launch?" (`LocalHostLauncher`):
    /// `canLaunch`, with the proof in the fewest words that stay true. The CLI's own
    /// account of it is in Settings and the launcher's warning banner; a menu row is
    /// the wrong place to quote a paragraph.
    public func launchAvailability(_ agent: Agent) -> LaunchAvailability {
        guard !canLaunch(agent) else { return .available }
        if argumentComplaint(for: agent) != nil { return .unavailable(reason: "arguments rejected") }
        if let check = overrideCheck(for: agent), !check.isUsable {
            return .unavailable(reason: "command doesn't run")
        }
        // Found-but-broken is not missing: the shell reaches a `claude`, it just
        // fails to run. Saying "not found" there sends the user hunting for an
        // install they already have. `ToolchainResolution.problem` draws the same
        // line, at length; this is the short form of it.
        if let resolution = resolution(for: agent), !resolution.installs.isEmpty {
            return .unavailable(reason: "doesn't run")
        }
        return .unavailable(reason: "not found")
    }

    /// Problems worth interrupting the user for, as opposed to merely reporting in
    /// Settings.
    public func warnings(defaultAgent: Agent,
                         shellProblem: String? = LoginShellEnvironment.problem) -> [ToolchainWarning] {
        var warnings: [ToolchainWarning] = []
        // A warning, not a blocker: Temple still runs on the minimal GUI
        // PATH, and says it "may not" find the tools. Shown as one, with
        // the orange triangle, not the red octagon (UX audit, 2026-12).
        if let shell = shellProblem {
            warnings.append(ToolchainWarning(agent: nil, message: shell, isFatal: false))
        }
        for agent in Agent.allCases {
            // An override means the user has decided. Narrating what detection
            // *would* have picked is noise at best and a lie at worst ("using X
            // instead" — we aren't). The only thing worth saying is if their
            // choice doesn't run.
            if let check = overrideCheck(for: agent) {
                if let failure = check.failure {
                    let displayPath = (check.path as NSString).abbreviatingWithTildeInPath
                    warnings.append(ToolchainWarning(
                        agent: agent,
                        message: "\(agent.displayName) is set to \(displayPath), which doesn't run: \(failure)",
                        isFatal: true))
                }
                continue
            }
            guard let resolution = resolutions[agent], let problem = resolution.problem else { continue }
            // An agent they neither use nor installed isn't a problem — nagging
            // about it trains them to ignore the banner that matters.
            guard !resolution.installs.isEmpty || agent == defaultAgent else { continue }
            // When the shell's PATH couldn't be read, every agent found in a
            // fallback location reports "!isOnPATH" for that same root cause.
            // Don't stack three extra warnings + Settings buttons when the
            // agent was found and works cleanly.
            if shellProblem != nil,
               let chosen = resolution.chosen,
               !chosen.isOnPATH,
               resolution.shadowedFailures.isEmpty {
                continue
            }
            warnings.append(ToolchainWarning(agent: agent,
                                             message: Self.abbreviatingHome(in: problem),
                                             isFatal: resolution.chosen == nil))
        }
        // Arguments go on *every* launch, so a rejected flag breaks every session —
        // worth saying even when the binary itself is perfectly fine.
        for agent in Agent.allCases {
            guard let complaint = argumentComplaint(for: agent) else { continue }
            warnings.append(ToolchainWarning(
                agent: agent,
                message: "\(agent.displayName) rejects the arguments you set: \(complaint.failure)",
                isFatal: true))
        }
        return warnings
    }

    private static func abbreviatingHome(in text: String) -> String {
        let home = NSHomeDirectory()
        guard !home.isEmpty, home != "/" else { return text }
        return text.replacingOccurrences(of: home + "/", with: "~/")
    }
}

/// The run check of the user's override, as Settings shows it.
///
/// There is no state between these and no hint of a cause: `doesNotRun` carries
/// what the CLI printed, `couldNotLaunch` what the OS said when it refused to
/// start the file at all.
public enum OverrideVerdict: Equatable, Sendable {
    /// Committed, probe in flight (or not landed yet).
    case checking
    /// It ran; `version` is the first line `--version` printed, verbatim.
    case runs(version: String?)
    /// It ran and failed.
    case doesNotRun(failure: String, details: String?)
    /// It never ran: the OS refused to exec it.
    case couldNotLaunch(reason: String, details: String?)

    public var isFailure: Bool {
        switch self {
        case .doesNotRun, .couldNotLaunch: return true
        case .checking, .runs: return false
        }
    }
}

/// One agent's fragment of the Settings subtitle ("Claude Code 2.1.287"): the
/// version number only, since the agent's name is already there — the raw
/// `--version` line is the Detected row's tooltip.
public struct ToolchainSummaryPart: Equatable, Sendable {
    public enum State: Equatable, Sendable { case checking, runs, missing, broken }
    public let agent: Agent
    public let text: String
    public let state: State
}

/// A CLI's own words about why it won't take the user's extra arguments.
public struct ArgumentComplaint: Equatable, Sendable {
    public let arguments: [String]
    public let binary: String
    public let failure: String
    public let details: String?
}

public struct ToolchainWarning: Identifiable, Equatable, Sendable {
    /// `nil` when the problem is the environment itself, not one agent.
    public let agent: Agent?
    public let message: String
    /// Temple can't launch this at all, as opposed to having worked around it.
    public let isFatal: Bool

    public var id: String { (agent?.rawValue ?? "environment") + message }
}
