import Combine
import Foundation
import TempleCore

/// The command line for agents (docs/designs/agent-sessions.md): a session
/// named by id or handle, what it is doing by its own facts, and `wait`,
/// `read` and `send`. Every answer comes from the agent's transcript and, on
/// this Mac, its own state reports (ADR-052); Temple adds no reading of
/// titles or timing.
extension AppModel {
    // MARK: Naming

    /// The open tab an id or a handle names. A handle names a tab whatever
    /// its host; an id names a session on `host` (this Mac without one).
    func controlTab(_ name: String, host: String?) -> SessionTab? {
        if name.hasPrefix("t-") {
            return openSessions.tabs.first { $0.kind == .session && $0.handle == name }
        }
        return openSessions.openTab(for: SessionKey(id: name, host: HostID(cliValue: host ?? "")))
    }

    func notOpenTab(_ name: String, host: String?) -> ControlResponse {
        if name.hasPrefix("t-") { return .failure(.notFound, "No open tab has the handle \(name).") }
        let host = HostID(cliValue: host ?? "")
        let on = host.isLocal ? "" : " on \(host.displayName)"
        return .failure(.notFound, "No open session has the id \(name)\(on).")
    }

    // MARK: The transcript

    /// The most of a transcript one `wait` read takes: the end of it, on
    /// this Mac and on a host.
    static let waitReadBytes = 1 << 20
    /// How often `wait` reads a transcript: often on this Mac, where a read
    /// is a file's end; every few seconds on a host, where it is an exec.
    static let localPoll: Duration = .milliseconds(500)
    /// How long an agent's "blocked" for sign-in must hold before `wait`
    /// answers it.
    var blockedSettle: Duration { openSessions.blockedSettle }
    static let remotePoll: Duration = .seconds(3)

    /// The tab's transcript, its identity verified, and the source that
    /// reads it; nil while it has none (a new session before its first
    /// message, a pending Codex or Antigravity tab) or it can't be found.
    func conversationTranscript(_ tab: SessionTab) async -> (source: any HostSessionSource, locator: TranscriptLocator)? {
        guard let key = tab.sessionKey, let source = hostRegistry.entry(for: key.host)?.source else { return nil }
        if let locator = tab.conversation.locator, tab.conversation.verifiedID == key.id { return (source, locator) }
        var recorded: [TranscriptLocator] = []
        let row = controlRow(key)
        if let transcript = row?.transcript { recorded.append(transcript) }
        if let hint = tab.transcriptHint { recorded.append(hint) }
        if let path = row?.state.transcriptPath { recorded.append(TranscriptLocator(host: key.host, path: path)) }
        var tried = Set<TranscriptLocator>()
        func verified(_ candidates: [TranscriptLocator]) async -> TranscriptLocator? {
            for candidate in candidates where candidate.host == key.host && tried.insert(candidate).inserted {
                guard let check = try? await source.read(candidate, agent: tab.agent, expecting: key.id, facts: false),
                      check.identity == .verified else { continue }
                return candidate
            }
            return nil
        }
        var found = await verified(recorded)
        // Nothing on record is it (none yet, or it moved): look it up.
        if found == nil, let located = try? await source.locate([LocateRequest(id: key.id, agent: tab.agent, refresh: true)]) {
            found = await verified((located.candidates[key.id] ?? []).filter { candidate in
                guard candidate.agent == tab.agent, case .present = candidate.stat else { return false }
                return true
            }.map(\.locator))
        }
        // The tab may have closed, or moved to another session, meanwhile.
        guard tab.sessionKey == key else { return nil }
        guard let found else {
            if !tried.isEmpty { tab.conversation.locatedUnverified = true }
            return nil
        }
        tab.conversation.locatedUnverified = false
        tab.conversation.locator = found
        tab.conversation.verifiedID = key.id
        return (source, found)
    }

    /// A read of `locator` failed: it is found again next time (it may have
    /// moved, or gone). Not for a failure to reach the host: the file is
    /// where it was, and finding it again would go through the background
    /// reads' breaker.
    func forgetTranscript(_ tab: SessionTab, _ locator: TranscriptLocator, _ error: Error? = nil) {
        if case .transport? = error as? TranscriptReadError { return }
        guard tab.conversation.locator == locator else { return }
        tab.conversation.locator = nil
        tab.conversation.verifiedID = nil
    }

