import XCTest
@testable import TempleUI
import TempleCore

/// Asks made of the Gemini reader, across tasks.
private actor GeminiAsks {
    private(set) var paths: [String] = []
    func record(_ path: String) { paths.append(path) }
}

/// The sidebar meter's Gemini part (ADR-047): what it keeps, hides and slows.
@MainActor
final class GeminiMeterTests: XCTestCase {
    private func reading(gemini: Double, other: Double = 0) -> GeminiUsage {
        GeminiUsage(groups: [
            GeminiQuotaGroup(name: "Gemini Models", fiveHour: UsageWindow(pct: gemini), weekly: UsageWindow(pct: 3)),
            GeminiQuotaGroup(name: "Claude and GPT models", fiveHour: UsageWindow(pct: other), weekly: UsageWindow(pct: 0)),
        ])
    }

    private func model(_ outcome: @escaping @Sendable () -> GeminiUsageReader.Outcome,
                       asks: GeminiAsks = GeminiAsks(), path: String? = "/opt/agy") -> UsageMeterModel {
        let model = UsageMeterModel()
        model.claudeFetch = { _ in .noCredentials }
        model.codexFetch = { nil }
        model.geminiAgyPath = { path }
        model.geminiFetch = { await asks.record($0); return outcome() }
        return model
    }

    func testAReadingShowsTheMostConstrainedShownWindow() async {
        let usage = reading(gemini: 41)
        let model = model { .usage(usage) }
        await model.refreshGemini(manual: false)
        XCTAssertEqual(model.geminiHeadlinePct, 41)
        XCTAssertFalse(model.geminiSignedOut)

        let busier = reading(gemini: 41, other: 77)
        model.geminiFetch = { _ in .usage(busier) }
        await model.refreshGemini(manual: true)
        XCTAssertEqual(model.geminiHeadlinePct, 77, "a used Claude and GPT group counts")
    }

    func testNoAgyMeansNoMeterAndNoRun() async {
        let asks = GeminiAsks()
        let model = model({ .notSignedIn }, asks: asks, path: nil)
        await model.refreshGemini(manual: true)
        XCTAssertNil(model.gemini)
        XCTAssertNil(model.geminiHeadlinePct)
        let paths = await asks.paths
        XCTAssertTrue(paths.isEmpty, "agy was run with none known to run")
    }

    /// Signed out keeps the figures (they were true when read) and says so.
    func testSignedOutKeepsTheReadingAndSlowsThePolls() async {
        let asks = GeminiAsks()
        let usage = reading(gemini: 20)
        let model = model({ .usage(usage) }, asks: asks)
        await model.refreshGemini(manual: false)
        model.geminiFetch = { await asks.record($0); return .notSignedIn }
        await model.refreshGemini(manual: false)
        XCTAssertTrue(model.geminiSignedOut)
        XCTAssertEqual(model.geminiHeadlinePct, 20)

        await model.refreshGemini(manual: false)          // within the quiet interval: not asked
        var count = await asks.paths.count
        XCTAssertEqual(count, 2)
        await model.refreshGemini(manual: true)           // a click always asks
        count = await asks.paths.count
        XCTAssertEqual(count, 3)

        model.geminiFetch = { _ in .usage(usage) }
        await model.refreshGemini(manual: true)
        XCTAssertFalse(model.geminiSignedOut)
    }

    /// A sign-in with no windows is another account: earlier figures go.
    func testNoQuotaWindowsHidesTheMeter() async {
        let usage = reading(gemini: 20)
        let model = model { .usage(usage) }
        await model.refreshGemini(manual: false)
        model.geminiFetch = { _ in .noQuotaWindows }
        await model.refreshGemini(manual: true)
        XCTAssertNil(model.gemini)
        XCTAssertNil(model.geminiHeadlinePct)
    }

