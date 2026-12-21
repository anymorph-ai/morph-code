import Foundation
import MorphCore

/// What the group name dialog asks for: a new group, optionally starting with one thread, or a rename.
public struct CodeThreadGroupNameRequest: Identifiable, Sendable {
    public let id = UUID()
    /// The group being renamed, or nil for a new group.
    public let groupId: String?
    public let initialName: String
    /// The thread a new group starts with.
    public let initialThreadId: String?

    public init(groupId: String? = nil, initialName: String = "", initialThreadId: String? = nil) {
        self.groupId = groupId
        self.initialName = initialName
        self.initialThreadId = initialThreadId
    }
}

/// Cross-repo thread groups and the sidebar's Working section. Groups live on the local morphcode daemon and are
/// cached in SQLite so the sidebar draws them before the daemon answers.
extension MorphAppState {
    /// Groups in the member's order.
    public var sortedCodeThreadGroups: [CodeThreadGroup] {
        codeThreadGroups.sorted { ($0.sortOrder, $0.createdAt) < ($1.sortOrder, $1.createdAt) }
    }

    /// Reads the cached groups synchronously so the sidebar renders them at once.
    public func hydrateCodeThreadGroupsFromCache() {
        guard let cached = try? store.loadCodeThreadGroups() else { return }
        if cached != codeThreadGroups {
            codeThreadGroups = cached
            codeThreadGroupsVersion &+= 1
            rebuildCodeCatalogIndex()
        }
    }

