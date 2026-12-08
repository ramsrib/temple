import XCTest
import Darwin
@testable import TempleCore
import TempleTestSupport
import GRDB

final class DBTests: XCTestCase {
    private var paths: [URL] = []

    override func tearDown() {
        for path in paths { try? FileManager.default.removeItem(at: path.deletingLastPathComponent()) }
        paths.removeAll()
        super.tearDown()
    }

    private func database() throws -> (TempleDB, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("temple-db-\(UUID().uuidString)", isDirectory: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        paths.append(path)
        return (try TempleDB(path: path), path)
    }

    func testSessionStateRoundTrip() throws {
        let (db, _) = try database()
        // Archive first: archiving clears the pin (see the test below).
        try db.setArchived(true, sessionID: "s")
        try db.setPinned(true, sessionID: "s")
        try db.setCustomName("My session", sessionID: "s")
        try db.recordOpened(sessionID: "s", host: .local, at: Date(timeIntervalSince1970: 123))
        let state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertTrue(state.pinned)
        XCTAssertTrue(state.archived)
        XCTAssertEqual(state.customName, "My session")
        try db.setPinned(false, sessionID: "s")
        XCTAssertFalse(try XCTUnwrap(db.sessionState("s")).pinned)
    }

    /// One statement, not two: a pin dropped by a separate write could survive
    /// a failure of the archive write (or vice versa) and come back as a
    /// session that is both pinned and put away.
    func testArchivingClearsThePinInTheSameWriteAndUnarchivingLeavesIt() throws {
        let (db, _) = try database()
        try db.setPinned(true, sessionID: "s")

        try db.setArchived(true, sessionID: "s")
        var state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertTrue(state.archived)
        XCTAssertFalse(state.pinned)

        try db.setPinned(true, sessionID: "s")
        try db.setArchived(false, sessionID: "s")
        state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertFalse(state.archived)
        XCTAssertTrue(state.pinned, "unarchiving must not touch the pin column")
    }

    /// Undo of an import deletes a row only while it says nothing but how the
    /// session joined; any later decision about the session keeps it.
    /// A join hands back its membership's incarnation; a leave that names
    /// an agent and incarnation removes only that membership.
    func testLeaveNarrowedToAMembershipSparesARejoin() throws {
        let db = try TempleDB.inMemory()
        let first = try XCTUnwrap(try db.join(sessionID: "r", via: .imported, agent: .claude))
        XCTAssertEqual(try db.join(sessionID: "r", via: .imported, agent: .claude), first, "a repeated join keeps it")
        XCTAssertEqual(try db.sessionState("r")?.incarnation, first)
        XCTAssertTrue(try db.leave(sessionID: "r", host: .local, agent: .claude, incarnation: first))
        let second = try XCTUnwrap(try db.join(sessionID: "r", via: .imported, agent: .codex))
        XCTAssertNotEqual(second, first)
        XCTAssertFalse(try db.leave(sessionID: "r", host: .local, agent: .claude, incarnation: first))
        XCTAssertFalse(try db.leave(sessionID: "r", host: .local, agent: .claude), "another agent's membership")
        XCTAssertFalse(try db.leave(sessionID: "r", host: .local, agent: .codex, incarnation: first), "an earlier membership")
        XCTAssertTrue(try db.leave(sessionID: "r", host: .local, agent: .codex, incarnation: second))
    }

    /// An import from another Temple carries its name and colour into a row
    /// it makes, never into one that was already Temple's, and its undo
    /// treats exactly those marks as part of the import
    /// (docs/designs/open-existing-sessions.md section 3).
    func testCarriedMarksGoOnlyIntoANewRowAndTheirUndoComparesThem() throws {
        let db = try TempleDB.inMemory()
        let host = HostID(rawValue: "mac-b")
        let marks = CarriedMarks(name: "Fix login", color: "blue")
        let receipt = try db.join(sessionID: "p", via: .imported, agent: .claude, core: SessionCore(host: host), carrying: marks)
        XCTAssertTrue(receipt.inserted)
        XCTAssertEqual(receipt.marks, marks)
        XCTAssertEqual(try db.onlySessionState("p")?.customName, "Fix login")
        XCTAssertEqual(try db.onlySessionState("p")?.color, "blue")
        XCTAssertFalse(try db.leave(sessionID: "p", host: host, agent: .claude, incarnation: receipt.incarnation),
                       "without the receipt's marks, they read as a rename")
        XCTAssertTrue(try db.leave(sessionID: "p", host: host, agent: .claude, incarnation: receipt.incarnation, marks: receipt.marks))

        // Renamed here after the import: kept.
        let again = try db.join(sessionID: "p", via: .imported, agent: .claude, core: SessionCore(host: host), carrying: marks)
        try db.setCustomName("Mine", sessionID: "p", host: host)
        XCTAssertFalse(try db.leave(sessionID: "p", host: host, agent: .claude, incarnation: again.incarnation, marks: again.marks))
        XCTAssertEqual(try db.onlySessionState("p")?.customName, "Mine")

        // Already Temple's (joined first by anything): its own marks stay,
        // a deliberate empty one included, and the receipt says nothing was written.
        try db.join(sessionID: "q", via: .opened, agent: .claude, core: SessionCore(host: host))
        let late = try db.join(sessionID: "q", via: .imported, agent: .claude, core: SessionCore(host: host), carrying: marks)
        XCTAssertFalse(late.inserted)
        XCTAssertEqual(late.marks, CarriedMarks(name: nil, color: nil))
        XCTAssertNil(try db.onlySessionState("q")?.customName)
        XCTAssertNil(try db.onlySessionState("q")?.color)

        // A refused join writes no marks.
        XCTAssertThrowsError(try db.join(sessionID: "q", via: .imported, agent: .codex, core: SessionCore(host: host), carrying: marks))
        XCTAssertNil(try db.onlySessionState("q")?.customName)

        // An empty mark is carried as it is, and compared exactly.
        let empty = try db.join(sessionID: "e", via: .imported, agent: .claude, core: SessionCore(host: host),
                                carrying: CarriedMarks(name: "", color: nil))
        XCTAssertEqual(try db.onlySessionState("e")?.customName, "")
        try db.setCustomName(nil, sessionID: "e", host: host)
        XCTAssertFalse(try db.leave(sessionID: "e", host: host, agent: .claude, incarnation: empty.incarnation, marks: empty.marks),
                       "a name cleared here since is a change the undo keeps")
    }

    func testLeaveDeletesOnlyAnUntouchedImportedRow() throws {
        let (db, _) = try database()
        try db.join(sessionID: "fresh", via: .imported, agent: .claude,
                    locator: TranscriptLocator(localURL: URL(fileURLWithPath: "/tmp/fresh.jsonl")))
        XCTAssertTrue(try db.leave(sessionID: "fresh", host: .local))
        XCTAssertNil(try db.sessionState("fresh"))
        XCTAssertFalse(try db.leave(sessionID: "fresh", host: .local), "nothing left to remove")

        let touches: [(String, (TempleDB, String) throws -> Void)] = [
            ("pinned", { try $0.setPinned(true, sessionID: $1) }),
            ("archived", { try $0.setArchived(true, sessionID: $1) }),
            ("named", { try $0.setCustomName("Mine", sessionID: $1) }),
            ("colored", { try $0.setColor("red", sessionID: $1) }),
            ("retitled", { try $0.setGeneratedTitle("Agent title", sessionID: $1, host: .local) }),
            ("opened", { try $0.recordOpened(sessionID: $1, host: .local) }),
            ("in a tab", { try $0.setOpenTabs(projectPath: "/p", sessionIDs: [$1]) }),
        ]
        for (name, touch) in touches {
            let id = "touched-\(name)"
            try db.join(sessionID: id, via: .imported)
            try touch(db, id)
            XCTAssertFalse(try db.leave(sessionID: id, host: .local), name)
            XCTAssertNotNil(try db.sessionState(id), "\(name): the row must stay")
        }

        // Only an import is undone: a session Temple started or resumed keeps its row.
        try db.join(sessionID: "opened", via: .opened)
        XCTAssertFalse(try db.leave(sessionID: "opened", host: .local))
        XCTAssertNotNil(try db.sessionState("opened"))
    }

    func testSessionColorRoundTripClearAndAutoCreate() throws {
        let (db, _) = try database()

        try db.setColor("blue", sessionID: "unseen")
        XCTAssertEqual(try db.sessionState("unseen")?.color, "blue")

        try db.setColor(nil, sessionID: "unseen")
        XCTAssertNil(try db.sessionState("unseen")?.color)
    }

    func testSessionColorMigrationIsIdempotentAcrossReopen() throws {
        let (db, path) = try database()
        try db.setCustomName("Existing state", sessionID: "s")
        XCTAssertNil(try db.sessionState("s")?.color)

        let reopened = try TempleDB(path: path)
        XCTAssertNil(try reopened.sessionState("s")?.color)
    }

    /// The agent's self-assigned title lives nowhere on disk — losing it on close
    /// would send a long session's row back to the prompt it opened with.
    func testGeneratedTitleSurvivesReopen() throws {
        let (db, path) = try database()
        try db.setGeneratedTitle("Fixing the shift+enter encoding", sessionID: "s", host: .local)
        XCTAssertEqual(try db.sessionState("s")?.generatedTitle, "Fixing the shift+enter encoding")

        let reopened = try TempleDB(path: path)
        XCTAssertEqual(try reopened.sessionState("s")?.generatedTitle, "Fixing the shift+enter encoding")
        // A rename is independent of it (the rename wins at display time).
        try reopened.setCustomName("Keyboard work", sessionID: "s")
        let state = try XCTUnwrap(reopened.sessionState("s"))
        XCTAssertEqual(state.customName, "Keyboard work")
        XCTAssertEqual(state.generatedTitle, "Fixing the shift+enter encoding")
    }

    func testUIStateRoundTripsAndSurvivesReopen() throws {
        let (db, path) = try database()
        try db.setUIState("detailOnly", for: "sidebarVisibility")
        XCTAssertEqual(try db.uiState("sidebarVisibility"), "detailOnly")
        XCTAssertEqual(try db.uiState(), ["sidebarVisibility": "detailOnly"])

        let reopened = try TempleDB(path: path)
        XCTAssertEqual(try reopened.uiState("sidebarVisibility"), "detailOnly")
    }

    /// A v0.5.0 file has activity dates filled from file modification times,
    /// which Temple quitting moves for every open tab. The first open by a
    /// later build clears them once, so fills from the last stamped entry
    /// write them again; after that a date is kept like any other. Archived
    /// rows, which nothing refills, keep theirs.
    func testFileTimeActivityIsForgottenOnceOnOpen() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .imported, core: SessionCore(lastActiveAt: Date(timeIntervalSince1970: 100)))
        try db.join(sessionID: "archived", via: .imported, core: SessionCore(lastActiveAt: Date(timeIntervalSince1970: 100)))
        try db.setArchived(true, sessionID: "archived")
        try v050(path)

        let upgraded = try TempleDB(path: path)
        XCTAssertNil(try upgraded.sessionState("s")?.lastActiveAt, "the file-time date is cleared")
        XCTAssertEqual(try upgraded.sessionState("archived")?.lastActiveAt, Date(timeIntervalSince1970: 100))
        XCTAssertEqual(try upgraded.fillCoreFields(sessionID: "s", host: .local, lastActiveAt: Date(timeIntervalSince1970: 50)),
                       .changed([.lastActiveAt]))

