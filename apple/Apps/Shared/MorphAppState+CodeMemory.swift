import Foundation
import MorphCore

@MainActor
extension MorphAppState {
    /// Resolves the local Mac bridge transport for `개인 기억` (`~/.morphcode`).
    /// Local auto-memory stays strictly on the Mac bridge and never relays over cloud channels.
    private func localMemoryTransport() async throws -> MorphTransport {
        #if os(macOS)
        if let bridge = await localBridgeTransport(startIfNeeded: true) {
            return bridge
        }
        throw LocalBridgeUnavailable()
        #else
        throw SyncError.httpStatus(501, L("Personal memory is managed by the local Mac daemon (~/.morphcode)."))
        #endif
    }

    public func refreshCodeMemoryAll(repoKey: String? = nil) async {
        guard !isLoadingCodeMemory else { return }
        isLoadingCodeMemory = true
        defer { isLoadingCodeMemory = false }
        do {
            let transport = try await localMemoryTransport()
            async let cfgTask = transport.fetchCodeMemoryConfig()
            async let statusTask = transport.fetchCodeMemoryStatus()
            async let itemsTask = transport.fetchCodeMemoryItems(scope: nil, repoKey: nil, status: nil, query: nil, limit: 150)
            async let sumTask = transport.fetchCodeMemorySummaries(repoKey: repoKey)
            async let rolloutsTask = transport.fetchCodeMemoryRollouts(repoKey: nil, limit: 50)
            async let runsTask = transport.fetchCodeMemoryRuns(limit: 30)
            async let snapsTask = transport.fetchCodeMemorySnapshots()

            self.codeMemoryConfig = try await cfgTask
            self.codeMemoryStatus = try await statusTask
            self.codeMemoryItems = try await itemsTask
            self.codeMemorySummaries = try await sumTask
            self.codeMemoryRollouts = try await rolloutsTask
            self.codeMemoryRuns = try await runsTask
            self.codeMemorySnapshots = try await snapsTask
        } catch {
            #if os(macOS)
            showError(L("Couldn't load personal memory status. %@", error.localizedDescription))
            #endif
        }
    }

    public func refreshCodeMemorySummaries(repoKey: String?) async {
        do {
            let transport = try await localMemoryTransport()
            self.codeMemorySummaries = try await transport.fetchCodeMemorySummaries(repoKey: repoKey)
        } catch {
            showError(L("Couldn't load summary. %@", error.localizedDescription))
        }
    }

    public func saveCodeMemoryConfig(_ config: CodeMemoryConfig) async {
        do {
            let transport = try await localMemoryTransport()
            let saved = try await transport.updateCodeMemoryConfig(config)
            self.codeMemoryConfig = saved
            self.codeMemoryStatus = try? await transport.fetchCodeMemoryStatus()
        } catch {
            showError(L("Failed to save personal memory settings: %@", error.localizedDescription))
        }
    }

    public func searchCodeMemoryItems(
        scope: CodeMemoryScope? = nil,
        repoKey: String? = nil,
        status: CodeMemoryItemStatus? = nil,
        query: String? = nil
    ) async {
        do {
            let transport = try await localMemoryTransport()
            self.codeMemoryItems = try await transport.fetchCodeMemoryItems(
                scope: scope,
                repoKey: repoKey,
                status: status,
                query: query,
                limit: 150
            )
        } catch {
            showError(L("Failed to load memory items: %@", error.localizedDescription))
        }
    }

    @discardableResult
    public func createCodeMemoryItem(_ input: CodeMemoryItemCreateInput) async -> CodeMemoryItem? {
        do {
            let transport = try await localMemoryTransport()
            let created = try await transport.createCodeMemoryItem(input)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
            return created
        } catch {
            showError(L("Failed to save memory: %@", error.localizedDescription))
            return nil
        }
    }

    public func patchCodeMemoryItem(id: String, input: CodeMemoryItemPatchInput) async {
        do {
            let transport = try await localMemoryTransport()
            _ = try await transport.patchCodeMemoryItem(id: id, input: input)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
        } catch {
            showError(L("Failed to update memory item: %@", error.localizedDescription))
        }
    }

    public func forgetCodeMemoryItem(id: String) async {
        do {
            let transport = try await localMemoryTransport()
            try await transport.deleteCodeMemoryItem(id: id)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
        } catch {
            showError(L("Failed to delete memory: %@", error.localizedDescription))
        }
    }

    public func saveCodeMemorySummary(scope: CodeMemoryScope, repoKey: String?, document: String, content: String) async {
        do {
            let transport = try await localMemoryTransport()
            try await transport.updateCodeMemorySummary(scope: scope, repoKey: repoKey, document: document, content: content)
            self.codeMemorySummaries = try await transport.fetchCodeMemorySummaries(repoKey: repoKey)
            showInfo(L("Saved personal memory document."))
        } catch {
            showError(L("Failed to save document: %@", error.localizedDescription))
        }
    }

    public func fetchCodeMemoryRolloutDetail(slug: String) async -> CodeMemoryRollout? {
        do {
            let transport = try await localMemoryTransport()
            return try await transport.fetchCodeMemoryRollout(slug: slug)
        } catch {
            showError(L("Couldn't open thread summary. %@", error.localizedDescription))
            return nil
        }
    }

