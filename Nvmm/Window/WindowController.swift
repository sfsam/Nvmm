//
//  Nvmm
//  WindowController.swift
//
//  Owns a grid view and the Neovim process that drives it.
//
//  The window uses a full-size content view; the grid view is a subview inset
//  by a margin on the leading and trailing edges (the trailing inset grows to
//  hold the vertical scrollbar when it is shown) and pinned to the content
//  view's safe area at the top and its bottom edge, via Auto Layout. On start
//  the controller sizes the window to a starting grid, spawns an embedded
//  Neovim, and attaches a UI. It then streams flushed grid snapshots into the
//  view and forwards user input — keys, mouse, and window resize — to Neovim
//  through one ordered command channel. The window is authoritative for size:
//  a resize resizes the Neovim grid to fill it, and when a live resize ends
//  the window snaps to the exact grid size so no partial cell is left over.
//  Focus mirrors into `nvim_ui_set_focus` and the view's active state.
//

import Cocoa
import CoreText
import os

/// Whether a window reached its Neovim transport or failed before it could.
///
/// The CLI acknowledges a new-window request at this boundary: the child
/// exists and owns its RPC pipes, but Nvmm does not wait for configuration,
/// UI attachment, or the first rendered grid.
nonisolated enum WindowStartupOutcome: Sendable, Equatable {
    case started
    case failed(String)
}

private struct ConnectFallback {
    let address: String
    let owned: Bool
    let launched: Bool
    let documentPathsAreLocal: Bool
}

/// Describes only child exits that should be surfaced to the user.
nonisolated func abnormalNeovimExitDescription(
    _ termination: Spawn.Termination?
) -> String? {
    switch termination {
    case .exited(status: 0), nil:
        return nil
    case .exited(let status):
        return String(localized: "Neovim exited with status \(status).")
    case .signaled(let signal):
        return String(localized:
            "Neovim was terminated by signal \(signal).")
    case .waitFailed(let error):
        return String(localized:
            "Nvmm could not determine how Neovim exited (errno \(error)).")
    }
}

/// What to tell the user about a login shell that ended before it started
/// Neovim: how it ended, then the last lines it wrote to standard error.
nonisolated func loginShellFailureDescription(
    _ failure: LaunchFailure
) -> String {
    let path = failure.path
    var text = switch failure.termination {
    case .exited(let status):
        String(localized:
            "Your login shell, \(path), exited with status \(status) before it started Neovim. Check your login profile.")
    case .signaled(let signal):
        String(localized:
            "Your login shell, \(path), was terminated by signal \(signal) before it started Neovim. Check your login profile.")
    case .waitFailed:
        String(localized:
            "Your login shell, \(path), ended before it started Neovim. Check your login profile.")
    }
    if !failure.standardError.isEmpty {
        let lines = failure.standardError
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(5)
        text += "\n\n" + lines.joined(separator: "\n")
    }
    return text
}

private nonisolated func localizedTransportErrorDescription(
    _ error: RPCTransportError
) -> String {
    switch error {
    case .connectionClosed:
        return String(localized: "connection closed")
    case .readFailed(let code):
        return String(localized: "read failed (errno \(code))")
    case .writeFailed(let code):
        return String(localized: "write failed (errno \(code))")
    case .protocolViolation:
        return String(localized: "protocol violation")
    }
}

/// Describes a terminal transport event that needs a user-facing explanation.
nonisolated func transportDisconnectDescription(
    _ error: RPCTransportError?,
    ownsServer: Bool,
    expected: Bool
) -> String? {
    guard !expected, let error else { return nil }
    if ownsServer {
        switch error {
        case .connectionClosed:
            return nil
        case .readFailed, .writeFailed:
            let reason = localizedTransportErrorDescription(error)
            return String(localized:
                "Communication with Neovim failed: \(reason). The embedded session ended. Unsaved changes may be recoverable from a swap file.")
        case .protocolViolation:
            return String(localized:
                "Nvmm closed the connection because RPC traffic could not be processed safely. The embedded session ended. Unsaved changes may be recoverable from a swap file.")
        }
    }

    switch error {
    case .connectionClosed:
        return String(localized:
            "The connection to the remote Neovim server closed. The server may still be running.")
    case .readFailed, .writeFailed, .protocolViolation:
        let reason = localizedTransportErrorDescription(error)
        return String(localized:
            "Communication with the remote Neovim server failed: \(reason). The server may still be running.")
    }
}

/// Preserves local session state across a restart, but not a connection to an
/// arbitrary external server.
nonisolated func preservedAcrossHandoff(
    _ current: Bool, kind: UIHandoff.Kind
) -> Bool {
    current && kind == .restart
}

func editorAppearanceName(
    mode: Settings.AppearanceMode,
    neovimBackgroundOption: NeovimBackgroundOption?
) -> NSAppearance.Name? {
    switch mode {
    case .system: nil
    case .light: .aqua
    case .dark: .darkAqua
    case .neovimBackground:
        switch neovimBackgroundOption {
        case .light: .aqua
        case .dark: .darkAqua
        case nil: nil
        }
    }
}

func osAppearance(
    _ appearance: NSAppearance, increasedContrast: Bool
) -> OSAppearance {
    let dark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    return switch (dark, increasedContrast) {
    case (false, false): .light
    case (true, false): .dark
    case (false, true): .highContrastLight
    case (true, true): .highContrastDark
    }
}

/// Which of the displays, given by frame, holds a window frame's top-left
/// corner: the point placement sets and `resizeWindow` keeps fixed. Nil when
/// no display holds it.
nonisolated func displayHoldingTopLeft(of frame: NSRect,
                                       in displays: [NSRect]) -> Int? {
    // A rect leaves out its top edge, so test just below the corner.
    let corner = NSPoint(x: frame.minX, y: frame.maxY - 1)
    return displays.firstIndex { $0.contains(corner) }
}