    /// Whether the tab's session may have a transcript already: resumed, or
    /// one is on record. A new session has none until its first message,
    /// so for it no transcript is a fact, not a failure to read one.
    func transcriptExpected(_ tab: SessionTab) -> Bool {
        guard let key = tab.sessionKey else { return false }
        if tab.isResume || tab.transcriptHint != nil || tab.conversation.locator != nil
            || tab.conversation.locatedUnverified { return true }
        let row = controlRow(key)
        return row?.transcript != nil || row?.state.transcriptPath != nil
    }

    /// The transcript's verdict for what the command line awaits (its last
    /// message, or the agent's own last one); nil when it can't be read.
    func conversationVerdict(_ tab: SessionTab) async -> ConversationProgress.Verdict? {
        guard let (source, locator) = await conversationTranscript(tab) else { return nil }
        let key = tab.sessionKey
        let before = tab.conversation
        var read: ConversationRead
        do {
            read = try await source.conversation(locator, agent: tab.agent, from: before.mark, maxBytes: Self.waitReadBytes)
            // The agent wrote more since the send than one read holds, and
            // the message hasn't been seen: once, read as far back as `read`
            // does.
            if let mark = before.mark, read.start > mark, before.messageAt == nil {
                read = try await source.conversation(locator, agent: tab.agent, from: mark, maxBytes: Self.readMaxBytes)
            }
        } catch {
            forgetTranscript(tab, locator, error)
            return nil
        }
        // A send after this read began, or another session in the tab
        // (a `/clear`): this read says nothing about it.
        guard tab.sessionKey == key, tab.conversation.mark == before.mark, tab.conversation.sentAt == before.sentAt,
              tab.conversation.expecting == before.expecting else { return nil }
        var verdict = ConversationProgress.verdict(read, agent: tab.agent, after: before.mark,
                                                   expecting: max(before.expecting, 1), texts: before.awaitedTexts,
                                                   seenAt: before.messageAt, sawRunning: before.sawRunning)
        // Still past it after that: the message is in what was written
        // since the send, before this read, and answered after.
        if verdict.messageAt == nil, let mark = before.mark, read.start > mark {
            verdict = ConversationProgress.verdict(read, agent: tab.agent, after: before.mark,
                                                   expecting: max(before.expecting, 1), texts: before.awaitedTexts,
                                                   seenAt: read.start, sawRunning: before.sawRunning)
        }
        // A read that began earlier may finish after one that saw more.
        tab.conversation.messageAt = tab.conversation.messageAt ?? verdict.messageAt
        // agy: only a run seen once the message is in its conversation is
        // the message's run (a queued message waits behind the one before).
        if read.running == true, verdict.messageAt != nil { tab.conversation.sawRunning = true }
        tab.conversation.stopped = verdict.stopped
        // Whether it is at rest now, by this read's last turn boundary (a
        // turn begun after the awaited one ended is work).
        tab.conversation.atRest = ConversationProgress.verdict(read, agent: tab.agent, after: nil).stopped
        return verdict
    }

    /// The most of a transcript's end an activity check reads.
    static let activityReadBytes = 256 * 1024

    /// Whether the agent is at rest now by its transcript, whatever was
    /// awaited: the last turn boundary in sight (a turn the agent began by
    /// itself after the one that answered is work). Nil when unreadable.
    func transcriptAtRest(_ tab: SessionTab) async -> Bool? {
        guard let (source, locator) = await conversationTranscript(tab) else { return nil }
        let key = tab.sessionKey
        let read: ConversationRead
        do {
            read = try await source.conversation(locator, agent: tab.agent, from: nil, maxBytes: Self.activityReadBytes)
        } catch {
            forgetTranscript(tab, locator, error)
            return nil
        }
        guard tab.sessionKey == key else { return nil }
        let atRest = ConversationProgress.verdict(read, agent: tab.agent, after: nil).stopped
        tab.conversation.atRest = atRest
        return atRest
    }

    /// An error the agent reported after the last message sent (this Mac).
    func reportedErrorSinceSend(_ tab: SessionTab) -> Bool {
        guard tab.remote == nil, let status = tab.programStatus, status.report.state == .error,
              let sent = tab.conversation.sentAt else { return false }
        return status.at >= sent
    }

