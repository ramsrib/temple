import SwiftUI
import TempleCore

/// Left-hand facet rail for History: Views, Projects, Time Range, Agents, and
/// active Colour Marks, all backed by search-reactive disjunctive counts from
/// `HistorySnapshot.facetCounts`.
///
/// Value-equatable so clicking or arrowing through session rows never triggers
/// a Facet Rail re-render.
///
/// Follows AGENTS.md's detail-pane layout invariant: no `List`, `Form`,
/// `.fixedSize`, `.allowsHitTesting`, or `layoutPriority`.
struct HistoryFacetRailView: View, Equatable {
    struct Inputs: Equatable {
        let page: HistoryPage
        let scope: HistoryScope
        let projectKeyFilter: ProjectKey?
        let agentFilter: Agent?
        let timeRangeFilter: HistoryTimeRange
        let colorFilter: TabColorMark?
        let hasActiveFacets: Bool
        let facets: HistoryFacetCounts
        let projects: [ProjectCount]
        let allCount: Int
        let visibleCount: Int
    }

    let inputs: Inputs
    let history: HistoryModel

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.inputs == rhs.inputs }

    @State private var showAllProjects = false
    @State private var projectFilterText = ""
    @FocusState private var projectFilterFocused: Bool

    private var facets: HistoryFacetCounts { inputs.facets }

    private var viewItems: [(HistoryScope, String)] {
        if let host = inputs.page.host {
            return [
                (.all, "All"),
                (.inTemple, "On this Mac"),
                (.archived, "Archived on this Mac"),
                (.notInTemple, "Only on \(host.displayName)"),
            ]
        }
        return [
            (.all, "All Sessions"),
            (.inTemple, "In Temple"),
            (.archived, "Archived"),
            (.notInTemple, "Not in Temple"),
        ]
    }

    private var filteredProjects: [ProjectCount] {
        let trimmed = projectFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = inputs.projects
        guard !trimmed.isEmpty else { return base }
        return base.filter {
            $0.displayName.lowercased().contains(trimmed) || $0.parentFolder.lowercased().contains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    viewsSection
                    projectsSection
                    timeSection
                    agentsSection
                    if !facets.usedColors.isEmpty {
                        colorsSection
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
            }
            .scrollIndicators(.never)

            Divider().overlay(Palette.hairline.opacity(0.65))
            footer
        }
        .background(Palette.panelBackground)
    }

    // MARK: - Sections

    private var viewsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionHeader("Views", showReset: inputs.scope != .all) {
                history.pickScope(.all)
            }
            ForEach(viewItems, id: \.0) { scope, label in
                let count = facets.scopes[scope] ?? 0
                let isSelected = inputs.scope == scope
                let isDefault = scope == .all && inputs.scope == .all
                FacetRowButton(
                    isSelected: isSelected,
                    isDefault: isDefault,
                    isZero: count == 0 && !isSelected,
                    count: count
                ) {
                    Text(label)
                        .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                        .lineLimit(1)
                        .truncationMode(.tail)
                } action: {
                    history.pickScope(scope)
                }
            }
        }
    }

    private var projectsSection: some View {
        let list = filteredProjects
        let cap = 6
        let shouldCap = !showAllProjects && projectFilterText.isEmpty && list.count > cap + 1
        let shown = shouldCap ? Array(list.prefix(cap)) : list
        let hiddenCount = max(0, list.count - shown.count)

        return VStack(alignment: .leading, spacing: 2) {
            sectionHeader("Projects", showReset: inputs.projectKeyFilter != nil) {
                history.projectKeyFilter = nil
                history.branchFilter = nil
            }
            if showAllProjects || inputs.projects.count > 8 {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(Palette.quietText)
                    TextField("Filter projects…", text: $projectFilterText)
                        .plainCommandField()
                        .font(.system(size: 11.5))
                        .focused($projectFilterFocused)
                        .onChange(of: projectFilterFocused) { _, focused in
                            if focused { OverlayFocus.suppressActiveFieldEditor(in: NSApp.keyWindow) }
                        }
                    if !projectFilterText.isEmpty {
                        Button { projectFilterText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(Palette.quietText)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 7)
                .frame(height: 24)
                .background(Palette.panelBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Palette.hairline.opacity(0.75)))
                .padding(.bottom, 3)
            }
            ForEach(shown, id: \.key) { project in
                let count = facets.projects[project.key] ?? 0
                let isSelected = inputs.projectKeyFilter == project.key
                FacetRowButton(
                    isSelected: isSelected,
                    isDefault: false,
                    isZero: count == 0 && !isSelected,
                    count: count
                ) {
                    HStack(spacing: 6) {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        Text(project.displayName)
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } action: {
                    history.projectKeyFilter = isSelected ? nil : project.key
                    history.branchFilter = nil
                }
                .help(project.parentFolder.isEmpty ? project.displayName : "\(project.displayName) — \(project.parentFolder)")
            }
            if hiddenCount > 0 {
                Button {
                    showAllProjects = true
                } label: {
                    Text("Show \(hiddenCount) more…")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.quietText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            } else if showAllProjects && inputs.projects.count > cap + 1 {
                Button {
                    showAllProjects = false
                    projectFilterText = ""
                } label: {
                    Text("Show fewer")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.quietText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var timeSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader("When", showReset: inputs.timeRangeFilter != .any) {
                history.timeRangeFilter = .any
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                ForEach(HistoryTimeRange.allCases) { range in
                    let isSelected = inputs.timeRangeFilter == range
                    let isDefault = range == .any && inputs.timeRangeFilter == .any
                    TimeChipButton(label: range.label, isSelected: isSelected, isDefault: isDefault) {
                        history.timeRangeFilter = range
                    }
                }
            }
        }
    }

    private var agentsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionHeader("Agents", showReset: inputs.agentFilter != nil) {
                history.agentFilter = nil
            }
            ForEach(Agent.allCases, id: \.self) { agent in
                let count = facets.agents[agent] ?? 0
                let isSelected = inputs.agentFilter == agent
                FacetRowButton(
                    isSelected: isSelected,
                    isDefault: false,
                    isZero: count == 0 && !isSelected,
                    count: count
                ) {
                    HStack(spacing: 6) {
                        AgentBadge(agent: agent, size: 12)
                            .opacity(count == 0 && !isSelected ? 0.5 : 1)
                        Text(agent.displayName)
                            .font(.system(size: 12.5, weight: isSelected ? .medium : .regular))
                            .lineLimit(1)
                    }
                } action: {
                    history.agentFilter = isSelected ? nil : agent
                }
            }
        }
    }

    private var colorsSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionHeader("Color", showReset: inputs.colorFilter != nil) {
                history.colorFilter = nil
            }
            HStack(spacing: 2) {
                ForEach(facets.usedColors) { mark in
                    let count = facets.colors[mark] ?? 0
                    let isSelected = inputs.colorFilter == mark
                    ColorSwatchDotButton(
                        mark: mark,
                        isSelected: isSelected,
                        dimmed: count == 0 && !isSelected,
                        ringBackground: Palette.panelBackground
                    ) {
                        history.colorFilter = isSelected ? nil : mark
                    }
                    .help("\(mark.label) (\(count))")
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
    }

    private func sectionHeader(_ title: String, showReset: Bool, onReset: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Palette.quietText)
            Spacer(minLength: 0)
            if showReset {
                Button("All", action: onReset)
                    .buttonStyle(.plain)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 2)
    }

    private var footer: some View {
        let machineName = inputs.page.host?.displayName ?? "This Mac"
        return HStack(spacing: 6) {
            if inputs.hasActiveFacets {
                Text("\(inputs.visibleCount.formatted()) of \(inputs.allCount.formatted())")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
                Spacer(minLength: 0)
                Button("Reset filters") { history.resetFilters() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            } else {
                Text("\(inputs.allCount.formatted()) on \(machineName)")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
    }
}

// MARK: - Controls

private struct FacetRowButton<Label: View>: View {
    let isSelected: Bool
    let isDefault: Bool
    let isZero: Bool
    let count: Int
    @ViewBuilder let label: () -> Label
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    private var isHovered: Bool { hovering && !overlayActive }

    private var fill: Color {
        if isSelected {
            return isDefault ? Palette.selectionFill.opacity(0.58) : Palette.selectionFill
        }
        return isHovered ? Palette.hoverFill : .clear
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                label()
                    .foregroundStyle(isSelected ? Color.primary : isZero ? Color.secondary.opacity(0.65) : Color.secondary)
                Spacer(minLength: 4)
                Text(count.formatted())
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(isZero ? Color.secondary.opacity(0.6) : Palette.quietText)
            }
            .padding(.horizontal, 8)
            .frame(height: 27)
            .background(RoundedRectangle(cornerRadius: Radius.row, style: .continuous).fill(fill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct TimeChipButton: View {
    let label: String
    let isSelected: Bool
    let isDefault: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    private var fill: Color {
        if isSelected { return isDefault ? Palette.selectionFill.opacity(0.58) : Palette.selectionFill }
        return hovering && !overlayActive ? Palette.hoverFill : .clear
    }

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 11.5, weight: isSelected ? .medium : .regular))
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 25)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

struct ColorSwatchDotButton: View {
    let mark: TabColorMark
    let isSelected: Bool
    let dimmed: Bool
    let ringBackground: Color
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    var body: some View {
        Button(action: action) {
            ZStack {
                if isSelected {
                    Circle()
                        .strokeBorder(Color.primary, lineWidth: 1.5)
                        .frame(width: 17, height: 17)
                    Circle()
                        .fill(ringBackground)
                        .frame(width: 14, height: 14)
                }
                Circle()
                    .fill(mark.color)
                    .opacity(dimmed ? 0.35 : 1)
                    .frame(width: 11, height: 11)
                    .overlay(Circle().strokeBorder(Color.black.opacity(0.12), lineWidth: 0.5))
            }
            .frame(width: 24, height: 24)
            .background(
                Circle().fill(hovering && !overlayActive ? Palette.hoverFill : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(mark.label)
    }
}
