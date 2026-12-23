import Foundation
import TempleCore

// The Test connection's checks, by execution: each runs the thing Temple
// will rely on and keeps that tool's own words. Only a failure can be
// proven; nothing here is a promise that a launch will work.

/// One agent CLI on the host: is it on the resolved PATH, and does
/// `--version` run.
public enum ToolCheck: Sendable, Equatable {
    case runs(path: String, version: String, output: String)
    case missing
    case fails(path: String, status: Int32, firstLine: String, output: String)
    /// The check itself could not run (transport, deadline): proves nothing.
    case notChecked(reason: String)

    /// Deadline for one tool's check (section 2's probe).
    public static let deadline: TimeInterval = 10

    static let script = """
    t=$1
    p=$(command -v "$t" 2>/dev/null) || { echo missing; exit 0; }
    out=$("$p" --version </dev/null 2>&1); st=$?
    printf 'found\\t%s\\t%s\\n' "$st" "$p"
    printf '%s\\n' "$out" | head -n 40
    """

    public static func run(_ binary: String, using exec: RemoteExec) async -> ToolCheck {
        do {
            return parse(try await exec.run(script: script, args: [binary], deadline: deadline))
        } catch {
            return .notChecked(reason: error.localizedDescription)
        }
    }

    static func parse(_ output: RemoteOutput) -> ToolCheck {
        let lines = output.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard output.status == 0, let head = lines.first else {
            return .notChecked(reason: output.firstErrorLine ?? "ssh exited with status \(output.status)")
        }
        if head == "missing" { return .missing }
        let fields = head.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 3, fields[0] == "found", let status = Int32(fields[1]) else {
            return .notChecked(reason: "the check printed something Temple didn't expect: \(head)")
        }
        let body = lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let first = RemoteOutput.firstLine(body) ?? ""
        if status == 0 { return .runs(path: fields[2], version: first, output: body) }
        return .fails(path: fields[2], status: status, firstLine: first.isEmpty ? "exit status \(status)" : first, output: body)
    }

    /// Whether the check connected and the CLI did not run.
    public var provesUnavailable: Bool {
        switch self {
        case .missing, .fails: true
        case .runs, .notChecked: false
        }
    }
}

/// The launch chain's configuration, in the order the launcher sends it
/// (docs/designs/remote-ssh.md section 4). The Test connection executes
/// exactly this, on a throwaway server; the launcher builds its script from
/// the same list.
public enum TmuxChain {
    /// The oldest tmux Temple runs sessions under (`new-session -e`,
    /// `prefix None`).
    public static let floor = TmuxVersion(major: 3, minor: 2)
    /// `allow-passthrough` arrived in 3.3; set with `-q` before that.
    public static let passthroughSince = TmuxVersion(major: 3, minor: 3)

