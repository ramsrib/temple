import AppKit
import TempleTerminalAPI

/// The one owner of the keyboard while a floating panel is up (⌘K, the ⌘N
/// picker, the ⌘/ card).
///
/// A panel's field can only take the keyboard once SwiftUI has drawn it, a
/// turn or more after the chord, and keys queued behind the chord used to
/// land in whatever had the keyboard before: History's search field, or a
/// live terminal. So in the same call that presents a panel, an inert
/// responder in the window takes the keyboard (it swallows every key that
/// reaches it; menu and router shortcuts act before it is asked), and the
/// panel's field takes it from there when it mounts, once per presentation.
/// While a panel is up nothing else may take it (`OverlayKeyboard`: terminal
/// focus and History's search wait). Going from one panel to another keeps
/// the keyboard in the panels. Putting the last one away gives it back by
/// intent: to whatever the panel's action asked to focus (a session it
/// opened, History it bridged to), else to the control that had it before.
@MainActor
public final class OverlayFocus {
    private weak var inert: NSView?
    /// The floating panels that own the keyboard while up.
    enum Panel: Equatable {
        /// ⌘K, the command palette.
        case palette
        /// ⌘N, the new-session project picker.
        case picker
        /// ⌘/, the keyboard shortcuts card.
        case shortcuts
    }

    /// The panel up now; nil when none.
    private(set) var panel: Panel?
    /// One per presentation (and per panel-to-panel hand-over). The view
    /// that draws a panel passes it to its host (`panelMounted`).
    public private(set) var token = 0
    private var claimedToken = 0
    /// The control or view that had the keyboard before the first panel:
    /// a text control (never the shared field editor), or a terminal view.
    private weak var restoreTarget: NSView?
    /// Hands the keyboard to the active terminal; the app model sets it.
    var focusActiveTerminal: () -> Void = {}

    public init() {}

    /// The panel field that took the keyboard for this presentation.
    private weak var claimedField: NSTextField?
    /// The hosting view of the panel up now.
    private weak var currentHost: NSView?
    /// OverlayFocus itself is moving the keyboard: the inert responder lets
    /// it go only then while a panel is up.
    static private(set) var handingOver = false

    /// The inert responder, in the app's window.
    func attach(inert: NSView) {
        self.inert = inert
        (inert as? OverlayInertResponder)?.owner = self
        OverlayKeyboard.onAdmissionRefused = { [weak self] in
            // After AppKit has finished seating the window itself.
            DispatchQueue.main.async { self?.reseat() }
        }
    }

    /// A terminal refused the keyboard while a panel held it, and AppKit
    /// left the window as the first responder: the panel's field (or the
    /// inert responder) takes it back.
    private func reseat() {
        guard OverlayKeyboard.isHeld, let inert, let window = inert.window,
              window.firstResponder == nil || window.firstResponder === window else { return }
        if let field = claimedField, field.window === window {
            hand(window, to: field)
            Self.suppressFieldEditorPopups(for: field)
        } else {
            hand(window, to: inert)
        }
    }

    private func hand(_ window: NSWindow, to responder: NSResponder) {
        Self.handingOver = true
        defer { Self.handingOver = false }
        window.makeFirstResponder(responder)
    }

    /// The app model's panel flags changed: `panel` is the one up now.
    func panelChanged(to panel: Panel?) {
        guard panel != self.panel else { return }
        let previous = self.panel
        self.panel = panel
        token += 1
        // Without a window (a model in a test) there is no keyboard to own.
        guard let inert, let window = inert.window else { return }
        if panel != nil {
            if previous == nil { restoreTarget = Self.owner(of: window.firstResponder, inert: inert) }
            claimedField = nil
            currentHost = nil
            OverlayKeyboard.hold()
            OverlayKeyboard.placeholder = inert
            hand(window, to: inert)
        } else {
            // The panel's field gives the keyboard back to the inert
            // responder first (still held, so it is accepted): until it is
            // handed on, keys go nowhere rather than into a dying field.
            hand(window, to: inert)
            claimedField = nil
            currentHost = nil
            let target = restoreTarget
            restoreTarget = nil
            // Releasing makes again the request the panel's action made while
            // it held the keyboard (⌘N's new session, a tab ⌘1 activated):
            // that is where the keyboard goes.
            OverlayKeyboard.release()
            let epoch = OverlayKeyboard.epoch
            // A turn later, so that whatever the panel's action focuses after
            // putting the panel away (⌘K's chosen session) has asked first.
            DispatchQueue.main.async { [weak self] in self?.restore(target, epoch: epoch) }
        }
    }

    /// Gives the keyboard back to `target` unless someone asked for it since
    /// the release, or took it directly (a click, AppKit): only from the
    /// inert responder, or from nobody.
    private func restore(_ target: NSView?, epoch: Int) {
        guard OverlayKeyboard.epoch == epoch, !OverlayKeyboard.isHeld,
              !OverlayKeyboard.requestedSinceChange, let inert, let window = inert.window,
              window.firstResponder === inert || window.firstResponder == nil
                || window.firstResponder === window else { return }
        if let target, target.window === window, !target.isHiddenOrHasHiddenAncestor,
           window.makeFirstResponder(target) {
            // A text field selects all when it takes the keyboard; put the
            // caret back at the end, where typing left it.
            if let editor = window.firstResponder as? NSTextView {
                editor.setSelectedRange(NSRange(location: (editor.string as NSString).length, length: 0))
            }
        } else {
            focusActiveTerminal()
        }
    }

