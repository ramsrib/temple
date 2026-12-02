import Foundation

/// Codex rollouts: `<codex root>/sessions/**/rollout-<stamp>-<thread>[_<rollout>].jsonl`,
/// titled from the shared `history.jsonl` and `session_index.jsonl`. See
/// SESSION-FORMATS.md.
public struct CodexFormat: TranscriptFormat {
    public let agent: Agent = .codex
    /// One wider head per still-untitled rollout: `codex exec` records its
    /// prompt behind injected instruction blobs, routinely past the head
    /// window but nowhere near this cap.
    public static let promptScanBytes = 1024 * 1024
    public static let headerLineBytes = 64 * 1024
    public static let historyInput = "history.jsonl"
    public static let sessionIndexInput = "session_index.jsonl"
    public init() {}

    /// Mirrors upstream rollout_file_name.rs: timestamp, stable thread ID,
    /// and an optional distinct rollout ID for thread/revert.
    public func name(path: String) -> TranscriptName? {
        let name = TranscriptText.lastComponent(path)
        guard name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") else { return nil }
        let core = name.dropFirst(8).dropLast(6)
        guard core.count >= 20 else { return nil }
        let stamp = Array(core.prefix(20).utf8)
        guard stamp.count == 20, stamp[4] == 45, stamp[7] == 45, stamp[10] == 84,
              stamp[13] == 45, stamp[16] == 45, stamp[19] == 45 else { return nil }
        let digitOffsets = [0, 1, 2, 3, 5, 6, 8, 9, 11, 12, 14, 15, 17, 18]
        guard digitOffsets.allSatisfy({ (48...57).contains(stamp[$0]) }) else { return nil }
        func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + Int(stamp[$1] - 48) } }
        let year = number(0..<4), month = number(5..<7), day = number(8..<10)
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...12).contains(month), (1...days[month - 1]).contains(day),
              number(11..<13) < 24, number(14..<16) < 60, number(17..<19) < 60 else { return nil }
        let ids = core.dropFirst(20).split(separator: "_", omittingEmptySubsequences: false)
        guard (1...2).contains(ids.count), let thread = UUID(uuidString: String(ids[0])) else { return nil }
        guard let rollout = ids.count == 2 ? UUID(uuidString: String(ids[1])) : thread else { return nil }
        return TranscriptName(threadID: thread.uuidString.lowercased(),
                              selectionKey: String(core.prefix(19)) + "-" + rollout.uuidString.lowercased())
    }

    /// The thread's active rollout: the highest selection key, ties broken by
    /// the path that sorts last — the CLI's own resume pick, so a revert is
    /// what loads, never the older canonical file it replaced.
    public func select(_ names: [(path: String, name: TranscriptName)]) -> String? {
        var best: (path: String, key: String)?
        for (path, name) in names {
            guard let key = name.selectionKey else { continue }
            if let current = best, key < current.key || (key == current.key && path <= current.path) { continue }
            best = (path, key)
        }
        return best?.path
    }

    public var identityScan: IdentityScan { .firstLine(maxBytes: Self.headerLineBytes) }

    public func identity(lines: some Sequence<Data>, expecting id: String) -> TranscriptVerification {
        guard let line = lines.first(where: { _ in true }),
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "session_meta",
              let payload = obj["payload"] as? [String: Any],
              let found = Self.threadID(payload) else { return .incomplete }
        return found == id ? .verified : .mismatch
    }

    public func header(firstLine: Data) throws -> AdoptionCandidate? {
        guard let object = try JSONSerialization.jsonObject(with: firstLine) as? [String: Any] else {
            throw TranscriptFormatError.corruptHeader
        }
        guard let type = object["type"] as? String else { throw TranscriptFormatError.corruptHeader }
        guard type == "session_meta" else { return nil }
        guard let payload = object["payload"] as? [String: Any] else { throw TranscriptFormatError.corruptHeader }
        guard !Self.isSubagentThread(payload) else { return nil }
        guard let id = Self.threadID(payload),
              let cwd = payload["cwd"] as? String,
              let date = TranscriptText.parseDate((payload["timestamp"] as? String) ?? (object["timestamp"] as? String))
        else { throw TranscriptFormatError.corruptHeader }
        return AdoptionCandidate(id: id, cwd: cwd, createdAt: date)
    }

    /// The one reading of a rollout header's thread id, shared by parsing,
    /// identity verification and adoption so they cannot disagree. `id` is
    /// the thread's own; `session_id` is the ROOT thread's — equal to `id` for
    /// a thread a person started, but a subagent's names its parent, so it is
    /// only a fallback for headers that carry no `id`.
    static func threadID(_ payload: [String: Any]) -> String? {
        guard let id = (payload["id"] as? String) ?? (payload["session_id"] as? String), !id.isEmpty else { return nil }
        return id
    }

    /// A thread spawned by another agent (`source.subagent.thread_spawn`, with
    /// the parent in `parent_thread_id`) has a rollout of its own, but it is
    /// not a session anyone opens: like Claude's `<session>/subagents/`
    /// transcripts, it belongs to its parent and is left out of the index.
    static func isSubagentThread(_ payload: [String: Any]) -> Bool {
        if let source = payload["source"] as? [String: Any], source["subagent"] != nil { return true }
        return (payload["thread_source"] as? String) == "subagent"
    }

    public func facts(_ bytes: TranscriptBytes, name: TranscriptName?, locator: TranscriptLocator,
                      modifiedAt: Date, shared: SharedFacts) -> TranscriptFacts {
        let segments = [TranscriptText.lineData(bytes.head)] + (bytes.tail.map { [TranscriptText.lineData($0)] } ?? [])
        guard let firstLine = segments[0].first,
              let firstObject = TranscriptText.jsonObject(firstLine),
              (firstObject["type"] as? String) == "session_meta",
              let payload = firstObject["payload"] as? [String: Any],
              !Self.isSubagentThread(payload),
              let id = Self.threadID(payload)
        else { return .unparseable }

        let cwd = payload["cwd"] as? String
        let createdAt = TranscriptText.parseDate(
            (payload["timestamp"] as? String) ?? (firstObject["timestamp"] as? String))
        var count = 0
        var model = payload["model_provider"] as? String
        // The last turn's text, raw: cleaned once, after the loop.
        var previewText: String?
        var fallbackTitle: String?
        var tailFallbackTitle: String?
        let git = payload["git"] as? [String: Any]
        let branch = git?["branch"] as? String
        // Every rollout line carries its own `timestamp`; the last in file
        // order that parses is the latest, found after the loop.
        var stamps: [String] = []

        for (segmentIndex, segment) in segments.enumerated() {
            for (lineIndex, line) in segment.enumerated() {
                let obj: [String: Any]?
                if segmentIndex == 0 && lineIndex == 0 {
                    obj = firstObject
                } else {
                    obj = TranscriptText.jsonObject(line)
                }
                guard let obj else { continue }
                if let value = obj["timestamp"] as? String { stamps.append(value) }
                guard let item = obj["payload"] as? [String: Any] else { continue }
                if let value = item["model"] as? String { model = value }
                let type = obj["type"] as? String
                let role = item["role"] as? String
                let payloadType = item["type"] as? String
                let isTurn = role == "user" || role == "assistant" ||
                    payloadType == "user_message" || payloadType == "agent_message"
                if isTurn && type != "session_meta" {
                    count += 1
                    if let text = Self.text(from: item), !text.isEmpty {
                        previewText = text
                        // `user_message` events hold the typed prompt; the
                        // role-user response_items also carry injected
                        // AGENTS.md instructions, so they can't title. Only
                        // the head segment can claim the FIRST prompt — a
                        // tail match in a large file may be a later turn, so
                        // it is kept as a last resort behind the deep scan.
                        // Cleaned only while the title it would set is open.
                        if payloadType == "user_message" {
                            if segmentIndex == 0 {
                                if fallbackTitle == nil {
                                    let cleaned = TranscriptText.cleanTitle(text)
                                    if !cleaned.isEmpty { fallbackTitle = cleaned }
                                }
                            } else if tailFallbackTitle == nil {
                                let cleaned = TranscriptText.cleanTitle(text)
                                if !cleaned.isEmpty { tailFallbackTitle = cleaned }
                            }
                        }
                    }
                }
            }
        }

        // Nothing in the head stated the prompt: one wider read may find it.
        // A head that is already the whole file is its own wider read. Both
        // read it the way the prompt was written: a `user_message` event, or,
        // in a rollout Codex's app server wrote (no such event), the first
        // user message item that is not one Codex injected.
        if fallbackTitle == nil {
            if let wider = bytes.widerHead { fallbackTitle = Self.firstTypedPrompt(in: wider) }
            else if bytes.headIsWholeFile { fallbackTitle = Self.firstTypedPrompt(in: bytes.head) }
            else { return .needsWiderHead(bytes: Self.promptScanBytes) }
        }

        return .summary(withShared(TranscriptSummary(
            id: id,
            agent: .codex,
            locator: locator,
            modifiedAt: modifiedAt,
            cwd: cwd,
            firstPrompt: fallbackTitle,
            createdAt: createdAt,
            lastEntryAt: TranscriptText.lastEntryDate(stamps, modifiedAt: modifiedAt),
            gitBranch: branch,
            model: model,
            messageCount: count > 0 ? count : nil,
            lastMessagePreview: previewText.map { TranscriptText.cleanTitle($0, cap: 160) },
            originator: payload["originator"] as? String,
            laterPromptHint: tailFallbackTitle,
            selectionKey: name?.selectionKey
        ), shared))
    }

    /// The thread's shared title and history prompt, by the summary's id —
    /// the only fields shared inputs feed, set here and nowhere else.
    public func withShared(_ summary: TranscriptSummary, _ shared: SharedFacts) -> TranscriptSummary {
        summary.sharing(title: shared.titles[summary.id], prompt: shared.prompts[summary.id])
    }

    /// The first prompt typed into a rollout, cleaned as a title; nil when
    /// the head holds none.
    public static func firstUserMessage(in head: Data) -> String? {
        for line in TranscriptText.lineData(head) {
            guard let obj = TranscriptText.jsonObject(line),
                  let item = obj["payload"] as? [String: Any],
                  (item["type"] as? String) == "user_message",
                  let text = Self.text(from: item) else { continue }
            let cleaned = TranscriptText.cleanTitle(text)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    /// The first prompt typed into a rollout, wherever this Codex wrote it:
    /// a `user_message` event, or (a rollout written by Codex's app server,
    /// which records no such event) the first user message item that is not
    /// one of the blocks Codex injects: the tagged ones (`<environment_context>`
    /// and the like) and the project's AGENTS.md, which Codex writes as
    /// `# AGENTS.md instructions for <folder>` (measured on codex 0.163).
    public static func firstTypedPrompt(in head: Data) -> String? {
        if let prompt = firstUserMessage(in: head) { return prompt }
        for line in TranscriptText.lineData(head) {
            guard let obj = TranscriptText.jsonObject(line), (obj["type"] as? String) == "response_item",
                  let item = obj["payload"] as? [String: Any], (item["type"] as? String) == "message",
                  (item["role"] as? String) == "user",
                  let text = Self.text(from: item)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, !isInjectedBlock(text) else { continue }
            let cleaned = TranscriptText.cleanTitle(text)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    /// A user message item Codex wrote itself, never a prompt.
    static let agentsInstructionsPrefix = "# AGENTS.md instructions for "
    static func isInjectedBlock(_ text: String) -> Bool {
        text.hasPrefix("<") || text.hasPrefix(agentsInstructionsPrefix)
    }

    /// Records Codex writes around turns: none of them is conversation. A
    /// kind not listed here is `.other` (`TranscriptTail`).
    static let bookkeepingRecords: Set<String> = ["session_meta", "turn_context", "token_usage_record", "world_state"]
    static let bookkeepingEvents: Set<String> = [
        "token_count", "task_started", "task_complete", "item_started", "item_completed",
        "thread_settings_applied", "agent_reasoning", "agent_reasoning_section_break",
    ]
    static let bookkeepingItems: Set<String> = ["additional_tools", "configuration_update"]
    /// Tool calls and their results: turns, with no closing prose.
    static let toolItems: Set<String> = [
        "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output",
        "local_shell_call", "local_shell_call_output", "web_search_call",
    ]

    public func conversationTail(_ bytes: Data, startsAtBeginning: Bool) -> TranscriptTail? {
        TranscriptTail.jsonLines(bytes, startsAtBeginning: startsAtBeginning) { record in
            guard let type = record["type"] as? String else { return .other }
            if Self.bookkeepingRecords.contains(type) { return .bookkeeping }
            guard let item = record["payload"] as? [String: Any], let kind = item["type"] as? String else { return .other }
            let timestamp = record["timestamp"] as? String
            switch (type, kind) {
            case ("event_msg", _) where Self.bookkeepingEvents.contains(kind): return .bookkeeping
            case ("response_item", _) where Self.bookkeepingItems.contains(kind): return .bookkeeping
            case ("event_msg", "agent_message"):
                return .turn(timestamp: timestamp, closingText: item["message"] as? String)
            case ("event_msg", "user_message"):
                return .turn(timestamp: timestamp, closingText: nil)
            case ("response_item", _) where Self.toolItems.contains(kind):
                return .turn(timestamp: timestamp, closingText: nil)
            case ("response_item", "message"):
                switch item["role"] as? String {
                case "assistant":
                    // The final content block, and only prose.
                    guard let last = (item["content"] as? [[String: Any]])?.last,
                          last["type"] as? String == "output_text", let text = last["text"] as? String
                    else { return .turn(timestamp: timestamp, closingText: nil) }
                    return .turn(timestamp: timestamp, closingText: text)
                case "user":
                    // Context Codex injects is no one's turn, and may be
                    // written as a session starts.
                    return Self.isInjectedBlock(Self.text(from: item) ?? "") ? .other
                        : .turn(timestamp: timestamp, closingText: nil)
                default:
                    return .other
                }
            default:
                return .other
            }
        }
    }

    private static func text(from payload: [String: Any]) -> String? {
        if let text = payload["text"] as? String { return text }
        if let message = payload["message"] as? String { return message }
        if let content = payload["content"] as? String { return content }
        if let content = payload["content"] as? [[String: Any]] {
            return content.compactMap { ($0["text"] as? String) ?? ($0["input_text"] as? String) }
                .first(where: { !$0.isEmpty })
        }
        return nil
    }

    // MARK: Shared facts

    public var sharedInputs: [String] { [Self.historyInput, Self.sessionIndexInput] }

    /// The interactive TUI's history.jsonl prompt wins over the app-server's
    /// session_index thread name; `codex exec` sessions appear in neither, so
    /// their title comes from the rollout itself. Entries that clean to
    /// nothing (a lone-space prompt) are dropped so the next source gets its
    /// turn. A file that is not valid UTF-8 contributes nothing.
    public func sharedFacts(_ inputs: [String: Data]) -> SharedFacts {
        let history = Self.historyPrompts(inputs[Self.historyInput])
        let names = Self.threadNames(inputs[Self.sessionIndexInput])
        var titles: [String: String] = [:]
        for source in [names, history] {
            for (id, text) in source {
                let cleaned = TranscriptText.cleanTitle(text)
                if !cleaned.isEmpty { titles[id] = cleaned }
            }
        }
        let prompts = history.compactMapValues { text -> String? in
            let cleaned = TranscriptText.cleanTitle(text)
            return cleaned.isEmpty ? nil : cleaned
        }
        return SharedFacts(titles: titles, prompts: prompts)
    }

    /// `id → thread_name` from session_index.jsonl (written by app-server
    /// clients such as IDE companions; the last entry per id wins).
    private static func threadNames(_ data: Data?) -> [String: String] {
        guard let data, let content = String(data: data, encoding: .utf8) else { return [:] }
        var names: [String: String] = [:]
        for line in content.split(separator: "\n") {
            guard let obj = TranscriptText.jsonObject(line),
                  let id = obj["id"] as? String,
                  let name = obj["thread_name"] as? String else { continue }
            names[id] = name
        }
        return names
    }

    /// `session_id → earliest prompt text` from history.jsonl.
    private static func historyPrompts(_ data: Data?) -> [String: String] {
        guard let data, let content = String(data: data, encoding: .utf8) else { return [:] }
        var earliest: [String: (ts: Double, text: String)] = [:]
        for line in content.split(separator: "\n") {
            guard let obj = TranscriptText.jsonObject(line),
                  let id = obj["session_id"] as? String,
                  let text = obj["text"] as? String else { continue }
            let ts = (obj["ts"] as? Double) ?? .greatestFiniteMagnitude
            if let existing = earliest[id], existing.ts <= ts { continue }
            earliest[id] = (ts, text)
        }
        return earliest.mapValues(\.text)
    }
}
