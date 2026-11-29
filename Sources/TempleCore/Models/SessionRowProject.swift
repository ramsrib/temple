import Foundation

/// Durable rows grouped by owning host and directory.
public struct SessionRowProject: Identifiable, Equatable, Sendable {
    public let key: ProjectKey
    public let sessions: [Session]
    public init(key: ProjectKey, sessions: [Session]) {
        self.key = key; self.sessions = sessions
        self.lastActivity = sessions.map(\.sortDate).max() ?? .distantPast
    }
    public var localDirectoryURL: URL? { key.host.isLocal ? URL(fileURLWithPath: key.path) : nil }
    public var path: String { key.path }
    public var name: String { key.displayName }
    public var id: ProjectKey { key }
    public let lastActivity: Date

    public static func grouping(_ sessions: [Session]) -> [SessionRowProject] {
        let grouped = Dictionary(grouping: sessions.filter { $0.project != nil }) { $0.project! }
        return grouped.map { key, rows in
            SessionRowProject(key: key, sessions: rows.sorted {
                $0.sortDate == $1.sortDate ? $0.id < $1.id : $0.sortDate > $1.sortDate
            })
        }.sorted(by: moreRecent)
    }

    public static func moreRecent(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
        if lhs.key.host != rhs.key.host { return lhs.key.host.rawValue < rhs.key.host.rawValue }
        return lhs.key.path < rhs.key.path
    }
}

/// One machine's projects in the sidebar (or every project, ungrouped):
/// the ones shown, then the ones behind its "N more projects" row.
public struct SidebarProjectBlock: Equatable, Sendable, Identifiable {
    /// The machine, when the sidebar is grouped by machine; nil otherwise.
    public let host: HostID?
    /// Stable whether or not a heading is drawn: this Mac's block is the
    /// same block grouped or not, so its fold keeps its state.
    public var id: HostID { host ?? .local }
    public var shown: [SessionRowProject]
    public var folded: [SessionRowProject]
    public init(host: HostID?, shown: [SessionRowProject], folded: [SessionRowProject]) {
        self.host = host; self.shown = shown; self.folded = folded
    }
}
