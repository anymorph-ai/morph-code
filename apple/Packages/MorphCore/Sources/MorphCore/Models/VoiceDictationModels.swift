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

// MARK: - Voice Input Metadata & Prompt Hint

/// Marks how a prompt was authored so the backend can pass a concise ASR-correction hint to the agent
/// without cluttering the member's visible chat bubble.
public enum VoiceInputSource: String, Codable, Sendable, Equatable {
    case voice
}

public enum VoiceInputHint {
    /// Capability advertised by `morphcode` when it injects the voice-input hint server-side.
    public static let daemonCapability = "voice_input"

    /// Compact inline note appended only when sending to a daemon that predates `inputSource`.
    public static func inlined(into prompt: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return prompt }
        let note = L("[Voice input: transcribed from speech — infer phonetic typos and technical terms from context.]")
        if trimmed.contains(note) { return trimmed }
        return "\(trimmed)\n\n\(note)"
    }
}

/// Builds a concise `gpt-live-transcribe` session prompt that includes the text right before the cursor so
/// continuation spelling, Korean/English mixed phrasing, and identifiers stay accurate across bursts.
public enum VoiceDictationPromptBuilder {
    public static func build(
        basePrompt: String,
        precedingText: String,
        maxLength: Int = 500
    ) -> String {
        let base = basePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = precedingText
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !context.isEmpty else {
            return String(base.prefix(maxLength))
        }
        let tail = String(context.suffix(140)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tail.isEmpty else {
            return String(base.prefix(maxLength))
        }
        let combined = base.isEmpty
            ? "Recent context: \(tail)"
            : "\(base) Recent context: \(tail)"
        return String(combined.prefix(maxLength))
    }
}

// MARK: - Live-Editable Dictation Session (Cursor-Aware, Non-Clobbering)

/// UTF-16 range matching `NSRange` used by both AppKit (`NSTextView`) and UIKit (`UITextView`).
public struct VoiceTextRange: Sendable, Equatable {
    public var location: Int
    public var length: Int

    public var end: Int { location + length }

    public init(location: Int, length: Int = 0) {
        self.location = max(0, location)
        self.length = max(0, length)
    }

    public func clamped(utf16Length: Int) -> VoiceTextRange {
        let maxLen = max(0, utf16Length)
        let loc = min(max(0, location), maxLen)
        let len = min(max(0, length), maxLen - loc)
        return VoiceTextRange(location: loc, length: len)
    }
}

/// Surgical UTF-16 replacement produced when realtime dictation updates the composer, so text views can update
/// only the live voice span while preserving user edits elsewhere, undo history, and caret position.
public struct VoiceDictationTextPatch: Sendable, Equatable {
    public let fullText: String
    public let replacedRange: VoiceTextRange
    public let replacementText: String
    public let dictationEndUTF16: Int

    public init(
        fullText: String,
        replacedRange: VoiceTextRange,
        replacementText: String,
        dictationEndUTF16: Int
    ) {
        self.fullText = fullText
        self.replacedRange = replacedRange
        self.replacementText = replacementText
        self.dictationEndUTF16 = dictationEndUTF16
    }
}

/// Stateful editor session that streams live `gpt-live-transcribe` deltas into an active UTF-16 span while
/// letting the user freely edit before, after, or even inside transcribed text without ever reverting their edits.
public struct VoiceDictationEditorSession: Sendable, Equatable {
    /// Snapshot of composer text before this recording started (used for clean cancel when no manual edits occurred).
    public let initialText: String
    /// Full current composer text kept synchronized with both user edits and ASR patches.
    public private(set) var documentText: String
    /// Mutable UTF-16 range in `documentText` currently owned by unfinalized ASR speech.
    public private(set) var activeSpan: VoiceTextRange
    /// Optional non-empty selection from before recording started; replaced only once speech actually arrives.
    private var pendingReplacementRange: VoiceTextRange?
    /// Keeps original boundary spacing intact when speech replaces a user-highlighted selection (e.g. Korean noun + particle).
    private var preserveBoundarySpacingForActiveSpan: Bool = false
    /// Whether the user manually edited the composer while this dictation session was running.
    public private(set) var didManualEdit: Bool = false
    /// Whether any non-empty dictated speech was inserted in this session.
    public private(set) var didInsertSpeech: Bool = false

