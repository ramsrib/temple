import AppKit
import SwiftUI
import TempleCore

/// Where the Board's cards and columns are on screen.
///
/// Each part puts a small AppKit view behind (or over) itself and registers
/// it here, so a frame is asked for when a drag or an arrow key needs one.
/// SwiftUI's own way, a preference per card, would be re-published for every
/// card on every scrolled frame.
@MainActor
final class BoardGeometry {
    enum Part: Hashable {
        case card(BoardCardID)
        case column(String)
        /// The scrolled content of a column's list.
        case list(String)
        /// The scrolled content that holds the columns.
        case columns
        /// The scrolled content that holds the projects, when grouped.
        case projects
        /// One project's panel; nil is the one for cards without a project.
        case project(ProjectKey?)
        /// The space a dragged card would land in.
        case gap
        /// The card being written.
        case composer
    }

    private final class Entry { weak var view: NSView?; init(_ view: NSView) { self.view = view } }
    /// The newest last. Changing layout, SwiftUI updates a view once more
    /// after making its replacement, and that must not take the part back:
    /// the part would be lost with the old view.
    private var views: [Part: [Entry]] = [:]
    weak var root: NSView?
    var onScroll: (() -> Void)?
    /// How far each list is scrolled, kept while the page is away.
    private var offsets: [Part: CGPoint] = [:]
    private var observers: [Part: NSObjectProtocol] = [:]

    func register(_ part: Part, _ view: NSView) {
        var entries = (views[part] ?? []).filter { $0.view != nil }
        if !entries.contains(where: { $0.view === view }) { entries.append(Entry(view)) }
        views[part] = entries
    }

    /// A view that went takes only itself out: its replacement may already
    /// have registered.
    func unregister(_ part: Part, _ view: NSView) {
        views[part]?.removeAll { $0.view == nil || $0.view === view }
    }

    func view(_ part: Part) -> NSView? { views[part]?.last { $0.view != nil }?.view }

    /// In the page's own coordinates, from its top left corner.
    func frame(_ part: Part) -> CGRect? {
        guard let root, let view = view(part), view.window != nil else { return nil }
        return view.convert(view.bounds, to: root)
    }

    func point(_ event: NSEvent) -> CGPoint {
        root?.convert(event.locationInWindow, from: nil) ?? .zero
    }

    /// Whether this view is on the page: in its columns, wherever they are
    /// scrolled to, or over them (the large message box).
    func holds(_ view: NSView) -> Bool {
        if let columns = self.view(.columns)?.enclosingScrollView, view.isDescendant(of: columns) { return true }
        guard let root, root.window != nil, root.window === view.window else { return false }
        let frame = view.convert(view.bounds, to: root)
        return root.bounds.contains(CGPoint(x: frame.midX, y: frame.midY))
    }

    func scrollView(_ part: Part) -> NSScrollView? { view(part)?.enclosingScrollView }

    /// The one of `others` at about the height of `card`.
    func nearest(_ card: BoardCardID, _ others: [BoardCardID]) -> BoardCardID? {
        guard let y = frame(.card(card))?.midY else { return nil }
        return others.compactMap { id in frame(.card(id)).map { (id, abs($0.midY - y)) } }.min { $0.1 < $1.1 }?.0
    }

    /// Brings a card into view, up and down its column and across the page.
    func reveal(_ card: BoardCardID) { reveal(.card(card)) }

    func reveal(_ part: Part) {
        guard let view = view(part) else { return }
        // Grouped, a project's bar stays over the top of the list.
        let above: CGFloat = scrollView(.projects) == nil ? 10 : 10 + BoardLayout.projectBar
        var room = view.bounds.insetBy(dx: -8, dy: 0)
        room.origin.y -= above
        room.size.height += above + 10
        view.scrollToVisible(room)
    }

