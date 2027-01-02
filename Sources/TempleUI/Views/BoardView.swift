import AppKit
import QuartzCore
import SwiftUI
import TempleCore

/// The Board (ADR-071): sessions as cards in columns the person arranges.
/// A page of its own, opened with ⌘⇧B, whose chip sits first in the strip.
struct BoardView: View {
    @ObservedObject var board: BoardModel
    @ObservedObject private var drag: BoardDrag
    @Environment(\.undoManager) private var undoManager
    @Environment(\.overlayActive) private var overlayActive
    @State private var settledWidth: CGFloat?
    @State private var settling: DispatchWorkItem?

    init(board: BoardModel) {
        self.board = board
        drag = board.drag
    }

    var body: some View {
        GeometryReader { page in
            let width = page.size.width
            VStack(spacing: 0) {
                BoardHeader(board: board, width: width)
                HorizontalLine()
                if board.snapshot.columns.allSatisfy(\.collapsed), board.renaming?.isNew != true {
                    VStack(spacing: 10) {
                        Text("All columns hidden").font(.system(size: 13)).foregroundStyle(.secondary)
                        Button("Show All") { board.showAllColumns() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if board.isSearching, board.snapshot.columns.filter({ !$0.collapsed }).allSatisfy({ $0.count == 0 }) {
                    VStack(spacing: 10) {
                        Text("No matching cards").font(.system(size: 13)).foregroundStyle(.secondary)
                        Button("Clear Search") { board.closeSearch() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    BoardPage(board: board, drag: drag, width: laidOut(for: width), viewportWidth: settledWidth ?? width).equatable()
                        .frame(width: width, alignment: .leading)
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .onChange(of: width, initial: true) { _, width in settle(width) }
                }
            }
            .frame(width: width, height: page.size.height, alignment: .top)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(BoardMouse(geometry: board.geometry, onPress: { _ in board.clearSelection() }))
        .background(BoardAnchor(geometry: board.geometry, part: nil))
        // Not under the title bar: it would paint over the tab strip's own
        // background and the line below it, as in History.
        .background(Palette.panelBackground, ignoresSafeAreaEdges: [])
        .overlay(alignment: .topLeading) { floating }
        .overlay(alignment: .bottom) { bottomBar }
        .overlay { if board.composer?.expanded == true { LargeComposer(board: board) } }
        .onChange(of: overlayActive) { _, active in if active { board.peek = nil } }
        .onChange(of: board.reveal) { reveal() }
        .onAppear { reveal() }
        .background(BoardHoverArea(geometry: nil) { board.pointerInside = $0 })
        .onDisappear { board.pointerInside = false }
        .onReceive(NotificationCenter.default.publisher(for: NSMenu.didBeginTrackingNotification)) { _ in board.peek = nil }
        .alert(board.question?.title ?? "", isPresented: Binding(
            get: { board.question != nil }, set: { if !$0 { board.question = nil } }), presenting: board.question) { question in
                Button("Stop and Move to Done") { board.answerDone(question, undoManager: undoManager) }
                Button("Cancel", role: .cancel) {}
            } message: { Text($0.message) }
    }

    /// Columns at their narrowest scroll sideways and are the same on a page
    /// of any width, so there is nothing to lay out again.
    private func laidOut(for width: CGFloat) -> CGFloat {
        let shown = BoardPage.visibleColumns(board: board, drag: drag)
        let columns = shown.count + (board.renaming?.isNew == true ? 1 : 0)
        let least = BoardLayout.least(columns)
        return width <= least ? least : max(least, settledWidth ?? width)
    }

    /// The width the cards are laid out for. It follows the page's once that
    /// stands still: the sidebar changes it at every frame of its slide, and
    /// each change measures every card again, which stopped the slide.
    private func settle(_ width: CGFloat) {
        settling?.cancel()
        guard let settled = settledWidth, settled != width, !(board.geometry.root?.window?.inLiveResize ?? false) else {
            settledWidth = width
            return
        }
        let work = DispatchWorkItem { settledWidth = width }
        settling = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.09, execute: work)
    }

    /// After the page has laid out what it was told to show. When the card is
    /// still off-screen inside a `LazyVStack`, the inner `ScrollViewReader`
    /// brings it into view first and then acknowledges the serial.
    private func reveal() {
        guard let reveal = board.reveal, reveal.serial != board.revealed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            guard board.reveal?.serial == reveal.serial, board.revealed != reveal.serial,
                  board.geometry.frame(.card(reveal.card)) != nil else { return }
            board.revealed = reveal.serial
            board.geometry.reveal(reveal.card)
        }
    }

    // MARK: Over the page

    @ViewBuilder
    private var floating: some View {
        if let cards = drag.cards {
            GhostCard(ghost: drag.ghost, cards: cards, grouped: board.snapshot.grouped || board.filter.count == 1)
        } else if drag.column == nil, !overlayActive, let id = board.peek,
                  let card = board.snapshot.card(id), let frame = board.geometry.frame(.card(id)) {
            TipPlacement(card: frame) { BoardTipView(board: board, card: card).id(id) }
                .allowsHitTesting(false)
        }
    }

    private var bottomBar: some View {
        let selected = board.selectedInOrder
        return Group {
            if let notice = board.notice {
                HStack(spacing: 10) {
                    Text(notice.text).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if notice.offersUndo {
                        Button { undoManager?.undo() } label: {
                            HStack(spacing: 4) {
                                Text("Undo").fontWeight(.semibold)
                                Text("⌘Z").foregroundStyle(Palette.quietText)
                            }
                            .font(.system(size: 11.5))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Palette.controlFill, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Palette.floatingSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.hairline))
                .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
                .padding(.horizontal, 20)
                .padding(.bottom, 22)
                .transition(.opacity)
            } else if selected.count > 1, !drag.active {
                bulkActionBar(ids: selected)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 22)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: board.notice)
        .animation(.easeOut(duration: 0.15), value: selected.count > 1 && !drag.active)
    }

    private func bulkActionBar(ids: [BoardCardID]) -> some View {
        let planned = ids.compactMap(\.planned)
        let allPlanned = !ids.isEmpty && planned.count == ids.count
        let tabs = board.closableTabs(ids)
        return HStack(spacing: 8) {
            Text("\(ids.count) selected")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .padding(.trailing, 2)
            Rectangle().fill(Palette.hairline).frame(width: 1, height: 14)
            Menu {
                ForEach(board.snapshot.columns) { column in
                    Button(column.name) { board.move(ids, to: column.id, undoManager: undoManager) }
                        .disabled(column.id == BoardState.done && allPlanned)
                }
            } label: {
                HStack(spacing: 4) {
                    Text("Move To")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 8).frame(height: 24)
            }
            .menuStyle(.button)
            .buttonStyle(QuietButtonStyle())
            .menuIndicator(.hidden)
            .fixedSize()
            if !tabs.isEmpty {
                Button { board.closeTabs(tabs, undoManager: undoManager) } label: {
                    Text(tabs.count == 1 ? "Close Tab" : "Close \(tabs.count) Tabs")
                        .font(.system(size: 12, weight: .medium))
                        .padding(.horizontal, 8).frame(height: 24)
                }
                .buttonStyle(QuietButtonStyle())
                .help(tabs.count < ids.count
                      ? "\(tabs.count) of \(ids.count) have open tabs. Sessions are kept."
                      : "Close open tabs. Sessions are kept.")
            }
            Button {
                if allPlanned { board.deleteCards(planned, undoManager: undoManager) }
                else { board.move(ids, to: BoardState.done, undoManager: undoManager) }
            } label: {
                Text(allPlanned ? "Delete Drafts" : "Move to Done")
                    .font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 8).frame(height: 24)
            }
            .buttonStyle(QuietButtonStyle())
            Button { board.clearSelection() } label: {
                Image(systemName: "xmark").font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(QuietButtonStyle())
            .help("Clear selection (Esc)")
            .accessibilityLabel("Clear selection")
        }
        .padding(.leading, 14).padding(.trailing, 6)
        .frame(height: 36)
        .background(Palette.floatingSurface, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
    }
}

/// Brings a card inside a `LazyVStack` into view after `BoardGeometry.track`
/// has restored any saved scroll offset on the next run-loop turn. Only
/// acknowledges `board.revealed` once the card has a live frame and has been
/// scrolled into view.
@MainActor
private func revealLazyCard(board: BoardModel, reveal: BoardModel.Reveal,
                            attemptsRemaining: Int = 8, initialDelay: Bool = true,
                            scroll: @escaping @MainActor () -> Void) {
    guard board.reveal?.serial == reveal.serial, board.revealed != reveal.serial else { return }
    if initialDelay {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
            revealLazyCard(board: board, reveal: reveal, attemptsRemaining: attemptsRemaining,
                           initialDelay: false, scroll: scroll)
        }
        return
    }
    if board.geometry.frame(.card(reveal.card)) != nil {
        board.revealed = reveal.serial
        board.geometry.reveal(reveal.card)
        return
    }
    scroll()
    guard attemptsRemaining > 0 else { return }
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) {
        revealLazyCard(board: board, reveal: reveal, attemptsRemaining: attemptsRemaining - 1,
                       initialDelay: false, scroll: scroll)
    }
}

/// The columns and their cards. Equal while its width is: what moves around
/// it (the sidebar) must not have it worked out again.
struct BoardPage: View, Equatable {
    @ObservedObject var board: BoardModel
    @ObservedObject var drag: BoardDrag
    let width: CGFloat
    let viewportWidth: CGFloat

    nonisolated static func == (a: BoardPage, b: BoardPage) -> Bool {
        a.width == b.width && a.viewportWidth == b.viewportWidth
    }

    var body: some View {
        if board.snapshot.grouped { projects(width: width) } else { columns(width: width) }
    }

    // MARK: Columns

    /// Columns currently shown on the page. When `hidesEmptyColumns` is on,
    /// empty columns stay out of the way until a card is dragged, composed, or
    /// renamed there.
    static func visibleColumns(board: BoardModel, drag: BoardDrag) -> [BoardSnapshot.Column] {
        let uncollapsed = board.snapshot.columns.filter { !$0.collapsed }
        guard board.snapshot.hidesEmptyColumns, drag.cards == nil else { return uncollapsed }
        let nonEmpty = uncollapsed.filter {
            $0.count > 0 || board.composer?.column == $0.id || board.renaming?.column == $0.id
        }
        return nonEmpty.isEmpty ? uncollapsed : nonEmpty
    }

    /// The shown columns in the order to draw them, and where each goes.
    private func layout(width: CGFloat) -> (order: [String], frames: [String: CGRect], columns: [String: BoardSnapshot.Column]) {
        let shown = Self.visibleColumns(board: board, drag: drag)
        var order = drag.column?.order ?? shown.map(\.id)
        if board.renaming?.isNew == true {
            order.insert("", at: order.last == BoardState.done ? order.count - 1 : order.count)
        }
        let frames = { BoardLayout.frames($0, width: width) }
        drag.columnFrames = frames
        return (order, frames(order), Dictionary(shown.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }))
    }

    private func columns(width: CGFloat) -> some View {
        let (order, frames, columns) = layout(width: width)
        return ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: BoardLayout.gap) {
                ForEach(order, id: \.self) { id in
                    let size = frames[id]?.width
                    if let column = columns[id] {
                        BoardColumnView(board: board, drag: drag, column: column)
                            .frame(width: size)
                            .modifier(InHand(ghost: drag.ghost, active: drag.column?.id == id))
                    } else if id.isEmpty {
                        newColumn.frame(width: size)
                    }
                }
            }
            .padding(.horizontal, BoardLayout.inset)
            .padding(.vertical, BoardLayout.gap)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(BoardAnchor(geometry: board.geometry, part: .columns))
        }
        .scrollIndicators(.never)
    }

    // MARK: Grouped by project

    /// A block per project, apart from the next, with its cards under the
    /// columns' names, which stay at the top. One scroll for the page: scrolled apart, a project's
    /// cards would no longer be under its bar.
    private func projects(width: CGFloat) -> some View {
        let (order, frames, columns) = layout(width: width)
        let sections = columns.mapValues {
            BoardSection.sections(of: $0, grouped: true, projects: board.snapshot.projects, hand: drag.cards, target: drag.target)
        }
        let total = max(width, (frames.values.map(\.maxX).max() ?? 0) + BoardLayout.inset)
        return ScrollView(.horizontal) {
            VStack(spacing: BoardLayout.gap) {
                HStack(spacing: BoardLayout.gap) {
                    ForEach(order, id: \.self) { id in
                        Group {
                            if let column = columns[id] {
                                ColumnHeading(board: board, column: column, alone: true)
                                    // One bar holds all the names, so the one
                                    // in hand needs a surface to be lifted on.
                                    .background(drag.column?.id == id ? Palette.floatingSurface : .clear,
                                                in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                                    .modifier(InHand(ghost: drag.ghost, active: drag.column?.id == id))
                            } else {
                                ColumnNameField(board: board, name: "").id(board.renaming?.id).padding(.horizontal, 8).onAppear(perform: revealNewColumn)
                            }
                        }
                        .frame(width: frames[id]?.width, height: BoardLayout.loneHeading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                // No surface of its own: in the columns' colour it was a piece
                // of them that the first project's lighter bar cut off.
                .background { ColumnLines(order: order, frames: frames) }
                ScrollViewReader { verticalProxy in
                    ScrollView(.vertical) {
                        LazyVStack(spacing: BoardLayout.projectGap) {
                            ForEach(shownProjects, id: \.self) { project in
                                ProjectPanel(board: board, drag: drag, project: project,
                                             summary: board.snapshot.projectSummaries[project] ?? .init(),
                                             viewportWidth: viewportWidth,
                                             order: order, frames: frames,
                                             columns: columns,
                                             items: sections.mapValues { $0.first { $0.project == project }?.items ?? [] })
                            }
                        }
                        .background(BoardAnchor(geometry: board.geometry, part: .projects))
                    }
                    .scrollIndicators(.never)
                    .onChange(of: board.reveal, initial: true) { _, reveal in
                        guard let reveal, reveal.serial != board.revealed,
                              let card = board.snapshot.card(reveal.card) else { return }
                        revealLazyCard(board: board, reveal: reveal, scroll: {
                            verticalProxy.scrollTo(card.project, anchor: .center)
                        })
                    }
                }
            }
            .padding(.horizontal, BoardLayout.inset)
            // Where a card may be dropped: a column, whole from its name to
            // the bottom of the page.
            .background(alignment: .topLeading) {
                HStack(spacing: BoardLayout.gap) {
                    ForEach(order, id: \.self) { id in
                        Color.clear
                            .background(BoardAnchor(geometry: board.geometry, part: .column(id)))
                            .frame(width: frames[id]?.width)
                            .modifier(InHand(ghost: drag.ghost, active: drag.column?.id == id))
                    }
                }
                .padding(.horizontal, BoardLayout.inset)
            }
            .padding(.vertical, BoardLayout.gap)
            .frame(width: total)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(BoardAnchor(geometry: board.geometry, part: .columns))
        }
        .scrollIndicators(.never)
    }

    /// The projects with a card, in the sidebar's order, and the one a card
    /// is being written for.
    private var shownProjects: [ProjectKey?] {
        let searching = board.isSearching
        var projects = board.snapshot.projects.filter { project in
            guard board.filter.isEmpty || board.filter.contains(project) else { return false }
            if searching { return (board.snapshot.projectSummaries[project]?.count ?? 0) > 0 }
            return true
        }.map(Optional.some)
        if let composer = board.composer, let project = composer.project, !projects.contains(project) { projects.insert(project, at: 0) }
        if (board.snapshot.projectSummaries[nil]?.count ?? 0) > 0 { projects.append(nil) }
        return projects
    }

    private var newColumn: some View {
        VStack(spacing: 0) {
            ColumnNameField(board: board, name: "").id(board.renaming?.id).frame(height: BoardLayout.heading).padding(.horizontal, 8)
            Spacer(minLength: 0)
        }
        .frame(maxHeight: .infinity)
        .background(ColumnSurface())
        .background(BoardAnchor(geometry: board.geometry, part: .column("")))
        .onAppear(perform: revealNewColumn)
    }

    private func revealNewColumn() {
        DispatchQueue.main.async {
            if let view = board.geometry.view(.column("")) { view.scrollToVisible(view.bounds) }
        }
    }
}

/// The lines between the page's panes, as History draws its own.
private struct HorizontalLine: View {
    var body: some View { Rectangle().fill(Palette.hairline.opacity(0.75)).frame(height: 1) }
}

private struct VerticalLine: View {
    var body: some View { Rectangle().fill(Palette.hairline.opacity(0.65)).frame(width: 1).allowsHitTesting(false) }
}

/// A column, from its name to the bottom of the page: the thing the cards are
/// in, so an empty one has a shape too.
private struct ColumnSurface: View {
    var body: some View {
        RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.laneFill)
    }
}

/// The line between two columns, at the same place in the bar of names and in
/// every project, so a column can be followed down the page.
private struct ColumnLines: View {
    let order: [String]
    let frames: [String: CGRect]

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(order.dropLast(), id: \.self) { id in
                if let frame = frames[id] {
                    Rectangle().fill(Palette.hairline.opacity(0.75)).frame(width: 1)
                        .offset(x: frame.maxX - BoardLayout.inset + (BoardLayout.gap - 1) / 2)
                }
            }
        }
        .allowsHitTesting(false)
    }
}

/// Where each column goes: they share the page's width, down to a limit past
/// which the page scrolls sideways. Worked out here, not by
/// the stack, so a column being dragged knows its place in any order.
enum BoardLayout {
    static let gap: CGFloat = 10, inset: CGFloat = 12
    /// Columns share the page's width down to this, then the page scrolls
    /// sideways: about six words of a title to a line, as Linear's.
    static let narrowest: CGFloat = 340
    static let heading: CGFloat = 46
    /// The bar of names over the projects' blocks.
    static let loneHeading: CGFloat = 40
    static let projectBar: CGFloat = 42
    /// Between two projects: more than between anything inside one.
    static let projectGap: CGFloat = 22
    /// Grouped cells show this many cards before offering a quiet "Show N more".
    static let groupedCellCap = 6

    /// The width of so many columns at their narrowest.
    static func least(_ columns: Int) -> CGFloat {
        2 * inset + narrowest * CGFloat(columns) + gap * CGFloat(max(0, columns - 1))
    }

    static func frames(_ order: [String], width: CGFloat) -> [String: CGRect] {
        let room = width - 2 * inset - gap * CGFloat(max(0, order.count - 1))
        let each = max(narrowest, (room / CGFloat(max(1, order.count))).rounded(.down))
        return Dictionary(order.enumerated().map { index, id in
            // The last one takes what the rounding left, so the row ends where
            // a project's bar does.
            let spare = index == order.count - 1 ? max(0, room - each * CGFloat(order.count)) : 0
            return (id, CGRect(x: inset + CGFloat(index) * (each + gap), y: 0, width: each + spare, height: 0))
        }, uniquingKeysWith: { a, _ in a })
    }
}

/// The column being dragged, lifted and following the pointer.
private struct InHand: ViewModifier {
    @ObservedObject var ghost: BoardGhost
    let active: Bool

    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(active ? 0.3 : 0), radius: active ? 16 : 0, y: active ? 8 : 0)
            .offset(x: active ? ghost.columnOffset : 0)
            .zIndex(active ? 1 : 0)
    }
}

