import XCTest
@testable import TempleUI
import TempleCore

/// ⌘P walks projects most recently used first. That order lived in memory
/// only, so a relaunch kept the project you quit in and put the rest back in
/// tab order: "my recent project ordering is not right".
@MainActor
final class ProjectRecencyTests: XCTestCase {
    private let a = ProjectKey(host: .local, path: "/work/a")
    private let b = ProjectKey(host: .local, path: "/work/b")
    private let c = ProjectKey(host: .local, path: "/work/c")

    private func launch(_ db: TempleDB) -> AppModel {
        let app = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                           engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                           database: db, settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        app.start()
        return app
    }

    /// Opens one session in each of a, b, c (in that order), then goes back
    /// to a: recency is a, c, b, while tab order — what a relaunch fell back
    /// to — is a, b, c.
    private func useThreeProjects(_ app: AppModel) throws {
        for (id, key) in [("sa", a), ("sb", b), ("sc", c)] {
            app.openSessions.openSession(Fixture.row(id, project: key.path))
        }
        app.openSessions.activateProject(a)
        XCTAssertEqual(app.switchableProjectKeys, [a, c, b])
    }

    func testRecencySurvivesRelaunch() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        try useThreeProjects(first)
        first.openSessions.prepareForQuit()
        // Quitting drains every agent; tabs closing on the way out must not
        // forget their projects.
        first.openSessions.tabs.map(\.id).forEach(first.openSessions.closeTab)
        XCTAssertEqual(DBTabPersistence(db: db).loadProjectRecency(), [a, c, b])