    /// A panel's hosting view is ready for presentation `token` (in a
    /// window, laid out, or updated): its first text field takes the
    /// keyboard, once for that presentation. Called on every such moment
    /// until it has (SwiftUI builds the field a pass or more after the
    /// host appears), and again for a host SwiftUI kept across a close and
    /// reopen. The presentation counts as claimed only once the field's
    /// editor really is the first responder.
    func panelMounted(_ host: NSView, token: Int) {
        guard token == self.token, panel != nil else { return }
        currentHost = host
        guard let inert, let window = host.window, window === inert.window,
              let field = Self.firstTextField(in: host) else { return }
        if claimedToken == token {
            // Re-apply suppression if the field regained focus after a click or
            // responder recovery — macOS 27 resets field-editor completion flags.
            if let editor = field.currentEditor(), window.firstResponder === editor {
                Self.suppressFieldEditorPopups(for: field)
            }
            return
        }
        // Already in the panel (a click into its field): that is the claim.
        if let holder = window.firstResponder as? NSView, holder.isDescendant(of: host) {
            Self.suppressFieldEditorPopups(for: field)
            claimed(field, token: token)
            return
        }
        hand(window, to: field)
        if let editor = field.currentEditor(), window.firstResponder === editor {
            Self.suppressFieldEditorPopups(for: field)
            claimed(field, token: token)
        } else if window.firstResponder !== inert {
            // Refused: the inert responder keeps the keyboard until the next try.
            hand(window, to: inert)
        }
    }

    static func suppressFieldEditorPopups(for field: NSTextField) {
        field.isAutomaticTextCompletionEnabled = false
        guard let textView = field.currentEditor() as? NSTextView else { return }
        suppressFieldEditorPopups(textView)
    }

    static func suppressActiveFieldEditor(in window: NSWindow?) {
        guard let window else { return }
        if let textView = window.firstResponder as? NSTextView, textView.isFieldEditor {
            if let field = textView.delegate as? NSTextField {
                field.isAutomaticTextCompletionEnabled = false
            }
            suppressFieldEditorPopups(textView)
        }
        // SwiftUI's `@FocusState` can flip a turn before AppKit seats the
        // field editor, so check again on the next runloop turn.
        DispatchQueue.main.async { [weak window] in
            guard let textView = window?.firstResponder as? NSTextView, textView.isFieldEditor else { return }
            if let field = textView.delegate as? NSTextField {
                field.isAutomaticTextCompletionEnabled = false
            }
            suppressFieldEditorPopups(textView)
        }
    }

    /// Suppresses macOS QuickType/text-completion, Writing Tools, and
    /// substitution popups on the active field editor the instant a
    /// command/search field takes focus.
    static func suppressFieldEditorPopups(_ textView: NSTextView) {
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        if #available(macOS 15.0, *) {
            textView.writingToolsBehavior = .none
        }
    }

    private func claimed(_ field: NSTextField, token: Int) {
        claimedToken = token
        claimedField = field
    }

    /// A mouse-down inside the panel up now: the inert responder lets the
    /// keyboard go to it, so a click into the panel's field always works.
    func isClickInCurrentPanel(_ event: NSEvent?) -> Bool {
        guard OverlayKeyboard.isHeld, let event,
              [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type),
              let host = currentHost, let window = host.window, event.window === window else { return false }
        return host.bounds.contains(host.convert(event.locationInWindow, from: nil))
    }

    static func firstTextField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        for sub in view.subviews { if let field = firstTextField(in: sub) { return field } }
        return nil
    }

    /// What to give the keyboard back to: a field editor stands for the
    /// control it edits; the window itself or the inert responder for nothing.
    static func owner(of responder: NSResponder?, inert: NSView) -> NSView? {
        if let editor = responder as? NSTextView, editor.isFieldEditor, let control = editor.delegate as? NSView {
            return control
        }
        guard let view = responder as? NSView, view !== inert else { return nil }
        return view
    }
}

/// A panel host's link to OverlayFocus: the presentation it is drawn for,
/// handed over on every update and readiness moment, so a host SwiftUI keeps
/// across a close and reopen hands the new presentation over too.
@MainActor
final class PanelHandOver {
    private var token: Int?
    private weak var focus: OverlayFocus?

    /// SwiftUI updated the panel: the presentation it is drawn for now.
    func update(_ host: NSView, token: Int, focus: OverlayFocus) {
        self.token = token
        self.focus = focus
        ready(host)
    }

    /// The host moved into a window or laid out (`PanelHostingView`).
    func ready(_ host: NSView) {
        guard let token, let focus else { return }
        focus.panelMounted(host, token: token)
    }
}

/// Holds the keyboard for a panel that has not taken it yet (or has no
/// field, like the ⌘/ card), and swallows every key that reaches it. Key
/// equivalents (the menus) and Temple's key router act before a key gets
/// here, so Esc and the shortcuts still work; nothing else is classified.
class OverlayInertResponder: NSView {
    weak var owner: OverlayFocus?
    override var acceptsFirstResponder: Bool { OverlayKeyboard.isHeld }
    /// While a panel is up the keyboard goes on only to the panel: handed by
    /// OverlayFocus, or by a click inside the panel. AppKit handing it to
    /// anything else is refused here.
    override func resignFirstResponder() -> Bool {
        guard !OverlayKeyboard.isHeld || OverlayFocus.handingOver
                || owner?.isClickInCurrentPanel(NSApp.currentEvent) == true else { return false }
        return super.resignFirstResponder()
    }
    override func keyDown(with event: NSEvent) {}
    override func keyUp(with event: NSEvent) {}
    override func doCommand(by selector: Selector) {}
    override func insertText(_ insertString: Any) {}
}
