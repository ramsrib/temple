import SwiftUI
import AppKit
import TempleCore

enum TabColorMark: String, CaseIterable, Identifiable {
    case red, orange, yellow, green, blue, purple, pink

    var id: String { rawValue }
    var label: String { rawValue.capitalized }

    var nsColor: NSColor {
        let (light, dark): ((CGFloat, CGFloat, CGFloat), (CGFloat, CGFloat, CGFloat)) = switch self {
        // Curated, calm sRGB swatches tuned for light and dark chrome:
        // clearly distinct hues (red vs. pink no longer collide) and a warm
        // ochre yellow that stays legible on white without turning neon.
        case .red:    ((0.84, 0.27, 0.27), (0.93, 0.41, 0.41))
        case .orange: ((0.84, 0.46, 0.14), (0.94, 0.60, 0.29))
        case .yellow: ((0.76, 0.58, 0.09), (0.91, 0.76, 0.28))
        case .green:  ((0.18, 0.60, 0.36), (0.31, 0.77, 0.49))
        case .blue:   ((0.19, 0.49, 0.82), (0.38, 0.66, 0.96))
        case .purple: ((0.49, 0.34, 0.79), (0.67, 0.53, 0.95))
        case .pink:   ((0.79, 0.29, 0.56), (0.92, 0.48, 0.72))
        }
        let l = NSColor(srgbRed: light.0, green: light.1, blue: light.2, alpha: 1)
        let d = NSColor(srgbRed: dark.0, green: dark.1, blue: dark.2, alpha: 1)
        return NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? d : l
        }
    }

    var color: Color { Color(nsColor: nsColor) }
}

extension TabColorMark {
    /// The colour a session was marked with, if any.
    @MainActor
    static func color(for session: SessionKey?, in model: AppModel) -> Color? {
        session
            .flatMap { model.overlay.color(for: $0) }
            .flatMap(TabColorMark.init(rawValue:))?
            .color
    }

    /// A list row's fill: a marked row is a quiet wash of its colour, deeper
    /// when selected or under the pointer, so the mark you gave a tab is what
    /// you scan for in ⌘K and the ⌃⇥ switcher as well as in the strip.
    /// Unmarked rows keep the neutral selection and hover fills. The sidebar
    /// and History rows are the deliberate exceptions: at their density a 3pt
    /// leading bar says the same thing without tinting the whole line.
    static func rowFill(_ mark: Color?, selected: Bool, hovering: Bool) -> Color {
        if let mark { return Palette.markWash(mark, selected: selected, hovering: hovering) }
        return selected ? Palette.selectionFill : hovering ? Palette.hoverFill : .clear
    }
}

// MARK: - Adaptive color helper

extension Color {
    /// A color that resolves differently in light vs. dark appearance.
    init(light: NSColor, dark: NSColor) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        })
    }
}

private func mono(light lw: CGFloat, _ la: CGFloat, dark dw: CGFloat, _ da: CGFloat) -> Color {
    Color(light: NSColor(white: lw, alpha: la), dark: NSColor(white: dw, alpha: da))
}

/// Temple's monochrome, Codex-desktop palette. One neutral near-black/gray
/// system — no blue anywhere. Semantic tokens only; tune here, never hardcode
/// grays at call sites. Every token adapts to light vs. dark.
enum Palette {
    /// App-wide tint. Neutral graphite so native controls (segmented pickers,
    /// focus rings, text cursors, toggles) render gray instead of system blue.
    static let accent = Color(light: NSColor(white: 0.34, alpha: 1),
                              dark: NSColor(white: 0.80, alpha: 1))

    /// Selected sidebar row / palette result — a subtle lighter-gray wash.
    static let selectionFill = mono(light: 0.0, 0.085, dark: 1.0, 0.13)

    /// Muted trough behind the titlebar tab strip when tabs are open, so the
    /// active tab pops forward in `activeTabSurface` instead of looking shaded.
    static let tabStripBackground = Color(
        light: NSColor(srgbRed: 0.945, green: 0.945, blue: 0.950, alpha: 1),
        dark: NSColor(srgbRed: 0.065, green: 0.065, blue: 0.072, alpha: 1)
    )

