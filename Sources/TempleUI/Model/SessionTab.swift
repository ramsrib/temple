import SwiftUI
import TempleCore
import TempleTerminalAPI

/// What a tab represents. Session tabs run an agent process (ADR-010); the
/// Settings, History and Board tabs are the deliberate project-agnostic, process-less
/// exceptions ("utility" tabs): singletons, never persisted, shown in every
/// project's strip.
public enum TabKind: Hashable {
    case session
    case settings
    case history
    /// Sessions as cards in columns the person arranges (ADR-071).
    case board

    /// The chip's fixed title and symbol for a utility tab; nil for sessions.
    var utilityTitle: String? {
        switch self {
        case .session: nil
        case .settings: "Settings"
        case .history: "History"
        case .board: "Board"
        }
    }

    var utilitySymbol: String? {
        switch self {
        case .session: nil
        case .settings: "gearshape"
        case .history: "clock.arrow.circlepath"
        case .board: "rectangle.split.3x1"
        }
    }
}

/// One open tab = one open terminal (UX "A tab is its agent process").
///
/// A tab may exist as an **inert chip** (lazy restore, U2): `surface == nil`
/// until the user clicks it, at which point `OpenSessionsModel` spawns the
/// surface. Codex tabs may be **provisional** (`sessionID == nil`) until the
/// reconciler adopts the real id (U4).
@MainActor
public final class SessionTab: ObservableObject, Identifiable {
    public let id = UUID()
    public let kind: TabKind

    /// The CLI session id. `nil` while a Codex session is provisional (U4).
    @Published public var sessionID: String? {
        didSet { if sessionID != oldValue { onSessionIDChanged?() } }
    }
    var onSessionIDChanged: (() -> Void)?
    @Published public private(set) var agent: Agent
    @Published public private(set) var host: HostID
    /// The session this tab runs: its id on the tab's host (ADR-041). The
    /// same id in a tab on another host is another session.
    public var sessionKey: SessionKey? { sessionID.map { SessionKey(id: $0, host: host) } }
    public var projectKey: ProjectKey { ProjectKey(host: host, path: projectPath) }
    /// Fixed by the session's `cwd`; drives per-project tab-bar scoping (U2).
    @Published public private(set) var projectPath: String
    @Published public var title: String
    @Published public var activity: ActivityState = .idle

    /// Was the *command* a suspect when this tab died? Frozen at the moment of
    /// death, because the tab shows the argv it launched with — and Settings can
    /// change afterwards. Judging a past failure by present settings makes an old
    /// tab's verdict flip when the user edits an unrelated field: fix your arguments
    /// and a bad-argv failure quietly loses its explanation; break them and a healthy
    /// failure suddenly gets blamed for something that hadn't happened yet.
    @Published public var commandWasSuspect = false
    /// A launcher can fail before there is a terminal to display its error.
    @Published public var launchPreparationError: String?
    /// Did this tab die resuming a session id that no transcript on disk
    /// carries? Claude rotates ids INSIDE a live process (/resume continues an
    /// older conversation under its own id; /clear starts a fresh one), so the
    /// id a tab booted with can end the day owning no conversation at all —
    /// and the resume that fails is Temple's, built from its persisted id.
    /// Frozen at death, same reasoning as `commandWasSuspect`.
    @Published public var resumeTargetMissing = false
    /// Was the row already confirmed transcript-less when this tab spawned?
    /// Then the failure is no mystery: the file is gone, and the header says
    /// so instead of offering /resume or /clear as the likely story. Frozen
    /// at spawn, like the verdicts above.
    @Published public var resumeTargetAbsentAtLaunch = false
    /// The header's line for a resume no transcript carries, split by what
    /// Temple knew before it launched.
    public var resumeTargetMissingMessage: String? {
        guard resumeTargetMissing else { return nil }
        if resumeTargetAbsentAtLaunch {
            return "No transcript on disk carries this session, so \(agent.displayName) has nothing to resume. "
                + "Archive it, or import a newer file from History."
        }
        return "No transcript on disk carries this ID. It was deleted or pruned, or the conversation continued "
            + "under a new ID after /resume or /clear — check the sidebar."
    }
    /// The header offers Archive: the row is provably transcript-less.
    public var offersArchiveForMissingTranscript: Bool {
        resumeTargetMissing && resumeTargetAbsentAtLaunch && sessionID != nil
    }
    @Published public var missingWorkingDirectory: String?
    public var missingWorkingDirectoryMessage: String? {
        missingWorkingDirectory.map { "The folder \($0) no longer exists." }
    }
    @Published public var isProvisional: Bool
    /// A tab on a host: its side of the run (nil for this Mac's tabs).
    @Published public var remote: RemoteTabState?
    /// Files dropped or pasted onto a tab on a host, being copied there
    /// before their paths are typed.
    @Published public var fileCopy: FileCopyStatus?
    /// Copies that failed, oldest first, each shown until the person
    /// dismisses it (a later drop or failure does not hide it). On any
    /// tab, an image that couldn't be saved to a file goes here too.
    @Published public var fileCopyFailures: [FileCopyStatus] = []
    /// Why the last link clicked in this tab didn't open, until dismissed
    /// or another link is clicked.
    @Published public var linkNote: LinkNote?
    /// The user has sent this tab's agent something (Return). A new tab
    /// closed before that started no conversation.
    var inputSubmitted = false
    /// A tab closed before anything was sent this run: a new session, or a
    /// chip restored from one (a relaunch between the ⌘T and the close, a
    /// resume that found no conversation). Whether its session ever started
    /// is the row's to say (`AppModel.unstartedHandler`), not the tab's.
    var startedNothing: Bool { kind == .session && !inputSubmitted && sessionID != nil }

