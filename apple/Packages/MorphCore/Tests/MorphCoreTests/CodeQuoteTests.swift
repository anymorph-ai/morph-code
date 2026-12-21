import XCTest
@testable import MorphCore

/// Records each request's path and JSON body and answers with a canned body.
private final class QuoteStubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var responses: [String: String] = [:]
    nonisolated(unsafe) static var requests: [(path: String, body: Data?)] = []

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "quotes.morph.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        var body = request.httpBody
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            stream.close()
            body = data
        }
        let path = request.url?.path ?? ""
        Self.requests.append((path, body))
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data((Self.responses[path] ?? "{}").utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Passages quoted from a conversation: how they are kept, sent, stored on a message, and saved with a draft.
final class CodeQuoteTests: XCTestCase {
    private let threadJSON = #"{"id":"t1","projectId":"p1","memberId":"aaron","title":"t","model":"m","provider":"codex","executionTarget":"local","status":"running","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#

    // MARK: Model

    func testSanitizedTrimsDropsBlankCapsCountAndLength() {
        let long = String(repeating: "가", count: CodeQuote.maxCharacters + 5)
        var quotes = [
            CodeQuote(text: "  first\r\nline \n"),
            CodeQuote(text: " \n\t "),
            CodeQuote(text: long),
        ]
        quotes += (0..<30).map { CodeQuote(text: "q\($0)") }
        let kept = CodeQuote.sanitized(quotes)
        XCTAssertEqual(kept.count, CodeQuote.maxCount)
        XCTAssertEqual(kept[0].text, "first\nline")
        XCTAssertEqual(kept[1].text.count, CodeQuote.maxCharacters + 1)
        XCTAssertTrue(kept[1].text.hasSuffix("…"))
        XCTAssertEqual(kept[2].text, "q0")
    }

    func testPreviewReadsWithoutMarkdownAndCuts() {
        let quote = CodeQuote(text: "### 제목\n- 첫 **줄**\n\n  - 둘째 줄 `code` [링크](https://a.com)\n> > 인용")
        XCTAssertEqual(quote.preview(), "제목 - 첫 줄 - 둘째 줄 code 링크 인용")
        XCTAssertEqual(CodeQuote(text: String(repeating: "a", count: 80)).preview(limit: 10), "aaaaaaaaaa…")
        XCTAssertEqual(String(quote.displayText.characters), "제목\n- 첫 줄\n\n  - 둘째 줄 code 링크\n인용")
        XCTAssertEqual(CodeQuote(text: "#hashtag").preview(), "#hashtag", "a hash without a space is not a heading")
    }

    /// A daemon without quotes gets them as Markdown block quotes ahead of the request.
    func testInlinedWritesBlockQuotesAheadOfTheRequest() {
        let quotes = [CodeQuote(text: "one\n\ntwo"), CodeQuote(text: "three")]
        XCTAssertEqual(CodeQuote.inlined(quotes, into: "왜 그런가요?"), "> one\n>\n> two\n\n> three\n\n왜 그런가요?")
        XCTAssertEqual(CodeQuote.inlined(quotes, into: "  "), "> one\n>\n> two\n\n> three")
        XCTAssertEqual(CodeQuote.inlined([], into: "plain"), "plain")
    }

    /// The daemon stores quotes as `quote` blocks on the member's message, and inside a `user_input` block for a
    /// message sent into a running turn.
    func testQuoteBlocksDecodeIntoQuotes() throws {
        let json = #"""
        {"id":"m1","threadId":"t1","role":"user","content":"이게 왜죠?","createdAt":"x","blocks":[
          {"id":"blk-uquote-0","kind":"quote","content":"첫 인용","sourceMessageId":"m0","sourceKind":"answer","status":"ok"},
          {"id":"blk-uquote-1","kind":"quote","content":"  ","status":"ok"},
          {"id":"img-1","kind":"image","imageUrl":"/x.png","status":"ok"}
        ]}
        """#
        let message = try JSONDecoder().decode(CodeMessage.self, from: Data(json.utf8))
        XCTAssertEqual(message.quotes, [CodeQuote(id: "blk-uquote-0", text: "첫 인용", sourceMessageId: "m0", sourceKind: "answer")])

        let input = #"{"id":"u1","kind":"user_input","content":"","status":"ok","quotes":[{"id":"q1","kind":"quote","content":"passage","status":"ok"}]}"#
        let block = try JSONDecoder().decode(CodeTurnBlock.self, from: Data(input.utf8))
        XCTAssertEqual(block.quotedPassages.map(\.text), ["passage"])
        XCTAssertTrue(block.isUserInputShown, "a quote alone is a message")

        let roundTrip = try JSONDecoder().decode(CodeTurnBlock.self, from: JSONEncoder().encode(block))
        XCTAssertEqual(roundTrip, block)
    }

    func testPendingInputCarriesItsQuotes() {
        var timeline = CodeLiveTimeline()
        timeline.addPendingInput(id: "p1", content: "", quotes: [CodeQuote(id: "q", text: "passage", sourceMessageId: "m0", sourceKind: "note")])
        let input = timeline.entries.first
        XCTAssertEqual(input?.quotedPassages.first?.sourceKind, "note")
        XCTAssertEqual(input?.isUserInputShown, true)
    }

    func testStateSnapshotReportsQuoteCapability() throws {
        let json = #"{"memberId":"aaron","projects":[],"threads":[],"approvals":[],"artifacts":[],"plugins":[],"accounts":[],"capabilities":["approvals","quotes"]}"#
        let snapshot = try JSONDecoder().decode(MorphCodeStateSnapshot.self, from: Data(json.utf8))
        XCTAssertTrue(snapshot.takesQuotes)
        let older = MorphCodeStateSnapshot(memberId: "aaron", projects: [], threads: [], approvals: [], artifacts: [], plugins: [], accounts: [])
        XCTAssertFalse(older.takesQuotes)
    }

    // MARK: Transport

    override func setUp() {
        super.setUp()
        URLProtocol.registerClass(QuoteStubURLProtocol.self)
        QuoteStubURLProtocol.responses = [:]
        QuoteStubURLProtocol.requests = []
    }

    override func tearDown() {
        URLProtocol.unregisterClass(QuoteStubURLProtocol.self)
        super.tearDown()
    }

    private var transport: URLSessionMorphTransport {
        URLSessionMorphTransport(baseURL: URL(string: "https://quotes.morph.test")!, token: "t", memberId: "aaron")
    }

    private func lastBody() throws -> [String: Any] {
        let data = try XCTUnwrap(QuoteStubURLProtocol.requests.last?.body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private var userMessageJSON: String {
        #"{"id":"m2","threadId":"t1","role":"user","content":"why","createdAt":"x"}"#
    }

    func testSendFollowUpAndRewindCarryQuotes() async throws {
        let quotes = [
            CodeQuote(text: " passage one \n", sourceMessageId: "m0", sourceKind: "answer"),
            CodeQuote(text: "   "),
        ]
        QuoteStubURLProtocol.responses["/v1/code/threads/t1/messages"] = #"{"thread":\#(threadJSON),"userMessage":\#(userMessageJSON)}"#
        _ = try await transport.sendCodeMessage(
            threadId: "t1", prompt: "why", quotes: quotes, images: nil,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        var body = try lastBody()
        XCTAssertEqual(body["prompt"] as? String, "why")
        let sent = try XCTUnwrap(body["quotes"] as? [[String: Any]])
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0]["text"] as? String, "passage one")
        XCTAssertEqual(sent[0]["sourceMessageId"] as? String, "m0")
        XCTAssertEqual(sent[0]["sourceKind"] as? String, "answer")

        QuoteStubURLProtocol.responses["/v1/code/threads/t1/steer"] = #"{"steered":true}"#
        _ = try await transport.sendCodeFollowUp(
            threadId: "t1", mode: .steer, prompt: "and this?", quotes: quotes, images: nil,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        body = try lastBody()
        XCTAssertEqual(QuoteStubURLProtocol.requests.last?.path, "/v1/code/threads/t1/steer")
        XCTAssertEqual((body["quotes"] as? [[String: Any]])?.first?["text"] as? String, "passage one")

        QuoteStubURLProtocol.responses["/v1/code/threads/t1/rewind"] = #"{"thread":\#(threadJSON),"userMessage":\#(userMessageJSON)}"#
        _ = try await transport.rewindCodeThread(
            threadId: "t1", messageId: "m1", prompt: "again", quotes: quotes, restoreFiles: false,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        body = try lastBody()
        XCTAssertEqual(body["messageId"] as? String, "m1")
        XCTAssertEqual((body["quotes"] as? [[String: Any]])?.count, 1)

        // Without quotes the field is left out, as for a daemon that predates it.
        _ = try await transport.sendCodeMessage(
            threadId: "t1", prompt: "plain", images: nil,
            model: nil, executionTarget: nil, accessMode: nil, reasoningEffort: nil
        )
        XCTAssertNil(try lastBody()["quotes"])
    }

    func testQueuedPromptKeepsItsQuotes() throws {
        let json = #"{"id":"q1","prompt":"later","quotes":[{"text":"passage","sourceMessageId":"m0"}],"createdAt":"x"}"#
        let item = try JSONDecoder().decode(CodeQueuedPrompt.self, from: Data(json.utf8))
        XCTAssertEqual(item.quotes?.first?.text, "passage")
        XCTAssertEqual(item.quotes?.first?.sourceMessageId, "m0")
    }

    // MARK: Drafts

    func testDraftQuotesSurviveReopenAndClear() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("morph-quotes-\(UUID().uuidString).sqlite3").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let key = CodeComposerDraftKey.thread("t1")
        let quotes = [CodeQuote(id: "a", text: "첫 인용", sourceMessageId: "m0", sourceKind: "answer"), CodeQuote(id: "b", text: "second")]
        do {
            let store = try LocalStore(path: path)
            try store.saveCodeDraftQuotes(key: key, quotes: quotes)
        }
        do {
            let store = try LocalStore(path: path)
            XCTAssertEqual(try store.loadAllCodeDraftQuotes()[key], quotes)
            try store.saveCodeDraftQuotes(key: key, quotes: [])
            XCTAssertNil(try store.loadAllCodeDraftQuotes()[key])
        }
    }

    /// The workspace cache keeps what the daemon takes, so a relaunch read from disk still sends quotes as quotes.
    func testCachedWorkspaceKeepsCapabilities() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("morph-caps-\(UUID().uuidString).sqlite3").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        do {
            let store = try LocalStore(path: path)
            try store.cacheCodeState(MorphCodeStateSnapshot(
                memberId: "aaron", projects: [], threads: [], approvals: [], artifacts: [], plugins: [], accounts: [],
                capabilities: ["steer", "quotes"]
            ))
        }
        let restored = try XCTUnwrap(try LocalStore(path: path).cachedCodeState())
        XCTAssertEqual(restored.capabilities, ["steer", "quotes"])
        XCTAssertTrue(restored.takesQuotes)
    }

    func testDraftWithOnlyQuotesIsNotEmpty() {
        XCTAssertFalse(CodeComposerDraft(quotes: [CodeQuote(text: "x")]).isEmpty)
        XCTAssertTrue(CodeComposerDraft().isEmpty)
    }

    // MARK: Side Chat Quote Policy

    func testSideChatQuoteTargetReusesOnlyWhenSideChatTabIsActivelyShown() {
        let sideTab = CodeInspectorTab.sideChat("s1", id: "tab-side-1")
        let unboundSideTab = CodeInspectorTab.sideChat(nil, id: "tab-side-2")

        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: true, activeTab: sideTab),
            .activeSideChatTab(tabId: "tab-side-1")
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: true, activeTab: unboundSideTab),
            .activeSideChatTab(tabId: "tab-side-2")
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: false, activeTab: sideTab),
            .newSideChat,
            "hidden inspector must start a new side chat even if its last active tab was a side chat"
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: true, activeTab: nil),
            .newSideChat,
            "empty inspector launcher must start a new side chat"
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: false, activeTab: nil),
            .newSideChat
        )

        let fileRef = CodeInspectorFileRef(
            fileId: "f1", name: "a.swift", path: "a.swift", source: "a.swift",
            projectId: "p1", threadId: "t1", isLocal: true
        )
        let otherTabs: [CodeInspectorTab] = [
            .changes(),
            .files(),
            .terminal(ordinal: 1),
            .browser(url: "https://example.com", ordinal: 1),
            .file(fileRef, preview: false),
        ]
        for tab in otherTabs {
            XCTAssertEqual(
                CodeSideChatQuotePolicy.resolveTarget(isInspectorPresented: true, activeTab: tab),
                .newSideChat,
                "active \(tab.kind) tab must open a new side chat instead of reusing a hidden side chat tab"
            )
        }
    }

    func testSideChatQuoteBarSegmentsAndEligibility() {
        XCTAssertTrue(CodeSideChatQuotePolicy.supportsAskInSideChat(threadIsSideChat: false))
        XCTAssertFalse(CodeSideChatQuotePolicy.supportsAskInSideChat(threadIsSideChat: true))

        XCTAssertEqual(
            CodeSideChatQuotePolicy.floatingBarSegments(canQuote: true, canAskInSideChat: true),
            [.quote, .sideChat]
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.floatingBarSegments(canQuote: true, canAskInSideChat: false),
            [.quote]
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.floatingBarSegments(canQuote: false, canAskInSideChat: true),
            [.sideChat]
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.floatingBarSegments(canQuote: false, canAskInSideChat: false),
            []
        )
    }

    func testSideChatReuseSkipsUnaskedChatsWithUnsentDraftOrQuotes() {
        XCTAssertTrue(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: true, isRunning: false, hasMessages: false, hasDraft: false, matchesParentConfig: true
            )
        )
        XCTAssertFalse(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: true, isRunning: false, hasMessages: false, hasDraft: true, matchesParentConfig: true
            ),
            "an unasked side chat that already holds a draft or quote must not be reused as blank"
        )
        XCTAssertFalse(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: true, isRunning: false, hasMessages: true, hasDraft: false, matchesParentConfig: true
            )
        )
        XCTAssertFalse(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: true, isRunning: true, hasMessages: false, hasDraft: false, matchesParentConfig: true
            )
        )
        XCTAssertFalse(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: false, isRunning: false, hasMessages: false, hasDraft: false, matchesParentConfig: true
            )
        )
        XCTAssertFalse(
            CodeSideChatQuotePolicy.canReuseEmptyUnaskedSideChat(
                isUnasked: true, isRunning: false, hasMessages: false, hasDraft: false, matchesParentConfig: false
            )
        )
    }

    func testQuoteJumpFallsBackToParentThreadForSideChatQuotes() {
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveJumpThreadId(
                currentThreadId: "s1", parentThreadId: "t1",
                hasMessageInCurrent: true, hasMessageInParent: true
            ),
            "s1"
        )
        XCTAssertEqual(
            CodeSideChatQuotePolicy.resolveJumpThreadId(
                currentThreadId: "s1", parentThreadId: "t1",
                hasMessageInCurrent: false, hasMessageInParent: true
            ),
            "t1"
        )
        XCTAssertNil(
            CodeSideChatQuotePolicy.resolveJumpThreadId(
                currentThreadId: "s1", parentThreadId: "t1",
                hasMessageInCurrent: false, hasMessageInParent: false
            )
        )
        XCTAssertNil(
            CodeSideChatQuotePolicy.resolveJumpThreadId(
                currentThreadId: "t1", parentThreadId: nil,
                hasMessageInCurrent: false, hasMessageInParent: false
            )
        )
    }

    func testQuoteLocationHintsRoundTripThroughWireAndTurnBlock() throws {
        let quote = CodeQuote(
            id: "q-loc",
            text: "confirm deploy",
            sourceMessageId: "cmsg-1",
            sourceKind: CodeQuote.SourceKind.note,
            sourceBlockId: "blk-note-1",
            sourceSegmentId: 2,
            sourceUtf16Start: 14,
            sourceUtf16Length: 14
        )
        XCTAssertEqual(quote.sourceUTF16Range, 14..<28)

        let wireData = try JSONEncoder().encode(quote.wire)
        let decodedWire = try JSONDecoder().decode(CodeQuote.Wire.self, from: wireData)
        XCTAssertEqual(decodedWire, quote.wire)
        XCTAssertEqual(decodedWire.sourceBlockId, "blk-note-1")
        XCTAssertEqual(decodedWire.sourceSegmentId, 2)
        XCTAssertEqual(decodedWire.sourceUtf16Start, 14)
        XCTAssertEqual(decodedWire.sourceUtf16Length, 14)

        let block = CodeTurnBlock(
            id: "blk-uquote-0",
            kind: "quote",
            content: quote.text,
            status: "ok",
            sourceMessageId: quote.sourceMessageId,
            sourceKind: quote.sourceKind,
            sourceBlockId: quote.sourceBlockId,
            sourceSegmentId: quote.sourceSegmentId,
            sourceUtf16Start: quote.sourceUtf16Start,
            sourceUtf16Length: quote.sourceUtf16Length
        )
        let blockData = try JSONEncoder().encode(block)
        let decodedBlock = try JSONDecoder().decode(CodeTurnBlock.self, from: blockData)
        let restored = try XCTUnwrap(CodeQuote(block: decodedBlock))
        XCTAssertEqual(restored.sourceBlockId, "blk-note-1")
        XCTAssertEqual(restored.sourceSegmentId, 2)
        XCTAssertEqual(restored.sourceUTF16Range, 14..<28)
    }
}
