import XCTest
import TempleCore
import TempleUI
@testable import TempleCLIKit

final class ArgumentParserTests: XCTestCase {
    private func parse(_ line: String) -> ParseResult {
        ArgumentParser.parse(line.split(separator: " ").map(String.init))
    }

    func testTheShapesADR034Names() {
        XCTAssertEqual(parse("projects ls"), .run(Invocation(noun: .projects, verb: .ls)))
        XCTAssertEqual(parse("projects get /p"), .run(Invocation(noun: .projects, verb: .get, argument: "/p")))
        XCTAssertEqual(parse("sessions ls --project . --cli codex --json"),
                       .run(Invocation(noun: .sessions, verb: .ls, project: ".", cli: .codex, json: true)))
        XCTAssertEqual(parse("sessions new"), .run(Invocation(noun: .sessions, verb: .new)))
        XCTAssertEqual(parse("sessions new ~/repo --cli CLAUDE"),
                       .run(Invocation(noun: .sessions, verb: .new, argument: "~/repo", cli: .claude)))
        XCTAssertEqual(parse("sessions close abc --force"),
                       .run(Invocation(noun: .sessions, verb: .close, argument: "abc", force: true)))
        XCTAssertEqual(parse("history search keychain --cli claude"),
                       .run(Invocation(noun: .history, verb: .search, argument: "keychain", cli: .claude)))
        XCTAssertEqual(ArgumentParser.parse(["history", "search", "--", "-x"]),
                       .run(Invocation(noun: .history, verb: .search, argument: "-x")))
        XCTAssertEqual(parse("sessions open abc --host box"),
                       .run(Invocation(noun: .sessions, verb: .open, argument: "abc", host: "box")))
        XCTAssertEqual(ArgumentParser.parse(["history", "get", "abc", "--host", ""]),
                       .run(Invocation(noun: .history, verb: .get, argument: "abc", host: "")))
        guard case .usageError = parse("sessions ls --host box") else { return XCTFail("ls takes no --host") }
    }

    func testHelp() {
        XCTAssertEqual(parse("--help"), .help(nil))
        XCTAssertEqual(parse("sessions -h"), .help(.sessions))
        XCTAssertEqual(parse("history ls --help"), .help(.history))
    }

    func testVersion() {
        XCTAssertEqual(parse("--version"), .version)
        XCTAssertEqual(parse("version"), .version)
        for line in ["version extra", "--version sessions", "sessions ls --version", "version --json",
                     "--version --json"] {
            guard case .usageError = parse(line) else { return XCTFail("\"\(line)\" should be a usage error") }
        }
    }

    func testVersionTextReadsTheEnclosingApp() throws {
        let app = URL(fileURLWithPath: "/private/tmp/temple-cli-version-\(UUID().uuidString)/Temple.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let info: NSDictionary = ["CFBundleShortVersionString": "0.8.0", "CFBundleVersion": "760"]
        XCTAssertTrue(info.write(to: contents.appendingPathComponent("Info.plist"), atomically: true))
        XCTAssertEqual(TempleCLI.versionText(app: app), "temple 0.8.0 (760)")
        XCTAssertEqual(TempleCLI.versionText(app: nil), "temple (development build, not inside Temple.app)")
    }

    func testMistakesAreUsageErrorsNotGuesses() {
        let usage: [String] = [
            "", "tabs ls", "sessions", "sessions list", "history new", "history open abc",
            "sessions get", "sessions get a b", "projects ls extra", "sessions new a b",
            "sessions ls --cli gemini", "sessions ls --cli", "sessions ls --bogus",
            "history ls --force", "sessions close abc --project /p", "projects get /p --cli codex",
        ]
        for line in usage {
            guard case .usageError = parse(line) else { return XCTFail("\"\(line)\" should be a usage error") }
        }
    }
}

@MainActor
final class TempleCLITests: XCTestCase {
    private var out: [String] = []
    private var err: [String] = []
    private var sent: [ControlRequest] = []
    private var waits: [TimeInterval] = []
    private var launches = 0
    private var directory: URL!

