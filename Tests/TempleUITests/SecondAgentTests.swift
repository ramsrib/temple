import XCTest
import SwiftUI
@testable import TempleUI
import TempleCore

/// Settings' Second agent: which agent ⌥⌘T and ⌥⌘N start (ADR-046).
@MainActor
final class SecondAgentTests: XCTestCase {
    private var defaults: UserDefaults!
    private var settings: SettingsStore!
    private var model: AppModel!

    override func setUp() async throws {
        defaults = Fixture.uniqueDefaults()
        settings = SettingsStore(defaults: defaults)
        let database = try TempleDB.inMemory()
        model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                         engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                         database: database,
                         settings: settings,
                         overlay: SessionOverlayStore(db: database))
    }

    private var storedSecond: String? { defaults.string(forKey: "temple.settings.secondAgent") }

    /// No choice: what Temple always did, the first other agent, and nothing stored.
    func testWithNoChoiceTheSecondIsTheFirstOtherAgent() {
        XCTAssertEqual(settings.secondAgent, .codex)
        XCTAssertEqual(model.agents(on: .local), [.claude, .codex, .antigravity])
        XCTAssertNil(storedSecond)
        settings.defaultAgent = .antigravity
        XCTAssertEqual(settings.secondAgent, .claude)
    }

    func testAChosenSecondAgentIsWhatOptionStarts() {
        settings.chosenSecondAgent = .antigravity
        XCTAssertEqual(storedSecond, "antigravity")
        XCTAssertEqual(model.agents(on: .local), [.claude, .antigravity, .codex])
        XCTAssertEqual(model.keyedAgents(on: .local).alternate, .antigravity)
        XCTAssertEqual(model.keyedAgents(on: HostID(rawValue: "masterblaster-mentes")).alternate, .antigravity,
                       "every host runs every agent, so the choice holds on hosts too")
        XCTAssertEqual(model.alternateAgent, .antigravity)
        XCTAssertEqual(model.newSessionKey(for: .antigravity, on: .local), .alternate)
        XCTAssertNil(model.newSessionKey(for: .codex, on: .local), "the third agent has no key")

        model.toggleNewSessionPicker(alternateAgent: true)
        XCTAssertEqual(model.newSessionPickerAgent, .antigravity)
    }

    /// The choice is the user's: making that agent the default steps around it
    /// without rewriting it, and switching the default back restores it.
    func testMakingTheChosenSecondTheDefaultKeepsTheChoice() {
        settings.chosenSecondAgent = .antigravity
        settings.defaultAgent = .antigravity
        XCTAssertEqual(settings.secondAgent, .claude)
        XCTAssertEqual(model.agents(on: .local), [.antigravity, .claude, .codex])
        XCTAssertEqual(storedSecond, "antigravity")

        settings.defaultAgent = .claude
        XCTAssertEqual(settings.secondAgent, .antigravity)
    }

    func testTheChoiceIsReadBack() {
        settings.chosenSecondAgent = .antigravity
        XCTAssertEqual(SettingsStore(defaults: defaults).secondAgent, .antigravity)
        defaults.set("not-an-agent", forKey: "temple.settings.secondAgent")
        XCTAssertEqual(SettingsStore(defaults: defaults).secondAgent, .codex, "an unknown value is no choice")
    }

    /// Clicking the segment already lit writes nothing, as for Default agent.
    func testReselectingTheShownSecondPersistsNothing() {
        let binding = Binding(get: { self.settings.secondAgent }, set: { self.settings.chosenSecondAgent = $0 })
        FlatSegmentedPicker<Agent>.select(.codex, in: binding)
        XCTAssertNil(storedSecond)
        FlatSegmentedPicker<Agent>.select(.antigravity, in: binding)
        XCTAssertEqual(storedSecond, "antigravity")
    }
}
