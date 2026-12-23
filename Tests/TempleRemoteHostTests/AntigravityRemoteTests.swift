import Foundation
import SQLite3
import XCTest
@testable import TempleCore
@testable import TempleRemoteHost

/// Antigravity on a host (ADR-044): the scripts run under `/bin/sh` against
/// real SQLite files shaped like `agy`'s, with the host's own `sqlite3`,
/// a `/proc`-style fixture, and a
/// real process holding a lock (read with `lsof`, as on a host without
/// `/proc`). Nothing in a store is ever written by a read.
@MainActor
final class AntigravityRemoteTests: XCTestCase {
    typealias StandIn = RemoteScriptsTests.StandIn

    private let id = "502dbaf1-4ae5-4f7c-ab0f-53dfb69d6efd"
    private let other = "0d8063b7-4be9-440a-80ca-5ea1d4ba5e98"
    private let sent = Date(timeIntervalSince1970: 1_795_553_744)

    /// A host's home with `agy`'s store in it.
    final class Store {
        let host = StandIn()
        var root: String { host.home + "/.gemini/antigravity-cli" }
        var conversations: String { root + "/conversations" }
        var summaries: String { root + "/conversation_summaries.db" }
        func database(_ id: String) -> String { "\(conversations)/\(id).db" }

        init() {
            try? FileManager.default.createDirectory(atPath: conversations, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(atPath: root + "/presence", withIntermediateDirectories: true)
            // tmux names the pane by its pid (as `#{pane_pid}` answers).
            host.tree.write("bin/tmux", "#!/bin/sh\ncase \"$*\" in *display-message*) printf '%s\\n' \"${STUB_PANE_PID:-100}\" ;; esac\n",
                            executable: true)
        }

        var exec: LocalShellExec { LocalShellExec(path: nil, environment: host.environment) }

        /// A conversation as `agy` leaves it on exit: WAL mode, checkpointed,
        /// with no `-wal` or `-shm` (`wal` false: a rollback-journal file).
        func conversation(_ id: String, prompt: String?, at: Date?, wal: Bool = true) throws {
            let path = database(id)
            try SQLiteFile.exec(path, [
                wal ? "PRAGMA journal_mode=WAL" : "PRAGMA journal_mode=DELETE",
                "CREATE TABLE trajectory_meta (trajectory_id text PRIMARY KEY, cascade_id text)",
                "CREATE TABLE steps (idx integer PRIMARY KEY, step_type integer NOT NULL DEFAULT 0, step_payload blob)",
                "INSERT INTO trajectory_meta VALUES ('t-\(id)', '\(id)')",
                "INSERT INTO steps VALUES (0, 15, x'00')",
            ] + (prompt.map { ["INSERT INTO steps VALUES (1, 14, x'\(Self.hex(Self.userStep($0, at: at)))')"] } ?? [])
              + (wal ? ["PRAGMA wal_checkpoint(TRUNCATE)"] : []))
            try? FileManager.default.removeItem(atPath: path + "-wal")
            try? FileManager.default.removeItem(atPath: path + "-shm")
        }

        func summary(_ id: String, title: String, folder: String, parent: String = "", steps: Int = 2,
                     modified: String = "2026-11-24 20:55:47.538592+00:00") throws {
            try SQLiteFile.exec(summaries, [
                "PRAGMA journal_mode=WAL",
                """
                CREATE TABLE IF NOT EXISTS conversation_summaries (conversation_id text PRIMARY KEY, title text NOT NULL DEFAULT '',
                  step_count integer NOT NULL DEFAULT 0, last_modified_time datetime NOT NULL,
                  workspace_uris text NOT NULL, parent_conversation_id text NOT NULL DEFAULT '')
                """,
                "INSERT INTO conversation_summaries VALUES ('\(id)', '\(title)', \(steps), '\(modified)', '[\"file://\(folder)\"]', '\(parent)')",
                "PRAGMA wal_checkpoint(TRUNCATE)",
            ])
            try? FileManager.default.removeItem(atPath: summaries + "-wal")
            try? FileManager.default.removeItem(atPath: summaries + "-shm")
        }

        /// A summaries file SQLite can't read, until `summary` is written
        /// after `mendSummaries`.
        func breakSummaries() {
            try? Data("not a database, and long enough to be read as one".utf8).write(to: URL(fileURLWithPath: summaries))
        }
        func mendSummaries() { try? FileManager.default.removeItem(atPath: summaries) }

        func files() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: conversations)) ?? [])
                + ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [])
        }

        static func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

        /// A user-input step as `agy` writes it: field 1 the step type, 5.1
        /// the time, 19.2 the text.
        static func userStep(_ text: String, at: Date?) -> [UInt8] {
            func varint(_ value: UInt64) -> [UInt8] {
                var v = value, out: [UInt8] = []
                repeat { var byte = UInt8(v & 0x7f); v >>= 7; if v != 0 { byte |= 0x80 }; out.append(byte) } while v != 0
                return out
            }
            func bytes(_ number: UInt64, _ payload: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(UInt64(payload.count)) + payload }
            func int(_ number: UInt64, _ value: UInt64) -> [UInt8] { varint(number << 3) + varint(value) }
            var meta: [UInt8] = []
            if let at { meta = bytes(1, int(1, UInt64(at.timeIntervalSince1970)) + int(2, 0)) }
            let text = Array(text.utf8)
            return int(1, 14) + bytes(5, meta) + bytes(19, bytes(2, text))
        }
    }

    /// The first prompt a record states, as the format reads it (the title
    /// hint while the conversation has no summary row).
    static func prompt(_ record: AntigravityFormat.Record) -> String? {
        let data = record.encoded()
        guard case .summary(let summary) = AntigravityFormat().facts(
            TranscriptBytes(head: data, tail: nil, fileSize: data.count, window: data.count + 1), name: nil,
            locator: TranscriptLocator(host: HostID(rawValue: "box"), path: "/x"), modifiedAt: Date(), shared: .empty)
        else { return nil }
        return summary.firstPrompt ?? summary.laterPromptHint
    }

    private func read(_ store: Store, _ id: String, facts: Bool = true,
                      exec: RemoteExec? = nil) async throws -> AntigravityRemote.ReadAnswer {
        let output = try await (exec ?? store.exec).run(script: AntigravityRemote.readProgram,
                                                       args: [store.database(id), store.summaries, id, facts ? "1" : "0"],
                                                       deadline: 20)
        XCTAssertEqual(output.status, 0, output.stderr)
        return try XCTUnwrap(AntigravityRemote.parseRead(output.data, id: id), "unparsed: \(output.stdout)")
    }

    // MARK: Read

    func testAQuiescentConversationIsReadAsACheckedSnapshotAndLeftUntouched() async throws {
        let store = Store()
        try store.conversation(id, prompt: "Reply with only the word ok", at: sent)
        try store.summary(id, title: "Replying With Only Ok", folder: "/home/u/app")
        try store.summary(other, title: "Another", folder: "/home/u/app")
        let before = store.files().sorted()
        guard case .rows(let opening, let closing, let record, _) = try await read(store, id) else { return XCTFail() }
        XCTAssertEqual(opening, closing)
        XCTAssertEqual(record.ids, [id])
        XCTAssertEqual(record.summary?.title, "Replying With Only Ok", "the conversation's own row, not another's")
        XCTAssertEqual(record.summary?.workspaceURIs, "[\"file:///home/u/app\"]")
        XCTAssertEqual(Self.prompt(record), "Reply with only the word ok")
        XCTAssertEqual(store.files().sorted(), before, "no -wal or -shm made in a store that is not Temple's")

        guard case .rows(_, _, let identity, _) = try await read(store, id, facts: false) else { return XCTFail() }
        XCTAssertEqual(identity.ids, [id])
        XCTAssertNil(identity.summary, "an identity read takes the ids alone")
        XCTAssertNil(identity.firstUserStep)
    }

    /// A host without `sqlite3`: the read says why it can't read.
    func testWithoutSqlite3NothingReads() async throws {
        let store = Store()
        try store.conversation(id, prompt: "hello there", at: sent)
        let bin = store.host.tree.directory("nosqlite").path
        for folder in ["/usr/bin", "/bin"] {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where name != "sqlite3" {
                try? FileManager.default.createSymbolicLink(atPath: "\(bin)/\(name)", withDestinationPath: "\(folder)/\(name)")
            }
        }
        var environment = store.host.environment
        environment["PATH"] = "\(store.host.bin):\(bin)"
        let exec = LocalShellExec(path: nil, environment: environment)
        let answer = try await read(store, id, exec: exec)
        XCTAssertEqual(answer, .unreadable(AntigravityRemote.noReader))
    }

    /// A log a dead writer left without its `-shm`: a reader there would
    /// make one, so a copy is read; nothing appears in the store.
    func testACrashedWritersLogIsReadFromACopy() async throws {
        let store = Store()
        try store.conversation(id, prompt: nil, at: nil)
        let path = store.database(id)
        let scratch = store.host.tree.path + "/scratch.db"
        try FileManager.default.copyItem(atPath: path, toPath: scratch)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(scratch, &db), SQLITE_OK)
        for sql in ["PRAGMA wal_autocheckpoint=0",
                    "INSERT INTO steps VALUES (1, 14, x'\(Store.hex(Store.userStep("only in the log", at: sent)))')"] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        try FileManager.default.copyItem(atPath: scratch + "-wal", toPath: path + "-wal")
        sqlite3_close(db)
        let before = store.files().sorted()
        XCTAssertFalse(before.contains("\(id).db-shm"))
        guard case .rows(_, _, let record, _) = try await read(store, id) else { return XCTFail() }
        XCTAssertEqual(Self.prompt(record), "only in the log")
        XCTAssertEqual(store.files().sorted(), before, "no -shm made beside the dead writer's log")
    }

    /// A writer with the database open: its commits are in the log, which
    /// the read-only open reads; the snapshot read would miss them.
    func testALiveWritersLogIsReadThrough() async throws {
        let store = Store()
        try store.conversation(id, prompt: nil, at: nil)
        let path = store.database(id)
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        for sql in ["PRAGMA wal_autocheckpoint=0",
                    "INSERT INTO steps VALUES (1, 14, x'\(Store.hex(Store.userStep("only in the log", at: sent)))')"] {
            XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, sql)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + "-wal"))
        guard case .rows(_, let closing, let record, _) = try await read(store, id) else { return XCTFail() }
        XCTAssertEqual(Self.prompt(record), "only in the log")

        // The version the lookup reports is the one a read reports, or the
        // engine would throw every read away while `agy` has it open.
        let provider = RemoteSourceTests.Provider(store.exec, roots: [.antigravity: RemoteTranscriptRoot(.unset, base: nil)!])
        let source = RemoteSessionSource(host: HostID(rawValue: "box"), provider: provider)
        let located = try await source.locate([LocateRequest(id: id, agent: .antigravity)])
        let candidate = try XCTUnwrap(located.candidates[id]?.first)
        XCTAssertEqual(candidate.stat, .present(closing))
        let viaSource = try await source.read(candidate.locator, agent: .antigravity, expecting: id, facts: true)
        XCTAssertEqual(candidate.stat, .present(viaSource.signature))
        let hinted = try await source.locate([LocateRequest(id: id, agent: .antigravity, hint: candidate.locator)])
        XCTAssertEqual(hinted.candidates[id]?.first?.stat, .present(closing), "a hint's version is the log's too")
    }

    /// The summaries are a second file, shared by every conversation: one
    /// that can't be read costs the title and the folder it would have
    /// given, never what the conversation's own database said.
    func testAnUnreadableSummariesFileKeepsTheConversationsOwnRows() async throws {
        let store = Store()
        try store.conversation(id, prompt: "Reply with only the word ok", at: sent)
        store.breakSummaries()
        guard case .rows(let opening, let closing, let record, let summaryFailure) = try await read(store, id) else {
            return XCTFail("the conversation's rows were dropped with the summaries")
        }
        XCTAssertEqual(opening, closing)
        XCTAssertEqual(record.ids, [id])
        XCTAssertNil(record.summary)
        XCTAssertTrue(summaryFailure?.contains("not a database") == true, "\(String(describing: summaryFailure))")
        XCTAssertEqual(Self.prompt(record), "Reply with only the word ok")

        // The conversation's own failure is still the read's.
        try Data("not a database, and long enough to be read as one".utf8)
            .write(to: URL(fileURLWithPath: store.database(id)))
        guard case .unreadable = try await read(store, id) else { return XCTFail("a broken conversation is unreadable") }
    }

    func testAMissingConversationIsMissingAndABadIdIsRefused() async throws {
        let store = Store()
        let missing = try await read(store, id)
        XCTAssertEqual(missing, .missing)
        let output = try await store.exec.run(script: AntigravityRemote.readProgram,
                                              args: [store.database(id), store.summaries, "x'; DROP TABLE t; --", "1"], deadline: 10)
        XCTAssertEqual(AntigravityRemote.parseRead(output.data, id: id), .unreadable("not a conversation id"))
    }

    func testTheReadsAnswerIsStrict() {
        let stat = "db\t10\t1.5\t7\nwal\tnone\n"
        XCTAssertNotNil(AntigravityRemote.parseRead(Data((stat + "id\t\(hex(id))\n" + stat + "done\n").utf8), id: id))
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "id\t\(hex(id))\n" + stat).utf8), id: id), "no done")
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "what\tx\n" + stat + "done\n").utf8), id: id), "an unknown line")
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "busy\n" + stat + "done\n").utf8), id: id), "a terminal line mid-answer")
        XCTAssertNil(AntigravityRemote.parseRead(Data(("what\tx\nbusy\n").utf8), id: id), "a terminal line after junk")
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "step\t\nstep\t00\n" + stat + "done\n").utf8), id: id), "two steps")
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "summary\t\(hex(other))\t\t5b5d\t\t1\t\n" + stat + "done\n").utf8), id: id),
                     "another conversation's summary")
        XCTAssertNil(AntigravityRemote.parseRead(Data((stat + "nosummary\tx\nnosummary\ty\n" + stat + "done\n").utf8), id: id),
                     "two answers for one summary")
        XCTAssertEqual(AntigravityRemote.parseRead(Data((stat + "busy\n").utf8), id: id), .busy)
        XCTAssertEqual(AntigravityRemote.parseRead(Data((stat + "unreadable\tlocked\n").utf8), id: id), .unreadable("locked"))
        guard case .rows(let opening, _, _, _)? = AntigravityRemote.parseRead(
            Data(("db\t10\t1.5\t7\nwal\t32\t2.5\t8\n" + "db\t10\t1.5\t7\nwal\t32\t2.5\t8\ndone\n").utf8), id: id) else { return XCTFail() }
        XCTAssertEqual(opening.modifiedAt, Date(timeIntervalSince1970: 2.5), "the log's time when it is newer")
        XCTAssertEqual(AntigravityRemote.parseRead(
            Data(("db\t10\t1.5\t7\nwal\t32\t2.5\t8\n" + "db\t10\t1.5\t7\nwal\t32\t2.5\t9\ndone\n").utf8), id: id), .busy,
                       "a log replaced during the read: read again")
        XCTAssertEqual(AntigravityRemote.parseRead(
            Data(("db\t10\t1.5\t7\nwal\t32\t2.5\t8\n" + "db\t10\t1.7\t7\nwal\t32\t2.5\t8\ndone\n").utf8), id: id), .busy,
                       "a checkpoint older than the log, which the combined version folds away")
        XCTAssertNotEqual(AntigravityRemote.combined(.init(modifiedAt: Date(timeIntervalSince1970: 1.5), size: 10, identity: 7),
                                                     .init(modifiedAt: Date(timeIntervalSince1970: 2.5), size: 32, identity: 8)),
                          AntigravityRemote.combined(.init(modifiedAt: Date(timeIntervalSince1970: 1.5), size: 10, identity: 7),
                                                     .init(modifiedAt: Date(timeIntervalSince1970: 2.5), size: 32, identity: 9)),
                          "a log replaced by one of the same size and time is another version")
    }

    private func hex(_ text: String) -> String { Store.hex(Array(text.utf8)) }

    // MARK: Through the source

    func testTheSourceLocatesAndReadsAConversationOnTheHost() async throws {
        let store = Store()
        try store.conversation(id, prompt: "Reply with only the word ok", at: sent)
        try store.summary(id, title: "Replying With Only Ok", folder: "/home/u/app")
        let provider = RemoteSourceTests.Provider(store.exec, roots: [.antigravity: RemoteTranscriptRoot(.unset, base: nil)!])
        let source = RemoteSessionSource(host: HostID(rawValue: "box"), provider: provider)
        let located = try await source.locate([LocateRequest(id: id, agent: .antigravity)])
        let candidate = try XCTUnwrap(located.candidates[id]?.first, "\(located)")
        XCTAssertTrue(candidate.locator.path.hasSuffix("/.gemini/antigravity-cli/conversations/\(id).db"), candidate.locator.path)
        let read = try await source.read(candidate.locator, agent: .antigravity, expecting: id, facts: true)
        XCTAssertEqual(read.identity, .verified)
        XCTAssertEqual(read.summary?.titleFact, "Replying With Only Ok")
        XCTAssertEqual(read.summary?.cwd, "/home/u/app")
        XCTAssertEqual(read.summary?.firstPrompt, "Reply with only the word ok")
        let mismatch = try await source.read(candidate.locator, agent: .antigravity, expecting: other, facts: true)
        XCTAssertEqual(mismatch.identity, .mismatch)
        XCTAssertNil(mismatch.summary)

        let lookup = try await source.lookup(id: id)
        guard case .found = lookup[.antigravity] else { return XCTFail("\(lookup)") }
        let notFound = try await source.lookup(id: other)
        XCTAssertEqual(notFound[.antigravity], .notFound)
    }

    /// Through the engine: the conversation's own facts reach the row though
    /// the summaries couldn't be read, and the title recheck (ADR-062)
    /// reads the summaries again, the conversation unchanged.
    func testATitleRecheckReadsTheSummariesAgainAfterTheyFailed() async throws {
        let store = Store()
        try store.conversation(id, prompt: "Reply with only the word ok", at: sent)
        store.breakSummaries()
        let host = HostID(rawValue: "box")
        let db = try TempleDB.inMemory()
        try db.join(sessionID: id, via: .opened, agent: .antigravity, core: SessionCore(host: host))
        let provider = RemoteSourceTests.Provider(store.exec, roots: [.antigravity: RemoteTranscriptRoot(.unset, base: nil)!])
        // The engine's timers never fire: the test moves the clock and runs
        // the due work itself, so no recheck is spent before the file mends.
        let clock = Clock()
        let engine = SessionEngine(source: RemoteSessionSource(host: host, provider: provider), database: db,
                                   now: { clock.now }, sleep: { _ in try await Task.sleep(for: .seconds(3600)) })
        let committer = FactCommitter(database: db)
        let stream = engine.snapshots()
        let loop = Task { await committer.consume(stream, retryEvery: .milliseconds(50), onSnapshot: { _ in }) }
        defer { loop.cancel(); Task { await engine.stop() } }
        await engine.start()
        try await waitUntil("the conversation's own facts") { try db.sessionState(self.id, host: host)?.startedAt == self.sent }
        XCTAssertNil(try db.sessionState(id, host: host)?.title)
        guard case .loaded? = engine.latestSnapshot?.resolutions[id] else {
            return XCTFail("\(String(describing: engine.latestSnapshot?.resolutions[id]))")
        }

        store.mendSummaries()
        try store.summary(id, title: "Replying With Only Ok", folder: "/home/u/app")
        clock.advance(SessionEngine.titleRecheckDelays[0])
        await engine.reconcileEnrichment()
        try await waitUntil("titled") { try db.sessionState(self.id, host: host)?.title == "Replying With Only Ok" }
        XCTAssertEqual(try db.sessionState(id, host: host)?.directory, "/home/u/app")
    }

    /// A clock moved by hand.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date()
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    private func waitUntil(_ what: String, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while try !condition() {
            guard Date() < deadline else { XCTFail("timed out: \(what)"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    // MARK: Identity

    /// One process in a `/proc`-style fixture: its stat (start time past the
    /// last `)`, field 22) and its open files.
    private func process(_ store: Store, pid: Int, start: Int, files: [String]) {
        let base = "proc/\(pid)"
        store.host.tree.write("\(base)/stat", "\(pid) (agy (x)) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 \(start) 0 0\n")
        _ = store.host.tree.directory("\(base)/fd")
        for (index, target) in files.enumerated() {
            try? FileManager.default.createSymbolicLink(atPath: "\(store.host.tree.path)/proc/\(pid)/fd/\(index + 3)",
                                                        withDestinationPath: target)
        }
    }

    private func identify(_ store: Store, pid: Int = 100, start: String? = "1000",
                          proc: String? = nil) async -> AntigravityRemote.IdentityAnswer {
        await AntigravityRemote.identify(proc: proc ?? store.host.tree.path + "/proc", panePID: pid, paneStart: start,
                                         socket: "/tmp/tmux-1000/temple", session: "temple-h1", using: store.exec)
    }

    func testThePanesOwnLockNamesItsConversation() async {
        let store = Store()
        let lock = "\(store.root)/presence/\(id).lock"
        process(store, pid: 100, start: 1000, files: ["/dev/null", "\(store.conversations)/\(other).db", lock])
        let found = await identify(store)
        XCTAssertEqual(found, .found(id))
        let reused = await identify(store, start: "999")
        XCTAssertEqual(reused, .inconclusive(.ended("the session's process has ended")),
                       "another process under a reused pid")
        store.host.extra["STUB_PANE_PID"] = "200"
        guard case .inconclusive(.retry) = await identify(store) else { return XCTFail("tmux names another pane") }
        store.host.extra["STUB_PANE_PID"] = "100 1"
        guard case .inconclusive(.retry) = await identify(store) else { return XCTFail("a dead pane keeps its pid") }
        store.host.extra["STUB_PANE_PID"] = "100 0"
        let live = await identify(store)
        XCTAssertEqual(live, .found(id))
    }

    func testNoLockIsNoConversationYetAndTwoAreInconclusive() async {
        let store = Store()
        process(store, pid: 100, start: 1000, files: ["/dev/null", "\(store.root)/presence/notes.txt",
                                                      "\(store.root)/presence/x/\(id).lock"])
        let none = await identify(store)
        XCTAssertEqual(none, .none)
        process(store, pid: 101, start: 1000, files: ["\(store.root)/presence/\(id).lock", "\(store.root)/presence/\(other).lock"])
        store.host.extra["STUB_PANE_PID"] = "101"
        guard case .inconclusive(.retry) = await identify(store, pid: 101) else { return XCTFail("two conversations") }
    }

    func testTheLockIsMatchedUnderTheStoresResolvedPathToo() async throws {
        let store = Store()
        // `~/.gemini` a link to elsewhere: the kernel reports the real path.
        let elsewhere = store.host.tree.directory("real-gemini").path
        try FileManager.default.moveItem(atPath: store.host.home + "/.gemini", toPath: elsewhere + "/g")
        try FileManager.default.createSymbolicLink(atPath: store.host.home + "/.gemini", withDestinationPath: elsewhere + "/g")
        let real = elsewhere + "/g/antigravity-cli/presence/\(id).lock"
        process(store, pid: 100, start: 1000, files: [real])
        let resolved = await identify(store)
        XCTAssertEqual(resolved, .found(id))
    }

    /// No `/proc` (a macOS host): `ps` pins the process and `lsof` lists its
    /// files. A real process holds a real lock.
    func testWithoutProcARealProcessHoldingALockIsIdentified() async throws {
        let store = Store()
        let lock = "\(store.root)/presence/\(id).lock"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "exec 3>>\"$1\"; exec /bin/sleep 30", "sh", lock]
        try process.run()
        defer { process.terminate(); process.waitUntilExit() }
        store.host.extra["STUB_PANE_PID"] = String(process.processIdentifier)
        var answer = AntigravityRemote.IdentityAnswer.none
        for _ in 0..<50 {
            answer = await identify(store, pid: Int(process.processIdentifier), start: nil, proc: "/nonexistent-proc")
            if answer != .none { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertEqual(answer, .found(id))
    }

    func testTheIdentityAnswerIsStrict() {
        XCTAssertEqual(AntigravityRemote.parseIdentity("found\t\(id)\n"), .found(id))
        guard case .inconclusive = AntigravityRemote.parseIdentity("found\t\(id.uppercased())\n") else { return XCTFail() }
        guard case .inconclusive = AntigravityRemote.parseIdentity("found\tnot-a-uuid\n") else { return XCTFail() }
        guard case .inconclusive = AntigravityRemote.parseIdentity("found\t\(id)\nfound\t\(other)\n") else { return XCTFail() }
        XCTAssertEqual(AntigravityRemote.parseIdentity("none\n"), .none)
        XCTAssertEqual(AntigravityRemote.parseIdentity("inconclusive\tlasting\tno lsof\n"), .inconclusive(.lasting("no lsof")))
    }

    // MARK: Through RemoteSessions

    private func sessions(_ store: Store, run: RemoteStateStore) -> RemoteSessions {
        let environment = store.host.environment
        let sessions = RemoteSessions(record: .config("box"), stateDirectory: store.host.tree.url,
                                      sshPath: "/never-execute-ssh", store: { run },
                                      resolve: { _ in .resolved(["hostname": "fixture.invalid"]) },
                                      makeExec: { _, path, _ in LocalShellExec(path: path, environment: environment) },
                                      masterCheck: { _ in true })
        sessions.procRoot = store.host.tree.path + "/proc"
        return sessions
    }

    private func pendingRun(_ run: RemoteStateStore, folder: String) throws {
        var pending = RemoteRun(handle: "a", host: .init(rawValue: "box"), agent: .antigravity, mode: .new,
                                directoryIntent: folder, sessionID: nil, recordPath: "r-a", startedAt: Date())
        pending.creation = .proven
        pending.directory = folder
        pending.okAt = 1_795_553_700
        pending.panePID = 100
        pending.paneStart = "1000"
        try run.insert(pending)
    }

    func testAPendingRunIsClaimedFromItsPanesLock() async throws {
        let store = Store()
        let run = try RemoteStateStore()
        try pendingRun(run, folder: "/home/u/app")
        let sessions = sessions(store, run: run)
        process(store, pid: 100, start: 1000, files: [])
        guard case .inconclusive(.retry) = await sessions.identify("a") else { return XCTFail("no prompt yet") }
        XCTAssertNil(try run.run("a")?.sessionID)
        process(store, pid: 100, start: 1000, files: ["\(store.root)/presence/\(id).lock"])
        let adopted = await sessions.identify("a")
        XCTAssertEqual(adopted, .adopted(id))
        XCTAssertEqual(try run.run("a")?.sessionID, id)
        XCTAssertEqual(try run.run("a")?.claim, .verified)
        let known = await sessions.identify("a")
        XCTAssertEqual(known, .known(id))
    }

    func testOnlyAgentsThatMintTheirIdsStartPending() async throws {
        let store = Store()
        let sessions = sessions(store, run: try RemoteStateStore())
        do {
            _ = try await sessions.openPending(agent: .claude, handle: nil, directory: "~/p", extraArguments: [])
            XCTFail("Claude takes the id Temple gives it")
        } catch {}
        do {
            _ = try await sessions.open(.init(agent: .antigravity, sessionID: id, mode: .new, directory: "~/p"))
            XCTFail("a new Antigravity session starts without an id")
        } catch let error as RemoteSessions.OpenError {
            XCTAssertEqual(error, .refused("A new Antigravity session starts without an id (Temple learns it later)."))
        }
        XCTAssertEqual(sessions.agentArgv(.antigravity, sessionID: id, resume: true, extra: ["--model", "x"]),
                       ["agy", "--model", "x", "--conversation", id])
        XCTAssertEqual(sessions.agentArgv(.antigravity, sessionID: nil, resume: false, extra: []), ["agy"])
    }
}

/// Builds SQLite files with the system library.
enum SQLiteFile {
    struct Failure: Error { let message: String }
    static func exec(_ path: String, _ statements: [String], whileOpen: () throws -> Void = {}) throws {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw Failure(message: "open \(path)") }
        defer { sqlite3_close(db) }
        for sql in statements {
            var error: UnsafeMutablePointer<CChar>?
            guard sqlite3_exec(db, sql, nil, nil, &error) == SQLITE_OK else {
                defer { sqlite3_free(error) }
                throw Failure(message: error.map { String(cString: $0) } ?? sql)
            }
        }
        try whileOpen()
    }
}