// MARK: - Header

/// Which projects are shown, at the left; at the right, search, a new column,
/// and how the page is laid out and which columns it has.
private struct BoardHeader: View {
    @ObservedObject var board: BoardModel
    let width: CGFloat

    private var trailingBudget: CGFloat {
        (board.searchPresented || board.isSearching) ? 452 : 292
    }

    var body: some View {
        let projects = board.snapshot.projects
        let available = max(0, width - trailingBudget)
        let showing = ProjectScope.fittingCount(projects: projects, standouts: board.snapshot.standouts,
                                                filter: board.filter, availableWidth: available)
        HStack(spacing: 8) {
            ProjectScope(board: board, projects: projects, standouts: board.snapshot.standouts,
                         filter: board.filter, showing: showing, availableWidth: available).equatable()
            Spacer(minLength: 12)
            if board.searchPresented || board.isSearching {
                BoardSearchField(board: board)
            } else {
                Button { board.openSearch() } label: {
                    Image(systemName: "magnifyingglass").font(.system(size: 12))
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(QuietButtonStyle())
                .fixedSize()
                .help("Find in Board (⌘F)")
                .accessibilityLabel("Find in Board")
            }
            Button { board.addColumn() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .medium))
                    Text("Add Column")
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(QuietButtonStyle())
            .fixedSize()
            Button { board.displayPresented.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12))
                    Text("Display")
                }
                .padding(.horizontal, 9)
                .frame(height: 28)
            }
            .buttonStyle(QuietButtonStyle(on: board.displayPresented))
            .fixedSize()
            .help("Display options")
            .popover(isPresented: $board.displayPresented, arrowEdge: .bottom) { DisplayPanel(board: board).popoverTheme() }
        }
        .lineLimit(1)
        .padding(.horizontal, 12)
        .frame(height: 48)
    }
}

/// Compact inline search field for the Board (`⌘F`), backed by
/// `NoAutoFillTextField` so macOS AutoFill never flashes on focus.
private struct BoardSearchField: View {
    @ObservedObject var board: BoardModel
    @State private var focused = false
    @State private var focusToken = 0

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            NoAutoFillSearchInput(
                placeholder: "Search cards",
                text: $board.searchQuery,
                fontSize: 12.5,
                accessibilityLabel: "Find in Board",
                focusToken: focusToken,
                onFocusChange: { isFocused, _ in
                    focused = isFocused
                    board.searchFocused = isFocused
                },
                onExitCommand: { board.closeSearch() }
            )
            Button { board.closeSearch() } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Palette.quietText)
            }
            .buttonStyle(.plain)
            .help("Clear search (Esc)")
            .accessibilityLabel("Clear search")
        }
        .padding(.horizontal, 8)
        .frame(width: 176, height: 28)
        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(focused ? Palette.quietText.opacity(0.6) : Palette.hairline, lineWidth: 0.75))
        .onAppear { claimFocusIfRequested() }
        .onDisappear { board.searchFocused = false }
        .onChange(of: board.searchFocusSerial) { _, _ in claimFocusIfRequested() }
    }

    private func claimFocusIfRequested() {
        guard board.searchFocusSerial > board.lastClaimedSearchFocusSerial else { return }
        board.lastClaimedSearchFocusSerial = board.searchFocusSerial
        FieldFocus.claim { focusToken += 1 }
    }
}

/// How the page is laid out, in one panel that stays open: the Board changes
/// behind it with every click.
private struct DisplayPanel: View {
    @ObservedObject var board: BoardModel

