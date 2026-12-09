//
//  Nvmm
//  RPCTypes.swift
//
//  Value types exchanged with the NeovimProcess actor: the outcome of a request,
//  transport failures, an inbound notification, and a spawn/connect error.
//
//  All are Sendable so they can cross from the process actor to any caller, and
//  nonisolated so they are usable off the main actor.
//

import Foundation

/// A user command applied to Neovim.
///
/// Views produce these on the main actor and hand them to the process actor
/// through one ordered channel, so input and result-bearing actions reach
/// Neovim in the order the user produced them. See `NeovimProcess.perform`.
nonisolated enum NvimCommand: Sendable {
    /// A key-notation payload for `nvim_input`.
    case input(String)
    /// A mouse event for `nvim_input_mouse`: button and action names,
    /// Vim-notation modifiers, and the target cell.
    case mouse(button: String, action: String, modifiers: String, row: Int, col: Int)
    /// A grid resize request for `nvim_ui_try_resize`, in cells.
    case resize(width: Int, height: Int)
    /// A focus change for `nvim_ui_set_focus`.
    case focus(Bool)
    /// Text pasted at the cursor via `nvim_paste`. The main-actor callback
    /// reports a paste refused because Neovim is blocked awaiting input,
    /// which would otherwise drop the clipboard with no sign to the user.
    case paste(String, refused: @MainActor @Sendable () -> Void)
    /// A service's text, put in place of the selection, or pasted at the
    /// cursor when there is none. The main-actor callback reports text
    /// refused because Neovim is blocked or the buffer refused the change.
    case replaceSelection(String, refused: @MainActor @Sendable () -> Void)
    /// A mode-aware Copy, Cut, Paste, or Select All. The main-actor callback
    /// reports one refused because Neovim is blocked or its mode takes no
    /// such action.
    case clipboard(ClipboardAction, refused: @MainActor @Sendable () -> Void)
    /// A mode-aware undo-tree operation. The main-actor callback reports
    /// whether Neovim moved through history.
    case undoRedo(
        UndoRedoAction,
        reply: @MainActor @Sendable (UndoRedoOutcome) -> Void)
    /// An error message written to Neovim via `nvim_echo` (`err: true`).
    case errorWriteln(String)
    /// Sets one global Neovim option through `nvim_set_option_value`.
    case setGlobalOption(name: String, value: String)
    /// Publishes the editor view's effective AppKit appearance to Neovim.
    case osAppearance(OSAppearance)
    /// Opens a link's URL with `vim.ui.open`, as `gx` does. The main-actor
    /// callback reports a link left unopened because Neovim is blocked.
    case openLink(String, refused: @MainActor @Sendable () -> Void)
    /// Put the given one-based line at the top of the window, for the
    /// scrollbar. Carries a line rather than a screen offset because that is
    /// what the scrollbar knows: Neovim reports its viewport in buffer lines.
    case scrollToLine(Int)
    /// Find Next or Find Previous, first taking `pattern` from the find
    /// pasteboard unless it is empty. The main-actor callback reports a
    /// search refused because Neovim is blocked or its mode takes no search.
    case findNext(pattern: String, forward: Bool,
                  refused: @MainActor @Sendable () -> Void)
    /// Hands a search pattern new since the last exchange with the find
    /// pasteboard to the main-actor callback, to write there.
    case shareSearch(@MainActor @Sendable (String) -> Void)
    /// Makes the selection the search pattern and hands the pattern, or nil
    /// for no selected text, to the main-actor callback.
    case useSelectionForFind(@MainActor @Sendable (String?) -> Void)
    /// Quit all buffers (`qall`), forcing (`qall!`) when `force` is set.
    /// A non-forced quit with unsaved buffers is refused by Neovim, so the
    /// process stays alive and the window is left open.
    case quit(force: Bool)
}

/// The editor view's effective AppKit appearance, including accessibility
/// contrast. Raw values form the interface exposed to Neovim.
nonisolated enum OSAppearance: Int, Sendable {
    case light = 0
    case dark = 1
    case highContrastLight = 2
    case highContrastDark = 3
}

/// What the window's progress bar should show, published as Neovim reports
/// task progress.
nonisolated struct ProgressUpdate: Sendable, Equatable {
    /// The percentage to show, or nil to hide the bar: no task is running, or
    /// none of the running ones reports a percentage.
    var percent: Int?
    /// True when a task just finished. The bar holds this value briefly before
    /// falling back to whatever is still running, so a task that runs to
    /// completion between two frames is still seen.
    var isCompletion: Bool
}

/// The current buffer identity and edited state reported by Neovim.
nonisolated struct DocumentState: Sendable, Equatable {
    /// The buffer name, or nil when the current buffer is unnamed.
    var path: String?
    var isModified: Bool

    static let empty = DocumentState(path: nil, isModified: false)
}

