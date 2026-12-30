import SwiftUI
import TempleCore
import TempleTerminalAPI

/// A tab now runs (or adopted) this session; the handler makes it Temple's.
public struct SessionOpen {
    public let id: String
    public let host: HostID
    public let via: JoinedVia
    public let agent: Agent?
    public let locator: TranscriptLocator?
    /// Another Temple's name and colour, for a row this open makes.
    public var carried: CarriedMarks? = nil
}

/// Open a session that exists on a host, whether or not it is Temple's yet
/// (docs/designs/open-existing-sessions.md section 4): what History's peer
/// rows and Open a session by id hand over. Everything here is a hint for
/// this launch; the row records its folder only from the launch itself.
public struct ResumeRequest: Equatable {
    public let host: HostID
    public let agent: Agent
    public let id: String
    /// Verified by the engine like any hint.
    public let locator: TranscriptLocator?
    /// The tab's label until the row has a title.
    public let title: String
    /// Where this launch starts when the row records no folder.
    public let launchDirectory: String
    public let carried: CarriedMarks?
    /// The launch header's one line, when the other Temple has a tab for it.
    public let peerTabNote: String?
    public init(host: HostID, agent: Agent, id: String, locator: TranscriptLocator?, title: String,
                launchDirectory: String, carried: CarriedMarks? = nil, peerTabNote: String? = nil) {
        self.host = host; self.agent = agent; self.id = id; self.locator = locator; self.title = title
        self.launchDirectory = launchDirectory; self.carried = carried; self.peerTabNote = peerTabNote
    }
}

struct ClosedTabRecord {
    let host: HostID
    let sessionID: String
    let agent: Agent
    let projectPath: String
    let title: String
}

/// The set of open tabs and the active one (U2). Each session tab owns a
/// `TerminalSurface` from the injected factory; reuse-or-focus prevents
/// duplicates; the active project (derived from the active session tab) scopes
/// the per-project horizontal tab bar.
@MainActor
public final class OpenSessionsModel: NSObject, ObservableObject {
    /// Where a link clicked in a terminal goes; a test's stands in.
    var linkOpener = LinkOpener()
    @Published public private(set) var tabs: [SessionTab] = [] {
        didSet {
            sessionTabCache = nil
            for tab in tabs where tab.onSessionIDChanged == nil {
                tab.onSessionIDChanged = { [weak self] in self?.sessionTabCache = nil }
            }
        }
    }
    private var sessionTabCache: [SessionKey: SessionTab]?
    @Published public private(set) var activeTabID: SessionTab.ID? {
        didSet {
            // Going anywhere else is the user's answer: the tab that could
            // not open yet is no longer waited on.
            if activeTabID != pendingRestoreActivation { pendingRestoreActivation = nil }
            guard let id = activeTabID, id != oldValue else { return }
            // However a utility tab is reached (its chip, a shortcut), where
            // it was reached from is where leaving it goes.
            if tabs.contains(where: { $0.id == id && $0.isUtility }) {
                if oldValue == nil { openedFromLauncher.insert(id) } else { openedFromLauncher.remove(id) }
            }
            activationHistory.removeAll { $0 == id }
            activationHistory.append(id)
            if activationHistory.count > 50 { activationHistory.removeFirst() }
        }
    }
    /// Tab ids in activation order, most recent last — the "where you came
    /// from" trail that closing a tab walks back (browser MRU, not first-tab).
    private var activationHistory: [SessionTab.ID] = []
    /// The tab on screen whose row could not say where to resume it yet — the
    /// restored active one, or any chip clicked in that state. It opens the
    /// moment the row can (`rowsChanged`), unless the user has gone elsewhere
    /// in the meantime: that is what its message promises.
    private var pendingRestoreActivation: SessionTab.ID?
    /// Derived from the active *session* tab; the Settings tab never changes it.
    @Published public private(set) var activeProjectKey: ProjectKey?

    // Dependencies (injected; all swappable for Track C/T).
    let surfaceFactory: TerminalSurfaceFactory
    let appearanceProvider: () -> TerminalAppearance
    private let runtime: SessionRuntimeController
    private let registry: ProcessRegistry
    private let reconciler: CodexAdopting
    private let persistence: TabPersistence
    private let defaultAgent: () -> Agent
    let now: () -> Date
    /// "Is there anything wrong with how we'd launch this agent?" — asked at the
    /// moment a tab dies, never afterwards (see `SessionTab.commandWasSuspect`).
    /// User-closed sessions only, oldest first. Process exits bypass this stack.
    private var closedTabs: [ClosedTabRecord] = []
    private static let closedTabLimit = 20

    /// U7 hook: fired when a non-active tab needs attention (bell / OSC / etc.).
    public var attentionHandler: ((SessionTab, _ title: String, _ body: String) -> Void)?
    /// The agent retitled itself (sessionID, title) — AppModel persists it so the
    /// sidebar/palette show it, live and after the session closes.
    public var titleHandler: ((_ session: SessionKey, _ title: String) -> Void)?
    /// A tab now runs this session: `.created` for one started here (a minted
    /// Claude id, or the Codex id adopted for a session this model launched),
    /// `.opened` for one resumed or restored. AppModel makes it a Temple session.
    /// A refusal (the id is Temple's on this host as the other agent's)
    /// stops the spawn, or keeps an adopting tab provisional; a failed write
    /// does not.
    public var openedHandler: ((SessionOpen) -> JoinResult)?
    public var touchHandler: ((_ session: SessionKey, _ at: Date?) -> Void)?
    /// The person is closing a session tab (fires before `touchHandler` updates
    /// recency so the Board records its pre-close column accurately).
    var willCloseTabHandler: ((_ session: SessionKey) -> Void)?
    /// The person gave a session's agent something to do (Return in its
    /// terminal, typed or sent by the command line).
    var workStartedHandler: ((_ session: SessionKey) -> Void)?
    /// A new session's tab went away before anything was sent to it.
    public var unstartedHandler: ((_ session: SessionKey) -> Void)?
    /// Whether a text field holds the window's keyboard right now (the
    /// sidebar's search, a rename). A surface that arrives late, after an
    /// activation that could not focus it (a session on a host connecting),
    /// does not take the keyboard from one. The app answers; the default is
    /// for tests.
    public var keyboardHeldByField: () -> Bool = { false }
    /// Whether a new session may start on a host (the tmux rule: not on one
    /// whose last test proved tmux unusable). The launcher, ⌘N and the `+`
    /// menu apply it themselves; ⌘T asks here.
    public var canStartOnHost: (HostID) -> Bool = { _ in true }
    public var launchDirectoryHandler: ((_ session: SessionKey, _ directory: String) -> Void)?
    /// A new Codex session on a host was identified by the user's yes: the
    /// candidate's first prompt stands in for its row's title until the
    /// transcript's own arrives (display only, never stored).
    public var titleHintHandler: ((_ session: SessionKey, _ title: String) -> Void)?
    /// Tabs on hosts: their open, exit, close, the quit's plan for them and
    /// a host's retirement (docs/designs/remote-ssh.md sections 3 to 5).
    public private(set) lazy var remoteTabs = RemoteTabController(model: self)
    private var awaitingExitDiagnosis: Set<SessionTab.ID> = []

    /// Transitional lookup: legacy callers, restore and reopen prefer the
    /// durable row. A session is its id on a host (ADR-041).
    public var sessionRow: (SessionKey) -> Session? = { _ in nil }
    /// Whether a session, or its whole project (ADR-031), is archived, from
    /// the overlay store itself; set by AppModel.
    public var isArchived: (SessionKey) -> Bool = { _ in false }
    public var isProjectArchived: (ProjectKey) -> Bool = { _ in false }
    /// The owning host's folder evidence, asked after an agent exits: a
    /// folder deleted while it ran gets its own line. (Before a spawn, the
    /// launcher's `prepare` is what proves a folder gone.)
    private let directoryEvidence: (ProjectKey) async -> DirectoryEvidence
    let launcherForHost: (HostID) -> (any HostLauncher)?

    /// Resolution updates retain the diagnosis interest after an early exit.
    public func refreshExitedResumeDiagnoses() {
        for tab in tabs where awaitingExitDiagnosis.contains(tab.id) {
            guard case .exited = tab.activity, let key = tab.sessionKey else { continue }
            if let known = sessionKnown(key) {
                tab.resumeTargetMissing = !known
                awaitingExitDiagnosis.remove(tab.id)
            }
        }
    }

    private func diagnoseExit(_ tab: SessionTab) {
        let key = tab.projectKey, path = tab.projectPath, evidence = directoryEvidence
        let exited = tab.surface.map(ObjectIdentifier.init)
        Task { @MainActor [weak tab] in
            let result = await evidence(key)
            // Only for the exit it was asked about: a relaunch has another
            // surface, and its own exit asks again.
            guard let tab, case .exited = tab.activity, tab.projectPath == path,
                  tab.surface.map(ObjectIdentifier.init) == exited else { return }
            tab.missingWorkingDirectory = result == .missing ? path : nil
        }
        guard tab.isResume, let key = tab.sessionKey else { return }
        if let known = sessionKnown(key) { tab.resumeTargetMissing = !known }
        else { awaitingExitDiagnosis.insert(tab.id) }
    }

    /// Does any transcript on disk carry this session id? Answered from the
    /// latest engine snapshot (AppModel wires it); nil means "can't say yet"
    /// because resolution is unfinished — and no verdict is recorded. Only a provable absence
    /// annotates a failure; this can prove a missing target, never a good one.
    public var sessionKnown: (_ session: SessionKey) -> Bool? = { _ in nil }

    public init(surfaceFactory: TerminalSurfaceFactory,
                appearanceProvider: @escaping () -> TerminalAppearance,
                runtime: SessionRuntimeController,
                registry: ProcessRegistry,
                reconciler: CodexAdopting? = nil,
                persistence: TabPersistence? = nil,
                defaultAgent: @escaping () -> Agent = { .claude },
                now: @escaping () -> Date = Date.init,
                launcherForHost: ((HostID) -> (any HostLauncher)?)? = nil,
                directoryEvidence: ((ProjectKey) async -> DirectoryEvidence)? = nil) {
        if let launcherForHost {
            self.launcherForHost = launcherForHost
        } else {
            // The registry owns launchers in the app (AppModel passes them in).
            // Without it nothing here can say a folder is gone.
            let local = LocalHostLauncher(folderEvidence: { _ in .unknown })
            self.launcherForHost = { $0.isLocal ? local : nil }
        }
        // The host registry owns directory evidence (AppModel passes it in).
        self.directoryEvidence = directoryEvidence ?? { _ in .unknown }
        self.surfaceFactory = surfaceFactory
        self.appearanceProvider = appearanceProvider
        self.runtime = runtime
        self.registry = registry
        self.reconciler = reconciler ?? NoopCodexReconciler()
        self.persistence = persistence ?? UserDefaultsTabPersistence()
        self.defaultAgent = defaultAgent
        self.now = now
        super.init()
        _ = remoteTabs
    }

    // MARK: Derived

    public var activeTab: SessionTab? { tabs.first { $0.id == activeTabID } }

    public var settingsTab: SessionTab? { tabs.first { $0.kind == .settings } }

    public var historyTab: SessionTab? { tabs.first { $0.kind == .history } }

    public var boardTab: SessionTab? { tabs.first { $0.kind == .board } }

    /// Visible-row index of each project-agnostic utility chip — Settings,
    /// History (its ORDER is user-controlled via drag). A single GLOBAL offset
    /// per kind, not a per-project one: dragging the chip sets where it sits
    /// in the row, and switching projects keeps that offset, clamped to the
    /// new project's row length (so a short row can't push it off the end).
    /// Absent means "trailing" — the default, matching the original append
    /// behavior — except the Board, which starts at the front: it is where
    /// you go back to, so it is at the same place whatever is open. Runtime-only; not persisted across restarts (utility tabs are
    /// never persisted — they're re-created on demand — so there's nothing to
    /// anchor a saved offset to).
    private var utilityRowOffsets: [TabKind: Int] = [:]

    /// The chips shown in the header strip: the active project's session tabs, in
    /// order, with each open utility chip inserted at its user-controlled offset
    /// (clamped to the row length). Lower offsets go in first, so two utility
    /// chips land where they were dropped; ties keep the order they opened in.
    public var visibleTabs: [SessionTab] {
        let sessions = tabs.filter { $0.kind == .session && $0.projectKey == activeProjectKey }
        let utilities = tabs.filter(\.isUtility)
        guard !utilities.isEmpty else { return sessions }
        var result = sessions
        let placed = utilities.enumerated().sorted { lhs, rhs in
            let left = utilityRowOffset(lhs.element.kind)
            let right = utilityRowOffset(rhs.element.kind)
            return left == right ? lhs.offset < rhs.offset : left < right
        }
        for (_, utility) in placed {
            let offset = utilityRowOffset(utility.kind)
            result.insert(utility, at: min(max(offset, 0), result.count))
        }
        return result
    }

    private func utilityRowOffset(_ kind: TabKind) -> Int {
        utilityRowOffsets[kind] ?? (kind == .board ? 0 : .max)
    }

    /// The tab of a session: its id on its host. A tab of the same id on
    /// another host is another session's (ADR-041).
    func sessionTab(for key: SessionKey) -> SessionTab? {
        if let cache = sessionTabCache { return cache[key] }
        var map: [SessionKey: SessionTab] = [:]
        map.reserveCapacity(tabs.count)
        for tab in tabs where tab.kind == .session {
            if let k = tab.sessionKey, map[k] == nil { map[k] = tab }
        }
        sessionTabCache = map
        return map[key]
    }

    /// Open sessions across ALL projects, in tab order (⌘K switcher).
    public var openSessionKeysInTabOrder: [SessionKey] {
        tabs.filter { $0.kind == .session }.compactMap(\.sessionKey)
    }

    /// The open tab for a session, if any (used by the sidebar for open/activity state).
    public func openTab(for key: SessionKey) -> SessionTab? {
        sessionTab(for: key)
    }

    private func tab(for surface: TerminalSurface) -> SessionTab? {
        tabs.first { $0.surface === surface }
    }

