import Foundation

/// Which Morph Code endpoint a pending outbox item goes to.
public enum CodePendingOutboxKind: String, Codable, Equatable, Sendable {
    case send
    case steer
    case queue
}

public enum CodePendingOutboxStatus: String, Codable, Equatable, Sendable {
    case queued
    case sending
    case failed
}

/// A Morph Code message the member sent that the server has not acknowledged yet. `clientMessageId` is the
/// idempotency key every attempt reuses, so a retry after a crash or a lost response never starts a second turn.
public struct CodePendingOutboxItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var threadId: String
    public var clientMessageId: String
    public var prompt: String
    public var model: String?
    public var reasoningEffort: String?
    public var accessMode: String?
    public var serviceTier: String?
    public var executionTarget: CodeExecutionTarget?
    public var images: [CodeImageAttachment]
    public var references: [CodeContextReference]
    public var quotes: [CodeQuote]
    public var inputSource: VoiceInputSource?
    public var kind: CodePendingOutboxKind
    public var status: CodePendingOutboxStatus
    public var attemptCount: Int
    public var lastError: String?
    public var nextRetryAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString.lowercased(),
        threadId: String,
        clientMessageId: String = UUID().uuidString.lowercased(),
        prompt: String,
        model: String? = nil,
        reasoningEffort: String? = nil,
        accessMode: String? = nil,
        serviceTier: String? = nil,
        executionTarget: CodeExecutionTarget? = nil,
        images: [CodeImageAttachment] = [],
        references: [CodeContextReference] = [],
        quotes: [CodeQuote] = [],
        inputSource: VoiceInputSource? = nil,
        kind: CodePendingOutboxKind = .send,
        status: CodePendingOutboxStatus = .queued,
        attemptCount: Int = 0,
        lastError: String? = nil,
        nextRetryAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.threadId = threadId
        self.clientMessageId = clientMessageId
        self.prompt = prompt
        self.model = model
        self.reasoningEffort = reasoningEffort
        self.accessMode = accessMode
        self.serviceTier = serviceTier
        self.executionTarget = executionTarget
        self.images = images
        self.references = references
        self.quotes = quotes
        self.inputSource = inputSource
        self.kind = kind
        self.status = status
        self.attemptCount = attemptCount
        self.lastError = lastError
        self.nextRetryAt = nextRetryAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, threadId, clientMessageId, prompt, model, reasoningEffort, accessMode, serviceTier, executionTarget
        case images, references, quotes, inputSource, kind, status, attemptCount, lastError, nextRetryAt
        case createdAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        threadId = try c.decode(String.self, forKey: .threadId)
        clientMessageId = try c.decode(String.self, forKey: .clientMessageId)
        prompt = try c.decode(String.self, forKey: .prompt)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        accessMode = try c.decodeIfPresent(String.self, forKey: .accessMode)
        serviceTier = try c.decodeIfPresent(String.self, forKey: .serviceTier)
        executionTarget = try c.decodeIfPresent(CodeExecutionTarget.self, forKey: .executionTarget)
        images = try c.decodeIfPresent([CodeImageAttachment].self, forKey: .images) ?? []
        references = try c.decodeIfPresent([CodeContextReference].self, forKey: .references) ?? []
        quotes = try c.decodeIfPresent([CodeQuote].self, forKey: .quotes) ?? []
        inputSource = try c.decodeIfPresent(VoiceInputSource.self, forKey: .inputSource)
        kind = try c.decodeIfPresent(CodePendingOutboxKind.self, forKey: .kind) ?? .send
        status = try c.decodeIfPresent(CodePendingOutboxStatus.self, forKey: .status) ?? .queued
        attemptCount = try c.decodeIfPresent(Int.self, forKey: .attemptCount) ?? 0
        lastError = try c.decodeIfPresent(String.self, forKey: .lastError)
        nextRetryAt = try c.decodeIfPresent(Date.self, forKey: .nextRetryAt)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? createdAt
    }
}

