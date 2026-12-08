import SwiftUI
import TempleCore

/// ⌃⇥ — the tab switcher. It walks open tabs most-recently-visited first (the
/// ⌘⇥ order), not row order: hold ⌃ and tap ⇥ to walk, release ⌃ to land — so
/// one tap bounces to the tab you were just on, wherever it lives.
///
/// A list in the ⌘P switcher's frame (round 3), anchored high in the
/// window like ⌘K (Spotlight's height) since 2026-11-29. A tab is identified
/// by a sentence, its title, and a sentence fits a row, not a tile: round 2's
/// 196×92 cards held one line of text in a 2:1 box, so 40% of every card was
/// empty and the selection painted that empty slab. Nor is it the old ⌘K
/// twin (⌘K's width, two-line rows), which read as a search box with its
/// field missing: this is narrower, one line a row, with no field, and says
/// how it is used at the bottom. It is the form VS Code's and JetBrains' ⌃⇥
/// switchers take.
struct TabSwitcherHUD: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var tabs: [SessionTab] { model.switchableTabs }

    /// Where you are switching FROM — labeled, because the highlight alone
    /// tells you where you would land but not where you would be leaving.
    private var current: SessionTab.ID? { model.openSessions.activeTabID }

    static let width: CGFloat = 560
    static let rowHeight: CGFloat = 42
    /// Rows shown before the list scrolls.
    static let maxRows = 9

    var body: some View {
        let tabs = self.tabs
        // Past maxRows, half of the next row shows: there are more.
        let listHeight = tabs.count > Self.maxRows
            ? (CGFloat(Self.maxRows) + 0.5) * Self.rowHeight
            : CGFloat(tabs.count) * Self.rowHeight
        VStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(tabs) { tab in
                            row(tab, selected: tab.id == model.tabSwitcherSelection)
                                .id(tab.id)
                        }
                    }
                }
                .frame(height: listHeight)
                .scrollDisabled(tabs.count <= Self.maxRows)
                // No scroller: with "Show scroll bars: Always" (or a mouse attached) it
                // took a strip at the right edge, and the rows' highlight sat
                // twice as far from the right side as the left, clipped square
                // until the first scroll. The half row at the bottom says more
                // are below; the keys and the wheel scroll it.
                .scrollIndicators(.never)
                .onChange(of: model.tabSwitcherSelection) {
                    if let selection = model.tabSwitcherSelection {
                        proxy.scrollTo(selection, anchor: .center)
                    }
                }
            }
            Text("Release ⌃ to switch")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
        }
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(width: Self.width)
        .panelChrome(cornerRadius: 16)
    }

    /// One line: what the tab is (badge, title) first, where it lives
    /// (project, host) after it, quieter, then its state. Only the row the
    /// walk is on is filled, as in the macOS app switcher.
    private func row(_ tab: SessionTab, selected: Bool) -> some View {
        let isCurrent = tab.id == current
        let mark = TabColorMark.color(for: tab.sessionKey, in: model)
        return HStack(spacing: 8) {
            Group {
                if let symbol = tab.kind.utilitySymbol {
                    Image(systemName: symbol)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                } else {
                    ObservingTab(tab) { tab in
                        WorkingMark(agent: tab.agent, size: 16, working: tab.agentReportsWorking)
                    }
                }
            }
            .frame(width: 18)
            Text(model.tabDisplayTitle(tab))
                .font(.system(size: 15, weight: selected ? .medium : .regular))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if tab.kind == .session {
                HStack(spacing: 4) {
                    Text(tab.projectKey.name)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    if let host = ProjectNameLabel.hostTag(tab.projectKey) {
                        HostTag(host: host, font: .system(size: 12))
                    }
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200, alignment: .trailing)
            }
            // The state column: the tab you are leaving says so; an agent
            // working (or waiting on you) in a tab you are NOT looking at is
            // the whole reason to glance at this panel.
            ObservingTab(tab) { tab in
                if isCurrent {
                    Text("this tab")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                } else if tab.activity == .needsAttention
                            || tab.activity == .running
                            && !WorkingMark.moves(working: tab.agentReportsWorking, reduceMotion: reduceMotion) {
                    // A moving mark already says running (ADR-056).
                    ActivityDot(state: tab.activity, size: 8)
                }
            }
            .frame(minWidth: 12, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: Self.rowHeight)
        .panelRow(selected: selected, hovering: false, mark: mark)
        .contentShape(Rectangle())
        .onTapGesture {
            model.tabSwitcherSelection = tab.id
            model.commitTabSwitcher()
        }
    }
}

/// Redraws its content when the tab changes: the switcher's rows are built
/// from the model, which does not republish a tab's state, so a tab that
/// starts or stops working while ⌃ is held would otherwise keep its old look.
private struct ObservingTab<Content: View>: View {
    @ObservedObject var tab: SessionTab
    @ViewBuilder let content: (SessionTab) -> Content

    init(_ tab: SessionTab, @ViewBuilder content: @escaping (SessionTab) -> Content) {
        self.tab = tab
        self.content = content
    }

    var body: some View { content(tab) }
}