    /// Each command as sh words, with the name the test reports it by.
    public static let configure: [(name: String, words: String)] = [
        ("default-shell", "set -g default-shell /bin/sh"),
        ("default-terminal", "set -g default-terminal tmux-256color"),
        ("status off", "set -g status off"),
        ("prefix None", "set -g prefix None"),
        ("prefix2 None", "set -g prefix2 None"),
        ("set-titles", "set -g set-titles on"),
        // The pane's title, as the agent set it, and nothing until it does:
        // tmux starts every pane titled with the host's name, which would
        // otherwise reach the tab (and the row) as if the agent had said it.
        ("set-titles-string", "set -g set-titles-string '\(TmuxChain.agentTitle)'"),
        ("mouse", "set -g mouse on"),
        ("history-limit", "set -g history-limit 50000"),
        ("set-clipboard", "set -g set-clipboard on"),
        ("allow-passthrough", "set -gq allow-passthrough on"),
        // Shift+Enter (a newline in Claude's and Codex's prompts) needs
        // extended keys: with them off tmux turns the outer terminal's
        // `CSI 27;2;13~` into a plain Enter, which sends the message.
        // `on` honours the agent's own request (both ask for
        // modifyOtherKeys at start) and asks the outer terminal for them;
        // the pane gets `CSI 13;2u`, which both read as a newline (3.2 to
        // 3.4 send that form too; the format option is 3.5+, so `-q`).
        // Measured on tmux 3.8, 2026-11-13. A server
        // option, so it is on for every session once any creation ran;
        // an agent that started while it was off never asked again.
        ("extended-keys", "set -s extended-keys on"),
        ("extended-keys-format", "set -sq extended-keys-format csi-u"),
        // tmux waits this long after an Esc for the rest of a sequence:
        // 500 ms before 3.5 (10 since). Esc is how Claude is interrupted,
        // and with extended keys an Esc pressed twice within the wait
        // reaches the agent as Alt+Esc, not Esc Esc (and Esc then Enter
        // as Alt+Enter, a newline). Measured with Claude on tmux 3.8 set
        // to 500, 2026-11-13. 10 is tmux's own default from 3.5.
        ("escape-time", "set -s escape-time 10"),
        ("detach-on-destroy", "set -g detach-on-destroy on"),
        ("destroy-unattached", "set -g destroy-unattached off"),
        // The binding below is in the emacs table. tmux picks the vi table
        // when the starting environment's VISUAL or EDITOR names a vi
        // (tmux.c); a typed key then moved the cursor instead. Measured with
        // EDITOR=vim on tmux 3.4 and 3.8, 2026-11-28.
        ("mode-keys", "set -g mode-keys emacs"),
        // A new session takes the creating client's whole environment
        // (tmux matches each entry as a pattern, so `*` is every variable),
        // not the server's global one, which is a copy of the environment
        // the server first started with: a login token removed or replaced
        // on the host since then reached every new tab regardless
        // (2026-11-26, CLAUDE_CODE_OAUTH_TOKEN). The launch also empties
        // the global environment before it creates, so a variable the
        // client no longer has is not inherited from it either.
        ("update-environment", "set -g update-environment '*'"),
        // The first key typed while scrolled back cancels copy-mode. `Any`
        // also catches every mouse event copy-mode leaves unbound: a
        // trackpad's sideways wheel (66/67), a click's release, motion when
        // reported. Those cancelled it mid-scroll, and the next wheel tick
        // re-entered at the bottom (stuck at `[0/N]`, in any pane without
        // mouse reporting, e.g. agy).
        // `mouse_pane` is set only for a mouse event (3.2 has it). Measured
        // on tmux 3.4 and 3.8, 2026-11-28.
        ("copy-mode Any", "bind -T copy-mode Any if -F '#{!=:#{mouse_pane},}' '' 'send-keys -X cancel'"),
        // ⌃Z goes to the agent, and an agent that suspends itself on it
        // (Claude, Antigravity) is continued: the pane has no shell to type
        // `fg` in (ADR-064). Claude does so with ⇧ too, which tmux takes for
        // another key, by either case of the letter as the terminal sends it.
        ("resume after C-z", resumeBinding("C-z", forward: "send-keys C-z")),
        ("resume after C-S-z", resumeBinding("C-S-z", forward: forwardShifted("C-S-z"))),
        ("resume after C-S-Z", resumeBinding("C-S-Z", forward: forwardShifted("C-S-Z"))),
    ]

    /// The key, then a watch on the pane. One watch a second at most, however
    /// long the key is held (`client_activity` is the key's own second): each
    /// lasts three, so every press is watched for two.
    static func resumeBinding(_ key: String, forward: String) -> String {
        "bind -n \(key) if -F '#{==:#{@temple_suspend},#{client_activity}}' '\(forward)' "
            + "'\(forward) ; set -pF @temple_suspend \"#{client_activity}\" ; run-shell -b \"\(resumeScript)\"'"
    }

    /// Before 3.5 a shifted ⌃ key a pane can't be sent is typed as its name
    /// ("C-S-Z", measured on 3.2a); unbound, it reached the pane as nothing,
    /// or as a sequence Claude ignores. So there it is not sent.
    static func forwardShifted(_ key: String) -> String {
        "if -F \"#{m/r:^3[.][2-4],#{version}}\" \"\" \"send-keys \(key)\""
    }