    /// Before a project folds with its top scrolled away: its bar is at the top
    /// of the list then, and stays there, under the pointer that clicked it.
    func holdBar(of project: ProjectKey) {
        guard let scroll = scrollView(.projects), let document = scroll.documentView, let panel = view(.project(project)) else { return }
        let top = panel.convert(panel.bounds, to: document).minY, clip = scroll.contentView
        guard top < clip.bounds.minY else { return }
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: top))
        scroll.reflectScrolledClipView(clip)
    }

    /// A list came on screen: back to where it was, and followed from here.
    func track(_ part: Part) {
        guard let scroll = scrollView(part) else { return }
        if let saved = offsets[part], saved != scroll.contentView.bounds.origin {
            scroll.contentView.scroll(to: saved)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        if let old = observers[part] { NotificationCenter.default.removeObserver(old) }
        observers[part] = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self, weak scroll] _ in
                MainActor.assumeIsolated {
                    guard let self, let scroll, scroll.window != nil else { return }
                    self.offsets[part] = scroll.contentView.bounds.origin
                    // The person's own scrolling, not the page following
                    // the arrow keys.
                    if NSApp.currentEvent?.type == .scrollWheel { self.onScroll?() }
                }
            }
    }
}

/// Registers the page, or one part of it, with the Board's geometry.
struct BoardAnchor: NSViewRepresentable {
    let geometry: BoardGeometry
    /// nil: the page itself.
    let part: BoardGeometry.Part?

    final class Anchor: NSView {
        var onWindow: (() -> Void)?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { onWindow?() }
        }
    }

    func makeNSView(context: Context) -> Anchor {
        let view = Anchor()
        connect(view)
        return view
    }

    func updateNSView(_ view: Anchor, context: Context) { connect(view) }

    private func connect(_ view: Anchor) {
        guard let part else { geometry.root = view; return }
        geometry.register(part, view)
        switch part {
        case .list, .columns, .projects:
            // Once the content has its size: before that there is nowhere to
            // scroll to.
            view.onWindow = { [geometry] in DispatchQueue.main.async { geometry.track(part) } }
        default: break
        }
    }
}

/// The mouse on a card or a column's heading: press, double-click, hover and
/// the start of a drag, straight from AppKit. SwiftUI's tap recognizers hold
/// a click back to rule out a second one, and its drag gesture can be
/// cancelled without saying so (the tab strip's lesson).
struct BoardMouse: NSViewRepresentable {
    let geometry: BoardGeometry
    var part: BoardGeometry.Part?
    var onPress: (BoardModel.Click) -> Void = { _ in }
    /// Let go without dragging, after a plain press.
    /// With the keys held at the click: the keyboard may have moved on since.
    var onRelease: (NSEvent.ModifierFlags) -> Void = { _ in }
    var onDoubleClick: () -> Void = {}
    var onDrag: ((_ from: CGPoint, _ event: NSEvent) -> Void)?
    var onHover: (Bool) -> Void = { _ in }

    final class MouseView: NSView {
        var mouse: BoardMouse?
        private var pressed: CGPoint?
        private var tracking: NSTrackingArea?

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        override func mouseEntered(with event: NSEvent) { mouse?.onHover(true) }
        override func mouseExited(with event: NSEvent) { mouse?.onHover(false) }

        override func mouseDown(with event: NSEvent) {
            pressed = nil
            guard let mouse else { return }
            // ⌃-click is the right-click menu's.
            guard !event.modifierFlags.contains(.control) else { return super.mouseDown(with: event) }
            // A click on the page ends typing (a name being edited is kept).
            if window?.firstResponder is NSTextView { window?.makeFirstResponder(nil) }
            let click: BoardModel.Click = event.modifierFlags.contains(.command) ? .command
                : event.modifierFlags.contains(.shift) ? .shift : .plain
            if event.clickCount == 2, click == .plain { return mouse.onDoubleClick() }
            pressed = mouse.geometry.point(event)
            mouse.onPress(click)
        }

        override func mouseDragged(with event: NSEvent) {
            guard let mouse, let from = pressed, let onDrag = mouse.onDrag else { return }
            let to = mouse.geometry.point(event)
            guard hypot(to.x - from.x, to.y - from.y) > 4 else { return }
            pressed = nil
            onDrag(from, event)
        }

        override func mouseUp(with event: NSEvent) {
            guard pressed != nil else { return }
            pressed = nil
            if event.modifierFlags.isDisjoint(with: [.command, .shift]) { mouse?.onRelease(event.modifierFlags) }
        }
    }

