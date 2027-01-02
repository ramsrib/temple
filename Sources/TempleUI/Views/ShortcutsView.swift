import SwiftUI
import TempleCore

/// ⌘/ — a centered reference card of every keyboard shortcut. Esc or a click
/// outside dismisses (same overlay pattern as the ⌘K palette).
struct ShortcutsView: View {
    private struct Shortcut: Identifiable {
        let keys: String
        let action: String
        var id: String { keys + action }
    }

    /// The agents by name, not "default" and "the other": a line read
    /// alone must say which agent it starts (cold read, docs/copy-review.md).
    var defaultAgent: Agent = .claude
    var otherAgent: Agent = .codex
    /// What ⌘T and ⌥⌘T start in the current project (its host decides).
    var projectAgents: (primary: Agent, alternate: Agent)? = nil

    private var newSessions: [Shortcut] {
        let usual = defaultAgent.displayName, other = otherAgent.displayName
        let here = projectAgents.map { ($0.primary.displayName, $0.alternate.displayName) } ?? (usual, other)
        return [
            .init(keys: "⌘T", action: "New \(here.0) session in the current project"),
            .init(keys: "⌥⌘T", action: "New \(here.1) session in the current project"),
            .init(keys: "⌘N", action: "New \(usual) session in a project you pick"),
            .init(keys: "⌥⌘N", action: "New \(other) session in a project you pick"),
            .init(keys: "⌘O", action: "Open a project folder Temple hasn't seen yet"),
        ]
    }

    private static let tabs: [Shortcut] = [
        .init(keys: "⌘W", action: "Close the current tab (asks first if the agent is working)"),
        .init(keys: "⌘⇧T", action: "Reopen the last closed tab"),
        .init(keys: "⌘⇧[ / ⌘⇧]", action: "Previous / next tab"),
        .init(keys: "⌘1–8", action: "Switch to session 1–8 in the current project"),
        .init(keys: "⌘9", action: "Switch to the current project's last session"),
        .init(keys: "⌃⇥ / ⌃⇧⇥", action: "Last visited tab — hold ⌃ to walk the list, ⇧ reverses"),
    ]

    private static let terminal: [Shortcut] = [
        .init(keys: "⌘-click", action: "Open the link or file path under the pointer"),
        .init(keys: "⌘F", action: "Find in the terminal"),
        .init(keys: "⌘G / ⌘⇧G", action: "Next / previous match (Return / ⇧Return in the find field)"),
    ]

    private static let navigation: [Shortcut] = [
        .init(keys: "⌘⇧H", action: "Go to the home page"),
        .init(keys: "⌘P", action: "Switch project — hold ⌘ and tap P to walk, release to land"),
        .init(keys: "⌥⌘[ / ⌥⌘]", action: "Previous / next project (returns to its last session)"),
        .init(keys: "⌘K / ⌘⇧P", action: "Command palette (open sessions, search sessions, > for commands)"),
        .init(keys: "⌘⇧B", action: "Board: your sessions as cards in columns"),
        .init(keys: "⌘Y", action: "Session history"),
        .init(keys: "⌘⇧Y", action: "Archived sessions, in History"),
        .init(keys: "↑↓", action: "Move through the sidebar"),
        .init(keys: "↩", action: "Open the highlighted session"),
        .init(keys: "⌘B", action: "Toggle the sidebar"),
    ]

    private static let history: [Shortcut] = [
        .init(keys: "⌘F", action: "Search History"),
        .init(keys: "⌘A", action: "Select every row in the list"),
        .init(keys: "⌘I", action: "Import the selection into the sidebar"),
        .init(keys: "⌘C", action: "Copy the selection's resume commands"),
        .init(keys: "⌘⌫", action: "Archive the selection"),
        .init(keys: "⌘Z", action: "Undo an import, archive or restore"),
    ]

    private static let board: [Shortcut] = [
        .init(keys: "⌘F", action: "Find in Board"),
        .init(keys: "↑↓←→", action: "Move between cards"),
        .init(keys: "↩", action: "Open the card's session, or edit a draft"),
        .init(keys: "Space", action: "Preview the card"),
        .init(keys: "⌘⌫", action: "Move to Done: closes the tab, archives the session"),
        .init(keys: "⇥", action: "From a message to its agent, time and button; arrows change them"),
        .init(keys: "⌘↩", action: "Send, schedule or save the message"),
        .init(keys: "⌘Z", action: "Undo a move, a new card or a column change"),
    ]

