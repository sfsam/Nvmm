//
//  Nvmm
//  SocketRights.swift
//
//  Passing descriptors over a Unix socket, shared by the app, the nvmm
//  helper, and the nvmm-handoff helper, which is why it needs only Darwin.
//

import Darwin

/// Descriptors passed over a Unix socket as SCM_RIGHTS. Darwin aligns a
/// cmsghdr and its data to 4 bytes, so the data follows the header.
nonisolated enum SocketRights {
    /// Sends one byte with `descriptors` attached, retrying on EINTR.
    /// Returns what `sendmsg` returns.
    static func send(_ byte: UInt8, with descriptors: [Int32],
                     on socket: Int32) -> Int {
        let header = MemoryLayout<cmsghdr>.size
        var control = [UInt8](repeating: 0,
                              count: header + 4 * descriptors.count)
        control.withUnsafeMutableBytes { raw in
            raw.storeBytes(
                of: cmsghdr(cmsg_len: socklen_t(raw.count),
                            cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS),
                as: cmsghdr.self)
            for (index, fd) in descriptors.enumerated() {
                raw.storeBytes(of: fd, toByteOffset: header + 4 * index,
                               as: Int32.self)
            }
        }
        var byte = byte
        return withUnsafeMutableBytes(of: &byte) { byte in
            control.withUnsafeMutableBytes { control in
                var vector = iovec(iov_base: byte.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var message = msghdr(
                        msg_name: nil, msg_namelen: 0,
                        msg_iov: vector, msg_iovlen: 1,
                        msg_control: control.baseAddress,
                        msg_controllen: socklen_t(control.count),
                        msg_flags: 0)
                    var sent: Int
                    repeat {
                        sent = sendmsg(socket, &message, 0)
                    } while sent == -1 && errno == EINTR
                    return sent
                }
            }
        }
    }

    /// Reads once into `buffer`, appending the descriptors that come with
    /// the bytes to `descriptors`, each made close-on-exec, since Darwin has
    /// no flag to receive them that way. `count` is what `recvmsg` returns,
    /// with `errno` set on -1.
    ///
    /// Darwin installs every descriptor a message carries, and leaks the
    /// ones that do not fit the buffer. It refuses a send of more than 254
    /// (1028 bytes), and one read never takes two messages' descriptors, so
    /// this buffer always fits. `truncated` would report a change to that.
    static func receive(
        _ socket: Int32, into buffer: UnsafeMutableRawBufferPointer,
        descriptors: inout [Int32]
    ) -> (count: Int, truncated: Bool) {
        var control = [UInt8](repeating: 0, count: 2048)
        return control.withUnsafeMutableBytes { control in
            var vector = iovec(iov_base: buffer.baseAddress,
                               iov_len: buffer.count)
            return withUnsafeMutablePointer(to: &vector) { vector in
                var message = msghdr(
                    msg_name: nil, msg_namelen: 0,
                    msg_iov: vector, msg_iovlen: 1,
                    msg_control: control.baseAddress,
                    msg_controllen: socklen_t(control.count),
                    msg_flags: 0)
                let count = recvmsg(socket, &message, 0)
                guard count != -1 else { return (count, false) }
                let length = Int(message.msg_controllen)
                let header = MemoryLayout<cmsghdr>.size
                var offset = 0
                while offset + header <= length {
                    let item = control.load(fromByteOffset: offset,
                                            as: cmsghdr.self)
                    let size = Int(item.cmsg_len)
                    guard size >= header else { break }
                    if item.cmsg_level == SOL_SOCKET,
                       item.cmsg_type == SCM_RIGHTS {
                        var at = offset + header
                        while at + 4 <= min(offset + size, length) {
                            let fd = control.load(fromByteOffset: at,
                                                  as: Int32.self)
                            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                            descriptors.append(fd)
                            at += 4
                        }
                    }
                    offset += (size + 3) & ~3
                }
                return (count, message.msg_flags & MSG_CTRUNC != 0)
            }
        }
    }
}
