import Foundation
import MorphCore

/// Bookkeeping for the Morph Code offline outbox that views never observe.
@MainActor
final class CodeOutboxRuntime {
    /// Threads whose head item is on the wire right now; a thread sends one item at a time, in order.
    var inFlightThreadIDs: Set<String> = []
    /// Whether `codePendingOutboxByThread` has been read from the local store since launch or the last clear.
    var loaded = false
    var retryTask: Task<Void, Never>?
}

/// Morph Code persistent offline outbox (ENG-7628): a send that fails on a transport error is kept in the
/// local store with its `clientMessageId`, retried with backoff, and replayed with the same idempotency key so a
/// late answer never starts a second turn.
extension MorphAppState {
    /// Every outbox item, oldest first.
    var allCodeOutboxItems: [CodePendingOutboxItem] {
        codePendingOutboxByThread.values.flatMap { $0 }.sorted { lhs, rhs in
            lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
        }
    }

    /// Reads the outbox from the local store, returns items a crash left `.sending` to `.queued` with the same
    /// `clientMessageId`, and schedules the next retry.
    public func loadCodePendingOutbox() {
        let stored = (try? store.loadCodePendingOutboxItems()) ?? []
        let recovered = CodeOutboxPolicy.recoverInFlightItems(stored)
        for (before, after) in zip(stored, recovered) where before != after {
            store.saveCodePendingOutboxItemAsync(after)
        }
        codeOutboxRuntime.loaded = true
        setCodeOutboxItems(recovered)
        scheduleCodeOutboxRetry()
    }

    /// Persists a send the server never acknowledged and schedules its retry.
    func enqueueCodeOutboxItem(_ item: CodePendingOutboxItem) {
        if !codeOutboxRuntime.loaded { loadCodePendingOutbox() }
        store.saveCodePendingOutboxItemAsync(item)
        upsertCodeOutboxItemInMemory(item)
        scheduleCodeOutboxRetry()
    }

    /// Sends every due head item, one per thread, oldest first. A success sends that thread's next item.
    public func flushCodePendingOutbox(forceThreadId: String? = nil) async {
        if !codeOutboxRuntime.loaded { loadCodePendingOutbox() }
        var items = allCodeOutboxItems
        if let forceThreadId {
            items = items.filter { $0.threadId == forceThreadId }
        }
        let ready = CodeOutboxPolicy.readyItems(
            from: items,
            now: Date(),
            inFlightThreadIDs: codeOutboxRuntime.inFlightThreadIDs
        )
        guard !ready.isEmpty else {
            scheduleCodeOutboxRetry()
            return
        }
        let tasks = ready.map { item in
            Task { @MainActor [weak self] in
                await self?.drainCodeOutboxThread(startingWith: item)
            }
        }
        for task in tasks {
            await task.value
        }
        scheduleCodeOutboxRetry()
    }

    /// Puts a failed item back in line with a fresh attempt budget. The `clientMessageId` stays, so the server
    /// still recognises a retry of a request it already took.
    public func retryCodeOutboxItem(id: String) {
        guard var item = codeOutboxItem(id: id), item.status != .sending else { return }
        item.status = .queued
        item.attemptCount = 0
        item.nextRetryAt = nil
        item.lastError = nil
        item.updatedAt = Date()
        store.saveCodePendingOutboxItemAsync(item)
        upsertCodeOutboxItemInMemory(item)
        Task { [weak self] in await self?.flushCodePendingOutbox(forceThreadId: item.threadId) }
    }

    /// Drops an unsent item for good.
    public func discardCodeOutboxItem(id: String) {
        // An item on the wire may already have reached the server; it leaves the tray once its answer lands.
        guard let item = codeOutboxItem(id: id), item.status != .sending else { return }
        store.deleteCodePendingOutboxItemAsync(id: id)
        removeCodeOutboxItemInMemory(id: id, threadId: item.threadId)
        scheduleCodeOutboxRetry()
    }

    /// Forgets the in-memory outbox (workspace switch or sign-out). Persisted rows stay for the next load.
    func clearCodeOutboxMemory() {
        codeOutboxRuntime.retryTask?.cancel()
        codeOutboxRuntime.retryTask = nil
        codeOutboxRuntime.inFlightThreadIDs = []
        codeOutboxRuntime.loaded = false
        codePendingOutboxByThread = [:]
    }

    /// Whether a send that failed with `error` belongs in the outbox: a transport failure, including one hit
    /// while uploading the request's images.
    func isRetryableCodeOutboxError(_ error: Error) -> Bool {
        let underlying = (error as? CodeImageUploadError)?.underlying ?? error
        return CodeOutboxPolicy.isRetryableTransportError(underlying)
    }

    // MARK: - Sending

    private func drainCodeOutboxThread(startingWith first: CodePendingOutboxItem) async {
        let threadId = first.threadId
        guard codeOutboxRuntime.inFlightThreadIDs.insert(threadId).inserted else { return }
        defer {
            codeOutboxRuntime.inFlightThreadIDs.remove(threadId)
        }
        var next: CodePendingOutboxItem? = first
        while let item = next, !Task.isCancelled {
            guard await sendCodeOutboxItem(item) else { return }
            next = CodeOutboxPolicy.readyItems(
                from: codePendingOutboxByThread[threadId] ?? [],
                now: Date(),
                inFlightThreadIDs: []
            ).first
        }
    }