    public func refreshCodeThreadGroups(force: Bool = false) async {
        if !force,
           let last = lastCodeThreadGroupsRefreshAt,
           Date().timeIntervalSince(last) < 60 {
            return
        }
        if let existing = inFlightCodeThreadGroupsRefreshTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let transport = try await self.codeTransport(local: true)
                let groups = try await transport.listCodeThreadGroups()
                guard !Task.isCancelled else { return }
                self.lastCodeThreadGroupsRefreshAt = Date()
                self.applyCodeThreadGroups(groups)
            } catch SyncError.httpStatus(let status, _) where [404, 501, 503].contains(status) {
                // The server predates groups: keep the cache as it is and back off for the TTL window.
                self.lastCodeThreadGroupsRefreshAt = Date()
            } catch {
                return
            }
        }
        inFlightCodeThreadGroupsRefreshTask = task
        await task.value
        if inFlightCodeThreadGroupsRefreshTask == task {
            inFlightCodeThreadGroupsRefreshTask = nil
        }
    }

    public func createCodeThreadGroup(name: String, initialThreadId: String? = nil) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            let transport = try await codeTransport(local: true)
            let created = try await transport.createCodeThreadGroup(name: trimmed, threadIds: initialThreadId.map { [$0] } ?? [])
            var groups = codeThreadGroups.filter { $0.id != created.id }
            if let initialThreadId {
                groups = groups.map { removing(initialThreadId, from: $0) }
            }
            groups.append(created)
            applyCodeThreadGroups(groups)
            await refreshCodeThreadGroups(force: true)
        } catch {
            showError(L("Couldn't create the group. %@", error.localizedDescription))
        }
    }

    public func renameCodeThreadGroup(id: String, name: String) async {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = codeThreadGroups.firstIndex(where: { $0.id == id }) else { return }
        let previous = codeThreadGroups
        var groups = codeThreadGroups
        groups[index].name = trimmed
        applyCodeThreadGroups(groups)
        do {
            let transport = try await codeTransport(local: true)
            let updated = try await transport.updateCodeThreadGroup(id: id, name: trimmed, sortOrder: nil, collapsed: nil)
            replaceGroup(updated)
        } catch {
            applyCodeThreadGroups(previous)
            showError(L("Couldn't rename the group. %@", error.localizedDescription))
        }
    }

    public func toggleCodeThreadGroupCollapsed(id: String) async {
        guard let index = codeThreadGroups.firstIndex(where: { $0.id == id }) else { return }
        let previous = codeThreadGroups
        var groups = codeThreadGroups
        groups[index].collapsed.toggle()
        let collapsed = groups[index].collapsed
        applyCodeThreadGroups(groups)
        do {
            let transport = try await codeTransport(local: true)
            let updated = try await transport.updateCodeThreadGroup(id: id, name: nil, sortOrder: nil, collapsed: collapsed)
            replaceGroup(updated)
        } catch {
            applyCodeThreadGroups(previous)
            showError(L("Couldn't update the group. %@", error.localizedDescription))
        }
    }

    public func deleteCodeThreadGroup(id: String) async {
        let previous = codeThreadGroups
        applyCodeThreadGroups(codeThreadGroups.filter { $0.id != id })
        do {
            let transport = try await codeTransport(local: true)
            try await transport.deleteCodeThreadGroup(id: id)
        } catch {
            applyCodeThreadGroups(previous)
            showError(L("Couldn't delete the group. %@", error.localizedDescription))
        }
    }

    /// Moves a thread into a group. A thread belongs to one group at most, so it leaves any other group first.
    public func assignCodeThread(_ threadId: String, toGroup groupId: String) async {
        guard codeThreadGroups.contains(where: { $0.id == groupId }) else { return }
        let previous = codeThreadGroups
        let groups = codeThreadGroups.map { group -> CodeThreadGroup in
            if group.id == groupId {
                var moved = group
                if !moved.threadIds.contains(threadId) { moved.threadIds.append(threadId) }
                return moved
            }
            return removing(threadId, from: group)
        }
        applyCodeThreadGroups(groups)
        do {
            let transport = try await codeTransport(local: true)
            let updated = try await transport.assignCodeThreadToGroup(groupId: groupId, threadId: threadId)
            replaceGroup(updated)
            await refreshCodeThreadGroups(force: true)
        } catch {
            applyCodeThreadGroups(previous)
            showError(L("Couldn't move the thread to the group. %@", error.localizedDescription))
        }
    }

    public func removeCodeThread(_ threadId: String, fromGroup groupId: String) async {
        guard let index = codeThreadGroups.firstIndex(where: { $0.id == groupId }) else { return }
        let previous = codeThreadGroups
        var groups = codeThreadGroups
        groups[index] = removing(threadId, from: groups[index])
        applyCodeThreadGroups(groups)
        do {
            let transport = try await codeTransport(local: true)
            let updated = try await transport.removeCodeThreadFromGroup(groupId: groupId, threadId: threadId)
            replaceGroup(updated)
        } catch {
            applyCodeThreadGroups(previous)
            showError(L("Couldn't remove the thread from the group. %@", error.localizedDescription))
        }
    }

    public func codeThreadGroup(for threadId: String) -> CodeThreadGroup? {
        codeThreadGroups.first { $0.threadIds.contains(threadId) }
    }

    /// Whether the thread is busy on its own and needs nothing from the member, for the sidebar's Working section.
    public func isCodeThreadWorking(_ thread: CodeThread) -> Bool {
        let signals = codeThreadSignals(for: thread)
        if signals.hasBrowserHandoff { return false }
        let status = thread.status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return CodeSidebarWorkingClassifier.isWorking(
            thread: thread,
            hasActiveRun: signals.isRunning,
            hasPendingApproval: signals.hasPendingApproval || status == "awaiting_approval",
            hasPendingQuestion: signals.hasPendingQuestion,
            hasError: codeTurnErrorBanner?.threadId == thread.id
        )
    }

    // MARK: Private

    private func removing(_ threadId: String, from group: CodeThreadGroup) -> CodeThreadGroup {
        guard group.threadIds.contains(threadId) else { return group }
        var trimmed = group
        trimmed.threadIds.removeAll { $0 == threadId }
        return trimmed
    }

    private func replaceGroup(_ updated: CodeThreadGroup) {
        var groups = codeThreadGroups
        if let index = groups.firstIndex(where: { $0.id == updated.id }) {
            groups[index] = updated
        } else {
            groups.append(updated)
        }
        applyCodeThreadGroups(groups)
    }

    /// Publishes groups only when they changed and mirrors them into SQLite asynchronously.
    private func applyCodeThreadGroups(_ groups: [CodeThreadGroup]) {
        guard groups != codeThreadGroups else { return }
        codeThreadGroups = groups
        codeThreadGroupsVersion &+= 1
        rebuildCodeCatalogIndex()
        store.replaceCodeThreadGroupsAsync(groups)
    }
}