    private static let app: [Shortcut] = [
        .init(keys: "⌘,", action: "Settings"),
        .init(keys: "⌘R", action: "Refresh History's list; on Settings, check for \(Agent.allCases.map(\.displayName).formatted(.list(type: .and))) again"),
        .init(keys: "⌘/", action: "This panel"),
        .init(keys: "Esc", action: "Dismiss palette / dialogs / find bar"),
        .init(keys: "⌘Q", action: "Hold to quit — closing the window quits too; asks if an agent is working"),
    ]

    /// The tallest the card may be: the window's height less a margin. The
    /// card is about 900 pt tall, and unbounded in a 653 pt window it lost
    /// both ends off the window and grew the window-level stack it floats
    /// in, which pushed the split view (sidebar, History) up under the
    /// traffic lights. Bounded, it keeps its natural height when that fits
    /// and scrolls its sections when it does not.
    var maxHeight: CGFloat = .infinity

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Keyboard Shortcuts")
                .font(.system(size: 16, weight: .semibold))
                .padding([.horizontal, .top], 28)
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    // Two columns, as most Mac apps' shortcut references are
                    // (owner, round 3), balanced: starting and handling tabs on
                    // the left, getting around, the terminal and History on the right.
                    HStack(alignment: .top, spacing: 36) {
                        VStack(alignment: .leading, spacing: 22) {
                            section("New sessions", newSessions)
                            section("Tabs", Self.tabs)
                            section("On the Board", Self.board)
                            section("App", Self.app)
                        }
                        .frame(width: Self.columnWidth)
                        VStack(alignment: .leading, spacing: 22) {
                            section("Navigation", Self.navigation)
                            section("Terminal", Self.terminal)
                            section("On the History tab", Self.history)
                        }
                        .frame(width: Self.columnWidth)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.never)
        }
        .frame(width: Self.cardWidth)
        // A flexible frame clamps the card's ideal height, which is what the
        // panel's hosting view sizes itself by: min(natural, maxHeight), with
        // nothing measured.
        .frame(maxHeight: maxHeight)
        .panelChrome()
    }

    /// One column's width: two of them and the gutters fit Temple's
    /// narrowest window (900 pt) with a margin.
    static let columnWidth: CGFloat = 380
    /// Both columns, the gutter between them and the card's padding.
    static let cardWidth: CGFloat = columnWidth * 2 + 36 + 56

    /// The margin kept between the card and the window's top and bottom.
    static let windowMargin: CGFloat = 24

    private func section(_ title: String, _ shortcuts: [Shortcut]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Text(title.uppercased())
                    .font(.system(size: 10.5, weight: .medium))
                    .tracking(1.3)
                    .foregroundStyle(.secondary)
                Rectangle().fill(Palette.hairline).frame(height: 1)
            }
            .padding(.bottom, 6)
            ForEach(shortcuts) { shortcut in
                HStack(alignment: .firstTextBaseline, spacing: 16) {
                    // Wraps to a second line in the narrower column rather
                    // than squeezing the keys.
                    Text(shortcut.action)
                        .font(.system(size: 13))
                        .foregroundStyle(.primary)
                        .lineLimit(3)
                        // Without it the ⌃⇥ line was given one line's height
                        // and cut off. The AGENTS.md titlebar-inset trap is a
                        // detail-pane one: checked, the sidebar keeps its inset
                        // with this card up (round 3 snapshot).
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    keycaps(shortcut.keys)
                }
                .padding(.vertical, 5)
            }
        }
    }

    /// "⌘⇧[ / ⌘⇧]" → keycap chips with a plain "/" between alternatives.
    private func keycaps(_ keys: String) -> some View {
        HStack(spacing: 4) {
            ForEach(Array(keys.split(separator: " ").enumerated()), id: \.offset) { _, token in
                if token == "/" {
                    Text("/")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                } else {
                    // SF Pro, as a Mac menu draws its key equivalents: in
                    // the monospaced face ⌥⌘[ read as "\⌘[" and ⌘⇧H was
                    // cramped (UX audit, 2026-12).
                    Text(String(token))
                        .font(.system(size: 12, weight: .medium))
                        .tracking(1)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 24)
                        .frame(height: 22)
                        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: Radius.row, style: .continuous)
                            .strokeBorder(Palette.hairline))
                }
            }
        }
        .layoutPriority(1)
    }
}
