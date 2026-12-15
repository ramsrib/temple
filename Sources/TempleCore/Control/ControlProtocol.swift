import Foundation

/// The `temple` command line's requests to the running app (ADR-034). One
/// JSON object per connection each way, newline-terminated. Everything here
/// is a value: the app answers from its own state and acts through its own
/// actions, so nothing on the wire is trusted beyond naming what to act on.
public enum ControlProtocol {
    /// Bumped only for a change an older peer would misread. A newer request
    /// is refused rather than half understood. 2: a session is its id on a
    /// host (ADR-041): requests may name the host, and sessions say theirs.
    /// 3: a session's state could be `starting`, which a version-2 command
    /// cannot decode. 4: a session's state is a process fact only
    /// (`restored`, `running`, `exited`), so `idle`, `attention` and
    /// `starting` are gone; sessions can carry `exitStatus`,
    /// `lastMessageAt` and `lastNotification`.
    public static let version = 4
    /// The socket file's name in the state directory.
    public static let socketName = "control.sock"
    /// A request or a response larger than this is not one of ours.
    public static let maxMessageBytes = 1 << 20

    /// The answer when the command and the app speak different versions:
    /// neither side guesses at the other's shape. Each side passes its own
    /// version in its own role. A newer command usually means Temple was
    /// replaced on disk while the old copy kept running.
    static func mismatch(command: Int, temple: Int) -> ControlResponse {
        let advice = command > temple ? "Quit and reopen Temple (or update it)."
            : "Use the temple command that ships with this Temple."
        return .failure(.invalid, "This temple command speaks protocol \(command) and Temple speaks \(temple). \(advice)")
    }
}

/// The one field every request and response carries in every version.
struct ControlEnvelope: Decodable {
    let version: Int
}

public struct ControlRequest: Codable, Equatable, Sendable {
    public enum Command: String, Codable, Sendable {
        case projectsList = "projects.ls"
        case projectsGet = "projects.get"
        case sessionsList = "sessions.ls"
        case sessionsSearch = "sessions.search"
        case sessionsGet = "sessions.get"
        case sessionsNew = "sessions.new"
        case sessionsOpen = "sessions.open"
        case sessionsClose = "sessions.close"
        case sessionsContext = "sessions.context"
    }

    public var version: Int
    public var command: Command
    /// A session id (`get`, `open`, `close`).
    public var id: String?
    /// The host the id is on (`get`, `open`, `close`): a name from Settings,
    /// or nil or `""` for this Mac.
    public var host: String?
    /// A folder: the project to list or get, or where `new` starts.
    public var directory: String?
    public var cli: Agent?
    public var term: String?
    public var force: Bool?
    /// The most lines of the visible screen `sessions.context` returns, the
    /// newest kept. A line the terminal soft-wrapped counts once.
    public var maxLines: Int?

    public init(_ command: Command, id: String? = nil, host: String? = nil, directory: String? = nil, cli: Agent? = nil,
                term: String? = nil, force: Bool? = nil, maxLines: Int? = nil) {
        self.version = ControlProtocol.version
        self.command = command
        self.id = id
        self.host = host
        self.directory = directory
        self.cli = cli
        self.term = term
        self.force = force
        self.maxLines = maxLines
    }

    private enum CodingKeys: String, CodingKey {
        case version, command, id, host, directory, cli, term, force
        case maxLines = "max_lines"
    }
}

/// A session with a tab, as the app shows it now.
public struct ControlSession: Codable, Equatable, Sendable {
    /// What Temple knows of the tab's process, nothing read into it.
    public enum State: String, Codable, Sendable {
        /// The tab exists, and its process has not been launched.
        case restored
        /// Its process is alive.
        case running
        /// Its process has ended and the tab is still open.
        case exited
    }

    /// The agent's last desktop notification, as it sent it.
    public struct Notification: Codable, Equatable, Sendable {
        public var title: String
        public var body: String
        public var at: Date
        public init(title: String, body: String, at: Date) { self.title = title; self.body = body; self.at = at }
    }

    /// The agent's own report on its state (OSC 7501's root record), as it
    /// sent it. `message` and `title` are the agent's text, unread.
    public struct ProgramStatus: Codable, Equatable, Sendable {
        /// `idle`, `working`, `done`, `blocked` or `error`.
        public var state: String
        /// What a blocked agent needs: `permission`, `question` or `auth`.
        public var kind: String?
        public var progress: Int?
        public var app: String?
        public var title: String?
        public var message: String?
        public var at: Date
        public init(state: String, kind: String? = nil, progress: Int? = nil, app: String? = nil,
                    title: String? = nil, message: String? = nil, at: Date) {
            self.state = state; self.kind = kind; self.progress = progress; self.app = app
            self.title = title; self.message = message; self.at = at
        }
    }

    /// The CLI's own session id; nil while a new Codex session has none yet
    /// (it is pending until Codex writes its rollout).
    public var id: String?
    /// The host it runs on: its name, or `""` for this Mac.
    public var host: String
    public var cli: Agent
    public var project: String
    public var title: String
    public var state: State
    /// The status an exited process reported, when Temple has one.
    public var exitStatus: Int?
    /// The `timestamp` on the transcript's last message record, as written.
    public var lastMessageAt: String?
    /// The agent's last desktop notification since the tab launched.
    public var lastNotification: Notification?
    /// The agent's last report on its own state since the tab launched.
    public var programStatus: ProgramStatus?
    /// The tab on screen.
    public var focused: Bool
    /// The command that resumes it in a terminal (`get` and `open`).
    public var resumeCommand: [String]?
    public var transcript: String?

