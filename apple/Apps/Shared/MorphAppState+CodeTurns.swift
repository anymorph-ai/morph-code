import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
#else
import UIKit
import UserNotifications
#endif

extension MorphAppState {
    func attachCodeImages(_ picked: [MorphPickedImage]) {
        guard !picked.isEmpty else { return }
        let targetDraftKey = currentCodeDraftKey
        codeComposerProcessingImages += picked.count
        Task {
            var unreadable: [String] = []
            for item in picked {
                let result = await Task.detached(priority: .userInitiated) { Self.readCodeImage(item) }.value
                codeComposerProcessingImages -= 1
                switch result {
                case .success(let attachment):
                    appendCodeAttachment(attachment, toDraftKey: targetDraftKey)
                case .failure(let failure):
                    unreadable.append(failure.name)
                }
            }
            if !unreadable.isEmpty {
                let names = unreadable.map { "‘\($0)’" }.joined(separator: ", ")
                showError(L("Couldn't attach image: %@. Make sure it's a valid image file such as PNG, JPEG, or HEIC.", names))
            }
        }
    }

    struct CodeImageReadFailure: Error {
        let name: String
    }

    nonisolated static func readCodeImage(_ item: MorphPickedImage) -> Result<CodeImageAttachment, CodeImageReadFailure> {
        let data: Data?
        let originalName: String?
        switch item {
        case .file(let url):
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            data = try? Data(contentsOf: url)
            originalName = url.lastPathComponent
        case .data(let bytes, let name):
            data = bytes
            originalName = name
        }
        guard let data, let image = try? CodeImageNormalizer.normalize(data) else {
            return .failure(CodeImageReadFailure(name: originalName ?? L("Image")))
        }
        return .success(CodeImageAttachment(
            id: UUID().uuidString,
            name: CodeImageNormalizer.fileName(original: originalName, fileExtension: image.fileExtension),
            mimeType: image.mimeType,
            dataBase64: image.data.base64EncodedString()
        ))
    }

    public func removeCodeAttachment(id: String) {
        codeComposerAttachments.removeAll { $0.id == id }
        saveCurrentCodeDraft()
    }

    /// Optimistic submit state committed synchronously on frame 0 before any async network hop.
    enum CodePreparedPromptSubmission {
        case followUp(
            thread: CodeThread,
            mode: CodeFollowUpMode,
            prompt: String,
            attachments: [CodeImageAttachment],
            previousComposerText: String,
            previousThread: CodeThread?,
            pendingInputId: String?
        )
        case existingThread(
            thread: CodeThread,
            run: CodeLiveRun,
            rawPrompt: String,
            prompt: String,
            attachments: [CodeImageAttachment],
            model: String,
            accessMode: CodeAccessMode,
            effort: CodeReasoningEffort
        )
        case newDraft(
            draft: CodeNewThreadDraft,
            run: CodeLiveRun,
            rawPrompt: String,
            prompt: String,
            attachments: [CodeImageAttachment],
            model: String,
            accessMode: CodeAccessMode,
            effort: CodeReasoningEffort
        )
    }

    /// Commits composer clearing and optimistic run/queue UI synchronously on the submit frame so the prompt
    /// and scroll transition start together with zero async MainActor hop.
    func beginCodePromptSubmit(mode: CodeFollowUpMode? = nil) -> CodePreparedPromptSubmission? {
        let rawPrompt = codeComposerText.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = codeComposerAttachments
        guard !rawPrompt.isEmpty || !pendingAttachments.isEmpty else { return nil }
        // An image still being read would be left behind; the send button waits for it.
        guard codeComposerProcessingImages == 0 else { return nil }
        let prompt = rawPrompt.isEmpty ? L("Please analyze the attached image.") : rawPrompt
        if !rawPrompt.isEmpty {
            recordCodePromptHistory(rawPrompt)
        }

        let requestedModel = selectedCodeModel
        let requestedAccess = selectedCodeAccessMode
        let requestedEffort = selectedCodeEffort

        if let open = selectedCodeThread {
            if codeLiveRuns[open.id] != nil {
                let resolvedMode = mode ?? codeFollowUpMode
                let previousComposerText = codeComposerText
                let previousThread = codeThreads.first(where: { $0.id == open.id })
                let isLocal = isLocalCodeThread(open.id)
                clearSentCodeComposer()
                let pendingInputId = showOptimisticCodeFollowUp(
                    threadId: open.id,
                    mode: resolvedMode,
                    prompt: prompt,
                    previousThread: previousThread,
                    isLocal: isLocal
                )
                return .followUp(
                    thread: open,
                    mode: resolvedMode,
                    prompt: prompt,
                    attachments: pendingAttachments,
                    previousComposerText: previousComposerText,
                    previousThread: previousThread,
                    pendingInputId: pendingInputId
                )
            }
            clearSentCodeComposer()
            clearOptimisticCodeThreadTriageState(threadId: open.id)
            let createdRun = CodeLiveRun(
                threadId: open.id,
                pendingPrompt: prompt,
                pendingImages: pendingAttachments,
                pendingModel: requestedModel,
                pendingEffort: requestedEffort
            )
            codeLiveRuns[open.id] = createdRun
            return .existingThread(
                thread: open,
                run: createdRun,
                rawPrompt: rawPrompt,
                prompt: prompt,
                attachments: pendingAttachments,
                model: requestedModel,
                accessMode: requestedAccess,
                effort: requestedEffort
            )
        } else if let draft = codeNewThreadDraft {
            guard pendingDraftCodeRun == nil, !isCreatingDraftedThread else { return nil }
            clearSentCodeComposer()
            let draftRun = CodeLiveRun(threadId: "", pendingPrompt: prompt, pendingImages: pendingAttachments)
            pendingDraftCodeRun = draftRun
            return .newDraft(
                draft: draft,
                run: draftRun,
                rawPrompt: rawPrompt,
                prompt: prompt,
                attachments: pendingAttachments,
                model: requestedModel,
                accessMode: requestedAccess,
                effort: requestedEffort
            )
        } else {
            return nil
        }
    }

