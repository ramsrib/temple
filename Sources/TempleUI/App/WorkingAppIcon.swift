import AppKit
import Combine

/// Whether any agent in any open tab says it is working, across every
/// project: `OpenSessionsModel.tabs` is one flat list, so this is one check
/// over it (ADR-057). The model does not republish a tab's own changes, so
/// this watches the list and each tab's report and state, and tells
/// `onChange` only when the answer flips. Going quiet waits `stopDelay`
/// first: between turns an agent can go working, idle, working in a
/// moment, and the icon must not flicker with it.
@MainActor
final class AgentsWorkingTracker {
    private(set) var anyWorking = false
    private weak var model: OpenSessionsModel?
    private let stopDelay: TimeInterval
    private let onChange: (Bool) -> Void
    private var tabsWatch: AnyCancellable?
    private var tabWatches: [AnyCancellable] = []
    private var recomputeQueued = false
    private var pendingStop: DispatchWorkItem?

    init(model: OpenSessionsModel, stopDelay: TimeInterval = 2, onChange: @escaping (Bool) -> Void) {
        self.model = model
        self.stopDelay = stopDelay
        self.onChange = onChange
        tabsWatch = model.$tabs.sink { [weak self] tabs in self?.watch(tabs) }
    }

    /// The agents' reports count, never Temple's guesses, and only for a
    /// live process on this Mac: the tab icons' rule (ADR-056).
    static func anyWorking(_ tabs: [SessionTab]) -> Bool {
        tabs.contains(where: \.agentReportsWorking)
    }

    private func watch(_ tabs: [SessionTab]) {
        tabWatches = tabs.map { tab in
            tab.$programStatus
                .handleEvents(receiveOutput: { [weak self] status in
                    // A new turn restarts the hold now: `working` then `done`
                    // in one run-loop turn would otherwise leave the previous
                    // turn's stop armed, and the icon stop right after this one.
                    if status?.report.state == .working { self?.cancelPendingStop() }
                })
                .map { _ in () }
                .merge(with: tab.$activity.map { _ in () })
                .sink { [weak self] in self?.queueRecompute() }
        }
        queueRecompute()
    }

    /// `@Published` announces a change before it is made: read the tabs a
    /// run-loop turn later, once, however many changes came together.
    private func queueRecompute() {
        guard !recomputeQueued else { return }
        recomputeQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.recomputeQueued = false
            self.recompute()
        }
    }

    private func recompute() {
        guard model?.isQuitting != true else { return stopForQuit() }
        let working = Self.anyWorking(model?.tabs ?? [])
        if working {
            cancelPendingStop()
            set(true)
        } else if anyWorking, pendingStop == nil {
            let stop = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingStop = nil
                if !Self.anyWorking(self.model?.tabs ?? []) { self.set(false) }
            }
            pendingStop = stop
            DispatchQueue.main.asyncAfter(deadline: .now() + stopDelay, execute: stop)
        }
    }

    private func cancelPendingStop() {
        pendingStop?.cancel()
        pendingStop = nil
    }

    /// Quitting: the tab set is frozen from here and exits no longer reach
    /// it, so the icon stops now rather than waiting on reports that won't
    /// come.
    func stopForQuit() {
        cancelPendingStop()
        tabWatches = []
        tabsWatch = nil
        set(false)
    }

    private func set(_ working: Bool) {
        guard working != anyWorking else { return }
        anyWorking = working
        onChange(working)
    }
}