    public init(id: String?, host: String = "", cli: Agent, project: String, title: String, state: State, focused: Bool,
                resumeCommand: [String]? = nil, transcript: String? = nil, exitStatus: Int? = nil,
                lastMessageAt: String? = nil, lastNotification: Notification? = nil,
                programStatus: ProgramStatus? = nil) {
        self.id = id; self.host = host; self.cli = cli; self.project = project; self.title = title
        self.state = state; self.focused = focused
        self.resumeCommand = resumeCommand; self.transcript = transcript
        self.exitStatus = exitStatus; self.lastMessageAt = lastMessageAt; self.lastNotification = lastNotification
        self.programStatus = programStatus
    }

    /// The command line's `--json` derives its snake_case names from these
    /// (`Output.json`).
    private enum CodingKeys: String, CodingKey {
        case id, host, cli, project, title, state, focused, resumeCommand, transcript, exitStatus, lastMessageAt
        case lastNotification, programStatus
    }

    /// A pending session says `"id": null` rather than leaving the key out,
    /// so a script reading `id` sees that it has none yet.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(host, forKey: .host)
        try container.encode(cli, forKey: .cli)
        try container.encode(project, forKey: .project)
        try container.encode(title, forKey: .title)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(exitStatus, forKey: .exitStatus)
        try container.encode(focused, forKey: .focused)
        try container.encodeIfPresent(resumeCommand, forKey: .resumeCommand)
        try container.encodeIfPresent(transcript, forKey: .transcript)
        try container.encodeIfPresent(lastMessageAt, forKey: .lastMessageAt)
        try container.encodeIfPresent(lastNotification, forKey: .lastNotification)
        try container.encodeIfPresent(programStatus, forKey: .programStatus)
    }
}

/// A project with at least one tab.
public struct ControlProject: Codable, Equatable, Sendable {
    public var path: String
    public var name: String
    public var sessions: Int
    /// The project on screen.
    public var focused: Bool

    public init(path: String, name: String, sessions: Int, focused: Bool) {
        self.path = path; self.name = name; self.sessions = sessions; self.focused = focused
    }
}

public struct ControlError: Codable, Equatable, Sendable, Error {
    public enum Code: String, Codable, Sendable {
        /// No session or project by that name.
        case notFound
        /// More than one session answers to that id.
        case ambiguous
        /// It exists, and the app's own guard says no (a running agent, a
        /// session that cannot resume).
        case refused
        /// The request itself is malformed or from a newer protocol.
        case invalid
    }

    public var code: Code
    public var message: String

    public init(_ code: Code, _ message: String) {
        self.code = code
        self.message = message
    }
}

/// The active tab, as `sessions.context` returns it to a helper on this Mac
/// (abra's dictation repair): what its terminal shows, and the transcript
/// once it is verified. Local and host tabs alike (ADR-034, amended
/// 2026-12-14).
public struct ControlSessionContext: Codable, Equatable, Sendable {
    public struct Session: Codable, Equatable, Sendable {
        public var id: String?
        public var host: String
        public var cli: Agent
        public var project: String
        public var title: String
        public var state: ControlSession.State
        public var focused: Bool

        public init(id: String?, host: String, cli: Agent, project: String, title: String,
                    state: ControlSession.State, focused: Bool) {
            self.id = id; self.host = host; self.cli = cli; self.project = project
            self.title = title; self.state = state; self.focused = focused
        }

        public init(_ session: ControlSession) {
            self.init(id: session.id, host: session.host, cli: session.cli, project: session.project,
                      title: session.title, state: session.state, focused: session.focused)
        }

        private enum CodingKeys: String, CodingKey {
            case id, host, cli, project, title, state, focused
        }

        /// A pending session says `"id": null`, as `sessions get` does.
        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(host, forKey: .host)
            try container.encode(cli, forKey: .cli)
            try container.encode(project, forKey: .project)
            try container.encode(title, forKey: .title)
            try container.encode(state, forKey: .state)
            try container.encode(focused, forKey: .focused)
        }
    }

    public var session: Session
    public var screenLines: [String]
    public var transcript: String?

    public init(session: Session, screenLines: [String], transcript: String? = nil) {
        self.session = session
        self.screenLines = screenLines
        self.transcript = transcript
    }

    private enum CodingKeys: String, CodingKey {
        case session
        case screenLines = "screen_lines"
        case transcript
    }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    /// The protocol the answer is in; a client checks it before reading on.
    public var version: Int
    public var error: ControlError?
    public var sessions: [ControlSession]?
    public var projects: [ControlProject]?
    public var session: ControlSession?
    public var project: ControlProject?
    public var context: ControlSessionContext?

    public init(error: ControlError? = nil, sessions: [ControlSession]? = nil, projects: [ControlProject]? = nil,
                session: ControlSession? = nil, project: ControlProject? = nil,
                context: ControlSessionContext? = nil) {
        self.version = ControlProtocol.version
        self.error = error; self.sessions = sessions; self.projects = projects
        self.session = session; self.project = project; self.context = context
    }

    public static func failure(_ code: ControlError.Code, _ message: String) -> ControlResponse {
        ControlResponse(error: ControlError(code, message))
    }
}
