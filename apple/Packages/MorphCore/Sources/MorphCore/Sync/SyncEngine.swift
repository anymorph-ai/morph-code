import Foundation
import Synchronization

/// Decoded Server-Sent Events (SSE) frame supporting `id:`, `event:`, and multi-line `data:` payloads.
struct SSEEvent: Equatable, Sendable {
    var id: String?
    var event: String
    var data: String
}

/// Zero-copy UTF-8 SSE frame avoiding `String` allocation and UTF-8 round-tripping before `JSONDecoder.decode`.
struct SSEByteEvent: Equatable, Sendable {
    var id: String?
    var event: String
    var data: Data
}

/// Incremental RFC 8895 / WHATWG EventSource frame parser handling `\n`, `\r\n`, comments, persistent `lastEventId`,
/// and multi-line `data:` concatenation until a blank line separator.
struct SSEEventParser: Sendable {
    private(set) var lastEventId: String?
    private var currentEvent = "message"
    private var dataBuffer = Data()
    private var hasData = false

    init(initialLastEventId: String? = nil) {
        self.lastEventId = initialLastEventId
    }

    mutating func consume(line rawLine: String) -> SSEEvent? {
        var line = rawLine
        let frame: SSEByteEvent? = line.withUTF8 { buf in
            consumeUTF8Line(buf)
        }
        return frame.map { SSEEvent(id: $0.id, event: $0.event, data: String(decoding: $0.data, as: UTF8.self)) }
    }

    mutating func consumeUTF8Line(_ rawLine: UnsafeBufferPointer<UInt8>) -> SSEByteEvent? {
        var count = rawLine.count
        if count > 0, let base = rawLine.baseAddress, base[count - 1] == 0x0D {
            count -= 1
        }
        if count == 0 {
            return finishByteEvent()
        }
        guard let base = rawLine.baseAddress else {
            return finishByteEvent()
        }
        if base[0] == 0x3A { // ':' comment
            return nil
        }

        var colonIdx = -1
        for i in 0..<count where base[i] == 0x3A {
            colonIdx = i
            break
        }
        let fieldLen: Int
        let valStart: Int
        let valLen: Int
        if colonIdx >= 0 {
            fieldLen = colonIdx
            var s = colonIdx + 1
            if s < count && base[s] == 0x20 {
                s += 1
            }
            valStart = s
            valLen = count - s
        } else {
            fieldLen = count
            valStart = count
            valLen = 0
        }

        if fieldLen == 4
            && base[0] == 0x64 && base[1] == 0x61 && base[2] == 0x74 && base[3] == 0x61 { // "data"
            if hasData {
                dataBuffer.append(0x0A)
            }
            if valLen > 0 {
                dataBuffer.append(base + valStart, count: valLen)
            }
            hasData = true
        } else if fieldLen == 5
            && base[0] == 0x65 && base[1] == 0x76 && base[2] == 0x65 && base[3] == 0x6E && base[4] == 0x74 { // "event"
            if valLen == 0 {
                currentEvent = "message"
            } else {
                currentEvent = String(decoding: UnsafeBufferPointer(start: base + valStart, count: valLen), as: UTF8.self)
            }
        } else if fieldLen == 2
            && base[0] == 0x69 && base[1] == 0x64 { // "id"
            var containsNul = false
            for i in valStart..<(valStart + valLen) where base[i] == 0x00 {
                containsNul = true
                break
            }
            if !containsNul {
                lastEventId = valLen == 0
                    ? ""
                    : String(decoding: UnsafeBufferPointer(start: base + valStart, count: valLen), as: UTF8.self)
            }
        }
        return nil
    }

    mutating func finishEvent() -> SSEEvent? {
        finishByteEvent().map { SSEEvent(id: $0.id, event: $0.event, data: String(decoding: $0.data, as: UTF8.self)) }
    }

    mutating func finishByteEvent() -> SSEByteEvent? {
        let evName = currentEvent
        currentEvent = "message"
        if !hasData {
            if evName == "resync" {
                return SSEByteEvent(id: lastEventId, event: evName, data: Data())
            }
            return nil
        }
        hasData = false
        let payload = dataBuffer
        dataBuffer.removeAll(keepingCapacity: true)
        return SSEByteEvent(id: lastEventId, event: evName, data: payload)
    }
}

/// Scans `\n`, `\r\n`, and `\r` line boundaries directly over `Data` chunks with zero copies for complete lines
/// inside a chunk and a reusable byte carry buffer for lines split across chunk boundaries.
struct SSEChunkLineScanner: Sendable {
    private var carry = Data()
    private var lastWasCR = false

    mutating func feed(_ chunk: Data, onLine: (UnsafeBufferPointer<UInt8>) -> Bool) -> Bool {
        guard !chunk.isEmpty else { return true }
        return chunk.withUnsafeBytes { rawBuf -> Bool in
            let buf = rawBuf.bindMemory(to: UInt8.self)
            guard let base = buf.baseAddress else { return true }
            let count = buf.count
            var i = 0
            var lineStart = 0

            if lastWasCR {
                lastWasCR = false
                if base[0] == 0x0A {
                    i = 1
                    lineStart = 1
                }
            }

            while i < count {
                let b = base[i]
                if b == 0x0A || b == 0x0D {
                    let segLen = i - lineStart
                    let shouldContinue: Bool
                    if carry.isEmpty {
                        let slice = UnsafeBufferPointer(start: segLen > 0 ? (base + lineStart) : nil, count: segLen)
                        shouldContinue = onLine(slice)
                    } else {
                        if segLen > 0 {
                            carry.append(base + lineStart, count: segLen)
                        }
                        shouldContinue = carry.withUnsafeBytes { carryRaw in
                            onLine(carryRaw.bindMemory(to: UInt8.self))
                        }
                        carry.removeAll(keepingCapacity: true)
                    }
                    if !shouldContinue {
                        return false
                    }
                    if b == 0x0D {
                        if i + 1 < count {
                            if base[i + 1] == 0x0A {
                                i += 2
                            } else {
                                i += 1
                            }
                        } else {
                            lastWasCR = true
                            i += 1
                        }
                    } else {
                        i += 1
                    }
                    lineStart = i
                } else {
                    i += 1
                }
            }

            if lineStart < count {
                carry.append(base + lineStart, count: count - lineStart)
            }
            return true
        }
    }

    mutating func flush(onLine: (UnsafeBufferPointer<UInt8>) -> Bool) {
        guard !carry.isEmpty else { return }
        _ = carry.withUnsafeBytes { carryRaw in
            onLine(carryRaw.bindMemory(to: UInt8.self))
        }
        carry.removeAll(keepingCapacity: true)
    }
}

/// Task-level chunk multiplexer (`URLSessionDataDelegate`) attached via `task.delegate` so SSE streams reuse
/// `streamSession`'s exact connection pool and `URLProtocol` stack while delivering `Data` chunks with bounded
/// high/low-watermark backpressure instead of byte-by-byte async iteration.
private final class URLSessionChunkMultiplexer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let highWaterBytes = 1024 * 1024
    private static let lowWaterBytes = 256 * 1024

    private final class DeinitCancelToken: @unchecked Sendable {
        private let onDeinit: @Sendable () -> Void
        init(_ onDeinit: @escaping @Sendable () -> Void) {
            self.onDeinit = onDeinit
        }
        deinit {
            onDeinit()
        }
    }

    private final class Entry {
        let task: URLSessionDataTask
        var responseContinuation: CheckedContinuation<URLResponse, Error>?
        var pendingChunks: [Data] = []
        var readIndex = 0
        var bufferedBytes = 0
        var isSuspended = false
        var completed = false
        var completionError: Error?
        var consumerWaiter: CheckedContinuation<Data?, Error>?
        var isCancelled = false

        init(task: URLSessionDataTask, responseContinuation: CheckedContinuation<URLResponse, Error>) {
            self.task = task
            self.responseContinuation = responseContinuation
        }
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]

    func start(
        _ request: URLRequest,
        on session: URLSession
    ) async throws -> (response: URLResponse, chunks: AsyncThrowingStream<Data, Error>, cancel: @Sendable () -> Void) {
        let keyBox = LockedBox<ObjectIdentifier?>(nil)
        let response: URLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let task = session.dataTask(with: request)
                let key = ObjectIdentifier(task)
                keyBox.withLock { $0 = key }
                let entry = Entry(task: task, responseContinuation: continuation)
                lock.lock()
                entries[key] = entry
                lock.unlock()
                task.delegate = self
                task.resume()
            }
        } onCancel: {
            if let key = keyBox.withLock({ $0 }) {
                self.cancelTask(key: key)
            }
        }

        guard let key = keyBox.withLock({ $0 }) else {
            throw CancellationError()
        }
        let cancel: @Sendable () -> Void = { [weak self] in
            self?.cancelTask(key: key)
        }
        let deinitToken = DeinitCancelToken(cancel)
        let stream = AsyncThrowingStream<Data, Error>(unfolding: { [weak self] in
            _ = deinitToken
            guard let self else { return nil }
            return try await self.nextChunk(for: key)
        })

        return (response, stream, cancel)
    }

    private func nextChunk(for key: ObjectIdentifier) async throws -> Data? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var taskToResume: URLSessionDataTask?
                var immediate: Result<Data?, Error>?

                lock.lock()
                guard let entry = entries[key] else {
                    lock.unlock()
                    continuation.resume(returning: nil)
                    return
                }
                if entry.readIndex < entry.pendingChunks.count {
                    let chunk = entry.pendingChunks[entry.readIndex]
                    entry.pendingChunks[entry.readIndex] = Data()
                    entry.readIndex += 1
                    if entry.readIndex >= entry.pendingChunks.count {
                        entry.pendingChunks.removeAll(keepingCapacity: true)
                        entry.readIndex = 0
                    } else if entry.readIndex >= 32 && entry.readIndex * 2 >= entry.pendingChunks.count {
                        entry.pendingChunks.removeFirst(entry.readIndex)
                        entry.readIndex = 0
                    }
                    entry.bufferedBytes = max(0, entry.bufferedBytes - chunk.count)
                    if entry.isSuspended && !entry.completed && !entry.isCancelled && entry.bufferedBytes <= Self.lowWaterBytes {
                        entry.isSuspended = false
                        taskToResume = entry.task
                    }
                    immediate = .success(chunk)
                } else if entry.completed {
                    entries.removeValue(forKey: key)
                    if let err = entry.completionError {
                        immediate = .failure(err)
                    } else {
                        immediate = .success(nil)
                    }
                } else if Task.isCancelled || entry.isCancelled {
                    entries.removeValue(forKey: key)
                    entry.isCancelled = true
                    entry.completed = true
                    let task = entry.task
                    lock.unlock()
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                    return
                } else {
                    entry.consumerWaiter = continuation
                }
                lock.unlock()

                taskToResume?.resume()
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            self.cancelTask(key: key)
        }
    }

    private func cancelTask(key: ObjectIdentifier) {
        lock.lock()
        guard let entry = entries.removeValue(forKey: key) else {
            lock.unlock()
            return
        }
        entry.isCancelled = true
        entry.completed = true
        entry.pendingChunks.removeAll()
        entry.bufferedBytes = 0
        let task = entry.task
        let respCont = entry.responseContinuation
        entry.responseContinuation = nil
        let waiter = entry.consumerWaiter
        entry.consumerWaiter = nil
        lock.unlock()

        task.cancel()
        respCont?.resume(throwing: CancellationError())
        waiter?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let key = ObjectIdentifier(dataTask)
        lock.lock()
        let entry = entries[key]
        let cont = entry?.responseContinuation
        entry?.responseContinuation = nil
        lock.unlock()
        cont?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let key = ObjectIdentifier(dataTask)
        var waiterToResume: CheckedContinuation<Data?, Error>?
        var shouldSuspend = false

        lock.lock()
        guard let entry = entries[key], !entry.isCancelled else {
            lock.unlock()
            return
        }
        if let waiter = entry.consumerWaiter {
            entry.consumerWaiter = nil
            waiterToResume = waiter
        } else {
            entry.pendingChunks.append(data)
            entry.bufferedBytes += data.count
            if !entry.isSuspended && entry.bufferedBytes >= Self.highWaterBytes {
                entry.isSuspended = true
                shouldSuspend = true
            }
        }
        lock.unlock()

        if shouldSuspend {
            dataTask.suspend()
        }
        waiterToResume?.resume(returning: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let key = ObjectIdentifier(task)
        lock.lock()
        guard let entry = entries[key] else {
            lock.unlock()
            return
        }
        let wasCancelled = entry.isCancelled
        entry.completed = true
        entry.completionError = error
        let respCont = entry.responseContinuation
        entry.responseContinuation = nil
        let waiter = entry.consumerWaiter
        entry.consumerWaiter = nil
        if entry.readIndex >= entry.pendingChunks.count {
            if waiter != nil || respCont != nil || wasCancelled {
                entries.removeValue(forKey: key)
            }
        }
        lock.unlock()

        if let error {
            respCont?.resume(throwing: error)
            waiter?.resume(throwing: error)
        } else {
            if let respCont {
                respCont.resume(throwing: wasCancelled ? CancellationError() : URLError(.networkConnectionLost))
            }
            waiter?.resume(returning: nil)
        }
    }
}

enum SSEStreamWatchdogError: Error, Sendable {
    case idleTimeout
}

private struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

public extension CodeStreamEvent {
    /// Synthetic terminal event emitted when a thread stream receives HTTP 401 or 403 so callers stop retrying until
    /// credentials are refreshed.
    static func unauthorized(threadId: String, detail: String? = nil) -> CodeStreamEvent {
        CodeStreamEvent(type: "error", threadId: threadId, error: detail ?? "unauthorized")
    }
}

public struct CodeCLISessionImportResponse: Codable, Sendable, Equatable {
    public let project: CodeProject
    public let thread: CodeThread
    public let messages: [CodeMessage]

    public init(project: CodeProject, thread: CodeThread, messages: [CodeMessage]) {
        self.project = project
        self.thread = thread
        self.messages = messages
    }
}

/// Result of a conditional (`If-None-Match` / `ETag`) HTTP fetch.
public enum ConditionalFetchResult<Value: Sendable>: Sendable {
    case modified(Value)
    case notModified

    public var value: Value? {
        if case .modified(let value) = self { return value }
        return nil
    }

    public var isNotModified: Bool {
        if case .notModified = self { return true }
        return false
    }
}

extension ConditionalFetchResult: Equatable where Value: Equatable {}

public protocol MorphTransport: Sendable {
    func createVoiceTranscriptionSession(_ request: VoiceTranscriptionSessionRequest) async throws -> VoiceTranscriptionSession
    func fetchProviderKeys() async throws -> ProviderKeysStatusResponse
    func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse
    func fetchCustomProviders() async throws -> CustomProvidersListResponse
    func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse
    func deleteCustomProvider(id: String) async throws
    func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse
    func fetchCodeState() async throws -> MorphCodeStateSnapshot
    func fetchCodeModels() async throws -> [CodeModelOption]
    func createCodeProject(
        name: String,
        workspacePath: String?,
        repoUrl: String?,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject
    func deleteCodeProject(id: String) async throws
    func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        worktree: Bool,
        baseBranch: String?,
        titleStyle: CodeTitleStyle?,
        titleFormat: String?,
        idempotencyKey: String?
    ) async throws -> CodeThread
    func deleteCodeThread(id: String) async throws
    /// Exports a redacted portable handoff of a thread plus a prefill-only `morph://code/new` link (ENG-7637).
    func createCodeThreadHandoff(threadId: String, maxMessages: Int?, title: String?, note: String?) async throws -> CodePortableHandoff
    /// Creates a new idle thread from a handoff summary; never starts a turn. `prefillPrompt` seeds the composer.
    func createCodeThreadFromHandoff(
        projectId: String,
        title: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        executionTarget: CodeExecutionTarget?,
        summaryMarkdown: String,
        titleStyle: CodeTitleStyle?,
        titleFormat: String?
    ) async throws -> CodeCreateFromHandoffResponse
    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse
    /// Starts a turn with passages the member quoted. A daemon without the `quotes` capability ignores the field,
    /// so callers write the quotes into the prompt for one (`CodeQuote.inlined`) and send none here.
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeSendMessageResponse
    /// Starts a turn with the threads, pull requests, projects and models the member referenced. A transport that
    /// predates references writes them into the prompt (`CodeContextReference.inlined`).
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeSendMessageResponse
    func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse
    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval
    func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent>
    func cancelCodeThread(threadId: String) async throws
    func markCodeThreadRead(threadId: String) async throws
    // Scheduled tasks
    func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule
    func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule
    func deleteCodeSchedule(id: String) async throws
    /// Runs a scheduled task now without moving its next run.
    func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse
    /// Marks a thread's last turn as not seen yet, the way Mail marks a message unread.
    func markCodeThreadUnread(threadId: String) async throws -> CodeThread
    /// Puts a thread away (`archived` true) or brings it back into the list.
    func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread
    func renameCodeThread(threadId: String, title: String) async throws -> CodeThread
    /// Saves the model, effort and permission mode picked in a thread's composer on the thread.
    func updateCodeThreadComposerSettings(
        threadId: String,
        model: String,
        reasoningEffort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) async throws -> CodeThread
    /// The folders inside one folder of the member's Mac, or its home folder for a nil path.
    func listMacFolders(path: String?) async throws -> MacFolderListing
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse
    /// Sends a request with passages the member quoted into a running turn or after it, as mode says.
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeFollowUpResponse
    /// Sends a request with the threads, pull requests, projects and models the member referenced into a running
    /// turn or after it, as mode says.
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeFollowUpResponse
    /// Switches the model, effort, or access mode of a running turn immediately (interrupt & handoff), or
    /// updates the thread's saved settings when idle.
    func switchCodeThreadModel(
        threadId: String,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        accessMode: CodeAccessMode?,
        idempotencyKey: String?
    ) async throws -> CodeSwitchModelResponse
    func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread
    func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread
    /// Puts the listed queued requests first, in that order.
    func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread
    /// Sends a queued request without waiting for the running turn to end.
    func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse
    /// Edits a request: the conversation goes back to before it, with the files when restoreFiles is set, and the
    /// edited request runs from there.
    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse
    /// Edits a request and runs it again with the passages it quotes.
    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse
    /// Puts back the files the turn or revert behind a message changed.
    func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse
    func uploadCodeFile(projectId: String, threadId: String?, name: String, mimeType: String, dataBase64: String, idempotencyKey: String?) async throws -> CodeUploadResponse
    func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String]
    func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus
    /// ENG-7636: git status in an attached sibling repo. `repoId` nil, empty or `primary` is the primary workspace.
    func fetchCodeGitStatus(projectId: String, threadId: String?, repoId: String?) async throws -> CodeGitStatus
    func fetchCodeProjectRepos(projectId: String) async throws -> CodeProjectReposResponse
    func addCodeProjectRepo(projectId: String, path: String, name: String?, defaultBranch: String?) async throws -> CodeAddProjectRepoResponse
    func removeCodeProjectRepo(projectId: String, repoId: String) async throws -> CodeRemoveProjectRepoResponse
    func syncCodeThreadWorktrees(threadId: String) async throws -> CodeSyncWorktreesResponse
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse
    func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus
    func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool) async throws -> CodeGitFileDiff
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool, repoId: String?) async throws -> CodeGitFileDiff
    func stageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?, hunkProof: String?) async throws -> CodeGitStatus
    func unstageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?, hunkProof: String?) async throws -> CodeGitStatus
    func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int, hunkProof: String) async throws -> CodeGitStatus
    func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse
    func answerCodeQuestion(questionId: String, action: String, answers: [String: [String]], attachments: [CodeQuestionAttachment]?) async throws -> CodeUserQuestion
    func forkCodeThread(threadId: String, messageId: String?, title: String?) async throws -> CodeForkThreadResponse
    func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int, rows: Int) async throws -> CodeTerminalSession
    func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent>
    func sendCodeTerminalInput(sessionId: String, data: String) async throws
    func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws
    func closeCodeTerminalSession(sessionId: String) async throws
    func fetchRawData(path: String) async throws -> Data
    func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse
    func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse
    /// One page of a thread's conversation: the `limit` messages before the message `before`, or the latest ones.
    func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse
    /// Conditional/delta fetch of a thread's messages (`If-None-Match` -> `.notModified`, optional `?after=` delta).
    func fetchCodeMessagesPageIfModified(threadId: String, before: String?, limit: Int?, after: String?) async throws -> ConditionalFetchResult<CodeMessagesDeltaResponse>
    /// Forks a thread up to a message, in a new worktree on its own branch when `createWorktree` is set.
    func forkCodeThread(threadId: String, upToMessageId: String?, createWorktree: Bool, branch: String?, baseBranch: String?) async throws -> CodeForkThreadResponse
    /// Opens a side chat on a thread: a hidden, read-only child thread that starts from the thread's context. A nil
    /// model or effort takes the thread's.
    func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread
    /// Continues a side chat as a thread of its own, with the parent's conversation it knew in front of its messages.
    func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse
    func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread
    /// Decides an approval with a note the agent reads, or with `allow_prefix` and the prefix to remember. `scope` is
    /// "project" or "global" for a prefix rule.
    func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval
    func fetchCodeApprovalRules() async throws -> [CodeApprovalRule]
    func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule
    func deleteCodeApprovalRule(id: String) async throws
    func gitPush(projectId: String, threadId: String?, remote: String?, branch: String?, setUpstream: Bool, forceWithLease: Bool) async throws -> CodeGitOpResponse
    func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse
    func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse
    /// `action` is push, pop, apply, drop or list.
    func gitStash(projectId: String, threadId: String?, action: String, message: String?, includeUntracked: Bool) async throws -> CodeGitOpResponse
    func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff
    func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String
    func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse
    func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse
    /// The project's pull requests for the composer's `#PR` picker, the thread's own first.
    func fetchCodeGitPRs(projectId: String, query: String?, threadId: String?, limit: Int) async throws -> CodeGitPRListResponse
    func createCodeGitPR(projectId: String, threadId: String?, title: String, body: String, base: String?, draft: Bool) async throws -> CodeGitOpResponse
    /// `method` is merge, squash or rebase.
    func mergeCodeGitPR(projectId: String, threadId: String?, number: Int?, method: String, deleteBranch: Bool) async throws -> CodeGitOpResponse
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, threadId: String?, copyEnv: Bool, runSetup: Bool) async throws -> CodeWorktreeResponse
    func removeCodeWorktree(projectId: String, worktreePath: String, branch: String?, deleteBranch: Bool, force: Bool) async throws -> CodeGitOpResponse
    /// Brings a worktree's work onto `targetBranch`. `mode` is merge, squash or cherry-pick.
    func applyCodeWorktree(projectId: String, threadId: String?, worktreePath: String, targetBranch: String?, mode: String) async throws -> CodeGitOpResponse
    func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse
    func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem]
    func fetchCodeSkills(projectId: String?, scope: String?, includeBody: Bool) async throws -> [CodeSkillItem]
    func fetchCodeSkill(slug: String, allowReadOnly: Bool, projectId: String?) async throws -> CodeSkillDetail
    func saveCodeSkill(slug: String, description: String, body: String, content: String?) async throws -> CodeSkillDetail
    func saveCodeSkill(slug: String, description: String, body: String, content: String?, shared: Bool?) async throws -> CodeSkillDetail
    func saveCodeSkill(slug: String, description: String, body: String, content: String?, shared: Bool?, autoInvoke: Bool?) async throws -> CodeSkillDetail
    func setCodeSkillShared(slug: String, shared: Bool) async throws -> CodeSkillDetail
    func setCodeSkillAutoInvoke(slug: String, autoInvoke: Bool) async throws -> CodeSkillDetail
    func deleteCodeSkill(slug: String) async throws
    func syncCodeAccountSkills(_ skills: [CodeSkillSyncEntry]) async throws -> [CodeSkillItem]
    func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig
    func saveCodeHarnessConfig(projectId: String?, agentsMd: String?, mcpServers: [CodeMCPServerConfig]?) async throws -> CodeHarnessConfig
    /// Saves the harness settings with the hooks, permission rules, auto-compact and network sandbox. A nil field
    /// leaves the saved value as it is.
    func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig
    func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig
    func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig
    func saveCodeComposerDefaults(
        defaultModel: String?,
        effortByModel: [String: String]?
    ) async throws -> CodeHarnessConfig
    /// Saves the member's thread title auto-refresh switch in the harness settings.
    func saveCodeTitleAutoRefresh(_ enabled: Bool) async throws -> CodeHarnessConfig
    func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript]
    func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript]
    func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse
    func fetchCodeProjectConfig(projectId: String) async throws -> CodeProjectConfig
    func updateCodeProjectConfig(projectId: String, patch: CodeProjectConfigPatch) async throws -> CodeProjectConfigUpdateResponse
    func cleanupCodeProjectWorktrees(projectId: String) async throws -> CodeWorktreeCleanupResult
    func fetchCodePreviewStatus(projectId: String?, threadId: String?, includeLogs: Bool) async throws -> CodePreviewStatusResponse
    func startCodePreview(_ request: CodePreviewStartRequest) async throws -> CodePreviewStatusResponse
    func stopCodePreview(sessionId: String?, sleepOnly: Bool, stopAll: Bool) async throws -> CodePreviewStopResponse
    func heartbeatCodePreview(sessionId: String?, focused: Bool) async throws -> CodePreviewSession
    func fetchCodePreviewLogs(sessionId: String?) async throws -> CodePreviewLogsResponse
    func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth
    // Parity v2: plan approvals, PR review and CI logs, commit history, AI review and CLI sessions.
    /// Decides an approval as before. A plan approval also carries the access mode the thread switches to and whether
    /// the conversation so far is cleared.
    func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval
    func decideCodeApprovalWithThread(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApprovalDecisionResponse
    func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails
    /// The log of a PR's failing check, or of `check`, cut to its last `tailLines` lines.
    func fetchCodeGitPRCILogs(projectId: String, threadId: String?, number: Int?, check: String?, tailLines: Int?) async throws -> CodeGitCILogResponse
    /// Replies on a review thread, resolving it when `resolve` is set, or comments on the PR when there is no thread.
    func replyCodeGitPR(projectId: String, threadId: String?, number: Int?, reviewThreadId: String?, body: String, resolve: Bool) async throws -> CodeGitOpResponse
    func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry]
    func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff
    /// Asks a model to review the changes. `scope` is working (uncommitted changes) or branch (against `baseBranch`).
    func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse
    /// Claude Code and Codex CLI sessions on the machine. `provider` is claude, codex or all.
    func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary]
    func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse
    /// The CLI command that continues a thread in its own CLI, when there is one.
    func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff
    // Wave 1A/1B T3 Code parity: direct token, settle/snooze, title regen, delegation, PR watch/guide, events, one-shot schedules.
    func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot
    func fetchCodeStateIfModified(timeoutInterval: TimeInterval?, force: Bool) async throws -> ConditionalFetchResult<MorphCodeStateSnapshot>
    func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread
    func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread
    func snoozeCodeThreadUntilSchedule(threadId: String, scheduleId: String) async throws -> CodeThread
    func smartSnoozeCodeThread(threadId: String, input: CodeThreadSnoozeInput) async throws -> CodeThreadSnoozeResponse
    func dismissCodeThreadReview(threadId: String) async throws -> CodeThread
    func requestCodeThreadReview(threadId: String, reason: String?) async throws -> CodeThread
    func regenerateCodeThreadTitle(
        threadId: String,
        titleStyle: CodeTitleStyle?,
        titleFormat: String?
    ) async throws -> CodeThread
    func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool,
        model: String?,
        effort: String?,
        accessMode: String?
    ) async throws -> CodeThread
    func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread]
    func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws
    func fetchCodeSwarm(threadId: String) async throws -> CodeSwarmState?
    func killCodeSwarmWorker(threadId: String, name: String, removeWorktree: Bool) async throws -> CodeSwarmWorker
    func watchCodePR(threadId: String, url: String?, repo: String?, number: Int?, until: String) async throws -> CodeThread
    func unwatchCodePR(threadId: String, url: String?, number: Int?) async throws -> CodeThread
    func fetchCodePRGuide(threadId: String, generate: Bool) async throws -> CodePRGuide
    func streamCodeEvents() -> AsyncThrowingStream<String, Error>
    func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String?,
        runAt: String?,
        afterSeconds: Int?,
        timezone: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        accessMode: CodeAccessMode?
    ) async throws -> CodeSchedule
    // MARK: Local Personal Memory (`/v1/code/memory/*`)
    func setCodeThreadMemoryMode(threadId: String, mode: CodeMemoryMode) async throws -> CodeThread
    func fetchCodeMemoryConfig() async throws -> CodeMemoryConfig
    func updateCodeMemoryConfig(_ config: CodeMemoryConfig) async throws -> CodeMemoryConfig
    func fetchCodeMemoryStatus() async throws -> CodeMemoryStatus
    func fetchCodeMemoryItems(scope: CodeMemoryScope?, repoKey: String?, status: CodeMemoryItemStatus?, query: String?, limit: Int?) async throws -> [CodeMemoryItem]
    func createCodeMemoryItem(_ input: CodeMemoryItemCreateInput) async throws -> CodeMemoryItem
    func patchCodeMemoryItem(id: String, input: CodeMemoryItemPatchInput) async throws -> CodeMemoryItem
    func deleteCodeMemoryItem(id: String) async throws
    func fetchCodeMemorySummaries(repoKey: String?) async throws -> CodeMemorySummaries
    func updateCodeMemorySummary(scope: CodeMemoryScope, repoKey: String?, document: String, content: String) async throws
    func fetchCodeMemoryRollouts(repoKey: String?, limit: Int?) async throws -> [CodeMemoryRollout]
    func fetchCodeMemoryRollout(slug: String) async throws -> CodeMemoryRollout
    func fetchCodeMemoryRuns(limit: Int?) async throws -> [CodeMemoryRun]
    func fetchCodeMemorySnapshots() async throws -> [CodeMemorySnapshot]
    func triggerCodeMemoryExtract(threadId: String?, force: Bool) async throws -> CodeMemoryExtractResult
    func triggerCodeMemoryConsolidate(force: Bool) async throws -> CodeMemoryConsolidateResult
    func rollbackCodeMemorySnapshot(snapshotId: String) async throws
    func resetCodeMemory() async throws
    // MARK: Checkpointed workflows & general webhooks (`/v1/code/workflows`, `/v1/code/workflow-runs`, ENG-7608)
    func listCodeThreadGroups() async throws -> [CodeThreadGroup]
    func createCodeThreadGroup(name: String, threadIds: [String]) async throws -> CodeThreadGroup
    func updateCodeThreadGroup(id: String, name: String?, sortOrder: Int?, collapsed: Bool?) async throws -> CodeThreadGroup
    func deleteCodeThreadGroup(id: String) async throws
    func assignCodeThreadToGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup
    func removeCodeThreadFromGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup
    func fetchCodeWorkflows() async throws -> [CodeWorkflowDefinition]
    func createCodeWorkflow(_ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition
    func updateCodeWorkflow(id: String, _ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition
    func deleteCodeWorkflow(id: String) async throws
    /// Replaces a webhook workflow's secret token, so the old hook URL stops starting runs.
    func rotateCodeWorkflowHook(id: String) async throws -> CodeWorkflowDefinition
    func triggerCodeWorkflow(id: String, _ input: CodeWorkflowTriggerRequest) async throws -> CodeWorkflowTriggerResponse
    /// The member's runs, newest first; `needsInput` keeps only runs waiting on an ask step.
    func fetchCodeWorkflowRuns(workflowId: String?, status: String?, needsInput: Bool, limit: Int?) async throws -> [CodeWorkflowRun]
    /// Answers the ask step a run is waiting on.
    func signalCodeWorkflowRun(runId: String, choice: String?, reason: String?) async throws -> CodeWorkflowRun
    func cancelCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun
    /// Continues a failed or interrupted run from its last checkpoint.
    func resumeCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun
    // MARK: Persistent thread goal (`/v1/code/threads/{id}/goal`, ENG-7625)
    /// The thread's `/goal` objective, or nil when it has none.
    func getCodeThreadGoal(threadId: String) async throws -> CodeThreadGoal?
    /// Replaces the thread's goal (`PUT`); `status` nil lets the daemon default to `active`.
    func setCodeThreadGoal(threadId: String, text: String, criteria: [String]?, status: CodeThreadGoalStatus?) async throws -> CodeThreadGoal
    /// Changes only the given fields of the thread's goal (`PATCH`).
    func updateCodeThreadGoal(threadId: String, text: String?, criteria: [String]?, status: CodeThreadGoalStatus?) async throws -> CodeThreadGoal
    func clearCodeThreadGoal(threadId: String) async throws
    // MARK: Named workspace snapshots (`/v1/code/threads/{id}/snapshots`, ENG-7638)
    /// The thread's named snapshots, newest first.
    func listCodeWorkspaceSnapshots(threadId: String) async throws -> [CodeWorkspaceSnapshot]
    func createCodeWorkspaceSnapshot(threadId: String, title: String, note: String?) async throws -> CodeWorkspaceSnapshot
    /// Compares a snapshot with the thread's live working folder.
    func getCodeWorkspaceSnapshotDiff(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotDiff
    /// Puts the working folder back to a snapshot, saving the live folder first unless nothing changed.
    func restoreCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotRestoreResult
    func deleteCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws
}

public extension MorphTransport {
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: CodeQuote.inlined(quotes ?? [], into: prompt),
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: CodeQuote.inlined(quotes ?? [], into: prompt),
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: inputSource == .voice ? VoiceInputHint.inlined(into: prompt) : prompt,
            quotes: quotes,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: inputSource == .voice ? VoiceInputHint.inlined(into: prompt) : prompt,
            quotes: quotes,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: CodeContextReference.inlined(references ?? [], into: prompt),
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: idempotencyKey
        )
    }

    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: CodeContextReference.inlined(references ?? [], into: prompt),
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: idempotencyKey
        )
    }

    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        try await rewindCodeThread(
            threadId: threadId,
            messageId: messageId,
            prompt: CodeQuote.inlined(quotes ?? [], into: prompt),
            restoreFiles: restoreFiles,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }
}