    private var itemOrder: [String] = []
    private var liveDeltas: [String: String] = [:]
    private var completedTexts: [String: String] = [:]
    private var lockedItems: Set<String> = []
    /// Raw ASR text already baked into `documentText` when the user manually edited inside/at the end of live speech.
    private var frozenRawPrefixes: [String: String] = [:]
    private var anonymousDelta: String = ""
    private var frozenAnonymousPrefix: String = ""

    public init(initialText: String = "", selection: VoiceTextRange? = nil) {
        self.initialText = initialText
        self.documentText = initialText
        let utf16Len = initialText.utf16.count
        if let rawSel = selection?.clamped(utf16Length: utf16Len) {
            if rawSel.length > 0 {
                self.pendingReplacementRange = rawSel
                self.activeSpan = VoiceTextRange(location: rawSel.location, length: 0)
            } else {
                self.pendingReplacementRange = nil
                self.activeSpan = VoiceTextRange(location: rawSel.location, length: 0)
            }
        } else {
            self.pendingReplacementRange = nil
            self.activeSpan = VoiceTextRange(location: utf16Len, length: 0)
        }
    }

    /// Number of items that received audio commits or deltas and are still awaiting final completion.
    public var pendingItemCount: Int {
        itemOrder.filter { completedTexts[$0] == nil }.count
    }

    /// Text immediately preceding the current dictation anchor (used to bias ASR continuation prompt).
    public var precedingContext: String {
        let prefix = Self.utf16Prefix(documentText, length: activeSpan.location)
        return String(prefix.suffix(160))
    }

    /// Live (unfrozen) transcript currently occupying `activeSpan`.
    public var activeTranscript: String {
        var parts: [String] = []
        for id in itemOrder {
            guard !lockedItems.contains(id) else { continue }
            let segment = activeSegmentText(for: id)
            if !segment.isEmpty {
                parts.append(segment)
            }
        }
        let anon = unfrozenSuffix(raw: anonymousDelta, frozen: frozenAnonymousPrefix)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !anon.isEmpty {
            parts.append(anon)
        }
        return parts.joined(separator: " ")
    }

    /// Reconciles a manual user edit in the composer while dictation is running so incoming ASR updates never
    /// overwrite or revert what the user typed, deleted, or corrected.
    public mutating func reconcileUserEdit(newText: String) {
        guard newText != documentText else { return }
        let oldView = documentText.utf16
        let newView = newText.utf16
        let oldCount = oldView.count
        let newCount = newView.count

        var prefixLen = 0
        var oldIdx = oldView.startIndex
        var newIdx = newView.startIndex
        let minLen = min(oldCount, newCount)
        while prefixLen < minLen && oldView[oldIdx] == newView[newIdx] {
            prefixLen += 1
            oldIdx = oldView.index(after: oldIdx)
            newIdx = newView.index(after: newIdx)
        }

        var suffixLen = 0
        let maxSuffix = min(oldCount - prefixLen, newCount - prefixLen)
        var oldEnd = oldView.endIndex
        var newEnd = newView.endIndex
        while suffixLen < maxSuffix {
            let oldPrev = oldView.index(before: oldEnd)
            let newPrev = newView.index(before: newEnd)
            if oldView[oldPrev] != newView[newPrev] { break }
            oldEnd = oldPrev
            newEnd = newPrev
            suffixLen += 1
        }

        let editStart = prefixLen
        let oldEditEnd = oldCount - suffixLen
        let newEditEnd = newCount - suffixLen
        let deltaLen = newCount - oldCount

        didManualEdit = true
        documentText = newText

        if let pending = pendingReplacementRange {
            if oldEditEnd <= pending.location {
                pendingReplacementRange = VoiceTextRange(location: pending.location + deltaLen, length: pending.length)
                    .clamped(utf16Length: newCount)
            } else if editStart < pending.end {
                // User manually edited their original selection; do not overwrite it when speech arrives.
                pendingReplacementRange = nil
            }
        }

        let spanStart = activeSpan.location
        let spanEnd = activeSpan.end

        if activeSpan.length == 0 {
            if oldEditEnd <= spanStart {
                // Typing before or right at the empty anchor advances the anchor so next speech follows the edit.
                activeSpan = VoiceTextRange(location: spanStart + deltaLen, length: 0)
                    .clamped(utf16Length: newCount)
            } else if editStart < spanStart && oldEditEnd > spanStart {
                // Deletion spanning across the anchor lands the anchor at the collapse point.
                activeSpan = VoiceTextRange(location: newEditEnd, length: 0)
                    .clamped(utf16Length: newCount)
            }
            // Edits strictly after the empty anchor leave the anchor where it is.
            return
        }

        if oldEditEnd <= spanStart {
            // User edited text strictly before the live voice span -> shift the span cleanly.
            activeSpan = VoiceTextRange(location: spanStart + deltaLen, length: activeSpan.length)
                .clamped(utf16Length: newCount)
        } else if editStart > spanEnd {
            // User edited text strictly after the live voice span -> leave active span untouched.
            activeSpan = activeSpan.clamped(utf16Length: newCount)
        } else if editStart == spanEnd && oldEditEnd == spanEnd {
            // User typed right at the end of live speech (e.g. newline or connecting phrase):
            // lock everything transcribed so far and continue subsequent speech right after the user's typing.
            freezeActiveItems()
            activeSpan = VoiceTextRange(location: newEditEnd, length: 0)
                .clamped(utf16Length: newCount)
        } else {
            // User edited inside (or overlapping) the live voice span:
            // freeze current ASR progress so the user's fix becomes truth and never gets reverted.
            freezeActiveItems()
            let nextAnchor = max(spanEnd + deltaLen, newEditEnd)
            activeSpan = VoiceTextRange(location: nextAnchor, length: 0)
                .clamped(utf16Length: newCount)
        }
    }