    var body: some View {
        let hidden = board.snapshot.columns.contains(where: \.collapsed)
        VStack(alignment: .leading, spacing: 0) {
            VStack(spacing: 8) {
                LayoutSwitch(grouped: board.state.groupsByProject) { board.toggleGrouping() }
                    // One project is not grouped by project.
                    .disabled(board.filter.count == 1)
                    .opacity(board.filter.count == 1 ? 0.45 : 1)
                if board.snapshot.grouped, !board.snapshot.projects.isEmpty {
                    let disableCollapse = board.isSearching || board.allProjectsFolded
                    let disableExpand = board.isSearching || !board.anyProjectFolded
                    HStack(spacing: 6) {
                        Button("Collapse Projects") { board.collapseAllProjects() }
                            .buttonStyle(QuietButtonStyle())
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .disabled(disableCollapse)
                            .opacity(disableCollapse ? 0.45 : 1)
                        Button("Expand Projects") { board.expandAllProjects() }
                            .buttonStyle(QuietButtonStyle())
                            .font(.system(size: 12))
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .disabled(disableExpand)
                            .opacity(disableExpand ? 0.45 : 1)
                    }
                }
            }
            .padding(12)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            VStack(spacing: 2) {
                HStack {
                    Text("Columns").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Show All") { board.showAllColumns() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                        .opacity(hidden ? 1 : 0).disabled(!hidden)
                }
                .frame(height: 26)
                ForEach(board.snapshot.columns) { column in
                    let jumpable = !column.collapsed && (!board.snapshot.hidesEmptyColumns || column.count > 0)
                    HStack {
                        Button {
                            if jumpable { board.scrollToColumn(column.id) }
                        } label: {
                            HStack(spacing: 6) {
                                Text(column.name).font(.system(size: 13)).lineLimit(1)
                                Text("\(column.count)").font(.system(size: 11.5).monospacedDigit()).foregroundStyle(Palette.quietText)
                                // The only sign of an agent in a column out of sight.
                                if column.collapsed, let status = column.standout { StatusDot(status: status) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!jumpable)
                        .help(jumpable ? "Scroll to \(column.name)" : "")
                        Toggle(column.name, isOn: Binding(get: { !column.collapsed }, set: { board.showColumn(column.id, $0) }))
                            .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                            .tint(Palette.accent)
                    }
                    .frame(height: 28)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            Rectangle().fill(Palette.hairline).frame(height: 1)
            HStack {
                Text("Hide Empty Columns").font(.system(size: 13))
                Spacer(minLength: 12)
                Toggle("Hide Empty Columns", isOn: Binding(
                    get: { board.snapshot.hidesEmptyColumns },
                    set: { if $0 != board.snapshot.hidesEmptyColumns { board.toggleHidesEmptyColumns() } }
                ))
                .toggleStyle(.switch).controlSize(.mini).labelsHidden()
                .tint(Palette.accent)
            }
            .frame(height: 36)
            .padding(.horizontal, 14)
        }
        .frame(width: 264)
    }
}

/// The projects as a row to pick from, not a menu to open: which ones there
/// are, which are shown and which one wants you are all in sight. Those that
/// don't fit are in a menu at the end.
///
/// Measures once with AppKit font metrics instead of building 13 `ViewThatFits`
/// variants (~90 buttons/menus) on every open and sidebar slide frame.
struct ProjectScope: View, Equatable {
    let board: BoardModel
    let projects: [ProjectKey]
    let standouts: [ProjectKey: BoardCard.Status]
    let filter: Set<ProjectKey>
    let showing: Int
    let availableWidth: CGFloat

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.projects == b.projects && a.standouts == b.standouts && a.filter == b.filter
            && a.showing == b.showing && (a.showing > 0 || abs(a.availableWidth - b.availableWidth) < 1)
    }

    private static let labelAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12.5, weight: .medium)]
    private static let hostAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11)]

    private static func textWidth(_ text: String, attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        ceil((text as NSString).size(withAttributes: attributes).width)
    }

    private static let allProjectsWidth: CGFloat = textWidth("All Projects", attributes: labelAttributes) + 22

    static func fittingCount(projects: [ProjectKey], standouts: [ProjectKey: BoardCard.Status],
                             filter: Set<ProjectKey>, availableWidth: CGFloat) -> Int {
        let cap = min(projects.count, 12)
        guard cap > 0 else { return 0 }
        let chipWidths: [CGFloat] = projects.prefix(cap).map { project in
            let nameW = textWidth(project.name, attributes: labelAttributes)
            let hostW: CGFloat = project.host.isLocal ? 0 : (5 + 15 + textWidth(project.host.rawValue, attributes: hostAttributes))
            let dotW: CGFloat = standouts[project] != nil ? 12 : 0
            return 22 + 16 + 6 + nameW + hostW + dotW
        }
        var prefix = [CGFloat](repeating: allProjectsWidth, count: cap + 1)
        for i in 0..<cap {
            prefix[i + 1] = prefix[i] + 2 + chipWidths[i]
        }
        for count in (0...cap).reversed() {
            var total = prefix[count]
            if count < projects.count {
                let hidden = projects.dropFirst(count)
                let chosen = hidden.filter(filter.contains)
                let label = chosen.count == 1 ? chosen[0].name : chosen.isEmpty ? "\(hidden.count) More" : "\(chosen.count) Selected"
                let dotW: CGFloat = Self.standout(in: hidden, standouts: standouts) != nil ? 11 : 0
                total += 2 + 22 + textWidth(label, attributes: labelAttributes) + dotW + 5 + 10
            }
            if total <= availableWidth { return count }
        }
        return 0
    }

    /// Highest-priority standout status among overflow projects (`needsYou` >
    /// `finished` > `working`) so an agent waiting in a hidden project stays visible.
    static func standout<S: Sequence>(in hidden: S, standouts: [ProjectKey: BoardCard.Status]) -> BoardCard.Status? where S.Element == ProjectKey {
        let statuses = hidden.compactMap { standouts[$0] }
        for status in [BoardCard.Status.needsYou, .finished, .working] where statuses.contains(status) {
            return status
        }
        return nil
    }

    var body: some View {
        row(projects, showing: showing)
    }

    private func row(_ projects: [ProjectKey], showing count: Int) -> some View {
        HStack(spacing: 2) {
            Button { board.filter = [] } label: { Text("All Projects").padding(.horizontal, 10).frame(height: 28) }
                .buttonStyle(ScopeButtonStyle(on: filter.isEmpty))
                .fixedSize()
                .accessibilityAddTraits(filter.isEmpty ? .isSelected : [])
            ForEach(projects.prefix(count), id: \.self) { project in
                let on = filter.contains(project)
                Button { board.toggleFilter(project, adding: NSEvent.modifierFlags.contains(.command)) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "folder").font(.system(size: 11)).foregroundStyle(.secondary)
                        ProjectNameLabel(key: project, font: .system(size: 12.5, weight: on ? .medium : .regular),
                                         nameStyle: on ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        if let status = standouts[project] { StatusDot(status: status) }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                }
                .buttonStyle(ScopeButtonStyle(on: on))
                .fixedSize()
                .help("\(project.displayName) (⌘-click to show several)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            if count < projects.count {
                more(Array(projects.dropFirst(count)), maxWidth: count == 0 ? max(80, availableWidth - Self.allProjectsWidth - 4) : nil)
            }
        }
    }

    private func more(_ hidden: [ProjectKey], maxWidth: CGFloat?) -> some View {
        let chosen = hidden.filter(filter.contains)
        let overflowStatus = Self.standout(in: hidden, standouts: standouts)
        return Menu {
            ForEach(hidden, id: \.self) { project in
                Toggle(project.displayName, isOn: Binding(get: { filter.contains(project) },
                                                          set: { _ in board.toggleFilter(project, adding: !chosen.isEmpty) }))
            }
        } label: {
            HStack(spacing: 5) {
                Text(chosen.count == 1 ? chosen[0].name : chosen.isEmpty ? "\(hidden.count) More" : "\(chosen.count) Selected")
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let overflowStatus { StatusDot(status: overflowStatus) }
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .frame(maxWidth: maxWidth, alignment: .leading)
        }
        .menuStyle(.button)
        .buttonStyle(ScopeButtonStyle(on: !chosen.isEmpty))
        .menuIndicator(.hidden)
        .fixedSize(horizontal: maxWidth == nil, vertical: true)
        .help("More projects")
    }
}

/// The sidebar's dot, for what an agent is doing.
private struct StatusDot: View {
    let status: BoardCard.Status

    private var activity: ActivityState? {
        switch status {
        case .working: .running
        case .needsYou, .finished: .needsAttention
        case .exited: .exited(status: 0)
        case .idle: .idle
        case .notStarted, .done: nil
        }
    }

    var body: some View {
        if let activity { ActivityDot(state: activity).accessibilityLabel(status.spoken ?? "") }
    }
}

/// As a row of History's filters.
private struct ScopeButtonStyle: ButtonStyle {
    let on: Bool

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, on: on) }

    private struct Face: View {
        let configuration: Configuration
        let on: Bool
        @State private var hovering = false
        @Environment(\.overlayActive) private var overlayActive

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: on ? .medium : .regular))
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(on ? Palette.selectionFill : hovering && !overlayActive ? Palette.hoverFill : .clear))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

/// A block per project, or every project's cards together: two pictures of the page, as
/// Finder's view switch is.
private struct LayoutSwitch: View {
    let grouped: Bool
    let toggle: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            segment("rectangle.grid.1x2", "By Project", "A block for each project, across the columns", on: grouped)
            segment("rectangle.split.3x1", "Combined", "Every project’s cards together; each column scrolls by itself", on: !grouped)
        }
        .padding(2)
        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline, lineWidth: 0.75))
        .accessibilityRepresentation {
            Toggle("Group by Project", isOn: Binding(get: { grouped }, set: { _ in toggle() }))
        }
    }

    private func segment(_ symbol: String, _ name: String, _ help: String, on: Bool) -> some View {
        Button { if !on { toggle() } } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 11))
                Text(name).font(.system(size: 12.5, weight: on ? .medium : .regular))
            }
                .foregroundStyle(on ? Color.primary : Color.secondary)
                .fixedSize()
                .frame(maxWidth: .infinity)
                .frame(height: 26)
                .background(RoundedRectangle(cornerRadius: Radius.control - 2, style: .continuous)
                    .fill(on ? Color(light: NSColor(white: 1, alpha: 1), dark: NSColor(white: 1, alpha: 0.16)) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

/// A button that is only its words until the pointer is on it, or it is on.
private struct QuietButtonStyle: ButtonStyle {
    var on = false

    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration, on: on) }

    private struct Label: View {
        let configuration: Configuration
        let on: Bool
        @State private var hovering = false
        @Environment(\.overlayActive) private var overlayActive

        var body: some View {
            configuration.label
                .font(.system(size: 12.5))
                .foregroundStyle(on || (hovering && !overlayActive) ? Color.primary : Color.secondary)
                .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(on ? Palette.selectionFill : hovering && !overlayActive ? Palette.controlFill : .clear))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

// MARK: - A column

private struct BoardColumnView: View {
    @ObservedObject var board: BoardModel
    @ObservedObject var drag: BoardDrag
    let column: BoardSnapshot.Column

    private var isTarget: Bool { drag.target?.column == column.id }

    var body: some View {
        full
        .frame(maxHeight: .infinity, alignment: .top)
        .background(ColumnSurface())
        .background(BoardAnchor(geometry: board.geometry, part: .column(column.id)))
    }

    private var full: some View {
        VStack(spacing: 0) {
            ColumnHeading(board: board, column: column).frame(height: BoardLayout.heading)
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    VStack(spacing: 8) {
                        let writing = board.composer.map { $0.column == column.id && $0.editing == nil } ?? false
                        if writing, board.composer?.atTop == true {
                            ComposerView(board: board).id("composer-top")
                        }
                        LazyVStack(spacing: 8) {
                            BoardCards(board: board, drag: drag, column: column, grouped: board.filter.count == 1, items: items)
                        }
                        if writing, board.composer?.atTop == false {
                            ComposerView(board: board).id("composer-bottom")
                        }
                        if column.count == 0, !isTarget, board.composer?.column != column.id {
                            Text(emptyText)
                                .font(.system(size: 12))
                                .foregroundStyle(Palette.quietText)
                                .lineSpacing(2)
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: .infinity)
                                .padding(.horizontal, 12)
                                .padding(.top, 4)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 2)
                    .padding(.bottom, 8)
                    .background(BoardAnchor(geometry: board.geometry, part: .list(column.id)))
                }
                // No bar: over cards even a thin one is a line down the column. A
                // card cut off at the edge says there is more.
                .scrollIndicators(.never)
                .onChange(of: board.composer?.column) { _, col in
                    guard col == column.id, board.composer?.editing == nil else { return }
                    proxy.scrollTo(board.composer?.atTop == true ? "composer-top" : "composer-bottom", anchor: .center)
                }
                .onChange(of: board.reveal, initial: true) { _, reveal in
                    guard let reveal, reveal.serial != board.revealed,
                          column.shown.contains(where: { $0.id == reveal.card }) else { return }
                    revealLazyCard(board: board, reveal: reveal, scroll: {
                        proxy.scrollTo(BoardSection.Item.id(for: reveal.card), anchor: .center)
                    })
                }
            }
        }
    }

    private var emptyText: String {
        if !board.filter.isEmpty { return "" }   // the heading's 0 says it
        return switch column.id {
        case BoardState.inProgress: "No sessions in progress"
        case BoardState.needsReply: "No questions for you"
        case BoardState.blocked: "Drop here what waits on something else"
        case BoardState.later: "Nothing kept for later"
        case BoardState.done: "Nothing finished this week"
        default: ""
        }
    }

    private var items: [BoardSection.Item] {
        BoardSection.sections(of: column, grouped: false, projects: [], hand: drag.cards, target: drag.target).flatMap(\.items)
    }
}

/// A column's name in the sidebar's heading capitals, larger, with a count
/// that stays out of its way.
private struct ColumnTitle: View {
    let column: BoardSnapshot.Column

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(column.name.uppercased()).font(.system(size: 12.5, weight: .semibold)).tracking(1.2)
            Text("\(column.count)").font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Palette.quietText).layoutPriority(1)
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(column.name), \(column.count) cards")
        .accessibilityAddTraits(.isHeader)
    }
}

/// A column's name, count and buttons, over its cards or, grouped, over every
/// project's. Dragged, it moves the column.
private struct ColumnHeading: View {
    @ObservedObject var board: BoardModel
    let column: BoardSnapshot.Column
    /// A card in hand would land in this column.
    /// In the bar over the projects' blocks. A card is then written inside a
    /// project, so there is no + here.
    var alone = false
    @Environment(\.undoManager) private var undoManager
    @Environment(\.overlayActive) private var overlayActive
    @State private var hovering = false

    private var lit: Bool { hovering && !overlayActive }

