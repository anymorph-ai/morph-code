package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// threadToolsFixture is two members' threads on one daemon: aaron's "SERP" thread with a conversation, and
// jenny's thread aaron must never read.
type threadToolsFixture struct {
	h          *extHarness
	ops        agent.ThreadOps
	serp       model.Thread
	other      model.Thread
	archived   model.Thread
	side       model.Thread
	jenny      model.Thread
	current    model.Thread
	messageIDs []string
}

func newThreadToolsFixture(t *testing.T) *threadToolsFixture {
	t.Helper()
	h := newExtHarness(t)
	projA := h.project("aaron", t.TempDir())
	projB := h.project("jenny", t.TempDir())
	create := func(th model.Thread) model.Thread {
		t.Helper()
		out, err := h.st.CreateThread(th)
		if err != nil {
			t.Fatal(err)
		}
		return out
	}
	f := &threadToolsFixture{h: h}
	f.serp = create(model.Thread{
		ProjectID: projA.ID, MemberID: "aaron", Title: "SERP 예열 최적화", Model: "agy/gemini-4-neon-high",
		Branch: "feat/serp-warmup", BaseBranch: "main", Status: model.ThreadIdle,
		LinkedPRs:    []model.ThreadLinkedPR{{Number: 6482, Title: "Warm up solver", URL: "https://github.com/acme/q/pull/6482", State: "open", ChecksState: "passing"}},
		LinkedIssues: []model.ThreadLinkedIssue{{Key: "ENG-7735", Title: "SERP 예열 최적화", URL: "https://linear.app/x/issue/ENG-7735", State: "In Progress"}},
	})
	f.other = create(model.Thread{ProjectID: projA.ID, MemberID: "aaron", Title: "BrightEdge 지연 분석", Status: model.ThreadError})
	f.archived = create(model.Thread{ProjectID: projA.ID, MemberID: "aaron", Title: "SERP 옛 실험", ArchivedAt: "2026-12-01T00:00:00Z"})
	f.side = create(model.Thread{ProjectID: projA.ID, MemberID: "aaron", Title: "SERP side question", Kind: model.ThreadKindSide, ParentThreadID: f.serp.ID})
	f.current = create(model.Thread{ProjectID: projA.ID, MemberID: "aaron", Title: "지금 채팅"})
	f.jenny = create(model.Thread{ProjectID: projB.ID, MemberID: "jenny", Title: "Jenny secret plan", Branch: "jenny/secret"})

	long := "긴 분석 " + strings.Repeat("가나다라마바사 ", 900) + "끝문장"
	exit := 1
	for _, m := range []model.Message{
		{Role: "user", Content: "예열 통과율이 왜 낮아?"},
		{Role: "assistant", Model: "agy/gemini-4-neon-high", Content: "1차 통과율이 52.6%입니다.", Blocks: []model.TurnBlock{
			{ID: "b1", Kind: model.BlockThinking, Content: "secret reasoning"},
			{ID: "b2", Kind: model.BlockToolCall, ToolName: "grep", Title: "Grep warmup", Status: "ok"},
			{ID: "b3", Kind: model.BlockTerminal, Command: "go test ./solver/...", Status: "error", ExitCode: &exit, Stdout: "FAIL"},
		}, FileChanges: []model.GitFileChange{{Path: "solver/timers.go", Status: "M", Additions: 3, Deletions: 1}}},
		{Role: "user", Content: "FlashProxy 대역폭도 확인해줘", References: []model.ContextReference{{Kind: model.RefKindPR, ID: "5693", Number: 5693, Title: "Session cap"}}},
		{Role: "assistant", Content: long},
		{Role: "user", Content: "서버 더 늘려도 돼?"},
		{Role: "assistant", Content: "FlashProxy 동시 연결 한도를 먼저 확인해야 합니다."},
	} {
		m.ThreadID = f.serp.ID
		stored, err := h.st.AppendMessage(m)
		if err != nil {
			t.Fatal(err)
		}
		f.messageIDs = append(f.messageIDs, stored.ID)
	}
	if _, err := h.st.AppendMessage(model.Message{ThreadID: f.jenny.ID, Role: "user", Content: "jenny private request"}); err != nil {
		t.Fatal(err)
	}
	f.serp, _ = h.st.GetThread(f.serp.ID)
	f.ops = h.srv.newTurnThreadOps("aaron", f.current.ID)
	return f
}

