import SwiftUI
import AppKit
import QuartzCore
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

/// Only mounted while an agent is actively working. Drives both motions in
/// AppKit/Core Animation so neither ticks SwiftUI's `ViewGraph` or forces
/// `NSHostingView.layout()` across large sidebars and boards:
/// - `.glyphs` (Claude): one shared 0.12s timer invalidates only the 16×16 leaf.
/// - `.wipe` (Codex / Antigravity): a `CAGradientLayer` mask animated by
///   `CABasicAnimation` on the GPU (~0% main-thread CPU).
private struct MovingWorkingMark: View {
    let agent: Agent
    let size: CGFloat

    var body: some View {
        WorkingMarkView(agent: agent, size: size)
            .frame(width: size, height: size)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(agent.displayName)
    }
}

/// Shared 0.12s clock for all visible `.glyphs` working marks. Starts when the
/// first visible Claude working mark appears and stops when none remain.
@MainActor
private final class WorkingGlyphClock {
    static let shared = WorkingGlyphClock()

    private final class Entry {
        weak var view: WorkingMarkView.MarkView?
        init(_ view: WorkingMarkView.MarkView) { self.view = view }
    }

    private var entries: [Entry] = []
    private var timer: Timer?

    func register(_ view: WorkingMarkView.MarkView) {
        entries.removeAll { $0.view == nil || $0.view === view }
        entries.append(Entry(view))
        view.setGlyph(WorkingMotion.glyph(at: Date.timeIntervalSinceReferenceDate))
        startIfNeeded()
    }

    func unregister(_ view: WorkingMarkView.MarkView) {
        entries.removeAll { $0.view == nil || $0.view === view }
        if entries.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func startIfNeeded() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: WorkingMotion.glyphSeconds, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func tick() {
        entries.removeAll { $0.view == nil }
        guard !entries.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        let glyph = WorkingMotion.glyph(at: Date.timeIntervalSinceReferenceDate)
        for entry in entries {
            entry.view?.setGlyph(glyph)
        }
    }
}

private struct WorkingMarkView: NSViewRepresentable {
    let agent: Agent
    let size: CGFloat

    func makeNSView(context: Context) -> MarkView {
        MarkView(agent: agent, size: size)
    }

    func updateNSView(_ nsView: MarkView, context: Context) {
        nsView.configure(agent: agent, size: size)
    }

    static func dismantleNSView(_ nsView: MarkView, coordinator: ()) {
        MainActor.assumeIsolated { nsView.stopMotion() }
    }

    final class MarkView: NSView {
        private static let wipeKey = "temple.workingMark.wipe"
        private static let claudeColor = NSColor(srgbRed: 0.851, green: 0.467, blue: 0.341, alpha: 1)

        private var agent: Agent
        private var markSize: CGFloat
        private var currentGlyph = WorkingMotion.glyphFrames[0]
        private var observer: NSObjectProtocol?

        private var baseLayer: CALayer?
        private var brightLayer: CALayer?
        private var maskLayer: CAGradientLayer?

        init(agent: Agent, size: CGFloat) {
            self.agent = agent
            self.markSize = size
            super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
            wantsLayer = true
            configure(agent: agent, size: size)
        }

        required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func configure(agent: Agent, size: CGFloat) {
            let changed = self.agent != agent || self.markSize != size
            self.agent = agent
            self.markSize = size
            if WorkingMotion.of(agent) == .wipe {
                WorkingGlyphClock.shared.unregister(self)
                ensureWipeLayers()
                if changed {
                    maskLayer?.removeAnimation(forKey: Self.wipeKey)
                    layoutWipeLayers()
                    updateWipeContents()
                }
            } else {
                teardownWipeLayers()
                if changed { needsDisplay = true }
            }
            syncMotion()
        }

        func setGlyph(_ glyph: String) {
            guard currentGlyph != glyph else { return }
            currentGlyph = glyph
            needsDisplay = true
        }