        let relaunched = launch(db)
        XCTAssertEqual(relaunched.openSessions.activeProjectKey, a)
        XCTAssertEqual(relaunched.switchableProjectKeys, [a, c, b], "not tab order behind the active project")
    }

    /// The order is current at every switch, not only at a clean quit: a
    /// crash after the switch loses nothing.
    func testRecencyIsSavedAtTheSwitchNotAtQuit() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        try useThreeProjects(first)
        first.openSessions.activateProject(b)

        XCTAssertEqual(DBTabPersistence(db: db).loadProjectRecency(), [b, a, c])
    }

    /// Only projects with a tab open are switchable. Closing a project's last
    /// tab forgets it, in the stored list as in memory, and a project whose
    /// tabs did not come back is dropped at launch.
    func testOnlyProjectsWithTabsAreKept() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        try useThreeProjects(first)
        let tab = try XCTUnwrap(first.openSessions.openTab(forSessionID: "sc"))
        first.openSessions.closeTab(tab.id)
        XCTAssertEqual(DBTabPersistence(db: db).loadProjectRecency(), [a, b])

        // A stale list naming a project with no tab at launch.
        DBTabPersistence(db: db).saveProjectRecency([c, b, a])
        let relaunched = launch(db)
        XCTAssertEqual(relaunched.switchableProjectKeys, [a, b])
        XCTAssertEqual(DBTabPersistence(db: db).loadProjectRecency(), [a, b], "the active project moved to the front")
    }

    func testClosingEveryTabClearsTheKey() throws {
        let db = try TempleDB.inMemory()
        let app = launch(db)
        app.openSessions.openSession(Fixture.row("only", project: a.path))
        XCTAssertNotNil(try db.uiState(UIStateStore.Key.projectRecency))
        app.openSessions.closeTab(try XCTUnwrap(app.openSessions.openTab(forSessionID: "only")).id)
        XCTAssertNil(try db.uiState(UIStateStore.Key.projectRecency), "absent, not an empty list")
    }

    /// The same folder on two hosts is two projects, and stays two after a
    /// round trip.
    func testRecencyKeepsTheHost() throws {
        let db = try TempleDB.inMemory()
        let remote = ProjectKey(host: HostID(rawValue: "devbox"), path: a.path)
        DBTabPersistence(db: db).saveProjectRecency([remote, a])
        XCTAssertEqual(DBTabPersistence(db: db).loadProjectRecency(), [remote, a])
    }

    /// Unreadable means "follow tab order", never a throw and never another
    /// key's loss: the sidebar's state sits in the same table.
    func testAnUnreadableValueFallsBackToTabOrder() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        try useThreeProjects(first)
        first.sidebarVisibility = .detailOnly
        first.openSessions.prepareForQuit()
        try db.setUIState("{not json", for: UIStateStore.Key.projectRecency)

        let relaunched = launch(db)
        XCTAssertEqual(relaunched.switchableProjectKeys, [a, b, c])
        XCTAssertEqual(relaunched.sidebarVisibility, .detailOnly)
    }

    /// One bad element costs that element, not the list.
    func testMalformedElementsAreDropped() {
        let stored = """
        [{"host":"","path":"/work/b"}, 42, {"host":""}, {"path":""}, {"path":"/work/c"},
         {"host":"","path":"/work/b"}, {"host":42,"path":"/work/a"}, {"host":null,"path":"/work/d"}]
        """
        XCTAssertEqual(ProjectRecencyCodec.decode(stored), [b, c, ProjectKey(host: .local, path: "/work/d")],
                       "a missing or null host is this Mac, one that is not a string is no project; duplicates collapse")
        XCTAssertEqual(ProjectRecencyCodec.decode("\"/work/a\""), [])
        XCTAssertEqual(ProjectRecencyCodec.decode(nil), [])
    }

    /// "When I close the tabs in one project it goes back to the previous
    /// project, but to its first session, not the one I was in." Closing walks
    /// back through the tabs you visited, and after a relaunch that trail held
    /// only the tab you quit on, so the walk fell through to the first tab in
    /// the list.
    private func quitInBAfterLeavingAOnItsSecondTab(_ db: TempleDB) throws {
        let first = launch(db)
        for id in ["sa1", "sa2"] { first.openSessions.openSession(Fixture.row(id, project: a.path)) }
        first.openSessions.openSession(Fixture.row("sb1", project: b.path))
        first.openSessions.prepareForQuit()
        first.openSessions.tabs.map(\.id).forEach(first.openSessions.closeTab)
    }

    func testClosingAProjectAfterRelaunchReturnsToThePreviousProjectsLastTab() throws {
        let db = try TempleDB.inMemory()
        try quitInBAfterLeavingAOnItsSecondTab(db)

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sb1")
        relaunched.closeTab(try XCTUnwrap(relaunched.openTab(forSessionID: "sb1")).id)
        XCTAssertEqual(relaunched.activeProjectKey, a)
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sa2", "the tab you left a on, not its first")
    }

    func testSwitchingProjectAfterRelaunchLandsOnItsLastTab() throws {
        let db = try TempleDB.inMemory()
        try quitInBAfterLeavingAOnItsSecondTab(db)

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        relaunched.activateProject(a)
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sa2")
        relaunched.returnToPreviousTab()
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sb1")
    }

    /// Within one run the trail can run out too (it is capped): closing a
    /// project's last tab then goes to the most recent project, on its last tab.
    func testClosingWithNoTrailLeftFollowsRecency() throws {
        let db = try TempleDB.inMemory()
        let modelApp = launch(db)
        defer { withExtendedLifetime(modelApp) {} }
        let app = modelApp.openSessions
        for id in ["sa1", "sa2"] { app.openSession(Fixture.row(id, project: a.path)) }
        app.openSession(Fixture.row("sb1", project: b.path))
        app.openSession(Fixture.row("sc1", project: c.path))
        app.activateProject(b)
        app.activateProject(c)
        app.forgetActivationTrailForTesting()
        app.closeTab(try XCTUnwrap(app.openTab(forSessionID: "sc1")).id)
        XCTAssertEqual(app.activeTab?.sessionID, "sb1", "b was used after a")
        app.closeTab(try XCTUnwrap(app.openTab(forSessionID: "sb1")).id)
        XCTAssertEqual(app.activeTab?.sessionID, "sa2")
    }

    /// The trail itself comes back, not one tab per project: closing b2
    /// goes to b1, visited after a's tab, and ⌃⇥ lists what it listed at quit.
    func testTheTrailSurvivesRelaunchInOrder() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        for id in ["sa1", "sa2"] { first.openSessions.openSession(Fixture.row(id, project: a.path)) }
        for id in ["sb1", "sb2"] { first.openSessions.openSession(Fixture.row(id, project: b.path)) }
        let atQuit = first.openSessions.tabsByRecency.compactMap(\.sessionID)
        XCTAssertEqual(atQuit, ["sb2", "sb1", "sa2", "sa1"])
        first.openSessions.prepareForQuit()

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        XCTAssertEqual(relaunched.tabsByRecency.compactMap(\.sessionID), atQuit)
        relaunched.closeTab(try XCTUnwrap(relaunched.openTab(forSessionID: "sb2")).id)
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sb1")
        relaunched.closeTab(try XCTUnwrap(relaunched.openTab(forSessionID: "sb1")).id)
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sa2")
    }

    /// A switch inside one project is saved as it happens, the tab set too:
    /// after a force-quit (no `prepareForQuit`) the two agree.
    func testASameProjectSwitchIsSavedAtTheSwitch() throws {
        let db = try TempleDB.inMemory()
        let firstApp = launch(db)
        defer { withExtendedLifetime(firstApp) {} }
        let first = firstApp.openSessions
        for id in ["sa1", "sa2"] { first.openSession(Fixture.row(id, project: a.path)) }
        first.activate(try XCTUnwrap(first.openTab(forSessionID: "sa1")))

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sa1")
        XCTAssertEqual(relaunched.tabsByRecency.compactMap(\.sessionID), ["sa1", "sa2"])
    }

    /// An archived chip is no one's way back: walking back to it would open
    /// it, and an open is what brings an archived row back.
    func testArchivedChipsAreLeftOffTheRestoredTrail() throws {
        let db = try TempleDB.inMemory()
        try quitInBAfterLeavingAOnItsSecondTab(db)
        SessionOverlayStore(db: db).setArchived(true, sessionID: "sa2")

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        relaunched.closeTab(try XCTUnwrap(relaunched.openTab(forSessionID: "sb1")).id)
        XCTAssertEqual(relaunched.activeTab?.sessionID, "sa1")
        XCTAssertNil(relaunched.openTab(forSessionID: "sa2")?.surface, "never opened")
    }

    /// Quit on an archived tab and Temple comes back on the launcher; leaving
    /// History from there returns to the launcher, not to a tab from before
    /// the quit.
    func testLeavingHistoryAfterRelaunchOnTheLauncherOpensNothing() throws {
        let db = try TempleDB.inMemory()
        try quitInBAfterLeavingAOnItsSecondTab(db)
        SessionOverlayStore(db: db).setArchived(true, sessionID: "sb1")

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        XCTAssertNil(relaunched.activeTabID)
        relaunched.openHistory()
        relaunched.returnToPreviousTab()
        XCTAssertNil(relaunched.activeTab)
        XCTAssertTrue(relaunched.tabs.allSatisfy { $0.surface == nil }, "no agent started")
    }

    /// When the trail runs out, the fallback skips archived chips too: with
    /// only an archived one left, closing lands on the launcher.
    func testClosingNeverFallsBackOntoAnArchivedChip() throws {
        let db = try TempleDB.inMemory()
        let first = launch(db)
        first.openSessions.openSession(Fixture.row("sa1", project: a.path))
        first.openSessions.openSession(Fixture.row("sb1", project: b.path))
        first.openSessions.prepareForQuit()
        SessionOverlayStore(db: db).setArchived(true, sessionID: "sa1")

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        relaunched.closeTab(try XCTUnwrap(relaunched.openTab(forSessionID: "sb1")).id)
        XCTAssertNil(relaunched.activeTab)
        XCTAssertNil(relaunched.openTab(forSessionID: "sa1")?.surface, "never opened")
    }

    /// Back on the launcher after a relaunch, the order is still there for
    /// ⌃⇥ and ⌘K, and for the next save; closing History with ⌘W returns
    /// to the launcher as leaving it does.
    func testALauncherRelaunchKeepsTheOrder() throws {
        let db = try TempleDB.inMemory()
        let firstApp = launch(db)
        defer { withExtendedLifetime(firstApp) {} }
        let first = firstApp.openSessions
        for id in ["sa1", "sa2", "sa3"] { first.openSession(Fixture.row(id, project: a.path)) }
        first.activate(try XCTUnwrap(first.openTab(forSessionID: "sa2")))
        first.showHome()
        first.persist()
        first.prepareForQuit()

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        let relaunched = relaunchedApp.openSessions
        XCTAssertNil(relaunched.activeTabID)
        XCTAssertEqual(relaunched.tabsByRecency.compactMap(\.sessionID), ["sa2", "sa3", "sa1"])
        relaunched.openHistory()
        relaunched.closeTab(try XCTUnwrap(relaunched.tabs.first { $0.kind == .history }).id)
        XCTAssertNil(relaunched.activeTab)
        relaunched.persist()
        XCTAssertEqual(DBTabPersistence(db: db).loadVisitTrail().map(\.sessionID), ["sa1", "sa3", "sa2"])
    }

    /// History remembers where it was last reached from, not where it was
    /// first opened: reopened from a session by its chip, leaving it goes
    /// back to that session.
    func testHistoryGoesBackToWhereItWasLastReachedFrom() throws {
        let db = try TempleDB.inMemory()
        let modelApp = launch(db)
        defer { withExtendedLifetime(modelApp) {} }
        let model = modelApp.openSessions
        model.openSession(Fixture.row("sa1", project: a.path))
        model.showHome()
        model.openHistory()
        model.returnToPreviousTab()
        XCTAssertNil(model.activeTab, "opened from the launcher")

        model.activate(try XCTUnwrap(model.openTab(forSessionID: "sa1")))
        model.activate(tabID: try XCTUnwrap(model.tabs.first { $0.kind == .history }).id)
        model.returnToPreviousTab()
        XCTAssertEqual(model.activeTab?.sessionID, "sa1")
    }

    /// A chip can come back under the folder its row now states; its visit
    /// still finds it.
    func testAVisitFindsAChipThatCameBackUnderAnotherFolder() throws {
        let db = try TempleDB.inMemory()
        let persistence = DBTabPersistence(db: db)
        _ = persistence.saveAcknowledged([], trail: [TabVisit(project: ProjectKey(host: .local, path: "/old"), sessionID: "moved")])
        let model = OpenSessionsModel(surfaceFactory: FakeTerminalSurfaceFactory(), appearanceProvider: { .default },
                                      runtime: SessionRuntimeController(gracefulTimeout: 3),
                                      registry: InMemoryProcessRegistry(), persistence: persistence)
        model.sessionRow = { key in key.id == "moved" ? Fixture.row("moved", project: "/new") : nil }
        persistence.save([PersistedTab(sessionID: "moved", agent: .claude, projectPath: "/old", title: "t"),
                          PersistedTab(sessionID: "other", agent: .claude, projectPath: "/new", title: "t")])
        model.restore()
        XCTAssertEqual(model.tabsByRecency.compactMap(\.sessionID), ["moved", "other"])
    }

    /// The tab set and the trail are one transaction: a save that fails
    /// partway leaves both as they were, never one ahead of the other.
    func testTheTabSetAndTheTrailAreSavedTogetherOrNotAtAll() throws {
        let db = try TempleDB.inMemory()
        let persistence = DBTabPersistence(db: db)
        let kept = PersistedTab(sessionID: "kept", agent: .claude, projectPath: a.path, title: "t", isActive: true)
        XCTAssertTrue(persistence.saveAcknowledged([kept], trail: [TabVisit(project: a, sessionID: "kept")]))

        // The same tab twice breaks open_tabs' uniqueness after the trail
        // was written inside the transaction.
        let twice = PersistedTab(sessionID: "new", agent: .claude, projectPath: b.path, title: "t")
        XCTAssertFalse(persistence.saveAcknowledged([twice, twice], trail: [TabVisit(project: b, sessionID: "new")]))
        XCTAssertEqual(persistence.load().map(\.sessionID), ["kept"])
        XCTAssertEqual(persistence.loadVisitTrail(), [TabVisit(project: a, sessionID: "kept")])

        // A nil trail leaves the stored one alone.
        XCTAssertTrue(persistence.saveAcknowledged([kept, twice], trail: nil))
        XCTAssertEqual(persistence.loadVisitTrail(), [TabVisit(project: a, sessionID: "kept")])
    }

    /// Another Temple process on the same file (an installed app beside a
    /// dev build) can save its own trail in between: this process's next
    /// save writes its trail with its tab set, never the tab set alone.
    func testEverySaveCarriesItsOwnTrail() throws {
        let db = try TempleDB.inMemory()
        let modelApp = launch(db)
        defer { withExtendedLifetime(modelApp) {} }
        let model = modelApp.openSessions
        for id in ["sa1", "sa2"] { model.openSession(Fixture.row(id, project: a.path)) }
        let ours = DBTabPersistence(db: db).loadVisitTrail()
        XCTAssertEqual(ours.map(\.sessionID), ["sa1", "sa2"])

        try db.setUIState(VisitTrailCodec.encode([TabVisit(project: a, sessionID: "elsewhere")]),
                          for: UIStateStore.Key.tabVisitTrail)
        model.persist()
        XCTAssertEqual(DBTabPersistence(db: db).loadVisitTrail(), ours)
    }

    /// One action, one save: opening a tab, switching to another, closing
    /// the active one onto its neighbour each write the tab set once, and a
    /// relaunch that puts back what was saved writes nothing.
    func testEachActionSavesTheTabSetOnce() throws {
        let db = try TempleDB.inMemory()
        let firstApp = launch(db)
        defer { withExtendedLifetime(firstApp) {} }
        let model = firstApp.openSessions
        model.openSession(Fixture.row("sa1", project: a.path))

        var saves = model.acknowledgedSaves
        model.openSession(Fixture.row("sa2", project: a.path))
        XCTAssertEqual(model.acknowledgedSaves - saves, 1, "open in the same project")
        saves = model.acknowledgedSaves
        model.openSession(Fixture.row("sb1", project: b.path))
        XCTAssertEqual(model.acknowledgedSaves - saves, 1, "open in another project")
        saves = model.acknowledgedSaves
        model.activate(try XCTUnwrap(model.openTab(forSessionID: "sa2")))
        XCTAssertEqual(model.acknowledgedSaves - saves, 1, "switch")
        saves = model.acknowledgedSaves
        model.removeTab(try XCTUnwrap(model.openTab(forSessionID: "sa2")).id)
        XCTAssertEqual(model.activeTab?.sessionID, "sb1")
        XCTAssertEqual(model.acknowledgedSaves - saves, 1, "close onto another project's tab")
        saves = model.acknowledgedSaves
        model.removeTab(try XCTUnwrap(model.openTab(forSessionID: "sb1")).id)
        XCTAssertEqual(model.activeTab?.sessionID, "sa1")
        XCTAssertEqual(model.acknowledgedSaves - saves, 1, "close onto the previous project")
        model.prepareForQuit()

        let relaunchedApp = launch(db)
        defer { withExtendedLifetime(relaunchedApp) {} }
        XCTAssertEqual(relaunchedApp.openSessions.activeTab?.sessionID, "sa1")
        XCTAssertEqual(relaunchedApp.openSessions.acknowledgedSaves, 0, "restore writes nothing back")
    }

    func testTheTrailRoundTripsAndDropsWhatCannotBeRead() {
        let remote = ProjectKey(host: HostID(rawValue: "devbox"), path: a.path)
        let trail = [TabVisit(project: a, sessionID: "s1"), TabVisit(project: remote, sessionID: "s1"),
                     TabVisit(project: a, sessionID: "s2")]
        XCTAssertEqual(VisitTrailCodec.decode(VisitTrailCodec.encode(trail)), trail, "the host keeps two visits apart")
        XCTAssertNil(VisitTrailCodec.encode([]))
        let stored = """
        [{"path":"/work/b","session":"x"}, 42, {"path":"/work/c"}, {"path":"/work/c","session":""},
         {"host":"","path":"/work/a","session":"z"}, {"host":"","path":"/work/b","session":"x"}]
        """
        XCTAssertEqual(VisitTrailCodec.decode(stored),
                       [TabVisit(project: a, sessionID: "z"), TabVisit(project: b, sessionID: "x")],
                       "a visit listed twice counts where it was last")
        XCTAssertEqual(VisitTrailCodec.decode("{not json"), [])
        let long = (0..<200).map { TabVisit(project: a, sessionID: "s\($0)") }
        XCTAssertEqual(VisitTrailCodec.decode(VisitTrailCodec.encode(long)),
                       Array(long.suffix(VisitTrailCodec.limit)), "the most recent visits are kept")
    }

    func testTheListIsCapped() {
        let many = (0..<200).map { ProjectKey(host: .local, path: "/p\($0)") }
        let decoded = ProjectRecencyCodec.decode(ProjectRecencyCodec.encode(many))
        XCTAssertEqual(decoded, Array(many.prefix(ProjectRecencyCodec.limit)))
        XCTAssertNil(ProjectRecencyCodec.encode([]))
    }
}