    /// Opaque hairline shared by the titlebar tab strip's bottom divider and
    /// `AttachedTabShape`'s open-bottom outline. Using an opaque pre-blended
    /// colour prevents translucent alpha stacking (a bright hotspot) where the
    /// concave bottom flares meet the 1 pt horizontal divider.
    static let tabStripHairline = Color(
        light: NSColor(srgbRed: 0.86, green: 0.86, blue: 0.87, alpha: 1),
        dark: NSColor(srgbRed: 0.20, green: 0.20, blue: 0.21, alpha: 1)
    )

    /// Crisper opaque outline for the active attached tab silhouette so it
    /// separates cleanly even when surrounded on both sides by coloured tabs.
    /// Kept opaque so the concave bottom flares never alpha-stack over
    /// `tabStripHairline`.
    static let activeTabStroke = Color(
        light: NSColor(srgbRed: 0xB8 / 255.0, green: 0xB8 / 255.0, blue: 0xC0 / 255.0, alpha: 1),
        dark: NSColor(srgbRed: 0x50 / 255.0, green: 0x50 / 255.0, blue: 0x58 / 255.0, alpha: 1)
    )

    /// Subtle upward lift shadow on the active tab's open-bottom outline.
    static let activeTabLiftShadow = mono(light: 0.0, 0.10, dark: 0.0, 0.50)

    /// Active tab surface in the titlebar: pure white (`#FFFFFF`, Adwaita Light)
    /// in light mode and `#1C1C1F` (Adwaita Dark) in dark mode so active
    /// session tabs merge seamlessly into the terminal pane below.
    static let activeTabSurface = Color(
        light: NSColor(white: 1.0, alpha: 1),
        dark: NSColor(srgbRed: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1F / 255.0, alpha: 1)
    )

    /// Hover / pressed fill on interactive rows.
    /// Clearly fainter than the selection (design audit, 2026-11: at 0.05
    /// against 0.085 a row under the pointer read as a second selection).
    static let hoverFill = mono(light: 0.0, 0.03, dark: 1.0, 0.045)

    /// Neutral control fill (search field, "New session", chips).
    static let controlFill = mono(light: 0.0, 0.06, dark: 1.0, 0.08)

    /// Hairline rules and separators.
    static let hairline = mono(light: 0.0, 0.11, dark: 1.0, 0.13)

    /// A faint grouped-surface fill for cards / panels (Settings sections).
    /// Quieter than `controlFill` so nested controls read as distinct.
    static let surfaceFill = mono(light: 0.0, 0.035, dark: 1.0, 0.05)

