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
    case writePrompt

    enum FocusKind { case text, list, otherControl, none }

    /// Everything for reviewing is under the left hand: A and F go back and forth, D keeps, X rejects, S saves the recipe, R
    /// rejects and saves it, G writes a prompt, Z clears. The arrow keys, K and U do the same as ever.
    /// - Parameters:
    ///   - focus: What has the keyboard. Typing in a text field never triggers a shortcut.
    ///   - isViewing: One large image is open. No list can be seen to move in then, so the arrow keys go through the images
    ///     whatever was clicked before.
    init?(characters: String, keyCode: UInt16, modifiers: NSEvent.ModifierFlags, focus: FocusKind, isViewing: Bool = false) {
        guard focus != .text else { return nil }
        let flags = modifiers.intersection([.command, .option, .control, .shift])
        if flags == .command, characters.lowercased() == "a" { self = .selectAll; return }
        guard flags.isEmpty || flags == .shift else { return nil }

        // A focused list or button keeps the keys it needs itself.
        if focus == .none || isViewing && (focus == .list || (123...126).contains(keyCode)) {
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
        case "d", "k": self = .decide(.keep)
        case "x": self = .decide(.reject)
        case "z", "u": self = .decide(.none)
        case "a": self = .move(.left, extend: false)
        case "f": self = .move(.right, extend: false)
        case "c": self = .compare
        case "s": self = .saveRecipe(rejects: false)
        case "r": self = .saveRecipe(rejects: true)
        case "g": self = .writePrompt
        case let digit where digit.count == 1 && ("0"..."5").contains(digit): self = .rate(Int(digit)!)
        default: return nil
        }
    }

    /// For the activity log.
    var name: String {
        switch self {
        case .move: "move"
        case .toggleViewer: "open"
        case .closeViewer: "close"
        case .decide(let decision): decision == .none ? "clear" : decision.rawValue
        case .rate: "rate"
        case .selectAll: "all"
        case .compare: "compare"
        case .saveRecipe(let rejects): rejects ? "reject_recipe" : "recipe"
        case .writePrompt: "prompt"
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
