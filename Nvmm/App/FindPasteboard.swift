//
//  Nvmm
//  FindPasteboard.swift
//
//  Shares Neovim's last search pattern with other apps through the system
//  find pasteboard, the one Find Next and Use Selection for Find use.
//
//  Neovim has no event for a new search, so a window shares its pattern when
//  it stops being key, and only if the pattern changed since the window last
//  exchanged one with the pasteboard; leaving Nvmm after no search keeps a
//  newer search made in another app. Likewise, Find Next takes the
//  pasteboard's pattern only if the pasteboard changed and no search was made
//  in Neovim since that exchange, so a fresh search is not replaced by an
//  older one from elsewhere.
//

import AppKit

@MainActor enum FindPasteboard {
    // Shared with MacVim, which keeps the exact Vim pattern under this type,
    // so a pattern keeps its Vim-only parts between the two apps, as between
    // Nvmm windows. Do not change.
    private static let vimType = NSPasteboard.PasteboardType("VimFindPboardType")

    /// The pattern on `pasteboard` if it changed since `changeCount`, which is
    /// brought up to date: the exact pattern when it has one, otherwise its
    /// text matched literally. Nil when it is unchanged or holds neither.
    static func pattern(changedSince changeCount: inout Int,
                        on pasteboard: NSPasteboard = NSPasteboard(name: .find)
    ) -> String? {
        guard pasteboard.changeCount != changeCount else { return nil }
        changeCount = pasteboard.changeCount
        var pattern = pasteboard.string(forType: vimType)
        if pattern == nil, let text = pasteboard.string(forType: .string),
           !text.isEmpty {
            // Other apps may end lines with CRLF, where a line holds no CR.
            pattern = findPattern(forText: text.replacing("\r\n", with: "\n"))
        }
        // Neovim refuses a pattern holding NUL (E976), which would leave
        // Find Next doing nothing at all.
        guard let pattern, !pattern.isEmpty,
              !pattern.contains("\0") else { return nil }
        return pattern
    }

    /// Puts `pattern` on `pasteboard` and returns its new change count.
    static func write(_ pattern: String,
                      to pasteboard: NSPasteboard = NSPasteboard(name: .find)
    ) -> Int {
        pasteboard.declareTypes([vimType, .string], owner: nil)
        pasteboard.setString(pattern, forType: vimType)
        pasteboard.setString(findText(forPattern: pattern), forType: .string)
        return pasteboard.changeCount
    }
}

/// A pattern matching `text` literally. It is very nomagic (`\V`), where only
/// a backslash is special, and each LF becomes `\n`, since a line break
/// character in a pattern matches nothing. Neovim keeps any other character,
/// CR and form feed among them, within a line, so those stay. The UTF-16
/// replacement finds the LF of a CRLF, which a Character match would not.
nonisolated func findPattern(forText text: String) -> String {
    "\\V" + text.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\n", with: "\\n")
}

/// The text other apps search for, from a Vim pattern. Word bounds and the
/// case and magic modifiers are dropped, as other apps have no use for them,
/// and escaped backslashes, slashes, and line breaks are written out. Any
/// other regular-expression item is left as it is.
nonisolated func findText(forPattern pattern: String) -> String {
    var text = ""
    var escaped = false
    for character in pattern {
        guard escaped else {
            if character == "\\" { escaped = true } else { text.append(character) }
            continue
        }
        escaped = false
        switch character {
        case "<", ">", "c", "C", "v", "m", "M", "V": break
        case "n": text.append("\n")
        case "\\", "/": text.append(character)
        default: text += "\\\(character)"
        }
    }
    if escaped { text.append("\\") }
    return text
}

// MARK: - Neovim side

extension NeovimProcess {
    /// Lua helpers for the find pasteboard. `find_base` is the last search
    /// pattern as of the last exchange with the pasteboard. Startup reads the
    /// last pattern from the shada file before VimEnter, so that one counts as
    /// exchanged rather than as a new search.
    static let findHelpersLua = #"""
        _G.nvmm = _G.nvmm or {}

        local function mark_base()
          _G.nvmm.find_base = vim.fn.getreg('/')
        end
        if vim.v.vim_did_enter == 1 then
          mark_base()
        else
          vim.api.nvim_create_autocmd('VimEnter', {once = true,
                                                   callback = mark_base})
        end

