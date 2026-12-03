//
//  NvmmTests
//  KeyInputTests.swift
//
//  KeyInput coverage: modifier ordering, text escaping, named-key and modified
//  encoding, the Control-symbol special cases, the Command/Control routing path
//  (including Shift folded into a symbol), the Command map for layouts that
//  are not ASCII-capable, Option as Meta, and key-equivalent arbitration.
//  Mostly pure value logic, driven with synthetic `KeyboardEvent`s; the
//  Command-map lookup reads installed keyboard layouts.
//

import Carbon.HIToolbox
import XCTest
@testable import Nvmm

final class KeyInputTests: XCTestCase {

    private func mods(shift: Bool = false, control: Bool = false,
                      option: Bool = false, command: Bool = false) -> KeyModifiers {
        KeyModifiers(shift: shift, control: control, option: option, command: command)
    }

    func testEncoding() {
        XCTAssertEqual(escapeText(""), "")
        XCTAssertEqual(escapeText("abc"), "abc")
        XCTAssertEqual(escapeText("a<b<c"), "a<lt>b<lt>c")

        XCTAssertEqual(encodeNamed(.escape), "<Esc>")
        XCTAssertEqual(encodeNamed(.carriageReturn), "<CR>")
        XCTAssertEqual(encodeNamed(.keypadEnter), "<kEnter>")
        XCTAssertEqual(encodeNamed(.f12), "<F12>")
        // Canonical order is Control, Shift, Option (M), Command (D).
        XCTAssertEqual(
            encodeNamed(.left, mods(shift: true, control: true,
                                    option: true, command: true)),
            "<C-S-M-D-Left>")

        // Without modifiers only escaping applies.
        XCTAssertEqual(encodeModified("<", mods()), "<lt>")
        XCTAssertEqual(encodeModified("c", mods(command: true)), "<D-c>")
        XCTAssertEqual(encodeModified("<", mods(control: true)), "<C-lt>")
    }

    /// Control with a symbol key sends the control character a terminal
    /// would, rather than a `<C-…>` notation Neovim does not recognize.
    func testControlSymbolSpecialCases() {
        var space = KeyboardEvent(modifierKeys: mods(control: true), named: .space)
        space.physical = .other
        let cases: [(String, KeyboardEvent, String)] = [
            ("Control-Space", space, "<Nul>"),
            ("Control-2", KeyboardEvent(modifierKeys: mods(control: true),
                                        physical: .digit2), "<Nul>"),
            ("Control-6", KeyboardEvent(modifierKeys: mods(control: true),
                                        physical: .digit6), "\u{1e}"),
            ("Control-minus", KeyboardEvent(modifierKeys: mods(control: true),
                                            physical: .minus), "<C-_>"),
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(routeKeyEvent(event), expected, label)
        }

        // The layout's character decides when it is ASCII; otherwise the US
        // key in the same spot does.
        func control(_ key: String, _ physical: PhysicalKey) -> KeyboardEvent {
            KeyboardEvent(keyCharacters: key, resolvedKeyCharacters: key,
                          modifierKeys: mods(control: true), physical: physical)
        }
        let layouts: [(String, KeyboardEvent, String)] = [
            ("Dvorak [ on the US minus key", control("[", .minus), "<C-[>"),
            ("Dvorak minus on the US ' key", control("-", .other), "<C-_>"),
            ("AZERTY é on the US 2 key", control("é", .digit2), "<Nul>"),
            ("AZERTY § on the US 6 key", control("§", .digit6), "\u{1e}"),
            ("French-PC minus on the US 6 key", control("-", .digit6), "<C-_>"),
            ("German ß on the US minus key", control("ß", .minus), "<C-_>"),
            ("French ) on the US minus key", control(")", .minus), "<C-)>"),
        ]
        for (label, event, expected) in layouts {
            XCTAssertEqual(routeKeyEvent(event), expected, label)
        }

        // Keypad keys type the same characters but are not special cases.
        for (key, expected) in [("2", "<C-2>"), ("6", "<C-6>"), ("-", "<C-->")] {
            var keypad = control(key, .other)
            keypad.keypad = true
            XCTAssertEqual(routeKeyEvent(keypad), expected, "keypad \(key)")
        }

        // Shift alongside Control disqualifies the special-case handling.
        let shifted = KeyboardEvent(modifierKeys: mods(shift: true, control: true),
                                    physical: .digit6)
        XCTAssertNotEqual(routeKeyEvent(shifted), "\u{1e}")
    }