    /// Sends one item. Returns whether it was delivered.
    private func sendCodeOutboxItem(_ queued: CodePendingOutboxItem) async -> Bool {
        var item = queued
        item.status = .sending
        item.updatedAt = Date()
        store.saveCodePendingOutboxItemAsync(item)
        upsertCodeOutboxItemInMemory(item)

        let threadId = item.threadId
        let isLocal = isLocalCodeThread(threadId)
        do {
            let thread = codeThread(id: threadId)
            let transport = try await codeTransport(local: isLocal)
            let images: [CodeImageAttachment]
            if item.images.isEmpty {
                images = []
            } else if let thread {
                images = try await uploadCodeImages(item.images, for: thread, transport: transport)
            } else {
                throw URLError(.resourceUnavailable)
            }
            let request = await codePreparedRequest(
                prompt: item.prompt,
                quotes: item.quotes,
                inputSource: item.inputSource,
                isLocal: isLocal,
                transport: transport
            )
            let referenced = await codeReferencedRequest(
                prompt: request.prompt,
                references: item.references,
                isLocal: isLocal,
                transport: transport
            )
            let accessMode = item.accessMode.flatMap(CodeAccessMode.init(rawValue:))
            let effort = item.reasoningEffort.flatMap(CodeReasoningEffort.init(rawValue:))
            let target = item.executionTarget ?? .local
            switch item.kind {
            case .send:
                let res = try await transport.sendCodeMessage(
                    threadId: threadId,
                    prompt: referenced.prompt,
                    quotes: request.quotes,
                    inputSource: request.inputSource,
                    images: images.isEmpty ? nil : images,
                    model: item.model,
                    executionTarget: target,
                    accessMode: accessMode,
                    reasoningEffort: effort,
                    idempotencyKey: item.clientMessageId,
                    references: referenced.references
                )
                appendCodeMessages([res.userMessage] + [res.reply].compactMap { $0 }, threadId: threadId)
                applyThreadUpdateInMemory(res.thread, isLocal: isLocal)
            case .steer, .queue:
                let res = try await transport.sendCodeFollowUp(
                    threadId: threadId,
                    mode: item.kind == .steer ? .steer : .queue,
                    prompt: referenced.prompt,
                    quotes: request.quotes,
                    inputSource: request.inputSource,
                    images: images.isEmpty ? nil : images,
                    model: item.model,
                    executionTarget: target,
                    accessMode: accessMode,
                    reasoningEffort: effort,
                    idempotencyKey: item.clientMessageId,
                    references: referenced.references
                )
                applyCodeFollowUp(res, threadId: threadId, isLocal: isLocal)
            }
            store.deleteCodePendingOutboxItemAsync(id: item.id)
            removeCodeOutboxItemInMemory(id: item.id, threadId: threadId)
            followCodeThread(threadId)
            Task { [weak self] in await self?.refreshCodeStateQuietly() }
            return true
        } catch {
            let failed = CodeOutboxPolicy.recordingFailure(
                for: item,
                errorMessage: error.localizedDescription,
                retryable: isRetryableCodeOutboxError(error),
                now: Date()
            )
            store.saveCodePendingOutboxItemAsync(failed)
            upsertCodeOutboxItemInMemory(failed)
            return false
        }
    }

    // MARK: - Timer and memory

    /// Wakes at the earliest `nextRetryAt` among each thread's queued head item and flushes again.
    private func scheduleCodeOutboxRetry() {
        codeOutboxRuntime.retryTask?.cancel()
        codeOutboxRuntime.retryTask = nil
        let queuedHeads = codePendingOutboxByThread.values.compactMap { items -> CodePendingOutboxItem? in
            guard let head = items.first,
                  head.status == .queued,
                  !codeOutboxRuntime.inFlightThreadIDs.contains(head.threadId) else {
                return nil
            }
            return head
        }
        guard !queuedHeads.isEmpty else { return }
        let now = Date()
        let due = queuedHeads.map { $0.nextRetryAt ?? now }.min() ?? now
        let delay = max(0.5, due.timeIntervalSince(now))
        codeOutboxRuntime.retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.codeOutboxRuntime.retryTask = nil
            await self.flushCodePendingOutbox()
        }
    }

    private func codeOutboxItem(id: String) -> CodePendingOutboxItem? {
        for items in codePendingOutboxByThread.values {
            if let item = items.first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    private func setCodeOutboxItems(_ items: [CodePendingOutboxItem]) {
        var byThread: [String: [CodePendingOutboxItem]] = [:]
        for item in items {
            byThread[item.threadId, default: []].append(item)
        }
        codePendingOutboxByThread = byThread.mapValues(Self.sortedCodeOutbox)
    }

    private func upsertCodeOutboxItemInMemory(_ item: CodePendingOutboxItem) {
        var list = codePendingOutboxByThread[item.threadId] ?? []
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            list[index] = item
        } else {
            list.append(item)
        }
        codePendingOutboxByThread[item.threadId] = Self.sortedCodeOutbox(list)
    }

    private func removeCodeOutboxItemInMemory(id: String, threadId: String) {
        var list = codePendingOutboxByThread[threadId] ?? []
        list.removeAll { $0.id == id }
        codePendingOutboxByThread[threadId] = list.isEmpty ? nil : list
    }

    private static func sortedCodeOutbox(_ items: [CodePendingOutboxItem]) -> [CodePendingOutboxItem] {
        items.sorted { lhs, rhs in
            lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
        }
    }
}
