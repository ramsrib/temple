import AppKit
import UniformTypeIdentifiers
import TempleCore

/// What a ⌘-click on a link in a terminal does (ADR-065). The link is the
/// program's text: an embedded link's target can differ from what it shows,
/// so nothing that could run code opens from here, and a tab on a host never
/// opens a file or a `localhost` address of this Mac's by mistake.
/// (The file and character rules follow Ghostty's own `UntrustedURL`, MIT.)
enum TerminalLink: Equatable {
    /// A web page, a mail address, or a file or folder on this Mac.
    case open(URL)
    /// A script, an app or anything else that could run: shown in Finder.
    case reveal(URL)
    /// Another app's own scheme (`vscode:`, `slack:`): asked about first.
    case ask(URL)
    case refuse(Refusal)

    enum Refusal: Equatable {
        /// A file on the tab's host, or one naming another machine.
        case fileElsewhere(name: String, machine: String)
        /// `localhost` as the tab's host means it.
        case addressElsewhere(address: String, machine: String)
        case fileMissing(path: String)
        case hiddenCharacters
        case notALink(String)
        /// No app on this Mac takes it.
        case noApp(String)
    }

    /// - Parameters:
    ///   - directory: the tab's folder, for a relative path.
    ///   - host: the tab's host as it is shown, nil for a tab on this Mac.
    static func resolve(_ link: String, directory: String, host: String?,
                        thisMac: String = ProcessInfo.processInfo.hostName) -> TerminalLink {
        guard !link.isEmpty else { return .refuse(.notALink(link)) }
        guard !link.unicodeScalars.contains(where: isHidden) else { return .refuse(.hiddenCharacters) }
        // `notes.md:42` parses as a URL of the scheme `notes.md`.
        guard let url = URL(string: link), let scheme = url.scheme?.lowercased(),
              !scheme.contains(".") || link.contains("://") else {
            return file(link, directory: directory, host: host)
        }
        switch scheme {
        case "http", "https":
            guard let address = url.host, !address.isEmpty else { return .refuse(.notALink(link)) }
            if let host, isLoopback(address) {
                return .refuse(.addressElsewhere(address: link, machine: host))
            }
            return .open(url)
        case "mailto":
            guard let address = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, !address.isEmpty
            else { return .refuse(.notALink(link)) }
            return .open(url)
        case "file":
            // The host part names the machine the file is on (`ls --hyperlink`
            // writes it): this Mac's own name is here.
            if host == nil, let machine = url.host, !isThisMac(machine, named: thisMac) {
                return .refuse(.fileElsewhere(name: url.lastPathComponent, machine: machine))
            }
            guard !url.path.isEmpty else { return .refuse(.notALink(link)) }
            return file(url.path, directory: directory, host: host)
        default:
            return .ask(url)
        }
    }

    private static func file(_ path: String, directory: String, host: String?) -> TerminalLink {
        if let host {
            let name = withoutLine(path) ?? path
            return .refuse(.fileElsewhere(name: (name as NSString).lastPathComponent, machine: host))
        }
        let expanded = (path as NSString).expandingTildeInPath
        let full = expanded.hasPrefix("/") ? expanded : (directory as NSString).appendingPathComponent(expanded)
        // `Sources/App.swift:42` is how agents and compilers point at a line.
        // A file really named that wins.
        for candidate in [full, withoutLine(full)].compactMap({ $0 }) {
            // The object itself: a harmless-looking link to a script is a script.
            let target = URL(fileURLWithPath: candidate).standardizedFileURL.resolvingSymlinksInPath()
            guard let values = try? target.resourceValues(forKeys: [.contentTypeKey, .isAliasFileKey, .isDirectoryKey,
                                                                    .isExecutableKey, .isRegularFileKey]),
                  values.isDirectory == true || values.isRegularFile == true else { continue }
            return mayRun(target, values) ? .reveal(target) : .open(target)
        }
        return .refuse(.fileMissing(path: full))
    }