/// Temple's own icon, in the Dock and the ⌘⇥ switcher, while an agent works
/// (ADR-057): a faint light crosses the copper, then the icon rests. Chosen
/// by the owner from four mockups in the real switcher as the most subtle;
/// no other app's icon moves there, so it has to be easy to ignore.
@MainActor
final class AppIconShimmer {
    /// The light crosses the copper at the pace the owner chose (0.45 of
    /// the icon's width a second), at `frameInterval`, then the icon rests
    /// until `cycle` is up. Only the crossing costs anything: setting the
    /// icon costs Temple and the Dock a little each time (measured with a
    /// test app: 2.6% and 2% of a core at 10 frames a second for 1.6 s of
    /// every 4; 6.5% and 4.5% with no rest).
    static let frameInterval: TimeInterval = 0.125
    static let cycle: TimeInterval = 4
    static let speed: CGFloat = 0.45   // icon widths a second
    static let bandWidth: CGFloat = 0.39
    static let pixels = 256

    private let setIcon: (NSImage?) -> Void
    private let loadBase: () -> NSImage?
    /// Read at the first sweep, not at launch: the bundle's icon, before
    /// Temple has set any of its own.
    private lazy var frames: [NSImage]? = loadBase().flatMap { Self.frames(for: $0, pixels: Self.pixels) }
    private var wanted = false
    private var held = false   // Reduce Motion, screens asleep, the session switched away
    private var running = false
    private var showingFrame = false   // a frame of ours is the icon now
    private var step: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []

    init(base: @escaping () -> NSImage? = { NSApplication.shared.applicationIconImage },
         setIcon: @escaping (NSImage?) -> Void = { NSApplication.shared.applicationIconImage = $0 },
         watchSystem: Bool = true) {
        self.loadBase = base
        self.setIcon = setIcon
        if watchSystem { watchTheSystem() }
    }

    func setWorking(_ working: Bool) {
        wanted = working
        update()
    }

    private func update() {
        let shouldRun = wanted && !held && frames != nil
        if shouldRun, !running {
            running = true
            sweep(from: 0)
        } else if !shouldRun, running {
            running = false
            step?.cancel()
            step = nil
            restoreIcon()
        }
    }