    /// A message sent from here that the transcript has not answered yet.
    func messageOutstanding(_ tab: SessionTab) -> Bool {
        tab.conversation.mark != nil && tab.conversation.stopped == false && !reportedErrorSinceSend(tab)
    }

    // MARK: Activity

    /// Whether the tab's process has ended, by what this side can know: a
    /// local process's exit; on a host, a run Temple knows is over (a
    /// client that disconnected leaves the agent running there).
    func agentEnded(_ tab: SessionTab) -> Bool {
        guard let remote = tab.remote else {
            if case .exited = tab.activity { return true }
            return false
        }
        switch remote.phase {
        case .hostRestarted, .serverGone, .exitedEarly, .failedToStart, .needsDecision, .endedPending: return true
        default: return false
        }
    }

    /// What the agent is doing, by its own facts: a local tab's reports
    /// first (blocked, working, an error since the last send), then a
    /// message sent from here and not yet answered, then the transcript's
    /// last turn boundary (`read`: read now; otherwise what the last read
    /// found), then a local report of rest. Nil when none of them says.
    func agentActivity(_ tab: SessionTab, read: Bool) async -> ControlSession.Activity? {
        if agentEnded(tab) { return .exited }
        guard tab.hasSurface || tab.remote != nil else {
            if case .exited = tab.activity { return .exited }
            return nil
        }
        let report = tab.remote == nil ? tab.programStatus?.report.state : nil
        if report == .blocked { return .blocked }
        if report == .working { return .working }
        if reportedErrorSinceSend(tab) { return .stopped }
        var fresh = false
        if read, tab.conversation.mark != nil { fresh = await conversationVerdict(tab) != nil }
        if messageOutstanding(tab) { return .working }
        // That read also gave the last turn boundary.
        let atRest = read && !fresh ? await transcriptAtRest(tab) : tab.conversation.atRest
        if let atRest { return atRest ? .stopped : .working }
        switch report {
        case .idle?, .done?, .error?: return .stopped
        default: return nil
        }
    }

