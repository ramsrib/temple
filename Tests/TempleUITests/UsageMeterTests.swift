import Combine
import XCTest
@testable import TempleUI
import TempleCore

private actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

/// Records what each fetch was asked (interactive or not), across tasks.
private actor AskRecorder {
    private(set) var asks: [Bool] = []
    func record(_ interactive: Bool) { asks.append(interactive) }
}

@MainActor
final class UsageMeterTests: XCTestCase {
    /// A model under a screen that is not locked, whatever this Mac's is: an
    /// unattended refresh reads the real session otherwise, and skips.
    private func meter() -> UsageMeterModel {
        let model = UsageMeterModel()
        model.screenLocked = { false }
        return model
    }

    /// Waits for the model to publish its way to `check`. The model's
    /// refreshes are tasks of their own, on other threads too, so no number
    /// of yields says one has run. The time limit only bounds a failure.
    private func reach(_ model: UsageMeterModel, _ what: String, file: StaticString = #filePath, line: UInt = #line,
                       _ check: @escaping @MainActor () -> Bool) async {
        if check() { return }
        let reached = expectation(description: what)
        reached.assertForOverFulfill = false
        // `objectWillChange` comes before the change: look on the next turn.
        let changes = model.objectWillChange.sink { _ in
            Task { @MainActor in if check() { reached.fulfill() } }
        }
        await fulfillment(of: [reached], timeout: 30)
        changes.cancel()
        XCTAssertTrue(check(), what, file: file, line: line)
    }

    /// Every main-actor task queued before this call has had its turn.
    private func turn() async { await Task { @MainActor in }.value }

    private func claude(fiveHour: Double? = nil, weekly: Double? = nil,
                        scoped: [ScopedUsage] = [], credits: Double? = nil,
                        source: ClaudeUsage.Source = .endpoint) -> ClaudeUsage {
        ClaudeUsage(plan: "team",
                    fiveHour: fiveHour.map(UsageWindow.init),
                    weekly: weekly.map(UsageWindow.init),
                    scoped: scoped, creditsPct: credits, source: source)
    }

    func testHeadlineIsTheMostConstrainedWindow() async {
        let model = meter()
        let claudeReading = claude(fiveHour: 48, weekly: 38,
                                   scoped: [ScopedUsage(label: "Fable", pct: 54)])
        model.claudeFetch = { _ in .usage(claudeReading) }
        model.codexFetch = {
            CodexUsage(plan: "pro", capturedAt: nil,
                       fiveHour: UsageWindow(pct: 31), weekly: UsageWindow(pct: 17))
        }
        await model.refreshNow()

        XCTAssertEqual(model.claudeHeadlinePct, 54)   // the scoped cap is the wall
        XCTAssertEqual(model.codexHeadlinePct, 31)
        let claudeTip = model.claudeBreakdown ?? ""
        XCTAssertTrue(claudeTip.contains("Fable: 54%"))
        XCTAssertTrue(claudeTip.contains("Claude (team)"))
        XCTAssertFalse(claudeTip.contains("Codex"))   // per-segment tooltips
    }

    func testNoReadersMeansNoMeter() async {
        let model = meter()
        model.claudeFetch = { _ in .noCredentials }
        model.codexFetch = { nil }
        await model.refreshNow()

        XCTAssertNil(model.claudeHeadlinePct)
        XCTAssertNil(model.codexHeadlinePct)
        XCTAssertNil(model.updatedAt)
    }

