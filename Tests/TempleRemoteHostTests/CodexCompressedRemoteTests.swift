import Foundation
import XCTest
import TempleTestSupport
@testable import TempleCore
@testable import TempleRemoteHost

/// Rollouts Codex has compressed (ADR-067) on a host: found by name, and
/// read with the host's own `zstd`, over the local `/bin/sh` stand-in.
final class CodexCompressedRemoteTests: XCTestCase {
    private let id = UUID().uuidString.lowercased()

    /// A stand-in host with `zstd` on its PATH, this Mac's own; none of the
    /// system folders on a Mac holds one.
    private func box(zstd: Bool = true) throws -> RemoteSourceTests.Box {
        let box = RemoteSourceTests.Box()
        guard zstd else { return box }
        guard let installed = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("no zstd on this Mac (brew install zstd)")
        }
        let bin = box.tree.directory("bin")
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("zstd"),
                                                   withDestinationURL: URL(fileURLWithPath: installed))
        box.path = bin.path + ":" + box.path
        return box
    }

    private func source(_ box: RemoteSourceTests.Box) -> RemoteSessionSource {
        RemoteSessionSource(host: RemoteSourceTests.host, provider: RemoteSourceTests.Provider(box.exec))
    }

    private func rollout(prompt: String = "Codex prompt", padding: Int = 0, turns: Int = 2) -> Data {
        var lines = [#"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/work/project","timestamp":"2026-10-01T10:00:00Z"}}"#]
        if padding > 0 { lines.append(#"{"type":"world_state","payload":{"blob":"\#(String(repeating: "p", count: padding))"}}"#) }
        lines.append(#"{"type":"event_msg","payload":{"type":"user_message","message":"\#(prompt)"}}"#)
        for turn in 0..<turns {
            lines.append(#"{"timestamp":"2026-10-01T10:01:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"reply \#(turn) \#(UUID().uuidString)"}]}}"#)
            lines.append(#"{"timestamp":"2026-10-01T10:01:01Z","type":"event_msg","payload":{"type":"task_complete"}}"#)
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// The plain file's path, and what Codex renames it to.
    private func plain(_ box: RemoteSourceTests.Box, stamp: String = "2026-10-01T10-00-00") -> URL {
        URL(fileURLWithPath: box.home + "/.codex/sessions/2026/10/01/rollout-\(stamp)-\(id).jsonl")
    }

    private func put(_ data: Data, _ url: URL) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_850_000)], ofItemAtPath: url.path)
    }

    private func compress(_ plain: URL) throws {
        try put(ZstdFixture.compress(try Data(contentsOf: plain)), URL(fileURLWithPath: plain.path + ".zst"))
        try FileManager.default.removeItem(at: plain)
    }

    /// The row fills with what the plain file gave, at each size the read
    /// treats differently, and `wait` and `read` see the same messages.
    func testACompressedRolloutReadsExactlyAsThePlainOne() async throws {
        for (padding, turns) in [(0, 2), (0, 500), (100_000, 500)] {
            let box = try box(), source = source(box), file = plain(box)
            let data = rollout(padding: padding, turns: turns)
            try put(data, file)
            let request = LocateRequest(id: id, agent: .codex, hint: TranscriptLocator(host: source.host, path: file.path))
            func read() async throws -> (TranscriptCandidate, TranscriptRead, [ConversationRead]) {
                let located = try await source.locate([request])
                XCTAssertEqual(located.candidates[id]?.count, 1)
                let candidate = try XCTUnwrap(located.candidates[id]?.first)
                XCTAssertEqual(candidate.role, .selected)
                let read = try await source.read(candidate.locator, agent: .codex, expecting: id, facts: true)
                XCTAssertEqual(.present(read.signature), candidate.stat, "the listing and the read stat one file alike")
                var conversations: [ConversationRead] = []
                for (from, maxBytes) in [(nil, 1), (nil, 50_000), (0, 1 << 20), (Int64(data.count - 300), 1 << 20)] as [(Int64?, Int)] {
                    conversations.append(try await source.conversation(candidate.locator, agent: .codex, from: from, maxBytes: maxBytes))
                }
                return (candidate, read, conversations)
            }
            let before = try await read()
            try compress(file)
            let after = try await read()
            XCTAssertTrue(after.0.locator.path.hasSuffix(".jsonl.zst"))
            XCTAssertEqual(after.1.identity, .verified)
            XCTAssertEqual(after.1.bytesRead, before.1.bytesRead)
            let (was, now) = (try XCTUnwrap(before.1.summary), try XCTUnwrap(after.1.summary))
            XCTAssertEqual(now.firstPrompt, "Codex prompt")
            XCTAssertEqual([now.cwd, now.firstPrompt, now.lastMessageAt, now.lastMessagePreview, now.selectionKey],
                           [was.cwd, was.firstPrompt, was.lastMessageAt, was.lastMessagePreview, was.selectionKey])
            XCTAssertEqual(now.messageCount, was.messageCount)
            XCTAssertEqual(now.lastEntryAt, was.lastEntryAt)
            XCTAssertEqual(after.2, before.2)
            XCTAssertEqual(after.2.first?.end, Int64(data.count), "places are the decoded transcript's")
        }
    }

    func testBothFilesAreOneSessionReadFromThePlainOne() async throws {
        let box = try box(), source = source(box), file = plain(box)
        try put(rollout(), file)
        try put(ZstdFixture.compress(rollout()), URL(fileURLWithPath: file.path + ".zst"))
        let located = try await source.locate([LocateRequest(id: id, agent: .codex)])
        XCTAssertEqual(located.candidates[id]?.map(\.role), [.selected, .alternate])
        XCTAssertEqual(located.candidates[id]?.first?.locator.path.hasSuffix(".jsonl"), true)
    }

    private func assertUnreadable(_ source: RemoteSessionSource, _ words: String, line: UInt = #line) async throws {
        let located = try await source.locate([LocateRequest(id: id, agent: .codex)])
        let locator = try XCTUnwrap(located.candidates[id]?.first?.locator, line: line)
        do {
            _ = try await source.read(locator, agent: .codex, expecting: id, facts: true)
            XCTFail("read it", line: line)
        } catch TranscriptReadError.unreadable(let why) { XCTAssertEqual(why, words, line: line) }
        do {
            _ = try await source.conversation(locator, agent: .codex, from: nil, maxBytes: 1 << 20)
            XCTFail("read its conversation", line: line)
        } catch TranscriptReadError.unreadable(let why) { XCTAssertEqual(why, words, line: line) }
        let found = try await source.lookup(id: id)
        XCTAssertEqual(found[.codex], .cannotTell(.unreadable(words)), "there, and why it can't be read", line: line)
    }

    /// Cut short anywhere, down to nothing, or not zstd at all: an error,
    /// never a transcript that ends early.
    func testADamagedFileIsAnErrorAndNeverAShortTranscript() async throws {
        let box = try box(), file = URL(fileURLWithPath: plain(box).path + ".zst")
        let packed = ZstdFixture.compress(rollout(turns: 5000))
        for damaged in [packed.prefix(packed.count * 3 / 4), packed.dropLast(), Data(), Data("not zstd".utf8)] {
            try put(damaged, file)
            try await assertUnreadable(source(box), RemoteTranscripts.badZstd)
        }
    }

    /// A host without `zstd` says so, and only of the files that need it.
    func testAHostWithoutZstdSaysSo() async throws {
        try XCTSkipIf(FileManager.default.isExecutableFile(atPath: "/usr/bin/zstd"), "this Mac's system has a zstd")
        let box = try box(zstd: false), source = source(box), file = plain(box)
        try put(rollout(), file)
        let located = try await source.locate([LocateRequest(id: id, agent: .codex)])
        let read = try await source.read(try XCTUnwrap(located.candidates[id]?.first).locator, agent: .codex, expecting: id, facts: true)
        XCTAssertEqual(read.summary?.firstPrompt, "Codex prompt")
        try compress(file)
        try await assertUnreadable(source, RemoteTranscripts.noZstd)
    }
}