    override func setUpWithError() throws {
        out = []; err = []; sent = []; waits = []; launches = 0
        directory = URL(fileURLWithPath: "/private/tmp/temple-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    private func run(_ arguments: [String], answer: ControlResponse = ControlResponse(),
                     failure: ControlClientError? = nil, history: [HistoryRow] = []) async -> TempleCLI.Exit {
        let console = TempleCLI.Console(out: { self.out.append($0) }, err: { self.err.append($0) })
        let transport = TempleCLI.Transport(
            send: { request, wait in
                self.sent.append(request)
                self.waits.append(wait)
                if let failure { throw failure }
                return answer
            },
            ensureRunning: { self.launches += 1 })
        return await TempleCLI.main(["temple"] + arguments, console: console, transport: transport,
                                    history: { HistoryReader.Result(rows: history, failures: []) },
                                    workingDirectory: directory.path)
    }

    /// The server may act anywhere in its answer window: a client that stopped
    /// waiting sooner would report a failure for a session Temple then opens,
    /// closes or starts.
    func testARequestThatActsWaitsForTemplesAnswer() async {
        let id = "019d0000-0000-7000-8000-000000000000"
        for arguments in [["sessions", "new", directory.path], ["sessions", "open", id], ["sessions", "close", id]] {
            waits = []
            _ = await run(arguments)
            XCTAssertEqual(waits, [ControlServer.answerWindow], "\(arguments)")
        }
    }

    func testSilenceOnARequestThatActsIsNotReportedAsNothingDone() async {
        let id = "019d0000-0000-7000-8000-000000000000"
        _ = await run(["sessions", "open", id], failure: .transport("Temple did not answer"))
        XCTAssertTrue(err.joined().contains("may still have acted"), err.joined())
        err = []
        _ = await run(["sessions", "ls"], failure: .transport("Temple did not answer"))
        XCTAssertFalse(err.joined().contains("may still have acted"), err.joined())
    }

    func testReadsNeverStartTemple() async {
        _ = await run(["sessions", "ls"])
        _ = await run(["projects", "ls"])
        _ = await run(["sessions", "close", "abc"])
        XCTAssertEqual(launches, 0)
        _ = await run(["sessions", "open", "abc"])
        XCTAssertEqual(launches, 1, "an action starts it")
    }

    func testANotRunningTempleSaysSo() async {
        let exit = await run(["sessions", "ls"], failure: .notRunning)
        XCTAssertEqual(exit, .failure)
        XCTAssertEqual(err, ["temple: Temple isn't running"])
        XCTAssertTrue(out.isEmpty)
    }

    func testTheAppsRefusalIsTheMessageAndAFailure() async {
        let exit = await run(["sessions", "close", "abc"],
                             answer: .failure(.refused, "Its agent is working. Pass --force to close it anyway."))
        XCTAssertEqual(exit, .failure)
        XCTAssertEqual(err.first, "temple: Its agent is working. Pass --force to close it anyway.")
        XCTAssertEqual(sent.first?.force, false)
    }

    func testNewSendsAResolvedFolderAndRefusesOneThatIsNot() async throws {
        let sub = directory.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        _ = await run(["sessions", "new", "repo", "--cli", "codex"],
                      answer: ControlResponse(session: ControlSession(id: nil, cli: .codex, project: sub.path,
                                                                      title: "New Codex session", state: .running, focused: true)))
        XCTAssertEqual(sent.last?.directory, sub.path)
        XCTAssertEqual(sent.last?.cli, .codex)
        XCTAssertEqual(out.last, "Started a pending Codex session (New Codex session)")

        _ = await run(["sessions", "new"])
        XCTAssertEqual(sent.last?.directory, directory.path, "no folder: here")

        let count = sent.count
        let exit = await run(["sessions", "new", "missing"])
        XCTAssertEqual(exit, .failure)
        XCTAssertEqual(sent.count, count, "nothing sent for a folder that is not one")
    }

    /// The host goes with the id (ADR-041), and a table names hosts only
    /// when a row is on one.
    func testSessionsSendTheHostAndTablesShowItOnlyWhenOneIsThere() async {
        _ = await run(["sessions", "close", "abc", "--host", "box"])
        XCTAssertEqual(sent.last?.host, "box")
        _ = await run(["sessions", "open", "abc"])
        XCTAssertNil(sent.last?.host, "no --host: Temple takes it as this Mac")
        _ = await run(["sessions", "get", "abc", "--host", ""])
        XCTAssertEqual(sent.last?.host, "")
        let sessions = [
            ControlSession(id: "a", cli: .claude, project: "/p/one", title: "here", state: .idle, focused: false),
            ControlSession(id: "a", host: "box", cli: .claude, project: "/p/one", title: "there", state: .idle, focused: true),
        ]
        _ = await run(["sessions", "ls"], answer: ControlResponse(sessions: sessions))
        XCTAssertEqual(out.last, """
              ID  HOST      CLI     STATE  PROJECT  TITLE
              a   this Mac  claude  idle   one      here
            * a   box       claude  idle   one      there
            """)
    }

    func testJSONSaysAPendingIDIsNull() async {
        let pending = ControlSession(id: nil, cli: .codex, project: "/p", title: "t", state: .running, focused: false)
        _ = await run(["sessions", "ls", "--json"], answer: ControlResponse(sessions: [pending]))
        XCTAssertTrue(out.joined().contains("\"id\" : null"), out.joined())
    }

    /// Every `--json` key is snake_case, and these are all of them: a new
    /// field, or a camelCase one, fails here first.
    func testEveryJSONOutputHasExactlyItsSnakeCaseKeys() async throws {
        func keys(_ text: String) throws -> Set<String> {
            func walk(_ value: Any) -> Set<String> {
                if let object = value as? [String: Any] {
                    return object.reduce(into: Set(object.keys)) { $0.formUnion(walk($1.value)) }
                }
                if let array = value as? [Any] { return array.reduce(into: []) { $0.formUnion(walk($1)) } }
                return []
            }
            return walk(try JSONSerialization.jsonObject(with: Data(text.utf8)))
        }
        let session = ControlSession(id: "abc", host: "box", cli: .claude, project: "/p", title: "t", state: .idle,
                                     focused: true, resumeCommand: ["claude", "--resume", "abc"], transcript: "/t.jsonl",
                                     terminalTitle: "terminal", lastActive: Date(timeIntervalSince1970: 0),
                                     lastQuestion: "Ready?")
        let sessionKeys: Set = ["id", "host", "cli", "project", "title", "terminal_title", "state", "last_active",
                                "last_question", "focused", "resume_command", "transcript"]
        let project = ControlProject(path: "/p", name: "p", sessions: 1, focused: true)
        let projectKeys: Set = ["path", "name", "sessions", "focused"]
        let cases: [([String], ControlResponse, Set<String>)] = [
            (["sessions", "get", "abc"], ControlResponse(session: session), sessionKeys),
            (["sessions", "open", "abc"], ControlResponse(session: session), sessionKeys),
            (["sessions", "close", "abc"], ControlResponse(session: session), sessionKeys),
            (["sessions", "new", directory.path], ControlResponse(session: session), sessionKeys),
            (["sessions", "ls"], ControlResponse(sessions: [session]), sessionKeys),
            (["sessions", "search", "t"], ControlResponse(sessions: [session]), sessionKeys),
            (["projects", "ls"], ControlResponse(projects: [project]), projectKeys),
            (["projects", "get", "/p"], ControlResponse(sessions: [session], project: project),
             projectKeys.union(sessionKeys).union(["project", "sessions"])),
        ]
        for (arguments, answer, expected) in cases {
            let exit = await run(arguments + ["--json"], answer: answer)
            XCTAssertEqual(exit, .ok, "\(arguments)")
            XCTAssertEqual(try keys(out.last ?? ""), expected, "\(arguments)")
        }
        let history = [row("abc", project: "/p", title: "t")]
        let entryKeys: Set = ["id", "host", "cli", "project", "title", "updated_at", "status"]
        for (arguments, expected) in [(["history", "ls"], entryKeys), (["history", "search", "t"], entryKeys),
                                      (["history", "get", "abc"],
                                       entryKeys.union(["resume_command", "transcript_missing", "folder_missing"]))] {
            let exit = await run(arguments + ["--json"], history: history)
            XCTAssertEqual(exit, .ok, "\(arguments)")
            XCTAssertEqual(try keys(out.last ?? ""), expected, "\(arguments)")
            XCTAssertTrue(out.last?.contains("\"status\" : \"in_temple\"") == true, out.last ?? "")
        }
        // The text table keeps History's own word.
        _ = await run(["history", "ls"], history: history)
        XCTAssertTrue(out.last?.contains("in-temple") == true, out.last ?? "")
    }

    /// Enum values in `--json` are snake_case too, and these are all of them.
    func testEveryJSONEnumValueIsSnakeCase() async throws {
        let states: [ControlSession.State] = [.running, .idle, .starting, .attention, .restored, .exited, .unknown]
        let sessions = states.map { ControlSession(id: $0.rawValue, cli: .claude, project: "/p", title: "t", state: $0,
                                                   focused: false) }
        _ = await run(["sessions", "ls", "--json"], answer: ControlResponse(sessions: sessions))
        let listed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((out.last ?? "").utf8)) as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["state"] as? String },
                       ["running", "idle", "starting", "attention", "restored", "exited", "unknown"])
        XCTAssertEqual(Agent.allCases.map { Output.json($0) }, ["\"claude\"", "\"codex\"", "\"antigravity\""])
        let statuses: [HistoryEntry.Status] = [.inTemple, .archived, .outside, .conflict]
        XCTAssertEqual(statuses.map { Output.json($0) }, ["\"in_temple\"", "\"archived\"", "\"outside\"", "\"conflict\""])
        XCTAssertEqual(statuses.map(\.label), ["in-temple", "archived", "outside", "conflict"])
    }

    func testGetAndOpenPrintTheSameSessionJSON() async throws {
        let lastActive = try Date.ISO8601FormatStyle().parse("2026-11-27T10:00:00Z")
        let session = ControlSession(id: "abc", host: "box", cli: .claude, project: "/p", title: "fix coredns spread",
                                     state: .idle, focused: true, resumeCommand: ["claude", "--resume", "abc"],
                                     terminalTitle: "need user response", lastActive: lastActive,
                                     lastQuestion: "Want me to run it?")
        let answer = ControlResponse(session: session)
        let open = await run(["sessions", "open", "abc", "--host", "box", "--json"], answer: answer)
        let get = await run(["sessions", "get", "abc", "--host", "box", "--json"], answer: answer)
        XCTAssertEqual(open, .ok)
        XCTAssertEqual(get, .ok)
        XCTAssertEqual(sent.map(\.host), ["box", "box"])
        XCTAssertEqual(out.count, 2)
        XCTAssertEqual(out.first, out.last)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(out[0].utf8)) as? [String: Any])
        XCTAssertEqual(fields["title"] as? String, "fix coredns spread")
        XCTAssertEqual(fields["terminal_title"] as? String, "need user response")
        XCTAssertEqual(fields["last_active"] as? String, "2026-11-27T10:00:00Z")
        XCTAssertEqual(fields["last_question"] as? String, "Want me to run it?")

        let now = lastActive.addingTimeInterval(5 * 86_400)
        let formatter = RelativeDateTimeFormatter()
        formatter.dateTimeStyle = .named
        let relative = formatter.localizedString(for: lastActive, relativeTo: now)
        XCTAssertEqual(Output.opened(session, now: now), """
            Opened abc · "fix coredns spread" · idle, on screen · last active \(relative)
            asks: "Want me to run it?"
            """)
        // A stamp from a clock ahead of this Mac's is now, not the future.
        XCTAssertEqual(Output.relative(now.addingTimeInterval(2), now: now), formatter.localizedString(for: now, relativeTo: now))
        XCTAssertTrue(Output.session(session, now: now).contains("terminal:    need user response"))
        XCTAssertTrue(Output.session(session, now: now).contains("last active: \(relative)"))
    }

    func testTheTableMarksTheSessionOnScreen() async {
        let sessions = [
            ControlSession(id: "a", cli: .claude, project: "/p/one", title: "first", state: .idle, focused: false),
            ControlSession(id: nil, cli: .codex, project: "/p/two", title: "second", state: .running, focused: true),
        ]
        _ = await run(["sessions", "ls"], answer: ControlResponse(sessions: sessions))
        XCTAssertEqual(out.joined(separator: "\n"), """
              ID       CLI     STATE    PROJECT  TITLE
              a        claude  idle     one      first
            * pending  codex   running  two      second
            """)
    }

    // MARK: History

    private func row(_ id: String, agent: Agent = .claude, project: String?, title: String?,
                     generatedTitle: String? = nil, host: HostID = .local) -> HistoryRow {
        HistoryRow(member: Session(state: SessionState(
            id: id, pinned: false, archived: false, customName: nil, color: nil, generatedTitle: generatedTitle,
            lastOpenedAt: nil, joinedVia: .imported, joinedAt: nil, agent: agent, host: host,
            directory: project, directorySource: project == nil ? nil : .tab, title: title,
            lastActiveAt: Date(timeIntervalSince1970: 1_700_000_000))))
    }

    func testEveryHistoryVerbUsesTheOlderStoredNameWhenTitleIsMissing() async {
        let history = [row("abc", project: "/p", title: nil, generatedTitle: "Old stored name")]
        for arguments in [["ls"], ["search", "stored name"], ["get", "abc"]] {
            let exit = await run(["history"] + arguments + ["--json"], history: history)
            XCTAssertEqual(exit, .ok)
            XCTAssertTrue(out.last?.contains("\"title\" : \"Old stored name\"") == true, out.last ?? "")
        }
    }

    func testHistoryFiltersAndSearches() async throws {
        // Ids and terms no temp folder's random name can contain.
        let rows = [row("first-id", project: directory.path, title: "fix keychain"),
                    row("second-id", agent: .codex, project: "/elsewhere", title: "keychain too"),
                    row("third-id", project: "/elsewhere", title: "unrelated")]
        _ = await run(["history", "ls", "--project", ".", "--json"], history: rows)
        XCTAssertEqual(try ids(), ["first-id"])
        _ = await run(["history", "search", "KEYCHAIN", "--cli", "codex", "--json"], history: rows)
        XCTAssertEqual(try ids(), ["second-id"])
        _ = await run(["history", "search", "third-i", "--json"], history: rows)
        XCTAssertEqual(try ids(), ["third-id"], "an id prefix finds its session")
        XCTAssertEqual(launches + sent.count, 0, "history never asks the app")
    }

    func testHistoryGet() async {
        let rows = [row("c1", project: "/p", title: "one"), row("dup", project: "/p", title: "here"),
                    row("dup", project: "/p", title: "there", host: HostID(rawValue: "box"))]
        let exit = await run(["history", "get", "c1"], history: rows)
        XCTAssertEqual(exit, .ok)
        XCTAssertTrue(out.last?.contains("resume:  claude --resume c1") == true, out.last ?? "")
        // ADR-041: the same id on two hosts is two sessions; this Mac's is
        // the one meant unless --host names another.
        let duplicate = await run(["history", "get", "dup"], history: rows)
        XCTAssertEqual(duplicate, .ok)
        XCTAssertTrue(out.last?.contains("title:   here") == true, out.last ?? "")
        let elsewhere = [row("dup", project: "/p", title: "box", host: HostID(rawValue: "box"))]
        let notHere = await run(["history", "get", "dup"], history: elsewhere)
        XCTAssertEqual(notHere, .failure, "no --host: this Mac, which doesn't have it")
        let there = await run(["history", "get", "dup", "--host", "box", "--json"], history: rows)
        XCTAssertEqual(there, .ok)
        XCTAssertTrue(out.last?.contains("\"host\" : \"box\"") == true, out.last ?? "")
        for spelling in ["", "this Mac"] {
            let here = await run(["history", "get", "dup", "--host", spelling], history: rows)
            XCTAssertEqual(here, .ok, spelling)
            XCTAssertTrue(out.last?.contains("title:   here") == true, out.last ?? "")
        }
        let nowhere = await run(["history", "get", "dup", "--host", "jet"], history: rows)
        XCTAssertEqual(nowhere, .failure)
        XCTAssertEqual(err.last, "temple: No session has the id dup on jet.")
        let missing = await run(["history", "get", "nope"], history: rows)
        XCTAssertEqual(missing, .failure)
    }

    private func ids() throws -> [String] {
        let data = Data(try XCTUnwrap(out.last).utf8)
        let entries = try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        return entries?.compactMap { $0["id"] as? String } ?? []
    }

    func testOnlyTheEnclosingAppIsStartedAndOnlyWhenNoTempleRuns() {
        let app = URL(fileURLWithPath: "/Applications/Temple.app")
        XCTAssertEqual(AppLauncher.plan(serving: true, redirected: false, app: app, running: [.init(pid: 1, path: nil)]), .ready)
        XCTAssertEqual(AppLauncher.plan(serving: false, redirected: false, app: app, running: []), .launch(app))
        guard case .refuse = AppLauncher.plan(serving: false, redirected: false, app: app,
                                              running: [.init(pid: 7, path: "/Users/x/Temple.app")]) else {
            return XCTFail("a Temple that runs but does not answer is reported, never joined by a second")
        }
        guard case .refuse = AppLauncher.plan(serving: false, redirected: true, app: app, running: []),
              case .refuse = AppLauncher.plan(serving: false, redirected: false, app: nil, running: []) else {
            return XCTFail("a redirected state directory or a dev build starts nothing")
        }
    }

    func testTheShippedAppIsTheOneStarted() {
        XCTAssertEqual(AppLauncher.enclosingApp(executable: "/Applications/Temple.app/Contents/Helpers/temple")?.path,
                       "/Applications/Temple.app")
        XCTAssertNil(AppLauncher.enclosingApp(executable: "/repo/.build/debug/temple"), "a dev build starts nothing")
        XCTAssertNil(AppLauncher.enclosingApp(executable: "/Applications/Temple.app/Contents/MacOS/temple"))
    }
}
