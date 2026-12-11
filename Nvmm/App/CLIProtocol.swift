//
//  Nvmm
//  CLIProtocol.swift
//
//  The vocabulary the app and the nvmm helper share: the control request and
//  response values, the protocol's limits, where its socket lives, and the
//  pure parser for the helper's command line.
//
//  This file is compiled into both targets. Each end could declare its own
//  copy, but then the request the helper builds and the request the app
//  decodes would be two definitions free to drift, and a drift would surface
//  only as a rejected request in the field.
//
//  The protocol is deliberately unrelated to Neovim's MessagePack-RPC: a
//  different peer, lifecycle, and trust boundary. JSON keeps the helper
//  independent of the app's RPC implementation.
//

import Darwin
import Foundation

nonisolated enum CLIProtocol {
    // v2 added the required request environment; v3, standard input.
    static let version = 3
    // Large enough for a request that carries a complete environment, with
    // room for the growth JSON string escapes add.
    static let maximumRequestBytes = 8 << 20
    static let maximumResponseBytes = 4 << 10

#if DEBUG
    static let channel = "debug"
#else
    static let channel = "stable"
#endif

    /// The directory holding the control socket: a private subdirectory of
    /// the per-user temporary directory, which the system already creates
    /// owned by the user with no group or other access.
    ///
    /// `/tmp` is the fallback rather than the default because it is
    /// world-writable: another user can pre-create the subdirectory there and
    /// deny the app its endpoint. `prepareDirectory` refuses to use a
    /// directory it does not own either way, so that is a denial rather than
    /// an exposure — but the per-user directory does not allow even that.
    ///
    /// The name is not the app's bundle identifier: macOS creates a directory
    /// of that name in the same place, owned by the system at mode `0755`,
    /// which the ownership and permission checks rightly refuse to adopt.
    static func endpointDirectory(uid: uid_t = geteuid()) -> String {
        guard let temporary = userTemporaryDirectory() else {
            return "/tmp/nvmm-control-\(uid)"
        }
        return (temporary as NSString)
            .appendingPathComponent("nvmm-control")
    }

    static func endpointPath(uid: uid_t = geteuid(),
                             channel: String = channel) -> String {
        endpointDirectory(uid: uid) + "/control-\(channel).sock"
    }

    /// The per-user temporary directory, asked of the system directly rather
    /// than read from `TMPDIR`. The app and the helper must agree on this
    /// path, and their environments do not: a shell can export `TMPDIR`,
    /// while an app launched from the Finder inherits none.
    static func userTemporaryDirectory() -> String? {
        let capacity = confstr(_CS_DARWIN_USER_TEMP_DIR, nil, 0)
        guard capacity > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: capacity)
        guard confstr(_CS_DARWIN_USER_TEMP_DIR, &buffer, capacity) == capacity
        else { return nil }
        return buffer.withUnsafeBufferPointer {
            String(validatingCString: $0.baseAddress!)
        }
    }

    static let unixPathCapacity =
        MemoryLayout.size(ofValue: sockaddr_un().sun_path)
}

nonisolated enum CLIEndpoint {
    static func prepareDirectory(
        _ path: String = CLIProtocol.endpointDirectory()
    ) throws {
        var info = stat()
        if lstat(path, &info) != 0 {
            guard errno == ENOENT, mkdir(path, S_IRWXU) == 0 else {
                throw CLIError.system(errno)
            }
            guard lstat(path, &info) == 0 else {
                throw CLIError.system(errno)
            }
        }
        let permissions = info.st_mode & (S_IRWXU | S_IRWXG | S_IRWXO)
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), permissions == S_IRWXU else {
            throw CLIError("The control socket directory has unsafe "
                           + "ownership or permissions.")
        }
    }

    static func connect(
        to path: String = CLIProtocol.endpointPath()
    ) -> (fd: Int32, error: Int32) {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor != -1 else { return (-1, errno) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        var noPipe: Int32 = 1
        _ = setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noPipe,
                       socklen_t(MemoryLayout<Int32>.size))
        do {
            let result = try withAddress(path) {
                Darwin.connect(descriptor, $0,
                               socklen_t(MemoryLayout<sockaddr_un>.size))
            }
            guard result == 0 else { throw CLIError.system(errno) }
            return (descriptor, 0)
        } catch {
            close(descriptor)
            return (-1, (error as? CLIError)?.code ?? EINVAL)
        }
    }

    static func withAddress<T>(
        _ path: String, _ body: (UnsafePointer<sockaddr>) -> T
    ) throws -> T {
        let bytes = Array(path.utf8)
        guard bytes.count < CLIProtocol.unixPathCapacity else {
            throw CLIError.system(ENAMETOOLONG)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(bytes.count + 1)
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: bytes)
        }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1, body)
        }
    }
}