    /// A chord on a layout that is not ASCII-capable takes its key from the
    /// Command map when that is one printable, non-space ASCII character.
    func testCommandMapKeyAcceptsOnlyPrintableASCII() {
        let cases: [(String, String, String, String)] = [
            ("Russian c key", "c", "с", "c"),
            ("Greek q key, which types ;", "q", ";", "q"),
            ("Greek Shift-W", "W", "΅", "W"),
            ("key typing nothing", "z", "", "z"),
            ("control character", "\u{1b}", "\u{f739}", "\u{f739}"),
            ("space", " ", "x", "x"),
            ("delete", "\u{7f}", "x", "x"),
            ("empty", "", "ф", "ф"),
            ("two scalars", "ab", "ф", "ф"),
            ("non-ASCII", "é", "x", "x"),
        ]
        for (label, mapped, fallback, expected) in cases {
            XCTAssertEqual(commandMapKey(mapped, fallback: fallback),
                           expected, label)
        }

        // The keys then reach Neovim as the US chords would.
        let russian = KeyboardEvent(keyCharacters: "c",
                                    resolvedKeyCharacters: "c",
                                    modifierKeys: mods(control: true))
        XCTAssertEqual(routeKeyEvent(russian), "<C-c>")
        let greek = KeyboardEvent(keyCharacters: "w",
                                  resolvedKeyCharacters: "W",
                                  modifierKeys: mods(shift: true,
                                                     control: true))
        XCTAssertEqual(routeKeyEvent(greek), "<C-S-w>")
    }

    /// Chord keys from a Command map, including layouts whose Command-Shift
    /// table is the same as their Command table.
    func testCommandMapChordKeys() {
        typealias Keys = (key: String, resolved: String)
        let cases: [(String, String, String?, String, String, Keys)] = [
            ("Russian c", "c", nil, "с", "с", ("c", "c")),
            ("Russian Shift-c", "c", "C", "с", "С", ("c", "C")),
            ("Russian Shift-3", "3", "#", "3", "№", ("3", "#")),
            // 2SetHangul's Command-Shift table does not shift: a letter is
            // uppercased, and a symbol keeps the event's own Shift symbol.
            ("2SetHangul Shift-c", "c", "c", "ㅊ", "ㅊ", ("c", "C")),
            ("2SetHangul Shift-6", "6", "6", "6", "^", ("6", "^")),
            ("2SetHangul Shift-[", "[", "[", "[", "{", ("[", "{")),
            // Inuktitut's Shift-1 types 1 again.
            ("Inuktitut Shift-1", "1", "1", "1", "1", ("1", "1")),
            ("Keypad Clear", "\u{1b}", nil, "\u{f739}", "\u{f739}",
             ("\u{f739}", "\u{f739}")),
        ]
        for (label, base, shifted, unmodified, resolved, expected) in cases {
            let keys = commandMapChordKeys(base: base, shifted: shifted,
                                           unmodified: unmodified,
                                           resolved: resolved)
            XCTAssertEqual(keys.key, expected.key, label)
            XCTAssertEqual(keys.resolved, expected.resolved, label)
        }

        // The event's own unmodified key is not built when the map has one.
        func unused() -> String {
            XCTFail("built the unmodified key")
            return ""
        }
        XCTAssertEqual(commandMapChordKeys(base: "c", shifted: nil,
                                           unmodified: unused(),
                                           resolved: "с").key, "c")

        // Shift kept as a modifier, and Shift folded into a symbol.
        let shiftOne = KeyboardEvent(keyCharacters: "1",
                                     resolvedKeyCharacters: "1",
                                     modifierKeys: mods(shift: true,
                                                        control: true))
        XCTAssertEqual(routeKeyEvent(shiftOne), "<C-S-1>")
        let caret = KeyboardEvent(keyCharacters: "6",
                                  resolvedKeyCharacters: "^",
                                  modifierKeys: mods(shift: true,
                                                     control: true))
        XCTAssertEqual(routeKeyEvent(caret), "<C-^>")
    }

