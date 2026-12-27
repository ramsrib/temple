import AppKit
import SwiftUI
import XCTest
@testable import TempleUI
import TempleCore

/// The sidebar's rows stay below the title band whatever the detail pane
/// does (Mentes 085c868a). Two layout modifiers in the DETAIL pane shipped
/// a sidebar whose rows sat under the title bar and the traffic lights
/// (AGENTS.md, "The split view's titlebar inset is fragile"):
/// `.fixedSize(horizontal: false, vertical: true)` on a wrapping banner and
/// `.allowsHitTesting` on the overlay panels. Measured here: the banner made
/// SwiftUI size the whole split view to its ideal height (the sidebar's
/// full list, thousands of points), so the window showed its middle.
/// `TempleSplitView` pins the split view to the window's size.
///
/// A real titled window with the app's split view (`TempleSplitView`, as
/// `RootView` builds it), as in TitleBandHeightTests, with each known
/// trigger in the detail pane.
@MainActor
final class SidebarTitlebarInsetTests: XCTestCase {
    private var model: AppModel!

    override func setUp() async throws {
        let database = try TempleDB.inMemory()
        // Enough rows to scroll a 652 pt window's sidebar.
        for index in 1...5 {
            for older in 0..<4 {
                try database.join(sessionID: "s\(index)-\(older)", via: .opened, agent: .claude,
                                  core: SessionCore(directory: "/private/tmp/project-\(index)",
                                                    directorySource: .tab, title: "Session \(index).\(older)",
                                                    lastActiveAt: Date().addingTimeInterval(-Double(60 - (index * 10 - older)) * 60)))
            }
        }
        model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                         engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                         database: database,
                         settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                         hostRegistry: Fixture.hostsWithoutFolderEvidence())
        model.history.catalog = { AsyncStream { $0.finish() } }
    }

    private func pump(_ seconds: TimeInterval = 0.05) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    /// The app's split view with `detail` in the detail pane, in a window
    /// set up as `AppStartup` sets up the real one.
    private func window<Detail: View>(detail: Detail) -> NSWindow {
        let root = TempleSplitView(columnVisibility: .constant(.all)) { detail }
        .environmentObject(model)
        .frame(minWidth: 900, minHeight: 600)
        let controller = NSHostingController(rootView: AnyView(root))
        controller.sceneBridgingOptions = [.toolbars]
        let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 900, height: 652),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.contentViewController = controller
        window.alphaValue = 0
        window.orderFront(nil)
        pump(1.0)
        return window
    }

    /// The sidebar's scroll view: the one on the window's left.
    private func sidebarScrollView(_ window: NSWindow) throws -> NSScrollView {
        let frameView = try XCTUnwrap(window.contentView?.superview)
        let scrollViews = descendants(of: frameView).compactMap { $0 as? NSScrollView }
        return try XCTUnwrap(scrollViews.first { $0.convert($0.bounds, to: nil).minX < 20 && $0.bounds.width < 400 },
                             "the sidebar's scroll view, among \(scrollViews.map { $0.convert($0.bounds, to: nil) })")
    }

    /// Where the sidebar's visible rows can reach, scrolled to the end and
    /// back: never above the band's bottom.
    private func assertRowsStayBelowTheBand(_ state: String, detail: some View,
                                            file: StaticString = #filePath, line: UInt = #line) throws {
        let window = window(detail: detail)
        defer { window.close() }
        let scrollView = try sidebarScrollView(window)
        let bandBottom = window.contentLayoutRect.maxY
        for offset in [CGFloat.greatestFiniteMagnitude, 0] {
            let document = try XCTUnwrap(scrollView.documentView)
            let y = min(offset, max(0, document.frame.height - scrollView.contentView.bounds.height))
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            pump(0.2)
            // What the scroll view shows: its clip view's frame less any
            // content inset, in window coordinates (y up).
            let clip = scrollView.contentView
            var shown = clip.convert(clip.bounds, to: nil)
            shown.size.height -= clip.contentInsets.top
            XCTAssertLessThanOrEqual(shown.maxY, bandBottom + 0.5,
                                     "\(state), scrolled to \(y): rows show up to \(shown.maxY), the band ends at \(bandBottom)",
                                     file: file, line: line)
        }
    }

    func testThePlainSplitViewKeepsTheRowsBelowTheBand() throws {
        try assertRowsStayBelowTheBand("plain", detail: Color.clear)
    }

    /// The launcher's toolchain banner: wrapping text in an HStack.
    func testAWrappingTextInTheDetailPaneLeavesTheSidebarBelowTheBand() throws {
        let banner = VStack {
            HStack(alignment: .top) {
                Image(systemName: "exclamationmark.triangle")
                Text(String(repeating: "A line long enough to wrap in the detail pane. ", count: 8))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
        try assertRowsStayBelowTheBand("fixedSize banner", detail: banner)
    }

    /// The overlay panels' old hit-testing switch.
    func testHitTestingSwitchedOffInTheDetailPaneLeavesTheSidebarBelowTheBand() throws {
        try assertRowsStayBelowTheBand("allowsHitTesting", detail: Color.clear.allowsHitTesting(false))
    }

    /// The redesigned 3-pane History tab (Facet Rail + List + Card Inspector).
    func testHistoryTabViewLeavesTheSidebarBelowTheBand() throws {
        try assertRowsStayBelowTheBand("HistoryTabView", detail: HistoryTabView(history: model.history))
    }
}
