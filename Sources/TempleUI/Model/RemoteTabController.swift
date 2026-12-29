import AppKit
import Foundation
import TempleCore
import TempleTerminalAPI

// MARK: - Sessions on hosts (docs/designs/remote-ssh.md sections 3 to 5)
//
// Every tab on a host is driven from here: its open, its exit, its close,
// the quit's plan for it, and a host's retirement. `OpenSessionsModel`
// keeps only thin seams into this type (its tab list, the activity
// heuristics, the saved tab set), so deleting remote deletes this file
// rather than branches spread through the model ("Removing remote",
// section 9).
//
// Every asynchronous completion here takes a `RemoteTicket` before its
// awaits and passes `gate.admit` after the last one, right before it
// touches a tab, a row, a sheet or the saved tab set (`RemoteCompletion`
// lists them). Durable writes of outcomes happen in the host's own calls,
// whatever the gate says.

@MainActor
public final class RemoteTabController {
    unowned let model: OpenSessionsModel

    /// Every asynchronous operation on a host, owned through close, host
    /// changes and quit.
    public let operations = RemoteOperations()
    /// The one gate every remote completion passes before it touches a
    /// tab, a row, a sheet or the saved tab set.
    public let gate = RemoteEffectGate()

    /// A session on a host was left running when it was closed: one notice.
    public var noticeHandler: ((_ host: HostID, _ message: String) -> Void)?
    /// A run's stop was confirmed (by a close, a row's menu, a chip's Stop,
    /// or Running sessions…): a sidebar line counting it as running is
    /// reconciled.
    public var runEndedHandler: ((_ host: HostID, _ handle: String) -> Void)?
    /// A run is attached to by a tab here (its client connected): a sidebar
    /// line counting it as running with no tab is reconciled.
    public var runAttachedHandler: ((_ host: HostID, _ handle: String) -> Void)?
    /// Temple's own doing (a reattach, a later check) found a session gone
    /// and closed its tab: said in the sidebar, by session.
    public var sessionGoneHandler: ((HostID, String) -> Void)?
    /// Discard on a session whose conversation was never confirmed: the
    /// app lets its row go (or archives it, if the row is the user's), only
    /// while the row is still the membership Discard was chosen for.
    public var discardHandler: ((_ session: SessionKey, _ incarnation: String,
                                 _ lastOpenedAt: Date?) throws -> Void)?
    /// A row's open state (`last_opened_at`), read when Discard is chosen:
    /// an Open after that keeps the row.
    public var rowLastOpened: (_ session: SessionKey) -> Date? = { _ in nil }
    /// A row's membership identity, read when Discard is chosen.
    public var rowIncarnation: (_ session: SessionKey) -> String? = { _ in nil }

    /// Tabs whose host was removed or edited while connected: their exit
    /// asks nothing of the old host.
    var hostRetiredTabs: Set<SessionTab.ID> = []

    /// When a creation's records are fetched while its tab is connected
    /// (seconds after the spawn); the exit path collects once more.
    var recordPollDelays: [TimeInterval] = [0.5, 1, 2, 4, 8, 15, 30]
    /// How long a remote open may show no sign of life (no record, no
    /// title from tmux) before its tab says it is still connecting.
    var startupEvidenceDeadline: TimeInterval = 20
    /// When the host is asked again whether a session is there, after a
    /// connection failure it could not answer about: about half an hour
    /// in all, then only a wake or a network change asks again.
    var recheckDelays: [TimeInterval] = [5, 15, 30, 60, 120, 300, 600, 900]
    /// How often a host that isn't answering is asked once that schedule is
    /// spent, for as long as it is one of Temple's hosts (ADR-068).
    var waitingInterval: TimeInterval = 300
    /// The same, while the waiting tab is the one on screen: the person is
    /// looking at it, so it comes back within this long of the host
    /// answering again (ADR-075).
    var shownWaitingInterval: TimeInterval = 30
    /// Whether Temple's window can be seen: not hidden (⌘H) and not
    /// minimized. A selected tab in a window nobody can see is not "on
    /// screen", so nothing resumes there until the window comes back
    /// (`windowCameForward`).
    var windowOnScreen: @MainActor () -> Bool = {
        // No window at all is a process with no UI (tests, templectl).
        guard let app = NSApp, !app.windows.isEmpty else { return true }
        if app.isHidden { return false }
        // A minimized window answers false to `canBecomeMain` too, so look
        // at every ordinary window, not only main-capable ones.
        return app.windows.contains { $0.isVisible && !$0.isMiniaturized && $0.level == .normal && !($0 is NSPanel) }
    }
    /// When a tab on screen last asked its host on its own (ADR-075):
    /// switching back and forth asks once per `recheckTriggerMinimumInterval`.
    private var lastShownAsk: [SessionTab.ID: Date] = [:]
    /// How soon after a wake or a network change the first question goes.
    var recheckTriggerDelay: TimeInterval = 1
    /// Wakes and path updates arrive in bursts (a VPN, roaming): one
    /// restart of the schedule per this many seconds.
    var recheckTriggerMinimumInterval: TimeInterval = 30
    private var lastConnectivityTrigger: Date?
    /// A client of Temple's own reattach that ended sooner than this is a
    /// short one; `shortLivedAttachBudget` of them in a row, and the
    /// reattach stops trying on its own.
    var shortLivedAttachSeconds: TimeInterval = 60
    var shortLivedAttachBudget = 3

    init(model: OpenSessionsModel) {
        self.model = model
        gate.isQuitting = { [weak model] in model?.isQuitting ?? true }
        gate.launcher = { [weak model] host in model?.launcherForHost(host) as AnyObject? }
        gate.isMember = { [weak model] tab in model?.tabs.contains { $0 === tab } ?? false }
    }

    private var isQuitting: Bool { model.isQuitting }

    func remoteHost(for tab: SessionTab) -> RemoteSessionHost? {
        model.launcherForHost(tab.host) as? RemoteSessionHost
    }

    /// Whether a session on a host has a run there that is not Ended (as
    /// last read), for "Stop on <host>".
    public func hasRun(sessionID: String, host: HostID) -> Bool {
        (model.launcherForHost(host) as? RemoteSessionHost)?.hasLiveRun(sessionID: sessionID) ?? false
    }

    /// Whether this Temple has a live tab of the run: its client is
    /// running and connected ("In a tab" in Running sessions on <host>).
    public func hasLiveTab(handle: String, host: HostID) -> Bool {
        model.tabs.contains {
            $0.host == host && $0.remote?.handle == handle && $0.remote?.phase == .connected && $0.hasLiveProcess
        }
    }

    static func reconnectable(_ state: RemoteTabState) -> Bool {
        switch state.phase {
        case .disconnected, .unknown, .waiting, .hostRestarted, .serverGone: true
        default: false
        }
    }

    // MARK: Open

    /// Opens a tab on a host: the host decides attach or create from the
    /// run (one transaction, recovering an uncollected record first) and
    /// writes the run before anything spawns. The open is owned: a host
    /// change or the quit cancels it, and an answer the gate refuses
    /// spawns nothing (a creation it planned is abandoned durably).
    /// `automatic`: Temple's own reattach (bound to the run, not a person's
    /// open). A person's open of a tab that was in a run (Disconnected or
    /// Unknown, from the band's Reconnect, the sidebar, the command line)
    /// is bound to that run too, whichever way it arrives: its open counts
    /// as theirs; a run proven ended takes the ordinary open, which may
    /// resume; one no longer tracked leaves the tab Unknown. The explicit
    /// ways out (Resume anyway, Start a new session, Resume) are not bound.
    func ensureSurface(for tab: SessionTab, on host: RemoteSessionHost, resumeAnyway: Bool,
                       startNew: Bool = false, resumeUnconfirmed: Bool = false, automatic: Bool = false,
                       evenIfRunning: Bool = false) {
        // One open at a time: a second activation while the first decides
        // would race it for the same run.
        if tab.remote?.phase == .opening { return }
        endRecheck(tab)
        let asked = tab.alreadyRunning
        tab.alreadyRunning = nil
        guard let sid = tab.sessionID else {
            // A new Codex or Antigravity session: the agent mints the id, so
            // the run starts pending and is identified later (phase 1b,
            // ADR-044). A Claude tab always has its id.
            guard tab.agent.mintsOwnID else { return }
            ensurePending(tab, on: host, startNew: false, automatic: automatic)
            return
        }
        // A session Temple already has on another host is not run here. A
        // reattach of Temple's own is not a person's open: the row was
        // joined by the open that connected this tab, and it is not opened
        // again (nothing unarchives, no `last_opened_at`).
        if !automatic,
           let refusal = model.openedHandler?(SessionOpen(id: sid, host: tab.host, via: tab.isResume ? .opened : .created,
                                                          agent: tab.agent, locator: tab.transcriptHint,
                                                          carried: tab.carriedMarks)).launchRefusal {
            tab.launchPreparationError = refusal
            tab.activity = .exited(status: -1)
            return
        }
        // A reattach (Temple's own, or a person's open of a tab that was in
        // a run) is bound to that run: an attach to that one, never a
        // creation, a resume or a newer run while it is not proven ended.
        let explicit = resumeAnyway || startNew || resumeUnconfirmed
        let wasInARun = tab.remote.map(Self.reconnectable) == true && !explicit
        let reattachHandle = (automatic || wasInARun) ? tab.remote?.handle : nil
        if automatic, reattachHandle == nil { return }
        var state = RemoteTabState(phase: .opening)
        state.resumedAfterAbsence = tab.remote?.resumedAfterAbsence ?? false
        state.autoResumed = tab.remote?.autoResumed ?? false
        state.automatic = automatic
        state.automaticShortLived = automatic ? (tab.remote?.automaticShortLived ?? 0) : 0
        // Temple's own retries continue the schedule; a person's open starts it over.
        state.preparationFailures = automatic ? (tab.remote?.preparationFailures ?? 0) : 0
        state.recheckSpent = automatic ? (tab.remote?.recheckSpent ?? 0) : 0
        state.freshEnvironment = tab.remote?.freshEnvironment ?? asked?.freshEnvironment ?? false
        let fresh = state.freshEnvironment
        // The run a reattach is bound to is the tab's from the start, so a
        // Stop for it finds the tab while the open is out.
        state.handle = reattachHandle
        // The attachment the tab last had: what the run still has if this
        // reattach fails before reserving another.
        let previousAttachment = tab.remote?.attachment
        tab.remote = state
        let ticket = gate.ticket(for: tab)
        let agent = tab.agent, directory = tab.projectPath
        // A tab that never sent anything started no transcript: its minted
        // id is used again, never resumed.
        let resume = (tab.isResume || tab.inputSubmitted || resumeAnyway || resumeUnconfirmed) && !startNew
        let prompt = resume ? nil : tab.launchPrompt
        operations.run(host: tab.host, .open) { [weak self] in
            var result: Result<RemoteOpenResult, Error>
            // Whether the failure (if any) is the reattach's own, not the
            // ordinary open a proven end leads a person's Reconnect to.
            var reattachFailed = false
            do {
                if let reattachHandle {
                    do {
                        result = .success(try await host.reattach(agent: agent, sessionID: sid, directory: directory,
                                                                  handle: reattachHandle))
                    } catch {
                        reattachFailed = true
                        throw error
                    }
                    // A person's Reconnect whose run is proven ended is
                    // their open of the session, as any: it may resume
                    // (never so for Temple's own reattach, and never for a
                    // run merely lost).
                    if !automatic, case .success(.ended) = result {
                        result = .success(try await host.open(agent: agent, sessionID: sid, resume: resume, directory: directory,
                                                              resumeAnyway: resumeAnyway, startNew: startNew,
                                                              resumeUnconfirmed: resumeUnconfirmed, freshEnvironment: fresh,
                                                              prompt: prompt, evenIfRunning: evenIfRunning))
                    }
                } else {
                    result = .success(try await host.open(agent: agent, sessionID: sid, resume: resume, directory: directory,
                                                          resumeAnyway: resumeAnyway, startNew: startNew,
                                                          resumeUnconfirmed: resumeUnconfirmed, freshEnvironment: fresh,
                                                          prompt: prompt, evenIfRunning: evenIfRunning))
                }
            } catch {
                result = .failure(error)
            }
            guard let self, self.gate.admit(.openResult, ticket), let tab = ticket.tab else {
                if case .success(.plan(let plan)) = result, plan.creating { await host.abandon(plan.handle) }
                return
            }
            // A Stop chosen while the open was out owns the tab: nothing of
            // this open reaches it (a creation planned meanwhile is let go).
            guard tab.remote?.phase == .opening else {
                if case .success(.plan(let plan)) = result, plan.creating { await host.abandon(plan.handle) }
                return
            }
            switch result {
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                // An attach to a run Temple tracks that failed on the way
                // (after a sleep, the old connection half-down), by any route
                // that reserved the run (Temple's own reattach, a person's
                // Reconnect, an ordinary open that found it live): the tab
                // keeps the run, waits for the host, and is asked about
                // again, on a schedule and on wake or a network change.
                // Dropping `remote` here left no Reconnect and no retry, and
                // only a relaunch got the tab back (2026-11-16).
                let attachFailure = error as? RemoteReattachFailure
                if let runHandle = attachFailure?.handle ?? (reattachFailed ? reattachHandle : nil) {
                    let attachment = await self.keptAttachment(attachFailure?.attachment ?? previousAttachment,
                                                               handle: runHandle, host: host)
                    guard self.gate.valid(ticket), tab.remote?.phase == .opening else { return }
                    tab.remote?.handle = runHandle
                    self.keepRunAfterFailedAttach(tab, host: host, handle: runHandle, attachment: attachment,
                                                  error: error, automatic: automatic)
                    return
                }
                TempleUILog.launch.error("remote open refused: \(error.localizedDescription, privacy: .public)")
                tab.remote = nil
                tab.launchPreparationError = error.localizedDescription
                tab.activity = .exited(status: -1)
            case .success(.needsDecision(let checked)):
                tab.remote?.phase = .needsDecision(checked: checked)
            case .success(.alreadyRunning(let check)):
                // Nothing was started, so the tab has no run: it asks.
                tab.remote = nil
                tab.alreadyRunning = SessionTab.AlreadyRunning(check: check, freshEnvironment: fresh,
                                                               resumeUnconfirmed: resumeUnconfirmed)
            case .success(.ended):
                // The run ended between the host's "present" and this
                // attach: the session is gone, and said so.
                self.sessionGone(tab, host: host)
            case .success(.unavailable):
                // The run is not one to attach to any more (dismissed, no
                // longer tracked): nothing is known either way, so the tab
                // says so and waits for a person (Reconnect, Resume anyway).
                TempleUILog.launch.notice("remote reattach refused: the run is not available")
                tab.remote?.phase = .unknown(reason: RemoteCopy.runNoLongerTracked)
            case .success(.plan(let plan)):
                guard tab.surface == nil else {
                    if plan.creating { self.operations.run(host: tab.host, .write) { await host.abandon(plan.handle) } }
                    return
                }
                self.spawn(tab, plan: plan, host: host)
            }
        }
    }

