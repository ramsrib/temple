import XCTest
import SwiftUI
import AppKit
@testable import TempleUI
import TempleCore
import TempleTerminalAPI

/// A working agent's mark moves only on the agent's own report (ADR-056).
@MainActor
final class WorkingMarkTests: XCTestCase {
    /// Surfaces hold their model weakly.
    private var held: OpenSessionsModel?

    private func background() -> (SessionTab, FakeTerminalSurface) {
        let model = Fixture.openModel(factory: FakeTerminalSurfaceFactory())
        held = model
        model.openSession(Fixture.row("a", project: "/p/a"))
        model.openSession(Fixture.row("b", project: "/p/b"))
        let a = model.openTab(forSessionID: "a")!
        return (a, a.surface as! FakeTerminalSurface)
    }

    func testOnlyAWorkingReportMovesTheMark() {
        let (tab, surface) = background()
        XCTAssertFalse(tab.agentReportsWorking, "no report yet")
        surface.simulateProgramStatus(.init(state: .working))
        XCTAssertTrue(tab.agentReportsWorking)
        for state in [ProgramStatusReport.State.blocked, .done, .error, .idle] {
            surface.simulateProgramStatus(.init(state: .working))
            surface.simulateProgramStatus(.init(state: state))
            XCTAssertFalse(tab.agentReportsWorking, "\(state) is not working")
        }
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateProgramStatus(.init(state: .clear))
        XCTAssertFalse(tab.agentReportsWorking, "a clear ends the report")
    }

    func testTemplesOwnGuessesNeverMoveTheMark() {
        let (tab, surface) = background()
        surface.simulateSubmitInput()
        surface.simulateTitle("⠋ Working")
        XCTAssertEqual(tab.activity, .running, "the guess says running")
        XCTAssertFalse(tab.agentReportsWorking, "but no agent said so")
    }

    func testAnExitedAgentHoldsStill() {
        let (tab, surface) = background()
        surface.simulateProgramStatus(.init(state: .working))
        surface.simulateExit()
        XCTAssertFalse(tab.agentReportsWorking)
    }

    func testAReportAfterTheExitDoesNotMoveTheMark() {
        let (tab, surface) = background()
        surface.simulateExit(status: 1)
        surface.simulateProgramStatus(.init(state: .working))
        XCTAssertFalse(tab.agentReportsWorking, "the process is gone")
        XCTAssertEqual(tab.activity, .exited(status: 1), "the late report is ignored")
        XCTAssertNil(tab.programStatus)
    }