    public func triggerCodeMemoryExtract(threadId: String? = nil, force: Bool = false) async {
        do {
            let transport = try await localMemoryTransport()
            let res = try await transport.triggerCodeMemoryExtract(threadId: threadId, force: force)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
            if let kept = res.keptItems {
                showInfo(L("Thread extraction complete (%@ extracted)", kept))
            } else if let ext = res.extracted {
                showInfo(L("Extracted %@ idle threads", ext))
            } else if let reason = res.skippedReason {
                showInfo(L("Extraction skipped: %@", reason))
            }
        } catch {
            showError(L("Thread extraction failed: %@", error.localizedDescription))
        }
    }

    public func triggerCodeMemoryConsolidate(force: Bool = false) async {
        guard !isConsolidatingCodeMemory else { return }
        isConsolidatingCodeMemory = true
        defer { isConsolidatingCodeMemory = false }
        do {
            let transport = try await localMemoryTransport()
            let res = try await transport.triggerCodeMemoryConsolidate(force: force)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
            if res.deferred == true {
                showInfo(L("Deferred consolidation due to low remaining agy quota (%@).", res.deferReason ?? "quota_low"))
            } else if res.skipped == true {
                showInfo(L("No new extractions to consolidate."))
            } else {
                let applied = res.actionsApplied ?? 0
                showInfo(L("Personal memory consolidation complete (%@ applied)", applied))
            }
        } catch {
            showError(L("Personal memory consolidation failed: %@", error.localizedDescription))
        }
    }

    public func rollbackCodeMemorySnapshot(snapshotId: String) async {
        do {
            let transport = try await localMemoryTransport()
            try await transport.rollbackCodeMemorySnapshot(snapshotId: snapshotId)
            await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
            showInfo(L("Restored to snapshot (%@).", snapshotId))
        } catch {
            showError(L("Rollback failed: %@", error.localizedDescription))
        }
    }

    public func resetCodeMemoryAll() async {
        do {
            let transport = try await localMemoryTransport()
            try await transport.resetCodeMemory()
            await refreshCodeMemoryAll(repoKey: nil)
            showInfo(L("Deleted all personal memories."))
        } catch {
            showError(L("Failed to reset personal memory: %@", error.localizedDescription))
        }
    }

    public func setCodeThreadMemoryMode(threadId: String, mode: CodeMemoryMode) async {
        let isLocal = isLocalCodeThread(threadId)
        do {
            let updated = try await codeTransport(local: isLocal).setCodeThreadMemoryMode(threadId: threadId, mode: mode)
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
            showInfo(L("Memory mode for this thread: %@", mode.label))
        } catch {
            showError(L("Failed to update thread memory mode: %@", error.localizedDescription))
        }
    }

    /// Executes a parsed `/memory ...` slash command submitted from the composer.
    public func handleCodeMemoryCommand(
        _ command: CodeMemoryCommand,
        thread: CodeThread?,
        project: CodeProject?
    ) async {
        switch command {
        case .openSettings:
            openSettings(.memory)

        case .setMode(let mode):
            guard let thread else {
                showInfo(L("No open thread to change memory mode."))
                return
            }
            await setCodeThreadMemoryMode(threadId: thread.id, mode: mode)

        case .remember(let text):
            let input = CodeMemoryItemCreateInput(
                scope: project != nil ? .project : .global,
                projectId: project?.id,
                kind: .fact,
                title: nil,
                content: text,
                pinned: true
            )
            if let saved = await createCodeMemoryItem(input) {
                showInfo(L("Pinned to personal memory: %@", saved.title))
            }

        case .share(let text):
            let input = CodeMemoryItemCreateInput(
                scope: project != nil ? .project : .global,
                projectId: project?.id,
                kind: .fact,
                title: nil,
                content: text,
                pinned: true
            )
            if let saved = await createCodeMemoryItem(input) {
                showInfo(L("Pinned to personal memory: %@", saved.title))
            }

        case .forget(let query):
            do {
                let transport = try await localMemoryTransport()
                let hits = try await transport.fetchCodeMemoryItems(
                    scope: nil,
                    repoKey: nil,
                    status: .active,
                    query: query,
                    limit: 10
                )
                if hits.isEmpty {
                    showInfo(L("No personal memory items matching '%@'.", query))
                    return
                }
                self.codeMemoryPendingForgetQuery = query
                self.codeMemoryPendingForgetCandidates = hits
            } catch {
                showError(L("Memory search failed: %@", error.localizedDescription))
            }

        case .consolidate(let force):
            await triggerCodeMemoryConsolidate(force: force)

        case .help(let message):
            showInfo(message)
        }
    }

    public func confirmPendingForgetMemoryItems() async {
        let items = codeMemoryPendingForgetCandidates
        codeMemoryPendingForgetQuery = nil
        codeMemoryPendingForgetCandidates = []
        guard !items.isEmpty else { return }
        var removed = 0
        for item in items {
            do {
                let transport = try await localMemoryTransport()
                try await transport.deleteCodeMemoryItem(id: item.id)
                removed += 1
            } catch {
                // continue best effort
            }
        }
        await refreshCodeMemoryAll(repoKey: codeMemorySummaries?.repoKey)
        showInfo(L("Forgot %@ memory items (recoverable in Settings > Memory).", removed))
    }
}