    /// Names this tab on the command line for as long as it is open, id or
    /// not (docs/designs/agent-sessions.md). Never a session id.
    public var handle: String { "t-" + id.uuidString.lowercased() }
    /// `sessions new --prompt`: the agent's first message, on its command
    /// line at the spawn that creates the session, and never again.
    var launchPrompt: String?
    /// `sessions new --name`: the session's name, written once it has an id.
    var pendingName: String?
    /// What the command line knows of this tab's conversation.
    var conversation = ConversationTracking()

    struct ConversationTracking {
        /// Where the transcript ended when the first awaited message was
        /// sent to it (0: from its start, for a launch's first message, or
        /// a message sent before its transcript existed); nil when no
        /// message from the command line is awaited.
        var mark: Int64?
        /// How many messages were sent since the mark: the last of them is
        /// the awaited one, and a turn end before it answers none of them.
        var expecting = 0
        /// Where a read saw the awaited message, so a later read that
        /// begins after it still knows it came.
        var messageAt: Int64?
        /// When the awaited message was sent: an error the agent reports
        /// after it ended its turn.
        var sentAt: Date?
        /// What was sent last, to find its message by.
        var awaitedTexts: [String] = []
        /// A lookup found a transcript for the id it could not verify:
        /// there is one, unread, which is not the same as none.
        var locatedUnverified = false
        /// agy: a run was seen once the awaited message was.
        var sawRunning = false
        /// The transcript, verified for `verifiedID`.
        var locator: TranscriptLocator?
        var verifiedID: String?
        /// Whether the awaited message's turn has ended, as the last read
        /// found; nil before one.
        var stopped: Bool?
        /// Whether the agent was at rest at the transcript's last turn
        /// boundary, as the last read found, for `ls` (which reads nothing).
        var atRest: Bool?

        /// A message was sent (its Return pressed): `end` is where the
        /// transcript ended when the send began, or nil when it had none
        /// (then everything in it comes after). A message sent earlier that
        /// the transcript has not shown yet is still outstanding: the mark
        /// stays where it was taken, and this one is awaited after it.
        mutating func sent(at end: Int64?, text: String? = nil) {
            let outstanding = mark != nil && messageAt == nil && stopped != true
            if outstanding {
                expecting += 1
                awaitedTexts.append(text ?? "")
            } else {
                // A message a read saw after where this send's own read
                // ended (it pinned it meanwhile) is not this one.
                var start = end ?? 0
                if let seen = messageAt, seen >= start { start = seen + 1 }
                mark = start; expecting = 1; awaitedTexts = [text ?? ""]
            }
            messageAt = nil; sawRunning = false; stopped = false; sentAt = Date()
        }
    }

