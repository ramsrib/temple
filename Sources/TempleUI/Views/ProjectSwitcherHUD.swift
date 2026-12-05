import SwiftUI
import TempleCore

/// ⌘P — the project switcher, shaped like the macOS app switcher rather than
/// like ⌘K.
///
/// The two are different acts and should not look the same: ⌘K searches hundreds
/// of sessions, so it is a field; you switch between a handful of projects you
/// are already holding in your head, so it is a row of tiles you tab through.
/// Hold ⌘ and tap P to walk, release ⌘ to land — the ⌘⇥ gesture, so one tap
/// bounces to the project you were just in.
struct ProjectSwitcherHUD: View {
    @EnvironmentObject var model: AppModel

    private var projects: [ProjectKey] { model.switchableProjectKeys }

    /// Where you are switching FROM. Most-recently-used order puts it first, and
    /// saying so matters: without it the highlight alone tells you where you would
    /// land but not where you would be leaving.
    private var current: ProjectKey? { model.openSessions.activeProjectKey }

    /// Whether any tile is on another machine: then every tile carries a
    /// machine line ("This Mac" here, the sidebar's name for it) so the
    /// row's baselines stay level and two projects of one name are told
    /// apart; with none, no tile has one and the row looks as it always
    /// did. A blank line here read as something missing (owner, 2026-11-29).
    private var anyRemote: Bool { projects.contains { !$0.host.isLocal } }

    /// Wide enough for a typical project name whole; a longer one, or a
    /// machine name, truncates from the middle on its own line.
    static let tileWidth: CGFloat = 150
    static let tileSpacing: CGFloat = 6
    static let padding: CGFloat = 18
    /// The margin kept between the panel and the window's sides.
    static let windowMargin: CGFloat = 24
    /// Space between the tile's lines of text.
    static let lineGap: CGFloat = 3
    /// How far a 12 pt capital rises above a lowercase letter.
    static let capToXHeight: CGFloat = 2

    /// The widest the panel may be: the window's width less its margins.
    /// More tiles than fit scroll sideways, the selection kept in view.
    var maxWidth: CGFloat = .infinity

