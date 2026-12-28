import Foundation

// What a session said, read from its transcript for the command line's
// `wait` and `read` (docs/designs/agent-sessions.md): a person's messages,
// the agent's replies, and where each turn ended. The same reading for
// every host; a source supplies the bytes (`HostSessionSource.conversation`).
//
// Measured 2026-12-17 (Claude Code 2.1.352, Codex 0.179.0, agy 1.6.0):
// - Claude: a person's message is a `user` record with `origin.kind`
//   `human` (older builds have no `origin`: a text record that looks typed),
//   or an `attachment` of type `queued_command` (a message sent while a turn
//   ran, read at its next step). A turn ends with a `system` record
//   `turn_duration`; an interrupted one with a `user` record whose text
//   starts `[Request interrupted`. A turn Claude starts by itself (a
//   finished background shell) begins with `origin.kind`
//   `task-notification`: no one's message.
// - Codex: a person's message is a `response_item` `message` with role
//   `user` that is not a block Codex injects (AGENTS.md,
//   `<environment_context>`); replies are role `assistant`. A turn ends
//   with `event_msg` `task_complete` or `turn_aborted`.
// - agy: steps of type 14 (the person's input, field 19.2) and 15 (a
//   reply, field 20.1); the conversation's summary row says whether a turn
//   runs (`status`).

/// One thing a transcript records that `wait` and `read` care about.
public struct ConversationEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// What a person (or a caller of `send`) typed.
        case message
        /// The agent's reply text.
        case reply
        /// A turn ended: finished or interrupted.
        case turnEnd
        /// A turn the agent began by itself (Claude, on a background
        /// task's end): no one's message, but it is working again.
        case agentTurn
    }

    public var kind: Kind
    public var text: String
    public var at: Date?
    /// Where it is in the transcript: the byte offset its line starts at,
    /// or (agy) its step's index.
    public var position: Int64

    public init(kind: Kind, text: String = "", at: Date? = nil, position: Int64) {
        self.kind = kind; self.text = text; self.at = at; self.position = position
    }
}

/// The end of a transcript as one read saw it.
public struct ConversationRead: Equatable, Sendable {
    public var events: [ConversationEvent]
    /// Where the read began; nothing before it was read.
    public var start: Int64
    /// The transcript's end when read: its size, or (agy) one past the last
    /// step's index. A position taken now (`send`) is compared with later
    /// events' positions.
    public var end: Int64
    /// agy: whether its summary says a turn is running; nil for the others,
    /// and when agy wrote no summary yet.
    public var running: Bool?
    /// The git branch last recorded in what was read; nil when none was.
    public var branch: String?

    public init(events: [ConversationEvent], start: Int64, end: Int64, running: Bool? = nil, branch: String? = nil) {
        self.events = events; self.start = start; self.end = end; self.running = running; self.branch = branch
    }
}

public enum ConversationFormat {
    /// The most of one message or reply kept; longer text ends with "…".
    public static let textLimit = 64 * 1024