    /// While the pane's terminal is in line mode, the agent's group gets
    /// SIGCONT, as `SuspendedAgent` sends it on this Mac, unless `ps` says
    /// the agent is not in the foreground group (no `+`). BusyBox's `ps`
    /// can't say, and that must not leave the agent stuck. No quotes, `$` or `%`: it sits
    /// inside tmux's double quotes inside sh's single ones, and `run-shell`
    /// expands formats in it. It must end in success, or tmux shows its
    /// status over the agent.
    static let resumeScript = "for i in \((1...30).map(String.init).joined(separator: " ")); do sleep 0.1; "
        + "if stty -a < #{pane_tty} | grep -q -e ^icanon -e [^-]icanon && ! ps -o stat= -p #{pane_pid} | grep -q -v [+]; "
        + "then kill -CONT -#{pane_pid}; fi; done 2>/dev/null; true"

    /// The outer title tmux sets: the pane's title, empty while it is still
    /// tmux's default, the host's name (`host` or `host_short`). Measured on
    /// tmux 3.2a, 3.4 and 3.7c: a fresh pane's title is the host name, an
    /// agent's OSC 0/2 title replaces it.
    public static let agentTitle =
        "#{?#{||:#{==:#{pane_title},#{host}},#{==:#{pane_title},#{host_short}}},,#{pane_title}}"

    /// `start-server ';' <configure…> ';'`: the chain's head, ready for a
    /// `new-session`. tmux takes a `;` argument as its command separator.
    static var head: String {
        (["start-server"] + configure.map(\.words)).joined(separator: " ';' ") + " ';'"
    }
}

public struct TmuxVersion: Sendable, Equatable, Comparable, CustomStringConvertible {
    public let major: Int
    public let minor: Int
    public let suffix: String
    public init(major: Int, minor: Int, suffix: String = "") {
        self.major = major; self.minor = minor; self.suffix = suffix
    }

    /// `tmux 3.2a` → 3.2a; `tmux next-3.5` → 3.5. Nil for builds that carry
    /// no number (`tmux master`).
    public init?(_ line: String) {
        guard let range = line.range(of: #"(\d+)\.(\d+)([a-z]?)"#, options: .regularExpression) else { return nil }
        let text = line[range]
        let digits = text.split(separator: ".")
        guard digits.count == 2, let major = Int(digits[0]) else { return nil }
        let minorText = digits[1].prefix { $0.isNumber }
        guard let minor = Int(minorText) else { return nil }
        self.init(major: major, minor: minor, suffix: String(digits[1].drop { $0.isNumber }))
    }

    public static func < (lhs: TmuxVersion, rhs: TmuxVersion) -> Bool {
        (lhs.major, lhs.minor, lhs.suffix) < (rhs.major, rhs.minor, rhs.suffix)
    }

    public var description: String { "\(major).\(minor)\(suffix)" }
}

/// tmux on the host, by execution of the launch chain.
public enum TmuxCheck: Sendable, Equatable {
    /// The whole chain was accepted, detached, on a throwaway socket. (An
    /// attached client is phase 1a's acceptance.)
    case accepted(version: String, passthrough: Bool)
    /// The chain ran but this version is below the floor.
    case tooOld(version: String)
    /// tmux refused a command: which one, and tmux's own line.
    case refused(version: String, command: String?, line: String)
    case missing
    case notChecked(reason: String)

    public static let deadline: TimeInterval = 10

