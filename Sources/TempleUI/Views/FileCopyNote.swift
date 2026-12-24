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
        switch status.state {
        case .copying:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                Text(RemoteCopy.copyingFiles(status.names, to: host))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .frame(maxWidth: 420, alignment: .leading)
            }
            .terminalNoteCard()
        case .failed(let reason):
            TerminalNote(headline: RemoteCopy.copyFailed(status.names.first ?? "", of: status.total, to: host),
                         detail: reason, dismiss: dismiss)
        case .imageNotSaved(let error):
            // The reason carries its own next step: what to do differs
            // between a folder that can't be written and an image that
            // can't be converted.
            TerminalNote(headline: RemoteCopy.imageNotSaved, detail: error, dismiss: dismiss)
        }
    }
}
