import SwiftUI
import TempleCore
import TempleTerminalAPI

/// Theme mode (U10): System follows macOS live; Light/Dark override.
public enum ThemePreference: String, CaseIterable, Identifiable, Sendable {
    case system, light, dark
    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
    /// SwiftUI override; `nil` = follow the system.
    public var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
    /// AppKit override for `NSApp.appearance`; `nil` = follow the system.
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

/// User settings, surfaced in the Settings tab (U9) and persisted to
/// `UserDefaults`.
///
/// **Seam for Track C5.** Swap the `UserDefaults` backing for the DB later; the
/// published API is stable.
/// **A stored setting is a decision the user made.** Nothing Temple computes —
/// a detected binary, a resolved font, a default we inferred — is ever written
/// here. Store a guess next to a choice and they become the same bytes: later you
/// can't revisit the guess without risking someone's decision, and you're reduced
/// to migrations that try to divine your own past intent. That's the bug that made
/// Temple launch a stale `claude` (it persisted its own auto-detected path into
/// the very key an override lives in), and the reason detection now lives in
/// `ToolchainModel` and is recomputed every launch rather than saved.
///
/// The corollary, which the types enforce: **absent means undecided**, not
/// "unknown". An empty `claudePath` isn't missing data to be backfilled — it is
/// the user saying "you pick".
@MainActor
public final class SettingsStore: ObservableObject {
    @Published public var fontSize: Double { didSet { write(fontSize, Key.fontSize) } }
    @Published public var fontFamily: String {
        didSet {
            if !loading { fontFamilyChosenThisLaunch = true }
            write(fontFamily, Key.fontFamily)
        }
    }
    /// Whether the family was set while this process ran, rather than read
    /// back from an earlier one. Settings words a missing font differently for
    /// each: one just typed is a mistake to flag; one inherited (the old "SF
    /// Mono" default, a font since removed) is a fact to state, with the way
    /// back. Memory only — it describes this launch, not a setting.
    @Published public private(set) var fontFamilyChosenThisLaunch = false
    @Published public var defaultAgent: Agent { didSet { write(defaultAgent.rawValue, Key.defaultAgent) } }
    /// The agent ⌥ starts (⌥⌘T, ⌥⌘N), as the user chose it; `nil` is "Temple
    /// picks" (`secondAgent`). Kept as chosen when the default changes, even
    /// to this same agent: that choice is the user's, so Temple steps around
    /// it rather than rewriting it, and switching the default back restores it.
    @Published public var chosenSecondAgent: Agent? {
        didSet { write(chosenSecondAgent?.rawValue, Key.secondAgent) }
    }
    @Published public var theme: ThemePreference { didSet { write(theme.rawValue, Key.theme) } }
    /// Empty = "detect it" (see `ToolchainModel`). Only ever set by the user.
    @Published public var claudePath: String { didSet { write(claudePath, Key.claudePath) } }
    @Published public var codexPath: String { didSet { write(codexPath, Key.codexPath) } }
    @Published public var antigravityPath: String { didSet { write(antigravityPath, Key.antigravityPath) } }
    /// Extra CLI arguments appended to every launch (new + resume).
    @Published public var claudeExtraArgs: String { didSet { write(claudeExtraArgs, Key.claudeExtraArgs) } }
    @Published public var codexExtraArgs: String { didSet { write(codexExtraArgs, Key.codexExtraArgs) } }
    @Published public var antigravityExtraArgs: String { didSet { write(antigravityExtraArgs, Key.antigravityExtraArgs) } }

    /// Temple's settings domain. Internal so the Hosts connection manager
    /// keeps its list in the same one (`RemoteHostsModel`).
    let defaults: UserDefaults
    private var loading = false

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loading = true
        // The terminal's own default (`TerminalAppearance`), so the field's
        // placeholder, a fresh install and a reset terminal agree.
        // A non-finite stored size (written by an older build that let "nan"
        // through) is unreadable, not a choice: fall back without rewriting it.
        fontSize = (defaults.object(forKey: Key.fontSize) as? Double).flatMap { $0.isFinite ? $0 : nil }
            ?? Self.shippedFontSize
        // Empty = Ghostty's built-in font (JetBrains Mono). The old default,
        // "SF Mono", is not an installed family on macOS (it lives inside
        // Terminal.app), so Ghostty fell back to its built-in font anyway and
        // Settings named a font no terminal used. A stored choice is kept.
        fontFamily = defaults.string(forKey: Key.fontFamily) ?? ""
        defaultAgent = Agent(rawValue: defaults.string(forKey: Key.defaultAgent) ?? "") ?? .claude
        chosenSecondAgent = defaults.string(forKey: Key.secondAgent).flatMap(Agent.init(rawValue:))
        theme = ThemePreference(rawValue: defaults.string(forKey: Key.theme) ?? "") ?? .system
        claudePath = defaults.string(forKey: Key.claudePath) ?? ""
        codexPath = defaults.string(forKey: Key.codexPath) ?? ""
        antigravityPath = defaults.string(forKey: Key.antigravityPath) ?? ""
        claudeExtraArgs = defaults.string(forKey: Key.claudeExtraArgs) ?? Self.shippedExtraArgs(for: .claude)
        codexExtraArgs = defaults.string(forKey: Key.codexExtraArgs) ?? Self.shippedExtraArgs(for: .codex)
        antigravityExtraArgs = defaults.string(forKey: Key.antigravityExtraArgs) ?? Self.shippedExtraArgs(for: .antigravity)
        loading = false
    }