    /// Detached, on a throwaway socket: the chain with a `new-session -d`
    /// that exits at once, then `kill-server`. When the chain is refused,
    /// each command is tried alone to name the one tmux would not take.
    static var script: String {
        let probes = TmuxChain.configure.map { command in
            "  e1=$(tmux -L \"$s\" -f /dev/null start-server ';' \(command.words) ';' kill-server 2>&1 >/dev/null) "
                + "|| { printf 'refused\\t%s\\n' \(RemoteQuoting.quote(command.name)); printf '%s\\n' \"$e1\"; done_=1; }\n"
                + "  [ -z \"$done_\" ] || { cleanup; exit 0; }\n"
                + "  cleanup\n"
        }.joined()
        return """
        n=$1
        s=temple-check-$n
        cleanup() { tmux -L "$s" kill-server >/dev/null 2>&1; rm -f "${TMUX_TMPDIR:-/tmp}/tmux-$(id -u)/$s"; }
        v=$(tmux -V 2>&1) || { printf 'missing\\t%s\\n' "$v"; exit 0; }
        printf 'version\\t%s\\n' "$v"
        e=$(tmux -L "$s" -f /dev/null \(TmuxChain.head) new-session -d -s check -c "$HOME" -e PATH="$PATH" 'exit 0' ';' kill-server 2>&1 >/dev/null); st=$?
        cleanup
        printf 'chain\\t%s\\n' "$st"
        [ "$st" -eq 0 ] && exit 0
        printf '%s\\n' "$e" | head -n 5
        done_=
        \(probes)  e1=$(tmux -L "$s" -f /dev/null start-server ';' new-session -d -s check -c "$HOME" -e PATH="$PATH" 'exit 0' ';' kill-server 2>&1 >/dev/null) || { printf 'refused\\t%s\\n' new-session; printf '%s\\n' "$e1"; }
        cleanup
        exit 0
        """
    }

    public static func run(nonce: String, using exec: RemoteExec) async -> TmuxCheck {
        await runShowing(nonce: nonce, using: exec).check
    }

    /// The check, and what it ran and the host printed, for the row's
    /// "Show output".
    public static func runShowing(nonce: String, using exec: RemoteExec) async -> (check: TmuxCheck, shown: String) {
        do {
            let output = try await exec.run(script: script, args: [nonce], deadline: deadline)
            return (parse(output), shown(output))
        } catch {
            return (.notChecked(reason: error.localizedDescription), error.localizedDescription)
        }
    }

    /// The check's transcript, readable: `tmux -V`'s answer, then the launch
    /// chain's exit status and tmux's own lines.
    static func shown(_ output: RemoteOutput) -> String {
        var lines: [String] = []
        for line in output.stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init) {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let value = fields.count > 1 ? fields[1] : ""
            switch fields.first {
            case "version": lines += ["$ tmux -V", value]
            case "missing": lines += ["$ tmux -V", value.isEmpty ? "tmux is not on PATH" : value]
            case "chain": lines += ["$ tmux -L temple-check-… -f /dev/null <the launch chain> new-session -d …",
                                    "exit status \(value)"]
            case "refused": lines.append("refused: \(value)")
            default: lines.append(line)
            }
        }
        if let error = output.firstErrorLine, !output.reachedCommand || output.status != 0 { lines.append(error) }
        return lines.joined(separator: "\n")
    }

    static func parse(_ output: RemoteOutput) -> TmuxCheck {
        guard output.status == 0 else {
            return .notChecked(reason: output.firstErrorLine ?? "ssh exited with status \(output.status)")
        }
        var version: String?
        var chain: Int32?
        var refused: String?
        var refusedLine: String?
        var chainLines: [String] = []
        var afterRefused = false
        for line in output.stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            let fields = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "missing": return .missing
            case "version": version = fields.count > 1 ? fields[1] : ""
            case "chain": chain = fields.count > 1 ? Int32(fields[1]) : nil
            case "refused": refused = fields.count > 1 ? fields[1] : nil; afterRefused = true
            default:
                let text = line.trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { continue }
                if afterRefused { if refusedLine == nil { refusedLine = text } } else if chain != nil { chainLines.append(text) }
            }
        }
        guard let version, let chain else {
            return .notChecked(reason: output.firstErrorLine ?? "the tmux check printed nothing Temple expected")
        }
        let number = TmuxVersion(version)
        let shown = number?.description ?? version.replacingOccurrences(of: "tmux ", with: "")
        if chain != 0 {
            return .refused(version: shown, command: refused, line: refusedLine ?? chainLines.first ?? "exit status \(chain)")
        }
        if let number, number < TmuxChain.floor { return .tooOld(version: shown) }
        return .accepted(version: shown, passthrough: number.map { $0 >= TmuxChain.passthroughSince } ?? true)
    }

    public var provesUnavailable: Bool {
        switch self {
        case .tooOld, .refused, .missing: true
        case .accepted, .notChecked: false
        }
    }
}

