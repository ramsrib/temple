import XCTest
@testable import TempleUI
import TempleCore

/// The sidebar lists each project's open sessions first, then the rest by
/// activity, and takes its order again when something moves rows, unless
/// the pointer is over it (docs/designs/ux-pass-2026-11.md section 3).
@MainActor
final class SidebarOrderTests: XCTestCase {
    private var scheduledRecency: [@MainActor () -> Void] = []
    private var clock = Date(timeIntervalSince1970: 1_000)

    private func makeModel(_ rows: [Session], database: TempleDB? = nil) -> AppModel {
        let database = database ?? (try! TempleDB.inMemory())
        Fixture.join(rows, to: database)
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        model.scheduleSidebarRecencyRefresh = { [weak self] in self?.scheduledRecency.append($0) }
        // Fixture times are seconds after 1970: a clock just after them
        // keeps every row recent unless a test moves it.
        model.now = { [unowned self] in self.clock }
        model.receiveEngineSnapshot(SessionsSnapshot(generation: 1, resolutions: Dictionary(
            uniqueKeysWithValues: model.sessions.map { ($0.id, MemberResolution.confirmedAbsent) })))
        XCTAssertTrue(model.sidebarRanksFrozen)
        return model
    }

    private func rows() -> [Session] {
        [
            Fixture.row("a1", project: "/p/a", updated: 50),
            Fixture.row("a2", project: "/p/a", updated: 40),
            Fixture.row("a3", project: "/p/a", updated: 30),
            Fixture.row("b1", project: "/p/b", updated: 20),
            Fixture.row("b2", project: "/p/b", updated: 10),
        ]
    }

    private func ids(_ model: AppModel, _ path: String) -> [String] {
        model.displayProjects.first { $0.path == path }?.sessions.map(\.sessionID) ?? []
    }

    private func open(_ model: AppModel, _ id: String) {
        let row = model.sessions.first { $0.sessionID == id }!
        model.openSessions.openSession(row)
    }

    /// The `$tabs` sink hops to the main run loop.
    private func pump() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// Open sessions come first, in the session sort, not in tab order: the
    /// sidebar's order and the tab strip's are different things (owner).
    func testOpenSessionsComeFirstInTheSessionSortThenTheRest() {
        let model = makeModel(rows())
        open(model, "a3")
        open(model, "a2")
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a2", "a3", "a1"], "a2 was active more recently, whatever the tabs' order")
        XCTAssertTrue(model.inSidebarOpenGroup(SessionKey(id: "a3", host: .local)))
        XCTAssertFalse(model.inSidebarOpenGroup(SessionKey(id: "a1", host: .local)))
    }

    func testNothingMovesWhileThePointerIsOverTheSidebarAndEverythingLandsWhenItLeaves() {
        let model = makeModel(rows())
        model.sidebarPointerInside = true
        open(model, "a3")
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a1", "a2", "a3"], "held under the pointer")
        XCTAssertFalse(model.inSidebarOpenGroup(SessionKey(id: "a3", host: .local)))
        model.sidebarPointerInside = false
        XCTAssertEqual(ids(model, "/p/a"), ["a3", "a1", "a2"])
    }

    func testClosingATabMovesItsRowOutOfTheOpenGroup() {
        let model = makeModel(rows())
        open(model, "a3")
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a3", "a1", "a2"])
        let tab = model.openSessions.tabs.first { $0.sessionKey == SessionKey(id: "a3", host: .local) }!
        model.openSessions.closeTab(tab.id)
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a1", "a2", "a3"])
    }

    func testActivityReordersProjectsABeatLaterUnlessThePointerIsOverTheSidebar() {
        let model = makeModel(rows())
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"])
        model.overlay.touch(SessionKey(id: "b2", host: .local), at: Date(timeIntervalSince1970: 100))
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"], "not at once")
        XCTAssertEqual(scheduledRecency.count, 1, "one beat for any number of writes")
        model.sidebarPointerInside = true
        scheduledRecency.removeFirst()()
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"], "held under the pointer")
        model.sidebarPointerInside = false
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/b", "/p/a"])
        XCTAssertEqual(ids(model, "/p/b"), ["b2", "b1"])
    }

    func testCustomOrderKeepsTheDraggedOrderAgainstActivity() {
        let model = makeModel(rows())
        model.moveProject(Fixture.key("/p/b"), before: Fixture.key("/p/a"))
        XCTAssertEqual(model.sidebarOptions.sort, .custom, "a drag is a custom order")
        model.overlay.touch(SessionKey(id: "a3", host: .local), at: Date(timeIntervalSince1970: 200))
        scheduledRecency.forEach { $0() }
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/b", "/p/a"])
        model.setSidebarSort(.recentActivity)
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"])
    }