    /// Updates the live insertion anchor when the user taps/clicks to move the caret while idle of active speech
    /// (e.g. between bursts or before speaking).
    public mutating func relocateAnchorIfIdle(to selection: VoiceTextRange) {
        guard activeSpan.length == 0 else { return }
        let clamped = selection.clamped(utf16Length: documentText.utf16.count)
        if clamped.length > 0 {
            pendingReplacementRange = clamped
            activeSpan = VoiceTextRange(location: clamped.location, length: 0)
        } else {
            pendingReplacementRange = nil
            activeSpan = clamped
        }
    }

    /// Applies one realtime transcription event and returns either an error message or a surgical text patch.
    public mutating func apply(_ event: RealtimeTranscriptionEvent) -> (patch: VoiceDictationTextPatch?, error: String?) {
        switch event {
        case .bufferCommitted(let itemId):
            register(itemId)
            return (nil, nil)
        case .delta(let itemId, let delta):
            guard !delta.isEmpty else { return (nil, nil) }
            if itemId.isEmpty {
                anonymousDelta += delta
            } else {
                register(itemId)
                if completedTexts[itemId] == nil {
                    liveDeltas[itemId, default: ""] += delta
                }
            }
            return (renderActiveSpanPatch(), nil)
        case .completed(let itemId, let text):
            let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if itemId.isEmpty {
                if !cleaned.isEmpty {
                    anonymousDelta = cleaned
                }
                return (renderActiveSpanPatch(), nil)
            }
            register(itemId)
            completedTexts[itemId] = cleaned
            liveDeltas.removeValue(forKey: itemId)
            let patch = renderActiveSpanPatch()
            lockLeadingCompletedItems()
            return (patch, nil)
        case .failed(_, let message), .error(let message):
            return (nil, message)
        case .sessionCreated, .sessionUpdated, .ignored:
            return (nil, nil)
        }
    }

    /// Re-renders `activeSpan` when a live patch had to be deferred (for example while Korean/CJK IME had marked text).
    public mutating func flushActiveSpanPatchIfNeeded() -> VoiceDictationTextPatch? {
        renderActiveSpanPatch()
    }

