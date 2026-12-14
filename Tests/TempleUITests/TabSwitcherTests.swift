import XCTest
@testable import TempleUI
import TempleCore


/// ⌃⇥ — the tab switcher walks open tabs most-recently-visited first, the
/// same gesture as the ⌘P project switcher one level down.
@MainActor
final class TabSwitcherTests: XCTestCase {
    private func makeModel(_ rows: [Session]) -> AppModel {
        let database = try! TempleDB.inMemory()
        Fixture.join(rows, to: database)
        let overlay = SessionOverlayStore(db: database)
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
            overlay: overlay
        )
        return model
    }

    /// Three sessions across two projects, opened in order — so the visit
    /// trail is 1, 2, 3 and the MRU list reads 3, 2, 1.
    private func modelWithThreeTabs() -> AppModel {
        let sessions = [
            Fixture.row("1", project: "/p/api", title: "t"),
            Fixture.row("2", project: "/p/api", title: "t"),
            Fixture.row("3", project: "/p/web", title: "t"),
        ]
        let model = makeModel(sessions)
        for session in sessions { model.openSessions.openSession(session) }
        return model
    }

    private func tabID(_ model: AppModel, _ sessionID: String) -> SessionTab.ID {
        model.openSessions.tabs.first { $0.sessionID == sessionID }!.id
    }

    func testTabsByRecencyFollowsTheVisitTrailNotRowOrder() {
        let model = modelWithThreeTabs()
        XCTAssertEqual(model.switchableTabs.compactMap(\.sessionID), ["3", "2", "1"])

        // Revisiting an old tab moves it to the front, everything else shifts.
        model.openSessions.activate(tabID: tabID(model, "1"))
        XCTAssertEqual(model.switchableTabs.compactMap(\.sessionID), ["1", "3", "2"])
    }

    /// One tap highlights the PREVIOUS tab; releasing lands on it — and a
    /// second tap bounces straight back. That bounce is the whole gesture.
    func testTabSwitcherBouncesBetweenTheTwoMostRecentTabs() {
        let model = modelWithThreeTabs()

        model.advanceTabSwitcher(by: 1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "2"))
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "2")
        XCTAssertFalse(model.tabSwitcherPresented)

        model.advanceTabSwitcher(by: 1)
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "3")
    }

    /// A fresh ⌃⇧⇥ tap is the same bounce as ⌃⇥ — NOT a jump to the oldest
    /// tab. Alternating the two chords must ping-pong between two tabs;
    /// direction only diverges on later presses while the switcher is up.
    func testFreshShiftTabAlsoBouncesToThePreviousTab() {
        let model = modelWithThreeTabs()

        model.advanceTabSwitcher(by: -1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "2"))
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "2")

        model.advanceTabSwitcher(by: 1)
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "3",
                       "⌃⇥ after ⌃⇧⇥ returns to where you started")
    }

    /// On the home page no tab is active, so the recency list's HEAD is the
    /// bounce target — anchoring at slot 1 there skipped the tab just left.
    func testSwitcherFromHomeReturnsToTheTabJustLeft() {
        let model = modelWithThreeTabs()
        model.openSessions.showHome()
        XCTAssertNil(model.openSessions.activeTabID)

        model.advanceTabSwitcher(by: 1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "3"))
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "3")
    }

    /// From home even a single open tab is somewhere to go; the two-tab
    /// guard only applies while one of them is already active.
    func testSwitcherFromHomeWorksWithASingleTab() {
        let session = Fixture.row("1", project: "/p/api", title: "t")
        let model = makeModel([session])
        model.openSessions.openSession(session)

        model.advanceTabSwitcher(by: 1)
        XCTAssertFalse(model.tabSwitcherPresented, "active tab is the only tab — nowhere to go")

        model.openSessions.showHome()
        model.advanceTabSwitcher(by: 1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "1"))
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "1")
    }

    /// Pinned on purpose: mid-walk, ⇧⇥ steps back through the cycle — onto
    /// the current tab (release there = deliberate bail-out, the ⌘⇥ way)
    /// and past it to the tail. NOT a bug; the fresh press is the bounce.
    func testHeldReverseWalkStepsBackThroughCurrentAndWraps() {
        let model = modelWithThreeTabs()

        model.advanceTabSwitcher(by: 1)                             // open on "2"
        model.advanceTabSwitcher(by: -1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "3"),
                       "steps back onto the current tab")
        model.advanceTabSwitcher(by: -1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "1"),
                       "wraps past it to the oldest")
    }

    /// The trail spans projects: landing on a tab that lives elsewhere also
    /// switches the strip to its project.
    func testCommitSwitchesProjectWhenThePreviousTabLivesElsewhere() {
        let model = modelWithThreeTabs()
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/web")

        model.advanceTabSwitcher(by: 1)   // previous tab is "2" in /p/api
        model.commitTabSwitcher()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "2")
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/api")
    }

    func testTabSwitcherWalksWrapsAndCancels() {
        let model = modelWithThreeTabs()
        let active = model.openSessions.activeTabID

        model.advanceTabSwitcher(by: 1)
        model.advanceTabSwitcher(by: 1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "1"))
        model.advanceTabSwitcher(by: 1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "3"),
                       "wraps back to where you started")
        model.advanceTabSwitcher(by: -1)
        XCTAssertEqual(model.tabSwitcherSelection, tabID(model, "1"),
                       "⌃⇧⇥ walks the other way")

        // Esc leaves you exactly where you were.
        model.cancelTabSwitcher()
        XCTAssertFalse(model.tabSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeTabID, active)
    }

    /// A highlighted tab can close while the switcher is up (its agent exits).
    /// The selection is held as an ID, so the commit must go nowhere rather
    /// than land on whatever slid into the vacated slot.
    func testTabSwitcherSurvivesTheHighlightedTabClosingWhileItIsUp() {
        let model = modelWithThreeTabs()
        let active = model.openSessions.activeTabID

        model.advanceTabSwitcher(by: 1)
        let highlighted = model.tabSwitcherSelection!
        model.openSessions.closeTab(highlighted)

        model.commitTabSwitcher()
        XCTAssertFalse(model.tabSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeTabID, active,
                       "must not land on a tab that is no longer open")
    }

    /// Opening the switcher without ⌃ held (e.g. from a future menu item) must
    /// not be committed by the next unrelated modifier press.
    func testMouseOpenedTabSwitcherIsNotCommittedByAModifierRelease() {
        let model = modelWithThreeTabs()
        let active = model.openSessions.activeTabID

        model.advanceTabSwitcher(by: 1, heldControl: false)
        model.controlReleasedForTabSwitcher()

        XCTAssertTrue(model.tabSwitcherPresented, "waits for Return or Esc")
        XCTAssertEqual(model.openSessions.activeTabID, active)
    }

    func testTabSwitcherNeedsTwoTabs() {
        let session = Fixture.row("only", project: "/p", title: "t")
        let model = makeModel([session])
        model.openSessions.openSession(session)

        model.advanceTabSwitcher(by: 1)
        XCTAssertFalse(model.tabSwitcherPresented, "nothing to switch to")
    }

    /// Return (or a click) while ⌃ is still physically held must not move
    /// focus yet: the source terminal saw the modifier press, and moving
    /// focus first would send its release to the destination instead —
    /// Ghostty then holds a stale pressed modifier. The landing parks until
    /// the release.
    func testCommitWhileControlHeldParksTheLandingUntilRelease() {
        let model = modelWithThreeTabs()
        model.heldModifiers = { .control }

        model.advanceTabSwitcher(by: 1)
        model.commitTabSwitcher()                     // Return, ⌃ still down
        XCTAssertFalse(model.tabSwitcherPresented, "the HUD dismisses right away")
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "3",
                       "no focus move while ⌃ is held")

        model.heldModifiers = { [] }
        model.flagsChangedForDeferredLanding([])      // ⌃ came up
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "2")

        // The release only pays once — later flag changes land nothing.
        model.openSessions.activate(tabID: tabID(model, "1"))
        model.flagsChangedForDeferredLanding([])
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "1")
    }

    /// Walking again while a landing is still parked supersedes it — the two
    /// must not both activate.
    func testAFreshWalkSupersedesAParkedLanding() {
        let model = modelWithThreeTabs()
        model.heldModifiers = { .control }

        model.advanceTabSwitcher(by: 1)
        model.commitTabSwitcher()                     // parks a landing on "2"
        model.advanceTabSwitcher(by: 1)               // new walk, still holding ⌃
        model.cancelTabSwitcher()

        model.flagsChangedForDeferredLanding([])
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "3",
                       "the superseded landing must not fire")
    }

    /// Deactivating mid-hold means the release never reaches the monitor,
    /// but the user did choose a destination — deactivation lands it.
    func testDeactivationLandsAParkedCommit() {
        let model = modelWithThreeTabs()
        model.heldModifiers = { .control }

        model.advanceTabSwitcher(by: 1)
        model.commitTabSwitcher()
        model.performDeferredLandingNow()
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "2")
    }

    /// The same parking protects the ⌘P project switcher.
    func testProjectSwitcherCommitWhileCommandHeldParksTheLanding() {
        let model = modelWithThreeTabs()
        model.heldModifiers = { .command }

        model.advanceProjectSwitcher(by: 1)
        model.commitProjectSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/web",
                       "no project switch while ⌘ is held")

        model.flagsChangedForDeferredLanding([])
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/api")
    }

    /// Four projects, opened in order, so most-recent-first reads
    /// d, c, b, a with d the project you are in.
    private func modelWithFourProjects() -> AppModel {
        let sessions = ["a", "b", "c", "d"].map { Fixture.row($0, project: "/p/\($0)", title: "t") }
        let model = makeModel(sessions)
        for session in sessions { model.openSessions.openSession(session) }
        model.heldModifiers = { [] }
        return model
    }

    /// The badge is the tile's position: 0 on the project you are in, then
    /// 1, 2, 3 down the most-recent-first row.
    func testSwitcherNumbersTilesByPositionFromZero() {
        let model = modelWithFourProjects()
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/d")
        XCTAssertEqual(model.projectSwitcherNumbered.map(\.path), ["/p/d", "/p/c", "/p/b", "/p/a"])
    }

    /// A digit moves the highlight, as P does; letting go of ⌘ lands.
    func testDigitMovesTheHighlightAndReleaseLands() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1)
        model.selectProjectSwitcher(number: 3)
        XCTAssertTrue(model.projectSwitcherPresented, "the switcher stays up until ⌘ comes up")
        XCTAssertEqual(model.projectSwitcherKeySelection?.path, "/p/a")
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/d")
        model.commandReleasedForSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/a")
    }

    /// A second digit before the release changes the choice.
    func testAnotherDigitChangesTheChoice() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1)
        model.selectProjectSwitcher(number: 3)
        model.selectProjectSwitcher(number: 2)
        model.commandReleasedForSwitcher()
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/b")
    }

    /// Opened without ⌘ held (from the menu), there is no release to wait
    /// for: the digit lands.
    func testDigitLandsAtOnceWhenTheSwitcherWasNotOpenedByCommand() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1, heldCommand: false)
        model.selectProjectSwitcher(number: 3)
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/a")
    }

    /// 0 is where you are: releasing on it goes nowhere.
    func testZeroStaysInTheCurrentProject() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1)
        model.selectProjectSwitcher(number: 0)
        model.commandReleasedForSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/d")
    }

    /// Digits are drawn only from four tiles up: with fewer, P reaches
    /// every tile as quickly. They still work in a short row.
    func testDigitsShowFromFourTilesUp() {
        let model = modelWithFourProjects()
        XCTAssertTrue(model.projectSwitcherShowsDigits)
        model.openSessions.closeTab(model.openSessions.tabs.first { $0.sessionID == "a" }!.id)
        XCTAssertEqual(model.switchableProjectKeys.count, 3)
        XCTAssertFalse(model.projectSwitcherShowsDigits)
        model.advanceProjectSwitcher(by: 1)
        model.selectProjectSwitcher(number: 2)
        XCTAssertEqual(model.projectSwitcherKeySelection?.path, "/p/b", "hidden digits still work")
    }

    /// Esc with ⌘ still down cancels; the release then goes nowhere.
    func testEscapeCancelsAndTheReleaseStaysPut() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1)
        model.selectProjectSwitcher(number: 3)
        model.cancelProjectSwitcher()
        model.commandReleasedForSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/d")
    }

    /// A digit no tile carries is a stray key: the switcher stays up, on
    /// the tile it was on.
    func testDigitWithNoBadgeLeavesTheSwitcherAsItWas() {
        let model = modelWithFourProjects()
        model.advanceProjectSwitcher(by: 1)
        let before = model.projectSwitcherKeySelection
        model.selectProjectSwitcher(number: 4)
        XCTAssertTrue(model.projectSwitcherPresented)
        XCTAssertEqual(model.projectSwitcherKeySelection, before)
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/d")
    }

    /// Ten badges, 0–9, however many projects: the eleventh on is reached
    /// by scrolling the row and clicking, or by walking with ⌘P.
    func testOnlyTheFirstTenTilesAreNumbered() {
        let sessions = (0..<12).map { Fixture.row("s\($0)", project: "/p/\($0)", title: "t") }
        let model = makeModel(sessions)
        for session in sessions { model.openSessions.openSession(session) }
        XCTAssertEqual(model.projectSwitcherNumbered, Array(model.switchableProjectKeys.prefix(10)))
        XCTAssertEqual(model.projectSwitcherNumbered.first, model.openSessions.activeProjectKey)
    }

    /// One project open: ⌘P still opens, on that project, and releasing
    /// stays there. A shortcut that did nothing read as broken.
    func testProjectSwitcherOpensWithASingleProject() {
        let sessions = [Fixture.row("1", project: "/p/only", title: "t"), Fixture.row("2", project: "/p/only", title: "t")]
        let model = makeModel(sessions)
        for session in sessions { model.openSessions.openSession(session) }
        model.heldModifiers = { [] }
        let tab = model.openSessions.activeTab?.id

        model.advanceProjectSwitcher(by: 1)
        XCTAssertTrue(model.projectSwitcherPresented)
        XCTAssertEqual(model.projectSwitcherKeySelection?.path, "/p/only")
        model.advanceProjectSwitcher(by: 1)
        XCTAssertEqual(model.projectSwitcherKeySelection?.path, "/p/only", "P walks a row of one to itself")
        XCTAssertTrue(model.projectSwitcherNumbered.dropFirst().isEmpty, "no other tile, so no digit is drawn")

        let focusBefore = (model.openSessions.activeTab?.surface as? FakeTerminalSurface)?.focusCount
        model.commandReleasedForSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)
        XCTAssertEqual(model.openSessions.activeTab?.id, tab, "the tab you were on")
        XCTAssertEqual((model.openSessions.activeTab?.surface as? FakeTerminalSurface)?.focusCount, focusBefore,
                       "landing where you are leaves the keyboard alone (a Find field keeps it)")
    }

    /// No project open: there is nothing to show a tile for.
    func testProjectSwitcherStaysClosedWithNoProjects() {
        let model = makeModel([])
        model.advanceProjectSwitcher(by: 1)
        XCTAssertFalse(model.projectSwitcherPresented)
    }

    func testTabSwitcherIsMutuallyExclusiveWithTheOtherPanels() {
        let model = modelWithThreeTabs()

        model.commandPalettePresented = true
        model.projectSwitcherPresented = true
        model.advanceTabSwitcher(by: 1)
        XCTAssertTrue(model.tabSwitcherPresented)
        XCTAssertFalse(model.commandPalettePresented)
        XCTAssertFalse(model.projectSwitcherPresented)

        // ...and every other presenter dismisses the tab switcher in turn.
        model.toggleCommandPalette()
        XCTAssertFalse(model.tabSwitcherPresented)

        model.advanceTabSwitcher(by: 1)
        model.advanceProjectSwitcher(by: 1)
        XCTAssertFalse(model.tabSwitcherPresented)
        XCTAssertTrue(model.projectSwitcherPresented)
    }
}
