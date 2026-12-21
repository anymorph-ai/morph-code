import Foundation
import MorphCore

// MARK: - Managed Lightweight Multi-Session Preview Runtime

extension MorphAppState {
    func codePreviewScopeKey(projectId: String, threadId: String?) -> String {
        "\(projectId)|\(threadId ?? "")"
    }

    func isStartingCodePreview(projectId: String, threadId: String?) -> Bool {
        codePreviewStartingScopes.contains(codePreviewScopeKey(projectId: projectId, threadId: threadId))
    }

    func codePreviewPresets(projectId: String, threadId: String?) -> [CodePreviewPreset] {
        codePreviewPresetsByScope[codePreviewScopeKey(projectId: projectId, threadId: threadId)] ?? []
    }

    func codePreviewResolvedPreset(projectId: String, threadId: String?) -> CodePreviewPreset? {
        let presets = codePreviewPresets(projectId: projectId, threadId: threadId)
        guard !presets.isEmpty else { return nil }
        if let selected = codePreviewSelectedPresetByProject[projectId],
           let match = presets.first(where: { $0.id == selected }) {
            return match
        }
        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        if let defId = codePreviewDefaultPresetByScope[scope],
           let match = presets.first(where: { $0.id == defId }) {
            return match
        }
        return presets.first
    }

    func codePreviewResolvedMode(projectId: String, preset: CodePreviewPreset?) -> CodePreviewMode {
        if let selected = codePreviewSelectedModeByProject[projectId] {
            if selected == .static && (preset?.supportsStaticMode ?? false) { return .static }
            if selected == .dev && (preset?.supportsDevMode ?? true) { return .dev }
        }
        return preset?.defaultMode ?? .dev
    }

    /// Returns the managed preview session for this project/thread scope from the multi-session pool.
    func codePreviewSession(forProjectId projectId: String, threadId: String?) -> CodePreviewSession? {
        let trimmedThread = threadId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !codePreviewSessions.isEmpty {
            if !trimmedThread.isEmpty {
                if let exact = codePreviewSessions.first(where: {
                    $0.projectId == projectId && ($0.threadId ?? "") == trimmedThread && $0.state != .stopped
                }) {
                    return exact
                }
                if let projectLevel = codePreviewSessions.first(where: {
                    $0.projectId == projectId && ($0.threadId ?? "").isEmpty && $0.state != .stopped
                }) {
                    return projectLevel
                }
            } else {
                if let projectLevel = codePreviewSessions.first(where: {
                    $0.projectId == projectId && ($0.threadId ?? "").isEmpty && $0.state != .stopped
                }) {
                    return projectLevel
                }
                if let anyInProject = codePreviewSessions.first(where: {
                    $0.projectId == projectId && $0.state != .stopped
                }) {
                    return anyInProject
                }
            }
            return nil
        }

        guard let active = codePreviewActiveSession, active.state != .stopped else { return nil }
        guard active.projectId == projectId else { return nil }
        if !trimmedThread.isEmpty,
           let sessionThread = active.threadId, !sessionThread.isEmpty,
           sessionThread != trimmedThread {
            return nil
        }
        return active
    }

    /// True when all live dev slots are currently occupied by other sessions.
    func hasOtherActiveCodePreview(projectId: String, threadId: String?) -> Bool {
        if let own = codePreviewSession(forProjectId: projectId, threadId: threadId), own.state.isActive {
            return false
        }
        return codePreviewLiveDevCount >= max(1, codePreviewMaxLiveSlots)
    }

    func codePreviewPoolSummaryLabel() -> String {
        let live = "\(codePreviewLiveDevCount)"
        let cap = "\(max(1, codePreviewMaxLiveSlots))"
        if codePreviewTotalRssBytes > 0 {
            return L("Preview Pool (%1$@/%2$@ Live · %3$@)", live, cap, CodePreviewSession.formatBytes(codePreviewTotalRssBytes))
        }
        return L("Preview Pool (%1$@/%2$@ Live)", live, cap)
    }

