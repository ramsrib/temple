import Foundation

/// The `temple` command line's requests to the running app (ADR-034). One
/// JSON object per connection each way, newline-terminated. Everything here
/// is a value: the app answers from its own state and acts through its own
/// actions, so nothing on the wire is trusted beyond naming what to act on.
public enum ControlProtocol {
    /// Bumped only for a change an older peer would misread. A newer request
    /// is refused rather than half understood. 2: a session is its id on a
    /// host (ADR-041): requests may name the host, and sessions say theirs.
    /// 3: a session's state can be `starting`, which a version-2 command
    /// cannot decode, and sessions carry `terminalTitle`, `lastActive` and
    /// `lastQuestion`.
    public static let version = 3
    /// The socket file's name in the state directory.
    public static let socketName = "control.sock"
    /// A request or a response larger than this is not one of ours.
    public static let maxMessageBytes = 1 << 20

    /// The answer when the command and the app speak different versions:
    /// neither side guesses at the other's shape. Each side passes its own
    /// version in its own role.
    static func mismatch(command: Int, temple: Int) -> ControlResponse {
        let advice = command > temple ? "Update Temple." : "Use the temple command that ships with this Temple."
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

    public init(_ command: Command, id: String? = nil, host: String? = nil, directory: String? = nil, cli: Agent? = nil,
                term: String? = nil, force: Bool? = nil) {
        self.version = ControlProtocol.version
        self.command = command
        self.id = id
        self.host = host
        self.directory = directory
        self.cli = cli
        self.term = term
        self.force = force
    }
}

/// A session with a tab, as the app shows it now.
public struct ControlSession: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable {
        case running, idle, attention, exited
        /// A tab restored at launch whose agent has not started yet.
        case restored
        /// Its agent was started and has been given nothing since: booting,
        /// or resumed and waiting, before Temple has settled it to idle.
        case starting
        /// A state this build does not know, from a newer Temple: one
        /// session's unknown state must not fail a whole reply.
        case unknown

        public init(from decoder: any Decoder) throws {
            self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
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
    public var terminalTitle: String?
    public var state: State
    public var lastActive: Date?
    public var lastQuestion: String?
    /// The tab on screen.
    public var focused: Bool
    /// The command that resumes it in a terminal (`get` and `open`).
    public var resumeCommand: [String]?
    public var transcript: String?

    public init(id: String?, host: String = "", cli: Agent, project: String, title: String, state: State, focused: Bool,
                resumeCommand: [String]? = nil, transcript: String? = nil, terminalTitle: String? = nil,
                lastActive: Date? = nil, lastQuestion: String? = nil) {
        self.id = id; self.host = host; self.cli = cli; self.project = project; self.title = title
        self.state = state; self.focused = focused
        self.resumeCommand = resumeCommand; self.transcript = transcript
        self.terminalTitle = terminalTitle; self.lastActive = lastActive; self.lastQuestion = lastQuestion
    }

    /// The socket's wire names, spelled out so that renaming a property
    /// never changes the protocol. The command line's `--json` derives its
    /// snake_case names from these (`Output.json`).
    private enum CodingKeys: String, CodingKey {
        case id = "id", host = "host", cli = "cli", project = "project", title = "title", state = "state"
        case focused = "focused", resumeCommand = "resumeCommand", transcript = "transcript"
        case terminalTitle = "terminalTitle", lastActive = "lastActive", lastQuestion = "lastQuestion"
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
        try container.encode(focused, forKey: .focused)
        try container.encodeIfPresent(resumeCommand, forKey: .resumeCommand)
        try container.encodeIfPresent(transcript, forKey: .transcript)
        try container.encodeIfPresent(terminalTitle, forKey: .terminalTitle)
        try container.encodeIfPresent(lastActive, forKey: .lastActive)
        try container.encodeIfPresent(lastQuestion, forKey: .lastQuestion)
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

public struct ControlResponse: Codable, Equatable, Sendable {
    /// The protocol the answer is in; a client checks it before reading on.
    public var version: Int
    public var error: ControlError?
    public var sessions: [ControlSession]?
    public var projects: [ControlProject]?
    public var session: ControlSession?
    public var project: ControlProject?

    public init(error: ControlError? = nil, sessions: [ControlSession]? = nil, projects: [ControlProject]? = nil,
                session: ControlSession? = nil, project: ControlProject? = nil) {
        self.version = ControlProtocol.version
        self.error = error; self.sessions = sessions; self.projects = projects
        self.session = session; self.project = project
    }

    public static func failure(_ code: ControlError.Code, _ message: String) -> ControlResponse {
        ControlResponse(error: ControlError(code, message))
    }
}
