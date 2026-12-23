import Foundation
import XCTest
import TempleCore
@testable import TempleRemoteHost

/// The launch wrapper, the pane, the record fetch and the queries, executed
/// under `/bin/sh` against a temp `HOME` (docs/designs/remote-ssh.md section
/// 11): first with a stub `tmux` that records its argv, then, where a real
/// tmux is installed, against a private server under the test's own
/// `TMUX_TMPDIR`, never the user's.
final class RemoteScriptsTests: XCTestCase {
    // MARK: A stand-in host

    /// A temp HOME, TMPDIR and TMUX_TMPDIR, and a `bin` on PATH.
    final class StandIn {
        let tree = TempTree("temple-scripts")
        var home: String { tree.path + "/home" }
        var bin: String { tree.path + "/bin" }
        var tmuxDir: String { tree.path + "/tmux" }
        var log: String { tree.path + "/tmux.log" }
        var extra: [String: String] = [:]

        init() {
            _ = tree.directory("home")
            _ = tree.directory("bin")
            _ = tree.directory("tmux")
        }

        var path: String { "\(bin):/usr/bin:/bin" }

        var environment: [String: String] {
            var environment = hostEnvironment(home: home, path: path,
                                              extra: ["TMUX_TMPDIR": tmuxDir, "STUB_LOG": log, "TERM": "xterm-256color"])
            environment.merge(extra) { $1 }
            return environment
        }

        var recordDirectory: String { home + "/.temple/launch" }

