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
    /// `lastMessageAt` and `lastNotification`. 5: the socket has a reader
    /// besides the command line (abra), so every key and value on the wire
    /// is snake_case (`exit_status`, `not_found`) and dates are ISO 8601,
    /// as `--json` prints them; `sessions.focused` (ADR-034, amended
    /// 2026-12-14). 6: agents use sessions through the command line
    /// (docs/designs/agent-sessions.md): `sessions.wait`, `sessions.read`
    /// and `sessions.send`; `new` takes a prompt, a name, `background` and a
    /// host; sessions carry a `handle` and an `activity`; refusals carry a
    /// `reason`.
    public static let version = 6
    /// Requests an older client may still send, answered as it expects:
    /// `sessions.focused` is unchanged since protocol 5 (abra 0.3.1 asks it;
    /// protocol 6 only added fields, which it ignores).
    static func accepts(_ envelope: ControlEnvelope) -> Bool {
        envelope.version == version || (envelope.version == 5 && envelope.command == "sessions.focused")
    }
    /// The longest one `sessions.wait` request waits: under the server's
    /// handler deadline, so a round always answers; the command line asks
    /// again until its own `--timeout`.
    public static let maxWait: Double = 120
    /// Every message on the socket, both ways, is written by this encoder
    /// and read by this decoder: the Swift names are camelCase, the wire's
    /// are snake_case, and this is the one place they are converted. No
    /// message is a dictionary keyed by data (a path, a host), which it
    /// would rewrite too.
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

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
    let command: String?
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
        /// The session whose terminal has the keyboard, for a helper on
        /// this Mac (abra); no `temple` verb.
        case sessionsFocused = "sessions.focused"
        /// Until the session stops after the last message sent to it.
        case sessionsWait = "sessions.wait"
        /// Its last messages, and with `screen` what its terminal shows.
        case sessionsRead = "sessions.read"
        /// Type a message into it and press Return.
        case sessionsSend = "sessions.send"
    }

    public var version: Int
    public var command: Command
    /// A session id, or a handle `new` returned (`get`, `open`, `close`,
    /// `read`, `send`).
    public var id: String?
    /// The sessions `wait` waits on: ids or handles.
    public var ids: [String]?
    /// The host the id is on (`get`, `open`, `close`): a name from Settings,
    /// or nil or `""` for this Mac.
    public var host: String?
    /// A folder: the project to list or get, or where `new` starts.
    public var directory: String?
    public var cli: Agent?
    public var term: String?
    public var force: Bool?
    /// `sessions.focused` and `sessions.read` also return the lines its
    /// terminal shows.
    public var screen: Bool?
    /// `new`: the first message, run as the agent's first turn.
    public var prompt: String?
    /// `new`: the session's name, as a person can give it.
    public var name: String?
    /// `new`: open the tab without bringing Temple forward.
    public var background: Bool?
    /// `wait`: the most seconds this request waits (the server's own bound,
    /// `ControlServer.maxWait`, applies).
    public var timeout: Double?
    /// `read`: how many messages, newest last.
    public var limit: Int?
    /// `send`: the message.
    public var text: String?

    public init(_ command: Command, id: String? = nil, host: String? = nil, directory: String? = nil, cli: Agent? = nil,
                term: String? = nil, force: Bool? = nil, screen: Bool? = nil, ids: [String]? = nil,
                prompt: String? = nil, name: String? = nil, background: Bool? = nil, timeout: Double? = nil,
                limit: Int? = nil, text: String? = nil) {
        self.version = ControlProtocol.version
        self.command = command
        self.id = id
        self.host = host
        self.directory = directory
        self.cli = cli
        self.term = term
        self.force = force
        self.screen = screen
        self.ids = ids
        self.prompt = prompt
        self.name = name
        self.background = background
        self.timeout = timeout
        self.limit = limit
        self.text = text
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

    /// What the agent is doing, by its own facts: its reports on this Mac
    /// (ADR-052), else its transcript. Absent when not known.
    public enum Activity: String, Codable, Sendable {
        /// A turn is running.
        case working
        /// No turn is running: it waits for a message.
        case stopped
        /// It asks for a permission, an answer or a sign-in (this Mac only).
        case blocked
        /// Its process has ended.
        case exited
    }

    /// The CLI's own session id; nil while a new Codex session has none yet
    /// (it is pending until Codex writes its rollout).
    public var id: String?
    /// Names this tab for as long as it is open, id or not: every verb that
    /// takes an id takes it too. Never a session id.
    public var handle: String
    public var activity: Activity?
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

    public init(id: String?, handle: String = "", host: String = "", cli: Agent, project: String, title: String,
                state: State, focused: Bool, activity: Activity? = nil,
                resumeCommand: [String]? = nil, transcript: String? = nil, exitStatus: Int? = nil,
                lastMessageAt: String? = nil, lastNotification: Notification? = nil,
                programStatus: ProgramStatus? = nil) {
        self.id = id; self.handle = handle; self.activity = activity
        self.host = host; self.cli = cli; self.project = project; self.title = title
        self.state = state; self.focused = focused
        self.resumeCommand = resumeCommand; self.transcript = transcript
        self.exitStatus = exitStatus; self.lastMessageAt = lastMessageAt; self.lastNotification = lastNotification
        self.programStatus = programStatus
    }

    /// The socket and the command line's `--json` derive their snake_case
    /// names from these (`ControlProtocol.encoder`, `Output.json`).
    private enum CodingKeys: String, CodingKey {
        case id, handle, host, cli, project, title, state, activity, focused, resumeCommand, transcript, exitStatus
        case lastMessageAt, lastNotification, programStatus
    }

    /// A pending session says `"id": null` rather than leaving the key out,
    /// so a script reading `id` sees that it has none yet.
    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(handle, forKey: .handle)
        try container.encode(host, forKey: .host)
        try container.encode(cli, forKey: .cli)
        try container.encode(project, forKey: .project)
        try container.encode(title, forKey: .title)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(activity, forKey: .activity)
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
        case notFound = "not_found"
        /// More than one session answers to that id.
        case ambiguous
        /// It exists, and the app's own guard says no (a running agent, a
        /// session that cannot resume).
        case refused
        /// The request itself is malformed or from a newer protocol.
        case invalid
    }

    /// Why an action was refused, for a caller to branch on; the message
    /// is for a person.
    public enum Reason: String, Codable, Sendable {
        /// Temple's own detection found no working CLI to launch.
        case notRunnable = "not_runnable"
        /// The agent asks for a permission, an answer or a sign-in: Return
        /// would answer it.
        case blocked
        /// Its process has ended.
        case exited
        /// A restored tab whose agent was never launched: `open` launches it.
        case notLaunched = "not_launched"
        /// A host tab whose connection is not up, or has shown no sign of the
        /// session yet.
        case notConnected = "not_connected"
        /// Text past what Temple types or passes on.
        case tooLong = "too_long"
        /// Temple is quitting.
        case quitting
        /// Temple may have acted, and its answer was lost.
        case outcomeUnknown = "outcome_unknown"
        /// `close`: its agent is working (`--force` closes it anyway).
        case working
        /// `open`: the session is running already, outside this Temple, or
        /// that couldn't be checked (`--force` opens it anyway).
        case alreadyRunning = "already_running"
        /// `open`: the host has not decided yet, and the tab is still opening
        /// in Temple.
        case opening
        /// The session's transcript exists but could not be read now, so
        /// what a message would answer could not be told apart: nothing was
        /// typed.
        case transcriptUnavailable = "transcript_unavailable"
    }

    public var code: Code
    public var reason: Reason?
    public var message: String

    public init(_ code: Code, _ message: String, reason: Reason? = nil) {
        self.code = code
        self.message = message
        self.reason = reason
    }
}

