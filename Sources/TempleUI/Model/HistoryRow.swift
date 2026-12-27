import Foundation
import TempleCore

/// One History row's identity: the host and agent that offer the session,
/// and its id. Two hosts — or two agents on one host — can list the same id,
/// and each is its own row. Membership is looked up separately, by the
/// session id alone, which is unique in Temple (`TempleDB.join`).
public struct HistoryKey: Hashable, Sendable {
    public let host: HostID
    /// Nil only for a member that never recorded its agent (a legacy row).
    public let agent: Agent?
    public let sessionID: String

    public init(host: HostID, agent: Agent?, sessionID: String) {
        self.host = host; self.agent = agent; self.sessionID = sessionID
    }

    public init(_ summary: TranscriptSummary) {
        self.init(host: summary.locator.host, agent: summary.agent, sessionID: summary.id)
    }

    public init(_ member: Session) {
        self.init(host: member.host, agent: member.agent, sessionID: member.sessionID)
    }
}

/// Where a row stands against Temple: the status column says it, and the
/// row's tone follows it.
public enum HistoryStanding: Equatable, Sendable {
    /// In Temple and in play: what the sidebar and ⌘K show.
    case inTemple
    /// In Temple and put away (ADR-031): by its own flag, or its project's mask.
    case archived(ArchiveStatus)
    /// On disk, not Temple's.
    case outside
    /// Its id is Temple's on another host or as another agent.
    case conflict(JoinConflict)
}

/// Why an archived row is away, as its tooltip says it.
public enum ArchiveStatus: Equatable, Sendable {
    /// The user's archive; the date is unknown for one from before v12.
    case byUser(at: Date?)
    /// Temple's archive (ADR-030), with its reason.
    case byTemple(ArchiveReason)
    /// The row's project is archived (the project mask, ADR-017).
    case withProject(ProjectKey)
}

/// A condition a member is in, tagged after its title.
public enum HistoryConditionTag: Equatable, Sendable {
    case noTranscript, noFolder

    public var label: String {
        switch self {
        case .noTranscript: "No transcript"
        case .noFolder: "No folder"
        }
    }

    /// Plain-English short badge shown beside the session title in the list.
    public var pillLabel: String {
        switch self {
        case .noTranscript: "Missing file"
        case .noFolder: "Folder missing"
        }
    }
}

/// Time-window filter for the History facet rail.
public enum HistoryTimeRange: String, CaseIterable, Identifiable, Sendable {
    case any, today, last7Days, last30Days

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .any: "Any time"
        case .today: "Today"
        case .last7Days: "7 days"
        case .last30Days: "30 days"
        }
    }

    func admits(_ rowDay: Date, today: Date, calendar: Calendar) -> Bool {
        switch self {
        case .any:
            return true
        case .today:
            return rowDay >= today
        case .last7Days:
            guard let cutoff = calendar.date(byAdding: .day, value: -6, to: today) else { return true }
            return rowDay >= cutoff
        case .last30Days:
            guard let cutoff = calendar.date(byAdding: .day, value: -29, to: today) else { return true }
            return rowDay >= cutoff
        }
    }
}

/// Explains why a non-title field matched the active search query so the row
/// can render a quiet second-line snippet only when useful.
public enum HistoryMatchHint: Equatable, Sendable {
    case branch(String)
    case message(String)
}

/// History's union, durable member presentation plus optional catalog
/// facts, with everything the row draws computed once when the projection
/// builds it (`HistoryRowBuilder`, off the main actor). The row view looks
/// nothing up: no tab scan, no formatter, no overlay read. Two rows that
/// draw the same compare equal, so an unchanged projection publishes
/// nothing.
public struct HistoryRow: Identifiable, Equatable, Sendable {
    public let id: HistoryKey
    /// For a member attached to a catalog row, its activity time is dropped
    /// here: the row shows disk time, so activity cannot change it.
    public let member: Session?
    public let catalog: TranscriptSummary?
    /// A catalog row whose id is already Temple's on another host, or as
    /// another agent: shown as the catalog has it, never attached to that
    /// member, and never imported or opened from here.
    public let conflict: JoinConflict?
    /// The session as another Temple on its host lists it (a host's page):
    /// alone for a session not Temple's here, or beside the member it is,
    /// whose own presentation it never changes. Its folder is where Open
    /// launches a member that records none.
    public let peer: PeerRow?

