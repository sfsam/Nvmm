//
//  NvmmTests
//  LoginShellLaunchTests.swift
//
//  Launching nvim through each installed login shell, with a fake HOME
//  whose profile changes state, prints, runs jobs, waits, or exits. Covers
//  what reaches nvim from the profile, what stays off the RPC pipes, how
//  the connection ends, file names, and launches that fail.
//

import XCTest
@testable import Nvmm
import Darwin
import Synchronization

final class LoginShellLaunchTests: XCTestCase {

    /// The syntax a shell's login profile is written in.
    private enum Syntax { case posix, csh, fish }

    private struct Shell {
        let path: String
        /// The login profile, relative to HOME.
        let profile: String
        let syntax: Syntax
        var name: String { (path as NSString).lastPathComponent }

        func export(_ name: String, _ value: String) -> String {
            switch syntax {
            case .posix: "export \(name)='\(value)'"
            case .csh: "setenv \(name) '\(value)'"
            case .fish: "set -gx \(name) '\(value)'"
            }
        }

        func fileLimit(_ limit: Int) -> String {
            syntax == .csh
                ? "limit descriptors \(limit)" : "ulimit -n \(limit)"
        }

        /// Runs `command` as a background job with its own output on
        /// /dev/null, the usual way a profile starts one.
        func background(_ command: String) -> String {
            syntax == .csh
                ? "\(command) >& /dev/null &"
                : "\(command) >/dev/null 2>&1 &"
        }
    }

    /// Every login shell installed here. fish is not part of macOS.
    private static let shells: [Shell] = [
        Shell(path: "/bin/zsh", profile: ".zprofile", syntax: .posix),
        Shell(path: "/bin/bash", profile: ".bash_profile", syntax: .posix),
        Shell(path: "/bin/sh", profile: ".profile", syntax: .posix),
        Shell(path: "/bin/dash", profile: ".profile", syntax: .posix),
        Shell(path: "/bin/ksh", profile: ".profile", syntax: .posix),
        Shell(path: "/bin/csh", profile: ".login", syntax: .csh),
        Shell(path: "/bin/tcsh", profile: ".login", syntax: .csh),
        Shell(path: "/opt/homebrew/bin/fish",
              profile: "config/fish/config.fish", syntax: .fish),
    ].filter { NeovimBundle.isExecutablePath($0.path) }

    private static let nvimOptions = ["--embed", "-n", "-u", "NONE",
                                      "-i", "NONE"]

    // MARK: Fake HOME

    /// A fake HOME holding `shell`'s profile. The profile lines run in
    /// order; a line that runs `/bin/sh -c '...'` is written the same way
    /// in every shell, and the `$HOME` inside it is the fake one.
    private func makeHome(
        _ shell: Shell, profile lines: [String]
    ) throws -> URL {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("nvmm-shell-\(UUID().uuidString)")
        let profile = home.appendingPathComponent(shell.profile)
        try FileManager.default.createDirectory(
            at: profile.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.appendingPathComponent("work"),
            withIntermediateDirectories: true)
        let text = lines.map { $0 + "\n" }.joined()
        try Data(text.utf8).write(to: profile)
        addTeardownBlock {
            Self.killRecordedProcesses(in: home)
            try? FileManager.default.removeItem(at: home)
        }
        return home
    }

    /// The environment a launch with `home` adds to the app's.
    private func environment(home: URL) -> [String] {
        isolatedNvimEnvironment(root: home)
            + ["HOME=\(home.path)", "ZDOTDIR=\(home.path)"]
    }

    /// A profile line that records the pid of a process it starts in
    /// `file` under HOME, then becomes `command`, so teardown can end it.
    private static func recorded(
        _ file: String, _ command: String
    ) -> String {
        "/bin/sh -c 'echo $$ >> \"$HOME/\(file)\"; exec \(command)'"
    }

