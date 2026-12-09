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
    enum Phase: Equatable, Sendable {
        case idle
        case connecting
        case recording
        case finalizing
    }

    typealias SessionResolver = @Sendable (_ forceRefresh: Bool) async throws -> (session: VoiceTranscriptionSession, fromCache: Bool)

    /// Current dictation lifecycle phase.
    private(set) var phase: Phase = .idle
    /// Rolling normalized microphone levels (0...1) for the Codex-style waveform bar.
    private(set) var audioLevels: [Double] = Array(repeating: 0, count: MorphVoiceDictator.barCount)
    /// Whole seconds elapsed since recording started.
    private(set) var elapsedSeconds: Int = 0
    /// What the recognizer heard in this recording so far (without the pre-existing composer prefix).
    private(set) var liveTranscript = ""
    /// Why dictation could not start or stopped early. The view shows it and clears it.
    var errorMessage: String?

    var isActive: Bool { phase != .idle }
    var isRecording: Bool { phase == .recording }
    var isConnecting: Bool { phase == .connecting }
    var isFinalizing: Bool { phase == .finalizing }

    static let barCount = 180

    @ObservationIgnored private var onText: (@MainActor (String) -> Void)?
    @ObservationIgnored private var sessionResolver: SessionResolver?
    @ObservationIgnored private var activeKeywords: [String] = []
    @ObservationIgnored private var activePrompt: String?
    @ObservationIgnored private var accumulator = RealtimeTranscriptAccumulator()
    @ObservationIgnored private var levelMeter = VoiceLevelMeter(capacity: MorphVoiceDictator.barCount)
    /// Bumped on every start, confirm, cancel, and stop so stale callbacks from earlier sessions are dropped.
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var elapsedTask: Task<Void, Never>?
    @ObservationIgnored private var finalizeTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var bytesSinceLastCommit: Int = 0
    @ObservationIgnored private var secondsSinceLastCommit: Int = 0
    @ObservationIgnored private var usedCachedSession = false
    @ObservationIgnored private var hasReceivedSessionCreated = false
    @ObservationIgnored private var hasRetriedFreshSession = false

    #if canImport(AVFoundation)
    private nonisolated let pipeline = MorphRealtimeAudioPipeline()
    #endif

    init() {}

    deinit {
        #if canImport(AVFoundation)
        pipeline.teardown()
        #endif
    }

    /// Starts realtime dictation (appending after `baseText`), or confirms if already active.
    func start(
        baseText: String,
        keywords: [String] = [],
        prompt: String? = nil,
        requestSession: @escaping SessionResolver,
        onText: @escaping @MainActor (String) -> Void
    ) {
        if isActive {
            confirm()
            return
        }
        errorMessage = nil
        liveTranscript = ""
        elapsedSeconds = 0
        bytesSinceLastCommit = 0
        secondsSinceLastCommit = 0
        usedCachedSession = false
        hasReceivedSessionCreated = false
        hasRetriedFreshSession = false
        activeKeywords = keywords
        activePrompt = prompt
        sessionResolver = requestSession
        accumulator = RealtimeTranscriptAccumulator(baseText: baseText)
        levelMeter.reset()
        audioLevels = levelMeter.bars
        self.onText = onText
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

    /// Finishes recording, commits the final audio turn for punctuation/polish, and keeps the transcript.
    func confirm() {
        switch phase {
        case .idle:
            return
        case .connecting:
            cancel()
        case .finalizing:
            finishKeepingTranscript()
        case .recording:
            let current = session
            elapsedTask?.cancel()
            elapsedTask = nil
            #if canImport(AVFoundation)
            pipeline.stopCaptureOnly()
            #endif

            guard bytesSinceLastCommit > 0 else {
                finishKeepingTranscript()
                return
            }

            phase = .finalizing
            #if canImport(AVFoundation)
            pipeline.commitTurn(withTrailingSilenceMs: 240)
            #endif
            bytesSinceLastCommit = 0
            secondsSinceLastCommit = 0

            finalizeTimeoutTask?.cancel()
            finalizeTimeoutTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(4000))
                guard let self, self.session == current, self.phase == .finalizing else { return }
                self.finishKeepingTranscript()
            }
        }
    }

    /// Cancels recording immediately and restores whatever text was in the composer before dictation started.
    func cancel() {
        let base = accumulator.baseText
        let handler = onText
        let shouldRestore = phase != .idle
        teardownState()
        if shouldRestore {
            handler?(base)
        }
    }

    /// Stops recording immediately (e.g. thread switch or submit), keeping whatever text has already streamed.
    func stop() {
        guard phase != .idle else { return }
        teardownState()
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
                // Safeguard very long continuous recordings so turns commit cleanly without hitting buffer caps.
                if self.secondsSinceLastCommit >= 80, self.bytesSinceLastCommit > 0 {
                    #if canImport(AVFoundation)
                    self.pipeline.commitTurn(withTrailingSilenceMs: 0)
                    #endif
                    self.bytesSinceLastCommit = 0
                    self.secondsSinceLastCommit = 0
                }
            }
        }
    }

    private func receiveAudioMetrics(session current: Int, byteCount: Int, level: Double) {
        guard current == session, phase == .recording else { return }
        bytesSinceLastCommit += byteCount
        levelMeter.push(level: level)
        audioLevels = levelMeter.bars
        // Soft mid-recording commit during a quiet breath after 50s of speech to keep latency snappy.
        if secondsSinceLastCommit >= 50, level < 0.05, bytesSinceLastCommit > 0 {
            #if canImport(AVFoundation)
            self.pipeline.commitTurn(withTrailingSilenceMs: 0)
            #endif
            bytesSinceLastCommit = 0
            secondsSinceLastCommit = 0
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
        if let errMessage = accumulator.apply(event) {
            fail(L("Voice recognition error: %@", errMessage), preserveTranscript: !liveTranscript.isEmpty)
            return
        }
        let updated = accumulator.transcript
        if updated != liveTranscript {
            liveTranscript = updated
            onText?(accumulator.composedText)
        }
        if case .completed = event, phase == .finalizing, accumulator.pendingItemCount == 0 {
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
            fail(reason, preserveTranscript: !liveTranscript.isEmpty)
        }
    }

    private func finishKeepingTranscript() {
        let finalText = accumulator.composedText
        let handler = onText
        teardownState()
        handler?(finalText)
    }

    private func fail(_ message: String, preserveTranscript: Bool) {
        let restoreText = preserveTranscript ? nil : accumulator.baseText
        let handler = onText
        teardownState()
        if let restoreText {
            handler?(restoreText)
        }
        errorMessage = message
    }

    private func teardownState() {
        session += 1
        phase = .idle
        elapsedSeconds = 0
        bytesSinceLastCommit = 0
        secondsSinceLastCommit = 0
        usedCachedSession = false
        hasReceivedSessionCreated = false
        hasRetriedFreshSession = false
        elapsedTask?.cancel()
        elapsedTask = nil
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        onText = nil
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

#if DEBUG
@MainActor
@Observable
final class MorphVoiceDictationQA {
    static let shared = MorphVoiceDictationQA()
    var overrideState: MorphComposerDictation?
}
#endif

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
    func stopCaptureOnly() {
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
        taken.1?.flush()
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

    func flush() {
        let remaining: Data? = lock.withLock {
            guard !pending.isEmpty else { return nil }
            let ready = pending
            pending = Data()
            return ready
        }
        if let remaining {
            emit(remaining)
        }
    }

    private func emit(_ chunk: Data) {
        let level = VoiceLevelMeter.normalizedLevel(pcm16Data: chunk)
        onChunk(chunk, level)
    }
}
#endif
