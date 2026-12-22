import Foundation
import Observation
import MorphCore
#if canImport(AVFoundation)
import AVFoundation
#endif

// MARK: - Composer realtime voice dictation (Azure OpenAI gpt-live-transcribe)
//
// Starts microphone capture and the Codex-style live waveform immediately on tap while opening the Azure OpenAI
// Realtime WebSocket in parallel using a cached 2-hour ephemeral client secret. Audio captured during the
// ~350 ms socket handshake is buffered in memory and flushed in order the instant the socket connects, so
// dictation feels instantaneous with zero dropped opening syllables.

@MainActor
@Observable
final class MorphVoiceDictator {
    typealias Phase = MorphComposerDictation.Phase

    typealias SessionResolver = @Sendable (_ forceRefresh: Bool) async throws -> (session: VoiceTranscriptionSession, fromCache: Bool)

    /// Current dictation lifecycle phase.
    private(set) var phase: Phase = .idle
    /// Rolling normalized microphone levels (0...1) for the Codex-style waveform bar.
    private(set) var audioLevels: [Double] = Array(repeating: 0, count: MorphVoiceDictator.barCount)
    /// Whole seconds elapsed since recording started.
    private(set) var elapsedSeconds: Int = 0
    /// What the recognizer heard in the currently active (unfrozen) span so far.
    private(set) var liveTranscript = ""
    /// True while finalizing trailing audio with an automatic submit queued right after completion.
    private(set) var isSendingAfterFinalize = false
    /// True when recording has run several seconds with zero audible microphone energy (e.g. muted input).
    private(set) var isSilentWarning = false
    /// True once audible speech or a non-empty transcript has been captured in this session.
    private(set) var hasCapturedSpeech = false
    /// Why dictation could not start or stopped early. The view shows it and clears it.
    var errorMessage: String?

    var isActive: Bool { phase != .idle }
    var isRecording: Bool { phase == .recording }
    var isConnecting: Bool { phase == .connecting }
    var isFinalizing: Bool { phase == .finalizing }

    static let barCount = 180

    @ObservationIgnored private var onPatch: (@MainActor (VoiceDictationTextPatch) -> Void)?
    @ObservationIgnored private var onSpeechInserted: (@MainActor () -> Void)?
    @ObservationIgnored private var isComposingMarkedText: (@MainActor () -> Bool)?
    @ObservationIgnored private var pendingSendAction: (@MainActor () -> Void)?
    @ObservationIgnored private var deferredEventsWhileComposing: [RealtimeTranscriptionEvent] = []
    @ObservationIgnored private var sessionResolver: SessionResolver?
    @ObservationIgnored private var activeKeywords: [String] = []
    @ObservationIgnored private var activePrompt: String?
    @ObservationIgnored private var editorSession = VoiceDictationEditorSession()
    @ObservationIgnored private var levelMeter = VoiceLevelMeter(capacity: MorphVoiceDictator.barCount)
    /// Bumped on every start, confirm, cancel, and stop so stale callbacks from earlier sessions are dropped.
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var elapsedTask: Task<Void, Never>?
    @ObservationIgnored private var finalizeTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var bytesSinceLastCommit: Int = 0
    @ObservationIgnored private var secondsSinceLastCommit: Int = 0
    @ObservationIgnored private var speechFramesSinceLastCommit: Int = 0
    @ObservationIgnored private var quietFramesAfterSpeech: Int = 0
    @ObservationIgnored private var hasHeardAudibleEnergyInSession = false
    @ObservationIgnored private var usedCachedSession = false
    @ObservationIgnored private var hasReceivedSessionCreated = false
    @ObservationIgnored private var hasRetriedFreshSession = false
    @ObservationIgnored private var isApplyingOwnPatch = false
    private nonisolated let observerStore = MorphNotificationObserverStore()

    #if canImport(AVFoundation)
    private nonisolated let pipeline = MorphRealtimeAudioPipeline()
    #endif

    init() {}

    deinit {
        observerStore.clear()
        #if canImport(AVFoundation)
        pipeline.teardown()
        #endif
    }

