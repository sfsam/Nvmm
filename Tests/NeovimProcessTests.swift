//
//  NvmmTests
//  NeovimProcessTests.swift
//
//  Transport tests. The socketpair-based cases drive the actor deterministically
//  without Neovim: a controlled peer holds the far end and never (or selectively)
//  responds, exercising the timeout, disconnect, and inbound-request paths. The
//  remaining cases run a real bundled Neovim: startup and ginit ordering,
//  blocked-input handling, saving, and undo.
//

import XCTest
import Darwin
@testable import Nvmm

private actor StartupGridProbe {
    private(set) var hasDrawn = false
    private(set) var startupGrid: Grid?

    func record(_ grid: Grid) {
        hasDrawn = true
        if grid.startupComplete { startupGrid = grid }
    }
}

final class NeovimProcessTests: XCTestCase {

    private nonisolated final class StandardErrorSink:
        @unchecked Sendable {
        private let lock = NSLock()
        private var output: StandardErrorCapture.Output?
        let expectation: XCTestExpectation

        init(expectation: XCTestExpectation) {
            self.expectation = expectation
        }

        func receive(_ output: StandardErrorCapture.Output) {
            lock.lock()
            self.output = output
            lock.unlock()
            expectation.fulfill()
        }

        func received() -> StandardErrorCapture.Output? {
            lock.lock()
            defer { lock.unlock() }
            return output
        }
    }

    func testAbnormalNeovimExitDescriptions() {
        XCTAssertNil(abnormalNeovimExitDescription(nil))
        XCTAssertNil(abnormalNeovimExitDescription(.exited(status: 0)))
        XCTAssertEqual(
            abnormalNeovimExitDescription(.exited(status: 7)),
            "Neovim exited with status 7.")
        XCTAssertEqual(
            abnormalNeovimExitDescription(.signaled(signal: SIGKILL)),
            "Neovim was terminated by signal 9.")
        XCTAssertEqual(
            abnormalNeovimExitDescription(.waitFailed(errno: ECHILD)),
            "Nvmm could not determine how Neovim exited (errno \(ECHILD)).")
    }

    func testLoginShellFailureDescriptions() {
        let lines = (1...7).map { "line \($0)" }.joined(separator: "\n")
        XCTAssertEqual(
            loginShellFailureDescription(LaunchFailure(
                path: "/bin/zsh", termination: .exited(status: 3),
                standardError: lines)),
            "Your login shell, /bin/zsh, exited with status 3 before it "
                + "started Neovim. Check your login profile.\n\n"
                + "line 3\nline 4\nline 5\nline 6\nline 7")
        XCTAssertEqual(
            loginShellFailureDescription(LaunchFailure(
                path: "/bin/zsh", termination: .signaled(signal: SIGKILL),
                standardError: "")),
            "Your login shell, /bin/zsh, was terminated by signal 9 before "
                + "it started Neovim. Check your login profile.")
        XCTAssertEqual(
            loginShellFailureDescription(LaunchFailure(
                path: "/bin/zsh", termination: .waitFailed(errno: ECHILD),
                standardError: "")),
            "Your login shell, /bin/zsh, ended before it started Neovim. "
                + "Check your login profile.")
    }

    func testTransportDisconnectDescriptions() {
        XCTAssertNil(transportDisconnectDescription(
            nil, ownsServer: true, expected: false))
        XCTAssertNil(transportDisconnectDescription(
            .connectionClosed, ownsServer: true, expected: false))
        XCTAssertNil(transportDisconnectDescription(
            .readFailed(errno: EIO), ownsServer: false, expected: true))
        XCTAssertEqual(
            transportDisconnectDescription(
                .readFailed(errno: EIO),
                ownsServer: true,
                expected: false),
            "Communication with Neovim failed: read failed (errno \(EIO)). "
                + "The embedded session ended. Unsaved changes may be "
                + "recoverable from a swap file.")
        XCTAssertEqual(
            transportDisconnectDescription(
                .protocolViolation,
                ownsServer: true,
                expected: false),
            "Nvmm closed the connection because RPC traffic could not be "
                + "processed safely. The embedded session ended. Unsaved "
                + "changes may be recoverable from a swap file.")
        XCTAssertEqual(
            transportDisconnectDescription(
                .connectionClosed,
                ownsServer: false,
                expected: false),
            "The connection to the remote Neovim server closed. "
                + "The server may still be running.")
        XCTAssertEqual(
            transportDisconnectDescription(
                .writeFailed(errno: EPIPE),
                ownsServer: false,
                expected: false),
            "Communication with the remote Neovim server failed: "
                + "write failed (errno \(EPIPE)). "
                + "The server may still be running.")
    }

    func testSpawnCapturesStandardError() async throws {
        let received = expectation(description: "stderr event")
        let sink = StandardErrorSink(expectation: received)
        let process = NeovimProcess { event in
            StandardErrorCapture.log(event)
            sink.receive(event)
        }

        try await process.spawn(
            path: "/bin/sh",
            argv: [
                "/bin/sh", "-c",
                "printf 'shell failure\\n' >&2",
            ])
        await fulfillment(of: [received], timeout: 2)
        XCTAssertEqual(
            sink.received(),
            .init(text: "shell failure", isTruncated: false))
        await process.disconnect()
    }

    func testSpawnReapsChildSignal() async throws {
        let process = NeovimProcess()
        try await process.spawn(
            path: "/bin/sh",
            argv: ["/bin/sh", "-c", "kill -KILL $$"])

        let termination = await process.childTermination()

        XCTAssertEqual(termination, .signaled(signal: SIGKILL))
        await process.disconnect()
    }

    /// The recorded status is read without waiting: nil while the child
    /// runs, and its exit once the reaper has collected it.
    func testRecordedChildTerminationReportsOnlyAReapedExit() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let process = NeovimProcess()
        try await process.spawn(
            path: "/bin/sh",
            argv: ["/bin/sh", "-c",
                   "while [ ! -e " + spawnShellQuoteArg(marker.path)
                    + " ]; do sleep 0.01; done; exit 11"])

        let running = await process.recordedChildTermination()
        XCTAssertNil(running)

        FileManager.default.createFile(atPath: marker.path, contents: nil)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        var termination: Spawn.Termination?
        while ContinuousClock.now < deadline {
            termination = await process.recordedChildTermination()
            if termination != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(termination, .exited(status: 11))
        await process.disconnect()
    }

    func testTerminateChildAllowsGracefulExit() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let process = NeovimProcess()
        let command = "trap 'exit 23' TERM; : > "
            + spawnShellQuoteArg(marker.path)
            + "; while :; do :; done"
        try await process.spawn(
            path: "/bin/sh",
            argv: ["/bin/sh", "-c", command])
        let ready = await waitForFile(marker)
        XCTAssertTrue(ready)

        let termination = await process.terminateChild()

