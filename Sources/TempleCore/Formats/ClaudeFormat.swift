import Foundation

/// Claude Code transcripts: `<projects root>/<encoded cwd>/<session id>.jsonl`.
/// See SESSION-FORMATS.md. Every file named for a session is an alternate:
/// Claude has no selection among files.
public struct ClaudeFormat: TranscriptFormat {
    public let agent: Agent = .claude
    /// How far identity verification reads before calling a file unverified.
    public static let identityScanBytes = 1024 * 1024
    public init() {}

    public func name(path: String) -> TranscriptName? {
        let last = TranscriptText.lastComponent(path)
        guard last.hasSuffix(".jsonl"), last.count > 6 else { return nil }
        return TranscriptName(threadID: String(last.dropLast(6)))
    }

    public var identityScan: IdentityScan { .lines(maxBytes: Self.identityScanBytes) }

    /// Claude can write untyped records before the first typed `sessionId`;
    /// the first typed record that carries one decides.
    public func identity(lines: some Sequence<Data>, expecting id: String) -> TranscriptVerification {
        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  obj["type"] is String, let found = obj["sessionId"] as? String else { continue }
            return found == id ? .verified : .mismatch
        }
        return .incomplete
    }

    public func facts(_ bytes: TranscriptBytes, name: TranscriptName?, locator: TranscriptLocator,
                      modifiedAt: Date, shared: SharedFacts) -> TranscriptFacts {
        let last = TranscriptText.lastComponent(locator.path)
        let id = name?.threadID ?? (String(last) as NSString).deletingPathExtension
        let encodedDirName = ((locator.path as NSString).deletingLastPathComponent as NSString).lastPathComponent
        // Decoding never makes non-empty bytes empty: an empty head is the
        // only empty text.
        guard !bytes.head.isEmpty else { return .unparseable }
        let segments = [bytes.head] + (bytes.tail.map { [$0] } ?? [])

        var cwd: String?
        var createdAt: Date?
        var humanTitle: String?   // first real human prompt
        var anyUserTitle: String? // first user text of any kind (fallback)
        var topLevelTitle: String? // legacy fallback from any record
        var queuedPrompt: String?
        // A prompt found only in the tail may be any later turn: the bytes
        // between head and tail were never read. It is a display hint.
        var tailPrompt: String?
        var validTypedLine = false
        var count = 0
        var model: String?
        // The last message's text, raw: only the last one is the preview,
        // so it is cleaned once, after the loop, not once per message.
        var previewText: String?
        var branch: String?
        var summary: String?
        // Stamps in file order; appends are chronological, so the last one
        // that parses is the latest, found after the loop.
        var stamps: [String] = []

        for (segmentIndex, segment) in segments.enumerated() {
            let inHead = segmentIndex == 0
            for line in TranscriptText.lineData(segment) {
                guard let obj = TranscriptText.jsonObject(line) else { continue }
                let type = obj["type"] as? String
                if type != nil { validTypedLine = true }
                if cwd == nil, let value = obj["cwd"] as? String { cwd = value }
                if let value = obj["timestamp"] as? String {
                    if createdAt == nil { createdAt = TranscriptText.parseDate(value) }
                    stamps.append(value)
                }
                if let value = obj["content"] as? String, !value.isEmpty {
                    if topLevelTitle == nil { topLevelTitle = value }
                    if type == "queue-operation", (obj["operation"] as? String) == "enqueue" {
                        if inHead { if queuedPrompt == nil { queuedPrompt = value } }
                        else if tailPrompt == nil { tailPrompt = value }
                    }
                }
                if type == "user" || type == "assistant" {
                    count += 1
                    if let message = obj["message"] as? [String: Any] {
                        if let value = message["model"] as? String { model = value }
                        if let text = Self.text(from: message["content"]), !text.isEmpty {
                            previewText = text
                            if type == "user" {
                                if anyUserTitle == nil { anyUserTitle = text }
                                // Asked only while the answer can still land.
                                let open = inHead ? humanTitle == nil : tailPrompt == nil
                                if open, Self.isLikelyHumanPrompt(text) {
                                    if inHead { humanTitle = text } else { tailPrompt = text }
                                }
                            }
                        }
                    }
                }
                if let value = obj["model"] as? String { model = value }
                if let value = obj["gitBranch"] as? String { branch = value }
                if let value = obj["summary"] as? String, !value.isEmpty {
                    summary = TranscriptText.cleanTitle(value)
                }
            }
        }
        guard validTypedLine else { return .unparseable }

        // Synthetic user messages and arbitrary top-level content can title the
        // legacy index, but only human messages and enqueues state a prompt.
        let firstPrompt = humanTitle ?? queuedPrompt
        let legacyTitle = humanTitle ?? tailPrompt ?? anyUserTitle ?? topLevelTitle

        return .summary(TranscriptSummary(
            id: id,
            agent: .claude,
            locator: locator,
            modifiedAt: modifiedAt,
            cwd: cwd,
            firstPrompt: firstPrompt.map { TranscriptText.cleanTitle($0) },
            createdAt: createdAt,
            lastEntryAt: TranscriptText.lastEntryDate(stamps, modifiedAt: modifiedAt),
            gitBranch: branch,
            model: model,
            messageCount: count > 0 ? count : nil,
            lastMessagePreview: previewText.map { TranscriptText.cleanTitle($0, cap: 160) },
            recordedTitle: summary,
            directoryHint: cwd == nil ? Self.decodeDirName(encodedDirName) : nil,
            laterPromptHint: firstPrompt == nil ? tailPrompt.map { TranscriptText.cleanTitle($0) } : nil,
            legacyTitleHint: legacyTitle.map { TranscriptText.cleanTitle($0) },
            selectionKey: name?.selectionKey
        ))
    }

    /// Records Claude Code writes around turns, by `type`: none of them is
    /// conversation. A type not listed is `.other` (`TranscriptTail`).
    static let bookkeepingRecords: Set<String> = [
        "summary", "file-history-snapshot", "file-history-delta", "last-prompt", "mode", "permission-mode",
        "session-owner", "atis-latch", "cost-state", "pr-link", "api-request", "api-request-blob",
        "api-request-shape", "agent-name", "ai-title", "custom-title", "artifact-autoreact-ledger",
        "artifact-comment-monitor", "bridge-session", "frame-link", "tools-used",
    ]
    /// `system` records that are bookkeeping, by `subtype`. Any other (a
    /// local command, a compaction) is `.other`.
    static let bookkeepingSystemRecords: Set<String> = [
        "stop_hook_summary", "turn_duration", "away_summary", "informational", "bridge_status",
    ]

    /// User records Claude Code writes for a local slash command (`/cost`,
    /// `/model`) or a `!` shell command, by their opening tag: the command
    /// echo and its output. They are not a turn (no activity: a command that
    /// moves the conversation, like a skill, is followed by one that is), but
    /// the user acted, so like `.other` they leave any question out.
    static let localCommandTags = [
        "<command-name>", "<command-message>", "<command-args>", "<local-command-stdout>",
        "<local-command-stderr>", "<local-command-caveat>", "<bash-input>", "<bash-stdout>", "<bash-stderr>",
    ]

    public func conversationTail(_ bytes: Data, startsAtBeginning: Bool) -> TranscriptTail? {
        TranscriptTail.jsonLines(bytes, startsAtBeginning: startsAtBeginning) { record in
            guard let type = record["type"] as? String else { return .other }
            if Self.bookkeepingRecords.contains(type) { return .bookkeeping }
            if type == "system", let subtype = record["subtype"] as? String,
               Self.bookkeepingSystemRecords.contains(subtype) { return .bookkeeping }
            // Attachments are context the harness injects (hook output, file
            // reads, reminders), except a prompt the user queued mid-turn.
            if type == "attachment" {
                let kind = (record["attachment"] as? [String: Any])?["type"] as? String
                return kind == nil || kind == "queued_command" ? .other : .bookkeeping
            }
            guard type == "user" || type == "assistant", let message = record["message"] as? [String: Any] else {
                return .other
            }
            if type == "user" {
                // Injected context (skill bodies, image notes, peer messages)
                // and local command echoes, not something said to Claude.
                // A compaction summary is Claude's own writing, not a turn.
                if ["isMeta", "isCompactSummary", "isVisibleInTranscriptOnly"].contains(where: { record[$0] as? Bool == true }) {
                    return .other
                }
                if let text = Self.text(from: message["content"])?.drop(while: \.isWhitespace),
                   Self.localCommandTags.contains(where: { text.hasPrefix($0) }) { return .other }
            }
            let timestamp = record["timestamp"] as? String
            // An API error Claude Code writes in the assistant's place is not
            // a turn; a reply cut off mid-stream is, but ends on no question.
            if type == "assistant",
               record["isApiErrorMessage"] as? Bool == true || message["model"] as? String == "<synthetic>" {
                return .other
            }
            guard type == "assistant", record["isSidechain"] as? Bool != true,
                  record["isAbortedMidStream"] as? Bool != true else { return .turn(timestamp: timestamp, closingText: nil) }
            // The final content block, and only prose: a tool call, thinking
            // or a block of a kind not known here after the text means it went on.
            let content = message["content"]
            if let text = content as? String { return .turn(timestamp: timestamp, closingText: text) }
            guard let last = (content as? [[String: Any]])?.last, last["type"] as? String == "text",
                  let text = last["text"] as? String else { return .turn(timestamp: timestamp, closingText: nil) }
            return .turn(timestamp: timestamp, closingText: text)
        }
    }

    /// Extract text from a Claude message `content`, which is either a string or
    /// an array of `{type:"text", text:"…"}` blocks.
    public static func text(from content: Any?) -> String? {
        if let s = content as? String { return s }
        if let arr = content as? [[String: Any]] {
            for item in arr {
                if let t = item["text"] as? String, !t.isEmpty { return t }
            }
        }
        return nil
    }

    /// Whether a user message looks like something the human actually typed,
    /// versus Claude Code's synthetic wrappers (slash-command echoes, caveats,
    /// hook output, bash-input blocks). Those start with an XML-ish `<…>` tag or
    /// the command caveat preamble.
    public static func isLikelyHumanPrompt(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return false }
        if t.hasPrefix("<") { return false } // <local-command-caveat>, <bash-input>, <command-name>, …
        if t.hasPrefix("Caveat:") { return false }
        if t.hasPrefix("[Request interrupted") { return false }
        return true
    }

    /// Best-effort reverse of the `/`→`-` dir encoding. Lossy — only a hint
    /// when the file carries no `cwd`.
    public static func decodeDirName(_ name: String) -> String {
        "/" + name.drop(while: { $0 == "-" }).replacingOccurrences(of: "-", with: "/")
    }
}