    /// A reattach (or a pending run's reopen) that failed before any client
    /// started: the tab stays bound to its run, at the attachment this
    /// attempt reserved (its own, never another client's later one), waits
    /// for the host, and is eligible for wake and network-change recovery.
    /// Its checks continue the schedule from where the earlier checks left
    /// it (`recheckSpent`), then go on at `waitingInterval`.
    private func keepRunAfterFailedAttach(_ tab: SessionTab, host: RemoteSessionHost, handle: String, attachment: Int?,
                                          error: Error, automatic: Bool) {
        let failures = (tab.remote?.preparationFailures ?? 0) + 1
        RemoteLog.error("\(host.hostName) \(handle): \(automatic ? "automatic" : "person's") reattach failed (\(failures) in a row): \(error.localizedDescription)")
        if let attachment { tab.remote?.attachment = attachment }
        tab.remote?.preparationFailures = failures
        tab.remote?.connectionFailed = true
        tab.remote?.phase = .waiting(reason: error.localizedDescription)
        tab.activity = .exited(status: -1)
        scheduleRecheck(tab, host: host, handle: handle,
                        delays: Array(recheckDelays.dropFirst(tab.remote?.recheckSpent ?? 0)))
    }

    /// The attachment a kept run is checked under: the one this attempt
    /// reserved, else the tab's own from before. A tab that never attached
    /// this launch (a restored chip, 0) takes the run's current count, or
    /// every verdict about the run would be refused as another client's.
    private func keptAttachment(_ known: Int?, handle: String, host: RemoteSessionHost) async -> Int? {
        if let known, known > 0 { return known }
        return await host.attachment(of: handle)
    }

    private func spawn(_ tab: SessionTab, plan: RemoteOpenPlan, host: RemoteSessionHost) {
        tab.remote?.preparationFailures = 0
        tab.remote?.recheckSpent = 0
        tab.remote?.handle = plan.handle
        tab.remote?.attachment = plan.attachment
        tab.remote?.creating = plan.creating
        tab.remote?.diagnostics = []
        tab.setLaunch(AgentLaunch(command: plan.command, displayArgv: plan.displayArgv, result: nil))
        let surface = model.surfaceFactory.makeSurface(appearance: model.appearanceProvider())
        surface.delegate = model
        let spawnedAt = model.now()
        tab.attach(surface: surface, at: spawnedAt)
        tab.remote?.phase = .connected
        do {
            try surface.start(TerminalIdentity.apply(to: plan.command))
        } catch {
            TempleUILog.launch.error("remote spawn failed: \(String(describing: error), privacy: .public)")
            RemoteLog.error("\(host.hostName) \(plan.handle) #\(plan.attachment): the local terminal didn't start: \(error.localizedDescription)")
            if !plan.creating {
                // An attach: the run on the host is untouched, only this
                // Mac's terminal failed. Reconnect, not "failed to start".
                tab.dropSurface()
                tab.remote?.phase = .disconnected
                tab.activity = .exited(status: -1)
                return
            }
            operations.run(host: tab.host, .write) { await host.abandon(plan.handle) }
            tab.remote?.phase = .failedToStart(directory: tab.projectPath)
            tab.commandWasSuspect = true
            tab.activity = .exited(status: -1)
            return
        }
        // A Restart's request for a fresh login environment (ADR-049) is
        // spent by the creation it was made into, once its terminal runs;
        // an attach never spends it.
        if plan.creating { tab.remote?.freshEnvironment = false }
        // The command line's first message went with this creation (the
        // open passed it on); it is never sent again, and the session now
        // has a conversation to resume.
        let launchedWithPrompt = plan.creating && tab.launchPrompt != nil
        if launchedWithPrompt {
            tab.launchPrompt = nil
            tab.inputSubmitted = true
            if isPending(tab) { inputSubmitted(tab) }
        }
        RemoteLog.notice("\(host.hostName) \(plan.handle) #\(plan.attachment): \(plan.creating ? "created" : "attached")\(tab.remote?.automatic == true ? " (automatic)" : "")")
        // Only a created pane reports a folder; an attach replays what its
        // creation's pane reported, once persisted.
        tab.launchObservation = SessionTab.LaunchObservation(at: spawnedAt, directory: nil)
        // A reattach of Temple's own is not the person's activity.
        if let key = tab.sessionKey, !isQuitting, tab.remote?.automatic != true { model.touchHandler?(key, spawnedAt) }
        // Open in a tab here now: a sidebar line counting it as running
        // without one is reconciled.
        if !plan.creating { runAttachedHandler?(tab.host, plan.handle) }
        tab.activity = .running
        model.markSpawned(tab, startsAgent: plan.creating)
        // A launch with its first prompt has work from the start: never at
        // rest on a quiet title alone.
        if launchedWithPrompt { model.activeSinceSpawn.insert(tab.id) }
        model.lastTitleChange[tab.id] = Date()
        model.scheduleSettle(for: tab)
        // The activation that asked for this surface focused a tab with none
        // yet (the open is async, unlike a local spawn), so the keyboard is
        // claimed here, for the tab still on screen; a tab connecting behind
        // another keeps its hands off, and so does one whose connect took
        // long enough for the person to start typing in a field meanwhile
        // (the sidebar's search, a rename): their later intent wins.
        if model.activeTabID == tab.id, !model.keyboardHeldByField() { surface.focus() }
        if plan.creating {
            pollRecords(tab, host: host, handle: plan.handle)
        } else if let directory = plan.evidenceDirectory {
            recordDirectory(tab, directory)
            tab.remote?.evidenceSeen = false
        }
        // A pending Codex run reattached: its `ok` is known, so the identity
        // schedule starts now (a creation's starts when its `ok` arrives).
        if isPending(tab), !plan.creating { startIdentity(tab, host: host, handle: plan.handle) }
        if let stage = plan.stage { stageAfterSpawn(tab, host: host, stage: stage, creating: plan.creating) }
        watchStartup(tab)
        // Restart from the running-sessions list, for a session no tab here
        // showed: opened to restart, it restarts once attached. A run that
        // ended meanwhile was created anew, which is the restart already.
        if model.takeRestartOnAttach(tab, handle: plan.handle), !plan.creating {
            model.requestRestart(tabID: tab.id)
        }
    }

    /// First contact: no master answered when the open was planned, so the
    /// tab's own ssh authenticates (the person may be asked) and becomes
    /// it; the launch is staged once it answers, over that master, never
    /// through the terminal. Cancelled when the tab's client ends. A
    /// refusal (nothing put in place) ends the client now, rather than let
    /// it wait out its own deadline; a creation's failure is already
    /// recorded, and the exit shows it.
    private func stageAfterSpawn(_ tab: SessionTab, host: RemoteSessionHost, stage: String, creating: Bool) {
        let ticket = gate.ticket(for: tab)
        tab.remote?.stageOperation = operations.run(host: tab.host, .open) { [weak self] in
            let outcome = await host.stage(stage)
            guard let self else { return }
            let name = ticket.tab.map(self.sessionName) ?? "this session"
            let notice: String?
            switch outcome {
            case .failed(let reason):
                notice = creating ? nil : RemoteCopy.couldNotReconnect(name, host: host.hostName, reason: reason)
            case .unrecorded(let detail):
                notice = RemoteCopy.unrecorded(host.hostName, detail: detail, session: name)
            case .staged, .unknown, .none:
                return
            }
            guard self.gate.admit(.stageFailure, ticket), let tab = ticket.tab else { return }
            if let notice { self.noticeHandler?(ticket.host, notice) }
            if tab.hasLiveProcess { tab.surface?.terminate() }
        }
    }

    /// A remote open that shows no sign of life (no record, no title from
    /// tmux) within the startup deadline says so: "Still connecting to
    /// <host>…" with Cancel. Nothing else happens: no second run, and the
    /// run's state stays as unknown as it is.
    private func watchStartup(_ tab: SessionTab) {
        let ticket = gate.ticket(for: tab)
        let deadline = startupEvidenceDeadline
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(deadline * 1_000_000_000))
            guard let self, self.gate.admit(.startupDeadline, ticket), let tab = ticket.tab,
                  tab.remote?.phase == .connected, tab.remote?.evidenceSeen == false else { return }
            tab.remote?.stillConnecting = true
        }
    }

    /// While the tab is connected, the creation's `ok` is fetched on a
    /// bounded schedule; the folder is recorded the moment it arrives.
    private func pollRecords(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        let delays = recordPollDelays
        let ticket = gate.ticket(for: tab)
        operations.run(host: tab.host, .collect) { [weak self] in
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, ticket.tab?.remote?.phase == .connected else { return }
                let outcome = await host.collect(handle)
                switch outcome {
                case .ok(let directory):
                    let runAttachment = await host.attachment(of: handle)
                    guard let self, self.gate.admit(.pollDirectory, ticket, runAttachment: runAttachment),
                          let tab = ticket.tab else { return }
                    self.recordDirectory(tab, directory)
                    if self.isPending(tab) { self.startIdentity(tab, host: host, handle: handle) }
                    return
                case .storage(let detail):
                    guard let self, self.gate.admit(.storageNotice, ticket) else { return }
                    let name = ticket.tab.map(self.sessionName)
                    self.noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: detail, session: name))
                    return
                case .failedCD, .failedLaunch, .clientFailed:
                    return
                case .nothing, .transport:
                    continue
                }
            }
        }
    }

    /// The pane's `ok`: the folder becomes tab-sourced, through the one
    /// operation that keeps the row, the tab and its project in step.
    private func recordDirectory(_ tab: SessionTab, _ directory: String) {
        if tab.remote?.phase == .connected { tab.remote?.evidenceSeen = true; tab.remote?.stillConnecting = false }
        guard tab.launchObservation != nil, tab.launchObservation?.directory == nil else { return }
        tab.launchObservation?.directory = directory
        model.applyLaunchDirectory(tab, canonical: directory)
    }

    /// A title from a tab on a host is tmux drawing: the connection is up.
    func titleArrived(_ tab: SessionTab) {
        if tab.remote?.phase == .connected { tab.remote?.evidenceSeen = true; tab.remote?.stillConnecting = false }
    }

    // MARK: Exit

    /// The tab's ssh is a tmux client: its exit proves nothing. The final
    /// collection, then the exit check on the pinned server, decide; every
    /// effect on the tab passes the gate after its last await.
    func handleExit(_ tab: SessionTab, surface: TerminalSurface, status: Int32) {
        // As the local exit: an unused tab's end is not the person using the
        // session, and must not spend a keep while a drop is decided.
        if let key = tab.sessionKey, !model.unusedThisRun(tab), tab.remote?.automatic != true {
            model.touchHandler?(key, nil)
        }
        // The client is gone: its copies have no agent to go to.
        cancelCopies(tab)
        // The client is gone: a launch not yet staged never will be.
        if let staging = tab.remote?.stageOperation {
            operations.cancel(id: staging)
            tab.remote?.stageOperation = nil
        }
        if hostRetiredTabs.remove(tab.id) != nil {
            // The host was removed or edited: nothing is asked of the old one.
            tab.remote?.phase = .disconnected
            tab.activity = .exited(status: status)
            return
        }
        let userClosed = model.closingTabIDs.remove(tab.id) != nil
        if userClosed {
            // Detach and Stop now remove the tab; an explicit Stop keeps it
            // until its outcome is known. A creation detached before its
            // launch reached the host is recorded failed (the next open
            // creates again), or unproven once it may have (attach-only):
            // the stop's own path does the same for a Stop.
            if tab.remote?.phase != .stopping {
                if tab.remote?.creating == true, let host = remoteHost(for: tab), let handle = tab.remote?.handle {
                    operations.run(host: tab.host, .write) { _ = await host.markCreationUnproven(handle) }
                }
                model.removeTab(tab.id)
            } else {
                tab.activity = .exited(status: status)
            }
            return
        }
        guard let host = remoteHost(for: tab), let state = tab.remote, let handle = state.handle else {
            tab.activity = .exited(status: status)
            return
        }
        let creating = state.creating
        let pending = isPending(tab)
        let agent = tab.agent
        if let identity = state.identityOperation { operations.cancel(id: identity) }
        let age = tab.spawnedAt.map { Date().timeIntervalSince($0) } ?? .infinity
        model.cancelSettle(for: tab.id)
        tab.remote?.phase = .checking
        tab.activity = .exited(status: status)
        let ticket = gate.ticket(for: tab)
        let grace = model.earlyExitGraceSeconds
        // A reattach of Temple's own started no agent, so its end is never
        // early: nothing it finds absent is resumed, and nothing it printed
        // is diagnostics.
        let automatic = state.automatic
        let soon = age < grace
        let early = soon && !automatic
        // Temple's own attach that ended before any sign of life, or the
        // last of a few that each lived under a minute (a flapping
        // connection), is the last one on its own: the band's Reconnect is
        // the way, and clears it.
        let shortLived = automatic && (!state.evidenceSeen || age < shortLivedAttachSeconds)
        let shortLivedCount = shortLived ? state.automaticShortLived + 1 : 0
        let exhausted = automatic && (!state.evidenceSeen || shortLivedCount >= shortLivedAttachBudget)
        let budget = shortLivedAttachBudget
        operations.run(host: tab.host, .exitCheck) { [weak self] in
            // ssh's own exit status, which the terminal's is not (it
            // launches through `login`): 255 is the connection failing (a
            // sleep, a network change, the master gone), never a detach,
            // which exits as tmux does. What the host answers then decides
            // a reattach; a stop out for the run decides instead.
            // 125 is Temple's staged launch that never arrived (it travels
            // over the connection, so a half-down one after a sleep loses
            // it) while the run may be fine: a connection failure too.
            let sshStatus = await host.clientExitStatus(handle, attachment: state.attachment)
            let connectionFailed = sshStatus == 255 || sshStatus == 125
            RemoteLog.notice("\(host.hostName) \(handle): client exited (terminal \(status), ssh \(sshStatus.map(String.init) ?? "unrecorded"), \(automatic ? "automatic attach" : "attach"), \(Int(age.isFinite ? age : -1))s)")
            if let self, self.gate.valid(ticket), let tab = ticket.tab {
                tab.remote?.connectionFailed = connectionFailed
                // The person saw this end: the client was established (a
                // person's open, or Temple's own attach that reached the
                // session) and ended cleanly, as after /exit. Kept for the
                // rechecks, so a later answer can't take it for an end
                // nobody saw (ADR-075).
                tab.remote?.endWatched = !connectionFailed && (!automatic || state.evidenceSeen)
                tab.remote?.automaticShortLived = shortLivedCount
                // An agent that lived past the early-exit grace, with a sign
                // of life, ran the session: a later end is a new one, which
                // may resume on its own once again (ADR-075).
                if !soon, state.evidenceSeen {
                    tab.remote?.autoResumed = false
                    tab.remote?.resumedAfterAbsence = false
                }
                if exhausted {
                    RemoteLog.notice("\(host.hostName) \(handle): automatic reattach stopped after \(shortLivedCount) short-lived attaches; Reconnect is the way")
                    tab.remote?.automaticAttachFailed = true
                    TempleUILog.launch.notice("remote reattach stopped on its own: \(shortLivedCount, privacy: .public) short-lived of \(budget, privacy: .public)")
                }
            }
            let mayReattach = connectionFailed && !exhausted
            var outcome = RemoteLaunchOutcome.nothing
            if creating {
                outcome = await host.collect(handle)
                switch outcome {
                case .ok(let directory):
                    let runAttachment = await host.attachment(of: handle)
                    if let self, self.gate.admit(.exitCollectDirectory, ticket, runAttachment: runAttachment),
                       let tab = ticket.tab {
                        self.recordDirectory(tab, directory)
                    }
                case .nothing, .transport, .clientFailed:
                    if let reason = await host.markCreationUnproven(handle) { outcome = .failedLaunch(reason) }
                case .storage(let detail):
                    if let self, self.gate.admit(.storageNotice, ticket) {
                        let name = ticket.tab.map(self.sessionName)
                        self.noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: detail, session: name))
                    }
                case .failedCD, .failedLaunch:
                    break
                }
            }
            if case .failedCD(let directory) = outcome {
                let runAttachment = await host.attachment(of: handle)
                guard let self else { return }
                guard self.gate.admit(.exitFailedToStart, ticket, runAttachment: runAttachment), let tab = ticket.tab else {
                    self.releaseChecking(ticket, why: "failed-to-start verdict stale")
                    return
                }
                tab.remote?.phase = .failedToStart(directory: directory)
                tab.launchFailure = LaunchFailure(category: .cdFailed,
                                                  message: RemoteCopy.cannotEnter(directory, host: host.hostName))
                return
            }
            if case .failedLaunch(let reason) = outcome {
                let runAttachment = await host.attachment(of: handle)
                guard let self else { return }
                guard self.gate.admit(.exitFailedToStart, ticket, runAttachment: runAttachment), let tab = ticket.tab else {
                    self.releaseChecking(ticket, why: "failed-to-start verdict stale")
                    return
                }
                tab.remote?.phase = .failedToStart(directory: tab.projectPath)
                tab.launchFailure = LaunchFailure(category: .transport,
                                                  message: RemoteCopy.launchFailed(host.hostName, reason: reason))
                return
            }
            // A pending run is checked once more at its exit: its agent
            // may still be running there (a dropped connection).
            if pending, let self {
                let identity = await host.identify(handle)
                if case .adopted(let id, let directory) = identity {
                    await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
                } else if case .known(let id, let directory) = identity {
                    await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
                }
            }
            let liveness = await host.exitCheck(handle)
            let runAttachment = await host.attachment(of: handle)
            guard let self else { return }
            guard self.gate.admit(.exitVerdict, ticket, runAttachment: runAttachment), let tab = ticket.tab else {
                // Another client took the run meanwhile, so this verdict is
                // stale and is not applied; the tab must still leave
                // Checking, which has no band and no way out.
                self.releaseChecking(ticket, why: "verdict stale (run attachment \(runAttachment.map(String.init) ?? "none"))")
                return
            }
            RemoteLog.notice("\(host.hostName) \(handle): host says \(liveness)\(mayReattach ? ", reattaching if present" : "")")
            var wantDiagnostics = false
            // A Stop chosen while the check was out owns the tab's fate,
            // out or answered (`stopping`, `stopFailed`, or back to
            // disconnected): the verdict neither reconnects nor resumes
            // the tab, nor takes its band. The run's end, if that is what
            // it found, is recorded all the same.
            guard tab.remote?.phase == .checking else { return }
            switch liveness {
            case .present:
                tab.remote?.phase = .disconnected
                // The session is there and the connection failed: back
                // into it, on Temple's own.
                if mayReattach { self.reattach(tab, host: host) }
            case .unknown(let reason):
                tab.remote?.phase = .unknown(reason: reason)
                // An agent that ended at once as the server's only session
                // takes the server with it, and the check can't tell; what
                // it printed is still shown, and proves nothing either way.
                wantDiagnostics = early
                // The host could not say: it is asked again for a while.
                // A restart or a server gone with nothing running the
                // session never gets here: the host side settles those
                // (ADR-068, ADR-075).
                if mayReattach { self.scheduleRecheck(tab, host: host, handle: handle, delays: self.recheckDelays) }
            case .unreachable(let reason):
                // Asked until it answers, however this client ended: the
                // band says so. A connection that kept dropping is asked
                // only at the steady interval.
                tab.remote?.phase = .waiting(reason: reason)
                self.scheduleRecheck(tab, host: host, handle: handle, delays: exhausted ? [] : self.recheckDelays)
            case .hostRestarted where !early || creating || state.resumedAfterAbsence:
                self.hostRestarted(tab, host: host, handle: handle)
            case .serverGone where tab.remote?.endWatched == false && (!early || creating || state.resumedAfterAbsence):
                // The agent ended while nobody watched it (the connection
                // was down): nobody ended it, so its tab stays and resumes
                // when shown, as after a restart. One the person saw end
                // closes as any finished agent does (below).
                self.stoppedUnseen(tab, host: host, handle: handle)
            case .absent, .hostRestarted, .serverGone:
                if !creating, !state.resumedAfterAbsence, early, tab.sessionID != nil,
                   !(liveness == .serverGone && state.evidenceSeen && !connectionFailed) {
                    // The attach found nothing there: the end is proven, so
                    // the session resumes from its transcript, once. Not a
                    // server gone after an attach that reached the session
                    // and ended cleanly: that was the person's /exit of its
                    // last session (ADR-075).
                    tab.remote?.resumedAfterAbsence = true
                    tab.dropSurface()
                    self.model.ensureSurface(for: tab)
                } else if early {
                    // An agent that died at once keeps its tab, with what it
                    // printed when that can be had.
                    tab.remote?.phase = .exitedEarly
                    wantDiagnostics = true
                } else {
                    // Temple's own attach found nothing there: nobody saw
                    // the agent finish, so the close is said (one that
                    // finishes later, under the person's eyes, closes as a
                    // local one does).
                    self.agentFinished(tab, host: host, handle: handle, say: automatic && soon)
                }
            }
            guard wantDiagnostics else { return }
            let diagnosticsTicket = self.gate.ticket(for: tab)
            let raw = await host.diagnostics(handle)
            let diagnosticsAttachment = await host.attachment(of: handle)
            guard let raw, self.gate.admit(.exitDiagnostics, diagnosticsTicket, runAttachment: diagnosticsAttachment),
                  let tab = diagnosticsTicket.tab else { return }
            tab.remote?.diagnostics = RemoteCopy.diagnosticLines(raw)
        }
    }

    /// A verdict that is not applied (stale: another client attached to
    /// the run meanwhile) leaves the tab where the person can act: a tab
    /// still Checking, with no process of its own, becomes Disconnected,
    /// whose band has Reconnect. A tab that moved on is left alone.
    private func releaseChecking(_ ticket: RemoteTicket, why: String) {
        guard gate.valid(ticket), let tab = ticket.tab, tab.remote?.phase == .checking, !tab.hasLiveProcess else { return }
        RemoteLog.notice("\(tab.host.rawValue) \(tab.remote?.handle ?? "-"): \(why); tab shows Reconnect")
        tab.remote?.phase = .disconnected
    }

    // MARK: Reconnect, Resume anyway, the unconfirmed conversation

    /// Opens a disconnected tab again: an attach, never a creation, while
    /// the run is not Ended. `evenIfRunning` applies to this one open only,
    /// if the run has ended and this falls through to a resume (ADR-069).
    public func reconnect(_ tab: SessionTab, evenIfRunning: Bool = false) {
        guard tab.remote != nil, !tab.hasLiveProcess, !isQuitting else { return }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        // Bound to the run the tab was in (`ensureSurface` sees the state):
        // from Unknown every open only attaches (Resume anyway is the way
        // out), and from Disconnected too, unless that run is proven ended.
        model.ensureSurface(for: tab, evenIfRunning: evenIfRunning)
    }

    /// Temple's own reattach, after a connection failure the host answered
    /// about with "present": an attach, never a creation or a resume, and
    /// not a person's open.
    private func reattach(_ tab: SessionTab, host: RemoteSessionHost) {
        guard tab.remote != nil, !tab.hasLiveProcess, !isQuitting else { return }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        ensureSurface(for: tab, on: host, resumeAnyway: false, automatic: true)
    }

    /// The agent finished (a positive absence, not early): the tab closes,
    /// as a local one does; a pending Codex tab that was typed into keeps
    /// the question of which session it was, one never typed into is let
    /// go with its run.
    private func agentFinished(_ tab: SessionTab, host: RemoteSessionHost, handle: String, say: Bool = false) {
        if isPending(tab) {
            if tab.inputSubmitted {
                tab.remote?.phase = .endedPending
                loadSuggestions(tab, host: host, handle: handle)
            } else {
                model.removeTab(tab.id)
                pendingWrite(host, tab.host) { try await host.dismissRun(handle) }
            }
        } else if say {
            sessionGone(tab, host: host)
        } else {
            model.removeTab(tab.id)
        }
    }

    /// The host restarted under the session, which ended it: nobody closed
    /// it, so its tab stays, with what it showed. Nothing is resumed on
    /// Temple's own: Resume, or any open of the tab, does (`reconnect`
    /// finds the run ended and takes the ordinary open). A pending tab has
    /// no id to resume: it ends as any pending tab does.
    private func hostRestarted(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        if isPending(tab) { return agentFinished(tab, host: host, handle: handle) }
        tab.remote?.phase = .hostRestarted
        shown(tab)
    }

    /// Temple came forward, or its window came back from the Dock: the tab
    /// on screen is shown again (ADR-075).
    public func windowCameForward() {
        guard let tab = model.activeTab, tab.remote != nil else { return }
        shown(tab)
    }

    /// The tab's tmux server went while the connection was down, and
    /// nothing on the host runs the session (ADR-075): as a restart, the
    /// tab stays and resumes when shown.
    private func stoppedUnseen(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        if isPending(tab) { return agentFinished(tab, host: host, handle: handle) }
        tab.remote?.phase = .serverGone
        shown(tab)
    }

    /// The tab is on screen and has no client (ADR-075). Nothing here asks
    /// the person anything:
    ///
    /// - a session whose agent stopped while nobody watched (its host
    ///   restarted, or its tmux server went) resumes now;
    /// - one waiting for its host asks the host now.
    ///
    /// A session resumes on its own once per stretch of life: one whose
    /// resumed agent ends at once again keeps its band. One whose state the
    /// host can't give at all (rare since the host side settles restarts
    /// and lost servers) is left to its band's Resume.
    func shown(_ tab: SessionTab) {
        guard model.activeTabID == tab.id, windowOnScreen(), tab.kind == .session, !tab.hasLiveProcess, !isQuitting,
              tab.alreadyRunning == nil, let state = tab.remote else { return }
        switch state.phase {
        case .hostRestarted, .serverGone:
            guard !state.resumedAfterAbsence, !state.autoResumed else { return }
            RemoteLog.notice("\(tab.host.rawValue) \(state.handle ?? "-"): resuming on screen after its agent stopped")
            tab.remote?.autoResumed = true
            reconnect(tab)
        case .waiting:
            guard let handle = state.handle, let host = remoteHost(for: tab) else { return }
            let now = Date()
            if let last = lastShownAsk[tab.id], now.timeIntervalSince(last) < recheckTriggerMinimumInterval { return }
            lastShownAsk[tab.id] = now
            scheduleRecheck(tab, host: host, handle: handle,
                            delays: [0] + Array(recheckDelays.dropFirst(state.recheckSpent)), uncounted: 1)
        default:
            break
        }
    }

    /// A session found gone by Temple's own doing (a reattach, a later
    /// check), not by an agent ending under the person's eyes: the tab
    /// closes as a finished agent's does, and one notice says so.
    private func sessionGone(_ tab: SessionTab, host: RemoteSessionHost) {
        let name = sessionName(tab), hostID = tab.host, sessionID = tab.sessionID
        model.removeTab(tab.id)
        if let sessionID, let sessionGoneHandler {
            sessionGoneHandler(hostID, sessionID)
        } else {
            noticeHandler?(hostID, RemoteCopy.tabClosedGone(name, host: host.hostName))
        }
    }

    /// While Temple can't tell after a connection failure, the host is
    /// asked again on a schedule: present reattaches, absent is the end,
    /// anything else waits for the next turn. A host that answers but can't
    /// say is asked to the end of `delays`, with the question still open; one
    /// that isn't answering is asked on, at `waitingInterval`, until it does
    /// (ADR-068). One schedule per tab; a person's open, a close, the host's
    /// removal or the quit ends it.
    /// `uncounted` leading delays are extra checks (a wake's), not part of
    /// `recheckDelays`, so they don't count toward `recheckSpent`.
    private func scheduleRecheck(_ tab: SessionTab, host: RemoteSessionHost, handle: String, delays: [TimeInterval],
                                 uncounted: Int = 0) {
        endRecheck(tab)
        var ticket = gate.ticket(for: tab)
        tab.remote?.recheckOperation = operations.run(host: tab.host, .exitCheck) { [weak self] in
            var turn = 0
            while true {
                let delay: TimeInterval
                if turn < delays.count {
                    delay = delays[turn]
                } else if case .waiting? = ticket.tab?.remote?.phase, let self {
                    delay = self.model.activeTabID == ticket.tab?.id
                        ? min(self.waitingInterval, self.shownWaitingInterval) : self.waitingInterval
                } else {
                    break
                }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let self, self.gate.valid(ticket), ticket.tab?.hasLiveProcess == false else { return }
                let liveness = await host.exitCheck(handle)
                let runAttachment = await host.attachment(of: handle)
                // A tab that never learned its run's count (a restored chip
                // whose reopen and ledger read both failed: attachment 0)
                // has no client of its own, so the run's count is its own.
                if let tab = ticket.tab, (tab.remote?.attachment ?? 0) == 0, let observed = runAttachment, observed > 0,
                   self.gate.valid(ticket) {
                    tab.remote?.attachment = observed
                    ticket = self.gate.ticket(for: tab)
                }
                guard self.gate.admit(.recheckVerdict, ticket, runAttachment: runAttachment),
                      let tab = ticket.tab else { return }
                switch tab.remote?.phase {
                case .unknown, .waiting: break
                default: return
                }
                if turn >= uncounted, turn < delays.count { tab.remote?.recheckSpent += 1 }
                turn += 1
                switch liveness {
                case .present:
                    RemoteLog.notice("\(host.hostName) \(handle): recheck found the run, reattaching")
                    tab.remote?.phase = .disconnected
                    tab.remote?.recheckOperation = nil
                    self.reattach(tab, host: host)
                    return
                case .absent:
                    RemoteLog.notice("\(host.hostName) \(handle): recheck found the run ended; closing the tab")
                    tab.remote?.recheckOperation = nil
                    self.agentFinished(tab, host: host, handle: handle, say: true)
                    return
                case .hostRestarted:
                    RemoteLog.notice("\(host.hostName) \(handle): recheck found the host restarted")
                    tab.remote?.recheckOperation = nil
                    self.hostRestarted(tab, host: host, handle: handle)
                    return
                case .serverGone:
                    RemoteLog.notice("\(host.hostName) \(handle): recheck found the session's server gone, and nothing running it")
                    tab.remote?.recheckOperation = nil
                    if tab.remote?.endWatched == true {
                        self.agentFinished(tab, host: host, handle: handle, say: true)
                    } else {
                        self.stoppedUnseen(tab, host: host, handle: handle)
                    }
                    return
                case .unknown(let reason):
                    RemoteLog.notice("\(host.hostName) \(handle): recheck still can't tell: \(reason)")
                    tab.remote?.phase = .unknown(reason: reason)
                case .unreachable(let reason):
                    RemoteLog.notice("\(host.hostName) \(handle): still waiting for the host: \(reason)")
                    tab.remote?.phase = .waiting(reason: reason)
                }
            }
            guard let self, self.gate.valid(ticket) else { return }
            RemoteLog.notice("\(host.hostName) \(handle): rechecks done, still can't tell; wake, a network change or Reconnect try again")
            ticket.tab?.remote?.recheckOperation = nil
        }
    }

    private func endRecheck(_ tab: SessionTab) {
        guard let operation = tab.remote?.recheckOperation else { return }
        operations.cancel(id: operation)
        tab.remote?.recheckOperation = nil
    }

    /// A wake from sleep, or a network path usable again: every tab waiting
    /// for its host, or whose connection failed and whose session's state
    /// the host could not give, asks it again now (and then on the schedule,
    /// from the start).
    public func connectivityMayHaveChanged() {
        guard !isQuitting else { return }
        let now = Date()
        if let last = lastConnectivityTrigger, now.timeIntervalSince(last) < recheckTriggerMinimumInterval { return }
        lastConnectivityTrigger = now
        for tab in model.tabs where tab.kind == .session && !tab.hasLiveProcess {
            guard let state = tab.remote, let handle = state.handle, let host = remoteHost(for: tab) else { continue }
            switch state.phase {
            case .waiting: break
            case .unknown where state.connectionFailed && !state.automaticAttachFailed: break
            default: continue
            }
            tab.remote?.recheckSpent = 0
            // A connection that kept dropping is asked once, not on the
            // schedule from its start.
            scheduleRecheck(tab, host: host, handle: handle,
                            delays: [recheckTriggerDelay] + (state.automaticAttachFailed ? [] : recheckDelays), uncounted: 1)
        }
    }

    /// The explicit way out of Unknown: a new run under a new handle that
    /// resumes the session; the old run is kept, so its Stop still works.
    /// From Unknown only: a host that isn't answering may be running it.
    public func resumeAnyway(_ tab: SessionTab) {
        guard let host = remoteHost(for: tab), tab.sessionID != nil, !tab.hasLiveProcess, !isQuitting,
              case .unknown? = tab.remote?.phase else { return }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        tab.remote?.phase = .disconnected
        ensureSurface(for: tab, on: host, resumeAnyway: true)
    }

    private func decisionPending(_ tab: SessionTab) -> Bool {
        if case .needsDecision? = tab.remote?.phase { return true }
        return false
    }

    /// Start a new session, for a session stopped with no transcript found
    /// (or none Temple could check): a fresh agent under the same id.
    public func startNewSession(_ tab: SessionTab) {
        guard let host = remoteHost(for: tab), decisionPending(tab), !isQuitting else { return }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        tab.remote?.phase = .disconnected
        ensureSurface(for: tab, on: host, resumeAnyway: false, startNew: true)
    }

    /// Resume, offered only when Temple couldn't check for the transcript.
    public func resumeUnconfirmed(_ tab: SessionTab) {
        guard let host = remoteHost(for: tab), tab.remote?.phase == .needsDecision(checked: false), !isQuitting else { return }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        tab.remote?.phase = .disconnected
        ensureSurface(for: tab, on: host, resumeAnyway: false, resumeUnconfirmed: true)
    }

    /// Discard (B4, B5: "Remove from Temple" or "Archive session", said per
    /// row): one meaning, a session that is not running here. Its runs are
    /// dismissed and its row let go (or archived, if the user named, pinned
    /// or colored it, or it has a transcript); the tab closes. It never
    /// stops anything: a stop is "Stop on <host>" in the row's menu.
    /// Durable work, owned to its end: the runs are dismissed, then the
    /// row is let go (or archived) if it is still the membership Discard
    /// was chosen for. Quit, retirement or a closed window change nothing
    /// of that; only the failure notice passes the gate.
    ///
    /// Never while quitting: the tab set is frozen then, so the tab would
    /// stay saved while its row went, and a saved tab with no row restores
    /// as a tab on this Mac (`restore`'s `row?.host ?? .local`). Its band
    /// comes back next launch instead.
    public func discard(_ tab: SessionTab) {
        guard !isQuitting, let host = remoteHost(for: tab), let sid = tab.sessionID, decisionPending(tab) else { return }
        let hostID = tab.host
        let ticket = gate.ticket(host: hostID)
        let key = SessionKey(id: sid, host: hostID)
        let incarnation = rowIncarnation(key)
        let lastOpened = rowLastOpened(key)
        let name = sessionName(tab)
        // Held here, not looked up later: the disposition is durable work
        // and must not depend on this model outliving the window.
        let disposition = discardHandler
        model.removeTab(tab.id)
        model.forgetClosedTabs(session: key)
        operations.run(host: hostID, .write) { [weak self] in
            do {
                try await host.discard(sessionID: sid)
                if let incarnation { try disposition?(key, incarnation, lastOpened) }
            } catch {
                guard let self, self.gate.admit(.discardNotice, ticket) else { return }
                self.noticeHandler?(hostID, RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription, session: name))
            }
        }
    }

    // MARK: Files from this Mac

    /// Files dropped or pasted onto a tab on a host: the agent there reads
    /// files on its own machine, so each is copied to the host's temporary
    /// folder first, over the connection this tab was launched over, and
    /// the host's paths are what get typed. While they copy the tab says
    /// so; if any fails, nothing is typed and the tab says why. The copy
    /// is owned (a host change or the quit cancels it), its answer passes
    /// the gate, and the paths are typed only into the terminal the files
    /// were dropped on, still connected.
    func copyFiles(_ files: [URL], for tab: SessionTab, surface: TerminalSurface) async -> [String]? {
        guard let host = remoteHost(for: tab), let handle = tab.remote?.handle, let attachment = tab.remote?.attachment,
              tab.remote?.phase == .connected, !isQuitting else { return nil }
        let status = FileCopyStatus(names: files.map(Self.copyName), state: .copying)
        tab.fileCopy = status
        let ticket = gate.ticket(for: tab)
        var operation: UUID?
        let results: [RemoteFileCopy] = await withCheckedContinuation { continuation in
            operation = operations.run(host: tab.host, .query) {
                var results: [RemoteFileCopy] = []
                for file in files {
                    guard !Task.isCancelled else { results.append(.failed("")); break }
                    let result = await host.copyFile(file, handle: handle, attachment: attachment)
                    results.append(result)
                    if case .failed = result { break }
                }
                continuation.resume(returning: results)
            }
            if let operation { tab.remote?.copyOperations.insert(operation) }
        }
        if let operation { tab.remote?.copyOperations.remove(operation) }
        // The "Copying…" line is this copy's own, whatever became of the tab.
        if tab.fileCopy?.id == status.id { tab.fileCopy = nil }
        guard gate.admit(.fileCopyResult, ticket) else { return nil }
        // Its client ended while the file went (a detach, a dropped
        // connection, a stop): there is no agent to type into, and the tab
        // already says what became of it.
        guard tab.surface === surface, tab.hasLiveProcess, tab.remote?.phase == .connected else { return nil }
        for (index, result) in results.enumerated() {
            guard case .failed(let reason) = result else { continue }
            RemoteLog.error("\(host.hostName) \(handle): a dropped file wasn't copied: \(reason)")
            tab.fileCopyFailures.append(FileCopyStatus(names: [status.names[index]], total: files.count,
                                                       state: .failed(reason)))
            return nil
        }
        let paths = results.compactMap { if case .copied(let path) = $0 { path } else { nil } }
        return paths.count == files.count ? paths : nil
    }

    /// The tab's client ended or the tab is closing: its copies are not
    /// wanted any more (their ssh is killed), and nothing about them is said.
    func cancelCopies(_ tab: SessionTab) {
        for operation in tab.remote?.copyOperations ?? [] { operations.cancel(id: operation) }
        tab.remote?.copyOperations = []
        tab.fileCopy = nil
        tab.fileCopyFailures = []
    }

    /// A file's name as the tab says it; an image pasted or dragged with no
    /// file of its own is "the image", not the name Temple gave it.
    static func copyName(_ file: URL) -> String {
        let spilled = FileManager.default.temporaryDirectory
            .appendingPathComponent("Temple/\(TerminalHandoff.spilledImagesFolder)", isDirectory: true)
            .standardizedFileURL.path + "/"
        return file.standardizedFileURL.path.hasPrefix(spilled) ? RemoteCopy.pastedImage : file.lastPathComponent
    }

    /// Cancel, on a tab still connecting past the startup deadline: its
    /// client goes; the exit check decides what is known; nothing is
    /// created in its place.
    public func cancelConnect(_ tab: SessionTab) {
        guard tab.remote?.phase == .connected, tab.hasLiveProcess, let surface = tab.surface else { return }
        tab.remote?.resumedAfterAbsence = true
        tab.remote?.stillConnecting = false
        surface.terminate()
    }

    // MARK: Close

    enum Close {
        /// ⌘W, ✕, the CLI: an idle agent is stopped now; a tab that is not
        /// connected stops it if the host answers. Either way the tab goes;
        /// the stop stays owned until its outcome is written, and a stop not
        /// confirmed leaves it running with one notice.
        case stopIfRunning
        /// The working prompt's Detach: the agent keeps working.
        case detach
        /// The working prompt's Stop: the tab stays until the outcome is known.
        case stop
    }

    public func confirmDetach() {
        guard let tab = model.pendingRemoteCloseTab else { model.pendingRemoteCloseTabID = nil; return }
        model.pendingRemoteCloseTabID = nil
        model.recordClosed(tab)
        close(tab, .detach)
    }

    public func confirmStop() {
        guard let tab = model.pendingRemoteCloseTab else { model.pendingRemoteCloseTabID = nil; return }
        model.pendingRemoteCloseTabID = nil
        model.recordClosed(tab)
        close(tab, .stop)
    }

    public func cancelClose() { model.pendingRemoteCloseTabID = nil }

    /// The command line's `close --force` on a working tab: detach, never stop.
    public func detach(_ tabID: SessionTab.ID) {
        guard !isQuitting, let tab = model.tabs.first(where: { $0.id == tabID }), tab.remote != nil else { return }
        model.recordClosed(tab)
        close(tab, .detach)
    }

    func close(_ tab: SessionTab, _ how: Close) {
        // A close ends the question: nothing asks the host for a tab that went.
        endRecheck(tab)
        cancelCopies(tab)
        if isPending(tab), tab.remote?.handle != nil {
            closePending(tab, how)
            return
        }
        let host = remoteHost(for: tab)
        let handle = tab.remote?.handle
        let live = tab.hasLiveProcess
        let agent = tab.agent, hostID = tab.host
        let name = sessionName(tab)
        // Temple's own client goes first, on this side (note 4); the stop
        // then requires that nobody is attached, in one server-side check.
        func detachClient() {
            guard live, let surface = tab.surface else { return }
            model.closingTabIDs.insert(tab.id)
            surface.terminate()
        }
        switch how {
        case .detach:
            detachClient()
            model.removeTab(tab.id)
        case .stopIfRunning:
            let mayRun = tab.remote?.mayBeRunning ?? false
            if case .stopFailed? = tab.remote?.phase {
                // Already left running and listed: closing just closes.
                model.removeTab(tab.id)
                return
            }
            detachClient()
            model.removeTab(tab.id)
            guard mayRun, let host, let handle else { return }
            let ticket = gate.ticket(host: hostID)
            startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: live) { [weak self] result in
                guard let self, self.gate.admit(.closeStopNotice, ticket) else { return }
                self.notice(result, host: host, hostID: hostID, session: name)
            }
        case .stop:
            guard let host, let handle else {
                detachClient()
                model.removeTab(tab.id)
                // A restored chip never opened this run has no handle of
                // its own: its session's live run on the host is stopped by
                // row, as "Stop on <host>" does, with no Temple client
                // attached (there is none), and the outcome said once.
                if let host, handle == nil, let sid = tab.sessionID { stopByRow(sessionID: sid, host: host, hostID: hostID) }
                return
            }
            tab.remote?.phase = .stopping
            let ticket = gate.ticket(for: tab)
            let noticeTicket = gate.ticket(host: hostID)
            detachClient()
            startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: live) { [weak self] result in
                guard let self else { return }
                guard self.gate.admit(.explicitStopOutcome, ticket), let tab = ticket.tab else {
                    // The tab went meanwhile: what happened is said once, if
                    // the app is not quitting and the host is the same.
                    if self.gate.admit(.closeStopNotice, noticeTicket) {
                        self.notice(result, host: host, hostID: hostID, session: name)
                    }
                    return
                }
                switch result {
                case .stopped:
                    self.model.removeTab(tab.id)
                case .leftRunning(let reason, let detail):
                    tab.remote?.phase = .stopFailed(reason == .anotherClientAttached
                        ? RemoteCopy.notStoppedAttached
                        : RemoteCopy.couldNotStop(host.hostName, agent: agent,
                                                  reason: detail ?? "the host didn't confirm the stop"))
                case .unrecorded(let detail):
                    tab.remote?.phase = .stopFailed(RemoteCopy.unrecorded(host.hostName, detail: detail))
                }
            }
        }
    }

    // MARK: Restart (Mentes 339281ee)

    /// What the tab's agent has running on the host, for Restart's question.
    func runningCommands(_ tab: SessionTab, completion: @escaping @MainActor (RunningCommands) -> Void) {
        guard let host = remoteHost(for: tab), let handle = tab.remote?.handle else {
            completion(.unknown(reason: RemoteCopy.notSetUp(tab.host.rawValue)))
            return
        }
        Task { @MainActor in completion(await host.runningCommands(handle)) }
    }

    /// Stops the tab's run on the host, then opens the session again in the
    /// same tab, as a person's Reconnect does after a proven end: a new run
    /// under the host's current login-shell environment, resumed once
    /// something was sent. A stop that did not happen says so in the tab,
    /// as Stop does.
    func restart(_ tab: SessionTab) {
        guard let host = remoteHost(for: tab), let handle = tab.remote?.handle, tab.hasLiveProcess, !isQuitting else { return }
        endRecheck(tab)
        cancelCopies(tab)
        let hostID = tab.host, agent = tab.agent
        tab.remote?.phase = .stopping
        let ticket = gate.ticket(for: tab)
        if let surface = tab.surface {
            model.closingTabIDs.insert(tab.id)
            surface.terminate()
        }
        startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: true) { [weak self] result in
            guard let self, self.gate.admit(.explicitStopOutcome, ticket), let tab = ticket.tab else { return }
            switch result {
            case .stopped:
                tab.dropSurface()
                tab.launchPreparationError = nil
                tab.activity = .idle
                tab.remote?.phase = .disconnected
                // A CLI moved or updated on the host since the PATH was
                // cached is found: the new run reads it again.
                tab.remote?.freshEnvironment = true
                self.ensureSurface(for: tab, on: host, resumeAnyway: false)
                if self.model.activeTabID == tab.id { tab.surface?.focus() }
            case .leftRunning(let reason, let detail):
                tab.remote?.phase = .stopFailed(reason == .anotherClientAttached
                    ? RemoteCopy.notStoppedAttached
                    : RemoteCopy.couldNotStop(host.hostName, agent: agent,
                                              reason: detail ?? "the host didn't confirm the stop"))
            case .unrecorded(let detail):
                tab.remote?.phase = .stopFailed(RemoteCopy.unrecorded(host.hostName, detail: detail))
            }
        }
    }

    /// A stop, owned until its outcome is written. Cancelled before its
    /// answer (the host changed, the quit's window closed), it is recorded
    /// left running with the canceller's reason; never retried. The
    /// completion is UI only: each caller gates it.
    private func startStop(host: RemoteSessionHost, hostID: HostID, handle: String, fromAttachedTab: Bool,
                           completion: @escaping @MainActor (RemoteStopResult) -> Void) {
        operations.run(host: hostID, .stop, onCancel: { reason in
            await host.leaveRunning(handle, reason: reason)
        }) { [weak self] in
            guard let result = try? await host.stop(handle, fromAttachedTab: fromAttachedTab) else { return }
            self?.ended(result, host: hostID, handle: handle)
            completion(result)
        }
    }

    /// A stop that did not happen, said once in the sidebar, naming the
    /// session (its tab may be gone).
    private func notice(_ result: RemoteStopResult, host: RemoteSessionHost, hostID: HostID, session: String) {
        switch result {
        case .stopped:
            break
        case .leftRunning(let reason, let detail):
            noticeHandler?(hostID, RemoteCopy.leftRunning(host.hostName, session: session, reason: reason, detail: detail))
        case .unrecorded(let detail):
            noticeHandler?(hostID, RemoteCopy.unrecorded(host.hostName, detail: detail, session: session))
        }
    }

    /// A session's name as a notice gives it: its row's title in quotes,
    /// or "the new Codex session in temple".
    func sessionName(_ tab: SessionTab) -> String {
        let title = tab.sessionKey.flatMap { model.sessionRow($0)?.namedTitle }
        return RemoteCopy.sessionName(title: title, agent: tab.agent, directory: tab.projectPath)
    }

    /// The tab of a session on a host whose agent is working (busy with a
    /// task) right now, by its session or its run: Stop asks first for
    /// such an agent (S12); one waiting for input, or with no live tab
    /// here, stops at once. Read as a close reads it.
    public func workingTab(host hostID: HostID, sessionID: String? = nil, handle: String? = nil) -> SessionTab? {
        guard let tab = model.tabs.first(where: { tab in
            tab.kind == .session && tab.host == hostID && tab.remote != nil
                && ((sessionID != nil && tab.sessionID == sessionID) || (handle != nil && tab.remote?.handle == handle))
        }), tab.hasLiveProcess else { return nil }
        if model.isAtRestNow(tab) { model.settleNow(tab) }
        return tab.activity == .running ? tab : nil
    }

    /// The Stop question for a working agent, naming the session: "may
    /// still be working" for a tab reattached a moment ago (the close
    /// prompt's rule, `workingIsUncertain`), "is working" once that is
    /// known; its tab closes only when one is open; resuming later is said
    /// only when `resumable`.
    public func stopQuestion(host hostID: HostID, agent: Agent, title: String, sessionID: String? = nil,
                             handle: String? = nil, resumable: RemoteCopy.Resumability) -> (title: String, message: String) {
        let tab = model.tabs.first { tab in
            tab.kind == .session && tab.host == hostID && tab.remote != nil
                && ((sessionID != nil && tab.sessionID == sessionID) || (handle != nil && tab.remote?.handle == handle))
        }
        let message = RemoteCopy.stopWorkingMessage(agent: agent, uncertain: tab.map(model.workingIsUncertain) ?? false,
                                                    tabOpen: tab?.hasLiveProcess ?? false, resumable: resumable)
        return (RemoteCopy.stopWorkingTitle(title, host: hostID.rawValue), message)
    }

    /// "Stop on <host>" from a row's menu: through its tab when it has a
    /// connected one (Temple's client is detached first), otherwise with no
    /// Temple client attached.
    public func stopSession(sessionID: String, host hostID: HostID) {
        if let tab = model.tabs.first(where: { $0.kind == .session && $0.sessionID == sessionID && $0.host == hostID }),
           tab.remote != nil {
            model.recordClosed(tab)
            close(tab, tab.hasLiveProcess ? .stop : .stopIfRunning)
            return
        }
        guard let host = model.launcherForHost(hostID) as? RemoteSessionHost else { return }
        stopByRow(sessionID: sessionID, host: host, hostID: hostID)
    }

    /// A stop of a session's live run with no tab of it open here: the
    /// run is looked up by row, stopped with no Temple client attached,
    /// and a stop that did not happen is said once, naming the row.
    private func stopByRow(sessionID: String, host: RemoteSessionHost, hostID: HostID) {
        let row = model.sessionRow(SessionKey(id: sessionID, host: hostID))
        let name = RemoteCopy.sessionName(title: row?.namedTitle, agent: row?.agent ?? .claude,
                                          directory: row?.directory ?? "")
        let ticket = gate.ticket(host: hostID)
        // One stop from the moment it is asked for, the run's lookup
        // included: the quit lets it run inside its window (a lookup run
        // as a query would be cancelled, and the stop never started);
        // cancelled before its answer, it is recorded left running once
        // the run is known, as any stop is.
        let resolved = ResolvedStop()
        operations.run(host: hostID, .stop, onCancel: { reason in
            // Whichever of the two learns the other's part second records
            // the outcome (both run on the main actor, each setting its
            // part before reading the other's): a cancellation before the
            // run was known still ends as a stop that did not happen.
            resolved.reason = reason
            if let handle = resolved.handle { await host.leaveRunning(handle, reason: reason) }
        }) { [weak self] in
            let found: String?
            do { found = try await host.liveRunHandle(sessionID: sessionID) } catch {
                // The run store could not be read: the chip is gone, so the
                // stop that did not happen is said once (nothing is retried).
                guard let self, self.gate.admit(.rowStopNotice, ticket) else { return }
                self.noticeHandler?(hostID, RemoteCopy.couldNotFindRun(host.hostName, session: name,
                                                                       detail: error.localizedDescription))
                return
            }
            guard let handle = found else { return }
            if Task.isCancelled {
                resolved.handle = handle
                if let reason = resolved.reason { await host.leaveRunning(handle, reason: reason) }
                return
            }
            guard let self, self.gate.launcher(hostID).map(ObjectIdentifier.init) == ticket.launcher else { return }
            resolved.handle = handle
            guard let result = try? await host.stop(handle, fromAttachedTab: false) else { return }
            self.ended(result, host: hostID, handle: handle)
            guard self.gate.admit(.rowStopNotice, ticket) else { return }
            self.notice(result, host: host, hostID: hostID, session: name)
        }
    }

    /// A stop by row's two parts, each learned on its own: the run it
    /// resolved, and the reason it was cancelled with, if it was.
    @MainActor private final class ResolvedStop {
        var handle: String?
        var reason: RemoteLeftRunningReason?
    }

    /// A stop that was confirmed: said to the app, which takes the run out
    /// of any sidebar line that still counts it as running.
    private func ended(_ result: RemoteStopResult, host: HostID, handle: String) {
        if result == .stopped { runEndedHandler?(host, handle) }
    }

    /// Stop, from "Running sessions on <host>": a tracked run, no Temple client
    /// attached (a connected tab of it is stopped through the tab). The
    /// stop is owned here, so closing the sheet abandons nothing; the
    /// sheet gates its own completion.
    public func stopTracked(handle: String, host hostID: HostID, agent: Agent,
                            completion: @escaping @MainActor (RemoteStopResult) -> Void) {
        guard let host = model.launcherForHost(hostID) as? RemoteSessionHost else { return }
        if let tab = model.tabs.first(where: { $0.host == hostID && $0.remote?.handle == handle }), tab.hasLiveProcess {
            tab.remote?.phase = .stopping
            let ticket = gate.ticket(for: tab)
            model.closingTabIDs.insert(tab.id)
            tab.surface?.terminate()
            startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: true) { [weak self] result in
                if let self, self.gate.admit(.trackedStopTabOutcome, ticket), let tab = ticket.tab {
                    if result == .stopped { self.model.removeTab(tab.id) } else { tab.remote?.phase = .disconnected }
                }
                completion(result)
            }
            return
        }
        // A tab of the run with no client (disconnected, or unknown): the
        // stop owns it from here, so nothing reattaches it meanwhile.
        if let tab = model.tabs.first(where: { $0.host == hostID && $0.remote?.handle == handle }) {
            endRecheck(tab)
            tab.remote?.phase = .stopping
            let ticket = gate.ticket(for: tab)
            startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: false) { [weak self] result in
                if let self, self.gate.admit(.trackedStopTabOutcome, ticket), let tab = ticket.tab {
                    if result == .stopped { self.model.removeTab(tab.id) } else { tab.remote?.phase = .disconnected }
                }
                completion(result)
            }
            return
        }
        startStop(host: host, hostID: hostID, handle: handle, fromAttachedTab: false, completion: completion)
    }

    // MARK: A host removed or edited

    /// Retires a host's connection context before its registry entry goes:
    /// its launcher queries nothing more, every operation of its is
    /// cancelled (a stop recorded left running), every ticket taken for it
    /// fails the gate (its launcher is no longer the host's), and connected
    /// tabs are detached (their agents keep running; the next Open uses
    /// whatever the host is now).
    public func retireHost(_ hostID: HostID) {
        (model.launcherForHost(hostID) as? RemoteSessionHost)?.retire()
        operations.cancel(host: hostID)
        for tab in model.tabs where tab.kind == .session && tab.host == hostID && tab.remote != nil {
            tab.remote?.openToken = UUID()
            tab.remote?.confirming = nil
            tab.remote?.retrying = false
            // The connection that failed was the old host's: nothing
            // reattaches through the new one until a person opens the tab.
            tab.remote?.connectionFailed = false
            tab.remote?.recheckOperation = nil
            if tab.remote?.handle == nil {
                tab.remote = nil
                continue
            }
            if tab.hasLiveProcess, let surface = tab.surface {
                hostRetiredTabs.insert(tab.id)
                surface.terminate()
            } else if case .waiting? = tab.remote?.phase {
                // Nothing asks the old host any more.
                tab.remote?.phase = .disconnected
            } else if tab.remote?.phase == .checking || tab.remote?.phase == .stopping || tab.remote?.phase == .opening {
                // An open of a run cancelled with the host: disconnected,
                // so Reconnect is there once the host is back (left
                // "opening", it would never open again).
                tab.remote?.phase = .disconnected
            }
        }
    }

    /// What a tab on a removed host can do once the host is back, by its
    /// state: a run it was attached to (disconnected, or unknown) gets
    /// Reconnect; no remote state (never opened, or retired while opening a
    /// new run) opens when clicked; any other phase keeps its own band's
    /// actions.
    public static func removedHostTab(_ remote: RemoteTabState?) -> RemoteCopy.RemovedHostTab {
        guard let remote else { return .open }
        switch remote.phase {
        case .connected, .disconnected, .unknown, .waiting, .checking, .stopping, .opening: return .reconnect
        case .hostRestarted, .serverGone, .needsDecision, .endedPending, .failedToStart, .exitedEarly, .stopFailed: return .other
        }
    }

    // MARK: Quit

    /// The quit began: what only looks (opens, polls, checks, queries) is
    /// cancelled; stops a close already started carry on inside the window.
    func quitBegan() {
        operations.cancelForQuit()
        // The frozen tab set is written now: what it holds is handed over.
        settleHandOvers()
    }

    /// The quit's plan for one tab on a host: Temple stops no agent there,
    /// working or idle (owner's decision). A live client is detached at once
    /// (no exit input, which tmux would deliver to the agent), so its
    /// surface is returned; a tab with no live client needs nothing. Every
    /// run, a pending Codex one included, is left as it is and comes back
    /// as a tab next launch, where closing it stops it as any close does.
    /// No completion touches a tab from here on: the gate refuses
    /// everything while quitting.
    func quitPlan(for tab: SessionTab) -> TerminalSurface? {
        guard tab.remote != nil, let surface = tab.surface, tab.hasLiveProcess else { return nil }
        // Said once at the next launch ("from before you quit"), while it
        // is still running there and not open in a tab: a durable write,
        // which the quit's barrier waits for.
        if let host = remoteHost(for: tab), let handle = tab.remote?.handle, flaggedAtQuit.insert(handle).inserted {
            operations.run(host: tab.host, .write) { await host.leaveRunning(handle, reason: .detachedAtQuit) }
            // A creation the quit caught before its launch reached the host
            // (its staging was just cancelled) is recorded failed, so the
            // next launch's open creates again instead of attaching to a
            // session that never existed; one that may have run is unproven,
            // attach-only. A collected creation is left as it is.
            if tab.remote?.creating == true {
                operations.run(host: tab.host, .write) { _ = await host.markCreationUnproven(handle) }
            }
        }
        return surface
    }

    /// Runs flagged by this quit's plan (asked for more than once, a run
    /// is flagged once).
    private var flaggedAtQuit: Set<String> = []

    // MARK: Codex identity (docs/designs/remote-ssh.md section 3, phase 1b)

    /// A new Codex or Antigravity session on a host whose id Temple has not
    /// learned yet.
    func isPending(_ tab: SessionTab) -> Bool { tab.kind == .session && tab.sessionID == nil && tab.agent.mintsOwnID }

    /// Input evidence per pending run, kept by handle: whether "typed into"
    /// is written with the run (`committed`), being written, or not yet.
    enum InputEvidence { case none, inFlight, committed }
    private var inputEvidence: [String: InputEvidence] = [:]
    /// How many times, and how far apart, a failed input write is tried.
    var inputWriteRetries: [TimeInterval] = [0.5, 1]

    /// Ids core refused for a run (another host's or another agent's): not
    /// claimed again on schedule (round 2), only on the user's Try again or
    /// once the conflicting row has gone.
    private var refusedClaims: [String: (session: SessionKey, reason: String)] = [:]
    /// Runs handed over to `open_tabs` whose mark (`tab_closed_at`) is not
    /// written yet, by handle (round 4). Each holds the run store itself, so
    /// it is finished whatever becomes of its host; it is kept until the
    /// write commits, and finished when its tab set is written or its tab
    /// is gone: at the hand-over, at any tab's close, at the quit, and at
    /// the next launch's restore (where the run comes back and owes it
    /// again).
    private struct HandOver {
        let ledger: RemoteRunLedger
        /// The claim it is owed for: the mark is written only while the
        /// run still holds it in the write's own statement.
        let sessionID: String
        let hostID: HostID
        let hostName: String
        let tabID: SessionTab.ID
        /// The model's acknowledged saves when it was owed: a later one
        /// wrote the tab set with this tab in it (`.max`: none counts, only
        /// the tab's absence does).
        let savesBefore: Int
        var inFlight = false
        var said = false
    }
    private var handOvers: [String: HandOver] = [:]
    /// How many times, and how far apart, a hand-over's write is tried.
    var handOverRetries: [TimeInterval] = [0.5, 1]

    /// The identity schedule, in seconds after the run's `ok` (then each
    /// minute while attached).
    var identitySchedule: [TimeInterval] = [2, 5, 15, 60]
    var identityInterval: TimeInterval = 60
    /// Seconds after a prompt may have created the transcript.
    var inputIdentitySchedule: [TimeInterval] = [2, 8]
    private var inputIdentityRounds: Set<UUID> = []
    /// An activation checks again only when the last check is older.
    var activationRecheck: TimeInterval = 5
    private var lastIdentityCheck: [SessionTab.ID: Date] = [:]

    /// Opens a pending Codex session: a new run (no handle, or Start a new
    /// session), or the tab's own run by its handle (attach-only while it
    /// runs). Owned, and gated like every open.
    func ensurePending(_ tab: SessionTab, on host: RemoteSessionHost, startNew: Bool, automatic: Bool = false) {
        if tab.remote?.phase == .opening { return }
        endRecheck(tab)
        let handle = startNew ? nil : tab.remote?.handle
        var state = RemoteTabState(phase: .opening)
        state.handle = handle
        state.automatic = automatic
        state.automaticShortLived = automatic ? (tab.remote?.automaticShortLived ?? 0) : 0
        state.suggestions = startNew ? [] : (tab.remote?.suggestions ?? [])
        state.preparationFailures = automatic ? (tab.remote?.preparationFailures ?? 0) : 0
        state.recheckSpent = automatic ? (tab.remote?.recheckSpent ?? 0) : 0
        state.freshEnvironment = tab.remote?.freshEnvironment ?? false
        let fresh = state.freshEnvironment
        let previousAttachment = tab.remote?.attachment
        // A refusal this launch remembers for the run is said again whenever
        // it reopens, with Try again (round 3).
        if let handle, let refusal = refusedClaims[handle] {
            state.identityNote = refusal.reason
            state.identityRefused = true
        }
        tab.remote = state
        let ticket = gate.ticket(for: tab)
        let directory = tab.projectPath
        let agent = tab.agent
        let prompt = handle == nil ? tab.launchPrompt : nil
        operations.run(host: tab.host, .open) { [weak self] in
            let result: Result<RemotePendingOpenResult, Error>
            do { result = .success(try await host.openPending(agent: agent, handle: handle, directory: directory,
                                                                           freshEnvironment: fresh, prompt: prompt)) } catch {
                result = .failure(error)
            }
            guard let self, self.gate.admit(.pendingOpenResult, ticket), let tab = ticket.tab else {
                if case .success(.plan(let plan)) = result, plan.creating { await host.abandon(plan.handle) }
                return
            }
            // As for a known session: a Stop chosen meanwhile owns the tab.
            guard tab.remote?.phase == .opening else {
                if case .success(.plan(let plan)) = result, plan.creating { await host.abandon(plan.handle) }
                return
            }
            switch result {
            case .failure(let error):
                guard !(error is CancellationError) else { return }
                let attachFailure = error as? RemoteReattachFailure
                if !(error is RemoteRunNotTracked), let runHandle = attachFailure?.handle ?? handle {
                    // As for a known session's reattach: the handle is the
                    // only way back to a Codex run whose id is not known
                    // yet, so the tab keeps it and is asked about again.
                    // A run that is gone (dismissed, not tracked) has
                    // nothing to retry: refused as before.
                    let attachment = await self.keptAttachment(attachFailure?.attachment ?? previousAttachment,
                                                               handle: runHandle, host: host)
                    guard self.gate.valid(ticket), tab.remote?.phase == .opening else { return }
                    tab.remote?.handle = runHandle
                    self.keepRunAfterFailedAttach(tab, host: host, handle: runHandle, attachment: attachment,
                                                  error: error, automatic: automatic)
                    return
                }
                TempleUILog.launch.error("remote pending open refused: \(error.localizedDescription, privacy: .public)")
                tab.remote = nil
                tab.launchPreparationError = error.localizedDescription
                tab.activity = .exited(status: -1)
            case .success(.ended):
                tab.remote?.phase = .endedPending
                tab.activity = .exited(status: 0)
                if let handle { self.loadSuggestions(tab, host: host, handle: handle) }
            case .success(.identified(let id, let directory)):
                // Another Temple learned its id meanwhile: this tab is that
                // session now (joined like any claim), then opened as any
                // session is. The open this answered is over.
                tab.remote?.phase = .disconnected
                guard let handle else { return }
                await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
                guard tab.sessionID == id, self.model.tabs.contains(where: { $0 === tab }) else { return }
                // Temple's own reattach stays one: bound to this run, and
                // not a person's open of the session it turned out to be.
                if automatic {
                    let shortLived = tab.remote?.automaticShortLived ?? 0
                    let failures = tab.remote?.preparationFailures ?? 0
                    let spent = tab.remote?.recheckSpent ?? 0
                    // The tab's attachment from before this open: the
                    // `.opening` state this open put in place has none.
                    let attachment = previousAttachment
                    tab.remote = RemoteTabState(phase: .disconnected)
                    tab.remote?.handle = handle
                    tab.remote?.automatic = true
                    tab.remote?.automaticShortLived = shortLived
                    // The run's attachment and the retry schedule's place
                    // carry over: a known-session reattach that fails before
                    // reserving keeps checking the run as this tab's.
                    tab.remote?.preparationFailures = failures
                    tab.remote?.recheckSpent = spent
                    if let attachment { tab.remote?.attachment = attachment }
                    self.ensureSurface(for: tab, on: host, resumeAnyway: false, automatic: true)
                    return
                }
                tab.remote = nil
                self.model.ensureSurface(for: tab)
            case .success(.plan(let plan)):
                guard tab.surface == nil else {
                    if plan.creating { self.operations.run(host: tab.host, .write) { await host.abandon(plan.handle) } }
                    return
                }
                self.spawn(tab, plan: plan, host: host)
            }
        }
    }

    /// The bounded schedule (2, 5, 15 and 60 s after `ok`, then each minute
    /// while attached): each check owned, one host's checks serial (the
    /// host's own queue). Ends when the tab has its id, closes or detaches.
    private func startIdentity(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        if let running = tab.remote?.identityOperation { operations.cancel(id: running) }
        let ticket = gate.ticket(for: tab)
        var delays: [TimeInterval] = []
        var previous: TimeInterval = 0
        for at in identitySchedule {
            delays.append(max(0, at - previous))
            previous = at
        }
        let interval = identityInterval
        let agent = tab.agent
        tab.remote?.identityOperation = operations.run(host: tab.host, .identity) { [weak self] in
            var index = 0
            while !Task.isCancelled {
                let delay = index < delays.count ? delays[index] : interval
                index += 1
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled, let tab = ticket.tab, tab.remote?.phase == .connected,
                      self?.isPending(tab) == true else { return }
                guard let self, await self.checkIdentity(ticket, agent: agent, host: host, handle: handle) else { continue }
                return
            }
        }
    }

    /// One check; true when the tab's identity is settled (it has its id).
    @discardableResult
    private func checkIdentity(_ ticket: RemoteTicket, agent: Agent, host: RemoteSessionHost, handle: String) async -> Bool {
        if let id = ticket.tab?.id { lastIdentityCheck[id] = Date() }
        // Core refused this run's id: the walk would find and claim it again,
        // and core would refuse again. The question still comes.
        if refusedClaims[handle] != nil {
            await loadSuggestions(ticket, host: host, handle: handle)
            return false
        }
        let identity = await host.identify(handle)
        switch identity {
        case .adopted(let id, let directory), .known(let id, let directory):
            await adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
            // Settled only once the tab is that session. A failed write is
            // tried again on schedule; a refusal is remembered above.
            guard let tab = ticket.tab else { return true }
            return !isPending(tab)
        case .taken:
            guard gate.admit(.identityResult, ticket), let tab = ticket.tab else { return false }
            tab.remote?.identityNote = RemoteCopy.couldNotTell(agent)
            await loadSuggestions(ticket, host: host, handle: handle)
            return false
        case .storage(let detail):
            guard gate.admit(.identityNotice, ticket) else { return false }
            noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: detail))
            return false
        case .inconclusive(_, let lasting, let ended):
            // The question is asked once the automatic check can't answer:
            // for good (no /proc, a shared Codex server), when the agent
            // ended, or once something was typed (Codex writes its session
            // file from the first prompt).
            if lasting || ended || ticket.tab?.inputSubmitted == true {
                await loadSuggestions(ticket, host: host, handle: handle)
            }
            return false
        }
    }

    /// Activating a connected pending tab checks again (not more than once
    /// in a few seconds).
    func activated(_ tab: SessionTab) {
        guard isPending(tab), tab.remote?.phase == .connected, let handle = tab.remote?.handle,
              let host = remoteHost(for: tab) else { return }
        if let last = lastIdentityCheck[tab.id], Date().timeIntervalSince(last) < activationRecheck { return }
        lastIdentityCheck[tab.id] = Date()
        let ticket = gate.ticket(for: tab)
        let agent = tab.agent
        operations.run(host: tab.host, .identity) { [weak self] in
            await self?.checkIdentity(ticket, agent: agent, host: host, handle: handle)
        }
    }

    /// A claimed id (verified, or the user's yes). The claim is written;
    /// the core join and the row's folder are durable work too (only the
    /// quit defers them, to the next launch's reconciliation). A join core
    /// refuses leaves the claim in place and the tab says why. The tab becomes the
    /// session through the gate. `titleHint`: the first prompt of the
    /// candidate the user said yes to, which the row shows until its
    /// transcript's title arrives (display only, through the gate).
    private func adopted(_ id: String, agent: Agent, directory: String?, handle: String, host: RemoteSessionHost,
                         ticket: RemoteTicket, titleHint: String? = nil, linked: RemoteSuggestion? = nil) async {
        let hostID = ticket.host
        // While quitting the join waits for the next launch (the claim
        // stays unjoined); the gate below refuses the tab's part.
        if !isQuitting {
            let open = SessionOpen(id: id, host: hostID, via: .created, agent: agent, locator: nil)
            switch model.openedHandler?(open) ?? .joined {
            case .joined:
                if let directory { model.launchDirectoryHandler?(SessionKey(id: id, host: hostID), directory) }
                operations.run(host: hostID, .write) {
                    do { try await host.markJoined(handle) } catch {
                        // Unmarked, the next launch joins it again (idempotent).
                        TempleUILog.db.error("claim not marked joined: \(error.localizedDescription, privacy: .public)")
                    }
                }
            case .refused(let conflict):
                TempleUILog.launch.notice("remote \(agent.rawValue, privacy: .public) id refused by core: \(conflict.message, privacy: .public)")
                refusedClaims[handle] = (SessionKey(id: id, host: hostID), conflict.message)
                guard gate.admit(.identityResult, ticket), let tab = ticket.tab else { return }
                tab.remote?.identityNote = conflict.message
                tab.remote?.identityRefused = true
                tab.remote?.confirming = nil
                return
            case .failed(let error):
                // Core's row was not written: the claim stays unjoined, and
                // the next check (or the next launch) joins it again. The
                // tab stays pending and says so.
                TempleUILog.db.error("core join of a claimed \(agent.rawValue, privacy: .public) id failed: \(error.localizedDescription, privacy: .public)")
                guard gate.admit(.identityResult, ticket), let tab = ticket.tab else { return }
                tab.remote?.identityNote = RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription)
                tab.remote?.confirming = nil
                return
            }
        }
        guard gate.admit(.identityResult, ticket), let tab = ticket.tab, isPending(tab) else { return }
        // Display only, so it is the tab's part: nothing after its close,
        // the quit or the host's retirement (sol round 4).
        if let titleHint = titleHint?.trimmingCharacters(in: .whitespacesAndNewlines), !titleHint.isEmpty {
            model.titleHintHandler?(SessionKey(id: id, host: hostID), titleHint)
        }
        // Temple's own reattach is not the person's activity.
        if let at = tab.launchObservation?.at, tab.remote?.automatic != true { model.touchHandler?(SessionKey(id: id, host: hostID), at) }
        // An ended tab's title is the terminal's last, never the session's
        // own: the transcript's fill titles the row (the hint until then).
        // A tab whose stop is out learned its id at the last chance
        // (`closePending`): the stop decides the run, and the tab closes as
        // an identified one does, never becoming a resumable tab that a
        // save (or the quit's) could restore and resume after the stop.
        if tab.remote?.phase == .endedPending || tab.remote?.phase == .stopping {
            concludeEnded(tab, id: id, host: host)
            return
        }
        if !tab.title.isEmpty, !tab.agent.isPlaceholderTitle(tab.title, directory: tab.projectPath) { model.titleHandler?(SessionKey(id: id, host: hostID), tab.title) }
        becomeSession(tab, id: id, host: host)
        // Temple's own yes says so, in the tab only.
        if let linked {
            tab.remote?.identityNote = RemoteCopy.linkedOnItsOwn(linked, agent: tab.agent)
            tab.remote?.linkedOnItsOwn = true
        }
    }

    /// Its run ended: the yes records who it was (the claim and the join,
    /// already written), nothing more. The tab closes, as a local tab does
    /// when its agent exits, and the selection follows the active tab as
    /// after any close: the identified row, at the top of its project, is
    /// the way back, and resuming is the user's act, never this answer's
    /// (round 1). The tab never becomes the session, so no save of the tab
    /// set can hold a resumable tab of it: the run's own restoration is
    /// retired once the pending tab is gone (fix round).
    private func concludeEnded(_ tab: SessionTab, id: String, host: RemoteSessionHost) {
        let hostID = tab.host
        if let operation = tab.remote?.identityOperation { operations.cancel(id: operation) }
        tab.remote?.identityOperation = nil
        if let handle = tab.remote?.handle {
            refusedClaims[handle] = nil
            oweHandOver(handle: handle, sessionID: id, tabID: tab.id, host: host, hostID: hostID, untilGone: true)
        }
        // Its removal finishes the hand-over (`tabRemoved`).
        model.removeTab(tab.id)
    }

    /// The tab is that session from here on: in `open_tabs`, so its run is
    /// no longer restored from the runs (handed over, durably).
    private func becomeSession(_ tab: SessionTab, id: String, host: RemoteSessionHost) {
        tab.sessionID = id
        tab.isProvisional = false
        // A claimed id has a conversation (a session file): a later open
        // resumes it, never starts it again.
        tab.inputSubmitted = true
        tab.remote?.suggestions = []
        tab.remote?.identityNote = nil
        tab.remote?.confirming = nil
        tab.remote?.identityRefused = false
        if let operation = tab.remote?.identityOperation { operations.cancel(id: operation) }
        tab.remote?.identityOperation = nil
        if let handle = tab.remote?.handle { refusedClaims[handle] = nil }
        // Handed over only once the tab set is written: until then the run
        // is what restores this tab (round 2).
        if let handle = tab.remote?.handle { handOver(tab, handle: handle, host: host) }
    }

    /// The run now restores through `open_tabs`: its own restoration is
    /// retired (`tab_closed_at`) once the tab set is written, or once the
    /// tab is gone, whichever comes first, and not before.
    private func handOver(_ tab: SessionTab, handle: String, host: RemoteSessionHost) {
        guard let sessionID = tab.sessionID,
              oweHandOver(handle: handle, sessionID: sessionID, tabID: tab.id, host: host, hostID: tab.host,
                          untilGone: false) else { return }
        // The tab set's ordinary save: its acknowledgement settles this.
        model.persist()
        settleHandOvers()
    }

    /// Records that the run's restoration is to be retired. `untilGone`:
    /// only once its tab is gone (a tab that never becomes the session, so
    /// no save of the tab set holds it); otherwise also once a save has.
    @discardableResult
    private func oweHandOver(handle: String, sessionID: String, tabID: SessionTab.ID, host: RemoteSessionHost, hostID: HostID,
                             untilGone: Bool) -> Bool {
        guard let ledger = host.runLedger() else {
            TempleUILog.db.error("no run store to hand a run over with; it stays restorable by its run")
            return false
        }
        handOvers[handle] = HandOver(ledger: ledger, sessionID: sessionID, hostID: hostID, hostName: host.hostName, tabID: tabID,
                                     savesBefore: untilGone ? .max : model.acknowledgedSaves)
        return true
    }

    /// The model's own save of the tab set was written (round 5: no save
    /// is made for a hand-over; it waits on the ones that happen anyway).
    func tabSetSaved() { settleHandOvers() }

    /// A tab went (closed, detached, discarded, on any host): every hand-over
    /// whose tab is gone is finished, and every one that failed is tried
    /// again.
    func tabRemoved(_ tab: SessionTab) { settleHandOvers() }

    /// Finishes each hand-over whose tab is gone, or whose tab set has been
    /// written since it was owed (an acknowledged save the model made
    /// anyway); one already being written is left to finish. Never saves.
    func settleHandOvers() {
        guard handOvers.values.contains(where: { !$0.inFlight }) else { return }
        let open = Set(model.tabs.map(\.id))
        let saves = model.acknowledgedSaves
        for (handle, obligation) in handOvers where !obligation.inFlight
            && (saves > obligation.savesBefore || !open.contains(obligation.tabID)) {
            finishHandOver(handle)
        }
    }

    private func finishHandOver(_ handle: String) {
        guard var obligation = handOvers[handle] else { return }
        obligation.inFlight = true
        handOvers[handle] = obligation
        let retries = handOverRetries
        // Taken before the write: a host replaced meanwhile refuses it.
        let ticket = gate.ticket(host: obligation.hostID)
        operations.run(host: obligation.hostID, .write) { [weak self] in
            var failure: Error?
            for delay in [0] + retries {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                do {
                    try await obligation.ledger.markTabClosed(handle, sessionID: obligation.sessionID)
                    failure = nil
                    break
                } catch {
                    failure = error
                }
            }
            guard let self else { return }
            guard let failure else {
                self.handOvers[handle] = nil
                return
            }
            // Kept for the next close, quit or launch; said once, and logged
            // first, so a suppressed notice still leaves a diagnostic.
            self.handOvers[handle]?.inFlight = false
            guard self.handOvers[handle]?.said == false else { return }
            self.handOvers[handle]?.said = true
            TempleUILog.remote.notice("hand-over of \(handle, privacy: .public) not written: \(failure.localizedDescription, privacy: .public)")
            if self.gate.admit(.pendingWriteNotice, ticket) {
                self.noticeHandler?(obligation.hostID, RemoteCopy.unrecorded(obligation.hostName, detail: failure.localizedDescription))
            }
        }
    }

    /// Whether a run still owes its hand-over (tests).
    func owesHandOver(_ handle: String) -> Bool { handOvers[handle] != nil }

    /// A pending run's durable write, owned through close and quit; one
    /// that fails is said once (never swallowed).
    private func pendingWrite(_ host: RemoteSessionHost, _ hostID: HostID,
                              _ body: @escaping @MainActor () async throws -> Void) {
        let ticket = gate.ticket(host: hostID)
        operations.run(host: hostID, .write) { [weak self] in
            do { try await body() } catch {
                guard let self, self.gate.admit(.pendingWriteNotice, ticket) else { return }
                self.noticeHandler?(hostID, RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription))
            }
        }
    }

    /// The same, inside an operation already owned.
    private func reportWrite(_ host: RemoteSessionHost, _ ticket: RemoteTicket,
                             _ body: @MainActor () async throws -> Void) async {
        do { try await body() } catch {
            guard gate.admit(.pendingWriteNotice, ticket) else { return }
            noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription))
        }
    }

    /// Something was typed into a pending tab: kept with its run, so a
    /// relaunch still knows the conversation may exist.
    func inputSubmitted(_ tab: SessionTab) {
        guard isPending(tab), let handle = tab.remote?.handle, let host = remoteHost(for: tab) else { return }
        checkIdentityAfterInput(tab, host: host, handle: handle)
        guard inputEvidence[handle, default: .none] == .none else { return }
        inputEvidence[handle] = .inFlight
        let hostID = tab.host
        let ticket = gate.ticket(host: hostID)
        let retries = inputWriteRetries
        // Committed only once written; a failed write is tried again a few
        // times, then said, and the next Return tries afresh (round 2).
        operations.run(host: hostID, .write) { [weak self] in
            var failure: Error?
            for delay in [0] + retries {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
                do {
                    try await host.recordInput(handle)
                    failure = nil
                    break
                } catch {
                    failure = error
                }
            }
            guard let self else { return }
            self.inputEvidence[handle] = failure == nil ? .committed : InputEvidence.none
            if let failure, self.gate.admit(.pendingWriteNotice, ticket) {
                self.noticeHandler?(hostID, RemoteCopy.unrecorded(host.hostName, detail: failure.localizedDescription))
            }
        }
    }

    /// A transcript may first appear long after the launch checks. Keep one
    /// round per attachment; the host serializes these and its other checks.
    private func checkIdentityAfterInput(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        guard let state = tab.remote, state.phase == .connected,
              inputIdentityRounds.insert(state.openToken).inserted else { return }
        let token = state.openToken
        let ticket = gate.ticket(for: tab)
        let agent = tab.agent
        let schedule = inputIdentitySchedule
        let clock = ContinuousClock()
        let submitted = clock.now
        operations.run(host: tab.host, .identity) { [weak self] in
            defer { self?.inputIdentityRounds.remove(token) }
            for delay in schedule {
                try? await clock.sleep(until: submitted.advanced(by: .seconds(delay)))
                guard let self, self.gate.valid(ticket), let tab = ticket.tab,
                      tab.remote?.phase == .connected, self.isPending(tab) else { return }
                if await self.checkIdentity(ticket, agent: agent, host: host, handle: handle) { return }
            }
        }
    }

    /// Whether a pending run's input is written with it (tests).
    func inputCommitted(_ handle: String) -> Bool { inputEvidence[handle] == .committed }

    /// Try again, after core refused the id: the next check claims it anew.
    public func retryIdentity(_ tab: SessionTab) {
        guard isPending(tab), let handle = tab.remote?.handle, let host = remoteHost(for: tab) else { return }
        refusedClaims[handle] = nil
        tab.remote?.identityRefused = false
        // "Couldn't tell" stays until candidates arrive (never a bare tab);
        // a refusal's reason goes with the refusal.
        if let note = tab.remote?.identityNote, note != RemoteCopy.couldNotTell(tab.agent), note != RemoteCopy.noOtherCandidate(tab.agent) {
            tab.remote?.identityNote = nil
        }
        // It shows that it ran: checking, then what it found.
        tab.remote?.retrying = true
        tab.remote?.retryResult = nil
        lastIdentityCheck[tab.id] = Date()
        let ticket = gate.ticket(for: tab)
        let agent = tab.agent
        // Said only from what a lookup finds from here: "still none" after
        // one that came back complete and empty, why when it couldn't look
        // (`loadSuggestions`); nothing when no lookup runs.
        retryAwaitingLookup.insert(handle)
        let generation = lookupGeneration[handle] ?? 0
        operations.run(host: tab.host, .identity) { [weak self] in
            await self?.checkIdentity(ticket, agent: agent, host: host, handle: handle)
            guard let self, self.gate.admit(.identityResult, ticket), let tab = ticket.tab else { return }
            tab.remote?.retrying = false
            // No lookup began for this check (identity settled it, or it
            // couldn't ask): nothing to say.
            if self.lookupGeneration[handle] ?? 0 == generation { self.retryAwaitingLookup.remove(handle) }
        }
    }

    /// Core's rows changed: a refused id whose conflicting row is gone may
    /// be claimed again (the next check tries it).
    func rowsChanged() {
        for (handle, refusal) in refusedClaims where model.sessionRow(refusal.session) == nil {
            refusedClaims[handle] = nil
            for tab in model.tabs where tab.remote?.handle == handle {
                tab.remote?.identityRefused = false
            }
        }
    }

    private func loadSuggestions(_ tab: SessionTab, host: RemoteSessionHost, handle: String) {
        let ticket = gate.ticket(for: tab)
        operations.run(host: tab.host, .query) { [weak self] in
            await self?.loadSuggestions(ticket, host: host, handle: handle)
        }
    }

    /// What the last lookup for a run that reached its tab found: its
    /// candidates (how many, after filtering), or why it couldn't look.
    enum LookupOutcome: Equatable { case candidates(Int), unavailable(String) }
    private var lastLookup: [String: LookupOutcome] = [:]
    /// Runs whose Try again waits for a lookup's answer to say: the newest
    /// lookup that reaches the tab says it, a scheduled one included.
    private var retryAwaitingLookup: Set<String> = []
    /// Each run's lookups in the order they began: only the newest one's
    /// answer reaches the tab (an older, emptier answer never erases it).
    private var lookupGeneration: [String: Int] = [:]

    private func loadSuggestions(_ ticket: RemoteTicket, host: RemoteSessionHost, handle: String) async {
        // Codex's question only: an Antigravity tab is identified by its
        // pane's lock, or not at all (ADR-044).
        guard gate.valid(ticket), let tab = ticket.tab, isPending(tab), tab.agent == .codex else { return }
        let generation = (lookupGeneration[handle] ?? 0) + 1
        lookupGeneration[handle] = generation
        let answer = await host.suggestions(handle)
        guard lookupGeneration[handle] == generation else { return }
        guard gate.admit(.suggestionsLoaded, ticket), let tab = ticket.tab, isPending(tab) else { return }
        guard case .candidates(let found) = answer else {
            if case .unavailable(let reason) = answer {
                lastLookup[handle] = .unavailable(reason)
                if retryAwaitingLookup.remove(handle) != nil { tab.remote?.retryResult = RemoteCopy.checkFailed(reason) }
            }
            return
        }
        let refused = refusedClaims[handle]?.session.id
        // Never one the user declined for this run, even before the host's
        // own record of the decline is written (Try again included).
        let declinedPaths = declinedHere[handle] ?? []
        let isDeclined: (RemoteSuggestion) -> Bool = { declinedPaths.contains($0.id) }
        let offered = found.filter { $0.sessionID != refused && !isDeclined($0) }
        // Exactly one eligible candidate for a connected run that was typed
        // into and never asked about: Temple says yes on its own, through
        // the yes's own path (owner, round 2; Fable's decision). Two or
        // more, an ended tab, or once asked: the question.
        if offered.count == 1, tab.remote?.phase == .connected, tab.inputSubmitted, !isQuitting,
           refusedClaims[handle] == nil, tab.remote?.confirming == nil, !asked.contains(handle),
           !hasUnidentifiedNeighbour(tab) {
            claim(offered[0], in: tab, automatic: true)
            return
        }
        // In start order: the question reads earliest first.
        let earliestFirst: (RemoteSuggestion, RemoteSuggestion) -> Bool = {
            $0.startedAt != $1.startedAt ? $0.startedAt < $1.startedAt : $0.id.lexicographicallyPrecedes($1.id)
        }
        tab.remote?.suggestions = offered.sorted(by: earliestFirst)
        lastLookup[handle] = .candidates(offered.count)
        if retryAwaitingLookup.remove(handle) != nil {
            tab.remote?.retryResult = offered.isEmpty ? RemoteCopy.checkedStillNone(tab.agent) : nil
        }
        // The candidates and what the tab says of them, together: with
        // some, no empty-state text stays up.
        if !offered.isEmpty {
            asked.insert(handle)
            tab.remote?.retryResult = nil
            if tab.remote?.identityNote == RemoteCopy.noOtherCandidate(tab.agent) { tab.remote?.identityNote = nil }
        }
        // Once asked, the tab is never bare: with no candidate left (the
        // last one declined), it says no other session has started there.
        if offered.isEmpty, asked.contains(handle), tab.remote?.identityNote == nil {
            tab.remote?.identityNote = RemoteCopy.noOtherCandidate(tab.agent)
        }
    }

    /// Another new Codex session this Temple started on the same host in the
    /// same folder that is still unidentified and not ended: its window
    /// overlaps this one's, so the lone candidate may be the other's, and
    /// both ask. (The claim's own transaction checks every run on the host,
    /// detached ones and another Temple's included.)
    /// Folders compare only once both panes reported theirs (canonical,
    /// by bytes); one not yet resolved counts as the same folder.
    private func hasUnidentifiedNeighbour(_ tab: SessionTab) -> Bool {
        let mine = tab.launchObservation?.directory
        return model.tabs.contains { other in
            guard other !== tab, isPending(other), other.agent == tab.agent, other.host == tab.host, other.remote != nil,
                  other.remote?.phase != .endedPending else { return false }
            guard let mine, let theirs = other.launchObservation?.directory else { return true }
            return Array(mine.utf8) == Array(theirs.utf8)
        }
    }

    /// Runs whose question was shown this launch (or whose automatic yes
    /// failed): Temple never says yes on its own for them. A decline is the
    /// durable "asked": the store refuses an automatic claim for a run with
    /// a declined candidate, across relaunches.
    private var asked: Set<String> = []

    /// "Yes, that's it": the claim is durable work (owned through close and
    /// quit); what the tab shows passes the gate.
    public func confirm(_ suggestion: RemoteSuggestion, in tab: SessionTab) {
        claim(suggestion, in: tab, automatic: false)
    }

    /// A yes, the user's or (`automatic`) Temple's own to a lone candidate:
    /// one path. Only the automatic one's own claim of the candidate's id
    /// adds the tab's note that it linked on its own (display only, gated
    /// with the rest of the tab's part); an automatic claim that fails
    /// asks the question.
    private func claim(_ suggestion: RemoteSuggestion, in tab: SessionTab, automatic: Bool) {
        guard isPending(tab), let handle = tab.remote?.handle, let host = remoteHost(for: tab),
              tab.remote?.confirming == nil, !isQuitting else { return }
        tab.remote?.confirming = suggestion.id
        let ticket = gate.ticket(for: tab)
        let agent = tab.agent
        operations.run(host: tab.host, .write) { [weak self] in
            let identity = await host.confirm(handle, suggestion: suggestion, automatic: automatic)
            guard let self else { return }
            switch identity {
            case .adopted(let id, let directory), .known(let id, let directory):
                // The candidate's prompt titles only the candidate: a claim
                // that answers with another id (a concurrent `.known`) gets
                // none. Compared by bytes, as ids are everywhere else.
                let same = id.utf8.elementsEqual(suggestion.sessionID.utf8)
                var linked = false
                if automatic, case .adopted = identity, same { linked = true }
                await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket,
                                   titleHint: same ? suggestion.firstPrompt : nil,
                                   linked: linked ? suggestion : nil)
            case .taken, .inconclusive:
                guard self.gate.admit(.confirmResult, ticket), let tab = ticket.tab else { return }
                tab.remote?.confirming = nil
                if automatic {
                    self.asked.insert(handle)
                    await self.loadSuggestions(ticket, host: host, handle: handle)
                    return
                }
                tab.remote?.suggestions.removeAll { $0.id == suggestion.id }
                tab.remote?.identityNote = RemoteCopy.couldNotTell(agent)
            case .storage(let detail):
                guard self.gate.admit(.confirmResult, ticket), let tab = ticket.tab else { return }
                tab.remote?.confirming = nil
                tab.remote?.identityNote = RemoteCopy.unrecorded(host.hostName, detail: detail)
                // Temple's own yes is not tried again: the question, with
                // the failure said above it.
                if automatic {
                    self.asked.insert(handle)
                    await self.loadSuggestions(ticket, host: host, handle: handle)
                }
            }
        }
    }

    /// Candidates declined for each run this launch, by rollout path: never
    /// offered again here, whatever the host's lookup returns (its own
    /// record of a decline is the durable one, across launches).
    private var declinedHere: [String: Set<[UInt8]>] = [:]

    /// "Not this one": gone from the tab at once, and never offered again
    /// for this run (durable).
    public func decline(_ suggestion: RemoteSuggestion, in tab: SessionTab) {
        guard isPending(tab), let handle = tab.remote?.handle, let host = remoteHost(for: tab) else { return }
        declinedHere[handle, default: []].insert(suggestion.id)
        tab.remote?.suggestions.removeAll { $0.id == suggestion.id }
        asked.insert(handle)
        // The last one declined, on a running tab: it says no other session
        // has started there (with Try again), never goes bare.
        if tab.remote?.suggestions.isEmpty == true, tab.remote?.phase == .connected, tab.remote?.identityNote == nil {
            tab.remote?.identityNote = RemoteCopy.noOtherCandidate(tab.agent)
        }
        let ticket = gate.ticket(host: tab.host)
        operations.run(host: tab.host, .write) { [weak self] in
            do { try await host.decline(handle, rolloutPath: suggestion.rolloutPath) } catch {
                guard let self, self.gate.admit(.identityNotice, ticket) else { return }
                self.noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription))
            }
        }
    }

    /// Start a new session, for a pending Codex session that ended
    /// unidentified (its run is dismissed) or that Temple can't reach (its
    /// run is kept, listed under Running sessions on <host> for Stop, its tab
    /// closed): a new run under a new handle, a new Codex session.
    public func startNewPending(_ tab: SessionTab) {
        guard isPending(tab), let host = remoteHost(for: tab), !tab.hasLiveProcess, !isQuitting else { return }
        if case .waiting? = tab.remote?.phase { return }
        if let old = tab.remote?.handle {
            let ended = tab.remote?.phase == .endedPending
            pendingWrite(host, tab.host) {
                if ended { try await host.dismissRun(old) } else { try await host.closePendingTab(old) }
            }
        }
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        tab.inputSubmitted = false
        ensurePending(tab, on: host, startNew: true)
    }

    /// Discard of a pending Codex session: Temple stops tracking it (its
    /// transcript stays on the host). Durable work; only the failure
    /// notice passes the gate.
    public func discardPending(_ tab: SessionTab) {
        guard isPending(tab), let host = remoteHost(for: tab) else { return }
        let handle = tab.remote?.handle
        let ticket = gate.ticket(host: tab.host)
        model.removeTab(tab.id)
        guard let handle else { return }
        operations.run(host: tab.host, .write) { [weak self] in
            do { try await host.dismissRun(handle) } catch {
                guard let self, self.gate.admit(.pendingDiscardNotice, ticket) else { return }
                self.noticeHandler?(ticket.host, RemoteCopy.unrecorded(host.hostName, detail: error.localizedDescription))
            }
        }
    }

    /// Closing a pending Codex tab. Detach keeps it running (listed under
    /// Running sessions on <host>, where it can be opened again). A stop (an idle
    /// close, or the prompt's Stop) checks its identity one last time while
    /// its agent still runs, then stops it: identified, the tab closes as
    /// any does; unidentified with something typed, the tab stays with the
    /// question (Codex ended before Temple learned its id); with nothing
    /// typed, there is nothing to keep and Temple stops tracking it.
    private func closePending(_ tab: SessionTab, _ how: Close) {
        guard let host = remoteHost(for: tab), let handle = tab.remote?.handle else {
            model.removeTab(tab.id)
            return
        }
        let hostID = tab.host, live = tab.hasLiveProcess, typed = tab.inputSubmitted, agent = tab.agent
        if let identity = tab.remote?.identityOperation { operations.cancel(id: identity) }
        func detachClient() {
            guard live, let surface = tab.surface else { return }
            model.closingTabIDs.insert(tab.id)
            surface.terminate()
        }
        let phase = tab.remote?.phase
        if how == .detach {
            detachClient()
            model.removeTab(tab.id)
            pendingWrite(host, hostID) { try await host.closePendingTab(handle) }
            return
        }
        if case .stopFailed? = phase {
            model.removeTab(tab.id)
            pendingWrite(host, hostID) { try await host.closePendingTab(handle) }
            return
        }
        guard tab.remote?.mayBeRunning == true else {
            // Nothing runs (it ended, never started, or failed at once):
            // closing it is being done with it.
            model.removeTab(tab.id)
            pendingWrite(host, hostID) { try await host.dismissRun(handle) }
            return
        }
        tab.remote?.phase = .stopping
        let ticket = gate.ticket(for: tab)
        let noticeTicket = gate.ticket(host: hostID)
        let name = sessionName(tab)
        detachClient()
        operations.run(host: hostID, .stop, onCancel: { reason in
            await host.leaveRunning(handle, reason: reason)
        }) { [weak self] in
            // The last chance to learn its id: its agent still runs.
            let identity = await host.identify(handle)
            var identified = false
            if case .adopted(let id, let directory) = identity, let self {
                await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
                identified = true
            } else if case .known(let id, let directory) = identity, let self {
                await self.adopted(id, agent: agent, directory: directory, handle: handle, host: host, ticket: ticket)
                identified = true
            }
            guard let result = try? await host.stop(handle, fromAttachedTab: live) else { return }
            // Durable: nothing typed and nothing learned, and it stopped:
            // there is nothing to keep.
            guard let self else { return }
            self.ended(result, host: hostID, handle: handle)
            if result == .stopped, !identified, !typed {
                await self.reportWrite(host, noticeTicket) { try await host.dismissRun(handle) }
            }
            if case .leftRunning = result {
                await self.reportWrite(host, noticeTicket) { try await host.closePendingTab(handle) }
            }
            guard self.gate.admit(.pendingStopOutcome, ticket), let tab = ticket.tab else {
                if self.gate.admit(.closeStopNotice, noticeTicket) { self.notice(result, host: host, hostID: hostID, session: name) }
                return
            }
            switch result {
            case .stopped:
                if !self.isPending(tab) || !typed {
                    self.model.removeTab(tab.id)
                } else {
                    tab.remote?.phase = .endedPending
                    self.loadSuggestions(tab, host: host, handle: handle)
                }
            case .leftRunning:
                self.model.removeTab(tab.id)
                self.notice(result, host: host, hostID: hostID, session: name)
            case .unrecorded(let detail):
                tab.remote?.phase = .stopFailed(RemoteCopy.unrecorded(host.hostName, detail: detail))
            }
        }
    }

    /// At launch, for each host: first the claims whose core join never
    /// happened are joined again (a refusal is remembered, a failed
    /// write leaves it for later), then the pending Codex runs come back as
    /// chips, each by that outcome (round 2): a claim core holds becomes
    /// that session's chip, handed over once the tab set is written; any
    /// other run (pending or claimed but not joined) comes back
    /// by its handle, inert until activated (which attaches; an ended one
    /// asks).
    public func restorePending(hosts: [HostID]) {
        for hostID in hosts {
            guard let host = model.launcherForHost(hostID) as? RemoteSessionHost else { continue }
            let ticket = gate.ticket(host: hostID)
            operations.run(host: hostID, .query) { [weak self] in
                guard let self else { return }
                let joined = await self.reconcile(host: host, hostID: hostID)
                let runs = await host.pendingRuns()
                for run in runs where !self.model.tabs.contains(where: { $0.host == hostID && $0.remote?.handle == run.handle }) {
                    guard self.gate.admit(.pendingRestore, ticket) else { return }
                    if let id = run.sessionID, run.joined || joined.contains(run.handle) {
                        if run.ended {
                            // An ended answer records the row, never intent to resume it.
                            do { try await host.runLedger()?.markTabClosed(run.handle, sessionID: id) } catch {
                                TempleUILog.db.error("ended claim restoration not retired: \(error.localizedDescription, privacy: .public)")
                            }
                            continue
                        }
                        let chip = self.model.tabs.first(where: { $0.sessionKey == SessionKey(id: id, host: hostID) })
                            ?? self.model.appendClaimedChip(host: hostID, sessionID: id, agent: run.agent, directory: run.directory)
                        self.handOver(chip, handle: run.handle, host: host)
                        continue
                    }
                    self.model.appendPendingChip(host: hostID, agent: run.agent, handle: run.handle, directory: run.directory,
                                                 ended: run.ended, typed: run.typed)
                    if run.typed { self.inputEvidence[run.handle] = .committed }
                }
            }
        }
    }

    /// The launch's reconciliation alone (`restorePending` runs it first).
    public func reconcileClaims(hosts: [HostID]) {
        for hostID in hosts {
            guard let host = model.launcherForHost(hostID) as? RemoteSessionHost else { continue }
            operations.run(host: hostID, .query) { [weak self] in
                _ = await self?.reconcile(host: host, hostID: hostID)
            }
        }
    }

    /// Joins every claim whose core join never happened (a quit or crash
    /// between the two writes); core's refusal keeps it; a failed write
    /// leaves it for the next launch. Durable work, outside the gate (see
    /// `RemoteCompletion`). The handles joined now.
    private func reconcile(host: RemoteSessionHost, hostID: HostID) async -> Set<String> {
        var joined = Set<String>()
        for claim in await host.unjoinedClaims() where refusedClaims[claim.handle] == nil {
            guard !isQuitting, !Task.isCancelled else { return joined }
            let open = SessionOpen(id: claim.sessionID, host: hostID, via: .created, agent: claim.agent, locator: nil)
            switch model.openedHandler?(open) ?? .joined {
            case .joined:
                if let directory = claim.directory { model.launchDirectoryHandler?(SessionKey(id: claim.sessionID, host: hostID), directory) }
                joined.insert(claim.handle)
                do { try await host.markJoined(claim.handle) } catch {
                    TempleUILog.db.error("claim not marked joined: \(error.localizedDescription, privacy: .public)")
                }
            case .refused(let conflict):
                refusedClaims[claim.handle] = (SessionKey(id: claim.sessionID, host: hostID), conflict.message)
            case .failed(let error):
                TempleUILog.db.error("reconciliation join failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return joined
    }

    /// "Open" in Running sessions on a session with an id but no row in
    /// Temple's list: a tab of it, opened by its id (the open joins it,
    /// then attaches to its live run on the host).
    public func openSession(_ id: String, agent: Agent, host hostID: HostID, directory: String) {
        if let tab = model.tabs.first(where: { $0.kind == .session && $0.sessionID == id && $0.host == hostID }) {
            model.activate(tab)
            return
        }
        let tab = model.appendSessionChip(host: hostID, sessionID: id, agent: agent, directory: directory)
        model.activate(tab, saving: false)
        model.persist()
    }

    /// "Open" on a pending Codex session in Running sessions on <host>: its tab, or
    /// a chip for it, activated (which attaches).
    public func openPendingRun(handle: String, agent: Agent, host hostID: HostID, directory: String, typed: Bool = false) {
        if let tab = model.tabs.first(where: { $0.host == hostID && $0.remote?.handle == handle }) {
            model.activate(tab)
            return
        }
        // A run already asked about (a decline) was typed
        // into: the question comes at once, from Running sessions too. Only
        // the tab's own flag: what the run store has of its input is
        // written (and retried) by `inputSubmitted`, never assumed here.
        let typed = typed || asked.contains(handle) || declinedHere[handle] != nil
        let tab = model.appendPendingChip(host: hostID, agent: agent, handle: handle, directory: directory, ended: false, typed: typed)
        model.activate(tab)
    }
}