    /// Session tabs whose agent is mid-task. Quitting interrupts these, which is
    /// what the quit gate asks about.
    public var workingTabs: [SessionTab] {
        tabs.filter { $0.kind == .session && $0.hasSurface && $0.activity == .running }
    }

    /// Working tabs on this Mac: what quitting interrupts. Every agent on a
    /// host keeps running there (section 5), so the quit prompt counts
    /// these only.
    public var localWorkingTabs: [SessionTab] { workingTabs.filter { $0.remote == nil } }

    /// Hosts with a session in a connected tab, working or idle, in tab
    /// order: a quit leaves every one of them running there.
    public var remoteConnectedHosts: [String] {
        var seen = Set<String>()
        return tabs.filter { $0.kind == .session && $0.remote != nil && $0.hasLiveProcess }.compactMap { tab in
            seen.insert(tab.host.rawValue).inserted ? tab.host.rawValue : nil
        }
    }

    public var allSurfaces: [TerminalSurface] {
        tabs.compactMap { $0.surface }
    }

    // MARK: Open / reuse-or-focus

    /// Click a sidebar session → focus its tab if open, else open a new one.
    /// Either way the session's project becomes active (UX "Open an existing
    /// session"). `evenIfRunning` applies to this one open only (ADR-069).
    public func openSession(_ session: Session, evenIfRunning: Bool = false) {
        guard !isQuitting else { return }
        // Focusing a live process does not require resume facts or spawn again.
        if let existing = sessionTab(for: session.id), existing.hasSurface {
            focusOrReconnect(existing, evenIfRunning: evenIfRunning)
            return
        }
        guard session.canResume, let agent = session.agent, let directory = session.directory else {
            logNonOpenable(session)
            return
        }
        if let existing = sessionTab(for: session.id) {
            existing.transcriptHint = session.transcript
            existing.prepareResume(session)
            activate(existing, saving: true, evenIfRunning: evenIfRunning)
            return
        }
        let tab = SessionTab(kind: .session, sessionID: session.sessionID, agent: agent,
            projectPath: directory, title: session.displayTitle,
            isResume: true, host: session.host)
        tab.transcriptHint = session.transcript
        tabs.append(tab)
        activate(tab, saving: false, evenIfRunning: evenIfRunning)
        persist()
    }

    private func logNonOpenable(_ session: Session) {
        let reason = session.agent == nil ? "agent is unknown" : "directory is unknown"
        TempleUILog.launch.notice("session not opened: id=\(session.sessionID, privacy: .public) host=\(session.host.rawValue, privacy: .public) reason=\(reason, privacy: .public)")
    }

    /// A `ResumeRequest`: a live tab for the same host, agent and id is
    /// focused, a restored chip resumes in place, a member with a recorded
    /// folder resumes in its folder, and anything else launches in the
    /// request's folder. The join happens at launch, as for every resume,
    /// and nothing runs unless it succeeds (`launchRefusal`). The session is
    /// the id on the request's host (ADR-041): a row or tab for it there as
    /// another agent is not this session, refused, and the caller says why.
    /// The same id on another host is another session, and no obstacle.
    /// Returns whether a tab now shows the session.
    @discardableResult
    public func resume(_ request: ResumeRequest, evenIfRunning: Bool = false) -> Bool {
        // The tab set is frozen once quitting starts (an answer that comes
        // back then opens nothing).
        guard !isQuitting else { return false }
        let key = SessionKey(id: request.id, host: request.host)
        if let row = sessionRow(key), row.agent != nil && row.agent != request.agent {
            TempleUILog.launch.notice("resume refused for \(request.id, privacy: .public) on \(request.host.rawValue, privacy: .public): the row is another agent's")
            return false
        }
        if let existing = sessionTab(for: key) {
            guard existing.agent == request.agent else { return false }
            if existing.hasSurface { focusOrReconnect(existing, evenIfRunning: evenIfRunning); return true }
            existing.peerTabNote = request.peerTabNote ?? existing.peerTabNote
            if let row = sessionRow(key), row.canResume {
                openSession(row, evenIfRunning: evenIfRunning)
                return true
            }
            // A restored chip of a member with no folder recorded: this
            // launch starts in the request's folder, as a new tab would.
            existing.transcriptHint = request.locator ?? existing.transcriptHint
            if !existing.hasSurface, existing.isResume { existing.setProjectPath(request.launchDirectory) }
            activate(existing, saving: true, evenIfRunning: evenIfRunning)
            return true
        }
        if let row = sessionRow(key), row.canResume {
            openSession(row, evenIfRunning: evenIfRunning)
            sessionTab(for: key)?.peerTabNote = request.peerTabNote
            return true
        }
        let tab = SessionTab(kind: .session, sessionID: request.id, agent: request.agent,
                             projectPath: request.launchDirectory, title: request.title,
                             isResume: true, host: request.host)
        tab.transcriptHint = request.locator
        tab.carriedMarks = request.carried
        tab.peerTabNote = request.peerTabNote
        tabs.append(tab)
        activate(tab, saving: false, evenIfRunning: evenIfRunning)
        persist()
        return true
    }

    public func openSession(_ session: TranscriptSummary, evenIfRunning: Bool = false) {
        let key = SessionKey(id: session.id, host: session.locator.host)
        if let row = sessionRow(key) {
            openSession(row, evenIfRunning: evenIfRunning)
            return
        }
        if let existing = sessionTab(for: key) {
            existing.transcriptHint = session.locator
            activate(existing, saving: true, evenIfRunning: evenIfRunning)
            return
        }
        let tab = SessionTab(
            kind: .session,
            sessionID: session.id,
            agent: session.agent,
            projectPath: session.catalogDirectory,
            title: session.catalogTitle,
            isResume: true, host: session.locator.host)
        tab.transcriptHint = session.locator
        tabs.append(tab)
        activate(tab, saving: false, evenIfRunning: evenIfRunning)
        persist()
    }

    // MARK: New session (U4)

    /// New empty session in a project with an explicit agent (`+` menu).
    @discardableResult
    public func newSession(agent: Agent, project: ProjectKey) -> SessionTab {
        newSession(agent: agent, project: project, prompt: nil, background: false)
    }

    /// The command line's `new`: `prompt` is the agent's first message, on
    /// its command line at the spawn that creates the session; `background`
    /// opens the tab and starts its agent without moving the window to it.
    public func newSession(agent: Agent, project: ProjectKey, prompt: String?, background: Bool) -> SessionTab {
        let projectPath = project.path
        let spec = SessionLauncher.newSession(agent: agent, projectPath: projectPath)
        let tab = SessionTab(
            kind: .session,
            sessionID: spec.sessionID,
            agent: spec.agent,
            projectPath: spec.projectPath,
            title: spec.title,
            isProvisional: spec.isProvisional, host: project.host)
        tab.launchPrompt = prompt
        // A first message is awaited from the transcript's start.
        if let prompt { tab.conversation.sent(at: nil, text: prompt) }
        // Once quit freezes the saved tab set, never append, record, or persist
        // a new tab whose process cannot start.
        guard !isQuitting else { return tab }
        tabs.append(tab)
        if let sid = spec.sessionID {
            _ = openedHandler?(SessionOpen(id: sid, host: project.host, via: .created, agent: spec.agent, locator: nil))
        }
        if spec.isProvisional, spec.agent == .codex, !(launcherForHost(project.host) is RemoteSessionHost) {
            // Codex: adopt the real id once its rollout file appears (ADR-008).
            // On an ssh host the run is identified by `RemoteTabController`.
            // Antigravity's comes from its process, once the launch reports
            // it (`watchProcess`).
            reconcileCodex(tab)
        }
        if background {
            // Started where it is, without moving the window or the
            // project order a person's visits make: its tab shows when
            // someone goes to it.
            if lastActiveTabByProject[tab.projectKey] == nil { lastActiveTabByProject[tab.projectKey] = tab.id }
            ensureSurface(for: tab)
        } else {
            activate(tab, saving: false)
        }
        persist()
        return tab
    }

    /// ⌘T / empty-tab: new session in the current (or given) project with the
    /// configured default agent (UX keyboard path — no menu).
    @discardableResult
    public func newSessionDefaultAgent(project: ProjectKey? = nil) -> SessionTab? {
        guard !isQuitting else { return nil }
        guard let key = project ?? activeProjectKey else { return nil }
        // The tmux rule, one rule everywhere: a host proven unable to keep a
        // session starts none from ⌘T either (the launcher says why).
        guard canStartOnHost(key.host) else {
            TempleUILog.launch.notice("new session refused on \(key.host.rawValue, privacy: .public): tmux unusable")
            return nil
        }
        return newSession(agent: defaultAgent(), project: key)
    }

    /// Reconcile seam (ADR-008, ADR-043): rebind a provisional tab to its
    /// real id. `via` is `.opened` when the session existed before the launch
    /// (an Antigravity tab that loaded an older conversation).
    /// `requireWrittenJoin`: bind only once the join was written (the
    /// Antigravity watcher, which asks again); Codex's one-shot reconciler
    /// binds as it always has, since nothing would deliver the id twice.
    @discardableResult
    public func adopt(sessionID: String, for tabID: SessionTab.ID, locator: TranscriptLocator? = nil,
                      via: JoinedVia = .created, requireWrittenJoin: Bool = false) -> JoinResult? {
        guard let tab = tabs.first(where: { $0.id == tabID }), tab.isProvisional else { return nil }
        // Join before binding: an id Temple already has on this host as
        // another agent's is never bound to this tab, which stays
        // provisional; nor is one whose join failed to be written.
        let open = SessionOpen(id: sessionID, host: tab.host, via: via, agent: tab.agent,
                               locator: locator?.host == tab.host ? locator : nil)
        let joined = openedHandler?(open) ?? .joined
        switch joined {
        case .joined: break
        case .refused(let conflict):
            TempleUILog.launch.notice("adoption refused for \(sessionID, privacy: .public): \(conflict.message, privacy: .public)")
            return joined
        case .failed(let error):
            TempleUILog.launch.error("adoption of \(sessionID, privacy: .public) not recorded: \(error.localizedDescription, privacy: .public)")
            if requireWrittenJoin { return joined }
        }
        tab.sessionID = sessionID
        tab.isProvisional = false
        let key = SessionKey(id: sessionID, host: tab.host)
        if let launch = tab.launchObservation {
            if let directory = launch.directory { launchDirectoryHandler?(key, directory) }
            if !isQuitting { touchHandler?(key, launch.at) }
        }
        if case .running(let pid) = tab.surface?.processState ?? .notStarted {
            registry.register(pid: pid, session: key)
        }
        persist()
        return joined
    }

    enum FollowResult: Equatable { case followed, failed, declined }

    /// ADR-050: a bound Antigravity tab whose process loaded another
    /// conversation (`/clear`, an in-TUI `/resume`) is moved to that
    /// conversation's row. The old row keeps everything it had and stops
    /// being this tab's: titles and activity from then on go to the new one.
    /// Joined first, as `adopt` does; a conversation another agent holds on
    /// this host, or another tab here shows, is declined and the tab stays
    /// where it was.
    func follow(sessionID: String, for tabID: SessionTab.ID, locator: TranscriptLocator?,
                via: JoinedVia) -> FollowResult? {
        guard !isQuitting, let tab = tabs.first(where: { $0.id == tabID }), !tab.isProvisional,
              let old = tab.sessionKey, old.id != sessionID else { return nil }
        let key = SessionKey(id: sessionID, host: tab.host)
        if tabs.contains(where: { $0.id != tabID && $0.sessionKey == key }) {
            TempleUILog.launch.notice("Antigravity tab not moved to \(sessionID, privacy: .public): another tab shows it")
            return .declined
        }
        let open = SessionOpen(id: sessionID, host: tab.host, via: via, agent: tab.agent,
                               locator: locator?.host == tab.host ? locator : nil)
        switch openedHandler?(open) ?? .joined {
        case .joined: break
        case .refused(let conflict):
            TempleUILog.launch.notice("Antigravity tab not moved to \(sessionID, privacy: .public): \(conflict.message, privacy: .public)")
            return .declined
        case .failed(let error):
            TempleUILog.launch.error("Antigravity tab's move to \(sessionID, privacy: .public) not recorded: \(error.localizedDescription, privacy: .public)")
            return .failed
        }
        registry.unregister(session: old)
        tab.sessionID = sessionID
        // What the tab carried for the old conversation is not the new
        // one's: a later join (Restart's relaunch) must not write the old
        // transcript path, marks or note onto this row.
        tab.transcriptHint = open.locator
        tab.carriedMarks = nil
        tab.peerTabNote = nil
        // Nor is what the command line awaited of the old one.
        tab.conversation = SessionTab.ConversationTracking()
        if let directory = tab.launchObservation?.directory { launchDirectoryHandler?(key, directory) }
        if !isQuitting { touchHandler?(key, now()) }
        if case .running(let pid) = tab.surface?.processState ?? .notStarted {
            registry.register(pid: pid, session: key)
        }
        TempleUILog.launch.notice("Antigravity tab moved from \(old.id, privacy: .public) to \(sessionID, privacy: .public)")
        persist()
        return .followed
    }

    // MARK: Activation & lazy surface spawn

    public func activate(_ tab: SessionTab) {
        activate(tab, saving: true)
    }

    /// `saving: false` is for a caller that saves the tab set itself right
    /// after (an open, a close, a restore): one action, one save.
    func activate(_ tab: SessionTab, saving: Bool, evenIfRunning: Bool = false) {
        let openable = prepareInertResume(tab)
        let tabChanged = activeTabID != tab.id
        activeTabID = tab.id
        if tab.kind == .session {
            let projectChanged = activeProjectKey != tab.projectKey
            activeProjectKey = tab.projectKey
            lastActiveTabByProject[tab.projectKey] = tab.id
            touchProject(tab.projectKey)
            if openable { ensureSurface(for: tab, evenIfRunning: evenIfRunning) }
            if tab.remote != nil, tab.hasLiveProcess { remoteTabs.activated(tab) }
            // A tab on a host with no client: what Temple can settle without
            // asking, it does now that the tab is shown (ADR-075).
            if tab.remote != nil, !tab.hasLiveProcess { remoteTabs.shown(tab) }
            // Keep the saved active tab, project order and visit trail current
            // even when the switch happens by focusing an already-open tab (no
            // open/close): a force-quit then comes back to this tab, and the
            // trail and the tab set never disagree about where you were.
            if saving && (projectChanged || tabChanged) { persist() }
            // Viewing a tab that was waiting for you clears its attention. The
            // agent already stopped working (that's what rang), so it settles to
            // idle rather than back to running (Item E). An agent that reports
            // itself blocked still can't go on without you (ADR-052).
            if let report = tab.programStatus?.report, [.blocked, .done, .error].contains(report.state) {
                seenReport[tab.id] = report
            }
            if tab.activity == .needsAttention, tab.programStatus?.report.state != .blocked { tab.activity = .idle }
        }
        tab.surface?.focus()
    }

