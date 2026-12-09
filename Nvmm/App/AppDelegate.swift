//
//  Nvmm
//  AppDelegate.swift
//

import Cocoa
import os
import Sparkle

@main
final class AppDelegate: NSObject, NSApplicationDelegate {

    private let renderManager: RenderContextManager = {
        var options = RenderContextOptions()
        options.p3Colors = Settings.useP3ColorSpace
        return RenderContextManager(options: options)
    }()
    private let terminationCoordinator = TerminationCoordinator()
    private var controlServer: ControlServer?
    private lazy var helpSearchController = HelpSearchController(
        tagsURL: NeovimBundle.helpTagsURL
    ) { [weak self] topic in
        self?.openHelp(topic)
    }

    // True when the process is a test host rather than the interactive app.
    // A test host must not take the interactive launch path: it holds no
    // windows of its own, and the test runner ends it without a quit, so
    // anything it starts outlives it.
    private static let isTestHost = ProcessInfo.processInfo
        .environment["XCTestConfigurationFilePath"] != nil
    // Set when the helper's launch marker is present, and cleared by the first
    // control request. AppKit's untitled window is suppressed while it is true
    // so the request's own window is the only one.
    private var awaitingInitialCLIRequest =
        ProcessInfo.processInfo.arguments.contains("--nvmm-client")

    // True while a termination check is awaiting Neovim; a second quit request
    // in that window is answered with `.terminateLater` so the in-flight check's
    // reply is the one that decides, rather than starting an overlapping drain.
    private var terminationInFlight = false

    // True while a Close All Windows request is draining, so a repeated
    // invocation does not start an overlapping close.
    private var closeAllInFlight = false

    // The settings window, created the first time it is asked for and kept so
    // it reopens where it was.
    private var settingsWindow: SettingsWindowController?