    /// One setting, one key. The old `persist()` rewrote *every* key on *any*
    /// change, which is how an in-memory default (Temple's own guess at a binary
    /// path) laundered itself into persisted user data the first time someone
    /// dragged the font-size slider.
    private func write(_ value: Any?, _ key: String) {
        guard !loading else { return }
        if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
    }

    /// The agent ⌥ starts: the chosen one, unless it is now the default; then,
    /// as with no choice, the first other agent Temple knows.
    public var secondAgent: Agent {
        if let chosenSecondAgent, chosenSecondAgent != defaultAgent { return chosenSecondAgent }
        return Agent.allCases.first { $0 != defaultAgent } ?? defaultAgent
    }

    /// Build a `TerminalAppearance` (U9 font + U10 resolved scheme) for surfaces.
    public func appearance(scheme: TerminalAppearance.ColorScheme) -> TerminalAppearance {
        TerminalAppearance(fontSize: fontSize,
                           fontFamily: fontFamily.isEmpty ? nil : fontFamily,
                           colorScheme: scheme)
    }

    /// Extra args for an agent, tokenized as a shell would (empty → none).
    /// Inserted right after the binary so they precede subcommands
    /// (`codex ... resume`).
    public func extraArgs(for agent: Agent) -> [String] {
        ShellWords.split(extraArgsText(for: agent))
    }

    /// The user's explicit choice of binary for an agent, or `""` for "detect it"
    /// — which is the default, and what `ToolchainModel` then answers.
    public func overridePath(for agent: Agent) -> String {
        switch agent {
        case .claude: claudePath
        case .codex: codexPath
        case .antigravity: antigravityPath
        }
    }

    public func setOverridePath(_ path: String, for agent: Agent) {
        switch agent {
        case .claude: claudePath = path
        case .codex: codexPath = path
        case .antigravity: antigravityPath = path
        }
    }

    public func extraArgsText(for agent: Agent) -> String {
        switch agent {
        case .claude: claudeExtraArgs
        case .codex: codexExtraArgs
        case .antigravity: antigravityExtraArgs
        }
    }

    public func setExtraArgsText(_ text: String, for agent: Agent) {
        switch agent {
        case .claude: claudeExtraArgs = text
        case .codex: codexExtraArgs = text
        case .antigravity: antigravityExtraArgs = text
        }
    }

    /// The arguments Temple ships with — the code layer, never persisted.
    public nonisolated static func shippedExtraArgs(for agent: Agent) -> String {
        switch agent {
        case .claude: return "--dangerously-skip-permissions"
        case .codex: return "--dangerously-bypass-approvals-and-sandbox"
        case .antigravity: return "--dangerously-skip-permissions"
        }
    }

    /// Back to the shipped arguments by *forgetting* the override, not by
    /// writing the default's text into the key: absent means "Temple's
    /// default", so a later change to the shipped flags reaches this user too.
    public func resetExtraArgs(for agent: Agent) {
        let key = Key.extraArgs(agent)
        loading = true
        setExtraArgsText(Self.shippedExtraArgs(for: agent), for: agent)
        loading = false
        defaults.removeObject(forKey: key)
    }

    /// Back to the terminal's built-in font by forgetting the family, as
    /// `resetExtraArgs` does: no key means "Temple's default". Not a choice
    /// made this launch, so it raises nothing.
    public func resetFontFamily() {
        loading = true
        fontFamily = ""
        loading = false
        defaults.removeObject(forKey: Key.fontFamily)
    }

    /// The font size Temple ships with — the terminal's own default.
    public nonisolated static let shippedFontSize = TerminalAppearance.default.fontSize

    /// Whether this agent's arguments are the shipped ones (by text, which is
    /// what the field shows).
    public func extraArgsAreShipped(for agent: Agent) -> Bool {
        extraArgsText(for: agent) == Self.shippedExtraArgs(for: agent)
    }


    private enum Key {
        static let fontSize = "temple.settings.fontSize"
        static let fontFamily = "temple.settings.fontFamily"
        static let defaultAgent = "temple.settings.defaultAgent"
        static let secondAgent = "temple.settings.secondAgent"
        static let theme = "temple.settings.theme"
        static let claudePath = "temple.settings.claudePath"
        static let codexPath = "temple.settings.codexPath"
        static let claudeExtraArgs = "temple.settings.claudeExtraArgs"
        static let codexExtraArgs = "temple.settings.codexExtraArgs"
        static let antigravityPath = "temple.settings.antigravityPath"
        static let antigravityExtraArgs = "temple.settings.antigravityExtraArgs"
        static func extraArgs(_ agent: Agent) -> String {
            switch agent {
            case .claude: claudeExtraArgs
            case .codex: codexExtraArgs
            case .antigravity: antigravityExtraArgs
            }
        }
    }
}
