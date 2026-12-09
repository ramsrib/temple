import AppKit
import Combine
import SwiftUI
import TempleCore

/// Mounts the tab strip into the native title-bar band as a titlebar accessory,
/// bypassing NSToolbar item layout entirely: NSToolbar overflows an item
/// all-or-nothing into the `»` menu once it is wider than the band, so the
/// strip can never be a toolbar item. The accessory's clip view is
/// re-constrained to span from the sidebar's trailing edge to the window's
/// right edge (the surgery Ghostty ships for titlebar tabs — see
/// Vendor/ghostty TitlebarTabsTahoeTerminalWindow), and the chips scroll
/// INSIDE that clip with a manual offset — cmux's mechanics — because a
/// SwiftUI ScrollView in the title bar either reports infinite ideal width or
/// paints a scrollbar across the band.
///
/// Placed as the detail pane's background so its own AppKit frame IS the
/// detail pane's frame: the strip's leading edge tracks the sidebar divider
/// live, and the toolbar items parked beside the traffic lights are measured
/// (`leadingObstruction`); the only estimate left is that measurement's
/// logged fallback. Both are re-read whenever either can have moved (see
/// `setNeedsLeadingEdgeRefresh`), not only when this view is laid out.
struct TitlebarTabStripInstaller: NSViewRepresentable {
    @EnvironmentObject var model: AppModel

    func makeNSView(context: Context) -> InstallerView {
        let view = InstallerView()
        view.model = model
        return view
    }

    func updateNSView(_ view: InstallerView, context: Context) {
        view.model = model
    }

    /// Invisible view that reaches the NSWindow, installs the accessory, and
    /// hands itself to the strip as the detail pane to measure.
    final class InstallerView: NSView {
        var model: AppModel?
        private weak var container: TabStripContainerView?
        /// This view and its ancestors, whose frame changes are observed.
        /// Weak: the chain's ancestors own this view, so holding them would
        /// keep a closed window's whole hierarchy alive.
        private var observedChain: [WeakView] = []

        private static let accessoryID =
            NSUserInterfaceItemIdentifier("temple.titlebarTabStrip")

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeChain()
            if window == nil, let container, container.detailPane === self {
                container.detailPane = nil
            }
            // Double-clicks on the band are owned in one place, per window
            // (see TitleBandDoubleClick); idempotent like the accessory.
            if let window { TitleBandDoubleClick.install(on: window) }
            guard container == nil, let window, let model else {
                reportLeadingEdge()
                return
            }
            // SwiftUI recreates this NSView when the detail pane's content
            // identity flips (launcher → terminal), so installation must be
            // idempotent PER WINDOW: adopt an accessory some earlier instance
            // installed rather than stacking a second strip over it.
            if let existing = window.titlebarAccessoryViewControllers
                .first(where: { $0.identifier == Self.accessoryID })?
                .view as? TabStripContainerView {
                container = existing
                reportLeadingEdge()
                return
            }
            let controller = NSTitlebarAccessoryViewController()
            controller.identifier = Self.accessoryID
            let strip = TabStripContainerView(model: model)
            controller.view = strip
            // Must be set BEFORE adding — AppKit asserts otherwise on Tahoe.
            controller.layoutAttribute = .right
            window.addTitlebarAccessoryViewController(controller)
            container = strip
            // The accessory's clip view only exists after AppKit has placed the
            // controller, so the first attempt may be too early — see `layout()`,
            // which keeps trying. Until the band is claimed the strip is whatever
            // `.right` gives us: fit-to-content, pinned to the window's right edge,
            // with every chip overflowed. That is a broken-looking title bar, so we
            // must never stop at one attempt.
            DispatchQueue.main.async { [weak self] in
                self?.claimBandIfNeeded()
                self?.reportLeadingEdge()
            }
        }

        override func layout() {
            super.layout()
            // Retry on every layout pass until it takes. The original one-shot
            // attempt left the strip permanently mislaid on any machine where
            // AppKit hadn't built the accessory's clip view by that single tick —
            // a cold first launch on a slower Mac was enough.
            claimBandIfNeeded()
            reportLeadingEdge()
            // An ancestor reparented in place moves no window, so the chain
            // is checked here too rather than only rebuilt on a move.
            if !isObservedChainCurrent { observeChain() }
        }

