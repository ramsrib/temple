import Foundation
import TempleCore

/// Whether a session is already running on a host (ADR-069): in that
/// machine's own Temple, a terminal, tmux. Asked just before Temple starts
/// a run that resumes it; the script only reads, and `RunningFacts` judges.
enum HostRunningCheck {
    static let deadline: TimeInterval = 10

    /// Arguments `agent program session [root...]`: the agent's folders to
    /// look in beside its usual one. Prints, tab-separated:
    ///
    /// - `claude <pid> <session>`: what each of Claude Code's process files
    ///   says (`-` when it can't be read);
    /// - `open <pid> <path>`: the session files the agent's processes have
    ///   open, from `/proc` or `lsof`;
    /// - `unread <reason>`: something that couldn't be looked at;
    /// - `table`, then every process. Read last, so a process that a line
    ///   above names and is not in it has ended.
    static let script = #"""
    agent=$1; prog=$2; shift 3
    unread() { printf 'unread\t%s\n' "$1"; }
    if [ "$agent" = claude ]; then
      for r in "$HOME/.claude" "$@"; do
        d=$r/sessions
        [ -d "$d" ] || continue
        { [ -r "$d" ] && [ -x "$d" ]; } || { unread "$d can't be read"; continue; }
        for f in "$d"/*.json; do
          p=${f##*/}; p=${p%.json}
          case $p in ''|*[!0-9]*) continue ;; esac
          s=$(sed -n 's/.*"sessionId"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9-]*\)".*/\1/p' "$f" 2>/dev/null | head -n 1)
          printf 'claude\t%s\t%s\n' "$p" "${s:--}"
        done
      done
    else
      pids=$(ps -A -o pid= -o args= | awk -v a="$prog" 'index($2 " " $3 " " $4 " " $5, a) { print $1 }')
      keep() { grep -E '/rollout-[^/]*\.jsonl$|/presence/[^/]*\.lock$' | while IFS= read -r l; do printf 'open\t%s\t%s\n' "$1" "$l"; done; }
      if [ -d /proc/self/fd ]; then
        for p in $pids; do
          [ -d "/proc/$p" ] || continue
          if [ -r "/proc/$p/fd" ] && [ -x "/proc/$p/fd" ]; then
            ls -l "/proc/$p/fd" 2>/dev/null | sed -n 's/.* -> //p' | keep "$p"
          elif [ -O "/proc/$p" ]; then unread "the files process $p has open can't be read"
          fi
        done
      elif [ -n "$pids" ]; then
        if L=$(command -v lsof 2>/dev/null) || { [ -x /usr/sbin/lsof ] && L=/usr/sbin/lsof; }; then
          for p in $pids; do
            "$L" -n -P -w -a -p "$p" -Fn 2>/dev/null </dev/null | sed -n 's/^n//p' | keep "$p"
          done
        else unread "this host has neither /proc nor lsof"
        fi
      fi
    fi
    printf 'table\n'
    ps -A -o pid= -o ppid= -o args= || exit 3
    """#

    static func run(agent: Agent, sessionID: String, roots: [String], using exec: RemoteExec) async -> RunningCheck {
        precondition(RemoteQuoting.isSafeToken(sessionID))
        let output: RemoteOutput
        do {
            output = try await exec.run(script: script, args: [agent.rawValue, agent.binaryName, sessionID] + roots,
                                        deadline: deadline)
        } catch {
            return .unknown(reason: error.localizedDescription)
        }
        guard output.reachedCommand else { return .unknown(reason: output.firstErrorLine ?? "the host didn't answer") }
        guard output.status == 0 else {
            return .unknown(reason: output.firstErrorLine ?? "the host's processes couldn't be listed")
        }
        guard let facts = parse(output.stdout, agent: agent, sessionID: sessionID) else {
            return .unknown(reason: "the host's answer couldn't be read")
        }
        return facts.check(agent: agent, sessionID: sessionID)
    }

    /// Nil for an answer cut short: no table, or an empty one.
    static func parse(_ text: String, agent: Agent, sessionID: String) -> RunningFacts? {
        var facts = RunningFacts(table: [])
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        var reachedTable = false
        while !reachedTable, let line = lines.next() {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "table": reachedTable = true
            case "unread" where fields.count > 1: facts.unread.append(fields[1])
            case "claude" where fields.count == 3:
                guard let pid = Int32(fields[1]) else { return nil }
                facts.claimed[pid] = .some(fields[2] == "-" ? nil : fields[2])
            case "open" where fields.count == 3:
                guard let pid = Int32(fields[1]) else { return nil }
                guard let id = SessionFileName.sessionID(agent, path: fields[2]) else { continue }
                if id == sessionID.lowercased() { facts.holders.insert(pid) } else { facts.elsewhere.insert(pid) }
            default: return nil
            }
        }
        guard reachedTable else { return nil }
        while let line = lines.next() {
            if let entry = ProcessListing.entry(line) { facts.table.append(entry) }
        }
        return facts.table.isEmpty ? nil : facts
    }
}
