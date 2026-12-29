import Foundation
import TempleCore

/// What keeps an agent alive on a host while no tab is attached to it
/// (docs/designs/remote-ssh.md section 4). One small protocol, so trying
/// another keep-alive (shpool) later is a change here, not a redesign:
///
/// - creation and attachment are different commands, chosen by Temple from
///   the run's state, never by a pre-check on the host;
/// - liveness is three-valued and only a positive absence ends a run;
/// - the one destructive action is a stop whose outcome is decoded once,
///   the same way everywhere.
///
/// It never lists or discovers sessions: Temple only ever asks about the
/// sessions it started, each on the server it was created on.
public protocol KeepAlive: Sendable {
    /// The launch script, staged on the host (`LaunchStage`), that creates
    /// the session and runs the pane command in it. Every variable-length
    /// value lives here, never in the tab's command line.
    func createScript(_ launch: RemoteLaunchPlan) -> String
    /// The staged script that attaches to an existing session and creates
    /// nothing.
    func attachScript(_ launch: RemoteLaunchPlan) -> String
    func liveness(session: String, socket: String?, using exec: RemoteExec) async -> Liveness
    /// Liveness with the attached count, for "Running sessions on <host>".
    func probe(session: String, socket: String?, using exec: RemoteExec) async -> Probe
    /// Asks the tmux server at `serverPID` to make its socket again
    /// (`SIGUSR1`, tmux's own documented repair), when that pid is still
    /// Temple's tmux server: this account's, a tmux, started when the run's
    /// record says (`serverStart`, where `/proc` gives one), or otherwise
    /// with Temple's `-L temple` on its command line and daemonized (ADR-075).
    func repairSocket(serverPID: Int, serverStart: String?, using exec: RemoteExec) async -> SocketRepair
    /// The one-command, attached-checked stop. `waitTenths`: how long the
    /// host may wait for Temple's own client (already detached on this
    /// side) to leave before the check, in tenths of a second.
    func stop(session: String, socket: String?, waitTenths: Int, using exec: RemoteExec) async throws -> StopOutcome
}

/// Everything one launch on a host needs, decided before anything runs.
public struct RemoteLaunchPlan: Sendable, Equatable {
    /// How the launch gets its PATH (section 2's one policy).
    public enum Path: Sendable, Equatable {
        /// The login shell's PATH, resolved by a query.
        case resolved(String)
        /// Resolution ran on the host and found none: ssh's default
        /// environment, as the checks used.
        case fallback
        /// Not resolved yet (no query has reached the host): the launch asks
        /// the login shell itself, with the same resolver and its bound.
        case unresolved
    }

    /// The run's handle: the session is `temple-<handle>`.
    public var handle: String
    /// The launch record's name on the host (`[A-Za-z0-9._-]`).
    public var marker: String
    /// The folder as the user named it; the pane expands `~` and enters it.
    public var directory: String
    /// The agent's argv, run by the pane with `exec` (the pane pid is the
    /// agent's).
    public var agentArgv: [String]
    public var path: Path
    /// Claude's config root from the same login environment as the PATH;
    /// nil when Temple has none (the launch resolves it with the PATH, or
    /// the agent keeps whatever its environment gives).
    public var claudeConfig: RemoteEnvironment.ClaudeConfig?
    /// Codex's home, the same way: from the login environment, or for a
    /// resume the home its conversation lives in.
    public var codexHome: RemoteEnvironment.CodexHome?
    /// The pinned server's socket, for an attach (nil: `-L temple`).
    public var socket: String?
    /// The staged script's name in the record directory (`LaunchStage`).
    public var stage: String
    /// The command line's `new --prompt`, for a creation: it travels in the
    /// staged script, the launch writes it to a private file beside the
    /// record, and the pane passes it to the agent as its last argument
    /// and deletes it, so it never counts against tmux's command size.
    public var prompt: Prompt?

    public struct Prompt: Sendable, Equatable {
        public var text: String
        /// How the agent takes it: after `--` (Claude, Codex), or as
        /// `--prompt-interactive=<text>` (`agy`, which has no `--`).
        public var style: String
        public init(text: String, agent: Agent) {
            self.text = text
            style = agent == .antigravity ? "agy" : "dashdash"
        }
    }