    // MARK: Presentation, precomputed

    public let title: String
    public let updatedAt: Date
    /// The start of `updatedAt`'s day in the projection's calendar; the
    /// distant past for an undated row.
    let day: Date
    /// "14:02"; empty for an undated row.
    public let timeText: String
    public let project: ProjectKey?
    /// "raven", "raven @box", or "No project".
    public let projectName: String
    public let standing: HistoryStanding
    /// Proven: the engine's completed verdict, Temple's recorded reason, or
    /// for an archived member (which the engine no longer watches) a
    /// completed listing of its agent without it. A catalog row is a file on
    /// disk, so never.
    public let transcriptMissing: Bool
    /// The owning host said the member's folder is missing, or Temple
    /// archived it for that.
    public let folderMissing: Bool
    /// A person restored it, and the sweep leaves it alone (ADR-030).
    public let kept: Bool
    public let canResume: Bool
    /// The row has a resume command to copy (an agent and a folder).
    public let hasResumeCommand: Bool
    /// In Temple, not archived, and no tab open on it when the projection ran.
    /// The action rechecks the live tab set.
    public let canArchive: Bool
    /// The row's project is archived: Restore project applies.
    public let projectArchived: Bool
    let colorMark: TabColorMark?
    /// The status column's tooltip: the membership line, the Restore
    /// button's, or a conflict's message.
    public let statusTooltip: String?
    public let conditionTag: HistoryConditionTag?
    public let tagTooltip: String?
    /// "In Temple · opened Sep 25".
    public let membershipTooltip: String
    /// The last message and the details too loose for a column.
    public let rowTooltip: String
    /// Lowercased title, folder, branch and last message, for search.
    let searchKey: [UInt8]
    let idKey: [UInt8]

    public var sessionID: String { id.sessionID }
    public var host: HostID { id.host }
    public var agent: Agent? { member != nil ? member?.agent : catalog?.agent ?? peer?.agent }
    public var projectPath: String { project?.path ?? "" }
    public var isMember: Bool { member != nil }
    public var isArchived: Bool { if case .archived = standing { true } else { false } }
    /// Outside Temple and free to join from this row.
    public var canImport: Bool { member == nil && conflict == nil }
    public var localURL: URL? { catalog?.locator.localURL ?? member?.transcript?.localURL }
    /// The session's transcript locator on its owning host, for reading
    /// previews through `HostSessionSource.conversation`.
    public var transcriptLocator: TranscriptLocator? { catalog?.locator ?? member?.transcript ?? peer?.locator }
    public var gitBranch: String? { catalog?.gitBranch }
    public var model: String? { catalog?.model }
    public var messageCount: Int? { catalog?.messageCount }
    public var lastMessagePreview: String? { catalog?.lastMessagePreview }
    public var firstPrompt: String? { catalog?.firstPrompt ?? catalog?.historyPrompt }
    public var createdAt: Date? { catalog?.createdAt ?? member?.state.joinedAt }
    /// Computed when an action asks, never stored or drawn.
    public var resumeArgv: [String] {
        if let member { return SessionLauncher.resumeArgv(member) }
        if let catalog { return catalog.agent.resumeArgv(sessionID: catalog.id) }
        return peer.map { $0.agent.resumeArgv(sessionID: $0.id) } ?? []
    }
    public var archiveStatus: ArchiveStatus? {
        if case .archived(let status) = standing { return status }
        return nil
    }

    /// A row built outside a projection (tests, a one-off): nothing archived
    /// by project, no tab open, no folder evidence.
    public init(member: Session? = nil, catalog: TranscriptSummary? = nil, conflict: JoinConflict? = nil,
                peer: PeerRow? = nil) {
        self = HistoryRowBuilder().row(member: member, catalog: catalog, conflict: conflict, peer: peer,
                                       context: HistoryRowBuilder.Context())
    }

