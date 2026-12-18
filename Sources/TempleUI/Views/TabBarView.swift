import SwiftUI
import UniformTypeIdentifiers
import TempleCore

/// The strip's pinned left cluster: the project switcher and its divider.
/// Hosted OUTSIDE the scrolled region (TitlebarTabStrip.swift), so the project
/// control never scrolls away with the chips.
struct TabStripPinnedCluster: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        // The strip shows one project at a time; this names the project the
        // chips belong to, and switches between the projects you have work
        // open in (⌘P; ⌥⌘[ / ⌥⌘] step through them).
        if !model.openSessions.visibleTabs.isEmpty,
           !model.openSessions.openProjectKeys.isEmpty {
            HStack(spacing: 3) {
                ProjectSwitcher()
                Divider().frame(height: 16).opacity(0.5)
            }
        }
    }
}

/// Cue in its own slot at one end of the chips clip: more tabs are hidden
/// past this side. Subtle at rest, highlighted on hover, and clicking steps
/// the strip one tab toward that side (the AppKit container shows/hides the
/// slot from the scroll state and owns the stepping).
struct StripOverflowCue: View {
    let edge: Edge
    let step: () -> Void

    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    var body: some View {
        Button(action: step) {
            Image(systemName: edge == .leading ? "chevron.left" : "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                .frame(width: 16, height: 16)
                .background(.regularMaterial, in: Circle())
                .background(Color.primary.opacity(hovering ? 0.1 : 0), in: Circle())
                .overlay(Circle().strokeBorder(
                    Color.primary.opacity(hovering ? 0.25 : 0.06), lineWidth: 1))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { rawHovering = $0 }
        .help(edge == .leading ? "Previous tab into view" : "Next tab into view")
    }
}

/// Holds an NSEvent monitor for a view's lifetime (a class, so remove()
/// works from nonmutating SwiftUI callbacks).
@MainActor
private final class MonitorBox {
    var monitor: Any?
    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Chip frames in the chips row's coordinate space, for scroll-into-view.
private struct ChipFramesKey: PreferenceKey {
    static var defaultValue: [SessionTab.ID: CGRect] { [:] }
    static func reduce(value: inout [SessionTab.ID: CGRect],
                       nextValue: () -> [SessionTab.ID: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// The strip's pinned right cluster: the `+` new-session menu. Hosted OUTSIDE
/// the scrolled region (TitlebarTabStrip.swift), so `+` sits at the window's
/// right corner and stays reachable no matter how far the chips scroll.
struct TabStripTrailingCluster: View {
    @EnvironmentObject var model: AppModel

    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }

    /// The + at the size of the sidebar's toolbar icons. A menu's label
    /// draws a symbol at the control's own size, whatever `.font` or
    /// `.imageScale` say (measured: 10.5 pt every time, against the
    /// magnifier's 16), so the size is built into the image.
    /// `plus` is two strokes and reads small at a shared font size; this
    /// point size draws it as tall as the sidebar icons.
    static let plusImage: NSImage = {
        let image = NSImage(systemSymbolName: "plus", accessibilityDescription: "New session")?
            .withSymbolConfiguration(.init(pointSize: plusPointSize, weight: .regular)) ?? NSImage()
        image.isTemplate = true
        return image
    }()
    static let plusPointSize: CGFloat = 19
    /// The hover circle, the sidebar toolbar buttons' size.
    static let hoverDiameter: CGFloat = 30

    /// Whether a point in the button's own square is over its circle.
    static func isOverCircle(_ point: CGPoint) -> Bool {
        let radius = hoverDiameter / 2
        return hypot(point.x - radius, point.y - radius) <= radius
    }

    var body: some View {
        // Needs somewhere to start: the strip also shows for a lone Settings tab,
        // which belongs to no project, and a `+` whose every row is a dead row is
        // worse than no `+`.
        if !model.openSessions.visibleTabs.isEmpty,
           let projectKey = model.openSessions.activeProjectKey {
            // The circle is the button: an AppKit button inside the 30 pt
            // hover ring (with circular hit-testing) popping a native NSMenu
            // so agent marks always render on macOS 26/27.
            NewSessionMenuButton(
                model: model,
                project: projectKey,
                image: Self.plusImage,
                tint: .labelColor,
                circularHitTest: true,
                trailingAligned: true,
                accessibilityTitle: "New session in this project",
                onMenuClosed: { point, bounds in
                    guard let point else { rawHovering = false; return }
                    let radius = Self.hoverDiameter / 2
                    rawHovering = hypot(point.x - bounds.midX, point.y - bounds.midY) <= radius
                }
            )
            .frame(width: Self.hoverDiameter, height: Self.hoverDiameter)
            .background(Color.primary.opacity(hovering ? 0.08 : 0), in: Circle())
            // Lit only over the circle, the shape that takes the click: an
            // `onHover` lit it over the whole square, corners included.
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): rawHovering = Self.isOverCircle(point)
                case .ended: rawHovering = false
                }
            }
            .help("New session in this project (⌘T)")
        }
    }
}

/// The scrolled part of the tab strip (Item A): the active project's open
/// terminals, plus the project-agnostic Settings tab.
/// Content-sized — the hosting TabStripContainerView clips it and owns the
/// scroll offset. Chips are drag-reorderable. Activating a tab reports its
/// frame back to the container so off-screen chips are scrolled into view.
struct TabStripChipsRow: View {
    @EnvironmentObject var model: AppModel
    /// Asks the AppKit container to scroll this rect (row coords) into view.
    let reveal: (CGRect) -> Void
    /// Hands the container every chip frame (row coords, left-to-right) so
    /// the overflow cues can step exactly one tab per click — tagged with the
    /// project the row was rendered for, so a per-project scroll restore can
    /// tell the incoming project's geometry from a late report of the old.
    let framesChanged: ([CGRect], _ project: ProjectKey?) -> Void

    @State private var dragging: SessionTab.ID?
    private let dragWatchdog = MonitorBox()
    /// Cursor-to-chip-leading-edge distance at grab time: the chip's virtual
    /// frame is reconstructed from the live cursor for the whole gesture.
    @State private var dragGrabOffset: CGFloat = 0
    /// The dragged chip's virtual leading edge (row coords) — where the hand
    /// is holding it, independent of which slot the model currently gives it.
    @State private var dragVirtualMinX: CGFloat?
    /// The dragged chip's width, cached at grab: the live frames dict is
    /// never trusted for the dragged chip itself mid-flight.
    @State private var dragChipWidth: CGFloat = 0
    /// The dragged chip's slot origin, tracked ARITHMETICALLY across swaps
    /// (new slot = old ± neighbor width ± gap). Reading it back from the
    /// measured frames lags a preference tick behind layout and the chip
    /// visibly shook around the cursor at every swap.
    @State private var dragSlotMinX: CGFloat = 0
    /// Inter-chip gap, captured at grab (chips abut cleanly with overlay ticks).
    @State private var dragGap: CGFloat = 0
    /// Horizontal strip padding giving the first and last active tabs room for
    /// their 6 pt outward-flaring bottom feet without clipping at the edges.
    static let horizontalPadding: CGFloat = 6

    @State private var frames: [SessionTab.ID: CGRect] = [:]
    @State private var pendingReveal: SessionTab.ID?

    var body: some View {
        // A content-sized HStack (no Spacer / no greedy ScrollView). The
        // Settings chip renders inline in the row like any other chip (at
        // its user-controlled offset), so it drag-reorders alongside sessions.
        // One snapshot feeds BOTH the ForEach and the tick lookups below:
        // re-reading visibleTabs inside the loop indexes a possibly newer
        // array with this iteration's index — out of bounds the moment a
        // close or reorder lands mid-reconciliation.
        let visible = model.openSessions.visibleTabs
        let activeID = model.openSessions.activeTabID
        // Captured with `visible`: the frames this body produces belong to
        // THIS project, whatever the model says by the time the report fires.
        let project = model.openSessions.activeProjectKey
        // Chips abut with zero gap (browser-style): the 1 pt boundary tick is
        // drawn as an overlay on the seam so adjacent coloured inactive chips
        // never expose a 1 pt trough slit above/below the tick. The 6 pt
        // horizontal padding gives the first and last active tab's outward
        // concave bottom feet room inside `scrollClip` without clipping.
        HStack(spacing: 0) {
            ForEach(Array(visible.enumerated()),
                    id: \.element.id) { index, tab in
                let showLeadingTick = index > 0
                    && tab.id != activeID
                    && visible[index - 1].id != activeID
                // The chip itself travels with the cursor (Chrome-style
                // mouse tracking, not system drag-and-drop: the ghost
                // preview + spring-back of NSItemProvider drags read as
                // "nothing happened"). A slight lift + shadow says it's in
                // hand; neighbors shuffle out of the way live. The background
                // GeometryReader sits OUTSIDE the offset chain, so it reports
                // the chip's layout SLOT, not its dragged position.
                TabChip(tab: tab, dragged: dragging == tab.id)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 0.5)
                            .fill(Color.primary.opacity(0.15))
                            .frame(width: 1, height: 16)
                            .opacity(showLeadingTick ? 1 : 0)
                    }
                    .offset(x: dragOffset(for: tab.id))
                    // No scaleEffect lift: rasterize-and-scale blurs the
                    // title. The shadow and opaque skin carry "in hand".
                    .shadow(color: .black.opacity(dragging == tab.id ? 0.25 : 0),
                            radius: 6, y: 2)
                    .gesture(chipDragGesture(for: tab.id))
                    .background(GeometryReader { geo in
                        Color.clear.preference(key: ChipFramesKey.self,
                                               value: [tab.id: geo.frame(in: .named("temple.chipsRow"))])
                    })
                    // Active tab sits above inactive neighbours so its outward
                    // concave bottom flares tuck cleanly over adjacent chips;
                    // a dragged chip sits above everything.
                    .zIndex(dragging == tab.id ? 2 : tab.id == activeID ? 1 : 0)
                    // Neighbors GLIDE aside to open the drop gap (the natural
                    // make-room feel) — but ONLY while a drag is in hand. The
                    // ids array also changes when tabs open/close, and an
                    // unscoped animation turned those instant reflows (gutter
                    // reservation, reveal scroll) into a visible wiggle. The
                    // dragged chip stays exempt: its slot hop must be instant
                    // or the offset glue chases an animating base.
                    .animation(dragging != nil && dragging != tab.id
                               ? .easeInOut(duration: 0.18) : nil,
                               value: visible.map(\.id))
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .coordinateSpace(name: "temple.chipsRow")
        .onPreferenceChange(ChipFramesKey.self) { new in
            frames = new
            framesChanged(new.values.sorted { $0.minX < $1.minX }, project)
            flushReveal()
        }
        .onChange(of: model.openSessions.activeTabID) { _, id in
            pendingReveal = id
            flushReveal()
        }
        .onAppear {
            pendingReveal = model.openSessions.activeTabID
            flushReveal()
            // Cancellation safety net: a DragGesture that gets CANCELLED
            // (window deactivates, Mission Control, system interruption)
            // never fires onEnded — the chip then freezes mid-drag in its
            // opaque in-hand skin at a stale offset, half-clipped under the
            // pinned cluster, until the next interaction re-enters the
            // gesture. Every physical drag ends with a mouse-up in this app
            // or the app losing key, so both check that onEnded really ran
            // and settle the chip if it didn't. (Seen in the wild.)
            dragWatchdog.monitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseUp]) { event in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    settleLeakedDrag()
                }
                return event
            }
        }
        .onDisappear { dragWatchdog.remove() }
        .onReceive(NotificationCenter.default.publisher(
            for: NSApplication.didResignActiveNotification)) { _ in
            settleLeakedDrag()
        }
    }

    /// Clears a drag whose gesture died without onEnded. A live drag can't
    /// coexist with either trigger (mouse-up already fired onEnded by the
    /// time the delayed check runs; a deactivated app has no drag).
    private func settleLeakedDrag() {
        guard dragging != nil else { return }
        TempleUILog.drag.warning("settling leaked drag state")
        withAnimation(.easeOut(duration: 0.14)) {
            dragging = nil
            dragVirtualMinX = nil
        }
    }

    /// The dragged chip is glued to the hand: its visual position is the
    /// virtual frame, wherever its slot currently is. Everyone else stays put.
    private func dragOffset(for id: SessionTab.ID) -> CGFloat {
        guard dragging == id, let virtualMinX = dragVirtualMinX else { return 0 }
        return virtualMinX - dragSlotMinX
    }

    private func chipDragGesture(for id: SessionTab.ID) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("temple.chipsRow"))
            .onChanged { value in
                if dragging != id {
                    guard let frame = frames[id] else { return }
                    dragging = id
                    dragGrabOffset = value.startLocation.x - frame.minX
                    dragChipWidth = frame.width
                    dragSlotMinX = frame.minX
                    // Real inter-chip gap from a live neighbor (falls back to
                    // the nominal spacing+separator when the row has one chip).
                    let row = model.openSessions.visibleTabs
                    if let at = row.firstIndex(where: { $0.id == id }) {
                        if at + 1 < row.count, let rf = frames[row[at + 1].id] {
                            dragGap = rf.minX - frame.maxX
                        } else if at > 0, let lf = frames[row[at - 1].id] {
                            dragGap = frame.minX - lf.maxX
                        }
                    }
                    TempleUILog.drag.debug("drag begin grab=\(Int(dragGrabOffset)) width=\(Int(dragChipWidth)) gap=\(Int(dragGap))")
                }
                let virtualMinX = value.location.x - dragGrabOffset
                dragVirtualMinX = virtualMinX
                // Pushing against the clip edge creeps the strip so long
                // moves work in one gesture; no-op while already visible.
                reveal(CGRect(x: value.location.x - 60, y: 0, width: 120, height: 1))
                // The swap decision needs exactly three chips: the one in
                // hand (cached at grab) and its CURRENT neighbors, looked up
                // by id. No whole-row snapshot agreement is required — the
                // sorted-frames guard this replaces wedged after the first
                // swap and blocked every further move in both directions.
                let row = model.openSessions.visibleTabs
                guard let from = row.firstIndex(where: { $0.id == id }) else { return }
                let rightFrame = from + 1 < row.count ? frames[row[from + 1].id] : nil
                let leftFrame = from > 0 ? frames[row[from - 1].id] : nil
                let step = TabReorderMath.step(
                    chipMin: virtualMinX, chipMax: virtualMinX + dragChipWidth,
                    leftNeighborMidX: leftFrame?.midX, rightNeighborMidX: rightFrame?.midX)
                if step != 0 {
                    let to = step > 0 ? from + 2 : from - 1
                    // The slot origin moves by the passed neighbor's width
                    // plus one gap — arithmetic, so the glue math never waits
                    // on a layout measurement.
                    if step > 0, let rightFrame {
                        dragSlotMinX += rightFrame.width + dragGap
                    } else if step < 0, let leftFrame {
                        dragSlotMinX -= leftFrame.width + dragGap
                    }
                    TempleUILog.drag.debug("drag: MOVE from=\(from) to=\(to)")
                    // No transaction animation: the per-chip .animation(value:)
                    // modifiers animate the neighbors; the dragged chip's own
                    // slot hop must land instantly (see dragOffset).
                    model.openSessions.moveTab(fromOffsets: IndexSet(integer: from),
                                               toOffset: to)
                }
            }
            .onEnded { _ in
                TempleUILog.drag.debug("drag end")
                // The chip settles crisply from the hand into its slot.
                withAnimation(.easeOut(duration: 0.14)) {
                    dragging = nil
                    dragVirtualMinX = nil
                }
            }
    }

    /// Reveal waits until the activated chip has a reported frame — a brand-new
    /// tab's chip only gets one after the next layout pass.
    private func flushReveal() {
        guard let id = pendingReveal, let rect = frames[id], rect.width > 0 else { return }
        pendingReveal = nil
        reveal(rect)
    }

}

