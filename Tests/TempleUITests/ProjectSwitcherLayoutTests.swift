import XCTest
@testable import TempleUI

/// ⌘P's row when it is wider than the window: the visible width cuts the
/// last tile in half, and revealing the selection keeps the cut there.
final class ProjectSwitcherLayoutTests: XCTestCase {
    private let step = ProjectSwitcherHUD.tileWidth + ProjectSwitcherHUD.tileSpacing

    func testARowThatFitsIsShownWhole() {
        XCTAssertEqual(ProjectSwitcherHUD.visibleWidth(row: 600, room: 900), 600)
    }

    func testAnOverflowingRowEndsOnHalfATile() {
        let width = ProjectSwitcherHUD.visibleWidth(row: 2000, room: 900)
        let leftover = (width - ProjectSwitcherHUD.tileWidth / 2).truncatingRemainder(dividingBy: step)
        XCTAssertEqual(leftover, 0, accuracy: 0.001, "whole tiles, then half of one")
        XCTAssertLessThanOrEqual(width, 900)
    }

    /// The row stands still while the selection walks its whole tiles, then
    /// moves one tile a tap, the selection on the last whole tile; walking
    /// back, it moves only once the selection passes the leading edge.
    func testTheRowScrollsOnlyWhenTheSelectionLeavesTheWholeTiles() {
        let slots = 8
        var first = 0
        var firsts: [Int] = []
        for selection in 1..<12 {
            first = ProjectSwitcherHUD.firstVisible(keeping: selection, from: first, slots: slots, count: 17)
            firsts.append(first)
        }
        XCTAssertEqual(firsts, [0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4], "still for the first 8 tiles")
        for selection in stride(from: 10, through: 3, by: -1) {
            first = ProjectSwitcherHUD.firstVisible(keeping: selection, from: first, slots: slots, count: 17)
            XCTAssertEqual(first, min(4, selection), "back to \(selection)")
        }
    }

    /// Wrapping from the last tile to the first goes back to the row's
    /// start, and from the first to the last, to its end.
    func testWrappingJumpsToTheOtherEnd() {
        XCTAssertEqual(ProjectSwitcherHUD.firstVisible(keeping: 0, from: 9, slots: 8, count: 17), 0)
        XCTAssertEqual(ProjectSwitcherHUD.firstVisible(keeping: 16, from: 0, slots: 8, count: 17), 9)
    }

    /// A leading tile kept from a narrower window (or from before a project
    /// closed) is past where the row's end stops the scroll: it is read as
    /// the tiles actually in view, so a selection already whole there
    /// doesn't scroll the row. 10 projects: wrapped to the end with 4
    /// slots (first 6), widened to 6 slots (4-9 in view), back to 6, then
    /// narrowed to 4 again: 6 is whole at 6-9 without a scroll.
    func testALeadingTileFromAnotherWidthIsReadAsTheTilesInView() {
        var first = ProjectSwitcherHUD.firstVisible(keeping: 9, from: 0, slots: 4, count: 10)
        XCTAssertEqual(first, 6)
        first = ProjectSwitcherHUD.firstVisible(keeping: 9, from: first, slots: 6, count: 10)
        XCTAssertEqual(first, 4, "widened: the row's end shows 4-9")
        first = ProjectSwitcherHUD.firstVisible(keeping: 6, from: first, slots: 6, count: 10)
        XCTAssertEqual(first, 4)
        first = ProjectSwitcherHUD.firstVisible(keeping: 6, from: first, slots: 4, count: 10)
        XCTAssertEqual(first, 4, "narrowed: 6 is still in view at 4-7, the row not moved a tile")
    }

    func testWholeSlotsCountsTheTilesBesideTheHalfOne() {
        for whole in 1...12 {
            let width = CGFloat(whole) * step + ProjectSwitcherHUD.tileWidth / 2
            XCTAssertEqual(ProjectSwitcherHUD.wholeSlots(visibleWidth: width), whole)
        }
    }

    /// Every tile counts its open tabs, the current one included: its
    /// filled folder and outline mark it, not words (owner, 2026-12-08).
    func testTheCaptionCountsOpenTabsTheSameOnEveryTile() {
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 1), "1 tab open")
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 3), "3 tabs open")
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 0), "No tabs open")
    }

    func testTheDotShowsTheLoudestState() {
        XCTAssertEqual(ProjectActivityDot.state(of: [.running, .needsAttention, .idle]), .needsAttention)
        XCTAssertEqual(ProjectActivityDot.state(of: [.idle, .running]), .running)
        XCTAssertNil(ProjectActivityDot.state(of: [.idle]))
        XCTAssertNil(ProjectActivityDot.state(of: []))
    }
}