        func stopMotion() {
            WorkingGlyphClock.shared.unregister(self)
            maskLayer?.removeAnimation(forKey: Self.wipeKey)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.syncMotion() } }
            }
            if WorkingMotion.of(agent) == .wipe { updateWipeContents() }
            syncMotion()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            if WorkingMotion.of(agent) == .wipe { updateWipeContents() }
        }

        override func layout() {
            super.layout()
            layoutWipeLayers()
        }

        private func syncMotion() {
            let visible = window?.occlusionState.contains(.visible) ?? false
            switch WorkingMotion.of(agent) {
            case .glyphs:
                if visible {
                    WorkingGlyphClock.shared.register(self)
                } else {
                    WorkingGlyphClock.shared.unregister(self)
                }
            case .wipe:
                ensureWipeLayers()
                guard let maskLayer else { return }
                if visible {
                    guard maskLayer.animation(forKey: Self.wipeKey) == nil else { return }
                    let s = markSize
                    let anim = CABasicAnimation(keyPath: "position.x")
                    anim.fromValue = -s / 2
                    anim.toValue = s * 1.5
                    anim.duration = WorkingMotion.wipeSeconds
                    anim.repeatCount = .infinity
                    anim.isRemovedOnCompletion = false
                    maskLayer.add(anim, forKey: Self.wipeKey)
                } else {
                    maskLayer.removeAnimation(forKey: Self.wipeKey)
                }
            }
        }

        private func ensureWipeLayers() {
            guard baseLayer == nil, let root = layer else { return }
            let base = CALayer()
            base.contentsGravity = .resizeAspect
            let bright = CALayer()
            bright.contentsGravity = .resizeAspect
            let mask = CAGradientLayer()
            mask.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
            mask.locations = [0, 0.25, 0.75, 1]
            mask.startPoint = CGPoint(x: 0, y: 0.5)
            mask.endPoint = CGPoint(x: 1, y: 0.5)
            bright.mask = mask
            root.addSublayer(base)
            root.addSublayer(bright)
            baseLayer = base
            brightLayer = bright
            maskLayer = mask
            layoutWipeLayers()
            updateWipeContents()
        }

        private func teardownWipeLayers() {
            maskLayer?.removeAnimation(forKey: Self.wipeKey)
            baseLayer?.removeFromSuperlayer()
            brightLayer?.removeFromSuperlayer()
            baseLayer = nil
            brightLayer = nil
            maskLayer = nil
        }

        private func layoutWipeLayers() {
            guard let baseLayer, let brightLayer, let maskLayer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let rect = CGRect(x: 0, y: 0, width: markSize, height: markSize)
            baseLayer.frame = rect
            brightLayer.frame = rect
            maskLayer.bounds = rect
            maskLayer.position = CGPoint(x: markSize / 2, y: markSize / 2)
            CATransaction.commit()
        }

        private func updateWipeContents() {
            guard let baseLayer, let brightLayer else { return }
            let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let cgImage = rasterizeBadge(scale: scale)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            baseLayer.contentsScale = scale
            brightLayer.contentsScale = scale
            baseLayer.contents = cgImage
            brightLayer.contents = cgImage
            baseLayer.opacity = isDark ? 0.45 : 0.3
            CATransaction.commit()
        }

        private func rasterizeBadge(scale: CGFloat) -> CGImage? {
            guard let source = AgentIcon.image(for: agent) else { return nil }
            let side = max(1, markSize)
            let pixels = max(1, Int((side * scale).rounded()))
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ) else { return nil }
            rep.size = NSSize(width: side, height: side)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                NSGraphicsContext.saveGraphicsState()
                if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                    ctx.imageInterpolation = .high
                    NSGraphicsContext.current = ctx
                    let rect = NSRect(x: 0, y: 0, width: side, height: side)
                    source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
                    if agent.markIsTemplate {
                        NSColor.labelColor.setFill()
                        rect.fill(using: .sourceAtop)
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            return rep.cgImage
        }

        override func draw(_ dirtyRect: NSRect) {
            guard WorkingMotion.of(agent) == .glyphs else { return }
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.monospacedSystemFont(ofSize: markSize * 1.3, weight: .semibold),
                .foregroundColor: Self.claudeColor
            ]
            let s = currentGlyph as NSString
            let textSize = s.size(withAttributes: attrs)
            let origin = NSPoint(x: (bounds.width - textSize.width) / 2,
                                 y: (bounds.height - textSize.height) / 2)
            s.draw(at: origin, withAttributes: attrs)
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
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