        let again = try TempleDB(path: path)
        XCTAssertEqual(try again.sessionState("s")?.lastActiveAt, Date(timeIntervalSince1970: 50), "once, not on every open")
        let level = try DatabaseQueue(path: path.path)
        XCTAssertEqual(try level.read { try Int.fetchOne($0, sql: "PRAGMA user_version") }, 1)
        try level.close()
    }

    /// Clearing a date must not shorten Temple's idle week (ADR-030): a row
    /// whose transcript never refills it is judged by the date it had.
    func testARepairedRowKeepsItsIdleWeekUntilItsDateRefills() throws {
        let (db, path) = try database()
        let recent = Date().addingTimeInterval(-86_400)
        let joinedLongAgo = Date().addingTimeInterval(-30 * 86_400)
        for id in ["gone", "refilled"] {
            try db.join(sessionID: id, via: .imported, core: SessionCore(directory: "/p", lastActiveAt: recent))
        }
        try v050(path, joinedAt: joinedLongAgo)

        let upgraded = try TempleDB(path: path)
        XCTAssertNil(try upgraded.sessionState("gone")?.lastActiveAt)
        let idleBefore = Date().addingTimeInterval(-7 * 86_400)
        // The engine filled one from a transcript last written long ago.
        try upgraded.fillCoreFields(sessionID: "refilled", host: .local, lastActiveAt: joinedLongAgo)
        let entries = try ["gone", "refilled"].map { AutoArchiveEntry(ref: try ref(upgraded, $0), reason: .folderMissing, directory: "/p") }
        XCTAssertEqual(try upgraded.autoArchive(entries, idleBefore: idleBefore).map(\.id), ["refilled"],
                       "the cleared date still protects; a refilled one is the row's own")
    }

    /// A file whose repair level is already up but has no table (an
    /// earlier build of this change) still gets one: archiving reads it.
    func testTheRepairTableExistsWhateverTheLevel() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .imported, core: SessionCore(directory: "/p"))
        let queue = try DatabaseQueue(path: path.path)
        try queue.write { try $0.execute(sql: "DROP TABLE activity_before_repair") }
        try queue.close()

        let reopened = try TempleDB(path: path)
        let entry = AutoArchiveEntry(ref: try ref(reopened, "s"), reason: .folderMissing, directory: "/p")
        XCTAssertEqual(try reopened.autoArchive([entry], idleBefore: Self.farFuture).map(\.id), ["s"])
    }

    /// What v0.5.0 leaves on disk: no repair recorded, and optionally rows
    /// joined at a given time.
    private func v050(_ path: URL, joinedAt: Date? = nil) throws {
        let queue = try DatabaseQueue(path: path.path)
        try queue.write { database in
            try database.execute(sql: "PRAGMA user_version = 0")
            try database.execute(sql: "DROP TABLE IF EXISTS activity_before_repair")
            if let joinedAt { try database.execute(sql: "UPDATE session_state SET joined_at = ?", arguments: [joinedAt]) }
        }
        try queue.close()
    }

    /// Clearing must DELETE the key, not store a stand-in: absence is how a
    /// value goes back to deferring to the shipped default.
    func testUIStateClearRemovesTheKey() throws {
        let (db, _) = try database()
        try db.setUIState("detailOnly", for: "sidebarVisibility")
        try db.setUIState(nil, for: "sidebarVisibility")
        XCTAssertNil(try db.uiState("sidebarVisibility"))
        XCTAssertTrue(try db.uiState().isEmpty)
    }

    /// The v6 and v7 tables have to appear on a database written before they
    /// existed — every real user's file is one of those.
    ///
    /// The older schemas are rebuilt here by hand rather than by opening a
    /// `TempleDB`: the production initializer runs the CURRENT migrator, so a
    /// database made that way already has every table and reopening it migrates
    /// nothing. This is the same trick as pinning a decoder with a fixture of
    /// the OLD JSON — the test has to start from data that predates the change
    /// or it proves nothing about it.
    func testNewTablesAreAddedFromEveryEarlierSchemaVersion() throws {
        // Not just the newest-but-one: a user who skipped a few releases
        // upgrades from whichever version they stopped at.
        for (index, start) in Self.legacyVersions.enumerated() {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("temple-db-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let path = directory.appendingPathComponent("temple.sqlite")
            paths.append(path)

            try Self.writeLegacyDatabase(at: path, upTo: start)
            // Sanity: the fixture really is missing what later migrations add,
            // so the assertions below are about the migration rather than a
            // table or column already there.
            let legacy = try DatabaseQueue(path: path.path)
            let hadTable = try legacy.read { try $0.tableExists("project_state") }
            if index < 6 { XCTAssertFalse(hadTable, "fixture at \(start) already had project_state") }
            let hadJoinedVia = try legacy.read { database in
                try database.columns(in: "session_state").contains { $0.name == "joined_via" }
            }
            if index < 7 { XCTAssertFalse(hadJoinedVia, "fixture at \(start) already had session_state.joined_via") }
            try legacy.close()

            let migrated = try TempleDB(path: path)
            if index >= 5 {
                XCTAssertEqual(try migrated.uiState("sidebarVisibility"), "all", "from \(start)")
            }
            try migrated.setUIState("detailOnly", for: "sidebarVisibility")
            XCTAssertEqual(try migrated.uiState("sidebarVisibility"), "detailOnly", "from \(start)")

            if index >= 6 {
                let seeded = try XCTUnwrap(migrated.projectStates().first, "from \(start)")
                XCTAssertEqual(seeded.path, "/p", "from \(start)")
                XCTAssertEqual(seeded.position, 7, "from \(start)")
            }
            try migrated.setProjectArchived(true, path: "/p")
            try migrated.setProjectOrder(["/p"])
            let projectState = try XCTUnwrap(migrated.projectStates().first, "from \(start)")
            XCTAssertEqual(projectState.path, "/p", "from \(start)")
            XCTAssertTrue(projectState.archived, "from \(start)")
            XCTAssertEqual(projectState.position, 0, "from \(start)")

            // Everything the old schema could hold has to come through
            // untouched — every column that existed at THIS starting version,
            // each seeded with a non-default value. A fixture of defaults would
            // let a migration that drops populated rows pass.
            let state = try XCTUnwrap(migrated.sessionState("s"), "from \(start)")
            XCTAssertEqual(state.customName, "Existing state", "from \(start)")
            XCTAssertEqual(state.lastOpenedAt, Self.seededDate, "from \(start)")
            XCTAssertTrue(state.pinned, "from \(start)")
            XCTAssertTrue(state.archived, "from \(start)")
            if index >= 2 { XCTAssertEqual(state.generatedTitle, "Agent title", "from \(start)") }
            if index >= 3 { XCTAssertEqual(state.color, "blue", "from \(start)") }
            XCTAssertEqual(state.title, index >= 2 ? "Agent title" : nil, "from \(start)")
            XCTAssertEqual(state.host, .local, "from \(start)")
            XCTAssertEqual(state.incarnation?.count, 32, "from \(start): the migration gives every row an incarnation")
            XCTAssertNil(state.directory, "from \(start)")
            XCTAssertNil(state.directorySource, "from \(start)")
            XCTAssertNil(state.lastActiveAt, "from \(start)")
            // Unknown, not guessed: nothing older says who started a session.
            XCTAssertEqual(state.joinedVia, index >= 7 ? .imported : nil, "from \(start)")
            XCTAssertEqual(state.joinedAt, index >= 7 ? Self.seededDate : nil, "from \(start)")
            XCTAssertEqual(state.agent, index >= 8 ? .codex : nil, "from \(start)")
            XCTAssertEqual(state.transcriptPath, index >= 8 ? "/transcript.jsonl" : nil, "from \(start)")
            // ...and a later join does not rewrite that history.
            try migrated.join(sessionID: "s", via: .opened)
            XCTAssertEqual(try migrated.sessionState("s")?.joinedVia, index >= 7 ? .imported : nil, "from \(start)")

            let tab = try XCTUnwrap(migrated.openTabRecords().first, "from \(start)")
            XCTAssertEqual(tab.sessionID, "s", "from \(start)")
            XCTAssertEqual(tab.projectPath, "/p", "from \(start)")
            XCTAssertEqual(tab.position, 3, "from \(start)")
            if index >= 1 {
                XCTAssertEqual(tab.agent, "codex", "from \(start)")
                XCTAssertEqual(tab.title, "Existing tab", "from \(start)")
            }
            if index >= 4 { XCTAssertTrue(tab.isActive, "from \(start)") }

            let process = try XCTUnwrap(migrated.liveProcesses().first, "from \(start)")
            XCTAssertEqual(process.pid, 4242, "from \(start)")
            XCTAssertEqual(process.sessionID, "s", "from \(start)")
            XCTAssertEqual(process.startedAt, Self.seededDate, "from \(start)")
        }
    }

    /// 2024-01-02 03:04:05 UTC, in both the form GRDB stores and the form it
    /// hands back, so the datetime columns are pinned to a real value rather
    /// than left null where a dropped write would look identical.
    private static let seededDate = Date(timeIntervalSince1970: 1_704_164_645)
    private static let seededDateLiteral = "2024-01-02 03:04:05.000"

    /// Every migration identifier that predates the newest one, oldest first.
    private static let legacyVersions = [
        "v1", "v2-open-tab-metadata", "v3-generated-title",
        "v4-session-color", "v5-open-tab-active", "v6-ui-state",
        "v7-project-state", "v8-session-join", "v9-session-transcript",
        "v10-session-core", "v11-session-incarnation", "v12-archive-provenance",
    ]

    /// The migrations older builds shipped, frozen as they spelled them:
    /// v1–v9 (the builds with no newer-schema guard), v10 to v12. Never
    /// edited to follow production — that is the point of a frozen copy.
    static func legacyMigrator(through last: String = "v12-archive-provenance") -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        var stop = false
        func register(_ identifier: String, _ migrate: @escaping (Database) throws -> Void) {
            guard !stop else { return }
            migrator.registerMigration(identifier, migrate: migrate)
            if identifier == last { stop = true }
        }
        register("v1") { database in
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
        register("v2-open-tab-metadata") { database in
            try database.alter(table: "open_tabs") { table in
                table.add(column: "agent", .text).notNull().defaults(to: "claude")
                table.add(column: "title", .text).notNull().defaults(to: "")
            }
        }
        register("v3-generated-title") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "generated_title", .text)
            }
        }
        register("v4-session-color") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "color", .text)
            }
        }
        register("v5-open-tab-active") { database in
            try database.alter(table: "open_tabs") { table in
                table.add(column: "active", .boolean).notNull().defaults(to: false)
            }
        }
        register("v6-ui-state") { database in
            try database.create(table: "ui_state") { table in
                table.column("key", .text).primaryKey()
                table.column("value", .text).notNull()
            }
        }

        register("v7-project-state") { database in
            try database.create(table: "project_state") { table in
                table.column("path", .text).primaryKey()
                table.column("archived", .boolean).notNull().defaults(to: false)
                table.column("position", .integer)
            }
        }

        register("v8-session-join") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "joined_via", .text)
                table.add(column: "joined_at", .datetime)
            }
        }
        register("v9-session-transcript") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "agent", .text)
                table.add(column: "transcript_path", .text)
            }
        }

        register("v10-session-core") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "host", .text).notNull().defaults(to: "")
                table.add(column: "directory", .text)
                table.add(column: "directory_source", .text)
                table.add(column: "title", .text)
                table.add(column: "last_active_at", .datetime)
            }
            try database.execute(sql: "UPDATE session_state SET title = generated_title WHERE title IS NULL")
        }

        register("v11-session-incarnation") { database in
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

        register("v12-archive-provenance") { database in
            try database.alter(table: "session_state") { table in
                table.add(column: "archive_reason", .text)
                table.add(column: "kept_at", .datetime)
                table.add(column: "archived_at", .datetime)
            }
        }
        return migrator
    }

    /// A database stopped at `target`: the frozen legacy migrations applied
    /// only up to that identifier, with GRDB's own bookkeeping and a row in
    /// each table so the migration has something to preserve.
    private static func writeLegacyDatabase(at path: URL, upTo target: String) throws {
        let migrator = legacyMigrator()
        let queue = try DatabaseQueue(path: path.path)
        try migrator.migrate(queue, upTo: target)
        // Seed every column that exists at this starting version, each with a
        // value distinguishable from its default — otherwise a v6 that dropped
        // populated rows would slip past a fixture full of zeroes and "".
        let reached = legacyVersions.prefix(through: legacyVersions.firstIndex(of: target)!)
        var sessionColumns = ["id": "'s'", "pinned": "1", "archived": "1",
                              "custom_name": "'Existing state'",
                              "last_opened_at": "'\(seededDateLiteral)'"]
        if reached.contains("v3-generated-title") { sessionColumns["generated_title"] = "'Agent title'" }
        if reached.contains("v4-session-color") { sessionColumns["color"] = "'blue'" }

        if reached.contains("v8-session-join") {
            sessionColumns["joined_via"] = "'imported'"
            sessionColumns["joined_at"] = "'\(seededDateLiteral)'"
        }
        if reached.contains("v9-session-transcript") {
            sessionColumns["agent"] = "'codex'"
            sessionColumns["transcript_path"] = "'/transcript.jsonl'"
        }

        var tabColumns = ["project_path": "'/p'", "session_id": "'s'", "position": "3"]
        if reached.contains("v2-open-tab-metadata") {
            tabColumns["agent"] = "'codex'"
            tabColumns["title"] = "'Existing tab'"
        }
        if reached.contains("v5-open-tab-active") { tabColumns["active"] = "1" }

        // process_registry has existed since v1 and nothing since has touched
        // it, which is exactly why it is easy to forget in a fixture.
        let processColumns = ["pid": "4242", "session_id": "'s'",
                              "started_at": "'\(seededDateLiteral)'"]

        var tables = [("session_state", sessionColumns),
                      ("open_tabs", tabColumns),
                      ("process_registry", processColumns)]
        if reached.contains("v6-ui-state") {
            tables.append(("ui_state", ["key": "'sidebarVisibility'", "value": "'all'"]))
        }
        if reached.contains("v7-project-state") {
            tables.append(("project_state", ["path": "'/p'", "archived": "0", "position": "7"]))
        }

        try queue.write { database in
            for (table, columns) in tables {
                let names = columns.keys.sorted()
                try database.execute(sql: """
                    INSERT INTO \(table) (\(names.joined(separator: ", ")))
                    VALUES (\(names.map { columns[$0]! }.joined(separator: ", ")))
                    """)
            }
        }
        try queue.close()
    }

    /// The first join is the one recorded: how, and when.
    func testJoinRecordsTheFirstJoinOnlyAndSurvivesReopen() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .created, at: Self.seededDate)
        try db.join(sessionID: "s", via: .opened, at: Self.seededDate.addingTimeInterval(60))
        try db.setCustomName("Named", sessionID: "s")

        let reopened = try TempleDB(path: path)
        let state = try XCTUnwrap(reopened.sessionState("s"))
        XCTAssertEqual(state.joinedVia, .created)
        XCTAssertEqual(state.joinedAt, Self.seededDate)
        XCTAssertEqual(state.customName, "Named")
    }

    /// A row written by a setter alone says nothing about how it joined, and a
    /// later join does not fill that in.
    func testJoinLeavesARowWrittenWithoutOneAlone() throws {
        let (db, _) = try database()
        try db.setPinned(true, sessionID: "s")
        try db.join(sessionID: "s", via: .imported)
        XCTAssertNil(try db.sessionState("s")?.joinedVia)
        XCTAssertEqual(try db.sessionState("s")?.pinned, true)
    }

    func testProjectStateRoundTripsArchivedAndOrder() throws {
        let (db, path) = try database()
        try db.setProjectArchived(true, path: "/p/a")
        try db.setProjectOrder(["/p/b", "/p/a", "/p/c"])

        let reopened = try TempleDB(path: path)
        let states = try reopened.projectStates()
        XCTAssertEqual(states.first { $0.path == "/p/a" }?.archived, true)
        XCTAssertEqual(states.first { $0.path == "/p/b" }?.archived, false)
        XCTAssertEqual(
            states.compactMap { state in state.position.map { ($0, state.path) } }
                .sorted { $0.0 < $1.0 }.map(\.1),
            ["/p/b", "/p/a", "/p/c"])
    }

    /// A path dropped from the order goes back to UNPLACED, not to the end:
    /// keeping a stale position would leave two projects claiming one slot the
    /// next time anything is written.
    func testSetProjectOrderClearsPositionsOfPathsNoLongerListed() throws {
        let (db, _) = try database()
        try db.setProjectArchived(true, path: "/p/a")
        try db.setProjectOrder(["/p/a", "/p/b"])
        try db.setProjectOrder(["/p/b"])

        let states = try db.projectStates()
        let a = try XCTUnwrap(states.first { $0.path == "/p/a" })
        XCTAssertNil(a.position)
        // Order is a separate axis from archived — clearing one must not
        // disturb the other.
        XCTAssertTrue(a.archived)
        XCTAssertEqual(states.first { $0.path == "/p/b" }?.position, 0)
    }

    func testOpenTabsPreserveOrder() throws {
        let (db, _) = try database()
        try db.setOpenTabs(projectPath: "/project", sessionIDs: ["a", "b", "c"])
        XCTAssertEqual(try db.openTabs(projectPath: "/project"), ["a", "b", "c"])
    }

    func testOpenTabRecordsPreserveAgentTitleAndPerProjectOrder() throws {
        let (db, _) = try database()
        try db.replaceOpenTabs([
            OpenTabRecord(projectPath: "/a", sessionID: "a1", position: 0,
                          agent: "claude", title: "First"),
            OpenTabRecord(projectPath: "/a", sessionID: "a2", position: 1,
                          agent: "codex", title: "Second"),
            OpenTabRecord(projectPath: "/b", sessionID: "b1", position: 0,
                          agent: "codex", title: "Other"),
        ])
        let records = try db.openTabRecords()
        XCTAssertEqual(records.map(\.sessionID), ["a1", "a2", "b1"])
        XCTAssertEqual(records.map(\.agent), ["claude", "codex", "codex"])
        XCTAssertEqual(records.map(\.title), ["First", "Second", "Other"])
    }

    func testProcessRegistrationAndRemoval() throws {
        let (db, _) = try database()
        try db.registerProcess(pid: 42, sessionID: "s", startedAt: Date(timeIntervalSince1970: 10))
        XCTAssertEqual(try db.liveProcesses().map(\.pid), [42])
        try db.unregisterProcess(pid: 42)
        XCTAssertTrue(try db.liveProcesses().isEmpty)
    }

    func testProcessRemovalBySessionID() throws {
        let (db, _) = try database()
        try db.registerProcess(pid: 42, sessionID: "remove")
        try db.registerProcess(pid: 43, sessionID: "keep")
        try db.unregisterProcess(sessionID: "remove")
        XCTAssertEqual(try db.liveProcesses().map(\.sessionID), ["keep"])
    }

    func testAllSessionStatesSupportOverlayCacheLoad() throws {
        let (db, _) = try database()
        try db.setPinned(true, sessionID: "pinned")
        try db.setCustomName("Renamed", sessionID: "named")
        let states = try db.sessionStates()
        XCTAssertEqual(Set(states.map(\.id)), ["pinned", "named"])
    }

    func testReopeningDatabasePreservesState() throws {
        let (db, path) = try database()
        try db.setCustomName("persisted", sessionID: "s")
        let reopened = try TempleDB(path: path)
        XCTAssertEqual(try reopened.sessionState("s")?.customName, "persisted")
    }

    func testDefaultPathShape() {
        // Checking the shipped spelling must not create the real state directory.
        XCTAssertTrue(TempleState.defaultDirectory.appendingPathComponent("temple.sqlite").path
            .hasSuffix("Library/Application Support/Temple/temple.sqlite"))
        let key = "TEMPLE_STATE_DIR"
        let saved = ProcessInfo.processInfo.environment[key]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("temple-default-path-\(UUID().uuidString)")
        defer {
            if let saved { setenv(key, saved, 1) } else { unsetenv(key) }
            try? FileManager.default.removeItem(at: root)
        }
        setenv(key, root.path, 1)
        XCTAssertEqual(TempleDB.defaultPath(), root.appendingPathComponent("temple.sqlite"))
    }
}