    /// Antigravity's mark keeps its coloured crown (ADR-055): CoreSVG once
    /// dropped it, and a wipe over a plain blue mark still changes pixels.
    func testAntigravitysMarkHasItsCrown() throws {
        let renderer = ImageRenderer(content: AgentBadge(agent: .antigravity, size: 48).padding(8).background(Color.white))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.nsImage)
        let rep = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        var warm = 0, blue = 0
        for y in 0..<rep.pixelsHigh { for x in 0..<rep.pixelsWide {
            guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if c.redComponent > c.blueComponent + 0.25 && c.saturationComponent > 0.4 { warm += 1 }
            if c.blueComponent > c.redComponent + 0.25 { blue += 1 }
        } }
        XCTAssertGreaterThan(warm, 50, "the crown's red and orange are drawn")
        XCTAssertGreaterThan(blue, warm, "under a mostly blue body")
    }

    func testReduceMotionHoldsTheMarkStill() {
        XCTAssertTrue(WorkingMark.moves(working: true, reduceMotion: false))
        XCTAssertFalse(WorkingMark.moves(working: true, reduceMotion: true))
        XCTAssertFalse(WorkingMark.moves(working: false, reduceMotion: false))
    }

    /// Resting marks mount zero AppKit NSViewRepresentable subviews so hundreds
    /// of idle sidebar rows and board cards pay no per-view AppKit cost, while
    /// working marks mount the AppKit/CA leaf (`MarkView`) instead of ticking
    /// SwiftUI's ViewGraph.
    func testRestingWorkingMarkMountsNoAppKitLeaf() {
        func allSubviews(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(allSubviews) }
        let resting = NSHostingView(rootView: WorkingMark(agent: .claude, size: 13, working: false))
        resting.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        resting.layoutSubtreeIfNeeded()
        XCTAssertTrue(allSubviews(resting).filter { String(describing: type(of: $0)) == "MarkView" }.isEmpty,
                      "resting WorkingMark must not mount MarkView")

        let moving = NSHostingView(rootView: WorkingMark(agent: .claude, size: 13, working: true))
        moving.frame = NSRect(x: 0, y: 0, width: 40, height: 40)
        moving.layoutSubtreeIfNeeded()
        XCTAssertEqual(allSubviews(moving).filter { String(describing: type(of: $0)) == "MarkView" }.count, 1,
                       "working WorkingMark mounts MarkView leaf")
    }

    /// Only `.needsAttention` ActivityDot mounts the GPU-pulsing `DotView`;
    /// resting states stay pure SwiftUI shapes with zero NSView overhead.
    func testActivityDotMountsPulsingDotOnlyForNeedsAttention() {
        func dotViews(for state: ActivityState) -> [NSView] {
            func allSubviews(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(allSubviews) }
            let host = NSHostingView(rootView: ActivityDot(state: state))
            host.frame = NSRect(x: 0, y: 0, width: 20, height: 20)
            host.layoutSubtreeIfNeeded()
            return allSubviews(host).filter { String(describing: type(of: $0)) == "DotView" }
        }
        XCTAssertEqual(dotViews(for: .needsAttention).count, 1)
        for state in [ActivityState.running, .idle, .exited(status: 0)] {
            XCTAssertTrue(dotViews(for: state).isEmpty, "\(state) must not mount DotView")
        }
    }

    func testEachAgentMovesInItsOwnManner() {
        XCTAssertEqual(WorkingMotion.of(.claude), .glyphs)
        XCTAssertEqual(WorkingMotion.of(.codex), .wipe)
        XCTAssertEqual(WorkingMotion.of(.antigravity), .wipe)
    }

    func testClaudesGlyphsGoThereAndBack() {
        let seconds = WorkingMotion.glyphSeconds
        let shown = (0..<20).map { WorkingMotion.glyph(at: (Double($0) + 0.5) * seconds) }
        XCTAssertEqual(Array(shown.prefix(10)), ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"])
        XCTAssertEqual(Array(shown.suffix(10)), Array(shown.prefix(10)), "the cycle repeats")
    }

    func testTheWipeCrossesOncePerPass() {
        let pass = WorkingMotion.wipeSeconds
        XCTAssertEqual(WorkingMotion.wipePhase(at: 0), 0, accuracy: 1e-9)
        XCTAssertEqual(WorkingMotion.wipePhase(at: pass / 2), 0.5, accuracy: 1e-9)
        XCTAssertEqual(WorkingMotion.wipePhase(at: pass * 3 + pass / 4), 0.25, accuracy: 1e-6)
    }

    func testOnlyCodexsMarkTakesTheTextColour() {
        XCTAssertTrue(Agent.codex.markIsTemplate)
        XCTAssertFalse(Agent.claude.markIsTemplate)
        XCTAssertFalse(Agent.antigravity.markIsTemplate, "Antigravity keeps its own colours")
    }

    /// Renders frames of each motion and checks that they differ over time,
    /// in both appearances. With WORKING_MARK_FRAMES=<dir> it also writes
    /// them out, enlarged, for a look.
    func testEachMotionDrawsDifferentFrames() throws {
        let out = ProcessInfo.processInfo.environment["WORKING_MARK_FRAMES"]
        for scheme in [ColorScheme.light, .dark] {
            for agent in Agent.allCases {
                let times = agent == .claude
                    ? (0..<6).map { (Double($0) + 0.5) * WorkingMotion.glyphSeconds }
                    : (0..<6).map { Double($0) / 6 * WorkingMotion.wipeSeconds }
                var frames: [Data] = []
                for (i, t) in times.enumerated() {
                    let view = WorkingFrame(agent: agent, size: 48, time: t)
                        .frame(width: 48, height: 48)
                        .padding(8)
                        .background(scheme == .dark ? Color(white: 0.12) : .white)
                        .environment(\.colorScheme, scheme)
                    let renderer = ImageRenderer(content: view)
                    renderer.scale = 2
                    let image = try XCTUnwrap(renderer.nsImage, "\(agent) renders")
                    let png = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation))?
                        .representation(using: .png, properties: [:]))
                    frames.append(png)
                    if let out {
                        try png.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(scheme)-\(agent.rawValue)-\(i).png"))
                    }
                }
                XCTAssertGreaterThan(Set(frames).count, 3, "\(agent) in \(scheme) moves")
            }
        }
    }
}
