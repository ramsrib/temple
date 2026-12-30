import AppKit

/// The command a surface spawns in its PTY — e.g. `TranscriptSummary.resume`.
public struct TerminalCommand: Sendable, Equatable {
    public var argv: [String]
    public var cwd: String
    public var env: [String: String]

    public init(argv: [String], cwd: String, env: [String: String] = [:]) {
        self.argv = argv
        self.cwd = cwd
        self.env = env
    }
}

public enum TerminalProcessState: Sendable, Equatable {
    case notStarted
    case running(pid: pid_t)
    case exited(status: Int32)
}

/// A program status report (OSC 7501) for one record, as the program sent
/// it: what it says it is doing. The terminal checked it against the
/// specification; `title` and `message` are still untrusted program text,
/// shown as text and never read for meaning.
public struct ProgramStatusReport: Sendable, Equatable {
    public enum State: String, Sendable, Equatable {
        case idle, working, done, blocked, error
        /// Not a state: removes the record and every record beneath it
        /// (all records, for the root).
        case clear
    }

    /// What a blocked program needs from you.
    public enum Kind: String, Sendable, Equatable {
        case permission, question, auth
    }

    public var state: State
    public var kind: Kind?
    /// 0 to 100.
    public var progress: Int?
    /// The record, a `/`-separated path; empty for the root record, the
    /// program itself.
    public var id: String
    /// The program's own stable name, such as `claude-code`.
    public var app: String?
    public var title: String?
    public var message: String?

    public init(state: State, kind: Kind? = nil, progress: Int? = nil, id: String = "", app: String? = nil,
                title: String? = nil, message: String? = nil) {
        self.state = state; self.kind = kind; self.progress = progress; self.id = id
        self.app = app; self.title = title; self.message = message
    }

    public var isRoot: Bool { id.isEmpty }
}

/// Settings (U9) + theme (U10) → surface. System theme resolves to light/dark
/// before it reaches a surface.
public struct TerminalAppearance: Sendable, Equatable {
    public enum ColorScheme: Sendable, Equatable {
        case light, dark
    }

    public var fontSize: Double
    public var fontFamily: String?
    public var colorScheme: ColorScheme

    public init(fontSize: Double = 14, fontFamily: String? = nil, colorScheme: ColorScheme = .dark) {
        self.fontSize = fontSize
        self.fontFamily = fontFamily
        self.colorScheme = colorScheme
    }

    public static let `default` = TerminalAppearance()
}

@MainActor
public protocol TerminalSurface: AnyObject {
    /// The render-owning subview (ADR-003).
    var view: NSView { get }
    var delegate: TerminalSurfaceDelegate? { get set }
    var processState: TerminalProcessState { get }

    /// Spawn in the surface's PTY.
    func start(_ command: TerminalCommand) throws
    func focus()
    /// Live: font size + light/dark palette (U9/U10).
    func apply(_ appearance: TerminalAppearance)
    /// Polite: exit sequence / SIGTERM.
    func requestGracefulExit()
    /// Escalation: SIGKILL + reap.
    func terminate()
    /// Free the native surface now. Called when the tab that owns it is
    /// removed, so teardown happens at a known point on the main actor rather
    /// than whenever ARC gets to it. A released surface is inert;
    /// `processState` is unchanged.
    func release()

    // Find in the terminal (⌘F). The surface owns matching and highlighting;
    // the host draws the bar and reports the count.
    /// Search the scrollback for `needle`, replacing any current search. An
    /// empty needle clears the highlights.
    func search(_ needle: String)
    /// Move the selected match; no-op without an active search.
    func navigateSearch(_ direction: TerminalSearchDirection)
    /// Tear the search down (highlights and count go with it).
    func endSearch()
    /// The non-blank lines on screen, top to bottom, trailing spaces
    /// trimmed. The visible rows of a line the terminal soft-wrapped come
    /// back joined; rows scrolled off screen are not read.
    func visibleLines() -> [String]
    /// Types `text` as a paste, then presses Return, after anything already
    /// being handed over (a drop) has been typed. `stillWanted` is asked at
    /// the hand-off and again before Return: the program may have begun to
    /// ask something meanwhile, which Return would answer. The command
    /// line's `send`.
    func typeMessage(_ text: String, stillWanted: @escaping @MainActor (TypingStep) -> Bool) async -> TypedMessage
    /// Hold PTY/surface resizes briefly while an app-driven split animation
    /// (e.g. ⌘B sidebar toggle) is in flight, pushing the settled size once
    /// it lands.
    func holdResizeForAnimation()
}

/// Where `typeMessage` asks `stillWanted`.
public enum TypingStep: Equatable, Sendable {
    /// Before the paste, at the hand-off.
    case paste
    /// Before Return.
    case enter
}

/// How far `typeMessage` got.
public enum TypedMessage: Equatable, Sendable {
    /// The paste and its Return.
    case typed
    /// Nothing: the terminal or its process was gone, or it was no longer wanted.
    case notTyped
    /// The paste, but no Return: no longer wanted (or the terminal ended) in between.
    case pastedOnly
}

/// What a drop or a paste hands over.
public enum TerminalHandoff {
    /// The folder (under the temporary directory's `Temple`) where an
    /// image with no file of its own (pasted, or dragged from a browser)
    /// is written before its path is handed over.
    public static let spilledImagesFolder = "dropped-images"
}

public enum TerminalSearchDirection: Sendable, Equatable {
    case next, previous
}

