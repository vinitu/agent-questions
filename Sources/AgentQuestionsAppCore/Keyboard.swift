import AppKit
import Foundation

package enum InterviewKeyboardAction: Equatable {
    case forward
    case consume
    case space
    case moveUp
    case moveDown
    /// Enter: done, next question (send on the check row).
    case enter
    /// Command-Return: send the batch from anywhere.
    case submit
    /// Escape: leave the answer field, or drop the current take.
    case escape
    /// Keys 1…6: answer button by number.
    case digit(Int)
    /// Backspace / Forward Delete outside the answer field.
    case withdraw
    case erasePending
    case paste
    /// A printable key outside the answer field: start typing with it.
    case type(String)
}

/// Modifier keys of one event.
package struct KeyModifiers: Equatable, Sendable {
    package var command = false
    package var control = false
    package var option = false
    package var shift = false

    package init(command: Bool = false, control: Bool = false, option: Bool = false, shift: Bool = false) {
        self.command = command
        self.control = control
        self.option = option
        self.shift = shift
    }

    /// Command, Control or Option: a menu shortcut, never an interview key.
    var isChord: Bool { command || control || option }
}

package func interviewKeyModifiers(_ flags: NSEvent.ModifierFlags) -> KeyModifiers {
    KeyModifiers(command: flags.contains(.command), control: flags.contains(.control),
                 option: flags.contains(.option), shift: flags.contains(.shift))
}

/// Number keys of the main row and the keypad, by key code.
private let digitKeyCodes: [Int: Int] = [
    18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6,
    83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6,
]

/// The text of a key that types something: letters, digits, punctuation and
/// symbols. Arrows and function keys carry private-use characters and do not.
func interviewPrintableText(_ characters: String?, allowSpace: Bool) -> String? {
    guard let characters, !characters.isEmpty else { return nil }
    for scalar in characters.unicodeScalars {
        if CharacterSet.controlCharacters.contains(scalar) { return nil }
        if (0xF700...0xF8FF).contains(scalar.value) { return nil }
        if scalar == " " { if !allowSpace { return nil } } else if CharacterSet.whitespacesAndNewlines.contains(scalar) {
            return nil
        }
    }
    return characters
}

/// Pure routing policy, so every key can be tested without AppKit events.
/// `isTextEditor` is true when the answer field has focus and editing is on;
/// `isEditing` is true from the first typed key, before the field takes focus.
package func interviewKeyboardAction(
    keyCode: Int,
    characters: String?,
    isKeyDown: Bool,
    isAutoRepeat: Bool,
    isTextEditor: Bool,
    isEditing: Bool,
    modifiers: KeyModifiers,
    buttonCount: Int = 6,
    awaitingEditor: Bool = false
) -> InterviewKeyboardAction {
    let isReturn = keyCode == 36 || keyCode == 76
    let once: (InterviewKeyboardAction) -> InterviewKeyboardAction = {
        isKeyDown && !isAutoRepeat ? $0 : .consume
    }

    // Command-Return sends from anywhere, the answer field included.
    if isReturn, modifiers.command, !modifiers.control, !modifiers.option {
        return once(.submit)
    }
    if awaitingEditor || (isEditing && !isTextEditor) {
        if modifiers.command && !modifiers.control && !modifiers.option && !modifiers.shift && keyCode == 9 {
            return once(.paste)
        }
        if !modifiers.command && !modifiers.control {
            if !modifiers.option {
                if keyCode == 51 || keyCode == 117 { return once(.erasePending) }
                if isReturn && modifiers.shift { return once(.type("\n")) }
            }
            if isKeyDown, let text = interviewPrintableText(characters, allowSpace: true) {
                return .type(text)
            }
        }
    }
    if isTextEditor {
        if keyCode == 53 { return isKeyDown ? once(.escape) : .forward }
        if isReturn, !modifiers.isChord, !modifiers.shift { return once(.enter) }
        return .forward // Shift-Return makes a new line; the rest is text
    }
    if modifiers.isChord { return .forward }
    if isEditing {
        if keyCode == 53 { return once(.escape) }
        if isReturn, !modifiers.shift { return once(.enter) }
        return .forward
    }

    switch keyCode {
    case 49: // Space
        if modifiers.shift { return .forward }
        return once(.space)
    case 126, 125: // Up / Down; repeat is useful in lists
        if modifiers.shift { return .forward }
        return isKeyDown ? (keyCode == 126 ? .moveUp : .moveDown) : .forward
    case 36, 76:
        if modifiers.shift { return .forward }
        return once(.enter)
    case 53:
        return isKeyDown ? once(.escape) : .forward
    case 51, 117: // Backspace, Forward Delete
        return once(.withdraw)
    default:
        break
    }
    if let digit = digitKeyCodes[keyCode], digit <= buttonCount, !modifiers.shift {
        return isKeyDown ? once(.digit(digit)) : .forward
    }
    if isKeyDown, let text = interviewPrintableText(characters, allowSpace: false) {
        return once(.type(text))
    }
    return .forward
}