/// The project the tab strip is currently showing, and a picker for the other
/// projects you have sessions open in. Picking one returns you to the session you
/// were last on there.
///
/// A popover rather than an NSMenu: a menu row is one string, which forces the
/// session count to collide with the project name and leaves no room for the
/// containing folder — and without that folder, worktrees of one repo all read as
/// the same project.
private struct ProjectSwitcher: View {
    @EnvironmentObject var model: AppModel
    @State private var presented = false
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }
    @State private var openHovering = false

    private var active: ProjectKey? { model.openSessions.activeProjectKey }

    /// The widest a remote project's two lines get, a tab's width or
    /// so: past it each line truncates from the middle on its own.
    static let remoteLabelWidth: CGFloat = 170

    var body: some View {
        // A project on another machine takes two lines, the name over its
        // host: on one line a long name and host ran the control past a
        // tab's width ("mentes-ai @mac-mini-personal"). The folder grows
        // to stand beside both lines. A project on this Mac is unchanged.
        let remote = active.map { !$0.host.isLocal } ?? false
        Button { presented.toggle() } label: {
            HStack(spacing: remote ? 7 : 5) {
                Image(systemName: "folder")
                    .font(.system(size: remote ? 15 : 11))
                    .foregroundStyle(.secondary)
                if let active, remote {
                    ProjectNameLabel(key: active, font: .system(size: 12.5, weight: .medium),
                                     hostFont: .system(size: 10), axis: .vertical, alignment: .leading)
                        .frame(maxWidth: Self.remoteLabelWidth, alignment: .leading)
                } else if let active {
                    ProjectNameLabel(key: active, font: .system(size: 12, weight: .medium))
                } else {
                    Text("Projects")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            // Full height, like the chips: the hover fill claims the band.
            .frame(maxHeight: .infinity)
            .background(Color.primary.opacity(hovering || presented ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Horizontal only: full .fixedSize() would also collapse the height
        // back to the text's ideal, defeating the full-band hover/click area.
        .fixedSize(horizontal: true, vertical: false)
        .onHover { rawHovering = $0 }
        .help("Switch project (⌘P)")
        .popover(isPresented: $presented, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(model.openSessions.openProjectKeys, id: \.self) { path in
                    ProjectSwitcherRow(path: path, isCurrent: path == active) {
                        model.openSessions.activateProject(path)
                        presented = false
                    }
                }
                Divider().padding(.vertical, 4)
                // Adding a PROJECT, not a session — hence the folder, not the bare
                // `+` that starts a session in a project you already have.
                Button {
                    presented = false
                    model.openProjectFolder()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text("Open project…")
                            .font(.system(size: 13))
                        Spacer(minLength: 8)
                        Text("⌘O")
                            .font(.system(size: 11))
                            .foregroundStyle(Palette.quietText)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(openHovering ? Palette.hoverFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { openHovering = $0 }

                Divider().padding(.vertical, 4)

                Text("⌘P to switch projects")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.quietText)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 2)
            }
            .padding(6)
            .frame(width: 268)
            .popoverTheme()
            // The popover holds the window's first responder while it is up, and
            // AppKit does not hand it back on dismissal — so focusing the new
            // project's terminal has to wait until the popover is actually gone,
            // or you land in a session that ignores your typing (same trap as ⌘K).
            .onDisappear {
                DispatchQueue.main.async { model.openSessions.focusActiveTerminal() }
            }
        }
    }
}

/// One project in the switcher: name over its containing folder, the number of
/// sessions open there, and a dot if any of them is running or wants you.
private struct ProjectSwitcherRow: View {
    @EnvironmentObject var model: AppModel
    let path: ProjectKey
    let isCurrent: Bool
    let select: () -> Void

    @State private var hovering = false

    /// Tabs open in this project — the switcher only ever lists projects with some.
    private var tabs: [SessionTab] {
        model.openSessions.tabs.filter { $0.kind == .session && $0.projectKey == path }
    }

    /// The folder the project sits in — what tells two worktrees of one repo apart.
    private var parent: String {
        let tilde = (path.path as NSString).abbreviatingWithTildeInPath
        let folder = (tilde as NSString).deletingLastPathComponent
        return folder.isEmpty ? tilde : folder
    }

    var body: some View {
        Button(action: select) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
                    .opacity(isCurrent ? 1 : 0)
                    .frame(width: 10)

                VStack(alignment: .leading, spacing: 1) {
                    ProjectNameLabel(key: path, font: .system(size: 13, weight: isCurrent ? .medium : .regular),
                                     hostFont: .system(size: 11))
                    Text(parent)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .truncationMode(.head)
                }

                Spacer(minLength: 8)

                // The loudest state among them, kept live (`ProjectActivityDot`).
                ProjectActivityDot(tabs: tabs, size: 5)
                Text("\(tabs.count)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.primary.opacity(0.07), in: Capsule())
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(hovering ? Palette.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// One tab chip: agent dot + title + activity dot + hover ✕. Active highlighted.
private struct TabChip: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var tab: SessionTab
    /// True while this chip rides the drag gesture (set by the row).
    var dragged = false
    @State private var rawHovering = false
    @State private var rawCloseHovering = false
    @Environment(\.overlayActive) private var overlayActive
    private var hovering: Bool { rawHovering && !overlayActive }
    private var closeHovering: Bool { rawCloseHovering && !overlayActive }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var editing = false
    @State private var draft = ""
    /// What the rename field opened with: only a draft that differs is saved,
    /// whatever the agent retitles the tab to meanwhile.
    @State private var draftSeed = ""
    @FocusState private var editFocused: Bool

    /// Every session chip is exactly this wide (browser-style). The title is
    /// live — Claude rewrites it continuously while working — so any width
    /// that derives from the text turns title updates into row-wide layout
    /// shifts. Sized so ~20 characters of title survive after the badge and
    /// close button take their share.
    static let sessionWidth: CGFloat = 181

    private var isActive: Bool { model.openSessions.activeTabID == tab.id }
    private var colorMark: TabColorMark? {
        tab.sessionKey
            .flatMap { model.overlay.color(for: $0) }
            .flatMap(TabColorMark.init(rawValue:))
    }

    var body: some View {
        HStack(spacing: 5) {
            if let symbol = tab.kind.utilitySymbol {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(isActive ? AnyShapeStyle(.primary)
                                              : AnyShapeStyle(.secondary))
            } else {
                // Quieter when the tab is at rest: a row of tabs repeats this
                // mark once per chip, and at full strength the repetition is
                // louder than the titles it sits beside.
                // Activity rides the badge as a corner dot (an overlay, so no
                // state can resize the chip — any width change moves every
                // chip to the right of it). Being open is what a chip already
                // means, so idle paints nothing; an exited agent greys its mark.
                // While the agent reports working, the mark moves instead
                // of carrying the running dot: the motion says it (ADR-056).
                let moving = WorkingMark.moves(working: tab.agentReportsWorking, reduceMotion: reduceMotion)
                WorkingMark(agent: tab.agent, size: 12, working: tab.agentReportsWorking)
                    .opacity(isActive || hovering ? 1 : 0.75)
                    .grayscale(tab.activity.isExited ? 1 : 0)
                    .overlay(alignment: .bottomTrailing) {
                        ActivityDot(state: tab.activity, size: 5)
                            .opacity(tab.activity == .idle || moving ? 0 : 1)
                            .offset(x: 2, y: 2)
                    }
            }
            // Title and ✕ are one unit, set tighter than the row: a truncated
            // title already ends short of its frame by up to a glyph (the
            // ellipsis lands on a character boundary), so the row's spacing
            // on top of that read as a hole before the ✕. 1pt: the 18pt hover
            // ring reaches 1pt into the title frame, which the slack covers
            // in all but the zero-slack case. Settings keeps the row spacing —
            // its title never truncates, so nothing pads it.
            HStack(spacing: tab.isUtility ? 5 : 1) {
                if tab.isUtility {
                    // Fixed natural width — "Settings" must never truncate or
                    // stretch with its neighbors. And CONSTANT weight: this chip
                    // is its text's size, so the active medium weight the session
                    // chips get would widen the row ~2pt on activation — the very
                    // state-dependent width 5134ecb removed. Ink, fill, and seat
                    // carry its active state instead.
                    Text(displayTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(isActive ? AnyShapeStyle(.primary)
                                                  : AnyShapeStyle(.secondary))
                        .fixedSize()
                } else {
                    // Active reads first: weight + full-strength ink against the
                    // secondary ink of resting tabs. The fill alone was the only
                    // difference, and a flat gray slab is a weak signal.
                    if editing {
                        TextField("", text: $draft)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                            .focused($editFocused)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onSubmit(commitRename)
                            .onExitCommand(perform: cancelRename)
                            .onChange(of: editFocused) { _, focused in
                                if !focused { commitRename() }
                            }
                    } else {
                        Text(displayTitle)
                            // In hand keeps its resting weight (a jump to .semibold
                            // reads as blur mid-motion) but takes primary ink —
                            // secondary gray over the lifted skin made the title
                            // recede exactly when it matters.
                            .font(.system(size: 12, weight: isActive ? .semibold : .regular))
                            .foregroundStyle(isActive || dragged ? AnyShapeStyle(.primary)
                                                                 : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if !editing {
                    closeButton
                        .opacity(hovering || isActive ? 1 : 0)
                }
            }
        }
        // Trailing side is tighter: the ✕'s 14pt hit box already carries 3pt
        // of air around its glyph, so the chip edge needs less of its own —
        // but the 18pt hover ring reaches 2pt past that box, and it wants
        // clear air before the chip's border (5pt here).
        .padding(.leading, 10)
        .padding(.trailing, 8)
        // Constant width for session chips: inside a fixed box a title change
        // repaints text but can never move the strip. Settings keeps its
        // natural size — its title is a constant.
        .frame(width: tab.isUtility ? nil : Self.sessionWidth)
        // Full-height: the container stretches the chips row to the band (the
        // band's height is fixed by the sidebar header), so the chip claims
        // all of it instead of floating in dead air.
        .frame(maxHeight: .infinity)
        .background { chipBackground }
        .contentShape(Rectangle())
        .onHover { rawHovering = $0 }
        // Activate on the FIRST click, not after a double-click timeout: two
        // stacked onTapGestures make SwiftUI hold the single tap back while
        // it waits to rule out a double, and tab switching visibly lags the
        // keyboard shortcuts. Simultaneous recognition fires the single tap
        // immediately; a second click then also lands rename — activating
        // the tab you are about to rename is correct anyway.
        .onTapGesture { model.openSessions.activate(tabID: tab.id) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { beginRename() })
        .contextMenu { chipContextMenu }
    }

    private var displayTitle: String { model.tabDisplayTitle(tab) }

    private func beginRename() {
        guard tab.kind == .session, !editing, tab.sessionID != nil else { return }
        draft = displayTitle
        draftSeed = draft
        editing = true
        FieldFocus.claim { editFocused = true }
    }

    private func commitRename() {
        guard editing, let key = tab.sessionKey else { return }
        // Only a changed draft is a rename (see SessionRow's Save).
        if draft != draftSeed { model.renameSession(key, to: draft) }
        editing = false
        model.openSessions.focusActiveTerminal()
    }

    private func cancelRename() {
        guard editing else { return }
        editing = false
        model.openSessions.focusActiveTerminal()
    }

    private var closeButton: some View {
        Button(action: { model.openSessions.requestClose(tabID: tab.id) }) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                // Same ink as the title beside it: a resting tab's ✕ must not
                // outshine the tab's own name.
                .foregroundStyle(isActive ? AnyShapeStyle(.primary)
                                          : AnyShapeStyle(.secondary))
                // 14pt hit box; the ring lights only under the pointer itself,
                // not whenever the chip is hovered. Drawn larger than the box
                // (a background overflows without taking layout) so the
                // highlight reads as a button, not a halo on the glyph.
                .frame(width: 14, height: 14)
                .background {
                    Circle()
                        .fill(Color.primary.opacity(closeHovering ? 0.12 : 0))
                        .frame(width: 18, height: 18)
                }
                // The drawn ring would otherwise widen the hit area: a plain
                // button hit-tests its label's pixels, background included.
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { rawCloseHovering = $0 }
        // On a host the tag says what closing does to the agent there.
        .help(tab.kind == .session && tab.remote != nil
              ? RemoteCopy.closeHostTabHelp(tab.host.rawValue, agent: tab.agent) : "Close tab (⌘W)")
    }

    @ViewBuilder
    private var chipContextMenu: some View {
        if tab.kind == .session {
            // Same grammar as the sidebar row's menu (organize →
            // copy/inspect → lifecycle → color row): one right-click menu
            // everywhere.
            Button("Rename") { beginRename() }
                .disabled(tab.sessionID == nil)
            Button(tab.sessionKey.map { model.overlay.isPinned($0) } == true ? "Unpin" : "Pin") {
                if let key = tab.sessionKey { model.overlay.togglePin(key) }
            }
            .disabled(tab.sessionID == nil)
            Divider()
            moveControls
            Button("Copy resume command") {
                copyToPasteboard(model.resumeArgv(for: tab).joined(separator: " "))
            }
            Button("Copy session ID") { if let sid = tab.sessionID { copyToPasteboard(sid) } }
            if let key = tab.sessionKey, let url = model.transcriptURL(for: key) {
                Button("Reveal session file in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            if let key = tab.sessionKey, model.canShowInHistory(host: key.host) {
                Button("Show in History") { model.showInHistory(key) }
            }
            Divider()
        }
        if model.openSessions.canRestart(tab) {
            // Stop and start the same session again here, under a fresh
            // environment (Mentes 339281ee).
            Button(RestartCopy.menuItem(tab.agent)) { model.openSessions.requestRestart(tabID: tab.id) }
        }
        if tab.kind == .session, tab.remote != nil {
            // A tab on a host: Detach leaves the agent running; Close says
            // what it does to it (a working one asks first).
            Button(RemoteCopy.detachMenuItem(tab.host.rawValue)) { model.openSessions.remoteTabs.detach(tab.id) }
            Button(RemoteCopy.closeHostTabMenuItem) { model.openSessions.requestClose(tabID: tab.id) }
        } else {
            Button("Close") { model.openSessions.requestClose(tabID: tab.id) }
        }
        if tab.kind == .session {
            Divider()
            // Warp-style: the swatches ARE the menu row (palette pickers
            // render horizontally inside menus on macOS 14+), no submenu,
            // no text, anchored at the bottom like Warp's. First slot
            // clears the mark. .small keeps the row from dictating an
            // extra-wide menu.
            Picker("", selection: Binding(
                get: { colorMark },
                set: { mark in
                    if let key = tab.sessionKey {
                        model.overlay.setColor(mark?.rawValue, for: key)
                    }
                }
            )) {
                Image(systemName: "slash.circle")
                    .tag(TabColorMark?.none)
                    .help("No color")
                    .accessibilityLabel("No color")
                ForEach(TabColorMark.allCases) { mark in
                    Image(systemName: "circle.fill")
                        .tint(mark.color)
                        .tag(TabColorMark?.some(mark))
                        .help(mark.label)
                        .accessibilityLabel(mark.label)
                }
            }
            .pickerStyle(.palette)
            .controlSize(.small)
            .disabled(tab.sessionID == nil)
        }
    }

    /// Restacking for crowded rows: jump a chip to either end without
    /// dragging it across everything in between. Each control appears only
    /// when it would do something.
    @ViewBuilder
    private var moveControls: some View {
        let row = model.openSessions.visibleTabs
        if let from = row.firstIndex(where: { $0.id == tab.id }) {
            if from > 0 {
                Button("Move to front") {
                    model.openSessions.moveTab(fromOffsets: IndexSet(integer: from),
                                               toOffset: 0)
                }
            }
            if from < row.count - 1 {
                Button("Move to end") {
                    model.openSessions.moveTab(fromOffsets: IndexSet(integer: from),
                                               toOffset: row.count)
                }
            }
            if row.count > 1 {
                Divider()
            }
        }
    }

    private var chipBackground: some View {
        let dragShape = RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
        let activeFillShape = AttachedTabShape(topRadius: Radius.card, footRadius: 6, closeBottom: true)
        let activeStrokeShape = AttachedTabShape(topRadius: Radius.card, footRadius: 6, closeBottom: false)
        let wash: Color = if dragged {
            // Active-strength wash, not heavier: the border and shadow
            // already say "lifted", and a darker fill dimmed the title.
            colorMark.map { Palette.markWash($0.color, selected: true, hovering: false) }
                ?? .clear
        } else if let mark = colorMark?.color {
            // Adaptive wash so light-mode colored chips never shout louder
            // than the neutral selection.
            Palette.markWash(mark, selected: isActive, hovering: hovering)
        } else {
            // Uncolored resting tabs sit directly on the muted tab strip;
            // active tabs lift onto `activeTabSurface` for full text contrast.
            isActive ? .clear : hovering ? Palette.hoverFill : .clear
        }
        let activeTopTint: Color = colorMark.map { Palette.activeTabTopWash($0.color) } ?? .clear
        let activeFade = LinearGradient(
            stops: [
                .init(color: activeTopTint, location: 0),
                .init(color: .clear, location: 0.75),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        // Hold the crisper active outline across the upper silhouette, then
        // blend seamlessly into `tabStripHairline` across the bottom 6 pt foot
        // curve so the tangent join has zero step in tone.
        let activeStrokeGradient = LinearGradient(
            stops: [
                .init(color: Palette.activeTabStroke, location: 0),
                .init(color: Palette.activeTabStroke, location: 0.80),
                .init(color: Palette.tabStripHairline, location: 1.0),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        // Fade the upward lift shadow out before the bottom edge so no shadow
        // blur ever darkens the active tab's merge into the terminal below.
        let topLiftMask = LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.75),
                .init(color: .clear, location: 0.95),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        return ZStack {
            // Resting / hovered inactive tab background (flush full-height on
            // the muted trough, behind the active tab's smooth flared silhouette).
            Rectangle()
                .fill(wash)
                .opacity(!isActive && !dragged ? 1 : 0)

            // Active attached tab: rounded top corners + smooth concave bottom
            // flares seamlessly joining the 1 pt bottom divider on both sides.
            // Coloured active tabs fade from their top tint into pure
            // `activeTabSurface` so they stay brighter than surrounding pastel
            // tabs and merge cleanly into the terminal below.
            ZStack {
                activeFillShape
                    .fill(Palette.activeTabSurface)
                    .shadow(color: Palette.activeTabLiftShadow, radius: 3, y: -1)
                    .mask {
                        topLiftMask
                            .padding(.horizontal, -10)
                            .padding(.top, -8)
                    }
                activeFillShape.fill(Palette.activeTabSurface)
                activeFillShape.fill(activeFade)
                activeStrokeShape.stroke(activeStrokeGradient, lineWidth: 1)
            }
            .opacity(isActive && !dragged ? 1 : 0)

            // Lifted card while dragging in hand (all 4 corners rounded).
            ZStack {
                dragShape.fill(Palette.activeTabSurface)
                dragShape.fill(wash)
                dragShape.strokeBorder(Palette.hairline, lineWidth: 1)
            }
            .padding(.vertical, 2)
            .opacity(dragged ? 1 : 0)
        }
    }
}

/// Chrome/Safari-style attached tab silhouette with smooth rounded top corners
/// and concave outward-flaring bottom feet that overlap adjacent tabs cleanly
/// (no dark crevices beside coloured inactive neighbours) and flow tangent into
/// the 1 pt bottom titlebar divider on both sides.
private struct AttachedTabShape: Shape {
    let topRadius: CGFloat
    let footRadius: CGFloat
    let closeBottom: Bool

    func path(in rect: CGRect) -> Path {
        let foot = min(footRadius, rect.width / 6, rect.height / 3)
        let topR = min(topRadius, rect.width / 2, rect.height - foot)
        let xL = rect.minX
        let xR = rect.maxX
        // Inset the stroke half a point from top and bottom so the 1 pt open
        // outline sits crisp inside the top edge and lands squarely on top of
        // the 1 pt bottom titlebar hairline on both flanks.
        let yT = closeBottom ? rect.minY : rect.minY + 0.5
        let yB = closeBottom ? rect.maxY : rect.maxY - 0.5

        var path = Path()
        path.move(to: CGPoint(x: xL - foot, y: yB))
        path.addQuadCurve(to: CGPoint(x: xL, y: yB - foot),
                          control: CGPoint(x: xL, y: yB))
        path.addLine(to: CGPoint(x: xL, y: yT + topR))
        path.addQuadCurve(to: CGPoint(x: xL + topR, y: yT),
                          control: CGPoint(x: xL, y: yT))
        path.addLine(to: CGPoint(x: xR - topR, y: yT))
        path.addQuadCurve(to: CGPoint(x: xR, y: yT + topR),
                          control: CGPoint(x: xR, y: yT))
        path.addLine(to: CGPoint(x: xR, y: yB - foot))
        path.addQuadCurve(to: CGPoint(x: xR + foot, y: yB),
                          control: CGPoint(x: xR, y: yB))
        if closeBottom {
            path.closeSubpath()
        }
        return path
    }
}

enum TabReorderMath {
    /// Which way the dragged chip should move now: -1 (left), +1 (right), or
    /// 0 (stay). Chrome's rule, chip-edge based: the chip in hand takes a
    /// neighbor's slot the moment its edge crosses that neighbor's center.
    /// One step per call; repeated gesture ticks cascade across longer
    /// distances. Stable: after an equal-width swap the crossing threshold
    /// lands behind the cursor, so the same position never swaps back.
    static func step(chipMin: CGFloat, chipMax: CGFloat,
                     leftNeighborMidX: CGFloat?, rightNeighborMidX: CGFloat?) -> Int {
        if let rightNeighborMidX, chipMax > rightNeighborMidX { return 1 }
        if let leftNeighborMidX, chipMin < leftNeighborMidX { return -1 }
        return 0
    }
}

