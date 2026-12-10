import AppKit
import SwiftUI
import TempleCore

/// Builds the AppKit `NSMenu` shared by every `+` new-session button — the
/// sidebar's per-project `+` and the tab strip's.
///
/// Built directly with `NSMenu` rather than SwiftUI's `Menu`: on macOS 26/27
/// SwiftUI `Menu` silently drops custom `Image(nsImage:)` icons inside `Label`,
/// leaving text-only rows without even an icon column. `NSMenuItem.image` with
/// `preferredImageVisibility = .visible` (macOS 27+) always renders the agent
/// marks reliably.
///
/// Both `+` controls already sit inside a project, so the only open question is
/// which agent, and that is all a row says. Three things follow from that:
///
/// - The agent's own mark leads the row, not another `plus`. The `+` you clicked
///   already said "new"; repeating it gave two rows that differed by one word in
///   the middle, where the eye lands last.
/// - The default agent comes first and shows `⌘T`, the next `⌥⌘T`, so the menu
///   teaches the keyboard path that makes it unnecessary. The hints appear only
///   where they are true: both start a session in the *active* project, so a `+`
///   on some other project's row shows no shortcut.
/// - An agent we have *proof* won't launch is disabled and says which kind of
///   proof. Only a failure can be proven (AGENTS.md), so there is deliberately
///   no tick, badge or reassurance on the agent that looks fine.
@MainActor
enum NewSessionMenuBuilder {
    /// Captures the exact `(project, agent)` pair a menu item was built for so
    /// a tab/project switch while AppKit tracks the menu cannot retarget it.
    final class ItemPayload: NSObject {
        let project: ProjectKey
        let agent: Agent
        init(project: ProjectKey, agent: Agent) {
            self.project = project
            self.agent = agent
        }
    }

    static func menu(
        for project: ProjectKey,
        model: AppModel,
        target: AnyObject?,
        action: Selector
    ) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(.sectionHeader(title: "New session"))
        for agent in model.agents(on: project.host) {
            // The project's own host answers, never this Mac's toolchain for
            // another machine.
            let availability = model.hostRegistry.entry(for: project.host)?.launcher.availability(agent)
                ?? .unavailable(reason: "no launcher for \(project.host.displayName)")
            let title: String
            switch availability {
            case .available:
                title = agent.displayName
            case .unavailable(let reason):
                title = "\(agent.displayName) — \(reason)"
            }
            let shortcut = keyEquivalent(for: agent, project: project, model: model)
            let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut.key)
            item.keyEquivalentModifierMask = shortcut.modifiers
            item.target = target
            item.representedObject = ItemPayload(project: project, agent: agent)
            item.isEnabled = (availability == .available)
            item.image = AgentIcon.menuImage(for: agent)
                ?? NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
            // macOS 27 hides NSMenuItem images by default unless opted into `.visible`.
            // Agent marks identify which agent each row launches, so always show them.
            if #available(macOS 27.0, *) {
                item.preferredImageVisibility = .visible
            }
            menu.addItem(item)
        }
        return menu
    }

    /// `⌘T` / `⌥⌘T` are only the truth in the *active* project.
    private static func keyEquivalent(
        for agent: Agent,
        project: ProjectKey,
        model: AppModel
    ) -> (key: String, modifiers: NSEvent.ModifierFlags) {
        guard project == model.openSessions.activeProjectKey else { return ("", []) }
        switch model.newSessionKey(for: agent, on: project.host) {
        case .primary: return ("t", [.command])
        case .alternate: return ("t", [.command, .option])
        case nil: return ("", [])
        }
    }
}

/// AppKit button that pops up the `+` new-session `NSMenu` on mouse-down
/// (matching native menu press-drag-release and click-release behavior).
struct NewSessionMenuButton: NSViewRepresentable {
    let model: AppModel
    let project: ProjectKey
    let image: NSImage
    let tint: NSColor
    let circularHitTest: Bool
    let trailingAligned: Bool
    let accessibilityTitle: String
    var suppressSidebarProjectScroll = false
    /// Called after the menu finishes tracking with the pointer position in the
    /// button's local coordinates (if inside a window) and the button's bounds,
    /// so each caller can reconcile hover against its exact hit region.
    let onMenuClosed: (_ localPointer: NSPoint?, _ buttonBounds: NSRect) -> Void

