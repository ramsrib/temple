import AppKit
import TempleCore

/// The running app's side of the `temple` command line (ADR-034). Every
/// answer describes the open tabs, with details from their rows and
/// transcripts. Every action goes through the app's own UI calls and guards.
extension AppModel {
    /// Listens for the command line. The app's alone: `StartupRootView` calls
    /// it, so a model built by a test or a tool never opens a socket, and a
    /// model on an in-memory database has no state directory to put one in.
    public func startControlServer() {
        guard controlServer == nil, let directory = databaseDirectory else { return }
        let url = ControlSocket.url(in: directory)
        switch ControlServer.start(at: url, handler: { [weak self] request, commit in
            guard let self else { return .failure(.refused, "Temple is quitting") }
            return await self.handleControl(request, commit: commit)
        }) {
        case .success(let server):
            controlServer = server
            TempleUILog.control.notice("listening at \(url.path, privacy: .public)")
            controlTerminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.controlServer?.stop() }
                }
        case .failure(.alreadyServed):
            // Another Temple on this state directory answers the command
            // line; this one stays out of its way.
            TempleUILog.control.notice("another Temple answers at \(url.path, privacy: .public); not listening")
        case .failure(.failed(let reason)):
            TempleUILog.control.error("not listening: \(reason, privacy: .public)")
        }
    }

    /// `commit` is claimed in the same synchronous turn as any change, right
    /// before it: a request whose deadline has passed changes nothing.
    func handleControl(_ request: ControlRequest, commit: ControlCommit = ControlCommit()) async -> ControlResponse {
        // Quitting freezes the tab set for the next launch; nothing changes it.
        if openSessions.isQuitting,
           [.sessionsNew, .sessionsOpen, .sessionsClose, .sessionsSend, .sessionsWait].contains(request.command) {
            return Self.quitting
        }
        switch request.command {
        case .projectsList:
            return ControlResponse(projects: controlProjects())
        case .projectsGet:
            guard let directory = request.directory else { return .failure(.invalid, "projects get needs a folder") }
            guard let key = openProjectKey(for: directory), let project = controlProjects().first(where: { $0.path == key.path })
            else { return .failure(.notFound, "No tabs are open in \(directory).") }
            return ControlResponse(sessions: controlSessions(in: key), project: project)
        case .sessionsList:
            var tabs = orderedSessionTabs()
            if let directory = request.directory {
                guard let key = openProjectKey(for: directory) else { return ControlResponse(sessions: []) }
                tabs = tabs.filter { $0.projectKey == key }
            }
            if let cli = request.cli { tabs = tabs.filter { $0.agent == cli } }
            // What each agent is doing, from what is known now: nothing is
            // read for a listing.
            var listed: [ControlSession] = []
            for tab in tabs {
                var session = controlSession(tab)
                session.activity = await agentActivity(tab, read: false)
                listed.append(session)
            }
            return ControlResponse(sessions: listed)
        case .sessionsSearch:
            let term = request.term?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !term.isEmpty else { return .failure(.invalid, "sessions search needs a term") }
            var tabs = searchOpenTabs(term)
            if let cli = request.cli { tabs = tabs.filter { $0.agent == cli } }
            return ControlResponse(sessions: tabs.map { controlSession($0) })
        case .sessionsGet:
            guard let id = request.id else { return .failure(.invalid, "sessions get needs an id") }
            if id.hasPrefix("t-") {
                guard let tab = controlTab(id, host: nil) else { return notOpenTab(id, host: nil) }
                guard let key = tab.sessionKey else {
                    // A new Codex or Antigravity session: no id, no transcript yet.
                    var session = controlSession(tab)
                    session.activity = await agentActivity(tab, readingWithin: .seconds(2))
                    return ControlResponse(session: session)
                }
                guard let session = await controlDetail(tab, key: key) else { return notOpenTab(id, host: nil) }
                return ControlResponse(session: session)
            }
            let host = Self.host(request)
            let key = SessionKey(id: id, host: host)
            // A tab of a host since removed is still a tab: found first.
            guard let tab = openSessions.openTab(for: key) else {
                return unknownHost(request.host) ?? notOpen(id, host: host)
            }
            guard let session = await controlDetail(tab, key: key) else { return notOpen(id, host: host) }
            return ControlResponse(session: session)
        case .sessionsNew:
            return await newSession(request, commit: commit)
        case .sessionsWait:
            return await waitForSessions(request)
        case .sessionsRead:
            return await readSession(request)
        case .sessionsSend:
            return await sendToSession(request, commit: commit)
        case .sessionsOpen:
            guard let id = request.id else { return .failure(.invalid, "sessions open needs an id") }
            if id.hasPrefix("t-") {
                guard let tab = controlTab(id, host: nil) else { return notOpenTab(id, host: nil) }
                guard commit.commit() else { return Self.expired }
                openSessions.focusOrReconnect(tab, evenIfRunning: request.force == true)
                if let key = tab.sessionKey { return await opened(key, force: request.force == true) }
                bringForward()
                var session = controlSession(tab)
                session.activity = await agentActivity(tab, read: false)
                return ControlResponse(session: session)
            }
            if openSessions.openTab(for: SessionKey(id: id, host: Self.host(request))) == nil,
               let unknown = unknownHost(request.host) { return unknown }
            return await openSession(id, host: Self.host(request), force: request.force == true, commit: commit)
        case .sessionsClose:
            guard let id = request.id else { return .failure(.invalid, "sessions close needs an id") }
            let host = Self.host(request)
            guard let tab = controlTab(id, host: request.host) else {
                if id.hasPrefix("t-") { return notOpenTab(id, host: nil) }
                return unknownHost(request.host) ?? notOpen(id, host: host)
            }
            // ⌘W's guard: only a working agent with a live terminal asks, and
            // the command line cannot ask, so it refuses. Working by the
            // agent's own facts (its reports here, its transcript): a turn
            // quiet for a while is still a turn. Without either, the
            // sidebar's reading and ⌘W's early rule (nothing done since its
            // spawn) decide, without touching the tab; at rest is applied
            // only once committed.
            // On a host only a read made now counts: what an earlier read
            // found may be a turn that has since begun again.
            let sentBefore = tab.conversation.sentAt
            var facts = await agentActivity(tab, readingWithin: .seconds(tab.remote == nil ? 2 : 5),
                                            cached: tab.remote == nil)
            guard openSessions.tabs.contains(where: { $0 === tab }) else { return notOpenTab(id, host: request.host) }
            // A message sent while it read is work it hasn't seen.
            if tab.conversation.sentAt != sentBefore { facts = .working }
            let atRest = facts == nil && openSessions.isAtRestNow(tab)
            let working: Bool
            switch facts {
            case .working?: working = true
            case .stopped?, .blocked?, .exited?: working = false
            // On a host, a run that may be live and has been given work is
            // never stopped without a read made now that shows it at rest
            // (the sidebar settles to idle in a quiet tool call, and reads
            // "exited" when this side's ssh is gone).
            case nil: working = (tab.activity == .running && !atRest)
                || ((tab.remote?.mayBeRunning ?? false)
                    && (tab.inputSubmitted || tab.launchPrompt != nil || transcriptExpected(tab)))
            }
            if tab.remote != nil, working {
                // On a host, a working agent is never stopped from here:
                // refused, or with --force detached (it keeps working),
                // whether or not this side's ssh client is still up.
                guard request.force == true else {
                    return .failure(.refused, RemoteCopy.workingCLIRefusal(tab.host.rawValue), reason: .working)
                }
                let closed = controlSession(tab)
                guard commit.commit() else { return Self.expired }
                openSessions.remoteTabs.detach(tab.id)
                return ControlResponse(session: closed)
            }
            if tab.hasSurface, working, request.force != true {
                return .failure(.refused, "Its agent is working. Pass --force to close it anyway.", reason: .working)
            }
            // A restored chip of a session with a live run on its host: ⌘W
            // asks whether to stop it; the command line can't, so it refuses,
            // and with --force removes the chip and leaves the run as it is.
            if openSessions.chipMayBeRunning(tab) {
                guard request.force == true else {
                    return .failure(.refused, RemoteCopy.mayBeRunningCLIRefusal(tab.host.rawValue), reason: .working)
                }
                let closed = controlSession(tab)
                guard commit.commit() else { return Self.expired }
                openSessions.closeTab(tab.id)
                return ControlResponse(session: closed)
            }
            let closed = controlSession(tab)
            guard commit.commit() else { return Self.expired }
            if atRest { openSessions.settleNow(tab) }
            // An idle agent on a host is stopped now, as ⌘W stops it.
            openSessions.closeTab(tab.id)
            return ControlResponse(session: closed)
        case .sessionsFocused:
            // The terminal you are typing in, always: a request that named a
            // session or a host could read a screen you are not looking at.
            guard request.id == nil, request.host == nil else {
                return .failure(.invalid, "sessions focused reads the terminal you are typing in, and takes no id or host.")
            }
            return controlFocused(screen: request.screen ?? false)
        }
    }

    // MARK: Reads

    /// Session tabs grouped by project, projects in the switcher's order,
    /// tabs in strip order within each.
    private func orderedSessionTabs() -> [SessionTab] {
        let tabs = openSessions.tabs.filter { $0.kind == .session }
        return openSessions.openProjectKeys.flatMap { key in tabs.filter { $0.projectKey == key } }
    }

    private func controlSessions(in key: ProjectKey) -> [ControlSession] {
        orderedSessionTabs().filter { $0.projectKey == key }.map { controlSession($0) }
    }

    private func controlProjects() -> [ControlProject] {
        let tabs = openSessions.tabs.filter { $0.kind == .session }
        return openSessions.openProjectKeys.map { key in
            ControlProject(path: key.path, name: key.displayName,
                           sessions: tabs.filter { $0.projectKey == key }.count,
                           focused: key == openSessions.activeProjectKey)
        }
    }

    private func openProjectKey(for directory: String) -> ProjectKey? {
        openSessions.openProjectKeys.first { $0.path == directory }
            ?? openSessions.openProjectKeys.first { ControlPaths.sameFolder($0.path, directory) }
    }

    /// The most `screen_lines` may take on the wire: a screen is a few
    /// kilobytes, and an answer must stay far under `maxMessageBytes`.
    nonisolated static let maxScreenBytes = 64 * 1024

    /// The newest lines that fit `budget` as JSON. When even the newest does
    /// not fit, its end is kept: the text nearest the cursor.
    nonisolated static func boundScreenLines(_ lines: [String], budget: Int = maxScreenBytes) -> [String] {
        let encoder = JSONEncoder()
        var kept: [String] = []
        var used = 2
        for line in lines.reversed() {
            let size = ((try? encoder.encode(line).count) ?? line.utf8.count * 6 + 2) + 1
            if used + size <= budget {
                kept.append(line)
                used += size
                continue
            }
            if kept.isEmpty {
                // As many scalars from the end as fit even escaped at six
                // bytes each ("\u0001"), plus quotes and a comma.
                let room = max((budget - used - 3) / 6, 0)
                let tail = String(String.UnicodeScalarView(line.unicodeScalars.suffix(room)))
                if !tail.isEmpty { kept.append(tail) }
            }
            break
        }
        return kept.reversed()
    }

    /// `sessions.focused`: the session whose terminal has the keyboard, the
    /// transcript the engine has verified for it (this Mac only; never read
    /// again here, so the answer does not wait on the disk), and with
    /// `screen` the lines its terminal shows.
    private func controlFocused(screen: Bool) -> ControlResponse {
        guard !overlayPresented, let tab = openSessions.activeTab, tab.kind == .session,
              terminalHasKeyboard(tab) else {
            return .failure(.notFound, "No session's terminal has the keyboard.")
        }
        var session = controlSession(tab)
        if let key = tab.sessionKey, key.host.isLocal,
           let transcript = controlRow(key)?.transcript, transcript.host.isLocal {
            session.transcript = transcript.path
        }
        let lines = screen ? Self.boundScreenLines(tab.surface?.visibleLines() ?? []) : nil
        return ControlResponse(session: session, screenLines: lines)
    }

    /// Process facts only: whether the tab's process was launched, runs or
    /// ended. Whether its agent is working, idle or waiting is Temple's
    /// reading of titles and timing (the sidebar's dot), and is not said.
    /// The exit status is a local process's own; a host tab's is its ssh
    /// client's, and -1 is Temple's mark for a launch that never ran.
    func controlSession(_ tab: SessionTab) -> ControlSession {
        let state: ControlSession.State
        var exitStatus: Int?
        if case .exited(let status) = tab.activity {
            state = .exited
            if tab.remote == nil, status >= 0 { exitStatus = Int(status) }
        } else {
            state = tab.hasSurface ? .running : .restored
        }
        return ControlSession(
            id: tab.sessionID, handle: tab.handle, host: tab.host.rawValue, cli: tab.agent, project: tab.projectPath,
            title: sessionTabTitle(tab), state: state,
            focused: tab.id == openSessions.activeTabID, exitStatus: exitStatus,
            lastNotification: tab.lastNotification.map {
                ControlSession.Notification(title: $0.title, body: $0.body, at: $0.at)
            },
            programStatus: tab.programStatus.map {
                ControlSession.ProgramStatus(
                    state: $0.report.state.rawValue, kind: $0.report.kind?.rawValue, progress: $0.report.progress,
                    app: $0.report.app, title: $0.report.title, message: $0.report.message, at: $0.at)
            })
    }

    /// Membership and stored facts are available before the engine presents
    /// a row in the sidebar. Read the overlay first, including pending touches.
    func controlRow(_ key: SessionKey) -> Session? {
        let presented = presentedByID[key]
        return overlay.rows[key].map { Session(state: $0, resolution: presented?.resolution) } ?? presented
    }

    /// Open and get report the same detail. A slow host may leave a tab in
    /// preparation, or fail to verify a transcript. Neither delays the reply
    /// past the short observation window.
    private func controlDetail(_ tab: SessionTab, key: SessionKey, waitForLaunch: Bool = false,
                               locatedTranscript: TranscriptLocator? = nil) async -> ControlSession? {
        let deadline = ContinuousClock.now + .seconds(2)
        let row = controlRow(key)
        let storedHint = row?.state.transcriptPath.map { TranscriptLocator(host: key.host, path: $0) }
        let candidate = row?.transcript ?? locatedTranscript ?? tab.transcriptHint ?? storedHint
        var transcript: TranscriptLocator?
        var lastMessageAt: String?
        var reading = false
        var read: Task<Void, Never>?
        if let candidate, candidate.host == key.host,
           let source = hostRegistry.entry(for: key.host)?.source {
            let agent = tab.agent
            reading = true
            read = Task {
                defer { reading = false }
                // Even a locator verified by History or the engine can now
                // point at a different file. Antigravity records no time
                // per message, so its facts are not read.
                guard let check = try? await source.read(candidate, agent: agent, expecting: key.id,
                                                         facts: agent != .antigravity),
                      check.identity == .verified, !Task.isCancelled else { return }
                transcript = candidate
                lastMessageAt = check.summary?.lastMessageAt
            }
        }
        defer { read?.cancel() }
        // What its agent is doing, read in the same window.
        let activity = Task { await self.agentActivity(tab, readingWithin: .seconds(2)) }
        while openSessions.openTab(for: key) === tab,
              reading || (waitForLaunch && tab.remote?.phase == .opening && openSessions.activeTabID == tab.id) {
            guard ContinuousClock.now < deadline else { break }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
        }
        guard openSessions.openTab(for: key) === tab else { return nil }
        var session = controlSession(tab)
        let argv = resumeArgv(for: tab)
        session.resumeCommand = argv.isEmpty ? nil : argv
        if let transcript, transcript.host.isLocal { session.transcript = transcript.path }
        session.lastMessageAt = lastMessageAt
        session.activity = await activity.value
        return session
    }

    /// ⌘K's ranking (`SessionRowSearch`) over the open sessions Temple has
    /// rows for, then any tab without one (a Codex session still pending, an
    /// outside session not joined yet) whose title has the term.
    private func searchOpenTabs(_ term: String) -> [SessionTab] {
        let tabs = orderedSessionTabs()
        let rows = tabs.compactMap { $0.sessionKey.flatMap { presentedByID[$0] } }
        var ranked = SessionRowSearch.rank(rows, query: term).compactMap { openSessions.openTab(for: $0.id) }
        let needle = term.lowercased()
        ranked += tabs.filter { tab in
            (tab.sessionKey.flatMap { presentedByID[$0] } == nil) && sessionTabTitle(tab).lowercased().contains(needle)
        }
        return ranked
    }

    /// The host a request names: `--host`, and this Mac without one. A
    /// session is its id on a host (ADR-041); one on another machine is
    /// named with its host.
    static func host(_ request: ControlRequest) -> HostID { HostID(cliValue: request.host ?? "") }

    private func notOpen(_ id: String, host: HostID, closedDuringOpen: Bool = false) -> ControlResponse {
        let on = host.isLocal ? "" : " on \(host.displayName)"
        let flag = host.isLocal ? "" : " --host \(host.rawValue)"
        let reason = closedDuringOpen ? "The tab for \(id)\(on) closed during `sessions open`."
            : "No open session has the id \(id)\(on)."
        return .failure(.notFound, "\(reason) `temple history get \(id)\(flag)` finds closed ones.")
    }

    /// A `--host` naming no host Temple has: said as that, never as a
    /// session that isn't there.
    private func unknownHost(_ host: String?) -> ControlResponse? {
        guard let host else { return nil }
        let named = HostID(cliValue: host)
        guard !named.isLocal, !remoteHosts.records.contains(where: { $0.host == named }),
              hostRegistry.entry(for: named) == nil else { return nil }
        return .failure(.notFound, "Temple has no host named \(named.rawValue).")
    }

    // MARK: Actions

    private func newSession(_ request: ControlRequest, commit: ControlCommit) async -> ControlResponse {
        guard let directory = request.directory, !directory.isEmpty else {
            return .failure(.invalid, "sessions new needs a folder")
        }
        let agent = request.cli ?? settings.defaultAgent
        let host = Self.host(request)
        if let prompt = request.prompt {
            guard !prompt.contains("\0") else { return .failure(.invalid, "The prompt has a NUL character.") }
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(.invalid, "The prompt is empty.")
            }
            guard prompt.utf8.count <= Self.maxMessageBytes else {
                return .failure(.refused, "The prompt is \(prompt.utf8.count) bytes; the most is \(Self.maxMessageBytes). "
                                + "Put longer work in a file and point the prompt at it.", reason: .tooLong)
            }
        }
        let key: ProjectKey
        if host.isLocal {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .failure(.notFound, "\(directory) is not a folder.")
            }
            // A folder Temple already knows keeps the spelling its sessions have.
            let known = (openSessions.openProjectKeys + sessions.compactMap(\.project))
                .first { $0.host == .local && ControlPaths.sameFolder($0.path, directory) }
            key = known ?? ProjectKey(host: .local, path: directory)
        } else {
            // The folder is the host's to check, as ⌘N on a host does.
            guard hostRegistry.entry(for: host) != nil else {
                return unknownHost(request.host) ?? .failure(.refused, "\(host.displayName) isn't connected.")
            }
            key = openSessions.openProjectKeys.first { $0.host == host && $0.path == directory }
                ?? ProjectKey(host: host, path: directory)
        }
        if let refusal = notRunnable(agent, on: host) { return refusal }
        // Two new Codex sessions started together in one folder can't be
        // told apart by when they started: the next waits for this one's id.
        if agent == .codex {
            // `codexLaunchPending` ends on its own (spacing, and the id's own
            // window); one launch goes at a time, as the next sees it pending.
            while codexLaunchPending(in: key) {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return Self.expired }
            }
            if openSessions.isQuitting { return Self.quitting }
        }
        guard commit.commit() else { return Self.expired }
        let background = request.background == true
        let tab = openSessions.newSession(agent: agent, project: key, prompt: request.prompt, background: background)
        if let name = request.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            nameWhenKnown(tab, name)
        }
        if !background { bringForward() }
        var session = controlSession(tab)
        session.activity = await agentActivity(tab, read: false)
        return ControlResponse(session: session)
    }

    /// Temple's own detection proved this CLI can't be launched there (this
    /// Mac's toolchain once detected, a host's checks); anything short of
    /// proof launches, and the CLI says what is wrong.
    private func notRunnable(_ agent: Agent, on host: HostID) -> ControlResponse? {
        let on = host.isLocal ? "" : " on \(host.displayName)"
        if !host.isLocal, let problem = remoteTmuxProblem(host) {
            return .failure(.refused, "Temple can't start sessions\(on): \(problem)", reason: .notRunnable)
        }
        // Detection still running, or never run: nothing is proven yet.
        if host.isLocal, toolchain.isDetecting || toolchain.resolution(for: agent) == nil { return nil }
        guard case .unavailable(let reason)? = hostRegistry.entry(for: host)?.launcher.availability(agent) else { return nil }
        return .failure(.refused, "\(agent.displayName) can't be launched\(on): \(reason).", reason: .notRunnable)
    }

    /// The app's Open. A session with a tab is focused, as clicking its
    /// chip does. Any other is judged by History's rule for its id: the
    /// catalog is read first (the slow part, `HistoryReader.lookup`), then,
    /// in one synchronous turn, the id's rows are built against membership,
    /// archived projects and tabs as they are now, and the open acts on that
    /// verdict or refuses with the reason. Nothing that happened during the
    /// read is missed, because nothing is judged before it ended. A member
    /// opens as the sidebar opens it (an archived one is restored on the way);
    /// a session Temple has never seen joins as opened.
    ///
    /// `host`: the session's host (this Mac unless `--host` said another,
    /// ADR-041). A host named for a session Temple has no row of there is
    /// asked directly, as Open Session by ID asks it: a host has no catalog
    /// for History to read.
    private func openSession(_ id: String, host: HostID, force: Bool, commit: ControlCommit) async -> ControlResponse {
        let key = SessionKey(id: id, host: host)
        if !host.isLocal, presentedByID[key] == nil, openSessions.openTab(for: key) == nil {
            return await openOnHost(id, host: host, force: force, commit: commit)
        }
        if let tab = openSessions.openTab(for: key) {
            guard commit.commit() else { return Self.expired }
            // As the sidebar's click: a tab on a host whose client ended
            // reconnects, not only comes forward.
            openSessions.focusOrReconnect(tab, evenIfRunning: force)
            return await opened(key, force: force)
        }
        guard let lookup = await HistoryReader.lookup(id, hosts: hostRegistry, members: sessions) else {
            return Self.expired  // cancelled: the deadline has answered already
        }
        var facts = lookup.facts
        // The member's folder now may be one the read never asked about.
        if let project = presentedByID[key]?.project, facts.folders[project] == nil {
            facts.folders[project] = await hostRegistry.entry(for: project.host)?.source.directoryEvidence(project.path) ?? .unknown
            guard presentedByID[key]?.project == project else { return Self.changed }
        }

        // One synchronous turn from here: judge against now, then act.
        if openSessions.isQuitting { return Self.quitting }
        if let tab = openSessions.openTab(for: key) {
            guard commit.commit() else { return Self.expired }
            openSessions.focusOrReconnect(tab, evenIfRunning: force)
            return await opened(key, force: force)
        }
        let openTabs = Set(openSessions.tabs.compactMap(\.sessionKey))
        let rows = HistoryReader.rows(facts, members: members(id), archivedProjects: overlay.archivedProjectKeys,
                                      openTabs: openTabs).filter { $0.host == host }
        guard let row = rows.first else {
            // A store that did not read proves nothing about what is in it.
            if let failure = lookup.failures.first {
                return .failure(.refused, "Temple could not read the \(failure.agent.displayName) sessions, "
                                + "so it cannot tell whether \(id) is one: \(failure.message)")
            }
            return .failure(.notFound, "No session has the id \(id)\(host.isLocal ? "" : " on \(host.displayName)").")
        }
        guard rows.count == 1 else {
            return .failure(.ambiguous, "\(rows.count) sessions have the id \(id).")
        }
        if let conflict = row.conflict { return .failure(.refused, conflict.message) }
        guard row.canResume else { return .failure(.refused, Self.cannotResume(row)) }
        guard commit.commit() else { return Self.expired }
        if let member = row.member {
            openSessions.openSession(member, evenIfRunning: force)
        } else if let catalog = row.catalog {
            openSessions.openSession(catalog, evenIfRunning: force)
        }
        return await opened(key, force: force, locatedTranscript: row.catalog?.locator)
    }

    /// Open on a named host Temple has no row for this id on: that host is
    /// asked for the session (`HostSessionSource.lookup`), and it opens in
    /// the folder its transcript records. "Not found" only when every store
    /// there was listed to the end.
    private func openOnHost(_ id: String, host: HostID, force: Bool, commit: ControlCommit) async -> ControlResponse {
        guard let source = hostRegistry.entry(for: host)?.source else {
            return .failure(.refused, "\(host.displayName) isn't connected.")
        }
        // An answer for a host edited, removed or added again meanwhile is
        // another machine's: it opens nothing (Open Session by ID's rule).
        let configuration = history.hostConfiguration(host)
        let lookup: SessionLookup
        do { lookup = try await source.lookup(id: id) } catch {
            let line: String
            if case LocateError.transport(let words) = error { line = words } else { line = error.localizedDescription }
            return .failure(.refused, "Temple couldn't reach \(host.displayName): \(RemoteCopy.trimmed(line)).")
        }
        let found = lookup.found
        guard let agent = found.first else {
            if lookup.notFoundAnywhere { return .failure(.notFound, "No session has the id \(id) on \(host.displayName).") }
            return .failure(.refused, OpenByIDSheetModel.notFoundLine(lookup, id: id, host: host.displayName))
        }
        guard found.count == 1 else {
            return .failure(.ambiguous, "\(Agent.sharedIDSentence(found, host: host.displayName).replacingOccurrences(of: "this ID.", with: "the ID \(id).")) "
                            + "Open it from File ▸ Open Session by ID…, where you choose the agent.")
        }
        guard case .found(let locator, let recorded) = lookup[agent], let directory = recorded, !directory.isEmpty else {
            return .failure(.refused, "The session's transcript on \(host.displayName) records no folder. "
                            + "Open it from File ▸ Open Session by ID…, which asks for one.")
        }
        if openSessions.isQuitting { return Self.quitting }
        guard history.hostConfiguration(host) == configuration, hostRegistry.entry(for: host) != nil else {
            return Self.changed
        }
        guard commit.commit() else { return Self.expired }
        guard openSessions.resume(ResumeRequest(host: host, agent: agent, id: id, locator: locator,
                                                title: agent.newSessionTitle, launchDirectory: directory),
                                  evenIfRunning: force) else {
            return .failure(.refused, "Temple did not open it.")
        }
        return await opened(SessionKey(id: id, host: host), force: force, locatedTranscript: locator)
    }

    /// Temple's sessions with this id, by host.
    private func members(_ id: String) -> [HostID: Session] {
        var found: [HostID: Session] = [:]
        for session in sessions where session.sessionID == id {
            found[session.host] = session
        }
        return found
    }

    /// A host is asked whether the session already runs there before
    /// anything starts, which can take longer than the tab's own report is
    /// waited for. Kept inside the answer's grace after a commit.
    private func launchDecided(_ tab: SessionTab, until deadline: ContinuousClock.Instant) async {
        while tab.remote?.phase == .opening, openSessions.tabs.contains(where: { $0 === tab }), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
        }
    }

    /// The tab has to survive the observation window. Focus can move while
    /// we wait, but a reconnect can remove the tab altogether.
    ///
    /// A session that is running already elsewhere was not started: its tab
    /// asks, and the command is refused with what the tab says; `--force`
    /// passes `evenIfRunning` from the start (and answers an earlier open
    /// that finished asking meanwhile, ADR-069). A host that has not decided
    /// within the wait is refused (`opening`) rather than claimed open.
    private func opened(_ key: SessionKey, force: Bool, locatedTranscript: TranscriptLocator? = nil) async -> ControlResponse {
        guard let tab = openSessions.activeTab, tab.sessionKey == key else {
            return .failure(.refused, "Temple did not open it.")
        }
        bringForward()
        let deadline = ContinuousClock.now + launchDecisionTimeout
        await launchDecided(tab, until: deadline)
        guard openSessions.openTab(for: key) === tab else {
            return notOpen(key.id, host: key.host, closedDuringOpen: true)
        }
        if force, tab.alreadyRunning != nil {
            openSessions.openEvenIfRunning(tab)
            await launchDecided(tab, until: deadline)
            guard openSessions.openTab(for: key) === tab else {
                return notOpen(key.id, host: key.host, closedDuringOpen: true)
            }
        }
        if let asked = tab.alreadyRunning {
            return .failure(.refused, RemoteCopy.alreadyRunningCLIRefusal(asked.check, host: key.host), reason: .alreadyRunning)
        }
        if tab.remote?.phase == .opening {
            return .failure(.refused, RemoteCopy.stillOpeningCLIRefusal(key.id, host: key.host), reason: .opening)
        }
        guard let session = await controlDetail(tab, key: key, waitForLaunch: true,
                                                locatedTranscript: locatedTranscript) else {
            return notOpen(key.id, host: key.host, closedDuringOpen: true)
        }
        return ControlResponse(session: session)
    }

    static let quitting = ControlResponse.failure(.refused, "Temple is quitting.", reason: .quitting)
    static let changed = ControlResponse.failure(.refused, "It changed while Temple was looking. Try again.")
    /// Never seen by the command line: the deadline answered first.
    static let expired = ControlResponse.failure(.refused, "Temple did not answer in time, and changed nothing.")

    /// Why a History row cannot resume, in the row's own terms.
    static func cannotResume(_ row: HistoryRow) -> String {
        if let member = row.member {
            if member.agent == nil { return "Temple doesn't know which CLI this session ran in." }
            if member.directory == nil { return "Temple doesn't know which folder this session ran in." }
        }
        if row.transcriptMissing { return "No transcript on disk carries this session." }
        if row.folderMissing { return "The folder it ran in is gone." }
        return "This session cannot be resumed."
    }

    /// The command line acted for the person at the keyboard: show them.
    /// A snapshot run never takes focus (as at launch).
    func bringForward() {
        guard ProcessInfo.processInfo.environment["TEMPLE_SNAPSHOT_DIR"] == nil else { return }
        for window in NSApplication.shared.windows where window.isMiniaturized { window.deminiaturize(nil) }
        NSApplication.shared.activate()
    }
}