    public init(handle: String, marker: String, directory: String, agentArgv: [String], path: Path,
                claudeConfig: RemoteEnvironment.ClaudeConfig? = nil, codexHome: RemoteEnvironment.CodexHome? = nil,
                socket: String?, stage: String = "") {
        self.handle = handle; self.marker = marker; self.directory = directory
        self.agentArgv = agentArgv; self.path = path; self.claudeConfig = claudeConfig; self.codexHome = codexHome
        self.socket = socket; self.stage = stage
    }
}

/// tmux's words for a session that is not there: the one diagnostic that
/// proves absence, matched exactly for the name asked about.
enum TmuxDiagnostic {
    static func isMissing(_ output: RemoteOutput, session: String) -> Bool {
        output.status == 1 && output.firstErrorLine == "can't find session: \(session)"
    }

    static func socketMissing(_ stderr: String) -> Bool {
        stderr.contains("no server running on")
            || (stderr.contains("error connecting to") && stderr.contains("No such file or directory"))
    }
}

/// What asking a run's recorded tmux server to make its socket again found.
public enum SocketRepair: Sendable, Equatable {
    /// The server is still there and was signalled: ask tmux again.
    case signalled
    /// No such process, or not Temple's tmux server any more: the server
    /// the run was pinned to is gone.
    case serverGone
    /// No answer, or an answer this can't read: nothing is known.
    case unknown
}

/// The liveness contract (section 5): `has-session` against the pinned
/// socket, with stderr kept.
public enum Liveness: Sendable, Equatable {
    /// The server has the session.
    case present
    /// The pinned server answered and does not have it: the only answer of
    /// tmux's that ends a run.
    case absent
    /// Not tmux's answer but the host's: it has restarted since the session
    /// was started, which ended it (`HostBoot`, ADR-068).
    case hostRestarted
    /// Not tmux's answer either: there is no server at the run's socket, a
    /// signal to its recorded server did not bring one back, and no process
    /// on the host runs the session (ADR-069's look). The agent is gone
    /// (ADR-075).
    case serverGone
    /// Anything else. `socketMissing`: tmux said there is no server at the
    /// socket (`no server running on`, or `error connecting to … (No such
    /// file or directory)`), which in v1 is not proof: tmux can lose its
    /// socket while the server lives.
    case unknown(reason: String, socketMissing: Bool)
    /// The host did not answer (ssh failed, or no answer in time): nothing
    /// is known about the session, and asking again later may tell.
    case unreachable(reason: String)

    public static func classify(_ output: RemoteOutput, session: String) -> Liveness {
        guard output.reachedCommand else {
            return .unreachable(reason: output.firstErrorLine ?? "ssh exited with status \(output.status)")
        }
        if output.status == 0 { return .present }
        if TmuxDiagnostic.isMissing(output, session: session) { return .absent }
        let line = output.firstErrorLine ?? (output.status == 127 ? "tmux is not on PATH" : "tmux exited with status \(output.status)")
        return .unknown(reason: line, socketMissing: TmuxDiagnostic.socketMissing(output.stderr))
    }
}

/// Liveness with the session's attached count.
public enum Probe: Sendable, Equatable {
    case present(attached: Int)
    case absent
    case unknown(reason: String, reachedHost: Bool)
}

/// One decoded stop outcome, the same everywhere (implementation note 5):
/// the query succeeded without `temple-not-killed` → killed; the marker →
/// refused (another client is attached); the pinned server answered that the
/// session is not there (its exact words) → absent; anything else, a failure
/// or a deadline → unconfirmed. A cancelled query may already have taken
/// effect, so an unconfirmed stop is never retried automatically.
public enum StopOutcome: Sendable, Equatable {
    case killed
    case refused
    case absent
    /// `reachedHost` false: ssh never reached the host (the host did not
    /// answer); true: the command ran, or may have, and did not confirm.
    case unconfirmed(reason: String, reachedHost: Bool)

    public static let notKilledMarker = "temple-not-killed"