    var body: some View {
        Group {
            if let renaming = board.renaming, !renaming.isNew, renaming.column == column.id {
                ColumnNameField(board: board, name: column.name).id(board.renaming?.id).padding(.horizontal, 8)
            } else {
                ColumnTitle(column: column)
                // The same room on both sides, so the buttons that come and
                // go at the ends never move the name off the middle.
                .padding(.horizontal, alone ? 36 : 62)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    BoardMouse(geometry: board.geometry, onPress: { _ in board.clearSelection() },
                               onDoubleClick: { board.renaming = .init(column: column.id, isNew: false) },
                               onDrag: { board.drag.beginColumn(column.id, from: $0, event: $1, undoManager: undoManager) })
                        .contextMenu { ColumnMenu(board: board, column: column) }
                }
                .overlay(alignment: .trailing) {
                    HStack(spacing: 2) {
                        Menu { ColumnMenu(board: board, column: column) } label: {
                            Image(systemName: "ellipsis").font(.system(size: 12, weight: .medium))
                                .frame(width: 24, height: 24)
                        }
                        .menuStyle(.button)
                        .buttonStyle(QuietButtonStyle())
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("Column options")
                        .opacity(lit ? 1 : 0)
                        if column.id != BoardState.done, !alone {
                            HeadButton(symbol: "plus", help: "New Session") { board.compose(in: column.id, atTop: true) }
                        }
                    }
                    .padding(.trailing, 8)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .background(BoardHoverArea(geometry: board.geometry) { hovering = $0 })
    }
}

private struct ColumnMenu: View {
    @ObservedObject var board: BoardModel
    let column: BoardSnapshot.Column
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        Button("Rename") {
            if column.collapsed { board.showColumn(column.id, true) }
            board.renaming = .init(column: column.id, isNew: false)
        }
        Button(column.collapsed ? "Show Column" : "Hide Column") { board.showColumn(column.id, column.collapsed) }
        Toggle("Show Last Replies", isOn: Binding(get: { column.showsLastMessages },
                                                   set: { _ in board.toggleLastMessages(column.id) }))
        let tabs = board.closableTabs(column.cards.map(\.id))
        if !tabs.isEmpty {
            Divider()
            Button(tabs.count == 1 ? "Close Tab" : "Close \(tabs.count) Tabs") {
                board.closeTabs(tabs, undoManager: undoManager)
            }
        }
        if column.canDelete {
            Divider()
            Button("Delete Column") { board.deleteColumn(column.id, undoManager: undoManager) }
        }
    }
}

/// Cards one under the other, with the space for the one in hand. `grouped`:
/// the page already says which project they are from, so they don't.
private struct BoardCards: View {
    @ObservedObject var board: BoardModel
    @ObservedObject var drag: BoardDrag
    let column: BoardSnapshot.Column
    let grouped: Bool
    let items: [BoardSection.Item]
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let moving = Set(drag.cards?.ids ?? [])
        ForEach(items) { item in
            switch item {
            case .card(let card):
                row(card).opacity(moving.contains(card.id) ? 0.25 : 1)
            case .gap(let height):
                gap(height)
            }
        }
    }

    @ViewBuilder
    private func row(_ card: BoardCard) -> some View {
        if let editing = board.composer?.editing, card.id == .planned(editing) {
            ComposerView(board: board)
        } else {
            BoardCardRow(card: card, selected: board.selection.contains(card.id), grouped: grouped,
                         lastMessage: column.showsLastMessages ? board.lastMessages[card.id]?.reply : nil,
                         branch: board.lastMessages[card.id]?.branch,
                         board: board, undoManager: undoManager)
                .equatable()
                .transition(.identity)
        }
    }

    private func gap(_ height: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: CardFace.radius, style: .continuous)
            .fill(Palette.laneFill)
            .overlay(RoundedRectangle(cornerRadius: CardFace.radius, style: .continuous).strokeBorder(Palette.hairline))
            .frame(height: height)
            .background(BoardAnchor(geometry: board.geometry, part: .gap))
            .transition(.identity)
    }
}

// MARK: - A project

/// One project: a block of its own, holding its cards in every column under a
/// bar that folds all of it. The bar stays in view while its cards scroll, so a long
/// project never loses its name.
private struct ProjectPanel: View {
    @ObservedObject var board: BoardModel
    @ObservedObject var drag: BoardDrag
    let project: ProjectKey?
    let summary: BoardSnapshot.ProjectSummary
    let viewportWidth: CGFloat
    let order: [String]
    let frames: [String: CGRect]
    let columns: [String: BoardSnapshot.Column]
    let items: [String: [BoardSection.Item]]
    @Environment(\.overlayActive) private var overlayActive

    private var folded: Bool { !board.isSearching && (project.map(board.state.foldedProjects.contains) ?? false) }
    /// A card stays in its project: while one is in hand, the others step back.
    private var aside: Bool { drag.cards.map { $0.lead.project != project } ?? false }
    /// Holds the source project's height while dragging out of its tallest
    /// column so projects below don't jump upward before drop.
    private var dragContentFloorHeight: CGFloat? {
        guard let hand = drag.cards, hand.lead.project == project, let floor = hand.projectFloorHeight else { return nil }
        return max(0, floor - BoardLayout.projectBar)
    }

    var body: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: BoardLayout.projectBar)
            if !folded {
                HStack(alignment: .top, spacing: BoardLayout.gap) {
                    ForEach(order, id: \.self) { id in
                        Group {
                            if let column = columns[id] {
                                ProjectCell(board: board, drag: drag, project: project, column: column, items: items[id] ?? [])
                                    .modifier(InHand(ghost: drag.ghost, active: drag.column?.id == id))
                            } else {
                                Color.clear.frame(height: 1)
                            }
                        }
                        .frame(width: frames[id]?.width)
                        .frame(maxHeight: .infinity, alignment: .top)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: dragContentFloorHeight, alignment: .topLeading)
                .background { ColumnLines(order: order, frames: frames) }
            }
        }
        .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(Palette.laneFill))
        // Rectangular clip (no continuous-corner mask): hides cards fading out
        // while a project folds/unfolds without forcing a rounded-mask layer.
        .clipped()
        .background(BoardAnchor(geometry: board.geometry, part: .project(project)))
        .overlay(alignment: .top) {
            StickyProjectBarHost(
                geometry: board.geometry,
                bar: ProjectBar(board: board, project: project, summary: summary, viewportWidth: viewportWidth,
                                folded: folded, isSearching: board.isSearching, overlayActive: overlayActive, order: order, frames: frames)
            )
        }
        .opacity(aside ? 0.4 : 1)
    }
}

/// Pins a `ProjectBar` vertically inside its `ProjectPanel` via AppKit frame
/// updates on `.projects` scroll notifications — avoiding SwiftUI `GeometryReader`
/// and `ViewGraph` re-layout on every horizontal/vertical scroll frame.
private struct StickyProjectBarHost: NSViewRepresentable {
    let geometry: BoardGeometry
    let bar: ProjectBar

    func makeNSView(context: Context) -> ContainerView {
        ContainerView(geometry: geometry, bar: bar)
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        nsView.update(geometry: geometry, bar: bar)
    }

    static func dismantleNSView(_ nsView: ContainerView, coordinator: ()) {
        MainActor.assumeIsolated { nsView.tearDown() }
    }

    final class ContainerView: NSView {
        private var geometry: BoardGeometry
        private var lastBar: ProjectBar
        private let cornerCover = CornerCoverView()
        private let hostingView: NSHostingView<ProjectBar>
        private let bottomLine = HairlineView()
        private let addButton = AddButton()
        private weak var addSlotView: NSView?

        init(geometry: BoardGeometry, bar: ProjectBar) {
            self.geometry = geometry
            self.lastBar = bar
            self.hostingView = NSHostingView(rootView: bar)
            super.init(frame: .zero)
            hostingView.wantsLayer = true
            addSubview(cornerCover)
            addSubview(hostingView)
            addSubview(bottomLine)
            addSubview(addButton)
            configureBar()
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            if !addButton.isHidden, addButton.frame.contains(local) {
                return addButton.hitTest(local)
            }
            guard hostingView.frame.contains(local) else { return nil }
            return hostingView.hitTest(local)
        }

        private func configureBar() {
            var wired = lastBar
            wired.onAddSlotMount = { [weak self] view in
                self?.addSlotView = view
                self?.updateAddButton(commitFrame: !(self?.geometry.isScrolling ?? false))
            }
            hostingView.rootView = wired
            addButton.onClick = { [weak self] in
                guard let self, let project = self.lastBar.project else { return }
                self.lastBar.board.compose(for: project)
            }
            addButton.isScrolling = { [weak self] in self?.geometry.isScrolling ?? false }
            if let project = lastBar.project { addButton.toolTip = "New Session in \(project.name)" }
            // Label width can change (e.g. count 9 -> 10) after SwiftUI lays
            // out the new rootView; re-sync once on the next turn.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateAddButton(commitFrame: !self.geometry.isScrolling)
            }
        }

        func update(geometry: BoardGeometry, bar: ProjectBar) {
            if self.geometry !== geometry {
                unregister()
                self.geometry = geometry
                if window != nil { register() }
            }
            if lastBar != bar {
                lastBar = bar
                configureBar()
            }
            reposition()
        }

        func tearDown() {
            unregister()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                register()
                reposition()
                DispatchQueue.main.async { [weak self] in self?.reposition() }
            } else {
                unregister()
            }
        }

        override func layout() {
            super.layout()
            reposition()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            reposition()
        }

        private func register() {
            geometry.registerStickyY(self) { [weak self] in self?.reposition() }
            geometry.registerStickyX(self) { [weak self] in
                guard let self else { return }
                self.updateAddButton(commitFrame: !self.geometry.isScrolling)
            }
            geometry.registerScrollSettle(self) { [weak self] in self?.updateAddButton(commitFrame: true) }
        }

        private func unregister() {
            geometry.unregisterStickyY(self)
            geometry.unregisterStickyX(self)
            geometry.unregisterScrollSettle(self)
        }

        private func reposition() {
            let width = bounds.width
            let height = bounds.height
            guard width > 0, height > 0 else { return }
            let down: CGFloat
            if let scroll = geometry.scrollView(.projects), let document = scroll.documentView, window != nil {
                let topInDoc = convert(bounds, to: document).minY
                let clipY = scroll.contentView.bounds.minY
                down = min(max(0, clipY - topInDoc), max(0, height - BoardLayout.projectBar))
            } else {
                down = 0
            }
            let pinned = down > 0
            let barFrame = NSRect(x: 0, y: down, width: width, height: BoardLayout.projectBar)
            if hostingView.frame != barFrame {
                hostingView.frame = barFrame
            }
            let coverFrame = NSRect(x: 0, y: down, width: width, height: max(0, BoardLayout.projectBar - Radius.card))
            if cornerCover.frame != coverFrame {
                cornerCover.frame = coverFrame
            }
            cornerCover.isHidden = !pinned
            let lineFrame = NSRect(x: 0, y: down + BoardLayout.projectBar - 1, width: width, height: 1)
            if bottomLine.frame != lineFrame {
                bottomLine.frame = lineFrame
            }
            bottomLine.isHidden = !pinned
            if let layer = hostingView.layer {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                layer.masksToBounds = false
                layer.shadowColor = NSColor.black.cgColor
                layer.shadowRadius = 4
                layer.shadowOffset = CGSize(width: 0, height: 2)
                layer.shadowPath = pinned ? CGPath(rect: hostingView.bounds, transform: nil) : nil
                layer.shadowOpacity = pinned ? (isDark ? 0.28 : 0.08) : 0
            }
            updateAddButton(commitFrame: !geometry.isScrolling)
        }

        private func updateAddButton(commitFrame: Bool) {
            guard lastBar.project != nil, let slot = addSlotView, slot.window != nil else {
                addButton.isHidden = true
                return
            }
            let slotX = slot.convert(slot.bounds, to: hostingView).minX
            guard slotX > 0 else {
                addButton.isHidden = true
                return
            }
            addButton.isHidden = false
            addButton.isEnabled = !lastBar.overlayActive
            if lastBar.overlayActive || geometry.isScrolling { addButton.resetHover() }
            let buttonSize: CGFloat = 22
            let width = bounds.width
            let labelWidth = min(width, max(200, lastBar.viewportWidth - 2 * BoardLayout.inset))
            let scrollX = max(0, geometry.scrollView(.columns)?.contentView.bounds.origin.x ?? 0)
            let aside = min(scrollX, max(0, width - labelWidth))
            let targetX = slotX + aside
            let y = hostingView.frame.minY + (BoardLayout.projectBar - buttonSize) / 2
            if commitFrame || addButton.frame.width == 0 {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                addButton.layer?.transform = CATransform3DIdentity
                CATransaction.commit()
                let frame = NSRect(x: targetX, y: y, width: buttonSize, height: buttonSize)
                if addButton.frame != frame { addButton.frame = frame }
            } else {
                // Pure GPU transform during horizontal scroll: moves in exact
                // lockstep with `StickyProjectLabelHost` with zero layout churn.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                addButton.layer?.transform = CATransform3DMakeTranslation(targetX - addButton.frame.minX, y - addButton.frame.minY, 0)
                CATransaction.commit()
            }
        }

        private final class CornerCoverView: NSView {
            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                layerContentsRedrawPolicy = .onSetNeedsDisplay
            }
            required init?(coder: NSCoder) { fatalError() }
            override var wantsUpdateLayer: Bool { true }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func updateLayer() {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
                }
            }
        }

        private final class HairlineView: NSView {
            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                wantsLayer = true
                layerContentsRedrawPolicy = .onSetNeedsDisplay
            }
            required init?(coder: NSCoder) { fatalError() }
            override var wantsUpdateLayer: Bool { true }
            override func hitTest(_ point: NSPoint) -> NSView? { nil }
            override func updateLayer() {
                let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                layer?.backgroundColor = NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.13 : 0.11).cgColor
            }
        }

        private final class AddButton: NSButton {
            var onClick: (() -> Void)?
            var isScrolling: (() -> Bool)?
            private var hoverTrackingArea: NSTrackingArea?
            private var hovering = false

            override init(frame frameRect: NSRect) {
                super.init(frame: frameRect)
                isBordered = false
                bezelStyle = .regularSquare
                title = ""
                let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New Session")?.withSymbolConfiguration(config)
                toolTip = "New Session"
                wantsLayer = true
                layer?.cornerRadius = Radius.control
                layer?.cornerCurve = .continuous
                target = self
                action = #selector(pressed)
                applyStyle()
            }

            required init?(coder: NSCoder) { fatalError() }

            @objc private func pressed() { onClick?() }

            func resetHover() {
                guard hovering else { return }
                hovering = false
                applyStyle()
            }

            override func viewDidChangeEffectiveAppearance() {
                super.viewDidChangeEffectiveAppearance()
                applyStyle()
            }

            private func applyStyle() {
                effectiveAppearance.performAsCurrentDrawingAppearance {
                    contentTintColor = hovering ? .labelColor : .secondaryLabelColor
                    if hovering {
                        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                        layer?.backgroundColor = NSColor(white: isDark ? 1 : 0, alpha: isDark ? 0.12 : 0.07).cgColor
                    } else {
                        layer?.backgroundColor = nil
                    }
                }
            }

            override func updateTrackingAreas() {
                super.updateTrackingAreas()
                if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
                let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
                addTrackingArea(area)
                hoverTrackingArea = area
            }

            override func mouseEntered(with event: NSEvent) {
                guard isEnabled, isScrolling?() != true else { return }
                hovering = true
                applyStyle()
            }

            override func mouseExited(with event: NSEvent) {
                resetHover()
            }
        }
    }
}

