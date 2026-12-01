import Foundation

/// Search the titles and identities actually rendered by row consumers.
public enum SessionRowSearch {
    public static func rank(_ rows: [Session], query: String) -> [Session] {
        rank(rows, query: query) { lhs, rhs in
            lhs.sortDate == rhs.sortDate ? lhs.id < rhs.id : lhs.sortDate > rhs.sortDate
        }
    }

    /// Best match first; rows that match equally well keep `ties`' order.
    public static func rank(_ rows: [Session], query: String,
                            ties: (Session, Session) -> Bool) -> [Session] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return [] }
        return rows.compactMap { row -> (Session, Int)? in
            score(row, query: q).map { (row, $0) }
        }.sorted {
            $0.1 != $1.1 ? $0.1 > $1.1 : ties($0.0, $1.0)
        }.map(\.0)
    }

    /// How well a row matches an already trimmed, lowercased query; nil when
    /// it does not.
    private static func score(_ row: Session, query q: String) -> Int? {
        // The displayed title or an original one, whichever scores better.
        let titleScore = row.searchTitles.map { title -> Int in
            let title = title.lowercased()
            return title == q ? 500 : title.hasPrefix(q) ? 400 : title.contains(q) ? 300 : 0
        }.max() ?? 0
        if titleScore > 0 { return titleScore }
        if row.project?.displayName.lowercased().contains(q) == true { return 200 }
        if row.agent?.displayName.lowercased().contains(q) == true || row.agent?.rawValue.lowercased().contains(q) == true { return 100 }
        return nil
    }
}