/// Window-level keyboard routing for the interview.
@MainActor
package protocol KeyboardRouting: AnyObject {
    var onSpace: (() -> Void)? { get set }
    var onUp: (() -> Void)? { get set }
    var onDown: (() -> Void)? { get set }
    var onEnter: (() -> Void)? { get set }
    var onSubmit: (() -> Void)? { get set }
    var onEscape: (() -> Void)? { get set }
    var onDigit: ((Int) -> Void)? { get set }
    var onWithdraw: (() -> Void)? { get set }
    var buttonCount: (() -> Int)? { get set }
    var isAwaitingEditor: (() -> Bool)? { get set }
    var onErasePending: (() -> Void)? { get set }
    var onType: ((String) -> Void)? { get set }
    /// Whether the answer field owns the keys. When false, a merely focused
    /// editor still hands every key to the interview: macOS 26 may focus the
    /// first text field on window open without intent.
    var isEditing: (() -> Bool)? { get set }
    func install()
    func remove()
}

@MainActor
package final class KeyboardRouter: KeyboardRouting {
    private var monitor: Any?

    package var onSpace: (() -> Void)?
    package var onUp: (() -> Void)?
    package var onDown: (() -> Void)?
    package var onEnter: (() -> Void)?
    package var onSubmit: (() -> Void)?
    package var onEscape: (() -> Void)?
    package var onDigit: ((Int) -> Void)?
    package var onWithdraw: (() -> Void)?
    package var buttonCount: (() -> Int)?
    package var isAwaitingEditor: (() -> Bool)?
    package var onErasePending: (() -> Void)?
    package var onType: ((String) -> Void)?
    package var isEditing: (() -> Bool)?

    package init() {}

    package func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp]) { [weak self] event in
            Self.monitored(event, router: self, window: NSApp.keyWindow)
        }
    }

    static func monitored(_ event: NSEvent, router: KeyboardRouter?, window: NSWindow?) -> NSEvent? {
        guard let router else { return event }
        return router.route(event, window: window)
    }

    package func remove() {
        if let current = monitor {
            NSEvent.removeMonitor(current)
        }
        monitor = nil
    }

    private func route(_ event: NSEvent, window: NSWindow?) -> NSEvent? {
        guard let window else { return event }
        let editing = isEditing?() ?? false
        let inText = window.firstResponder is NSTextView
        let action = interviewKeyboardAction(
            keyCode: Int(event.keyCode),
            characters: event.type == .keyDown ? event.characters : nil,
            isKeyDown: event.type == .keyDown,
            isAutoRepeat: event.type == .keyDown && event.isARepeat,
            isTextEditor: inText && editing,
            isEditing: editing,
            modifiers: interviewKeyModifiers(event.modifierFlags),
            buttonCount: buttonCount?() ?? 0,
            awaitingEditor: isAwaitingEditor?() ?? false)

        switch action {
        case .forward: return event
        case .consume: return nil
        case .space: onSpace?()
        case .moveUp: onUp?()
        case .moveDown: onDown?()
        case .enter: onEnter?()
        case .submit: onSubmit?()
        case .escape: onEscape?()
        case .digit(let number): onDigit?(number)
        case .withdraw: onWithdraw?()
        case .erasePending: onErasePending?()
        case .paste:
            if let text = NSPasteboard.general.string(forType: .string) { onType?(text) }
        case .type(let text): onType?(text)
        }
        return nil
    }
}
