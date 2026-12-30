import SwiftUI
import AppKit
import TempleCore

/// How an agent's mark moves while the agent says it is working (ADR-056),
/// each in its own manner: Claude Code's working glyphs, the ones its own
/// spinner cycles through; Codex's and Antigravity's marks with a band of
/// full strength running across them. Chosen by the owner from mockups,
/// 2026-12-08: a turning mark was too faint at tab size, a spinner beside
/// the mark was two icons, and a spinner in place of it made Codex and
/// Antigravity look alike.
enum WorkingMotion: Equatable {
    case glyphs
    case wipe

    static func of(_ agent: Agent) -> WorkingMotion { agent == .claude ? .glyphs : .wipe }

    /// Claude Code's working glyphs, there and back.
    static let glyphFrames = ["·", "✢", "✳", "✶", "✻", "✽", "✻", "✶", "✳", "✢"]
    /// About what Claude Code's own spinner holds each glyph (measured from a
    /// screen recording, so approximate).
    static let glyphSeconds: TimeInterval = 0.12
    /// One pass of the band across the mark.
    static let wipeSeconds: TimeInterval = 1.4

    static func glyph(at time: TimeInterval) -> String {
        let index = Int((max(time, 0) / glyphSeconds).rounded(.down)) % glyphFrames.count
        return glyphFrames[index]
    }

    /// Where the band is, 0 (entering on the left) to 1 (gone on the right).
    static func wipePhase(at time: TimeInterval) -> Double {
        max(time, 0).truncatingRemainder(dividingBy: wipeSeconds) / wipeSeconds
    }
}

extension SessionTab {
    /// The agent's own report says it is working (ADR-052), in a tab whose
    /// process is still there. Never Temple's guesses from titles, Return or
    /// quiet: a mark that moves after the agent stopped is worse than one
    /// that never moves. Tabs on a host have no reports (tmux drops them),
    /// so they never move. Nor does a tab whose process is gone, whatever
    /// report arrived after its exit.
    var agentReportsWorking: Bool {
        kind == .session && remote == nil && hasLiveProcess && !activity.isExited
            && programStatus?.report.state == .working
    }
}

/// An agent's mark, moving while `working` (ADR-056). Still, as
/// `AgentBadge`, when it is not and when Reduce Motion is on (the caller
/// shows the green dot then). While the window is fully covered or
/// minimized the motion pauses on its current frame: nothing on screen
/// would change, so it stops redrawing.
struct WorkingMark: View, Equatable {
    let agent: Agent
    var size: CGFloat = 13
    let working: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.agent == b.agent && a.size == b.size && a.working == b.working
    }

    /// Whether the mark moves; the caller hides the activity dot then, as
    /// the motion says the same thing.
    static func moves(working: Bool, reduceMotion: Bool) -> Bool { working && !reduceMotion }

    var body: some View {
        if Self.moves(working: working, reduceMotion: reduceMotion) {
            MovingWorkingMark(agent: agent, size: size)
        } else {
            AgentBadge(agent: agent, size: size)
                .frame(width: size, height: size)
        }
    }
}

/// Only mounted while an agent is actively working: mounts the TimelineView
/// and window-occlusion reader so resting marks pay zero AppKit NSView or
/// NotificationCenter cost.
private struct MovingWorkingMark: View {
    let agent: Agent
    let size: CGFloat
    @State private var windowVisible = true

    var body: some View {
        TimelineView(.animation(minimumInterval: WorkingMotion.of(agent) == .glyphs ? WorkingMotion.glyphSeconds : 1.0 / 30,
                                paused: !windowVisible)) { context in
            WorkingFrame(agent: agent, size: size, time: context.date.timeIntervalSinceReferenceDate)
        }
        .frame(width: size, height: size)
        .background(WindowVisibilityReader(visible: $windowVisible))
    }
}

/// The mark as it is drawn `time` seconds into its motion (ADR-056). The
/// timeline drives it on screen; tests render it at fixed times.
struct WorkingFrame: View {
    let agent: Agent
    let size: CGFloat
    let time: TimeInterval

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch WorkingMotion.of(agent) {
        case .glyphs:
            Text(WorkingMotion.glyph(at: time))
                .font(.system(size: size * 1.3, weight: .semibold, design: .monospaced))
                .foregroundStyle(Color(red: 0.851, green: 0.467, blue: 0.341)) // Claude's mark, #D97757
                .frame(width: size, height: size)
                .accessibilityLabel(agent.displayName)
        case .wipe:
            let phase = WorkingMotion.wipePhase(at: time)
            AgentBadge(agent: agent, size: size)
                // Dark mode dims less: at the light-mode strength the mark sank
                // into the background (mockup, 2026-12-08).
                .opacity(colorScheme == .dark ? 0.45 : 0.3)
                .overlay {
                    AgentBadge(agent: agent, size: size)
                        .mask(alignment: .leading) {
                            LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.25),
                                                   .init(color: .black, location: 0.75), .init(color: .clear, location: 1)],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(width: size)
                                .offset(x: size * (2 * phase - 1))
                        }
                }
        }
    }
}

/// Redraws its content when the tab changes: rows in the sidebar, ⌘K and
/// ⌃⇥ are built from AppModel, which does not republish a tab's live
/// activity or programStatus, so observing the tab keeps WorkingMark and its
/// dot live without redrawing the whole list.
struct ObservingTab<Content: View>: View {
    @ObservedObject var tab: SessionTab
    @ViewBuilder let content: (SessionTab) -> Content

    init(_ tab: SessionTab, @ViewBuilder content: @escaping (SessionTab) -> Content) {
        self.tab = tab
        self.content = content
    }

    var body: some View { content(tab) }
}

/// Whether the hosting window is on screen at all (not fully covered, not
/// minimized), kept current from AppKit's occlusion notifications.
private struct WindowVisibilityReader: NSViewRepresentable {
    @Binding var visible: Bool

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.onChange = { visible in if self.visible != visible { self.visible = visible } }
        return view
    }

    func updateNSView(_ nsView: ReaderView, context: Context) {
        nsView.onChange = { visible in if self.visible != visible { self.visible = visible } }
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.report() } }
            }
            // Out of a window counts as not visible, so a reader that is
            // detached and kept doesn't carry "visible" with it.
            report()
        }

        /// Reads the window when the hop lands, not before: a move between
        /// windows in the meantime publishes where the view is now.
        private func report() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.onChange?(self.window?.occlusionState.contains(.visible) ?? false)
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