        XCTAssertEqual(termination, .exited(status: 23))
        await process.disconnect()
    }

    func testTerminateChildEscalatesToKill() async throws {
        let marker = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: marker) }
        let process = NeovimProcess()
        let command = "trap '' TERM; : > "
            + spawnShellQuoteArg(marker.path)
            + "; while :; do :; done"
        try await process.spawn(
            path: "/bin/sh",
            argv: ["/bin/sh", "-c", command])
        let ready = await waitForFile(marker)
        XCTAssertTrue(ready)

        let termination = await process.terminateChild(
            gracePeriod: .milliseconds(50))

        XCTAssertEqual(termination, .signaled(signal: SIGKILL))
        await process.disconnect()
    }

    func testTerminateChildReturnsRecordedExit() async throws {
        let process = NeovimProcess()
        try await process.spawn(
            path: "/bin/sh",
            argv: ["/bin/sh", "-c", "exit 9"])
        let recorded = await process.childTermination()

        let termination = await process.terminateChild()

        XCTAssertEqual(recorded, .exited(status: 9))
        XCTAssertEqual(termination, recorded)
        await process.disconnect()
    }

    func testTerminateChildDoesNotAffectRemoteConnection() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let termination = await process.terminateChild(
            gracePeriod: .milliseconds(1))

        XCTAssertNil(termination)
        await process.disconnect()
    }

    // MARK: Controlled-peer helpers

    /// A server reached by Unix socket, as one that `:restart` started, is
    /// not Nvmm's child, so it is signalled through the socket: `SIGTERM`,
    /// then `SIGKILL` if the connection is still open after the grace period.
    /// Once the connection has closed, nothing is signalled.
    func testTerminateSocketPeerSignalsTheServer() async throws {
        for (trap, signal) in [("", SIGTERM), ("trap '' TERM; ", SIGKILL)] {
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent(
                    "nvmm-\(UUID().uuidString.prefix(8)).sock").path
            defer { unlink(path) }
            let server = Process()
            server.executableURL = URL(fileURLWithPath: "/bin/sh")
            server.arguments = [
                "-c", trap + "exec /usr/bin/nc -lU " + spawnShellQuoteArg(path),
            ]
            try server.run()
            defer {
                if server.isRunning { kill(server.processIdentifier, SIGKILL) }
            }
            let process = NeovimProcess()
            // nc creates the socket file before it listens, so retry.
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(2))
            while true {
                do {
                    try await process.connect(path)
                    break
                } catch let error as NeovimSpawnError
                            where clock.now < deadline
                                && [ENOENT, ECONNREFUSED].contains(error.code) {
                    try? await Task.sleep(for: .milliseconds(10))
                }
            }

            let signalled = await process.terminateSocketPeer(
                gracePeriod: .milliseconds(200))

            XCTAssertTrue(signalled)
            let exitDeadline = clock.now.advanced(by: .seconds(2))
            while server.isRunning, clock.now < exitDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertFalse(server.isRunning)
            XCTAssertEqual(server.terminationReason, .uncaughtSignal)
            XCTAssertEqual(server.terminationStatus, signal)
            while await process.transportTermination() == nil,
                  clock.now < exitDeadline {
                try? await Task.sleep(for: .milliseconds(10))
            }
            let again = await process.terminateSocketPeer(
                gracePeriod: .milliseconds(1))
            XCTAssertFalse(again)
            await process.disconnect()
        }
    }

    /// A socket that was not connected by address has no known peer, so
    /// nothing is signalled.
    func testTerminateSocketPeerSkipsAnAttachedSocket() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let signalled = await process.terminateSocketPeer(
            gracePeriod: .milliseconds(1))

        XCTAssertFalse(signalled)
        await process.disconnect()
    }

    private func waitForFile(
        _ url: URL,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if FileManager.default.fileExists(atPath: url.path) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// A connected socket pair: the client end is handed to the process, the peer
    /// end is driven by the test. The peer has a receive timeout so a missing
    /// response fails the test instead of hanging it.
    private func makeSocketPair() throws -> (client: Int32, peer: Int32) {
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw NeovimTestError() }
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fds[1], SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        return (fds[0], fds[1])
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) throws {
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let count = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if count <= 0 { throw NeovimTestError() }
                offset += count
            }
        }
    }

    private func writeResponse(
        _ fd: Int32, id: UInt64, error: MPValue = .null,
        result: MPValue = .null
    ) throws {
        var writer = MessagePackWriter()
        writer.encodeResponse(id: id, error: error, result: result)
        try writeAll(fd, writer.bytes)
    }

    /// Reads one complete MessagePack value from a blocking descriptor.
    private func readMessage(_ fd: Int32) throws -> MPValue {
        var unpacker = MessagePackUnpacker()
        return try readMessage(fd, unpacker: &unpacker)
    }

    /// Reads one value while retaining any later values from the same read.
    private func readMessage(
        _ fd: Int32, unpacker: inout MessagePackUnpacker
    ) throws -> MPValue {
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0..<1_024 {
            if let value = unpacker.unpack() { return value }
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count <= 0 { break }
            unpacker.feed(buffer[0..<count])
        }
        throw NeovimTestError()
    }

    private func readRequest(
        _ fd: Int32, method: String,
        arguments expectedArguments: [MPValue]? = nil,
        unpacker: inout MessagePackUnpacker
    ) throws -> UInt64 {
        let message = try readMessage(fd, unpacker: &unpacker)
        guard let values = message.arrayValue, values.count == 4,
              values[0].integer?.unsigned == 0,
              let id = values[1].integer?.unsigned,
              values[2].stringValue == method,
              let arguments = values[3].arrayValue else {
            XCTFail("expected request for \(method), got \(message)")
            throw NeovimTestError()
        }
        if let expectedArguments, arguments != expectedArguments {
            XCTFail("unexpected arguments for \(method): \(arguments)")
            throw NeovimTestError()
        }
        return id
    }

    private func compatibleAPIMetadata() -> MPValue {
        let functions = [
            "nvim_set_client_info", "nvim_ui_attach", "nvim_exec_lua",
            "nvim_call_function",
        ].map { MPValue.map([(.string("name"), .string($0))]) }
        let version: MPValue = .map([
            (.string("major"), .int(0)),
            (.string("minor"), .int(12)),
            (.string("patch"), .int(0)),
        ])
        let info: MPValue = .map([
            (.string("version"), version),
            (.string("functions"), .array(functions)),
            (.string("ui_options"), .array([.string("ext_linegrid")])),
        ])
        return .array([.int(1), info])
    }

    private func answerAttachThroughModeSetup(
        _ fd: Int32, unpacker: inout MessagePackUnpacker
    ) throws {
        var id = try readRequest(
            fd, method: "nvim_get_api_info", unpacker: &unpacker)
        try writeResponse(fd, id: id, result: compatibleAPIMetadata())

        id = try readRequest(
            fd, method: "nvim_set_client_info", unpacker: &unpacker)
        try writeResponse(fd, id: id)

        for _ in 0..<2 {
            id = try readRequest(
                fd, method: "nvim_exec_lua", unpacker: &unpacker)
            try writeResponse(fd, id: id)
        }
    }

    private func answerAttachPreamble(
        _ fd: Int32, unpacker: inout MessagePackUnpacker
    ) throws {
        try answerAttachThroughModeSetup(fd, unpacker: &unpacker)

        var id = try readRequest(
            fd, method: "nvim_exec_lua", unpacker: &unpacker)
        try writeResponse(fd, id: id)

        id = try readRequest(
            fd, method: "nvim_ui_attach", unpacker: &unpacker)
        try writeResponse(fd, id: id)
    }

    private func bufferedProgressUpdate(
        _ updates: [ProgressUpdate]
    ) async -> ProgressUpdate? {
        let pair = AsyncStream.makeStream(
            of: ProgressUpdate.self,
            bufferingPolicy: .bufferingNewest(1))
        for update in updates {
            publishProgressUpdate(update, to: pair.continuation)
        }
        pair.continuation.finish()
        var iterator = pair.stream.makeAsyncIterator()
        return await iterator.next()
    }

    // MARK: Controlled-peer cases

    func testSetGlobalOptionUsesOptionAPI() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        await process.perform(.setGlobalOption(
            name: "guifont", value: "Menlo-Regular:h13"))

        let message = try readMessage(pair.peer)
        let options: MPValue = .map([
            (.string("scope"), .string("global")),
        ])
        XCTAssertEqual(message, .array([
            .int(2), .string("nvim_set_option_value"),
            .array([
                .string("guifont"), .string("Menlo-Regular:h13"), options,
            ]),
        ]))
        await process.disconnect()
    }

    /// A write is not sent to a Neovim blocked awaiting input. Sent, it
    /// would be answered after its deadline, and an error it raised — E32
    /// for an unnamed buffer, which the save panel exists to answer — would
    /// arrive in a reply no longer being read, failing invisibly.
    ///
    /// A block with no keys pending is not a mapping pause, so nothing is
    /// typed into it either — nor when the pause query itself fails, as on
    /// a Neovim without it.
    func testWriteIsNotSentWhileBlockedAwaitingInput() async throws {
        let replies: [(result: MPValue, error: MPValue)] = [
            (.string(""), .null),
            (.null, .array([.int(0), .string("Invalid method")])),
        ]
        for reply in replies {
            let pair = try makeSocketPair()
            defer { close(pair.peer) }
            let process = NeovimProcess()
            await process.attach(readFD: pair.client, writeFD: pair.client)

            let write = Task { await process.writeBuffer(3) }

            var unpacker = MessagePackUnpacker()
            let probeID = try readRequest(pair.peer, method: "nvim_get_mode",
                                          unpacker: &unpacker)
            try writeResponse(
                pair.peer, id: probeID,
                result: .map([(.string("mode"), .string("n")),
                              (.string("blocking"), .bool(true))]))
            let pauseID = try readRequest(
                pair.peer, method: "nvim__exec_lua_fast",
                arguments: [.string("return vim.fn.state('m')"), .array([])],
                unpacker: &unpacker)
            try writeResponse(pair.peer, id: pauseID, error: reply.error,
                              result: reply.result)

            let outcome = await write.value
            XCTAssertEqual(outcome, .awaitingInput)
            // Nothing followed the probes: no `<Ignore>`, and no `:write`
            // left to fail unseen.
            XCTAssertThrowsError(
                try readMessage(pair.peer, unpacker: &unpacker))
            await process.disconnect()
        }
    }

    /// One message a fake Neovim received: a request or a notification.
    private struct PeerCall {
        var method: String
        var arguments: [MPValue]

        /// Whether this is the Lua that types Enter to dismiss the prompt.
        var dismissesPrompt: Bool {
            method == "nvim__exec_lua_fast"
                && arguments.first?.stringValue?.contains("nvim_input")
                    == true
        }
    }

    /// Plays a Neovim at a hit-enter prompt, reported as not blocking, and
    /// returns what it received, once `last` arrives or the client goes
    /// quiet.
    ///
    /// `runsRequests` plays 0.13, which answers deferred requests at the
    /// prompt; the dismissal Lua then ends the prompt. Otherwise it plays
    /// 0.12 asked just as its prompt opens: only fast calls are answered,
    /// and the dismissal Lua, finding the prompt blocking by then, types
    /// nothing. Commands fail with E32, as for an unnamed buffer.
    /// `afterPrompt` is the mode Neovim returns to once the prompt is gone.
    private func servePrompt(
        _ fd: Int32, runsRequests: Bool, afterPrompt: String = "n",
        until last: String? = nil
    ) throws -> [PeerCall] {
        var unpacker = MessagePackUnpacker()
        var calls: [PeerCall] = []
        var atPrompt = true
        while true {
            guard let message = try? readMessage(fd, unpacker: &unpacker)
            else { return calls }
            guard let values = message.arrayValue,
                  let kind = values.first?.integer?.unsigned else {
                XCTFail("unexpected message \(message)")
                throw NeovimTestError()
            }
            let isRequest = kind == 0
            let offset = isRequest ? 2 : 1
            guard values.count == offset + 2,
                  let method = values[offset].stringValue,
                  let arguments = values[offset + 1].arrayValue else {
                XCTFail("unexpected message \(message)")
                throw NeovimTestError()
            }
            let call = PeerCall(method: method, arguments: arguments)
            calls.append(call)
            if isRequest, let id = values[1].integer?.unsigned {
                switch method {
                case "nvim_get_mode":
                    try writeResponse(fd, id: id, result: .map([
                        (.string("mode"),
                         .string(atPrompt ? "r" : afterPrompt)),
                        (.string("blocking"), .bool(false)),
                    ]))
                case "nvim__exec_lua_fast" where call.dismissesPrompt:
                    let typed = runsRequests && atPrompt
                    try writeResponse(fd, id: id, result: .bool(typed))
                    if typed { atPrompt = false }
                case "nvim_exec_lua":
                    guard runsRequests else { break }
                    try writeResponse(
                        fd, id: id,
                        result: .string(atPrompt ? "r" : afterPrompt))
                case "nvim_command":
                    guard runsRequests else { break }
                    let e32 = "Vim(write):E32: No file name"
                    try writeResponse(
                        fd, id: id, error: .array([.int(0), .string(e32)]))
                default:
                    if runsRequests { try writeResponse(fd, id: id) }
                }
            }
            if method == last { return calls }
        }
    }

    /// A write runs through a hit-enter prompt that runs requests, as Neovim
    /// 0.13's does, and leaves it up: an unnamed buffer's E32 reaches the
    /// save panel with the message still in view, so cancelling the panel
    /// loses nothing.
    func testWriteRunsThroughAnsweringHitEnterPrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let write = Task { await process.writeBuffer(3) }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    until: "nvim_command")

        let outcome = await write.value
        XCTAssertEqual(outcome, .needsFilename)
        XCTAssertFalse(calls.contains { $0.dismissesPrompt })
        XCTAssertEqual(calls.last?.method, "nvim_command")
        XCTAssertEqual(calls.last?.arguments,
                       [.string("buffer 3 | write")])
        await process.disconnect()
    }

    /// Saving is permitted at a hit-enter prompt that runs requests, and the
    /// check leaves the prompt up, so cancelling a save panel that follows
    /// leaves the message too.
    func testCanSaveLeavesAnsweringHitEnterPromptUp() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let allowed = Task { await process.canSave() }
        let calls = try servePrompt(pair.peer, runsRequests: true)

        let saves = await allowed.value
        XCTAssertTrue(saves)
        XCTAssertFalse(calls.contains { $0.dismissesPrompt })
        XCTAssertFalse(calls.contains { $0.method == "nvim_feedkeys" })
        await process.disconnect()
    }

    /// A prompt whose deferred probe goes unanswered holds requests after
    /// all, as 0.12 can when asked just as its prompt opens. The write is
    /// refused at the prompt, as before, and never sent.
    func testWriteIsNotSentWhenThePromptHoldsRequests() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let write = Task { await process.writeBuffer(3) }
        let calls = try servePrompt(pair.peer, runsRequests: false)

        let outcome = await write.value
        XCTAssertEqual(
            outcome, .failed("Neovim did not complete the save."))
        XCTAssertFalse(calls.contains { $0.method == "nvim_command" })
        await process.disconnect()
    }

    /// Deleting a buffer dismisses a hit-enter prompt that runs requests
    /// first, so the window shows the buffer that takes its place.
    func testDeleteBufferDismissesAnsweringHitEnterPrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let deleted = Task { await process.deleteBuffer(3, force: false) }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    until: "nvim_command")

        let sent = await deleted.value
        XCTAssertTrue(sent)
        let dismissal = calls.firstIndex { $0.dismissesPrompt }
        let command = calls.firstIndex { $0.method == "nvim_command" }
        XCTAssertNotNil(dismissal)
        XCTAssertLessThan(dismissal ?? .max, command ?? .min)
        XCTAssertEqual(calls.last?.arguments, [.string("bdelete 3")])
        await process.disconnect()
    }

    /// A prompt that blocks by the time the dismissal arrives, as 0.12's can
    /// when asked just as it opens, is not dismissed, so nothing is
    /// deleted.
    func testDeleteBufferIsRefusedWhenThePromptHoldsRequests() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let deleted = Task { await process.deleteBuffer(3, force: false) }
        let calls = try servePrompt(pair.peer, runsRequests: false)

        let sent = await deleted.value
        XCTAssertFalse(sent)
        XCTAssertFalse(calls.contains { $0.method == "nvim_command" })
        await process.disconnect()
    }

    /// Neovim can return from the prompt to the mode it came from, such as
    /// Insert after CTRL-O, so the command is prepared from there: back to
    /// Normal mode before the buffer is deleted.
    func testDeleteBufferReturnsToNormalModeAfterThePrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let deleted = Task { await process.deleteBuffer(3, force: false) }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    afterPrompt: "i", until: "nvim_command")

        let sent = await deleted.value
        XCTAssertTrue(sent)
        let escape = calls.firstIndex { $0.method == "nvim_feedkeys" }
        let command = calls.firstIndex { $0.method == "nvim_command" }
        XCTAssertNotNil(escape)
        XCTAssertLessThan(escape ?? .max, command ?? .min)
        await process.disconnect()
    }

    /// A prompt that gives way to another, such as a more-prompt for output
    /// that follows, is not a dismissal: the paste is refused, not sent
    /// into the new prompt.
    func testPasteIsRefusedWhenAnotherPromptFollows() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let refused = expectation(description: "the paste was reported")
        let pasting = Task {
            await process.perform(.paste("text", refused: {
                refused.fulfill()
            }))
        }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    afterPrompt: "rm")

        await fulfillment(of: [refused], timeout: 2)
        await pasting.value
        XCTAssertFalse(calls.contains { $0.method == "nvim_paste" })
        await process.disconnect()
    }

    /// A paste dismisses a hit-enter prompt that runs requests first, since
    /// Neovim pastes nothing at the prompt.
    func testPasteDismissesAnsweringHitEnterPrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let pasting = Task {
            await process.perform(.paste("text", refused: {
                XCTFail("paste was refused")
            }))
        }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    until: "nvim_paste")
        await pasting.value

        let dismissal = calls.firstIndex { $0.dismissesPrompt }
        let paste = calls.firstIndex { $0.method == "nvim_paste" }
        XCTAssertNotNil(dismissal)
        XCTAssertLessThan(dismissal ?? .max, paste ?? .min)
        await process.disconnect()
    }

    /// Whether a call runs the Lua helper that opens files in tabs.
    private func opensTabs(_ call: PeerCall) -> Bool {
        call.method == "nvim_exec_lua"
            && call.arguments.first?.stringValue?.contains("open_tabs") == true
    }

    /// Files opened from outside the window dismiss a hit-enter prompt that
    /// runs requests first, so they open in view.
    func testOpenInViewDismissesAnsweringHitEnterPrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let opening = Task {
            await process.openInView(["/tmp/a.txt"], inBuffers: false)
        }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    until: "nvim_exec_lua")
        await opening.value

        let dismissal = calls.firstIndex { $0.dismissesPrompt }
        let open = calls.firstIndex(where: opensTabs)
        XCTAssertNotNil(dismissal)
        XCTAssertLessThan(dismissal ?? .max, open ?? .min)
        await process.disconnect()
    }

    /// A prompt that stays up does not lose the files: they are opened
    /// anyway, as they were before prompts could be dismissed.
    func testOpenInViewOpensWhenThePromptStays() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let opening = Task {
            await process.openInView(["/tmp/a.txt"], inBuffers: false)
        }
        let calls = try servePrompt(pair.peer, runsRequests: false,
                                    until: "nvim_exec_lua")
        await opening.value

        XCTAssertTrue(calls.contains(where: opensTabs))
        await process.disconnect()
    }

    /// A drop dismisses a hit-enter prompt that runs requests first, so it
    /// is applied rather than ignored at the prompt.
    func testDropDismissesAnsweringHitEnterPrompt() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let dropping = Task {
            await process.drop(paths: ["/tmp/a.txt"], opensFiles: true,
                               inBuffers: false)
        }
        let calls = try servePrompt(pair.peer, runsRequests: true,
                                    until: "nvim_exec_lua")
        await dropping.value

        let dismissal = calls.firstIndex { $0.dismissesPrompt }
        let open = calls.firstIndex(where: opensTabs)
        XCTAssertNotNil(dismissal)
        XCTAssertLessThan(dismissal ?? .max, open ?? .min)
        await process.disconnect()
    }

    /// A drop at a prompt that stays up is still ignored.
    func testDropIsIgnoredWhenThePromptStays() async throws {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)

        let dropping = Task {
            await process.drop(paths: ["/tmp/a.txt"], opensFiles: true,
                               inBuffers: false)
            await process.disconnect()
        }
        let calls = try servePrompt(pair.peer, runsRequests: false)
        await dropping.value

        XCTAssertFalse(calls.contains { $0.method == "nvim_exec_lua" })
        XCTAssertFalse(calls.contains { $0.method == "nvim_feedkeys" })
    }

    func testNewDocumentTypesItsCommand() async throws {
        let cases = [(true, "<Esc><C-\\><C-N>:hide enew<CR>"),
                     (false, "<Esc><C-\\><C-N>:tabnew<CR>")]
        for (inBuffers, expectedKeys) in cases {
            let pair = try makeSocketPair()
            defer { close(pair.peer) }
            let process = NeovimProcess()
            await process.attach(readFD: pair.client, writeFD: pair.client)

            await process.newDocument(inBuffers: inBuffers)

            var unpacker = MessagePackUnpacker()
            let message = try readMessage(pair.peer, unpacker: &unpacker)
            guard let values = message.arrayValue, values.count == 3,
                  values[0].integer?.unsigned == 2,
                  values[1].stringValue == "nvim_input",
                  let arguments = values[2].arrayValue, arguments.count == 1
            else {
                return XCTFail("expected an nvim_input notification: \(message)")
            }
            // The mode is never queried: the keys leave any pending state
            // themselves, which is what makes this work while Neovim is blocked.
            XCTAssertEqual(arguments[0].stringValue, expectedKeys)
            await process.disconnect()
        }
    }

    /// An empty address, an error reply, and a dropped connection all mean
    /// there is no address to report.
    func testServerAddressIsNilWithoutAUsableReply() async throws {
        enum Reply: CaseIterable { case empty, error, dropped }
        for reply in Reply.allCases {
            let pair = try makeSocketPair()
            var peerOpen = true
            defer { if peerOpen { close(pair.peer) } }
            let process = NeovimProcess()
            await process.attach(readFD: pair.client, writeFD: pair.client)

            let address = Task { await process.serverAddress() }
            var unpacker = MessagePackUnpacker()
            let id = try readRequest(
                pair.peer, method: "nvim_eval",
                arguments: [.string("v:servername")], unpacker: &unpacker)
            switch reply {
            case .empty:
                try writeResponse(pair.peer, id: id, result: .string(""))
            case .error:
                try writeResponse(
                    pair.peer, id: id,
                    error: .array([.int(0), .string("evaluation failed")]))
            case .dropped:
                close(pair.peer)
                peerOpen = false
            }

            let result = await address.value
            XCTAssertNil(result, "\(reply)")
            await process.disconnect()
        }
    }

    /// How far the peer answers the attach sequence before it stops.
    private enum AttachPhase: String {
        case startup, documentState, progress

        /// Answers every request that precedes the phase's own request.
        func answerPrelude(
            _ test: NeovimProcessTests, _ fd: Int32,
            _ unpacker: inout MessagePackUnpacker
        ) throws {
            switch self {
            case .startup:
                try test.answerAttachThroughModeSetup(fd, unpacker: &unpacker)
            case .documentState:
                try test.answerAttachPreamble(fd, unpacker: &unpacker)
            case .progress:
                try test.answerAttachPreamble(fd, unpacker: &unpacker)
                let id = try test.readRequest(
                    fd, method: "nvim_exec_lua", unpacker: &unpacker)
                try test.writeResponse(fd, id: id)
            }
        }
    }

    /// Drives an attach to `phase`, then either rejects the phase's Lua
    /// request with `error` or, with no error, never answers it.
    private func attach(
        stoppingAt phase: AttachPhase, error: MPValue? = nil
    ) async throws -> UIAttachResult {
        let pair = try makeSocketPair()
        defer { close(pair.peer) }
        let process = NeovimProcess()
        await process.attach(readFD: pair.client, writeFD: pair.client)
        var options = UIOptions()
        options.extLinegrid = true

        let attach = Task {
            await process.uiAttach(
                width: 80, height: 24, options: options,
                timeout: .seconds(1))
        }
        var unpacker = MessagePackUnpacker()
        try phase.answerPrelude(self, pair.peer, &unpacker)
        let id = try readRequest(
            pair.peer, method: "nvim_exec_lua", unpacker: &unpacker)
        if let error { try writeResponse(pair.peer, id: id, error: error) }

        let result = await attach.value
        await process.disconnect()
        return result
    }

    func testUIAttachReportsWhichSetupPhaseWasRejected() async throws {
        let setupError = MPValue.string("setup failed")
        for (phase, message) in [
            (AttachPhase.startup, "Startup setup was rejected by Neovim"),
            (.progress, "Progress setup was rejected by Neovim"),
        ] {
            let result = try await attach(stoppingAt: phase, error: setupError)
            XCTAssertEqual(result.status, .rpcError, phase.rawValue)
            XCTAssertEqual(result.message, message)
            XCTAssertEqual(result.rpcError, setupError, phase.rawValue)
        }
    }

    func testUIAttachReportsWhichSetupPhaseTimedOut() async throws {
        for (phase, message) in [
            (AttachPhase.startup, "Startup setup timed out"),
            (.documentState, "Document-state setup timed out"),
        ] {
            let result = try await attach(stoppingAt: phase)
            XCTAssertEqual(result.status, .timedOut, phase.rawValue)
            XCTAssertEqual(result.message, message)
        }
    }

    /// The progress stream holds one update. A completion is never displaced
    /// by a later state update, and otherwise the newest update wins.
    func testProgressBufferKeepsCompletionsOverStateUpdates() async {
        let state25 = ProgressUpdate(percent: 25, isCompletion: false)
        let state50 = ProgressUpdate(percent: 50, isCompletion: false)
        let done75 = ProgressUpdate(percent: 75, isCompletion: true)
        let done100 = ProgressUpdate(percent: 100, isCompletion: true)
        let cases: [([ProgressUpdate], ProgressUpdate)] = [
            ([done100, state25], done100),
            ([state25, done100], done100),
            ([state25, state50], state50),
            ([done75, done100], done100),
        ]
        for (updates, expected) in cases {
            let received = await bufferedProgressUpdate(updates)
            XCTAssertEqual(received, expected, "\(updates)")
        }

        // Publishing into a finished stream is ignored.
        let pair = AsyncStream.makeStream(
            of: ProgressUpdate.self,
            bufferingPolicy: .bufferingNewest(1))
        pair.continuation.finish()
        publishProgressUpdate(done100, to: pair.continuation)
        var iterator = pair.stream.makeAsyncIterator()
        let received = await iterator.next()
        XCTAssertNil(received)
    }

    func testPasteChunksPreserveUnicodeAtByteBoundaries() {
        let text = "ab🙂cdéfg"
        let chunks = pasteChunks(text, maximumBytes: 5)

        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.utf8.count <= 5 })
        XCTAssertEqual(pasteChunks("", maximumBytes: 4), [""])
    }

    /// One Character larger than a chunk is split between its scalars
    /// rather than looping forever.
    func testPasteChunksSplitACharacterLargerThanAChunk() {
        let text = "e" + String(repeating: "\u{301}", count: 10) + "🙂"
        XCTAssertEqual(text.count, 2)
        let chunks = pasteChunks(text, maximumBytes: 4)

        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { 1...4 ~= $0.utf8.count })
    }

    /// A paste into a Neovim blocked awaiting input is refused rather than
    /// sent: `nvim_paste` is deferred while blocked, and awaiting it in the
    /// serialized command consumer would park every later keystroke behind
    /// it — including the Esc that cancels the block. The refusal is
    /// reported, so the clipboard does not vanish without a sign.
    func testPasteIsRefusedWhileNeovimIsBlocked() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)

        let refused = expectation(description: "the paste was reported")
        let paste = Task {
            await process.perform(
                .paste("hello", refused: { refused.fulfill() }))
        }

        var unpacker = MessagePackUnpacker()
        let probeID = try readRequest(peer, method: "nvim_get_mode",
                                      unpacker: &unpacker)
        try writeResponse(
            peer, id: probeID,
            result: .map([(.string("mode"), .string("n")),
                          (.string("blocking"), .bool(true))]))
        // No keys are pending, so this is a wait on the user, not a pause.
        let pauseID = try readRequest(peer, method: "nvim__exec_lua_fast",
                                      unpacker: &unpacker)
        try writeResponse(peer, id: pauseID, result: .string(""))

        await fulfillment(of: [refused], timeout: 2)
        await paste.value
        // Nothing followed the probes: no chunk reached the blocked editor.
        XCTAssertThrowsError(try readMessage(peer, unpacker: &unpacker))
    }

    /// A chunk that goes unanswered abandons the paste, but the chunks
    /// already sent still run whenever Neovim reaches them. An empty final
    /// chunk closes the stream, so the dot-repeat register is finished and a
    /// terminal buffer leaves streamed-paste mode.
    func testAbandonedPasteTerminatesTheStream() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        // The abandoned chunk is bounded at two seconds; wait past that.
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(peer, SOL_SOCKET, SO_RCVTIMEO, &timeout,
                   socklen_t(MemoryLayout<timeval>.size))
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)

        let text = String(repeating: "a", count: nvimPasteChunkBytes + 1)
        let paste = Task { await process.perform(.paste(text, refused: {})) }

        // The paste probes for a block, then for a hit-enter prompt.
        var unpacker = MessagePackUnpacker()
        for _ in 0..<2 {
            let probeID = try readRequest(peer, method: "nvim_get_mode",
                                          unpacker: &unpacker)
            try writeResponse(
                peer, id: probeID,
                result: .map([(.string("mode"), .string("n")),
                              (.string("blocking"), .bool(false))]))
        }

        // Read the opening chunk and never answer it.
        _ = try readRequest(peer, method: "nvim_paste", unpacker: &unpacker)

        let message = try readMessage(peer, unpacker: &unpacker)
        guard let values = message.arrayValue, values.count == 3,
              values[0].integer?.unsigned == 2,
              values[1].stringValue == "nvim_paste",
              let arguments = values[2].arrayValue, arguments.count == 3
        else {
            return XCTFail("expected a terminating notification: \(message)")
        }
        XCTAssertEqual(arguments[0].stringValue, "")
        XCTAssertEqual(arguments[2].integer?.signed, 3)
        await paste.value
    }

    func testLargePasteUsesSequentialRequests() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)
        let queueLimit =
            RPCResourceLimits.production.maximumOutboundQueuedBytes
        let text = String(repeating: "🙂", count: (queueLimit / 4) + 1)
        XCTAssertGreaterThan(text.utf8.count, queueLimit)
        let chunkCount =
            (text.utf8.count + nvimPasteChunkBytes - 1)
            / nvimPasteChunkBytes

        let paste = Task { await process.perform(.paste(text, refused: {})) }

        // The paste probes the input-block state, then for a hit-enter
        // prompt; answer both so the chunked nvim_paste requests proceed.
        for _ in 0..<2 {
            let probe = try readMessage(peer)
            guard case .array(let probeValues) = probe,
                  probeValues.count == 4,
                  let probeID = probeValues[1].integer?.unsigned,
                  probeValues[2].stringValue == "nvim_get_mode"
            else {
                return XCTFail("expected an nvim_get_mode probe: \(probe)")
            }
            var probeReply = MessagePackWriter()
            probeReply.encodeResponse(
                id: probeID, error: .null,
                result: .map([(.string("mode"), .string("n")),
                              (.string("blocking"), .bool(false))]))
            try writeAll(peer, probeReply.bytes)
        }

        var received: [String] = []
        var phases: [Int64] = []
        for _ in 0..<chunkCount {
            let message = try readMessage(peer)
            guard case .array(let values) = message, values.count == 4,
                  let id = values[1].integer?.unsigned,
                  values[2].stringValue == "nvim_paste",
                  let arguments = values[3].arrayValue,
                  let chunk = arguments[0].stringValue,
                  let phase = arguments[2].integer?.signed
            else {
                return XCTFail("invalid nvim_paste request: \(message)")
            }
            received.append(chunk)
            phases.append(phase)

            var response = MessagePackWriter()
            response.encodeResponse(id: id, error: .null, result: true)
            try writeAll(peer, response.bytes)
        }
        await paste.value

        XCTAssertEqual(received.joined(), text)
        XCTAssertEqual(phases.count, 17)
        XCTAssertEqual(phases.first, 1)
        XCTAssertEqual(phases.last, 3)
        XCTAssertTrue(phases.dropFirst().dropLast().allSatisfy { $0 == 2 })
        await process.disconnect()
    }

    func testAsyncRequestFailsWhenPeerCloses() async throws {
        let (client, peer) = try makeSocketPair()
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)

        let request = Task { try await process.request("nvim_get_mode") }
        try? await Task.sleep(for: .milliseconds(50))
        close(peer) // EOF on the client's read end

        do {
            _ = try await request.value
            XCTFail("expected a transport error")
        } catch let error as RPCError {
            guard case .transport = error else {
                return XCTFail("expected .transport, got \(error)")
            }
        }
        let termination = await process.transportTermination()
        XCTAssertEqual(termination, .connectionClosed)
        await process.disconnect()
    }

    /// The RPC write descriptor is set to fail a write to a pipe with no
    /// reader, as when Neovim exits, with EPIPE rather than SIGPIPE, which
    /// would end the app.
    func testRPCWriteDescriptorRaisesNoSIGPIPE() async throws {
        var input: [Int32] = [-1, -1]
        var output: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&input), 0)
        XCTAssertEqual(pipe(&output), 0)
        defer {
            close(input[1])
            close(output[0])
        }
        let process = NeovimProcess()
        await process.attach(readFD: input[0], writeFD: output[1])
        XCTAssertEqual(fcntl(output[1], F_GETNOSIGPIPE), 1)
        await process.disconnect()
    }

    /// A disconnect fails the request waiting on it, and every request
    /// made after it.
    func testDisconnectFailsPendingAndLaterRequests() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)

        let request = Task { try await process.request("nvim_get_mode") }
        try? await Task.sleep(for: .milliseconds(50))
        await process.disconnect()

        do {
            _ = try await request.value
            XCTFail("expected a transport error")
        } catch let error as RPCError {
            guard case .transport(.connectionClosed) = error else {
                return XCTFail("expected .connectionClosed, got \(error)")
            }
        }

        try? await Task.sleep(for: .milliseconds(50)) // let the shutdown propagate
        do {
            _ = try await process.request("nvim_get_mode")
            XCTFail("expected a transport error")
        } catch let error as RPCError {
            guard case .transport = error else {
                return XCTFail("expected .transport, got \(error)")
            }
        }
    }

    func testIncomingRequestIsRejected() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        let process = NeovimProcess()
        await process.attach(readFD: client, writeFD: client)

        var writer = MessagePackWriter()
        writer.encodeRequest(id: 7, method: "does_not_exist", arguments: [])
        try writeAll(peer, writer.bytes)

        let response = try readMessage(peer)
        await process.disconnect()

        guard case .array(let fields) = response, fields.count == 4 else {
            return XCTFail("expected a 4-element response array, got \(response)")
        }
        XCTAssertEqual(fields[0].integer?.unsigned, 1) // response envelope
        XCTAssertEqual(fields[1].integer?.unsigned, 7) // matching id
        XCTAssertFalse(fields[2].isNull)               // error is present
        XCTAssertTrue(fields[3].isNull)                // no result
    }

    func testInboundCreditResumesAFragmentedMessage() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        var limits = RPCResourceLimits.production
        limits.maximumInboundQueuedBytes = 32
        limits.inboundResumeBytes = 16
        let process = NeovimProcess(limits: limits)
        await process.attach(readFD: client, writeFD: client)

        var writer = MessagePackWriter()
        writer.encodeRequest(
            id: 9, method: String(repeating: "x", count: 100), arguments: [])
        try writeAll(peer, writer.bytes)

        let response = try readMessage(peer)
        await process.disconnect()
        XCTAssertEqual(response.arrayValue?[1].integer?.unsigned, 9)
    }

    func testDecoderLimitClosesTheConnection() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        var limits = RPCResourceLimits.production
        limits.maximumStringBytes = 3
        let process = NeovimProcess(limits: limits)
        await process.attach(readFD: client, writeFD: client)

        try writeAll(peer, [0xd9, 0x04])
        var byte: UInt8 = 0
        XCTAssertEqual(read(peer, &byte, 1), 0)
        for await _ in process.grids {}
        let termination = await process.transportTermination()
        XCTAssertEqual(termination, .protocolViolation)
    }

    func testOutboundLimitClosesInsteadOfQueueingAResponse() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        var limits = RPCResourceLimits.production
        limits.maximumOutboundQueuedBytes = 1
        let process = NeovimProcess(limits: limits)
        await process.attach(readFD: client, writeFD: client)

        var writer = MessagePackWriter()
        writer.encodeRequest(id: 10, method: "unknown", arguments: [])
        try writeAll(peer, writer.bytes)

        var byte: UInt8 = 0
        XCTAssertEqual(read(peer, &byte, 1), 0)
    }

    func testReverseRequestConcurrencyLimitClosesConnection() async throws {
        let (client, peer) = try makeSocketPair()
        defer { close(peer) }
        var limits = RPCResourceLimits.production
        limits.maximumReverseRequests = 1
        let process = NeovimProcess(limits: limits)
        await process.attach(readFD: client, writeFD: client)
        await process.registerRequestHandler("slow") { _ in
            try? await Task.sleep(for: .milliseconds(200))
            return .result(.null)
        }

        var writer = MessagePackWriter()
        writer.encodeRequest(id: 11, method: "slow", arguments: [])
        writer.encodeRequest(id: 12, method: "slow", arguments: [])
        try writeAll(peer, writer.bytes)

        var byte: UInt8 = 0
        XCTAssertEqual(read(peer, &byte, 1), 0)
    }

    // MARK: Real-Neovim cases

    /// The UI channel's client info carries the app's own version.
    func testClientInfoReportsTheAppVersion() async throws {
        let appVersion = try XCTUnwrap(Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        try await withNvim { process in
            try await attachLinegridUI(process)
            // Channel 0 is the caller's, so this asks over RPC, not from Lua.
            let response = try await process.request(
                "nvim_get_chan_info", [.int(0)])
            func field(_ value: MPValue?, _ key: String) -> MPValue? {
                value?.mapValue?.first { $0.0.stringValue == key }?.1
            }
            let version = field(field(response.result, "client"), "version")
            let parts = ["major", "minor", "patch"].compactMap {
                field(version, $0)?.integer.map { String($0.signed) }
            }
            XCTAssertEqual(parts.joined(separator: "."), appVersion,
                           "\(response)")
        }
    }

    /// A link opens through `vim.ui.open`, and a failed open is reported.
    /// While Neovim is blocked awaiting input, here on a count, the link is
    /// refused rather than left to open when the block ends.
    func testOpenLinkUsesVimUIOpenAndReportsFailure() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            _ = try await process.request("nvim_exec_lua", [.string("""
                vim.ui.open = function(url)
                  vim.g.opened = url
                  return { wait = function()
                    return { code = 1, stderr = 'no app\\n' }
                  end }
                end
                vim.notify = function(msg) vim.g.notified = msg end
                """), .array([])])
            await process.perform(.openLink("https://neovim.io", refused: {
                XCTFail("link was refused")
            }))
            let response = try await process.request(
                "nvim_eval", [.string("[g:opened, g:notified]")])
            XCTAssertEqual(response.result, .array([
                .string("https://neovim.io"), .string("vim.ui.open: no app"),
            ]))

            _ = try await process.request("nvim_input", [.string("2")])
            // Typed keys are consumed after the request that sent them.
            let blocked = await waitFor(process, timeout: .seconds(3)) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)
            let refused = expectation(description: "the link was refused")
            await process.perform(.openLink("https://example.com", refused: {
                refused.fulfill()
            }))
            await fulfillment(of: [refused], timeout: 2)
            _ = try await process.request("nvim_input", [.string("<Esc>")])
            let opened = try await process.request(
                "nvim_eval", [.string("g:opened")])
            XCTAssertEqual(opened.result, .string("https://neovim.io"))
        }
    }

    /// A paste breaks lines at CRLF as at LF, leaving no CR at their ends,
    /// while a lone CR stays in its line.
    func testPasteTreatsCRLFAsOneLineBreak() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            await process.perform(.paste("one\r\ntwo\rthree\r\nfour",
                                         refused: {
                XCTFail("paste was refused")
            }))
            let response = try await process.request(
                "nvim_buf_get_lines",
                [.int(0), .int(0), .int(-1), .bool(false)])
            XCTAssertEqual(response.result, .array(
                ["one", "two\rthree", "four"].map(MPValue.string)))
        }
    }

    /// A Character larger than a paste chunk arrives in pieces, and Neovim
    /// joins them into the same text in Normal, Insert, and Command-line
    /// mode.
    func testPasteJoinsACharacterSplitAcrossChunks() async throws {
        let marks = nvimPasteChunkBytes / 2 + 10
        let text = "xe" + String(repeating: "\u{301}", count: marks) + "y"
        XCTAssertGreaterThan(
            pasteChunks(text, maximumBytes: nvimPasteChunkBytes).count, 1)
        try await withNvim { process in
            try await attachLinegridUI(process)
            for keys in ["", "o"] {
                if !keys.isEmpty {
                    _ = try await process.request("nvim_input", [.string(keys)])
                    let inserting = await waitUntilTrue(
                        process, "mode() ==# 'i'")
                    XCTAssertTrue(inserting)
                }
                await process.perform(.paste(text, refused: {
                    XCTFail("paste was refused")
                }))
                let line = try await process.request(
                    "nvim_get_current_line")
                XCTAssertEqual(line.result.stringValue, text,
                               "mode after \"\(keys)\"")
                _ = try await process.request("nvim_input", [.string("<Esc>")])
            }

            // The command line takes chunks as typed keys instead. It grows
            // slow with thousands of marks on one letter, chunked or not, so
            // a shorter Character is split into smaller chunks by hand.
            let short = "xe" + String(repeating: "\u{301}", count: 1000) + "y"
            let chunks = pasteChunks(short, maximumBytes: 700)
            XCTAssertGreaterThan(chunks.count, 2)
            _ = try await process.request("nvim_input", [.string(":")])
            let commandLine = await waitUntilTrue(process, "mode() ==# 'c'")
            XCTAssertTrue(commandLine)
            for (index, chunk) in chunks.enumerated() {
                let phase = index == 0 ? 1 : index == chunks.count - 1 ? 3 : 2
                _ = try await process.request("nvim_paste", [
                    .string(chunk), .bool(false), .int(MPInteger(phase)),
                ])
            }
            let typed = try await process.request(
                "nvim_call_function", [.string("getcmdline"), .array([])])
            XCTAssertEqual(typed.result.stringValue, short)
            _ = try await process.request("nvim_input", [.string("<Esc>")])
        }
    }

    /// Preedit text splits into as many clusters, and takes as many cells,
    /// as Neovim gives the same text.
    func testCompositionClustersAndWidthsMatchNeovim() async throws {
        let texts = [
            "abc", "\u{65E5}\u{672C}", "\u{0E17}\u{0E33}",
            "\u{0E01}\u{0E48}\u{0E33}", "\u{0E01}\u{0E35}\u{0E48}",
            "\u{0E40}\u{0E01}", "\u{1780}\u{17D2}\u{1780}",
            "\u{0600}\u{0661}", "\u{0600}12", "\u{0915}\u{093F}",
            "\u{0915}\u{094D}\u{0937}", "\u{0995}\u{09BE}",
            "\u{FF76}\u{FF9E}", "\u{00E9}\u{0903}", "a\u{0903}",
            "\u{65E5}\u{093E}", "a\u{0308}\u{0301}b", "\u{0301}a",
            "\u{1100}\u{1161}\u{11A8}", "\u{2708}\u{FE0F}",
            "\u{1F1EF}\u{1F1F5}\u{1F1FA}\u{1F1F8}",
            "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}",
        ]
        try await withNvim { process in
            try await attachLinegridUI(process)
            let geometry = await process.getCompositionGeometry()
            var policy = CompositionWidthPolicy()
            policy.spacingMarksWiden = try XCTUnwrap(geometry?.spacingMarksWiden)

            let lua = """
                local out = {}
                for _, s in ipairs({...}) do
                  out[#out + 1] = {vim.fn.strcharlen(s), vim.api.nvim_strwidth(s)}
                end
                return out
                """
            let response = try await process.request(
                "nvim_exec_lua",
                [.string(lua), .array(texts.map { .string($0) })])
            let replies = try XCTUnwrap(response.result.arrayValue)
            XCTAssertEqual(replies.count, texts.count)

            for (text, reply) in zip(texts, replies) {
                let clusters = compositionClusters(text)
                let cells = clusters.reduce(0) {
                    $0 + compositionGraphemeWidth(String(text[$1]), policy)
                }
                let neovim = reply.arrayValue?.compactMap { $0.integer?.signed }
                XCTAssertEqual(neovim, [Int64(clusters.count), Int64(cells)], text)
            }
        }
    }

    /// The geometry reports whether this Neovim widens a narrow base for a
    /// spacing mark, and a `setcellwidths()` override of the first probe
    /// base does not change the answer.
    func testCompositionGeometryReportsSpacingMarkWidth() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let width = try await process.request(
                "nvim_strwidth", [.string("\u{0E17}\u{0E33}")])
            let widens = width.result.integer?.signed == 2

            let geometry = await process.getCompositionGeometry()
            XCTAssertEqual(geometry?.spacingMarksWiden, widens)

            let set = try await process.request("nvim_exec2", [
                .string("call setcellwidths([[0x0E17, 0x0E17, 2]])"),
                .map([])])
            XCTAssertFalse(set.isError)
            let overridden = await process.getCompositionGeometry()
            XCTAssertEqual(overridden?.spacingMarksWiden, widens)
        }
    }

    func testUIAttachCompletesRequiredLuaSetup() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let lua = """
                local helpers = type(_G.nvmm) == 'table'
                  and type(_G.nvmm.open_tabs) == 'function'
                  and type(_G.nvmm.open_buffers) == 'function'
                  and type(_G.nvmm.open_count) == 'function'
                  and type(_G.nvmm.write_as) == 'function'
                  and type(_G.nvmm.drop_text) == 'function'
                local document_state = #vim.api.nvim_get_autocmds(
                  {group='NvmmDocumentState'}) > 0
                local progress = vim.fn.exists('##Progress') ~= 1
                  or #vim.api.nvim_get_autocmds({group='NvmmProgress'}) > 0
                local recent = #vim.api.nvim_get_autocmds(
                  {group='NvmmRecentFiles'}) == 2
                local background = #vim.api.nvim_get_autocmds(
                  {event='OptionSet', pattern='background'}) > 0
                return {helpers, document_state, progress, recent, background}
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(lua), .array([])])

            XCTAssertFalse(response.isError)
            XCTAssertEqual(response.result.arrayValue,
                           [.bool(true), .bool(true), .bool(true), .bool(true),
                            .bool(true)])
        }
    }

    /// A float over the cursor makes `mode_change` report "replace" in every
    /// mode, so the selection follows `ModeChanged` instead.
    func testSelectionSurvivesFloatOverCursor() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let float = """
                vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true),
                  false, {relative='cursor', row=0, col=0, width=5, height=1,
                  focusable=false})
                """
            _ = try await process.request(
                "nvim_exec_lua", [.string(float), .array([])])
            _ = try await process.request("nvim_input", [.string("v")])
            let selected = await awaitFirst(process.grids) { $0.hasSelection }
            XCTAssertEqual(selected?.semanticMode, .replace)
            _ = try await process.request("nvim_input", [.string("<Esc>")])
            let cleared = await awaitFirst(process.grids) { !$0.hasSelection }
            XCTAssertNotNil(cleared)
        }
    }

    /// Neovim's own busy message for `:w` is not forwarded to the progress
    /// bar; a plugin's progress, sent after it, is the first update seen.
    func testWriteProgressIsNotForwarded() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("nvmm-progress-\(UUID().uuidString)")
                .path
            defer { try? FileManager.default.removeItem(atPath: path) }
            let first = Task {
                var updates = process.progressUpdates.makeAsyncIterator()
                return await updates.next()
            }
            let lua = """
                vim.api.nvim_buf_set_name(0, ...)
                vim.cmd.write()
                vim.api.nvim_echo({{'task'}}, false, {kind='progress',
                  source='nvmm-test', status='running', percent=42})
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(lua), .array([.string(path)])])
            XCTAssertFalse(response.isError)
            let received = await first.value
            XCTAssertEqual(received,
                           ProgressUpdate(percent: 42, isCompletion: false))
        }
    }

    /// Neovim's own progress is forwarded only for a task with a real
    /// percentage, as a slow write or read on 0.13 reports. Its success,
    /// which carries none, is sent as 100%, unless the task already reached
    /// 100% while running. Events without a percentage, and 0.12's 0%, are
    /// dropped, and a plugin's pass through unchanged. The hook's output is
    /// recorded inside Neovim, so a dropped event cannot hide behind a later
    /// update.
    func testOnlyNeovimProgressWithAPercentageIsForwarded() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let lua = """
                local sent = {}
                local notify = vim.rpcnotify
                vim.rpcnotify = function(channel, name, data)
                  if name == 'progress' then
                    sent[#sent + 1] = data.id .. ' ' .. data.status .. ' '
                      .. tostring(data.percent)
                  end
                  return notify(channel, name, data)
                end
                local function fire(id, status, percent, source)
                  vim.api.nvim_exec_autocmds('Progress', {data={id=id,
                    status=status, percent=percent, source=source or 'nvim'}})
                end
                fire('bufwrite', 'running', 0)
                fire('bufwrite', 'success', 0)
                fire('indent', 'running', 0)
                fire('indent', 'success', 0)
                fire('nvim.indent', 'running')
                fire('nvim.indent', 'success')
                fire('w', 'running', 48)
                fire('w', 'success')
                fire('r', 'running', 100)
                fire('r', 'success')
                fire('p', 'running', nil, 'plugin')
                vim.rpcnotify = notify
                return sent
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(lua), .array([])])
            XCTAssertFalse(response.isError, "\(response.error)")
            let sent = response.result.arrayValue?.compactMap(\.stringValue)
            XCTAssertEqual(sent, [
                "w running 48", "w success 100", "r running 100",
                "p running nil",
            ])
        }
    }

    func testBackgroundOptionIsPublishedWithoutBeingSet() async throws {
        try await withNvim { process in
            let initial = Task {
                var values = process.backgroundOptions.makeAsyncIterator()
                return await values.next()
            }
            try await attachLinegridUI(process)
            let initialValue = await initial.value
            XCTAssertEqual(initialValue, .dark)

            let changed = Task<NeovimBackgroundOption?, Never> {
                for await value in process.backgroundOptions where value == .light {
                    return value
                }
                return nil
            }
            let lua = """
                vim.api.nvim_create_autocmd('User', {
                  pattern='NvmmTestBackground', once=true,
                  callback=function() vim.o.background='light' end,
                })
                vim.api.nvim_exec_autocmds('User', {
                  pattern='NvmmTestBackground'})
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(lua), .array([])])
            XCTAssertFalse(response.isError)
            let changedValue = await changed.value
            XCTAssertEqual(changedValue, .light)
        }
    }

    func testInitLuaErrorCanBeAnsweredDuringUISetup() async throws {
        try await withConfiguredNvim(
            initLua: "\n\n\n\n\n\n\n\n#", ginitVim: nil
        ) { process in
            var options = UIOptions()
            options.extLinegrid = true
            let errorGrid = Task {
                await awaitGrid(
                    process.grids,
                    containing: ["E5112", "init.lua", ":9"])
            }
            let attach = Task {
                await process.uiAttach(
                    width: 80, height: 24, options: options,
                    timeout: .seconds(1))
            }

            let renderedError = await errorGrid.value
            try await Task.sleep(for: .milliseconds(1_100))
            // 0.12's prompt blocks the attach past its deadline; 0.13's
            // answers it. Either way the prompt waits for the user.
            let mode = await process.mode()
            XCTAssertNotNil(renderedError)
            XCTAssertEqual(mode, .promptEnter)
            await process.perform(.input("<CR>"))

            let result = await attach.value
            XCTAssertEqual(result.status, .success)
            await process.activateGUIStartup()
            let ready = await awaitStartupGrid(process.grids)
            XCTAssertNotNil(ready)
        }
    }

    func testRemoteUIEnterPromptCanOutlastAttachDeadline() async throws {
        try await withListeningNvim(ginitVim: "") { server in
            let process = NeovimProcess()
            try await process.connect(server.socket)
            let hook = """
                vim.api.nvim_create_autocmd('UIEnter', {once=true,
                  callback=function()
                    vim.fn.input('remote-uienter-marker: ')
                  end})
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(hook), .array([])])
            XCTAssertFalse(response.isError)

            var options = UIOptions()
            options.extLinegrid = true
            let promptGrid = Task {
                await awaitGrid(
                    process.grids,
                    containing: ["remote-uienter-marker"])
            }
            let attach = Task {
                await process.uiAttach(
                    width: 80, height: 24, options: options,
                    timeout: .seconds(1))
            }

            let renderedPrompt = await promptGrid.value
            XCTAssertNotNil(renderedPrompt)
            try await Task.sleep(for: .milliseconds(1_100))
            let promptPending = await process.hasPendingStartupPrompt()
            XCTAssertTrue(promptPending)
            await process.perform(.input("answer<CR>"))

            let result = await attach.value
            XCTAssertEqual(result.status, .success)
            let promptFinished = await process.hasPendingStartupPrompt()
            XCTAssertFalse(promptFinished)
            await process.activateGUIStartup()
            let ready = await awaitStartupGrid(process.grids)
            XCTAssertNotNil(ready)
            await process.disconnect()
        }
    }

    func testRemoteSlowUIEnterStillTimesOut() async throws {
        try await withListeningNvim(ginitVim: "") { server in
            let process = NeovimProcess()
            try await process.connect(server.socket)
            let hook = """
                vim.api.nvim_create_autocmd('UIEnter', {once=true,
                  callback=function()
                    vim.wait(1500)
                  end})
                """
            let response = try await process.request(
                "nvim_exec_lua", [.string(hook), .array([])])
            XCTAssertFalse(response.isError)

            var options = UIOptions()
            options.extLinegrid = true
            let result = await process.uiAttach(
                width: 80, height: 24, options: options,
                timeout: .milliseconds(500))

            XCTAssertEqual(result.status, .timedOut)
            XCTAssertEqual(result.message, "UI attachment timed out")
            let promptPending = await process.hasPendingStartupPrompt()
            XCTAssertFalse(promptPending)
            await process.disconnect()
        }
    }

    func testGinitRunsAfterInitAndCommandAndSetsGuifont() async throws {
        let initLua = """
            vim.g.nvmm_startup_order = 'init'
            vim.api.nvim_create_autocmd('VimEnter', {callback=function()
              vim.g.nvmm_startup_order = vim.g.nvmm_startup_order .. ',vimenter'
            end})
            vim.api.nvim_create_autocmd('UIEnter', {callback=function()
              vim.g.nvmm_startup_order = vim.g.nvmm_startup_order .. ',uienter'
            end})
            """
        let ginitVim = """
            let g:nvmm_startup_order .= ',ginit'
            let g:nvmm_ginit_count = get(g:, 'nvmm_ginit_count', 0) + 1
            set guifont=NvmmTestFont:h17
            """
        let command = "let g:nvmm_startup_order .= ',command'"

        try await withConfiguredNvim(
            initLua: initLua, ginitVim: ginitVim,
            arguments: ["-c", command]
        ) { process in
            try await attachLinegridUI(process)
            await process.activateGUIStartup()
            let ready = await awaitStartupGrid(process.grids)
            let finished = await waitUntilTrue(
                process, "get(g:, 'nvmm_ginit_count', 0) == 1")
            XCTAssertTrue(finished)
            XCTAssertEqual(ready?.guifont, "NvmmTestFont:h17")

            let order = try await process.request(
                "nvim_eval", [.string("g:nvmm_startup_order")])
            let font = try await process.request(
                "nvim_get_option_value",
                [.string("guifont"), .map([])])
            XCTAssertEqual(
                order.result.stringValue,
                "init,command,vimenter,uienter,ginit")
            XCTAssertEqual(font.result.stringValue, "NvmmTestFont:h17")
        }
    }

    func testOSAppearanceIsPublishedBeforeGinitAndOnChanges() async throws {
        let initLua = """
            vim.g.nvmm_appearance_changes = 0
            vim.api.nvim_create_autocmd('User', {
              pattern = 'NvmmOSAppearanceChanged',
              callback = function()
                vim.g.nvmm_appearance_changes =
                  vim.g.nvmm_appearance_changes + 1
              end,
            })
            """
        let ginitVim = """
            let g:nvmm_ginit_appearance = g:nvmm_os_appearance
            """

        try await withConfiguredNvim(
            initLua: initLua, ginitVim: ginitVim
        ) { process in
            var options = UIOptions()
            options.extLinegrid = true
            let result = await process.uiAttach(
                width: 80, height: 24, options: options)
            XCTAssertEqual(result.status, .success)

            await process.publishOSAppearance(.dark)
            await process.publishOSAppearance(.dark)
            await process.activateGUIStartup()
            let finished = await waitUntilTrue(process, "v:vim_did_enter")
            XCTAssertTrue(finished)

            var response = try await process.request(
                "nvim_eval",
                [.string("[g:nvmm_ginit_appearance, "
                         + "g:nvmm_appearance_changes]")])
            XCTAssertEqual(response.result.arrayValue, [.int(1), .int(1)])

            await process.perform(.osAppearance(.highContrastDark))
            response = try await process.request(
                "nvim_eval",
                [.string("[g:nvmm_os_appearance, "
                         + "g:nvmm_appearance_changes]")])
            XCTAssertEqual(response.result.arrayValue, [.int(3), .int(2)])
        }
    }

    func testGinitErrorIsReportedWithoutStoppingStartup() async throws {
        let ginitVim = """
            let g:nvmm_ginit_ran = 1
            throw 'broken-ginit-marker'
            """
        try await withConfiguredNvim(
            initLua: "", ginitVim: ginitVim
        ) { process in
            try await attachLinegridUI(process)
            let finished = await waitUntilTrue(
                process, "v:vim_did_enter && get(g:, 'nvmm_ginit_ran', 0)")
            let reported = await waitUntilTrue(
                process,
                "execute('messages') =~# 'broken-ginit-marker'")
            let located = await waitUntilTrue(
                process,
                "execute('messages') =~# 'ginit.vim, line 2'")
            XCTAssertTrue(finished)
            XCTAssertTrue(reported)
            XCTAssertTrue(located)
        }
    }

    func testDisabledConfigurationDoesNotSourceUserGinit() async throws {
        let ginitVim = "let g:nvmm_ginit_ran = 1"
        let argumentSets = [["--clean"], ["-u", "NONE"], ["-u", "NORC"]]
        for arguments in argumentSets {
            try await withConfiguredNvim(
                initLua: "", ginitVim: ginitVim,
                arguments: arguments
            ) { process in
                try await attachLinegridUI(process)
                let finished = await waitUntilTrue(process, "v:vim_did_enter")
                XCTAssertTrue(finished, "arguments: \(arguments)")
                let response = try await process.request(
                    "nvim_eval", [.string("exists('g:nvmm_ginit_ran')")])
                XCTAssertEqual(response.result.integer?.signed, 0,
                               "arguments: \(arguments)")
            }
        }
    }

    func testPromptingGinitDoesNotBlockRemoteStartup() async throws {
        let ginitVim = """
            let g:nvmm_prompt_answer = input('Nvmm prompt: ')
            let g:nvmm_prompt_done = 1
            """
        try await withListeningNvim(
            ginitVim: ginitVim
        ) { server in
            let process = NeovimProcess()
            try await process.connect(server.socket)

            var options = UIOptions()
            options.extLinegrid = true
            let result = await process.uiAttach(
                width: 80, height: 24, options: options)
            XCTAssertEqual(result.status, .success)
            await process.activateGUIStartup()

            // `input()` services input notifications but not ordinary RPC
            // requests, so give its prompt time to enter the blocking loop.
            try await Task.sleep(for: .milliseconds(100))
            await process.perform(.input("answer<CR>"))
            let finished = await waitUntilTrue(
                process,
                "get(g:, 'nvmm_prompt_done', 0)"
                    + " && g:nvmm_prompt_answer ==# 'answer'")
            XCTAssertTrue(finished)
            await process.disconnect()
        }
    }

    func testConcurrentUIsRunIndependentGUIStartup() async throws {
        let ginitVim = """
            let g:nvmm_ginit_count = get(g:, 'nvmm_ginit_count', 0) + 1
            """
        try await withListeningNvim(
            ginitVim: ginitVim
        ) { server in
            let first = NeovimProcess()
            let second = NeovimProcess()
            try await first.connect(server.socket)
            try await second.connect(server.socket)

            var options = UIOptions()
            options.extLinegrid = true
            async let firstResult = first.uiAttach(
                width: 80, height: 24, options: options)
            async let secondResult = second.uiAttach(
                width: 80, height: 24, options: options)
            let results = await [firstResult, secondResult]
            XCTAssertTrue(results.allSatisfy { $0.status == .success })

            let secondProbe = StartupGridProbe()
            let observeSecond = Task {
                for await grid in second.grids {
                    await secondProbe.record(grid)
                }
            }
            await first.perform(.input("iX<Esc>"))
            let drawDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while await !secondProbe.hasDrawn,
                  ContinuousClock.now < drawDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let secondDrawn = await secondProbe.hasDrawn
            XCTAssertTrue(secondDrawn)

            await first.activateGUIStartup()
            let firstReady = await awaitStartupGrid(first.grids)
            XCTAssertNotNil(firstReady)
            try await Task.sleep(for: .milliseconds(200))
            let secondEarly = await secondProbe.startupGrid
            XCTAssertNil(secondEarly)

            await second.activateGUIStartup()
            let readyDeadline = ContinuousClock.now.advanced(by: .seconds(2))
            while await secondProbe.startupGrid == nil,
                  ContinuousClock.now < readyDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            let secondReady = await secondProbe.startupGrid
            XCTAssertNotNil(secondReady)
            observeSecond.cancel()
            let ranTwice = await waitUntilTrue(
                first, "get(g:, 'nvmm_ginit_count', 0) == 2")
            XCTAssertTrue(ranTwice)
            await first.disconnect()
            await second.disconnect()
        }
    }

    func testSuccessfulReadsAndWritesPublishRecentFilePaths() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }

            let existing = directory.appendingPathComponent("existing").path
            let created = directory.appendingPathComponent("created").path
            XCTAssertTrue(FileManager.default.createFile(
                atPath: existing, contents: Data("hello".utf8)))

            let read = expectation(description: "read file reported")
            let written = expectation(description: "written file reported")
            let collector = Task {
                for await path in process.recentFilePaths {
                    if path == existing { read.fulfill() }
                    if path == created { written.fulfill() }
                }
            }
            defer { collector.cancel() }

            let lua = """
                local existing, created = ...
                vim.api.nvim_cmd({cmd='edit', args={existing}}, {})
                vim.api.nvim_cmd({cmd='enew'}, {})
                vim.api.nvim_buf_set_name(0, created)
                vim.api.nvim_buf_set_lines(0, 0, -1, true, {'new'})
                vim.api.nvim_cmd({cmd='write'}, {})
                """
            let response = try await process.request(
                "nvim_exec_lua",
                [.string(lua), .array([.string(existing), .string(created)])])
            XCTAssertFalse(response.isError)
            await fulfillment(of: [read, written], timeout: 2)
        }
    }

    private func waitForEditorState(
        _ process: NeovimProcess,
        mode: NvimMode,
        line: String,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            let modeReply = try? await process.request("nvim_get_mode")
            let lineReply = try? await process.request(
                "nvim_get_current_line")
            if modeReply.map(parseNvimMode) == mode,
               lineReply?.result.stringValue == line {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Puts Neovim into the block every one of these cases starts from: `q`
    /// in Normal mode waits for a register name, which only the user can
    /// give. False if the wait never took hold.
    private func blockOnRegisterWait(_ process: NeovimProcess) async -> Bool {
        await process.perform(.input("q"))
        return await waitFor(process) { await $0.isBlockedAwaitingInput() }
    }

    /// Waits for a block to lift, after the pending input has been answered.
    private func waitUntilUnblocked(_ process: NeovimProcess) async -> Bool {
        await waitFor(process) { await !$0.isBlockedAwaitingInput() }
    }

    /// While Neovim is blocked waiting for input it answers `nvim_get_mode`
    /// with `blocking` set and nothing else: requests time out, and a quit
    /// command issued then queues behind the block instead of running.
    /// Cancelling the pending input lifts the block, and the queued quit then
    /// runs — which is why nothing may be issued into a blocked Neovim.
    func testBlockedInputIsDetectedAndDefersCommands() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let blockedAtStart = await process.isBlockedAwaitingInput()
            XCTAssertFalse(blockedAtStart)

            let blocked = await blockOnRegisterWait(process)
            XCTAssertTrue(blocked)

            // A quit issued now queues behind the block: Neovim stays
            // blocked and alive, where a quit that ran would have ended the
            // connection.
            await process.perform(.quit(force: false))
            let watch = ContinuousClock.now.advanced(by: .milliseconds(500))
            while ContinuousClock.now < watch {
                let stillBlocked = await process.isBlockedAwaitingInput()
                XCTAssertTrue(stillBlocked)
                if !stillBlocked { break }
                try? await Task.sleep(for: .milliseconds(50))
            }

            // Esc through `nvim_input` is what reaches a blocked Neovim. It
            // cancels the wait, the queued quit then runs, and the connection
            // ends.
            await process.perform(.input("\u{1b}"))
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            var exited = false
            while ContinuousClock.now < deadline {
                if (try? await process.request("nvim_get_mode")) == nil {
                    exited = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(exited)
        }
    }

    /// The reported flow: `q` waits for a register name, Cmd-S reports that
    /// Neovim is waiting, and once the register name is given the save works
    /// normally — including offering a filename for an unnamed buffer, which
    /// is what a write sent into the block would have lost.
    func testUnnamedBufferSaveIsOfferedAfterTheBlockClears() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("hello")])])
            XCTAssertFalse(changed.isError)

            let blocked = await blockOnRegisterWait(process)
            XCTAssertTrue(blocked)

            // Cmd-S's own sequence: no keys are pending, so this is not a
            // mapping pause, and the write reports the block.
            let allowed = await process.canSave()
            XCTAssertTrue(allowed)
            let refused = await process.writeCurrentBuffer()
            XCTAssertEqual(refused, .awaitingInput)

            // Give the register name, as the user does after the report.
            await process.perform(.input("q"))
            let cleared = await waitUntilUnblocked(process)
            XCTAssertTrue(cleared)

            // E32 now reaches the caller, which is what puts up a save panel.
            let outcome = await process.writeCurrentBuffer()
            XCTAssertEqual(outcome, .needsFilename)
        }
    }

    /// A key that starts a longer mapping blocks Neovim until `'timeoutlen'`
    /// runs out. That pause is told apart from a wait on the user and ended,
    /// so the write runs and its E32 reaches the caller long before the
    /// timeout would have.
    func testSaveEndsAMappingPause() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let setup = try await process.request("nvim_exec2", [
                .string("set timeoutlen=10000 | nnoremap ,x <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("hello")])])
            XCTAssertFalse(changed.isError)

            await process.perform(.input(","))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)
            let paused = await process.isPausedOnMapping()
            XCTAssertTrue(paused)

            let start = ContinuousClock.now
            let allowed = await process.canSave()
            XCTAssertTrue(allowed)
            let outcome = await process.writeCurrentBuffer()
            XCTAssertEqual(outcome, .needsFilename)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        }
    }

    /// A mapping prefix that is also an operator: ending the pause leaves `d`
    /// pending. The save aborts it, as for an operator typed on its own, so
    /// Neovim is back in Normal mode once the file is written.
    func testSaveAbortsAnOperatorLeftByAMappingPause() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("nvmm-save-\(UUID().uuidString)").path
            defer { try? FileManager.default.removeItem(atPath: path) }
            let named = try await process.request(
                "nvim_buf_set_name", [.int(0), .string(path)])
            XCTAssertFalse(named.isError)
            let setup = try await process.request("nvim_exec2", [
                .string("set timeoutlen=10000 | nnoremap ds <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)

            await process.perform(.input("d"))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let allowed = await process.canSave()
            XCTAssertTrue(allowed)
            let outcome = await process.writeCurrentBuffer()
            XCTAssertEqual(outcome, .written)
            let mode = await process.mode()
            XCTAssertEqual(mode, .normal)
        }
    }

    /// A paste during a mapping pause ends the pause and lands, rather than
    /// being refused as if Neovim were waiting on the user.
    func testPasteEndsAMappingPause() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let setup = try await process.request("nvim_exec2", [
                .string("set timeoutlen=10000 | nnoremap ,x <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)

            await process.perform(.input(","))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            await process.perform(.paste("hello", refused: {
                XCTFail("the paste was refused")
            }))
            let pasted = await waitUntilTrue(
                process, "getline(1) ==# 'hello'")
            XCTAssertTrue(pasted)
        }
    }

    /// Commands gated on `prepareForCommand` — Open, deleting a buffer — end
    /// a mapping pause before reading the mode, so an operator the pause
    /// leaves behind is cleared rather than left to swallow the command.
    func testPrepareForCommandEndsAMappingPause() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let setup = try await process.request("nvim_exec2", [
                .string("set timeoutlen=10000 | nnoremap ds <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)

            await process.perform(.input("d"))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let start = ContinuousClock.now
            let prepared = await process.prepareForCommand(
                dismissingHitEnter: false)
            XCTAssertTrue(prepared)
            // Normal mode is reported during the pause too, so the pause
            // must also have ended.
            let normal = await waitFor(process) { process in
                guard await !process.isBlockedAwaitingInput() else {
                    return false
                }
                return await process.mode() == .normal
            }
            XCTAssertTrue(normal)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        }
    }

    /// Quit's own sequence during a mapping pause: the block check ends the
    /// pause, the unsaved check answers, and the quit runs, all long before
    /// `'timeoutlen'` would have ended the pause.
    func testQuitEndsAMappingPause() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let setup = try await process.request("nvim_exec2", [
                .string("set timeoutlen=10000 | nnoremap ,x <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)

            await process.perform(.input(","))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let start = ContinuousClock.now
            let stays = await process.staysBlockedAwaitingInput()
            XCTAssertFalse(stays)
            let unsaved = await process.hasUnsavedBuffers()
            XCTAssertFalse(unsaved)
            await process.perform(.quit(force: false))
            let exited = await waitForExit(process)
            XCTAssertTrue(exited)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(3))
        }
    }

    /// The keys a pause releases run before the unsaved check reads the
    /// buffers, so a change they make is seen, and Quit asks before
    /// discarding it rather than issuing a forced quit unasked.
    func testQuitSeesAChangeMadeByKeysAMappingPauseReleases() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("abc")])])
            XCTAssertFalse(changed.isError)
            let setup = try await process.request("nvim_exec2", [
                .string("set nomodified timeoutlen=10000 | nnoremap xy <Nop>"),
                .map([])])
            XCTAssertFalse(setup.isError)
            let unsavedAtStart = await process.hasUnsavedBuffers()
            XCTAssertFalse(unsavedAtStart)

            await process.perform(.input("x"))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let stays = await process.staysBlockedAwaitingInput()
            XCTAssertFalse(stays)
            let unsaved = await process.hasUnsavedBuffers()
            XCTAssertTrue(unsaved)
            let line = try await process.request("nvim_get_current_line")
            XCTAssertEqual(line.result.stringValue, "bc")
        }
    }

    /// A wait on the user is reported to Quit at once, and nothing is typed
    /// into it: once the user cancels the wait, Neovim is still running and
    /// the buffer is as it was.
    func testQuitIsDeferredWhileAwaitingInput() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("abc")])])
            XCTAssertFalse(changed.isError)
            let blocked = await blockOnRegisterWait(process)
            XCTAssertTrue(blocked)

            let start = ContinuousClock.now
            let stays = await process.staysBlockedAwaitingInput()
            XCTAssertTrue(stays)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))

            await process.perform(.input("\u{1b}"))
            let kept = await waitForEditorState(
                process, mode: .normal, line: "abc")
            XCTAssertTrue(kept)
            let recording = try await process.request(
                "nvim_eval", [.string("reg_recording()")])
            XCTAssertEqual(recording.result.stringValue, "")
        }
    }

    /// Quit's own sequence with a command-line window open, in Normal and
    /// Insert mode, forced and not: Neovim quits rather than refusing.
    func testQuitFromACommandLineWindow() async throws {
        for (keys, mode, force) in [("q:", "n", false), ("q:i", "i", false),
                                    ("q:i", "i", true)] {
            try await withNvim { process in
                try await attachLinegridUI(process)
                if force {
                    let changed = try await process.request(
                        "nvim_buf_set_lines",
                        [.int(0), .int(0), .int(-1), .bool(true),
                         .array([.string("abc")])])
                    XCTAssertFalse(changed.isError)
                }
                await process.perform(.input(keys))
                let opened = await waitFor(process) {
                    let reply = try? await $0.request(
                        "nvim_eval",
                        [.string("win_gettype() .. mode()")])
                    return reply?.result.stringValue == "command" + mode
                }
                XCTAssertTrue(opened, keys)

                let stays = await process.staysBlockedAwaitingInput()
                XCTAssertFalse(stays, keys)
                let unsaved = await process.hasUnsavedBuffers()
                XCTAssertEqual(unsaved, force, keys)
                await process.perform(.quit(force: force))
                let exited = await waitForExit(process)
                XCTAssertTrue(exited, "\(keys) force: \(force)")
            }
        }
    }

    /// Waits for Neovim to end the connection, as it does once it quits.
    private func waitForExit(_ process: NeovimProcess) async -> Bool {
        await waitFor(process, timeout: .seconds(3)) {
            (try? await $0.request("nvim_get_mode")) == nil
        }
    }

    /// The hit-enter prompt has no keys pending, so it is not a mapping
    /// pause. A prompt that blocks, as 0.12's does, refuses a save outright,
    /// before Save As puts up a panel it could not finish. One that answers
    /// requests, as 0.13's does, lets the write run through it.
    func testSaveAtTheHitEnterPromptFollowsItsBlocking() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            await process.perform(.input(":echo \"a\\nb\"\r"))
            let prompted = await waitFor(process) {
                await $0.mode() == .promptEnter
            }
            XCTAssertTrue(prompted)
            let blocked = await process.isBlockedAwaitingInput()
            let paused = await process.isPausedOnMapping()
            XCTAssertFalse(paused)

            let allowed = await process.canSave()
            XCTAssertEqual(allowed, !blocked)
            let stillPrompted = await process.mode()
            XCTAssertEqual(stillPrompted, .promptEnter)
        }
    }

    /// A command-line window holds commands, not the document, so saving
    /// there is refused rather than failing with E382.
    func testSaveIsRefusedInACommandLineWindow() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            await process.perform(.input("q:"))
            let opened = await waitFor(process) {
                let reply = try? await $0.request(
                    "nvim_eval", [.string("getcmdwintype()")])
                return reply?.result.stringValue == ":"
            }
            XCTAssertTrue(opened)

            let allowed = await process.canSave()
            XCTAssertFalse(allowed)
        }
    }

    /// The Help menu types its command rather than issuing it, so it reaches
    /// a Neovim blocked awaiting input — where an `nvim_command` would queue
    /// behind the block instead. The leading keys answer the pending wait.
    func testOpenHelpTopicWorksWhileBlockedAwaitingInput() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)

            let blocked = await blockOnRegisterWait(process)
            XCTAssertTrue(blocked)

            await process.openHelpTopic("help")
            let opened = await waitUntilTrue(process, "&buftype ==# 'help'")
            XCTAssertTrue(opened)
            // The block is gone: the typed keys cleared the pending wait.
            let stillBlocked = await process.isBlockedAwaitingInput()
            XCTAssertFalse(stillBlocked)
        }
    }

    func testNewBufferPreservesModifiedBufferWithNohidden() async throws {
        try await withNvim { process in
            // The command is typed, and Neovim reads typed input only once a
            // UI is attached: `--embed` waits for one before entering its
            // main loop.
            try await attachLinegridUI(process)
            let oldReply = try await process.request(
                "nvim_eval", [.string("bufnr('%')")])
            XCTAssertFalse(oldReply.isError)
            let old = try XCTUnwrap(oldReply.result.integer?.signed)
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(MPInteger(old)), .int(0), .int(-1), .bool(true),
                 .array([.string("unsaved")])])
            XCTAssertFalse(changed.isError)
            let nohidden = try await process.request(
                "nvim_command", [.string("set nohidden")])
            XCTAssertFalse(nohidden.isError)

            await process.newDocument(inBuffers: true)
            let created = await waitUntilTrue(
                process, "bufnr('%') != \(old)")
            XCTAssertTrue(created)

            let lua = """
                local old = ...
                return {
                  vim.o.hidden,
                  vim.api.nvim_get_current_buf(),
                  vim.fn.tabpagenr('$'),
                  vim.api.nvim_buf_is_loaded(old),
                  vim.bo[old].modified,
                }
                """
            let state = try await process.request(
                "nvim_exec_lua",
                [.string(lua), .array([.int(MPInteger(old))])])
            let values = try XCTUnwrap(state.result.arrayValue)

            XCTAssertEqual(values.count, 5)
            XCTAssertEqual(values[0], .bool(false))
            XCTAssertNotEqual(values[1].integer?.signed, old)
            XCTAssertEqual(values[2].integer?.signed, 1)
            XCTAssertEqual(values[3], .bool(true))
            XCTAssertEqual(values[4], .bool(true))
        }
    }

    func testWriteFailurePreservesNeovimMessage() async throws {
        try await withNvim { process in
            let path = "/private/tmp/nvmm-\(UUID().uuidString)/file"
            let changed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("unsaved")])])
            XCTAssertFalse(changed.isError)
            let named = try await process.request(
                "nvim_buf_set_name", [.int(0), .string(path)])
            XCTAssertFalse(named.isError)

            let outcome = await process.writeCurrentBuffer()
            guard case .failed(let detail) = outcome else {
                return XCTFail("expected write failure, got \(outcome)")
            }
            XCTAssertTrue(detail.contains("E212:"), detail)
            XCTAssertTrue(
                detail.contains("Can't open file for writing"), detail)
        }
    }

    /// Save As renames the document rather than copying it out: the buffer
    /// takes the new name, is no longer modified, and the alternate buffer
    /// `:saveas` leaves behind under the old name is wiped, so the window
    /// still holds one document.
    func testSaveAsRenamesTheBufferAndWipesTheOldName() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let old = directory.appendingPathComponent("old").path
            let new = directory.appendingPathComponent("new file %").path
            try "old\n".write(toFile: old, atomically: true, encoding: .utf8)

            let edited = try await process.request(
                "nvim_exec_lua",
                [.string("""
                    vim.api.nvim_cmd({cmd='edit', args={...}}, {})
                    vim.api.nvim_buf_set_lines(0, 0, -1, true, {'edited'})
                    """),
                 .array([.string(old)])])
            XCTAssertFalse(edited.isError)

            let outcome = await process.writeAs(new)
            XCTAssertEqual(outcome, .written)

            let state = try await process.request(
                "nvim_exec_lua",
                [.string("""
                    local old = ...
                    return {vim.api.nvim_buf_get_name(0), vim.bo.modified,
                            vim.fn.bufexists(old) == 1,
                            #vim.fn.getbufinfo({buflisted = 1})}
                    """),
                 .array([.string(old)])])
            let values = try XCTUnwrap(state.result.arrayValue)
            XCTAssertEqual(values.count, 4)
            XCTAssertEqual(values[0].stringValue, new)
            XCTAssertEqual(values[1], .bool(false))
            XCTAssertEqual(values[2], .bool(false))
            XCTAssertEqual(values[3].integer?.signed, 1)

            // The edit went to the new file; the old one is left as it was.
            XCTAssertEqual(try String(contentsOfFile: new, encoding: .utf8),
                           "edited\n")
            XCTAssertEqual(try String(contentsOfFile: old, encoding: .utf8),
                           "old\n")
        }
    }

    /// Saving a brand-new document under a name: `:saveas` leaves the empty
    /// name behind as a `[No Name]` buffer, which is wiped too, so the window
    /// is left holding the one document that was just named.
    func testSaveAsFromAnUnnamedBufferLeavesNoStrayBuffer() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let path = directory.appendingPathComponent("named").path

            let typed = try await process.request(
                "nvim_buf_set_lines",
                [.int(0), .int(0), .int(-1), .bool(true),
                 .array([.string("typed")])])
            XCTAssertFalse(typed.isError)

            let outcome = await process.writeAs(path)
            XCTAssertEqual(outcome, .written)

            let state = try await process.request(
                "nvim_exec_lua",
                [.string("""
                    return {vim.api.nvim_buf_get_name(0), vim.bo.modified,
                            #vim.api.nvim_list_bufs()}
                    """),
                 .array([])])
            let values = try XCTUnwrap(state.result.arrayValue)
            XCTAssertEqual(values.count, 3)
            XCTAssertEqual(values[0].stringValue, path)
            XCTAssertEqual(values[1], .bool(false))
            XCTAssertEqual(values[2].integer?.signed, 1)
            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8),
                           "typed\n")
        }
    }

    /// Cmd-S while typing: the write covers the text just typed, and Neovim
    /// is left in Insert mode rather than dropped into Normal mode.
    func testSaveFromInsertModeWritesAndStaysInInsertMode() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("nvmm-save-\(UUID().uuidString)").path
            defer { try? FileManager.default.removeItem(atPath: path) }
            let named = try await process.request(
                "nvim_buf_set_name", [.int(0), .string(path)])
            XCTAssertFalse(named.isError)

            await process.perform(.input("ihello"))
            let typed = await waitForEditorState(
                process, mode: .insert, line: "hello")
            XCTAssertTrue(typed)

            let allowed = await process.canSave()
            XCTAssertTrue(allowed)
            let outcome = await process.writeCurrentBuffer()
            XCTAssertEqual(outcome, .written)

            let mode = await process.mode()
            XCTAssertEqual(mode, .insert)
            let written = try String(contentsOfFile: path, encoding: .utf8)
            XCTAssertEqual(written, "hello\n")
        }
    }

    func testUndoRedoReportsBoundariesAndPreservesInsertMode() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            await process.perform(.input("iabc"))

            let firstUndo = await process.performUndoRedo(.undo)
            XCTAssertEqual(firstUndo, .changed)
            let undone = await waitForEditorState(
                process, mode: .insert, line: "")
            XCTAssertTrue(undone)
            let oldestUndo = await process.performUndoRedo(.undo)
            XCTAssertEqual(oldestUndo, .boundary)

            let firstRedo = await process.performUndoRedo(.redo)
            XCTAssertEqual(firstRedo, .changed)
            let redone = await waitForEditorState(
                process, mode: .insert, line: "abc")
            XCTAssertTrue(redone)
            let newestRedo = await process.performUndoRedo(.redo)
            XCTAssertEqual(newestRedo, .boundary)
        }
    }

    func testNeovimBellEventsReachTheUIStream() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            let audible = expectation(description: "audible bell")
            let visual = expectation(description: "visual bell")
            let collector = Task {
                var iterator = process.bells.makeAsyncIterator()
                if await iterator.next() == .audible {
                    audible.fulfill()
                }
                if await iterator.next() == .visual {
                    visual.fulfill()
                }
            }
            defer { collector.cancel() }

            _ = try await process.request(
                "nvim_command",
                [.string("set belloff= novisualbell")])
            await process.perform(.input("<Esc>"))
            await fulfillment(of: [audible], timeout: 2)

            _ = try await process.request(
                "nvim_command", [.string("set visualbell")])
            await process.perform(.input("<Esc>"))
            await fulfillment(of: [visual], timeout: 2)
        }
    }

    /// Types `abc` in Insert mode and returns to Normal mode, leaving one
    /// change to undo, then sets up a mapping with a long `'timeoutlen'`.
    private func prepareUndoDuringPause(
        _ process: NeovimProcess, mapping: String, timeoutlen: Int = 10000
    ) async throws {
        try await attachLinegridUI(process)
        await process.perform(.input("iabc\u{1b}"))
        let typed = await waitForEditorState(
            process, mode: .normal, line: "abc")
        XCTAssertTrue(typed)
        let setup = try await process.request("nvim_exec2", [
            .string("set timeoutlen=\(timeoutlen) | nnoremap \(mapping) <Nop>"),
            .map([])])
        XCTAssertFalse(setup.isError)
    }

    /// Undo during a mapping pause ends the pause and undoes, long before
    /// `'timeoutlen'` would have ended it.
    func testUndoEndsAMappingPause() async throws {
        try await withNvim { process in
            try await prepareUndoDuringPause(process, mapping: ",x")
            await process.perform(.input(","))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let start = ContinuousClock.now
            let outcome = await process.performUndoRedo(.undo)
            XCTAssertEqual(outcome, .changed)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
            let undone = await waitForEditorState(
                process, mode: .normal, line: "")
            XCTAssertTrue(undone)
        }
    }

    /// A mapping prefix that is also an operator: the keys for Undo are
    /// chosen after the pause ends, from the operator-pending mode it
    /// leaves, so the operator is cancelled rather than handed `u` as its
    /// motion. The short `'timeoutlen'` is not needed to pass; it keeps the
    /// test telling. Were the mode read before the pause ended, the pause
    /// would still end, on its own, within the undo's deadline, and `u`
    /// would reach the pending `d` as its motion.
    func testUndoAfterAnOperatorLeftByAMappingPause() async throws {
        try await withNvim { process in
            try await prepareUndoDuringPause(
                process, mapping: "ds", timeoutlen: 500)
            await process.perform(.input("d"))
            let blocked = await waitFor(process) {
                await $0.isBlockedAwaitingInput()
            }
            XCTAssertTrue(blocked)

            let outcome = await process.performUndoRedo(.undo)
            XCTAssertEqual(outcome, .changed)
            let undone = await waitForEditorState(
                process, mode: .normal, line: "")
            XCTAssertTrue(undone)
        }
    }

    /// Undo while Neovim waits on the user is unavailable at once, without
    /// parking the input queue behind requests the block would hold.
    func testUndoIsUnavailableWhileAwaitingInput() async throws {
        try await withNvim { process in
            try await prepareUndoDuringPause(process, mapping: ",x")
            let blocked = await blockOnRegisterWait(process)
            XCTAssertTrue(blocked)

            let start = ContinuousClock.now
            let outcome = await process.performUndoRedo(.undo)
            XCTAssertEqual(outcome, .unavailable)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))

            // Nothing was queued: answering the wait leaves the text as it
            // was.
            await process.perform(.input("q"))
            let cleared = await waitUntilUnblocked(process)
            XCTAssertTrue(cleared)
            let kept = await waitForEditorState(
                process, mode: .normal, line: "abc")
            XCTAssertTrue(kept)
        }
    }

    /// Spawns Neovim reading `-` from a fresh pipe, returning the process
    /// and the pipe's write end, which the caller closes.
    private func spawnNvimReadingPipe() async throws
        -> (NeovimProcess, Int32) {
        let pipe = Spawn.openPipe()
        XCTAssertEqual(pipe.error, 0)
        do {
            let process = try await spawnNvim(
                ["--embed", "-n", "-u", "NONE", "-i", "NONE", "-"],
                standardInput: StandardInput(pipe.pipe.readEnd))
            return (process, pipe.pipe.writeEnd)
        } catch {
            close(pipe.pipe.writeEnd)
            throw error
        }
    }

    /// Piped text that ends well after the setup deadline still becomes
    /// the first buffer: the request after attaching waits for the pipe.
    /// An answer before the attach, given while Neovim waits for it, says
    /// nothing about the read.
    func testSlowPipedInputOutlastsTheSetupDeadline() async throws {
        let (process, writer) = try await spawnNvimReadingPipe()
        _ = await process.isBlockedAwaitingInput()
        XCTAssertTrue(process.readingPipedInput)
        XCTAssertTrue(process.startupUnanswered)
        let writing = Task.detached {
            try? await Task.sleep(for: .seconds(1))
            _ = write(writer, "alpha\nbeta\n", 11)
            close(writer)
        }
        var options = UIOptions()
        options.extLinegrid = true
        let result = await process.uiAttach(
            width: 80, height: 24, options: options,
            timeout: .milliseconds(300))
        await writing.value

        XCTAssertEqual(result.status, .success, result.message)
        XCTAssertFalse(process.readingPipedInput)
        let lines = try await process.request(
            "nvim_eval", [.string("join(getline(1, '$'), ',')")])
        XCTAssertEqual(lines.result.stringValue, "alpha,beta")
    }

    /// Neovim can stop at a prompt after reading piped text, here the
    /// ATTENTION dialog for a file with a stale swap. The request after
    /// attaching waits on the prompt, but the mode query is answered, which
    /// ends the read state: closing then reports the prompt instead of
    /// ending a Neovim that holds the text.
    func testPromptAfterPipedInputEndsTheReadState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("nvmm-swap-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("edited.txt").path
        try Data("text\n".utf8).write(to: URL(fileURLWithPath: file))
        let swap = ["--cmd", "set directory=\(root.path)//"]

        // A Neovim that dies with a change preserved leaves a stale swap.
        let first = try await spawnNvim(
            ["--embed", "-u", "NONE", "-i", "NONE"] + swap + [file])
        try await attachLinegridUI(first)
        _ = try await first.request("nvim_command", [.string("normal! ix")])
        _ = try await first.request("nvim_command", [.string("preserve")])
        _ = await first.terminateChild()

        let pipe = Spawn.openPipe()
        XCTAssertEqual(pipe.error, 0)
        _ = write(pipe.pipe.writeEnd, "piped\n", 6)
        close(pipe.pipe.writeEnd)
        let process = try await spawnNvim(
            ["--embed", "-u", "NONE", "-i", "NONE"] + swap
                + ["-o", "-", "--", root.appendingPathComponent("x").path,
                   file],
            standardInput: StandardInput(pipe.pipe.readEnd))
        var options = UIOptions()
        options.extLinegrid = true
        let attach = Task {
            await process.uiAttach(width: 80, height: 24, options: options,
                                   timeout: .milliseconds(300))
        }
        defer { attach.cancel() }

        let blocked = await waitFor(process, timeout: .seconds(5)) {
            await $0.isBlockedAwaitingInput()
        }
        XCTAssertTrue(blocked)
        XCTAssertFalse(process.readingPipedInput)
    }

    /// A Neovim stuck reading a pipe that never ends answers nothing, and
    /// a disconnect does not end it, but terminating the child does.
    func testPipedInputThatNeverEndsIsTerminated() async throws {
        let (process, writer) = try await spawnNvimReadingPipe()
        defer { close(writer) }
        var options = UIOptions()
        options.extLinegrid = true
        let attach = Task {
            await process.uiAttach(width: 80, height: 24, options: options,
                                   timeout: .milliseconds(300))
        }
        try await Task.sleep(for: .seconds(1))
        XCTAssertTrue(process.startupUnanswered)

        await process.disconnect()
        let clock = ContinuousClock()
        let start = clock.now
        let termination = await process.terminateChild()
        XCTAssertNotNil(termination)
        XCTAssertLessThan(start.duration(to: clock.now), .seconds(3))
        let result = await attach.value
        XCTAssertNotEqual(result.status, .success)
        XCTAssertFalse(process.readingPipedInput)
    }

    func testUndoRedoIsUnavailableWithoutAConnection() async {
        let process = NeovimProcess()
        let outcome = await process.performUndoRedo(.undo)
        XCTAssertEqual(outcome, .unavailable)
    }

    func testRedoReportsBoundaryOnNewUndoBranch() async throws {
        try await withNvim { process in
            try await attachLinegridUI(process)
            _ = try await process.request(
                "nvim_input", [.string("iabc\u{1b}")])
            let firstChange = await waitForEditorState(
                process, mode: .normal, line: "abc")
            XCTAssertTrue(firstChange)
            let firstUndo = await process.performUndoRedo(.undo)
            XCTAssertEqual(firstUndo, .changed)

            _ = try await process.request(
                "nvim_input", [.string("iX\u{1b}")])
            let branchChange = await waitForEditorState(
                process, mode: .normal, line: "X")
            XCTAssertTrue(branchChange)
            let branchRedo = await process.performUndoRedo(.redo)
            XCTAssertEqual(branchRedo, .boundary)
            let branchUndo = await process.performUndoRedo(.undo)
            XCTAssertEqual(branchUndo, .changed)
        }
    }
}
