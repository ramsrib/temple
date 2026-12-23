import XCTest
import AppKit
import GhosttyKit
import TempleTerminalAPI
@testable import TempleTerminal

/// Every way input reaches the terminal reports itself (`surfaceDidReceiveInput`),
/// not only a plain Return: keypad Enter, a single key, ⌘V (Ghostty's paste
/// keybind), Esc, and text committed outside a key press (an IME commit, a
/// drop). The Return heuristic (`surfaceDidSubmitInput`) is untouched.
/// No surface is started: the report comes first. Sorts before `GhosttyRuntimeTests`,
/// whose last test shuts the runtime down.
@MainActor
final class GhosttyInputEvidenceTests: XCTestCase {
    private final class Recorder: TerminalSurfaceDelegate {
        var inputs = 0, submits = 0, suspends = 0
        func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState) {}
        func surface(_ surface: TerminalSurface, didUpdateTitle title: String) {}
        func surfaceDidRing(_ surface: TerminalSurface) {}
        func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String) {}
        func surfaceDidSubmitInput(_ surface: TerminalSurface) { submits += 1 }
        func surfaceDidReceiveInput(_ surface: TerminalSurface) { inputs += 1 }
        func surfaceDidReceiveSuspendKey(_ surface: TerminalSurface) { suspends += 1 }
    }

    private func key(_ code: UInt16, _ characters: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: code)!
    }

    func testEveryInputPathReportsItself() {
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Recorder()
        surface.delegate = recorder
        let view = try! XCTUnwrap(surface.view as? GhosttySurfaceView)
        view.keyDown(with: key(76, "\u{3}"))                 // keypad Enter
        XCTAssertEqual(recorder.inputs, 1); XCTAssertEqual(recorder.submits, 0, "not a plain Return")
        view.keyDown(with: key(16, "y"))                      // a single key answering a prompt
        view.keyDown(with: key(9, "v", .command))             // ⌘V: Ghostty's paste
        view.keyDown(with: key(53, "\u{1b}"))                 // Esc
        XCTAssertEqual(recorder.inputs, 4)
        view.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))  // IME commit / drop
        XCTAssertEqual(recorder.inputs, 5)
        view.keyDown(with: key(36, "\r"))                     // a plain Return is input too
        XCTAssertEqual(recorder.inputs, 6)
    }

    /// ⌃Z is reported (ADR-064) and nothing near it is: ⌘Z, a plain z,
    /// ⌃⌥Z, another ⌃ letter. ⌃⇧Z is: Claude Code suspends on it. A layout whose key is not "z" still types the
    /// control character.
    func testOnlyControlZIsTheSuspendKey() {
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Recorder()
        surface.delegate = recorder
        let view = try! XCTUnwrap(surface.view as? GhosttySurfaceView)
        view.keyDown(with: key(6, "z"))
        view.keyDown(with: key(6, "z", .command))
        view.keyDown(with: key(6, "z", [.control, .option]))
        view.keyDown(with: key(7, "x", .control))
        XCTAssertEqual(recorder.suspends, 0)
        view.keyDown(with: key(6, "z", .control))
        view.keyDown(with: key(6, "\u{1a}", .control))
        view.keyDown(with: key(6, "Z", [.control, .shift]))
        XCTAssertEqual(recorder.suspends, 3)
        XCTAssertEqual(recorder.inputs, 7, "⌃Z is input like any key")
    }

    private func mouse(_ type: NSEvent.EventType) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    /// Mouse input counts when the program has mouse reporting on (it
    /// reaches the pty: a click can answer a prompt), and a focus click, a
    /// selection drag or a move does not when it hasn't.
    func testMouseInputCountsOnlyWhenTheProgramCapturesIt() {
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Recorder()
        surface.delegate = recorder
        let view = try! XCTUnwrap(surface.view as? GhosttySurfaceView)
        var captured = false
        view.mouseReachesProgram = { captured }
        view.mouseDown(with: mouse(.leftMouseDown))       // a focus click
        view.mouseUp(with: mouse(.leftMouseUp))
        view.mouseDragged(with: mouse(.leftMouseDragged))  // a selection
        view.mouseMoved(with: mouse(.mouseMoved))
        XCTAssertEqual(recorder.inputs, 0, "Temple's own mouse handling is not input")
        captured = true
        view.mouseDown(with: mouse(.leftMouseDown))        // answering a prompt
        view.mouseUp(with: mouse(.leftMouseUp))
        view.rightMouseDown(with: mouse(.rightMouseDown))
        view.otherMouseUp(with: mouse(.otherMouseUp))
        view.mouseDragged(with: mouse(.leftMouseDragged))
        XCTAssertEqual(recorder.inputs, 5)
        view.mouseMoved(with: mouse(.mouseMoved))
        XCTAssertEqual(recorder.inputs, 5, "a move is not a click, a release, a drag or a scroll")
        let scroll = NSEvent(cgEvent: CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                              wheel1: -3, wheel2: 0, wheel3: 0)!)!
        view.scrollWheel(with: scroll)
        XCTAssertEqual(recorder.inputs, 6, "a scroll the program captures")
        captured = false
        view.scrollWheel(with: scroll)
        XCTAssertEqual(recorder.inputs, 6, "a scroll through Temple's own scrollback")
        XCTAssertEqual(recorder.submits, 0)
    }

    /// A middle-click with the mouse not captured pastes (libghostty asks
    /// for the clipboard): the click itself is not input, the paste is,
    /// at the one place every paste is handed over.
    func testAnUncapturedMiddleClickPasteIsInputWhereThePasteIsDelivered() {
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Recorder()
        surface.delegate = recorder
        let view = try! XCTUnwrap(surface.view as? GhosttySurfaceView)
        view.mouseReachesProgram = { false }
        view.otherMouseDown(with: mouse(.otherMouseDown))
        view.otherMouseUp(with: mouse(.otherMouseUp))
        XCTAssertEqual(recorder.inputs, 0, "the click itself reaches no program")
        // What libghostty's clipboard request then does (onReadClipboard).
        view.deliverClipboard("pasted prompt", state: nil, confirmed: false)
        XCTAssertEqual(recorder.inputs, 1)
        // A confirmed (unsafe) paste is delivered the same way.
        view.deliverClipboard("rm -rf x\n", state: nil, confirmed: true)
        XCTAssertEqual(recorder.inputs, 2)
    }

    /// libghostty titles a terminal with its pwd, byte for byte, when the
    /// program sets an empty title (tmux does, while the pane is untitled)
    /// or reports a pwd before any title: that is this Mac's launch folder
    /// (for a tab on a host, the home its ssh runs in). It reaches Temple as
    /// a stand-in title (activity, not display). Exactly the pwd's bytes:
    /// another trailing slash or another Unicode spelling is the program's.
    func testATitleThatIsExactlyThePwdIsAStandIn() {
        final class Titles: TerminalSurfaceDelegate {
            var shown: [String] = [], standIns: [String] = []
            func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState) {}
            func surface(_ surface: TerminalSurface, didUpdateTitle title: String) { shown.append(title) }
            func surface(_ surface: TerminalSurface, didUpdateStandInTitle title: String) { standIns.append(title) }
            func surfaceDidRing(_ surface: TerminalSurface) {}
            func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String) {}
        }
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let recorder = Titles()
        surface.delegate = recorder
        let view = try! XCTUnwrap(surface.view as? GhosttySurfaceView)
        let nfc = "/Users/caf\u{E9}", nfd = "/Users/cafe\u{301}"
        view.terminalPwd = nfc
        view.handleTitle(nfc)               // tmux's empty title, as libghostty reports it
        view.handleTitle(nfc + "/")         // another trailing slash: the program's
        view.handleTitle(nfd)               // another spelling (equal as Swift Strings): the program's
        view.handleTitle("Agent title")
        view.handlePwd("/Users/me/project") // OSC 7, then a title before any: the pwd
        view.handleTitle("/Users/me/project")
        view.handleTitle(nfc)               // no longer the pwd: the program's
        view.handlePwd("")
        view.handleTitle("/Users/me/project")
        XCTAssertEqual(recorder.standIns.map { Array($0.utf8) }, [Array(nfc.utf8), Array("/Users/me/project".utf8)])
        XCTAssertEqual(recorder.shown.map { Array($0.utf8) },
                       [nfc + "/", nfd, "Agent title", nfc, "/Users/me/project"].map { Array($0.utf8) })
        XCTAssertFalse(GhosttySurfaceView.isStandIn("x", pwd: nil))
    }
}

