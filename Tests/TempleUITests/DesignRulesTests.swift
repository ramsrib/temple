import AppKit
import XCTest
@testable import TempleUI

/// The rules in docs/DESIGN.md that code can check.
final class DesignRulesTests: XCTestCase {
    /// Only the terminal has a scroll bar. Every SwiftUI scroll view says
    /// `.scrollIndicators(.never)`; without it macOS draws its own, wide and
    /// permanent when a mouse is plugged in.
    func testNoPageShowsAScrollBar() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TempleUI")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThan(files.count, 20)
        var seen = 0
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
                .split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }.joined(separator: "\n")
            let scrolling = count(#"\b(?:ScrollView|List|Form|Table|TextEditor)\s*(?:\([^)\n]*\))?\s*\{|\bTextEditor\("#, in: code)
            let hidden = count(#"\.scrollIndicators\(\.never\)"#, in: code)
            seen += scrolling
            XCTAssertEqual(scrolling, hidden, """
                \(file.lastPathComponent) has \(scrolling) scrolling views and hides \(hidden) scroll bars. Only the terminal shows one \
                (docs/DESIGN.md, "Scroll bars"): add .scrollIndicators(.never) to each.
                """)
        }
        XCTAssertGreaterThan(seen, 10, "the scan no longer finds scroll views")
    }

    /// Search, find, and filter inputs must use `NoAutoFillSearchInput` /
    /// `NoAutoFillField` (`NoAutoFillTextField`), never raw SwiftUI `TextField`.
    /// SwiftUI `TextField` leaves `isAutomaticTextCompletionEnabled == true`
    /// until after `becomeFirstResponder()`, so macOS 15/26/27 flashes an
    /// out-of-process AutoFill/suggestion dropdown before `.onChange(of: focused)`
    /// can suppress it.
    func testSearchAndFindFieldsUseNoAutoFillTextField() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let views = root.appendingPathComponent("Sources/TempleUI")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: views, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let forbidden = try NSRegularExpression(
            pattern: #"\bTextField\([^\n]*(?:Search|Find|Filter|searchText|searchQuery|filterText|needle|Jump to a session|session in project|composerText)"#,
            options: [.caseInsensitive]
        )
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (index, raw) in lines.enumerated() {
                let line = raw.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("//") else { continue }
                let range = NSRange(line.startIndex..., in: line)
                if forbidden.firstMatch(in: line, range: range) != nil {
                    XCTFail("""
                        \(file.lastPathComponent):\(index + 1) uses SwiftUI TextField for a search/find/filter/palette/composer box: \(line)
                        SwiftUI TextField flashes macOS AutoFill dropdowns before focus callbacks run.
                        Use NoAutoFillSearchInput, NoAutoFillField, or NoAutoFillMultilineField (OverlayFocus.swift) instead.
                        """)
                }
            }
        }

        // Pin the pre-super suppression order in NoAutoFillTextField.
        let overlayFocus = try String(contentsOf: views.appendingPathComponent("Views/OverlayFocus.swift"), encoding: .utf8)
        let classRange = try XCTUnwrap(overlayFocus.range(of: "final class NoAutoFillTextField: NSTextField"))
        let classTail = overlayFocus[classRange.upperBound...]
        let becomeRange = try XCTUnwrap(classTail.range(of: "override func becomeFirstResponder() -> Bool"))
        let tail = classTail[becomeRange.upperBound...]
        let superRange = try XCTUnwrap(tail.range(of: "super.becomeFirstResponder()"))
        let beforeSuper = String(tail[..<superRange.lowerBound])
        XCTAssertTrue(beforeSuper.contains("isAutomaticTextCompletionEnabled = false"),
                      "NoAutoFillTextField must disable isAutomaticTextCompletionEnabled BEFORE super.becomeFirstResponder()")
        XCTAssertTrue(beforeSuper.contains("contentType = nil"),
                      "NoAutoFillTextField must clear contentType BEFORE super.becomeFirstResponder()")
        XCTAssertTrue(beforeSuper.contains("OverlayFocus.suppressFieldEditorPopups"),
                      "NoAutoFillTextField must pre-suppress the field editor BEFORE super.becomeFirstResponder()")
    }

    /// `NoAutoFillTextField` with `focusOnClickOnly` refuses automatic initial
    /// focus (e.g. inside the Schedule popover) while still accepting explicit
    /// focus, and always restores `.textColor` caret visibility on focus even
    /// if a previous composer hid the shared field editor's insertion point.
    @MainActor
    func testNoAutoFillTextFieldFocusOnClickOnlyAndRestoresCaretColor() throws {
        let field = NoAutoFillTextField(frame: NSRect(x: 0, y: 0, width: 80, height: 20))
        XCTAssertTrue(field.acceptsFirstResponder)
        field.focusOnClickOnly = true
        XCTAssertFalse(field.acceptsFirstResponder, "popover time field must not steal initial keyboard focus on open")

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let nextField = NoAutoFillTextField(frame: NSRect(x: 10, y: 10, width: 120, height: 24))
        window.contentView?.addSubview(nextField)
        if let shared = window.fieldEditor(true, for: nextField) as? NSTextView {
            shared.insertionPointColor = .clear
        }
        window.makeFirstResponder(nextField)
        let editor = try XCTUnwrap(nextField.currentEditor() as? NSTextView)
        XCTAssertEqual(editor.insertionPointColor, .textColor, "caret color must be restored on focus")
    }

    private func count(_ pattern: String, in text: String) -> Int {
        (try? NSRegularExpression(pattern: pattern))?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0
    }
}
