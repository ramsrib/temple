import AppKit
import SwiftUI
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

/// Borderless AppKit `NSTextField` that disables macOS AutoFill, QuickType
/// completions, and Writing Tools *before* `super.becomeFirstResponder()`
/// runs — preventing the out-of-process `AutoFillViewService` dropdown flash
/// that SwiftUI `TextField` triggers on macOS 15/26/27.
///
/// Enforced for search/find/filter fields by
/// `DesignRulesTests.testSearchAndFindFieldsUseNoAutoFillTextField`.
final class NoAutoFillTextField: NSTextField {
    var onFocusChange: ((Bool) -> Void)?
    var pendingFocus = false
    /// When true, refuses automatic initial-first-responder selection (e.g.
    /// inside a popover with its own keyboard navigation) and accepts focus
    /// only on mouse click or an explicit focus token request.
    var focusOnClickOnly = false
    private var allowingExplicitFocus = false

    override var acceptsFirstResponder: Bool {
        guard focusOnClickOnly else { return super.acceptsFirstResponder }
        return allowingExplicitFocus || NSApp.currentEvent?.type == .leftMouseDown
    }

    func focusExplicitly(in window: NSWindow) {
        allowingExplicitFocus = true
        defer { allowingExplicitFocus = false }
        window.makeFirstResponder(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if pendingFocus, let window, window.firstResponder !== currentEditor() {
            pendingFocus = false
            focusExplicitly(in: window)
        }
    }

    override func becomeFirstResponder() -> Bool {
        isAutomaticTextCompletionEnabled = false
        contentType = nil
        if let editor = window?.fieldEditor(true, for: self) as? NSTextView {
            OverlayFocus.suppressFieldEditorPopups(editor)
        }
        let accepted = super.becomeFirstResponder()
        if accepted {
            // Another field (e.g. Board composer `followsControl`) may have
            // hidden the shared window field editor's caret before unmounting.
            (currentEditor() as? NSTextView)?.insertionPointColor = .textColor
            OverlayFocus.suppressFieldEditorPopups(for: self)
            onFocusChange?(true)
        }
        return accepted
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocusChange?(false)
    }
}

/// Reusable `NSViewRepresentable` over `NoAutoFillTextField` for search, find,
/// and filter inputs. Keeps `placeholderString == nil` so `AutoFillViewService`
/// has no placeholder text to match heuristics against.
struct NoAutoFillField: NSViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat = 13
    var accessibilityLabel: String? = nil
    var focusToken: Int = 0
    var focusOnClickOnly: Bool = false
    var onFocusChange: ((Bool, NSControl?) -> Void)? = nil
    var onSubmit: (() -> Void)? = nil
    var onExitCommand: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NoAutoFillTextField {
        let field = NoAutoFillTextField()
        field.focusOnClickOnly = focusOnClickOnly
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = .labelColor
        field.lineBreakMode = .byClipping
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.placeholderString = nil
        field.contentType = nil
        field.isAutomaticTextCompletionEnabled = false
        field.allowsEditingTextAttributes = false
        field.delegate = context.coordinator
        field.stringValue = text
        if let accessibilityLabel { field.setAccessibilityLabel(accessibilityLabel) }
        field.onFocusChange = { [weak field, weak coordinator = context.coordinator] focused in
            DispatchQueue.main.async {
                coordinator?.parent.onFocusChange?(focused, focused ? field : nil)
            }
        }
        return field
    }

    func updateNSView(_ field: NoAutoFillTextField, context: Context) {
        context.coordinator.parent = self
        field.isAutomaticTextCompletionEnabled = false
        field.contentType = nil
        if field.stringValue != text { field.stringValue = text }
        if let accessibilityLabel { field.setAccessibilityLabel(accessibilityLabel) }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            if let window = field.window {
                if window.firstResponder !== field.currentEditor() {
                    field.focusExplicitly(in: window)
                }
            } else {
                field.pendingFocus = true
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NoAutoFillField
        var lastFocusToken: Int

        init(_ parent: NoAutoFillField) {
            self.parent = parent
            self.lastFocusToken = parent.focusToken
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                OverlayFocus.suppressFieldEditorPopups(for: field)
                parent.onFocusChange?(true, field)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value { parent.text = value }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange?(false, nil)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.cancelOperation(_:)), let onExit = parent.onExitCommand {
                onExit()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)), let onSubmit = parent.onSubmit {
                onSubmit()
                return true
            }
            return false
        }
    }
}

