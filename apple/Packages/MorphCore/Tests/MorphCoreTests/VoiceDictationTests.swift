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
        cache.store(session, forServerKey: "https://morph.example.com|dev")

        XCTAssertEqual(cache.validSession(forServerKey: "https://morph.example.com|dev", now: 5_000), session)
        XCTAssertNil(cache.validSession(forServerKey: "https://other.server|aaron", now: 5_000))
        // Within 300s expiry safety margin -> expired
        XCTAssertNil(cache.validSession(forServerKey: "https://morph.example.com|dev", now: 9_800))

        cache.invalidate()
        XCTAssertNil(cache.validSession(forServerKey: "https://morph.example.com|dev", now: 5_000))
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
}