    /// Starts realtime dictation at `selection` (or end of `initialText`), or stops and keeps text if already active.
    func start(
        initialText: String,
        selection: VoiceTextRange? = nil,
        keywords: [String] = [],
        prompt: String? = nil,
        isComposingMarkedText: (@MainActor () -> Bool)? = nil,
        requestSession: @escaping SessionResolver,
        onPatch: @escaping @MainActor (VoiceDictationTextPatch) -> Void,
        onSpeechInserted: (@MainActor () -> Void)? = nil
    ) {
        if isActive {
            stopAndKeep()
            return
        }
        errorMessage = nil
        liveTranscript = ""
        elapsedSeconds = 0
        isSendingAfterFinalize = false
        isSilentWarning = false
        hasCapturedSpeech = false
        bytesSinceLastCommit = 0
        secondsSinceLastCommit = 0
        speechFramesSinceLastCommit = 0
        quietFramesAfterSpeech = 0
        hasHeardAudibleEnergyInSession = false
        usedCachedSession = false
        hasReceivedSessionCreated = false
        hasRetriedFreshSession = false
        pendingSendAction = nil
        deferredEventsWhileComposing.removeAll(keepingCapacity: false)
        activeKeywords = keywords
        editorSession = VoiceDictationEditorSession(initialText: initialText, selection: selection)
        activePrompt = VoiceDictationPromptBuilder.build(
            basePrompt: prompt ?? "",
            precedingText: editorSession.precedingContext
        )
        sessionResolver = requestSession
        levelMeter.reset()
        audioLevels = levelMeter.bars
        self.isComposingMarkedText = isComposingMarkedText
        self.onPatch = onPatch
        self.onSpeechInserted = onSpeechInserted
        session += 1
        let current = session

        // Fast path: when mic permission is already granted, open capture and live UI immediately with zero wait.
        if Self.isMicrophoneAuthorizedSynchronously() {
            beginCaptureAndConnect(session: current, forceRefresh: false)
            return
        }

        phase = .connecting
        Task { [weak self] in
            if let permissionFailure = await Self.authorizeMicrophone() {
                guard let self, self.session == current else { return }
                self.fail(permissionFailure, preserveTranscript: false)
                return
            }
            guard let self, self.session == current else { return }
            self.beginCaptureAndConnect(session: current, forceRefresh: false)
        }
    }

    /// Reconciles manual typing, deletion, paste, or undo inside the composer while dictation is active so live
    /// ASR updates never overwrite or revert the user's edits.
    func syncUserEdit(_ newText: String) {
        guard isActive, !isApplyingOwnPatch else { return }
        editorSession.reconcileUserEdit(newText: newText)
        liveTranscript = editorSession.activeTranscript
    }

    /// Reconciles committed Korean/CJK IME text and replays any realtime events that arrived while marked text
    /// was active, ensuring zero broken Hangul syllables and zero lost words.
    func flushDeferredPatchAfterIMECommit(_ committedText: String) {
        guard isActive, !isApplyingOwnPatch else { return }
        editorSession.reconcileUserEdit(newText: committedText)
        liveTranscript = editorSession.activeTranscript
        guard !deferredEventsWhileComposing.isEmpty else { return }
        let queued = deferredEventsWhileComposing
        deferredEventsWhileComposing.removeAll(keepingCapacity: false)
        let current = session
        for event in queued {
            guard self.session == current, phase == .recording || phase == .finalizing else { break }
            applyTranscriptionEvent(event)
        }
    }

    /// Relocates the dictation insertion point when the user moves the caret while no active speech span is open.
    func syncUserSelection(_ selection: VoiceTextRange) {
        guard isActive, !isApplyingOwnPatch else { return }
        editorSession.relocateAnchorIfIdle(to: selection)
    }

    /// Stops the microphone, commits any trailing audio for punctuation polish, and keeps the draft in the composer
    /// so the member can continue typing, attach files, or start another dictation burst.
    func stopAndKeep() {
        finalizeSession(sendAfter: nil)
    }

    /// Stops the microphone, commits any trailing audio (briefly waiting for the final words), and automatically
    /// invokes `send` as soon as the final transcript lands. Tapping again while finalizing sends immediately.
    func finishAndSend(_ send: @escaping @MainActor () -> Void) {
        switch phase {
        case .idle:
            send()
        case .connecting:
            teardownState()
            send()
        case .finalizing:
            pendingSendAction = send
            isSendingAfterFinalize = true
            finishKeepingTranscript()
        case .recording:
            finalizeSession(sendAfter: send)
        }
    }

    /// Legacy alias kept for any caller expecting confirm-without-send semantics.
    func confirm() {
        stopAndKeep()
    }

