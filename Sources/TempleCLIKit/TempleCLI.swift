import Darwin
import Foundation
import TempleCore
import TempleUI

/// The `temple` command line (ADR-034). `projects` and `sessions` ask the
/// running app over its socket; `history` reads the agents' stores and
/// Temple's database itself, the way the History tab does, and works with
/// Temple closed.
public enum TempleCLI {
    public enum Exit: Int32 {
        case ok = 0
        case failure = 1
        case usage = 2
        /// `sessions wait` ran out of time.
        case timeout = 3
    }

    /// Where output goes; tests capture it.
    public struct Console {
        public var out: (String) -> Void
        public var err: (String) -> Void
        public init(out: @escaping (String) -> Void, err: @escaping (String) -> Void) {
            self.out = out; self.err = err
        }
        public static let standard = Console(
            out: { print($0) },
            err: { FileHandle.standardError.write(Data(($0 + "\n").utf8)) })
    }

    /// How the command line reaches the app; tests replace it.
    public struct Transport {
        public var send: (ControlRequest, TimeInterval) throws -> ControlResponse
        /// Starts Temple when it is not running, or says why it cannot.
        public var ensureRunning: () throws -> Void
        public init(send: @escaping (ControlRequest, TimeInterval) throws -> ControlResponse,
                    ensureRunning: @escaping () throws -> Void) {
            self.send = send; self.ensureRunning = ensureRunning
        }
        public static let socket = Transport(
            send: { try ControlClient.send($0, timeout: $1) },
            ensureRunning: { try AppLauncher.ensureRunning() })
    }

    /// History's rows; tests replace the read.
    public typealias HistoryRead = @MainActor () async throws -> HistoryReader.Result

    @MainActor
    public static func main(_ arguments: [String], console: Console = .standard, transport: Transport = .socket,
                            history: HistoryRead? = nil,
                            workingDirectory: String = FileManager.default.currentDirectoryPath) async -> Exit {
        switch ArgumentParser.parse(Array(arguments.dropFirst())) {
        case .help(let noun):
            console.out(ArgumentParser.helpText(noun))
            return .ok
        case .version:
            console.out(versionText(app: AppLauncher.enclosingApp()))
            return .ok
        case .skill:
            console.out(Skill.text)
            return .ok
        case .usageError(let message, let noun):
            console.err("temple: \(message)")
            console.err("Run `temple \(noun.map { "\($0.rawValue) " } ?? "")--help` for usage.")
            return .usage
        case .run(let invocation):
            let runner = Runner(invocation: invocation, console: console, transport: transport,
                                history: history ?? readHistory, workingDirectory: workingDirectory)
            do {
                return try await runner.run()
            } catch let error as CLIError {
                if invocation.json {
                    // A caller reading JSON reads refusals as JSON too.
                    console.out(Output.json(RefusalOutput(error: ControlError(error.code, error.message,
                                                                              reason: error.reason))))
                } else {
                    console.err("temple: \(error.message)")
                }
                return .failure
            } catch {
                console.err("temple: \(error)")
                return .failure
            }
        }
    }

    /// The version of the Temple.app this binary ships in, as its About box
    /// shows it. A binary outside an app (`swift run temple`) has none.
    static func versionText(app: URL?) -> String {
        let info = app.flatMap { NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) }
        guard let version = info?["CFBundleShortVersionString"] as? String else {
            return "temple (development build, not inside Temple.app)"
        }
        let build = (info?["CFBundleVersion"] as? String).map { " (\($0))" } ?? ""
        return "temple \(version)\(build)"
    }

    /// History as the tab reads it: this Mac's stores, Temple's members and
    /// archived projects from the database, read-only.
    @MainActor
    static func readHistory() async throws -> HistoryReader.Result {
        var members: [Session] = []
        var archived: Set<ProjectKey> = []
        if FileManager.default.fileExists(atPath: TempleDB.defaultPath().path) {
            let database: TempleDB
            do {
                database = try TempleDB(readOnlyPath: TempleDB.defaultPath())
            } catch TempleDBError.newerSchema {
                throw CLIError(TempleDBError.updateRequiredMessage)
            }
            members = try database.sessionStates().map { Session(state: $0) }
            archived = Set(try database.projectStates().filter(\.archived).map { ProjectKey(host: .local, path: $0.path) })
        }
        return await HistoryReader.read(hosts: HostRegistry(), members: members, archivedProjects: archived)
    }
}

struct CLIError: Error {
    let message: String
    var code: ControlError.Code = .refused
    var reason: ControlError.Reason?
    init(_ message: String) { self.message = message }
    init(_ error: ControlError) { message = error.message; code = error.code; reason = error.reason }
    init(_ message: String, reason: ControlError.Reason) { self.message = message; self.reason = reason }
}

/// A refusal as `--json` prints it.
struct RefusalOutput: Encodable {
    let error: ControlError
}

@MainActor
private struct Runner {
    let invocation: Invocation
    let console: TempleCLI.Console
    let transport: TempleCLI.Transport
    let history: TempleCLI.HistoryRead
    let workingDirectory: String

