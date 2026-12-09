import Foundation
import XCTest
@testable import MorphCore

final class CodeTurnSummaryTests: XCTestCase {
    override func invokeTest() {
        MorphLocalization.withLanguage(.en) { super.invokeTest() }
    }

    func testStepSummaryCountsFilesCommandsAndFailures() {
        let steps = [
            CodeTurnBlock(id: "r1", kind: "tool_call", toolKind: "read", filePath: "/repo/a.go"),
            CodeTurnBlock(id: "r2", kind: "tool_call", toolKind: "read", filePath: "/repo/a.go"),
            CodeTurnBlock(id: "r3", kind: "terminal", toolKind: "read", command: "sed -n 1,80p b.go", filePath: "/repo/b.go"),
            CodeTurnBlock(id: "s1", kind: "tool_call", title: "TODO", toolKind: "search"),
            CodeTurnBlock(id: "s2", kind: "tool_call", title: "FIXME", toolKind: "search"),
            // Stored before steps carried a category: a command still counts as a command.
            CodeTurnBlock(id: "c1", kind: "terminal", command: "go test ./...", exitCode: 1),
            CodeTurnBlock(id: "e1", kind: "tool_call", title: "Edited x.go", status: "ok", toolKind: "edit", filePath: "/repo/x.go"),
        ]
        XCTAssertEqual(
            CodeTurnSummary.stepSummary(steps),
            "Read 2 files · 2 searches · Ran 1 command · Edited 1 file · 1 failed"
        )
        XCTAssertEqual(steps[2].stepDetail, "b.go")
        XCTAssertEqual(steps[5].stepDetail, "go test ./...")
    }

    func testWorkItemsGroupStepsBetweenNotesAndLeaveOutTheAnswerAndCards() {
        let entries = [
            CodeTurnBlock(id: "seg-1", kind: "thinking", content: "**Reading the repo**"),
            CodeTurnBlock(id: "seg-2", kind: "text", content: "테스트부터 확인하겠습니다."),
            CodeTurnBlock(id: "blk-1", kind: "terminal", status: "ok", toolKind: "execute", command: "go test ./..."),
            CodeTurnBlock(id: "seg-think-mid", kind: "thinking", content: "**Checking server.go next**"),
            CodeTurnBlock(id: "blk-2", kind: "tool_call", status: "ok", toolKind: "read", filePath: "server.go"),
            CodeTurnBlock(id: "seg-3", kind: "text", content: "  "),
            CodeTurnBlock(id: "blk-diff", kind: "diff", diff: "@@ -1 +1 @@"),
            CodeTurnBlock(id: "blk-apr-1", kind: "local_approval", title: "Run tests", status: "allow_once"),
            CodeTurnBlock(id: "blk-apr-2", kind: "local_approval", title: "Send", status: "pending"),
            CodeTurnBlock(id: "blk-text", kind: "text", content: "모든 테스트가 통과했습니다."),
            CodeTurnBlock(id: "blk-img", kind: "image", filePath: "chart.png"),
        ]
        let items = CodeTurnSummary.workItems(entries, answer: "모든 테스트가 통과했습니다.\n")
        XCTAssertEqual(items.map(\.id), ["seg-2", "steps-blk-1", "blk-apr-1"])
        guard case .steps(let steps) = items[1] else {
            return XCTFail("expected the command and the read in one group across thinking")
        }
        XCTAssertEqual(steps.map(\.id), ["blk-1", "blk-2"])
    }

    func testActivityFollowsTheLatestEntry() {
        XCTAssertEqual(CodeTurnSummary.activity([], approval: nil), "Working..")

        let running = CodeTurnBlock(id: "blk-1", kind: "terminal", status: "running", toolKind: "execute", command: "go test ./...")
        XCTAssertEqual(CodeTurnSummary.activity([running], approval: nil), "Running · go test ./...")

        var finished = running
        finished.status = "ok"
        XCTAssertEqual(CodeTurnSummary.activity([finished], approval: nil), "Thinking..")

        let thinking = CodeTurnBlock(id: "seg-1", kind: "thinking", content: "**Inspecting routes**\n\nLooking at the server.")
        XCTAssertEqual(CodeTurnSummary.activity([finished, thinking], approval: nil), "Inspecting routes")

        let note = CodeTurnBlock(id: "seg-2", kind: "text", content: "결과를")
        XCTAssertEqual(CodeTurnSummary.activity([thinking, note], approval: nil), "Writing response..")

        let approval = CodeApproval(
            id: "apr-1", threadId: "t1", projectId: "p1", memberId: "aaron", target: .cloud, actionKind: "tool_command",
            title: "python3 -m unittest", summary: "", payload: "", allowThreadAllowed: true, status: "pending",
            decidedBy: nil, decidedAt: nil, createdAt: "2026-11-28T10:00:00Z"
        )
        XCTAssertEqual(CodeTurnSummary.activity([running], approval: approval), "Waiting for approval · python3 -m unittest")
    }