final class WindowController: NSWindowController, NSWindowDelegate,
                              NSFontChanging, QuitSession {
    // MARK: - State

    private let gridView = GridView(frame: .zero)
    private let scrollerController = ScrollerController()
    private var scroller: NSScroller { scrollerController.view }
    private let progressIndicator = ProgressIndicator(frame: .zero)
    private var renderManager: RenderContextManager!
    // The Neovim this window drives. Readable by the File menu actions, which
    // live in an extension; nil before `start()` and after the window closes.
    private(set) var process: NeovimProcess?

    // The app-wide window registry; held weakly to avoid a retain cycle (the
    // coordinator holds its windows strongly). Used to deregister on close.
    private weak var coordinator: TerminationCoordinator?

    // Quit state for `QuitSession`. `hasExited` becomes true once Neovim has
    // disconnected and the window has closed.
    private(set) var hasExited = false
    private(set) var expectsDisconnect = false

    private var renderTask: Task<Void, Never>?
    private var inputTask: Task<Void, Never>?
    private var documentStateTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var backgroundOptionTask: Task<Void, Never>?
    private var recentFileTask: Task<Void, Never>?
    private var bellTask: Task<Void, Never>?
    private var settingsTask: Task<Void, Never>?
    private var accessibilityDisplayTask: Task<Void, Never>?
    private var frameSaveTask: Task<Void, Never>?

    private var appliedFontThickness = Settings.fontThickness

    /// The find pasteboard's change count when this window last read or wrote
    /// it, so Find Next takes from it only a pattern that is new since.
    private var findPasteboardChangeCount = -1

    /// The document URL for the current buffer, resolved once per state
    /// change so the proxy-icon setting can be reapplied without hitting
    /// the filesystem again.
    private var documentURL: URL?

    /// True only when Nvmm can guarantee Neovim shares its filesystem.
    private var documentPathsAreLocal = true

    // The ordered channel from main-actor input handlers to the process actor.
    private let commands: AsyncStream<NvimCommand>
    private let commandsContinuation: AsyncStream<NvimCommand>.Continuation

    // True once UI setup finishes. An earlier visible startup prompt separately
    // permits resize forwarding because its redraw proves the UI is attached.
    private var isReady = false
    /// Text services sent before this window could take it, each opened as
    /// a document once the window is ready.
    var pendingDocumentTexts: [String] = []

    /// Whether this window's Neovim is still starting, so it can take
    /// documents once it is ready.
    var isStarting: Bool { !hasExited && !isReady }
    private var startupInputVisible = false
    private var startupResizePending = false
    private var appearancePublishingReady = false
    private var lastGridSize = GridSize(width: 0, height: 0)

    // The window is shown only once the first grid is ready, so its first paint
    // is the Neovim intro rather than a blank frame. `shouldCenter` is set when
    // there is no last-used geometry to place the window at.
    private var hasShownWindow = false
    private var shouldCenter = false

    /// True while the window is on its way but not yet on screen. The app can
    /// hold no visible window in this state, which callers that would answer
    /// that by opening another window need to be able to tell apart.
    var isAwaitingFirstShow: Bool { !hasShownWindow }

    // The first paint is held until GUI startup config, notably `guifont`, has
    // been applied, so the window never appears at an interim font.
    // `startupRelaxed` drops that requirement after a short fallback;
    // `hasReceivedGrid` gates the relaxed show on having something to draw.
    private var startupRelaxed = false
    private var hasReceivedGrid = false
    private var startupTimeoutTask: Task<Void, Never>?

    // Caps how long the window can stay hidden regardless of how startup
    // stalls. Independent of `startupTimeoutTask`, which only runs once Neovim
    // has attached and so cannot bound a stall before that.
    private var hiddenWindowBackstopTask: Task<Void, Never>?

    // Receives the first transport-start result. Normal GUI launches pass
    // none; the CLI passes one so it can report a failure.
    private var startupHandler: ((WindowStartupOutcome) -> Void)?

    // A waiting CLI request associated with this window. It observes closure
    // but does not own the window or affect its quit behavior.
    private var cliResponseChannel: CLIResponseChannel?

    // The title Neovim last set, empty while its 'title' option is off. Shown
    // while the window is not being resized; a live resize replaces it with
    // the grid size and restores it when it ends.
    private var currentTitle = String(localized: "NVIM")

    // The current buffer's name, shown when Neovim sets an empty title.
    private var documentTitle = WindowController.documentTitle(for: .empty)

    private var displayedTitle: String {
        currentTitle.isEmpty ? documentTitle : currentTitle
    }

    // The default background color last applied to the window, so the content
    // background is only updated when it changes.
    private var lastBackground = RGBColor()
    private var neovimBackgroundOption: NeovimBackgroundOption?

    // The most recently saved window geometry: its top-left point and grid
    // size, not its pixel size. Recomputing pixels from the grid makes the next
    // first window robust across font and display-scale changes.
    private static let savedFrameKey = "NvmmWindowFrame"
    private static let frameSaveDebounce = Duration.milliseconds(250)

    // Live resizes nest in principle (a second can begin before the first
    // reconciles), so track depth rather than a flag; the window snaps to the
    // grid only when the outermost one ends.
    private var liveResizeDepth = 0

    // Layout metrics. The grid view is inset by `gridMargin` on the leading and
    // trailing edges; the trailing inset grows by the scroller's width while
    // the scrollbar is shown. The window cannot shrink below `minGridColumns` ×
    // `minGridRows`.
    private let gridMargin: CGFloat = 4
    private let minGridColumns = 12
    private let minGridRows = 3

    // The grid size the window opens at.
    private let startColumns = 80
    private let startRows = 24

    // The unscaled point size used for the default font, and for any `guifont`
    // entry that omits a `:h<size>` suffix.
    private let defaultFontSize: CGFloat = 15

    // Font options last applied, so metrics are rebuilt only on a change.
    // Empty is Neovim's default and the only safe restoration if the first
    // value this external UI observes is the action value `*`.
    private var currentGuifont = ""
    private var currentGuifontwide = ""
    private var currentLinespace = 0
    // A wildcard can span several grid flushes. Present its panel once.
    private var fontPanelShownForWildcard = false
    // Startup may report the wildcard before the editor window is visible.
    private var pendingFontPanelPresentation = false
    // The panel is modeless, so retain its latest selection while Neovim
    // asynchronously applies each change.
    private var fontPanelFont: NSFont?

    // Constraints kept so they can be adjusted without rebuilding the layout:
    // the min-size pair on a font change, the trailing inset as the scrollbar
    // comes and goes.
    private var gridMinWidthConstraint: NSLayoutConstraint!
    private var gridMinHeightConstraint: NSLayoutConstraint!
    private var gridTrailingConstraint: NSLayoutConstraint!

    // Pins the grid view's width for the duration of the scrollbar animation,
    // so the window resizes around the grid rather than the grid reflowing.
    // Held here rather than captured by the animation's completion handler,
    // which is a Sendable closure and cannot carry a constraint across. The
    // counter identifies the animation in flight, so a completion belonging to
    // one that has since been superseded can be told apart and ignored.
    private var scrollbarWidthHold: NSLayoutConstraint?
    private var scrollbarAnimation: UInt64 = 0

    // Whether the scrollbar is showing. Tracked rather than read back from the
    // scroller because it is the target state during the show/hide animation,
    // which outlives the moment the setting changed.
    private var isScrollbarVisible = false

    // The percentage the progress bar would show, independent of whether the
    // setting lets it: turning the setting back on mid-task shows the bar
    // rather than waiting for the next report. Nil means nothing to show.
    private var progressPercent: Int?

    // Bumped on every progress report, so the delayed fallback after a
    // completed task is dropped if a newer report has since arrived.
    private var progressGeneration: UInt64 = 0
    private var progressHoldTask: Task<Void, Never>?

    // Set while the scrollbar animation is resizing the window, so the resize
    // is not mistaken for the user's and forwarded to Neovim: the grid keeps
    // its size in cells throughout, only the window around it changes.
    private var isTogglingScrollbar = false

    // The window this one was opened from, if any. A window opened while
    // another is on screen adopts that window's grid size and cascades from it,
    // rather than applying the last-used geometry on top of it.
    private weak var cascadeSource: WindowController?

    // The files and allowlisted Neovim options this window opens with, and the
    // directory it starts in. Set before `start()`.
    private var startupFiles: [String] = []
    private var startupArguments: [String] = []
    private var startupDirectory: String?
    private var startupEnvironment: [String: String]?
    /// Piped text for the first spawn to read, handed on when it launches.
    private var startupStandardInput: StandardInput?

    /// How this window reaches Neovim: spawn an embedded process, or connect to
    /// one already running (a `:connect`/`:restart` handoff, or the "Connect to
    /// Running Neovim…" menu). Set before `start()` and on a handoff.
    private enum Source: Sendable {
        case spawn
        case remote(address: String)
    }
    private var source: Source = .spawn

    /// Whether this window owns its Neovim. True when it spawned it or
    /// restarted it (`:restart` continues our own session), false when it
    /// merely connected to a server someone else runs. An owned Neovim is quit
    /// when the window closes; a borrowed one is only detached from, and its
    /// buffers are never prompted about here. Independent of `source`: after
    /// `:restart` the server is reached over a socket yet is still owned.
    var ownsServer = true

    /// Whether Nvmm started this Neovim: it spawned it, or a Neovim it
    /// started ran `:restart`. Only such a server is signalled on a forced
    /// quit. A server reached by `:connect` or `--server` may be shared, or
    /// behind a socket another process forwards, so it never is.
    private var launchedServer = true

    /// Whether this window can open a help topic or files now. Until it is
    /// ready, what its Neovim is sent is dropped.
    var canOpen: Bool {
        !hasExited && isReady && process != nil
    }

    /// The kind of the handoff that produced the current connection, if any, so
    /// a `:restart` whose successor was abandoned (`ENOENT`) is closed quietly
    /// rather than reported as a connection error. Cleared once a reconnection
    /// succeeds.
    private var lastHandoffKind: UIHandoff.Kind?

    /// The address (`v:servername`) of the currently-attached Neovim, captured
    /// after each attach so a failed `:connect` can fall back to it.
    private var currentServerAddress: String?

    /// The server to return to if a `:connect` to a new address fails: the one
    /// we detached from. Neovim 0.12 keeps it alive for a plain `:connect` and
    /// detaches the current UI before the new address is known good, so a bad
    /// address would otherwise orphan the old Neovim; instead we reconnect to
    /// it. Neovim 0.13 checks the address first and stops the old server when
    /// this was its last UI, so there the fallback is rarely reachable. Set on
    /// a connect handoff, cleared once consumed.
    private var connectFallback: ConnectFallback?

    /// The server address this window connects to, or nil when it spawns
    /// its own Neovim. Used to name the address in a connection-failure alert.
    private var remoteAddress: String? {
        if case .remote(let address) = source { return address }
        return nil
    }

    // MARK: - Lifecycle

    convenience init(renderManager: RenderContextManager,
                     coordinator: TerminationCoordinator,
                     cascadingFrom source: WindowController? = nil) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable,
                        .fullSizeContentView],
            backing: .buffered,
            defer: false)
        window.title = "Nvmm"
        window.tabbingMode = .disallowed
        window.titlebarAppearsTransparent = Settings.titlebarAppearsTransparent
        self.init(window: window)
        self.renderManager = renderManager
        self.coordinator = coordinator
        self.cascadeSource = source
        window.delegate = self
        window.registerForDraggedTypes([.fileURL])
        applyWindowAppearance()
        observeSettings()
    }

    override init(window: NSWindow?) {
        let stream = AsyncStream.makeStream(of: NvimCommand.self)
        commands = stream.stream
        commandsContinuation = stream.continuation
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Starting the session

    /// Enqueues a command for the process, preserving order across input sources.
    private func enqueue(_ command: NvimCommand) {
        commandsContinuation.yield(command)
    }

    /// Configures rendering and launches Neovim, opening `files` at startup.
    ///
    /// `directory` is the working directory Neovim starts in; when nil it is
    /// derived from the first file, falling back to the home directory.
    ///
    /// `environment` is the complete environment forwarded by a control
    /// request. Nil identifies a native window, whose login shell inherits
    /// the app environment and sources the user's profile.
    ///
    /// `standardInput` is text for Neovim to read, as with `cmd | nvim -`.
    ///
    /// `onStartup` receives the first attempt's result: `.started` once the
    /// child exists, or the failure. It runs before any alert, and may run
    /// before this returns. A window that closes first reports a failure.
    /// Reconnection does not report again.
    func start(files: [String] = [], directory: String? = nil,
               arguments: [String] = [],
               environment: [String: String]? = nil,
               standardInput: StandardInput? = nil,
               onStartup: ((WindowStartupOutcome) -> Void)? = nil) {
        startupHandler = onStartup
        startupFiles = files
        startupArguments = arguments
        startupDirectory = directory
        startupEnvironment = environment
        startupStandardInput = standardInput
        source = .spawn
        launch()
    }

    func setCLIResponseChannel(_ channel: CLIResponseChannel) {
        cliResponseChannel = channel
    }

    /// Reports the first start result. Every failure path calls this before
    /// `presentError`, so the report goes out while its modal alert is open.
    private func resolveStartup(_ outcome: WindowStartupOutcome) {
        guard let handler = startupHandler else { return }
        startupHandler = nil
        handler(outcome)
    }

    /// Configures rendering and connects to an already-running Neovim listening
    /// on `address` (a Unix domain socket path), attaching a UI to it. The
    /// window is a detached view: closing it leaves that Neovim running.
    func start(connectingTo address: String) {
        source = .remote(address: address)
        ownsServer = false
        launchedServer = false
        documentPathsAreLocal = false
        launch()
    }

    private func launch() {
        guard let window else {
            let reason = String(localized:
                "Could not create an editor window.")
            Log.app.error("\(reason, privacy: .public)")
            resolveStartup(.failed(reason))
            presentError(String(localized:
                "Could Not Open an Editor Window"), detail: reason)
            handleDisconnect()
            return
        }
        guard let screen = window.screen ?? NSScreen.main else {
            let reason = String(localized: "No display is available.")
            Log.app.error("\(reason, privacy: .public)")
            resolveStartup(.failed(reason))
            presentError(String(localized:
                "Could Not Open an Editor Window"), detail: reason)
            handleDisconnect()
            return
        }

        let context: RenderContext
        do {
            context = try renderManager.renderContext(for: screen)
        } catch {
            Log.rendering.error("Could not create a Metal context: \(error)")
            let detail = error.localizedDescription
            let reason = String(localized:
                "Could not initialize Metal: \(detail)")
            resolveStartup(.failed(reason))
            presentError(String(localized:
                "Could Not Open an Editor Window"), detail: reason)
            handleDisconnect()
            return
        }
        gridView.setRenderContext(context)

        let descriptor = FontManager.defaultDescriptor()
        let font = renderManager.fontManager.family(
            descriptor: descriptor, size: defaultFontSize,
            scaleFactor: window.backingScaleFactor)
        gridView.setFont(font)
        // Set before placement, which can move the window to a display with
        // another scale.
        gridView.backingPropertiesDidChange = { [weak self] in
            self?.backingScaleDidChange()
        }

        installGridView(in: window)
        window.animationBehavior = .none
        window.resizeIncrements = gridView.cellSize
        window.initialFirstResponder = gridView
        placeWindow(window)
        // Fit the window to the display placement moved its top-left corner
        // to. Its own screen comes second: it is still its placeholder size,
        // which can reach mostly onto a neighbor. A corner on no display, as
        // one dragged past a display's left edge, falls back to the display
        // the window is on, then to the one it was created on, as when a
        // saved display is gone. AppKit moves it on screen when it is shown.
        let screens = NSScreen.screens
        let placed = displayHoldingTopLeft(of: window.frame,
                                           in: screens.map(\.frame))
        resizeWindow(in: placed.map { screens[$0] } ?? window.screen ?? screen)
        if shouldCenter { window.center() }

        gridView.sendInput = { [weak self] input in
            self?.enqueue(.input(input))
        }
        gridView.effectiveAppearanceDidChange = { [weak self] in
            self?.effectiveAppearanceDidChange()
        }
        gridView.sendMouse = { [weak self] button, action, modifiers, row, col in
            self?.enqueue(.mouse(button: button, action: action,
                                 modifiers: modifiers, row: row, col: col))
        }
        gridView.openLink = { [weak self] url in
            self?.enqueue(.openLink(url, refused: { NSSound.beep() }))
        }
        gridView.sendPaste = { [weak self] text in
            self?.enqueue(.paste(text, refused: { NSSound.beep() }))
        }
        gridView.sendClipboard = { [weak self] action in
            self?.enqueue(.clipboard(action, refused: { NSSound.beep() }))
        }
        gridView.findNext = { [weak self] forward in
            guard let self else { return }
            let seen = findPasteboardChangeCount
            let pattern = FindPasteboard.pattern(
                changedSince: &findPasteboardChangeCount) ?? ""
            let read = findPasteboardChangeCount
            enqueue(.findNext(pattern: pattern, forward: forward) {
                [weak self] in
                NSSound.beep()
                // A refused search took nothing, so a later one may take the
                // pattern, unless this window has read or written since.
                guard let self, findPasteboardChangeCount == read else { return }
                findPasteboardChangeCount = seen
            })
        }
        gridView.useSelectionForFind = { [weak self] in
            self?.enqueue(.useSelectionForFind { pattern in
                guard let pattern else { return NSSound.beep() }
                self?.findPasteboardChangeCount = FindPasteboard.write(pattern)
            })
        }
        gridView.sendUndoRedo = { [weak self] action, reply in
            guard let self else {
                reply(.unavailable)
                return
            }
            self.enqueue(.undoRedo(action, reply: reply))
        }
        gridView.fetchCompositionGeometry = { [weak self] in
            await self?.process?.getCompositionGeometry() ?? nil
        }
        gridView.fetchVisualSelection = { [weak self] in
            await self?.process?.getVisualSelection() ?? nil
        }
        gridView.selectedTextNow = { [weak self] in
            self?.process?.selectedTextNow()
        }
        gridView.replaceSelection = { [weak self] text in
            self?.enqueue(.replaceSelection(text, refused: { NSSound.beep() }))
        }
        scrollerController.onScroll = { [weak self] line in
            self?.scrollToLine(line)
        }

        startNeovim()
    }

    /// Builds the content-view → grid-view hierarchy and its constraints.
    private func installGridView(in window: NSWindow) {
        guard let contentView = window.contentView else { return }
        contentView.wantsLayer = true
        gridView.translatesAutoresizingMaskIntoConstraints = false
        scroller.translatesAutoresizingMaskIntoConstraints = false
        progressIndicator.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(scroller)
        contentView.addSubview(gridView)
        contentView.addSubview(progressIndicator)

        isScrollbarVisible = Settings.verticalScrollbar
        scroller.isHidden = !isScrollbarVisible

        let cell = gridView.cellSize
        let safeArea = contentView.safeAreaLayoutGuide
        gridMinWidthConstraint = gridView.widthAnchor.constraint(
            greaterThanOrEqualToConstant: cell.width * CGFloat(minGridColumns))
        gridMinHeightConstraint = gridView.heightAnchor.constraint(
            greaterThanOrEqualToConstant: cell.height * CGFloat(minGridRows))
        gridTrailingConstraint = contentView.trailingAnchor.constraint(
            equalTo: gridView.trailingAnchor, constant: trailingInset)

        var scrollerBottomOffset = 0.0
        if #available(macOS 26.0, *) {
            // Empirically chosen so scroller isn't clipped by huge
            // corner radius on macOS 26+ windows.
            scrollerBottomOffset = -8.0
        }

        NSLayoutConstraint.activate([
            gridView.topAnchor.constraint(equalTo: safeArea.topAnchor),
            gridView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            gridView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor,
                                              constant: gridMargin),
            gridTrailingConstraint,
            gridMinWidthConstraint,
            gridMinHeightConstraint,

            // The scrollbar runs the full height of the grid, flush with the
            // trailing edge: it takes the margin's place rather than sitting
            // inside it.
            scroller.topAnchor.constraint(equalTo: safeArea.topAnchor),
            scroller.bottomAnchor.constraint(equalTo: contentView.bottomAnchor,
                                             constant: scrollerBottomOffset),
            scroller.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scroller.widthAnchor.constraint(
                equalToConstant: ScrollerController.width),

            // The progress bar rides the top edge of the grid, spanning it and
            // its margins, so it reads as part of the window's edge rather than
            // as something drawn in the text.
            progressIndicator.topAnchor.constraint(equalTo: safeArea.topAnchor),
            progressIndicator.leadingAnchor.constraint(
                equalTo: gridView.leadingAnchor, constant: -gridMargin),
            progressIndicator.trailingAnchor.constraint(
                equalTo: gridView.trailingAnchor, constant: gridMargin),
            progressIndicator.heightAnchor.constraint(
                equalToConstant: ProgressIndicator.thickness),
        ])
        contentView.layoutSubtreeIfNeeded()
    }

    // MARK: - Window geometry

    /// The inset between the grid view's trailing edge and the window's: the
    /// margin, plus the scrollbar's width while it is shown.
    private var trailingInset: CGFloat {
        gridMargin + (isScrollbarVisible ? ScrollerController.width : 0)
    }

    /// The insets between the window frame and the grid view: the leading and
    /// trailing margins horizontally, the safe area (title bar) vertically.
    private var gridInsets: (horizontal: CGFloat, top: CGFloat) {
        // The trailing inset is read from the setting, not from the constraint,
        // which holds an intermediate value while the scrollbar animates.
        (gridMargin + trailingInset,
         window?.contentView?.safeAreaInsets.top ?? 0)
    }

    /// Sizes the window so its grid view is `lastGridSize` cells, clamping the
    /// grid to what fits the screen and anchoring the window's top-left corner.
    /// Used for the initial frame and whenever Neovim changes the grid size
    /// itself (see `reconcileWindowSize`); a user-driven resize is handled by the
    /// window and the end-of-resize snap instead.
    private func resizeWindow(in screen: NSScreen?) {
        guard let window, let screen else { return }
        let cell = gridView.cellSize
        let visible = screen.visibleFrame
        let (horizontalInsets, topInset) = gridInsets
        var frame = window.frame

        // Height: clamp the grid to the screen, then keep the top edge fixed.
        let maxRows = floor((visible.height - topInset) / cell.height)
        let rows = min(maxRows, CGFloat(lastGridSize.height))
        let height = cell.height * rows + topInset
        frame.origin.y = max(visible.origin.y,
                             frame.origin.y + frame.height - height)
        frame.size.height = height

        // Width: clamp the grid to the screen and keep the right edge on
        // screen. The x clamp is skipped across displays sharing a Space,
        // where the window may span them and clamping would misplace it.
        let maxColumns = floor((visible.width - horizontalInsets) / cell.width)
        let columns = min(maxColumns, CGFloat(lastGridSize.width))
        let width = cell.width * columns + horizontalInsets
        if NSScreen.screensHaveSeparateSpaces || NSScreen.screens.count == 1 {
            frame.origin.x = min(frame.origin.x,
                                 visible.origin.x + visible.width - width)
        }
        frame.size.width = width

        window.setFrame(frame, display: true)
    }

    /// Positions the window and picks the grid size it opens at: cascaded from
    /// the window it was opened from, if there is one, otherwise based on the
    /// last-used geometry. Cascading keeps a second window from landing exactly
    /// on top of the first.
    private func placeWindow(_ window: NSWindow) {
        guard let source = cascadeSource, let sourceWindow = source.window else {
            loadSavedFrame(in: window)
            return
        }
        lastGridSize = source.lastGridSize
        let frame = sourceWindow.frame
        let topLeft = NSPoint(x: frame.minX, y: frame.maxY)
        window.setFrameTopLeftPoint(sourceWindow.cascadeTopLeft(from: topLeft))
    }

    /// Applies the last-used grid size and window position, or falls back to
    /// the starting grid centered on screen when there is nothing saved. Pixel
    /// size is not persisted; `resizeWindow` recomputes it from the grid and
    /// current cell size.
    private func loadSavedFrame(in window: NSWindow) {
        if let string = UserDefaults.standard.string(forKey: Self.savedFrameKey) {
            let saved = NSRectFromString(string)
            lastGridSize = GridSize(
                width: max(minGridColumns, Int(saved.size.width)),
                height: max(minGridRows, Int(saved.size.height)))
            window.setFrameTopLeftPoint(saved.origin)
        } else {
            lastGridSize = GridSize(width: startColumns, height: startRows)
            shouldCenter = true
        }
    }

    /// Persists this window as the last-used geometry for the next launch.
    /// No-op until the window is on screen, so incomplete geometry is not
    /// saved.
    private func saveFrame() {
        frameSaveTask?.cancel()
        frameSaveTask = nil
        guard hasShownWindow, let window else { return }
        var rect = window.frame
        rect.origin.y += rect.size.height
        rect.size = CGSize(width: lastGridSize.width, height: lastGridSize.height)
        UserDefaults.standard.set(NSStringFromRect(rect), forKey: Self.savedFrameKey)
    }

    /// Saves the latest position after a run of window-move notifications.
    private func scheduleFrameSave() {
        guard hasShownWindow else { return }
        frameSaveTask?.cancel()
        frameSaveTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: Self.frameSaveDebounce)
            } catch {
                return
            }
            self?.saveFrame()
        }
    }

    /// Re-fits the window when Neovim changed the grid size on its own — for
    /// example `:set lines`/`columns`, or a restart. A change the window itself
    /// drove (a user resize, so the new grid already matches what the window
    /// fits) is left alone, as is any change during a live resize. In full
    /// screen the window keeps its size and Neovim is asked to fill it, which
    /// undoes the change unless another UI on the server holds Neovim smaller.
    private func reconcileWindowSize(to gridSize: GridSize) {
        guard gridSize != lastGridSize else { return }
        lastGridSize = gridSize
        guard liveResizeDepth == 0, gridSize != gridView.desiredGridSize else {
            return
        }
        if window?.styleMask.contains(.fullScreen) == true {
            // AppKit would resize a full-screen window in place, leaving it
            // short of the screen, so Neovim is asked to fill it instead.
            // `lastGridSize` stays at Neovim's size: when Neovim keeps that,
            // as with a smaller UI on a shared server, the flushes that
            // follow match it, so the request is not sent again.
            let size = gridView.desiredGridSize
            guard isReady || startupInputVisible,
                  size.width >= 1, size.height >= 1 else { return }
            enqueue(.resize(width: size.width, height: size.height))
        } else {
            resizeWindow(in: window?.screen)
        }
    }

    // MARK: - Neovim session

    /// Builds Neovim argv after the executable name.
    ///
    /// Forwarded arguments retain their order. This preserves both `-c` and its
    /// value and the execution order of `-c` and `+` commands. The tab
    /// preference is expressed as a leading `-p`, but only when the caller did
    /// not choose a layout itself: Neovim takes one layout from `-d`, `-o`,
    /// `-O`, and `-p`, so with `-d` the added `-p` would win the layout slot
    /// and leave one file per tab with nothing to diff against.
    ///
    /// A `--` separates the options from the files, so a name beginning with
    /// `+` or `-` opens as the file it is rather than being read as a command
    /// or an option. Neovim then treats a lone `-` as a file too, which is
    /// what it has to be here: standard input belongs to the RPC transport.
    /// `readsStandardInput` adds `-` ahead of the files, so the piped text
    /// is the buffer Neovim starts in.
    nonisolated static func neovimArguments(
        options: [String], files: [String], openFilesInBuffers: Bool,
        readsStandardInput: Bool = false
    ) -> [String] {
        var arguments = ["--embed"]
        if !files.isEmpty, !openFilesInBuffers, !forwardsLayout(options) {
            arguments.append("-p")
        }
        arguments += options
        if readsStandardInput { arguments.append("-") }
        if !files.isEmpty {
            arguments.append("--")
            arguments += files
        }
        return arguments
    }

    /// Whether `options` already chooses a window layout. A `-c` or `-u`
    /// value is skipped, so a value that looks like an option is not
    /// mistaken for one.
    private nonisolated static func forwardsLayout(
        _ options: [String]
    ) -> Bool {
        var index = 0
        while index < options.count {
            if ["-c", "-u"].contains(options[index]) {
                index += 2
            } else if ["-d", "-o", "-O", "-p"].contains(options[index]) {
                return true
            } else {
                index += 1
            }
        }
        return false
    }

    private func neovimArguments() -> [String] {
        Self.neovimArguments(options: startupArguments, files: startupFiles,
                             openFilesInBuffers: Settings.openFilesInBuffers,
                             readsStandardInput: startupStandardInput != nil)
    }

    /// Resolves a startup directory without consulting the app's cwd or
    /// environment, which may belong to a terminal that launched Nvmm.
    nonisolated static func startupWorkingDirectory(
        directory: String?, files: [String], homeDirectory: String
    ) -> String {
        if let directory, !directory.isEmpty { return directory }
        if let file = files.first {
            return (file as NSString).deletingLastPathComponent
        }
        return homeDirectory
    }

    /// The directory Neovim starts in: the caller's, else the first startup
    /// file's, else the user's home directory.
    private func workingDirectory() -> String {
        Self.startupWorkingDirectory(
            directory: startupDirectory, files: startupFiles,
            homeDirectory: NSHomeDirectory())
    }

    /// How the render task reaches Neovim, resolved on the main actor before
    /// the process is created so a missing bundle fails before any stream
    /// exists.
    ///
    /// Deliberately distinct from `Source`, which it is derived from: `Source`
    /// is persistent window state (it survives a reconnect and names the
    /// transport), while `LaunchPlan` is the transient, `Sendable` payload
    /// handed to the render task — carrying the spawn arguments resolved here
    /// so the task need not touch the main actor to build them.
    private enum LaunchPlan: Sendable {
        case spawn(launch: NeovimLaunch, directory: String,
                   environment: [String: String]?,
                   standardInput: StandardInput?)
        case connect(address: String)
    }

    /// `channelConfig` holds channel properties a `:restart` handed over, for
    /// the attach to restore on the new server.
    private func startNeovim(channelConfig: MPValue? = nil) {
        startHiddenWindowBackstop()
        startupInputVisible = false
        startupResizePending = false
        appearancePublishingReady = false

        let plan: LaunchPlan
        // The custom nvim this launch runs, if any. A failure to start or
        // attach it is then fixed in Settings, and the alert goes there.
        var customNeovim: String?
        switch source {
        case .spawn:
            let nvimPath: String
            let launch: NeovimLaunch
            do {
                nvimPath = try NeovimBundle.executablePath(
                    useCustom: Settings.useCustomNeovim,
                    customPath: Settings.customNeovimPath,
                    bundledPath: NeovimBundle.executableURL?.path)
                launch = try NeovimBundle.launchCommand(
                    nvimPath: nvimPath, arguments: neovimArguments(),
                    environment: startupEnvironment)
            } catch {
                Log.app.error("\(error.message, privacy: .public)")
                resolveStartup(.failed(error.message))
                // A bad custom path is fixed in Settings, so go there. It
                // opens before this window closes, which keeps the app from
                // quitting after its last window.
                let opensSettings =
                    if case .invalidCustomPath = error { true } else { false }
                presentError(error.title, detail: error.message,
                             opensSettings: opensSettings)
                handleDisconnect()
                return
            }
            if Settings.useCustomNeovim { customNeovim = nvimPath }
            plan = .spawn(launch: launch, directory: workingDirectory(),
                          environment: startupEnvironment,
                          standardInput: startupStandardInput)
            startupStandardInput = nil
        case .remote(let address):
            plan = .connect(address: address)
        }

        let process = NeovimProcess()
        self.process = process
        let columns = lastGridSize.width
        let rows = lastGridSize.height

        // One consumer for the window's life applies queued commands in
        // order, forwarding to whichever process is current. It is created
        // once and survives a reconnect (which swaps the process): the command
        // stream has a single iterator, so re-iterating it from a new task
        // would deliver nothing. A reconnect updates `self.process`, which this
        // loop then picks up.
        if inputTask == nil {
            let commands = self.commands
            inputTask = Task { [weak self] in
                for await command in commands {
                    await self?.process?.perform(command)
                }
            }
        }

        // Do not describe the previous process while the new one attaches.
        applyDocumentState(.empty)

        backgroundOptionTask = Task { [weak self] in
            for await background in process.backgroundOptions {
                self?.neovimBackgroundOption = background
                self?.applyWindowAppearance()
            }
        }

        // Mirror Neovim's current buffer into the native document window.
        documentStateTask = Task { [weak self] in
            for await state in process.documentStates {
                self?.applyDocumentState(state)
            }
        }

        // Show the progress of Neovim's running tasks as it reports them.
        progressTask = Task { [weak self] in
            for await update in process.progressUpdates {
                self?.applyProgress(update)
            }
        }

        recentFileTask = Task { [weak self] in
            for await path in process.recentFilePaths {
                self?.noteRecentDocument(path: path)
            }
        }

        bellTask = Task { [weak self] in
            for await bell in process.bells {
                switch bell {
                case .audible: NSSound.beep()
                case .visual: self?.gridView.showVisualBell()
                }
            }
        }

        renderTask = Task { [weak self, customNeovim] in
            do {
                switch plan {
                case .spawn(.direct(let argv), let directory,
                            let environment, let input):
                    try await process.spawn(path: argv[0], argv: argv,
                                            baseEnvironment: environment,
                                            workingDirectory: directory,
                                            standardInput: input)
                // Only a control request brings piped text, and its
                // environment always makes the launch direct.
                case .spawn(.loginShell(let shell, let helper, let nvimArgv),
                            let directory, let environment, _):
                    try await process.spawnWithHandoff(
                        path: shell,
                        argv: {
                            NeovimBundle.loginShellCommand(
                                shell: shell, helperPath: helper,
                                socketPath: $0)
                        },
                        nvimArgv: nvimArgv, baseEnvironment: environment,
                        workingDirectory: directory)
                case .connect(let address):
                    try await process.connect(address)
                }
                self?.resolveStartup(.started)
            } catch {
                Log.rpc.error("Could not start Neovim: \(error)")
                let code = (error as? NeovimSpawnError)?.code
                if let kind = self?.lastHandoffKind, let address = self?.remoteAddress,
                   let code, handoffConnectionErrorIsStale(kind, address, code) {
                    // A `:restart` whose successor Neovim abandoned: it removed
                    // the socket, so the connect fails with `ENOENT`. Not a
                    // user-visible error — just close the window.
                    self?.handleDisconnect()
                    return
                }
                let reason = (error as? NeovimSpawnError)?.message
                    ?? error.localizedDescription
                self?.resolveStartup(.failed(reason))
                // A failed `:connect`: return to the server we detached from
                // (alive after a plain `:connect` in 0.12) rather than
                // orphaning it, noting that the new address was unreachable.
                if let self, let fallback = self.connectFallback {
                    self.recoverToFallback(fallback, reason: reason)
                    return
                }
                if let customNeovim {
                    self?.presentCustomNeovimFailure(
                        path: customNeovim, reason: reason)
                } else if let address = self?.remoteAddress {
                    self?.presentError(
                        String(localized:
                            "Could not connect to a Neovim server at “\(address)”."),
                        detail: reason)
                } else {
                    self?.presentError(
                        String(localized: "Could Not Start Neovim"),
                        detail: reason)
                }
                self?.handleDisconnect()
                return
            }

            // Redraws can carry a startup prompt while an attach or setup
            // request is waiting for input. Keep one consumer alive throughout
            // startup so that prompt can be shown and answered.
            let gridTask = Task { [weak self] in
                for await grid in process.grids {
                    await self?.apply(grid, from: process)
                }
            }
            defer { gridTask.cancel() }

            var options = UIOptions()
            options.extLinegrid = true
            let result = await process.uiAttach(
                width: columns, height: rows, options: options,
                channelConfig: channelConfig)

            guard result.status == .success else {
                Log.rpc.error("Neovim UI attach failed: \(result.message)")
                // A window that closed, or is quitting, has nothing to say.
                // It closes once Neovim or the shell is gone, as
                // `endLaunch` promises.
                guard let self, !self.hasExited else { return }
                var failure: LaunchFailure?
                if !self.expectsDisconnect {
                    failure = await process.launchFailure()
                }
                guard !self.hasExited else { return }
                if self.expectsDisconnect {
                    _ = await process.childTermination()
                    self.handleDisconnect()
                    return
                }
                if let failure {
                    // Its standard error reaches the log once the pipe
                    // closes.
                    let ending = String(describing: failure.termination)
                    Log.rpc.error(
                        "Login shell ended: \(ending, privacy: .public)")
                    self.presentError(
                        String(localized: "Could Not Start Neovim"),
                        detail: loginShellFailureDescription(failure))
                } else if let customNeovim {
                    self.presentCustomNeovimFailure(
                        path: customNeovim, reason: result.message)
                } else if let address = self.remoteAddress {
                    self.presentError(
                        String(localized:
                            "Connected to “\(address)”, but attaching a UI failed."),
                        detail: result.message)
                } else {
                    self.presentError(
                        String(localized:
                            "Could Not Attach the Neovim UI"),
                        detail: result.message)
                }
                self.handleDisconnect()
                return
            }

            // Answer Neovim's clipboard requests from the system pasteboard,
            // then point its provider at this UI. Registered before the
            // provider is installed so no request can arrive unhandled.
            await process.registerRequestHandler("clipboard_get", Clipboard.get)
            await process.registerRequestHandler("clipboard_set", Clipboard.set)
            await process.installClipboardProvider()

            // Remember this server's address so a later `:connect` that fails
            // can fall back to it rather than orphaning it.
            let address = await process.serverAddress()

            guard let self else { return }
            while true {
                let appearance = self.effectiveOSAppearance
                await process.publishOSAppearance(appearance)
                guard self.process === process else { return }
                if self.effectiveOSAppearance == appearance { break }
            }
            self.appearancePublishingReady = true
            self.isReady = true
            self.startupResizePending = false
            // The connection is up, so a later drop is a real disconnect, not a
            // handoff that failed to connect.
            self.lastHandoffKind = nil
            self.connectFallback = nil
            self.currentServerAddress = address
            self.startStartupTimeout()
            let texts = self.pendingDocumentTexts
            self.pendingDocumentTexts = []
            Task {
                await process.activateGUIStartup()
                for text in texts {
                    if await !process.newDocument(
                        inBuffers: Settings.openFilesInBuffers, text: text) {
                        NSSound.beep()
                    }
                }
            }

            await gridTask.value

            // The grid stream ends when Neovim disconnects. If Neovim asked
            // for a handoff (`:restart`/`:connect`) before closing, reconnect
            // to the new server, reusing this window; otherwise it quit or
            // exited (`:qa`, a crash), so close the window to match.
            if let handoff = await process.pendingHandoff() {
                self.reconnect(handoff)
            } else {
                let exitDetail = self.ownsServer && !self.expectsDisconnect
                    ? abnormalNeovimExitDescription(
                        await process.recordedChildTermination())
                    : nil
                let transportDetail = transportDisconnectDescription(
                    await process.transportTermination(),
                    ownsServer: self.ownsServer,
                    expected: self.expectsDisconnect)
                if let detail = exitDetail {
                    Log.rpc.error(
                        "Neovim exited unexpectedly: \(detail, privacy: .public)")
                    self.presentError(
                        String(localized: "Neovim Exited Unexpectedly"),
                        detail: String(localized:
                            "\(detail) Any unsaved changes in that session may have been lost."))
                } else if let detail = transportDetail {
                    self.presentError(
                        String(localized: "Neovim Connection Ended"),
                        detail: detail)
                }
                self.handleDisconnect()
            }
        }
    }

    /// Reconnects the window to a new Neovim after a `:restart` or `:connect`
    /// handoff, reusing the window and its grid view — the last frame stays on
    /// screen until the new server's first flush, so there is no blank flash.
    /// Cancels the tasks bound to the old process and starts fresh ones against
    /// the new address via `startNeovim`.
    private func reconnect(_ handoff: UIHandoff) {
        // Leave `inputTask` running — it is the window's single command
        // consumer and forwards to the new process once `startNeovim` swaps it
        // in. The per-process stream tasks are rebuilt by `startNeovim`.
        documentStateTask?.cancel()
        backgroundOptionTask?.cancel()
        recentFileTask?.cancel()
        // The new session has no tasks of its own yet, so nothing carries over.
        progressTask?.cancel()
        progressHoldTask?.cancel()
        progressGeneration &+= 1
        progressPercent = nil
        updateProgressIndicator()
        // For a `:connect`, the server we are leaving stays alive, so remember
        // it as a fallback: if the new address fails, we return to it. A
        // `:restart`'s old server exits, so it has no fallback.
        if handoff.kind == .connect, let address = currentServerAddress {
            connectFallback = ConnectFallback(
                address: address,
                owned: ownsServer,
                launched: launchedServer,
                documentPathsAreLocal: documentPathsAreLocal)
        }
        source = .remote(address: handoff.address)
        // A `:restart` continues our own session, so we still own the new
        // server (closing quits it); a `:connect` attaches to a server someone
        // else runs, so it is borrowed (closing only detaches).
        ownsServer = handoff.kind == .restart
        launchedServer = launchedServer && handoff.kind == .restart
        documentPathsAreLocal = preservedAcrossHandoff(
            documentPathsAreLocal, kind: handoff.kind)
        lastHandoffKind = handoff.kind
        startNeovim(channelConfig: handoff.channelConfig)
    }

    /// Returns to the server this window detached from when a `:connect` to a
    /// new address failed, so a bad address neither orphans the old Neovim nor
    /// loses the session. Notes that the new address was unreachable, then
    /// reconnects. The fallback is cleared first, so if it too fails to
    /// connect (e.g. the old server was stopped) the normal
    /// error-and-close path runs rather than looping.
    private func recoverToFallback(
        _ fallback: ConnectFallback,
        reason: String
    ) {
        connectFallback = nil
        if let failedAddress = remoteAddress {
            presentError(
                String(localized:
                    "Could not connect to a Neovim server at “\(failedAddress)”."),
                detail: String(localized:
                    "\(reason)\n\nStaying attached to the current session."))
        }
        source = .remote(address: fallback.address)
        ownsServer = fallback.owned
        launchedServer = fallback.launched
        documentPathsAreLocal = fallback.documentPathsAreLocal
        lastHandoffKind = nil
        startNeovim()
    }

    // MARK: - Quit lifecycle (QuitSession)

    /// Whether this window's Neovim has any unsaved buffers. False once the
    /// window has no process (never started, or already exited).
    func hasUnsavedBuffers() async -> Bool {
        // A borrowed Neovim's buffers belong to another session; detaching this
        // view never discards them, so they do not gate a quit.
        guard ownsServer, let process else { return false }
        return await process.hasUnsavedBuffers()
    }

    /// Whether this window's Neovim is blocked awaiting input. False for a
    /// borrowed Neovim too: detaching it needs nothing from the session.
    ///
    /// A mapping pause is ended rather than reported, so its keys run as they
    /// would on timeout. The unsaved check that follows is a deferred
    /// request, so it reads the buffers after those keys have run.
    func isAwaitingInput() async -> Bool {
        guard ownsServer, let process else { return false }
        return await process.staysBlockedAwaitingInput()
    }

    /// Asks Neovim to quit all buffers. A forced quit discards unsaved changes.
    /// The unsaved check and the user's confirmation are done centrally before
    /// this is called (see `TerminationCoordinator`), so a non-forced quit is
    /// issued only when the window is already clean; the outcome is observed
    /// when the grid stream ends and the window closes.
    func beginQuit(force: Bool) {
        guard !hasExited else { return }
        // A window onto a borrowed Neovim detaches rather than quitting:
        // closing our socket drops this UI and leaves that session's Neovim
        // running.
        // Ending the transport ends the grid stream, which closes the window.
        if !ownsServer {
            expectsDisconnect = true
            let process = self.process
            Task { await process?.disconnect() }
            return
        }
        // Before Neovim starts there is nothing to quit.
        if let process, process.startupUnanswered {
            endLaunch(process)
            return
        }
        enqueue(.quit(force: force))
    }

    /// Ends a launch whose login shell is still running the profile, or
    /// whose Neovim is still reading piped text, then closes the window
    /// once the child has ended, so an app that quits next does not leave
    /// it running. A Neovim that started meanwhile exits on the disconnect,
    /// but one reading piped text does not notice it, and only a signal
    /// ends that read.
    func endLaunch(_ process: NeovimProcess) {
        expectsDisconnect = true
        let reading = process.readingPipedInput
        Task {
            await process.disconnect()
            if reading {
                _ = await process.terminateChild()
            } else {
                _ = await process.childTermination()
            }
            self.handleDisconnect()
        }
    }

    /// Ends a session that did not respond to its Neovim quit command. A
    /// borrowed server is detached rather than signalled.
    ///
    /// A server that `:restart` started is not Nvmm's child, so if Nvmm
    /// started the session, it is signalled through its socket. An owned
    /// server that cannot be signalled is detached.
    func forceTerminate() async {
        guard !hasExited, let process else { return }
        if ownsServer {
            expectsDisconnect = true
            if await process.terminateChild() == nil {
                let signalled = launchedServer
                    ? await process.terminateSocketPeer() : false
                if !signalled { await process.disconnect() }
            }
        } else {
            expectsDisconnect = true
            await process.disconnect()
        }
    }

    /// Closes the window in response to Neovim disconnecting. Idempotent; the
    /// close runs the `windowWillClose` teardown. `window?.close()` does not
    /// route through `windowShouldClose`, so this does not re-trigger a quit.
    private func handleDisconnect() {
        guard !hasExited else { return }
        hasExited = true
        if let window {
            window.close()
        } else {
            coordinator?.deregister(self)
        }
    }

    /// Reports a failure app-modally because the affected window may not be
    /// visible or may be about to close.
    ///
    /// The startup timers are cancelled first: main-actor tasks keep running
    /// while the alert is up, so either could otherwise reveal a hidden,
    /// empty window behind it. Every caller either closes the window next or
    /// starts over through `startNeovim`, which arms fresh timers.
    ///
    /// `opensSettings` is for a failure only Settings can fix: its one button
    /// opens Settings, since no other window can start until then.
    private func presentError(_ message: String, detail: String,
                              opensSettings: Bool = false) {
        hiddenWindowBackstopTask?.cancel()
        startupTimeoutTask?.cancel()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = detail
        alert.addButton(withTitle: opensSettings
            ? String(localized: "Open Settings")
            : String(localized: "OK"))
        alert.runModal()
        if opensSettings {
            NSApp.sendAction(#selector(AppDelegate.showSettings(_:)),
                             to: nil, from: self)
        }
    }

    /// Reports that the custom nvim chosen in Settings could not be used —
    /// it failed to start or to attach — and opens Settings, where it can be
    /// changed. Only running it shows whether a path is really Neovim 0.12 or
    /// newer, so this is the guarantee that a bad choice never leaves the app
    /// without a way back.
    private func presentCustomNeovimFailure(path: String, reason: String) {
        presentError(
            String(localized: "Could Not Use Neovim"),
            detail: String(localized:
                "The Neovim chosen in Settings could not be used:\n\(path)\n\n\(reason)"),
            opensSettings: true)
    }

    // MARK: - Showing the window

    /// Applies a flushed grid. Normal first paint still waits for GUI startup;
    /// only a Neovim input wait may reveal an earlier grid, because the user
    /// must be able to answer it before startup can continue.
    private func apply(_ grid: Grid, from process: NeovimProcess) async {
        guard self.process === process else { return }
        applyFontOptions(
            guifont: grid.guifont,
            guifontwide: grid.guifontwide,
            linespace: grid.linespace)
        applyBackground(grid.defaultBackground)
        gridView.setGrid(grid)
        scrollerController.update(
            topline: grid.viewport.topline,
            botline: grid.viewport.botline,
            lineCount: grid.viewport.lineCount)
        hasReceivedGrid = true

        var showsInput = grid.showsInputPrompt
        if !showsInput, !hasShownWindow, !isReady {
            showsInput = await process.isBlockedAwaitingInput()
            if !showsInput {
                showsInput = await process.hasPendingStartupPrompt()
            }
        }
        guard self.process === process else { return }
        if showsInput { startupInputVisible = true }
        let shouldShow = grid.startupComplete || startupRelaxed || showsInput
        if !hasShownWindow, shouldShow { showInitialWindow() }

        currentTitle = grid.title
        if liveResizeDepth == 0 { window?.title = displayedTitle }
        if startupResizePending {
            if grid.size == lastGridSize { startupResizePending = false }
        } else {
            reconcileWindowSize(to: grid.size)
        }
    }

    /// Drops the startup-ready requirement after a short delay. If a grid has
    /// already arrived it is shown at once; otherwise the next grid shows it.
    ///
    /// Cancellation ends the task rather than falling through it, so a window
    /// closed while it is still starting is never shown after the fact.
    private func startStartupTimeout() {
        startupTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard self?.hasShownWindow == false else { return }
            self?.startupRelaxed = true
            if self?.hasReceivedGrid == true { self?.showInitialWindow() }
        }
    }

    /// Bounds how long the window may stay hidden, whatever Neovim is doing.
    ///
    /// Started when the session starts rather than once it has attached, so it
    /// covers every way startup can stall: a spawn or connect that never
    /// completes, a setup request that never comes back, and a Neovim that
    /// attached but flushed no grid — blocked partway through `init.lua`, say.
    /// A deadline further in would be downstream of those stalls and so could
    /// not bound them; `startStartupTimeout` runs after attach for that reason
    /// and cannot serve here.
    ///
    /// It matters because an app holding no visible window has nothing for the
    /// user to close and nothing for a reopen to bring forward, so it answers a
    /// Dock click by opening a second window (see
    /// `applicationShouldHandleReopen`). An empty window is the more honest end
    /// state, and it paints as soon as a grid does arrive.
    private func startHiddenWindowBackstop() {
        hiddenWindowBackstopTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard self?.hasShownWindow == false else { return }
            self?.showInitialWindow()
        }
    }

    /// Shows the window once the first grid is ready, so its first paint is the
    /// Neovim intro screen rather than a blank clear-color frame. Becoming key
    /// makes the grid first responder and focuses it (see `windowDidBecomeKey`).
    private func showInitialWindow() {
        hasShownWindow = true
        gridView.displayIfNeeded()
        showWindow(nil)
        saveFrame()
        presentPendingFontPanel()
    }

    // MARK: - Applying window state

    /// Maps a reported path to a native document URL only when the process is
    /// known to share this Mac's filesystem and the item exists locally.
    nonisolated static func representedDocumentURL(
        for state: DocumentState,
        documentPathsAreLocal: Bool
    ) -> URL? {
        guard documentPathsAreLocal, let path = state.path,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL
    }

    /// The title for a buffer when Neovim sets none, as with 'title' off:
    /// its file name, or "Untitled" when it has no name.
    nonisolated static func documentTitle(for state: DocumentState) -> String {
        guard let path = state.path else {
            return String(localized: "Untitled", comment: "An unnamed buffer")
        }
        return (path as NSString).lastPathComponent
    }

    /// Applies the current buffer identity and edited state as one snapshot.
    private func applyDocumentState(_ state: DocumentState) {
        window?.isDocumentEdited = state.isModified
        documentURL = Self.representedDocumentURL(
            for: state, documentPathsAreLocal: documentPathsAreLocal)
        applyDocumentProxyIcon()
        documentTitle = Self.documentTitle(for: state)
        if liveResizeDepth == 0 { window?.title = displayedTitle }
    }

    /// Attaches or detaches the resolved document URL, which is what puts
    /// the proxy icon in the title bar.
    private func applyDocumentProxyIcon() {
        let url = Settings.documentProxyIcon ? documentURL : nil
        guard let window, window.representedURL != url else { return }
        window.representedURL = url
    }

    /// Reapplies the settings that are part of this window's state whenever the
    /// defaults change, so the settings window takes effect as it is clicked.
    ///
    /// Settings read at the point of use — where to open a file, whether to
    /// quit after the last window — need nothing here. This is only for state
    /// the window is already holding.
    ///
    /// One notification covers every key rather than an observation per key:
    /// applying is idempotent and costs a comparison, and the notification
    /// coalesces a run of writes that separate observations would not.
    private func observeSettings() {
        let changes = NotificationCenter.default.notifications(
            named: UserDefaults.didChangeNotification)
        settingsTask = Task { [weak self] in
            for await _ in changes {
                self?.applyTitlebarTransparency()
                self?.applyWindowAppearance()
                self?.applyDocumentProxyIcon()
                self?.applyScrollbarVisibility()
                self?.updateProgressIndicator()
                self?.gridView.applyCursorTrailSettings()
                self?.gridView.applyLigatureSettings()
                self?.applyFontRasterizationSettings()
            }
        }

        let accessibilityChanges = NSWorkspace.shared.notificationCenter
            .notifications(
                named: NSWorkspace
                    .accessibilityDisplayOptionsDidChangeNotification)
        accessibilityDisplayTask = Task { [weak self] in
            for await _ in accessibilityChanges {
                guard let self else { return }
                effectiveAppearanceDidChange()
            }
        }
    }

    /// Synchronizes the shared glyph caches and redraws this window. The
    /// manager makes repeated calls from windows sharing a GPU idempotent.
    private func applyFontRasterizationSettings() {
        let thickness = Settings.fontThickness
        guard thickness != appliedFontThickness else { return }
        appliedFontThickness = thickness
        renderManager.applyFontRasterizationSettings()
        gridView.needsDisplay = true
    }

    /// Applies the transparent-title-bar setting. The background is reapplied
    /// with it: a transparent title bar shows the editor's background color
    /// behind it, so the window has to be retinted for the new extent.
    private func applyTitlebarTransparency() {
        let transparent = Settings.titlebarAppearsTransparent
        guard let window, window.titlebarAppearsTransparent != transparent else {
            return
        }
        window.titlebarAppearsTransparent = transparent
        applyBackground(lastBackground, force: true)
    }

    /// Shows or hides the scrollbar, animating it and the window together.
    ///
    /// The grid keeps its size in cells: rather than reflowing the text to make
    /// room, the window grows or shrinks by the bar's width around it. Holding
    /// the grid view's width at its current value for the duration is what does
    /// that — it is a required constraint, so the window has to give — and it
    /// is dropped again once the animation lands, leaving the window resizable
    /// as before. Full screen is the exception: the window cannot change size
    /// there, so the grid is resized instead.
    private func applyScrollbarVisibility() {
        let show = Settings.verticalScrollbar
        guard let window, gridTrailingConstraint != nil,
              show != isScrollbarVisible else { return }
        isScrollbarVisible = show
        let inset = trailingInset

        if window.styleMask.contains(.fullScreen) {
            gridTrailingConstraint.constant = inset
            scroller.isHidden = !show
            scroller.alphaValue = show ? 1 : 0
            window.contentView?.layoutSubtreeIfNeeded()
            resizeGridToFitWindow()
            return
        }

        // A toggle arriving mid-animation supersedes the one in flight: drop
        // its hold, and stamp a generation so its completion — which carries a
        // now-stale `show` — leaves the state this pass is establishing alone.
        scrollbarWidthHold?.isActive = false
        scrollbarAnimation &+= 1
        let animation = scrollbarAnimation

        let holdGridWidth = gridView.widthAnchor.constraint(
            equalToConstant: gridView.frame.width)
        holdGridWidth.priority = .required
        holdGridWidth.isActive = true
        scrollbarWidthHold = holdGridWidth
        isTogglingScrollbar = true

        // Fade in from nothing; a fade out keeps drawing until it is done, so
        // the bar is only hidden in the completion handler.
        if show {
            scroller.alphaValue = 0
            scroller.isHidden = false
        }

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            gridTrailingConstraint.animator().constant = inset
            scroller.animator().alphaValue = show ? 1 : 0
        } completionHandler: { [weak self] in
            // AppKit runs the completion handler on the main thread, but does
            // not type it as main-actor isolated.
            MainActor.assumeIsolated {
                guard let self, animation == self.scrollbarAnimation else {
                    return
                }
                self.scrollbarWidthHold?.isActive = false
                self.scrollbarWidthHold = nil
                self.scroller.isHidden = !show
                self.isTogglingScrollbar = false
                self.saveFrame()
            }
        }
    }

    /// Resizes the Neovim grid to the largest one the window now fits. Used
    /// where the layout changed under a window that cannot itself resize — in
    /// full screen — or that keeps its size across a backing scale change,
    /// rather than the usual way round.
    private func resizeGridToFitWindow() {
        guard isReady || startupInputVisible else { return }
        let size = gridView.desiredGridSize
        guard size.width >= 1, size.height >= 1, size != lastGridSize else { return }
        lastGridSize = size
        if !isReady { startupResizePending = true }
        enqueue(.resize(width: size.width, height: size.height))
    }

    /// Applies one progress report from Neovim.
    ///
    /// A completed task's percentage is held for a moment before the bar falls
    /// back to whatever is still running, so a task that starts and finishes
    /// between two reports is still seen rather than flashing past. The hold is
    /// generation-checked: any report arriving during it wins, and the stale
    /// fallback is dropped.
    private func applyProgress(_ update: ProgressUpdate) {
        progressGeneration &+= 1
        progressPercent = update.percent
        updateProgressIndicator()
        guard update.isCompletion else { return }

        let generation = progressGeneration
        progressHoldTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.progressGeneration == generation else { return }
            let percent = await self.process?.progressPercent() ?? nil
            guard self.progressGeneration == generation else { return }
            self.progressPercent = percent
            self.updateProgressIndicator()
        }
    }

    /// Pushes the current progress into the bar, hiding it when there is
    /// nothing to show or the setting is off.
    private func updateProgressIndicator() {
        guard Settings.progressBar, let percent = progressPercent else {
            progressIndicator.setVisible(false)
            return
        }
        progressIndicator.setProgress(Double(percent))
        progressIndicator.setVisible(true)
    }

    /// Scrolls the window so `line` (one-based) is its top line, in response to
    /// the scrollbar being dragged or clicked.
    private func scrollToLine(_ line: Int) {
        enqueue(.scrollToLine(line))
    }

    /// Tints the content background with Neovim's default background color so
    /// the grid margins match the editor. Only acts on a change, unless
    /// `force` is set because title-bar transparency changed the tinted area.
    private func applyBackground(_ color: RGBColor, force: Bool = false) {
        guard color != lastBackground || force else { return }
        lastBackground = color

        // In the color space the grid's own drawing interprets these same
        // components in. `CGColor(red:green:blue:alpha:)` would build the
        // color in Generic RGB instead, so the margins and the title bar would
        // render a visibly different color from the grid they surround.
        window?.contentView?.layer?.backgroundColor = color.nsColor(
            p3Colors: renderManager.p3Colors).cgColor
    }

    /// Applies the selected editor-window appearance. A nil appearance lets
    /// this window inherit AppKit's current system appearance.
    private func applyWindowAppearance() {
        let name = editorAppearanceName(
            mode: Settings.appearanceMode,
            neovimBackgroundOption: neovimBackgroundOption)
        window?.appearance = name.flatMap { NSAppearance(named: $0) }
    }

    private var effectiveOSAppearance: OSAppearance {
        osAppearance(
            gridView.effectiveAppearance,
            increasedContrast: NSWorkspace.shared
                .accessibilityDisplayShouldIncreaseContrast)
    }

    private func effectiveAppearanceDidChange() {
        if appearancePublishingReady { enqueue(.osAppearance(effectiveOSAppearance)) }
    }

    /// Rebuilds font and row metrics when a Neovim font option changes.
    private func applyFontOptions(guifont: String, guifontwide: String,
                                  linespace: Int) {
        var resolvedGuifont = guifont
        if guifont == "*" {
            resolvedGuifont = currentGuifont
            handleGuifontWildcard()
        } else {
            fontPanelShownForWildcard = false
        }

        let primaryChanged = resolvedGuifont != currentGuifont
        let wideChanged = guifontwide != currentGuifontwide
        let spacingChanged = linespace != currentLinespace
        guard primaryChanged || wideChanged || spacingChanged else { return }

        currentGuifont = resolvedGuifont
        currentGuifontwide = guifontwide
        currentLinespace = linespace

        if !primaryChanged, !wideChanged,
           let font = gridView.fontFamily {
            setFont(font)
            return
        }
        guard let window else { return }

        let descriptor: CTFontDescriptor
        let size: CGFloat
        if !primaryChanged, let current = gridView.fontFamily {
            descriptor = CTFontCopyFontDescriptor(current.regular)
            size = current.unscaledSize
        } else {
            (descriptor, size) = resolveFont(resolvedGuifont)
        }
        let wide = resolveWideFont(guifontwide, defaultSize: size)
        let font = renderManager.fontManager.family(
            descriptor: descriptor, size: size,
            scaleFactor: window.backingScaleFactor,
            wideDescriptor: wide?.0, wideSize: wide?.1)
        setFont(font)
        if window.isMainWindow {
            updateFontManagerSelection()
        }
    }

    /// Handles one `guifont=*` episode and restores the concrete option value.
    private func handleGuifontWildcard() {
        guard !fontPanelShownForWildcard else { return }
        fontPanelShownForWildcard = true
        pendingFontPanelPresentation = true
        enqueue(.setGlobalOption(name: "guifont", value: currentGuifont))
        presentPendingFontPanel()
    }

    /// Opens the modeless panel only after its editor window is on screen.
    private func presentPendingFontPanel() {
        guard pendingFontPanelPresentation, hasShownWindow else { return }
        pendingFontPanelPresentation = false
        updateFontManagerSelection()
        NSFontManager.shared.orderFrontFontPanel(self)
    }

    /// Returns the active regular face at its user-facing, unscaled point size.
    private func currentPanelFont() -> NSFont? {
        guard let family = gridView.fontFamily else { return nil }
        let descriptor = CTFontCopyFontDescriptor(family.regular)
        return NSFont(descriptor: descriptor as NSFontDescriptor,
                      size: family.unscaledSize)
    }

    /// Seeds the process-wide font manager from this window's current font.
    private func updateFontManagerSelection() {
        guard let font = currentPanelFont() else { return }
        fontPanelFont = font
        NSFontManager.shared.setSelectedFont(font, isMultiple: false)
    }

    /// Receives changes from the modeless system font panel. Neovim remains
    /// authoritative: the selected value is applied when `option_set` returns.
    func changeFont(_ sender: NSFontManager?) {
        guard let manager = sender, let oldFont = fontPanelFont
        else { return }
        let font = manager.convert(oldFont)
        guard let spec = guifontSpec(fontName: font.fontName,
                                     pointSize: font.pointSize)
        else { return }
        fontPanelFont = font
        enqueue(.setGlobalOption(name: "guifont", value: spec))
    }

    func validModesForFontPanel(
        _ fontPanel: NSFontPanel
    ) -> NSFontPanel.ModeMask {
        [.collection, .face, .size]
    }

    /// Resolves a `guifont` list to a descriptor and size: the first installed
    /// face wins. When the list is non-empty but none of its fonts exist, the
    /// error is reported to Neovim and the default monospaced font is used at
    /// the default size. An empty list quietly uses the default.
    private func resolveFont(_ guifont: String) -> (CTFontDescriptor, CGFloat) {
        let fonts = parseGuifont(guifont, defaultSize: defaultFontSize)
        for entry in fonts {
            if let descriptor = FontManager.makeDescriptor(entry.name) {
                return (descriptor, entry.size)
            }
        }
        if !fonts.isEmpty {
            enqueue(.errorWriteln("Error: Invalid font(s): guifont=\(guifont)"))
        }
        return (FontManager.defaultDescriptor(), defaultFontSize)
    }

    /// Resolves the optional double-width font. An empty value retains
    /// CoreText's automatic fallback from the primary face.
    private func resolveWideFont(
        _ guifontwide: String, defaultSize: CGFloat
    ) -> (CTFontDescriptor, CGFloat)? {
        let fonts = parseGuifont(guifontwide, defaultSize: defaultSize)
        for entry in fonts {
            if let descriptor = FontManager.makeDescriptor(entry.name) {
                return (descriptor, entry.size)
            }
        }
        if !fonts.isEmpty {
            enqueue(.errorWriteln(
                "Error: Invalid font(s): guifontwide=\(guifontwide)"))
        }
        return nil
    }

    /// Applies a new font: the grid keeps its size in cells while the window's
    /// pixel size, resize increment, and minimum-size constraints are recomputed
    /// from the new cell size. With `keepingWindowSize`, or in full screen,
    /// where the window cannot resize, the grid refits the window instead.
    /// Until the grid can be resized, the window is fitted to `lastGridSize`,
    /// the size Neovim attaches with.
    private func setFont(_ font: FontFamily, keepingWindowSize: Bool = false) {
        gridView.setFont(font, lineSpace: currentLinespace)
        let cell = gridView.cellSize
        window?.resizeIncrements = cell
        gridMinWidthConstraint?.constant = cell.width * CGFloat(minGridColumns)
        gridMinHeightConstraint?.constant = cell.height * CGFloat(minGridRows)
        let canResizeGrid = isReady || startupInputVisible
        let fullScreen = window?.styleMask.contains(.fullScreen) == true
        if canResizeGrid, fullScreen || keepingWindowSize {
            resizeGridToFitWindow()
        } else {
            resizeWindow(in: window?.screen)
        }
        saveFrame()
    }

    /// Rebuilds the font when the window's backing scale changes, as when it
    /// moves to a display with another scale. Once the grid can be resized,
    /// the window keeps its size, so a drag between displays is not resized
    /// or clamped partway through. Before that, `setFont` fits the window to
    /// `lastGridSize`, the size Neovim attaches with.
    private func backingScaleDidChange() {
        guard let window, let font = gridView.fontFamily,
              font.scaleFactor != window.backingScaleFactor else { return }
        let rescaled = renderManager.fontManager.resized(
            font, size: font.unscaledSize,
            scaleFactor: window.backingScaleFactor)
        setFont(rescaled, keepingWindowSize: true)
    }

    /// Returns the zoom result, or nil when it crosses the inclusive 6–72
    /// point range.
    nonisolated static func zoomedFontSize(_ current: CGFloat,
                                           delta: CGFloat) -> CGFloat? {
        let size = current + delta
        return size >= 6 && size <= 72 ? size : nil
    }

    private func performZoom(_ delta: CGFloat) {
        guard let window, let font = gridView.fontFamily else { return }
        guard let size = Self.zoomedFontSize(font.unscaledSize, delta: delta) else {
            NSSound.beep()
            return
        }
        let name = CTFontCopyPostScriptName(font.regular) as String
        guard let spec = guifontSpec(fontName: name, pointSize: size) else {
            return
        }

        let resized = renderManager.fontManager.resized(
            font, size: size, scaleFactor: window.backingScaleFactor)
        setFont(resized)
        updateFontManagerSelection()
        enqueue(.setGlobalOption(name: "guifont", value: spec))
    }

    @IBAction func zoomIn(_ sender: Any?) { performZoom(1) }

    @IBAction func zoomOut(_ sender: Any?) { performZoom(-1) }

    // MARK: - Window delegate

    // The window is authoritative for size: when it resizes, resize the Neovim
    // grid to the largest whole-cell grid that fits. `resizeIncrements` keeps the
    // drag advancing in whole cells so the grid stays in step with the drawable.
    func windowDidResize(_ notification: Notification) {
        // A scrollbar animation resizes the window around a grid that is being
        // held at its current size, so there is nothing to forward.
        guard (isReady || startupInputVisible), !isTogglingScrollbar else {
            return
        }
        let size = gridView.desiredGridSize
        // Show the grid size in the title bar while a live resize is in progress;
        // the real title is restored when the resize ends.
        if liveResizeDepth > 0 {
            window?.title = String(localized: "\(size.width) × \(size.height)")
        }
        guard size.width >= 1, size.height >= 1, size != lastGridSize else { return }
        lastGridSize = size
        if !isReady { startupResizePending = true }
        enqueue(.resize(width: size.width, height: size.height))
        if liveResizeDepth == 0 { saveFrame() }
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        liveResizeDepth += 1
    }

    // A whole-cell resize can still leave a sub-cell strip when the cell size
    // is fractional in points. Once Neovim has caught up to the final size,
    // snap the window content to the grid exactly so no partial cell (drawn as
    // the clear color) remains.
    func windowDidEndLiveResize(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.liveResizeDepth = max(0, self.liveResizeDepth - 1)
            guard self.liveResizeDepth == 0 else { return }
            self.snapWindowToGrid()
            self.window?.title = self.displayedTitle
            self.saveFrame()
        }
    }

    /// Snaps the window so the grid view is exactly its grid's size, trimming
    /// any sub-cell strip a fractional cell size left after a resize.
    private func snapWindowToGrid() {
        guard isReady || startupInputVisible,
              !startupResizePending, let window else { return }
        let desired = gridView.desiredFrameSize
        guard desired.width > 0, desired.height > 0,
              gridView.frame.size != desired else { return }
        let (horizontalInsets, topInset) = gridInsets
        window.setContentSize(NSSize(width: desired.width + horizontalInsets,
                                     height: desired.height + topInset))
    }

    func windowDidBecomeKey(_ notification: Notification) {
        enqueue(.focus(true))
        window?.makeFirstResponder(gridView)
        gridView.setActive()
    }

    func windowDidBecomeMain(_ notification: Notification) {
        updateFontManagerSelection()
    }

    func windowDidResignKey(_ notification: Notification) {
        enqueue(.focus(false))
        // A search another app makes before Neovim answers is newer, so it
        // is kept, and this one counts as exchanged all the same.
        let changeCount = NSPasteboard(name: .find).changeCount
        enqueue(.shareSearch { [weak self] pattern in
            guard NSPasteboard(name: .find).changeCount == changeCount
            else { return }
            self?.findPasteboardChangeCount = FindPasteboard.write(pattern)
        })
        gridView.setInactive()
    }

    func windowDidMove(_ notification: Notification) {
        scheduleFrameSave()
    }

    // The red close button means the same thing as Close Window, so it is
    // answered the same way: refuse the immediate close, ask about each
    // modified buffer, then quit Neovim. The window closes when its Neovim
    // exits and the grid stream ends (see `handleDisconnect`), which does not
    // route back through here.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // With no Neovim to ask — it never started — there is nothing to
        // prompt about and nothing to quit, so the close proceeds.
        guard process != nil else { return true }
        closeWindow(sender)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        // The window is gone, so it counts as exited for any termination drain
        // holding a reference to it.
        hasExited = true
        // The render task holds this controller weakly, so a start still in
        // progress might never report. Answer it now.
        resolveStartup(.failed(String(localized:
            "The window closed before Neovim started.")))
        cliResponseChannel?.closed()
        cliResponseChannel = nil
        saveFrame()
        coordinator?.deregister(self)
        commandsContinuation.finish()
        renderTask?.cancel()
        inputTask?.cancel()
        documentStateTask?.cancel()
        backgroundOptionTask?.cancel()
        progressTask?.cancel()
        recentFileTask?.cancel()
        bellTask?.cancel()
        progressHoldTask?.cancel()
        settingsTask?.cancel()
        accessibilityDisplayTask?.cancel()
        frameSaveTask?.cancel()
        startupTimeoutTask?.cancel()
        hiddenWindowBackstopTask?.cancel()
        // Close the transport so this window's Neovim does not outlive it.
        let process = self.process
        Task { await process?.disconnect() }
    }
}
