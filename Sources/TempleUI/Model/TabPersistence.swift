import Foundation
import TempleCore

/// A restorable tab descriptor (UX §B "lazy restore"). Codex provisional tabs
/// (no id yet) are never persisted.
public struct PersistedTab: Codable, Equatable {
    public var sessionID: String
    /// The host the session is on (ADR-041): the same id on another host is
    /// another session, so a saved tab says which. A descriptor written
    /// before this was recorded is this Mac's.
    public var host: HostID = .local
    public var agent: String
    public var projectPath: String
    public var title: String
    /// The tab that was on screen when the app was last quit, so a relaunch can
    /// put the user back where they were instead of on the launcher.
    public var isActive: Bool = false

    public init(sessionID: String, host: HostID = .local, agent: Agent, projectPath: String, title: String,
                isActive: Bool = false) {
        self.sessionID = sessionID
        self.host = host
        self.agent = agent.rawValue
        self.projectPath = projectPath
        self.title = title
        self.isActive = isActive
    }

    /// Hand-written because a stored-property default does NOT make the
    /// synthesized decoder tolerant of a missing key — it still requires it and
    /// throws `keyNotFound`. `load()` turns any throw into an empty set, so
    /// relying on the default would have silently erased every restored tab the
    /// first time a set written before this field was read back.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try container.decode(String.self, forKey: .sessionID)
        host = try container.decodeIfPresent(HostID.self, forKey: .host) ?? .local
        agent = try container.decode(String.self, forKey: .agent)
        projectPath = try container.decode(String.self, forKey: .projectPath)
        title = try container.decode(String.self, forKey: .title)
        isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
    }

    public var resolvedAgent: Agent { Agent(rawValue: agent) ?? .claude }
    public var session: SessionKey { SessionKey(id: sessionID, host: host) }
    public var projectKey: ProjectKey { ProjectKey(host: host, path: projectPath) }
}

/// Persists per-project open-tab set + order (ADR-009 `open_tabs`, U2).
///
/// The real app uses `DBTabPersistence`; the UserDefaults implementation remains
/// useful for isolated model tests.
@MainActor
public protocol TabPersistence: AnyObject {
    func load() -> [PersistedTab]
    func save(_ tabs: [PersistedTab])
    /// The same save, saying whether it was written: what a caller that
    /// must not let go of a fallback until the tab set is stored waits for
    /// (a pending remote run handed over to `open_tabs`).
    func saveAcknowledged(_ tabs: [PersistedTab]) -> Bool
    /// The ⌘P switcher's order: projects most recently used first. Kept beside
    /// the tabs because a relaunch restores both, and the tab set alone cannot
    /// say which project you were in before the one you quit in.
    func loadProjectRecency() -> [ProjectKey]
    func saveProjectRecency(_ keys: [ProjectKey])
    /// The tabs in the order you visited them, oldest first: what closing a
    /// tab walks back through, ⌃⇥ and ⌘K list, and each project's last tab,
    /// after a relaunch as before it. The tab set alone records only the
    /// one tab you quit on.
    func loadVisitTrail() -> [TabVisit]
    /// `saveAcknowledged(_:)` with the visit trail written in the same
    /// transaction, so the two never disagree on disk; a nil trail leaves the
    /// stored one as it is.
    func saveAcknowledged(_ tabs: [PersistedTab], trail: [TabVisit]?) -> Bool
}

/// One visit in the trail: a saved tab, as `open_tabs` keys it.
public struct TabVisit: Equatable {
    public var project: ProjectKey
    public var sessionID: String

    public init(project: ProjectKey, sessionID: String) {
        self.project = project
        self.sessionID = sessionID
    }
}

public extension TabPersistence {
    /// A store that can't tell: saved, and taken as written.
    func saveAcknowledged(_ tabs: [PersistedTab]) -> Bool {
        save(tabs)
        return true
    }

    /// Stores without a place for it start every launch with no recency, which
    /// is what every build before this one did.
    func loadProjectRecency() -> [ProjectKey] { [] }
    func saveProjectRecency(_ keys: [ProjectKey]) {}