/// ⌘V's clipboard read happens inside the key press (libghostty's paste
/// keybind asks synchronously), so an image paste is told from a program's
/// own clipboard read (OSC 52), which never hands over a file.
@MainActor
final class GhosttyImagePasteTests: XCTestCase {
    func testCommandVOfAnImageHandsOverAFileFromInsideTheKeyPress() throws {
        let pasteboard = NSPasteboard(name: .init("temple-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let image = NSImage(size: NSSize(width: 2, height: 2))
        image.lockFocus(); NSColor.green.drawSwatch(in: NSRect(x: 0, y: 0, width: 2, height: 2)); image.unlockFocus()
        try XCTSkipUnless(pasteboard.setData(image.tiffRepresentation, forType: .tiff),
                          "Pasteboard service unavailable in this execution environment")
        GhosttySurfaceView.clipboard = { pasteboard }
        defer { GhosttySurfaceView.clipboard = { .general } }

        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        try surface.start(TerminalCommand(argv: ["/bin/cat"], cwd: "/"))
        defer { surface.terminate() }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")
        var handed: [URL]?
        view.onFiles = { files in handed = files; return nil }
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                   windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                   isARepeat: false, keyCode: 9)!
        view.keyDown(with: key)
        let deadline = Date().addingTimeInterval(2)
        while handed == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let files = try XCTUnwrap(handed, "⌘V of an image reached the handoff")
        XCTAssertEqual(files.map(\.lastPathComponent), ["image.png"])
        try? FileManager.default.removeItem(at: files[0].deletingLastPathComponent())
    }
}

/// Ghostty 1.4: the clipboard read API and the input-method fixes
/// Temple ported (ADR-051).
@MainActor
final class GhosttyClipboardAndCompositionTests: XCTestCase {
    func testOnlyThePersonsOwnPasteIsConfirmed() {
        XCTAssertTrue(GhosttyApp.confirmsRead(GHOSTTY_CLIPBOARD_REQUEST_PASTE))
        for request in [GHOSTTY_CLIPBOARD_REQUEST_OSC_52_READ, GHOSTTY_CLIPBOARD_REQUEST_OSC_52_WRITE,
                        GHOSTTY_CLIPBOARD_REQUEST_KITTY_READ, GHOSTTY_CLIPBOARD_REQUEST_KITTY_WRITE,
                        GHOSTTY_CLIPBOARD_REQUEST_LIST] {
            XCTAssertFalse(GhosttyApp.confirmsRead(request), "program read \(request.rawValue) is denied")
        }
    }

