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
        XCTAssertEqual(sessions[0].state, .running, "the process runs; the sidebar's attention is not a process fact")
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
        XCTAssertEqual(forced.session?.state, .running, "it says what it closed")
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

        let first = try await runBuiltCLI(["sessions", "open", id])
        XCTAssertEqual(first.trimmingCharacters(in: .newlines), "Opened \(id) · \"fix coredns spread\" · running, on screen")
        XCTAssertNotNil(app.openSessions.openTab(for: key))

        let opened = try await runBuiltCLI(["sessions", "open", id, "--json"])
        let got = try await runBuiltCLI(["sessions", "get", id, "--json"])
        XCTAssertEqual(opened, got)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(got.utf8)) as? [String: Any])
        XCTAssertEqual(fields["title"] as? String, "fix coredns spread")
        XCTAssertEqual(fields["state"] as? String, "running")
        XCTAssertEqual(fields["last_message_at"] as? String, turnDate)
        XCTAssertEqual(fields["resume_command"] as? [String], ["claude", "--resume", id])
        XCTAssertEqual(fields["transcript"] as? String, file.path)

        let fetched = try await runBuiltCLI(["sessions", "get", id])
        XCTAssertTrue(fetched.contains("state:        running, on screen"), fetched)
        XCTAssertTrue(fetched.contains("last message: \(turnDate)"), fetched)
        let listed = await ask(app, ControlRequest(.sessionsList))
        let searched = await ask(app, ControlRequest(.sessionsSearch, term: "coredns"))
        XCTAssertEqual(listed.sessions?.first?.title, "fix coredns spread")
        XCTAssertEqual(searched.sessions?.first?.title, "fix coredns spread")
    }

    /// The agent's own notification, as it sent it, whether or not its tab
    /// is on screen; a bell is not one. A relaunch starts without one.
    func testLastNotificationIsTheAgentsOwn() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        surface.simulateBell()
        let rung = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertNil(rung.session?.lastNotification)

        let before = Date()
        surface.simulateNotification(title: "Claude Code", body: "Claude needs your permission to use Bash")
        let shown = await ask(app, ControlRequest(.sessionsGet, id: id))
        let onScreen = try XCTUnwrap(shown.session?.lastNotification)
        XCTAssertEqual(onScreen.title, "Claude Code")
        XCTAssertEqual(onScreen.body, "Claude needs your permission to use Bash")
        XCTAssertGreaterThanOrEqual(onScreen.at, before)

        _ = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        surface.simulateNotification(title: "", body: "Done")
        let behind = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(behind.session?.lastNotification?.body, "Done")
        XCTAssertEqual(behind.session?.lastNotification?.title, "")
        XCTAssertEqual(behind.session?.state, .running)
    }

    /// What the agent last said about itself, as it sent it; a relaunch
    /// starts without one.
    func testTheAgentsOwnStatusIsReported() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        let none = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertNil(none.session?.programStatus)

        let before = Date()
        surface.simulateProgramStatus(.init(state: .blocked, kind: .permission, app: "claude-code",
                                            message: "approve Bash: touch a.txt"))
        let answer = await ask(app, ControlRequest(.sessionsGet, id: id))
        let reported = try XCTUnwrap(answer.session?.programStatus)
        XCTAssertEqual(reported.state, "blocked")
        XCTAssertEqual(reported.kind, "permission")
        XCTAssertEqual(reported.app, "claude-code")
        XCTAssertEqual(reported.message, "approve Bash: touch a.txt")
        XCTAssertNil(reported.progress)
        XCTAssertGreaterThanOrEqual(reported.at, before)

        surface.simulateProgramStatus(.init(state: .clear))
        let cleared = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertNil(cleared.session?.programStatus)
    }

    /// An exited process reports the status it exited with.
    func testAnExitedTabReportsItsExitStatus() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p"))
        let id = try XCTUnwrap(tab.sessionID)
        try XCTUnwrap(tab.surface as? FakeTerminalSurface).simulateExit(status: 3)
        XCTAssertTrue(tab.activity.isExited, "an early exit keeps its tab")
        let got = await ask(app, ControlRequest(.sessionsGet, id: id))
        XCTAssertEqual(got.session?.state, .exited)
        XCTAssertEqual(got.session?.exitStatus, 3)
        let running = await ask(app, ControlRequest(.sessionsList))
        XCTAssertNil(running.sessions?.first { $0.id != id }?.exitStatus)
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
        XCTAssertEqual(opened.session?.state, .running)
        XCTAssertEqual(opened.session?.title, "Host copy")
        XCTAssertEqual(opened.session?.host, host.rawValue)
        let got = await ask(app, ControlRequest(.sessionsGet, id: id, host: host.rawValue))
        XCTAssertEqual(got.session, opened.session)
        XCTAssertNil(app.openSessions.openTab(for: SessionKey(id: id, host: .local)))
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

    /// A read that hangs leaves the transcript out within the window; once
    /// it verifies, a path-only locator is reported as it is.
    func testGetReturnsTheRawLocalPathOnceItVerifies() async throws {
        let source = FakeHostSource(host: .local)
        let gate = FakeGate()
        defer { gate.open() }
        let path = "fixture-only/path-only.jsonl"
        let hint = source.write(path, agent: .claude,
                                data: Data(#"{"type":"assistant","sessionId":"path-only","message":{"content":"Proceed?"}}"#.utf8))
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .unknown }))])
        let app = model(try TempleDB.inMemory(), hosts: hosts)
        XCTAssertTrue(app.openSessions.resume(ResumeRequest(host: .local, agent: .claude, id: "path-only", locator: hint,
                                                            title: "Local session", launchDirectory: "/p")))
        source.readGate = gate
        let start = ContinuousClock.now
        let waiting = await ask(app, ControlRequest(.sessionsGet, id: "path-only"))
        XCTAssertLessThan(start.duration(to: .now), .seconds(3))
        XCTAssertGreaterThan(gate.arrivals, 0)
        XCTAssertNotNil(waiting.session)
        XCTAssertNil(waiting.session?.transcript, "not verified in time")
        gate.open()
        source.readGate = nil
        let got = await ask(app, ControlRequest(.sessionsGet, id: "path-only"))
        XCTAssertEqual(got.session?.transcript, path, "A path-only locator does not need a Foundation file URL")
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
        XCTAssertLessThan(start.duration(to: .now), .seconds(8), "within the grace a committed answer gets (10 s)")
        XCTAssertNil(opened.session, "not claimed open while the host is still deciding")
        XCTAssertEqual(opened.error?.code, .refused)
        XCTAssertEqual(opened.error?.reason, .opening)
        XCTAssertEqual(app.openSessions.activeTab?.remote?.phase, .opening)
    }

    /// A running check slower than the wait, without `--force`: the answer
    /// does not claim the session is open, and once the check finishes the
    /// tab asks.
    func testSlowCheckWithoutForceDoesNotClaimOpen() async throws {
        let host = HostID(rawValue: "mac-work")
        let id = "slow-check"
        let gate = FakeGate()
        defer { gate.open() }
        let remote = FakeRemoteHost(host.rawValue)
        remote.runningCheck = .running(.temple)
        remote.runningCheckGate = { await gate.waitUnlessCancelled() }
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", host: host)], to: db)
        let app = model(db, hosts: hosts)
        app.launchDecisionTimeout = .milliseconds(150)

        let answer = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertNil(answer.session)
        XCTAssertEqual(answer.error?.code, .refused)
        XCTAssertEqual(answer.error?.reason, .opening)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: SessionKey(id: id, host: host)))
        XCTAssertEqual(tab.remote?.phase, .opening)
        XCTAssertEqual(remote.evenIfRunningOpens, [false])
        XCTAssertTrue(remote.runs.isEmpty)

        gate.open()
        try await settle { tab.alreadyRunning != nil }
        XCTAssertEqual(tab.alreadyRunning?.check, .running(.temple))
        XCTAssertNil(tab.surface)
        XCTAssertTrue(remote.runs.isEmpty)
    }

    /// With `--force`, `evenIfRunning` is part of the launch from the start:
    /// a slow check is skipped, even a host slower than the wait never asks
    /// once it answers, and `--force` applies to that one open only.
    func testSlowOpenWithForceReachesHostFromTheStartAndDoesNotStick() async throws {
        let host = HostID(rawValue: "mac-work")
        let id = "slow-forced"
        let gate = FakeGate()
        defer { gate.open() }
        let remote = FakeRemoteHost(host.rawValue)
        remote.runningCheck = .running(.temple)
        remote.runningCheckGate = { await gate.waitUnlessCancelled() }
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", host: host)], to: db)
        let app = model(db, hosts: hosts)
        app.launchDecisionTimeout = .milliseconds(150)

        // A check slower than the wait: `--force` skips it and opens at once.
        let fast = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue, force: true))
        XCTAssertNil(fast.error)
        XCTAssertEqual(fast.session?.state, .running)
        let tab = try XCTUnwrap(app.openSessions.openTab(for: SessionKey(id: id, host: host)))
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(remote.evenIfRunningOpens, [true])
        XCTAssertEqual(remote.runs.count, 1)

        // Later open of the same tab without `--force`: `--force` did not stick.
        remote.runningCheckGate = nil
        remote.liveness = .hostRestarted
        // Off screen, so the restart doesn't resume it on its own (ADR-075).
        app.openSessions.showHome()
        try XCTUnwrap(tab.surface as? FakeTerminalSurface).simulateExit(status: 0)
        try await settle { tab.remote?.phase == .hostRestarted }
        remote.runs[0].ended = true
        let again = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertNil(again.session)
        XCTAssertEqual(again.error?.reason, .alreadyRunning)
        XCTAssertEqual(tab.alreadyRunning?.check, .running(.temple))
        XCTAssertEqual(remote.evenIfRunningOpens, [true, false])
        XCTAssertEqual(remote.runs.count, 1)

        // Even when the host itself is slower than the wait, `--force` reaches
        // it with `evenIfRunning: true`, so once it answers no question is asked.
        let slowHost = FakeGate()
        defer { slowHost.open() }
        remote.openGate = { await slowHost.waitUnlessCancelled() }
        let slowForced = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue, force: true))
        XCTAssertNil(slowForced.session)
        XCTAssertEqual(slowForced.error?.reason, .opening)
        XCTAssertEqual(remote.evenIfRunningOpens, [true, false, true])
        slowHost.open()
        try await settle { tab.hasLiveProcess }
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(remote.runs.count, 2)
    }

    /// `--force` on a session Temple already has a live run for attaches to
    /// that run; local sessions with and without `--force` keep their rules.
    func testForceAttachesToAnExistingRunAndPreservesLocalSessions() async throws {
        let host = HostID(rawValue: "mac-work")
        let id = "live-run"
        let remote = FakeRemoteHost(host.rawValue)
        remote.runs = [.init(handle: "kept", sessionID: id, resume: true)]
        remote.runningCheck = .running(.temple)
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", host: host),
                      Fixture.row("local-running", project: "/p")], to: db)
        let app = model(db, hosts: hosts)

        let attached = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue, force: true))
        XCTAssertEqual(attached.session?.state, .running)
        let remoteTab = try XCTUnwrap(app.openSessions.openTab(for: SessionKey(id: id, host: host)))
        XCTAssertEqual(remoteTab.remote?.handle, "kept", "attached to Temple's run, not a second one")
        XCTAssertEqual(remote.runs.count, 1)

        var localChecks = 0
        app.openSessions.runningHere = { _, _, _ in localChecks += 1; return .running(.app("Ghostty")) }
        let localRefused = await ask(app, ControlRequest(.sessionsOpen, id: "local-running"))
        XCTAssertNil(localRefused.session)
        XCTAssertEqual(localRefused.error?.reason, .alreadyRunning)
        XCTAssertEqual(localChecks, 1)

        let localForced = await ask(app, ControlRequest(.sessionsOpen, id: "local-running", force: true))
        XCTAssertEqual(localForced.session?.state, .running)
        XCTAssertEqual(localChecks, 1, "--force skips the local check on that open too")
    }

    /// The open that would have put a second agent on a session running in
    /// the host's own Temple (Mentes 2ab8cce1): refused with where it runs,
    /// the tab asks, and `--force` is the person's yes.
    func testOpenRefusesASessionAlreadyRunningThereUnlessForced() async throws {
        let host = HostID(rawValue: "mac-work")
        let id = "running-there"
        let remote = FakeRemoteHost(host.rawValue)
        remote.runningCheck = .running(.temple)
        let hosts = HostRegistry(entries: Fixture.hostsWithoutFolderEvidence().entries + [
            .init(source: FakeHostSource(host: host), launcher: remote),
        ])
        let db = try TempleDB.inMemory()
        Fixture.join([Fixture.row(id, project: "/p", host: host)], to: db)
        let app = model(db, hosts: hosts)

        let refused = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue))
        XCTAssertNil(refused.session)
        XCTAssertEqual(refused.error?.code, .refused)
        XCTAssertEqual(refused.error?.reason, .alreadyRunning)
        XCTAssertEqual(refused.error?.message, "This session is already running in Temple on mac-work. Opening it in this tab too "
            + "starts a second agent on the same conversation and files. A tab for it is open in Temple, where you can choose; --force opens it anyway.")
        let tab = try XCTUnwrap(app.openSessions.openTab(for: SessionKey(id: id, host: host)))
        XCTAssertEqual(tab.alreadyRunning?.check, .running(.temple))
        XCTAssertNil(tab.surface)
        XCTAssertTrue(remote.runs.isEmpty)

        let forced = await ask(app, ControlRequest(.sessionsOpen, id: id, host: host.rawValue, force: true))
        XCTAssertEqual(forced.session?.state, .running)
        XCTAssertNil(tab.alreadyRunning)
        XCTAssertEqual(remote.runs.count, 1)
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

    /// `sessions.focused` answers only while a session's terminal has the
    /// keyboard: not with no tab, not while Temple is in the background or a
    /// field has it, not under an overlay. It never names another tab.
    func testSessionsFocusedAnswersOnlyWhileATerminalHasTheKeyboard() async throws {
        let app = model(try TempleDB.inMemory())
        let none = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertEqual(none.error?.code, .notFound)

        let other = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/other"))
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/abra"))
        let unfocused = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertEqual(unfocused.error?.code, .notFound, "no window has the keyboard in a test")

        app.terminalHasKeyboard = { $0 === tab }
        let answer = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertEqual(answer.session?.id, tab.sessionID)
        XCTAssertEqual(answer.session?.project, "/p/abra")
        XCTAssertEqual(answer.session?.focused, true)
        XCTAssertNil(answer.screenLines, "the screen only when asked")

        app.tabSwitcherPresented = true
        let underOverlay = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertEqual(underOverlay.error?.code, .notFound)
        app.tabSwitcherPresented = false

        app.openSessions.activate(other)
        let moved = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertEqual(moved.error?.code, .notFound, "the active tab's terminal does not have the keyboard")

        for request in [ControlRequest(.sessionsFocused, id: other.sessionID),
                        ControlRequest(.sessionsFocused, host: "box")] {
            let named = await ask(app, request)
            XCTAssertEqual(named.error?.code, .invalid)
            XCTAssertNil(named.session)
        }
    }

    /// With `screen`, every non-blank line the terminal shows, within the
    /// socket's bound; the newest kept, and of one huge line, its end.
    func testSessionsFocusedReturnsTheScreenWhenAsked() async throws {
        let app = model(try TempleDB.inMemory())
        let tab = app.openSessions.newSession(agent: .claude, project: Fixture.key("/p/abra"))
        app.terminalHasKeyboard = { $0 === tab }
        let surface = try XCTUnwrap(tab.surface as? FakeTerminalSurface)
        surface.screen = ["line 1", "line 2", "running oxlint on core.py", "prompt>"]

        let answer = await ask(app, ControlRequest(.sessionsFocused, screen: true))
        XCTAssertEqual(answer.screenLines, surface.screen)
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(answer)) as? [String: Any])
        XCTAssertEqual(Set(wire.keys), ["version", "session", "screen_lines"])
        let quiet = await ask(app, ControlRequest(.sessionsFocused, screen: false))
        let quietWire = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(quiet)) as? [String: Any])
        XCTAssertEqual(Set(quietWire.keys), ["version", "session"])

        surface.screen = (0..<50).map { "line-\($0)-" + String(repeating: "あ", count: 2000) }
        let dense = await ask(app, ControlRequest(.sessionsFocused, screen: true))
        let lines = try XCTUnwrap(dense.screenLines)
        XCTAssertLessThan(try ControlProtocol.encoder().encode(dense).count, 72 * 1024)
        XCTAssertEqual(lines.last, surface.screen.last, "the newest line is kept")

        let huge = String(repeating: "x", count: 200_000) + " the cursor"
        surface.screen = ["older", huge]
        let hugeAnswer = await ask(app, ControlRequest(.sessionsFocused, screen: true))
        let one = try XCTUnwrap(hugeAnswer.screenLines)
        XCTAssertEqual(one.count, 1)
        XCTAssertTrue(one[0].hasSuffix(" the cursor"))
        XCTAssertLessThanOrEqual(one[0].utf8.count, AppModel.maxScreenBytes)
    }

    /// A pending Codex session says `"id": null` on the wire, as `get` does.
    func testSessionsFocusedKeepsAPendingID() async throws {
        let app = model(try TempleDB.inMemory())
        let pending = app.openSessions.newSession(agent: .codex, project: Fixture.key("/p/b"))
        XCTAssertNil(pending.sessionID)
        app.terminalHasKeyboard = { $0 === pending }
        let answer = await ask(app, ControlRequest(.sessionsFocused))
        let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: ControlProtocol.encoder().encode(answer)) as? [String: Any])
        let session = try XCTUnwrap(wire["session"] as? [String: Any])
        XCTAssertTrue(session["id"] is NSNull, "a pending session's id is null, not missing")
    }

    /// The transcript is the one the engine verified, reported without
    /// reading it again: a read that hangs does not hold the answer.
    func testSessionsFocusedReportsTheEngineVerifiedTranscriptWithoutReading() async throws {
        let id = "21111111-2222-4333-8444-555555555555"
        let store = root.appendingPathComponent("claude")
        let project = root.appendingPathComponent("project")
        let folder = store.appendingPathComponent(project.path.replacingOccurrences(of: "/", with: "-"))
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("\(id).jsonl")
        let turn = #"{"type":"user","sessionId":"\#(id)","cwd":"\#(project.path)","timestamp":"2026-12-01T10:00:00Z","message":{"content":"Check the deployment."}}"#
        try Data(turn.utf8).write(to: file)
        let db = try TempleDB.inMemory()
        try db.join(sessionID: id, via: .imported, agent: .claude, locator: TranscriptLocator(localURL: file),
                    core: SessionCore(directory: project.path, directorySource: .transcript, title: "first prompt"))
        let source = LocalSessionSource(stores: [ClaudeSessionStore(root: store)], monitorChanges: false)
        let hosts = HostRegistry(entries: [.init(source: source, launcher: LocalHostLauncher(folderEvidence: { _ in .exists }))])
        let app = model(db, hosts: hosts)
        let opened = await ask(app, ControlRequest(.sessionsOpen, id: id))
        XCTAssertNil(opened.error, opened.error?.message ?? "")
        let tab = try XCTUnwrap(app.openSessions.openTab(forSessionID: id))
        app.terminalHasKeyboard = { $0 === tab }

        var transcript: String?
        let deadline = Date().addingTimeInterval(5)
        while transcript == nil, Date() < deadline {
            transcript = await ask(app, ControlRequest(.sessionsFocused)).session?.transcript
            if transcript == nil { try? await Task.sleep(for: .milliseconds(20)) }
        }
        XCTAssertEqual(transcript, file.path, "the engine's verified transcript")

        // Gone from disk now: the answer reports what the engine verified,
        // without reading the file again to answer.
        try FileManager.default.removeItem(at: file)
        let start = ContinuousClock.now
        let answer = await ask(app, ControlRequest(.sessionsFocused))
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(100))
        XCTAssertEqual(answer.session?.transcript, file.path)
    }

    private func settle(_ condition: () throws -> Bool) async rethrows {
        let deadline = Date().addingTimeInterval(3)
        while try !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }
}