    func testNoCredentialsTripsTheBreakerSoThePromptNeverNags() async {
        // The credential lookup is what raises the macOS Keychain prompt —
        // after one no-credentials read (e.g. the user clicked Deny), the
        // automatic poll must never ask again on its own.
        let model = meter()
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .noCredentials }
        model.codexFetch = { nil }
        await model.refreshNow()
        await model.refreshNow()
        await model.refreshNow()
        let total = await calls.value
        XCTAssertEqual(total, 1)
    }

    func testOnlyTheExplicitControlRetriesTheCredentialLookup() async {
        // The breaker silences UNATTENDED polls; the refresh button is the user
        // standing there asking, and is the only way out. It used to be a
        // one-way latch, so a single transient miss (locked Keychain, a token
        // rotation caught mid-write) froze the Claude figures for the life of
        // the process and the refresh control spun without doing anything.
        let model = meter()
        model.manualFloor = -1                       // no floor between clicks
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .noCredentials }
        model.codexFetch = { nil }
        await model.refreshNow()
        await model.refreshNow()                     // automatic: still silenced
        var total = await calls.value
        XCTAssertEqual(total, 1)

        // Opening the card refreshes on the way in, but must NOT re-arm the
        // lookup: that gesture is navigation, and a user who denied the prompt
        // would be asked again every time they glanced at their usage.
        let missed = model.claudeMissedRefreshes
        model.manualRefresh()
        await reach(model, "the card's own refresh ran") { model.claudeMissedRefreshes > missed && !model.refreshing }
        total = await calls.value
        XCTAssertEqual(total, 1, "opening the card must not re-ask for credentials")

        let reading = claude(fiveHour: 61)
        model.claudeFetch = { _ in await calls.bump(); return .usage(reading) }
        model.manualRefresh(retryingCredentials: true)
        // No direct refreshNow() here: the click alone has to do the work, or
        // this passes on an implementation whose button fetches nothing.
        await reach(model, "the click's reading") { model.claudeHeadlinePct == 61 }
        total = await calls.value
        XCTAssertEqual(total, 2)
        XCTAssertEqual(model.claudeHeadlinePct, 61)
    }

    func testStalenessIsOnlyReportedOnceTheReaderHasActuallyStopped() async {
        let model = meter()
        let reading = claude(fiveHour: 12)
        model.claudeFetch = { _ in .usage(reading) }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertNil(model.claudeStaleSince)         // fresh: the card says nothing

        // Every later refresh comes back empty. The numbers on screen stop
        // being true, and nothing in the card used to admit it.
        model.claudeFetch = { _ in .endpointFailure(status: nil) }
        for missed in 1..<UsageMeterModel.staleAfterMissedRefreshes {
            await model.refreshNow()
            XCTAssertNil(model.claudeStaleSince, "\(missed) miss(es) is still a hiccup")
        }
        await model.refreshNow()
        XCTAssertEqual(model.claudeHeadlinePct, 12)  // last good reading stands
        XCTAssertEqual(model.claudeStaleSince, model.claudeUpdatedAt)

        model.claudeFetch = { _ in .usage(reading) }      // recovers, and shuts up again
        await model.refreshNow()
        XCTAssertNil(model.claudeStaleSince)
    }

    func testATrippedBreakerCountsAsAMissedRefresh() async {
        // The field bug exactly: after the breaker trips, nothing is attempted,
        // so nothing ever FAILS. Staleness counted from failures alone would
        // stay silent forever while the numbers rot — which is what happened
        // for eight days.
        let model = meter()
        let reading = claude(fiveHour: 12)
        model.claudeFetch = { _ in .usage(reading) }
        model.codexFetch = { CodexUsage(plan: "pro", capturedAt: nil,
                                        fiveHour: nil, weekly: UsageWindow(pct: 9)) }
        await model.refreshNow()
        model.claudeFetch = { _ in .noCredentials }
        await model.refreshNow()                     // trips it; the only failure

        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .noCredentials }
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshNow() }
        let attempts = await calls.value
        XCTAssertEqual(attempts, 0, "the breaker means these polls never asked")
        XCTAssertEqual(model.claudeStaleSince, model.claudeUpdatedAt)
    }

    func testCodexSuccessDoesNotDisguiseADeadClaudeReader() async {
        // Both sections share one card. `updatedAt` moves on a Codex-only
        // success, so the Claude section needs its own timestamp or a live
        // Codex read makes stale Claude figures look current.
        let model = meter()
        let reading = claude(fiveHour: 12)
        model.claudeFetch = { _ in .usage(reading) }
        model.codexFetch = { CodexUsage(plan: "pro", capturedAt: nil,
                                        fiveHour: nil, weekly: UsageWindow(pct: 9)) }
        await model.refreshNow()
        let claudeRead = model.claudeUpdatedAt

        model.claudeFetch = { _ in .endpointFailure(status: nil) }
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshNow() }
        XCTAssertEqual(model.claudeUpdatedAt, claudeRead)   // did not move
        XCTAssertNotEqual(model.updatedAt, claudeRead)      // but the card did refresh
        XCTAssertEqual(model.claudeStaleSince, claudeRead)  // and says so anyway
    }

    func testStartIsIdempotentAndDoesNotDoubleTheFirstFetch() async {
        // RootView's onAppear re-runs when the root view is rebuilt. Two calls
        // in the same turn used to queue two initial fetches, each testing a
        // `lastAttempt` neither had moved yet.
        let model = meter()
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .endpointFailure(status: nil) }
        model.codexFetch = { nil }
        model.start()
        model.start()
        await turn()                                 // both queued fetches have had their turn
        await reach(model, "the first fetch answered") { model.claudeMissedRefreshes > 0 && !model.refreshing }
        let total = await calls.value
        XCTAssertEqual(total, 1)
    }

    func testRateLimitBacksOffUntilTheWindowPasses() async {
        let model = meter()
        model.rateLimitBackoff = 3600
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .rateLimited }
        model.codexFetch = { nil }
        await model.refreshNow()
        await model.refreshNow()   // inside the backoff window — no fetch
        var total = await calls.value
        XCTAssertEqual(total, 1)

        model.rateLimitBackoff = -1   // next 429 sets a window already past
        await model.refreshNow()      // still inside the first window
        total = await calls.value
        XCTAssertEqual(total, 1)
    }

    func testEndpointFailureKeepsRetrying() async {
        let model = meter()
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .endpointFailure(status: nil) }
        model.codexFetch = { nil }
        await model.refreshNow()
        await model.refreshNow()
        let total = await calls.value
        XCTAssertEqual(total, 2)   // no prompt involved — free to retry
    }

    func testTransientFailureKeepsTheLastGoodReading() async {
        let model = meter()
        let claudeReading = claude(fiveHour: 48)
        model.claudeFetch = { _ in .usage(claudeReading) }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertEqual(model.claudeHeadlinePct, 48)

        model.claudeFetch = { _ in .endpointFailure(status: nil) }   // hiccup on the next poll
        await model.refreshNow()
        XCTAssertEqual(model.claudeHeadlinePct, 48)
    }

    func testOneProviderAloneStillShows() async {
        let model = meter()
        model.claudeFetch = { _ in .endpointFailure(status: nil) }
        model.codexFetch = {
            CodexUsage(plan: "pro", capturedAt: nil, fiveHour: nil,
                       weekly: UsageWindow(pct: 17))
        }
        await model.refreshNow()

        XCTAssertNil(model.claudeHeadlinePct)
        XCTAssertEqual(model.codexHeadlinePct, 17)
        XCTAssertNil(model.claudeBreakdown)
        XCTAssertTrue((model.codexBreakdown ?? "").contains("Codex (Pro 200)"), "the plan by the name Codex gives it")
        XCTAssertTrue((model.codexBreakdown ?? "").contains("Weekly: 17%"))
    }

    func testARefusedTokenSaysSoAtOnceAndKeepsTheLastReading() async {
        let model = meter()
        let reading = claude(fiveHour: 48)
        model.claudeFetch = { _ in .usage(reading) }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertFalse(model.claudeSignInStale)

        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); return .unauthorized }
        await model.refreshNow()
        XCTAssertTrue(model.claudeSignInStale, "a 401 is definitive — no three-strike wait")
        XCTAssertEqual(model.claudeHeadlinePct, 48, "the old figures stay, labelled")
        // Not a breaker: a new sign-in lands in the Keychain without any
        // click here, so polling must keep going to notice it.
        await model.refreshNow()
        let total = await calls.value
        XCTAssertEqual(total, 2)

        model.claudeFetch = { _ in .usage(reading) }   // signed in again
        await model.refreshNow()
        XCTAssertFalse(model.claudeSignInStale)
    }

    func testARefusedTokenOnTheFirstFetchIsStillReported() async {
        // Started with a dead token: no figures to show, but the state must
        // exist for the footer to hang the card on.
        let model = meter()
        model.claudeFetch = { _ in .unauthorized }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertNil(model.claudeHeadlinePct)
        XCTAssertTrue(model.claudeSignInStale)
    }

    func testOnlyTheExplicitControlMayRaiseTheKeychainPrompt() async {
        // Production floors: opening the card refreshes on the way in, and
        // the permission click comes seconds later. It must still ask.
        let model = meter()
        let reading = claude(fiveHour: 20)
        let asks = AskRecorder()
        model.claudeFetch = { request in
            let interactive = request.interactive
            await asks.record(interactive)
            return interactive ? .usage(reading) : .needsPermission
        }
        model.codexFetch = { nil }

        await model.refreshNow()                       // an unattended poll
        var seen = await asks.asks
        XCTAssertEqual(seen, [false])
        XCTAssertTrue(model.claudeNeedsPermission)
        XCTAssertNil(model.claudeHeadlinePct)

        await model.refreshNow()                       // breaker: no second ask
        seen = await asks.asks
        XCTAssertEqual(seen, [false])

        model.manualRefresh()                          // opening the card
        await turn()
        seen = await asks.asks
        XCTAssertEqual(seen, [false], "the card's own refresh is floored and never asks")

        model.manualRefresh(retryingCredentials: true) // the refresh control, seconds later
        await reach(model, "the click's reading") { model.claudeHeadlinePct == 20 }
        seen = await asks.asks
        XCTAssertEqual(seen, [false, true])
        XCTAssertFalse(model.claudeNeedsPermission)
        XCTAssertEqual(model.claudeHeadlinePct, 20)
    }

    func testAPermissionClickDuringAPollRunsOnceThePollEnds() async {
        let model = meter()
        let reading = claude(fiveHour: 20)
        let asks = AskRecorder()
        let asked = expectation(description: "the poll is in flight")
        let answer = Gate()
        model.claudeFetch = { request in
            let interactive = request.interactive
            await asks.record(interactive)
            if !interactive { asked.fulfill(); await answer.wait() }
            return interactive ? .usage(reading) : .needsPermission
        }
        model.codexFetch = { nil }

        async let poll: Void = model.refreshNow()
        // Click only once the poll is genuinely in flight.
        await fulfillment(of: [asked], timeout: 30)
        model.manualRefresh(retryingCredentials: true)   // lands mid-poll
        await turn()
        await answer.open()
        await poll
        await reach(model, "the held click's reading") { model.claudeHeadlinePct == 20 }
        let seen = await asks.asks
        XCTAssertEqual(seen, [false, true], "the click was held and then asked interactively")
        XCTAssertEqual(model.claudeHeadlinePct, 20)
        XCTAssertFalse(model.claudeNeedsPermission)
    }

    func testSigningOutClearsThePermissionState() async {
        let model = meter()
        model.claudeFetch = { _ in .needsPermission }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertTrue(model.claudeNeedsPermission)
        model.claudeFetch = { _ in .noCredentials }
        model.manualRefresh(retryingCredentials: true)
        await reach(model, "the click answered") { !model.claudeNeedsPermission }
        XCTAssertFalse(model.claudeNeedsPermission, "nothing left to grant permission for")
    }

    func testAnyAnswerFromTheEndpointClearsThePermissionState() async {
        // Permission granted, token then rejected: the card must move on to
        // the sign-in line, not keep saying permission is the problem.
        let model = meter()
        model.claudeFetch = { request in request.interactive ? .unauthorized : .needsPermission }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertTrue(model.claudeNeedsPermission)

        model.manualRefresh(retryingCredentials: true)
        await reach(model, "the click answered") { model.claudeSignInStale }
        XCTAssertFalse(model.claudeNeedsPermission)
        XCTAssertTrue(model.claudeSignInStale)

        // Likewise for a 429 and a plain endpoint failure.
        for outcome in [ClaudeUsageReader.Outcome.rateLimited, .endpointFailure(status: 503)] {
            let m = meter()
            m.claudeFetch = { request in request.interactive ? outcome : .needsPermission }
            m.codexFetch = { nil }
            await m.refreshNow()
            XCTAssertTrue(m.claudeNeedsPermission)
            m.manualRefresh(retryingCredentials: true)
            await reach(m, "\(outcome) answered") { !m.claudeNeedsPermission }
            XCTAssertFalse(m.claudeNeedsPermission, "\(outcome)")
        }
    }

    func testRefreshNowIsExclusiveOnceItStarts() async {
        let model = meter()
        let calls = Counter()
        model.claudeFetch = { _ in await calls.bump(); try? await Task.sleep(nanoseconds: 50_000_000); return .noCredentials }
        model.codexFetch = { nil }
        async let a: Void = model.refreshNow()
        async let b: Void = model.refreshNow()
        _ = await (a, b)
        let total = await calls.value
        XCTAssertEqual(total, 1, "the second call found the first in flight and did nothing")
    }

    func testASecondClickWhileThePromptIsUpDoesNotQueueASecondPrompt() async {
        let model = meter()
        let reading = claude(fiveHour: 20)
        let asks = AskRecorder()
        let asked = expectation(description: "the prompt is up")
        asked.assertForOverFulfill = false               // the assertion below counts them
        let answer = Gate()
        model.claudeFetch = { request in
            let interactive = request.interactive
            await asks.record(interactive)
            asked.fulfill()
            await answer.wait()
            return interactive ? .usage(reading) : .needsPermission
        }
        model.codexFetch = { nil }
        async let first: Void = model.refreshNow(interactive: true)
        await fulfillment(of: [asked], timeout: 30)
        model.manualRefresh(retryingCredentials: true)   // impatient second click
        await turn()
        await answer.open()
        await first
        // A click held for later starts as the first ends: its turn, and its answer.
        await turn()
        await reach(model, "nothing in flight") { !model.refreshing }
        let seen = await asks.asks
        XCTAssertEqual(seen, [true], "one prompt, not two")
    }

    // MARK: Asking the CLIs (ADR-059)

    func testTheCLIPathsReachTheFetches() async {
        let model = meter()
        let asked = AskPaths()
        model.claudePath = { "/opt/claude" }
        model.codexPath = { "/opt/codex" }
        model.claudeFetch = { request in await asked.claude(request.claudePath); return .noCredentials }
        model.codexLiveFetch = { request in await asked.codex(request.codexPath); return .failed("x") }
        model.codexFetch = { nil }
        await model.refreshNow()
        let (claude, codex) = await (asked.claudePaths, asked.codexPaths)
        XCTAssertEqual(claude, ["/opt/claude"])
        XCTAssertEqual(codex, ["/opt/codex"])
    }

    func testSignedOutHidesTheFiguresAndKeepsPolling() async {
        let model = meter()
        let calls = Counter()
        nonisolated(unsafe) var outcome: ClaudeUsageReader.Outcome = .usage(claude(fiveHour: 30))
        model.claudeFetch = { _ in await calls.bump(); return outcome }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertEqual(model.claudeHeadlinePct, 30)

        outcome = .signedOut
        await model.refreshNow()
        XCTAssertTrue(model.claudeSignedOut)
        XCTAssertNil(model.claude, "another sign-in's figures are not this one's")
        XCTAssertEqual(model.claudeMissedRefreshes, 0, "a fact, not a miss")
        XCTAssertFalse(model.claudeCredentialsMissing, "no breaker: the CLI never prompts")

        outcome = .usage(claude(fiveHour: 5, source: .claudeCode))
        await model.refreshNow()
        let total = await calls.value
        XCTAssertEqual(total, 3)
        XCTAssertFalse(model.claudeSignedOut)
        XCTAssertEqual(model.claudeHeadlinePct, 5, "signing in shows up by itself")
    }

    func testNoPlanLimitsClearsTheFigures() async {
        let model = meter()
        nonisolated(unsafe) var outcome: ClaudeUsageReader.Outcome = .usage(claude(fiveHour: 30))
        model.claudeFetch = { _ in outcome }
        model.codexFetch = { nil }
        await model.refreshNow()
        outcome = .noPlanLimits(.apiKey)
        await model.refreshNow()
        XCTAssertEqual(model.claudeNoPlanLimits, .apiKey)
        XCTAssertNil(model.claude)
        XCTAssertNil(model.claudeStaleSince)
    }

    func testATimerPollPacesTheSetupTokenAndAPacedPollIsNotAMiss() async {
        let model = meter()
        let paced = AskRecorder()
        model.claudeFetch = { request in await paced.record(request.paceSetupToken); return .notAsked }
        model.codexFetch = { nil }
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshNow(fromTimer: true) }
        await model.refreshNow()
        let asks = await paced.asks
        XCTAssertEqual(asks, [true, true, true, false], "only the timer's polls are paced")
        XCTAssertEqual(model.claudeMissedRefreshes, 0)
    }

    /// The reviews' case: one failed fallback used to stop Claude being
    /// asked at all until a click.
    func testTheBreakerHoldsBackOnlyTheKeychain() async {
        let model = meter()
        let asks = AskPaths()
        nonisolated(unsafe) var outcome: ClaudeUsageReader.Outcome = .needsPermission
        nonisolated(unsafe) var allowed: [Bool] = []
        model.claudePath = { "/opt/claude" }
        model.claudeFetch = { request in allowed.append(request.allowKeychain); await asks.claude(request.claudePath); return outcome }
        model.codexFetch = { nil }
        await model.refreshNow()
        XCTAssertTrue(model.claudeCredentialsMissing)
        outcome = .usage(claude(fiveHour: 12))
        await model.refreshNow()
        let paths = await asks.claudePaths
        XCTAssertEqual(paths.count, 2, "the CLI is still asked")
        XCTAssertEqual(allowed, [true, false], "but the fallback may not prompt")
        XCTAssertEqual(model.claudeHeadlinePct, 12)
        XCTAssertFalse(model.claudeNeedsPermission)

        let demo = meter()
        nonisolated(unsafe) var demoAllowed: [Bool] = []
        demo.claudeKeychainAllowed = false
        demo.claudeFetch = { request in demoAllowed.append(request.allowKeychain); return .notAsked }
        demo.codexFetch = { nil }
        await demo.refreshNow()
        XCTAssertEqual(demoAllowed, [false])
    }

    func testCodexSignOutIsNotUndoneByAFailedRead() async {
        let model = meter()
        nonisolated(unsafe) var live: CodexLiveUsage.Outcome = .signedOut
        model.claudeFetch = { _ in .noCredentials }
        model.codexLiveFetch = { _ in live }
        model.codexFetch = {
            CodexUsage(plan: "pro", capturedAt: Date(timeIntervalSinceNow: -3600), fiveHour: nil, weekly: UsageWindow(pct: 80))
        }
        await model.refreshNow()
        live = .failed("timeout")
        await model.refreshNow()
        XCTAssertNil(model.codex, "the previous account's snapshot does not come back")
        XCTAssertEqual(model.codexNotice, .signedOut)
    }

    func testOneProviderDoesNotWaitForTheOther() async {
        let model = meter()
        let answer = Gate()
        model.claudeFetch = { _ in await answer.wait(); return .noCredentials }
        model.codexLiveFetch = { _ in
            .usage(CodexUsage(plan: "plus", capturedAt: nil, fiveHour: nil, weekly: UsageWindow(pct: 9), live: true))
        }
        model.codexFetch = { nil }
        let refresh = Task { await model.refreshNow() }
        await reach(model, "Codex shows while Claude is still being asked") { model.codexHeadlinePct == 9 }
        await answer.open()
        await refresh.value
    }

    func testClaudeWaitsForTheToolchainBeforeFallingBack() async {
        let model = meter()
        let calls = Counter()
        nonisolated(unsafe) var reported = false
        model.toolchainReported = { reported }
        model.claudePath = { nil }
        model.claudeFetch = { _ in await calls.bump(); return .noCredentials }
        model.codexFetch = { nil }
        await model.refreshNow()
        var total = await calls.value
        XCTAssertEqual(total, 0, "with no claude known yet, the in-process read (which can prompt) waits")
        XCTAssertEqual(model.claudeMissedRefreshes, 0)

        reported = true
        model.toolchainChanged()
        await reach(model, "the refresh the report started") { model.claudeMissedRefreshes > 0 && !model.refreshing }
        total = await calls.value
        XCTAssertEqual(total, 1, "the toolchain's report starts the read")
    }

    func testCodexLiveLimitsReplaceTheSnapshot() async {
        let model = meter()
        let snapshotReads = Counter()
        model.claudeFetch = { _ in .noCredentials }
        model.codexLiveFetch = { _ in
            .usage(CodexUsage(plan: "self_serve_business_prolite", capturedAt: nil, fiveHour: UsageWindow(pct: 12),
                              weekly: UsageWindow(pct: 40), live: true))
        }
        model.codexFetch = { await snapshotReads.bump(); return nil }
        await model.refreshNow()
        let reads = await snapshotReads.value
        XCTAssertEqual(reads, 0, "the logs are only read when Codex can't be asked")
        XCTAssertEqual(model.codexHeadlinePct, 40)
        let tip = model.codexBreakdown ?? ""
        XCTAssertTrue(tip.contains("Codex (Business Premium)"))
        XCTAssertFalse(tip.contains("As of"), "a live reading is as of now")
    }

    func testCodexFallsBackToTheSnapshotAndKeepsALiveReading() async {
        let model = meter()
        nonisolated(unsafe) var live: CodexLiveUsage.Outcome =
            .usage(CodexUsage(plan: "plus", capturedAt: nil, fiveHour: nil, weekly: UsageWindow(pct: 50), live: true))
        model.claudeFetch = { _ in .noCredentials }
        model.codexLiveFetch = { _ in live }
        model.codexFetch = {
            CodexUsage(plan: "plus", capturedAt: Date(timeIntervalSinceNow: -3600), fiveHour: nil, weekly: UsageWindow(pct: 10))
        }
        await model.refreshNow()
        live = .failed("offline")
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshNow() }
        XCTAssertEqual(model.codexHeadlinePct, 50, "an hour-old snapshot is not fresher than the last live reading")
        XCTAssertNotNil(model.codexStaleSince)

        let fresh = meter()
        fresh.claudeFetch = { _ in .noCredentials }
        fresh.codexLiveFetch = { _ in .failed("no codex to ask") }
        fresh.codexFetch = model.codexFetch
        await fresh.refreshNow()
        XCTAssertEqual(fresh.codexHeadlinePct, 10, "with nothing live, the snapshot shows, as before")
    }

    func testCodexSignedOutHidesTheFigures() async {
        let model = meter()
        nonisolated(unsafe) var live: CodexLiveUsage.Outcome =
            .usage(CodexUsage(plan: "plus", capturedAt: nil, fiveHour: nil, weekly: UsageWindow(pct: 50), live: true))
        model.claudeFetch = { _ in .noCredentials }
        model.codexLiveFetch = { _ in live }
        model.codexFetch = { XCTFail("not read when Codex answered"); return nil }
        await model.refreshNow()
        live = .signedOut
        await model.refreshNow()
        XCTAssertNil(model.codex)
        XCTAssertEqual(model.codexNotice, .signedOut)
    }
}

