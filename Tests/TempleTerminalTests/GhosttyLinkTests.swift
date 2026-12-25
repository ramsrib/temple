import AppKit
import GhosttyKit
import XCTest
@testable import TempleRemoteHost
import TempleTerminalAPI
@testable import TempleTerminal

/// ⌘-clicking a link, through the real engine (ADR-065). libghostty 1.4
/// stopped opening links itself and Temple did nothing with its request, so
/// from v0.17.0 to v0.22.0 every ⌘-click was silently dropped. These print
/// links from a real process and click them: an engine update that changes
/// who opens a link, or how one is found, fails here.
@MainActor
final class GhosttyLinkTests: XCTestCase {
    private final class Recorder: TerminalSurfaceDelegate {
        var links: [String] = [], inputs = 0
        func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState) {}
        func surface(_ surface: TerminalSurface, didUpdateTitle title: String) {}
        func surfaceDidRing(_ surface: TerminalSurface) {}
        func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String) {}
        func surface(_ surface: TerminalSurface, didClickLink link: String) { links.append(link) }
        func surfaceDidReceiveInput(_ surface: TerminalSurface) { inputs += 1 }
    }

    private struct Terminal {
        let surface: GhosttyTerminalSurface, view: GhosttySurfaceView, window: NSWindow, recorder: Recorder
        /// What the program has read, as `cat -v` would show it.
        let received: () -> String
    }

    /// Row 1 an embedded link ("Docs"), row 2 a printed URL, row 3 a path,
    /// row 4 plain words, and a URL on the last row.
    private static let screen =
        #"printf '\033[H\033[2J\033]8;;https://example.com/docs\033\\Docs page\033]8;;\033\\\r\nhttps://example.org/plain\r\n./Sources/App.swift:42\r\nplain words here\r\n\033[999;1Hhttps://example.net/last'"#
    /// What a program that takes the mouse sets: clicks and motion, SGR.
    private static let takeMouse = #"printf '\033[?1000h\033[?1003h\033[?1006h'"#

    /// - Parameter launch: wraps the script, which writes what it reads to
    ///   its `$1`; by default it runs as is.
    private func terminal(mouse: Bool, launch: (_ script: String, _ input: String) -> [String] = {
        ["/bin/sh", "-c", $0, "sh", $1]
    }) throws -> Terminal {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("temple-link-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = dir.appendingPathComponent("in").path
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Recorder()
        surface.delegate = recorder
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 300)
        view.mouseButtonHeld = { false }
        window.contentView?.addSubview(view)
        let script = "stty raw -echo; \(Self.screen); \(mouse ? Self.takeMouse : ":"); exec cat > \"$1\""
        try surface.start(TerminalCommand(argv: launch(script, input), cwd: "/"))
        // A selection is copied: not to the clipboard of whoever runs this.
        let pasteboard = NSPasteboard.withUniqueName()
        GhosttySurfaceView.clipboard = { pasteboard }
        addTeardownBlock { @MainActor in
            GhosttySurfaceView.clipboard = { .general }
            pasteboard.releaseGlobally()
            surface.terminate(); window.close()
            try? FileManager.default.removeItem(at: dir)
        }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")
        try wait("the screen") { surface.visibleLines().contains("plain words here") && view.mouseReachesProgram() == mouse }
        return Terminal(surface: surface, view: view, window: window, recorder: recorder,
                        received: { (try? String(contentsOfFile: input, encoding: .utf8)) ?? "" })
    }

    private func wait(_ what: String, until done: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out waiting for \(what)") }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    private func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.15)) }

    /// The middle of the third column of a row (from 1), in window points.
    private func point(_ terminal: Terminal, row: Int) throws -> NSPoint {
        let size = ghostty_surface_size(try XCTUnwrap(terminal.view.surface))
        let scale = terminal.window.backingScaleFactor
        let cell = CGSize(width: CGFloat(size.cell_width_px) / scale, height: CGFloat(size.cell_height_px) / scale)
        return NSPoint(x: 8 + cell.width * 2.5, y: terminal.view.frame.height - 6 - cell.height * (CGFloat(row) - 0.5))
    }

    private func mouse(_ type: NSEvent.EventType, _ terminal: Terminal, at point: NSPoint,
                       _ flags: NSEvent.ModifierFlags, clicks: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: 0,
                           windowNumber: terminal.window.windowNumber, context: nil, eventNumber: 0,
                           clickCount: clicks, pressure: 1)!
    }

    private func click(_ terminal: Terminal, row: Int, _ flags: NSEvent.ModifierFlags = .command,
                       releasedAtRow: Int? = nil, clicks: Int = 1) throws {
        let down = try point(terminal, row: row), up = try point(terminal, row: releasedAtRow ?? row)
        terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: down, flags))
        terminal.view.mouseDown(with: mouse(.leftMouseDown, terminal, at: down, flags, clicks: clicks))
        if up != down { terminal.view.mouseDragged(with: mouse(.leftMouseDragged, terminal, at: up, flags)) }
        terminal.view.mouseUp(with: mouse(.leftMouseUp, terminal, at: up, flags, clicks: clicks))
        settle()
    }

    private static let expected = ["https://example.com/docs", "https://example.org/plain", "./Sources/App.swift:42"]

    /// Antigravity's and Codex's inline screens: the mouse is the terminal's.
    func testACommandClickReportsTheLink() throws {
        let terminal = try terminal(mouse: false)
        for row in 1...3 { try click(terminal, row: row) }
        XCTAssertEqual(terminal.recorder.links, Self.expected)
        try click(terminal, row: 4)
        try click(terminal, row: 1, [])
        XCTAssertEqual(terminal.recorder.links, Self.expected, "plain words, and a click without ⌘, open nothing")
    }

    /// Every tab on a host (tmux has the mouse), and full-screen agents.
    func testACommandClickReportsTheLinkWhileAProgramHasTheMouse() throws {
        let terminal = try terminal(mouse: true)
        for row in 1...3 { try click(terminal, row: row) }
        XCTAssertEqual(terminal.recorder.links, Self.expected)
        XCTAssertEqual(terminal.recorder.inputs, 0, "a click Temple keeps is not input to the agent")
        XCTAssertFalse(terminal.received().contains("\u{1B}[<0;"), "and the program never hears of it")

        try click(terminal, row: 1, [.command, .shift])
        XCTAssertEqual(terminal.recorder.links.count, 4, "⇧⌘ is libghostty's own way, and still works")
    }

    /// The whole way a link in a tab on a host takes, but for the ssh:
    /// Temple's own tmux chain, attached with the TERM its ssh runs under.
    /// tmux has the mouse, and passes an embedded link on.
    func testACommandClickReportsTheLinkThroughTemplesTmux() throws {
        guard let tmux = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux"].first(where: FileManager.default.isExecutableFile)
        else { throw XCTSkip("no tmux on this Mac") }
        let socket = "temple-link-test-\(UUID().uuidString.prefix(8))"
        func run(_ arguments: String) -> [String] {
            ["/usr/bin/env", "-u", "TMUX", "TERM=xterm-256color", "/bin/sh", "-c", "exec \"$0\" -L \(socket) -f /dev/null \(arguments)", tmux]
        }
        addTeardownBlock {
            let kill = Process()
            kill.executableURL = URL(fileURLWithPath: tmux)
            kill.arguments = ["-L", socket, "kill-server"]
            kill.standardError = FileHandle.nullDevice
            try kill.run()
            kill.waitUntilExit()
        }
        // The program in the pane leaves the mouse alone, as agy does.
        let terminal = try terminal(mouse: true) { script, input in
            run("\(TmuxChain.head) new-session \"$1\"")
                + [script.replacingOccurrences(of: Self.takeMouse, with: ":").replacingOccurrences(of: "$1", with: input)]
        }
        for row in 1...3 { try click(terminal, row: row) }
        XCTAssertEqual(terminal.recorder.links, Self.expected)
    }

    /// Temple behind another window (the browser the last link opened) isn't
    /// told that ⌘ went down, only of the click.
    func testACommandClickNeedsNoWarningThatCommandIsHeld() throws {
        for captured in [false, true] {
            let terminal = try terminal(mouse: captured)
            let over = try point(terminal, row: 1)
            terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: over, []))
            terminal.view.mouseDown(with: mouse(.leftMouseDown, terminal, at: over, .command))
            terminal.view.mouseUp(with: mouse(.leftMouseUp, terminal, at: over, .command))
            settle()
            XCTAssertEqual(terminal.recorder.links, ["https://example.com/docs"], "captured: \(captured)")
        }
    }

    /// Everything that isn't a ⌘-click on a link is still the program's.
    func testOtherClicksStillReachTheProgram() throws {
        let terminal = try terminal(mouse: true)
        try click(terminal, row: 4)
        try click(terminal, row: 1, [])
        try wait("both clicks") { terminal.received().components(separatedBy: "\u{1B}[<0;").count == 5 }
        XCTAssertEqual(terminal.recorder.links, [])
        XCTAssertEqual(terminal.recorder.inputs, 4)
    }

    /// The ⇧ Temple adds to find a link under a program's mouse stays between
    /// Temple and libghostty: with ⌘ held, motion and scrolling reach the
    /// program as they do without a link there. (In a report, ⇧ adds 4 to
    /// the button: motion is 35, the wheel 64 or 65.)
    func testTheProgramNeverSeesTheShiftThatFindsLinks() throws {
        let terminal = try terminal(mouse: true)
        for row in 1...4 {
            let over = try point(terminal, row: row)
            terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: over, .command))
            terminal.view.flagsChanged(with: command(terminal, down: true))
            XCTAssertEqual(terminal.view.hoveredLink != nil, row < 4)
            let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0))
            wheel.flags = .maskCommand
            terminal.view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: wheel)))
            XCTAssertNil(terminal.view.hoveredLink, "the text there moves")
        }
        try wait("the wheel") { terminal.received().components(separatedBy: "[<6").count >= 5 }
        settle()
        let reports = terminal.received().components(separatedBy: "\u{1B}[<").dropFirst().map { $0.prefix { $0 != ";" } }
        XCTAssertEqual(Set(reports).subtracting(["35", "64", "65"]), [], "\(reports)")
        XCTAssertEqual(reports.filter { $0 == "35" }.count, 4, "one motion report a cell: \(reports)")
    }

    /// Once it is a drag it is no click, though it ends on the same link or
    /// where it began (where no program has the mouse, Ghostty's rule).
    func testDraggingAlongALinkOpensNothing() throws {
        for captured in [false, true] {
            let terminal = try terminal(mouse: captured)
            let start = try point(terminal, row: 2), along = NSPoint(x: start.x + 60, y: start.y)
            for end in [along, start] {
                terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: start, .command))
                terminal.view.mouseDown(with: mouse(.leftMouseDown, terminal, at: start, .command))
                terminal.view.mouseDragged(with: mouse(.leftMouseDragged, terminal, at: along, .command))
                if end != along { terminal.view.mouseDragged(with: mouse(.leftMouseDragged, terminal, at: end, .command)) }
                terminal.view.mouseUp(with: mouse(.leftMouseUp, terminal, at: end, .command))
                settle()
                if captured || end == along {
                    XCTAssertEqual(terminal.recorder.links, [], "captured: \(captured), back: \(end == start)")
                }
            }
        }
    }

    /// Nor does a release outside, which also ends the hover, however close:
    /// libghostty takes a point below the last row for one on it.
    func testLettingGoOutsideTheTerminalOpensNothing() throws {
        let terminal = try terminal(mouse: true)
        let over = NSPoint(x: try point(terminal, row: 1).x, y: 3), outside = NSPoint(x: over.x, y: -3)
        terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: over, .command))
        XCTAssertEqual(terminal.view.hoveredLink, "https://example.net/last")
        terminal.view.mouseDown(with: mouse(.leftMouseDown, terminal, at: over, .command))
        terminal.view.mouseUp(with: mouse(.leftMouseUp, terminal, at: outside, .command))
        settle()
        XCTAssertEqual(terminal.recorder.links, [])
        XCTAssertNil(terminal.view.hoveredLink)
        try click(terminal, row: 1)
        XCTAssertEqual(terminal.recorder.links.count, 1, "and the next click works")
    }

    /// A press that slides off the link is taken back, as on any button; a
    /// double-click opens once.
    func testSlidingOffTheLinkOpensNothingAndADoubleClickOpensOnce() throws {
        for captured in [false, true] {
            let terminal = try terminal(mouse: captured)
            try click(terminal, row: 1, releasedAtRow: 4)
            XCTAssertEqual(terminal.recorder.links, [], "captured: \(captured)")
        }
        let terminal = try terminal(mouse: true)
        try click(terminal, row: 1)
        try click(terminal, row: 1, clicks: 2)
        XCTAssertEqual(terminal.recorder.links, ["https://example.com/docs"])
    }

    /// A ⇧-drag selects over a program that has the mouse. The next ⌘-click
    /// opens its link instead of stretching that selection to it.
    func testASelectionOnScreenDoesNotStopALink() throws {
        let terminal = try terminal(mouse: true)
        try click(terminal, row: 4, .shift, releasedAtRow: 3)
        try click(terminal, row: 1)
        XCTAssertEqual(terminal.recorder.links, ["https://example.com/docs"])
    }

    /// A right-click selected the word under it, and so copied it (ADR-066).
    /// A program that has the mouse still gets the click.
    func testARightClickLeavesTheClipboardAlone() throws {
        for captured in [false, true] {
            let terminal = try terminal(mouse: captured)
            let pasteboard = GhosttySurfaceView.clipboard()
            pasteboard.clearContents()
            pasteboard.setString("mine", forType: .string)
            let over = try point(terminal, row: 4)
            terminal.view.mouseMoved(with: mouse(.mouseMoved, terminal, at: over, []))
            terminal.view.rightMouseDown(with: mouse(.rightMouseDown, terminal, at: over, []))
            terminal.view.rightMouseUp(with: mouse(.rightMouseUp, terminal, at: over, []))
            settle()
            XCTAssertEqual(pasteboard.string(forType: .string), "mine", "captured: \(captured)")
            XCTAssertFalse(ghostty_surface_has_selection(try XCTUnwrap(terminal.view.surface)))
            if captured { XCTAssertTrue(terminal.received().contains("\u{1B}[<2;"), "the program's click") }
        }
    }

    /// Pressing ⌘ with the pointer at rest shows the link, and letting go
    /// stops, however often: nothing else says a link can be clicked.
    func testHoldingCommandOverALinkShowsTheHand() throws {
        for captured in [false, true] {
            let terminal = try terminal(mouse: captured)
            let view = terminal.view, over = try point(terminal, row: 1)
            // The arrow over a program that takes clicks, as in Ghostty.
            let atRest: NSCursor = captured ? .arrow : .iBeam
            view.mouseMoved(with: mouse(.mouseMoved, terminal, at: over, []))
            XCTAssertNil(view.hoveredLink)
            XCTAssertTrue(view.cursor === atRest)
            for _ in 1...2 {
                view.flagsChanged(with: command(terminal, down: true))
                XCTAssertEqual(view.hoveredLink, "https://example.com/docs", "captured: \(captured)")
                XCTAssertTrue(view.cursor === NSCursor.pointingHand)
                view.flagsChanged(with: command(terminal, down: false))
                XCTAssertNil(view.hoveredLink, "captured: \(captured)")
                XCTAssertTrue(view.cursor === atRest)
            }
            // ⌥ pressed and let go while ⌘ stays down.
            view.flagsChanged(with: command(terminal, down: true))
            view.flagsChanged(with: key(terminal, 0x3A, [.command, .option]))
            XCTAssertNil(view.hoveredLink, "captured: \(captured)")
            view.flagsChanged(with: key(terminal, 0x3A, .command))
            if captured { XCTAssertNotNil(view.hoveredLink) }
            view.mouseMoved(with: mouse(.mouseMoved, terminal, at: NSPoint(x: over.x + 20, y: over.y), .command))
            XCTAssertNotNil(view.hoveredLink)
            view.mouseExited(with: exited(terminal))
            XCTAssertNil(view.hoveredLink, "nothing is hovered from outside")
        }
    }

    private func command(_ terminal: Terminal, down: Bool) -> NSEvent { key(terminal, 0x37, down ? .command : []) }

    private func key(_ terminal: Terminal, _ code: UInt16, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: 0,
                         windowNumber: terminal.window.windowNumber, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
    }

    private func exited(_ terminal: Terminal) -> NSEvent {
        NSEvent.enterExitEvent(with: .mouseExited, location: NSPoint(x: -5, y: -5), modifierFlags: .command, timestamp: 0,
                               windowNumber: terminal.window.windowNumber, context: nil, eventNumber: 0,
                               trackingNumber: 0, userData: nil)!
    }
}
