import Foundation

/// Where a session is running already, as a person would look for it.
public enum RunningPlace: Equatable, Sendable {
    /// Another tab of the Temple asking, whose agent went into the session.
    case ownTab
    /// A Temple: on this Mac, another than the one asking.
    case temple
    /// An app by its name ("Ghostty", "Visual Studio Code").
    case app(String)
    case tmux
    case ssh
    /// Running, with nothing to say where.
    case unnamed
}

/// Whether a session runs already on the machine it is about to be opened
/// on (ADR-069). There is no "not running": a look that found nothing says
/// only that, and a look that couldn't be finished says why.
public enum RunningCheck: Equatable, Sendable {
    case notSeen
    case running(RunningPlace)
    case unknown(reason: String)
}

/// What one look at a machine read, the same facts from this Mac's kernel
/// and from a host's shell, and the one judgement made from them.
public struct RunningFacts: Equatable, Sendable {
    /// Every process, read last: whatever the rest names is alive only if
    /// it is here.
    public var table: [ProcessEntry]
    /// Claude Code's own word for the conversation each of its processes is
    /// in (`sessions/<pid>.json`), which follows `/clear`, `/resume` and
    /// `/restart`; nil where that file couldn't be read.
    public var claimed: [Int32: String?]
    /// The processes with this session's own file open: Codex's rollout,
    /// Antigravity's lock.
    public var holders: Set<Int32>
    /// The processes with another session's file open.
    public var elsewhere: Set<Int32>
    /// What couldn't be read, each a reason.
    public var unread: [String]

    public init(table: [ProcessEntry], claimed: [Int32: String?] = [:], holders: Set<Int32> = [],
                elsewhere: Set<Int32> = [], unread: [String] = []) {
        self.table = table; self.claimed = claimed; self.holders = holders
        self.elsewhere = elsewhere; self.unread = unread
    }

    /// This Temple's own processes, which are not a second copy.
    public struct Own: Equatable, Sendable {
        /// This process.
        public var app: Int32
        /// The agents of its open tabs. Anything else under `app` belongs to
        /// a tab that was closed, and is on its way out.
        public var tabs: Set<Int32>
        public init(app: Int32, tabs: Set<Int32>) { self.app = app; self.tabs = tabs }
    }

    public func check(agent: Agent, sessionID: String, own: Own? = nil) -> RunningCheck {
        let id = sessionID.lowercased()
        let byPID = Dictionary(table.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var unread = unread
        for entry in table where Self.isAgentProgram(entry, agent) {
            let line = Self.lineage(of: entry, in: byPID)
            var inOwnTab = false
            if let own, line.contains(where: { $0.pid == own.app }) {
                inOwnTab = line.contains { own.tabs.contains($0.pid) }
                if !inOwnTab { continue }
            }
            // An open tab's command line is what it started with; what it
            // is in now is the tab's to know, or the agent's own word.
            let started = !inOwnTab && Self.names(entry, id)
            let runs: Bool
            switch agent {
            case .claude:
                switch claimed[entry.pid] {
                case .some(.some(let now)): runs = now.lowercased() == id
                case .some(.none):
                    runs = started
                    if !runs { unread.append("a running Claude Code couldn't be asked which session it is in") }
                case .none: runs = started
                }
            case .codex, .antigravity:
                if holders.contains(entry.pid) {
                    // The shared background server is no second copy: a new
                    // `codex resume` joins it.
                    runs = !(entry.parent <= 1 && entry.arguments.contains("app-server"))
                } else {
                    runs = started && !elsewhere.contains(entry.pid)
                }
            }
            if runs { return .running(inOwnTab ? .ownTab : Self.place(line)) }
        }
        if let reason = unread.first { return .unknown(reason: reason) }
        return .notSeen
    }

    /// Whether the process is the agent's own program: by the path it was
    /// started as, or the script its interpreter runs. A tmux server, an
    /// ssh client or an editor whose command line merely mentions the
    /// session is not.
    public static func isAgentProgram(_ entry: ProcessEntry, _ agent: Agent) -> Bool {
        let interpreters: Set<String> = ["node", "bun", "deno"]
        let looked = entry.arguments.prefix(interpreters.contains(entry.name) ? 4 : 1)
        let program = agent.binaryName
        return looked.contains { argument in
            argument.split(separator: "/").contains { $0 == program || $0.hasPrefix(program + "-") }
        }
    }

    private static func names(_ entry: ProcessEntry, _ id: String) -> Bool {
        entry.arguments.contains { argument in
            let argument = argument.lowercased()
            return argument == id || argument.hasSuffix("=" + id)
        }
    }

    /// The process, then its parents up to the first.
    private static func lineage(of entry: ProcessEntry, in table: [Int32: ProcessEntry]) -> [ProcessEntry] {
        var line = [entry]
        var seen: Set<Int32> = [entry.pid]
        while let parent = table[line[line.count - 1].parent], seen.insert(parent.pid).inserted { line.append(parent) }
        return line
    }

    private static func place(_ line: [ProcessEntry]) -> RunningPlace {
        for entry in line {
            if entry.name.hasPrefix("tmux") {
                // Temple's own server on a host, by its socket's name
                // (`-L temple`, or the title tmux gives itself on Linux).
                let temple = entry.arguments.dropFirst().contains {
                    $0.trimmingCharacters(in: CharacterSet(charactersIn: "()")).split(separator: "/").last == "temple"
                }
                return temple ? .temple : .tmux
            }
            if entry.name.hasPrefix("sshd") { return .ssh }
            if let app = app(entry) { return app == "Temple" ? .temple : .app(app) }
        }
        return .unnamed
    }

    /// The outermost app the process's own path is in. A host's table has
    /// its words split at spaces, so the path is put together again.
    private static func app(_ entry: ProcessEntry) -> String? {
        let command = entry.arguments.joined(separator: " ")
        guard command.hasPrefix("/"), let end = command.range(of: ".app/Contents/") else { return nil }
        let path = command[..<end.lowerBound]
        // A path further along is an argument's, not the program's.
        guard !path.contains(" /"), let name = path.split(separator: "/").last, !name.isEmpty else { return nil }
        return String(name)
    }
}

/// The session a file an agent keeps open belongs to, by its name: Codex's
/// `rollout-<time>-<id>.jsonl`, Antigravity's `presence/<id>.lock`.
public enum SessionFileName {
    public static func sessionID(_ agent: Agent, path: String) -> String? {
        let parts = path.split(separator: "/")
        guard let name = parts.last else { return nil }
        let stem: Substring
        switch agent {
        case .claude: return nil
        case .codex:
            guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
            // A reverted thread's is `…-<thread id>_<rollout id>`.
            stem = (name.dropLast(6).split(separator: "_").first ?? "").suffix(36)
        case .antigravity:
            guard name.hasSuffix(".lock"), parts.dropLast().last == "presence" else { return nil }
            stem = name.dropLast(5)
        }
        return UUID(uuidString: String(stem)) == nil ? nil : stem.lowercased()
    }
}
