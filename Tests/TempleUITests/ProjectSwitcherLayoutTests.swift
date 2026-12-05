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

    /// The selection's leading edge lands on a whole-tile slot, so the far
    /// edge still cuts a tile in half (centring put the cut anywhere).
    func testRevealPutsTheSelectionOnAWholeTileSlot() {
        for room in [700.0, 900, 1200, 1600] {
            let width = ProjectSwitcherHUD.visibleWidth(row: 4000, room: room)
            let anchor = ProjectSwitcherHUD.revealAnchor(visibleWidth: width)
            let lead = anchor * (width - ProjectSwitcherHUD.tileWidth)
            XCTAssertEqual(lead.truncatingRemainder(dividingBy: step), 0, accuracy: 0.001, "room \(room)")
            XCTAssertLessThanOrEqual(lead + ProjectSwitcherHUD.tileWidth, width, "the selection is wholly in view")
        }
    }

    /// Every tile counts its open tabs; the project you are leaving says
    /// so as well, without losing its count (cold read, 2026-11-29).
    func testTheCaptionCountsOpenTabsAndMarksWhereYouAre() {
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 1, isCurrent: false), "1 tab open")
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 3, isCurrent: false), "3 tabs open")
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 3, isCurrent: true), "You're here · 3 tabs open")
        XCTAssertEqual(ProjectSwitcherHUD.caption(tabs: 0, isCurrent: true), "You're here")
    }
}
