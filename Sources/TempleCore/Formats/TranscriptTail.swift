import Foundation
import NaturalLanguage

/// Conversation details from the end of a transcript. Startup and bookkeeping
/// records are not conversation activity.
public struct TranscriptTail: Sendable, Equatable {
    public static let window = 256 * 1024
    public let lastActive: Date?
    public let lastQuestion: String?

    typealias Message = (assistant: Bool, text: String, timestamp: String?)

    static func jsonLines(_ bytes: Data, startsAtBeginning: Bool,
                          message: ([String: Any]) -> Message?) -> Self {
        // A window can begin inside a record. The host reads one extra byte
        // so a complete record at the window's boundary can still be used.
        let lines = bytes.split(separator: 0x0a, omittingEmptySubsequences: false)
        let complete = startsAtBeginning ? lines[...] : lines.dropFirst()
        var lastActive: Date?
        var lastAssistant: String?
        for line in complete.reversed() where !line.isEmpty {
            guard let record = TranscriptText.jsonObject(line), let turn = message(record),
                  !turn.text.allSatisfy(\.isWhitespace) else { continue }
            if lastActive == nil { lastActive = TranscriptText.parseDate(turn.timestamp) }
            if lastAssistant == nil && turn.assistant { lastAssistant = turn.text }
            if lastActive != nil && lastAssistant != nil { break }
        }
        return Self(lastActive: lastActive, lastQuestion: lastAssistant.flatMap(question))
    }

    private static func question(in text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.last == "?" else { return nil }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text
        guard let last = tokenizer.tokens(for: text.startIndex..<text.endIndex).last else { return nil }
        let sentence = text[last].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return sentence.count <= 200 ? sentence : String(sentence.prefix(199)) + "…"
    }
}
