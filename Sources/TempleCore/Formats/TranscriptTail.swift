import Foundation
import NaturalLanguage

/// Conversation details from the end of a transcript, read so that every
/// doubt leaves a field out rather than guessing (ADR-034).
///
/// A format sorts each record into three kinds. Bookkeeping it knows the
/// agent writes around turns (hook summaries, token counts, mode switches)
/// is passed over. A turn is a user or assistant message, a tool call or a
/// tool result. Anything else, a record type this build does not know and a
/// line that does not parse included, is `.other`.
///
/// `lastQuestion` comes only from the last record that is not bookkeeping,
/// and only when that is an assistant message whose final content block is
/// prose ending on a question. `lastActive` is the time of the last turn,
/// never of bookkeeping or `.other` (which an agent may write as it starts),
/// and is left out when that turn's time does not parse.
public struct TranscriptTail: Sendable, Equatable {
    public static let window = 256 * 1024
    public let lastActive: Date?
    public let lastQuestion: String?

    enum Record {
        case bookkeeping
        /// `closingText`: an assistant message's final content block, when
        /// that is prose; nil for every other turn.
        case turn(timestamp: String?, closingText: String?)
        case other
    }

    static func jsonLines(_ bytes: Data, startsAtBeginning: Bool,
                          classify: ([String: Any]) -> Record) -> Self {
        // A window can begin inside a record. The host reads one extra byte
        // so a complete record at the window's boundary can still be used.
        let lines = bytes.split(separator: 0x0a, omittingEmptySubsequences: false)
        let complete = startsAtBeginning ? lines[...] : lines.dropFirst()
        var sawOther = false
        for line in complete.reversed() where !line.isEmpty {
            switch TranscriptText.jsonObject(line).map(classify) ?? .other {
            case .bookkeeping:
                continue
            case .other:
                sawOther = true
            case .turn(let timestamp, let closingText):
                return Self(lastActive: TranscriptText.parseDate(timestamp),
                            lastQuestion: sawOther ? nil : closingText.flatMap(question))
            }
        }
        return Self(lastActive: nil, lastQuestion: nil)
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
