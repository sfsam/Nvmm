//
//  Nvmm
//  KeyInput.swift
//
//  Pure keyboard input types and Neovim key-notation encoding.
//
//  A normalized Cocoa key event becomes a `KeyboardEvent`; `routeKeyEvent` turns
//  it into one `nvim_input` payload, or the empty string for events that produce
//  no input. This layer is value logic with no AppKit dependency, so it is unit
//  tested in isolation. It also holds the marked-text / IME composition policy:
//  whether to offer an event to Cocoa, how dead-key and IME sessions treat
//  Escape/Delete/focus loss, how a Cocoa handle-event transaction resolves, and
//  how committed text is transported. The single-row preedit geometry math lives
//  in `Composition.swift`.
//

import Foundation

/// Raw modifier-flag bit patterns AppKit reports for the physical Option keys.
/// Used to attribute an Option press to the left or right key.
nonisolated let leftOptionFlag: UInt = 0x080020
nonisolated let rightOptionFlag: UInt = 0x080040

nonisolated struct KeyModifiers: Equatable, Sendable {
    var shift = false
    var control = false
    var option = false
    var command = false

    var isEmpty: Bool { !shift && !control && !option && !command }
}

nonisolated enum NamedKey: Sendable, Equatable {
    case carriageReturn, tab, space, backspace, deleteForward, escape, help
    /// Neovim's own keypad Enter key, sent as `<kEnter>` to match MacVim and
    /// Neovide, so it can be mapped apart from Return. Unmapped, Neovim
    /// treats it as Enter, except at the `-- More --` prompt. `<CR>` mappings
    /// do not fire for it, so a plugin that maps only `<CR>` does not see it.
    /// Sending `<CR>` would avoid that but leave the key impossible to map on
    /// its own.
    case keypadEnter
    case home, end, pageUp, pageDown, left, right, up, down
    case volumeUp, volumeDown, mute
    case f1, f2, f3, f4, f5, f6, f7, f8, f9, f10
    case f11, f12, f13, f14, f15, f16, f17, f18, f19, f20
    case f21, f22, f23, f24, f25, f26, f27, f28, f29, f30
    case f31, f32, f33, f34, f35

    /// The Neovim key-notation name (the text between `<` and `>`).
    var name: String {
        switch self {
        case .carriageReturn: return "CR"
        case .tab:            return "Tab"
        case .space:          return "Space"
        case .backspace:      return "BS"
        case .deleteForward:  return "Del"
        case .escape:         return "Esc"
        case .help:           return "Help"
        case .keypadEnter:    return "kEnter"
        case .home:           return "Home"
        case .end:            return "End"
        case .pageUp:         return "PageUp"
        case .pageDown:       return "PageDown"
        case .left:           return "Left"
        case .right:          return "Right"
        case .up:             return "Up"
        case .down:           return "Down"
        case .volumeUp:       return "VolumeUp"
        case .volumeDown:     return "VolumeDown"
        case .mute:           return "Mute"
        case .f1:  return "F1";  case .f2:  return "F2";  case .f3:  return "F3"
        case .f4:  return "F4";  case .f5:  return "F5";  case .f6:  return "F6"
        case .f7:  return "F7";  case .f8:  return "F8";  case .f9:  return "F9"
        case .f10: return "F10"; case .f11: return "F11"; case .f12: return "F12"
        case .f13: return "F13"; case .f14: return "F14"; case .f15: return "F15"
        case .f16: return "F16"; case .f17: return "F17"; case .f18: return "F18"
        case .f19: return "F19"; case .f20: return "F20"; case .f21: return "F21"
        case .f22: return "F22"; case .f23: return "F23"; case .f24: return "F24"
        case .f25: return "F25"; case .f26: return "F26"; case .f27: return "F27"
        case .f28: return "F28"; case .f29: return "F29"; case .f30: return "F30"
        case .f31: return "F31"; case .f32: return "F32"; case .f33: return "F33"
        case .f34: return "F34"; case .f35: return "F35"
        }
    }
}

/// A key position that a Control or Command special case may fall back on.
/// The raw value is the character the key types on a US layout.
nonisolated enum PhysicalKey: String, Sendable, Equatable {
    case other = "", digit2 = "2", digit6 = "6", minus = "-", period = "."
}

