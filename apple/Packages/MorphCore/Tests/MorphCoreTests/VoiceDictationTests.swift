import XCTest
@testable import MorphCore

final class VoiceDictationTests: XCTestCase {
    func testDecodesVoiceTranscriptionSession() throws {
        let json = """
        {
          "wsUrl": "wss://anymorph-resource.openai.azure.com/openai/v1/realtime?intent=transcription",
          "clientSecret": "ek_live_secret",
          "expiresAt": 1796322338,
          "model": "gpt-live-transcribe",
          "sampleRate": 24000,
          "provider": "azure"
        }
        """
        let session = try JSONDecoder().decode(VoiceTranscriptionSession.self, from: Data(json.utf8))
        XCTAssertEqual(session.wsUrl, "wss://anymorph-resource.openai.azure.com/openai/v1/realtime?intent=transcription")
        XCTAssertEqual(session.clientSecret, "ek_live_secret")
        XCTAssertEqual(session.model, "gpt-live-transcribe")
        XCTAssertEqual(session.sampleRate, 24000)
        XCTAssertEqual(session.provider, "azure")
    }

    func testRealtimeAccumulatorStreamsDeltasAndFinalizesInCommitOrder() {
        var acc = RealtimeTranscriptAccumulator(baseText: "기존 텍스트")
        XCTAssertEqual(acc.composedText, "기존 텍스트")

        XCTAssertNil(acc.apply(.delta(itemId: "item_1", delta: " 안")))
        XCTAssertNil(acc.apply(.delta(itemId: "item_1", delta: "녕하세요")))
        XCTAssertEqual(acc.transcript, "안녕하세요")
        XCTAssertEqual(acc.composedText, "기존 텍스트 안녕하세요")
        XCTAssertEqual(acc.pendingItemCount, 1)

        XCTAssertNil(acc.apply(.bufferCommitted(itemId: "item_1")))
        XCTAssertNil(acc.apply(.delta(itemId: "item_2", delta: " 스위프트")))
        XCTAssertEqual(acc.transcript, "안녕하세요 스위프트")
        XCTAssertEqual(acc.pendingItemCount, 2)

        // Second item completes before first item: ordering must still follow commit/arrival order.
        XCTAssertNil(acc.apply(.completed(itemId: "item_2", transcript: "SwiftUI 코드 수정해줘.")))
        XCTAssertEqual(acc.transcript, "안녕하세요 SwiftUI 코드 수정해줘.")
        XCTAssertEqual(acc.pendingItemCount, 1)

        XCTAssertNil(acc.apply(.completed(itemId: "item_1", transcript: "안녕하세요,")))
        XCTAssertEqual(acc.transcript, "안녕하세요, SwiftUI 코드 수정해줘.")
        XCTAssertEqual(acc.composedText, "기존 텍스트 안녕하세요, SwiftUI 코드 수정해줘.")
        XCTAssertEqual(acc.pendingItemCount, 0)
    }

    func testRealtimeAccumulatorAvoidsExtraSpaceWhenBaseEndsWithWhitespaceOrIsEmpty() {
        var emptyBase = RealtimeTranscriptAccumulator(baseText: "")
        emptyBase.apply(.delta(itemId: "item_1", delta: " 테스트"))
        XCTAssertEqual(emptyBase.composedText, "테스트")

        var trailingNewline = RealtimeTranscriptAccumulator(baseText: "첫 줄\n")
        trailingNewline.apply(.delta(itemId: "item_1", delta: " 둘째 줄"))
        XCTAssertEqual(trailingNewline.composedText, "첫 줄\n둘째 줄")
    }