/// The helper's end of one control connection: it writes the request and
/// reads the replies.
///
/// The app may answer and close before the request has been written or read.
/// It does that when it refuses a connection it will not serve, such as one
/// over the pending-connection cap. What it wrote before closing stays
/// readable, so a closed peer is not treated as a failure until the reply has
/// been looked for.
nonisolated struct CLIClient {
    let descriptor: Int32

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    /// Writes the request. `standardInput`, when given, rides on its last
    /// byte, so only a whole request carries it.
    func send(_ request: CLIRequest, standardInput: Int32? = nil) throws {
        let data = try request.encodedLine(
            maximumBytes: CLIProtocol.maximumRequestBytes)
        // The app has closed its end; its reply, if it sent one, is still
        // waiting to be read. Darwin reports the closed peer as any of these,
        // depending on how far its close had got.
        func peerClosed() -> Bool {
            errno == EPIPE || errno == ECONNRESET || errno == ENOTCONN
        }
        let body = standardInput == nil ? data.count : data.count - 1
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < body {
                let count = Darwin.write(descriptor,
                                         bytes.baseAddress! + offset,
                                         body - offset)
                if count == -1 {
                    if errno == EINTR { continue }
                    if peerClosed() { return }
                    throw CLIError(String(cString: strerror(errno)))
                }
                offset += count
            }
            guard let standardInput else { return }
            guard SocketRights.send(bytes[body], with: [standardInput],
                                    on: descriptor) != -1
                    || peerClosed() else {
                throw CLIError(String(cString: strerror(errno)))
            }
        }
    }

    func readResponse(waitForever: Bool) throws -> CLIResponse {
        var timeout = waitForever
            ? timeval(tv_sec: 0, tv_usec: 0)
            : timeval(tv_sec: 10, tv_usec: 0)
        // Darwin refuses the option once the peer has disconnected. A
        // disconnected socket cannot block, so the read goes ahead untimed.
        guard setsockopt(
            descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout,
            socklen_t(MemoryLayout<timeval>.size)
        ) == 0 || errno == EINVAL || errno == ENOTCONN else {
            throw CLIError(String(cString: strerror(errno)))
        }

        var data = Data()
        while data.count <= CLIProtocol.maximumResponseBytes {
            var byte: UInt8 = 0
            let count = Darwin.read(descriptor, &byte, 1)
            if count == 0 {
                throw CLIError("Nvmm closed the control connection.")
            }
            if count == -1 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    throw CLIError("Timed out waiting for Nvmm.")
                }
                throw CLIError(String(cString: strerror(errno)))
            }
            if byte == 0x0a {
                let response = try JSONDecoder().decode(CLIResponse.self,
                                                        from: data)
                guard response.version == CLIProtocol.version else {
                    throw CLIError(
                        "Nvmm uses an incompatible control protocol.")
                }
                return response
            }
            data.append(byte)
        }
        throw CLIError("Nvmm sent an oversized response.")
    }
}

/// A failure to report to a person: a sentence, and the `errno` it came from
/// when there was one.
///
/// The endpoint, the listener, and the helper's own I/O all fail this way —
/// their callers print the message or map the code, and none of them branch
/// on which failure it was. `CLIProtocolError` and `CLIArgumentError` stay
/// enumerated because their cases are matched, not just displayed.
nonisolated struct CLIError: Error, Sendable, Equatable {
    let message: String
    let code: Int32?

    init(_ message: String, code: Int32? = nil) {
        self.message = message
        self.code = code
    }

    static func system(_ code: Int32) -> CLIError {
        CLIError(String(cString: strerror(code)), code: code)
    }
}

nonisolated struct CLIRequest: Codable, Sendable, Equatable {
    var version = CLIProtocol.version
    var arguments: [String]
    var files: [String]
    var workingDirectory: String
    var forceNewWindow: Bool
    var wait: Bool
    // The helper's environment, applied to the new window's nvim. A Swift
    // optional so a v1 request still decodes and validation can name the
    // version mismatch; v2 validation requires the field. An empty
    // dictionary is a valid, intentionally empty environment.
    var environment: [String: String]? = nil
    // True when the helper's standard input comes with the request, for
    // Neovim to read as text. Optional for the same reason as `environment`;
    // nil means false.
    var standardInput: Bool? = nil

    func validate() throws {
        guard version == CLIProtocol.version else {
            throw CLIProtocolError.incompatibleVersion
        }
        guard workingDirectory.hasPrefix("/") else {
            throw CLIProtocolError.invalidWorkingDirectory
        }
        try CLIArguments.validateForwarded(arguments)
        guard let environment else {
            throw CLIProtocolError.missingEnvironment
        }
        // A real environ cannot hold these shapes: `environ` splits each
        // entry at the first `=`, and a C string cannot carry NUL.
        for (key, value) in environment {
            guard !key.isEmpty, !key.contains("="),
                  !key.contains("\0"), !value.contains("\0") else {
                throw CLIProtocolError.invalidEnvironment
            }
        }
    }

    /// The request as one newline-terminated JSON line, at most
    /// `maximumBytes` long. An oversized request is rejected whole: the
    /// environment is never quietly removed to make the request fit.
    func encodedLine(maximumBytes: Int) throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(0x0a)
        guard data.count <= maximumBytes else {
            throw CLIProtocolError.oversizedRequest
        }
        return data
    }

    var needsNewWindow: Bool {
        forceNewWindow || wait || !arguments.isEmpty || standardInput == true
    }

    var absoluteFiles: [String] {
        files.map {
            let path = $0.hasPrefix("/")
                ? $0
                : (workingDirectory as NSString).appendingPathComponent($0)
            return (path as NSString).standardizingPath
        }
    }
}