    public static func decode(_ output: RemoteOutput, session: String) -> StopOutcome {
        guard output.reachedCommand else {
            return .unconfirmed(reason: output.firstErrorLine ?? "ssh exited with status \(output.status)", reachedHost: false)
        }
        if output.stdout.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == notKilledMarker }) {
            return .refused
        }
        if output.status == 0 { return .killed }
        if TmuxDiagnostic.isMissing(output, session: session) { return .absent }
        return .unconfirmed(reason: output.firstErrorLine ?? "tmux exited with status \(output.status)", reachedHost: true)
    }

    /// A query that failed without an answer. A deadline may have reached
    /// the host; a process that never started did not.
    public static func failed(_ error: Error) -> StopOutcome {
        if case RemoteExecError.launchFailed? = error as? RemoteExecError {
            return .unconfirmed(reason: error.localizedDescription, reachedHost: false)
        }
        return .unconfirmed(reason: error.localizedDescription, reachedHost: true)
    }
}

/// Where launch records live on a host, and how they are written: a real
/// directory the user owns, mode 0700, not a symlink, checked before every
/// record operation; records written beside without following a link, then
/// moved into place. A stable location in the account's home, the same for
/// every connection: `~/.temple/launch/<marker>`.
public enum RecordDirectory {
    /// The locator a run row persists.
    public static func locator(marker: String) -> String { "~/.temple/launch/\(marker)" }

    /// The marker a locator names; nil for anything else.
    public static func marker(from locator: String) -> String? {
        let name = locator.split(separator: "/").last.map(String.init) ?? locator
        guard RemoteQuoting.isSafeToken(name), locator == Self.locator(marker: name) || locator == name else { return nil }
        return name
    }