    /// Computes the smart-cancel result: restores exact `initialText` if no manual edits occurred, or strips only
    /// the currently streaming unedited `activeSpan` if the user manually edited during recording.
    public mutating func cancelPatch() -> VoiceDictationTextPatch? {
        if !didManualEdit {
            guard documentText != initialText else { return nil }
            let oldRange = VoiceTextRange(location: 0, length: documentText.utf16.count)
            documentText = initialText
            activeSpan = VoiceTextRange(location: initialText.utf16.count, length: 0)
            return VoiceDictationTextPatch(
                fullText: initialText,
                replacedRange: oldRange,
                replacementText: initialText,
                dictationEndUTF16: initialText.utf16.count
            )
        }
        guard activeSpan.length > 0 else { return nil }
        let clamped = activeSpan.clamped(utf16Length: documentText.utf16.count)
        let prefix = Self.utf16Prefix(documentText, length: clamped.location)
        let suffix = Self.utf16Suffix(documentText, from: clamped.end)
        let updated = prefix + suffix
        documentText = updated
        activeSpan = VoiceTextRange(location: clamped.location, length: 0)
        return VoiceDictationTextPatch(
            fullText: updated,
            replacedRange: clamped,
            replacementText: "",
            dictationEndUTF16: clamped.location
        )
    }

    // MARK: - Internals

    private mutating func register(_ itemId: String) {
        guard !itemId.isEmpty, !itemOrder.contains(itemId) else { return }
        itemOrder.append(itemId)
    }