    /// An inert resume chip takes the latest row before its first spawn. The
    /// row wins where it knows; where it does not, the tab's own facts stand
    /// in — for a restored chip, the agent and folder its tab last ran with,
    /// which is how a legacy row with no directory yet still resumes (and the
    /// spawn then records that folder on the row). A chip neither can place
    /// says so on screen instead of silently not opening.
    private func prepareInertResume(_ tab: SessionTab) -> Bool {
        guard tab.kind == .session, tab.isResume, !tab.hasSurface, let key = tab.sessionKey,
              let row = sessionRow(key) else { return true }
        let agent = row.agent ?? tab.agent
        guard let directory = row.directory ?? (tab.projectPath.isEmpty ? nil : tab.projectPath) else {
            logNonOpenable(row)
            tab.launchPreparationError = Self.unknownDirectoryMessage
            tab.activity = .exited(status: -1)
            pendingRestoreActivation = tab.id
            return false
        }
        if tab.launchPreparationError == Self.unknownDirectoryMessage { tab.launchPreparationError = nil }
        tab.prepareResume(row, agent: agent, directory: directory)
        return true
    }

    static let unknownDirectoryMessage = "Temple hasn't found which folder this session ran in, so it can't resume it. "
        + "It opens by itself if the folder turns up; otherwise archive it."

    /// Rows changed: the tab on screen that could not open for want of a
    /// folder opens now, if its row has learned one and the user is still on it.
    public func rowsChanged() {
        remoteTabs.rowsChanged()
        guard let id = pendingRestoreActivation else { return }
        guard activeTabID == id, let tab = tabs.first(where: { $0.id == id }), !tab.hasSurface else {
            pendingRestoreActivation = nil
            return
        }
        guard let key = tab.sessionKey, let row = sessionRow(key), row.directory != nil else { return }
        pendingRestoreActivation = nil
        activate(tab)
    }

    /// Hand the keyboard back to the active terminal — an overlay (⌘K, ⌘/) took
    /// the window's first responder to type into, and closing it must not leave
    /// focus nowhere.
    public func focusActiveTerminal() {
        activeTab?.surface?.focus()
    }

    public func activate(tabID: SessionTab.ID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        activate(tab)
    }

    /// ⌘⇧H / "return home": deactivate to the empty-state launcher without
    /// closing any tab. The launcher IS the new-session entry point (UX §New
    /// session) — there is no modal duplicate. Clicking a chip reactivates.
    public func showHome() {
        activeTabID = nil
    }

    /// A host just registered (added, or added again after a removal): a
    /// tab of it that never opened, and only said its host was not set up,
    /// drops that and opens as any restored tab does, when it is next shown
    /// (at once, if it is on screen). Only such remote tabs; a tab that ran
    /// keeps its own account.
    func hostAvailable(_ host: HostID) {
        guard !host.isLocal else { return }
        for tab in tabs where tab.kind == .session && tab.host == host && tab.surface == nil && tab.remote == nil
            && tab.launchPreparationError == RemoteCopy.notSetUp(host.rawValue) {
            tab.launchPreparationError = nil
            tab.activity = .idle
        }
    }

    /// Spawn the surface for a session tab on first activation (lazy restore).
    /// `evenIfRunning`: the person was told the session is running already
    /// (or that Temple couldn't check) and chose to open it (ADR-069).
    func ensureSurface(for tab: SessionTab, evenIfRunning: Bool = false) {
        guard !isQuitting, tab.kind == .session, tab.surface == nil else { return }
        guard let launcher = launcherForHost(tab.host) else {
            TempleUILog.launch.notice("host has no launcher: \(tab.host.rawValue, privacy: .public)")
            // A removed host: nothing is asked of it, and the tab says so.
            if !tab.host.isLocal {
                tab.launchPreparationError = RemoteCopy.notSetUp(tab.host.rawValue)
                tab.activity = .exited(status: -1)
            }
            return
        }
        tab.launchPreparationError = nil
        tab.commandWasSuspect = false
        tab.missingWorkingDirectory = nil
        tab.resumeTargetMissing = false
        tab.resumeTargetAbsentAtLaunch = tab.isResume
            && tab.sessionKey.flatMap(sessionRow)?.transcriptConfirmedMissing == true
        // Every spawn needs a folder, row or no row: an empty cwd starts the
        // agent in Temple's own working directory. An orphan restored chip
        // or a catalog session that never recorded one stops here.
        guard !tab.projectPath.isEmpty else {
            tab.launchPreparationError = Self.unknownDirectoryMessage
            tab.activity = .exited(status: -1)
            pendingRestoreActivation = tab.id
            return
        }
        if let remote = launcher as? RemoteSessionHost {
            remoteTabs.ensureSurface(for: tab, on: remote, resumeAnyway: false,
                                     resumeUnconfirmed: evenIfRunning && tab.alreadyRunning?.resumeUnconfirmed == true,
                                     evenIfRunning: evenIfRunning)
            return
        }
        tab.alreadyRunning = nil
        if tab.isResume, !evenIfRunning, let sid = tab.sessionID {
            let agents = Set(tabs.compactMap { $0.hasLiveProcess ? $0.agentPID : nil })
            let check = runningHere(tab.agent, sid, agents)
            if check != .notSeen {
                tab.alreadyRunning = SessionTab.AlreadyRunning(check: check)
                return
            }
        }
        let spec = AgentLaunchSpec(agent: tab.agent,
            mode: tab.isResume ? .resume(sessionID: tab.sessionID!) : .new(sessionID: tab.sessionID),
            directory: tab.projectPath, host: tab.host, prompt: tab.isResume ? nil : tab.launchPrompt)
        let launch: AgentLaunch
        do { launch = try launcher.prepare(spec) }
        catch HostLaunchError.directoryMissing(let path) {
            showMissingFolder(tab, path)
            return
        } catch {
            TempleUILog.launch.error("command preparation failed: \(String(describing: error), privacy: .public)")
            tab.launchPreparationError = error.localizedDescription
            tab.commandWasSuspect = true
            tab.activity = .exited(status: -1)
            return
        }
        // A session Temple has on this host as the other agent's is not run.
        if let sid = tab.sessionID,
           let refusal = openedHandler?(SessionOpen(id: sid, host: tab.host, via: tab.isResume ? .opened : .created,
                                                    agent: tab.agent, locator: tab.transcriptHint,
                                                    carried: tab.carriedMarks)).launchRefusal {
            launch.result?.cancel()
            tab.launchPreparationError = refusal
            tab.activity = .exited(status: -1)
            return
        }
        // The launcher armed its result before returning, so nothing the
        // spawn reports can be missed; it is held until the spawn has started.
        tab.setLaunch(launch)
        let surface = surfaceFactory.makeSurface(appearance: appearanceProvider())
        surface.delegate = self
        let spawnedAt = now()
        tab.attach(surface: surface, at: spawnedAt)
        // The shell should know it is in Temple, not in the library that
        // drives its PTY. A command's own variables still win.
        do {
            try surface.start(TerminalIdentity.apply(to: launch.command))
        } catch {
            TempleUILog.launch.error("spawn failed: agent=\(tab.agent.rawValue, privacy: .public) argv0=\(launch.displayArgv.first ?? "?", privacy: .public) cwd=\(launch.command.cwd, privacy: .public) error=\(String(describing: error), privacy: .public)")
            tab.launchResult?.cancel()
            tab.launchResult = nil
            // A surface that won't even start is always the command's problem.
            tab.commandWasSuspect = true
            diagnoseExit(tab)
            tab.activity = .exited(status: -1)
            return
        }
        // The command line's first message went on this spawn's command
        // line: never again, and the session has a conversation now.
        if spec.prompt != nil {
            tab.launchPrompt = nil
            tab.inputSubmitted = true
        }
        // The folder is recorded only when the launch reports entering it
        // (`handleLaunchEvent`), never from a start that merely returned.
        tab.launchObservation = SessionTab.LaunchObservation(at: spawnedAt, directory: nil)
        // From here on, what this launch reports reaches this tab — and only
        // while it is still this tab's launch.
        if let channel = launch.result {
            channel.onEvent = { [weak self, weak tab, weak channel] event in
                guard let self, let tab, let channel, tab.launchResult === channel else { return }
                self.handleLaunchEvent(event, for: tab)
            }
        }
        if let key = tab.sessionKey, !isQuitting { touchHandler?(key, spawnedAt) }
        if case .running(let pid) = surface.processState, let key = tab.sessionKey {
            registry.register(pid: pid, session: key)
        }
        tab.activity = .running
        // Item E: a freshly spawned agent boots into .running; if it never rings
        // and its title goes quiet, settle it to .idle so the close gate doesn't
        // treat a resting prompt as "still working".
        markSpawned(tab)
        lastTitleChange[tab.id] = Date()
        scheduleSettle(for: tab)
    }

    /// Deliver whatever every live launch has reported so far, now. The exit
    /// path does this per tab; tests use it to avoid waiting on file events.
    func drainLaunchResults() {
        for tab in tabs { tab.launchResult?.drain() }
    }

    private func showMissingFolder(_ tab: SessionTab, _ path: String) {
        TempleUILog.launch.notice("not spawning in a missing folder: \(path, privacy: .public)")
        tab.launchPreparationError = "The folder \(path) no longer exists."
        tab.activity = .exited(status: -1)
    }

    /// What a launch reported. The folder becomes tab-sourced only here; a
    /// launcher failure is kept for the exit to show, however long the
    /// process lived.
    private func handleLaunchEvent(_ event: LaunchEvent, for tab: SessionTab) {
        switch event {
        case .directoryEstablished(let directory):
            guard tab.launchObservation != nil else { return }
            tab.launchObservation?.directory = directory
            if let key = tab.sessionKey { launchDirectoryHandler?(key, directory) }
        case .failed(let category, let message):
            TempleUILog.launch.notice("launch failed before the agent ran: \(category.rawValue, privacy: .public)")
            tab.launchFailure = LaunchFailure(category: category, message: message)
        case .agentProcess(let pid):
            guard tab.host.isLocal else { return }
            // Restart asks what runs under it (the surface's own pid is a
            // placeholder).
            tab.agentPID = pid
            // Every Antigravity launch, new or resumed, is watched for its
            // life: the lock moves on `/clear` and an in-TUI `/resume`
            // (ADR-050).
            if tab.agent == .antigravity { watchProcess(tab, pid: pid) }
        case .finished:
            break
        }
    }

    /// How often a provisional Antigravity tab asks which conversation its
    /// process has loaded. Its conversation exists only from the first
    /// prompt, which may be minutes after the launch, or never.
    var processAdoptionInterval: TimeInterval = 1

    /// How often a bound Antigravity tab asks again, to follow its process
    /// to the conversation a `/clear` or an in-TUI `/resume` loaded.
    var processFollowInterval: TimeInterval = 2

    /// Ask the tab's host which conversation the launch's process has
    /// loaded, for as long as it runs (ADR-043, ADR-050): a provisional tab
    /// adopts the first one; a bound tab follows a later one. Only the
    /// launch's own process is asked about, by pid and start time.
    private func watchProcess(_ tab: SessionTab, pid: Int32) {
        tab.processAdoption?.cancel()
        let launchedAt = tab.launchObservation?.at ?? now()
        let tabID = tab.id
        let host = tab.host
        let agent = tab.agent
        tab.processAdoption = Task { @MainActor [weak self] in
            // The process's start time, from the first answer: asked at once,
            // while the launch that reported the pid is fresh, so every later
            // answer is about that same process and never a reused pid.
            var started: ProcessStart?
            var lastReason: String?
            // A conversation this tab declined to follow: not tried again
            // while the process keeps it loaded.
            var declined: String?
            var first = true
            while !Task.isCancelled {
                if !first {
                    guard let model = self,
                          let tab = model.tabs.first(where: { $0.id == tabID }) else { return }
                    let interval = tab.isProvisional ? model.processAdoptionInterval : model.processFollowInterval
                    try? await Task.sleep(for: .seconds(interval))
                }
                first = false
                // The tab set is frozen once quitting starts.
                guard !Task.isCancelled, let model = self, !model.isQuitting,
                      let tab = model.tabs.first(where: { $0.id == tabID }) else { return }
                let answer = await model.reconciler.identifyProcess(
                    host: host, ProcessIdentityRequest(agent: agent, pid: pid, started: started, current: tab.sessionID))
                guard !Task.isCancelled, !model.isQuitting else { return }
                switch answer {
                case .session(let id, let locator, let createdAt, let processStart, let begun):
                    started = started ?? processStart
                    // Declined while loaded: once the process has moved on,
                    // coming back to it is asked about afresh.
                    if id != declined { declined = nil }
                    // Nothing asked in it yet (a `/clear`, a lone slash
                    // command): not this tab's until something is, or an
                    // empty row would stay behind (ADR-050).
                    guard begun else { continue }
                    // A conversation older than the launch was loaded (an
                    // in-TUI resume), not created by it; one whose creation
                    // can't be told is not claimed as created either.
                    let loaded = createdAt.map { $0 < launchedAt.addingTimeInterval(-2) } ?? true
                    if tab.isProvisional {
                        guard id != declined else { continue }
                        // Another tab here shows it: not this one's too. Stays
                        // provisional, and a later conversation is still adopted.
                        if model.tabs.contains(where: { $0.id != tabID && $0.sessionKey == SessionKey(id: id, host: host) }) {
                            TempleUILog.launch.notice("Antigravity tab didn't adopt \(id, privacy: .public): another tab shows it")
                            declined = id
                            continue
                        }
                        switch model.adopt(sessionID: id, for: tabID, locator: locator, via: loaded ? .opened : .created,
                                           requireWrittenJoin: true) {
                        case .joined:
                            TempleUILog.launch.notice("Antigravity tab adopted \(id, privacy: .public)\(loaded ? " (loaded)" : "", privacy: .public)")
                            continue // and keep following it
                        case .failed:
                            continue // the write failed: ask again, and join again
                        case .refused:
                            declined = id // the other agent's: a later conversation may be this tab's
                            continue
                        case nil:
                            return
                        }
                    }
                    guard id != tab.sessionID, id != declined else { continue }
                    switch model.follow(sessionID: id, for: tabID, locator: locator, via: loaded ? .opened : .created) {
                    case .followed, .failed, nil:
                        continue // a failed write is asked again
                    case .declined:
                        declined = id
                    }
                case .none(let processStart):
                    started = started ?? processStart
                case .ended, .unsupported:
                    return
                case .inconclusive(let reason, let processStart):
                    started = started ?? processStart
                    if reason != lastReason {
                        TempleUILog.launch.notice("Antigravity process \(pid) not identified yet: \(reason, privacy: .public)")
                        lastReason = reason
                    }
                }
            }
        }
    }