    /// Without a place for it, a relaunch starts with no trail, as every
    /// build before this one did, and only the tab set is saved.
    func loadVisitTrail() -> [TabVisit] { [] }
    func saveAcknowledged(_ tabs: [PersistedTab], trail: [TabVisit]?) -> Bool { saveAcknowledged(tabs) }
}

@MainActor
public final class DBTabPersistence: TabPersistence {
    private let db: TempleDB

    public init(db: TempleDB) {
        self.db = db
    }

    public func load() -> [PersistedTab] {
        (try? db.openTabRecords().map {
            PersistedTab(
                sessionID: $0.sessionID,
                host: $0.host,
                agent: Agent(rawValue: $0.agent) ?? .claude,
                projectPath: $0.projectPath,
                title: $0.title,
                isActive: $0.isActive
            )
        }) ?? []
    }

    public func save(_ tabs: [PersistedTab]) {
        _ = saveAcknowledged(tabs)
    }

    public func saveAcknowledged(_ tabs: [PersistedTab]) -> Bool {
        saveAcknowledged(tabs, trail: nil)
    }

    public func saveAcknowledged(_ tabs: [PersistedTab], trail: [TabVisit]?) -> Bool {
        var positions: [ProjectKey: Int] = [:]
        let records = tabs.map { tab in
            let position = positions[tab.projectKey, default: 0]
            positions[tab.projectKey] = position + 1
            return OpenTabRecord(
                projectPath: tab.projectPath,
                sessionID: tab.sessionID,
                host: tab.host,
                position: position,
                agent: tab.agent,
                title: tab.title,
                isActive: tab.isActive
            )
        }
        // The trail rides in the tab set's own transaction (`ui_state`, beside
        // the recency: no migration).
        let values = trail.map { [(key: UIStateStore.Key.tabVisitTrail, value: VisitTrailCodec.encode($0))] } ?? []
        do {
            try db.replaceOpenTabs(records, settingUIState: values)
            return true
        } catch {
            TempleUILog.db.error(
                "failed to persist the open tabs — they will not survive relaunch: \(String(describing: error), privacy: .public)")
            return false
        }
    }