    /// Shift is dropped only when it made a symbol with no letter, one the
    /// key does not type without it.
    func testShiftIsEmbodied() {
        let shiftControl = mods(shift: true, control: true)
        let shiftCommand = mods(shift: true, command: true)
        let cases: [(String, String, String, KeyModifiers, Bool, String)] = [
            ("Shift-6 types ^", "6", "^", shiftControl, true, "<C-^>"),
            ("Shift-2 types @", "2", "@", shiftCommand, true, "<D-@>"),
            ("Russian Shift-3", "3", "#", shiftControl, true, "<C-#>"),
            ("Shift-c types C", "c", "C", shiftControl, false, "<C-S-c>"),
            // Shift leaves these as they were, so S- stays.
            ("keypad 2", "2", "2", shiftControl, false, "<C-S-2>"),
            ("keypad *", "*", "*", shiftCommand, false, "<S-D-*>"),
            ("Vietnamese `", "`", "`", shiftControl, false, "<C-S-`>"),
            ("no Shift", "6", "6", mods(command: true), false, "<D-6>"),
        ]
        for (label, key, resolved, modifiers, embodied, expected) in cases {
            let event = KeyboardEvent(keyCharacters: key,
                                      resolvedKeyCharacters: resolved,
                                      modifierKeys: modifiers)
            XCTAssertEqual(shiftIsEmbodied(event), embodied, label)
            XCTAssertEqual(routeKeyEvent(event), expected, label)
        }
    }

    /// Installed layouts, read without switching the input source: which are
    /// ASCII-capable, and what their Command maps give.
    @MainActor
    func testCommandMapReadsTheLayout() throws {
        // A layout this macOS lacks skips its cases only; the rest still run.
        var missing: Set<String> = []
        func layout(_ name: String) -> TISInputSource? {
            let id = "com.apple.keylayout.\(name)"
            let filter =
                [kTISPropertyInputSourceID as String: id] as CFDictionary
            guard let list = TISCreateInputSourceList(filter, true)?
                    .takeRetainedValue() as? [TISInputSource],
                  let source = list.first else {
                missing.insert(name)
                return nil
            }
            return source
        }

        for name in ["Russian", "Greek", "Hebrew", "Devanagari", "2SetHangul"] {
            guard let source = layout(name) else { continue }
            XCTAssertFalse(isASCIICapable(source), name)
        }
        // Latin layouts, including ones whose Command map turns a letter
        // into punctuation (Estonian ü into [), keep their own keys.
        for name in ["US", "French", "German", "Estonian", "Dvorak"] {
            guard let source = layout(name) else { continue }
            XCTAssertTrue(isASCIICapable(source), name)
        }

        let cases: [(String, Int, Bool, String)] = [
            ("Russian", kVK_ANSI_C, false, "c"),
            ("Russian", kVK_ANSI_C, true, "C"),
            ("Russian", kVK_ANSI_3, true, "#"),
            ("Russian", kVK_ANSI_Period, false, "."),
            ("Greek", kVK_ANSI_Q, false, "q"),
            ("Greek", kVK_ANSI_W, true, "W"),
            ("Devanagari", kVK_ANSI_Z, false, "z"),
            ("Russian", kVK_ANSI_KeypadClear, false, "\u{1b}"),
            // Command-Shift gives the unshifted key on these layouts.
            ("2SetHangul", kVK_ANSI_6, true, "6"),
            ("Ukrainian-QWERTY", kVK_ANSI_C, true, "c"),
        ]
        for (name, keyCode, shift, expected) in cases {
            guard let source = layout(name) else { continue }
            XCTAssertEqual(
                commandMapCharacters(UInt16(keyCode), shift: shift,
                                     in: source),
                expected, "\(name) key \(keyCode) shift \(shift)")
        }
        if !missing.isEmpty {
            throw XCTSkip("Not installed: \(missing.sorted())")
        }
    }