public extension MorphTransport {
    func createVoiceTranscriptionSession(_ request: VoiceTranscriptionSessionRequest) async throws -> VoiceTranscriptionSession {
        throw SyncError.httpStatus(501)
    }

    func fetchProviderKeys() async throws -> ProviderKeysStatusResponse {
        ProviderKeysStatusResponse()
    }

    func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse {
        throw SyncError.httpStatus(501)
    }

    /// Backward-compatible overload for callers passing legacy `projectAgentsMd` before UI migration.
    func saveCodeHarnessConfig(
        projectId: String? = nil,
        agentsMd: String? = nil,
        projectAgentsMd: String?,
        mcpServers: [CodeMCPServerConfig]? = nil,
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil
    ) async throws -> CodeHarnessConfig {
        try await saveCodeHarnessConfig(
            projectId: projectId,
            agentsMd: agentsMd,
            mcpServers: mcpServers,
            hooks: hooks,
            permissionRules: permissionRules,
            autoCompactEnabled: autoCompactEnabled,
            autoCompactTokens: autoCompactTokens,
            networkSandbox: networkSandbox
        )
    }

    /// Backward-compatible overload for callers using pre-slug skill save signature.
    func saveCodeSkill(name: String, description: String, content: String, projectId: String?) async throws -> CodeSkillItem {
        let detail = try await saveCodeSkill(
            slug: name,
            description: description,
            body: content,
            content: content,
            shared: false,
            autoInvoke: false
        )
        return detail.asItem
    }

    /// Backward-compatible overload for callers using pre-slug skill delete signature.
    func deleteCodeSkill(name: String, projectId: String?) async throws {
        try await deleteCodeSkill(slug: name)
    }