    private func finalizeSession(sendAfter: (@MainActor () -> Void)?) {
        switch phase {
        case .idle:
            sendAfter?()
        case .connecting:
            if let sendAfter {
                teardownState()
                sendAfter()
            } else {
                cancel()
            }
        case .finalizing:
            if let sendAfter {
                pendingSendAction = sendAfter
                isSendingAfterFinalize = true
            }
            finishKeepingTranscript()
        case .recording:
            let current = session
            elapsedTask?.cancel()
            elapsedTask = nil
            #if canImport(AVFoundation)
            let flushed = pipeline.stopCaptureOnly()
            bytesSinceLastCommit += flushed.bytes
            if flushed.peakLevel >= 0.045 {
                hasHeardAudibleEnergyInSession = true
                hasCapturedSpeech = true
            }
            #endif

            let needsCommit = bytesSinceLastCommit > 0 && (hasHeardAudibleEnergyInSession || hasCapturedSpeech)
            guard needsCommit else {
                pendingSendAction = sendAfter
                finishKeepingTranscript()
                return
            }

            pendingSendAction = sendAfter
            isSendingAfterFinalize = sendAfter != nil
            phase = .finalizing
            #if canImport(AVFoundation)
            pipeline.commitTurn(withTrailingSilenceMs: 240)
            #endif
            bytesSinceLastCommit = 0
            secondsSinceLastCommit = 0
            speechFramesSinceLastCommit = 0
            quietFramesAfterSpeech = 0

            finalizeTimeoutTask?.cancel()
            // Keep send-after-finalize snappy (~1.8s cap; Azure normally completes in ~200-400ms).
            let timeoutMs = sendAfter != nil ? 1800 : 3500
            finalizeTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(timeoutMs))
                guard let self, self.session == current, self.phase == .finalizing else { return }
                self.finishKeepingTranscript()
            }
        }
    }

    /// Cancels recording immediately: restores exact pre-dictation text when no manual edits were made, or strips
    /// only the active unedited dictation span so manual edits made during recording are preserved.
    func cancel() {
        guard phase != .idle else { return }
        let handler = onPatch
        let patch = editorSession.cancelPatch()
        teardownState()
        if let patch {
            applyPatch(patch, via: handler)
        }
    }

    /// Stops recording immediately (e.g. thread switch or view disappear), keeping whatever text is already in composer.
    func stop() {
        guard phase != .idle else { return }
        teardownState()
    }

    private func applyPatch(_ patch: VoiceDictationTextPatch, via handler: (@MainActor (VoiceDictationTextPatch) -> Void)?) {
        guard let handler else { return }
        isApplyingOwnPatch = true
        defer { isApplyingOwnPatch = false }
        handler(patch)
    }

    // MARK: - Instant Capture + Parallel WebSocket Attach

    #if canImport(AVFoundation)
    private func beginCaptureAndConnect(session current: Int, forceRefresh: Bool) {
        guard Self.hasMicrophoneUsageDescription() else {
            fail(L("Cannot start dictation because the app is missing a microphone usage description."), preserveTranscript: false)
            return
        }
        do {
            try pipeline.startCapture(
                targetSampleRate: 24000.0,
                onAudioChunk: { [weak self] byteCount, level in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.receiveAudioMetrics(session: current, byteCount: byteCount, level: level)
                        }
                    }
                }
            )
            phase = .recording
            installAudioObservers(session: current)
            startElapsedClock(session: current)
        } catch {
            pipeline.teardown()
            fail(L("Failed to start live voice dictation. %@", error.localizedDescription), preserveTranscript: false)
            return
        }

        connectWebSocket(session: current, forceRefresh: forceRefresh)
    }

    private func connectWebSocket(session current: Int, forceRefresh: Bool) {
        guard let resolver = sessionResolver else { return }
        let keywords = activeKeywords
        let prompt = activePrompt

        Task { [weak self] in
            let resolved: (session: VoiceTranscriptionSession, fromCache: Bool)
            do {
                resolved = try await resolver(forceRefresh)
            } catch {
                guard let self, self.session == current else { return }
                self.fail(Self.friendlySessionError(error), preserveTranscript: !self.liveTranscript.isEmpty)
                return
            }

            guard let self, self.session == current, self.phase == .recording || self.phase == .finalizing else { return }
            guard let url = URL(string: resolved.session.wsUrl) else {
                self.fail(L("Invalid voice dictation server URL."), preserveTranscript: !self.liveTranscript.isEmpty)
                return
            }

            self.usedCachedSession = resolved.fromCache
            self.hasReceivedSessionCreated = false
            let sessionUpdateJSON = RealtimeSessionUpdateEncoder.encode(
                model: resolved.session.model,
                sampleRate: resolved.session.sampleRate,
                languages: ["ko", "en"],
                keywords: keywords,
                prompt: prompt
            )
            self.pipeline.attachWebSocket(
                wsURL: url,
                clientSecret: resolved.session.clientSecret,
                sessionUpdateJSON: sessionUpdateJSON,
                onEvent: { [weak self] event in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.receiveEvent(session: current, event: event)
                        }
                    }
                },
                onDisconnect: { [weak self] message in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.receiveDisconnect(session: current, message: message)
                        }
                    }
                }
            )
        }
    }
    #else
    private func beginCaptureAndConnect(session current: Int, forceRefresh: Bool) {
        fail(L("Live dictation is not supported on this device."), preserveTranscript: false)
    }
    #endif

    private func startElapsedClock(session current: Int) {
        elapsedTask?.cancel()
        elapsedTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.session == current, self.phase == .recording else { break }
                self.elapsedSeconds += 1
                self.secondsSinceLastCommit += 1
                // Surface a subtle silent-mic hint if 6+ seconds pass with zero audible speech energy.
                if self.elapsedSeconds >= 6, !self.hasHeardAudibleEnergyInSession, !self.isSilentWarning {
                    self.isSilentWarning = true
                }
                // Safeguard very long continuous recordings so turns commit cleanly without hitting buffer caps.
                if self.secondsSinceLastCommit >= 80, self.bytesSinceLastCommit > 0 {
                    #if canImport(AVFoundation)
                    self.pipeline.commitTurn(withTrailingSilenceMs: 0)
                    #endif
                    self.bytesSinceLastCommit = 0
                    self.secondsSinceLastCommit = 0
                    self.speechFramesSinceLastCommit = 0
                    self.quietFramesAfterSpeech = 0
                }
            }
        }
    }

    private func installAudioObservers(session current: Int) {
        removeAudioObservers()
        #if canImport(AVFoundation)
        let routeToken = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session == current, self.phase == .recording else { return }
                self.handleAudioInterruption(reason: L("Audio input changed — kept what was transcribed so far."))
            }
        }
        observerStore.add(routeToken)
        #if os(iOS)
        let interruptionToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let info = notification.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: rawType) == .began else {
                return
            }
            MainActor.assumeIsolated {
                guard let self, self.session == current, self.phase == .recording else { return }
                self.handleAudioInterruption(reason: L("Audio interrupted — kept what was transcribed so far."))
            }
        }
        observerStore.add(interruptionToken)
        #endif
        #endif
    }

    private func removeAudioObservers() {
        observerStore.clear()
    }

    private func handleAudioInterruption(reason: String) {
        teardownState()
        errorMessage = reason
    }

    private func receiveAudioMetrics(session current: Int, byteCount: Int, level: Double) {
        guard current == session, phase == .recording else { return }
        bytesSinceLastCommit += byteCount
        levelMeter.push(level: level)
        audioLevels = levelMeter.bars

        // Track audible speech vs natural sentence pause (~80ms per chunk -> ~12.5 chunks/sec).
        if level >= 0.045 {
            hasHeardAudibleEnergyInSession = true
            hasCapturedSpeech = true
            if isSilentWarning { isSilentWarning = false }
            speechFramesSinceLastCommit += 1
            quietFramesAfterSpeech = 0
        } else if speechFramesSinceLastCommit > 0 {
            quietFramesAfterSpeech += 1
        }

        // Natural sentence-boundary auto-commit: after >= ~2.4s of speech (30 frames) followed by ~1.6s of quiet
        // (20 frames), commit the turn so punctuation polishes and earlier sentences lock for conflict-free editing.
        if speechFramesSinceLastCommit >= 30, quietFramesAfterSpeech >= 20, bytesSinceLastCommit > 0 {
            #if canImport(AVFoundation)
            self.pipeline.commitTurn(withTrailingSilenceMs: 0)
            #endif
            bytesSinceLastCommit = 0
            secondsSinceLastCommit = 0
            speechFramesSinceLastCommit = 0
            quietFramesAfterSpeech = 0
            return
        }

        // Soft mid-recording commit during a quiet breath after 50s of speech to keep latency snappy.
        if secondsSinceLastCommit >= 50, level < 0.05, bytesSinceLastCommit > 0 {
            #if canImport(AVFoundation)
            self.pipeline.commitTurn(withTrailingSilenceMs: 0)
            #endif
            bytesSinceLastCommit = 0
            secondsSinceLastCommit = 0
            speechFramesSinceLastCommit = 0
            quietFramesAfterSpeech = 0
        }
    }

    private func receiveEvent(session current: Int, event: RealtimeTranscriptionEvent) {
        guard current == session, phase == .recording || phase == .finalizing else { return }
        if case .sessionCreated = event {
            hasReceivedSessionCreated = true
            #if canImport(AVFoundation)
            pipeline.markSessionEstablished()
            #endif
        }
        // While Korean/CJK IME has active marked text, hold ASR events until the syllable commits so the text view
        // and `editorSession` stay strictly synchronized without corrupting in-progress composition.
        if phase == .recording, isComposingMarkedText?() == true {
            deferredEventsWhileComposing.append(event)
            return
        }
        applyTranscriptionEvent(event)
    }

    private func applyTranscriptionEvent(_ event: RealtimeTranscriptionEvent) {
        let hadSpeechBefore = editorSession.didInsertSpeech
        let result = editorSession.apply(event)
        if let errMessage = result.error {
            fail(L("Voice recognition error: %@", errMessage), preserveTranscript: editorSession.didInsertSpeech || editorSession.didManualEdit)
            return
        }
        liveTranscript = editorSession.activeTranscript
        if let patch = result.patch {
            if !hadSpeechBefore && editorSession.didInsertSpeech {
                hasCapturedSpeech = true
                onSpeechInserted?()
            }
            applyPatch(patch, via: onPatch)
        }
        if case .completed = event, phase == .finalizing, editorSession.pendingItemCount == 0 {
            finishKeepingTranscript()
        }
    }

    private func receiveDisconnect(session current: Int, message: String?) {
        guard current == session else { return }
        // If a cached ephemeral secret expired early before handshake completed, refresh once transparently
        // while keeping every buffered audio chunk intact.
        #if canImport(AVFoundation)
        if usedCachedSession, !hasReceivedSessionCreated, !hasRetriedFreshSession,
           phase == .recording || phase == .finalizing {
            hasRetriedFreshSession = true
            usedCachedSession = false
            pipeline.requeueUnackedAudioForReconnect()
            connectWebSocket(session: current, forceRefresh: true)
            return
        }
        #endif
        switch phase {
        case .idle:
            return
        case .finalizing:
            finishKeepingTranscript()
        case .connecting, .recording:
            let reason = (message?.isEmpty == false) ? message! : L("Live voice connection lost.")
            fail(reason, preserveTranscript: editorSession.didInsertSpeech || editorSession.didManualEdit)
        }
    }

    private func finishKeepingTranscript() {
        let sendAction = pendingSendAction
        teardownState()
        sendAction?()
    }

    private func fail(_ message: String, preserveTranscript: Bool) {
        let handler = onPatch
        let patch = preserveTranscript ? nil : editorSession.cancelPatch()
        teardownState()
        if let patch {
            applyPatch(patch, via: handler)
        }
        errorMessage = message
    }

    private func teardownState() {
        session += 1
        phase = .idle
        elapsedSeconds = 0
        isSendingAfterFinalize = false
        isSilentWarning = false
        hasCapturedSpeech = false
        bytesSinceLastCommit = 0
        secondsSinceLastCommit = 0
        speechFramesSinceLastCommit = 0
        quietFramesAfterSpeech = 0
        hasHeardAudibleEnergyInSession = false
        usedCachedSession = false
        hasReceivedSessionCreated = false
        hasRetriedFreshSession = false
        elapsedTask?.cancel()
        elapsedTask = nil
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        removeAudioObservers()
        onPatch = nil
        onSpeechInserted = nil
        isComposingMarkedText = nil
        pendingSendAction = nil
        deferredEventsWhileComposing.removeAll(keepingCapacity: false)
        sessionResolver = nil
        levelMeter.reset()
        audioLevels = levelMeter.bars
        #if canImport(AVFoundation)
        pipeline.teardown()
        #endif
    }

    private static func friendlySessionError(_ error: Error) -> String {
        if case let SyncError.httpStatus(code, body) = error {
            if code == 503 || body?.contains("voice_transcription_not_configured") == true {
                return L("Azure live speech recognition is not configured on the server.")
            }
            if code == 401 || code == 403 {
                return L("Check your sign-in session and try voice input again.")
            }
        }
        return L("Failed to open live voice session. %@", error.localizedDescription)
    }

    // MARK: - Microphone Permission

    nonisolated private static func hasMicrophoneUsageDescription() -> Bool {
        let info = Bundle.main.infoDictionary ?? [:]
        return info["NSMicrophoneUsageDescription"] != nil
    }

    nonisolated private static func isMicrophoneAuthorizedSynchronously() -> Bool {
        #if canImport(AVFoundation)
        guard hasMicrophoneUsageDescription() else { return false }
        #if os(macOS)
        return AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        #else
        return AVAudioApplication.shared.recordPermission == .granted
        #endif
        #else
        return false
        #endif
    }

    nonisolated private static func authorizeMicrophone() async -> String? {
        #if canImport(AVFoundation)
        guard hasMicrophoneUsageDescription() else {
            return L("Cannot start dictation because the app is missing a microphone usage description.")
        }
        let granted = await microphoneAuthorization()
        guard granted else {
            #if os(macOS)
            return L("Microphone access is turned off. Allow Morph in System Settings > Privacy & Security > Microphone.")
            #else
            return L("Microphone access is turned off. Allow microphone access in Settings > Morph.")
            #endif
        }
        return nil
        #else
        return L("Dictation is not supported on this device.")
        #endif
    }

    #if canImport(AVFoundation)
    nonisolated private static func microphoneAuthorization() async -> Bool {
        #if os(macOS)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
        #else
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        default:
            return false
        }
        #endif
    }
    #endif
}

