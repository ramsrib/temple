import XCTest
@testable import TempleUI
import TempleCore
import TempleTerminalAPI

/// An agent that reports its own state (OSC 7501) decides its tab's
/// activity; the inference stands aside for that spawn (ADR-052).
@MainActor
final class ProgramStatusTests: XCTestCase {
    /// Surfaces hold their model weakly.
    private var held: OpenSessionsModel?

    private func twoTabs() -> (OpenSessionsModel, background: SessionTab, FakeTerminalSurface) {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        held = model
        model.openSession(Fixture.row("a", project: "/p/a"))
        model.openSession(Fixture.row("b", project: "/p/b"))  // b is on screen
        let a = model.openTab(forSessionID: "a")!
        return (model, a, a.surface as! FakeTerminalSurface)
    }

    func testEachStateMapsToTheTabsActivity() {
        let (model, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .working))
        XCTAssertEqual(a.activity, .running)
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission))
        XCTAssertEqual(a.activity, .needsAttention)
        surface.simulateProgramStatus(.init(state: .working))
        XCTAssertEqual(a.activity, .running)
        surface.simulateProgramStatus(.init(state: .done))
        XCTAssertEqual(a.activity, .needsAttention, "finished work you haven't seen")

        let b = model.activeTab!
        let bSurface = b.surface as! FakeTerminalSurface
        bSurface.simulateProgramStatus(.init(state: .working))
        bSurface.simulateProgramStatus(.init(state: .done))
        XCTAssertEqual(b.activity, .idle, "done in the tab you're on is at rest")
        bSurface.simulateProgramStatus(.init(state: .working))
        bSurface.simulateProgramStatus(.init(state: .error, message: "rate limited"))
        XCTAssertEqual(b.activity, .idle, "an error is at rest")
        XCTAssertEqual(b.programStatus?.report.message, "rate limited")
        bSurface.simulateProgramStatus(.init(state: .working))
        bSurface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(b.activity, .idle)
    }

    func testBlockedStaysAttentionWhileYouLookAtIt() {
        let (model, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .blocked, kind: .question))
        model.activate(a)
        XCTAssertEqual(a.activity, .needsAttention, "it can't go on without you")
        XCTAssertEqual(a.programStatus?.report.kind, .question)
        // You answered it: the agent says what it is doing now.
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .idle)

        // Blocked while on screen is attention too.
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    func testViewingADoneTabClearsItsAttention() {
        let (model, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .done))
        XCTAssertEqual(a.activity, .needsAttention)
        model.activate(a)
        XCTAssertEqual(a.activity, .idle)
    }

    func testAttentionInABackgroundTabWaitsForYouAfterAnIdleReport() {
        let (_, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .done))
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .needsAttention, "the work is still unseen")
    }

    func testTheInferenceStandsAsideOnceTheAgentReports() async {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        model.settleDelaySeconds = 0.05
        model.titleQuietWindow = 0.01
        model.ringGraceSeconds = -1
        model.openSession(Fixture.row("a", project: "/p/a"))
        let tab = model.activeTab!
        let surface = tab.surface as! FakeTerminalSurface
        surface.simulateProgramStatus(.init(state: .working))

        // A long tool call: no title, no output. The timer doesn't guess.
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(tab.activity, .running)

        // A bell doesn't end the turn the agent says it is in.
        surface.simulateBell()
        XCTAssertEqual(tab.activity, .running)

        surface.simulateProgramStatus(.init(state: .idle))
        // A title that moves (a tab-titler, a spinner) isn't work.
        surface.simulateTitle("need user response")
        XCTAssertEqual(tab.activity, .idle)
        // Return answering a menu isn't work either; the agent will say.
        surface.simulateSubmitInput()
        XCTAssertEqual(tab.activity, .idle)
        XCTAssertTrue(tab.inputSubmitted)
    }

    func testABellStillPostsTheNotificationTheAgentAskedFor() {
        let (model, a, surface) = twoTabs()
        var fired: String?
        model.attentionHandler = { _, _, body in fired = body }
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateNotification(title: "Claude Code", body: "Done")
        XCTAssertEqual(fired, "Done")
        XCTAssertEqual(a.activity, .running, "the reports decide the activity")
        XCTAssertEqual(a.lastNotification?.body, "Done")
    }

    func testOnlyTheRootRecordSpeaksForTheTab() {
        let (_, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, id: "subagent-1"))
        XCTAssertEqual(a.activity, .running)
        XCTAssertNil(a.programStatus?.report.kind)
    }

    func testAClearPutsAWorkingTabAtRestAndDropsTheRecord() {
        let (model, _, _) = twoTabs()
        let a = model.activeTab!
        let surface = a.surface as! FakeTerminalSurface
        surface.simulateProgramStatus(.init(state: .working, progress: 40))
        XCTAssertEqual(a.programStatus?.report.progress, 40)
        surface.simulateProgramStatus(.init(state: .clear))
        XCTAssertNil(a.programStatus)
        XCTAssertEqual(a.activity, .idle)
    }

    /// A relaunch is a new process: no record, and the inference is back
    /// until it reports again.
    func testARelaunchStartsWithoutARecord() {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        model.openSession(Fixture.row("a", project: "/p/a"))
        let tab = model.activeTab!
        let surface = tab.surface as! FakeTerminalSurface
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertNotNil(tab.programStatus)

        // What a spawn does to a tab.
        tab.attach(surface: surface)
        model.markSpawned(tab)
        XCTAssertNil(tab.programStatus)
        surface.simulateSubmitInput()
        XCTAssertEqual(tab.activity, .running, "the inference is the fallback")
    }

    /// Claude Code 2.1.337's captured reports (GhosttyProgramStatusTests),
    /// on the tab you're on: a turn, a permission prompt, Esc.
    func testClaudeCodesCapturedTurnOnScreen() {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        model.openSession(Fixture.row("a", project: "/p/a"))
        let tab = model.activeTab!
        let surface = tab.surface as! FakeTerminalSurface
        var seen: [ActivityState] = []
        for report: ProgramStatusReport in [
            .init(state: .idle, app: "claude-code"),
            .init(state: .working, app: "claude-code"),
            .init(state: .working, app: "claude-code", message: "Creating empty file temple-osc7501.txt"),
            .init(state: .blocked, kind: .permission, app: "claude-code", message: "approve Bash: touch temple-osc7501.txt"),
            .init(state: .idle, app: "claude-code"),
        ] {
            surface.simulateProgramStatus(report)
            seen.append(tab.activity)
        }
        XCTAssertEqual(seen, [.idle, .running, .running, .needsAttention, .idle])
    }

    /// Antigravity 1.5.25's captured reports in a background tab: its own
    /// trust prompt wants you, and a finished turn waits for you to look.
    func testAntigravitysCapturedTurnInTheBackground() {
        let (model, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, app: "antigravity",
                                            message: "Trust this folder?"))
        XCTAssertEqual(a.activity, .needsAttention)
        model.activate(a)
        surface.simulateProgramStatus(.init(state: .idle, app: "antigravity"))
        XCTAssertEqual(a.activity, .idle)
        model.activate(model.openTab(forSessionID: "b")!)
        surface.simulateProgramStatus(.init(state: .working, app: "antigravity"))
        XCTAssertEqual(a.activity, .running)
        surface.simulateProgramStatus(.init(state: .done, app: "antigravity", message: "Ran touch, exited with code 0."))
        XCTAssertEqual(a.activity, .needsAttention)
        surface.simulateProgramStatus(.init(state: .idle, app: "antigravity"))
        XCTAssertEqual(a.activity, .needsAttention, "still unseen")
    }

    /// A finished turn, as all three agents report it (2026-12-05):
    /// working, then done.
    func testAFinishedTurnInTheBackgroundWantsYou() {
        let (_, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .idle, app: "codex"))
        XCTAssertEqual(a.activity, .idle, "booting to rest out of sight is not news")
        surface.simulateProgramStatus(.init(state: .working, app: "codex"))
        surface.simulateProgramStatus(.init(state: .done, app: "codex"))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    func testATurnThatEndsOutOfSightWithoutDoneStillWantsYou() {
        let (_, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    func testAFailureInTheBackgroundWantsYou() {
        let (_, a, surface) = twoTabs()
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateProgramStatus(.init(state: .error, message: "rate limited"))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    /// You looked at the prompt and left it; once it's gone there is
    /// nothing unseen.
    func testABlockedPromptYouSawStopsWantingYouWhenItEnds() {
        let (model, a, surface) = twoTabs()
        let b = model.activeTab!
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission))
        model.activate(a)
        model.activate(b)
        XCTAssertEqual(a.activity, .needsAttention)
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .idle)

        // One you never saw keeps wanting you.
        surface.simulateProgramStatus(.init(state: .blocked, kind: .question))
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    /// Seeing one prompt is not seeing the next: a new question that came
    /// while you were away still wants you after it ends.
    func testANewPromptAfterOneYouSawStillWantsYou() {
        let (model, a, surface) = twoTabs()
        let b = model.activeTab!
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, message: "approve Bash: ls"))
        model.activate(a)
        model.activate(b)
        surface.simulateProgramStatus(.init(state: .blocked, kind: .question, message: "Which file?"))
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .needsAttention)
    }

    /// An agent may say the same thing twice; a repeat of the prompt you saw
    /// is still the prompt you saw.
    func testTheSamePromptRepeatedIsStillSeen() {
        let (model, a, surface) = twoTabs()
        let b = model.activeTab!
        let prompt = ProgramStatusReport(state: .blocked, kind: .permission, message: "approve Bash: ls")
        surface.simulateProgramStatus(prompt)
        model.activate(a)
        model.activate(b)
        surface.simulateProgramStatus(prompt)
        surface.simulateProgramStatus(.init(state: .idle))
        XCTAssertEqual(a.activity, .idle)
    }

    /// A finished turn you have seen doesn't come back orange because the
    /// agent says done again; done after new work does.
    func testARepeatedDoneYouSawDoesNotWantYouAgain() {
        let (model, a, surface) = twoTabs()
        let b = model.activeTab!
        let done = ProgramStatusReport(state: .done, app: "codex")
        surface.simulateProgramStatus(.init(state: .working, app: "codex"))
        surface.simulateProgramStatus(done)
        model.activate(a)
        model.activate(b)
        XCTAssertEqual(a.activity, .idle)
        surface.simulateProgramStatus(done)
        XCTAssertEqual(a.activity, .idle, "nothing new")
        surface.simulateProgramStatus(.init(state: .error, message: "rate limited"))
        XCTAssertEqual(a.activity, .needsAttention, "a different report is news")
        model.activate(a)
        model.activate(b)
        surface.simulateProgramStatus(.init(state: .working, app: "codex"))
        surface.simulateProgramStatus(done)
        XCTAssertEqual(a.activity, .needsAttention, "another turn finished")
    }

    func testAClearOnItsOwnLeavesTheGuessesInCharge() {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        model.openSession(Fixture.row("a", project: "/p/a"))
        let tab = model.activeTab!
        (tab.surface as! FakeTerminalSurface).simulateProgramStatus(.init(state: .clear))
        XCTAssertFalse(model.statusReportingTabs.contains(tab.id))
        XCTAssertEqual(tab.activity, .running)
    }
}
