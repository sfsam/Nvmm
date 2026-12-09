//
//  Nvmm
//  NeovimProcess.swift
//
//  The MessagePack-RPC transport to a single Neovim process.
//
//  `NeovimProcess` is an actor that owns the connection: the pending-request
//  map, the message-id counter, the outgoing encoder, and the streaming
//  decoder. Actor isolation serializes all of that in one isolation domain,
//  without an explicit queue or a lock around the response table.
//
//  `TransportIO` performs the byte-level I/O. It confines two dispatch sources
//  and their buffers to one serial queue and reports up to the actor as an
//  ordered stream of `Inbound` events (decoded on the actor). Reads run for the
//  life of the connection; the write source runs only while bytes are queued.
//
//  Requests are `async`: a checked continuation is stored under the message id
//  and resumed when the response arrives, is cancelled, or the transport
//  disconnects.
//

import Darwin
import Foundation
import os

nonisolated enum NeovimBackgroundOption: String, Sendable {
    case light
    case dark
}

/// A login shell that ended before it started Neovim: its path, how it
/// ended, and what it wrote to standard error.
nonisolated struct LaunchFailure: Sendable, Equatable {
    var path: String
    var termination: Spawn.Termination
    var standardError: String
}

// MARK: - Inbound events

/// One event delivered from the I/O queue to the actor, in wire order. A
/// terminal `disconnected` follows the last `data` so the actor drains decoded
/// messages before failing outstanding requests.
private nonisolated enum Inbound: Sendable {
    case data([UInt8])
    case disconnected(RPCTransportError)
}

// MARK: - Composition geometry

/// The current window's editable-text geometry, in zero-based grid coordinates.
/// `textCol`/`textWidth` exclude the gutters where a preedit must not displace
/// buffer cells; `rightToLeft` marks a `rightleft` window; `cellwidthOverrides`
/// carries the buffer's `getcellwidths()` entries; `spacingMarksWiden` is
/// whether this Neovim gives a spacing mark a cell of its own.
nonisolated struct CompositionGeometry: Sendable, Equatable {
    var windowID: Int32 = 0
    var textRow: Int32 = 0
    var textCol: Int32 = 0
    var textWidth: Int32 = 0
    var textHeight: Int32 = 0
    var rightToLeft = false
    var cellwidthOverrides: [CellwidthOverride] = []
    var spacingMarksWiden = false
}

/// Parses the `getCompositionGeometry` reply into normalized zero-based grid
/// coordinates, returning nil for any malformed or out-of-range shape.
///
/// Expected result array:
/// `[winid, winrow, wincol, width, height, textoff, rightleft, cellwidths,
/// spacingmarkswiden]`, with row/column values 1-based as the
/// Vimscript-facing APIs report them.
nonisolated func parseCompositionGeometry(_ result: MPValue) -> CompositionGeometry? {
    guard let values = result.arrayValue, values.count == 9,
          let windowID = values[0].integer?.signed,
          let winRow = values[1].integer?.signed,
          let winCol = values[2].integer?.signed,
          let width = values[3].integer?.signed,
          let textHeight = values[4].integer?.signed,
          let textOffset = values[5].integer?.signed,
          let rightToLeft = values[6].boolValue,
          let overrides = values[7].arrayValue,
          let spacingMarksWiden = values[8].boolValue
    else { return nil }

    let textRow = winRow - 1
    let windowColumn = winCol - 1
    guard windowID > 0, textRow >= 0, windowColumn >= 0, textHeight > 0,
          textOffset >= 0, width > textOffset else { return nil }

    var geometry = CompositionGeometry()
    geometry.windowID = Int32(truncatingIfNeeded: windowID)
    geometry.textRow = Int32(truncatingIfNeeded: textRow)
    geometry.textHeight = Int32(truncatingIfNeeded: textHeight)
    geometry.rightToLeft = rightToLeft
    geometry.spacingMarksWiden = spacingMarksWiden
    // LTR windows draw text after the left gutter/textoff; RTL windows start the
    // editable text at wincol with the offset on the opposite edge.
    let textColumn = rightToLeft ? windowColumn : windowColumn + textOffset
    geometry.textCol = Int32(truncatingIfNeeded: textColumn)
    geometry.textWidth = Int32(truncatingIfNeeded: width - textOffset)

    for item in overrides {
        guard let range = item.arrayValue, range.count == 3,
              let first = range[0].integer?.signed,
              let last = range[1].integer?.signed,
              let cellWidth = range[2].integer?.signed,
              first >= 0, last >= first, cellWidth == 1 || cellWidth == 2
        else { return nil }
        geometry.cellwidthOverrides.append(CellwidthOverride(
            first: Int32(truncatingIfNeeded: first),
            last: Int32(truncatingIfNeeded: last),
            width: Int32(truncatingIfNeeded: cellWidth)))
    }
    return geometry
}

// MARK: - Visual selection

/// A Visual-mode selection: its extent on the screen grid and the
/// selected text.
///
/// `start` and `end` are inclusive zero-based grid points, ordered so that
/// `start` comes first on screen regardless of which end the cursor is at.
nonisolated struct VisualSelection: Sendable, Equatable {
    var start = GridPoint(row: 0, column: 0)
    var end = GridPoint(row: 0, column: 0)
    var text = ""

    /// True if the point lies within the selection, treating it as a run of
    /// screen cells from `start` to `end`.
    func contains(_ point: GridPoint) -> Bool {
        if start.row == end.row {
            return point.row == start.row &&
                point.column >= start.column && point.column <= end.column
        }
        if point.row == start.row { return point.column >= start.column }
        if point.row == end.row { return point.column <= end.column }
        return point.row > start.row && point.row < end.row
    }
}

/// True for the mode short names that mean a Visual or Select selection.
private nonisolated func isVisualModeName(_ name: String) -> Bool {
    switch name {
    case "v", "V", "\u{16}", "vs", "Vs", "\u{16}s",
         "s", "S", "\u{13}": return true
    default: return false
    }
}

/// Parses the `getVisualSelection` reply, returning nil for a malformed shape,
/// a non-Visual mode, an off-screen end, or an empty selection.
///
/// Expected result array: `[mode, startScreenpos, cursorScreenpos, lines]`,
/// where the screen positions are `screenpos()` dictionaries with 1-based
/// `row`/`col`, and `lines` is the selected text one line per entry.
nonisolated func parseVisualSelection(_ result: MPValue) -> VisualSelection? {
    guard let values = result.arrayValue, values.count >= 4,
          let mode = values[0].stringValue, isVisualModeName(mode),
          let startRow = values[1].mapValue(for: .string("row"))?.integer?.signed,
          let startCol = values[1].mapValue(for: .string("col"))?.integer?.signed,
          let cursorRow = values[2].mapValue(for: .string("row"))?.integer?.signed,
          let cursorCol = values[2].mapValue(for: .string("col"))?.integer?.signed,
          let lines = values[3].arrayValue,
          startRow > 0, cursorRow > 0
    else { return nil }

    // `screenpos()` reports the anchor and the cursor in buffer order, which is
    // not screen order when the selection was made backwards.
    let startIsFirst = startRow < cursorRow ||
        (startRow == cursorRow && startCol <= cursorCol)
    let first = GridPoint(row: Int(startRow) - 1, column: Int(startCol) - 1)
    let second = GridPoint(row: Int(cursorRow) - 1, column: Int(cursorCol) - 1)

    var selection = VisualSelection()
    selection.start = startIsFirst ? first : second
    selection.end = startIsFirst ? second : first
    selection.text = lines.compactMap(\.stringValue).joined(separator: "\n")

    return selection.text.isEmpty ? nil : selection
}

// MARK: - Process actor

