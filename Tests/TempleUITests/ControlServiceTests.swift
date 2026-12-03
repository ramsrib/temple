import XCTest
@testable import TempleCore
@testable import TempleUI
@testable import TempleLocalHost
import TempleTestSupport

/// The app's side of the command line (ADR-034): it answers from the open
/// tabs and acts through the app's own calls, guards included.
@MainActor
final class ControlServiceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/temple-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: root) }

    private func model(_ db: TempleDB, hosts: HostRegistry? = nil) -> AppModel {
        let app = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(), database: db,
                           settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                           hostRegistry: hosts ?? Fixture.hostsWithoutFolderEvidence())
        app.start()
        return app
    }

    private func ask(_ app: AppModel, _ request: ControlRequest) async -> ControlResponse {
        await app.handleControl(request)
    }

    func testListsOpenTabsByProjectWithWhatEachIsDoing() async throws {
        let app = model(try TempleDB.inMemory())
        let a = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/a"))
        let pending = app.openSessions.newSession(agent: .codex, project: Fixture.key("/p/b"))
        let a2 = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/a"))
        a.activity = .needsAttention

        let sessionsAnswer = await ask(app, ControlRequest(.sessionsList))
        let sessions = try XCTUnwrap(sessionsAnswer.sessions)
        XCTAssertEqual(sessions.map(\.id), [a.sessionID, a2.sessionID, nil], "grouped by project, then strip order")
        XCTAssertEqual(sessions[0].state, .attention)
        XCTAssertEqual(sessions[2].cli, .codex)
        XCTAssertNil(pending.sessionID, "a new Codex session is pending until its rollout appears")
        XCTAssertEqual(sessions.filter(\.focused).map(\.id), [a2.sessionID])

        let projectsAnswer = await ask(app, ControlRequest(.projectsList))
        let projects = try XCTUnwrap(projectsAnswer.projects)
        XCTAssertEqual(projects.map(\.path), ["/p/a", "/p/b"])
        XCTAssertEqual(projects.map(\.sessions), [2, 1])
        XCTAssertEqual(projects.filter(\.focused).map(\.path), ["/p/a"])

        let codex = await ask(app, ControlRequest(.sessionsList, cli: .codex)).sessions
        XCTAssertEqual(codex?.count, 1)
        let inA = await ask(app, ControlRequest(.sessionsList, directory: "/p/a")).sessions
        XCTAssertEqual(inA?.count, 2)
        let project = await ask(app, ControlRequest(.projectsGet, directory: "/p/b"))
        XCTAssertEqual(project.project?.sessions, 1)
        XCTAssertEqual(project.sessions?.count, 1)
        let none = await ask(app, ControlRequest(.projectsGet, directory: "/p/none"))
        XCTAssertEqual(none.error?.code, .notFound)
    }

    func testARestoredChipSaysSo() async throws {
        let db = try TempleDB.inMemory()
        let first = model(db)
        let background = first.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let onScreen = first.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let backgroundID = try XCTUnwrap(background.sessionID), onScreenID = try XCTUnwrap(onScreen.sessionID)
        first.openSessions.prepareForQuit()
        let second = model(db)
        let sessions = await ask(second, ControlRequest(.sessionsList)).sessions
        XCTAssertEqual(sessions?.first { $0.id == backgroundID }?.state, .restored, "not started until it is shown")
        XCTAssertNotEqual(sessions?.first { $0.id == onScreenID }?.state, .restored, "the tab on screen starts")
    }

    func testCloseRefusesAWorkingAgentUnlessForced() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        tab.activity = .running

        let refused = await ask(app, ControlRequest(.sessionsClose, id: id))
        XCTAssertEqual(refused.error?.code, .refused)
        XCTAssertNotNil(app.openSessions.openTab(forSessionID: id), "nothing closed")

        let closed = await ask(app, ControlRequest(.sessionsClose, id: id, force: true))
        XCTAssertEqual(closed.session?.id, id)
        XCTAssertNil(app.openSessions.openTab(forSessionID: id))

        let again = await ask(app, ControlRequest(.sessionsClose, id: id))
        XCTAssertEqual(again.error?.code, .notFound)
    }

    func testAnIdleAgentClosesWithoutForce() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        tab.activity = .idle
        let id = try XCTUnwrap(tab.sessionID)
        let answer1 = await ask(app, ControlRequest(.sessionsClose, id: id))
        XCTAssertNil(answer1.error)
        XCTAssertNil(app.openSessions.openTab(forSessionID: id))
    }

    /// The CLI's close of a tab on this Mac is v0.5.2's: a running agent
    /// is refused without --force, however quiet and untouched (the early
    /// rest rule is for tabs on a host), and nothing about the tab changes.
    func testALocalCloseRefusesARunningAgentAsBeforeRemote() async throws {
        let app = model(try TempleDB.inMemory())
        app.openSessions.titleQuietWindow = 0.05
        let quiet = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let quietID = try XCTUnwrap(quiet.sessionID)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(quiet.activity, .running)
        let refused = await ask(app, ControlRequest(.sessionsClose, id: quietID))
        XCTAssertEqual(refused.error?.code, .refused, "booted and quiet, still working to the CLI")
        XCTAssertEqual(quiet.activity, .running, "refusing changed nothing")
        XCTAssertNotNil(app.openSessions.openTab(forSessionID: quietID))
        let forced = await ask(app, ControlRequest(.sessionsClose, id: quietID, force: true))
        XCTAssertNil(forced.error)
        XCTAssertEqual(forced.session?.state, .starting, "it says what it closed: booted, given nothing")
    }

    func testGetGivesTheResumeCommand() async throws {
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("m-1", project: "/p")], to: db)
        let app = model(db)
        try await settle { !app.sessions.isEmpty }
        app.openSession(id: "m-1")
        let id = "m-1"
        let session = await ask(app, ControlRequest(.sessionsGet, id: id)).session
        XCTAssertEqual(session?.resumeCommand, ["claude", "--resume", id])
        let answer2 = await ask(app, ControlRequest(.sessionsList))
        XCTAssertNil(answer2.sessions?.first?.resumeCommand, "list omits resume details")
        let answer3 = await ask(app, ControlRequest(.sessionsGet, id: "nope"))
        XCTAssertEqual(answer3.error?.code, .notFound)
    }

    func testSearchRanksOpenSessionsOnly() async throws {
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("open-1", project: "/p", title: "fix the keychain prompt"),
                      Fixture.row("closed-1", project: "/p", title: "keychain prompt, closed")], to: db)
        let app = model(db)
        app.openSession(id: "open-1")
        try await settle { app.openSessions.openTab(forSessionID: "open-1") != nil }
        let found = await ask(app, ControlRequest(.sessionsSearch, term: "keychain")).sessions
        XCTAssertEqual(found?.map(\.id), ["open-1"])
        let answer4 = await ask(app, ControlRequest(.sessionsSearch, term: "  "))
        XCTAssertEqual(answer4.error?.code, .invalid)
    }

    func testNewKeepsTheSpellingTempleAlreadyHasForTheFolder() async throws {
        let folder = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let known = folder.path  // /private/tmp/…
        let other = known.replacingOccurrences(of: "/private/tmp/", with: "/tmp/")
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("known", project: known)], to: db)
        let app = model(db)
        try await settle { !app.sessions.isEmpty }

        let started = await ask(app, ControlRequest(.sessionsNew, directory: other, cli: .codex)).session
        XCTAssertEqual(started?.project, known)
        XCTAssertEqual(started?.cli, .codex)
        XCTAssertNil(started?.id, "a Codex session is pending")
        XCTAssertEqual(app.openSessions.activeTab?.projectPath, known)

        let missing = await ask(app, ControlRequest(.sessionsNew, directory: root.appendingPathComponent("gone").path))
        XCTAssertEqual(missing.error?.code, .notFound)
    }

    func testNewUsesTheDefaultCLIWhenNoneIsNamed() async throws {
        let app = model(try TempleDB.inMemory())
        app.settings.defaultAgent = .codex
        let started = await ask(app, ControlRequest(.sessionsNew, directory: root.path)).session
        XCTAssertEqual(started?.cli, .codex)
    }

    func testOpenResumesAMemberAndFocusesAnOpenOne() async throws {
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("m-1", project: "/p", title: "member")], to: db)
        let app = model(db)
        try await settle { !app.sessions.isEmpty }

        let opened = await ask(app, ControlRequest(.sessionsOpen, id: "m-1"))
        XCTAssertEqual(opened.session?.id, "m-1")
        let tab = try XCTUnwrap(app.openSessions.openTab(forSessionID: "m-1"))
        let other = app.openSessions.newSession(agent: .claude, project: Fixture.key("/q"))
        XCTAssertEqual(app.openSessions.activeTabID, other.id)

        _ = await ask(app, ControlRequest(.sessionsOpen, id: "m-1"))
        XCTAssertEqual(app.openSessions.activeTabID, tab.id, "an open session is focused, not opened twice")
        XCTAssertEqual(app.openSessions.tabs.filter { $0.sessionID == "m-1" }.count, 1)
    }

    func testOpenRefusesAMemberThatCannotResumeAndChangesNothing() async throws {
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("no-folder", project: nil)], to: db)
        let app = model(db)
        try await settle { !app.sessions.isEmpty }
        let response = await ask(app, ControlRequest(.sessionsOpen, id: "no-folder"))
        XCTAssertEqual(response.error?.code, .refused)
        XCTAssertTrue(app.openSessions.tabs.filter { $0.kind == .session }.isEmpty)
    }

    /// A session Temple has never seen is found the way History finds it,
    /// and joins as opened.
    func testOpenFindsASessionOutsideTempleInTheStores() async throws {
        let store = root.appendingPathComponent("claude")
        let project = root.appendingPathComponent("proj")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let id = "11111111-2222-4333-8444-555555555555"
        let folder = store.appendingPathComponent(project.path.replacingOccurrences(of: "/", with: "-"))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let line = #"{"type":"user","message":{"role":"user","content":"outside work"},"cwd":"\#(project.path)","timestamp":"2026-10-13T19:34:06.726Z","sessionId":"\#(id)"}"#
        try Data((line + "\n").utf8).write(to: folder.appendingPathComponent("\(id).jsonl"))
        let source = LocalSessionSource(stores: [ClaudeSessionStore(root: store)], debounceInterval: 0.01, monitorChanges: false)
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .exists }))])
        let db = try TempleDB.inMemory()
        let app = model(db, hosts: hosts)

        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id))
        XCTAssertNil(opened.error, opened.error?.message ?? "")
        XCTAssertEqual(opened.session?.project, project.path)
        XCTAssertNotNil(app.openSessions.openTab(forSessionID: id))

        let unknown = await ask(app, ControlRequest(.sessionsOpen, id: "99999999-0000-4000-8000-000000000000"))
        XCTAssertEqual(unknown.error?.code, .notFound)
    }

    func testBuiltCLIReportsStoredNameAndTranscriptDetailsOverTheSocket() async throws {
        let id = "11111111-2222-4333-8444-555555555555"
        let key = SessionKey(id: id, host: .local)
        let store = root.appendingPathComponent("claude")
        let project = root.appendingPathComponent("project")
        let folder = store.appendingPathComponent(project.path.replacingOccurrences(of: "/", with: "-"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(id).jsonl")
        let turnDate = Date().addingTimeInterval(-5 * 86_400 - 60).formatted(.iso8601)
        let turns = [
            #"{"type":"user","sessionId":"\#(id)","cwd":"\#(project.path)","timestamp":"\#(turnDate)","message":{"content":"Check the deployment."}}"#,
            #"{"type":"assistant","sessionId":"\#(id)","timestamp":"\#(turnDate)","message":{"content":"I checked the deployment. Want me to run it?"}}"#,
        ].joined(separator: "\n")
        try Data(turns.utf8).write(to: file)
        let db = try TempleDB.inMemory()
        try db.join(sessionID: id, via: .imported, agent: .claude, locator: TranscriptLocator(localURL: file),
                    core: SessionCore(directory: project.path, directorySource: .transcript, title: "first prompt"))
        try db.setTitle("fix coredns spread", sessionID: id, host: .local)
        let source = LocalSessionSource(stores: [ClaudeSessionStore(root: store)], monitorChanges: false)
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .exists }))])
        let app = model(db, hosts: hosts)
        let server = try ControlServer.start(at: ControlSocket.url(in: root)) { request, commit in
            await app.handleControl(request, commit: commit)
        }.get()
        defer { server.stop() }

        // Resumed and given nothing to do: starting, not "running".
        let first = try await runBuiltCLI(["sessions", "open", id])
        XCTAssertTrue(first.hasPrefix("Opened \(id) · \"fix coredns spread\" · starting, on screen · last active "), first)
        XCTAssertTrue(first.contains("\nasks: \"I checked the deployment. Want me to run it?\""), first)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: key))
        XCTAssertEqual(tab.activity, .running, "the app's own reading is unchanged")
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)

        // A title the terminal is given becomes the stored title once kept,
        // as the sidebar shows it: the command line reports that name.
        surface.simulateTitle("need user response")
        app.overlay.flushPendingTitles()
        let kept = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(kept.session?.title, "need user response")
        XCTAssertNil(kept.session?.terminalTitle)
        XCTAssertEqual(kept.session?.state, .starting)

        // A renamed session keeps its name, and the terminal's title is apart.
        try db.setCustomName("fix coredns spread", sessionID: id, host: .local)
        let opened = try await runBuiltCLI(["sessions", "open", id, "--json"])
        let got = try await runBuiltCLI(["sessions", "get", id, "--json"])
        XCTAssertEqual(opened, got)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(got.utf8)) as? [String: Any])
        XCTAssertEqual(fields["title"] as? String, "fix coredns spread")
        XCTAssertEqual(fields["terminal_title"] as? String, "need user response")
        XCTAssertEqual(fields["state"] as? String, "starting")
        XCTAssertEqual(fields["last_active"] as? String, turnDate)
        XCTAssertEqual(fields["last_question"] as? String, "I checked the deployment. Want me to run it?")
        XCTAssertEqual(fields["resume_command"] as? [String], ["claude", "--resume", id])
        XCTAssertEqual(fields["transcript"] as? String, file.path)

        let fetched = try await runBuiltCLI(["sessions", "get", id])
        XCTAssertTrue(fetched.contains("terminal:    need user response"), fetched)
        XCTAssertTrue(fetched.contains("state:       starting, on screen"), fetched)
        XCTAssertTrue(fetched.contains("asks:        \"I checked the deployment. Want me to run it?\""), fetched)
        // The CLI's process can have a different locale from XCTest.
        let activityLabel = "last active:"
        let activityLine = try XCTUnwrap(fetched.split(separator: "\n").first { $0.hasPrefix(activityLabel) })
        let relative = activityLine.dropFirst(activityLabel.count).trimmingCharacters(in: .whitespaces)
        XCTAssertFalse(relative.isEmpty)
        XCTAssertTrue(first.contains(" · last active \(relative)\n"), first)
        let listed = await ask(app, ControlRequest(.sessionsList))
        let searched = await ask(app, ControlRequest(.sessionsSearch, term: "coredns"))
        XCTAssertEqual(listed.sessions?.first?.title, "fix coredns spread")
        XCTAssertEqual(searched.sessions?.first?.title, "fix coredns spread")

        surface.simulateTitle("claude: project")
        let placeholder = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(placeholder.session?.title, "fix coredns spread")
        XCTAssertNil(placeholder.session?.terminalTitle)

        // Input since the spawn is work given: running again.
        surface.simulateSubmitInput()
        let working = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(working.session?.state, .running)
    }

    func testLastActiveNeverComesFromTemplesActivityClock() async throws {
        let host = HostID(rawValue: "box")
        let id = "no-transcript"
        let before = Date(timeIntervalSince1970: 1_790_000_000)
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: FakeRemoteHost(host.rawValue)),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", title: "Old session", updated: before.timeIntervalSince1970,
                                  host: host)], to: db)
        let app = model(db, hosts: hosts)
        let key = SessionKey(id: id, host: host)

        // No transcript to read, and the open's spawn moved Temple's clock:
        // neither open nor get reports a time.
        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertNotNil(opened.session)
        XCTAssertNil(opened.session?.lastActive)
        XCTAssertGreaterThan(try XCTUnwrap(app.overlay.rows[key]?.lastActiveAt), before)
        let got = await ask(app, ControlRequest(.sessionsGet, id: id, host: host.rawValue))
        XCTAssertEqual(got.session, opened.session)

        // Input of any kind since, a lone key or a submitted prompt, moves
        // Temple's clock and the state, never `last_active`: only a
        // transcript says when the conversation moved.
        let surface = try XCTUnwrap(app.openSessions.openTab(for: key)?.surface as? FakeTerminalSurface)
        surface.simulateInput()
        let typed = await ask(app, ControlRequest(.sessionsGet, id: id, host: host.rawValue))
        XCTAssertNil(typed.session?.lastActive)
        surface.simulateSubmitInput()
        let working = await ask(app, ControlRequest(.sessionsGet, id: id, host: host.rawValue))
        XCTAssertEqual(working.session?.state, .running)
        XCTAssertNil(working.session?.lastActive)
    }

    func testOpenWaitsForTheNamedHostsTabState() async throws {
        let host = HostID(rawValue: "box")
        let id = "copied-session"
        let remote = FakeRemoteHost(host.rawValue)
        remote.openGate = { try? await Task.sleep(for: .milliseconds(100)) }
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", title: "Local copy"),
                      Fixture.row(id, project: "/p", title: "Host copy", host: host)], to: db)
        let app = model(db, hosts: hosts)

        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertEqual(opened.session?.state, .starting)
        XCTAssertEqual(opened.session?.title, "Host copy")
        XCTAssertEqual(opened.session?.host, host.rawValue)
        XCTAssertNil(opened.session?.lastQuestion, "a host that cannot supply a tail still opens")
        let got = await ask(app, ControlRequest(.sessionsGet, id: id, host: host.rawValue))
        XCTAssertEqual(got.session, opened.session)
        XCTAssertNil(app.openSessions.openTab(for: SessionKey(id: id, host: .local)))
    }

    func testPeerResumeHintCannotReportADifferentSessionsQuestion() async throws {
        let host = HostID(rawValue: "box")
        let source = FakeHostSource(host: host)
        let answerTime = try Date.ISO8601FormatStyle().parse("2026-10-01T10:00:00Z")
        let bytes = Data(#"{"type":"assistant","sessionId":"B","timestamp":"2026-10-01T10:00:00Z","message":{"content":"This is B. Should I proceed?"}}"#.utf8)
        let hint = source.write("/history/A.jsonl", agent: .claude, data: bytes)
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: source, launcher: FakeRemoteHost(host.rawValue)),
        ])
        let app = model(try TempleDB.inMemory(), hosts: hosts)
        // Peer History hands its recorded locator to this resume path.
        XCTAssertTrue(app.openSessions.resume(ResumeRequest(host: host, agent: .claude, id: "A", locator: hint,
                                                            title: "Session A", launchDirectory: "/p")))
        let key = SessionKey(id: "A", host: host)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: key))
        XCTAssertEqual(tab.transcriptHint, hint)
        try await settle { tab.hasLiveProcess }
        for verb: ControlRequest.Command in [.sessionsGet, .sessionsOpen] {
            let response = await ask(app, ControlRequest(verb, id: key.id, host: host.rawValue))
            let session = try XCTUnwrap(response.session)
            XCTAssertEqual(session.title, "Session A")
            XCTAssertNil(session.lastQuestion)
            XCTAssertNotEqual(session.lastActive, answerTime)
        }
    }

    func testOpenReportsATabThatDisappearsDuringReconnect() async throws {
        let host = HostID(rawValue: "box")
        let key = SessionKey(id: "ended-session", host: host)
        let gate = FakeGate()
        defer { gate.open() }
        let remote = FakeRemoteHost(host.rawValue)
        remote.reattachGate = { await gate.waitUnlessCancelled() }
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(key.id, project: "/p", host: host)], to: db)
        let app = model(db, hosts: hosts)
        let first = await ask(app, ControlRequest(.sessionsOpen, id: key.id, host: host.rawValue))
        XCTAssertNotNil(first.session)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: key))
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        remote.clientExitStatus = 255
        surface.simulateExit(status: 0)
        try await settle { !remote.reattaches.isEmpty }
        XCTAssertEqual(tab.remote?.phase, .opening)

        app.openSessions.showHome()
        let request = Task { await ask(app, ControlRequest(.sessionsOpen, id: key.id, host: host.rawValue)) }
        try await settle { app.openSessions.activeTab === tab }
        remote.runs[0].ended = true
        gate.open()

        let response = await request.value
        XCTAssertNil(response.session)
        XCTAssertEqual(response.error?.code, .notFound)
        XCTAssertTrue(response.error?.message.contains("temple history get \(key.id) --host box") == true)
        XCTAssertNil(app.openSessions.openTab(for: key))
        let got = await ask(app, ControlRequest(.sessionsGet, id: key.id, host: host.rawValue))
        XCTAssertEqual(got.error?.code, .notFound)
    }

    func testGetReturnsTheRawLocalPathWhenATailTimesOut() async throws {
        let source = FakeHostSource(host: .local)
        let gate = FakeGate()
        source.tailGate = gate
        defer { gate.open() }
        let path = "fixture-only/path-only.jsonl"
        let hint = source.write(path, agent: .claude,
                                data: Data(#"{"type":"assistant","sessionId":"path-only","message":{"content":"Proceed?"}}"#.utf8))
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .unknown }))])
        let app = model(try TempleDB.inMemory(), hosts: hosts)
        XCTAssertTrue(app.openSessions.resume(ResumeRequest(host: .local, agent: .claude, id: "path-only", locator: hint,
                                                            title: "Local session", launchDirectory: "/p")))
        let start = ContinuousClock.now
        let got = await ask(app, ControlRequest(.sessionsGet, id: "path-only"))
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        XCTAssertEqual(gate.arrivals, 1)
        XCTAssertEqual(got.session?.transcript, path, "A path-only locator does not need a Foundation file URL")
        XCTAssertNil(got.session?.lastQuestion)
    }

    func testOpeningAntigravityUsesTheConversationsSummaryTime() async throws {
        let id = "502dbaf1-4ae5-4f7c-ab0f-53dfb69d6efd"
        let modified = Date().addingTimeInterval(-5 * 86_400).formatted(.iso8601)
        let oldActivity = try Date.ISO8601FormatStyle().parse(modified)
        let record = AntigravityFormat.Record(ids: [id], summary: .init(title: "Old conversation",
            workspaceURIs: "[\"file:///p\"]", parent: "", stepCount: 2, lastModified: modified), firstUserStep: nil)
        let source = FakeHostSource(host: .local)
        let locator = source.write("/agy/conversations/\(id).db", agent: .antigravity, data: record.encoded(),
                                   modifiedAt: Date())
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .exists }))])
        let db = try TempleDB.inMemory()
        try db.join(sessionID: id, via: .imported, agent: .antigravity, locator: locator,
                    core: SessionCore(directory: "/p", directorySource: .transcript, title: "Old conversation"))
        let app = model(db, hosts: hosts)

        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id))
        XCTAssertEqual(opened.session?.lastActive, oldActivity)
        XCTAssertNil(opened.session?.lastQuestion)
        let got = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(got.session?.lastActive, oldActivity)
        XCTAssertNil(got.session?.lastQuestion)
        XCTAssertGreaterThan(try XCTUnwrap(app.overlay.rows[SessionKey(id: id, host: .local)]?.lastActiveAt), oldActivity)
    }

    func testOpenReturnsEvenWhenTheHostKeepsPreparingTheTab() async throws {
        let host = HostID(rawValue: "box")
        let id = "slow-session"
        let gate = FakeGate()
        defer { gate.open() }
        let remote = FakeRemoteHost(host.rawValue)
        remote.openGate = { await gate.waitUnlessCancelled() }
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", title: "Slow session", host: host)], to: db)
        let app = model(db, hosts: hosts)
        let start = ContinuousClock.now
        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        XCTAssertEqual(opened.session?.title, "Slow session")
        XCTAssertEqual(opened.session?.state, .restored)
        XCTAssertNil(opened.session?.lastQuestion)
        XCTAssertEqual(app.openSessions.activeTab?.remote?.phase, .opening)
    }

    private func runBuiltCLI(_ arguments: [String]) async throws -> String {
        let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("temple")
        let environment = ["TEMPLE_STATE_DIR": root.path, "TEMPLE_CLAUDE_ROOT": root.appendingPathComponent("claude").path,
                           "TEMPLE_CODEX_ROOT": root.appendingPathComponent("codex").path,
                           "TEMPLE_ANTIGRAVITY_ROOT": root.appendingPathComponent("antigravity").path]
        return try await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0, text)
            return text
        }.value
    }

    func testNothingChangesOnceQuitting() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        tab.activity = .idle
        app.openSessions.prepareForQuit()
        for request in [ControlRequest(.sessionsClose, id: id, force: true), ControlRequest(.sessionsOpen, id: id),
                        ControlRequest(.sessionsNew, directory: root.path)] {
            let answer = await ask(app, request)
            XCTAssertEqual(answer.error?.code, .refused, "\(request.command)")
        }
        XCTAssertEqual(app.openSessions.tabs.filter { $0.kind == .session }.count, 1)
        let listed = await ask(app, ControlRequest(.sessionsList))
        XCTAssertEqual(listed.sessions?.count, 1, "reads still answer")
    }

    /// A restored chip opens as clicking it does, whatever its row knows.
    func testOpeningARestoredChipFocusesIt() async throws {
        let db = try TempleDB.inMemory()
        let first = model(db)
        let background = first.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        _ = first.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(background.sessionID)
        first.openSessions.prepareForQuit()
        let second = model(db)
        let answer = await ask(second, ControlRequest(.sessionsOpen, id: id))
        XCTAssertEqual(answer.session?.id, id)
        XCTAssertEqual(answer.session?.focused, true)
        XCTAssertEqual(second.openSessions.activeTab?.sessionID, id)
    }

    /// History's rule, not one of our own: Temple archived it because its
    /// folder went, and History would not open it either.
    func testOpenRefusesWhatHistoryWouldNotOpen() async throws {
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row("gone", project: "/p/gone")], to: db)
        let state = try XCTUnwrap(try db.sessionState("gone"))
        let ref = MembershipRef(id: "gone", host: .local, incarnation: try XCTUnwrap(state.incarnation))
        _ = try db.autoArchive([AutoArchiveEntry(ref: ref, reason: .folderMissing, directory: "/p/gone")],
                               idleBefore: .distantFuture)
        let app = model(db)
        try await settle { app.sessions.contains { $0.sessionID == "gone" && $0.state.archived } }
        let answer = await ask(app, ControlRequest(.sessionsOpen, id: "gone"))
        XCTAssertEqual(answer.error?.code, .refused)
        XCTAssertEqual(answer.error?.message, "The folder it ran in is gone.")
        XCTAssertTrue(app.openSessions.tabs.filter { $0.kind == .session }.isEmpty)
    }

    /// The deadline answered first: the request changes nothing.
    func testAnExpiredRequestChangesNothing() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        tab.activity = .idle
        let id = try XCTUnwrap(tab.sessionID)
        for request in [ControlRequest(.sessionsNew, directory: root.path), ControlRequest(.sessionsClose, id: id),
                        ControlRequest(.sessionsOpen, id: id)] {
            let commit = ControlCommit()
            _ = commit.expire()
            _ = await app.handleControl(request, commit: commit)
        }
        XCTAssertEqual(app.openSessions.tabs.filter { $0.kind == .session }.map(\.sessionID), [id])
    }

    func testTheServerIsTheAppsAlone() throws {
        let app = model(try TempleDB.inMemory())
        app.startControlServer()
        XCTAssertNil(app.controlServer, "a model on an in-memory database opens no socket")
    }

    private func settle(_ condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(3)
        while try !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
