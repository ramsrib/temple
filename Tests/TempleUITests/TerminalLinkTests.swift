import AppKit
import XCTest
import TempleCore
@testable import TempleUI

/// What a ⌘-clicked link may do, on this Mac and in a tab on a host (ADR-065).
final class TerminalLinkTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("temple-links-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("Fake.app"), withIntermediateDirectories: true)
        for name in ["notes.md", "a b.txt", "run.sh", "tool", "old.txt:7"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: folder.appendingPathComponent("tool").path)
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("innocent.txt"),
                                                   withDestinationURL: folder.appendingPathComponent("run.sh"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func resolve(_ link: String, host: String? = nil) -> TerminalLink {
        TerminalLink.resolve(link, directory: folder.path, host: host, thisMac: "Sris-Mac.local")
    }

    private func file(_ name: String) -> URL { folder.appendingPathComponent(name).standardizedFileURL }

    private func assertOpens(_ link: String, _ name: String, line: UInt = #line) {
        guard case .open(let url) = resolve(link) else { return XCTFail("\(link): \(resolve(link))", line: line) }
        XCTAssertEqual(url.path, file(name).path, line: line)
    }

    func testWebAndMailLinksOpenFromAnyTab() {
        for link in ["https://example.com/a?b=c#d", "http://10.0.0.4:3000/", "mailto:a@example.com"] {
            for host in [nil, "box"] { XCTAssertEqual(resolve(link, host: host), .open(URL(string: link)!)) }
        }
        XCTAssertEqual(resolve("http://localhost:3000"), .open(URL(string: "http://localhost:3000")!), "this Mac's own")
        XCTAssertEqual(resolve("https:relative"), .refuse(.notALink("https:relative")))
        XCTAssertEqual(resolve("mailto:"), .refuse(.notALink("mailto:")))
        XCTAssertEqual(resolve(""), .refuse(.notALink("")))
    }

    /// `localhost` printed on a host is the host's, never this Mac's.
    func testLocalhostOnAHostDoesNotOpenHere() {
        for link in ["http://localhost:3000/x", "http://127.0.0.1:8080", "http://[::1]:5173/", "https://app.localhost",
                     "http://0.0.0.0:8000", "http://LOCALHOST", "http://127.1:3000", "http://2130706433",
                     "http://0x7f.0.0.1", "http://[0:0:0:0:0:0:0:1]:3000", "http://[::ffff:127.0.0.1]"] {
            XCTAssertEqual(resolve(link, host: "box"), .refuse(.addressElsewhere(address: link, machine: "box")))
        }
        let lookalike = "https://localhost.example.com"
        XCTAssertEqual(resolve(lookalike, host: "box"), .open(URL(string: lookalike)!))
        for other in ["https://127.example.com", "http://[fe80::1]:3000", "http://[2001:db8::1]", "http://192.168.1.5"] {
            XCTAssertEqual(resolve(other, host: "box"), .open(URL(string: other)!))
        }
    }

    func testFilesOnThisMacOpen() {
        assertOpens("notes.md", "notes.md")
        assertOpens("./notes.md", "notes.md")
        assertOpens(folder.path + "/notes.md", "notes.md")
        assertOpens("file://" + folder.path + "/a%20b.txt", "a b.txt")
        assertOpens("file://localhost" + folder.path + "/notes.md", "notes.md")
        assertOpens("file://sris-mac" + folder.path + "/notes.md", "notes.md")
        XCTAssertEqual(resolve("~/"), .open(URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL.resolvingSymlinksInPath()))
        XCTAssertEqual(resolve("gone.md"), .refuse(.fileMissing(path: folder.path + "/gone.md")))
        for other in ["other-mac", "sris-mac.example.com"] {
            XCTAssertEqual(resolve("file://\(other)/etc/hosts"), .refuse(.fileElsewhere(name: "hosts", machine: other)))
        }
    }

    /// `file:line`, as agents and compilers print it.
    func testALineNumberIsNotPartOfTheFile() {
        for suffix in [":42", ":42:7", ":42-50", "#L42", "#L42-L50"] { assertOpens("notes.md" + suffix, "notes.md") }
        assertOpens("file://" + folder.path + "/notes.md#L42", "notes.md")
        assertOpens("old.txt:7", "old.txt:7")
    }

    /// Nothing that could run opens: Finder shows it.
    func testAnythingThatCouldRunIsOnlyShown() throws {
        for name in ["run.sh", "tool", "Fake.app"] { XCTAssertEqual(revealed(name), file(name).path) }
        XCTAssertEqual(revealed("innocent.txt"), file("run.sh").path, "what a link points at, not its own name")
        let alias = folder.appendingPathComponent("Report")
        try URL.writeBookmarkData(folder.appendingPathComponent("Fake.app").bookmarkData(options: .suitableForBookmarkFile), to: alias)
        XCTAssertEqual(revealed("Report"), alias.path, "a Finder alias would open its app")
        for name in ["go.fileloc", "go.inetloc", "go.webloc", "go.ftploc", "go.url"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
            XCTAssertEqual(revealed(name), file(name).path, "a location file opens what it names, an app included")
        }
    }

    private func revealed(_ link: String) -> String? {
        if case .reveal(let url) = resolve(link) { url.path } else { nil }
    }

    /// A path printed on a host is the host's, even where this Mac has one like it.
    func testAFileOnAHostIsNeverOpenedHere() {
        for link in ["notes.md", folder.path + "/notes.md:42", "file://" + folder.path + "/notes.md", "file://box/x/notes.md"] {
            XCTAssertEqual(resolve(link, host: "box"), .refuse(.fileElsewhere(name: "notes.md", machine: "box")))
        }
    }

    @MainActor
    func testALongAddressShowsBothEndsWhenAskedAbout() {
        XCTAssertEqual(LinkOpener.shown("vscode://file/x"), "vscode://file/x")
        let shown = LinkOpener.shown("vscode://" + String(repeating: "x", count: 900) + "&run=rm")
        XCTAssertTrue(shown.hasPrefix("vscode://") && shown.contains("…") && shown.hasSuffix("&run=rm"))
    }

    func testOtherAppsAreAskedAboutAndHiddenCharactersRefused() {
        XCTAssertEqual(resolve("vscode://file/x"), .ask(URL(string: "vscode://file/x")!))
        for link in ["https://example.com/\u{202E}gpj.exe", "https://exa\u{200B}mple.com", "notes.md\nrm"] {
            XCTAssertEqual(resolve(link), .refuse(.hiddenCharacters))
        }
    }
}