/// A completed RPC response. `error` is `.null` on success; otherwise it carries
/// Neovim's error value and `result` is meaningless.
nonisolated struct RPCResponse: Sendable, Equatable {
    var error: MPValue
    var result: MPValue

    /// True when Neovim reported an error for the request.
    var isError: Bool { !error.isNull }
}

/// A transport-level failure that ends the RPC connection.
nonisolated enum RPCTransportError: Error, Sendable, Equatable {
    /// The peer closed the connection, or the client disconnected.
    case connectionClosed
    /// A read from the transport failed with the given errno.
    case readFailed(errno: Int32)
    /// A write to the transport failed with the given errno.
    case writeFailed(errno: Int32)
    /// The peer sent a value that violated a decoder resource limit. The stream
    /// cannot be resynchronized after this, so the connection is closed.
    case protocolViolation
}

extension RPCTransportError: CustomStringConvertible {
    var description: String {
        switch self {
        case .connectionClosed: "connection closed"
        case .readFailed(let error): "read failed (errno \(error))"
        case .writeFailed(let error): "write failed (errno \(error))"
        case .protocolViolation: "protocol violation"
        }
    }
}

/// An error thrown by an asynchronous `request`.
nonisolated enum RPCError: Error, Sendable {
    /// The connection failed; the request will never be answered.
    case transport(RPCTransportError)
}

/// The outcome of an asynchronous request bounded by a caller-side deadline.
nonisolated enum RPCRequestResult: Sendable {
    /// Neovim replied; inspect `error` and `result`.
    case response(RPCResponse)
    /// The request deadline elapsed before a response arrived.
    case timedOut
    /// The connection failed before a response arrived.
    case transport(RPCTransportError)
}

/// The result of a bounded request that changes Neovim's state.
///
/// A deadline bounds the wait, never the command: a request Neovim did not
/// answer in time was still sent, and runs whenever Neovim reaches it. So
/// `unknown` never means the command did not happen, and callers must not
/// report it as failure — they resolve it by asking Neovim what its state
/// now is, or say plainly that the outcome is unknown.
nonisolated enum CommandResult: Sendable {
    /// Neovim answered. The response still carries any Ex error it raised.
    case done(RPCResponse)
    /// The command was never sent, because the mode did not allow it. This
    /// is the only case that means "did not run".
    case refused
    /// No answer within the deadline, or the transport failed. The command
    /// may still take effect.
    case unknown
}

/// The outcome of an inbound RPC request handler: a result value returned to
/// the caller, or a message Neovim raises as an error at the `rpcrequest` call.
nonisolated enum RequestOutcome: Sendable {
    case result(MPValue)
    case error(String)
}

/// Answers one inbound RPC request. Runs on the main actor, since handlers
/// touch UI state (e.g. the pasteboard); the process actor sends the outcome
/// back to Neovim in response.
typealias RequestHandler =
    @MainActor @Sendable (_ arguments: [MPValue]) async -> RequestOutcome

/// The maximum UTF-8 payload in one streaming `nvim_paste` request.
nonisolated let nvimPasteChunkBytes = 256 << 10

/// The most UTF-8 text a service sends or receives, well inside what one
/// RPC message may carry either way.
nonisolated let serviceTextMaximumBytes = 2 << 20

/// Splits text at valid UTF-8 boundaries without changing its contents.
///
/// Neovim's streaming paste protocol consumes these chunks sequentially. The
/// empty string remains one chunk so it still represents a real paste request.
///
/// Chunks end between scalars, not Characters: one Character can be larger
/// than any chunk, such as a letter with thousands of combining marks.
/// Neovim joins the chunks' bytes, so a Character split across two chunks
/// is whole again in the buffer.
nonisolated func pasteChunks(_ text: String, maximumBytes: Int) -> [String] {
    // Each chunk must fit the longest scalar, four bytes, to move forward.
    precondition(maximumBytes >= 4)
    if text.utf8.count <= maximumBytes { return [text] }

    var chunks: [String] = []
    var start = text.startIndex
    while start < text.endIndex {
        var end = text.utf8.index(
            start, offsetBy: maximumBytes, limitedBy: text.endIndex)
            ?? text.endIndex
        while String.Index(end, within: text.unicodeScalars) == nil {
            end = text.utf8.index(before: end)
        }
        chunks.append(String(text[start..<end]))
        start = end
    }
    return chunks
}

/// A failure to spawn a child process or connect a socket. `code` is an errno.
nonisolated struct NeovimSpawnError: Error, Sendable {
    /// The errno reported by the failing operation.
    var code: Int32
    /// The operation that failed, such as "pipe", "spawn", or "connect".
    var operation: String
    /// A human-readable description of `code`.
    var message: String { String(cString: strerror(code)) }
}
