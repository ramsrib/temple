import Foundation
import Darwin
import GRDB

/// How a session joined Temple — recorded once, when its row is first written,
/// and never changed. Having a row is what makes a session Temple's; this only
/// says how it got one, and never decides what is shown.
///
/// It answers "how did Temple come to have it", never "where did it come
/// from". Lineage — continued or forked from another session, spawned by one —
/// is a separate fact with its own columns when it lands (ADR-023): Claude's
/// `←` both continues a session under a new id AND creates it in the Temple
/// tab it ran in, and one value cannot say both.
public enum JoinedVia: String, Codable, Sendable {
    /// Temple started it: minted its Claude id, or adopted the Codex id of a
    /// session it launched.
    case created
    /// An existing session, first run in Temple by resuming it.
    case opened
    /// Brought in without being run — pinned, renamed, colored or archived
    /// while browsing every session on disk.
    case imported
}

public enum TempleDBError: Error, Equatable, LocalizedError {
    case newerSchema
    /// Another opener held the migration lock past the wait limit.
    case migrationLockTimeout
    /// The row already names a different agent for this id on this host.
    case agentConflict(existing: Agent)
    /// A join's transcript locator names a different host than its core facts.
    case locatorHostMismatch
    /// A migration that older builds cannot write through (ADR-041) is due,
    /// and other processes have the file open: they would keep writing the
    /// old way into the new shape. Nothing was changed.
    case openElsewhere([FileHolder])
    /// The same migration is due and Temple couldn't tell whether another
    /// Temple has the file open: it changes nothing rather than guess.
    case cannotCheckOthers(String)

    public static let updateRequiredMessage = "This Temple is older than the data it found. Update Temple to continue."
    public var errorDescription: String? {
        switch self {
        case .newerSchema: Self.updateRequiredMessage
        case .migrationLockTimeout: "Another Temple process kept the database locked."
        case .agentConflict(let agent): "Already in Temple as a \(agent.displayName) session."
        case .locatorHostMismatch: "The transcript is on a different host than the session."
        case .cannotCheckOthers(let reason):
            "Temple couldn't check whether another copy of Temple is using its data (\(reason)), "
                + "and this version updates that data the first time it opens. Quit any other Temple, then try again."
        case .openElsewhere(let holders):
            "Another copy of Temple is using its data (\(holders.map(\.place).joined(separator: ", "))), "
                + "and this version updates that data the first time it opens. Quit the other copy, then try again."
        }
    }
}

/// What a guarded write did. Only `.ownershipMismatch` means the row the
/// writer meant is gone (left, rejoined, or on another host); `.unchanged`
/// is a legitimate NULL-only no-op.
public enum SessionWriteOutcome: Equatable, Sendable {
    case changed(Set<SessionCoreField>)
    case unchanged
    case ownershipMismatch
}

/// A session's identity: its id on a host (ADR-041). A session id is unique
/// on one machine only: the same transcript copied to another host is a
/// second session there, with its own row.
public struct SessionKey: Hashable, Sendable, Comparable {
    public let id: String
    public let host: HostID
    public init(id: String, host: HostID) { self.id = id; self.host = host }
    public static func < (lhs: SessionKey, rhs: SessionKey) -> Bool {
        lhs.id == rhs.id ? lhs.host.rawValue < rhs.host.rawValue : lhs.id < rhs.id
    }
}

/// Core facts supplied at join. Launch directory observations are a separate,
/// authoritative write; joining itself only fills unknown facts.
public struct SessionCore: Sendable {
    public let host: HostID
    public let directory: String?
    public let directorySource: DirectorySource?
    public let title: String?
    public let lastActiveAt: Date?
    /// When the transcript's first entry was written: when the session began.
    public let startedAt: Date?

    public init(host: HostID = .local, directory: String? = nil,
                directorySource: DirectorySource? = nil, title: String? = nil,
                lastActiveAt: Date? = nil, startedAt: Date? = nil) {
        self.host = host; self.directory = directory; self.directorySource = directorySource
        self.title = title; self.lastActiveAt = lastActiveAt; self.startedAt = startedAt
    }

    /// What a transcript can tell a row: its host, its recorded folder
    /// (transcript-sourced), its title fact and when its last entry was
    /// written. The one mapping every fill and import uses; nil stays nil.
    /// Not the file's modification time: an agent exiting writes to its
    /// transcript, and Temple quitting exits them all at once.
    public init(filling summary: TranscriptSummary) {
        self.init(host: summary.locator.host, directory: summary.cwd,
                  directorySource: summary.cwd == nil ? nil : .transcript,
                  title: summary.titleFact, lastActiveAt: summary.lastEntryAt, startedAt: summary.createdAt)
    }
}

public enum SessionCoreField: Hashable, Sendable {
    case agent, directory, title, lastActiveAt, startedAt
}

