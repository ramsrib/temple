import SwiftUI
import AppKit
import TempleCore

/// Loads + caches the bundled marks (`Resources/claude.svg`, `codex.svg`,
/// `antigravity.svg`). Codex's OpenAI mark is monochrome → rendered as a
/// template so it tints to the foreground; Claude keeps its brand
/// terracotta, and Antigravity its own colours (ADR-055).
enum AgentIcon {
    private static var cache: [Agent: NSImage] = [:]

    @MainActor
    static func image(for agent: Agent) -> NSImage? {
        if let cached = cache[agent] { return cached }
        guard let url = Bundle.module.url(forResource: agent.rawValue, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = agent.markIsTemplate
        cache[agent] = image
        return image
    }
}

/// Per-session agent badge (sidebar rows + tab chips), rendered at row size.
struct AgentBadge: View, Equatable {
    let agent: Agent
    var size: CGFloat = 13

    var body: some View {
        if let image = AgentIcon.image(for: agent) {
            if agent.markIsTemplate {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(.template)
                    .scaledToFit()
                    .frame(width: size, height: size)
                    .foregroundStyle(.primary)
            } else {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size, height: size)
            }
        } else {
            // Fallback if SVG rendering is unavailable.
            Circle()
                .fill(agent == .claude ? Color(red: 0.85, green: 0.47, blue: 0.34) : Color.primary)
                .frame(width: size * 0.55, height: size * 0.55)
        }
    }
}

extension Agent {
    /// A one-colour mark, drawn in the text's colour. Claude's and
    /// Antigravity's keep their own colours: a one-colour Antigravity mark
    /// did not read as Antigravity's (owner, 2026-12-08; ADR-055).
    var markIsTemplate: Bool { self == .codex }

    /// "a Claude Code session", "an Antigravity session".
    var aSession: String { (self == .antigravity ? "an " : "a ") + displayName + " session" }

    /// One sentence for an ID several agents have on a host: "Both a Claude
    /// Code session and a Codex session on mac-b have this ID."
    static func sharedIDSentence(_ agents: [Agent], host: String) -> String {
        let list = agents.map(\.aSession).formatted(.list(type: .and))
        return agents.count == 2 ? "Both \(list) on \(host) have this ID." : "\(list.prefix(1).uppercased() + list.dropFirst()) on \(host) all have this ID."
    }
}

extension AgentIcon {
    private static var menuCache: [Agent: NSImage] = [:]

    /// Menu-item sized raster of the mark. `NSMenu` draws an item's image at the
    /// `NSImage`'s own `size` and ignores the SwiftUI frame modifiers that
    /// `AgentBadge` relies on, and the bundled SVGs keep a 24pt `_NSSVGImageRep`
    /// even when `NSImage.size` is set to 14pt. Drawing once into a 2x bitmap
    /// locks both the logical size (14pt) and crisp Retina pixels, while
    /// preserving `isTemplate` for Codex.
    ///
    /// One size, cached by agent alone: a `side` parameter over a cache keyed
    /// without it would hand the second caller the first one's size.
    @MainActor
    static func menuImage(for agent: Agent) -> NSImage? {
        if let cached = menuCache[agent] { return cached }
        guard let source = image(for: agent) else { return nil }
        let side: CGFloat = 14
        let pixels = Int(side) * 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = NSSize(width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            context.imageInterpolation = .high
            NSGraphicsContext.current = context
            source.draw(
                in: NSRect(x: 0, y: 0, width: side, height: side),
                from: .zero,
                operation: .sourceOver,
                fraction: 1
            )
        }
        NSGraphicsContext.restoreGraphicsState()
        let out = NSImage(size: NSSize(width: side, height: side))
        out.addRepresentation(rep)
        out.isTemplate = agent.markIsTemplate
        menuCache[agent] = out
        return out
    }
}
