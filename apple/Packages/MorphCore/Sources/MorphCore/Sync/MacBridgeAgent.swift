import Foundation
import CryptoKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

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

    /// Info.plist key recording the pre-signing SHA-256 of the bundled `morphcode` Go binary.
    public static let bundledBinarySHAInfoKey = "MorphCodeBinarySHA256"

    /// Filesystem identity (`<dev>:<ino>`) matching Go's `ExecutableIdentity.ID` on Unix so Morph Code.app and
    /// `morphcode /health` can detect when an `.app` bundle replacement unlinked the running helper's vnode.
    public static func fileIdentity(atPath path: String) -> String? {
        #if canImport(Darwin) || canImport(Glibc)
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return "\(st.st_dev):\(st.st_ino)"
        #else
        return nil
        #endif
    }

    /// Content fingerprint (`sha256:<hex>`) of a binary on disk.
    public static func binaryStamp(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = (try? handle.read(upToCount: 65_536)) ?? nil
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Stamp for the bundled `morphcode` helper combining its filesystem identity (`inode:<dev>:<ino>`) with the
    /// unsigned build SHA-256 stored in `Info.plist` (or file SHA-256 fallback).
    public static func bundledBinaryStamp(bundleInfo: [String: Any]?, binaryPath: String) -> String? {
        let contentHash: String?
        if let raw = (bundleInfo?[bundledBinarySHAInfoKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            let lowered = raw.lowercased()
            contentHash = lowered.hasPrefix("sha256:") ? lowered : "sha256:\(lowered)"
        } else {
            contentHash = binaryStamp(atPath: binaryPath)
        }
        if let id = fileIdentity(atPath: binaryPath) {
            if let contentHash {
                return "inode:\(id)|\(contentHash)"
            }
            return "inode:\(id)"
        }
        return contentHash
    }

    /// Action `Morph Code.app` should take to keep the launchd daemon aligned with the installed app bundle.
    public enum BundledBridgeSyncDecision: Equatable, Sendable {
        case upToDate
        case refreshStampOnly
        case upgradeDeferredIfBusy
        case restartImmediatelyForReplacedBinary
    }

    public static func bundledBridgeSyncDecision(
        existingProgram: String?,
        bundledBinary: String,
        currentStamp: String?,
        storedStamp: String?,
        onDiskFileIdentity: String?,
        runningHealth: CodeDaemonHealth?
    ) -> BundledBridgeSyncDecision {
        if existingProgram != bundledBinary {
            if runningHealth?.executableStale == true {
                return .restartImmediatelyForReplacedBinary
            }
            return .upgradeDeferredIfBusy
        }

        if runningHealth?.executableStale == true {
            return .restartImmediatelyForReplacedBinary
        }

        if let runningID = runningHealth?.executableIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !runningID.isEmpty,
           let onDiskID = onDiskFileIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
           !onDiskID.isEmpty {
            if runningID != onDiskID {
                return .restartImmediatelyForReplacedBinary
            }
            if let currentStamp, storedStamp != currentStamp {
                return .refreshStampOnly
            }
            return .upToDate
        }

        guard let currentStamp else { return .upToDate }
        return storedStamp == currentStamp ? .upToDate : .restartImmediatelyForReplacedBinary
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
        return candidates
    }

    /// Candidates when launching the local daemon directly as a child process (never persisted in launchd).
    public static func directProcessBinaryCandidates(home: URL, bundleURL: URL? = nil) -> [String] {
        var candidates = binaryCandidates(home: home, bundleURL: bundleURL)
        if let bundleURL {
            let bundled = bundledBinaryPath(bundleURL: bundleURL)
            if !candidates.contains(bundled) {
                candidates.append(bundled)
            }
        }
        return candidates
    }

    /// The PATH the daemon runs its tools with: the user's login shell PATH first, so it finds `claude`, `codex`,
    /// `git`, and language toolchains where the terminal does, then standard install folders.
    public static func searchPath(shellPath: String?, binaryPath: String, home: URL) -> String {
        var folders: [String] = []
        let shellFolders = (shellPath ?? "").split(separator: ":").map(String.init)
        let binaryFolder = URL(fileURLWithPath: binaryPath).deletingLastPathComponent().path
        let userToolFolders = [
            home.appendingPathComponent(".local/bin").path,
            home.appendingPathComponent(".local/share/mise/shims").path,
            home.appendingPathComponent("go/bin").path,
            home.appendingPathComponent(".cargo/bin").path,
            home.appendingPathComponent(".bun/bin").path,
        ]
        for folder in shellFolders + [binaryFolder] + userToolFolders + fallbackPath {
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
            "EnvironmentVariables": [
                "PATH": path,
                "HOME": home.path,
                "MORPHCODE_LAUNCHD_MANAGED": "1",
            ],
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

    /// Restarts an already-loaded launchd agent in place via `kickstart -k` when the plist bytes did not change,
    /// or falls back to a full `reloadLaunchAgent` when the plist changed or the service is not yet loaded.
    public static func restartOrReloadLaunchAgent(
        domain: String,
        label: String = MacBridgeAgent.label,
        plistPath: String,
        plistChanged: Bool,
        teardownAttempts: Int = 20,
        bootstrapAttempts: Int = 8,
        pollInterval: Duration = .milliseconds(250),
        run: @Sendable ([String]) async -> Int32,
        sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Bool {
        let service = "\(domain)/\(label)"
        if !plistChanged, await run(["print", service]) == 0 {
            if await run(["kickstart", "-k", service]) == 0 {
                return true
            }
        }
        return await reloadLaunchAgent(
            domain: domain,
            label: label,
            plistPath: plistPath,
            teardownAttempts: teardownAttempts,
            bootstrapAttempts: bootstrapAttempts,
            pollInterval: pollInterval,
            run: run,
            sleep: sleep
        )
    }

    /// Reloads a launchd agent cleanly after its plist is updated: sends `bootout`, waits until launchd finishes
    /// tearing down the old service, retries `bootstrap` with backoff, and ensures the service is started.
    public static func reloadLaunchAgent(
        domain: String,
        label: String = MacBridgeAgent.label,
        plistPath: String,
        teardownAttempts: Int = 20,
        bootstrapAttempts: Int = 8,
        pollInterval: Duration = .milliseconds(250),
        run: @Sendable ([String]) async -> Int32,
        sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) async -> Bool {
        let service = "\(domain)/\(label)"
        _ = await run(["bootout", service])

        for _ in 0..<max(1, teardownAttempts) {
            if await run(["print", service]) != 0 {
                break
            }
            await sleep(pollInterval)
        }

        for attempt in 0..<max(1, bootstrapAttempts) {
            if await run(["bootstrap", domain, plistPath]) == 0 {
                _ = await run(["kickstart", service])
                return true
            }
            if await run(["print", service]) == 0 {
                _ = await run(["kickstart", "-k", service])
                return true
            }
            if attempt + 1 < bootstrapAttempts {
                await sleep(pollInterval)
            }
        }
        return false
    }
}
