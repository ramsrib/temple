import XCTest
@testable import TempleTerminal

/// What `sessions.focused` returns of a screen: blank rows dropped, a row's
/// padding trimmed from the end, its indentation kept.
final class ScreenLinesTests: XCTestCase {
    func testDropsBlankRowsAndTrimsPadding() {
        let screen = "  indented line   \n\n      \nprompt>      \r\n\tlast\t \n"
        XCTAssertEqual(GhosttyTerminalSurface.screenLines(screen), ["  indented line", "prompt>", "\tlast"])
    }

    func testAnEmptyScreenHasNoLines() {
        XCTAssertEqual(GhosttyTerminalSurface.screenLines(""), [])
        XCTAssertEqual(GhosttyTerminalSurface.screenLines("   \n \n"), [])
    }
}
