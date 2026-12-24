import SwiftUI

/// Something that didn't happen, and why, on a card over the terminal's
/// top-right corner until dismissed.
struct TerminalNote: View {
    let headline: String
    let detail: String
    /// For text a program chose the length of.
    var detailLines: Int?
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(headline)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(detailLines)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: 360, alignment: .leading)
            Button(RemoteCopy.copyFailedDismiss, action: dismiss)
                .buttonStyle(.templeCompact)
        }
        .terminalNoteCard()
    }
}

extension View {
    /// Floats like the find bar, so the terminal keeps its size.
    func terminalNoteCard() -> some View {
        font(.system(size: 12))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Palette.panelBackground, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            .frame(maxWidth: 520, alignment: .trailing)
            .padding(10)
    }
}