/// Pins a `ProjectBar`'s label horizontally via a `CATransform3DMakeTranslation`
/// layer transform on `.columns` scroll notifications — avoiding SwiftUI
/// `.visualEffect`, `CATransaction.flush` churn, and `NSWindow._resetDragMargins`
/// invalidation on every horizontal scroll frame.
private struct StickyProjectLabelHost<Content: View>: NSViewRepresentable {
    let geometry: BoardGeometry
    let maxWidth: CGFloat
    let content: Content

    func makeNSView(context: Context) -> ContainerView {
        ContainerView(geometry: geometry, maxWidth: maxWidth, content: content)
    }

    func updateNSView(_ nsView: ContainerView, context: Context) {
        nsView.update(geometry: geometry, maxWidth: maxWidth, content: content)
    }

    static func dismantleNSView(_ nsView: ContainerView, coordinator: ()) {
        MainActor.assumeIsolated { nsView.tearDown() }
    }

    final class ContainerView: NSView {
        private var geometry: BoardGeometry
        private var maxWidth: CGFloat
        private let hostingView: NSHostingView<Content>

        init(geometry: BoardGeometry, maxWidth: CGFloat, content: Content) {
            self.geometry = geometry
            self.maxWidth = maxWidth
            self.hostingView = NSHostingView(rootView: content)
            super.init(frame: .zero)
            wantsLayer = true
            clipsToBounds = true
            hostingView.wantsLayer = true
            addSubview(hostingView)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func update(geometry: BoardGeometry, maxWidth: CGFloat, content: Content) {
            if self.geometry !== geometry {
                self.geometry.unregisterStickyX(self)
                self.geometry = geometry
                if window != nil { register() }
            }
            self.maxWidth = maxWidth
            hostingView.rootView = content
            reposition()
        }

        func tearDown() {
            geometry.unregisterStickyX(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil {
                register()
                reposition()
                DispatchQueue.main.async { [weak self] in self?.reposition() }
            } else {
                geometry.unregisterStickyX(self)
            }
        }

        override func layout() {
            super.layout()
            reposition()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            reposition()
        }

        private func register() {
            geometry.registerStickyX(self) { [weak self] in self?.reposition() }
        }

        private func reposition() {
            let width = bounds.width
            let height = bounds.height
            guard width > 0, height > 0 else { return }
            let labelWidth = min(width, maxWidth)
            let baseFrame = NSRect(x: 0, y: 0, width: labelWidth, height: height)
            if hostingView.frame != baseFrame {
                hostingView.frame = baseFrame
            }
            let scrollX = max(0, geometry.scrollView(.columns)?.contentView.bounds.origin.x ?? 0)
            let aside = min(scrollX, max(0, width - labelWidth))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostingView.layer?.transform = CATransform3DMakeTranslation(aside, 0, 0)
            CATransaction.commit()
        }
    }
}

/// The project's bar. Anywhere on it folds the project.
/// Vertical and horizontal sticking are handled in AppKit (`StickyProjectBarHost`
/// and `StickyProjectLabelHost`) so scrolling never triggers SwiftUI layout or
/// `DisplayList` rebuilds.
private struct ProjectBar: View, Equatable {
    let board: BoardModel
    let project: ProjectKey?
    let summary: BoardSnapshot.ProjectSummary
    let viewportWidth: CGFloat
    let folded: Bool
    let isSearching: Bool
    let overlayActive: Bool
    let order: [String]
    let frames: [String: CGRect]
    var onAddSlotMount: ((NSView) -> Void)?
    @State private var hovering = false

    /// The page asks at every step of a scroll or a slide.
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.project == b.project && a.summary == b.summary && a.viewportWidth == b.viewportWidth
            && a.folded == b.folded && a.isSearching == b.isSearching && a.overlayActive == b.overlayActive && a.order == b.order && a.frames == b.frames
    }

    /// The bar's colour, opaque.
    private var fill: some View {
        ZStack {
            Palette.panelBackground
            Palette.laneBar
            hovering && !overlayActive ? Palette.hoverFill : .clear
        }
    }

    private func toggle(_ keys: NSEvent.ModifierFlags = []) {
        guard !isSearching, let project else { return }
        if !folded { board.geometry.holdBar(of: project) }
        withAnimation(.easeOut(duration: 0.2)) {
            if keys.contains(.option) { board.toggleAllProjects(like: project) } else { board.toggleProject(project) }
        }
    }

    private var labelContent: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .rotationEffect(.degrees(folded ? 0 : 90))
                .animation(.easeOut(duration: 0.2), value: folded)
                .foregroundStyle(.secondary)
                .frame(width: 12)
            Image(systemName: "folder").font(.system(size: 13)).foregroundStyle(.secondary)
            if let project {
                ProjectNameLabel(key: project, font: .system(size: 13.5, weight: .semibold), hostFont: .system(size: 12))
            } else {
                Text("No Project").font(.system(size: 13.5, weight: .semibold))
            }
            Text("\(summary.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(.secondary)
            if project != nil {
                Color.clear.frame(width: 22, height: 22)
                    .background(ProjectBarAddSlotAnchor { view in onAddSlotMount?(view) })
                    .padding(.trailing, 4)
            } else {
                Spacer().frame(width: 4)
            }
            ForEach([BoardCard.Status.needsYou, .finished, .working], id: \.self) { status in
                let count = summary.count(for: status)
                if count > 0 {
                    HStack(spacing: 6) {
                        StatusDot(status: status)
                        Text("\(count) \(status.spoken ?? "")").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .padding(.trailing, 4)
                }
            }
        }
        // A column's line passes behind the words, not through them.
        .background(fill.padding(.vertical, -4).padding(.horizontal, -4))
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    var body: some View {
        StickyProjectLabelHost(geometry: board.geometry,
                               maxWidth: max(200, viewportWidth - 2 * BoardLayout.inset),
                               content: labelContent.accessibilityHidden(true))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .overlay {
            BoardMouse(geometry: board.geometry, onRelease: toggle, onDoubleClick: { toggle() }, onHover: { hovering = $0 })
                .contextMenu { if let project { menu(project) } }
        }
        .frame(height: BoardLayout.projectBar)
        // Opaque: the project's cards scroll under it.
        .background {
            // Folded, it is the whole block: round at the bottom too.
            let bottom = folded ? Radius.card : 0
            fill.clipShape(UnevenRoundedRectangle(topLeadingRadius: Radius.card, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
                                                  topTrailingRadius: Radius.card, style: .continuous))
            // The columns' lines go on through it.
            ColumnLines(order: order, frames: frames)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(project?.displayName ?? "No Project"), \(summary.count) cards, \(folded ? "collapsed" : "expanded")")
        .accessibilityAddTraits([.isButton, .isHeader])
        .accessibilityAction { toggle() }
    }

    @ViewBuilder
    private func menu(_ project: ProjectKey) -> some View {
        Button(folded ? "Expand" : "Collapse") { board.toggleProject(project) }
            .disabled(isSearching)
        Button("Collapse Other Projects") { board.foldOthers(than: project) }
            .disabled(isSearching)
        Button(folded ? "Expand All Projects" : "Collapse All Projects") { board.toggleAllProjects(like: project) }
            .disabled(isSearching)
        Divider()
        Button("Show Only This Project") { board.filter = [project] }
        Button("New Session") { board.compose(for: project) }
    }
}

/// Reports the exact layout position of the `+` slot next to the project name
/// so `StickyProjectBarHost` can keep its interactive AppKit `+` button locked
/// pixel-for-pixel beside the name as the Board scrolls horizontally.
private struct ProjectBarAddSlotAnchor: NSViewRepresentable {
    let onMount: (NSView) -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onLayout = onMount
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.onLayout = onMount
        onMount(view)
    }

    final class AnchorView: NSView {
        var onLayout: ((NSView) -> Void)?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in guard let self else { return }; self.onLayout?(self) } }
        }
        override func setFrameOrigin(_ newOrigin: NSPoint) {
            let changed = frame.origin != newOrigin
            super.setFrameOrigin(newOrigin)
            if changed { onLayout?(self) }
        }
        override func setFrameSize(_ newSize: NSSize) {
            let changed = frame.size != newSize
            super.setFrameSize(newSize)
            if changed { onLayout?(self) }
        }
        override func layout() {
            super.layout()
            onLayout?(self)
        }
    }
}

/// Where a project and a column cross.
struct ProjectCell: View {
    @ObservedObject var board: BoardModel
    @ObservedObject var drag: BoardDrag
    let project: ProjectKey?
    let column: BoardSnapshot.Column
    let items: [BoardSection.Item]

    private var writes: Bool { column.id != BoardState.done && project != nil }
    private var writing: Bool {
        board.composer.map { $0.column == column.id && $0.editing == nil && $0.project == project } ?? false
    }
    private var expanded: Bool {
        board.isSearching || board.expandedCells.contains(.init(project: project, column: column.id))
    }

    /// Shows the top `cap` cards plus any active (`working`/`needsYou`/`finished`),
    /// selected, or edited card and any drop gap so tall project columns stay compact.
    static func cappedItems(_ items: [BoardSection.Item], cap: Int, expanded: Bool,
                            keep: (BoardCard) -> Bool) -> (shown: [BoardSection.Item], hidden: Int) {
        guard !expanded else { return (items, 0) }
        let cardCount = items.count { if case .card = $0 { true } else { false } }
        guard cardCount > cap else { return (items, 0) }
        var kept: [BoardSection.Item] = []
        var takenCards = 0
        var hidden = 0
        for item in items {
            switch item {
            case .gap:
                kept.append(item)
            case .card(let card):
                if takenCards < cap || keep(card) {
                    kept.append(item)
                    takenCards += 1
                } else {
                    hidden += 1
                }
            }
        }
        return (kept, hidden)
    }