/// An RPC connection to one Neovim process.
///
/// Spawn or connect exactly once per instance. Requests may then be issued
/// until the connection closes — by `disconnect()`, by Neovim exiting, or by a
/// transport error — after which every request fails with a transport error.
actor NeovimProcess {
    private enum State { case idle, connected, closed }

    private var state: State = .idle
    private var nextID: UInt64 = 0
    private var pending:
        [UInt64: CheckedContinuation<RPCResponse, any Error>] = [:]
    private var io: TransportIO?
    private var consumer: Task<Void, Never>?
    private var standardErrorCapture: StandardErrorCapture?
    private var childPID: pid_t?
    private var childWaitTask: Task<Spawn.Termination, Never>?
    private var childTerminationResult: Spawn.Termination?
    /// The handoff to the helper a login shell execs, until the child exits
    /// or the connection closes.
    private var handoff: LaunchHandoff?
    /// How far that handoff got, or nil for a launch without one. A lock,
    /// not the actor, guards it, so a window can ask without waiting.
    private nonisolated let handoffStage =
        OSAllocatedUnfairLock<LaunchHandoff.Stage?>(initialState: nil)
    /// Whether Neovim was given piped text and has answered nothing since
    /// attaching: it reads the text at startup, answering no request until
    /// the pipe ends. A lock, so a window can ask without waiting.
    private nonisolated let pipedInputPending =
        OSAllocatedUnfairLock(initialState: false)
    /// Whether Neovim was spawned with piped text, which `uiAttach` tells it
    /// to read. Kept apart from `pipedInputPending`, which an answer clears.
    private var hasPipedInput = false
    /// Whether `nvim_ui_attach` has been answered. Neovim answers requests
    /// while it waits for the attach, before it reads anything, so only an
    /// answer after this one shows the read is over.
    private var pipedInputAttached = false
    /// Tasks waiting for the handoff to end.
    private var handoffWaiters: [CheckedContinuation<Void, Never>] = []
    /// Whether the handoff has ended and, if Neovim never started, the
    /// shell has been ended too.
    private var handoffSettled = false
    /// The login shell a handoff launch runs.
    private var handoffShell: String?
    /// How that shell ended, if it exited on its own before the handoff.
    private var shellExitBeforeHandoff: Spawn.Termination?
    /// The process at the other end of a Unix socket, read when connecting.
    /// A server that `:restart` started is not Nvmm's child, so this is how
    /// it can be signalled.
    private var socketPeerPID: pid_t?
    private var terminalTransportError: RPCTransportError?

    private let limits: RPCResourceLimits
    private var writer = MessagePackWriter()
    private var unpacker: MessagePackUnpacker
    private var streamedRedrawGrid: Grid?
    private var activeReverseRequests = 0

    private let standardErrorHandler: StandardErrorCapture.Handler
    private let inbound: AsyncStream<Inbound>
    private let inboundContinuation: AsyncStream<Inbound>.Continuation

    // Handlers for inbound RPC requests, keyed by method name. Populated after
    // attach (e.g. the clipboard provider); an unknown method is rejected.
    private var requestHandlers: [String: RequestHandler] = [:]

    /// UI model, present once `uiAttach` has run. Redraw notifications feed it.
    private var ui: UIController?
    /// This connection's RPC channel, used to isolate per-UI startup state.
    private var channelID: UInt64?
    private var startupActivationStarted = false
    private var startupPromptVisible = false

    /// Grid snapshots published on each flush. Each is a complete snapshot, so
    /// the stream keeps only the newest: a consumer that falls behind renders
    /// the latest frame and skips the ones it superseded. Finishes on
    /// disconnect.
    nonisolated let grids: AsyncStream<Grid>
    private let gridsContinuation: AsyncStream<Grid>.Continuation

    /// Transient audible and visual bell requests. Unlike complete grid
    /// snapshots, each retained request remains meaningful to the window.
    nonisolated let bells: AsyncStream<UIBell>
    private let bellsContinuation: AsyncStream<UIBell>.Continuation

    /// The current buffer's path and edited state. Finishes on disconnect.
    nonisolated let documentStates: AsyncStream<DocumentState>
    private let documentStatesContinuation:
        AsyncStream<DocumentState>.Continuation

    /// What the progress bar should show, published as Neovim's `Progress`
    /// events arrive. Finishes on disconnect.
    nonisolated let progressUpdates: AsyncStream<ProgressUpdate>
    private let progressUpdatesContinuation: AsyncStream<ProgressUpdate>.Continuation

    /// The literal value of Neovim's global 'background' option.
    nonisolated let backgroundOptions: AsyncStream<NeovimBackgroundOption>
    private let backgroundOptionsContinuation:
        AsyncStream<NeovimBackgroundOption>.Continuation

    /// Absolute paths Neovim successfully read or wrote. The window forwards
    /// them to AppKit's application-wide recent-document store.
    nonisolated let recentFilePaths: AsyncStream<String>
    private let recentFilePathsContinuation: AsyncStream<String>.Continuation

    init(
        limits: RPCResourceLimits = .production,
        standardErrorHandler: @escaping StandardErrorCapture.Handler =
            StandardErrorCapture.log
    ) {
        self.limits = limits
        self.standardErrorHandler = standardErrorHandler
        unpacker = MessagePackUnpacker(limits: limits)

        let inboundPair = AsyncStream.makeStream(of: Inbound.self)
        inbound = inboundPair.stream
        inboundContinuation = inboundPair.continuation

        // Each grid is a complete snapshot, so a consumer that falls behind
        // wants the latest frame, not a backlog: keep only the newest.
        let gridsPair = AsyncStream.makeStream(
            of: Grid.self, bufferingPolicy: .bufferingNewest(1))
        grids = gridsPair.stream
        gridsContinuation = gridsPair.continuation

        let bellsPair = AsyncStream.makeStream(
            of: UIBell.self,
            bufferingPolicy: .bufferingNewest(
                limits.maximumRetainedBells))
        bells = bellsPair.stream
        bellsContinuation = bellsPair.continuation

        let documentPair = AsyncStream.makeStream(
            of: DocumentState.self, bufferingPolicy: .bufferingNewest(1))
        documentStates = documentPair.stream
        documentStatesContinuation = documentPair.continuation

        let progressPair = AsyncStream.makeStream(
            of: ProgressUpdate.self, bufferingPolicy: .bufferingNewest(1))
        progressUpdates = progressPair.stream
        progressUpdatesContinuation = progressPair.continuation

        let backgroundPair = AsyncStream.makeStream(
            of: NeovimBackgroundOption.self,
            bufferingPolicy: .bufferingNewest(1))
        backgroundOptions = backgroundPair.stream
        backgroundOptionsContinuation = backgroundPair.continuation

        let recentFilesPair = AsyncStream.makeStream(of: String.self)
        recentFilePaths = recentFilesPair.stream
        recentFilePathsContinuation = recentFilesPair.continuation
    }

    // MARK: Connecting

    /// Spawns a Neovim process and connects to it over pipes.
    /// - Throws: `NeovimSpawnError` if a pipe or the process could not be created.
    ///
    /// `standardInput` becomes the child's `Spawn.pipedInputDescriptor`, and
    /// `uiAttach` tells Neovim to read it. This process's copy is closed
    /// once the spawn is done with it.
    func spawn(path: String, argv: [String], env: [String] = [],
               baseEnvironment: [String: String]? = nil,
               workingDirectory: String? = nil,
               standardInput: StandardInput? = nil) throws {
        let input = standardInput?.take()
        defer { if let input { close(input) } }
        guard state == .idle else {
            throw NeovimSpawnError(code: EISCONN, operation: "spawn")
        }
        try spawnChild(path: path, argv: argv, env: env,
                       baseEnvironment: baseEnvironment,
                       workingDirectory: workingDirectory,
                       pipedInput: input ?? -1, handoff: nil)
        let piped = input != nil
        hasPipedInput = piped
        pipedInputPending.withLock { $0 = piped }
    }

    /// Spawns `path`, a command that execs the nvmm-handoff helper, and
    /// connects to the Neovim the helper becomes; see `LaunchHandoff`.
    ///
    /// `argv` builds the command from the path of the socket the helper
    /// connects to. The child runs with /dev/null as stdin and stdout until
    /// the helper receives `nvimArgv` and the RPC pipes. Requests may be
    /// sent at once: they wait in the pipe until Neovim reads them. If the
    /// child exits or the connection closes first, Neovim never starts, and
    /// the connection ends.
    /// - Throws: `NeovimSpawnError` if the socket, a pipe, or the process
    ///   could not be created.
    func spawnWithHandoff(
        path: String, argv: @Sendable (String) -> [String],
        nvimArgv: [String],
        env: [String] = [], baseEnvironment: [String: String]? = nil,
        workingDirectory: String? = nil
    ) throws {
        guard state == .idle else {
            throw NeovimSpawnError(code: EISCONN, operation: "spawn")
        }
        let handoff = try LaunchHandoff()
        handoffShell = path
        do {
            try spawnChild(path: path, argv: argv(handoff.socketPath),
                           env: env, baseEnvironment: baseEnvironment,
                           workingDirectory: workingDirectory,
                           handoff: (handoff, nvimArgv))
        } catch {
            handoff.cancel()
            throw error
        }
    }

    private func spawnChild(
        path: String, argv: [String], env: [String],
        baseEnvironment: [String: String]?, workingDirectory: String?,
        pipedInput: Int32 = -1,
        handoff: (server: LaunchHandoff, nvimArgv: [String])?
    ) throws {
        let read = Spawn.openPipe()
        if read.error != 0 {
            throw NeovimSpawnError(code: read.error, operation: "pipe")
        }
        let write = Spawn.openPipe()
        if write.error != 0 {
            close(read.pipe.readEnd)
            close(read.pipe.writeEnd)
            throw NeovimSpawnError(code: write.error, operation: "pipe")
        }
        let standardError = Spawn.openPipe()
        if standardError.error != 0 {
            close(read.pipe.readEnd)
            close(read.pipe.writeEnd)
            close(write.pipe.readEnd)
            close(write.pipe.writeEnd)
            throw NeovimSpawnError(code: standardError.error, operation: "pipe")
        }
        // Neovim's ends: it reads its stdin from the write pipe and writes its
        // stdout to the read pipe; the parent keeps the opposite ends.
        let childEnds = [write.pipe.readEnd, read.pipe.writeEnd]
        let closeAll = {
            for fd in childEnds { close(fd) }
            close(read.pipe.readEnd)
            close(write.pipe.writeEnd)
            close(standardError.pipe.readEnd)
            close(standardError.pipe.writeEnd)
        }

        // A handoff child gets /dev/null until the helper takes the ends.
        var streams = Spawn.Streams(input: childEnds[0], output: childEnds[1],
                                    error: standardError.pipe.writeEnd,
                                    pipedInput: pipedInput)
        var null: Int32 = -1
        if handoff != nil {
            null = Darwin.open("/dev/null", O_RDWR | O_CLOEXEC)
            if null == -1 {
                let code = errno
                closeAll()
                throw NeovimSpawnError(code: code, operation: "open")
            }
            streams.input = null
            streams.output = null
        }
        let result = Spawn.spawn(path: path, argv: argv, env: env,
                                 base: baseEnvironment,
                                 workingDirectory: workingDirectory,
                                 streams: streams)
        if null != -1 { close(null) }

        if result.error != 0 {
            closeAll()
            throw NeovimSpawnError(code: result.error, operation: "spawn")
        }
        // Close the descriptors the child duplicated. A handoff holds
        // Neovim's ends until the helper receives them.
        close(standardError.pipe.writeEnd)
        if let handoff {
            self.handoff = handoff.server
            handoffStage.withLock { $0 = .waiting }
            handoff.server.start(
                childPID: result.pid, argv: handoff.nvimArgv,
                pipeEnds: childEnds
            ) { [self, handoffStage] stage in
                // Holding the process until the final stage keeps the
                // shell from outliving it. The handoff then drops this.
                handoffStage.withLock { $0 = stage }
                if stage == .sent || stage == .abandoned {
                    Task { await self.handoffEnded(sent: stage == .sent) }
                }
            }
        } else {
            for fd in childEnds { close(fd) }
        }

        childPID = result.pid
        // The exit is recorded before the task's value resolves, so a
        // caller that awaits it then finds the exit recorded too.
        childWaitTask = Task { [weak self] in
            let termination = await Spawn.wait(forChild: result.pid)
            await self?.recordChildTermination(
                termination, pid: result.pid)
            return termination
        }
        standardErrorCapture = StandardErrorCapture(
            fileDescriptor: standardError.pipe.readEnd,
            handler: standardErrorHandler)
        attach(readFD: read.pipe.readEnd, writeFD: write.pipe.writeEnd)
    }

    /// Whether a launch through a login shell has not started Neovim: the
    /// profile is still running, or the launch ended without it. While the
    /// profile runs, Neovim may start at any moment, with nothing changed
    /// in it yet.
    nonisolated var neovimNotStarted: Bool {
        handoffStage.withLock { $0 != nil && $0 != .sent }
    }

    /// Whether Neovim is still reading the piped text it was spawned with,
    /// so far as anyone can tell: it has answered nothing since attaching.
    nonisolated var readingPipedInput: Bool {
        pipedInputPending.withLock { $0 }
    }

    /// Notes an answer from Neovim, which after the attach means it is done
    /// reading piped text. It may have stopped at a prompt after reading,
    /// holding back the request `uiAttach` waits on but answering a fast one.
    func noteAnswered() {
        guard pipedInputAttached else { return }
        pipedInputPending.withLock { $0 = false }
    }

    /// Whether Neovim cannot answer yet, with nothing in it the user could
    /// have changed: it has not started, or is still reading piped text.
    nonisolated var startupUnanswered: Bool {
        neovimNotStarted || readingPipedInput
    }

    /// Returns once Neovim may have started, or once the launch has ended
    /// without it and the shell is gone: at once for a launch without a
    /// handoff.
    private func waitForHandoff() async {
        guard handoffStage.withLock({ $0 != nil }), !handoffSettled
        else { return }
        await withCheckedContinuation { handoffWaiters.append($0) }
    }

    /// Settles the handoff. If it ended without Neovim, the shell has
    /// nothing left to do, so it is ended first, unless it has exited
    /// already; only then are the waiting tasks woken. Only the shell is
    /// signalled: a command its profile is still running is left to end
    /// on its own.
    private func handoffEnded(sent: Bool) async {
        if !sent, childPID != nil {
            _ = await terminateChild()
        }
        handoffSettled = true
        let waiters = handoffWaiters
        handoffWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    /// The login shell, if it exited on its own before it started Neovim,
    /// with what it wrote to standard error. A profile's job can hold that
    /// pipe open, so the rest of the output is awaited only briefly.
    func launchFailure() async -> LaunchFailure? {
        guard let path = handoffShell,
              let termination = shellExitBeforeHandoff else { return nil }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .milliseconds(500))
        while clock.now < deadline,
              standardErrorCapture?.isFinished == false {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { break }
        }
        return LaunchFailure(
            path: path, termination: termination,
            standardError: standardErrorCapture?.output.text ?? "")
    }

    /// Connects to an existing Neovim process over a Unix or TCP socket.
    /// - Throws: `NeovimSpawnError` if the socket could not be connected.
    func connect(_ address: String) throws {
        guard state == .idle else {
            throw NeovimSpawnError(code: EISCONN, operation: "connect")
        }
        let rpcAddress = parseRPCAddress(address)
        let socket = Spawn.connectRPCAddress(rpcAddress)
        if socket.error != 0 {
            throw NeovimSpawnError(code: socket.error, operation: "connect")
        }
        if case .unix = rpcAddress {
            socketPeerPID = Spawn.socketPeerPID(socket.fd)
        }
        attach(readFD: socket.fd, writeFD: socket.fd)
    }

    /// Starts the I/O loop over already-open descriptors.
    ///
    /// `readFD` and `writeFD` may be the same descriptor (a socket) or distinct
    /// (a pipe pair). The transport takes ownership and closes them on shutdown.
    func attach(readFD: Int32, writeFD: Int32) {
        guard state == .idle else { return }

        let continuation = inboundContinuation
        io = TransportIO(readFD: readFD, writeFD: writeFD,
                         limits: limits) { event in
            continuation.yield(event)
        }
        state = .connected

        consumer = Task { [self] in
            for await event in inbound {
                handle(event)
            }
        }
    }

    /// Closes the transport. Neovim, if it was spawned, exits on stdin EOF; an
    /// external Neovim reached via `connect` keeps running.
    func disconnect() {
        guard state == .connected else { return }
        startupPromptVisible = false
        io?.shutdown(.connectionClosed)
    }

    /// The reason the transport ended, once its streams have finished.
    func transportTermination() -> RPCTransportError? {
        terminalTransportError
    }

    /// Waits for and returns the spawned child's termination status.
    ///
    /// A socket connection has no child owned by Nvmm and returns `nil`.
    func childTermination() async -> Spawn.Termination? {
        if let childTerminationResult {
            return childTerminationResult
        }
        guard let childWaitTask else { return nil }
        return await childWaitTask.value
    }

    /// The spawned child's termination status if it has already been reaped.
    /// Unlike `childTermination()`, this never waits for a running child.
    func recordedChildTermination() -> Spawn.Termination? {
        childTerminationResult
    }

    /// Terminates the locally spawned child, escalating from `SIGTERM` to
    /// `SIGKILL` if it does not exit during `gracePeriod`.
    ///
    /// A socket connection has no child owned by Nvmm and returns `nil`.
    /// Calling this after the child exited returns its recorded status.
    func terminateChild(
        gracePeriod: Duration = .seconds(1)
    ) async -> Spawn.Termination? {
        if let childTerminationResult {
            return childTerminationResult
        }
        guard let pid = childPID, let waitTask = childWaitTask else {
            return nil
        }

        _ = Darwin.kill(pid, SIGTERM)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: gracePeriod)
        while clock.now < deadline {
            if let childTerminationResult {
                return childTerminationResult
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        // The actor clears `childPID` when the exact-PID waiter completes.
        // Escalate only while this is still the child originally requested.
        if childPID == pid {
            _ = Darwin.kill(pid, SIGKILL)
        }
        return await waitTask.value
    }

    /// Terminates the server at the other end of a Unix socket, escalating
    /// from `SIGTERM` to `SIGKILL` if the connection is still open after
    /// `gracePeriod`. It signals only while the connection is open: the
    /// server still holds its end then, so the pid is still that server's.
    ///
    /// Returns false, signalling nothing, without an open Unix socket, or if
    /// the server cannot be signalled.
    func terminateSocketPeer(
        gracePeriod: Duration = .seconds(1)
    ) async -> Bool {
        guard state == .connected, let pid = socketPeerPID,
              Darwin.kill(pid, SIGTERM) == 0 else {
            return false
        }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: gracePeriod)
        while clock.now < deadline {
            if state != .connected { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        if state == .connected {
            _ = Darwin.kill(pid, SIGKILL)
        }
        return true
    }

    private func recordChildTermination(
        _ termination: Spawn.Termination,
        pid: pid_t
    ) {
        guard childPID == pid else { return }
        childTerminationResult = termination
        childWaitTask = nil
        childPID = nil
        if handoffStage.withLock({ $0 == .waiting }) {
            shellExitBeforeHandoff = termination
        }
        // Neovim's pipe ends close unless the helper took them, so a child
        // that exits before the handoff still gives EOF.
        handoff?.cancel()
        handoff = nil
    }

    // MARK: Requests

    /// Issues a request and awaits its response.
    ///
    /// Returns the response even when Neovim reports an RPC-level error (carried
    /// in `RPCResponse.error`). Throws `RPCError.transport` if the connection
    /// closes first, and `CancellationError` if the awaiting task is cancelled.
    func request(_ method: String, _ arguments: [MPValue] = []) async throws -> RPCResponse {
        guard state == .connected else {
            throw RPCError.transport(.connectionClosed)
        }
        let id = nextID
        nextID &+= 1

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation may have already fired (its handler ran before this
                // body), so resolve here rather than registering and hanging.
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                guard state == .connected else {
                    continuation.resume(throwing: RPCError.transport(.connectionClosed))
                    return
                }
                pending[id] = continuation
                send { $0.encodeRequest(id: id, method: method, arguments: arguments) }
            }
        } onCancel: {
            Task { await self.cancel(id: id) }
        }
    }

    /// The attached Neovim's RPC address (`v:servername`), or nil when it has
    /// none. `server_start` can fail, and Neovim then reports an empty address.
    func serverAddress(timeout: Duration = .seconds(5)) async -> String? {
        switch await queryBounded(
            "nvim_eval", [.string("v:servername")], timeout: timeout
        ) {
        case .response(let response):
            guard !response.isError else {
                let detail = String(describing: response.error)
                Log.rpc.error("Could not read v:servername: \(detail)")
                return nil
            }
            guard let address = response.result.stringValue,
                  !address.isEmpty else {
                Log.rpc.error("Neovim reported no RPC server address")
                return nil
            }
            return address
        case .timedOut:
            Log.rpc.error("Timed out reading v:servername")
            return nil
        case .transport(let error):
            Log.rpc.error("Could not read v:servername: \(error)")
            return nil
        }
    }

    /// Sends a fire-and-forget notification. No response is expected.
    func notify(_ method: String, _ arguments: [MPValue] = []) {
        guard state == .connected else { return }
        send { $0.encodeNotification(method: method, arguments: arguments) }
    }

    /// Applies one user command. Callers funnel commands through a single
    /// ordered channel and await `perform` so a result-bearing operation
    /// finishes before the next command reaches Neovim.
    func perform(_ command: NvimCommand) async {
        switch command {
        case .input(let text):
            notify("nvim_input", [.string(text)])
        case .mouse(let button, let action, let modifiers, let row, let col):
            notify("nvim_input_mouse",
                   [.string(button), .string(action), .string(modifiers),
                    0, .int(MPInteger(row)), .int(MPInteger(col))])
        case .resize(let width, let height):
            notify("nvim_ui_try_resize",
                   [.int(MPInteger(width)), .int(MPInteger(height))])
        case .focus(let focused):
            notify("nvim_ui_set_focus", [.bool(focused)])
        case .paste(let data, let refused):
            if await !paste(data) { await refused() }
        case .replaceSelection(let text, let refused):
            if await !replaceSelection(text) { await refused() }
        case .clipboard(let action, let refused):
            if await !performClipboard(action) { await refused() }
        case .undoRedo(let action, let reply):
            let outcome = await performUndoRedo(action)
            await reply(outcome)
        case .errorWriteln(let text):
            notify("nvim_echo",
                   [.array([.array([.string(text)])]), true,
                    .map([(.string("err"), true)])])
        case .setGlobalOption(let name, let value):
            notify("nvim_set_option_value",
                   [.string(name), .string(value),
                    .map([(.string("scope"), .string("global"))])])
        case .osAppearance(let appearance):
            notify("nvim_exec_lua", Self.osAppearanceArguments(appearance))
        case .openLink(let url, let refused):
            // Neovim blocked awaiting input would hold the request and open
            // the link whenever the block ends, long after the click. A
            // mapping pause is ended first, so the keys typed before the
            // click run before it, as for a paste.
            if await staysBlockedAwaitingInput() {
                await refused()
            } else {
                notify("nvim_exec_lua",
                       [.string(Self.openLinkLua), .array([.string(url)])])
            }
        case .scrollToLine(let line):
            // `zt` rather than `winrestview`: it redraws through Neovim's own
            // scrolling, so wrapped lines, folds, and `smoothscroll` are
            // accounted for, and it takes the cursor along, which is what
            // dragging a scrollbar is expected to do.
            notify("nvim_command", [.string("normal! \(line)Gzt")])
        case .findNext(let pattern, let forward, let refused):
            if await !findNext(pattern: pattern, forward: forward) {
                await refused()
            }
        case .shareSearch(let share):
            await shareSearch(share)
        case .useSelectionForFind(let share):
            await useSelectionForFind(share)
        case .quit(let force):
            // `qall`/`qall!` end every window. The app checks for unsaved
            // buffers and confirms with the user before a non-forced quit, so
            // this is only issued when it will succeed; `silent!` still guards
            // against another error (e.g. a running terminal) spilling a
            // press-a-key prompt into the editor.
            //
            // `qall`, not `quitall`: in Neovim 0.12's command-line window
            // only `qall` is allowed, and it closes that window and quits
            // from the command line. The close waits for Insert mode to end,
            // so `stopinsert` follows, reached only if Neovim did not quit.
            let bang = force ? "!" : ""
            notify("nvim_command", [.string(
                "silent! qall\(bang) | if win_gettype() ==# 'command' "
                    + "| silent! stopinsert | endif")])
        }
    }

    /// Streams a paste through result-bearing requests. Keeping each request
    /// bounded and awaiting its response prevents a large clipboard value from
    /// overflowing the transport's finite outbound queue.
    ///
    /// False when the paste was refused outright, so the caller can say so.
    @discardableResult
    private func paste(_ data: String) async -> Bool {
        // Neovim blocked awaiting input defers `nvim_paste` indefinitely, and
        // this runs in the serialized command consumer: an unanswered paste
        // would park every later keystroke behind it, including the Esc that
        // cancels the block. Refuse instead — nothing can be pasted into a
        // blocked editor anyway. A mapping pause is ended first, so the
        // paste follows the keys typed before it. A hit-enter prompt that
        // runs requests is dismissed, since Neovim pastes nothing there.
        guard await !staysBlockedAwaitingInput(),
              await dismissAnsweringHitEnterPrompt() else { return false }
        // Text from other apps may end lines with CRLF. Lines break at LF
        // alone (crlf is false), which would leave a CR on each line, so
        // CRLF becomes LF. A lone CR stays, as when the clipboard is read.
        let text = data.replacing("\r\n", with: "\n")
        let chunks = pasteChunks(text, maximumBytes: nvimPasteChunkBytes)
        for (index, chunk) in chunks.enumerated() {
            let phase: Int
            if chunks.count == 1 {
                phase = -1
            } else if index == 0 {
                phase = 1
            } else if index == chunks.count - 1 {
                phase = 3
            } else {
                phase = 2
            }

            // Bounded: a wedged Neovim must not park the consumer forever.
            // Chunks after an answer-less one are dropped, since a late
            // reply says nothing about what the buffer now holds.
            guard case .response(let response) = await queryBounded(
                "nvim_paste",
                [.string(chunk), false, .int(MPInteger(phase))],
                timeout: .seconds(2))
            else {
                endAbandonedPaste(phase: phase)
                return true
            }
            // Neovim ends the stream itself when it refuses a chunk: the
            // refusal is decided inside that same call, which finalizes the
            // paste and leaves a terminal buffer's streamed-paste mode off.
            guard !response.isError, response.result.boolValue == true
            else { return true }
        }
        return true
    }

    /// Closes a paste stream abandoned because a chunk went unanswered.
    ///
    /// The unanswered chunk was still sent, so it runs whenever Neovim gets
    /// to it, leaving the stream open: the dot-repeat register stays
    /// unfinished, and a terminal buffer stays in streamed-paste mode, so
    /// what the user types next is treated as pasted text. An empty final
    /// chunk closes it — requests are answered in order, so this arrives
    /// after the chunk it terminates. Sent without waiting, since a Neovim
    /// that is already late must not park the consumer any further.
    ///
    /// A single-chunk (-1) or final (3) paste is its own terminator and
    /// needs nothing.
    private func endAbandonedPaste(phase: Int) {
        guard phase == 1 || phase == 2 else { return }
        notify("nvim_paste", [.string(""), false, .int(MPInteger(3))])
    }

    /// Puts a service's text in place of the selection with `P` from
    /// register 0. Restoring register 0 after leaves every register as it
    /// was, the unnamed one included, where `nvim_paste` would change them.
    /// The text is put as the selection was made: by character, by line,
    /// or as a block when it has as many lines as the block, with or
    /// without a final newline. With no selection, the text is pasted.
    ///
    /// An answer that comes too late is not followed by a paste, since the
    /// selection may yet be replaced. A refused change, or text too long to
    /// send, is reported.
    private func replaceSelection(_ data: String) async -> Bool {
        let text = data.replacing("\r\n", with: "\n")
        guard await !staysBlockedAwaitingInput() else { return false }
        switch await sendServiceText(
            "nvim_exec_lua",
            [.string(Self.replaceSelectionLua), .array([.string(text)])],
            bytes: text.utf8.count) {
        case .done(let response) where response.result.isNull:
            return response.isError ? false : await paste(text)
        case .done(let response): return !response.isError
        case .refused: return false
        case .unknown: return true
        }
    }

    /// Whether a request carrying a service's text is still unanswered.
    /// One at a time keeps such text, `serviceTextMaximumBytes` each, from
    /// filling the outbound queue, which ends the connection when full.
    private var serviceTextUnanswered = false

    /// Sends a request carrying a service's text, once an earlier one is
    /// answered. Refused when the text is too long or the earlier one stays
    /// unanswered. The request is never cancelled, so past the deadline it
    /// may still run. The reply is polled for, since a task group would
    /// wait for it even past the deadline.
    func sendServiceText(_ method: String, _ arguments: [MPValue],
                         bytes: Int) async -> CommandResult {
        guard bytes <= serviceTextMaximumBytes,
              await waitUntil(seconds: 2, { !serviceTextUnanswered })
        else { return .refused }
        serviceTextUnanswered = true
        let answered = OSAllocatedUnfairLock(initialState: false)
        let reply = Task {
            defer {
                serviceTextUnanswered = false
                answered.withLock { $0 = true }
            }
            return try? await request(method, arguments)
        }
        guard await waitUntil(seconds: 2, { answered.withLock { $0 } })
        else { return .unknown }
        return await reply.value.map { .done($0) } ?? .unknown
    }

    /// Polls `condition` until it holds, or false once `seconds` pass or
    /// the task is cancelled, when sleeping would return at once.
    private func waitUntil(seconds: Int,
                           _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !condition() {
            guard ContinuousClock.now < deadline,
                  (try? await Task.sleep(for: .milliseconds(10))) != nil
            else { return false }
        }
        return true
    }

    /// Neovim saves and restores what `.` repeats around autocommands, so
    /// the put runs in one and `.` still repeats the user's last change.
    /// It is nested so the put's own autocommands, ModeChanged among them,
    /// still run.
    private static let replaceSelectionLua = #"""
        local text = ...
        local mode = vim.fn.mode()
        if not mode:find('^[vVsS\22\19]') then return nil end
        local type = mode:find('^[VS]') and 'l' or 'c'
        if mode == '\22' or mode == '\19' then
          local lines = math.abs(vim.fn.line('v') - vim.fn.line('.')) + 1
          for _, block in ipairs({text, (text:gsub('\n$', ''))}) do
            if select(2, block:gsub('\n', '')) + 1 == lines then
              text, type = block, 'b'
              break
            end
          end
        end
        local zero = vim.fn.getreginfo('0')
        vim.fn.setreg('0', text, type)
        local select_mode = mode:find('^[sS\19]')
        if select_mode then vim.cmd('normal! \7') end
        local ok, err
        local group = vim.api.nvim_create_augroup('NvmmReplaceSelection', {})
        vim.api.nvim_create_autocmd('User', {
          group = group, pattern = 'NvmmReplaceSelection', nested = true,
          callback = function() ok, err = pcall(vim.cmd, 'normal! "0P') end,
        })
        vim.api.nvim_exec_autocmds('User', {
          group = group, pattern = 'NvmmReplaceSelection', modeline = false,
        })
        vim.api.nvim_del_augroup_by_id(group)
        if ok == nil then ok, err = pcall(vim.cmd, 'normal! "0P') end
        vim.fn.setreg('0', zero)
        if ok then return true end
        -- A put that ran left Visual mode, though an autocommand it set off
        -- failed: that error is shown rather than read as a refusal.
        if not vim.fn.mode():find('^[vV\22]') then
          vim.api.nvim_echo({{err}}, true, {err = true})
          return true
        end
        if select_mode then vim.cmd('normal! \7') end
        error(err, 0)
        """#

    /// Feeds the keys for one Copy, Cut, Paste, or Select All, picked from
    /// the mode Neovim reports as it runs. False when Neovim is blocked or
    /// its mode takes no such action.
    ///
    /// A mapping pause is ended before the mode is read, as for Undo. A
    /// hit-enter prompt that runs requests is dismissed, so the result is
    /// drawn.
    private func performClipboard(_ action: ClipboardAction) async -> Bool {
        guard await !staysBlockedAwaitingInput(),
              await dismissAnsweringHitEnterPrompt() else { return false }
        let mode = await mode()
        if let lua = action.lua(for: mode) {
            notify("nvim_exec_lua", [.string(lua), .array([])])
        } else if let keys = action.keys(for: mode) {
            // Mode "n" (no remapping) with K_SPECIAL escaping, so the raw
            // control bytes in `keys` are fed literally.
            notify("nvim_feedkeys", [.string(keys), .string("n"), .bool(true)])
        } else {
            return false
        }
        return true
    }

    /// Runs one mode-aware Undo or Redo and observes whether Neovim moved in
    /// its undo tree.
    ///
    /// A mapping pause is ended before the mode is read, since the keys it
    /// releases can leave an operator pending, which the keys chosen here
    /// must cancel. A wait on the user would hold every request below until
    /// their deadlines, parking the input queue, so it is reported at once.
    /// A hit-enter prompt that runs requests is dismissed, so the change is
    /// drawn.
    func performUndoRedo(_ action: UndoRedoAction) async -> UndoRedoOutcome {
        guard await !staysBlockedAwaitingInput(),
              await dismissAnsweringHitEnterPrompt()
        else { return .unavailable }
        let mode = await mode()
        guard let keys = action.keys(for: mode),
              let before = await undoSequence()
        else { return .unavailable }

        let arguments: [MPValue] = [
            .string(keys), .string("n"), .bool(true),
        ]
        // Bounded: a wedged Neovim must not park the caller forever, and a
        // command that arrives late is reported as unavailable.
        guard case .response(let response) = await queryBounded(
                  "nvim_feedkeys", arguments, timeout: .seconds(2)),
              !response.isError,
              let after = await undoSequence()
        else { return .unavailable }

        return undoRedoOutcome(before: before, after: after)
    }

    /// The current position in the current buffer's undo tree.
    private func undoSequence() async -> MPInteger? {
        guard case .response(let response) = await queryBounded(
                  "nvim_eval", [.string("undotree().seq_cur")],
                  timeout: .seconds(2)),
              !response.isError
        else { return nil }
        return response.result.integer
    }

    /// Whether any loaded buffer has unsaved changes. Assumes unsaved on an
    /// error, timeout, or unexpected result, so a quit is never issued that
    /// could silently discard work.
    func hasUnsavedBuffers() async -> Bool {
        // A Neovim that has not started has nothing to save.
        if startupUnanswered { return false }
        let expr = "len(filter(map(getbufinfo(), 'v:val.changed'), 'v:val'))"
        // Bounded: a Neovim wedged in a plugin or prompt would otherwise never
        // answer, and this runs before the quit drain's own deadline, leaving
        // the app terminating forever. A timeout counts as unsaved so the quit
        // path prompts rather than discards.
        guard case .response(let response) = await queryBounded(
                  "nvim_eval", [.string(expr)], timeout: .seconds(1)),
              !response.isError,
              let count = response.result.integer?.signed else { return true }
        return count != 0
    }

    /// Queries the current window's editable-text geometry for composition
    /// layout. Returns nil when Neovim has no usable window info, the request
    /// errors, or the connection is down. This is `async`; the caller
    /// generation-checks the reply on the main actor and caches it, so the
    /// synchronous text-input geometry queries never block on the actor.
    ///
    /// Whether spacing marks widen is asked of Neovim rather than inferred
    /// from its version: a narrow base followed by U+0E33, a spacing mark,
    /// is two cells wide from 0.13. The first base still narrow under
    /// `setcellwidths()` and `'ambiwidth'` decides; ASCII is never widened,
    /// so it cannot be the probe.
    func getCompositionGeometry() async -> CompositionGeometry? {
        let lua = """
            local w = vim.api.nvim_get_current_win()
            local i = vim.fn.getwininfo(w)[1]
            if not i then return nil end
            local widen = false
            for _, b in ipairs({'\u{0E17}', '\u{0915}', '\u{00F1}'}) do
              if vim.api.nvim_strwidth(b) == 1 then
                widen = vim.api.nvim_strwidth(b .. '\u{0E33}') == 2
                break
              end
            end
            return {w, i.winrow, i.wincol, i.width, i.height, i.textoff,
                    vim.wo[w].rightleft, vim.fn.getcellwidths(), widen}
            """
        guard let response = try? await request("nvim_exec_lua",
                                                [.string(lua), .array([])]),
              !response.isError else { return nil }
        return parseCompositionGeometry(response.result)
    }

    /// Queries the current Visual or Select selection — its screen extent and
    /// its text — so a Look Up gesture inside a selection looks up the whole
    /// selection rather than the single word under the pointer. `getregion()`
    /// takes a Visual mode, so Select mode is passed as its Visual mode.
    /// Bounded by a short deadline: the gesture is transient, and a late
    /// answer would open a popover the user has stopped asking for.
    func getVisualSelection(
        timeout: Duration = .milliseconds(100)) async -> VisualSelection? {
        let expr = """
            [mode(), screenpos(0, line('v'), col('v')), \
            screenpos(0, line('.'), col('.')), \
            getregion(getpos('v'), getpos('.'), \
            {'type': tr(mode(), "sS\\<C-s>", "vV\\<C-v>")})]
            """
        guard case .response(let response) = await queryBounded(
                "nvim_eval", [.string(expr)], timeout: timeout),
              !response.isError else { return nil }
        return parseVisualSelection(response.result)
    }

    /// The text of the Visual or Select selection, for a service, read
    /// with a yank: `getregion` leaves out a line break the selection takes
    /// in and ignores `$` in a block, where the put that replaces the
    /// selection does not. The register, marks, selection, and view the
    /// yank changes are put back. Only the unnamed register's target is,
    /// since writing its text to a clipboard register would call the
    /// clipboard provider, answered on the main thread that waits here.
    /// Nil with no selection, text too long to receive, or no answer within
    /// the deadline.
    func selectedText(
        timeout: Duration = .milliseconds(250)) async -> String? {
        let lua = #"""
            local mode = vim.fn.mode()
            if not mode:find('^[vVsS\22\19]') then return nil end
            local view = vim.fn.winsaveview()
            local z, unnamed = vim.fn.getreginfo('z'), vim.fn.getreginfo('"')
            local marks = {}
            for _, mark in ipairs({"'<", "'>", "'[", "']"}) do
              marks[mark] = vim.fn.getpos(mark)
            end
            local select_mode = mode:find('^[sS\19]')
            if select_mode then vim.cmd('noautocmd normal! \7') end
            vim.cmd('noautocmd normal! "zygv')
            if select_mode then vim.cmd('noautocmd normal! \7') end
            local text = vim.fn.getreg('z')
            vim.fn.setreg('z', z)
            -- With no target, `"` named an empty register, and any empty
            -- one reads the same. An empty table would clear register 0.
            local target = unnamed.points_to
            for name in ('z0123456789abcdefghijklmnopqrstuvwxy'):gmatch('.') do
              if target then break end
              if vim.tbl_isempty(vim.fn.getreginfo(name)) then target = name end
            end
            if target then vim.fn.setreg('"', {points_to = target}) end
            for mark, pos in pairs(marks) do vim.fn.setpos(mark, pos) end
            vim.fn.winrestview(view)
            if #text <= ... then return text end
            """#
        let limit = MPValue.int(MPInteger(serviceTextMaximumBytes))
        guard case .response(let response) = await queryBounded(
                "nvim_exec_lua", [.string(lua), .array([limit])],
                timeout: timeout)
        else { return nil }
        return response.result.stringValue
    }

    /// `selectedText`, waited for on the calling thread: AppKit takes a
    /// service's text before the call that asks for it returns. The main
    /// thread may wait here, since nothing in a request's path runs there.
    nonisolated func selectedTextNow() -> String? {
        let done = DispatchSemaphore(value: 0)
        let text = OSAllocatedUnfairLock<String?>(initialState: nil)
        Task {
            let selected = await selectedText()
            text.withLock { $0 = selected }
            done.signal()
        }
        _ = done.wait(timeout: .now() + .milliseconds(300))
        return text.withLock { $0 }
    }

    private func cancel(id: UInt64) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: CancellationError())
    }

    /// Encodes one framed message into the shared writer and hands the bytes to
    /// the transport. The writer is cleared and reused; the byte copy handed off
    /// is independent of the writer's storage.
    private func send(_ encode: (inout MessagePackWriter) -> Void) {
        writer.clear()
        encode(&writer)
        io?.send(writer.bytes)
    }

    // MARK: Inbound dispatch

    private func handle(_ event: Inbound) {
        switch event {
        case .data(let bytes):
            unpacker.feed(bytes)
            let redrawItem: ((MessagePackRedrawItem) -> Void)? =
                ui == nil ? nil : { [self] item in
                guard let ui else { return }
                switch item {
                case .event(let event):
                    if let grid = ui.applyRedrawEvent(event) {
                        streamedRedrawGrid = grid
                    }
                case .gridLineStart(let prefix):
                    ui.beginStreamingGridLine(prefix)
                case .gridLineCell(let cell):
                    ui.applyStreamingGridLineCell(cell)
                case .gridLineEnd(let wrap):
                    ui.endStreamingGridLine(wrap)
                }
            }
            while let value = unpacker.unpack(redrawItem: redrawItem) {
                dispatch(value)
            }
            // A decoder limit was hit. Shut down through the transport rather
            // than finishing the disconnect here, so the ordered disconnect
            // event runs the normal teardown after the dispatch sources are
            // cancelled. The unpacker stays failed, ignoring any further data.
            if unpacker.failed {
                io?.shutdown(.protocolViolation)
            }
            io?.didConsumeInbound(bytes.count)
        case .disconnected(let error):
            finishDisconnect(error)
        }
    }

    private func dispatch(_ value: MPValue) {
        guard case .array(let message) = value else { return }
        if isResponse(message) {
            handleResponse(message)
        } else if isNotification(message) {
            handleNotification(message)
        } else if isRequest(message) {
            handleRequest(message)
        }
        // Malformed envelopes are dropped: the decoder already found the next
        // message boundary, so skipping one is safe.
    }

    private func handleResponse(_ message: [MPValue]) {
        guard let id = message[1].integer?.unsigned else { return }
        guard let continuation = pending.removeValue(forKey: id) else {
            return
        }
        continuation.resume(
            returning: RPCResponse(error: message[2], result: message[3]))
    }

    private func handleNotification(_ message: [MPValue]) {
        guard let method = message[1].stringValue,
              let arguments = message[2].arrayValue else { return }

        // An attached UI absorbs the notification channels it supports.
        if let ui {
            switch method {
            case "redraw":
                if let grid = streamedRedrawGrid {
                    streamedRedrawGrid = nil
                    gridsContinuation.yield(grid)
                } else {
                    for grid in ui.redraw(arguments) {
                        gridsContinuation.yield(grid)
                    }
                }
                return
            case "startup_complete":
                if let grid = ui.startupDidComplete() {
                    gridsContinuation.yield(grid)
                }
                return
            case "progress":
                if arguments.count == 1, case .map(let event) = arguments[0] {
                    switch ui.progress(event) {
                    case .ignored:
                        break
                    case .changed:
                        publishProgressUpdate(
                            ProgressUpdate(percent: ui.progressPercent,
                                           isCompletion: false),
                            to: progressUpdatesContinuation)
                    case .completed(let percent):
                        publishProgressUpdate(
                            ProgressUpdate(percent: percent, isCompletion: true),
                            to: progressUpdatesContinuation)
                    }
                }
                return
            case "document_state":
                if arguments.count == 2,
                   let path = arguments[0].stringValue,
                   let isModified = arguments[1].boolValue {
                    let value = DocumentState(
                        path: path.isEmpty ? nil : path,
                        isModified: isModified)
                    ui.setDocumentState(value)
                    documentStatesContinuation.yield(value)
                }
                return
            case "mode_changed":
                if let mode = arguments.first?.stringValue {
                    ui.setHasSelection(isVisualModeName(mode))
                }
                return
            case "background_option":
                if arguments.count == 1,
                   let value = arguments[0].stringValue,
                   let background = NeovimBackgroundOption(rawValue: value) {
                    backgroundOptionsContinuation.yield(background)
                }
                return
            case "recent_file":
                if arguments.count == 1,
                   let path = arguments[0].stringValue, !path.isEmpty {
                    recentFilePathsContinuation.yield(path)
                }
                return
            default:
                break
            }
        }
        // Other notifications are not part of Nvmm's UI protocol.
    }

    private func handleRequest(_ message: [MPValue]) {
        // `isRequest` guarantees the envelope shape, so these hold.
        guard let id = message[1].integer?.unsigned,
              let method = message[2].stringValue,
              let arguments = message[3].arrayValue else { return }

        guard let handler = requestHandlers[method] else {
            respond(id: id, outcome: .error("Unknown method: \(method)"))
            return
        }

        guard activeReverseRequests < limits.maximumReverseRequests else {
            io?.shutdown(.protocolViolation)
            return
        }
        activeReverseRequests += 1

        Task { [weak self] in
            let outcome = await handler(arguments)
            await self?.finishRequest(id: id, outcome: outcome)
        }
    }

    private func finishRequest(id: UInt64, outcome: RequestOutcome) {
        activeReverseRequests -= 1
        respond(id: id, outcome: outcome)
    }

    /// Registers a handler for an inbound RPC request method, replacing any
    /// prior handler for the same name. Call after attach.
    func registerRequestHandler(_ method: String,
                                _ handler: @escaping RequestHandler) {
        requestHandlers[method] = handler
    }

    /// Sends a request handler's outcome back to Neovim. Dropped if the
    /// connection closed while the handler ran.
    private func respond(id: UInt64, outcome: RequestOutcome) {
        guard state == .connected else { return }
        switch outcome {
        case .result(let value):
            send { $0.encodeResponse(id: id, error: .null, result: value) }
        case .error(let message):
            // A two-element `[type, message]` error, as Neovim expects; it is
            // raised at the caller's `rpcrequest`.
            let error: MPValue = .array([.int(1), .string(message)])
            send { $0.encodeResponse(id: id, error: error, result: .null) }
        }
    }

    private func finishDisconnect(_ error: RPCTransportError) {
        guard state != .closed else { return }
        terminalTransportError = error
        switch error {
        case .connectionClosed:
            Log.rpc.info(
                "RPC transport closed: \(error.description, privacy: .public)")
        case .readFailed, .writeFailed, .protocolViolation:
            Log.rpc.error(
                "RPC transport closed: \(error.description, privacy: .public)")
        }
        state = .closed
        startupPromptVisible = false
        // A helper that has not yet connected then finds no socket and
        // exits without starting Neovim.
        handoff?.cancel()
        handoff = nil

        let outstanding = pending
        pending.removeAll()
        for (_, continuation) in outstanding {
            continuation.resume(throwing: RPCError.transport(error))
        }

        gridsContinuation.finish()
        bellsContinuation.finish()
        documentStatesContinuation.finish()
        progressUpdatesContinuation.finish()
        backgroundOptionsContinuation.finish()
        recentFilePathsContinuation.finish()
        inboundContinuation.finish()
        io = nil
    }

    // MARK: Message classification

    // MessagePack-RPC envelopes: request [0, id, method, args],
    // response [1, id, error, result], notification [2, method, args].

    private func isRequest(_ message: [MPValue]) -> Bool {
        message.count == 4 && message[0].integer?.unsigned == 0
            && message[1].integer != nil && message[2].stringValue != nil
            && message[3].arrayValue != nil
    }

    private func isResponse(_ message: [MPValue]) -> Bool {
        message.count == 4 && message[0].integer?.unsigned == 1
            && message[1].integer != nil
    }

    private func isNotification(_ message: [MPValue]) -> Bool {
        message.count == 3 && message[0].integer?.unsigned == 2
            && message[1].stringValue != nil && message[2].arrayValue != nil
    }
}

/// Publishes progress without allowing a state snapshot to displace an unseen
/// completion. The process actor remains authoritative for the latest state,
/// so dropping a snapshot while a completion is pending loses no state.
nonisolated func publishProgressUpdate(
    _ update: ProgressUpdate,
    to continuation: AsyncStream<ProgressUpdate>.Continuation
) {
    switch continuation.yield(update) {
    case .dropped(let displaced)
        where displaced.isCompletion && !update.isCompletion:
        _ = continuation.yield(displaced)
    default:
        break
    }
}

// MARK: - UI attachment

extension NeovimProcess {
    /// A pending restart/connect handoff Neovim requested, if any.
    func pendingHandoff() -> UIHandoff? { ui?.handoff }

    /// The percentage the progress bar should show for the tasks running now,
    /// or nil if there is nothing to show. Asked for after a completed task's
    /// value has been held, to fall back to whatever is still running.
    func progressPercent() -> Int? { ui?.progressPercent }

    /// The outcome of one negotiation request, awaited under a shared deadline.
    private enum AttachOutcome {
        case response(RPCResponse)
        case timedOut
        case transport(RPCTransportError)
    }

    /// Negotiates the API and attaches a UI of the given size.
    ///
    /// Runs negotiation and attachment under one shared deadline:
    /// `nvim_get_api_info` → validate → `nvim_set_client_info` →
    /// pre-attach Lua setup → `nvim_ui_attach`, attaching only the options
    /// Neovim supports. Post-attach setup has fresh deadlines that pause for an
    /// answerable startup prompt. Redraw notifications continue to feed `grids`
    /// while those requests wait.
    ///
    /// `channelConfig` holds the channel properties a `:restart` handed over.
    /// They are restored with `nvim_chan_set` before attaching, as Neovim asks,
    /// so a session that quit when its UI disconnected still does. Only Neovim
    /// 0.13 or newer sends them, and only one that has `nvim_chan_set` gets
    /// the call.
    ///
    /// A launch through a login shell waits for the handoff first, with no
    /// deadline: the deadline is for Neovim, and a login profile may take
    /// as long as it takes. Ending the launch ends that wait.
    func uiAttach(width: Int, height: Int, options: UIOptions,
                  channelConfig: MPValue? = nil,
                  timeout: Duration = .seconds(5)) async -> UIAttachResult {
        let controller = ui ?? UIController(
            limits: limits,
            onBell: { [bellsContinuation] bell in
                bellsContinuation.yield(bell)
            })
        ui = controller

        // Once this returns, Neovim has answered, or never will.
        defer { pipedInputPending.withLock { $0 = false } }
        await waitForHandoff()
        let deadline = ContinuousClock.now.advanced(by: timeout)

        let apiOutcome = await requestWaiting("nvim_get_api_info", [], until: deadline)
        guard case .response(let api) = apiOutcome, !api.isError else {
            return attachFailure(
                apiOutcome, String(localized: "API negotiation"))
        }

        let (validation, capabilities) = validateAPIMetadata(api.result, requested: options)
        guard validation.status == .success else { return validation }
        channelID = capabilities.channelID

        if let channelConfig,
           capabilities.functions.contains("nvim_chan_set") {
            await restoreChannelConfig(channelConfig, until: deadline)
        }

        let clientOutcome = await requestWaiting(
            "nvim_set_client_info", clientInfoArguments(), until: deadline)
        guard case .response(let client) = clientOutcome, !client.isError else {
            return attachFailure(
                clientOutcome, String(localized: "Client registration"))
        }

        // Install this before attaching: a spawned Neovim resumes startup as
        // soon as a UI attaches, and startup file reads must not race setup.
        let recentFilesOutcome = await requestWaiting(
            "nvim_exec_lua",
            [.string(Self.recentFilesAutocmdLua), .array([])],
            until: deadline)
        guard case .response(let recentFiles) = recentFilesOutcome,
              !recentFiles.isError else {
            return attachFailure(
                recentFilesOutcome, String(localized: "Recent-files setup"))
        }

        // Install this before attaching, so the attach's first flush already
        // shows the mode it reports.
        let modeOutcome = await requestWaiting(
            "nvim_exec_lua", [.string(Self.modeAutocmdLua), .array([])],
            until: deadline)
        guard case .response(let mode) = modeOutcome, !mode.isError else {
            return attachFailure(modeOutcome, String(localized: "Mode setup"))
        }

        // Install this before attaching so it observes this channel's UIEnter.
        // Neovim delays the event until after VimEnter during embedded startup,
        // and fires it during attachment for an existing server.
        let startupOutcome = await requestWaiting(
            "nvim_exec_lua",
            [.string(Self.startupAutocmdLua),
             .array([.int(MPInteger(capabilities.channelID))])],
            until: deadline)
        guard case .response(let startup) = startupOutcome,
              !startup.isError else {
            await abandonGUIStartup(channelID: capabilities.channelID)
            return attachFailure(
                startupOutcome, String(localized: "Startup setup"))
        }

        var attachOptions = supportedOptions(requested: options,
                                             supported: capabilities.uiOptions)
        // Not listed among the UI options, but every supported Neovim has it.
        if hasPipedInput {
            attachOptions.append((.string("stdin_fd"),
                                  .int(MPInteger(Int64(
                                      Spawn.pipedInputDescriptor)))))
        }
        let attachArgs: [MPValue] = [.int(MPInteger(width)),
                                     .int(MPInteger(height)), .map(attachOptions)]
        startupPromptVisible = false
        let drawTick = ui?.globalGrid.drawTick ?? 0
        let attachOutcome = await requestWaitingForStartupInput(
            "nvim_ui_attach", attachArgs, after: drawTick, until: deadline)
        guard case .response(let attached) = attachOutcome, !attached.isError else {
            await abandonGUIStartup(channelID: capabilities.channelID)
            return attachFailure(
                attachOutcome, String(localized: "UI attachment"))
        }
        pipedInputAttached = true

        let setupScripts = [
            (String(localized: "Document-state setup"),
             Self.documentStateAutocmdLua),
            (String(localized: "Progress setup"),
             Self.progressAutocmdLua),
            (String(localized: "File-menu setup"),
             Self.fileHelpersLua),
            (String(localized: "Find setup"),
             Self.findHelpersLua),
        ]
        for (operation, lua) in setupScripts {
            let drawTick = ui?.globalGrid.drawTick ?? 0
            let setupDeadline = ContinuousClock.now.advanced(by: timeout)
            // Neovim reads piped text after attaching, answering nothing
            // until the pipe ends, however long the writer takes. The first
            // request after attaching waits that out; the rest are answered
            // once it has been.
            let outlastsDeadline = readingPipedInput
            let outcome = await requestWaitingForStartupInput(
                "nvim_exec_lua", [.string(lua), .array([])],
                after: drawTick, until: setupDeadline,
                outlastsDeadline: outlastsDeadline)
            pipedInputPending.withLock { $0 = false }
            guard case .response(let response) = outcome,
                  !response.isError else {
                await abandonGUIStartup(channelID: capabilities.channelID)
                return attachFailure(outcome, operation)
            }
        }

        var result = validation
        result.status = .success
        return result
    }

    /// Restores channel properties a `:restart` handed over, on this
    /// connection's channel.
    ///
    /// Not fatal: a property left unrestored changes what happens when the
    /// UI disconnects, not whether the session works. `nvim_chan_set` is a
    /// fast call, answered at once, so it gets its own short wait, cut from
    /// the attach deadline: a slow reply must not use up the time the
    /// requests after it need. Nothing is sent once that deadline has
    /// passed. A wait that runs out leaves the outcome unknown: the request
    /// was sent, unless the deadline passed in that same instant, and Neovim
    /// may still apply it.
    private func restoreChannelConfig(
        _ config: MPValue, until deadline: ContinuousClock.Instant
    ) async {
        let now = ContinuousClock.now
        guard now < deadline else {
            Log.rpc.error(
                "Channel properties not restored: attach deadline passed")
            return
        }
        let wait = min(deadline, now.advanced(by: .milliseconds(250)))
        switch await requestWaiting(
            "nvim_chan_set", [.int(0), config], until: wait
        ) {
        case .response(let response):
            if response.isError {
                let detail = String(describing: response.error)
                Log.rpc.error("Could not restore channel properties: \(detail)")
            }
        case .timedOut:
            Log.rpc.error(
                "No timely reply restoring channel properties; outcome unknown")
        case .transport(let error):
            Log.rpc.error("Could not restore channel properties: \(error)")
        }
    }

    /// Lets the matching UIEnter hook schedule GUI configuration. Call this
    /// only after input forwarding is ready, because ginit.vim may prompt.
    func activateGUIStartup() async {
        guard !startupActivationStarted else { return }
        startupActivationStarted = true
        guard let channelID else {
            if let grid = ui?.startupDidComplete() {
                gridsContinuation.yield(grid)
            }
            return
        }
        do {
            let response = try await request(
                "nvim_exec_lua",
                [.string(Self.activateStartupLua),
                 .array([.int(MPInteger(channelID))])])
            if response.isError {
                let detail = String(describing: response.error)
                Log.rpc.error("Could not activate GUI startup: \(detail)")
                if let grid = ui?.startupDidComplete() {
                    gridsContinuation.yield(grid)
                }
            }
        } catch {
            Log.rpc.error("Could not activate GUI startup: \(error)")
            if let grid = ui?.startupDidComplete() {
                gridsContinuation.yield(grid)
            }
        }
    }

    /// Publishes the initial effective appearance before ginit.vim runs.
    func publishOSAppearance(_ appearance: OSAppearance) async {
        do {
            let response = try await request(
                "nvim_exec_lua", Self.osAppearanceArguments(appearance))
            if response.isError {
                let detail = String(describing: response.error)
                Log.rpc.error("Could not publish OS appearance: \(detail)")
            }
        } catch {
            Log.rpc.error("Could not publish OS appearance: \(error)")
        }
    }

    private static func osAppearanceArguments(
        _ appearance: OSAppearance
    ) -> [MPValue] {
        [.string(osAppearanceLua), .array([.int(MPInteger(appearance.rawValue))])]
    }

    /// Opens a URL the way `gx` does, waiting briefly so a failed open is
    /// reported in Neovim rather than lost.
    private static let openLinkLua = """
        local cmd, err = vim.ui.open(...)
        local result = cmd and cmd:wait(1000)
        if result and result.code ~= 0 then
          local detail = vim.trim(result.stderr or '')
          if result.code == 124 then detail = 'timeout'
          elseif detail == '' then detail = 'exit ' .. result.code end
          err = 'vim.ui.open: ' .. detail
        end
        if err then vim.notify(err, vim.log.levels.ERROR) end
        """

    private static let osAppearanceLua = """
        local appearance = ...
        if vim.g.nvmm_os_appearance == appearance then return end
        vim.g.nvmm_os_appearance = appearance
        vim.api.nvim_exec_autocmds('User', {
          pattern = 'NvmmOSAppearanceChanged',
          modeline = false,
        })
        """

    private func abandonGUIStartup(channelID: UInt64) async {
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(250))
        _ = await requestWaiting(
            "nvim_exec_lua",
            [.string(Self.cleanupStartupLua),
             .array([.int(MPInteger(channelID))])],
            until: deadline)
    }

    /// Reports the current buffer's name and edited state. Buffer and window
    /// entry cover switches, read/new events cover `:edit` reusing the current
    /// buffer, `BufFilePost` covers a rename in place, and `BufWritePost`
    /// rechecks whether a newly named item now exists. The trailing call seeds
    /// the initial state.
    ///
    /// The event list is filtered to what the attached Neovim actually has, in
    /// the same spirit as the `##Progress` guard below. `nvim_create_autocmd`
    /// rejects the whole call on the first unknown event, and one missing name
    /// would otherwise fail this setup and take the UI attachment down with it
    /// — which is what an external Neovim newer than the bundled one does:
    /// `BufModifiedSet` was removed after 0.12. Filtering degrades the reported
    /// state instead of refusing to attach.
    private static let documentStateAutocmdLua = """
        local group = vim.api.nvim_create_augroup(
          'NvmmDocumentState', {clear=true})
        local sent_path, sent_modified
        local function notify(force)
          local path = vim.api.nvim_buf_get_name(0)
          local modified = vim.bo.modified
          if not force and path == sent_path
             and modified == sent_modified then return end
          sent_path, sent_modified = path, modified
          vim.rpcnotify(0, 'document_state', path, modified)
        end
        local function notify_changed()
          notify(false)
        end
        local events = {}
        for _, event in ipairs({'BufModifiedSet', 'BufEnter', 'BufFilePost',
                                'BufNewFile', 'BufReadPost', 'WinEnter'}) do
          if vim.fn.exists('##' .. event) == 1 then
            events[#events + 1] = event
          end
        end
        if #events > 0 then
          vim.api.nvim_create_autocmd(
            events, {group=group, callback=notify_changed})
        end
        vim.api.nvim_create_autocmd('BufWritePost',
          {group=group, callback=function() notify(true) end})
        vim.api.nvim_create_autocmd('OptionSet',
          {group=group, pattern='modified', callback=notify_changed})
        notify(false)
        """

    /// Installs the autocmd that forwards Neovim's `Progress` events over RPC
    /// (consumed on `progressUpdates`), for the window's progress bar. The
    /// event carries the task's id, status, and percentage in `ev.data`.
    /// Guarded on the event existing, so an older Neovim without it simply
    /// reports no progress.
    ///
    /// A plugin's events are passed through unchanged. Neovim's own (source
    /// "nvim") are forwarded only for a task that reports a real
    /// percentage, as a slow `:write` or `:edit` does from 0.13. The rest
    /// carry none: 0.12 reports every `:w` and indent as 0%, which would
    /// flash an empty bar, and 0.13 sends indent and completion without
    /// one. A forwarded task's final event is forwarded too, so the bar does
    /// not stall; a success without a percentage is sent as 100%, so the bar
    /// fills rather than vanishing short of it. A task that reaches 100%
    /// while running is finished already, so its final event is dropped.
    private static let progressAutocmdLua = """
        if vim.fn.exists('##Progress') ~= 1 then return end
        local group = vim.api.nvim_create_augroup('NvmmProgress', {clear=true})
        local shown = {}
        vim.api.nvim_create_autocmd('Progress', {group=group,
          callback=function(ev)
            local data = ev.data
            if data.source == 'nvim' then
              local id = data.id
              -- An event fired by hand may have none.
              if id == nil then return end
              if data.status == 'running' then
                if not shown[id] and (data.percent or 0) <= 0 then return end
                shown[id] = (data.percent or 0) < 100 or nil
              else
                if not shown[id] then return end
                shown[id] = nil
                if data.status == 'success' and data.percent == nil then
                  data.percent = 100
                end
              end
            end
            vim.rpcnotify(0, 'progress', data)
          end})
        """

    /// Reports each mode change, and the mode at attach: a server that
    /// another UI is using may not be in Normal mode.
    private static let modeAutocmdLua = """
        local group = vim.api.nvim_create_augroup('NvmmMode', {clear=true})
        vim.api.nvim_create_autocmd('ModeChanged', {group=group,
          callback=function()
            vim.rpcnotify(0, 'mode_changed', vim.v.event.new_mode)
          end})
        vim.rpcnotify(0, 'mode_changed', vim.api.nvim_get_mode().mode)
        """

    /// Reports successful reads and writes of ordinary local files. This is
    /// deliberately narrower than buffer visits: switching to a loaded buffer
    /// does not make it a newly opened document.
    private static let recentFilesAutocmdLua = """
        local group = vim.api.nvim_create_augroup(
          'NvmmRecentFiles', {clear=true})
        local function notify(ev)
          if vim.bo[ev.buf].buftype ~= '' then return end
          local path = vim.api.nvim_buf_get_name(ev.buf)
          if path == '' or vim.fn.filereadable(path) ~= 1 then return end
          vim.rpcnotify(0, 'recent_file', vim.fn.fnamemodify(path, ':p'))
        end
        vim.api.nvim_create_autocmd({'BufReadPost', 'BufWritePost'},
          {group=group, callback=notify})
        """

    /// Records this channel's UIEnter without doing work that could block the
    /// nvim_ui_attach request. Activation later schedules GUI configuration.
    private static let startupAutocmdLua = """
        local channel = ...
        local states = rawget(_G, '__nvmm_startup')
        if not states then
          states = {}
          _G.__nvmm_startup = states
        end
        local state = {entered=false, activated=false, scheduled=false}
        states[channel] = state
        local group = vim.api.nvim_create_augroup(
          'NvmmStartup' .. channel, {clear=true})
        local background_group = vim.api.nvim_create_augroup(
          'NvmmBackground' .. channel, {clear=true})
        local last_background
        local function notify_background()
          local background = vim.o.background
          if background == last_background then return end
          last_background = background
          vim.rpcnotify(channel, 'background_option', background)
        end
        vim.api.nvim_create_autocmd('OptionSet', {
          group=background_group, pattern='background',
          callback=notify_background})
        vim.api.nvim_create_autocmd('SafeState', {
          group=background_group, callback=notify_background})
        vim.api.nvim_create_autocmd('UILeave', {
          group=background_group,
          callback=function()
            if vim.v.event.chan ~= channel then return end
            vim.schedule(function()
              pcall(vim.api.nvim_del_augroup_by_id, background_group)
            end)
          end,
        })
        local function cleanup()
          states[channel] = nil
          pcall(vim.api.nvim_del_augroup_by_id, group)
        end
        local function echo_error(err)
          local chunks = {{tostring(err), 'ErrorMsg'}}
          if not pcall(vim.api.nvim_echo,
              chunks, true, {_truncate=true}) then
            pcall(vim.api.nvim_echo, chunks, true, {})
          end
        end
        local function user_config_disabled()
          for i, arg in ipairs(vim.v.argv) do
            if arg == '--' then break end
            if arg == '-u' then
              local config = vim.v.argv[i + 1]
              return config == 'NONE' or config == 'NORC'
            end
          end
          return false
        end
        local function source_ginit()
          local catch = string.format(
            'lua local s=_G.__nvmm_startup[%d]; '
              .. 's.error=vim.v.exception; '
              .. 's.throwpoint=vim.v.throwpoint', channel)
          if not user_config_disabled() then
            vim.cmd('try\\nruntime! ginit.vim\\ncatch\\n'
              .. catch .. '\\nendtry')
          end
          local err = state.error
          local point = state.throwpoint or ''
          if err and point ~= '' then
            err = err .. '\\n' .. point
          end
          if err then
            echo_error(err)
          end
        end
        local function maybe_schedule()
          if not state.entered or not state.activated
             or state.scheduled then return end
          state.scheduled = true
          vim.schedule(function()
            local ok, err = pcall(source_ginit)
            if not ok then echo_error(err) end
            cleanup()
            pcall(vim.cmd, 'redraw')
            notify_background()
            vim.rpcnotify(channel, 'startup_complete')
          end)
        end
        state.activate = function()
          state.activated = true
          maybe_schedule()
        end
        vim.api.nvim_create_autocmd('UIEnter', {
          group=group,
          callback=function()
            if vim.v.event.chan ~= channel then return false end
            state.entered = true
            maybe_schedule()
            return true
          end,
        })
        vim.api.nvim_create_autocmd('UILeave', {
          group=group,
          callback=function()
            if vim.v.event.chan == channel and not state.scheduled then
              cleanup()
            end
          end,
        })
        """

    private static let cleanupStartupLua = """
        local channel = ...
        local states = rawget(_G, '__nvmm_startup')
        if states then states[channel] = nil end
        pcall(vim.api.nvim_del_augroup_by_name,
          'NvmmStartup' .. channel)
        pcall(vim.api.nvim_del_augroup_by_name,
          'NvmmBackground' .. channel)
        """

    /// Activates GUI startup only after the window is able to answer prompts.
    private static let activateStartupLua = """
        local channel = ...
        local states = rawget(_G, '__nvmm_startup')
        local state = states and states[channel]
        -- Missing state means startup cannot source ginit.vim. Swift logs the
        -- error and releases first paint so the window remains usable.
        if not state then error('GUI startup state is missing') end
        state.activate()
        """

    /// Points Neovim's `g:clipboard` provider at this UI, so the `+`/`*`
    /// registers route through the `clipboard_get`/`clipboard_set` request
    /// handlers. Resolves this UI's channel by its client name (set in
    /// `clientInfoArguments`) rather than hard-coding it, so it survives a
    /// future reconnect. Register the handlers before calling this.
    func installClipboardProvider() async {
        let lua = """
            local function channel()
              for _, ui in ipairs(vim.api.nvim_list_uis()) do
                local client = vim.api.nvim_get_chan_info(ui.chan).client
                if type(client) == 'table' and client.name == 'Nvmm' then
                  return ui.chan
                end
              end
              error('Nvmm clipboard provider: no attached Nvmm UI')
            end
            local function set(lines, regtype)
              return vim.rpcrequest(channel(), 'clipboard_set', lines, regtype)
            end
            local function get()
              return vim.rpcrequest(channel(), 'clipboard_get')
            end
            vim.g.clipboard = {
              name = 'Nvmm',
              copy = { ['+'] = set, ['*'] = set },
              paste = { ['+'] = get, ['*'] = get },
            }
            -- Neovim caches the clipboard provider on first access, which
            -- happens eagerly at startup when 'clipboard' is unnamed/
            -- unnamedplus -- before this UI sets g:clipboard. Re-run the
            -- provider detection so the register operations pick up this
            -- provider instead of the built-in pbcopy/pbpaste.
            pcall(vim.fn['provider#clipboard#Executable'])
            """
        // Awaited (not fire-and-forget) so `g:clipboard` is in place before the
        // window becomes interactive, and so a setup failure surfaces here
        // rather than silently leaving Neovim on its default provider.
        do {
            let response = try await request("nvim_exec_lua", [.string(lua), .array([])])
            if response.isError {
                let detail = String(describing: response.error)
                Log.rpc.error("Clipboard provider setup failed: \(detail)")
            }
        } catch {
            Log.rpc.error("Clipboard provider setup failed: \(error)")
        }
    }

    /// Issues a request and awaits its response or the shared deadline,
    /// whichever comes first. A timeout cancels the in-flight request.
    private func requestWaiting(_ method: String, _ arguments: [MPValue],
                                until deadline: ContinuousClock.Instant) async -> AttachOutcome {
        let remaining = ContinuousClock.now.duration(to: deadline)
        if remaining <= .zero { return .timedOut }

        return await withTaskGroup(of: AttachOutcome.self) { group in
            group.addTask {
                await self.requestOutcome(method, arguments)
            }
            group.addTask {
                try? await Task.sleep(for: remaining)
                return .timedOut
            }
            let first = await group.next() ?? .transport(.connectionClosed)
            group.cancelAll()
            return first
        }
    }

    /// Waits through startup input without hiding it behind an RPC timeout. A
    /// new prompt-mode grid or a reported input wait makes the current grid
    /// safe to reveal while the original request remains pending. With
    /// `outlastsDeadline`, the request keeps waiting past its deadline even
    /// without either.
    private func requestWaitingForStartupInput(
        _ method: String, _ arguments: [MPValue],
        after drawTick: UInt64,
        until deadline: ContinuousClock.Instant,
        outlastsDeadline: Bool = false
    ) async -> AttachOutcome {
        let remaining = ContinuousClock.now.duration(to: deadline)
        if remaining <= .zero { return .timedOut }

        let outcome = await withTaskGroup(of: AttachOutcome?.self) { group in
            group.addTask {
                await self.requestOutcome(method, arguments)
            }
            group.addTask {
                do { try await Task.sleep(for: remaining) } catch { return nil }
                guard await self.showStartupInput(after: drawTick)
                        || outlastsDeadline else {
                    return .timedOut
                }
                return nil
            }
            while let candidate = await group.next() {
                guard let outcome = candidate else { continue }
                group.cancelAll()
                return outcome
            }
            return .transport(.connectionClosed)
        }
        startupPromptVisible = false
        return outcome
    }

    private func requestOutcome(
        _ method: String, _ arguments: [MPValue]
    ) async -> AttachOutcome {
        do {
            return .response(try await request(method, arguments))
        } catch let error as RPCError {
            switch error {
            case .transport(let transport): return .transport(transport)
            }
        } catch {
            return .transport(.connectionClosed)
        }
    }

    private func showStartupInput(after drawTick: UInt64) async -> Bool {
        guard !Task.isCancelled else { return false }
        guard let grid = ui?.globalGrid, grid.drawTick > 0 else { return false }
        if !grid.showsInputPrompt || grid.drawTick <= drawTick {
            guard await isBlockedAwaitingInput() else { return false }
        }
        guard !Task.isCancelled else { return false }
        startupPromptVisible = true
        gridsContinuation.yield(grid)
        return true
    }

    func hasPendingStartupPrompt() -> Bool {
        startupPromptVisible
    }

    private func attachFailure(_ outcome: AttachOutcome, _ operation: String) -> UIAttachResult {
        var result = UIAttachResult()
        switch outcome {
        case .response(let response):
            result.status = .rpcError
            result.message = String(localized:
                "\(operation) was rejected by Neovim")
            result.rpcError = response.error
        case .timedOut:
            result.status = .timedOut
            result.message = String(localized: "\(operation) timed out")
        case .transport(let error):
            result.status = .transportError
            result.message = String(localized:
                "\(operation) failed because the RPC connection closed")
            result.transportError = error
            switch error {
            case .readFailed(let code), .writeFailed(let code): result.systemError = code
            case .connectionClosed, .protocolViolation: break
            }
        }
        return result
    }

    /// The `nvim_set_client_info` arguments identifying this UI client.
    private func clientInfoArguments() -> [MPValue] {
        // The app version, such as 1.8.0, as major, minor, and patch numbers.
        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let numbers = appVersion.split(separator: ".")
            .map { Int($0) }.prefix { $0 != nil }.compactMap { $0 }
        let version: MPValue = .map(zip(["major", "minor", "patch"], numbers)
            .map { (.string($0), .int(MPInteger($1))) })
        // Declares the reverse-RPC methods dispatched by `handleRequest`, so
        // channel inspection describes them; the `nargs` count matches.
        let methods: MPValue = .map([
            (.string("clipboard_get"), .map([(.string("nargs"), .int(0))])),
            (.string("clipboard_set"), .map([(.string("nargs"), .int(2))])),
        ])
        let attributes: MPValue = .map([(.string("license"), .string("MIT"))])
        return [.string("Nvmm"), version, .string("ui"), methods, attributes]
    }

    /// The requested options intersected with what Neovim supports, as map pairs.
    private func supportedOptions(requested: UIOptions,
                                  supported: [String]) -> [(MPValue, MPValue)] {
        var pairs: [(MPValue, MPValue)] = []
        for (name, value) in requestedOptionList(requested) where supported.contains(name) {
            pairs.append((.string(name), .bool(value)))
        }
        return pairs
    }
}

// MARK: - Transport I/O

/// Byte-level transport for one connection, confined to a single serial queue.
///
/// All mutable state below is touched only on `queue`, which is what makes the
/// `@unchecked Sendable` conformance sound. The read source runs for the life of
/// the connection; the write source is resumed only while `outgoing` is non-empty
/// so an idle connection does not spin. Event and cancel handlers retain `self`,
/// so the transport stays alive until both sources finish cancelling, at which
/// point the descriptors are closed and the retain cycle is broken.
private nonisolated final class TransportIO: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.nvmm.rpc", qos: .userInitiated)
    private let readFD: Int32
    private let writeFD: Int32
    private let limits: RPCResourceLimits
    private let emit: @Sendable (Inbound) -> Void

    private var readSource: DispatchSourceRead!
    private var writeSource: DispatchSourceWrite!
    private var readResumed = true
    private var writeResumed = false
    private var outgoing: [[UInt8]] = []
    private var outgoingHead = 0
    private var outgoingOffset = 0
    private var outgoingBytes = 0
    private var inboundQueuedBytes = 0
    private var readBuffer = [UInt8](repeating: 0, count: 16384)
    private var closed = false
    /// Set once a write fails with EPIPE. Later output is dropped, while
    /// reading goes on until EOF ends the connection.
    private var peerStoppedReading = false
    private var pendingCancels = 2

    init(readFD: Int32, writeFD: Int32, limits: RPCResourceLimits,
         emit: @escaping @Sendable (Inbound) -> Void) {
        self.readFD = readFD
        self.writeFD = writeFD
        self.limits = limits
        self.emit = emit

        setNonBlocking(readFD)
        if writeFD != readFD { setNonBlocking(writeFD) }
        // A write after Neovim exits fails with EPIPE instead of raising
        // SIGPIPE, which would terminate the app. Works on pipes and sockets.
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)

        readSource = DispatchSource.makeReadSource(fileDescriptor: readFD, queue: queue)
        writeSource = DispatchSource.makeWriteSource(fileDescriptor: writeFD, queue: queue)

        readSource.setEventHandler { self.canRead() }
        writeSource.setEventHandler { self.canWrite() }
        readSource.setCancelHandler { self.sourceCancelled() }
        writeSource.setCancelHandler { self.sourceCancelled() }

        // The read source runs immediately; the write source waits for data.
        readSource.resume()
    }

    /// Queues bytes to be written. Resumes the write source if it was idle.
    func send(_ bytes: [UInt8]) {
        queue.async {
            guard !self.closed, !self.peerStoppedReading else { return }
            guard bytes.count <=
                    self.limits.maximumOutboundQueuedBytes -
                    self.outgoingBytes
            else {
                self.beginShutdown(.protocolViolation)
                return
            }
            self.outgoing.append(bytes)
            self.outgoingBytes += bytes.count
            if !self.writeResumed {
                self.writeSource.resume()
                self.writeResumed = true
            }
        }
    }

    /// Returns credit after the process actor has consumed an inbound chunk.
    func didConsumeInbound(_ count: Int) {
        queue.async {
            self.inboundQueuedBytes -= count
            assert(self.inboundQueuedBytes >= 0)
            if !self.closed, !self.readResumed,
               self.inboundQueuedBytes <= self.limits.inboundResumeBytes {
                self.readSource.resume()
                self.readResumed = true
            }
        }
    }

    /// Begins an orderly shutdown: reports the disconnect, then cancels both
    /// sources. The descriptors are closed once both cancellations complete.
    func shutdown(_ error: RPCTransportError) {
        queue.async { self.beginShutdown(error) }
    }

    // MARK: Queue-confined

    private func setNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }

    private func canRead() {
        guard !closed else { return }
        var count = -1
        readBuffer.withUnsafeMutableBytes { raw in
            let credit = limits.maximumInboundQueuedBytes - inboundQueuedBytes
            repeat {
                count = read(readFD, raw.baseAddress, min(raw.count, credit))
            } while count == -1 && errno == EINTR
        }

        if count > 0 {
            inboundQueuedBytes += count
            emit(.data(Array(readBuffer[0..<count])))
            if inboundQueuedBytes >= limits.maximumInboundQueuedBytes {
                readSource.suspend()
                readResumed = false
            }
            return
        }
        if count == 0 {
            beginShutdown(.connectionClosed)
            return
        }
        let error = errno
        if error == EAGAIN || error == EWOULDBLOCK { return }
        beginShutdown(.readFailed(errno: error))
    }

    private func canWrite() {
        guard !closed else { return }
        if outgoingHead == outgoing.count {
            if writeResumed {
                writeSource.suspend()
                writeResumed = false
            }
            return
        }

        var written = -1
        outgoing[outgoingHead].withUnsafeBytes { raw in
            repeat {
                written = write(writeFD,
                                raw.baseAddress?.advanced(by: outgoingOffset),
                                raw.count - outgoingOffset)
            } while written == -1 && errno == EINTR
        }

        if written == -1 {
            let error = errno
            if error == EPIPE {
                stopWriting()
            } else if error != EAGAIN && error != EWOULDBLOCK {
                beginShutdown(.writeFailed(errno: error))
            }
            return
        }

        outgoingOffset += written
        outgoingBytes -= written
        if outgoingOffset == outgoing[outgoingHead].count {
            outgoingHead += 1
            outgoingOffset = 0
            if outgoingHead == outgoing.count {
                outgoing.removeAll(keepingCapacity: true)
                outgoingHead = 0
                writeSource.suspend()
                writeResumed = false
            } else if outgoingHead > 1_024,
                      outgoingHead * 2 > outgoing.count {
                outgoing.removeFirst(outgoingHead)
                outgoingHead = 0
            }
        }
    }

    /// Handles EPIPE: Neovim stopped reading. It closes an RPC channel's input
    /// only with its output (on exit, or `chanclose()`, which refuses to close
    /// just one), so EOF follows. Ending the connection here would discard
    /// what Neovim wrote that is not yet read, such as a final redraw or a
    /// `:restart` handoff. So writing stops, and reading continues until EOF
    /// reports an orderly close.
    private func stopWriting() {
        peerStoppedReading = true
        outgoing.removeAll()
        outgoingHead = 0
        outgoingOffset = 0
        outgoingBytes = 0
        if writeResumed {
            writeSource.suspend()
            writeResumed = false
        }
    }

    private func beginShutdown(_ error: RPCTransportError) {
        guard !closed else { return }
        closed = true
        emit(.disconnected(error))

        if !readResumed {
            readSource.resume()
            readResumed = true
        }
        readSource.cancel()
        // A suspended source must be resumed before it can be cancelled.
        if !writeResumed {
            writeSource.resume()
            writeResumed = true
        }
        writeSource.cancel()
    }

    private func sourceCancelled() {
        pendingCancels -= 1
        // Close only after both sources have finished cancelling, so neither is
        // still watching a descriptor that has been closed.
        guard pendingCancels == 0 else { return }
        close(readFD)
        if writeFD != readFD { close(writeFD) }
    }
}