    /// The path without the line (`:42`, `:42:7`, `:42-50`, `#L42`) at its end.
    private static func withoutLine(_ path: String) -> String? {
        guard let line = path.range(of: #"(:\d+(:\d+)?(-\d+)?|#L\d+(-L?\d+)?)$"#, options: .regularExpression),
              line.lowerBound > path.startIndex else { return nil }
        return String(path[..<line.lowerBound])
    }

    private static func isLoopback(_ address: String) -> Bool {
        let name = address.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if name == "localhost" || name.hasSuffix(".localhost") { return true }
        // As the system reads it, so every spelling counts (`127.1`,
        // `0x7f.1`, `0:0:0:0:0:0:0:1`). 0.0.0.0 and :: reach this Mac too.
        func isLocal(_ v4: UInt32) -> Bool { v4 >> 24 == 127 || v4 == 0 }
        var v4 = in_addr(), v6 = in6_addr()
        if inet_aton(name, &v4) != 0 { return isLocal(UInt32(bigEndian: v4.s_addr)) }
        guard inet_pton(AF_INET6, name.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        // ::1, ::, and an IPv4 address inside an IPv6 one (::ffff:127.0.0.1).
        guard bytes[..<10].allSatisfy({ $0 == 0 }), bytes[10] == bytes[11], [0, 0xFF].contains(bytes[10]) else { return false }
        let inner = bytes[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return isLocal(inner) || (bytes[10] == 0 && inner == 1)
    }

    private static func isThisMac(_ machine: String, named name: String) -> Bool {
        let name = name.lowercased(), short = name.split(separator: ".").first.map(String.init) ?? name
        // Its whole name, or the ones its own network knows it by. Another
        // `build.example.com` is another machine.
        return ["", "localhost", name, short, short + ".local"].contains(machine.lowercased())
    }

    /// Characters that don't show, or that reorder those that do: they can
    /// make a target read as another.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x00...0x1F, 0x7F...0x9F, 0x061C, 0x200B...0x200F, 0x2028...0x202E, 0x2060, 0x2066...0x2069, 0xFEFF: true
        default: false
        }
    }

    private static func mayRun(_ url: URL, _ values: URLResourceValues) -> Bool {
        if runnableExtensions.contains(url.pathExtension.lowercased()) { return true }
        // A Finder alias opens what it points at, which may be an app.
        if values.isAliasFile == true { return true }
        if let type = values.contentType,
           [UTType.application, .executable, .script, internetLocation].contains(where: type.conforms) {
            return true
        }
        return values.isDirectory != true && values.isExecutable == true
    }

    /// `.fileloc`, `.inetloc` and their kin: opening one opens what it names,
    /// and a `.fileloc` can name an app (measured: the app starts).
    private static let internetLocation = UTType(importedAs: "com.apple.internet-location")

    private static let runnableExtensions: Set<String> = [
        "action", "app", "applescript", "class", "command", "desktop", "inetloc", "jar", "mobileconfig", "mpkg",
        "pkg", "scpt", "terminal", "tool", "url", "webloc", "workflow",
    ]
}

/// Why a clicked link didn't open, over the terminal until dismissed.
public struct LinkNote: Equatable, Sendable {
    public let headline: String
    public let detail: String

    init(_ refusal: TerminalLink.Refusal) {
        switch refusal {
        case .fileElsewhere(let name, let machine):
            headline = "Temple can't open “\(name)”: it is on \(machine)."
            detail = "Temple can only open files that are on this Mac."
        case .addressElsewhere(let address, let machine):
            headline = "Temple didn't open this link."
            detail = "\(address) always means the computer that opens it. This tab runs on \(machine), so this Mac would look in the wrong place."
        case .fileMissing(let path):
            headline = "Temple couldn't find “\((path as NSString).lastPathComponent)” on this Mac."
            detail = "It looked for \(path)"
        case .hiddenCharacters:
            headline = "Temple didn't open this link."
            detail = "It contains invisible characters, which can hide where a link really goes."
        case .notALink(let link):
            headline = "Temple didn't open this link."
            detail = "It isn't a complete address: \(link)"
        case .noApp(let link):
            headline = "No app on this Mac can open this link."
            detail = link
        }
    }
}

/// How links reach the rest of the Mac; tests hand in their own.
@MainActor
struct LinkOpener {
    var open: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    /// The app that takes a URL, by name.
    var appName: (URL) -> String? = {
        NSWorkspace.shared.urlForApplication(toOpen: $0)?.deletingPathExtension().lastPathComponent
    }
    /// A long address with its middle marked as left out: both ends show.
    static func shown(_ address: String) -> String {
        address.count <= 600 ? address : "\(address.prefix(400))\n…\n\(address.suffix(200))"
    }
    /// Asks before another app's scheme is opened.
    var ask: (URL, _ app: String, NSWindow?, @escaping @MainActor () -> Void) -> Void = { url, app, window, open in
        let alert = NSAlert()
        alert.messageText = "Open this link in \(app)?"
        alert.informativeText = shown(url.absoluteString)
        alert.addButton(withTitle: "Open in \(app)")
        alert.addButton(withTitle: "Cancel")
        guard let window else {
            if alert.runModal() == .alertFirstButtonReturn { open() }
            return
        }
        alert.beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { open() } }
    }
}
