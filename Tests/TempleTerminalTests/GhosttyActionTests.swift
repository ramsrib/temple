import Foundation
import XCTest

/// Everything libghostty can ask the app for, each either handled by
/// `GhosttyApp` or listed here with the reason it isn't. A request nobody
/// answers is dropped without an error: that is how an engine upgrade broke
/// every link for six releases (ADR-065). When this fails after an upgrade,
/// decide what the new request should do, then handle it or list it.
final class GhosttyActionTests: XCTestCase {
    private static let notHandled: [String: String] = {
        var list: [String: String] = [:]
        func skip(_ reason: String, _ names: String...) { for name in names { list[name] = reason } }
        skip("Ghostty's own windows, tabs, splits and quitting: Temple has its own, and the agent's keys come first",
             "QUIT", "NEW_WINDOW", "NEW_TAB", "CLOSE_TAB", "NEW_SPLIT", "CLOSE_ALL_WINDOWS", "TOGGLE_MAXIMIZE",
             "TOGGLE_FULLSCREEN", "TOGGLE_TAB_OVERVIEW", "TOGGLE_WINDOW_DECORATIONS", "TOGGLE_QUICK_TERMINAL",
             "TOGGLE_COMMAND_PALETTE", "TOGGLE_VISIBILITY", "TOGGLE_BACKGROUND_OPACITY", "MOVE_TAB", "GOTO_TAB",
             "GOTO_SPLIT", "GOTO_WINDOW", "RESIZE_SPLIT", "EQUALIZE_SPLITS", "TOGGLE_SPLIT_ZOOM", "PRESENT_TERMINAL",
             "SIZE_LIMIT", "RESET_WINDOW_SIZE", "INITIAL_SIZE", "RESIZE_WINDOW", "FLOAT_WINDOW", "CLOSE_WINDOW",
             "MOVE_TAB_TO_NEW_WINDOW", "QUIT_TIMER", "UNDO", "REDO", "CHECK_FOR_UPDATES")
        skip("titles are the session's, set in Temple",
             "SET_TAB_TITLE", "SET_WINDOW_TITLE", "PROMPT_TITLE", "COPY_TITLE_TO_CLIPBOARD")
        skip("the config is Temple's, written by it", "OPEN_CONFIG", "RELOAD_CONFIG", "CONFIG_CHANGE")
        skip("debugging tools Temple doesn't offer",
             "INSPECTOR", "SHOW_GTK_INSPECTOR", "RENDER_INSPECTOR", "EXPORT_TERMINAL_IO")
        skip("not for macOS", "SHOW_ON_SCREEN_KEYBOARD")
        skip("nothing in Temple shows it",
             "KEY_SEQUENCE", "KEY_TABLE", "COMMAND_FINISHED", "READONLY", "SELECTION_CHANGED", "CELL_SIZE", "COLOR_CHANGE")
        skip("the view draws itself", "RENDER")
        skip("only sent with mouse-hide-while-typing, which is off", "MOUSE_VISIBILITY")
        // Things Ghostty's own app does and Temple doesn't: the 2026-12-24
        // audit in ADR-065.
        skip("gap: no scrollbar", "SCROLLBAR")
        skip("gap: a password prompt doesn't turn on secure keyboard entry", "SECURE_INPUT")
        skip("gap: a renderer that fails isn't reported", "RENDERER_HEALTH")
        skip("gap: OSC 9;4 progress isn't shown", "PROGRESS_REPORT")
        return list
    }()

    func testEveryRequestTheEngineCanMakeIsHandledOrListed() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // One folder, named for what the framework was built for: this Mac's
        // architecture, or both for a release.
        let kit = repo.appendingPathComponent("Vendor/GhosttyKit.xcframework")
        let build = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: kit, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("macos-") })
        let header = try String(contentsOf: build.appendingPathComponent("Headers/ghostty.h"), encoding: .utf8)
        let end = try XCTUnwrap(header.range(of: "} ghostty_action_tag_e;"))
        let start = try XCTUnwrap(header.range(of: "typedef enum {", options: .backwards, range: header.startIndex..<end.lowerBound))
        let requests = Self.names(#"GHOSTTY_ACTION_([A-Z_]+)"#, in: String(header[start.upperBound..<end.lowerBound]))
        XCTAssertGreaterThan(requests.count, 50, "the list was read from ghostty.h")

        let source = try String(contentsOf: repo.appendingPathComponent("Sources/TempleTerminal/GhosttyApp.swift"), encoding: .utf8)
        let handled = Self.names(#"case GHOSTTY_ACTION_([A-Z_]+):"#, in: source)
        let listed = Set(Self.notHandled.keys)
        XCTAssertEqual(requests.subtracting(handled).subtracting(listed), [],
                       "libghostty can ask for these and Temple drops them: handle them in GhosttyApp, or list them here with the reason")
        XCTAssertEqual(listed.intersection(handled), [], "handled now: take these off the list")
        XCTAssertEqual(listed.subtracting(requests), [], "libghostty no longer asks for these: take them off the list")
    }

    private static func names(_ pattern: String, in text: String) -> Set<String> {
        let regex = try! NSRegularExpression(pattern: pattern)
        return Set(regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        })
    }
}
