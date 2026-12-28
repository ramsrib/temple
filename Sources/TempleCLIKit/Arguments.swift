import Foundation
import TempleCore

/// One parsed `temple` command (ADR-034): a noun, a verb, and the few flags
/// the verbs share. Parsing never touches the app or the disk.
public struct Invocation: Equatable, Sendable {
    public enum Noun: String, CaseIterable, Sendable { case projects, sessions, history }
    public enum Verb: String, Sendable { case ls, get, search, new, open, close, wait, read, send }

    public var noun: Noun
    public var verb: Verb
    /// The verb's one argument: an id, a folder or a search term.
    public var argument: String?
    /// `wait`: every id or handle; `send`: the id, then the message if given.
    public var arguments: [String] = []
    public var project: String?
    public var cli: Agent?
    /// The host an id is on (`--host`): a name from Settings, or `""` for
    /// this Mac. A session is its id on a host (ADR-041).
    public var host: String?
    public var force = false
    public var json = false
    /// `new`: the first message, given or read from a file.
    public var prompt: String?
    public var promptFile: String?
    /// `new`: the session's name.
    public var name: String?
    /// `new`: start it without bringing Temple forward.
    public var background = false
    /// `wait`: the most seconds to wait.
    public var timeout: Double?
    /// `read`: how many messages.
    public var limit: Int?
    /// `read`: also what the terminal shows.
    public var screen = false
    /// `send`: the message from a file.
    public var file: String?

    public init(noun: Noun, verb: Verb, argument: String? = nil, project: String? = nil, cli: Agent? = nil,
                host: String? = nil, force: Bool = false, json: Bool = false) {
        self.noun = noun; self.verb = verb; self.argument = argument; self.project = project
        self.cli = cli; self.host = host; self.force = force; self.json = json
    }

    /// What each noun answers to, and what its verb's argument is.
    static let verbs: [Noun: [(Verb, Argument)]] = [
        .projects: [(.ls, .none), (.get, .required("dir"))],
        .sessions: [(.ls, .none), (.search, .required("term")), (.get, .required("id")),
                    (.new, .optional("dir")), (.open, .required("id")), (.close, .required("id")),
                    (.wait, .many("id")), (.read, .required("id")), (.send, .idAndOptional("message"))],
        .history: [(.ls, .none), (.search, .required("term")), (.get, .required("id"))],
    ]

    enum Argument: Equatable {
        case none
        case required(String)
        case optional(String)
        /// One or more.
        case many(String)
        /// An id, then at most one more.
        case idAndOptional(String)
    }

    /// Which flags a verb takes; anything else is a usage error rather than
    /// silently ignored.
    static func flags(_ noun: Noun, _ verb: Verb) -> Set<String> {
        var flags: Set<String> = ["--json"]
        switch (noun, verb) {
        case (.sessions, .ls), (.history, .ls): flags.formUnion(["--project", "--cli"])
        case (.sessions, .search), (.history, .search): flags.insert("--cli")
        case (.sessions, .new):
            flags.formUnion(["--cli", "--host", "--prompt", "--prompt-file", "--name", "--background"])
        case (.sessions, .close), (.sessions, .open): flags.formUnion(["--force", "--host"])
        case (.sessions, .get), (.history, .get): flags.insert("--host")
        case (.sessions, .wait): flags.formUnion(["--host", "--timeout"])
        case (.sessions, .read): flags.formUnion(["--host", "--limit", "--screen"])
        case (.sessions, .send): flags.formUnion(["--host", "--file"])
        default: break
        }
        return flags
    }
}

public enum ParseResult: Equatable, Sendable {
    case run(Invocation)
    /// Help text for the whole command, or for one noun.
    case help(Invocation.Noun?)
    /// `temple --version` or `temple version`.
    case version
    /// `temple skill` or `temple --skill`: `Skill.text`.
    case skill
    case usageError(String, Invocation.Noun?)
}

