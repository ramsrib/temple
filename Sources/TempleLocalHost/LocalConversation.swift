import Darwin
import Foundation
import TempleCore

// This Mac's side of `HostSessionSource.conversation`: the end of a Claude
// or Codex JSONL file, or an Antigravity conversation's last steps and its
// summary row. Reads only; nothing here watches or keeps anything.
extension LocalSessionSource {
    public func conversation(_ locator: TranscriptLocator, agent: Agent, from: Int64?,
                             maxBytes: Int) async throws -> ConversationRead {
        guard locator.host == host else {
            throw TranscriptReadError.unreadable("not a \(agent.displayName) transcript on this Mac")
        }
        let url = locator.localURL ?? URL(fileURLWithPath: locator.path)
        let summaries = antigravityStore?.summariesFile
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    if agent == .antigravity {
                        guard let summaries else { throw TranscriptReadError.unreadable("no Antigravity store on this Mac") }
                        return try LocalConversation.antigravity(url, summaries: summaries, from: from, maxBytes: maxBytes)
                    }
                    return try LocalConversation.jsonl(url, agent: agent, from: from, maxBytes: maxBytes)
                })
            }
        }
    }
}

enum LocalConversation {
    static func jsonl(_ url: URL, agent: Agent, from: Int64?, maxBytes: Int) throws -> ConversationRead {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else {
            if errno == ENOENT { throw TranscriptReadError.missing }
            throw TranscriptReadError.unreadable(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw TranscriptReadError.unreadable("not a regular file")
        }
        if CodexFormat.isCompressed(path: url.path) {
            return try compressed(fd, agent: agent, from: from, maxBytes: maxBytes)
        }
        let size = Int64(info.st_size)
        let wanted = min(max(from ?? 0, 0), size)
        let start = max(wanted, size - Int64(maxBytes))
        // One byte before the start, so a start on a line boundary keeps
        // its line (`alignedLines`).
        let readFrom = max(start - 1, 0)
        let length = Int(size - readFrom)
        var data = Data(count: length)
        var failure: Int32 = 0
        let count = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            var done = 0
            while done < length {
                let n = pread(fd, base + done, length - done, off_t(readFrom) + off_t(done))
                if n < 0, errno == EINTR { continue }
                if n < 0 { failure = errno; break }
                if n == 0 { break }
                done += n
            }
            return done
        }
        // A read that failed or came up short gives no end: a `send` would
        // take a place inside old turns for where its message starts.
        if failure != 0 { throw TranscriptReadError.unreadable(String(cString: strerror(failure))) }
        if count < length { throw TranscriptReadError.unreadable("the transcript changed while it was read") }
        data.count = count
        return read(data, agent: agent, readFrom: readFrom, start: start, size: size)
    }

    /// The same read of a rollout Codex has compressed. Positions are the
    /// decoded bytes', so a place taken before Codex compressed the file, or
    /// restored it to write to it, is still that place.
    private static func compressed(_ fd: Int32, agent: Agent, from: Int64?, maxBytes: Int) throws -> ConversationRead {
        let ends: ZstdFile.Ends
        do { ends = try ZstdFile.ends(fd, head: 0, tail: max(maxBytes, 0) + 1) } catch {
            throw TranscriptReadError.unreadable(error.localizedDescription)
        }
        let size = Int64(ends.size)
        let start = max(min(max(from ?? 0, 0), size), size - Int64(maxBytes))
        let readFrom = max(start - 1, 0)
        return read(Data(ends.tail.suffix(Int(size - readFrom))), agent: agent, readFrom: readFrom, start: start, size: size)
    }

    /// The events in `data`, a transcript's bytes from `readFrom` to its end.
    private static func read(_ data: Data, agent: Agent, readFrom: Int64, start: Int64, size: Int64) -> ConversationRead {
        let lines: Data
        let base: Int64
        if readFrom == 0 {
            (lines, base) = (data, 0)
        } else if let aligned = ConversationFormat.alignedLines(data) {
            (lines, base) = (aligned.bytes, readFrom + Int64(aligned.skipped))
        } else {
            (lines, base) = (Data(), size)
        }
        return ConversationRead(events: ConversationFormat.events(agent: agent, jsonl: lines, base: base),
                                start: base == 0 ? 0 : start, end: readFrom + Int64(data.count),
                                branch: ConversationFormat.branch(agent: agent, jsonl: lines))
    }

    /// The most steps one read takes, newest first.
    static let stepLimit = 200

    static func antigravity(_ url: URL, summaries: URL, from: Int64?, maxBytes: Int) throws -> ConversationRead {
        guard let id = AntigravityFormat().name(path: url.path)?.threadID else {
            throw TranscriptReadError.unreadable("not an Antigravity conversation")
        }
        let floor = max(from ?? 0, 0)
        let rows: [[ReadOnlySQLite.Value]]
        let last: Int64?
        do {
            let results = try ReadOnlySQLite.read(url, [
                .init(sql: """
                    SELECT idx, step_type, substr(step_payload, 1, \(ConversationFormat.textLimit * 2)) FROM steps
                    WHERE step_type IN (14, 15) AND idx >= ? ORDER BY idx DESC LIMIT \(stepLimit)
                    """, arguments: [String(floor)]),
                .init(sql: "SELECT max(idx) FROM steps"),
            ])
            rows = results[0]
            last = results[1].first?.first?.integer
        } catch let error as POSIXError where error.code == .ENOENT {
            throw TranscriptReadError.missing
        } catch {
            throw TranscriptReadError.unreadable(error.localizedDescription)
        }
        var steps: [ConversationFormat.Step] = []
        var used = 0
        for row in rows where row.count == 3 {
            guard let index = row[0].integer, let type = row[1].integer else { continue }
            let payload = row[2].blob ?? Data()
            used += payload.count
            if used > maxBytes, !steps.isEmpty { break }
            steps.append(.init(index: index, type: Int(type), payload: payload))
        }
        let start = steps.count == rows.count && rows.count < stepLimit ? floor : (steps.map(\.index).min() ?? floor)
        var running: Bool?
        if let status = try? ReadOnlySQLite.read(summaries, [.init(
            sql: "SELECT status FROM conversation_summaries WHERE conversation_id = ?", arguments: [id])])[0]
            .first?.first?.text {
            running = ConversationFormat.antigravityRunning(status)
        }
        return ConversationRead(events: ConversationFormat.events(antigravity: steps), start: start,
                                end: (last ?? -1) + 1, running: running)
    }
}
