import Foundation
import os
import TempleCore

/// One conversational turn rendered in the History Inspector.
struct HistoryConversationTurn: Identifiable, Equatable, Sendable {
    enum Role: Equatable, Sendable {
        case user
        case assistant
    }

    let id: Int
    let role: Role
    let text: String
    let timestamp: Date?
}

/// Bounded preview of a session's conversation, built from
/// `HostSessionSource.conversation` (`ConversationFormat`) so every agent
/// (Claude, Codex plain/zstd, Antigravity) and every host obeys the host seam.
struct HistoryTranscriptPreview: Equatable, Sendable {
    /// Final chronological exchange ("Where you left off"): last human turn
    /// followed by the agent's final reply (or the last 1–2 turns).
    let recentTurns: [HistoryConversationTurn]
    /// Up to 24 chronological turns from the read tail for "Show thread".
    let extendedTurns: [HistoryConversationTurn]
    /// True when the conversation began before the bounded tail window.
    let truncatedEarlier: Bool
    /// The git branch it was last on.
    var branch: String?
}

/// Caches bounded `ConversationRead` previews keyed by `(locator, updatedAt)`
/// with a lock-guarded LRU so clicking or arrowing through History resolves
/// cached previews synchronously on frame 0 with zero flicker.
final class HistoryTranscriptPreviewLoader: @unchecked Sendable {
    static let shared = HistoryTranscriptPreviewLoader()

    struct CacheKey: Hashable, Sendable {
        let locator: TranscriptLocator
        let updatedAt: TimeInterval
    }

    private struct CacheState {
        var entries: [CacheKey: HistoryTranscriptPreview] = [:]
        var latestByLocator: [TranscriptLocator: CacheKey] = [:]
        var order: [CacheKey] = []
    }

    private let cache = OSAllocatedUnfairLock(initialState: CacheState())
    private let maxEntries = 512
    static let defaultMaxBytes = 128 * 1024

    /// Fast synchronous lookup for frame-0 renders before any async read runs.
    func cachedPreview(for locator: TranscriptLocator, updatedAt: Date) -> HistoryTranscriptPreview? {
        let key = CacheKey(locator: locator, updatedAt: updatedAt.timeIntervalSince1970)
        return cache.withLock { state in
            if let exact = state.entries[key] { return exact }
            if let latest = state.latestByLocator[locator] { return state.entries[latest] }
            return nil
        }
    }

    /// Quietly prewarms local rows at `.utility` priority so clicking any
    /// visible row renders its turns on frame 0 without disk I/O lag.
    func prewarm(
        _ items: [(locator: TranscriptLocator, agent: Agent, updatedAt: Date)],
        readConversation: @escaping @Sendable (TranscriptLocator, Agent, Int) async -> ConversationRead?
    ) {
        let missing = cache.withLock { state in
            items.filter { item in
                item.locator.host.isLocal
                    && state.entries[CacheKey(locator: item.locator, updatedAt: item.updatedAt.timeIntervalSince1970)] == nil
            }
        }
        guard !missing.isEmpty else { return }
        Task.detached(priority: .utility) { [self] in
            for item in missing.prefix(20) {
                _ = await self.load(
                    locator: item.locator,
                    agent: item.agent,
                    updatedAt: item.updatedAt,
                    readConversation: readConversation
                )
            }
        }
    }

    func load(
        locator: TranscriptLocator,
        agent: Agent,
        updatedAt: Date,
        readConversation: @escaping @Sendable (TranscriptLocator, Agent, Int) async -> ConversationRead?
    ) async -> HistoryTranscriptPreview? {
        let key = CacheKey(locator: locator, updatedAt: updatedAt.timeIntervalSince1970)
        if let hit = cache.withLock({ state -> HistoryTranscriptPreview? in
            guard let hit = state.entries[key] else { return nil }
            if let idx = state.order.firstIndex(of: key) { state.order.remove(at: idx) }
            state.order.append(key)
            return hit
        }) {
            return hit
        }

        guard let read = await readConversation(locator, agent, Self.defaultMaxBytes) else { return nil }
        guard let preview = Self.build(from: read) else { return nil }

        cache.withLock { state in
            state.entries[key] = preview
            state.latestByLocator[locator] = key
            if let idx = state.order.firstIndex(of: key) { state.order.remove(at: idx) }
            state.order.append(key)
            while state.order.count > maxEntries {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
                if state.latestByLocator[oldest.locator] == oldest {
                    state.latestByLocator.removeValue(forKey: oldest.locator)
                }
            }
        }
        return preview
    }

    /// Converts verified `ConversationEvent`s from `ConversationFormat` into
    /// chronological preview turns.
    static func build(from read: ConversationRead) -> HistoryTranscriptPreview? {
        var turns: [HistoryConversationTurn] = []
        var nextID = 1
        for event in read.events {
            let role: HistoryConversationTurn.Role
            switch event.kind {
            case .message: role = .user
            case .reply: role = .assistant
            case .turnEnd, .agentTurn: continue
            }
            let cleaned = cleanBody(event.text)
            guard !cleaned.isEmpty else { continue }
            if let last = turns.last, last.role == role, last.text == cleaned { continue }
            turns.append(HistoryConversationTurn(id: nextID, role: role, text: cleaned, timestamp: event.at))
            nextID += 1
        }
        guard !turns.isEmpty else { return nil }

        let recent: [HistoryConversationTurn] = {
            if turns.count >= 2 {
                let lastTwo = Array(turns.suffix(2))
                if lastTwo[0].role == .user && lastTwo[1].role == .assistant {
                    return lastTwo
                }
                // Walk back within the recent window to pair the last human prompt
                // with the final assistant reply cleanly.
                let window = Array(turns.suffix(min(turns.count, 6)))
                if let lastAssistant = window.lastIndex(where: { $0.role == .assistant }),
                   let prevUser = window[..<lastAssistant].lastIndex(where: { $0.role == .user }) {
                    return [window[prevUser], window[lastAssistant]]
                }
                return lastTwo
            }
            return turns
        }()

        let extended = Array(turns.suffix(24))
        return HistoryTranscriptPreview(
            recentTurns: recent,
            extendedTurns: extended,
            truncatedEarlier: read.start > 0 || turns.count > extended.count,
            branch: read.branch
        )
    }

    private static func cleanBody(_ raw: String, limit: Int = 520) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > limit else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: limit)
        if let space = collapsed[..<idx].lastIndex(where: \.isWhitespace), space > collapsed.startIndex {
            return String(collapsed[..<space]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return String(collapsed[..<idx]) + "…"
    }
}
