import Foundation
import MorphCore

// ENG-7636: sibling repositories attached to a project, the inspector's repo switcher, and sibling worktree sync.
@MainActor
extension MorphAppState {
    /// The sibling repository the git inspector targets, or nil for the primary workspace.
    func selectedCodeRepoId(for projectId: String) -> String? {
        guard let repoId = selectedCodeRepoIdByProject[projectId],
              !repoId.isEmpty, repoId != "primary" else { return nil }
        return repoId
    }

    func selectCodeRepo(_ repoId: String?, for projectId: String, threadId: String?) async {
        let clean = repoId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let clean, !clean.isEmpty, clean != "primary" {
            selectedCodeRepoIdByProject[projectId] = clean
        } else {
            selectedCodeRepoIdByProject.removeValue(forKey: projectId)
        }
        invalidateCodeGitFileDiffs(projectId: projectId)
        await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
    }

    @discardableResult
    func addCodeProjectRepo(projectId: String, path: String, name: String?, defaultBranch: String?) async -> Bool {
        let cleanPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPath.isEmpty else { return false }
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId)).addCodeProjectRepo(
                projectId: projectId,
                path: cleanPath,
                name: name.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyRepoField },
                defaultBranch: defaultBranch.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmptyRepoField }
            )
            applyCodeProjectUpdate(res.project)
            showInfo(L("Added repository %@.", res.repo.name))
            return true
        } catch {
            showError(L("Couldn't add repository. %@", error.localizedDescription))
            return false
        }
    }

    func removeCodeProjectRepo(projectId: String, repoId: String) async {
        do {
            let res = try await codeTransport(local: isLocalCodeProject(projectId))
                .removeCodeProjectRepo(projectId: projectId, repoId: repoId)
            let wasSelected = selectedCodeRepoIdByProject[projectId] == repoId
            if wasSelected {
                selectedCodeRepoIdByProject.removeValue(forKey: projectId)
            }
            applyCodeProjectUpdate(res.project)
            if wasSelected {
                let threadId = codeThreads.first(where: { $0.id == selectedCodeThreadId && $0.projectId == projectId })?.id
                invalidateCodeGitFileDiffs(projectId: projectId)
                await refreshCodeGitStatus(projectId: projectId, threadId: threadId)
            }
        } catch {
            showError(L("Couldn't remove repository. %@", error.localizedDescription))
        }
    }

    func syncCodeThreadWorktrees(threadId: String) async {
        guard let thread = codeThreads.first(where: { $0.id == threadId }) else { return }
        let isLocal = isLocalCodeProject(thread.projectId)
        do {
            let res = try await codeTransport(local: isLocal).syncCodeThreadWorktrees(threadId: threadId)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal, insertIfMissing: false)
            if selectedCodeRepoId(for: thread.projectId) != nil {
                await refreshCodeGitStatus(projectId: thread.projectId, threadId: threadId)
            }
            showInfo(L("Synced %lld sibling worktrees.", res.additionalWorktrees.count))
        } catch {
            showError(L("Couldn't sync worktrees. %@", error.localizedDescription))
        }
    }

    /// Replaces a project in whichever snapshot holds it; the snapshot setters rebuild `codeProjects`.
    private func applyCodeProjectUpdate(_ project: CodeProject) {
        if let local = localCodeState, local.projects.contains(where: { $0.id == project.id }) {
            localCodeState = local.replacingProject(project)
        }
    }
}

private extension String {
    var nilIfEmptyRepoField: String? { isEmpty ? nil : self }
}
