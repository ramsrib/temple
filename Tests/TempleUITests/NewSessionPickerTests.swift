import XCTest
@testable import TempleUI
import TempleCore



@MainActor
final class NewSessionPickerTests: XCTestCase {
    private func makeModel(_ rows: [Session]) -> AppModel {
        let database = try! TempleDB.inMemory()
        Fixture.join(rows, to: database)
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
            overlay: SessionOverlayStore(db: database)
        )
        return model
    }

    func testPickerListsProjectsByRecencyAndFiltersByPath() {
        let model = makeModel( [

                Fixture.row("a", project: "/work/api", updated: 10),

                Fixture.row("b", project: "/home/temple", updated: 30),

                Fixture.row("c", project: "/work/site", updated: 20),
        ])

        XCTAssertEqual(model.projectPickerResults("").map(\.path),
                       ["/home/temple", "/work/site", "/work/api"])
        // Any path component matches, not just the folder name.
        XCTAssertEqual(model.projectPickerResults("work").map(\.path),
                       ["/work/site", "/work/api"])
        XCTAssertEqual(model.projectPickerResults("TEMPLE").map(\.path),
                       ["/home/temple"])
    }

    func testPickerKeepsNoisyMembers() {
        let model = makeModel( [

                Fixture.row("noise", project: "/p/junk", updated: 20),

                Fixture.row("kept", project: "/p/kept", updated: 10),
        ])

        XCTAssertEqual(model.projectPickerResults("").map(\.path), ["/p/junk", "/p/kept"])
    }

    func testPickerToggleAgentTargetingAndExclusion() {
        let model = makeModel( [])
        let defaultAgent = model.settings.defaultAgent
        let other = Agent.allCases.first { $0 != defaultAgent }!

        model.commandPalettePresented = true
        model.toggleNewSessionPicker()
        XCTAssertTrue(model.newSessionPickerPresented)
        XCTAssertEqual(model.newSessionPickerAgent, defaultAgent)
        XCTAssertFalse(model.commandPalettePresented)

        // The other shortcut while open RETARGETS the panel, not dismisses it…
        model.toggleNewSessionPicker(alternateAgent: true)
        XCTAssertTrue(model.newSessionPickerPresented)
        XCTAssertEqual(model.newSessionPickerAgent, other)

        // …and the same shortcut again is a plain toggle.
        model.toggleNewSessionPicker(alternateAgent: true)
        XCTAssertFalse(model.newSessionPickerPresented)

        // Presenting any sibling panel — or the History tab — puts the picker away.
        model.toggleNewSessionPicker()
        model.showHistory()
        XCTAssertFalse(model.newSessionPickerPresented)
        XCTAssertTrue(model.historyActive)
    }

    /// ⇥ / ⇧⇥ (or a click on the agent's mark) changes the open picker's
    /// agent in the + menu's order, publishes the change to SwiftUI, and is
    /// intercepted before an active field editor can steal Tab.
    func testTabCyclesThePickersAgentOnlyWhileItIsOpen() {
        let model = makeModel([])
        let order = model.agents(on: .local)
        XCTAssertGreaterThan(order.count, 1)

        let catcher = KeyCatcher.Coordinator()
        func tabEvent(_ flags: NSEvent.ModifierFlags) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                             windowNumber: 0, context: nil, characters: "\t",
                             charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
        }

        // Closed: neither direct call nor KeyCatcher handles plain Tab.
        model.cycleNewSessionPickerAgent()
        XCTAssertFalse(model.newSessionPickerPresented, "closed: no panel to retarget, none opened")
        XCTAssertFalse(catcher.handle(tabEvent([]), model), "closed: Tab belongs to the terminal / responder")

        // Open with a real NSTextField editing: KeyCatcher intercepts Tab and
        // Shift-Tab before AppKit's field editor can move focus, and publishes
        // the change so SwiftUI updates the displayed badge and placeholder.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 200, height: 24))
        window.contentView?.addSubview(field)
        XCTAssertTrue(window.makeFirstResponder(field))
        let editor = field.currentEditor()

        model.toggleNewSessionPicker()
        XCTAssertEqual(model.newSessionPickerAgent, order[0])
        var published = 0
        let cancel = model.objectWillChange.sink { published += 1 }
        defer { cancel.cancel() }

        XCTAssertTrue(catcher.handle(tabEvent([]), model))
        XCTAssertEqual(model.newSessionPickerAgent, order[1])
        XCTAssertGreaterThanOrEqual(published, 1, "cycling must publish so the displayed badge updates")
        XCTAssertTrue(window.firstResponder === editor, "field editor stays focused after Tab")

        XCTAssertTrue(catcher.handle(tabEvent(.shift), model))
        XCTAssertEqual(model.newSessionPickerAgent, order[0])
        XCTAssertTrue(catcher.handle(tabEvent(.shift), model))
        XCTAssertEqual(model.newSessionPickerAgent, order[order.count - 1], "wraps backward")
        for _ in 0..<order.count { model.cycleNewSessionPickerAgent() }
        XCTAssertEqual(model.newSessionPickerAgent, order[order.count - 1], "a full turn lands where it began")
        XCTAssertTrue(model.newSessionPickerPresented, "cycling never dismisses")
    }

    func testCanStartSessionRefusesRemovedHostForPickerTargets() {
        let removedHost = HostID(rawValue: "removed-box")
        let remoteRow = Session(state: SessionState(id: "r1", pinned: false, archived: false, customName: nil, color: nil,
                                                    generatedTitle: nil, lastOpenedAt: Date(timeIntervalSince1970: 50),
                                                    joinedVia: .opened, joinedAt: Date(timeIntervalSince1970: 50),
                                                    agent: .claude, host: removedHost, directory: "/remote/app"))
        let localRow = Fixture.row("l1", project: "/work/local", updated: 20)
        let model = makeModel([remoteRow, localRow])

        XCTAssertFalse(model.canStartSession(on: removedHost), "unregistered host is refused")
        XCTAssertTrue(model.canStartSession(on: .local), "this Mac stays launchable")
        let launchable = model.projectPickerResults("").filter { model.canStartSession(on: $0.key.host) }
        XCTAssertEqual(launchable.map(\.path), ["/work/local"])

        // When the selected project or remote host disappears while the picker
        // is open, identity-based validation consumes Return rather than
        // launching a replacement project or falling back to Choose folder.
        let remoteKey = ProjectKey(host: removedHost, path: "/remote/app")
        let localKey = ProjectKey(host: .local, path: "/work/local")
        let before: [PickerTarget] = [.project(remoteKey), .project(localKey), .chooseFolder, .remoteFolder(removedHost)]
        let after: [PickerTarget] = [.project(localKey), .chooseFolder]
        XCTAssertEqual(NewSessionPickerView.validatedSelection(.project(remoteKey), in: before), .project(remoteKey))
        XCTAssertNil(NewSessionPickerView.validatedSelection(.project(remoteKey), in: after),
                     "dropping the highlighted remote project must not launch the replacement at index 0")
        XCTAssertNil(NewSessionPickerView.validatedSelection(.remoteFolder(removedHost), in: after),
                     "dropping a remote host row must not fall back to Choose folder")
        XCTAssertEqual(NewSessionPickerView.steppedSelection(from: .project(remoteKey), delta: 1, in: after),
                       .project(localKey), "arrow key recovers cleanly onto the live list")
    }
}