    // MARK: Activity settle (Item E)

    /// How long after spawn (or the last title change) a still-`.running`, never-
    /// rung session decays to `.idle`. Overridable so tests exercise it fast.
    var settleDelaySeconds: TimeInterval = 15
    /// A session whose title changed within this window is treated as actively
    /// working (Claude Code live-updates its title while thinking).
    var titleQuietWindow: TimeInterval = 4
    /// A title change this soon after a bell is the agent's own finishing
    /// retitle (work → bell → title resets), not new work — the idle→running
    /// promotion in `didUpdateTitle` ignores it.
    var ringGraceSeconds: TimeInterval = 3

    /// Last time each tab's title changed — feeds the settle heuristic.
    /// Also reset by a spawn and by input (the quiet window starts again).
    var lastTitleChange: [SessionTab.ID: Date] = [:]
    /// Tabs whose agent was given work, or took some up, since its process
    /// spawned: input submitted, or a title that brought it back from rest.
    /// Only a spawn clears it (a bell does not: the turn it ended was work).
    var activeSinceSpawn: Set<SessionTab.ID> = []
    /// Tabs whose terminal received any input since the spawn (any key,
    /// committed or dropped text; `surfaceDidReceiveInput`), apart from the
    /// Return the activity heuristic reads: a first prompt sent with keypad
    /// Enter, a key that answers a prompt, a paste. It only bars an early
    /// close as at rest; it changes no activity.
    var inputSinceSpawn: Set<SessionTab.ID> = []
    /// The earliest, after its launch, a Codex tab asks for its id again
    /// (`surfaceDidSubmitInput`): past the launch's own round.
    var codexLaunchAdoptionWindow: TimeInterval = 6
    /// New local Codex tabs asking for their id again after a Return
    /// (`surfaceDidSubmitInput`): one round at a time each.
    var codexSubmitAdoptions: Set<SessionTab.ID> = []
    /// Of those, the ones that got another Return while their round ran.
    var codexReturnedDuringRound: Set<SessionTab.ID> = []
    /// How long after a Codex tab's first Return it asks for its id again:
    /// Codex writes the rollout within a second of it, measured; a second
    /// try for a slow write. Each round decides at once (its window, around
    /// the launch, is past), so the two never run together.
    var codexReturnRetries: [TimeInterval] = [2, 8]
    /// How long an agent's "blocked" report must hold before the command
    /// line's `wait` answers it (`ControlAgents`); tests shorten it.
    var blockedSettle: Duration = .seconds(4)
    /// Tabs on a host reattached to an agent already running (the spawn
    /// started nothing) whose state Temple can't read yet: no input since,
    /// no wake, and the settle timer's first reading not taken. A close
    /// meanwhile says the agent may still be working, not that it is.
    var unsettledReattach: Set<SessionTab.ID> = []
    /// Tabs whose agent has reported its own state (OSC 7501) since its
    /// process spawned. For them the reports decide the activity, and the
    /// inference (title, Return, bell, settle timer) stands aside until the
    /// next spawn (ADR-052).
    var statusReportingTabs: Set<SessionTab.ID> = []
    /// The last report that wanted you (blocked, done or error) that you
    /// have looked at, per reporting tab. An agent may send the same report
    /// again: a repeat of one you saw is not news, while a different one, or
    /// one after new work, is. Once a prompt you saw ends, nothing about it
    /// is unseen.
    var seenReport: [SessionTab.ID: ProgramStatusReport] = [:]
    /// The last title each terminal reported, shown or not, for recency.
    var lastReportedTitle: [SessionTab.ID: String] = [:]
    /// Last bell/notification per tab — guards the idle→running promotion.
    private var lastRing: [SessionTab.ID: Date] = [:]
    /// Pending settle timers, keyed by tab, so they can be cancelled/replaced.
    private var settleTasks: [SessionTab.ID: Task<Void, Never>] = [:]

    func scheduleSettle(for tab: SessionTab) {
        settleTasks[tab.id]?.cancel()
        let delay = settleDelaySeconds
        // A tab on a host settles through the remote gate like every other
        // late completion that touches it.
        let ticket = tab.remote != nil ? remoteTabs.gate.ticket(for: tab) : nil
        settleTasks[tab.id] = Task { [weak self, weak tab] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self, let tab else { return }
            if let ticket, !self.remoteTabs.gate.admit(.settle, ticket) { return }
            self.settleIfQuiet(tab)
        }
    }

    /// Whether a `.running` tab **on a host** may be closed as at rest now,
    /// before the settle timer has fired. A tab on this Mac never is: its
    /// close keeps the timer's reading, exactly as before remote (the rule
    /// exists for a host, where a reopen boots into running and a close
    /// asks Detach or Stop). Only on positive evidence that the agent has
    /// done nothing this spawn. The spawn started the agent (a launch, a
    /// reopen's resume; never a reattach to a running remote run), its
    /// terminal received no input since (no key at all, no committed or
    /// dropped text: not only Return), its title did not bring it back from
    /// rest, and its title has been quiet for `titleQuietWindow`:
    /// an agent booting, resuming or waiting at a trust screen. Anything
    /// else waits for the timer, then the working prompt: a quiet or
    /// unrelated title after a Return is no evidence (a long tool call holds
    /// its title), and a misread at close destroys the turn (a local close
    /// hangs up and reaps the agent; a remote one stops its session).
    /// Asking changes nothing; `settleNow` applies it. The quit gate does
    /// not ask: it keeps the timer's reading (there a working agent on a
    /// host is detached, not stopped).
    public func isAtRestNow(_ tab: SessionTab) -> Bool {
        guard tab.kind == .session, tab.remote != nil, tab.activity == .running, !activeSinceSpawn.contains(tab.id),
              !inputSinceSpawn.contains(tab.id),
              let changed = lastTitleChange[tab.id] else { return false }
        return Date().timeIntervalSince(changed) >= titleQuietWindow
    }

    /// The tab at rest: its timer cancelled, idle.
    public func settleNow(_ tab: SessionTab) {
        settleTasks[tab.id]?.cancel()
        settleTasks[tab.id] = nil
        tab.activity = .idle
    }

    /// A spawn. One that starts the agent (a launch, a resume): what came
    /// before is not this process's. A reattach to a remote run already
    /// running (`startsAgent` false) is not: the agent's state carries over
    /// from before the detach (it may be mid tool call), so it is never
    /// taken as at rest early.
    func markSpawned(_ tab: SessionTab, startsAgent: Bool = true) {
        inputSinceSpawn.remove(tab.id)
        statusReportingTabs.remove(tab.id)
        seenReport.removeValue(forKey: tab.id)
        if startsAgent { activeSinceSpawn.remove(tab.id) } else { activeSinceSpawn.insert(tab.id) }
        if startsAgent || tab.remote == nil { unsettledReattach.remove(tab.id) } else { unsettledReattach.insert(tab.id) }
    }

    /// The close prompt for a tab on a host just reattached: Temple can't
    /// tell yet whether its agent is working (it was reattached a moment
    /// ago and nothing since has said). Working once evidence arrives.
    public func workingIsUncertain(_ tab: SessionTab) -> Bool {
        tab.remote != nil && tab.activity == .running && unsettledReattach.contains(tab.id)
            && !inputSinceSpawn.contains(tab.id)
    }

    /// A restored chip of a session on a host, not opened this run, whose
    /// session has a run there that is not Ended (as the host's store last
    /// read it): its agent may be working, and Temple has nothing that says.
    /// Its close asks, as a reattached tab's does; the command line refuses
    /// it without `--force`.
    public func chipMayBeRunning(_ tab: SessionTab) -> Bool {
        guard tab.kind == .session, !tab.host.isLocal, tab.remote == nil, !tab.hasSurface,
              let sid = tab.sessionID else { return false }
        return remoteTabs.hasRun(sessionID: sid, host: tab.host)
    }

    /// Click a tab's chip or sidebar row, or the command line's open, for a
    /// tab that exists: focused, and, on a host whose client ended
    /// (Disconnected, or Status unknown), reconnected: an attach, never a
    /// creation. `evenIfRunning` applies to this one open only (ADR-069).
    public func focusOrReconnect(_ tab: SessionTab, evenIfRunning: Bool = false) {
        activate(tab, saving: true, evenIfRunning: evenIfRunning)
        if tab.hasSurface, tab.remote.map(RemoteTabController.reconnectable) == true {
            remoteTabs.reconnect(tab, evenIfRunning: evenIfRunning)
        }
    }

    private func settleIfQuiet(_ tab: SessionTab) {
        // The timer's reading is taken: whatever it says is evidence.
        unsettledReattach.remove(tab.id)
        // Only a still-booting/working session decays; a bell (→ idle/attention),
        // input (→ running, reschedules), or exit will have moved it on already.
        // An agent that reports its own state is never decayed by a guess.
        guard tab.activity == .running, !statusReportingTabs.contains(tab.id) else { return }
        let sinceTitle = lastTitleChange[tab.id].map { Date().timeIntervalSince($0) } ?? .infinity
        if sinceTitle >= titleQuietWindow {
            tab.activity = .idle
        } else {
            // Title still moving → the agent is working; wait another window.
            scheduleSettle(for: tab)
        }
    }

    func cancelSettle(for tabID: SessionTab.ID) {
        settleTasks[tabID]?.cancel()
        settleTasks[tabID] = nil
        lastTitleChange[tabID] = nil
        lastRing[tabID] = nil
    }

    // MARK: Settings (U9) and History — singleton utility tabs

    public func openSettings() {
        openUtility(.settings)
    }

    /// Open Settings at the part a warning is about: `agent`'s section, or the
    /// top of the page for a problem that is no one agent's (the shell). The
    /// page consumes the request (`consumeSettingsFocus`) once it has scrolled.
    public func openSettings(focusing agent: Agent?) {
        settingsFocusSerial += 1
        settingsFocus = SettingsFocusRequest(agent: agent, serial: settingsFocusSerial)
        openUtility(.settings)
    }

    /// Open Settings at its Hosts section: a tab on a host that is not
    /// added says so, with this.
    public func openSettingsAtHosts() {
        settingsFocusSerial += 1
        settingsFocus = SettingsFocusRequest(agent: nil, serial: settingsFocusSerial, hosts: true)
        openUtility(.settings)
    }

    /// Where the Settings page should land next; nil once it has.
    @Published public private(set) var settingsFocus: SettingsFocusRequest?
    private var settingsFocusSerial = 0

    public func consumeSettingsFocus(_ request: SettingsFocusRequest) {
        if settingsFocus == request { settingsFocus = nil }
    }

    /// ⌘Y, View ▸ Session History, the ⌘K bridge: open the History tab, or
    /// focus it if it is already open. Never away from it.
    public func openHistory() {
        openUtility(.history)
    }

    /// ⌘⇧B, View ▸ Board: open the Board, or focus it if it is open.
    public func openBoard() {
        openUtility(.board)
    }

    /// The Board was open when Temple quit. It comes back as its chip, and in
    /// front only if it was, with nothing else chosen meanwhile.
    func restoreBoard(active: Bool) {
        guard boardTab == nil else { return }
        let tab = SessionTab(kind: .board, sessionID: nil, agent: .claude, projectPath: "", title: "Board")
        tabs.append(tab)
        if active, activeTabID == nil { activeTabID = tab.id }
    }

    /// A tab put back without running anything: the chip a relaunch would
    /// restore, for a session whose tab was closed (the Board's undo). While
    /// the closed tab's agent is still ending, once it has.
    func addInertTab(for session: Session) {
        guard !isQuitting, let agent = session.agent, let directory = session.directory else { return }
        if let existing = sessionTab(for: session.id) {
            if closingTabIDs.contains(existing.id) { tabsAfterClose[session.id] = session }
            return
        }
        tabs.append(SessionTab(kind: .session, sessionID: session.sessionID, agent: agent, projectPath: directory,
                               title: session.displayTitle, isResume: true, host: session.host))
        persist()
    }
    private var tabsAfterClose: [SessionKey: Session] = [:]

    /// Back to the tab that was active before the current one, closing
    /// nothing — the launcher if there is none.
    public func returnToPreviousTab() {
        // Opened from the launcher: that is where it goes back to.
        if let current = activeTabID, openedFromLauncher.contains(current) {
            showHome()
            return
        }
        let previous = activationHistory.dropLast().last { id in
            id != activeTabID && tabs.contains { $0.id == id && reachableAutomatically($0) }
        }
        guard let previousID = previous,
              let tab = tabs.first(where: { $0.id == previousID }) else {
            showHome()
            return
        }
        if tab.kind == .session { activate(tab) } else { activeTabID = tab.id }
    }

    private func openUtility(_ kind: TabKind) {
        if let existing = tabs.first(where: { $0.kind == kind }) {
            if activeTabID != existing.id { activeTabID = existing.id }
            return
        }
        let tab = SessionTab(kind: kind, sessionID: nil, agent: .claude,
                             projectPath: "", title: kind.utilityTitle ?? "")
        tabs.append(tab)
        activeTabID = tab.id
    }