    /// A colour mark's wash over a row, at the strength of the neutral fills
    /// it stands in for. Alphas adapt like every other token here: a fixed
    /// 24% of a saturated colour is a strong pastel on white next to the
    /// 8.5% grey selection, so a marked row read as MORE selected than the
    /// selection in light mode — the mirror of the dark-mode bug that shipped.
    static func markWash(_ mark: Color, selected: Bool, hovering: Bool) -> Color {
        let alpha: (light: Double, dark: Double) =
            selected ? (0.14, 0.22) : hovering ? (0.09, 0.14) : (0.055, 0.09)
        let base = NSColor(mark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            var resolved = base
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.usingColorSpace(.sRGB) ?? base
            }
            return resolved.withAlphaComponent(isDark ? alpha.dark : alpha.light)
        })
    }

    /// Top-edge tint for a coloured active tab's top-to-bottom fade: keeps the
    /// session's colour clearly visible across the top of the tab while fading
    /// to pure `activeTabSurface` before the bottom edge so the tab stays
    /// brighter than surrounding coloured tabs and merges cleanly into the
    /// terminal below.
    static func activeTabTopWash(_ mark: Color) -> Color {
        let base = NSColor(mark)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            var resolved = base
            appearance.performAsCurrentDrawingAppearance {
                resolved = base.usingColorSpace(.sRGB) ?? base
            }
            return resolved.withAlphaComponent(isDark ? 0.20 : 0.12)
        })
    }

    /// Text on `accent` (a primary button): white on light mode's graphite,
    /// near-black on dark mode's light gray, where white was unreadable.
    static let onAccent = Color(light: NSColor(white: 1, alpha: 1), dark: NSColor(white: 0.08, alpha: 1))

    /// A closed session's title in the sidebar: a clear step below the open
    /// sessions' primary, so open reads as open without a box around them
    /// (round 3; 0.82 was too faint a step to read). Slightly lifted from
    /// 0.50/0.48 (~4.6:1 / ~6:1) to 0.54/0.58 for better dark-mode scanning
    /// while keeping open rows clearly dominant.
    static let closedRowText = mono(light: 0, 0.54, dark: 1, 0.58)

    /// The Board: columns sit a little below the page and cards lie on them,
    /// in both appearances. In dark, from the back: the sidebar, the columns,
    /// the page, a project's bar, a card. A card is the clear step, since it
    /// is what is read; the columns stay above the sidebar's gray, or they
    /// look like holes in the page.
    static let laneFill = mono(light: 0.0, 0.035, dark: 0.0, 0.20)
    static let laneBar = mono(light: 0.0, 0.085, dark: 1.0, 0.03)
    static let laneCard = Color(light: .windowBackgroundColor,
                                dark: NSColor(srgbRed: 0.15, green: 0.15, blue: 0.157, alpha: 1))
    /// A card's title leads and its reply waits: at one strength, with every
    /// card on the page the same, nothing on it was read first.
    static let cardTitle = mono(light: 0.0, 0.92, dark: 1.0, 0.96)
    static let cardReply = mono(light: 0.0, 0.54, dark: 1.0, 0.50)
    /// A card at rest: in dark its own gray sets it apart.
    static let cardEdge = mono(light: 0.0, 0.11, dark: 1.0, 0.055)
    /// The edge of a card under the pointer, and of a selected one: a step
    /// or two past `hairline`, never a ring. The card's words come first.
    static let cardEdgeHover = mono(light: 0.0, 0.17, dark: 1.0, 0.12)
    static let cardEdgeSelected = mono(light: 0.0, 0.27, dark: 1.0, 0.20)

    /// The window's own background, opaque: pages (History), popovers and
    /// the small bars that float over a terminal. The translucent material
    /// read as a muddy gray unrelated to the rest of the app.
    static let panelBackground = Color(nsColor: .windowBackgroundColor)

    /// The floating panels' surface (⌘K, ⌘N, ⌃⇥, ⌘P, ⌘/). In light mode the
    /// window background, which the shadow already lifts off the page. In
    /// dark mode one step above it: on `panelBackground` the panel was the
    /// page's own colour, its shadow invisible on near-black, and whatever
    /// the page had beside it (the launcher's banner button) read as part
    /// of the panel (UX audit, 2026-12).
    static let floatingSurface = Color(light: .windowBackgroundColor,
                                       dark: NSColor(white: 0.165, alpha: 1))

    /// Small trailing text in a list (an age, a time, a key hint, a panel's
    /// footer): a step below `.secondary`. `.tertiary` was ~2.3:1 on the dark
    /// page, below what 11 pt text needs (UX audit, 2026-12; History's tags
    /// had already moved off it for the same reason).
    static let quietText = Color.secondary.opacity(0.8)
}

/// Temple's corner radii, outermost first. A shape nested inside another is
/// concentric with it: its radius is the outer one less the inset between
/// them (a panel's 14 less the rows' 8 pt inset is the rows' 6).
/// Concentric radius scale aligned with modern macOS 26/27: an inner item's
/// radius is the outer one less the inset between them (e.g. a panel's 16 less
/// an 8–9 pt inset is the row's 7).
enum Radius {
    /// Floating panels (⌘K, ⌘N, ⌃⇥, ⌘/) and popovers.
    static let panel: CGFloat = 16
    /// Cards on a page: Settings' groups, the launcher's banner, notices.
    static let card: CGFloat = 12
    /// Buttons, fields, segmented tracks.
    static let control: CGFloat = 8
    /// List rows, hover fills, keycaps' and segments' insides.
    static let row: CGFloat = 7
}

/// True while a floating panel (⌘K / ⌘P / ⌘/) covers the window. Views with
/// hover fills consult it: within one window, AppKit delivers mouse-tracking
/// by RECTANGLE, ignoring z-order — without the gate a row lights up straight
/// through the panel above it.
private struct OverlayActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var overlayActive: Bool {
        get { self[OverlayActiveKey.self] }
        set { self[OverlayActiveKey.self] = newValue }
    }
}