/// systemd-logind's `KillUserProcesses`: advisory only. Temple changes
/// nothing on the host.
public enum LogindCheck: Sendable, Equatable {
    case killsUserProcesses(Bool)
    /// No busctl, or logind did not answer: nothing to say.
    case notAvailable(reason: String)

    public static let deadline: TimeInterval = 10

    static let script = """
    command -v busctl >/dev/null 2>&1 || { echo nobusctl; exit 0; }
    v=$(busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager KillUserProcesses 2>&1); st=$?
    printf 'busctl\\t%s\\n%s\\n' "$st" "$v"
    """

    public static func run(using exec: RemoteExec) async -> LogindCheck {
        await runShowing(using: exec).check
    }

    /// The check, and what busctl said, for the row's "Show output".
    public static func runShowing(using exec: RemoteExec) async -> (check: LogindCheck, shown: String) {
        do {
            let output = try await exec.run(script: script, args: [], deadline: deadline)
            return (parse(output), shown(output))
        } catch {
            return (.notAvailable(reason: error.localizedDescription), error.localizedDescription)
        }
    }

    static let command = "busctl get-property org.freedesktop.login1 /org/freedesktop/login1 "
        + "org.freedesktop.login1.Manager KillUserProcesses"

    static func shown(_ output: RemoteOutput) -> String {
        let lines = output.stdout.split(separator: "\n").map(String.init)
        if lines.first == "nobusctl" { return "busctl is not on this host's PATH, so logind was not asked." }
        guard output.status == 0, let head = lines.first, head.hasPrefix("busctl\t") else {
            return output.firstErrorLine ?? "status \(output.status)"
        }
        let status = String(head.dropFirst("busctl\t".count))
        return (["$ " + command] + lines.dropFirst() + (status == "0" ? [] : ["exit status \(status)"])).joined(separator: "\n")
    }

    static func parse(_ output: RemoteOutput) -> LogindCheck {
        guard output.status == 0 else { return .notAvailable(reason: output.firstErrorLine ?? "status \(output.status)") }
        let lines = output.stdout.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let head = lines.first else { return .notAvailable(reason: "no answer") }
        if head == "nobusctl" { return .notAvailable(reason: "no busctl on this host") }
        guard head == "busctl\t0" || head.hasPrefix("busctl\t0"), lines.count > 1 else {
            return .notAvailable(reason: lines.dropFirst().first ?? head)
        }
        switch lines[1] {
        case "b true": return .killsUserProcesses(true)
        case "b false": return .killsUserProcesses(false)
        default: return .notAvailable(reason: lines[1])
        }
    }
}

/// Why ssh would not connect, from its own stderr.
public enum SSHFailure: Sendable, Equatable {
    /// "Host key verification failed." with no changed-key banner.
    case unknownHostKey
    /// The changed-key banner; `offending` is ssh's `Offending … key in …:N`.
    case changedHostKey(offending: String?)
    case other(firstLine: String)
    /// The interactive connect left no master: ssh said why on the
    /// terminal, where its words stay.
    case connectFailed
    /// A master answered, but the first query over it did not run on the
    /// host (a dead connection behind a live master, a refused session):
    /// ssh's line, and the host's name for the sentence. Never reported as
    /// connected.
    case unconfirmed(String, host: String)
    /// This Mac could not prepare the test (the socket directory).
    case localSetup(String)

    public static func classify(stderr: String, status: Int32) -> SSHFailure {
        let lines = stderr.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(where: { $0.contains("REMOTE HOST IDENTIFICATION HAS CHANGED") }) {
            return .changedHostKey(offending: lines.first { $0.hasPrefix("Offending ") && $0.contains(" key in ") })
        }
        if lines.contains("Host key verification failed.") { return .unknownHostKey }
        let first = lines.first { line in
            !line.isEmpty && !line.hasPrefix("Warning: Permanently added") && !line.hasPrefix("Pseudo-terminal will not")
                && !(line.hasPrefix("Connection to ") && line.hasSuffix(" closed."))
        }
        return .other(firstLine: first ?? "ssh exited with status \(status)")
    }