    func testRepeatedFailuresMarkTheReadingStale() async {
        let usage = reading(gemini: 20)
        let model = model { .usage(usage) }
        await model.refreshGemini(manual: false)
        XCTAssertNil(model.geminiStaleSince)
        model.geminiFetch = { _ in .failed("agy usage did not answer within 20s") }
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshGemini(manual: false) }
        XCTAssertNotNil(model.geminiStaleSince)
        XCTAssertEqual(model.geminiHeadlinePct, 20, "a failure keeps the last reading")
    }

    /// An agy without `usage` repeats its answer: polls slow. A timeout may
    /// not repeat: polls don't.
    func testOnlyRepeatingAnswersSlowThePolls() async {
        let asks = GeminiAsks()
        let model = model({ .failed("agy usage did not answer within 20s") }, asks: asks)
        await model.refreshGemini(manual: false)
        await model.refreshGemini(manual: false)
        var count = await asks.paths.count
        XCTAssertEqual(count, 2, "a transient failure slowed the polls")
        model.geminiFetch = { await asks.record($0); return .unsupported("agy usage gave no JSON") }
        await model.refreshGemini(manual: false)
        await model.refreshGemini(manual: false)
        count = await asks.paths.count
        XCTAssertEqual(count, 3)
    }

    /// Another agy is another source: the quiet interval is the old one's.
    func testADifferentAgyIsAskedAtOnce() async {
        let asks = GeminiAsks()
        var path = "/old/agy"
        let model = model({ .unsupported("no usage") }, asks: asks)
        model.geminiAgyPath = { path }
        await model.refreshGemini(manual: false)
        path = "/new/agy"
        await model.refreshGemini(manual: false)
        let paths = await asks.paths
        XCTAssertEqual(paths, ["/old/agy", "/new/agy"])
    }

    /// An answer from an agy replaced while it ran is about the old one.
    func testAnAnswerFromAReplacedAgyIsDropped() async {
        var path = "/old/agy"
        let usage = reading(gemini: 50)
        let model = model { .usage(usage) }
        model.geminiAgyPath = { path }
        model.geminiFetch = { _ in
            await MainActor.run { path = "/new/agy" }
            return .usage(usage)
        }
        await model.refreshGemini(manual: false)
        XCTAssertNil(model.gemini, "the replaced agy's answer was shown")
    }

    /// A, then B, then A again while A's read ran: still a change.
    func testAnAnswerFromBeforeASwitchAndBackIsDropped() async {
        var path = "/a/agy"
        let usage = reading(gemini: 50)
        let model = model { .usage(usage) }
        model.geminiAgyPath = { path }
        model.geminiFetch = { _ in
            await MainActor.run {
                path = "/b/agy"
                model.toolchainChanged()
                path = "/a/agy"
                model.toolchainChanged()
            }
            return .usage(usage)
        }
        await model.refreshGemini(manual: false)
        XCTAssertNil(model.gemini, "an answer from before the switches was shown")
    }

    /// A click that finds no agy to ask looks again; a poll does not.
    func testOnlyAClickWithNoAgyLooksAgain() async {
        let model = model({ .failed("unused") }, path: nil)
        var looks = 0
        model.geminiLookAgain = { looks += 1 }
        await model.refreshGemini(manual: false)
        XCTAssertEqual(looks, 0)
        await model.refreshGemini(manual: true)
        XCTAssertEqual(looks, 1)
    }

    /// A change seen while a read runs is asked about once, by that read's end.
    func testAChangeDuringAReadAsksTheNewAgyOnce() async throws {
        let asks = GeminiAsks()
        var path = "/a/agy"
        let usage = reading(gemini: 10)
        let model = model({ .usage(usage) }, asks: asks)
        model.geminiAgyPath = { path }
        model.start()
        try await Task.sleep(for: .milliseconds(100))      // start's own poll
        let before = await asks.paths.count
        model.geminiFetch = { p in
            await asks.record(p)
            if p == "/a/agy" {
                await MainActor.run {
                    path = "/b/agy"
                    model.toolchainChanged()
                }
            }
            return .usage(usage)
        }
        path = "/a/agy"
        model.geminiManualFloor = 0
        model.manualRefresh()
        try await Task.sleep(for: .milliseconds(300))
        let paths = await asks.paths
        XCTAssertEqual(paths.dropFirst(before).filter { $0 == "/b/agy" }.count, 1, "\(paths)")
    }

    /// Figures dropped as another account's take their time with them.
    func testNoWindowsClearsTheReadTime() async {
        let usage = reading(gemini: 20)
        let model = model { .usage(usage) }
        await model.refreshGemini(manual: false)
        XCTAssertNotNil(model.geminiUpdatedAt)
        model.geminiFetch = { _ in .noQuotaWindows }
        await model.refreshGemini(manual: true)
        XCTAssertNil(model.geminiUpdatedAt)
    }

    /// Figures whose agy is gone age like any unrefreshed reading.
    func testFiguresWhoseAgyIsGoneGoStale() async {
        var path: String? = "/opt/agy"
        let usage = reading(gemini: 20)
        let model = model { .usage(usage) }
        model.geminiAgyPath = { path }
        await model.refreshGemini(manual: false)
        path = nil
        for _ in 0..<UsageMeterModel.staleAfterMissedRefreshes { await model.refreshGemini(manual: false) }
        XCTAssertNotNil(model.geminiStaleSince)
    }

    /// A click reaches Gemini even when it is too soon for Claude, and even
    /// during the quiet interval.
    func testAClickReachesGeminiPastClaudesFloor() async throws {
        let asks = GeminiAsks()
        let model = model({ .unsupported("no usage") }, asks: asks)
        await model.refreshNow()                         // Claude's floor starts; Gemini quiets
        try await Task.sleep(for: .milliseconds(100))
        let afterPoll = await asks.paths.count
        model.manualRefresh()
        try await Task.sleep(for: .milliseconds(200))
        let afterClick = await asks.paths.count
        XCTAssertEqual(afterClick, afterPoll + 1, "the click did not reach Gemini")
    }

    /// The Claude and Codex figures don't wait for agy.
    func testARefreshStartsGeminiWithoutWaitingForIt() async {
        let model = UsageMeterModel()
        model.claudeFetch = { _ in .noCredentials }
        model.codexFetch = { CodexUsage(plan: nil, capturedAt: nil, fiveHour: UsageWindow(pct: 9), weekly: nil) }
        model.geminiAgyPath = { "/opt/agy" }
        let usage = reading(gemini: 5)
        model.geminiFetch = { _ in try? await Task.sleep(for: .seconds(30)); return .usage(usage) }
        let started = Date()
        await model.refreshNow()
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(model.codexHeadlinePct, 9)
    }
}
