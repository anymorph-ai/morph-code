import Foundation

/// Official provider CLIs that Morph Code's local macOS bridge can invoke in native mode
/// (`agy` is always native ACP; `claude` and `codex` can switch between Morph's built-in Go
/// harness and their official CLIs).
public enum NativeCLITool: String, CaseIterable, Identifiable, Sendable, Hashable {
    case agy
    case claude
    case codex

    public var id: String { rawValue }
    public var binaryName: String { rawValue }

    public var displayName: String {
        switch self {
        case .agy: return "Antigravity (agy)"
        case .claude: return "Claude Code (claude)"
        case .codex: return "Codex CLI (codex)"
        }
    }

    public var installerURL: String {
        switch self {
        case .agy: return "https://antigravity.google/cli/install.sh"
        case .claude: return "https://claude.ai/install.sh"
        case .codex: return "https://chatgpt.com/codex/install.sh"
        }
    }
}

/// Live installation state for a local native CLI on macOS.
public enum NativeCLIInstallStatus: Equatable, Sendable {
    case checking
    case notInstalled
    case installing
    case installed(path: String)
    case failed(message: String)

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    public var isInstalling: Bool {
        if case .installing = self { return true }
        return false
    }
}

/// Detects and installs official standalone CLIs (`agy`, `claude`, `codex`) into `~/.local/bin`
/// without requiring Node.js or Homebrew, and without overwriting existing user installations.
public enum NativeCLIInstaller {
    /// Standard directories searched for pre-existing CLI binaries, matching `morphcode`'s
    /// `findOfficialCLI` plus any user-supplied shell `PATH`.
    public static func searchDirectories(
        home: URL,
        searchPath: String? = nil,
        includeSystemDirs: Bool = true
    ) -> [String] {
        var dirs: [String] = []
        let appendUnique: (String) -> Void = { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !dirs.contains(trimmed) else { return }
            dirs.append(trimmed)
        }

        if let searchPath {
            for entry in searchPath.split(separator: ":") {
                appendUnique(String(entry))
            }
        }
        appendUnique(home.appendingPathComponent(".local/bin").path)
        if includeSystemDirs {
            appendUnique("/opt/homebrew/bin")
            appendUnique("/usr/local/bin")
        }
        appendUnique(home.appendingPathComponent(".npm-global/bin").path)
        appendUnique(home.appendingPathComponent(".bun/bin").path)
        appendUnique(home.appendingPathComponent(".cargo/bin").path)
        return dirs
    }

    /// Cross-platform home directory default so `MorphCore` compiles cleanly on iOS as well as macOS.
    public static var defaultHomeDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    /// Returns the first executable file matching `tool.binaryName` across standard locations
    /// without spawning any subprocess (safe on fresh Macs without Xcode CLT).
    public static func findInstalledBinary(
        for tool: NativeCLITool,
        home: URL = defaultHomeDirectory,
        searchPath: String? = ProcessInfo.processInfo.environment["PATH"],
        includeSystemDirs: Bool = true,
        fileManager: FileManager = .default
    ) -> String? {
        for dir in searchDirectories(home: home, searchPath: searchPath, includeSystemDirs: includeSystemDirs) {
            let candidate = URL(fileURLWithPath: dir).appendingPathComponent(tool.binaryName).path
            var isDir: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDir),
               !isDir.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    /// Returns tools from `tools` that are not yet installed on disk.
    public static func missingTools(
        from tools: [NativeCLITool] = NativeCLITool.allCases,
        home: URL = defaultHomeDirectory,
        searchPath: String? = ProcessInfo.processInfo.environment["PATH"],
        includeSystemDirs: Bool = true,
        fileManager: FileManager = .default
    ) -> [NativeCLITool] {
        tools.filter {
            findInstalledBinary(
                for: $0,
                home: home,
                searchPath: searchPath,
                includeSystemDirs: includeSystemDirs,
                fileManager: fileManager
            ) == nil
        }
    }

    /// Builds a self-contained, non-interactive bash script that downloads and runs the tool's
    /// official standalone installer into `$LOCAL_BIN` (passed via environment to avoid path escaping issues).
    public static func installScript(for tool: NativeCLITool) -> String {
        let header = """
        set -euo pipefail
        mkdir -p "$LOCAL_BIN"
        tmp="$(mktemp "${TMPDIR:-/tmp}/morph-install-\(tool.id).XXXXXX")"
        trap 'rm -f "$tmp"' EXIT
        curl -fsSL --connect-timeout 15 --max-time 180 "\(tool.installerURL)" -o "$tmp"
        """
        switch tool {
        case .agy:
            return header + "\n/bin/bash \"$tmp\" -d \"$LOCAL_BIN\"\n"
        case .claude:
            return header + "\n/bin/bash \"$tmp\"\n"
        case .codex:
            return header + "\nCODEX_NON_INTERACTIVE=1 CODEX_INSTALL_DIR=\"$LOCAL_BIN\" /bin/sh \"$tmp\"\n"
        }
    }

    /// Clean environment for running official standalone installers non-interactively.
    public static func installEnvironment(home: URL, shellPath: String? = nil) -> [String: String] {
        let localBin = home.appendingPathComponent(".local/bin").path
        let path = MacBridgeAgent.searchPath(shellPath: shellPath, binaryPath: localBin + "/morphcode", home: home)
        return [
            "HOME": home.path,
            "LOCAL_BIN": localBin,
            "PATH": path,
            "NO_COLOR": "1",
            "CI": "1",
            "TERM": "dumb",
        ]
    }

    public static func logURL(for tool: NativeCLITool, home: URL) -> URL {
        home.appendingPathComponent("\(MacBridgeAgent.defaultDataDirName)/cli-install-\(tool.id).log")
    }

    /// Summarizes the tail of installer output for a compact user-facing error message.
    public static func summarizeFailure(exitCode: Int32, output: String) -> String {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let last = lines.last {
            let clipped = last.count > 160 ? String(last.prefix(160)) + "…" : last
            return L("Installation failed (exit %1$@): %2$@", exitCode, clipped)
        }
        return L("Installation failed (exit %@)", exitCode)
    }

    #if os(macOS)
    /// Runs the official standalone installer for `tool` if not already installed (or when `force` is true).
    public static func install(
        _ tool: NativeCLITool,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        shellPath: String? = ProcessInfo.processInfo.environment["PATH"],
        force: Bool = false
    ) async -> NativeCLIInstallStatus {
        if !force, let existing = findInstalledBinary(for: tool, home: home, searchPath: shellPath) {
            return .installed(path: existing)
        }

        let script = installScript(for: tool)
        let env = installEnvironment(home: home, shellPath: shellPath)
        let logFile = logURL(for: tool, home: home)

        let result: (status: Int32, output: String) = await Task.detached(priority: .utility) {
            let pipe = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = ["-c", script]
            process.environment = env
            process.currentDirectoryURL = home
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
            process.standardError = pipe
            do {
                try process.run()
            } catch {
                return (-1, error.localizedDescription)
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let output = String(decoding: data, as: UTF8.self)
            try? FileManager.default.createDirectory(
                at: logFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? output.write(to: logFile, atomically: true, encoding: .utf8)
            return (process.terminationStatus, output)
        }.value

        if let installed = findInstalledBinary(for: tool, home: home, searchPath: env["PATH"]) {
            return .installed(path: installed)
        }
        if result.status == 0 {
            return .failed(message: L("The install script finished, but the %@ executable could not be found.", tool.binaryName))
        }
        return .failed(message: summarizeFailure(exitCode: result.status, output: result.output))
    }
    #endif
}