    /// The copy the sheet and the Hosts list show.
    public var message: String {
        switch self {
        case .unknownHostKey:
            "ssh hasn't seen this host's key before. Test the connection to check it and confirm it."
        case .changedHostKey(let offending):
            "ssh says this host's key has changed and will not connect. Temple won't change your known_hosts; check the host first."
                + (offending.map { " ssh named the line: \($0)." } ?? "")
        case .other(let line):
            "Couldn't connect: \(line.hasSuffix(".") ? String(line.dropLast()) : line)."
        case .connectFailed:
            "Couldn't connect. See ssh's message above."
        case .unconfirmed(let line, let host):
            "Connected, but \(host) wouldn't run Temple's check: \(line.hasSuffix(".") ? String(line.dropLast()) : line)."
        case .localSetup(let reason):
            "Temple couldn't prepare the test: \(reason.hasSuffix(".") ? String(reason.dropLast()) : reason)."
        }
    }

    /// A changed key offers Close only: no retry until the user has looked.
    /// The line under a host in the Hosts list, where ssh's message is not
    /// on screen.
    public var listMessage: String {
        guard case .connectFailed = self else { return message }
        return "Couldn't connect. Test the connection to see ssh's message."
    }

    public var allowsRetry: Bool {
        if case .changedHostKey = self { return false }
        return true
    }
}

/// What one Test connection found: the status line under the host, and the
/// proven incompatibilities `availability` reports. Memory only.
public struct HostTestSummary: Sendable, Equatable {
    public var failure: SSHFailure?
    /// From `ssh -G`: `user@hostname`.
    public var connectedAs: String?
    public var environment: RemoteEnvironment?
    public var claude: ToolCheck?
    public var codex: ToolCheck?
    public var antigravity: ToolCheck?
    public var tmux: TmuxCheck?
    public var logind: LogindCheck?

    public init(failure: SSHFailure? = nil, connectedAs: String? = nil, environment: RemoteEnvironment? = nil,
                claude: ToolCheck? = nil, codex: ToolCheck? = nil, antigravity: ToolCheck? = nil,
                tmux: TmuxCheck? = nil, logind: LogindCheck? = nil) {
        self.failure = failure; self.connectedAs = connectedAs; self.environment = environment
        self.claude = claude; self.codex = codex; self.antigravity = antigravity
        self.tmux = tmux; self.logind = logind
    }

    func check(_ agent: Agent) -> ToolCheck? {
        switch agent {
        case .claude: claude
        case .codex: codex
        case .antigravity: antigravity
        }
    }

    public static let notTested = "Not tested since Temple started. Test the connection to see whether Temple can log in "
        + "and what's installed there."

    /// One status line: how it connected and what it found there, then each
    /// problem in its own sentence, then what was not checked. Prose names
    /// the products; a command's name appears only as what was looked for.
    public var statusLine: String {
        if let failure { return failure.listMessage }
        var sentences: [String] = []
        sentences.append(connectedAs.map { "Connected as \($0)." } ?? "Connected.")
        var found: [String] = []
        if case .runs(_, let version, _)? = claude { found.append("Claude Code \(AgentInstall.versionNumber(in: version) ?? version)") }
        if case .runs(_, let version, _)? = codex { found.append("Codex \(AgentInstall.versionNumber(in: version) ?? version)") }
        if case .runs(_, let version, _)? = antigravity {
            found.append("Antigravity \(AgentInstall.versionNumber(in: version) ?? version)")
        }
        if case .accepted(let version, _)? = tmux { found.append("tmux \(version)") }
        if !found.isEmpty { sentences.append("Found " + found.joined(separator: ", ") + ".") }
        for agent in Agent.allCases where Self.isProblem(agent, check(agent)) {
            if let problem = check(agent).flatMap({ Self.problem(agent, $0) }) { sentences.append(problem) }
        }
        if let problem = tmux.flatMap(Self.problem) { sentences.append(problem) }
        if logind == .killsUserProcesses(true) {
            sentences.append("Sessions here end when you log out (logind KillUserProcesses=yes); run loginctl enable-linger on the host.")
        }
        if let environment, environment.path == nil {
            sentences.append(Self.pathUnread(environment.problem))
        }
        return sentences.joined(separator: " ")
    }