    func testThinkingTitleTakesTheLatestBoldLineOrTheFirstLine() {
        XCTAssertEqual(CodeTurnSummary.thinkingTitle("**Planning**\n\nFirst.\n\n**Running tests**\n\nNow."), "Running tests")
        // Plain prose reasoning: its first line names the thought.
        XCTAssertEqual(
            CodeTurnSummary.thinkingTitle("Initial run of the **test suite** shows a failure.\nThe add function subtracts."),
            "Initial run of the test suite shows a failure."
        )
        let long = String(repeating: "가", count: 100)
        XCTAssertEqual(CodeTurnSummary.thinkingTitle(long), String(repeating: "가", count: 80) + "…")
        XCTAssertNil(CodeTurnSummary.thinkingTitle(" \n  "))
    }

    func testDurationAndClockLabels() {
        XCTAssertEqual(CodeTurnSummary.durationLabel(seconds: 42), "42s")
        XCTAssertEqual(CodeTurnSummary.durationLabel(seconds: 83), "1m 23s")
        XCTAssertEqual(CodeTurnSummary.durationLabel(seconds: 120), "2m")
        XCTAssertEqual(CodeTurnSummary.durationLabel(seconds: 3725), "1h 2m")
        XCTAssertEqual(CodeTurnSummary.clockLabel(seconds: 42), "0:42")
        XCTAssertEqual(CodeTurnSummary.clockLabel(seconds: 3725), "1:02:05")
    }

