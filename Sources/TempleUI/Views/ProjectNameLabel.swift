import SwiftUI
import TempleCore

/// A project named the way every surface names it: the folder's name, then the
/// machine as its own quieter label, a `HostTag` (a computer, then the
/// host's name). Cold reads took "@host" for a user handle (2026-11-29), a
/// bare host name beside a project for a branch or part of its name, and
/// "on host" for a git branch ("On branch main", 2026-12-04): the computer
/// says what the name is.
///
/// Never one string. `ProjectKey.displayName` ("mentes-ai on mac-mini-personal")
/// is for sentences; a label that truncated it from the middle showed
/// "mentes…ersonal", losing which project AND which machine. Here the two
/// truncate separately, and the machine gives way first. This Mac is never
/// named, so a setup with no hosts looks as it always did.
struct ProjectNameLabel: View {
    let key: ProjectKey
    var font: Font = .system(size: 13)
    var hostFont: Font = .system(size: 11)
    /// The name's own style (selection weight, colour) is the caller's.
    var nameStyle: AnyShapeStyle = AnyShapeStyle(.primary)
    var axis: Axis = .horizontal
    /// Where the two lines line up when stacked (`.vertical`).
    var alignment: HorizontalAlignment = .center

    /// The machine's name, or nil on this Mac.
    static func hostTag(_ key: ProjectKey) -> String? {
        key.host.isLocal ? nil : key.host.rawValue
    }

    var body: some View {
        switch axis {
        case .horizontal:
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                name
                host
            }
        case .vertical:
            VStack(alignment: alignment, spacing: 1) {
                name
                host
            }
        }
    }

    private var name: some View {
        Text(key.name)
            .font(font)
            .foregroundStyle(nameStyle)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder
    private var host: some View {
        if let tag = Self.hostTag(key) {
            HostTag(host: tag, font: hostFont)
                .layoutPriority(-1)
        }
    }
}

/// A machine beside a project's name: a computer, then the host's name as
/// it is spelled, a step quieter than the name. The name truncates from
/// the middle, so "-mentes" and "-personal" survive. VoiceOver reads
/// "on <host>".
struct HostTag: View {
    let host: String
    var font: Font = .system(size: 11)
    /// A word before the computer, where the tag ends a phrase ("in
    /// mentes-ai on 🖥 box" on the home page's Start rows).
    var prefix: String? = nil

    static let symbol = "desktopcomputer"

    var body: some View {
        HStack(spacing: 3) {
            if let prefix { Text(prefix) }
            Image(systemName: Self.symbol)
                .imageScale(.small)
            Text(host)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(font)
        .foregroundStyle(.tertiary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("on \(host)")
        // Without it, a host name such as "masterblaster-mentes" could be
        // read as a branch or an account (cold read, 2026-12-04).
        .help("On \(host)")
    }
}
