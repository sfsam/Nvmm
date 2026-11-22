//
//  Nvmm
//  NeovimBundle.swift
//
//  Locates the nvim executable and runtime bundled inside the app. The build
//  copies the prebuilt distribution (from Scripts/download_nvim.sh) into the
//  bundle following Neovim's own bin/lib/share layout, mapped onto the app
//  bundle so nvim resolves its libraries (@executable_path/../lib) and runtime
//  (../share/nvim/runtime) unmodified:
//
//    Contents/MacOS/nvim          the executable (an auxiliary executable)
//    Contents/MacOS/nvmm-handoff  the helper a login shell execs to start it
//    Contents/lib/*.dylib         relocated libraries
//    Contents/share/nvim/runtime  the Neovim runtime files
//
//  The bundled copy is the default. Settings can name another Neovim instead;
//  `executablePath` picks the one a launch uses. A window the app opens
//  starts it through the login shell and nvmm-handoff.
//

import Darwin
import Foundation

/// Why no Neovim executable could be chosen for a launch.
nonisolated enum NeovimLaunchError: Error, Equatable {
    case invalidCustomPath(String)
    case bundledExecutableMissing
    case handoffHelperMissing

    var title: String {
        switch self {
        case .invalidCustomPath:
            String(localized: "Could Not Start Neovim")
        case .bundledExecutableMissing, .handoffHelperMissing:
            String(localized: "Nvmm Is Incomplete or Damaged")
        }
    }

    var message: String {
        switch self {
        case .invalidCustomPath(let path) where path.isEmpty:
            String(localized:
                "Choose a Neovim executable in Settings, or select Bundled.")
        case .invalidCustomPath(let path):
            String(localized:
                "The Neovim chosen in Settings is not an executable file: “\(path)”.")
        case .bundledExecutableMissing:
            String(localized:
                "The bundled Neovim executable is missing. Reinstall Nvmm.")
        case .handoffHelperMissing:
            String(localized:
                "The helper that starts Neovim is missing. Reinstall Nvmm.")
        }
    }
}

/// How a window starts nvim.
nonisolated enum NeovimLaunch: Sendable, Equatable {
    /// nvim runs directly, with `argv[0]` as its path.
    case direct(argv: [String])
    /// `shell` runs as a login shell and execs the helper at `helperPath`,
    /// which becomes nvim with `nvimArgv`; see `loginShellCommand`.
    case loginShell(shell: String, helperPath: String, nvimArgv: [String])
}

enum NeovimBundle {
    /// The bundled nvim executable, or nil if it is not present.
    static var executableURL: URL? {
        guard let url = Bundle.main.url(forAuxiliaryExecutable: "nvim") else {
            return nil
        }
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// The built-in help tag index beside the bundled Neovim runtime.
    static var helpTagsURL: URL {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/share/nvim/runtime/doc/tags")
    }

    /// Whether `path` is an absolute path to an executable regular file.
    /// Nothing is expanded: no `~`, variable, or command name. Symlinks are
    /// followed.
    nonisolated static func isExecutablePath(_ path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var isDirectory: ObjCBool = false
        let manager = FileManager.default
        return manager.fileExists(atPath: path, isDirectory: &isDirectory)
            && !isDirectory.boolValue
            && manager.isExecutableFile(atPath: path)
    }

    /// The nvim a launch runs: the custom one when Settings chooses it,
    /// otherwise the bundled one.
    ///
    /// A custom path that is not an executable file is an error, never a
    /// fallback, so a typo cannot quietly start a different Neovim.
    nonisolated static func executablePath(
        useCustom: Bool, customPath: String, bundledPath: String?,
        isExecutableFile: (String) -> Bool = isExecutablePath
    ) throws(NeovimLaunchError) -> String {
        if useCustom {
            guard isExecutableFile(customPath) else {
                throw .invalidCustomPath(customPath)
            }
            return customPath
        }
        guard let bundledPath else { throw .bundledExecutableMissing }
        return bundledPath
    }

    /// How to launch nvim with `arguments` (for example `["--embed"]`).
    ///
    /// `environment` is a control request's environment, or nil for a window
    /// the app opens on its own. Any request environment — even an empty one
    /// — spawns nvim directly: a login profile would change the exact
    /// environment the request forwarded.
    ///
    /// With nil, nvim is started from the user's login shell, inheriting the
    /// app environment and sourcing the login profile. Native windows
    /// therefore get the user's configured `PATH`, exports, and tools
    /// regardless of how the app was launched. `TERM` plays no part in the
    /// choice: provenance belongs to the window-opening action. That launch
    /// needs `helperPath`, the handoff helper, or nil if it is missing.
    nonisolated static func launchCommand(
        nvimPath: String, arguments: [String],
        environment: [String: String]? = nil,
        helperPath: String? = handoffHelperPath
    ) throws(NeovimLaunchError) -> NeovimLaunch {
        let argv = [nvimPath] + arguments
        if environment != nil { return .direct(argv: argv) }
        guard let helperPath else { throw .handoffHelperMissing }
        return .loginShell(shell: loginShell(),
                           helperPath: helperPath, nvimArgv: argv)
    }

    /// The helper a login shell execs to become nvim, or nil if it is not
    /// present. It sits beside nvim, not in Contents/bin, which users may
    /// put on `PATH`.
    nonisolated static var handoffHelperPath: String? {
        guard let url = Bundle.main.url(
            forAuxiliaryExecutable: "nvmm-handoff") else { return nil }
        return isExecutablePath(url.path) ? url.path : nil
    }

    /// The argv that runs `shell` as a login shell and has it exec the
    /// handoff helper at `helperPath`, which connects to `socketPath` to
    /// receive nvim's argv and the RPC pipes. Pure so the argv construction
    /// can be tested with an injected shell.
    ///
    /// argv[0] is the shell name prefixed with `-`, the convention that asks a
    /// shell to behave as a login shell and source the login profile. With
    /// `-c`, bash (also macOS's /bin/sh) skips the profile anyway and needs
    /// `-l`. csh and tcsh reject `-l` beside `-c`, so only bash and sh get it.
    ///
    /// The shell never holds the RPC pipes, so nothing the profile prints,
    /// reads, or starts can reach them. `exec` replaces the shell with the
    /// helper, and the helper with nvim, so nvim keeps the shell's pid and
    /// all the state the profile set, as with a shell's own `exec nvim`.
    nonisolated static func loginShellCommand(
        shell: String, helperPath: String, socketPath: String
    ) -> [String] {
        let command = "exec " + spawnShellQuoteArg(helperPath) + " "
            + spawnShellQuoteArg(socketPath)
        let shellName = (shell as NSString).lastPathComponent
        let login = ["bash", "sh"].contains(shellName) ? ["-l"] : []
        return ["-" + shellName] + login + ["-c", command]
    }

    /// The current user's login shell, or `/bin/sh` if it cannot be determined.
    private nonisolated static func loginShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            return String(cString: shell)
        }
        return "/bin/sh"
    }
}
