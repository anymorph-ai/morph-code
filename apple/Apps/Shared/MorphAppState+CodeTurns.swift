import Foundation
import Observation
import os
import MorphCore
#if os(macOS)
import AppKit
import SystemConfiguration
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
            quotes: [CodeQuote],
            references: [CodeContextReference],
            inputSource: VoiceInputSource?,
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
            quotes: [CodeQuote],
            references: [CodeContextReference],
            inputSource: VoiceInputSource?,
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
            quotes: [CodeQuote],
            references: [CodeContextReference],
            inputSource: VoiceInputSource?,
            model: String,
            accessMode: CodeAccessMode,
            effort: CodeReasoningEffort
        )
    }

    /// The request sent with nothing typed: references alone ask the agent to look at them, otherwise as
    /// `codeRequestPrompt(_:quotes:)` words it for quotes or images.
    static func codeRequestPrompt(
        _ typed: String,
        quotes: [CodeQuote],
        references: [CodeContextReference],
        hasAttachments: Bool
    ) -> String {
        if typed.isEmpty, quotes.isEmpty, !hasAttachments, !references.isEmpty {
            return L("Look into the referenced context.")
        }
        return codeRequestPrompt(typed, quotes: quotes)
    }

    /// Commits composer clearing and optimistic run/queue UI synchronously on the submit frame so the prompt
    /// and scroll transition start together with zero async MainActor hop.
    func beginCodePromptSubmit(mode: CodeFollowUpMode? = nil) -> CodePreparedPromptSubmission? {
        let inputSnapshot = unobservedCodeComposerInput
        guard !inputSnapshot.isMissingRequiredText else { return nil }
        let rawPrompt = inputSnapshot.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingAttachments = codeComposerAttachments
        let pendingQuotes = CodeQuote.sanitized(codeComposerQuotes)
        let pendingReferences = CodeContextReference.sanitized(codeComposerReferences)
        let pendingInputSource: VoiceInputSource? = (codeComposerVoiceDictated && !rawPrompt.isEmpty) ? .voice : nil
        guard !rawPrompt.isEmpty || !pendingAttachments.isEmpty || !pendingQuotes.isEmpty || !pendingReferences.isEmpty else {
            return nil
        }
        // An image still being read would be left behind; the send button waits for it.
        guard codeComposerProcessingImages == 0 else { return nil }
        let project = selectedCodeThread?.projectId ?? codeNewThreadDraft?.projectId
        let prompt = Self.codeRequestPrompt(
            rawPrompt,
            quotes: pendingQuotes,
            references: pendingReferences,
            hasAttachments: !pendingAttachments.isEmpty
        )
        if !rawPrompt.isEmpty {
            recordCodePromptHistory(rawPrompt)
        }

        let requestedModel = selectedCodeModel
        let requestedAccess = selectedCodeAccessMode
        let requestedEffort = selectedCodeEffort
        rememberCodeDefaultModel(requestedModel)
        rememberCodeDefaultEffort(requestedEffort, for: requestedModel)

        if let open = selectedCodeThread {
            if codeLiveRuns[open.id] != nil {
                let resolvedMode = mode ?? codeFollowUpMode
                let previousComposerText = unobservedCodeComposerPrompt
                let previousThread = codeThread(id: open.id)
                let isLocal = isLocalCodeThread(open.id)
                clearSentCodeComposer()
                clearCodeComposerReferences()
                let pendingInputId = showOptimisticCodeFollowUp(
                    threadId: open.id,
                    mode: resolvedMode,
                    prompt: prompt,
                    quotes: pendingQuotes,
                    model: requestedModel,
                    previousThread: previousThread,
                    isLocal: isLocal
                )
                codeThreadBox(for: open.id).submitScrollTrigger &+= 1
                return .followUp(
                    thread: open,
                    mode: resolvedMode,
                    prompt: prompt,
                    attachments: pendingAttachments,
                    quotes: pendingQuotes,
                    references: pendingReferences,
                    inputSource: pendingInputSource,
                    previousComposerText: previousComposerText,
                    previousThread: previousThread,
                    pendingInputId: pendingInputId
                )
            }
            clearSentCodeComposer()
            clearCodeComposerReferences()
            clearOptimisticCodeThreadTriageState(threadId: open.id)
            let createdRun = CodeLiveRun(
                threadId: open.id,
                pendingPrompt: prompt,
                pendingImages: pendingAttachments,
                pendingQuotes: pendingQuotes,
                pendingModel: requestedModel,
                pendingEffort: requestedEffort
            )
            codeLiveRunIsLocal[open.id] = isLocalCodeThread(open.id)
            codeLiveRuns[open.id] = createdRun
            codeThreadBox(for: open.id).submitScrollTrigger &+= 1
            return .existingThread(
                thread: open,
                run: createdRun,
                rawPrompt: rawPrompt,
                prompt: prompt,
                attachments: pendingAttachments,
                quotes: pendingQuotes,
                references: pendingReferences,
                inputSource: pendingInputSource,
                model: requestedModel,
                accessMode: requestedAccess,
                effort: requestedEffort
            )
        } else if let draft = codeNewThreadDraft {
            guard pendingDraftCodeRun == nil, !isCreatingDraftedThread else { return nil }
            clearSentCodeComposer()
            clearCodeComposerReferences()
            let draftRun = CodeLiveRun(
                threadId: "",
                pendingPrompt: prompt,
                pendingImages: pendingAttachments,
                pendingQuotes: pendingQuotes
            )
            pendingDraftCodeRun = draftRun
            return .newDraft(
                draft: draft,
                run: draftRun,
                rawPrompt: rawPrompt,
                prompt: prompt,
                attachments: pendingAttachments,
                quotes: pendingQuotes,
                references: pendingReferences,
                inputSource: pendingInputSource,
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
        let pendingQuotes: [CodeQuote]
        let pendingReferences: [CodeContextReference]
        let pendingInputSource: VoiceInputSource?
        let requestedModel: String
        let requestedAccess: CodeAccessMode
        let requestedEffort: CodeReasoningEffort
        var createdFromDraft: CodeNewThreadDraft?

        switch submission {
        case .followUp(let targetThread, let mode, let followPrompt, let attachments, let quotes, let references, let inputSource, let previousComposerText, let previousThread, let pendingInputId):
            await dispatchPreparedCodeFollowUp(
                to: targetThread,
                mode: mode,
                prompt: followPrompt,
                attachments: attachments,
                quotes: quotes,
                references: references,
                inputSource: inputSource,
                previousComposerText: previousComposerText,
                previousThread: previousThread,
                pendingInputId: pendingInputId
            )
            return
        case .existingThread(let open, let createdRun, let raw, let text, let attachments, let quotes, let references, let inputSource, let model, let access, let effort):
            thread = open
            run = createdRun
            rawPrompt = raw
            prompt = text
            pendingAttachments = attachments
            pendingQuotes = quotes
            pendingReferences = references
            pendingInputSource = inputSource
            requestedModel = model
            requestedAccess = access
            requestedEffort = effort
        case .newDraft(let draft, let draftRun, let raw, let text, let attachments, let quotes, let references, let inputSource, let model, let access, let effort):
            let createIdempotencyKey = UUID().uuidString.lowercased()
            guard let made = await createDraftedCodeThread(draft, idempotencyKey: createIdempotencyKey) else {
                pendingDraftCodeRun = nil
                restoreFailedCodeDraft(
                    rawText: raw,
                    attachments: attachments,
                    quotes: quotes,
                    references: references,
                    inputSource: inputSource,
                    forDraftKey: CodeComposerDraftKey.newThread
                )
                return
            }
            createdFromDraft = draft
            thread = made
            draftRun.threadId = thread.id
            codeLiveRunIsLocal[thread.id] = isLocalCodeThread(thread.id)
            codeLiveRuns[thread.id] = draftRun
            pendingDraftCodeRun = nil
            run = draftRun
            rawPrompt = raw
            prompt = text
            pendingAttachments = attachments
            pendingQuotes = quotes
            pendingReferences = references
            pendingInputSource = inputSource
            requestedModel = model
            requestedAccess = access
            requestedEffort = effort
        }

        let threadId = thread.id
        let isLocal = codeLiveRunIsLocal[threadId] ?? isLocalCodeThread(threadId)
        let previousMessageCount = codeMessagesByThread[threadId]?.count ?? 0
        let previousLastMessageId = codeMessagesByThread[threadId]?.last?.id
        let sendIdempotencyKey = UUID().uuidString.lowercased()
        var didAttemptSendMessage = false
        run.isSubmitting = true

        do {
            let transport = try await codeTransport(local: isLocal)
            let images = try await uploadCodeImages(pendingAttachments, for: thread, transport: transport)
            // Pre-connect the SSE stream in parallel with `POST /messages` so the subscription is already
            // attached before the first thinking/delta token arrives (saves 1 sequential RTT on Cloud/Remote Mac).
            run.awaitingPreConnectReady = true
            followCodeThread(threadId)
            let res: CodeSendMessageResponse
            let request = await codePreparedRequest(
                prompt: prompt,
                quotes: pendingQuotes,
                inputSource: pendingInputSource,
                isLocal: isLocal,
                transport: transport
            )
            let referenced = await codeReferencedRequest(
                prompt: request.prompt,
                references: pendingReferences,
                isLocal: isLocal,
                transport: transport
            )
            do {
                didAttemptSendMessage = true
                res = try await transport.sendCodeMessage(
                    threadId: threadId,
                    prompt: referenced.prompt,
                    quotes: request.quotes,
                    inputSource: request.inputSource,
                    images: images.isEmpty ? nil : images,
                    model: requestedModel,
                    executionTarget: codeTarget(of: thread),
                    accessMode: requestedAccess,
                    reasoningEffort: requestedEffort,
                    idempotencyKey: sendIdempotencyKey,
                    references: referenced.references
                )
            } catch {
                run.isSubmitting = false
                run.awaitingPreConnectReady = false
                throw error
            }
            run.isSubmitting = false
            if res.isGoalControl {
                // `/goal` control commands run no turn; the stand-in user message never joins the history.
                run.pendingPrompt = nil
                endCodeRun(threadId)
                applyThreadUpdateInMemory(res.thread, isLocal: isLocal, insertIfMissing: false)
                applyCodeThreadGoal(res.goal, threadId: threadId)
                if let notice = res.notice?.trimmingCharacters(in: .whitespacesAndNewlines), !notice.isEmpty {
                    showInfo(notice)
                }
                return
            }
            run.submittedMessageId = res.userMessage.id
            let newDraftExpectedCount = createdFromDraft != nil ? (1 + (res.reply == nil ? 0 : 1)) : nil
            appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId, expectedTotalCount: newDraftExpectedCount)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if res.reply == nil {
                if !CodeTurnReconcilePolicy.isActiveThreadStatus(res.thread.status) {
                    run.pendingPrompt = nil
                    endCodeRun(threadId)
                    await loadCodeMessages(threadId: threadId)
                    markCodeThreadReadIfViewing(threadId)
                    return
                }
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
                // Reconcile fast-failing turns (e.g. 0-account error within <10ms) that finished before the
                // pre-connected SSE stream attached or whose `ready` frame was deferred while `isSubmitting`.
                let fastCheckDelayMs: UInt64 = run.ignoredNonRunningReady ? 120 : 450
                Task { [weak self, weak run] in
                    try? await Task.sleep(for: .milliseconds(fastCheckDelayMs))
                    guard let self, let run, self.codeLiveRuns[threadId] === run, !run.sawLiveTurnEvent, !run.isSubmitting else {
                        return
                    }
                    await self.refreshCodeStateQuietly()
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
            run.isSubmitting = false
            run.awaitingPreConnectReady = false
            var shouldDeleteDraftThread = false
            if createdFromDraft != nil, (codeMessagesByThread[threadId]?.isEmpty ?? true) {
                if !didAttemptSendMessage || isDefinitiveClientRejection(error) {
                    shouldDeleteDraftThread = true
                } else {
                    let outcome = await reconcileAmbiguousCodeSend(
                        threadId: threadId,
                        isLocal: isLocal,
                        previousMessageCount: previousMessageCount,
                        previousLastMessageId: previousLastMessageId
                    )
                    if outcome == .acceptedOnServer {
                        return
                    }
                    shouldDeleteDraftThread = (outcome == .confirmedEmptyIdle)
                }
            } else if didAttemptSendMessage && isAmbiguousSubmitError(error) {
                let outcome = await reconcileAmbiguousCodeSend(
                    threadId: threadId,
                    isLocal: isLocal,
                    previousMessageCount: previousMessageCount,
                    previousLastMessageId: previousLastMessageId
                )
                if outcome == .acceptedOnServer {
                    return
                }
            }
            if !shouldDeleteDraftThread, isRetryableCodeOutboxError(error) {
                // Offline: keep the task in the persistent outbox with its idempotency key instead of dropping it.
                endCodeRun(threadId)
                enqueueCodeOutboxItem(CodePendingOutboxItem(
                    threadId: threadId,
                    clientMessageId: sendIdempotencyKey,
                    prompt: prompt,
                    model: requestedModel,
                    reasoningEffort: requestedEffort.rawValue,
                    accessMode: requestedAccess.rawValue,
                    executionTarget: codeTarget(of: thread),
                    images: pendingAttachments,
                    references: pendingReferences,
                    quotes: pendingQuotes,
                    inputSource: pendingInputSource,
                    kind: .send
                ))
                return
            }
            endCodeRun(threadId)
            if let draft = createdFromDraft, shouldDeleteDraftThread {
                let isCurrentlyViewing = selectedCodeThreadId == threadId
                if isCurrentlyViewing {
                    restoreCodeInspectorState(fromFailedDraftThread: threadId)
                }
                removeDeletedCodeThread(threadId, isLocal: isLocal)
                Task { [weak self] in
                    guard let self else { return }
                    try? await self.codeTransport(local: isLocal).deleteCodeThread(id: threadId)
                }
                if isCurrentlyViewing {
                    codeNewThread = draft
                    selectedCodeThreadId = nil
                }
                restoreFailedCodeDraft(
                    rawText: rawPrompt,
                    attachments: pendingAttachments,
                    quotes: pendingQuotes,
                    references: pendingReferences,
                    inputSource: pendingInputSource,
                    forDraftKey: CodeComposerDraftKey.newThread
                )
            } else {
                restoreFailedCodeDraft(
                    rawText: rawPrompt,
                    attachments: pendingAttachments,
                    quotes: pendingQuotes,
                    references: pendingReferences,
                    inputSource: pendingInputSource,
                    forDraftKey: CodeComposerDraftKey.thread(threadId)
                )
            }
            showError(L("Couldn't send task. %@", error.localizedDescription))
        }
    }

    enum AmbiguousSendOutcome {
        case acceptedOnServer
        case confirmedEmptyIdle
        case indeterminate
    }

    func isAmbiguousSubmitError(_ error: Error) -> Bool {
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed,
                 .internationalRoamingOff, .dataNotAllowed, .callIsActive:
                return true
            default:
                return false
            }
        }
        if case let SyncError.httpStatus(code, _) = error {
            return code == 408 || code == 502 || code == 503 || code == 504
        }
        return false
    }

    func isDefinitiveClientRejection(_ error: Error) -> Bool {
        if case let SyncError.httpStatus(code, _) = error {
            return (400..<500).contains(code) && code != 408 && code != 429
        }
        return false
    }

    func reconcileAmbiguousCodeSend(
        threadId: String,
        isLocal: Bool,
        previousMessageCount: Int,
        previousLastMessageId: String?
    ) async -> AmbiguousSendOutcome {
        do {
            let page = try await codeTransport(local: isLocal)
                .fetchCodeMessagesPage(threadId: threadId, before: nil, limit: 80)
            guard !pendingDeletedCodeThreadIds.contains(threadId) else {
                return .indeterminate
            }
            let status = page.thread.status
            let isActive = CodeTurnReconcilePolicy.isActiveThreadStatus(status) || status == "awaiting_input"
            let hasNewMessages = page.messages.count > previousMessageCount
                || (page.messages.last?.id != nil && page.messages.last?.id != previousLastMessageId)
            if isActive || hasNewMessages {
                applyThreadUpdateInMemory(page.thread, isLocal: isLocal)
                if !page.messages.isEmpty {
                    appendCodeMessages(page.messages, threadId: threadId)
                }
                if let hasMore = page.hasMore {
                    codeThreadHasMoreByThread[threadId] = hasMore
                }
                let resolvedTotal = page.totalCount ?? page.messages.count
                codeThreadTotalCountByThread[threadId] = resolvedTotal
                codeThreadOmittedOlderCountByThread[threadId] = max(0, resolvedTotal - (codeMessagesByThread[threadId]?.count ?? page.messages.count))
                if isActive {
                    if let existingRun = codeLiveRuns[threadId] {
                        existingRun.pendingPrompt = nil
                        existingRun.isSubmitting = false
                        existingRun.awaitingPreConnectReady = false
                    } else {
                        codeLiveRunIsLocal[threadId] = isLocal
                        codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId)
                    }
                    followCodeThread(threadId)
                } else {
                    endCodeRun(threadId)
                    markCodeThreadReadIfViewing(threadId)
                }
                Task { [weak self] in
                    await self?.refreshCodeStateQuietly()
                }
                return .acceptedOnServer
            }
            return (status == "idle" && page.messages.isEmpty) ? .confirmedEmptyIdle : .indeterminate
        } catch {
            return .indeterminate
        }
    }

    func restoreFailedCodeDraft(
        rawText: String,
        attachments: [CodeImageAttachment],
        quotes: [CodeQuote],
        references: [CodeContextReference] = [],
        inputSource: VoiceInputSource?,
        forDraftKey targetDraftKey: String
    ) {
        let isVoice = inputSource == .voice && !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        // Drafts keep no references, so a failed request's references come back only while its screen is open.
        if currentCodeDraftKey == targetDraftKey, !references.isEmpty {
            let restored = CodeContextReference.sanitized(references + codeComposerReferences)
            if restored != codeComposerReferences {
                codeComposerReferences = restored
            }
        }
        if currentCodeDraftKey == targetDraftKey && codeComposerText.isEmpty {
            codeComposerText = rawText
            codeComposerVoiceDictated = isVoice
            if codeComposerAttachments.isEmpty {
                codeComposerAttachments = attachments
            }
            if codeComposerQuotes.isEmpty {
                codeComposerQuotes = quotes
            }
            saveCurrentCodeDraft()
            return
        }
        if currentCodeDraftKey == targetDraftKey {
            saveCurrentCodeDraft()
        }
        var draft = codeDraftsByKey[targetDraftKey] ?? CodeComposerDraft()
        if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.text = rawText
            draft.voiceDictated = isVoice
        } else if !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.text = rawText + "\n\n" + draft.text
        }
        if !attachments.isEmpty {
            let existingIds = Set(draft.attachments.map(\.id))
            draft.attachments.append(contentsOf: attachments.filter { !existingIds.contains($0.id) })
        }
        if !quotes.isEmpty {
            let existingIds = Set(draft.quotes.map(\.id))
            draft.quotes.append(contentsOf: quotes.filter { !existingIds.contains($0.id) })
        }
        storeCodeDraft(draft, forKey: targetDraftKey)
        if currentCodeDraftKey == targetDraftKey {
            codeComposerText = draft.text
            codeComposerAttachments = draft.attachments
            codeComposerQuotes = draft.quotes
            codeComposerVoiceDictated = draft.voiceDictated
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
                    let uploadIdempotencyKey = image.id.isEmpty
                        ? UUID().uuidString.lowercased()
                        : "upload-\(threadId)-\(image.id)"
                    let uploaded: CodeUploadResponse
                    do {
                        uploaded = try await transport.uploadCodeFile(
                            projectId: projectId,
                            threadId: threadId,
                            name: image.name,
                            mimeType: image.mimeType,
                            dataBase64: base64,
                            idempotencyKey: uploadIdempotencyKey
                        )
                    } catch {
                        throw CodeImageUploadError(name: image.name, underlying: error)
                    }
                    let hasServerPath = !uploaded.upload.path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let resolved = CodeImageAttachment(
                        id: uploaded.upload.id,
                        path: uploaded.upload.path,
                        name: uploaded.upload.name,
                        mimeType: uploaded.upload.mimeType,
                        dataBase64: hasServerPath ? nil : base64,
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
            L("Couldn't upload attachment “%1$@”. %2$@", name, underlying.localizedDescription)
        }
    }

    /// Sends a request to a thread whose turn runs, into that turn or its queue as mode says, with optimistic UI
    /// and rollback on failure. Without `references`, a request that clears the main composer takes its references.
    func sendCodeFollowUp(
        to thread: CodeThread,
        mode: CodeFollowUpMode,
        prompt: String,
        attachments: [CodeImageAttachment],
        quotes: [CodeQuote] = [],
        references: [CodeContextReference]? = nil,
        inputSource: VoiceInputSource? = nil,
        model: String? = nil,
        accessMode: CodeAccessMode? = nil,
        effort: CodeReasoningEffort? = nil,
        clearActiveComposer: Bool = true
    ) async {
        let isLocal = isLocalCodeThread(thread.id)
        let restoreText = clearActiveComposer ? unobservedCodeComposerPrompt : prompt
        let previousThread = codeThread(id: thread.id)
        let sentReferences = CodeContextReference.sanitized(
            references ?? (clearActiveComposer ? codeComposerReferences : [])
        )
        if clearActiveComposer {
            clearSentCodeComposer()
            clearCodeComposerReferences()
        }
        let pendingInputId = showOptimisticCodeFollowUp(
            threadId: thread.id,
            mode: mode,
            prompt: prompt,
            quotes: quotes,
            model: model ?? selectedCodeModel,
            previousThread: previousThread,
            isLocal: isLocal
        )
        await dispatchPreparedCodeFollowUp(
            to: thread,
            mode: mode,
            prompt: prompt,
            attachments: attachments,
            quotes: quotes,
            references: sentReferences,
            inputSource: inputSource,
            model: model,
            accessMode: accessMode,
            effort: effort,
            previousComposerText: restoreText,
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
        quotes: [CodeQuote] = [],
        model: String? = nil,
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
                quotes: quotes.isEmpty ? nil : quotes.map(\.wire),
                model: model,
                createdAt: MorphPalette.isoString(from: Date())
            )
            var nextQueue = currentThread.queue ?? []
            nextQueue.append(optimisticItem)
            applyThreadUpdateInMemory(currentThread.withOptimistic(queue: nextQueue), isLocal: isLocal)
            return nil
        case .steer:
            guard let run = codeLiveRuns[threadId] else { return nil }
            let id = "pending-input-\(UUID().uuidString)"
            run.addPendingInput(id: id, content: prompt, quotes: quotes)
            return id
        }
    }

    /// Dispatches a follow-up request whose composer clear and optimistic queue entry were already committed.
    func dispatchPreparedCodeFollowUp(
        to thread: CodeThread,
        mode: CodeFollowUpMode,
        prompt: String,
        attachments: [CodeImageAttachment],
        quotes: [CodeQuote] = [],
        references: [CodeContextReference] = [],
        inputSource: VoiceInputSource? = nil,
        model: String? = nil,
        accessMode: CodeAccessMode? = nil,
        effort: CodeReasoningEffort? = nil,
        previousComposerText: String,
        previousThread: CodeThread?,
        pendingInputId: String?
    ) async {
        let isLocal = isLocalCodeThread(thread.id)
        let requestedModel = model ?? selectedCodeModel
        let requestedTarget: CodeExecutionTarget = isLocal ? .local : selectedCodeTarget
        let requestedAccess = accessMode ?? selectedCodeAccessMode
        let requestedEffort = effort ?? selectedCodeEffort
        let followUpIdempotencyKey = UUID().uuidString.lowercased()
        let previousQueue = previousThread?.queue
        // The run that shows the steered request, which a later turn would replace.
        let steeredRun = pendingInputId == nil ? nil : codeLiveRuns[thread.id]
        do {
            let transport = try await codeTransport(local: isLocal)
            let images = try await uploadCodeImages(attachments, for: thread, transport: transport)
            let request = await codePreparedRequest(
                prompt: prompt,
                quotes: quotes,
                inputSource: inputSource,
                isLocal: isLocal,
                transport: transport
            )
            let referenced = await codeReferencedRequest(
                prompt: request.prompt,
                references: references,
                isLocal: isLocal,
                transport: transport
            )
            let res = try await transport.sendCodeFollowUp(
                threadId: thread.id,
                mode: mode,
                prompt: referenced.prompt,
                quotes: request.quotes,
                inputSource: request.inputSource,
                images: images.isEmpty ? nil : images,
                model: requestedModel,
                executionTarget: requestedTarget,
                accessMode: requestedAccess,
                reasoningEffort: requestedEffort,
                idempotencyKey: followUpIdempotencyKey,
                references: referenced.references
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
            if mode == .queue, previousThread != nil {
                rollbackCodeThread(id: thread.id, isLocal: isLocal) { current in
                    current.withOptimistic(queue: .some(previousQueue))
                }
            }
            if isRetryableCodeOutboxError(error) {
                // Offline: keep the request in the persistent outbox with its idempotency key instead of dropping it.
                enqueueCodeOutboxItem(CodePendingOutboxItem(
                    threadId: thread.id,
                    clientMessageId: followUpIdempotencyKey,
                    prompt: prompt,
                    model: requestedModel,
                    reasoningEffort: requestedEffort.rawValue,
                    accessMode: requestedAccess.rawValue,
                    executionTarget: requestedTarget,
                    images: attachments,
                    references: references,
                    quotes: quotes,
                    inputSource: inputSource,
                    kind: mode == .steer ? .steer : .queue
                ))
                return
            }
            restoreFailedCodeDraft(
                rawText: previousComposerText,
                attachments: attachments,
                quotes: quotes,
                references: references,
                inputSource: inputSource,
                forDraftKey: CodeComposerDraftKey.thread(thread.id)
            )
            showError(L("Couldn't send message. %@", error.localizedDescription))
        }
    }

    /// Switches the model, reasoning effort, or access mode of a currently running turn via interrupt & handoff
    /// (`POST /v1/code/threads/{id}/switch-model`). If the target model is unavailable, leaves the running turn untouched.
    public func switchRunningCodeThreadModel(
        threadId: String,
        model: String,
        effort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) async {
        guard !switchingCodeModelThreadIds.contains(threadId) else { return }
        rememberCodeDefaultModel(model)
        rememberCodeDefaultEffort(effort, for: model)
        let isLocal = isLocalCodeThread(threadId)
        switchingCodeModelThreadIds.insert(threadId)
        defer { switchingCodeModelThreadIds.remove(threadId) }
        do {
            let transport = try await codeTransport(local: isLocal)
            let res = try await transport.switchCodeThreadModel(
                threadId: threadId,
                model: model,
                reasoningEffort: effort,
                accessMode: accessMode,
                idempotencyKey: UUID().uuidString.lowercased()
            )
            if let thread = res.thread {
                applyThreadUpdateInMemory(thread, isLocal: isLocal)
            }
            let draftKey = CodeComposerDraftKey.thread(threadId)
            if var draft = codeDraftsByKey[draftKey], draft.pendingModel != nil || draft.pendingEffort != nil {
                draft.pendingModel = nil
                draft.pendingEffort = nil
                storeCodeDraft(draft, forKey: draftKey)
            }
        } catch {
            showError(L("Couldn't switch model. %@", error.localizedDescription))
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
        codeLiveRunIsLocal[threadId] = isLocal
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
        let previousThread = codeThread(id: threadId)
        let previousQueue = previousThread?.queue
        if let optimistic, let current = previousThread {
            let updatedQueue = optimistic(current.queue ?? [])
            applyThreadUpdateInMemory(current.withOptimistic(queue: updatedQueue), isLocal: isLocal)
        }
        do {
            let transport = try await codeTransport(local: isLocal)
            let thread = try await change(transport)
            applyThreadUpdateInMemory(thread, isLocal: isLocal, insertIfMissing: false)
        } catch {
            if previousThread != nil {
                rollbackCodeThread(id: threadId, isLocal: isLocal) { current in
                    current.withOptimistic(queue: .some(previousQueue))
                }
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
                        ? CodeQueuedPrompt(id: item.id, prompt: text, images: item.images, quotes: item.quotes, createdAt: item.createdAt)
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
        var ids = (codeThread(id: threadId)?.queue ?? []).map(\.id)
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
        let previousThread = codeThread(id: threadId)
        let previousQueue = previousThread?.queue
        if let current = previousThread {
            let remaining = (current.queue ?? []).filter { $0.id != itemId }
            applyThreadUpdateInMemory(current.withOptimistic(queue: remaining), isLocal: isLocal)
        }
        do {
            let res = try await codeTransport(local: isLocal).sendCodeQueueItemNow(threadId: threadId, itemId: itemId)
            applyCodeFollowUp(res, threadId: threadId, isLocal: isLocal)
        } catch {
            if previousThread != nil {
                rollbackCodeThread(id: threadId, isLocal: isLocal) { current in
                    current.withOptimistic(queue: .some(previousQueue))
                }
            }
            showError(L("Couldn't send message. %@", error.localizedDescription))
        }
    }

    /// Edits a request the member sent: the conversation goes back to before it, with the files the turns since
    /// then changed when restoreFiles is set, and the edited request runs from there with the composer's settings.
    public func editCodeMessage(
        threadId: String,
        messageId: String,
        prompt: String,
        quotes: [CodeQuote] = [],
        restoreFiles: Bool
    ) async {
        let typed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let keptQuotes = CodeQuote.sanitized(quotes)
        guard !typed.isEmpty || !keptQuotes.isEmpty, codeLiveRuns[threadId] == nil else { return }
        let isLocal = isLocalCodeThread(threadId)
        do {
            let transport = try await codeTransport(local: isLocal)
            let request = await codeQuotedRequest(
                prompt: Self.codeRequestPrompt(typed, quotes: keptQuotes),
                quotes: keptQuotes,
                isLocal: isLocal,
                transport: transport
            )
            let res = try await transport.rewindCodeThread(
                threadId: threadId,
                messageId: messageId,
                prompt: request.prompt,
                quotes: request.quotes,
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
            setCodeMessages(messages, for: threadId)
            appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
            applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            if res.reply == nil {
                codeLiveRunIsLocal[threadId] = isLocal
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

    private static func isUnauthorizedStreamEvent(_ event: CodeStreamEvent) -> Bool {
        guard event.type == "error", event.message == nil, event.thread == nil else { return false }
        let detail = (event.error ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return detail == "unauthorized"
            || detail == "forbidden"
            || detail == "invalid_token"
            || detail == "token_expired"
    }

    func codeTransport(local: Bool = true) async throws -> MorphTransport {
        if let bridge = await localBridgeTransport(startIfNeeded: true) {
            return bridge
        }
        throw LocalBridgeUnavailable()
    }

    func macWorkspaceTransport(startIfNeeded: Bool) async -> MorphTransport? {
        await localBridgeTransport(startIfNeeded: startIfNeeded)
    }

    public func listMacFolders(path: String?) async throws -> MacFolderListing {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else {
            throw LocalBridgeUnavailable()
        }
        return try await transport.listMacFolders(path: path)
    }

    /// Follows a running turn on its thread's stream until the turn ends.
    func followCodeThread(_ threadId: String) {
        guard codeStreamTasks[threadId] == nil else { return }
        codeLiveRunIsLocal[threadId] = true
        codeStreamTaskGeneration[threadId, default: 0] &+= 1
        let myGen = codeStreamTaskGeneration[threadId]!
        if let run = codeLiveRuns[threadId], run.streamState != .connected {
            run.streamState = .connecting
        }
        codeStreamTasks[threadId] = Task { [weak self] in
            var retries = 0
            while !Task.isCancelled, let self,
                  self.codeLiveRuns[threadId] != nil {
                let connectedAt = Date()
                var receivedEvent = false
                var receivedSubstantiveEvent = false
                var shouldBreakUnauthorized = false
                if let transport = try? await self.codeTransport(local: true),
                   let trackedRun = self.codeLiveRuns[threadId] {
                    let rawStream = transport.streamCodeThread(threadId: threadId)
                    let batchedStream = Self.batchedCodeThreadStream(
                        from: rawStream,
                        isVisible: { [weak trackedRun] in trackedRun?.isVisibleSnapshot ?? false }
                    )
                    for await batch in batchedStream {
                        if Task.isCancelled { break }
                        if let unauthorized = batch.first(where: Self.isUnauthorizedStreamEvent) {
                            self.handleCodeStreamEvent(unauthorized, threadId: threadId)
                            shouldBreakUnauthorized = true
                            break
                        }
                        receivedEvent = true
                        if batch.contains(where: { $0.type != "ready" && $0.type != "ping" }) {
                            receivedSubstantiveEvent = true
                            retries = 0
                        } else if Date().timeIntervalSince(connectedAt) > 15 {
                            retries = 0
                        }
                        if let run = self.codeLiveRuns[threadId], run.streamState != .connected {
                            run.streamState = .connected
                        }
                        self.handleCodeStreamEventBatch(batch, threadId: threadId)
                    }
                }
                if shouldBreakUnauthorized { break }
                guard !Task.isCancelled,
                      let run = self.codeLiveRuns[threadId] else { break }
                if !receivedSubstantiveEvent && Date().timeIntervalSince(connectedAt) > 15 {
                    retries = 0
                }
                if run.streamState != .reconnecting {
                    run.streamState = .reconnecting
                }
                run.awaitingPreConnectReady = false
                retries += 1
                if !receivedEvent, retries >= 2, retries.isMultiple(of: 2) {
                    await self.refreshCodeStateQuietly()
                    guard !Task.isCancelled, self.codeLiveRuns[threadId] != nil else { break }
                }
                let baseMs = Double(min(12_000, 125 << min(retries, 7)))
                let jitterMs = Int64((baseMs * Double.random(in: 0.8...1.2)).rounded())
                try? await Task.sleep(for: .milliseconds(jitterMs))
            }
            if let self, self.codeStreamTaskGeneration[threadId] == myGen {
                self.codeStreamTasks[threadId] = nil
            }
        }
    }

    private nonisolated static func batchedCodeThreadStream(
        from rawStream: AsyncStream<CodeStreamEvent>,
        isVisible: @escaping @Sendable () -> Bool
    ) -> AsyncStream<[CodeStreamEvent]> {
        AsyncStream { continuation in
            let batcher = CodeStreamBatcher(continuation: continuation, isVisible: isVisible)
            let producer = Task.detached(priority: .utility) {
                for await event in rawStream {
                    if Task.isCancelled { break }
                    batcher.receive(event)
                }
                batcher.finish()
            }
            continuation.onTermination = { _ in
                producer.cancel()
                batcher.finish()
            }
        }
    }

    func handleCodeStreamEventBatch(_ batch: [CodeStreamEvent], threadId: String) {
        guard !batch.isEmpty else { return }
        if batch.count == 1 {
            handleCodeStreamEvent(batch[0], threadId: threadId)
            return
        }
        var deltaBuffer: [CodeStreamEvent] = []
        func flushDeltas() {
            guard !deltaBuffer.isEmpty, let run = codeLiveRuns[threadId] else {
                deltaBuffer.removeAll(keepingCapacity: true)
                return
            }
            run.sawLiveTurnEvent = true
            run.applyBatch(deltaBuffer)
            deltaBuffer.removeAll(keepingCapacity: true)
        }
        for event in batch {
            if event.type == "delta" || event.type == "thinking" {
                deltaBuffer.append(event)
            } else {
                flushDeltas()
                handleCodeStreamEvent(event, threadId: threadId)
            }
        }
        flushDeltas()
    }

    /// Applies a per-thread SSE payload while preventing late pre-archive events from resurrecting an archived thread.
    private func applyStreamThreadUpdate(
        _ thread: CodeThread,
        isLocal: Bool,
        eventType: String,
        minor: Bool = false
    ) {
        guard !pendingDeletedCodeThreadIds.contains(thread.id) else { return }
        let existing = codeThread(id: thread.id)
        let merge = CodeThreadStreamMergePolicy.mergeStreamThread(
            incoming: thread,
            existing: existing,
            eventType: eventType
        )
        var updated = merge.thread
        if isPendingReadThread(updated.id, isLocal: isLocal) && updated.unreadCount > 0 {
            updated.unreadCount = 0
        }
        if isPendingReviewDismissThread(updated.id, isLocal: isLocal) && updated.isNeedsReview {
            updated.reviewRequestedAt = nil
            updated.reviewReason = nil
            updated.reviewScheduleId = nil
            updated.reviewRunId = nil
        }
        if let overlay = pendingThreadFieldOverlays[updated.id],
           overlay.isLocal == isLocal {
            let appliedSeq = lastAppliedLocalSnapshotStartSeq
            if overlay.inFlightCount > 0 || appliedSeq < overlay.minSnapshotSeq {
                overlay.apply(to: &updated)
            }
        }
        if minor {
            applyMinorThreadUpdateInMemory(updated, isLocal: isLocal)
        } else {
            applyThreadUpdateInMemory(updated, isLocal: isLocal)
        }
        if merge.preservedArchiveState {
            Task { [weak self] in
                await self?.refreshLocalCodeStateOnly(hydrateSelected: false)
            }
        }
    }

    func handleCodeStreamEvent(_ event: CodeStreamEvent, threadId: String) {
        guard let run = codeLiveRuns[threadId] else { return }
        let isLocal = isLocalCodeThread(threadId)
        if event.type != "ready" && event.type != "ping" {
            run.sawLiveTurnEvent = true
        }
        switch event.type {
        case "ready":
            guard let thread = event.thread else { return }
            let wasPreConnectReady = run.awaitingPreConnectReady
            run.awaitingPreConnectReady = false
            switch CodeTurnReconcilePolicy.actionOnReady(
                threadStatus: thread.status,
                isSubmitting: run.isSubmitting,
                wasPreConnectReady: wasPreConnectReady,
                sawLiveTurnEvent: run.sawLiveTurnEvent
            ) {
            case .ignoreAndMarkPreSubmit:
                run.ignoredNonRunningReady = true
                return
            case .endRunAndReload:
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
                run.pendingPrompt = nil
                // The turn ended while the stream was away (or failed immediately after submit); its reply is stored.
                endCodeRun(threadId)
                Task {
                    await loadCodeMessages(threadId: threadId)
                    if !thread.isSubagent {
                        markCodeThreadReadIfViewing(threadId)
                        if thread.status == "error",
                           let errMsg = codeMessagesByThread[threadId]?.last(where: { $0.role == "assistant" })?.content.trimmingCharacters(in: .whitespacesAndNewlines),
                           !errMsg.isEmpty {
                            codeTurnErrorBanner = (threadId: threadId, message: errMsg)
                        }
                    }
                }
            case .keepStreaming:
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type, minor: true)
                let needsHistoryOrPrompt = (codeMessagesByThread[threadId]?.isEmpty ?? true)
                    || (run.isExternallyAttached && !run.hasSyncedAttachedTurnPrompt && isCodeThreadVisibleForSync(threadId, run: run))
                if needsHistoryOrPrompt,
                   !codeLoadingMessageThreadIds.contains(threadId),
                   codeMessageLoadTasks[threadId] == nil {
                    // Stream connected to an active turn whose history or remote prompt has not loaded yet on this device.
                    Task { [weak self] in
                        await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                    }
                }
            }
        case "user_message":
            if let userMsg = event.userMessage ?? event.message {
                let applied = applyStreamCodeMessages(
                    threadId: threadId,
                    eventUserMessage: userMsg,
                    eventReplyMessage: nil,
                    prevMessageId: event.prevMessageId,
                    serverMessageCount: event.messageCount,
                    run: run,
                    isReplyEvent: false
                )
                if !applied,
                   isCodeThreadVisibleForSync(threadId, run: run),
                   codeMessageLoadTasks[threadId] == nil {
                    Task { [weak self] in
                        await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                    }
                }
            }
        case "done", "error":
            let wasVisible = isCodeThreadVisibleForSync(threadId, run: run)
            let appliedMessages = applyStreamCodeMessages(
                threadId: threadId,
                eventUserMessage: event.userMessage,
                eventReplyMessage: event.message,
                prevMessageId: event.prevMessageId,
                serverMessageCount: event.messageCount,
                run: run,
                isReplyEvent: true
            )
            if let thread = event.thread {
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
            }
            if appliedMessages,
               let doneThread = event.thread,
               doneThread.status != "running",
               codeSyncedMessageThreadIds.contains(threadId),
               let synced = codeSyncedMessageVersions[threadId],
               synced.revision == doneThread.messageRevision {
                codeSyncedMessageVersions[threadId] = doneThread.messageVersion
            }
            let resolvedThread = codeThread(id: threadId) ?? event.thread
            if resolvedThread?.isSubagent == true {
                endCodeRun(threadId)
                if !appliedMessages && wasVisible {
                    Task { [weak self] in
                        await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                    }
                }
                return
            }
            let rawThreadTitle = resolvedThread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let threadTitle = (rawThreadTitle.isEmpty || rawThreadTitle == "새 작업" || rawThreadTitle == "새 스레드" || rawThreadTitle == "New Thread") ? "Morph Code" : rawThreadTitle
            let projectName = resolvedThread
                .flatMap { codeCatalogIndex.projectName(for: $0) }?
                .trimmingCharacters(in: .whitespacesAndNewlines)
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
                codeLiveRunIsLocal[threadId] = isLocal
                codeLiveRuns[threadId] = CodeLiveRun(threadId: threadId, isExternallyAttached: true)
                followCodeThread(threadId)
                if wasVisible {
                    Task { await hydrateAndLoadCodeMessages(threadId: threadId) }
                } else {
                    codeSyncedMessageVersions.removeValue(forKey: threadId)
                }
            } else if !appliedMessages && wasVisible {
                // `applyThreadUpdateInMemory` already updated `updatedAt`, so `refreshCodeStateQuietly` would skip
                // reloading if the `done`/`error` event omitted the inline message or had a missing remote prompt.
                Task { [weak self] in
                    await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                    self?.markCodeThreadReadIfViewing(threadId)
                }
            }
            let readTask = markCodeThreadReadTaskIfViewing(threadId)
            let needsWorkspaceRefresh = (event.type == "error" || event.thread == nil || event.message == nil)
            // When `done` carries the inline thread and final message, both Cloud and Local background event
            // streams keep workspace metadata in sync without refetching the full workspace snapshot on every turn.
            // Only fall back to refreshing the matching side when inline data is incomplete or on error, and still
            // refresh Git diff if the inspector is open.
            Task {
                await readTask?.value
                if needsWorkspaceRefresh {
                    await refreshLocalCodeStateOnly(hydrateSelected: false)
                }
                if isCodeInspectorPresented,
                   let selected = selectedCodeThread,
                   let finished = resolvedThread,
                   finished.projectId == selected.projectId,
                   (finished.worktreePath ?? "") == (selected.worktreePath ?? "") {
                    await refreshCodeGitStatus(projectId: selected.projectId, threadId: selected.id)
                }
            }
        case "token_usage":
            if let usage = event.usage, codeThreadUsage[threadId] != usage {
                // Update `codeThreadUsage` directly without mutating `codeState` / `localCodeState`,
                // avoiding 1Hz `rebuildCodeCaches()` full-sidebar re-sorts during active turns.
                codeThreadUsage[threadId] = usage
            }
        case "auto_compacted", "compacted":
            let wasVisible = isCodeThreadVisibleForSync(threadId, run: run)
            let applied = applyStreamCodeMessages(
                threadId: threadId,
                eventUserMessage: nil,
                eventReplyMessage: event.message,
                prevMessageId: event.prevMessageId,
                serverMessageCount: event.messageCount,
                run: run,
                isReplyEvent: false
            )
            if let thread = event.thread {
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
            } else if let usage = event.usage, var thread = codeThread(id: threadId) {
                thread.usage = usage
                applyMinorThreadUpdateInMemory(thread, isLocal: isLocal)
            }
            if !applied && wasVisible {
                Task { [weak self] in
                    await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                }
            }
        case "title", "next_prompt", "thread_updated":
            if let thread = event.thread {
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type, minor: true)
            }
        case "message_updated":
            if let msg = event.message {
                applyCodeMessageUpdate(msg, threadId: threadId)
            }
        case "model_switch":
            run.apply(event)
            if let thread = event.thread {
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
            }
            let draftKey = CodeComposerDraftKey.thread(threadId)
            if var draft = codeDraftsByKey[draftKey], draft.pendingModel != nil || draft.pendingEffort != nil {
                draft.pendingModel = nil
                draft.pendingEffort = nil
                storeCodeDraft(draft, forKey: draftKey)
            }
        case "queue":
            // A queue change persists so a reload keeps the latest queue.
            if let thread = event.thread {
                applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
            }
        case "swarm_updated":
            Task { [weak self] in
                await self?.refreshCodeSwarm(threadId: threadId)
            }
        case "preview_open":
            if let preview = event.preview {
                handleCodePreviewOpenEvent(threadId: threadId, session: preview)
            }
        case "gone":
            removeDeletedCodeThread(threadId, isLocal: isLocal)
            showInfo(L("Thread was deleted on another device."))
        default:
            run.apply(event)
            if event.type == "snapshot", let userMsg = event.userMessage {
                let applied = applyStreamCodeMessages(
                    threadId: threadId,
                    eventUserMessage: userMsg,
                    eventReplyMessage: nil,
                    prevMessageId: event.prevMessageId,
                    serverMessageCount: event.messageCount,
                    run: run,
                    isReplyEvent: false
                )
                if !applied,
                   isCodeThreadVisibleForSync(threadId, run: run),
                   codeMessageLoadTasks[threadId] == nil {
                    Task { [weak self] in
                        await self?.hydrateAndLoadCodeMessages(threadId: threadId)
                    }
                }
            }
            if let block = event.block {
                syncSubagentTabMeta(from: [block], parentThreadId: threadId)
            } else if event.type == "snapshot", let blocks = event.message?.blocks, !blocks.isEmpty {
                syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
            }
            if event.type == "approval_decided" {
                if let approval = event.approval {
                    reconcileCodeApprovalDecision(approval, isLocal: isLocal)
                }
                if let thread = event.thread {
                    applyStreamThreadUpdate(thread, isLocal: isLocal, eventType: event.type)
                } else {
                    rebuildCodeCatalogIndex()
                }
            }
            if event.type == "approval_required", let apr = event.approval {
                rebuildCodeCatalogIndex()
                let thread = codeThread(id: threadId)
                let rawTitle = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let threadTitle = (rawTitle.isEmpty || rawTitle == "새 작업" || rawTitle == "새 스레드" || rawTitle == "New Thread") ? "Morph Code" : rawTitle
                let projectName = thread.flatMap { codeCatalogIndex.projectName(for: $0) }
                let subtitle = [projectName, threadTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " · ")
                let primary = MorphNotificationText.cleanInline(apr.title, limit: 80)
                let detail = MorphNotificationText.excerpt(apr.summary, limit: 120)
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
                rebuildCodeCatalogIndex()
                let thread = codeThread(id: threadId)
                let rawTitle = thread?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let threadTitle = (rawTitle.isEmpty || rawTitle == "새 작업" || rawTitle == "새 스레드" || rawTitle == "New Thread") ? "Morph Code" : rawTitle
                let projectName = thread.flatMap { codeCatalogIndex.projectName(for: $0) }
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

    /// Stops following a thread's turn here. The turn itself keeps running on its server unless cancelled.
    func endCodeRun(_ threadId: String) {
        let isLocal = codeLiveRunIsLocal.removeValue(forKey: threadId) ?? true
        let hadRun = codeLiveRuns.removeValue(forKey: threadId) != nil
        codeStreamTaskGeneration[threadId, default: 0] &+= 1
        codeStreamTasks.removeValue(forKey: threadId)?.cancel()
        if let subThread = codeSubagentThreadsById[threadId] {
            syncSubagentTabMeta(forSubagentThread: subThread)
        }
        // Settle any legacy/parent-bound subagent meta entries whose parent turn just finished.
        for (key, meta) in codeSubagentMetaByThreadId where meta.parentThreadId == threadId && meta.isRunning {
            let stillActive = codeLiveRuns[meta.subagentThreadId] != nil
                || codeSubagentThreadsById[meta.subagentThreadId]?.status == "running"
            if !stillActive {
                codeSubagentMetaByThreadId[key] = CodeSubagentTabMeta(
                    parentThreadId: meta.parentThreadId,
                    subagentThreadId: meta.subagentThreadId,
                    role: meta.role,
                    model: meta.model,
                    effort: meta.effort,
                    status: "completed",
                    isRunning: false,
                    summary: meta.summary
                )
            }
        }
        if hadRun {
            rebuildCodeCatalogIndex()
        }
        if isLocal, pendingBundledBridgeUpgrade, codeLiveRuns.isEmpty {
            Task { [weak self] in
                await self?.tryDeferredBundledBridgeUpgradeIfIdle()
            }
        }
    }

    /// Follows every turn the servers report running that this app is not following yet: turns started on
    /// another device or before the app relaunched. A thread waiting on a local action's approval runs no turn.
    func attachRunningCodeThreads() {
        var attachedAny = false
        for thread in codeThreads where codeLiveRuns[thread.id] == nil && thread.status == "running" {
            attachedAny = true
            codeLiveRunIsLocal[thread.id] = isLocalCodeThread(thread.id)
            let run = CodeLiveRun(
                threadId: thread.id,
                startedAt: MorphPalette.parseDate(thread.updatedAt) ?? Date(),
                isExternallyAttached: true
            )
            codeLiveRuns[thread.id] = run
            followCodeThread(thread.id)
            if isCodeThreadVisibleForSync(thread.id, run: run),
               !codeLoadingMessageThreadIds.contains(thread.id),
               codeMessageLoadTasks[thread.id] == nil {
                let tid = thread.id
                Task { [weak self] in
                    await self?.hydrateAndLoadCodeMessages(threadId: tid)
                }
            }
        }
        if attachedAny {
            rebuildCodeCatalogIndex()
        }
    }

    func reconcileStaleCodeLiveRuns(refreshedLocal: Bool? = nil) {
        for tid in Array(codeLiveRuns.keys) {
            guard let run = codeLiveRuns[tid] else { continue }
            guard let thread = codeThreadsById[tid] else {
                let subThread = codeSubagentThreadsById[tid]
                let isSubagent = subThread != nil || codeSubagentMetaByThreadId[tid] != nil
                let missingFromAuthoritativeLocal = (refreshedLocal == true || refreshedLocal == nil)
                    && localCodeState != nil
                    && !(localCodeState?.threads.contains(where: { $0.id == tid }) ?? false)
                if CodeTurnReconcilePolicy.shouldEndMissingLiveRunOnRefresh(
                    isSubagent: isSubagent,
                    subagentStatus: subThread?.status,
                    isSubmitting: run.isSubmitting,
                    missingFromAuthoritativeState: missingFromAuthoritativeLocal
                ) {
                    run.pendingPrompt = nil
                    endCodeRun(tid)
                }
                continue
            }
            if CodeTurnReconcilePolicy.shouldEndLiveRunOnRefresh(threadStatus: thread.status, isSubmitting: run.isSubmitting) {
                run.pendingPrompt = nil
                endCodeRun(tid)
                Task { [weak self] in
                    guard let self else { return }
                    await self.loadCodeMessages(threadId: tid)
                    self.markCodeThreadReadIfViewing(tid)
                    if thread.status == "error",
                       let errMsg = self.codeMessagesByThread[tid]?.last(where: { $0.role == "assistant" })?.content.trimmingCharacters(in: .whitespacesAndNewlines),
                       !errMsg.isEmpty {
                        self.codeTurnErrorBanner = (threadId: tid, message: errMsg)
                    }
                }
            }
        }
    }

    /// An edit is not an append. If the row is outside the loaded page, SQLite/server history will supply it on reload.
    private func applyCodeMessageUpdate(_ message: CodeMessage, threadId: String) {
        guard let existing = codeMessagesByThread[threadId]?.first(where: { $0.id == message.id }),
              existing != message else { return }
        // Do not cancel snapshot reconciliation: the page may also contain edits from a missed event.
        if codeMessageLoadTasks[threadId] != nil,
           let revision = codeThread(id: threadId)?.messageRevision,
           codeSyncedMessageVersions[threadId]?.revision != revision { return }
        appendCodeMessages([message], threadId: threadId)
    }

    private func isCodeThreadVisibleForSync(_ threadId: String, run: CodeLiveRun?) -> Bool {
        selectedCodeThreadId == threadId
            || activeVisibleCodeRunThreadIds.contains(threadId)
            || (run?.isVisible ?? false)
    }

    /// Applies messages carried on a thread SSE event only when they contiguously extend hydrated history.
    /// Returns `false` when the thread is cold or has a gap so the caller reloads cleanly instead of corrupting SQLite.
    @discardableResult
    private func applyStreamCodeMessages(
        threadId: String,
        eventUserMessage: CodeMessage?,
        eventReplyMessage: CodeMessage?,
        prevMessageId: String?,
        serverMessageCount: Int?,
        run: CodeLiveRun?,
        isReplyEvent: Bool
    ) -> Bool {
        let existing = codeMessagesByThread[threadId]
        let plan = CodeStreamMessageSyncPolicy.planStreamAppend(
            existing: existing,
            hasSyncedOnce: codeSyncedMessageThreadIds.contains(threadId),
            eventUserMessage: eventUserMessage,
            eventReplyMessage: eventReplyMessage,
            prevMessageId: prevMessageId,
            serverMessageCount: serverMessageCount,
            omittedOlderCount: codeThreadOmittedOlderCountByThread[threadId],
            runSubmittedMessageId: run?.submittedMessageId,
            isReplyEvent: isReplyEvent
        )
        switch plan {
        case .append(let toAppend, let expectedTotalCount):
            if let userMsg = eventUserMessage, let run {
                if run.submittedMessageId == nil {
                    run.submittedMessageId = userMsg.id
                }
                run.hasSyncedAttachedTurnPrompt = true
            }
            appendCodeMessages(toAppend, threadId: threadId, expectedTotalCount: expectedTotalCount)
            if let expectedTotalCount,
               !codeSyncedMessageThreadIds.contains(threadId),
               (codeMessagesByThread[threadId]?.count ?? 0) == expectedTotalCount {
                codeSyncedMessageThreadIds.insert(threadId)
            }
            return true
        case .alreadyPresent:
            if let userMsg = eventUserMessage, let run {
                if run.submittedMessageId == nil {
                    run.submittedMessageId = userMsg.id
                }
                run.hasSyncedAttachedTurnPrompt = true
            }
            return true
        case .needsReload:
            codeSyncedMessageVersions.removeValue(forKey: threadId)
            return false
        }
    }

    /// Adds messages the server stored to a thread's conversation, once each, and keeps the cache in step.
    func appendCodeMessages(_ messages: [CodeMessage], threadId: String, expectedTotalCount: Int? = nil) {
        guard !messages.isEmpty else { return }
        codeMessageLoadTasks.removeValue(forKey: threadId)?.cancel()
        setCodeThreadLoadingMessages(false, for: threadId)
        let nextSeq = (codeMessageLoadSeq[threadId] ?? 0) + 1
        codeMessageLoadSeq[threadId] = nextSeq
        codeMessageAppliedSeq[threadId] = nextSeq
        codeMessageMutationSeq[threadId, default: 0] &+= 1
        var current = codeMessagesByThread[threadId] ?? []
        for message in messages {
            if let existingIdx = current.firstIndex(where: { $0.id == message.id }) {
                current[existingIdx] = message
            } else {
                current.append(message)
            }
            if let blocks = message.blocks, !blocks.isEmpty {
                syncSubagentTabMeta(from: blocks, parentThreadId: threadId)
            }
        }
        setCodeMessages(current, for: threadId)
        if let expectedTotalCount {
            let resolvedTotal = max(expectedTotalCount, current.count)
            codeThreadTotalCountByThread[threadId] = resolvedTotal
            codeThreadOmittedOlderCountByThread[threadId] = max(0, resolvedTotal - current.count)
            codeThreadHasMoreByThread[threadId] = resolvedTotal > current.count
        } else if let omitted = codeThreadOmittedOlderCountByThread[threadId] {
            codeThreadTotalCountByThread[threadId] = omitted + current.count
        }
        store.cacheCodeMessagesAsync(current, threadId: threadId)
    }

    /// Clears a thread's unread mark when the member is looking at it: the selected thread on screen (or an open
    /// secondary thread window when `allowBoundWindow` is true), with the app in front, unless the member just
    /// marked it unread.
    public func markCodeThreadReadIfViewing(_ threadId: String, allowBoundWindow: Bool = false) {
        _ = markCodeThreadReadTaskIfViewing(threadId, allowBoundWindow: allowBoundWindow)
        dismissCodeThreadReviewIfViewing(threadId, allowBoundWindow: allowBoundWindow)
    }

    @discardableResult
    func markCodeThreadReadTaskIfViewing(_ threadId: String, allowBoundWindow: Bool = false) -> Task<Void, Never>? {
        let visible = CodeThreadSelectionPolicy.isActivelyViewingThread(
            threadId: threadId,
            selectedThreadId: selectedCodeThread?.id,
            isThreadOnScreen: isCodeThreadOnScreen,
            isAppActive: isAppActive,
            didUserSelectThread: didUserSelectCodeThread,
            allowBoundWindow: allowBoundWindow
        )
        guard visible, keptUnreadThreadId != threadId,
              var thread = codeThread(id: threadId), thread.unreadCount > 0 else { return nil }
        let isLocal = isLocalCodeThread(threadId)
        let readEpoch = beginPendingRead(id: threadId)
        thread.unreadCount = 0
        applyThreadUpdateInMemory(thread, isLocal: isLocal)
        return Task { [weak self] in
            guard let self else { return }
            do {
                try await self.codeTransport(local: isLocal).markCodeThreadRead(threadId: threadId)
                self.endPendingRead(id: threadId, epoch: readEpoch, succeeded: true, isLocal: isLocal)
            } catch {
                self.endPendingRead(id: threadId, epoch: readEpoch, succeeded: false, isLocal: isLocal)
            }
        }
    }

    var isAppActive: Bool {
        NSApp.isActive
    }

    public func retryCodeThreadSync(threadId: String) async {
        if codeLiveRuns[threadId] != nil {
            codeStreamTasks.removeValue(forKey: threadId)?.cancel()
            followCodeThread(threadId)
        }
        await refreshCodeStateQuietly()
        reconcileStaleCodeLiveRuns()
        await hydrateAndLoadCodeMessages(threadId: threadId)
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
            let count = codeNotifiedAttentionCount
            let nextLabel = count > 0 ? "\(count)" : nil
            if lastAppliedDockBadgeLabel != nextLabel {
                lastAppliedDockBadgeLabel = nextLabel
                NSApp.dockTile.badgeLabel = nextLabel
            }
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
                if let th = self.codeThread(id: tid), th.status != "running" {
                    self.endCodeRun(tid)
                }
            }
        } catch {
            codeLiveRuns[tid]?.isCancelling = false
            showError(L("Couldn't stop task. %@", error.localizedDescription))
        }
    }

    #if os(macOS)
    private enum BundledBridgeSyncResult {
        case upToDate
        case upgraded
        case deferred
    }

    /// Ensures the local `morphcode bridge` daemon on `127.0.0.1:4411` is running.
    /// On the first check after launching an installed `Morph.app` that bundles a newer `morphcode` helper,
    /// upgrades and restarts the launchd bridge agent once no local turns are running.
    func ensureLocalBridgeReady(startIfNeeded: Bool = true) async -> URL? {
        let baseURL = URL(string: "http://\(MacBridgeAgent.activeListenAddress)")!
        if startIfNeeded, !MacBridgeAgent.hasCustomRuntimeOverride {
            if !hasSyncedBundledBridgeThisLaunch {
                hasSyncedBundledBridgeThisLaunch = true
                await runBundledBridgeSync(baseURL: baseURL)
            } else if pendingBundledBridgeUpgrade, codeLiveRuns.isEmpty {
                await runBundledBridgeSync(baseURL: baseURL)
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
            invalidateLocalBridgeTransport()
            return nil
        }
        let start = localBridgeStart ?? Task { await Self.startLocalBridge(health: health) }
        localBridgeStart = start
        let started = await start.value
        if localBridgeStart == start {
            localBridgeStart = nil
        }
        localBridgeOnline = started
        invalidateLocalBridgeTransport()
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
        var isDirectChild = false
        var logHandle: FileHandle?
        if !MacBridgeAgent.hasCustomRuntimeOverride, await installBridgeAgent(home: home) {
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = ["kickstart", "gui/\(getuid())/\(MacBridgeAgent.label)"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
        } else {
            guard let binPath = directProcessBridgeBinary(home: home) else {
                return false
            }
            let path = MacBridgeAgent.searchPath(shellPath: await loginShellPath(), binaryPath: binPath, home: home)
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = path
            env["HOME"] = home.path
            process.executableURL = URL(fileURLWithPath: binPath)
            process.arguments = ["bridge", "--listen", MacBridgeAgent.activeListenAddress]
            process.currentDirectoryURL = home
            process.environment = env
            logHandle = openBridgeLogHandle(home: home)
            process.standardOutput = logHandle ?? FileHandle.nullDevice
            process.standardError = logHandle ?? FileHandle.nullDevice
            isDirectChild = true
        }
        do {
            try process.run()
        } catch {
            try? logHandle?.close()
            return false
        }
        // Parent no longer needs its copy of the log FD once the child inherits it.
        try? logHandle?.close()
        if isDirectChild {
            LocalDirectBridgeProcessTracker.shared.track(process)
        }
        // A bridge that just started answers in well under a second. One that hangs never does, so each check gives
        // up quickly and the wait has a fixed end.
        var poll = health
        poll.timeoutInterval = 0.5
        let deadline = Date().addingTimeInterval(4)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else {
                if isDirectChild {
                    LocalDirectBridgeProcessTracker.shared.terminateIfSame(process)
                }
                return false
            }
            if await bridgeAnswers(poll) {
                return true
            }
        }
        if isDirectChild {
            LocalDirectBridgeProcessTracker.shared.terminateIfSame(process)
        }
        return false
    }

    private nonisolated static func openBridgeLogHandle(home: URL) -> FileHandle? {
        let dir = MacBridgeAgent.activeDataDir(home: home)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let logURL = dir.appendingPathComponent("bridge.log")
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: logURL) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }

    /// The bundled `morphcode` helper inside an installed `Morph.app`, when present and executable.
    private nonisolated static func stableBundledBridgeBinary(home: URL) -> String? {
        let bundleURL = Bundle.main.bundleURL
        guard MacBridgeAgent.isStableBundleLocation(bundleURL, home: home) else { return nil }
        let bundled = MacBridgeAgent.bundledBinaryPath(bundleURL: bundleURL)
        return FileManager.default.isExecutableFile(atPath: bundled) ? bundled : nil
    }

    /// The morphcode command on this Mac, preferring the bundled helper inside an installed `Morph.app`.
    private nonisolated static func bridgeBinary(home: URL) -> String? {
        MacBridgeAgent.binaryCandidates(home: home, bundleURL: Bundle.main.bundleURL)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Fallback binary lookup when running the bridge directly as a child process (e.g. DMG or `~/Downloads` launch
    /// on a clean Mac where no launchd agent or system binary exists yet).
    private nonisolated static func directProcessBridgeBinary(home: URL) -> String? {
        MacBridgeAgent.directProcessBinaryCandidates(home: home, bundleURL: Bundle.main.bundleURL)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func runBundledBridgeSync(baseURL: URL) async {
        guard !isSyncingBundledBridge else { return }
        isSyncingBundledBridge = true
        defer { isSyncingBundledBridge = false }
        let outcome = await Task.detached(priority: .utility) {
            await Self.syncBundledBridgeIfNeeded(baseURL: baseURL)
        }.value
        switch outcome {
        case .upToDate:
            pendingBundledBridgeUpgrade = false
        case .upgraded:
            pendingBundledBridgeUpgrade = false
            lastLocalBridgeVerifiedAt = nil
            localBridgeHealth = nil
            invalidateLocalBridgeTransport()
        case .deferred:
            pendingBundledBridgeUpgrade = true
        }
    }

    private func tryDeferredBundledBridgeUpgradeIfIdle() async {
        guard pendingBundledBridgeUpgrade, !codeLiveRuns.keys.contains(where: { isLocalCodeThread($0) }) else { return }
        await runBundledBridgeSync(baseURL: URL(string: "http://\(MacBridgeAgent.activeListenAddress)")!)
    }

    /// Upgrades and gracefully restarts the launchd bridge when this installed `Morph.app` replaced the bundled
    /// `morphcode` binary on disk or when launchd points to another path.
    ///
    /// Runs off `@MainActor` (`nonisolated` / `Task.detached(priority: .utility)`) so plist reads, SHA-256 binary
    /// stamping, and launchctl operations never stall the main run loop at launch.
    private nonisolated static func syncBundledBridgeIfNeeded(baseURL: URL) async -> BundledBridgeSyncResult {
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard let bundled = stableBundledBridgeBinary(home: home) else { return .upToDate }

        let plist = MacBridgeAgent.plistURL(home: home)
        let existingPlistData = try? Data(contentsOf: plist)
        let existingProgram = existingPlistData.flatMap { MacBridgeAgent.installedProgram(plist: $0) }
        let currentStamp = MacBridgeAgent.bundledBinaryStamp(bundleInfo: Bundle.main.infoDictionary, binaryPath: bundled)
        let onDiskFileIdentity = MacBridgeAgent.fileIdentity(atPath: bundled)
        let stampURL = MacBridgeAgent.bundledStampURL(home: home)
        let storedStamp = (try? String(contentsOf: stampURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let runningHealth = await fetchLocalBridgeHealth(baseURL: baseURL)
        let decision = MacBridgeAgent.bundledBridgeSyncDecision(
            existingProgram: existingProgram,
            bundledBinary: bundled,
            currentStamp: currentStamp,
            storedStamp: storedStamp,
            onDiskFileIdentity: onDiskFileIdentity,
            runningHealth: runningHealth
        )

        switch decision {
        case .upToDate:
            return .upToDate
        case .refreshStampOnly:
            if let currentStamp {
                try? FileManager.default.createDirectory(at: MacBridgeAgent.activeDataDir(home: home), withIntermediateDirectories: true)
                try? (currentStamp + "\n").write(to: stampURL, atomically: true, encoding: .utf8)
            }
            return .upToDate
        case .upgradeDeferredIfBusy:
            if await bridgeHasActiveTurns(baseURL: baseURL, cachedHealth: runningHealth) {
                return .deferred
            }
        case .restartImmediatelyForReplacedBinary:
            break
        }

        let domain = "gui/\(getuid())"
        let path = MacBridgeAgent.searchPath(shellPath: await loginShellPath(), binaryPath: bundled, home: home)
        let newPlistData: Data
        do {
            newPlistData = try MacBridgeAgent.plistData(binaryPath: bundled, path: path, home: home)
        } catch {
            return .upToDate
        }
        let plistChanged = existingPlistData != newPlistData
        if plistChanged {
            do {
                try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: MacBridgeAgent.activeDataDir(home: home), withIntermediateDirectories: true)
                try newPlistData.write(to: plist, options: .atomic)
            } catch {
                return .upToDate
            }
        }

        // Keep the launchd job loaded via `kickstart -k` when the plist didn't change, or cleanly tear down and
        // re-bootstrap when the plist changed so a slow shutdown never leaves the mobile relay unloaded.
        let reloaded = await MacBridgeAgent.restartOrReloadLaunchAgent(
            domain: domain,
            plistPath: plist.path,
            plistChanged: plistChanged,
            run: { args in await runTool("/bin/launchctl", args) }
        )
        guard reloaded else {
            return .deferred
        }

        // Wait up to 15s (covering `PauseTurnsForRestart` up to 10s + respawn) until the fresh bridge answers
        // with a non-stale executable identity matching the on-disk bundle.
        let deadline = Date().addingTimeInterval(15)
        while !Task.isCancelled, Date() < deadline {
            if let postHealth = await fetchLocalBridgeHealth(baseURL: baseURL, timeout: 0.5) {
                let stale = postHealth.executableStale == true
                let identityMatches: Bool = {
                    guard let expected = onDiskFileIdentity,
                          let actual = postHealth.executableIdentity?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !actual.isEmpty
                    else { return true }
                    return actual == expected
                }()
                if !stale && identityMatches {
                    if let currentStamp {
                        try? FileManager.default.createDirectory(at: MacBridgeAgent.activeDataDir(home: home), withIntermediateDirectories: true)
                        try? (currentStamp + "\n").write(to: stampURL, atomically: true, encoding: .utf8)
                    }
                    return .upgraded
                }
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return .deferred
    }

    private nonisolated static func fetchLocalBridgeHealth(baseURL: URL, timeout: TimeInterval = 1.5) async -> CodeDaemonHealth? {
        var healthReq = URLRequest(url: baseURL.appendingPathComponent("health"))
        healthReq.timeoutInterval = timeout
        guard let (data, response) = try? await localBridgeHealthSession.data(for: healthReq),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else {
            return nil
        }
        return try? JSONDecoder().decode(CodeDaemonHealth.self, from: data)
    }

    /// Reports whether the currently running local bridge has in-flight turns that should not be interrupted by
    /// a bundled binary reload. Uses `/health.activeTurns` when available, falling back to `/v1/code/state` for
    /// older bridge binaries.
    private nonisolated static func bridgeHasActiveTurns(baseURL: URL, cachedHealth: CodeDaemonHealth? = nil) async -> Bool {
        let health: CodeDaemonHealth?
        if let cachedHealth {
            health = cachedHealth
        } else {
            health = await fetchLocalBridgeHealth(baseURL: baseURL)
        }
        if let activeTurns = health?.activeTurns {
            return activeTurns > 0
        }
        // Older running bridge without `activeTurns` in `/health`: check thread statuses before restarting it.
        var stateReq = URLRequest(url: baseURL.appendingPathComponent("v1/code/state"))
        stateReq.timeoutInterval = 1.5
        if let token = localBridgeToken() {
            stateReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (stateData, stateResp) = try? await localBridgeHealthSession.data(for: stateReq),
              let stateHTTP = stateResp as? HTTPURLResponse,
              (200..<300).contains(stateHTTP.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: stateData) as? [String: Any],
              let threads = obj["threads"] as? [[String: Any]]
        else {
            return false
        }
        return threads.contains { th in
            let status = th["status"] as? String
            return status == "running" || status == "awaiting_approval"
        }
    }

    /// Makes sure the bridge's launchd agent is installed and loaded, and reports whether it is. An agent already
    /// there is kept as it is, unless the program it runs is gone or an installed `Morph.app` bundles a newer helper.
    private nonisolated static func installBridgeAgent(home: URL) async -> Bool {
        await Task.detached(priority: .utility) {
            await Self.installBridgeAgentOffMainActor(home: home)
        }.value
    }

    private nonisolated static func installBridgeAgentOffMainActor(home: URL) async -> Bool {
        let plist = MacBridgeAgent.plistURL(home: home)
        let domain = "gui/\(getuid())"
        let bundled = stableBundledBridgeBinary(home: home)
        var needsReload = false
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
            needsReload = true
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
        let loaded: Bool
        if needsReload {
            loaded = await MacBridgeAgent.reloadLaunchAgent(
                domain: domain,
                plistPath: plist.path,
                run: { args in await runTool("/bin/launchctl", args) }
            )
        } else {
            if await runTool("/bin/launchctl", ["bootstrap", domain, plist.path]) == 0 {
                loaded = true
            } else {
                loaded = await runTool("/bin/launchctl", ["print", "\(domain)/\(MacBridgeAgent.label)"]) == 0
            }
        }
        if loaded {
            if let bundled, binPath == bundled,
               let stamp = MacBridgeAgent.bundledBinaryStamp(bundleInfo: Bundle.main.infoDictionary, binaryPath: bundled) {
                try? (stamp + "\n").write(to: MacBridgeAgent.bundledStampURL(home: home), atomically: true, encoding: .utf8)
            }
            return true
        }
        // launchd would not take the agent; this app runs the bridge itself, as before there was one.
        try? FileManager.default.removeItem(at: plist)
        return false
    }

    /// The PATH the member's terminal has, read from their login shell, or nil when it does not answer in 3 s.
    /// Tries non-interactive login (`-lc`) first to avoid interactive shell startup delays/prompts, then falls back
    /// to `-ilc`. Drains stdout asynchronously so verbose shell profiles (>64KB) never deadlock the pipe.
    private nonisolated static func loginShellPath() async -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        if let nonInteractive = await readShellPath(shell: shell, flag: "-lc", timeout: 3) {
            return nonInteractive
        }
        return await readShellPath(shell: shell, flag: "-ilc", timeout: 3)
    }

    private nonisolated static func readShellPath(shell: String, flag: String, timeout: TimeInterval) async -> String? {
        final class ShellPathRun: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            func claim() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if finished { return false }
                finished = true
                return true
            }
        }
        return await withCheckedContinuation { continuation in
            let run = ShellPathRun()
            let output = Pipe()
            let process = Process()
            process.executableURL = URL(fileURLWithPath: shell)
            process.arguments = [flag, "printf '\\n__MORPH_PATH__%s' \"$PATH\""]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                if run.claim() { continuation.resume(returning: nil) }
                return
            }
            try? output.fileHandleForWriting.close()

            DispatchQueue.global(qos: .utility).async {
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard run.claim() else { return }
                let text = String(decoding: data, as: UTF8.self)
                guard let range = text.range(of: "__MORPH_PATH__", options: .backwards) else {
                    continuation.resume(returning: nil)
                    return
                }
                let path = text[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(returning: path.isEmpty ? nil : path)
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard run.claim() else { return }
                if process.isRunning {
                    process.terminate()
                }
                try? output.fileHandleForReading.close()
                continuation.resume(returning: nil)
            }
        }
    }

    /// Runs a command line tool to its end and returns its exit status, or -1 when it does not start.
    private nonisolated static func runTool(_ path: String, _ arguments: [String]) async -> Int32 {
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
        let cacheKey = "\(base.absoluteString)\u{1F}\(memberId)"
        if let cached = cachedLocalBridgeTransport, cachedLocalBridgeBaseURL == cacheKey {
            return cached
        }
        let token: String?
        if cachedLocalBridgeBaseURL == cacheKey, let cachedTok = cachedLocalBridgeToken {
            token = cachedTok
        } else {
            token = await Task.detached(priority: .userInitiated) {
                Self.localBridgeToken()
            }.value
        }
        let transport = URLSessionMorphTransport(
            baseURL: base,
            token: token,
            memberId: memberId,
            session: Self.codeRPCSession,
            streamSession: Self.codeStreamSession
        )
        cachedLocalBridgeBaseURL = cacheKey
        cachedLocalBridgeToken = token
        cachedLocalBridgeTransport = transport
        return transport
    }

    /// The token the bridge keeps in its data folder, readable by this Mac user only. A bridge from before
    /// tokens keeps none and takes requests without one.
    nonisolated static func localBridgeToken() -> String? {
        let dataDir = MacBridgeAgent.activeDataDir(home: FileManager.default.homeDirectoryForCurrentUser)
        let saved = try? String(contentsOf: dataDir.appendingPathComponent("bridge-token"), encoding: .utf8)
        let token = saved?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return token.isEmpty ? nil : token
    }

    private func fetchThisMacBridgeStateIfModified(force: Bool = false) async -> ConditionalFetchResult<MorphCodeStateSnapshot>? {
        guard let transport = await localBridgeTransport(startIfNeeded: true) else { return nil }
        let effectiveForce = force || localCodeState == nil
        do {
            return try await transport.fetchCodeStateIfModified(timeoutInterval: nil, force: effectiveForce)
        } catch SyncError.httpStatus(401, _) {
            invalidateLocalBridgeTransport()
            if let refreshedTransport = await localBridgeTransport(startIfNeeded: true) {
                do {
                    return try await refreshedTransport.fetchCodeStateIfModified(timeoutInterval: nil, force: true)
                } catch SyncError.httpStatus(401, _) {
                    showError(L("The local bridge rejected this app's connection. Restart morphcode bridge."))
                    return nil
                } catch {
                    return nil
                }
            }
            showError(L("The local bridge rejected this app's connection. Restart morphcode bridge."))
            return nil
        } catch {
            return nil
        }
    }

    /// Follows this Mac's local morphcode daemon for workspace change events.
    func startLocalBridgeObserver() {
        followLocalBridge()
    }

    func followLocalBridge() {
        guard localBridgeTask == nil else { return }
        localBridgeTask = Task { [weak self] in
            while !Task.isCancelled, let self {
                if let feed = await self.localBridgeTransport(startIfNeeded: false)?.streamWorkspaceChanges() {
                    for await event in feed {
                        if case .changed = event {
                            self.scheduleLocalBridgeReload()
                        }
                    }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func scheduleLocalBridgeReload() {
        let now = ProcessInfo.processInfo.systemUptime
        guard let delay = localBridgeReloadCoalescer.markChanged(at: now) else {
            return
        }
        scheduleLocalBridgeReloadPass(after: delay)
    }

    private func scheduleLocalBridgeReloadPass(after delay: TimeInterval) {
        localBridgeReloadDebounceTask?.cancel()
        localBridgeReloadDebounceTask = Task { [weak self] in
            if delay > 0.0005 {
                try? await Task.sleep(for: .milliseconds(Int64((delay * 1000).rounded())))
            }
            guard !Task.isCancelled, let self else { return }
            let now = ProcessInfo.processInfo.systemUptime
            guard self.localBridgeReloadCoalescer.beginRunIfReady(at: now) else {
                if let remaining = self.localBridgeReloadCoalescer.nextDelay(at: now) {
                    self.scheduleLocalBridgeReloadPass(after: remaining)
                }
                return
            }
            self.localBridgeReloadDebounceTask = nil
            await self.reloadLocalWorkspace()
            if let trailing = self.localBridgeReloadCoalescer.finishRun(at: ProcessInfo.processInfo.systemUptime) {
                self.scheduleLocalBridgeReloadPass(after: trailing)
            }
        }
    }

    func reloadLocalWorkspace() async {
        guard let bridge = await localBridgeTransport(startIfNeeded: false) else {
            return
        }
        let fetchStartSeq = codeWorkspaceSnapshotSeq
        do {
            let result = try await bridge.fetchCodeStateIfModified(
                timeoutInterval: nil,
                force: localCodeState == nil
            )
            switch result {
            case .notModified:
                return
            case .modified(let snapshot):
                applyMacWorkspace(snapshot, snapshotStartSeq: fetchStartSeq)
            }
        } catch SyncError.httpStatus(401, _) {
            invalidateLocalBridgeTransport()
        } catch {
            // Keep existing local state on transient failure.
        }
    }

    private static let cachedSystemMacDeviceName: String = {
        let raw = (SCDynamicStoreCopyComputerName(nil, nil) as String?)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "Mac" : raw
    }()

    static func systemMacDeviceName() -> String {
        cachedSystemMacDeviceName
    }
    #endif

    func invalidateLocalBridgeTransport() {
        cachedLocalBridgeTransport = nil
        cachedLocalBridgeToken = nil
        cachedLocalBridgeBaseURL = nil
    }

    func fetchLocalCodeStateIfModified(forceNetwork: Bool = false) async -> ConditionalFetchResult<MorphCodeStateSnapshot>? {
        let result = await fetchThisMacBridgeStateIfModified(force: forceNetwork)
        guard !Task.isCancelled else { return nil }
        return result
    }

    func fetchLocalCodeStateIfAvailable(forceNetwork: Bool = false) async -> MorphCodeStateSnapshot? {
        guard let result = await fetchLocalCodeStateIfModified(forceNetwork: forceNetwork) else { return nil }
        switch result {
        case .modified(let snapshot):
            return snapshot
        case .notModified:
            return localCodeState
        }
    }
}

/// Off-`@MainActor` coalescer for high-frequency SSE `delta` and `thinking` chunks on a live Code thread stream.
/// Merges consecutive chunks for the same `block.id` over ~25ms (visible) or ~180ms (background) while flushing
/// immediately on any structural or control event (`snapshot`, `ready`, `tool_call`, `approval_required`,
/// `question_required`, `done`, `error`, `model_switch`, `token_usage`, etc.).
private final class CodeStreamBatcher: @unchecked Sendable {
    private struct State {
        var pending: [CodeStreamEvent] = []
        var flushTask: Task<Void, Never>?
        var lastFlushAt: ContinuousClock.Instant?
        var finished = false
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let continuation: AsyncStream<[CodeStreamEvent]>.Continuation
    private let isVisible: @Sendable () -> Bool

    init(
        continuation: AsyncStream<[CodeStreamEvent]>.Continuation,
        isVisible: @escaping @Sendable () -> Bool
    ) {
        self.continuation = continuation
        self.isVisible = isVisible
    }

    func receive(_ event: CodeStreamEvent) {
        let isCoalesceable = (event.type == "delta" || event.type == "thinking")
            && event.block != nil
            && !(event.delta?.isEmpty ?? true)

        if !isCoalesceable {
            let batchToYield: [CodeStreamEvent]? = lock.withLock { state in
                guard !state.finished else { return nil }
                state.flushTask?.cancel()
                state.flushTask = nil
                var batch = state.pending
                state.pending.removeAll(keepingCapacity: true)
                batch.append(event)
                state.lastFlushAt = .now
                return batch
            }
            if let batchToYield {
                continuation.yield(batchToYield)
            }
            return
        }

        let visible = isVisible()
        let window: Duration = visible ? .milliseconds(25) : .milliseconds(180)
        let immediateBatch: [CodeStreamEvent]? = lock.withLock { state in
            guard !state.finished else { return nil }
            Self.appendCoalesced(event, into: &state.pending)
            // Leading-edge flush for visible streams when idle longer than the window so first token lands at 0ms.
            if visible, state.pending.count == 1, state.flushTask == nil {
                if state.lastFlushAt == nil || state.lastFlushAt!.duration(to: .now) >= window {
                    let batch = state.pending
                    state.pending.removeAll(keepingCapacity: true)
                    state.lastFlushAt = .now
                    return batch
                }
            }
            if state.flushTask == nil {
                state.flushTask = Task.detached(priority: visible ? .userInitiated : .utility) { [weak self] in
                    try? await Task.sleep(for: window)
                    guard !Task.isCancelled else { return }
                    self?.flushTimerFired()
                }
            }
            return nil
        }
        if let immediateBatch {
            continuation.yield(immediateBatch)
        }
    }

    private func flushTimerFired() {
        let batch: [CodeStreamEvent]? = lock.withLock { state in
            guard !state.finished else { return nil }
            state.flushTask = nil
            guard !state.pending.isEmpty else { return nil }
            let out = state.pending
            state.pending.removeAll(keepingCapacity: true)
            state.lastFlushAt = .now
            return out
        }
        if let batch {
            continuation.yield(batch)
        }
    }

    func finish() {
        let trailing: [CodeStreamEvent]? = lock.withLock { state in
            guard !state.finished else { return nil }
            state.finished = true
            state.flushTask?.cancel()
            state.flushTask = nil
            let out = state.pending
            state.pending.removeAll()
            return out.isEmpty ? nil : out
        }
        if let trailing {
            continuation.yield(trailing)
        }
        continuation.finish()
    }

    private static func appendCoalesced(_ event: CodeStreamEvent, into pending: inout [CodeStreamEvent]) {
        if let last = pending.last,
           last.type == event.type,
           let lastBlock = last.block,
           let newBlock = event.block,
           lastBlock.id == newBlock.id,
           let lastDelta = last.delta,
           let newDelta = event.delta {
            var mergedDelta = lastDelta
            mergedDelta.append(newDelta)
            pending[pending.count - 1] = CodeStreamEvent(
                type: last.type,
                threadId: event.threadId ?? last.threadId,
                messageId: event.messageId ?? last.messageId,
                delta: mergedDelta,
                error: event.error ?? last.error,
                account: event.account ?? last.account,
                title: event.title ?? last.title,
                block: lastBlock,
                approval: event.approval ?? last.approval,
                question: event.question ?? last.question,
                usage: event.usage ?? last.usage,
                message: event.message ?? last.message,
                thread: event.thread ?? last.thread,
                timestamp: event.timestamp ?? last.timestamp
            )
            return
        }
        pending.append(event)
    }
}

#if os(macOS)
/// Tracks a directly-spawned `morphcode bridge` child process (used when launchd is unavailable, e.g. DMG or
/// `~/Downloads` launches) and terminates it cleanly on `NSApplication.willTerminateNotification` so it never
/// orphans and holds the local daemon port after the app quits.
private final class LocalDirectBridgeProcessTracker: @unchecked Sendable {
    static let shared = LocalDirectBridgeProcessTracker()
    private let lock = NSLock()
    private var process: Process?
    private var observerInstalled = false

    func track(_ newProcess: Process) {
        lock.lock()
        let previous = process
        process = newProcess
        let shouldInstallObserver = !observerInstalled
        observerInstalled = true
        lock.unlock()

        if let previous, previous !== newProcess, previous.isRunning {
            previous.terminate()
        }
        if shouldInstallObserver {
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.terminateTrackedProcess()
            }
        }
    }

    func terminateIfSame(_ candidate: Process) {
        lock.lock()
        let matches = process === candidate
        if matches {
            process = nil
        }
        lock.unlock()
        if matches, candidate.isRunning {
            candidate.terminate()
        }
    }

    func terminateTrackedProcess() {
        lock.lock()
        let current = process
        process = nil
        lock.unlock()
        if let current, current.isRunning {
            current.terminate()
        }
    }
}
#endif