    fileprivate init(id: HistoryKey, member: Session?, catalog: TranscriptSummary?, conflict: JoinConflict?, peer: PeerRow?,
                     title: String, updatedAt: Date, day: Date, timeText: String, project: ProjectKey?,
                     projectName: String, standing: HistoryStanding, transcriptMissing: Bool,
                     folderMissing: Bool, kept: Bool, canResume: Bool, hasResumeCommand: Bool, canArchive: Bool,
                     projectArchived: Bool, colorMark: TabColorMark?, statusTooltip: String?,
                     conditionTag: HistoryConditionTag?, tagTooltip: String?, membershipTooltip: String,
                     rowTooltip: String, searchKey: [UInt8], idKey: [UInt8]) {
        self.id = id; self.member = member; self.catalog = catalog; self.conflict = conflict; self.peer = peer
        self.title = title; self.updatedAt = updatedAt; self.day = day; self.timeText = timeText
        self.project = project; self.projectName = projectName; self.standing = standing
        self.transcriptMissing = transcriptMissing; self.folderMissing = folderMissing; self.kept = kept
        self.canResume = canResume; self.hasResumeCommand = hasResumeCommand; self.canArchive = canArchive; self.projectArchived = projectArchived
        self.colorMark = colorMark; self.statusTooltip = statusTooltip; self.conditionTag = conditionTag
        self.tagTooltip = tagTooltip; self.membershipTooltip = membershipTooltip; self.rowTooltip = rowTooltip
        self.searchKey = searchKey; self.idKey = idKey
    }

    /// Case-insensitive match over everything the row shows or hides in its
    /// tooltip, plus an id prefix (a pasted id from a log finds its row).
    /// Supports both single-term and multi-word (AND) queries; `needle` is
    /// already lowercased UTF-8.
    func matches(_ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        if idKey.count >= needle.count, idKey.starts(with: needle) { return true }
        if !needle.contains(0x20) && !needle.contains(0x09) {
            return Self.contains(needle, in: searchKey)
        }
        let tokens = needle.split { $0 == 0x20 || $0 == 0x09 }
        guard tokens.count > 1, tokens.allSatisfy({ $0.count >= 2 }) else {
            return Self.contains(needle, in: searchKey)
        }
        for token in tokens {
            let slice = Array(token)
            let matchesID = idKey.count >= slice.count && idKey.starts(with: slice)
            if !matchesID && !Self.contains(slice, in: searchKey) { return false }
        }
        return true
    }

    private static func contains(_ pin: [UInt8], in hay: [UInt8]) -> Bool {
        guard hay.count >= pin.count else { return false }
        return hay.withUnsafeBufferPointer { h in
            pin.withUnsafeBufferPointer { p in
                memmem(h.baseAddress, h.count, p.baseAddress, p.count) != nil
            }
        }
    }

    /// When a search query matched the branch or last message rather than the
    /// title, returns the snippet so the row can explain why it appeared.
    func matchHint(for query: String) -> HistoryMatchHint? {
        let tokens = query.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !tokens.isEmpty else { return nil }
        let lowerTitle = title.lowercased()
        if tokens.allSatisfy({ lowerTitle.contains($0) }) { return nil }
        if let branch = gitBranch, !branch.isEmpty {
            let lowerBranch = branch.lowercased()
            if tokens.allSatisfy({ lowerBranch.contains($0) }) { return .branch(branch) }
        }
        if let preview = lastMessagePreview, !preview.isEmpty {
            let lowerPreview = preview.lowercased()
            if tokens.contains(where: { lowerPreview.contains($0) }) {
                return .message(Self.windowedSnippet(preview, tokens: tokens))
            }
        }
        return nil
    }