    var body: some View {
        let editingID = board.composer?.editing.map(BoardCardID.planned)
        let slice = Self.cappedItems(items, cap: BoardLayout.groupedCellCap, expanded: expanded) { card in
            card.status == .working || card.status == .needsYou || card.status == .finished
                || board.selection.contains(card.id) || card.id == editingID
        }
        VStack(spacing: 8) {
            BoardCards(board: board, drag: drag, column: column, grouped: true, items: slice.shown)
            if slice.hidden > 0 {
                let total = items.count { if case .card = $0 { true } else { false } }
                ShowMoreCardsButton(geometry: board.geometry, total: total) {
                    board.expandCell(project: project, column: column.id)
                }
            }
            if writing { ComposerView(board: board) }
        }
        .padding(8)
        .frame(maxWidth: .infinity, minHeight: 48, maxHeight: .infinity, alignment: .top)
        .contentShape(Rectangle())
        .contextMenu {
            if writes {
                Button("New Session in \(column.name)") { board.compose(in: column.id, project: project) }
            }
        }
    }
}

private struct ShowMoreCardsButton: View {
    let geometry: BoardGeometry
    let total: Int
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    var body: some View {
        let lit = hovering && !overlayActive
        Button(action: action) {
            Text("Show all \(total)")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(lit ? AnyShapeStyle(.primary) : AnyShapeStyle(Palette.quietText))
                .frame(maxWidth: .infinity).frame(height: 26)
                .background(lit ? Palette.hoverFill : .clear, in: RoundedRectangle(cornerRadius: CardFace.radius, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(BoardHoverArea(geometry: geometry) { hovering = $0 })
    }
}

extension BoardSnapshot.Column {
    var standout: BoardCard.Status? { BoardCard.standout(cards) }
}

/// A run of cards in a column (one project's, when grouped), with the space
/// the card in hand would take.
struct BoardSection: Equatable {
    enum Item: Identifiable, Equatable {
        case card(BoardCard)
        case gap(CGFloat)

        static func id(for card: BoardCardID) -> String {
            switch card {
            case .session(let key): "s\u{1F}\(key.host.rawValue)\u{1F}\(key.id)"
            case .planned(let id): "p\u{1F}\(id)"
            case .tab(let id): "t\u{1F}\(id)"
            }
        }

        var id: String {
            switch self {
            case .gap: "gap"
            case .card(let card): Self.id(for: card.id)
            }
        }
    }

    var project: ProjectKey?
    var items: [Item]

    static func sections(of column: BoardSnapshot.Column, grouped: Bool, projects: [ProjectKey],
                         hand: BoardDrag.Cards?, target: BoardDrag.Target?) -> [BoardSection] {
        let moving = Set(hand?.ids ?? [])
        let isTargetColumn = target?.column == column.id
        // Hold dragged cards in their original slots while hovering another
        // column so the source column never shifts or rearranges before drop;
        // only pull them out when actively reordering inside the same column.
        var sections = column.groups.map { group in
            BoardSection(project: group.project,
                         items: group.folded ? [] : group.cards.filter { !isTargetColumn || !moving.contains($0.id) }.map(Item.card))
        }
        guard let hand, let target, isTargetColumn else { return sections }
        var at = grouped ? sections.firstIndex { $0.project == hand.lead.project } : sections.indices.first
        if at == nil {
            // Its project has no cards in this column yet.
            let rank = { (key: ProjectKey?) in key.flatMap(projects.firstIndex) ?? .max }
            let place = grouped ? sections.firstIndex { rank($0.project) > rank(hand.lead.project) } ?? sections.count : 0
            sections.insert(BoardSection(project: grouped ? hand.lead.project : nil, items: []), at: place)
            at = place
        }
        let gap = Item.gap(hand.size.height)
        let row = target.before.flatMap { before in
            sections[at!].items.firstIndex { if case .card(let card) = $0 { card.id == before } else { false } }
        }
        sections[at!].items.insert(gap, at: row ?? sections[at!].items.count)
        return sections
    }
}

private struct HeadButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 24, height: 24)
        }
        .buttonStyle(QuietButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A column's name being typed. Return, or a click elsewhere, keeps it.
private struct ColumnNameField: View {
    let board: BoardModel
    private let opening: UUID?
    @State private var name: String
    @FocusState private var focused: Bool
    @Environment(\.undoManager) private var undoManager

    init(board: BoardModel, name: String) {
        self.board = board
        opening = board.renaming?.id
        _name = State(initialValue: name)
    }

    var body: some View {
        // From the left, though a heading is in the middle: a hint in the
        // middle has the caret blinking inside its words. The hint is drawn
        // here because AutoFill reads a field's own placeholder, and "Name"
        // is a word it offers contacts for (AGENTS.md).
        TextField("", text: $name)
            .plainCommandField()
            .font(.system(size: 12.5, weight: .semibold))
            .focused($focused)
            .accessibilityLabel("Column name")
            .background(alignment: .leading) {
                if name.isEmpty {
                    Text("Name").font(.system(size: 12.5)).foregroundStyle(.tertiary)
                        .padding(.leading, 3).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(CardFace.surface, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.quietText.opacity(0.7)))
            .onSubmit { board.finishRenaming(name, opening: opening, undoManager: undoManager) }
            .onChange(of: focused) { _, isFocused in
                if isFocused { OverlayFocus.suppressActiveFieldEditor(in: NSApp.keyWindow) }
                else { board.finishRenaming(name, opening: opening, undoManager: undoManager) }
            }
            .onAppear { FieldFocus.claim { focused = true } }
    }
}

// MARK: - A card

private struct BoardCardRow: View, Equatable {
    let card: BoardCard
    let selected: Bool
    let grouped: Bool
    let lastMessage: String?
    let branch: String?
    let board: BoardModel
    let undoManager: UndoManager?
    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.card == b.card && a.selected == b.selected && a.grouped == b.grouped && a.lastMessage == b.lastMessage && a.branch == b.branch
            && a.undoManager === b.undoManager
    }

    private var over: Bool { hovering && !overlayActive }

    var body: some View {
        // A row's grey wash would sink a card into its column. A card comes
        // forward: it keeps its own white, with a line round it and a lift.
        // Shadow lives directly on the opaque card background shape (when
        // selected), avoiding an offscreen `.compositingGroup()` layer per card.
        CardFace(card: card, grouped: grouped, lastMessage: lastMessage, branch: branch, lit: over || selected,
                 elevated: selected,
                 fill: selected ? CardFace.raised : over ? CardFace.raised.opacity(0.5) : .clear,
                 line: selected ? Palette.cardEdgeSelected : over ? Palette.cardEdgeHover : Palette.cardEdge)
            .overlay {
                BoardMouse(geometry: board.geometry, part: .card(card.id),
                           onPress: { click in
                               // A press on one of several selected cards may
                               // be the start of dragging them all.
                               if click != .plain || !board.selection.contains(card.id) { board.select(card.id, click) }
                           },
                           onRelease: { _ in board.select(card.id) },
                           onDoubleClick: { board.open(card.id) },
                           onDrag: { board.drag.begin(card.id, from: $0, event: $1, undoManager: undoManager) },
                           onHover: { hovering = $0 })
                    .contextMenu { BoardCardMenu(board: board, card: card, undoManager: undoManager) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spoken)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { board.open(card.id) }
            .accessibilityActions {
                ForEach(board.snapshot.columns) { column in
                    Button("Move to \(column.name)") { board.move([card.id], to: column.id, undoManager: undoManager) }
                }
            }
    }

    private var spoken: String {
        [card.title, card.status.spoken, card.project?.displayName, card.age].compactMap { $0 }.joined(separator: ", ")
    }
}

extension BoardCard.Status {
    var spoken: String? {
        switch self {
        case .notStarted, .idle: nil
        case .working: "working"
        case .needsYou: "needs you"
        case .finished: "finished"
        case .exited: "stopped"
        case .done: "done"
        }
    }
}

/// How a card looks, in its column and in hand: the sidebar's row, with room
/// for more. The agent's mark leads, the dot at the end says what it is doing.
struct CardFace: View {
    let card: BoardCard
    let grouped: Bool
    var lastMessage: String?
    var branch: String?
    var lit = false
    var elevated = false
    var fill: Color
    var line = Palette.hairline
    var lineWidth: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let radius = Radius.control
    /// A step up from the column it is on: the page's white in light mode,
    /// one more of the column's own lift in dark.
    static let surface = Palette.laneCard
    /// Under the pointer or selected: brighter in dark; in light a card is
    /// white already.
    static let raised = Color(light: .clear, dark: NSColor(white: 1, alpha: 0.085))
    private static let mark: CGFloat = 16

    private var quiet: Bool { !card.hasTab && card.status != .notStarted }

    private func fact(_ symbol: String?, _ text: String) -> some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10)) }
            Text(text).truncationMode(.middle)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 9) {
                Group {
                    if let agent = card.agent {
                        WorkingMark(agent: agent, size: Self.mark, working: card.reportsWorking)
                            .grayscale(card.status == .exited ? 1 : 0)
                            .opacity(card.hasTab ? 1 : lit ? 0.85 : 0.55)
                    }
                }
                .frame(width: Self.mark)
                .padding(.top, 1)
                Text(card.title)
                    .font(.system(size: 14, weight: quiet ? .medium : .semibold))
                    .foregroundStyle(quiet ? Palette.closedRowText : Palette.cardTitle)
                    .lineSpacing(2)
                    // A draft's title is the whole message.
                    .lineLimit(card.status == .notStarted ? 6 : 4)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Only what is going on has a dot: with a hundred cards, one
                // for "idle" on nearly all of them says nothing.
                if card.hasTab, card.status != .idle, !WorkingMark.moves(working: card.reportsWorking, reduceMotion: reduceMotion) {
                    StatusDot(status: card.status).padding(.top, 5)
                }
            }
            Group {
                if let text = card.question ?? lastMessage {
                    Text(text.replacingOccurrences(of: "\n", with: " "))
                        .font(.system(size: 12.5))
                        .lineSpacing(2)
                        .foregroundStyle(card.question == nil ? Palette.cardReply : Palette.cardTitle)
                        .lineLimit(card.question == nil ? 2 : 4)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }
                HStack(spacing: 12) {
                    if !grouped, let project = card.project {
                        fact("folder", project.name)
                        if !project.host.isLocal { fact(HostTag.symbol, project.host.rawValue) }
                    }
                    if let branch { HStack(spacing: 4) { BranchMark(); Text(branch).truncationMode(.middle) } }
                    fact(card.scheduled ? "clock" : nil, card.brief).layoutPriority(1)
                }
                .font(.system(size: 12))
                .foregroundStyle(Palette.quietText)
                .lineLimit(1)
                .padding(.top, 10)
            }
            .padding(.leading, Self.mark + 9)
        }
        .padding(.leading, card.color != nil ? 16 : 14)
        .padding(.trailing, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The mark the session has in the sidebar, where it has it there.
        .overlay(alignment: .leading) {
            if let color = card.color { Capsule().fill(color.color).frame(width: 3).padding(.vertical, 10).padding(.leading, 3) }
        }
        .background {
            let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
            shape
                .fill(card.status == .notStarted ? Self.surface.opacity(0.75) : Self.surface)
                .shadow(color: .black.opacity(elevated ? 0.14 : 0), radius: elevated ? 5 : 0, y: elevated ? 2 : 0)
            if fill != .clear {
                shape.fill(fill)
            }
        }
        .overlay {
            let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
            if card.status == .notStarted {
                shape.strokeBorder(line, style: StrokeStyle(lineWidth: lineWidth, dash: [4, 3]))
            } else {
                shape.strokeBorder(line, lineWidth: lineWidth)
            }
        }
    }
}

private struct BoardCardMenu: View {
    @ObservedObject var board: BoardModel
    let card: BoardCard
    let undoManager: UndoManager?

    var body: some View {
        let cards = board.targets(of: card.id)
        let planned = cards.compactMap(\.planned)
        if cards.count == 1 {
            if let id = card.id.planned {
                Button("Edit") { board.edit(id) }
                Button("Send Now") { board.start(id) }
                Button("Schedule") { board.edit(id); board.chooseSchedule() }
                if card.scheduled { Button("Remove Schedule") { board.removeSchedule(id, undoManager: undoManager) } }
            } else {
                Button("Open") { board.open(card.id) }
            }
            Divider()
        }
        Menu(cards.count == 1 ? "Move To" : "Move \(cards.count) Cards To") {
            let current = cards.count == 1 ? board.snapshot.column(of: card.id)?.id : nil
            ForEach(board.snapshot.columns) { column in
                Button(column.name) { board.move(cards, to: column.id, undoManager: undoManager) }
                    .disabled(column.id == current || (column.id == BoardState.done && planned.count == cards.count))
            }
        }
        let tabs = cards.count == 1 && card.hasTab ? cards.compactMap(\.session) : board.closableTabs(cards)
        if !tabs.isEmpty {
            Button(tabs.count == 1 ? "Close Tab" : "Close \(tabs.count) Tabs") { board.closeTabs(tabs, undoManager: undoManager) }
        }
        if !planned.isEmpty, planned.count == cards.count {
            Divider()
            Button(planned.count == 1 ? "Delete Draft" : "Delete \(planned.count) Drafts") {
                board.deleteCards(planned, undoManager: undoManager)
            }
        }
    }
}