    /// The git branch on the last record that names one: Claude writes it on
    /// every record, Codex once, in the session's first.
    public static func branch(agent: Agent, jsonl data: Data) -> String? {
        let mark = Data((agent == .claude ? "\"gitBranch\"" : "\"session_meta\"").utf8)
        guard agent != .antigravity else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: mark) != nil {
            guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            let payload = record["payload"] as? [String: Any]
            let branch = agent == .claude ? record["gitBranch"] : (payload?["git"] as? [String: Any])?["branch"]
            if let branch = branch as? String, !branch.isEmpty { return branch }
        }
        return nil
    }

    /// The events in JSONL bytes that start at `base` in the file. `data`
    /// starts at a line boundary; a last line without its newline is still
    /// being written and is not read.
    public static func events(agent: Agent, jsonl data: Data, base: Int64) -> [ConversationEvent] {
        var events: [ConversationEvent] = []
        var lineStart = data.startIndex
        for index in data.indices where data[index] == 0x0a {
            defer { lineStart = data.index(after: index) }
            guard index > lineStart else { continue }
            let position = base + Int64(data.distance(from: data.startIndex, to: lineStart))
            let line = data[lineStart..<index]
            guard let object = TranscriptText.jsonObject(Data(line)) else { continue }
            switch agent {
            case .claude: events += claude(object, position: position)
            case .codex: events += codex(object, position: position)
            case .antigravity: break
            }
        }
        return events
    }

    /// The bytes of `data` from the first line that starts in it: `data`
    /// begins one byte before the wanted start, so a start that is a line
    /// boundary keeps its line. Returns the line-aligned bytes and the
    /// offset (from `data`'s start) they begin at; nil when no line starts.
    public static func alignedLines(_ data: Data) -> (bytes: Data, skipped: Int)? {
        guard let newline = data.firstIndex(of: 0x0a) else { return nil }
        let start = data.index(after: newline)
        return (Data(data[start...]), data.distance(from: data.startIndex, to: start))
    }

    // MARK: Claude

    static func claude(_ object: [String: Any], position: Int64) -> [ConversationEvent] {
        let at = TranscriptText.parseDate(object["timestamp"] as? String)
        switch object["type"] as? String {
        case "user":
            guard object["isMeta"] as? Bool != true, object["isSidechain"] as? Bool != true,
                  let message = object["message"] as? [String: Any] else { return [] }
            let text = claudeText(message["content"])
            if text.hasPrefix("[Request interrupted") {
                return [ConversationEvent(kind: .turnEnd, text: "interrupted", at: at, position: position)]
            }
            let human: Bool
            if let origin = object["origin"] as? [String: Any] {
                if (origin["kind"] as? String) == "task-notification" {
                    return [ConversationEvent(kind: .agentTurn, at: at, position: position)]
                }
                human = (origin["kind"] as? String) == "human"
            } else {
                // Older builds: a typed prompt, never a tool's result.
                human = !claudeHasToolResult(message["content"]) && ClaudeFormat.isLikelyHumanPrompt(text)
            }
            guard human, !text.isEmpty else { return [] }
            return [ConversationEvent(kind: .message, text: clipped(text), at: at, position: position)]
        case "attachment":
            guard let attachment = object["attachment"] as? [String: Any],
                  (attachment["type"] as? String) == "queued_command",
                  ((attachment["origin"] as? [String: Any])?["kind"] as? String).map({ $0 == "human" }) ?? true,
                  let prompt = attachment["prompt"] as? String, !prompt.isEmpty else { return [] }
            return [ConversationEvent(kind: .message, text: clipped(prompt), at: at, position: position)]
        case "assistant":
            guard object["isSidechain"] as? Bool != true, let message = object["message"] as? [String: Any],
                  let blocks = message["content"] as? [[String: Any]] else { return [] }
            let text = blocks.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            return [ConversationEvent(kind: .reply, text: clipped(text), at: at, position: position)]
        case "system":
            guard (object["subtype"] as? String) == "turn_duration" else { return [] }
            return [ConversationEvent(kind: .turnEnd, at: at, position: position)]
        default:
            return []
        }
    }

    /// A Claude message's text: the string, or its text blocks joined.
    static func claudeText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        guard let blocks = content as? [[String: Any]] else { return "" }
        return blocks.filter { ($0["type"] as? String) == "text" }.compactMap { $0["text"] as? String }
            .joined(separator: "\n")
    }

    static func claudeHasToolResult(_ content: Any?) -> Bool {
        (content as? [[String: Any]])?.contains { ($0["type"] as? String) == "tool_result" } ?? false
    }

    // MARK: Codex

    static func codex(_ object: [String: Any], position: Int64) -> [ConversationEvent] {
        let at = TranscriptText.parseDate(object["timestamp"] as? String)
        guard let payload = object["payload"] as? [String: Any] else { return [] }
        switch (object["type"] as? String, payload["type"] as? String) {
        case ("response_item", "message"):
            let blocks = payload["content"] as? [[String: Any]] ?? []
            let texts = blocks.compactMap { $0["text"] as? String }
            switch payload["role"] as? String {
            case "user":
                let typed = texts.filter { !codexInjected($0) }
                let text = typed.joined(separator: "\n")
                guard !typed.isEmpty, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
                return [ConversationEvent(kind: .message, text: clipped(text), at: at, position: position)]
            case "assistant":
                let text = texts.joined(separator: "\n")
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
                return [ConversationEvent(kind: .reply, text: clipped(text), at: at, position: position)]
            default:
                return []
            }
        case ("event_msg", "task_complete"):
            return [ConversationEvent(kind: .turnEnd, at: at, position: position)]
        case ("event_msg", "turn_aborted"):
            return [ConversationEvent(kind: .turnEnd, text: (payload["reason"] as? String) ?? "aborted", at: at,
                                      position: position)]
        default:
            return []
        }
    }

    /// The user-role blocks Codex writes itself (measured on 0.179 across
    /// 60 rollouts: `<environment_context>` and the AGENTS.md block; older
    /// builds wrapped AGENTS.md in `<user_instructions>`). Narrower than the
    /// title reader's rule: a caller's `<task>…</task>` is a message.
    static func codexInjected(_ text: String) -> Bool {
        let trimmed = text.drop { $0.isWhitespace }
        if trimmed.hasPrefix("# AGENTS.md instructions") { return true }
        return ["<environment_context>", "<user_instructions>", "<user_shell_command>", "<turn_aborted>"]
            .contains { trimmed.hasPrefix($0) }
    }

    // MARK: Antigravity

    /// One `steps` row: its index, its type and its payload (protobuf).
    public struct Step: Equatable, Sendable {
        public var index: Int64
        public var type: Int
        public var payload: Data
        public init(index: Int64, type: Int, payload: Data) { self.index = index; self.type = type; self.payload = payload }
    }

    /// The person's inputs (type 14) and the replies (type 15), in order.
    public static func events(antigravity steps: [Step]) -> [ConversationEvent] {
        steps.sorted { $0.index < $1.index }.compactMap { step in
            switch step.type {
            case 14:
                guard let input = AntigravityFormat.userStep(step.payload.base64EncodedString()),
                      let text = input.text, !text.isEmpty else { return nil }
                return ConversationEvent(kind: .message, text: clipped(text), at: input.at, position: step.index)
            case 15:
                guard let reply = antigravityReply(step.payload), let text = reply.text,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return ConversationEvent(kind: .reply, text: clipped(text), at: reply.at, position: step.index)
            default:
                return nil
            }
        }
    }

    /// A reply step's payload: field 20 (the reply), whose field 1 is the
    /// text; field 5.1 the time.
    static func antigravityReply(_ payload: Data) -> (text: String?, at: Date?)? {
        guard let fields = Protobuf.fields(payload) else { return nil }
        var text: String?
        var at: Date?
        for field in fields {
            switch (field.number, field.value) {
            case (20, .bytes(let reply)):
                if text == nil, let inner = Protobuf.fields(reply) {
                    for f in inner where f.number == 1 {
                        if case .bytes(let raw) = f.value { text = String(data: raw, encoding: .utf8); break }
                    }
                }
            case (5, .bytes(let meta)):
                if at == nil, let inner = Protobuf.fields(meta) {
                    for f in inner where f.number == 1 {
                        if case .bytes(let stamp) = f.value { at = Protobuf.timestamp(stamp); break }
                    }
                }
            default: break
            }
        }
        return (text, at)
    }

    /// agy's summary `status`: running or not; nil when it says neither.
    public static func antigravityRunning(_ status: String) -> Bool? {
        if status.hasSuffix("_RUNNING") { return true }
        if status.hasSuffix("_IDLE") { return false }
        return nil
    }

    static func clipped(_ text: String) -> String {
        guard text.utf8.count > textLimit else { return text }
        var cut = text.utf8.prefix(textLimit)
        while String(cut) == nil { cut = cut.dropLast() }
        return String(cut)! + "…"
    }
}

