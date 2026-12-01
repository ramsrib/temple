import SwiftUI
import TempleCore

/// ⌘K global quick-open (U8): ranked title match over the whole index. Enter
/// opens/focuses the session's tab (switching active project).
struct CommandPaletteView: View {
    @EnvironmentObject var model: AppModel
    @State private var query = ""
    @State private var cursor = PaletteCursor()
    /// Activity reorders the open-session list without AppModel publishing
    /// (B9): the open palette redraws itself when what it shows would change.
    @StateObject private var recency = RecencyRefresh()
    @FocusState private var fieldFocused: Bool

    private var results: [Session] { Self.results(query, model: model) }

    static func results(_ query: String, model: AppModel) -> [Session] {
        Array(model.paletteResults(query).prefix(40))
    }

    /// Return: the highlighted session — found by its id in the results as
    /// they are now, uncapped, so neither a reorder since the last draw nor
    /// activity pushing it past the 40-row cap can swap it for another. A
    /// highlighted session that is no longer listed at all opens nothing:
    /// the redraw moves the highlight, and the next Return follows it.
    /// With no results, or with the trailing "Search history for …" row
    /// highlighted, the query goes to History.
    static func submit(_ cursor: PaletteCursor, query: String, model: AppModel) {
        let all = model.paletteResults(query)
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, all.isEmpty || cursor.onHistoryRow {
            if OpenByIDSheetModel.isSessionID(trimmed) { model.openPastedSessionID(trimmed) }
            else { model.searchHistory(trimmed) }
            return
        }
        let session: Session?
        if let id = cursor.selectedID {
            session = all.first { $0.id == id }
        } else {
            session = all.first
        }
        guard let session else { return }
        model.openPaletteResult(session)
    }

    var body: some View {
        // One ranking pass per render: the palette re-renders on every title
        // tick while it's open, and a typed query ranks the whole index.
        let results = self.results
        let selection = cursor.index(in: results)
        let historyRow = !trimmedQuery.isEmpty
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary)
                TextField("Jump to a session…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 20))
                    .focused($fieldFocused)
                    .onSubmit(openSelected)
                    .onChange(of: query) {
                        cursor = PaletteCursor()
                        cursor.anchor(in: self.results)
                        watchRecency()
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Divider()

            if results.isEmpty, historyRow {
                // ⌘K only knows Temple's sessions. Its dead end points at the
                // door: the one row opens History already searching for it.
                SearchHistoryRow(query: trimmedQuery, selected: true) { searchHistory() }
                    .frame(height: Self.rowHeight)
            } else if results.isEmpty {
                Text("No open sessions; type to search all")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        // A plain VStack (≤40 cheap rows): LazyVStack left
                        // already-materialized rows with a stale `selected`
                        // highlight when arrowing (two rows lit at once).
                        VStack(spacing: 0) {
                            ForEach(Array(results.enumerated()), id: \.element.id) { idx, session in
                                PaletteResultRow(session: session,
                                                 selected: idx == selection) {
                                    cursor.select(session)
                                    openSelected()
                                }
                                .frame(height: Self.rowHeight)
                            }
                        }
                    }
                    // Hug the rows (a ScrollView greedily fills its proposal,
                    // leaving dead space under short result lists); scroll
                    // only past the cap.
                    .frame(height: min(CGFloat(results.count) * Self.rowHeight, Self.listCap))
                    // No scroller: with "Show scroll bars: Always" (or a mouse attached) it
                    // took a strip at the right edge, and the rows' highlight sat
                    // twice as far from the right side as the left, clipped square
                    // until the first scroll. The half row at the bottom says more
                    // are below; the keys and the wheel scroll it.
                    .scrollIndicators(.never)
                    .onChange(of: cursor) {
                        if !cursor.onHistoryRow, let id = cursor.selectedID { proxy.scrollTo(id, anchor: .center) }
                    }
                }
                if historyRow {
                    // Archived and outside sessions are never in ⌘K, so a
                    // query always has a way on to History: the last row,
                    // under the list rather than in it, so it never scrolls
                    // away. ↓ past the last result reaches it.
                    SearchHistoryRow(query: trimmedQuery, selected: cursor.onHistoryRow) { searchHistory() }
                        .frame(height: Self.rowHeight)
                }
            }
        }
        .frame(width: Self.width)
        .panelChrome()
        // The field takes the keyboard when it mounts, and gives it back when
        // the palette goes: OverlayFocus owns both (a terminal holding the
        // responder is a raw AppKit view SwiftUI focus cannot take it from).
        .onAppear {
            // The highlight is a session from the first draw on, never "row 0".
            cursor.anchor(in: results)
            watchRecency()
        }
        // A redraw can drop the highlighted session (its tab closed): the
        // highlight moves to a row that is listed, and Return follows it.
        .onChange(of: results.map(\.id)) { cursor.anchor(in: results) }
        // ⇧ with an arrow is the field's: it selects text.
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            move(1); return .handled
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            move(-1); return .handled
        }
        .onKeyPress(.escape) { model.commandPalettePresented = false; return .handled }
    }

    /// Fixed row height so the list height is exact. One line a row, the
    /// ⌃⇥ switcher's (design audit, 2026-11: the same sessions were two-line
    /// rows here and one-line rows there).
    private static let rowHeight: CGFloat = TabSwitcherHUD.rowHeight
    /// Nine and a half rows before the list scrolls: the half row says
    /// there are more.
    private static let listCap: CGFloat = rowHeight * 9.5
    /// ⌘N's width too: the two are visual siblings.
    static let width: CGFloat = 680

    private func move(_ delta: Int) {
        cursor.move(delta, in: results, historyRow: !trimmedQuery.isEmpty)
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Watch what this query shows: a typed search orders closed sessions
    /// by their activity (ties in rank), which moves while the palette is
    /// open. Open sessions follow visits, which do not. Restarted per query.
    private func watchRecency() {
        let query = self.query
        recency.watch(model.overlay) { [weak model] in
            AnyHashable(model.map { Self.results(query, model: $0).map(\.id) } ?? [])
        }
    }

    private func openSelected() {
        Self.submit(cursor, query: query, model: model)
    }

    /// A whole session id opens it (Open a session by id); anything else
    /// searches History.
    private func searchHistory() {
        if OpenByIDSheetModel.isSessionID(trimmedQuery) { model.openPastedSessionID(trimmedQuery) }
        else { model.searchHistory(trimmedQuery) }
    }
}

