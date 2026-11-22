//
//  nvmm-handoff
//  main.swift
//
//  The helper a login shell execs to start nvim, bundled beside it at
//  Contents/MacOS/nvmm-handoff. Its one argument is the path of a socket the
//  app listens on. It connects, receives nvim's argv and the two RPC pipe
//  ends, moves the ends onto its stdin and stdout, and execs nvim.
//
//  The shell ran the login profile with /dev/null as stdin and stdout, so
//  only this process ever holds the RPC pipes. exec keeps the shell's pid,
//  environment, working directory, umask, limits, signal state, and open
//  descriptors, the same as a shell's own `exec nvim`.
//
//  Exit status is 2 for a usage error, 1 when the handoff fails, and 126 or
//  127 when nvim cannot be executed, as a shell reports it.
//

import Darwin

private func fail(_ message: String, status: Int32 = 1) -> Never {
    let line = "nvmm-handoff: \(message)\n"
    _ = line.withCString { write(STDERR_FILENO, $0, strlen($0)) }
    exit(status)
}

private func failure(_ code: Int32) -> String {
    String(cString: strerror(code))
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    fail("usage: nvmm-handoff <socket>", status: 2)
}

// Connect to the app's socket.
let connection = socket(AF_UNIX, SOCK_STREAM, 0)
guard connection != -1 else { fail("socket: \(failure(errno))") }
_ = fcntl(connection, F_SETFD, FD_CLOEXEC)
var address = sockaddr_un()
let path = Array(arguments[1].utf8)
guard path.count < MemoryLayout.size(ofValue: address.sun_path) else {
    fail("socket path is too long")
}
address.sun_family = sa_family_t(AF_UNIX)
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
let connected = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(connection, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { fail("connect: \(failure(errno))") }

// Read the message to EOF, keeping the descriptors that come with it. Darwin
// aligns a cmsghdr and its data to 4 bytes, so the data follows the header.
var message: [UInt8] = []
var descriptors: [Int32] = []
var buffer = [UInt8](repeating: 0, count: 16384)
var control = [UInt8](repeating: 0, count: 256)
while true {
    let count = buffer.withUnsafeMutableBytes { bytes in
        control.withUnsafeMutableBytes { control in
            var vector = iovec(iov_base: bytes.baseAddress,
                               iov_len: bytes.count)
            return withUnsafeMutablePointer(to: &vector) { vector in
                var header = msghdr(
                    msg_name: nil, msg_namelen: 0,
                    msg_iov: vector, msg_iovlen: 1,
                    msg_control: control.baseAddress,
                    msg_controllen: socklen_t(control.count),
                    msg_flags: 0)
                let count = recvmsg(connection, &header, 0)
                if count >= 0, header.msg_flags & MSG_CTRUNC != 0 {
                    fail("too many descriptors")
                }
                var offset = 0
                let headerSize = MemoryLayout<cmsghdr>.size
                while count >= 0,
                      offset + headerSize <= Int(header.msg_controllen) {
                    let item = control.load(
                        fromByteOffset: offset, as: cmsghdr.self)
                    let length = Int(item.cmsg_len)
                    guard length >= headerSize else { break }
                    if item.cmsg_level == SOL_SOCKET,
                       item.cmsg_type == SCM_RIGHTS {
                        let end = min(offset + length,
                                      Int(header.msg_controllen))
                        var at = offset + headerSize
                        while at + 4 <= end {
                            descriptors.append(control.load(
                                fromByteOffset: at, as: Int32.self))
                            at += 4
                        }
                    }
                    offset += (length + 3) & ~3
                }
                return count
            }
        }
    }
    if count == 0 { break }
    if count == -1 {
        if errno == EINTR { continue }
        fail("receive: \(failure(errno))")
    }
    message += buffer[0..<count]
}
close(connection)

// The argv is a run of NUL-terminated strings, nvim's path first. The
// descriptors come with its last byte, so a message cut short has none.
guard descriptors.count == 2, message.last == 0 else {
    fail("the app sent no launch")
}
let argv = message.dropLast()
    .split(separator: 0, omittingEmptySubsequences: false)
    .map { String(decoding: $0, as: UTF8.self) }
let nvim = argv[0]

// nvim's stdin and stdout. dup2 clears close-on-exec on the copy. A profile
// that closed 0, 1, and 2 leaves an end on 2, which must not stay as
// nvim's stderr.
guard dup2(descriptors[0], STDIN_FILENO) != -1,
      dup2(descriptors[1], STDOUT_FILENO) != -1 else {
    fail("dup2: \(failure(errno))")
}
for fd in descriptors where fd != STDIN_FILENO && fd != STDOUT_FILENO {
    close(fd)
}

// A shell sets `_` to the path of the command it runs, here this helper's,
// and ksh adds a `*pid*` prefix. A shell's own `exec nvim` would name nvim.
if let value = getenv("_") {
    let current = String(cString: value).utf8
    let helper = arguments[0].utf8
    if current.count >= helper.count,
       current.suffix(helper.count).elementsEqual(helper) {
        let prefix = current.dropLast(helper.count)
        setenv("_", String(decoding: prefix, as: UTF8.self) + nvim, 1)
    }
}

var pointers = argv.map { strdup($0) } + [nil]
execv(nvim, &pointers)
let code = errno
fail("\(nvim): \(failure(code))", status: code == ENOENT ? 127 : 126)