        function _G.nvmm.find_changed()
          local pattern = vim.fn.getreg('/')
          if pattern ~= '' and pattern ~= _G.nvmm.find_base then
            return pattern
          end
        end

        -- Takes `pattern` from the pasteboard unless a search was made since
        -- the last exchange, then searches with `n` or `N` after `keys`, so
        -- that the search goes forward or backward whichever way the last
        -- one went. A pattern not taken leaves no exchange to compare with,
        -- so the next share sends whatever the last search is then. `n` and
        -- `N` skip the user's mappings: after CTRL-O only one command runs,
        -- so the rest of a mapping such as `nzz` would be typed as text.
        function _G.nvmm.find_next(pattern, forward, keys)
          if pattern ~= '' then
            if vim.fn.getreg('/') == _G.nvmm.find_base then
              vim.fn.setreg('/', pattern)
              _G.nvmm.find_base = pattern
            else
              _G.nvmm.find_base = nil
            end
          end
          local same = (vim.v.searchforward == 1) == forward
          vim.api.nvim_feedkeys(keys .. (same and 'n' or 'N'), 'n', false)
        end

        -- The text of the Visual or Select selection. getregion takes only
        -- the Visual names for the selection types.
        function _G.nvmm.find_selection()
          local mode = vim.fn.mode()
          if not mode:find('^[vVsS\22\19]$') then return nil end
          local lines = vim.fn.getregion(
            vim.fn.getpos('v'), vim.fn.getpos('.'),
            {type = vim.fn.tr(mode, 'sS\19', 'vV\22')})
          return table.concat(lines, '\n')
        end

        -- Setting the pattern alone does not undo :nohlsearch.
        function _G.nvmm.find_set(pattern)
          vim.fn.setreg('/', pattern)
          _G.nvmm.find_base = pattern
          vim.v.hlsearch = 1
        end
        """#

    /// Runs Find Next (`forward`) or Find Previous, first taking `pattern`
    /// from the find pasteboard unless it is empty. False when Neovim is
    /// blocked or in a mode that takes no Normal command. Visual and Select
    /// are left first, as `n` there would stretch the selection to the match.
    func findNext(pattern: String, forward: Bool) async -> Bool {
        guard await !staysBlockedAwaitingInput(),
              await dismissAnsweringHitEnterPrompt(),
              let keys = normalCommandPrefix(for: await mode())
        else { return false }
        notify("nvim_exec_lua",
               [.string("_G.nvmm.find_next(...)"),
                .array([.string(pattern), .bool(forward), .string(keys)])])
        return true
    }

    /// Hands the last search pattern to `share` if it changed since the last
    /// exchange with the find pasteboard. A pattern counts as exchanged only
    /// after `share` has it, so one that Neovim, not yet started or busy, did
    /// not report in time is shared on a later try.
    ///
    /// The read is a fast request, answered even while Neovim is blocked
    /// awaiting input, where an ordinary one would wait out its timeout and
    /// hold up the commands behind it.
    func shareSearch(_ share: @MainActor @Sendable (String) -> Void) async {
        guard !startupUnanswered,
              case .response(let response) = await queryBounded(
                "nvim__exec_lua_fast",
                [.string("return _G.nvmm.find_changed()"), .array([])],
                timeout: .milliseconds(250)),
              let pattern = response.result.stringValue else { return }
        await share(pattern)
        // Fast too, so a share while still blocked does not send it again.
        notify("nvim__exec_lua_fast", [.string("_G.nvmm.find_base = ..."),
                                       .array([.string(pattern)])])
    }

    /// Makes the selection's text, matched literally, the last search pattern
    /// and hands the pattern to `share`, or nil when there is no selected
    /// text. The selection and the registers are left as they are.
    func useSelectionForFind(
        _ share: @MainActor @Sendable (String?) -> Void) async {
        // A mapping pause would hold the request until it times out.
        guard await !staysBlockedAwaitingInput(),
              case .response(let response) = await queryBounded(
                "nvim_exec_lua",
                [.string("return _G.nvmm.find_selection()"), .array([])],
                timeout: .milliseconds(250)),
              let text = response.result.stringValue, !text.isEmpty else {
            await share(nil)
            return
        }
        let pattern = findPattern(forText: text)
        notify("nvim_exec_lua", [.string("_G.nvmm.find_set(...)"),
                                 .array([.string(pattern)])])
        await share(pattern)
    }
}
