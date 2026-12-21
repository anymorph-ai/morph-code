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
        loadCodePendingOutbox()
        hydrateCodeThreadGroupsFromCache()
        Task {
            let ready = await ensureLocalBridgeReady() != nil
            if ready {
                await refreshCodeState()
                await refreshCodeDaemonHealth()
                await loadProviderKeys()
                await loadCustomProviders()
                await loadProviderHarnesses()
                await refreshCodeHarnessConfig()
                await refreshCodeThreadGroups(force: true)
                await refreshCodeWorkflows()
                await refreshAccountSkills()
                await flushCodePendingOutbox()
                ensureNativeCLIsInstalled()
            }
        }
    }

    public func handleIncomingURL(_ url: URL) async {
        let scheme = url.scheme?.lowercased()
        guard scheme == "morphcode" || scheme == "morphcode-dev" || scheme == "morph" || scheme == "morph-dev" else { return }

        if let deepLink = MorphNewThreadDeepLink.parse(url) {
            await applyNewThreadDeepLink(deepLink)
            return
        }

        let host = url.host?.lowercased() ?? ""
        let pathParts = url.pathComponents.filter { $0 != "/" }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)

        if host == "settings" {
            if let sec = comps?.queryItems?.first(where: { $0.name == "section" })?.value,
               let parsed = MorphSettingsSection.fromDeepLink(sec) {
                openSettings(parsed)
            } else {
                openSettings()
            }
            return
        }

        if host == "code" {
            let head = pathParts.first?.lowercased()
            if head == "new" {
                dismissNavigationOverlaysForDeepLink()
                codeDestination = .threads
                startNewCodeThreadHere()
                return
            }
            if head == "thread", pathParts.count >= 2 {
                let id = pathParts[1]
                await openIncomingCodeThread(id: id)
                return
            }
        }

        if host == "thread", let id = comps?.queryItems?.first(where: { $0.name == "id" })?.value, !id.isEmpty {
            await openIncomingCodeThread(id: id)
        }
    }

    private func openIncomingCodeThread(id: String) async {
        dismissNavigationOverlaysForDeepLink()
        codeDestination = .threads
        if codeThread(id: id) == nil {
            await refreshCodeState()
        }
        if let thread = codeThread(id: id) {
            await selectCodeThread(thread)
        }
    }

    public func syncNow(userInitiated: Bool = false) async {
        _ = await ensureLocalBridgeReady()
        await refreshCodeState()
        await refreshCodeDaemonHealth()
        await loadProviderKeys()
        await loadCustomProviders()
        await loadProviderHarnesses()
        await refreshCodeThreadGroups(force: true)
        await refreshCodeWorkflows()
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

    static let defaultVoiceDictationKeywords: [String] = [
        "Morph", "Morph Code", "PR", "SwiftUI", "GitHub", "Codex",
        "Claude", "Gemini", "TypeScript", "API", "SQLite", "worktree", "MCP"
    ]

    static let defaultVoiceDictationPrompt =
        "Korean and English work and software engineering dictation. Preserve English technical terms, product names, and code identifiers accurately."

    public func resolveVoiceTranscriptionSession(forceRefresh: Bool = false) async throws -> (session: VoiceTranscriptionSession, fromCache: Bool) {
        try await requestVoiceTranscriptionSession(
            keywords: Self.defaultVoiceDictationKeywords,
            prompt: Self.defaultVoiceDictationPrompt,
            forceRefresh: forceRefresh
        )
    }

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

    public func prewarmVoiceTranscriptionSession(keywords: [String] = []) {
        let serverKey = "\(serverURLString)|local"
        guard voiceSessionCache.validSession(forServerKey: serverKey) == nil,
              voiceSessionFetchTask == nil,
              localBridgeOnline else {
            return
        }
        Task { [weak self] in
            _ = try? await self?.requestVoiceTranscriptionSession(keywords: keywords)
        }
    }
}