    func makeNSView(context: Context) -> MouseView {
        let view = MouseView()
        view.mouse = self
        if let part { geometry.register(part, view) }
        return view
    }

    func updateNSView(_ view: MouseView, context: Context) {
        view.mouse = self
        if let part { geometry.register(part, view) }
    }

    static func dismantleNSView(_ view: MouseView, coordinator: ()) {
        guard let mouse = view.mouse, let part = mouse.part else { return }
        MainActor.assumeIsolated { mouse.geometry.unregister(part, view) }
    }
}

/// The card or column in hand: only what follows the pointer. Apart from
/// `BoardDrag` so that a moving pointer redraws the thing it carries and
/// nothing else.
@MainActor
final class BoardGhost: ObservableObject {
    @Published var origin: CGPoint = .zero
    @Published var landing = false
    /// How far the column in hand is from its slot.
    @Published var columnOffset: CGFloat = 0
}

/// A drag of cards between columns, or of a column among the others.
///
/// It begins on a card's own view and is then followed by an event monitor,
/// so it goes on whatever the page does with that view; a release, Esc, or
/// the app losing its place in front each end it.
@MainActor
final class BoardDrag: ObservableObject {
    struct Target: Equatable {
        var column: String
        /// The card it would sit above; nil: at the end.
        var before: BoardCardID?
    }

    struct Cards: Equatable {
        var ids: [BoardCardID]
        /// The card under the pointer.
        var lead: BoardCard
        /// What it says under its title, as in its column: without these it
        /// is shorter in hand than the space it leaves and lands in.
        var lastMessage: String?
        var branch: String?
        var size: CGSize
    }

    struct ColumnInHand: Equatable {
        var id: String
        /// The columns in the order they would be left in.
        var order: [String]
    }

    @Published private(set) var cards: Cards?
    @Published private(set) var target: Target?
    @Published private(set) var column: ColumnInHand?
    let ghost = BoardGhost()

    private unowned let board: BoardModel
    private var geometry: BoardGeometry { board.geometry }
    private var grip = CGPoint.zero
    private var pointer = CGPoint.zero
    private var monitor: Any?
    private var resign: NSObjectProtocol?
    private var scroller: Timer?
    private var undoManager: UndoManager?
    private var columnStart: CGFloat = 0
    /// Each column's place for a given order, from the page's layout.
    var columnFrames: ([String]) -> [String: CGRect] = { _ in [:] }

    init(board: BoardModel) { self.board = board }

    var active: Bool { cards != nil || column != nil }

    // MARK: Cards

    func begin(_ id: BoardCardID, from: CGPoint, event: NSEvent, undoManager: UndoManager?) {
        guard !active, let frame = geometry.frame(.card(id)), let lead = board.snapshot.card(id) else { return }
        if !board.selection.contains(id) { board.select(id) }
        board.held = true
        board.peek = nil
        grip = CGPoint(x: from.x - frame.minX, y: from.y - frame.minY)
        ghost.landing = false
        ghost.origin = frame.origin
        self.undoManager = undoManager
        let said = board.lastMessages[id], shows = board.snapshot.column(of: id)?.showsLastMessages ?? false
        cards = Cards(ids: board.targets(of: id), lead: lead, lastMessage: shows ? said?.reply : nil, branch: said?.branch, size: frame.size)
        follow()
        moved(geometry.point(event))
    }

    private func moved(_ point: CGPoint) {
        pointer = point
        if column != nil { return movedColumn() }
        guard let cards, !ghost.landing else { return }
        ghost.origin = CGPoint(x: point.x - grip.x, y: point.y - grip.y)
        let next = cardTarget(cards)
        if next != target { withAnimation(Self.settle) { target = next } }
    }

    static let settle = Animation.easeOut(duration: 0.18)