/// The symbol a key stands for in the Control and Command special cases: the
/// layout's character when it is one ASCII scalar, otherwise the character
/// the US key in the same spot types. So Dvorak's `[` key stays `[`, while
/// AZERTY's `é` key counts as `2`.
nonisolated func symbolKey(_ text: String, _ physical: PhysicalKey) -> String {
    let scalars = text.unicodeScalars
    if scalars.count == 1, let scalar = scalars.first, scalar.isASCII {
        return text
    }
    return physical.rawValue
}

/// A Command, Control, or Meta chord's key on a layout that is not
/// ASCII-capable, such as Russian, Greek, or Hebrew, read from what the key
/// types with Command held. Those layouts give QWERTY keys there, as macOS
/// shortcuts read them, so Control-с sends <C-c> and Greek Control-Shift-W
/// sends <C-S-w> rather than <C-΅>. A mapped value that is not one printable,
/// non-space ASCII character, such as a key's control character, keeps the
/// layout's own `fallback`.
nonisolated func commandMapKey(_ mapped: String,
                               fallback: @autoclosure () -> String) -> String {
    let scalars = mapped.unicodeScalars
    guard scalars.count == 1, let scalar = scalars.first,
          (0x21...0x7E).contains(scalar.value) else { return fallback() }
    return mapped
}

/// The Shift form of a Command-map key, from what the key gives with Command
/// and with Command-Shift. Some layouts give the same character for both;
/// there a letter is uppercased, and any other key gives nothing, so the
/// event's own Shift character stands.
nonisolated func shiftedCommandMapKey(_ unshifted: String,
                                      _ shifted: String) -> String {
    if shifted != unshifted { return shifted }
    let scalars = unshifted.unicodeScalars
    if scalars.count == 1, let scalar = scalars.first, scalar.isASCII,
       scalar.properties.isAlphabetic {
        return unshifted.uppercased()
    }
    return ""
}

/// The key fields of a Command or Control chord on a layout that is not
/// ASCII-capable. `base` and `shifted` are what the key gives with Command
/// and, when Shift is held, with Command-Shift; `unmodified` and `resolved`
/// are the event's own, kept where the Command map gives no ASCII key.
nonisolated func commandMapChordKeys(
    base: String, shifted: String?,
    unmodified: @autoclosure () -> String, resolved: String
) -> (key: String, resolved: String) {
    (commandMapKey(base.lowercased(), fallback: unmodified()),
     commandMapResolvedKey(base: base, shifted: shifted, resolved: resolved))
}

/// The Shift-applied key of a chord on a layout that is not ASCII-capable,
/// from the Command map as in `commandMapChordKeys`. A Meta chord needs only
/// this one.
nonisolated func commandMapResolvedKey(base: String, shifted: String?,
                                       resolved: String) -> String {
    guard let shifted else { return commandMapKey(base, fallback: resolved) }
    return commandMapKey(shiftedCommandMapKey(base, shifted),
                         fallback: resolved)
}

/// Whether a Command or Control chord's Shift is already in its symbol, as
/// in `^` from Shift-6, so encoding S- again would change the key. A symbol
/// with a letter keeps S-, and so does a key that Shift leaves as it was,
/// such as a keypad digit.
nonisolated func shiftIsEmbodied(_ event: KeyboardEvent) -> Bool {
    let resolved = event.resolvedKeyCharacters
    return event.modifierKeys.shift && !resolved.isEmpty &&
        resolved != event.keyCharacters &&
        resolved.rangeOfCharacter(from: .letters) == nil
}

/// Appends the modifier prefix in canonical order, which makes emitted input
/// deterministic and easy to test.
nonisolated func appendModifiers(_ result: inout String, _ value: KeyModifiers) {
    if value.control { result += "C-" }
    if value.shift   { result += "S-" }
    if value.option  { result += "M-" }
    if value.command { result += "D-" }
}

/// Encodes a named key with its modifiers, e.g. `<C-Left>`.
nonisolated func encodeNamed(_ key: NamedKey, _ value: KeyModifiers = KeyModifiers()) -> String {
    var result = "<"
    appendModifiers(&result, value)
    result += key.name
    result += ">"
    return result
}

/// Escapes literal text for `nvim_input`, where `<` introduces key notation.
nonisolated func escapeText(_ text: String) -> String {
    guard text.contains("<") else { return text }
    var result = ""
    result.reserveCapacity(text.count)
    for character in text {
        if character == "<" { result += "<lt>" } else { result.append(character) }
    }
    return result
}