        private func claimBandIfNeeded() {
            guard let container, !container.hasClaimedBand else { return }
            container.claimTitlebarBand()
        }

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            observeChain()
        }

        private func reportLeadingEdge() {
            guard window != nil, let container else { return }
            // This view fills the detail pane, so its window-space origin is
            // the divider's live position (sidebar drag, collapse, expand).
            // The strip reads it from here, now and at every refresh.
            container.detailPane = self
            container.refreshLeadingEdge()
        }

        /// The pane's window-space origin moves when ANY ancestor moves, and
        /// a move that leaves this view's own frame alone never lays it out.
        /// The likely shape of v0.5.0's first launch with no saved frame:
        /// the split view settled to a collapsed sidebar after this view had
        /// reported, and the strip kept a sidebar-wide origin, the switcher
        /// adrift mid-band, until the window was resized.
        /// So a frame change anywhere along the chain asks the strip to
        /// re-read. NSView posts these by default; nothing here turns them
        /// on for SwiftUI's views.
        private func observeChain() {
            let center = NotificationCenter.default
            for view in observedChain.compactMap(\.view) {
                center.removeObserver(self, name: NSView.frameDidChangeNotification, object: view)
            }
            observedChain = []
            guard window != nil else { return }
            var view: NSView? = self
            while let current = view {
                observedChain.append(WeakView(view: current))
                center.addObserver(self, selector: #selector(chainFrameChanged),
                                   name: NSView.frameDidChangeNotification, object: current)
                view = current.superview
            }
        }

        private var isObservedChainCurrent: Bool {
            guard window != nil else { return observedChain.isEmpty }
            var view: NSView? = self
            for observed in observedChain {
                guard let observed = observed.view, view === observed else { return false }
                view = view?.superview
            }
            return view == nil
        }

        @objc private func chainFrameChanged() {
            container?.setNeedsLeadingEdgeRefresh()
        }
    }
}

/// Bridges `AppModel.overlayPresented` into the titlebar accessory's separate
/// `NSHostingView` roots so `\.overlayActive` suppresses titlebar hover fills
/// whenever a floating panel or switcher covers the window.
private struct StripOverlayBridge<Content: View>: View {
    @ObservedObject var model: AppModel
    let content: Content

    init(model: AppModel, @ViewBuilder content: () -> Content) {
        self.model = model
        self.content = content()
    }

    var body: some View {
        content
            .environmentObject(model)
            .environment(\.overlayActive, model.overlayPresented)
            // The band is under the scrim of a panel you type into (it
            // dims the window's content, under these accessory views): the
            // chips step back with it rather than stay lit above it.
            .opacity(model.panelPresented ? 0.6 : 1)
            .animation(.easeOut(duration: 0.14), value: model.panelPresented)
    }
}

/// The accessory view: [pinned project switcher][ clipped, manually scrolled
/// chips ][pinned `+`]. Points not over strip content hit-test to the window
/// content under the band, so the band keeps window-drag there (see
/// `hitTest`); its double-clicks belong to TitleBandDoubleClick.
/// In the title bar, AppKit asks the hit-tested view `mouseDownCanMoveWindow`
/// before delivering a drag — and NSHostingView (non-opaque) answers yes, so
/// a chip drag moves the WINDOW and SwiftUI's `.onDrag` session never starts.
/// Ghostty ships the same override (NonDraggableHostingView) for its titlebar
/// accessories. The empty band stays draggable: hitTest there passes the point
/// to the content under the band.
private final class StripHostingView: NSHostingView<AnyView>, TitleBandControl {
    override var mouseDownCanMoveWindow: Bool { false }
}


@MainActor
final class TabStripContainerView: NSView {
    private weak var appModel: AppModel?
    private let pinnedHost: StripHostingView
    private let chipsHost: StripHostingView
    private let trailingHost: StripHostingView
    private let leftCue: StripHostingView
    private let rightCue: StripHostingView
    private let scrollClip = NSView()

    private var chipsLeading: NSLayoutConstraint!
    /// Left edge of the re-anchored clip view; constant follows the sidebar.
    private var bandLeft: NSLayoutConstraint?
    /// Cue slot widths: 0 when that side has no hidden chips.
    private var leftCueWidth: NSLayoutConstraint!
    private var rightCueWidth: NSLayoutConstraint!

    /// Fallback for the band's leading obstruction when no toolbar item can
    /// be measured: traffic lights plus the three buttons that park beside
    /// them while the sidebar is collapsed (add-project, search, toggle),
    /// measured at ~180pt on macOS 26. Normally the obstruction is measured
    /// — see `leadingObstruction()` — and this is only reached when the
    /// toolbar's private view hierarchy stops matching, which is logged.
    private static let windowButtonsInset: CGFloat = 190
    /// Breathing room between the divider/window-buttons and the switcher.
    private static let leadingGap: CGFloat = 4
    /// Gap between the last visible chip pixel and the pinned `+`, and between
    /// the `+` and the window's right edge.
    private static let trailingGap: CGFloat = 2
    /// Sets the + glyph's right edge 19 pt from the window's, as far as
    /// the traffic lights sit from its left (measured; the + is a 15.5 pt
    /// glyph centred in its 30 pt hover circle).
    private static let trailingInset: CGFloat = 12
    /// A visible cue slot's width; collapsed to 0 when that side has nothing
    /// hidden. Slightly wider than the 16pt control so the circle gets air.
    private static let cueSlotWidth: CGFloat = 18
    /// Chips run edge-to-edge in the band: the chip's own height IS the band's,
    /// so no dead air shows between the chip border and the window's top edge.
    private static let chipVerticalInset: CGFloat = 0
    private static let revealMargin: CGFloat = 12