    private func cardTarget(_ cards: Cards) -> Target? {
        let columns = board.snapshot.columns
        guard let over = columns.first(where: { column in
            !column.collapsed && geometry.frame(.column(column.id)).map { pointer.x >= $0.minX - 5 && pointer.x <= $0.maxX + 5 && pointer.y >= $0.minY - 20 } ?? false
        }) else { return target }   // between two columns: where it was
        let middle = ghost.origin.y + cards.size.height / 2
        // Grouped by project, a card can only sit among its own project's.
        let candidates = Self.candidates(in: over, for: cards, grouped: board.snapshot.grouped)
        var lastMountedIndex: Int?
        for (index, id) in candidates.enumerated() {
            guard let frame = geometry.frame(.card(id)) else { continue }
            if middle < frame.midY { return Target(column: over.id, before: id) }
            lastMountedIndex = index
        }
        if let lastMountedIndex {
            // LazyVStack only mounts cards near the viewport: past the last
            // mounted card, target the next unmounted card rather than jumping
            // straight to the bottom of a long column.
            let next = lastMountedIndex + 1
            return Target(column: over.id, before: next < candidates.count ? candidates[next] : nil)
        }
        // Grouped mode when the project's cards have scrolled off-screen:
        // compare the dragged project's order against mounted projects so
        // scrolling above a project targets its start and below targets its end.
        if board.snapshot.grouped, !candidates.isEmpty {
            if let projectFrame = geometry.frame(.project(cards.lead.project)) {
                return Target(column: over.id, before: middle < projectFrame.midY ? candidates.first : nil)
            }
            let projects: [ProjectKey?] = board.snapshot.projects.map(Optional.some) + [nil]
            if let leadIndex = projects.firstIndex(of: cards.lead.project) {
                let mountedIndices = projects.enumerated().compactMap { index, project in
                    geometry.frame(.project(project)) != nil ? index : nil
                }
                if let lastMounted = mountedIndices.last, leadIndex > lastMounted {
                    return Target(column: over.id, before: candidates.first)
                }
                if let firstMounted = mountedIndices.first, leadIndex < firstMounted {
                    return Target(column: over.id, before: nil)
                }
            }
        }
        return Target(column: over.id, before: nil)
    }

    static func candidates(in column: BoardSnapshot.Column, for cards: Cards, grouped: Bool) -> [BoardCardID] {
        column.shown.filter { !cards.ids.contains($0.id) && (!grouped || $0.project == cards.lead.project) }.map(\.id)
    }

    private func drop() {
        if let column { return dropColumn(column) }
        guard let cards, !ghost.landing else { return }
        guard let target else { return end() }
        // Into its place first, then the change: the card never blinks out.
        let place = geometry.frame(.gap)
        let undoManager = self.undoManager
        stopFollowing()
        withAnimation(.easeOut(duration: 0.16)) {
            ghost.landing = true
            if let place { ghost.origin = place.origin }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.17) { [weak self] in
            guard let self, self.cards == cards else { return }
            self.end()
            self.board.move(cards.ids, to: target.column,
                            at: target.before.map(BoardState.Slot.before) ?? .bottom,
                            undoManager: undoManager)
        }
    }

    // MARK: A column

    func beginColumn(_ id: String, from: CGPoint, event: NSEvent, undoManager: UndoManager?) {
        let order = board.snapshot.columns.filter { !$0.collapsed }.map(\.id)
        guard !active, order.count > 1, let frame = columnFrames(order)[id] else { return }
        board.held = true
        self.undoManager = undoManager
        // In the scrolled content's coordinates: the columns may be scrolled
        // sideways under the pointer.
        columnStart = contentX(from.x) - frame.minX
        ghost.columnOffset = 0
        column = ColumnInHand(id: id, order: order)
        follow()
        moved(geometry.point(event))
    }

    private func contentX(_ x: CGFloat) -> CGFloat { x - (geometry.frame(.columns)?.minX ?? 0) }

    private func movedColumn() {
        guard var hand = column, let width = columnFrames(hand.order)[hand.id]?.width else { return }
        let left = contentX(pointer.x) - columnStart
        // One place at a time, each once its edge passes a neighbour's middle.
        while let at = hand.order.firstIndex(of: hand.id) {
            let frames = columnFrames(hand.order)
            if at + 1 < hand.order.count, let next = frames[hand.order[at + 1]], left + width > next.midX, left > (frames[hand.id]?.minX ?? 0) {
                hand.order.swapAt(at, at + 1)
            } else if at > 0, let previous = frames[hand.order[at - 1]], left < previous.midX, left < (frames[hand.id]?.minX ?? 0) {
                hand.order.swapAt(at, at - 1)
            } else { break }
        }
        if hand != column { withAnimation(Self.settle) { column = hand } }
        ghost.columnOffset = left - (columnFrames(hand.order)[hand.id]?.minX ?? left)
    }