    func testRouteKeyEvent() {
        // Option-Space that a layout turned into text routes the text.
        var optionSpaceText = KeyboardEvent(
            characters: "\u{a0}", modifierKeys: mods(option: true), named: .space)
        optionSpaceText.physical = .other

        let cases: [(String, KeyboardEvent, String)] = [
            ("plain text", KeyboardEvent(characters: "a"), "a"),
            ("plain <", KeyboardEvent(characters: "<"), "<lt>"),
            ("named key", KeyboardEvent(modifierKeys: mods(control: true),
                                        named: .left), "<C-Left>"),
            // Keypad Enter's text is ETX, which must not reach Neovim.
            ("keypad Enter", KeyboardEvent(characters: "\u{3}",
                                           named: .keypadEnter), "<kEnter>"),
            ("Shift-keypad Enter",
             KeyboardEvent(characters: "\u{3}",
                           modifierKeys: mods(shift: true),
                           named: .keypadEnter), "<S-kEnter>"),
            ("Option-Space text", optionSpaceText, "\u{a0}"),
            ("Option-Space", KeyboardEvent(characters: " ",
                                           modifierKeys: mods(option: true),
                                           named: .space), "<M-Space>"),
            ("Command key", KeyboardEvent(keyCharacters: "c",
                                          resolvedKeyCharacters: "c",
                                          modifierKeys: mods(command: true)),
             "<D-c>"),
            // Control-Shift-6 produces `^`; Shift is folded into the symbol,
            // so it is dropped and the resolved character is used.
            ("Shift embodied", KeyboardEvent(keyCharacters: "6",
                                             resolvedKeyCharacters: "^",
                                             modifierKeys: mods(shift: true,
                                                                control: true)),
             "<C-^>"),
            ("Command, no characters",
             KeyboardEvent(modifierKeys: mods(command: true)), ""),
            // Keypad Clear has no Neovim name; its function-key character
            // is not text, with or without modifiers.
            ("keypad Clear", KeyboardEvent(characters: "\u{f739}"), ""),
            ("Control-keypad Clear",
             KeyboardEvent(characters: "\u{f739}", keyCharacters: "\u{f739}",
                           resolvedKeyCharacters: "\u{f739}",
                           modifierKeys: mods(control: true)), ""),
            ("Command-keypad Clear",
             KeyboardEvent(characters: "\u{f739}", keyCharacters: "\u{f739}",
                           resolvedKeyCharacters: "\u{f739}",
                           modifierKeys: mods(command: true)), ""),
            ("Shift-Control-keypad Clear",
             KeyboardEvent(characters: "\u{f739}", keyCharacters: "\u{f739}",
                           resolvedKeyCharacters: "\u{f739}",
                           modifierKeys: mods(shift: true, control: true)), ""),
            ("Option-keypad Clear",
             KeyboardEvent(characters: "\u{f739}",
                           resolvedKeyCharacters: "\u{f739}",
                           modifierKeys: mods(option: true)), ""),
            // The Apple logo is private-use too, but it is text.
            ("Apple logo", KeyboardEvent(characters: "\u{f8ff}",
                                         modifierKeys: mods(shift: true,
                                                            option: true)),
             "\u{f8ff}"),
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(routeKeyEvent(event), expected, label)
        }

        // In text-entry modes keypad Enter goes straight to Neovim, as
        // Return does, rather than through Cocoa as text.
        let keypadEnter = KeyboardEvent(characters: "\u{3}", named: .keypadEnter)
        XCTAssertFalse(shouldOfferToCocoa(mode: .insert,
                                          compositionActive: false,
                                          event: keypadEnter))
    }

