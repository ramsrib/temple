import AppKit
import GhosttyKit

/// The Mac pointer for each shape libghostty asks for: the I-beam over text,
/// the hand over a link while ⌘ is held, and whatever a program sets itself
/// (OSC 22). Ghostty's own app maps the same shapes; the rest leave the
/// pointer as it is.
enum TerminalCursor {
    @MainActor
    static func cursor(for shape: ghostty_action_mouse_shape_e) -> NSCursor? {
        switch shape {
        case GHOSTTY_MOUSE_SHAPE_DEFAULT: .arrow
        case GHOSTTY_MOUSE_SHAPE_TEXT: .iBeam
        case GHOSTTY_MOUSE_SHAPE_VERTICAL_TEXT: .iBeamCursorForVerticalLayout
        case GHOSTTY_MOUSE_SHAPE_POINTER: .pointingHand
        case GHOSTTY_MOUSE_SHAPE_GRAB: .openHand
        case GHOSTTY_MOUSE_SHAPE_GRABBING: .closedHand
        case GHOSTTY_MOUSE_SHAPE_CONTEXT_MENU: .contextualMenu
        case GHOSTTY_MOUSE_SHAPE_CROSSHAIR: .crosshair
        case GHOSTTY_MOUSE_SHAPE_NOT_ALLOWED: .operationNotAllowed
        case GHOSTTY_MOUSE_SHAPE_W_RESIZE: .resizeLeft
        case GHOSTTY_MOUSE_SHAPE_E_RESIZE: .resizeRight
        case GHOSTTY_MOUSE_SHAPE_N_RESIZE: .resizeUp
        case GHOSTTY_MOUSE_SHAPE_S_RESIZE: .resizeDown
        case GHOSTTY_MOUSE_SHAPE_NS_RESIZE: .resizeUpDown
        case GHOSTTY_MOUSE_SHAPE_EW_RESIZE: .resizeLeftRight
        default: nil
        }
    }
}