    /// In `ui_state`, not a new table: a migration would lock every older
    /// build out of the file (`hasBeenSuperseded`), and this is window state
    /// like the sidebar's, isolated by `TEMPLE_STATE_DIR` the same way.
    public func loadProjectRecency() -> [ProjectKey] {
        do {
            return ProjectRecencyCodec.decode(try db.uiState(UIStateStore.Key.projectRecency))
        } catch {
            TempleUILog.db.error(
                "failed to read project recency, starting from tab order: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    public func saveProjectRecency(_ keys: [ProjectKey]) {
        do {
            try db.setUIState(ProjectRecencyCodec.encode(keys), for: UIStateStore.Key.projectRecency)
        } catch {
            TempleUILog.db.error(
                "failed to persist project recency — it will not survive relaunch: \(String(describing: error), privacy: .public)")
        }
    }

    /// In `ui_state` beside the recency, for the same reason: no migration.
    public func loadVisitTrail() -> [TabVisit] {
        do {
            return VisitTrailCodec.decode(try db.uiState(UIStateStore.Key.tabVisitTrail))
        } catch {
            TempleUILog.db.error(
                "failed to read the tab visit trail, starting without one: \(String(describing: error), privacy: .public)")
            return []
        }
    }
}

/// The stored form of the project recency list: a JSON array of
/// `{"host", "path"}`, most recent first. Spelled out rather than leaning on
/// `ProjectKey`'s synthesized `Codable`, so the bytes on disk don't change
/// shape when that type does.
///
/// Reading never throws. Whatever cannot be read is dropped — an element, or
/// the whole value — and an empty list only means "follow tab order", which
/// is where every launch started before this was kept.
enum ProjectRecencyCodec {
    /// The list only ever holds projects with a tab open (closing a project's
    /// last tab forgets it), so this bounds a hand-edited or runaway value,
    /// not normal use.
    static let limit = 64

    private struct Entry: Encodable {
        var host: String
        var path: String
    }

    /// One element, or nothing: a malformed entry must not take the rest of
    /// the list down with it. A missing host is this Mac's, as it is
    /// everywhere else a host is absent.
    private struct LossyEntry: Decodable {
        private enum CodingKeys: String, CodingKey { case host, path }
        let key: ProjectKey?

        init(from decoder: Decoder) throws {
            guard let container = try? decoder.container(keyedBy: CodingKeys.self),
                  let path = try? container.decode(String.self, forKey: .path), !path.isEmpty else {
                key = nil
                return
            }
            // Absent or null is this Mac; a host that is there but not a
            // string is not a host, and the entry is dropped rather than
            // read as a local project of the same path.
            var host = HostID.local.rawValue
            if container.contains(.host), (try? container.decodeNil(forKey: .host)) == false {
                guard let value = try? container.decode(String.self, forKey: .host) else {
                    key = nil
                    return
                }
                host = value
            }
            key = ProjectKey(host: HostID(rawValue: host), path: path)
        }
    }

    /// `nil` for an empty list, so it clears the key instead of storing a
    /// stand-in for "nothing".
    static func encode(_ keys: [ProjectKey]) -> String? {
        let entries = deduplicated(keys).map { Entry(host: $0.host.rawValue, path: $0.path) }
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(entries) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ value: String?) -> [ProjectKey] {
        guard let data = value?.data(using: .utf8),
              let entries = try? JSONDecoder().decode([LossyEntry].self, from: data) else { return [] }
        return deduplicated(entries.compactMap(\.key))
    }

    private static func deduplicated(_ keys: [ProjectKey]) -> [ProjectKey] {
        var seen = Set<ProjectKey>()
        return Array(keys.filter { seen.insert($0).inserted }.prefix(limit))
    }
}

/// The stored form of the visit trail: a JSON array of `{"host", "path",
/// "session"}`, oldest first. Reading never throws; an entry that cannot be
/// read is dropped, and a visit listed twice counts where it was last.
enum VisitTrailCodec {
    /// The most recent visits are kept: the in-memory trail is capped at 50,
    /// plus one entry for each open project whose last tab fell off it.
    static let limit = 128

    private struct Entry: Codable {
        var host: String?
        var path: String
        var session: String
    }

    private struct Lossy: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) throws { entry = try? Entry(from: decoder) }
    }

    static func encode(_ trail: [TabVisit]) -> String? {
        let entries = deduplicated(trail).map {
            Entry(host: $0.project.host.rawValue, path: $0.project.path, session: $0.sessionID)
        }
        guard !entries.isEmpty, let data = try? JSONEncoder().encode(entries) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode(_ value: String?) -> [TabVisit] {
        guard let data = value?.data(using: .utf8),
              let entries = try? JSONDecoder().decode([Lossy].self, from: data) else { return [] }
        return deduplicated(entries.compactMap(\.entry).compactMap { entry in
            // An empty path is a legacy folderless tab's, and still names it.
            guard !entry.session.isEmpty else { return nil }
            return TabVisit(project: ProjectKey(host: HostID(rawValue: entry.host ?? HostID.local.rawValue),
                                                path: entry.path),
                            sessionID: entry.session)
        })
    }

    /// Each visit once, where it was last; the most recent `limit`.
    static func deduplicated(_ trail: [TabVisit]) -> [TabVisit] {
        var seen: [TabVisit] = []
        for visit in trail.reversed() where !seen.contains(visit) { seen.append(visit) }
        return Array(seen.prefix(limit).reversed())
    }
}

@MainActor
public final class UserDefaultsTabPersistence: TabPersistence {
    private let defaults: UserDefaults
    private let key = "temple.openTabs"

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> [PersistedTab] {
        guard let data = defaults.data(forKey: key),
              let tabs = try? JSONDecoder().decode([PersistedTab].self, from: data) else { return [] }
        return tabs
    }

    public func save(_ tabs: [PersistedTab]) {
        _ = saveAcknowledged(tabs)
    }

    public func saveAcknowledged(_ tabs: [PersistedTab]) -> Bool {
        guard let data = try? JSONEncoder().encode(tabs) else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