    func testOptionAsMetaSides() {
        let option = KeyboardEvent(resolvedKeyCharacters: "h",
                                   modifierKeys: mods(option: true))
        var left = option
        left.leftOption = true
        var right = option
        right.rightOption = true
        var bothKeys = left
        bothKeys.rightOption = true

        XCTAssertFalse(optionActsAsMeta(left, .off))
        XCTAssertTrue(optionActsAsMeta(left, .left))
        XCTAssertFalse(optionActsAsMeta(left, .right))
        XCTAssertFalse(optionActsAsMeta(right, .left))
        XCTAssertTrue(optionActsAsMeta(right, .right))
        XCTAssertTrue(optionActsAsMeta(left, .both))
        XCTAssertTrue(optionActsAsMeta(right, .both))
        XCTAssertTrue(optionActsAsMeta(bothKeys, .left))
        XCTAssertTrue(optionActsAsMeta(bothKeys, .right))
        // A press that names no side counts as the left key.
        XCTAssertTrue(optionActsAsMeta(option, .left))
        XCTAssertFalse(optionActsAsMeta(option, .right))
        XCTAssertTrue(optionActsAsMeta(option, .both))

        // The side alone, whatever the key: the Command map is read first
        // for a key that, as the layout types it, Meta cannot name.
        var nothing = left
        nothing.resolvedKeyCharacters = ""
        XCTAssertTrue(optionSideActsAsMeta(nothing, .left))
        XCTAssertFalse(optionActsAsMeta(nothing, .left))
        XCTAssertFalse(optionSideActsAsMeta(nothing, .right))
        XCTAssertFalse(optionSideActsAsMeta(nothing, .off))
    }

    /// Meta chords on a layout that is not ASCII-capable read the Command
    /// map, as Command and Control chords do.
    func testMetaKeyFromTheCommandMap() {
        let cases: [(String, String, String?, String, String)] = [
            ("Russian j", "j", nil, "о", "j"),
            ("Russian Shift-j", "j", "J", "О", "J"),
            // Two scalars, a letter and a combining dot, as typed.
            ("Hebrew Shift-a", "a", "A", "\u{5e9}\u{5c1}", "A"),
            // Types nothing without the map.
            ("Devanagari z", "z", nil, "", "z"),
            // The Command-Shift table does not shift here.
            ("2SetHangul Shift-6", "6", "6", "^", "^"),
            ("no ASCII key in the map", "\u{1b}", nil, "ф", "ф"),
        ]
        let option = mods(option: true)
        let shiftOption = mods(shift: true, option: true)
        for (label, base, shifted, resolved, expected) in cases {
            let key = commandMapResolvedKey(base: base, shifted: shifted,
                                            resolved: resolved)
            XCTAssertEqual(key, expected, label)
            var event = KeyboardEvent(
                resolvedKeyCharacters: key,
                modifierKeys: shifted == nil ? option : shiftOption)
            event.optionIsMeta = optionActsAsMeta(event, .both)
            XCTAssertEqual(routeKeyEvent(event), "<M-\(expected)>", label)
        }
    }

    func testOptionAsMetaKeys() {
        func event(_ resolved: String, _ modifiers: KeyModifiers,
                   named: NamedKey? = nil) -> KeyboardEvent {
            KeyboardEvent(resolvedKeyCharacters: resolved,
                          modifierKeys: modifiers, named: named)
        }
        let option = mods(option: true)
        let cases: [(String, KeyboardEvent, Bool)] = [
            ("letter", event("h", option), true),
            ("shifted", event("H", mods(shift: true, option: true)), true),
            ("symbol", event(">", option), true),
            ("non-ASCII", event("é", option), true),
            ("Space", event(" ", option, named: .space), true),
            ("no Option", event("h", mods()), false),
            // Command and Control chords already carry M- unchanged.
            ("Command", event("h", mods(option: true, command: true)), false),
            ("Control", event("h", mods(control: true, option: true)), false),
            ("other named key", event("", option, named: .left), false),
            ("keypad Enter", event("\u{3}", option, named: .keypadEnter),
             false),
            ("no key", event("", option), false),
            ("two characters", event("ab", option), false),
            // Neovim would keep only the `e` of a decomposed `é`.
            ("combining mark", event("e\u{301}", option), false),
            ("control character", event("\u{3}", option), false),
            ("function-key character", event("\u{f739}", option), false),
            ("whitespace", event("\u{a0}", option), false),
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(optionActsAsMeta(event, .both), expected, label)
        }
    }