    /// Crops a long message snippet around the first matching token, snapping
    /// cleanly to word boundaries so words are never sliced in half. Searches
    /// `text` directly with `.caseInsensitive` so Unicode case-folding length
    /// differences (e.g. Turkish `İ`) can never produce out-of-bounds indices.
    static func windowedSnippet(_ text: String, tokens: [String], radius: Int = 44) -> String {
        guard text.count > 108, !tokens.isEmpty else { return text }
        var matchIndex: String.Index?
        for token in tokens {
            if let range = text.range(of: token, options: .caseInsensitive) {
                if matchIndex == nil || range.lowerBound < matchIndex! {
                    matchIndex = range.lowerBound
                }
            }
        }
        guard let anchor = matchIndex else { return text }
        let rawStart = text.index(anchor, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        var start = rawStart
        if start > text.startIndex {
            if let space = text[start..<anchor].firstIndex(where: \.isWhitespace) {
                start = text.index(after: space)
            }
        }
        let rawEnd = text.index(anchor, offsetBy: radius + 54, limitedBy: text.endIndex) ?? text.endIndex
        var end = rawEnd
        if end < text.endIndex {
            if let space = text[anchor..<end].lastIndex(where: \.isWhitespace), space > start {
                end = space
            }
        }
        let prefix = start > text.startIndex ? "…" : ""
        let suffix = end < text.endIndex ? "…" : ""
        return prefix + text[start..<end].trimmingCharacters(in: .whitespacesAndNewlines) + suffix
    }
}

/// Builds rows with their presentation. Owned by the projection (off the
/// main actor), which keeps one for its formatters and folder cache; a test
/// builds one for a single row.
final class HistoryRowBuilder {
    /// What a row's standing depends on beyond its own member and catalog
    /// entry, as values.
    struct Context {
        var archivedProjects: Set<ProjectKey> = []
        var openTabs: Set<SessionKey> = []
        var folders: [ProjectKey: DirectoryEvidence] = [:]
        /// Each host's completed listing (`CatalogCompletion.coverage`).
        var coverage: [HostID: CatalogCoverage] = [:]
    }

    let calendar: Calendar
    private let timeFormatter: DateFormatter
    private let dayFormatter: DateFormatter
    private var folderNames: [String: String] = [:]

    init(calendar: Calendar = .current) {
        self.calendar = calendar
        timeFormatter = DateFormatter()
        timeFormatter.locale = Locale(identifier: "en_US_POSIX")
        timeFormatter.dateFormat = "HH:mm"
        timeFormatter.calendar = calendar
        timeFormatter.timeZone = calendar.timeZone
        dayFormatter = DateFormatter()
        dayFormatter.locale = Locale(identifier: "en_US_POSIX")
        dayFormatter.dateFormat = "MMM d"
        dayFormatter.calendar = calendar
        dayFormatter.timeZone = calendar.timeZone
    }

    /// "~/Projects/x" for a local path; a remote host's path as it is.
    func folderDisplay(_ key: ProjectKey) -> String {
        guard key.host.isLocal else { return key.path }
        if let hit = folderNames[key.path] { return hit }
        let name = (key.path as NSString).abbreviatingWithTildeInPath
        folderNames[key.path] = name
        return name
    }

    /// The folder a project sits in, home abbreviated: "~/Projects/active".
    func parentFolder(_ key: ProjectKey) -> String {
        let parent = (key.path as NSString).deletingLastPathComponent
        return key.host.isLocal ? (parent as NSString).abbreviatingWithTildeInPath : parent
    }

