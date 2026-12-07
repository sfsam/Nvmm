//
//  Nvmm
//  EditMenuKeys.swift
//
//  Mode-aware Neovim key sequences for the Edit menu's actions.
//
//  Each sequence is picked from the mode `nvim_get_mode` reports when the
//  action runs. The mode from `mode_change` will not do: it is named after
//  the cursor shape, which is the same in Visual and Select mode.
//

import Foundation

private nonisolated let controlC = "\u{03}"
private nonisolated let controlBackslashControlN = "\u{1c}\u{0e}"
private nonisolated let controlBackslashControlO = "\u{1c}\u{0f}"
private nonisolated let controlO = "\u{0f}"
private nonisolated let controlR = "\u{12}"

/// An Edit menu operation on the selection or the `+` register. The
/// register keeps its Vim register type through a copy and a paste.
nonisolated enum ClipboardAction: Sendable {
    case copy
    case cut
    /// Paste of what Copy or Cut put on the pasteboard, with its type.
    case paste
    case selectAll

    /// The raw keys that perform the action in `mode`, or nil when it is
    /// unavailable there or takes Lua instead.
    func keys(for mode: NvimMode) -> String? {
        switch self {
        case .copy: copyKeys(for: mode)
        case .cut: cutKeys(for: mode)
        case .paste: pasteKeys(for: mode)
        case .selectAll: selectAllKeys(for: mode)
        }
    }

    /// Lua that performs the action in `mode`, where keys alone cannot.
    func lua(for mode: NvimMode) -> String? {
        switch (self, mode) {
        case (.copy, .selectChar), (.copy, .selectLine), (.copy, .selectBlock):
            selectModeCopyLua
        default: nil
        }
    }
}

private nonisolated func copyKeys(for mode: NvimMode) -> String? {
    switch mode {
    case .visualChar, .visualLine, .visualBlock: "\"+y"
    default: nil
    }
}

/// Copy in Select mode. CTRL-O runs one Visual-mode command, and the yank
/// ends the selection, back in the mode the selection was started from. It
/// is made again from there: from Normal mode, or with CTRL-O from Insert or
/// Replace mode, so it still returns there when it ends. From another mode,
/// such as Terminal mode, nothing more is typed.
///
/// `<Cmd>` reads that mode once the yank has run, where a request sent after
/// the keys could run before them. Its keys go ahead of any already waiting,
/// which would otherwise run before the selection is made again.
private nonisolated let selectModeCopyLua = #"""
    _G.nvmm = _G.nvmm or {}
    function _G.nvmm.select_again()
      local mode = vim.fn.mode()
      local keys = mode == 'n' and 'gv\7'
        or (mode == 'i' or mode == 'R') and '\15gv\7'
      if keys then vim.api.nvim_feedkeys(keys, 'ni', false) end
    end
    vim.api.nvim_feedkeys(
      vim.keycode('<C-o>"+y<Cmd>lua _G.nvmm.select_again()<CR>'), 'n', false)
    """#

private nonisolated func cutKeys(for mode: NvimMode) -> String? {
    switch mode {
    case .visualChar, .visualLine, .visualBlock: "\"+x"
    case .selectChar, .selectLine, .selectBlock: controlO + "\"+x"
    default: nil
    }
}

/// Terminal mode runs one Normal command with CTRL-\ CTRL-O. A put in a
/// terminal buffer sends the text to the job.
private nonisolated func pasteKeys(for mode: NvimMode) -> String? {
    switch mode {
    case .visualChar, .visualLine, .visualBlock: "\"+P"
    case .selectChar, .selectLine, .selectBlock: controlO + "\"+P"
    case .insert, .insertCompletion, .insertCompletionCtrlX,
         .replace, .replaceCompletion, .replaceCompletionCtrlX,
         .replaceVirtual:
        controlR + controlO + "+"
    case .commandLine, .exModeVim, .exMode: controlR + "+"
    case .terminal: controlBackslashControlO + "\"+gP"
    default: normalCommandPrefix(for: mode).map { $0 + "\"+gP" }
    }
}

/// Select All takes two Normal commands. Insert and Replace modes run each
/// with CTRL-O, and a Normal command begun with CTRL-O has room for only
/// the first. A Normal command from Terminal mode leaves for Normal mode
/// with CTRL-\ CTRL-N, which does nothing in a terminal's Normal mode.
private nonisolated func selectAllKeys(for mode: NvimMode) -> String? {
    switch mode {
    case .insert, .insertCompletion, .insertCompletionCtrlX,
         .replace, .replaceCompletion, .replaceCompletionCtrlX,
         .replaceVirtual:
        controlO + "gg" + controlO + "VG"
    case .normalCtrlIInsert, .normalCtrlIReplace, .normalCtrlIVirtualReplace:
        "gg" + controlO + "VG"
    case .normalTerminal: controlBackslashControlN + "ggVG"
    case .selectChar, .selectLine, .selectBlock:
        normalCommandPrefix(for: mode).map { $0 + "gggH" + controlO + "G" }
    default: normalCommandPrefix(for: mode).map { $0 + "ggVG" }
    }
}

/// An Edit menu operation on Neovim's undo tree.
nonisolated enum UndoRedoAction: Sendable {
    case undo
    case redo

    /// The raw keys that perform the action in `mode`, or nil when it is
    /// unavailable there.
    func keys(for mode: NvimMode) -> String? {
        let key = self == .undo ? "u" : controlR
        return normalCommandPrefix(for: mode).map { $0 + key }
    }
}

/// What happened when Neovim attempted an Undo or Redo operation.
nonisolated enum UndoRedoOutcome: Sendable, Equatable {
    case changed
    case boundary
    case unavailable
}

/// Classifies the undo-tree positions surrounding one operation.
nonisolated func undoRedoOutcome(before: MPInteger?, after: MPInteger?
) -> UndoRedoOutcome {
    guard let before, let after else { return .unavailable }
    return before == after ? .boundary : .changed
}

/// The raw keys that let one Normal-mode command run from `mode`, or nil when
/// it cannot take one. Insert and Replace modes run it with CTRL-O and stay;
/// interruptible modes, Visual and Select among them, are left with CTRL-C.
/// One entered with CTRL-O from Insert mode returns there on CTRL-C, so
/// CTRL-\ CTRL-N follows, which goes on to Normal mode or, already there,
/// does nothing.
nonisolated func normalCommandPrefix(for mode: NvimMode) -> String? {
    switch mode {
    case .normal, .normalCtrlIInsert, .normalCtrlIReplace,
         .normalCtrlIVirtualReplace, .normalTerminal:
        ""

    case .insert, .insertCompletion, .insertCompletionCtrlX,
         .replace, .replaceCompletion, .replaceCompletionCtrlX,
         .replaceVirtual:
        controlO

    case .commandLine, .operatorPending, .operatorPendingForcedChar,
         .operatorPendingForcedLine, .operatorPendingForcedBlock,
         .visualChar, .visualLine, .visualBlock,
         .selectChar, .selectLine, .selectBlock:
        controlC + controlBackslashControlN

    default:
        nil
    }
}