extension View {
    /// Chrome shared by the opaque floating panels (⌘K / ⌘N / ⌃⇥ / ⌘/), so
    /// they all match the app: opaque lifted surface, hairline edge, one soft
    /// shadow, continuous corners. No `.scaleEffect` entrance: scaling an
    /// `NSHostingView` containing a `ScrollView` shifts `NSScrollView`'s
    /// initial visible origin by ~4 pt and causes a visible jerk on the first
    /// navigation step (measured 2026-12-09).
    func panelChrome(cornerRadius: CGFloat = Radius.panel) -> some View {
        background(Palette.floatingSurface,
                   in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Palette.hairline))
            .shadow(color: Color(light: NSColor(white: 0, alpha: 0.22),
                                 dark: NSColor(white: 0, alpha: 0.55)),
                    radius: 28, y: 10)
    }

    /// Frosted-glass HUD chrome for ⌘P, modelled after macOS's ⌘⇥ app
    /// switcher: uses native Liquid Glass (`.glassEffect`) on macOS 26+ so it
    /// matches the system switcher's refractive translucency, falling back to
    /// an active `NSVisualEffectView` (`.hudWindow`, `.withinWindow`) on
    /// macOS 14–15.
    @ViewBuilder
    func hudGlassChrome(cornerRadius: CGFloat = 34) -> some View {
        hudGlassChrome(in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    @ViewBuilder
    func hudGlassChrome<S: InsettableShape>(in shape: S) -> some View {
        if #available(macOS 26.0, *) {
            // Smoked dark tint keeps Liquid Glass legible over dense bright
            // terminal text in dark mode. In light mode clear glass took the
            // colour of whatever was under it (a diff's red and green), and
            // the names with it. White over the glass leaves a hint of that;
            // a stronger tint of the glass itself only turned it gray.
            let glassTint = Color(
                light: NSColor(white: 1.0, alpha: 0.10),
                dark: NSColor(srgbRed: 0.10, green: 0.10, blue: 0.115, alpha: 0.72)
            )
            self
                .background(Color(light: NSColor(white: 1, alpha: 0.84), dark: .clear), in: shape)
                .glassEffect(.regular.tint(glassTint), in: shape)
                .overlay(shape.strokeBorder(
                    Color(light: .clear,
                          dark: NSColor(white: 1, alpha: 0.16)),
                    lineWidth: 1
                ))
                .shadow(color: Color(light: NSColor(white: 0, alpha: 0.14),
                                     dark: NSColor(white: 0, alpha: 0.60)),
                        radius: 28, y: 12)
        } else {
            self
                .background(
                    HUDVisualEffectSurface(material: .hudWindow, blendingMode: .withinWindow)
                        .clipShape(shape)
                )
                .overlay(shape.strokeBorder(
                    Color(light: NSColor(white: 0, alpha: 0.14),
                          dark: NSColor(white: 1, alpha: 0.20)),
                    lineWidth: 1
                ))
                .shadow(color: Color(light: NSColor(white: 0, alpha: 0.22),
                                     dark: NSColor(white: 0, alpha: 0.55)),
                        radius: 30, y: 12)
        }
    }
}

/// Real AppKit frosted-glass vibrancy blurring content inside the window
/// (SwiftUI's `.ultraThinMaterial` inside a nested `NSHostingView` defaults to
/// behind-window blending, which reads as a flat uniform fill over an opaque
/// terminal).
private struct HUDVisualEffectSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
    }
}

/// A fixed-width slot that keeps its width when it has nothing to show.
///
/// `.frame(width:)` on a view that may be empty is not enough: a
/// `@ViewBuilder` whose `if` is false (or whose `switch` case draws nothing)
/// produces no view, SwiftUI drops a frame around no view, and the stack
/// closes up. History's project names jumped 66 pt left on every row whose
/// status slot happened to be empty (UX audit, 2026-12). The clear fill is
/// always there, so the slot is too.
struct FixedSlot<Content: View>: View {
    let width: CGFloat
    var height: CGFloat? = nil
    var alignment: Alignment = .trailing
    @ViewBuilder var content: Content

