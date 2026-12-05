import AppKit
import SwiftUI

/// Popover content takes Temple's theme, not the system's.
///
/// A popover is a window of its own, and its material (the background) is
/// drawn by that window. `NSApp.appearance` and `RootView`'s
/// `preferredColorScheme` reach the content's environment (the text resolves
/// to the app's scheme) but not that window: Temple set to Light on a dark
/// Mac drew the usage card dark grey with dark text (Mentes 6d8a298e,
/// reproduced with `-AppleInterfaceStyle Dark` on the SwiftPM demo; a
/// `preferredColorScheme` inside the content did not change it). So the
/// popover's own window is given the theme's appearance once the content is
/// in it, and given an opaque window-background fill: the popover's glass
/// takes its tint from the system appearance whatever its window's says, and
/// a material on top of it stays grey. With the System theme neither is
/// applied: the popover follows the Mac, glass and all, as before.
struct PopoverTheme: ViewModifier {
    @EnvironmentObject private var model: AppModel

    func body(content: Content) -> some View {
        let appearance = model.effectiveTheme.nsAppearance
        if appearance == nil {
            content
        } else {
            content
                .background(WindowAppearance(appearance: appearance))
                .presentationBackground(Palette.panelBackground)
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
