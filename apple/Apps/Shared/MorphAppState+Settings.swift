import Foundation
import MorphCore

extension MorphAppState {
    // MARK: - Settings & App Lifecycle

    public func openSettings(_ section: MorphSettingsSection? = nil) {
        if let section {
            settingsSection = section
        }
        isSettingsPresented = true
    }

    public func startRealtimeSync() {
        startLocalBridgeObserver()
        Task {
            let ready = await ensureLocalBridgeReady() != nil
            if ready {
                await refreshCodeState()
                await refreshCodeDaemonHealth()
                await loadCustomProviders()
                await loadProviderHarnesses()
                await refreshCodeHarnessConfig()
            }
        }
    }

    public func handleIncomingURL(_ url: URL) async {
        let scheme = url.scheme?.lowercased()
        guard scheme == "morphcode" || scheme == "morph" else { return }
        let host = url.host?.lowercased() ?? ""
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if host == "settings" {
            if let sec = comps?.queryItems?.first(where: { $0.name == "section" })?.value,
               let parsed = MorphSettingsSection(rawValue: sec.lowercased()) {
                openSettings(parsed)
            } else {
                openSettings()
            }
            return
        }
        if host == "thread", let id = comps?.queryItems?.first(where: { $0.name == "id" })?.value, !id.isEmpty,
           let thread = codeThreads.first(where: { $0.id == id }) {
            await selectCodeThread(thread)
        }
    }

    public func syncNow(userInitiated: Bool = false) async {
        _ = await ensureLocalBridgeReady()
        await refreshCodeState()
        await refreshCodeDaemonHealth()
        await loadCustomProviders()
        await loadProviderHarnesses()
        if userInitiated {
            showInfo(localBridgeOnline ? L("Synced with local daemon.") : L("Local daemon is offline."))
        }
    }

    public func restartLocalDaemon() async {
        isStartingLocalDaemon = true
        defer { isStartingLocalDaemon = false }
        if !MacBridgeAgent.hasCustomRuntimeOverride {
            let uid = getuid()
            await Task.detached(priority: .userInitiated) {
                let kickstart = Process()
                kickstart.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                kickstart.arguments = ["kickstart", "-k", "gui/\(uid)/\(MacBridgeAgent.label)"]
                try? kickstart.run()
                kickstart.waitUntilExit()
            }.value
        }
        lastLocalBridgeVerifiedAt = nil
        localBridgeOnline = false
        let ready = await ensureLocalBridgeReady() != nil
        if ready {
            await refreshCodeState()
            await refreshCodeDaemonHealth()
            showInfo("Local morphcode daemon restarted.")
        } else {
            showError("Failed to restart the local morphcode daemon.")
        }
    }

    // MARK: - Realtime Voice Dictation Session

    public func requestVoiceTranscriptionSession(
        keywords: [String] = [],
        prompt: String? = nil,
        forceRefresh: Bool = false
    ) async throws -> (session: VoiceTranscriptionSession, fromCache: Bool) {
        let serverKey = "\(serverURLString)|local"
        if !forceRefresh, let cached = voiceSessionCache.validSession(forServerKey: serverKey) {
            return (cached, true)
        }
        if let existingTask = voiceSessionFetchTask {
            let session = try await existingTask.value
            return (session, false)
        }
        let req = VoiceTranscriptionSessionRequest(languages: ["en", "ko"], keywords: keywords, prompt: prompt)
        let engine = syncEngine
        let task = Task<VoiceTranscriptionSession, Error> {
            try await engine.createVoiceTranscriptionSession(req)
        }
        voiceSessionFetchTask = task
        defer { voiceSessionFetchTask = nil }
        let session = try await task.value
        voiceSessionCache.store(session, forServerKey: serverKey)
        return (session, false)
    }
}
