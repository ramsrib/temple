import Darwin
import Foundation
import TempleCore

/// Whether a session is already running on this Mac (ADR-069): in
/// another tab, another Temple, a terminal, another app. Read from the kernel
/// and Claude Code's own process files, in a few milliseconds, just before a
/// resume starts.
public enum LocalRunningCheck {
    public struct Roots: Sendable {
        /// Claude Code's folder, the one with `projects` and `sessions`.
        public var claude: URL
        public init(claude: URL) { self.claude = claude }
        /// The stores Temple reads, the demo's when it runs on one.
        public static var live: Roots {
            let home = FileManager.default.homeDirectoryForCurrentUser
            let projects = StoreIO.envRoot("TEMPLE_CLAUDE_ROOT") ?? home.appendingPathComponent(".claude/projects", isDirectory: true)
            return Roots(claude: projects.deletingLastPathComponent())
        }
    }

    /// `tabs`: the agents of this Temple's open tabs. `app`: this Temple.
    public static func run(agent: Agent, sessionID: String, tabs: Set<Int32>, roots: Roots = .live,
                           app: Int32 = getpid()) -> RunningCheck {
        var claimed: [Int32: String?] = [:]
        var unread: [String] = []
        if agent == .claude {
            switch claims(in: roots.claude.appendingPathComponent("sessions", isDirectory: true)) {
            case .success(let found): claimed = found
            case .failure(let error): unread.append(error.reason)
            }
        }
        guard let processes = ProcessTree.processTable() else {
            return .unknown(reason: "the process list couldn't be read")
        }
        let table = processes.map { ProcessEntry(pid: $0.pid, parent: $0.parent, arguments: ProcessTree.arguments(of: $0.pid)) }
        var facts = RunningFacts(table: table, claimed: claimed, unread: unread)
        if agent != .claude {
            for entry in table where RunningFacts.isAgentProgram(entry, agent) {
                // A process that ended meanwhile has nothing open. One that
                // can't be read is judged by its command line.
                guard let paths = try? ProcessLocks.openPaths(entry.pid) else { continue }
                let ids = Set(paths.compactMap { SessionFileName.sessionID(agent, path: $0) })
                if ids.contains(sessionID.lowercased()) { facts.holders.insert(entry.pid) }
                else if !ids.isEmpty { facts.elsewhere.insert(entry.pid) }
            }
        }
        return facts.check(agent: agent, sessionID: sessionID, own: .init(app: app, tabs: tabs))
    }

    struct Unreadable: Error { let reason: String }

    /// Each process file's session. No folder means no Claude Code has run
    /// here in a version that keeps one.
    static func claims(in folder: URL) -> Result<[Int32: String?], Unreadable> {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return .success([:]) }
        catch { return .failure(Unreadable(reason: "\(folder.path) couldn't be read (\(error.localizedDescription))")) }
        struct File: Decodable { let sessionId: String }
        var claimed: [Int32: String?] = [:]
        for name in names where name.hasSuffix(".json") {
            guard let pid = Int32(name.dropLast(5)) else { continue }
            let file = (try? Data(contentsOf: folder.appendingPathComponent(name)))
                .flatMap { try? JSONDecoder().decode(File.self, from: $0) }
            claimed[pid] = .some(file?.sessionId)
        }
        return .success(claimed)
    }
}