    /// Utility tabs (History, Settings) last reached from the launcher:
    /// leaving or closing one goes back there, not to a tab visited before
    /// it. Kept by `activeTabID`'s observer.
    private var openedFromLauncher: Set<SessionTab.ID> = []

    /// Whether going back or closing a tab may land on `tab` by itself. A
    /// chip that never opened, whose row or project is archived, may not:
    /// activating it would open it, and an open is what brings an archived
    /// row back.
    private func reachableAutomatically(_ tab: SessionTab) -> Bool {
        guard tab.kind == .session, !tab.hasSurface else { return true }
        if let key = tab.sessionKey, isArchived(key) || sessionRow(key)?.state.archived == true { return false }
        // The folder it would open in is the row's, when the row has learned
        // a newer one since the chip was saved.
        let rowProject = tab.sessionKey.flatMap { sessionRow($0)?.project }
        return !isProjectArchived(tab.projectKey) && !(rowProject.map(isProjectArchived) ?? false)
    }

    /// Where landing in `key` by itself goes: the tab you were last on
    /// there, else its first, among the tabs it may land on.
    private func automaticTab(in key: ProjectKey) -> SessionTab? {
        let inProject = tabs.filter { $0.kind == .session && $0.projectKey == key && reachableAutomatically($0) }
        return lastActiveTabByProject[key].flatMap { id in inProject.first { $0.id == id } } ?? inProject.first
    }

    // MARK: Close (U3 lifecycle)

    /// The tab awaiting a close-confirmation prompt (a busy agent). Drives the
    /// confirmation dialog; nil when nothing is pending.
    @Published public var pendingCloseTabID: SessionTab.ID?

    public var pendingCloseTab: SessionTab? {
        pendingCloseTabID.flatMap { id in tabs.first { $0.id == id } }
    }

    /// A tab on a host whose agent is working, awaiting Detach / Stop / Cancel.
    @Published public var pendingRemoteCloseTabID: SessionTab.ID?

    public var pendingRemoteCloseTab: SessionTab? {
        pendingRemoteCloseTabID.flatMap { id in tabs.first { $0.id == id } }
    }

    /// User-initiated close gate (chip ✕ / ⌘W). A session tab whose agent is
    /// actively **working** (`.running`, with a live surface) asks first —
    /// closing would interrupt it. Everything else (idle / needs-attention /
    /// exited / inert chip / Settings) closes immediately.
    public func requestClose(tabID: SessionTab.ID) {
        guard let tab = tabs.first(where: { $0.id == tabID }) else { return }
        // On a host, an agent that has done nothing since it spawned is at
        // rest once its title is quiet, whether or not the settle timer has
        // fired. Never on this Mac (`isAtRestNow`).
        if isAtRestNow(tab) { settleNow(tab) }
        // A working agent on a host: Detach (it keeps working) or Stop. A
        // restored chip never opened this run, whose session has a run on
        // its host that is not Ended, may be working too: the same question,
        // since closing it stops the run (as closing its open tab would).
        let working = tab.kind == .session && tab.remote != nil && tab.hasLiveProcess && tab.activity == .running
        if working || chipMayBeRunning(tab) {
            pendingRemoteCloseTabID = tabID
            return
        }
        if tab.kind == .session, tab.hasSurface, tab.activity == .running {
            pendingCloseTabID = tabID
        } else {
            closeTab(tabID)
        }
    }

    public func requestCloseActiveTab() {
        if let id = activeTabID { requestClose(tabID: id) }
    }

    /// Proceed with the pending close (user confirmed).
    public func confirmPendingClose() {
        guard let id = pendingCloseTabID else { return }
        pendingCloseTabID = nil
        closeTab(id)
    }

    public func cancelPendingClose() { pendingCloseTabID = nil }

    /// Close a tab from the UI. Session tabs end their process gracefully; the
    /// eventual `.exited` delegate callback removes the tab. Inert chips and the
    /// Settings tab are removed immediately.
    /// A tab the person never used this run: nothing submitted, and no
    /// terminal input since its latest spawn (a key, committed text, a
    /// paste, a click delivered to the program: `surfaceDidReceiveInput`).
    /// Closing or ending such a tab is not the person using the session:
    /// no recency bump, and no touch that could spend a keep while the
    /// close's drop is being decided (ADR-038). Input without Return keeps
    /// the touch, since it may be the only record of that use; it does not
    /// make the session started (`startedNothing`).
    func unusedThisRun(_ tab: SessionTab) -> Bool {
        tab.startedNothing && !inputSinceSpawn.contains(tab.id)
    }

