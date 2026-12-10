import AppKit
import SwiftUI
import XCTest
@testable import TempleUI
import TempleCore

/// The layout bugs of the 2026-12 UX audit, pinned where they can be measured:
/// a status slot that collapsed when empty (History's project column jumped),
/// a flexible frame that took a label's whole cap (⌘K, ⌃⇥ and the launcher cut
/// titles off beside empty space), and the window-level overlays that centred
/// on the window instead of the detail pane (⌘/ off to one side, ⌘P across
/// the sidebar's edge).
@MainActor
final class UXAuditLayoutTests: XCTestCase {

    // MARK: Measuring

    /// Frames reported by the views under test, by name, in the window's
    /// SwiftUI coordinates.
    private final class Frames {
        var byName: [String: CGRect] = [:]
    }

    private struct Report: ViewModifier {
        let name: String
        let frames: Frames

        func body(content: Content) -> some View {
            content.background(GeometryReader { geo in
                Color.clear
                    .onAppear { frames.byName[name] = geo.frame(in: .global) }
                    .onChange(of: geo.frame(in: .global)) { _, frame in frames.byName[name] = frame }
            })
        }
    }

    private func render<V: View>(_ view: V, width: CGFloat = 400) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: width, height: 200))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        return window
    }

    // MARK: FixedSlot (History's status column, ⌘K's and ⌃⇥'s dot slot)

    /// The row shape History uses: title, project, then a status slot that
    /// is empty on most rows.
    private struct SlotRow: View {
        let filled: Bool
        let fixedSlot: Bool
        let frames: Frames

        var body: some View {
            HStack(spacing: 10) {
                Text("title").frame(maxWidth: .infinity, alignment: .leading)
                Text("project").modifier(Report(name: "project-\(filled)", frames: frames))
                if fixedSlot {
                    FixedSlot(width: 56) { status }
                } else {
                    status.frame(width: 56, alignment: .trailing)
                }
            }
        }

        @ViewBuilder
        private var status: some View {
            if filled { Circle().frame(width: 8, height: 8) }
        }
    }

    private func projectMaxX(filled: Bool, fixedSlot: Bool) -> CGFloat? {
        let frames = Frames()
        let window = render(SlotRow(filled: filled, fixedSlot: fixedSlot, frames: frames))
        defer { window.close() }
        return frames.byName["project-\(filled)"]?.maxX
    }

    /// The root cause, measured: a frame around a `@ViewBuilder` that draws
    /// nothing is dropped with it, so the column moves on exactly those rows.
    func testAFrameAroundAnEmptyBuilderCollapsesTheColumn() throws {
        let empty = try XCTUnwrap(projectMaxX(filled: false, fixedSlot: false))
        let filled = try XCTUnwrap(projectMaxX(filled: true, fixedSlot: false))
        XCTAssertGreaterThan(empty - filled, 50,
                             "with a plain frame, an empty status slot closes up (the bug FixedSlot fixes)")
    }

    func testAFixedSlotKeepsTheColumnWhetherOrNotItShowsAnything() throws {
        let empty = try XCTUnwrap(projectMaxX(filled: false, fixedSlot: true))
        let filled = try XCTUnwrap(projectMaxX(filled: true, fixedSlot: true))
        XCTAssertEqual(empty, filled, accuracy: 0.5, "the project column is one column on every row")
    }

    func testAnEmptyFixedSlotIsItsWidth() {
        let host = NSHostingView(rootView: FixedSlot(width: 56, height: 10) { EmptyView() })
        XCTAssertEqual(host.fittingSize.width, 56, accuracy: 0.5)
    }

    // MARK: TitleMetaLayout (⌘K, ⌃⇥, the launcher's Continue rows)

    func testALongTitleGetsEveryPointAShortLabelDoesNotNeed() {
        let split = TitleMetaLayout.widths(available: 500, titleIdeal: 900, metaIdeal: 60, metaCap: 260, spacing: 12)
        XCTAssertEqual(split.meta, 60, "the label takes its natural width, not its cap")
        XCTAssertEqual(split.title, 428, "the title gets the rest")
    }

    func testTwoLongTextsCutTheLabelAtItsCap() {
        let split = TitleMetaLayout.widths(available: 500, titleIdeal: 900, metaIdeal: 400, metaCap: 260, spacing: 12)
        XCTAssertEqual(split.meta, 260)
        XCTAssertEqual(split.title, 228)
    }

    func testAShortTitleLeavesALongLabelWhole() {
        let split = TitleMetaLayout.widths(available: 500, titleIdeal: 100, metaIdeal: 340, metaCap: 260, spacing: 12)
        XCTAssertEqual(split.meta, 340, "past its cap while the title leaves the room")
        XCTAssertEqual(split.title, 100)
    }

    func testNoLabelLeavesTheTitleTheWholeLine() {
        let split = TitleMetaLayout.widths(available: 500, titleIdeal: 900, metaIdeal: 0, metaCap: 260, spacing: 12)
        XCTAssertEqual(split.meta, 0)
        XCTAssertEqual(split.title, 500, "no spacing is held for a label that isn't there")
    }

    func testNothingIsNegativeInATinyRow() {
        let split = TitleMetaLayout.widths(available: 4, titleIdeal: 900, metaIdeal: 300, metaCap: 260, spacing: 12)
        XCTAssertGreaterThanOrEqual(split.title, 0)
        XCTAssertGreaterThanOrEqual(split.meta, 0)
    }

    /// In a real row: the title ends right where the label begins, less the
    /// spacing, however short the label (the bug left ~200 pt between them).
    func testInARowTheTitleRunsUpToTheLabel() throws {
        let frames = Frames()
        let title = String(repeating: "a long session title ", count: 10)
        let window = render(
            TitleMetaLayout(spacing: 12, metaCap: 260) {
                Text(title).lineLimit(1).modifier(Report(name: "title", frames: frames))
                Text("api").lineLimit(1).modifier(Report(name: "meta", frames: frames))
            }, width: 400)
        defer { window.close() }
        let titleFrame = try XCTUnwrap(frames.byName["title"])
        let metaFrame = try XCTUnwrap(frames.byName["meta"])
        XCTAssertEqual(metaFrame.maxX, 400, accuracy: 0.5, "the label sits at the trailing edge")
        // A truncated Text ends on its last whole glyph, a few points short
        // of what it was offered; the bug left ~200 pt.
        let gap = metaFrame.minX - titleFrame.maxX
        XCTAssertGreaterThanOrEqual(gap, 11.5, "the spacing is kept")
        XCTAssertLessThan(gap, 24, "the title runs up to the label")
    }

    /// An ideal-size query gets a finite, natural answer: the layout never
    /// reports an infinite width up a stack (or a split view).
    func testAnUnboundedOfferGetsTheNaturalWidth() {
        let host = NSHostingView(rootView: TitleMetaLayout(metaCap: 260) {
            Text("title")
            Text("project")
        })
        XCTAssertTrue(host.fittingSize.width.isFinite)
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertLessThan(host.fittingSize.width, 200)
    }

    /// Offered a tall slot (a row in a VStack is offered the stack's
    /// height), it is one line tall: answering with the offer spread the
    /// launcher's Continue rows down the page.
    func testATallOfferGetsOneLine() throws {
        let frames = Frames()
        let window = render(
            VStack(spacing: 0) {
                TitleMetaLayout(metaCap: 260) {
                    Text("first").lineLimit(1)
                    Text("api").lineLimit(1)
                }
                .modifier(Report(name: "row", frames: frames))
                Spacer()
            }, width: 400)
        defer { window.close() }
        let row = try XCTUnwrap(frames.byName["row"])
        XCTAssertLessThan(row.height, 30, "one line, not the stack's height")
    }

    // MARK: Overlays centred on the detail pane (⌘/, ⌘P)

    func testACardCentresOverThePaneWhenItFitsThere() {
        // 1512 pt window, 280 pt sidebar, ⌘/'s 852 pt card.
        let leading = PaneLayout.cardLeading(windowWidth: 1512, sidebarWidth: 280, cardWidth: 852, margin: 24)
        XCTAssertEqual(leading + 852 / 2, 280 + (1512 - 280) / 2, accuracy: 0.5, "centred over the pane")
    }

    func testACardTooWideForThePaneKeepsTheWindowsMargins() {
        let leading = PaneLayout.cardLeading(windowWidth: 1000, sidebarWidth: 280, cardWidth: 852, margin: 24)
        XCTAssertGreaterThanOrEqual(leading, 24)
        XCTAssertLessThanOrEqual(leading + 852, 1000 - 24 + 0.5, "never past the window's margin")
        XCTAssertEqual(leading, 1000 - 24 - 852, accuracy: 0.5, "as near the pane's centre as the margin allows")
    }

    func testWithTheSidebarHiddenACardCentresOnTheWindow() {
        let leading = PaneLayout.cardLeading(windowWidth: 1200, sidebarWidth: 0, cardWidth: 852, margin: 24)
        XCTAssertEqual(leading, (1200 - 852) / 2, accuracy: 0.5)
    }

    func testACardWiderThanTheWindowCentresOnIt() {
        let leading = PaneLayout.cardLeading(windowWidth: 860, sidebarWidth: 280, cardWidth: 852, margin: 24)
        XCTAssertEqual(leading, 4, accuracy: 0.5)
    }

    /// ⌘P's row is bounded by the pane, so it can never cross the sidebar's
    /// edge (sized to the window, it did by ~6 pt).
    func testTheProjectSwitcherStaysInThePane() {
        let room = PaneLayout.room(windowWidth: 1512, sidebarWidth: 280,
                                   minimumRoom: ProjectSwitcherHUD.minimumRoom,
                                   margin: ProjectSwitcherHUD.windowMargin)
        XCTAssertEqual(room.leading, 280)
        XCTAssertEqual(room.width, 1512 - 280)
        // The widest panel, centred in the room, keeps the margin from the sidebar.
        let panelLeading = room.leading + (room.width - room.maxWidth) / 2
        XCTAssertGreaterThanOrEqual(panelLeading, 280 + ProjectSwitcherHUD.windowMargin - 0.5)
        XCTAssertLessThanOrEqual(panelLeading + room.maxWidth, 1512 - ProjectSwitcherHUD.windowMargin + 0.5)
    }

    func testAPaneTooNarrowForTheRowFallsBackToTheWindow() {
        let room = PaneLayout.room(windowWidth: 560, sidebarWidth: 280,
                                   minimumRoom: ProjectSwitcherHUD.minimumRoom,
                                   margin: ProjectSwitcherHUD.windowMargin)
        XCTAssertEqual(room.leading, 0)
        XCTAssertEqual(room.width, 560)
        XCTAssertEqual(room.maxWidth, 560 - 2 * ProjectSwitcherHUD.windowMargin)
    }

    func testThePaneLayoutIgnoresSubPointJitter() {
        let layout = PaneLayout()
        layout.record(sidebarWidth: 280)
        var changes = 0
        let cancel = layout.objectWillChange.sink { changes += 1 }
        layout.record(sidebarWidth: 280.2)
        XCTAssertEqual(changes, 0)
        layout.record(sidebarWidth: 300)
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(layout.sidebarWidth, 300)
        cancel.cancel()
    }

    // MARK: Usage meter tooltip

    func testTheHeadlineNamesItsMostUsedWindow() {
        XCTAssertEqual(UsageMeterModel.mostUsed([("5-hour", 23), ("weekly", 41)]), "weekly")
        XCTAssertEqual(UsageMeterModel.mostUsed([("5-hour", 90), ("weekly", nil)]), "5-hour")
        XCTAssertNil(UsageMeterModel.mostUsed([("5-hour", nil), ("weekly", nil)]))
    }

    func testHeadlineHelpNamesAntigravityGroupWhenMultipleGroupsExist() {
        let gemini = GeminiUsage(
            groups: [
                GeminiQuotaGroup(name: "Gemini Models",
                                 fiveHour: UsageWindow(pct: 20),
                                 weekly: UsageWindow(pct: 35)),
                GeminiQuotaGroup(name: "Claude and GPT models",
                                 fiveHour: UsageWindow(pct: 50),
                                 weekly: UsageWindow(pct: 72)),
            ]
        )
        let help = UsageMeterModel.headlineHelp(claude: nil, codex: nil, gemini: gemini) ?? ""
        XCTAssertTrue(help.contains("Antigravity (Claude and GPT models): 72% of weekly limit used"), help)
        XCTAssertTrue(help.hasSuffix("Click to see all limits."), help)
    }

    // MARK: Palette height budget & Return verb

    func testCommandPaletteBudgetKeepsFooterInside600ptWindow() {
        // 600pt window with 15% top anchor leaves 486pt after a 24pt bottom margin.
        let budget = CommandPaletteView.listHeightBudget(maxHeight: 486, pinnedHistoryRow: true)
        // Reserved chrome (96) + pinned History row (55) + list budget must stay <= 486.
        XCTAssertLessThanOrEqual(budget + 96 + 55, 486)
        XCTAssertGreaterThan(budget, 200)
    }

    func testCommandPaletteFooterReflectsSelectedCommandOutsideCommandMode() {
        XCTAssertTrue(CommandPaletteView.footerHint(commandMode: false, commandSelected: false).contains("↩ to open"))
        XCTAssertTrue(CommandPaletteView.footerHint(commandMode: false, commandSelected: true).contains("↩ to run"))
        XCTAssertTrue(CommandPaletteView.footerHint(commandMode: true, commandSelected: true).contains("↩ to run"))
        XCTAssertFalse(CommandPaletteView.footerHint(commandMode: true, commandSelected: true).contains("> for commands"))
    }

    func testOverlayTopInsetAdaptsFromLaptopTopAnchorToMonitorCenter() {
        // Laptop-height windows (<= 960 pt) stay Spotlight top-anchored at 15%.
        XCTAssertEqual(PaneLayout.overlayTopInset(windowHeight: 600), 90, accuracy: 0.5)
        XCTAssertEqual(PaneLayout.overlayTopInset(windowHeight: 949), 949 * 0.15, accuracy: 0.5)
        XCTAssertEqual(PaneLayout.overlayTopInset(windowHeight: 960), 960 * 0.15, accuracy: 0.5)

        // Tall monitor windows (>= 1260 pt) vertically centre a typical 440 pt panel.
        XCTAssertEqual(PaneLayout.overlayTopInset(windowHeight: 1260), (1260 - 440) / 2, accuracy: 0.5)
        let monitorTop = PaneLayout.overlayTopInset(windowHeight: 1400)
        XCTAssertEqual(monitorTop, (1400 - 440) / 2, accuracy: 0.5)

        // Mid-size (e.g. 16" MBP) blends smoothly between top-anchored and centred.
        let midTop = PaneLayout.overlayTopInset(windowHeight: 1080)
        XCTAssertGreaterThan(midTop, 1080 * 0.15)
        XCTAssertLessThan(midTop, (1080 - 440) / 2)
    }

    @MainActor
    func testCanShowInHistoryRefusesRemovedRemoteHost() throws {
        let database = try TempleDB.inMemory()
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
            overlay: SessionOverlayStore(db: database)
        )
        XCTAssertTrue(model.canShowInHistory(host: .local))
        let removedHost = HostID(rawValue: "removed-box")
        XCTAssertFalse(model.canShowInHistory(host: removedHost))
        model.showInHistory(SessionKey(id: "sess-1", host: removedHost))
        XCTAssertEqual(model.history.page, HistoryPage.thisMac, "must not strand History on a removed host's page")
    }

    @MainActor
    func testTabSwitcherScrollOriginDoesNotJerkOnFirstStep() throws {
        let database = try TempleDB.inMemory()
        var rows: [Session] = []
        for i in 0..<14 {
            rows.append(Fixture.row("tab-\(i)", project: "/work/p\(i % 3)", title: "Session \(i)", updated: Double(100 - i)))
        }
        Fixture.join(rows, to: database)
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
            overlay: SessionOverlayStore(db: database)
        )
        for row in rows {
            model.openSessions.openSession(row)
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1512, height: 949),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        let root = NSHostingView(rootView: RootView().environmentObject(model).frame(width: 1512, height: 949))
        window.contentView = root
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))

        func findSwitcherScrollView(in view: NSView) -> NSScrollView? {
            if let sv = view as? NSScrollView, abs(sv.frame.width - TabSwitcherHUD.width) < 2 {
                return sv
            }
            for sub in view.subviews {
                if let found = findSwitcherScrollView(in: sub) { return found }
            }
            return nil
        }

        model.advanceTabSwitcher(by: 1)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let sv = try XCTUnwrap(findSwitcherScrollView(in: root))
        XCTAssertEqual(sv.documentVisibleRect.origin.y, 0, accuracy: 0.5,
                       "scroll view must start flush at y=0 (scaleEffect shifted it +4 pt)")

        model.advanceTabSwitcher(by: 1)
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(sv.documentVisibleRect.origin.y, 0, accuracy: 0.5,
                       "first ⌃⇥ step must not jerk the scroll origin")
    }

    @MainActor
    func testProjectSwitchRevealsProjectInOpenSidebarAndSkipsSidebarClicks() throws {
        let database = try TempleDB.inMemory()
        let rowA = Fixture.row("s-a", project: "/work/alpha", title: "Alpha", updated: 200)
        let rowB = Fixture.row("s-b", project: "/work/beta", title: "Beta", updated: 100)
        Fixture.join([rowA, rowB], to: database)
        let model = AppModel(
            surfaceFactory: FakeTerminalSurfaceFactory(),
            engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
            database: database,
            settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
            overlay: SessionOverlayStore(db: database)
        )
        let projA = ProjectKey(host: .local, path: "/work/alpha")
        let projB = ProjectKey(host: .local, path: "/work/beta")

        model.openSessions.openSession(rowA)
        model.openSessions.openSession(rowB)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal?.project, projB)

        // Switching projects externally (e.g. ⌘P / titlebar menu) with sidebar open emits a reveal.
        let beforeSwitch = model.sidebarProjectReveal
        model.openSessions.activateProject(projA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal?.project, projA)
        XCTAssertNotEqual(model.sidebarProjectReveal, beforeSwitch)

        // Clicking a row inside the sidebar suppresses auto-scroll so the list stays under the pointer.
        let beforeSidebarClick = model.sidebarProjectReveal
        model.withoutSidebarProjectScroll {
            model.openSessions.openSession(rowB)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal, beforeSidebarClick,
                       "sidebar-originated click must not yank the sidebar scroll position")

        // A later external switch still reveals (suppression does not leak).
        model.openSessions.activateProject(projA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal?.project, projA)

        // With sidebar hidden, switching projects neither reveals nor opens the sidebar.
        model.sidebarVisibility = .detailOnly
        let whileHidden = model.sidebarProjectReveal
        model.openSessions.activateProject(projB)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal, whileHidden)
        XCTAssertTrue(model.sidebarVisibility.isSidebarHidden)

        // With sidebar search active, switching projects leaves the search scroll alone.
        model.sidebarVisibility = .all
        model.searchText = "alpha"
        let whileSearching = model.sidebarProjectReveal
        model.openSessions.activateProject(projA)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(model.sidebarProjectReveal, whileSearching)
    }
}
