import AppKit
import XCTest
@testable import TempleUI
import TempleCore

/// The window's key monitor (`KeyCatcher.Coordinator.handle`) given the
/// events AppKit delivers for each chord (ADR-037). `charactersIgnoringModifiers`
/// keeps ⇧ but drops ⌥ and ⌃, so each event carries what a US layout reports.
@MainActor
final class KeyBindingTests: XCTestCase {
    private let catcher = KeyCatcher.Coordinator()
    private var model: AppModel!

    override func setUp() async throws {
        let database = try TempleDB.inMemory()
        let settings = SettingsStore(defaults: Fixture.uniqueDefaults())
        // Codex is the default here so the other agent is Claude, whose new
        // session needs no rollout reconciler.
        settings.defaultAgent = .codex
        model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                         engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                         database: database,
                         settings: settings,
                         overlay: SessionOverlayStore(db: database))
    }

    private func key(_ ignoring: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: ignoring, charactersIgnoringModifiers: ignoring,
                         isARepeat: false, keyCode: keyCode)!
    }

    private func openTabs(_ ids: [String], in project: String) {
        for id in ids { model.openSessions.openSession(Fixture.session(id, project: project)) }
    }

    func testOptionCommandTStartsTheOtherAgentInTheActiveProject() {
        openTabs(["a1"], in: "/p/a")
        XCTAssertTrue(catcher.handle(key("t", [.command, .option], keyCode: 17), model))
        XCTAssertEqual(model.openSessions.activeTab?.agent, .claude, "the agent that isn't the default")
        XCTAssertEqual(model.openSessions.activeTab?.projectPath, "/p/a")
        XCTAssertFalse(model.newSessionPickerPresented)
    }

    func testOptionCommandTWithNoProjectAsksWhere() {
        XCTAssertTrue(catcher.handle(key("t", [.command, .option], keyCode: 17), model))
        XCTAssertTrue(model.newSessionPickerPresented)
        XCTAssertEqual(model.newSessionPickerAgent, .claude)
        XCTAssertTrue(model.openSessions.tabs.isEmpty)
    }

    func testOptionIsTheOtherAgentForThePickerAndShiftNoLonger() {
        XCTAssertFalse(catcher.handle(key("N", [.command, .shift], keyCode: 45), model), "⌘⇧N is not Temple's")
        XCTAssertFalse(model.newSessionPickerPresented)
        XCTAssertTrue(catcher.handle(key("n", [.command, .option], keyCode: 45), model))
        XCTAssertEqual(model.newSessionPickerAgent, .claude)
        XCTAssertTrue(catcher.handle(key("n", .command, keyCode: 45), model), "⌘N retargets to the default")
        XCTAssertEqual(model.newSessionPickerAgent, .codex)
    }

    func testControlCommandChordsAreNotTemples() {
        openTabs(["a1"], in: "/p/a")
        // ⌃⌘F is the system's Enter Full Screen, not the find bar.
        XCTAssertFalse(catcher.handle(key("f", [.command, .control], keyCode: 3), model))
        XCTAssertFalse(catcher.handle(key("w", [.command, .control], keyCode: 13), model))
        XCTAssertFalse(catcher.handle(key("w", [.command, .option], keyCode: 13), model))
        XCTAssertEqual(model.openSessions.tabs.count, 1)
        // ⌃⇥ is the switcher; with ⌥ or ⌘ also held it is not.
        XCTAssertFalse(catcher.handle(key("\t", [.control, .option], keyCode: 48), model))
        XCTAssertFalse(catcher.handle(key("\t", [.control, .command], keyCode: 48), model))
        XCTAssertFalse(model.tabSwitcherPresented)
    }

    func testShiftCommandBracketsStepTabsAndWrap() {
        openTabs(["a1", "a2", "a3"], in: "/p/a")
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a3")
        XCTAssertTrue(catcher.handle(key("}", [.command, .shift], keyCode: 30), model))
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a1", "wraps past the end")
        XCTAssertTrue(catcher.handle(key("{", [.command, .shift], keyCode: 33), model))
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a3", "wraps past the start")
        XCTAssertTrue(catcher.handle(key("{", [.command, .shift], keyCode: 33), model))
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a2")
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/a", "tabs, not projects")
    }

    func testTabSteppingFollowsTheStripFromTheLauncherToo() {
        openTabs(["a1", "a2"], in: "/p/a")
        model.openSessions.openSettings()
        let strip = model.openSessions.visibleTabs.map(\.id)
        model.openSessions.showHome()
        model.openSessions.selectNextTab()
        XCTAssertEqual(model.openSessions.activeTabID, strip.first, "from the launcher, next is the first chip")
        model.openSessions.showHome()
        model.openSessions.selectPreviousTab()
        XCTAssertEqual(model.openSessions.activeTabID, strip.last, "and previous the last")
        for expected in strip {
            model.openSessions.selectNextTab()
            XCTAssertEqual(model.openSessions.activeTabID, expected, "every chip, Settings included, in strip order")
        }
    }

    func testOptionCommandBracketsCycleProjects() {
        openTabs(["a1"], in: "/p/a")
        openTabs(["b1"], in: "/p/b")
        XCTAssertTrue(catcher.handle(key("]", [.command, .option], keyCode: 30), model))
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/a")
        XCTAssertTrue(catcher.handle(key("[", [.command, .option], keyCode: 33), model))
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/b")
    }

    /// The bracket chords follow the layout's characters, not the US key
    /// position: on a German layout keyCode 30 is "+", which isn't Temple's.
    func testBracketChordsAreMatchedByCharacterNotKeyPosition() {
        openTabs(["a1"], in: "/p/a")
        openTabs(["b1"], in: "/p/b")
        XCTAssertFalse(catcher.handle(key("+", [.command, .option], keyCode: 30), model))
        XCTAssertFalse(catcher.handle(key("*", [.command, .shift], keyCode: 30), model))
        XCTAssertEqual(model.openSessions.activeProjectKey?.path, "/p/b")
    }

    func testShiftCommandPIsThePaletteToo() {
        XCTAssertTrue(catcher.handle(key("P", [.command, .shift], keyCode: 35), model))
        XCTAssertTrue(model.commandPalettePresented)
        XCTAssertFalse(model.projectSwitcherPresented)
    }

    func testCommandNineIsTheLastTab() {
        openTabs(["a1", "a2", "a3"], in: "/p/a")
        XCTAssertTrue(catcher.handle(key("1", .command, keyCode: 18), model))
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a1")
        XCTAssertTrue(catcher.handle(key("9", .command, keyCode: 25), model))
        XCTAssertEqual(model.openSessions.activeTab?.sessionID, "a3", "the last, though there are three")
    }

    func testCommandShiftBIsTheBoardAndCommandBTheSidebar() {
        openTabs(["a1"], in: "/p/a")
        let hidden = model.sidebarColumn.visibility.isSidebarHidden
        XCTAssertTrue(catcher.handle(key("B", [.command, .shift], keyCode: 11), model))
        XCTAssertEqual(model.openSessions.activeTab?.kind, .board)
        XCTAssertEqual(model.sidebarColumn.visibility.isSidebarHidden, hidden)
        for (letter, flags) in [("b", NSEvent.ModifierFlags.command), ("B", [.command, .capsLock])] {
            let before = model.sidebarColumn.visibility.isSidebarHidden
            XCTAssertTrue(catcher.handle(key(letter, flags, keyCode: 11), model))
            XCTAssertNotEqual(model.sidebarColumn.visibility.isSidebarHidden, before, letter)
        }
    }

    func testCapsLockIsThePlainKey() {
        openTabs(["a1"], in: "/p/a")
        XCTAssertTrue(catcher.handle(key("T", [.command, .capsLock], keyCode: 17), model))
        XCTAssertEqual(model.openSessions.tabs.count, 2, "⌘T, not Reopen Closed Tab")
        XCTAssertEqual(model.openSessions.activeTab?.agent, .codex)
    }

    func testCommandTAndOptionCommandTOnHomeUseLauncherDefaultProject() throws {
        func makeHomeModel() throws -> AppModel {
            let database = try TempleDB.inMemory()
            Fixture.join([Fixture.row("a1", project: "/p/home", updated: 100)], to: database)
            let settings = SettingsStore(defaults: Fixture.uniqueDefaults())
            settings.defaultAgent = .codex
            return AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                            database: database,
                            settings: settings,
                            overlay: SessionOverlayStore(db: database))
        }

        // Fresh Home model for ⌘T
        let homeT = try makeHomeModel()
        XCTAssertNil(homeT.openSessions.activeTab)
        XCTAssertNil(homeT.openSessions.activeProjectKey)
        XCTAssertTrue(catcher.handle(key("t", .command, keyCode: 17), homeT))
        XCTAssertEqual(homeT.openSessions.activeTab?.agent, .codex)
        XCTAssertEqual(homeT.openSessions.activeTab?.projectPath, "/p/home")

        // Separate fresh Home model for ⌥⌘T (no active project carried over)
        let homeOptT = try makeHomeModel()
        XCTAssertNil(homeOptT.openSessions.activeTab)
        XCTAssertNil(homeOptT.openSessions.activeProjectKey)
        XCTAssertTrue(catcher.handle(key("t", [.command, .option], keyCode: 17), homeOptT))
        XCTAssertEqual(homeOptT.openSessions.activeTab?.agent, .claude)
        XCTAssertEqual(homeOptT.openSessions.activeTab?.projectPath, "/p/home")

        // While Settings is active with no active project, ⌘T goes to Home instead of launching.
        let settingsModel = try makeHomeModel()
        settingsModel.openSessions.openSettings()
        XCTAssertNil(settingsModel.openSessions.activeProjectKey)
        XCTAssertTrue(catcher.handle(key("t", .command, keyCode: 17), settingsModel))
        XCTAssertNil(settingsModel.openSessions.activeTab, "returns to Home")
        XCTAssertEqual(settingsModel.openSessions.tabs.filter { $0.kind == .session }.count, 0)
    }

    func testHomeShortcutsRefuseRemovedHostWithoutCreatingTab() throws {
        let database = try TempleDB.inMemory()
        let removedHost = HostID(rawValue: "removed-box")
        let row = Session(state: SessionState(id: "r1", pinned: false, archived: false, customName: nil, color: nil,
                                              generatedTitle: nil, lastOpenedAt: Date(timeIntervalSince1970: 100),
                                              joinedVia: .opened, joinedAt: Date(timeIntervalSince1970: 100),
                                              agent: .claude, host: removedHost, directory: "/remote/app"))
        Fixture.join([row], to: database)
        let settings = SettingsStore(defaults: Fixture.uniqueDefaults())
        settings.defaultAgent = .claude
        let homeModel = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                                 engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                                 database: database,
                                 settings: settings,
                                 overlay: SessionOverlayStore(db: database))
        XCTAssertEqual(homeModel.launcherDefaultProjectKey?.host, removedHost)
        XCTAssertNil(homeModel.shortcutProjectKey, "unregistered host is not a valid shortcut target")

        XCTAssertTrue(catcher.handle(key("t", .command, keyCode: 17), homeModel))
        XCTAssertTrue(homeModel.openSessions.tabs.isEmpty, "⌘T must not mint a failed remote tab")

        XCTAssertTrue(catcher.handle(key("t", [.command, .option], keyCode: 17), homeModel))
        XCTAssertTrue(homeModel.openSessions.tabs.isEmpty, "⌥⌘T must not mint a failed remote tab")
        XCTAssertTrue(homeModel.newSessionPickerPresented, "⌥⌘T falls back to the picker instead")
    }

    /// ⌘P, then ⌘4 with ⌘ still down: the highlight moves to the tile with
    /// badge 4 and the switcher stays up; ⌘ up lands there. Through the
    /// same handler AppKit's events reach.
    func testCommandDigitInTheProjectSwitcherLandsOnThatTile() {
        for name in ["a", "b", "c", "d", "e", "f"] { openTabs([name + "1"], in: "/p/" + name) }
        model.heldModifiers = { .command }
        let target = model.switchableProjectKeys[4]
        XCTAssertTrue(catcher.handle(key("p", .command, keyCode: 35), model))
        XCTAssertTrue(model.projectSwitcherPresented)
        XCTAssertTrue(catcher.handle(key("4", .command, keyCode: 21), model))
        XCTAssertTrue(model.projectSwitcherPresented)
        XCTAssertEqual(model.projectSwitcherKeySelection, target)
        model.heldModifiers = { [] }
        model.commandReleasedForSwitcher()
        XCTAssertEqual(model.openSessions.activeProjectKey, target)
    }

    /// Esc with ⌘ still held cancels the switcher; letting go of ⌘ then
    /// stays where you were.
    func testCommandEscapeCancelsTheProjectSwitcher() {
        for name in ["a", "b", "c", "d"] { openTabs([name + "1"], in: "/p/" + name) }
        model.heldModifiers = { .command }
        let here = model.openSessions.activeProjectKey
        XCTAssertTrue(catcher.handle(key("p", .command, keyCode: 35), model))
        XCTAssertTrue(catcher.handle(key("3", .command, keyCode: 20), model))
        XCTAssertTrue(catcher.handle(key("\u{1b}", .command, keyCode: 53), model))
        XCTAssertFalse(model.projectSwitcherPresented)
        model.heldModifiers = { [] }
        model.commandReleasedForSwitcher()
        model.flagsChangedForDeferredLanding([])
        XCTAssertEqual(model.openSessions.activeProjectKey, here)
    }

    /// An Arabic layout's number row: ٤ moves the highlight as 4 does.
    func testArabicIndicDigitMovesTheSwitcherHighlight() {
        for name in ["a", "b", "c", "d", "e", "f"] { openTabs([name + "1"], in: "/p/" + name) }
        model.heldModifiers = { .command }
        XCTAssertTrue(catcher.handle(key("p", .command, keyCode: 35), model))
        XCTAssertTrue(catcher.handle(key("\u{0664}", .command, keyCode: 21), model))
        XCTAssertEqual(model.projectSwitcherKeySelection, model.switchableProjectKeys[4])
    }

    /// French-PC's unshifted ² is not a digit: the highlight stays.
    func testSuperscriptTwoIsNotADigitInTheSwitcher() {
        for name in ["a", "b", "c", "d", "e", "f"] { openTabs([name + "1"], in: "/p/" + name) }
        model.heldModifiers = { .command }
        XCTAssertTrue(catcher.handle(key("p", .command, keyCode: 35), model))
        let before = model.projectSwitcherKeySelection
        _ = catcher.handle(key("\u{00B2}", .command, keyCode: 10), model)
        XCTAssertEqual(model.projectSwitcherKeySelection, before)
    }

    private func event(_ type: NSEvent.EventType, _ chars: String, _ flags: NSEvent.ModifierFlags,
                       keyCode: UInt16, repeat isARepeat: Bool = false) -> NSEvent {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: isARepeat, keyCode: keyCode)!
    }

    /// Through the monitor's own verdict: ⌘P opens the switcher, ⌘ comes up
    /// with P still held, and P's repeats stay out of the terminal until P
    /// comes up. The same for a digit pressed while the switcher was up.
    func testSwitcherKeysRepeatsStayOutOfTheTerminalAfterItCloses() {
        for name in ["a", "b", "c", "d", "e", "f"] { openTabs([name + "1"], in: "/p/" + name) }
        model.heldModifiers = { [] }
        XCTAssertFalse(catcher.passesThrough(event(.keyDown, "p", .command, keyCode: 35), model))
        XCTAssertFalse(catcher.passesThrough(event(.keyDown, "4", .command, keyCode: 21), model))
        model.commandReleasedForSwitcher()
        XCTAssertFalse(model.projectSwitcherPresented)

        XCTAssertFalse(catcher.passesThrough(event(.keyDown, "p", [], keyCode: 35, repeat: true), model),
                       "the opener's repeat is not typed into the terminal")
        XCTAssertFalse(catcher.passesThrough(event(.keyDown, "4", [], keyCode: 21, repeat: true), model),
                       "nor the digit's")
        XCTAssertFalse(catcher.passesThrough(event(.keyUp, "p", [], keyCode: 35), model), "its keyUp too")
        XCTAssertTrue(catcher.passesThrough(event(.keyDown, "p", [], keyCode: 35), model),
                      "once P is up, a fresh p reaches the terminal")
        XCTAssertTrue(catcher.passesThrough(event(.keyDown, "p", [], keyCode: 35, repeat: true), model),
                      "and so do its repeats")
    }
}