    /// `agentActivity` reading the transcript, for at most `window`: a host
    /// that is slow to answer leaves what is already known (`get`'s other
    /// reads are bounded the same way).
    /// `cached: false`: nil rather than what earlier reads found, for a
    /// decision that must rest on a read made now (close on a host).
    func agentActivity(_ tab: SessionTab, readingWithin window: Duration,
                       cached: Bool = true) async -> ControlSession.Activity? {
        var answer: ControlSession.Activity??
        let reading = Task { answer = .some(await agentActivity(tab, read: true)) }
        let deadline = ContinuousClock.now + window
        while answer == nil, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { break }
        }
        if let answer { return answer }
        reading.cancel()
        return cached ? await agentActivity(tab, read: false) : nil
    }

    // MARK: wait

    enum WaitOutcome {
        case stopped([ConversationEvent], clipped: Bool = false)
        case blocked
        case failed
        case exited
        case closed
    }

    /// One tab's transcript reads during a wait: one at a time, never in the
    /// way of the other tabs' (a slow host must not hold up an answer
    /// another tab already has, or the wait's own deadline).
    @MainActor final class WaitProbe {
        /// The session the wait is for: a tab that moves to another (a
        /// `/clear`, an in-agent resume) no longer shows it.
        var key: SessionKey?
        var reading: Task<Void, Never>?
        var found: WaitOutcome?
        var nextRead = ContinuousClock.now
        /// Since when the agent has said it is blocked, without a break.
        var blockedSince: ContinuousClock.Instant?
        /// `found` is "nothing was ever sent", true only while that holds.
        var foundUntouched = false
        /// A read has finished: `--timeout 0` checks once, it doesn't skip.
        var readOnce = false
        init(key: SessionKey?) { self.key = key }
    }

    func waitForSessions(_ request: ControlRequest) async -> ControlResponse {
        let names = request.ids ?? request.id.map { [$0] } ?? []
        guard !names.isEmpty else { return .failure(.invalid, "sessions wait needs an id or a handle") }
        var tabs: [SessionTab] = []
        for name in names {
            guard let tab = controlTab(name, host: request.host) else { return notOpenTab(name, host: request.host) }
            if !tabs.contains(where: { $0 === tab }) { tabs.append(tab) }
        }
        let limit = min(max(request.timeout ?? ControlProtocol.maxWait, 0), ControlProtocol.maxWait)
        let deadline = ContinuousClock.now + .milliseconds(Int(limit * 1000))
        let probes = tabs.map { WaitProbe(key: $0.sessionKey) }
        defer { probes.forEach { $0.reading?.cancel() } }
        var lastSession: [ObjectIdentifier: ControlSession] = [:]
        while true {
            if openSessions.isQuitting { return Self.quitting }
            for (tab, probe) in zip(tabs, probes) {
                let key = ObjectIdentifier(tab)
                // Closed, or showing another session now (a pending tab
                // learning its id is the same session): it is gone for this wait.
                guard openSessions.tabs.contains(where: { $0 === tab }),
                      probe.key == nil || tab.sessionKey == probe.key else {
                    return waitAnswer(.closed, session: lastSession[key] ?? controlSession(tab))
                }
                // A pending tab's first id is the session the wait is for.
                if probe.key == nil, let bound = tab.sessionKey, !tab.isProvisional { probe.key = bound }
                lastSession[key] = controlSession(tab)
                if agentEnded(tab) { return waitAnswer(.exited, tab: tab) }
                // A question lasts; a report of one that clears by itself
                // does not (Antigravity says "Sign in required" for the
                // second or two it takes to sign itself in at launch).
                if tab.remote == nil, let report = tab.programStatus?.report, report.state == .blocked {
                    // A question or a permission is answered at once.
                    guard report.kind == .auth else { return waitAnswer(.blocked, tab: tab) }
                    let since = probe.blockedSince ?? ContinuousClock.now
                    probe.blockedSince = since
                    if ContinuousClock.now - since >= blockedSettle { return waitAnswer(.blocked, tab: tab) }
                } else {
                    probe.blockedSince = nil
                }
                if reportedErrorSinceSend(tab) { return waitAnswer(.failed, tab: tab) }
                // While a question may be standing, nothing else answers.
                // "Nothing sent" holds only while nothing has been sent.
                if probe.foundUntouched, tab.inputSubmitted || tab.conversation.mark != nil || tab.launchPrompt != nil {
                    probe.found = nil; probe.foundUntouched = false
                }
                if let found = probe.found, probe.blockedSince == nil { return waitAnswer(found, tab: tab) }
                let now = ContinuousClock.now
                guard probe.reading == nil, now >= probe.nextRead else { continue }
                probe.nextRead = now + (tab.remote == nil ? Self.localPoll : Self.remotePoll)
                probe.reading = Task { [weak self] in
                    defer { probe.reading = nil; probe.readOnce = true }
                    guard let self else { return }
                    let sentAt = tab.conversation.sentAt
                    if let verdict = await self.conversationVerdict(tab), verdict.stopped {
                        // Its answer only while it shows the same session.
                        if probe.key == nil || tab.sessionKey == probe.key { probe.found = .stopped(verdict.replies, clipped: verdict.clipped) }
                        return
                    }
                    // A new session nobody has written to has nothing to
                    // wait for. Only a known-new one, still so after the
                    // look (a send may have come meanwhile): a transcript
                    // that exists and can't be read now is no answer.
                    let untouched: @MainActor () -> Bool = {
                        tab.conversation.mark == nil && tab.conversation.sentAt == sentAt && tab.launchPrompt == nil
                            && !tab.inputSubmitted && !self.transcriptExpected(tab)
                    }
                    guard untouched(), await self.conversationTranscript(tab) == nil, untouched() else { return }
                    probe.found = .stopped([])
                    probe.foundUntouched = true
                }
            }
            // `--timeout 0` checks once: a session not read yet gets its
            // first read, within a grace (a host may be slow). A longer
            // wait had its chances; a slow read doesn't hold it up.
            let unread = limit == 0 && zip(tabs, probes).contains { tab, probe in
                !probe.readOnce && ContinuousClock.now < deadline + (tab.remote == nil ? .seconds(2) : .seconds(8))
            }
            if ContinuousClock.now >= deadline, !unread {
                var sessions: [ControlSession] = []
                for tab in tabs {
                    var session = lastSession[ObjectIdentifier(tab)] ?? controlSession(tab)
                    if openSessions.tabs.contains(where: { $0 === tab }) {
                        session.activity = await agentActivity(tab, read: false)
                    }
                    sessions.append(session)
                }
                return ControlResponse(sessions: sessions, reason: .timeout, messages: [])
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return Self.expired }
        }
    }

    private func waitAnswer(_ outcome: WaitOutcome, tab: SessionTab) -> ControlResponse {
        var session = controlSession(tab)
        switch outcome {
        // The turn that answered has ended; the agent may have begun
        // another by itself since (the same read says).
        case .stopped: session.activity = tab.conversation.atRest == false ? .working : .stopped
        case .failed: session.activity = .stopped
        case .blocked: session.activity = .blocked
        case .exited: session.activity = .exited
        case .closed: break
        }
        return waitAnswer(outcome, session: session)
    }

    private func waitAnswer(_ outcome: WaitOutcome, session: ControlSession) -> ControlResponse {
        switch outcome {
        case .stopped(let replies, let clipped):
            // The last replies that fit the answer (a turn may say a lot);
            // `truncated` when earlier ones were left out.
            let all = replies.map { ControlMessage(role: .assistant, text: $0.text, at: $0.at) }
            let kept = Self.newestThatFit(all)
            return ControlResponse(session: session, reason: .stopped, messages: kept,
                                   truncated: kept.count < all.count || clipped ? true : nil)
        case .blocked: return ControlResponse(session: session, reason: .blocked, messages: [])
        case .failed: return ControlResponse(session: session, reason: .failed, messages: [])
        case .exited: return ControlResponse(session: session, reason: .exited, messages: [])
        case .closed: return ControlResponse(session: session, reason: .closed, messages: [])
        }
    }

    // MARK: read

    /// What `read` may answer with: well under one message's limit.
    nonisolated static let readAnswerBytes = 256 * 1024
    /// How far back `read` widens its read of a transcript.
    static let readMaxBytes = 8 << 20

    func readSession(_ request: ControlRequest) async -> ControlResponse {
        guard let name = request.id else { return .failure(.invalid, "sessions read needs an id or a handle") }
        guard let tab = controlTab(name, host: request.host) else { return notOpenTab(name, host: request.host) }
        let limit = min(max(request.limit ?? 20, 1), 1000)
        var events: [ConversationEvent] = []
        var unavailable = false
        var olderUnread = false
        var atRest: Bool?
        let key = tab.sessionKey
        if let (source, locator) = await conversationTranscript(tab) {
            var bytes = 256 * 1024
            while true {
                let read: ConversationRead
                do {
                    read = try await source.conversation(locator, agent: tab.agent, from: nil, maxBytes: bytes)
                } catch {
                    forgetTranscript(tab, locator, error)
                    unavailable = true
                    break
                }
                events = read.events.filter { $0.kind == .message || $0.kind == .reply }
                olderUnread = read.start > 0
                atRest = ConversationProgress.verdict(read, agent: tab.agent, after: nil).stopped
                if events.count >= limit || read.start == 0 || bytes >= Self.readMaxBytes { break }
                bytes *= 4
            }
        } else if transcriptExpected(tab) {
            unavailable = true
        }
        guard openSessions.tabs.contains(where: { $0 === tab }) else { return notOpenTab(name, host: request.host) }
        guard tab.sessionKey == key else {
            return .failure(.refused, "The tab moved to another session (a /clear or /resume) while Temple read it.")
        }
        // Messages it couldn't read are not "no messages": refused, unless
        // the screen was asked for, which it still shows.
        if unavailable, request.screen != true {
            return .failure(.refused, "Temple couldn't read the session's transcript now. `--screen` shows its terminal.",
                            reason: .transcriptUnavailable)
        }
        let wanted = events.suffix(limit).map {
            ControlMessage(role: $0.kind == .message ? .user : .assistant, text: $0.text, at: $0.at)
        }
        let messages = Self.newestThatFit(Array(wanted))
        let truncated = messages.count < wanted.count || unavailable || (olderUnread && events.count < limit)
        if let atRest { tab.conversation.atRest = atRest }
        // A message sent and not yet seen answered: read says what it is now.
        if !unavailable, tab.conversation.mark != nil, tab.conversation.stopped != true {
            _ = await conversationVerdict(tab)
        }
        var session = controlSession(tab)
        session.activity = await agentActivity(tab, read: false)
        let lines = request.screen == true ? Self.boundScreenLines(tab.surface?.visibleLines() ?? []) : nil
        return ControlResponse(session: session, screenLines: lines, messages: messages, truncated: truncated)
    }

    /// The newest of `messages` whose encoded size fits `budget` (escaping
    /// included), oldest first.
    nonisolated static func newestThatFit(_ messages: [ControlMessage], budget: Int = readAnswerBytes) -> [ControlMessage] {
        let encoder = JSONEncoder()
        var kept: [ControlMessage] = []
        var used = 0
        for message in messages.reversed() {
            used += ((try? encoder.encode(message))?.count ?? message.text.utf8.count * 6) + 8
            if used > budget { break }
            kept.append(message)
        }
        return kept.reversed()
    }

    // MARK: send

    /// The most one message may be, after cleaning (and a first prompt).
    nonisolated static let maxMessageBytes = 16 * 1024

    /// What is typed: control characters other than tab and newline
    /// removed (C0, DEL, and C1, which includes an 8-bit CSI that could end
    /// a paste early), line ends made `\n`, trailing newlines dropped.
    nonisolated static func cleanMessage(_ text: String) -> String {
        let unified = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var scalars = String.UnicodeScalarView()
        for scalar in unified.unicodeScalars {
            let value = scalar.value
            if value == 0x0a || value == 0x09 { scalars.append(scalar); continue }
            if value < 0x20 || value == 0x7f || (0x80...0x9f).contains(value) { continue }
            scalars.append(scalar)
        }
        var cleaned = String(scalars)
        while cleaned.hasSuffix("\n") { cleaned.removeLast() }
        return cleaned
    }

    /// Why a message can't reach the agent's input now, if it can't.
    func sendRefusal(_ tab: SessionTab) -> ControlResponse? {
        if agentEnded(tab) {
            return .failure(.refused, "Its agent has exited.", reason: .exited)
        }
        if let remote = tab.remote {
            guard remote.phase == .connected, remote.evidenceSeen, tab.hasLiveProcess else {
                return .failure(.refused, "Its connection to \(tab.host.displayName) is not up, or has shown no sign of the session yet.",
                                reason: .notConnected)
            }
            return nil
        }
        guard tab.hasSurface else {
            return .failure(.refused, "Its agent was never launched. `temple sessions open` launches it.", reason: .notLaunched)
        }
        guard tab.hasLiveProcess else { return .failure(.refused, "Its agent has exited.", reason: .exited) }
        if let report = tab.programStatus?.report, report.state == .blocked {
            let what = report.kind.map { " (\($0.rawValue))" } ?? ""
            return .failure(.refused, "Its agent is asking for something\(what): Return would answer it. "
                            + "Answer it in its tab (`temple sessions open`), then send again.", reason: .blocked)
        }
        return nil
    }

    func sendToSession(_ request: ControlRequest, commit: ControlCommit) async -> ControlResponse {
        guard let name = request.id else { return .failure(.invalid, "sessions send needs an id or a handle") }
        guard let text = request.text else { return .failure(.invalid, "sessions send needs a message") }
        let message = Self.cleanMessage(text)
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalid, "The message is empty.")
        }
        guard message.utf8.count <= Self.maxMessageBytes else {
            return .failure(.refused, "The message is \(message.utf8.count) bytes; the most is \(Self.maxMessageBytes). "
                            + "Put longer work in a file and send its path.", reason: .tooLong)
        }
        guard let tab = controlTab(name, host: request.host) else { return notOpenTab(name, host: request.host) }
        if let refusal = sendRefusal(tab) { return refusal }
        // The session it was sent to: a `/clear` or `/resume` meanwhile
        // moves the tab to another, which this message was not for.
        let key = tab.sessionKey
        let moved = ControlResponse.failure(.refused, "The tab moved to another session (a /clear or /resume) "
                                            + "while Temple read its transcript. Nothing was typed.")
        // Where the transcript ends now: the message, and its turn's end,
        // come after it. A new session with no transcript yet: everything
        // in it will. One that has a transcript Temple can't read now can't
        // be told apart from its earlier turns, so nothing is typed.
        var end: Int64?
        let unavailable = ControlResponse.failure(.refused, "Temple couldn't read the session's transcript, so it couldn't "
                                                  + "tell this message's answer from earlier ones. Nothing was typed: "
                                                  + "send again in a moment.",
                                                  reason: .transcriptUnavailable)
        if let (source, locator) = await conversationTranscript(tab) {
            do {
                end = try await source.conversation(locator, agent: tab.agent, from: nil, maxBytes: 1).end
            } catch {
                forgetTranscript(tab, locator, error)
                return unavailable
            }
        } else if transcriptExpected(tab) {
            return unavailable
        }
        if openSessions.isQuitting { return Self.quitting }
        guard openSessions.tabs.contains(where: { $0 === tab }) else { return notOpenTab(name, host: request.host) }
        guard key == nil || tab.sessionKey == key else { return moved }
        if let refusal = sendRefusal(tab) { return refusal }
        guard let surface = tab.surface else { return .failure(.refused, "Its terminal is gone.", reason: .exited) }
        guard commit.commit() else { return Self.expired }
        // Asked again at the hand-off and before Return: a question the
        // agent began meanwhile would take the Return as its answer. What
        // is awaited is recorded as Return is pressed, so a send that never
        // got there leaves nothing awaited.
        var lastRefusal: ControlResponse?
        let typed = await surface.typeMessage(message) { [weak self, weak tab] step in
            guard let self, let tab, self.openSessions.tabs.contains(where: { $0 === tab }),
                  key == nil || tab.sessionKey == key else {
                return false
            }
            lastRefusal = self.sendRefusal(tab)
            guard lastRefusal == nil else { return false }
            if step == .enter {
                // A message the agent failed on is not awaited any more.
                if self.reportedErrorSinceSend(tab) { tab.conversation.mark = nil; tab.conversation.messageAt = nil }
                tab.conversation.sent(at: end, text: message)
            }
            return true
        }
        switch typed {
        case .typed:
            break
        case .notTyped:
            return lastRefusal ?? .failure(.refused, "Its terminal ended before the message was typed.", reason: .exited)
        case .pastedOnly:
            let why = lastRefusal?.error?.message ?? "Its terminal ended."
            return .failure(.refused, "The message was pasted but Return was not pressed: \(why) "
                            + "Don't send it again: it is in the agent's input (`temple sessions read --screen` "
                            + "shows it), to submit or clear in its tab.",
                            reason: lastRefusal?.error?.reason ?? .exited)
        }
        var session = controlSession(tab)
        session.activity = .working
        return ControlResponse(session: session, sent: true)
    }

    // MARK: new

    /// `new --name`: given to the session once it has an id (at once for
    /// Claude, once Codex or Antigravity has minted one).
    func nameWhenKnown(_ tab: SessionTab, _ name: String) {
        tab.pendingName = name
        if applyPendingName(tab) { return }
        var watch: AnyCancellable?
        watch = tab.$sessionID.sink { [weak self, weak tab] id in
            guard id != nil, let self, let tab else { return }
            DispatchQueue.main.async {
                if self.applyPendingName(tab) { watch?.cancel(); watch = nil }
            }
        }
        pendingNameWatches[tab.id] = watch
    }

    @discardableResult
    private func applyPendingName(_ tab: SessionTab) -> Bool {
        guard let name = tab.pendingName, let key = tab.sessionKey, overlay.rows[key] != nil else { return false }
        tab.pendingName = nil
        pendingNameWatches[tab.id] = nil
        renameSession(key, to: name)
        return true
    }

    /// A local Codex launch in `folder` too recent for the next: two
    /// started together there can't be told apart (ADR-008). Codex is
    /// matched to the one rollout begun within `CodexAdopter`'s window
    /// (5 s) either side of its launch, so the next launch waits until the
    /// last one's rollout, begun within that window of it, is out of its
    /// own: twice the window, and until it has its id (at most
    /// `codexIdentityWindow`, after which it never will).
    func codexLaunchPending(in folder: ProjectKey) -> Bool {
        openSessions.tabs.contains { tab in
            guard tab.kind == .session, tab.agent == .codex, tab.projectKey == folder,
                  let spawned = tab.spawnedAt else { return false }
            let age = Date().timeIntervalSince(spawned)
            return age < Self.codexSpacing || (tab.isProvisional && tab.hasLiveProcess && age < Self.codexIdentityWindow)
        }
    }

    /// How long a new Codex launch may take to be identified before the next
    /// one in its folder goes ahead anyway.
    static let codexIdentityWindow: TimeInterval = 30
    /// The least time between two Codex launches in one folder: twice the
    /// adoption window, and a second for the decision.
    static let codexSpacing: TimeInterval = 11
}
