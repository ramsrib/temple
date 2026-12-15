// social-card.swift — draw the GitHub social preview (assets/social-card.png)
// from the README screenshot, from scratch: no earlier card is reused, so the
// card never drifts or grows from being pasted over itself.
//
//   swift Scripts/social-card.swift <screenshot.png> <out.png>
//
// `make readme-images` runs it after taking the screenshot. The output is
// 1280×640, the size GitHub asks for, and must be under 1 MB: GitHub's upload
// refuses anything larger ("Please upload a picture smaller than 1 MB"), and a
// 2560×1280 card was 1.1–2 MB. The script fails rather than write a card
// GitHub would refuse.
//
// Layout is designed on a 2560×1280 canvas (the coordinates below, measured
// from the card the README shipped with on 2026-12-09) and rendered at half
// that, so the text is drawn at its final size, not downscaled.
import AppKit

let args = CommandLine.arguments
guard args.count == 3 else {
    FileHandle.standardError.write("usage: social-card.swift <screenshot.png> <out.png>\n".data(using: .utf8)!)
    exit(2)
}
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
guard let shot = NSImage(contentsOfFile: args[1]) else { fatalError("can't read \(args[1])") }
guard let icon = NSImage(contentsOf: root.appendingPathComponent("App/AppIcon.icns")) else {
    fatalError("can't read App/AppIcon.icns")
}

// Words on the card. Keep them in step with the README's opening line.
let title = "Temple"
let tagline = ["Native macOS app for", "Claude Code, Codex", "and Antigravity"]
let footer = "SwiftUI  ·  libghostty  ·  Local & SSH  ·  Open Source"

let W: CGFloat = 2560, H: CGFloat = 1280          // design space
let outW = 1280, outH = 640                        // pixels written
let maxBytes = 1_000_000

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: outW, pixelsHigh: outH, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
    bytesPerRow: 0, bitsPerPixel: 0)!
rep.size = NSSize(width: W, height: H)             // draw in design points, 0.5 px each
NSGraphicsContext.saveGraphicsState()
let ctx = NSGraphicsContext(bitmapImageRep: rep)!
ctx.imageInterpolation = .high
NSGraphicsContext.current = ctx

func gray(_ v: CGFloat, _ b: CGFloat? = nil, alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: v / 255, green: v / 255, blue: (b ?? v) / 255, alpha: alpha)
}
/// Design space is top-down, like the measurements; AppKit is bottom-up.
func rect(x: CGFloat, top: CGFloat, w: CGFloat, h: CGFloat) -> NSRect {
    NSRect(x: x, y: H - top - h, width: w, height: h)
}

// Background: the dark diagonal wash, darker at top left.
NSGradient(starting: gray(27, 30), ending: gray(41, 44))!
    .draw(in: NSRect(x: 0, y: 0, width: W, height: H), angle: -25)

// Text, placed by the top of its capitals and fitted to a measured width, so
// the card keeps its proportions whatever SF's version does to advance widths.
func font(fitting s: String, width: CGFloat, weight: NSFont.Weight) -> NSFont {
    var lo: CGFloat = 8, hi: CGFloat = 400
    for _ in 0..<30 {
        let mid = (lo + hi) / 2
        let w = (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: mid, weight: weight)]).width
        if w < width { lo = mid } else { hi = mid }
    }
    return NSFont.systemFont(ofSize: lo, weight: weight)
}
func draw(_ s: String, font f: NSFont, color: NSColor, x: CGFloat, capTop: CGFloat) {
    let baseline = H - capTop - f.capHeight
    (s as NSString).draw(at: NSPoint(x: x, y: baseline + f.descender),
                         withAttributes: [.font: f, .foregroundColor: color])
}

// Icon, with a soft shadow.
NSGraphicsContext.saveGraphicsState()
let iconShadow = NSShadow()
iconShadow.shadowColor = NSColor.black.withAlphaComponent(0.45)
iconShadow.shadowBlurRadius = 30
iconShadow.shadowOffset = NSSize(width: 0, height: -10)
iconShadow.set()
icon.draw(in: rect(x: 128, top: 390, w: 148, h: 148))
NSGraphicsContext.restoreGraphicsState()

let titleFont = font(fitting: title, width: 412, weight: .bold)
draw(title, font: titleFont, color: gray(247), x: 306, capTop: 416)

let tagFont = font(fitting: tagline[0], width: 484, weight: .medium)
for (i, line) in tagline.enumerated() {
    draw(line, font: tagFont, color: gray(214), x: 128, capTop: 617 + CGFloat(i) * 73)
}
let footFont = font(fitting: footer, width: 661, weight: .regular)
draw(footer, font: footFont, color: gray(151), x: 128, capTop: 933)

// The app window: the screenshot at 1075 pt tall, running off the right edge,
// with a shadow and the thin light outline a dark Mac window has (the
// in-process snapshot does not draw it).
let winH: CGFloat = 1075
let winW = winH * shot.size.width / shot.size.height
let win = rect(x: 1015, top: 102, w: winW, h: winH)
let radius: CGFloat = 24
NSGraphicsContext.saveGraphicsState()
let winShadow = NSShadow()
winShadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
winShadow.shadowBlurRadius = 70
winShadow.shadowOffset = NSSize(width: 0, height: -24)
winShadow.set()
gray(30).setFill()
NSBezierPath(roundedRect: win, xRadius: radius, yRadius: radius).fill()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
NSBezierPath(roundedRect: win, xRadius: radius, yRadius: radius).addClip()
shot.draw(in: win, from: .zero, operation: .sourceOver, fraction: 1)
NSGraphicsContext.restoreGraphicsState()
let outline = NSBezierPath(roundedRect: win.insetBy(dx: 1, dy: 1), xRadius: radius - 1, yRadius: radius - 1)
outline.lineWidth = 2
gray(75, 73).setStroke()
outline.stroke()

NSGraphicsContext.restoreGraphicsState()

guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("PNG encoding failed") }
guard png.count < maxBytes else {
    FileHandle.standardError.write("social card is \(png.count) bytes; GitHub refuses 1 MB or more\n".data(using: .utf8)!)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: args[2]))
print("\(args[2]): \(outW)×\(outH), \(png.count / 1000) KB")