extension UsageMeterTests {
    func testNoUnattendedReadWhileTheScreenIsLocked() async {
        let model = meter()
        let calls = Counter()
        model.screenLocked = { true }
        model.claudeFetch = { _ in await calls.bump(); return .noCredentials }
        model.codexFetch = { nil }
        model.start()
        await turn()                                 // the launch's refresh had its turn, and skipped
        await reach(model, "nothing in flight") { !model.refreshing }
        let total = await calls.value
        XCTAssertEqual(total, 0, "launch into a locked session reads nothing")
    }

    func testANoticeSurvivesASkippedRead() async {
        let model = meter()
        nonisolated(unsafe) var outcome: ClaudeUsageReader.Outcome = .signedOut
        model.claudeFetch = { _ in outcome }
        model.codexFetch = { nil }
        await model.refreshNow()
        outcome = .notAsked
        await model.refreshNow()
        outcome = .endpointFailure(status: nil)
        await model.refreshNow()
        XCTAssertTrue(model.claudeSignedOut, "a skipped or failed read is no news")
        outcome = .usage(claude(fiveHour: 3))
        await model.refreshNow()
        XCTAssertTrue(model.claudeSignedOut, "nor does the in-process read overrule Claude Code")
        outcome = .usage(claude(fiveHour: 3, source: .claudeCode))
        await model.refreshNow()
        XCTAssertFalse(model.claudeSignedOut)
    }
}

private actor AskPaths {
    private(set) var claudePaths: [String?] = []
    private(set) var codexPaths: [String?] = []
    func claude(_ path: String?) { claudePaths.append(path) }
    func codex(_ path: String?) { codexPaths.append(path) }
}