/// Why Temple, not the user, archived a row (ADR-030). NULL in the column
/// is the user's archive (or an older build's). A value this build does not
/// know, written by a newer one, still reads as Temple's archive with its
/// reason unknown: never a throw, which would empty every load.
public struct ArchiveReason: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    /// The CLI had already removed the session's transcript.
    public static let transcriptMissing = ArchiveReason(rawValue: "transcript_missing")
    /// The folder the session ran in no longer exists.
    public static let folderMissing = ArchiveReason(rawValue: "folder_missing")

    public init(from decoder: any Decoder) throws {
        rawValue = try decoder.singleValueContainer().decode(String.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// One row Temple archives, and why. A folder-missing archive also names
/// the folder that was found gone: a row whose directory has changed since
/// is not archived for it.
public struct AutoArchiveEntry: Hashable, Sendable {
    public let ref: MembershipRef
    public let reason: ArchiveReason
    public let directory: String?
    public init(ref: MembershipRef, reason: ArchiveReason, directory: String? = nil) {
        self.ref = ref; self.reason = reason; self.directory = directory
    }
}

/// One membership as a snapshot named it: the id, the host that owns the
/// row, and the row's incarnation. A write that names it lands only on that
/// membership, never on a row that left and joined again since.
public struct MembershipRef: Hashable, Sendable {
    public let id: String
    public let host: HostID
    public let incarnation: String
    public init(id: String, host: HostID, incarnation: String) {
        self.id = id; self.host = host; self.incarnation = incarnation
    }
    /// The session this membership is of.
    public var key: SessionKey { SessionKey(id: id, host: host) }
}

/// A name and colour another Temple gave a session, brought in by an import
/// from it (docs/designs/open-existing-sessions.md section 3), exactly as
/// that Temple stores them: NULL and an empty string stay apart, so Undo's
/// comparison is exact.
public struct CarriedMarks: Hashable, Sendable {
    public let name: String?
    public let color: String?
    public init(name: String?, color: String?) { self.name = name; self.color = color }
    public var isEmpty: Bool { name == nil && color == nil }
}

/// What one join did: whether it made the row, the membership's
/// incarnation, and the marks it wrote (only a join that made the row
/// writes any). An undo of an import names exactly this.
public struct JoinReceipt: Hashable, Sendable {
    public let inserted: Bool
    public let incarnation: String?
    public let marks: CarriedMarks
}

public struct SessionState: Codable, Hashable, Sendable {
    public let id: String
    public let pinned: Bool
    public let archived: Bool
    public let customName: String?
    public let color: String?
    /// The last title the agent gave itself (Claude/Codex retitle their terminal
    /// as the work moves on). The session file never carries this, so if we don't
    /// remember it here it is lost the moment the session closes.
    public let generatedTitle: String?
    public let lastOpenedAt: Date?
    /// Nil for rows written before Temple recorded this: unknown, not "none".
    public let joinedVia: JoinedVia?
    public let joinedAt: Date?
    public let agent: Agent?
    public let transcriptPath: String?
    public let host: HostID
    public let directory: String?
    public let directorySource: DirectorySource?
    public let title: String?
    public var lastActiveAt: Date?
    /// When the session began, from its transcript's first entry (v15).
    /// Nil until a transcript has said, and for a row an older build wrote.
    public let startedAt: Date?
    /// This membership's identity: set by the database on every insert (a
    /// rejoin after a leave is a new row, so a new value), kept by repeated
    /// joins. Opaque; nil only for a row read from a pre-v11 file.
    public let incarnation: String?
    /// Why Temple archived the row itself (ADR-030); nil for the user's
    /// archive. On a row that is no longer archived it is the record of a
    /// restore, and reads as kept until the session's next activity.
    public let archiveReason: ArchiveReason?
    /// A person brought the row back out of the archive: the sweep leaves it
    /// alone until the session's next activity (`touch` spends the keep).
    public let keptAt: Date?
    /// When the row was last archived, by anyone. Nil for an archive from
    /// before v12 (never backfilled) and for a row never archived.
    public let archivedAt: Date?
    /// The session this row is (ADR-041).
    public var key: SessionKey { SessionKey(id: id, host: host) }

    public init(id: String, pinned: Bool, archived: Bool, customName: String?, color: String?,
                generatedTitle: String?, lastOpenedAt: Date?, joinedVia: JoinedVia?, joinedAt: Date?,
                agent: Agent? = nil, transcriptPath: String? = nil,
                host: HostID = .local, directory: String? = nil,
                directorySource: DirectorySource? = nil, title: String? = nil,
                lastActiveAt: Date? = nil, incarnation: String? = nil,
                archiveReason: ArchiveReason? = nil, keptAt: Date? = nil, archivedAt: Date? = nil,
                startedAt: Date? = nil) {
        self.id = id; self.pinned = pinned; self.archived = archived
        self.customName = customName; self.color = color; self.generatedTitle = generatedTitle
        self.lastOpenedAt = lastOpenedAt; self.joinedVia = joinedVia; self.joinedAt = joinedAt
        self.agent = agent; self.transcriptPath = transcriptPath
        self.host = host; self.directory = directory; self.directorySource = directorySource
        self.title = title; self.lastActiveAt = lastActiveAt
        self.incarnation = incarnation
        self.archiveReason = archiveReason; self.keptAt = keptAt; self.archivedAt = archivedAt
        self.startedAt = startedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        customName = try c.decodeIfPresent(String.self, forKey: .customName)
        color = try c.decodeIfPresent(String.self, forKey: .color)
        generatedTitle = try c.decodeIfPresent(String.self, forKey: .generatedTitle)
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt)
        joinedVia = try c.decodeIfPresent(JoinedVia.self, forKey: .joinedVia)
        joinedAt = try c.decodeIfPresent(Date.self, forKey: .joinedAt)
        agent = try c.decodeIfPresent(Agent.self, forKey: .agent)
        transcriptPath = try c.decodeIfPresent(String.self, forKey: .transcriptPath)
        host = try c.decodeIfPresent(HostID.self, forKey: .host) ?? .local
        directory = try c.decodeIfPresent(String.self, forKey: .directory)
        directorySource = try c.decodeIfPresent(DirectorySource.self, forKey: .directorySource)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        lastActiveAt = try c.decodeIfPresent(Date.self, forKey: .lastActiveAt)
        incarnation = try c.decodeIfPresent(String.self, forKey: .incarnation)
        archiveReason = try c.decodeIfPresent(ArchiveReason.self, forKey: .archiveReason)
        keptAt = try c.decodeIfPresent(Date.self, forKey: .keptAt)
        archivedAt = try c.decodeIfPresent(Date.self, forKey: .archivedAt)
        startedAt = try c.decodeIfPresent(Date.self, forKey: .startedAt)
    }
}

/// A row's archive columns as a restore found them, so its Undo can put
/// them back exactly: a Temple archive stays Temple's, with its reason and
/// date (ADR-031).
public struct ArchiveState: Hashable, Sendable {
    public let id: String
    public let host: HostID
    public let incarnation: String?
    public let archived: Bool
    public let archiveReason: ArchiveReason?
    public let archivedAt: Date?
    public let keptAt: Date?
    public var key: SessionKey { SessionKey(id: id, host: host) }
}

/// Per-project state: archived, and where the user placed it in the sidebar.
/// A nil `position` is not "position zero" — it means the project has never
/// been placed, and still sorts by the launch-frozen recency order.
public struct ProjectState: Codable, Equatable, Sendable {
    public let path: String
    public let archived: Bool
    public let position: Int?
}

public struct ProcessRecord: Codable, Equatable, Sendable {
    public let pid: Int32
    public let sessionID: String
    public let host: HostID
    public let startedAt: Date
}

public struct OpenTabRecord: Codable, Equatable, Sendable {
    public let projectPath: String
    public let sessionID: String
    /// The host the tab's session is on (ADR-041): with the same id on two
    /// hosts, the tab says which. `''` (this Mac) for a tab saved before it
    /// was recorded whose row was gone at the migration.
    public let host: HostID
    public let position: Int
    public let agent: String
    public let title: String
    /// The tab that had the screen when the app was last quit. At most one
    /// record carries it; a set with none simply restores to the launcher.
    public let isActive: Bool

    public init(projectPath: String, sessionID: String, host: HostID = .local, position: Int, agent: String,
                title: String, isActive: Bool = false) {
        self.projectPath = projectPath
        self.sessionID = sessionID
        self.host = host
        self.position = position
        self.agent = agent
        self.title = title
        self.isActive = isActive
    }
}

/// Temple-owned, rebuildable application state. CLI session content remains on disk.
public final class TempleDB: @unchecked Sendable {
    private let db: DatabaseQueue
    public private(set) var isReadOnly = false
    /// The database file; nil for an in-memory database.
    public let fileURL: URL?
    private let observerLock = NSLock()
    private var joinObservers: [UUID: @Sendable (SessionKey, Bool) -> Void] = [:]

    /// Delivered after committed membership or hint changes. Unchanged existing
    /// joins do not invalidate loaded members; explicit opens retry unresolved IDs.
    /// Observers register before reading rows so concurrent joins survive.
    public func observeJoins(_ observer: @escaping @Sendable (SessionKey, Bool) -> Void) -> UUID {
        observerLock.lock(); defer { observerLock.unlock() }
        let token = UUID(); joinObservers[token] = observer; return token
    }

    public func removeJoinObserver(_ token: UUID) {
        observerLock.lock(); defer { observerLock.unlock() }
        joinObservers.removeValue(forKey: token)
    }

    private var leaveObservers: [UUID: @Sendable (SessionKey) -> Void] = [:]

    /// Delivered after a committed `leave`: the session is no longer Temple's.
    public func observeLeaves(_ observer: @escaping @Sendable (SessionKey) -> Void) -> UUID {
        observerLock.lock(); defer { observerLock.unlock() }
        let token = UUID(); leaveObservers[token] = observer; return token
    }

    public func removeLeaveObserver(_ token: UUID) {
        observerLock.lock(); defer { observerLock.unlock() }
        leaveObservers.removeValue(forKey: token)
    }

    private func committedLeave(_ id: SessionKey) {
        observerLock.lock(); let callbacks = Array(leaveObservers.values); observerLock.unlock()
        callbacks.forEach { $0(id) }
    }

    private func committedJoin(_ id: SessionKey, awaitingCreation: Bool = false) {
        observerLock.lock(); let callbacks = Array(joinObservers.values); observerLock.unlock()
        callbacks.forEach { $0(id, awaitingCreation) }
    }


    private var rowObservers: [UUID: @Sendable (SessionKey) -> Void] = [:]

    /// Like join observation, callbacks run after commit and outside the lock.
    /// Register before reading rows. This observes this connection's writes only.
    public func observeRowChanges(_ observer: @escaping @Sendable (SessionKey) -> Void) -> UUID {
        observerLock.lock(); defer { observerLock.unlock() }
        let token = UUID(); rowObservers[token] = observer; return token
    }

    public func removeRowChangeObserver(_ token: UUID) {
        observerLock.lock(); defer { observerLock.unlock() }
        rowObservers.removeValue(forKey: token)
    }

    private func committedRowChange(_ id: SessionKey) {
        observerLock.lock(); let callbacks = Array(rowObservers.values); observerLock.unlock()
        callbacks.forEach { $0(id) }
    }

    private static func checkSchema(_ queue: DatabaseQueue) throws {
        if try queue.read({ try migrator.hasBeenSuperseded($0) }) {
            throw TempleDBError.newerSchema
        }
    }

    /// Other Temple processes (the app, `temple`, `templectl`, any build of
    /// them) with the file open. Only a Temple writes it; a backup or an
    /// indexer reading it for a moment must not stop a launch. A holder
    /// whose executable the kernel won't name could be one, and counts.
    static func templeHolders(_ url: URL) throws -> [FileHolder] {
        try FileHolders.others(holding: url).filter {
            $0.executable.isEmpty || URL(fileURLWithPath: $0.executable).lastPathComponent.lowercased().contains("temple")
        }
    }

    /// Migrations an older build cannot keep writing through: they run only
    /// when no other process has the file open (`openElsewhere`).
    static let soleAccessMigrations: Set<String> = ["v14-session-host-key"]

    private static func migrateAndReconcile(_ queue: DatabaseQueue,
                                            holders: () throws -> [FileHolder] = { [] }) throws {
        try checkSchema(queue)
        if try !queue.read({ try migrator.hasCompletedMigrations($0) }) {
            let applied = try queue.read { try migrator.appliedIdentifiers($0) }
            if !soleAccessMigrations.isSubset(of: applied) {
                let others: [FileHolder]
                do { others = try holders() } catch let error as FileHoldersUnreadable {
                    throw TempleDBError.cannotCheckOthers(error.reason)
                }
                if !others.isEmpty { throw TempleDBError.openElsewhere(others) }
            }
            try migrator.migrate(queue)
        }
        // A7: open-time only. Old-process writes after this open are picked up
        // on the next open; there is no live cross-process title synchronization.
        // Read first: an open that changes nothing takes no write lock, so a
        // second process holding one cannot fail this launch.
        let differs = try queue.read { database in
            try Bool.fetchOne(database, sql: "SELECT EXISTS (SELECT 1 FROM session_state WHERE generated_title IS NOT NULL AND title IS NOT generated_title)") ?? false
        }
        if differs {
            try queue.write { database in
                try database.execute(sql: "UPDATE session_state SET title = generated_title WHERE generated_title IS NOT NULL AND title IS NOT generated_title")
            }
        }
        try forgetFileTimeActivity(queue)
    }

    /// v0.5.0 filled `last_active_at` from a transcript's modification time.
    /// Quitting Temple makes every open Claude session append untimestamped
    /// bookkeeping (`last-prompt`, `cost-state`) as it exits, so the upgrade's
    /// first launch stamped every open tab's row with the same second, and
    /// the palette and recent projects ranked a week-old session beside
    /// yesterday's. Fills now take the last timestamped entry instead
    /// (`TranscriptSummary.lastEntryAt`); this clears the dates on rows that
    /// are not archived, once, so that fill writes them again. Fills are
    /// NULL-only, so nothing else would. Which dates were fills and which
    /// were touches is not recorded, so touches since the upgrade go too,
    /// and are not recoverable. Archived rows keep theirs: nothing refills
    /// an archived row.
    ///
    /// A cleared date still counts for Temple's archive (ADR-030): it is
    /// kept in `activity_before_repair`, which the idle check in
    /// `autoArchive` falls back to while the row has no date of its own. A
    /// row whose transcript never refills it (gone, unreadable) is then
    /// protected exactly as long as before the repair, not a week less.
    ///
    /// `PRAGMA user_version` is the file's data-repair level, separate from
    /// the schema: GRDB's migrator keeps its own table and never reads it,
    /// and a migration would lock v0.5.0 out of the file (`checkSchema`) for
    /// a change that is not one to the schema. Each repair runs once, in
    /// order, and moves the level up by one. Older builds ignore it, so it
    /// is no barrier to them: v0.5.0 opened afterwards still fills NULL
    /// dates from file times, and those are not repaired again. Read first,
    /// like the title reconcile above.
    private static func forgetFileTimeActivity(_ queue: DatabaseQueue) throws {
        let (level, hasTable) = try queue.read { database in
            (try Int.fetchOne(database, sql: "PRAGMA user_version") ?? 0,
             try database.tableExists("activity_before_repair"))
        }
        // `autoArchive` reads the table whatever the level, so it exists in
        // every file this build has opened for writing.
        guard level < 1 else {
            if !hasTable { try queue.write(createActivityBeforeRepair) }
            return
        }
        try queue.write { database in
            try createActivityBeforeRepair(database)
            try database.execute(sql: """
                INSERT OR REPLACE INTO activity_before_repair (id, host, last_active_at)
                SELECT id, host, last_active_at FROM session_state
                WHERE archived = 0 AND last_active_at IS NOT NULL
                """)
            try database.execute(sql: "UPDATE session_state SET last_active_at = NULL WHERE archived = 0")
            try database.execute(sql: "PRAGMA user_version = 1")
        }
    }

    private static func createActivityBeforeRepair(_ database: Database) throws {
        try database.execute(sql: """
            CREATE TABLE IF NOT EXISTS activity_before_repair (
                id TEXT NOT NULL, host TEXT NOT NULL, last_active_at DATETIME NOT NULL,
                PRIMARY KEY (id, host))
            """)
    }

    /// How long a writer waits on another connection's lock before failing.
    static let busyTimeout: TimeInterval = 5

    public convenience init(path: URL) throws {
        try self.init(path: path, onMigrationLockContention: nil)
    }

    // The contention callback is an internal test seam, called only after flock
    // proves another opener owns the lock (no timing assumptions in race tests).
    init(path: URL, onMigrationLockContention: (() -> Void)?, lockTimeout: TimeInterval = 15,
         holders: ((URL) throws -> [FileHolder])? = nil) throws {
        let path = path.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        fileURL = path
        db = try Self.withMigrationLock(at: path, timeout: lockTimeout, onContention: onMigrationLockContention) {
            // The writer opens first, and nothing it does before checkSchema
            // writes: queue setup only reads sqlite_master. That read is also
            // what rolls back a hot journal a crashed writer left behind —
            // restoring the last committed state, never a schema change. A
            // read-only probe could not: SQLITE_READONLY_ROLLBACK, on every
            // launch, since nothing else would ever roll it back.
            var configuration = Configuration()
            configuration.busyMode = .timeout(Self.busyTimeout)
            let queue = try DatabaseQueue(path: path.path, configuration: configuration)
            do {
                try Self.migrateAndReconcile(queue, holders: { try (holders ?? Self.templeHolders)(path) })
            } catch {
                try? queue.close()
                throw error
            }
            return queue
        }
    }

    private static func withMigrationLock<T>(at path: URL, timeout: TimeInterval,
                                             onContention: (() -> Void)?,
                                             _ body: () throws -> T) throws -> T {
        // SQLite's separate check/migration/reconcile transactions leave a gap.
        // Every P1+ migrator holds this cross-process lock through ALL of them,
        // including the writer's open, so a future incompatible migration
        // cannot commit in that gap. Pre-P1 migrations are all known to this build.
        // Keep the sidecar: unlinking it would let another opener lock a new inode.
        let fd = Darwin.open(path.path + ".migrate-lock", O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        // Bounded: an opener stuck holding the lock must not hang this launch
        // forever behind a window that never appears.
        let deadline = Date().addingTimeInterval(timeout)
        var contended = false
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let code = errno
            if code == EINTR { continue }
            guard code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            if !contended { contended = true; onContention?() }
            guard Date() < deadline else { throw TempleDBError.migrationLockTimeout }
            usleep(20_000)
        }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    /// Opens an existing, already-migrated database without write access: for
    /// tools that must only look, and for tests of what happens when a write
    /// fails — every write here throws.
    public init(readOnlyPath path: URL) throws {
        var configuration = Configuration()
        configuration.readonly = true
        isReadOnly = true
        fileURL = path
        db = try DatabaseQueue(path: path.path, configuration: configuration)
        try Self.checkSchema(db)
    }

    // In-memory queue injection lets tests trace SQL without a filesystem lock.
    // File-backed callers must use init(path:) so writer open is also locked.
    init(database: DatabaseQueue) throws {
        precondition(database.path == ":memory:", "File-backed databases require init(path:)")
        fileURL = nil
        db = database
        try Self.migrateAndReconcile(db)
    }

    public static func inMemory() throws -> TempleDB {
        try TempleDB(database: DatabaseQueue())
    }

    /// An in-memory database that reports every SQL statement it runs, for
    /// tests that count writes (TempleTestSupport's `SQLTrace`).
    public static func inMemory(tracing trace: @escaping @Sendable (String) -> Void) throws -> TempleDB {
        var configuration = Configuration()
        configuration.prepareDatabase { database in
            database.trace { trace("\($0)") }
        }
        return try TempleDB(database: DatabaseQueue(configuration: configuration))
    }

    public static func defaultPath() -> URL {
        TempleState.directory.appendingPathComponent("temple.sqlite")
    }

    public func setPinned(_ pinned: Bool, sessionID: String, host: HostID) throws {
        try updateState(sessionID, host: host) { database in
            try database.execute(sql: "UPDATE session_state SET pinned = ? WHERE id = ? AND host = ? AND pinned IS NOT ?",
                                 arguments: [pinned, sessionID, host.rawValue, pinned])
        }
    }

    /// Archiving also clears the pin, in the same statement: two writes could
    /// land one without the other and leave a session both put away and pinned
    /// after a restart. Unarchiving leaves the pin column alone.
    ///
    /// This is a person's archive (ADR-030): archiving clears any reason
    /// Temple recorded and any keep, and stamps `archived_at`; unarchiving
    /// stamps `kept_at`, so the sweep leaves the row alone until the
    /// session's next activity. A repeated restore writes nothing.
    public func setArchived(_ archived: Bool, sessionID: String, host: HostID, at: Date = Date()) throws {
        try updateState(sessionID, host: host) { database in
            if archived {
                try database.execute(
                    sql: """
                        UPDATE session_state
                        SET archived = 1, pinned = 0, archive_reason = NULL, kept_at = NULL,
                            archived_at = CASE WHEN archived = 1 AND archive_reason IS NULL THEN archived_at ELSE ? END
                        WHERE id = ? AND host = ? AND (archived IS NOT 1 OR pinned != 0
                            OR archive_reason IS NOT NULL OR kept_at IS NOT NULL)
                        """,
                    arguments: [at, sessionID, host.rawValue]
                )
            } else {
                try database.execute(
                    sql: """
                        UPDATE session_state SET archived = 0, kept_at = ?
                        WHERE id = ? AND host = ? AND archived IS NOT 0
                        """,
                    arguments: [at, sessionID, host.rawValue]
                )
            }
        }
    }

    public func setCustomName(_ name: String?, sessionID: String, host: HostID) throws {
        try updateState(sessionID, host: host) { database in
            try database.execute(sql: "UPDATE session_state SET custom_name = ? WHERE id = ? AND host = ? AND custom_name IS NOT ?",
                                 arguments: [name, sessionID, host.rawValue, name])
        }
    }

    public func setColor(_ color: String?, sessionID: String, host: HostID) throws {
        try updateState(sessionID, host: host) { database in
            try database.execute(sql: "UPDATE session_state SET color = ? WHERE id = ? AND host = ? AND color IS NOT ?",
                                 arguments: [color, sessionID, host.rawValue, color])
        }
    }

    public func setGeneratedTitle(_ title: String?, sessionID: String, host: HostID) throws {
        try setTitle(title, sessionID: sessionID, host: host)
    }

    /// The agent's own retitle, from a tab on `host`: that host's row only.
    public func setTitle(_ title: String?, sessionID: String, host: HostID) throws {
        try updateState(sessionID, host: host) { database in
            try database.execute(sql: "UPDATE session_state SET title = ?, generated_title = ? WHERE id = ? AND host = ? AND (title IS NOT ? OR generated_title IS NOT ?)",
                                 arguments: [title, title, sessionID, host.rawValue, title, title])
        }
    }

    /// The session becomes Temple's. Only the first join is recorded: a
    /// session that already has a row keeps the way it came in, and one from
    /// before that was recorded stays unknown rather than being
    /// credited to whatever touched it next.
    ///
    /// The row's host is `core.host` (this Mac when there is no core). A
    /// session is its id on a host (ADR-041): the same id on another host is
    /// another row, and is never touched here. A row on this host that names
    /// a different agent throws `agentConflict` — inside the same
    /// transaction, so nothing is written: an id is one session on a host,
    /// and a second claim on it is refused, never merged. A row with no
    /// agent yet takes the incoming one.
    /// Returns the membership's incarnation (a new one for a new row), read
    /// in the same transaction, so a caller can later name exactly this
    /// membership (`leave(…, incarnation:)`).
    @discardableResult
    public func join(sessionID: String, via: JoinedVia, at: Date = Date(),
                     agent: Agent? = nil, locator: TranscriptLocator? = nil, core: SessionCore? = nil) throws -> String? {
        try join(sessionID: sessionID, via: via, at: at, agent: agent, locator: locator, core: core,
                 carrying: CarriedMarks(name: nil, color: nil)).incarnation
    }

    /// `join`, carrying another Temple's name and colour: written in the
    /// same transaction, and only when that transaction made the row. A
    /// session already Temple's keeps its own marks, deliberate empty ones
    /// included, however it got here first.
    @discardableResult
    public func join(sessionID: String, via: JoinedVia, at: Date = Date(),
                     agent: Agent? = nil, locator: TranscriptLocator? = nil, core: SessionCore? = nil,
                     carrying marks: CarriedMarks) throws -> JoinReceipt {
        let host = core?.host ?? .local
        if let locator, locator.host != host { throw TempleDBError.locatorHostMismatch }
        let changed = try db.write { database -> (join: Bool, row: Bool, incarnation: String?, inserted: Bool) in
            // Insert first: the write lock is taken before anything is read,
            // so a concurrent join on another connection cannot slip between
            // the check and the write.
            try database.execute(
                sql: "INSERT INTO session_state (id, joined_via, joined_at, host) VALUES (?, ?, ?, ?) ON CONFLICT(id, host) DO NOTHING",
                arguments: [sessionID, via.rawValue, at, host.rawValue])
            let inserted = database.changesCount > 0
            guard let row = try Row.fetchOne(database, sql: "SELECT agent, transcript_path, incarnation, title, generated_title, directory FROM session_state WHERE id = ? AND host = ?",
                                             arguments: [sessionID, host.rawValue]) else {
                return (false, false, nil, false)
            }
            let oldAgent = (row["agent"] as String?).flatMap(Agent.init(rawValue:))
            if let oldAgent, let agent, oldAgent != agent { throw TempleDBError.agentConflict(existing: oldAgent) }
            let oldPath: String? = row["transcript_path"]
            let hintChanged = (agent != nil && agent != oldAgent) ||
                (locator != nil && locator?.path != oldPath)
            if hintChanged {
                try database.execute(sql: "UPDATE session_state SET agent = COALESCE(?, agent), transcript_path = COALESCE(?, transcript_path) WHERE id = ? AND host = ?",
                                     arguments: [agent?.rawValue, locator?.path, sessionID, host.rawValue])
            }
            var coreChanged = false
            if let core {
                let titleAgent = oldAgent ?? agent
                let titleDirectory: String? = row["directory"] ?? core.directory
                let fillTitle = SessionState.fillsTitle(core.title, over: row["title"], agent: titleAgent, directory: titleDirectory)
                let clearGenerated = fillTitle && (row["generated_title"] as String?).map {
                    SessionState.titleIsMissing($0, agent: titleAgent, directory: titleDirectory) } == true
                try database.execute(sql: """
                    UPDATE session_state SET
                        directory_source = CASE WHEN directory IS NULL AND ? IS NOT NULL THEN ? ELSE directory_source END,
                        directory = COALESCE(directory, ?), title = CASE WHEN ? THEN ? ELSE title END,
                        generated_title = CASE WHEN ? THEN NULL ELSE generated_title END,
                        last_active_at = COALESCE(last_active_at, ?), started_at = COALESCE(started_at, ?)
                    WHERE id = ? AND host = ? AND ((directory IS NULL AND ? IS NOT NULL)
                        OR ? OR (last_active_at IS NULL AND ? IS NOT NULL)
                        OR (started_at IS NULL AND ? IS NOT NULL))
                    """, arguments: [core.directory, core.directorySource?.rawValue, core.directory,
                                       fillTitle, core.title, clearGenerated, core.lastActiveAt, core.startedAt, sessionID, host.rawValue,
                                       core.directory, fillTitle, core.lastActiveAt, core.startedAt])
                coreChanged = database.changesCount > 0
            }
            if inserted, !marks.isEmpty {
                try database.execute(sql: "UPDATE session_state SET custom_name = ?, color = ? WHERE id = ? AND host = ?",
                                     arguments: [marks.name, marks.color, sessionID, host.rawValue])
            }
            return (inserted || hintChanged, inserted || hintChanged || coreChanged, row["incarnation"], inserted)
        }
        let key = SessionKey(id: sessionID, host: host)
        if changed.join { committedJoin(key, awaitingCreation: via == .created && agent == .claude && locator == nil) }
        if changed.row { committedRowChange(key) }
        return JoinReceipt(inserted: changed.inserted, incarnation: changed.incarnation,
                           marks: changed.inserted ? marks : CarriedMarks(name: nil, color: nil))
    }

    /// Undo of an import: the one write that removes membership. It deletes
    /// the row only while the row still says nothing but how the session
    /// joined — imported, never pinned, named, colored, retitled, archived or
    /// opened since, and not in a restorable tab. Temple's own archive
    /// (ADR-030) is not a decision and does not block it; a person's restore
    /// of it is, and does: `kept_at`, or the reason an older build's restore
    /// left on an unarchived row. Anything else and the row
    /// stays: it holds a decision the undo knows nothing about. A transcript
    /// title fill does not block undo: only generated_title records a retitle.
    /// Returns
    /// whether the row went. ADR-023's "first join is kept" is untouched; a
    /// row that is undone was never kept.
    ///
    /// `agent` and `incarnation`, when given, narrow it to that membership:
    /// a row that left and joined again (another agent's file under the same
    /// id, or the same one re-imported) is a new membership, and an undo of
    /// the old one leaves it alone.
    ///
    /// `marks`: the name and colour the import itself wrote (a carried
    /// import's receipt), which are then not a change since; anything else
    /// in those columns keeps the row, as any rename or recolour does.
    @discardableResult
    public func leave(sessionID: String, host: HostID, agent: Agent? = nil, incarnation: String? = nil,
                      marks: CarriedMarks = CarriedMarks(name: nil, color: nil)) throws -> Bool {
        let left = try db.write { database in
            try database.execute(
                sql: """
                    DELETE FROM session_state
                    WHERE id = ? AND host = ? AND joined_via = ?
                      AND (? IS NULL OR agent IS ?) AND (? IS NULL OR incarnation IS ?)
                      AND pinned = 0 AND kept_at IS NULL
                      AND ((archived = 0 AND archive_reason IS NULL) OR (archived != 0 AND archive_reason IS NOT NULL))
                      AND custom_name IS ? AND color IS ?
                      AND generated_title IS NULL AND last_opened_at IS NULL
                      AND NOT EXISTS (SELECT 1 FROM open_tabs WHERE session_id = ? AND host = ?)
                    """,
                arguments: [sessionID, host.rawValue, JoinedVia.imported.rawValue,
                            agent?.rawValue, agent?.rawValue, incarnation, incarnation,
                            marks.name, marks.color, sessionID, host.rawValue]
            )
            return database.changesCount > 0
        }
        if left {
            let key = SessionKey(id: sessionID, host: host)
            committedLeave(key)
            committedRowChange(key)
        }
        return left
    }

    /// A session Temple created whose tab closed before anything was sent:
    /// the row goes only while it still says nothing beyond that creation
    /// (`discardNeverStarted`'s boundary, with no idle cutoff), and only
    /// under the membership the caller confirmed absent — a row that left
    /// and joined again since is not it. A terminal title alone does not keep
    /// it (an idle agent titles itself). The caller must also have a
    /// completed, fresh absence verdict for that membership. Returns whether
    /// it went.
    @discardableResult
    public func discardUnstartedCreation(_ ref: MembershipRef) throws -> Bool {
        try !discardNeverStarted([ref], idleBefore: nil).isEmpty
    }

    /// The one boundary for dropping a row that never started (ADR-038), at
    /// a tab's close or by the sweep: each named membership goes, in one
    /// transaction, while the row still says nothing beyond its creation —
    /// Temple created it, no transcript was ever recorded for it, not
    /// pinned, named, coloured, archived or kept, never opened from History,
    /// in no restorable tab — and, when `idleBefore` is given, idle past that
    /// cutoff by the dates the sweep plans on. Returns the sessions that went.
    public func discardNeverStarted(_ refs: [MembershipRef], idleBefore: Date?) throws -> [SessionKey] {
        guard !refs.isEmpty else { return [] }
        let gone = try db.write { database -> [SessionKey] in
            var gone: [SessionKey] = []
            for ref in refs {
                try database.execute(
                    sql: """
                        DELETE FROM session_state
                        WHERE id = ? AND host = ? AND incarnation = ? AND joined_via = ?
                          AND transcript_path IS NULL
                          AND pinned = 0 AND archived = 0
                          AND custom_name IS NULL AND color IS NULL
                          AND last_opened_at IS NULL AND kept_at IS NULL AND archive_reason IS NULL
                          AND (? IS NULL
                               OR COALESCE(last_active_at, \(Self.activityBeforeRepair), joined_at) IS NULL
                               OR COALESCE(last_active_at, \(Self.activityBeforeRepair), joined_at) <= ?)
                          AND NOT EXISTS (SELECT 1 FROM open_tabs WHERE session_id = ? AND host = ?)
                        """,
                    arguments: [ref.id, ref.host.rawValue, ref.incarnation, JoinedVia.created.rawValue,
                                idleBefore, idleBefore, ref.id, ref.host.rawValue])
                if database.changesCount > 0 { gone.append(ref.key) }
            }
            return gone
        }
        for id in gone {
            committedLeave(id)
            committedRowChange(id)
        }
        return gone
    }

    /// What a Discard did to its row.
    public enum DiscardDisposition: Sendable, Equatable {
        /// The row said nothing beyond its creation: it went.
        case deleted
        /// The user had made it theirs (named, colored, pinned, opened from
        /// History, kept): archived, reversibly, as a person's archive.
        case archived
        /// Not the membership Discard was chosen for (it left, or left and
        /// joined again), or already archived: nothing written.
        case unchanged
    }

    /// Discard of a remote session whose conversation never started (the
    /// decision header's Discard), in one transaction under `(id, host,
    /// incarnation)`: the row goes when it still says nothing beyond its
    /// creation (the same guards as `discardUnstartedCreation`), otherwise
    /// it is archived as a person's archive (pin dropped, no reason). A
    /// membership replaced since, by this connection or any other, matches
    /// neither statement and is left alone. A write that fails throws.
    ///
    /// `lastOpenedAt`: the row's open state when Discard began. Both
    /// statements require it unchanged (`IS`, so NULL matches NULL): an
    /// Open between the choice and this write keeps the row as it is.
    @discardableResult
    public func discardRemoteSession(sessionID: String, host: HostID, incarnation: String,
                                     lastOpenedAt: Date?, at: Date = Date()) throws -> DiscardDisposition {
        let disposition = try db.write { database -> DiscardDisposition in
            try database.execute(
                sql: """
                    DELETE FROM session_state
                    WHERE id = ? AND host = ? AND incarnation = ? AND joined_via = ?
                      AND transcript_path IS NULL
                      AND pinned = 0 AND archived = 0
                      AND custom_name IS NULL AND color IS NULL
                      AND last_opened_at IS ?
                      AND NOT EXISTS (SELECT 1 FROM open_tabs WHERE session_id = ? AND host = ?)
                    """,
                arguments: [sessionID, host.rawValue, incarnation, JoinedVia.created.rawValue, lastOpenedAt,
                            sessionID, host.rawValue])
            if database.changesCount > 0 { return .deleted }
            try database.execute(
                sql: """
                    UPDATE session_state
                    SET archived = 1, pinned = 0, archive_reason = NULL, kept_at = NULL, archived_at = ?
                    WHERE id = ? AND host = ? AND incarnation = ? AND last_opened_at IS ?
                      AND (archived IS NOT 1 OR pinned != 0 OR archive_reason IS NOT NULL OR kept_at IS NOT NULL)
                    """,
                arguments: [at, sessionID, host.rawValue, incarnation, lastOpenedAt])
            return database.changesCount > 0 ? .archived : .unchanged
        }
        let key = SessionKey(id: sessionID, host: host)
        switch disposition {
        case .deleted:
            committedLeave(key)
            committedRowChange(key)
        case .archived:
            committedRowChange(key)
        case .unchanged:
            break
        }
        return disposition
    }

    // MARK: Temple's archive (ADR-030)

    /// Temple's own archive of rows nobody can resume any more (the CLI
    /// removed the transcript, or the folder is gone), in one transaction.
    /// Each UPDATE carries every guard SQL can see, so a write from another
    /// connection between planning and commit cannot be overridden: the
    /// membership, not archived, not pinned (a refusal, never cleared), not
    /// kept, no reason left from an earlier archive, no restorable tab, idle
    /// since `idleBefore` by the same dates the policy reads (activity, else
    /// last open, else join; none at all is idle), and for a missing folder,
    /// still that folder. Returns the ids actually archived; each is
    /// announced after commit.
    /// The date `forgetFileTimeActivity` cleared from a row, for the idle
    /// check alone. The repair creates the table at this build's first open.
    private static let activityBeforeRepair = """
        (SELECT r.last_active_at FROM activity_before_repair r
         WHERE r.id = session_state.id AND r.host = session_state.host)
        """

    @discardableResult
    public func autoArchive(_ entries: [AutoArchiveEntry], idleBefore: Date, at: Date = Date()) throws -> [SessionKey] {
        guard !entries.isEmpty else { return [] }
        let archived = try db.write { database -> [SessionKey] in
            var archived: [SessionKey] = []
            for entry in entries {
                let ref = entry.ref
                if entry.reason == .folderMissing && entry.directory == nil { continue }
                try database.execute(
                    sql: """
                        UPDATE session_state SET archived = 1, archive_reason = ?, archived_at = ?
                        WHERE id = ? AND host = ? AND incarnation = ?
                          AND archived = 0 AND pinned = 0
                          AND kept_at IS NULL AND archive_reason IS NULL
                          AND (COALESCE(last_active_at, \(Self.activityBeforeRepair), last_opened_at, joined_at) IS NULL
                               OR COALESCE(last_active_at, \(Self.activityBeforeRepair), last_opened_at, joined_at) <= ?)
                          AND (? IS NULL OR directory = ?)
                          AND NOT EXISTS (SELECT 1 FROM open_tabs WHERE session_id = ? AND host = ?)
                        """,
                    arguments: [entry.reason.rawValue, at, ref.id, ref.host.rawValue, ref.incarnation,
                                idleBefore, entry.directory, entry.directory, ref.id, ref.host.rawValue])
                if database.changesCount > 0 { archived.append(ref.key) }
            }
            return archived
        }
        archived.forEach(committedRowChange)
        return archived
    }

    /// Undo of Temple's archive (the notice's Undo): only rows that still
    /// carry it under the same membership come back, kept, so the next sweep
    /// leaves them alone. The reason stays as the record until the next
    /// activity. Returns the sessions restored.
    @discardableResult
    public func restoreTempleArchives(_ refs: [MembershipRef], at: Date = Date()) throws -> [SessionKey] {
        guard !refs.isEmpty else { return [] }
        let restored = try db.write { database -> [SessionKey] in
            var restored: [SessionKey] = []
            for ref in refs {
                try database.execute(
                    sql: """
                        UPDATE session_state SET archived = 0, kept_at = ?
                        WHERE id = ? AND host = ? AND incarnation = ?
                          AND archived = 1 AND archive_reason IS NOT NULL
                        """,
                    arguments: [at, ref.id, ref.host.rawValue, ref.incarnation])
                if database.changesCount > 0 { restored.append(ref.key) }
            }
            return restored
        }
        restored.forEach(committedRowChange)
        return restored
    }

    // MARK: Restore (ADR-031)

    /// What a Restore changed: every touched row as it was, the memberships
    /// it restored, and the projects whose mask it lifted.
    public struct RestoreOutcome: Sendable {
        public let states: [ArchiveState]
        public let restored: [MembershipRef]
        public let unmasked: [ProjectKey]
    }

    /// A person's Restore of sessions, in one transaction. Each target is a
    /// membership: a row that left and joined again since (another host or
    /// incarnation under the id) is not it, and is skipped, along with its
    /// project. A restored session whose project is in `masked` comes back
    /// alone: the mask is converted lazily, only here, into the row flag of
    /// every other member of that project that was not archived already
    /// (reason, date and keep cleared, pins untouched, so a later restore of
    /// one of them returns its pin as the project's restore would have), and
    /// the mask is lifted. `unmasking` lifts these projects the same way
    /// whatever the targets (a new session opened in an archived project).
    /// Every restored session is unarchived and stamped kept, so the sweep
    /// leaves it alone. The outcome records every touched row as it was, for
    /// `revertArchiveStates`.
    @discardableResult
    public func restoreSessions(_ targets: [MembershipRef], masked: Set<ProjectKey>,
                                unmasking explicit: [ProjectKey] = [], at: Date = Date()) throws -> RestoreOutcome {
        guard !targets.isEmpty || !explicit.isEmpty else { return RestoreOutcome(states: [], restored: [], unmasked: []) }
        let outcome = try db.write { database -> RestoreOutcome in
            var matching: [(ref: MembershipRef, row: Row)] = []
            for target in targets {
                guard let row = try Row.fetchOne(database, sql: """
                    SELECT id, host, incarnation, archived, archive_reason, archived_at, kept_at, directory
                    FROM session_state WHERE id = ? AND host = ? AND incarnation = ?
                    """, arguments: [target.id, target.host.rawValue, target.incarnation]) else { continue }
                matching.append((target, row))
            }
            var projects = explicit
            for (_, row) in matching {
                guard let directory: String = row["directory"] else { continue }
                let key = ProjectKey(host: HostID(rawValue: row["host"]), path: directory)
                if masked.contains(key), !projects.contains(key) { projects.append(key) }
            }
            let targetKeys = Set(matching.map(\.ref.key))
            var before: [ArchiveState] = []
            for project in projects {
                let others = try Row.fetchAll(database, sql: """
                    SELECT id, host, incarnation, archived, archive_reason, archived_at, kept_at
                    FROM session_state WHERE host = ? AND directory = ? AND archived = 0
                    """, arguments: [project.host.rawValue, project.path])
                    .map(Self.archiveState).filter { !targetKeys.contains($0.key) }
                for row in others {
                    try database.execute(sql: """
                        UPDATE session_state SET archived = 1, archive_reason = NULL, archived_at = NULL, kept_at = NULL
                        WHERE id = ? AND host = ? AND archived = 0
                        """, arguments: [row.id, row.host.rawValue])
                }
                before += others
                if project.host.isLocal {
                    try database.execute(sql: "UPDATE project_state SET archived = 0 WHERE path = ?",
                                         arguments: [project.path])
                }
            }
            for (ref, row) in matching {
                before.append(Self.archiveState(row))
                try database.execute(sql: """
                    UPDATE session_state SET archived = 0, kept_at = ?
                    WHERE id = ? AND host = ? AND incarnation = ?
                    """, arguments: [at, ref.id, ref.host.rawValue, ref.incarnation])
            }
            return RestoreOutcome(states: before, restored: matching.map(\.ref), unmasked: projects)
        }
        outcome.states.map(\.key).forEach(committedRowChange)
        return outcome
    }

    /// Puts rows back exactly as `restoreSessions` found them (Undo), and
    /// archives the projects whose mask it lifted. A row that left and
    /// joined again since is a new membership and is not touched.
    public func revertArchiveStates(_ states: [ArchiveState], maskingAgain projects: [ProjectKey]) throws {
        try db.write { database in
            for state in states {
                try database.execute(sql: """
                    UPDATE session_state SET archived = ?, archive_reason = ?, archived_at = ?, kept_at = ?
                    WHERE id = ? AND host = ? AND incarnation IS ?
                    """, arguments: [state.archived, state.archiveReason?.rawValue, state.archivedAt, state.keptAt,
                                     state.id, state.host.rawValue, state.incarnation])
            }
            for project in projects where project.host.isLocal {
                try database.execute(sql: "INSERT OR IGNORE INTO project_state (path) VALUES (?)", arguments: [project.path])
                try database.execute(sql: "UPDATE project_state SET archived = 1 WHERE path = ?", arguments: [project.path])
            }
        }
        states.map(\.key).forEach(committedRowChange)
    }

    private static func archiveState(_ row: Row) -> ArchiveState {
        ArchiveState(id: row["id"], host: HostID(rawValue: row["host"]), incarnation: row["incarnation"],
                     archived: row["archived"], archiveReason: (row["archive_reason"] as String?).map(ArchiveReason.init(rawValue:)),
                     archivedAt: row["archived_at"], keptAt: row["kept_at"])
    }

    /// Hints never insert membership or change provenance, and do not trigger a
    /// second resolution after the engine has already parsed this file. The
    /// row must be owned by the locator's host (and, when given, be the same
    /// membership `incarnation`); otherwise nothing is written.
    @discardableResult
    public func updateTranscriptHint(sessionID: String, incarnation: String? = nil, agent: Agent,
                                     locator: TranscriptLocator) throws -> SessionWriteOutcome {
        let outcome = try db.write { database -> SessionWriteOutcome in
            let owner = Self.ownership(sessionID, host: locator.host, incarnation: incarnation)
            guard let row = try Row.fetchOne(database, sql: "SELECT agent, transcript_path FROM session_state WHERE \(owner.sql)",
                                             arguments: owner.arguments) else { return .ownershipMismatch }
            let agentChanged = (row["agent"] as String?) != agent.rawValue
            guard agentChanged || (row["transcript_path"] as String?) != locator.path else { return .unchanged }
            try database.execute(sql: "UPDATE session_state SET agent = ?, transcript_path = ? WHERE \(owner.sql)",
                                 arguments: [agent.rawValue, locator.path] + owner.arguments)
            return .changed(agentChanged ? [.agent] : [])
        }
        if case .changed = outcome { committedRowChange(SessionKey(id: sessionID, host: locator.host)) }
        return outcome
    }

    /// The row was opened in a tab on `host`.
    public func recordOpened(sessionID: String, host: HostID, at: Date = Date()) throws {
        try updateState(sessionID, host: host) { database in
            try database.execute(sql: "UPDATE session_state SET last_opened_at = ? WHERE id = ? AND host = ? AND last_opened_at IS NOT ?",
                                 arguments: [at, sessionID, host.rawValue, at])
        }
    }

    /// The predicate a guarded write uses: this id, owned by this host, and
    /// — when the writer knows it — this membership.
    private static func ownership(_ id: String, host: HostID, incarnation: String?) -> (sql: String, arguments: StatementArguments) {
        if let incarnation {
            return ("id = ? AND host = ? AND incarnation = ?", [id, host.rawValue, incarnation])
        }
        return ("id = ? AND host = ?", [id, host.rawValue])
    }

    private static func state(_ row: Row) -> SessionState {
        SessionState(
            id: row["id"],
            pinned: row["pinned"],
            archived: row["archived"],
            customName: row["custom_name"],
            color: row["color"],
            generatedTitle: row["generated_title"],
            lastOpenedAt: row["last_opened_at"],
            joinedVia: (row["joined_via"] as String?).flatMap(JoinedVia.init(rawValue:)),
            joinedAt: row["joined_at"],
            agent: (row["agent"] as String?).flatMap(Agent.init(rawValue:)),
            transcriptPath: row["transcript_path"],
            host: HostID(rawValue: (row["host"] as String?) ?? ""), directory: row["directory"],
            directorySource: (row["directory_source"] as String?).flatMap(DirectorySource.init(rawValue:)),
            title: row["title"], lastActiveAt: row["last_active_at"],
            incarnation: row["incarnation"],
            archiveReason: (row["archive_reason"] as String?).map(ArchiveReason.init(rawValue:)),
            keptAt: row["kept_at"],
            archivedAt: row["archived_at"],
            startedAt: row["started_at"]
        )
    }

    public func sessionState(_ sessionID: String, host: HostID) throws -> SessionState? {
        try db.read { database in
            // A read-only open of a file from before v10 has no host column:
            // its rows are this Mac's.
            guard try Self.hasHostColumn(database) else {
                guard host.isLocal else { return nil }
                return try Row.fetchOne(database, sql: "SELECT * FROM session_state WHERE id = ?",
                                        arguments: [sessionID]).map(Self.state)
            }
            return try Row.fetchOne(database, sql: "SELECT * FROM session_state WHERE id = ? AND host = ?",
                                    arguments: [sessionID, host.rawValue]).map(Self.state)
        }
    }

    /// Every host's row for this id: one per host that has the session.
    public func sessionStates(id sessionID: String) throws -> [SessionState] {
        try db.read { database in
            let order = try Self.hasHostColumn(database) ? " ORDER BY host" : ""
            return try Row.fetchAll(database, sql: "SELECT * FROM session_state WHERE id = ?\(order)",
                                    arguments: [sessionID]).map(Self.state)
        }
    }

    private static func hasHostColumn(_ database: Database) throws -> Bool {
        try database.columns(in: "session_state").contains { $0.name == "host" }
    }

    public func sessionStates(host: HostID? = nil) throws -> [SessionState] {
        try db.read { database in
            // templectl's read-only watch can inspect a pre-v10 database without
            // migrating it. Its rows are local and have no core facts yet.
            let hasHost = try database.columns(in: "session_state").contains { $0.name == "host" }
            if !hasHost, let host, !host.isLocal { return [] }
            let sql = hasHost && host != nil
                ? "SELECT * FROM session_state WHERE host = ? ORDER BY id"
                : "SELECT * FROM session_state ORDER BY id"
            let arguments: StatementArguments = hasHost && host != nil ? [host!.rawValue] : []
            return try Row.fetchAll(database, sql: sql, arguments: arguments).map(Self.state)
        }
    }

    /// Actual launch observations replace even a previous tab's directory,
    /// for a row owned by the host the tab ran on.
    public func observeLaunchDirectory(sessionID: String, host: HostID, _ directory: String) throws {
        let result = try db.write { database -> (changed: Bool, priorDirectory: String?) in
            let prior = try String.fetchOne(database, sql: "SELECT directory FROM session_state WHERE id = ? AND host = ?",
                                            arguments: [sessionID, host.rawValue])
            try database.execute(sql: "UPDATE session_state SET directory = ?, directory_source = 'tab' WHERE id = ? AND host = ? AND (directory IS NOT ? OR directory_source IS NOT 'tab')",
                                 arguments: [directory, sessionID, host.rawValue, directory])
            return (database.changesCount > 0, prior)
        }
        if result.changed {
            if let prior = result.priorDirectory, prior != directory {
                TempleCoreLog.db.notice("launch directory replaced for \(sessionID, privacy: .public): \(prior, privacy: .public) → \(directory, privacy: .public)")
            }
            committedRowChange(SessionKey(id: sessionID, host: host))
        }
    }

    /// Transcript facts fill NULLs only. Does not insert membership or dual-write
    /// generated_title, so a titled import can still be undone. Ownership is
    /// checked in the transaction — the host, and the membership incarnation
    /// when the writer has one — so queued facts cannot fill a row that left
    /// and rejoined, here or on another host.
    @discardableResult
    public func fillCoreFields(sessionID: String, host: HostID, incarnation: String? = nil, agent: Agent? = nil,
                               directory: String? = nil, title: String? = nil,
                               lastActiveAt: Date? = nil, startedAt: Date? = nil) throws -> SessionWriteOutcome {
        let outcome = try db.write { database -> SessionWriteOutcome in
            let owner = Self.ownership(sessionID, host: host, incarnation: incarnation)
            guard let row = try Row.fetchOne(database, sql: "SELECT * FROM session_state WHERE \(owner.sql)", arguments: owner.arguments) else {
                return .ownershipMismatch
            }
            var fields: Set<SessionCoreField> = []
            if (row["agent"] as String?) == nil && agent != nil { fields.insert(.agent) }
            if (row["directory"] as String?) == nil && directory != nil { fields.insert(.directory) }
            let rowAgent = (row["agent"] as String?).flatMap(Agent.init(rawValue:)) ?? agent
            let titleDirectory: String? = row["directory"] ?? directory
            let fillTitle = SessionState.fillsTitle(title, over: row["title"], agent: rowAgent, directory: titleDirectory)
            // The agent's last retitle, when it named nothing too, goes with
            // it: the open-time reconcile copies it back over the title.
            let clearGenerated = fillTitle && (row["generated_title"] as String?).map {
                SessionState.titleIsMissing($0, agent: rowAgent, directory: titleDirectory) } == true
            if fillTitle { fields.insert(.title) }
            if (row["last_active_at"] as Date?) == nil && lastActiveAt != nil { fields.insert(.lastActiveAt) }
            if (row["started_at"] as Date?) == nil && startedAt != nil { fields.insert(.startedAt) }
            guard !fields.isEmpty else { return .unchanged }
            try database.execute(sql: """
                UPDATE session_state SET agent = COALESCE(agent, ?),
                    directory_source = CASE WHEN directory IS NULL AND ? IS NOT NULL THEN 'transcript' ELSE directory_source END,
                    directory = COALESCE(directory, ?), title = CASE WHEN ? THEN ? ELSE title END,
                    generated_title = CASE WHEN ? THEN NULL ELSE generated_title END,
                    last_active_at = COALESCE(last_active_at, ?), started_at = COALESCE(started_at, ?) WHERE \(owner.sql)
                """, arguments: [agent?.rawValue, directory, directory, fillTitle, title, clearGenerated, lastActiveAt, startedAt] + owner.arguments)
            return .changed(fields)
        }
        if case .changed = outcome { committedRowChange(SessionKey(id: sessionID, host: host)) }
        return outcome
    }

    /// Activity from a tab on `host`, at `at`. Two separate effects in one
    /// statement. The activity date only moves forward. And activity after
    /// a person's restore spends their keep (ADR-030): from then the idle
    /// week protects the row, and a restored row's leftover reason goes
    /// with it. Only activity strictly after `kept_at` counts, compared
    /// with the keep and not with the stored activity date: activity from
    /// before the restore, flushed late, keeps it; activity after it spends
    /// it even when the stored date is ahead (a transcript's future mtime).
    /// A reason an older build's restore left behind has no stamp to compare
    /// with, and any activity spends it.
    public func touch(sessionID: String, host: HostID, at: Date = Date()) throws {
        let changed = try db.write { database in
            try database.execute(sql: """
                UPDATE session_state SET
                    last_active_at = CASE WHEN last_active_at IS NULL OR last_active_at < ? THEN ? ELSE last_active_at END,
                    archive_reason = CASE WHEN archived = 0 AND (kept_at IS NULL OR ? > kept_at) THEN NULL ELSE archive_reason END,
                    kept_at = CASE WHEN kept_at IS NOT NULL AND ? > kept_at THEN NULL ELSE kept_at END
                WHERE id = ? AND host = ?
                  AND (last_active_at IS NULL OR last_active_at < ? OR (kept_at IS NOT NULL AND ? > kept_at)
                       OR (archived = 0 AND archive_reason IS NOT NULL AND kept_at IS NULL))
                """, arguments: [at, at, at, at, sessionID, host.rawValue, at, at])
            return database.changesCount > 0
        }
        if changed { committedRowChange(SessionKey(id: sessionID, host: host)) }
    }

    public func projectStates() throws -> [ProjectState] {
        try db.read { database in
            try Row.fetchAll(database, sql: "SELECT * FROM project_state ORDER BY path").map { row in
                ProjectState(path: row["path"], archived: row["archived"], position: row["position"])
            }
        }
    }

    public func setProjectArchived(_ archived: Bool, path: String) throws {
        try ensureProjectState(path)
        try db.write { database in
            try database.execute(sql: "UPDATE project_state SET archived = ? WHERE path = ?",
                                 arguments: [archived, path])
        }
    }

    /// Replaces the manual sidebar order wholesale. One transaction, because a
    /// half-applied order is a sidebar with two projects claiming slot 3: every
    /// existing position is cleared first, then the listed paths are numbered.
    /// A path absent from `paths` goes back to unplaced, not to the end.
    public func setProjectOrder(_ paths: [String]) throws {
        try db.write { database in
            try database.execute(sql: "UPDATE project_state SET position = NULL")
            for (position, path) in paths.enumerated() {
                try database.execute(
                    sql: """
                        INSERT INTO project_state (path, position) VALUES (?, ?)
                        ON CONFLICT(path) DO UPDATE SET position = excluded.position
                        """,
                    arguments: [path, position]
                )
            }
        }
    }

    public func setOpenTabs(projectPath: String, host: HostID = .local, sessionIDs: [String]) throws {
        try db.write { database in
            try database.execute(sql: "DELETE FROM open_tabs WHERE project_path = ? AND host = ?",
                                 arguments: [projectPath, host.rawValue])
            for (position, sessionID) in sessionIDs.enumerated() {
                try database.execute(
                    sql: "INSERT INTO open_tabs (project_path, host, session_id, position) VALUES (?, ?, ?, ?)",
                    arguments: [projectPath, host.rawValue, sessionID, position]
                )
            }
        }
    }

    public func openTabs(projectPath: String, host: HostID = .local) throws -> [String] {
        try db.read { database in
            try String.fetchAll(
                database,
                sql: "SELECT session_id FROM open_tabs WHERE project_path = ? AND host = ? ORDER BY position",
                arguments: [projectPath, host.rawValue]
            )
        }
    }

    /// Atomically replaces every project's restorable tabs, including the
    /// metadata required to reconstruct lazy inert chips.
    public func replaceOpenTabs(_ records: [OpenTabRecord]) throws {
        try replaceOpenTabs(records, settingUIState: [])
    }

    /// The same replacement, with `ui_state` values that describe the tabs
    /// (the visit trail) set in the same transaction: both land, or neither.
    public func replaceOpenTabs(_ records: [OpenTabRecord],
                                settingUIState values: [(key: String, value: String?)]) throws {
        try db.write { database in
            for (key, value) in values { try Self.setUIState(value, for: key, in: database) }
            try database.execute(sql: "DELETE FROM open_tabs")
            for record in records {
                try database.execute(
                    sql: """
                        INSERT INTO open_tabs
                            (project_path, host, session_id, position, agent, title, active)
                        VALUES (?, ?, ?, ?, ?, ?, ?)
                        """,
                    arguments: [record.projectPath, record.host.rawValue, record.sessionID, record.position,
                                record.agent, record.title, record.isActive]
                )
            }
        }
    }

    public func openTabRecords() throws -> [OpenTabRecord] {
        try db.read { database in
            try Row.fetchAll(
                database,
                // rowid = insertion order. replaceOpenTabs writes the ACTIVE
                // project's records first so relaunch reopens the last-used
                // project; sorting by project_path here would hand that seat
                // to whichever project sorts first alphabetically.
                sql: "SELECT * FROM open_tabs ORDER BY rowid"
            ).map { row in
                OpenTabRecord(
                    projectPath: row["project_path"],
                    sessionID: row["session_id"],
                    // A read-only open of a file from before v14 has no column.
                    host: HostID(rawValue: (row["host"] as String?) ?? ""),
                    position: row["position"],
                    agent: row["agent"],
                    title: row["title"],
                    isActive: row["active"]
                )
            }
        }
    }

    /// Window chrome the user arranged, keyed by name. Lives here rather than in
    /// `UserDefaults` so `TEMPLE_STATE_DIR` isolates it: a `make demo` run must not
    /// change what the installed app looks like on its next launch.
    ///
    /// A missing key is not missing data — it means "defer to the shipped
    /// default", so `setUIState(nil, for:)` deletes rather than storing an empty
    /// string.
    public func uiState() throws -> [String: String] {
        try db.read { database in
            var values: [String: String] = [:]
            for row in try Row.fetchAll(database, sql: "SELECT key, value FROM ui_state") {
                values[row["key"]] = row["value"]
            }
            return values
        }
    }

    public func uiState(_ key: String) throws -> String? {
        try db.read { database in
            try String.fetchOne(database, sql: "SELECT value FROM ui_state WHERE key = ?", arguments: [key])
        }
    }

    public func setUIState(_ value: String?, for key: String) throws {
        try db.write { database in try Self.setUIState(value, for: key, in: database) }
    }

    private static func setUIState(_ value: String?, for key: String, in database: Database) throws {
        guard let value else {
            try database.execute(sql: "DELETE FROM ui_state WHERE key = ?", arguments: [key])
            return
        }
        try database.execute(
            sql: "INSERT OR REPLACE INTO ui_state (key, value) VALUES (?, ?)",
            arguments: [key, value]
        )
    }

    public func registerProcess(pid: Int32, sessionID: String, host: HostID, startedAt: Date = Date()) throws {
        try db.write { database in
            try database.execute(
                sql: "INSERT OR REPLACE INTO process_registry (pid, session_id, host, started_at) VALUES (?, ?, ?, ?)",
                arguments: [Int64(pid), sessionID, host.rawValue, startedAt]
            )
        }
    }

    public func unregisterProcess(pid: Int32) throws {
        try db.write { database in
            try database.execute(sql: "DELETE FROM process_registry WHERE pid = ?", arguments: [Int64(pid)])
        }
    }

    public func unregisterProcess(sessionID: String, host: HostID) throws {
        try db.write { database in
            try database.execute(
                sql: "DELETE FROM process_registry WHERE session_id = ? AND host = ?",
                arguments: [sessionID, host.rawValue]
            )
        }
    }

    public func liveProcesses() throws -> [ProcessRecord] {
        try db.read { database in
            let rows = try Row.fetchAll(database, sql: "SELECT * FROM process_registry ORDER BY started_at")
            return rows.compactMap { row in
                let storedPID: Int64 = row["pid"]
                guard let pid = Int32(exactly: storedPID) else { return nil }
                return ProcessRecord(pid: pid, sessionID: row["session_id"],
                                     host: HostID(rawValue: (row["host"] as String?) ?? ""), startedAt: row["started_at"])
            }
        }
    }

    /// Setters can create membership. Insert and update commit together so a
    /// failed update neither leaves an empty row nor sends a premature callback.
    /// The update's predicate must exclude unchanged values.
    private func updateState(_ sessionID: String, host: HostID, _ update: (Database) throws -> Void) throws {
        let result = try db.write { database in
            try database.execute(sql: "INSERT OR IGNORE INTO session_state (id, host) VALUES (?, ?)", arguments: [sessionID, host.rawValue])
            let inserted = database.changesCount > 0
            try update(database)
            return (inserted: inserted, changed: inserted || database.changesCount > 0)
        }
        let key = SessionKey(id: sessionID, host: host)
        if result.inserted { committedJoin(key) }
        if result.changed { committedRowChange(key) }
    }

    private func ensureProjectState(_ path: String) throws {
        try db.write { database in
            try database.execute(
                sql: "INSERT OR IGNORE INTO project_state (path) VALUES (?)",
                arguments: [path]
            )
        }
    }

    /// A session is its id on a host (ADR-041): the same transcript copied
    /// to another machine is a second session there. Not additive — SQLite
    /// changes a key only by rebuilding the table — so every build since
    /// the newer-schema guard refuses the file afterwards and says to
    /// update (`checkSchema`).
    ///
    /// `session_state` is rebuilt keyed by `(id, host)`, every column and
    /// incarnation kept, the incarnation trigger recreated. `open_tabs`
    /// gains `host`, part of its keys, backfilled from each tab's row
    /// (unique by id until now; a tab with no row stays this Mac's) and
    /// copied in `rowid` order, which is the restore order.
    /// `process_registry` gains `host`, backfilled the same way, so a
    /// closing tab unregisters only its own session.
    static func migrateSessionHostKey(_ database: Database) throws {
        try database.execute(sql: """
            CREATE TABLE session_state_v14 (
                id TEXT NOT NULL,
                pinned BOOLEAN NOT NULL DEFAULT 0,
                archived BOOLEAN NOT NULL DEFAULT 0,
                custom_name TEXT,
                last_opened_at DATETIME,
                generated_title TEXT,
                color TEXT,
                joined_via TEXT,
                joined_at DATETIME,
                agent TEXT,
                transcript_path TEXT,
                host TEXT NOT NULL DEFAULT '',
                directory TEXT,
                directory_source TEXT,
                title TEXT,
                last_active_at DATETIME,
                incarnation TEXT,
                archive_reason TEXT,
                kept_at DATETIME,
                archived_at DATETIME,
                PRIMARY KEY (id, host)
            );
            INSERT INTO session_state_v14 (\(sessionColumns))
                SELECT \(sessionColumns) FROM session_state WHERE id IS NOT NULL;
            CREATE TABLE open_tabs_v14 (
                project_path TEXT NOT NULL,
                session_id TEXT NOT NULL,
                position INTEGER NOT NULL,
                agent TEXT NOT NULL DEFAULT 'claude',
                title TEXT NOT NULL DEFAULT '',
                active BOOLEAN NOT NULL DEFAULT 0,
                host TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (host, project_path, position),
                UNIQUE (host, project_path, session_id)
            );
            INSERT INTO open_tabs_v14 (project_path, session_id, position, agent, title, active, host)
                SELECT t.project_path, t.session_id, t.position, t.agent, t.title, t.active,
                       COALESCE((SELECT s.host FROM session_state s WHERE s.id = t.session_id), '')
                FROM open_tabs t ORDER BY t.rowid;
            ALTER TABLE process_registry ADD COLUMN host TEXT NOT NULL DEFAULT '';
            UPDATE process_registry SET host = COALESCE(
                (SELECT s.host FROM session_state s WHERE s.id = process_registry.session_id), '');
            DROP TABLE open_tabs;
            ALTER TABLE open_tabs_v14 RENAME TO open_tabs;
            DROP TABLE session_state;
            ALTER TABLE session_state_v14 RENAME TO session_state;
            CREATE TRIGGER session_state_incarnation AFTER INSERT ON session_state
            WHEN NEW.incarnation IS NULL
            BEGIN
                UPDATE session_state SET incarnation = lower(hex(randomblob(16))) WHERE rowid = NEW.rowid;
            END;
            """)
    }

    /// Every `session_state` column as of v12, in the v14 table's order.
    private static let sessionColumns = """
        id, pinned, archived, custom_name, last_opened_at, generated_title, color, joined_via, joined_at, \
        agent, transcript_path, host, directory, directory_source, title, last_active_at, incarnation, \
        archive_reason, kept_at, archived_at
        """

    private static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { database in
            try database.create(table: "session_state") { table in
                table.column("id", .text).primaryKey()
                table.column("pinned", .boolean).notNull().defaults(to: false)
                table.column("archived", .boolean).notNull().defaults(to: false)
                table.column("custom_name", .text)
                table.column("last_opened_at", .datetime)
            }
            try database.create(table: "open_tabs") { table in
                table.column("project_path", .text).notNull()
                table.column("session_id", .text).notNull()
                table.column("position", .integer).notNull()
                table.primaryKey(["project_path", "position"])
                table.uniqueKey(["project_path", "session_id"])
            }
            try database.create(table: "process_registry") { table in
                table.column("pid", .integer).primaryKey()
                table.column("session_id", .text).notNull()
                table.column("started_at", .datetime).notNull()
            }
        }
        migrator.registerMigration("v2-open-tab-metadata") { database in
            try database.alter(table: "open_tabs") { table in
                table.add(column: "agent", .text).notNull().defaults(to: "claude")
                table.add(column: "title", .text).notNull().defaults(to: "")
            }
        }
        migrator.registerMigration("v3-generated-title") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "generated_title", .text)
            }
        }
        migrator.registerMigration("v4-session-color") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "color", .text)
            }
        }
        migrator.registerMigration("v5-open-tab-active") { database in
            try database.alter(table: "open_tabs") { table in
                table.add(column: "active", .boolean).notNull().defaults(to: false)
            }
        }
        migrator.registerMigration("v6-ui-state") { database in
            try database.create(table: "ui_state") { table in
                table.column("key", .text).primaryKey()
                table.column("value", .text).notNull()
            }
        }
        migrator.registerMigration("v7-project-state") { database in
            try database.create(table: "project_state") { table in
                table.column("path", .text).primaryKey()
                table.column("archived", .boolean).notNull().defaults(to: false)
                table.column("position", .integer)
            }
        }
        // No backfill: nothing Temple kept before says whether it started a
        // session or resumed one, so existing rows stay unknown.
        migrator.registerMigration("v8-session-join") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "joined_via", .text)
                table.add(column: "joined_at", .datetime)
            }
        }
        migrator.registerMigration("v9-session-transcript") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "agent", .text)
                table.add(column: "transcript_path", .text)
            }
        }
        migrator.registerMigration("v10-session-core") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "host", .text).notNull().defaults(to: "")
                table.add(column: "directory", .text)
                table.add(column: "directory_source", .text)
                table.add(column: "title", .text)
                table.add(column: "last_active_at", .datetime)
            }
            try database.execute(sql: "UPDATE session_state SET title = generated_title WHERE title IS NULL")
        }
        // Membership identity (ADR-029). Every row, however it is inserted —
        // join, a setter's INSERT OR IGNORE, an older build's own SQL — gets
        // an opaque value from the trigger; existing rows get one here. A
        // repeated join keeps it; a rejoin after a leave is a new row.
        migrator.registerMigration("v11-session-incarnation") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "incarnation", .text)
            }
            try database.execute(sql: "UPDATE session_state SET incarnation = lower(hex(randomblob(16))) WHERE incarnation IS NULL")
            try database.execute(sql: """
                CREATE TRIGGER session_state_incarnation AFTER INSERT ON session_state
                WHEN NEW.incarnation IS NULL
                BEGIN
                    UPDATE session_state SET incarnation = lower(hex(randomblob(16))) WHERE rowid = NEW.rowid;
                END
                """)
        }
        // Who archived a row, and when (ADR-030). Additive: no backfill, so
        // every existing archive stays the user's, with no date, and older
        // builds keep working on the file (one that unarchives leaves the
        // reason behind, which reads as kept). `v13-project-host` is
        // reserved for remote, and stays unused.
        migrator.registerMigration("v12-archive-provenance") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "archive_reason", .text)
                table.add(column: "kept_at", .datetime)
                table.add(column: "archived_at", .datetime)  // NULL for an archive from before this
            }
        }
        migrator.registerMigration("v14-session-host-key", migrate: migrateSessionHostKey)
        // When a session began, for the sidebar's Date Started sort
        // (ADR-042). Additive: NULL until a transcript fills it (NULL-only,
        // like every core fact); a build before this one keeps working on
        // the file until the newer-schema guard asks it to update.
        migrator.registerMigration("v15-session-started-at") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "started_at", .datetime)
            }
        }
        return migrator
    }
}