    func row(member: Session?, catalog: TranscriptSummary?, conflict: JoinConflict?, peer: PeerRow? = nil,
             context: Context) -> HistoryRow {
        precondition(member != nil || catalog != nil || peer != nil)
        precondition(conflict == nil || (member == nil && (catalog != nil || peer != nil)))
        // Attached to a catalog row, a member shows disk time: its activity
        // is left out so a touch compares equal.
        var member = member
        if let attached = member, catalog != nil, attached.state.lastActiveAt != nil {
            var state = attached.state
            state.lastActiveAt = nil
            member = Session(state: state, resolution: attached.resolution)
        }
        let id = catalog.map(HistoryKey.init) ?? member.map(HistoryKey.init) ?? peer!.key
        // A catalog row's placeholder reads as a member's does.
        let catalogTitle = catalog.map { $0.agent.isPlaceholderTitle($0.catalogTitle, directory: $0.catalogDirectory) ? Session.untitled : $0.catalogTitle }
        let title = member?.displayTitle ?? catalogTitle ?? peer!.displayTitle
        let updatedAt = catalog?.modifiedAt ?? member?.sortDate ?? peer?.lastActiveAt ?? .distantPast
        let undated = updatedAt == .distantPast
        let day = undated ? Date.distantPast : calendar.startOfDay(for: updatedAt)
        let project: ProjectKey? = {
            // A member's own folder only: another Temple's is a launch hint
            // (section 4), never where this Temple files the row.
            if let member { return member.project }
            if let catalog {
                // No folder at all is "No project", not a key for the empty path ("/").
                return catalog.catalogDirectory.isEmpty ? nil : ProjectKey(host: catalog.locator.host, path: catalog.catalogDirectory)
            }
            return peer?.project
        }()

        var standing: HistoryStanding = .outside
        var transcriptMissing = false
        var folderMissing = false
        var kept = false
        var projectArchived = false
        if let conflict {
            standing = .conflict(conflict)
        } else if let member {
            let state = member.state
            projectArchived = project.map { context.archivedProjects.contains($0) } ?? false
            if projectArchived, let project {
                standing = .archived(.withProject(project))
            } else if state.archived {
                standing = .archived(state.archiveReason.map(ArchiveStatus.byTemple) ?? .byUser(at: state.archivedAt))
            } else {
                standing = .inTemple
            }
            let archived = standing != .inTemple
            kept = !archived && state.keptAt != nil
            if catalog == nil {
                transcriptMissing = member.transcriptConfirmedMissing
                    || (member.archivedByTemple && state.archiveReason == .transcriptMissing)
                    || (archived && Self.provenUnlisted(member, context: context))
            }
            folderMissing = (project.map { context.folders[$0] == .missing } ?? false)
                || (member.archivedByTemple && state.archiveReason == .folderMissing)
        }

        let archived: Bool = { if case .archived = standing { return true }; return false }()
        let canResume: Bool = {
            if conflict != nil { return false }
            // Another Temple's row opens on its host.
            guard let member else { return catalog != nil || peer != nil }
            // A member with no folder recorded opens in its peer's (section 4).
            return (member.canResume || (peer != nil && member.agent != nil)) && !(archived && (transcriptMissing || folderMissing))
        }()
        let openTab = member.map { context.openTabs.contains($0.id) } ?? false
        let canArchive = member != nil && !archived && !openTab
        let tag: HistoryConditionTag? = member == nil ? nil
            : transcriptMissing ? .noTranscript : folderMissing ? .noFolder : nil
        let folder = project.map(folderDisplay) ?? ""
        let membership = Self.membershipTooltip(member?.state, dayFormatter: dayFormatter)
        let statusTooltip: String? = {
            switch standing {
            case .inTemple: return membership
            case .archived(let status): return self.restoreTooltip(status, folder: folder)
            case .conflict(let conflict): return conflict.message
            case .outside: return nil
            }
        }()
        let tagTooltip = tag.map {
            Self.tagTooltip($0, standing: standing, kept: kept, folder: folder, statusTooltip: statusTooltip)
        }

        var details: [String] = []
        if let model = catalog?.model { details.append(model) }
        if let count = catalog?.messageCount { details.append("\(count) messages") }
        let localURL = catalog?.locator.localURL ?? member?.transcript?.localURL
        if let url = localURL { details.append((url.path as NSString).abbreviatingWithTildeInPath) }
        // Another Temple's row: how to continue it, since its only button is Import.
        let peerLine = peer.flatMap { peer in
            conflict == nil && canResume ? "Double-click or press Return to continue it here; it runs on \(peer.host.displayName)." : nil
        }
        let rowTooltip = [conflict?.message, peerLine, catalog?.lastMessagePreview, details.joined(separator: " · ")]
            .compactMap { $0 }
            .joined(separator: "\n")
        // The displayed title and every original one the row or its listing
        // has: a renamed session is still found by what it was first called.
        var titles = member?.searchTitles ?? [title]
        for listed in [catalog?.titleFact, catalog?.firstPrompt, peer?.customName, peer?.title] {
            if let listed, !listed.isEmpty, !titles.contains(listed) { titles.append(listed) }
        }
        let searchable = (titles + [project?.path ?? "", catalog?.gitBranch ?? "", catalog?.lastMessagePreview ?? ""])
            .joined(separator: "\n").lowercased()

        return HistoryRow(
            id: id, member: member, catalog: catalog, conflict: conflict, peer: peer,
            title: title, updatedAt: updatedAt, day: day,
            timeText: undated ? "" : timeFormatter.string(from: updatedAt),
            project: project, projectName: project?.displayName ?? "No project",
            standing: standing, transcriptMissing: transcriptMissing, folderMissing: folderMissing,
            kept: kept, canResume: canResume,
            hasResumeCommand: !(member.map(SessionLauncher.resumeArgv) ?? catalog.map { $0.agent.resumeArgv(sessionID: $0.id) }
                ?? peer.map { $0.agent.resumeArgv(sessionID: $0.id) } ?? []).isEmpty,
            canArchive: canArchive, projectArchived: projectArchived,
            colorMark: (member != nil ? member?.state.color : peer?.color).flatMap(TabColorMark.init(rawValue:)),
            statusTooltip: statusTooltip, conditionTag: tag, tagTooltip: tagTooltip,
            membershipTooltip: membership, rowTooltip: rowTooltip,
            searchKey: Array(searchable.utf8), idKey: Array(id.sessionID.lowercased().utf8))
    }