    /// The command the surface spawned; set at spawn, nil before (and for a
    /// utility tab).
    public private(set) var command: TerminalCommand?
    /// The agent's own argv for that spawn: what a failure header shows,
    /// never a launcher's wrapper around it.
    public private(set) var displayArgv: [String]?
    /// What the current launch reports (the folder it entered, or why it
    /// stopped before the agent ran). Owned by this tab: finished on exit,
    /// cancelled on close.
    var launchResult: LaunchResultChannel?
    /// The launcher said the agent never started, and why. Shown regardless
    /// of how long the process lived.
    @Published public var launchFailure: LaunchFailure?

    /// Live terminal; `nil` for an inert restored chip or a utility tab.
    @Published public private(set) var surface: TerminalSurface?

    /// Find-in-terminal (⌘F) state, kept with the tab so a search survives a
    /// tab switch. Wired to the surface on attach.
    public let find = TerminalFindModel()

    /// Retains the per-tab delegate so the surface's `weak delegate` stays alive.
    var coordinator: AnyObject?
    /// Optional join hint, consumed at spawn; it never supplies launch facts.
    var transcriptHint: TranscriptLocator?
    /// The agent's pid on this Mac, as its launch reported it (the launch
    /// shell `exec`s the agent, so its pid is the agent's). The surface
    /// can't say: libghostty owns the PTY and reports a placeholder. Nil
    /// until the launch reports it, and once the surface is let go.
    var agentPID: Int32?
    /// Another Temple's name and colour for this session, written by the
    /// launch's join only if that join makes the row (a peer row's Open).
    var carriedMarks: CarriedMarks?
    /// The session is running already, outside this Temple, or Temple
    /// couldn't check: nothing was started, and the tab asks (ADR-069).
    /// Opening the tab again looks again.
    struct AlreadyRunning: Equatable {
        /// `.running` or `.unknown`, never `.notSeen`.
        var check: RunningCheck
        /// What the open was for, kept for "Open anyway".
        var freshEnvironment = false
        var resumeUnconfirmed = false
    }
    @Published var alreadyRunning: AlreadyRunning?
    /// Said once in the launch header: the other Temple has a saved tab for
    /// this session too (a peer row's "In a tab on <host>").
    @Published public var peerTabNote: String?

    /// Was this tab spawned to RESUME an existing conversation (sidebar open,
    /// relaunch restore) rather than to start a fresh one? Only a resume can
    /// meaningfully fail with "that session id owns no transcript" — a new
    /// tab's freshly minted id is legitimately unknown to the index, and
    /// blaming its unrelated early exit on id rotation would mislead.
    /// Set again by a restart, once the person has sent something: the
    /// relaunch resumes what that started (Mentes 339281ee).
    public internal(set) var isResume: Bool

    public init(kind: TabKind,
                sessionID: String?,
                agent: Agent,
                projectPath: String,
                title: String,
                isProvisional: Bool = false,
                isResume: Bool = false,
                host: HostID = .local) {
        self.kind = kind
        self.sessionID = sessionID
        self.agent = agent
        self.host = host
        self.projectPath = projectPath
        self.title = title
        self.isProvisional = isProvisional
        self.isResume = isResume
    }

    /// What this spawn runs. Once a surface exists, its launch identity stays fixed.
    func setLaunch(_ launch: AgentLaunch) {
        command = launch.command
        displayArgv = launch.displayArgv
        processAdoption?.cancel(); processAdoption = nil
        launchResult?.cancel()
        launchResult = launch.result
        launchFailure = nil
    }

    func prepareResume(_ session: Session) {
        guard let agent = session.agent, let directory = session.directory else { return }
        prepareResume(session, agent: agent, directory: directory)
    }