    /// `temple_record_dir` prints the checked directory or fails. A mkdir
    /// that loses a race with another Temple operation (EEXIST) is not a
    /// failure: whatever exists, created by whom, passes the same checks
    /// (a real directory, not a symlink, this account's; `~/.temple` not
    /// group- or world-writable, `launch` exactly 0700) or the call fails.
    /// `temple_write <path> <text>` writes a record.
    static let functions = #"""
    temple_record_dir() {
      _d=$HOME/.temple; _r=$_d/launch; _u=$(id -u)
      [ -n "$HOME" ] || return 1
      umask 077
      { [ -L "$_d" ] || [ -d "$_d" ]; } || mkdir -m 700 "$_d" 2>/dev/null || :
      [ ! -L "$_d" ] || return 1
      [ -n "$(find "$_d" -maxdepth 0 -type d -user "$_u" ! -perm -020 ! -perm -002 2>/dev/null)" ] || return 1
      { [ -L "$_r" ] || [ -d "$_r" ]; } || mkdir -m 700 "$_r" 2>/dev/null || :
      [ ! -L "$_r" ] || return 1
      [ -n "$(find "$_r" -maxdepth 0 -type d -user "$_u" -perm 700 2>/dev/null)" ] || return 1
      printf '%s' "$_r"
    }
    temple_write() {
      rm -f "$1.tmp" && ( set -C; printf '%s\n' "$2" > "$1.tmp" ) && mv -f "$1.tmp" "$1"
    }
    """#
}

/// The hidden tmux server, one command queue per creation (section 4).
public struct TmuxKeepAlive: KeepAlive {
    public init() {}

    // MARK: Launch

    /// The launch script, staged on the host and run by the tab's short
    /// command (`LaunchStage.command`): a header of assignments holding
    /// every value of this launch (single-quoted), then one fixed body.
    ///
    /// - `create`: one client invocation, one command queue on one server:
    ///   configure, then `new-session` (no `-A`: a duplicate name is a loud
    ///   failure, never an attach to something Temple did not start), in `/`
    ///   (the pane enters the folder itself; `-c` is format-expanded by tmux,
    ///   so no user path goes there). The pane learns where to write its
    ///   record from `-e TEMPLE_RECORD`, and Claude's config root from
    ///   `-e TEMPLE_CFG` / `-e TEMPLE_CFG_VALUE` (`-e` values are not
    ///   format-expanded; measured on 3.2a, 3.4 and 3.7): always explicit,
    ///   set or unset, so an older server's environment never decides it.
    ///   The client's own failure goes to `<marker>.client`, apart from the
    ///   pane's `<marker>` (note 3): a tmux client can fail after the
    ///   session exists. Before that queue, one read (`show-environment
    ///   -g`) names what the running server's global environment holds,
    ///   and the queue unsets each of those names before `new-session`: with
    ///   `update-environment '*'` the pane then has exactly this client's
    ///   environment, never what the server was started with (a revoked
    ///   login token, 2026-11-26). Running panes keep their own. The
    ///   client itself runs with the login shell's exported environment
    ///   (asked by the bounded resolver, `env` frame, read back from
    ///   `/bin/sh`'s `export -p`), so a variable only the login files
    ///   export (`.zprofile`, `.zshrc`, `.profile`) is the tab's too, as
    ///   it is now. The exports are applied in the client's subshell only,
    ///   after every value of this launch is already in its argv, and
    ///   PATH stays the launch's (tmux copies the client's PATH over
    ///   `new-session -e`, measured on 3.8). `TMUX_TMPDIR` stays the
    ///   launch's too, set or unset, and `TMUX` stays unset: they decide
    ///   which server the client talks to, and every other query (the
    ///   `show-environment` read above, `has-session`, an unpinned attach,
    ///   stop) runs in ssh's environment, so a login file that exports
    ///   `TMUX_TMPDIR` must not send this one client to another server. A set
    ///   that `sh` cannot read back (a readonly name) is dropped whole,
    ///   and so is a login shell that does not answer within the budget:
    ///   the tab then has ssh's environment, as before. A `fallback` plan
    ///   (a login shell already known not to answer) does not ask again.
    /// - `attach`: `attach-session` on the pinned socket (`-S`), or on
    ///   `-L temple` when the run has no pin yet. It runs no pane command
    ///   and writes no record.
    ///
    /// PATH follows the plan: the resolved PATH, ssh's default environment,
    /// or (not resolved yet) the login shell asked here by the same bounded
    /// resolver the environment query uses, which also gives the config
    /// root when the plan has none. With neither, the config root is this
    /// environment's own, passed on explicitly.
    static func launchScript(mode: String, launch: RemoteLaunchPlan, pane: String) -> String {
        precondition(RemoteQuoting.isSafeToken(launch.handle) && RemoteQuoting.isSafeToken(launch.marker))
        let q = RemoteQuoting.quote
        var header = ["mode=\(mode)", "m=\(q(launch.marker))", "sock=\(q(launch.socket ?? ""))",
                      "s=\(q("temple-" + launch.handle))"]
        switch launch.path {
        case .resolved(let path): header += ["pm=resolved", "lp=\(q(path))"]
        case .fallback: header += ["pm=fallback", "lp="]
        case .unresolved: header += ["pm=resolve", "lp="]
        }
        switch launch.claudeConfig {
        case .set(let value)?: header += ["cs=set", "cv=\(q(value))"]
        case .unset?: header += ["cs=unset", "cv="]
        case nil: header += ["cs=", "cv="]
        }
        switch launch.codexHome {
        case .set(let value)?: header += ["xs=set", "xv=\(q(value))"]
        case .unset?: header += ["xs=unset", "xv="]
        case nil: header += ["xs=", "xv="]
        }
        header.append("pane=\(q(pane))")
        header.append("pp=\(q(launch.prompt?.text ?? ""))")
        header.append("pps=\(q(launch.prompt?.style ?? ""))")
        let resolver = launch.path == .unresolved || mode == "create" ? RemoteEnvironment.resolverFunction + "\n" : ""
        return header.joined(separator: "\n") + "\n" + resolver + RecordDirectory.functions + "\n" + launchBody
    }

    static var launchBody: String {
        """
        T=$(printf '\\t')
        unset TMUX
        le=
        case $mode:$pm in
          create:resolved|*:resolve)
            mk="__temple_env_$$__"
            if [ "$mode" = create ]; then
              e=$(temple_bounded "$mk" env) && temple_split_env "$e" "$mk" && e=$TEMPLE_ENV_FRAME && le=$TEMPLE_ENV_EXPORTS || e=
            else
              e=$(temple_bounded "$mk") || e=
            fi
            if [ "$pm" = resolve ] && [ -n "$e" ] && temple_parse_env "$e" "$mk"; then
              [ -n "$TEMPLE_ENV_PATH" ] && { PATH=$TEMPLE_ENV_PATH; export PATH; }
              [ -n "$cs" ] || { cs=$TEMPLE_ENV_CFG; cv=$TEMPLE_ENV_CFG_VALUE; }
              [ -n "$xs" ] || { xs=$TEMPLE_ENV_CDX; xv=$TEMPLE_ENV_CDX_VALUE; }
            fi ;;
        esac
        [ "$pm" != resolved ] || { PATH=$lp; export PATH; }
        if [ -n "$le" ]; then ( eval "$le" ) >/dev/null 2>&1 || le=; fi
        if [ -z "$cs" ]; then
          if [ -n "${CLAUDE_CONFIG_DIR+x}" ]; then cs=set; cv=$CLAUDE_CONFIG_DIR; else cs=unset; cv=; fi
        fi
        if [ -z "$xs" ]; then
          if [ -n "${CODEX_HOME+x}" ]; then xs=set; xv=$CODEX_HOME; else xs=unset; xv=; fi
        fi
        rd=
        if [ -n "$m" ]; then rd=$(temple_record_dir) || rd=; fi
        if [ -n "$rd" ]; then
          find "$rd" -type f -mmin +1440 -delete 2>/dev/null
          find "$rd" -mindepth 1 -maxdepth 1 -name '.run-*' -mmin +1440 -exec rm -rf {} + 2>/dev/null
        fi
        case $mode in
        attach)
          if [ -n "$sock" ]; then exec tmux -S "$sock" attach-session -t "=$s"; fi
          exec tmux -L temple attach-session -t "=$s" ;;
        create)
          r=; e=/dev/null; pf=
          if [ -n "$rd" ]; then r=$rd/$m; e=$rd/$m.err; rm -f "$e"; fi
          if [ -n "$pps" ]; then
            pf=-
            if [ -n "$rd" ]; then
              pf=$rd/$m.prompt; rm -f "$pf"
              ( umask 077; set -C; printf '%s' "$pp" > "$pf" ) 2>/dev/null || pf=-
            fi
          fi
          set --
          for n in $(tmux -L temple show-environment -g 2>/dev/null | sed -n 's/^\\([A-Za-z_][A-Za-z0-9_]*\\)=.*/\\1/p'); do
            set -- "$@" set-environment -g -u "$n" ';'
          done
          set -- -L temple -f /dev/null \(TmuxChain.head) "$@" new-session -s "$s" -c / -e PATH="$PATH" -e TEMPLE_RECORD="$r" \\
            -e TEMPLE_CFG="$cs" -e TEMPLE_CFG_VALUE="$cv" -e TEMPLE_CDX="$xs" -e TEMPLE_CDX_VALUE="$xv" \\
            -e TEMPLE_PROMPT="$pf" -e TEMPLE_PROMPT_STYLE="$pps" "$pane"
          ( TEMPLE_LAUNCH_PATH=$PATH; TEMPLE_LAUNCH_TTD=${TMUX_TMPDIR-}; TEMPLE_LAUNCH_TTS=${TMUX_TMPDIR+set}
            [ -z "$le" ] || eval "$le"; PATH=$TEMPLE_LAUNCH_PATH; export PATH
            if [ -n "$TEMPLE_LAUNCH_TTS" ]; then TMUX_TMPDIR=$TEMPLE_LAUNCH_TTD; export TMUX_TMPDIR; else unset TMUX_TMPDIR; fi
            unset TMUX TEMPLE_LAUNCH_PATH TEMPLE_LAUNCH_TTD TEMPLE_LAUNCH_TTS
            exec tmux "$@" ) 2>"$e"
          st=$?
          if [ "$st" -ne 0 ] && [ -n "$rd" ]; then
            temple_write "$rd/$m.client" "failed${T}tmux${T}${st}${T}$(head -n 1 "$e" 2>/dev/null)"
          fi
          [ -n "$rd" ] && rm -f "$e"
          exit "$st" ;;
        esac
        exit 2
        """
    }

    /// The pane, run by the server's `/bin/sh -c`, arguments `dir argv…`:
    /// expands `~`, enters the folder or reports that it could not, pipes
    /// what the pane shows (its first 64 KiB, `pipe-pane`) beside its record
    /// so an agent that fails at once leaves its own words, records `ok`
    /// with the remote clock, the canonical folder (trailing newlines
    /// kept), its own pid and start time, and the server it runs under
    /// (from `$TMUX`, parsed from the right: `<socket>,<server pid>,
    /// <session index>`), then `exec`s the agent: the pane pid is the
    /// agent's, and the diagnostics change nothing about liveness.
    /// `/proc/<pid>/stat` is read past the last `)` (note 2). The record
    /// directory is checked before it is written. Claude's config root is
    /// applied from the launch's `TEMPLE_CFG` (set, or unset so an older
    /// tmux server's value cannot win; anything else fails the launch with
    /// a `failed<TAB>cfg` record, never a silent fallback) and recorded as
    /// the agent will have it, hex-encoded: the transcript check inspects
    /// exactly that root. Codex's home is handed over and recorded the same
    /// way (`TEMPLE_CDX`, `cdx`, `failed<TAB>cdx`): the identity check and
    /// the suggestions look exactly there. The host's machine and boot are
    /// recorded too (`boot`, `HostBoot`): a later boot proves the agent
    /// ended. A `GPG_TTY` the login files
    /// exported is re-read here, where there is a terminal: `export
    /// GPG_TTY=$(tty)` asked with no terminal said "not a tty", which
    /// sends pinentry nowhere and fails a signed commit.
    public static var paneScript: String {
        RecordDirectory.functions + "\n" + HostBoot.function + "\n" + #"""
        d=$1; shift
        r=$TEMPLE_RECORD
        unset TEMPLE_RECORD
        T=$(printf '\t'); NL='
        '
        m=
        if [ -n "$r" ]; then rd=$(temple_record_dir) && [ "${r%/*}" = "$rd" ] && m=$r; fi
        rec() { [ -n "$m" ] || return 0; temple_write "$m" "$1"; }
        cs=$TEMPLE_CFG; cv=$TEMPLE_CFG_VALUE
        unset TEMPLE_CFG TEMPLE_CFG_VALUE
        case $cs in
          set) CLAUDE_CONFIG_DIR=$cv; export CLAUDE_CONFIG_DIR ;;
          unset) unset CLAUDE_CONFIG_DIR ;;
          *) rec "failed${T}cfg"; echo "Temple couldn't tell the agent which Claude config folder to use." >&2; exit 1 ;;
        esac
        if [ -n "${CLAUDE_CONFIG_DIR+x}" ]; then
          cfg="set${T}$(printf '%s' "$CLAUDE_CONFIG_DIR" | od -An -tx1 | tr -d ' \n')"
        else
          cfg=unset
        fi
        xs=$TEMPLE_CDX; xv=$TEMPLE_CDX_VALUE
        unset TEMPLE_CDX TEMPLE_CDX_VALUE
        case $xs in
          set) CODEX_HOME=$xv; export CODEX_HOME ;;
          unset) unset CODEX_HOME ;;
          *) rec "failed${T}cdx"; echo "Temple couldn't tell the agent which Codex home to use." >&2; exit 1 ;;
        esac
        if [ -n "${CODEX_HOME+x}" ]; then
          cdx="set${T}$(printf '%s' "$CODEX_HOME" | od -An -tx1 | tr -d ' \n')"
        else
          cdx=unset
        fi
        pf=$TEMPLE_PROMPT; ps=$TEMPLE_PROMPT_STYLE
        unset TEMPLE_PROMPT TEMPLE_PROMPT_STYLE
        if [ -n "$pf" ]; then
          if [ -f "$pf" ] && [ ! -L "$pf" ] && p=$(cat "$pf" && printf x); then
            rm -f "$pf"; p=${p%x}
            case $ps in agy) set -- "$@" "--prompt-interactive=$p" ;; *) set -- "$@" -- "$p" ;; esac
          else
            rec "failed${T}prompt"; echo "Temple couldn't hand the agent its first message." >&2; exit 1
          fi
        fi
        pst() { [ -r "/proc/$1/stat" ] || return 0; x=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; x=${x##*)}; set -- $x; [ $# -ge 20 ] || return 0; shift 19; printf '%s' "$1"; }
        if [ -n "${GPG_TTY+x}" ]; then gt=$(tty 2>/dev/null) && GPG_TTY=$gt && export GPG_TTY || unset GPG_TTY; fi
        case $d in "~") d=$HOME;; "~/"*) d=$HOME/${d#"~/"};; esac
        cd -- "$d" || { rec "failed${T}cd${T}$?"; exit 1; }
        if [ -n "$m" ] && [ -n "$TMUX_PANE" ]; then
          q=$(printf '%s' "$m.out" | sed "s/'/'\\\\''/g; s/#/##/g")
          tmux pipe-pane -t "$TMUX_PANE" "umask 077; exec head -c 65536 >> '$q'" 2>/dev/null
        fi
        w=$(pwd -P; printf x); w=${w%x}; w=${w%"$NL"}
        t=${TMUX%,*}; sp=${t##*,}; so=${t%,*}
        rec "ok${NL}epoch${T}$(date +%s)${NL}pane${T}$$${T}$(pst $$)${NL}server${T}${sp}${T}$(pst "$sp")${NL}socket${T}${so}${NL}cfg${T}${cfg}${NL}cdx${T}${cdx}${NL}boot${T}$(temple_boot "")${NL}dir${T}${w}"
        exec "$@"
        """#
    }

    /// The pane command tmux runs: `exec sh -c '<pane script>' temple-pane
    /// <dir> <argv…>`, quoted by the one quoting function.
    public static func paneCommand(directory: String, agentArgv: [String]) -> String {
        "exec " + RemoteQuoting.command(["sh", "-c", paneScript, "temple-pane", directory] + agentArgv)
    }

    public func createScript(_ launch: RemoteLaunchPlan) -> String {
        Self.launchScript(mode: "create", launch: launch,
                          pane: Self.paneCommand(directory: launch.directory, agentArgv: launch.agentArgv))
    }

    public func attachScript(_ launch: RemoteLaunchPlan) -> String {
        Self.launchScript(mode: "attach", launch: launch, pane: "")
    }

    // MARK: Queries

    static let tmuxFunction = #"t() { if [ -n "$sock" ]; then tmux -S "$sock" "$@"; else tmux -L temple "$@"; fi; }"#

    /// Arguments `socket session`.
    /// Arguments `pid start`: sends `SIGUSR1` to `pid` only if it is still
    /// Temple's tmux server (this account's; a tmux; on `/proc`, started at
    /// `start` when the record has one; otherwise `-L temple` on its command
    /// line and daemonized, its parent pid 1, which no client is), then
    /// gives it a moment to listen again. Prints
    /// `signalled` or `gone`; anything else is no answer.
    static let repairSocketScript = """
    p=$1; want=$2
    case $p in ''|*[!0-9]*) exit 2 ;; esac
    gone() { echo gone; exit 0; }
    # No such process is gone; a look that fails is no answer.
    ps -p "$p" >/dev/null 2>&1 || { kill -0 "$p" 2>/dev/null && exit 1; [ -d "/proc/$p" ] && exit 1; gone; }
    u=$(ps -o uid= -p "$p" 2>/dev/null | tr -d ' ') || exit 1
    [ -n "$u" ] || exit 1
    [ "$u" = "$(id -u)" ] || gone
    c=$(ps -o comm= -p "$p" 2>/dev/null) || exit 1
    case ${c##*/} in tmux*) ;; *) gone ;; esac
    if [ -n "$want" ] && [ -r "/proc/$p/stat" ]; then
      x=$(cat "/proc/$p/stat" 2>/dev/null) || exit 1
      x=${x##*)}; set -- $x
      [ $# -ge 20 ] || exit 1
      shift 19
      [ "$1" = "$want" ] || gone
    else
      a=$(ps -o args= -p "$p" 2>/dev/null) || exit 1
      case $a in *"-L temple"*) ;; *) gone ;; esac
      pp=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ') || exit 1
      [ "$pp" = 1 ] || gone
    fi
    kill -USR1 "$p" 2>/dev/null || exit 1
    echo signalled
    sleep 1
    """

    static let hasSessionScript = """
    sock=$1; s=$2
    \(tmuxFunction)
    t has-session -t "=$s"
    """

    /// Arguments `socket session`: present with its attached count, in one
    /// queue (`has-session` first: a target pane that names no session does
    /// not fail on its own).
    static let probeScript = """
    sock=$1; s=$2
    \(tmuxFunction)
    t has-session -t "=$s" ';' display-message -p -t "=$s:" '#{session_attached}'
    """

    /// Arguments `socket session wait`. Waits up to `wait` tenths of a
    /// second for the session's attached count to reach zero (Temple's own
    /// client was detached first, on this side), then one command queue in
    /// one client: `has-session` (a gone session answers with tmux's own
    /// words, never as a refusal), then the server checks that no client is
    /// attached and kills in the same queue, or prints `temple-not-killed`
    /// (implementation note 4). `display-message` and `if-shell` take a
    /// target pane, where an exact session is `=<name>:`.
    static let stopScript = """
    sock=$1; s=$2; w=$3
    \(tmuxFunction)
    i=0
    while [ "$i" -lt "$w" ]; do
      t has-session -t "=$s" 2>/dev/null || break
      n=$(t display-message -p -t "=$s:" '#{session_attached}' 2>/dev/null) || break
      [ "$n" = 0 ] && break
      sleep 0.1 2>/dev/null || sleep 1
      i=$((i+1))
    done
    t has-session -t "=$s" ';' if-shell -F -t "=$s:" '#{==:#{session_attached},0}' "kill-session -t =$s" 'display-message -p \(StopOutcome.notKilledMarker)'
    """

    public static let queryDeadline: TimeInterval = 5
    public static let stopDeadline: TimeInterval = 10

    /// Without a pinned socket (no record collected yet) the run is asked
    /// about on `-L temple`, but nothing that server says proves absence:
    /// the session may live on a server elsewhere.
    static let unpinned = "Temple has no record of the server this session was started on"

    public func liveness(session: String, socket: String?, using exec: RemoteExec) async -> Liveness {
        precondition(RemoteQuoting.isSafeToken(session))
        do {
            let liveness = Liveness.classify(try await exec.run(script: Self.hasSessionScript, args: [socket ?? "", session],
                                                                deadline: Self.queryDeadline), session: session)
            if socket == nil, liveness == .absent { return .unknown(reason: Self.unpinned, socketMissing: false) }
            return liveness
        } catch {
            return .unreachable(reason: error.localizedDescription)
        }
    }

    public func repairSocket(serverPID: Int, serverStart: String?, using exec: RemoteExec) async -> SocketRepair {
        guard serverPID > 1 else { return .serverGone }
        guard let output = try? await exec.run(script: Self.repairSocketScript, args: [String(serverPID), serverStart ?? ""],
                                               deadline: Self.queryDeadline),
              output.reachedCommand, output.status == 0 else { return .unknown }
        switch output.stdout.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "signalled": return .signalled
        case "gone": return .serverGone
        default: return .unknown
        }
    }

    public func probe(session: String, socket: String?, using exec: RemoteExec) async -> Probe {
        precondition(RemoteQuoting.isSafeToken(session))
        do {
            let output = try await exec.run(script: Self.probeScript, args: [socket ?? "", session], deadline: Self.queryDeadline)
            if output.reachedCommand, output.status == 0,
               let count = Int(output.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return .present(attached: count)
            }
            switch Liveness.classify(output, session: session) {
            case .absent: return socket == nil ? .unknown(reason: Self.unpinned, reachedHost: true) : .absent
            case .present: return .unknown(reason: "tmux answered without a count", reachedHost: true)
            case .hostRestarted, .serverGone: return .absent
            case .unknown(let reason, _): return .unknown(reason: reason, reachedHost: true)
            case .unreachable(let reason): return .unknown(reason: reason, reachedHost: false)
            }
        } catch {
            return .unknown(reason: error.localizedDescription, reachedHost: false)
        }
    }

    /// Throws only `CancellationError`, when the query was cancelled before
    /// any answer arrived: an answer that did arrive is always decoded.
    public func stop(session: String, socket: String?, waitTenths: Int, using exec: RemoteExec) async throws -> StopOutcome {
        precondition(RemoteQuoting.isSafeToken(session))
        do {
            let outcome = StopOutcome.decode(try await exec.run(script: Self.stopScript,
                                                                args: [socket ?? "", session, String(max(0, waitTenths))],
                                                                deadline: Self.stopDeadline), session: session)
            if socket == nil, outcome == .absent { return .unconfirmed(reason: Self.unpinned, reachedHost: true) }
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .failed(error)
        }
    }
}
