import XCTest
@testable import TempleCore

/// The agent formats as pure functions: no file is opened here.
final class FormatTests: XCTestCase {
    private let codex = CodexFormat()
    private let claude = ClaudeFormat()
    private let thread = "0199a213-81c0-7800-8aa1-bbab2a035a53"
    private let revertID = "0199a213-81c0-7800-8aa1-bbab2a0aaaaa"

    private func lines(_ text: String...) -> [Data] { text.map { Data($0.utf8) } }
    private func bytes(_ text: String) -> TranscriptBytes {
        let data = Data(text.utf8)
        return TranscriptBytes(head: data, tail: nil, fileSize: data.count)
    }
    private func summary(_ facts: TranscriptFacts, file: StaticString = #filePath, line: UInt = #line) throws -> TranscriptSummary {
        guard case .summary(let summary) = facts else {
            XCTFail("expected a summary, got \(facts)", file: file, line: line)
            throw CancellationError()
        }
        return summary
    }
    private func locator(_ path: String) -> TranscriptLocator { TranscriptLocator(host: HostID(rawValue: "box"), path: path) }

    private func claudeTail(_ lines: [String]) -> TranscriptTail? {
        claude.conversationTail(Data(lines.joined(separator: "\n").utf8), startsAtBeginning: true)
    }
    private func codexTail(_ lines: [String]) -> TranscriptTail? {
        codex.conversationTail(Data(lines.joined(separator: "\n").utf8), startsAtBeginning: true)
    }
    private static let claudeQuestion = #"{"type":"assistant","timestamp":"2026-10-01T10:00:00Z","message":{"content":[{"type":"thinking","thinking":"x"},{"type":"text","text":"I checked the rollout."},{"type":"text","text":"The command is ready. Want me to run it?"}]}}"#