    /// An inert resume chip takes the latest row before its first spawn:
    /// its own session's row, never another host's (ADR-041), so its host
    /// never changes.
    func prepareResume(_ session: Session, agent: Agent, directory: String) {
        guard surface == nil, isResume, session.host == host else { return }
        self.agent = agent
        self.projectPath = directory
        // A row title that names nothing ("Claude Code") never replaces the
        // name the tab was saved with.
        self.title = session.state.customName
            ?? OpenSessionsModel.named(session.state.title, agent: agent, directory: directory) ?? self.title
    }

    public var isUtility: Bool { kind != .session }
    public var hasSurface: Bool { surface != nil }
    /// A surface whose process is running now.
    public var hasLiveProcess: Bool {
        if case .running? = surface?.processState { return true }
        return false
    }

    /// The canonical folder a launch reported (`applyLaunchDirectory`).
    func setProjectPath(_ path: String) { projectPath = path }

    /// Lets go of a surface whose process has ended, so the tab can open
    /// again in place (a remote tab reconnecting, or resuming).
    func dropSurface() {
        guard let old = surface, !hasLiveProcess else { return }
        surface = nil
        spawnedAt = nil
        agentPID = nil
        find.surface = nil
        processAdoption?.cancel(); processAdoption = nil
        launchResult?.cancel()
        launchResult = nil
        launchFailure = nil
        old.release()
    }

    /// When the surface's process was spawned; drives the early-exit grace
    /// window (a process dying right after launch keeps its tab so the error
    /// output stays readable).
    public private(set) var spawnedAt: Date?

    struct LaunchObservation {
        let at: Date
        /// Set only when the launch reported the folder it entered.
        var directory: String?
    }
    /// Retained only after start succeeds; adoption can arrive much later.
    var launchObservation: LaunchObservation?
    /// A provisional Antigravity tab asking which conversation its process
    /// has loaded (ADR-043); cancelled with the launch it watches.
    var processAdoption: Task<Void, Never>?

    /// A desktop notification the agent posted (OSC 9/777), as it sent it.
    public struct AgentNotification: Equatable, Sendable {
        public let title: String
        public let body: String
        public let at: Date
    }
    /// The agent's last notification since this tab's process launched;
    /// held in memory only.
    public internal(set) var lastNotification: AgentNotification?

    /// The agent's own report on itself (OSC 7501's root record) since
    /// this tab's process launched, and when it came; held in memory only.
    /// Once there is one, it decides the tab's activity (ADR-052).
    public struct ProgramStatus: Equatable, Sendable {
        public let report: ProgramStatusReport
        public let at: Date
    }
    @Published public internal(set) var programStatus: ProgramStatus?

    func attach(surface: TerminalSurface, at: Date = Date()) {
        self.surface = surface
        self.spawnedAt = at
        lastNotification = nil
        programStatus = nil
        find.surface = surface
    }
}

/// Files from this Mac on their way to a tab's host (a drop, a ⌘V).
public struct FileCopyStatus: Equatable, Identifiable {
    public enum State: Equatable {
        case copying
        /// Nothing was typed; why, in the host's or ssh's words.
        case failed(String)
        /// An image with no file of its own couldn't be written to one on
        /// this Mac (any tab, local too): nothing was typed; the system's
        /// error.
        case imageNotSaved(String)
    }
    public let id = UUID()
    /// Copying: every file of the drop. Failed: the one that failed.
    public let names: [String]
    /// How many files the drop had.
    public let total: Int
    public var state: State

    public init(names: [String], total: Int? = nil, state: State) {
        self.names = names; self.total = total ?? names.count; self.state = state
    }
}

/// A launch that stopped before the agent ran, as its launcher reported it.
public struct LaunchFailure: Equatable, Sendable {
    public let category: LaunchFailureCategory
    public let message: String
}

extension SessionTab {
    /// Cut off from its host, where its agent may be working on: nothing here
    /// can say.
    var cutOffWhileRunning: Bool { !hasLiveProcess && remote?.mayBeRunning == true }
}
