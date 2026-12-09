import SwiftUI
import TempleCore

/// Identity of one selectable row in ⌘N, so a host becoming ineligible while
/// the picker is open never silently shifts Return onto a neighboring project
/// or falls back to "Choose Folder…".
enum PickerTarget: Hashable {
    case project(ProjectKey)
    case chooseFolder
    case remoteFolder(HostID)
}

/// ⌘N — pick a project, get a new default-agent session in it. The keyboard
/// sibling of the sidebar project-header `+`: ⌘T starts a session *here*,
/// ⌘N starts one *somewhere you name*. Same overlay chrome as ⌘K.
struct NewSessionPickerView: View {
    @EnvironmentObject var model: AppModel
    var maxHeight: CGFloat = .infinity
    @State private var query = ""
    @State private var selection: PickerTarget?
    /// Held as `@State` (not `@StateObject`) so flipping `hoverGate.enabled`
    /// only redraws child rows and never re-sorts picker projects.
    @State private var hoverGate = PointerHoverGate()
    @FocusState private var fieldFocused: Bool

    private var projects: [SessionRowProject] {
        let agent = model.newSessionPickerAgent
        return Array(model.projectPickerResults(query)
            .filter { model.canStartSession(on: $0.key.host) && model.agents(on: $0.key.host).contains(agent) }
            .prefix(40))
    }

    static func targets(projects: [SessionRowProject], hosts: [HostID]) -> [PickerTarget] {
        projects.map { .project($0.key) } + [.chooseFolder] + hosts.map { .remoteFolder($0) }
    }

    /// Steps selection across `targets`; if the prior selection disappeared
    /// (e.g. a host became ineligible while open), recovers to the start or
    /// end depending on direction.
    static func steppedSelection(from current: PickerTarget?, delta: Int, in targets: [PickerTarget]) -> PickerTarget? {
        guard !targets.isEmpty else { return nil }
        guard let current, let index = targets.firstIndex(of: current) else {
            return delta >= 0 ? targets.first : targets.last
        }
        return targets[max(0, min(targets.count - 1, index + delta))]
    }

    /// Revalidates `selection` against the current live targets before Return
    /// acts. Returns nil when a previously selected project or host dropped
    /// out so Return never launches a replacement row or falls back to local
    /// Choose folder.
    static func validatedSelection(_ selection: PickerTarget?, in targets: [PickerTarget]) -> PickerTarget? {
        guard let selection, targets.contains(selection) else { return nil }
        return selection
    }