/// Whether a session has stopped, by its transcript alone.
public enum ConversationProgress {
    public struct Verdict: Equatable, Sendable {
        /// A turn ended after the awaited message (or nothing is awaited and
        /// the agent is at rest).
        public var stopped: Bool
        /// The agent's replies after the awaited message, up to the turn end
        /// that answered it, oldest first.
        public var replies: [ConversationEvent]
        /// The read began after the awaited message: replies before its
        /// start are not in `replies`.
        public var clipped = false
        /// Where the awaited message was seen: kept by the caller, so a
        /// later read that begins after it still knows it was there.
        public var messageAt: Int64?
    }

    /// The rule: the caller's `expecting` messages are the first that many
    /// after the mark (where the transcript ended when the first of them was
    /// sent; 0 for a launch prompt), and the first turn end after the last
    /// of them answers it. `seenAt`: where an earlier read saw the awaited
    /// message; it stays there. With no mark nothing is awaited: the agent
    /// has stopped when the last message, turn end or self-begun turn in
    /// sight is a turn end.
    ///
    /// A read that begins after the mark (`cut`) without the message in an
    /// earlier read never answers stopped: the turn end it sees may be an
    /// earlier turn's. agy writes no turn end: its summary says whether a
    /// turn runs, and the message's turn has ended when none runs and a
    /// reply follows the message or a run was seen after it (`sawRunning`,
    /// which the caller sets only once the message was seen).
    /// `text`: what was sent last. The message that holds it is the one
    /// awaited, wherever it is after the mark: an agent may take two
    /// messages typed close together as one (Antigravity, measured), and a
    /// person may type in between. Counting (`expecting`) is the fallback
    /// for a transcript that records a message in other words.
    public static func verdict(_ read: ConversationRead, agent: Agent, after mark: Int64?, expecting: Int = 1,
                               texts: [String] = [], seenAt: Int64? = nil, sawRunning: Bool = false) -> Verdict {
        let floor = mark ?? 0
        let events = read.events.filter { $0.position >= floor }
        guard let mark else {
            if agent == .antigravity {
                return Verdict(stopped: read.running == false, replies: [], messageAt: nil)
            }
            let last = events.last { $0.kind != .reply }
            let stopped = last.map { $0.kind == .turnEnd } ?? (read.start == 0)
            return Verdict(stopped: stopped, replies: [], messageAt: nil)
        }
        // Where the awaited message is: seen before, or the last of enough
        // messages after the mark in this read.
        var messageAt = seenAt
        let messages = events.filter { $0.kind == .message }
        let cut = read.start > mark
        let nth = max(expecting, 1)
        let keys = texts.map(matchKey)
        let key = keys.last ?? ""
        if messageAt == nil, !key.isEmpty {
            if cut {
                // Messages before this read can't be counted: only the text.
                messageAt = messages.last { matchKey($0.text).contains(key) }?.position
            } else if messages.count >= nth {
                // Enough messages: the sent text in the nth or later (a
                // person may have typed in between), else the nth.
                messageAt = (messages[(nth - 1)...].last { matchKey($0.text).contains(key) } ?? messages[nth - 1]).position
            } else {
                // Too few: the agent took some as one. That one holds each
                // of the last texts it stands for, in order; a message
                // that merely contains the last text's words may be an
                // earlier one that says them too.
                let joined = nth - messages.count + 1
                if joined >= 2, joined <= keys.count {
                    let wanted = Array(keys.suffix(joined))
                    // The messages recorded on their own come before it.
                    if let last = messages.last, holds(matchKey(last.text), wanted) { messageAt = last.position }
                }
            }
        } else if messageAt == nil, !cut, messages.count >= nth {
            messageAt = messages[nth - 1].position
        }
        guard let at = messageAt else { return Verdict(stopped: false, replies: [], messageAt: nil) }
        let after = events.filter { $0.position > at }
        let end = after.firstIndex { $0.kind == .turnEnd }
        let replies = Array(after[..<(end ?? after.endIndex)].filter { $0.kind == .reply })
        let clipped = read.start > at
        if agent == .antigravity {
            let stopped = read.running == false && (!replies.isEmpty || sawRunning)
            return Verdict(stopped: stopped, replies: replies, clipped: clipped, messageAt: at)
        }
        return Verdict(stopped: end != nil, replies: replies, clipped: clipped, messageAt: at)
    }

    /// A message's words for finding a sent one in a transcript: spacing
    /// and line breaks evened out (an agent may join or rewrap).
    static func matchKey(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `text` holds each of `parts`, one after another.
    static func holds(_ text: String, _ parts: [String]) -> Bool {
        var rest = text[...]
        for part in parts {
            guard let found = rest.range(of: part) else { return false }
            rest = rest[found.upperBound...]
        }
        return true
    }
}