/// Whether text holds one of AppKit's function-key characters (U+F700 to
/// U+F747). A key that Nvmm does not name, such as keypad Clear, reports one
/// whatever the modifiers; it is not text. The rest of the private-use area,
/// such as the Apple logo at U+F8FF, is ordinary text.
nonisolated func isFunctionKeyText(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0xF700...0xF747).contains($0.value) }
}

/// Encodes text carrying modifiers, e.g. `<D-c>`. A bare `<` becomes `<lt>`.
nonisolated func encodeModified(_ text: String, _ value: KeyModifiers) -> String {
    if value.isEmpty { return escapeText(text) }

    var result = "<"
    appendModifiers(&result, value)
    result += (text == "<") ? "lt" : text
    result += ">"
    return result
}

/// One normalized Cocoa key event: the fields `routeKeyEvent` needs, filled in
/// by the view that receives the `NSEvent`.
///
/// Plain typing sends `characters`. A Command or Control chord is named by
/// `keyCharacters`, or by `resolvedKeyCharacters` when Shift is part of a
/// symbol, and Option as Meta by `resolvedKeyCharacters`. Those come from the
/// layout itself, except that Command, Control, and Meta chords on a layout
/// that is not ASCII-capable read its Command map. The Control-2, -6, and
/// -minus cases and Command-period also fall back on the key's position,
/// through `symbolKey`.
nonisolated struct KeyboardEvent: Sendable {
    var keyCode: UInt16 = 0
    /// Cocoa's `characters`: the text the layout produces, modifiers applied.
    var characters = ""
    /// Unshifted Cocoa key identity, with modifier transformations removed.
    /// On a layout that is not ASCII-capable, a Command or Control chord takes
    /// it from the layout's Command map instead (see `commandMapChordKeys`).
    var keyCharacters = ""
    /// Cocoa's resolved key identity after applying Shift, but not Caps Lock,
    /// Command, Control, or Option. Command and Control chords on a layout
    /// that is not ASCII-capable take it from the Command map, like
    /// `keyCharacters`, and so do Option chords whose Option key is Meta.
    var resolvedKeyCharacters = ""
    var modifierKeys = KeyModifiers()
    var named: NamedKey?
    /// The key's position, used only through `symbolKey`.
    var physical: PhysicalKey = .other
    /// Whether the key is on the numeric keypad.
    var keypad = false
    var capsLock = false
    var isRepeat = false
    var leftOption = false
    var rightOption = false
    /// Whether Option acts as Meta, sending `<M-…>` instead of layout text.
    /// Set from `optionActsAsMeta`.
    var optionIsMeta = false
}

/// Which Option keys act as Meta rather than typing layout characters.
nonisolated enum OptionAsMeta: Int, CaseIterable, Sendable {
    case off, left, right, both
}

/// Records which physical Option key produced this event from the raw flags.
nonisolated func setOptionSides(_ event: inout KeyboardEvent, rawFlags: UInt) {
    event.leftOption = (rawFlags & leftOptionFlag) == leftOptionFlag
    event.rightOption = (rawFlags & rightOptionFlag) == rightOptionFlag
}

/// Whether the held Option key is one the setting makes Meta. With one side
/// chosen, the other Option key still types the layout's characters. An
/// Option press that names no side counts as the left key.
nonisolated func optionSideActsAsMeta(_ event: KeyboardEvent,
                                      _ setting: OptionAsMeta) -> Bool {
    switch setting {
    case .off:   return false
    case .left:  return event.leftOption || !event.rightOption
    case .right: return event.rightOption
    case .both:  return true
    }
}

/// Whether a held Option key acts as Meta under the setting.
///
/// Only Option chords that would otherwise type text qualify: Space, and keys
/// whose Shift-applied character can be written as `<M-…>`. Command, Control,
/// and the other named keys already reach Neovim with M- and are unchanged.
nonisolated func optionActsAsMeta(_ event: KeyboardEvent,
                                  _ setting: OptionAsMeta) -> Bool {
    let mods = event.modifierKeys
    guard mods.option, !mods.command, !mods.control else { return false }
    if let named = event.named {
        if named != .space { return false }
    } else if !isMetaKeyCharacter(event.resolvedKeyCharacters) {
        return false
    }
    return optionSideActsAsMeta(event, setting)
}

