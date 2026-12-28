import Foundation
import TempleCore

// A host's side of `HostSessionSource.conversation` (docs/designs/
// agent-sessions.md): the end of a Claude or Codex JSONL transcript, or an
// Antigravity conversation's last steps and its summary's status, in one
// exec over the host's connection. Asked only while a command-line caller
// waits or reads; nothing watches a host's transcripts.
enum RemoteConversation {
    /// Arguments `file from max`. Prints `conv<TAB><size><TAB><start><TAB>
    /// <read from>`, then the file's bytes from `read from` to `size`, then
    /// a newline and `done`; all of them the decoded bytes for a rollout
    /// Codex has compressed. Or `missing`, or `unreadable<TAB><why>`.
    /// `read from` is one byte before `start` (when there is one), so a start
    /// on a line boundary keeps its line.
    static let jsonlScript = RemoteTranscripts.common + "\n" + #"""
    f=$1; from=$2; max=$3
    case $from in ''|*[!0-9]*) from=0 ;; esac
    case $max in ''|*[!0-9]*) max=1048576 ;; esac
    if x=$(temple_stat "$f"); then :
    elif temple_gone "$f"; then printf 'missing\n'; exit 0
    else printf 'unreadable\tthe transcript cannot be examined\n'; exit 0; fi
    size=${x%%"$TAB"*}
    case $size in ''|*[!0-9]*) printf 'unreadable\tthe transcript has no size\n'; exit 0 ;; esac
    z=
    case $f in *.jsonl.zst) temple_decoded "$f" || { printf 'unreadable\t%s\n' "$WHY"; exit 0; }; z=1; size=$decoded ;; esac
    start=$from; [ "$start" -le "$size" ] || start=$size
    lo=$((size - max)); [ "$start" -ge "$lo" ] || start=$lo
    rf=$((start - 1)); [ "$rf" -ge 0 ] || rf=0
    printf 'conv\t%s\t%s\t%s\n' "$size" "$start" "$rf"
    if [ -n "$z" ]; then temple_unzst "$f" | tail -c +"$((rf + 1))" | head -c "$((size - rf))"
    else tail -c +"$((rf + 1))" "$f" 2>/dev/null | head -c "$((size - rf))"; fi
    printf '\ndone\n'
    """#

    /// Arguments `db summaries id from payload-limit`. Prints rows
    /// (`step<TAB>idx<TAB>type<TAB>hex payload`, `max<TAB>idx`,
    /// `start<TAB>idx` if clipped, `status<TAB>text`), then `done`.
    /// Or `missing`, `busy`, or `unreadable<TAB><why>`.
    static let antigravityScript = RemoteTranscripts.common + "\n" + AntigravityRemote.sqlite + "\n" + #"""
    f=$1; s=$2; id=$3; from=$4; lim=$5
    case $id in ''|*[!0-9a-f-]*) printf 'unreadable\tnot a conversation id\n'; exit 0 ;; esac
    case $from in ''|*[!0-9]*) from=0 ;; esac
    case $lim in ''|*[!0-9]*) lim=65536 ;; esac
    [ -n "$AGY_SQ" ] || { printf 'unreadable\t%s\n' "$NOREADER"; exit 0; }
    temple_agy_dir || { printf 'unreadable\tno temporary folder on the host\n'; exit 0; }
    if ! temple_there "$f"; then
      if temple_gone "$f"; then printf 'missing\n'; else printf 'unreadable\tthe conversation cannot be examined\n'; fi
      exit 0
    fi
    temple_read_db "$f" "SELECT 'step', idx, step_type, hex(substr(step_payload, 1, $lim)) FROM steps WHERE step_type IN (14, 15) AND idx >= $from ORDER BY idx DESC LIMIT $STEPS; SELECT 'max', max(idx) FROM steps"
    case $? in
      0) ;;
      5) printf 'busy\n'; exit 0 ;;
      *) printf 'unreadable\t%s\n' "$(printf '%s' "${AGY_ERR:-the database could not be read}" | head -n 1)"; exit 0 ;;
    esac
    # Keep the newest contiguous set of rows that fits. Always report the
    # end, even if the budget could not fit a single row.
    awk -F "$TAB" -v budget="$BUDGET" -v limit="$STEPS" '
      $1 == "step" {
        size = length($0) + 1
        if (clipped || used + size > budget) { clipped = 1; next }
        print
        used += size
        oldest = $2
        count++
      }
      $1 == "max" {
        print
        if (clipped || (limit > 0 && count == limit))
          printf "start\t%s\n", (count ? oldest : $2 + 1)
      }
    ' "$AGY_OUT" || exit 1
    # The status is optional: a summary without it (an older agy) leaves
    # the read whole, and the session's turn unknown.
    if temple_there "$s" && temple_read_db "$s" "SELECT 'status', status FROM conversation_summaries WHERE conversation_id = '$id'"; then
      n=$(wc -c < "$AGY_OUT" | tr -d ' '); [ "$n" -le 4096 ] && cat "$AGY_OUT"
    fi
    printf 'done\n'
    """#

    static let steps = 60
    static let deadline: TimeInterval = 20

    /// `steps` 0: only where the conversation ends (a `send`'s mark).
    static func antigravityProgram(budget: Int, steps: Int = steps) -> String {
        ["NOREADER=" + RemoteQuoting.quote(AntigravityRemote.noReader), "BUDGET=\(budget)", "STEPS=\(steps)"]
            .joined(separator: "\n") + "\n" + antigravityScript
    }

    enum Answer: Equatable {
        case missing
        case busy
        case unreadable(String)
        case read(ConversationRead)
    }

    /// The JSONL script's answer; nil when it is not one.
    static func parseJSONL(_ data: Data, agent: Agent) -> Answer? {
        let done = Data("\ndone\n".utf8)
        guard data.count >= done.count, data.suffix(done.count) == done else {
            return parseStatus(data)
        }
        guard let newline = data.firstIndex(of: 0x0a) else { return nil }
        let header = String(decoding: data[data.startIndex..<newline], as: UTF8.self).split(separator: "\t")
        guard header.count == 4, header[0] == "conv", let size = Int64(header[1]), let start = Int64(header[2]),
              let readFrom = Int64(header[3]) else { return parseStatus(data) }
        let body = Data(data[data.index(after: newline)..<(data.endIndex - done.count)])
        // All of it, or the end it gives is not the transcript's: a `send`
        // would take a place inside old turns for where its message starts.
        guard Int64(body.count) == size - readFrom else {
            return .unreadable("the transcript could not be read whole")
        }
        let lines: Data
        let base: Int64
        if readFrom == 0 {
            (lines, base) = (body, 0)
        } else if let aligned = ConversationFormat.alignedLines(body) {
            (lines, base) = (aligned.bytes, readFrom + Int64(aligned.skipped))
        } else {
            (lines, base) = (Data(), size)
        }
        return .read(ConversationRead(events: ConversationFormat.events(agent: agent, jsonl: lines, base: base),
                                      start: base == 0 ? 0 : start, end: readFrom + Int64(body.count),
                                      branch: ConversationFormat.branch(agent: agent, jsonl: lines)))
    }

    static func parseStatus(_ data: Data) -> Answer? {
        let text = String(decoding: data, as: UTF8.self)
        if text == "missing\n" { return .missing }
        if text == "busy\n" { return .busy }
        if text.hasPrefix("unreadable\t") {
            return .unreadable(String(text.dropFirst("unreadable\t".count)).trimmingCharacters(in: .newlines))
        }
        return nil
    }

    /// The Antigravity script's answer; nil when it is not one.
    static func parseAntigravity(_ data: Data, from: Int64) -> Answer? {
        let text = String(decoding: data, as: UTF8.self)
        guard text.hasSuffix("done\n") else { return parseStatus(data) }
        var steps: [ConversationFormat.Step] = []
        var last: Int64?
        var running: Bool?
        var start = from
        for line in text.split(separator: "\n") where line != "done" {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            switch fields.first {
            case "step":
                guard fields.count == 4, let index = Int64(fields[1]), let type = Int(fields[2]),
                      let payload = Data(hex: String(fields[3])) else { continue }
                steps.append(.init(index: index, type: type, payload: payload))
            case "max":
                last = fields.count == 2 ? Int64(fields[1]) : nil
            case "start":
                guard fields.count == 2, let oldest = Int64(fields[1]) else { return nil }
                start = oldest
            case "status":
                running = fields.count == 2 ? ConversationFormat.antigravityRunning(String(fields[1])) : nil
            default:
                return nil
            }
        }
        return .read(ConversationRead(events: ConversationFormat.events(antigravity: steps), start: start,
                                      end: (last ?? -1) + 1, running: running))
    }
}

private extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

extension RemoteTranscriptAccess {
    func conversation(_ locator: TranscriptLocator, agent: Agent, from: Int64?,
                      maxBytes: Int) async throws -> ConversationRead {
        guard !shut else { throw TranscriptReadError.transport("Temple is quitting") }
        var attempts = 0
        while true {
            let answer = try await conversationOnce(locator, agent: agent, from: from, maxBytes: maxBytes)
            switch answer {
            case .missing: throw TranscriptReadError.missing
            case .unreadable(let why): throw TranscriptReadError.unreadable(why)
            case .read(let read): return read
            case .busy:
                attempts += 1
                if attempts >= Self.attempts { throw TranscriptReadError.changedDuringRead }
            }
        }
    }

    private func conversationOnce(_ locator: TranscriptLocator, agent: Agent, from: Int64?,
                                  maxBytes: Int) async throws -> RemoteConversation.Answer {
        // An on-demand read may recover as soon as the host does.
        try await admitted(bypass: true, cancelled: TranscriptReadError.transport("the read was cancelled")) {
            TranscriptReadError.transport($0)
        }
        defer { release() }
        let context: RemoteTranscriptContext
        do { context = try await provider.transcriptContext(sessionIDs: [], refresh: false) } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        counters.update { $0.reads += 1 }
        let output: RemoteOutput
        let script: String
        let args: [String]
        let floor = max(from ?? 0, 0)
        if agent == .antigravity {
            let path = RemotePath(locator.path)
            guard let name = AntigravityFormat().name(path: locator.path), Self.isNormal(path) else {
                return .unreadable("not an Antigravity conversation")
            }
            let parts = path.bytes.split(separator: Self.slash, omittingEmptySubsequences: false)
            let summaries = RemotePath(bytes: Array(parts.dropLast(2).joined(separator: [Self.slash])))
                .appending("/conversation_summaries.db")
            // Steps are hex in the answer (twice their bytes), at most 60
            // of them: the whole response budget, so a long reply or two
            // never make the read fail. A mark (maxBytes 1) reads none.
            script = RemoteConversation.antigravityProgram(budget: responseBudget,
                                                           steps: maxBytes <= 1 ? 0 : RemoteConversation.steps)
            args = [locator.path, summaries.string, name.threadID, String(floor),
                    String(ConversationFormat.textLimit * 2)]
        } else {
            script = RemoteConversation.jsonlScript
            args = [locator.path, String(floor), String(min(maxBytes, responseBudget))]
        }
        do {
            output = try await context.exec.run(script: script, args: args, deadline: RemoteConversation.deadline)
        } catch {
            await transportFailed()
            throw TranscriptReadError.transport(error.localizedDescription)
        }
        let answer = agent == .antigravity ? RemoteConversation.parseAntigravity(output.data, from: floor)
            : RemoteConversation.parseJSONL(output.data, agent: agent)
        guard output.reachedCommand, output.status == 0, let answer else {
            await transportFailed()
            throw TranscriptReadError.transport(Self.failureLine(output, what: "the read"))
        }
        succeeded()
        return answer
    }
}