    /// As Claude Code ends a turn: hook summaries, durations and mode
    /// records after the answer are bookkeeping.
    func testClaudeTailKeepsAQuestionOnlyBookkeepingFollows() throws {
        let lines = [
            #"{"type":"user","timestamp":"2026-09-30T10:00:00Z","message":{"content":"Check the rollout."}}"#,
            Self.claudeQuestion,
            #"{"type":"system","subtype":"stop_hook_summary","timestamp":"2026-10-01T10:00:01Z"}"#,
            #"{"type":"system","subtype":"turn_duration","timestamp":"2026-10-01T10:00:02Z"}"#,
            #"{"type":"system","subtype":"away_summary","timestamp":"2026-10-03T10:00:00Z"}"#,
            #"{"type":"mode","timestamp":"2026-10-06T10:00:00Z"}"#,
            #"{"type":"permission-mode","permissionMode":"default"}"#,
            #"{"type":"session-owner"}"#,
        ]
        let tail = try XCTUnwrap(claudeTail(lines))
        XCTAssertEqual(tail.lastQuestion, "Want me to run it?")
        XCTAssertEqual(tail.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"), "a turn's time, never bookkeeping's")
        // A window that starts inside a record drops that record.
        let clipped = Data(("partial line\n" + lines.joined(separator: "\n")).utf8)
        XCTAssertEqual(claude.conversationTail(clipped, startsAtBeginning: false)?.lastQuestion, "Want me to run it?")
    }

    /// Anything after the question that is not known bookkeeping means the
    /// session is not asking any more, whatever it is.
    func testClaudeAnythingButBookkeepingAfterTheQuestionLeavesItOut() {
        let after: [(String, String)] = [
            ("a reply", #"{"type":"user","timestamp":"2026-10-07T10:00:00Z","message":{"content":"I'll run it myself."}}"#),
            ("an image-only reply", #"{"type":"user","timestamp":"2026-10-07T10:00:00Z","message":{"content":[{"type":"image","source":{"type":"base64","media_type":"image/png","data":"AA=="}}]}}"#),
            ("a tool result", #"{"type":"user","timestamp":"2026-10-07T10:00:00Z","message":{"content":[{"type":"tool_result","content":"Is it?"}]}}"#),
            ("a slash command", #"{"type":"user","isMeta":true,"timestamp":"2026-10-07T10:00:00Z","message":{"content":"<command-name>/cost</command-name>"}}"#),
            ("a sidechain message", #"{"type":"assistant","isSidechain":true,"timestamp":"2026-10-07T10:00:00Z","message":{"content":"Unrelated question?"}}"#),
            ("an attachment", #"{"type":"attachment","attachment":{"type":"queued_command"},"timestamp":"2026-10-07T10:00:00Z"}"#),
            ("a queued message", #"{"type":"queue-operation","operation":"enqueue","timestamp":"2026-10-07T10:00:00Z"}"#),
            ("a local command", #"{"type":"system","subtype":"local_command","timestamp":"2026-10-07T10:00:00Z"}"#),
            ("a record type this build doesn't know", #"{"type":"brand-new-kind","timestamp":"2026-10-07T10:00:00Z"}"#),
            ("a line that doesn't parse", #"{"type":"assistant","message":{"content":"Shall I"#),
        ]
        for (what, line) in after {
            XCTAssertNil(claudeTail([Self.claudeQuestion, line])?.lastQuestion, what)
        }
    }

    /// The question has to be the message's final content block.
    func testClaudeQuestionMustBeTheFinalContentBlock() {
        func message(_ blocks: String) -> String {
            #"{"type":"assistant","timestamp":"2026-10-01T10:00:00Z","message":{"content":["# + blocks + "]}}"
        }
        let text = #"{"type":"text","text":"Run the migration?"}"#
        XCTAssertEqual(claudeTail([message(text)])?.lastQuestion, "Run the migration?")
        XCTAssertNil(claudeTail([message(text + #",{"type":"tool_use","name":"Bash","input":{}}"#)])?.lastQuestion)
        XCTAssertNil(claudeTail([message(text + #",{"type":"server_tool_use","name":"web_search"}"#)])?.lastQuestion)
        XCTAssertNil(claudeTail([message(text + #",{"type":"mystery"}"#)])?.lastQuestion)
        let synthetic = #"{"type":"assistant","timestamp":"2026-10-01T10:00:00Z","message":{"model":"<synthetic>","content":"Retry?"}}"#
        XCTAssertNil(claudeTail([synthetic])?.lastQuestion)
    }

    /// Activity is the last turn's own time. Nothing written after it moves
    /// it (an agent starting writes records), and a time that does not parse
    /// leaves it out rather than reach back to an older turn.
    func testClaudeActivityIsTheLastTurnsTimeOrNothing() {
        let resumed = [Self.claudeQuestion,
                       #"{"type":"attachment","attachment":{"type":"hook_success"},"timestamp":"2026-12-02T10:00:00Z"}"#,
                       #"{"type":"system","subtype":"informational","timestamp":"2026-12-02T10:00:01Z"}"#]
        XCTAssertEqual(claudeTail(resumed)?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"))
        XCTAssertEqual(claudeTail(resumed)?.lastQuestion, "Want me to run it?", "hook output is bookkeeping")
        let unstamped = [Self.claudeQuestion, #"{"type":"user","message":{"content":"ok"}}"#]
        XCTAssertNil(claudeTail(unstamped)?.lastActive)
        XCTAssertNil(claudeTail([#"{"type":"mode"}"#])?.lastActive)
    }

    /// A local command (`/cost`), a `!` shell command and injected context are
    /// not activity, though (as the user acting) they leave the question out.
    /// Harness attachments are bookkeeping; a prompt queued mid-turn, or an
    /// attachment of no known kind, is not.
    func testClaudeLocalCommandsAreNotActivityAndAttachmentsAreBookkeeping() {
        let cost = [Self.claudeQuestion,
                    #"{"type":"user","isMeta":true,"timestamp":"2026-12-02T10:00:00Z","message":{"content":"<local-command-caveat>Caveat: ...</local-command-caveat>"}}"#,
                    #"{"type":"user","timestamp":"2026-12-02T10:00:00Z","message":{"content":"<command-name>/cost</command-name>\n<command-message>cost</command-message>\n<command-args></command-args>"}}"#,
                    #"{"type":"user","timestamp":"2026-12-02T10:00:01Z","message":{"content":"<local-command-stdout>Total cost: $0.10</local-command-stdout>"}}"#,
                    #"{"type":"user","timestamp":"2026-12-02T10:00:02Z","message":{"content":[{"type":"text","text":"<bash-input>ls</bash-input>"}]}}"#,
                    #"{"type":"user","isMeta":true,"timestamp":"2026-12-02T10:00:03Z","message":{"content":[{"type":"text","text":"Base directory for this skill: /x"}]}}"#,
                    #"{"type":"attachment","attachment":{"type":"edited_text_file"},"timestamp":"2026-12-02T10:00:04Z"}"#]
        XCTAssertEqual(claudeTail(cost)?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"))
        XCTAssertNil(claudeTail(cost)?.lastQuestion)
        let attached = [Self.claudeQuestion,
                        #"{"type":"attachment","attachment":{"type":"edited_text_file"},"timestamp":"2026-12-02T10:00:04Z"}"#,
                        #"{"type":"attachment","attachment":{"type":"total_tokens_reminder"},"timestamp":"2026-12-02T10:00:05Z"}"#]
        XCTAssertEqual(claudeTail(attached)?.lastQuestion, "Want me to run it?")
        XCTAssertEqual(claudeTail(attached)?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"))
        let queued = [Self.claudeQuestion, #"{"type":"attachment","attachment":{"type":"queued_command","prompt":"go"}}"#]
        XCTAssertNil(claudeTail(queued)?.lastQuestion)
        let unknown = [Self.claudeQuestion, #"{"type":"attachment"}"#]
        XCTAssertNil(claudeTail(unknown)?.lastQuestion)
        for flagged in [#"{"type":"user","isCompactSummary":true,"isVisibleInTranscriptOnly":true,"timestamp":"2026-12-02T10:00:00Z","message":{"content":"This session is being continued..."}}"#,
                        #"{"type":"assistant","isApiErrorMessage":true,"timestamp":"2026-12-02T10:00:00Z","message":{"model":"<synthetic>","content":[{"type":"text","text":"API Error: 500"}]}}"#] {
            XCTAssertEqual(claudeTail([Self.claudeQuestion, flagged])?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"))
            XCTAssertNil(claudeTail([Self.claudeQuestion, flagged])?.lastQuestion)
        }
        let aborted = #"{"type":"assistant","isAbortedMidStream":true,"timestamp":"2026-12-02T10:00:00Z","message":{"content":"Shall I go on?"}}"#
        XCTAssertEqual(claudeTail([aborted])?.lastActive, TranscriptText.parseDate("2026-12-02T10:00:00Z"))
        XCTAssertNil(claudeTail([aborted])?.lastQuestion)
        let typed = [Self.claudeQuestion, #"{"type":"user","timestamp":"2026-12-02T10:00:00Z","message":{"content":"<b>yes</b> run it"}}"#]
        XCTAssertNil(claudeTail(typed)?.lastQuestion, "a prompt starting with other markup is a reply")
        XCTAssertEqual(claudeTail(typed)?.lastActive, TranscriptText.parseDate("2026-12-02T10:00:00Z"))
    }

    func testClaudeToolOnlyMessageSupersedesTheQuestionAndSuppliesActivity() {
        let input = Data("""
            {"type":"assistant","timestamp":"2026-10-01T10:00:00Z","message":{"content":"Run the migration?"}}
            {"type":"user","timestamp":"2026-10-01T10:01:00Z","message":{"content":"Yes"}}
            {"type":"assistant","timestamp":"2026-10-01T10:02:00Z","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"fixture"}}]}}
            """.utf8)
        let tail = claude.conversationTail(input, startsAtBeginning: true)
        XCTAssertNil(tail?.lastQuestion)
        XCTAssertEqual(tail?.lastActive, TranscriptText.parseDate("2026-10-01T10:02:00Z"))
    }

    /// As Codex ends a turn today: the answer, then usage, token counts and
    /// the task's completion, all bookkeeping.
    func testCodexTailKeepsAQuestionOnlyBookkeepingFollows() {
        let answer = #"{"timestamp":"2026-10-01T10:00:00Z","type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Tests pass. Should I push?"}],"phase":"final_answer"}}"#
        let lines = [
            #"{"timestamp":"2026-10-01T09:59:00Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"Reasoning"}}}"#,
            #"{"timestamp":"2026-10-01T09:59:01Z","type":"response_item","payload":{"type":"reasoning","summary":[]}}"#,
            #"{"timestamp":"2026-10-01T09:59:59Z","type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage"}}}"#,
            answer,
            #"{"timestamp":"2026-10-01T10:00:01Z","type":"token_usage_record","payload":{"usage":{}}}"#,
            #"{"timestamp":"2026-10-01T10:00:02Z","type":"event_msg","payload":{"type":"token_count","info":{}}}"#,
            #"{"timestamp":"2026-10-01T10:00:03Z","type":"event_msg","payload":{"type":"task_complete","last_agent_message":"Should I push?"}}"#,
        ]
        XCTAssertEqual(codexTail(lines)?.lastQuestion, "Should I push?")
        XCTAssertEqual(codexTail(lines)?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"))
        let event = #"{"timestamp":"2026-10-01T10:00:00Z","type":"event_msg","payload":{"type":"agent_message","message":"What about this? Want me to run it?"}}"#
        XCTAssertEqual(codexTail([event])?.lastQuestion, "Want me to run it?", "the older event shape")
        let prose = #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Ready?"},{"type":"output_text","text":"I can run it later."}]}}"#
        XCTAssertNil(codexTail([event, prose])?.lastQuestion, "a later answer without a question")
    }

    func testCodexAnythingButBookkeepingAfterTheQuestionLeavesItOut() {
        let asked = #"{"type":"event_msg","timestamp":"2026-10-01T10:00:00Z","payload":{"type":"agent_message","message":"Should I run the migration?"}}"#
        let after: [(String, String)] = [
            ("a reply", #"{"type":"event_msg","timestamp":"2026-10-01T10:01:00Z","payload":{"type":"user_message","message":"yes"}}"#),
            ("a function call", #"{"type":"response_item","timestamp":"2026-10-01T10:02:00Z","payload":{"type":"function_call","name":"shell","arguments":"{}","call_id":"c1"}}"#),
            ("a tool result", #"{"type":"response_item","timestamp":"2026-10-01T10:03:00Z","payload":{"type":"custom_tool_call_output","call_id":"c1","output":"done?"}}"#),
            ("reasoning", #"{"type":"response_item","timestamp":"2026-10-01T10:03:00Z","payload":{"type":"reasoning","summary":[]}}"#),
            ("injected context", #"{"type":"response_item","timestamp":"2026-10-01T10:03:00Z","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<environment_context>x</environment_context>"}]}}"#),
            ("another agent's message", #"{"type":"response_item","timestamp":"2026-10-01T10:03:00Z","payload":{"type":"agent_message","author":"/root/tests","content":[]}}"#),
            ("an aborted turn", #"{"type":"event_msg","timestamp":"2026-10-01T10:03:00Z","payload":{"type":"turn_aborted"}}"#),
            ("a record type this build doesn't know", #"{"type":"brand_new_kind","timestamp":"2026-10-01T10:03:00Z","payload":{}}"#),
        ]
        for (what, line) in after {
            XCTAssertNil(codexTail([asked, line])?.lastQuestion, what)
        }
        let call = after[1].1, output = after[2].1
        XCTAssertEqual(codexTail([asked, after[0].1, call, output])?.lastActive,
                       TranscriptText.parseDate("2026-10-01T10:03:00Z"), "a tool result is a turn")
        XCTAssertEqual(codexTail([asked, after[4].1])?.lastActive, TranscriptText.parseDate("2026-10-01T10:00:00Z"),
                       "injected context is no one's turn")
    }

    func testTailUsesRenderedMarkdownProseAndIgnoresQuestionsInsideCode() throws {
        func question(_ text: String) throws -> String? {
            let record: [String: Any] = ["type": "assistant", "message": ["content": text]]
            let bytes = try JSONSerialization.data(withJSONObject: record)
            return claude.conversationTail(bytes, startsAtBeginning: true)?.lastQuestion
        }
        XCTAssertEqual(try question("Migration is ready. **Want me to proceed?**  \n"), "Want me to proceed?")
        XCTAssertEqual(try question("The checks passed.\n\nProceed?  \n"), "Proceed?")
        XCTAssertNil(try question("Here is an example:\n\n    echo $?"))
        XCTAssertNil(try question("Want me to proceed?\n\n```sh\necho $?\n```"))
        XCTAssertNil(try question("Want me to proceed?\n\n~~~"))
        XCTAssertNil(try question("The exit status is `$?`"))
        XCTAssertNil(try question("The exit status is `$?`  \n"))
    }

    func testTailCapsAQuestionAt200Characters() {
        let question = "Could you \(String(repeating: "check ", count: 50))this?"
        let input = Data(#"{"type":"assistant","message":{"content":"Earlier sentence. \#(question)"}}"#.utf8)
        let extracted = claude.conversationTail(input, startsAtBeginning: true)?.lastQuestion
        XCTAssertEqual(extracted?.count, 200)
        XCTAssertTrue(extracted?.hasPrefix("Could you check ") == true)
    }

    // MARK: Names and selection

    func testCodexNamesCarryTheThreadAndTheRevertSelectionKey() {
        let canonical = codex.name(path: "/r/sessions/2026/10/01/rollout-2026-10-01T10-00-00-\(thread).jsonl")
        XCTAssertEqual(canonical, TranscriptName(threadID: thread, selectionKey: "2026-10-01T10-00-00-\(thread)"))
        let revert = codex.name(path: "rollout-2026-10-01T09-00-00-\(thread.uppercased())_\(revertID).jsonl")
        XCTAssertEqual(revert, TranscriptName(threadID: thread, selectionKey: "2026-10-01T09-00-00-\(revertID)"))
        for bad in ["rollout-codex.jsonl", "rollout-2026-02-30T10-00-00-\(thread).jsonl",
                    "rollout-2026-10-01T24-00-00-\(thread).jsonl", "rollout-2026-10-01T10-00-00-\(thread).json",
                    "rollout-2026-10-01T10-00-00-\(thread)_\(thread)_\(thread).jsonl"] {
            XCTAssertNil(codex.name(path: bad), bad)
        }
        XCTAssertEqual(claude.name(path: "/p/-work/abc.jsonl"), TranscriptName(threadID: "abc"))
        XCTAssertNil(claude.name(path: "/p/-work/abc.txt"))
        XCTAssertNil(claude.name(path: ".jsonl"))
    }

    func testCodexSelectsTheHighestKeyWithTheLaterPathBreakingTies() {
        let older = ("/a/rollout-old", TranscriptName(threadID: thread, selectionKey: "2026-10-01T09-00-00-a"))
        let newer = ("/a/rollout-new", TranscriptName(threadID: thread, selectionKey: "2026-10-01T10-00-00-a"))
        let tieLow = ("/a/x", TranscriptName(threadID: thread, selectionKey: "2026-10-01T10-00-00-a"))
        XCTAssertEqual(codex.select([older, newer].map { (path: $0.0, name: $0.1) }), "/a/rollout-new")
        XCTAssertEqual(codex.select([newer, tieLow].map { (path: $0.0, name: $0.1) }), "/a/x")
        XCTAssertEqual(codex.select([tieLow, newer].map { (path: $0.0, name: $0.1) }), "/a/x")
        XCTAssertNil(codex.select([]))
        XCTAssertNil(claude.select([(path: "/p/a.jsonl", name: TranscriptName(threadID: "a"))]))
    }

    func testCandidateRolesKeepAnOlderCanonicalRolloutBehindTheRevert() {
        let canonical = "/s/rollout-2026-10-01T09-00-00-\(thread).jsonl"
        let revert = "/s/rollout-2026-10-01T10-00-00-\(thread)_\(revertID).jsonl"
        let other = "/s/rollout-2026-10-01T08-00-00-\(revertID).jsonl"
        // The revert is selected; the older canonical file is only an alternate.
        let roles = TranscriptCandidates.assign(id: thread, format: codex, listed: [canonical, revert], hint: nil)
        XCTAssertEqual(roles, [.init(path: revert, role: .selected), .init(path: canonical, role: .alternate)])
        // An older canonical hint is not a separate candidate.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [canonical, revert], hint: canonical), roles)
        // A hint whose file is named for another thread is consulted after the selected file.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [canonical, revert], hint: other),
                       [.init(path: revert, role: .selected), .init(path: other, role: .hinted), .init(path: canonical, role: .alternate)])
        // A non-canonical hint, too.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [revert], hint: "/s/rollout-codex.jsonl"),
                       [.init(path: revert, role: .selected), .init(path: "/s/rollout-codex.jsonl", role: .hinted)])
        // A present same-thread hint the listing has not seen yet competes for selection.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [canonical], hint: revert),
                       [.init(path: revert, role: .selected), .init(path: canonical, role: .alternate)])
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [canonical], hint: revert, hintPresent: false),
                       [.init(path: canonical, role: .selected)])
        // With nothing listed, a same-thread hint is all there is.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [], hint: canonical, hintPresent: false),
                       [.init(path: canonical, role: .hinted)])
        // Files named for another thread never join this one's.
        XCTAssertEqual(TranscriptCandidates.assign(id: thread, format: codex, listed: [other], hint: nil), [])
    }

    func testAlternatesArePermittedOnlyPastMissingFilesAndTheFirstSurvivorDecides() {
        let roles: [TranscriptCandidates.Assignment] = [.init(path: "r", role: .selected), .init(path: "h", role: .hinted),
                                                        .init(path: "a", role: .alternate), .init(path: "b", role: .alternate)]
        func permitted(missing: Set<String>) -> [String] {
            TranscriptCandidates.permitted(roles, role: \.role, missing: { missing.contains($0.path) }).map(\.path)
        }
        XCTAssertEqual(permitted(missing: []), ["r", "h"])
        XCTAssertEqual(permitted(missing: ["r"]), ["r", "h", "a"], "the first surviving alternate decides; no further")
        XCTAssertEqual(permitted(missing: ["r", "a"]), ["r", "h", "a", "b"])
        XCTAssertEqual(permitted(missing: ["h"]), ["r", "h"], "a hint is outside the chain")
    }

    /// The chain is per agent: a surviving Claude alternate (no selection of
    /// its own) does not close Codex's chain, and vice versa.
    func testTheSelectionChainIsPerAgent() {
        struct C { let path: String; let role: CandidateRole; let agent: Agent }
        let candidates = [C(path: "claude", role: .alternate, agent: .claude),
                          C(path: "codex-new", role: .selected, agent: .codex),
                          C(path: "codex-old", role: .alternate, agent: .codex)]
        let permitted = TranscriptCandidates.permitted(candidates, role: \.role, missing: { _ in false },
                                                       group: { AnyHashable($0.agent) }).map(\.path)
        XCTAssertEqual(permitted, ["claude", "codex-new"])
        let ungrouped = TranscriptCandidates.permitted(candidates, role: \.role, missing: { _ in false }).map(\.path)
        XCTAssertEqual(ungrouped, ["claude"], "one chain for all agents hides the Codex selection")
    }

    func testClaudeTriesTheHintFirstThenEveryFileNamedForTheSession() {
        let roles = TranscriptCandidates.assign(id: "id", format: claude,
            listed: ["/p/-b/id.jsonl", "/p/-a/id.jsonl", "/p/-a/other.jsonl"], hint: "/p/-b/id.jsonl")
        XCTAssertEqual(roles, [.init(path: "/p/-b/id.jsonl", role: .hinted), .init(path: "/p/-a/id.jsonl", role: .alternate)])
        XCTAssertEqual(TranscriptCandidates.permitted(roles, role: \.role, missing: { _ in false }), roles)
    }

    // MARK: Identity

    func testClaudeIdentityIsTheFirstTypedSessionIDAndAnExhaustedScanIsIncomplete() {
        XCTAssertEqual(claude.identity(lines: lines(#"{"sessionId":"x"}"#, #"{"type":"user","sessionId":"id"}"#), expecting: "id"), .verified)
        XCTAssertEqual(claude.identity(lines: lines(#"{"type":"user","sessionId":"other"}"#, #"{"type":"user","sessionId":"id"}"#), expecting: "id"), .mismatch)
        XCTAssertEqual(claude.identity(lines: lines("garbage", #"{"type":"system"}"#), expecting: "id"), .incomplete)
        XCTAssertEqual(claude.identity(lines: [Data](), expecting: "id"), .incomplete)
        XCTAssertEqual(claude.identityScan, .lines(maxBytes: 1024 * 1024))
    }

    func testCodexIdentityReadsTheParsersThreadIDFromTheHeaderOnly() {
        XCTAssertEqual(codex.identity(lines: lines(#"{"type":"session_meta","payload":{"session_id":"s"}}"#), expecting: "s"), .verified)
        XCTAssertEqual(codex.identity(lines: lines(#"{"type":"session_meta","payload":{"id":"own","session_id":"root"}}"#), expecting: "root"), .mismatch)
        XCTAssertEqual(codex.identity(lines: lines(#"{"type":"event_msg"}"#, #"{"type":"session_meta","payload":{"id":"s"}}"#), expecting: "s"), .incomplete)
        XCTAssertEqual(codex.identityScan, .firstLine(maxBytes: 64 * 1024))
    }

    // MARK: Adoption headers

    func testCodexHeaderExcludesSubagentsAndOtherRecordsAndThrowsOnPartialMetadata() throws {
        let ok = try codex.header(firstLine: Data(#"{"type":"session_meta","payload":{"id":"a","cwd":"/w","timestamp":"2026-01-01T00:00:00Z"}}"#.utf8))
        XCTAssertEqual(ok, AdoptionCandidate(id: "a", cwd: "/w", createdAt: Date(timeIntervalSince1970: 1_767_225_600)))
        XCTAssertNil(try codex.header(firstLine: Data(#"{"type":"event_msg","payload":{}}"#.utf8)))
        XCTAssertNil(try codex.header(firstLine: Data(#"{"type":"session_meta","payload":{"id":"a","cwd":"/w","timestamp":"2026-01-01T00:00:00Z","thread_source":"subagent"}}"#.utf8)))
        XCTAssertNil(try codex.header(firstLine: Data(#"{"type":"session_meta","payload":{"id":"a","source":{"subagent":{}}}}"#.utf8)))
        for partial in [#"{"type":"session_meta","payload":{"id":"a","cwd":"/w"}}"#,
                        #"{"type":"session_meta","payload":{"id":"a","timestamp":"2026-01-01T00:00:00Z"}}"#,
                        #"{"payload":{}}"#, #"{"type":"session_meta"}"#, "{partial", ""] {
            XCTAssertThrowsError(try codex.header(firstLine: Data(partial.utf8)), partial)
        }
        XCTAssertNil(try claude.header(firstLine: Data(#"{"type":"user"}"#.utf8)))
    }

    // MARK: Facts

    func testFactsCarryTheCallersLocatorAndSelectionKeyOnAnyHost() throws {
        let path = "/home/me/.x/sessions/rollout-2026-10-01T10-00-00-\(thread).jsonl"
        let facts = codex.facts(bytes(#"{"type":"session_meta","payload":{"id":"\#(thread)","cwd":"/w"}}"# + "\n" +
                                      #"{"type":"event_msg","payload":{"type":"user_message","message":"hi"}}"#),
                                name: codex.name(path: path), locator: locator(path),
                                modifiedAt: Date(timeIntervalSince1970: 5), shared: .empty)
        let s = try summary(facts)
        XCTAssertEqual(s.locator, locator(path))
        XCTAssertEqual(s.selectionKey, "2026-10-01T10-00-00-\(thread)")
        XCTAssertEqual(s.modifiedAt, Date(timeIntervalSince1970: 5))
        XCTAssertEqual(s.firstPrompt, "hi")
        let claudeFacts = try summary(claude.facts(bytes(#"{"type":"system"}"#), name: claude.name(path: "/p/-work-x/id.jsonl"),
                                                   locator: locator("/p/-work-x/id.jsonl"), modifiedAt: .distantPast, shared: .empty))
        XCTAssertEqual(claudeFacts.id, "id")
        XCTAssertNil(claudeFacts.selectionKey)
        XCTAssertEqual(claudeFacts.directoryHint, "/work/x")
    }

    /// A6(b): a prompt only in the tail is a later-prompt hint, never the first prompt.
    func testATailOnlyPromptIsAHintForBothAgents() throws {
        let claudeBytes = TranscriptBytes(head: Data(#"{"type":"system","cwd":"/w"}"#.utf8),
                                          tail: Data("\n{\"type\":\"user\",\"message\":{\"content\":\"late\"}}".utf8),
                                          fileSize: 200_000, window: 64)
        let c = try summary(claude.facts(claudeBytes, name: nil, locator: locator("/p/-w/i.jsonl"), modifiedAt: .distantPast, shared: .empty))
        XCTAssertNil(c.firstPrompt)
        XCTAssertEqual(c.laterPromptHint, "late")
        let codexBytes = TranscriptBytes(head: Data(#"{"type":"session_meta","payload":{"id":"t"}}"#.utf8),
                                         tail: Data("\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"user_message\",\"message\":\"late\"}}".utf8),
                                         fileSize: 2_000_000, window: 64, widerHead: Data())
        let x = try summary(codex.facts(codexBytes, name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty))
        XCTAssertNil(x.firstPrompt)
        XCTAssertEqual(x.laterPromptHint, "late")
    }

    func testCodexAsksForOneWiderHeadOnlyWhenTheHeadIsNotTheWholeFile() throws {
        let header = #"{"type":"session_meta","payload":{"id":"t","cwd":"/w"}}"#
        let prompt = #"{"type":"event_msg","payload":{"type":"user_message","message":"deep prompt"}}"#
        let head = Data((header + "\n" + #"{"type":"response_item","payload":{"role":"user","content":"x"}}"#).utf8)
        let partial = TranscriptBytes(head: head, tail: nil, fileSize: 500_000, window: head.count)
        XCTAssertEqual(codex.facts(partial, name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty),
                       .needsWiderHead(bytes: CodexFormat.promptScanBytes))
        let wider = partial.with(widerHead: Data((header + "\n" + prompt).utf8))
        XCTAssertEqual(try summary(codex.facts(wider, name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty)).firstPrompt,
                       "deep prompt")
        // A wider head with no prompt either is an answer, not another request.
        let none = partial.with(widerHead: head)
        XCTAssertNil(try summary(codex.facts(none, name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty)).firstPrompt)
        // A head that is the whole file needs no second read.
        XCTAssertNil(try summary(codex.facts(bytes(header), name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty)).firstPrompt)
    }

    func testUnparseableBytesAreNotSessions() {
        for text in ["", #"{"note":1}"#] {
            XCTAssertEqual(claude.facts(bytes(text), name: nil, locator: locator("/p/-w/i.jsonl"), modifiedAt: .distantPast, shared: .empty), .unparseable)
        }
        for text in ["", #"{"type":"event_msg"}"#, #"{"type":"session_meta","payload":{"id":"t","thread_source":"subagent"}}"#,
                     #"{"type":"session_meta","payload":{"cwd":"/w"}}"#] {
            XCTAssertEqual(codex.facts(bytes(text), name: nil, locator: locator("/s/r.jsonl"), modifiedAt: .distantPast, shared: .empty), .unparseable, text)
        }
    }

    // MARK: Shared facts

    func testCodexSharedFactsPreferTheEarliestHistoryPromptThenTheIndexName() {
        let history = Data("""
        {"session_id":"a","ts":20,"text":"later"}
        {"session_id":"a","ts":10,"text":"  first   prompt "}
        {"session_id":"b","ts":10,"text":"   "}
        """.utf8)
        let index = Data("""
        {"id":"a","thread_name":"name a"}
        {"id":"b","thread_name":"old b"}
        {"id":"b","thread_name":"name b"}
        """.utf8)
        let facts = codex.sharedFacts([CodexFormat.historyInput: history, CodexFormat.sessionIndexInput: index])
        XCTAssertEqual(facts.titles, ["a": "first prompt", "b": "name b"])
        XCTAssertEqual(facts.prompts, ["a": "first prompt"])
        XCTAssertEqual(codex.sharedFacts([:]), .empty)
        XCTAssertEqual(codex.sharedFacts([CodexFormat.historyInput: Data([0xff, 0xfe])]), .empty)
        XCTAssertEqual(codex.sharedInputs, ["history.jsonl", "session_index.jsonl"])
        XCTAssertEqual(claude.sharedInputs, [])
        XCTAssertEqual(claude.sharedFacts([CodexFormat.historyInput: history]), .empty)
    }

    func testCodexTitlesComeFromTheSharedFactsHandedIn() throws {
        let s = try summary(codex.facts(bytes(#"{"type":"session_meta","payload":{"id":"t"}}"#), name: nil, locator: locator("/s/r.jsonl"),
                                        modifiedAt: .distantPast, shared: SharedFacts(titles: ["t": "shared"], prompts: ["t": "prompt"])))
        XCTAssertEqual(s.sharedTitle, "shared")
        XCTAssertEqual(s.historyPrompt, "prompt")
        XCTAssertEqual(s.titleFact, "shared")
    }

    // MARK: Rows from facts

    func testSessionCoreFillingTakesOnlyRecordedFacts() {
        let path = "/s/rollout-2026-10-01T10-00-00-\(thread).jsonl"
        let full = TranscriptSummary(id: thread, agent: .codex, locator: locator(path), modifiedAt: Date(timeIntervalSince1970: 9),
                                     cwd: "/w", firstPrompt: "prompt", lastEntryAt: Date(timeIntervalSince1970: 8),
                                     recordedTitle: nil, sharedTitle: "shared",
                                     laterPromptHint: "hint", legacyTitleHint: "legacy")
        let core = SessionCore(filling: full)
        XCTAssertEqual(core.host, HostID(rawValue: "box"))
        XCTAssertEqual(core.directory, "/w")
        XCTAssertEqual(core.directorySource, .transcript)
        XCTAssertEqual(core.title, "shared")
        XCTAssertEqual(core.lastActiveAt, Date(timeIntervalSince1970: 8), "the last entry, not the file's time")
        let bare = SessionCore(filling: TranscriptSummary(id: "c", agent: .claude, locator: locator("/p/-w/c.jsonl"), modifiedAt: .distantPast,
                                                          directoryHint: "/w", laterPromptHint: "hint", legacyTitleHint: "legacy"))
        XCTAssertNil(bare.directory)
        XCTAssertNil(bare.directorySource)
        XCTAssertNil(bare.title, "hints and placeholders are never stored")
        XCTAssertNil(bare.lastActiveAt, "a file with no stamped entry states no activity")
    }

    // MARK: Last entry

    /// Claude appends untimestamped bookkeeping as it exits (seen on every
    /// tab when Temple quits). The session last did something at the last
    /// stamped entry, not when those lines landed.
    func testClaudesLastEntryIgnoresTheBookkeepingItWritesOnExit() throws {
        let lines = [
            #"{"type":"user","sessionId":"c1","cwd":"/w","timestamp":"2026-10-09T17:40:00.000Z","message":{"role":"user","content":"hello"}}"#,
            #"{"type":"system","subtype":"away_summary","sessionId":"c1","timestamp":"2026-10-09T17:47:27.772Z"}"#,
            #"{"type":"last-prompt","lastPrompt":"hello","sessionId":"c1"}"#,
            #"{"type":"cost-state","sessionId":"c1","totalCostUSD":1}"#,
        ]
        let quit = try XCTUnwrap(TranscriptText.parseDate("2026-10-15T16:10:07.503Z"))
        let summary = try XCTUnwrap(claudeSummary(lines, modifiedAt: quit))
        XCTAssertEqual(summary.lastEntryAt, TranscriptText.parseDate("2026-10-09T17:47:27.772Z"))
        XCTAssertEqual(summary.modifiedAt, quit)
    }

    /// The tail is where the last entry is when the file outgrows the head.
    func testClaudesLastEntryComesFromTheTail() throws {
        let head = Data((#"{"type":"user","sessionId":"c1","timestamp":"2026-10-01T00:00:00Z","message":{"content":"first"}}"# + "\n").utf8)
        let tail = Data((#"{"type":"assistant","sessionId":"c1","timestamp":"2026-10-02T00:00:00Z","message":{"content":"later"}}"# + "\n"
                         + #"{"type":"cost-state","sessionId":"c1"}"# + "\n").utf8)
        let bytes = TranscriptBytes(head: head, tail: tail, fileSize: head.count + tail.count + 1_000_000, window: head.count)
        guard case .summary(let summary) = ClaudeFormat().facts(bytes, name: nil, locator: locator("/p/-w/c1.jsonl"),
                                                                 modifiedAt: .distantFuture, shared: .empty)
        else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.lastEntryAt, TranscriptText.parseDate("2026-10-02T00:00:00Z"))
        XCTAssertEqual(summary.createdAt, TranscriptText.parseDate("2026-10-01T00:00:00Z"))
    }

    /// A stamp from a clock ahead of the file's own is held to the file's time.
    func testALastEntryIsNeverLaterThanTheFile() throws {
        let line = #"{"type":"user","sessionId":"c1","timestamp":"2030-01-01T00:00:00Z","message":{"content":"x"}}"#
        let written = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(try XCTUnwrap(claudeSummary([line], modifiedAt: written)).lastEntryAt, written)
    }

    /// A stamp this build cannot read is skipped, not taken as "no date".
    func testAnUnreadableLastStampFallsBackToTheOneBefore() throws {
        let lines = [
            #"{"type":"user","sessionId":"c1","timestamp":"2026-10-09T17:40:00.000Z","message":{"content":"hello"}}"#,
            #"{"type":"system","sessionId":"c1","timestamp":"2026-10-09T17:41:00Z"}"#,
            #"{"type":"system","sessionId":"c1","timestamp":""}"#,
            #"{"type":"system","sessionId":"c1","timestamp":"yesterday"}"#,
            #"{"type":"system","sessionId":"c1","timestamp":1760000000}"#,
            #"{"type":"system","sessionId":"c1","timestamp":null}"#,
        ]
        let summary = try XCTUnwrap(claudeSummary(lines, modifiedAt: .distantFuture))
        XCTAssertEqual(summary.lastEntryAt, TranscriptText.parseDate("2026-10-09T17:41:00Z"))
        let none = try XCTUnwrap(claudeSummary([#"{"type":"user","sessionId":"c1","message":{"content":"x"}}"#],
                                               modifiedAt: .distantFuture))
        XCTAssertNil(none.lastEntryAt, "no stamp, no date: never the file's time")
    }

    func testCodexsLastEntryIsItsLastStampedLine() throws {
        let path = "/s/rollout-2026-10-01T10-00-00-\(thread).jsonl"
        let text = [
            #"{"timestamp":"2026-10-01T10:00:00.000Z","type":"session_meta","payload":{"id":"\#(thread)","cwd":"/w","timestamp":"2026-10-01T10:00:00.000Z"}}"#,
            #"{"timestamp":"2026-10-01T10:00:05.000Z","type":"event_msg","payload":{"type":"user_message","message":"go"}}"#,
            #"{"timestamp":"2026-10-03T08:30:00.250Z","type":"event_msg","payload":{"type":"agent_message","message":"done"}}"#,
            #"{"type":"something_unstamped","payload":{}}"#,
        ].joined(separator: "\n") + "\n"
        let data = Data(text.utf8)
        guard case .summary(let summary) = CodexFormat().facts(TranscriptBytes(head: data, tail: nil, fileSize: data.count),
                                                                name: nil, locator: locator(path),
                                                                modifiedAt: .distantFuture, shared: .empty)
        else { return XCTFail("expected a summary") }
        XCTAssertEqual(summary.lastEntryAt, TranscriptText.parseDate("2026-10-03T08:30:00.250Z"))
    }

    private func claudeSummary(_ lines: [String], modifiedAt: Date) -> TranscriptSummary? {
        let data = Data((lines.joined(separator: "\n") + "\n").utf8)
        guard case .summary(let summary) = ClaudeFormat().facts(TranscriptBytes(head: data, tail: nil, fileSize: data.count),
                                                                 name: nil, locator: locator("/p/-w/c1.jsonl"),
                                                                 modifiedAt: modifiedAt, shared: .empty)
        else { return nil }
        return summary
    }
}