    func testALoneControlCharacterWhileComposingBelongsToTheInputMethod() {
        XCTAssertTrue(GhosttySurfaceView.suppressesComposingControl("\r", composing: true))
        XCTAssertTrue(GhosttySurfaceView.suppressesComposingControl("\u{1B}", composing: true))
        XCTAssertFalse(GhosttySurfaceView.suppressesComposingControl("\r", composing: false),
                       "Return outside composition is the agent's")
        XCTAssertFalse(GhosttySurfaceView.suppressesComposingControl("a", composing: true))
        XCTAssertFalse(GhosttySurfaceView.suppressesComposingControl("\r\n", composing: true))
        XCTAssertFalse(GhosttySurfaceView.suppressesComposingControl(nil, composing: true))
    }

    /// A program in the tab asks for the clipboard with OSC 52 and gets an
    /// empty answer; text typed afterwards still reaches it, so the channel the
    /// answer would have come back on works.
    func testAProgramCannotReadTheClipboard() throws {
        let secret = "temple-clipboard-secret-\(UUID().uuidString.prefix(8))"
        let pasteboard = NSPasteboard(name: .init("temple-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        try XCTSkipUnless(pasteboard.setString(secret, forType: .string),
                          "Pasteboard service unavailable in this execution environment")
        GhosttySurfaceView.clipboard = { pasteboard }
        defer { GhosttySurfaceView.clipboard = { .general } }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("temple-osc52-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("in").path
        let script = #"stty raw -echo; printf '\033]52;c;?\007'; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#

        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        try surface.start(TerminalCommand(argv: ["/bin/sh", "-c", script, "sh", out], cwd: "/"))
        defer { surface.terminate() }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")

        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        view.insertText("typed-after", replacementRange: NSRange(location: NSNotFound, length: 0))
        var received = ""
        let deadline = Date().addingTimeInterval(3)
        while !received.contains("typed-after"), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            received = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        }
        XCTAssertTrue(received.contains("typed-after"), "the program's input channel works: \(received.debugDescription)")
        // OSC 52 has no error reply, so a denied read is answered empty
        // (libghostty's `denyClipboardRequest`): the program isn't left waiting.
        XCTAssertTrue(received.hasPrefix("\u{1B}]52;c;\u{1B}\\"), "an empty answer: \(received.debugDescription)")
        XCTAssertFalse(received.contains(Data(secret.utf8).base64EncodedString()), "the clipboard did not leak")
    }

    /// The person's ⌘V of text still pastes through Ghostty 1.4's read API
    /// (asked for by MIME type, answered with the text's length).
    func testCommandVOfTextStillPastes() throws {
        let text = "temple-paste-\(UUID().uuidString.prefix(8)) é"
        let pasteboard = NSPasteboard(name: .init("temple-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        try XCTSkipUnless(pasteboard.setString(text, forType: .string),
                          "Pasteboard service unavailable in this execution environment")
        GhosttySurfaceView.clipboard = { pasteboard }
        defer { GhosttySurfaceView.clipboard = { .general } }

        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("temple-paste-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("in").path
        let script = #"stty raw -echo; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#

        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        try surface.start(TerminalCommand(argv: ["/bin/sh", "-c", script, "sh", out], cwd: "/"))
        defer { surface.terminate() }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")

        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                   windowNumber: 0, context: nil, characters: "v", charactersIgnoringModifiers: "v",
                                   isARepeat: false, keyCode: 9)!
        view.keyDown(with: key)
        var received = ""
        let deadline = Date().addingTimeInterval(3)
        while !received.contains(text), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            received = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        }
        XCTAssertTrue(received.contains(text), "the paste arrived whole: \(received.debugDescription)")
    }

    /// Runs `script` (its `$1` is a file collecting the program's input) in
    /// a surface with `clipboard` as the Mac clipboard, then `act`, and
    /// returns what the program read once `until` holds or 3s pass.
    private func programInput(script: String, clipboard: String?, act: (GhosttySurfaceView) -> Void,
                              until: (String) -> Bool) throws -> String {
        let pasteboard = NSPasteboard(name: .init("temple-test-\(UUID().uuidString)"))
        pasteboard.clearContents()
        if let clipboard {
            try XCTSkipUnless(pasteboard.setString(clipboard, forType: .string),
                              "Pasteboard service unavailable in this execution environment")
        }
        GhosttySurfaceView.clipboard = { pasteboard }
        defer { GhosttySurfaceView.clipboard = { .general } }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("temple-input-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let out = dir.appendingPathComponent("in").path
        let surface = GhosttyTerminalSurface(app: GhosttyApp.underTest, appearance: .default)
        let view = try XCTUnwrap(surface.view as? GhosttySurfaceView)
        try surface.start(TerminalCommand(argv: ["/bin/sh", "-c", script, "sh", out], cwd: "/"))
        defer { surface.terminate() }
        try XCTSkipIf(view.surface == nil, "no native surface in this environment")
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        act(view)
        var received = ""
        let deadline = Date().addingTimeInterval(3)
        while !until(received), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            received = (try? String(contentsOfFile: out, encoding: .utf8)) ?? ""
        }
        return received
    }

    /// With nothing on the clipboard, a program's OSC 52 read still gets
    /// its (empty) reply rather than none, which would leave it waiting.
    func testAReadOfAnEmptyClipboardIsStillAnswered() throws {
        let script = #"stty raw -echo; printf '\033]52;c;?\007'; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#
        let received = try programInput(script: script, clipboard: nil, act: { _ in }, until: { $0.contains("52;") })
        XCTAssertTrue(received.hasPrefix("\u{1B}]52;c;\u{1B}\\"), "an empty answer: \(received.debugDescription)")
    }

    /// Text an input method commits outside a key press arrives whole,
    /// even when it starts with a control character (dictation's new
    /// paragraph).
    func testDictatedTextStartingWithANewlineArrivesWhole() throws {
        let script = #"stty raw -echo; exec dd bs=1 count=65536 of="$1" 2>/dev/null"#
        let received = try programInput(
            script: script, clipboard: nil,
            act: { $0.insertText("\nsecond paragraph", replacementRange: NSRange(location: NSNotFound, length: 0)) },
            until: { $0.contains("second paragraph") })
        XCTAssertTrue(received.contains("second paragraph"), "the commit arrived: \(received.debugDescription)")
        XCTAssertFalse(received.contains("\u{1B}[200~"), "typed, not pasted")
    }

    func testTheTextMimeNamesAreLibghosttys() {
        for mime in ["text/plain", "text/plain;charset=utf-8", "UTF8_STRING", "TEXT", "STRING"] {
            XCTAssertTrue(GhosttySurfaceView.isTextMime(mime), mime)
        }
        XCTAssertFalse(GhosttySurfaceView.isTextMime("image/png"))
        XCTAssertFalse(GhosttySurfaceView.isTextMime("text/html"))
    }
}