    var body: some View {
        ZStack(alignment: alignment) {
            Color.clear
            content
        }
        .frame(width: width, height: height)
    }
}

/// One line of a list row: a title at the leading edge, a short label (the
/// project) at the trailing edge, and the title gets every point the label
/// does not need.
///
/// An `HStack` with `.frame(maxWidth: cap)` on the label cannot do this: the
/// frame is flexible up to its cap, so the stack hands it the cap whatever
/// the label's length and the title is cut off beside empty space (⌘K and
/// ⌃⇥ lost ~200 pt that way; UX audit, 2026-12). Here the label takes its
/// natural width, up to `metaCap` while the title needs the room (beyond it
/// only if the title is short), the title the rest.
///
/// It measures only its two leaf views and answers for exactly the width it
/// is offered, so it is not one of the measuring modifiers that cost the
/// sidebar its titlebar inset from the detail pane (AGENTS.md).
struct TitleMetaLayout: Layout {
    var spacing: CGFloat = 8
    var metaCap: CGFloat

    /// The split of `available` points between title and label.
    static func widths(available: CGFloat, titleIdeal: CGFloat, metaIdeal: CGFloat,
                       metaCap: CGFloat, spacing: CGFloat) -> (title: CGFloat, meta: CGFloat) {
        guard metaIdeal > 0 else { return (max(0, min(titleIdeal, available)), 0) }
        let room = max(0, available - spacing)
        // The label is whole when it fits its cap, or when the title leaves
        // it the room; otherwise it is cut at the cap.
        let meta = min(metaIdeal, max(metaCap, room - titleIdeal), room)
        return (max(0, min(titleIdeal, room - meta)), max(0, meta))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let title = subviews[0].sizeThatFits(.unspecified)
        let meta = subviews[1].sizeThatFits(.unspecified)
        let ideal = title.width + (meta.width > 0 ? spacing + meta.width : 0)
        // An unbounded offer (nil or infinite: an ideal-size query) gets the
        // natural width, as a Text answers it; any other, exactly the offer.
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? ideal
        let split = Self.widths(available: width, titleIdeal: title.width, metaIdeal: meta.width,
                                metaCap: metaCap, spacing: spacing)
        let height = max(subviews[0].sizeThatFits(ProposedViewSize(width: split.title, height: nil)).height,
                         subviews[1].sizeThatFits(ProposedViewSize(width: split.meta, height: nil)).height)
        // Its content's height, never the offer's: a row in a VStack is
        // offered the whole stack's height, and answering with it spread the
        // launcher's Continue rows down the page.
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let title = subviews[0].sizeThatFits(.unspecified)
        let meta = subviews[1].sizeThatFits(.unspecified)
        let split = Self.widths(available: bounds.width, titleIdeal: title.width, metaIdeal: meta.width,
                                metaCap: metaCap, spacing: spacing)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: split.title, height: bounds.height))
        subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                          proposal: ProposedViewSize(width: split.meta, height: bounds.height))
    }
}

/// The one-line key legend at the foot of a floating panel ("↩ to open ·
/// esc to close"), as the switchers' "Release ⌃ to switch" is.
struct PanelFooterHint: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Palette.quietText)
            .lineLimit(1)
    }
}

/// The app's text link: bold neutral, as History's Refresh and Settings'
/// Show output are, never the system's blue (the app's accent is neutral).
struct NeutralLinkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .fontWeight(.semibold)
            .foregroundStyle(isEnabled ? HierarchicalShapeStyle.primary : HierarchicalShapeStyle.tertiary)
            .opacity(configuration.isPressed ? 0.55 : 1)
            .contentShape(Rectangle())
    }
}

extension ButtonStyle where Self == NeutralLinkButtonStyle {
    static var neutralLink: NeutralLinkButtonStyle { NeutralLinkButtonStyle() }
}

/// A sheet's default action (Done, Add, Save): filled with the app's
/// graphite accent, never the system blue AppKit gives a default button.
/// Return still triggers it through `.keyboardShortcut(.defaultAction)`.
struct TemplePrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isEnabled ? Palette.onAccent : Color.secondary)
            .padding(.horizontal, 14)
            .frame(minHeight: 28)
            .background(RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                .fill(isEnabled ? Palette.accent : Palette.controlFill))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
    }
}

