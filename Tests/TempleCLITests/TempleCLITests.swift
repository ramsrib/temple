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
        XCTAssertEqual(parse("sessions open abc --force --host box"),
                       .run(Invocation(noun: .sessions, verb: .open, argument: "abc", host: "box", force: true)))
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

    func testTheAgentVerbs() {
        var new = Invocation(noun: .sessions, verb: .new, argument: "/srv/app", cli: .codex, host: "box")
        new.prompt = "fix the tests"
        new.name = "fixer"
        new.background = true
        XCTAssertEqual(ArgumentParser.parse(["sessions", "new", "/srv/app", "--cli", "codex", "--host", "box",
                                             "--prompt", "fix the tests", "--name", "fixer", "--background"]),
                       .run(new))
        var wait = Invocation(noun: .sessions, verb: .wait, argument: "t-a")
        wait.arguments = ["t-a", "t-b"]
        wait.timeout = 90
        XCTAssertEqual(parse("sessions wait t-a t-b --timeout 90"), .run(wait))
        var read = Invocation(noun: .sessions, verb: .read, argument: "abc", json: true)
        read.limit = 5
        read.screen = true
        XCTAssertEqual(parse("sessions read abc --limit 5 --screen --json"), .run(read))
        var send = Invocation(noun: .sessions, verb: .send, argument: "abc")
        send.arguments = ["abc", "do this next"]
        XCTAssertEqual(ArgumentParser.parse(["sessions", "send", "abc", "do this next"]), .run(send))
        var fromFile = Invocation(noun: .sessions, verb: .send, argument: "abc")
        fromFile.arguments = ["abc"]
        fromFile.file = "brief.md"
        XCTAssertEqual(parse("sessions send abc --file brief.md"), .run(fromFile))
        for line in ["sessions wait", "sessions send", "sessions send abc hi --file x", "sessions read abc --limit 0",
                     "sessions wait abc --timeout soon", "sessions new --prompt a --prompt-file b",
                     "sessions read abc --prompt x", "sessions ls --background"] {
            guard case .usageError = parse(line) else { return XCTFail(line) }
        }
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

    @MainActor
    func testSkillPrintsASkillFile() async {
        XCTAssertEqual(parse("skill"), .skill)
        XCTAssertEqual(parse("--skill"), .skill)
        XCTAssertEqual(parse("skill --help"), .help(nil))
        for line in ["skill extra", "skill --json", "--skill sessions"] {
            guard case .usageError = parse(line) else { return XCTFail("\"\(line)\" should be a usage error") }
        }
        var out: [String] = []
        let exit = await TempleCLI.main(["temple", "skill"], console: .init(out: { out.append($0) }, err: { _ in XCTFail() }))
        XCTAssertEqual(exit, .ok)
        XCTAssertTrue(out.joined().hasPrefix("---\nname: temple\ndescription: "), "saved as SKILL.md, it loads")
    }

    /// The instructions are what an agent runs: each command in them is one
    /// this version takes, and the verbs an agent needs are all there.
    func testTheSkillsCommandsAreRealOnes() throws {
        let command = try NSRegularExpression(pattern: #"temple ((?:sessions|projects|history) (?:"[^"]*"|[^\s"`;)#|]+)(?: (?:"[^"]*"|[^\s"`;)#|]+))*)"#)
        let text = Skill.text as NSString
        var verbs: Set<String> = []
        for match in command.matches(in: Skill.text, range: NSRange(location: 0, length: text.length)) {
            let line = text.substring(with: match.range(at: 1))
            let words = try NSRegularExpression(pattern: #""([^"]*)"|\S+"#).matches(in: line, range: NSRange(location: 0, length: (line as NSString).length))
                .map { (line as NSString).substring(with: $0.range).trimmingCharacters(in: ["\""]) }
            switch ArgumentParser.parse(words) {
            case .run(let invocation): verbs.insert("\(invocation.noun.rawValue) \(invocation.verb.rawValue)")
            case .help: break
            default: XCTFail("the skill says `temple \(line)`, which is not a command")
            }
        }
        XCTAssertEqual(verbs, ["sessions new", "sessions wait", "sessions read", "sessions close", "sessions ls", "sessions open",
                               "projects ls", "history search"])
        for flag in ["--prompt-file", "--file", "--name", "--host", "--force"] {
            XCTAssertTrue(ArgumentParser.helpText(.sessions).contains(flag) && Skill.text.contains(flag), flag)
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
            ControlSession(id: "a", cli: .claude, project: "/p/one", title: "here", state: .exited, focused: false),
            ControlSession(id: "a", host: "box", cli: .claude, project: "/p/one", title: "there", state: .exited, focused: true),
        ]
        _ = await run(["sessions", "ls"], answer: ControlResponse(sessions: sessions))
        XCTAssertEqual(out.last, """
              ID  HOST      CLI     STATE   PROJECT  TITLE
              a   this Mac  claude  exited  one      here
            * a   box       claude  exited  one      there
            """)
    }

    /// A caller reading JSON reads a refusal as JSON, on standard output,
    /// with the reason to act on.
    func testARefusalIsJSONWithItsReason() async throws {
        let exit = await run(["sessions", "send", "abc", "hi", "--json"],
                             answer: .failure(.refused, "Its agent is asking for something.", reason: .blocked))
        XCTAssertEqual(exit, .failure)
        XCTAssertTrue(err.isEmpty)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((out.last ?? "").utf8)) as? [String: Any])
        let error = try XCTUnwrap(object["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "refused")
        XCTAssertEqual(error["reason"] as? String, "blocked")
        XCTAssertEqual(Set(object.keys), ["error"])
    }

    /// A send whose answer was lost may have typed: the caller is told so.
    func testALostSendAnswerIsOutcomeUnknown() async throws {
        _ = await run(["sessions", "send", "abc", "hi", "--json"], failure: .transport("Temple did not answer"))
        XCTAssertTrue(out.last?.contains("\"reason\" : \"outcome_unknown\"") == true, out.last ?? "")
        XCTAssertEqual(waits, [ControlServer.answerWindow])
        // Another protocol's Temple read the version and did nothing.
        _ = await run(["sessions", "send", "abc", "hi", "--json"], failure: .mismatch("Temple speaks protocol 5"))
        XCTAssertFalse(out.last?.contains("outcome_unknown") ?? true, out.last ?? "")
    }

    /// `wait` asks in rounds the server can answer within its deadline, and
    /// stops at the caller's own timeout with exit 3.
    func testWaitAsksInRoundsUntilItsTimeout() async throws {
        let session = ControlSession(id: "abc", handle: "t-1", cli: .claude, project: "/p", title: "t", state: .running,
                                     focused: false, activity: .working)
        let exit = await run(["sessions", "wait", "t-1", "--timeout", "0"],
                             answer: ControlResponse(sessions: [session], reason: .timeout))
        XCTAssertEqual(exit, .timeout)
        XCTAssertEqual(sent.map(\.command), [.sessionsWait])
        XCTAssertEqual(sent.first?.ids, ["t-1"])
        XCTAssertEqual(sent.first?.timeout, 0)
        XCTAssertTrue(out.last?.contains("timeout") == true, out.last ?? "")

        sent = []
        let done = await run(["sessions", "wait", "t-1"],
                             answer: ControlResponse(session: session, reason: .stopped,
                                                     messages: [ControlMessage(role: .assistant, text: "all done", at: nil)]))
        XCTAssertEqual(done, .ok)
        XCTAssertEqual(sent.first?.timeout, ControlProtocol.maxWait)
        XCTAssertLessThan(ControlProtocol.maxWait, ControlServer.handlerDeadline)
        XCTAssertTrue(out.last?.contains("all done") == true, out.last ?? "")
    }

    func testNewOnAHostSendsTheFolderAsNamed() async throws {
        _ = await run(["sessions", "new", "~/srv/app", "--host", "box", "--prompt", "go"])
        XCTAssertEqual(sent.first?.directory, "~/srv/app", "the host's folder, unchecked here")
        XCTAssertEqual(sent.first?.host, "box")
        XCTAssertEqual(sent.first?.prompt, "go")
        let file = directory.appendingPathComponent("brief.md")
        try Data("from a file\n".utf8).write(to: file)
        sent = []
        _ = await run(["sessions", "new", directory.path, "--prompt-file", "brief.md"])
        XCTAssertEqual(sent.first?.prompt, "from a file\n")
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
        let session = ControlSession(id: "abc", handle: "t-1", host: "box", cli: .claude, project: "/p", title: "t",
                                     state: .exited, focused: true, activity: .exited,
                                     resumeCommand: ["claude", "--resume", "abc"], transcript: "/t.jsonl",
                                     exitStatus: 1, lastMessageAt: "2026-11-27T10:00:00Z",
                                     lastNotification: .init(title: "Claude Code", body: "Done", at: Date(timeIntervalSince1970: 0)),
                                     programStatus: .init(state: "blocked", kind: "permission", progress: 40, app: "claude-code",
                                                          title: "Bash", message: "approve Bash: ls",
                                                          at: Date(timeIntervalSince1970: 0)))
        let sessionKeys: Set = ["id", "handle", "host", "cli", "project", "title", "state", "activity", "focused",
                                "resume_command",
                                "transcript", "exit_status", "last_message_at", "last_notification", "body", "at",
                                "program_status", "kind", "progress", "app", "message"]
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
            (["sessions", "wait", "abc"],
             ControlResponse(session: session, reason: .stopped,
                             messages: [ControlMessage(role: .assistant, text: "ok", at: Date(timeIntervalSince1970: 0))]),
             sessionKeys.union(["session", "reason", "messages", "role", "text"])),
            (["sessions", "read", "abc", "--screen"],
             ControlResponse(session: session, screenLines: ["$"],
                             messages: [ControlMessage(role: .user, text: "hi", at: nil)], truncated: false),
             sessionKeys.union(["session", "messages", "truncated", "screen_lines", "role", "text"])),
            (["sessions", "send", "abc", "hi"], ControlResponse(session: session, sent: true),
             sessionKeys.union(["session", "sent"])),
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
        let states: [ControlSession.State] = [.restored, .running, .exited]
        let sessions = states.map { ControlSession(id: $0.rawValue, cli: .claude, project: "/p", title: "t", state: $0,
                                                   focused: false) }
        _ = await run(["sessions", "ls", "--json"], answer: ControlResponse(sessions: sessions))
        let listed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((out.last ?? "").utf8)) as? [[String: Any]])
        XCTAssertEqual(listed.compactMap { $0["state"] as? String },
                       ["restored", "running", "exited"])
        XCTAssertEqual(Agent.allCases.map { Output.json($0) }, ["\"claude\"", "\"codex\"", "\"antigravity\""])
        let statuses: [HistoryEntry.Status] = [.inTemple, .archived, .outside, .conflict]
        XCTAssertEqual(statuses.map { Output.json($0) }, ["\"in_temple\"", "\"archived\"", "\"outside\"", "\"conflict\""])
        XCTAssertEqual(statuses.map(\.label), ["in-temple", "archived", "outside", "conflict"])
    }

    func testGetAndOpenPrintTheSameSessionJSON() async throws {
        let session = ControlSession(id: "abc", host: "box", cli: .claude, project: "/p", title: "fix coredns spread",
                                     state: .running, focused: true, resumeCommand: ["claude", "--resume", "abc"],
                                     lastMessageAt: "2026-11-27T10:00:00.123-06:00",
                                     lastNotification: .init(title: "Claude Code", body: "Claude needs your permission",
                                                             at: Date(timeIntervalSince1970: 1_800_000_000)))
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
        XCTAssertEqual(fields["state"] as? String, "running")
        XCTAssertEqual(fields["last_notification"] as? [String: String],
                       ["title": "Claude Code", "body": "Claude needs your permission", "at": "2027-01-15T08:00:00Z"])
        XCTAssertTrue(Output.session(session).contains(
            #"notification: "Claude Code" "Claude needs your permission" at 2027-01-15T08:00:00Z"#), Output.session(session))
        XCTAssertEqual(fields["last_message_at"] as? String, "2026-11-27T10:00:00.123-06:00", "as recorded")
        XCTAssertTrue(Output.session(session).contains("last message: 2026-11-27T10:00:00.123-06:00"))
        XCTAssertNil(fields["program_status"], "an agent that never reported has none")
        XCTAssertEqual(Output.opened(session), #"Opened abc · "fix coredns spread" · running, on screen"#)
        let exited = ControlSession(id: "abc", cli: .claude, project: "/p", title: "t", state: .exited, focused: false,
                                    exitStatus: 1)
        XCTAssertEqual(Output.opened(exited), #"Opened abc · "t" · exited (status 1)"#)
    }

    /// The agent's own report, as it sent it; absent values are left out.
    func testTheAgentsStatusIsReportedAsSent() async throws {
        let at = Date(timeIntervalSince1970: 1_800_000_000)
        let session = ControlSession(id: "abc", cli: .claude, project: "/p", title: "t", state: .running, focused: false,
                                     programStatus: .init(state: "blocked", kind: "permission", app: "claude-code",
                                                          message: "approve Bash: touch a.txt", at: at))
        _ = await run(["sessions", "get", "abc", "--json"], answer: ControlResponse(session: session))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((out.last ?? "").utf8)) as? [String: Any])
        XCTAssertEqual(fields["program_status"] as? [String: String], [
            "state": "blocked", "kind": "permission", "app": "claude-code", "message": "approve Bash: touch a.txt",
            "at": "2027-01-15T08:00:00Z",
        ])
        XCTAssertTrue(Output.session(session).contains(
            #"agent report: blocked (permission) "approve Bash: touch a.txt" at 2027-01-15T08:00:00Z"#),
                      Output.session(session))
        let working = ControlSession(id: "abc", cli: .codex, project: "/p", title: "t", state: .running, focused: false,
                                     programStatus: .init(state: "working", progress: 40, at: at))
        XCTAssertTrue(Output.session(working).contains("agent report: working 40% at 2027-01-15T08:00:00Z"),
                      Output.session(working))
    }

    func testTheTableMarksTheSessionOnScreen() async {
        let sessions = [
            ControlSession(id: "a", cli: .claude, project: "/p/one", title: "first", state: .exited, focused: false),
            ControlSession(id: nil, cli: .codex, project: "/p/two", title: "second", state: .running, focused: true),
        ]
        _ = await run(["sessions", "ls"], answer: ControlResponse(sessions: sessions))
        XCTAssertEqual(out.joined(separator: "\n"), """
              ID       CLI     STATE    PROJECT  TITLE
              a        claude  exited   one      first
            * pending  codex   running  two      second
            """)
    }

    // MARK: History

    private func row(_ id: String, agent: Agent = .claude, project: String?, title: String,
                     host: HostID = .local) -> HistoryRow {
        HistoryRow(member: Session(state: SessionState(
            id: id, pinned: false, archived: false, customName: nil, color: nil, generatedTitle: nil,
            lastOpenedAt: nil, joinedVia: .imported, joinedAt: nil, agent: agent, host: host,
            directory: project, directorySource: project == nil ? nil : .tab, title: title,
            lastActiveAt: Date(timeIntervalSince1970: 1_700_000_000))))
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
