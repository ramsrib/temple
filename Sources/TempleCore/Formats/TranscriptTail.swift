import Foundation

/// Conversation details from the end of a transcript, read so that every
/// doubt leaves a field out rather than guessing (ADR-034).
///
/// A format names each record a turn (a user or assistant message, a tool
/// call or result) or skips it. Both fields come from the last turn alone:
/// `lastActive` is its time, left out when that does not parse, and
/// `lastQuestion` is the question its closing prose ends on, when it is an
/// assistant message.
public struct TranscriptTail: Sendable, Equatable {
    public static let window = 256 * 1024
    public let lastActive: Date?
    public let lastQuestion: String?

    enum Record {
        /// `closingText`: an assistant message's final content block, when
        /// that is prose; nil for every other turn.
        case turn(timestamp: String?, closingText: String?)
        case skip
    }

    static func jsonLines(_ bytes: Data, startsAtBeginning: Bool,
                          classify: ([String: Any]) -> Record) -> Self {
        // A window can begin inside a record. The host reads one extra byte
        // so a complete record at the window's boundary can still be used.
        let lines = bytes.split(separator: 0x0a, omittingEmptySubsequences: false)
        let complete = startsAtBeginning ? lines[...] : lines.dropFirst()
        for line in complete.reversed() where !line.isEmpty {
            if case .turn(let timestamp, let closingText)? = TranscriptText.jsonObject(line).map(classify) {
                return Self(lastActive: TranscriptText.parseDate(timestamp),
                            lastQuestion: closingText.flatMap(question))
            }
        }
        return Self(lastActive: nil, lastQuestion: nil)
    }

    /// The last paragraph of prose that ends on `?`, outside a code fence.
    static func question(in text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix("?"), trimmed.components(separatedBy: "```").count % 2 == 1,
              let paragraph = trimmed.components(separatedBy: "\n\n").last else { return nil }
        return TranscriptText.cleanTitle(paragraph, cap: 200)
    }
}
