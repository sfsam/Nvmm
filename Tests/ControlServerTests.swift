//
//  NvmmTests
//  ControlServerTests.swift
//

import Darwin
import Foundation
import XCTest
@testable import Nvmm

final class ControlServerTests: XCTestCase {

    @MainActor
    func testRequestAcknowledgesAndCompletesWait() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            request, _, channel in
            XCTAssertEqual(request.files, ["new-file"])
            channel.accepted(wait: request.wait)
            channel.closed()
        }
        defer { server.stop() }

        var request = CLIRequest(arguments: [], files: ["new-file"],
                                 workingDirectory: "/tmp",
                                 forceNewWindow: false, wait: true)
        request.environment = [:]
        let responses = try await Self.exchangeAsync(
            request, path: endpoint.socketPath)

        XCTAssertEqual(responses, [.accepted, .closed])
    }

    @MainActor
    func testServerRejectsUnsupportedForwardedArgument() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, _ in XCTFail("Invalid request reached the app handler")
        }
        defer { server.stop() }

        var request = CLIRequest(arguments: ["--headless"], files: [],
                                 workingDirectory: "/tmp",
                                 forceNewWindow: false, wait: false)
        request.environment = [:]
        let responses = try await Self.exchangeAsync(
            request, path: endpoint.socketPath)

        XCTAssertEqual(responses.count, 1)
        XCTAssertEqual(responses.first?.status, .error)
    }

    @MainActor
    func testServerRecoversStaleOwnedSocket() throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        try Self.leaveStaleSocket(at: endpoint.socketPath)

        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, channel in channel.accepted(wait: false)
        }
        server.stop()
    }

    @MainActor
    func testIdleConnectionExpires() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let limits = ControlServerLimits(
            maximumPendingConnections: 1,
            preRequestIdleTimeout: 0.05,
            descriptorRetryInterval: 0.05)
        let server = try ControlServer(path: endpoint.socketPath,
                                       limits: limits) { _, _, _ in
            XCTFail("Idle connection reached the handler")
        }
        defer { server.stop() }

        let descriptor = try Self.connect(to: endpoint.socketPath)
        defer { close(descriptor) }
        let response = try await Self.readResponseAsync(descriptor)

        XCTAssertNil(response)
        XCTAssertEqual(server.pendingConnectionCount, 0)
    }

    /// A connection over the pending cap is told why rather than left to
    /// hang, and the slot frees once the pending connection closes.
    @MainActor
    func testPendingCapRejectsUntilTheSlotIsReleased() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let limits = ControlServerLimits(
            maximumPendingConnections: 1,
            preRequestIdleTimeout: 2,
            descriptorRetryInterval: 0.05)
        let server = try ControlServer(path: endpoint.socketPath,
                                       limits: limits) { _, _, channel in
            channel.accepted(wait: false)
        }
        defer { server.stop() }

        let pending = try Self.connect(to: endpoint.socketPath)
        let reachedCap = await waitUntil {
            server.pendingConnectionCount == 1
        }
        XCTAssertTrue(reachedCap)

        let refused = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        XCTAssertEqual(refused, [CLIResponse.error(
            "Too many pending control connections.")])

        close(pending)
        let releasedSlot = await waitUntil {
            server.pendingConnectionCount == 0
        }
        XCTAssertTrue(releasedSlot)

        let accepted = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        XCTAssertEqual(accepted, [.accepted])
    }

    @MainActor
    func testCompletedRequestCancelsIdleDeadline() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let limits = ControlServerLimits(
            maximumPendingConnections: 1,
            preRequestIdleTimeout: 0.03,
            descriptorRetryInterval: 0.05)
        let server = try ControlServer(path: endpoint.socketPath,
                                       limits: limits) { _, _, channel in
            Task {
                try? await Task.sleep(for: .milliseconds(100))
                channel.accepted(wait: false)
            }
        }
        defer { server.stop() }

        let responses = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        XCTAssertEqual(responses, [.accepted])
    }

    @MainActor
    func testWaitConnectionHasNoIdleDeadline() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let limits = ControlServerLimits(
            maximumPendingConnections: 1,
            preRequestIdleTimeout: 0.03,
            descriptorRetryInterval: 0.05)
        var waitAccepted = false
        let server = try ControlServer(path: endpoint.socketPath,
                                       limits: limits) { request, _, channel in
            channel.accepted(wait: request.wait)
            if request.wait {
                waitAccepted = true
                Task {
                    try? await Task.sleep(for: .milliseconds(100))
                    channel.closed()
                }
            }
        }
        defer { server.stop() }

        async let waitResponses = Self.exchangeAsync(
            Self.request(wait: true), path: endpoint.socketPath)
        let waiting = await waitUntil { waitAccepted }
        XCTAssertTrue(waiting)
        let ordinaryResponses = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        XCTAssertEqual(ordinaryResponses, [.accepted])
        let completedWaitResponses = try await waitResponses
        XCTAssertEqual(completedWaitResponses, [.accepted, .closed])
    }

    @MainActor
    func testDescriptorExhaustionRetriesWithoutRestart() async throws {
        for injectedError in [EMFILE, ENFILE] {
            let endpoint = try TestEndpoint()
            var shouldFail = true
            let limits = ControlServerLimits(
                maximumPendingConnections: 1,
                preRequestIdleTimeout: 2,
                descriptorRetryInterval: 0.03)
            let server = try ControlServer(
                path: endpoint.socketPath,
                limits: limits,
                acceptClient: { descriptor in
                    if shouldFail {
                        shouldFail = false
                        errno = injectedError
                        return -1
                    }
                    return Darwin.accept(descriptor, nil, nil)
                },
                handler: { _, _, channel in
                    channel.accepted(wait: false)
                })

            let responses = try await Self.exchangeAsync(
                Self.request(), path: endpoint.socketPath)
            XCTAssertEqual(responses, [.accepted])
            server.stop()
            endpoint.remove()
        }
    }

    @MainActor
    func testPendingReleaseRearmsPausedAcceptSource() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        var acceptCount = 0
        let limits = ControlServerLimits(
            maximumPendingConnections: 2,
            preRequestIdleTimeout: 2,
            descriptorRetryInterval: 0.2)
        let server = try ControlServer(
            path: endpoint.socketPath,
            limits: limits,
            acceptClient: { descriptor in
                acceptCount += 1
                if acceptCount == 2 {
                    errno = EMFILE
                    return -1
                }
                return Darwin.accept(descriptor, nil, nil)
            },
            handler: { _, _, channel in
                channel.accepted(wait: false)
            })
        defer { server.stop() }

        let pending = try Self.connect(to: endpoint.socketPath)
        let firstAccepted = await waitUntil {
            server.pendingConnectionCount == 1
        }
        XCTAssertTrue(firstAccepted)
        async let second = Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        let paused = await waitUntil { server.acceptIsPaused }
        XCTAssertTrue(paused)
        close(pending)

        let secondResponses = try await second
        XCTAssertEqual(secondResponses, [.accepted])
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(server.acceptIsPaused)
    }

    @MainActor
    func testStopBalancesPausedAcceptSource() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let limits = ControlServerLimits(
            maximumPendingConnections: 1,
            preRequestIdleTimeout: 2,
            descriptorRetryInterval: 2)
        let server = try ControlServer(
            path: endpoint.socketPath,
            limits: limits,
            acceptClient: { _ in
                errno = EMFILE
                return -1
            },
            handler: { _, _, _ in XCTFail("Request was accepted") })

        let descriptor = try Self.connect(to: endpoint.socketPath)
        defer { close(descriptor) }
        let paused = await waitUntil { server.acceptIsPaused }
        XCTAssertTrue(paused)
        server.stop()
        XCTAssertEqual(lstat(endpoint.socketPath, nil), -1)
        XCTAssertEqual(errno, ENOENT)
    }

    /// A request's standard input rides on its last byte and reaches the
    /// handler readable.
    @MainActor
    func testStandardInputArrivesWithTheRequest() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        var received: String?
        let server = try ControlServer(path: endpoint.socketPath) {
            _, input, channel in
            if let fd = input?.take() {
                var buffer = [UInt8](repeating: 0, count: 64)
                let count = read(fd, &buffer, buffer.count)
                received = String(decoding: buffer[0..<max(count, 0)],
                                  as: UTF8.self)
                close(fd)
            }
            channel.accepted(wait: false)
        }
        defer { server.stop() }
        let pipe = Spawn.openPipe()
        XCTAssertEqual(pipe.error, 0)
        defer { close(pipe.pipe.readEnd) }
        _ = Darwin.write(pipe.pipe.writeEnd, "piped\n", 6)
        close(pipe.pipe.writeEnd)

        var request = Self.request()
        request.standardInput = true
        let responses = try await Self.exchangeAsync(
            request, path: endpoint.socketPath,
            standardInput: pipe.pipe.readEnd)

        XCTAssertEqual(responses, [.accepted])
        XCTAssertEqual(received, "piped\n")
    }

    /// Standard input must arrive exactly when the request declares it. A
    /// descriptor the request did not declare is closed.
    @MainActor
    func testStandardInputMustMatchTheRequest() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, _ in XCTFail("Mismatched request was accepted")
        }
        defer { server.stop() }
        let mismatch = CLIResponse.error(
            CLIProtocolError.mismatchedStandardInput.message)

        var declared = Self.request()
        declared.standardInput = true
        let missing = try await Self.exchangeAsync(
            declared, path: endpoint.socketPath)
        XCTAssertEqual(missing, [mismatch])

        let pipe = Spawn.openPipe()
        XCTAssertEqual(pipe.error, 0)
        defer { close(pipe.pipe.writeEnd) }
        _ = fcntl(pipe.pipe.writeEnd, F_SETNOSIGPIPE, 1)
        let unexpected = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath,
            standardInput: pipe.pipe.readEnd)
        XCTAssertEqual(unexpected, [mismatch])

        // With this copy closed too, no reader is left.
        close(pipe.pipe.readEnd)
        XCTAssertEqual(Darwin.write(pipe.pipe.writeEnd, "x", 1), -1)
        XCTAssertEqual(errno, EPIPE)
    }

    /// A request that arrives over several reads is found by its final
    /// newline, and the connection ends after the response.
    @MainActor
    func testRequestSplitAcrossReadsIsAccepted() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, channel in channel.accepted(wait: false)
        }
        defer { server.stop() }

        let line = try Self.requestLine()
        let middle = line.count / 2
        let descriptor = try Self.connect(to: endpoint.socketPath)
        defer { close(descriptor) }
        try Self.write(line[..<middle], to: descriptor)
        try? await Task.sleep(for: .milliseconds(20))
        try Self.write(line[middle..<(line.count - 1)], to: descriptor)
        try? await Task.sleep(for: .milliseconds(20))
        try Self.write(line[(line.count - 1)...], to: descriptor)

        let response = try await Self.readResponseAsync(descriptor)
        XCTAssertEqual(response, .accepted)
        let end = try await Self.readResponseAsync(descriptor)
        XCTAssertNil(end)
    }

    @MainActor
    func testTrailingDataInALaterReadIsRejected() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, _ in XCTFail("Request with trailing data was accepted")
        }
        defer { server.stop() }

        var line = try Self.requestLine()
        line.append(UInt8(ascii: "x"))
        let middle = line.count / 2
        let descriptor = try Self.connect(to: endpoint.socketPath)
        defer { close(descriptor) }
        try Self.write(line[..<middle], to: descriptor)
        try? await Task.sleep(for: .milliseconds(20))
        try Self.write(line[middle...], to: descriptor)

        let response = try await Self.readResponseAsync(descriptor)
        XCTAssertEqual(response, CLIResponse.error(
            "Control request has trailing data."))
    }

    /// A held wait connection whose server is released without stop() is
    /// still closed, so its helper sees end-of-file.
    @MainActor
    func testReleasedServerClosesHeldConnection() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        var server: ControlServer? = try ControlServer(
            path: endpoint.socketPath) { request, _, channel in
            channel.accepted(wait: request.wait)
        }

        let descriptor = try Self.connect(to: endpoint.socketPath)
        defer { close(descriptor) }
        try Self.write(try Self.requestLine(wait: true), to: descriptor)
        let response = try await Self.readResponseAsync(descriptor)
        XCTAssertEqual(response, .accepted)

        XCTAssertNotNil(server)
        server = nil
        let end = try await Self.readResponseAsync(descriptor)
        XCTAssertNil(end)
    }

    /// A server released without stop() frees its path right away, though
    /// its listener closes later.
    @MainActor
    func testReleasedServerFreesItsPathAtOnce() throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        var server: ControlServer? = try ControlServer(
            path: endpoint.socketPath) { _, _, _ in }
        XCTAssertNotNil(server)
        server = nil

        let next = try ControlServer(path: endpoint.socketPath) { _, _, _ in }
        next.stop()
    }

    /// A second server that cannot start leaves the running one's socket.
    @MainActor
    func testRefusedServerKeepsTheRunningServersSocket() async throws {
        let endpoint = try TestEndpoint()
        defer { endpoint.remove() }
        let server = try ControlServer(path: endpoint.socketPath) {
            _, _, channel in channel.accepted(wait: false)
        }
        defer { server.stop() }

        XCTAssertThrowsError(
            try ControlServer(path: endpoint.socketPath) { _, _, _ in })

        let responses = try await Self.exchangeAsync(
            Self.request(), path: endpoint.socketPath)
        XCTAssertEqual(responses, [.accepted])
    }

    @MainActor
    private func waitUntil(
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    private nonisolated static func request(
        wait: Bool = false
    ) -> CLIRequest {
        var request = CLIRequest(arguments: [], files: ["new-file"],
                                 workingDirectory: "/tmp",
                                 forceNewWindow: false, wait: wait)
        request.environment = [:]
        return request
    }

    private nonisolated static func requestLine(
        wait: Bool = false
    ) throws -> Data {
        var line = try JSONEncoder().encode(request(wait: wait))
        line.append(0x0a)
        return line
    }

    private nonisolated static func write(
        _ data: Data, to descriptor: Int32
    ) throws {
        let count = data.withUnsafeBytes {
            Darwin.write(descriptor, $0.baseAddress, $0.count)
        }
        guard count == data.count else {
            throw CLIError.system(errno)
        }
    }

    /// Runs one request through the helper's own client, the way `nvmm`
    /// does: the acknowledgement, then the close for an accepted wait.
    private nonisolated static func exchange(
        _ request: CLIRequest, path: String, standardInput: Int32? = nil
    ) throws -> [CLIResponse] {
        let result = CLIEndpoint.connect(to: path)
        guard result.error == 0 else {
            throw CLIError.system(result.error)
        }
        defer { close(result.fd) }
        let client = CLIClient(descriptor: result.fd)
        try client.send(request, standardInput: standardInput)

        let first = try client.readResponse(waitForever: false)
        guard request.wait, first.status == .accepted else { return [first] }
        return [first, try client.readResponse(waitForever: false)]
    }

    private nonisolated static func exchangeAsync(
        _ request: CLIRequest, path: String, standardInput: Int32? = nil
    ) async throws -> [CLIResponse] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    continuation.resume(returning: try exchange(
                        request, path: path, standardInput: standardInput))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func connect(to path: String) throws -> Int32 {
        let result = CLIEndpoint.connect(to: path)
        guard result.error == 0 else {
            throw CLIError.system(result.error)
        }
        // Set while connected: macOS rejects it once the peer has closed.
        do {
            try setReceiveTimeout(result.fd)
        } catch {
            close(result.fd)
            throw error
        }
        return result.fd
    }

    private nonisolated static func readResponseAsync(
        _ descriptor: Int32
    ) async throws -> CLIResponse? {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                do {
                    var input = Data()
                    var byte: UInt8 = 0
                    while true {
                        let count = Darwin.read(descriptor, &byte, 1)
                        if count == 0 {
                            continuation.resume(returning: nil)
                            return
                        }
                        if count == -1 {
                            if errno == EINTR { continue }
                            throw CLIError.system(errno)
                        }
                        if byte == 0x0a {
                            continuation.resume(returning: try JSONDecoder()
                                .decode(CLIResponse.self, from: input))
                            return
                        }
                        input.append(byte)
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated static func setReceiveTimeout(
        _ descriptor: Int32
    ) throws {
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        guard setsockopt(
            descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 else {
            throw CLIError.system(errno)
        }
    }

    private nonisolated static func leaveStaleSocket(
        at path: String
    ) throws {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor != -1 else {
            throw CLIError.system(errno)
        }
        defer { close(descriptor) }

        let bytes = Array(path.utf8)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: bytes)
        }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0,
                            socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            throw CLIError.system(errno)
        }
    }
}

private nonisolated struct TestEndpoint: Sendable {
    let directory: String
    let socketPath: String

    init() throws {
        directory = "/tmp/nvmm-control-test-\(UUID().uuidString)"
        socketPath = directory + "/control.sock"
        try CLIEndpoint.prepareDirectory(directory)
    }

    func remove() {
        _ = unlink(socketPath)
        _ = rmdir(directory)
    }
}