    /// Ends what `recorded` started.
    private static func killRecordedProcesses(in home: URL) {
        for file in ["jobs", "sleeper"] {
            let url = home.appendingPathComponent(file)
            guard let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            for line in text.split(separator: "\n") {
                if let pid = pid_t(line) { kill(pid, SIGKILL) }
            }
        }
    }

    /// An executable `/bin/sh` script under `home`, run in place of nvim.
    private func standIn(_ name: String, in home: URL,
                         _ body: String) throws -> String {
        let url = home.appendingPathComponent(name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    // MARK: Launching

    /// Where a launch put its handoff socket.
    private final class SocketPath: Sendable {
        let path = Mutex<String?>(nil)
    }

    /// Starts `nvim` the way a window the app opens does: through `shell`,
    /// run as a login shell. This is the one place these tests name the
    /// launch API. `helperPath` replaces the handoff helper the launch
    /// runs; nil runs the one that is built. `socket` records the handoff
    /// socket's path.
    private func launch(
        shell: Shell, nvim: String, arguments: [String], home: URL,
        helperPath: String? = nil, socket: SocketPath? = nil
    ) async throws -> NeovimProcess {
        let shellPath = shell.path
        let helper = try XCTUnwrap(
            helperPath ?? NeovimBundle.handoffHelperPath)
        let process = NeovimProcess()
        try await process.spawnWithHandoff(
            path: shellPath,
            argv: { path in
                socket?.path.withLock { $0 = path }
                return NeovimBundle.loginShellCommand(
                    shell: shellPath, helperPath: helper, socketPath: path)
            },
            nvimArgv: [nvim] + arguments, env: environment(home: home),
            workingDirectory: home.path)
        addTeardownBlock {
            await process.disconnect()
            _ = await process.terminateChild(gracePeriod: .milliseconds(200))
        }
        return process
    }

    /// Starts `nvim` with `exec` straight from `shell`'s login profile, the
    /// RPC pipes on its stdin and stdout. Whatever state the profile leaves
    /// reaches nvim through exec alone, so this is the state a launch must
    /// match.
    private func launchByDirectExec(
        shell: Shell, nvim: String, arguments: [String], home: URL
    ) async throws -> NeovimProcess {
        var command = "exec " + spawnShellQuoteArg(nvim)
        for argument in arguments {
            command += " " + spawnShellQuoteArg(argument)
        }
        // bash, also macOS's /bin/sh, skips the profile under -c without -l.
        let login = ["bash", "sh"].contains(shell.name) ? ["-l"] : []
        let process = NeovimProcess()
        try await process.spawn(
            path: shell.path,
            argv: ["-" + shell.name] + login + ["-c", command],
            env: environment(home: home), workingDirectory: home.path)
        addTeardownBlock {
            await process.disconnect()
            _ = await process.terminateChild(gracePeriod: .milliseconds(200))
        }
        return process
    }

    // MARK: Asking nvim

    /// Sends a request, giving up after 5 seconds: a corrupted stream or a
    /// nvim that never started would never answer.
    private func ask(
        _ process: NeovimProcess, _ method: String, _ arguments: [MPValue]
    ) async -> MPValue? {
        let watchdog = Task {
            try await Task.sleep(for: .seconds(5))
            await process.disconnect()
        }
        defer { watchdog.cancel() }
        guard let reply = try? await process.request(method, arguments),
              !reply.isError else { return nil }
        return reply.result
    }

    private func eval(
        _ process: NeovimProcess, _ expr: String
    ) async -> MPValue? {
        await ask(process, "nvim_eval", [.string(expr)])
    }

    /// What nvim reports about the state it started with.
    private struct Report {
        var environment: [String: String]
        var directory: String
        var pid: Int
        /// The umask and the open file limit, one per line.
        var limits: String
    }

    private func report(_ process: NeovimProcess) async -> Report? {
        let expr = "json_encode({'env': environ(), 'cwd': getcwd(), "
            + "'pid': getpid(), 'limits': "
            + "system(['/bin/sh', '-c', 'umask; ulimit -n'])})"
        guard let json = await eval(process, expr)?.stringValue,
              let object = try? JSONSerialization.jsonObject(
                  with: Data(json.utf8)) as? [String: Any],
              let environment = object["env"] as? [String: String],
              let directory = object["cwd"] as? String,
              let pid = object["pid"] as? Int,
              let limits = object["limits"] as? String
        else { return nil }
        return Report(environment: environment, directory: directory,
                      pid: pid, limits: limits)
    }

    /// Pipe ends open on two fds above 2 in nvim, as `first=copy` pairs
    /// separated by spaces. An embedded nvim moves the RPC pipes from its
    /// stdin and stdout to close-on-exec fds above 2, each open once, and
    /// points 0 and 1 at stderr. A copy a shell left behind is a second fd
    /// for the RPC output. Two fds for one pipe end report the same inode,
    /// which Lua holds as a double, so it is formatted in full.
    private func strayRPCDescriptors(
        _ process: NeovimProcess
    ) async -> String? {
        let code = """
            local uv = vim.uv
            local first, stray = {}, {}
            for fd = 3, 1023 do
              local stat = uv.fs_fstat(fd)
              if stat and stat.type == 'fifo' then
                local key = stat.dev .. ':' .. string.format('%.0f', stat.ino)
                if first[key] then
                  stray[#stray + 1] = first[key] .. '=' .. fd
                else
                  first[key] = fd
                end
              end
            end
            return table.concat(stray, ' ')
            """
        return await ask(process, "nvim_exec_lua",
                         [.string(code), .array([])])?.stringValue
    }

    // MARK: Waiting

    /// How the connection ended, or nil if it is still open after `timeout`.
    private func transportEnd(
        _ process: NeovimProcess, timeout: Duration = .seconds(2)
    ) async -> RPCTransportError? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if let end = await process.transportTermination() { return end }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// The child's exit, or nil if it is still running after `timeout`.
    private func childExit(
        _ process: NeovimProcess, timeout: Duration = .seconds(5)
    ) async -> Spawn.Termination? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if let exit = await process.recordedChildTermination() {
                return exit
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// Whether `url` comes to exist, or with `exists` false, to be gone,
    /// within `timeout`.
    private func waitForFile(_ url: URL, exists: Bool = true,
                             timeout: Duration = .seconds(5)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if FileManager.default.fileExists(atPath: url.path) == exists {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    // MARK: 1. State carries through

    /// nvim starts with the state the profile leaves: its environment,
    /// working directory, umask, and open file limit, and the shell's pid.
    /// All of it must match a direct `exec nvim` from the same profile,
    /// including `$_`, which some shells set to the path they exec and
    /// ksh to `*pid*` and that path.
    func testProfileStateReachesNvim() async throws {
        let nvim = try await bundledNvim().path
        var inherited = rlimit()
        getrlimit(RLIMIT_NOFILE, &inherited)
        let limit = 249
        XCTAssertNotEqual(inherited.rlim_cur, rlim_t(limit))

        for shell in Self.shells {
            let lines = [
                shell.export("NVMM_PROFILE", shell.name),
                "cd \"$HOME/work\"",
                "umask 027",
                shell.fileLimit(limit),
                "/bin/sh -c 'echo $PPID > \"$HOME/shell-pid\"'",
            ]
            let referenceHome = try makeHome(shell, profile: lines)
            let reference = try await launchByDirectExec(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: referenceHome)
            guard let expected = await report(reference) else {
                XCTFail("\(shell.name): direct exec did not report")
                continue
            }
            // The profile ran, so the comparison below means something.
            XCTAssertEqual(expected.environment["NVMM_PROFILE"],
                           shell.name, shell.name)
            XCTAssertEqual(expected.limits, "0027\n\(limit)\n", shell.name)

            let home = try makeHome(shell, profile: lines)
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)
            guard let actual = await report(process) else {
                XCTFail("\(shell.name): launch did not report")
                continue
            }

            let shellPID = try? String(
                contentsOf: home.appendingPathComponent("shell-pid"),
                encoding: .utf8)
            XCTAssertEqual(shellPID, "\(actual.pid)\n",
                           "\(shell.name): nvim is not the shell's process")
            XCTAssertEqual(actual.limits, expected.limits, shell.name)
            XCTAssertEqual(
                actual.directory,
                expected.directory.replacingOccurrences(
                    of: referenceHome.path, with: home.path),
                shell.name)
            let normalized = { (report: Report, home: URL) in
                report.environment.mapValues {
                    $0.replacingOccurrences(of: home.path, with: "<home>")
                        .replacingOccurrences(of: "\(report.pid)",
                                              with: "<pid>")
                }
            }
            let want = normalized(expected, referenceHome)
            let got = normalized(actual, home)
            for key in Set(want.keys).union(got.keys).sorted()
            where want[key] != got[key] {
                XCTFail("\(shell.name): $\(key) is "
                        + "\(got[key].map { "“\($0)”" } ?? "unset"), "
                        + "direct exec gives "
                        + "\(want[key].map { "“\($0)”" } ?? "unset")")
            }
        }
    }

    // MARK: 2. Isolation

    /// What the profile prints stays off the RPC stream: "✓" holds 0x9C,
    /// a MessagePack array header that would swallow nvim's reply. The
    /// profile reads /dev/null, not the RPC input. And nvim holds each RPC
    /// pipe once: a copy a shell leaves on another fd keeps the pipe open
    /// after nvim closes it.
    func testProfileIsIsolatedFromTheRPCPipes() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [
                "echo ✓",
                "/bin/sh -c '[ /dev/fd/0 -ef /dev/null ] "
                    + "&& : > \"$HOME/stdin-null\"'",
                shell.export("NVMM_PROFILE", shell.name),
            ])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)

            let answer = await eval(process, "$NVMM_PROFILE")
            XCTAssertEqual(answer, .string(shell.name),
                           "\(shell.name): profile output reached RPC")
            XCTAssertTrue(
                FileManager.default.fileExists(
                    atPath: home.appendingPathComponent("stdin-null").path),
                "\(shell.name): profile stdin is not /dev/null")
            guard answer != nil else { continue }
            let stray = await strayRPCDescriptors(process)
            XCTAssertEqual(stray, "", "\(shell.name): RPC pipe copies "
                           + "on fds \(stray ?? "?")")
        }
    }