    /// How far the chips are scrolled (0 = leading edge flush).
    private var offset: CGFloat = 0 {
        didSet {
            chipsLeading.constant = -offset
            updateOverflowCues()
        }
    }

    /// The row's true extent: SwiftUI's own chip report, NOT the hosted
    /// frame. A ⌘T chip is in `chipFrames` the moment its reveal fires, but
    /// the hosting view's intrinsic-size invalidation lands a runloop tick
    /// later — `layoutSubtreeIfNeeded()` can't hurry it — so a width read
    /// from the frame is short by exactly the new chip, and the reveal clamp
    /// then parks the PREVIOUS tab at the right edge. Closes mirror it: the
    /// frame lags there too, and taking a max() of the two would keep
    /// `maxOffset` inflated until BOTH had shrunk. The frame is only the
    /// fallback for the moment before the first preference pass reports.
    private var effectiveContentWidth: CGFloat {
        chipFrames.last?.maxX ?? chipsHost.frame.width
    }

    private var maxOffset: CGFloat {
        max(0, effectiveContentWidth - scrollClip.bounds.width)
    }

    /// Whether the chips currently overflow the band. The cue GUTTERS are
    /// reserved (or not) from this alone — never from whether an arrow is
    /// visible — so a cue fading in can't change the clip width. That coupling
    /// was the flicker: the clip width fed `maxOffset`, `maxOffset` decided cue
    /// visibility, and cue visibility resized the clip, so a title-driven chip
    /// resize near the edge made the row oscillate left/right every layout pass.
    private var isScrollable = false

    /// Every chip's frame in the chips row's coordinates, left to right
    /// (reported by TabStripChipsRow); what the cue clicks step across, and
    /// half of `effectiveContentWidth`.
    var chipFrames: [CGRect] = [] {
        didSet {
            applyPendingRestore()
            clampOffsetAndRefreshCues()
        }
    }
    /// The project `chipFrames` was rendered for (reported alongside it).
    private var framesProject: ProjectKey?

    func reportFrames(_ rects: [CGRect], project: ProjectKey?) {
        framesProject = project
        chipFrames = rects
    }

    /// Where each project's row was scrolled when you left it. One `offset`
    /// serves every project, and a switch swaps the chips under it: the clamp
    /// then drags it to the OTHER project's extent, and the return trip's
    /// reveal only does the minimum to show the active chip — parking it at
    /// the right edge, wherever you had left the row. Saved on the way out,
    /// restored before that reveal measures.
    private var savedOffsets: [ProjectKey: CGFloat] = [:]
    /// The incoming project and its remembered offset, applied once the row
    /// reports that project's geometry (see `applyPendingRestore`).
    private var pendingRestore: (project: ProjectKey?, offset: CGFloat)?
    private var projectSwitch: AnyCancellable?

    /// Detail pane's leading edge in window coordinates: read from
    /// `detailPane` at every refresh, or set directly where there is none.
    var detailMinX: CGFloat = 0 {
        didSet {
            guard detailMinX != oldValue else { return }
            bandLeft?.constant = leadingConstant()
        }
    }

    /// The view that fills the detail pane (the installer). Kept, rather
    /// than told its origin once, so the origin is re-read at each refresh
    /// and a stale report cannot outlive the next one.
    weak var detailPane: NSView?

    /// Re-read both inputs to the leading edge and apply the result. The
    /// constant is written only when it changes, so the relayout a write
    /// causes measures the same values and asks for nothing more.
    func refreshLeadingEdge() {
        if let detailPane, let window, detailPane.window === window {
            detailMinX = detailPane.convert(NSPoint.zero, to: nil).x
        }
        let leading = leadingConstant()
        if let bandLeft, bandLeft.constant != leading { bandLeft.constant = leading }
    }

    private var leadingEdgeRefreshPending = false

