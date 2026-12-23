import Foundation
import TempleCore

/// The processes under a run's agent on its host, for Restart's question
/// (Mentes 339281ee). `ps -A -o pid= -o ppid= -o args=` reads the same on
/// Linux and macOS hosts; the pane's process is the agent (its launch
/// `exec`s it).
public enum ProcessListing {
    public enum Answer: Sendable, Equatable {
        /// The pane's pid and every process on the host.
        case listed(root: Int32, table: [ProcessEntry])
        /// tmux said the session doesn't exist: nothing runs under it. Any
        /// other tmux failure (a missing socket, an error) is `failed`.
        case gone
        case failed(String)
    }

    /// Arguments `socket session`. Prints `pane <pid>`, then the table.
    static let script = #"""
    sock=$1; s=$2
    t() { if [ -n "$sock" ]; then tmux -S "$sock" "$@"; else tmux -L temple "$@"; fi; }
    if ! p=$(t display-message -p -t "=$s:" '#{pane_pid}' 2>&1); then
      case $p in *"can't find session"*|*"session not found"*) echo gone; exit 0 ;; esac
      printf 'failed %s\n' "$(printf '%s' "$p" | head -n 1)"; exit 0
    fi
    case $p in ''|*[!0-9]*) printf 'failed tmux gave no pane: %s\n' "$p"; exit 0 ;; esac
    printf 'pane %s\n' "$p"
    ps -A -o pid= -o ppid= -o args= || exit 3
    """#

    public static let deadline: TimeInterval = 10

    public static func run(session: String, socket: String?, using exec: RemoteExec) async -> Answer {
        let output: RemoteOutput
        do {
            output = try await exec.run(script: script, args: [socket ?? "", session], deadline: deadline)
        } catch {
            return .failed(error.localizedDescription)
        }
        guard output.reachedCommand else { return .failed(output.firstErrorLine ?? "the host didn't answer") }
        guard output.status == 0 else { return .failed(output.firstErrorLine ?? "ps exited with status \(output.status)") }
        return parse(output.stdout)
    }

    static func parse(_ text: String) -> Answer {
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let first = lines.next() else { return .failed("the host's answer was empty") }
        if first == "gone" { return .gone }
        if first.hasPrefix("failed ") {
            let why = first.dropFirst(7).trimmingCharacters(in: .whitespaces)
            return .failed(why.isEmpty ? "tmux couldn't find the session's pane" : why)
        }
        guard first.hasPrefix("pane "), let root = Int32(first.dropFirst(5)) else {
            return .failed("the host's answer couldn't be read")
        }
        var table: [ProcessEntry] = []
        while let line = lines.next() {
            if let entry = entry(line) { table.append(entry) }
        }
        return .listed(root: root, table: table)
    }

    /// One line of the table; nil for one that isn't a process.
    static func entry(_ line: Substring) -> ProcessEntry? {
        let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard fields.count >= 2, let pid = Int32(fields[0]), let parent = Int32(fields[1]) else { return nil }
        let args = fields.count > 2 ? fields[2].split(separator: " ").map(String.init) : []
        return ProcessEntry(pid: pid, parent: parent, arguments: args)
    }
}
