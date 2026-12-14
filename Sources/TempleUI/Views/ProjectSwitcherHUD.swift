import SwiftUI
import Combine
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
    static let tileWidth: CGFloat = 132
    static let tileSpacing: CGFloat = 8
    static let padding: CGFloat = 18
    static let verticalPadding: CGFloat = 22
    /// The margin kept between the panel and the window's sides.
    static let windowMargin: CGFloat = 24
    /// The least room worth centring the row over the detail pane for: a
    /// tile and a half beside its padding. Narrower, it uses the window.
    static let minimumRoom: CGFloat = tileWidth * 1.5 + tileSpacing + 2 * padding
    /// Space between the tile's lines of text.
    static let lineGap: CGFloat = 3
    /// How far a 12 pt capital rises above a lowercase letter.
    static let capToXHeight: CGFloat = 2

    /// The widest the panel may be: the window's width less its margins.
    /// More tiles than fit scroll sideways, the selection kept in view.
    var maxWidth: CGFloat = .infinity

    /// The tile at the row's leading edge. Kept between moves so the row
    /// only scrolls when the selection would leave the whole tiles; reset
    /// with each opening, since the panel is built anew.
    @State private var firstVisible = 0

    /// Whether the digits are showing. A quick ⌘P bounce never shows them;
    /// holding the switcher open past `digitDelay` (looking for a project)
    /// fades them in. A digit works either way.
    @State private var digitsShown = false
    static let digitDelay: Duration = .milliseconds(500)

    var body: some View {
        let anyRemote = self.anyRemote
        let projects = self.projects
        let numbered = model.projectSwitcherNumbered
        let rowWidth = CGFloat(projects.count) * Self.tileWidth
            + CGFloat(max(projects.count - 1, 0)) * Self.tileSpacing
        let visibleWidth = Self.visibleWidth(row: rowWidth, room: maxWidth - 2 * Self.padding)
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                HStack(spacing: Self.tileSpacing) {
                    ForEach(projects, id: \.self) { path in
                        tile(path, selected: path == model.projectSwitcherKeySelection, hostLine: anyRemote,
                             number: numbered.firstIndex(of: path).flatMap { $0 == 0 ? nil : $0 },
                             digitsShown: digitsShown && model.projectSwitcherShowsDigits)
                            .id(path)
                    }
                }
            }
            .frame(width: visibleWidth)
            .scrollDisabled(rowWidth <= visibleWidth)
            .scrollClipDisabled(rowWidth <= visibleWidth)
            .scrollIndicators(.never)
            // Again whenever what is on screen changes, not only the
            // selection: a narrower window or a project closing under the
            // panel otherwise left the selection off the edge.
            .onAppear { reveal(proxy, projects: projects, width: visibleWidth, fits: rowWidth <= visibleWidth) }
            .onChange(of: model.projectSwitcherKeySelection) {
                reveal(proxy, projects: projects, width: visibleWidth, fits: rowWidth <= visibleWidth)
            }
            .onChange(of: visibleWidth) {
                reveal(proxy, projects: projects, width: visibleWidth, fits: rowWidth <= visibleWidth)
            }
            .onChange(of: projects) {
                reveal(proxy, projects: projects, width: visibleWidth, fits: rowWidth <= visibleWidth)
            }
        }
        .padding(.horizontal, Self.padding)
        .padding(.vertical, Self.verticalPadding)
        // Keep the tile row symmetrically centred inside the HUD pill (like
        // macOS ⌘⇥) and tuck the hint quietly into the existing bottom margin.
        .overlay(alignment: .bottom) {
            Text(model.switcherArmedByCommand ? "Release ⌘ to switch" : "Press Return to switch")
                .font(.system(size: 10.5))
                .foregroundStyle(Palette.quietText)
                .lineLimit(1)
                .padding(.bottom, 5)
        }
        .hudGlassChrome(cornerRadius: 36)
        .fixedSize()
        .task {
            try? await Task.sleep(for: Self.digitDelay)
            withAnimation(.easeOut(duration: 0.18)) { digitsShown = true }
        }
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

    /// Keeps the selection on a whole tile, scrolling only when it would
    /// leave them, by as little as that takes: the row stands still while
    /// the selection walks it, as a Mac list does. Holding the selection on
    /// the middle slot instead moved the row from the fifth tap on, though
    /// ⌘P's most-recent-first order puts nearly every switch in the first
    /// few tiles (owner, 2026-12-08). Past the last whole tile the row
    /// moves one tile a tap, the half tile at the edge showing what comes
    /// next; at the row's end the scroll stops flush, the cut on the other
    /// side.
    private func reveal(_ proxy: ScrollViewProxy, projects: [ProjectKey], width: CGFloat, fits: Bool) {
        // A row that fits shows from its first tile; forgetting a leading
        // tile from before the window widened keeps the next narrowing
        // from scrolling a tile that is in view.
        if fits { firstVisible = 0; return }
        guard let selection = model.projectSwitcherKeySelection,
              let index = projects.firstIndex(of: selection) else { return }
        let first = Self.firstVisible(keeping: index, from: firstVisible,
                                      slots: Self.wholeSlots(visibleWidth: width), count: projects.count)
        firstVisible = first
        proxy.scrollTo(projects[first], anchor: .leading)
    }

    /// How many whole tiles a visible width shows beside its half tile.
    static func wholeSlots(visibleWidth width: CGFloat) -> Int {
        max(Int(((width - tileWidth / 2) / (tileWidth + tileSpacing)).rounded(.down)), 1)
    }

    /// The leading tile that keeps `selection` among the `slots` whole tiles,
    /// moved as little as possible from `current`. Past `count - slots` the
    /// scroll view stops flush at the row's end, so `current` is first
    /// brought back to that: one kept from a narrower window, or from before
    /// a project closed, names tiles that aren't the ones in view, and the
    /// next step would scroll a tile that was already whole.
    static func firstVisible(keeping selection: Int, from current: Int, slots: Int, count: Int) -> Int {
        let current = min(current, max(count - slots, 0))
        if selection < current { return selection }
        if selection > current + slots - 1 { return selection - (slots - 1) }
        return current
    }

    /// The tile's last line: how many tabs the project has open, the same
    /// on every tile (the switcher lists only projects with tabs open). The
    /// project you are leaving is marked by its filled folder, drawn at full
    /// strength, as the macOS app switcher marks nothing: "You're here" on it was the
    /// longest caption in the row and was cut off (owner, 2026-12-08).
    /// "N sessions" left open whether it meant open, running, or ever
    /// (cold read, 2026-11-29).
    nonisolated static func caption(tabs: Int) -> String {
        "\(tabs) tab\(tabs == 1 ? "" : "s") open"
    }

    private func tile(_ path: ProjectKey, selected: Bool, hostLine: Bool, number: Int?, digitsShown: Bool) -> some View {
        let tabs = model.openSessions.tabs.filter { $0.kind == .session && $0.projectKey == path }
        let isCurrent = path == current

        let iconColor: AnyShapeStyle = if selected {
            AnyShapeStyle(.primary)
        } else if isCurrent {
            // Keep the current project's filled folder quiet when another tile
            // is selected so a solid silhouette never steals focus from the
            // destination tile, while remaining clearly legible over dark glass.
            AnyShapeStyle(Color(light: NSColor(white: 0, alpha: 0.36),
                                dark: NSColor(white: 1, alpha: 0.54)))
        } else {
            AnyShapeStyle(Color(light: NSColor(white: 0, alpha: 0.50),
                                dark: NSColor(white: 1, alpha: 0.68)))
        }
        let unselectedNameColor = Color(
            light: NSColor(white: 0, alpha: 0.62),
            dark: NSColor(white: 1, alpha: 0.80)
        )
        let captionColor = Color(
            light: NSColor(white: 0, alpha: 0.46),
            dark: NSColor(white: 1, alpha: 0.58)
        )
        let tileShape = RoundedRectangle(cornerRadius: 20, style: .continuous)

        // Over macOS Liquid Glass (bright white in light mode, smoked charcoal
        // in dark mode), a subtle translucent contrast plate with a crisp
        // hairline edge gives immediate focus clarity in both appearances.
        let selectedFill = Color(
            light: NSColor(white: 0.0, alpha: 0.085),
            dark: NSColor(white: 1.0, alpha: 0.17)
        )
        let selectedBorder = Color(
            light: NSColor(white: 0.0, alpha: 0.11),
            dark: NSColor(white: 1.0, alpha: 0.24)
        )

        return VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: isCurrent ? "folder.fill" : "folder")
                    .font(.system(size: 38, weight: selected ? .regular : .light))
                    .foregroundStyle(iconColor)
                    // Close to the glyph's own height: a taller frame left a
                    // gap under the icon over twice the text's line gaps.
                    .frame(width: 64, height: 42)
                    // The digit that moves the highlight here (⌘P, then the
                    // number, ⌘ still held), on the folder's face in the
                    // folder's own colour: part of the icon, not a label
                    // added to the tile. A corner digit read as noise on
                    // every switch (owner, 2026-12-13).
                    .overlay {
                        if let number {
                            Text(verbatim: "\(number)")
                                .font(.system(size: 14, weight: selected ? .semibold : .medium, design: .rounded))
                                .foregroundStyle(iconColor)
                                // The folder's face sits below its tab.
                                .offset(y: 3)
                                .opacity(digitsShown ? 1 : 0)
                                .accessibilityHidden(true)
                        }
                    }
                // An agent working (or waiting on you) in a project you are NOT
                // looking at is the whole reason to glance at this list.
                ProjectActivityDot(tabs: tabs, size: 9)
            }

            // The name and the machine on lines of their own: one string
            // cut from the middle lost both ("mentes…ersonal"). The count
            // goes in the same evenly spaced block: a wider gap above it
            // read as a missing line.
            VStack(spacing: 0) {
                Text(path.name)
                    .font(.system(size: 13.5, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? AnyShapeStyle(.primary) : AnyShapeStyle(unselectedNameColor))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if hostLine {
                    Text(ProjectNameLabel.hostTag(path) ?? "This Mac")
                        .font(.system(size: 11.5))
                        .foregroundStyle(captionColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.top, Self.lineGap)
                }
                // One caption line for every tile, so the row's baselines
                // stay level. Under the machine line it sits closer by the
                // optical difference: "This Mac" ends on capitals' line and
                // "1 session" starts on lowercase's, so equal spacing
                // measured equal (18 px each) and still looked a line apart.
                Text(Self.caption(tabs: tabs.count))
                    .font(.system(size: 11.5))
                    .foregroundStyle(captionColor)
                    .lineLimit(1)
                    .padding(.top, hostLine ? Self.lineGap - Self.capToXHeight : Self.lineGap)
            }
            .padding(.horizontal, 8)
        }
        .frame(width: Self.tileWidth)
        .padding(.vertical, 12)
        // The project you are leaving is its filled folder alone: the
        // outline it also had is how a Mac marks keyboard focus, so it read
        // as a second selection beside the real one (UX audit, 2026-12).
        .background(selected ? selectedFill : Color.clear, in: tileShape)
        .overlay(tileShape.strokeBorder(selected ? selectedBorder : .clear, lineWidth: 1))
        .contentShape(Rectangle())
        .onTapGesture {
            model.projectSwitcherKeySelection = path
            model.commitProjectSwitcher()
        }
    }

}

/// A project's state as one dot: orange when any of its tabs wants you,
/// green when any is running, nothing otherwise. It watches the tabs
/// themselves: the switcher's tiles are built from the model, which does
/// not republish a tab's state, so a tile kept the dot it opened with
/// while ⌘ was held.
struct ProjectActivityDot: View {
    let tabs: [SessionTab]
    let size: CGFloat
    /// The latest state each tab announced (`@Published` sends it before
    /// the property changes, so the tab itself may not have it yet).
    @State private var announced: [SessionTab.ID: ActivityState] = [:]

    static func state(of states: [ActivityState]) -> ActivityState? {
        if states.contains(.needsAttention) { return .needsAttention }
        if states.contains(.running) { return .running }
        return nil
    }

    var body: some View {
        let state = Self.state(of: tabs.map { announced[$0.id] ?? $0.activity })
        Group {
            if let state { ActivityDot(state: state, size: size) }
        }
        .onReceive(Publishers.MergeMany(tabs.map { tab in tab.$activity.map { (tab.id, $0) } })) { id, state in
            if announced[id] != state { announced[id] = state }
        }
    }
}

