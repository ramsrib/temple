import AppKit
import XCTest
@testable import TempleUI
import TempleCore
import TempleTestSupport

/// Closing the window quits (the window IS the app), so the quit gate now stands
/// between a stray click on the red button and a working agent.
@MainActor
final class AppLifecycleTests: XCTestCase {
    private func makeModel() -> AppModel {
        AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                 engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                 database: try! TempleDB.inMemory(),
                 settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                 hostRegistry: Fixture.hostsWithoutFolderEvidence())
    }

    func testImmediateDelegateQuitFlushesPendingTouches() throws {
        let db = try TempleDB.inMemory()
        let at = Date(timeIntervalSince1970: 100)
        var cancelled = false
        let overlay = SessionOverlayStore(db: db, now: { at }, scheduleTouch: { _, _ in
            return { cancelled = true }
        })
        overlay.join("a", via: .created)
        overlay.touch("a", host: .local)
        overlay.recordGeneratedTitle("Pending", for: "a")
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))], database: db,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()), overlay: overlay)
        let delegate = TempleAppDelegate()
        delegate.model = model
        delegate.replyToTermination = { _ in }
        XCTAssertNil(try db.sessionState("a")?.lastActiveAt)
        // No agents, still drained: the flushes are in the call itself.
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(try db.sessionState("a")?.lastActiveAt, at)
        XCTAssertEqual(try db.sessionState("a")?.title, "Pending")
        XCTAssertTrue(cancelled)
        XCTAssertTrue(model.openSessions.isQuitting)
    }

    func testDrainingDelegateQuitRejectsLateAdoptionActivityAndFinallyFlushesTouches() async throws {
        let db = try TempleDB.inMemory()
        let at = Date(timeIntervalSince1970: 4_000_000_000)
        let overlay = SessionOverlayStore(db: db, now: { at }, scheduleTouch: { _, _ in {} })
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))], database: db,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()), overlay: overlay)
        let tab = model.openSessions.newSession(agent: .codex, project: Fixture.key(NSTemporaryDirectory()))
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        model.openSessions.drainLaunchResults()   // the wrapper reported the folder at spawn
        overlay.join("known", via: .created)
        overlay.touch("known", host: .local)
        XCTAssertNil(try db.sessionState("known")?.lastActiveAt)
        surface.onGracefulExit = { [weak model] in
            XCTAssertTrue(model?.openSessions.isQuitting == true)
            XCTAssertEqual(try? db.sessionState("known")?.lastActiveAt, at, "initial flush precedes drain")
            model?.openSessions.adopt(sessionID: "late-codex", for: tab.id)
            // Simulate a store write already queued at the initial flush barrier.
            overlay.touch("known", host: .local, at: at.addingTimeInterval(1))
        }
        let delegate = TempleAppDelegate()
        delegate.model = model
        delegate.confirmQuitWhileWorking = { _ in true }
        let completed = expectation(description: "termination replies after final flush")
        var returned = false
        delegate.replyToTermination = { reply in
            XCTAssertTrue(reply)
            XCTAssertTrue(returned)
            XCTAssertEqual(try? db.sessionState("known")?.lastActiveAt, at.addingTimeInterval(1))
            XCTAssertNil(try? db.sessionState("late-codex")?.lastActiveAt)
            XCTAssertNil(overlay.rows[.local("late-codex")]?.lastActiveAt)
            completed.fulfill()
        }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        returned = true
        XCTAssertEqual(try db.sessionState("known")?.lastActiveAt, at)
        XCTAssertNotNil(try db.sessionState("late-codex"))
        XCTAssertEqual(try db.sessionState("late-codex")?.directory, NSTemporaryDirectory())
        await fulfillment(of: [completed], timeout: 5)
        surface.onGracefulExit = nil
    }

    func testClosingTheLastWindowQuits() {
        let delegate = TempleAppDelegate()
        XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .closable], backing: .buffered, defer: true)
        // Closing one of these for real is the point of the tests below, and the
        // AppKit default would then over-release it under the test's own ref.
        window.isReleasedWhenClosed = false
        return window
    }

    /// The prompt has to be answered while the window is still on screen. It used
    /// to run the other way round: AppKit closed the window, the quit then asked,
    /// and Cancel had no window to return to — SwiftUI tore the windowless scene
    /// down and exited anyway, so Cancel lost the work it offered to save.
    func testCancellingTheCloseKeepsTheWindow() {
        let interceptor = WindowCloseInterceptor(forwardingTo: nil, approveClose: { _ in false })
        XCTAssertFalse(interceptor.windowShouldClose(makeWindow()))
    }

    func testApprovingTheCloseLetsTheWindowGo() {
        let interceptor = WindowCloseInterceptor(forwardingTo: nil, approveClose: { _ in true })
        XCTAssertTrue(interceptor.windowShouldClose(makeWindow()))
    }

    /// One gesture, one question. Closing the window asks, and the termination
    /// that the approved close then starts must not ask the same thing again —
    /// the shipped version put the prompt up twice for a single click.
    func testCloseAsksOnceAndTheQuitItStartsDoesNotAskAgain() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))

        var prompts = 0
        delegate.confirmQuitWhileWorking = { _ in prompts += 1; return true }

        XCTAssertTrue(delegate.approveCloseForQuit(), "Quit lets the window close")
        XCTAssertEqual(prompts, 1)

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(prompts, 1, "the close already asked")
    }

    /// Cancelling leaves nothing changed: no quit, and the next close asks again
    /// rather than reusing the earlier answer.
    func testCancelledCloseDoesNotBankAnApproval() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))

        var prompts = 0
        delegate.confirmQuitWhileWorking = { _ in prompts += 1; return false }
        XCTAssertFalse(delegate.approveCloseForQuit(), "window stays")
        XCTAssertFalse(model.openSessions.isQuitting)

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertEqual(prompts, 2, "a later quit asks on its own account")
    }

    /// Whatever SwiftUI installed on the window keeps working — the interceptor
    /// answers one question and forwards the rest.
    func testInterceptorForwardsEverythingElseToSwiftUIsDelegate() {
        final class Recorder: NSObject, NSWindowDelegate {
            var didResize = false
            func windowDidResize(_ notification: Notification) { didResize = true }
        }
        let recorder = Recorder()
        let interceptor = WindowCloseInterceptor(forwardingTo: recorder, approveClose: { _ in true })

        XCTAssertTrue(interceptor.responds(to: #selector(NSWindowDelegate.windowDidResize(_:))))
        (interceptor as NSWindowDelegate).windowDidResize?(
            Notification(name: NSWindow.didResizeNotification))
        XCTAssertTrue(recorder.didResize, "forwarded to the delegate we displaced")
    }

    /// A minimized or ⌘H-hidden Temple must still ask. The first fix gated the
    /// prompt on a window being *visible*, which is false in both of those
    /// states — so quitting from the Dock killed a working agent in silence.
    func testHiddenWindowStillAsksBeforeQuitting() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))

        // Hidden or minimized: the window still exists, so it is still tracked.
        delegate.hasCancellableWindow = { true }
        var asked = false
        delegate.confirmQuitWhileWorking = { _ in asked = true; return false }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertTrue(asked, "off-screen is not gone — the warning still applies")
    }

    /// The other side of it: a window that has genuinely gone (something bypassed
    /// the interceptor with a direct `close()`) must not be offered a Cancel that
    /// cannot put it back. That was the v0.1.13 lie.
    func testNoPromptOnceTheWindowIsActuallyGone() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { false }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))

        var asked = false
        delegate.confirmQuitWhileWorking = { _ in asked = true; return false }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertFalse(asked)
    }

    /// The close button is the thing under test, not the closure behind it: press
    /// it for real and assert the window survives. Every earlier test here passed
    /// against an interceptor that was never installed on a window at all.
    func testPressingCloseWithWorkRunningLeavesTheWindowOpen() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        delegate.confirmQuitWhileWorking = { _ in false }

        let window = makeWindow()
        window.delegate = WindowCloseInterceptor(forwardingTo: window.delegate) { closing in
            delegate.approveCloseForQuit(closing)
        }
        window.makeKeyAndOrderFront(nil)
        window.performClose(nil)

        XCTAssertTrue(window.isVisible, "Cancel must leave the window exactly where it was")
    }

    func testPressingCloseAfterApprovalLetsTheWindowGo() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        delegate.confirmQuitWhileWorking = { _ in true }

        let window = makeWindow()
        window.delegate = WindowCloseInterceptor(forwardingTo: window.delegate) { closing in
            delegate.approveCloseForQuit(closing)
        }
        window.makeKeyAndOrderFront(nil)
        window.performClose(nil)

        XCTAssertFalse(window.isVisible)
    }

    /// An approved close that does not go on to terminate (a second window) must
    /// not bank its "yes" for a later, unrelated quit.
    func testApprovalDoesNotSurviveIntoAnUnrelatedQuit() async {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))

        var prompts = 0
        delegate.confirmQuitWhileWorking = { _ in prompts += 1; return true }
        XCTAssertTrue(delegate.approveCloseForQuit(makeWindow()))
        XCTAssertEqual(prompts, 1)

        // The close never became a termination; let the run loop turn over.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(prompts, 2, "the later quit asks on its own account")
    }

    func testQuitWithNoAgentsDoesNotAsk() {
        let delegate = TempleAppDelegate()
        let model = makeModel()   // the delegate holds it weakly
        delegate.model = model
        delegate.replyToTermination = { _ in }
        var asked = false
        delegate.confirmQuitWhileWorking = { _ in asked = true; return true }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertFalse(asked)
        withExtendedLifetime(model) {}
    }

    /// A quit with no tabs open still goes through the drain, and the reply
    /// waits for it: when AppKit hears "terminate", every engine and its
    /// source have already stopped (their FSEvents streams and proofs), so
    /// nothing of theirs is running into `exit()`. And the reply comes after
    /// `.terminateLater` has been returned, never inside the call: replied
    /// first, AppKit would wait forever for a reply that already came.
    func testAQuitWithNoTabsStopsTheEnginesBeforeReplying() async throws {
        let engine = FakeEngine(CatalogFixtureIndex(projects: []))
        engine.shutDownDelay = 0.2
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(), engines: [engine],
                             database: try TempleDB.inMemory(),
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                             hostRegistry: Fixture.hostsWithoutFolderEvidence())
        let delegate = TempleAppDelegate()
        delegate.model = model
        var replies: [Bool] = []
        var shutDownWhenReplied: Int?
        delegate.replyToTermination = { replies.append($0); shutDownWhenReplied = engine.shutDownCount }
        XCTAssertTrue(model.openSessions.allSurfaces.isEmpty)

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertEqual(replies, [], "no reply inside the call")
        let deadline = Date().addingTimeInterval(3)
        while replies.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(replies, [true])
        XCTAssertEqual(shutDownWhenReplied, 1, "the engine had finished shutting down when the reply went")
        XCTAssertTrue(model.openSessions.isQuitting)
    }

    /// A host that never finishes stopping cannot make Temple unquittable:
    /// the reply goes after the timeout.
    func testAStuckEngineDelaysTheQuitOnlyUntilTheTimeout() async throws {
        let engine = FakeEngine(CatalogFixtureIndex(projects: []))
        engine.shutDownDelay = 30
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(), engines: [engine],
                             database: try TempleDB.inMemory(),
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                             hostRegistry: Fixture.hostsWithoutFolderEvidence())
        model.engineShutdownTimeout = 0.3
        let delegate = TempleAppDelegate()
        delegate.model = model
        var replies: [Bool] = []
        delegate.replyToTermination = { replies.append($0) }
        let started = Date()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        while replies.isEmpty, Date().timeIntervalSince(started) < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(replies, [true])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "replied at the timeout, not after the stuck host")
        XCTAssertEqual(engine.shutDownCount, 0, "the host was still stopping")
    }

    /// The same with a real engine: its read is held by a source that never
    /// lets go and ignores cancellation. The engine's shutdown waits for it,
    /// and the quit still replies at the timeout.
    func testAQuitRepliesByTheTimeoutWhileARealEnginesReadNeverReturns() async throws {
        let source = FakeHostSource()
        let database = try TempleDB.inMemory()
        let id = UUID().uuidString.lowercased()
        let path = "/home/me/.agent-a/projects/-work/\(id).jsonl"
        source.write(path, agent: .claude, data: Data(#"{"type":"user","sessionId":"\#(id)","cwd":"/work","message":{"content":"hi"}}"#.utf8))
        try database.join(sessionID: id, via: .imported, agent: .claude,
                          locator: TranscriptLocator(host: source.host, path: path), core: SessionCore(host: source.host))
        let gate = FakeGate()   // never opened
        source.readGate = gate
        let engine = SessionEngine(source: source, database: database)
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(), engines: [engine], database: database,
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                             hostRegistry: Fixture.hostsWithoutFolderEvidence())
        model.engineShutdownTimeout = 0.3
        await engine.start()
        let held = Date().addingTimeInterval(5)
        while gate.arrivals == 0, Date() < held { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertGreaterThan(gate.arrivals, 0, "a read is in flight")

        let delegate = TempleAppDelegate()
        delegate.model = model
        var replies: [Bool] = []
        delegate.replyToTermination = { replies.append($0) }
        let started = Date()
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        while replies.isEmpty, Date().timeIntervalSince(started) < 3 { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(replies, [true])
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "replied at the timeout, the read still held")
        gate.open()   // let the engine's worker finish after the test
    }

    /// Only a delegate with no model (a startup-failure window) quits at once.
    func testWithoutAModelTheQuitIsImmediate() {
        XCTAssertEqual(TempleAppDelegate().applicationShouldTerminate(NSApplication.shared), .terminateNow)
    }

    func testQuitAsksWhileAnAgentIsWorkingAndCancelStopsIt() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        XCTAssertEqual(model.openSessions.workingTabs.count, 1)

        var workingCount = 0
        delegate.confirmQuitWhileWorking = { workingCount = $0; return false }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
        XCTAssertEqual(workingCount, 1)
        XCTAssertFalse(model.openSessions.isQuitting, "a cancelled quit must not freeze the tab set")
    }

    func testConfirmedQuitDrainsInsteadOfTerminatingImmediately() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        delegate.confirmQuitWhileWorking = { _ in true }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(model.openSessions.isQuitting)
    }

    /// An idle session is not worth interrupting for: it resumes from disk with
    /// nothing lost, so only a mid-task agent earns the prompt.
    func testIdleSessionQuitsWithoutAsking() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        model.openSessions.tabs.first?.activity = .idle

        var asked = false
        delegate.confirmQuitWhileWorking = { _ in asked = true; return true }
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertFalse(asked)
    }

    func testHoldToQuitRequiresSustainedHoldAndShowsHintOnEarlyRelease() async throws {
        let model = makeModel()
        model.quitHoldDuration = 0.08
        model.quitHintDuration = 0.08
        var quitCalls = 0
        model.triggerQuit = { quitCalls += 1 }

        // Quick tap-and-release: cancels quit, shows reminder hint, then fades out.
        model.beginHoldToQuit()
        XCTAssertTrue(model.isHoldingToQuit)
        model.releaseHoldToQuit()
        XCTAssertEqual(model.quitHUD, .hint)
        XCTAssertEqual(quitCalls, 0)

        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(quitCalls, 0, "an early release must never trigger quit")
        XCTAssertNil(model.quitHUD, "the hint must clear after its dwell")

        // Sustained hold: completes and triggers quit exactly once.
        model.beginHoldToQuit()
        XCTAssertTrue(model.isHoldingToQuit)
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(quitCalls, 1)
        XCTAssertNil(model.quitHUD, "if termination did not start draining, hold state clears")
    }

    func testDrainForQuitPublishesQuittingHUDProgress() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        model.openSessions.tabs.first?.activity = .idle

        let done = expectation(description: "quit drained")
        delegate.replyToTermination = { _ in done.fulfill() }

        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateLater)
        XCTAssertTrue(model.isQuittingHUD)
        if case .quitting(let detail) = model.quitHUD {
            XCTAssertFalse(detail.isEmpty)
        } else {
            XCTFail("expected quitting HUD state during drain")
        }
        // Cancelling the HUD (e.g. resign active) must never drop an active drain indicator.
        model.cancelQuitHUD()
        XCTAssertTrue(model.isQuittingHUD)

        wait(for: [done], timeout: 2.0)
    }

    /// Calling `NSApp.terminate` from inside a Swift `@MainActor` `Task`
    /// deadlocks `.terminateLater` because AppKit spins a nested RunLoop on
    /// the main thread while that Task holds the MainActor executor, starving
    /// `drainAll`'s own `@MainActor` Task. Verify the DispatchWorkItem-based
    /// Hold ⌘Q path completes even when `triggerQuit` blocks in a nested
    /// RunLoop waiting for `replyToTermination` (mirroring `-[NSApplication _shouldTerminate]`).
    func testHoldToQuitDoesNotDeadlockNestedRunLoopDuringDrain() {
        let delegate = TempleAppDelegate()
        let model = makeModel()
        model.quitDrainTimeout = 0.15
        delegate.model = model
        delegate.hasCancellableWindow = { true }
        model.openSessions.openSession(Fixture.session("a1", project: "/p/a"))
        model.openSessions.tabs.first?.activity = .idle
        model.quitHoldDuration = 0.05
        model.quitDrainTimeout = 0.15
        model.quitKeyReleaseTimeout = 0.05

        var replied = false
        delegate.replyToTermination = { _ in replied = true }
        model.triggerQuit = {
            let reply = delegate.applicationShouldTerminate(NSApplication.shared)
            XCTAssertEqual(reply, .terminateLater)
            // Mirror `-[NSApplication _shouldTerminate]`: spin a nested
            // RunLoop synchronously on the main thread until reply arrives.
            let deadline = Date().addingTimeInterval(2.0)
            while !replied && Date() < deadline {
                RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
        }

        model.beginHoldToQuit()
        let deadline = Date().addingTimeInterval(2.0)
        while !replied && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        XCTAssertTrue(replied, "drainForQuit must complete while triggerQuit spins a nested RunLoop")
    }

    /// Exiting while ⌘Q is still physically held leaks ⌘Q key-repeats into the
    /// app behind Temple; `drainForQuit` waits for release (bounded by timeout).
    func testDrainForQuitWaitsForHeldQuitKeyReleaseBeforeReplying() async throws {
        let model = makeModel()
        model.quitHoldDuration = 10
        model.quitKeyReleaseTimeout = 2.0
        model.beginHoldToQuit()
        XCTAssertTrue(model.quitKeyPhysicallyHeld)

        var completed = false
        model.drainForQuit { completed = true }

        // Drain settles, then pauses showing "Release ⌘Q" while key is held.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(completed, "must wait while ⌘Q is still physically held")
        XCTAssertEqual(model.quitHUD, .quitting(detail: "Release ⌘Q"))

        // Releasing ⌘Q unblocks termination immediately.
        model.releaseHoldToQuit()
        let deadline = Date().addingTimeInterval(1.0)
        while !completed && Date() < deadline {
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(completed, "releasing ⌘Q must complete quit promptly")
    }

    /// If a menu/window drag swallowed Q's key-up before the hold timer fired,
    /// verifying physical key state right before `triggerQuit()` prevents an
    /// unintended quit.
    func testHoldToQuitCancelsWhenPhysicalKeyIsAlreadyUpAtCompletion() async throws {
        let model = makeModel()
        model.quitHoldDuration = 0.05
        var physicallyDown = true
        model.isQuitChordPhysicallyDown = { _ in physicallyDown }
        var quitCalls = 0
        model.triggerQuit = { quitCalls += 1 }

        model.beginHoldToQuit(keyCode: 12)
        physicallyDown = false // released without a keyUp reaching KeyCatcher
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(quitCalls, 0, "missed key-up must not turn a tap into a quit")
        XCTAssertNil(model.quitHUD)
    }

    /// Hiding the Hold ⌘Q HUD before showing the working-agent alert must keep
    /// the tracked physical hold state intact so confirming Quit still waits
    /// for ⌘Q release before exiting.
    func testDismissQuitHUDForAlertPreservesPhysicalHoldGuard() {
        let model = makeModel()
        model.quitHoldDuration = 10
        model.isQuitChordPhysicallyDown = { _ in true }
        model.beginHoldToQuit(keyCode: 12)
        XCTAssertTrue(model.isHoldingToQuit)
        XCTAssertTrue(model.quitKeyPhysicallyHeld)

        model.dismissQuitHUDForAlert()
        XCTAssertNil(model.quitHUD)
        XCTAssertTrue(model.quitKeyPhysicallyHeld, "physical hold state must survive alert dismissal")
    }
}