    /// Completes the network half of a synchronously committed `beginCodePromptSubmit`.
    func finishCodePromptSubmit(_ submission: CodePreparedPromptSubmission) async {
        let thread: CodeThread
        let run: CodeLiveRun
        let rawPrompt: String
        let prompt: String
        let pendingAttachments: [CodeImageAttachment]
        let requestedModel: String
        let requestedAccess: CodeAccessMode
        let requestedEffort: CodeReasoningEffort
        var createdFromDraft: CodeNewThreadDraft?

        switch submission {
        case .followUp(let targetThread, let mode, let followPrompt, let attachments, let previousComposerText, let previousThread, let pendingInputId):
            await dispatchPreparedCodeFollowUp(
                to: targetThread,
                mode: mode,
                prompt: followPrompt,
                attachments: attachments,
                previousComposerText: previousComposerText,
                previousThread: previousThread,
                pendingInputId: pendingInputId
            )
            return
        case .existingThread(let open, let createdRun, let raw, let text, let attachments, let model, let access, let effort):
            thread = open
            run = createdRun
            rawPrompt = raw
            prompt = text
            pendingAttachments = attachments
            requestedModel = model
            requestedAccess = access
            requestedEffort = effort
        case .newDraft(let draft, let draftRun, let raw, let text, let attachments, let model, let access, let effort):
            guard let made = await createDraftedCodeThread(draft) else {
                pendingDraftCodeRun = nil
                if codeComposerText.isEmpty {
                    codeComposerText = raw
                    if codeComposerAttachments.isEmpty {
                        codeComposerAttachments = attachments
                    }
                    saveCurrentCodeDraft()
                }
                return
            }
            createdFromDraft = draft
            thread = made
            draftRun.threadId = thread.id
            codeLiveRuns[thread.id] = draftRun
            pendingDraftCodeRun = nil
            run = draftRun
            rawPrompt = raw
            prompt = text
            pendingAttachments = attachments
            requestedModel = model
            requestedAccess = access
            requestedEffort = effort
        }

        let threadId = thread.id
        let isLocal = isLocalCodeThread(threadId)

        do {
            let transport = try await codeTransport(local: isLocal)
            let images = try await uploadCodeImages(pendingAttachments, for: thread, transport: transport)
            let res = try await transport.sendCodeMessage(
                threadId: threadId,
                prompt: prompt,
                images: images.isEmpty ? nil : images,
                model: requestedModel,
                executionTarget: codeTarget(of: thread),
                accessMode: requestedAccess,
                reasoningEffort: requestedEffort
            )
            run.submittedMessageId = res.userMessage.id
            appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if res.reply == nil {
                followCodeThread(threadId)
                // Let the 300ms upward submit glide finish settling before swapping out the optimistic bubble.
                let remaining = max(0, 0.38 - Date().timeIntervalSince(run.launchedAt))
                if remaining > 0.01 {
                    Task { [weak self, weak run] in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard let self, let run, self.codeLiveRuns[threadId] === run else { return }
                        run.pendingPrompt = nil
                    }
                } else {
                    run.pendingPrompt = nil
                }
                if run.isCancelling {
                    run.isCancelling = false
                    await cancelCodeTurn(threadId: threadId)
                }
            } else {
                run.pendingPrompt = nil
                // The server answered at once: a local action waiting on approval, or a server that waits for turns.
                endCodeRun(threadId)
            }
        } catch {
            endCodeRun(threadId)
            // If this turn failed before any message landed on a freshly drafted thread (e.g. image upload dropped),
            // clean up the empty orphaned "새 작업" thread and return the user to the draft screen with their input intact.
            if let draft = createdFromDraft, (codeMessagesByThread[threadId]?.isEmpty ?? true) {
                let isCurrentlyViewing = selectedCodeThreadId == threadId
                removeDeletedCodeThread(threadId, isLocal: isLocal)
                Task { [weak self] in
                    guard let self else { return }
                    try? await self.codeTransport(local: isLocal).deleteCodeThread(id: threadId)
                }
                if isCurrentlyViewing {
                    codeNewThread = draft
                    selectedCodeThreadId = nil
                    if codeComposerText.isEmpty {
                        codeComposerText = rawPrompt
                        if codeComposerAttachments.isEmpty {
                            codeComposerAttachments = pendingAttachments
                        }
                        saveCurrentCodeDraft()
                    }
                }
            } else if selectedCodeThreadId == threadId, codeComposerText.isEmpty {
                codeComposerText = rawPrompt
                if codeComposerAttachments.isEmpty {
                    codeComposerAttachments = pendingAttachments
                }
            }
            showError(L("Couldn't send task. %@", error.localizedDescription))
        }
    }

    /// Sends the composer's request. While the thread's turn runs it goes into that turn or its queue, by the
    /// follow-up setting unless mode says otherwise.
    public func sendCodePrompt(mode: CodeFollowUpMode? = nil) async {
        guard let submission = beginCodePromptSubmit(mode: mode) else { return }
        await finishCodePromptSubmit(submission)
    }

    /// Uploads images to the thread's workspace in parallel, preserving original order.
    func uploadCodeImages(_ attachments: [CodeImageAttachment], for thread: CodeThread, transport: MorphTransport) async throws -> [CodeImageAttachment] {
        guard !attachments.isEmpty else { return [] }
        let projectId = thread.projectId
        let threadId = thread.id
        return try await withThrowingTaskGroup(of: (Int, CodeImageAttachment).self) { group in
            for (index, image) in attachments.enumerated() {
                group.addTask {
                    guard let base64 = image.dataBase64, !base64.isEmpty else {
                        return (index, image)
                    }
                    let uploaded: CodeUploadResponse
                    do {
                        uploaded = try await transport.uploadCodeFile(
                            projectId: projectId,
                            threadId: threadId,
                            name: image.name,
                            mimeType: image.mimeType,
                            dataBase64: base64
                        )
                    } catch {
                        throw CodeImageUploadError(name: image.name, underlying: error)
                    }
                    let resolved = CodeImageAttachment(
                        id: uploaded.upload.id,
                        path: uploaded.upload.path,
                        name: uploaded.upload.name,
                        mimeType: uploaded.upload.mimeType,
                        dataBase64: base64,
                        url: uploaded.upload.url
                    )
                    return (index, resolved)
                }
            }
            var ordered = Array<CodeImageAttachment?>(repeating: nil, count: attachments.count)
            for try await (index, uploaded) in group {
                ordered[index] = uploaded
            }
            return ordered.compactMap { $0 }
        }
    }

