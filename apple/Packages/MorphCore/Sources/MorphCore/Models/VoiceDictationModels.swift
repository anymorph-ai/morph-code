import Foundation

// MARK: - Realtime Voice Transcription (Azure OpenAI gpt-live-transcribe)

public struct VoiceTranscriptionSessionRequest: Codable, Sendable, Equatable {
    public let languages: [String]
    public let keywords: [String]
    public let prompt: String?

    public init(
        languages: [String] = ["ko", "en"],
        keywords: [String] = [],
        prompt: String? = nil
    ) {
        self.languages = languages
        self.keywords = keywords
        self.prompt = prompt
    }
}

public struct VoiceTranscriptionSession: Codable, Sendable, Equatable {
    public let wsUrl: String
    public let clientSecret: String
    public let expiresAt: TimeInterval
    public let model: String
    public let sampleRate: Int
    public let provider: String

    public init(
        wsUrl: String,
        clientSecret: String,
        expiresAt: TimeInterval,
        model: String,
        sampleRate: Int,
        provider: String
    ) {
        self.wsUrl = wsUrl
        self.clientSecret = clientSecret
        self.expiresAt = expiresAt
        self.model = model
        self.sampleRate = sampleRate
        self.provider = provider
    }
}

/// Server event subset emitted by Azure/OpenAI Realtime transcription sessions (`gpt-live-transcribe`).
public enum RealtimeTranscriptionEvent: Sendable, Equatable {
    case sessionCreated
    case sessionUpdated
    case bufferCommitted(itemId: String)
    case delta(itemId: String, delta: String)
    case completed(itemId: String, transcript: String)
    case failed(itemId: String?, message: String)
    case error(message: String)
    case ignored(type: String)

    public static func parse(data: Data) -> RealtimeTranscriptionEvent {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            return .ignored(type: "invalid_json")
        }
        switch type {
        case "session.created":
            return .sessionCreated
        case "session.updated":
            return .sessionUpdated
        case "input_audio_buffer.committed":
            if let itemId = object["item_id"] as? String, !itemId.isEmpty {
                return .bufferCommitted(itemId: itemId)
            }
            return .ignored(type: type)
        case "conversation.item.input_audio_transcription.delta":
            let itemId = (object["item_id"] as? String) ?? ""
            let delta = (object["delta"] as? String) ?? ""
            return .delta(itemId: itemId, delta: delta)
        case "conversation.item.input_audio_transcription.completed":
            let itemId = (object["item_id"] as? String) ?? ""
            let transcript = (object["transcript"] as? String) ?? ""
            return .completed(itemId: itemId, transcript: transcript)
        case "conversation.item.input_audio_transcription.failed":
            let itemId = object["item_id"] as? String
            let message = Self.extractErrorMessage(from: object) ?? L("Voice transcription failed.")
            return .failed(itemId: itemId, message: message)
        case "error":
            let message = Self.extractErrorMessage(from: object) ?? L("A live voice recognition error occurred.")
            return .error(message: message)
        default:
            return .ignored(type: type)
        }
    }

    private static func extractErrorMessage(from object: [String: Any]) -> String? {
        if let err = object["error"] as? [String: Any],
           let msg = err["message"] as? String,
           !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return msg
        }
        if let msg = object["message"] as? String,
           !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return msg
        }
        return nil
    }
}

/// Ordered, item-keyed transcript assembler for `gpt-live-transcribe` streaming deltas and final commits.
public struct RealtimeTranscriptAccumulator: Sendable, Equatable {
    public let baseText: String
    private var itemOrder: [String] = []
    private var liveDeltas: [String: String] = [:]
    private var completedTexts: [String: String] = [:]
    private var anonymousDelta: String = ""

    public init(baseText: String = "") {
        self.baseText = baseText
    }

    /// Number of items that received audio commits or deltas and are still awaiting final completion.
    public var pendingItemCount: Int {
        itemOrder.filter { completedTexts[$0] == nil }.count
    }

    /// The live or finalized transcript for the current dictation recording alone.
    public var transcript: String {
        var parts: [String] = []
        for id in itemOrder {
            let segment = completedTexts[id] ?? liveDeltas[id] ?? ""
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                parts.append(trimmed)
            }
        }
        let anon = anonymousDelta.trimmingCharacters(in: .whitespacesAndNewlines)
        if !anon.isEmpty {
            parts.append(anon)
        }
        return parts.joined(separator: " ")
    }

    /// Composes `baseText` + clean separator + `transcript` for the composer field.
    public var composedText: String {
        let spoken = transcript
        guard !spoken.isEmpty else { return baseText }
        guard !baseText.isEmpty else { return spoken }
        let needsSpace = baseText.last?.isWhitespace == false
        return baseText + (needsSpace ? " " : "") + spoken
    }

    @discardableResult
    public mutating func apply(_ event: RealtimeTranscriptionEvent) -> String? {
        switch event {
        case .bufferCommitted(let itemId):
            register(itemId)
            return nil
        case .delta(let itemId, let delta):
            guard !delta.isEmpty else { return nil }
            if itemId.isEmpty {
                anonymousDelta += delta
            } else {
                register(itemId)
                // Only accumulate deltas while the item has not finalized yet.
                if completedTexts[itemId] == nil {
                    liveDeltas[itemId, default: ""] += delta
                }
            }
            return nil
        case .completed(let itemId, let text):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if itemId.isEmpty {
                if !cleaned.isEmpty {
                    anonymousDelta = cleaned
                }
            } else {
                register(itemId)
                completedTexts[itemId] = cleaned
                liveDeltas.removeValue(forKey: itemId)
            }
            return nil
        case .failed(_, let message), .error(let message):
            return message
        case .sessionCreated, .sessionUpdated, .ignored:
            return nil
        }
    }

    private mutating func register(_ itemId: String) {
        guard !itemId.isEmpty, !itemOrder.contains(itemId) else { return }
        itemOrder.append(itemId)
    }
}