/// The palette's highlight, held as a session id rather than a row index:
/// the list can reorder between a draw and Return (activity after the rank
/// freeze redraws nothing), and an index would then open whichever session
/// slid into that row. The highlight drawn and the session Return opens are
/// both `selected(in:)` of the same id.
///
/// Below the results, a typed query has one more row, "Search history for
/// …" (`onHistoryRow`); it is reached with ↓ from the last result and left
/// with ↑.
struct PaletteCursor: Equatable {
    private(set) var selectedID: SessionKey?
    /// The trailing "Search history for …" row is highlighted, not a session.
    private(set) var onHistoryRow = false

    /// The highlighted result row: the selected session where it is listed,
    /// else the first; nil while the history row has the highlight.
    func index(in results: [Session]) -> Int? {
        guard !results.isEmpty, !onHistoryRow else { return nil }
        return selectedID.flatMap { id in results.firstIndex { $0.id == id } } ?? 0
    }

    func selected(in results: [Session]) -> Session? { index(in: results).map { results[$0] } }

    /// Pin the highlight to the session it is drawn on (the first row when
    /// nothing listed is selected). The history row keeps it.
    mutating func anchor(in results: [Session]) {
        guard !onHistoryRow else { return }
        selectedID = selected(in: results)?.id
    }

    mutating func select(_ session: Session) {
        selectedID = session.id
        onHistoryRow = false
    }

    /// - Parameter historyRow: the trailing history row is showing.
    mutating func move(_ delta: Int, in results: [Session], historyRow: Bool = false) {
        if onHistoryRow {
            guard delta < 0 else { return }
            onHistoryRow = false
            selectedID = results.last?.id
            return
        }
        guard let current = index(in: results) else {
            if historyRow, delta > 0 { onHistoryRow = true }
            return
        }
        if historyRow, current + delta > results.count - 1 {
            onHistoryRow = true
            return
        }
        selectedID = results[max(0, min(results.count - 1, current + delta))].id
    }
}

/// ⌘K's last row for a typed query: "Search history for “x”". Lit like a
/// selected result when it is what Return does: always when nothing matches
/// (it is the only row), else when the cursor is on it.
private struct SearchHistoryRow: View {
    let query: String
    let selected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        // A pasted session id: open that session, here or on a host.
        let isID = OpenByIDSheetModel.isSessionID(query)
        HStack(spacing: 10) {
            Image(systemName: isID ? "arrow.uturn.forward.circle" : "clock.arrow.circlepath")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            Text(isID ? "Open session \(query.prefix(8))…" : "Search history for “\(query)”")
                .font(.system(size: 15))
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .panelRow(selected: selected, hovering: hovering)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: action)
    }
}

/// One palette result. Hover shows its own subtle fill without moving the
/// keyboard selection — the pointer resting on a row must never change what
/// Return opens mid-typing.
private struct PaletteResultRow: View {
    @EnvironmentObject var model: AppModel
    let session: Session
    let selected: Bool
    let open: () -> Void

    @State private var hovering = false

    var body: some View {
        // A row with no folder opens History instead of a tab: it says so,
        // dimmed, rather than looking like a session Return would resume.
        let openable = model.canOpenFromPalette(session)
        // The ⌃⇥ switcher's line: badge, title, its state if it is open,
        // then where it lives, quieter, at the right.
        HStack(spacing: 8) {
            Group {
                if let agent = session.agent { AgentBadge(agent: agent, size: 16) }
            }
            .frame(width: 18)
            Text(model.displayTitle(session))
                .font(.system(size: 15, weight: selected ? .medium : .regular))
                .lineLimit(1)
                .truncationMode(.tail)
            if let activity = model.openSessions.openTab(for: session.id)?.activity,
               activity == .running || activity == .needsAttention {
                ActivityDot(state: activity, size: 8)
            }
            Spacer(minLength: 8)
            Group {
                if let project = session.project {
                    ProjectNameLabel(key: project, font: .system(size: 13), hostFont: .system(size: 12),
                                     nameStyle: AnyShapeStyle(.secondary))
                } else {
                    Text(openable ? "No project" : "No folder on record · opens in History")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
            .frame(maxWidth: 260, alignment: .trailing)
        }
        .opacity(openable ? 1 : 0.55)
        .padding(.horizontal, 14)
        .frame(maxHeight: .infinity)
        .panelRow(selected: selected, hovering: hovering, mark: TabColorMark.color(for: session.id, in: model))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: open)
    }
}
