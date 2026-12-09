//
//  Nvmm
//  ServicesTests.swift
//
//  The Neovim side of macOS Services: the selection's text, text put in
//  its place, and text opened as a document.
//

import os
import XCTest
@testable import Nvmm

final class ServicesTests: XCTestCase {
    private let lines = ["alpha beta", "gamma delta"]

    /// Starts over on `lines` in Normal mode, then types `keys`, waiting for
    /// `mode` so a request that follows sees what the keys did.
    private func select(_ process: NeovimProcess, _ keys: String,
                        mode: String) async throws {
        _ = try await process.request("nvim_input", [.string("<Esc><Esc>")])
        _ = try await process.request("nvim_buf_set_lines", [
            0, 0, -1, true, .array(lines.map { .string($0) })])
        _ = try await process.request("nvim_input", [.string("gg0" + keys)])
        let reached = await waitUntilTrue(process, "mode() ==# \"\(mode)\"")
        XCTAssertTrue(reached, keys)
    }

    private func eval(_ process: NeovimProcess, _ expr: String) async throws
        -> MPValue {
        try await process.request("nvim_eval", [.string(expr)]).result
    }

    /// The text is what a put over the selection replaces, line breaks and
    /// `$` included, and reading it leaves the selection as it was.
    func testSelectedTextFollowsTheSelection() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            for (keys, mode, text) in [
                ("ve", "v", "alpha"),
                ("v$", "v", "alpha beta\n"),
                ("Vj", "V", "alpha beta\ngamma delta\n"),
                ("<C-v>jl", "\\<C-v>", "al\nga"),
                ("<C-v>$j", "\\<C-v>", "alpha beta\ngamma delta"),
                ("gh", "s", "a"),
            ] {
                try await select(process, keys, mode: mode)
                let state = "[mode(), getpos('v'), getpos('.')]"
                let before = try await eval(process, state)
                let selected = await process.selectedText()
                XCTAssertEqual(selected, text, keys)
                let after = try await eval(process, state)
                XCTAssertEqual(after, before, keys)
            }
            try await select(process, "", mode: "n")
            let none = await process.selectedText()
            XCTAssertNil(none)
        }
    }

    /// Reading the selection after a Copy calls no clipboard handler: those
    /// run on the main thread, which waits for the read.
    func testSelectedTextLeavesTheClipboardAlone() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let sets = OSAllocatedUnfairLock(initialState: 0)
            await process.registerRequestHandler("clipboard_set") { _ in
                sets.withLock { $0 += 1 }
                return .result(.null)
            }
            await process.installClipboardProvider()
            try await select(process, "ve\"+ywve", mode: "v")
            XCTAssertEqual(sets.withLock { $0 }, 1)
            let selected = await process.selectedText()
            XCTAssertEqual(selected, "beta")
            XCTAssertEqual(sets.withLock { $0 }, 1)
        }
    }

    /// With the unnamed register on an empty one, reading the selection
    /// leaves it there and register 0 as it was.
    func testSelectedTextKeepsAnEmptyUnnamedRegister() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            try await select(process, "yy\"aywwve", mode: "v")
            _ = try await process.request(
                "nvim_exec2", [.string("call setreg('a', [])"), .map([])])
            let registers = "string([getreginfo('\"'), getreginfo('0')])"
            let before = try await eval(process, registers)
            let selected = await process.selectedText()
            XCTAssertEqual(selected, "beta")
            let after = try await eval(process, registers)
            XCTAssertEqual(after, before)
        }
    }

    /// The text replaces each kind of selection, and no register changes.
    /// With no selection it is pasted at the cursor.
    func testReplacingTheSelectionKeepsRegisters() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            _ = try await process.request("nvim_exec2", [.string("""
                call setreg('a', 'kept') | call setreg('0', 'zero')
                normal! "ayl
                """), .map([])])
            let registers = "string(map(['\"', '0', '-', '1', 'a'], "
                + "'getreginfo(v:val)'))"
            let before = try await eval(process, registers)
            for (keys, mode, text, expected) in [
                ("ve", "v", "NEW", ["NEW beta", "gamma delta"]),
                ("ve", "v", "NEW\n", ["NEW", " beta", "gamma delta"]),
                ("ve<C-g>", "s", "NEW", ["NEW beta", "gamma delta"]),
                ("V", "V", "NEW", ["NEW", "gamma delta"]),
                ("V", "V", "NEW\n", ["NEW", "gamma delta"]),
                ("<C-v>jl", "\\<C-v>", "X\nY", ["Xpha beta", "Ymma delta"]),
                ("<C-v>jl", "\\<C-v>", "X\nY\n", ["Xpha beta", "Ymma delta"]),
                ("v$", "v", "NEW\n", ["NEW", "gamma delta"]),
                ("", "n", "NEW", ["aNEWlpha beta", "gamma delta"]),
            ] {
                try await select(process, keys, mode: mode)
                await process.perform(.replaceSelection(text, refused: {
                    XCTFail("refused \(keys)")
                }))
                let reached = await waitUntilTrue(
                    process, "getline(1, '$') == \(vimList(expected))")
                XCTAssertTrue(reached, keys)
                let after = try await eval(process, registers)
                XCTAssertEqual(after, before, keys)
            }
        }
    }

    /// Replacing ends the selection as a put does, and `.` still repeats
    /// the user's last change, not the replacement.
    func testReplacementEndsTheSelectionAndIsNotRepeated() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            try await select(process, "dwve", mode: "v")
            let selected = await awaitFirst(process.grids) { $0.hasSelection }
            XCTAssertNotNil(selected)
            await process.perform(.replaceSelection("NEW", refused: {
                XCTFail("refused")
            }))
            let cleared = await awaitFirst(process.grids) { !$0.hasSelection }
            XCTAssertNotNil(cleared)
            _ = try await process.request("nvim_input", [.string("j0.")])
            let reached = await waitUntilTrue(
                process, "getline(1, '$') == ['NEW', 'delta']")
            XCTAssertTrue(reached)
        }
    }

    /// A replacement made is not reported refused because an autocommand
    /// it set off failed.
    func testReplacementSurvivesAFailingAutocommand() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            // Room for the errors, so no hit-enter prompt blocks the test.
            _ = try await process.request("nvim_exec2", [.string("""
                set cmdheight=20
                autocmd ModeChanged *:n call NoSuchFunction()
                """), .map([])])
            try await select(process, "ve<C-g>", mode: "s")
            await process.perform(.replaceSelection("NEW", refused: {
                XCTFail("refused")
            }))
            let reached = await waitUntilTrue(
                process, "getline(1) ==# 'NEW beta' && mode() ==# 'n'")
            XCTAssertTrue(reached)
        }
    }

    /// Text sent while Neovim waits for a key is given up on after the
    /// deadline, though it may still arrive.
    func testTextGivesUpAtTheDeadline() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            await process.notify("nvim_command", [.string("call getchar()")])
            let release = Task {
                try? await Task.sleep(for: .seconds(5))
                await process.notify("nvim_input", [.string("x")])
            }
            defer { release.cancel() }
            let start = ContinuousClock.now
            let opened = await process.newDocument(inBuffers: true, text: "one")
            XCTAssertTrue(opened)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(4))
        }
    }

    /// A buffer that refuses the change reports it, with registers restored
    /// and Select mode kept. So does text too long to send.
    func testRefusedReplacementIsReported() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            try await select(process, "ve<C-g>", mode: "s")
            let tooLong = String(
                repeating: "x", count: serviceTextMaximumBytes + 1)
            let refusedLong = expectation(description: "refused long")
            await process.perform(.replaceSelection(tooLong, refused: {
                refusedLong.fulfill()
            }))
            await fulfillment(of: [refusedLong], timeout: 2)
            _ = try await process.request(
                "nvim_exec_lua", [.string("vim.bo.modifiable = false"),
                                  .array([])])
            let unnamed = try await eval(process, "getreginfo('\"')")
            let refused = expectation(description: "refused")
            await process.perform(.replaceSelection("NEW", refused: {
                refused.fulfill()
            }))
            await fulfillment(of: [refused], timeout: 2)
            let after = try await eval(process, "getreginfo('\"')")
            XCTAssertEqual(after, unnamed)
            let mode = try await eval(process, "mode()")
            XCTAssertEqual(mode, .string("s"))
        }
    }

    /// Text fills a pristine window, and after that opens in a new tab.
    /// Text sent back to back all arrives; text too long to send does not.
    func testTextOpensAsADocument() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            var opened = await process.newDocument(
                inBuffers: false, text: "one\r\ntwo\n")
            XCTAssertTrue(opened)
            var reached = await waitUntilTrue(
                process, "getline(1, '$') == ['one', 'two'] && tabpagenr('$') == 1")
            XCTAssertTrue(reached)
            async let three = process.newDocument(inBuffers: false, text: "three")
            async let four = process.newDocument(inBuffers: false, text: "four")
            let both = await [three, four]
            XCTAssertEqual(both, [true, true])
            reached = await waitUntilTrue(process, "tabpagenr('$') == 3")
            XCTAssertTrue(reached)
            opened = await process.newDocument(inBuffers: false, text: String(
                repeating: "x", count: serviceTextMaximumBytes + 1))
            XCTAssertFalse(opened)
        }
    }

    /// An empty buffer that cannot be changed is not filled in place, but
    /// opened anew, which `:enew` does by reusing it with options reset.
    func testTextSkipsAnUnmodifiableEmptyBuffer() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            _ = try await process.request(
                "nvim_exec_lua", [.string("vim.bo.modifiable = false"),
                                  .array([])])
            let opened = await process.newDocument(inBuffers: true, text: "one")
            XCTAssertTrue(opened)
            let reached = await waitUntilTrue(
                process, "getline(1, '$') == ['one'] && &modifiable")
            XCTAssertTrue(reached)
        }
    }

    private func vimList(_ values: [String]) -> String {
        "[" + values.map { "'\($0)'" }.joined(separator: ", ") + "]"
    }
}