    var body: some View {
        let anyRemote = self.anyRemote
        let projects = self.projects
        let rowWidth = CGFloat(projects.count) * Self.tileWidth
            + CGFloat(max(projects.count - 1, 0)) * Self.tileSpacing
        let visibleWidth = Self.visibleWidth(row: rowWidth, room: maxWidth - 2 * Self.padding)
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: Self.tileSpacing) {
                    ForEach(projects, id: \.self) { path in
                        tile(path, selected: path == model.projectSwitcherKeySelection, hostLine: anyRemote)
                            .id(path)
                    }
                }
            }
            .frame(width: visibleWidth)
            .scrollDisabled(rowWidth <= visibleWidth)
            .scrollIndicators(.never)
            // Again whenever what is on screen changes, not only the
            // selection: a narrower window or a project closing under the
            // panel otherwise left the selection off the edge.
            .onAppear { reveal(proxy, width: visibleWidth) }
            .onChange(of: model.projectSwitcherKeySelection) { reveal(proxy, width: visibleWidth) }
            .onChange(of: visibleWidth) { reveal(proxy, width: visibleWidth) }
            .onChange(of: projects) { reveal(proxy, width: visibleWidth) }
        }
        .padding(Self.padding)
        .panelChrome(cornerRadius: 20)
        .fixedSize()
    }

    /// The whole row when it fits. When it doesn't, a width that cuts the
    /// last tile in half: a row that ended on a whole tile looked like every
    /// project, with nothing saying more were off the edge.
    static func visibleWidth(row: CGFloat, room: CGFloat) -> CGFloat {
        guard row > room else { return row }
        let step = tileWidth + tileSpacing
        let whole = max(((room - tileWidth / 2) / step).rounded(.down), 1)
        return whole * step + tileWidth / 2
    }

    /// Scrolls the selection onto a whole-tile slot near the middle, so the
    /// edge still cuts a tile in half: centring it put the cut anywhere
    /// (112 of 150 pt showing at one offset). Near either end the scroll
    /// stops at the row's end, flush there, the half tile on the other side.
    private func reveal(_ proxy: ScrollViewProxy, width: CGFloat) {
        guard let selection = model.projectSwitcherKeySelection else { return }
        proxy.scrollTo(selection, anchor: UnitPoint(x: Self.revealAnchor(visibleWidth: width), y: 0.5))
    }

    /// The anchor that puts a tile's leading edge on the middle slot's: a
    /// tile at unit point x meets the viewport's own x, so its leading edge
    /// lands x * (width - tileWidth) in.
    static func revealAnchor(visibleWidth width: CGFloat) -> CGFloat {
        let step = tileWidth + tileSpacing
        let slots = ((width - tileWidth / 2) / step).rounded(.down)
        guard width > tileWidth, slots >= 1 else { return 0 }
        let middle = ((slots - 1) / 2).rounded(.down)
        return min(middle * step / (width - tileWidth), 1)
    }

    /// The tile's last line: how many tabs the project has open, and on the
    /// project you are leaving, that you are there. "current" read as "now"
    /// or "up to date" and took the count's place; "N sessions" left open
    /// whether it meant open, running, or ever (cold read, 2026-11-29).
    nonisolated static func caption(tabs: Int, isCurrent: Bool) -> String {
        let count = "\(tabs) tab\(tabs == 1 ? "" : "s")"
        guard isCurrent else { return count + " open" }
        return tabs == 0 ? "You're here" : "You're here · \(count) open"
    }

    private func tile(_ path: ProjectKey, selected: Bool, hostLine: Bool) -> some View {
        let tabs = model.openSessions.tabs.filter { $0.kind == .session && $0.projectKey == path }
        let states = tabs.map(\.activity)
        let activity: ActivityState? = states.contains(.needsAttention) ? .needsAttention
            : (states.contains(.running) ? .running : nil)
        let isCurrent = path == current

        return VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: isCurrent ? "folder.fill" : "folder")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(selected ? .primary : .secondary)
                    // Close to the glyph's own height: a taller frame left a
                    // gap under the icon over twice the text's line gaps.
                    .frame(width: 72, height: 44)
                // An agent working (or waiting on you) in a project you are NOT
                // looking at is the whole reason to glance at this list.
                if let activity {
                    ActivityDot(state: activity, size: 9)
                }
            }

            // The name and the machine on lines of their own: one string
            // cut from the middle lost both ("mentes…ersonal"). The count
            // goes in the same evenly spaced block: a wider gap above it
            // read as a missing line.
            VStack(spacing: 0) {
                Text(path.name)
                    .font(.system(size: 14, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if hostLine {
                    Text(ProjectNameLabel.hostTag(path) ?? "This Mac")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.top, Self.lineGap)
                }
                // One caption line for every tile, so the row's baselines
                // stay level. Under the machine line it sits closer by the
                // optical difference: "This Mac" ends on capitals' line and
                // "1 session" starts on lowercase's, so equal spacing
                // measured equal (18 px each) and still looked a line apart.
                Text(Self.caption(tabs: tabs.count, isCurrent: isCurrent))
                    .font(.system(size: 12, weight: isCurrent ? .medium : .regular))
                    .tracking(isCurrent ? 0.4 : 0)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .padding(.top, hostLine ? Self.lineGap - Self.capToXHeight : Self.lineGap)
            }
            .padding(.horizontal, 8)
        }
        .frame(width: Self.tileWidth)
        .padding(.vertical, 14)
        .background(selected ? Palette.selectionFill : Color.clear,
                    in: RoundedRectangle(cornerRadius: 14))
        // The project you are leaving keeps a quiet outline even when the
        // highlight has moved on somewhere else.
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(Color.primary.opacity(isCurrent ? 0.18 : 0), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            model.projectSwitcherKeySelection = path
            model.commitProjectSwitcher()
        }
    }

}
