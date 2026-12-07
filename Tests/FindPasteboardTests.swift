//
//  NvmmTests
//  FindPasteboardTests.swift
//
//  Coverage for sharing searches through the find pasteboard: converting
//  between other apps' text and Vim patterns, the exact-pattern type, and the
//  rules for when Neovim's search is shared or replaced. Uses a private named
//  pasteboard so the tests never touch the user's find pasteboard.
//

import XCTest
import AppKit
@testable import Nvmm

/// Collects what the main-actor callbacks are handed.
@MainActor private final class Handed {
    var patterns: [String?] = []
}

final class FindPasteboardTests: XCTestCase {

    /// Text matches literally: very nomagic, backslashes escaped, and each
    /// LF as `\n`. A CR or form feed, which Neovim keeps within a line,
    /// stays. Other apps get the text back as it was.
    func testTextBecomesALiteralPattern() {
        let cases = [
            ("foo", #"\Vfoo"#),
            (#"a\b c.d*/"#, #"\Va\\b c.d*/"#),
            ("one\ntwo\r\nthree", "\\Vone\\ntwo\r\\nthree"),
            ("a\u{0C}b\rc", "\\Va\u{0C}b\rc"),
        ]
        for (text, pattern) in cases {
            XCTAssertEqual(findPattern(forText: text), pattern, text)
        }
        let text = "a\\b/c\nd"
        XCTAssertEqual(findText(forPattern: findPattern(forText: text)), text)
    }

    /// Other apps get a pattern without its word bounds and modifiers, with
    /// escapes written out, and with other regular-expression items kept.
    func testPatternBecomesTextForOtherApps() {
        let cases = [
            (#"\<foo\>"#, "foo"),
            (#"\cFoo\C"#, "Foo"),
            (#"\v(a|b)\m\M"#, "(a|b)"),
            (#"a\/b\\c"#, #"a/b\c"#),
            (#"\\<x"#, #"\<x"#),
            (#"one\ntwo"#, "one\ntwo"),
            (#"\s\+$"#, #"\s\+$"#),
            (#"end\"#, #"end\"#),
        ]
        for (pattern, text) in cases {
            XCTAssertEqual(findText(forPattern: pattern), text, pattern)
        }
    }

    /// Another app's text is taken literally, with CRLF as one line break,
    /// Nvmm's own pattern exactly, and either only once, as is an empty
    /// pasteboard or one Neovim would refuse for holding NUL.
    @MainActor func testPasteboardGivesANewPatternOnce() {
        let pasteboard = NSPasteboard(
            name: NSPasteboard.Name("NvmmFindPasteboardTests.\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        var seen = -1

        pasteboard.clearContents()
        pasteboard.setString("a.b\r\nc", forType: .string)
        XCTAssertEqual(FindPasteboard.pattern(changedSince: &seen,
                                              on: pasteboard), #"\Va.b\nc"#)
        XCTAssertNil(FindPasteboard.pattern(changedSince: &seen,
                                            on: pasteboard))

        let written = FindPasteboard.write(#"\<foo\>"#, to: pasteboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "foo")
        XCTAssertEqual(FindPasteboard.pattern(changedSince: &seen,
                                              on: pasteboard), #"\<foo\>"#)
        XCTAssertEqual(seen, written)

        for text in [nil, "a\0b"] {
            pasteboard.clearContents()
            if let text { pasteboard.setString(text, forType: .string) }
            XCTAssertNil(FindPasteboard.pattern(changedSince: &seen,
                                                on: pasteboard))
            XCTAssertEqual(seen, pasteboard.changeCount)
        }
    }

    /// A search is shared once. Find Next takes the pasteboard's pattern
    /// only while no search was made since the last exchange, and one not
    /// taken lets the next search be shared. It goes forward even after a
    /// backward search, skips mappings of `n`, leaves Visual mode rather
    /// than stretch the selection, leaves a command line opened from Insert
    /// mode rather than type into the buffer, and is refused while Neovim is
    /// blocked, which still lets a search be shared, once. Use Selection for
    /// Find takes the selected text literally and leaves the selection.
    func testNeovimSharesAndTakesSearches() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let lines = ["alpha foo", "bar a.b", "foo bar", "a.b"]
            _ = try await process.request("nvim_buf_set_lines", [
                .int(0), .int(0), .int(-1), .bool(false),
                .array(lines.map(MPValue.string)),
            ])
            let shared = await Handed()
            func share() async {
                await process.shareSearch { shared.patterns.append($0) }
            }
            func find(_ pattern: String, forward: Bool = true,
                      landsAt position: String,
                      line: UInt = #line) async {
                await process.perform(.findNext(
                    pattern: pattern, forward: forward,
                    refused: { XCTFail("find was refused") }))
                let landed = await waitUntilTrue(
                    process, "[line('.'), col('.')] == \(position)")
                XCTAssertTrue(landed, position, line: line)
            }
            func input(_ keys: String, until expr: String) async throws {
                _ = try await process.request("nvim_input", [.string(keys)])
                let done = await waitUntilTrue(process, expr)
                XCTAssertTrue(done, keys)
            }

            await share()
            try await input("/bar<CR>", until: "@/ ==# 'bar'")
            await share()
            await share()
            let sharedOnce = await shared.patterns
            XCTAssertEqual(sharedOnce, ["bar"])

            _ = try await process.request("nvim_command",
                                          [.string("call cursor(1, 1)")])
            await find(#"\Va.b"#, landsAt: "[2, 5]")
            try await input("/foo<CR>", until: "line('.') == 3")
            await find(#"\Vzzz"#, landsAt: "[1, 7]")
            // The pattern last exchanged is searched again, but the
            // pasteboard has moved on since, so it is shared.
            try await input(#"/\Va.b<CR>"#, until: "line('.') == 2")
            await share()
            let sharedAgain = await shared.patterns
            XCTAssertEqual(sharedAgain, ["bar", #"\Va.b"#])
            try await input("?bar<CR>", until: "col('.') == 1")
            await find("", landsAt: "[3, 5]")
            await find("", forward: false, landsAt: "[2, 1]")
            let search = try await process.request(
                "nvim_eval", [.string("@/")])
            XCTAssertEqual(search.result.stringValue, "bar")
            _ = try await process.request("nvim_exec_lua", [.string("""
                for _, key in ipairs({'n', 'N'}) do
                  vim.keymap.set('n', key, function()
                    vim.g.mapped = 1
                    return key
                  end, {expr = true})
                end
                """), .array([])])
            await find("", landsAt: "[3, 5]")
            let mapped = try await process.request(
                "nvim_eval", [.string("get(g:, 'mapped')")])
            XCTAssertEqual(mapped.result, .int(0))
            _ = try await process.request("nvim_command",
                                          [.string("nunmap n | nunmap N")])
            _ = try await process.request("nvim_command",
                                          [.string("call cursor(1, 1)")])
            try await input("i<C-o>:", until: "mode() ==# 'c'")
            await find("", landsAt: "[2, 1]")
            let left = try await process.request(
                "nvim_eval", [.string("[mode(), getline(1)]")])
            XCTAssertEqual(left.result, .array([.string("n"),
                                                .string("alpha foo")]))

            let selected = await Handed()
            await process.useSelectionForFind { selected.patterns.append($0) }
            _ = try await process.request(
                "nvim_command", [.string("nohlsearch | call cursor(4, 1)")])
            try await input("vll", until: "mode() ==# 'v' && col('.') == 3")
            await process.useSelectionForFind { selected.patterns.append($0) }
            let selections = await selected.patterns
            XCTAssertEqual(selections, [nil, #"\Va.b"#])
            let state = try await process.request(
                "nvim_eval", [.string("[@/, v:hlsearch, mode()]")])
            XCTAssertEqual(state.result, .array([
                .string(#"\Va.b"#), .int(1), .string("v"),
            ]))
            await find("", landsAt: "[2, 5]")
            let mode = try await process.request("nvim_eval",
                                                 [.string("mode()")])
            XCTAssertEqual(mode.result.stringValue, "n")
            await share()
            let sharedStill = await shared.patterns
            XCTAssertEqual(sharedStill, ["bar", #"\Va.b"#])

            // A pending count blocks, holding requests such as `nvim_eval`.
            _ = try await process.request("nvim_input", [.string("2")])
            let blocked = await waitFor(process, timeout: .seconds(3)) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)
            let found = await process.findNext(pattern: "", forward: true)
            XCTAssertFalse(found)
            _ = try await process.request(
                "nvim__exec_lua_fast",
                [.string("_G.nvmm.find_base = nil"), .array([])])
            await share()
            await share()
            let sharedBlocked = await shared.patterns
            XCTAssertEqual(sharedBlocked, ["bar", #"\Va.b"#, #"\Va.b"#])
            _ = try await process.request("nvim_input", [.string("<Esc>")])
        }
    }
}