func (f *threadToolsFixture) read(t *testing.T, in agent.ThreadReadInput) string {
	t.Helper()
	if in.Limit == 0 {
		in.Limit = agent.DefaultThreadReadMessages
	}
	out, err := f.ops.Read(context.Background(), in)
	if err != nil {
		t.Fatalf("read %+v: %v", in, err)
	}
	return out
}

func mustContain(t *testing.T, text string, wants ...string) {
	t.Helper()
	for _, want := range wants {
		if !strings.Contains(text, want) {
			t.Fatalf("output must contain %q, got:\n%s", want, text)
		}
	}
}

func mustNotContain(t *testing.T, text string, bans ...string) {
	t.Helper()
	for _, ban := range bans {
		if strings.Contains(text, ban) {
			t.Fatalf("output must not contain %q, got:\n%s", ban, text)
		}
	}
}

// read_thread hands the agent the thread's details and its latest messages, with a long message cut and a pointer
// to read it in full; thinking never leaves the thread.
func TestReadThreadReturnsDetailsAndLatestMessages(t *testing.T) {
	f := newThreadToolsFixture(t)
	out := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID})
	mustContain(t, out,
		`Thread "SERP 예열 최적화" (`+f.serp.ID+`)`,
		"Link: morph://code/thread/"+f.serp.ID,
		"Status: idle",
		"Branch: feat/serp-warmup (base main)",
		`#6482 "Warm up solver"`, "https://github.com/acme/q/pull/6482",
		`ENG-7735 "SERP 예열 최적화"`,
		"Messages: 6 of 6",
		"["+f.messageIDs[0]+"] User", "예열 통과율이 왜 낮아?",
		"["+f.messageIDs[1]+"] Assistant · agy/gemini-4-neon-high", "1차 통과율이 52.6%입니다.",
		"M solver/timers.go (+3/-1)",
		`#5693 "Session cap"`,
		`message_id="`+f.messageIDs[3]+`"`,
		"FlashProxy 동시 연결 한도를 먼저 확인해야 합니다.",
	)
	mustNotContain(t, out, "secret reasoning", "끝문장", "Grep warmup", "In progress")
	if strings.Index(out, f.messageIDs[0]) > strings.Index(out, f.messageIDs[5]) {
		t.Fatalf("messages must read oldest first:\n%s", out)
	}

	steps := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, IncludeSteps: true})
	mustContain(t, steps, "Grep warmup (ok)", "go test ./solver/... (error)")
	mustNotContain(t, steps, "secret reasoning")
}

// A page ends before `before`, one message reads in full by its id, and `query` keeps the messages holding it.
func TestReadThreadPagesFullMessageAndQuery(t *testing.T) {
	f := newThreadToolsFixture(t)

	latest := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, Limit: 2})
	mustContain(t, latest, "Messages: 2 of 6", `before="`+f.messageIDs[4]+`"`, "서버 더 늘려도 돼?")
	mustNotContain(t, latest, "예열 통과율이 왜 낮아?")

	page := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, Limit: 2, Before: f.messageIDs[2]})
	mustContain(t, page, "Messages: 2 of 6", "예열 통과율이 왜 낮아?", "1차 통과율이 52.6%입니다.")
	mustNotContain(t, page, "FlashProxy", "before=")

	full := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, MessageID: f.messageIDs[3]})
	mustContain(t, full, "끝문장")
	mustNotContain(t, full, "예열 통과율이 왜 낮아?", `message_id="`)

	withSteps := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, MessageID: f.messageIDs[1]})
	mustContain(t, withSteps, "Grep warmup (ok)", "go test ./solver/... (error)")

	found := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, Query: "flashproxy"})
	mustContain(t, found, `Messages: 2 of 2 matching "flashproxy" (6 in the thread)`, "FlashProxy 대역폭도 확인해줘", "동시 연결 한도")
	mustNotContain(t, found, "예열 통과율이 왜 낮아?", "서버 더 늘려도 돼?")

	none := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, Query: "없는말"})
	mustContain(t, none, `No message matches "없는말"`)

	for name, in := range map[string]agent.ThreadReadInput{
		"unknown before":     {ThreadID: f.serp.ID, Before: "cmsg-missing"},
		"unknown message_id": {ThreadID: f.serp.ID, MessageID: "cmsg-missing"},
	} {
		in.Limit = agent.DefaultThreadReadMessages
		if _, err := f.ops.Read(context.Background(), in); err == nil {
			t.Fatalf("%s must fail", name)
		}
	}
}

