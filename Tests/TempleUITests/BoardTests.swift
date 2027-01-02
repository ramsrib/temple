import AppKit
import SwiftUI
import XCTest
@testable import TempleCore
@testable import TempleUI
import TempleTerminalAPI

/// The Board's rules (ADR-071), with no app behind them.
final class BoardStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let a = SessionKey(id: "a", host: .local), b = SessionKey(id: "b", host: .local)
    private func ago(_ days: Double) -> Date { now.addingTimeInterval(-days * 86400) }

    func testWhereASessionNobodyPlacedGoes() {
        let state = BoardState()
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(1), hasTab: true), now: now), BoardState.inProgress)
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(9), hasTab: true), now: now), BoardState.later)
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(9), hasTab: true, asks: true), now: now), BoardState.needsReply)
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(1), hasTab: true, asks: true), now: now), BoardState.inProgress, "still being worked on")
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(40), hasTab: true, marked: true, asks: true), now: now), BoardState.inProgress,
                       "one the person coloured doesn't go quiet")
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(1)), now: now), BoardState.done, "its tab is closed")
        XCTAssertNil(state.column(of: a, .init(lastUsed: ago(9)), now: now), "closed and unused for a week: not on the Board")
        var fewer = state
        fewer.deleteColumn(BoardState.needsReply)
        XCTAssertEqual(fewer.column(of: a, .init(lastUsed: ago(9), hasTab: true, asks: true), now: now), BoardState.later)
    }

    /// Closing a tab is being done with it, unless it was kept somewhere.
    func testAClosedSessionIsDoneUnlessItWasKept() {
        var state = BoardState()
        state.placements = [b: BoardState.blocked]
        state.closed(a, now: now); state.closed(b, now: now)
        XCTAssertEqual(state.placements, [a: BoardState.done, b: BoardState.blocked])
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(30)), now: now.addingTimeInterval(6 * 86400)), BoardState.done, "a week from its close")
        XCTAssertNil(state.column(of: a, .init(lastUsed: ago(30)), now: now.addingTimeInterval(8 * 86400)))
        state = BoardState()
        state.closed(a, from: BoardState.later, now: now)
        XCTAssertEqual(state.placements, [a: BoardState.later], "it had gone quiet, not finished")
    }

    /// Schedule, move, then rewrite: the move put back leaves the new words,
    /// and the time they no longer have.
    func testAMovePutBackLeavesTheWordsAndTheTimeAsTheyAre() {
        var before = BoardState()
        before.planned = [.init(id: "p", text: "Old", project: .init(host: .local, path: "/p"), agent: .claude,
                                column: BoardState.later, createdAt: now, sendsAt: now)]
        var moved = before
        moved.planned[0].column = BoardState.blocked
        var current = moved
        current.planned[0].text = "New"; current.planned[0].sendsAt = nil
        let back = before.restored(over: current, from: moved, started: [])
        XCTAssertEqual(back.planned[0].column, BoardState.later)
        XCTAssertEqual(back.planned[0].text, "New")
        XCTAssertNil(back.planned[0].sendsAt)
        var draft = before
        draft.planned[0].sendsAt = nil
        current = draft; current.planned[0].text = "New"
        XCTAssertNil(before.restored(over: current, from: draft, started: []).planned[0].sendsAt, "a time is for the words it was set for")
        current = draft; current.planned[0].project = .init(host: .local, path: "/other")
        XCTAssertNil(before.restored(over: current, from: draft, started: []).planned[0].sendsAt, "and for the project")
        XCTAssertNotNil(before.restored(over: draft, from: draft, started: []).planned[0].sendsAt)
    }

    func testAPlacedSessionStaysWhereItWasPut() {
        var state = BoardState()
        state.placements[a] = BoardState.blocked
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(40)), now: now), BoardState.blocked)
        state.placements[a] = "gone"
        XCTAssertEqual(state.column(of: a, .init(lastUsed: ago(1), hasTab: true), now: now), BoardState.inProgress, "its column was deleted")
        XCTAssertEqual(state.column(of: SessionKey(id: "a", host: HostID(rawValue: "box")), .init(lastUsed: ago(1), hasTab: true), now: now),
                       BoardState.inProgress, "the same id on another machine is another session")
    }

    func testWhatThePersonArchivedIsDoneForAWeek() {
        var state = BoardState()
        state.placements[a] = BoardState.blocked
        XCTAssertEqual(state.column(of: a, .init(archived: true, archivedAt: ago(1), lastUsed: ago(1)), now: now), BoardState.done)
        XCTAssertNil(state.column(of: a, .init(archived: true, archivedAt: ago(8), lastUsed: ago(8)), now: now))
        XCTAssertNil(state.column(of: a, .init(archived: true, lastUsed: ago(1)), now: now), "Temple archived it, not the person")
    }

    func testAnArrangedColumnKeepsItsOrderWithNewcomersOnTop() {
        let ids = (0..<4).map { BoardCardID.planned("\($0)") }
        let cards = ids.enumerated().map { (id: $1, date: ago(Double($0))) }
        XCTAssertEqual(BoardState.arranged(cards, order: []), ids, "newest first until it is arranged")
        XCTAssertEqual(BoardState.arranged(cards, order: [ids[3], ids[1]]), [ids[0], ids[2], ids[3], ids[1]])
    }

    func testReorderingIsNotPlacing() {
        var state = BoardState()
        state.place([.session(b)], in: BoardState.inProgress, at: .before(.session(a)), shown: [.session(a), .session(b)])
        XCTAssertEqual(state.columns[0].order, [.session(b), .session(a)])
        XCTAssertTrue(state.placements.isEmpty, "it still leaves when it goes unused")
        state.place([.session(b)], in: BoardState.blocked, at: .top, shown: [])
        XCTAssertEqual(state.placements, [b: BoardState.blocked])
        XCTAssertEqual(state.columns[0].order, [.session(a)], "and leaves the order it was in")
    }

    func testNewWorkTakesACardOutOfLaterNotBlocked() {
        var state = BoardState()
        state.placements = [a: BoardState.later, b: BoardState.blocked]
        state.workStarted(a); state.workStarted(b)
        XCTAssertEqual(state.placements, [b: BoardState.blocked])
    }

    func testDeletingAColumnKeepsItsCards() {
        var state = BoardState()
        let id = state.addColumn(named: "Review")
        XCTAssertEqual(state.columns.map(\.name), ["In Progress", "Needs Reply", "Blocked", "Later", "Review", "Done"])
        state.placements[a] = id
        state.planned = [.init(id: "p", text: "Later", project: .init(host: .local, path: "/p"), agent: .claude, column: id, createdAt: now)]
        state.deleteColumn(id)
        XCTAssertEqual(state.placements[a], BoardState.later)
        XCTAssertEqual(state.planned[0].column, BoardState.later)
        state.deleteColumn(BoardState.done)
        XCTAssertEqual(state.columns.count, 5, "Done cannot be deleted")
    }

    func testUndoDoesNotReopenColumnsOrBringBackAStartedCard() {
        var before = BoardState()
        before.planned = [.init(id: "p", text: "x", project: .init(host: .local, path: "/p"), agent: .claude,
                                column: BoardState.later, createdAt: now)]
        var current = before
        current.columns[0].collapsed = true
        current.groupsByProject = true
        let back = before.restored(over: current, from: BoardState(), started: ["p"])
        XCTAssertTrue(back.columns[0].collapsed)
        XCTAssertTrue(back.groupsByProject)
        XCTAssertTrue(back.planned.isEmpty)
    }

    func testTheSavedFormHasExactlyTheseKeysAndReadsBack() throws {
        var state = BoardState()
        state.placements[SessionKey(id: "a", host: HostID(rawValue: "box"))] = BoardState.done
        state.doneAt[SessionKey(id: "a", host: HostID(rawValue: "box"))] = now
        state.asking = [a]
        state.columns[0].order = [.planned("p"), .session(a), .tab(UUID())]
        state.columns[0].collapsed = true
        state.planned = [.init(id: "p", text: "x", project: .init(host: .local, path: "/p"), agent: .codex,
                               column: BoardState.later, createdAt: now, sendsAt: now)]
        state.planned[0].missedAt = now
        state.sent = [.init(key: b, message: state.planned[0])]
        state.foldedProjects = [.init(host: .local, path: "/p")]
        let text = try state.encoded()
        var keys: Set<String> = []
        func walk(_ value: Any) {
            if let object = value as? [String: Any] { keys.formUnion(object.keys); object.values.forEach(walk) }
            (value as? [Any])?.forEach(walk)
        }
        walk(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        XCTAssertEqual(keys, ["columns", "placements", "planned", "sends_new_messages", "groups_by_project", "hides_empty_columns", "folded_projects", "id", "name", "collapsed",
                              "shows_last_messages", "order", "session_id", "host", "planned_id", "column", "text", "directory",
                              "agent", "created_at", "sends_at", "missed_at", "sent", "message", "done_at", "asking"])
        XCTAssertTrue(text.contains("\"created_at\":\"2027-01-15T08:00:00Z\""), "an ISO-8601 time with its offset")
        var expected = state
        expected.columns[0].order.removeLast()   // a tab is of this run only
        XCTAssertEqual(try BoardState.decode(text), expected)
    }

    func testAnOlderOrShorterSavedFormStillReads() throws {
        let state = try BoardState.decode(#"{"columns":[{"id":"blocked","name":"Stuck"}],"planned":[{"id":"p","text":"x","directory":"/p","agent":"claude"}]}"#)
        XCTAssertEqual(state.columns.map(\.id), ["in_progress", "blocked", "later", "done"], "the columns cards need are put back")
        XCTAssertEqual(state.columns[1].name, "Stuck")
        XCTAssertEqual(state.planned.first?.column, BoardState.later)
        XCTAssertThrowsError(try BoardState.decode("[]"))
    }

    func testColumnsShareTheWidthBetweenTheirLimits() {
        let order = ["a", "b", "c", "d"]
        let wide = BoardLayout.frames(order, width: 1600)
        XCTAssertEqual(wide["d"]!.maxX, 1600 - BoardLayout.inset, accuracy: 4)
        XCTAssertEqual(BoardLayout.frames(order, width: 600)["a"]!.width, BoardLayout.narrowest)
        let fewer = BoardLayout.frames(["b", "d"], width: 1600)
        XCTAssertEqual(fewer["d"]!.maxX, 1600 - BoardLayout.inset, accuracy: 4, "the others take a hidden one's room")
    }

    /// A column is dragged among those shown; the hidden keep their places.
    func testAColumnDroppedAmongTheShownKeepsTheHiddenInPlace() {
        func index(_ order: [String], _ id: String = "d") -> Int { BoardDrag.index(of: .init(id: id, order: order), among: ["a", "b", "c", "d"]) }
        XCTAssertEqual(index(["d", "b"]), 1, "a and c are hidden: before b")
        XCTAssertEqual(index(["b", "d"]), 2)
        XCTAssertEqual(index(["a", "b", "d"]), 2)
        XCTAssertEqual(index(["b", "a", "d"], "a"), 1)
    }

    func testKeys() {
        func route(_ key: UInt16, _ flags: NSEvent.ModifierFlags = [], editing: Bool = false, writing: Bool = false,
                   message: Bool = false, control: Bool = false) -> BoardKeyCommand? {
            BoardKeys.route(keyCode: key, modifiers: flags, editing: editing, writing: writing, message: message, control: control)
        }
        func onControl(_ key: UInt16, _ flags: NSEvent.ModifierFlags = []) -> BoardKeyCommand? {
            route(key, flags, editing: true, writing: true, message: true, control: true)
        }
        XCTAssertEqual(route(48, editing: true, writing: true, message: true), .nextControl)
        XCTAssertEqual(onControl(48, .shift), .previousControl)
        XCTAssertNil(route(48, editing: true, writing: true), "a column's name has no controls")
        XCTAssertNil(route(124, editing: true, writing: true, message: true), "the text's own arrows")
        XCTAssertEqual(onControl(124, [.numericPad, .function]), .changeControl(1))
        XCTAssertEqual(onControl(126), .changeControl(-1))
        XCTAssertEqual(onControl(36), .pressControl)
        XCTAssertEqual(onControl(49), .pressControl)
        XCTAssertEqual(onControl(53), .leaveControl)
        XCTAssertEqual(onControl(36, .command), .submit)
        XCTAssertNil(onControl(0), "a letter is typed in the text")
        XCTAssertEqual(route(125, [.numericPad, .function]), .move(.down), "arrows carry these flags")
        XCTAssertEqual(route(36), .open)
        XCTAssertEqual(route(49), .peek)
        XCTAssertEqual(route(51, .command), .done)
        XCTAssertNil(route(51), "Delete alone does nothing")
        XCTAssertNil(route(36, .option))
        XCTAssertNil(route(125, .control))
        for key: UInt16 in [123, 36, 49, 53, 51] { XCTAssertNil(route(key, editing: true), "another field's own") }
        XCTAssertNil(route(51, .command, editing: true, writing: true), "⌘⌫ deletes the line being typed")
        XCTAssertEqual(route(53, editing: true, writing: true), .stopWriting)
        XCTAssertEqual(route(36, .command, editing: true, writing: true, message: true), .submit)
        XCTAssertEqual(route(36, editing: true, writing: true, message: true), .newLine)
        XCTAssertEqual(route(36, .shift, editing: true, writing: true, message: true), .newLine)
        XCTAssertNil(route(36, editing: true, writing: true), "Return finishes a column's name")
    }
}

/// The Board over a real model, a database in memory and fake terminals.
@MainActor
final class BoardModelTests: XCTestCase {
    private var app: AppModel!
    private var db: TempleDB!
    private var undo: UndoManager!
    private var defaults: UserDefaults!
    private var board: BoardModel { app.board }
    private let day: TimeInterval = 86400

    override func setUp() async throws {
        db = try TempleDB.inMemory()
        defaults = Fixture.uniqueDefaults()
        undo = UndoManager()
        undo.groupsByEvent = false
        app = makeApp()
    }

    override func tearDown() async throws { app = nil; db = nil }

    private func makeApp() -> AppModel {
        AppModel(surfaceFactory: FakeTerminalSurfaceFactory(), engines: [],
                 persistence: UserDefaultsTabPersistence(defaults: defaults), database: db,
                 settings: SettingsStore(defaults: defaults), hostRegistry: Fixture.hostsWithoutFolderEvidence())
    }

    private func join(_ id: String, project: String = "/p", daysAgo: Double = 1) {
        Fixture.join([Fixture.row(id, project: project, title: "Title \(id)",
                                  updated: Date().timeIntervalSince1970 - daysAgo * day)], to: db)
    }

    private func settle(_ message: String = "", _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition(), message)
    }

    private func undoable(_ change: () -> Void) {
        undo.beginUndoGrouping(); change(); undo.endUndoGrouping()
    }

    private func cards(_ column: String) -> [BoardCardID] {
        board.refresh()
        return board.snapshot.columns.first { $0.id == column }?.cards.map(\.id) ?? []
    }

    private func card(_ id: String) -> BoardCardID { .session(SessionKey(id: id, host: .local)) }
    private func key(_ id: String) -> SessionKey { SessionKey(id: id, host: .local) }

    /// The page open over these sessions.
    private func open(_ sessions: [(String, Double)], project: (String) -> String = { _ in "/p" }) async {
        for (id, days) in sessions { join(id, project: project(id), daysAgo: days) }
        await settle("rows arrive") { app.overlay.rows.count == sessions.count && app.sessions.count == sessions.count }
        openTabs()
        app.showBoard()
    }

    /// Every session has a tab, none running: what a relaunch leaves.
    private func openTabs() { app.sessions.forEach(app.openSessions.addInertTab) }
    /// Agents started here, not the tabs that were open.
    private var started: [SessionTab] { app.openSessions.tabs.filter { $0.kind == .session && $0.surface != nil } }

    private func fake(_ id: String) -> FakeTerminalSurface? {
        app.openSessions.openTab(for: key(id))?.surface as? FakeTerminalSurface
    }

    func testThePageIsOneTabAtTheFrontOfTheStrip() async {
        await open([("a", 1)])
        app.openSessions.openHistory()
        app.showBoard(); app.showBoard()
        XCTAssertEqual(app.openSessions.tabs.filter { $0.kind == .board }.count, 1)
        XCTAssertEqual(app.openSessions.visibleTabs.first?.kind, .board)
        XCTAssertEqual(app.openSessions.visibleTabs.last?.kind, .history)
    }

    func testMovingACardIsKeptAndUndone() async throws {
        await open([("a", 1), ("b", 2)])
        XCTAssertEqual(cards(BoardState.inProgress), [card("a"), card("b")])
        undoable { board.move([card("a")], to: BoardState.blocked, undoManager: undo) }
        XCTAssertEqual(cards(BoardState.blocked), [card("a")])
        let again = makeApp()
        XCTAssertEqual(again.board.state.placements, [key("a"): BoardState.blocked], "saved")
        undo.undo()
        XCTAssertEqual(cards(BoardState.inProgress), [card("a"), card("b")])
        undo.redo()
        XCTAssertEqual(cards(BoardState.blocked), [card("a")])
    }

    func testDoneClosesTheTabAndUndoPutsItBack() async throws {
        await open([("a", 1)])
        board.open(card("a"))
        XCTAssertNotNil(app.openSessions.openTab(for: key("a")))
        fake("a")?.simulateProgramStatus(.init(state: .idle))
        app.showBoard()
        undoable { board.move([card("a")], to: BoardState.done, undoManager: undo, confirmed: true) }
        await settle("closed") { app.openSessions.openTab(for: key("a")) == nil }
        XCTAssertFalse(app.overlay.isArchived(key("a")), "Done is not the archive")
        XCTAssertEqual(cards(BoardState.done), [card("a")])
        undo.undo()
        XCTAssertEqual(cards(BoardState.inProgress), [card("a")])
        let tab = try XCTUnwrap(app.openSessions.openTab(for: key("a")), "its tab is back")
        XCTAssertFalse(tab.hasLiveProcess, "without running anything")
    }

    func testAWorkingAgentIsAskedAboutBeforeDone() async {
        await open([("a", 1)])
        board.open(card("a"))
        fake("a")?.simulateSubmitInput()
        app.showBoard()
        board.move([card("a")], to: BoardState.done, undoManager: undo)
        XCTAssertEqual(board.question?.cards, [card("a")])
        XCTAssertFalse(app.overlay.isArchived(key("a")))
        XCTAssertNotNil(app.openSessions.openTab(for: key("a")))
        if let question = board.question { undoable { board.answerDone(question, undoManager: undo) } }
        await settle("stopped") { app.openSessions.openTab(for: key("a")) == nil }
        XCTAssertEqual(cards(BoardState.done), [card("a")])
        XCTAssertNil(board.question)
    }

    /// The row must not be archived while its agent is still ending, and an
    /// undo in that moment must win.
    func testUndoWhileTheAgentIsStillStopping() async {
        await open([("a", 1)])
        board.open(card("a"))
        fake("a")?.behavior = .slow(0.4)
        app.showBoard()
        undoable { board.move([card("a")], to: BoardState.done, undoManager: undo, confirmed: true) }
        XCTAssertFalse(app.overlay.isArchived(key("a")), "not from under its own tab")
        XCTAssertEqual(cards(BoardState.done), [card("a")], "but the card is where it was dropped")
        undo.undo()
        await settle("the tab comes back once the old one is gone") {
            app.openSessions.openTab(for: key("a")).map { !$0.hasLiveProcess } ?? false
        }
        XCTAssertFalse(app.overlay.isArchived(key("a")))
        XCTAssertEqual(cards(BoardState.inProgress), [card("a")])
    }

    func testMovingAnArchivedSessionOutOfDoneUnarchivesIt() async {
        await open([("a", 1)])
        for tab in started + app.openSessions.tabs.filter({ $0.kind == .session }) { app.openSessions.closeTab(tab.id) }
        app.overlay.setArchived(true, session: key("a"))
        await settle { app.overlay.isArchived(key("a")) }
        XCTAssertEqual(cards(BoardState.done), [card("a")], "archived by the person this week")
        undoable { board.move([card("a")], to: BoardState.blocked, undoManager: undo) }
        await settle { !app.overlay.isArchived(key("a")) }
        XCTAssertEqual(cards(BoardState.blocked), [card("a")])
        board.open(card("a"))
        fake("a")?.simulateSubmitInput()
        undo.undo()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(app.overlay.isArchived(key("a")), "opened since: never archived from under its agent")
        XCTAssertNotNil(app.openSessions.openTab(for: key("a")))
    }

    /// Closed from the tab strip: finished, unless it had gone quiet.
    func testClosingATabInTheStripMovesItsCardToDone() async {
        await open([("new", 1), ("old", 20)])
        XCTAssertEqual(cards(BoardState.later), [card("old")])
        for id in ["new", "old"] { app.openSessions.closeTab(app.openSessions.openTab(for: key(id))!.id) }
        XCTAssertEqual(cards(BoardState.done), [card("new")])
        XCTAssertEqual(cards(BoardState.later), [card("old")])
        board.open(card("new"))
        app.showBoard()
        XCTAssertEqual(cards(BoardState.done), [], "open again")
    }

    func testARepliesQuestionPutsAQuietSessionInNeedsReplyAlsoNextTime() async throws {
        XCTAssertTrue(BoardModel.asks("It is ready on a branch.\n\nDo you want me to open the pull request?"))
        XCTAssertTrue(BoardModel.asks("Two ways to do it. I need your call on which."))
        XCTAssertFalse(BoardModel.asks("Why did it fail?\nThe cache was old.\nI cleared it.\nFixed and merged."))
        XCTAssertFalse(BoardModel.asks("Read https://example.com/?page=2"))
        await open([("old", 20)])
        XCTAssertEqual(cards(BoardState.later), [card("old")])
        board.take([card("old"): .init(you: "Fix it", reply: "Done. Shall I merge?")])
        XCTAssertEqual(cards(BoardState.needsReply), [card("old")])
        XCTAssertEqual(makeApp().board.state.asking, [key("old")], "in its place at once when Temple next opens")
        board.take([card("old"): .init(you: "Yes", reply: "Merged.")])
        XCTAssertEqual(cards(BoardState.later), [card("old")])
    }

    /// A blocked agent and one that finished unseen are both "attention" to
    /// a tab; a card tells them apart, and quotes the question.
    func testACardSaysWhetherItsAgentAsksOrFinished() async {
        await open([("a", 1)])
        board.open(card("a"))
        let surface = fake("a")
        app.showBoard()
        func shown() -> BoardCard? { board.refresh(); return board.snapshot.card(card("a")) }
        surface?.simulateProgramStatus(.init(state: .working))
        XCTAssertEqual(shown()?.status, .working)
        surface?.simulateProgramStatus(.init(state: .blocked, kind: .permission, message: "Run it?"))
        XCTAssertEqual(shown()?.status, .needsYou)
        XCTAssertEqual(shown()?.question, "Run it?")
        surface?.simulateProgramStatus(.init(state: .working))
        surface?.simulateProgramStatus(.init(state: .done))
        XCTAssertEqual(shown()?.status, .finished)
        XCTAssertNil(shown()?.question)
        surface?.simulateExit(status: 1)
        XCTAssertEqual(shown()?.status, .exited)
    }

    func testClosingATabKeepsItsCard() async {
        await open([("old", 20), ("new", 1)])
        for id in ["old", "new"] { board.open(card(id)); fake(id)?.simulateProgramStatus(.init(state: .idle)) }
        app.showBoard()
        board.refresh()
        XCTAssertEqual(Set(app.openSessions.tabs.compactMap(\.sessionID)), ["old", "new"])
        let before = Set(board.snapshot.columns.flatMap(\.cards).map(\.id))
        undoable { board.closeTabs([key("old"), key("new")], undoManager: undo) }
        await settle { app.openSessions.tabs.allSatisfy { $0.kind == .board } }
        board.refresh()
        XCTAssertEqual(Set(board.snapshot.columns.flatMap(\.cards).map(\.id)), before)
        undo.undo()
        XCTAssertEqual(Set(app.openSessions.tabs.compactMap(\.sessionID)), ["old", "new"])
    }

    func testNewWorkTakesASessionOutOfLater() async {
        await open([("a", 1)])
        board.move([card("a")], to: BoardState.later, undoManager: nil)
        XCTAssertEqual(cards(BoardState.later), [card("a")])
        board.open(card("a"))
        app.showBoard()
        XCTAssertEqual(cards(BoardState.later), [card("a")], "looking at it is not working on it")
        fake("a")?.simulateSubmitInput()
        XCTAssertEqual(cards(BoardState.inProgress), [card("a")])
    }

    func testAWrittenCardStartsItsAgentWithItsText() async throws {
        await open([("a", 1)])
        board.compose(in: BoardState.blocked)
        XCTAssertEqual(board.composer?.project, Fixture.key("/p"))
        board.composer?.text = "  Write the restore drill \n"
        undoable { board.commitComposer(undoManager: undo) }
        guard let written = cards(BoardState.blocked).first, let id = written.planned else { return XCTFail("no card") }
        XCTAssertEqual(board.snapshot.card(written)?.title, "Write the restore drill")
        XCTAssertEqual(board.snapshot.card(written)?.status, .notStarted)
        XCTAssertEqual(started.count, 0, "nothing runs until it is started")

        board.open(written)
        XCTAssertEqual(board.composer?.editing, id, "a double-click edits it: there is no session to open")
        XCTAssertEqual(started.count, 0)
        board.composer = nil
        board.start(id)
        let tab = try XCTUnwrap(started.first)
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        XCTAssertTrue(String(describing: surface.startedCommand).contains("Write the restore drill"),
                      "\(String(describing: surface.startedCommand))")
        app.showBoard()
        await settle("the card became the session") { cards(BoardState.blocked) == [.session(tab.sessionKey!)] }
        XCTAssertTrue(board.state.planned.isEmpty)
        undo.undo()
        board.refresh()
        XCTAssertNil(board.snapshot.card(.planned(id)), "an undo doesn't bring back a card that was started")
    }

    /// Typed and started on the Board: the agent runs, the Board stays.
    func testAnAgentStartedHereLeavesTheBoardInFront() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        XCTAssertEqual(board.composer?.column, BoardState.inProgress)
        XCTAssertEqual(board.composer?.outcome, .draft, "a draft, until one has been sent")
        let front = app.openSessions.activeTab
        for text in ["First job", "Second job"] {
            board.compose(for: Fixture.key("/p"))
            board.composer?.outcome = .send
            board.commitComposer(undoManager: nil)
            XCTAssertNotNil(board.composer, "nothing is sent without a message")
            board.composer?.text = text
            board.commitComposer(undoManager: nil)
        }
        XCTAssertNil(board.composer)
        XCTAssertTrue(app.openSessions.activeTab === front, "no tab was opened in front of it")
        let tabs = started
        XCTAssertEqual(tabs.count, 2)
        for (tab, text) in zip(tabs, ["First job", "Second job"]) {
            let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface, "its agent runs")
            XCTAssertTrue(String(describing: surface.startedCommand).contains(text))
        }
        await settle("both are sessions in progress") {
            board.state.planned.isEmpty && Set(tabs.compactMap(\.sessionKey).map(BoardCardID.session)).isSubset(of: cards(BoardState.inProgress))
        }
        board.compose(for: Fixture.key("/p"))
        XCTAssertEqual(board.composer?.outcome, .send, "the button starts with what was done last")
        board.compose(in: BoardState.later)
        XCTAssertEqual(board.composer?.outcome, .draft, "Later is for what is not sent")
    }

    func testAScheduledMessageIsSentOnceAtItsTime() async throws {
        await open([("a", 1)])
        var now = Date()
        app.now = { now }
        func sessions() -> Int { started.count }
        let before = sessions()
        board.compose(for: Fixture.key("/p"))
        board.chooseSchedule()
        XCTAssertTrue(board.state.planned.isEmpty, "choosing does nothing by itself")
        board.composer?.outcome = .schedule(now.addingTimeInterval(600))
        board.composer?.text = "Check the nightly run"
        board.commitComposer(undoManager: nil)
        let card = try XCTUnwrap(cards(BoardState.inProgress).first { $0.planned != nil })
        XCTAssertEqual(board.snapshot.card(card)?.scheduled, true)
        XCTAssertFalse(board.state.sendsNewMessages, "scheduling one doesn't change what the button does")
        let saved = try BoardState.decode(board.state.encoded())
        XCTAssertEqual(saved.planned.first?.sendsAt?.timeIntervalSince(now) ?? 0, 600, accuracy: 1)

        board.sendDue()
        XCTAssertEqual(sessions(), before, "not before its time")
        now += 601
        board.sendDue()
        board.sendDue()
        XCTAssertEqual(sessions(), before + 1)
        await settle("it became the session") { board.state.planned.isEmpty }
    }

    /// Temple was closed at its time: said on the next run until answered,
    /// and never sent by itself. A few minutes late it still goes.
    func testAMissedMessageIsADraftAgainAndSaid() async throws {
        await open([("a", 1)])
        let due = Date().addingTimeInterval(3600)
        for text in ["Check the nightly run", "Tidy up"] {
            board.compose(for: Fixture.key("/p"))
            board.composer?.text = text
            board.commitComposer(.schedule(due), undoManager: nil)
        }
        app = makeApp()
        await settle("the next run") { app.sessions.count == 1 }
        app.now = { due.addingTimeInterval(660) }
        board.returnMissed()
        XCTAssertEqual(board.missed.map(\.text), ["Check the nightly run", "Tidy up"])
        XCTAssertTrue(board.state.planned.allSatisfy { $0.sendsAt == nil })
        board.sendDue()
        XCTAssertEqual(started.count, 0)
        XCTAssertEqual(makeApp().board.missed.count, 2, "a quit doesn't lose it")

        app.showBoard()
        board.toggleProject(Fixture.key("/p"))
        board.filter = [Fixture.key("/other")]
        board.showMissed()
        XCTAssertTrue(app.boardActive)
        XCTAssertTrue(board.missed.isEmpty)
        XCTAssertEqual(board.selection, Set(board.state.planned.map { .planned($0.id) }))
        XCTAssertTrue(board.filter.isEmpty)
        XCTAssertFalse(board.state.foldedProjects.contains(Fixture.key("/p")))
        XCTAssertEqual(board.snapshot.card(.planned(board.state.planned[0].id))?.brief, "Draft")
    }

    /// An agent that ends without taking its message (a login that ran out)
    /// must not take the only copy with it.
    func testAMessageItsAgentNeverTookIsADraftAgain() async throws {
        await open([("a", 1)])
        board.sentGrace = .milliseconds(50)
        func send(_ text: String) -> SessionTab? {
            board.compose(for: Fixture.key("/p"))
            board.composer?.text = text
            board.commitComposer(.send, undoManager: nil)
            return started.last
        }
        let lost = try XCTUnwrap(send("Lost one"))
        await settle("given to its agent") { board.refresh(); return board.state.sent.count == 1 && board.state.planned.isEmpty }
        XCTAssertEqual(makeApp().board.state.sent.first?.message.text, "Lost one", "and kept over a crash")
        (lost.surface as? FakeTerminalSurface)?.simulateExit(status: 1)
        await settle("a draft again") { board.state.planned.map(\.text) == ["Lost one"] }
        XCTAssertTrue(board.state.sent.isEmpty)
        XCTAssertNil(board.state.planned[0].sendsAt)

        board.deleteCards(board.state.planned.map(\.id), undoManager: nil)
        let taken = try XCTUnwrap(send("Taken one")), id = try XCTUnwrap(taken.sessionKey).id
        await settle { board.refresh(); return board.state.sent.count == 1 }
        // The file is there before the message is in it.
        let said = Heard()
        app.history.readConversation = { _, _, _ in said.read }
        _ = try db.join(sessionID: id, via: .created, agent: .claude, locator: TranscriptLocator(host: .local, path: "/t/\(id).jsonl"))
        try await Task.sleep(for: .milliseconds(200))
        board.refresh()
        XCTAssertEqual(board.state.sent.map(\.message.text), ["Taken one"], "a file alone doesn't say it arrived")
        said.read = .init(events: [.init(kind: .message, text: "Taken one", position: 0)], start: 0, end: 1)
        await settle("its transcript has it") { board.refresh(); return board.state.sent.isEmpty }
        (taken.surface as? FakeTerminalSurface)?.simulateExit(status: 1)
        try await Task.sleep(for: .milliseconds(150))
        board.refresh()
        XCTAssertTrue(board.state.planned.isEmpty)
    }

    private final class Heard: @unchecked Sendable { var read: ConversationRead? = .init(events: [], start: 0, end: 0) }

    /// Its transcript is there and can't be read (its host is away): the text
    /// is kept, and nobody is told it wasn't sent.
    func testAMessageWhoseTranscriptCannotBeReadIsNotCalledUnsent() async throws {
        await open([("a", 1)])
        board.sentGrace = .milliseconds(20)
        let heard = Heard()
        heard.read = nil
        app.history.readConversation = { _, _, _ in heard.read }
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Hello"
        board.commitComposer(.send, undoManager: nil)
        let tab = try XCTUnwrap(started.last), id = try XCTUnwrap(tab.sessionKey).id
        await settle { board.refresh(); return board.state.sent.count == 1 }
        _ = try db.join(sessionID: id, via: .created, agent: .claude, locator: TranscriptLocator(host: .local, path: "/t/\(id).jsonl"))
        (tab.surface as? FakeTerminalSurface)?.simulateExit(status: 1)
        try await Task.sleep(for: .milliseconds(300))
        board.refresh()
        XCTAssertEqual(board.state.sent.count, 1)
        XCTAssertTrue(board.state.planned.isEmpty)
        heard.read = .init(events: [], start: 0, end: 0)
        await settle("read, and it isn't there") { board.refresh(); return board.state.planned.map(\.text) == ["Hello"] }
    }

    /// Codex says which session it is a moment after it starts. One that ends
    /// before that must not keep the message hidden.
    func testAnAgentThatEndsWithoutASessionGivesTheMessageBack() async throws {
        await open([("a", 1)])
        board.sentGrace = .milliseconds(50)
        board.compose(for: Fixture.key("/p"))
        board.composer?.agent = .codex
        board.composer?.text = "Hello"
        board.commitComposer(.schedule(app.now().addingTimeInterval(-1)), undoManager: nil)
        board.sendDue()
        let tab = try XCTUnwrap(started.last)
        XCTAssertNil(tab.sessionKey)
        (tab.surface as? FakeTerminalSurface)?.simulateExit(status: 1)
        await settle("said") { board.refresh(); return board.missed.map(\.text) == ["Hello"] }
        XCTAssertNil(tab.launchPrompt)
    }

    /// ⌘Z right after Send: until the agent has the words, its card is the
    /// only place they are.
    func testUndoRightAfterSendKeepsTheMessage() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Hello"; board.composer?.agent = .codex
        undoable { board.commitComposer(.send, undoManager: undo) }
        XCTAssertNil(started.last?.sessionKey)
        undo.undo()
        XCTAssertEqual(board.state.planned.map(\.text), ["Hello"])
    }

    func testUndoAndRedoOfANewMessageKeepWhatWasWrittenSince() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "First"
        undoable { board.commitComposer(.schedule(app.now().addingTimeInterval(3600)), undoManager: undo) }
        board.edit(try XCTUnwrap(board.state.planned.first?.id))
        board.composer?.text = "Second"
        board.stopWriting()
        undo.undo(); undo.redo()
        XCTAssertEqual(board.state.planned.map(\.text), ["Second"])
        XCTAssertNil(board.state.planned.first?.sendsAt)
    }

    /// Looking at one project, a message is for that project, also when
    /// nothing can start there now: it stays a draft, with no time.
    func testAMessageNeverGoesToAnotherProjectUnasked() async throws {
        await open([("a", 1)])
        let far = ProjectKey(host: HostID(rawValue: "gone"), path: "/far"), before = started.count
        board.compose(in: BoardState.inProgress, project: far)
        XCTAssertEqual(board.composer?.project, far)
        board.composer?.text = "Hello"
        board.commitComposer(.schedule(app.now().addingTimeInterval(3600)), undoManager: nil)
        board.edit(try XCTUnwrap(board.state.planned.first?.id))
        board.commitComposer(.send, undoManager: nil)
        XCTAssertEqual(started.count, before)
        XCTAssertEqual(board.state.planned.map(\.project), [far])
        XCTAssertNil(board.state.planned.first?.sendsAt)
    }

    func testAnEmptiedScheduledMessageDoesNotGo() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(3600)), undoManager: nil)
        board.edit(try XCTUnwrap(board.state.planned.first?.id))
        board.composer?.text = ""
        board.stopWriting()
        XCTAssertEqual(board.state.planned.map(\.text), ["Later"])
        XCTAssertNil(board.state.planned.first?.sendsAt)
    }

    func testAMessageWithNoProjectIsKept() async throws {
        app.showBoard()
        board.compose(in: BoardState.blocked)
        XCTAssertNil(board.composer?.project)
        board.composer?.text = "Half a thought"
        board.toggleCollapsed(BoardState.blocked)
        XCTAssertEqual(board.state.planned.map(\.text), ["Half a thought"])
    }

    /// The answer covers the agents the question named and no others.
    func testDoneAsksAgainAboutAnAgentGivenWorkMeanwhile() async throws {
        await open([("a", 1), ("b", 1)])
        for id in ["a", "b"] { board.open(card(id)); fake(id)?.simulateProgramStatus(.init(state: .idle)) }
        fake("a")?.simulateProgramStatus(.init(state: .working))
        app.showBoard()
        board.move([card("a"), card("b")], to: BoardState.done, undoManager: nil)
        let question = try XCTUnwrap(board.question)
        XCTAssertEqual(question.named, [key("a")])
        fake("b")?.simulateProgramStatus(.init(state: .working))
        board.answerDone(question, undoManager: nil)
        XCTAssertEqual(board.question?.named, [key("a"), key("b")])
        XCTAssertNotNil(app.openSessions.openTab(for: key("b")))
    }

    /// A quit or crash right after a send leaves nothing on disk to send again.
    func testAMessageSentEarlyLosesItsTimeBeforeItsAgentRuns() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(3600)), undoManager: nil)
        board.start(try XCTUnwrap(board.state.planned.first?.id))
        let saved = makeApp().board.state
        XCTAssertTrue((saved.planned + saved.sent.map(\.message)).allSatisfy { $0.sendsAt == nil })
        XCTAssertTrue(board.missed.isEmpty)
    }

    /// Esc on a scheduled message: as it was, it keeps its time; changed, it
    /// may be half written and must not go by itself.
    func testEscOnAScheduledMessageKeepsItsTimeOnlyUnchanged() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(3600)), undoManager: nil)
        let id = try XCTUnwrap(board.state.planned.first?.id)
        board.edit(id)
        board.stopWriting()
        XCTAssertNotNil(board.state.planned.first?.sendsAt)
        board.edit(id)
        board.composer?.text = "Later, and also"
        board.stopWriting()
        XCTAssertEqual(board.state.planned.map(\.text), ["Later, and also"])
        XCTAssertNil(board.state.planned.first?.sendsAt)
    }

    func testUndoPutsBackOnlyWhatItChanged() async throws {
        await open([("a", 1)])
        board.addColumn()
        undoable { board.finishRenaming("Review", undoManager: undo) }
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Written since"
        board.stopWriting()
        undo.undo()
        XCTAssertFalse(board.state.columns.contains { $0.name == "Review" })
        XCTAssertEqual(board.state.planned.map(\.text), ["Written since"])
        undo.redo()
        XCTAssertTrue(board.state.columns.contains { $0.name == "Review" })
        XCTAssertEqual(board.state.planned.map(\.text), ["Written since"])
    }

    /// The timer stops with the last schedule: an undo that brings one back
    /// starts it again.
    func testAScheduleBroughtBackByUndoStillGoes() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(0.4)), undoManager: nil)
        let id = try XCTUnwrap(board.state.planned.first?.id)
        undoable { board.removeSchedule(id, undoManager: undo) }
        undo.undo()
        await settle("sent by the timer") { !started.isEmpty }
    }

    func testRedoAsksBeforeItStopsNewWork() async throws {
        await open([("a", 1)])
        board.open(card("a"))
        fake("a")?.simulateProgramStatus(.init(state: .idle))
        app.showBoard()
        undoable { board.move([card("a")], to: BoardState.done, undoManager: undo, confirmed: true) }
        await settle { app.openSessions.openTab(for: key("a")) == nil }
        undo.undo()
        await settle { app.openSessions.openTab(for: key("a")) != nil }
        board.open(card("a"))
        fake("a")?.simulateSubmitInput()
        undo.redo()
        XCTAssertEqual(board.question?.cards, [card("a")])
        XCTAssertEqual(app.openSessions.openTab(for: key("a"))?.hasLiveProcess, true)
        XCTAssertFalse(app.overlay.isArchived(key("a")))
    }

    /// What the person did to the session since is theirs: Undo of a move to
    /// Done puts back the card and the tab.
    func testUndoOfDoneLeavesThePinAndTheArchiveAlone() async throws {
        await open([("a", 1)])
        app.overlay.togglePin(key("a"))
        await settle { app.overlay.isPinned(key("a")) }
        undoable { board.move([card("a")], to: BoardState.done, undoManager: undo) }
        await settle { app.openSessions.openTab(for: key("a")) == nil }
        app.overlay.togglePin(key("a"))
        await settle { !app.overlay.isPinned(key("a")) }
        undo.undo()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(app.overlay.isPinned(key("a")))
        XCTAssertEqual(cards(BoardState.inProgress), [card("a")])
    }

    func testRedoOfACloseLeavesAWorkingTabsCardWhereItIs() async throws {
        await open([("a", 1)])
        board.move([card("a")], to: BoardState.later, undoManager: nil)
        board.move([card("a")], to: BoardState.inProgress, undoManager: nil)
        XCTAssertEqual(board.state.placements, [key("a"): BoardState.inProgress])
        undoable { board.closeTabs([key("a")], undoManager: undo) }
        XCTAssertEqual(cards(BoardState.done), [card("a")])
        undo.undo()
        board.open(card("a"))
        fake("a")?.simulateProgramStatus(.init(state: .working))
        app.showBoard()
        undo.redo()
        XCTAssertNotNil(app.openSessions.openTab(for: key("a")))
        XCTAssertEqual(board.state.placements, [key("a"): BoardState.inProgress])
    }

    /// Cut off from its host, an agent may be working there: closing several
    /// tabs at once leaves it out.
    func testATabCutOffFromItsHostIsNotClosedWithOthers() async throws {
        await open([("a", 1), ("b", 1)])
        for id in ["a", "b"] { app.openSessions.addInertTab(for: try XCTUnwrap(app.sessions.first { $0.sessionID == id })) }
        var away = RemoteTabState(phase: .disconnected)
        away.handle = "h"
        app.openSessions.openTab(for: key("a"))?.remote = away
        XCTAssertEqual(board.closableTabs([card("a"), card("b")]), [key("b")])
        board.closeTabs([key("a")], undoManager: nil)
        XCTAssertEqual(app.openSessions.pendingRemoteCloseTabID, app.openSessions.openTab(for: key("a"))?.id, "alone, it asks")
    }

    func testHidingAColumnKeepsTheMessageBeingWritten() async throws {
        await open([("a", 1)])
        board.compose(in: BoardState.blocked)
        board.composer?.text = "Half a thought"
        board.toggleCollapsed(BoardState.blocked)
        XCTAssertNil(board.composer)
        XCTAssertEqual(board.state.planned.map(\.text), ["Half a thought"])
    }

    /// Sent at its time and its agent never ran: said like any missed one.
    func testAScheduledMessageThatCouldNotGoIsSaid() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(-1)), undoManager: nil)
        board.sentGrace = .milliseconds(50)
        board.sendDue()
        XCTAssertTrue(board.missed.isEmpty, "not while it is on its way")
        let tab = try XCTUnwrap(started.last)
        await settle { board.refresh(); return board.state.sent.count == 1 }
        (tab.surface as? FakeTerminalSurface)?.simulateExit(status: 1)
        await settle("said") { board.missed.map(\.text) == ["Later"] }
        board.sendDue()
        XCTAssertNil(board.state.planned.first?.sendsAt, "and not sent again by itself")
    }

    func testAMessageBackToADraftIsNotSent() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Later"
        board.commitComposer(.schedule(app.now().addingTimeInterval(-1)), undoManager: nil)
        let id = try XCTUnwrap(board.state.planned.first?.id)
        board.edit(id)
        board.sendDue()
        XCTAssertEqual(board.state.planned.count, 1, "not while it is being rewritten")
        board.composer?.outcome = .draft
        board.commitComposer(undoManager: nil)
        board.sendDue()
        XCTAssertNil(board.state.planned.first?.sendsAt)
        XCTAssertEqual(board.snapshot.card(.planned(id))?.brief, "Draft")
    }

    func testWhatWasBeingWrittenIsKeptWhenAnotherBoxOpens() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Half written"
        board.compose(in: BoardState.later)
        XCTAssertEqual(board.state.planned.map(\.text), ["Half written"])
        XCTAssertEqual(board.composer?.text, "")
        board.edit(try XCTUnwrap(board.state.planned.first?.id))
        XCTAssertEqual(board.state.planned.count, 1, "an empty box leaves nothing")
    }

    /// The card stays where its box was: at the end from the +, on top from
    /// a column's heading.
    func testANewCardIsWhereItWasWritten() async {
        await open([("a", 1)])
        for (text, atTop) in [("Last", false), ("First", true)] {
            board.compose(in: BoardState.inProgress, atTop: atTop)
            board.composer?.text = text
            board.commitComposer(undoManager: nil)
        }
        XCTAssertEqual(cards(BoardState.inProgress).map { board.snapshot.card($0)?.title }.first, "First")
        XCTAssertEqual(cards(BoardState.inProgress).map { board.snapshot.card($0)?.title }.last, "Last")
        XCTAssertEqual(cards(BoardState.inProgress)[1], card("a"))
    }

    func testEscKeepsWhatWasWritten() async throws {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        XCTAssertFalse(board.composerNamesProject, "its project's block already says so")
        board.composer?.text = "Half a thought"
        board.composer?.expanded = true
        board.stopWriting()
        XCTAssertEqual(board.composer?.text, "Half a thought")
        XCTAssertEqual(board.composer?.expanded, false)
        board.composer?.outcome = .send
        board.stopWriting()
        XCTAssertNil(board.composer)
        XCTAssertEqual(board.state.planned.map(\.text), ["Half a thought"], "Esc again keeps it as a draft")
        let id = try XCTUnwrap(board.state.planned.first?.id)
        board.edit(id)
        board.composer?.text = "A whole thought"
        board.composer?.outcome = .send
        board.stopWriting()
        XCTAssertEqual(board.state.planned.map(\.text), ["A whole thought"])
        XCTAssertEqual(started.count, 0, "Esc never sends")
        board.compose(for: Fixture.key("/p"))
        board.stopWriting()
        XCTAssertEqual(board.state.planned.count, 1, "an empty box leaves nothing")
    }

    func testDraftsAndWhatIsStillBeingWrittenSurviveAQuit() async throws {
        await open([("a", 1)])
        let later = Date().addingTimeInterval(86_400)
        for (text, outcome) in [("A draft", BoardModel.Outcome.draft), ("For tomorrow", .schedule(later))] {
            board.compose(for: Fixture.key("/p"))
            board.composer?.text = text
            board.composer?.outcome = outcome
            board.commitComposer(undoManager: nil)
        }
        XCTAssertEqual(makeApp().board.state.planned.map(\.text), ["A draft", "For tomorrow"], "saved at once, not at quit")
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Line one\nline two"
        board.composer?.outcome = .send
        await withCheckedContinuation { done in app.drainForQuit { done.resume() } }
        app.now = { later.addingTimeInterval(60) }
        board.sendDue()
        let again = makeApp().board.state.planned
        XCTAssertEqual(again.map(\.text), ["A draft", "For tomorrow", "Line one\nline two"])
        XCTAssertNil(again[0].sendsAt)
        XCTAssertEqual(try XCTUnwrap(again[1].sendsAt).timeIntervalSince(later), 0, accuracy: 1)
        XCTAssertNil(again[2].sendsAt, "a quit never sends or schedules")
        XCTAssertEqual(started.count, 0)
    }

    func testANarrowTimeStillHasItsDay() {
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 9))!
        let time = now.formatted(date: .omitted, time: .shortened)
        XCTAssertEqual(BoardModel.shortWhen(now, now: now), "Today, \(time)")
        XCTAssertEqual(BoardModel.shortWhen(now.addingTimeInterval(86_400), now: now), "Tomorrow, \(time)")
        let own = now.addingTimeInterval(2 * 86_400)
        XCTAssertEqual(BoardModel.shortWhen(own, now: now), "\(own.formatted(.dateTime.month(.abbreviated).day())), \(time)")
    }

    /// In the narrowest column, grouped or not.
    func testSettingATimeNeverChangesTheBoxsHeight() async throws {
        await open([("a", 1)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }
        let far = Calendar.current.date(from: DateComponents(year: 2027, month: 8, day: 28, hour: 12, minute: 30))!
        for _ in 0..<2 {
            board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
            var heights: [CGFloat] = []
            for outcome in [BoardModel.Outcome.draft, .send, .schedule(Date().addingTimeInterval(60)), .schedule(far), .draft] {
                board.composer?.outcome = outcome
                // Until it has stood still: a box just opened is still being laid out.
                var last: CGFloat?, still = 0
                for _ in 0..<60 where still < 5 {
                    try await Task.sleep(for: .milliseconds(40))
                    let now = board.geometry.frame(.composer)?.height
                    still = now != nil && now == last ? still + 1 : 0
                    last = now
                }
                heights.append(try XCTUnwrap(last))
            }
            XCTAssertEqual(Set(heights).count, 1, "\(heights)")
            board.composer = nil
            board.toggleGrouping()
        }
    }

    func testADiscardedMessageCanComeBack() async {
        await open([("a", 1)])
        board.compose(for: Fixture.key("/p"))
        board.composer?.text = "Not this"
        undoable { board.discardWriting(undoManager: undo) }
        XCTAssertNil(board.composer)
        XCTAssertTrue(board.state.planned.isEmpty)
        XCTAssertEqual(board.notice?.offersUndo, true)
        undo.undo()
        XCTAssertEqual(board.state.planned.map(\.text), ["Not this"])
    }

    func testADoneCardMustHaveBeenStarted() async {
        await open([("a", 1)])
        board.compose(in: BoardState.later)
        board.composer?.text = "Later"
        board.commitComposer(undoManager: nil)
        let written = cards(BoardState.later)
        board.move(written, to: BoardState.done, undoManager: nil)
        XCTAssertEqual(cards(BoardState.later), written)
        XCTAssertNotNil(board.notice)
    }

    func testGroupingFollowsProjectsAndAProjectFoldsInEveryColumn() async {
        join("a", project: "/p/one"); join("b", project: "/p/two", daysAgo: 2); join("c", project: "/p/one", daysAgo: 2.5)
        await settle { app.sessions.count == 3 }
        openTabs()
        app.showBoard()
        XCTAssertTrue(board.snapshot.grouped, "the Board starts grouped by project")
        func groups() -> [BoardSnapshot.Group] { board.snapshot.columns.first { $0.id == BoardState.inProgress }?.groups ?? [] }
        XCTAssertEqual(groups().map(\.project), app.visibleRowProjects.map(\.key), "the sidebar's order")
        XCTAssertEqual(groups().first { $0.project == Fixture.key("/p/one") }?.cards.map(\.id), [card("a"), card("c")])
        board.move([card("c")], to: BoardState.blocked, undoManager: nil)
        board.toggleProject(Fixture.key("/p/one"))
        XCTAssertEqual(board.snapshot.columns.first { $0.id == BoardState.blocked }?.shown, [], "in every column at once")
        let column = board.snapshot.columns.first { $0.id == BoardState.inProgress }
        XCTAssertEqual(column?.shown.map(\.id), [card("b")])
        XCTAssertEqual(column?.count, 2, "folded, not gone")
        board.foldOthers(than: Fixture.key("/p/one"))
        XCTAssertEqual(board.state.foldedProjects, [Fixture.key("/p/two")])
        board.toggleAllProjects(like: Fixture.key("/p/one"))
        XCTAssertEqual(board.state.foldedProjects.count, 2)
        board.compose(in: BoardState.later, project: Fixture.key("/p/one"))
        XCTAssertEqual(board.state.foldedProjects, [Fixture.key("/p/two")], "a card is not written inside a collapsed project")
        board.toggleCollapsed(BoardState.inProgress)
        XCTAssertTrue(makeApp().board.state.groupsByProject)
        XCTAssertEqual(board.snapshot.columns.first { $0.id == BoardState.inProgress }?.count, 2)
    }

    func testColumnsAreHiddenAndShown() async {
        await open([("a", 1)])
        board.showColumn(BoardState.inProgress, false)
        board.showColumn(BoardState.blocked, false)
        board.showColumn(BoardState.blocked, false)
        XCTAssertEqual(board.snapshot.columns.filter(\.collapsed).map(\.id), [BoardState.inProgress, BoardState.blocked])
        XCTAssertEqual(cards(BoardState.inProgress), [card("a")], "hidden with its cards")
        board.showAllColumns()
        XCTAssertFalse(board.snapshot.columns.contains(where: \.collapsed))
    }

    /// Projects are in the sidebar's order, and none moves under the pointer.
    func testProjectsKeepTheSidebarsOrderAndHoldStillUnderThePointer() async {
        await open([("a", 1), ("b", 2), ("c", 2.5)], project: { "/p/\($0)" })
        let keys = ["a", "b", "c"].map { Fixture.key("/p/\($0)") }
        XCTAssertEqual(board.snapshot.projects, keys)
        board.pointerInside = true
        join("c2", project: "/p/c", daysAgo: 0)
        join("d", project: "/p/d", daysAgo: 0)
        await settle("the new sessions arrive") { board.snapshot.projects.count == 4 && app.sessions.count == 5 }
        XCTAssertEqual(board.snapshot.projects.filter(keys.contains), keys)
        board.pointerInside = false
        XCTAssertEqual(board.snapshot.projects, app.sidebarProjectOrder)
        XCTAssertNotEqual(board.snapshot.projects.filter(keys.contains), keys)
        app.setSidebarSort(.name)
        board.refresh()
        XCTAssertEqual(board.snapshot.projects, keys + [Fixture.key("/p/d")], "a sort the person chose holds here too")
    }

    func testTheFilterHidesOtherProjectsAndLeavesTheirOrder() async {
        join("a", project: "/p/one"); join("b", project: "/p/two", daysAgo: 2); join("c", project: "/p/one", daysAgo: 2.5)
        await settle { app.sessions.count == 3 }
        openTabs()
        app.showBoard()
        board.toggleFilter(Fixture.key("/p/one"), adding: false)
        XCTAssertEqual(cards(BoardState.inProgress), [card("a"), card("c")])
        board.move([card("c")], to: BoardState.inProgress, at: .before(card("a")), undoManager: nil)
        board.toggleFilter(Fixture.key("/p/two"), adding: true)
        XCTAssertEqual(board.filter.count, 2)
        board.toggleFilter(Fixture.key("/p/one"), adding: false)
        XCTAssertEqual(board.filter, [Fixture.key("/p/one")], "a plain click shows it alone")
        board.toggleFilter(Fixture.key("/p/one"), adding: false)
        XCTAssertTrue(board.filter.isEmpty, "and again, all of them")
        XCTAssertEqual(cards(BoardState.inProgress), [card("c"), card("a"), card("b")])
    }

    func testAnotherProjectChosenWhileWritingKeepsADraft() async {
        join("a", project: "/p/one"); join("b", project: "/p/two", daysAgo: 2)
        await settle { app.sessions.count == 2 }
        openTabs()
        app.showBoard()
        let one = Fixture.key("/p/one"), two = Fixture.key("/p/two")
        board.compose(for: one)
        board.composer?.text = "Half a thought"
        board.composer?.outcome = .send
        board.toggleFilter(one, adding: false)
        board.toggleFilter(two, adding: true)
        board.filter = []
        XCTAssertEqual(board.composer?.text, "Half a thought", "its project still shows")
        XCTAssertTrue(board.state.planned.isEmpty)
        board.toggleFilter(two, adding: false)
        XCTAssertNil(board.composer)
        XCTAssertEqual(board.state.planned.map(\.text), ["Half a thought"])
        XCTAssertEqual(board.state.planned.map(\.project), [one])
        XCTAssertEqual(board.notice?.text, "Draft saved in one")
        XCTAssertEqual(cards(BoardState.inProgress), [card("b")], "only the project clicked")
        XCTAssertEqual(started.count, 0)
        let said = board.notice?.serial
        board.compose(for: two)
        board.toggleFilter(one, adding: false)
        XCTAssertNil(board.composer)
        XCTAssertEqual(board.notice?.serial, said, "an empty box leaves nothing to say")
    }

    func testAMessageIsDoneByKeyboardAlone() async throws {
        await open([("a", 1)])
        undo.beginUndoGrouping()
        defer { undo.endUndoGrouping() }
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
        board.composer?.outcome = .draft
        func press(_ command: BoardKeyCommand) { BoardKeys.perform(command, on: board, undoManager: undo) }
        let agents = board.agents(for: Fixture.key("/p")), first = try XCTUnwrap(board.composer?.agent)
        press(.nextControl)
        XCTAssertEqual(board.composer?.control, .agent)
        press(.changeControl(1))
        XCTAssertEqual(board.composer?.agent, agents[(agents.firstIndex(of: first)! + 1) % agents.count])
        press(.changeControl(-1))
        XCTAssertEqual(board.composer?.agent, first)
        press(.nextControl)
        XCTAssertEqual(board.composer?.control, .action, "no project to choose, and no time yet")
        press(.changeControl(-1))
        guard case .schedule? = board.composer?.outcome else { return XCTFail("round to Schedule") }
        press(.previousControl)
        XCTAssertEqual(board.composer?.control, .time)
        press(.pressControl)
        XCTAssertTrue(board.panelOpen)
        func time() -> Date? { if case .schedule(let date)? = board.composer?.outcome { date } else { nil } }
        let start = try XCTUnwrap(time()), calendar = Calendar.current
        func calendarKey(_ code: UInt16, _ flags: NSEvent.ModifierFlags = []) { BoardKeys.calendar(keyCode: code, modifiers: flags).map(press) }
        calendarKey(125, [.numericPad, .function]); calendarKey(124)
        XCTAssertEqual(time(), calendar.date(byAdding: .day, value: 8, to: start))
        calendarKey(48); calendarKey(125)
        XCTAssertEqual(time(), calendar.date(byAdding: .day, value: 8, to: start)?.addingTimeInterval(1800))
        calendarKey(36)
        XCTAssertFalse(board.panelOpen)
        press(.nextControl); press(.changeControl(1))
        XCTAssertEqual(board.composer?.outcome, .draft)
        press(.pressControl)
        XCTAssertNotNil(board.composer, "nothing is done without a message")
        press(.nextControl)
        XCTAssertNil(board.composer?.control, "round to the text")
        press(.previousControl)
        board.composer?.text = "Do it"
        press(.pressControl)
        XCTAssertNil(board.composer)
        XCTAssertEqual(board.state.planned.map(\.text), ["Do it"])
    }

    /// In a real field: choosing another agent leaves ⇥ where it is, and a
    /// letter goes into the text and takes the keyboard back there.
    func testTypingComesBackToTheText() async throws {
        await open([("a", 1)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
        func field(_ view: NSView) -> NSTextField? { (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(field).first }
        await settle("the box") { window.contentView.flatMap(field) != nil }
        window.makeFirstResponder(window.contentView.flatMap(field))
        try await Task.sleep(for: .milliseconds(300))
        let text = try XCTUnwrap(window.firstResponder as? NSTextView)
        board.moveControl(by: 1); board.changeControl(by: 1)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(board.composer?.control, .agent)
        text.insertText("x", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle("back in the text") { board.composer?.control == nil && board.composer?.text == "x" }
    }

    func testTheCalendarNeverMovesIntoThePast() {
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 14, minute: 10))!
        func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date { calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))! }
        XCTAssertEqual(BoardModel.moved(at(29, 9), days: 1, now: now), at(30, 9))
        XCTAssertEqual(BoardModel.moved(at(29, 9), days: -1, now: now), at(28, 14, 30), "9 is over today")
        XCTAssertEqual(BoardModel.moved(at(29, 9), days: -7, now: now), at(29, 9))
        XCTAssertEqual(BoardModel.moved(at(28, 14, 30), halfHours: -1, now: now), at(28, 14, 30))
        XCTAssertEqual(BoardModel.moved(at(28, 14, 30), halfHours: 1, now: now), at(28, 15))
    }

    /// The box is a text area: room for three lines before a word is typed,
    /// and the same size until a fourth.
    func testTheMessageBoxKeepsItsSizeForThreeLines() async throws {
        await open([("a", 1)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        // Writing ends before the window goes: closed under the keyboard, it
        // leaves SwiftUI's next text field, in another window, without ⌘Z.
        defer { window.makeFirstResponder(nil); window.close() }
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
        var heights: [CGFloat] = []
        for text in ["", "One", "One\nTwo", "One\nTwo\nThree", "One\nTwo\nThree\nFour"] {
            board.composer?.text = text
            try await Task.sleep(for: .milliseconds(200))
            heights.append(try XCTUnwrap(board.geometry.frame(.composer)).height)
        }
        XCTAssertEqual(Set(heights.prefix(4)).count, 1, "\(heights)")
        XCTAssertGreaterThan(heights[4], heights[3], "\(heights)")
        XCTAssertGreaterThan(heights[0], 100, "\(heights)")
    }

    /// Written on the Board, then on to a page with a search field, in the one
    /// window Temple has: ⌘Z there still reaches the window's own steps.
    func testUndoStillReachesTheWindowAfterWritingOnTheBoard() async throws {
        final class Place: ObservableObject { @Published var onBoard = true; @Published var text = "" }
        struct Pages: View {
            @ObservedObject var place: Place
            let board: BoardModel
            var body: some View {
                if place.onBoard { BoardView(board: board) } else { TextField("Search", text: $place.text).frame(width: 300) }
            }
        }
        await open([("a", 1)])
        let place = Place()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Pages(place: place, board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.makeFirstResponder(nil); window.undoManager?.removeAllActions(); window.close() }
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
        await settle("the box has the keyboard") { window.firstResponder is NSTextView }
        (window.firstResponder as? NSTextView)?.insertText("Hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        await settle("typed") { board.composer?.text == "Hello" }
        place.onBoard = false
        func field(in view: NSView) -> NSTextField? {
            (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(field(in:)).first
        }
        await settle("the other page") { window.contentView.flatMap(field(in:)) != nil }
        let search = try XCTUnwrap(window.contentView.flatMap(field(in:)))
        XCTAssertTrue(window.makeFirstResponder(search))
        (window.firstResponder as? NSTextView)?.insertText("deploy", replacementRange: NSRange(location: NSNotFound, length: 0))
        final class Step: NSObject { var undone = false }
        let step = Step()
        try XCTUnwrap(window.undoManager).registerUndo(withTarget: step) { $0.undone = true }
        FieldEditorUndo.forget(in: window)
        XCTAssertTrue(NSApplication.shared.sendAction(Selector(("undo:")), to: window, from: nil))
        XCTAssertTrue(step.undone)
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "deploy", "and the text stays")
    }

    /// The columns' places are what a drag, a scroll and a reveal go by.
    func testTheColumnsAreStillKnownAfterChangingLayout() async throws {
        await open([("a", 1)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }
        for turn in 0..<4 {
            try await Task.sleep(for: .milliseconds(150))
            await settle("columns, turn \(turn)") {
                board.geometry.scrollView(.columns) != nil && board.geometry.frame(.column(BoardState.blocked)) != nil
                    && board.geometry.frame(.card(card("a"))) != nil
            }
            board.toggleGrouping()
        }
    }

    /// Esc and ⌘Return go by the field that has the keyboard. A flag the
    /// fields kept was cleared by the one closing after the next had opened.
    func testAFieldOpenedOverAnotherHasItsKeys() async throws {
        await open([("a", 1)])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }
        func keys(_ what: String) async {
            try? await Task.sleep(for: .milliseconds(150))
            await settle(what) { (window.firstResponder as? NSTextView).map(board.geometry.holds) == true }
        }
        board.compose(for: Fixture.key("/p"))
        await keys("a message")
        board.addColumn()
        await keys("a column over a message")
        board.stopWriting()
        XCTAssertNil(board.renaming)
        XCTAssertNotNil(board.composer, "Esc closes one thing")
        board.compose(in: BoardState.later, project: Fixture.key("/p"))
        await keys("a message over a message")
        board.composer = nil
        // Renaming one, then adding another: the first field, on its way
        // out, neither closes nor names the second.
        board.renaming = .init(column: BoardState.blocked, isNew: false)
        await keys("a column's name")
        board.addColumn()
        await keys("a new column after it")
        XCTAssertEqual(board.renaming?.isNew, true)
        XCTAssertEqual(board.state.columns.count, 5)
        board.stopWriting()
        board.addColumn()
        board.escape()
        XCTAssertNil(board.renaming, "and Esc closes it without the keyboard too")
        XCTAssertEqual(board.state.columns.count, 5)
    }

    func testColumnsFillThePageButNeverGoBelowAReadableWidth() {
        let two = BoardLayout.frames(["a", "b"], width: 1200)
        XCTAssertGreaterThan(two["a"]!.width, 340)
        XCTAssertEqual(two["b"]!.maxX, 1200 - BoardLayout.inset, accuracy: 0.5, "the page is filled")
        for count in 4...8 {
            let ids = (0..<count).map(String.init), frames = BoardLayout.frames(ids, width: 1200)
            XCTAssertTrue(ids.allSatisfy { frames[$0]!.width == 340 }, "\(count) columns scroll, they don't shrink")
        }
    }

    func testColumnsAreAddedNamedMovedAndDeletedWithUndo() async {
        await open([("a", 1)])
        board.addColumn()
        XCTAssertEqual(board.state.columns.count, 5, "nothing is added until it has a name")
        undoable { board.finishRenaming("Review", undoManager: undo) }
        let id = board.state.columns[4].id
        undoable { board.move([card("a")], to: id, undoManager: undo) }
        undoable { board.moveColumn(id, to: 0, undoManager: undo) }
        XCTAssertEqual(board.snapshot.columns.first?.name, "Review")
        undoable { board.deleteColumn(id, undoManager: undo) }
        XCTAssertEqual(cards(BoardState.later), [card("a")])
        undo.undo()
        XCTAssertEqual(cards(id), [card("a")])
    }

    func testSelectionByKeyAndClick() async {
        await open([("a", 1), ("b", 2), ("c", 2.5)])
        board.moveSelection(.down) { _, _ in nil }
        XCTAssertEqual(board.selection, [card("a")])
        board.moveSelection(.down) { _, _ in nil }
        XCTAssertEqual(board.selection, [card("b")])
        board.select(card("c"), .shift)
        XCTAssertEqual(board.selectedInOrder, [card("b"), card("c")])
        XCTAssertEqual(board.targets(of: card("a")), [card("a")], "a right-click elsewhere is about that card")
        board.escape()
        XCTAssertTrue(board.selection.isEmpty)
        XCTAssertTrue(app.boardActive, "Esc never leaves the page")
    }

    func testComingBackSelectsTheCardYouCameFrom() async {
        await open([("a", 1), ("b", 2)])
        board.open(card("b"))
        board.clearSelection()
        app.showBoard()
        XCTAssertEqual(board.selection, [card("b")])
        XCTAssertEqual(board.reveal?.card, card("b"))
    }

    func testThePageComesBackAfterARelaunch() async {
        await open([("a", 1)])
        await settle { app.uiState.string(UIStateStore.Key.boardTab) == nil }   // not before start()
        app.start()
        app.showBoard()
        await settle { app.uiState.string(UIStateStore.Key.boardTab) == "active" }
        let again = makeApp()
        again.start()
        XCTAssertTrue(again.boardActive)
        again.openSessions.closeTab(again.openSessions.boardTab!.id)
        await settle { again.uiState.string(UIStateStore.Key.boardTab) == nil }
    }

    func testAnUnreadableBoardIsKeptAside() async throws {
        app.uiState.write("{broken", BoardModel.key)
        let again = makeApp()
        XCTAssertEqual(again.board.state, BoardState())
        XCTAssertEqual(again.uiState.string(BoardModel.key + "_unreadable"), "{broken")
    }

    func testTheCardInHandOpensASpaceInItsOwnGroup() {
        let one = Fixture.key("/one"), two = Fixture.key("/two")
        func make(_ id: String, _ project: ProjectKey) -> BoardCard {
            BoardCard(id: .planned(id), title: id, agent: .claude, project: project, status: .idle, hasTab: true, color: nil, age: "", brief: "", question: nil)
        }
        let column = BoardSnapshot.Column(id: "c", name: "C", collapsed: false, showsLastMessages: false,
                                          groups: [.init(project: two, folded: false, cards: [make("x", two)])])
        let hand = BoardDrag.Cards(ids: [.planned("a")], lead: make("a", one), size: CGSize(width: 200, height: 80))
        let sections = BoardSection.sections(of: column, grouped: true, projects: [one, two], hand: hand,
                                             target: .init(column: "c", before: nil))
        XCTAssertEqual(sections.map(\.project), [one, two], "its project's own place, in the projects' order")
        XCTAssertEqual(sections[0].items, [.gap(80)])
        XCTAssertEqual(BoardDrag.candidates(in: column, for: hand, grouped: true), [])
    }

    /// The page lays out in a real window without growing it, in both looks.
    func testThePageDrawsInAWindow() async {
        await open([("a", 1), ("b", 2)])
        board.toggleCollapsed(BoardState.blocked)
        let host = NSHostingView(rootView: BoardView(board: board))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        await settle("cards are placed") { board.geometry.frame(.card(card("a"))) != nil }
        let a = board.geometry.frame(.card(card("a")))!, b = board.geometry.frame(.card(card("b")))!
        XCTAssertLessThan(a.maxY, b.minY)
        XCTAssertEqual(host.frame.size, CGSize(width: 1000, height: 600))
        XCTAssertNil(board.geometry.frame(.column(BoardState.blocked)), "a hidden column takes no room")
        XCTAssertEqual(board.geometry.nearest(card("b"), [card("a")]), card("a"))
        window.close()
    }

    /// A drag, as real mouse events through the application: the press on the
    /// card, the moves the monitor follows, the release; and Esc.
    func testDraggingACardToAnotherColumn() async throws {
        await open([("a", 1), ("b", 2), ("c", 2.5)])
        let host = NSHostingView(rootView: BoardView(board: board))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        // On screen to AppKit, off every display to anyone looking.
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000))
        window.orderBack(nil)
        let undo = try XCTUnwrap(window.undoManager)
        host.layoutSubtreeIfNeeded()
        await settle("cards are placed") { board.geometry.frame(.card(card("b"))) != nil }
        let bare = board.geometry.frame(.card(card("b")))!.height
        board.lastMessages[card("b")] = .init(you: "Do it", reply: "It runs one worker per partition now, and finishes in 48 minutes instead of six hours, with the same rows.", branch: "parallel")
        await settle("it says more") { (board.geometry.frame(.card(card("b")))?.height ?? 0) > bare + 20 }
        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            // The page's coordinates count from its top left corner.
            let inWindow = board.geometry.root!.convert(point, to: nil)
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        let start = board.geometry.frame(.card(card("b")))!
        let from = CGPoint(x: start.midX, y: start.midY)
        let waiting = board.geometry.frame(.column(BoardState.blocked))!
        let to = CGPoint(x: waiting.midX, y: waiting.minY + 120)

        // Esc puts it back.
        send(.leftMouseDown, from)
        send(.leftMouseDragged, CGPoint(x: from.x + 20, y: from.y))
        XCTAssertEqual(board.drag.cards?.ids, [card("b")])
        BoardKeys.perform(.escape, on: board, undoManager: undo)
        XCTAssertNil(board.drag.cards)
        XCTAssertEqual(cards(BoardState.inProgress), [card("a"), card("b"), card("c")])

        // The cards slide back: c is still over b's place for a moment.
        await settle("each is back in its place") {
            board.geometry.frame(.card(card("b"))) == start && (board.geometry.frame(.card(card("c")))?.minY ?? 0) > start.maxY
        }
        try? await Task.sleep(for: .milliseconds(250))
        send(.leftMouseDown, from)
        send(.leftMouseDragged, CGPoint(x: from.x + 20, y: from.y))
        followDrag(send, to)
        XCTAssertEqual(board.drag.target, .init(column: BoardState.blocked, before: nil))
        let hand = try XCTUnwrap(board.drag.cards)
        XCTAssertEqual(hand.size.height, start.height)
        XCTAssertEqual(NSHostingView(rootView: GhostCard(ghost: board.drag.ghost, cards: hand, grouped: true)).fittingSize.height,
                       start.height, accuracy: 1, "in hand it is the size it was, and the size of the space for it")
        if let directory = ProcessInfo.processInfo.environment["BOARD_TEST_SHOTS"] {
            try? await Task.sleep(for: .milliseconds(300))
            let image = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: image)
            try image.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: directory + "/drag.png"))
        }
        followDrag(send, to, end: true)
        await settle("dropped") { !board.drag.active }
        XCTAssertEqual(cards(BoardState.blocked), [card("b")])
        undo.undo()
        XCTAssertEqual(cards(BoardState.inProgress), [card("a"), card("b"), card("c")])
    }

    /// Grouped by project: a click on a project's bar folds it in every column,
    /// also when its top is scrolled away, and a card dragged across lands in
    /// its own project.
    func testAProjectsBarFoldsItAndItsCardsCrossColumns() async throws {
        await open((0..<8).map { ("a\($0)", 1) } + [("z", 2)], project: { $0 == "z" ? "/p/two" : "/p/one" })
        let host = NSHostingView(rootView: BoardView(board: board))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000))
        window.orderBack(nil)
        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: board.geometry.root!.convert(point, to: nil), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }
        let one = Fixture.key("/p/one")
        let first = try XCTUnwrap(cards(BoardState.inProgress).first)
        await settle("panels are placed") { board.geometry.frame(.project(one)) != nil && board.geometry.frame(.card(first)) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.projects))
        let top = scroll.convert(scroll.bounds, to: board.geometry.root!).minY

        let start = try XCTUnwrap(board.geometry.frame(.card(first)))
        let waiting = try XCTUnwrap(board.geometry.frame(.column(BoardState.blocked)))
        send(.leftMouseDown, CGPoint(x: start.midX, y: start.midY))
        send(.leftMouseDragged, CGPoint(x: start.midX + 20, y: start.midY))
        followDrag(send, CGPoint(x: waiting.midX, y: start.midY), end: true)
        await settle("dropped") { !board.drag.active }
        XCTAssertEqual(cards(BoardState.blocked), [first])
        XCTAssertEqual(board.snapshot.card(first)?.project, one)

        scroll.contentView.scroll(to: CGPoint(x: 0, y: 150))
        scroll.reflectScrolledClipView(scroll.contentView)
        try? await Task.sleep(for: .milliseconds(200))
        let bar = CGPoint(x: 300, y: top + 20)
        send(.leftMouseDown, bar)
        send(.leftMouseUp, bar)
        XCTAssertEqual(board.state.foldedProjects, [one])
        await settle("its bar is where it was clicked") {
            board.geometry.frame(.project(one)).map { abs($0.minY - top) < 1 && $0.height < 60 } ?? false
        }
    }

    private func followDrag(_ send: (NSEvent.EventType, CGPoint) -> Void, _ point: CGPoint, end: Bool = false) {
        send(.leftMouseDragged, point)
        if end { send(.leftMouseUp, point) }
    }

    /// Project summaries are precomputed in the snapshot so horizontal scroll
    /// never rescans every card in every project bar.
    func testProjectSummariesMatchCardsOfProject() async throws {
        await open([("a", 1), ("b", 2), ("c", 1)], project: { $0 == "c" ? "/p/two" : "/p/one" })
        board.open(card("a"))
        board.open(card("b"))
        app.showBoard()
        try XCTUnwrap(fake("a")).simulateProgramStatus(.init(state: .working))
        try XCTUnwrap(fake("b")).simulateBell()
        board.refresh()
        let one = Fixture.key("/p/one"), two = Fixture.key("/p/two")
        XCTAssertEqual(board.snapshot.projectSummaries[one],
                       .init(count: 2, needsYou: 1, finished: 0, working: 1))
        XCTAssertEqual(board.snapshot.projectSummaries[two],
                       .init(count: 1, needsYou: 0, finished: 0, working: 0))
    }

    /// ProjectScope fits as many chips as available width allows without
    /// building 13 ViewThatFits variants.
    func testProjectScopeFittingCount() {
        let projects = (0..<15).map { Fixture.key("/p/project-\($0)") }
        XCTAssertEqual(ProjectScope.fittingCount(projects: projects, standouts: [:], filter: [], availableWidth: 4000), 12)
        let narrow = ProjectScope.fittingCount(projects: projects, standouts: [:], filter: [], availableWidth: 320)
        XCTAssertGreaterThan(narrow, 0)
        XCTAssertLessThan(narrow, 5)
        XCTAssertEqual(ProjectScope.fittingCount(projects: projects, standouts: [:], filter: [], availableWidth: 80), 0)
    }

    /// A tab that was used earlier in this run and then went quiet (>3 days)
    /// while the Board was hidden must still file to Later (not Done) when
    /// closed, even though `closeTab` touches recency on close.
    func testClosingATabThatWentQuietWhileBoardWasHiddenKeepsItInLater() async throws {
        var clock = Date()
        app.now = { clock }
        app.openSessions.touchHandler = { [weak self] key, at in
            self?.app.overlay.touch(key, at: at ?? clock)
        }
        await open([("q", 1)])
        // Open and use the tab so `closeTab` will call `touchHandler`.
        board.open(card("q"))
        XCTAssertFalse(board.shown)
        try XCTUnwrap(fake("q")).simulateSubmitInput()
        // Four days pass with the Board hidden; the open tab is now quiet.
        clock = clock.addingTimeInterval(4 * day)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: key("q")))
        app.openSessions.closeTab(tab.id)
        await settle("tab closed") { app.openSessions.openTab(for: key("q")) == nil }
        app.showBoard()
        XCTAssertEqual(cards(BoardState.later), [card("q")], "quiet tab closed while hidden stays in Later")
        XCTAssertTrue(cards(BoardState.done).isEmpty)
    }

    /// In combined mode with a long scrolled column, clicking + in the heading
    /// still mounts and reveals the composer visibly inside the viewport.
    func testCombinedModeComposerMountsWhenColumnIsScrolledDown() async throws {
        await open((0..<25).map { ("c\($0)", Double($0) * 0.05) })
        if board.snapshot.grouped { board.toggleGrouping() }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.makeFirstResponder(nil); window.close() }
        await settle("list mounted") { board.geometry.scrollView(.list(BoardState.inProgress)) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.list(BoardState.inProgress)))
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 1200))
        scroll.reflectScrolledClipView(scroll.contentView)
        try? await Task.sleep(for: .milliseconds(100))

        board.compose(in: BoardState.inProgress, atTop: true)
        await settle("composer mounted and visible") {
            guard let frame = board.geometry.frame(.composer), let root = board.geometry.root else { return false }
            let viewport = scroll.convert(scroll.bounds, to: root)
            return viewport.intersects(frame)
        }
    }

    /// Opening the Board from a session in an off-screen project still mounts
    /// and reveals that card visibly even when the Board returns with a saved
    /// scroll offset at the top.
    func testOpeningBoardRevealsOffscreenCardInLazyGroupedList() async throws {
        await open((0..<12).map { ("p\($0)", Double($0) * 0.05) }, project: { "/p/\($0)" })
        // First visit: mount, record a saved scroll offset at y = 20, then leave.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }
        await settle("projects scroll mounted") { board.geometry.scrollView(.projects) != nil }
        let initialScroll = try XCTUnwrap(board.geometry.scrollView(.projects))
        initialScroll.contentView.scroll(to: CGPoint(x: 0, y: 20))
        initialScroll.reflectScrolledClipView(initialScroll.contentView)
        try? await Task.sleep(for: .milliseconds(80))

        // Unmount Board, open the last project's session, then return to Board.
        window.contentView = NSView()
        board.open(card("p11"))
        app.showBoard()
        window.contentView = NSHostingView(rootView: BoardView(board: board))

        await settle("off-screen card mounted, acknowledged, and inside viewport") {
            guard board.revealed == board.reveal?.serial,
                  let frame = board.geometry.frame(.card(card("p11"))),
                  let scroll = board.geometry.scrollView(.projects),
                  let root = board.geometry.root else { return false }
            return scroll.convert(scroll.bounds, to: root).intersects(frame)
        }

        // Reverse direction: with the saved offset now at the bottom (p11),
        // leave Board, open the top project (p0), and return.
        window.contentView = NSView()
        board.open(card("p0"))
        app.showBoard()
        window.contentView = NSHostingView(rootView: BoardView(board: board))

        await settle("top card stays revealed after bottom saved scroll restore") {
            guard board.revealed == board.reveal?.serial,
                  let frame = board.geometry.frame(.card(card("p0"))),
                  let scroll = board.geometry.scrollView(.projects),
                  let root = board.geometry.root else { return false }
            return scroll.convert(scroll.bounds, to: root).intersects(frame)
        }
    }

    /// Horizontal scrolling pins each visible ProjectBar's label via a layer
    /// translation (`m41`) while keeping the child `NSHostingView.frame.origin.x`
    /// fixed at 0 so AppKit does not recompute window drag regions mid-scroll.
    func testHorizontalScrollPinsProjectLabelViaLayerTransform() async throws {
        await open([("a", 1), ("b", 2)], project: { _ in "/p/acme" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        await settle("columns scroll mounted") { board.geometry.scrollView(.columns) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.columns))
        func allSubviews(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(allSubviews) }
        let labelHost = try XCTUnwrap(allSubviews(window.contentView!).first {
            String(reflecting: type(of: $0)).contains("StickyProjectLabelHost")
                && String(describing: type(of: $0)) == "ContainerView"
        })
        let child = try XCTUnwrap(labelHost.subviews.first)

        scroll.contentView.scroll(to: CGPoint(x: 300, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle("label shifted horizontally via layer transform") {
            (child.layer?.transform.m41 ?? 0) > 250
        }
        XCTAssertEqual(child.frame.origin.x, 0, accuracy: 0.5, "frame origin stays 0 to avoid window drag-region invalidation")

        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)
        await settle("label returns to 0") {
            abs(child.layer?.transform.m41 ?? 99) < 0.5
        }
    }

    /// Live scrolling suppresses `BoardMouse` hover callbacks so cards sliding
    /// beneath a stationary cursor do not mutate hover state mid-swipe.
    func testLiveScrollSuppressesBoardMouseHover() async throws {
        await open([("a", 1)], project: { _ in "/p/acme" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        await settle("columns scroll tracked") { board.geometry.scrollView(.columns) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.columns))
        let mouseView = BoardMouse.MouseView()
        var hoverEvents: [Bool] = []
        mouseView.mouse = BoardMouse(geometry: board.geometry, onHover: { hoverEvents.append($0) })
        let dummy = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))

        mouseView.mouseEntered(with: dummy)
        XCTAssertEqual(hoverEvents, [true])

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        XCTAssertTrue(board.geometry.isScrolling)
        XCTAssertEqual(hoverEvents, [true, false], "active hover clears when live scroll starts")

        mouseView.mouseEntered(with: dummy)
        XCTAssertEqual(hoverEvents, [true, false], "hover enter suppressed during live scroll")

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertFalse(board.geometry.isScrolling)
        mouseView.mouseEntered(with: dummy)
        XCTAssertEqual(hoverEvents, [true, false, true], "hover resumes after live scroll ends")
    }

    /// Unmounting the Board during live scroll momentum resets `isScrolling` so
    /// hover never sticks off when returning to the Board.
    func testLiveScrollResetsIfBoardUnmountsMidScroll() async throws {
        await open([("a", 1)], project: { _ in "/p/acme" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        await settle("columns scroll tracked") { board.geometry.scrollView(.columns) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.columns))
        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        XCTAssertTrue(board.geometry.isScrolling)

        // Unmount without a matching didEndLiveScrollNotification.
        window.contentView = NSView()
        XCTAssertFalse(board.geometry.isScrolling, "unmounting scroll view clears isScrolling")

        // Remount and confirm hover is enabled.
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        await settle("columns scroll remounted") { board.geometry.scrollView(.columns) != nil }
        XCTAssertFalse(board.geometry.isScrolling)
    }

    /// `BoardHoverArea` remembers pointer entry during a scroll and lights up
    /// headings / New Session buttons once scrolling settles.
    func testBoardHoverAreaRestoresHoverAfterScrollSettles() async throws {
        await open([("a", 1)], project: { _ in "/p/acme" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        await settle("columns scroll tracked") { board.geometry.scrollView(.columns) != nil }
        let scroll = try XCTUnwrap(board.geometry.scrollView(.columns))
        let tracker = BoardHoverArea.TrackerView()
        var events: [Bool] = []
        tracker.geometry = board.geometry
        tracker.onHover = { events.append($0) }
        window.contentView?.addSubview(tracker)
        let dummy = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))

        NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        tracker.mouseEntered(with: dummy)
        XCTAssertTrue(events.isEmpty, "hover stays quiet while scrolling")

        NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
        XCTAssertEqual(events, [true], "hover applies once scrolling settles")
    }

    /// Dragging a card out of a project's tallest column into a shorter column
    /// keeps the project's panel height (and the position of projects below it)
    /// steady until the card is dropped.
    func testDraggingFromTallestColumnHoldsProjectPanelHeightUntilDrop() async throws {
        await open([("a0", 1), ("a1", 1.1), ("a2", 1.2), ("b0", 1)], project: { $0.hasPrefix("a") ? "/p/one" : "/p/two" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        let one = Fixture.key("/p/one"), two = Fixture.key("/p/two")
        await settle("panels mounted") {
            board.geometry.frame(.project(one)) != nil
                && board.geometry.frame(.project(two)) != nil
                && board.geometry.frame(.card(card("a1"))) != nil
                && board.geometry.frame(.card(card("a2"))) != nil
        }
        let beforeOne = try XCTUnwrap(board.geometry.frame(.project(one)))
        let beforeTwo = try XCTUnwrap(board.geometry.frame(.project(two)))
        let beforeA2 = try XCTUnwrap(board.geometry.frame(.card(card("a2"))))
        let start = try XCTUnwrap(board.geometry.frame(.card(card("a1"))))
        let blocked = try XCTUnwrap(board.geometry.frame(.column(BoardState.blocked)))

        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: board.geometry.root!.convert(point, to: nil), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }

        // Pick up middle card a1 of the tallest column and drag it over Blocked:
        // source column holds a1's slot so a2 and projects below do not move before drop.
        send(.leftMouseDown, CGPoint(x: start.midX, y: start.midY))
        send(.leftMouseDragged, CGPoint(x: start.midX + 20, y: start.midY))
        followDrag(send, CGPoint(x: blocked.midX, y: start.midY), end: false)
        await settle("target moved to Blocked") { board.drag.target?.column == BoardState.blocked }
        try? await Task.sleep(for: .milliseconds(100))

        let duringOne = try XCTUnwrap(board.geometry.frame(.project(one)))
        let duringTwo = try XCTUnwrap(board.geometry.frame(.project(two)))
        let duringA2 = try XCTUnwrap(board.geometry.frame(.card(card("a2"))))
        XCTAssertEqual(duringA2.minY, beforeA2.minY, accuracy: 1, "cards below in the source column must not shift before drop")
        XCTAssertGreaterThanOrEqual(duringOne.height, beforeOne.height - 1, "source project panel must not shrink mid-drag")
        XCTAssertEqual(duringTwo.minY, beforeTwo.minY, accuracy: 1, "projects below must not jump up before drop")

        // Release and verify it settles to the shorter height after drop commits.
        send(.leftMouseUp, CGPoint(x: blocked.midX, y: start.midY))
        await settle("dropped and settled") { !board.drag.active && cards(BoardState.blocked) == [card("a1")] }
        await settle("panel shrinks after drop") {
            (board.geometry.frame(.project(one))?.height ?? beforeOne.height) < beforeOne.height - 20
        }
    }

    /// `BoardHoverArea` enforces mutual exclusion per `BoardGeometry` so two
    /// column headings or New Session buttons cannot stay lit at once.
    func testBoardHoverAreaIsMutuallyExclusive() async throws {
        await open([("a", 1)], project: { _ in "/p/acme" })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: BoardView(board: board))
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000)); window.orderBack(nil)
        defer { window.close() }

        let a = BoardHoverArea.TrackerView()
        let b = BoardHoverArea.TrackerView()
        var aLit = false, bLit = false
        a.geometry = board.geometry; a.onHover = { aLit = $0 }
        b.geometry = board.geometry; b.onHover = { bLit = $0 }
        window.contentView?.addSubview(a)
        window.contentView?.addSubview(b)
        let dummy = try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: 0, userData: nil))

        a.mouseEntered(with: dummy)
        XCTAssertTrue(aLit)
        XCTAssertFalse(bLit)

        b.mouseEntered(with: dummy)
        XCTAssertFalse(aLit, "entering a second hover tracker must clear the previous one")
        XCTAssertTrue(bLit)
    }

    /// ⌘F routes through KeyCatcher on the Board, closes any open composer,
    /// filters cards across collapsed projects without mutating fold state,
    /// and clears cleanly on close.
    func testBoardSearchFiltersCardsAndClosesCleanly() async throws {
        await open([("auth", 0.1), ("billing", 0.2)], project: { $0 == "auth" ? "/p/acme-api" : "/p/storefront" })
        // Open a composer with draft text first, then trigger ⌘F through KeyCatcher.
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p/acme-api"))
        board.composer?.text = "unfinished note"

        let catcher = KeyCatcher.Coordinator()
        let cmdF = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0, windowNumber: 0,
            context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3))
        XCTAssertTrue(catcher.handle(cmdF, app), "⌘F must be handled on the Board")
        XCTAssertTrue(board.searchPresented)
        XCTAssertNil(board.composer, "opening search must close an open composer so search keys don't act on it")
        XCTAssertEqual(board.state.planned.map(\.text), ["unfinished note"], "non-empty composer text is kept as a draft")

        // Collapse both projects, then search: matches must be shown without mutating foldedProjects.
        board.collapseAllProjects()
        XCTAssertTrue(board.allProjectsFolded)
        board.searchQuery = "acme auth"
        XCTAssertEqual(cards(BoardState.inProgress), [card("auth")])
        let shown = board.snapshot.columns.first { $0.id == BoardState.inProgress }?.shown.map(\.id) ?? []
        XCTAssertEqual(shown, [card("auth")], "search matches inside collapsed projects must be visible")
        XCTAssertTrue(board.allProjectsFolded, "searching must not mutate saved foldedProjects")

        board.searchQuery = "storefront"
        XCTAssertEqual(cards(BoardState.inProgress), [card("billing")])

        board.closeSearch()
        XCTAssertFalse(board.searchPresented)
        XCTAssertEqual(board.searchQuery, "")
        let restored = Set(cards(BoardState.inProgress))
        XCTAssertTrue(restored.contains(card("auth")))
        XCTAssertTrue(restored.contains(card("billing")))
    }

    /// Overflow `N More` standout picks the highest-priority status among hidden projects.
    func testProjectScopeOverflowStandoutPriority() {
        let p1 = Fixture.key("/p/one"), p2 = Fixture.key("/p/two"), p3 = Fixture.key("/p/three")
        XCTAssertNil(ProjectScope.standout(in: [p1, p2], standouts: [:]))
        XCTAssertEqual(ProjectScope.standout(in: [p1, p2], standouts: [p1: .working]), .working)
        XCTAssertEqual(ProjectScope.standout(in: [p1, p2], standouts: [p1: .working, p2: .finished]), .finished)
        XCTAssertEqual(ProjectScope.standout(in: [p1, p2, p3], standouts: [p1: .working, p2: .finished, p3: .needsYou]), .needsYou)
    }

    /// Collapse All / Expand All and Hide Empty Columns update snapshot and fire
    /// objectWillChange cleanly, and old saved JSON without `hides_empty_columns`
    /// defaults to false.
    func testDisplayCollapseAllAndHideEmptyColumns() async throws {
        await open([("a", 1), ("b", 1)], project: { $0 == "a" ? "/p/one" : "/p/two" })
        XCTAssertFalse(board.allProjectsFolded)
        board.collapseAllProjects()
        XCTAssertTrue(board.allProjectsFolded)
        XCTAssertTrue(board.anyProjectFolded)
        board.expandAllProjects()
        XCTAssertFalse(board.anyProjectFolded)

        XCTAssertFalse(board.snapshot.hidesEmptyColumns)
        var changed = false
        let sub = board.objectWillChange.sink { changed = true }
        defer { sub.cancel() }
        board.toggleHidesEmptyColumns()
        XCTAssertTrue(changed, "toggling Hide Empty Columns must publish objectWillChange")
        XCTAssertTrue(board.snapshot.hidesEmptyColumns)
        let visible = BoardPage.visibleColumns(board: board, drag: board.drag)
        XCTAssertEqual(visible.map(\.id), [BoardState.inProgress], "empty columns hidden when toggle is on")

        let decodedOld = try BoardState.decode(#"{"groups_by_project":true}"#)
        XCTAssertFalse(decodedOld.hidesEmptyColumns)
    }

    /// When Hide Empty Columns is on, a small slip OR a straight-down reorder
    /// drag (>24pt vertically, <24pt sideways) from either the leftmost column
    /// or the right edge of a later column stays inside its source column even
    /// after empty columns appear and narrow the lanes; column drag only includes
    /// visible columns.
    func testHideEmptyColumnsDragSlipAndColumnDragSafety() async throws {
        await open([("a1", 0.1), ("a2", 0.2), ("b", 0.3)], project: { _ in "/p/one" })
        board.move([card("b")], to: BoardState.later, undoManager: nil)
        board.toggleHidesEmptyColumns()

        let host = NSHostingView(rootView: BoardView(board: board))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 600),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -9000, y: -9000))
        window.orderBack(nil)

        await settle("cards placed") {
            board.geometry.frame(.card(card("a1"))) != nil
                && board.geometry.frame(.card(card("a2"))) != nil
                && board.geometry.frame(.card(card("b"))) != nil
                && board.geometry.frame(.column(BoardState.later)) != nil
        }

        func send(_ type: NSEvent.EventType, _ point: CGPoint) {
            NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: board.geometry.root!.convert(point, to: nil), modifierFlags: [],
                                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!)
        }

        // 1. Straight-down 80pt drag on top card of leftmost In Progress column,
        // grabbed near its right edge (x > 400 where Needs Reply appears once narrowed):
        // must stay in In Progress and reorder vertically below a2.
        let topInProgress = try XCTUnwrap(cards(BoardState.inProgress).first)
        let otherInProgress = try XCTUnwrap(cards(BoardState.inProgress).last)
        let aStart = try XCTUnwrap(board.geometry.frame(.card(topInProgress)))
        let aGrab = CGPoint(x: aStart.maxX - 40, y: aStart.midY)
        send(.leftMouseDown, aGrab)
        send(.leftMouseDragged, CGPoint(x: aGrab.x, y: aGrab.y + 80))
        try? await Task.sleep(for: .milliseconds(100))
        send(.leftMouseUp, CGPoint(x: aGrab.x, y: aGrab.y + 80))
        await settle("inProgress vertical reorder dropped") { !board.drag.active }
        XCTAssertEqual(cards(BoardState.inProgress), [otherInProgress, topInProgress],
                       "straight-down drag in leftmost column must reorder vertically, not jump to Needs Reply")
        XCTAssertTrue(cards(BoardState.needsReply).isEmpty)

        // 2. Straight-down 60pt drag from the right edge of Later (where Done appears):
        // must stay in Later and never drop into Done.
        await settle("later card placed") { board.geometry.frame(.card(card("b"))) != nil }
        let bStart = try XCTUnwrap(board.geometry.frame(.card(card("b"))))
        let bGrab = CGPoint(x: bStart.maxX - 40, y: bStart.midY)
        send(.leftMouseDown, bGrab)
        send(.leftMouseDragged, CGPoint(x: bGrab.x, y: bGrab.y + 60))
        try? await Task.sleep(for: .milliseconds(100))
        send(.leftMouseUp, CGPoint(x: bGrab.x, y: bGrab.y + 60))
        await settle("later straight-down dropped") { !board.drag.active }
        XCTAssertEqual(cards(BoardState.later), [card("b")], "straight-down drag from Later must not drop into Done")
        XCTAssertTrue(cards(BoardState.done).isEmpty)

        // 3. Column drag when empty columns are hidden only includes visible columns.
        let laterFrame = try XCTUnwrap(board.geometry.frame(.column(BoardState.later)))
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDragged, location: board.geometry.root!.convert(CGPoint(x: laterFrame.midX, y: laterFrame.minY + 10), to: nil),
            modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        board.drag.beginColumn(BoardState.later, from: CGPoint(x: laterFrame.midX, y: laterFrame.minY + 10), event: event, undoManager: nil)
        XCTAssertEqual(board.drag.column?.order, [BoardState.inProgress, BoardState.later])
        board.drag.cancel()
    }

    /// Grouped project cells cap quiet cards at `BoardLayout.groupedCellCap`
    /// while keeping active, selected, or drop-gap items above the fold, and
    /// `expandCell` / `ensureCellExpanded` reveal the hidden cards.
    func testProjectCellCappedItemsKeepsActiveAndSelectedAboveFold() async throws {
        await open((1...8).map { ("c\($0)", Double($0) * 0.1) }, project: { _ in "/p/one" })
        let cards = board.snapshot.columns.first { $0.id == BoardState.inProgress }!.cards
        XCTAssertEqual(cards.count, 8)
        let items: [BoardSection.Item] = cards.map(BoardSection.Item.card) + [.gap(90)]
        let lastID = cards[7].id

        let slice = ProjectCell.cappedItems(items, cap: BoardLayout.groupedCellCap, expanded: false) { $0.id == lastID }
        XCTAssertEqual(slice.hidden, 1, "6 capped cards + 1 kept selected card leaves 1 hidden")
        XCTAssertTrue(slice.shown.contains { if case .card(let c) = $0 { c.id == lastID } else { false } })
        XCTAssertTrue(slice.shown.contains { if case .gap = $0 { true } else { false } })

        let expanded = ProjectCell.cappedItems(items, cap: BoardLayout.groupedCellCap, expanded: true) { _ in false }
        XCTAssertEqual(expanded.hidden, 0)
        XCTAssertEqual(expanded.shown.count, items.count)

        let project = Fixture.key("/p/one")
        let key = BoardModel.CellKey(project: project, column: BoardState.inProgress)
        XCTAssertFalse(board.expandedCells.contains(key))
        board.ensureCellExpanded(for: lastID)
        XCTAssertTrue(board.expandedCells.contains(key), "revealing a card auto-expands its capped cell")
    }

    /// Exact-minute schedule time parsing accepts flexible clock formats and
    /// refuses any time at or before `now`.
    func testParseScheduleTimeAcceptsExactMinutesAndRejectsPast() {
        let calendar = Calendar.current
        let now = calendar.date(from: DateComponents(year: 2027, month: 1, day: 2, hour: 14, minute: 20))!
        let today = now
        let tomorrow = calendar.date(byAdding: .day, value: 1, to: today)!

        func at(_ day: Date, _ h: Int, _ m: Int) -> Date {
            calendar.date(bySettingHour: h, minute: m, second: 0, of: day)!
        }

        XCTAssertEqual(BoardModel.parseScheduleTime("2:28 PM", on: today, now: now, calendar: calendar), at(today, 14, 28))
        XCTAssertEqual(BoardModel.parseScheduleTime("2.28 pm", on: today, now: now, calendar: calendar), at(today, 14, 28))
        XCTAssertEqual(BoardModel.parseScheduleTime("14:28", on: today, now: now, calendar: calendar), at(today, 14, 28))
        XCTAssertEqual(BoardModel.parseScheduleTime("2:28", on: today, now: now, calendar: calendar), at(today, 14, 28))
        XCTAssertEqual(BoardModel.parseScheduleTime("2:28 AM", on: tomorrow, now: now, calendar: calendar), at(tomorrow, 2, 28))
        XCTAssertEqual(BoardModel.parseScheduleTime("09:05", on: tomorrow, now: now, calendar: calendar), at(tomorrow, 9, 5))
        XCTAssertNil(BoardModel.parseScheduleTime("09:05", on: today, now: now, calendar: calendar), "09:05 is 24h morning (past at 14:20)")
        XCTAssertNil(BoardModel.parseScheduleTime("12:15 AM", on: today, now: now, calendar: calendar), "past time today must be rejected")
        XCTAssertNil(BoardModel.parseScheduleTime("2:20 PM", on: today, now: now, calendar: calendar), "equal to now must be rejected")
        XCTAssertNil(BoardModel.parseScheduleTime("25:99", on: today, now: now, calendar: calendar))
    }

    /// Calendar arrows and Tab route through KeyCatcher when SchedulePanel opens,
    /// and yield to the custom time field only while `editingScheduleTime` is true.
    func testScheduleCalendarKeyCatcherRoutesWhenNotEditingTime() async throws {
        await open([("a", 0.1)])
        board.compose(in: BoardState.inProgress, project: Fixture.key("/p"))
        board.chooseSchedule()
        board.composer?.picksTime = true

        let catcher = KeyCatcher.Coordinator()
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 125))
        let tab = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
            context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))

        let start: Date = if case .schedule(let d)? = board.composer?.outcome { d } else { Date() }
        XCTAssertTrue(catcher.handle(down, app), "↓ moves calendar by a week when time field is not focused")
        let moved: Date = if case .schedule(let d)? = board.composer?.outcome { d } else { Date() }
        XCTAssertEqual(moved, Calendar.current.date(byAdding: .day, value: 7, to: start))

        XCTAssertTrue(catcher.handle(tab, app), "⇥ switches between days and hours")
        XCTAssertEqual(board.composer?.picksHour, true)

        board.editingScheduleTime = true
        XCTAssertFalse(catcher.handle(down, app), "arrows pass through while editing the custom time field")
        board.editingScheduleTime = false
    }
}