    var body: some View {
        // One filter pass per render (the palettes' discipline).
        let projects = self.projects
        let hosts = model.remoteLaunchHosts.filter { model.canStartSession(on: $0) }
        // The trailing pseudo-rows: "Choose Folder…" is always reachable by
        // keyboard, so a project Temple has never indexed is never mouse-only;
        // below it, "Choose Folder on <host>…" per host a session can start on.
        let targets = Self.targets(projects: projects, hosts: hosts)
        let actionCount = 1 + hosts.count
        let contentHeight = CGFloat(projects.count) * Self.rowHeight
            + (projects.isEmpty ? 0 : Self.dividerHeight)
            + CGFloat(actionCount) * Self.actionRowHeight
            + 2 * Self.listPadding
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                // The agent it starts, where ⌘K has its magnifier: the
                // placeholder alone said so, and went as soon as you typed
                // (UX audit, 2026-12). A click, or ⇥, changes it.
                Button {
                    model.cycleNewSessionPickerAgent()
                    fieldFocused = true
                } label: {
                    AgentBadge(agent: model.newSessionPickerAgent, size: 20)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Change agent (⇥)")
                .accessibilityLabel("Agent: \(model.newSessionPickerAgent.displayName)")
                .accessibilityHint("Changes the agent for the new session")
                TextField("New \(model.newSessionPickerAgent.displayName) session in project…",
                          text: $query)
                    .plainCommandField()
                    .font(.system(size: 20))
                    .focused($fieldFocused)
                    .onChange(of: fieldFocused) { _, isFocused in
                        if isFocused { OverlayFocus.suppressActiveFieldEditor(in: NSApp.keyWindow) }
                    }
                    .onSubmit { open(target: selection, in: targets) }
                    .onChange(of: query) {
                        hoverGate.suppress()
                        let nextProjects = self.projects
                        let nextHosts = model.remoteLaunchHosts.filter { model.canStartSession(on: $0) }
                        selection = Self.targets(projects: nextProjects, hosts: nextHosts).first
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                        fieldFocused = true
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 16)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    // Plain VStack: same stale-highlight LazyVStack trap as the
                    // palette (see CommandPaletteView).
                    VStack(spacing: 0) {
                        ForEach(projects, id: \.key) { project in
                            let target = PickerTarget.project(project.key)
                            ProjectPickerRow(project: project, selected: selection == target,
                                             hoverGate: hoverGate) {
                                selection = target
                                open(target: target, in: targets)
                            }
                            .frame(height: Self.rowHeight)
                            .id(target)
                        }
                        if !projects.isEmpty {
                            Divider()
                                .padding(.horizontal, 14)
                                .padding(.vertical, Self.dividerVerticalPadding)
                        }
                        chooseFolderRow(selected: selection == .chooseFolder, hoverGate: hoverGate)
                            .frame(height: Self.actionRowHeight)
                            .id(PickerTarget.chooseFolder)
                        ForEach(hosts, id: \.self) { host in
                            let target = PickerTarget.remoteFolder(host)
                            hostFolderRow(host, selected: selection == target,
                                          hoverGate: hoverGate)
                                .frame(height: Self.actionRowHeight)
                                .id(target)
                        }
                    }
                    .padding(.vertical, Self.listPadding)
                }
                .frame(height: min(contentHeight, Self.listHeightBudget(maxHeight: maxHeight)))
                // No scroller: with "Show scroll bars: Always" (or a mouse attached) it
                // took a strip at the right edge, and the rows' highlight sat
                // twice as far from the right side as the left, clipped square
                // until the first scroll. The half row at the bottom says more
                // are below; the keys and the wheel scroll it.
                .scrollIndicators(.never)
                .onChange(of: selection) {
                    if let selection, targets.contains(selection) {
                        proxy.scrollTo(selection, anchor: .center)
                    }
                }
            }
            Divider()
            PanelFooterHint(text: Self.footerHint)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        .frame(width: CommandPaletteView.width)   // visual siblings
        .panelChrome()
        .onAppear {
            hoverGate.suppress()
            if selection == nil { selection = targets.first }
        }
        .onContinuousHover { phase in
            if case .active(let point) = phase {
                hoverGate.pointerMoved(to: point)
            }
        }
        // The field takes the keyboard on mount and gives it back when the
        // picker goes (OverlayFocus).
        // ⇧ with an arrow is the field's: it selects text.
        .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            hoverGate.suppress()
            selection = Self.steppedSelection(from: selection, delta: 1, in: targets)
            return .handled
        }
        .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
            if press.modifiers.contains(.shift) { return .ignored }
            hoverGate.suppress()
            selection = Self.steppedSelection(from: selection, delta: -1, in: targets)
            return .handled
        }
        // ⇥ / ⇧⇥ agent cycling is owned in one place: KeyCatcher (RootView),
        // which intercepts plain Tab / Shift-Tab before AppKit's field editor.
        .onKeyPress(.escape) { model.newSessionPickerPresented = false; return .handled }
    }

    /// The key legend at the panel's foot, ⌘K's sibling.
    static let footerHint = "↑↓ to move · ↩ to start · ⇥ to change agent · esc to close"

    static func listHeightBudget(maxHeight: CGFloat) -> CGFloat {
        guard maxHeight.isFinite else { return 360 }
        return max(rowHeight * 2, min(360, maxHeight - 96))
    }

    private static let rowHeight: CGFloat = 46
    /// Tighter height for single-line folder action rows ("Choose Folder…") so
    /// they don't carry dead vertical space around their text.
    private static let actionRowHeight: CGFloat = 36
    private static let listPadding: CGFloat = 6
    private static let dividerVerticalPadding: CGFloat = 5
    private static let dividerHeight: CGFloat = 1 + 2 * dividerVerticalPadding

    private func chooseFolderRow(selected: Bool, hoverGate: PointerHoverGate) -> some View {
        PickerRowChrome(selected: selected, hoverGate: hoverGate) {
            HStack(spacing: 10) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                Text("Choose Folder…")
                    .font(.system(size: 14, weight: selected ? .medium : .regular))
                Spacer()
            }
        } action: { chooseFolder() }
    }

    private func hostFolderRow(_ host: HostID, selected: Bool, hoverGate: PointerHoverGate) -> some View {
        PickerRowChrome(selected: selected, hoverGate: hoverGate) {
            HStack(spacing: 10) {
                // As wide as "Choose Folder…"'s glyph, so both labels start
                // at the same x (that row is this Mac's and stays as it was).
                ZStack {
                    Image(systemName: "folder.badge.plus").hidden()
                    Image(systemName: "network")
                }
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                Text("Choose Folder on \(host.rawValue)…")
                    .font(.system(size: 14, weight: selected ? .medium : .regular))
                Spacer()
            }
        } action: { model.chooseRemoteFolder(host: host, agent: model.newSessionPickerAgent) }
    }

    private func open(target: PickerTarget?, in targets: [PickerTarget]) {
        guard let validated = Self.validatedSelection(target, in: targets) else { return }
        switch validated {
        case .project(let project):
            // Recheck at activation time so a host removed or proven unusable
            // while the picker was open never mints a failed tab or row.
            guard model.canStartSession(on: project.host) else { return }
            model.openSessions.newSession(agent: model.newSessionPickerAgent,
                                          project: project)
            model.newSessionPickerPresented = false
        case .remoteFolder(let host):
            guard model.canStartSession(on: host) else { return }
            model.chooseRemoteFolder(host: host, agent: model.newSessionPickerAgent)
        case .chooseFolder:
            chooseFolder()
        }
    }

    private func chooseFolder() {
        let agent = model.newSessionPickerAgent
        model.newSessionPickerPresented = false
        chooseProjectFolder { project in
            model.openSessions.newSession(agent: agent, project: project)
        }
    }
}

