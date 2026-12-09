import XCTest
import AppKit
@testable import TempleUI
import TempleCore
import TempleTerminalAPI

/// Temple's icon shimmers while any agent reports working (ADR-057).
@MainActor
final class WorkingAppIconTests: XCTestCase {
    /// Surfaces hold their model weakly.
    private var held: OpenSessionsModel?

    private func model(_ ids: [String]) -> (OpenSessionsModel, [FakeTerminalSurface]) {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        held = model
        for (i, id) in ids.enumerated() { model.openSession(Fixture.row(id, project: "/p/\(i)")) }
        let surfaces = ids.map { model.openTab(forSessionID: $0)!.surface as! FakeTerminalSurface }
        return (model, surfaces)
    }

    private func settle(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testAnyTabInAnyProjectWorkingTurnsItOn() {
        let (model, surfaces) = model(["a", "b"])
        var changes: [Bool] = []
        let tracker = AgentsWorkingTracker(model: model, stopDelay: 0.2) { changes.append($0) }
        settle()
        XCTAssertEqual(changes, [], "nothing works yet")
        surfaces[1].simulateProgramStatus(.init(state: .working))
        settle()
        XCTAssertEqual(changes, [true], "a tab in another project counts")
        surfaces[0].simulateProgramStatus(.init(state: .working))
        settle()
        XCTAssertEqual(changes, [true], "a second working tab changes nothing")
        XCTAssertTrue(tracker.anyWorking)
    }

    func testItStopsOnlyAfterTheHoldAndOnlyWhenAllAreQuiet() {
        let (model, surfaces) = model(["a", "b"])
        var changes: [Bool] = []
        _ = withExtendedLifetime(AgentsWorkingTracker(model: model, stopDelay: 0.2) { changes.append($0) }) { tracker in
            surfaces[0].simulateProgramStatus(.init(state: .working))
            surfaces[1].simulateProgramStatus(.init(state: .working))
            settle()
            surfaces[0].simulateProgramStatus(.init(state: .done))
            settle(0.3)
            XCTAssertEqual(changes, [true], "b still works")
            surfaces[1].simulateProgramStatus(.init(state: .idle))
            settle(0.05)
            XCTAssertEqual(changes, [true], "held, in case the next turn starts")
            surfaces[1].simulateProgramStatus(.init(state: .working))
            settle(0.3)
            XCTAssertEqual(changes, [true], "the next turn came within the hold: no flicker")
            surfaces[1].simulateProgramStatus(.init(state: .done))
            settle(0.35)
            XCTAssertEqual(changes, [true, false])
            return tracker
        }
    }

    func testClosingOrExitingTheLastWorkingTabTurnsItOff() {
        let (model, surfaces) = model(["a", "b"])
        var changes: [Bool] = []
        let tracker = AgentsWorkingTracker(model: model, stopDelay: 0.05) { changes.append($0) }
        surfaces[0].simulateProgramStatus(.init(state: .working))
        surfaces[1].simulateProgramStatus(.init(state: .working))
        settle()
        model.closeTab(model.openTab(forSessionID: "a")!.id)
        surfaces[1].simulateExit(status: 0)
        settle(0.2)
        XCTAssertEqual(changes, [true, false])
        XCTAssertFalse(tracker.anyWorking)
    }

    func testANewTurnRestartsTheHoldEvenInOneRunLoopTurn() {
        let (model, surfaces) = model(["a"])
        var changes: [Bool] = []
        let tracker = AgentsWorkingTracker(model: model, stopDelay: 0.3) { changes.append($0) }
        surfaces[0].simulateProgramStatus(.init(state: .working))
        settle()
        surfaces[0].simulateProgramStatus(.init(state: .done))
        settle(0.2)   // the first hold is two thirds gone
        surfaces[0].simulateProgramStatus(.init(state: .working))
        surfaces[0].simulateProgramStatus(.init(state: .done))   // the same turn of the run loop
        settle(0.15)
        XCTAssertEqual(changes, [true], "the old hold was cancelled by the new turn")
        settle(0.3)
        XCTAssertEqual(changes, [true, false], "and a fresh one ran out")
        XCTAssertFalse(tracker.anyWorking)
    }

    func testQuittingStopsItAtOnce() {
        let (model, surfaces) = model(["a"])
        var changes: [Bool] = []
        let tracker = AgentsWorkingTracker(model: model, stopDelay: 5) { changes.append($0) }
        surfaces[0].simulateProgramStatus(.init(state: .working))
        settle()
        tracker.stopForQuit()
        XCTAssertEqual(changes, [true, false], "no hold: the exits won't be reported")
        surfaces[0].simulateProgramStatus(.init(state: .working))
        settle()
        XCTAssertEqual(changes, [true, false], "and nothing restarts it")
    }

    func testGuessesNeverTurnItOn() {
        let (model, surfaces) = model(["a"])
        var changes: [Bool] = []
        let tracker = AgentsWorkingTracker(model: model, stopDelay: 0.05) { changes.append($0) }
        surfaces[0].simulateSubmitInput()
        surfaces[0].simulateTitle("⠋ Working")
        settle()
        XCTAssertEqual(changes, [])
        XCTAssertFalse(tracker.anyWorking)
    }

    // MARK: - The shimmer

    /// A stand-in icon: a dark square with a copper bar and a white mark.
    private func icon() -> NSImage {
        NSImage(size: NSSize(width: 256, height: 256), flipped: false) { r in
            NSColor(srgbRed: 0.2, green: 0.2, blue: 0.22, alpha: 1).setFill(); r.fill()
            NSColor(srgbRed: 0.85, green: 0.55, blue: 0.42, alpha: 1).setFill()
            NSRect(x: 20, y: 100, width: 216, height: 60).fill()
            NSColor.white.setFill(); NSRect(x: 100, y: 30, width: 50, height: 20).fill()
            return true
        }
    }

    private func pixel(_ image: NSImage, _ x: Int, _ y: Int) -> NSColor {
        // The frame's own bitmap: re-rendering a 128 pt frame would halve it.
        let rep = image.representations.compactMap { $0 as? NSBitmapImageRep }.first
            ?? NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.colorAt(x: x, y: rep.pixelsHigh - 1 - y)!.usingColorSpace(.sRGB)!
    }

    func testTheLightCrossesTheCopperAndNothingElse() throws {
        let base = icon()
        let frames = try XCTUnwrap(AppIconShimmer.frames(for: base, pixels: 256))
        XCTAssertGreaterThan(frames.count, 5)
        XCTAssertLessThan(Double(frames.count) * AppIconShimmer.frameInterval, AppIconShimmer.cycle,
                          "the crossing leaves a rest")
        if let out = ProcessInfo.processInfo.environment["SHIMMER_FRAMES"] {
            let real = NSImage(contentsOfFile: "/Applications/Temple.app/Contents/Resources/AppIcon.icns")
            for (name, set) in [("stub", frames), ("temple", real.flatMap { AppIconShimmer.frames(for: $0, pixels: 256) } ?? [])] {
                for (i, f) in set.enumerated() {
                    try NSBitmapImageRep(data: f.tiffRepresentation!)!.representation(using: .png, properties: [:])!
                        .write(to: URL(fileURLWithPath: "\(out)/\(name)-\(i).png"))
                }
            }
        }
        // The light on the bar's middle, and away from it at the start.
        let early = frames[0]
        let mid = try XCTUnwrap(frames.max { pixel($0, 128, 130).brightnessComponent < pixel($1, 128, 130).brightnessComponent })
        XCTAssertGreaterThan(pixel(mid, 128, 130).brightnessComponent,
                             pixel(early, 128, 130).brightnessComponent + 0.03, "the copper brightens under the light")
        for frame in frames {
            XCTAssertEqual(pixel(frame, 128, 220).brightnessComponent, pixel(early, 128, 220).brightnessComponent,
                           accuracy: 0.005, "the dark ground stays dark")
            XCTAssertEqual(pixel(frame, 125, 40).brightnessComponent, pixel(early, 125, 40).brightnessComponent,
                           accuracy: 0.005, "the white mark is untouched")
            // Nowhere along the bar is darker than unlit copper.
            let unlit = pixel(early, 230, 130).brightnessComponent
            for x in stride(from: 24, through: 232, by: 4) {
                XCTAssertGreaterThanOrEqual(pixel(frame, x, 130).brightnessComponent, unlit - 0.005, "no dark fringe at \(x)")
            }
        }
    }

    func testAnIconWithoutCopperNeverShimmers() {
        let grey = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { r in NSColor.gray.setFill(); r.fill(); return true }
        XCTAssertNil(AppIconShimmer.frames(for: grey, pixels: 64))
        var sets = 0
        let shimmer = AppIconShimmer(base: { grey }, setIcon: { _ in sets += 1 }, watchSystem: false)
        shimmer.setWorking(true)
        settle(0.3)
        XCTAssertEqual(sets, 0, "nothing to light, nothing set")
    }

    /// Runs the main run loop until `done` holds, or `timeout` passes.
    private func settle(until done: () -> Bool, timeout: TimeInterval = 10) {
        let end = Date().addingTimeInterval(timeout)
        while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    func testItSweepsThenRestsAndPutsTheIconBack() {
        var set: [NSImage?] = []
        let frames = AppIconShimmer.frames(for: icon(), pixels: AppIconShimmer.pixels)!.count
        let shimmer = AppIconShimmer(base: { self.icon() }, setIcon: { set.append($0) }, watchSystem: false)
        shimmer.setWorking(true)
        settle(until: { set.count == frames + 1 })
        XCTAssertEqual(set.dropLast().filter { $0 == nil }.count, 0, "one crossing, frame by frame")
        XCTAssertNil(set.last ?? NSImage(), "then the rest, on the bundle's icon")
        settle(0.3)
        XCTAssertEqual(set.count, frames + 1, "nothing is set while it rests")
        shimmer.setWorking(true)
        XCTAssertEqual(set.count, frames + 1, "asking again doesn't start a second sweep")
        shimmer.setWorking(false)
        XCTAssertEqual(set.count, frames + 1, "stopping during the rest sets nothing: the icon is already the bundle's")
        settle(AppIconShimmer.rest(after: frames) + 0.2)
        XCTAssertEqual(set.count, frames + 1, "and nothing more")

        shimmer.setWorking(true)
        settle(until: { set.count >= frames + 3 })
        shimmer.setWorking(false)
        XCTAssertNil(set.last ?? NSImage(), "stopping mid-crossing puts the bundle's icon back")
        let stopped = set.count
        settle(0.5)
        XCTAssertEqual(set.count, stopped, "and the crossing stops")
    }
}