public enum ArgumentParser {
    public static func parse(_ arguments: [String]) -> ParseResult {
        var words: [String] = []
        var project: String?
        var cli: Agent?
        var host: String?
        var force = false
        var json = false
        var background = false
        var screen = false
        var values: [String: String] = [:]
        var seenFlags: [String] = []
        var wantsHelp = false
        var wantsVersion = false
        var wantsSkill = false
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            index += 1
            switch word {
            case "-h", "--help":
                wantsHelp = true
            case "--version":
                wantsVersion = true
            case "--skill":
                wantsSkill = true
            case "--json":
                json = true; seenFlags.append(word)
            case "--force":
                force = true; seenFlags.append(word)
            case "--background":
                background = true; seenFlags.append(word)
            case "--screen":
                screen = true; seenFlags.append(word)
            case "--prompt", "--prompt-file", "--name", "--timeout", "--limit", "--file":
                guard index < arguments.count else { return .usageError("\(word) needs a value", noun(words)) }
                values[word] = arguments[index]
                index += 1
                seenFlags.append(word)
            case "--project", "--cli", "--host":
                guard index < arguments.count else { return .usageError("\(word) needs a value", noun(words)) }
                let value = arguments[index]
                index += 1
                seenFlags.append(word)
                if word == "--project" { project = value }
                else if word == "--host" { host = value }
                else {
                    guard let agent = Agent(rawValue: value.lowercased()) else {
                        let names = Agent.allCases.map(\.rawValue).joined(separator: ", ")
                        return .usageError("unknown CLI \"\(value)\" (one of: \(names))", noun(words))
                    }
                    cli = agent
                }
            case "--":
                words.append(contentsOf: arguments[index...])
                index = arguments.count
            default:
                if word.hasPrefix("-"), word.count > 1 { return .usageError("unknown flag \(word)", noun(words)) }
                words.append(word)
            }
        }
        if wantsVersion || words.first == "version" {
            guard words.count <= (wantsVersion ? 0 : 1), seenFlags.isEmpty else {
                return .usageError("version takes no arguments or flags", nil)
            }
            return wantsHelp ? .help(nil) : .version
        }
        if wantsSkill || words.first == "skill" {
            guard words.count <= (wantsSkill ? 0 : 1), seenFlags.isEmpty else {
                return .usageError("skill takes no arguments or flags", nil)
            }
            return wantsHelp ? .help(nil) : .skill
        }
        guard let first = words.first else { return wantsHelp ? .help(nil) : .usageError("missing a command", nil) }
        guard let noun = Invocation.Noun(rawValue: first) else {
            return .usageError("unknown command \"\(first)\"", nil)
        }
        if wantsHelp { return .help(noun) }
        guard words.count > 1 else { return .usageError("\(noun.rawValue) needs a verb", noun) }
        let verbs = Invocation.verbs[noun] ?? []
        guard let verb = Invocation.Verb(rawValue: words[1]),
              let (_, argument) = verbs.first(where: { $0.0 == verb }) else {
            return .usageError("\(noun.rawValue) has no verb \"\(words[1])\"", noun)
        }
        let rest = Array(words.dropFirst(2))
        switch argument {
        case .none:
            guard rest.isEmpty else { return .usageError("\(noun.rawValue) \(verb.rawValue) takes no argument", noun) }
        case .required(let name):
            guard rest.count == 1 else {
                return .usageError("\(noun.rawValue) \(verb.rawValue) needs exactly one <\(name)>", noun)
            }
        case .optional(let name):
            guard rest.count <= 1 else {
                return .usageError("\(noun.rawValue) \(verb.rawValue) takes at most one <\(name)>", noun)
            }
        case .many(let name):
            guard !rest.isEmpty else {
                return .usageError("\(noun.rawValue) \(verb.rawValue) needs at least one <\(name)>", noun)
            }
        case .idAndOptional(let name):
            guard rest.count == 1 || rest.count == 2 else {
                return .usageError("\(noun.rawValue) \(verb.rawValue) needs an <id> and at most one <\(name)> "
                                   + "(quote a message of several words)", noun)
            }
        }
        let allowed = Invocation.flags(noun, verb)
        if let stray = seenFlags.first(where: { !allowed.contains($0) }) {
            return .usageError("\(noun.rawValue) \(verb.rawValue) does not take \(stray)", noun)
        }
        var invocation = Invocation(noun: noun, verb: verb, argument: rest.first, project: project, cli: cli,
                                    host: host, force: force, json: json)
        if verb == .wait || verb == .send { invocation.arguments = rest }
        invocation.background = background
        invocation.screen = screen
        invocation.prompt = values["--prompt"]
        invocation.promptFile = values["--prompt-file"]
        invocation.name = values["--name"]
        invocation.file = values["--file"]
        if invocation.prompt != nil, invocation.promptFile != nil {
            return .usageError("give --prompt or --prompt-file, not both", noun)
        }
        if let timeout = values["--timeout"] {
            guard let seconds = Double(timeout), seconds >= 0, seconds.isFinite else {
                return .usageError("--timeout needs a number of seconds", noun)
            }
            invocation.timeout = seconds
        }
        if let limit = values["--limit"] {
            guard let count = Int(limit), count > 0 else { return .usageError("--limit needs a positive number", noun) }
            invocation.limit = count
        }
        if verb == .send, rest.count == 2, invocation.file != nil {
            return .usageError("give the message or --file, not both", noun)
        }
        return .run(invocation)
    }

    private static func noun(_ words: [String]) -> Invocation.Noun? {
        words.first.flatMap(Invocation.Noun.init(rawValue:))
    }

    public static func helpText(_ noun: Invocation.Noun?) -> String {
        switch noun {
        case nil:
            return """
            Usage: temple <command> <verb> [arguments] [--json]

            Your open projects and sessions, and History for everything else.

            Commands:
              projects   Projects with an open tab
              sessions   Sessions with an open tab; start, open and close them
              history    Every session: open, closed, archived, never imported
              skill      Instructions for an AI agent on using this command
              version    The Temple version

            Run `temple <command> --help` for its verbs.
            """
        case .projects:
            return """
            Usage: temple projects <verb>

              ls                 Projects with an open tab (* marks the one on screen)
              get <dir>          One project and its open sessions

            Flags: --json
            """
        case .sessions:
            return """
            Usage: temple sessions <verb>

              ls                 Sessions with an open tab (* marks the one on screen)
              search <term>      Open sessions matching a term, best first
              get <id>           Show details for a session that has a tab
              new [dir]          Start a session in a folder (default: here)
              open <id>          Focus the tab, or resume the session in a new tab
              close <id>         Close a session's tab
              send <id> [message]
                                 Paste a message into the session's terminal
                                 and press Return, even while its agent works
                                 (refused while it asks you something); the
                                 message from --file, or standard input, when
                                 not given
              wait <id>...       Wait until the session has answered the last
                                 message sent with send or new --prompt (two
                                 sent in a row: the second); at once if it
                                 already has, or nothing was sent. With
                                 several, until the first one does: wait
                                 again with the others
              read <id>          The session's last messages, yours and its
                                 agent's

            Every <id> may also be the handle `new` printed (t-...). A handle
            names the tab as long as it is open, even before its agent has an
            id, and needs no --host; `get <handle>` shows the id once it has one.

            Flags:
              --project <dir>    ls: only this project
              --cli <name>       ls, search: only this CLI; new: start this CLI
                                 (claude, codex or antigravity; default: Temple's setting)
              --prompt <text>    new: the first message, run as the session starts
              --prompt-file <path>
                                 new: the first message, read from a file
              --name <name>      new: name the session
              --background       new: start it without switching to its tab or
                                 bringing Temple forward
              --file <path>      send: the message, read from a file
                                 (--file and --prompt-file are read on this Mac)
              --timeout <sec>    wait: give up after this many seconds, 0 to
                                 check once (default: as long as it takes)
              --limit <n>        read: how many messages, yours and its agent's
                                 (default 20)
              --screen           read: also what its terminal shows now
              --force            close: even while its agent is working;
                                 open: even if it is already running elsewhere
              --host <name>      the machine an <id> is on (default: this Mac);
                                 new: start it there, in that machine's folder
              --json             Machine-readable output. A refusal is JSON on
                                 standard output too: {"error": {"code",
                                 "message", "reason"}}; a usage error is text
                                 on standard error

            Exit status: 0 answered (for wait, any reason but timeout, even
            failed), 1 the command was refused or went wrong, 2 usage, 3 wait
            timed out.

            What wait reports (--json key in brackets):
              reason [reason]    stopped (the turn that answers the message
                                 ended), blocked (its agent asks for a
                                 permission, an answer or a sign-in), failed
                                 (it reported an error after the message),
                                 exited, closed, or timeout. blocked and failed
                                 are seen on this Mac only: on a host, a
                                 question or an error is a wait that times out
                                 (read --screen shows it)
              session [session]  The session that ended the wait, with the
                                 fields get reports (on timeout, every
                                 session, under [sessions])
              messages [messages]
                                 What its agent replied to the message: role
                                 (assistant), text and when (at, ISO 8601);
                                 [] when nothing

            What get, ls and open report (--json key in brackets):
              title [title]      The session's name, as its tab shows it: the name
                                 you gave it, else the last title its agent set
              handle [handle]    Names the tab for as long as it is open
              state [state]      Whether the session's process has launched, is
                                 running or has exited: restored, running or
                                 exited
              activity [activity]
                                 What its agent is doing, by its own reports and
                                 its transcript: working, stopped, blocked or
                                 exited. Absent when not known.
              exit status [exit_status]
                                 The status its process exited with, when known
              last message [last_message_at]
                                 The time of the transcript's last message, as
                                 recorded
              notification [last_notification]
                                 The agent's last notification, as sent: title,
                                 body and when it came (at)
              agent report [program_status]
                                 What the agent last reported about its own work,
                                 as sent. State is idle (at rest), working (with
                                 optional progress), done (finished), blocked
                                 (needs you) or error (failed).
                                 When blocked, kind (permission, question, auth)
                                 says what it needs. Always includes when Temple
                                 received it (at); may also include app, title and
                                 message. Absent before the first report or after
                                 the agent clears it.
            """
        case .history:
            return """
            Usage: temple history <verb>

              ls                 Every session, newest first
              search <term>      Sessions matching a term (title, folder, message, id prefix)
              get <id>           One session, with its resume command

            Flags:
              --project <dir>    ls: only this project
              --cli <name>       ls, search: only this CLI (claude, codex or antigravity)
              --host <name>      get: a session on another machine (default: this Mac)
              --json             Machine-readable output

            `temple sessions open <id>` opens any session History lists.
            """
        }
    }
}