/// A message or reply from a session's transcript.
public struct ControlMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant }
    public var role: Role
    public var text: String
    public var at: Date?
    public init(role: Role, text: String, at: Date?) { self.role = role; self.text = text; self.at = at }
}

public struct ControlResponse: Codable, Equatable, Sendable {
    /// The protocol the answer is in; a client checks it before reading on.
    public var version: Int
    public var error: ControlError?
    public var sessions: [ControlSession]?
    public var projects: [ControlProject]?
    public var session: ControlSession?
    public var project: ControlProject?
    /// The non-blank lines the session's terminal shows, top to bottom
    /// (`sessions.focused` and `sessions.read` with `screen`).
    public var screenLines: [String]?
    /// Why `wait` returned.
    public var reason: WaitReason?
    /// `wait`: the replies after the message; `read`: the last messages.
    public var messages: [ControlMessage]?
    /// `read`: older messages were left out to keep the answer small.
    public var truncated: Bool?
    /// `send`: the text and Return were typed.
    public var sent: Bool?

    public enum WaitReason: String, Codable, Sendable {
        /// A turn ended after the message.
        case stopped
        /// It asks for a permission, an answer or a sign-in (this Mac only).
        case blocked
        /// Its agent reported an error after the message (this Mac only).
        case failed
        /// Its process ended.
        case exited
        /// Its tab was closed.
        case closed
        /// The wait's time ran out.
        case timeout
    }

    public init(error: ControlError? = nil, sessions: [ControlSession]? = nil, projects: [ControlProject]? = nil,
                session: ControlSession? = nil, project: ControlProject? = nil, screenLines: [String]? = nil,
                reason: WaitReason? = nil, messages: [ControlMessage]? = nil, truncated: Bool? = nil,
                sent: Bool? = nil) {
        self.version = ControlProtocol.version
        self.error = error; self.sessions = sessions; self.projects = projects
        self.session = session; self.project = project; self.screenLines = screenLines
        self.reason = reason; self.messages = messages; self.truncated = truncated; self.sent = sent
    }

    public static func failure(_ code: ControlError.Code, _ message: String,
                               reason: ControlError.Reason? = nil) -> ControlResponse {
        ControlResponse(error: ControlError(code, message, reason: reason))
    }
}