// A thread that is running shows what its turn is doing now, which no stored message holds yet.
func TestReadThreadIncludesRunningTurnProgress(t *testing.T) {
	f := newThreadToolsFixture(t)
	if _, err := f.h.st.MarkThread(f.serp.ID, func(th *model.Thread) { th.Status = model.ThreadRunning }); err != nil {
		t.Fatal(err)
	}
	lt := newLiveTurn()
	lt.timeline.Seed([]model.TurnBlock{
		{ID: "t1", Kind: model.BlockThinking, Content: "live secret reasoning"},
		{ID: "t2", Kind: model.BlockToolCall, ToolName: "bash", Title: "$ kubectl get pods", Status: "ok"},
		{ID: "t3", Kind: model.BlockText, Content: "VM 160대 기준으로 다시 계산 중입니다."},
	})
	f.h.srv.turnMu.Lock()
	f.h.srv.turns[f.serp.ID] = lt
	f.h.srv.turnMu.Unlock()
	t.Cleanup(func() {
		f.h.srv.turnMu.Lock()
		delete(f.h.srv.turns, f.serp.ID)
		f.h.srv.turnMu.Unlock()
	})

	out := f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID})
	mustContain(t, out, "Status: running", "In progress", "$ kubectl get pods (ok)", "VM 160대 기준으로 다시 계산 중입니다.")
	mustNotContain(t, out, "live secret reasoning")

	// An older page and a single message are history; the running turn is not part of them.
	mustNotContain(t, f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, Limit: 2, Before: f.messageIDs[2]}), "In progress")
	mustNotContain(t, f.read(t, agent.ThreadReadInput{ThreadID: f.serp.ID, MessageID: f.messageIDs[0]}), "In progress")
}

// Another member's thread reads exactly like one that does not exist, so its existence does not leak.
func TestReadThreadRefusesOtherMembersThreads(t *testing.T) {
	f := newThreadToolsFixture(t)
	_, errOther := f.ops.Read(context.Background(), agent.ThreadReadInput{ThreadID: f.jenny.ID, Limit: 5})
	_, errMissing := f.ops.Read(context.Background(), agent.ThreadReadInput{ThreadID: "cth-missing", Limit: 5})
	if errOther == nil || errMissing == nil {
		t.Fatalf("another member's thread and a missing one must both fail: %v / %v", errOther, errMissing)
	}
	if strings.ReplaceAll(errOther.Error(), f.jenny.ID, "X") != strings.ReplaceAll(errMissing.Error(), "cth-missing", "X") {
		t.Fatalf("the two errors must read the same:\n%v\n%v", errOther, errMissing)
	}
	mustNotContain(t, errOther.Error(), "Jenny secret plan", "jenny/secret", "jenny private request")

	jennyOps := f.h.srv.newTurnThreadOps("jenny", f.jenny.ID)
	if _, err := jennyOps.Read(context.Background(), agent.ThreadReadInput{ThreadID: f.serp.ID, Limit: 5}); err == nil {
		t.Fatal("aaron's thread must not read for jenny")
	}
}

