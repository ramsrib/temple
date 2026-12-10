import SwiftUI

/// Floating Liquid Glass HUD for Chrome-style "Hold ⌘Q to Quit" confirmation
/// and live drain progress while Temple stops agents and saves sessions.
struct QuitHUD: View {
    let state: AppModel.QuitHUDState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 216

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
        .frame(minHeight: 58)
        .padding(.horizontal, 22)
        .padding(.vertical, 22)
        .hudGlassChrome(cornerRadius: 24)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private func holdContent(progress: Double, active: Bool) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 6) {
                Text("Hold")
                    .font(.system(size: 14.5, weight: active ? .semibold : .medium))
                    .foregroundStyle(.primary)
                Text("⌘Q")
                    .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        Color.primary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.75)
                    )
                Text("to Quit")
                    .font(.system(size: 14.5, weight: active ? .semibold : .medium))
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
            .frame(height: 4)
        }
    }

    private func quittingContent(detail: String) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 9) {
                ProgressView()
                    .controlSize(.small)
                Text("Quitting…")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
            }
            Text(detail)
                .font(.system(size: 12).monospacedDigit())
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
