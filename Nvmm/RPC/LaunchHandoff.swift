//
//  Nvmm
//  LaunchHandoff.swift
//
//  Hands nvim's argv and RPC pipes to the nvmm-handoff helper that a login
//  shell execs. The shell runs with /dev/null as stdin and stdout, so the
//  profile, and every job it starts, never holds the RPC pipes. The helper
//  connects to a socket this listens on, receives the argv and the two pipe
//  ends, moves the ends onto its stdin and stdout, and execs nvim, which
//  keeps the shell's pid and everything else exec carries.
//
//  The message is the argv, each string ending in a NUL, with nvim's stdin
//  and stdout ends attached to its last byte as SCM_RIGHTS. That byte goes
//  after the rest is written, so only a whole message carries the ends.
//  Nvmm closes its copies of the ends once they are sent, or when the
//  launch ends first, so EOF still reports that nvim is gone. Each stage the
//  handoff reaches is reported, so the launch can tell whether nvim may
//  have started.
//

import Darwin
import Dispatch
import Foundation

nonisolated final class LaunchHandoff: @unchecked Sendable {
    /// How far the handoff got. `sending` comes just before the ends go
    /// out, so the helper cannot have them while the stage is `waiting`,
    /// and nvim may start from `sending` on. `sent` and `abandoned` are
    /// final; after `abandoned`, nvim never starts.
    enum Stage: Sendable { case waiting, sending, sent, abandoned }

    /// The socket the helper connects to.
    let socketPath: String
    private let directory: String
    private let listener: Int32
    private let queue = DispatchQueue(label: "Nvmm.LaunchHandoff")

    // Confined to `queue`.
    private var source: DispatchSourceRead?
    private var childPID: pid_t = 0
    private var message: [UInt8] = []
    private var pipeEnds: [Int32] = []
    private var onStage: (@Sendable (Stage) -> Void)?
    private var finished = false

    /// Listens on a socket in a new directory that only this user can open,
    /// in the per-user temporary directory, which `TMPDIR` cannot lengthen
    /// past what a socket path holds.
    init() throws(NeovimSpawnError) {
        let parent = CLIProtocol.userTemporaryDirectory() ?? "/tmp"
        var template = Array((parent as NSString)
            .appendingPathComponent("nvmm-XXXXXX").utf8CString)
        guard let made = mkdtemp(&template) else {
            throw NeovimSpawnError(code: errno, operation: "mkdtemp")
        }
        directory = String(cString: made)
        socketPath = directory + "/socket"

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd != -1 else {
            let code = errno
            rmdir(directory)
            throw NeovimSpawnError(code: code, operation: "socket")
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let code = Self.bind(fd, to: socketPath)
        guard code == 0 else {
            close(fd)
            unlink(socketPath)
            rmdir(directory)
            throw NeovimSpawnError(code: code, operation: "bind")
        }
        listener = fd
    }

    private static func bind(_ fd: Int32, to path: String) -> Int32 {
        do {
            let bound = try CLIEndpoint.withAddress(path) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
            guard bound == 0, listen(fd, 4) == 0 else { return errno }
            return 0
        } catch {
            return (error as? CLIError)?.code ?? EINVAL
        }
    }

    /// Waits for `childPID` to connect, then sends it `argv` and takes
    /// ownership of `pipeEnds`, nvim's stdin and stdout. `onStage` is
    /// called on the handoff's queue with each later stage.
    func start(childPID: pid_t, argv: [String], pipeEnds: [Int32],
               onStage: @escaping @Sendable (Stage) -> Void) {
        queue.async { [self] in
            guard !finished else {
                for fd in pipeEnds { close(fd) }
                onStage(.abandoned)
                return
            }
            self.childPID = childPID
            self.pipeEnds = pipeEnds
            self.onStage = onStage
            message = argv.flatMap { Array($0.utf8) + [0] }
            let source = DispatchSource.makeReadSource(
                fileDescriptor: listener, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptConnections() }
            // Closing the listener before the cancel handler runs could let
            // the source watch a new descriptor that reuses its number.
            let listener = listener
            source.setCancelHandler { close(listener) }
            self.source = source
            source.resume()
        }
    }

    /// Ends the handoff: removes the socket, so a helper that has not yet
    /// connected fails without starting nvim, and closes the pipe ends not
    /// yet sent.
    func cancel() {
        queue.async { self.finish() }
    }

    // Nothing else holds the handoff now, so its state is safe to touch.
    deinit { finish() }

    private func finish(sent: Bool = false) {
        guard !finished else { return }
        finished = true
        onStage?(sent ? .sent : .abandoned)
        onStage = nil
        for fd in pipeEnds { close(fd) }
        pipeEnds = []
        message = []
        if let source {
            source.cancel()
        } else {
            close(listener)
        }
        unlink(socketPath)
        rmdir(directory)
    }

    /// Only the launched child gets the message. Any other process that
    /// connects is closed with nothing sent, and the wait goes on, as it
    /// does for a peer that reset before it was accepted. A send to the
    /// child that fails still ends the handoff: the ends are closed, and
    /// EOF ends the launch. So does any other accept error, such as
    /// EMFILE, which leaves the listener readable and would only repeat.
    private func acceptConnections() {
        while !finished {
            let connection = accept(listener, nil, nil)
            if connection == -1 {
                if errno == EINTR || errno == ECONNABORTED { continue }
                if errno != EAGAIN && errno != EWOULDBLOCK { finish() }
                return
            }
            _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
            guard Spawn.socketPeerPID(connection) == childPID else {
                close(connection)
                continue
            }
            let sent = send(to: connection)
            close(connection)
            finish(sent: sent)
        }
    }

    /// Whether the whole message, with the ends, went out.
    private func send(to connection: Int32) -> Bool {
        // A blocking send, bounded by a timeout, so a helper that stops
        // reading cannot hold the queue.
        _ = fcntl(connection, F_SETFL,
                  fcntl(connection, F_GETFL) & ~O_NONBLOCK)
        var noPipe: Int32 = 1
        _ = setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &noPipe,
                       socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        _ = setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &timeout,
                       socklen_t(MemoryLayout<timeval>.size))

        // All but the last byte first. A failure here sends no ends, and
        // the helper refuses a message without them.
        guard var last = message.last else { return false }
        let body = message.count - 1
        let wrote = message.withUnsafeBytes { bytes in
            var sent = 0
            while sent < body, let base = bytes.baseAddress {
                let count = write(connection, base + sent, body - sent)
                if count == -1 {
                    if errno == EINTR { continue }
                    return false
                }
                sent += count
            }
            return true
        }
        guard wrote else { return false }

        // A cmsghdr, then the descriptors. Darwin aligns both to 4 bytes,
        // so the data starts right after the header.
        let header = MemoryLayout<cmsghdr>.size
        let length = header + MemoryLayout<Int32>.size * pipeEnds.count
        var control = [UInt8](repeating: 0, count: length)
        control.withUnsafeMutableBytes { raw in
            raw.storeBytes(
                of: cmsghdr(cmsg_len: socklen_t(length),
                            cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS),
                as: cmsghdr.self)
            for (index, fd) in pipeEnds.enumerated() {
                raw.storeBytes(
                    of: fd,
                    toByteOffset: header + MemoryLayout<Int32>.size * index,
                    as: Int32.self)
            }
        }

        // Then the last byte, with the ends.
        onStage?(.sending)
        return withUnsafeMutableBytes(of: &last) { byte in
            control.withUnsafeMutableBytes { control in
                var vector = iovec(iov_base: byte.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var header = msghdr(
                        msg_name: nil, msg_namelen: 0,
                        msg_iov: vector, msg_iovlen: 1,
                        msg_control: control.baseAddress,
                        msg_controllen: socklen_t(control.count),
                        msg_flags: 0)
                    var sent: Int
                    repeat {
                        sent = sendmsg(connection, &header, 0)
                    } while sent == -1 && errno == EINTR
                    return sent != -1
                }
            }
        }
    }
}