/// Retry and ordering rules for the Morph Code outbox.
public enum CodeOutboxPolicy {
    public static let maxAutomaticAttempts = 6

    /// Backoff before automatic attempt `attempt` (1-based): 2s, 4s, 8s, 16s, 30s, then 60s.
    public static func retryDelay(forAttempt attempt: Int) -> TimeInterval {
        switch attempt {
        case ...0: return 0
        case 1: return 2
        case 2: return 4
        case 3: return 8
        case 4: return 16
        case 5: return 30
        default: return 60
        }
    }

    /// Relay answers meaning the member's Mac is briefly unreachable; the same request can succeed later.
    private static let retryableRelayCodes: Set<String> = [
        "mac_offline", "mac_timeout", "mac_disconnected", "mac_unreachable", "bridge_unreachable",
    ]

    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
        .notConnectedToInternet, .dataNotAllowed, .internationalRoamingOff,
    ]

    /// Whether `error` is a transport failure the same request can succeed after. Requests the server
    /// rejected (4xx other than 408/429) and cancellations are not retried.
    public static func isRetryableTransportError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let syncError = error as? SyncError {
            guard case let .httpStatus(code, detail) = syncError else { return false }
            if let detail, retryableRelayCodes.contains(detail) { return true }
            return [408, 429, 502, 503, 504].contains(code)
        }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return false }
            return retryableURLErrorCodes.contains(urlError.code)
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let code = URLError.Code(rawValue: nsError.code)
            if code == .cancelled { return false }
            return retryableURLErrorCodes.contains(code)
        }
        return false
    }

    /// After a relaunch, items left `.sending` had no answer; they go back to `.queued` with the same
    /// `clientMessageId` and `attemptCount`, so the retry is idempotent on the server.
    public static func recoverInFlightItems(_ items: [CodePendingOutboxItem], now: Date = Date()) -> [CodePendingOutboxItem] {
        items.map { item in
            guard item.status == .sending else { return item }
            var recovered = item
            recovered.status = .queued
            recovered.nextRetryAt = nil
            recovered.updatedAt = now
            return recovered
        }
    }

    /// The items to send now: only the oldest item of each thread, so a newer message never overtakes an
    /// older one on the same thread, and only when it is queued, due, and its thread has nothing in flight.
    public static func readyItems(
        from items: [CodePendingOutboxItem],
        now: Date,
        inFlightThreadIDs: Set<String>
    ) -> [CodePendingOutboxItem] {
        let sorted = items.sorted { lhs, rhs in
            lhs.createdAt != rhs.createdAt ? lhs.createdAt < rhs.createdAt : lhs.id < rhs.id
        }
        var seenThreads: Set<String> = []
        var ready: [CodePendingOutboxItem] = []
        for item in sorted {
            guard seenThreads.insert(item.threadId).inserted else { continue }
            guard !inFlightThreadIDs.contains(item.threadId), item.status == .queued else { continue }
            if let nextRetryAt = item.nextRetryAt, nextRetryAt > now { continue }
            ready.append(item)
        }
        return ready
    }

    /// Records a failed attempt: a retryable failure under the attempt limit is scheduled with backoff,
    /// anything else becomes `.failed` and waits for the member.
    public static func recordingFailure(
        for item: CodePendingOutboxItem,
        errorMessage: String,
        retryable: Bool,
        now: Date
    ) -> CodePendingOutboxItem {
        var updated = item
        let nextAttempt = item.attemptCount + 1
        updated.attemptCount = nextAttempt
        updated.lastError = errorMessage
        updated.updatedAt = now
        if retryable && nextAttempt < maxAutomaticAttempts {
            updated.status = .queued
            updated.nextRetryAt = now.addingTimeInterval(retryDelay(forAttempt: nextAttempt))
        } else {
            updated.status = .failed
            updated.nextRetryAt = nil
        }
        return updated
    }
}