/// Whether text is one printable code point for `<M-…>`. Neovim keeps only
/// the first code point of a character with combining marks and drops a
/// longer string, so those, control characters, whitespace, and AppKit's
/// private-use function-key characters stay on the ordinary path.
nonisolated func isMetaKeyCharacter(_ text: String) -> Bool {
    let scalars = text.unicodeScalars
    guard scalars.count == 1, let scalar = scalars.first else { return false }
    switch scalar.properties.generalCategory {
    case .control, .format, .privateUse, .surrogate, .unassigned:
        return false
    default:
        return !scalar.properties.isWhitespace
    }
}

nonisolated func hasOnlyControl(_ value: KeyModifiers) -> Bool {
    value.control && !value.shift && !value.option && !value.command
}

/// Converts a normalized Cocoa key event into one `nvim_input` payload. An empty
/// result means the event produces no Neovim input.
nonisolated func routeKeyEvent(_ event: KeyboardEvent) -> String {
    if hasOnlyControl(event.modifierKeys) {
        if event.named == .space { return "<Nul>" }
        // The unmodified key, which the Control path below also reads. A
        // layout's own Control mapping is not used here either. Keypad keys
        // type the same digits and minus, but keep their own <C-…> keys.
        let symbol = event.keypad
            ? "" : symbolKey(event.keyCharacters, event.physical)
        switch symbol {
        case "2": return "<Nul>"
        case "6": return "\u{1e}"
        case "-": return "<C-_>"
        default:  break
        }
    }

    let optionSpaceProducedText = !event.optionIsMeta &&
        event.named == .space && event.modifierKeys.option &&
        !event.modifierKeys.command && !event.modifierKeys.control &&
        !event.characters.isEmpty && event.characters != " "
    if let named = event.named, !optionSpaceProducedText {
        return encodeNamed(named, event.modifierKeys)
    }

    if isFunctionKeyText(event.characters) { return "" }

    if event.modifierKeys.command || event.modifierKeys.control {
        var encodedModifiers = event.modifierKeys
        var key = event.keyCharacters
        if shiftIsEmbodied(event) {
            // Shift-produced punctuation (for example `^` from Shift-6) already
            // carries Shift in the symbol. Encoding S- again changes its key.
            encodedModifiers.shift = false
            key = event.resolvedKeyCharacters
        }
        if key.isEmpty { return "" }
        return encodeModified(key, encodedModifiers)
    }

    if event.optionIsMeta {
        // The key as typed with Shift but not Option, e.g. `H` or `!`. Shift
        // is already in the character; Neovim reads <M-S-h> as <M-H> anyway.
        return encodeModified(event.resolvedKeyCharacters,
                              KeyModifiers(option: true))
    }

    return escapeText(event.characters)
}

nonisolated enum KeyEquivalentAction: Sendable, Equatable {
    case unhandled
    case deferToAppKit
    case forwardToKeyDown
}

/// Decides how a key equivalent should be handled: left to AppKit's menu, sent
/// on to `keyDown`, or ignored so AppKit continues its search.
/// `keyEquivalentCharacters` is the event's own `charactersIgnoringModifiers`,
/// which AppKit reads for Command-period, rather than a Command-map key.
nonisolated func arbitrateKeyEquivalent(isKeyDown: Bool,
                                        hasEnabledMenuEquivalent: Bool,
                                        keyEquivalentCharacters: String,
                                        event: KeyboardEvent) -> KeyEquivalentAction {
    if !isKeyDown { return .unhandled }
    if hasEnabledMenuEquivalent { return .deferToAppKit }

    let mods = event.modifierKeys
    if event.named == .space && mods.command && mods.control {
        // Preserve the system Character Viewer shortcut.
        return .deferToAppKit
    }

    // AppKit turns Command with a `.` from charactersIgnoringModifiers into
    // cancelOperation:, whatever the key code. That field applies a layout's
    // Command remapping (such as Dvorak - QWERTY ⌘), so match on it too.
    let commandPeriod = mods.command &&
        symbolKey(keyEquivalentCharacters, event.physical) == "."
    if (event.named == .tab && mods.control) ||
        (event.named == .space && !mods.isEmpty) || commandPeriod {
        return .forwardToKeyDown
    }
    return .unhandled
}

// MARK: - Composition policy

/// The lifecycle phase of a Cocoa marked-text session.
nonisolated enum CompositionPhase: Sendable, Equatable {
    case inactive, marked, suspended, cancelling
}