// list_threads finds the member's threads by title, branch, id, project and linked issue or pull request; side
// chats and, unless asked for, archived threads stay out, and another member's threads never appear.
func TestListThreadsFiltersAndIsolation(t *testing.T) {
	f := newThreadToolsFixture(t)
	list := func(in agent.ThreadListInput) string {
		t.Helper()
		if in.Limit == 0 {
			in.Limit = agent.DefaultThreadListLimit
		}
		out, err := f.ops.List(context.Background(), in)
		if err != nil {
			t.Fatalf("list %+v: %v", in, err)
		}
		return out
	}

	all := list(agent.ThreadListInput{})
	mustContain(t, all, f.serp.ID, `"SERP 예열 최적화"`, "feat/serp-warmup", "ENG-7735", "#6482", f.other.ID, f.current.ID, "this thread")
	mustNotContain(t, all, f.jenny.ID, "Jenny secret plan", "jenny/secret", f.archived.ID, f.side.ID)

	mustContain(t, list(agent.ThreadListInput{Query: "serp", IncludeArchived: true}), f.serp.ID, f.archived.ID, "archived")
	for _, query := range []string{"eng-7735", "#6482", "serp-warmup", f.serp.ID, "예열 serp"} {
		out := list(agent.ThreadListInput{Query: query})
		mustContain(t, out, f.serp.ID)
		mustNotContain(t, out, f.other.ID)
	}
	byStatus := list(agent.ThreadListInput{Status: "error"})
	mustContain(t, byStatus, f.other.ID)
	mustNotContain(t, byStatus, f.serp.ID)

	mustContain(t, list(agent.ThreadListInput{Query: "jenny"}), "No thread matches")
	mustNotContain(t, list(agent.ThreadListInput{ProjectID: f.jenny.ProjectID}), f.jenny.ID, "Jenny secret plan")

	limited := list(agent.ThreadListInput{Limit: 1})
	mustContain(t, limited, "1 of 3")
}

// A thread link left in the request's text becomes a thread reference, only for the member's own threads.
func TestThreadLinksInPromptBecomeReferences(t *testing.T) {
	f := newThreadToolsFixture(t)
	prompt := "morph://code/thread/" + f.serp.ID + " 지금 이거 처리 하고 있긴 한데 morph-dev://code/thread/" + f.jenny.ID +
		" 이랑 morph://code/thread/cth-missing 도 봐줘"
	got := f.h.srv.promptReferences("aaron", prompt, []model.ContextReference{
		{Kind: "pr", Number: 5, Title: "Fix login"},
		{Kind: "thread", ID: f.serp.ID, Label: "spoofed"},
	})
	want := []model.ContextReference{
		{Kind: "pr", ID: "5", Number: 5, Title: "Fix login"},
		{Kind: "thread", ID: f.serp.ID, Label: f.serp.Title, Title: f.serp.Title, Branch: f.serp.Branch},
	}
	if len(got) != len(want) || got[0] != want[0] || got[1] != want[1] {
		t.Fatalf("references:\nwant %+v\ngot  %+v", want, got)
	}
	if refs := f.h.srv.promptReferences("aaron", "see morph://code/thread/"+f.other.ID, nil); len(refs) != 1 || refs[0].ID != f.other.ID {
		t.Fatalf("a pasted link alone must become a reference, got %+v", refs)
	}
	if refs := f.h.srv.promptReferences("aaron", "no links here", nil); refs != nil {
		t.Fatalf("a request without links or references has none, got %+v", refs)
	}

	block := formatPromptWithReferences("x", got)
	mustContain(t, block, `read_thread`, `thread_id="`+f.serp.ID+`"`)
	mustNotContain(t, block, "morph_thread_read", f.jenny.ID)
}

// A request sent with a pasted thread link stores the thread as a reference chip and tells the agent how to read it.
func TestSendMessageWithPastedThreadLinkStoresReference(t *testing.T) {
	agentScript := newTurnScript()
	c := newControlServer(t, agentScript)
	var out struct{ UserMessage model.Message }
	text := "morph://code/thread/" + c.threadID + " 지금 이거 처리 하고 있긴 한데"
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{"prompt": text, "background": true}, &out)
	if out.UserMessage.Content != text {
		t.Fatalf("the stored text must stay as typed, got %q", out.UserMessage.Content)
	}
	if refs := out.UserMessage.References; len(refs) != 1 || refs[0].Kind != model.RefKindThread || refs[0].ID != c.threadID {
		t.Fatalf("the pasted link must be stored as a thread reference, got %+v", refs)
	}
	mustContain(t, agentScript.call(t, 1).Prompt, "[Referenced context]", `thread_id="`+c.threadID+`"`, text)
}