    func testAStoredCustomOrderStaysTheDefaultForSomeoneWhoDraggedBefore() {
        let database = try! TempleDB.inMemory()
        let first = makeModel(rows(), database: database)
        first.moveProject(Fixture.key("/p/b"), before: Fixture.key("/p/a"))
        // A build before the menu stored the order but no sort.
        try! database.setUIState(nil, for: UIStateStore.SidebarKey.sort)
        let next = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                            engines: [FakeEngine(CatalogFixtureIndex(projects: []))], database: database,
                            settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        XCTAssertEqual(next.sidebarOptions.sort, .custom)
        XCTAssertNil(UIStateStore(db: database).string(UIStateStore.SidebarKey.sort), "read, never written back")
    }

    func testNameSortAndMachineGrouping() {
        let host = HostID(rawValue: "box")
        let model = makeModel([
            Fixture.row("z", project: "/p/zeta", updated: 50),
            Fixture.row("r", project: "/p/alpha", updated: 40, host: host),
            Fixture.row("m", project: "/p/mid", updated: 30),
        ])
        model.setSidebarSort(.name)
        model.setSidebarGrouping(.project)
        XCTAssertEqual(model.displayProjects.map(\.key.name), ["alpha", "mid", "zeta"])
        model.setSidebarGrouping(.machine)
        XCTAssertEqual(model.displayProjects.map(\.key), [Fixture.key("/p/mid"), Fixture.key("/p/zeta"),
                                                           ProjectKey(host: host, path: "/p/alpha")],
                       "this Mac first, each machine in the sort's order")
    }

    /// Grouped by machine, the cap is each machine's: a cap over the whole
    /// list kept this Mac's first projects and cut the host's, which come
    /// after them, so the host's projects and heading never showed (owner,
    /// 2026-11-29: a remote session open and in use, and no host heading).
    func testTheProjectCapIsPerMachineWhenGroupedByMachine() {
        let host = HostID(rawValue: "box")
        let local = (0..<(AppModel.projectCap + 2)).map {
            Fixture.row("l\($0)", project: "/p/local\($0)", updated: TimeInterval(100 - $0))
        }
        let model = makeModel(local + [Fixture.row("r", project: "/p/remote", updated: 1, host: host)])
        model.setSidebarGrouping(.machine)
        open(model, "l0")
        pump()
        let remote = ProjectKey(host: host, path: "/p/remote")
        let capped = model.cappedDisplayProjects
        XCTAssertEqual(capped.filter { $0.key.host.isLocal }.count, AppModel.projectCap)
        XCTAssertEqual(capped.last?.key, remote, "the host's project, after this Mac's")
        XCTAssertEqual(model.hiddenProjectsCount, 2, "only this Mac's overflow is folded")

        model.setSidebarGrouping(.project)
        XCTAssertFalse(model.cappedDisplayProjects.contains { $0.key == remote },
                       "ungrouped, one cap over the whole list as before")
    }

    /// Twelve projects, `p00` the most recent and `p11` the oldest.
    private func twelve() -> [Session] {
        (0..<12).map { Fixture.row(String(format: "s%02d", $0), project: String(format: "/p/p%02d", $0),
                                   updated: TimeInterval(100 - $0)) }
    }

    private func shownNames(_ model: AppModel) -> [String] { model.cappedDisplayProjects.map(\.key.name) }

    /// Every project with a session open shows, however far down the sort
    /// it is; closed ones fill the rest of the cap (owner, 2026-11-29: ⌘P
    /// listed thirteen open projects and the sidebar hid five of them).
    func testOpenProjectsAlwaysShowAndClosedOnesFillTheRestOfTheCap() {
        let model = makeModel(twelve())
        for id in ["s09", "s10", "s11"] { open(model, id) }
        pump()
        model.setSidebarSort(.recentActivity)
        XCTAssertEqual(Set(shownNames(model)),
                       Set(["p09", "p10", "p11", "p00", "p01", "p02", "p03", "p04"]))
        XCTAssertEqual(model.hiddenProjectsCount, 4)
    }

    /// Under Name the closed fill is still the most recent projects, not
    /// the alphabet's first, and they are listed A to Z.
    func testUnderNameClosedProjectsFillByRecencyAndListByName() {
        let rows = (0..<12).map { Fixture.row(String(format: "s%02d", $0), project: String(format: "/p/p%02d", $0),
                                              updated: TimeInterval($0)) }  // p11 the most recent
        let model = makeModel(rows)
        model.setSidebarSort(.name)
        XCTAssertEqual(shownNames(model), ["p04", "p05", "p06", "p07", "p08", "p09", "p10", "p11"])
    }

    /// Under Custom the person's order decides which closed projects fill:
    /// one dragged to the top is one they expect to see.
    func testUnderCustomClosedProjectsFillInTheDraggedOrder() {
        let model = makeModel(twelve())
        model.moveProject(Fixture.key("/p/p11"), before: Fixture.key("/p/p00"))
        XCTAssertEqual(model.sidebarOptions.sort, .custom)
        XCTAssertEqual(shownNames(model).first, "p11", "the oldest, dragged to the top, shows")
        XCTAssertEqual(shownNames(model).count, AppModel.projectCap)
    }

    private static let day: TimeInterval = 86_400