/// Shared hover/selection treatment for picker rows (PaletteResultRow's).
private struct PickerRowChrome<Content: View>: View {
    let selected: Bool
    @ObservedObject var hoverGate: PointerHoverGate
    @ViewBuilder let content: () -> Content
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        content()
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            // Fill the row's slot before painting: a one-line row ("Choose
            // folder…") otherwise lit a band ~33pt tall inside its 46pt slot,
            // gapped where a two-line project row was lit edge to edge, and
            // took clicks only on that band.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .panelRow(selected: selected, hovering: hovering && hoverGate.enabled)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .onTapGesture(perform: action)
    }
}

private struct ProjectPickerRow: View {
    @EnvironmentObject var model: AppModel
    let project: SessionRowProject
    let selected: Bool
    @ObservedObject var hoverGate: PointerHoverGate
    let open: () -> Void

    var body: some View {
        PickerRowChrome(selected: selected, hoverGate: hoverGate) {
            HStack(spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    ProjectNameLabel(key: project.key,
                                     font: .system(size: 14, weight: selected ? .medium : .regular),
                                     hostFont: .system(size: 12))
                    Text(project.path)
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 12)
                // The list's age, as the sidebar and the launcher show it
                // ("5m", not "5 min. ago"; UX audit, 2026-12).
                Text(RelativeTime.compact(from: project.lastActivity))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
            }
        } action: { open() }
    }
}