// Official CLIs reach the same tools through the loopback morph-worker MCP, without a permission prompt.
func TestWorkerMCPReadsAndListsThreads(t *testing.T) {
	f := newThreadToolsFixture(t)
	srv := f.h.srv
	req := harness.TurnRequest{MemberID: "aaron", ThreadID: f.current.ID, AccessMode: model.AccessPlan, ThreadOps: f.ops}
	cleanup := srv.attachWorkerMCP(&req)
	defer cleanup()

	call := func(token string, body map[string]any) map[string]any {
		t.Helper()
		raw, _ := json.Marshal(body)
		httpReq := httptest.NewRequest(http.MethodPost, harness.WorkerMCPPath, bytes.NewReader(raw))
		httpReq.RemoteAddr = "127.0.0.1:54321"
		httpReq.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, httpReq)
		if rec.Code != http.StatusOK {
			t.Fatalf("HTTP %d: %s", rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode: %v", err)
		}
		return out
	}
	toolText := func(res map[string]any) (string, bool) {
		t.Helper()
		result, _ := res["result"].(map[string]any)
		if result == nil {
			t.Fatalf("no result: %+v", res)
		}
		content, _ := result["content"].([]any)
		first, _ := content[0].(map[string]any)
		text, _ := first["text"].(string)
		return text, result["isError"] == true
	}

	listRaw, _ := json.Marshal(call(req.WorkerMCPToken, map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}))
	for _, name := range []string{harness.WorkerReadThreadToolName, harness.WorkerListThreadsToolName} {
		mustContain(t, string(listRaw), `"name":"`+name+`"`)
	}

	text, isErr := toolText(call(req.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 2, "method": "tools/call",
		"params": map[string]any{"name": harness.WorkerReadThreadToolName, "arguments": map[string]any{"thread_id": "morph://code/thread/" + f.serp.ID, "limit": 2}},
	}))
	if isErr {
		t.Fatalf("read_thread failed: %s", text)
	}
	mustContain(t, text, `Thread "SERP 예열 최적화"`, "Messages: 2 of 6")

	text, isErr = toolText(call(req.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 3, "method": "tools/call",
		"params": map[string]any{"name": harness.WorkerListThreadsToolName, "arguments": map[string]any{"query": "ENG-7735"}},
	}))
	if isErr {
		t.Fatalf("list_threads failed: %s", text)
	}
	mustContain(t, text, f.serp.ID)

	for _, args := range []map[string]any{{"thread_id": f.jenny.ID}, {"thread_id": ""}} {
		text, isErr = toolText(call(req.WorkerMCPToken, map[string]any{
			"jsonrpc": "2.0", "id": 4, "method": "tools/call",
			"params": map[string]any{"name": harness.WorkerReadThreadToolName, "arguments": args},
		}))
		if !isErr {
			t.Fatalf("read_thread %v must fail, got %s", args, text)
		}
		mustNotContain(t, text, "Jenny secret plan", "jenny private request")
	}

	// A turn without thread access (a staff turn, an internal run) gets a tool error rather than another path in.
	bare := harness.TurnRequest{MemberID: "aaron", ThreadID: f.current.ID + "-w-1", AccessMode: model.AccessDefaultPermissions}
	cleanupBare := srv.attachWorkerMCP(&bare)
	defer cleanupBare()
	if text, isErr = toolText(call(bare.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 5, "method": "tools/call",
		"params": map[string]any{"name": harness.WorkerReadThreadToolName, "arguments": map[string]any{"thread_id": f.serp.ID}},
	})); !isErr {
		t.Fatalf("read_thread without thread access must fail, got %s", text)
	}
}