    /// An archived member that a completed listing of its agent found no
    /// file for: the engine no longer watches it, so this is the only verdict
    /// there is (ADR-031). A file that was found but did not read (unreadable,
    /// mismatched, changing) is a candidate, not an absence. An agentless
    /// member needs every agent's listing.
    private static func provenUnlisted(_ member: Session, context: Context) -> Bool {
        guard let complete = context.coverage[member.host] else { return false }
        let agents = member.agent.map { [$0] } ?? Agent.agentlessRowAgents
        return agents.allSatisfy { complete.provesAbsent(member.sessionID, agent: $0) }
    }

    /// "In Temple · opened Sep 25" — how and when it joined, where known.
    static func membershipTooltip(_ state: SessionState?, dayFormatter: DateFormatter) -> String {
        guard let state, let date = state.joinedAt else { return "In Temple" }
        let verb: String
        switch state.joinedVia {
        case .created: verb = "started"
        case .opened: verb = "opened"
        case .imported: verb = "imported"
        case nil: return "In Temple"
        }
        return "In Temple · \(verb) \(dayFormatter.string(from: date))"
    }

    func restoreTooltip(_ status: ArchiveStatus, folder: String) -> String {
        Self.restoreTooltip(status, folder: folder, dayFormatter: dayFormatter)
    }

    /// One sentence of fact, one of what Restore does.
    private static func restoreTooltip(_ status: ArchiveStatus, folder: String,
                                       dayFormatter: DateFormatter? = nil) -> String {
        switch status {
        case .byUser(let at):
            let when = at.flatMap { date in dayFormatter.map { " on \($0.string(from: date))" } } ?? ""
            return "You archived it\(when). Restore puts it back in the sidebar."
        case .byTemple(let reason) where reason == .transcriptMissing:
            return "No transcript on disk carries this session, so Temple archived it; it can't be resumed. Restore puts it back in the sidebar anyway."
        case .byTemple(let reason) where reason == .folderMissing:
            return "The folder \(folder) no longer exists, so Temple archived it. Restore puts it back in the sidebar anyway."
        case .byTemple:
            return "Temple archived it. Restore puts it back in the sidebar."
        case .withProject(let project):
            return "Its project \(project.displayName) is archived. Restore brings back this session; the rest of \(project.displayName) stays archived."
        }
    }

    private static func tagTooltip(_ tag: HistoryConditionTag, standing: HistoryStanding, kept: Bool,
                                   folder: String, statusTooltip: String?) -> String {
        if case .archived(let status) = standing {
            // Temple's own reason already says it; any other archive states
            // the condition, then what Restore does.
            if case .byTemple(let reason) = status,
               (reason == .transcriptMissing && tag == .noTranscript) || (reason == .folderMissing && tag == .noFolder) {
                return statusTooltip ?? ""
            }
            switch tag {
            case .noTranscript:
                return "No transcript on disk carries this session, so it can't be resumed. Restore puts it back in the sidebar anyway."
            case .noFolder:
                return "The folder \(folder) no longer exists. Restore puts it back in the sidebar anyway."
            }
        }
        switch tag {
        case .noTranscript where kept:
            return "No transcript on disk carries this session, so it can't be resumed. You restored it, so it stays in the sidebar."
        case .noTranscript:
            return "The session file is no longer on disk. Opening it will fail; archive it from here."
        case .noFolder:
            return "The folder \(folder) no longer exists. Opening it starts nothing."
        }
    }
}

/// A project in the popup, with how many rows it holds, its name and where
/// it sits, all prepared.
public struct ProjectCount: Equatable, Sendable {
    public let key: ProjectKey
    public var path: String { key.path }
    public let count: Int
    public let displayName: String
    public let parentFolder: String
}
