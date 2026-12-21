import Foundation
import MorphCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Portable thread handoff and `morph://new` prefill links (ENG-7637).
/// Safety: a deep link only prefills the new-thread composer. Nothing here sends a message or starts a turn.
@MainActor
extension MorphAppState {
    public func applyNewThreadDeepLink(_ link: MorphNewThreadDeepLink) async {
        dismissNavigationOverlaysForDeepLink()
        codeHandoffSheetThreadId = nil
        appMode = .code
        codeDestination = .threads
        if codeProjects.isEmpty, link.project != nil || link.path != nil {
            await refreshCodeState()
        }
        if let project = matchCodeProject(for: link) {
            startNewCodeThread(projectId: project.id)
        } else {
            startNewCodeThreadHere()
        }
        if let model = link.model { selectedCodeModel = model }
        if let raw = link.effort?.lowercased(), let effort = CodeReasoningEffort(rawValue: raw) {
            selectedCodeEffort = effort
        }
        if link.envMode?.lowercased() == "local" {
            selectedCodeTarget = .local
        }
        if let prompt = link.prompt, !prompt.isEmpty {
            codeComposerText = prompt
            saveCurrentCodeDraft()
            codeComposerFocusRequest &+= 1
        }
    }

    func matchCodeProject(for link: MorphNewThreadDeepLink) -> CodeProject? {
        if let key = link.project {
            if let hit = codeProjects.first(where: { $0.id == key }) { return hit }
            if let hit = codeProjects.first(where: { $0.name.caseInsensitiveCompare(key) == .orderedSame }) { return hit }
        }
        if let path = link.path {
            let wanted = Self.normalizedHandoffPath(path)
            return codeProjects.first { Self.normalizedHandoffPath($0.workspacePath) == wanted }
        }
        return nil
    }

    nonisolated static func normalizedHandoffPath(_ path: String) -> String {
        let expanded = (path as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        return standardized.count > 1 && standardized.hasSuffix("/") ? String(standardized.dropLast()) : standardized
    }

    public func generateCodeThreadHandoff(threadId: String, maxMessages: Int? = nil, note: String? = nil) async -> CodePortableHandoff? {
        do {
            let trimmedNote = note?.trimmingCharacters(in: .whitespacesAndNewlines)
            return try await codeTransport(local: isLocalCodeThread(threadId)).createCodeThreadHandoff(
                threadId: threadId,
                maxMessages: maxMessages,
                title: nil,
                note: (trimmedNote?.isEmpty ?? true) ? nil : trimmedNote
            )
        } catch {
            showError(L("Couldn't create handoff. %@", error.localizedDescription))
            return nil
        }
    }

    /// Creates an idle thread from a handoff summary and puts `prefillPrompt` in its composer for review. Never sends.
    @discardableResult
    public func createCodeThreadFromHandoff(
        projectId: String,
        title: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        executionTarget: CodeExecutionTarget?,
        summaryMarkdown: String
    ) async -> Bool {
        do {
            let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isLocal = isLocalCodeProject(projectId)
            let res = try await codeTransport(local: isLocal).createCodeThreadFromHandoff(
                projectId: projectId,
                title: (trimmedTitle?.isEmpty ?? true) ? nil : trimmedTitle,
                model: model,
                reasoningEffort: reasoningEffort,
                executionTarget: executionTarget,
                summaryMarkdown: summaryMarkdown,
                titleStyle: codeTitleStyle,
                titleFormat: codeTitleFormat
            )
            if !res.prefillPrompt.isEmpty {
                storeCodeDraft(
                    CodeComposerDraft(text: res.prefillPrompt),
                    forKey: CodeComposerDraftKey.thread(res.thread.id)
                )
            }
            if !codeThreads.contains(where: { $0.id == res.thread.id }) {
                codeThreads.insert(res.thread, at: 0)
            }
            if isLocal {
                localThreadIds.insert(res.thread.id)
            }
            await refreshCodeState()
            if !codeThreads.contains(where: { $0.id == res.thread.id }) {
                codeThreads.insert(res.thread, at: 0)
            }
            if isLocal {
                localThreadIds.insert(res.thread.id)
            }
            appMode = .code
            await selectCodeThread(res.thread)
            if selectedCodeThreadId == res.thread.id {
                if codeComposerText.isEmpty && !res.prefillPrompt.isEmpty {
                    codeComposerText = res.prefillPrompt
                    saveCurrentCodeDraft()
                }
                codeComposerFocusRequest &+= 1
            }
            codeHandoffSheetThreadId = nil
            showInfo(L("Handoff thread created. Review the draft before sending."))
            return true
        } catch {
            showError(L("Couldn't create handoff thread. %@", error.localizedDescription))
            return false
        }
    }

    public func copyHandoffText(_ text: String, notice: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
        showInfo(notice)
    }
}