    /// An image the server did not take, which stops its request.
    struct CodeImageUploadError: LocalizedError {
        let name: String
        let underlying: Error

        var errorDescription: String? {
            L("Couldn't upload image “%1$@”. %2$@", name, underlying.localizedDescription)
        }
    }

    /// Sends a request to a thread whose turn runs, into that turn or its queue as mode says, with optimistic UI
    /// and rollback on failure.
    func sendCodeFollowUp(to thread: CodeThread, mode: CodeFollowUpMode, prompt: String, attachments: [CodeImageAttachment]) async {
        let isLocal = isLocalCodeThread(thread.id)
        let composerText = codeComposerText
        let previousThread = codeThreads.first(where: { $0.id == thread.id })
        clearSentCodeComposer()
        let pendingInputId = showOptimisticCodeFollowUp(
            threadId: thread.id,
            mode: mode,
            prompt: prompt,
            previousThread: previousThread,
            isLocal: isLocal
        )
        await dispatchPreparedCodeFollowUp(
            to: thread,
            mode: mode,
            prompt: prompt,
            attachments: attachments,
            previousComposerText: composerText,
            previousThread: previousThread,
            pendingInputId: pendingInputId
        )
    }

    /// Shows a request sent to a running turn before the server answers: a queued one at the end of the queue, a
    /// steered one as the turn's latest entry. Returns the steered entry's id, which the server's echo replaces.
    func showOptimisticCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        previousThread: CodeThread?,
        isLocal: Bool
    ) -> String? {
        switch mode {
        case .queue:
            guard let currentThread = previousThread else { return nil }
            let optimisticItem = CodeQueuedPrompt(
                id: "optimistic-\(UUID().uuidString)",
                prompt: prompt,
                images: nil,
                createdAt: MorphPalette.isoString(from: Date())
            )
            var nextQueue = currentThread.queue ?? []
            nextQueue.append(optimisticItem)
            applyThreadUpdateInMemory(currentThread.withOptimistic(queue: nextQueue), isLocal: isLocal)
            return nil
        case .steer:
            guard let run = codeLiveRuns[threadId] else { return nil }
            let id = "pending-input-\(UUID().uuidString)"
            run.addPendingInput(id: id, content: prompt)
            return id
        }
    }

    /// Dispatches a follow-up request whose composer clear and optimistic queue entry were already committed.
    func dispatchPreparedCodeFollowUp(
        to thread: CodeThread,
        mode: CodeFollowUpMode,
        prompt: String,
        attachments: [CodeImageAttachment],
        previousComposerText: String,
        previousThread: CodeThread?,
        pendingInputId: String?
    ) async {
        let isLocal = isLocalCodeThread(thread.id)
        // The run that shows the steered request, which a later turn would replace.
        let steeredRun = pendingInputId == nil ? nil : codeLiveRuns[thread.id]
        do {
            let transport = try await codeTransport(local: isLocal)
            let images = try await uploadCodeImages(attachments, for: thread, transport: transport)
            let res = try await transport.sendCodeFollowUp(
                threadId: thread.id,
                mode: mode,
                prompt: prompt,
                images: images.isEmpty ? nil : images,
                model: selectedCodeModel,
                executionTarget: isLocal ? .local : selectedCodeTarget,
                accessMode: selectedCodeAccessMode,
                reasoningEffort: selectedCodeEffort
            )
            if let pendingInputId, res.steered != true {
                // The turn had stopped taking input, so the request went to the queue or started its own turn.
                steeredRun?.removePendingInput(id: pendingInputId)
            }
            applyCodeFollowUp(res, threadId: thread.id, isLocal: isLocal)
        } catch {
            if let pendingInputId {
                steeredRun?.removePendingInput(id: pendingInputId)
            }
            if let previousThread {
                applyThreadUpdateInMemory(previousThread, isLocal: isLocal)
            }
            if selectedCodeThreadId == thread.id, codeComposerText.isEmpty {
                codeComposerText = previousComposerText
                if codeComposerAttachments.isEmpty {
                    codeComposerAttachments = attachments
                }
            }
            showError(L("Couldn't send message. %@", error.localizedDescription))
        }
    }

    /// Shows what the server did with a request sent to a running turn. A queued request shows in the thread's
    /// queue. A request that started a turn of its own, because the turn it was meant for had ended, becomes the
    /// thread's next message and its turn is followed.
    func applyCodeFollowUp(_ res: CodeFollowUpResponse, threadId: String, isLocal: Bool) {
        if let thread = res.thread {
            applyThreadUpdateInMemory(thread, isLocal: isLocal)
        }
        guard let userMessage = res.userMessage else { return }
        appendCodeMessages([userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
        guard res.reply == nil else { return }
        endCodeRun(threadId)
        codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId)
        followCodeThread(threadId)
        // The reply of the turn that ended may not have reached this device yet.
        Task { await loadCodeMessages(threadId: threadId) }
    }

    /// Changes a thread's queue on its server with optimistic local update and rollback on failure.
    func changeCodeQueue(
        threadId: String,
        failure: String,
        optimistic: (([CodeQueuedPrompt]) -> [CodeQueuedPrompt])? = nil,
        _ change: (MorphTransport) async throws -> CodeThread
    ) async {
        let isLocal = isLocalCodeThread(threadId)
        let previousThread = codeThreads.first(where: { $0.id == threadId })
        if let optimistic, let current = previousThread {
            let updatedQueue = optimistic(current.queue ?? [])
            applyThreadUpdateInMemory(current.withOptimistic(queue: updatedQueue), isLocal: isLocal)
        }
        do {
            let transport = try await codeTransport(local: isLocal)
            let thread = try await change(transport)
            applyThreadUpdateInMemory(thread, isLocal: isLocal)
        } catch {
            if let previousThread {
                applyThreadUpdateInMemory(previousThread, isLocal: isLocal)
            }
            showError("\(failure) \(error.localizedDescription)")
        }
    }

    public func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        await changeCodeQueue(
            threadId: threadId,
            failure: L("Couldn't edit queued message."),
            optimistic: { queue in
                queue.map { item in
                    item.id == itemId
                        ? CodeQueuedPrompt(id: item.id, prompt: text, images: item.images, createdAt: item.createdAt)
                        : item
                }
            }
        ) {
            try await $0.editCodeQueueItem(threadId: threadId, itemId: itemId, prompt: text)
        }
    }

    public func deleteCodeQueueItem(threadId: String, itemId: String) async {
        await changeCodeQueue(
            threadId: threadId,
            failure: L("Couldn't delete queued message."),
            optimistic: { queue in queue.filter { $0.id != itemId } }
        ) {
            try await $0.deleteCodeQueueItem(threadId: threadId, itemId: itemId)
        }
    }

    /// Moves a queued request one place up (-1) or down (+1).
    public func moveCodeQueueItem(threadId: String, itemId: String, by offset: Int) async {
        var ids = (codeThreads.first { $0.id == threadId }?.queue ?? []).map(\.id)
        guard let from = ids.firstIndex(of: itemId), ids.indices.contains(from + offset) else { return }
        ids.swapAt(from, from + offset)
        let targetIndex = from + offset
        await changeCodeQueue(
            threadId: threadId,
            failure: L("Couldn't reorder queue."),
            optimistic: { queue in
                var copy = queue
                if copy.indices.contains(from), copy.indices.contains(targetIndex) {
                    copy.swapAt(from, targetIndex)
                }
                return copy
            }
        ) {
            try await $0.reorderCodeQueue(threadId: threadId, ids: ids)
        }
    }

    /// Sends a queued request without waiting, with optimistic removal from queue and rollback on failure.
    public func sendCodeQueueItemNow(threadId: String, itemId: String) async {
        let isLocal = isLocalCodeThread(threadId)
        let previousThread = codeThreads.first(where: { $0.id == threadId })
        if let current = previousThread {
            let remaining = (current.queue ?? []).filter { $0.id != itemId }
            applyThreadUpdateInMemory(current.withOptimistic(queue: remaining), isLocal: isLocal)
        }
        do {
            let res = try await codeTransport(local: isLocal).sendCodeQueueItemNow(threadId: threadId, itemId: itemId)
            applyCodeFollowUp(res, threadId: threadId, isLocal: isLocal)
        } catch {
            if let previousThread {
                applyThreadUpdateInMemory(previousThread, isLocal: isLocal)
            }
            showError(L("Couldn't send message. %@", error.localizedDescription))
        }
    }

    /// Edits a request the member sent: the conversation goes back to before it, with the files the turns since
    /// then changed when restoreFiles is set, and the edited request runs from there with the composer's settings.
    public func editCodeMessage(threadId: String, messageId: String, prompt: String, restoreFiles: Bool) async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, codeLiveRuns[threadId] == nil else { return }
        let isLocal = isLocalCodeThread(threadId)
        do {
            let res = try await codeTransport(local: isLocal).rewindCodeThread(
                threadId: threadId,
                messageId: messageId,
                prompt: text,
                restoreFiles: restoreFiles,
                model: selectedCodeModel,
                executionTarget: isLocal ? .local : selectedCodeTarget,
                accessMode: selectedCodeAccessMode,
                reasoningEffort: selectedCodeEffort
            )
            var messages = codeMessagesByThread[threadId] ?? []
            if let edited = messages.firstIndex(where: { $0.id == messageId }) {
                messages.removeSubrange(edited...)
            }
            codeMessagesByThread[threadId] = messages
            appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if res.reply == nil {
                codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId)
                followCodeThread(threadId)
            }
            if let conflicts = res.conflicts, !conflicts.isEmpty {
                showInfo(L("Kept %@ file(s) modified after that point.", conflicts.count))
            }
        } catch {
            showError(L("Couldn't edit request. %@", error.localizedDescription))
        }
    }

    /// Puts back the files the turn behind a reply changed, or brings them back when the message is a revert's
    /// note. The note the server leaves tells the agent on its next request.
    public func revertCodeTurn(threadId: String, messageId: String) async {
        let isLocal = isLocalCodeThread(threadId)
        do {
            let res = try await codeTransport(local: isLocal).revertCodeTurn(threadId: threadId, messageId: messageId)
            appendCodeMessages([res.message], threadId: threadId)
            if let conflicts = res.conflicts, !conflicts.isEmpty {
                showInfo(L("Kept %@ file(s) modified after that point.", conflicts.count))
            }
        } catch let SyncError.httpStatus(code, reason) where code == 409 && reason == "nothing_to_revert" {
            showInfo(L("No changes to revert. Files are already in that state or were modified afterward."))
        } catch let SyncError.httpStatus(code, reason) where code == 409 && reason == "thread_busy" {
            showInfo(L("You can revert after the task finishes."))
        } catch {
            showError(L("Couldn't revert. %@", error.localizedDescription))
        }
    }

    /// Routes all Morph Code requests directly to this Mac's local `morphcode` daemon.
    func codeTransport(local: Bool = true) async throws -> MorphTransport {
        if let bridge = await localBridgeTransport(startIfNeeded: true) {
            return bridge
        }
        throw LocalBridgeUnavailable()
    }

    func macWorkspaceTransport(startIfNeeded: Bool) async -> MorphTransport? {
        await localBridgeTransport(startIfNeeded: startIfNeeded)
    }

    /// Follows a running turn on its thread's stream until the turn ends.
    func followCodeThread(_ threadId: String) {
        guard codeStreamTasks[threadId] == nil else { return }
        codeStreamTasks[threadId] = Task { [weak self] in
            var retries = 0
            while !Task.isCancelled, let self, self.codeLiveRuns[threadId] != nil {
                if let transport = try? await self.codeTransport(local: true) {
                    for await event in transport.streamCodeThread(threadId: threadId) {
                        retries = 0
                        self.handleCodeStreamEvent(event, threadId: threadId)
                    }
                }
                retries += 1
                try? await Task.sleep(for: .milliseconds(min(16_000, 250 << min(retries, 7))))
            }
        }
    }

    func handleCodeStreamEvent(_ event: CodeStreamEvent, threadId: String) {
        guard let run = codeLiveRuns[threadId] else { return }
        let isLocal = isLocalCodeThread(threadId)
        switch event.type {
        case "ready":
            guard let thread = event.thread else { return }
            applyThreadUpdateInMemory(thread, isLocal: isLocal)
            if thread.status != "running" && thread.status != "awaiting_approval" {
                // The turn ended while the stream was away; its reply is already stored.
                endCodeRun(threadId)
                Task {
                    await loadCodeMessages(threadId: threadId)
                    markCodeThreadReadIfViewing(threadId)
                }
            }
        case "done", "error":
            appendCodeMessages([event.message].compactMap { $0 }, threadId: threadId)
            if let thread = event.thread {
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            }
            let resolvedThread = event.thread ?? codeThreads.first(where: { $0.id == threadId })
            let rawThreadTitle = resolvedThread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let threadTitle = (rawThreadTitle.isEmpty || rawThreadTitle == "새 작업" || rawThreadTitle == "New Thread") ? "Morph Code" : rawThreadTitle
            let projectName = resolvedThread.flatMap { th in
                codeProjects.first(where: { $0.id == th.projectId })?.name
            }?.trimmingCharacters(in: .whitespacesAndNewlines)
            if event.type == "error", let errMsg = event.error, !errMsg.isEmpty {
                codeTurnErrorBanner = (threadId: threadId, message: errMsg)
                showError(errMsg)
                let subtitle = [projectName, L("Failed__v2")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                let cleanError = MorphNotificationText.excerpt(errMsg, limit: 160)
                emitCodeNotificationIfBackground(
                    kind: .turnFailed,
                    threadId: threadId,
                    title: threadTitle,
                    subtitle: subtitle,
                    body: cleanError.isEmpty ? L("The task stopped due to an error.") : cleanError
                )
            } else {
                if codeTurnErrorBanner?.threadId == threadId {
                    codeTurnErrorBanner = nil
                }
                let subtitle = [projectName, L("Completed")].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                let cleanSummary = MorphNotificationText.excerpt(event.message?.content ?? "", limit: 160)
                emitCodeNotificationIfBackground(
                    kind: .turnCompleted,
                    threadId: threadId,
                    title: threadTitle,
                    subtitle: subtitle,
                    body: cleanSummary.isEmpty ? L("Response received.") : cleanSummary
                )
            }
            endCodeRun(threadId)
            if event.thread?.status == "running" {
                // The thread's next queued request started as this turn ended; its request is stored already.
                codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId)
                followCodeThread(threadId)
                Task { await loadCodeMessages(threadId: threadId) }
            } else if event.message == nil {
                // `applyThreadUpdateInMemory` already updated `updatedAt`, so `refreshCodeStateQuietly` would skip
                // reloading if the `done`/`error` event omitted the inline message. Fetch explicitly so the final
                // reply never stays missing on screen.
                Task { [weak self] in
                    await self?.loadCodeMessages(threadId: threadId)
                    self?.markCodeThreadReadIfViewing(threadId)
                }
            }
            let readTask = markCodeThreadReadTaskIfViewing(threadId)
            // Files the turn produced show up in the inspector (and refresh Git diff if open).
            // Await the mark-read PATCH first so the refreshed snapshot never reverts `unreadCount` back to 1.
            Task {
                await readTask?.value
                await refreshCodeStateQuietly()
                if isCodeInspectorPresented, let pid = selectedCodeThread?.projectId {
                    await refreshCodeGitStatus(projectId: pid, threadId: selectedCodeThreadId)
                }
            }
        case "token_usage":
            if let usage = event.usage, var thread = codeThreads.first(where: { $0.id == threadId }) {
                thread.usage = usage
                applyMinorThreadUpdateInMemory(thread, isLocal: isLocal)
            }
        case "auto_compacted", "compacted":
            appendCodeMessages([event.message].compactMap { $0 }, threadId: threadId)
            if let thread = event.thread {
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            } else if let usage = event.usage, var thread = codeThreads.first(where: { $0.id == threadId }) {
                thread.usage = usage
                applyMinorThreadUpdateInMemory(thread, isLocal: isLocal)
            }
        case "title":
            if let thread = event.thread {
                applyMinorThreadUpdateInMemory(thread, isLocal: isLocal)
            }
        case "queue":
            // A queue change persists so a reload keeps the latest queue.
            if let thread = event.thread {
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            }
        case "gone":
            removeDeletedCodeThread(threadId, isLocal: isLocal)
            showInfo(L("Thread was deleted on another device."))
        default:
            run.apply(event)
            if event.type == "approval_required", let apr = event.approval {
                let thread = codeThreads.first(where: { $0.id == threadId })
                let rawTitle = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let threadTitle = (rawTitle.isEmpty || rawTitle == "새 작업" || rawTitle == "New Thread") ? "Morph Code" : rawTitle
                let projectName = thread.flatMap { th in codeProjects.first(where: { $0.id == th.projectId })?.name }
                let subtitle = [projectName, threadTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
                let primary = MorphNotificationText.cleanInline(apr.title, limit: 80)
                let detail = MorphNotificationText.excerpt(apr.summary ?? "", limit: 120)
                let bodyText: String
                if !primary.isEmpty && !detail.isEmpty && primary.lowercased() != detail.lowercased() {
                    bodyText = "\(primary)\n\(detail)"
                } else {
                    bodyText = primary.isEmpty ? (detail.isEmpty ? L("Agent is waiting for approval.") : detail) : primary
                }
                emitCodeNotificationIfBackground(
                    kind: .approvalRequired,
                    threadId: threadId,
                    title: L("Approval required"),
                    subtitle: subtitle,
                    body: bodyText
                )
            } else if event.type == "question_required", let q = event.question {
                let thread = codeThreads.first(where: { $0.id == threadId })
                let rawTitle = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let threadTitle = (rawTitle.isEmpty || rawTitle == "새 작업" || rawTitle == "New Thread") ? "Morph Code" : rawTitle
                let projectName = thread.flatMap { th in codeProjects.first(where: { $0.id == th.projectId })?.name }
                let subtitle = [projectName, threadTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
                let primary = MorphNotificationText.cleanInline(q.title ?? "", limit: 80)
                let detail = MorphNotificationText.excerpt(q.message ?? "", limit: 120)
                let bodyText: String
                if !primary.isEmpty && !detail.isEmpty && primary.lowercased() != detail.lowercased() {
                    bodyText = "\(primary)\n\(detail)"
                } else {
                    bodyText = primary.isEmpty ? (detail.isEmpty ? L("Agent is waiting for your reply.") : detail) : primary
                }
                emitCodeNotificationIfBackground(
                    kind: .questionRequired,
                    threadId: threadId,
                    title: L("Reply Needed"),
                    subtitle: subtitle,
                    body: bodyText
                )
            }
        }
    }

    /// Stops following a thread's turn here. The turn itself keeps running in the local daemon unless cancelled.
    func endCodeRun(_ threadId: String) {
        codeLiveRuns[threadId] = nil
        codeStreamTasks.removeValue(forKey: threadId)?.cancel()
    }

    /// Follows every running turn reported by the local daemon that this window is not already streaming.
    func attachRunningCodeThreads() {
        for thread in codeThreads where codeLiveRuns[thread.id] == nil && thread.status == "running" {
            codeLiveRuns[thread.id] = CodeLiveRun(threadId: thread.id, startedAt: MorphPalette.parseDate(thread.updatedAt) ?? Date())
            followCodeThread(thread.id)
        }
    }

    /// Reconciles stale `codeLiveRuns` against refreshed `thread.status`.
    func reconcileStaleCodeLiveRuns() {
        for tid in Array(codeLiveRuns.keys) {
            guard let thread = codeThreads.first(where: { $0.id == tid }) else { continue }
            if thread.status != "running" && thread.status != "awaiting_approval", codeLiveRuns[tid]?.pendingPrompt == nil {
                endCodeRun(tid)
                Task { [weak self] in
                    await self?.loadCodeMessages(threadId: tid)
                    self?.markCodeThreadReadIfViewing(tid)
                }
            }
        }
    }

    /// Subscribes to the local daemon's `/v1/code/events` SSE feed so workspace updates, scheduled runs,
    /// approvals, and CLI changes reflect automatically without manual refresh.
    func startLocalBridgeObserver() {
        guard localBridgeTask == nil else { return }
        localBridgeTask = Task { [weak self] in
            var coalesceTask: Task<Void, Never>?
            defer { coalesceTask?.cancel() }
            while !Task.isCancelled, let self {
                if let transport = await self.localBridgeTransport(startIfNeeded: false) {
                    do {
                        for try await rawEvent in transport.streamCodeEvents() {
                            if Task.isCancelled { break }
                            let trimmed = rawEvent.trimmingCharacters(in: .whitespacesAndNewlines)
                            let lower = trimmed.lowercased()
                            guard !trimmed.isEmpty,
                                  lower != "ping",
                                  lower != "keepalive",
                                  lower != "ready",
                                  !(trimmed.hasPrefix("{\"ok\":true") && trimmed.count < 32)
                            else { continue }
                            coalesceTask?.cancel()
                            coalesceTask = Task { [weak self] in
                                try? await Task.sleep(for: .milliseconds(250))
                                guard !Task.isCancelled, let self else { return }
                                await self.refreshCodeStateQuietly()
                            }
                        }
                    } catch {
                        // Stream closed or daemon restarted; retry below.
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
            self?.localBridgeTask = nil
        }
    }

    /// Adds messages the server stored to a thread's conversation, once each, and keeps the cache in step.
    func appendCodeMessages(_ messages: [CodeMessage], threadId: String) {
        var current = codeMessagesByThread[threadId] ?? []
        for message in messages where !current.contains(where: { $0.id == message.id }) {
            current.append(message)
        }
        codeMessagesByThread[threadId] = current
        store.cacheCodeMessagesAsync(current, threadId: threadId)
        if let thread = codeThreads.first(where: { $0.id == threadId }) {
            store.indexCodeMessagesAsync(threadId: threadId, projectId: thread.projectId, threadTitle: thread.title, messages: current)
        }
    }

    /// Clears a thread's unread mark when the member is looking at it: the selected thread on screen (or an open
    /// secondary thread window when `allowBoundWindow` is true), with the app in front, unless the member just
    /// marked it unread.
    public func markCodeThreadReadIfViewing(_ threadId: String, allowBoundWindow: Bool = false) {
        _ = markCodeThreadReadTaskIfViewing(threadId, allowBoundWindow: allowBoundWindow)
    }

    @discardableResult
    func markCodeThreadReadTaskIfViewing(_ threadId: String, allowBoundWindow: Bool = false) -> Task<Void, Never>? {
        let visible = allowBoundWindow || (isCodeThreadOnScreen && selectedCodeThread?.id == threadId)
        guard visible, isAppActive, keptUnreadThreadId != threadId,
              var thread = codeThreads.first(where: { $0.id == threadId }), thread.unreadCount > 0 else { return nil }
        let isLocal = isLocalCodeThread(threadId)
        pendingReadThreadIds.insert(threadId)
        thread.unreadCount = 0
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        return Task { [weak self] in
            defer { self?.pendingReadThreadIds.remove(threadId) }
            guard let self else { return }
            try? await self.codeTransport(local: isLocal).markCodeThreadRead(threadId: threadId)
        }
    }

    var isAppActive: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    #if os(macOS)
    /// Keeps the Dock icon's badge on the number of threads that want the member, with the window open or not.
    public func showCodeAttentionInDock() {
        guard !isShowingCodeAttentionInDock else { return }
        isShowingCodeAttentionInDock = true
        updateCodeAttentionBadge()
    }

    func updateCodeAttentionBadge() {
        withObservationTracking {
            let count = codeAttentionCount
            NSApp.dockTile.badgeLabel = count > 0 ? L("%@", count) : nil
        } onChange: {
            Task { @MainActor [weak self] in
                self?.updateCodeAttentionBadge()
            }
        }
    }
    #endif

    /// Asks the thread's server to stop the turn. Marks the run cancelling on frame 1 so the UI responds
    /// immediately while the server cancels the provider session and emits the final stopped message.
    public func cancelCodeTurn(threadId: String? = nil) async {
        let resolvedId = threadId ?? selectedCodeThread?.id ?? ""
        if resolvedId.isEmpty {
            pendingDraftCodeRun?.isCancelling = true
            return
        }
        let tid = resolvedId
        if let run = codeLiveRuns[tid] {
            if run.isCancelling { return }
            run.isCancelling = true
        }
        do {
            try await codeTransport(local: isLocalCodeThread(tid)).cancelCodeThread(threadId: tid)
            // Safety net: if the SSE stream disconnected mid-cancel and didn't deliver `done`, sync cleanly.
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(2.5))
                guard let self, self.codeLiveRuns[tid]?.isCancelling == true else { return }
                await self.refreshCodeStateQuietly()
                await self.loadCodeMessages(threadId: tid)
                if let th = self.codeThreads.first(where: { $0.id == tid }), th.status != "running" {
                    self.endCodeRun(tid)
                }
            }
        } catch {
            codeLiveRuns[tid]?.isCancelling = false
            showError(L("Couldn't stop task. %@", error.localizedDescription))
        }
    }

    #if os(macOS)
    /// Ensures the local `morphcode bridge` daemon is running.
    func ensureLocalBridgeReady(startIfNeeded: Bool = true) async -> URL? {
        let listen = MacBridgeAgent.activeListenAddress
        let baseURL = URL(string: "http://\(listen)")!
        if startIfNeeded, !hasSyncedBundledBridgeThisLaunch, !MacBridgeAgent.hasCustomRuntimeOverride {
            hasSyncedBundledBridgeThisLaunch = true
            let upgraded = await Self.syncBundledBridgeIfNeeded(baseURL: baseURL)
            if upgraded {
                lastLocalBridgeVerifiedAt = nil
                localBridgeHealth = nil
            }
        }
        if localBridgeOnline, let verifiedAt = lastLocalBridgeVerifiedAt, Date().timeIntervalSince(verifiedAt) < 5 {
            return baseURL
        }
        var health = URLRequest(url: baseURL.appendingPathComponent("health"))
        health.timeoutInterval = 1.5
        if await Self.bridgeAnswers(health) {
            assignIfChanged(\.localBridgeOnline, true)
            lastLocalBridgeVerifiedAt = Date()
            return baseURL
        }
        lastLocalBridgeVerifiedAt = nil
        guard startIfNeeded else {
            localBridgeOnline = false
            return nil
        }
        let start = localBridgeStart ?? Task { await Self.startLocalBridge(health: health) }
        localBridgeStart = start
        let started = await start.value
        if localBridgeStart == start {
            localBridgeStart = nil
        }
        localBridgeOnline = started
        return started ? baseURL : nil
    }

    /// Starts this Mac's bridge and waits up to 4 s for it to answer. The bridge runs as a launchd agent, so it and
    /// the turns it runs keep going after the app quits, and launchd starts it again at login or if it stops. The
    /// app installs the agent where it is missing. A bridge this app ran beside the agent's would hold the port while
    /// launchd's own fails to listen every 10 s, and would keep running an old binary after the agent's is replaced.
    /// A Mac where the agent cannot be loaded runs the bridge as this app's process.
    static func startLocalBridge(health: URLRequest) async -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let process = Process()
        let useDirectProcess = MacBridgeAgent.hasCustomRuntimeOverride
            || !MacBridgeAgent.isStableBundleLocation(Bundle.main.bundleURL, home: home)
        if !useDirectProcess, await installBridgeAgent(home: home) {
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["kickstart", "gui/\(getuid())/\(MacBridgeAgent.label)"]
        } else {
            let bundled = MacBridgeAgent.bundledBinaryPath(bundleURL: Bundle.main.bundleURL)
            let binPath = FileManager.default.isExecutableFile(atPath: bundled)
                ? bundled
                : bridgeBinary(home: home)
            guard let binPath else {
                return false
            }
            let dataDir = MacBridgeAgent.activeDataDir(home: home).path
            process.executableURL = URL(fileURLWithPath: binPath)
            process.arguments = ["bridge", "--listen", MacBridgeAgent.activeListenAddress, "--data-dir", dataDir]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        // A bridge that just started answers in well under a second. One that hangs never does, so each check gives
        // up quickly and the wait has a fixed end.
        var poll = health
        poll.timeoutInterval = 0.5
        let deadline = Date().addingTimeInterval(4)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return false }
            if await bridgeAnswers(poll) {
                return true
            }
        }
        return false
    }

    /// The bundled `morphcode` helper inside an installed `Morph.app`, when present and executable.
    private static func stableBundledBridgeBinary(home: URL) -> String? {
        let bundleURL = Bundle.main.bundleURL
        guard MacBridgeAgent.isStableBundleLocation(bundleURL, home: home) else { return nil }
        let bundled = MacBridgeAgent.bundledBinaryPath(bundleURL: bundleURL)
        return FileManager.default.isExecutableFile(atPath: bundled) ? bundled : nil
    }

    /// The morphcode command on this Mac, preferring the bundled helper inside an installed `Morph.app`.
    private static func bridgeBinary(home: URL) -> String? {
        MacBridgeAgent.binaryCandidates(home: home, bundleURL: Bundle.main.bundleURL)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Upgrades and gracefully restarts the launchd bridge when this installed `Morph.app` contains a newer
    /// bundled `morphcode` binary after an app update. Returns true if restarted.
    private static func syncBundledBridgeIfNeeded(baseURL: URL) async -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let bundled = stableBundledBridgeBinary(home: home) else { return false }

        let plist = MacBridgeAgent.plistURL(home: home)
        let existingProgram = (try? Data(contentsOf: plist)).flatMap { MacBridgeAgent.installedProgram(plist: $0) }
        let currentStamp = MacBridgeAgent.binaryStamp(atPath: bundled)
        let stampURL = MacBridgeAgent.bundledStampURL(home: home)
        let storedStamp = (try? String(contentsOf: stampURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard MacBridgeAgent.shouldUpgradeBundledBridge(
            existingProgram: existingProgram,
            bundledBinary: bundled,
            currentStamp: currentStamp,
            storedStamp: storedStamp
        ) else {
            return false
        }

        let domain = "gui/\(getuid())"
        let path = MacBridgeAgent.searchPath(shellPath: await loginShellPath(), binaryPath: bundled, home: home)
        do {
            let data = try MacBridgeAgent.plistData(binaryPath: bundled, path: path, home: home)
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: MacBridgeAgent.activeDataDir(home: home), withIntermediateDirectories: true)
            try data.write(to: plist, options: .atomic)
        } catch {
            return false
        }

        // Gracefully reload the launchd agent (`bootout` sends SIGTERM so morphcode pauses active turns and resumes
        // them cleanly once the new binary starts).
        _ = await runTool("/bin/launchctl", ["bootout", "\(domain)/\(MacBridgeAgent.label)"])
        try? await Task.sleep(for: .milliseconds(300))
        let bootstrapped = await runTool("/bin/launchctl", ["bootstrap", domain, plist.path]) == 0
        if !bootstrapped {
            _ = await runTool("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(MacBridgeAgent.label)"])
        } else {
            _ = await runTool("/bin/launchctl", ["kickstart", "\(domain)/\(MacBridgeAgent.label)"])
        }

        var poll = URLRequest(url: baseURL.appendingPathComponent("health"))
        poll.timeoutInterval = 0.5
        let deadline = Date().addingTimeInterval(5)
        while !Task.isCancelled, Date() < deadline {
            if await bridgeAnswers(poll) {
                if let currentStamp {
                    try? (currentStamp + "\n").write(to: stampURL, atomically: true, encoding: .utf8)
                }
                return true
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// Makes sure the bridge's launchd agent is installed and loaded, and reports whether it is. An agent already
    /// there is kept as it is, unless the program it runs is gone or an installed `Morph.app` bundles a newer helper.
    private static func installBridgeAgent(home: URL) async -> Bool {
        let plist = MacBridgeAgent.plistURL(home: home)
        let domain = "gui/\(getuid())"
        let bundled = stableBundledBridgeBinary(home: home)
        if let existing = try? Data(contentsOf: plist) {
            let program = MacBridgeAgent.installedProgram(plist: existing)
            let keepExisting = program.map { existingPath in
                FileManager.default.isExecutableFile(atPath: existingPath)
                    && (bundled == nil || existingPath == bundled)
            } ?? (bundled == nil)
            if keepExisting {
                // launchd loads the agent at login; one installed since needs loading. A loaded one refuses, which is fine.
                _ = await runTool("/bin/launchctl", ["bootstrap", domain, plist.path])
                return true
            }
            guard bridgeBinary(home: home) != nil else { return true }
            _ = await runTool("/bin/launchctl", ["bootout", "\(domain)/\(MacBridgeAgent.label)"])
        }
        guard let binPath = bridgeBinary(home: home) else { return false }
        let path = MacBridgeAgent.searchPath(shellPath: await loginShellPath(), binaryPath: binPath, home: home)
        do {
            let data = try MacBridgeAgent.plistData(binaryPath: binPath, path: path, home: home)
            try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: MacBridgeAgent.activeDataDir(home: home), withIntermediateDirectories: true)
            try data.write(to: plist, options: .atomic)
        } catch {
            return false
        }
        if await runTool("/bin/launchctl", ["bootstrap", domain, plist.path]) == 0 {
            if let bundled, binPath == bundled, let stamp = MacBridgeAgent.binaryStamp(atPath: bundled) {
                try? (stamp + "\n").write(to: MacBridgeAgent.bundledStampURL(home: home), atomically: true, encoding: .utf8)
            }
            return true
        }
        if await runTool("/bin/launchctl", ["print", "\(domain)/\(MacBridgeAgent.label)"]) == 0 {
            return true
        }
        // launchd would not take the agent; this app runs the bridge itself, as before there was one.
        try? FileManager.default.removeItem(at: plist)
        return false
    }

    /// The PATH the member's terminal has, read from their login shell, or nil when it does not answer in 3 s.
    private static func loginShellPath() async -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        return await Task.detached { () -> String? in
            let output = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = ["-ilc", "printf '\\n__MORPH_PATH__%s' \"$PATH\""]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            let deadline = Date().addingTimeInterval(3)
            while process.isRunning, Date() < deadline {
                usleep(50_000)
            }
            if process.isRunning {
                process.terminate()
                return nil
            }
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            guard let range = text.range(of: "__MORPH_PATH__", options: .backwards) else { return nil }
            let path = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return path.isEmpty ? nil : path
        }.value
    }

    /// Runs a command line tool to its end and returns its exit status, or -1 when it does not start.
    private static func runTool(_ path: String, _ arguments: [String]) async -> Int32 {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return -1 }
            process.waitUntilExit()
            return process.terminationStatus
        }.value
    }

    static func bridgeAnswers(_ health: URLRequest) async -> Bool {
        guard let (_, response) = try? await localBridgeHealthSession.data(for: health) else { return false }
        return (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? false
    }

    func localBridgeTransport(startIfNeeded: Bool) async -> URLSessionMorphTransport? {
        guard let base = await ensureLocalBridgeReady(startIfNeeded: startIfNeeded) else { return nil }
        return URLSessionMorphTransport(
            baseURL: base,
            token: Self.localBridgeToken(),
            memberId: memberId,
            session: Self.codeRPCSession,
            streamSession: Self.codeStreamSession
        )
    }

    /// The token the bridge keeps in its data folder, readable by this Mac user only. A bridge from before
    /// tokens keeps none and takes requests without one.
    static func localBridgeToken() -> String? {
        let dataDir = MacBridgeAgent.activeDataDir(home: FileManager.default.homeDirectoryForCurrentUser)
        let saved = try? String(contentsOf: dataDir.appendingPathComponent("bridge-token"), encoding: .utf8)
        let token = saved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    /// Fetches `/v1/code/state` directly from this Mac's local daemon (`127.0.0.1:4411`).
    func fetchThisMacBridgeStateIfAvailable() async -> MorphCodeStateSnapshot? {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else { return nil }
        do {
            return try await transport.fetchCodeState()
        } catch SyncError.httpStatus(401, _) {
            showError("The local morphcode daemon rejected the connection. Restart the daemon in Settings.")
            return nil
        } catch {
            return nil
        }
    }

    func fetchLocalCodeStateIfAvailable() async -> MorphCodeStateSnapshot? {
        await fetchThisMacBridgeStateIfAvailable()
    }

    static func systemMacDeviceName() -> String {
        let raw = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? L("Local Mac") : trimmed
    }
    #endif
}
