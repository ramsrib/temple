import XCTest
@testable import TempleUI
import TempleCore

/// ⌃Z in a tab (ADR-064): an agent that suspended itself is continued,
/// because a tab has no shell to type `fg` in.
@MainActor
final class SuspendKeyTests: XCTestCase {
    private var asked: [Int32] = []

    private func open(suspendedAt answers: [Bool]) -> (OpenSessionsModel, SessionTab, FakeTerminalSurface) {
        let factory = FakeTerminalSurfaceFactory()
        let model = Fixture.openModel(factory: factory)
        model.suspendCheckInterval = 0.001
        asked = []
        var answers = answers
        model.resumeSuspendedHere = { [weak self] pid in
            self?.asked.append(pid)
            return answers.isEmpty ? false : answers.removeFirst()
        }
        model.openSession(Fixture.session("a", project: "/p/a"))
        return (model, model.tabs[0], factory.created[0])
    }

    private func settle(_ done: () -> Bool = { false }) async {
        for _ in 0..<200 where !done() { try? await Task.sleep(for: .milliseconds(2)) }
    }

    /// The agent lets go of the terminal some time after the key, and a
    /// signal that beats its handler is lost: it is looked at for a while,
    /// past the first find, then left alone.
    func testTheAgentIsLookedAtForAWhileAfterTheKey() async {
        let (model, tab, surface) = open(suspendedAt: [false, false, true, true])
        tab.agentPID = 4242
        surface.simulateInput()
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked, [], "any other key asks nothing")
        surface.simulateSuspendKey()
        surface.simulateSuspendKey()
        await settle { asked.count > 20 }
        XCTAssertEqual(asked, Array(repeating: 4242, count: 20), "one watch, however often it is pressed")
        surface.simulateSuspendKey()
        await settle { asked.count == 40 }
        XCTAssertEqual(asked.count, 40, "and again the next time")
        withExtendedLifetime(model) {}
    }

    /// A pid is the agent's only while its launch lives: never signalled
    /// once the agent ended, or before its launch reported one.
    func testNothingIsAskedWithoutALiveAgent() async {
        let (model, tab, surface) = open(suspendedAt: [])
        surface.simulateSuspendKey()
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked, [])
        tab.agentPID = 4242
        surface.simulateSuspendKey()
        surface.simulateExit(status: 0)
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked, [])
        withExtendedLifetime(model) {}
    }

    /// A second press late in the first one's watch gets a whole watch of
    /// its own, not what was left.
    func testALaterPressIsWatchedInFull() async {
        let (model, tab, surface) = open(suspendedAt: [])
        tab.agentPID = 4242
        var pressed = false
        model.resumeSuspendedHere = { [weak self] pid in
            self?.asked.append(pid)
            if self?.asked.count == 18, !pressed { pressed = true; surface.simulateSuspendKey() }
            return false
        }
        surface.simulateSuspendKey()
        await settle { asked.count > 38 }
        XCTAssertEqual(asked.count, 38, "18 looks, then 20 from the second press")
        withExtendedLifetime(model) {}
    }

    /// An agent being closed goes through line mode on its way out: it is
    /// left to go.
    func testAnAgentOnItsWayOutIsLeftAlone() async {
        let (model, tab, surface) = open(suspendedAt: [])
        tab.agentPID = 4242
        surface.simulateSuspendKey()
        model.closingTabIDs.insert(tab.id)
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked, [])
        model.closingTabIDs.remove(tab.id)
        model.restartingTabIDs.insert(tab.id)
        surface.simulateSuspendKey()
        await settle { !asked.isEmpty }
        XCTAssertEqual(asked, [])
        withExtendedLifetime(model) {}
    }
}