    /// Backward-compatible overloads for git hunk actions without hunkProof.
    func stageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus {
        try await stageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: nil)
    }

    func unstageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?) async throws -> CodeGitStatus {
        try await unstageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: nil)
    }

    func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int) async throws -> CodeGitStatus {
        try await discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunkIndex, hunkProof: "")
    }
    func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        CustomProvidersListResponse(providers: [], presets: [])
    }
    func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCustomProvider(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeState() async throws -> MorphCodeStateSnapshot {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeModels() async throws -> [CodeModelOption] {
        CodeModelOption.catalog
    }
    func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeProject(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil,
        idempotencyKey: String? = nil
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeThread(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeThreadHandoff(threadId: String, maxMessages: Int?, title: String?, note: String?) async throws -> CodePortableHandoff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeThreadFromHandoff(
        projectId: String,
        title: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        executionTarget: CodeExecutionTarget?,
        summaryMarkdown: String,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeCreateFromHandoffResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil
    ) async throws -> CodeSendMessageResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        AsyncStream { $0.finish() }
    }
    func cancelCodeThread(threadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func markCodeThreadRead(threadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeSchedule(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func markCodeThreadUnread(threadId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func renameCodeThread(threadId: String, title: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeThreadComposerSettings(
        threadId: String,
        model: String,
        reasoningEffort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func listMacFolders(path: String?) async throws -> MacFolderListing {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func switchCodeThreadModel(
        threadId: String,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        accessMode: CodeAccessMode?,
        idempotencyKey: String? = nil
    ) async throws -> CodeSwitchModelResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func uploadCodeFile(projectId: String, threadId: String?, name: String, mimeType: String, dataBase64: String, idempotencyKey: String? = nil) async throws -> CodeUploadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        []
    }
    func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitStatus(projectId: String, threadId: String?, repoId: String?) async throws -> CodeGitStatus {
        guard let repoId = codeRepoQueryValue(repoId) else {
            return try await fetchCodeGitStatus(projectId: projectId, threadId: threadId)
        }
        _ = repoId
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeProjectRepos(projectId: String) async throws -> CodeProjectReposResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func addCodeProjectRepo(projectId: String, path: String, name: String?, defaultBranch: String?) async throws -> CodeAddProjectRepoResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func removeCodeProjectRepo(projectId: String, repoId: String) async throws -> CodeRemoveProjectRepoResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func syncCodeThreadWorktrees(threadId: String) async throws -> CodeSyncWorktreesResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool) async throws -> CodeGitFileDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool, repoId: String?) async throws -> CodeGitFileDiff {
        guard codeRepoQueryValue(repoId) != nil else {
            return try await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged)
        }
        throw SyncError.httpStatus(501, "unsupported")
    }
    func stageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?, hunkProof: String?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func unstageCodeGit(projectId: String, threadId: String?, path: String?, all: Bool, hunkIndex: Int?, hunkProof: String?) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int, hunkProof: String) async throws -> CodeGitStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func answerCodeQuestion(questionId: String, action: String, answers: [String: [String]], attachments: [CodeQuestionAttachment]?) async throws -> CodeUserQuestion {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// Source-compatible overload for callers that do not send attachments.
    func answerCodeQuestion(questionId: String, action: String = "accept", answers: [String: [String]]) async throws -> CodeUserQuestion {
        try await answerCodeQuestion(questionId: questionId, action: action, answers: answers, attachments: nil)
    }
    func forkCodeThread(threadId: String, messageId: String?, title: String?) async throws -> CodeForkThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int, rows: Int) async throws -> CodeTerminalSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        AsyncStream { $0.finish() }
    }
    func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func closeCodeTerminalSession(sessionId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchRawData(path: String) async throws -> Data {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A transport without pages answers the first page with the whole conversation.
    func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse {
        guard before == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await fetchCodeMessages(threadId: threadId)
    }
    func fetchCodeMessagesPageIfModified(
        threadId: String,
        before: String? = nil,
        limit: Int? = nil,
        after: String? = nil
    ) async throws -> ConditionalFetchResult<CodeMessagesDeltaResponse> {
        let res = try await fetchCodeMessagesPage(threadId: threadId, before: before, limit: limit)
        return .modified(
            CodeMessagesDeltaResponse(
                thread: res.thread,
                messages: res.messages,
                artifacts: res.artifacts,
                approvals: res.approvals,
                hasMore: res.hasMore,
                totalCount: res.totalCount,
                cursorInvalidated: res.cursorInvalidated,
                isDelta: false
            )
        )
    }
    /// A plain fork goes through the older fork call; one in a new worktree needs a transport that knows it.
    func forkCodeThread(threadId: String, upToMessageId: String?, createWorktree: Bool, branch: String?, baseBranch: String?) async throws -> CodeForkThreadResponse {
        guard !createWorktree, branch == nil, baseBranch == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await forkCodeThread(threadId: threadId, messageId: upToMessageId, title: nil)
    }
    func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A decision with no note or prefix goes through the older decide call.
    func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval {
        guard reason == nil, prefix == nil, scope == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await decideCodeApproval(id: id, decision: decision)
    }
    func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeApprovalRule(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitPush(projectId: String, threadId: String?, remote: String?, branch: String?, setUpstream: Bool, forceWithLease: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func gitStash(projectId: String, threadId: String?, action: String, message: String?, includeUntracked: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A plain commit goes through the older commit call; amending needs a transport that knows it.
    func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        guard !amend else { throw SyncError.httpStatus(501, "unsupported") }
        return try await commitCodeGit(projectId: projectId, threadId: threadId, message: message)
    }
    func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitPRs(projectId: String, query: String?, threadId: String?, limit: Int) async throws -> CodeGitPRListResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeGitPR(projectId: String, threadId: String?, title: String, body: String, base: String?, draft: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func mergeCodeGitPR(projectId: String, threadId: String?, number: Int?, method: String, deleteBranch: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A worktree for no thread goes through the older worktree call, which neither copies env files nor runs setup.
    func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, threadId: String?, copyEnv: Bool, runSetup: Bool) async throws -> CodeWorktreeResponse {
        guard threadId == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await createCodeWorktree(projectId: projectId, branch: branch, baseBranch: baseBranch, createThread: false, model: nil)
    }
    func removeCodeWorktree(projectId: String, worktreePath: String, branch: String?, deleteBranch: Bool, force: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func applyCodeWorktree(projectId: String, threadId: String?, worktreePath: String, targetBranch: String?, mode: String) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeSkills(projectId: String?, scope: String?, includeBody: Bool) async throws -> [CodeSkillItem] {
        guard scope == nil, !includeBody else {
            throw SyncError.httpStatus(501, "unsupported")
        }
        return try await fetchCodeSkills(projectId: projectId)
    }
    func fetchCodeSkill(slug: String, allowReadOnly: Bool, projectId: String?) async throws -> CodeSkillDetail {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeSkill(slug: String, description: String, body: String, content: String?) async throws -> CodeSkillDetail {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeSkill(slug: String, description: String, body: String, content: String?, shared: Bool?) async throws -> CodeSkillDetail {
        guard shared == nil else {
            throw SyncError.httpStatus(501, "unsupported")
        }
        return try await saveCodeSkill(slug: slug, description: description, body: body, content: content)
    }
    func saveCodeSkill(slug: String, description: String, body: String, content: String?, shared: Bool?, autoInvoke: Bool?) async throws -> CodeSkillDetail {
        guard autoInvoke == nil else {
            throw SyncError.httpStatus(501, "unsupported")
        }
        return try await saveCodeSkill(slug: slug, description: description, body: body, content: content, shared: shared)
    }
    func setCodeSkillShared(slug: String, shared: Bool) async throws -> CodeSkillDetail {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func setCodeSkillAutoInvoke(slug: String, autoInvoke: Bool) async throws -> CodeSkillDetail {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeSkill(slug: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func syncCodeAccountSkills(_ skills: [CodeSkillSyncEntry]) async throws -> [CodeSkillItem] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeHarnessConfig(projectId: String?, agentsMd: String?, mcpServers: [CodeMCPServerConfig]?) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A save with none of the newer fields goes through the save call before them.
    func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig {
        guard hooks == nil, permissionRules == nil, autoCompactEnabled == nil, autoCompactTokens == nil, networkSandbox == nil else {
            throw SyncError.httpStatus(501, "unsupported")
        }
        return try await saveCodeHarnessConfig(projectId: projectId, agentsMd: agentsMd, mcpServers: mcpServers)
    }
    func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeComposerDefaults(
        defaultModel: String?,
        effortByModel: [String: String]?
    ) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeTitleAutoRefresh(_ enabled: Bool) async throws -> CodeHarnessConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeProjectConfig(projectId: String) async throws -> CodeProjectConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeProjectConfig(projectId: String, patch: CodeProjectConfigPatch) async throws -> CodeProjectConfigUpdateResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func cleanupCodeProjectWorktrees(projectId: String) async throws -> CodeWorktreeCleanupResult {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodePreviewStatus(projectId: String?, threadId: String?, includeLogs: Bool) async throws -> CodePreviewStatusResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func startCodePreview(_ request: CodePreviewStartRequest) async throws -> CodePreviewStatusResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func stopCodePreview(sessionId: String?, sleepOnly: Bool = false, stopAll: Bool = false) async throws -> CodePreviewStopResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func heartbeatCodePreview(sessionId: String?, focused: Bool = true) async throws -> CodePreviewSession {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodePreviewLogs(sessionId: String?) async throws -> CodePreviewLogsResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        throw SyncError.httpStatus(501, "unsupported")
    }
    /// A decision with no plan fields goes through the decide call before them.
    func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval {
        guard targetAccessMode == nil, clearContext == nil else { throw SyncError.httpStatus(501, "unsupported") }
        return try await decideCodeApproval(id: id, decision: decision, reason: reason, prefix: prefix, scope: scope)
    }
    func decideCodeApprovalWithThread(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApprovalDecisionResponse {
        let approval = try await decideCodeApproval(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: targetAccessMode,
            clearContext: clearContext
        )
        return CodeApprovalDecisionResponse(approval: approval)
    }
    func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitPRCILogs(projectId: String, threadId: String?, number: Int?, check: String?, tailLines: Int?) async throws -> CodeGitCILogResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func replyCodeGitPR(projectId: String, threadId: String?, number: Int?, reviewThreadId: String?, body: String, resolve: Bool) async throws -> CodeGitOpResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot {
        try await fetchCodeState()
    }
    func fetchCodeStateIfModified(
        timeoutInterval: TimeInterval? = nil,
        force: Bool = false
    ) async throws -> ConditionalFetchResult<MorphCodeStateSnapshot> {
        .modified(try await fetchCodeState(timeoutInterval: timeoutInterval))
    }
    func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func snoozeCodeThreadUntilSchedule(threadId: String, scheduleId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func smartSnoozeCodeThread(threadId: String, input: CodeThreadSnoozeInput) async throws -> CodeThreadSnoozeResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func dismissCodeThreadReview(threadId: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func requestCodeThreadReview(threadId: String, reason: String?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func regenerateCodeThreadTitle(
        threadId: String,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool,
        model: String?,
        effort: String?,
        accessMode: String?
    ) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeSwarm(threadId: String) async throws -> CodeSwarmState? {
        nil
    }
    func killCodeSwarmWorker(threadId: String, name: String, removeWorktree: Bool) async throws -> CodeSwarmWorker {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func watchCodePR(threadId: String, url: String?, repo: String?, number: Int?, until: String) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func unwatchCodePR(threadId: String, url: String?, number: Int?) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodePRGuide(threadId: String, generate: Bool) async throws -> CodePRGuide {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish() }
    }
    func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil
    ) async throws -> CodeSchedule {
        try await createCodeSchedule(
            CodeScheduleInput(
                title: title,
                prompt: prompt,
                projectId: projectId,
                threadId: threadId,
                timezone: timezone,
                model: model,
                reasoningEffort: reasoningEffort,
                accessMode: accessMode,
                enabled: true,
                runAt: runAt,
                afterSeconds: afterSeconds
            )
        )
    }
    func setCodeThreadMemoryMode(threadId: String, mode: CodeMemoryMode) async throws -> CodeThread {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryConfig() async throws -> CodeMemoryConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeMemoryConfig(_ config: CodeMemoryConfig) async throws -> CodeMemoryConfig {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryStatus() async throws -> CodeMemoryStatus {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryItems(scope: CodeMemoryScope?, repoKey: String?, status: CodeMemoryItemStatus?, query: String?, limit: Int?) async throws -> [CodeMemoryItem] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeMemoryItem(_ input: CodeMemoryItemCreateInput) async throws -> CodeMemoryItem {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func patchCodeMemoryItem(id: String, input: CodeMemoryItemPatchInput) async throws -> CodeMemoryItem {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeMemoryItem(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemorySummaries(repoKey: String?) async throws -> CodeMemorySummaries {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeMemorySummary(scope: CodeMemoryScope, repoKey: String?, document: String, content: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryRollouts(repoKey: String?, limit: Int?) async throws -> [CodeMemoryRollout] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryRollout(slug: String) async throws -> CodeMemoryRollout {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemoryRuns(limit: Int?) async throws -> [CodeMemoryRun] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeMemorySnapshots() async throws -> [CodeMemorySnapshot] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func triggerCodeMemoryExtract(threadId: String?, force: Bool) async throws -> CodeMemoryExtractResult {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func triggerCodeMemoryConsolidate(force: Bool) async throws -> CodeMemoryConsolidateResult {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func rollbackCodeMemorySnapshot(snapshotId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func resetCodeMemory() async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func listCodeThreadGroups() async throws -> [CodeThreadGroup] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeThreadGroup(name: String, threadIds: [String]) async throws -> CodeThreadGroup {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeThreadGroup(id: String, name: String?, sortOrder: Int?, collapsed: Bool?) async throws -> CodeThreadGroup {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeThreadGroup(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func assignCodeThreadToGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func removeCodeThreadFromGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeWorkflows() async throws -> [CodeWorkflowDefinition] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeWorkflow(_ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeWorkflow(id: String, _ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeWorkflow(id: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func rotateCodeWorkflowHook(id: String) async throws -> CodeWorkflowDefinition {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func triggerCodeWorkflow(id: String, _ input: CodeWorkflowTriggerRequest) async throws -> CodeWorkflowTriggerResponse {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func fetchCodeWorkflowRuns(workflowId: String?, status: String?, needsInput: Bool, limit: Int?) async throws -> [CodeWorkflowRun] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func signalCodeWorkflowRun(runId: String, choice: String?, reason: String?) async throws -> CodeWorkflowRun {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func cancelCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func resumeCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func getCodeThreadGoal(threadId: String) async throws -> CodeThreadGoal? {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func setCodeThreadGoal(threadId: String, text: String, criteria: [String]?, status: CodeThreadGoalStatus?) async throws -> CodeThreadGoal {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func updateCodeThreadGoal(threadId: String, text: String?, criteria: [String]?, status: CodeThreadGoalStatus?) async throws -> CodeThreadGoal {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func clearCodeThreadGoal(threadId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func listCodeWorkspaceSnapshots(threadId: String) async throws -> [CodeWorkspaceSnapshot] {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func createCodeWorkspaceSnapshot(threadId: String, title: String, note: String?) async throws -> CodeWorkspaceSnapshot {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func getCodeWorkspaceSnapshotDiff(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotDiff {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func restoreCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotRestoreResult {
        throw SyncError.httpStatus(501, "unsupported")
    }
    func deleteCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws {
        throw SyncError.httpStatus(501, "unsupported")
    }
}

public enum SyncError: Error, LocalizedError, Sendable {
    case httpStatus(Int, String? = nil)
    case invalidPayload(String)

    private static func macMessage(_ code: String) -> String? {
        switch code {
        case "bridge_unavailable": return L("Couldn't start the morphcode bridge on your Mac.")
        case "bridge_unreachable": return L("The morphcode bridge on your Mac isn't responding.")
        case "folder_not_permitted": return L("Your Mac blocked access to this folder. Check the permission prompt on your Mac.")
        case "folder_not_found": return L("Couldn't find this folder on your Mac.")
        case "outside_home": return L("You can only choose folders inside your Mac's home folder.")
        default: return nil
        }
    }

    private static func serverMessage(_ code: String) -> String? {
        switch code {
        case "thread_not_found": return L("Thread not found. It may have been deleted.")
        case "project_not_found": return L("Project not found. It may have been deleted.")
        case "schedule_not_found": return L("Scheduled task not found. It may have been deleted.")
        case "approval_not_found": return L("Approval request not found. It may have already been handled.")
        case "question_not_found": return L("Question not found. It may have already been answered or the task has finished.")
        case "queue_item_not_found": return L("Queued message not found. It may have already been sent or removed.")
        case "message_not_found": return L("Message not found. The conversation may have changed.")
        case "message_in_running_turn": return L("This message is part of the task still running. Branch from an earlier answer, or wait for it to finish.")
        case "nothing_finished_to_fork": return L("Nothing to branch yet. The thread's first task is still running.")
        case "terminal_not_found": return L("Terminal was closed. Please open it again.")
        case "thread_busy": return L("A task is already in progress. Try again after it finishes.")
        case "unauthorized": return L("Authentication failed. Check your local daemon token.")
        case "empty_prompt": return L("Enter a message to send.")
        case "upload_too_large": return L("The file is too large.")
        case "file_too_large": return L("The file is too large.")
        case "worktree_needs_a_folder_project": return L("A new Worktree can only be created in a folder project.")
        default: return nil
        }
    }

    private static func statusMessage(_ code: Int) -> String {
        switch code {
        case 401:
            return L("Authentication failed. Check your local daemon token.")
        case 403:
            return L("You don't have permission to perform this action.")
        case 404:
            return L("Requested item not found.")
        case 409:
            return L("Couldn't complete due to a conflict with another action. Please try again in a moment.")
        case 413:
            return L("The content you sent is too large.")
        case 429:
            return L("Too many requests. Please try again in a moment.")
        case 500...:
            return L("The server is experiencing a temporary issue. Please try again in a moment.")
        default:
            return L("Couldn't process the request.")
        }
    }

    public var errorDescription: String? {
        switch self {
        case .httpStatus(let code, let detail):
            if let detail, let message = Self.macMessage(detail) ?? Self.serverMessage(detail) {
                return message
            }
            guard let detail, !detail.isEmpty else {
                return Self.statusMessage(code)
            }
            return "\(Self.statusMessage(code)) (\(detail))"
        case .invalidPayload(let detail):
            return detail
        }
    }
}

private struct ServerErrorEnvelope: Decodable { let error: String }

private struct CodeProjectEnvelope: Decodable { let project: CodeProject }
private struct CodeThreadEnvelope: Decodable { let thread: CodeThread }
private struct CodeScheduleEnvelope: Decodable { let schedule: CodeSchedule }
public struct CodeApprovalDecisionResponse: Codable, Sendable, Equatable {
    public let approval: CodeApproval
    public let thread: CodeThread?
    public let alreadyDecided: Bool?

    public init(approval: CodeApproval, thread: CodeThread? = nil, alreadyDecided: Bool? = nil) {
        self.approval = approval
        self.thread = thread
        self.alreadyDecided = alreadyDecided
    }
}

private struct BoundedETagCache<Value: Sendable>: Sendable {
    struct Entry: Sendable {
        let etag: String
        let value: Value
        var lastUsedTick: UInt64
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    private var tick: UInt64 = 0

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func get(_ key: String) -> (etag: String, value: Value)? {
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.lastUsedTick = tick
        entries[key] = entry
        return (entry.etag, entry.value)
    }

    mutating func set(_ key: String, etag: String, value: Value) {
        tick &+= 1
        entries[key] = Entry(etag: etag, value: value, lastUsedTick: tick)
        if entries.count > capacity,
           let oldestKey = entries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key {
            entries.removeValue(forKey: oldestKey)
        }
    }

    mutating func remove(_ key: String) {
        entries.removeValue(forKey: key)
    }

    mutating func removeAll(where shouldRemove: (String) -> Bool) {
        entries = entries.filter { !shouldRemove($0.key) }
    }

    mutating func removeAll() {
        entries.removeAll()
    }
}

private final class SingleFlightEntry<Value: Sendable>: @unchecked Sendable {
    private struct State {
        var waiters: [UUID: CheckedContinuation<Value, Error>] = [:]
        var cancelledWaiters: Set<UUID> = []
        var pendingJoiners: Int = 1
        var result: Result<Value, Error>?
        var task: Task<Void, Never>?
        var cancelled = false
    }

    private let state = Mutex<State>(State())

    func tryAddPendingJoiner() -> Bool {
        state.withLock { st in
            guard st.result == nil, !st.cancelled else { return false }
            st.pendingJoiners += 1
            return true
        }
    }

    func start(
        _ operation: @escaping @Sendable () async throws -> Value,
        onComplete: @escaping @Sendable () -> Void
    ) {
        let task = Task { [self] in
            let outcome: Result<Value, Error>
            do {
                outcome = .success(try await operation())
            } catch {
                outcome = .failure(error)
            }
            let continuations: [CheckedContinuation<Value, Error>] = self.state.withLock { st in
                st.result = outcome
                st.task = nil
                let waiting = Array(st.waiters.values)
                st.waiters.removeAll()
                return waiting
            }
            onComplete()
            for cont in continuations {
                cont.resume(with: outcome)
            }
        }
        let shouldCancelImmediately: Bool = state.withLock { st in
            if st.result == nil && !st.cancelled {
                st.task = task
                return false
            }
            return true
        }
        if shouldCancelImmediately {
            task.cancel()
        }
    }

    func join(onLastWaiterCancelled: @escaping @Sendable () -> Void) async throws -> Value {
        let waiterId = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let (immediate, taskToCancel) = state.withLock { st -> (Result<Value, Error>?, Task<Void, Never>?) in
                    st.pendingJoiners = max(0, st.pendingJoiners - 1)
                    if let result = st.result {
                        return (result, nil)
                    }
                    if st.cancelledWaiters.remove(waiterId) != nil || Task.isCancelled {
                        if st.waiters.isEmpty && st.pendingJoiners == 0 && !st.cancelled {
                            st.cancelled = true
                            let t = st.task
                            st.task = nil
                            return (.failure(CancellationError()), t)
                        }
                        return (.failure(CancellationError()), nil)
                    }
                    st.waiters[waiterId] = continuation
                    return (nil, nil)
                }
                if let taskToCancel {
                    onLastWaiterCancelled()
                    taskToCancel.cancel()
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let (removedCont, taskToCancel) = state.withLock { st -> (CheckedContinuation<Value, Error>?, Task<Void, Never>?) in
                if let cont = st.waiters.removeValue(forKey: waiterId) {
                    if st.waiters.isEmpty && st.pendingJoiners == 0 && st.result == nil && !st.cancelled {
                        st.cancelled = true
                        let t = st.task
                        st.task = nil
                        return (cont, t)
                    }
                    return (cont, nil)
                } else if st.result == nil {
                    st.cancelledWaiters.insert(waiterId)
                }
                return (nil, nil)
            }
            if let taskToCancel {
                onLastWaiterCancelled()
                taskToCancel.cancel()
            }
            if let removedCont {
                removedCont.resume(throwing: CancellationError())
            }
        }
    }
}

private final class SingleFlightCoordinator<Value: Sendable>: @unchecked Sendable {
    private let flights = Mutex<[String: SingleFlightEntry<Value>]>([:])

    func run(
        key: String,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let (entry, isNew): (SingleFlightEntry<Value>, Bool) = flights.withLock { map in
            if let existing = map[key], existing.tryAddPendingJoiner() {
                return (existing, false)
            }
            let fresh = SingleFlightEntry<Value>()
            map[key] = fresh
            return (fresh, true)
        }
        let cleanup: @Sendable () -> Void = { [self, key, entry] in
            self.flights.withLock { map in
                if map[key] === entry {
                    map.removeValue(forKey: key)
                }
            }
        }
        if isNew {
            entry.start(operation, onComplete: cleanup)
        }
        return try await entry.join(onLastWaiterCancelled: cleanup)
    }

    func invalidate(where predicate: (String) -> Bool) {
        flights.withLock { map in
            map = map.filter { !predicate($0.key) }
        }
    }

    func invalidateAll() {
        flights.withLock { map in
            map.removeAll()
        }
    }
}

private struct BoundedETagOnlyCache: Sendable {
    private struct Entry: Sendable {
        let etag: String
        var lastUsedTick: UInt64
    }

    let capacity: Int
    private var entries: [String: Entry] = [:]
    private var tick: UInt64 = 0

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func get(_ key: String) -> String? {
        guard var entry = entries[key] else { return nil }
        tick &+= 1
        entry.lastUsedTick = tick
        entries[key] = entry
        return entry.etag
    }

    mutating func set(_ key: String, etag: String) {
        tick &+= 1
        entries[key] = Entry(etag: etag, lastUsedTick: tick)
        if entries.count > capacity,
           let oldestKey = entries.min(by: { $0.value.lastUsedTick < $1.value.lastUsedTick })?.key {
            entries.removeValue(forKey: oldestKey)
        }
    }

    mutating func remove(_ key: String) {
        entries.removeValue(forKey: key)
    }

    mutating func removeAll(where shouldRemove: (String) -> Bool) {
        entries = entries.filter { !shouldRemove($0.key) }
    }

    mutating func removeAll() {
        entries.removeAll()
    }
}

public final class URLSessionMorphTransport: MorphTransport, Sendable {
    private let baseURL: URL
    private let token: String?
    let memberId: String
    private let session: URLSession
    private let streamSession: URLSession
    private let chunkMultiplexer = URLSessionChunkMultiplexer()
    public let selectedMacId: String?
    private let lastThreadEventIds = Mutex<[String: String]>([:])
    private let lastCodeEventsId = Mutex<String?>(nil)
    private let codeStateCacheEpoch = Mutex<UInt64>(0)
    private let codeStateETagCache = Mutex<BoundedETagCache<MorphCodeStateSnapshot>>(BoundedETagCache(capacity: 4))
    private let codeMessagesETagCache = Mutex<BoundedETagOnlyCache>(BoundedETagOnlyCache(capacity: 64))
    private let codeStateSingleFlight = SingleFlightCoordinator<ConditionalFetchResult<MorphCodeStateSnapshot>>()
    private let codeMessagesSingleFlight = SingleFlightCoordinator<ConditionalFetchResult<CodeMessagesDeltaResponse>>()
    let codeStreamIdleTimeout: Duration

    /// Validates user-supplied Morph server URLs before saving or connecting: requires http/https and a non-empty host.
    public static func validatedServerURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parsed.host,
              !host.isEmpty else {
            return nil
        }
        return parsed
    }

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard let baseHost = baseURL.host, !baseHost.isEmpty else {
            throw URLError(.badURL)
        }
        let target = baseURL.appendingPathComponent(path)
        guard var components = URLComponents(url: target, resolvingAgainstBaseURL: false) else {
            throw URLError(.badURL)
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url, let host = url.host, !host.isEmpty else {
            throw URLError(.badURL)
        }
        return url
    }

    /// Builds a dedicated URLSession with a generous per-host connection pool so long-lived SSE streams
    /// and interactive RPCs never starve each other.
    public static func makeDedicatedSession(
        maxConnectionsPerHost: Int = 24,
        timeoutIntervalForRequest: TimeInterval = 30,
        timeoutIntervalForResource: TimeInterval? = nil,
        waitsForConnectivity: Bool? = nil
    ) -> URLSession {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.timeoutIntervalForRequest = timeoutIntervalForRequest
        config.timeoutIntervalForResource = timeoutIntervalForResource
            ?? (timeoutIntervalForRequest >= 180 ? 60 * 60 * 24 : max(150, timeoutIntervalForRequest))
        config.waitsForConnectivity = waitsForConnectivity ?? (timeoutIntervalForRequest >= 10)
        return URLSession(configuration: config)
    }

    public init(
        baseURL: URL,
        token: String? = nil,
        memberId: String = "local",
        session: URLSession = .shared,
        streamSession: URLSession? = nil,
        selectedMacId: String? = nil
    ) {
        self.baseURL = baseURL
        self.token = token
        self.memberId = memberId
        self.session = session
        self.streamSession = streamSession ?? session
        self.selectedMacId = selectedMacId
        self.codeStreamIdleTimeout = .seconds(55)
    }

    init(
        baseURL: URL,
        token: String? = nil,
        memberId: String = "local",
        session: URLSession = .shared,
        streamSession: URLSession? = nil,
        selectedMacId: String? = nil,
        codeStreamIdleTimeout: Duration
    ) {
        self.baseURL = baseURL
        self.token = token
        self.memberId = memberId
        self.session = session
        self.streamSession = streamSession ?? session
        self.selectedMacId = selectedMacId
        self.codeStreamIdleTimeout = codeStreamIdleTimeout
    }

    static func readCappedErrorBody<S: AsyncSequence>(from bytes: S, limit: Int = 4096) async throws -> Data where S.Element == UInt8 {
        var body = Data()
        body.reserveCapacity(min(limit, 512))
        for try await byte in bytes {
            if body.count >= limit { break }
            body.append(byte)
        }
        return body
    }

    static func readCappedErrorBody<S: AsyncSequence>(fromChunks chunks: S, limit: Int = 4096) async throws -> Data where S.Element == Data {
        var body = Data()
        body.reserveCapacity(min(limit, 512))
        for try await chunk in chunks {
            let remaining = limit - body.count
            guard remaining > 0 else { break }
            if chunk.count <= remaining {
                body.append(chunk)
            } else {
                body.append(chunk.prefix(remaining))
                break
            }
        }
        return body
    }

    private final class WatchdogState: Sendable {
        private let state = Mutex<(lastActivity: ContinuousClock.Instant, timedOut: Bool)>((.now, false))

        func markActivity() {
            state.withLock { $0.lastActivity = .now }
        }

        func elapsedSinceActivity() -> Duration {
            ContinuousClock.now - state.withLock { $0.lastActivity }
        }

        func markTimedOut() {
            state.withLock { $0.timedOut = true }
        }

        var isTimedOut: Bool {
            state.withLock { $0.timedOut }
        }
    }

    /// Runs `body` under an idle watchdog that invokes `onTimeout` and throws `SSEStreamWatchdogError.idleTimeout`
    /// if `markActivity()` is not called for at least `idleTimeout`. Runs inline without spawning an extra reader task
    /// or requiring a `LockedBox` around the caller's SSE parser.
    static func withIdleWatchdog(
        idleTimeout: Duration,
        onTimeout: @escaping @Sendable () -> Void,
        body: (_ markActivity: @Sendable () -> Void) async throws -> Void
    ) async throws {
        let watchdogState = WatchdogState()
        let checkInterval = min(Duration.seconds(5), max(Duration.milliseconds(25), idleTimeout / 4))
        let watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                guard !Task.isCancelled else { return }
                if watchdogState.elapsedSinceActivity() >= idleTimeout {
                    watchdogState.markTimedOut()
                    onTimeout()
                    return
                }
            }
        }
        defer { watchdogTask.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await body {
                    watchdogState.markActivity()
                }
            } onCancel: {
                watchdogTask.cancel()
                onTimeout()
            }
            if watchdogState.isTimedOut {
                throw SSEStreamWatchdogError.idleTimeout
            }
        } catch {
            if watchdogState.isTimedOut {
                throw SSEStreamWatchdogError.idleTimeout
            }
            throw error
        }
    }

    /// Reads UTF-8 lines delimited by `\n`, `\r\n`, or `\r` from `Data` chunks — updating `lastActivity` once per
    /// chunk instead of per byte — and cancels with `SSEStreamWatchdogError.idleTimeout` if stalled.
    static func iterateSSEChunks<S: AsyncSequence>(
        from chunks: S,
        idleTimeout: Duration,
        onLine: @escaping @Sendable (String) async -> Bool
    ) async throws where S.Element == Data {
        var iterator = chunks.makeAsyncIterator()
        let nextBox = UncheckedSendableBox(value: { () async throws -> Data? in
            try await iterator.next()
        })
        let watchdogState = WatchdogState()
        let readerTask = Task<Void, Error> {
            var scanner = SSEChunkLineScanner()
            var lines: [String] = []
            while let chunk = try await nextBox.value() {
                try Task.checkCancellation()
                watchdogState.markActivity()
                lines.removeAll(keepingCapacity: true)
                _ = scanner.feed(chunk) { slice in
                    lines.append(String(decoding: slice, as: UTF8.self))
                    return true
                }
                for line in lines {
                    if !(await onLine(line)) { return }
                }
            }
            try Task.checkCancellation()
            lines.removeAll(keepingCapacity: true)
            scanner.flush { slice in
                lines.append(String(decoding: slice, as: UTF8.self))
                return true
            }
            for line in lines {
                if !(await onLine(line)) { return }
            }
        }
        let checkInterval = min(Duration.seconds(5), max(Duration.milliseconds(25), idleTimeout / 4))
        let watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                guard !Task.isCancelled else { return }
                if watchdogState.elapsedSinceActivity() >= idleTimeout {
                    watchdogState.markTimedOut()
                    readerTask.cancel()
                    return
                }
            }
        }
        defer {
            watchdogTask.cancel()
            readerTask.cancel()
        }
        do {
            try await withTaskCancellationHandler {
                try await readerTask.value
            } onCancel: {
                watchdogTask.cancel()
                readerTask.cancel()
            }
            if watchdogState.isTimedOut {
                throw SSEStreamWatchdogError.idleTimeout
            }
        } catch {
            if watchdogState.isTimedOut {
                throw SSEStreamWatchdogError.idleTimeout
            }
            throw error
        }
    }

    /// Reads UTF-8 lines delimited by `\n`, `\r\n`, or `\r` — preserving empty lines separating SSE frames — and
    /// cancels reading with `SSEStreamWatchdogError.idleTimeout` if no byte arrives within `idleTimeout`.
    static func iterateSSELines<S: AsyncSequence>(
        from bytes: S,
        idleTimeout: Duration,
        onLine: @escaping @Sendable (String) async -> Bool
    ) async throws where S.Element == UInt8 {
        var iterator = bytes.makeAsyncIterator()
        let nextBox = UncheckedSendableBox(value: { () async throws -> UInt8? in
            try await iterator.next()
        })
        try await iterateSSELines(nextByte: { try await nextBox.value() }, idleTimeout: idleTimeout, onLine: onLine)
    }

    private static func iterateSSELines(
        nextByte: @escaping @Sendable () async throws -> UInt8?,
        idleTimeout: Duration,
        onLine: @escaping @Sendable (String) async -> Bool
    ) async throws {
        let lastActivity = LockedBox(ContinuousClock.now)
        let readerTask = Task<Void, Error> {
            var lineBytes: [UInt8] = []
            lineBytes.reserveCapacity(256)
            var lastWasCR = false
            while let byte = try await nextByte() {
                try Task.checkCancellation()
                lastActivity.withLock { $0 = .now }
                if byte == 0x0A {
                    if lastWasCR {
                        lastWasCR = false
                        continue
                    }
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    lineBytes.removeAll(keepingCapacity: true)
                    if !(await onLine(line)) { return }
                } else if byte == 0x0D {
                    lastWasCR = true
                    let line = String(decoding: lineBytes, as: UTF8.self)
                    lineBytes.removeAll(keepingCapacity: true)
                    if !(await onLine(line)) { return }
                } else {
                    lastWasCR = false
                    lineBytes.append(byte)
                }
            }
            try Task.checkCancellation()
            if !lineBytes.isEmpty {
                let line = String(decoding: lineBytes, as: UTF8.self)
                _ = await onLine(line)
            }
        }
        let checkInterval = min(Duration.seconds(5), max(Duration.milliseconds(25), idleTimeout / 4))
        let timedOut = LockedBox(false)
        let watchdogTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: checkInterval)
                guard !Task.isCancelled else { return }
                let elapsed = ContinuousClock.now - lastActivity.withLock { $0 }
                if elapsed >= idleTimeout {
                    timedOut.withLock { $0 = true }
                    readerTask.cancel()
                    return
                }
            }
        }
        defer {
            watchdogTask.cancel()
            readerTask.cancel()
        }
        do {
            try await withTaskCancellationHandler {
                try await readerTask.value
            } onCancel: {
                watchdogTask.cancel()
                readerTask.cancel()
            }
            if timedOut.withLock({ $0 }) {
                throw SSEStreamWatchdogError.idleTimeout
            }
        } catch {
            if timedOut.withLock({ $0 }) {
                throw SSEStreamWatchdogError.idleTimeout
            }
            throw error
        }
    }
    public func createVoiceTranscriptionSession(
        _ request: VoiceTranscriptionSessionRequest
    ) async throws -> VoiceTranscriptionSession {
        try await postJSON(path: "v1/voice/transcription-session", body: request)
    }


    // MARK: - Local built-in provider API keys (OSS)

    public func fetchProviderKeys() async throws -> ProviderKeysStatusResponse {
        let data = try await getData(path: "v1/code/providers/keys")
        return try JSONDecoder().decode(ProviderKeysStatusResponse.self, from: data)
    }

    public func setProviderKey(provider: String, apiKey: String?, baseURL: String?) async throws -> ProviderKeysStatusResponse {
        struct Payload: Encodable {
            let provider: String
            let apiKey: String?
            let baseUrl: String?
        }
        return try await postJSON(
            path: "v1/code/providers/keys",
            body: Payload(provider: provider, apiKey: apiKey, baseUrl: baseURL)
        )
    }

    public func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/providers"), method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CustomProvidersListResponse.self, from: data)
    }

    public func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        try await postJSON(path: "v1/code/providers", body: request)
    }

    public func deleteCustomProvider(id: String) async throws {
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/providers/\(encoded)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        struct Payload: Encodable { let save: Bool }
        let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id
        return try await postJSON(path: "v1/code/providers/\(encoded)/discover", body: Payload(save: save))
    }

    // MARK: - Morph Code & Team Google Login

    /// What this device's workspace state asks for beyond the default. The Mac shows side chats in its inspector, so
    /// it asks for them; the daemon leaves them out for every other client, which would list them as threads.
    public static let codeStateQueryItems: [URLQueryItem] = {
        #if os(macOS)
        [URLQueryItem(name: "includeSide", value: "true")]
        #else
        []
        #endif
    }()

    /// Drops cached ETag state for `/v1/code/state`, bumps the epoch so slow pre-mutation reads cannot
    /// overwrite newer ETags, and detaches in-flight coalesced reads.
    public func invalidateCodeStateCache() {
        codeStateCacheEpoch.withLock { epoch in
            epoch &+= 1
            codeStateETagCache.withLock { $0.removeAll() }
        }
        codeStateSingleFlight.invalidateAll()
    }

    /// Drops cached ETag state for `/v1/code/threads/:id/messages`. Pass `nil` to clear all threads.
    public func invalidateCodeMessagesCache(threadId: String? = nil) {
        if let threadId, !threadId.isEmpty {
            let prefix = "\(threadId)\u{1F}"
            codeMessagesETagCache.withLock { $0.removeAll { $0.hasPrefix(prefix) } }
            codeMessagesSingleFlight.invalidate { $0.hasPrefix(prefix) }
        } else {
            codeMessagesETagCache.withLock { $0.removeAll() }
            codeMessagesSingleFlight.invalidateAll()
        }
    }

    public func fetchCodeState() async throws -> MorphCodeStateSnapshot {
        try await fetchCodeState(timeoutInterval: nil)
    }

    public func fetchCodeState(timeoutInterval: TimeInterval?) async throws -> MorphCodeStateSnapshot {
        switch try await fetchCodeStateIfModified(timeoutInterval: timeoutInterval, force: false) {
        case .modified(let snapshot):
            return snapshot
        case .notModified:
            if let cached = codeStateETagCache.withLock({ $0.get("code_state")?.value }) {
                return cached
            }
            if case .modified(let fresh) = try await fetchCodeStateIfModified(timeoutInterval: timeoutInterval, force: true) {
                return fresh
            }
            throw SyncError.httpStatus(304, "not_modified_without_cache")
        }
    }

    public func fetchCodeStateIfModified(
        timeoutInterval: TimeInterval? = nil,
        force: Bool = false
    ) async throws -> ConditionalFetchResult<MorphCodeStateSnapshot> {
        let storeKey = "code_state"
        let flightKey = force ? "force:\(storeKey)" : storeKey
        return try await codeStateSingleFlight.run(key: flightKey) { [self] in
            let flightEpoch = self.codeStateCacheEpoch.withLock { $0 }
            var url = self.baseURL.appendingPathComponent("v1/code/state")
            if !Self.codeStateQueryItems.isEmpty {
                url.append(queryItems: Self.codeStateQueryItems)
            }
            let cachedEntry = force ? nil : self.codeStateETagCache.withLock { $0.get(storeKey) }
            var req = self.makeRequest(url: url, method: "GET")
            if let timeoutInterval {
                req.timeoutInterval = timeoutInterval
            }
            if let cachedEntry {
                req.setValue(cachedEntry.etag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await self.performRetryableData(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 304 {
                if let cachedEntry,
                   let refreshedETag = http.value(forHTTPHeaderField: "ETag"),
                   !refreshedETag.isEmpty,
                   refreshedETag != cachedEntry.etag {
                    self.codeStateCacheEpoch.withLock { currentEpoch in
                        guard currentEpoch == flightEpoch else { return }
                        self.codeStateETagCache.withLock { $0.set(storeKey, etag: refreshedETag, value: cachedEntry.value) }
                    }
                }
                return .notModified
            }
            try self.validate(response, data: data)
            let decoded = try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: data)
            if let http = response as? HTTPURLResponse {
                self.codeStateCacheEpoch.withLock { currentEpoch in
                    guard currentEpoch == flightEpoch else { return }
                    if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                        self.codeStateETagCache.withLock { $0.set(storeKey, etag: etag, value: decoded) }
                    } else {
                        self.codeStateETagCache.withLock { $0.remove(storeKey) }
                    }
                }
            }
            return .modified(decoded)
        }
    }

    public func fetchCodeModels() async throws -> [CodeModelOption] {
        struct ModelsEnvelope: Decodable { let models: [CodeModelOption] }
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/models"), method: "GET")
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(ModelsEnvelope.self, from: data).models
    }

    public func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget,
        defaultModel: String
    ) async throws -> CodeProject {
        struct Payload: Encodable {
            let name: String
            let workspacePath: String?
            let repoUrl: String?
            let defaultTarget: CodeExecutionTarget
            let defaultModel: String
        }
        let res: CodeProjectEnvelope = try await postJSON(
            path: "v1/code/projects",
            body: Payload(name: name, workspacePath: workspacePath, repoUrl: repoUrl, defaultTarget: defaultTarget, defaultModel: defaultModel)
        )
        invalidateCodeStateCache()
        return res.project
    }

    public func deleteCodeProject(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/projects/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        invalidateCodeStateCache()
    }

    /// Makes a thread in a project. `worktree` starts it in a new git worktree of the project folder, on a branch
    /// of its own. A thread in the member's conversations gets a folder of its own from the server.
    public func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil,
        idempotencyKey: String? = nil
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let projectId: String
            let title: String
            let model: String
            let executionTarget: CodeExecutionTarget
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
            let worktree: Bool
            /// The branch a cloud thread in a GitHub repository starts from, the one the Mac has checked out.
            let baseBranch: String?
            let titleStyle: CodeTitleStyle?
            let titleFormat: String?
        }
        let res: CodeThreadEnvelope = try await postJSON(
            path: "v1/code/threads",
            body: Payload(
                projectId: projectId,
                title: title,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort,
                worktree: worktree,
                baseBranch: baseBranch,
                titleStyle: titleStyle,
                // Only a custom style has a format.
                titleFormat: titleStyle == .custom ? titleFormat : nil
            ),
            timeoutInterval: (worktree || baseBranch != nil) ? 135 : 20,
            idempotencyKey: idempotencyKey
        )
        invalidateCodeStateCache()
        return res.thread
    }

    public func deleteCodeThread(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        invalidateCodeStateCache()
    }

    public func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/messages"), method: "GET")
        req.timeoutInterval = 15
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadMessagesResponse.self, from: data)
    }

    /// Starts a turn. The server answers as soon as the turn starts and the reply arrives on the thread's
    /// stream; servers that predate background turns ignore the flag and answer with the reply.
    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            quotes: nil,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            quotes: quotes,
            inputSource: nil,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: nil
        )
    }

    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeSendMessageResponse {
        try await sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: idempotencyKey,
            references: nil
        )
    }

    /// Starts a turn with `references` as their own field. A daemon without the `references` capability ignores
    /// it, so callers write the references into the prompt for one (`CodeContextReference.inlined`) and send none.
    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeSendMessageResponse {
        struct Payload: Encodable {
            let prompt: String
            let quotes: [CodeQuote.Wire]?
            let references: [CodeContextReference]?
            let inputSource: VoiceInputSource?
            let images: [CodeImageAttachment]?
            let attachments: [CodeImageAttachment]?
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
            let background: Bool
        }
        let split = Self.splitAttachments(images)
        let response: CodeSendMessageResponse = try await postJSON(
            path: "v1/code/threads/\(threadId)/messages",
            body: Payload(
                prompt: prompt,
                quotes: Self.quoteWires(quotes),
                references: Self.referenceWires(references),
                inputSource: inputSource,
                images: split.images,
                attachments: split.attachments,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort,
                background: true
            ),
            timeoutInterval: 60,
            idempotencyKey: idempotencyKey
        )
        invalidateCodeStateCache()
        return response
    }

    /// The passages a request sends, or nil to leave the field out.
    static func quoteWires(_ quotes: [CodeQuote]?) -> [CodeQuote.Wire]? {
        let kept = CodeQuote.sanitized(quotes ?? [])
        return kept.isEmpty ? nil : kept.map(\.wire)
    }

    /// The references a request sends, or nil to leave the field out.
    static func referenceWires(_ references: [CodeContextReference]?) -> [CodeContextReference]? {
        let kept = CodeContextReference.sanitized(references ?? [])
        return kept.isEmpty ? nil : kept
    }

    public func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        struct Payload: Encodable {
            let threadId: String?
            let command: String
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/exec",
            body: Payload(threadId: threadId, command: command)
        )
    }

    public func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        try await decideCodeApproval(id: id, decision: decision, reason: nil, prefix: nil, scope: nil)
    }

    public func decideCodeApproval(id: String, decision: String, reason: String?, prefix: String?, scope: String?) async throws -> CodeApproval {
        try await decideCodeApproval(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: nil,
            clearContext: nil
        )
    }

    public func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApproval {
        try await decideCodeApprovalWithThread(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: targetAccessMode,
            clearContext: clearContext
        ).approval
    }

    public func decideCodeApprovalWithThread(
        id: String,
        decision: String,
        reason: String?,
        prefix: String?,
        scope: String?,
        targetAccessMode: CodeAccessMode?,
        clearContext: Bool?
    ) async throws -> CodeApprovalDecisionResponse {
        struct Payload: Encodable {
            let decision: String
            let reason: String?
            let prefix: String?
            let scope: String?
            let targetAccessMode: CodeAccessMode?
            let clearContext: Bool?
        }
        let response: CodeApprovalDecisionResponse = try await postJSON(
            path: "v1/code/approvals/\(id)/decide",
            body: Payload(
                decision: decision,
                reason: Self.nonEmpty(reason),
                prefix: Self.nonEmpty(prefix),
                scope: Self.nonEmpty(scope),
                targetAccessMode: targetAccessMode,
                clearContext: clearContext
            ),
            timeoutInterval: 45
        )
        invalidateCodeStateCache()
        return response
    }

    public func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        let streamURL = baseURL.appendingPathComponent("v1/code/threads/\(threadId)/stream")
        let authToken = token
        let member = memberId
        let macId = Self.nonEmpty(selectedMacId)
        let idleTimeout = codeStreamIdleTimeout
        let requestTimeout = max(1, Double(idleTimeout.components.seconds) + Double(idleTimeout.components.attoseconds) / 1e18)
        let savedLastEventId = lastThreadEventIds.withLock { $0[threadId] }
        return AsyncStream { continuation in
            let task = Task { [self] in
                var req = URLRequest(url: streamURL)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue(member, forHTTPHeaderField: "X-Morph-Member")
                req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
                req.timeoutInterval = requestTimeout
                if let authToken {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                if let macId {
                    req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
                }
                if let savedLastEventId, !savedLastEventId.isEmpty {
                    req.setValue(savedLastEventId, forHTTPHeaderField: "Last-Event-ID")
                }
                do {
                    let (response, chunks, cancelStream) = try await self.chunkMultiplexer.start(req, on: self.streamSession)
                    defer { cancelStream() }
                    let decoder = JSONDecoder()
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        let body = (try? await Self.readCappedErrorBody(fromChunks: chunks, limit: 4096)) ?? Data()
                        let serverErr = (try? decoder.decode(ServerErrorEnvelope.self, from: body))?.error
                        if http.statusCode == 401 || http.statusCode == 403 {
                            _ = self.lastThreadEventIds.withLock { $0.removeValue(forKey: threadId) }
                            continuation.yield(
                                .unauthorized(
                                    threadId: threadId,
                                    detail: serverErr ?? (http.statusCode == 401 ? "unauthorized" : "forbidden")
                                )
                            )
                        } else if http.statusCode == 404, serverErr == "thread_not_found" {
                            _ = self.lastThreadEventIds.withLock { $0.removeValue(forKey: threadId) }
                            continuation.yield(.gone(threadId: threadId))
                        }
                        continuation.finish()
                        return
                    }
                    var scanner = SSEChunkLineScanner()
                    var parser = SSEEventParser(initialLastEventId: savedLastEventId)
                    var stopped = false
                    func handleEvent(_ sse: SSEByteEvent) -> Bool {
                        if let id = sse.id, !id.isEmpty {
                            self.lastThreadEventIds.withLock { $0[threadId] = id }
                        }
                        if sse.event == "resync" {
                            // Clear stored cursor so the immediate reconnect receives a clean snapshot.
                            _ = self.lastThreadEventIds.withLock { $0.removeValue(forKey: threadId) }
                            stopped = true
                            return false
                        }
                        guard !sse.data.isEmpty,
                              let ev = try? decoder.decode(CodeStreamEvent.self, from: sse.data) else {
                            return true
                        }
                        if ev.type == "resync" {
                            _ = self.lastThreadEventIds.withLock { $0.removeValue(forKey: threadId) }
                            stopped = true
                            return false
                        }
                        continuation.yield(ev)
                        if ev.type == "done" || ev.type == "error" {
                            _ = self.lastThreadEventIds.withLock { $0.removeValue(forKey: threadId) }
                            stopped = true
                            return false
                        }
                        return true
                    }
                    try await Self.withIdleWatchdog(idleTimeout: idleTimeout, onTimeout: cancelStream) { markActivity in
                        for try await chunk in chunks {
                            if Task.isCancelled || stopped { break }
                            markActivity()
                            let keepGoing = scanner.feed(chunk) { slice in
                                if Task.isCancelled { return false }
                                if let finished = parser.consumeUTF8Line(slice) {
                                    return handleEvent(finished)
                                }
                                return true
                            }
                            if !keepGoing { break }
                        }
                        if !Task.isCancelled && !stopped {
                            scanner.flush { slice in
                                if let finished = parser.consumeUTF8Line(slice) {
                                    return handleEvent(finished)
                                }
                                return true
                            }
                            if !stopped, let trailing = parser.finishByteEvent() {
                                _ = handleEvent(trailing)
                            }
                        }
                    }
                } catch {
                    // Stream terminated, timed out idle, or cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func cancelCodeThread(threadId: String) async throws {
        struct Empty: Encodable {}
        try await postNoDecode(path: "v1/code/threads/\(threadId)/cancel", body: Empty(), timeoutInterval: 15)
        invalidateCodeStateCache()
    }

    /// Marks the thread's finished turns as read, so its tab drops the unread mark on every device.
    public func markCodeThreadRead(threadId: String) async throws {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["unreadCount": 0])
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        invalidateCodeStateCache()
    }

    public func createCodeSchedule(_ input: CodeScheduleInput) async throws -> CodeSchedule {
        let res: CodeScheduleEnvelope = try await sendJSON("POST", path: "v1/code/schedules", body: input)
        return res.schedule
    }

    public func updateCodeSchedule(id: String, _ input: CodeScheduleInput) async throws -> CodeSchedule {
        let res: CodeScheduleEnvelope = try await sendJSON("PATCH", path: "v1/code/schedules/\(id)", body: input)
        return res.schedule
    }

    public func deleteCodeSchedule(id: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/schedules/\(id)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func runCodeSchedule(id: String) async throws -> CodeScheduleRunResponse {
        try await sendJSON("POST", path: "v1/code/schedules/\(id)/run", body: [String: String]())
    }

    // MARK: - Sidebar thread groups (ENG-7627)

    private struct CodeThreadGroupCreateBody: Encodable {
        let name: String
        let threadIds: [String]?
    }

    private struct CodeThreadGroupUpdateBody: Encodable {
        let name: String?
        let sortOrder: Int?
        let collapsed: Bool?
    }

    public func listCodeThreadGroups() async throws -> [CodeThreadGroup] {
        let data = try await getData(path: "v1/code/thread-groups")
        return try JSONDecoder().decode(CodeThreadGroupListResponse.self, from: data).groups
    }

    public func createCodeThreadGroup(name: String, threadIds: [String]) async throws -> CodeThreadGroup {
        let data = try await sendData(
            "POST",
            path: "v1/code/thread-groups",
            body: CodeThreadGroupCreateBody(name: name, threadIds: threadIds.isEmpty ? nil : threadIds)
        )
        return try JSONDecoder().decode(CodeThreadGroupResponse.self, from: data).group
    }

    public func updateCodeThreadGroup(id: String, name: String?, sortOrder: Int?, collapsed: Bool?) async throws -> CodeThreadGroup {
        let data = try await sendData(
            "PATCH",
            path: "v1/code/thread-groups/\(id)",
            body: CodeThreadGroupUpdateBody(name: name, sortOrder: sortOrder, collapsed: collapsed)
        )
        return try JSONDecoder().decode(CodeThreadGroupResponse.self, from: data).group
    }

    public func deleteCodeThreadGroup(id: String) async throws {
        _ = try await deleteData(path: "v1/code/thread-groups/\(id)")
    }

    public func assignCodeThreadToGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup {
        let data = try await sendData(
            "PUT",
            path: "v1/code/thread-groups/\(groupId)/threads/\(threadId)",
            body: [String: String]()
        )
        return try JSONDecoder().decode(CodeThreadGroupResponse.self, from: data).group
    }

    public func removeCodeThreadFromGroup(groupId: String, threadId: String) async throws -> CodeThreadGroup {
        let data = try await deleteData(path: "v1/code/thread-groups/\(groupId)/threads/\(threadId)")
        return try JSONDecoder().decode(CodeThreadGroupResponse.self, from: data).group
    }
    // MARK: - Checkpointed workflows & general webhooks (ENG-7608)

    public func fetchCodeWorkflows() async throws -> [CodeWorkflowDefinition] {
        let data = try await getData(path: "v1/code/workflows")
        return try Self.decodeFlexible([CodeWorkflowDefinition].self, from: data, keys: ["workflows"])
    }

    public func createCodeThreadHandoff(threadId: String, maxMessages: Int?, title: String?, note: String?) async throws -> CodePortableHandoff {
        struct Body: Encodable {
            let maxMessages: Int?
            let title: String?
            let note: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/handoff",
            body: Body(maxMessages: maxMessages, title: Self.nonEmpty(title), note: Self.nonEmpty(note))
        )
        return try JSONDecoder().decode(CodeThreadHandoffEnvelope.self, from: data).handoff
    }

    public func createCodeThreadFromHandoff(
        projectId: String,
        title: String?,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        executionTarget: CodeExecutionTarget?,
        summaryMarkdown: String,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeCreateFromHandoffResponse {
        struct Body: Encodable {
            let projectId: String
            let title: String?
            let model: String?
            let reasoningEffort: CodeReasoningEffort?
            let executionTarget: CodeExecutionTarget?
            let summaryMarkdown: String
            let titleStyle: CodeTitleStyle?
            let titleFormat: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/from-handoff",
            body: Body(
                projectId: projectId,
                title: Self.nonEmpty(title),
                model: Self.nonEmpty(model),
                reasoningEffort: reasoningEffort,
                executionTarget: executionTarget,
                summaryMarkdown: summaryMarkdown,
                titleStyle: titleStyle,
                titleFormat: titleStyle == .custom ? titleFormat : nil
            )
        )
        let decoded = try JSONDecoder().decode(CodeCreateFromHandoffResponse.self, from: data)
        invalidateCodeStateCache()
        return decoded
    }

    public func createCodeWorkflow(_ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition {
        let data = try await sendData("POST", path: "v1/code/workflows", body: input)
        return try Self.decodeFlexible(CodeWorkflowDefinition.self, from: data, keys: ["workflow"])
    }

    public func updateCodeWorkflow(id: String, _ input: CodeWorkflowUpsertRequest) async throws -> CodeWorkflowDefinition {
        let data = try await sendData("PATCH", path: "v1/code/workflows/\(id)", body: input)
        return try Self.decodeFlexible(CodeWorkflowDefinition.self, from: data, keys: ["workflow"])
    }

    public func deleteCodeWorkflow(id: String) async throws {
        _ = try await deleteData(path: "v1/code/workflows/\(id)")
    }

    public func rotateCodeWorkflowHook(id: String) async throws -> CodeWorkflowDefinition {
        let data = try await sendData("POST", path: "v1/code/workflows/\(id)/rotate-hook", body: [String: String]())
        return try Self.decodeFlexible(CodeWorkflowDefinition.self, from: data, keys: ["workflow"])
    }

    public func triggerCodeWorkflow(id: String, _ input: CodeWorkflowTriggerRequest) async throws -> CodeWorkflowTriggerResponse {
        let data = try await sendData("POST", path: "v1/code/workflows/\(id)/runs", body: input)
        return try JSONDecoder().decode(CodeWorkflowTriggerResponse.self, from: data)
    }

    public func fetchCodeWorkflowRuns(
        workflowId: String?,
        status: String?,
        needsInput: Bool,
        limit: Int?
    ) async throws -> [CodeWorkflowRun] {
        let data = try await getData(
            path: "v1/code/workflow-runs",
            query: [
                ("workflowId", Self.nonEmpty(workflowId)),
                ("status", Self.nonEmpty(status)),
                ("needsInput", needsInput ? "true" : nil),
                ("limit", limit.map(String.init)),
            ]
        )
        return try Self.decodeFlexible([CodeWorkflowRun].self, from: data, keys: ["runs"])
    }

    public func signalCodeWorkflowRun(runId: String, choice: String?, reason: String?) async throws -> CodeWorkflowRun {
        let data = try await sendData(
            "POST",
            path: "v1/code/workflow-runs/\(runId)/signal",
            body: CodeWorkflowSignalRequest(choice: Self.nonEmpty(choice), reason: Self.nonEmpty(reason))
        )
        return try Self.decodeFlexible(CodeWorkflowRun.self, from: data, keys: ["run"])
    }

    public func cancelCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun {
        let data = try await sendData("POST", path: "v1/code/workflow-runs/\(runId)/cancel", body: [String: String]())
        return try Self.decodeFlexible(CodeWorkflowRun.self, from: data, keys: ["run"])
    }

    public func resumeCodeWorkflowRun(runId: String) async throws -> CodeWorkflowRun {
        let data = try await sendData("POST", path: "v1/code/workflow-runs/\(runId)/resume", body: [String: String]())
        return try Self.decodeFlexible(CodeWorkflowRun.self, from: data, keys: ["run"])
    }

    // MARK: - Persistent thread goal (ENG-7625)

    public func getCodeThreadGoal(threadId: String) async throws -> CodeThreadGoal? {
        let data = try await getData(path: "v1/code/threads/\(threadId)/goal")
        return try JSONDecoder().decode(CodeThreadGoalEnvelope.self, from: data).goal
    }

    public func setCodeThreadGoal(
        threadId: String,
        text: String,
        criteria: [String]?,
        status: CodeThreadGoalStatus?
    ) async throws -> CodeThreadGoal {
        let data = try await sendData(
            "PUT",
            path: "v1/code/threads/\(threadId)/goal",
            body: CodeThreadGoalRequest(text: text, criteria: criteria, status: status)
        )
        return try Self.requireGoal(from: data)
    }

    public func updateCodeThreadGoal(
        threadId: String,
        text: String?,
        criteria: [String]?,
        status: CodeThreadGoalStatus?
    ) async throws -> CodeThreadGoal {
        let data = try await sendData(
            "PATCH",
            path: "v1/code/threads/\(threadId)/goal",
            body: CodeThreadGoalRequest(text: text, criteria: criteria, status: status)
        )
        return try Self.requireGoal(from: data)
    }

    public func clearCodeThreadGoal(threadId: String) async throws {
        _ = try await deleteData(path: "v1/code/threads/\(threadId)/goal")
    }

    static func requireGoal(from data: Data) throws -> CodeThreadGoal {
        guard let goal = try JSONDecoder().decode(CodeThreadGoalEnvelope.self, from: data).goal else {
            throw SyncError.invalidPayload("goal missing from response")
        }
        return goal
    }

    // MARK: - Named workspace snapshots (ENG-7638)

    public func listCodeWorkspaceSnapshots(threadId: String) async throws -> [CodeWorkspaceSnapshot] {
        let data = try await getData(path: "v1/code/threads/\(threadId)/snapshots")
        return try Self.decodeFlexible([CodeWorkspaceSnapshot].self, from: data, keys: ["snapshots"])
    }

    public func createCodeWorkspaceSnapshot(threadId: String, title: String, note: String?) async throws -> CodeWorkspaceSnapshot {
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/snapshots",
            body: CodeWorkspaceSnapshotCreateRequest(title: title, note: Self.nonEmpty(note))
        )
        return try Self.decodeFlexible(CodeWorkspaceSnapshot.self, from: data, keys: ["snapshot"])
    }

    public func getCodeWorkspaceSnapshotDiff(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotDiff {
        let data = try await getData(path: "v1/code/threads/\(threadId)/snapshots/\(snapshotId)/diff")
        return try Self.decodeFlexible(CodeWorkspaceSnapshotDiff.self, from: data, keys: ["diff"])
    }

    public func restoreCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws -> CodeWorkspaceSnapshotRestoreResult {
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/snapshots/\(snapshotId)/restore",
            body: [String: String]()
        )
        return try JSONDecoder().decode(CodeWorkspaceSnapshotRestoreResult.self, from: data)
    }

    public func deleteCodeWorkspaceSnapshot(threadId: String, snapshotId: String) async throws {
        _ = try await deleteData(path: "v1/code/threads/\(threadId)/snapshots/\(snapshotId)")
    }

    public func markCodeThreadUnread(threadId: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["unreadCount": 1])
    }

    public func archiveCodeThread(threadId: String, archived: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["archived": archived])
    }

    public func renameCodeThread(threadId: String, title: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["title": title])
    }

    public func updateCodeThreadComposerSettings(
        threadId: String,
        model: String,
        reasoningEffort: CodeReasoningEffort,
        accessMode: CodeAccessMode
    ) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: [
            "model": model,
            "reasoningEffort": reasoningEffort.rawValue,
            "accessMode": accessMode.rawValue,
        ])
    }

    public func setCodeThreadMemoryMode(threadId: String, mode: CodeMemoryMode) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["memoryMode": mode.rawValue])
    }

    public func fetchCodeMemoryConfig() async throws -> CodeMemoryConfig {
        let data = try await getData(path: "v1/code/memory/config")
        return try JSONDecoder().decode(CodeMemoryConfig.self, from: data)
    }

    public func updateCodeMemoryConfig(_ config: CodeMemoryConfig) async throws -> CodeMemoryConfig {
        try await sendJSON("PUT", path: "v1/code/memory/config", body: config)
    }

    public func fetchCodeMemoryStatus() async throws -> CodeMemoryStatus {
        let data = try await getData(path: "v1/code/memory/status")
        return try JSONDecoder().decode(CodeMemoryStatus.self, from: data)
    }

    public func fetchCodeMemoryItems(
        scope: CodeMemoryScope? = nil,
        repoKey: String? = nil,
        status: CodeMemoryItemStatus? = nil,
        query: String? = nil,
        limit: Int? = nil
    ) async throws -> [CodeMemoryItem] {
        var q: [(String, String?)] = []
        if let scope { q.append(("scope", scope.rawValue)) }
        if let repoKey, !repoKey.isEmpty { q.append(("repoKey", repoKey)) }
        if let status { q.append(("status", status.rawValue)) }
        if let query, !query.isEmpty { q.append(("q", query)) }
        if let limit, limit > 0 { q.append(("limit", String(limit))) }
        let data = try await getData(path: "v1/code/memory/items", query: q)
        struct Envelope: Decodable { let items: [CodeMemoryItem] }
        return try JSONDecoder().decode(Envelope.self, from: data).items
    }

    public func createCodeMemoryItem(_ input: CodeMemoryItemCreateInput) async throws -> CodeMemoryItem {
        try await sendJSON("POST", path: "v1/code/memory/items", body: input)
    }

    public func patchCodeMemoryItem(id: String, input: CodeMemoryItemPatchInput) async throws -> CodeMemoryItem {
        let safeId = Self.pathSegment(id)
        let data = try await sendEncodedData("PATCH", encodedPath: "v1/code/memory/items/\(safeId)", body: input)
        return try JSONDecoder().decode(CodeMemoryItem.self, from: data)
    }

    public func deleteCodeMemoryItem(id: String) async throws {
        let safeId = Self.pathSegment(id)
        let req = makeRequest(url: try encodedURL(path: "v1/code/memory/items/\(safeId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func fetchCodeMemorySummaries(repoKey: String? = nil) async throws -> CodeMemorySummaries {
        var q: [(String, String?)] = []
        if let repoKey, !repoKey.isEmpty { q.append(("repoKey", repoKey)) }
        let data = try await getData(path: "v1/code/memory/summaries", query: q)
        return try JSONDecoder().decode(CodeMemorySummaries.self, from: data)
    }

    public func updateCodeMemorySummary(scope: CodeMemoryScope, repoKey: String?, document: String, content: String) async throws {
        struct Body: Encodable {
            let scope: CodeMemoryScope
            let repoKey: String?
            let document: String
            let content: String
        }
        struct Resp: Decodable { let ok: Bool? }
        let _: Resp = try await sendJSON("PUT", path: "v1/code/memory/summaries", body: Body(scope: scope, repoKey: repoKey, document: document, content: content))
    }

    public func fetchCodeMemoryRollouts(repoKey: String? = nil, limit: Int? = nil) async throws -> [CodeMemoryRollout] {
        var q: [(String, String?)] = []
        if let repoKey, !repoKey.isEmpty { q.append(("repoKey", repoKey)) }
        if let limit, limit > 0 { q.append(("limit", String(limit))) }
        let data = try await getData(path: "v1/code/memory/rollouts", query: q)
        struct Envelope: Decodable { let rollouts: [CodeMemoryRollout] }
        return try JSONDecoder().decode(Envelope.self, from: data).rollouts
    }

    public func fetchCodeMemoryRollout(slug: String) async throws -> CodeMemoryRollout {
        let safe = Self.pathSegment(slug)
        let req = makeRequest(url: try encodedURL(path: "v1/code/memory/rollouts/\(safe)"), method: "GET")
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeMemoryRollout.self, from: data)
    }

    public func fetchCodeMemoryRuns(limit: Int? = nil) async throws -> [CodeMemoryRun] {
        var q: [(String, String?)] = []
        if let limit, limit > 0 { q.append(("limit", String(limit))) }
        let data = try await getData(path: "v1/code/memory/runs", query: q)
        struct Envelope: Decodable { let runs: [CodeMemoryRun] }
        return try JSONDecoder().decode(Envelope.self, from: data).runs
    }

    public func fetchCodeMemorySnapshots() async throws -> [CodeMemorySnapshot] {
        let data = try await getData(path: "v1/code/memory/snapshots")
        struct Envelope: Decodable { let snapshots: [CodeMemorySnapshot] }
        return try JSONDecoder().decode(Envelope.self, from: data).snapshots
    }

    public func triggerCodeMemoryExtract(threadId: String? = nil, force: Bool = false) async throws -> CodeMemoryExtractResult {
        struct Body: Encodable {
            let threadId: String?
            let force: Bool
        }
        return try await sendJSON("POST", path: "v1/code/memory/extract", body: Body(threadId: threadId, force: force))
    }

    public func triggerCodeMemoryConsolidate(force: Bool = false) async throws -> CodeMemoryConsolidateResult {
        struct Body: Encodable { let force: Bool }
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/memory/consolidate"), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.timeoutInterval = 210
        req.httpBody = try JSONEncoder().encode(Body(force: force))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeMemoryConsolidateResult.self, from: data)
    }

    public func rollbackCodeMemorySnapshot(snapshotId: String) async throws {
        let safe = Self.pathSegment(snapshotId)
        _ = try await sendEncodedData("POST", encodedPath: "v1/code/memory/rollback/\(safe)", body: [String: String](), timeoutInterval: 180)
    }

    public func resetCodeMemory() async throws {
        try await postNoDecode(path: "v1/code/memory/reset", body: [String: String]())
    }

    private func patchCodeThread<Body: Encodable>(threadId: String, body: Body) async throws -> CodeThread {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        let thread = try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
        invalidateCodeStateCache()
        return thread
    }

    public func listMacFolders(path: String?) async throws -> MacFolderListing {
        let items: [URLQueryItem] = (path?.isEmpty == false) ? [URLQueryItem(name: "path", value: path)] : []
        let url = try makeURL(path: "v1/code/folders", queryItems: items)
        let req = makeRequest(url: url, method: "GET")
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(MacFolderListing.self, from: data)
    }
    public func streamWorkspaceChanges() -> AsyncStream<BridgeFeedEvent> {
        let idleTimeout = codeStreamIdleTimeout
        let requestTimeout = max(1, Double(idleTimeout.components.seconds) + Double(idleTimeout.components.attoseconds) / 1e18)
        var request = makeRequest(url: baseURL.appendingPathComponent("v1/code/events"), method: "GET")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.timeoutInterval = requestTimeout
        return AsyncStream { continuation in
            let task = Task { [self, request] in
                do {
                    let (response, chunks, cancelStream) = try await self.chunkMultiplexer.start(request, on: self.streamSession)
                    defer { cancelStream() }
                    if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                        var scanner = SSEChunkLineScanner()
                        var parser = BridgeFeedParser()
                        try await Self.withIdleWatchdog(idleTimeout: idleTimeout, onTimeout: cancelStream) { markActivity in
                            for try await chunk in chunks {
                                if Task.isCancelled { break }
                                markActivity()
                                let keepGoing = scanner.feed(chunk) { slice in
                                    if Task.isCancelled { return false }
                                    let line = String(decoding: slice, as: UTF8.self)
                                    if let event = parser.consume(line) {
                                        continuation.yield(event)
                                    }
                                    return true
                                }
                                if !keepGoing { break }
                            }
                            if !Task.isCancelled {
                                scanner.flush { slice in
                                    let line = String(decoding: slice, as: UTF8.self)
                                    if let event = parser.consume(line) {
                                        continuation.yield(event)
                                    }
                                    return true
                                }
                            }
                        }
                    }
                } catch {
                    // The feed closed, timed out idle, or the task was cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: prompt,
            quotes: nil,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: prompt,
            quotes: quotes,
            inputSource: nil,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: nil
        )
    }

    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?
    ) async throws -> CodeFollowUpResponse {
        try await sendCodeFollowUp(
            threadId: threadId,
            mode: mode,
            prompt: prompt,
            quotes: quotes,
            inputSource: inputSource,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            idempotencyKey: idempotencyKey,
            references: nil
        )
    }

    /// Steers or queues a request with `references` as their own field (`POST /v1/code/threads/{id}/steer|queue`).
    public func sendCodeFollowUp(
        threadId: String,
        mode: CodeFollowUpMode,
        prompt: String,
        quotes: [CodeQuote]?,
        inputSource: VoiceInputSource?,
        images: [CodeImageAttachment]?,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?,
        idempotencyKey: String?,
        references: [CodeContextReference]?
    ) async throws -> CodeFollowUpResponse {
        struct Payload: Encodable {
            let prompt: String
            let quotes: [CodeQuote.Wire]?
            let references: [CodeContextReference]?
            let inputSource: VoiceInputSource?
            let images: [CodeImageAttachment]?
            let attachments: [CodeImageAttachment]?
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
        }
        let split = Self.splitAttachments(images)
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/\(mode.rawValue)",
            body: Payload(
                prompt: prompt,
                quotes: Self.quoteWires(quotes),
                references: Self.referenceWires(references),
                inputSource: inputSource,
                images: split.images,
                attachments: split.attachments,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort
            ),
            timeoutInterval: 20,
            idempotencyKey: idempotencyKey
        )
    }

    public func switchCodeThreadModel(
        threadId: String,
        model: String?,
        reasoningEffort: CodeReasoningEffort?,
        accessMode: CodeAccessMode?,
        idempotencyKey: String? = nil
    ) async throws -> CodeSwitchModelResponse {
        struct Payload: Encodable {
            let model: String?
            let reasoningEffort: CodeReasoningEffort?
            let accessMode: CodeAccessMode?
        }
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/switch-model",
            body: Payload(
                model: model,
                reasoningEffort: reasoningEffort,
                accessMode: accessMode
            ),
            timeoutInterval: 20,
            idempotencyKey: idempotencyKey
        )
    }

    public func editCodeQueueItem(threadId: String, itemId: String, prompt: String) async throws -> CodeThread {
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/queue/\(itemId)"), method: "PATCH")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(["prompt": prompt])
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
    }

    public func deleteCodeQueueItem(threadId: String, itemId: String) async throws -> CodeThread {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/threads/\(threadId)/queue/\(itemId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeThreadEnvelope.self, from: data).thread
    }

    public func reorderCodeQueue(threadId: String, ids: [String]) async throws -> CodeThread {
        let res: CodeThreadEnvelope = try await postJSON(path: "v1/code/threads/\(threadId)/queue/reorder", body: ["ids": ids])
        return res.thread
    }

    public func sendCodeQueueItemNow(threadId: String, itemId: String) async throws -> CodeFollowUpResponse {
        struct Empty: Encodable {}
        return try await postJSON(path: "v1/code/threads/\(threadId)/queue/\(itemId)/send", body: Empty())
    }

    public func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        try await rewindCodeThread(
            threadId: threadId,
            messageId: messageId,
            prompt: prompt,
            quotes: nil,
            restoreFiles: restoreFiles,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func rewindCodeThread(
        threadId: String,
        messageId: String,
        prompt: String,
        quotes: [CodeQuote]?,
        restoreFiles: Bool,
        model: String?,
        executionTarget: CodeExecutionTarget?,
        accessMode: CodeAccessMode?,
        reasoningEffort: CodeReasoningEffort?
    ) async throws -> CodeRewindResponse {
        struct Payload: Encodable {
            let messageId: String
            let prompt: String
            let quotes: [CodeQuote.Wire]?
            let restoreFiles: Bool
            let model: String?
            let executionTarget: CodeExecutionTarget?
            let accessMode: CodeAccessMode?
            let reasoningEffort: CodeReasoningEffort?
        }
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/rewind",
            body: Payload(
                messageId: messageId,
                prompt: prompt,
                quotes: Self.quoteWires(quotes),
                restoreFiles: restoreFiles,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort
            )
        )
    }

    public func revertCodeTurn(threadId: String, messageId: String) async throws -> CodeRevertResponse {
        try await postJSON(path: "v1/code/threads/\(threadId)/revert", body: ["messageId": messageId])
    }

    public func uploadCodeFile(
        projectId: String,
        threadId: String?,
        name: String,
        mimeType: String,
        dataBase64: String,
        idempotencyKey: String? = nil
    ) async throws -> CodeUploadResponse {
        struct Payload: Encodable {
            let threadId: String?
            let name: String
            let mimeType: String
            let dataBase64: String
        }
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/projects/\(projectId)/uploads"), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Self.nonEmpty(idempotencyKey) ?? UUID().uuidString.lowercased(), forHTTPHeaderField: "X-Morph-Idempotency-Key")
        req.timeoutInterval = 135
        req.httpBody = try JSONEncoder().encode(
            Payload(threadId: threadId, name: name, mimeType: mimeType, dataBase64: dataBase64)
        )
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(CodeUploadResponse.self, from: data)
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        struct FilesEnvelope: Decodable { let files: [String] }
        var items: [URLQueryItem] = [URLQueryItem(name: "q", value: query)]
        if let threadId, !threadId.isEmpty {
            items.append(URLQueryItem(name: "threadId", value: threadId))
        }
        let url = try makeURL(path: "v1/code/projects/\(projectId)/files", queryItems: items)
        let req = makeRequest(url: url, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(FilesEnvelope.self, from: data).files
    }

    public func fetchCodeGitStatus(projectId: String, threadId: String?) async throws -> CodeGitStatus {
        try await fetchCodeGitStatus(projectId: projectId, threadId: threadId, repoId: nil)
    }

    public func fetchCodeGitStatus(projectId: String, threadId: String?, repoId: String?) async throws -> CodeGitStatus {
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        var items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        if let repo = codeRepoQueryValue(repoId) {
            items.append(URLQueryItem(name: "repo", value: repo))
        }
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/status", queryItems: items)
        let req = makeRequest(url: url, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    // MARK: - Multi-repo projects (ENG-7636)

    public func fetchCodeProjectRepos(projectId: String) async throws -> CodeProjectReposResponse {
        let data = try await getData(path: "v1/code/projects/\(projectId)/repos")
        return try JSONDecoder().decode(CodeProjectReposResponse.self, from: data)
    }

    public func addCodeProjectRepo(projectId: String, path: String, name: String?, defaultBranch: String?) async throws -> CodeAddProjectRepoResponse {
        struct Payload: Encodable {
            let path: String
            let name: String?
            let defaultBranch: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/repos",
            body: Payload(path: path, name: Self.nonEmpty(name), defaultBranch: Self.nonEmpty(defaultBranch))
        )
        return try JSONDecoder().decode(CodeAddProjectRepoResponse.self, from: data)
    }

    public func removeCodeProjectRepo(projectId: String, repoId: String) async throws -> CodeRemoveProjectRepoResponse {
        let data = try await deleteData(path: "v1/code/projects/\(projectId)/repos/\(repoId)")
        return try JSONDecoder().decode(CodeRemoveProjectRepoResponse.self, from: data)
    }

    public func syncCodeThreadWorktrees(threadId: String) async throws -> CodeSyncWorktreesResponse {
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/worktrees/sync", body: [String: String]())
        return try JSONDecoder().decode(CodeSyncWorktreesResponse.self, from: data)
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        createThread: Bool,
        model: String?
    ) async throws -> CodeWorktreeResponse {
        struct Payload: Encodable {
            let branch: String
            let baseBranch: String?
            let createThread: Bool
            let model: String?
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/git/worktree",
            body: Payload(branch: branch, baseBranch: baseBranch, createThread: createThread, model: model)
        )
    }

    public func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        struct Payload: Encodable { let branch: String }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        let items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/checkout", queryItems: items)
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(branch: branch))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        struct Payload: Encodable { let path: String }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        let items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/revert", queryItems: items)
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool = false) async throws -> CodeGitFileDiff {
        try await fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged, repoId: nil)
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool, repoId: String?) async throws -> CodeGitFileDiff {
        struct DiffEnvelope: Decodable { let diff: CodeGitFileDiff }
        var items = [
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "staged", value: staged ? "1" : "0"),
        ]
        if let threadId, !threadId.isEmpty {
            items.append(URLQueryItem(name: "threadId", value: threadId))
        }
        if let repo = codeRepoQueryValue(repoId) {
            items.append(URLQueryItem(name: "repo", value: repo))
        }
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/diff", queryItems: items)
        let req = makeRequest(url: url, method: "GET")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(DiffEnvelope.self, from: data).diff
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String?
            let all: Bool
            let hunkIndex: Int?
            let hunkProof: String?
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        let items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/stage", queryItems: items)
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String?
            let all: Bool
            let hunkIndex: Int?
            let hunkProof: String?
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        let items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/unstage", queryItems: items)
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int, hunkProof: String) async throws -> CodeGitStatus {
        struct Payload: Encodable {
            let path: String
            let hunkIndex: Int
            let hunkProof: String
        }
        struct GitEnvelope: Decodable { let git: CodeGitStatus }
        let items: [URLQueryItem] = (threadId?.isEmpty == false) ? [URLQueryItem(name: "threadId", value: threadId)] : []
        let url = try makeURL(path: "v1/code/projects/\(projectId)/git/discard-hunk", queryItems: items)
        var req = makeRequest(url: url, method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(Payload(path: path, hunkIndex: hunkIndex, hunkProof: hunkProof))
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(GitEnvelope.self, from: data).git
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        try await commitCodeGit(projectId: projectId, threadId: threadId, message: message, amend: false)
    }

    /// Commits what is staged, or rewrites the last commit with `amend`. The amend flag is sent only when set.
    public func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        struct Payload: Encodable {
            let message: String
            let amend: Bool?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/commit",
            query: [("threadId", threadId)],
            body: Payload(message: message, amend: amend ? true : nil)
        )
        return try JSONDecoder().decode(CodeGitCommitResponse.self, from: data)
    }

    public func answerCodeQuestion(questionId: String, action: String, answers: [String: [String]], attachments: [CodeQuestionAttachment]?) async throws -> CodeUserQuestion {
        struct Payload: Encodable {
            let action: String
            let answers: [String: [String]]
            let attachments: [CodeQuestionAttachment]?

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(action, forKey: .action)
                try container.encode(answers, forKey: .answers)
                if let attachments, !attachments.isEmpty {
                    try container.encode(attachments, forKey: .attachments)
                }
            }

            enum CodingKeys: String, CodingKey { case action, answers, attachments }
        }
        struct QuestionEnvelope: Decodable { let question: CodeUserQuestion }
        let res: QuestionEnvelope = try await postJSON(
            path: "v1/code/questions/\(questionId)/answer",
            body: Payload(action: action, answers: answers, attachments: attachments),
            timeoutInterval: 20
        )
        invalidateCodeStateCache()
        return res.question
    }

    public func forkCodeThread(threadId: String, messageId: String? = nil, title: String? = nil) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {
            let messageId: String?
            let title: String?
        }
        let response: CodeForkThreadResponse = try await postJSON(
            path: "v1/code/threads/\(threadId)/fork",
            body: Payload(messageId: messageId, title: title)
        )
        invalidateCodeStateCache()
        return response
    }

    public func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async throws -> CodeTerminalSession {
        struct Payload: Encodable {
            let threadId: String?
            let cols: Int
            let rows: Int
        }
        struct SessionEnvelope: Decodable { let session: CodeTerminalSession }
        let res: SessionEnvelope = try await postJSON(
            path: "v1/code/projects/\(projectId)/terminal/sessions",
            body: Payload(threadId: threadId, cols: cols, rows: rows)
        )
        return res.session
    }

    public func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        let streamURL = baseURL.appendingPathComponent("v1/code/terminal/sessions/\(sessionId)/stream")
        let authToken = token
        let member = memberId
        let macId = Self.nonEmpty(selectedMacId)
        let idleTimeout = codeStreamIdleTimeout
        return AsyncStream { continuation in
            let task = Task { [self] in
                var req = URLRequest(url: streamURL)
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue(member, forHTTPHeaderField: "X-Morph-Member")
                req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
                req.timeoutInterval = 600
                if let authToken {
                    req.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
                }
                if let macId {
                    req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
                }
                do {
                    let (response, chunks, cancelStream) = try await self.chunkMultiplexer.start(req, on: self.streamSession)
                    defer { cancelStream() }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        continuation.finish()
                        return
                    }
                    let decoder = JSONDecoder()
                    var scanner = SSEChunkLineScanner()
                    var parser = SSEEventParser()
                    var exited = false
                    func handleFrame(_ frame: SSEByteEvent) -> Bool {
                        guard !frame.data.isEmpty,
                              let ev = try? decoder.decode(CodeTerminalStreamEvent.self, from: frame.data) else {
                            return true
                        }
                        continuation.yield(ev)
                        if ev.type == "exit" {
                            exited = true
                            return false
                        }
                        return true
                    }
                    try await Self.withIdleWatchdog(idleTimeout: idleTimeout, onTimeout: cancelStream) { markActivity in
                        for try await chunk in chunks {
                            if Task.isCancelled || exited { break }
                            markActivity()
                            let keepGoing = scanner.feed(chunk) { slice in
                                if Task.isCancelled { return false }
                                if let frame = parser.consumeUTF8Line(slice) {
                                    return handleFrame(frame)
                                }
                                return true
                            }
                            if !keepGoing { break }
                        }
                        if !Task.isCancelled && !exited {
                            scanner.flush { slice in
                                if let frame = parser.consumeUTF8Line(slice) {
                                    return handleFrame(frame)
                                }
                                return true
                            }
                            if !exited, let trailing = parser.finishByteEvent() {
                                _ = handleFrame(trailing)
                            }
                        }
                    }
                } catch {
                    // Stream terminated, timed out idle, or cancelled.
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        struct Payload: Encodable { let data: String }
        try await postNoDecode(path: "v1/code/terminal/sessions/\(sessionId)/input", body: Payload(data: data))
    }

    public func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        struct Payload: Encodable { let cols: Int; let rows: Int }
        try await postNoDecode(path: "v1/code/terminal/sessions/\(sessionId)/resize", body: Payload(cols: cols, rows: rows))
    }

    public func closeCodeTerminalSession(sessionId: String) async throws {
        let req = makeRequest(url: baseURL.appendingPathComponent("v1/code/terminal/sessions/\(sessionId)"), method: "DELETE")
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    public func fetchRawData(path: String) async throws -> Data {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetURL: URL
        if let abs = URL(string: trimmed), abs.scheme == "http" || abs.scheme == "https" {
            targetURL = abs
        } else {
            let cleaned = trimmed.hasPrefix("/") ? String(trimmed.dropFirst()) : trimmed
            targetURL = URL(string: cleaned, relativeTo: baseURL)?.absoluteURL ?? baseURL.appendingPathComponent(cleaned)
        }
        // An answer can show an image from any host. The token and member go only to this transport's own server.
        let sameOrigin = Self.sameOrigin(targetURL, baseURL)
        var req = sameOrigin ? makeRequest(url: targetURL, method: "GET") : URLRequest(url: targetURL)
        if !sameOrigin || MorphFileViewerSupport.isMutableCodeMediaURL(targetURL)
            || (trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")) {
            req = MorphFileViewerSupport.freshRequest(req)
        }
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return data
    }

    /// Same scheme, host and port, with the scheme's default port filled in.
    static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        func origin(_ url: URL) -> String {
            let scheme = url.scheme?.lowercased() ?? ""
            let port = url.port ?? (scheme == "https" ? 443 : 80)
            return "\(scheme)://\(url.host?.lowercased() ?? ""):\(port)"
        }
        return origin(lhs) == origin(rhs)
    }
    // MARK: - Production coding agent parity

    public func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/compact", body: EmptyBody())
        return try Self.decodeFlexible(CodeCompactThreadResponse.self, from: data, keys: ["compact"])
    }

    public func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        let data = try await getData(path: "v1/code/threads/\(threadId)/export")
        return try Self.decodeFlexible(CodeThreadExportResponse.self, from: data, keys: ["export"])
    }

    public func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int?) async throws -> CodeThreadMessagesResponse {
        let data = try await getData(
            path: "v1/code/threads/\(threadId)/messages",
            query: [("before", before), ("limit", limit.map { String(max($0, 1)) })],
            timeoutInterval: 15
        )
        return try JSONDecoder().decode(CodeThreadMessagesResponse.self, from: data)
    }

    public func fetchCodeMessagesPageIfModified(
        threadId: String,
        before: String? = nil,
        limit: Int? = nil,
        after: String? = nil
    ) async throws -> ConditionalFetchResult<CodeMessagesDeltaResponse> {
        var queryItems: [URLQueryItem] = []
        if let before, !before.isEmpty {
            queryItems.append(URLQueryItem(name: "before", value: before))
        }
        if let limit {
            queryItems.append(URLQueryItem(name: "limit", value: String(max(limit, 1))))
        }
        if let after, !after.isEmpty {
            queryItems.append(URLQueryItem(name: "after", value: after))
        }
        let url = try makeURL(path: "v1/code/threads/\(threadId)/messages", queryItems: queryItems)
        let cacheKey = "\(threadId)\u{1F}\(before ?? "")\u{1F}\(limit.map(String.init) ?? "")\u{1F}\(after ?? "")"
        return try await codeMessagesSingleFlight.run(key: cacheKey) { [self] in
            let cachedETag = self.codeMessagesETagCache.withLock { $0.get(cacheKey) }
            var req = self.makeRequest(url: url, method: "GET")
            req.timeoutInterval = 15
            if let cachedETag {
                req.setValue(cachedETag, forHTTPHeaderField: "If-None-Match")
            }
            let (data, response) = try await self.performRetryableData(for: req)
            if let http = response as? HTTPURLResponse, http.statusCode == 304 {
                if let refreshedETag = http.value(forHTTPHeaderField: "ETag"),
                   !refreshedETag.isEmpty,
                   refreshedETag != cachedETag {
                    self.codeMessagesETagCache.withLock { $0.set(cacheKey, etag: refreshedETag) }
                }
                return .notModified
            }
            try self.validate(response, data: data)
            let decoded = try JSONDecoder().decode(CodeMessagesDeltaResponse.self, from: data)
            if let http = response as? HTTPURLResponse {
                if let etag = http.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
                    self.codeMessagesETagCache.withLock { $0.set(cacheKey, etag: etag) }
                } else {
                    self.codeMessagesETagCache.withLock { $0.remove(cacheKey) }
                }
            }
            return .modified(decoded)
        }
    }

    public func forkCodeThread(
        threadId: String,
        upToMessageId: String?,
        createWorktree: Bool,
        branch: String?,
        baseBranch: String?
    ) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {
            /// The name older servers read, and the one newer servers may read.
            let messageId: String?
            let upToMessageId: String?
            let createWorktree: Bool?
            let branch: String?
            let baseBranch: String?
        }
        let message = Self.nonEmpty(upToMessageId)
        return try await postJSON(
            path: "v1/code/threads/\(threadId)/fork",
            body: Payload(
                messageId: message,
                upToMessageId: message,
                createWorktree: createWorktree ? true : nil,
                branch: Self.nonEmpty(branch),
                baseBranch: Self.nonEmpty(baseBranch)
            )
        )
    }

    public func createCodeSideChat(threadId: String, model: String?, effort: CodeReasoningEffort?) async throws -> CodeThread {
        struct Payload: Encodable {
            let model: String?
            let reasoningEffort: CodeReasoningEffort?
        }
        let res: CodeThreadEnvelope = try await postJSON(
            path: "v1/code/threads/\(threadId)/side",
            body: Payload(model: Self.nonEmpty(model), reasoningEffort: effort),
            timeoutInterval: 20
        )
        return res.thread
    }

    public func promoteCodeSideChat(threadId: String) async throws -> CodeForkThreadResponse {
        struct Payload: Encodable {}
        return try await postJSON(path: "v1/code/threads/\(threadId)/promote", body: Payload(), timeoutInterval: 20)
    }

    public func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["pinned": pinned])
    }

    public func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        let data = try await getData(path: "v1/code/approval-rules")
        return try Self.decodeFlexible([CodeApprovalRule].self, from: data, keys: ["rules", "approvalRules"])
    }

    public func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        struct Payload: Encodable {
            let projectId: String?
            let actionKind: String?
            let prefix: String
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/approval-rules",
            body: Payload(projectId: Self.nonEmpty(projectId), actionKind: Self.nonEmpty(actionKind), prefix: prefix)
        )
        return try Self.decodeFlexible(CodeApprovalRule.self, from: data, keys: ["rule"])
    }

    public func deleteCodeApprovalRule(id: String) async throws {
        _ = try await deleteData(path: "v1/code/approval-rules/\(id)")
    }

    public func gitPush(
        projectId: String,
        threadId: String?,
        remote: String?,
        branch: String?,
        setUpstream: Bool,
        forceWithLease: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let remote: String?
            let branch: String?
            let setUpstream: Bool
            let forceWithLease: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "push",
            body: Payload(remote: Self.nonEmpty(remote), branch: Self.nonEmpty(branch), setUpstream: setUpstream, forceWithLease: forceWithLease)
        )
    }

    public func gitPull(projectId: String, threadId: String?, rebase: Bool) async throws -> CodeGitOpResponse {
        struct Payload: Encodable { let rebase: Bool }
        return try await gitOp(projectId: projectId, threadId: threadId, op: "pull", body: Payload(rebase: rebase))
    }

    public func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        try await gitOp(projectId: projectId, threadId: threadId, op: "fetch", body: EmptyBody())
    }

    public func gitStash(
        projectId: String,
        threadId: String?,
        action: String,
        message: String?,
        includeUntracked: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let action: String
            let message: String?
            let includeUntracked: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "stash",
            body: Payload(action: action, message: Self.nonEmpty(message), includeUntracked: includeUntracked)
        )
    }

    public func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String?) async throws -> CodeGitBranchDiff {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/branch-diff",
            query: [("threadId", threadId), ("base", base)]
        )
        return try Self.decodeFlexible(CodeGitBranchDiff.self, from: data, keys: ["branchDiff", "diff"])
    }

    public func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool) async throws -> String {
        struct Payload: Encodable { let stagedOnly: Bool }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/commit-message",
            query: [("threadId", threadId)],
            body: Payload(stagedOnly: stagedOnly)
        )
        return try Self.decodeFlexible(String.self, from: data, keys: ["message", "commitMessage"])
    }

    public func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        let data = try await getData(path: "v1/code/projects/\(projectId)/git/pr", query: [("threadId", threadId)])
        return try JSONDecoder().decode(CodeGitPRStatusResponse.self, from: data)
    }

    public func createCodeGitPR(
        projectId: String,
        threadId: String?,
        title: String,
        body: String,
        base: String?,
        draft: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let title: String
            let body: String
            let base: String?
            let draft: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/create",
            body: Payload(title: title, body: body, base: Self.nonEmpty(base), draft: draft)
        )
    }

    public func mergeCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int?,
        method: String,
        deleteBranch: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let number: Int?
            let method: String
            let deleteBranch: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/merge",
            body: Payload(number: number, method: method, deleteBranch: deleteBranch)
        )
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        threadId: String?,
        copyEnv: Bool,
        runSetup: Bool
    ) async throws -> CodeWorktreeResponse {
        struct Payload: Encodable {
            let branch: String
            let baseBranch: String?
            let threadId: String?
            let copyEnv: Bool
            let runSetup: Bool
            let createThread: Bool
        }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/git/worktree",
            body: Payload(
                branch: branch,
                baseBranch: Self.nonEmpty(baseBranch),
                threadId: Self.nonEmpty(threadId),
                copyEnv: copyEnv,
                runSetup: runSetup,
                createThread: false
            )
        )
    }

    public func removeCodeWorktree(
        projectId: String,
        worktreePath: String,
        branch: String?,
        deleteBranch: Bool,
        force: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let worktreePath: String
            let branch: String?
            let deleteBranch: Bool
            let force: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: nil,
            op: "worktree/remove",
            body: Payload(worktreePath: worktreePath, branch: Self.nonEmpty(branch), deleteBranch: deleteBranch, force: force)
        )
    }

    public func applyCodeWorktree(
        projectId: String,
        threadId: String?,
        worktreePath: String,
        targetBranch: String?,
        mode: String
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let worktreePath: String
            let targetBranch: String?
            let mode: String
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "worktree/apply",
            body: Payload(worktreePath: worktreePath, targetBranch: Self.nonEmpty(targetBranch), mode: mode)
        )
    }

    public func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String?) async throws -> CodeWorkspaceTreeResponse {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/tree",
            query: [("threadId", threadId), ("path", path)]
        )
        return try Self.decodeFlexible(CodeWorkspaceTreeResponse.self, from: data, keys: ["tree"])
    }

    public func fetchCodeSkills(projectId: String?) async throws -> [CodeSkillItem] {
        try await fetchCodeSkills(projectId: projectId, scope: nil, includeBody: false)
    }

    public func fetchCodeSkills(projectId: String?, scope: String?, includeBody: Bool) async throws -> [CodeSkillItem] {
        var query: [(String, String?)] = [("projectId", Self.nonEmpty(projectId))]
        if let scope = Self.nonEmpty(scope) {
            query.append(("scope", scope))
        }
        if includeBody {
            query.append(("includeBody", "1"))
        }
        let data = try await getData(path: "v1/code/skills", query: query)
        return try Self.decodeFlexible([CodeSkillItem].self, from: data, keys: ["skills"])
    }

    public func fetchCodeSkill(slug: String, allowReadOnly: Bool = false, projectId: String? = nil) async throws -> CodeSkillDetail {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        var query: [(String, String?)] = []
        if allowReadOnly {
            query.append(("allowReadOnly", "1"))
        }
        if let projectId = Self.nonEmpty(projectId) {
            query.append(("projectId", projectId))
        }
        let data = try await getData(path: "v1/code/skills/\(encoded)", query: query)
        return try Self.decodeFlexible(CodeSkillDetail.self, from: data, keys: ["skill"])
    }

    public func saveCodeSkill(slug: String, description: String, body: String, content: String? = nil) async throws -> CodeSkillDetail {
        try await saveCodeSkill(slug: slug, description: description, body: body, content: content, shared: nil, autoInvoke: nil)
    }

    public func saveCodeSkill(slug: String, description: String, body: String, content: String? = nil, shared: Bool?) async throws -> CodeSkillDetail {
        try await saveCodeSkill(slug: slug, description: description, body: body, content: content, shared: shared, autoInvoke: nil)
    }

    public func saveCodeSkill(slug: String, description: String, body: String, content: String? = nil, shared: Bool?, autoInvoke: Bool?) async throws -> CodeSkillDetail {
        struct Payload: Encodable {
            let description: String
            let body: String
            let content: String?
            let shared: Bool?
            let autoInvoke: Bool?
        }
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let data = try await sendData(
            "PUT",
            path: "v1/code/skills/\(encoded)",
            body: Payload(description: description, body: body, content: content, shared: shared, autoInvoke: autoInvoke)
        )
        return try Self.decodeFlexible(CodeSkillDetail.self, from: data, keys: ["skill"])
    }

    public func setCodeSkillShared(slug: String, shared: Bool) async throws -> CodeSkillDetail {
        struct Payload: Encodable {
            let shared: Bool
        }
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let data = try await sendData(
            "PATCH",
            path: "v1/code/skills/\(encoded)",
            body: Payload(shared: shared)
        )
        return try Self.decodeFlexible(CodeSkillDetail.self, from: data, keys: ["skill"])
    }

    public func setCodeSkillAutoInvoke(slug: String, autoInvoke: Bool) async throws -> CodeSkillDetail {
        struct Payload: Encodable {
            let autoInvoke: Bool
        }
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        let data = try await sendData(
            "PATCH",
            path: "v1/code/skills/\(encoded)",
            body: Payload(autoInvoke: autoInvoke)
        )
        return try Self.decodeFlexible(CodeSkillDetail.self, from: data, keys: ["skill"])
    }

    public func deleteCodeSkill(slug: String) async throws {
        let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
        _ = try await deleteData(path: "v1/code/skills/\(encoded)")
    }

    public func syncCodeAccountSkills(_ skills: [CodeSkillSyncEntry]) async throws -> [CodeSkillItem] {
        struct Payload: Encodable {
            let skills: [CodeSkillSyncEntry]
        }
        let data = try await sendData("PUT", path: "v1/code/skills/sync", body: Payload(skills: skills))
        return try Self.decodeFlexible([CodeSkillItem].self, from: data, keys: ["skills"])
    }


    public func fetchCodeGitPRs(projectId: String, state: String) async throws -> [CodeGitPullRequest] {
        struct Envelope: Decodable { let prs: [CodeGitPullRequest] }
        let data = try await getData(
            path: "v1/code/projects/\(Self.pathSegment(projectId))/git/prs",
            query: [("state", state)]
        )
        return try JSONDecoder().decode(Envelope.self, from: data).prs
    }

    public func fetchCodeHarnessConfig(projectId: String?) async throws -> CodeHarnessConfig {
        let data = try await getData(path: "v1/code/harness/config", query: [("projectId", projectId)])
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    /// Saves the parts of the harness that are set; a nil part stays as it is.
    public func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?
    ) async throws -> CodeHarnessConfig {
        try await saveCodeHarnessConfig(
            projectId: projectId,
            agentsMd: agentsMd,
            mcpServers: mcpServers,
            hooks: nil,
            permissionRules: nil,
            autoCompactEnabled: nil,
            autoCompactTokens: nil,
            networkSandbox: nil
        )
    }

    /// Saves the parts of the harness that are set; a nil part stays as it is.
    public func saveCodeHarnessConfig(
        projectId: String?,
        agentsMd: String?,
        mcpServers: [CodeMCPServerConfig]?,
        hooks: [CodeHarnessHook]?,
        permissionRules: [CodeHarnessPermissionRule]?,
        autoCompactEnabled: Bool?,
        autoCompactTokens: Int?,
        networkSandbox: String?
    ) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let projectId: String?
            let agentsMd: String?
            let mcpServers: [CodeMCPServerConfig]?
            let hooks: [CodeHarnessHook]?
            let permissionRules: [CodeHarnessPermissionRule]?
            let autoCompactEnabled: Bool?
            let autoCompactTokens: Int?
            let networkSandbox: String?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(
                projectId: Self.nonEmpty(projectId),
                agentsMd: agentsMd,
                mcpServers: mcpServers,
                hooks: hooks,
                permissionRules: permissionRules,
                autoCompactEnabled: autoCompactEnabled,
                autoCompactTokens: autoCompactTokens,
                networkSandbox: networkSandbox
            )
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let providerHarnesses: [String: String]
        }
        let data = try await sendData("PUT", path: "v1/code/harness/config", body: Payload(providerHarnesses: providerHarnesses))
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeOrchestratorConfig(
        orchestratorModel: String?,
        workerDefaultModel: String?,
        workerEffort: String?,
        workerHarnesses: [String: String]?
    ) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let orchestratorModel: String?
            let workerDefaultModel: String?
            let workerEffort: String?
            let workerHarnesses: [String: String]?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(
                orchestratorModel: orchestratorModel,
                workerDefaultModel: workerDefaultModel,
                workerEffort: workerEffort,
                workerHarnesses: workerHarnesses
            )
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeComposerDefaults(
        defaultModel: String?,
        effortByModel: [String: String]?
    ) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let defaultModel: String?
            let defaultEffortByModel: [String: String]?
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(defaultModel: defaultModel, defaultEffortByModel: effortByModel)
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func saveCodeTitleAutoRefresh(_ enabled: Bool) async throws -> CodeHarnessConfig {
        struct Payload: Encodable {
            let titleAutoRefresh: Bool
        }
        let data = try await sendData(
            "PUT",
            path: "v1/code/harness/config",
            body: Payload(titleAutoRefresh: enabled)
        )
        return try Self.decodeFlexible(CodeHarnessConfig.self, from: data, keys: ["config", "harness"])
    }

    public func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        let data = try await getData(path: "v1/code/projects/\(projectId)/scripts")
        return try Self.decodeFlexible([CodeProjectScript].self, from: data, keys: ["scripts"])
    }

    public func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        struct Payload: Encodable { let scripts: [CodeProjectScript] }
        let data = try await sendData("PUT", path: "v1/code/projects/\(projectId)/scripts", body: Payload(scripts: scripts))
        return try Self.decodeFlexible([CodeProjectScript].self, from: data, keys: ["scripts"])
    }

    public func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        struct Payload: Encodable { let threadId: String? }
        return try await postJSON(
            path: "v1/code/projects/\(projectId)/scripts/\(Self.pathSegment(scriptId))/run",
            body: Payload(threadId: Self.nonEmpty(threadId))
        )
    }

    public func fetchCodeProjectConfig(projectId: String) async throws -> CodeProjectConfig {
        let data = try await getData(path: "v1/code/projects/\(Self.pathSegment(projectId))/config")
        return try Self.decodeFlexible(CodeProjectConfig.self, from: data, keys: ["config"])
    }

    public func updateCodeProjectConfig(projectId: String, patch: CodeProjectConfigPatch) async throws -> CodeProjectConfigUpdateResponse {
        let data = try await sendData("PATCH", path: "v1/code/projects/\(Self.pathSegment(projectId))/config", body: patch)
        return try JSONDecoder().decode(CodeProjectConfigUpdateResponse.self, from: data)
    }

    public func cleanupCodeProjectWorktrees(projectId: String) async throws -> CodeWorktreeCleanupResult {
        let data = try await sendData("POST", path: "v1/code/projects/\(Self.pathSegment(projectId))/worktrees/cleanup", body: EmptyBody())
        return try Self.decodeFlexible(CodeWorktreeCleanupResult.self, from: data, keys: ["result"])
    }

    public func fetchCodePreviewStatus(
        projectId: String?,
        threadId: String?,
        includeLogs: Bool = false
    ) async throws -> CodePreviewStatusResponse {
        var query: [(String, String?)] = []
        if let projectId = Self.nonEmpty(projectId) {
            query.append(("projectId", projectId))
        }
        if let threadId = Self.nonEmpty(threadId) {
            query.append(("threadId", threadId))
        }
        if includeLogs {
            query.append(("logs", "1"))
        }
        let data = try await getData(path: "v1/code/preview/status", query: query)
        return try JSONDecoder().decode(CodePreviewStatusResponse.self, from: data)
    }

    public func startCodePreview(_ request: CodePreviewStartRequest) async throws -> CodePreviewStatusResponse {
        let data = try await sendData("POST", path: "v1/code/preview/start", body: request)
        return try JSONDecoder().decode(CodePreviewStatusResponse.self, from: data)
    }

    public func stopCodePreview(
        sessionId: String?,
        sleepOnly: Bool = false,
        stopAll: Bool = false
    ) async throws -> CodePreviewStopResponse {
        struct Payload: Encodable {
            let sessionId: String?
            let sleepOnly: Bool?
            let stopAll: Bool?
        }
        let body = Payload(
            sessionId: Self.nonEmpty(sessionId),
            sleepOnly: sleepOnly ? true : nil,
            stopAll: stopAll ? true : nil
        )
        let data = try await sendData("POST", path: "v1/code/preview/stop", body: body)
        return try JSONDecoder().decode(CodePreviewStopResponse.self, from: data)
    }

    public func heartbeatCodePreview(sessionId: String?, focused: Bool = true) async throws -> CodePreviewSession {
        struct Payload: Encodable {
            let sessionId: String?
            let focused: Bool
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/preview/heartbeat",
            body: Payload(sessionId: Self.nonEmpty(sessionId), focused: focused)
        )
        return try JSONDecoder().decode(CodePreviewHeartbeatResponse.self, from: data).session
    }

    public func fetchCodePreviewLogs(sessionId: String?) async throws -> CodePreviewLogsResponse {
        var query: [(String, String?)] = []
        if let sessionId = Self.nonEmpty(sessionId) {
            query.append(("sessionId", sessionId))
        }
        let data = try await getData(path: "v1/code/preview/logs", query: query)
        return try JSONDecoder().decode(CodePreviewLogsResponse.self, from: data)
    }

    public func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        let data = try await getData(path: "health")
        return try JSONDecoder().decode(CodeDaemonHealth.self, from: data)
    }

    // MARK: - Parity v2

    public func fetchCodeGitPRDetails(projectId: String, threadId: String?, number: Int?) async throws -> CodeGitPRDetails {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/pr/details",
            query: [("threadId", threadId), ("number", number.map(String.init))]
        )
        return try Self.decodeFlexible(CodeGitPRDetails.self, from: data, keys: ["details"])
    }

    public func fetchCodeGitPRCILogs(
        projectId: String,
        threadId: String?,
        number: Int?,
        check: String?,
        tailLines: Int?
    ) async throws -> CodeGitCILogResponse {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/pr/ci-logs",
            query: [
                ("threadId", threadId),
                ("number", number.map(String.init)),
                ("check", check),
                ("tailLines", tailLines.map(String.init)),
            ]
        )
        return try JSONDecoder().decode(CodeGitCILogResponse.self, from: data)
    }

    public func replyCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int?,
        reviewThreadId: String?,
        body: String,
        resolve: Bool
    ) async throws -> CodeGitOpResponse {
        struct Payload: Encodable {
            let number: Int?
            let reviewThreadId: String?
            let body: String
            let resolve: Bool
        }
        return try await gitOp(
            projectId: projectId,
            threadId: threadId,
            op: "pr/reply",
            body: Payload(number: number, reviewThreadId: Self.nonEmpty(reviewThreadId), body: body, resolve: resolve)
        )
    }

    public func fetchCodeGitLog(projectId: String, threadId: String?, limit: Int) async throws -> [CodeGitCommitEntry] {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/log",
            query: [("threadId", threadId), ("limit", String(limit))]
        )
        return try Self.decodeFlexible([CodeGitCommitEntry].self, from: data, keys: ["commits", "log"])
    }

    public func fetchCodeGitCommitDiff(projectId: String, threadId: String?, sha: String) async throws -> CodeGitCommitDiff {
        let data = try await getData(
            path: "v1/code/projects/\(projectId)/git/commit-diff",
            query: [("threadId", threadId), ("sha", sha)]
        )
        return try Self.decodeFlexible(CodeGitCommitDiff.self, from: data, keys: ["commitDiff"])
    }

    public func runCodeGitReview(projectId: String, threadId: String?, scope: String, baseBranch: String?) async throws -> CodeReviewResponse {
        struct Payload: Encodable {
            let scope: String
            let baseBranch: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/review",
            query: [("threadId", threadId)],
            body: Payload(scope: scope, baseBranch: Self.nonEmpty(baseBranch))
        )
        return try Self.decodeFlexible(CodeReviewResponse.self, from: data, keys: ["review"])
    }

    public func fetchCodeCLISessions(provider: String, limit: Int) async throws -> [CodeCLISessionSummary] {
        let data = try await getData(path: "v1/code/cli-sessions", query: [("provider", provider), ("limit", String(limit))])
        return try Self.decodeFlexible([CodeCLISessionSummary].self, from: data, keys: ["sessions"])
    }

    public func importCodeCLISession(provider: String, sessionId: String, cwd: String, sourcePath: String?) async throws -> CodeCLISessionImportResponse {
        struct Payload: Encodable {
            let provider: String
            let sessionId: String
            let cwd: String
            let sourcePath: String?
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/cli-sessions/import",
            body: Payload(provider: provider, sessionId: sessionId, cwd: cwd, sourcePath: Self.nonEmpty(sourcePath))
        )
        return try JSONDecoder().decode(CodeCLISessionImportResponse.self, from: data)
    }

    public func fetchCodeCLIHandoff(threadId: String) async throws -> CodeCLISessionHandoff {
        let data = try await getData(path: "v1/code/threads/\(threadId)/cli-handoff")
        return try Self.decodeFlexible(CodeCLISessionHandoff.self, from: data, keys: ["handoff"])
    }

    public func settleCodeThread(threadId: String, settled: Bool) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["settled": settled])
    }

    public func snoozeCodeThread(threadId: String, until: String?) async throws -> CodeThread {
        // Dictionary encoding preserves `nil` as JSON `null` so the server clears an active snooze.
        try await patchCodeThread(threadId: threadId, body: ["snoozedUntil": until])
    }

    public func snoozeCodeThreadUntilSchedule(threadId: String, scheduleId: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["snoozedScheduleId": scheduleId])
    }

    public func smartSnoozeCodeThread(threadId: String, input: CodeThreadSnoozeInput) async throws -> CodeThreadSnoozeResponse {
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/snooze", body: input)
        let decoded = try JSONDecoder().decode(CodeThreadSnoozeResponse.self, from: data)
        invalidateCodeStateCache()
        return decoded
    }

    public func dismissCodeThreadReview(threadId: String) async throws -> CodeThread {
        try await patchCodeThread(threadId: threadId, body: ["review": "dismiss"])
    }

    /// Puts the thread back in Review, as undoing a snooze of a thread that was there does.
    public func requestCodeThreadReview(threadId: String, reason: String?) async throws -> CodeThread {
        var body: [String: String] = ["review": "request"]
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            body["reviewReason"] = reason
        }
        return try await patchCodeThread(threadId: threadId, body: body)
    }

    public func regenerateCodeThreadTitle(
        threadId: String,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let titleStyle: CodeTitleStyle?
            let titleFormat: String?
        }
        let payload = Payload(
            titleStyle: titleStyle,
            titleFormat: titleStyle == .custom ? titleFormat : nil
        )
        let data = try await sendData("POST", path: "v1/code/threads/\(threadId)/regenerate-title", body: payload)
        let thread = try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
        invalidateCodeStateCache()
        return thread
    }

    public func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil
    ) async throws -> CodeThread {
        let payload = CodeDelegateRequest(
            brief: prompt,
            worktree: worktree,
            model: Self.nonEmpty(model),
            effort: Self.nonEmpty(effort),
            accessMode: Self.nonEmpty(accessMode)
        )
        let data = try await sendData("POST", path: "v1/code/threads/\(parentThreadId)/delegate", body: payload)
        if let response = try? JSONDecoder().decode(CodeDelegateResponse.self, from: data) {
            return response.thread
        }
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread", "childThread"])
    }

    public func fetchCodeChildThreads(parentThreadId: String) async throws -> [CodeThread] {
        struct ChildEntry: Decodable {
            let thread: CodeThread
            let status: String?
            let latestSummary: String?
        }
        struct ChildrenEnvelope: Decodable {
            let children: [ChildEntry]
        }
        let data = try await getData(path: "v1/code/threads/\(parentThreadId)/children")
        if let wrapped = try? JSONDecoder().decode(ChildrenEnvelope.self, from: data) {
            return wrapped.children.map(\.thread)
        }
        return try Self.decodeFlexible([CodeThread].self, from: data, keys: ["children", "threads"])
    }

    public func mergeBackCodeThread(sourceThreadId: String, targetThreadId: String) async throws {
        struct Payload: Encodable { let targetThreadId: String }
        try await postNoDecode(
            path: "v1/code/threads/\(sourceThreadId)/merge-back",
            body: Payload(targetThreadId: targetThreadId)
        )
    }

    public func fetchCodeSwarm(threadId: String) async throws -> CodeSwarmState? {
        struct Envelope: Decodable { let swarm: CodeSwarmState? }
        let data = try await getData(path: "v1/code/threads/\(threadId)/swarm")
        return try JSONDecoder().decode(Envelope.self, from: data).swarm
    }

    public func killCodeSwarmWorker(threadId: String, name: String, removeWorktree: Bool = false) async throws -> CodeSwarmWorker {
        struct Payload: Encodable { let removeWorktree: Bool }
        struct Envelope: Decodable { let worker: CodeSwarmWorker }
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/swarm/workers/\(Self.pathSegment(name))/kill",
            body: Payload(removeWorktree: removeWorktree)
        )
        return try JSONDecoder().decode(Envelope.self, from: data).worker
    }

    public func watchCodePR(
        threadId: String,
        url: String? = nil,
        repo: String? = nil,
        number: Int? = nil,
        until: String
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let url: String?
            let repo: String?
            let number: Int?
            let until: String
        }
        let data = try await sendData(
            "POST",
            path: "v1/code/threads/\(threadId)/watch-pr",
            body: Payload(url: Self.nonEmpty(url), repo: Self.nonEmpty(repo), number: number, until: until)
        )
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
    }

    public func unwatchCodePR(
        threadId: String,
        url: String? = nil,
        number: Int? = nil
    ) async throws -> CodeThread {
        struct Payload: Encodable {
            let url: String?
            let number: Int?
        }
        let targetURL = self.url(
            path: "v1/code/threads/\(threadId)/watch-pr",
            query: [("url", Self.nonEmpty(url)), ("number", number.map(String.init))]
        )
        var req = makeRequest(url: targetURL, method: "DELETE")
        if Self.nonEmpty(url) != nil || number != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(Payload(url: Self.nonEmpty(url), number: number))
        }
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try Self.decodeFlexible(CodeThread.self, from: data, keys: ["thread"])
    }

    public func fetchCodePRGuide(threadId: String, generate: Bool = false) async throws -> CodePRGuide {
        let data: Data
        if generate {
            data = try await sendData("POST", path: "v1/code/threads/\(threadId)/pr-guide", body: EmptyBody())
        } else {
            data = try await getData(path: "v1/code/threads/\(threadId)/pr-guide")
        }
        return try Self.decodeFlexible(CodePRGuide.self, from: data, keys: ["guide"])
    }

    /// Streams assembled SSE `data:` payloads from `/v1/code/events` on both Cloud and Local transports, sending
    /// `Last-Event-ID` across reconnects and terminating when idle past `codeStreamIdleTimeout`.
    public func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        let idleTimeout = codeStreamIdleTimeout
        let requestTimeout = max(1, Double(idleTimeout.components.seconds) + Double(idleTimeout.components.attoseconds) / 1e18)
        var req = makeRequest(url: baseURL.appendingPathComponent("v1/code/events"), method: "GET")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.timeoutInterval = requestTimeout
        let savedLastEventId = lastCodeEventsId.withLock { $0 }
        if let savedLastEventId, !savedLastEventId.isEmpty {
            req.setValue(savedLastEventId, forHTTPHeaderField: "Last-Event-ID")
        }
        return AsyncThrowingStream { continuation in
            let task = Task { [self, req] in
                do {
                    let (response, chunks, cancelStream) = try await self.chunkMultiplexer.start(req, on: self.streamSession)
                    defer { cancelStream() }
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        let body = try await Self.readCappedErrorBody(fromChunks: chunks, limit: 4096)
                        if http.statusCode == 401 || http.statusCode == 403 {
                            self.lastCodeEventsId.withLock { $0 = nil }
                        }
                        let serverErr = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: body).error
                        continuation.finish(throwing: SyncError.httpStatus(http.statusCode, serverErr))
                        return
                    }
                    var scanner = SSEChunkLineScanner()
                    var parser = SSEEventParser(initialLastEventId: savedLastEventId)
                    var stopped = false
                    func handleEvent(_ sse: SSEByteEvent) -> Bool {
                        if let id = sse.id, !id.isEmpty {
                            self.lastCodeEventsId.withLock { $0 = id }
                        }
                        let payload = String(decoding: sse.data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        if sse.event == "resync" {
                            self.lastCodeEventsId.withLock { $0 = nil }
                            continuation.yield(payload.isEmpty ? #"{"type":"resync"}"# : payload)
                            stopped = true
                            return false
                        }
                        if !payload.isEmpty {
                            continuation.yield(payload)
                        }
                        return true
                    }
                    try await Self.withIdleWatchdog(idleTimeout: idleTimeout, onTimeout: cancelStream) { markActivity in
                        for try await chunk in chunks {
                            if Task.isCancelled || stopped { break }
                            markActivity()
                            let keepGoing = scanner.feed(chunk) { slice in
                                if Task.isCancelled { return false }
                                if let finished = parser.consumeUTF8Line(slice) {
                                    return handleEvent(finished)
                                }
                                return true
                            }
                            if !keepGoing { break }
                        }
                        if !Task.isCancelled && !stopped {
                            scanner.flush { slice in
                                if let finished = parser.consumeUTF8Line(slice) {
                                    return handleEvent(finished)
                                }
                                return true
                            }
                            if !stopped, let trailing = parser.finishByteEvent() {
                                _ = handleEvent(trailing)
                            }
                        }
                    }
                    continuation.finish()
                } catch {
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil
    ) async throws -> CodeSchedule {
        try await createCodeSchedule(
            CodeScheduleInput(
                title: title,
                prompt: prompt,
                projectId: projectId,
                threadId: threadId,
                timezone: timezone,
                model: model,
                reasoningEffort: reasoningEffort,
                accessMode: accessMode,
                enabled: true,
                runAt: Self.nonEmpty(runAt),
                afterSeconds: afterSeconds
            )
        )
    }

    private func gitOp<Body: Encodable>(projectId: String, threadId: String?, op: String, body: Body) async throws -> CodeGitOpResponse {
        let data = try await sendData(
            "POST",
            path: "v1/code/projects/\(projectId)/git/\(op)",
            query: [("threadId", threadId)],
            body: body
        )
        return try JSONDecoder().decode(CodeGitOpResponse.self, from: data)
    }

    // MARK: - HTTP helpers

    private struct EmptyBody: Encodable {}

    /// Images go in `images` as before. When some attachments are other files, those go in `attachments`, which
    /// servers that know them read, and `images` keeps only the images.
    static func splitAttachments(_ items: [CodeImageAttachment]?) -> (images: [CodeImageAttachment]?, attachments: [CodeImageAttachment]?) {
        guard let items else { return (nil, nil) }
        let files = items.filter { !$0.isImage }
        guard !files.isEmpty else { return (items, nil) }
        let images = items.filter(\.isImage)
        return (images.isEmpty ? nil : images, files)
    }

    private struct AnyCodingKey: CodingKey {
        let stringValue: String
        let intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
            self.intValue = nil
        }

        init?(intValue: Int) {
            self.stringValue = String(intValue)
            self.intValue = intValue
        }

        init(_ string: String) {
            self.stringValue = string
            self.intValue = nil
        }
    }

    private static let flexibleKeysUserInfoKey = CodingUserInfoKey(rawValue: "morph.decodeFlexible.keys")!

    private struct FlexibleEnvelope<T: Decodable>: Decodable {
        let value: T

        init(from decoder: Decoder) throws {
            if let keys = decoder.userInfo[URLSessionMorphTransport.flexibleKeysUserInfoKey] as? [String],
               !keys.isEmpty,
               let container = try? decoder.container(keyedBy: AnyCodingKey.self) {
                for rawKey in keys {
                    let key = AnyCodingKey(rawKey)
                    guard container.contains(key), (try? container.decodeNil(forKey: key)) == false else {
                        continue
                    }
                    if let decoded = try? container.decode(T.self, forKey: key) {
                        self.value = decoded
                        return
                    }
                }
            }
            self.value = try T(from: decoder)
        }
    }

    /// A body or response wrapped in a key, such as `{"rules": [...]}`, or the value itself: servers differ.
    /// Single-pass `AnyCodingKey` decode avoiding triple-pass `JSONSerialization` round-trips.
    static func decodeFlexible<T: Decodable>(_ type: T.Type, from data: Data, keys: [String]) throws -> T {
        let decoder = JSONDecoder()
        if keys.isEmpty {
            return try decoder.decode(T.self, from: data)
        }
        decoder.userInfo[flexibleKeysUserInfoKey] = keys
        return try decoder.decode(FlexibleEnvelope<T>.self, from: data).value
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return value
    }

    /// One path segment: a name with a slash or a question mark stays one segment.
    private static func pathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Builds a URL from a pre-encoded relative path without double-escaping percent sequences.
    private func encodedURL(path: String, query: [(String, String?)] = []) throws -> URL {
        guard let baseHost = baseURL.host, !baseHost.isEmpty else {
            throw URLError(.badURL)
        }
        let base = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var comps = URLComponents(string: "\(base)/\(path)") else {
            throw URLError(.badURL)
        }
        let items = query.compactMap { name, value -> URLQueryItem? in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: name, value: value)
        }
        if !items.isEmpty {
            comps.queryItems = items
        }
        guard let url = comps.url, let host = url.host, !host.isEmpty else {
            throw URLError(.badURL)
        }
        return url
    }

    private func sendEncodedData<Body: Encodable>(
        _ method: String,
        encodedPath: String,
        body: Body,
        timeoutInterval: TimeInterval? = nil
    ) async throws -> Data {
        var req = makeRequest(url: try encodedURL(path: encodedPath), method: method)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let timeoutInterval {
            req.timeoutInterval = timeoutInterval
        }
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    private func url(path: String, query: [(String, String?)]) -> URL {
        let base = baseURL.appendingPathComponent(path)
        let items = query.compactMap { name, value -> URLQueryItem? in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: name, value: value)
        }
        guard !items.isEmpty, var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return base }
        comps.queryItems = items
        return comps.url ?? base
    }

    private static func defaultMutationTimeout(for path: String) -> TimeInterval {
        let pathname = "/" + String(path.drop(while: { $0 == "/" }).prefix { $0 != "?" })
        let slowSegments = ["/uploads", "/compact", "/worktree", "/git/", "/exec", "/rewind", "/revert", "/fork", "/pr-guide"]
        if slowSegments.contains(where: { pathname.contains($0) }) || pathname.hasSuffix("/wait") {
            return 135
        }
        return 60
    }

    private static func shouldRetryURLError(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed:
            return true
        default:
            return false
        }
    }

    private static func shouldRetryHTTPResponse(statusCode: Int, data: Data, retryRelayDisconnect: Bool) -> Bool {
        let code = (try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data))?.error
        switch statusCode {
        case 502:
            if code == nil {
                return true
            }
            if retryRelayDisconnect && (code == "mac_disconnected" || code == "mac_unreachable") {
                return true
            }
            return code == "broker_unreachable"
        case 503:
            return code != "mac_offline" && code != "broker_not_configured"
        case 504:
            return true
        default:
            return false
        }
    }

    private static func retryBackoffDelay(attempt: Int) -> Duration {
        let baseMs = attempt == 0 ? 200 : 500
        let jitterMs = Int.random(in: 0...100)
        return .milliseconds(baseMs + jitterMs)
    }

    /// Retries transient transport failures (`.networkConnectionLost`, `.timedOut`, `.cannotConnectToHost`,
    /// `.dnsLookupFailed`) and transient gateway/relay responses (edge `502`, `502 mac_disconnected` /
    /// `mac_unreachable` / `broker_unreachable`, `503` except `mac_offline`/`broker_not_configured`, and `504`) up to
    /// `maxRetries` times with jittered backoff for idempotent reads and keyed uploads.
    private func performRetryableData(
        for request: URLRequest,
        retryRelayDisconnect: Bool = true,
        maxRetries: Int = 2
    ) async throws -> (Data, URLResponse) {
        let effectiveRequest = request
        var attempt = 0
        while true {
            do {
                let (data, response) = try await session.data(for: effectiveRequest)
                if attempt < maxRetries,
                   !Task.isCancelled,
                   let http = response as? HTTPURLResponse,
                   Self.shouldRetryHTTPResponse(statusCode: http.statusCode, data: data, retryRelayDisconnect: retryRelayDisconnect) {
                    try await Task.sleep(for: Self.retryBackoffDelay(attempt: attempt))
                    attempt += 1
                    continue
                }
                return (data, response)
            } catch let error as URLError where attempt < maxRetries && !Task.isCancelled && Self.shouldRetryURLError(error) {
                try await Task.sleep(for: Self.retryBackoffDelay(attempt: attempt))
                attempt += 1
            }
        }
    }

    private func getData(path: String, query: [(String, String?)] = [], timeoutInterval: TimeInterval? = nil, fresh: Bool = false) async throws -> Data {
        var req = makeRequest(url: url(path: path, query: query), method: "GET")
        if fresh { req = MorphFileViewerSupport.freshRequest(req) }
        if let timeoutInterval {
            req.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await performRetryableData(for: req)
        try validate(response, data: data)
        return data
    }

    private func sendData<Body: Encodable>(
        _ method: String,
        path: String,
        query: [(String, String?)] = [],
        body: Body,
        timeoutInterval: TimeInterval? = nil,
        idempotencyKey: String? = nil
    ) async throws -> Data {
        var req = makeRequest(url: url(path: path, query: query), method: method)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cleanedKey = Self.nonEmpty(idempotencyKey) {
            req.setValue(cleanedKey, forHTTPHeaderField: "X-Morph-Idempotency-Key")
        }
        req.timeoutInterval = timeoutInterval ?? Self.defaultMutationTimeout(for: path)
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    private func deleteData(path: String, query: [(String, String?)] = [], timeoutInterval: TimeInterval? = nil) async throws -> Data {
        var req = makeRequest(url: url(path: path, query: query), method: "DELETE")
        if let timeoutInterval {
            req.timeoutInterval = timeoutInterval
        }
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return data
    }

    private func makeRequest(url: URL, method: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !memberId.isEmpty {
            req.setValue(memberId, forHTTPHeaderField: "X-Morph-Member")
        }
        req.setValue(MorphLocalization.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
        if let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let macId = Self.nonEmpty(selectedMacId) {
            req.setValue(macId, forHTTPHeaderField: "x-morph-mac-id")
        }
        return req
    }

    private func postJSON<Body: Encodable, Output: Decodable>(
        path: String,
        body: Body,
        timeoutInterval: TimeInterval? = nil,
        idempotencyKey: String? = nil
    ) async throws -> Output {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cleanedKey = Self.nonEmpty(idempotencyKey) {
            req.setValue(cleanedKey, forHTTPHeaderField: "X-Morph-Idempotency-Key")
        }
        req.timeoutInterval = timeoutInterval ?? Self.defaultMutationTimeout(for: path)
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(Output.self, from: data)
    }

    private func sendJSON<Body: Encodable, Output: Decodable>(_ method: String, path: String, body: Body) async throws -> Output {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: method)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
        return try JSONDecoder().decode(Output.self, from: data)
    }

    private func postNoDecode<Body: Encodable>(
        path: String,
        body: Body,
        timeoutInterval: TimeInterval? = nil,
        idempotencyKey: String? = nil
    ) async throws {
        var req = makeRequest(url: baseURL.appendingPathComponent(path), method: "POST")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let cleanedKey = Self.nonEmpty(idempotencyKey) {
            req.setValue(cleanedKey, forHTTPHeaderField: "X-Morph-Idempotency-Key")
        }
        req.timeoutInterval = timeoutInterval ?? Self.defaultMutationTimeout(for: path)
        req.httpBody = try JSONEncoder().encode(body)
        let (data, response) = try await session.data(for: req)
        try validate(response, data: data)
    }

    private func validate(_ response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            let serverErr = try? JSONDecoder().decode(ServerErrorEnvelope.self, from: data).error
            throw SyncError.httpStatus(http.statusCode, serverErr)
        }
    }
}

