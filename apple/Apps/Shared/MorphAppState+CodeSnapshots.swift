import Foundation
import MorphCore

/// Named workspace snapshots of a thread's working folder (ENG-7638).
@MainActor
extension MorphAppState {
    private func snapshotTransport(threadId: String) async throws -> MorphTransport {
        let projectId = codeThread(id: threadId)?.projectId
        return try await codeTransport(local: projectId.map(isLocalCodeProject) ?? true)
    }

    public func refreshCodeWorkspaceSnapshots(threadId: String) async {
        do {
            let list = try await snapshotTransport(threadId: threadId).listCodeWorkspaceSnapshots(threadId: threadId)
            guard !Task.isCancelled else { return }
            codeSnapshotsByThread[threadId] = list
        } catch SyncError.httpStatus(let status, _) where [404, 501].contains(status) {
            codeSnapshotsByThread[threadId] = []
        } catch {
            showError(error.localizedDescription)
        }
    }

    @discardableResult
    public func createCodeWorkspaceSnapshot(threadId: String, title: String, note: String?) async -> Bool {
        let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let snapshot = try await snapshotTransport(threadId: threadId).createCodeWorkspaceSnapshot(
                threadId: threadId,
                title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                note: trimmedNote?.isEmpty == false ? trimmedNote : nil
            )
            codeSnapshotsByThread[threadId, default: []].removeAll { $0.id == snapshot.id }
            codeSnapshotsByThread[threadId, default: []].insert(snapshot, at: 0)
            showInfo(L("Snapshot saved."))
            return true
        } catch {
            showError(error.localizedDescription)
            return false
        }
    }

    public func loadCodeWorkspaceSnapshotDiff(threadId: String, snapshotId: String) async -> CodeWorkspaceSnapshotDiff? {
        do {
            return try await snapshotTransport(threadId: threadId)
                .getCodeWorkspaceSnapshotDiff(threadId: threadId, snapshotId: snapshotId)
        } catch {
            showError(error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    public func restoreCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async -> CodeWorkspaceSnapshotRestoreResult? {
        do {
            let result = try await snapshotTransport(threadId: threadId)
                .restoreCodeWorkspaceSnapshot(threadId: threadId, snapshotId: snapshotId)
            await refreshCodeWorkspaceSnapshots(threadId: threadId)
            if let projectId = codeThread(id: threadId)?.projectId {
                await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
            }
            if result.unchanged {
                showInfo(L("The workspace already matches this snapshot."))
            } else if result.backupSnapshot != nil {
                showInfo(L("Restored %@ files. A backup snapshot was saved first.", result.restored.count))
            } else {
                showInfo(L("Restored %@ files.", result.restored.count))
            }
            if let conflicts = result.conflicts, !conflicts.isEmpty {
                showError(L("%@ files changed during restore and were left as they are.", conflicts.count))
            }
            return result
        } catch SyncError.httpStatus(409, _) {
            showError(L("This thread is busy. Restore the snapshot after the current turn ends."))
            return nil
        } catch {
            showError(error.localizedDescription)
            return nil
        }
    }

    public func deleteCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async {
        do {
            try await snapshotTransport(threadId: threadId)
                .deleteCodeWorkspaceSnapshot(threadId: threadId, snapshotId: snapshotId)
            codeSnapshotsByThread[threadId]?.removeAll { $0.id == snapshotId }
        } catch {
            showError(error.localizedDescription)
        }
    }
}
