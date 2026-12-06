import Foundation

/// The launchd agent that runs this Mac's local `morphcode` daemon apart from the app.
/// The daemon executes turns and persists workspace state, so running turns continue if the app quits
/// and the app reconnects automatically on relaunch.
public enum MacBridgeAgent {
    public static let label = "ai.anymorph.morphcode.daemon"
    public static let listenAddress = "127.0.0.1:4415"
    public static let defaultDataDirName = ".morph-code"

    public static var activeListenAddress: String {
        let env = ProcessInfo.processInfo.environment["MORPHCODE_LISTEN_ADDR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return env.isEmpty ? listenAddress : env
    }

    public static func activeDataDir(home: URL) -> URL {
        if let env = ProcessInfo.processInfo.environment["MORPHCODE_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines), !env.isEmpty {
            return URL(fileURLWithPath: env)
        }
        return home.appendingPathComponent(defaultDataDirName)
    }

    public static var hasCustomRuntimeOverride: Bool {
        let env = ProcessInfo.processInfo.environment
        return !(env["MORPHCODE_DATA_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            || !(env["MORPHCODE_LISTEN_ADDR"]?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    /// Fallback PATH used when the user's login shell provides none.
    static let fallbackPath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    public static func plistURL(home: URL) -> URL {
        home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    /// Stamp file recording which bundled `morphcode` binary build last configured the launchd daemon.
    public static func bundledStampURL(home: URL) -> URL {
        home.appendingPathComponent("\(defaultDataDirName)/bundled-daemon-stamp")
    }

    /// Path to the `morphcode` binary bundled inside `Morph Code.app`.
    public static func bundledBinaryPath(bundleURL: URL) -> String {
        bundleURL.appendingPathComponent("Contents/Helpers/morphcode").path
    }

    /// True when the app bundle resides in a stable user-installed Applications directory (`/Applications` or
    /// `~/Applications`) so temporary Xcode/DerivedData builds never overwrite the persistent launchd agent.
    public static func isStableBundleLocation(_ bundleURL: URL, home: URL) -> Bool {
        let path = bundleURL.standardizedFileURL.path
        let userApps = home.appendingPathComponent("Applications").standardizedFileURL.path
        return path.hasPrefix("/Applications/") || path.hasPrefix(userApps + "/")
    }

    /// Lightweight fingerprint (`<size>:<mtime>`) for detecting when an app update replaced the bundled binary.
    public static func binaryStamp(atPath path: String) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber,
              let modified = attrs[.modificationDate] as? Date
        else { return nil }
        return "\(size.int64Value):\(Int64(modified.timeIntervalSince1970))"
    }

    /// Returns true when the bundled `morphcode` inside an installed `Morph Code.app` should replace or restart the
    /// launchd daemon agent (either launchd points elsewhere, or the bundled binary changed after an update).
    public static func shouldUpgradeBundledBridge(
        existingProgram: String?,
        bundledBinary: String,
        currentStamp: String?,
        storedStamp: String?
    ) -> Bool {
        if existingProgram != bundledBinary { return true }
        guard let currentStamp else { return false }
        return storedStamp != currentStamp
    }

    /// Candidate locations for the `morphcode` binary, most likely first. When running from an installed
    /// `Morph Code.app` bundle, the bundled helper takes precedence.
    public static func binaryCandidates(home: URL, bundleURL: URL? = nil) -> [String] {
        var candidates: [String] = []
        if let bundleURL, isStableBundleLocation(bundleURL, home: home) {
            candidates.append(bundledBinaryPath(bundleURL: bundleURL))
        }
        candidates.append(contentsOf: [
            home.appendingPathComponent(".local/bin/morphcode").path,
            "/usr/local/bin/morphcode",
            "/opt/homebrew/bin/morphcode",
        ])
        if let bundleURL, !isStableBundleLocation(bundleURL, home: home) {
            candidates.append(bundledBinaryPath(bundleURL: bundleURL))
        }
        return candidates
    }

    /// The PATH the daemon runs its tools with: the user's login shell PATH first, so it finds `claude`, `codex`,
    /// `git`, and language toolchains where the terminal does, then standard install folders.
    public static func searchPath(shellPath: String?, binaryPath: String, home: URL) -> String {
        var folders: [String] = []
        let shellFolders = (shellPath ?? "").split(separator: ":").map(String.init)
        let binaryFolder = URL(fileURLWithPath: binaryPath).deletingLastPathComponent().path
        for folder in shellFolders + [binaryFolder, home.appendingPathComponent(".local/bin").path] + fallbackPath {
            let trimmed = folder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, !folders.contains(trimmed) {
                folders.append(trimmed)
            }
        }
        return folders.joined(separator: ":")
    }

    /// The launchd property list for the local daemon at `binaryPath`.
    public static func propertyList(binaryPath: String, path: String, home: URL) -> [String: Any] {
        let log = home.appendingPathComponent("\(defaultDataDirName)/daemon.log").path
        return [
            "Label": label,
            "ProgramArguments": [binaryPath, "bridge", "--listen", listenAddress],
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 10,
            "ProcessType": "Interactive",
            "WorkingDirectory": home.path,
            "EnvironmentVariables": ["PATH": path, "HOME": home.path],
            "StandardOutPath": log,
            "StandardErrorPath": log,
        ]
    }

    public static func plistData(binaryPath: String, path: String, home: URL) throws -> Data {
        try PropertyListSerialization.data(
            fromPropertyList: propertyList(binaryPath: binaryPath, path: path, home: home),
            format: .xml,
            options: 0
        )
    }

    /// The program an installed agent's property list runs, or nil when it names none.
    public static func installedProgram(plist: Data) -> String? {
        guard let object = try? PropertyListSerialization.propertyList(from: plist, options: [], format: nil),
              let dictionary = object as? [String: Any]
        else { return nil }
        if let program = dictionary["Program"] as? String, !program.isEmpty {
            return program
        }
        return (dictionary["ProgramArguments"] as? [String])?.first
    }
}