// MARK: - Writing a card

/// A card being written: what the agent will be told, over one row of icons.
private struct ComposerView: View {
    @ObservedObject var board: BoardModel
    @State private var focused = false
    @State private var focusToken = 0
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .topLeading) {
                if board.composer?.text.isEmpty != false {
                    Text("Message")
                        .font(.system(size: 14))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 2)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                NoAutoFillMultilineField(
                    text: board.composerText,
                    fontSize: 14,
                    minLines: 3,
                    maxLines: 8,
                    accessibilityLabel: "Message",
                    focusToken: focusToken,
                    onFocusChange: { isFocused, _ in focused = isFocused }
                )
            }
            // Return is a new line and ⌘Return submits (BoardKeys).
            .onChange(of: board.composer?.text) { _, _ in
                // The box grows with the text; its end stays in sight.
                DispatchQueue.main.async { board.geometry.reveal(.composer) }
            }
            // So does the line a time adds.
            .onChange(of: board.composer?.outcome) { _, _ in
                DispatchQueue.main.async { board.geometry.reveal(.composer) }
            }
            .padding(.trailing, 44)
            ComposerBar(board: board, large: false)
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                ComposerIcon(symbol: "arrow.up.left.and.arrow.down.right", size: 10, mirrored: true, help: "Expand") {
                    board.composer?.expanded = true
                }
                ComposerIcon(symbol: "xmark", size: 10.5, help: "Discard") { board.discardWriting(undoManager: undoManager) }
            }
            .padding(5)
        }
        .background(CardFace.surface, in: RoundedRectangle(cornerRadius: CardFace.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: CardFace.radius, style: .continuous).strokeBorder(Palette.quietText.opacity(0.7)))
        .background(BoardAnchor(geometry: board.geometry, part: .composer))
        .followsControl(board)
        .onAppear {
            takeKeyboard()
            // Again once a long list has its real height, which it doesn't
            // when the page has just opened.
            for wait in [0.03, 0.3] {
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { board.geometry.reveal(.composer) }
            }
        }
        .onChange(of: board.composer?.expanded) { _, expanded in
            if expanded == false { takeKeyboard() }
        }
        .onChange(of: board.composer?.picksTime) { _, open in
            if open == false, board.composer?.expanded == false { takeKeyboard() }
        }
    }

    /// A field selects its text when it gets the keyboard; here the next key
    /// would then replace the whole prompt. The caret goes to its end.
    private func takeKeyboard() {
        FieldFocus.claim {
            focusToken += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                guard let editor = board.geometry.view(.composer)?.window?.firstResponder as? NSTextView, editor.isFieldEditor else { return }
                editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            }
        }
    }
}

extension BoardModel {
    var composerText: Binding<String> {
        Binding(get: { self.composer?.text ?? "" }, set: { self.composer?.text = $0 })
    }
    var composerReady: Bool {
        composer.map { $0.project != nil && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    }
}

private extension View {
    /// What the arrows and Return act on, once ⇥ has left the text.
    func keyboardRing(_ on: Bool, gap: CGFloat = 0) -> some View {
        overlay {
            if on {
                RoundedRectangle(cornerRadius: Radius.control + gap, style: .continuous)
                    .strokeBorder(Palette.accent, lineWidth: 1.5).padding(-gap - (gap > 0 ? 1.5 : 0)).allowsHitTesting(false)
            }
        }
    }

    /// The text keeps the keyboard while ⇥ is on a control: its caret is put
    /// out meanwhile, and a click or a key in it comes back to it.
    func followsControl(_ board: BoardModel) -> some View {
        onChange(of: board.composer?.control) { _, control in
            guard let text = NSApp.keyWindow?.firstResponder as? NSTextView, board.geometry.holds(text) else { return }
            text.insertionPointColor = control == nil ? .textColor : .clear
        }
        .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
            guard board.composer?.control != nil, let text = note.object as? NSTextView, board.geometry.holds(text) else { return }
            board.composer?.control = nil
        }
    }
}

/// Under the text: who does it at the left, what happens to it at the right.
private struct ComposerBar: View {
    @ObservedObject var board: BoardModel
    let large: Bool
    @State private var width: CGFloat = 0

    /// Naming the project too, a column's width has no room for a time: the
    /// agents and the project go above, time or no time, so that choosing one
    /// never moves anything. Otherwise it is one line, and the time shortens.
    private var stacked: Bool { !large && board.composerNamesProject && width < 470 }

    var body: some View {
        // One layout or the other around the same views: the clock keeps its
        // identity, and so its calendar.
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6)) : AnyLayout(HStackLayout(spacing: 0))
        layout {
            HStack(spacing: 2) {
                agents
                // The large box has it on top.
                if board.composerNamesProject, !large { ProjectChoice(board: board).padding(.leading, 6) }
            }
            HStack(spacing: 2) {
                Spacer(minLength: 0)
                ComposerTime(board: board, large: large)
                SendButton(board: board, large: large)
            }
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // The first icon's picture, not its hover shape, is under the text.
        .padding(.leading, -5)
        .padding(.trailing, -4)
    }

    private var agents: some View {
        ForEach(board.agents(for: board.composer?.project), id: \.self) { agent in
            let on = board.composer?.agent == agent
            Button { board.composer?.agent = agent } label: {
                AgentBadge(agent: agent, size: 14)
                    .opacity(on ? 1 : 0.4)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(QuietButtonStyle(on: on))
            .keyboardRing(on && board.composer?.control == .agent)
            .help(agent.displayName)
            .accessibilityLabel(agent.displayName)
            .accessibilityAddTraits(on ? .isSelected : [])
        }
    }
}

/// The project a message is for.
private struct ProjectChoice: View {
    @ObservedObject var board: BoardModel
    var large = false

    var body: some View {
        Menu {
            ForEach(board.projectChoices, id: \.self) { key in
                Button(key.displayName) {
                    board.chooseProject(key)
                }
            }
            Divider()
            Button("Choose Folder…") { chooseProjectFolder { board.composer?.project = $0 } }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder").font(.system(size: large ? 12 : 11))
                Text(board.composer?.project?.name ?? "Project")
                    .font(.system(size: large ? 13 : 11.5, weight: large ? .semibold : .regular)).lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(large ? .primary : .secondary)
            .padding(.horizontal, 6)
            .frame(height: 24)
        }
        .menuStyle(.button).buttonStyle(QuietButtonStyle()).menuIndicator(.hidden)
        .keyboardRing(board.composer?.control == .project)
        .help("Project: \(board.composer?.project?.displayName ?? "none")")
    }
}

/// The clock beside the button: the one place a day and time are chosen. Dim
/// until Schedule is, and then with the time, as much of it as fits.
private struct ComposerTime: View {
    @ObservedObject var board: BoardModel
    let large: Bool

    var body: some View {
        let date: Date? = if case .schedule(let date)? = board.composer?.outcome { date } else { nil }
        ViewThatFits(in: .horizontal) {
            if let date {
                button(BoardModel.when(date, now: Date()), date)
                button(BoardModel.shortWhen(date, now: Date()), date, tight: true)
                button(date.formatted(.dateTime.month(.abbreviated).day()), date, tight: true)
            }
            button(nil, date)
        }
        .keyboardRing(board.composer?.control == .time)
        .popover(isPresented: Binding(get: { board.composer?.picksTime == true && board.composer?.expanded == large },
                                      set: { if !$0 { board.editingScheduleTime = false; board.composer?.picksTime = false } }), arrowEdge: .bottom) {
            SchedulePanel(date: Binding(get: { if case .schedule(let date)? = board.composer?.outcome { date } else { Date() } },
                                        set: { board.composer?.outcome = .schedule($0) }),
                          inHours: board.composer?.picksHour == true,
                          onEditingTimeChange: { board.editingScheduleTime = $0 }) {
                board.editingScheduleTime = false
                board.composer?.picksTime = false
            }
                .popoverTheme()
        }
    }

    /// `tight`: the narrowest column has room for the longest day and time
    /// ("Tomorrow, 12:30 PM") only at this size.
    private func button(_ text: String?, _ date: Date?, tight: Bool = false) -> some View {
        Button { board.composer?.picksTime = true } label: {
            HStack(spacing: 4) {
                Image(systemName: "clock").font(.system(size: 12, weight: .medium))
                if let text { Text(text).font(.system(size: tight ? 11.5 : 12)).lineLimit(1).fixedSize() }
            }
            .padding(.horizontal, text == nil ? 0 : tight ? 2 : 6)
            .frame(minWidth: 24)
            .frame(height: 24)
        }
        .buttonStyle(QuietButtonStyle())
        .disabled(date == nil)
        .opacity(date == nil ? 0.4 : 1)
        .help(date.map { BoardModel.when($0, now: Date()) } ?? "Time")
        .accessibilityLabel(date.map { "Scheduled for \(BoardModel.when($0, now: Date()))" } ?? "Time")
    }
}

/// One button for what becomes of the message. The arrow chooses, before or
/// after the message is written; only the button itself does it.
private struct SendButton: View {
    @ObservedObject var board: BoardModel
    let large: Bool
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let ready = board.composerReady, outcome = board.composer?.outcome ?? .draft
        let ink = ready ? Palette.onAccent : Color.secondary
        let scheduled = if case .schedule = outcome { true } else { false }
        HStack(spacing: 0) {
            Button { board.commitComposer(undoManager: undoManager) } label: {
                Text(scheduled ? "Schedule" : outcome == .send ? "Send" : "Draft")
                    .padding(.leading, large ? 11 : 9).padding(.trailing, large ? 8 : 6).frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .disabled(!ready)
            .help((scheduled ? "Schedule" : outcome == .send ? "Send" : "Save as draft") + " (⌘↩)")
            Rectangle().fill(ink.opacity(0.25)).frame(width: 1).padding(.vertical, 5)
            Menu {
                Toggle("Save as Draft", isOn: Binding(get: { outcome == .draft }, set: { _ in board.composer?.outcome = .draft }))
                Toggle("Send Now", isOn: Binding(get: { outcome == .send }, set: { _ in board.composer?.outcome = .send }))
                Toggle("Schedule", isOn: Binding(get: { scheduled }, set: { _ in
                    board.chooseSchedule()
                    // Once the menu has gone, which would take the panel with it.
                    DispatchQueue.main.async { board.composer?.picksTime = true }
                }))
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                    .frame(width: 20).frame(maxHeight: .infinity).contentShape(Rectangle())
            }
            .menuStyle(.button).menuIndicator(.hidden)
            .accessibilityLabel("Draft, send or schedule")
        }
        .buttonStyle(.plain)
        .font(.system(size: 12.5, weight: .medium))
        .foregroundStyle(ink)
        .fixedSize(horizontal: true, vertical: false)
        .frame(height: large ? 28 : 24)
        .background(ready ? Palette.accent : Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .keyboardRing(board.composer?.control == .action, gap: 2)
        .padding(.leading, 4)
    }
}

/// A day and a time, drawn as the app's other panels are: a month to click in
/// beside the day's hours, and the usual answers above.
private struct SchedulePanel: View {
    @Binding var date: Date
    let inHours: Bool
    let onEditingTimeChange: (Bool) -> Void
    let done: () -> Void
    @State private var month: Date
    @State private var timeText: String
    @State private var timeFocused = false
    @State private var timeControl: NSControl?
    private let calendar = Calendar.current

