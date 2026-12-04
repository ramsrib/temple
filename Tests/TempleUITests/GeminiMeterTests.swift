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