/// Single-line search/find/filter input backed by `NoAutoFillTextField`, with
/// placeholder text drawn in SwiftUI underneath so macOS AutoFill never flashes
/// a suggestion dropdown on focus.
struct NoAutoFillSearchInput: View {
    let placeholder: String
    @Binding var text: String
    var fontSize: CGFloat = 13
    var accessibilityLabel: String? = nil
    var focusToken: Int = 0
    var onFocusChange: ((Bool, NSControl?) -> Void)? = nil
    var onSubmit: (() -> Void)? = nil
    var onExitCommand: (() -> Void)? = nil

    var body: some View {
        ZStack(alignment: .leading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.system(size: fontSize))
                    .foregroundStyle(Palette.quietText)
                    .lineLimit(1)
                    .padding(.leading, 2)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            NoAutoFillField(
                text: $text,
                fontSize: fontSize,
                accessibilityLabel: accessibilityLabel ?? placeholder,
                focusToken: focusToken,
                onFocusChange: onFocusChange,
                onSubmit: onSubmit,
                onExitCommand: onExitCommand
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: ceil(fontSize + 6))
    }
}

/// Multi-line wrapping `NSTextField` backed by `NoAutoFillTextField`, sized
/// between `minLines` and `maxLines` lines so prompt composers stay 3 lines
/// tall until a fourth line is typed and never flash macOS AutoFill popups.
struct NoAutoFillMultilineField: NSViewRepresentable {
    @Binding var text: String
    var fontSize: CGFloat = 14
    var minLines: Int = 3
    var maxLines: Int = 8
    var accessibilityLabel: String? = nil
    var focusToken: Int = 0
    var onFocusChange: ((Bool, NSControl?) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NoAutoFillTextField {
        let field = NoAutoFillTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.textColor = .labelColor
        field.lineBreakMode = .byWordWrapping
        field.usesSingleLineMode = false
        field.cell?.wraps = true
        field.cell?.isScrollable = false
        field.placeholderString = nil
        field.contentType = nil
        field.isAutomaticTextCompletionEnabled = false
        field.allowsEditingTextAttributes = false
        field.delegate = context.coordinator
        field.stringValue = text
        if let accessibilityLabel { field.setAccessibilityLabel(accessibilityLabel) }
        field.onFocusChange = { [weak field, weak coordinator = context.coordinator] focused in
            DispatchQueue.main.async {
                coordinator?.parent.onFocusChange?(focused, focused ? field : nil)
            }
        }
        return field
    }

    func updateNSView(_ field: NoAutoFillTextField, context: Context) {
        context.coordinator.parent = self
        field.isAutomaticTextCompletionEnabled = false
        field.contentType = nil
        if field.stringValue != text {
            field.stringValue = text
            field.invalidateIntrinsicContentSize()
        }
        if let accessibilityLabel { field.setAccessibilityLabel(accessibilityLabel) }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            if let window = field.window {
                if window.firstResponder !== field.currentEditor() {
                    field.focusExplicitly(in: window)
                }
            } else {
                field.pendingFocus = true
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NoAutoFillTextField, context: Context) -> CGSize? {
        let width = proposal.width ?? 260
        let font = nsView.font ?? NSFont.systemFont(ofSize: fontSize)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let minHeight = CGFloat(minLines) * lineHeight
        let maxHeight = CGFloat(maxLines) * lineHeight
        let measured = nsView.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(1, width), height: .greatestFiniteMagnitude)).height ?? minHeight
        return CGSize(width: width, height: min(maxHeight, max(minHeight, ceil(measured))))
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NoAutoFillMultilineField
        var lastFocusToken: Int

        init(_ parent: NoAutoFillMultilineField) {
            self.parent = parent
            self.lastFocusToken = parent.focusToken
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? NSTextField {
                OverlayFocus.suppressFieldEditorPopups(for: field)
                parent.onFocusChange?(true, field)
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let value = field.stringValue
            if parent.text != value {
                parent.text = value
                field.invalidateIntrinsicContentSize()
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onFocusChange?(false, nil)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                textView.insertNewlineIgnoringFieldEditor(nil)
                return true
            }
            return false
        }
    }
}