    /// One refresh per run-loop turn however many geometry changes ask for
    /// it, and after them: a sidebar collapse moves the split view's columns
    /// and then the toolbar items, in separate frame changes, and the
    /// measurement wants the settled pair. Neither input is measured from
    /// the strip's frame or the clip's, so the write a refresh makes cannot
    /// ask for another.
    func setNeedsLeadingEdgeRefresh() {
        guard !leadingEdgeRefreshPending else { return }
        leadingEdgeRefreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.leadingEdgeRefreshPending = false
            self.refreshLeadingEdge()
        }
    }

    /// Where the strip may start: past the sidebar divider, and past whatever
    /// AppKit has parked at the band's leading edge.
    private func leadingConstant() -> CGFloat {
        max(detailMinX, leadingObstruction()) + Self.leadingGap
    }

    /// The right edge of the toolbar items sitting at the band's leading side,
    /// in band coordinates. With the sidebar collapsed, AppKit moves the
    /// sidebar's toolbar items — the toggle, and since the rail's actions
    /// moved into the title bar, add-project and search too — in next to the
    /// traffic lights, where a fixed budget for one button had the project
    /// switcher rendering under the other two. Measured on each layout, so
    /// the set of items and their widths are never assumed.
    private func leadingObstruction() -> CGFloat {
        guard let band = anchoredBand else { return Self.windowButtonsInset }
        var maxX: CGFloat = 0
        var viewers: [NSView] = []
        func walk(_ view: NSView) {
            for sub in view.subviews {
                if sub === anchoredClipView || sub === self || sub.isHidden { continue }
                if sub.className.contains("ToolbarItemViewer") {
                    // Watched whether it counts now or not: an item that
                    // grows or slides can start counting.
                    viewers.append(sub)
                    // A space item's viewer has no content; the flexible
                    // space ahead of the rail's buttons can span to the
                    // midpoint in a wide window and must not count.
                    guard !sub.subviews.isEmpty else { continue }
                    let frame = sub.convert(sub.bounds, to: band)
                    // Only items on the leading side count; the `+` and any
                    // trailing item are on the other side of the chips.
                    if frame.minX < band.bounds.midX { maxX = max(maxX, frame.maxX) }
                    continue
                }
                walk(sub)
            }
        }
        walk(band)
        observeToolbarItems(viewers)
        if maxX == 0 {
            // Once, not per layout pass: the failure is a wrong inset that
            // someone will see, and the log should say why.
            if !Self.warnedNoToolbarItems {
                Self.warnedNoToolbarItems = true
                TempleUILog.launch.warning("titlebar strip: no toolbar item views found in the band; using the fixed leading inset")
            }
            return Self.windowButtonsInset
        }
        return maxX
    }
    private static var warnedNoToolbarItems = false

    /// The toolbar item viewers whose frames are observed. The toolbar
    /// moves its items after the split view has resized (collapse, expand),
    /// and an item can lay out oversized before it settles; neither lays
    /// this view out, so a measurement taken in between would stand.
    /// Weak, like the pane's chain: the toolbar is torn down with its window.
    private var observedToolbarItems: [WeakView] = []

    private func observeToolbarItems(_ viewers: [NSView]) {
        guard viewers.count != observedToolbarItems.count
            || !zip(viewers, observedToolbarItems).allSatisfy({ $0 === $1.view }) else { return }
        let center = NotificationCenter.default
        for viewer in observedToolbarItems.compactMap(\.view) {
            center.removeObserver(self, name: NSView.frameDidChangeNotification, object: viewer)
        }
        observedToolbarItems = viewers.map(WeakView.init(view:))
        for viewer in viewers {
            center.addObserver(self, selector: #selector(leadingGeometryChanged),
                               name: NSView.frameDidChangeNotification, object: viewer)
        }
    }

    @objc private func leadingGeometryChanged() { setNeedsLeadingEdgeRefresh() }

    @objc private func splitViewResized(_ note: Notification) {
        guard let split = note.object as? NSView, split.window === window else { return }
        setNeedsLeadingEdgeRefresh()
    }

    init(model: AppModel) {
        self.appModel = model
        pinnedHost = StripHostingView(rootView: AnyView(
            StripOverlayBridge(model: model) { TabStripPinnedCluster() }))
        trailingHost = StripHostingView(rootView: AnyView(
            StripOverlayBridge(model: model) { TabStripTrailingCluster() }))
        chipsHost = StripHostingView(rootView: AnyView(EmptyView()))
        leftCue = StripHostingView(rootView: AnyView(EmptyView()))
        rightCue = StripHostingView(rootView: AnyView(EmptyView()))
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 38))
        chipsHost.rootView = AnyView(
            StripOverlayBridge(model: model) {
                TabStripChipsRow(
                    reveal: { [weak self] rect in self?.reveal(rect) },
                    framesChanged: { [weak self] rects, project in
                        self?.reportFrames(rects, project: project)
                    })
            })
        leftCue.rootView = AnyView(
            StripOverlayBridge(model: model) {
                StripOverflowCue(edge: .leading) { [weak self] in self?.step(.left) }
            })
        rightCue.rootView = AnyView(
            StripOverlayBridge(model: model) {
                StripOverflowCue(edge: .trailing) { [weak self] in self?.step(.right) }
            })

        for host in [pinnedHost, chipsHost, trailingHost, leftCue, rightCue] {
            host.translatesAutoresizingMaskIntoConstraints = false
            host.sizingOptions = .intrinsicContentSize
        }
        scrollClip.translatesAutoresizingMaskIntoConstraints = false
        scrollClip.clipsToBounds = true

        addSubview(pinnedHost)
        addSubview(trailingHost)
        addSubview(leftCue)
        addSubview(rightCue)
        addSubview(scrollClip)
        scrollClip.addSubview(chipsHost)
        leftCue.isHidden = true
        rightCue.isHidden = true

        chipsLeading = chipsHost.leadingAnchor.constraint(equalTo: scrollClip.leadingAnchor)
        // Each cue owns a slot in the band — [switcher][‹][chips][›][+] — that
        // collapses to zero width while its side has nothing hidden, so chips
        // never sit underneath a cue.
        leftCueWidth = leftCue.widthAnchor.constraint(equalToConstant: 0)
        rightCueWidth = rightCue.widthAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            pinnedHost.leadingAnchor.constraint(equalTo: leadingAnchor),
            // Full-height like the chips, so the switcher's hover fill spans
            // the band instead of floating as a pill inside it.
            pinnedHost.topAnchor.constraint(equalTo: topAnchor),
            pinnedHost.bottomAnchor.constraint(equalTo: bottomAnchor),
            leftCueWidth,
            leftCue.leadingAnchor.constraint(equalTo: pinnedHost.trailingAnchor),
            leftCue.centerYAnchor.constraint(equalTo: centerYAnchor),
            scrollClip.leadingAnchor.constraint(equalTo: leftCue.trailingAnchor),
            // The clip ends where the `›` slot (then the pinned `+`) begins:
            // chips scroll between the cues, never underneath anything.
            scrollClip.trailingAnchor.constraint(equalTo: rightCue.leadingAnchor),
            scrollClip.topAnchor.constraint(equalTo: topAnchor),
            scrollClip.bottomAnchor.constraint(equalTo: bottomAnchor),
            rightCueWidth,
            rightCue.trailingAnchor.constraint(equalTo: trailingHost.leadingAnchor,
                                               constant: -Self.trailingGap),
            rightCue.centerYAnchor.constraint(equalTo: centerYAnchor),
            trailingHost.trailingAnchor.constraint(equalTo: trailingAnchor,
                                                   constant: -Self.trailingInset),
            trailingHost.centerYAnchor.constraint(equalTo: centerYAnchor),
            chipsLeading,
            // Stretch the chips row to the band: full-height tabs, with just
            // enough margin to keep the pill silhouette.
            chipsHost.topAnchor.constraint(equalTo: scrollClip.topAnchor,
                                           constant: Self.chipVerticalInset),
            chipsHost.bottomAnchor.constraint(equalTo: scrollClip.bottomAnchor,
                                              constant: -Self.chipVerticalInset),
        ])

        // `@Published` emits in willSet: `activeProjectKey` still names the
        // project being left, and `offset` is still its scroll position.
        let sessions = model.openSessions
        projectSwitch = sessions.$activeProjectKey.sink { [weak self, weak sessions] next in
            guard let self, let sessions else { return }
            let leaving = sessions.activeProjectKey
            guard next != leaving else { return }
            // A second switch before the first one's row has rendered:
            // `offset` still describes the project before THAT, so it is
            // nobody's to save, and the unconsumed destination keeps the
            // offset it had.
            if self.pendingRestore == nil, let leaving {
                self.savedOffsets[leaving] = self.offset
            }
            // A coalesced round trip (A → B → A inside one render) comes back
            // to the row already on screen: nothing will re-report, and
            // `offset` is already A's live position — nothing to restore, and
            // a restore left pending would block A's next save for good.
            if next == self.framesProject {
                self.pendingRestore = nil
            } else {
                self.pendingRestore = (next, next.flatMap { self.savedOffsets[$0] } ?? 0)
            }
        }

        // Closing tabs shrinks the content; never leave a stale over-scroll.
        chipsHost.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(contentFrameChanged),
            name: NSView.frameDidChangeNotification, object: chipsHost)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        for name in [NSWindow.didChangeScreenNotification,
                     NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification,
                     NSWindow.didBecomeKeyNotification,
                     NSWindow.didResizeNotification,
                     NSWindow.didEndLiveResizeNotification,
                     NSSplitView.didResizeSubviewsNotification] {
            center.removeObserver(self, name: name, object: nil)
        }
        NSWorkspace.shared.notificationCenter.removeObserver(
            self, name: NSWorkspace.didWakeNotification, object: nil)
        observeToolbarItems([])
        guard let window else { return }
        // The leading edge's inputs move on these without this view or the
        // installer necessarily being laid out: the window's size, and the
        // sidebar's width (divider drag, collapse, expand). The installer's
        // frame-change chain already covers the pane; these back it up for
        // an ancestor that does not post, and they are cheap.
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification] {
            center.addObserver(self, selector: #selector(leadingGeometryChanged),
                               name: name, object: window)
        }
        center.addObserver(self, selector: #selector(splitViewResized(_:)),
                           name: NSSplitView.didResizeSubviewsNotification, object: nil)
        // `layout()` self-heals a dropped claim, but only when a layout pass
        // runs. After the display sleeps, changes, or a full-screen toggle,
        // nothing necessarily invalidates this view — so nudge it on those
        // events, and the re-claim happens at once instead of on the next
        // incidental pass.
        for name in [NSWindow.didChangeScreenNotification,
                     NSWindow.didEnterFullScreenNotification,
                     NSWindow.didExitFullScreenNotification,
                     NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(forceReclaim),
                               name: name, object: window)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(forceReclaim),
            name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func forceReclaim() { needsLayout = true }

    /// The band we anchored the clip view to, and the clip view itself, tracked
    /// weakly so we can tell when AppKit has swapped either out from under us.
    private weak var anchoredBand: NSView?
    private weak var anchoredClipView: NSView?
    /// The span constraints from the current claim; deactivated and rebuilt on
    /// every re-claim so a stale, now-dangling set never piles up.
    private var claimConstraints: [NSLayoutConstraint] = []

    /// Re-anchor the accessory's clip view to span the title-bar band from the
    /// sidebar edge to the window's right edge. AppKit gives a `.right`
    /// accessory only its fitting size; these constraints override that.
    ///
    /// This is NOT a one-way latch. AppKit tears down and rebuilds the titlebar
    /// accessory hierarchy on discrete events — sleep/wake, display
    /// reconfiguration, full-screen transitions, and some late cold-launch
    /// layout passes — and each rebuild silently drops the span constraints and
    /// reverts the accessory to its default `.right` fit-to-content box pinned
    /// at the window's right edge (switcher jammed right, every tab overflowed).
    /// A latched `hasClaimedBand = true` made that unrecoverable, so the strip
    /// stayed broken until relaunch. Instead we re-derive whether the claim is
    /// still intact every layout pass and re-claim the instant it isn't.
    ///
    /// A claim is intact only while every load-bearing piece still holds:
    /// - the clip view is the SAME object we anchored (a rebuild makes a new one);
    /// - the clip AND this container still have autoresizing off (a rebuild flips
    ///   it back on, which is what restores AppKit's fit-to-content sizing);
    /// - the clip and the band are still in the same live window — the ONLY
    ///   spatial requirement, since the band (`NSToolbarView`) is a *sibling* of
    ///   the clip under `NSTitlebarView`, not an ancestor: a common window is what
    ///   makes our sibling-to-sibling span constraints resolvable, and demanding a
    ///   descendant relationship here would read "not claimed" the instant after a
    ///   real claim and thrash the layout; and
    /// - our span constraints are still installed AND active. The non-empty check
    ///   is load-bearing: `claimTitlebarBand()` clears `claimConstraints` up front
    ///   and, if the band lookup then misses (a transient reparent mid-rebuild),
    ///   returns leaving it empty. Without `!isEmpty`, `allSatisfy` is vacuously
    ///   true, so a claim that installed ZERO constraints would read as intact and
    ///   permanently suppress every retry — the collapsed strip, frozen.
    var hasClaimedBand: Bool {
        guard let clip = anchoredClipView, clip === superview,
              !clip.translatesAutoresizingMaskIntoConstraints,
              !translatesAutoresizingMaskIntoConstraints,
              let band = anchoredBand, let win = clip.window, win === band.window,
              !claimConstraints.isEmpty, claimConstraints.allSatisfy(\.isActive) else {
            return false
        }
        return true
    }

    /// Re-anchor the accessory's clip view to span from the sidebar divider to the
    /// window's right edge.
    ///
    /// Two ways this used to fail silently, both leaving the title bar looking broken
    /// (project switcher jammed right, every tab overflowed into the `‹ ›` cues):
    ///
    /// - Called before AppKit had created the clip view (`superview == nil`). It was
    ///   attempted exactly once, a tick after install, so a cold launch on a slower
    ///   machine simply lost. `layout()` now retries until this returns having claimed.
    /// - The ancestor walk looks for AppKit's *private* `NSTitlebarView` by class name.
    ///   If a macOS version shapes that hierarchy differently the walk finds nothing —
    ///   and we used to give up. Now we fall back to whatever AppKit actually put the
    ///   clip view in: spanning the wrong-but-real container still beats not spanning
    ///   anything.
    func claimTitlebarBand() {
        guard !hasClaimedBand, let clipView = superview else { return }
        // A prior claim's constraints are pinned to a band AppKit may have just
        // torn down; drop them before building a fresh set so dangling
        // constraints don't accumulate across rebuilds.
        NSLayoutConstraint.deactivate(claimConstraints)
        claimConstraints = []
        var ancestor: NSView? = clipView
        while let view = ancestor, !view.className.contains("NSTitlebarView") {
            ancestor = view.superview
        }
        let band: NSView
        if let titlebarView = ancestor {
            band = firstDescendant(of: titlebarView, className: "NSToolbarView") ?? titlebarView
        } else if let fallback = clipView.superview, spansTheWindow(fallback) {
            // Worth knowing about: this macOS shapes the titlebar differently than we
            // expect, and the strip is anchored to a guess. A misplaced title bar is
            // otherwise diagnosable only from a screenshot.
            TempleUILog.launch.warning("titlebar strip: NSTitlebarView not found; anchoring to \(fallback.className, privacy: .public)")
            band = fallback
        } else {
            // Nothing worth anchoring to yet. Return WITHOUT claiming, so `layout()`
            // tries again: a fallback that doesn't span the window is an
            // accessory-sized wrapper, and pinning ourselves inside it would cement
            // the very fit-to-content bug we're here to fix — permanently, since a
            // claim suppresses all future retries.
            return
        }

        clipView.translatesAutoresizingMaskIntoConstraints = false
        translatesAutoresizingMaskIntoConstraints = false

        // The obstruction is measured against `anchoredBand`, which is set
        // below; seed with the sidebar edge and let `layout()` correct it.
        let left = clipView.leftAnchor.constraint(
            equalTo: band.leftAnchor,
            constant: max(detailMinX, Self.windowButtonsInset) + Self.leadingGap)
        bandLeft = left
        claimConstraints = [
            left,
            clipView.rightAnchor.constraint(equalTo: band.rightAnchor),
            clipView.topAnchor.constraint(equalTo: band.topAnchor),
            clipView.heightAnchor.constraint(equalTo: band.heightAnchor),
            leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            trailingAnchor.constraint(equalTo: clipView.trailingAnchor),
            topAnchor.constraint(equalTo: clipView.topAnchor),
            heightAnchor.constraint(equalTo: clipView.heightAnchor),
        ]
        anchoredBand = band
        anchoredClipView = clipView
        NSLayoutConstraint.activate(claimConstraints)
    }

    /// Is this view wide enough to BE the title-bar band? The band runs the width of
    /// the window; an accessory-sized wrapper does not. Without this check the
    /// fallback would happily anchor the strip inside a box the size of its own
    /// content — which looks exactly like the bug it is meant to fix.
    private func spansTheWindow(_ view: NSView) -> Bool {
        guard let window, window.frame.width > 0 else { return false }
        return view.bounds.width >= window.frame.width * 0.8
    }

    private func firstDescendant(of view: NSView, className: String) -> NSView? {
        for sub in view.subviews {
            if sub.className == className { return sub }
            if let found = firstDescendant(of: sub, className: className) { return found }
        }
        return nil
    }

    // MARK: Scrolling

    override func scrollWheel(with event: NSEvent) {
        guard maxOffset > 0 else {
            super.scrollWheel(with: event)
            return
        }
        // Dominant axis: a mostly-vertical trackpad swipe and a plain mouse
        // wheel (which has no horizontal axis) both scroll the strip sideways.
        let delta = abs(event.scrollingDeltaX) >= abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX
            : event.scrollingDeltaY
        guard delta != 0 else { return }
        offset = min(max(0, offset - delta), maxOffset)
    }

    /// The one copy of the "never leave a stale over-scroll" invariant. It
    /// runs from every width source — AppKit frame notifications, layout
    /// passes, and SwiftUI's chip report — because tab closes can shrink
    /// those in either order, and whichever lands second must clamp.
    private func clampOffsetAndRefreshCues() {
        if offset > maxOffset {
            offset = maxOffset  // its didSet refreshes the cues
        } else {
            updateOverflowCues()
        }
    }

    @objc private func contentFrameChanged() {
        clampOffsetAndRefreshCues()
    }

    override func layout() {
        super.layout()
        // Self-heal: if AppKit rebuilt the titlebar and dropped our span, this
        // re-claims; if the claim is intact it's a cheap guard check and no-op.
        claimTitlebarBand()
        // The toolbar items shift when the sidebar collapses or expands, and
        // they land after the divider has already been reported — so the
        // leading edge is re-measured here, on the band's own layout pass.
        refreshLeadingEdge()
        clampOffsetAndRefreshCues()
    }

    /// Reserve (or release) BOTH cue gutters from overflow alone, with a full
    /// gutter-pair of hysteresis so a chip resizing right at the edge can't flip
    /// the reservation — and jump the chips — on successive layout passes. The
    /// gutter width is what used to track cue visibility and feed back into the
    /// scroll math; decoupling it is the fix.
    private func updateScrollability() {
        // Don't decide against an unresolved clip. A frame-change callback can
        // fire with the chips already sized but `scrollClip` not yet laid out
        // (width 0); reconstructing `bandWidth` from that reads 0, latches
        // scrollable for any non-empty content, and — because the close
        // threshold then sits a full gutter-pair below the true band — never
        // recovers for content that actually fits. Wait for a real width.
        guard scrollClip.bounds.width > 0 else { return }
        // Reconstruct the cue-independent width (clip + whatever gutters are
        // reserved right now). Both terms come from the last resolved layout, so
        // this total is invariant as the gutters open and close — the decision
        // below can't chase its own tail.
        let bandWidth = scrollClip.bounds.width
            + leftCueWidth.constant + rightCueWidth.constant
        // Effective, not the hosted frame: a just-appended chip must tip the
        // row into scrollable NOW, in the same pass its reveal measures the
        // clip — not a tick later when the hosting view's width catches up.
        let content = effectiveContentWidth
        if isScrollable {
            // Only give the gutters back once the content clears the band by the
            // whole reservation, so we don't immediately re-enter scrollable.
            if content <= bandWidth - 2 * Self.cueSlotWidth { isScrollable = false }
        } else if content > bandWidth {
            isScrollable = true
        }
        let gutter = isScrollable ? Self.cueSlotWidth : 0
        if leftCueWidth.constant != gutter { leftCueWidth.constant = gutter }
        if rightCueWidth.constant != gutter { rightCueWidth.constant = gutter }
    }

    /// Fade a cue in exactly while chips are clipped past its side. This toggles
    /// only visibility, never width — the gutter is already reserved by
    /// `updateScrollability`, so showing an arrow leaves the clip width untouched.
    private func updateOverflowCues() {
        updateScrollability()
        leftCue.isHidden = !(isScrollable && offset > 0.5)
        rightCue.isHidden = !(isScrollable && offset < maxOffset - 0.5)
    }

    /// Only against the incoming project's own geometry. A report for the
    /// row being left (a close in flight, a reorder settling) or a reveal
    /// that fires before the new report would otherwise consume the restore
    /// and clamp it against the wrong extent — and once reduced, the saved
    /// position is gone. Callers clamp right after, against frames that are
    /// now known to match.
    private func applyPendingRestore() {
        guard let pending = pendingRestore, pending.project == framesProject else { return }
        pendingRestore = nil
        offset = max(0, pending.offset)
    }

    /// Scroll a chip (rect in the chips row's own coordinate space) into view.
    func reveal(_ rect: CGRect) {
        applyPendingRestore()
        // Settle any pending band/clip layout before measuring. This does NOT
        // freshen the content width — the hosted frame lags SwiftUI by a tick
        // no matter what, which is why `effectiveContentWidth` reads the chip
        // report instead — it's here for the clip's own geometry.
        layoutSubtreeIfNeeded()
        // The new chip may have just tipped the row into scrollable, opening the
        // gutters — but their width lands on the NEXT pass, so the clip below
        // would still read its pre-gutter (36pt wider) bounds and under-scroll,
        // leaving this very chip clipped with no retry. Settle the reservation,
        // then resolve the clip to its real width before measuring.
        updateScrollability()
        layoutSubtreeIfNeeded()
        let clipWidth = scrollClip.bounds.width
        guard clipWidth > 0 else { return }
        var target = offset
        if rect.minX - Self.revealMargin < offset {
            target = max(0, rect.minX - Self.revealMargin)
        } else if rect.maxX + Self.revealMargin > offset + clipWidth {
            target = min(maxOffset, rect.maxX + Self.revealMargin - clipWidth)
        }
        animate(to: target)
    }

    enum StepDirection { case left, right }

    /// One cue click = the nearest still-hidden chip on that side scrolled
    /// fully into view.
    private func step(_ direction: StepDirection) {
        let clipWidth = scrollClip.bounds.width
        guard clipWidth > 0 else { return }
        switch direction {
        case .left:
            guard let chip = chipFrames.last(where: { $0.minX < offset - 0.5 }) else {
                animate(to: 0)
                return
            }
            animate(to: max(0, chip.minX - Self.revealMargin))
        case .right:
            guard let chip = chipFrames.first(where: { $0.maxX > offset + clipWidth + 0.5 }) else {
                animate(to: maxOffset)
                return
            }
            animate(to: min(maxOffset, chip.maxX + Self.revealMargin - clipWidth))
        }
    }

    private func animate(to target: CGFloat) {
        guard target != offset else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.allowsImplicitAnimation = true
            offset = target
            scrollClip.layoutSubtreeIfNeeded()
        }
    }

    // MARK: Native band behavior

    /// Points not over actual strip content go to whatever the window shows
    /// under the band, as if the strip were not there, so the empty band
    /// keeps native window-drag. (Double-click-to-zoom no longer depends on
    /// this: TitleBandDoubleClick owns it, because AppKit's own zoom was
    /// gated on a stale private drag region however the hit landed.)
    ///
    /// Returning nil is not enough: the claim stretches AppKit's accessory
    /// clip view over the whole band, and a nil here makes that clip view the
    /// target. AppKit zooms for a double-click there only most of the time:
    /// once the window had been tiled to a half or quarter of the screen it
    /// cannot fit (its 900 pt minimum is wider than half of a 1470 pt
    /// display), double-clicks on the band did nothing at all, either way,
    /// until Window ▸ Move & Resize ▸ Return to Previous Size. Measured on
    /// macOS 27 in a bare SwiftUI window: the same claim reproduced it, and
    /// handing the point to the content view under the band (the target in
    /// a window without the strip) cured it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        // While a modal panel dims the window (⌘K / ⌘N / ⌘/), route clicks on
        // the dimmed strip to the backdrop beneath so clicking a dimmed chip
        // or close button dismisses the panel instead of mutating tabs.
        if appModel?.panelPresented == true { return contentBeneath(point) }
        guard let result = super.hitTest(point) else { return nil }
        if result === self || result === scrollClip { return contentBeneath(point) }
        return result
    }

    /// The window content's hit at a point given in this view's superview's
    /// coordinates. The titlebar is not inside the content view, so this
    /// never comes back here.
    private func contentBeneath(_ point: NSPoint) -> NSView? {
        guard let superview, let content = window?.contentView, let frame = content.superview else { return nil }
        return content.hitTest(frame.convert(superview.convert(point, to: nil), from: nil))
    }
}

/// A view held without keeping it alive, for observation lists.
private struct WeakView {
    weak var view: NSView?
}