        /// The record directory as the launch makes it: private, this user's.
        func makeRecordDirectory() throws {
            try FileManager.default.createDirectory(atPath: recordDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            chmod(home + "/.temple", 0o700)
            chmod(recordDirectory, 0o700)
        }

        var exec: LocalShellExec { LocalShellExec(path: nil, environment: environment) }

        /// The stub: logs its argv (tab-separated, one call per line), runs
        /// the pane like a server would when asked, then fails as told.
        func installStub() {
            tree.write("bin/tmux", #"""
            #!/bin/sh
            { printf 'call'; for a in "$@"; do printf '\t%s' "$(printf '%s' "$a" | tr '\n' '\036')"; done; printf '\n'; } >> "$STUB_LOG"
            case " $* " in *" show-environment "*) [ -n "$STUB_GLOBAL_ENV" ] && printf '%s\n' "$STUB_GLOBAL_ENV"; exit 0 ;; esac
            rec=; pane=; prev=; ppath=$PATH; cfg=; cfgv=; cdx=; cdxv=
            for a in "$@"; do
              case $prev in -e) case $a in TEMPLE_RECORD=*) rec=${a#TEMPLE_RECORD=};; PATH=*) ppath=${a#PATH=};;
                TEMPLE_CFG=*) cfg=${a#TEMPLE_CFG=};; TEMPLE_CFG_VALUE=*) cfgv=${a#TEMPLE_CFG_VALUE=};;
                TEMPLE_CDX=*) cdx=${a#TEMPLE_CDX=};; TEMPLE_CDX_VALUE=*) cdxv=${a#TEMPLE_CDX_VALUE=};; esac;; esac
              prev=$a; pane=$a
            done
            case " $* " in *" new-session "*) [ -n "$STUB_RUN_PANE" ] && TEMPLE_RECORD=$rec TEMPLE_CFG=$cfg TEMPLE_CFG_VALUE=$cfgv TEMPLE_CDX=$cdx TEMPLE_CDX_VALUE=$cdxv TMUX="$STUB_SOCKET,4242,0" PATH=$ppath /bin/sh -c "$pane" ;; esac
            [ -n "$STUB_ERR" ] && printf '%s\n' "$STUB_ERR" >&2
            exit ${STUB_STATUS:-0}
            """#, executable: true)
        }

        func installRealTmux() throws {
            guard let tmux = installedTmux() else { throw XCTSkip("no tmux installed on this Mac") }
            try FileManager.default.createSymbolicLink(atPath: bin + "/tmux", withDestinationPath: tmux)
        }

        /// A launch script staged as Temple leaves it (`~/.temple/launch/
        /// <name>`, 0600; the directory made private only when missing, so a
        /// test's unsafe one stays unsafe), and the tab's short command
        /// that runs it. `LaunchStage.write` itself is tested on its own.
        func staged(_ script: String) -> String {
            let name = "st-" + RemoteQuoting.nonce()
            let directory = (environment["HOME"] ?? home) + "/.temple/launch"
            if !FileManager.default.fileExists(atPath: directory) {
                try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                chmod((environment["HOME"] ?? home) + "/.temple", 0o700)
            }
            let file = directory + "/" + name
            FileManager.default.createFile(atPath: file, contents: Data(script.utf8), attributes: [.posixPermissions: 0o600])
            return LaunchStage.command(stage: name)
        }

        /// Runs a remote command the way the host's login shell would.
        @discardableResult
        func runLaunch(_ command: String) throws -> (status: Int32, stderr: String) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.environment = environment
            let err = Pipe()
            process.standardError = err
            process.standardOutput = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }

        var calls: [[String]] {
            ((try? String(contentsOfFile: log, encoding: .utf8)) ?? "").split(separator: "\n").map {
                $0.split(separator: "\t", omittingEmptySubsequences: false).map {
                    String($0).replacingOccurrences(of: "\u{1e}", with: "\n")
                }
            }
        }

        func record(_ marker: String) -> String? { try? String(contentsOfFile: recordDirectory + "/" + marker, encoding: .utf8) }

        func tmuxFreeRun(_ executable: String, _ args: [String]) throws -> RemoteOutput {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = args
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return RemoteOutput(status: process.terminationStatus,
                                stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), stderr: "")
        }

        func tmux(_ args: [String]) throws -> RemoteOutput {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: bin + "/tmux")
            process.arguments = args
            process.environment = environment
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            try process.run()
            process.waitUntilExit()
            return RemoteOutput(status: process.terminationStatus,
                                stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                                stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
    }

    /// A tmux client on a pty, as the tab's ssh gives it one: `script`
    /// with a stdin that stays open (on EOF it would end the client).
    final class PTYClient {
        let process = Process()
        private let input = Pipe()
        init(_ command: String, environment: [String: String]) throws {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/script")
            process.arguments = ["-q", "/dev/null", "/bin/sh", "-c", command]
            process.environment = environment
            process.standardInput = input
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
        /// Bytes as the outer terminal would send them for keys pressed.
        func send(_ text: String) { input.fileHandleForWriting.write(Data(text.utf8)) }
        /// Temple's Detach: the local client goes; the agent stays.
        private var ended = false
        func end() {
            guard !ended else { return }
            ended = true
            // `script` can sit out a SIGTERM; a SIGKILL closes the pty all the
            // same, and the client on it is hung up. `isRunning` is polled:
            // `waitUntilExit` off the main thread can wait for a notification
            // that never comes.
            if process.isRunning { process.terminate() }
            var deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            deadline = Date().addingTimeInterval(2)
            while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            try? input.fileHandleForWriting.close()
        }
        deinit { end() }
    }

    private func plan(_ host: StandIn, handle: String = "h1", marker: String = "m1", directory: String? = nil,
                      argv: [String]? = nil, path: RemoteLaunchPlan.Path? = nil, socket: String? = nil) -> RemoteLaunchPlan {
        RemoteLaunchPlan(handle: handle, marker: marker, directory: directory ?? host.home,
                         agentArgv: argv ?? ["/bin/sh", "-c", "sleep 30"],
                         path: path ?? .resolved(host.path), socket: socket)
    }

    /// `realpath`: Foundation's symlink resolution turns /private/tmp into
    /// /tmp, which is not what `pwd -P` says.
    private func canonical(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func waitFor(_ timeout: TimeInterval = 5, _ condition: () throws -> Bool) rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return try condition()
    }

    // MARK: Staging (LaunchStage)

    /// The staging query takes the script on stdin, puts it in the private
    /// record directory whole (0600), never over an existing name, and
    /// refuses a short payload or an unsafe directory with nothing left
    /// behind.
    func testALaunchIsStagedWholeFromStdinOrRefused() async throws {
        let host = StandIn()
        let script = "echo staged\n# " + String(repeating: "é'\"$x\\", count: 4000) + "\n"
        let name = "r-abc.s-c" + RemoteQuoting.nonce()
        let staged = await LaunchStage.write(stage: name, script: script, using: host.exec)
        XCTAssertEqual(staged, .staged)
        let file = host.recordDirectory + "/" + name
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), script)
        let mode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int)
        XCTAssertEqual(mode & 0o777, 0o600)
        guard case .refused(let again) = await LaunchStage.write(stage: name, script: "other", using: host.exec) else {
            return XCTFail("never over an existing name")
        }
        XCTAssertTrue(again.contains("already exists"), again)
        XCTAssertEqual(try String(contentsOfFile: file, encoding: .utf8), script)
        // A payload cut short in transit is refused, and nothing is left.
        let short = try await host.exec.run(script: LaunchStage.writeScript, args: ["r-abc.s-cshort", "99999"],
                                            input: Data("partial".utf8), deadline: 5)
        XCTAssertTrue(short.stdout.contains("temple-stage-refused only 7 of 99999 bytes arrived"), short.stdout)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: host.recordDirectory).sorted(), [name])
        // A directory others can write to is no place for a launch.
        chmod(host.home + "/.temple", 0o777)
        defer { chmod(host.home + "/.temple", 0o700) }
        guard case .refused = await LaunchStage.write(stage: "r-abc.s-cunsafe", script: script, using: host.exec) else {
            return XCTFail("an unsafe directory refuses")
        }
    }

    /// The tab's command finds its staged launch, deletes it, and runs it;
    /// one that never comes is said in the tab, with nothing run.
    func testTheTabsCommandRunsItsStagedLaunchOnceOrSaysItIsMissing() async throws {
        let host = StandIn()
        let out = host.tree.path + "/ran"
        let name = "r-abc.s-c" + RemoteQuoting.nonce()
        _ = await LaunchStage.write(stage: name, script: "printf '%s' \"$0 ran\" > \(RemoteQuoting.quote(out))\n",
                                    using: host.exec)
        let run = try host.runLaunch(LaunchStage.command(stage: name, wait: 2))
        XCTAssertEqual(run.status, 0, run.stderr)
        XCTAssertEqual(try String(contentsOfFile: out, encoding: .utf8), "temple-launch ran")
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.recordDirectory + "/" + name), "read once, then gone")
        let missing = try host.runLaunch(LaunchStage.command(stage: "r-abc.s-cnever", wait: 1))
        XCTAssertEqual(missing.status, 125)
        XCTAssertTrue(missing.stderr.contains("Temple couldn't find a safely stored launch"), missing.stderr)
    }

    /// The executor checks the private chain and the file itself before it
    /// reads anything, and takes the file by renaming it inside the
    /// checked directory: each unsafe case is refused by the executor
    /// itself (status 125, said in the tab), and nothing runs. (A file or
    /// directory owned by another account needs a second account to set
    /// up; the same `-user` check covers it.)
    func testTheExecutorRefusesAnythingButAPrivateStagedFile() throws {
        enum Case: CaseIterable {
            case fine, fileWritableByOthers, fileNot0600, fileIsALink, fileIsADirectory
            case templeWritableByGroup, templeIsALink, launchNot0700, launchIsALink
        }
        for setup in Case.allCases {
            let host = StandIn()
            let ran = host.tree.path + "/ran"
            let script = "touch \(RemoteQuoting.quote(ran))\n"
            let temple = host.home + "/.temple", launch = temple + "/launch", name = "st-case"
            let elsewhere = host.tree.directory("elsewhere").path
            chmod(elsewhere, 0o700)
            switch setup {
            case .templeIsALink:
                try FileManager.default.createDirectory(atPath: elsewhere + "/launch", withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.createSymbolicLink(atPath: temple, withDestinationPath: elsewhere)
            case .launchIsALink:
                try FileManager.default.createDirectory(atPath: temple, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                try FileManager.default.createSymbolicLink(atPath: launch, withDestinationPath: elsewhere)
            default:
                try host.makeRecordDirectory()
            }
            let file = launch + "/" + name
            if setup == .fileIsALink {
                FileManager.default.createFile(atPath: elsewhere + "/real", contents: Data(script.utf8),
                                               attributes: [.posixPermissions: 0o600])
                try FileManager.default.createSymbolicLink(atPath: file, withDestinationPath: elsewhere + "/real")
            } else if setup == .fileIsADirectory {
                try FileManager.default.createDirectory(atPath: file, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } else {
                FileManager.default.createFile(atPath: file, contents: Data(script.utf8), attributes: [.posixPermissions: 0o600])
            }
            switch setup {
            case .fileWritableByOthers: chmod(file, 0o622)
            case .fileNot0600: chmod(file, 0o644)
            case .templeWritableByGroup: chmod(temple, 0o770)
            case .launchNot0700: chmod(launch, 0o755)
            default: break
            }
            let result = try host.runLaunch(LaunchStage.command(stage: name, wait: 1))
            if setup == .fine {
                XCTAssertEqual(result.status, 0, result.stderr)
                XCTAssertTrue(FileManager.default.fileExists(atPath: ran))
                XCTAssertFalse(FileManager.default.fileExists(atPath: file), "taken, then gone")
            } else {
                XCTAssertEqual(result.status, 125, "\(setup): \(result.stderr)")
                XCTAssertTrue(result.stderr.contains("Temple couldn't find a safely stored launch"), "\(setup)")
                XCTAssertFalse(FileManager.default.fileExists(atPath: ran), "\(setup): nothing ran")
                switch setup {
                case .fileWritableByOthers, .fileNot0600, .fileIsALink, .fileIsADirectory:
                    // Taken from a private directory, refused, and removed
                    // whole (a link without its target); nothing retained.
                    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: launch), [], "\(setup): nothing retained")
                    if setup == .fileIsALink {
                        XCTAssertTrue(FileManager.default.fileExists(atPath: elsewhere + "/real"), "the link's target is untouched")
                    }
                default:
                    // An unsafe directory is not acted in at all.
                    break
                }
            }
            chmod(temple, 0o700)
        }
    }

    /// What an executor killed midway left (`.run-*`, a file or a
    /// directory) goes with the launch's 24-hour sweep; a fresh one stays.
    func testTheSweepRemovesStaleTakes() throws {
        let host = StandIn()
        host.installStub()
        try host.makeRecordDirectory()
        let staleFile = host.recordDirectory + "/.run-r-a.s-cx-41", staleDirectory = host.recordDirectory + "/.run-r-b.s-cx-42"
        let fresh = host.recordDirectory + "/.run-r-c.s-cx-43"
        FileManager.default.createFile(atPath: staleFile, contents: Data("x".utf8))
        try FileManager.default.createDirectory(atPath: staleDirectory + "/inner", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: fresh, contents: Data("x".utf8))
        let old = Date().addingTimeInterval(-90_000)
        for path in [staleFile, staleDirectory, staleDirectory + "/inner"] {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: path)
        }
        try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleDirectory))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh))
    }

    /// Two Temple operations creating the record directory at once: the one
    /// whose mkdir loses (EEXIST) accepts what the other made, after the
    /// same checks; what the other made wrongly is still refused.
    func testAConcurrentColdMkdirIsAcceptedAfterTheSameChecks() async throws {
        for winnerMode in ["700", "755"] {
            let host = StandIn()
            // A mkdir that loses the race: the directory appears (as the
            // winner made it), and this one fails as EEXIST would.
            host.tree.write("bin/mkdir", "#!/bin/sh\nfor a in \"$@\"; do d=$a; done\n/bin/mkdir -m \(winnerMode) \"$d\"\n"
                            + "echo \"mkdir: $d: File exists\" >&2\nexit 1\n", executable: true)
            let outcome = await LaunchStage.write(stage: "r-abc.s-ccold", script: "true\n", using: host.exec)
            if winnerMode == "700" {
                XCTAssertEqual(outcome, .staged)
            } else {
                guard case .refused = outcome else { return XCTFail("a directory made 0755 is still refused: \(outcome)") }
            }
        }
        // And for real: several cold stagings at once, all in place.
        let host = StandIn()
        let names = (0..<8).map { "r-abc.s-cpar\($0)" }
        let outcomes = await withTaskGroup(of: LaunchStage.WriteResult.self) { group in
            for name in names { group.addTask { await LaunchStage.write(stage: name, script: "true\n", using: host.exec) } }
            var all: [LaunchStage.WriteResult] = []
            for await outcome in group { all.append(outcome) }
            return all
        }
        XCTAssertEqual(outcomes, Array(repeating: .staged, count: names.count))
    }

    /// Every interactive command Temple builds stays far below the sizes
    /// where macOS's ssh can't hand a session to its master (design note
    /// 21): a payload inlined into one again fails here.
    func testInteractiveCommandsStayShort() {
        let longest = LaunchStage.attachName(marker: "r-" + String(repeating: "f", count: 16),
                                             nonce: String(repeating: "f", count: 16))
        XCTAssertLessThanOrEqual(LaunchStage.command(stage: longest).utf8.count, LaunchStage.maximumCommandBytes)
        XCTAssertLessThanOrEqual(LaunchStage.maximumCommandBytes, 1024, "about 7 KiB left for the forwarded environment")
    }

    // MARK: The wrapper (stub tmux)

    func testCreationIsOneClientInvocationConfiguringThenCreating() throws {
        let host = StandIn()
        host.installStub()
        let keepAlive = TmuxKeepAlive()
        // The running server's global environment, as `show-environment -g`
        // prints it: a set name, a removed one, and a line of a multi-line
        // value that names nothing.
        host.extra = ["STUB_GLOBAL_ENV": "CLAUDE_CODE_OAUTH_TOKEN=sk-old\n-REMOVED\n not a name\nHOME=/h"]
        try host.runLaunch(host.staged(keepAlive.createScript(plan(host))))
        let calls = host.calls
        XCTAssertEqual(calls.count, 2, "one read of the global environment, then one command queue, one client")
        XCTAssertEqual(Array(calls[0].dropFirst()), ["-L", "temple", "show-environment", "-g"])
        let argv = Array(calls[1].dropFirst())
        XCTAssertEqual(Array(argv.prefix(5)), ["-L", "temple", "-f", "/dev/null", "start-server"])
        // Every configure command, in order, before new-session.
        let joined = argv.joined(separator: " ")
        var cursor = joined.startIndex
        for command in TmuxChain.configure {
            let words = command.words.replacingOccurrences(of: "'", with: "")
            let range = try XCTUnwrap(joined.range(of: words, range: cursor..<joined.endIndex), command.name)
            cursor = range.upperBound
        }
        let newSession = try XCTUnwrap(argv.firstIndex(of: "new-session"))
        XCTAssertGreaterThan(newSession, 5)
        // Every global name is unset in the same queue, after the
        // configuration and before the creation.
        let unsets = argv.indices.filter { argv[$0] == "set-environment" }.map { Array(argv[$0..<($0 + 5)]) }
        XCTAssertEqual(unsets, [["set-environment", "-g", "-u", "CLAUDE_CODE_OAUTH_TOKEN", ";"],
                                ["set-environment", "-g", "-u", "HOME", ";"]])
        XCTAssertTrue(argv.indices.filter { argv[$0] == "set-environment" }.allSatisfy { $0 < newSession })
        XCTAssertTrue(argv.contains("update-environment"))
        XCTAssertEqual(Array(argv[newSession...].prefix(9)),
                       ["new-session", "-s", "temple-h1", "-c", "/", "-e", "PATH=\(host.path)",
                        "-e", "TEMPLE_RECORD=\(host.recordDirectory)/m1"])
        XCTAssertFalse(argv.contains("-A"), "a duplicate is a loud failure, never an attach")
        XCTAssertTrue(argv.last?.hasPrefix("exec 'sh' '-c' ") == true, "\(argv.last ?? "")")
    }

    func testAttachUsesThePinnedSocketRunsNoPaneAndWritesNoRecord() throws {
        let host = StandIn()
        host.installStub()
        let keepAlive = TmuxKeepAlive()
        try host.runLaunch(host.staged(keepAlive.attachScript(plan(host, socket: "/tmp/tmux-1000/temple"))))
        try host.runLaunch(host.staged(keepAlive.attachScript(plan(host, socket: nil))))
        XCTAssertEqual(host.calls.map { Array($0.dropFirst()) }, [
            ["-S", "/tmp/tmux-1000/temple", "attach-session", "-t", "=temple-h1"],
            ["-L", "temple", "attach-session", "-t", "=temple-h1"],
        ])
        let records = (try? FileManager.default.contentsOfDirectory(atPath: host.recordDirectory)) ?? []
        XCTAssertEqual(records, [])
    }

    func testAFailedClientGoesToItsOwnRecordAndNeverOverwritesThePanesOK() throws {
        let host = StandIn()
        host.installStub()
        // The session and pane exist, then the client fails.
        host.extra = ["STUB_RUN_PANE": "1", "STUB_SOCKET": "/tmp/tmux-1000/temple", "STUB_STATUS": "1",
                      "STUB_ERR": "open terminal failed: missing or unsuitable terminal: xterm-ghostty"]
        let result = try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host, argv: ["/bin/sh", "-c", "exit 0"]))))
        XCTAssertEqual(result.status, 1)
        let pane = try XCTUnwrap(host.record("m1"))
        XCTAssertTrue(pane.hasPrefix("ok\n"), pane)
        let client = try XCTUnwrap(host.record("m1.client"))
        XCTAssertEqual(client, "failed\ttmux\t1\topen terminal failed: missing or unsuitable terminal: xterm-ghostty\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.recordDirectory + "/m1.err"))
        let collected = try LaunchRecords.parseFetch(Data("pane \(pane.utf8.count)\n\(pane)client \(client.utf8.count)\n\(client)end\n".utf8))
        guard case .ok = collected.pane else { return XCTFail("\(collected)") }
        XCTAssertEqual(collected.client, ClientFailure(status: 1, line: "open terminal failed: missing or unsuitable terminal: xterm-ghostty"))
    }

    func testWithoutAResolvedPathTheLaunchAsksTheLoginShell() throws {
        let host = StandIn()
        host.installStub()
        host.tree.write("bin/fakeshell", """
        #!/bin/sh
        while [ $# -gt 1 ]; do shift; done
        echo 'motd chatter'
        PATH=\(host.bin):/login/only/bin:/usr/bin:/bin; export PATH
        eval "$1"
        """, executable: true)
        host.extra = ["SHELL": host.bin + "/fakeshell"]
        try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host, path: .unresolved))))
        let argv = try XCTUnwrap(host.calls.last)
        XCTAssertTrue(argv.contains("PATH=\(host.bin):/login/only/bin:/usr/bin:/bin"), "\(argv)")
    }

    /// One budget for the whole resolution, enforced on the resolver's
    /// process group: a login shell that hangs is abandoned in about six
    /// seconds, and the launch falls back. (GNU `timeout`, which would move
    /// the shell into a group of its own, is not used; the Linux acceptance
    /// repeats this on both boxes.)
    func testAHangingLoginShellIsAbandonedWithinTheBudgetAndLeavesNothing() async throws {
        let host = StandIn()
        let mark = "61.\(Int.random(in: 1000...9999))"
        // A shell that ignores TERM and leaves a child of its own.
        host.tree.write("bin/hangshell", "#!/bin/sh\ntrap '' TERM\nsleep \(mark) &\nsleep \(mark)\n", executable: true)
        host.extra = ["SHELL": host.bin + "/hangshell"]
        let started = Date()
        let resolved = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertNil(resolved.path)
        XCTAssertLessThan(elapsed, 8.5, "bounded by the budget, not by the outer deadline alone")
        XCTAssertFalse(RemoteEnvironment.loginScript.contains("timeout"), "the group watchdog is the only bound")
        try await Task.sleep(for: .milliseconds(300))
        let left = try host.tmuxFreeRun("/usr/bin/pgrep", ["-f", "sleep \(mark)"])
        XCTAssertEqual(left.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "", "no login shell or descendant left")
    }

    /// One login query gives PATH and Claude's config root, framed so a
    /// newline or a relative value survives whole.
    func testTheLoginEnvironmentKeepsTheConfigRootExactly() async throws {
        let host = StandIn()
        host.tree.write("bin/cfgshell", "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\nPATH=/login/bin:/usr/bin:/bin; export PATH\n"
                        + "CLAUDE_CONFIG_DIR='rel dir\nwith newline'; export CLAUDE_CONFIG_DIR\neval \"$1\"\n", executable: true)
        host.extra = ["SHELL": host.bin + "/cfgshell"]
        let resolved = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        XCTAssertEqual(resolved.path, "/login/bin:/usr/bin:/bin")
        XCTAssertEqual(resolved.claudeConfig, .set("rel dir\nwith newline"))
        host.tree.write("bin/plainshell", "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\nunset CLAUDE_CONFIG_DIR\neval \"$1\"\n",
                        executable: true)
        host.extra = ["SHELL": host.bin + "/plainshell"]
        let plain = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        XCTAssertEqual(plain.claudeConfig, .unset)
    }

    /// The pane applies the launch's config root (so an older tmux server's
    /// value can't win) and records the root the agent has; told nothing,
    /// it refuses to start the agent, visibly, and records why.
    func testThePaneAppliesAndRecordsTheConfigRoot() throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        let seen = host.tree.path + "/seen"
        var environment = host.environment
        environment["CLAUDE_CONFIG_DIR"] = "/stale/server/value"
        XCTAssertEqual(try runPane(host, directory: host.home,
                                   argv: ["/bin/sh", "-c", "printf '%s' \"$CLAUDE_CONFIG_DIR\" > \"$0\"", seen],
                                   record: record, environment: environment, config: ("set", "/cfg/with\nnewline")), 0)
        XCTAssertEqual(try String(contentsOfFile: seen, encoding: .utf8), "/cfg/with\nnewline")
        guard case .ok(let evidence) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(evidence.claudeConfig, .set("/cfg/with\nnewline"))
        // Unset: the stale value is removed, and recorded as unset.
        XCTAssertEqual(try runPane(host, directory: host.home,
                                   argv: ["/bin/sh", "-c", "printf '%s' \"${CLAUDE_CONFIG_DIR-none}\" > \"$0\"", seen],
                                   record: record, environment: environment, config: ("unset", "")), 0)
        XCTAssertEqual(try String(contentsOfFile: seen, encoding: .utf8), "none")
        guard case .ok(let unset) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(unset.claudeConfig, .unset)
        // Told nothing (or nonsense): no agent, a record that says why, and
        // never the server's stale value.
        for config in [nil, ("maybe", "/x")] as [(state: String, value: String)?] {
            try? FileManager.default.removeItem(atPath: seen)
            XCTAssertNotEqual(try runPane(host, directory: host.home, argv: ["/bin/sh", "-c", "echo ran > \"$0\"", seen],
                                          record: record, environment: environment, config: config), 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: seen), "no agent ran")
            XCTAssertEqual(LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)),
                           .failedLaunch(PaneRecord.configRefusal))
        }
    }

    /// Codex's home the same way: applied over a stale server value,
    /// recorded as the agent has it, and a launch that says nothing starts
    /// no agent and records why.
    func testThePaneAppliesAndRecordsTheCodexHome() throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        let seen = host.tree.path + "/seen"
        var environment = host.environment
        environment["CODEX_HOME"] = "/stale/server/value"
        XCTAssertEqual(try runPane(host, directory: host.home,
                                   argv: ["/bin/sh", "-c", "printf '%s' \"$CODEX_HOME\" > \"$0\"", seen],
                                   record: record, environment: environment, codexHome: ("set", "rel home")), 0)
        XCTAssertEqual(try String(contentsOfFile: seen, encoding: .utf8), "rel home")
        guard case .ok(let evidence) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(evidence.codexHome, .set("rel home"))
        XCTAssertEqual(try runPane(host, directory: host.home,
                                   argv: ["/bin/sh", "-c", "printf '%s' \"${CODEX_HOME-none}\" > \"$0\"", seen],
                                   record: record, environment: environment), 0)
        XCTAssertEqual(try String(contentsOfFile: seen, encoding: .utf8), "none")
        guard case .ok(let unset) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(unset.codexHome, .unset)
        for home in [nil, ("maybe", "/x")] as [(state: String, value: String)?] {
            try? FileManager.default.removeItem(atPath: seen)
            XCTAssertNotEqual(try runPane(host, directory: host.home, argv: ["/bin/sh", "-c", "echo ran > \"$0\"", seen],
                                          record: record, environment: environment, codexHome: home), 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: seen), "no agent ran")
            XCTAssertEqual(LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)),
                           .failedLaunch(PaneRecord.codexHomeRefusal))
        }
    }

    /// The login query gives Codex's home beside Claude's root, set (even
    /// to the empty string) or unset; the launch resolver reads it the same
    /// way, and hands it to the pane explicitly.
    func testTheLoginEnvironmentKeepsTheCodexHomeExactly() async throws {
        let host = StandIn()
        host.tree.write("bin/cdxshell", "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\nPATH=/login/bin:/usr/bin:/bin; export PATH\n"
                        + "unset CLAUDE_CONFIG_DIR; CODEX_HOME='/codex\nhome'; export CODEX_HOME\neval \"$1\"\n", executable: true)
        host.extra = ["SHELL": host.bin + "/cdxshell"]
        let resolved = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        XCTAssertEqual(resolved.path, "/login/bin:/usr/bin:/bin")
        XCTAssertEqual(resolved.claudeConfig, .unset)
        XCTAssertEqual(resolved.codexHome, .set("/codex\nhome"))
        host.tree.write("bin/emptyshell", "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\n"
                        + "CLAUDE_CONFIG_DIR=; export CLAUDE_CONFIG_DIR; CODEX_HOME=; export CODEX_HOME\neval \"$1\"\n", executable: true)
        host.extra = ["SHELL": host.bin + "/emptyshell"]
        let empty = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        XCTAssertEqual(empty.claudeConfig, .set(""))
        XCTAssertEqual(empty.codexHome, .set(""))
        host.tree.write("bin/plainshell", "#!/bin/sh\nwhile [ $# -gt 1 ]; do shift; done\nunset CODEX_HOME CLAUDE_CONFIG_DIR\neval \"$1\"\n",
                        executable: true)
        host.extra = ["SHELL": host.bin + "/plainshell"]
        let plain = await RemoteEnvironment.resolve(using: LocalShellExec(path: nil, environment: host.environment))
        XCTAssertEqual(plain.codexHome, .unset)
        // The launch's own resolver (unresolved PATH) sets the same values.
        let probe = host.tree.write("probe.sh", RemoteEnvironment.resolverFunction + "\n"
            + #"e=$(temple_bounded m1) && temple_parse_env "$e" m1 && printf '%s|%s|%s|%s' "$TEMPLE_ENV_CFG" "$TEMPLE_ENV_CFG_VALUE" "$TEMPLE_ENV_CDX" "$TEMPLE_ENV_CDX_VALUE""#)
        for (shell, expected) in [("cdxshell", "unset||set|/codex\nhome"), ("emptyshell", "set||set|"), ("plainshell", "unset||unset|")] {
            host.extra = ["SHELL": host.bin + "/" + shell]
            let out = try await LocalShellExec(path: nil, environment: host.environment)
                .run(script: "sh \"$1\"", args: [probe.path], deadline: 10)
            XCTAssertEqual(out.stdout, expected, shell)
        }
    }

    /// The launch runs its resolver on the tab's pty, and an interactive
    /// login shell (zsh's `-i`) opens `/dev/tty` and makes its own group the
    /// terminal's foreground. The resolver gives it a session of its own,
    /// so the launch shell (and the tmux client it execs) stays in the
    /// foreground and still gets a resize's SIGWINCH. Before, on macOS,
    /// with no `setsid` command, the resolver's job-control fallback left
    /// the terminal to a dead group, and a remote tab never resized.
    /// An inherited `PERL5OPT` that would fail perl is set throughout.
    func testTheLaunchsResolverLeavesTheTerminalWithTheLaunch() throws {
        let host = StandIn()
        let zsh = "/bin/zsh"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: zsh), "needs zsh, a login shell that takes the tty")
        host.tree.write("bin/ttyshell", """
        #!/bin/sh
        while [ $# -gt 1 ]; do shift; done
        PATH="/login/bin:$PERL5LIB:$PERL5OPT:${PERLLIB-unset}:/usr/bin:/bin"; export PATH
        exec \(zsh) -f -i -c "$1"
        """, executable: true)
        // Perl's own startup settings, inherited, must not stop the
        // resolver, and the login shell still gets them as they were.
        host.extra = ["SHELL": host.bin + "/ttyshell", "PERL5OPT": "-T -Mno::such::module", "PERL5LIB": "/nonexistent"]
        let result = host.tree.path + "/foreground"
        let probe = host.tree.write("probe.sh", RemoteEnvironment.resolverFunction + "\n"
            + #"e=$(temple_bounded m1) && temple_parse_env "$e" m1 || TEMPLE_ENV_PATH=none"# + "\n"
            + #"printf '%s %s\n' "$(ps -o pgid= -p $$ | tr -d ' ')" "$(ps -o tpgid= -p $$ | tr -d ' ')" > "$1.tmp""# + "\n"
            + #"printf '%s\n' "$TEMPLE_ENV_PATH" >> "$1.tmp"; mv "$1.tmp" "$1""# + "\n")
        for shell in ["/bin/sh", "/bin/dash"] where FileManager.default.isExecutableFile(atPath: shell) {
            try? FileManager.default.removeItem(atPath: result)
            let client = try PTYClient("exec \(shell) '\(probe.path)' '\(result)'", environment: host.environment)
            defer { client.end() }
            XCTAssertTrue(waitFor(10) { FileManager.default.fileExists(atPath: result) }, shell)
            let lines = try String(contentsOfFile: result, encoding: .utf8).split(separator: "\n").map(String.init)
            XCTAssertEqual(lines.count, 2, "\(shell): \(lines)")
            let groups = lines.first?.split(separator: " ").map(String.init) ?? []
            XCTAssertEqual(groups.count, 2, "\(shell): \(lines)")
            XCTAssertEqual(groups.first, groups.last, "\(shell): the launch's group (first) is the terminal's foreground (second)")
            XCTAssertEqual(lines.last, "/login/bin:/nonexistent:-T -Mno::such::module:unset:/usr/bin:/bin",
                           "\(shell): the login shell answered, with its Perl settings as inherited")
        }
    }

    /// The pane's recorded root is decoded strictly: malformed hex, odd
    /// digits, signs, extra fields or invalid UTF-8 are no evidence (nil);
    /// a valid encoded empty value is `.set("")`.
    func testRecordedConfigIsDecodedStrictly() {
        func config(_ line: String) -> RemoteEnvironment.ClaudeConfig?? {
            guard case .ok(let evidence) = LaunchRecords.parsePane(
                "ok\nepoch\t1\npane\t2\t3\nserver\t4\t5\nsocket\t/s\n\(line)\ndir\t/d\n") else { return .none }
            return .some(evidence.claudeConfig)
        }
        XCTAssertEqual(config("cfg\tunset"), .some(.unset))
        XCTAssertEqual(config("cfg\tset\t2f78"), .some(.set("/x")))
        XCTAssertEqual(config("cfg\tset\t2F78"), .some(.set("/x")))
        XCTAssertEqual(config("cfg\tset\t"), .some(.set("")), "a valid, encoded empty value")
        for malformed in ["cfg\tset", "cfg\tset\t2f7", "cfg\tset\t+f", "cfg\tset\tzz", "cfg\tset\t2f\textra",
                          "cfg\tset\tff", "cfg\tset\tc328", "cfg\tmaybe", "cfg\tunset\tx", "cfg"] {
            XCTAssertEqual(config(malformed), .some(nil), malformed)
        }
    }

    func testStaleRecordsAreSweptByTheNextLaunch() throws {
        let host = StandIn()
        host.installStub()
        try host.makeRecordDirectory()
        let old = host.recordDirectory + "/old", fresh = host.recordDirectory + "/fresh"
        FileManager.default.createFile(atPath: old, contents: Data("ok\n".utf8))
        FileManager.default.createFile(atPath: fresh, contents: Data("ok\n".utf8))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-90_000)], ofItemAtPath: old)
        try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host))))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh))
    }

    func testTheRecordDirectoryIsPrivate() throws {
        let host = StandIn()
        host.installStub()
        try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host))))
        var info = stat()
        XCTAssertEqual(stat(host.recordDirectory, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o700)
    }

    func testARecordDirectoryThatIsALinkOrNotPrivateIsNeverUsed() async throws {
        for setup in ["link", "mode"] {
            let host = StandIn()
            host.installStub()
            let elsewhere = host.tree.directory("elsewhere")
            try FileManager.default.createDirectory(atPath: host.home + "/.temple", withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            if setup == "link" {
                try FileManager.default.createSymbolicLink(atPath: host.recordDirectory, withDestinationPath: elsewhere.path)
            } else {
                try FileManager.default.createDirectory(atPath: host.recordDirectory, withIntermediateDirectories: true)
                chmod(host.recordDirectory, 0o755)
            }
            // The launch script's own check, run directly (the executor
            // refuses such a directory before any script runs; tested apart).
            try host.runLaunch(RemoteQuoting.command(["sh", "-c", TmuxKeepAlive().createScript(plan(host)), "temple-launch"]))
            let argv = try XCTUnwrap(host.calls.last)
            XCTAssertTrue(argv.contains("TEMPLE_RECORD="), "\(setup): no record path is handed to the pane")
            do {
                _ = try await LaunchRecords.fetch(marker: "m1", using: host.exec)
                XCTFail("\(setup): a fetch refuses the directory")
            } catch LaunchRecords.FetchError.unsafeDirectory {}
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path), [], setup)
        }
    }

    // MARK: The pane

    /// `config`: the `-e TEMPLE_CFG` / `TEMPLE_CFG_VALUE` the launch hands
    /// the pane; nil hands it none.
    private func runPane(_ host: StandIn, directory: String, argv: [String], record: String,
                         tmux: String = "/tmp/tmux-1000/te,mp le,77,3", environment base: [String: String]? = nil,
                         config: (state: String, value: String)? = ("unset", ""),
                         codexHome: (state: String, value: String)? = ("unset", "")) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        // As tmux would run it: the server's /bin/sh -c '<pane command>'.
        process.arguments = ["-c", TmuxKeepAlive.paneCommand(directory: directory, agentArgv: argv)]
        var environment = base ?? host.environment
        environment["TEMPLE_RECORD"] = record
        if let config {
            environment["TEMPLE_CFG"] = config.state
            environment["TEMPLE_CFG_VALUE"] = config.value
        }
        if let codexHome {
            environment["TEMPLE_CDX"] = codexHome.state
            environment["TEMPLE_CDX_VALUE"] = codexHome.value
        }
        environment["TMUX"] = tmux
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    func testThePaneRecordsOKThenExecsTheAgentAsItsOwnPid() throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        let pidFile = host.tree.path + "/agent.pid"
        let status = try runPane(host, directory: host.home, argv: ["/bin/sh", "-c", "echo $$ > \"$1\"; echo \"$TEMPLE_RECORD\" > \"$1.env\"", "agent", pidFile], record: record)
        XCTAssertEqual(status, 0)
        let text = try String(contentsOfFile: record, encoding: .utf8)
        guard case .ok(let evidence) = LaunchRecords.parsePane(text) else { return XCTFail(text) }
        let agentPID = try String(contentsOfFile: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(String(evidence.panePID), agentPID, "the pane execs the agent")
        XCTAssertEqual(evidence.directory, canonical(host.home))
        // $TMUX parsed from the right: a socket path may hold commas.
        XCTAssertEqual(evidence.socketPath, "/tmp/tmux-1000/te,mp le")
        XCTAssertEqual(evidence.serverPID, 77)
        XCTAssertLessThan(abs(evidence.epoch - Int(Date().timeIntervalSince1970)), 60)
        XCTAssertNil(evidence.paneStart, "no /proc on this Mac")
        XCTAssertEqual(try String(contentsOfFile: pidFile + ".env", encoding: .utf8), "\n", "the agent never sees the record path")
        XCTAssertFalse(FileManager.default.fileExists(atPath: record + ".tmp"), "atomic: written beside, then moved")
    }

    /// `sessions new --prompt` on a host: the pane hands the file's text to
    /// the agent as its last argument, exactly (a leading dash, quotes, a
    /// trailing newline), in the agent's own form, and deletes the file.
    func testThePaneHandsTheAgentItsFirstMessageOnceAndDeletesIt() throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let out = host.tree.path + "/argv"
        let argv = ["/bin/sh", "-c", "for a in \"$@\"; do printf '%s|' \"$a\"; done > \"$0\"", out, "--flag"]
        for (style, expected) in [("dashdash", "--flag|--|-it's \"done\"\n|"),
                                  ("agy", "--flag|--prompt-interactive=-it's \"done\"\n|")] {
            let file = host.recordDirectory + "/m1.prompt"
            try Data("-it's \"done\"\n".utf8).write(to: URL(fileURLWithPath: file))
            var environment = host.environment
            environment["TEMPLE_PROMPT"] = file
            environment["TEMPLE_PROMPT_STYLE"] = style
            XCTAssertEqual(try runPane(host, directory: host.home, argv: argv, record: host.recordDirectory + "/rec",
                                       environment: environment), 0)
            XCTAssertEqual(try String(contentsOfFile: out, encoding: .utf8), expected, style)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file), "read once, then gone")
        }
        // No prompt: the argv is the agent's alone.
        XCTAssertEqual(try runPane(host, directory: host.home, argv: argv, record: host.recordDirectory + "/rec"), 0)
        XCTAssertEqual(try String(contentsOfFile: out, encoding: .utf8), "--flag|")
        // A prompt it can't read (the launch couldn't write it: `-`): the
        // launch fails and says so, never an agent with nothing to do.
        try FileManager.default.removeItem(atPath: out)
        var environment = host.environment
        environment["TEMPLE_PROMPT"] = "-"
        environment["TEMPLE_PROMPT_STYLE"] = "dashdash"
        let record = host.recordDirectory + "/rec"
        XCTAssertNotEqual(try runPane(host, directory: host.home, argv: argv, record: record, environment: environment), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: out), "the agent never ran")
        XCTAssertEqual(LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)),
                       .failedLaunch(PaneRecord.promptRefusal))
    }

    func testRealTmuxACreationCarriesItsFirstMessage() throws {
        let host = StandIn()
        try host.installRealTmux()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path + "/argv"
        var launch = plan(host, handle: "hp", marker: "mp",
                          argv: ["/bin/sh", "-c", "printf '%s|' \"$@\" > \"$0\"; sleep 30", out])
        let prompt = String(repeating: "long brief line\n", count: 600) + "-end"
        launch.prompt = RemoteLaunchPlan.Prompt(text: prompt, agent: .claude)
        let client = try launchClient(host, host.staged(TmuxKeepAlive().createScript(launch)))
        defer { client.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out) })
        XCTAssertTrue(try waitFor { (try? String(contentsOfFile: out, encoding: .utf8)) == "--|\(prompt)|" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.recordDirectory + "/mp.prompt"))
    }

    func testThePaneExpandsTildeItselfAndRecordsTheCanonicalFolder() throws {
        let host = StandIn()
        let real = host.tree.directory("real/it's a \"project\"")
        try FileManager.default.createSymbolicLink(atPath: host.home + "/link", withDestinationPath: real.path)
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        XCTAssertEqual(try runPane(host, directory: "~/link", argv: ["/usr/bin/true"], record: record), 0)
        guard case .ok(let evidence) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(evidence.directory, canonical(real.path))
        XCTAssertEqual(try runPane(host, directory: "~", argv: ["/usr/bin/true"], record: record), 0)
        guard case .ok(let home) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(home.directory, canonical(host.home))
    }

    func testAFolderWhoseNameEndsInANewlineKeepsIt() async throws {
        let host = StandIn()
        let odd = host.tree.directory("home/ends-in-newline\n")
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        XCTAssertEqual(try runPane(host, directory: odd.path, argv: ["/usr/bin/true"], record: record), 0)
        guard case .ok(let evidence) = LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(evidence.directory, canonical(odd.path))
        XCTAssertTrue(evidence.directory.hasSuffix("\n"))
        let checked = await FolderCheck.run(odd.path, using: host.exec)
        XCTAssertEqual(checked, .exists(resolved: canonical(odd.path)))
    }

    func testThePaneThatCannotEnterItsFolderRecordsFailedAndRunsNothing() throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let record = host.recordDirectory + "/rec"
        let ran = host.tree.path + "/ran"
        let status = try runPane(host, directory: host.home + "/gone", argv: ["/usr/bin/touch", ran], record: record)
        XCTAssertEqual(status, 1)
        XCTAssertEqual(LaunchRecords.parsePane(try String(contentsOfFile: record, encoding: .utf8)), .failedCD(status: 1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ran))
    }

    func testQuotingSurvivesTheWholeChain() throws {
        let host = StandIn()
        host.installStub()
        host.extra = ["STUB_RUN_PANE": "1", "STUB_SOCKET": "/tmp/s"]
        let odd = "it's \\ a 'quoted' \"dir\"\nwith a newline $(id) `id` ${HOME}"
        let folder = host.tree.directory("home/" + odd)
        let out = host.tree.path + "/argv"
        let args = ["/bin/sh", "-c", "for a in \"$@\"; do printf '%s|' \"$a\"; done > \"$0\"", out, "a'b", "c\\d", "$HOME", "e f"]
        try host.runLaunch(host.staged(TmuxKeepAlive().createScript(plan(host, directory: folder.path, argv: args))))
        XCTAssertEqual(try String(contentsOfFile: out, encoding: .utf8), "a'b|c\\d|$HOME|e f|")
        guard case .ok(let evidence)? = host.record("m1").map(LaunchRecords.parsePane) else { return XCTFail() }
        XCTAssertEqual(evidence.directory, canonical(folder.path))
    }

    // MARK: Records over the exec seam

    func testFetchRecoversByNameThenAcknowledgeDeletes() async throws {
        let host = StandIn()
        try host.makeRecordDirectory()
        let dir = "/srv/a folder\twith a tab"
        let ok = "ok\nepoch\t1700000000\npane\t4321\t998877\nserver\t4000\t12\nsocket\t/tmp/tmux-1000/temple\ndir\t\(dir)\n"
        try ok.write(toFile: host.recordDirectory + "/mk", atomically: true, encoding: .utf8)
        // The creating client's stderr, left by a client hung up while attached.
        try "".write(toFile: host.recordDirectory + "/mk.err", atomically: true, encoding: .utf8)
        let fetched = try await LaunchRecords.fetch(marker: "mk", using: host.exec)
        XCTAssertEqual(fetched.pane, .ok(LaunchEvidence(epoch: 1_700_000_000, directory: dir, panePID: 4321, paneStart: "998877",
                                                        socketPath: "/tmp/tmux-1000/temple", serverPID: 4000, serverStart: "12")))
        XCTAssertNil(fetched.client)
        await LaunchRecords.acknowledge(marker: "mk", using: host.exec)
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.recordDirectory + "/mk"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.recordDirectory + "/mk.err"))
        let none = try await LaunchRecords.fetch(marker: "mk", using: host.exec)
        XCTAssertTrue(none.isEmpty)
    }

    func testFolderCheckResolvesAndSaysWhenItIsMissing() async throws {
        let host = StandIn()
        let real = host.tree.directory("home/Projects/x")
        try FileManager.default.createSymbolicLink(atPath: host.home + "/px", withDestinationPath: real.path)
        let resolved = await FolderCheck.run("~/px", using: host.exec)
        XCTAssertEqual(resolved, .exists(resolved: canonical(real.path)))
        let missing = await FolderCheck.run("~/nope", using: host.exec)
        XCTAssertEqual(missing, .missing)
    }

    // MARK: Decoding

    func testLivenessContract() {
        func out(_ status: Int32, _ stderr: String, reached: Bool = true) -> RemoteOutput {
            RemoteOutput(status: status, stdout: "", stderr: stderr, reachedCommand: reached)
        }
        XCTAssertEqual(Liveness.classify(out(0, ""), session: "temple-h1"), .present)
        XCTAssertEqual(Liveness.classify(out(1, "can't find session: temple-h1\n"), session: "temple-h1"), .absent)
        XCTAssertEqual(Liveness.classify(out(1, "no server running on /tmp/tmux-1000/temple\n"), session: "temple-h1"),
                       .unknown(reason: "no server running on /tmp/tmux-1000/temple", socketMissing: true))
        // tmux 3.2a's socket-missing words.
        XCTAssertEqual(Liveness.classify(out(1, "error connecting to /tmp/tmux-1000/temple (No such file or directory)\n"), session: "temple-h1"),
                       .unknown(reason: "error connecting to /tmp/tmux-1000/temple (No such file or directory)", socketMissing: true))
        XCTAssertEqual(Liveness.classify(out(1, "error connecting to /tmp/x (Permission denied)\n"), session: "temple-h1"),
                       .unknown(reason: "error connecting to /tmp/x (Permission denied)", socketMissing: false))
        XCTAssertEqual(Liveness.classify(out(1, "protocol version mismatch (client 8, server 7)\n"), session: "temple-h1"),
                       .unknown(reason: "protocol version mismatch (client 8, server 7)", socketMissing: false))
        // Only tmux's exact words for this session prove absence.
        XCTAssertEqual(Liveness.classify(out(1, "error connecting to /tmp/can't find session: temple-h1 (No such file or directory)\n"),
                                         session: "temple-h1"),
                       .unknown(reason: "error connecting to /tmp/can't find session: temple-h1 (No such file or directory)",
                                socketMissing: true))
        XCTAssertEqual(Liveness.classify(out(1, "can't find session: temple-h10\n"), session: "temple-h1"),
                       .unknown(reason: "can't find session: temple-h10", socketMissing: false))
        XCTAssertEqual(Liveness.classify(out(127, ""), session: "temple-h1"), .unknown(reason: "tmux is not on PATH", socketMissing: false))
        XCTAssertEqual(Liveness.classify(out(255, "ssh: connect to host x port 22: Connection refused", reached: false), session: "temple-h1"),
                       .unreachable(reason: "ssh: connect to host x port 22: Connection refused"))
    }

    // MARK: Which boot (ADR-068)

    /// A host's boot files under a folder.
    private func bootFiles(_ tree: TempTree, machine: String?, boot: String) {
        tree.write("proc/sys/kernel/random/boot_id", boot + "\n")
        if let machine { tree.write("etc/machine-id", machine + "\n") }
    }

    func testABootIsReadFromLinuxsFiles() async throws {
        let exec = LocalShellExec(path: nil, environment: ["PATH": "/usr/bin:/bin", "HOME": "/tmp"])
        let tree = TempTree("boot")
        bootFiles(tree, machine: "0123abcd", boot: "11111111-2222-3333-4444-555555555555")
        let first = await HostBoot.read(root: tree.path, using: exec)
        let boot = try XCTUnwrap(first)
        XCTAssertEqual(boot.boot, "11111111-2222-3333-4444-555555555555")
        XCTAssertTrue(boot.machine.hasPrefix("0123abcd."), "with the node name: a cloned disk keeps the id (\(boot.machine))")
        // Half an identity is none.
        let nameless = TempTree("boot-nameless")
        bootFiles(nameless, machine: nil, boot: "b1")
        let half = await HostBoot.read(root: nameless.path, using: exec)
        XCTAssertNil(half)
        bootFiles(nameless, machine: "", boot: "b1")
        let empty = await HostBoot.read(root: nameless.path, using: exec)
        XCTAssertNil(empty)
    }

    func testThisMacHasABootThatDoesNotChange() async throws {
        // ssh's PATH on a Mac has no /usr/sbin.
        let exec = LocalShellExec(path: nil, environment: ["PATH": "/usr/bin:/bin", "HOME": "/tmp"])
        let first = await HostBoot.read(using: exec), second = await HostBoot.read(using: exec)
        XCTAssertNotNil(first)
        XCTAssertEqual(first, second)
    }

    func testOnlyTheSameMachineOnAnotherBootHasRestarted() throws {
        let a1 = try XCTUnwrap(HostBoot(machine: "a", boot: "1")), a2 = try XCTUnwrap(HostBoot(machine: "a", boot: "2"))
        let b2 = try XCTUnwrap(HostBoot(machine: "b", boot: "2"))
        XCTAssertTrue(a2.isRestart(of: a1))
        XCTAssertFalse(a1.isRestart(of: a1))
        XCTAssertFalse(b2.isRestart(of: a1), "another machine is not a restart")
        for (machine, boot) in [("", "1"), ("a", ""), ("a b", "1"), ("a", "1\t2")] {
            XCTAssertNil(HostBoot(machine: machine, boot: boot))
        }
    }

    func testTheRecordsBootIsOptionalAndStrict() {
        func boot(_ line: String) -> HostBoot?? {
            guard case .ok(let evidence) = LaunchRecords.parsePane("ok\nepoch\t1\npane\t2\t\nsocket\t/s\n\(line)dir\t/d\n") else { return nil }
            return .some(evidence.boot)
        }
        XCTAssertEqual(boot("boot\tm\tb\n"), .some(HostBoot(machine: "m", boot: "b")))
        for line in ["", "boot\t\tb\n", "boot\tm\t\n", "boot\tm\n", "boot\tm\tb\tc\n"] {
            XCTAssertEqual(boot(line), .some(nil), "no boot, and the rest of the record stands: \(line.debugDescription)")
        }
    }

    func testOneDecodedStopOutcome() {
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 1, stdout: "", stderr: "can't find session: temple-h10"),
                                          session: "temple-h1"),
                       .unconfirmed(reason: "can't find session: temple-h10", reachedHost: true))
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 0, stdout: "", stderr: ""), session: "temple-h1"), .killed)
        // The false branch exits 0 too: the marker decides, never the status.
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 0, stdout: "temple-not-killed\n", stderr: ""), session: "temple-h1"), .refused)
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 1, stdout: "", stderr: "can't find session: temple-h1"), session: "temple-h1"), .absent)
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 1, stdout: "", stderr: "no server running on /tmp/s"), session: "temple-h1"),
                       .unconfirmed(reason: "no server running on /tmp/s", reachedHost: true))
        XCTAssertEqual(StopOutcome.decode(RemoteOutput(status: 255, stdout: "", stderr: "Connection timed out", reachedCommand: false), session: "temple-h1"),
                       .unconfirmed(reason: "Connection timed out", reachedHost: false))
        XCTAssertEqual(StopOutcome.failed(RemoteExecError.deadline(seconds: 10)),
                       .unconfirmed(reason: "Didn't answer within 10 seconds.", reachedHost: true))
    }

    // MARK: Real tmux

    private func launchClient(_ host: StandIn, _ command: String) throws -> PTYClient {
        try PTYClient(command, environment: host.environment)
    }

    private func attachedCount(_ host: StandIn, _ session: String) throws -> Int? {
        let out = try host.tmux(["-L", "temple", "display-message", "-p", "-t", "=\(session):", "#{session_attached}"])
        return out.status == 0 ? Int(out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
    }

    func testRealTmuxLifecycle() async throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }

        // First launch: no server yet.
        let a = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "ha", marker: "ma"))))
        XCTAssertTrue(try waitFor { host.record("ma") != nil })
        guard case .ok(let evidence)? = host.record("ma").map(LaunchRecords.parsePane) else { return XCTFail() }
        XCTAssertEqual(evidence.socketPath, host.tmuxDir + "/tmux-\(getuid())/temple")
        let boot = await HostBoot.read(using: host.exec)
        XCTAssertNotNil(boot)
        XCTAssertEqual(evidence.boot, boot, "the pane recorded this Mac's boot")
        XCTAssertEqual(try attachedCount(host, "temple-ha"), 1)
        // The chain's configuration took.
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-gv", "status"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "off")
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-gv", "prefix"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "None")

        // A second launch against the running server, in the same folder.
        let b = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "hb", marker: "mb"))))
        XCTAssertTrue(try waitFor { host.record("mb") != nil })

        // An attach, on the pinned socket, writes no record.
        let pinned = evidence.socketPath
        let records = try FileManager.default.contentsOfDirectory(atPath: host.recordDirectory).sorted()
        let second = try launchClient(host, host.staged(keepAlive.attachScript(plan(host, handle: "ha", marker: "mz", socket: pinned))))
        XCTAssertTrue(try waitFor { try self.attachedCount(host, "temple-ha") == 2 })
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: host.recordDirectory).sorted(), records)

        let exec = host.exec
        let present = await keepAlive.liveness(session: "temple-ha", socket: pinned, using: exec)
        XCTAssertEqual(present, .present)

        // Temple's own client goes first; another is still attached: refused.
        a.end()
        XCTAssertTrue(try waitFor { try self.attachedCount(host, "temple-ha") == 1 })
        let refused = try await keepAlive.stop(session: "temple-ha", socket: pinned, waitTenths: 5, using: exec)
        XCTAssertEqual(refused, .refused)
        XCTAssertEqual(try attachedCount(host, "temple-ha"), 1, "nothing killed")

        // No one attached: killed, and the acknowledgement is the evidence.
        second.end()
        let killed = try await keepAlive.stop(session: "temple-ha", socket: pinned, waitTenths: 30, using: exec)
        XCTAssertEqual(killed, .killed)
        let absent = await keepAlive.liveness(session: "temple-ha", socket: pinned, using: exec)
        XCTAssertEqual(absent, .absent, "the server lives on for hb and answers")

        // A probe answers for one tracked session, with its attached count.
        let probed = await keepAlive.probe(session: "temple-hb", socket: pinned, using: exec)
        XCTAssertEqual(probed, .present(attached: 1))
        let gone = await keepAlive.probe(session: "temple-ha", socket: pinned, using: exec)
        XCTAssertEqual(gone, .absent)

        // The last session: stopped, the server exits, and a later check
        // reads "no server running", which is unknown in v1.
        b.end()
        let last = try await keepAlive.stop(session: "temple-hb", socket: pinned, waitTenths: 30, using: exec)
        XCTAssertEqual(last, .killed)
        let after = await keepAlive.liveness(session: "temple-hb", socket: pinned, using: exec)
        guard case .unknown(_, true) = after else { return XCTFail("\(after)") }
        guard case .unknown(_, true) = await keepAlive.probe(session: "temple-hb", socket: pinned, using: exec) else {
            return XCTFail("a missing server is unknown, never absent")
        }

        // A socket Temple may not reach is unknown, never absent.
        let locked = host.tree.directory("locked")
        chmod(locked.path, 0o000)
        defer { chmod(locked.path, 0o700) }
        let denied = await keepAlive.liveness(session: "temple-hb", socket: locked.path + "/sock", using: exec)
        guard case .unknown(_, false) = denied else { return XCTFail("\(denied)") }
    }

    func testRealTmuxStopOfAGoneSessionIsAbsentNeverRefused() async throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        _ = try host.tmux(["-L", "temple", "-f", "/dev/null", "new-session", "-d", "-s", "temple-keep", "sleep 30"])
        // `if-shell -t =name:` on a missing session would print the refusal
        // with status 0; has-session in the same queue answers first.
        let pinned = host.tmuxDir + "/tmux-\(getuid())/temple"
        let outcome = try await keepAlive.stop(session: "temple-gone", socket: pinned, waitTenths: 0, using: host.exec)
        XCTAssertEqual(outcome, .absent)
        let probe = await keepAlive.probe(session: "temple-gone", socket: pinned, using: host.exec)
        XCTAssertEqual(probe, .absent)
        // Without a pinned socket, the same words prove nothing.
        guard case .unconfirmed = try await keepAlive.stop(session: "temple-gone", socket: nil, waitTenths: 0, using: host.exec),
              case .unknown = await keepAlive.probe(session: "temple-gone", socket: nil, using: host.exec),
              case .unknown = await keepAlive.liveness(session: "temple-gone", socket: nil, using: host.exec) else {
            return XCTFail("unpinned absence must stay unknown")
        }
    }

    /// A home whose path tmux would read as a format, and a quote: `-c /`
    /// keeps it out of tmux, and the pane's diagnostics land exactly there,
    /// with the agent still the pane's own process.
    func testRealTmuxDiagnosticsAndAnOddHome() async throws {
        let host = StandIn()
        try host.installRealTmux()
        let oddHome = host.tree.directory("h#{session_name}'q #(touch pwned)").path
        host.extra = ["HOME": oddHome]
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let client = try PTYClient(host.staged(keepAlive.createScript(plan(host, directory: "~",
            argv: ["/bin/sh", "-c", "echo \"agent $$\"; echo 'No conversation found with session ID: x' >&2; sleep 1; exit 3"]))),
                                   environment: host.environment)
        defer { client.end() }
        let records = oddHome + "/.temple/launch"
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: records + "/m1") })
        XCTAssertTrue(try waitFor { ((try? String(contentsOfFile: records + "/m1.out", encoding: .utf8)) ?? "").contains("No conversation") })
        guard case .ok(let evidence) = LaunchRecords.parsePane(try String(contentsOfFile: records + "/m1", encoding: .utf8)) else {
            return XCTFail()
        }
        XCTAssertEqual(evidence.directory, canonical(oddHome))
        let output = try String(contentsOfFile: records + "/m1.out", encoding: .utf8)
        XCTAssertTrue(output.contains("agent \(evidence.panePID)"), "the agent is the pane's process: \(output)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.tree.path + "/pwned"))
        // Private, whatever the server's umask: only this account reads
        // what the agent showed.
        let mode = try FileManager.default.attributesOfItem(atPath: records + "/m1.out")[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600, "the pane's output is created 0600")
        let fetched = try await LaunchRecords.fetch(marker: "m1", using: host.exec)
        XCTAssertTrue(fetched.output?.contains("No conversation found") == true)
        // The run's end is proven: its output goes with its staged launches,
        // and what it held is handed back once.
        let taken = await LaunchStage.discardAll(marker: "m1", using: host.exec)
        XCTAssertTrue(taken?.contains("No conversation found") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: records + "/m1.out"))
    }

    func testRealTmuxStopRefusesWhenTemplesClientWasReplacedBeforeItRan() async throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let ours = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "hr", marker: "mr"))))
        XCTAssertTrue(try waitFor { host.record("mr") != nil })
        // Temple detaches its own client, and before the stop runs, someone
        // else attaches: the count is 1 again, but it is not Temple's.
        ours.end()
        XCTAssertTrue(try waitFor { try self.attachedCount(host, "temple-hr") == 0 })
        let other = try launchClient(host, "tmux -L temple attach-session -t =temple-hr")
        defer { other.end() }
        XCTAssertTrue(try waitFor { try self.attachedCount(host, "temple-hr") == 1 })
        let outcome = try await keepAlive.stop(session: "temple-hr", socket: nil, waitTenths: 5, using: host.exec)
        XCTAssertEqual(outcome, .refused)
        let present = await keepAlive.liveness(session: "temple-hr", socket: nil, using: host.exec)
        XCTAssertEqual(present, .present)
    }

    func testRealTmuxFirstLaunchAfterTheLastSessionExitedAndPathFromTheClient() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        // A session whose agent exits at once: the server goes with it.
        let first = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "h1", marker: "m1",
                                                                        argv: ["/bin/sh", "-c", "exit 0"]))))
        XCTAssertTrue(try waitFor { !first.process.isRunning })
        // The next launch configures a fresh server in the same queue.
        let second = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "h2", marker: "m2",
            argv: ["/bin/sh", "-c", "printf '%s\\n' \"$PATH\" > \(out)/p2; printf '%s\\n' \"$TERM\" > \(out)/t2; sleep 30"],
            path: .resolved("\(host.bin):/first/path:/usr/bin:/bin")))))
        defer { second.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/t2") })
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-gv", "status"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines), "off")
        // A server started with one PATH: -e hands the next pane its own.
        let third = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "h3", marker: "m3",
            argv: ["/bin/sh", "-c", "printf '%s\\n' \"$PATH\" > \(out)/p3; sleep 30"],
            path: .resolved("\(host.bin):/third/path:/usr/bin:/bin")))))
        defer { third.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/p3") })
        XCTAssertEqual(try String(contentsOfFile: out + "/p2", encoding: .utf8), "\(host.bin):/first/path:/usr/bin:/bin\n")
        XCTAssertEqual(try String(contentsOfFile: out + "/p3", encoding: .utf8), "\(host.bin):/third/path:/usr/bin:/bin\n")
        // The attached client is xterm-256color outside, tmux-256color in the pane.
        XCTAssertEqual(try String(contentsOfFile: out + "/t2", encoding: .utf8), "tmux-256color\n")
        let clients = try host.tmux(["-L", "temple", "list-clients", "-t", "=temple-h2", "-F", "#{client_termname}"])
        XCTAssertEqual(clients.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "xterm-256color")
    }

    /// A server started under a login token hands its environment to every
    /// session it later creates; a new tab must have the host's current
    /// one instead (2026-11-26: a revoked CLAUDE_CODE_OAUTH_TOKEN reached
    /// every new tab). A variable since removed is gone, a changed one is
    /// new, and the pane already running keeps what it started with.
    func testRealTmuxANewTabHasTheClientsEnvironmentNotTheServersFirst() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        host.extra = ["CLAUDE_CODE_OAUTH_TOKEN": "sk-old", "TEMPLE_TEST_KEPT": "first"]
        let first = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "e1", marker: "n1",
            argv: ["/bin/sh", "-c", "touch \(out)/ready1; while [ ! -e \(out)/go ]; do sleep 0.05; done; "
                   + "printf '%s\\n' \"${CLAUDE_CODE_OAUTH_TOKEN-none}\" > \(out)/t1; sleep 30"]))))
        defer { first.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/ready1") })
        XCTAssertTrue(try host.tmux(["-L", "temple", "show-environment", "-g"]).stdout.contains("CLAUDE_CODE_OAUTH_TOKEN=sk-old"),
                      "the server kept the environment it started with")

        // The token is removed on the host, another variable changed.
        host.extra = ["TEMPLE_TEST_KEPT": "second"]
        let second = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "e2", marker: "n2",
            argv: ["/bin/sh", "-c", "printf '%s %s\\n' \"${CLAUDE_CODE_OAUTH_TOKEN-none}\" \"$TEMPLE_TEST_KEPT\" > \(out)/t2; sleep 30"]))))
        defer { second.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/t2") })
        XCTAssertEqual(try String(contentsOfFile: out + "/t2", encoding: .utf8), "none second\n")

        // A new token on the host reaches the next tab.
        host.extra = ["CLAUDE_CODE_OAUTH_TOKEN": "sk-new"]
        let third = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "e3", marker: "n3",
            argv: ["/bin/sh", "-c", "printf '%s\\n' \"${CLAUDE_CODE_OAUTH_TOKEN-none}\" > \(out)/t3; sleep 30"]))))
        defer { third.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/t3") })
        XCTAssertEqual(try String(contentsOfFile: out + "/t3", encoding: .utf8), "sk-new\n")

        // The first tab's agent is untouched.
        FileManager.default.createFile(atPath: out + "/go", contents: nil)
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/t1") })
        XCTAssertEqual(try String(contentsOfFile: out + "/t1", encoding: .utf8), "sk-old\n")
        XCTAssertNotNil(try attachedCount(host, "temple-e1"))
    }

    /// A variable only the login files export (`.zprofile`, `.profile`:
    /// never in ssh's command environment) reaches each new tab as the
    /// login shell has it at that moment: set, changed, removed, with a
    /// value sh has to quote. A login shell that hangs leaves the tab with
    /// ssh's environment, within the budget.
    func testRealTmuxANewTabHasTheLoginShellsExportsAsTheyAreNow() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        // The login shell: exports the token from a file, as dotfiles do,
        // and a value with quotes, a dollar and a newline; then runs the
        // command it was given.
        host.tree.write("bin/fakeshell", """
        #!/bin/sh
        while [ $# -gt 1 ]; do shift; done
        echo 'motd chatter'
        [ -e "$HOME/hang" ] && sleep 30
        [ -e "$HOME/token" ] && { CLAUDE_CODE_OAUTH_TOKEN=$(cat "$HOME/token"); export CLAUDE_CODE_OAUTH_TOKEN; }
        TEMPLE_TEST_ODD='a'\\''b"c $x `id`
        d'; export TEMPLE_TEST_ODD
        eval "$1"
        """, executable: true)
        host.extra = ["SHELL": host.bin + "/fakeshell", "TEMPLE_TEST_SSH": "ssh"]
        let report = "printf '%s|%s|%s\\n' \"${CLAUDE_CODE_OAUTH_TOKEN-none}\" \"${TEMPLE_TEST_SSH-none}\" \"$TEMPLE_TEST_ODD\""
        func open(_ n: String) throws -> PTYClient {
            try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "l\(n)", marker: "k\(n)",
                argv: ["/bin/sh", "-c", report + " > \(out)/o\(n); sleep 30"]))))
        }
        func read(_ n: String, wait: TimeInterval = 5) throws -> String {
            XCTAssertTrue(try waitFor(wait) { FileManager.default.fileExists(atPath: out + "/o\(n)") })
            return try String(contentsOfFile: out + "/o\(n)", encoding: .utf8)
        }
        let odd = "a'b\"c $x `id`\nd"
        FileManager.default.createFile(atPath: host.home + "/token", contents: Data("sk-old".utf8))
        let first = try open("1"); defer { first.end() }
        XCTAssertEqual(try read("1"), "sk-old|ssh|\(odd)\n")
        try FileManager.default.removeItem(atPath: host.home + "/token")
        let second = try open("2"); defer { second.end() }
        XCTAssertEqual(try read("2"), "none|ssh|\(odd)\n", "removed from the login files: gone from the next tab")
        FileManager.default.createFile(atPath: host.home + "/token", contents: Data("sk-new".utf8))
        let third = try open("3"); defer { third.end() }
        XCTAssertEqual(try read("3"), "sk-new|ssh|\(odd)\n")
        // A login shell that does not answer: ssh's environment, no login-only value.
        FileManager.default.createFile(atPath: host.home + "/hang", contents: nil)
        let started = Date()
        let fourth = try open("4"); defer { fourth.end() }
        XCTAssertEqual(try read("4", wait: 12), "none|ssh|\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 12)
    }

    /// Two login-file exports that are about the terminal, not the tab
    /// (Mentes 64d2e67c): `TMUX_TMPDIR` must not move the client to another
    /// server than the one every other query (ssh's environment) talks to,
    /// and `GPG_TTY=$(tty)`, asked with no terminal, must not reach the
    /// agent as "not a tty".
    func testRealTmuxLoginExportsDoNotMoveTheServerOrBreakGPGTTY() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        let elsewhere = out + "/other-tmux"
        try FileManager.default.createDirectory(atPath: elsewhere, withIntermediateDirectories: true)
        defer {
            // Only there if the fix regressed: stop it rather than leave it running.
            let saved = host.extra
            host.extra["TMUX_TMPDIR"] = elsewhere
            _ = try? host.tmux(["-L", "temple", "kill-server"])
            host.extra = saved
        }
        host.tree.write("bin/fakeshell", """
        #!/bin/sh
        while [ $# -gt 1 ]; do shift; done
        TMUX_TMPDIR='\(elsewhere)'; export TMUX_TMPDIR
        GPG_TTY=$(tty); export GPG_TTY
        TEMPLE_TEST_LOGIN=yes; export TEMPLE_TEST_LOGIN
        eval "$1"
        """, executable: true)
        host.extra = ["SHELL": host.bin + "/fakeshell"]
        let report = "printf '%s|%s|%s\\n' \"${TEMPLE_TEST_LOGIN-none}\" \"${TMUX_TMPDIR-unset}\" \"${GPG_TTY-unset}\""
        let client = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "lt", marker: "kt",
            argv: ["/bin/sh", "-c", report + " > \(out)/o; sleep 30"]))))
        defer { client.end() }
        XCTAssertTrue(try waitFor(5) { FileManager.default.fileExists(atPath: out + "/o") })
        let got = try String(contentsOfFile: out + "/o", encoding: .utf8).trimmingCharacters(in: .newlines)
            .split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(got.count, 3, "\(got)")
        XCTAssertEqual(got.first, "yes", "the login shell's other exports still reach the tab")
        XCTAssertEqual(got.dropFirst().first, host.tmuxDir, "the pane has the server's TMUX_TMPDIR, ssh's")
        XCTAssertTrue(got.last?.hasPrefix("/dev/") == true, "GPG_TTY is the pane's terminal: \(got)")
        // The session is on the server every other query reaches, and no
        // second server was started where the login files point.
        XCTAssertEqual(try host.tmux(["-L", "temple", "has-session", "-t", "=temple-lt"]).status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: elsewhere + "/tmux-\(getuid())/temple"),
                       "no server in the login shell's TMUX_TMPDIR")
    }

    /// The tab's title is the agent's (B1): tmux titles a fresh pane with
    /// the host's name, and the title Temple's chain hands the outer
    /// terminal is empty until the agent sets its own (then exactly that).
    func testRealTmuxTitleIsTheAgentsAndNeverTheHostName() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        let client = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "ht", marker: "mt",
            argv: ["/bin/sh", "-c", "touch \(out)/ready; while [ ! -e \(out)/go ]; do sleep 0.05; done; "
                   + "printf '\\033]2;Agent, title\\033\\\\'; touch \(out)/set; sleep 30"]))))
        defer { client.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/ready") })
        func outer() throws -> String {
            try host.tmux(["-L", "temple", "display-message", "-p", "-t", "=temple-ht:", "#{T:set-titles-string}"])
                .stdout.trimmingCharacters(in: .newlines)
        }
        let paneTitle = try host.tmux(["-L", "temple", "display-message", "-p", "-t", "=temple-ht:", "#{pane_title}"])
            .stdout.trimmingCharacters(in: .newlines)
        let hostName = try host.tmux(["-L", "temple", "display-message", "-p", "#{host}"]).stdout.trimmingCharacters(in: .newlines)
        XCTAssertEqual(paneTitle, hostName, "tmux's own default: the host's name")
        XCTAssertEqual(try outer(), "", "nothing until the agent says")
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-gv", "set-titles"]).stdout.trimmingCharacters(in: .newlines), "on")
        FileManager.default.createFile(atPath: out + "/go", contents: nil)
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/set") })
        XCTAssertTrue(try waitFor { try outer() == "Agent, title" })
    }

    /// Shift+Enter reaches the agent as Shift+Enter (a newline in its
    /// prompt), not as Enter (which sends the message): the outer
    /// terminal's `CSI 27;2;13~` arrives as an extended key once the
    /// agent asks for modifyOtherKeys, as Claude and Codex do at start.
    func testRealTmuxShiftEnterReachesTheAgentAsAnExtendedKey() throws {
        let host = StandIn()
        try host.installRealTmux()
        let keepAlive = TmuxKeepAlive()
        defer { _ = try? host.tmux(["-L", "temple", "kill-server"]) }
        let out = host.tree.path
        let client = try launchClient(host, host.staged(keepAlive.createScript(plan(host, handle: "hk", marker: "mk",
            argv: ["/bin/sh", "-c", "stty raw -echo; printf '\\033[>4;2m'; touch \(out)/ready; "
                   + "exec dd bs=1 of=\(out)/keys 2>/dev/null"]))))
        defer { client.end() }
        XCTAssertTrue(try waitFor { FileManager.default.fileExists(atPath: out + "/ready") })
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-sv", "extended-keys"]).stdout
            .trimmingCharacters(in: .newlines), "on")
        // Not tmux's 500 ms before 3.5: an Esc Esc in that wait reaches
        // the agent as Alt+Esc under extended keys.
        XCTAssertEqual(try host.tmux(["-L", "temple", "show", "-sv", "escape-time"]).stdout
            .trimmingCharacters(in: .newlines), "10")
        // `pane_key_mode` is tmux 3.5+; older tmux says nothing, and the
        // bytes below are the proof there.
        let version = TmuxVersion(try host.tmux(["-V"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        if let version, version >= TmuxVersion(major: 3, minor: 5) {
            XCTAssertTrue(try waitFor {
                try host.tmux(["-L", "temple", "display-message", "-p", "-t", "=temple-hk:", "#{pane_key_mode}"]).stdout
                    .trimmingCharacters(in: .newlines) == "Ext 2"
            }, "tmux honours the agent's request")
        }
        client.send("a\u{1b}[27;2;13~b")
        func keys() -> String { (try? String(contentsOfFile: out + "/keys", encoding: .utf8)) ?? "" }
        XCTAssertTrue(waitFor { keys().hasSuffix("b") }, keys().debugDescription)
        XCTAssertEqual(keys(), "a\u{1b}[13;2ub", "Shift+Enter, not Enter")
    }

}
