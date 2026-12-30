import SwiftUI
import AppKit
import QuartzCore
import TempleTerminalAPI
import TempleCore

enum RelativeTime {
    private static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    @MainActor
    static func string(from date: Date) -> String {
        formatter.localizedString(for: date, relativeTo: Date())
    }

    /// A row's age in a narrow trailing column: "now", "12m", "3h", "2d",
    /// "5w", "4mo", "2y". Units, not words, the way Mail and Messages
    /// show times in a list.
    static func compact(from date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        let minute = 60.0, hour = 3_600.0, day = 86_400.0
        switch seconds {
        case ..<minute: return "now"
        case ..<hour: return "\(Int(seconds / minute))m"
        case ..<day: return "\(Int(seconds / hour))h"
        case ..<(7 * day): return "\(Int(seconds / day))d"
        case ..<(30 * day): return "\(Int(seconds / (7 * day)))w"
        case ..<(365 * day): return "\(Int(seconds / (30 * day)))mo"
        default: return "\(Int(seconds / (365 * day)))y"
        }
    }
}

func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}

/// Ask for a folder to work in. This is how a project Temple has never seen gets
/// in: the sidebar only knows projects the agents have already run in, so every
/// other entry point can offer nothing but what already exists.
@MainActor
/// The panel browses this Mac, so the folder is a local project.
func chooseProjectFolder(_ then: (ProjectKey) -> Void) {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    panel.prompt = "Open"
    panel.message = "Choose a project folder to start a session in"
    if panel.runModal() == .OK, let url = panel.url {
        then(ProjectKey(host: .local, path: url.path))
    }
}

/// Moving keyboard focus INTO a SwiftUI text field while a terminal is up.
///
/// A live terminal is a raw AppKit `NSView` holding the window's first
/// responder, and SwiftUI's `@FocusState` will not take the responder from it —
/// so ⌘K / ⌘F would open the field but leave every keystroke going to the agent.
/// Resign the terminal first, then set the focus binding on the next runloop
/// turn, once SwiftUI can install its field editor.
///
/// While a floating panel holds the keyboard the claim waits and is made
/// again when the panel goes; one made before a panel opened or closed is
/// void after it (OverlayKeyboard).
enum FieldFocus {
    @MainActor
    static func claim(_ focus: @escaping @MainActor () -> Void) {
        guard let ticket = OverlayKeyboard.ticket(retry: { claim(focus) }) else { return }
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if !(window?.firstResponder is NSTextView) {  // field editor == already a text field
            window?.makeFirstResponder(nil)
        }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                guard OverlayKeyboard.mayClaim(ticket, in: window) else { return }
                focus()
                // Suppress field-editor completion popups once SwiftUI seats
                // focus on the next runloop turn.
                DispatchQueue.main.async {
                    OverlayFocus.suppressActiveFieldEditor(in: window)
                }
            }
        }
    }
}

/// ⌘Z asks the focused field's own undo stack before the window's.
///
/// SwiftUI's text field editor keeps an undo manager of its own, not the
/// window's, and while it can undo, Edit ▸ Undo goes to it. So with History's
/// search field holding the keyboard, ⌘Z after a Restore brought back a query
/// typed and cleared earlier instead of undoing the Restore the page had just
/// offered to undo (measured on macOS 27: with the field editor's stack empty,
/// the same ⌘Z reaches the window's). A field that ends editing drops its
/// stack anyway, so a field without the keyboard has nothing to forget.
enum FieldEditorUndo {
    /// Empties the focused field editor's own undo stack, never the window's.
    /// Returns whether there was one to empty.
    @MainActor
    @discardableResult
    static func forget(in window: NSWindow?) -> Bool {
        guard let window, let editor = window.firstResponder as? NSTextView,
              let own = editor.undoManager, own !== window.undoManager else { return false }
        own.removeAllActions()
        return true
    }

    /// Empties `control`'s own undo stack, and nothing else: only when the
    /// control is editing and its editor is its window's first responder.
    @MainActor
    @discardableResult
    static func forget(editing control: NSControl?) -> Bool {
        guard let control, let window = control.window, let editor = control.currentEditor(),
              window.firstResponder === editor else { return false }
        return forget(in: window)
    }
}

/// A small colored activity dot: running / idle / needs-attention / exited.
/// The dot that pulses is the one asking for you: an agent waiting on input
/// in a tab you are not looking at. Running needs nothing from you, so it
/// holds still — six working agents should not mean twelve breathing dots.
///
/// The pulse runs as a Core Animation `CABasicAnimation` on a `CALayer`,
/// not SwiftUI's `.symbolEffect(.pulse)` or `repeatForever`:
/// - `CABasicAnimation` executes on the WindowServer GPU with ~0% main-thread
///   CPU and never invalidates SwiftUI's `ViewGraph` (`.symbolEffect(.pulse)`
///   drove 80%+ main-thread CPU at idle across large Boards).
/// - Like `.symbolEffect`, a `CALayer` animation cannot be interrupted or
///   parked mid-breath by an ancestor's `withAnimation` transaction.
struct ActivityDot: View {
    let state: ActivityState
    var size: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if state == .needsAttention, !reduceMotion {
            PulsingDotView()
                .frame(width: size, height: size)
                .opacity(state.showsDot ? 1 : 0)
        } else {
            Circle()
                .fill(state.dotColor)
                .frame(width: size, height: size)
                .opacity(state.showsDot ? 1 : 0)
        }
    }
}

/// GPU-composited pulsing orange dot for `.needsAttention`. Pauses while the
/// hosting window is occluded or minimized.
private struct PulsingDotView: NSViewRepresentable {
    func makeNSView(context: Context) -> DotView { DotView() }
    func updateNSView(_ nsView: DotView, context: Context) { nsView.syncAppearance() }

    final class DotView: NSView {
        private static let pulseKey = "temple.activityDot.pulse"
        private var observer: NSObjectProtocol?

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        required init?(coder: NSCoder) { fatalError() }

        override var wantsUpdateLayer: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            layer?.cornerRadius = bounds.height / 2
            layer?.masksToBounds = true
        }

        override func updateLayer() {
            syncAppearance()
        }

        func syncAppearance() {
            guard let layer else { return }
            layer.cornerRadius = bounds.height / 2
            layer.masksToBounds = true
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer.backgroundColor = NSColor.systemOrange.cgColor
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            if let window {
                observer = NotificationCenter.default.addObserver(
                    forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.syncAnimation() } }
            }
            syncAppearance()
            syncAnimation()
        }

        private func syncAnimation() {
            guard let layer else { return }
            let visible = window?.occlusionState.contains(.visible) ?? false
            if visible {
                guard layer.animation(forKey: Self.pulseKey) == nil else { return }
                let pulse = CABasicAnimation(keyPath: "opacity")
                pulse.fromValue = 1.0
                pulse.toValue = 0.25
                pulse.duration = 0.9
                pulse.autoreverses = true
                pulse.repeatCount = .infinity
                pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                pulse.isRemovedOnCompletion = false
                layer.add(pulse, forKey: Self.pulseKey)
            } else {
                layer.removeAnimation(forKey: Self.pulseKey)
            }
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}