/// Thread-safe holder for NotificationCenter tokens so `MorphVoiceDictator.deinit` can remove observers under Swift 6.
private final class MorphNotificationObserverStore: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func add(_ token: NSObjectProtocol) {
        lock.withLock { tokens.append(token) }
    }

    func clear() {
        let taken: [NSObjectProtocol] = lock.withLock {
            let existing = tokens
            tokens.removeAll()
            return existing
        }
        for token in taken {
            NotificationCenter.default.removeObserver(token)
        }
    }
}

// MARK: - Off-Main-Actor Instant Capture + Pre-Buffered Realtime WebSocket Pipeline

#if canImport(AVFoundation)
/// Owns `AVAudioEngine`, 24 kHz mono PCM16 `AVAudioConverter`, a bounded pre-buffer queue, and a shared
/// persistent `URLSession` (for warm TLS session resumption across consecutive Azure Realtime recordings).
final class MorphRealtimeAudioPipeline: @unchecked Sendable {
    enum Failure: LocalizedError {
        case noInput
        case converterUnavailable

        var errorDescription: String? {
            switch self {
            case .noInput: return L("No microphone input available.")
            case .converterUnavailable: return L("Failed to initialize audio format converter.")
            }
        }
    }

    /// Reused across recordings so TLS session tickets to Azure stay warm (~350ms vs ~950ms cold).
    private let sharedURLSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var wsTask: URLSessionWebSocketTask?
    private var chunker: MorphPCMChunker?
    private var receiveTask: Task<Void, Never>?
    private var targetSampleRate: Double = 24000
    private var activeGeneration: Int = 0
    private var wsGeneration: Int = 0
    private var isCapturing = false
    private var isSessionEstablished = false
    private var pendingQueue = RealtimeAudioChunkQueue()
    /// Copy of chunks transmitted before `session.created`, kept briefly so a stale cached token can retry losslessly.
    private var unackedPreSessionChunks: [Data] = []
    private var unackedPreSessionCommitSilenceMs: Int?