    public func closeTab(_ tabID: SessionTab.ID) {
        guard !isQuitting, let tab = tabs.first(where: { $0.id == tabID }) else { return }
        // A closing tab adopts nothing more (ADR-043).
        tab.processAdoption?.cancel(); tab.processAdoption = nil
        if tab.kind == .session, let sessionID = tab.sessionID {
            let key = SessionKey(id: sessionID, host: tab.host)
            if !closingTabIDs.contains(tabID), tab.remote?.phase != .stopping { willCloseTabHandler?(key) }
            if !unusedThisRun(tab) { touchHandler?(key, nil) }
            closedTabs.append(ClosedTabRecord(
                host: tab.host,
                sessionID: sessionID,
                agent: tab.agent,
                projectPath: tab.projectPath,
                title: tab.title
            ))
            if closedTabs.count > Self.closedTabLimit {
                closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit)
            }
        }
        if tab.remote != nil {
            remoteTabs.close(tab, .stopIfRunning)
            return
        }
        if let surface = tab.surface, case .running = surface.processState {
            closingTabIDs.insert(tabID)  // user-initiated: always remove on exit
            runtime.close(surface)       // delegate .exited → removeTab
        } else {
            removeTab(tabID)
        }
    }

    /// Tabs the user explicitly closed — their `.exited` always removes the
    /// tab, bypassing the early-exit grace that keeps failed launches visible.
    var closingTabIDs: Set<SessionTab.ID> = []

    // MARK: Restart (Mentes 339281ee)

    /// A restart that asks first: the agent is working, or has commands
    /// running that the restart may end, or Temple couldn't look.
    public struct RestartQuestion: Equatable {
        public let tabID: SessionTab.ID
        public let working: Bool
        /// Reattached a moment ago: Temple can't tell yet whether it works.
        public let mayBeWorking: Bool
        public let commands: RunningCommands
        /// What the question is about: the surface that ran then, and on a
        /// host the run it was attached to. A launch that replaced either
        /// meanwhile is not restarted on this answer.
        let surface: ObjectIdentifier?
        let handle: String?

        public static func == (a: Self, b: Self) -> Bool {
            a.tabID == b.tabID && a.working == b.working && a.mayBeWorking == b.mayBeWorking
                && a.commands == b.commands && a.surface == b.surface && a.handle == b.handle
        }
    }

    @Published public var pendingRestart: RestartQuestion?

    public var pendingRestartTab: SessionTab? {
        pendingRestart.flatMap { question in tabs.first { $0.id == question.tabID } }
    }

    /// This Mac's tabs whose agent is ending to start again in place.
    @Published var restartingTabIDs: Set<SessionTab.ID> = []

    /// Tabs opened from the running-sessions list to restart a run on a
    /// host: each restarts once attached, to that run, within
    /// `restartOnAttachWindow`. A tab closed meanwhile, a failed attach or
    /// a later reconnect never restarts on it.
    struct RestartOnAttach: Equatable { let handle: String; let until: Date }
    var restartOnAttach: [SessionTab.ID: RestartOnAttach] = [:]
    var restartOnAttachWindow: TimeInterval = 60

    /// Restart's command checks still out: one per tab at a time.
    var restartChecksInFlight: Set<SessionTab.ID> = []

    /// Whether a session is already running on this Mac, given the agents of
    /// this Temple's own tabs. `AppModel` sets the real one.
    var runningHere: (Agent, String, Set<Int32>) -> RunningCheck = { _, _, _ in .notSeen }

    /// Open anyway: the tab's question is answered, and it opens.
    public func openEvenIfRunning(_ tab: SessionTab) {
        guard tab.alreadyRunning != nil, !tab.hasSurface else { return }
        ensureSurface(for: tab, evenIfRunning: true)
        if activeTabID == tab.id { tab.surface?.focus() }
    }

    /// Looks again, as opening the tab does.
    public func checkRunningAgain(_ tab: SessionTab) {
        guard tab.alreadyRunning != nil else { return }
        ensureSurface(for: tab)
        if activeTabID == tab.id { tab.surface?.focus() }
    }

    /// The commands an agent here has running (tests stand in for it); nil
    /// when the process table couldn't be read.
    var runningCommandsHere: (Int32) -> [String]? = { LocalHostLauncher.runningCommands(under: $0) }

    /// Continues an agent here that suspended itself; true when it had
    /// (tests stand in for it).
    var resumeSuspendedHere: (Int32) -> Bool = { LocalHostLauncher.resumeSuspended($0) }
    var suspendCheckInterval: TimeInterval = 0.1
    /// The agents being watched after a ⌃Z, by pid, and the looks each has
    /// left: one watch each, and every press starts its count again.
    private var suspendLooksLeft: [Int32: Int] = [:]

    /// A tab whose agent runs now, with a session id: it can stop and
    /// resume the same session in place, under a fresh environment (a new
    /// login token, for one). A tab still learning its id cannot.
    public func canRestart(_ tab: SessionTab) -> Bool {
        guard !isQuitting, tab.kind == .session, tab.sessionID != nil, !tab.isProvisional, tab.hasLiveProcess,
              !restartingTabIDs.contains(tab.id) else { return false }
        if let remote = tab.remote { return remote.handle != nil && remote.phase != .stopping }
        return true
    }

    /// Restart, asking first when the agent is working, may be (reattached
    /// a moment ago), or has commands running (or Temple couldn't look), as
    /// Close asks for a working agent. Whether it works is read when the
    /// check answers, so a prompt sent meanwhile counts.
    public func requestRestart(tabID: SessionTab.ID) {
        guard let tab = tabs.first(where: { $0.id == tabID }), canRestart(tab),
              !restartChecksInFlight.contains(tabID) else { return }
        if isAtRestNow(tab) { settleNow(tab) }
        let surface = tab.surface.map { ObjectIdentifier($0) }
        if tab.remote != nil {
            let handle = tab.remote?.handle
            restartChecksInFlight.insert(tabID)
            remoteTabs.runningCommands(tab) { [weak self] commands in
                guard let self else { return }
                self.restartChecksInFlight.remove(tabID)
                guard let tab = self.tabs.first(where: { $0.id == tabID }), self.canRestart(tab),
                      tab.surface.map({ ObjectIdentifier($0) }) == surface, tab.remote?.handle == handle else { return }
                self.askOrRestart(tab, commands: commands)
            }
            return
        }
        let commands: RunningCommands
        if let pid = tab.agentPID, let list = runningCommandsHere(pid) {
            commands = .found(list)
        } else {
            commands = .unknown(reason: tab.agentPID == nil ? "its process isn't known" : "the process list couldn't be read")
        }
        askOrRestart(tab, commands: commands)
    }

    /// Restart from the running-sessions list: the session's tab if one is
    /// open here showing that run, else a tab opened for it (as Open does),
    /// which restarts once attached to that run. Whether anything was
    /// started; never a tab showing another run of the same session (one
    /// kept by Resume anyway).
    @discardableResult
    public func restartFromList(sessionID: String, host: HostID, handle: String, open: () -> Bool) -> Bool {
        let key = SessionKey(id: sessionID, host: host)
        if let tab = sessionTab(for: key) {
            guard tab.remote?.handle == nil || tab.remote?.handle == handle else { return false }
            if tab.hasLiveProcess, tab.remote?.handle == handle {
                activate(tab)
                requestRestart(tabID: tab.id)
                return true
            }
        }
        guard open(), let tab = sessionTab(for: key) else { return false }
        restartOnAttach[tab.id] = RestartOnAttach(handle: handle, until: now().addingTimeInterval(restartOnAttachWindow))
        return true
    }

    /// Whether the list offers Restart for this run: not while a tab here
    /// shows another run of the same session.
    public func offersRestartFromList(sessionID: String, host: HostID, handle: String) -> Bool {
        guard let tab = sessionTab(for: SessionKey(id: sessionID, host: host)), let shown = tab.remote?.handle else { return true }
        return shown == handle
    }

    /// The restart a list asked for, if this attach is it: the same tab,
    /// the same run, in time. Spent either way.
    func takeRestartOnAttach(_ tab: SessionTab, handle: String) -> Bool {
        guard let pending = restartOnAttach.removeValue(forKey: tab.id) else { return false }
        return pending.handle == handle && now() < pending.until
    }

    private func askOrRestart(_ tab: SessionTab, commands: RunningCommands) {
        let mayBeWorking = workingIsUncertain(tab)
        let working = !mayBeWorking && tab.activity == .running
        if !working, !mayBeWorking, commands == .found([]) {
            restart(tab)
        } else {
            pendingRestart = RestartQuestion(tabID: tab.id, working: working, mayBeWorking: mayBeWorking,
                                             commands: commands, surface: tab.surface.map { ObjectIdentifier($0) },
                                             handle: tab.remote?.handle)
        }
    }

    public func confirmRestart() {
        guard let question = pendingRestart else { return }
        pendingRestart = nil
        guard let tab = tabs.first(where: { $0.id == question.tabID }), canRestart(tab),
              tab.surface.map({ ObjectIdentifier($0) }) == question.surface,
              tab.remote?.handle == question.handle else { return }
        restart(tab)
    }

    public func cancelRestart() { pendingRestart = nil }

    /// Ends the agent; its exit starts it again in the same tab, through
    /// the same launch as any open (`ensureSurface`), so it gets the
    /// environment a new tab would. Resumed once the person sent
    /// something; a tab that sent nothing starts its new session again.
    private func restart(_ tab: SessionTab) {
        TempleUILog.launch.notice("restart requested for a tab on \(tab.host.rawValue, privacy: .public)")
        // A session the agent named itself (adopted from its own store) has
        // a conversation to resume; a Temple-minted id has one once the
        // person sent something.
        if tab.inputSubmitted || tab.agent.mintsOwnID { tab.isResume = true }
        if tab.remote != nil {
            remoteTabs.restart(tab)
            return
        }
        guard let surface = tab.surface, case .running = surface.processState else { return }
        restartingTabIDs.insert(tab.id)
        runtime.close(surface)
    }

    /// The restarted agent ended: the tab opens again in place.
    private func relaunch(_ tab: SessionTab) {
        tab.dropSurface()
        tab.launchPreparationError = nil
        tab.activity = .idle
        ensureSurface(for: tab)
        if activeTabID == tab.id { tab.surface?.focus() }
    }

    /// Set once ⌘Q starts draining the agents. From here the open-tab set is
    /// frozen: it is what the next launch restores, and nothing the dying
    /// processes report may change it.
    public private(set) var isQuitting = false

    /// Freeze the tab set for restore, then let the caller drain the agents.
    public func prepareForQuit() {
        guard !isQuitting else { return }
        titlePersistTask?.cancel()
        titlePersistTask = nil
        persist()          // last write wins: capture the set as the user left it
        isQuitting = true
    }

    public func closeActiveTab() {
        if let id = activeTabID { closeTab(id) }
    }

    /// Reopen the newest user-closed session. Entries are spent if that session
    /// was opened by another route in the meantime, preventing duplicate tabs.
    public func reopenLastClosedTab() {
        while let closed = closedTabs.popLast() {
            if let open = sessionTab(for: SessionKey(id: closed.sessionID, host: closed.host)) {
                // ⌘⇧T can race the graceful close: the record is pushed the
                // moment the user closes, but the tab stays in `tabs` until
                // the process exits (up to the graceful timeout). That tab is
                // not "reopened elsewhere" — keep the record for the retry
                // after the exit lands, and resume nothing while the old
                // process still owns the session.
                if closingTabIDs.contains(open.id) {
                    closedTabs.append(closed)
                    return
                }
                continue  // genuinely reopened by another route — spent
            }
            // A row that cannot place itself yet reopens from the closed
            // tab's own facts, as a restored chip does (activate re-reads it).
            if let row = sessionRow(SessionKey(id: closed.sessionID, host: closed.host)), row.canResume {
                openSession(row)
                return
            }
            let tab = SessionTab(
                kind: .session,
                sessionID: closed.sessionID,
                agent: closed.agent,
                projectPath: closed.projectPath,
                title: closed.title,
                isResume: true, host: closed.host
            )
            tabs.append(tab)
            activate(tab, saving: false)
            persist()
            return
        }
    }

    /// The session's row was discarded (it never started): ⌘⇧T has nothing
    /// to resume for it. Records are dropped only then — a row that was kept
    /// (pinned, named, a transcript found) still reopens.
    public func forgetClosedTabs(session: SessionKey) {
        closedTabs.removeAll { $0.sessionID == session.id && $0.host == session.host }
    }

    func removeTab(_ tabID: SessionTab.ID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = tabs[index]
        awaitingExitDiagnosis.remove(tabID)
        cancelSettle(for: tabID)
        activeSinceSpawn.remove(tabID)
        inputSinceSpawn.remove(tabID)
        unsettledReattach.remove(tabID)
        statusReportingTabs.remove(tabID)
        seenReport.removeValue(forKey: tabID)
        lastReportedTitle.removeValue(forKey: tabID)
        // Nothing a closed tab's launch reports later can reach anyone.
        tab.launchResult?.cancel()
        tab.launchResult = nil
        if let key = tab.sessionKey { registry.unregister(session: key) }
        let wasActive = activeTabID == tabID
        let backToLauncher = openedFromLauncher.remove(tabID) != nil
        tabs.remove(at: index)
        // Free the native surface here, at a known point, not when ARC gets to
        // the tab: the runtime orders the free against its own drain so a
        // queued title cannot reach the surface spawned next (GhosttyApp.release).
        tab.surface?.release()
        // A gone tab must not be anyone's "go back here" target — least of
        // all its own successor's.
        activationHistory.removeAll { $0 == tabID }
        // A project with no tabs left is not switchable — forget it, or the MRU
        // list grows for the life of the run as folders come and go.
        if !tabs.contains(where: { $0.kind == .session && $0.projectKey == tab.projectKey }) {
            forgetProject(tab.projectKey)
            lastActiveTabByProject.removeValue(forKey: tab.projectKey)
        } else if lastActiveTabByProject[tab.projectKey] == tabID {
            // The project stays open: its last tab is now the most recent one
            // of its own you visited, if any.
            lastActiveTabByProject[tab.projectKey] = lastVisitedTab(in: tab.projectKey)
        }
        if wasActive {
            if backToLauncher { activeTabID = nil }
            // No save of its own: removeTab's, just below, covers it.
            else { selectNeighbor(removedProject: tab.projectKey) }
        }
        persist()
        // After persist: the row must no longer be in a restorable tab.
        if tab.startedNothing, let key = tab.sessionKey { unstartedHandler?(key) }
        remoteTabs.tabRemoved(tab)
        if let key = tab.sessionKey, let session = tabsAfterClose.removeValue(forKey: key) { addInertTab(for: session) }
    }

    private func selectNeighbor(removedProject: ProjectKey) {
        // Go back where you came from (browser MRU): closing Settings or a
        // just-opened tab returns to the previously active tab, wherever it
        // lives — not to the first tab in the row.
        if let previous = activationHistory.reversed().lazy
            .compactMap({ id in self.tabs.first { $0.id == id } })
            .first(where: reachableAutomatically) {
            if previous.kind == .session { activate(previous, saving: false) } else { activeTabID = previous.id }
            return
        }
        // The trail ran out (it is capped): prefer the same project, else the
        // most recently used one, each on the tab it was last on.
        if let next = automaticTab(in: removedProject)
            ?? projectKeysByRecency.lazy.compactMap(automaticTab(in:)).first {
            activate(next, saving: false)
        } else if let utility = tabs.first(where: \.isUtility) {
            activeTabID = utility.id
        } else {
            activeTabID = nil
            // Keep activeProjectKey so the launcher defaults to the last project.
        }
    }

    // MARK: Auto-close on process exit (ADR-010 reverse direction)

    /// Exits younger than this keep their tab (visible failure); older exits
    /// auto-close (the user ended the agent). Tests shrink it to exercise the
    /// auto-close path with instantly-exiting fakes.
    var earlyExitGraceSeconds: TimeInterval = 5

    private func autoClose(surface: TerminalSurface) {
        guard let tab = tab(for: surface) else { return }
        removeTab(tab.id)
    }

    // MARK: Drag reorder (per-project, persisted)

    /// Reorder the visible tab row by visible-row indices. The row is the active
    /// project's session chips plus any open utility chips at their offsets —
    /// so every kind is draggable. Dragging a utility chip just records its new
    /// global offset; dragging a session chip reorders the sessions within
    /// the active project (other projects' order is preserved).
    public func moveTab(fromOffsets: IndexSet, toOffset: Int) {
        let before = visibleTabs
        var row = before
        row.move(fromOffsets: fromOffsets, toOffset: toOffset)
        // A utility chip's offset always follows the moved row — including
        // when a SESSION was dragged across it. The drag gesture moves one slot
        // per swap, so "session crosses Settings" arrives as an adjacent
        // exchange; keeping Settings pinned made that exchange reconstruct the
        // original row (a silent no-op the drag's slot arithmetic then drifted
        // against), and no session could ever pass the Settings chip.
        for (offset, tab) in row.enumerated() where tab.isUtility {
            utilityRowOffsets[tab.kind] = offset
        }
        // Write the reordered session chips back into the master list, preserving
        // other projects' relative order.
        guard let project = activeProjectKey else { persist(); return }
        let newOrder = row.filter { $0.kind == .session }
        var iterator = newOrder.makeIterator()
        var reordered: [SessionTab] = []
        for tab in tabs {
            if tab.kind == .session && tab.projectKey == project {
                if let next = iterator.next() { reordered.append(next) }
            } else {
                reordered.append(tab)
            }
        }
        tabs = reordered
        persist()
    }

    // MARK: Project switching (the strip is scoped to one project)

    /// The projects you have sessions open in, in the order their first tab was
    /// opened. Deliberately not recency-ordered: a switcher whose entries
    /// reshuffle as you use it is one you can't build muscle memory for.
    public var openProjectKeys: [ProjectKey] {
        var seen = Set<ProjectKey>()
        return tabs.compactMap { tab in
            guard tab.kind == .session, seen.insert(tab.projectKey).inserted else { return nil }
            return tab.projectKey
        }
    }
    /// Compatibility for legacy callers. Presentation uses host-aware keys.
    private var lastActiveTabByProject: [ProjectKey: SessionTab.ID] = [:]
    /// The most recent tab of `key` on the trail.
    private func lastVisitedTab(in key: ProjectKey) -> SessionTab.ID? {
        activationHistory.last { id in tabs.contains { $0.id == id && $0.kind == .session && $0.projectKey == key } }
    }
    /// The trail as saved: the visits on it, led by each open project's last
    /// tab that fell off it (the trail is capped), oldest project first.
    /// Tabs with no session id yet are left out; `persist()` saves again
    /// once one has it, as it does for the tab set.
    private func visitTrailToSave() -> [TabVisit] {
        let fallen = lastActiveTabByProject.filter { !activationHistory.contains($0.value) }
        let leading = projectKeysByRecency.reversed().compactMap { fallen[$0] }
        return (leading + activationHistory).compactMap { id in
            guard let tab = tabs.first(where: { $0.id == id }), tab.kind == .session, !tab.isProvisional,
                  let sid = tab.sessionID else { return nil }
            return TabVisit(project: tab.projectKey, sessionID: sid)
        }
    }
    /// Tests only: the trail is capped in a long run; this stands in for that.
    func forgetActivationTrailForTesting() { activationHistory.removeAll() }
    public var projectKeysByRecency: [ProjectKey] {
        let open = Set(openProjectKeys)
        let recent = projectMRU.filter(open.contains)
        return recent + openProjectKeys.filter { !recent.contains($0) }
    }
    /// Most recently used first, and only projects with a tab open. Saved on
    /// every change rather than at quit: a change is a project switch or a
    /// project's last tab closing, both paced by the user, and a crash or a
    /// force-quit then loses nothing. `restore()` reads it back, or a relaunch
    /// would order ⌘P by tab order behind whichever project you quit in.
    private var projectMRU: [ProjectKey] = []
    private func touchProject(_ key: ProjectKey) {
        guard projectMRU.first != key else { return }
        projectMRU.removeAll { $0 == key }
        projectMRU.insert(key, at: 0)
        persistence.saveProjectRecency(projectMRU)
    }
    private func forgetProject(_ key: ProjectKey) {
        guard projectMRU.contains(key) else { return }
        projectMRU.removeAll { $0 == key }
        persistence.saveProjectRecency(projectMRU)
    }
    public func activateProject(_ key: ProjectKey) {
        let inProject = tabs.filter { $0.kind == .session && $0.projectKey == key }
        guard let first = inProject.first else { return }
        let remembered = lastActiveTabByProject[key].flatMap { id in inProject.first { $0.id == id } }
        activate(remembered ?? first)
    }

    public func selectNextProject() { cycleProject(by: 1) }
    public func selectPreviousProject() { cycleProject(by: -1) }

    private func cycleProject(by delta: Int) {
        let list = openProjectKeys
        guard list.count > 1 else { return }
        let current = activeProjectKey.flatMap { list.firstIndex(of: $0) } ?? 0
        activateProject(list[(current + delta + list.count) % list.count])
    }

    // MARK: Keyboard switching

    /// ⌘1–8 within the active project (1-based, session tabs only); ⌘9 is
    /// the last one however many there are, as in Safari, Chrome and Ghostty.
    public func selectTab(index: Int) {
        let sessionTabs = tabs.filter { $0.kind == .session && $0.projectKey == activeProjectKey }
        if index == 9, let last = sessionTabs.last { return activate(last) }
        guard index >= 1, index <= sessionTabs.count else { return }
        activate(sessionTabs[index - 1])
    }

    /// ⌘⇧] / ⌘⇧[ — the next / previous chip in the strip, in the order it
    /// shows them (utility tabs included), wrapping at the ends. From the
    /// launcher, where no chip is active, next is the first and previous
    /// the last.
    public func selectNextTab() { stepTab(by: 1) }
    public func selectPreviousTab() { stepTab(by: -1) }

    private func stepTab(by delta: Int) {
        let strip = visibleTabs
        guard !strip.isEmpty else { return }
        guard let current = strip.firstIndex(where: { $0.id == activeTabID }) else {
            return activate(delta > 0 ? strip[0] : strip[strip.count - 1])
        }
        activate(strip[(current + delta + strip.count) % strip.count])
    }

    /// What the ⌃⇥ switcher walks: every open tab, most recently visited first
    /// (the active tab leads, mirroring `projectsByRecency`). Spans projects —
    /// the activation trail does too, and `activate` handles the project
    /// switch. Tabs never visited this run (relaunch-restored chips) follow in
    /// row order, so nothing open is unreachable.
    public var tabsByRecency: [SessionTab] {
        let visited = activationHistory.reversed().compactMap { id in tabs.first { $0.id == id } }
        let unvisited = tabs.filter { tab in !activationHistory.contains(tab.id) }
        return visited + unvisited
    }

    /// The tab for a session that you visited last: the one ⌘K ranks it by
    /// and opens, when a remote adoption left two tabs on one session.
    public func mostRecentTab(for key: SessionKey) -> SessionTab? {
        tabsByRecency.first { $0.kind == .session && $0.sessionKey == key }
    }

    // MARK: Persistence & lazy restore (U2)

    /// Title churn persists on a trailing edge. Every retitle used to rewrite
    /// the whole tab set through the DB synchronously — once a second per
    /// WORKING agent, forever. A restore only needs the title to be roughly
    /// current, so batching loses nothing; structural changes (open, close,
    /// reorder, quit) still call `persist()` directly.
    var titlePersistDelay: TimeInterval = 2.0
    private var titlePersistTask: Task<Void, Never>?

    private func schedulePersistForTitleChurn() {
        guard titlePersistTask == nil else { return }
        titlePersistTask = Task { [weak self] in
            if let delay = self?.titlePersistDelay, delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard let self, !Task.isCancelled, !self.isQuitting else { return }
            self.titlePersistTask = nil
            self.persist()
        }
    }

    func persist() {
        // The same single save as ever; whether it was written is kept, so
        // a hand-over waiting on it never needs a save of its own. The visit
        // trail rides in the same transaction, every time (it is one small
        // row): each saved tab set carries its own trail, even when another
        // Temple process saved in between, and a failed save retries both.
        if persistence.saveAcknowledged(restorableTabs(),
                                        trail: VisitTrailCodec.deduplicated(visitTrailToSave())) {
            acknowledgedSaves += 1
            remoteTabs.tabSetSaved()
        }
    }

    /// How many saves of the tab set were acknowledged as written.
    private(set) var acknowledgedSaves = 0

    private func restorableTabs() -> [PersistedTab] {
        let activeTab = self.activeTab
        var seen: [ProjectKey: Set<String>] = [:]
        var restorable = tabs
            .filter { $0.kind == .session && !$0.isProvisional }
            .compactMap { tab -> PersistedTab? in
                // Concurrent remote adoption can leave two live tabs for the
                // same saved key. Keep the first descriptor so the whole-set
                // transaction can still save, including unrelated local tabs.
                guard let sid = tab.sessionID,
                      seen[tab.projectKey, default: []].insert(sid).inserted else { return nil }
                return PersistedTab(sessionID: sid, host: tab.host, agent: tab.agent, projectPath: tab.projectPath,
                                    title: tab.title, isActive: activeTab?.sessionKey == tab.sessionKey
                                        && activeTab?.projectKey == tab.projectKey)
            }
        // The ACTIVE project's tabs go first (within-project order preserved):
        // restore() derives the launch-time active project from the first
        // saved tab, so this is what makes a relaunch come back showing the
        // project you were last working in.
        if let active = activeProjectKey {
            restorable = restorable.filter { $0.projectKey == active }
                + restorable.filter { $0.projectKey != active }
        }
        return restorable
    }

    /// Rebuild the per-project tab set + order as **inert chips** (no surface
    /// spawns until a chip is clicked). Call once at launch.
    /// A row's title, unless it names nothing for `agent` (judged by the
    /// tab's agent: a legacy row may not know its own).
    static func named(_ title: String?, agent: Agent, directory: String?) -> String? {
        guard let title, !agent.isPlaceholderTitle(title, directory: directory) else { return nil }
        return title
    }

    public func restore() {
        let saved = persistence.load()
        guard !saved.isEmpty else { return }
        // Copying a row into a chip writes nothing (ADR-029): no join and no
        // "opened" here. A chip joins, and records that it was opened, when
        // it spawns. Where the row lacks a fact (a legacy row has no
        // directory until a transcript or a spawn supplies one), the tab's
        // own persisted fact stands in; `activate` re-reads the row first.
        tabs = saved.map { p in
            let row = sessionRow(p.session)
            let agent = row?.agent ?? p.resolvedAgent
            let directory = row?.directory ?? p.projectPath
            return SessionTab(kind: .session, sessionID: p.sessionID, agent: agent,
                              projectPath: directory,
                              title: row.flatMap { $0.state.customName ?? Self.named($0.state.title, agent: agent, directory: directory) } ?? p.title,
                              isResume: true, host: p.host)
        }
        // The order ⌘P walked at quit, for the projects that came back. One
        // whose tabs did not is dropped, as closing its last tab would have.
        let restored = Set(openProjectKeys)
        projectMRU = persistence.loadProjectRecency().filter(restored.contains)
        // The visit trail as it was at quit: closing a tab walks back the
        // way it would have before the quit, ⌃⇥ and ⌘K list tabs in that
        // order, and each project opens on the tab you left it on. A chip
        // whose row is archived is no one's way back: activating it is what
        // brings an archived row back.
        // A visit names a tab as it was saved, and a chip can come back
        // under the folder its row states instead: match the saved descriptor.
        let savedTrail = persistence.loadVisitTrail()
        let trail: [SessionTab.ID] = savedTrail.compactMap { visit in
            guard let index = saved.firstIndex(where: { $0.projectKey == visit.project && $0.sessionID == visit.sessionID }),
                  reachableAutomatically(tabs[index]) else { return nil }
            return tabs[index].id
        }
        for id in trail {
            if let tab = tabs.first(where: { $0.id == id }) { lastActiveTabByProject[tab.projectKey] = id }
        }
        activationHistory = Array(trail.suffix(50))
        // Restore active project context without spawning anything.
        activeProjectKey = tabs.first?.projectKey
        // Every other chip stays inert until clicked (lazy restore). The one the
        // user was looking at when they quit is the exception: reopening to the
        // launcher after a quit reads as "Temple lost my session", so that one
        // tab is activated — which resumes exactly one agent, not the whole set.
        guard let activeIndex = saved.firstIndex(where: \.isActive) else {
            activeTabID = nil
            return
        }
        let active = tabs[activeIndex]
        // A saved tab whose row or project is archived restores as an inert
        // chip, the active one included: activating it would open it, and an
        // open is what brings an archived row or project back. (A tab linked
        // to an archived Codex row keeps the archive, ADR-036; its chip waits
        // for a click.)
        if !reachableAutomatically(active) {
            activeTabID = nil
            return
        }
        // What is on screen is what was saved: nothing to write back.
        activate(active, saving: false)
        if !active.hasSurface, active.launchPreparationError == Self.unknownDirectoryMessage {
            pendingRestoreActivation = active.id
        }
    }
}

