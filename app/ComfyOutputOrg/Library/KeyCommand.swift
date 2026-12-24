import AppKit

/// Single-key shortcuts for reviewing.
enum KeyCommand: Equatable, Sendable {
    case move(GridLayout.Direction, extend: Bool)
    case toggleViewer, closeViewer
    case decide(Decision)
    case rate(Int)
    case selectAll
    case compare
    case saveRecipe(rejects: Bool)

    enum FocusKind { case text, list, otherControl, none }

    /// - Parameter focus: What has the keyboard. Typing in a text field never triggers a shortcut.
    init?(characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags, focus: FocusKind) {
        guard focus != .text else { return nil }
        let flags = modifiers.intersection([.command, .option, .control, .shift])
        if flags == .command, characters.lowercased() == "a" { self = .selectAll; return }
        guard flags.isEmpty || flags == .shift else { return nil }

        // A focused list or button keeps the keys it needs itself.
        if focus == .none {
            switch keyCode {
            case 123: self = .move(.left, extend: flags == .shift); return
            case 124: self = .move(.right, extend: flags == .shift); return
            case 125: self = .move(.down, extend: flags == .shift); return
            case 126: self = .move(.up, extend: flags == .shift); return
            case 36, 49, 76: self = .toggleViewer; return
            default: break
            }
        }
        if keyCode == 53 { self = .closeViewer; return }
        guard flags.isEmpty else { return nil }
        switch characters.lowercased() {
        case "k": self = .decide(.keep)
        case "x": self = .decide(.reject)
        case "u": self = .decide(.none)
        case "c": self = .compare
        case "s": self = .saveRecipe(rejects: false)
        case "r": self = .saveRecipe(rejects: true)
        case let digit where digit.count == 1 && ("0"..."5").contains(digit): self = .rate(Int(digit)!)
        default: return nil
        }
    }

    @MainActor
    static func focusKind(in window: NSWindow) -> FocusKind {
        switch window.firstResponder {
        case is NSText: .text
        case is NSTableView: .list
        case let responder? where responder !== window && NSApp.isFullKeyboardAccessEnabled: .otherControl
        default: .none
        }
    }
}
