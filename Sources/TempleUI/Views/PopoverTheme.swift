import AppKit
import SwiftUI

/// Popover content takes Temple's theme and floating-panel surface.
///
/// A popover is a window of its own, and its material (the background) is
/// drawn by that window. `NSApp.appearance` and `RootView`'s
/// `preferredColorScheme` reach the content's environment (the text resolves
/// to the app's scheme) but not that window: Temple set to Light on a dark
/// Mac drew the usage card dark grey with dark text (Mentes 6d8a298e). Every
/// popover therefore paints `Palette.floatingSurface` with a subtle hairline
/// edge so it separates cleanly from both the sidebar and the content pane in
/// dark and light modes, and when Light or Dark overrides System, the popover's
/// own window also gets that `NSAppearance`.
struct PopoverTheme: ViewModifier {
    @EnvironmentObject private var model: AppModel

    func body(content: Content) -> some View {
        let appearance = model.effectiveTheme.nsAppearance
        let bordered = content
            .overlay(
                RoundedRectangle(cornerRadius: Radius.panel, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 1)
            )
            .presentationBackground(Palette.floatingSurface)
        if let appearance {
            bordered
                .background(WindowAppearance(appearance: appearance))
        } else {
            bordered
        }
    }
}

extension View {
    /// For the root of every `.popover`'s content.
    func popoverTheme() -> some View { modifier(PopoverTheme()) }
}

/// Sets its window's appearance: the popover's, when inside one.
private struct WindowAppearance: NSViewRepresentable {
    let appearance: NSAppearance?

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.appearanceToApply = appearance
        view.apply()
    }

    final class Probe: NSView {
        var appearanceToApply: NSAppearance?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            apply()
        }

        func apply() {
            guard let window, window.appearance?.name != appearanceToApply?.name else { return }
            window.appearance = appearanceToApply
        }
    }
}