// MARK: - TerminalSurfaceDelegate

extension OpenSessionsModel: TerminalSurfaceDelegate {
    public func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState) {
        guard let tab = tab(for: surface) else { return }
        // Quitting drains every agent, so every surface reports .exited on the way
        // out. Those exits are the app closing, NOT the agents finishing — acting
        // on them would close every tab and persist an empty set, and ⌘Q would
        // quietly erase the session list it is supposed to be saving.
        if isQuitting { return }
        switch state {
        case .running(let pid):
            tab.activity = .running
            if let key = tab.sessionKey { registry.register(pid: pid, session: key) }
        case .exited(let status):
            if tab.remote != nil {
                remoteTabs.handleExit(tab, surface: surface, status: status)
                return
            }
            if let key = tab.sessionKey, !unusedThisRun(tab) { touchHandler?(key, nil) }
            // Whatever the launch reported is read now, before deciding: a
            // launcher failure written just before the exit is not missed.
            tab.launchResult?.finish()
            // Its process is gone: nothing more to ask it (ADR-043).
            tab.processAdoption?.cancel(); tab.processAdoption = nil
            tab.launchResult = nil
            let userClosed = closingTabIDs.remove(tab.id) != nil
            // A restart: the same tab opens again (closing it meanwhile
            // closed it instead).
            if restartingTabIDs.remove(tab.id) != nil, !userClosed {
                relaunch(tab)
                return
            }
            // The launcher said the agent never ran: that is the failure to
            // show, however long the process lived, and the command was not
            // at fault.
            if !userClosed, tab.launchFailure != nil {
                tab.commandWasSuspect = false
                tab.activity = .exited(status: status)
                return
            }
            // Tab == process (ADR-010): a finished agent auto-closes its tab.
            // Exception: a process that dies within seconds of spawning (and
            // that the user did not close) almost certainly failed to launch
            // (bad binary path, invalid session id, missing cwd) — keep the
            // tab so the terminal's error output is readable instead of
            // flashing and vanishing.
            let age = tab.spawnedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if !userClosed, age < earlyExitGraceSeconds {
                // Freeze the verdict WITH the failure. The header shows the argv this
                // tab launched with, so it must be judged by what we knew then — not
                // by settings the user edits afterwards.
                tab.commandWasSuspect = launcherForHost(tab.host)?.availability(tab.agent) != .available
                // Resumes only: a NEW tab's freshly minted id is legitimately
                // absent from the index, and its early exit (auth, config)
                // has nothing to do with id rotation.
                diagnoseExit(tab)
                tab.activity = .exited(status: status)
            } else {
                autoClose(surface: surface)
            }
        case .notStarted:
            break
        }
    }

    /// Files dropped or pasted onto a terminal: this Mac's paths for a tab
    /// here, the host's after a copy for a tab on a host.
    public func surface(_ surface: TerminalSurface, pathsToType files: [URL]) async -> [String]? {
        guard !isQuitting, let tab = tab(for: surface) else { return nil }
        if tab.host.isLocal { return files.map(\.path) }
        return await remoteTabs.copyFiles(files, for: tab, surface: surface)
    }

    /// An image pasted or dropped couldn't be written to a file on this
    /// Mac: nothing was typed, and the tab says so until dismissed.
    public func surface(_ surface: TerminalSurface, couldNotSaveImage error: String) {
        guard !isQuitting, let tab = tab(for: surface) else { return }
        tab.fileCopyFailures.append(FileCopyStatus(names: [RemoteCopy.pastedImage], state: .imageNotSaved(error)))
    }

    /// A ⌘-clicked link: opened on this Mac, or the tab says why not
    /// (`TerminalLink` decides which).
    public func surface(_ surface: TerminalSurface, didClickLink link: String) {
        guard !isQuitting, let tab = tab(for: surface) else { return }
        tab.linkNote = nil
        let host = tab.host.isLocal ? nil : RemoteCopy.displayHost(tab.host.rawValue)
        let opener = linkOpener
        let open: @MainActor (URL) -> Void = { [weak tab] url in
            if !opener.open(url) { tab?.linkNote = LinkNote(.noApp(link)) }
        }
        switch TerminalLink.resolve(link, directory: tab.projectPath, host: host) {
        case .open(let url): open(url)
        case .reveal(let url): opener.reveal(url)
        case .ask(let url):
            guard let app = opener.appName(url) else { return tab.linkNote = LinkNote(.noApp(link)) }
            opener.ask(url, app, surface.view.window) { open(url) }
        case .refuse(let refusal): tab.linkNote = LinkNote(refusal)
        }
    }

    public func surface(_ surface: TerminalSurface, didUpdateTitle title: String) {
        guard !isQuitting, let tab = tab(for: surface) else { return }
        titleChanged(tab, raw: title, shown: true)
    }

    /// libghostty's pwd stand-in for a title (the program set an empty one,
    /// or reported a pwd before any). On this Mac it is a title like any
    /// other, shown and kept, exactly as before remote (it is the tab's own
    /// folder). On a host it is this Mac's home, never the agent's: a title
    /// change for every activity signal, but not shown on the tab or kept
    /// on the row.
    public func surface(_ surface: TerminalSurface, didUpdateStandInTitle title: String) {
        guard !isQuitting, let tab = tab(for: surface) else { return }
        titleChanged(tab, raw: title, shown: tab.host.isLocal)
    }

    private func titleChanged(_ tab: SessionTab, raw title: String, shown: Bool) {
        // A title from a tab on a host is tmux drawing: the connection is up,
        // the empty title tmux sends while the agent has set none included.
        if tab.remote != nil { remoteTabs.titleArrived(tab) }
        guard !title.isEmpty else { return }
        if (lastReportedTitle[tab.id] ?? tab.title) != title, let key = tab.sessionKey { touchHandler?(key, nil) }
        lastReportedTitle[tab.id] = title
        // A title that names nothing ("Claude Code" from a resumed Claude
        // that has not named its session) is still activity, but never
        // replaces the name the tab and its row already have.
        if shown, !tab.agent.isPlaceholderTitle(title, directory: tab.projectPath) {
            tab.title = title
            // Agents retitle themselves as the work moves on, and record that
            // title nowhere on disk — hand it up so the sidebar and ⌘K can keep it.
            if let key = tab.sessionKey { titleHandler?(key, title) }
        }
        // Item E: a live-updating title means the agent is working — keep the
        // settle heuristic from prematurely idling it.
        lastTitleChange[tab.id] = Date()
        // The same signal promotes a RESTING tab back to running. Return was
        // the only way back before, and plenty of resumptions never send one
        // through this surface: a permission prompt answered with a single
        // key or a mouse click, or the agent waking itself (scheduled tasks,
        // background notifications) — the dot sat gray through all of them.
        // Two deliberate exclusions: inside the ring grace the change is the
        // agent's own finishing retitle, not new work; and `.needsAttention`
        // stays sticky — it means "wants you", and a title twitch must not
        // clear a prompt you haven't seen.
        if tab.activity == .idle, !statusReportingTabs.contains(tab.id),
           Date().timeIntervalSince(lastRing[tab.id] ?? .distantPast) > ringGraceSeconds {
            tab.activity = .running
            activeSinceSpawn.insert(tab.id)
            unsettledReattach.remove(tab.id)
            scheduleSettle(for: tab)
        }
        schedulePersistForTitleChurn()
    }

    /// A bell / OSC notification means the agent stopped working — it finished or
    /// is awaiting input (Item E). If you're watching the tab it settles to
    /// idle; if it's in the background it raises attention.
    public func surfaceDidRing(_ surface: TerminalSurface) {
        raiseAttention(surface, title: "", body: "Terminal bell")
    }

    public func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String) {
        // Kept as the agent sent it, for the command line; a bell is not one.
        tab(for: surface)?.lastNotification = .init(title: title, body: body, at: now())
        raiseAttention(surface, title: title, body: body)
    }

    /// Anything delivered toward the agent's terminal: no early rest for it
    /// this spawn.
    public func surfaceDidReceiveInput(_ surface: TerminalSurface) {
        guard let tab = tab(for: surface) else { return }
        inputSinceSpawn.insert(tab.id)
        unsettledReattach.remove(tab.id)
    }

    /// ⌃Z: an agent that suspends itself is brought back, since a tab has no
    /// shell to type `fg` in (ADR-064). Looked at for a moment, not once: the
    /// agent takes some time to let go of the terminal, and a signal sent
    /// before it waits for one is lost. A tab on a host has no pid here; its
    /// tmux does the same (`TmuxChain`).
    public func surfaceDidReceiveSuspendKey(_ surface: TerminalSurface) {
        guard let tab = tab(for: surface), tab.host.isLocal, let pid = tab.agentPID else { return }
        let watched = suspendLooksLeft[pid] != nil
        suspendLooksLeft[pid] = 20
        guard !watched else { return }
        Task { @MainActor [weak self, weak tab] in
            defer { self?.suspendLooksLeft[pid] = nil }
            var signalled = false
            while let interval = self?.suspendCheckInterval {
                try? await Task.sleep(for: .seconds(interval))
                // The pid is the agent's only while this launch lives, and an
                // agent on its way out is left to go.
                guard let self, let tab, tab.agentPID == pid, tab.hasLiveProcess, !self.isQuitting,
                      !self.closingTabIDs.contains(tab.id), !self.restartingTabIDs.contains(tab.id),
                      let left = self.suspendLooksLeft[pid], left > 0 else { return }
                self.suspendLooksLeft[pid] = left - 1
                if self.resumeSuspendedHere(pid), !signalled {
                    signalled = true
                    TempleUILog.launch.notice("agent suspended itself; sent SIGCONT (pid \(pid, privacy: .public))")
                }
            }
        }
    }

    /// Adopt a new local Codex tab's id from the rollout begun around `startedAt`.
    private func reconcileCodex(_ tab: SessionTab, startedAt: Date = Date()) {
        reconciler.reconcile(host: tab.host, projectPath: tab.projectPath, startedAt: startedAt) { [weak self, weak tab] id, locator in
            guard let self, let tab else { return }
            self.adopt(sessionID: id, for: tab.id, locator: locator)
        }
    }

    /// Codex (0.179) writes its rollout at the first message, not at its
    /// launch, though the rollout says it began at the launch: a first
    /// message after the launch's adoption round (5 s) writes a file that
    /// round never saw. A tab still without its id asks again after its
    /// first Return, for the rollout begun at its launch, once the file can
    /// be there (`codexReturnRetries`) and the launch's round is over
    /// (`codexLaunchAdoptionWindow`). Measured 2026-12-17: no rollout nine
    /// seconds after a bare `codex`; one written 8 s after the launch said
    /// it began 0.2 s after it.

    /// The user submitted a prompt (Return) → the agent is now working (Item E).
    public func surfaceDidSubmitInput(_ surface: TerminalSurface) {
        guard !isQuitting, let tab = tab(for: surface), tab.kind == .session else { return }
        tab.inputSubmitted = true
        if tab.isProvisional, tab.agent == .codex, !(launcherForHost(tab.host) is RemoteSessionHost),
           tab.spawnedAt != nil, !codexSubmitAdoptions.insert(tab.id).inserted {
            // A round runs: it goes again once over, from this Return.
            codexReturnedDuringRound.insert(tab.id)
        } else if tab.isProvisional, tab.agent == .codex, !(launcherForHost(tab.host) is RemoteSessionHost),
           let spawned = tab.spawnedAt {
            // One round at a time; a Return after it (a first one may have
            // answered a dialog, not sent a message) starts another.
            let notBefore = spawned.addingTimeInterval(codexLaunchAdoptionWindow)
            let retries = codexReturnRetries
            let tabID = tab.id
            Task { @MainActor [weak self, weak tab] in
                defer { self?.codexSubmitAdoptions.remove(tabID) }
                var returned = Date()
                while true {
                    for after in retries {
                        let at = max(returned.addingTimeInterval(after), notBefore)
                        try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))
                        guard let self, let tab, tab.isProvisional, self.tabs.contains(where: { $0 === tab }),
                              tab.spawnedAt == spawned else { return }
                        // Another Codex launched in the folder close enough
                        // to be its rollout: not told apart by time; left
                        // for the person to link.
                        // (Two adoption windows of 5 s; the command line spaces
                        // its launches 11 s apart, outside it.)
                        let window: TimeInterval = 10
                        guard !self.tabs.contains(where: { other in
                            other !== tab && other.agent == .codex && other.projectKey == tab.projectKey
                                && (other.spawnedAt.map { abs($0.timeIntervalSince(spawned)) <= window } ?? false)
                        }) else { return }
                        self.reconcileCodex(tab, startedAt: spawned)
                    }
                    guard self?.codexReturnedDuringRound.remove(tabID) != nil else { return }
                    returned = Date()
                }
            }
        }
        if tab.remote != nil { remoteTabs.inputSubmitted(tab) }
        if let key = tab.sessionKey {
            touchHandler?(key, nil)
            workStartedHandler?(key)
        }
        activeSinceSpawn.insert(tab.id)
        unsettledReattach.remove(tab.id)
        // An agent that reports its own state says when it starts working.
        guard !statusReportingTabs.contains(tab.id) else { return }
        tab.activity = .running
        // Restart the settle clock so it can decay again once work finishes.
        lastTitleChange[tab.id] = Date()
        scheduleSettle(for: tab)
    }

    /// The agent reported its own state (OSC 7501). Its root record, the
    /// agent itself, decides the tab's activity from now until the next
    /// spawn; records beneath it (subagents) are not shown. Tabs on a host
    /// never get one: tmux drops the sequence, and they keep the inference.
    public func surface(_ surface: TerminalSurface, didReportProgramStatus report: ProgramStatusReport) {
        guard !isQuitting, let tab = tab(for: surface), tab.kind == .session, tab.remote == nil,
              report.isRoot else { return }
        // A report read from the pipe after the process exited speaks for a
        // process that is gone: it must not turn an exited tab green and
        // hide its launch-failure header.
        if case .exited = surface.processState { return }
        // A clear on its own says nothing about the agent's state; it takes
        // over from the guesses only with a report of one.
        guard report.state != .clear || statusReportingTabs.contains(tab.id) else { return }
        statusReportingTabs.insert(tab.id)
        cancelSettle(for: tab.id)
        let previous = tab.programStatus?.report.state
        let seen = seenReport[tab.id]
        // The same report again, with nothing in between, of one you saw.
        let seenRepeat = seen == report && previous == report.state
        tab.programStatus = report.state == .clear ? nil : .init(report: report, at: now())
        let onScreen = tab.id == activeTabID
        switch report.state {
        case .working:
            tab.activity = .running
            seenReport.removeValue(forKey: tab.id)
        case .blocked:
            // It can't go on without you, whichever tab you are on.
            tab.activity = .needsAttention
            if onScreen || seenRepeat { seenReport[tab.id] = report } else { seenReport.removeValue(forKey: tab.id) }
        case .done, .error:
            // Finished, or failed: attention unless you're watching or have
            // already seen this very report.
            if onScreen {
                tab.activity = .idle
                seenReport[tab.id] = report
            } else if !seenRepeat {
                tab.activity = .needsAttention
                seenReport.removeValue(forKey: tab.id)
            }
        case .idle, .clear:
            if onScreen || tab.activity == .running && previous != .working {
                tab.activity = .idle
            } else if previous == .working {
                // A turn that ended out of sight without saying done.
                tab.activity = .needsAttention
            } else if previous == .blocked && seen?.state == .blocked {
                // The prompt you saw is gone.
                tab.activity = .idle
            }
            // Otherwise attention stays until you look: its work is unseen.
        }
    }

    // Find in terminal: the surface counts, the tab's find model shows.
    public func surface(_ surface: TerminalSurface, didStartSearch needle: String?) {
        tab(for: surface)?.find.surfaceDidStart(needle: needle)
    }

    public func surfaceDidEndSearch(_ surface: TerminalSurface) {
        tab(for: surface)?.find.surfaceDidEnd()
    }

    public func surface(_ surface: TerminalSurface, didUpdateSearchTotal total: Int?) {
        tab(for: surface)?.find.surfaceDidUpdate(total: total)
    }

    public func surface(_ surface: TerminalSurface, didUpdateSearchSelected selected: Int?) {
        tab(for: surface)?.find.surfaceDidUpdate(selected: selected)
    }

    private func raiseAttention(_ surface: TerminalSurface, title: String, body: String) {
        guard let tab = tab(for: surface) else { return }
        // The signal fired → the agent is no longer working. Cancel any pending
        // settle; this decides the resting state directly.
        cancelSettle(for: tab.id)
        lastRing[tab.id] = Date()
        if statusReportingTabs.contains(tab.id) {
            // The agent's reports decide its activity; the notification it
            // asked for is still posted.
            if tab.id != activeTabID { attentionHandler?(tab, title, body) }
        } else if tab.id == activeTabID {
            // You're already looking at it — no attention, just at rest.
            tab.activity = .idle
        } else {
            tab.activity = .needsAttention
            attentionHandler?(tab, title, body)
        }
    }
}