    /// A profile that closes 0, 1, and 2 leaves nvim's stderr closed, as
    /// a shell's own `exec nvim` would. The helper then receives a pipe
    /// end on fd 2, which must not stay there as nvim's stderr.
    func testClosedStderrStaysClosed() async throws {
        for shell in Self.shells where shell.syntax == .posix {
            let home = try makeHome(shell, profile: ["exec 0<&- 1>&- 2>&-"])
            let result = home.appendingPathComponent("stderr")
            let nvim = try standIn("nvim", in: home, """
                if [ -e /dev/fd/2 ]; then s=open; else s=closed; fi
                echo "$s" > '\(result.path).new'
                mv '\(result.path).new' '\(result.path)'
                """)
            _ = try await launch(
                shell: shell, nvim: nvim, arguments: [], home: home)
            guard await waitForFile(result) else {
                XCTFail("\(shell.name): nvim did not start")
                continue
            }
            XCTAssertEqual(try String(contentsOf: result, encoding: .utf8),
                           "closed\n", "\(shell.name): stderr")
        }
    }

    // MARK: 3. EOF

    /// A job the profile starts keeps running after nvim takes over. Once
    /// nvim exits, or closes its stdin and stdout with :detach and keeps
    /// running, the connection must end at once, not when the job exits.
    func testConnectionEndsAtOnceWithAProfileJob() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            for detach in [false, true] {
                let label = "\(shell.name) \(detach ? ":detach" : ":qa!")"
                let home = try makeHome(shell, profile: [
                    shell.background(Self.recorded("jobs", "sleep 30")),
                ])
                let process = try await launch(
                    shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                    home: home)
                guard await eval(process, "1") != nil else {
                    XCTFail("\(label): nvim did not answer")
                    continue
                }
                try await attachLinegridUI(process)

                // Neither command is answered once the connection ends,
                // and a connection that stays open never answers it.
                let start = ContinuousClock.now
                Task {
                    _ = try? await process.request(
                        "nvim_command", [.string(detach ? "detach" : "qa!")])
                }
                let end = await transportEnd(process)
                XCTAssertEqual(end, .connectionClosed,
                               "\(label): connection still open after "
                               + "\(ContinuousClock.now - start)")
            }
        }
    }

    // MARK: 4. File names

    /// File names reach nvim exactly, whatever the shell makes of quotes,
    /// backslashes, `!`, spaces, and non-ASCII text.
    func testFileNamesReachNvimExactly() async throws {
        let nvim = try await bundledNvim().path
        let names = ["it's", "back\\slash", "trailing\\", "bang!",
                     "two words", "naïve ✓.txt"]
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [])
            let process = try await launch(
                shell: shell, nvim: nvim,
                arguments: Self.nvimOptions + ["--"] + names, home: home)
            let argv = await eval(process, "argv()")
            XCTAssertEqual(argv, .array(names.map { .string($0) }),
                           shell.name)
        }
    }

    // MARK: 5. Failures

    /// A profile that ends the shell ends the launch with its status. In
    /// csh, tcsh, and fish, `exit` in the login profile ends only the
    /// profile, and the shell goes on to its command, so there the profile
    /// replaces the shell with one that exits.
    func testProfileExitEndsTheLaunch() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let exit = shell.syntax == .posix
                ? "exit 3" : "exec /bin/sh -c 'exit 3'"
            let home = try makeHome(shell, profile: [exit])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)
            let status = await childExit(process)
            XCTAssertEqual(status, .exited(status: 3), shell.name)
            let end = await transportEnd(process)
            XCTAssertEqual(end, .connectionClosed, shell.name)
        }
    }

    /// A profile that ends the shell before nvim starts is reported with
    /// the shell's status and what it wrote to standard error.
    func testProfileExitIsReported() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let exit = shell.syntax == .posix
                ? "exit 3" : "exec /bin/sh -c 'exit 3'"
            let home = try makeHome(shell, profile: [
                "/bin/sh -c 'echo profile broke >&2'", exit,
            ])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)
            _ = await childExit(process)
            let failure = await process.launchFailure()
            XCTAssertEqual(failure?.path, shell.path, shell.name)
            XCTAssertEqual(failure?.termination, .exited(status: 3),
                           shell.name)
            XCTAssertEqual(failure?.standardError, "profile broke",
                           shell.name)
        }
    }

    /// The attach deadline starts once nvim does, so a slow profile does
    /// not use it up. The handoff is the same in every shell.
    func testSlowProfileLeavesTheAttachItsTime() async throws {
        let nvim = try await bundledNvim().path
        let shell = try XCTUnwrap(Self.shells.first)
        let home = try makeHome(shell, profile: ["sleep 2"])
        let process = try await launch(
            shell: shell, nvim: nvim, arguments: Self.nvimOptions,
            home: home)
        let result = await process.uiAttach(
            width: 80, height: 24, options: UIOptions(),
            timeout: .seconds(1))
        XCTAssertEqual(result.status, .success, result.message)
    }

    /// Before nvim starts, nothing can be unsaved and nothing awaits
    /// input, and both are answered at once rather than timing out. Once
    /// nvim runs, it is asked.
    func testNothingIsUnsavedBeforeNvimStarts() async throws {
        let nvim = try await bundledNvim().path
        let shell = try XCTUnwrap(Self.shells.first)
        let home = try makeHome(shell, profile: [
            "/bin/sh -c 'while [ ! -e \"$HOME/go\" ]; "
                + "do sleep 0.02; done'",
        ])
        let process = try await launch(
            shell: shell, nvim: nvim, arguments: Self.nvimOptions,
            home: home)
        XCTAssertTrue(process.neovimNotStarted)

        let clock = ContinuousClock()
        let start = clock.now
        let unsaved = await process.hasUnsavedBuffers()
        let blocked = await process.isBlockedAwaitingInput()
        XCTAssertFalse(unsaved, "unsaved before nvim started")
        XCTAssertFalse(blocked, "blocked before nvim started")
        XCTAssertLessThan(clock.now - start, .milliseconds(100))

        try Data().write(to: home.appendingPathComponent("go"))
        _ = await ask(process, "nvim_command",
                      [.string("call setline(1, 'changed')")])
        XCTAssertFalse(process.neovimNotStarted)
        let changed = await process.hasUnsavedBuffers()
        XCTAssertTrue(changed, "nvim not asked once it started")
    }

    /// A launch that ends before nvim starts ends the login shell too, so
    /// a profile that hangs does not outlive its window. The shell was
    /// ended, so that is not reported as a launch failure.
    func testDisconnectDuringTheProfileEndsTheShell() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [
                Self.recorded("sleeper", "sleep 30"),
            ])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)
            guard await waitForFile(
                home.appendingPathComponent("sleeper")) else {
                XCTFail("\(shell.name): profile did not start")
                continue
            }

            await process.disconnect()
            let exit = await childExit(process, timeout: .seconds(3))
            XCTAssertNotNil(exit, "\(shell.name): shell still running")
            let failure = await process.launchFailure()
            XCTAssertNil(failure, shell.name)
        }
    }

    /// An attach waiting on a launch that ends before nvim starts returns
    /// only once the shell has ended, so a window that closes then cannot
    /// let the app quit before the shell is gone. This shell ignores
    /// SIGTERM, so it ends only by the SIGKILL that follows. The ended
    /// launch still has no Neovim to ask about unsaved buffers.
    func testCancelledLaunchEndsTheShellBeforeTheAttachReturns() async throws {
        let nvim = try await bundledNvim().path
        let shell = try XCTUnwrap(Self.shells.first)
        let home = try makeHome(shell, profile: [
            "trap '' TERM", Self.recorded("sleeper", "sleep 30"),
        ])
        let process = try await launch(
            shell: shell, nvim: nvim, arguments: Self.nvimOptions,
            home: home)
        let attach = Task {
            await process.uiAttach(width: 80, height: 24,
                                   options: UIOptions())
        }
        guard await waitForFile(
            home.appendingPathComponent("sleeper")) else {
            return XCTFail("profile did not start")
        }

        await process.disconnect()
        let result = await attach.value
        XCTAssertNotEqual(result.status, .success)
        let exit = await process.recordedChildTermination()
        XCTAssertEqual(exit, .signaled(signal: SIGKILL),
                       "attach returned before the shell ended")

        XCTAssertTrue(process.neovimNotStarted)
        let unsaved = await process.hasUnsavedBuffers()
        let blocked = await process.isBlockedAwaitingInput()
        XCTAssertFalse(unsaved, "unsaved after the launch ended")
        XCTAssertFalse(blocked, "blocked after the launch ended")
    }

    /// A launch whose handoff helper is missing fails at once, with no nvim.
    func testMissingHelperEndsTheLaunch() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home,
                helperPath: home.appendingPathComponent("missing").path)
            let exit = await childExit(process)
            XCTAssertNotNil(exit, shell.name)
            XCTAssertNotEqual(exit, .exited(status: 0), shell.name)
            let end = await transportEnd(process)
            XCTAssertEqual(end, .connectionClosed, shell.name)
        }
    }

    /// A window closed while the profile runs never starts nvim. The
    /// shell is ended then, and one that gets to its command anyway finds
    /// the socket gone, so the helper starts nothing.
    func testDisconnectDuringTheProfileStartsNoNvim() async throws {
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [
                "/bin/sh -c 'while [ ! -e \"$HOME/go\" ]; "
                    + "do sleep 0.02; done'",
            ])
            let started = home.appendingPathComponent("started")
            let nvim = try standIn("nvim", in: home,
                                   ": > '\(started.path)'")
            let socket = SocketPath()
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: [], home: home,
                socket: socket)

            await process.disconnect()
            // The disconnect removes the socket later, on the handoff's
            // queue. Once it is gone, the helper cannot connect.
            let path = try XCTUnwrap(socket.path.withLock { $0 })
            let gone = await waitForFile(URL(fileURLWithPath: path),
                                         exists: false)
            XCTAssertTrue(gone, "\(shell.name): socket still there")
            try Data().write(to: home.appendingPathComponent("go"))
            let exit = await childExit(process)
            XCTAssertNotNil(exit, "\(shell.name): launch did not end")
            XCTAssertFalse(
                FileManager.default.fileExists(atPath: started.path),
                "\(shell.name): nvim started after the window closed")
        }
    }

    /// Terminating the launch while the profile waits on a command ends the
    /// connection at once, though that command keeps running.
    func testTerminateDuringTheProfileEndsTheConnection() async throws {
        let nvim = try await bundledNvim().path
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [
                Self.recorded("sleeper", "sleep 30"),
            ])
            let process = try await launch(
                shell: shell, nvim: nvim, arguments: Self.nvimOptions,
                home: home)
            guard await waitForFile(
                home.appendingPathComponent("sleeper")) else {
                XCTFail("\(shell.name): profile did not start")
                continue
            }

            let exit = await process.terminateChild(gracePeriod: .seconds(1))
            XCTAssertNotNil(exit, shell.name)
            let end = await transportEnd(process)
            XCTAssertEqual(end, .connectionClosed,
                           "\(shell.name): connection still open")
        }
    }

    /// Only the launched child receives nvim's argv and the RPC pipes. A
    /// connection to the handoff socket from any other process gets
    /// nothing, and the launch goes on. Here the shell's own child connects
    /// first, before the shell runs its command. The socket path is the
    /// last word of that command.
    func testOnlyTheChildReceivesTheHandoff() async throws {
        let nvim = try await bundledNvim().path
        let posix = Shell(path: "", profile: ".profile", syntax: .posix)
        let home = try makeHome(posix, profile: [])
        let shell = Shell(
            path: try standIn("nvmm-test-shell", in: home, """
                eval "set -- ${2#exec }"
                eval "socket=\\${$#}"
                /usr/bin/nc -U "$socket" </dev/null >"$HOME/impostor" 2>&1
                echo $? >"$HOME/impostor-status"
                exec "$@"
                """),
            profile: ".profile", syntax: .posix)
        let process = try await launch(
            shell: shell, nvim: nvim, arguments: Self.nvimOptions,
            home: home)

        let answer = await eval(process, "1")
        XCTAssertEqual(answer, .int(MPInteger(1)), "launch did not go on")
        let status = try? String(
            contentsOf: home.appendingPathComponent("impostor-status"),
            encoding: .utf8)
        XCTAssertEqual(status, "0\n", "impostor did not connect")
        let received = try? Data(
            contentsOf: home.appendingPathComponent("impostor"))
        XCTAssertEqual(received, Data(), "impostor received data")
    }

    /// A nvim that cannot be executed ends the launch with a failure.
    func testNvimExecFailureEndsTheLaunch() async throws {
        for shell in Self.shells {
            let home = try makeHome(shell, profile: [])
            let process = try await launch(
                shell: shell,
                nvim: home.appendingPathComponent("no-nvim").path,
                arguments: Self.nvimOptions, home: home)
            let exit = await childExit(process)
            XCTAssertNotNil(exit, shell.name)
            XCTAssertNotEqual(exit, .exited(status: 0), shell.name)
            let failure = await process.launchFailure()
            XCTAssertNil(failure, shell.name)
            let end = await transportEnd(process)
            XCTAssertEqual(end, .connectionClosed, shell.name)
        }
    }
}