    func testParsesRealtimeEventsIncludingErrors() {
        let deltaData = Data(#"{"type":"conversation.item.input_audio_transcription.delta","item_id":"item_9","delta":" PR"}"#.utf8)
        XCTAssertEqual(RealtimeTranscriptionEvent.parse(data: deltaData), .delta(itemId: "item_9", delta: " PR"))

        let completedData = Data(#"{"type":"conversation.item.input_audio_transcription.completed","item_id":"item_9","transcript":"PR 머지해줘."}"#.utf8)
        XCTAssertEqual(RealtimeTranscriptionEvent.parse(data: completedData), .completed(itemId: "item_9", transcript: "PR 머지해줘."))

        let errData = Data(#"{"type":"error","error":{"message":"rate limit exceeded"}}"#.utf8)
        XCTAssertEqual(RealtimeTranscriptionEvent.parse(data: errData), .error(message: "rate limit exceeded"))
    }

    func testVoiceLevelMeterDetectsSilenceVsSpeechAndMaintainsRollingBars() {
        let silence = Data(repeating: 0, count: 480)
        XCTAssertEqual(VoiceLevelMeter.normalizedLevel(pcm16Data: silence), 0)

        var loud = Data(capacity: 480)
        for i in 0..<240 {
            let sample = Int16(sin(Double(i) * 0.25) * 16000.0).littleEndian
            withUnsafeBytes(of: sample) { loud.append(contentsOf: $0) }
        }
        let level = VoiceLevelMeter.normalizedLevel(pcm16Data: loud)
        XCTAssertGreaterThan(level, 0.5)
        XCTAssertLessThanOrEqual(level, 1.0)

        var meter = VoiceLevelMeter(capacity: 8)
        XCTAssertEqual(meter.bars.count, 8)
        meter.push(level: level)
        XCTAssertEqual(meter.bars.count, 8)
        XCTAssertGreaterThan(meter.bars.last ?? 0, 0.2)

        meter.reset()
        XCTAssertEqual(meter.bars, Array(repeating: 0, count: 8))
    }

    func testVoiceTranscriptionSessionCacheRespectsServerKeyAndExpiryMargin() {
        var cache = VoiceTranscriptionSessionCache()
        let session = VoiceTranscriptionSession(
            wsUrl: "wss://anymorph-resource.openai.azure.com/openai/v1/realtime?intent=transcription",
            clientSecret: "ek_cached",
            expiresAt: 10_000,
            model: "gpt-live-transcribe",
            sampleRate: 24000,
            provider: "azure"
        )
        cache.store(session, forServerKey: "http://127.0.0.1:4415|local")

        XCTAssertEqual(cache.validSession(forServerKey: "http://127.0.0.1:4415|local", now: 5_000), session)
        XCTAssertNil(cache.validSession(forServerKey: "https://other.server|aaron", now: 5_000))
        // Within 300s expiry safety margin -> expired
        XCTAssertNil(cache.validSession(forServerKey: "http://127.0.0.1:4415|local", now: 9_800))

        cache.invalidate()
        XCTAssertNil(cache.validSession(forServerKey: "http://127.0.0.1:4415|local", now: 5_000))
    }

    func testRealtimeAudioChunkQueueBuffersInOrderBoundsMemoryAndRemembersCommit() {
        var queue = RealtimeAudioChunkQueue(maxBufferedBytes: 5000)
        queue.enqueue(Data(repeating: 1, count: 3000))
        queue.enqueue(Data(repeating: 2, count: 3000))
        // Oldest chunk evicted to keep <= 5000 bytes
        XCTAssertEqual(queue.bufferedBytes, 3000)

        queue.enqueue(Data(repeating: 3, count: 1500))
        queue.markCommit(trailingSilenceMs: 240)
        XCTAssertEqual(queue.bufferedBytes, 4500)

        let drained = queue.drain()
        XCTAssertEqual(drained.chunks.count, 2)
        XCTAssertEqual(drained.chunks[0].first, 2)
        XCTAssertEqual(drained.chunks[1].first, 3)
        XCTAssertEqual(drained.commitSilenceMs, 240)
        XCTAssertTrue(queue.isEmpty)
    }

    func testRealtimeSessionUpdateEncoderDeduplicatesKeywordsAndSetsNullTurnDetection() throws {
        let json = try XCTUnwrap(
            RealtimeSessionUpdateEncoder.encode(
                model: "gpt-live-transcribe",
                sampleRate: 24000,
                languages: ["ko", "en"],
                keywords: [" Morph ", "morph", "SwiftUI", ""],
                prompt: "Korean English coding"
            )
        )
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(obj["type"] as? String, "session.update")
        let session = try XCTUnwrap(obj["session"] as? [String: Any])
        let audio = try XCTUnwrap(session["audio"] as? [String: Any])
        let input = try XCTUnwrap(audio["input"] as? [String: Any])
        XCTAssertTrue(input["turn_detection"] is NSNull)
        let transcription = try XCTUnwrap(input["transcription"] as? [String: Any])
        XCTAssertEqual(transcription["keywords"] as? [String], ["Morph", "SwiftUI"])
        XCTAssertEqual(transcription["prompt"] as? String, "Korean English coding")
    }

    // MARK: - VoiceDictationEditorSession (Live Editing + Hybrid Typing)

    func testEditorSessionInsertsAtCursorInMiddleOfExistingTextWithSmartSpacing() {
        let initial = "첫 줄\n\n셋째 줄"
        // Caret on the empty middle line (after "첫 줄\n")
        let caret = ("첫 줄\n" as NSString).length
        var session = VoiceDictationEditorSession(
            initialText: initial,
            selection: VoiceTextRange(location: caret, length: 0)
        )

        let p1 = session.apply(.delta(itemId: "item_1", delta: "둘째"))
        XCTAssertNil(p1.error)
        XCTAssertEqual(p1.patch?.fullText, "첫 줄\n둘째\n셋째 줄")
        XCTAssertEqual(session.documentText, "첫 줄\n둘째\n셋째 줄")
        XCTAssertTrue(session.didInsertSpeech)

        let p2 = session.apply(.completed(itemId: "item_1", transcript: "둘째 줄입니다."))
        XCTAssertEqual(p2.patch?.fullText, "첫 줄\n둘째 줄입니다.\n셋째 줄")
        // After completion locks the item, activeSpan becomes empty right after the finalized segment.
        XCTAssertEqual(session.activeSpan.length, 0)
        XCTAssertEqual(session.activeSpan.location, ("첫 줄\n둘째 줄입니다." as NSString).length)
    }

    func testEditorSessionReplacesSelectedRangeOnlyWhenSpeechArrivesAndRestoresOnCancelIfSilent() {
        let initial = "이 버그를 고쳐줘"
        let sel = VoiceTextRange(location: 2, length: 2) // "버그"
        var silent = VoiceDictationEditorSession(initialText: initial, selection: sel)
        XCTAssertNil(silent.cancelPatch())
        XCTAssertEqual(silent.documentText, initial)

        var replacing = VoiceDictationEditorSession(initialText: initial, selection: sel)
        let patch = replacing.apply(.delta(itemId: "item_1", delta: "성능 이슈")).patch
        XCTAssertEqual(patch?.fullText, "이 성능 이슈를 고쳐줘")
        // Canceling without manual edits restores exact original text.
        let cancel = replacing.cancelPatch()
        XCTAssertEqual(cancel?.fullText, initial)
        XCTAssertEqual(replacing.documentText, initial)
    }

    func testEditorSessionPreservesManualEditBeforeLiveSpan() {
        var session = VoiceDictationEditorSession(initialText: "기존 문장 ")
        _ = session.apply(.delta(itemId: "item_1", delta: "로그인 버그"))
        XCTAssertEqual(session.documentText, "기존 문장 로그인 버그")

        // User fixes "기존" -> "새로운" BEFORE the active dictation span while mic is still on.
        session.reconcileUserEdit(newText: "새로운 문장 로그인 버그")
        XCTAssertTrue(session.didManualEdit)

        // Next ASR delta must NOT revert "새로운" back to "기존"!
        let p2 = session.apply(.delta(itemId: "item_1", delta: " 고쳐줘"))
        XCTAssertEqual(p2.patch?.fullText, "새로운 문장 로그인 버그 고쳐줘")

        let p3 = session.apply(.completed(itemId: "item_1", transcript: "로그인 버그 고쳐줘."))
        XCTAssertEqual(p3.patch?.fullText, "새로운 문장 로그인 버그 고쳐줘.")
    }

    func testEditorSessionPreservesManualEditInsideLiveSpanAndAppendsLaterSpeech() {
        var session = VoiceDictationEditorSession(initialText: "")
        _ = session.apply(.delta(itemId: "item_1", delta: "그 애프터 코드 좀 봐줘"))
        XCTAssertEqual(session.documentText, "그 애프터 코드 좀 봐줘")

        // User manually corrects misrecognized "애프터" -> "어댑터" while microphone is STILL recording.
        session.reconcileUserEdit(newText: "그 어댑터 코드 좀 봐줘")

        // Subsequent ASR delta on the SAME item must append after user's text without reverting "어댑터".
        let p2 = session.apply(.delta(itemId: "item_1", delta: " 그리고 테스트도 돌려줘"))
        XCTAssertEqual(p2.patch?.fullText, "그 어댑터 코드 좀 봐줘 그리고 테스트도 돌려줘")

        // Final completion with punctuation polish on the earlier frozen part must keep "어댑터" intact!
        let p3 = session.apply(.completed(itemId: "item_1", transcript: "그, 애프터 코드 좀 봐줘. 그리고 테스트도 돌려줘."))
        XCTAssertEqual(p3.patch?.fullText, "그 어댑터 코드 좀 봐줘 그리고 테스트도 돌려줘.")
        XCTAssertTrue(session.documentText.contains("어댑터"))
        XCTAssertFalse(session.documentText.contains("애프터"))
    }

    func testEditorSessionAllowsHybridTypingBetweenLiveVoiceBurstsWhileMicStaysOn() {
        var session = VoiceDictationEditorSession(initialText: "먼저 ")
        _ = session.apply(.delta(itemId: "item_1", delta: "로그인 로직 확인해줘"))
        XCTAssertEqual(session.documentText, "먼저 로그인 로직 확인해줘")

        // User types a newline and a label right at the end while mic is still on.
        session.reconcileUserEdit(newText: "먼저 로그인 로직 확인해줘\n특히 ")

        // User speaks the next phrase -> should appear cleanly after "\n특히 ".
        let p2 = session.apply(.delta(itemId: "item_2", delta: "토큰 만료 처리 부분"))
        XCTAssertEqual(p2.patch?.fullText, "먼저 로그인 로직 확인해줘\n특히 토큰 만료 처리 부분")
    }

    func testEditorSessionSmartCancelKeepsManualEditsAndRemovesOnlyActiveUneditedSpeech() {
        var session = VoiceDictationEditorSession(initialText: "초안")
        _ = session.apply(.completed(itemId: "item_1", transcript: "첫 문장."))
        XCTAssertEqual(session.documentText, "초안 첫 문장.")

        // User edits manually, then speaks a second live fragment, then hits Cancel (×).
        session.reconcileUserEdit(newText: "수정한 초안 첫 문장.")
        _ = session.apply(.delta(itemId: "item_2", delta: "잡음 들어감"))
        XCTAssertEqual(session.documentText, "수정한 초안 첫 문장. 잡음 들어감")

        let cancel = session.cancelPatch()
        XCTAssertEqual(cancel?.fullText, "수정한 초안 첫 문장.")
        XCTAssertEqual(session.documentText, "수정한 초안 첫 문장.")
    }

    func testEditorSessionSmartSpacingAroundPunctuationAndWords() {
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "버그", before: "로그인", after: ""), " 버그")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "버그", before: "로그인 ", after: ""), "버그")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "버그", before: "로그인\n", after: ""), "버그")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "버그", before: "(", after: ")"), "버그")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "로그인", before: "", after: "버그"), "로그인 ")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: "입니다.", before: "테스트", after: ""), " 입니다.")
        XCTAssertEqual(VoiceDictationEditorSession.formattedInsertion(spoken: ", 그리고", before: "테스트", after: ""), ", 그리고")
    }

    func testVoiceDictationPromptBuilderIncludesRecentPrecedingContext() {
        let prompt = VoiceDictationPromptBuilder.build(
            basePrompt: "Korean and English coding dictation.",
            precedingText: "MorphVoiceDictator에서\nconfirm 로직을 "
        )
        XCTAssertTrue(prompt.contains("Korean and English coding dictation."))
        XCTAssertTrue(prompt.contains("MorphVoiceDictator에서 confirm 로직을"))
        XCTAssertLessThanOrEqual(prompt.count, 500)
    }

    func testVoiceInputHintInlinedIsIdempotentAndSkipsEmpty() {
        XCTAssertEqual(VoiceInputHint.inlined(into: "   "), "   ")
        let once = VoiceInputHint.inlined(into: "로그인 고쳐줘")
        XCTAssertTrue(once.hasPrefix("로그인 고쳐줘\n\n"))
        let twice = VoiceInputHint.inlined(into: once)
        XCTAssertEqual(once, twice)
    }

    func testCodeWorkspaceStateTakesVoiceInputCapability() {
        let snapshotWith = MorphCodeStateSnapshot(
            memberId: "aaron",
            projects: [],
            threads: [],
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: [],
            capabilities: ["quotes", VoiceInputHint.daemonCapability]
        )
        XCTAssertTrue(snapshotWith.takesVoiceInput)

        let snapshotWithout = MorphCodeStateSnapshot(
            memberId: "aaron",
            projects: [],
            threads: [],
            approvals: [],
            artifacts: [],
            plugins: [],
            accounts: [],
            capabilities: ["quotes"]
        )
        XCTAssertFalse(snapshotWithout.takesVoiceInput)
    }
}