/// A request to land the Settings page on one agent's section (or the top).
/// `serial` makes two requests for the same agent distinct, so a second click
/// on the same warning scrolls again.
public struct SettingsFocusRequest: Equatable, Sendable {
    public let agent: Agent?
    public let serial: Int
    /// The Hosts section instead (a tab on a host Temple doesn't have).
    public var hosts = false
}

// MARK: - The canonical folder a launch reported

extension OpenSessionsModel {
    /// A launch reported the folder it entered, as the host spells it
    /// (`pwd -P`; `~/project` becomes `/home/u/project`). One operation
    /// does all of it: the row (tab-sourced), the tab's folder and so its
    /// project, the active-project bookkeeping and recency, and the next
    /// save. Grouping keeps deriving from the row.
    public func applyLaunchDirectory(_ tab: SessionTab, canonical: String) {
        if let key = tab.sessionKey { launchDirectoryHandler?(key, canonical) }
        guard canonical != tab.projectPath else { return }
        let old = tab.projectKey
        // Views that group tabs by project (⌘P's tiles and their dots) read
        // membership from this model, which a tab's own change doesn't reach.
        objectWillChange.send()
        tab.setProjectPath(canonical)
        let new = tab.projectKey
        if activeTabID == tab.id || activeProjectKey == old && !tabs.contains(where: { $0.kind == .session && $0.projectKey == old }) {
            activeProjectKey = new
        }
        // The tab moved projects: each side's last tab is the most recent
        // one of its own you visited, not this tab by default — a late
        // report must not displace a tab you visited since.
        for key in [old, new] {
            if let last = lastVisitedTab(in: key) {
                lastActiveTabByProject[key] = last
            } else if let remembered = lastActiveTabByProject[key],
                      !tabs.contains(where: { $0.id == remembered && $0.projectKey == key }) {
                lastActiveTabByProject.removeValue(forKey: key)
            }
        }
        let oldStillOpen = tabs.contains { $0.kind == .session && $0.projectKey == old }
        if let index = projectMRU.firstIndex(of: old) {
            if oldStillOpen {
                if !projectMRU.contains(new) { projectMRU.insert(new, at: index) }
            } else if projectMRU.contains(new) {
                projectMRU.remove(at: index)
            } else {
                projectMRU[index] = new
            }
            persistence.saveProjectRecency(projectMRU)
        } else if activeTabID == tab.id {
            touchProject(new)
        }
        persist()
    }

    /// A pending Codex or Antigravity session on a host, restored from its
    /// run (it has no id, so no `open_tabs` row): an inert chip that
    /// attaches by its handle when activated, or asks about an ended one.
    @discardableResult
    func appendPendingChip(host: HostID, agent: Agent, handle: String, directory: String, ended: Bool,
                           typed: Bool = false) -> SessionTab {
        let tab = SessionTab(kind: .session, sessionID: nil, agent: agent, projectPath: directory,
                             title: agent.newSessionTitle, isProvisional: true, host: host)
        var state = RemoteTabState(phase: ended ? .endedPending : .disconnected)
        state.handle = handle
        tab.remote = state
        // What was typed before the relaunch is kept with the run.
        tab.inputSubmitted = typed
        if ended { tab.activity = .exited(status: 0) }
        tabs.append(tab)
        return tab
    }

    /// A Codex session whose id was claimed after its pending tab was saved
    /// (the quit froze the tab set first): a resume chip of that session.
    /// A tab of a session on a host opened by its id (Running sessions'
    /// Open, for a session with no row): it resumes, so it attaches.
    @discardableResult
    func appendSessionChip(host: HostID, sessionID: String, agent: Agent, directory: String) -> SessionTab {
        let tab = SessionTab(kind: .session, sessionID: sessionID, agent: agent, projectPath: directory,
                             title: agent.newSessionTitle, isResume: true, host: host)
        tabs.append(tab)
        return tab
    }

    @discardableResult
    func appendClaimedChip(host: HostID, sessionID: String, agent: Agent, directory: String) -> SessionTab {
        let tab = SessionTab(kind: .session, sessionID: sessionID, agent: agent, projectPath: directory,
                             title: agent.newSessionTitle, isResume: true, host: host)
        tabs.append(tab)
        return tab
    }

    /// A tab the user closed, for ⌘⇧T.
    func recordClosed(_ tab: SessionTab) {
        guard tab.kind == .session, let sessionID = tab.sessionID else { return }
        let key = SessionKey(id: sessionID, host: tab.host)
        if !closingTabIDs.contains(tab.id), tab.remote?.phase != .stopping { willCloseTabHandler?(key) }
        if !unusedThisRun(tab) { touchHandler?(key, nil) }
        closedTabs.append(ClosedTabRecord(host: tab.host, sessionID: sessionID, agent: tab.agent,
                                          projectPath: tab.projectPath, title: tab.title))
        if closedTabs.count > Self.closedTabLimit { closedTabs.removeFirst(closedTabs.count - Self.closedTabLimit) }
    }

    /// The quit's drain, planned from each tab: local agents get the
    /// graceful exit; a tab on a host has its client detached and its agent
    /// left running, working or idle (`RemoteTabController.quitPlan`).
    public func quitDrainPlan() -> (graceful: [TerminalSurface], detach: [TerminalSurface]) {
        remoteTabs.quitBegan()
        var graceful: [TerminalSurface] = [], detach: [TerminalSurface] = []
        for tab in tabs where tab.kind == .session {
            guard tab.remote != nil else {
                if let surface = tab.surface, tab.hasLiveProcess { graceful.append(surface) }
                continue
            }
            if let surface = remoteTabs.quitPlan(for: tab) { detach.append(surface) }
        }
        return (graceful, detach)
    }
}