    func codePreviewSessionDisplayLabel(_ session: CodePreviewSession) -> String {
        if let branch = session.branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
            return branch
        }
        if let tid = session.threadId, !tid.isEmpty, let thread = codeThread(id: tid) {
            if let branch = thread.branch?.trimmingCharacters(in: .whitespacesAndNewlines), !branch.isEmpty {
                return branch
            }
            let title = thread.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
        }
        if let projectName = codeCatalogIndex.project(id: session.projectId)?.name, !projectName.isEmpty {
            return projectName
        }
        return session.presetName.isEmpty ? session.id : session.presetName
    }

    func refreshCodePreviewStatus(projectId: String, threadId: String?, includeLogs: Bool = false) async {
        guard isLocalCodeProject(projectId) else { return }
        do {
            let res = try await codeTransport(local: true)
                .fetchCodePreviewStatus(projectId: projectId, threadId: threadId, includeLogs: includeLogs)
            applyCodePreviewStatusResponse(res, projectId: projectId, threadId: threadId)
        } catch {
            // Older daemons without /v1/code/preview/status silently fall back to legacy dev script buttons.
        }
    }

    @discardableResult
    func startManagedCodePreview(
        projectId: String,
        threadId: String?,
        presetId: String? = nil,
        mode: CodePreviewMode? = nil,
        path: String? = nil,
        forceRestart: Bool = false
    ) async -> CodePreviewSession? {
        guard isLocalCodeProject(projectId) else {
            showInfo(L("Managed lightweight preview is available for local projects."))
            return nil
        }
        let preset = presetId.flatMap { id in
            codePreviewPresets(projectId: projectId, threadId: threadId).first(where: { $0.id == id })
        } ?? codePreviewResolvedPreset(projectId: projectId, threadId: threadId)
        let resolvedMode = mode ?? codePreviewResolvedMode(projectId: projectId, preset: preset)
        if let pid = preset?.id {
            codePreviewSelectedPresetByProject[projectId] = pid
        }
        codePreviewSelectedModeByProject[projectId] = resolvedMode

        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        codePreviewStartingScopes.insert(scope)
        defer { codePreviewStartingScopes.remove(scope) }
        do {
            let request = CodePreviewStartRequest(
                projectId: projectId,
                threadId: threadId,
                presetId: preset?.id ?? presetId,
                mode: resolvedMode,
                path: path,
                forceRestart: forceRestart,
                waitReadyMs: 2500
            )
            let res = try await codeTransport(local: true).startCodePreview(request)
            applyCodePreviewStatusResponse(res, projectId: projectId, threadId: threadId)
            if let session = res.session {
                if session.state.isTransitioning {
                    startCodePreviewPolling(projectId: projectId, threadId: threadId)
                } else if session.state == .ready {
                    ensureCodePreviewHeartbeatLoop()
                }
            }
            return res.session
        } catch {
            showError(L("Failed to start preview server: %@", error.localizedDescription))
            return nil
        }
    }

    func sleepManagedCodePreview(projectId: String, threadId: String?, sessionId: String) async {
        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        codePreviewPollTasksByScope.removeValue(forKey: scope)?.cancel()
        guard isLocalCodeProject(projectId) else { return }
        do {
            _ = try await codeTransport(local: true).stopCodePreview(sessionId: sessionId, sleepOnly: true, stopAll: false)
            await refreshCodePreviewStatus(projectId: projectId, threadId: threadId)
        } catch {
            showError(L("Failed to stop preview server: %@", error.localizedDescription))
        }
    }

    func stopManagedCodePreview(projectId: String, threadId: String? = nil, sessionId: String? = nil) async {
        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        codePreviewPollTasksByScope.removeValue(forKey: scope)?.cancel()
        guard isLocalCodeProject(projectId) else { return }
        do {
            _ = try await codeTransport(local: true).stopCodePreview(sessionId: sessionId, sleepOnly: false, stopAll: false)
            if let sessionId, !sessionId.isEmpty {
                codePreviewSessions.removeAll { $0.id == sessionId }
                if codePreviewActiveSession?.id == sessionId {
                    codePreviewActiveSession = codePreviewSessions.first(where: { $0.state.isActive })
                }
            } else {
                codePreviewSessions.removeAll()
                codePreviewActiveSession = nil
            }
            recomputeCodePreviewPoolStats()
            await refreshCodePreviewStatus(projectId: projectId, threadId: threadId)
        } catch {
            showError(L("Failed to stop preview server: %@", error.localizedDescription))
        }
    }

    func stopAllManagedCodePreviews(projectId: String, threadId: String? = nil) async {
        for task in codePreviewPollTasksByScope.values {
            task.cancel()
        }
        codePreviewPollTasksByScope.removeAll()
        codePreviewHeartbeatTask?.cancel()
        codePreviewHeartbeatTask = nil
        guard isLocalCodeProject(projectId) else { return }
        do {
            _ = try await codeTransport(local: true).stopCodePreview(sessionId: nil, sleepOnly: false, stopAll: true)
            codePreviewSessions = []
            codePreviewActiveSession = nil
            codePreviewLiveDevCount = 0
            codePreviewTotalRssBytes = 0
            await refreshCodePreviewStatus(projectId: projectId, threadId: threadId)
        } catch {
            showError(L("Failed to stop preview server: %@", error.localizedDescription))
        }
    }

    func fetchManagedCodePreviewLogs(projectId: String, sessionId: String? = nil) async -> CodePreviewLogsResponse? {
        guard isLocalCodeProject(projectId) else { return nil }
        return try? await codeTransport(local: true).fetchCodePreviewLogs(sessionId: sessionId)
    }

    func sendManagedCodePreviewHeartbeat(projectId: String, sessionId: String, focused: Bool = true) async {
        guard isLocalCodeProject(projectId) else { return }
        do {
            let updated = try await codeTransport(local: true).heartbeatCodePreview(sessionId: sessionId, focused: focused)
            upsertCodePreviewSession(updated)
        } catch {
            // Session may have stopped or auto-slept on the daemon; refresh status so UI reflects actual state.
            let threadId = codePreviewSessions.first(where: { $0.id == sessionId })?.threadId
            await refreshCodePreviewStatus(projectId: projectId, threadId: threadId)
        }
    }

    func setCodePreviewTabDetached(_ tabId: String, target: CodePreviewWindowTarget? = nil, detached: Bool) {
        if detached {
            detachedCodePreviewTabIds.insert(tabId)
            if let target {
                detachedCodePreviewTargetsByTabId[tabId] = target
                if let session = codePreviewSession(forProjectId: target.projectId, threadId: target.threadId),
                   session.state.isActive {
                    ensureCodePreviewHeartbeatLoop()
                    Task { [weak self] in
                        await self?.sendManagedCodePreviewHeartbeat(
                            projectId: target.projectId,
                            sessionId: session.id,
                            focused: true
                        )
                    }
                }
            }
        } else {
            detachedCodePreviewTabIds.remove(tabId)
            detachedCodePreviewTargetsByTabId.removeValue(forKey: tabId)
        }
    }

    func findCodeBrowserTab(tabId: String, threadId: String?) -> CodeInspectorTab? {
        if let match = codeInspectorTabs.tab(tabId) {
            return match
        }
        if let threadId, let stored = codeInspectorStore.state(forThreadId: threadId).tabs.tab(tabId) {
            return stored
        }
        return nil
    }

    /// Applies a live `preview_open` SSE event emitted by an agent calling `open_preview`:
    /// syncs managed preview state into the multi-session pool and opens/focuses the right-hand Preview
    /// sidebar (or navigates an already-detached macOS Preview window) without disturbing other active threads.
    func handleCodePreviewOpenEvent(threadId: String, session: CodePreviewSession) {
        #if os(iOS)
        // The address belongs to the Mac. Signal the browser tab, which resolves the
        // authenticated reader, rather than issuing a request to the phone's loopback.
        if isLocalCodeProject(session.projectId) {
            if session.state == .ready, selectedCodeThreadId == threadId, appMode == .code {
                openCodeBrowserTab(url: session.url)
            }
            return
        }
        #endif
        upsertCodePreviewSession(session)
        codePreviewSelectedPresetByProject[session.projectId] = session.presetId
        codePreviewSelectedModeByProject[session.projectId] = session.mode

        if codePreviewPresets(projectId: session.projectId, threadId: threadId).isEmpty {
            Task { [weak self] in
                await self?.refreshCodePreviewStatus(projectId: session.projectId, threadId: threadId)
            }
        }

        let readyURLString: String?
        if session.state == .ready, let url = session.url, !url.isEmpty {
            readyURLString = url
            if threadId.isEmpty, codeDetectedPreviewURLByProject[session.projectId] != url {
                codeDetectedPreviewURLByProject[session.projectId] = url
            }
            ensureCodePreviewHeartbeatLoop()
        } else {
            readyURLString = nil
            if session.state.isTransitioning {
                startCodePreviewPolling(projectId: session.projectId, threadId: threadId)
            }
        }

        let readyURL = readyURLString.flatMap(URL.init(string:))

        if selectedCodeThreadId == threadId {
            if let detachedTab = codeInspectorTabs.tabs.first(where: {
                $0.kind == .browser && detachedCodePreviewTabIds.contains($0.id)
            }) {
                if let readyURLString {
                    updateCodeInspectorTab(detachedTab.id) {
                        $0.url = readyURLString
                        $0.title = nil
                    }
                    if let readyURL {
                        codeBrowserModel(forTabId: detachedTab.id).load(readyURL)
                    }
                }
                return
            }

            if appMode == .code {
                openCodeBrowserTab(url: readyURLString, newTab: false)
            } else {
                if let existing = codeInspectorTabs.mostRecent(.browser) {
                    if let readyURLString {
                        updateCodeInspectorTab(existing.id) {
                            $0.url = readyURLString
                            $0.title = nil
                        }
                    }
                    mutateCodeInspectorTabs { $0.open(existing, activate: true) }
                } else {
                    let tab = CodeInspectorTab.browser(
                        url: readyURLString,
                        ordinal: codeInspectorTabs.nextOrdinal(for: .browser)
                    )
                    mutateCodeInspectorTabs { $0.open(tab, activate: true) }
                }
                presentCodeInspector()
            }
            if let readyURLString, let readyURL,
               let activeTab = codeInspectorTabs.active, activeTab.kind == .browser {
                let browserModel = codeBrowserModel(forTabId: activeTab.id)
                if browserModel.currentURL != readyURLString || browserModel.loadError != nil {
                    browserModel.load(readyURL)
                }
            }
            return
        }

        let storedTabs = codeInspectorStore.state(forThreadId: threadId).tabs
        if let detachedTab = storedTabs.tabs.first(where: {
            $0.kind == .browser && detachedCodePreviewTabIds.contains($0.id)
        }) {
            if let readyURLString {
                mutateCodeInspectorTabs(forThreadId: threadId) { tabs in
                    tabs.update(detachedTab.id) {
                        $0.url = readyURLString
                        $0.title = nil
                    }
                }
                if let readyURL {
                    codeBrowserModel(forTabId: detachedTab.id).load(readyURL)
                }
            }
            return
        }

        codeInspectorStore.update(forThreadId: threadId) { state in
            if let existing = state.tabs.mostRecent(.browser) {
                if let readyURLString {
                    state.tabs.update(existing.id) {
                        $0.url = readyURLString
                        $0.title = nil
                    }
                }
                state.tabs.open(existing, activate: true)
            } else {
                let tab = CodeInspectorTab.browser(
                    url: readyURLString,
                    ordinal: state.tabs.nextOrdinal(for: .browser)
                )
                state.tabs.open(tab, activate: true)
            }
            state.isPresented = true
        }
        scheduleCodeInspectorPersistence()
    }

    private func upsertCodePreviewSession(_ session: CodePreviewSession) {
        if session.state == .stopped {
            codePreviewSessions.removeAll { $0.id == session.id }
        } else if let idx = codePreviewSessions.firstIndex(where: { $0.id == session.id }) {
            codePreviewSessions[idx] = session
        } else {
            codePreviewSessions.append(session)
        }
        if codePreviewActiveSession == nil || codePreviewActiveSession?.id == session.id || session.threadId == selectedCodeThreadId {
            codePreviewActiveSession = session.state == .stopped ? codePreviewSessions.first(where: { $0.state.isActive }) : session
        }
        recomputeCodePreviewPoolStats()
    }

    private func recomputeCodePreviewPoolStats() {
        var liveDev = 0
        var totalRSS: Int64 = 0
        for s in codePreviewSessions where s.state.isActive {
            if s.mode == .dev {
                liveDev += 1
            }
            if let rss = s.rssBytes, rss > 0 {
                totalRSS += rss
            }
        }
        codePreviewLiveDevCount = liveDev
        codePreviewTotalRssBytes = totalRSS
    }

    private func applyCodePreviewStatusResponse(
        _ res: CodePreviewStatusResponse,
        projectId: String,
        threadId: String?
    ) {
        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        codePreviewPresetsByScope[scope] = res.presets
        if let def = res.defaultPreset {
            codePreviewDefaultPresetByScope[scope] = def
        }

        if !res.sessions.isEmpty || res.maxLiveDevSlots > 0 {
            codePreviewSessions = res.sessions
            codePreviewLiveDevCount = res.liveDevCount
            codePreviewMaxLiveSlots = max(1, res.maxLiveDevSlots)
            codePreviewTotalRssBytes = res.totalRssBytes
        } else if let fallback = res.session ?? res.activeSession, fallback.state != .stopped {
            upsertCodePreviewSession(fallback)
        } else {
            codePreviewSessions = []
            recomputeCodePreviewPoolStats()
        }

        codePreviewActiveSession = res.session ?? res.activeSession ?? codePreviewSessions.first(where: { $0.state.isActive })

        if (threadId ?? "").isEmpty,
           let matched = res.session,
           matched.state == .ready,
           let url = matched.url, !url.isEmpty,
           codeDetectedPreviewURLByProject[projectId] != url {
            codeDetectedPreviewURLByProject[projectId] = url
        }

        if let matched = res.session, matched.state.isTransitioning {
            startCodePreviewPolling(projectId: projectId, threadId: threadId)
        } else {
            codePreviewPollTasksByScope.removeValue(forKey: scope)?.cancel()
        }

        if codePreviewSessions.contains(where: { $0.state.isActive }) {
            ensureCodePreviewHeartbeatLoop()
        } else {
            codePreviewHeartbeatTask?.cancel()
            codePreviewHeartbeatTask = nil
        }
    }

    private func startCodePreviewPolling(projectId: String, threadId: String?) {
        let scope = codePreviewScopeKey(projectId: projectId, threadId: threadId)
        codePreviewPollTasksByScope.removeValue(forKey: scope)?.cancel()
        codePreviewPollTasksByScope[scope] = Task { @MainActor [weak self] in
            defer { self?.codePreviewPollTasksByScope.removeValue(forKey: scope) }
            for _ in 0..<240 {
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self else { return }
                do {
                    let res = try await self.codeTransport(local: true)
                        .fetchCodePreviewStatus(projectId: projectId, threadId: threadId, includeLogs: true)
                    self.applyCodePreviewStatusResponse(res, projectId: projectId, threadId: threadId)
                    guard let matched = res.session, matched.state.isTransitioning else {
                        return
                    }
                } catch {
                    return
                }
            }
        }
    }

    private func focusedVisiblePreviewSessions() -> [CodePreviewSession] {
        var seenIds: Set<String> = []
        var result: [CodePreviewSession] = []

        func appendIfActive(projectId: String, threadId: String?) {
            guard let session = codePreviewSession(forProjectId: projectId, threadId: threadId),
                  session.state.isActive,
                  seenIds.insert(session.id).inserted else {
                return
            }
            result.append(session)
        }

        // 1. Active main-window preview sidebar tab (when visible and not popped out).
        if isCodeInspectorPresented,
           appMode == .code,
           let activeTab = codeInspectorTabs.active,
           activeTab.kind == .browser,
           !detachedCodePreviewTabIds.contains(activeTab.id),
           let projectId = selectedCodeThread?.projectId ?? codeNewThreadDraft?.projectId {
            appendIfActive(projectId: projectId, threadId: selectedCodeThreadId)
        }

        // 2. Every currently open detached macOS Preview window.
        for target in detachedCodePreviewTargetsByTabId.values {
            appendIfActive(projectId: target.projectId, threadId: target.threadId)
        }

        return result
    }

    private func ensureCodePreviewHeartbeatLoop() {
        guard codePreviewHeartbeatTask == nil else { return }
        codePreviewHeartbeatTask = Task { @MainActor [weak self] in
            defer { self?.codePreviewHeartbeatTask = nil }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                guard !Task.isCancelled, let self else { return }
                guard self.codePreviewSessions.contains(where: { $0.state.isActive }) else {
                    return
                }
                let focused = self.focusedVisiblePreviewSessions()
                for session in focused {
                    guard !Task.isCancelled else { return }
                    await self.sendManagedCodePreviewHeartbeat(
                        projectId: session.projectId,
                        sessionId: session.id,
                        focused: true
                    )
                }
            }
        }
    }
}