/// Computes normalized microphone RMS levels and maintains a rolling waveform window for the recording bar.
public struct VoiceLevelMeter: Sendable, Equatable {
    public let capacity: Int
    private var samples: [Double]
    private var smoothed: Double = 0

    public init(capacity: Int = 36) {
        self.capacity = max(1, capacity)
        self.samples = Array(repeating: 0, count: max(1, capacity))
    }

    public var bars: [Double] { samples }

    /// Computes normalized speech energy in `0...1` from 16-bit signed little-endian PCM bytes.
    public static func normalizedLevel(pcm16Data: Data) -> Double {
        let sampleCount = pcm16Data.count / 2
        guard sampleCount > 0 else { return 0 }
        var sumSquares: Double = 0
        pcm16Data.withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                let sample = Double(Int16(littleEndian: buffer[i])) / 32768.0
                sumSquares += sample * sample
            }
        }
        let rms = sqrt(sumSquares / Double(sampleCount))
        // Convert RMS to a responsive perceptual scale (~ -50dB floor to -8dB peak).
        guard rms > 0.003 else { return 0 }
        let db = 20.0 * log10(rms)
        let normalized = (db + 50.0) / 42.0
        return min(1.0, max(0.0, normalized))
    }

    /// Pushes one frame level (0...1) with fast attack and gentle release into the rolling bar window.
    public mutating func push(level rawLevel: Double) {
        let clamped = min(1.0, max(0.0, rawLevel))
        let alpha = clamped >= smoothed ? 0.58 : 0.26
        smoothed = smoothed + alpha * (clamped - smoothed)
        samples.removeFirst()
        samples.append(smoothed)
    }

    public mutating func reset() {
        smoothed = 0
        samples = Array(repeating: 0, count: capacity)
    }
}

/// Caches a reusable Azure OpenAI Realtime ephemeral transcription session (2-hour TTL) per server endpoint,
/// eliminating the ~1s HTTP round trip on consecutive dictation starts.
public struct VoiceTranscriptionSessionCache: Sendable, Equatable {
    public private(set) var session: VoiceTranscriptionSession?
    public private(set) var serverKey: String?

    public init() {}

    public func validSession(
        forServerKey key: String,
        now: TimeInterval = Date().timeIntervalSince1970,
        safetyMarginSeconds: TimeInterval = 300
    ) -> VoiceTranscriptionSession? {
        guard let session, serverKey == key else { return nil }
        guard session.expiresAt - now > safetyMarginSeconds else { return nil }
        return session
    }

    public mutating func store(_ session: VoiceTranscriptionSession, forServerKey key: String) {
        self.session = session
        self.serverKey = key
    }

    public mutating func invalidate() {
        self.session = nil
        self.serverKey = nil
    }
}

/// Bounded FIFO buffer for PCM16 chunks captured immediately on mic tap while the WebSocket finishes opening.
/// Also remembers a `commit` if the user confirms a very short utterance before the socket attaches.
public struct RealtimeAudioChunkQueue: Sendable, Equatable {
    public let maxBufferedBytes: Int
    private var chunks: [Data] = []
    public private(set) var bufferedBytes: Int = 0
    public private(set) var pendingCommitSilenceMs: Int?

    public init(maxBufferedBytes: Int = 720_000) {
        self.maxBufferedBytes = max(4800, maxBufferedBytes)
    }

    public var isEmpty: Bool { chunks.isEmpty && pendingCommitSilenceMs == nil }

    public mutating func enqueue(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        chunks.append(chunk)
        bufferedBytes += chunk.count
        while bufferedBytes > maxBufferedBytes, chunks.count > 1 {
            let dropped = chunks.removeFirst()
            bufferedBytes -= dropped.count
        }
    }

    public mutating func markCommit(trailingSilenceMs: Int) {
        pendingCommitSilenceMs = max(0, trailingSilenceMs)
    }

    public mutating func drain() -> (chunks: [Data], commitSilenceMs: Int?) {
        let outChunks = chunks
        let outCommit = pendingCommitSilenceMs
        chunks = []
        bufferedBytes = 0
        pendingCommitSilenceMs = nil
        return (outChunks, outCommit)
    }

    public mutating func reset() {
        chunks = []
        bufferedBytes = 0
        pendingCommitSilenceMs = nil
    }
}

/// Encodes a `session.update` payload for `gpt-live-transcribe` so a pre-warmed ephemeral secret still receives
/// dynamic project/branch keywords without an extra server round trip.
public enum RealtimeSessionUpdateEncoder {
    public static func encode(
        model: String,
        sampleRate: Int,
        languages: [String] = ["ko", "en"],
        keywords: [String] = [],
        prompt: String? = nil
    ) -> String? {
        var cleanedKeywords: [String] = []
        var seen = Set<String>()
        for raw in keywords {
            let trimmed = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            cleanedKeywords.append(trimmed)
            if cleanedKeywords.count >= 50 { break }
        }

        var transcription: [String: Any] = [
            "model": model,
            "languages": languages.isEmpty ? ["ko", "en"] : languages,
        ]
        if !cleanedKeywords.isEmpty {
            transcription["keywords"] = cleanedKeywords
        }
        if let prompt {
            let trimmed = String(prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                transcription["prompt"] = trimmed
            }
        }

        let payload: [String: Any] = [
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": [
                    "input": [
                        "format": [
                            "type": "audio/pcm",
                            "rate": sampleRate > 0 ? sampleRate : 24000,
                        ],
                        "transcription": transcription,
                        "turn_detection": NSNull(),
                    ]
                ],
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }
}
