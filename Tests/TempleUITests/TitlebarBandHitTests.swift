import AppKit
import SwiftUI
import XCTest
@testable import TempleUI
import TempleCore

/// The tab strip in a real titled window's title bar: a click on the empty
/// band goes to the window content under it (as in a window without the
/// strip, where AppKit's double-click-to-zoom works reliably), and a click
/// on a chip goes to the chip.
@MainActor
final class TitlebarBandHitTests: XCTestCase {
    /// Stands in for the split view under the band.
    private final class Content: NSView {}

    private func pump(until done: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !done(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    func testAnEmptyBandClickGoesToTheContentAndAChipClickToTheChip() throws {
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                             engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                             database: try TempleDB.inMemory(),
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        model.history.catalog = { AsyncStream { $0.finish() } }
        model.openSessions.openHistory()         // one chip in the strip

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.toolbar = NSToolbar(identifier: "test")
        let content = Content()
        window.contentView = content
        let strip = TabStripContainerView(model: model)
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = strip
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
        strip.detailMinX = 280

        // The claim and SwiftUI's chip layout both land on layout passes.
        // The chips row is the hosting view inside the scrolling clip; the
        // pinned project switcher and the `+` sit directly in the strip.
        let chip: () -> NSView? = {
            self.descendants(of: strip).first {
                $0 is NSHostingView<AnyView> && $0.superview !== strip && $0.frame.width > 20
            }
        }
        pump {
            window.layoutIfNeeded()
            return strip.hasClaimedBand && chip() != nil
        }
        XCTAssertTrue(strip.hasClaimedBand, "the strip spans the band")
        let host = try XCTUnwrap(chip(), "SwiftUI laid out no chip")
        XCTAssertTrue(host.superview?.superview === strip, "the chips row, inside the scrolling clip")
        let clip = try XCTUnwrap(strip.superview)

        // Empty band: right of every chip, left of the trailing cluster.
        let empty = clip.convert(NSPoint(x: strip.bounds.midX, y: strip.bounds.midY), from: strip)
        XCTAssertFalse(host.convert(host.bounds, to: clip).contains(empty), "the probe point is off the chip")
        let emptyHit = strip.hitTest(empty)
        XCTAssertTrue(emptyHit === content, "the empty band hands the click to the content beneath, got \(String(describing: emptyHit))")

        // On the History chip (the row's only one, at its leading edge):
        // the chip takes it.
        let onChip = clip.convert(NSPoint(x: host.bounds.minX + 20, y: host.bounds.midY), from: host)
        let chipHit = try XCTUnwrap(strip.hitTest(onChip), "a chip click must not fall through")
        XCTAssertTrue(chipHit === host || chipHit.isDescendant(of: host), "got \(chipHit)")

        // While a modal panel is up (⌘K / ⌘N / ⌘/), clicking a chip hands off
        // to the content beneath (the panel's OverlayBackdrop).
        model.commandPalettePresented = true
        let panelHit = strip.hitTest(onChip)
        XCTAssertTrue(panelHit === content, "strip must route clicks to backdrop while a panel is open, got \(String(describing: panelHit))")
        model.commandPalettePresented = false
    }

    /// The title bar's + lights over its round highlight only, not the
    /// corners of the square around it (Mentes 9cd57d57, item 3).
    func testThePlusLightsOverItsCircleOnly() {
        let d = TabStripTrailingCluster.hoverDiameter
        XCTAssertTrue(TabStripTrailingCluster.isOverCircle(CGPoint(x: d / 2, y: d / 2)))
        XCTAssertTrue(TabStripTrailingCluster.isOverCircle(CGPoint(x: 1, y: d / 2)), "the edge's midpoint")
        for corner in [CGPoint(x: 1, y: 1), CGPoint(x: d - 1, y: 1), CGPoint(x: 1, y: d - 1), CGPoint(x: d - 1, y: d - 1)] {
            XCTAssertFalse(TabStripTrailingCluster.isOverCircle(corner), "\(corner)")
        }
    }

    /// Every agent mark for the `+` menu rasterizes to a 14pt @2x bitmap with
    /// non-empty pixels, keeping template tinting for Codex only.
    func testAgentMenuImagesAreRasterized14ptIcons() throws {
        for agent in Agent.allCases {
            let image = try XCTUnwrap(AgentIcon.menuImage(for: agent), "missing menu icon for \(agent)")
            XCTAssertEqual(image.size, NSSize(width: 14, height: 14))
            XCTAssertEqual(image.isTemplate, agent == .codex)
            let rep = try XCTUnwrap(image.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(rep.pixelsWide, 28)
            XCTAssertEqual(rep.pixelsHigh, 28)
            XCTAssertEqual(rep.size, NSSize(width: 14, height: 14))
        }
    }

    /// The AppKit `+` new-session menu attaches every agent's icon directly to
    /// `NSMenuItem.image` and scopes `⌘T` / `⌥⌘T` to the active project only.
    func testNewSessionMenuBuilderAttachesAgentIconsAndActiveShortcuts() throws {
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                             engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                             database: try TempleDB.inMemory(),
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        let active = ProjectKey(host: .local, path: NSTemporaryDirectory())
        let other = ProjectKey(host: .local, path: "/tmp/other-project")
        model.openSessions.newSession(agent: .claude, project: active)

        let activeMenu = NewSessionMenuBuilder.menu(for: active, model: model, target: nil, action: #selector(NSObject.description))
        XCTAssertFalse(activeMenu.autoenablesItems)
        XCTAssertTrue(activeMenu.items.first?.isSectionHeader == true)
        XCTAssertEqual(activeMenu.items.first?.title, "New session")

        let agentItems = Array(activeMenu.items.dropFirst())
        let expectedAgents = model.agents(on: .local)
        XCTAssertEqual(agentItems.count, expectedAgents.count)
        for (item, agent) in zip(agentItems, expectedAgents) {
            let payload = try XCTUnwrap(item.representedObject as? NewSessionMenuBuilder.ItemPayload)
            XCTAssertEqual(payload.agent, agent)
            XCTAssertEqual(payload.project, active)
            XCTAssertNotNil(item.image, "every + menu row must carry an icon")
            XCTAssertEqual(item.image?.size, NSSize(width: 14, height: 14))
            if #available(macOS 27.0, *) {
                XCTAssertEqual(item.preferredImageVisibility, .visible,
                               "macOS 27 hides menu images unless preferredImageVisibility is .visible")
            }
        }
        XCTAssertEqual(agentItems[0].keyEquivalent, "t")
        XCTAssertEqual(agentItems[0].keyEquivalentModifierMask, NSEvent.ModifierFlags.command)
        XCTAssertEqual(agentItems[1].keyEquivalent, "t")
        XCTAssertEqual(agentItems[1].keyEquivalentModifierMask, NSEvent.ModifierFlags([.command, .option]))
        if agentItems.count > 2 {
            XCTAssertEqual(agentItems[2].keyEquivalent, "")
        }

        let otherMenu = NewSessionMenuBuilder.menu(for: other, model: model, target: nil, action: #selector(NSObject.description))
        for item in otherMenu.items.dropFirst() {
            let payload = try XCTUnwrap(item.representedObject as? NewSessionMenuBuilder.ItemPayload)
            XCTAssertEqual(payload.project, other)
            XCTAssertEqual(item.keyEquivalent, "", "non-active project + menu must not advertise ⌘T")
            XCTAssertNotNil(item.image)
        }
    }

    /// The titlebar `+` button's hit area aligns with the 30pt drawn circle
    /// (including its bottom edge, which AppKit button alignmentRectInsets
    /// otherwise shifted 3pt upward) and misses the 4 outer corners.
    func testTitlebarPlusButtonHitTestsExact30ptCircleInWindow() throws {
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                             engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                             database: try TempleDB.inMemory(),
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()))
        let project = ProjectKey(host: .local, path: NSTemporaryDirectory())
        let d = TabStripTrailingCluster.hoverDiameter
        let view = NewSessionMenuButton(
            model: model,
            project: project,
            image: TabStripTrailingCluster.plusImage,
            tint: .labelColor,
            circularHitTest: true,
            trailingAligned: true,
            accessibilityTitle: "New session",
            onMenuClosed: { _, _ in }
        )
        .frame(width: d, height: d)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 80),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: d, height: d)
        window.contentView?.addSubview(host)
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()

        let button = try XCTUnwrap(descendants(of: host).first { $0 is NewSessionMenuButton.MenuButton } as? NewSessionMenuButton.MenuButton)
        // Center and all four cardinal points 1pt inside the 30pt circle hit.
        for pt in [
            NSPoint(x: d / 2, y: d / 2),
            NSPoint(x: d / 2, y: 1.5),
            NSPoint(x: d / 2, y: d - 1.5),
            NSPoint(x: 1.5, y: d / 2),
            NSPoint(x: d - 1.5, y: d / 2),
        ] {
            let hit = host.hitTest(pt)
            XCTAssertTrue(hit === button, "expected hit inside 30pt circle at \(pt), got \(String(describing: hit))")
        }
        // All four outer corners of the 30x30 square pass through.
        for corner in [
            NSPoint(x: 1, y: 1),
            NSPoint(x: d - 1, y: 1),
            NSPoint(x: 1, y: d - 1),
            NSPoint(x: d - 1, y: d - 1),
        ] {
            let hit = host.hitTest(corner)
            XCTAssertFalse(hit === button, "corner \(corner) outside circle must not hit button")
        }
    }
}
