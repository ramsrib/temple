import Foundation
import Testing
@testable import TempleCore

/// `wait` and `read` reading a transcript (docs/designs/agent-sessions.md).
/// Record shapes are the ones measured 2026-12-17 (Claude Code 2.1.352,
/// Codex 0.179.0, agy 1.6.0), trimmed to the fields Temple reads.
@Suite struct ConversationTests {
    // MARK: Fixtures

    static func lines(_ records: [String]) -> Data { Data((records.joined(separator: "\n") + "\n").utf8) }

    static func claudeHuman(_ text: String) -> String {
        #"{"type":"user","timestamp":"2026-12-17T10:00:00.000Z","origin":{"kind":"human"},"message":{"role":"user","content":"\#(text)"}}"#
    }
    static func claudeReply(_ text: String) -> String {
        #"{"type":"assistant","timestamp":"2026-12-17T10:00:05.000Z","message":{"role":"assistant","content":[{"type":"text","text":"\#(text)"}]}}"#
    }
    static let claudeToolUse =
        #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{}}]}}"#
    static let claudeToolResult =
        #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#
    static let claudeTurnEnd = #"{"type":"system","subtype":"turn_duration","durationMs":1200}"#
    static let claudeInterrupted =
        #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"[Request interrupted by user]"}]}}"#
    static func claudeQueued(_ text: String) -> String {
        #"{"type":"attachment","attachment":{"type":"queued_command","prompt":"\#(text)","origin":{"kind":"human"}}}"#
    }
    static let claudeTaskNotification =
        #"{"type":"user","origin":{"kind":"task-notification"},"message":{"role":"user","content":"<task-notification>done</task-notification>"}}"#

