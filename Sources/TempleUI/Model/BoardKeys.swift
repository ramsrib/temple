import AppKit

/// What the Board does with a key.
enum BoardKeyCommand: Equatable {
    case move(BoardModel.Direction)
    case open
    /// Space: the selected card's tooltip.
    case peek
    case escape
    /// ⌘⌫: finished with it. A card not started is deleted.
    case done
    /// Esc in one of the Board's own fields.
    case stopWriting
    /// ⌘Return in a message: what its button says.
    case submit
    /// Return or ⇧Return in a message: a new line, as in any text.
    case newLine
    /// ⇥ and ⇧⇥ in a message: to the next of its controls and round again.
    case nextControl, previousControl
    /// On a control: the arrows change it, Return and Space press it, and Esc
    /// goes back to the text.
    case changeControl(Int), pressControl, leaveControl
    /// In the calendar.
    case moveTime(BoardModel.Direction), switchTimePart, closeTime
}

/// The Board's key map, as a pure decision (as `HistoryKeys` is). RootView's
/// key monitor asks it on every keyDown while the Board is the active tab.
enum BoardKeys {
    /// `editing`: a text field has the keyboard (a card being written, a
    /// column's name, the sidebar search), and every key is its own, but for
    /// a few in the Board's own fields (`writing`). `message`: the field is a
    /// message, not a column's name, which Return finishes. `control`: ⇥ has
    /// gone from the message's text to one of its controls.
    static func route(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, editing: Bool, writing: Bool = false,
                      message: Bool = false, control: Bool = false) -> BoardKeyCommand? {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        if editing {
            guard writing else { return nil }
            if message, keyCode == 48 { return flags.isEmpty ? .nextControl : flags == .shift ? .previousControl : nil }
            if message, control, flags.isEmpty {
                switch keyCode {
                case 123, 126: return .changeControl(-1)
                case 124, 125: return .changeControl(1)
                case 36, 76, 49: return .pressControl
                case 53: return .leaveControl
                default: break   // typing goes on in the text
                }
            }
            if flags.isEmpty, keyCode == 53 { return .stopWriting }
            guard message, keyCode == 36 || keyCode == 76 else { return nil }
            return flags == .command ? .submit : flags.isEmpty || flags == .shift ? .newLine : nil
        }
        if flags == .command { return keyCode == 51 ? .done : nil }
        guard flags.isEmpty else { return nil }
        return switch keyCode {
        case 123: .move(.left)
        case 124: .move(.right)
        case 125: .move(.down)
        case 126: .move(.up)
        case 36, 76: .open
        case 49: .peek
        case 53: .escape
        default: nil
        }
    }

    /// The calendar over a message, open: its arrows, ⇥ between the days and
    /// the hours, and Return or Esc to close it with what it shows.
    static func calendar(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> BoardKeyCommand? {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        if keyCode == 48, flags.isEmpty || flags == .shift { return .switchTimePart }
        guard flags.isEmpty else { return nil }
        return switch keyCode {
        case 123: .moveTime(.left)
        case 124: .moveTime(.right)
        case 125: .moveTime(.down)
        case 126: .moveTime(.up)
        case 36, 76, 53: .closeTime
        default: nil
        }
    }

    @MainActor
    static func perform(_ command: BoardKeyCommand, on board: BoardModel, undoManager: UndoManager?) {
        switch command {
        case .move(let direction): board.moveSelection(direction, nearest: board.geometry.nearest)
        case .open: board.openSelected()
        case .peek: board.togglePeek()
        case .escape: if !board.drag.cancel() { board.escape() }
        case .stopWriting: board.stopWriting()
        case .submit: board.commitComposer(undoManager: undoManager)
        case .nextControl: board.moveControl(by: 1)
        case .previousControl: board.moveControl(by: -1)
        case .changeControl(let step): board.changeControl(by: step)
        case .pressControl: board.pressControl(undoManager: undoManager)
        case .leaveControl: board.composer?.control = nil
        case .moveTime(let direction): board.moveTime(direction)
        case .switchTimePart: board.composer?.picksHour.toggle()
        case .closeTime: board.composer?.picksTime = false
        case .newLine: (NSApp.keyWindow?.firstResponder as? NSTextView)?.insertNewlineIgnoringFieldEditor(nil)
        case .done:
            let cards = board.selectedInOrder, planned = cards.compactMap(\.planned)
            if !cards.isEmpty, planned.count == cards.count {
                board.deleteCards(planned, undoManager: undoManager)
            } else if !cards.isEmpty {
                board.move(cards, to: BoardState.done, undoManager: undoManager)
            }
        }
    }
}