    private mutating func freezeActiveItems() {
        for id in itemOrder where !lockedItems.contains(id) {
            if let done = completedTexts[id] {
                frozenRawPrefixes[id] = done
                lockedItems.insert(id)
            } else {
                let raw = (liveDeltas[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !raw.isEmpty {
                    frozenRawPrefixes[id] = raw
                }
            }
        }
        let anon = anonymousDelta.trimmingCharacters(in: .whitespacesAndNewlines)
        if !anon.isEmpty {
            frozenAnonymousPrefix = anon
        }
        preserveBoundarySpacingForActiveSpan = false
    }

    /// Once the oldest unlocked item(s) have finalized, lock them out of `activeSpan` so later speech streams
    /// independently and editing earlier finalized sentences never conflicts with live speech.
    private mutating func lockLeadingCompletedItems() {
        guard activeSpan.length > 0 else {
            for id in itemOrder where !lockedItems.contains(id) {
                if completedTexts[id] != nil {
                    lockedItems.insert(id)
                } else {
                    break
                }
            }
            return
        }
        let unlocked = itemOrder.filter { !lockedItems.contains($0) }
        guard !unlocked.isEmpty else { return }
        let allCompleted = unlocked.allSatisfy { completedTexts[$0] != nil }
        let hasAnon = !unfrozenSuffix(raw: anonymousDelta, frozen: frozenAnonymousPrefix)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if allCompleted && !hasAnon {
            for id in unlocked {
                lockedItems.insert(id)
            }
            activeSpan = VoiceTextRange(location: activeSpan.end, length: 0)
            preserveBoundarySpacingForActiveSpan = false
        }
    }

    private func activeSegmentText(for id: String) -> String {
        let raw = completedTexts[id] ?? liveDeltas[id] ?? ""
        guard let frozen = frozenRawPrefixes[id], !frozen.isEmpty else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return unfrozenSuffix(raw: raw, frozen: frozen)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts only the newly spoken tail beyond `frozen` so manual user edits to earlier words are never overwritten.
    private func unfrozenSuffix(raw: String, frozen: String) -> String {
        let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedFrozen = frozen.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFrozen.isEmpty else { return trimmedRaw }
        guard !trimmedRaw.isEmpty else { return "" }
        if trimmedRaw.hasPrefix(trimmedFrozen) {
            return String(trimmedRaw.dropFirst(trimmedFrozen.count))
        }
        // When `.completed` adjusts punctuation/spacing inside already-frozen words (e.g. adding commas),
        // align word/character tokens ignoring punctuation so we only emit genuinely new trailing words.
        let normalizedFrozen = Self.normalizedForAlignment(trimmedFrozen)
        guard !normalizedFrozen.isEmpty else { return trimmedRaw }
        var matched = 0
        var idx = trimmedRaw.startIndex
        while idx < trimmedRaw.endIndex && matched < normalizedFrozen.count {
            let ch = trimmedRaw[idx]
            if let norm = Self.normalizedChar(ch) {
                if norm == normalizedFrozen[matched] {
                    matched += 1
                } else {
                    break
                }
            }
            idx = trimmedRaw.index(after: idx)
        }
        if matched == normalizedFrozen.count {
            // Skip trailing punctuation immediately attached to the frozen boundary (e.g. added comma/period).
            while idx < trimmedRaw.endIndex, Self.isBoundaryPunctuation(trimmedRaw[idx]) {
                idx = trimmedRaw.index(after: idx)
            }
            return String(trimmedRaw[idx...])
        }
        // If finalized text rewrote earlier words the user already manually edited and didn't grow past them,
        // preserve the user's manual edit rather than duplicating or reverting.
        return ""
    }

    private mutating func renderActiveSpanPatch() -> VoiceDictationTextPatch? {
        let spoken = activeTranscript
        if spoken.isEmpty && activeSpan.length == 0 {
            return nil
        }

        let targetRange: VoiceTextRange
        if !spoken.isEmpty, let pending = pendingReplacementRange {
            targetRange = pending.clamped(utf16Length: documentText.utf16.count)
            pendingReplacementRange = nil
            preserveBoundarySpacingForActiveSpan = true
        } else {
            targetRange = activeSpan.clamped(utf16Length: documentText.utf16.count)
        }

        let prefix = Self.utf16Prefix(documentText, length: targetRange.location)
        let suffix = Self.utf16Suffix(documentText, from: targetRange.end)
        let replacement = preserveBoundarySpacingForActiveSpan
            ? spoken
            : Self.formattedInsertion(spoken: spoken, before: prefix, after: suffix)

        let updated = prefix + replacement + suffix
        if updated == documentText && targetRange == activeSpan {
            return nil
        }

        documentText = updated
        let replacementUTF16Len = replacement.utf16.count
        activeSpan = VoiceTextRange(location: targetRange.location, length: replacementUTF16Len)
        if !spoken.isEmpty {
            didInsertSpeech = true
        }
        return VoiceDictationTextPatch(
            fullText: updated,
            replacedRange: targetRange,
            replacementText: replacement,
            dictationEndUTF16: targetRange.location + replacementUTF16Len
        )
    }

    /// Formats clean leading/trailing spacing around a dictated insertion without doubling spaces or detaching punctuation.
    public static func formattedInsertion(spoken: String, before: String, after: String) -> String {
        guard !spoken.isEmpty else { return "" }
        var result = spoken

        if let prev = before.last, let firstSpoken = spoken.first {
            let prevBlocksSpace = prev.isWhitespace || Self.openingPunctuation.contains(prev)
            let nextBlocksSpace = Self.closingPunctuation.contains(firstSpoken)
            if !prevBlocksSpace && !nextBlocksSpace {
                result = " " + result
            }
        }
        if let next = after.first, let lastSpoken = result.last {
            let nextBlocksSpace = next.isWhitespace || Self.closingPunctuation.contains(next)
            let prevBlocksSpace = lastSpoken.isWhitespace || Self.openingPunctuation.contains(lastSpoken)
            if !nextBlocksSpace && !prevBlocksSpace {
                result += " "
            }
        }
        return result
    }

    private static let openingPunctuation: Set<Character> = ["(", "[", "{", "\"", "'", "“", "‘", "/", "-", "—", "•", "·"]
    private static let closingPunctuation: Set<Character> = [".", ",", "?", "!", ":", ";", ")", "]", "}", "\"", "'", "”", "’"]

    private static func isBoundaryPunctuation(_ ch: Character) -> Bool {
        ch.isWhitespace || ch.isPunctuation
    }

    private static func normalizedChar(_ ch: Character) -> Character? {
        if ch.isWhitespace || ch.isPunctuation { return nil }
        return ch.lowercased().first
    }

    private static func normalizedForAlignment(_ text: String) -> [Character] {
        text.compactMap(normalizedChar)
    }

    private static func utf16Prefix(_ text: String, length: Int) -> String {
        let units = Array(text.utf16)
        let clamped = min(max(0, length), units.count)
        return String(decoding: units[..<clamped], as: UTF16.self)
    }

    private static func utf16Suffix(_ text: String, from offset: Int) -> String {
        let units = Array(text.utf16)
        let clamped = min(max(0, offset), units.count)
        return String(decoding: units[clamped...], as: UTF16.self)
    }
}