    /// Three projects active this week and three last active ten days ago,
    /// well under the cap. `q` for quiet.
    private func mixedRecency() -> [Session] {
        let now = 10 * Self.day
        return ["r0", "r1", "r2"].enumerated().map {
            Fixture.row($1, project: "/p/\($1)", updated: now - TimeInterval($0 + 1) * 3_600)
        } + ["q0", "q1", "q2"].enumerated().map {
            Fixture.row($1, project: "/p/\($1)", updated: TimeInterval($0 + 1))
        }
    }

    /// A project with nothing open and nothing from the last week doesn't
    /// fill the cap: it showed as a heading over a lone "Show N older"
    /// (owner, 2026-12-03). It waits behind "N more projects" instead,
    /// under Recent Activity and under Name alike.
    func testQuietProjectsWaitBehindTheFoldUnderRecentActivityAndName() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        for sort in [SidebarOptions.Sort.recentActivity, .name] {
            model.setSidebarSort(sort)
            let blocks = model.sidebarBlocks(model.displayProjects)
            XCTAssertEqual(Set(blocks.flatMap(\.shown).map(\.key.name)), ["r0", "r1", "r2"], "\(sort)")
            XCTAssertEqual(Set(blocks.flatMap(\.folded).map(\.key.name)), ["q0", "q1", "q2"], "\(sort)")
            XCTAssertEqual(model.hiddenProjectsCount, 3, "\(sort)")
        }
    }

    /// An open session makes a project show however quiet the rest of it is.
    func testAQuietProjectWithASessionOpenShows() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        open(model, "q1")
        open(model, "r0")
        pump()
        XCTAssertEqual(model.openSessions.activeProjectKey, Fixture.key("/p/r0"), "q1 shows by being open, not active")
        XCTAssertFalse(model.inSidebarRecent(model.sessions.first { $0.sessionID == "q1" }!), "nor by being recent")
        XCTAssertTrue(shownNames(model).contains("q1"))
        XCTAssertFalse(shownNames(model).contains("q0"))
    }

    /// Under Recent Activity, a quiet project that shows anyway (it has a
    /// session open) or that the fold revealed takes a drop like any other,
    /// and the project lands where it was dropped (Mentes aa11b161).
    func testADropOnARevealedQuietProjectHoldsUnderRecentActivity() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        model.setSidebarSort(.recentActivity)
        open(model, "q1")
        pump()
        let q1 = Fixture.key("/p/q1"), r0 = Fixture.key("/p/r0"), r1 = Fixture.key("/p/r1"), q0 = Fixture.key("/p/q0")
        XCTAssertTrue(shownNames(model).contains("q1"))

        XCTAssertTrue(model.projectDropHolds(r0, at: .bottom, of: q1))
        XCTAssertTrue(model.projectDropHolds(q1, at: .top, of: r1))
        model.moveProject(r0, after: q1)
        let order = model.sidebarBlocks(model.displayProjects).flatMap { $0.shown + $0.folded }.map(\.key)
        XCTAssertEqual(order.firstIndex(of: q1).map { $0 + 1 }, order.firstIndex(of: r0), "\(order.map(\.name))")

        XCTAssertEqual(model.sidebarOptions.sort, .custom, "a drop is a custom order")

        // One the fold revealed, on a sidebar still sorted by activity.
        let fresh = makeModel(mixedRecency())
        fresh.setSidebarSort(.recentActivity)
        fresh.sidebarFolds.expandedBlocks.insert(.local)
        let block = fresh.sidebarBlocks(fresh.displayProjects)[0]
        XCTAssertTrue(block.folded.contains { $0.key == q0 }, "\(block.folded.map(\.key.name))")
        XCTAssertTrue(fresh.projectDropHolds(r1, at: .bottom, of: q0))
        fresh.moveProject(r1, after: q0)
        let after = fresh.sidebarBlocks(fresh.displayProjects).flatMap { $0.shown + $0.folded }.map(\.key)
        XCTAssertEqual(after.firstIndex(of: q0).map { $0 + 1 }, after.firstIndex(of: r1), "\(after.map(\.name))")
    }

    /// Under Custom the person's order still decides: a quiet project they
    /// placed fills the cap as before.
    func testUnderCustomQuietProjectsStillFill() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        model.moveProject(Fixture.key("/p/q2"), before: Fixture.key("/p/r0"))
        XCTAssertEqual(model.sidebarOptions.sort, .custom)
        XCTAssertEqual(Set(shownNames(model)), ["q2", "r0", "r1", "r2", "q0", "q1"])
        XCTAssertEqual(model.hiddenProjectsCount, 0)
    }

    /// A search lists every match, quiet or not.
    func testASearchListsQuietProjectsToo() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        model.searchText = "Title"
        XCTAssertEqual(Set(shownNames(model)), ["r0", "r1", "r2", "q0", "q1", "q2"])
        XCTAssertEqual(model.hiddenProjectsCount, 0)
    }

    /// Grouped by machine, a host whose projects are all quiet keeps its
    /// heading, with every project behind its own fold.
    func testAHostWithOnlyQuietProjectsFoldsThemAll() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let host = HostID(rawValue: "box")
        let model = makeModel(mixedRecency() + [
            Fixture.row("h0", project: "/h/h0", updated: 1, host: host),
            Fixture.row("h1", project: "/h/h1", updated: 2, host: host),
        ])
        model.setSidebarGrouping(.machine)
        let blocks = model.sidebarBlocks(model.displayProjects)
        XCTAssertEqual(blocks.map(\.host), [.local, host])
        XCTAssertEqual(blocks[1].shown.count, 0)
        XCTAssertEqual(Set(blocks[1].folded.map(\.key.name)), ["h0", "h1"])
    }

    /// Going quiet is read through the hold: a project whose last session
    /// ages out of the week while the pointer is over the sidebar stays put,
    /// and folds once the pointer leaves.
    func testAProjectThatGoesQuietUnderThePointerWaitsForItToLeave() {
        clock = Date(timeIntervalSince1970: 10 * Self.day)
        let model = makeModel(mixedRecency())
        XCTAssertTrue(shownNames(model).contains("r2"))
        model.sidebarPointerInside = true
        clock = Date(timeIntervalSince1970: 17 * Self.day)
        model.requestSidebarRefresh()
        XCTAssertTrue(shownNames(model).contains("r2"), "held under the pointer")
        model.sidebarPointerInside = false  // the pending refresh lands on leaving
        XCTAssertEqual(shownNames(model), [], "all six are quiet now")
        XCTAssertEqual(model.hiddenProjectsCount, 6)
    }

    /// Expanding "N more projects" reveals the folded ones AFTER the shown
    /// ones, each part in the sort's order, so nothing on screen moves
    /// (owner, 2026-11-29); in sort order they landed between shown ones.
    func testFoldedProjectsFollowTheShownOnesEachInTheSortsOrder() {
        let model = makeModel(twelve())
        for id in ["s10", "s11"] { open(model, id) }
        pump()
        model.setSidebarSort(.name)
        let blocks = model.sidebarBlocks(model.displayProjects)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertNil(blocks[0].host)
        XCTAssertEqual(blocks[0].shown.map(\.key.name), ["p00", "p01", "p02", "p03", "p04", "p05", "p10", "p11"],
                       "the open two and the six most recent closed, A to Z")
        XCTAssertEqual(blocks[0].folded.map(\.key.name), ["p06", "p07", "p08", "p09"], "the rest, A to Z, after them")
    }

    /// Grouped by machine, each machine is a block with its own fold.
    func testEachMachineIsABlockWithItsOwnFold() {
        let host = HostID(rawValue: "box")
        let remote = (0..<(AppModel.projectCap + 1)).map {
            Fixture.row("r\($0)", project: "/r/r\($0)", updated: TimeInterval(50 - $0), host: host)
        }
        let model = makeModel(twelve() + remote)
        model.setSidebarGrouping(.machine)
        let blocks = model.sidebarBlocks(model.displayProjects)
        XCTAssertEqual(blocks.map(\.host), [.local, host])
        XCTAssertEqual(blocks.map(\.shown.count), [AppModel.projectCap, AppModel.projectCap])
        XCTAssertEqual(blocks.map(\.folded.count), [4, 1])
        XCTAssertEqual(blocks[1].folded.map(\.key.name), ["r8"], "a host's overflow stays under its heading")
    }

    /// A drop is read against the screen's order: under Name with the fold
    /// open, the folded project listed last and dropped above the first
    /// shown one moves there (review, 2026-11-29: the sort's order already
    /// had it there, so the drop did nothing).
    func testAProjectDropFollowsTheScreensOrder() {
        let rows = (0..<9).map { Fixture.row(String(format: "s%02d", $0), project: String(format: "/p/p%02d", $0),
                                             updated: TimeInterval($0)) }  // p00 the oldest
        let model = makeModel(rows)
        model.setSidebarSort(.name)
        let block = model.sidebarBlocks(model.displayProjects)[0]
        XCTAssertEqual(block.folded.map(\.key.name), ["p00"])
        XCTAssertEqual(block.shown.first?.key.name, "p01")
        model.moveProject(Fixture.key("/p/p00"), before: Fixture.key("/p/p01"))
        XCTAssertEqual(model.sidebarOptions.sort, .custom)
        XCTAssertEqual(model.displayProjects.first?.key.name, "p00", "the drop landed where it was dropped")
    }

    /// The arrow keys walk the screen's order: a folded project's sessions
    /// come after the shown projects', as the open fold lists them, and
    /// only once it is open (Mentes 9cd57d57: ↓ past the last row on screen
    /// highlighted a session nobody could see, and Return opened it).
    func testTheKeyboardWalksTheScreensOrder() {
        let rows = (0..<9).map { Fixture.row(String(format: "s%02d", $0), project: String(format: "/p/p%02d", $0),
                                             updated: TimeInterval($0)) }
        let model = makeModel(rows)
        model.setSidebarSort(.name)
        XCTAssertEqual(model.highlightableSessions.map(\.sessionID).first, "s01")
        XCTAssertEqual(model.highlightableSessions.map(\.sessionID).last, "s08", "p00 is folded away")
        model.sidebarFolds.expandedBlocks.insert(.local)
        XCTAssertEqual(model.highlightableSessions.map(\.sessionID).last, "s00")

        for _ in 0..<20 { model.moveHighlight(by: 1) }
        XCTAssertEqual(model.highlightedID?.id, "s00")
        model.sidebarFolds.expandedBlocks.remove(.local)
        model.highlightedID = nil
        for _ in 0..<20 { model.moveHighlight(by: 1) }
        XCTAssertEqual(model.highlightedID?.id, "s08", "↓ stops at the last row on screen")
    }

    /// A drag shows a line only where the project will land (Mentes
    /// 9cd57d57): an open project, which the cap always shows, can't go
    /// among the folded ones (it showed back above them); a closed one can,
    /// and just after the last shown project is fine for both.
    func testAnOpenProjectCantBeDroppedAmongTheFoldedOnes() {
        let rows = (0..<11).map { Fixture.row(String(format: "s%02d", $0), project: String(format: "/p/p%02d", $0),
                                             updated: TimeInterval($0)) }
        let model = makeModel(rows)
        model.setSidebarSort(.custom)
        open(model, "s05")
        pump()
        let block = model.sidebarBlocks(model.displayProjects)[0]
        XCTAssertGreaterThanOrEqual(block.folded.count, 2)
        let openKey = Fixture.key("/p/p05")
        XCTAssertTrue(block.shown.contains { $0.key == openKey })
        let closedShown = try! XCTUnwrap(block.shown.first { $0.key != openKey }).key
        let firstFolded = block.folded[0].key, secondFolded = block.folded[1].key

        XCTAssertFalse(model.projectDropHolds(openKey, at: .bottom, of: firstFolded))
        XCTAssertFalse(model.projectDropHolds(openKey, at: .top, of: secondFolded))
        XCTAssertTrue(model.projectDropHolds(openKey, at: .top, of: firstFolded), "just after the last shown")
        XCTAssertTrue(model.projectDropHolds(closedShown, at: .bottom, of: firstFolded))
        XCTAssertFalse(model.projectDropHolds(openKey, at: .top, of: openKey))

        // A closed one dropped among them shows where it was dropped.
        model.moveProject(closedShown, after: firstFolded)
        let after = model.sidebarBlocks(model.displayProjects)[0]
        let screen = (after.shown + after.folded).map(\.key)
        XCTAssertEqual(screen.firstIndex(of: closedShown).map { screen[$0 - 1] }, firstFolded)
    }

    /// A search shows closed projects even with Open Only on; a drop on one
    /// of them reorders (Mentes 9cd57d57: the list a drop edited left them
    /// out, so the drop did nothing).
    func testAProjectDropWorksOnClosedProjectsASearchShowsUnderOpenOnly() {
        let rows = (0..<3).map { Fixture.row("s\($0)", project: "/p/p\($0)", title: "Title \($0)", updated: TimeInterval($0)) }
        let model = makeModel(rows)
        model.setSidebarSort(.name)
        model.setSidebarOpenOnly(true)
        model.searchText = "Title"
        XCTAssertEqual(model.displayProjects.map(\.key.name), ["p0", "p1", "p2"])
        XCTAssertTrue(model.projectDropHolds(Fixture.key("/p/p2"), at: .top, of: Fixture.key("/p/p0")))
        model.moveProject(Fixture.key("/p/p2"), before: Fixture.key("/p/p0"))
        XCTAssertEqual(model.sidebarOptions.sort, .custom)
        XCTAssertEqual(model.displayProjects.map(\.key.name), ["p2", "p0", "p1"])
    }

    /// A folded project's rows, and those past its "Show N older", are not
    /// walked; Show older brings them in.
    func testTheKeyboardSkipsAFoldedProjectAndRowsPastShowOlder() {
        let many = (0..<9).map { Fixture.row(String(format: "m%02d", $0), project: "/p/many", updated: TimeInterval(100 + $0)) }
        let model = makeModel(many + [Fixture.row("x", project: "/p/other", updated: 50)])
        let walked = { model.highlightableSessions.map(\.sessionID) }
        let manyKey = Fixture.key("/p/many")
        XCTAssertEqual(walked().filter { $0.hasPrefix("m") }.count, SidebarOptions.rowsBeforeShowMore)
        model.sidebarFolds.extraRows[manyKey] = 10
        XCTAssertEqual(walked().filter { $0.hasPrefix("m") }.count, 9)
        model.sidebarFolds.collapsedProjects.insert(manyKey)
        XCTAssertEqual(walked(), ["x"])
    }

    func testOpenOnlyListsOpenSessionsAndOnlyProjectsWithOne() {
        let model = makeModel(rows())
        open(model, "a2")
        pump()
        model.setSidebarOpenOnly(true)
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a"])
        XCTAssertEqual(ids(model, "/p/a"), ["a2"])
        model.searchText = "Title"
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"], "a search finds everything")
    }

    func testOptionsPersistOneKeyEachAndOnlyWhenChosen() {
        let database = try! TempleDB.inMemory()
        let model = makeModel(rows(), database: database)
        let store = UIStateStore(db: database)
        XCTAssertNil(store.string(UIStateStore.SidebarKey.openOnly))
        model.setSidebarOpenOnly(true)
        model.setSidebarSessionSort(.name)
        let reread = UIStateStore(db: database)
        XCTAssertEqual(reread.string(UIStateStore.SidebarKey.openOnly), "1")
        XCTAssertEqual(reread.string(UIStateStore.SidebarKey.sessionSort), "name")
        XCTAssertNil(reread.string(UIStateStore.SidebarKey.grouping))
        XCTAssertEqual(reread.sidebarOptions(customByDefault: false),
                       SidebarOptions(sessionSort: .name, openOnly: true))
        model.setSidebarOpenOnly(false)
        XCTAssertNil(UIStateStore(db: database).string(UIStateStore.SidebarKey.openOnly), "off is the default: no key")
    }

    // MARK: Session sort

    private func titled() -> [Session] {
        [
            Fixture.row("c", project: "/p/a", title: "Charlie", updated: 50),
            Fixture.row("a", project: "/p/a", title: "Alpha", updated: 40),
            Fixture.row("b", project: "/p/a", title: "Bravo", updated: 30),
        ]
    }

    func testSessionsSortByNameWithoutMovingProjects() {
        let model = makeModel(titled() + [Fixture.row("z", project: "/p/z", updated: 10)])
        model.setSidebarSessionSort(.name)
        XCTAssertEqual(ids(model, "/p/a"), ["a", "b", "c"])
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/z"], "projects keep their own sort")
    }

    func testOpenSessionsStayFirstWhateverTheSessionSort() {
        let model = makeModel(titled())
        open(model, "c")
        pump()
        model.setSidebarSessionSort(.name)
        XCTAssertEqual(ids(model, "/p/a"), ["c", "a", "b"])
    }

    func testSessionsSortByDateStartedFromTheTranscriptElseWhenTempleSawThem() throws {
        let database = try TempleDB.inMemory()
        try database.join(sessionID: "old", via: .imported, agent: .claude,
                          core: SessionCore(directory: "/p/a", directorySource: .transcript, title: "Old",
                                            lastActiveAt: Date(timeIntervalSince1970: 90),
                                            startedAt: Date(timeIntervalSince1970: 5)))
        try database.join(sessionID: "new", via: .imported, agent: .claude,
                          core: SessionCore(directory: "/p/a", directorySource: .transcript, title: "New",
                                            lastActiveAt: Date(timeIntervalSince1970: 50),
                                            startedAt: Date(timeIntervalSince1970: 40)))
        let model = makeModel([], database: database)
        XCTAssertEqual(ids(model, "/p/a"), ["old", "new"], "by activity")
        model.setSidebarSessionSort(.dateStarted)
        XCTAssertEqual(ids(model, "/p/a"), ["new", "old"], "newest start first")
    }

    func testDraggingASessionMakesACustomOrderThatSurvivesARelaunch() throws {
        let database = try TempleDB.inMemory()
        let model = makeModel(titled(), database: database)
        XCTAssertEqual(ids(model, "/p/a"), ["c", "a", "b"])
        model.moveSession(SessionKey(id: "b", host: .local), before: SessionKey(id: "c", host: .local))
        XCTAssertEqual(model.sidebarOptions.sessionSort, .custom)
        XCTAssertEqual(ids(model, "/p/a"), ["b", "c", "a"])
        // Activity no longer moves them.
        model.overlay.touch(SessionKey(id: "a", host: .local), at: Date(timeIntervalSince1970: 500))
        scheduledRecency.forEach { $0() }
        XCTAssertEqual(ids(model, "/p/a"), ["b", "c", "a"])

        let next = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                            engines: [FakeEngine(CatalogFixtureIndex(projects: []))], database: database,
                            settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        next.receiveEngineSnapshot(SessionsSnapshot(generation: 1, resolutions: Dictionary(
            uniqueKeysWithValues: next.sessions.map { ($0.id, MemberResolution.confirmedAbsent) })))
        XCTAssertEqual(ids(next, "/p/a"), ["b", "c", "a"])
        // A session nobody placed comes in above the placed ones.
        next.overlay.join("d", via: .created, agent: .claude, core: SessionCore(directory: "/p/a"))
        XCTAssertEqual(ids(next, "/p/a").first, "d")
    }

    /// A search shows closed sessions even with Open Only on; dragging one
    /// of them still reorders.
    func testADragStillWorksOnClosedRowsASearchShowsUnderOpenOnly() {
        let model = makeModel(titled())
        model.setSidebarOpenOnly(true)
        model.searchText = "a"
        model.moveSession(SessionKey(id: "b", host: .local), before: SessionKey(id: "c", host: .local))
        XCTAssertEqual(model.sidebarOptions.sessionSort, .custom)
        XCTAssertEqual(model.sessionOrder[Fixture.key("/p/a")], ["b", "c", "a"])
    }

    /// A person's own rename moves the row at once under a Name sort; a
    /// name that changes otherwise (here, the overlay directly, as a fill
    /// does) waits for the pointer to leave.
    func testARenameMovesAtOnceAndOtherNameChangesWaitForThePointer() {
        let model = makeModel(titled())
        model.setSidebarSessionSort(.name)
        model.sidebarPointerInside = true
        model.renameSession(SessionKey(id: "b", host: .local), to: "Zulu")
        XCTAssertEqual(ids(model, "/p/a"), ["a", "c", "b"], "the person's rename lands now")
        model.sidebarPointerInside = false
        model.requestSidebarRefresh()
        model.overlay.rename(SessionKey(id: "b", host: .local), to: "Bravo")
        scheduledRecency.forEach { $0() }
        scheduledRecency.removeAll()
        model.requestSidebarRefresh()
        XCTAssertEqual(ids(model, "/p/a"), ["a", "b", "c"])
    }

    func testANameFilledUnderThePointerWaitsForItToLeave() {
        let model = makeModel(titled())
        model.setSidebarSessionSort(.name)
        XCTAssertEqual(ids(model, "/p/a"), ["a", "b", "c"])
        model.sidebarPointerInside = true
        model.overlay.rename(SessionKey(id: "c", host: .local), to: "Aardvark")
        scheduledRecency.forEach { $0() }
        XCTAssertEqual(ids(model, "/p/a"), ["a", "b", "c"], "held")
        model.sidebarPointerInside = false
        model.requestSidebarRefresh()
        XCTAssertEqual(ids(model, "/p/a"), ["c", "a", "b"])
    }

    /// Dragging an open session reorders the open rows, saves a Custom
    /// order, and leaves the tabs as they were.
    func testDraggingAnOpenSessionReordersTheOpenRowsAndNotTheTabs() {
        let model = makeModel(rows())
        open(model, "a3")
        open(model, "a2")
        pump()
        let tabsBefore = model.openSessions.tabs.map(\.sessionKey)
        model.moveSession(SessionKey(id: "a3", host: .local), before: SessionKey(id: "a2", host: .local))
        XCTAssertEqual(ids(model, "/p/a"), ["a3", "a2", "a1"])
        XCTAssertEqual(model.sidebarOptions.sessionSort, .custom)
        XCTAssertEqual(model.openSessions.tabs.map(\.sessionKey), tabsBefore, "the tab strip keeps its own order")
    }

    /// Open and closed sessions don't mix: an open one can't be placed
    /// among the closed ones, or the other way round.
    func testASessionCantBePlacedAcrossTheOpenAndClosedGroups() {
        let model = makeModel(rows())
        open(model, "a3")
        pump()
        model.moveSession(SessionKey(id: "a3", host: .local), after: SessionKey(id: "a1", host: .local))
        model.moveSession(SessionKey(id: "a2", host: .local), before: SessionKey(id: "a3", host: .local))
        XCTAssertEqual(ids(model, "/p/a"), ["a3", "a1", "a2"])
        XCTAssertEqual(model.sidebarOptions.sessionSort, .recentActivity, "nothing was placed")
    }

    /// The first drag makes the sort Custom, and only the dragged row
    /// moves: the rows of the other group and of other projects stay as
    /// they were shown (they fell back to activity order).
    func testBecomingCustomKeepsEveryOtherRowWhereItWasShown() {
        let model = makeModel(titled() + [
            Fixture.row("y", project: "/p/z", title: "Yankee", updated: 20),
            Fixture.row("x", project: "/p/z", title: "Xray", updated: 10),
            Fixture.row("e", project: "/p/a", title: "Echo", updated: 5),
            Fixture.row("d", project: "/p/a", title: "Delta", updated: 4),
        ])
        model.setSidebarSessionSort(.name)
        open(model, "c")
        open(model, "a")
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a", "c", "b", "d", "e"])
        XCTAssertEqual(ids(model, "/p/z"), ["x", "y"])
        model.moveSession(SessionKey(id: "e", host: .local), before: SessionKey(id: "b", host: .local))
        XCTAssertEqual(model.sidebarOptions.sessionSort, .custom)
        XCTAssertEqual(ids(model, "/p/a"), ["a", "c", "e", "b", "d"], "the open rows kept their shown order")
        XCTAssertEqual(ids(model, "/p/z"), ["x", "y"], "another project kept its shown order")
    }

    /// A row dropped where it already is writes nothing and keeps the sort.
    func testADropInPlaceChangesNothing() {
        let model = makeModel(rows())
        model.moveSession(SessionKey(id: "a1", host: .local), before: SessionKey(id: "a2", host: .local))
        XCTAssertEqual(ids(model, "/p/a"), ["a1", "a2", "a3"])
        XCTAssertEqual(model.sidebarOptions.sessionSort, .recentActivity)
    }

    /// Where a dragged row lands: rounded to the nearest slot, clamped to
    /// its group; the row stays under the pointer inside the group's span.
    func testReorderMathFollowsThePointerAndStaysInTheGroup() {
        XCTAssertEqual(SessionReorderMath.slot(from: 2, count: 4, translation: 0, rowHeight: 32), 2)
        XCTAssertEqual(SessionReorderMath.slot(from: 2, count: 4, translation: 15, rowHeight: 32), 2)
        XCTAssertEqual(SessionReorderMath.slot(from: 2, count: 4, translation: 17, rowHeight: 32), 3)
        XCTAssertEqual(SessionReorderMath.slot(from: 2, count: 4, translation: -70, rowHeight: 32), 0)
        XCTAssertEqual(SessionReorderMath.slot(from: 2, count: 4, translation: 500, rowHeight: 32), 3, "clamped to the group")
        XCTAssertEqual(SessionReorderMath.offset(from: 2, to: 3, count: 4, translation: 20, rowHeight: 32), -12)
        XCTAssertEqual(SessionReorderMath.offset(from: 2, to: 3, count: 4, translation: 500, rowHeight: 32), 0,
                       "past the group's end it rests in the last slot")
        XCTAssertEqual(SessionReorderMath.offset(from: 0, to: 0, count: 4, translation: -40, rowHeight: 32), 0)
    }

    func testASessionDropAcrossProjectsDoesNothing() {
        let model = makeModel(rows())
        model.moveSession(SessionKey(id: "b1", host: .local), before: SessionKey(id: "a1", host: .local))
        XCTAssertEqual(model.sidebarOptions.sessionSort, .recentActivity)
        XCTAssertEqual(ids(model, "/p/b"), ["b1", "b2"])
    }

    func testOpenRowsKeepTheirPlacesUnderThePointerWhenATabCloses() {
        let model = makeModel(rows())
        open(model, "a3")
        open(model, "a2")
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a2", "a3", "a1"])
        model.sidebarPointerInside = true
        let tab = model.openSessions.tabs.first { $0.sessionKey == SessionKey(id: "a3", host: .local) }!
        model.openSessions.closeTab(tab.id)
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a2", "a3", "a1"], "the closed row keeps its place while held")
        model.sidebarPointerInside = false
        XCTAssertEqual(ids(model, "/p/a"), ["a2", "a1", "a3"])
    }

    /// A tab learning its session (a pending Codex tab adopting its row)
    /// changes no tab array; the row still joins the open group.
    func testATabThatLearnsItsSessionJoinsTheOpenGroup() {
        let model = makeModel(rows())
        open(model, "a1")
        pump()
        let tab = model.openSessions.tabs.first { $0.sessionKey == SessionKey(id: "a1", host: .local) }!
        tab.sessionID = "a3"
        pump()
        XCTAssertEqual(ids(model, "/p/a"), ["a3", "a1", "a2"])
    }

    /// Activity that only brings a row into the recent window still lands.
    func testARowThatBecomesRecentIsListedAfterTheBeat() {
        clock = Date()
        let model = makeModel(rows())
        let b2 = SessionKey(id: "b2", host: .local)
        XCTAssertFalse(model.inSidebarRecent(model.sessions.first { $0.id == b2 }!), "1970 is not recent")
        model.overlay.touch(b2, at: Date())
        let published = expectation(description: "published")
        let watch = model.objectWillChange.sink { published.fulfill() }
        scheduledRecency.removeFirst()()
        wait(for: [published], timeout: 1)
        watch.cancel()
        XCTAssertTrue(model.inSidebarRecent(model.sessions.first { $0.id == b2 }!))
    }

    func testLeavingTheSidebarMidDragStillWaitsForTheDrop() {
        let model = makeModel(rows())
        model.sidebarPointerInside = true
        model.beginProjectDrag(Fixture.key("/p/b"))
        model.overlay.touch(SessionKey(id: "b2", host: .local), at: Date(timeIntervalSince1970: 100))
        scheduledRecency.removeFirst()()
        model.sidebarPointerInside = false
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/a", "/p/b"], "the drag holds it")
        model.endProjectDrag()
        XCTAssertEqual(model.displayProjects.map(\.path), ["/p/b", "/p/a"])
    }

    func testCompactAge() {
        let now = Date(timeIntervalSince1970: 10_000_000)
        func age(_ seconds: TimeInterval) -> String { RelativeTime.compact(from: now.addingTimeInterval(-seconds), now: now) }
        XCTAssertEqual(age(30), "now")
        XCTAssertEqual(age(12 * 60), "12m")
        XCTAssertEqual(age(3 * 3600), "3h")
        XCTAssertEqual(age(2 * 86_400), "2d")
        XCTAssertEqual(age(15 * 86_400), "2w")
        XCTAssertEqual(age(65 * 86_400), "2mo")
        XCTAssertEqual(age(800 * 86_400), "2y")
        XCTAssertEqual(RelativeTime.compact(from: now.addingTimeInterval(60), now: now), "now", "a clock skewed ahead")
    }
}