/// The source of a marked-text session, which selects its Escape/Delete/focus
/// policy. Captured once when the session starts.
///
///   dead key: Escape commits, Delete cancels before Cocoa, focus loss cancels.
///   IME:      Escape cancels, Delete edits through Cocoa, focus loss suspends.
///   unknown:  conservative cancellation behavior.
nonisolated enum CompositionKind: Sendable, Equatable {
    case unknown, deadKey, ime
}

nonisolated func deadKeyEscapeCommits(_ kind: CompositionKind) -> Bool {
    kind == .deadKey
}

nonisolated func deleteCancelsBeforeCocoa(_ kind: CompositionKind) -> Bool {
    kind == .deadKey
}

nonisolated func focusLossSuspends(_ kind: CompositionKind) -> Bool {
    kind == .ime
}

/// Whether a key event should be offered to Cocoa's text-input system rather
/// than routed straight to Neovim.
nonisolated func shouldOfferToCocoa(mode: TextEntryMode,
                                    compositionActive: Bool,
                                    event: KeyboardEvent) -> Bool {
    // A Meta key is a command, not text, even during a composition, which
    // the caller commits first.
    if event.optionIsMeta { return false }
    if compositionActive { return true }
    if mode == .directNeovim { return false }
    if event.modifierKeys.command || event.modifierKeys.control { return false }

    // Cocoa owns text production in text-entry modes: ordinary layout text,
    // Option transformations, dead keys, IME input, and key repeat. Named
    // editing/navigation keys stay on Neovim's direct path; Space is text.
    return event.named == nil || event.named == .space
}

/// The routing decision after a Cocoa handle-event transaction.
nonisolated enum CocoaEventResult: Sendable, Equatable {
    case consume
    case routeToNeovim
    case commitAndConsume
    case commitAndRouteToNeovim
    case cancelAndConsume
}

/// What Cocoa's synchronous callbacks did during a handle-event transaction.
nonisolated enum CocoaCallbackEffect: Sendable, Equatable {
    case none, text, editingCommand
}

/// The observable results of one `NSTextInputContext.handleEvent` call: its
/// return value, the callback side effect, and whether marked text remains.
nonisolated struct CocoaEventTransaction: Sendable {
    var handleEventReturned = false
    var callbackEffect: CocoaCallbackEffect = .none
    var markedTextRemains = false
}

/// Folds a handle-event transaction into one routing decision.
///
/// An editing-command callback means Cocoa declined text ownership, so Neovim
/// gets the original key. A text callback or a true return consumes it. If Cocoa
/// leaves marked text behind after returning false, Escape/Delete apply
/// composition-kind policy; other keys commit first and then route to Neovim.
nonisolated func resolveCocoaEventTransaction(_ transaction: CocoaEventTransaction,
                                              escape: Bool,
                                              deleteKey: Bool = false) -> CocoaEventResult {
    if transaction.callbackEffect == .editingCommand { return .routeToNeovim }
    if transaction.handleEventReturned { return .consume }
    if transaction.callbackEffect == .text { return .consume }
    if !transaction.markedTextRemains { return .routeToNeovim }
    if deleteKey { return .cancelAndConsume }
    return escape ? .commitAndConsume : .commitAndRouteToNeovim
}

/// The upper bound, in bytes, of committed text sent as `nvim_input`; larger
/// commits are pasted instead.
nonisolated let committedTextInputLimit = 4096

/// How committed text should reach Neovim.
nonisolated enum CommittedTextTransport: Sendable, Equatable {
    case none, input, paste
}

/// One committed-text delivery: the transport and the payload it carries.
nonisolated struct CommittedTextOperation: Sendable, Equatable {
    var transport: CommittedTextTransport = .none
    var utf8 = ""
}

/// Routes committed Cocoa text to `nvim_input` or `nvim_paste`. Multiline text
/// and anything longer than the input limit are pasted (unescaped); everything
/// else is escaped key-notation input.
nonisolated func routeCommittedText(_ text: String) -> CommittedTextOperation {
    if text.isEmpty { return CommittedTextOperation() }
    // Scan scalars, not Characters: a CR+LF is one grapheme, so a Character-wise
    // search for "\n"/"\r" would miss it.
    if text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) {
        return CommittedTextOperation(transport: .paste, utf8: text)
    }

    let escaped = escapeText(text)
    if escaped.utf8.count > committedTextInputLimit {
        return CommittedTextOperation(transport: .paste, utf8: text)
    }
    return CommittedTextOperation(transport: .input, utf8: escaped)
}