/// Searching is optional: a surface that can't (the stub, test doubles) simply
/// does nothing, and the host's bar shows no count.
public extension TerminalSurface {
    /// Surfaces with nothing native to free (the stub, test doubles).
    func release() {}
    func search(_ needle: String) {}
    func navigateSearch(_ direction: TerminalSearchDirection) {}
    func endSearch() {}
    func visibleLines() -> [String] { [] }
    func typeMessage(_ text: String, stillWanted: @escaping @MainActor (TypingStep) -> Bool) async -> TypedMessage { .notTyped }
    func holdResizeForAnimation() {}
}

@MainActor
public protocol TerminalSurfaceDelegate: AnyObject {
    func surface(_ surface: TerminalSurface, didChangeState state: TerminalProcessState)
    func surface(_ surface: TerminalSurface, didUpdateTitle title: String)
    /// The terminal titled itself with its own pwd (libghostty's stand-in
    /// when the program sets an empty title, or reports a pwd before any
    /// title): a title change for every activity signal, but not the
    /// program's title, so nothing shows or keeps it. Defaults to nothing.
    func surface(_ surface: TerminalSurface, didUpdateStandInTitle title: String)

    // Attention signals → activity dots + native notifications (UX "Notifications").
    /// Terminal bell.
    func surfaceDidRing(_ surface: TerminalSurface)
    /// OSC 9 / OSC 777.
    func surface(_ surface: TerminalSurface, didPostNotification title: String, body: String)
    /// OSC 7501: the program reported its own state. Defaults to nothing.
    func surface(_ surface: TerminalSurface, didReportProgramStatus report: ProgramStatusReport)

    /// The user submitted input in the surface (pressed Return with no
    /// modifiers) — a strong signal the agent is now working (Item E). Default
    /// no-op so existing conformers need not implement it.
    func surfaceDidSubmitInput(_ surface: TerminalSurface)

    /// Something was delivered toward the agent's terminal: any key press
    /// (keypad Enter, a single key, ⌘V's paste, Esc), committed IME text, a
    /// drop's text, and mouse input the program captures (a click, release,
    /// drag or scroll while it has mouse reporting on). Coarser than `surfaceDidSubmitInput` and only evidence
    /// that the agent may have been given something: it changes no
    /// activity. Default no-op.
    func surfaceDidReceiveInput(_ surface: TerminalSurface)

    /// ⌃Z was pressed. The key goes to the program as always; a program that
    /// suspends itself on it has no shell here to resume it (ADR-064).
    /// Default no-op.
    func surfaceDidReceiveSuspendKey(_ surface: TerminalSurface)

    /// Files from this Mac handed to the terminal: dropped on it, or pasted
    /// with ⌘V (a copied file, or an image with no text, such as a
    /// screenshot taken to the clipboard). Answers the paths to type, in
    /// order, or nil to type nothing (the delegate has said why). A tab on
    /// another machine copies them there first. Default: their paths here.
    func surface(_ surface: TerminalSurface, pathsToType files: [URL]) async -> [String]?
    /// An image with no file of its own (a ⌘V of a screenshot, a drag from
    /// a browser) couldn't be written to one, so nothing was typed; the
    /// system's error.
    func surface(_ surface: TerminalSurface, couldNotSaveImage error: String)

    /// The user ⌘-clicked a link: a URL, or a path as it was printed. It is
    /// the program's text, so the delegate decides what may open. Defaults
    /// to nothing.
    func surface(_ surface: TerminalSurface, didClickLink link: String)

    // Search, as seen from the terminal's side. All default to no-ops.
    /// The terminal itself asked for a search (a keybind inside it, e.g. ⌘E
    /// "use selection for find"); `needle` is what it wants searched, if any.
    func surface(_ surface: TerminalSurface, didStartSearch needle: String?)
    /// The terminal ended the search on its own (Esc in a focused terminal).
    func surfaceDidEndSearch(_ surface: TerminalSurface)
    /// Number of matches for the current needle; `nil` while unknown.
    func surface(_ surface: TerminalSurface, didUpdateSearchTotal total: Int?)
    /// Zero-based index of the highlighted match; `nil` when none is selected.
    func surface(_ surface: TerminalSurface, didUpdateSearchSelected selected: Int?)
}

public extension TerminalSurfaceDelegate {
    func surface(_ surface: TerminalSurface, didReportProgramStatus report: ProgramStatusReport) {}
    func surfaceDidSubmitInput(_ surface: TerminalSurface) {}
    func surface(_ surface: TerminalSurface, didUpdateStandInTitle title: String) {}
    func surfaceDidReceiveInput(_ surface: TerminalSurface) {}
    func surfaceDidReceiveSuspendKey(_ surface: TerminalSurface) {}
    func surface(_ surface: TerminalSurface, pathsToType files: [URL]) async -> [String]? { files.map(\.path) }
    func surface(_ surface: TerminalSurface, couldNotSaveImage error: String) {}
    func surface(_ surface: TerminalSurface, didClickLink link: String) {}
    func surface(_ surface: TerminalSurface, didStartSearch needle: String?) {}
    func surfaceDidEndSearch(_ surface: TerminalSurface) {}
    func surface(_ surface: TerminalSurface, didUpdateSearchTotal total: Int?) {}
    func surface(_ surface: TerminalSurface, didUpdateSearchSelected selected: Int?) {}
}

@MainActor
public protocol TerminalSurfaceFactory {
    /// Born with current Settings/theme.
    func makeSurface(appearance: TerminalAppearance) -> TerminalSurface
}
