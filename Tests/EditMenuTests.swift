//
//  NvmmTests
//  EditMenuTests.swift
//
//  Coverage for the mode-aware Edit menu key sequences.
//

import XCTest
@testable import Nvmm

final class EditMenuTests: XCTestCase {

    /// Normal modes undo directly, Insert and Replace modes run one Normal
    /// command with CTRL-O, interruptible modes cancel with CTRL-C and then
    /// CTRL-\ CTRL-N, in case CTRL-C returned to Insert mode, and modes that
    /// cannot take a command get no input at all.
    func testUndoAndRedoKeysFollowTheMode() {
        let groups: [([NvimMode], String?, String?)] = [
            ([.normal, .normalCtrlIInsert, .normalCtrlIReplace,
              .normalCtrlIVirtualReplace, .normalTerminal],
             "u", "\u{12}"),
            ([.insert, .insertCompletion, .insertCompletionCtrlX,
              .replace, .replaceCompletion, .replaceCompletionCtrlX,
              .replaceVirtual],
             "\u{0f}u", "\u{0f}\u{12}"),
            ([.commandLine,
              .operatorPending, .operatorPendingForcedChar,
              .operatorPendingForcedLine, .operatorPendingForcedBlock,
              .visualChar, .visualLine, .visualBlock,
              .selectChar, .selectLine, .selectBlock],
             "\u{03}\u{1c}\u{0e}u", "\u{03}\u{1c}\u{0e}\u{12}"),
            ([.cancelled, .timedOut, .unknown,
              .exModeVim, .exMode,
              .promptEnter, .promptMore, .promptConfirm,
              .terminal, .shell],
             nil, nil),
        ]
        for (modes, undo, redo) in groups {
            for mode in modes {
                XCTAssertEqual(UndoRedoAction.undo.keys(for: mode), undo,
                               "\(mode)")
                XCTAssertEqual(UndoRedoAction.redo.keys(for: mode), redo,
                               "\(mode)")
            }
        }
    }

    /// Visual and Select mode take different keys, and Copy in Select mode
    /// takes Lua instead. Copy and Cut need a selection; modes that cannot
    /// take a command get no input at all.
    func testClipboardKeysFollowTheMode() {
        let leave = "\u{03}\u{1c}\u{0e}"
        // Mode: Copy, Cut, Paste, Select All.
        let cases: [(NvimMode, String?, String?, String?, String?)] = [
            (.visualChar, "\"+y", "\"+x", "\"+P", leave + "ggVG"),
            (.selectBlock, nil, "\u{0f}\"+x", "\u{0f}\"+P",
             leave + "gggH\u{0f}G"),
            (.normal, nil, nil, "\"+gP", "ggVG"),
            (.normalCtrlIInsert, nil, nil, "\"+gP", "gg\u{0f}VG"),
            (.normalTerminal, nil, nil, "\"+gP", "\u{1c}\u{0e}ggVG"),
            (.insert, nil, nil, "\u{12}\u{0f}+", "\u{0f}gg\u{0f}VG"),
            (.commandLine, nil, nil, "\u{12}+", leave + "ggVG"),
            (.terminal, nil, nil, "\u{1c}\u{0f}\"+gP", nil),
            (.operatorPending, nil, nil, leave + "\"+gP", leave + "ggVG"),
            (.promptEnter, nil, nil, nil, nil),
            (.timedOut, nil, nil, nil, nil),
        ]
        for (mode, copy, cut, paste, selectAll) in cases {
            XCTAssertEqual(ClipboardAction.copy.keys(for: mode), copy,
                           "\(mode)")
            XCTAssertEqual(ClipboardAction.cut.keys(for: mode), cut, "\(mode)")
            XCTAssertEqual(ClipboardAction.paste.keys(for: mode), paste,
                           "\(mode)")
            XCTAssertEqual(ClipboardAction.selectAll.keys(for: mode),
                           selectAll, "\(mode)")
        }
        XCTAssertNotNil(ClipboardAction.copy.lua(for: .selectBlock))
        XCTAssertNil(ClipboardAction.copy.lua(for: .visualChar))
        XCTAssertNil(ClipboardAction.cut.lua(for: .selectBlock))
    }

    /// A moved sequence position is a change; an unmoved one is the end of
    /// the undo history; a missing one means the outcome is unknown.
    func testUndoRedoOutcomeComparesSequencePositions() {
        let cases: [(MPInteger?, MPInteger?, UndoRedoOutcome)] = [
            (MPInteger(2), MPInteger(1), .changed),
            (MPInteger(1), MPInteger(2), .changed),
            (MPInteger(2), MPInteger(2), .boundary),
            (nil, MPInteger(1), .unavailable),
            (MPInteger(1), nil, .unavailable),
        ]
        for (before, after, expected) in cases {
            XCTAssertEqual(undoRedoOutcome(before: before, after: after),
                           expected, "\(String(describing: before)) → "
                               + "\(String(describing: after))")
        }
    }
}
