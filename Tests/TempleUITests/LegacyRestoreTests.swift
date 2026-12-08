import XCTest
import GRDB
import TempleCore
@testable import TempleUI

/// The first launch after upgrading to v10: every row was written by v9, so
/// none has a directory or title yet, and some transcripts are long pruned.
/// Restore runs before the engine has filled anything.
@MainActor
final class LegacyRestoreTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("temple-legacy-restore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// The v9 schema as v9 left it, applied by hand so no v10 code runs first.
    private func writeV9Database(at path: URL, project: String) throws {
        let queue = try DatabaseQueue(path: path.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY);
                INSERT INTO grdb_migrations VALUES ('v1'), ('v2-open-tab-metadata'),
                    ('v3-generated-title'), ('v4-session-color'), ('v5-open-tab-active'),
                    ('v6-ui-state'), ('v7-project-state'), ('v8-session-join'),
                    ('v9-session-transcript');
                CREATE TABLE session_state (id TEXT PRIMARY KEY, pinned BOOLEAN NOT NULL DEFAULT 0,
                    archived BOOLEAN NOT NULL DEFAULT 0, custom_name TEXT, last_opened_at DATETIME,
                    generated_title TEXT, color TEXT, joined_via TEXT, joined_at DATETIME,
                    agent TEXT, transcript_path TEXT);
                CREATE TABLE open_tabs (project_path TEXT NOT NULL, session_id TEXT NOT NULL,
                    position INTEGER NOT NULL, agent TEXT NOT NULL DEFAULT 'claude',
                    title TEXT NOT NULL DEFAULT '', active BOOLEAN NOT NULL DEFAULT 0,
                    PRIMARY KEY (project_path, position), UNIQUE (project_path, session_id));
                CREATE TABLE process_registry (pid INTEGER PRIMARY KEY, session_id TEXT NOT NULL,
                    started_at DATETIME NOT NULL);
                CREATE TABLE ui_state (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE project_state (path TEXT PRIMARY KEY, archived BOOLEAN NOT NULL DEFAULT 0,
                    position INTEGER);
                """)
            // A Claude session whose transcript was pruned, and a Codex one
            // that never recorded its agent on the row.
            try db.execute(sql: """
                INSERT INTO session_state (id, joined_via, agent, transcript_path)
                    VALUES ('pruned-claude', 'opened', 'claude', '/gone/pruned-claude.jsonl');
                INSERT INTO session_state (id, joined_via) VALUES ('legacy-codex', 'created');
                INSERT INTO open_tabs (project_path, session_id, position, agent, title, active)
                    VALUES (?, 'pruned-claude', 0, 'claude', 'Fix the parser', 1),
                           (?, 'legacy-codex', 1, 'codex', 'Port the tests', 0);
                """, arguments: [project, project])
        }
        try queue.close()
    }

    func testRestoreOverAV9DatabaseResumesTheActiveTabAndCopiesChipsWithoutWriting() throws {
        let project = directory.appendingPathComponent("project").path
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("temple.sqlite")
        try writeV9Database(at: path, project: project)
        let db = try TempleDB(path: path)
        XCTAssertNil(try db.sessionState("pruned-claude")?.directory, "v10 adds the column empty")

        let factory = FakeTerminalSurfaceFactory()
        let app = AppModel(surfaceFactory: factory,
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db,
                           settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()

        let tabs = app.openSessions.tabs
        XCTAssertEqual(tabs.map(\.sessionID), ["pruned-claude", "legacy-codex"])
        let active = try XCTUnwrap(app.openSessions.activeTab)
        XCTAssertEqual(active.sessionID, "pruned-claude", "the tab the user left comes back")
        XCTAssertNil(active.launchPreparationError)
        let surface = try XCTUnwrap(factory.created.first)
        XCTAssertEqual(factory.created.count, 1, "lazy restore: one agent, not the set")
        XCTAssertEqual(surface.startedCommand?.cwd, project)
        XCTAssertTrue(surface.startedCommand?.agentArgv.contains("pruned-claude") == true)

        // The spawn is a real launch in an existing folder: it records it,
        // once the launch reports entering it.
        app.openSessions.drainLaunchResults()
        let resumed = try XCTUnwrap(db.sessionState("pruned-claude"))
        XCTAssertEqual(resumed.directory, project)
        XCTAssertEqual(resumed.directorySource, .tab)
        XCTAssertNotNil(resumed.lastOpenedAt, "opened at spawn")

        // The inert chip was copied, not written.
        let inert = try XCTUnwrap(tabs.last)
        let untouched = try XCTUnwrap(db.sessionState("legacy-codex"))
        XCTAssertNil(untouched.lastOpenedAt, "copying a row into a chip writes nothing")
        XCTAssertNil(untouched.directory)
        XCTAssertNil(inert.surface)
        XCTAssertEqual(app.tabDisplayTitle(inert), "Port the tests", "not the row's placeholder")
        XCTAssertEqual(app.tabDisplayTitle(active), "Fix the parser")

        // And it opens when clicked, from its own persisted facts.
        app.openSessions.activate(inert)
        let codex = try XCTUnwrap(factory.created.last)
        XCTAssertEqual(factory.created.count, 2)
        XCTAssertEqual(codex.startedCommand?.cwd, project)
        XCTAssertEqual(codex.startedCommand?.agentArgv.first.map { URL(fileURLWithPath: $0).lastPathComponent }, "codex")
        app.openSessions.drainLaunchResults()
        XCTAssertEqual(try db.sessionState("legacy-codex")?.directory, project)
    }

    /// A restored active tab whose row and saved tab both lack a folder says
    /// so, and opens by itself once the row learns one — unless the user has
    /// moved on.
    /// A row titled "Claude Code" (saved before Temple ignored it), and one
    /// that does not know its agent: the chip shows the name the tab was
    /// saved with, judged by the tab's agent, before it is ever opened.
    func testARestoredChipShowsItsSavedNameOverARowTitleThatNamesNothing() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "active", via: .opened, agent: .claude,
                    core: SessionCore(directory: directory.path, title: "Other"))
        try db.join(sessionID: "agentless", via: .opened)
        try db.setTitle("✳ Claude Code", sessionID: "agentless", host: .local)
        let persistence = DBTabPersistence(db: db)
        persistence.save([PersistedTab(sessionID: "active", agent: .claude, projectPath: directory.path, title: "Other", isActive: true),
                          PersistedTab(sessionID: "agentless", agent: .claude, projectPath: directory.path, title: "Fix the parser")])
        let app = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()
        let chip = try XCTUnwrap(app.openSessions.tabs.first { $0.sessionID == "agentless" })
        XCTAssertNil(chip.surface)
        XCTAssertEqual(app.tabDisplayTitle(chip), "Fix the parser")
    }

    func testAnUnplaceableActiveTabShowsWhyAndOpensOnceTheRowKnows() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "unplaced", via: .opened, agent: .codex)
        try db.join(sessionID: "other", via: .opened, agent: .claude,
                    core: SessionCore(directory: directory.path, title: "Other"))
        let persistence = DBTabPersistence(db: db)
        persistence.save([PersistedTab(sessionID: "unplaced", agent: .codex, projectPath: "", title: "T", isActive: true),
                          PersistedTab(sessionID: "other", agent: .claude, projectPath: directory.path, title: "Other")])
        let factory = FakeTerminalSurfaceFactory()
        let app = AppModel(surfaceFactory: factory,
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()
        let tab = try XCTUnwrap(app.openSessions.activeTab)
        XCTAssertEqual(tab.sessionID, "unplaced")
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(tab.launchPreparationError, OpenSessionsModel.unknownDirectoryMessage)
        XCTAssertEqual(tab.activity, .exited(status: -1), "the failure header shows instead of nothing")

        try db.fillCoreFields(sessionID: "unplaced", host: .local, directory: directory.path)
        XCTAssertEqual(factory.created.count, 1, "opens once the row knows where")
        XCTAssertEqual(factory.created.first?.startedCommand?.cwd, directory.path)
        XCTAssertNil(tab.launchPreparationError)

        // Second case: the user navigated away first.
        let db2 = try TempleDB.inMemory()
        try db2.join(sessionID: "unplaced", via: .opened, agent: .codex)
        try db2.join(sessionID: "other", via: .opened, agent: .claude,
                     core: SessionCore(directory: directory.path, title: "Other"))
        DBTabPersistence(db: db2).save([
            PersistedTab(sessionID: "unplaced", agent: .codex, projectPath: "", title: "T", isActive: true),
            PersistedTab(sessionID: "other", agent: .claude, projectPath: directory.path, title: "Other")])
        let factory2 = FakeTerminalSurfaceFactory()
        let app2 = AppModel(surfaceFactory: factory2,
                            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                            database: db2, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app2.start()
        app2.openSessions.activate(try XCTUnwrap(app2.openSessions.tabs.last))
        XCTAssertEqual(factory2.created.count, 1)
        try db2.fillCoreFields(sessionID: "unplaced", host: .local, directory: directory.path)
        XCTAssertEqual(factory2.created.count, 1, "no surprise spawn after the user moved on")
        XCTAssertEqual(app2.openSessions.activeTab?.sessionID, "other")
    }

    /// The message on a folderless chip promises it opens by itself if the
    /// folder turns up — so that holds for a chip clicked later too, not only
    /// the restored active one. Its "Show in History" lands on History
    /// narrowed to the session.
    func testAFolderlessChipClickedLaterOpensOnceTheRowKnowsAndLinksToHistory() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "unplaced", via: .opened, agent: .codex)
        try db.join(sessionID: "other", via: .opened, agent: .claude,
                    core: SessionCore(directory: directory.path, title: "Other"))
        DBTabPersistence(db: db).save([
            PersistedTab(sessionID: "other", agent: .claude, projectPath: directory.path, title: "Other", isActive: true),
            PersistedTab(sessionID: "unplaced", agent: .codex, projectPath: "", title: "T")])
        let factory = FakeTerminalSurfaceFactory()
        let app = AppModel(surfaceFactory: factory,
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.history.catalog = { AsyncStream { $0.finish() } }
        app.start()
        XCTAssertEqual(factory.created.count, 1, "the restored active tab")
        let chip = try XCTUnwrap(app.openSessions.tabs.first { $0.sessionID == "unplaced" })
        app.openSessions.activate(chip)
        XCTAssertEqual(chip.launchPreparationError, OpenSessionsModel.unknownDirectoryMessage)
        XCTAssertEqual(factory.created.count, 1)

        try db.fillCoreFields(sessionID: "unplaced", host: .local, directory: directory.path)
        XCTAssertEqual(factory.created.count, 2, "opens by itself, as the message says")
        XCTAssertNil(chip.launchPreparationError)

        app.showInHistory(.local("unplaced"))
        XCTAssertTrue(app.historyActive)
        XCTAssertEqual(app.history.query, "unplaced")
    }

    /// A folderless chip's message ends "otherwise archive it", and History
    /// will not archive a session with an open tab: so the header offers
    /// Archive itself, which closes the chip and archives undoably. A chip
    /// for a session Temple does not hold has nothing to archive.
    func testAFolderlessChipOffersArchiveThatClosesItAndUndoes() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "unplaced", via: .opened, agent: .codex)
        DBTabPersistence(db: db).save([
            PersistedTab(sessionID: "unplaced", agent: .codex, projectPath: "", title: "T", isActive: true),
            PersistedTab(sessionID: "orphan", agent: .claude, projectPath: "", title: "Orphan")])
        let app = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()
        let chip = try XCTUnwrap(app.openSessions.tabs.first { $0.sessionID == "unplaced" })
        XCTAssertEqual(chip.launchPreparationError,
                       "Temple hasn't found which folder this session ran in, so it can't resume it. "
                       + "It opens by itself if the folder turns up; otherwise archive it.")
        XCTAssertTrue(app.offersArchiveForUnknownDirectory(chip))
        let orphan = try XCTUnwrap(app.openSessions.tabs.first { $0.sessionID == "orphan" })
        app.openSessions.activate(orphan)
        XCTAssertEqual(orphan.launchPreparationError, OpenSessionsModel.unknownDirectoryMessage)
        XCTAssertFalse(app.offersArchiveForUnknownDirectory(orphan), "not Temple's: nothing to archive")

        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        app.closeAndArchive(chip, undoManager: undo)
        undo.endUndoGrouping()
        XCTAssertNil(app.openSessions.openTab(forSessionID: "unplaced"), "the chip closes first")
        XCTAssertEqual(app.overlay.rows[.local("unplaced")]?.archived, true)
        undo.undo()
        XCTAssertEqual(app.overlay.rows[.local("unplaced")]?.archived, false)
    }

    /// "Show in History" from a History already narrowed — to sessions not
    /// in Temple, another agent, another project — must not hide the very
    /// session it was sent to find: those filters give way to the id.
    func testShowInHistoryClearsFiltersThatWouldHideTheSession() async throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "unplaced", via: .opened, agent: .codex)
        let app = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.history.catalog = { AsyncStream { $0.finish() } }
        app.start()
        app.history.scope = .notInTemple
        app.history.agentFilter = .claude
        app.history.projectKeyFilter = ProjectKey(host: .local, path: "/somewhere/else")

        app.showInHistory(.local("unplaced"))
        app.history.activate()
        for _ in 0..<200 where app.history.readState != .done { try await Task.sleep(nanoseconds: 5_000_000) }

        XCTAssertEqual(app.history.query, "unplaced")
        XCTAssertEqual(app.history.scope, .all)
        XCTAssertNil(app.history.agentFilter)
        XCTAssertNil(app.history.projectKeyFilter)
        XCTAssertEqual(app.history.visibleRows.map(\.sessionID), ["unplaced"])
    }

    /// No membership row at all is no licence to spawn with an empty folder:
    /// neither an orphan restored chip nor a catalog session without one.
    func testWithoutARowAnEmptyFolderStillDoesNotSpawn() throws {
        let db = try TempleDB.inMemory()
        DBTabPersistence(db: db).save([
            PersistedTab(sessionID: "orphan", agent: .claude, projectPath: "", title: "Orphan", isActive: true)])
        let factory = FakeTerminalSurfaceFactory()
        let app = AppModel(surfaceFactory: factory,
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()
        let orphan = try XCTUnwrap(app.openSessions.activeTab)
        XCTAssertEqual(orphan.sessionID, "orphan")
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(orphan.launchPreparationError, OpenSessionsModel.unknownDirectoryMessage)
        XCTAssertNil(try db.sessionState("orphan"), "nothing spawned, so nothing joined")

        let homeless = TranscriptSummary(id: "homeless", agent: .codex,
            locator: TranscriptLocator(localURL: URL(fileURLWithPath: "/tmp/homeless.jsonl")), modifiedAt: Date())
        app.openSessions.openSession(homeless)
        let tab = try XCTUnwrap(app.openSessions.activeTab)
        XCTAssertEqual(tab.sessionID, "homeless")
        XCTAssertTrue(factory.created.isEmpty)
        XCTAssertEqual(tab.launchPreparationError, OpenSessionsModel.unknownDirectoryMessage)
    }
}