extension DBTests {
    func testReadOnlyV9RowsRemainReadableWithoutMigration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("temple-read-v9-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        paths.append(path)
        try Self.writeLegacyDatabase(at: path, upTo: "v9-session-transcript")
        let before = try Data(contentsOf: path)
        let reader = try TempleDB(readOnlyPath: path)
        XCTAssertEqual(try reader.sessionState("s")?.host, .local)
        XCTAssertNil(try reader.sessionState("s")?.incarnation, "a pre-v11 file has no membership identity")
        XCTAssertEqual(try reader.sessionStates().map(\.id), ["s"])
        XCTAssertEqual(try reader.sessionStates(host: .local).map(\.id), ["s"])
        XCTAssertTrue(try reader.sessionStates(host: HostID(rawValue: "remote")).isEmpty)
        XCTAssertEqual(try Data(contentsOf: path), before)
    }

    /// ADR-041 dropped the old writers' guarantee: `v14-session-host-key`
    /// keys a session by `(id, host)`, so an older build's join, keyed by
    /// the id alone, fails loudly rather than writing a row it can't name.
    /// (Older builds with the newer-schema guard refuse the file outright,
    /// and the migration waits for every other Temple to quit.)
    func testAnOldWritersIDOnlyJoinFailsOnV14InsteadOfWritingTheWrongRow() throws {
        let (_, path) = try database()
        let old = try DatabaseQueue(path: path.path)
        defer { try? old.close() }
        XCTAssertThrowsError(try old.write { db in
            try db.execute(sql: "INSERT INTO session_state (id, joined_via, joined_at) VALUES (?, ?, ?) ON CONFLICT(id) DO NOTHING",
                           arguments: ["old-import", "imported", Self.seededDate])
        })
        let reopened = try TempleDB(path: path)
        XCTAssertNil(try reopened.sessionState("old-import"))
    }

    func testTwoConnectionsOldThenNewReconcileTitle() throws {
        let (new, path) = try database()
        try new.setTitle("Initial", sessionID: "s", host: .local)
        let old = try DatabaseQueue(path: path.path)
        defer { try? old.close() }
        try old.write { db in
            try db.execute(sql: "UPDATE session_state SET generated_title = ? WHERE id = ?", arguments: ["Old process retitle", "s"])
        }
        // A7: no live reconcile on reads of an already-open connection.
        XCTAssertEqual(try new.sessionState("s")?.title, "Initial")
        let reopened = try TempleDB(path: path)
        XCTAssertEqual(try reopened.sessionState("s")?.title, "Old process retitle")
        XCTAssertEqual(try TempleDB(path: path).sessionState("s")?.title, "Old process retitle")
        try reopened.join(sessionID: "prompt", via: .imported)
        try reopened.fillCoreFields(sessionID: "prompt", host: .local, title: "First prompt")
        XCTAssertEqual(try TempleDB(path: path).sessionState("prompt")?.title, "First prompt")
        XCTAssertNil(try reopened.sessionState("prompt")?.generatedTitle)
    }