    init(date: Binding<Date>, inHours: Bool, onEditingTimeChange: @escaping (Bool) -> Void = { _ in }, done: @escaping () -> Void) {
        _date = date
        self.inHours = inHours
        self.onEditingTimeChange = onEditingTimeChange
        self.done = done
        _month = State(initialValue: date.wrappedValue)
        _timeText = State(initialValue: date.wrappedValue.formatted(date: .omitted, time: .shortened))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                ForEach(BoardModel.suggestedTimes(now: Date()), id: \.name) { time in
                    Button {
                        resignTimeField()
                        date = time.date
                        month = time.date
                    } label: {
                        Text(time.name).font(.system(size: 12)).padding(.horizontal, 9).frame(height: 24)
                            .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                    }
                    .buttonStyle(QuietButtonStyle())
                }
            }
            .fixedSize()
            Divider()
            HStack(alignment: .top, spacing: 14) {
                days.overlay(outline(!inHours && !timeFocused))
                Divider()
                hours.overlay(outline(inHours && !timeFocused))
            }
            .frame(height: 218)
            Divider()
            HStack(spacing: 8) {
                Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(.secondary)
                Text(BoardModel.dayLabel(date, now: Date())).font(.system(size: 13, weight: .medium))
                // Temple-styled exact-minute input (no system stepperField):
                // stays unfocused until clicked so calendar arrows and ⇥ work
                // immediately on open.
                NoAutoFillField(
                    text: $timeText,
                    fontSize: 12.5,
                    accessibilityLabel: "Schedule time",
                    focusOnClickOnly: true,
                    onFocusChange: { focused, control in
                        if let control { timeControl = control }
                        timeFocused = focused
                        onEditingTimeChange(focused)
                        if !focused { commitTypedTime() }
                    },
                    onSubmit: {
                        commitTypedTime()
                        resignTimeField()
                    },
                    onExitCommand: {
                        timeText = date.formatted(date: .omitted, time: .shortened)
                        resignTimeField()
                    }
                )
                .frame(width: 72, height: 18)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(timeFocused ? Palette.quietText.opacity(0.6) : Palette.hairline, lineWidth: 0.75))
                .help("Type any time (e.g. 2:28 AM or 14:28)")
                Spacer()
                Button("Done") {
                    commitTypedTime()
                    done()
                }
                .buttonStyle(TemplePrimaryButtonStyle())
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: 343)
        .onChange(of: date) { _, next in
            month = next
            if !timeFocused { timeText = next.formatted(date: .omitted, time: .shortened) }
        }
        .onDisappear { onEditingTimeChange(false) }
    }

    private func commitTypedTime() {
        if let parsed = BoardModel.parseScheduleTime(timeText, on: date, now: Date(), calendar: calendar) {
            date = parsed
            timeText = parsed.formatted(date: .omitted, time: .shortened)
        } else {
            timeText = date.formatted(date: .omitted, time: .shortened)
        }
    }

    private func resignTimeField() {
        if let control = timeControl, let window = control.window,
           window.firstResponder === control.currentEditor() {
            window.makeFirstResponder(nil)
        }
        timeFocused = false
        onEditingTimeChange(false)
    }

    /// What the arrows move (BoardKeys); ⇥ goes to the other.
    private func outline(_ on: Bool) -> some View {
        RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
            .strokeBorder(Palette.quietText.opacity(on ? 0.6 : 0)).padding(-5).allowsHitTesting(false)
    }

    private var days: some View {
        let first = calendar.dateInterval(of: .month, for: month)?.start ?? month
        let blanks = (calendar.component(.weekday, from: first) - calendar.firstWeekday + 7) % 7
        let count = calendar.range(of: .day, in: .month, for: first)?.count ?? 30
        let names = calendar.veryShortStandaloneWeekdaySymbols
        let today = calendar.startOfDay(for: Date())
        return VStack(spacing: 4) {
            HStack(spacing: 2) {
                Text(first.formatted(.dateTime.month(.wide).year())).font(.system(size: 13, weight: .semibold))
                Spacer()
                step("chevron.left", "Previous month", -1).disabled(first <= today)
                step("chevron.right", "Next month", 1)
            }
            .padding(.leading, 6)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(28), spacing: 2), count: 7), spacing: 2) {
                ForEach(0..<7, id: \.self) { index in
                    Text(names[(index + calendar.firstWeekday - 1) % 7]).font(.system(size: 10.5)).foregroundStyle(.tertiary).frame(height: 18)
                }
                ForEach(0..<(blanks + count), id: \.self) { index in
                    if index >= blanks, let day = calendar.date(byAdding: .day, value: index - blanks, to: first) {
                        choice(day.formatted(.dateTime.day()), on: calendar.isDate(day, inSameDayAs: date),
                               strong: calendar.isDateInToday(day), width: 28) {
                            resignTimeField()
                            let time = calendar.dateComponents([.hour, .minute], from: date)
                            let candidate = calendar.date(bySettingHour: time.hour ?? 9, minute: time.minute ?? 0, second: 0, of: day) ?? day
                            let now = Date()
                            if candidate > now {
                                date = candidate
                            } else {
                                let step = 300.0
                                date = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / step).rounded(.down) * step + step)
                            }
                        }
                        .disabled(day < today)
                        .accessibilityLabel(day.formatted(date: .complete, time: .omitted))
                    } else {
                        Color.clear.frame(height: 26)
                    }
                }
            }
        }
        .frame(width: 208, alignment: .top)
    }

    /// Every 5 minutes, plus the chosen minute if it falls between slots.
    private var hours: some View {
        let start = calendar.startOfDay(for: date)
        var times = (0..<288).compactMap { calendar.date(bySettingHour: $0 / 12, minute: ($0 % 12) * 5, second: 0, of: start) }
        let chosen = times.first { calendar.isDate($0, equalTo: date, toGranularity: .minute) } ?? date
        if !times.contains(chosen) { times.append(chosen); times.sort() }
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(times, id: \.self) { time in
                        choice(time.formatted(date: .omitted, time: .shortened), on: time == chosen, width: 78) {
                            resignTimeField()
                            date = time
                        }
                            .disabled(time <= Date())
                            .id(time)
                    }
                }
            }
            .scrollIndicators(.never)
            .onAppear { reader.scrollTo(chosen, anchor: .center) }
            .onChange(of: date) { _, _ in withAnimation(.easeOut(duration: 0.15)) { reader.scrollTo(chosen, anchor: .center) } }
        }
        .frame(width: 78)
    }

    private func step(_ symbol: String, _ name: String, _ by: Int) -> some View {
        Button { month = calendar.date(byAdding: .month, value: by, to: month) ?? month } label: {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).frame(width: 24, height: 24)
        }
        .buttonStyle(QuietButtonStyle())
        .accessibilityLabel(name)
    }

    private func choice(_ text: String, on: Bool, strong: Bool = false, width: CGFloat, _ pick: @escaping () -> Void) -> some View {
        Button(action: pick) { ChoiceFace(text: text, on: on, strong: strong, width: width) }.buttonStyle(.plain)
    }

    private struct ChoiceFace: View {
        let text: String
        let on: Bool
        let strong: Bool
        let width: CGFloat
        @State private var hovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            Text(text)
                .font(.system(size: 12, weight: on || strong ? .semibold : .regular)).monospacedDigit()
                .foregroundStyle(on ? AnyShapeStyle(Palette.onAccent) : isEnabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .frame(width: width, height: 26)
                .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                    .fill(on ? Palette.accent : hovering && isEnabled ? Palette.controlFill : .clear))
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
        }
    }
}

private struct ComposerIcon: View {
    let symbol: String
    var size: CGFloat = 11.5
    /// The arrows from bottom left to top right.
    var mirrored = false
    let help: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .scaleEffect(x: mirrored ? -1 : 1)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .opacity(isEnabled ? 1 : 0.5)
        }
        .buttonStyle(QuietButtonStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The same text with room to write: Return is a new line here.
private struct LargeComposer: View {
    @ObservedObject var board: BoardModel
    @Environment(\.undoManager) private var undoManager
    @FocusState private var focused: Bool

    var body: some View {
        GeometryReader { page in
            ZStack {
                // A click outside goes back to the small box, text and all.
                Color(light: NSColor(white: 0, alpha: 0.16), dark: NSColor(white: 0, alpha: 0.42))
                BoardMouse(geometry: board.geometry, onPress: { _ in board.composer?.expanded = false })
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 2) {
                        ProjectChoice(board: board, large: true)
                        Spacer(minLength: 8)
                        ComposerIcon(symbol: "arrow.down.right.and.arrow.up.left", size: 11, mirrored: true, help: "Collapse (esc)") {
                            board.composer?.expanded = false
                        }
                        ComposerIcon(symbol: "xmark", help: "Discard") { board.discardWriting(undoManager: undoManager) }
                    }
                    TextEditor(text: board.composerText)
                        .font(.system(size: 14))
                        .lineSpacing(3)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.never)
                        .autocorrectionDisabled(true)
                        .disableWritingToolsIfAvailable()
                        .focused($focused)
                        .padding(.leading, -5)
                        .overlay(alignment: .topLeading) {
                            if board.composer?.text.isEmpty != false {
                                Text("Message").font(.system(size: 14)).foregroundStyle(.tertiary).allowsHitTesting(false)
                            }
                        }
                        .padding(14)
                        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.hairline))
                    ComposerBar(board: board, large: true).padding(.horizontal, 4)
                }
                .padding(12)
                .frame(width: min(660, page.size.width - 60), height: min(420, page.size.height - 60))
                .background(BoardMouse(geometry: board.geometry))
                // The window's own pairing: a framed page on the darker surround.
                .background(Palette.tabStripBackground, in: RoundedRectangle(cornerRadius: Radius.panel, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Radius.panel, style: .continuous).strokeBorder(Palette.hairline))
                // One shadow for the panel, not one for each thing on it.
                .compositingGroup()
                .shadow(color: .black.opacity(0.22), radius: 28, y: 10)
            }
        }
        .onChange(of: focused) { _, isFocused in
            guard isFocused else { return }
            // A prompt is taken as typed: quotes and dashes stay plain.
            DispatchQueue.main.async {
                guard let text = NSApp.keyWindow?.firstResponder as? NSTextView else { return }
                text.isAutomaticQuoteSubstitutionEnabled = false
                text.isAutomaticDashSubstitutionEnabled = false
                text.isAutomaticTextReplacementEnabled = false
                text.isAutomaticTextCompletionEnabled = false
                text.setSelectedRange(NSRange(location: text.string.utf16.count, length: 0))
            }
        }
        .followsControl(board)
        .onAppear { FieldFocus.claim { focused = true } }
        .onChange(of: board.composer?.picksTime) { _, open in
            if open == false { FieldFocus.claim { focused = true } }
        }
    }
}

// MARK: - In hand

struct GhostCard: View {
    @ObservedObject var ghost: BoardGhost
    let cards: BoardDrag.Cards
    let grouped: Bool

    var body: some View {
        CardFace(card: cards.lead, grouped: grouped, lastMessage: cards.lastMessage, branch: cards.branch, lit: true, fill: Palette.floatingSurface)
            .overlay(alignment: .topTrailing) {
                if cards.ids.count > 1 {
                    Text("\(cards.ids.count)")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(Palette.onAccent)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 20, minHeight: 20)
                        .background(Palette.accent, in: Capsule())
                        .offset(x: 7, y: -8)
                }
            }
            .frame(width: cards.size.width)
            .shadow(color: .black.opacity(ghost.landing ? 0 : 0.3), radius: 16, y: 8)
            .offset(x: ghost.origin.x, y: ghost.origin.y)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - The tooltip

/// The selected card's last messages, on Space. Never by the pointer: over a
/// page of cards it came up unasked, and stayed as they scrolled away.
private struct BoardTipView: View {
    let board: BoardModel
    let card: BoardCard
    @State private var said: BoardModel.Said?
    @State private var read = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.title).fontWeight(.semibold).lineLimit(card.id.planned == nil ? 3 : 14)
            HStack(spacing: 8) {
                if let agent = card.agent { AgentBadge(agent: agent, size: 12) }
                if let project = card.project {
                    Text(project.name).truncationMode(.middle)
                }
                if let branch = said?.branch ?? board.lastMessages[card.id]?.branch {
                    HStack(spacing: 3) { BranchMark(); Text(branch).truncationMode(.middle) }
                }
                Text(card.age).layoutPriority(1)
            }
            .font(.system(size: 11))
            .foregroundStyle(Palette.quietText)
            .lineLimit(1)
            if let question = card.question { Text(question).lineLimit(6) }
            if let you = said?.you, you != card.title { Text("You: " + you).foregroundStyle(.secondary).lineLimit(2) }
            if let reply = said?.reply { Text(reply).lineLimit(8) }
            else if read, card.id.session != nil, said?.you == nil {
                Text("No messages").foregroundStyle(.secondary)
            }
            Rectangle().fill(Palette.hairline.opacity(0.6)).frame(height: 1).padding(.top, 2)
            HStack(spacing: 10) {
                Text("↩ Open")
                Text("Space Close Preview")
            }
            .font(.system(size: 10.5))
            .foregroundStyle(Palette.quietText)
        }
        .font(.system(size: 12))
        .lineSpacing(1.5)
        .frame(width: 296, alignment: .leading)
        .padding(12)
        .background(Palette.floatingSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.24), radius: 9, y: 5)
        .task {
            said = await board.conversation(card.id)
            read = true
        }
        .accessibilityHidden(true)
    }
}

/// Beside the card, on whichever side has room, and never off the page.
private struct TipPlacement: Layout {
    let card: CGRect

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let tip = subviews.first else { return }
        let size = tip.sizeThatFits(.unspecified)
        let right = card.maxX + 8, left = card.minX - 8 - size.width
        let x = right + size.width <= bounds.width - 8 ? right : max(8, left)
        let y = max(8, min(card.minY, bounds.height - size.height - 12))
        tip.place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y), anchor: .topLeading, proposal: ProposedViewSize(size))
    }
}
