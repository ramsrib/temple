import SwiftUI

/// Floating Liquid Glass HUD for Chrome-style "Hold ⌘Q to Quit" confirmation
/// and live drain progress while Temple stops agents and saves sessions.
struct QuitHUD: View {
    let state: AppModel.QuitHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 236

    var body: some View {
        Group {
            switch state {
            case .hint:
                holdContent(progress: 0, active: false)
            case .holding(let startedAt, let duration):
                if reduceMotion {
                    holdContent(progress: 1, active: true)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                        let elapsed = context.date.timeIntervalSince(startedAt)
                        let fraction = duration > 0 ? min(max(elapsed / duration, 0), 1) : 1
                        holdContent(progress: fraction, active: true)
                    }
                }
            case .quitting(let detail):
                quittingContent(detail: detail)
            }
        }
        .frame(width: Self.width)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .hudGlassChrome(cornerRadius: 20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private func holdContent(progress: Double, active: Bool) -> some View {
        VStack(spacing: 11) {
            HStack(spacing: 6) {
                Text("Hold")
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(.primary)
                Text("⌘Q")
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(
                        Color.primary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                    )
                Text("to Quit")
                    .font(.system(size: 13.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(.primary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.14))
                    Capsule()
                        .fill(Color.primary.opacity(0.85))
                        .frame(width: max(0, geo.size.width * progress))
                }
            }
            .frame(height: 3.5)
        }
    }

    private func quittingContent(detail: String) -> some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Quitting…")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            Text(detail)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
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
