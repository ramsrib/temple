import XCTest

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

    private func count(_ pattern: String, in text: String) -> Int {
        (try? NSRegularExpression(pattern: pattern))?.numberOfMatches(in: text, range: NSRange(text.startIndex..., in: text)) ?? 0
    }
}
