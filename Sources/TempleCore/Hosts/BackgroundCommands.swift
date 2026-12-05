import Foundation

/// A process, as a host's process table lists it.
public struct ProcessEntry: Sendable, Equatable {
    public let pid: Int32
    public let parent: Int32
    /// Its argument vector; empty when it couldn't be read.
    public let arguments: [String]

    public init(pid: Int32, parent: Int32, arguments: [String]) {
        self.pid = pid; self.parent = parent; self.arguments = arguments
    }

    /// The executable's name, from `argv[0]`: "zsh" for "/bin/zsh" and for
    /// a login shell's "-zsh".
    public var name: String {
        guard let first = arguments.first else { return "" }
        let base = first.split(separator: "/").last.map(String.init) ?? first
        return base.hasPrefix("-") ? String(base.dropFirst()) : base
    }
}

/// What an agent has left running that a restart would end (Mentes
/// 339281ee): the commands it started in a shell, a background task, a
/// watcher, a monitor. Agents run every command through a shell, while
/// their own helpers are not shells: Claude Code's `caffeinate`, an MCP
/// server (`node`, `python`), Codex's native binary behind its npm
/// launcher. So a command is a shell under the agent whose parent is not
/// a shell, named by the first thing it runs.
public enum BackgroundCommands {
    static let shells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "ksh", "tcsh", "csh", "nu"]

    /// The commands running under `root`, one line each, in pid order.
    public static func under(_ root: Int32, in table: [ProcessEntry]) -> [String] {
        var children: [Int32: [ProcessEntry]] = [:]
        for entry in table where entry.pid != entry.parent { children[entry.parent, default: []].append(entry) }
        for key in children.keys { children[key]?.sort { $0.pid < $1.pid } }
        func isShell(_ entry: ProcessEntry) -> Bool { shells.contains(entry.name) }
        var commands: [String] = []
        var seen: Set<Int32> = [root]
        func walk(_ pid: Int32, underShell: Bool) {
            for child in children[pid] ?? [] where seen.insert(child.pid).inserted {
                if isShell(child), !underShell {
                    commands.append(describe(child, children: children))
                    walk(child.pid, underShell: true)
                } else {
                    walk(child.pid, underShell: underShell || isShell(child))
                }
            }
        }
        walk(root, underShell: false)
        return commands
    }

    /// A shell is named by the first program it runs (`npm run dev`), or,
    /// running nothing right now, by its own command (`sleep`-free loops,
    /// `wait`): the agent's wrapper around it is noise.
    static func describe(_ shell: ProcessEntry, children: [Int32: [ProcessEntry]]) -> String {
        var queue = children[shell.pid] ?? []
        while !queue.isEmpty {
            let next = queue.removeFirst()
            if !shells.contains(next.name), !next.arguments.isEmpty { return line(next.arguments) }
            queue.append(contentsOf: children[next.pid] ?? [])
        }
        if let script = shell.arguments.last, shell.arguments.count > 1 { return line([script]) }
        return shell.name.isEmpty ? "a shell" : "\(shell.name) (a shell)"
    }

    /// One line, at most 80 characters.
    static func line(_ arguments: [String]) -> String {
        let text = arguments.joined(separator: " ").split(whereSeparator: \.isNewline).joined(separator: " ")
        return text.count > 80 ? String(text.prefix(79)) + "…" : text
    }
}