/// Coordinates local-first optimistic mutations, real-time SSE delta triggers, and daemon sync.
public actor SyncEngine {
    public let store: LocalStore
    /// The connection this engine syncs over. Morph Code calls that keep no local copy use it directly.
    public nonisolated let transport: MorphTransport
    /// Optional separate local daemon transport (defaults to `transport`).
    private var localCodeTransport: MorphTransport?

    public init(store: LocalStore, transport: MorphTransport) {
        self.store = store
        self.transport = transport
    }

    /// Registers this Mac's local morphcode daemon transport, or removes it with nil.
    public func setLocalCodeTransport(_ bridge: MorphTransport?) {
        localCodeTransport = bridge
    }

    private func codeTransport(for target: CodeExecutionTarget) throws -> MorphTransport {
        switch target {
        case .cloud:
            return transport
        case .local:
            return localCodeTransport ?? transport
        }
    }

    public func createVoiceTranscriptionSession(
        _ request: VoiceTranscriptionSessionRequest
    ) async throws -> VoiceTranscriptionSession {
        try await transport.createVoiceTranscriptionSession(request)
    }

    public func fetchCustomProviders() async throws -> CustomProvidersListResponse {
        try await transport.fetchCustomProviders()
    }

    public func upsertCustomProvider(_ request: UpsertCustomProviderRequest) async throws -> UpsertCustomProviderResponse {
        try await transport.upsertCustomProvider(request)
    }

    public func deleteCustomProvider(id: String) async throws {
        try await transport.deleteCustomProvider(id: id)
    }

    public func discoverCustomProviderModels(id: String, save: Bool) async throws -> DiscoverCustomProviderModelsResponse {
        try await transport.discoverCustomProviderModels(id: id, save: save)
    }

    // MARK: - Morph Code & Team Google Login

    public func fetchCodeState(timeoutInterval: TimeInterval? = nil) async throws -> MorphCodeStateSnapshot {
        let state = try await transport.fetchCodeState(timeoutInterval: timeoutInterval)
        store.cacheCodeStateAsync(state)
        return state
    }

    public func fetchCodeStateIfModified(
        timeoutInterval: TimeInterval? = nil,
        force: Bool = false
    ) async throws -> ConditionalFetchResult<MorphCodeStateSnapshot> {
        let result = try await transport.fetchCodeStateIfModified(timeoutInterval: timeoutInterval, force: force)
        if case .modified(let state) = result {
            store.cacheCodeStateAsync(state)
        }
        return result
    }

    public func fetchCodeModels() async throws -> [CodeModelOption] {
        try await transport.fetchCodeModels()
    }

    public func createCodeProject(
        name: String,
        workspacePath: String? = nil,
        repoUrl: String? = nil,
        defaultTarget: CodeExecutionTarget = .cloud,
        defaultModel: String = "agy/gemini-4-neon-high"
    ) async throws -> CodeProject {
        try await transport.createCodeProject(
            name: name,
            workspacePath: workspacePath,
            repoUrl: repoUrl,
            defaultTarget: defaultTarget,
            defaultModel: defaultModel
        )
    }

    public func deleteCodeProject(id: String) async throws {
        try await transport.deleteCodeProject(id: id)
    }

    public func createCodeThread(
        projectId: String,
        title: String,
        model: String,
        executionTarget: CodeExecutionTarget,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        worktree: Bool = false,
        baseBranch: String? = nil,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil,
        idempotencyKey: String? = nil
    ) async throws -> CodeThread {
        try await transport.createCodeThread(
            projectId: projectId,
            title: title,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort,
            worktree: worktree,
            baseBranch: baseBranch,
            titleStyle: titleStyle,
            titleFormat: titleFormat,
            idempotencyKey: idempotencyKey
        )
    }

    public func deleteCodeThread(id: String) async throws {
        try await transport.deleteCodeThread(id: id)
        try? store.removeCodeThreadFromSearch(threadId: id)
    }

    public func fetchCodeMessages(threadId: String) async throws -> CodeThreadMessagesResponse {
        let res = try await transport.fetchCodeMessages(threadId: threadId)
        store.cacheCodeMessagesAsync(res.messages, threadId: threadId)
        indexForSearchAsync(res)
        await store.flushAsyncWritesAsync()
        return res
    }

    /// One page of a thread's conversation. Pages are indexed for search as they arrive; the latest page is cached.
    public func fetchCodeMessagesPage(threadId: String, before: String?, limit: Int? = nil) async throws -> CodeThreadMessagesResponse {
        let res = try await transport.fetchCodeMessagesPage(threadId: threadId, before: before, limit: limit)
        if before == nil, res.hasMore != true {
            store.cacheCodeMessagesAsync(res.messages, threadId: threadId)
        }
        indexForSearchAsync(res)
        return res
    }

    /// Conditional/delta message page fetch (`If-None-Match` -> `.notModified`, optional `?after=` delta).
    public func fetchCodeMessagesPageIfModified(
        threadId: String,
        before: String? = nil,
        limit: Int? = nil,
        after: String? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> ConditionalFetchResult<CodeMessagesDeltaResponse> {
        let result = try await codeTransport(for: target).fetchCodeMessagesPageIfModified(
            threadId: threadId,
            before: before,
            limit: limit,
            after: after
        )
        if case .modified(let res) = result {
            if !res.isDelta, before == nil, after == nil, res.hasMore != true {
                store.cacheCodeMessagesAsync(res.messages, threadId: threadId)
            }
            if let thread = res.thread {
                store.indexCodeThreadsAsync([thread])
                store.indexCodeMessagesAsync(
                    threadId: thread.id,
                    projectId: thread.projectId,
                    threadTitle: thread.title,
                    messages: res.messages
                )
            }
        }
        return result
    }

    private func indexForSearchAsync(_ res: CodeThreadMessagesResponse) {
        store.indexCodeThreadsAsync([res.thread])
        store.indexCodeMessagesAsync(
            threadId: res.thread.id,
            projectId: res.thread.projectId,
            threadTitle: res.thread.title,
            messages: res.messages
        )
    }

    public func sendCodeMessage(
        threadId: String,
        prompt: String,
        images: [CodeImageAttachment]? = nil,
        model: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        accessMode: CodeAccessMode? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        idempotencyKey: String? = nil
    ) async throws -> CodeSendMessageResponse {
        if let idempotencyKey {
            return try await transport.sendCodeMessage(
                threadId: threadId,
                prompt: prompt,
                quotes: nil,
                inputSource: nil,
                images: images,
                model: model,
                executionTarget: executionTarget,
                accessMode: accessMode,
                reasoningEffort: reasoningEffort,
                idempotencyKey: idempotencyKey
            )
        }
        return try await transport.sendCodeMessage(
            threadId: threadId,
            prompt: prompt,
            images: images,
            model: model,
            executionTarget: executionTarget,
            accessMode: accessMode,
            reasoningEffort: reasoningEffort
        )
    }

    public func uploadCodeFile(
        projectId: String,
        threadId: String?,
        name: String,
        mimeType: String,
        dataBase64: String,
        idempotencyKey: String? = nil
    ) async throws -> CodeUploadResponse {
        try await transport.uploadCodeFile(
            projectId: projectId,
            threadId: threadId,
            name: name,
            mimeType: mimeType,
            dataBase64: dataBase64,
            idempotencyKey: idempotencyKey
        )
    }

    public func searchCodeFiles(projectId: String, threadId: String?, query: String) async throws -> [String] {
        try await transport.searchCodeFiles(projectId: projectId, threadId: threadId, query: query)
    }

    public func fetchCodeGitStatus(projectId: String, threadId: String?, repoId: String? = nil) async throws -> CodeGitStatus {
        try await transport.fetchCodeGitStatus(projectId: projectId, threadId: threadId, repoId: repoId)
    }

    // MARK: - Multi-repo projects (ENG-7636)

    public func fetchCodeProjectRepos(projectId: String) async throws -> CodeProjectReposResponse {
        try await transport.fetchCodeProjectRepos(projectId: projectId)
    }

    public func addCodeProjectRepo(projectId: String, path: String, name: String? = nil, defaultBranch: String? = nil) async throws -> CodeAddProjectRepoResponse {
        try await transport.addCodeProjectRepo(projectId: projectId, path: path, name: name, defaultBranch: defaultBranch)
    }

    public func removeCodeProjectRepo(projectId: String, repoId: String) async throws -> CodeRemoveProjectRepoResponse {
        try await transport.removeCodeProjectRepo(projectId: projectId, repoId: repoId)
    }

    public func syncCodeThreadWorktrees(threadId: String) async throws -> CodeSyncWorktreesResponse {
        try await transport.syncCodeThreadWorktrees(threadId: threadId)
    }

    public func createCodeWorktree(projectId: String, branch: String, baseBranch: String?, createThread: Bool, model: String?) async throws -> CodeWorktreeResponse {
        try await transport.createCodeWorktree(projectId: projectId, branch: branch, baseBranch: baseBranch, createThread: createThread, model: model)
    }

    public func checkoutCodeBranch(projectId: String, threadId: String?, branch: String) async throws -> CodeGitStatus {
        try await transport.checkoutCodeBranch(projectId: projectId, threadId: threadId, branch: branch)
    }

    public func revertCodeFile(projectId: String, threadId: String?, path: String) async throws -> CodeGitStatus {
        try await transport.revertCodeFile(projectId: projectId, threadId: threadId, path: path)
    }

    public func fetchCodeGitFileDiff(projectId: String, threadId: String?, path: String, staged: Bool = false, repoId: String? = nil) async throws -> CodeGitFileDiff {
        try await transport.fetchCodeGitFileDiff(projectId: projectId, threadId: threadId, path: path, staged: staged, repoId: repoId)
    }

    public func stageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async throws -> CodeGitStatus {
        try await transport.stageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof)
    }

    public func unstageCodeGit(projectId: String, threadId: String?, path: String? = nil, all: Bool = false, hunkIndex: Int? = nil, hunkProof: String? = nil) async throws -> CodeGitStatus {
        try await transport.unstageCodeGit(projectId: projectId, threadId: threadId, path: path, all: all, hunkIndex: hunkIndex, hunkProof: hunkProof)
    }

    public func discardCodeGitHunk(projectId: String, threadId: String?, path: String, hunkIndex: Int, hunkProof: String) async throws -> CodeGitStatus {
        try await transport.discardCodeGitHunk(projectId: projectId, threadId: threadId, path: path, hunkIndex: hunkIndex, hunkProof: hunkProof)
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String) async throws -> CodeGitCommitResponse {
        try await transport.commitCodeGit(projectId: projectId, threadId: threadId, message: message)
    }

    public func answerCodeQuestion(questionId: String, action: String = "accept", answers: [String: [String]], attachments: [CodeQuestionAttachment]? = nil) async throws -> CodeUserQuestion {
        try await transport.answerCodeQuestion(questionId: questionId, action: action, answers: answers, attachments: attachments)
    }

    public func forkCodeThread(threadId: String, messageId: String? = nil, title: String? = nil) async throws -> CodeForkThreadResponse {
        try await transport.forkCodeThread(threadId: threadId, messageId: messageId, title: title)
    }

    public func createCodeTerminalSession(projectId: String, threadId: String?, cols: Int = 100, rows: Int = 28) async throws -> CodeTerminalSession {
        try await transport.createCodeTerminalSession(projectId: projectId, threadId: threadId, cols: cols, rows: rows)
    }

    public nonisolated func streamCodeTerminalSession(sessionId: String) -> AsyncStream<CodeTerminalStreamEvent> {
        transport.streamCodeTerminalSession(sessionId: sessionId)
    }

    public func sendCodeTerminalInput(sessionId: String, data: String) async throws {
        try await transport.sendCodeTerminalInput(sessionId: sessionId, data: data)
    }

    public func resizeCodeTerminalSession(sessionId: String, cols: Int, rows: Int) async throws {
        try await transport.resizeCodeTerminalSession(sessionId: sessionId, cols: cols, rows: rows)
    }

    public func closeCodeTerminalSession(sessionId: String) async throws {
        try await transport.closeCodeTerminalSession(sessionId: sessionId)
    }

    public func fetchRawData(path: String) async throws -> Data {
        try await transport.fetchRawData(path: path)
    }

    public func execCodeCommand(projectId: String, threadId: String?, command: String) async throws -> CodeExecResponse {
        try await transport.execCodeCommand(projectId: projectId, threadId: threadId, command: command)
    }

    public func decideCodeApproval(id: String, decision: String) async throws -> CodeApproval {
        try await transport.decideCodeApproval(id: id, decision: decision)
    }

    public nonisolated func streamCodeThread(threadId: String) -> AsyncStream<CodeStreamEvent> {
        transport.streamCodeThread(threadId: threadId)
    }

    public func cancelCodeThread(threadId: String) async throws {
        try await transport.cancelCodeThread(threadId: threadId)
    }

    // MARK: - Production coding agent parity

    public func compactCodeThread(threadId: String) async throws -> CodeCompactThreadResponse {
        try await transport.compactCodeThread(threadId: threadId)
    }

    public func exportCodeThread(threadId: String) async throws -> CodeThreadExportResponse {
        try await transport.exportCodeThread(threadId: threadId)
    }

    public func forkCodeThread(
        threadId: String,
        upToMessageId: String?,
        createWorktree: Bool = false,
        branch: String? = nil,
        baseBranch: String? = nil
    ) async throws -> CodeForkThreadResponse {
        try await transport.forkCodeThread(
            threadId: threadId,
            upToMessageId: upToMessageId,
            createWorktree: createWorktree,
            branch: branch,
            baseBranch: baseBranch
        )
    }

    public func updateCodeThreadPinned(threadId: String, pinned: Bool) async throws -> CodeThread {
        let thread = try await transport.updateCodeThreadPinned(threadId: threadId, pinned: pinned)
        try? store.indexCodeThreads([thread])
        return thread
    }

    public func decideCodeApproval(
        id: String,
        decision: String,
        reason: String?,
        prefix: String? = nil,
        scope: String? = nil,
        targetAccessMode: CodeAccessMode? = nil,
        clearContext: Bool? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeApproval {
        try await codeTransport(for: target).decideCodeApproval(
            id: id,
            decision: decision,
            reason: reason,
            prefix: prefix,
            scope: scope,
            targetAccessMode: targetAccessMode,
            clearContext: clearContext
        )
    }

    public func fetchCodeApprovalRules() async throws -> [CodeApprovalRule] {
        try await transport.fetchCodeApprovalRules()
    }

    public func createCodeApprovalRule(projectId: String?, actionKind: String?, prefix: String) async throws -> CodeApprovalRule {
        try await transport.createCodeApprovalRule(projectId: projectId, actionKind: actionKind, prefix: prefix)
    }

    public func deleteCodeApprovalRule(id: String) async throws {
        try await transport.deleteCodeApprovalRule(id: id)
    }

    public func gitPush(
        projectId: String,
        threadId: String?,
        remote: String? = nil,
        branch: String? = nil,
        setUpstream: Bool = false,
        forceWithLease: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.gitPush(
            projectId: projectId,
            threadId: threadId,
            remote: remote,
            branch: branch,
            setUpstream: setUpstream,
            forceWithLease: forceWithLease
        )
    }

    public func gitPull(projectId: String, threadId: String?, rebase: Bool = false) async throws -> CodeGitOpResponse {
        try await transport.gitPull(projectId: projectId, threadId: threadId, rebase: rebase)
    }

    public func gitFetch(projectId: String, threadId: String?) async throws -> CodeGitOpResponse {
        try await transport.gitFetch(projectId: projectId, threadId: threadId)
    }

    public func gitStash(
        projectId: String,
        threadId: String?,
        action: String,
        message: String? = nil,
        includeUntracked: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.gitStash(
            projectId: projectId,
            threadId: threadId,
            action: action,
            message: message,
            includeUntracked: includeUntracked
        )
    }

    public func fetchCodeGitBranchDiff(projectId: String, threadId: String?, base: String? = nil) async throws -> CodeGitBranchDiff {
        try await transport.fetchCodeGitBranchDiff(projectId: projectId, threadId: threadId, base: base)
    }

    public func generateCodeCommitMessage(projectId: String, threadId: String?, stagedOnly: Bool = true) async throws -> String {
        try await transport.generateCodeCommitMessage(projectId: projectId, threadId: threadId, stagedOnly: stagedOnly)
    }

    public func commitCodeGit(projectId: String, threadId: String?, message: String, amend: Bool) async throws -> CodeGitCommitResponse {
        try await transport.commitCodeGit(projectId: projectId, threadId: threadId, message: message, amend: amend)
    }

    public func fetchCodeGitPR(projectId: String, threadId: String?) async throws -> CodeGitPRStatusResponse {
        try await transport.fetchCodeGitPR(projectId: projectId, threadId: threadId)
    }

    public func createCodeGitPR(
        projectId: String,
        threadId: String?,
        title: String,
        body: String,
        base: String? = nil,
        draft: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.createCodeGitPR(projectId: projectId, threadId: threadId, title: title, body: body, base: base, draft: draft)
    }

    public func mergeCodeGitPR(
        projectId: String,
        threadId: String?,
        number: Int? = nil,
        method: String = "squash",
        deleteBranch: Bool = true
    ) async throws -> CodeGitOpResponse {
        try await transport.mergeCodeGitPR(
            projectId: projectId,
            threadId: threadId,
            number: number,
            method: method,
            deleteBranch: deleteBranch
        )
    }

    public func createCodeWorktree(
        projectId: String,
        branch: String,
        baseBranch: String?,
        threadId: String?,
        copyEnv: Bool = true,
        runSetup: Bool = true
    ) async throws -> CodeWorktreeResponse {
        try await transport.createCodeWorktree(
            projectId: projectId,
            branch: branch,
            baseBranch: baseBranch,
            threadId: threadId,
            copyEnv: copyEnv,
            runSetup: runSetup
        )
    }

    public func removeCodeWorktree(
        projectId: String,
        worktreePath: String,
        branch: String? = nil,
        deleteBranch: Bool = false,
        force: Bool = false
    ) async throws -> CodeGitOpResponse {
        try await transport.removeCodeWorktree(
            projectId: projectId,
            worktreePath: worktreePath,
            branch: branch,
            deleteBranch: deleteBranch,
            force: force
        )
    }

    public func applyCodeWorktree(
        projectId: String,
        threadId: String?,
        worktreePath: String,
        targetBranch: String? = nil,
        mode: String = "merge"
    ) async throws -> CodeGitOpResponse {
        try await transport.applyCodeWorktree(
            projectId: projectId,
            threadId: threadId,
            worktreePath: worktreePath,
            targetBranch: targetBranch,
            mode: mode
        )
    }

    public func fetchCodeWorkspaceTree(projectId: String, threadId: String?, path: String? = nil) async throws -> CodeWorkspaceTreeResponse {
        try await transport.fetchCodeWorkspaceTree(projectId: projectId, threadId: threadId, path: path)
    }

    public func fetchCodeSkills(projectId: String? = nil) async throws -> [CodeSkillItem] {
        try await transport.fetchCodeSkills(projectId: projectId)
    }

    public func fetchCodeSkills(projectId: String? = nil, scope: String? = nil, includeBody: Bool = false) async throws -> [CodeSkillItem] {
        try await transport.fetchCodeSkills(projectId: projectId, scope: scope, includeBody: includeBody)
    }

    public func fetchCodeSkill(slug: String, allowReadOnly: Bool = false, projectId: String? = nil) async throws -> CodeSkillDetail {
        try await transport.fetchCodeSkill(slug: slug, allowReadOnly: allowReadOnly, projectId: projectId)
    }

    public func saveCodeSkill(slug: String, description: String, body: String, content: String? = nil, shared: Bool? = nil, autoInvoke: Bool? = nil) async throws -> CodeSkillDetail {
        try await transport.saveCodeSkill(slug: slug, description: description, body: body, content: content, shared: shared, autoInvoke: autoInvoke)
    }

    public func setCodeSkillShared(slug: String, shared: Bool) async throws -> CodeSkillDetail {
        try await transport.setCodeSkillShared(slug: slug, shared: shared)
    }

    public func setCodeSkillAutoInvoke(slug: String, autoInvoke: Bool) async throws -> CodeSkillDetail {
        try await transport.setCodeSkillAutoInvoke(slug: slug, autoInvoke: autoInvoke)
    }

    public func deleteCodeSkill(slug: String) async throws {
        try await transport.deleteCodeSkill(slug: slug)
    }

    public func syncCodeAccountSkills(_ skills: [CodeSkillSyncEntry]) async throws -> [CodeSkillItem] {
        try await transport.syncCodeAccountSkills(skills)
    }


    /// Backward-compatible overload for callers passing legacy `projectAgentsMd` before UI migration.
    public func saveCodeHarnessConfig(
        projectId: String? = nil,
        agentsMd: String? = nil,
        projectAgentsMd: String? = nil,
        mcpServers: [CodeMCPServerConfig]? = nil,
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeHarnessConfig(
            projectId: projectId,
            agentsMd: agentsMd,
            mcpServers: mcpServers,
            hooks: hooks,
            permissionRules: permissionRules,
            autoCompactEnabled: autoCompactEnabled,
            autoCompactTokens: autoCompactTokens,
            networkSandbox: networkSandbox
        )
    }

    /// Backward-compatible overload for callers using pre-slug skill save signature.
    public func saveCodeSkill(name: String, description: String, content: String, projectId: String?, target: CodeExecutionTarget = .local) async throws -> CodeSkillItem {
        try await codeTransport(for: target).saveCodeSkill(name: name, description: description, content: content, projectId: projectId)
    }

    /// Backward-compatible overload for callers using pre-slug skill delete signature.
    public func deleteCodeSkill(name: String, projectId: String?, target: CodeExecutionTarget = .local) async throws {
        try await codeTransport(for: target).deleteCodeSkill(name: name, projectId: projectId)
    }

    public func fetchCodeHarnessConfig(projectId: String? = nil) async throws -> CodeHarnessConfig {
        try await transport.fetchCodeHarnessConfig(projectId: projectId)
    }

    public func saveCodeHarnessConfig(
        projectId: String? = nil,
        agentsMd: String? = nil,
        mcpServers: [CodeMCPServerConfig]? = nil,
        hooks: [CodeHarnessHook]? = nil,
        permissionRules: [CodeHarnessPermissionRule]? = nil,
        autoCompactEnabled: Bool? = nil,
        autoCompactTokens: Int? = nil,
        networkSandbox: String? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeHarnessConfig(
            projectId: projectId,
            agentsMd: agentsMd,
            mcpServers: mcpServers,
            hooks: hooks,
            permissionRules: permissionRules,
            autoCompactEnabled: autoCompactEnabled,
            autoCompactTokens: autoCompactTokens,
            networkSandbox: networkSandbox
        )
    }

    public func saveCodeProviderHarnesses(_ providerHarnesses: [String: String]) async throws -> CodeHarnessConfig {
        try await transport.saveCodeProviderHarnesses(providerHarnesses)
    }

    public func saveCodeOrchestratorConfig(
        orchestratorModel: String? = nil,
        workerDefaultModel: String? = nil,
        workerEffort: String? = nil,
        workerHarnesses: [String: String]? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeOrchestratorConfig(
            orchestratorModel: orchestratorModel,
            workerDefaultModel: workerDefaultModel,
            workerEffort: workerEffort,
            workerHarnesses: workerHarnesses
        )
    }

    public func saveCodeComposerDefaults(
        defaultModel: String? = nil,
        effortByModel: [String: String]? = nil
    ) async throws -> CodeHarnessConfig {
        try await transport.saveCodeComposerDefaults(
            defaultModel: defaultModel,
            effortByModel: effortByModel
        )
    }

    public func fetchCodeProjectScripts(projectId: String) async throws -> [CodeProjectScript] {
        try await transport.fetchCodeProjectScripts(projectId: projectId)
    }

    public func saveCodeProjectScripts(projectId: String, scripts: [CodeProjectScript]) async throws -> [CodeProjectScript] {
        try await transport.saveCodeProjectScripts(projectId: projectId, scripts: scripts)
    }

    public func runCodeProjectScript(projectId: String, scriptId: String, threadId: String?) async throws -> CodeExecResponse {
        try await transport.runCodeProjectScript(projectId: projectId, scriptId: scriptId, threadId: threadId)
    }

    public func fetchCodeProjectConfig(projectId: String, target: CodeExecutionTarget) async throws -> CodeProjectConfig {
        try await codeTransport(for: target).fetchCodeProjectConfig(projectId: projectId)
    }

    public func updateCodeProjectConfig(
        projectId: String,
        patch: CodeProjectConfigPatch,
        target: CodeExecutionTarget
    ) async throws -> CodeProjectConfigUpdateResponse {
        try await codeTransport(for: target).updateCodeProjectConfig(projectId: projectId, patch: patch)
    }

    public func cleanupCodeProjectWorktrees(projectId: String, target: CodeExecutionTarget) async throws -> CodeWorktreeCleanupResult {
        try await codeTransport(for: target).cleanupCodeProjectWorktrees(projectId: projectId)
    }

    public func fetchCodePreviewStatus(
        projectId: String?,
        threadId: String?,
        includeLogs: Bool = false,
        target: CodeExecutionTarget
    ) async throws -> CodePreviewStatusResponse {
        try await codeTransport(for: target).fetchCodePreviewStatus(projectId: projectId, threadId: threadId, includeLogs: includeLogs)
    }

    public func startCodePreview(_ request: CodePreviewStartRequest, target: CodeExecutionTarget) async throws -> CodePreviewStatusResponse {
        try await codeTransport(for: target).startCodePreview(request)
    }

    public func stopCodePreview(
        sessionId: String?,
        sleepOnly: Bool = false,
        stopAll: Bool = false,
        target: CodeExecutionTarget
    ) async throws -> CodePreviewStopResponse {
        try await codeTransport(for: target).stopCodePreview(sessionId: sessionId, sleepOnly: sleepOnly, stopAll: stopAll)
    }

    public func heartbeatCodePreview(
        sessionId: String?,
        focused: Bool = true,
        target: CodeExecutionTarget
    ) async throws -> CodePreviewSession {
        try await codeTransport(for: target).heartbeatCodePreview(sessionId: sessionId, focused: focused)
    }

    public func fetchCodePreviewLogs(sessionId: String?, target: CodeExecutionTarget) async throws -> CodePreviewLogsResponse {
        try await codeTransport(for: target).fetchCodePreviewLogs(sessionId: sessionId)
    }

    public func fetchCodeDaemonHealth() async throws -> CodeDaemonHealth {
        try await transport.fetchCodeDaemonHealth()
    }

    // MARK: - Parity v2

    public func fetchCodeGitPRDetails(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeGitPRDetails {
        try await codeTransport(for: target).fetchCodeGitPRDetails(projectId: projectId, threadId: threadId, number: number)
    }

    public func fetchCodeGitPRCILogs(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        check: String? = nil,
        tailLines: Int? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeGitCILogResponse {
        try await codeTransport(for: target).fetchCodeGitPRCILogs(
            projectId: projectId,
            threadId: threadId,
            number: number,
            check: check,
            tailLines: tailLines
        )
    }

    public func replyCodeGitPR(
        projectId: String,
        threadId: String? = nil,
        number: Int? = nil,
        reviewThreadId: String? = nil,
        body: String,
        resolve: Bool = false,
        target: CodeExecutionTarget
    ) async throws -> CodeGitOpResponse {
        try await codeTransport(for: target).replyCodeGitPR(
            projectId: projectId,
            threadId: threadId,
            number: number,
            reviewThreadId: reviewThreadId,
            body: body,
            resolve: resolve
        )
    }

    public func fetchCodeGitLog(
        projectId: String,
        threadId: String? = nil,
        limit: Int = 40,
        target: CodeExecutionTarget
    ) async throws -> [CodeGitCommitEntry] {
        try await codeTransport(for: target).fetchCodeGitLog(projectId: projectId, threadId: threadId, limit: limit)
    }

    public func fetchCodeGitCommitDiff(
        projectId: String,
        threadId: String? = nil,
        sha: String,
        target: CodeExecutionTarget
    ) async throws -> CodeGitCommitDiff {
        try await codeTransport(for: target).fetchCodeGitCommitDiff(projectId: projectId, threadId: threadId, sha: sha)
    }

    public func runCodeGitReview(
        projectId: String,
        threadId: String? = nil,
        scope: String = "working",
        baseBranch: String? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeReviewResponse {
        try await codeTransport(for: target).runCodeGitReview(projectId: projectId, threadId: threadId, scope: scope, baseBranch: baseBranch)
    }

    public func fetchCodeCLISessions(
        provider: String = "all",
        limit: Int = 40,
        target: CodeExecutionTarget
    ) async throws -> [CodeCLISessionSummary] {
        try await codeTransport(for: target).fetchCodeCLISessions(provider: provider, limit: limit)
    }

    public func importCodeCLISession(
        provider: String,
        sessionId: String,
        cwd: String,
        sourcePath: String? = nil,
        target: CodeExecutionTarget
    ) async throws -> CodeCLISessionImportResponse {
        try await codeTransport(for: target).importCodeCLISession(provider: provider, sessionId: sessionId, cwd: cwd, sourcePath: sourcePath)
    }

    public func fetchCodeCLIHandoff(threadId: String, target: CodeExecutionTarget) async throws -> CodeCLISessionHandoff {
        try await codeTransport(for: target).fetchCodeCLIHandoff(threadId: threadId)
    }

    // MARK: - Wave 1A/1B T3 Code parity

    /// Probes the Local Mac workspace with a short timeout (default 8s) so sleeping Macs never stall iOS for 60s.
    public func fetchLocalCodeState(timeoutInterval: TimeInterval = 8) async throws -> MorphCodeStateSnapshot {
        let state = try await codeTransport(for: .local).fetchCodeState(timeoutInterval: timeoutInterval)
        store.cacheMacCodeStateAsync(state)
        return state
    }

    /// Conditional Local Mac workspace fetch returning `.notModified` on HTTP 304.
    public func fetchLocalCodeStateIfModified(
        timeoutInterval: TimeInterval = 8,
        force: Bool = false
    ) async throws -> ConditionalFetchResult<MorphCodeStateSnapshot> {
        let result = try await codeTransport(for: .local).fetchCodeStateIfModified(
            timeoutInterval: timeoutInterval,
            force: force
        )
        if case .modified(let state) = result {
            store.cacheMacCodeStateAsync(state)
        }
        return result
    }

    public func settleCodeThread(
        threadId: String,
        settled: Bool,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).settleCodeThread(threadId: threadId, settled: settled)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func snoozeCodeThread(
        threadId: String,
        until: String?,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).snoozeCodeThread(threadId: threadId, until: until)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func snoozeCodeThreadUntilSchedule(
        threadId: String,
        scheduleId: String,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).snoozeCodeThreadUntilSchedule(threadId: threadId, scheduleId: scheduleId)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func smartSnoozeCodeThread(
        threadId: String,
        input: CodeThreadSnoozeInput,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThreadSnoozeResponse {
        let res = try await codeTransport(for: target).smartSnoozeCodeThread(threadId: threadId, input: input)
        store.indexCodeThreadsAsync([res.thread])
        return res
    }

    public func requestCodeThreadReview(
        threadId: String,
        reason: String?,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).requestCodeThreadReview(threadId: threadId, reason: reason)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func dismissCodeThreadReview(
        threadId: String,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).dismissCodeThreadReview(threadId: threadId)
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func regenerateCodeThreadTitle(
        threadId: String,
        titleStyle: CodeTitleStyle? = nil,
        titleFormat: String? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let thread = try await codeTransport(for: target).regenerateCodeThreadTitle(
            threadId: threadId,
            titleStyle: titleStyle,
            titleFormat: titleFormat
        )
        store.indexCodeThreadsAsync([thread])
        return thread
    }

    public func delegateCodeTask(
        parentThreadId: String,
        prompt: String,
        worktree: Bool = false,
        model: String? = nil,
        effort: String? = nil,
        accessMode: String? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        let child = try await codeTransport(for: target).delegateCodeTask(
            parentThreadId: parentThreadId,
            prompt: prompt,
            worktree: worktree,
            model: model,
            effort: effort,
            accessMode: accessMode
        )
        store.indexCodeThreadsAsync([child])
        return child
    }

    public func fetchCodeChildThreads(
        parentThreadId: String,
        target: CodeExecutionTarget = .cloud
    ) async throws -> [CodeThread] {
        try await codeTransport(for: target).fetchCodeChildThreads(parentThreadId: parentThreadId)
    }

    public func fetchCodeSwarm(
        threadId: String,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeSwarmState? {
        try await codeTransport(for: target).fetchCodeSwarm(threadId: threadId)
    }

    public func killCodeSwarmWorker(
        threadId: String,
        name: String,
        removeWorktree: Bool = false,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeSwarmWorker {
        try await codeTransport(for: target).killCodeSwarmWorker(
            threadId: threadId,
            name: name,
            removeWorktree: removeWorktree
        )
    }

    public func mergeBackCodeThread(
        sourceThreadId: String,
        targetThreadId: String,
        target: CodeExecutionTarget = .cloud
    ) async throws {
        try await codeTransport(for: target).mergeBackCodeThread(
            sourceThreadId: sourceThreadId,
            targetThreadId: targetThreadId
        )
    }

    public func watchCodePR(
        threadId: String,
        url: String? = nil,
        repo: String? = nil,
        number: Int? = nil,
        until: String,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        try await codeTransport(for: target).watchCodePR(
            threadId: threadId,
            url: url,
            repo: repo,
            number: number,
            until: until
        )
    }

    public func unwatchCodePR(
        threadId: String,
        url: String? = nil,
        number: Int? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeThread {
        try await codeTransport(for: target).unwatchCodePR(
            threadId: threadId,
            url: url,
            number: number
        )
    }

    public func fetchCodePRGuide(
        threadId: String,
        generate: Bool = false,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodePRGuide {
        try await codeTransport(for: target).fetchCodePRGuide(threadId: threadId, generate: generate)
    }

    public nonisolated func streamCodeEvents() -> AsyncThrowingStream<String, Error> {
        transport.streamCodeEvents()
    }

    public func streamCodeEvents(target: CodeExecutionTarget) -> AsyncThrowingStream<String, Error> {
        do {
            return try codeTransport(for: target).streamCodeEvents()
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
    }

    public func createOneShotCodeSchedule(
        title: String,
        prompt: String,
        projectId: String,
        threadId: String? = nil,
        runAt: String? = nil,
        afterSeconds: Int? = nil,
        timezone: String? = nil,
        model: String? = nil,
        reasoningEffort: CodeReasoningEffort? = nil,
        accessMode: CodeAccessMode? = nil,
        target: CodeExecutionTarget = .cloud
    ) async throws -> CodeSchedule {
        try await codeTransport(for: target).createOneShotCodeSchedule(
            title: title,
            prompt: prompt,
            projectId: projectId,
            threadId: threadId,
            runAt: runAt,
            afterSeconds: afterSeconds,
            timezone: timezone,
            model: model,
            reasoningEffort: reasoningEffort,
            accessMode: accessMode
        )
    }

    /// Morph Code threads and messages on this device that match the query, from the local FTS5 index.
    public nonisolated func searchCode(query: String, limit: Int = 30) throws -> [CodeSearchHit] {
        try store.searchCode(query: query, limit: limit)
    }

    public func setCodeThreadMemoryMode(threadId: String, mode: CodeMemoryMode, target: CodeExecutionTarget) async throws -> CodeThread {
        try await codeTransport(for: target).setCodeThreadMemoryMode(threadId: threadId, mode: mode)
    }

}