    private func dropColumn(_ hand: ColumnInHand) {
        let undoManager = self.undoManager
        stopFollowing()
        withAnimation(Self.settle) { ghost.columnOffset = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self, self.column == hand else { return }
            self.board.moveColumn(hand.id, to: Self.index(of: hand, among: self.board.snapshot.columns.map(\.id)), undoManager: undoManager)
            self.end()
        }
    }

    /// Its place among all the columns, the hidden ones too: right after the
    /// one it was put after.
    nonisolated static func index(of hand: ColumnInHand, among all: [String]) -> Int {
        let others = all.filter { $0 != hand.id }
        guard let at = hand.order.firstIndex(of: hand.id) else { return all.firstIndex(of: hand.id) ?? 0 }
        if at > 0, let previous = others.firstIndex(of: hand.order[at - 1]) { return previous + 1 }
        return at + 1 < hand.order.count ? others.firstIndex(of: hand.order[at + 1]) ?? 0 : 0
    }

    // MARK: Following the pointer

    private func follow() {
        stopFollowing()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDragged, .leftMouseUp]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.active else { return event }
                self.moved(self.geometry.point(event))
                if event.type == .leftMouseUp { self.drop() }
                return nil
            }
        }
        resign = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.cancel() }
        }
        let timer = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.scrollAtEdges() }
        }
        RunLoop.main.add(timer, forMode: .common)
        scroller = timer
    }

    private func stopFollowing() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let resign { NotificationCenter.default.removeObserver(resign) }
        scroller?.invalidate()
        monitor = nil; resign = nil; scroller = nil
    }

    /// Near the edge of a list, or of the page, it scrolls on under the card.
    private func scrollAtEdges() {
        var scrolled = false
        if let scroll = geometry.scrollView(.columns), let root = geometry.root {
            let frame = scroll.convert(scroll.bounds, to: root)
            let step: CGFloat = pointer.x < frame.minX + 36 ? -9 : pointer.x > frame.maxX - 36 ? 9 : 0
            scrolled = Self.scroll(scroll, by: CGSize(width: step, height: 0)) || scrolled
        }
        if cards != nil, let target, let scroll = geometry.scrollView(board.snapshot.grouped ? .projects : .list(target.column)), let root = geometry.root {
            let frame = scroll.convert(scroll.bounds, to: root)
            let over = pointer.y < frame.minY + 44 ? pointer.y - (frame.minY + 44)
                : pointer.y > frame.maxY - 44 ? pointer.y - (frame.maxY - 44) : 0
            scrolled = Self.scroll(scroll, by: CGSize(width: 0, height: max(-14, min(14, over / 4)))) || scrolled
        }
        if scrolled { moved(pointer) }
    }

    private static func scroll(_ scroll: NSScrollView, by step: CGSize) -> Bool {
        guard step != .zero, let document = scroll.documentView else { return false }
        let clip = scroll.contentView
        var origin = clip.bounds.origin
        origin.x = max(0, min(max(0, document.frame.width - clip.bounds.width), origin.x + step.width))
        origin.y = max(0, min(max(0, document.frame.height - clip.bounds.height), origin.y + step.height))
        guard origin != clip.bounds.origin else { return false }
        clip.scroll(to: origin)
        scroll.reflectScrolledClipView(clip)
        return true
    }

    /// Esc, or the app going to the back: everything as it was. False when
    /// nothing was in hand.
    @discardableResult
    func cancel() -> Bool {
        guard active else { return false }
        withAnimation(Self.settle) { end() }
        return true
    }

    private func end() {
        stopFollowing()
        cards = nil; target = nil; column = nil
        ghost.columnOffset = 0; ghost.landing = false
        undoManager = nil
        board.held = false
    }
}