    deinit {
        teardown()
        sharedURLSession.invalidateAndCancel()
    }

    /// Starts microphone capture immediately, buffering PCM16 chunks until `attachWebSocket` connects.
    func startCapture(
        targetSampleRate: Double,
        onAudioChunk: @escaping @Sendable (_ byteCount: Int, _ level: Double) -> Void
    ) throws {
        teardown()
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        #endif

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw Failure.noInput
        }
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            throw Failure.converterUnavailable
        }

        let generation: Int = lock.withLock {
            activeGeneration += 1
            wsGeneration += 1
            self.engine = engine
            self.targetSampleRate = targetSampleRate
            self.isCapturing = true
            self.isSessionEstablished = false
            self.pendingQueue.reset()
            self.unackedPreSessionChunks.removeAll(keepingCapacity: false)
            self.unackedPreSessionCommitSilenceMs = nil
            return activeGeneration
        }

        let chunker = MorphPCMChunker(
            converter: converter,
            outputFormat: outputFormat,
            chunkByteSize: Int(targetSampleRate * 2 * 0.08) // ~80ms chunks (~3840 bytes)
        ) { [weak self] chunk, level in
            self?.handleCapturedChunk(generation: generation, chunk: chunk, level: level, onAudioChunk: onAudioChunk)
        }
        lock.withLock {
            if activeGeneration == generation {
                self.chunker = chunker
            }
        }

        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { buffer, _ in
            chunker.process(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            teardown()
            throw error
        }
    }

    /// Opens the Azure Realtime WebSocket, configures dynamic keywords, and immediately flushes any buffered audio.
    func attachWebSocket(
        wsURL: URL,
        clientSecret: String,
        sessionUpdateJSON: String?,
        onEvent: @escaping @Sendable (RealtimeTranscriptionEvent) -> Void,
        onDisconnect: @escaping @Sendable (_ message: String?) -> Void
    ) {
        var request = URLRequest(url: wsURL)
        request.setValue("Bearer \(clientSecret)", forHTTPHeaderField: "Authorization")
        let wsTask = sharedURLSession.webSocketTask(with: request)

        let drained: (chunks: [Data], commitSilenceMs: Int?)
        let sampleRate: Double
        let currentWsGen: Int
        let previousTask: URLSessionWebSocketTask?
        let previousReceive: Task<Void, Never>?

        let snapshot: (URLSessionWebSocketTask?, Task<Void, Never>?, Int, Double, ([Data], Int?)) = lock.withLock {
            let oldTask = self.wsTask
            let oldReceive = self.receiveTask
            self.wsGeneration += 1
            self.wsTask = wsTask
            self.isSessionEstablished = false
            let d = self.pendingQueue.drain()
            self.unackedPreSessionChunks.append(contentsOf: d.chunks)
            if let silenceMs = d.commitSilenceMs {
                self.unackedPreSessionCommitSilenceMs = silenceMs
            }
            return (oldTask, oldReceive, self.wsGeneration, self.targetSampleRate, (d.chunks, d.commitSilenceMs))
        }
        previousTask = snapshot.0
        previousReceive = snapshot.1
        currentWsGen = snapshot.2
        sampleRate = snapshot.3
        drained = snapshot.4

        previousReceive?.cancel()
        previousTask?.cancel(with: .goingAway, reason: nil)

        wsTask.resume()
        if let sessionUpdateJSON {
            wsTask.send(.string(sessionUpdateJSON)) { _ in }
        }
        for chunk in drained.chunks {
            Self.sendPCMChunk(chunk, over: wsTask)
        }
        if let silenceMs = drained.commitSilenceMs {
            Self.sendCommit(trailingSilenceMs: silenceMs, sampleRate: sampleRate, over: wsTask)
        }

        let receiveTask = Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await wsTask.receive()
                    guard let self, self.isCurrentWS(currentWsGen) else { return }
                    let payloadData: Data
                    switch message {
                    case .string(let text):
                        payloadData = Data(text.utf8)
                    case .data(let data):
                        payloadData = data
                    @unknown default:
                        continue
                    }
                    let event = RealtimeTranscriptionEvent.parse(data: payloadData)
                    onEvent(event)
                } catch {
                    guard let self, self.isCurrentWS(currentWsGen) else { return }
                    if !Task.isCancelled {
                        onDisconnect(error.localizedDescription)
                    }
                    return
                }
            }
        }
        lock.withLock {
            if self.wsGeneration == currentWsGen {
                self.receiveTask = receiveTask
            } else {
                receiveTask.cancel()
            }
        }
    }

    func markSessionEstablished() {
        lock.withLock {
            isSessionEstablished = true
            unackedPreSessionChunks.removeAll(keepingCapacity: false)
            unackedPreSessionCommitSilenceMs = nil
        }
    }

    /// Moves any chunks sent before `session.created` back to the front of the queue so a fresh secret reconnects cleanly.
    func requeueUnackedAudioForReconnect() {
        let old: (URLSessionWebSocketTask?, Task<Void, Never>?) = lock.withLock {
            wsGeneration += 1
            let prevTask = wsTask
            let prevReceive = receiveTask
            wsTask = nil
            receiveTask = nil
            isSessionEstablished = false

            let alreadyQueued = pendingQueue.drain()
            pendingQueue.reset()
            for chunk in unackedPreSessionChunks {
                pendingQueue.enqueue(chunk)
            }
            for chunk in alreadyQueued.chunks {
                pendingQueue.enqueue(chunk)
            }
            if let silenceMs = alreadyQueued.commitSilenceMs ?? unackedPreSessionCommitSilenceMs {
                pendingQueue.markCommit(trailingSilenceMs: silenceMs)
            }
            unackedPreSessionChunks.removeAll(keepingCapacity: false)
            unackedPreSessionCommitSilenceMs = nil
            return (prevTask, prevReceive)
        }
        old.1?.cancel()
        old.0?.cancel(with: .goingAway, reason: nil)
    }

    /// Stops microphone capture immediately while keeping the WebSocket open for final commit results.
    /// Returns the trailing PCM byte count and level flushed synchronously so short utterances are never dropped.
    @discardableResult
    func stopCaptureOnly() -> (bytes: Int, peakLevel: Double) {
        let taken: (AVAudioEngine?, MorphPCMChunker?) = lock.withLock {
            guard isCapturing else { return (nil, nil) }
            isCapturing = false
            let current = (engine, chunker)
            engine = nil
            chunker = nil
            return current
        }
        if let engineToStop = taken.0 {
            engineToStop.inputNode.removeTap(onBus: 0)
            engineToStop.stop()
            #if os(iOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
        return taken.1?.flush() ?? (0, 0)
    }

    /// Flushes optional trailing silence and commits the buffered audio turn (or queues the commit if still connecting).
    func commitTurn(withTrailingSilenceMs silenceMs: Int) {
        let snapshot: (URLSessionWebSocketTask?, Double) = lock.withLock {
            if let wsTask {
                if !isSessionEstablished {
                    unackedPreSessionCommitSilenceMs = silenceMs
                }
                return (wsTask, targetSampleRate)
            }
            pendingQueue.markCommit(trailingSilenceMs: silenceMs)
            return (nil, targetSampleRate)
        }
        guard let wsTask = snapshot.0 else { return }
        Self.sendCommit(trailingSilenceMs: silenceMs, sampleRate: snapshot.1, over: wsTask)
    }

    /// Stops audio capture, closes active WebSocket, and cancels receive tasks while keeping the shared URLSession warm.
    func teardown() {
        let parts: (AVAudioEngine?, URLSessionWebSocketTask?, Task<Void, Never>?, Bool) = lock.withLock {
            activeGeneration += 1
            wsGeneration += 1
            let taken = (engine, wsTask, receiveTask, isCapturing)
            engine = nil
            wsTask = nil
            chunker = nil
            receiveTask = nil
            isCapturing = false
            isSessionEstablished = false
            pendingQueue.reset()
            unackedPreSessionChunks.removeAll(keepingCapacity: false)
            unackedPreSessionCommitSilenceMs = nil
            return taken
        }
        parts.2?.cancel()
        if let engine = parts.0 {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        if let wsTask = parts.1 {
            wsTask.cancel(with: .normalClosure, reason: nil)
        }
        #if os(iOS)
        if parts.3 {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        #endif
    }

    private func handleCapturedChunk(
        generation: Int,
        chunk: Data,
        level: Double,
        onAudioChunk: @escaping @Sendable (_ byteCount: Int, _ level: Double) -> Void
    ) {
        let activeSocket: URLSessionWebSocketTask? = lock.withLock {
            guard activeGeneration == generation else { return nil }
            if let wsTask {
                if !isSessionEstablished {
                    unackedPreSessionChunks.append(chunk)
                }
                return wsTask
            }
            pendingQueue.enqueue(chunk)
            return nil
        }
        if let activeSocket {
            Self.sendPCMChunk(chunk, over: activeSocket)
        }
        onAudioChunk(chunk.count, level)
    }

    private func isCurrentWS(_ generation: Int) -> Bool {
        lock.withLock { wsGeneration == generation }
    }

    private static func sendPCMChunk(_ chunk: Data, over wsTask: URLSessionWebSocketTask) {
        let b64 = chunk.base64EncodedString()
        let json = #"{"type":"input_audio_buffer.append","audio":"\#(b64)"}"#
        wsTask.send(.string(json)) { _ in }
    }

    private static func sendCommit(trailingSilenceMs silenceMs: Int, sampleRate: Double, over wsTask: URLSessionWebSocketTask) {
        if silenceMs > 0 {
            let silenceBytes = Int(sampleRate * 2.0 * (Double(silenceMs) / 1000.0))
            if silenceBytes > 0 {
                let b64 = Data(repeating: 0, count: silenceBytes).base64EncodedString()
                let appendJSON = #"{"type":"input_audio_buffer.append","audio":"\#(b64)"}"#
                wsTask.send(.string(appendJSON)) { _ in }
            }
        }
        wsTask.send(.string(#"{"type":"input_audio_buffer.commit"}"#)) { _ in }
    }
}

/// Resamples Core Audio buffers to 24 kHz mono PCM16, measures speech RMS level, and emits fixed-duration chunks.
private final class MorphPCMChunker: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let outputFormat: AVAudioFormat
    private let chunkByteSize: Int
    private let onChunk: @Sendable (Data, Double) -> Void
    private let lock = NSLock()
    private var pending = Data()

    init(
        converter: AVAudioConverter,
        outputFormat: AVAudioFormat,
        chunkByteSize: Int,
        onChunk: @escaping @Sendable (Data, Double) -> Void
    ) {
        self.converter = converter
        self.outputFormat = outputFormat
        self.chunkByteSize = max(960, chunkByteSize)
        self.onChunk = onChunk
    }

    func process(_ inputBuffer: AVAudioPCMBuffer) {
        let ratio = outputFormat.sampleRate / inputBuffer.format.sampleRate
        let outFrames = AVAudioFrameCount(ceil(Double(inputBuffer.frameLength) * ratio)) + 32
        guard outFrames > 0,
              let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: outFrames) else {
            return
        }

        var provided = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .noDataNow
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inputBuffer
        }
        guard error == nil,
              status == .haveData || status == .inputRanDry,
              converted.frameLength > 0,
              let channelData = converted.int16ChannelData else {
            return
        }

        let byteCount = Int(converted.frameLength) * MemoryLayout<Int16>.size
        let pcmData = Data(bytes: channelData[0], count: byteCount)
        let chunk: Data? = lock.withLock {
            pending.append(pcmData)
            guard pending.count >= chunkByteSize else { return nil }
            let ready = pending
            pending = Data()
            return ready
        }
        if let chunk {
            emit(chunk)
        }
    }

    @discardableResult
    func flush() -> (bytes: Int, peakLevel: Double) {
        let remaining: Data? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            let ready = pending
            pending = Data()
            return ready
        }
        if let remaining {
            let level = VoiceLevelMeter.normalizedLevel(pcm16Data: remaining)
            onChunk(remaining, level)
            return (remaining.count, level)
        }
        return (0, 0)
    }

    private func emit(_ chunk: Data) {
        let level = VoiceLevelMeter.normalizedLevel(pcm16Data: chunk)
        onChunk(chunk, level)
    }
}
#endif
