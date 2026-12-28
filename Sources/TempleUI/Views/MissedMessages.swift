import SwiftUI

/// Scheduled messages that were not sent, said over whatever page is open: the
/// sidebar may be hidden, and the Board another tab. It stays until answered.
/// Over a terminal it is at the top, clear of the line being typed.
struct MissedMessages: View {
    @ObservedObject var board: BoardModel

    var body: some View {
        let missed = board.missed
        ZStack {
            if let first = missed.first {
                HStack(spacing: 8) {
                    Image(systemName: "clock").font(.system(size: 12)).foregroundStyle(.secondary)
                    Text(missed.count == 1 ? "Scheduled message not sent" : "\(missed.count) scheduled messages not sent")
                        .fontWeight(.medium).fixedSize()
                    if missed.count == 1 {
                        Text(first.text.replacingOccurrences(of: "\n", with: " ")).foregroundStyle(.secondary).truncationMode(.tail)
                            .frame(maxWidth: 260, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                    }
                    Button { board.showMissed() } label: {
                        Text("Show").font(.system(size: 11.5, weight: .semibold))
                            .padding(.horizontal, 9).frame(height: 22)
                            .background(Palette.controlFill, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    Button { board.dismissMissed() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                            .frame(width: 20, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss")
                }
                .font(.system(size: 12))
                .lineLimit(1)
                .padding(.leading, 14).padding(.trailing, 8)
                .frame(height: 36)
                .background(Palette.floatingSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.hairline))
                .shadow(color: .black.opacity(0.16), radius: 14, y: 4)
                .help(missed.compactMap(\.missedAt).min().map { "Was due \(BoardModel.when($0, now: Date())). It’s a draft now." } ?? "")
                .padding(.horizontal, 20)
                .padding(.top, 12)
                // Above the Board's own notice when both are up.
                .padding(.bottom, board.notice == nil ? 22 : 66)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.18), value: missed.map(\.id))
    }
}
