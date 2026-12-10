import SwiftUI

/// Floating circular macOS Liquid Glass HUD for Chrome-style "Hold ⌘Q to Quit"
/// confirmation and live drain progress while Temple stops agents and saves
/// sessions.
///
/// Pure monochrome: sculpted `⌘` and `Q` keycaps sit at the center of a single
/// frosted glass circle, with one mild perimeter arc tracing the circle's outer
/// edge while holding ⌘Q and gently orbiting while Temple drains.
struct QuitHUD: View {
    let state: AppModel.QuitHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    static let diameter: CGFloat = 172

    var body: some View {
        ZStack {
            // Subtle cool frosted glaze so the glass circle keeps clear depth
            // even over a pure-white light-mode terminal or Settings pane.
            if colorScheme == .light {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.42), Color(nsColor: NSColor(white: 0.92, alpha: 0.36))],
                            startPoint: .top, endPoint: .bottom
                        )
                    )
            }

            switch state {
            case .hint:
                holdContent(active: false)
            case .holding:
                holdContent(active: true)
            case .quitting(let detail):
                quittingContent(detail: detail)
            }
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .hudGlassChrome(in: Circle())
        // Drawn ABOVE the glass rim so `.glassEffect` never swallows it.
        .overlay { rimOverlay }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    @ViewBuilder
    private var rimOverlay: some View {
        switch state {
        case .hint:
            EmptyView()
        case .holding(let startedAt, let duration):
            if reduceMotion {
                rimArc(from: 0, to: 1, rotation: -90)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    let elapsed = context.date.timeIntervalSince(startedAt)
                    let fraction = duration > 0 ? min(max(elapsed / duration, 0), 1) : 1
                    rimArc(from: 0, to: fraction, rotation: -90)
                }
            }
        case .quitting:
            if reduceMotion {
                rimArc(from: 0, to: 1, rotation: -90)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                    let angle = context.date.timeIntervalSinceReferenceDate
                        .truncatingRemainder(dividingBy: 1.05) / 1.05 * 360.0
                    rimArc(from: 0, to: 0.28, rotation: angle - 90)
                }
            }
        }
    }

    private func holdContent(active: Bool) -> some View {
        VStack(spacing: 10) {
            Text("Hold")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)

            HStack(spacing: 6) {
                keycap("⌘", size: 19, weight: .medium, pressed: active)
                keycap("Q", size: 19, weight: .semibold, pressed: active)
            }

            Text("to Quit")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
        }
    }

    private func keycap(_ glyph: String, size: CGFloat, weight: Font.Weight, pressed: Bool) -> some View {
        let isDark = colorScheme == .dark
        let fill = isDark
            ? LinearGradient(
                colors: [Color.white.opacity(pressed ? 0.17 : 0.13), Color.white.opacity(pressed ? 0.09 : 0.06)],
                startPoint: .top, endPoint: .bottom)
            : LinearGradient(
                colors: [Color.white.opacity(0.96), Color(nsColor: NSColor(white: 0.94, alpha: 0.92))],
                startPoint: .top, endPoint: .bottom)
        let border = isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.11)
        let shadow = isDark ? Color.black.opacity(0.45) : Color.black.opacity(0.10)

        return Text(glyph)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(.primary)
            .frame(width: 40, height: 40)
            .background(fill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.75)
            )
            .shadow(color: shadow, radius: pressed ? 2 : 4, y: pressed ? 1 : 2)
            .scaleEffect(pressed ? 0.97 : 1.0)
            .animation(.easeOut(duration: 0.12), value: pressed)
    }

    private func quittingContent(detail: String) -> some View {
        VStack(spacing: 6) {
            Text("Quitting…")
                .font(.system(size: 18, weight: .semibold))
                .tracking(-0.2)
                .foregroundStyle(.primary)
            Text(detail)
                .font(.system(size: 12.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
        }
        .padding(.horizontal, 20)
    }

    /// One subtle monochrome sheen hugging the glass circle's outer edge:
    /// crisp soft white in dark mode and mild cool-graphite in light mode
    /// (pure white disappears on light glass).
    private func rimArc(from start: Double, to end: Double, rotation: Double) -> some View {
        let color = colorScheme == .dark ? Color.white.opacity(0.62) : Color.black.opacity(0.24)
        return Circle()
            .inset(by: 1)
            .trim(from: start, to: end)
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(rotation))
    }

    private var accessibilityLabel: String {
        switch state {
        case .hint, .holding:
            return "Hold Command Q to Quit"
        case .quitting(let detail):
            return "Quitting. \(detail)"
        }
    }
}