nonisolated struct CLIResponse: Codable, Sendable, Equatable {
    enum Status: String, Codable, Sendable {
        case accepted, closed, error
    }

    var version = CLIProtocol.version
    var status: Status
    var message: String?

    static let accepted = CLIResponse(status: .accepted, message: nil)
    static let closed = CLIResponse(status: .closed, message: nil)

    static func error(_ message: String) -> CLIResponse {
        CLIResponse(status: .error, message: message)
    }
}

nonisolated enum CLIProtocolError: Error, Sendable, Equatable {
    case incompatibleVersion
    case invalidWorkingDirectory
    case invalidForwardedArguments
    case invalidEnvironment
    case missingEnvironment
    case oversizedRequest
    case mismatchedStandardInput

    var message: String {
        switch self {
        case .incompatibleVersion:
            "Incompatible control protocol version."
        case .invalidWorkingDirectory:
            "The working directory must be an absolute path."
        case .invalidForwardedArguments:
            "The request contains an unsupported Neovim argument."
        case .invalidEnvironment:
            "The request environment contains an invalid entry."
        case .missingEnvironment:
            "The request does not contain an environment."
        case .oversizedRequest:
            "The request is too large."
        case .mismatchedStandardInput:
            "The request's standard input did not arrive as declared."
        }
    }
}

nonisolated struct CLIArguments: Sendable, Equatable {
    var arguments: [String] = []
    var files: [String] = []
    var reuseWindow = false
    var wait = false
    var showHelp = false
    var standardInput = false

    var needsNewWindow: Bool {
        !reuseWindow
    }

    static func parse(_ values: [String]) throws -> CLIArguments {
        var result = CLIArguments()
        var index = 0
        var options = true
        while index < values.count {
            let value = values[index]
            if options && value == "--" {
                options = false
            } else if options && value == "-" {
                result.standardInput = true
            } else if options && value.hasPrefix("+") {
                result.arguments.append(value)
            } else if options && value.hasPrefix("--") {
                switch value {
                case "--wait": result.wait = true
                case "--help": result.showHelp = true
                case "--clean": result.arguments.append(value)
                case "--reuse": result.reuseWindow = true
                default: throw CLIArgumentError.unknownOption(value)
                }
            } else if options && value.hasPrefix("-") {
                try parseShort(value, values: values, index: &index,
                               result: &result)
            } else {
                result.files.append(value)
            }
            index += 1
        }
        if result.reuseWindow && (result.wait || result.standardInput
                                  || !result.arguments.isEmpty) {
            throw CLIArgumentError.incompatibleReuse
        }
        return result
    }

    private static func parseShort(
        _ value: String, values: [String], index: inout Int,
        result: inout CLIArguments
    ) throws {
        let characters = Array(value.dropFirst())
        for (offset, option) in characters.enumerated() {
            switch option {
            case "d", "o", "O", "p", "R":
                result.arguments.append("-\(option)")
            case "f": result.wait = true
            case "h": result.showHelp = true
            case "c", "u":
                result.arguments.append("-\(option)")
                let attached = String(characters.dropFirst(offset + 1))
                if !attached.isEmpty {
                    result.arguments.append(attached)
                } else {
                    guard index + 1 < values.count else {
                        throw CLIArgumentError.missingValue("-\(option)")
                    }
                    index += 1
                    result.arguments.append(values[index])
                }
                return
            default:
                throw CLIArgumentError.unknownOption("-\(option)")
            }
        }
    }

    /// A forwarded argument list is valid exactly when parsing it yields
    /// nothing but those same arguments: no file, and no option the helper
    /// was supposed to consume itself. Asking the parser is what keeps the
    /// two from drifting — the set of forwardable options is never written
    /// down a second time.
    static func validateForwarded(_ values: [String]) throws {
        guard let parsed = try? parse(values),
              parsed == CLIArguments(arguments: values) else {
            throw CLIProtocolError.invalidForwardedArguments
        }
    }
}

nonisolated enum CLIArgumentError: Error, Sendable, Equatable {
    case unknownOption(String)
    case missingValue(String)
    case incompatibleReuse
    case unreadableStandardInput
    case terminalStandardInput

    var message: String {
        switch self {
        case .unknownOption(let option): "Unknown option: \(option)"
        case .missingValue(let option):
            "Option \(option) requires an argument."
        case .incompatibleReuse:
            "Option --reuse cannot be combined with this option. See --help."
        case .unreadableStandardInput:
            "Option - needs readable standard input."
        case .terminalStandardInput:
            "Option - reads piped or redirected text, "
                + "but standard input is a terminal."
        }
    }
}