    static func codexUser(_ text: String) -> String {
        #"{"timestamp":"2026-12-17T10:00:00.000Z","type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"\#(text)"}]}}"#
    }
    static let codexInjected =
        #"{"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>\n  <cwd>/x</cwd>\n</environment_context>"}]}}"#
    static func codexReply(_ text: String) -> String {
        #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"\#(text)"}]}}"#
    }
    static let codexComplete = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"x"}}"#
    static let codexAborted = #"{"type":"event_msg","payload":{"type":"turn_aborted","reason":"interrupted"}}"#

    static func read(_ agent: Agent, _ records: [String]) -> ConversationRead {
        let data = lines(records)
        return ConversationRead(events: ConversationFormat.events(agent: agent, jsonl: data, base: 0),
                                start: 0, end: Int64(data.count))
    }

    /// Where the transcript ends after `records`: a `send`'s mark.
    static func end(_ records: [String]) -> Int64 { Int64(lines(records).count) }

    // MARK: Claude

    @Test func claudeReadsMessagesRepliesAndTurnEnds() {
        let read = Self.read(.claude, [Self.claudeHuman("do it"), Self.claudeToolUse, Self.claudeToolResult,
                                       Self.claudeReply("done"), Self.claudeTurnEnd])
        #expect(read.events.map(\.kind) == [.message, .reply, .turnEnd])
        #expect(read.events.map(\.text).prefix(2) == ["do it", "done"])
        #expect(read.events[0].at != nil)
    }

    @Test func claudeSelfStartedTurnIsNoOnesMessage() {
        let read = Self.read(.claude, [Self.claudeTaskNotification, Self.claudeReply("noted"), Self.claudeTurnEnd])
        #expect(read.events.map(\.kind) == [.agentTurn, .reply, .turnEnd])
        // But it is a turn: with nothing awaited, the agent is working in it.
        let woken = Self.read(.claude, [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd,
                                        Self.claudeTaskNotification, Self.claudeReply("on it")])
        #expect(!ConversationProgress.verdict(woken, agent: .claude, after: nil).stopped)
    }

    @Test func claudeStopsOnlyAfterTheTurnThatFollowsTheMessage() {
        let before = [Self.claudeHuman("first"), Self.claudeReply("one"), Self.claudeTurnEnd]
        let mark = Self.end(before)
        // Sent, not yet written: the old turn's end does not count.
        var verdict = ConversationProgress.verdict(Self.read(.claude, before), agent: .claude, after: mark)
        #expect(!verdict.stopped)
        // Written, turn running.
        let running = before + [Self.claudeHuman("second"), Self.claudeToolUse, Self.claudeToolResult]
        verdict = ConversationProgress.verdict(Self.read(.claude, running), agent: .claude, after: mark)
        #expect(!verdict.stopped)
        // The turn ended: its replies are the answer.
        let ended = running + [Self.claudeReply("two"), Self.claudeTurnEnd]
        verdict = ConversationProgress.verdict(Self.read(.claude, ended), agent: .claude, after: mark)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["two"])
    }

    @Test func claudeSteeredMessageEndsWithTheRunningTurn() {
        let before = [Self.claudeHuman("long task"), Self.claudeToolUse]
        let mark = Self.end(before)
        let steered = before + [Self.claudeToolResult, Self.claudeQueued("also this"), Self.claudeReply("both done"),
                                Self.claudeTurnEnd]
        let verdict = ConversationProgress.verdict(Self.read(.claude, steered), agent: .claude, after: mark)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["both done"])
    }

    @Test func claudeInterruptedTurnCountsAsEnded() {
        let mark: Int64 = 0
        let records = [Self.claudeHuman("go"), Self.claudeToolUse, Self.claudeInterrupted]
        let verdict = ConversationProgress.verdict(Self.read(.claude, records), agent: .claude, after: mark)
        #expect(verdict.stopped)
    }

    @Test func noMessageAwaitedReadsTheLastTurn() {
        let idle = [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd]
        #expect(ConversationProgress.verdict(Self.read(.claude, idle), agent: .claude, after: nil).stopped)
        let busy = [Self.claudeHuman("a"), Self.claudeToolUse]
        #expect(!ConversationProgress.verdict(Self.read(.claude, busy), agent: .claude, after: nil).stopped)
        let empty = ConversationRead(events: [], start: 0, end: 0)
        #expect(ConversationProgress.verdict(empty, agent: .claude, after: nil).stopped)
    }

    @Test func aPartialReadWithNothingInSightIsNotStopped() {
        // Inside a long turn: a read of the end saw only tool traffic.
        let read = ConversationRead(events: [], start: 5000, end: 9000)
        #expect(!ConversationProgress.verdict(read, agent: .claude, after: nil).stopped)
    }

    @Test func aReadThatBeganPastTheMarkNeedsTheMessageSeenBefore() {
        // The message is before the read's start: a turn end in sight may
        // be an earlier turn's, unless an earlier read saw the message.
        let events = [ConversationEvent(kind: .reply, text: "x", position: 7000),
                      ConversationEvent(kind: .turnEnd, position: 7100)]
        let read = ConversationRead(events: events, start: 6000, end: 7200)
        #expect(!ConversationProgress.verdict(read, agent: .claude, after: 100).stopped)
        let seen = ConversationProgress.verdict(read, agent: .claude, after: 100, seenAt: 150)
        #expect(seen.stopped)
        #expect(seen.replies.map(\.text) == ["x"])
        #expect(seen.messageAt == 150)
    }

    @Test func aFollowUpSentBeforeTheTranscriptExistedWaitsForItsOwnTurn() {
        // `new --prompt`, then `send` before the session had a transcript:
        // both are awaited from the start, and the first turn answers neither.
        let first = [Self.codexInjected, Self.codexUser("task"), Self.codexReply("ok"), Self.codexComplete]
        #expect(!ConversationProgress.verdict(Self.read(.codex, first), agent: .codex, after: 0, expecting: 2).stopped)
        let both = first + [Self.codexUser("and this"), Self.codexReply("also ok"), Self.codexComplete]
        let verdict = ConversationProgress.verdict(Self.read(.codex, both), agent: .codex, after: 0, expecting: 2)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["also ok"])
    }

    @Test func twoMessagesTheAgentTookAsOneAreFoundByTheLastText() {
        // Antigravity, measured: two sent close together became one message.
        let before = [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd]
        let mark = Self.end(before)
        let merged = before + [Self.claudeHuman(#"sleep then two\nReply with   three"#), Self.claudeReply("three"),
                               Self.claudeTurnEnd]
        let verdict = ConversationProgress.verdict(Self.read(.claude, merged), agent: .claude, after: mark,
                                                   expecting: 2, texts: ["sleep then two", "Reply with three"])
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["three"])
        // Not in it yet, and not enough messages to count: still waiting.
        let notYet = ConversationProgress.verdict(Self.read(.claude, merged), agent: .claude, after: mark,
                                                  expecting: 2, texts: ["sleep then two", "something else"])
        #expect(!notYet.stopped)
    }

    @Test func anEarlierMessageThatContainsTheLaterTextIsNoMerge() {
        // Reviewers' case: the second message's words are inside the first.
        let before = [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd]
        let mark = Self.end(before)
        let first = before + [Self.claudeHuman("Run the tests and summarize failures"), Self.claudeReply("done"),
                              Self.claudeTurnEnd]
        let texts = ["Run the tests and summarize failures", "summarize failures"]
        let waiting = ConversationProgress.verdict(Self.read(.claude, first), agent: .claude, after: mark,
                                                   expecting: 2, texts: texts)
        #expect(!waiting.stopped, "the first's turn doesn't answer the second")
        let both = first + [Self.claudeHuman("summarize failures"), Self.claudeReply("none"), Self.claudeTurnEnd]
        let answered = ConversationProgress.verdict(Self.read(.claude, both), agent: .claude, after: mark,
                                                    expecting: 2, texts: texts)
        #expect(answered.replies.map(\.text) == ["none"])
    }

    @Test func aMergeIsTheLastMessageNotOneEarlierThatSaysTheSameWords() {
        let mark: Int64 = 0
        let records = [Self.claudeHuman("run tests and summarize failures"), Self.claudeHuman("run tests"),
                       Self.claudeReply("early"), Self.claudeTurnEnd]
        let verdict = ConversationProgress.verdict(Self.read(.claude, records), agent: .claude, after: mark, expecting: 3,
                                                   texts: ["run tests and summarize failures", "run tests", "summarize failures"])
        #expect(!verdict.stopped, "the third message isn't in yet")
    }

    @Test func theAwaitedMessageIsTheFirstAfterTheMarkAndStaysPut() {
        // A person types after the command line's message: the command
        // line's turn is still the one that answers it.
        let before = [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd]
        let mark = Self.end(before)
        let ours = before + [Self.claudeHuman("ours"), Self.claudeReply("for ours"), Self.claudeTurnEnd]
        let verdict = ConversationProgress.verdict(Self.read(.claude, ours + [Self.claudeHuman("theirs")]),
                                                   agent: .claude, after: mark)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["for ours"])
        #expect(verdict.messageAt == mark)
        // Seen once, it stays where it was seen.
        let later = ConversationProgress.verdict(Self.read(.claude, ours), agent: .claude, after: mark, seenAt: mark)
        #expect(later.messageAt == mark)
    }

    @Test func repliesEndAtTheTurnThatAnswered() {
        // A turn Claude started itself afterwards is not part of the answer.
        let before = [Self.claudeHuman("a"), Self.claudeReply("b"), Self.claudeTurnEnd]
        let after = before + [Self.claudeHuman("q"), Self.claudeReply("answer"), Self.claudeTurnEnd,
                              Self.claudeTaskNotification, Self.claudeReply("later"), Self.claudeTurnEnd]
        let verdict = ConversationProgress.verdict(Self.read(.claude, after), agent: .claude, after: Self.end(before))
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["answer"])
    }

    // MARK: Codex

    @Test func codexSkipsInjectedBlocks() {
        let read = Self.read(.codex, [Self.codexInjected, Self.codexUser("fix it"), Self.codexReply("fixed"),
                                      Self.codexComplete])
        #expect(read.events.map(\.kind) == [.message, .reply, .turnEnd])
        #expect(read.events[0].text == "fix it")
    }

    @Test func codexKeepsATaskWrittenAsMarkup() {
        // A caller's `<task>…</task>` is a message; only Codex's own blocks are not.
        let read = Self.read(.codex, [Self.codexInjected, Self.codexUser("<task>review it</task>"),
                                      Self.codexUser("# AGENTS.md instructions for /x\n\nrules"),
                                      Self.codexReply("reviewed"), Self.codexComplete])
        #expect(read.events.map(\.kind) == [.message, .reply, .turnEnd])
        #expect(read.events[0].text == "<task>review it</task>")
    }

    @Test func codexStopsOnCompleteOrAbort() {
        let before = [Self.codexUser("one"), Self.codexReply("1"), Self.codexComplete]
        let mark = Self.end(before)
        let running = before + [Self.codexUser("two")]
        #expect(!ConversationProgress.verdict(Self.read(.codex, running), agent: .codex, after: mark).stopped)
        let done = running + [Self.codexReply("2"), Self.codexComplete]
        let verdict = ConversationProgress.verdict(Self.read(.codex, done), agent: .codex, after: mark)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["2"])
        let aborted = running + [Self.codexAborted]
        #expect(ConversationProgress.verdict(Self.read(.codex, aborted), agent: .codex, after: mark).stopped)
    }

    @Test func aLaunchPromptIsAwaitedFromTheStart() {
        // `new --prompt`: mark 0; the agent has not written anything yet.
        let empty = ConversationRead(events: [], start: 0, end: 0)
        #expect(!ConversationProgress.verdict(empty, agent: .codex, after: 0).stopped)
        let done = Self.read(.codex, [Self.codexInjected, Self.codexUser("task"), Self.codexReply("ok"),
                                      Self.codexComplete])
        #expect(ConversationProgress.verdict(done, agent: .codex, after: 0).stopped)
    }

    // MARK: Lines

    @Test func aLineStillBeingWrittenIsNotRead() {
        var data = Self.lines([Self.claudeHuman("a")])
        data.append(Data(Self.claudeTurnEnd.prefix(20).utf8))
        let events = ConversationFormat.events(agent: .claude, jsonl: data, base: 0)
        #expect(events.map(\.kind) == [.message])
    }

    @Test func positionsAreFileOffsets() {
        let first = Self.claudeHuman("a")
        let data = Self.lines([first, Self.claudeTurnEnd])
        let events = ConversationFormat.events(agent: .claude, jsonl: data, base: 100)
        #expect(events.map(\.position) == [100, 100 + Int64(first.utf8.count + 1)])
    }

    @Test func alignmentSkipsThePartialFirstLine() {
        let data = Data("tail of a line\n{\"a\":1}\n".utf8)
        let aligned = ConversationFormat.alignedLines(data)
        #expect(aligned?.skipped == 15)
        #expect(aligned.map { String(decoding: $0.bytes, as: UTF8.self) } == "{\"a\":1}\n")
        // A start on a line boundary: the byte before it is the newline.
        #expect(ConversationFormat.alignedLines(Data("\n{}\n".utf8))?.skipped == 1)
    }

    @Test func longTextIsClipped() {
        let long = String(repeating: "é", count: ConversationFormat.textLimit)
        let clipped = ConversationFormat.clipped(long)
        #expect(clipped.hasSuffix("…"))
        #expect(clipped.utf8.count <= ConversationFormat.textLimit + 3)
    }

    // MARK: Antigravity

    static func field(_ number: Int, _ bytes: Data) -> Data {
        var out = varint(UInt64(number << 3 | 2))
        out += varint(UInt64(bytes.count))
        return out + bytes
    }
    static func varint(_ value: UInt64) -> Data {
        var value = value
        var out = Data()
        repeat {
            var byte = UInt8(value & 0x7f)
            value >>= 7
            if value != 0 { byte |= 0x80 }
            out.append(byte)
        } while value != 0
        return out
    }
    static func agyUser(_ index: Int64, _ text: String) -> ConversationFormat.Step {
        .init(index: index, type: 14, payload: field(19, field(2, Data(text.utf8))))
    }
    static func agyReply(_ index: Int64, _ text: String) -> ConversationFormat.Step {
        .init(index: index, type: 15, payload: field(20, field(1, Data(text.utf8))))
    }

    @Test func antigravityStepsBecomeEvents() {
        let events = ConversationFormat.events(antigravity: [Self.agyReply(3, "hi"), Self.agyUser(1, "hello"),
                                                             .init(index: 2, type: 101, payload: Data())])
        #expect(events.map(\.kind) == [.message, .reply])
        #expect(events.map(\.text) == ["hello", "hi"])
        #expect(events.map(\.position) == [1, 3])
        #expect(ConversationFormat.antigravityRunning("CASCADE_RUN_STATUS_RUNNING") == true)
        #expect(ConversationFormat.antigravityRunning("CASCADE_RUN_STATUS_IDLE") == false)
        #expect(ConversationFormat.antigravityRunning("") == nil)
    }

    @Test func antigravityStopsWhenIdleAfterAReply() {
        let mark: Int64 = 4
        func read(_ steps: [ConversationFormat.Step], running: Bool?) -> ConversationRead {
            ConversationRead(events: ConversationFormat.events(antigravity: steps), start: mark,
                             end: (steps.map(\.index).max() ?? 3) + 1, running: running)
        }
        // Sent, agy not started on it: idle, no message yet.
        #expect(!ConversationProgress.verdict(read([], running: false), agent: .antigravity, after: mark).stopped)
        // Running.
        let message = [Self.agyUser(4, "go")]
        #expect(!ConversationProgress.verdict(read(message, running: true), agent: .antigravity, after: mark).stopped)
        // Idle with no reply: stopped only if a run was seen.
        #expect(!ConversationProgress.verdict(read(message, running: false), agent: .antigravity, after: mark).stopped)
        #expect(ConversationProgress.verdict(read(message, running: false), agent: .antigravity, after: mark,
                                             sawRunning: true).stopped)
        // Idle after a reply.
        let replied = message + [Self.agyReply(6, "done")]
        let verdict = ConversationProgress.verdict(read(replied, running: false), agent: .antigravity, after: mark)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["done"])
        // No summary yet: never stopped.
        #expect(!ConversationProgress.verdict(read(replied, running: nil), agent: .antigravity, after: mark).stopped)
    }

    @Test func antigravityQueuedMessageIsNotAnsweredByTheTurnBeforeIt() {
        // A running on 1-3; B sent (mark 4) and queued; A goes idle before B
        // is in the conversation. The run seen during A is not B's.
        let mark: Int64 = 4
        func read(_ steps: [ConversationFormat.Step], running: Bool?) -> ConversationRead {
            ConversationRead(events: ConversationFormat.events(antigravity: steps), start: mark,
                             end: (steps.map(\.index).max() ?? 3) + 1, running: running)
        }
        var verdict = ConversationProgress.verdict(read([], running: true), agent: .antigravity, after: mark)
        #expect(verdict.messageAt == nil)  // so the caller records no run for B
        verdict = ConversationProgress.verdict(read([], running: false), agent: .antigravity, after: mark)
        #expect(!verdict.stopped)
        // B recorded and running, then idle with its reply.
        let b = [Self.agyUser(5, "B")]
        verdict = ConversationProgress.verdict(read(b, running: true), agent: .antigravity, after: mark)
        #expect(!verdict.stopped && verdict.messageAt == 5)
        verdict = ConversationProgress.verdict(read(b + [Self.agyReply(7, "b done")], running: false),
                                               agent: .antigravity, after: mark, sawRunning: true)
        #expect(verdict.stopped)
        #expect(verdict.replies.map(\.text) == ["b done"])
    }

    @Test func branchIsTheLastOneRecorded() {
        func branch(_ agent: Agent, _ lines: String) -> String? { ConversationFormat.branch(agent: agent, jsonl: Data(lines.utf8)) }
        let claude = #"{"type":"user","gitBranch":"main"}"# + "\n" + #"{"type":"assistant","gitBranch":"fix-login"}"# + "\n" + #"{"type":"cost-state"}"# + "\n"
        #expect(branch(.claude, claude) == "fix-login")
        #expect(branch(.claude, #"{"type":"user","gitBranch":""}"# + "\n") == nil)
        #expect(branch(.codex, #"{"type":"session_meta","payload":{"git":{"branch":"docs"}}}"# + "\n" + #"{"type":"response_item","payload":{}}"# + "\n") == "docs")
        #expect(branch(.codex, #"{"type":"response_item","payload":{}}"# + "\n") == nil)
        #expect(branch(.antigravity, claude) == nil)
    }

}
