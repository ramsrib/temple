import Foundation

/// Durable row presentation, independent of transcript availability.
public struct Session: Identifiable, Hashable, Sendable {
    public let state: SessionState
    public let resolution: MemberResolution?

    public init(state: SessionState, resolution: MemberResolution? = nil) {
        self.state = state
        self.resolution = resolution
    }

    /// The session: its id on its host (ADR-041). The same id on another
    /// host is another `Session`.
    public var id: SessionKey { state.key }
    /// The agent's session id, unique on this session's host only.
    public var sessionID: String { state.id }
    public var agent: Agent? { state.agent }
    public var host: HostID { state.host }
    public var directory: String? { state.directory }
    public var project: ProjectKey? { directory.map { ProjectKey(host: host, path: $0) } }
    public var canResume: Bool { agent != nil && directory != nil }
    /// What a session with no name of its own is called, everywhere.
    public static let untitled = "Untitled Session"
    /// The agent's or the transcript's title, unless it names nothing
    /// (`Agent.isPlaceholderTitle`).
    public var ownTitle: String? {
        func name(_ title: String?) -> String? {
            guard let title, !title.allSatisfy(\.isWhitespace),
                  agent?.isPlaceholderTitle(title, directory: directory) != true else { return nil }
            return title
        }
        return name(state.title) ?? name(state.generatedTitle)
    }
    /// The name a person gave it, else its own title: nil when it has
    /// neither. For callers that say something else about a nameless
    /// session (a notice's "the new Codex session in temple").
    public var namedTitle: String? { state.customName ?? ownTitle }
    public var displayTitle: String {
        namedTitle ?? Self.untitled
    }
    /// Every title the row knows the session by, the displayed one first:
    /// a rename (or the agent retitling itself) hides the original title
    /// from view, not from search. All of them come from the row; nothing
    /// is read from a transcript to search.
    public var searchTitles: [String] {
        var titles = [displayTitle]
        for title in [state.title, state.generatedTitle] {
            if let title, !title.isEmpty, !titles.contains(title) { titles.append(title) }
        }
        return titles
    }
    public var sortDate: Date { state.lastActiveAt ?? state.lastOpenedAt ?? state.joinedAt ?? .distantPast }
    /// The engine finished looking and no transcript carries this id: the
    /// row stays, but nothing on disk can resume it (pruned, or deleted).
    public var transcriptConfirmedMissing: Bool { resolution == .confirmedAbsent }
    /// Archived by Temple, not by the user (ADR-030): the CLI had removed its
    /// transcript, or its folder no longer exists. Only a person brings it
    /// back (the notice's Undo, Restore, opening it); a file or folder that
    /// turns up again does not.
    public var archivedByTemple: Bool { state.archived && state.archiveReason != nil }
    public var transcript: TranscriptLocator? {
        guard case .loaded(let locator) = resolution, locator.host == host else { return nil }
        return locator
    }
}