    func run() async throws -> TempleCLI.Exit {
        switch invocation.noun {
        case .projects, .sessions:
            if invocation.noun == .sessions, invocation.verb == .wait { return try runWait() }
            try runLive()
        case .history: try await runHistory()
        }
        return .ok
    }

    private func folder(_ path: String) -> String {
        ControlPaths.canonical(path, relativeTo: workingDirectory)
    }

    // MARK: Live: the running app

    private func runLive() throws {
        let request: ControlRequest
        var timeout: TimeInterval = 15
        var launches = false
        var acts = false
        switch (invocation.noun, invocation.verb) {
        case (.projects, .ls):
            request = ControlRequest(.projectsList)
        case (.projects, .get):
            request = ControlRequest(.projectsGet, directory: folder(invocation.argument!))
        case (.sessions, .ls):
            request = ControlRequest(.sessionsList, directory: invocation.project.map(folder), cli: invocation.cli)
        case (.sessions, .search):
            request = ControlRequest(.sessionsSearch, cli: invocation.cli, term: invocation.argument)
        case (.sessions, .get):
            request = ControlRequest(.sessionsGet, id: invocation.argument, host: invocation.host)
        case (.sessions, .new):
            let directory: String
            if let host = invocation.host, !HostID(cliValue: host).isLocal {
                // A folder on that machine, as it names it: nothing here can check it.
                guard let named = invocation.argument else {
                    throw CLIError("sessions new --host needs the folder on \(host)")
                }
                directory = named
            } else {
                directory = folder(invocation.argument ?? ".")
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                    throw CLIError("\(directory) is not a folder")
                }
            }
            var prompt = invocation.prompt
            if let path = invocation.promptFile { prompt = try readText(path, what: "the prompt") }
            request = ControlRequest(.sessionsNew, host: invocation.host, directory: directory, cli: invocation.cli,
                                     prompt: prompt, name: invocation.name,
                                     background: invocation.background ? true : nil)
            launches = true
        case (.sessions, .read):
            request = ControlRequest(.sessionsRead, id: invocation.argument, host: invocation.host,
                                     screen: invocation.screen ? true : nil, limit: invocation.limit)
            // A host's transcript is read over ssh, each try up to 20 s:
            // wait as long as Temple may take to answer, as an acting verb does.
            timeout = ControlServer.answerWindow
        case (.sessions, .send):
            let text: String
            if invocation.arguments.count == 2 {
                text = invocation.arguments[1]
            } else if let path = invocation.file {
                text = try readText(path, what: "the message")
            } else {
                text = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
            }
            request = ControlRequest(.sessionsSend, id: invocation.argument, host: invocation.host, text: text)
            acts = true
        case (.sessions, .open):
            request = ControlRequest(.sessionsOpen, id: invocation.argument, host: invocation.host,
                                     force: invocation.force ? true : nil)
            launches = true
        case (.sessions, .close):
            request = ControlRequest(.sessionsClose, id: invocation.argument, host: invocation.host, force: invocation.force)
            acts = true
        default:
            throw CLIError("\(invocation.noun.rawValue) has no verb \(invocation.verb.rawValue)")
        }
        // A request that acts waits as long as Temple may take to answer it
        // (ControlServer.answerWindow): giving up sooner would report a failure
        // for a session Temple goes on to start, and invite a duplicate. Opening
        // one Temple has never seen also reads the stores, which can be slow cold.
        // A Temple stalled past even that may still act, so its silence is
        // reported as unknown, never as nothing done.
        acts = acts || launches
        if acts { timeout = ControlServer.answerWindow }
        if launches { try transport.ensureRunning() }
        let response: ControlResponse
        do {
            response = try transport.send(request, timeout)
        } catch ControlClientError.notRunning {
            throw CLIError("Temple isn't running")
        } catch ControlClientError.mismatch(let message) {
            throw CLIError(message)
        } catch ControlClientError.transport(let message) {
            guard acts else { throw CLIError(message) }
            let check = invocation.verb == .send ? "temple sessions read --screen" : "temple sessions ls"
            throw CLIError("\(message); it may still have acted, check `\(check)`", reason: .outcomeUnknown)
        }
        if let error = response.error { throw CLIError(error) }
        print(response)
    }

    private func readText(_ path: String, what: String) throws -> String {
        let url = URL(fileURLWithPath: path, relativeTo: URL(fileURLWithPath: workingDirectory, isDirectory: true))
        guard let data = try? Data(contentsOf: url) else { throw CLIError("could not read \(what) from \(path)") }
        return String(decoding: data, as: UTF8.self)
    }

    /// `sessions wait`: rounds of at most `ControlServer.maxWait`, asked
    /// again until the caller's `--timeout` (none: as long as it takes).
    private func runWait() throws -> TempleCLI.Exit {
        let started = Date()
        while true {
            var round = ControlProtocol.maxWait
            if let timeout = invocation.timeout {
                round = min(round, max(timeout - Date().timeIntervalSince(started), 0))
            }
            let request = ControlRequest(.sessionsWait, host: invocation.host, ids: invocation.arguments, timeout: round)
            let response: ControlResponse
            do {
                response = try transport.send(request, round + 30)
            } catch ControlClientError.notRunning {
                throw CLIError("Temple isn't running")
            } catch ControlClientError.transport(let message), ControlClientError.mismatch(let message) {
                throw CLIError(message)
            }
            if let error = response.error { throw CLIError(error) }
            if response.reason == .timeout {
                let elapsed = Date().timeIntervalSince(started)
                if let timeout = invocation.timeout, elapsed >= timeout {
                    print(response)
                    return .timeout
                }
                continue
            }
            print(response)
            return .ok
        }
    }

    private func print(_ response: ControlResponse) {
        switch (invocation.noun, invocation.verb) {
        case (.projects, .ls):
            let projects = response.projects ?? []
            console.out(invocation.json ? Output.json(projects) : Output.projects(projects))
        case (.projects, .get):
            guard let project = response.project else { return }
            let sessions = response.sessions ?? []
            if invocation.json {
                console.out(Output.json(ProjectDetail(project: project, sessions: sessions)))
            } else {
                console.out(Output.fields([("name", project.name), ("path", project.path),
                                           ("sessions", "\(project.sessions)")]))
                if !sessions.isEmpty { console.out("\n" + Output.sessions(sessions)) }
            }
        case (.sessions, .ls), (.sessions, .search):
            let sessions = response.sessions ?? []
            console.out(invocation.json ? Output.json(sessions) : Output.sessions(sessions))
        case (.sessions, .wait):
            if invocation.json {
                console.out(Output.json(WaitOutput(reason: response.reason ?? .timeout, session: response.session,
                                                   sessions: response.sessions, messages: response.messages ?? [],
                                                   truncated: response.truncated)))
            } else {
                console.out(Output.waited(response))
            }
        case (.sessions, .read):
            guard let session = response.session else { return }
            if invocation.json {
                console.out(Output.json(ReadOutput(session: session, messages: response.messages ?? [],
                                                   truncated: response.truncated ?? false,
                                                   screenLines: response.screenLines)))
            } else {
                console.out(Output.read(response))
            }
        case (.sessions, .send):
            guard let session = response.session else { return }
            if invocation.json { console.out(Output.json(SendOutput(session: session, sent: response.sent ?? false))) }
            else { console.out("Sent to \(session.id ?? session.handle)") }
        default:
            guard let session = response.session else { return }
            if invocation.json { console.out(Output.json(session)) }
            else if invocation.verb == .get { console.out(Output.session(session)) }
            else if invocation.verb == .open { console.out(Output.opened(session)) }
            else if invocation.verb == .new {
                let handle = session.handle.isEmpty ? "" : ", handle \(session.handle)"
                console.out("Started \(session.id ?? "a pending \(session.cli.displayName) session") (\(session.title))"
                            + handle)
            } else {
                console.out("Closed \(session.id ?? "a pending \(session.cli.displayName) session") (\(session.title))")
            }
        }
    }

    private struct WaitOutput: Encodable {
        let reason: ControlResponse.WaitReason
        let session: ControlSession?
        let sessions: [ControlSession]?
        let messages: [ControlMessage]
        let truncated: Bool?
    }

    private struct ReadOutput: Encodable {
        let session: ControlSession
        let messages: [ControlMessage]
        let truncated: Bool
        let screenLines: [String]?
    }

    private struct SendOutput: Encodable {
        let session: ControlSession
        let sent: Bool
    }

    private struct ProjectDetail: Encodable {
        let project: ControlProject
        let sessions: [ControlSession]
    }

    // MARK: History: read here

    private func runHistory() async throws {
        let result = try await history()
        for failure in result.failures {
            console.err("temple: warning: \(failure.agent.displayName) sessions could not be read: \(failure.message)")
        }
        var rows = result.rows
        if let cli = invocation.cli { rows = rows.filter { $0.agent == cli } }
        switch invocation.verb {
        case .ls:
            if let project = invocation.project {
                let wanted = folder(project)
                rows = rows.filter { !$0.projectPath.isEmpty && ControlPaths.sameFolder($0.projectPath, wanted) }
            }
            let entries = rows.map { HistoryEntry($0) }
            console.out(invocation.json ? Output.json(entries) : Output.history(entries))
        case .search:
            let entries = rows.filter { $0.matches(search: invocation.argument!) }.map { HistoryEntry($0) }
            console.out(invocation.json ? Output.json(entries) : Output.history(entries))
        case .get:
            let id = invocation.argument!
            // A session is its id on a host (ADR-041): this Mac's unless
            // --host names another.
            let host = HostID(cliValue: invocation.host ?? "")
            let matches = rows.filter { $0.sessionID == id && $0.host == host }
            guard let row = matches.first else {
                throw CLIError("No session has the id \(id)\(host.isLocal ? "" : " on \(host.displayName)").")
            }
            guard matches.count == 1 else { throw CLIError("\(matches.count) sessions have the id \(id).") }
            let entry = HistoryEntry(row, detail: true)
            console.out(invocation.json ? Output.json(entry) : Output.historyEntry(entry))
        default:
            throw CLIError("history has no verb \(invocation.verb.rawValue)")
        }
    }
}