    // Checks for updates and installs them. It is started after launch, but
    // never in a test host.
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)

    // Defaults are registered before launching, so the first window to read a
    // setting sees the registered value rather than a bare `false`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        NSApp.registerUserInterfaceItemSearchHandler(helpSearchController)
        NSApp.registerServicesMenuSendTypes([.string], returnTypes: [.string])
        NSApp.servicesProvider = self
        // A test host must not serve the CLI endpoint. It shares the endpoint
        // path with an interactive build, so whichever binds second runs
        // without a control channel; and the socket would outlive the host.
        guard !Self.isTestHost else { return }
        do {
            controlServer = try ControlServer {
                [weak self] request, input, channel in
                self?.handleCLIRequest(request, input: input, channel: channel)
            }
        } catch let error as CLIError {
            Log.control.error("Control server unavailable: \(error.message)")
        } catch {
            Log.control.error("Control server unavailable: \(error)")
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Startup wiring checks: confirm the two integration points the rest of
        // the app depends on — the utf8proc bridge and the bundled nvim binary.
        logUTF8ProcVersion()
        logBundledNeovim()
        titleNewDocumentItem()
        let changes = NotificationCenter.default.notifications(
            named: UserDefaults.didChangeNotification)
        Task { [weak self] in
            for await _ in changes { self?.titleNewDocumentItem() }
        }
        if !Self.isTestHost { updaterController.startUpdater() }
        if awaitingInitialCLIRequest {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(10))
                self?.recoverAbandonedCLILaunch()
            }
        }
    }

    // MARK: - Windows

    /// The live editor windows, oldest first.
    private var windows: [WindowController] {
        terminationCoordinator.liveSessions.compactMap { $0 as? WindowController }
    }

    /// The frontmost editor window, if one is in the responder chain. New
    /// windows cascade from it so they do not land on top of it.
    private var frontmostWindow: WindowController? {
        NSApp.keyWindow?.windowController as? WindowController
            ?? NSApp.mainWindow?.windowController as? WindowController
    }

    /// Creates a window, registers it, and starts its Neovim on `files`.
    ///
    /// The coordinator owns the window for its lifetime; it deregisters itself
    /// when it closes. The window shows itself once Neovim's first grid is
    /// ready, so its first paint is the intro screen rather than a blank frame.
    @discardableResult
    private func openWindow(files: [String] = [],
                            directory: String? = nil,
                            arguments: [String] = []) -> WindowController {
        let controller = makeRegisteredController()
        controller.start(files: files, directory: directory,
                         arguments: arguments)
        return controller
    }

    /// Creates a window, cascaded from the frontmost one, and registers it
    /// with the coordinator, but does not start it. The caller chooses how it
    /// reaches Neovim — `start(files:directory:)` to spawn,
    /// `start(connectingTo:)` to connect to a running server.
    private func makeRegisteredController(
        cascadingFrom source: WindowController? = nil
    ) -> WindowController {
        let controller = WindowController(
            renderManager: renderManager,
            coordinator: terminationCoordinator,
            cascadingFrom: source ?? frontmostWindow)
        terminationCoordinator.register(controller)
        return controller
    }

    // MARK: - File menu (no editor window in the responder chain)

    /// New Tab (New Buffer), with no window in the responder chain. A
    /// miniaturized window is still a window to make a document in, so the
    /// oldest one that has shown itself is restored and used. Only with no
    /// window at all is a new window the answer.
    @IBAction func newDocument(_ sender: Any?) {
        guard let controller = windows.first(where: { !$0.isAwaitingFirstShow })
        else {
            // A window still waiting for its first grid is one on its way,
            // so it is left to show itself rather than forced on screen.
            if windows.isEmpty { openWindow() }
            return
        }
        controller.window?.deminiaturize(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        controller.newDocument(sender)
    }

    /// Names the File menu's New item for what it makes, a buffer or a tab,
    /// following the setting. Kept current as the setting changes, not only
    /// when the menu opens, since Help's menu search shows the title too.
    private func titleNewDocumentItem() {
        guard let item = NSApp.mainMenu?.items.lazy
                .compactMap({ $0.submenu })
                .compactMap({ $0.items.first {
                    $0.action == #selector(self.newDocument(_:)) } })
                .first
        else { return }
        let title = Settings.openFilesInBuffers
            ? String(localized: "New Buffer") : String(localized: "New Tab")
        if item.title != title { item.title = title }
    }

    /// New Window. Always a new window, so it is only implemented here.
    @IBAction func newWindow(_ sender: Any?) {
        openWindow()
    }

    /// Connect to Running Neovim…: prompts for the address of a Neovim server
    /// and opens a window attached to it, rather than spawning a new Neovim.
    @IBAction func connectToRunningNvim(_ sender: Any?) {
        guard let address = promptForServerAddress() else { return }
        makeRegisteredController().start(connectingTo: address)
    }

    /// Asks for a Neovim server address, returning it trimmed, or nil if the
    /// user cancelled or left it empty.
    private func promptForServerAddress() -> String? {
        let alert = NSAlert()
        alert.messageText = String(localized: "Connect to Running Neovim")
        alert.informativeText = String(localized:
            "Enter a Neovim server address: a Unix socket path or host:port.")
        alert.addButton(withTitle: String(localized: "Connect"))
        alert.addButton(withTitle: String(localized: "Cancel"))

        // The field is 3 lines tall to accommodate a long socket path.
        let field = PasteTrimmingTextField(
            frame: NSRect(x: 0, y: 0, width: 320, height: 0))
        let font = field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let lineHeight = NSLayoutManager().defaultLineHeight(for: font)
        field.frame.size.height = ceil(field.fittingSize.height + 2 * lineHeight)
        field.maximumNumberOfLines = 3
        field.placeholderString = "/tmp/nvim.sock or localhost:6666"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let address = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return address.isEmpty ? nil : address
    }

    /// Open…, with no window to open into: the files open in a new window,
    /// where nvim's own arguments place them in tabs or buffers.
    @IBAction func openDocument(_ sender: Any?) {
        let paths = WindowController.runOpenPanel()
        guard !paths.isEmpty else { return }
        openWindow(files: paths)
    }

    // MARK: - Opening files from outside the app

    /// The CLI's socket request is authoritative when its private launch marker
    /// is present, so AppKit must not race it with an empty window.
    ///
    /// A test host declines outright. Its window would run a Neovim under the
    /// configuration of whoever is running the tests, and the test runner ends
    /// the host without a quit, leaving that Neovim behind.
    func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {
        !awaitingInitialCLIRequest && !Self.isTestHost
    }

    /// Recovers from a launch whose control request never arrived — the helper
    /// was interrupted between launching the app and connecting. Without this
    /// the app keeps running with no window, and nothing asks it for one until
    /// the next reopen.
    private func recoverAbandonedCLILaunch() {
        guard awaitingInitialCLIRequest else { return }
        awaitingInitialCLIRequest = false
        if windows.isEmpty { openWindow() }
    }

    /// Opens an empty window when AppKit asks for one and none is already live.
    ///
    /// A debug launch can deliver its activation/reopen and normal launch
    /// requests in either order. Both may ask for an untitled window, so this
    /// callback must be idempotent. The New Window and New Tab menu actions
    /// bypass it.
    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        if windows.isEmpty { openWindow() }
        return true
    }

    /// Whether a reopen — a Dock click, or an activation arriving from another
    /// app — should get AppKit's default handling.
    ///
    /// A window waits for Neovim's first grid before showing itself, so the app
    /// holds no visible window while one is starting. AppKit answers a reopen in
    /// that state by opening an untitled file, which would make the window
    /// already on its way a second one. Declining leaves it to show itself.
    /// Every other case takes the default: with no window at all a reopen should
    /// open one, and windows that are merely minimized should be restored.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows: Bool) -> Bool {
        !windows.contains(where: \.isAwaitingFirstShow)
    }

    /// Opens files handed over by the Finder, the `open` tool, or a service,
    /// and `nvmm://open` links (see `OpenLink`), each to its own file.
    ///
    /// With no window running, the files are passed to a new Neovim as
    /// arguments. Otherwise they are opened over RPC into whichever existing
    /// window suits them best.
    ///
    /// A link's alert waits in a task: a modal alert here would hold up the
    /// event that brought the link and, on a cold launch, the launch itself.
    func application(_ application: NSApplication, open urls: [URL]) {
        openApplicationPaths(urls.filter(\.isFileURL).map(\.path))
        for url in urls where !url.isFileURL {
            guard let link = OpenLink(url) else {
                Task { self.presentUnopenableLink(url) }
                continue
            }
            guard link.isDownloaded else {
                openApplicationPaths([link.path], command: link.cursorCommand)
                continue
            }
            Task {
                guard self.confirmOpeningDownload(link.path) else { return }
                self.openApplicationPaths([link.path],
                                          command: link.cursorCommand)
            }
        }
    }

    /// Asks before a link opens a downloaded file. A link can come from any
    /// web page, and opening a file can run the plugins and language servers
    /// the user's Neovim starts for it.
    private func confirmOpeningDownload(_ path: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        let name = (path as NSString).lastPathComponent
        alert.messageText = String(localized: "Open “\(name)” from a Link?")
        alert.informativeText = String(localized: """
            \(path)

            This was downloaded from the internet. Opening it can run the \
            plugins and language servers your Neovim starts for it.
            """)
        alert.addButton(withTitle: String(localized: "Open"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Reports a link that names nothing Nvmm can open.
    private func presentUnopenableLink(_ url: URL) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Could Not Open Link")
        alert.informativeText = String(localized: """
            \(url.absoluteString)

            A link must name an existing file or folder on this Mac, as in \
            nvmm://open?url=file:///etc/profile&line=20.
            """)
        alert.runModal()
    }

    /// Handles a standard Open Recent selection in this non-NSDocument app.
    func application(_ sender: NSApplication,
                     openFile filename: String) -> Bool {
        guard !filename.isEmpty else { return false }
        openApplicationPaths([filename])
        return true
    }

    /// Applies one policy to Open Recent, Finder, `open`, services, and
    /// links. `command` is an Ex command run once the paths are open.
    ///
    /// A window still starting is passed over, since its Neovim drops what
    /// it is sent until it is ready.
    private func openApplicationPaths(_ paths: [String],
                                      command: String? = nil) {
        guard !paths.isEmpty else { return }
        let candidates = windows.filter(\.canOpen)
        if candidates.isEmpty {
            openWindow(files: paths,
                       arguments: command.map { ["-c", $0] } ?? [])
            return
        }
        Task {
            await self.bestWindow(for: paths, among: candidates)?
                .open(paths: paths, command: command)
        }
    }

    /// The window best suited to opening `paths`: the one with the most of them
    /// already open, since that is where the user has been working with these
    /// files. Windows are asked in parallel and slow answers are simply missing
    /// from the tally rather than holding the open up.
    ///
    /// With no window ahead on that count, the frontmost window takes them, and
    /// failing that the oldest.
    private func bestWindow(for paths: [String],
                            among candidates: [WindowController]) async -> WindowController? {
        guard !candidates.isEmpty else { return nil }

        // The processes are actors, so the queries can be handed to a task
        // group and run concurrently; the windows that own them cannot.
        let processes = candidates.map(\.process)
        let counts = await withTaskGroup(of: (Int, Int?).self) { group in
            for (index, process) in processes.enumerated() {
                group.addTask { (index, await process?.openCount(paths)) }
            }
            var counts: [Int: Int] = [:]
            for await (index, count) in group { counts[index] = count }
            return counts
        }

        var best: WindowController?
        var mostOpen = 0
        for (index, controller) in candidates.enumerated() {
            guard let count = counts[index], count > mostOpen else { continue }
            mostOpen = count
            best = controller
        }
        return best ?? candidates.first { $0 === frontmostWindow }
            ?? candidates.first
    }

    // MARK: - Services

    /// New Nvmm Buffer With Selection: the text opens in the frontmost
    /// window as New would make a document. When none can take it now, it
    /// waits for a window that is still starting, or for a new one.
    @objc func newBufferWithSelection(
        _ pboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let text = pboard.string(forType: .string), !text.isEmpty
        else { return }
        // Refused here too, so it opens no window only to be refused there.
        guard text.utf8.count <= serviceTextMaximumBytes else {
            return NSSound.beep()
        }
        // Another app is active, and an inactive app may have no key or
        // main window, so the frontmost is found by window order.
        let frontmost = NSApp.orderedWindows.lazy
            .compactMap { $0.windowController as? WindowController }
            .first(where: \.canOpen)
        NSApp.activate(ignoringOtherApps: true)
        if let controller = frontmost ?? windows.first(where: \.canOpen) {
            return controller.newDocument(text: text)
        }
        let controller = windows.first(where: \.isStarting) ?? openWindow()
        controller.pendingDocumentTexts.append(text)
    }

    /// New Nvmm Window Here: a window whose Neovim starts in the folder, or
    /// in the folder holding the file.
    @objc func newWindowHere(
        _ pboard: NSPasteboard, userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        guard let url = pboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true])?.first as? URL
        else { return }
        let isFolder = (try? url.resolvingSymlinksInPath()
            .resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        NSApp.activate(ignoringOtherApps: true)
        openWindow(directory: isFolder
                   ? url.path : url.deletingLastPathComponent().path)
    }

    // MARK: - Command-line helper

    /// `input` comes only with a request that needs a new window.
    private func handleCLIRequest(_ request: CLIRequest,
                                  input: StandardInput?,
                                  channel: CLIResponseChannel) {
        // The request is now synchronously registering any window it needs, so
        // the cold-start guard must not suppress a later Dock reopen.
        awaitingInitialCLIRequest = false
        // A warm helper request bypasses LaunchServices. The cooperative
        // `activate()` API does not guarantee activation when the terminal is
        // active, so explicitly take activation for this user-initiated open.
        NSApp.activate(ignoringOtherApps: true)
        let candidates = windows
        if candidates.isEmpty || request.needsNewWindow {
            openCLIWindow(request, input: input, channel: channel,
                          cascadingFrom: candidates.last)
            return
        }
        guard !request.files.isEmpty else {
            let controller = frontmostWindow.flatMap {
                $0.hasExited ? nil : $0
            } ?? candidates.first { !$0.hasExited }
            guard let controller else {
                openCLIWindow(
                    request, channel: channel,
                    cascadingFrom: candidates.last { !$0.hasExited })
                return
            }
            if !controller.isAwaitingFirstShow {
                controller.window?.deminiaturize(nil)
                controller.window?.makeKeyAndOrderFront(nil)
            }
            channel.accepted(wait: false)
            return
        }

        // A window still starting is passed over; see `openApplicationPaths`.
        let paths = request.absoluteFiles
        let ready = candidates.filter(\.canOpen)
        Task { @MainActor in
            if let controller = await self.bestWindow(for: paths,
                                                      among: ready),
               controller.canOpen {
                controller.open(paths: paths)
                channel.accepted(wait: false)
            } else {
                self.openCLIWindow(
                    request, channel: channel,
                    cascadingFrom: candidates.last { !$0.hasExited })
            }
        }
    }

    private func openCLIWindow(_ request: CLIRequest,
                               input: StandardInput? = nil,
                               channel: CLIResponseChannel,
                               cascadingFrom source: WindowController?) {
        let controller = makeRegisteredController(cascadingFrom: source)
        if request.wait { controller.setCLIResponseChannel(channel) }
        // A failure inside start() shows a modal alert before start()
        // returns, so the reply must be registered first.
        controller.start(files: request.files,
                         directory: request.workingDirectory,
                         arguments: request.arguments,
                         environment: request.environment,
                         standardInput: input) { outcome in
            switch outcome {
            case .started:
                channel.accepted(wait: request.wait)
            case .failed(let message):
                channel.error(message)
            }
        }
    }

    func applicationShouldTerminate(
        _ sender: NSApplication) -> NSApplication.TerminateReply {
        // A second quit while a check or drain is already running defers to it.
        if terminationInFlight { return .terminateLater }
        // No windows left: terminate at once.
        if terminationCoordinator.isEmpty { return .terminateNow }
        terminationInFlight = true
        Task {
            let exited = await self.drainForQuit()
            self.terminationInFlight = false
            sender.reply(toApplicationShouldTerminate: exited)
        }
        return .terminateLater
    }

    /// Whether closing the last window quits the app. Read on each close, so
    /// changing the setting takes effect from the next one.
    ///
    /// AppKit asks even while the settings panel is open, since a panel does
    /// not count as a window here. Quitting then would take away the panel
    /// the user is working in — for instance to fix a Neovim path that just
    /// failed the only editor window — so the app stays while it is visible.
    ///
    /// It also stays for a window that is starting, not yet on screen:
    /// closing a link's alert asks this just after one starts.
    func applicationShouldTerminateAfterLastWindowClosed(
        _ sender: NSApplication) -> Bool {
        Settings.terminateAfterLastWindow
            && settingsWindow?.window?.isVisible != true
            && !windows.contains(where: \.isAwaitingFirstShow)
    }

    func applicationWillTerminate(_ notification: Notification) {
        controlServer?.stop()
    }

    /// Quits every window, confirming discarded changes first and confirming
    /// process termination separately if an orderly quit times out. A window
    /// whose Neovim is blocked awaiting input defers the whole quit and is
    /// brought to the front with the report sheeted on it.
    private func drainForQuit() async -> Bool {
        await terminationCoordinator.requestApplicationQuit {
            confirmDiscard(
                message: String(localized: "Quit without saving?"),
                informative: String(localized:
                    "There are modified buffers. If you quit now all changes will be lost."),
                confirmTitle: String(localized: "Quit"))
        } confirmForceTermination: {
            confirmForceTermination()
        }
    }

    // MARK: - Settings

    /// Shows the settings window, which edits the defaults in place.
    @IBAction func showSettings(_ sender: Any?) {
        if settingsWindow == nil {
            settingsWindow = SettingsWindowController(
                updater: updaterController.updater)
        }
        settingsWindow?.showWindow(sender)
    }

    /// Closes every window, prompting first (app-modal) if any have unsaved
    /// buffers. Unlike Quit, the app keeps running once the windows close.
    @IBAction func closeAllWindows(_ sender: Any?) {
        if closeAllInFlight { return }
        closeAllInFlight = true
        Task {
            defer { self.closeAllInFlight = false }
            if let session = await terminationCoordinator.firstAwaitingInput() {
                await session.presentAwaitingInputReport()
                return
            }
            if await terminationCoordinator.anyUnsavedBuffers() {
                guard confirmDiscard(
                    message: String(localized: "Close all windows without saving?"),
                    informative: String(localized:
                        "There are modified buffers. If you close all windows now all changes will be lost."),
                    confirmTitle: String(localized:
                        "Close All Windows")) else { return }
                _ = await terminationCoordinator.requestQuitAll(force: true)
            } else {
                _ = await terminationCoordinator.requestQuitAll(force: false)
            }
        }
    }

    /// Shows an app-modal warning alert with a destructive confirm button and
    /// a Cancel button. Returns true if the user chose to proceed.
    private func confirmDiscard(message: String, informative: String,
                                confirmTitle: String) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = informative
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Warns before terminating Neovim processes that did not quit normally.
    private func confirmForceTermination() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = String(localized: "Neovim Is Not Responding")
        alert.informativeText = String(
            localized:"Force Quit will end the remaining editor sessions. Any unsaved changes will be lost.")
        alert.addButton(withTitle: String(localized: "Force Quit"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Nvmm does not participate in AppKit state restoration, so it does not
    /// claim that restored application state is securely decoded.
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    private func logUTF8ProcVersion() {
        // Calls into the vendored C library through the bridging header.
        let version = String(cString: utf8proc_version())
        Log.app.info("utf8proc \(version, privacy: .public)")
    }

    private func logBundledNeovim() {
        if let path = NeovimBundle.executableURL?.path {
            Log.app.info("Bundled Neovim at \(path)")
        } else {
            Log.app.error("Bundled Neovim not found; run Scripts/download_nvim.sh")
        }
    }

    // MARK: - Updates

    @IBAction func checkForUpdates(_ sender: Any?) {
        updaterController.checkForUpdates(sender)
    }

    // MARK: - Help menu

    /// Opens a Help-menu result in the frontmost Neovim, or in a new window
    /// when the frontmost one cannot accept it.
    ///
    /// Topics come from the bundled Neovim's help tags, but any Neovim may
    /// receive them. One that lacks a topic reports it itself, which costs
    /// less than a separate window whose Neovim differs from the user's.
    private func openHelp(_ topic: String) {
        guard let controller = frontmostWindow,
              controller.canOpen else {
            openWindow(arguments: ["-c", "help \(topic)"])
            return
        }
        controller.openHelp(topic: topic)
    }

    @IBAction func showHomepage(_ sender: Any?) {
        let url = URL(string: "https://www.mowglii.com/nvmm")!
        NSWorkspace.shared.open(url)
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Disables Check for Updates… while the updater cannot start a check,
    /// such as when one is already in progress.
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(checkForUpdates(_:)) {
            return updaterController.updater.canCheckForUpdates
        }
        return true
    }
}