    private func sweep(from index: Int) {
        guard running, let frames else { return }
        let next: Int, delay: TimeInterval
        if index < frames.count {
            setIcon(frames[index])
            showingFrame = true
            (next, delay) = (index + 1, Self.frameInterval)
        } else {
            restoreIcon()
            (next, delay) = (0, Self.rest(after: frames.count))
        }
        let work = DispatchWorkItem { [weak self] in self?.sweep(from: next) }
        step = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Back to the bundle's icon (`nil`), once.
    private func restoreIcon() {
        guard showingFrame else { return }
        showingFrame = false
        setIcon(nil)
    }

    /// How long the plain icon rests after a crossing of `frames` frames.
    static func rest(after frames: Int) -> TimeInterval {
        max(0.8, cycle - Double(frames) * frameInterval)
    }

    /// The light's crossing, rendered once as bitmaps: drawing each frame
    /// when it is set cost five times as much. It runs only over the
    /// copper's width, so no frame repeats the plain icon. `nil` for an
    /// icon with no copper to light (the bare SwiftPM binary's generic
    /// icon), so nothing is set at all.
    static func frames(for base: NSImage, pixels: Int) -> [NSImage]? {
        guard let (copper, minX, maxX) = copperMask(of: base, pixels: pixels) else { return nil }
        let side = CGFloat(pixels)
        let width = side * bandWidth
        let start = CGFloat(minX) - width, travel = CGFloat(maxX) - start
        let perFrame = side * speed * CGFloat(frameInterval)
        let count = max(2, Int((travel / perFrame).rounded(.up)))
        return (0..<count).map { k in
            let x = start + CGFloat(k) * perFrame
            let light = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                // Fades to transparent white, not `.clear` (transparent
                // black), which left dark fringes either side of the light.
                let white = NSColor.white
                NSGradient(colors: [white.withAlphaComponent(0), white.withAlphaComponent(0.28), white.withAlphaComponent(0)])!
                    .draw(in: NSRect(x: x, y: 0, width: width, height: side), angle: 0)
                copper.draw(in: rect, from: .zero, operation: .destinationIn, fraction: 1)
                return true
            }
            return rasterize(pixels: pixels) { rect in
                base.draw(in: rect)
                light.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }

    /// The icon's copper (clearly red over blue) and nothing else: the dark
    /// ground and the white prompt stay as they are.
    static func copperMask(of base: NSImage, pixels: Int) -> (NSImage, minX: Int, maxX: Int)? {
        let w = pixels, h = pixels
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        base.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = ctx.data else { return nil }
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var kept = 0, minX = w, maxX = 0
        for i in 0..<(w * h) {
            let r = Int(px[i * 4]), b = Int(px[i * 4 + 2])
            if r > 120 && r - b > 45 {
                kept += 1
                minX = min(minX, i % w); maxX = max(maxX, i % w)
            } else {
                for c in 0..<4 { px[i * 4 + c] = 0 }
            }
        }
        // A few stray warm pixels are not copper to light.
        guard kept > w * h / 50, let image = ctx.makeImage() else { return nil }
        return (NSImage(cgImage: image, size: NSSize(width: w, height: h)), minX, maxX)
    }

    private static func rasterize(pixels: Int, draw: (NSRect) -> Void) -> NSImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        draw(NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        let points = NSSize(width: pixels / 2, height: pixels / 2)
        rep.size = points   // 2x, like the bundle's own largest Dock sizes
        let image = NSImage(size: points)
        image.addRepresentation(rep)
        return image
    }

    /// Holds still with Reduce Motion on, and while nobody can see the icon
    /// (screens asleep, another user's session in front).
    private func watchTheSystem() {
        let workspace = NSWorkspace.shared
        let center = workspace.notificationCenter
        var screensAsleep = false, sessionAway = false
        let refresh: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.held = workspace.accessibilityDisplayShouldReduceMotion || screensAsleep || sessionAway
            self.update()
        }
        let watch: (Notification.Name, @escaping @MainActor () -> Void) -> NSObjectProtocol = { name, action in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in MainActor.assumeIsolated { action() } }
        }
        observers = [
            watch(NSWorkspace.accessibilityDisplayOptionsDidChangeNotification) { refresh() },
            watch(NSWorkspace.screensDidSleepNotification) { screensAsleep = true; refresh() },
            watch(NSWorkspace.screensDidWakeNotification) { screensAsleep = false; refresh() },
            watch(NSWorkspace.sessionDidResignActiveNotification) { sessionAway = true; refresh() },
            watch(NSWorkspace.sessionDidBecomeActiveNotification) { sessionAway = false; refresh() },
        ]
        // Where things stand now: notifications only report changes.
        screensAsleep = CGDisplayIsAsleep(CGMainDisplayID()) != 0
        if let session = CGSessionCopyCurrentDictionary() as? [String: Any] {
            sessionAway = (session[kCGSessionOnConsoleKey as String] as? Bool) == false
        }
        refresh()
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in observers { center.removeObserver(observer) }
    }
}

/// The two together, made once at launch by `AppStartup` (both entry points).
@MainActor
final class WorkingAppIcon {
    private let shimmer: AppIconShimmer
    private var tracker: AgentsWorkingTracker?

    init(model: AppModel) {
        let shimmer = AppIconShimmer()
        self.shimmer = shimmer
        let tracker = AgentsWorkingTracker(model: model.openSessions) { shimmer.setWorking($0) }
        self.tracker = tracker
        model.quitStarted = { [weak tracker] in tracker?.stopForQuit() }
    }

    /// The bundle's own icon, whatever frame the Dock shows: for alerts and
    /// the About panel, which otherwise take the current one and could
    /// catch the shimmer mid-crossing (the quit prompt appears exactly
    /// while an agent works).
    static var bundleIcon: NSImage { NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath) }

    static func showAbout() {
        NSApp.orderFrontStandardAboutPanel(options: [.applicationIcon: bundleIcon])
    }
}