/// Every other button in a Temple sheet or inline bar: the neutral control
/// fill, a step deeper under the pointer. `compact` fits inline terminal bands
/// and popovers without falling back to AppKit's bezeled `.bordered` buttons.
struct TempleButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        StyledLabel(configuration: configuration, isEnabled: isEnabled, compact: compact)
    }

    private struct StyledLabel: View {
        let configuration: Configuration
        let isEnabled: Bool
        let compact: Bool
        @State private var rawHovering = false
        @Environment(\.overlayActive) private var overlayActive
        private var hovering: Bool { rawHovering && !overlayActive }

        var body: some View {
            let radius: CGFloat = compact ? Radius.row : Radius.control
            configuration.label
                .font(.system(size: compact ? 12 : 13))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
                .padding(.horizontal, compact ? 9 : 12)
                .frame(minHeight: compact ? 22 : 28)
                .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Palette.controlFill)
                    .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(hovering && isEnabled ? Palette.hoverFill : .clear)))
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                .onHover { rawHovering = $0 }
        }
    }
}

extension ButtonStyle where Self == TemplePrimaryButtonStyle {
    static var templePrimary: TemplePrimaryButtonStyle { TemplePrimaryButtonStyle() }
}

extension ButtonStyle where Self == TempleButtonStyle {
    static var temple: TempleButtonStyle { TempleButtonStyle() }
    static var templeCompact: TempleButtonStyle { TempleButtonStyle(compact: true) }
}

// MARK: - Panel rows

/// The one look for a row in a floating panel (⌘K, the new session picker,
/// ⌃⇥): an inset rounded fill for the selection, a fainter one under the
/// pointer, and a colour mark as the sidebar's slim bar, never a tint.
/// (Design audit, 2026-11: ⌘K and the picker lit rows edge to edge, ⌃⇥
/// inset, and a marked row was a wash in one and a bar in the other.)
struct PanelRowFill: ViewModifier {
    let selected: Bool
    let hovering: Bool
    var mark: Color? = nil

    func body(content: Content) -> some View {
        content
            .background(selected ? Palette.selectionFill : hovering ? Palette.hoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: Radius.row, style: .continuous))
            .overlay(alignment: .leading) {
                if let mark {
                    Capsule().fill(mark).frame(width: 3).padding(.vertical, 9).padding(.leading, 3)
                }
            }
            .padding(.horizontal, 8)
    }
}

extension View {
    func panelRow(selected: Bool, hovering: Bool, mark: Color? = nil) -> some View {
        modifier(PanelRowFill(selected: selected, hovering: hovering, mark: mark))
    }

    /// Plain text field styled for search, filter and command prompts:
    /// disables autocorrection and macOS 15+ Writing Tools so native
    /// completion/AutoFill popups don't flash over the UI when the field
    /// takes focus. See AGENTS.md ("macOS TextField popups").
    func plainCommandField() -> some View {
        textFieldStyle(.plain)
            .autocorrectionDisabled(true)
            .disableWritingToolsIfAvailable()
    }

    /// Suppresses macOS 15+ Writing Tools / AutoFill suggestion popups on
    /// command/search fields where they flash over the panel on focus.
    @ViewBuilder
    func disableWritingToolsIfAvailable() -> some View {
        if #available(macOS 15, *) {
            writingToolsBehavior(.disabled)
        } else {
            self
        }
    }
}

/// Suppresses pointer hover in floating lists (⌘K, ⌘N) while the keyboard is
/// driving selection, and re-enables it only on intentional pointer motion
/// (>3pt from the point where keyboard navigation took over). Storing the
/// pointer anchor outside `@Published` guarantees mouse movement never triggers
/// panel body rerenders or search reranking.
@MainActor
final class PointerHoverGate: ObservableObject {
    @Published private(set) var enabled = false
    private var anchor: CGPoint?

    func suppress() {
        anchor = nil
        if enabled { enabled = false }
    }

    func pointerMoved(to point: CGPoint) {
        guard !enabled else { return }
        guard let anchor else {
            self.anchor = point
            return
        }
        if hypot(point.x - anchor.x, point.y - anchor.y) > 3 {
            enabled = true
        }
    }
}
