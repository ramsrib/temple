import SwiftUI

/// Files dropped or pasted onto a tab on a host: "Copying … to <host>…"
/// while they go, or why they didn't. On any tab, an image that couldn't
/// be saved to a file says so here too. Floats over the terminal's top-right
/// corner like the find bar, so the terminal keeps its size (a band would
/// resize the agent's screen twice for a copy that takes a second).
struct FileCopyNote: View {
    let status: FileCopyStatus
    let host: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            switch status.state {
            case .copying:
                ProgressView()
                    .controlSize(.small)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Text(RemoteCopy.copyingFiles(status.names, to: host))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: 420, alignment: .leading)
            case .failed(let reason):
                failure(RemoteCopy.copyFailed(status.names.first ?? "", of: status.total, to: host), reason)
            case .imageNotSaved(let error):
                // The reason carries its own next step: what to do differs
                // between a folder that can't be written and an image that
                // can't be converted.
                failure(RemoteCopy.imageNotSaved, error)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Palette.panelBackground, in: RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        .frame(maxWidth: 520, alignment: .trailing)
        .padding(10)
    }

    @ViewBuilder
    private func failure(_ headline: String, _ reason: String) -> some View {
        Image(systemName: "exclamationmark.circle")
            .foregroundStyle(.secondary)
        VStack(alignment: .leading, spacing: 3) {
            Text(headline)
            Text(reason)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        .frame(maxWidth: 360, alignment: .leading)
        Button(RemoteCopy.copyFailedDismiss, action: dismiss)
            .buttonStyle(.templeCompact)
    }
}