    func testASupersededDatabaseThrowsNewerSchemaAndIsNotWritten() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("temple-future-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        paths.append(path)
        // Start before v10 to prove the guard precedes both migration and reconcile.
        try Self.writeLegacyDatabase(at: path, upTo: "v9-session-transcript")
        let queue = try DatabaseQueue(path: path.path)
        try queue.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES ('future-unknown')")
        }
        try queue.close()
        let before = try Data(contentsOf: path)
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        for open in [{ try TempleDB(path: path) }, { try TempleDB(readOnlyPath: path) }] {
            XCTAssertThrowsError(try open()) { XCTAssertEqual($0 as? TempleDBError, .newerSchema) }
            XCTAssertEqual(try Data(contentsOf: path), before)
            let expectedFiles = Set(filesBefore).union(["temple.sqlite.migrate-lock"])
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), expectedFiles)
        }
    }

    /// A writer that crashed mid-transaction leaves a hot rollback journal.
    /// Only a connection with write access can roll it back; a read-only
    /// probe fails with SQLITE_READONLY_ROLLBACK, and when the open path ran
    /// one first, every later launch failed the same way — forever, because
    /// nothing else would ever roll the journal back.
    func testALeftoverHotJournalIsRolledBackAndTheDatabaseOpens() throws {
        let (seed, path) = try database()
        try seed.join(sessionID: "committed", via: .imported, core: SessionCore(title: "Kept"))
        let crashed = path.deletingLastPathComponent().appendingPathComponent("crashed.sqlite")
        let raw = try DatabaseQueue(path: path.path)
        try raw.inDatabase { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            try db.execute(sql: "UPDATE session_state SET title = 'Uncommitted' WHERE id = 'committed'")
            try db.execute(sql: "INSERT INTO session_state (id) VALUES ('uncommitted')")
            // The files as a crash at this instant would leave them.
            XCTAssertTrue(FileManager.default.fileExists(atPath: path.path + "-journal"))
            try FileManager.default.copyItem(atPath: path.path, toPath: crashed.path)
            try FileManager.default.copyItem(atPath: path.path + "-journal", toPath: crashed.path + "-journal")
            try db.execute(sql: "ROLLBACK")
        }
        try raw.close()
        try Self.markJournalSynced(URL(fileURLWithPath: crashed.path + "-journal"))
        XCTAssertThrowsError(try TempleDB(readOnlyPath: crashed), "the hazard: read-only cannot roll back")

        let reopened = try TempleDB(path: crashed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: crashed.path + "-journal"))
        XCTAssertEqual(try reopened.sessionStates().map(\.id), ["committed"])
        XCTAssertEqual(try reopened.sessionState("committed")?.title, "Kept")
        try reopened.join(sessionID: "after", via: .imported)
        XCTAssertEqual(try TempleDB(path: crashed).sessionStates().map(\.id), ["after", "committed"])
    }

    /// SQLite writes a journal header with its magic zeroed and fills it in
    /// when it syncs the journal at commit — the moment from which a crash
    /// leaves a hot journal. Copying mid-transaction catches the earlier
    /// state, so finish the header the way that sync would.
    private static func markJournalSynced(_ journal: URL) throws {
        var bytes = try Data(contentsOf: journal)
        func field(_ offset: Int) -> Int { bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) } }
        let sector = field(20), page = field(24)
        let records = UInt32((bytes.count - sector) / (page + 8))
        XCTAssertGreaterThan(records, 0)
        bytes.replaceSubrange(0..<8, with: [0xd9, 0xd5, 0x05, 0xf9, 0x20, 0xa1, 0x63, 0xd7])
        bytes.replaceSubrange(8..<12, with: withUnsafeBytes(of: records.bigEndian, Array.init))
        try bytes.write(to: journal)
    }

    /// An open that has nothing to migrate or reconcile takes no write lock,
    /// so another connection mid-write cannot fail this launch.
    func testAnUpToDateOpenSucceedsWhileAnotherConnectionHoldsAWriteLock() throws {
        let (seed, path) = try database()
        try seed.join(sessionID: "s", via: .imported)
        try seed.setTitle("Same", sessionID: "s", host: .local)
        let raw = try DatabaseQueue(path: path.path)
        try raw.inDatabase { db in
            try db.execute(sql: "BEGIN IMMEDIATE")
            defer { try? db.execute(sql: "ROLLBACK") }
            let started = Date()
            XCTAssertEqual(try TempleDB(path: path).sessionState("s")?.title, "Same")
            XCTAssertLessThan(Date().timeIntervalSince(started), TempleDB.busyTimeout)
        }
        try raw.close()
    }

    func testTheMigrationLockWaitIsBounded() throws {
        let (_, path) = try database()
        let fd = Darwin.open(path.path + ".migrate-lock", O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { flock(fd, LOCK_UN); Darwin.close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        var contended = 0
        XCTAssertThrowsError(try TempleDB(path: path, onMigrationLockContention: { contended += 1 }, lockTimeout: 0.1)) {
            XCTAssertEqual($0 as? TempleDBError, .migrationLockTimeout)
        }
        XCTAssertEqual(contended, 1)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        XCTAssertNoThrow(try TempleDB(path: path, onMigrationLockContention: nil, lockTimeout: 0.1))
    }

    /// v15: when a session began, filled from its transcript NULL-only like
    /// every core fact, by a join's core as by a fill.
    func testStartedAtIsFilledOnceFromTheTranscript() throws {
        let (db, _) = try database()
        try db.join(sessionID: "s", via: .imported)
        XCTAssertNil(try db.sessionState("s")?.startedAt)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, startedAt: Self.seededDate), .changed([.startedAt]))
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, startedAt: Date()), .unchanged)
        XCTAssertEqual(try db.sessionState("s")?.startedAt, Self.seededDate)
        XCTAssertTrue(try XCTUnwrap(db.sessionState("s")).missingCoreFields.isDisjoint(with: [.startedAt]))

        try db.join(sessionID: "j", via: .imported, agent: .claude,
                    core: SessionCore(directory: "/p", directorySource: .transcript, startedAt: Self.seededDate))
        XCTAssertEqual(try db.sessionState("j")?.startedAt, Self.seededDate)
    }

    func testCoreFillsNeverOverwriteAndLaunchDirectoryAlwaysWins() throws {
        let (db, _) = try database()
        try db.join(sessionID: "s", via: .imported)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, agent: .claude, directory: "/transcript", title: "Prompt", lastActiveAt: Self.seededDate),
                       .changed([.agent, .directory, .title, .lastActiveAt]))
        XCTAssertEqual(try db.sessionState("s")?.directorySource, .transcript)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, agent: .codex, directory: "/ignored", title: "Ignored", lastActiveAt: Date()), .unchanged)
        try db.observeLaunchDirectory(sessionID: "s", host: .local, "/launch-A")
        try db.observeLaunchDirectory(sessionID: "s", host: .local, "/launch-B")
        try db.fillCoreFields(sessionID: "s", host: .local, directory: "/transcript-C")
        let state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertEqual(state.directory, "/launch-B")
        XCTAssertEqual(state.directorySource, .tab)
        XCTAssertEqual(state.agent, .claude)
        XCTAssertEqual(state.title, "Prompt")
        XCTAssertEqual(state.lastActiveAt, Self.seededDate)
        XCTAssertNil(state.generatedTitle)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "absent", host: .local, title: "No row"), .ownershipMismatch)
        try db.observeLaunchDirectory(sessionID: "absent", host: .local, "/no-row")
        try db.touch(sessionID: "absent", host: .local)
        XCTAssertNil(try db.sessionState("absent"))
    }

    /// "Claude Code" is what a resumed Claude titled its tab before Temple
    /// ignored it, and twelve real rows kept it: a title that names nothing
    /// is filled like a missing one, by either path. A real title never is.
    func testAFillReplacesATitleThatNamesNothingAndNothingElse() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .opened, agent: .claude)
        try db.setTitle("✳ Claude Code", sessionID: "s", host: .local)
        XCTAssertTrue(try XCTUnwrap(db.sessionState("s")).missingCoreFields.contains(.title))
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, title: "Ghostty engine cache"), .changed([.title]))
        XCTAssertEqual(try db.sessionState("s")?.title, "Ghostty engine cache")
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, title: "Another"), .unchanged)
        XCTAssertEqual(try db.sessionState("s")?.title, "Ghostty engine cache")
        // The retitle went to both columns; the open-time reconcile copies
        // generated_title over title, so the repair must survive a reopen.
        XCTAssertNil(try db.sessionState("s")?.generatedTitle)
        XCTAssertEqual(try TempleDB(path: path).sessionState("s")?.title, "Ghostty engine cache")

        try db.join(sessionID: "j", via: .opened, agent: .claude)
        try db.setTitle("Claude Code", sessionID: "j", host: .local)
        try db.join(sessionID: "j", via: .opened, agent: .claude, core: SessionCore(directory: "/p", directorySource: .transcript, title: "Recorded"))
        XCTAssertEqual(try db.sessionState("j")?.title, "Recorded")
        XCTAssertNil(try db.sessionState("j")?.generatedTitle)
        try db.join(sessionID: "j", via: .opened, agent: .claude, core: SessionCore(title: "Later"))
        XCTAssertEqual(try db.sessionState("j")?.title, "Recorded")

        // A fact that names nothing itself fills nothing, and says so.
        try db.join(sessionID: "p", via: .opened, agent: .claude)
        try db.setTitle("Claude Code", sessionID: "p", host: .local)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "p", host: .local, title: "Claude Code"), .unchanged)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "p", host: .local, title: "✳ Claude Code"), .unchanged)

        // The words are Claude's: the same title on a Codex row is a title.
        try db.join(sessionID: "c", via: .opened, agent: .codex)
        try db.setTitle("Claude Code", sessionID: "c", host: .local)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "c", host: .local, title: "Prompt"), .unchanged)
        XCTAssertEqual(try db.sessionState("c")?.title, "Claude Code")
    }

    /// The engine asks whether facts could change a row the way the fill
    /// judges it: against the row's folder, so "claude: <folder>" from a
    /// transcript in another folder is a title, and one in the row's is not.
    func testFactsWouldChangeATitleOnlyWhereTheFillWould() throws {
        let locator = TranscriptLocator(host: .local, path: "/t/s.jsonl")
        func facts(_ title: String, cwd: String) -> AuthorizedFacts {
            AuthorizedFacts(authorization: .init(runEpoch: 1, opRevision: 1, incarnation: "i"),
                locator: locator, agent: .claude, signature: TranscriptSignature(modifiedAt: Date(), size: 1, identity: 1),
                coverage: 1, sharedRevision: nil,
                summary: TranscriptSummary(id: "s", agent: .claude, locator: locator, modifiedAt: Date(), cwd: cwd, firstPrompt: title))
        }
        let row = SessionState(id: "s", pinned: false, archived: false, customName: nil, color: nil, generatedTitle: nil,
            lastOpenedAt: nil, joinedVia: .opened, joinedAt: nil, agent: .claude, transcriptPath: locator.path,
            directory: "/work/new", title: "Claude Code", lastActiveAt: Date(), startedAt: Date())
        XCTAssertTrue(facts("claude: old", cwd: "/work/old").wouldChange(row))
        XCTAssertFalse(facts("claude: new", cwd: "/work/new").wouldChange(row))
        XCTAssertFalse(facts("✳ Claude Code", cwd: "/work/new").wouldChange(row))
        XCTAssertTrue(facts("Fix the parser", cwd: "/work/new").wouldChange(row))
    }

    func testJoinCoreIsNullOnlyAndHostQueriesAreScoped() throws {
        let (db, _) = try database()
        let remote = HostID(rawValue: "remote-alias")
        try db.join(sessionID: "remote", via: .imported, core: SessionCore(host: remote, directory: "/A", directorySource: .transcript, title: "A", lastActiveAt: Self.seededDate))
        try db.join(sessionID: "remote", via: .opened, core: SessionCore(host: remote, directory: "/B", directorySource: .tab, title: "B", lastActiveAt: Date()))
        let state = try XCTUnwrap(db.onlySessionState("remote"))
        XCTAssertEqual(try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state)), state)
        XCTAssertEqual(state.host, remote)
        XCTAssertEqual(state.directory, "/A")
        XCTAssertEqual(state.directorySource, .transcript)
        XCTAssertEqual(state.title, "A")
        XCTAssertEqual(state.lastActiveAt, Self.seededDate)
        XCTAssertEqual(state.joinedVia, .imported)
        try db.join(sessionID: "local", via: .created)
        try db.join(sessionID: "local", via: .opened, core: SessionCore(directory: "/local", directorySource: .tab, title: "Local"))
        XCTAssertEqual(try db.onlySessionState("local")?.directory, "/local")
        XCTAssertEqual(try db.sessionStates(host: .local).map(\.id), ["local"])
        XCTAssertEqual(try db.sessionStates(host: remote).map(\.id), ["remote"])
        XCTAssertEqual(try db.sessionStates().count, 2)
    }

    func testTouchIsMonotonic() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .created)
        // Dates remain GRDB datetime values, including the NULL case.
        let early = Date(timeIntervalSince1970: -100)
        let late = Self.seededDate
        try db.touch(sessionID: "s", host: .local, at: early)
        XCTAssertEqual(try db.sessionState("s")?.lastActiveAt, early)
        try db.touch(sessionID: "s", host: .local, at: late)
        try db.touch(sessionID: "s", host: .local, at: early)
        try db.touch(sessionID: "s", host: .local, at: late)
        XCTAssertEqual(try TempleDB(path: path).sessionState("s")?.lastActiveAt, late)
    }

    func testLeaveAllowsUndoOfATitledImportButNotARetitledOrOpenedOne() throws {
        let (db, _) = try database()
        try db.join(sessionID: "filled", via: .imported, core: SessionCore(directory: "/p", directorySource: .transcript, title: "Prompt"))
        try db.fillCoreFields(sessionID: "filled", host: .local, lastActiveAt: Self.seededDate)
        XCTAssertTrue(try db.leave(sessionID: "filled", host: .local))
        try db.join(sessionID: "retitled", via: .imported)
        try db.setTitle("Agent title", sessionID: "retitled", host: .local)
        XCTAssertFalse(try db.leave(sessionID: "retitled", host: .local))
        try db.join(sessionID: "opened", via: .imported)
        try db.recordOpened(sessionID: "opened", host: .local)
        XCTAssertFalse(try db.leave(sessionID: "opened", host: .local))
    }

    func testSessionStateDecodesV9Fixture() throws {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/session-state-v9.json")
        let state = try JSONDecoder().decode(SessionState.self, from: Data(contentsOf: fixture))
        XCTAssertEqual(state.id, "legacy-v9")
        XCTAssertTrue(state.pinned)
        XCTAssertFalse(state.archived)
        XCTAssertEqual(state.customName, "Kept name")
        XCTAssertEqual(state.color, "blue")
        XCTAssertEqual(state.generatedTitle, "Agent title")
        XCTAssertEqual(state.lastOpenedAt, Date(timeIntervalSinceReferenceDate: 123))
        XCTAssertEqual(state.joinedVia, .imported)
        XCTAssertEqual(state.joinedAt, Date(timeIntervalSinceReferenceDate: 100))
        XCTAssertEqual(state.agent, .codex)
        XCTAssertEqual(state.transcriptPath, "/old/transcript.jsonl")
        XCTAssertEqual(state.host, .local)
        XCTAssertNil(state.directory)
        XCTAssertNil(state.directorySource)
        XCTAssertNil(state.title)
        XCTAssertNil(state.lastActiveAt)
        XCTAssertEqual(try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(state)), state)
    }

    func testMigrationLockWaitsForConcurrentUnknownMigrationBeforeOpening() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("temple-migration-race-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        paths.append(path)
        try Self.writeLegacyDatabase(at: path, upTo: "v9-session-transcript")
        let before = try Data(contentsOf: path)

        // A separate descriptor/connection plays the future migrator. BSD flock
        // ownership follows the open descriptor, so it also excludes this process's
        // second opener, exactly as it would an opener in another process.
        let fd = Darwin.open(path.path + ".migrate-lock", O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { flock(fd, LOCK_UN); Darwin.close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        let contended = DispatchSemaphore(value: 0)
        let completed = expectation(description: "waiting opener rejects newer schema")
        DispatchQueue.global().async {
            defer { completed.fulfill() }
            do {
                _ = try TempleDB(path: path, onMigrationLockContention: { contended.signal() })
                XCTFail("opener accepted an unknown migration")
            } catch {
                XCTAssertEqual(error as? TempleDBError, .newerSchema)
            }
        }
        // The signal comes from an actual EWOULDBLOCK, not a sleep or a guess
        // that the other thread has been scheduled far enough into the opener.
        guard contended.wait(timeout: .now() + 3) == .success else {
            XCTFail("opener did not contend on the migration lock")
            return
        }
        XCTAssertEqual(try Data(contentsOf: path), before, "no migration or reconcile before acquiring the lock")
        let future = try DatabaseQueue(path: path.path)
        try future.write { db in
            try db.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES ('future-unknown')")
        }
        try future.close()
        let afterFutureCommit = try Data(contentsOf: path)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        wait(for: [completed], timeout: 3)
        XCTAssertEqual(try Data(contentsOf: path), afterFutureCommit, "rejected opener must write nothing")
        // A failed open must release its lock as well.
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
    }

    func testRowObserversReadOriginatingConnectionForEveryMutationAndIgnoreNoOps() throws {
        let (db, _) = try database()
        let recorder = RowChangeRecorder()
        let token = recorder.observe(db)
        defer { db.removeRowChangeObserver(token) }
        let transcript = URL(fileURLWithPath: "/transcript")
        let mutations: [(String, () throws -> Void)] = [
            ("join", { try db.join(sessionID: "s", via: .imported) }),
            ("join core", { try db.join(sessionID: "s", via: .imported, core: SessionCore(directory: "/core", directorySource: .transcript)) }),
            ("join hint", { try db.join(sessionID: "s", via: .imported, agent: .claude, locator: TranscriptLocator(localURL: transcript)) }),
            ("pin", { try db.setPinned(true, sessionID: "s") }),
            ("archive clears pin", { try db.setArchived(true, sessionID: "s") }),
            ("pin archived row", { try db.setPinned(true, sessionID: "s") }),
            ("same archive clears new pin", { try db.setArchived(true, sessionID: "s") }),
            ("unarchive", { try db.setArchived(false, sessionID: "s") }),
            ("custom name", { try db.setCustomName("Name", sessionID: "s") }),
            ("clear custom name", { try db.setCustomName(nil, sessionID: "s") }),
            ("color", { try db.setColor("blue", sessionID: "s") }),
            ("clear color", { try db.setColor(nil, sessionID: "s") }),
            ("opened", { try db.recordOpened(sessionID: "s", host: .local, at: Self.seededDate) }),
            ("hint", { try db.updateTranscriptHint(sessionID: "s", agent: .codex, locator: TranscriptLocator(localURL: transcript)) }),
            ("fill", { try db.fillCoreFields(sessionID: "s", host: .local, title: "Prompt", lastActiveAt: Self.seededDate) }),
            ("title dual write", { try db.setTitle("Prompt", sessionID: "s", host: .local) }),
            ("clear title", { try db.setTitle(nil, sessionID: "s", host: .local) }),
            ("legacy title setter", { try db.setGeneratedTitle("Agent", sessionID: "s", host: .local) }),
            ("launch directory", { try db.observeLaunchDirectory(sessionID: "s", host: .local, "/launch") }),
            ("touch", { try db.touch(sessionID: "s", host: .local, at: Self.seededDate.addingTimeInterval(1)) }),
        ]
        for (name, mutate) in mutations {
            let count = recorder.events.count
            try mutate()
            XCTAssertEqual(recorder.events.count, count + 1, name)
            XCTAssertEqual(recorder.events.last?.id, "s", name)
            XCTAssertEqual(recorder.events.last?.state, try db.sessionState("s"), name)
            try mutate()
            XCTAssertEqual(recorder.events.count, count + 1, "no-op \(name)")
        }
        var count = recorder.events.count
        try db.touch(sessionID: "s", host: .local, at: Self.seededDate) // older timestamp
        XCTAssertFalse(try db.leave(sessionID: "s", host: .local)) // opened/retitled row
        try db.updateTranscriptHint(sessionID: "absent", agent: .claude, locator: TranscriptLocator(localURL: transcript))
        try db.observeLaunchDirectory(sessionID: "absent", host: .local, "/launch")
        try db.touch(sessionID: "absent", host: .local)
        try db.fillCoreFields(sessionID: "absent", host: .local, title: "Unknown")
        XCTAssertEqual(recorder.events.count, count)

        try db.join(sessionID: "removable", via: .imported)
        count += 1
        XCTAssertEqual(recorder.events.count, count)
        XCTAssertTrue(try db.leave(sessionID: "removable", host: .local))
        XCTAssertEqual(recorder.events.count, count + 1)
        XCTAssertEqual(recorder.events.last?.id, "removable")
        XCTAssertNil(recorder.events.last?.state)
        XCTAssertFalse(try db.leave(sessionID: "removable", host: .local))
        XCTAssertEqual(recorder.events.count, count + 1)

        db.removeRowChangeObserver(token)
        try db.setTitle("After removal", sessionID: "s", host: .local)
        XCTAssertEqual(recorder.events.count, count + 1)
    }

    func testCreatingRowsThroughSettersNotifiesOnceWithTheFinalState() throws {
        let db = try TempleDB.inMemory()
        let recorder = RowChangeRecorder()
        let token = recorder.observe(db)
        defer { db.removeRowChangeObserver(token) }
        let setters: [(String, () throws -> Void)] = [
            ("pin", { try db.setPinned(true, sessionID: "pin") }),
            ("archive", { try db.setArchived(true, sessionID: "archive") }),
            ("name", { try db.setCustomName("Name", sessionID: "name") }),
            ("color", { try db.setColor("blue", sessionID: "color") }),
            ("opened", { try db.recordOpened(sessionID: "opened", host: .local, at: Self.seededDate) }),
            ("title", { try db.setTitle("Title", sessionID: "title", host: .local) }),
            // Inserting a row with default values is still a membership change.
            ("default", { try db.setPinned(false, sessionID: "default") }),
        ]
        for (id, set) in setters {
            let count = recorder.events.count
            try set()
            XCTAssertEqual(recorder.events.count, count + 1, id)
            XCTAssertEqual(recorder.events.last?.state, try db.sessionState(id), id)
            try set()
            XCTAssertEqual(recorder.events.count, count + 1, "no-op \(id)")
        }
    }

    func testFailedSessionRowMutationsNeverNotify() throws {
        let queue = try DatabaseQueue()
        let db = try TempleDB(database: queue)
        try db.join(sessionID: "s", via: .imported)
        let before = try db.sessionStates()
        // Abort actual writes, including after a setter's provisional INSERT.
        // This tests rollback, not just a readonly failure before work begins.
        try queue.write { database in
            try database.execute(sql: """
                CREATE TRIGGER reject_update BEFORE UPDATE ON session_state
                BEGIN SELECT RAISE(ABORT, 'test rejects update'); END;
                CREATE TRIGGER reject_delete BEFORE DELETE ON session_state
                BEGIN SELECT RAISE(ABORT, 'test rejects delete'); END;
                """)
        }
        let recorder = RowChangeRecorder()
        let token = recorder.observe(db)
        defer { db.removeRowChangeObserver(token) }
        let joins = RowChangeRecorder()
        let joinToken = db.observeJoins { key, _ in joins.append(id: key.id, state: try! db.sessionState(key.id, host: key.host)) }
        defer { db.removeJoinObserver(joinToken) }
        let failures: [(String, () throws -> Void)] = [
            ("pin insertion rolls back", { try db.setPinned(true, sessionID: "new-pin") }),
            ("archive insertion rolls back", { try db.setArchived(true, sessionID: "new-archive") }),
            ("name insertion rolls back", { try db.setCustomName("Name", sessionID: "new-name") }),
            ("color insertion rolls back", { try db.setColor("blue", sessionID: "new-color") }),
            ("opened insertion rolls back", { try db.recordOpened(sessionID: "new-opened", host: .local) }),
            ("title insertion rolls back", { try db.setTitle("Title", sessionID: "new-title", host: .local) }),
            ("pin existing", { try db.setPinned(true, sessionID: "s") }),
            ("archive existing", { try db.setArchived(true, sessionID: "s") }),
            ("name existing", { try db.setCustomName("Name", sessionID: "s") }),
            ("color existing", { try db.setColor("blue", sessionID: "s") }),
            ("opened existing", { try db.recordOpened(sessionID: "s", host: .local) }),
            ("title existing", { try db.setTitle("Title", sessionID: "s", host: .local) }),
            ("legacy title", { try db.setGeneratedTitle("Title", sessionID: "s", host: .local) }),
            ("hint", { try db.updateTranscriptHint(sessionID: "s", agent: .claude, locator: TranscriptLocator(localURL: URL(fileURLWithPath: "/hint"))) }),
            ("leave", { _ = try db.leave(sessionID: "s", host: .local) }),
            ("launch directory", { try db.observeLaunchDirectory(sessionID: "s", host: .local, "/launch") }),
            ("touch", { try db.touch(sessionID: "s", host: .local) }),
            ("fill", { try db.fillCoreFields(sessionID: "s", host: .local, title: "Prompt") }),
            ("join core", { try db.join(sessionID: "s", via: .imported, core: SessionCore(title: "Prompt")) }),
            ("join insertion rolls back", { try db.join(sessionID: "new-join", via: .created, core: SessionCore(title: "Prompt")) }),
        ]
        for (name, mutate) in failures {
            XCTAssertThrowsError(try mutate(), name)
            XCTAssertTrue(recorder.events.isEmpty, name)
            XCTAssertTrue(joins.events.isEmpty, name)
            XCTAssertEqual(try db.sessionStates(), before, name)
        }
        try queue.write { database in
            try database.execute(sql: "CREATE TRIGGER reject_insert BEFORE INSERT ON session_state BEGIN SELECT RAISE(ABORT, 'test rejects insert'); END")
        }
        XCTAssertThrowsError(try db.join(sessionID: "new-plain-join", via: .created))
        XCTAssertTrue(recorder.events.isEmpty)
        XCTAssertTrue(joins.events.isEmpty)
    }
}

private final class RowChangeRecorder: @unchecked Sendable {
    struct Event {
        let id: String
        let state: SessionState?
    }
    private let lock = NSLock()
    private var storedEvents: [Event] = []
    var events: [Event] { lock.lock(); defer { lock.unlock() }; return storedEvents }

    func append(id: String, state: SessionState?) {
        lock.lock(); defer { lock.unlock() }
        storedEvents.append(Event(id: id, state: state))
    }

    func observe(_ db: TempleDB) -> UUID {
        db.observeRowChanges { key in
            // Reading the ORIGINATING connection fails if this callback still
            // runs on its writer queue. Register/remove also re-enters the
            // observer mutex, proving that lock is not held during delivery.
            let state = try! db.sessionState(key.id, host: key.host)
            let temporary = db.observeRowChanges { _ in }
            db.removeRowChangeObserver(temporary)
            self.append(id: key.id, state: state)
        }
    }
}

// MARK: - Host guards, membership identity, frozen migrators (Track B 0b)

extension DBTests {
    private func observed(_ db: TempleDB) -> () -> (joins: [String], rows: [String], leaves: [String]) {
        let box = ObservationBox()
        _ = db.observeJoins { key, _ in box.append(.joins, key.host.isLocal ? key.id : "\(key.host.rawValue)/\(key.id)") }
        _ = db.observeRowChanges { key in box.append(.rows, key.host.isLocal ? key.id : "\(key.host.rawValue)/\(key.id)") }
        _ = db.observeLeaves { key in box.append(.leaves, key.host.isLocal ? key.id : "\(key.host.rawValue)/\(key.id)") }
        return { box.snapshot() }
    }

    /// ADR-041: a session is its id on a host. The same id joined on
    /// another host (a transcript copied there) is a second session with its
    /// own row, membership and facts; the first is not touched.
    func testJoinOnAnotherHostIsASecondSessionAndLeavesTheFirstAlone() throws {
        let (db, _) = try database()
        let remote = HostID(rawValue: "box")
        try db.join(sessionID: "s", via: .opened, agent: .claude, core: SessionCore(title: "Local"))
        try db.setPinned(true, sessionID: "s")
        let before = try XCTUnwrap(db.sessionState("s"))
        let events = observed(db)
        try db.join(sessionID: "s", via: .imported, agent: .codex,
                    locator: TranscriptLocator(host: remote, path: "/r/x.jsonl"),
                    core: SessionCore(host: remote, directory: "/r", directorySource: .transcript,
                                      title: "Remote", lastActiveAt: Date()))
        XCTAssertEqual(try db.sessionState("s"), before, "this Mac's session is untouched")
        let copy = try XCTUnwrap(db.sessionState("s", host: remote))
        XCTAssertEqual(copy.agent, .codex, "each host's row names its own agent")
        XCTAssertEqual(copy.title, "Remote")
        XCTAssertEqual(copy.directory, "/r")
        XCTAssertFalse(copy.pinned, "marks are per session, not per id")
        XCTAssertNotEqual(copy.incarnation, before.incarnation)
        XCTAssertEqual(events().joins, ["box/s"])
        XCTAssertEqual(Set(try db.sessionStates(id: "s").map(\.host)), [.local, remote])
        // Writes name one session: the other host's row never moves with it.
        try db.setCustomName("Mine", sessionID: "s", host: remote)
        try db.setArchived(true, sessionID: "s", host: remote)
        try db.touch(sessionID: "s", host: remote, at: Date(timeIntervalSince1970: 9_999_999_999))
        try db.setTitle("Retitled", sessionID: "s", host: remote)
        XCTAssertEqual(try db.sessionState("s"), before)
        XCTAssertEqual(try db.sessionState("s", host: remote)?.customName, "Mine")
        // A locator on another host than the core is a caller error, refused before any write.
        XCTAssertThrowsError(try db.join(sessionID: "t", via: .imported, locator: TranscriptLocator(host: remote, path: "/x"))) {
            XCTAssertEqual($0 as? TempleDBError, .locatorHostMismatch)
        }
        XCTAssertNil(try db.sessionState("t"))
    }

    func testJoinRefusesAnotherAgentWhileAnAgentlessRowTakesTheIncomingOne() throws {
        let (db, _) = try database()
        try db.join(sessionID: "known", via: .opened, agent: .claude)
        XCTAssertThrowsError(try db.join(sessionID: "known", via: .imported, agent: .codex)) {
            XCTAssertEqual($0 as? TempleDBError, .agentConflict(existing: .claude))
        }
        XCTAssertEqual(try db.sessionState("known")?.agent, .claude)
        // Same agent, or no agent offered: an ordinary repeated join.
        try db.join(sessionID: "known", via: .imported, agent: .claude)
        try db.join(sessionID: "known", via: .imported)
        // A legacy row with no agent takes the first one offered, in either order.
        try db.setPinned(true, sessionID: "legacy")
        try db.join(sessionID: "legacy", via: .opened, agent: .codex)
        XCTAssertEqual(try db.sessionState("legacy")?.agent, .codex)
        XCTAssertThrowsError(try db.join(sessionID: "legacy", via: .opened, agent: .claude))
    }

    /// Two processes importing one id from two hosts at once: two sessions,
    /// one row each, both joined (ADR-041).
    func testConcurrentJoinsFromTwoHostsYieldOneRowPerHost() throws {
        let (first, path) = try database()
        let second = try TempleDB(path: path)
        for round in 0..<20 {
            let id = "race-\(round)"
            let results = ResultBox()
            let group = DispatchGroup()
            for (db, host) in [(first, HostID.local), (second, HostID(rawValue: "box"))] {
                group.enter()
                DispatchQueue.global().async {
                    defer { group.leave() }
                    do { try db.join(sessionID: id, via: .imported, core: SessionCore(host: host)); results.add("joined") }
                    catch { results.add("error: \(error)") }
                }
            }
            group.wait()
            XCTAssertEqual(results.values.sorted(), ["joined", "joined"], id)
            XCTAssertNotNil(try first.sessionState(id))
            XCTAssertNotNil(try first.sessionState(id, host: HostID(rawValue: "box")))
        }
    }

    /// ADR-038: the sweep's drop names a membership and goes only while the
    /// row still says nothing beyond its creation and is idle past the
    /// cutoff; everything a person did, a transcript on record, an open
    /// tab, another way in, or a membership replaced since keeps it.
    func testDiscardNeverStartedGoesOnlyForAnUntouchedIdleCreation() throws {
        let (db, queue) = try rawDatabase()
        let idle = Date(timeIntervalSince1970: 1_900_000_000)
        let ids = ["plain", "imported", "pinned", "named", "coloured", "opened", "seen", "open-tab", "recent", "replaced",
                   "kept", "reasoned"]
        for id in ids {
            try db.join(sessionID: id, via: id == "imported" ? .imported : .created, agent: .claude,
                        locator: id == "seen" ? TranscriptLocator(host: .local, path: "/x/seen.jsonl") : nil,
                        core: SessionCore(host: .local))
        }
        try db.setPinned(true, sessionID: "pinned")
        try db.setCustomName("Mine", sessionID: "named")
        try db.setColor("red", sessionID: "coloured")
        try db.recordOpened(sessionID: "opened", host: .local, at: idle.addingTimeInterval(-1))
        try db.setOpenTabs(projectPath: "/p", sessionIDs: ["open-tab"])
        try db.touch(sessionID: "recent", host: .local, at: idle.addingTimeInterval(1))
        // A person's restore (kept), and an older build's restore of
        // Temple's archive (the reason left on an unarchived row).
        try db.setArchived(true, sessionID: "kept")
        try db.setArchived(false, sessionID: "kept", at: idle.addingTimeInterval(-1))
        try queue.write {
            try $0.execute(sql: "UPDATE session_state SET archive_reason = 'transcript_missing' WHERE id = 'reasoned'")
        }
        func ref(_ id: String, incarnation: String? = nil) throws -> MembershipRef {
            let state = try XCTUnwrap(db.sessionState(id))
            return MembershipRef(id: id, host: state.host, incarnation: try incarnation ?? XCTUnwrap(state.incarnation))
        }
        // "replaced" is as eligible as "plain", but named by a membership it
        // no longer has: a row that left and joined again is another session.
        let refs = try ids.map { try ref($0, incarnation: $0 == "replaced" ? "stale" : nil) }
        let events = observed(db)
        XCTAssertEqual(try db.discardNeverStarted(refs, idleBefore: idle).map(\.id), ["plain"])
        XCTAssertNil(try db.sessionState("plain"))
        for id in ids.dropFirst() { XCTAssertNotNil(try db.sessionState(id), id) }
        XCTAssertEqual(events().leaves, ["plain"], "the drop is a leave")
        XCTAssertEqual(try db.discardNeverStarted([], idleBefore: idle).map(\.id), [])
        // The tab's close: the same boundary without the idle cutoff.
        XCTAssertTrue(try db.discardUnstartedCreation(ref("recent")))
        XCTAssertFalse(try db.discardUnstartedCreation(ref("opened")), "opened from History: a person's")
        XCTAssertFalse(try db.discardUnstartedCreation(ref("replaced", incarnation: "stale")))
    }

    func testEveryGuardedWriteTouchesOnlyTheOwningHostsRow() throws {
        let (db, _) = try database()
        let remote = HostID(rawValue: "box")
        try db.join(sessionID: "r", via: .imported, core: SessionCore(host: remote))
        let untouched = try XCTUnwrap(db.onlySessionState("r"))
        let events = observed(db)
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        // Writes for this Mac's session "r" (none exists) never reach the box's.
        try db.touch(sessionID: "r", host: .local, at: date)
        try db.observeLaunchDirectory(sessionID: "r", host: .local, "/local")
        XCTAssertEqual(try db.fillCoreFields(sessionID: "r", host: .local, agent: .claude, directory: "/d", title: "T", lastActiveAt: date), .ownershipMismatch)
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "r", agent: .claude, locator: TranscriptLocator(host: .local, path: "/x.jsonl")), .ownershipMismatch)
        XCTAssertFalse(try db.discardUnstartedCreation(MembershipRef(id: "r", host: .local, incarnation: try XCTUnwrap(untouched.incarnation))))
        XCTAssertFalse(try db.leave(sessionID: "r", host: .local))
        XCTAssertEqual(try db.onlySessionState("r"), untouched)
        XCTAssertTrue(events().rows.isEmpty && events().leaves.isEmpty, "rejected writes notify nobody")

        try db.touch(sessionID: "r", host: remote, at: date)
        try db.setTitle("Right host", sessionID: "r", host: remote)
        try db.observeLaunchDirectory(sessionID: "r", host: remote, "/remote")
        XCTAssertEqual(try db.fillCoreFields(sessionID: "r", host: remote, agent: .codex, title: "ignored"), .changed([.agent]))
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "r", agent: .codex, locator: TranscriptLocator(host: remote, path: "/r.jsonl")), .changed([]))
        let state = try XCTUnwrap(db.onlySessionState("r"))
        XCTAssertEqual(state.lastActiveAt, date)
        XCTAssertEqual(state.title, "Right host")
        XCTAssertEqual(state.directory, "/remote")
        XCTAssertEqual(state.transcriptPath, "/r.jsonl")
        XCTAssertEqual(state.agent, .codex)
        try db.recordOpened(sessionID: "r", host: remote, at: date)
        XCTAssertFalse(try db.leave(sessionID: "r", host: remote), "opened since: kept")
    }

    /// A remote Discard's disposition is one transaction under (id, host,
    /// incarnation): the membership it was chosen for goes (or, made the
    /// user's, is archived); one replaced through another connection is
    /// left alone, whatever this connection last saw.
    func testRemoteDiscardActsOnlyOnTheMembershipItWasChosenFor() throws {
        let (db, path) = try database()
        let remote = HostID(rawValue: "ssh:box")
        let core = SessionCore(host: remote)
        try db.join(sessionID: "plain", via: .created, core: core)
        try db.join(sessionID: "named", via: .created, core: core)
        try db.setCustomName("Mine", sessionID: "named", host: remote)
        try db.join(sessionID: "replaced", via: .created, core: core)
        let plain = try XCTUnwrap(db.onlySessionState("plain")?.incarnation)
        let named = try XCTUnwrap(db.onlySessionState("named")?.incarnation)
        let stale = try XCTUnwrap(db.onlySessionState("replaced")?.incarnation)

        // Another connection replaces one membership: it leaves and joins again.
        let raw = try DatabaseQueue(path: path.path)
        try raw.write { try $0.execute(sql: "DELETE FROM session_state WHERE id = 'replaced'") }
        let other = try TempleDB(path: path)
        try other.join(sessionID: "replaced", via: .created, core: core)
        let fresh = try XCTUnwrap(other.sessionState("replaced", host: remote)?.incarnation)
        XCTAssertNotEqual(fresh, stale)

        XCTAssertEqual(try db.discardRemoteSession(sessionID: "replaced", host: remote, incarnation: stale, lastOpenedAt: nil), .unchanged)
        XCTAssertEqual(try db.onlySessionState("replaced")?.incarnation, fresh, "the replacement is untouched")
        XCTAssertEqual(try db.onlySessionState("replaced")?.archived, false)
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "plain", host: .local, incarnation: plain, lastOpenedAt: nil), .unchanged,
                       "another host's id names nothing here")
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "plain", host: remote, incarnation: plain, lastOpenedAt: nil), .deleted)
        XCTAssertNil(try db.onlySessionState("plain"))
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "named", host: remote, incarnation: named, lastOpenedAt: nil), .archived)
        let archived = try XCTUnwrap(db.onlySessionState("named"))
        XCTAssertTrue(archived.archived)
        XCTAssertEqual(archived.customName, "Mine")
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "named", host: remote, incarnation: named, lastOpenedAt: nil), .unchanged)
    }

    /// An Open between Discard's choice and its write leaves the row: both
    /// the delete and the archive require the open state Discard saw.
    func testRemoteDiscardLeavesARowOpenedSinceItWasChosen() throws {
        let (db, _) = try database()
        let remote = HostID(rawValue: "box")
        let core = SessionCore(host: remote)
        try db.join(sessionID: "plain", via: .created, core: core)
        try db.join(sessionID: "named", via: .created, core: core)
        try db.setCustomName("Mine", sessionID: "named", host: remote)
        let plain = try XCTUnwrap(db.onlySessionState("plain")?.incarnation)
        let named = try XCTUnwrap(db.onlySessionState("named")?.incarnation)
        let seen = try db.onlySessionState("plain")?.lastOpenedAt
        XCTAssertNil(seen)
        try db.recordOpened(sessionID: "plain", host: remote)
        try db.recordOpened(sessionID: "named", host: remote)
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "plain", host: remote, incarnation: plain, lastOpenedAt: seen), .unchanged)
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "named", host: remote, incarnation: named, lastOpenedAt: nil), .unchanged)
        XCTAssertNotNil(try db.onlySessionState("plain"))
        XCTAssertEqual(try db.onlySessionState("named")?.archived, false)
        let opened = try db.onlySessionState("named")?.lastOpenedAt
        XCTAssertEqual(try db.discardRemoteSession(sessionID: "named", host: remote, incarnation: named, lastOpenedAt: opened), .archived,
                       "the open state Discard saw: it acts")
    }

    func testFillsAndHintsReportDistinctOutcomesUnderTheIncarnationPredicate() throws {
        let (db, _) = try database()
        try db.join(sessionID: "s", via: .imported)
        let first = try XCTUnwrap(db.sessionState("s")?.incarnation)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, incarnation: "stale", title: "T"), .ownershipMismatch)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, incarnation: first, title: "T"), .changed([.title]))
        XCTAssertEqual(try db.fillCoreFields(sessionID: "s", host: .local, incarnation: first, title: "Other"), .unchanged)
        let locator = TranscriptLocator(host: .local, path: "/s.jsonl")
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "s", incarnation: "stale", agent: .claude, locator: locator), .ownershipMismatch)
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "s", incarnation: first, agent: .claude, locator: locator), .changed([.agent]))
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "s", incarnation: first, agent: .claude, locator: locator), .unchanged)
        XCTAssertEqual(try db.updateTranscriptHint(sessionID: "s", agent: .claude, locator: TranscriptLocator(host: .local, path: "/moved.jsonl")), .changed([]))
        // A repeated join keeps the membership; a leave and rejoin is a new one.
        try db.join(sessionID: "s", via: .opened)
        XCTAssertEqual(try db.sessionState("s")?.incarnation, first)
        try db.join(sessionID: "u", via: .imported)
        let undone = try XCTUnwrap(db.sessionState("u")?.incarnation)
        XCTAssertTrue(try db.leave(sessionID: "u", host: .local))
        try db.join(sessionID: "u", via: .imported)
        let rejoined = try XCTUnwrap(db.sessionState("u")?.incarnation)
        XCTAssertNotEqual(rejoined, undone)
        XCTAssertEqual(try db.fillCoreFields(sessionID: "u", host: .local, incarnation: undone, title: "Stale fact"), .ownershipMismatch)
        XCTAssertNil(try db.sessionState("u")?.title)
    }

    /// D2: the trigger, not each writer, gives a row its incarnation — so a
    /// setter's insert, an older build's own SQL and the migration all agree.
    func testEveryInsertionPathGetsAnOpaqueIncarnation() throws {
        let (db, path) = try database()
        try db.join(sessionID: "joined", via: .imported)
        try db.setPinned(true, sessionID: "setter")
        let old = try DatabaseQueue(path: path.path)
        try old.write { raw in
            try raw.execute(sql: "INSERT OR IGNORE INTO session_state (id) VALUES (?)", arguments: ["v9-setter"])
            try raw.execute(sql: "INSERT INTO session_state (id, joined_via, joined_at) VALUES (?, ?, ?) ON CONFLICT(id, host) DO NOTHING",
                            arguments: ["raw-join", "imported", Self.seededDate])
        }
        try old.close()
        let values = try ["joined", "setter", "v9-setter", "raw-join"].map { try XCTUnwrap(db.sessionState($0)?.incarnation, $0) }
        XCTAssertEqual(Set(values).count, values.count)
        for value in values {
            XCTAssertEqual(value.count, 32)
            XCTAssertTrue(value.allSatisfy { $0.isHexDigit && !$0.isUppercase }, value)
        }
    }

    /// B11: a build from before the newer-schema guard runs its own frozen
    /// v1–v9 migrator against the current file. It must find nothing to do,
    /// change nothing, and leave a file this build still opens.
    func testTheFrozenV1ToV9MigratorLeavesACurrentFileAlone() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .opened, agent: .claude, core: SessionCore(directory: "/d", directorySource: .tab, title: "T"))
        let schema: (DatabaseQueue) throws -> [String] = { queue in
            try queue.read { try String.fetchAll($0, sql: "SELECT type || ':' || name || ':' || IFNULL(sql, '') FROM sqlite_master ORDER BY name") }
        }
        let applied: (DatabaseQueue) throws -> [String] = { queue in
            try queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier") }
        }
        let queue = try DatabaseQueue(path: path.path)
        let schemaBefore = try schema(queue)
        let appliedBefore = try applied(queue)
        let frozen = Self.legacyMigrator(through: "v9-session-transcript")
        XCTAssertTrue(try queue.read { try frozen.hasCompletedMigrations($0) }, "every migration it knows is already applied")
        try frozen.migrate(queue)
        XCTAssertEqual(try schema(queue), schemaBefore)
        XCTAssertEqual(try applied(queue), appliedBefore)
        XCTAssertTrue(appliedBefore.contains("v11-session-incarnation"))
        // Its own writes still land, with the trigger's incarnation.
        try queue.write { raw in
            try raw.execute(sql: "INSERT OR IGNORE INTO session_state (id) VALUES (?)", arguments: ["old-build"])
            try raw.execute(sql: "UPDATE session_state SET custom_name = ? WHERE id = ?", arguments: ["Named by v9", "old-build"])
        }
        try queue.close()
        let reopened = try TempleDB(path: path)
        XCTAssertEqual(try reopened.sessionState("s")?.directory, "/d")
        XCTAssertEqual(try reopened.sessionState("old-build")?.customName, "Named by v9")
        XCTAssertEqual(try reopened.sessionState("old-build")?.incarnation?.count, 32)
    }

    /// A build that knows v12 meeting a file a later build migrated (here,
    /// the host-keyed project state planned as v13): update-required, and
    /// not a byte written.
    func testAFileFromANewerBuildStopsThisOneWithoutAWrite() throws {
        let (db, path) = try database()
        try db.join(sessionID: "s", via: .opened)
        let directory = path.deletingLastPathComponent()
        let queue = try DatabaseQueue(path: path.path)
        try queue.write { raw in
            try raw.execute(sql: "ALTER TABLE project_state ADD COLUMN host TEXT NOT NULL DEFAULT ''")
            try raw.execute(sql: "INSERT INTO grdb_migrations(identifier) VALUES ('v13-project-host')")
        }
        try queue.close()
        let before = try Data(contentsOf: path)
        let filesBefore = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        for open in [{ try TempleDB(path: path) }, { try TempleDB(readOnlyPath: path) }] {
            XCTAssertThrowsError(try open()) { XCTAssertEqual($0 as? TempleDBError, .newerSchema) }
            XCTAssertEqual(try Data(contentsOf: path), before)
            XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), filesBefore)
        }
    }

    // MARK: Archive provenance (ADR-030)

    private func fixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name)")
    }

    /// A file a v11 build wrote (frozen migrator) takes v12 additively:
    /// every existing archive stays the user's, nothing is kept, and the
    /// v11 build, which has the newer-schema guard, now refuses the file.
    func testArchiveProvenanceMigratesAV11FileAdditively() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("temple-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        paths.append(path)
        try Self.writeLegacyDatabase(at: path, upTo: "v11-session-incarnation")
        let legacy = try DatabaseQueue(path: path.path)
        let incarnation = try legacy.read { try String.fetchOne($0, sql: "SELECT incarnation FROM session_state WHERE id = 's'") }
        try legacy.close()

        let migrated = try TempleDB(path: path)
        let state = try XCTUnwrap(migrated.sessionState("s"))
        XCTAssertTrue(state.archived)
        XCTAssertNil(state.archiveReason, "an existing archive is the user's")
        XCTAssertNil(state.keptAt)
        XCTAssertNil(state.archivedAt, "never backfilled")
        XCTAssertEqual(state.incarnation, incarnation)
        XCTAssertFalse(Session(state: state).archivedByTemple)

        let queue = try DatabaseQueue(path: path.path)
        defer { try? queue.close() }
        let v11 = Self.legacyMigrator(through: "v11-session-incarnation")
        XCTAssertTrue(try queue.read { try v11.hasBeenSuperseded($0) }, "a guarded v11 build refuses the file")
        XCTAssertTrue(try queue.read { try v11.hasCompletedMigrations($0) })
    }

    func testSessionStateDecodesV11FixtureAndAnUnknownArchiveReason() throws {
        for name in ["session-state-v9.json", "session-state-v11.json"] {
            let state = try JSONDecoder().decode(SessionState.self, from: Data(contentsOf: fixture(name)))
            XCTAssertNil(state.archiveReason, name)
            XCTAssertNil(state.keptAt, name)
            XCTAssertNil(state.archivedAt, name)
        }
        let v11 = try JSONDecoder().decode(SessionState.self, from: Data(contentsOf: fixture("session-state-v11.json")))
        XCTAssertEqual(v11.id, "legacy-v11")
        XCTAssertTrue(v11.archived)
        XCTAssertEqual(v11.host, .local)
        XCTAssertEqual(v11.directory, "/old/project")
        XCTAssertEqual(v11.directorySource, .tab)
        XCTAssertEqual(v11.title, "Agent title")
        XCTAssertEqual(v11.lastActiveAt, Date(timeIntervalSinceReferenceDate: 200))
        XCTAssertEqual(v11.incarnation, "0123456789abcdef0123456789abcdef")

        // A reason a newer build wrote: Temple's archive, reason unknown.
        let future = try JSONDecoder().decode(SessionState.self,
            from: Data(#"{"id":"f","archived":true,"archiveReason":"from_the_future"}"#.utf8))
        XCTAssertEqual(future.archiveReason?.rawValue, "from_the_future")
        XCTAssertTrue(Session(state: future).archivedByTemple)
        let current = SessionState(id: "c", pinned: false, archived: true, customName: nil, color: nil, generatedTitle: nil,
                                   lastOpenedAt: nil, joinedVia: nil, joinedAt: nil, incarnation: "i",
                                   archiveReason: .transcriptMissing, keptAt: Date(timeIntervalSinceReferenceDate: 5),
                                   archivedAt: Date(timeIntervalSinceReferenceDate: 4))
        XCTAssertEqual(try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(current)), current)

        // And from the database: a value this build does not know reads non-nil.
        let (db, queue) = try rawDatabase()
        try db.join(sessionID: "x", via: .opened)
        try queue.write { try $0.execute(sql: "UPDATE session_state SET archived = 1, archive_reason = 'from_the_future' WHERE id = 'x'") }
        XCTAssertEqual(try db.sessionState("x")?.archiveReason?.rawValue, "from_the_future")
    }

    /// An idle cutoff every row in these tests passes (joins stamp now).
    private static let idleCutoff = Date.distantFuture
    private static let farFuture = Date.distantFuture

    private func missing(_ refs: [MembershipRef]) -> [AutoArchiveEntry] {
        refs.map { AutoArchiveEntry(ref: $0, reason: .transcriptMissing) }
    }

    private func ref(_ db: TempleDB, _ id: String) throws -> MembershipRef {
        let state = try XCTUnwrap(db.sessionState(id))
        return MembershipRef(id: id, host: state.host, incarnation: try XCTUnwrap(state.incarnation))
    }

    /// An in-memory database with a handle on its queue, for SQL an older
    /// build would run against the same file.
    private func rawDatabase() throws -> (TempleDB, DatabaseQueue) {
        let queue = try DatabaseQueue()
        return (try TempleDB(database: queue), queue)
    }

    /// A pre-ADR-030 build's archive or restore: its own SQL, which knows
    /// nothing of the reason or the keep.
    private func olderBuildSetArchived(_ queue: DatabaseQueue, _ archived: Bool, _ id: String) throws {
        try queue.write { try $0.execute(sql: "UPDATE session_state SET archived = ? WHERE id = ?", arguments: [archived, id]) }
    }

    func testArchiveMissingTranscriptsArchivesOnlyWhatEveryGuardAllows() throws {
        let (db, queue) = try rawDatabase()
        let observed = ObservationBox()
        _ = db.observeRowChanges { observed.append(.rows, $0.id) }
        for id in ["eligible", "pinned", "archived", "kept", "stale", "tab", "wrong-inc"] {
            try db.join(sessionID: id, via: .imported, agent: .claude)
        }
        try db.join(sessionID: "remote", via: .imported, agent: .claude, core: SessionCore(host: HostID(rawValue: "box")))
        try db.setPinned(true, sessionID: "pinned")
        try db.setArchived(true, sessionID: "archived")
        try db.setArchived(true, sessionID: "kept"); try db.setArchived(false, sessionID: "kept")
        try db.setOpenTabs(projectPath: "/p", sessionIDs: ["tab"])
        // Temple archived it, then an older build restored it: the reason
        // is left behind, and reads as kept.
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "stale")]), idleBefore: Self.idleCutoff).map(\.id), ["stale"])
        try olderBuildSetArchived(queue, false, "stale")
        let refs = try ["eligible", "pinned", "archived", "kept", "stale", "tab"].map { try ref(db, $0) }
        let wrongIncarnation = MembershipRef(id: "wrong-inc", host: .local, incarnation: "not-it")
        let wrongHost = MembershipRef(id: "remote", host: .local, incarnation: try XCTUnwrap(db.onlySessionState("remote")?.incarnation))
        let before = observed.snapshot().rows.count

        XCTAssertEqual(try db.autoArchive(missing(refs + [wrongIncarnation, wrongHost]), idleBefore: Self.idleCutoff).map(\.id), ["eligible"])
        XCTAssertEqual(Array(observed.snapshot().rows.dropFirst(before)), ["eligible"], "one row change, after commit")
        let eligible = try XCTUnwrap(db.onlySessionState("eligible"))
        XCTAssertTrue(eligible.archived)
        XCTAssertEqual(eligible.archiveReason, .transcriptMissing)
        XCTAssertTrue(Session(state: eligible).archivedByTemple)
        let pinned = try XCTUnwrap(db.onlySessionState("pinned"))
        XCTAssertTrue(pinned.pinned, "a pin is a refusal, never cleared")
        XCTAssertFalse(pinned.archived)
        XCTAssertNil(try db.onlySessionState("archived")?.archiveReason, "the user's archive stays the user's")
        for id in ["kept", "stale", "tab", "wrong-inc", "remote"] {
            XCTAssertFalse(try XCTUnwrap(db.onlySessionState(id)).archived, id)
        }
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "eligible")]), idleBefore: Self.idleCutoff).map(\.id), [], "already archived: nothing")
    }

    func testABatchArchiveIsOneTransaction() throws {
        let (db, trace) = try SQLTrace.database()
        var refs: [MembershipRef] = []
        for index in 0..<50 {
            try db.join(sessionID: "s\(index)", via: .imported)
            refs.append(try ref(db, "s\(index)"))
        }
        trace.reset()
        XCTAssertEqual(try db.autoArchive(missing(refs), idleBefore: Self.idleCutoff).count, 50)
        let statements = trace.statements
        XCTAssertEqual(statements.filter { $0.hasPrefix("BEGIN") }.count, 1, statements.joined(separator: "\n"))
        XCTAssertEqual(statements.filter { $0.hasPrefix("COMMIT") }.count, 1)
        XCTAssertEqual(statements.filter { $0.hasPrefix("UPDATE session_state") }.count, 50)
    }

    func testAPersonsUnarchiveStampsAKeepOnceAndTheirArchiveClearsTemples() throws {
        let db = try TempleDB.inMemory()
        let observed = ObservationBox()
        _ = db.observeRowChanges { observed.append(.rows, $0.id) }
        try db.join(sessionID: "s", via: .imported)
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "s")]), idleBefore: Self.idleCutoff).map(\.id), ["s"])
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        try db.setArchived(false, sessionID: "s", at: when)
        var state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertFalse(state.archived)
        XCTAssertEqual(state.keptAt, when)
        XCTAssertEqual(state.archiveReason, .transcriptMissing, "the reason stays as the record")
        let count = observed.snapshot().rows.count
        try db.setArchived(false, sessionID: "s", at: when.addingTimeInterval(60))
        XCTAssertEqual(observed.snapshot().rows.count, count, "a repeated restore writes nothing")
        XCTAssertEqual(try db.sessionState("s")?.keptAt, when)

        try db.setArchived(true, sessionID: "s")
        state = try XCTUnwrap(db.sessionState("s"))
        XCTAssertTrue(state.archived)
        XCTAssertNil(state.archiveReason, "a person's archive is theirs")
        XCTAssertNil(state.keptAt)
    }

    /// Nothing watches an archived row's files, so a keep is spent by the
    /// session's next activity instead: from then the idle week protects
    /// it. A restored row's leftover reason, this build's or an older
    /// build's, goes with it; an archived row's reason never does.
    func testActivitySpendsAKeepAndARestoredRowsLeftoverReason() throws {
        let (db, queue) = try rawDatabase()
        for id in ["restored", "old-build", "archived"] { try db.join(sessionID: id, via: .imported) }
        XCTAssertEqual(try db.autoArchive(missing(try ["restored", "old-build", "archived"].map { try ref(db, $0) }), idleBefore: Self.idleCutoff).map(\.id),
                       ["restored", "old-build", "archived"])
        try db.setArchived(false, sessionID: "restored")
        try olderBuildSetArchived(queue, false, "old-build")
        XCTAssertNotNil(try db.sessionState("restored")?.keptAt)

        let at = Date(timeIntervalSince1970: 1_900_000_000)
        for id in ["restored", "old-build", "archived"] { try db.touch(sessionID: id, host: .local, at: at) }
        for id in ["restored", "old-build"] {
            let state = try XCTUnwrap(db.sessionState(id))
            XCTAssertNil(state.keptAt, id); XCTAssertNil(state.archiveReason, id); XCTAssertFalse(state.archived, id)
        }
        XCTAssertEqual(try db.sessionState("archived")?.archiveReason, .transcriptMissing, "still Temple's archive")
        // Eligible again (the policy's idle week is what holds it off now).
        try db.observeLaunchDirectory(sessionID: "restored", host: .local, "/p")
        XCTAssertEqual(try db.autoArchive([AutoArchiveEntry(ref: try ref(db, "restored"), reason: .folderMissing, directory: "/p")], idleBefore: Self.farFuture).map(\.id), ["restored"])
        XCTAssertEqual(try db.sessionState("restored")?.archiveReason, .folderMissing)
    }

    /// A keep is spent only by activity after the restore, compared with
    /// the keep itself, never with the stored activity date.
    func testOnlyActivityAfterTheRestoreSpendsTheKeep() throws {
        let (db, queue) = try rawDatabase()
        for id in ["late-flush", "equal", "future"] { try db.join(sessionID: id, via: .imported) }
        XCTAssertEqual(try db.autoArchive(missing(try ["late-flush", "equal", "future"].map { try ref(db, $0) }),
                                          idleBefore: Self.idleCutoff).count, 3)
        let restoredAt = Date(timeIntervalSince1970: 1_900_000_000)
        for id in ["late-flush", "equal", "future"] { try db.setArchived(false, sessionID: id, at: restoredAt) }

        // Typing from before the restore, flushed after it: the date moves, the keep stays.
        try db.touch(sessionID: "late-flush", host: .local, at: restoredAt.addingTimeInterval(-60))
        var state = try XCTUnwrap(db.sessionState("late-flush"))
        XCTAssertEqual(state.lastActiveAt, restoredAt.addingTimeInterval(-60))
        XCTAssertEqual(state.keptAt, restoredAt)
        XCTAssertEqual(state.archiveReason, .transcriptMissing)
        // At the very instant of the restore: not after it.
        try db.touch(sessionID: "equal", host: .local, at: restoredAt)
        XCTAssertEqual(try db.sessionState("equal")?.keptAt, restoredAt)

        // A stored activity date in the future (a transcript's mtime): later
        // activity does not move it back, but does spend the keep.
        let future = restoredAt.addingTimeInterval(86_400 * 365)
        try queue.write { try $0.execute(sql: "UPDATE session_state SET last_active_at = ? WHERE id = 'future'", arguments: [future]) }
        try db.touch(sessionID: "future", host: .local, at: restoredAt.addingTimeInterval(1))
        state = try XCTUnwrap(db.sessionState("future"))
        XCTAssertEqual(state.lastActiveAt, future, "never backwards")
        XCTAssertNil(state.keptAt)
        XCTAssertNil(state.archiveReason)
        // ...and the plain case: a later touch spends it.
        try db.touch(sessionID: "late-flush", host: .local, at: restoredAt.addingTimeInterval(1))
        XCTAssertNil(try db.sessionState("late-flush")?.keptAt)
    }

    /// The write rechecks what the plan read, so another connection's
    /// activity or launch folder between planning and commit wins.
    func testTheArchiveWriteRechecksIdlenessAndTheFolderAgainstAnotherConnection() throws {
        let (planner, path) = try database()
        let other = try TempleDB(path: path)
        let longAgo = Date(timeIntervalSince1970: 1_000_000_000)
        for id in ["touched", "moved", "idle", "gone"] {
            try planner.join(sessionID: id, via: .imported, agent: .claude,
                             core: SessionCore(directory: "/gone", directorySource: .tab, lastActiveAt: longAgo))
        }
        // A row with no date at all (a legacy row) is idle, as the policy reads it.
        let raw = try DatabaseQueue(path: path.path)
        try raw.write { try $0.execute(sql: "INSERT INTO session_state (id) VALUES ('undated')") }
        try raw.close()
        let cutoff = Date(timeIntervalSince1970: 1_500_000_000)
        let entries = try [
            AutoArchiveEntry(ref: ref(planner, "touched"), reason: .transcriptMissing),
            AutoArchiveEntry(ref: ref(planner, "moved"), reason: .folderMissing, directory: "/gone"),
            AutoArchiveEntry(ref: ref(planner, "idle"), reason: .transcriptMissing),
            AutoArchiveEntry(ref: ref(planner, "gone"), reason: .folderMissing, directory: "/gone"),
            AutoArchiveEntry(ref: ref(planner, "gone"), reason: .folderMissing),   // no folder named: refused
        ]
        try other.touch(sessionID: "touched", host: .local, at: Date(timeIntervalSince1970: 1_600_000_000))
        try other.observeLaunchDirectory(sessionID: "moved", host: .local, "/found")
        XCTAssertEqual(try planner.autoArchive(Array(entries.prefix(4)), idleBefore: cutoff).map(\.id), ["idle", "gone"])
        XCTAssertEqual(try planner.sessionState("gone")?.archiveReason, .folderMissing)

        // Recent by its join date alone (no activity, no open): not idle.
        try planner.join(sessionID: "joined-now", via: .imported)
        XCTAssertEqual(try planner.autoArchive(missing([try ref(planner, "joined-now")]), idleBefore: cutoff).map(\.id), [])
        XCTAssertEqual(try planner.autoArchive([entries[4]], idleBefore: Self.idleCutoff).map(\.id), [])
        XCTAssertEqual(try planner.autoArchive(missing([try ref(planner, "undated")]), idleBefore: cutoff).map(\.id), ["undated"])
    }

    /// Undo Import may remove a row only Temple archived; a person's restore
    /// of it is a decision, and keeps it.
    func testUndoImportRefusesARowAPersonRestoredAfterTemplesArchive() throws {
        let db = try TempleDB.inMemory()
        for id in ["untouched", "restored", "undone"] { try db.join(sessionID: id, via: .imported, agent: .claude) }
        XCTAssertEqual(try db.autoArchive(missing(try ["untouched", "restored", "undone"].map { try ref(db, $0) }),
                                          idleBefore: Self.idleCutoff).count, 3)
        try db.setArchived(false, sessionID: "restored")                                   // Restore
        XCTAssertEqual(try db.restoreTempleArchives([try ref(db, "undone")]).map(\.id), ["undone"])  // the notice's Undo
        XCTAssertTrue(try db.leave(sessionID: "untouched", host: .local))
        XCTAssertFalse(try db.leave(sessionID: "restored", host: .local))
        XCTAssertFalse(try db.leave(sessionID: "undone", host: .local))
        XCTAssertNotNil(try db.sessionState("restored"))

        // An older build's Restore: unarchived, the reason left behind, no stamp.
        let (raw, queue) = try rawDatabase()
        try raw.join(sessionID: "old-build", via: .imported, agent: .claude)
        XCTAssertEqual(try raw.autoArchive(missing([try ref(raw, "old-build")]), idleBefore: Self.idleCutoff).map(\.id), ["old-build"])
        try olderBuildSetArchived(queue, false, "old-build")
        XCTAssertNil(try raw.sessionState("old-build")?.keptAt)
        XCTAssertFalse(try raw.leave(sessionID: "old-build", host: .local))
    }

    func testRestoreTempleArchivesTouchesOnlyRowsStillCarryingTemplesArchive() throws {
        let db = try TempleDB.inMemory()
        for id in ["a", "b", "c"] { try db.join(sessionID: id, via: .imported) }
        let refs = try ["a", "b", "c"].map { try ref(db, $0) }
        XCTAssertEqual(try db.autoArchive(missing(refs), idleBefore: Self.idleCutoff).map(\.id), ["a", "b", "c"])
        try db.setArchived(false, sessionID: "b")               // restored by hand since
        try db.setArchived(true, sessionID: "c")                // now the user's archive
        try db.join(sessionID: "d", via: .imported)
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try db.restoreTempleArchives(refs + [MembershipRef(id: "d", host: .local, incarnation: "x")], at: when).map(\.id), ["a"])
        let a = try XCTUnwrap(db.sessionState("a"))
        XCTAssertFalse(a.archived); XCTAssertEqual(a.keptAt, when); XCTAssertEqual(a.archiveReason, .transcriptMissing)
        XCTAssertTrue(try db.sessionState("c")!.archived, "the user's archive is not Temple's to undo")
    }

    /// Every archive write records when: the user's and Temple's alike. A
    /// repeated archive keeps the first date; an unarchive leaves it.
    func testEveryArchiveWriteStampsArchivedAt() throws {
        let db = try TempleDB.inMemory()
        for id in ["user", "temple"] { try db.join(sessionID: id, via: .imported) }
        let first = Date(timeIntervalSince1970: 1_800_000_000), later = first.addingTimeInterval(3600)
        try db.setArchived(true, sessionID: "user", at: first)
        XCTAssertEqual(try db.sessionState("user")?.archivedAt, first)
        try db.setArchived(true, sessionID: "user", at: later)
        XCTAssertEqual(try db.sessionState("user")?.archivedAt, first, "nothing changed, nothing written")
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "temple")]), idleBefore: Self.idleCutoff, at: first).map(\.id), ["temple"])
        XCTAssertEqual(try db.sessionState("temple")?.archivedAt, first)
        // The user archives what Temple had: it becomes theirs, dated now.
        try db.setArchived(true, sessionID: "temple", at: later)
        XCTAssertEqual(try db.sessionState("temple")?.archivedAt, later)
        try db.setArchived(false, sessionID: "temple", at: later)
        XCTAssertEqual(try db.sessionState("temple")?.archivedAt, later)
    }

    /// ADR-031: restoring one session of an archived project converts the
    /// mask into the other members' own flags in one transaction (pins
    /// untouched, no date), lifts it, keeps the restored one; the revert puts
    /// every row and the mask back exactly, and leaves a rejoined row alone.
    func testRestoringOneSessionOfAMaskedProjectConvertsTheMaskAndRevertsExactly() throws {
        let db = try TempleDB.inMemory()
        for id in ["target", "pinned", "away", "temple"] {
            try db.join(sessionID: id, via: .imported, agent: .claude, core: SessionCore(directory: "/p/raven"))
        }
        try db.join(sessionID: "elsewhere", via: .imported, agent: .claude, core: SessionCore(directory: "/p/other"))
        try db.setPinned(true, sessionID: "pinned")
        try db.setArchived(true, sessionID: "away", at: Date(timeIntervalSince1970: 1_000))
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "temple")]), idleBefore: Self.idleCutoff,
                                          at: Date(timeIntervalSince1970: 2_000)).map(\.id), ["temple"])
        try db.setProjectArchived(true, path: "/p/raven")
        let before = try ["target", "pinned", "away", "temple", "elsewhere"].map { try XCTUnwrap(db.sessionState($0)) }
        let at = Date(timeIntervalSince1970: 3_000)

        let raven = ProjectKey(host: .local, path: "/p/raven")
        let outcome = try db.restoreSessions([try ref(db, "target")], masked: [raven], at: at)
        let touched = outcome.states

        XCTAssertEqual(Set(touched.map(\.id)), ["target", "pinned"], "only rows it changed")
        XCTAssertEqual(outcome.restored, [try ref(db, "target")])
        XCTAssertEqual(outcome.unmasked, [raven])
        XCTAssertFalse(try XCTUnwrap(db.projectStates().first { $0.path == "/p/raven" }).archived)
        let target = try XCTUnwrap(db.sessionState("target"))
        XCTAssertFalse(target.archived)
        XCTAssertEqual(target.keptAt, at, "a person's restore is kept")
        let pinned = try XCTUnwrap(db.sessionState("pinned"))
        XCTAssertTrue(pinned.archived)
        XCTAssertTrue(pinned.pinned, "the mask hid the pin; the row flag keeps it for its own restore")
        XCTAssertNil(pinned.archiveReason)
        XCTAssertNil(pinned.archivedAt, "when the project was archived is not recorded")
        XCTAssertEqual(try db.sessionState("away"), before[2], "already archived on its own: untouched")
        XCTAssertEqual(try db.sessionState("temple"), before[3])
        XCTAssertEqual(try db.sessionState("elsewhere"), before[4], "another project: untouched")

        try db.revertArchiveStates(touched, maskingAgain: [ProjectKey(host: .local, path: "/p/raven")])
        XCTAssertTrue(try XCTUnwrap(db.projectStates().first { $0.path == "/p/raven" }).archived)
        XCTAssertEqual(try ["target", "pinned", "away", "temple", "elsewhere"].map { try XCTUnwrap(db.sessionState($0)) }, before)

        // A Temple archive restored and reverted stays Temple's, dated.
        let temple = try db.restoreSessions([try ref(db, "temple")], masked: [], at: at).states
        XCTAssertFalse(try XCTUnwrap(db.sessionState("temple")).archived)
        try db.revertArchiveStates(temple, maskingAgain: [])
        XCTAssertEqual(try db.sessionState("temple"), before[3])

        // A revert names the membership: a state recorded for another
        // incarnation of the id writes nothing.
        let stale = ArchiveState(id: "target", host: .local, incarnation: "another", archived: true,
                                 archiveReason: nil, archivedAt: nil, keptAt: nil)
        try db.revertArchiveStates([stale], maskingAgain: [])
        XCTAssertEqual(try db.sessionState("target"), before[0])
    }

    /// A Restore names memberships: a target that left and joined again (here,
    /// into another archived project) is not restored, and its new project's
    /// mask is not taken apart.
    func testARestoreSkipsAMembershipThatLeftAndJoinedAgain() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "moved", via: .imported, agent: .claude, core: SessionCore(directory: "/p/a"))
        try db.join(sessionID: "sibling", via: .imported, agent: .claude, core: SessionCore(directory: "/p/b"))
        let old = try ref(db, "moved")
        XCTAssertTrue(try db.leave(sessionID: "moved", host: .local))
        try db.join(sessionID: "moved", via: .imported, agent: .claude, core: SessionCore(directory: "/p/b"))
        try db.setProjectArchived(true, path: "/p/b")
        let b = ProjectKey(host: .local, path: "/p/b")
        let rejoined = try XCTUnwrap(db.sessionState("moved"))

        let outcome = try db.restoreSessions([old], masked: [b])

        XCTAssertTrue(outcome.restored.isEmpty)
        XCTAssertTrue(outcome.unmasked.isEmpty)
        XCTAssertTrue(outcome.states.isEmpty)
        XCTAssertEqual(try db.sessionState("moved"), rejoined)
        XCTAssertFalse(try XCTUnwrap(db.sessionState("sibling")).archived, "its project is not taken apart")
        XCTAssertTrue(try XCTUnwrap(db.projectStates().first { $0.path == "/p/b" }).archived)
    }

    func testLeaveUndoesAnImportTempleArchivedButNotOneTheUserDid() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "temple", via: .imported, agent: .claude)
        try db.join(sessionID: "user", via: .imported, agent: .claude)
        XCTAssertEqual(try db.autoArchive(missing([try ref(db, "temple")]), idleBefore: Self.idleCutoff).map(\.id), ["temple"])
        try db.setArchived(true, sessionID: "user")
        XCTAssertTrue(try db.leave(sessionID: "temple", host: .local))
        XCTAssertFalse(try db.leave(sessionID: "user", host: .local))
    }

    func testSessionStateDecodesRowsWrittenWithoutAnIncarnation() throws {
        let json = Data(#"{"id":"s","pinned":false,"archived":false}"#.utf8)
        let state = try JSONDecoder().decode(SessionState.self, from: json)
        XCTAssertNil(state.incarnation)
        let current = SessionState(id: "s", pinned: false, archived: false, customName: nil, color: nil, generatedTitle: nil,
                                   lastOpenedAt: nil, joinedVia: nil, joinedAt: nil, incarnation: "abc")
        XCTAssertEqual(try JSONDecoder().decode(SessionState.self, from: JSONEncoder().encode(current)), current)
    }
}

private final class ObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var joins: [String] = [], rows: [String] = [], leaves: [String] = []
    enum Kind { case joins, rows, leaves }
    func append(_ kind: Kind, _ id: String) {
        lock.lock(); defer { lock.unlock() }
        switch kind {
        case .joins: joins.append(id)
        case .rows: rows.append(id)
        case .leaves: leaves.append(id)
        }
    }
    func snapshot() -> (joins: [String], rows: [String], leaves: [String]) {
        lock.lock(); defer { lock.unlock() }; return (joins, rows, leaves)
    }
}

private final class ResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []
    func add(_ value: String) { lock.lock(); stored.append(value); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return stored }
}