    /// The login shell's PATH could not be read (status line and the test's
    /// row alike).
    public static func pathUnread(_ problem: String?) -> String {
        "Couldn't read the login shell's PATH (\(problem.map(trimmed) ?? "no answer")), "
            + "so agents installed under your home folder may not be found."
    }

    /// Whether a check is said as a problem in the status line: Antigravity
    /// is optional, so its absence is no problem (Claude Code's and Codex's
    /// is: they are what a host is added for).
    static func isProblem(_ agent: Agent, _ check: ToolCheck?) -> Bool {
        guard let check else { return false }
        if agent == .antigravity, check == .missing { return false }
        return problem(agent, check) != nil
    }

    static func problem(_ agent: Agent, _ check: ToolCheck) -> String? {
        switch check {
        case .runs: nil
        case .missing: "No \(agent.binaryName) command on PATH."
        case .fails(_, _, let line, _): "\(agent.displayName) is there but didn't run: \(trimmed(line))."
        case .notChecked(let reason): "\(agent.displayName) wasn't checked: \(trimmed(reason))."
        }
    }

    static func problem(_ check: TmuxCheck) -> String? {
        switch check {
        case .accepted(_, let passthrough):
            passthrough ? nil : "Copying from the terminal won't reach your Mac's clipboard (needs tmux 3.3 or newer)."
        case .tooOld(let version): "tmux \(version): sessions can't start here until tmux is 3.2 or newer."
        case .refused(let version, _, let line): "tmux \(version) couldn't start a session: \(trimmed(line))."
        case .missing: "No tmux on this host: sessions can't start here until tmux 3.2 or newer is installed."
        case .notChecked(let reason): "tmux wasn't checked: \(trimmed(reason))."
        }
    }

    static func trimmed(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while line.hasSuffix(".") { line.removeLast() }
        return line
    }

    /// `.unavailable` only when a test connected and the CLI or tmux did not
    /// run; nil otherwise (not tested, couldn't connect, or it ran).
    public func unavailableReason(for agent: Agent) -> String? {
        guard failure == nil else { return nil }
        if let check = check(agent), check.provesUnavailable, let problem = Self.problem(agent, check) { return problem }
        if let tmux, tmux.provesUnavailable { return Self.problem(tmux) }
        return nil
    }

    /// The tmux rule (one rule everywhere): the last test proved tmux
    /// missing or older than 3.2, so no session can start on this host.
    /// The launcher and ⌘N leave it out, the + menu greys it and the folder
    /// sheet's Start is disabled, each with `tmuxProblem`.
    public var provesTmuxUnusable: Bool {
        switch tmux {
        case .missing?, .tooOld?: failure == nil
        default: false
        }
    }

    /// What made the test advisory, in a few words each, for a label
    /// ("Codex not found"); nil when it is not advisory.
    public var warningNames: String? {
        guard isAdvisory else { return nil }
        var names: [String] = Agent.allCases.compactMap { agent in
            switch check(agent) {
            case .missing?: "\(agent.displayName) not found"
            case .fails?: "\(agent.displayName) won't start"
            default: nil
            }
        }
        if tmux?.provesUnavailable == true { names.append("tmux missing or too old") }
        if environment?.path == nil { names.append("login shell's PATH not read") }
        if logind == .killsUserProcesses(true) { names.append("sessions end at logout") }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    /// The line the tmux rule shows with it.
    public var tmuxProblem: String? { provesTmuxUnusable ? tmux.flatMap(Self.problem) : nil }

    /// The status line reads as advisory (orange): a test proved a CLI or
    /// tmux unusable, the login shell's PATH was not read, or logind ends a
    /// user's processes at logout.
    public var isAdvisory: Bool {
        guard failure == nil else { return false }
        let proven = Agent.allCases.contains { Self.isProblem($0, check($0)) && unavailableReason(for: $0) != nil }
            || (tmux?.provesUnavailable ?? false)
        return proven || environment?.path == nil || logind == .killsUserProcesses(true)
    }
}
