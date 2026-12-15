import Foundation
import TempleCore
import TempleUI

/// One History row as the command line prints it.
public struct HistoryEntry: Codable, Equatable, Sendable {
    public var id: String
    /// The host it is on: its name, or `""` for this Mac. The same id on two
    /// hosts is two sessions (ADR-041).
    public var host: String
    public var cli: Agent?
    public var project: String?
    public var title: String
    public var updatedAt: Date?
    /// Where it stands, as History's status column says it.
    public var status: Status
    public var resumeCommand: [String]?
    public var transcript: String?
    public var transcriptMissing: Bool?
    public var folderMissing: Bool?

    init(_ row: HistoryRow, detail: Bool = false) {
        id = row.sessionID
        host = row.host.rawValue
        cli = row.agent
        project = row.project?.path
        title = row.title
        updatedAt = row.updatedAt == .distantPast ? nil : row.updatedAt
        status = Status(row.standing)
        if detail {
            resumeCommand = row.resumeArgv.isEmpty ? nil : row.resumeArgv
            transcript = row.localURL?.path
            transcriptMissing = row.transcriptMissing
            folderMissing = row.folderMissing
        }
    }
}

public extension HistoryEntry {
    /// JSON says the snake_case raw value; the table keeps History's
    /// own wording (`label`).
    enum Status: String, Codable, Sendable {
        case inTemple = "in_temple", archived, outside, conflict

        init(_ standing: HistoryStanding) {
            switch standing {
            case .inTemple: self = .inTemple
            case .archived: self = .archived
            case .outside: self = .outside
            case .conflict: self = .conflict
            }
        }

        /// The status column's word: "in-temple" for `inTemple`.
        var label: String { self == .inTemple ? "in-temple" : rawValue }
    }
}

enum Output {
    /// The command line's JSON names are snake_case, every one of them: this
    /// strategy is the one place they are made, from the Swift names. No
    /// output is a dictionary keyed by data (a path, a host), which it would
    /// rewrite too. The socket's own encoder makes the same names
    /// (`ControlProtocol.encoder`).
    static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Left-aligned columns, the last one unpadded. With `markers`, each row
    /// starts with one ("* " for the one on screen).
    static func table(_ header: [String], _ rows: [(marker: Bool, cells: [String])], markers: Bool = true) -> String {
        var widths = header.map(\.count)
        for row in rows {
            for (index, cell) in row.cells.enumerated() where index < widths.count - 1 {
                widths[index] = max(widths[index], cell.count)
            }
        }
        func line(_ marker: String, _ cells: [String]) -> String {
            let padded = cells.enumerated().map { index, cell in
                index == cells.count - 1 ? cell : cell.padding(toLength: widths[index], withPad: " ", startingAt: 0)
            }
            let line = marker + padded.joined(separator: "  ")
            return String(line.reversed().drop { $0 == " " }.reversed())
        }
        let blank = markers ? "  " : ""
        return ([line(blank, header)] + rows.map { line($0.marker ? "* " : blank, $0.cells) }).joined(separator: "\n")
    }

    static func fields(_ pairs: [(String, String?)]) -> String {
        let present = pairs.compactMap { key, value in value.map { (key, $0) } }
        let width = (present.map(\.0.count).max() ?? 0) + 1
        return present.map { key, value in "\(key):".padding(toLength: width, withPad: " ", startingAt: 0) + " " + value }
            .joined(separator: "\n")
    }

