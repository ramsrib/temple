import Foundation
import NaturalLanguage

/// Conversation details from the end of a transcript. Startup and bookkeeping
/// records are not conversation activity.
public struct TranscriptTail: Sendable, Equatable {
    public static let window = 256 * 1024
    public let lastActive: Date?
    public let lastQuestion: String?

    typealias Message = (assistant: Bool, text: String?, timestamp: String?)

    static func jsonLines(_ bytes: Data, startsAtBeginning: Bool,
                          message: ([String: Any]) -> Message?) -> Self {
        // A window can begin inside a record. The host reads one extra byte
        // so a complete record at the window's boundary can still be used.
        let lines = bytes.split(separator: 0x0a, omittingEmptySubsequences: false)
        let complete = startsAtBeginning ? lines[...] : lines.dropFirst()
        var lastActive: Date?
        var lastAssistant: String?
        for line in complete.reversed() where !line.isEmpty {
            guard let record = TranscriptText.jsonObject(line), let turn = message(record) else { continue }
            if lastActive == nil { lastActive = TranscriptText.parseDate(turn.timestamp) }
            // A tool-only assistant message still supersedes older prose.
            if lastAssistant == nil && turn.assistant { lastAssistant = turn.text ?? "" }
            if lastActive != nil && lastAssistant != nil { break }
        }
        return Self(lastActive: lastActive, lastQuestion: lastAssistant.flatMap(question))
    }

    private static func question(in text: String) -> String? {
        // Keep the source's indentation for Markdown's indented code blocks.
        // An empty closing fence may have no rendered run at all.
        let ending = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ending.isEmpty, !ending.hasSuffix("```"), !ending.hasSuffix("~~~"),
              let rendered = try? AttributedString(markdown: text),
              let lastRun = rendered.runs.last(where: { !rendered[$0.range].characters.allSatisfy(\.isWhitespace) }),
              lastRun.inlinePresentationIntent?.contains(.code) != true else { return nil }
        let block = lastRun.presentationIntent
        guard block?.components.contains(where: {
            if case .codeBlock = $0.kind { return true }
            return false
        }) != true else { return nil }
        let runs = rendered.runs.reversed().prefix { $0.presentationIntent == block }
        let prose = runs.reversed().map { String(rendered[$0.range].characters) }.joined()
        let sentenceText = prose.trimmingCharacters(in: .whitespacesAndNewlines)
        guard sentenceText.last == "?" else { return nil }
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = sentenceText
        guard let last = tokenizer.tokens(for: sentenceText.startIndex..<sentenceText.endIndex).last else { return nil }
        let sentence = sentenceText[last].split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return sentence.count <= 200 ? sentence : String(sentence.prefix(199)) + "…"
    }
}