    func testLiveTimelineRebuildsTheServerOrderFromAStream() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        try timeline.apply(event(#"{"type":"snapshot","threadId":"t1","message":{"id":"live-t1","threadId":"t1","role":"assistant","content":"","createdAt":"2026-11-28T10:00:00Z","blocks":[{"id":"seg-1","kind":"text","content":"테스트를 ","status":"running"}]},"timestamp":"x"}"#))
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"실행합니다.","block":{"id":"seg-1","kind":"text"},"timestamp":"x"}"#))
        try timeline.apply(event(#"{"type":"terminal","threadId":"t1","block":{"id":"blk-1","kind":"terminal","command":"go test ./...","status":"running","toolKind":"execute"},"timestamp":"x"}"#))
        try timeline.apply(event(#"{"type":"terminal","threadId":"t1","block":{"id":"blk-1","kind":"terminal","command":"go test ./...","stdout":"PASS","status":"ok","toolKind":"execute"},"timestamp":"x"}"#))
        try timeline.apply(event(#"{"type":"approval_required","threadId":"t1","block":{"id":"blk-apr-a1","kind":"local_approval","title":"rm -rf build","status":"pending"},"approval":{"id":"a1","threadId":"t1","projectId":"p1","memberId":"aaron","target":"cloud","actionKind":"tool_command","title":"rm -rf build","summary":"","payload":"","allowThreadAllowed":true,"status":"pending","createdAt":"x"},"timestamp":"x"}"#))
        XCTAssertEqual(timeline.approval?.id, "a1")
        try timeline.apply(event(#"{"type":"approval_decided","threadId":"t1","block":{"id":"blk-apr-a1","kind":"local_approval","title":"rm -rf build","status":"allow_once"},"approval":{"id":"a1","threadId":"t1","projectId":"p1","memberId":"aaron","target":"cloud","actionKind":"tool_command","title":"rm -rf build","summary":"","payload":"","allowThreadAllowed":true,"status":"allow_once","createdAt":"x"},"timestamp":"x"}"#))
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"통과했습니다.","block":{"id":"seg-2","kind":"text"},"timestamp":"x"}"#))

        XCTAssertNil(timeline.approval)
        XCTAssertEqual(timeline.entries.map(\.id), ["seg-1", "blk-1", "blk-apr-a1", "seg-2"])
        XCTAssertEqual(timeline.entries[0].content, "테스트를 실행합니다.")
        XCTAssertEqual(timeline.entries[1].stdout, "PASS")
        XCTAssertEqual(timeline.entries[2].status, "allow_once")
        XCTAssertEqual(timeline.entries[3].content, "통과했습니다.")
    }

    func testDoneEventCarriesTheStoredReplyAndThread() throws {
        let json = #"{"type":"done","threadId":"t1","messageId":"m2","message":{"id":"m2","threadId":"t1","role":"assistant","content":"Done","createdAt":"2026-11-28T10:01:23Z"},"thread":{"id":"t1","projectId":"p1","memberId":"local","title":"Test","model":"claude/claude-sonnet-5-5","provider":"claude","executionTarget":"local","status":"idle","unreadCount":1,"createdAt":"x","updatedAt":"y"},"timestamp":"x"}"#
        let done = try JSONDecoder().decode(CodeStreamEvent.self, from: Data(json.utf8))
        XCTAssertEqual(done.message?.content, "Done")
        XCTAssertEqual(done.thread?.unreadCount, 1)

        // A background send answers before the reply exists.
        let accepted = #"{"thread":{"id":"t1","projectId":"p1","memberId":"local","title":"Test","model":"m","provider":"claude","executionTarget":"local","status":"running","unreadCount":0,"createdAt":"x","updatedAt":"y"},"userMessage":{"id":"m1","threadId":"t1","role":"user","content":"Run tests","createdAt":"x"}}"#
        let response = try JSONDecoder().decode(CodeSendMessageResponse.self, from: Data(accepted.utf8))
        XCTAssertNil(response.reply)
        XCTAssertEqual(response.userMessage.content, "Run tests")
    }

    func testSteeredInputStaysInTheWorkLogWhereItArrived() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"npm으로 설치합니다.","block":{"id":"seg-1","kind":"text"}}"#))
        try timeline.apply(event(#"{"type":"user_input","threadId":"t1","block":{"id":"blk-usr-1","kind":"user_input","content":"pnpm으로 해 줘","status":"ok"}}"#))
        XCTAssertEqual(CodeTurnSummary.activity(timeline.entries, approval: nil), "Applying follow-up..")
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"pnpm으로 바꿨습니다.","block":{"id":"seg-2","kind":"text"}}"#))

        XCTAssertEqual(timeline.entries.map(\.id), ["seg-1", "blk-usr-1", "seg-2"])
        let items = CodeTurnSummary.workItems(timeline.entries, answer: "pnpm으로 바꿨습니다.")
        XCTAssertEqual(items.map(\.id), ["seg-1", "blk-usr-1"])
        guard case .userInput(let input) = items[1] else {
            return XCTFail("expected the steered message in the work log")
        }
        XCTAssertEqual(input.content, "pnpm으로 해 줘")
    }

    func testSentInputShowsAtOnceUntilTheServerEchoesIt() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"npm으로 설치합니다.","block":{"id":"seg-1","kind":"text"}}"#))
        timeline.addPendingInput(id: "pending-1", content: "pnpm으로 해 줘")

        // The input shows before the server answers, as the turn's latest entry.
        XCTAssertEqual(timeline.entries.map(\.id), ["seg-1", "pending-1"])
        XCTAssertEqual(timeline.entries.last?.kind, "user_input")
        XCTAssertEqual(CodeTurnSummary.activity(timeline.entries, approval: nil), "Applying follow-up..")

        // The server's echo takes its place, so it shows once.
        try timeline.apply(event(#"{"type":"user_input","threadId":"t1","block":{"id":"blk-usr-1","kind":"user_input","content":"pnpm으로 해 줘","status":"ok"}}"#))
        XCTAssertEqual(timeline.entries.map(\.id), ["seg-1", "blk-usr-1"])
    }

    func testPendingInputLeavesWhenSendFailsOrASnapshotCarriesIt() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        timeline.addPendingInput(id: "pending-1", content: "첫 지시")
        timeline.addPendingInput(id: "pending-2", content: "둘째 지시")
        timeline.removePendingInput(id: "pending-1")
        XCTAssertEqual(timeline.entries.map(\.id), ["pending-2"])

        // A reconnect's snapshot that already holds the input replaces it too.
        try timeline.apply(event(#"{"type":"snapshot","threadId":"t1","message":{"id":"live-t1","threadId":"t1","role":"assistant","content":"","createdAt":"x","blocks":[{"id":"blk-usr-2","kind":"user_input","content":"둘째 지시","status":"ok"}]}}"#))
        XCTAssertEqual(timeline.entries.map(\.id), ["blk-usr-2"])
    }

    func testSteeredInputKeepsItsImagesAndTheTextBeforeIt() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        try timeline.apply(event(#"{"type":"tool_call","threadId":"t1","block":{"id":"tc-1","kind":"tool_call","toolName":"Read","toolKind":"read","status":"ok"}}"#))
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"등록은 돼 있지만 적용되지 않았습니다.","block":{"id":"seg-1","kind":"text"}}"#))
        try timeline.apply(event(#"{"type":"user_input","threadId":"t1","block":{"id":"blk-usr-1","kind":"user_input","content":"","status":"ok","images":[{"id":"blk-uimg-0","kind":"artifact","artifactKind":"image","imageUrl":"/v1/code/artifacts/a1/content","title":"shot.png"}]}}"#))

        let input = try XCTUnwrap(timeline.entries.last)
        XCTAssertEqual(input.images?.first?.imageUrl, "/v1/code/artifacts/a1/content")
        XCTAssertTrue(input.isUserInputShown, "a picture alone is a message")
        XCTAssertEqual(CodeTurnSummary.workItems(timeline.entries).last?.id, "blk-usr-1")

        let split = CodeTurnSummary.steeredConversation(timeline.entries)
        XCTAssertEqual(split.shown.map(\.id), ["seg-1", "blk-usr-1"])
        XCTAssertEqual(split.rest.map(\.id), ["tc-1"])
    }

    func testQueueAndRevertRecordsDecodeAndOlderPayloadsStillDo() throws {
        let decoder = JSONDecoder()
        let older = #"{"id":"t1","projectId":"p1","memberId":"local","title":"Test","model":"m","provider":"claude","executionTarget":"local","status":"idle","unreadCount":0,"createdAt":"x","updatedAt":"y"}"#
        XCTAssertNil(try decoder.decode(CodeThread.self, from: Data(older.utf8)).queue)

        // A turn whose queue started its next request ends with the thread already running that request.
        let done = #"{"type":"done","threadId":"t1","thread":{"id":"t1","projectId":"p1","memberId":"local","title":"Test","model":"m","provider":"claude","executionTarget":"local","status":"running","unreadCount":1,"queue":[{"id":"cq-2","prompt":"Next task","images":[{"path":"/tmp/a.png"}],"model":"claude/claude-sonnet-5-5","createdAt":"z"}],"createdAt":"x","updatedAt":"y"}}"#
        let event = try decoder.decode(CodeStreamEvent.self, from: Data(done.utf8))
        XCTAssertEqual(event.thread?.status, "running")
        XCTAssertEqual(event.thread?.queue?.map(\.prompt), ["Next task"])
        XCTAssertEqual(event.thread?.queue?.first?.images?.count, 1)

        let note = #"{"id":"m3","threadId":"t1","role":"system","content":"파일 1개의 변경을 되돌렸습니다.","checkpointId":"ckp-2","fileChanges":[{"path":"a.txt","status":"M","additions":1,"deletions":1}],"revertOf":"m2","createdAt":"x"}"#
        let message = try decoder.decode(CodeMessage.self, from: Data(note.utf8))
        XCTAssertEqual(message.checkpointId, "ckp-2")
        XCTAssertEqual(message.fileChanges?.map(\.path), ["a.txt"])
        XCTAssertEqual(message.revertOf, "m2")
    }

    func testSubagentAndInternalToolNamesAreHumanized() {
        let legacySubagent = CodeTurnBlock(
            id: "a1",
            kind: "tool_call",
            title: "Run invoke_subagent",
            status: "running",
            toolName: "invoke_subagent",
            toolKind: "other"
        )
        XCTAssertEqual(CodeStepKind(block: legacySubagent), .agent)
        XCTAssertEqual(legacySubagent.stepDetail, "")
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [legacySubagent], approval: nil),
            "Running subagent.."
        )

        let namedSubagent = CodeTurnBlock(
            id: "a2",
            kind: "tool_call",
            title: "보안·구조 감사",
            status: "running",
            toolName: "invoke_subagent",
            toolKind: "agent"
        )
        XCTAssertEqual(namedSubagent.stepDetail, "보안·구조 감사")
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [namedSubagent], approval: nil),
            "Running subagent · 보안·구조 감사"
        )
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [legacySubagent, namedSubagent], approval: nil),
            "Running 2 subagents.."
        )

        let browserSubagent = CodeTurnBlock(
            id: "b1",
            kind: "tool_call",
            title: "Run browser_subagent",
            status: "running",
            toolName: "browser_subagent",
            toolKind: "other"
        )
        XCTAssertEqual(CodeStepKind(block: browserSubagent), .browser)
        XCTAssertEqual(browserSubagent.stepDetail, "")
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [browserSubagent], approval: nil),
            "Using browser.."
        )

        let planTool = CodeTurnBlock(
            id: "p1",
            kind: "tool_call",
            title: "Run update_steps",
            status: "ok",
            toolName: "update_steps",
            toolKind: "other"
        )
        XCTAssertEqual(planTool.stepDetail, "Update plan")

        let mcpTool = CodeTurnBlock(
            id: "m1",
            kind: "tool_call",
            title: "mcp__linear__create_issue",
            status: "ok",
            toolName: "mcp__linear__create_issue",
            toolKind: "other"
        )
        XCTAssertEqual(mcpTool.stepDetail, "linear · create issue")

        XCTAssertEqual(
            CodeTurnSummary.stepSummary([legacySubagent, namedSubagent]),
            "2 subagents"
        )

        var doneAgent = namedSubagent
        doneAgent.status = "ok"
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [doneAgent], approval: nil),
            "Working.."
        )
        XCTAssertEqual(
            CodeTurnSummary.liveStatus(entries: [namedSubagent], approval: nil, isCancelling: true),
            "Stopping.."
        )
    }

    func testProviderStepsNameTheirServiceForTheLogo() throws {
        let json = #"{"id":"blk-1","kind":"tool_call","toolName":"mcp__morph-web__web_search","toolKind":"web","toolProvider":"github","title":"GitHub API pricing","status":"running"}"#
        let search = try JSONDecoder().decode(CodeTurnBlock.self, from: Data(json.utf8))
        XCTAssertEqual(search.toolProvider, "github")
        let read = CodeTurnBlock(id: "blk-0", kind: "tool_call", status: "ok", toolKind: "read", filePath: "a.go")
        let nativeWeb = CodeTurnBlock(id: "blk-2", kind: "tool_call", status: "running", toolName: "WebSearch", toolKind: "web")

        XCTAssertEqual(CodeTurnSummary.liveProvider(entries: [read, search], approval: nil), "github")
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [read, search], approval: nil), "Searching web · GitHub API pricing")
        XCTAssertNil(CodeTurnSummary.liveProvider(entries: [search, nativeWeb], approval: nil))
        XCTAssertNil(CodeTurnSummary.liveProvider(entries: [read], approval: nil))
        XCTAssertNil(CodeTurnSummary.liveProvider(entries: [search], approval: nil, isCancelling: true))
        let approval = CodeApproval(id: "a", threadId: "t", projectId: "p", memberId: "local", target: .local, actionKind: "execute", title: "Run tests", summary: "", payload: "", allowThreadAllowed: false, status: "pending", decidedBy: nil, decidedAt: nil, createdAt: "2026-12-01T00:00:00Z")
        XCTAssertNil(CodeTurnSummary.liveProvider(entries: [search], approval: approval))

        let scrape = CodeTurnBlock(id: "blk-3", kind: "tool_call", status: "ok", toolKind: "web", toolProvider: "github")
        XCTAssertEqual(CodeTurnSummary.providers([read, search, nativeWeb, scrape]), ["github"])
        XCTAssertEqual(CodeTurnSummary.providers([read, nativeWeb]), [])
    }

    func testCompactionMarkersTimelineAndLabels() throws {
        let decoder = JSONDecoder()

        // Structured compaction message + token delta decode and identify as compaction markers.
        let structuredJSON = #"{"id":"m-cmp","threadId":"t1","role":"system","content":"컨텍스트 압축됨","compaction":{"trigger":"auto","native":true,"preTokens":182400,"postTokens":31200},"createdAt":"2026-12-03T00:00:00Z"}"#
        let structuredMsg = try decoder.decode(CodeMessage.self, from: Data(structuredJSON.utf8))
        XCTAssertTrue(structuredMsg.isCompactionMarker)
        XCTAssertEqual(structuredMsg.compaction?.trigger, "auto")
        XCTAssertEqual(CodeTurnSummary.compactionLabel(for: structuredMsg.compaction), "Context compacted · 182k → 31k")

        // Legacy fallback summary notes and native notes also identify as compaction markers (never shown as raw prose).
        let legacySummary = CodeMessage(id: "m-leg1", threadId: "t1", role: "system", content: "[대화 요약]\n## 요청\n- 로그인 추가", createdAt: "x")
        let legacyNative = CodeMessage(id: "m-leg2", threadId: "t1", role: "system", content: "대화 컨텍스트를 압축했습니다.", createdAt: "x")
        let revertNote = CodeMessage(id: "m-rev", threadId: "t1", role: "system", content: "파일 1개의 변경을 되돌렸습니다.", checkpointId: "ckp-1", revertOf: "m-1", createdAt: "x")
        XCTAssertTrue(legacySummary.isCompactionMarker)
        XCTAssertTrue(legacyNative.isCompactionMarker)
        XCTAssertFalse(revertNote.isCompactionMarker)
        XCTAssertEqual(CodeTurnSummary.compactionLabel(for: nil), "Context compacted")
        XCTAssertEqual(CodeTurnSummary.compactionLabel(for: CodeCompactionMeta(preTokens: 1_200_000, postTokens: 42_000)), "Context compacted · 1.2m → 42k")

        // Live timeline updates a compaction block in place and reports "Compacting context" while running.
        var live = CodeLiveTimeline()
        let runningBlock = CodeTurnBlock(id: "blk-cmp-1", kind: "compaction", title: "컨텍스트 압축 중", status: "running", compaction: CodeCompactionMeta(trigger: "auto", native: true, preTokens: 205_000))
        live.apply(CodeStreamEvent(type: "compaction", block: runningBlock))
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: live.entries, approval: nil), "Compacting context")
        XCTAssertEqual(CodeTurnSummary.activity(live.entries, approval: nil), "Compacting context")

        MorphLocalization.withLanguage(.ko) {
            XCTAssertEqual(CodeTurnSummary.compactionLabel(for: structuredMsg.compaction), "컨텍스트 압축됨 · 182k → 31k")
            XCTAssertEqual(CodeTurnSummary.compactionLabel(for: nil), "컨텍스트 압축됨")
            XCTAssertEqual(CodeTurnSummary.liveStatus(entries: live.entries, approval: nil), "컨텍스트 압축 중")
        }

        let doneBlock = CodeTurnBlock(id: "blk-cmp-1", kind: "compaction", title: "컨텍스트 압축됨", status: "ok", compaction: CodeCompactionMeta(trigger: "auto", native: true, preTokens: 205_000, postTokens: 33_000))
        live.apply(CodeStreamEvent(type: "compaction", block: doneBlock))
        XCTAssertEqual(live.entries.count, 1)
        XCTAssertEqual(live.entries[0].compaction?.postTokens, 33_000)
        // Compaction blocks stay inline instead of folding into the collapsed work log.
        XCTAssertTrue(CodeTurnSummary.workItems(live.entries).isEmpty)

        // TokenUsage decodes optional reasoningTokens cleanly while keeping older payloads compatible.
        let usageJSON = #"{"inputTokens":100000,"outputTokens":25000,"reasoningTokens":24000,"contextTokens":101000,"contextWindow":272000}"#
        let usage = try decoder.decode(CodeTokenUsage.self, from: Data(usageJSON.utf8))
        XCTAssertEqual(usage.reasoningTokens, 24_000)
        XCTAssertEqual(usage.contextTokens, 101_000)
    }

    func testLiveLayoutKeepsIntermediateNotesAndCompactStepGroupsVisibleWhileStreaming() {
        let note1 = CodeTurnBlock(id: "seg-1", kind: "text", content: "Checking the codebase first.", status: "ok")
        let read1 = CodeTurnBlock(id: "blk-1", kind: "tool_call", status: "ok", toolKind: "read", filePath: "/repo/a.swift")
        let thought = CodeTurnBlock(id: "seg-2", kind: "thinking", content: "**Planning the fix**\n\nNeed to update live view.", status: "ok")
        let note2 = CodeTurnBlock(id: "seg-3", kind: "text", content: "Found the cause, editing now.", status: "ok")
        let edit1 = CodeTurnBlock(id: "blk-2", kind: "tool_call", status: "ok", toolKind: "edit", filePath: "/repo/a.swift")
        let run1 = CodeTurnBlock(id: "blk-3", kind: "terminal", status: "running", toolKind: "execute", command: "swift test")

        // A single running step stays in feedItems and keeps the live status footer anchored so status never blinks off.
        let loneRunning = CodeTurnSummary.liveLayout([note1, read1, thought, note2, run1])
        XCTAssertFalse(loneRunning.isStreamingText)
        XCTAssertTrue(loneRunning.hasRunningStep)
        XCTAssertTrue(loneRunning.showsStatusFooter(needsAttention: false))
        XCTAssertEqual(loneRunning.feedItems.map(\.id), ["seg-1", "steps-blk-1", "seg-3", "steps-blk-3"])

        // Multi-step groups with a running step also keep the live status footer visible.
        let midTurn = CodeTurnSummary.liveLayout([note1, read1, thought, note2, edit1, run1])
        XCTAssertFalse(midTurn.isStreamingText)
        XCTAssertTrue(midTurn.hasRunningStep)
        XCTAssertTrue(midTurn.showsStatusFooter(needsAttention: false))
        XCTAssertEqual(midTurn.feedItems.map(\.id), ["seg-1", "steps-blk-1", "seg-3", "steps-blk-2"])

        // A running subagent also keeps the live status footer visible.
        let subagent = CodeTurnBlock(id: "blk-ag", kind: "tool_call", title: "Audit", status: "running", toolName: "invoke_subagent", toolKind: "agent")
        let withSubagent = CodeTurnSummary.liveLayout([note1, subagent])
        XCTAssertTrue(withSubagent.hasRunningStep)
        XCTAssertTrue(withSubagent.showsStatusFooter(needsAttention: false))
        XCTAssertEqual(withSubagent.feedItems.map(\.id), ["seg-1", "steps-blk-ag"])

        // When a reasoning block arrives after a commentary note, hasRunningStep is false and status stays visible.
        let thinkingAfterNote = CodeTurnSummary.liveLayout([note1, thought])
        XCTAssertFalse(thinkingAfterNote.isStreamingText)
        XCTAssertFalse(thinkingAfterNote.hasRunningStep)
        XCTAssertTrue(thinkingAfterNote.showsStatusFooter(needsAttention: false))
        XCTAssertEqual(thinkingAfterNote.feedItems.map(\.id), ["seg-1"])
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [note1, thought], approval: nil), "Planning the fix")

        let emptyThinking = CodeTurnBlock(id: "seg-t", kind: "thinking", content: "  ", status: "running")
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [emptyThinking], approval: nil), "Thinking..")

        // Text still streaming at the end stays in feedItems as a note and shows writing dots instead of the status footer unless attention is needed.
        var doneRun = run1
        doneRun.status = "ok"
        let finalDraft = CodeTurnBlock(id: "seg-4", kind: "text", content: "All tests pass.", status: "running")
        let answering = CodeTurnSummary.liveLayout([note1, read1, note2, edit1, doneRun, finalDraft])
        XCTAssertTrue(answering.isStreamingText)
        XCTAssertFalse(answering.showsStatusFooter(needsAttention: false))
        XCTAssertTrue(answering.showsStatusFooter(needsAttention: true))
        XCTAssertEqual(answering.feedItems.map(\.id), ["seg-1", "steps-blk-1", "seg-3", "steps-blk-2", "seg-4"])

        // When the next step arrives, that note keeps its place in the feed.
        var closedDraft = finalDraft
        closedDraft.status = "ok"
        let rebuild = CodeTurnBlock(id: "blk-6", kind: "terminal", status: "running", toolKind: "execute", command: "swift build")
        let afterDraft = CodeTurnSummary.liveLayout([note1, read1, note2, edit1, doneRun, closedDraft, rebuild])
        XCTAssertFalse(afterDraft.isStreamingText)
        XCTAssertEqual(afterDraft.feedItems.map(\.id), ["seg-1", "steps-blk-1", "seg-3", "steps-blk-2", "seg-4", "steps-blk-6"])

        // Special inline cards (html_preview, secret_request) are separated cleanly without breaking streaming text detection.
        let preview = CodeTurnBlock(id: "blk-html", kind: "html_preview", content: "<div>ok</div>", status: "ok")
        let withCard = CodeTurnSummary.liveLayout([note1, read1, finalDraft, preview])
        XCTAssertTrue(withCard.isStreamingText)
        XCTAssertEqual(withCard.feedItems.map(\.id), ["seg-1", "steps-blk-1", "seg-4"])
        XCTAssertEqual(withCard.htmlPreviews.map(\.id), ["blk-html"])
    }

    func testLiveLayoutMergesConsecutiveStepsSeparatedOnlyByThinking() {
        let thk1 = CodeTurnBlock(id: "thk-1", kind: "thinking", content: "**Reading files**", status: "ok")
        let read1 = CodeTurnBlock(id: "blk-1", kind: "tool_call", status: "ok", toolKind: "read", filePath: "/repo/a.swift")
        let thk2 = CodeTurnBlock(id: "thk-2", kind: "thinking", content: "**Running query**", status: "ok")
        let run1 = CodeTurnBlock(id: "blk-2", kind: "terminal", status: "ok", toolKind: "execute", command: "ls -la")
        let thk3 = CodeTurnBlock(id: "thk-3", kind: "thinking", content: "**Inspecting another file**", status: "ok")
        let read2 = CodeTurnBlock(id: "blk-3", kind: "tool_call", status: "ok", toolKind: "read", filePath: "/repo/b.swift")
        let run2 = CodeTurnBlock(id: "blk-4", kind: "terminal", status: "running", toolKind: "execute", command: "swift test")

        // Multiple tool bursts with only hidden thinking between them collapse into one live group row.
        let singleBurst = CodeTurnSummary.liveLayout([thk1, read1, thk2, run1, thk3, read2, run2])
        XCTAssertFalse(singleBurst.isStreamingText)
        XCTAssertTrue(singleBurst.hasRunningStep)
        XCTAssertEqual(singleBurst.feedItems.map(\.id), ["steps-blk-1"])
        guard case .steps(let mergedSteps) = singleBurst.feedItems[0] else {
            return XCTFail("expected one merged steps group")
        }
        XCTAssertEqual(mergedSteps.map(\.id), ["blk-1", "blk-2", "blk-3", "blk-4"])
        XCTAssertEqual(CodeTurnSummary.stepSummary(mergedSteps), "Read 2 files · Ran 2 commands")

        // Commentary notes split tool groups cleanly while thinking inside each burst still merges.
        let note = CodeTurnBlock(id: "seg-note", kind: "text", content: "원인을 확인했고 테스트를 다시 실행합니다.", status: "ok")
        let edit1 = CodeTurnBlock(id: "blk-5", kind: "tool_call", status: "ok", toolKind: "edit", filePath: "/repo/a.swift")
        let thk4 = CodeTurnBlock(id: "thk-4", kind: "thinking", content: "**Verifying fix**", status: "ok")
        let withNote = CodeTurnSummary.liveLayout([thk1, read1, thk2, run1, note, thk3, edit1, thk4, run2])
        XCTAssertEqual(withNote.feedItems.map(\.id), ["steps-blk-1", "seg-note", "steps-blk-5"])
        if case .steps(let beforeNote) = withNote.feedItems[0] {
            XCTAssertEqual(beforeNote.map(\.id), ["blk-1", "blk-2"])
        } else {
            XCTFail("expected merged steps before note")
        }
        if case .steps(let afterNote) = withNote.feedItems[2] {
            XCTAssertEqual(afterNote.map(\.id), ["blk-5", "blk-4"])
        } else {
            XCTFail("expected merged steps after note")
        }

        // Trailing thinking after finished steps keeps steps merged and still exposes the reasoning heading in liveStatus.
        let activeThinking = CodeTurnBlock(id: "thk-live", kind: "thinking", content: "**Comparing metrics**", status: "running")
        let pausedThinking = CodeTurnSummary.liveLayout([thk1, read1, thk2, run1, activeThinking])
        XCTAssertFalse(pausedThinking.hasRunningStep)
        XCTAssertFalse(pausedThinking.isStreamingText)
        XCTAssertEqual(pausedThinking.feedItems.map(\.id), ["steps-blk-1"])
        XCTAssertEqual(CodeTurnSummary.liveStatus(entries: [thk1, read1, thk2, run1, activeThinking], approval: nil), "Comparing metrics")
    }

    func testLiveTimelineClosesPreviousRunningSegmentWhenNextEventArrives() throws {
        let decoder = JSONDecoder()
        func event(_ json: String) throws -> CodeStreamEvent {
            try decoder.decode(CodeStreamEvent.self, from: Data(json.utf8))
        }
        var timeline = CodeLiveTimeline()
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"Checking...","block":{"id":"seg-1","kind":"text"},"timestamp":"x"}"#))
        XCTAssertEqual(timeline.entries.first?.status, "running")
        try timeline.apply(event(#"{"type":"tool_call","threadId":"t1","block":{"id":"blk-1","kind":"tool_call","toolKind":"read","filePath":"a.swift","status":"running"},"timestamp":"x"}"#))
        XCTAssertEqual(timeline.entries[0].status, "ok")
        XCTAssertEqual(timeline.entries[1].status, "running")
        try timeline.apply(event(#"{"type":"thinking","threadId":"t1","delta":"**Analyzing**","block":{"id":"seg-2","kind":"thinking"},"timestamp":"x"}"#))
        XCTAssertEqual(timeline.entries[2].status, "running")
        try timeline.apply(event(#"{"type":"delta","threadId":"t1","delta":"Done.","block":{"id":"seg-3","kind":"text"},"timestamp":"x"}"#))
        XCTAssertEqual(timeline.entries[2].status, "ok")
        XCTAssertEqual(timeline.entries[3].status, "running")
    }

    func testGroupedSummaryAndCommandSummarizationMatchT3Style() {
        let steps = [
            CodeTurnBlock(id: "g1", kind: "tool_call", title: "GitHub · List pull requests", status: "ok", toolName: "mcp_morph-plugins_4b66f8a4_github_list_pull_requests", toolKind: "other", toolProvider: "github"),
            CodeTurnBlock(id: "e1", kind: "tool_call", status: "ok", toolKind: "edit", filePath: "/repo/a.swift"),
            CodeTurnBlock(id: "c1", kind: "terminal", status: "ok", toolKind: "execute", command: "rg -n \"Full access|full_access\" --glob '!*.lock' morphcode/"),
            CodeTurnBlock(id: "c2", kind: "terminal", status: "ok", toolKind: "execute", command: "ps aux | grep -i claude | grep -v grep"),
            CodeTurnBlock(id: "r1", kind: "tool_call", status: "ok", toolKind: "read", filePath: "/repo/b.swift"),
            CodeTurnBlock(id: "r2", kind: "tool_call", status: "ok", toolKind: "read", filePath: "/repo/c.swift"),
            CodeTurnBlock(id: "w1", kind: "tool_call", title: "morph-code", status: "ok", toolName: "mcp_web_search", toolKind: "web", toolProvider: "web"),
            CodeTurnBlock(id: "o1", kind: "tool_call", title: "mcp morph-plugins morph thread list", status: "ok", toolName: "mcp_morph-plugins_morph_thread_list", toolKind: "other"),
        ]
        XCTAssertEqual(
            CodeTurnSummary.groupedSummary(steps),
            "Used GitHub, changed 1 file, ran 2 commands, read 2 files, searched the web, and performed 1 other action"
        )
        XCTAssertEqual(steps[2].conciseStepDetail, "Search \"Full access|full_access\"")
        XCTAssertEqual(steps[3].conciseStepDetail, "Check processes")
        XCTAssertEqual(steps[7].conciseStepDetail, "Morph · Thread list")

        let legacyHashed = CodeTurnBlock(
            id: "o2",
            kind: "tool_call",
            title: "mcp morph-plugins 4b66f8a4 morph plugins status",
            status: "ok",
            toolName: "mcp_morph-plugins_4b66f8a4_morph_plugins_status",
            toolKind: "other"
        )
        XCTAssertEqual(legacyHashed.conciseStepDetail, "Check connected plugins")

        // Simple two-clause summary uses "and" without a comma.
        XCTAssertEqual(
            CodeTurnSummary.groupedSummary([steps[1], steps[2], steps[3]]),
            "Changed 1 file and ran 2 commands"
        )
    }
    func testPluginStepsLeadWithTheirServiceName() {
        let linear = CodeTurnBlock(id: "l1", kind: "tool_call", title: "Linear · Search issues · plugin icons", status: "ok", toolName: "mcp__morph-plugins__linear_search_issues", toolKind: "other", toolProvider: "linear")
        let github = CodeTurnBlock(id: "g1", kind: "tool_call", title: "GitHub · List checks", status: "ok", toolName: "mcp__morph-plugins__github_list_checks", toolKind: "other", toolProvider: "github")
        let gmail = CodeTurnBlock(id: "m1", kind: "tool_call", title: "Gmail · Search threads", status: "ok", toolName: "mcp__morph-plugins__gmail_search_threads", toolKind: "other", toolProvider: "google")
        let bare = CodeTurnBlock(id: "n1", kind: "tool_call", title: "Notion", status: "ok", toolName: "mcp__morph-plugins__notion_", toolKind: "other", toolProvider: "notion")
        let own = CodeTurnBlock(id: "o1", kind: "tool_call", title: "mcp morph-plugins morph thread list", status: "ok", toolName: "mcp_morph-plugins_morph_thread_list", toolKind: "other")
        let nativeWeb = CodeTurnBlock(id: "w2", kind: "tool_call", title: "pricing", status: "ok", toolName: "WebSearch", toolKind: "web")

        // A step that reached a service names the service in place of "Tool" or "Web", once.
        XCTAssertEqual(linear.stepVerb, "Linear")
        XCTAssertEqual(linear.stepRowDetail, "Search issues · plugin icons")
        XCTAssertEqual(github.stepVerb, "GitHub")
        XCTAssertEqual(github.stepRowDetail, "List checks")
        XCTAssertEqual(gmail.stepVerb, "Gmail")
        XCTAssertEqual(gmail.stepRowDetail, "Search threads")
        XCTAssertEqual(bare.stepVerb, "Notion")
        XCTAssertEqual(bare.stepRowDetail, "")

        // The agent's own tools keep their kind word and full detail.
        XCTAssertEqual(own.stepVerb, "Tool")
        XCTAssertEqual(own.stepRowDetail, "Morph · Thread list")
        XCTAssertEqual(nativeWeb.stepVerb, "Web")
        XCTAssertEqual(nativeWeb.stepRowDetail, "pricing")
    }
}
