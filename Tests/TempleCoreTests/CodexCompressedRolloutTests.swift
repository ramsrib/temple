import CoreServices
import XCTest
import TempleTestSupport
@testable import TempleCore
@testable import TempleLocalHost

/// Rollouts Codex has compressed (`rollout-….jsonl.zst`, ADR-067) on this
/// Mac: listed, read, searched for and resumed as the plain file was, never
/// twice, never half of one, and never taken for a session that is gone.
final class CodexCompressedRolloutTests: XCTestCase {
    private var root: URL!
    private var sessions: URL { root.appendingPathComponent("sessions") }
    private var day: URL { sessions.appendingPathComponent("2026/10/01") }
    private var store: CodexSessionStore { CodexSessionStore(root: root) }
    private var observers: [Task<Void, Never>] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/temple-codex-zst-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
    }

    override func tearDown() {
        observers.forEach { $0.cancel() }
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    // MARK: Fixtures

    private func uuid() -> String { UUID().uuidString.lowercased() }

    private func name(_ id: String, stamp: String = "2026-10-01T10-00-00", rollout: String? = nil) -> String {
        "rollout-\(stamp)-\(id)\(rollout.map { "_" + $0 } ?? "").jsonl"
    }

    /// A rollout as codex 0.179 writes one: line types Temple has no use for
    /// among the ones it reads, `padding` bytes of them before the prompt,
    /// and `turns` replies after it.
    private func rollout(_ id: String, prompt: String = "Fix the build", padding: Int = 0, turns: Int = 3) -> Data {
        var lines = [#"{"timestamp":"2026-10-01T10:00:00Z","type":"session_meta","payload":{"id":"\#(id)","cwd":"/work/project","timestamp":"2026-10-01T10:00:00Z","originator":"codex-tui"}}"#,
                     #"{"timestamp":"2026-10-01T10:00:00Z","type":"world_state","payload":{"state":{"role":"user"}}}"#]
        if padding > 0 {
            lines.append(#"{"timestamp":"2026-10-01T10:00:00Z","type":"world_state","payload":{"blob":"\#(String(repeating: "p", count: padding))"}}"#)
        }
        lines.append(#"{"timestamp":"2026-10-01T10:00:01Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(prompt)"}]}}"#)
        for turn in 0..<turns {
            lines.append(#"{"timestamp":"2026-10-01T10:01:00Z","type":"token_usage_record","payload":{"total":\#(turn)}}"#)
            lines.append(#"{"timestamp":"2026-10-01T10:01:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"reply \#(turn) \#(uuid())"}]}}"#)
            lines.append(#"{"timestamp":"2026-10-01T10:01:01Z","type":"event_msg","payload":{"type":"task_complete"}}"#)
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    private let written = Date(timeIntervalSince1970: 1_790_850_000)

    /// Written with one modification time: Codex keeps the plain file's.
    @discardableResult
    private func put(_ data: Data, _ name: String) throws -> URL {
        let url = day.appendingPathComponent(name)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: url.path)
        return url
    }

    /// What Codex does to a cold rollout: the compressed file appears whole
    /// beside the plain one, which then goes.
    @discardableResult
    private func compress(_ plain: URL) throws -> URL {
        let url = try put(ZstdFixture.compress(try Data(contentsOf: plain)), plain.lastPathComponent + ".zst")
        try FileManager.default.removeItem(at: plain)
        return url
    }

    private func source(debounce: TimeInterval = 0.01, monitor: Bool = false) -> LocalSessionSource {
        LocalSessionSource(stores: [store], debounceInterval: debounce, monitorChanges: monitor)
    }

    private func catalog(_ source: LocalSessionSource) async throws -> (rows: [TranscriptSummary], events: [CatalogBatch]) {
        var events: [CatalogBatch] = []
        for try await batch in source.catalog(CatalogQuery(agents: [.codex])) { events.append(batch) }
        return (events.flatMap { batch -> [TranscriptSummary] in
            if case .sessions(let rows, _, _) = batch { return rows }
            return []
        }, events)
    }

    private func moved(_ summary: TranscriptSummary?, to url: URL) throws -> TranscriptSummary {
        let s = try XCTUnwrap(summary)
        return TranscriptSummary(id: s.id, agent: s.agent, locator: TranscriptLocator(localURL: url), modifiedAt: s.modifiedAt,
                                 cwd: s.cwd, firstPrompt: s.firstPrompt, createdAt: s.createdAt, lastEntryAt: s.lastEntryAt,
                                 lastMessageAt: s.lastMessageAt, gitBranch: s.gitBranch, model: s.model,
                                 messageCount: s.messageCount, lastMessagePreview: s.lastMessagePreview,
                                 originator: s.originator, laterPromptHint: s.laterPromptHint, selectionKey: s.selectionKey)
    }

    // MARK: The archive sweep

    /// The sweep archives on `proveAbsent`. A rollout Codex compressed is
    /// still a file named for its session, whenever in the proof it happens;
    /// a session with no file at all is proven gone by the same listing, so
    /// this is not a proof that never proves.
    func testCompressingARolloutIsNeverProofThatItsSessionIsGone() async throws {
        let compressed = uuid(), during = uuid(), gone = uuid()
        try compress(try put(rollout(compressed), name(compressed)))
        let plain = try put(rollout(during), name(during))
        let source = source(monitor: true)
        let changes = source.changes()
        observers.append(Task { do { for try await _ in changes {} } catch {} })
        let deadline = Date().addingTimeInterval(3)
        while !source.isMonitoring, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }

        var proof = AbsenceProof.unproven
        for _ in 0..<20 where !proof.quiescent {
            try await Task.sleep(for: .milliseconds(100))
            proof = await source.proveAbsent(ids: [compressed, during, gone], agent: .codex)
        }
        XCTAssertTrue(proof.proves(gone), "a session with no file is proven gone")
        XCTAssertFalse(proof.proves(compressed), "its file was renamed, not removed")
        XCTAssertFalse(proof.proves(during))

        // Compressed while a proof runs: the listing saw one name, the disk
        // now has the other.
        source.proofHook = { _ = try? self.compress(plain) }
        proof = await source.proveAbsent(ids: [during], agent: .codex)
        source.proofHook = nil
        XCTAssertFalse(proof.proves(during))
        XCTAssertTrue(FileManager.default.fileExists(atPath: plain.path + ".zst"), "it was compressed during the proof")
    }

    /// The same for the next form Codex invents: a file named like a rollout
    /// that this build can't place makes the listing prove nothing. What
    /// Codex is known to leave beside its rollouts does not.
    func testARolloutInAnUnknownFormMakesTheListingProveNothing() throws {
        try put(rollout(uuid()), name(uuid()))
        try put(ZstdFixture.compress(rollout(uuid())), name(uuid()) + ".zst")
        XCTAssertTrue(try store.enumerateSessionFilesAudited().exhaustive)
        try put(Data("{}".utf8), "rollout-2025-04-19-\(uuid()).json")
        try put(Data("half".utf8), "rollout-compress-locked-x1y2.tmp")
        try put(Data("half".utf8), name(uuid()) + ".zst.compress.1.0.tmp")
        XCTAssertTrue(try store.enumerateSessionFilesAudited().exhaustive, "old and unfinished files are known")
        let unknown = try put(Data("?".utf8), name(uuid()) + ".br")
        let listing = try store.enumerateSessionFilesAudited()
        XCTAssertFalse(listing.exhaustive)
        XCTAssertFalse(listing.files.map(\.lastPathComponent).contains(unknown.lastPathComponent), "and it is not listed")
    }

    // MARK: Listing

    /// History's rows and every fact in them are what the plain file gave,
    /// at each size the reads treat differently: a whole head, a head and a
    /// tail, and a prompt only a wider head reaches.
    func testACompressedRolloutListsExactlyAsThePlainOne() async throws {
        for (padding, turns) in [(0, 3), (0, 600), (100_000, 600)] {
            let id = uuid()
            let plain = try put(rollout(id, padding: padding, turns: turns), name(id))
            let before = try await catalog(source()).rows.first { $0.id == id }
            XCTAssertEqual(before?.firstPrompt, "Fix the build")
            let file = try compress(plain)
            let read = try await catalog(source())
            XCTAssertEqual(read.rows.filter { $0.id == id }, [try moved(before, to: file)], "\(padding) \(turns)")
            XCTAssertEqual(store.loadSummary(at: file), try moved(before, to: file))
            XCTAssertEqual(read.events.last?.provesNoTranscript(id: id, agent: .codex), false)
        }
    }

    /// Both files are there for a moment. The session is listed once, from
    /// the plain one; past it (gone between the listing and the read) the
    /// compressed one is the same session, ahead of an older rollout.
    func testBothFilesAreOneSessionReadFromThePlainOne() async throws {
        let id = uuid()
        let plain = try put(rollout(id, prompt: "The plain one"), name(id))
        let packed = try put(ZstdFixture.compress(rollout(id, prompt: "The compressed one")), name(id) + ".zst")
        let older = try put(rollout(id), name(id, stamp: "2026-10-01T09-00-00"))
        let source = source()
        let rows = try await catalog(source).rows
        XCTAssertEqual(rows.map(\.firstPrompt), ["The plain one"])
        XCTAssertEqual(rows.first?.locator.path, plain.path)

        try FileManager.default.removeItem(at: older)
        XCTAssertEqual(store.loadSummaries().map(\.firstPrompt), ["The plain one"])

        let format = CodexFormat()
        for listed in [[plain.path, packed.path, older.path], [older.path, packed.path, plain.path]] {
            XCTAssertEqual(TranscriptCandidates.assign(id: id, format: format, listed: listed, hint: nil),
                           [.init(path: plain.path, role: .selected), .init(path: packed.path, role: .alternate),
                            .init(path: older.path, role: .alternate)])
        }
    }

    /// A revert Codex compressed is still the rollout it would resume.
    func testACompressedRevertOutranksAnOlderPlainRollout() async throws {
        let id = uuid()
        try put(rollout(id, prompt: "Before the revert"), name(id))
        let revert = try compress(try put(rollout(id, prompt: "After it"), name(id, stamp: "2026-10-01T11-00-00", rollout: uuid())))
        let rows = try await catalog(source()).rows
        XCTAssertEqual(rows.map(\.locator.path), [revert.path])
        XCTAssertEqual(rows.first?.firstPrompt, "After it")
    }

    // MARK: Lookup, resume and reading

    /// A row remembers the plain path. Once Codex compresses the file the
    /// session is found under its new name, by the running source's own
    /// events, and opening it by its id finds it too.
    func testARowThatRecordedThePlainPathFindsTheCompressedFile() async throws {
        let id = uuid()
        let plain = try put(rollout(id), name(id))
        let source = source()
        let changes = source.changes()
        observers.append(Task { do { for try await _ in changes {} } catch {} })
        let hint = TranscriptLocator(localURL: plain)
        var located = try await source.locate([LocateRequest(id: id, agent: .codex, hint: hint)])
        XCTAssertEqual(located.candidates[id]?.map(\.locator.path), [plain.path])

        let file = try compress(plain)
        source.reconcileEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile))
        source.reconcileEvent(path: plain.path, flags: UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile))
        let deadline = Date().addingTimeInterval(3)
        repeat {
            try await Task.sleep(for: .milliseconds(20))
            located = try await source.locate([LocateRequest(id: id, agent: .codex, hint: hint)])
        } while located.candidates[id]?.map(\.locator.path) != [file.path] && Date() < deadline
        let candidate = try XCTUnwrap(located.candidates[id]?.first)
        XCTAssertEqual(candidate.locator.path, file.path)
        XCTAssertEqual(candidate.role, .selected)
        XCTAssertEqual(source.metrics.enumerations, 1, "found from the events, not another listing")

        let read = try await source.read(candidate.locator, agent: .codex, expecting: id, facts: true)
        XCTAssertEqual(read.identity, .verified)
        XCTAssertEqual(read.summary?.firstPrompt, "Fix the build")
        XCTAssertEqual(read.summary?.cwd, "/work/project")
        XCTAssertEqual(.present(read.signature), candidate.stat, "a signature is the file's own")
        let found = try await source.lookup(id: id)
        XCTAssertEqual(found[.codex], .found(candidate.locator, directory: "/work/project"))
        XCTAssertEqual(try store.adoptionHeader(at: file)?.id, id)
    }

    /// `wait` and `read` see the same messages at the same places, wherever
    /// they begin: a place taken in the plain file is good in the other.
    func testAConversationReadsTheSameFromEitherFile() throws {
        let id = uuid()
        let data = rollout(id, turns: 400)
        let plain = try put(data, name(id)), packed = try put(ZstdFixture.compress(data), name(id) + ".zst")
        let line = try XCTUnwrap(data.firstIndex(of: 0x0a)) + 1
        for from in [nil, 0, 1, line, data.count - 700, data.count, data.count + 9] {
            for maxBytes in [1, 999, 100_000, 10_000_000] {
                let read = try LocalConversation.jsonl(packed, agent: .codex, from: from.map(Int64.init), maxBytes: maxBytes)
                XCTAssertEqual(read, try LocalConversation.jsonl(plain, agent: .codex, from: from.map(Int64.init), maxBytes: maxBytes),
                               "from \(String(describing: from)), \(maxBytes) bytes")
                XCTAssertEqual(read.end, Int64(data.count))
            }
        }
    }

    // MARK: Cut short

    /// Half a compressed file decodes to a good-looking shorter transcript.
    /// It is an error everywhere, it never gives way to an older rollout,
    /// and it matters not at all while the plain file is there.
    func testATruncatedFileIsAnErrorAndNeverAShortTranscript() async throws {
        let id = uuid()
        let data = rollout(id, turns: 5000), packed = ZstdFixture.compress(data)
        let file = try put(packed.prefix(packed.count * 3 / 4), name(id) + ".zst")
        let handle = try FileHandle(forReadingFrom: file)
        XCTAssertFalse(try ZstdFile.head(handle.fileDescriptor, maxBytes: 65_536).isEmpty, "its start does decode")
        try handle.close()

        let source = source()
        let rows = try await catalog(source)
        XCTAssertEqual(rows.rows, [])
        XCTAssertEqual(rows.events.last?.provesNoTranscript(id: id, agent: .codex), false, "but there is a file")
        XCTAssertNil(store.loadSummary(at: file))
        XCTAssertEqual(store.catalogReader()(file), .failed, "never kept as read")
        let locator = TranscriptLocator(localURL: file)
        do {
            _ = try await source.read(locator, agent: .codex, expecting: id, facts: true)
            XCTFail("read a file cut short")
        } catch TranscriptReadError.unreadable(let why) { XCTAssertEqual(why, ZstdError.unreadable) }
        do {
            _ = try await source.conversation(locator, agent: .codex, from: nil, maxBytes: 1 << 20)
            XCTFail("read a conversation cut short")
        } catch TranscriptReadError.unreadable(let why) { XCTAssertEqual(why, ZstdError.unreadable) }
        let found = try await source.lookup(id: id)
        XCTAssertEqual(found[.codex], .cannotTell(.unreadable(ZstdError.unreadable)))

        try put(rollout(id, prompt: "An older rollout"), name(id, stamp: "2026-10-01T09-00-00"))
        let withOlder = try await catalog(self.source()).rows
        XCTAssertEqual(withOlder, [])
        try put(data, name(id))
        let withPlain = try await catalog(self.source()).rows
        XCTAssertEqual(withPlain.map(\.firstPrompt), ["Fix the build"])
    }

    // MARK: The decoder

    private func decoded(_ file: Data) throws -> Data { try ZstdFile.contents(of: try put(file, "decoder.zst")) }

    func testTheDecoderReturnsEveryByteOrThrows() throws {
        // Sizes on and around the library's own 128 KiB buffers, where the
        // last piece of a frame is easy to lose or to wait for in vain.
        for size in [0, 1, 131_071, 131_072, 131_073, 262_144, 3_000_000] {
            for data in [Data(repeating: 0x61, count: size), Data((0..<size).map { _ in UInt8.random(in: 0...255) })] {
                let file = ZstdFixture.compress(data)
                XCTAssertEqual(try decoded(file), data, "\(size)")
                XCTAssertEqual(try decoded(file + file), data + data, "two frames of \(size)")
                for cut in Set([1, 4, file.count / 2, file.count - 1]) where cut < file.count {
                    XCTAssertThrowsError(try decoded(file.prefix(cut)), "\(size) cut at \(cut)") {
                        XCTAssertEqual($0 as? ZstdError, .truncated)
                    }
                }
                let url = try put(file, "decoder.zst")
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                XCTAssertEqual(try ZstdFile.ends(handle.fileDescriptor, head: 1000, tail: 70_000),
                               .init(head: data.prefix(1000), tail: data.suffix(70_000), size: size))
            }
        }
        XCTAssertThrowsError(try decoded(Data()), "an empty file") { XCTAssertEqual($0 as? ZstdError, .truncated) }
        XCTAssertThrowsError(try decoded(Data("plain text, not zstd".utf8))) {
            guard case .corrupt = $0 as? ZstdError else { return XCTFail("\($0)") }
        }
    }

    // MARK: Usage

    /// The meter's fallback reads the newest rollout with a limit in it;
    /// after a week away from Codex that is a compressed one.
    func testTheUsageSnapshotReadsACompressedRollout() throws {
        func limits(_ percent: Int) -> Data {
            Data(#"{"type":"event_msg","payload":{"type":"token_count","rate_limits":{"primary":{"used_percent":\#(percent),"window_minutes":300}}}}"#.utf8)
        }
        let packed = ZstdFixture.compress(limits(42))
        try put(packed, name(uuid()) + ".zst")
        XCTAssertEqual(CodexUsageReader.read(sessionsRoot: sessions)?.fiveHour?.pct, 42)
        let newer = try put(packed.dropLast(3), name(uuid(), stamp: "2026-10-01T12-00-00") + ".zst")
        try FileManager.default.setAttributes([.modificationDate: written.addingTimeInterval(60)], ofItemAtPath: newer.path)
        XCTAssertEqual(CodexUsageReader.read(sessionsRoot: sessions)?.fiveHour?.pct, 42, "a damaged one is passed over")
    }
}