    func makeNSView(context: Context) -> MenuButton {
        let button = MenuButton()
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.focusRingType = .none
        (button.cell as? NSButtonCell)?.highlightsBy = []
        button.sendAction(on: .leftMouseDown)
        button.target = context.coordinator
        button.action = #selector(Coordinator.popUp(_:))
        button.setAccessibilityRole(.menuButton)
        apply(to: button)
        return button
    }

    func updateNSView(_ button: MenuButton, context: Context) {
        context.coordinator.model = model
        context.coordinator.project = project
        context.coordinator.trailingAligned = trailingAligned
        context.coordinator.suppressSidebarProjectScroll = suppressSidebarProjectScroll
        context.coordinator.onMenuClosed = onMenuClosed
        apply(to: button)
    }

    private func apply(to button: MenuButton) {
        button.image = image
        button.contentTintColor = tint
        button.circularHitTest = circularHitTest
        button.setAccessibilityTitle(accessibilityTitle)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            model: model,
            project: project,
            trailingAligned: trailingAligned,
            suppressSidebarProjectScroll: suppressSidebarProjectScroll,
            onMenuClosed: onMenuClosed
        )
    }

    final class MenuButton: NSButton {
        var circularHitTest = false

        /// Zero alignment insets so SwiftUI places the button's exact frame
        /// inside the 30pt hover circle rather than shifting it vertically by
        /// AppKit's default button alignment rect insets.
        override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsetsZero }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard circularHitTest else { return super.hitTest(point) }
            let local = convert(point, from: superview)
            let radius = TabStripTrailingCluster.hoverDiameter / 2
            guard hypot(local.x - bounds.midX, local.y - bounds.midY) <= radius else { return nil }
            return super.hitTest(point)
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        var model: AppModel
        var project: ProjectKey
        var trailingAligned: Bool
        var suppressSidebarProjectScroll: Bool
        var onMenuClosed: (_ localPointer: NSPoint?, _ buttonBounds: NSRect) -> Void

        init(
            model: AppModel,
            project: ProjectKey,
            trailingAligned: Bool,
            suppressSidebarProjectScroll: Bool,
            onMenuClosed: @escaping (_ localPointer: NSPoint?, _ buttonBounds: NSRect) -> Void
        ) {
            self.model = model
            self.project = project
            self.trailingAligned = trailingAligned
            self.suppressSidebarProjectScroll = suppressSidebarProjectScroll
            self.onMenuClosed = onMenuClosed
        }

        @objc func popUp(_ sender: NSButton) {
            let menu = NewSessionMenuBuilder.menu(
                for: project,
                model: model,
                target: self,
                action: #selector(pickAgent(_:))
            )
            let x = trailingAligned ? sender.bounds.maxX - menu.size.width : 0
            let anchor = NSPoint(x: x, y: sender.bounds.maxY + 4)
            menu.popUp(positioning: nil, at: anchor, in: sender)
            // NSMenu tracking swallows mouse-exit; hand the live pointer
            // location back so callers reconcile hover against their true shape.
            let localPointer = sender.window.map {
                sender.convert($0.mouseLocationOutsideOfEventStream, from: nil)
            }
            onMenuClosed(localPointer, sender.bounds)
        }

        @objc private func pickAgent(_ sender: NSMenuItem) {
            guard !model.openSessions.isQuitting,
                  let payload = sender.representedObject as? NewSessionMenuBuilder.ItemPayload else { return }
            let availability = model.hostRegistry.entry(for: payload.project.host)?
                .launcher.availability(payload.agent)
            guard availability == .available else { return }
            if suppressSidebarProjectScroll {
                model.withoutSidebarProjectScroll {
                    model.openSessions.newSession(agent: payload.agent, project: payload.project)
                }
            } else {
                model.openSessions.newSession(agent: payload.agent, project: payload.project)
            }
        }
    }
}