    static func projectName(_ path: String?) -> String {
        guard let path, !path.isEmpty else { return "-" }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    /// A shell-ready command line from argv.
    static func command(_ argv: [String]?) -> String? {
        guard let argv, !argv.isEmpty else { return nil }
        return argv.map(ShellQuote.quote).joined(separator: " ")
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func date(_ date: Date?) -> String { date.map(dateFormatter.string(from:)) ?? "-" }

    // MARK: Projects and sessions

    static func projects(_ projects: [ControlProject]) -> String {
        table(["NAME", "SESSIONS", "PATH"], projects.map { (marker: $0.focused, cells: [$0.name, "\($0.sessions)", $0.path]) })
    }

    /// A HOST column only when a row is on a host: this Mac's alone read as
    /// they always did.
    static func sessions(_ sessions: [ControlSession]) -> String {
        let hosts = sessions.contains { !$0.host.isEmpty }
        return table(["ID"] + (hosts ? ["HOST"] : []) + ["CLI", "STATE", "PROJECT", "TITLE"], sessions.map { session in
            (marker: session.focused,
             cells: [session.id ?? "pending"] + (hosts ? [hostName(session.host)] : [])
                + [session.cli.rawValue, session.state.rawValue, projectName(session.project), session.title])
        })
    }

    /// A host as the tables print it.
    static func hostName(_ host: String) -> String { HostID(rawValue: host).displayName }

    private static func state(_ session: ControlSession) -> String {
        session.state.rawValue + (session.exitStatus.map { " (status \($0))" } ?? "")
            + (session.focused ? ", on screen" : "")
    }

    private static func notification(_ notification: ControlSession.Notification) -> String {
        [notification.title, notification.body].filter { !$0.isEmpty }.map(json).joined(separator: " ")
            + " at " + notification.at.formatted(.iso8601)
    }

    private static func programStatus(_ status: ControlSession.ProgramStatus) -> String {
        var words = [status.state]
        if let kind = status.kind { words.append("(\(kind))") }
        if let progress = status.progress { words.append("\(progress)%") }
        return (words + [status.title, status.message].compactMap { $0 }.map(json)).joined(separator: " ")
            + " at " + status.at.formatted(.iso8601)
    }

    static func session(_ session: ControlSession) -> String {
        fields([
            ("id", session.id ?? "pending (Codex has not written it yet)"),
            ("host", session.host.isEmpty ? nil : session.host),
            ("cli", session.cli.rawValue),
            ("project", session.project),
            ("title", session.title),
            ("state", state(session)),
            ("last message", session.lastMessageAt),
            ("notification", session.lastNotification.map(notification)),
            ("agent report", session.programStatus.map(programStatus)),
            ("resume", command(session.resumeCommand)),
            ("transcript", session.transcript),
        ])
    }

    static func opened(_ session: ControlSession) -> String {
        "Opened \(session.id ?? "pending") · \(json(session.title)) · \(state(session))"
    }

    // MARK: History

    static func history(_ entries: [HistoryEntry]) -> String {
        let hosts = entries.contains { !$0.host.isEmpty }
        return table(["ID"] + (hosts ? ["HOST"] : []) + ["CLI", "UPDATED", "STATUS", "PROJECT", "TITLE"], entries.map { entry in
            (marker: false, cells: [entry.id] + (hosts ? [hostName(entry.host)] : [])
                + [entry.cli?.rawValue ?? "-", date(entry.updatedAt), entry.status.label, projectName(entry.project), entry.title])
        }, markers: false)
    }

    static func historyEntry(_ entry: HistoryEntry) -> String {
        var conditions: [String] = []
        if entry.transcriptMissing == true { conditions.append("no transcript") }
        if entry.folderMissing == true { conditions.append("no folder") }
        return fields([
            ("id", entry.id),
            ("host", entry.host.isEmpty ? nil : entry.host),
            ("cli", entry.cli?.rawValue),
            ("project", entry.project),
            ("title", entry.title),
            ("updated", date(entry.updatedAt)),
            ("status", entry.status.label + (conditions.isEmpty ? "" : " (\(conditions.joined(separator: ", ")))")),
            ("resume", command(entry.resumeCommand)),
            ("transcript", entry.transcript),
        ])
    }
}

enum ShellQuote {
    /// Bare when safe, single-quoted otherwise.
    static func quote(_ word: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=:@%+,")
        if !word.isEmpty, word.unicodeScalars.allSatisfy(safe.contains) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