    func testOptionAsMetaRouting() {
        func meta(_ characters: String, _ resolved: String,
                  _ modifiers: KeyModifiers,
                  named: NamedKey? = nil) -> KeyboardEvent {
            KeyboardEvent(characters: characters,
                          resolvedKeyCharacters: resolved,
                          modifierKeys: modifiers, named: named,
                          optionIsMeta: true)
        }
        let option = mods(option: true)
        let shiftOption = mods(shift: true, option: true)
        let cases: [(String, KeyboardEvent, String)] = [
            ("letter", meta("\u{2d9}", "h", option), "<M-h>"),
            // Shift is in the character. Neovim reads <M-S-h> as <M-H> too.
            ("shifted letter", meta("\u{d3}", "H", shiftOption), "<M-H>"),
            ("shifted digit", meta("\u{2044}", "!", shiftOption), "<M-!>"),
            ("less-than", meta("\u{af}", "<", shiftOption), "<M-lt>"),
            // A dead key produces no text but still has a key.
            ("dead key", meta("", "e", option), "<M-e>"),
            ("Space", meta("\u{a0}", " ", option, named: .space),
             "<M-Space>"),
            ("greater-than", meta("\u{2d8}", ">", shiftOption), "<M->>"),
        ]
        for (label, event, expected) in cases {
            XCTAssertEqual(routeKeyEvent(event), expected, label)
        }

        // Meta keys skip Cocoa so no Option text or dead key is composed,
        // even during a composition, which GridView commits first.
        let event = meta("\u{2d9}", "h", option)
        XCTAssertFalse(shouldOfferToCocoa(mode: .insert,
                                          compositionActive: false,
                                          event: event))
        XCTAssertFalse(shouldOfferToCocoa(mode: .insert,
                                          compositionActive: true,
                                          event: event))
        var text = event
        text.optionIsMeta = false
        XCTAssertTrue(shouldOfferToCocoa(mode: .insert,
                                         compositionActive: false,
                                         event: text))
    }

    func testKeyEquivalentArbitration() {
        let command = KeyboardEvent(modifierKeys: mods(command: true))
        let commandPeriodKey = KeyboardEvent(modifierKeys: mods(command: true),
                                             physical: .period)
        // The String is the event's own charactersIgnoringModifiers.
        let cases: [(String, Bool, Bool, String, KeyboardEvent,
                     KeyEquivalentAction)] = [
            ("key up", false, false, "", command, .unhandled),
            ("menu equivalent", true, true, "", command, .deferToAppKit),
            // Control-Command-Space opens the Character Viewer.
            ("Character Viewer", true, false, "",
             KeyboardEvent(modifierKeys: mods(control: true, command: true),
                           named: .space), .deferToAppKit),
            ("Control-Tab", true, false, "",
             KeyboardEvent(modifierKeys: mods(control: true), named: .tab),
             .forwardToKeyDown),
            ("modified Space", true, false, "",
             KeyboardEvent(modifierKeys: mods(option: true), named: .space),
             .forwardToKeyDown),
            ("Command-period", true, false, "", commandPeriodKey,
             .forwardToKeyDown),
            // Command-period goes by the character AppKit tests.
            ("Dvorak v on the US period key", true, false, "v",
             commandPeriodKey, .unhandled),
            ("Dvorak period key", true, false, ".", command, .forwardToKeyDown),
            ("non-ASCII on the US period key", true, false, "ю",
             commandPeriodKey, .forwardToKeyDown),
            ("Command-Shift-period types >", true, false, ">",
             KeyboardEvent(modifierKeys: mods(shift: true, command: true),
                           physical: .period),
             .unhandled),
            // A Command map does not decide it: the Russian - PC key in the
            // US / spot types `.`, which AppKit tests, though its map gives /.
            ("Russian - PC period on the US slash key", true, false, ".",
             KeyboardEvent(keyCharacters: "/", resolvedKeyCharacters: "/",
                           modifierKeys: mods(command: true)),
             .forwardToKeyDown),
            ("a period from the Command map alone", true, false, "б",
             KeyboardEvent(keyCharacters: ".", resolvedKeyCharacters: ".",
                           modifierKeys: mods(command: true)),
             .unhandled),
            ("plain key", true, false, "a", KeyboardEvent(characters: "a"),
             .unhandled),
        ]
        for (label, isKeyDown, hasMenuEquivalent, keyEquivalent, event,
             expected) in cases {
            XCTAssertEqual(
                arbitrateKeyEquivalent(isKeyDown: isKeyDown,
                                       hasEnabledMenuEquivalent: hasMenuEquivalent,
                                       keyEquivalentCharacters: keyEquivalent,
                                       event: event),
                expected, label)
        }
    }
}
