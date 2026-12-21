package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// queuedTitler serves scripted titles in order and records every TitleRequest it received.
type queuedTitler struct {
	mu      sync.Mutex
	answers []string
	calls   chan harness.TitleRequest
}

func newQueuedTitler(answers ...string) *queuedTitler {
	return &queuedTitler{
		answers: answers,
		calls:   make(chan harness.TitleRequest, 16),
	}
}

func (q *queuedTitler) GenerateTitle(ctx context.Context, req harness.TitleRequest) (string, error) {
	q.calls <- req
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.answers) == 0 {
		return "기본 제목", nil
	}
	ans := q.answers[0]
	if len(q.answers) > 1 {
		q.answers = q.answers[1:]
	}
	return ans, nil
}

type scriptedReplyTurn struct {
	mu      sync.Mutex
	replies []struct {
		text   string
		blocks []model.TurnBlock
	}
}

func (s *scriptedReplyTurn) Name() model.Provider { return model.ProviderAgy }

func (s *scriptedReplyTurn) Close() error { return nil }

func (s *scriptedReplyTurn) RunTurn(_ context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	s.mu.Lock()
	var next struct {
		text   string
		blocks []model.TurnBlock
	}
	if len(s.replies) > 0 {
		next = s.replies[0]
		if len(s.replies) > 1 {
			s.replies = s.replies[1:]
		}
	}
	s.mu.Unlock()
	for _, b := range next.blocks {
		cp := b
		evType := "tool_call"
		if b.Kind == model.BlockCompaction {
			evType = "compaction"
		}
		emit(model.StreamEvent{Type: evType, ThreadID: req.ThreadID, Block: &cp})
	}
	return &harness.TurnResult{ResponseText: next.text}, nil
}

func TestExtractIssueKeysFiltersTechnicalTokens(t *testing.T) {
	got := extractIssueKeys("UTF-16 SHA-256 ISO-8601 RFC-3339 HTTP-404 CVE-2026 GPT-6 FOO-BAR-123 ABC-123-456")
	if len(got) != 0 {
		t.Fatalf("expected technical tokens to be ignored, got %v", got)
	}
	got = extractIssueKeys("https://linear.app/opactor/issue/ENG-7/short 확인 후 [ENG-7359]와 PRD-456는 처리 완료")
	want := []string{"ENG-7", "ENG-7359", "PRD-456"}
	if !slices.Equal(got, want) {
		t.Fatalf("extractIssueKeys = %v, want %v", got, want)
	}
}

func TestMidConversationIssueRefreshesThreadTitleOncePerIssue(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "로그인 세션 만료 원인을 확인했습니다."},
			{
				text: "Linear 이슈 ENG-7359를 생성하고 수정했습니다.",
				blocks: []model.TurnBlock{{
					ID:       "blk-1",
					Kind:     model.BlockToolCall,
					ToolName: "mcp_morph-plugins_linear_save_issue",
					Title:    "Create ENG-7359",
					Status:   "ok",
				}},
			},
			{text: "ENG-7359 테스트까지 모두 통과했습니다."},
		},
	}
	titler := newQueuedTitler("로그인 오류 원인 분석", "로그인 오류 원인 분석", "[ENG-7359] 로그인 오류 수정")
	c := newControlServerWithTitler(t, agent, titler)
	stream := c.stream()

	c.send("로그인 오류 원인 찾아줘")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "로그인 오류 원인 분석" {
		t.Fatalf("initial title event = %+v", ev.Thread)
	}
	stream.next("done")
	<-titler.calls
	<-titler.calls

	// Turn 2 creates Linear issue ENG-7359 -> triggers background title refresh.
	c.send("이슈 만들고 고쳐줘")
	stream.next("done")
	ev := stream.next("title")
	if ev.Thread == nil || ev.Thread.Title != "[ENG-7359] 로그인 오류 수정" {
		t.Fatalf("refreshed title event = %+v", ev.Thread)
	}
	req2 := <-titler.calls
	if !strings.Contains(req2.Request, "Active issue: ENG-7359") {
		t.Fatalf("expected Active issue ENG-7359 in refresh context, got %q", req2.Request)
	}

	// Turn 3 mentions the same ENG-7359 -> title already has ENG-7359, so no extra titler call.
	c.send("테스트도 돌려줘")
	stream.next("done")
	time.Sleep(80 * time.Millisecond)
	select {
	case extra := <-titler.calls:
		t.Fatalf("unexpected extra titler call for already-present issue: %+v", extra)
	default:
	}
}

func TestManualRenameLocksTitleAndBroadcasts(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "원인을 확인했습니다."},
			{text: "ENG-7360 이슈를 생성했습니다."},
		},
	}
	titler := newQueuedTitler("원인 분석", "원인 분석", "[ENG-7360] 원인 수정")
	c := newControlServerWithTitler(t, agent, titler)
	stream := c.stream()

	c.send("원인 찾아줘")
	stream.next("title")
	stream.next("done")
	<-titler.calls
	<-titler.calls

	// Member manually renames the thread -> locks title and broadcasts title event.
	var patched struct {
		Thread model.Thread `json:"thread"`
	}
	c.must(http.StatusOK, "PATCH", c.path(""), map[string]any{"title": "내가 정한 제목"}, &patched)
	if !patched.Thread.TitleLocked {
		t.Fatal("manual rename must set titleLocked=true")
	}
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "내가 정한 제목" {
		t.Fatalf("expected title broadcast on manual rename, got %+v", ev.Thread)
	}

	// Turn introduces ENG-7360, then manual compact runs -> manual title must remain untouched.
	c.send("ENG-7360으로 처리해줘")
	stream.next("done")
	c.must(http.StatusOK, "POST", c.path("/compact"), nil, nil)
	time.Sleep(100 * time.Millisecond)
	select {
	case extra := <-titler.calls:
		t.Fatalf("locked thread should not call titler, got %+v", extra)
	default:
	}
	if got := c.storedTitle(); got != "내가 정한 제목" {
		t.Fatalf("stored title = %q, want locked title", got)
	}
}

func TestManualCompactAndNativeCompactionRefreshTitle(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "초기 조사 완료"},
			{
				text: "새 맥락에서 결제 재시도 로직 수정 완료",
				blocks: []model.TurnBlock{{
					ID:         "blk-cmp-1",
					Kind:       model.BlockCompaction,
					Title:      "Compacted",
					Status:     "ok",
					Compaction: &model.CompactionMeta{Trigger: "auto", Native: true},
				}},
			},
		},
	}
	titler := newQueuedTitler("초기 조사", "초기 조사", "결제 재시도 수정", "결제 재시도 요약 정리")
	c := newControlServerWithTitler(t, agent, titler)
	stream := c.stream()

	c.send("초기 조사해줘")
	stream.next("title")
	stream.next("done")
	<-titler.calls
	<-titler.calls

	// Native mid-turn compaction triggers background refresh.
	c.send("이제 결제 재시도 고쳐줘")
	stream.next("done")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "결제 재시도 수정" {
		t.Fatalf("expected title refresh after native compaction, got %+v", ev.Thread)
	}
	<-titler.calls

	// Manual /compact triggers background refresh with compacted summary.
	c.must(http.StatusOK, "POST", c.path("/compact"), nil, nil)
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "결제 재시도 요약 정리" {
		t.Fatalf("expected title refresh after manual compact, got %+v", ev.Thread)
	}
	req3 := <-titler.calls
	if !strings.Contains(req3.Request, "Compacted summary:") {
		t.Fatalf("expected compacted summary in title context, got %q", req3.Request)
	}
}

func TestRegenerateTitleUsesRequestedStyleAndLatestContext(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "답변 1"},
			{text: "답변 2"},
			{text: "답변 3"},
			{text: "ENG-7401 결제 웹훅 재시도 수정 완료"},
		},
	}
	titler := newQueuedTitler("첫 작업", "첫 작업", "[ENG-7401] 결제 웹훅 재시도 수정")
	c := newControlServerWithTitler(t, agent, titler)
	stream := c.stream()

	c.send("첫 요청")
	stream.next("title")
	stream.next("done")
	<-titler.calls
	<-titler.calls

	c.send("두 번째 확인")
	stream.next("done")
	c.send("세 번째 확인")
	stream.next("done")

	// Lock title manually first to confirm explicit regenerate unlocks it.
	c.must(http.StatusOK, "PATCH", c.path(""), map[string]any{"title": "임시 제목"}, nil)
	stream.next("title")

	c.send("이제 결제 웹훅 재시도 고쳐줘")
	stream.next("done")

	// Validation errors for bad style/format.
	if status, _ := c.do("POST", c.path("/regenerate-title"), map[string]any{"titleStyle": "invalid"}); status != http.StatusBadRequest {
		t.Fatalf("invalid style status = %d, want 400", status)
	}
	if status, _ := c.do("POST", c.path("/regenerate-title"), map[string]any{"titleStyle": "custom", "titleFormat": "  "}); status != http.StatusBadRequest {
		t.Fatalf("custom without format status = %d, want 400", status)
	}

	var regen struct {
		Thread model.Thread `json:"thread"`
		Title  string       `json:"title"`
	}
	c.must(http.StatusOK, "POST", c.path("/regenerate-title"), map[string]any{
		"titleStyle":  "custom",
		"titleFormat": "[팀키 번호] 핵심 설명",
	}, &regen)

	if regen.Title != "[ENG-7401] 결제 웹훅 재시도 수정" {
		t.Fatalf("regenerated title = %q", regen.Title)
	}
	if regen.Thread.TitleLocked {
		t.Fatal("explicit regenerate-title must clear titleLocked")
	}
	if regen.Thread.TitleStyle != model.TitleStyleCustom || regen.Thread.TitleFormat != "[팀키 번호] 핵심 설명" {
		t.Fatalf("thread style not updated: %+v", regen.Thread)
	}
	req := <-titler.calls
	if req.Style != model.TitleStyleCustom || req.Format != "[팀키 번호] 핵심 설명" {
		t.Fatalf("titler did not receive requested style/format: %+v", req)
	}
	if !strings.Contains(req.Request, "Active issue: ENG-7401") || !strings.Contains(req.Request, "결제 웹훅 재시도") {
		t.Fatalf("titler context missing latest turn/issue: %q", req.Request)
	}
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != regen.Title {
		t.Fatalf("expected title broadcast on regenerate-title, got %+v", ev.Thread)
	}
}

func TestLinkedIssuePatchRefreshesUnlockedTitle(t *testing.T) {
	titler := newQueuedTitler("초기 제목", "초기 제목", "[ENG-7402] 연동 이슈 제목")
	c := newControlServerWithTitler(t, titledTurn{}, titler)
	stream := c.stream()

	c.send("초기 요청")
	stream.next("title")
	stream.next("done")
	<-titler.calls
	<-titler.calls

	c.must(http.StatusOK, "PATCH", c.path(""), map[string]any{
		"linkedIssues": []map[string]any{{"key": "ENG-7402", "title": "연동 이슈", "provider": "linear"}},
	}, nil)

	ev := stream.next("title")
	if ev.Thread == nil || ev.Thread.Title != "[ENG-7402] 연동 이슈 제목" {
		t.Fatalf("expected title refresh from linkedIssues patch, got %+v", ev.Thread)
	}
	req := <-titler.calls
	if !strings.Contains(req.Request, "Active issue: ENG-7402") {
		t.Fatalf("expected Active issue ENG-7402 in context, got %q", req.Request)
	}
}

func TestDelegateInheritsParentTitleStyleAndFormat(t *testing.T) {
	titler := newQueuedTitler("keyword")
	c := newControlServerWithTitler(t, titledTurn{}, titler)
	if status := c.newStyledThread("custom", "keyword only"); status != http.StatusCreated {
		t.Fatalf("create parent status = %d", status)
	}

	var delegated struct {
		Thread model.Thread `json:"thread"`
	}
	c.must(http.StatusCreated, "POST", c.path("/delegate"), map[string]any{
		"brief": "investigate custom title format",
	}, &delegated)

	if delegated.Thread.TitleStyle != model.TitleStyleCustom || delegated.Thread.TitleFormat != "keyword only" {
		t.Fatalf("delegated thread title style/format = %q / %q, want custom / keyword only", delegated.Thread.TitleStyle, delegated.Thread.TitleFormat)
	}
	c.threadID = delegated.Thread.ID
	c.stream().next("done")
}

// linearIssueReply is a scripted turn that creates a Linear issue through the plugin tool.
func linearIssueReply(key string) struct {
	text   string
	blocks []model.TurnBlock
} {
	return struct {
		text   string
		blocks []model.TurnBlock
	}{
		text: "Linear 이슈 " + key + "를 만들고 댓글을 남겼습니다.",
		blocks: []model.TurnBlock{{
			ID:       "blk-" + key,
			Kind:     model.BlockToolCall,
			ToolName: "mcp_morph-plugins_linear_save_issue",
			Title:    "Create " + key,
			Status:   "ok",
		}},
	}
}

// expectNoTitlerCall fails when the titler is asked for a title within a short wait.
func expectNoTitlerCall(t *testing.T, titler *queuedTitler, why string) {
	t.Helper()
	time.Sleep(100 * time.Millisecond)
	select {
	case extra := <-titler.calls:
		t.Fatalf("%s: unexpected titler call %+v", why, extra)
	default:
	}
}

func TestStripLeadingIssueKey(t *testing.T) {
	for _, tc := range []struct{ in, want string }{
		{"ENG-1610 VM Cost Planning", "VM Cost Planning"},
		{"[ENG-7479] Spot VM 이전 점검", "Spot VM 이전 점검"},
		{"(PRD-420) SearchBot", "SearchBot"},
		{"ENG-7742: Archive Toast", "Archive Toast"},
		{"ENG-7637", ""},
		{"SHA-256 Migration", "SHA-256 Migration"},
		{"VM Cost Planning", "VM Cost Planning"},
		{"Archive Toast ENG-7742", "Archive Toast ENG-7742"},
	} {
		if got := stripLeadingIssueKey(tc.in); got != tc.want {
			t.Errorf("stripLeadingIssueKey(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

// A custom format with no place for an issue key, such as "keyword only", gets no issue key from the conversation:
// a new issue does not retitle the thread, and a compaction's retitle carries no active issue and drops a key the
// model still wrote (ENG-7756).
func TestKeywordFormatKeepsIssueKeysOutOfAutomaticTitles(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "로그인 세션 만료 원인을 확인했습니다."},
			linearIssueReply("ENG-7359"),
		},
	}
	titler := newQueuedTitler("Login Error", "Login Error", "ENG-7359 Login Fix")
	c := newControlServerWithTitler(t, agent, titler)
	if status := c.newStyledThread("custom", "keyword only"); status != http.StatusCreated {
		t.Fatalf("create status %d", status)
	}
	stream := c.stream()

	c.send("로그인 오류 원인 찾아줘")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "Login Error" {
		t.Fatalf("initial title event = %+v", ev.Thread)
	}
	stream.next("done")
	<-titler.calls
	<-titler.calls

	c.send("이슈 만들고 고쳐줘")
	stream.next("done")
	expectNoTitlerCall(t, titler, "new issue on a keyword-only thread")

	c.must(http.StatusOK, "PATCH", c.path(""), map[string]any{
		"linkedIssues": []map[string]any{{"key": "ENG-7359", "title": "로그인 오류", "provider": "linear"}},
	}, nil)
	expectNoTitlerCall(t, titler, "linked issue on a keyword-only thread")

	c.must(http.StatusOK, "POST", c.path("/compact"), nil, nil)
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "Login Fix" {
		t.Fatalf("compaction title event = %+v, want the issue key dropped", ev.Thread)
	}
	req := <-titler.calls
	if strings.Contains(req.Request, "Active issue") || !req.OmitIssueKeys {
		t.Fatalf("compaction title request = %+v, want no active issue and OmitIssueKeys", req)
	}
}

// Regenerating a title in a format with no place for an issue key leaves the thread's issue out.
func TestRegenerateTitleInKeywordFormatLeavesIssueKeyOut(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "ENG-7401 결제 웹훅 재시도 수정 완료"},
		},
	}
	titler := newQueuedTitler("Webhook", "Webhook", "[ENG-7401] Webhook Retry")
	c := newControlServerWithTitler(t, agent, titler)
	if status := c.newStyledThread("custom", "keyword only"); status != http.StatusCreated {
		t.Fatalf("create status %d", status)
	}
	stream := c.stream()
	c.send("결제 웹훅 재시도 고쳐줘")
	stream.next("title")
	stream.next("done")
	<-titler.calls
	<-titler.calls

	var regen struct {
		Title string `json:"title"`
	}
	c.must(http.StatusOK, "POST", c.path("/regenerate-title"), map[string]any{
		"titleStyle":  "custom",
		"titleFormat": "English keywords only",
	}, &regen)
	if regen.Title != "Webhook Retry" {
		t.Fatalf("regenerated title = %q, want the issue key dropped", regen.Title)
	}
	req := <-titler.calls
	if strings.Contains(req.Request, "Active issue") || !req.OmitIssueKeys {
		t.Fatalf("regenerate title request = %+v, want no active issue and OmitIssueKeys", req)
	}
}

// The member's titleAutoRefresh setting turns off every automatic retitle (new issue, compaction, linked issue)
// while the first title and an explicit regenerate still work. /v1/code/state carries the setting once saved.
func TestTitleAutoRefreshSettingStopsAutomaticRefreshes(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "원인을 확인했습니다."},
			linearIssueReply("ENG-7359"),
			linearIssueReply("ENG-7360"),
		},
	}
	titler := newQueuedTitler("원인 분석", "[ENG-7359] 원인 수정", "[ENG-7360] 후속 수정")
	c := newControlServerWithTitler(t, agent, titler)

	var state map[string]any
	c.must(http.StatusOK, "GET", "/v1/code/state", nil, &state)
	if _, ok := state["titleAutoRefresh"]; ok {
		t.Fatalf("state carries titleAutoRefresh before it is saved: %v", state["titleAutoRefresh"])
	}
	var saved struct {
		Config model.HarnessConfig `json:"config"`
	}
	c.must(http.StatusOK, "PUT", "/v1/code/harness/config", map[string]any{"titleAutoRefresh": false}, &saved)
	if saved.Config.TitleAutoRefresh == nil || *saved.Config.TitleAutoRefresh {
		t.Fatalf("saved config titleAutoRefresh = %v, want false", saved.Config.TitleAutoRefresh)
	}
	c.must(http.StatusOK, "GET", "/v1/code/state", nil, &state)
	if state["titleAutoRefresh"] != false {
		t.Fatalf("state titleAutoRefresh = %v, want false", state["titleAutoRefresh"])
	}

	stream := c.stream()
	c.send("원인 찾아줘")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "원인 분석" {
		t.Fatalf("first title must still be made, got %+v", ev.Thread)
	}
	stream.next("done")
	<-titler.calls
	expectNoTitlerCall(t, titler, "first turn refine with auto refresh off")

	c.send("이슈 만들고 고쳐줘")
	stream.next("done")
	expectNoTitlerCall(t, titler, "new issue with auto refresh off")
	c.must(http.StatusOK, "POST", c.path("/compact"), nil, nil)
	expectNoTitlerCall(t, titler, "compaction with auto refresh off")
	c.must(http.StatusOK, "PATCH", c.path(""), map[string]any{
		"linkedIssues": []map[string]any{{"key": "ENG-7359", "provider": "linear"}},
	}, nil)
	expectNoTitlerCall(t, titler, "linked issue with auto refresh off")
	if got := c.storedTitle(); got != "원인 분석" {
		t.Fatalf("stored title = %q, want the first title kept", got)
	}

	var regen struct {
		Title string `json:"title"`
	}
	c.must(http.StatusOK, "POST", c.path("/regenerate-title"), map[string]any{}, &regen)
	if regen.Title != "[ENG-7359] 원인 수정" {
		t.Fatalf("explicit regenerate with auto refresh off = %q", regen.Title)
	}
	<-titler.calls
	stream.next("title")

	c.must(http.StatusOK, "PUT", "/v1/code/harness/config", map[string]any{"titleAutoRefresh": true}, nil)
	c.send("후속 이슈도 처리해줘")
	stream.next("done")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "[ENG-7360] 후속 수정" {
		t.Fatalf("title refresh after turning auto refresh back on = %+v", ev.Thread)
	}
	if req := <-titler.calls; !strings.Contains(req.Request, "Active issue: ENG-7360") {
		t.Fatalf("refresh request = %q, want Active issue ENG-7360", req.Request)
	}
}

// After a thread's first reply lands, auto-refresh refines a vague initial title (such as one made from a Slack URL)
// using the first request and reply, even in a keyword-only custom format, while keeping later ordinary turns quiet.
func TestFirstTurnReplyRefinesVagueTitleInKeywordFormat(t *testing.T) {
	longReply := "조사 완료.\n\n### 요약\n" +
		"- **대상**: The Face Shop KR 워크스페이스(01a06c6f-a75c-74de-abfa-3402d5102546) 일일 상품 수집 (river_job.id=2136866, ProductAcquisitionRun=01a26cea-00d4-77b0-b47f-9473bda96cf0)\n" +
		"- **원인**: User-Agent 헤더 누락으로 WAF 403 차단 발생"
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: longReply},
			{text: "쉽게 설명했습니다."},
		},
	}
	titler := newQueuedTitler("Issue Investigation", "The Face Shop User-Agent")
	c := newControlServerWithTitler(t, agent, titler)
	if status := c.newStyledThread("custom", "English keywords only max up to three words without a verb"); status != http.StatusCreated {
		t.Fatalf("create status %d", status)
	}
	stream := c.stream()

	c.send("https://anymorph-inc.slack.com/archives/C0C6N1T4C2E/p1797131172128819 이슈 조사해")
	if ev := stream.next("title"); ev.Thread == nil || ev.Thread.Title != "Issue Investigation" {
		t.Fatalf("initial title event = %+v", ev.Thread)
	}
	stream.next("done")
	<-titler.calls

	ev := stream.next("title")
	if ev.Thread == nil || ev.Thread.Title != "The Face Shop User-Agent" {
		t.Fatalf("post-turn-1 refined title event = %+v", ev.Thread)
	}
	refineReq := <-titler.calls
	if !refineReq.OmitIssueKeys || strings.Contains(refineReq.Request, "Active issue") {
		t.Fatalf("keyword format refine request = %+v, want OmitIssueKeys and no Active issue", refineReq)
	}
	if refineReq.CurrentTitle != "Issue Investigation" {
		t.Fatalf("refine CurrentTitle = %q, want %q", refineReq.CurrentTitle, "Issue Investigation")
	}
	if !strings.Contains(refineReq.Request, "User-Agent 헤더 누락") {
		t.Fatalf("refine context truncated key root cause past 240 runes: %q", refineReq.Request)
	}

	// Ordinary follow-up turn must not call the titler again.
	c.send("쉽게 설명해줘")
	stream.next("done")
	expectNoTitlerCall(t, titler, "second turn without new issue or compaction")
}

// A thread created with an explicit title keeps it after its first reply, and a manual rename during the first turn
// locks the title against post-turn-1 refinement.
func TestFirstTurnRefineSkipsExplicitlyNamedAndLockedThreads(t *testing.T) {
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "정기 점검 결과 이상 없습니다."},
		},
	}
	titler := newQueuedTitler("덮어쓰면 안 되는 제목")
	c := newControlServerWithTitler(t, agent, titler)
	var list struct{ Threads []model.Thread }
	c.must(http.StatusOK, "GET", "/v1/code/threads", nil, &list)
	status, raw := c.do("POST", "/v1/code/threads", map[string]any{
		"projectId": list.Threads[0].ProjectID,
		"model":     "agy/gemini-4-neon-high",
		"title":     "일일 헬스체크",
	})
	if status != http.StatusCreated {
		t.Fatalf("create explicit-title thread status = %d: %s", status, raw)
	}
	var created struct{ Thread model.Thread }
	if err := json.Unmarshal(raw, &created); err != nil {
		t.Fatal(err)
	}
	c.threadID = created.Thread.ID
	stream := c.stream()
	c.send("점검 시작")
	stream.next("done")
	expectNoTitlerCall(t, titler, "pre-titled thread after first turn")
	if got := c.storedTitle(); got != "일일 헬스체크" {
		t.Fatalf("stored title = %q, want %q", got, "일일 헬스체크")
	}

	// Manual rename while the first turn is running locks the title so post-turn-1 refine skips it.
	gate := &gatedReplyTurn{started: make(chan struct{}, 1), release: make(chan struct{}), reply: "상세 원인은 User-Agent 누락입니다."}
	titler2 := newQueuedTitler("Issue Investigation", "The Face Shop User-Agent")
	c2 := newControlServerWithTitler(t, gate, titler2)
	stream2 := c2.stream()
	c2.send("https://anymorph-inc.slack.com/archives/C0C6N1T4C2E/p1 이슈 조사해")
	<-gate.started
	if ev := stream2.next("title"); ev.Thread == nil || ev.Thread.Title != "Issue Investigation" {
		t.Fatalf("initial title = %+v", ev.Thread)
	}
	<-titler2.calls
	c2.must(http.StatusOK, "PATCH", c2.path(""), map[string]any{"title": "직접 지정한 제목"}, nil)
	stream2.next("title")
	close(gate.release)
	stream2.next("done")
	expectNoTitlerCall(t, titler2, "first turn locked by manual rename mid-turn")
	if got := c2.storedTitle(); got != "직접 지정한 제목" {
		t.Fatalf("stored title = %q, want %q", got, "직접 지정한 제목")
	}
}

type gatedReplyTurn struct {
	started chan struct{}
	release chan struct{}
	reply   string
}

func (g *gatedReplyTurn) Name() model.Provider { return model.ProviderAgy }
func (g *gatedReplyTurn) Close() error         { return nil }
func (g *gatedReplyTurn) RunTurn(ctx context.Context, _ harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
	select {
	case g.started <- struct{}{}:
	default:
	}
	select {
	case <-g.release:
		return &harness.TurnResult{ResponseText: g.reply}, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

func newRestartableTitlerServer(t *testing.T, dir string, adapter harness.Adapter, titler harness.Titler) (*Server, *store.Store) {
	t.Helper()
	st, err := store.NewStore(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot:     dir,
		Orchestrator: &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: adapter}},
		Titler:       titler,
	})
	return srv, st
}

func postJSONForTest(t *testing.T, baseURL, path string, body any) (int, []byte) {
	t.Helper()
	var buf bytes.Buffer
	_ = json.NewEncoder(&buf).Encode(body)
	req, err := http.NewRequest(http.MethodPost, baseURL+path, &buf)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Morph-Member", "aaron")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	var out bytes.Buffer
	_, _ = out.ReadFrom(resp.Body)
	return resp.StatusCode, out.Bytes()
}

func waitStoredTitle(t *testing.T, st *store.Store, threadID, want string) {
	t.Helper()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if th, err := st.GetThread(threadID); err == nil && th.Title == want {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	th, _ := st.GetThread(threadID)
	t.Fatalf("stored title = %q, want %q", th.Title, want)
}

func TestFirstTurnRefineSurvivesDaemonRestart(t *testing.T) {
	dir := t.TempDir()
	gate := &gatedReplyTurn{started: make(chan struct{}, 1), release: make(chan struct{}), reply: "unused"}
	beforeTitler := newQueuedTitler("Issue Investigation")
	before, beforeStore := newRestartableTitlerServer(t, dir, gate, beforeTitler)
	tsBefore := httptest.NewServer(before.Handler())
	defer tsBefore.Close()

	var pOut struct{ Project model.Project }
	code, raw := postJSONForTest(t, tsBefore.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	if code != http.StatusCreated {
		t.Fatalf("create project = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &pOut)

	var tOut struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads", map[string]any{
		"projectId":   pOut.Project.ID,
		"model":       "agy/gemini-4-neon-high",
		"titleStyle":  "custom",
		"titleFormat": "English keywords only max up to three words without a verb",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &tOut)
	threadID := tOut.Thread.ID

	code, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt":     "https://anymorph-inc.slack.com/archives/C0BKV2Q4QCA/p1797403860519329 이슈 조사해",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send turn 1 = %d: %s", code, raw)
	}
	<-gate.started
	<-beforeTitler.calls
	waitStoredTitle(t, beforeStore, threadID, "Issue Investigation")

	before.PauseTurnsForRestart(5 * time.Second)

	resumedAgent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "조사 완료. 스케줄러 백로그 인덱스 버그로 인한 리더 핑퐁 장애 분석 완료."},
			{text: "쉽게 설명했습니다."},
		},
	}
	afterTitler := newQueuedTitler("Scheduler Backlog Index")
	after, afterStore := newRestartableTitlerServer(t, dir, resumedAgent, afterTitler)
	tsAfter := httptest.NewServer(after.Handler())
	defer tsAfter.Close()

	if n := after.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("resumed turns = %d, want 1", n)
	}
	waitThreadStatus(t, afterStore, threadID, model.ThreadIdle)

	select {
	case req := <-afterTitler.calls:
		if req.CurrentTitle != "Issue Investigation" {
			t.Fatalf("refine CurrentTitle = %q, want %q", req.CurrentTitle, "Issue Investigation")
		}
		if !req.OmitIssueKeys || strings.Contains(req.Request, "Active issue") {
			t.Fatalf("refine request = %+v, want OmitIssueKeys without Active issue", req)
		}
		if !strings.Contains(req.Request, "스케줄러 백로그 인덱스") {
			t.Fatalf("refine request missing resumed first reply: %q", req.Request)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("expected post-turn-1 title refine after daemon restart")
	}
	waitStoredTitle(t, afterStore, threadID, "Scheduler Backlog Index")

	// Subsequent ordinary turn must not refine again.
	code, raw = postJSONForTest(t, tsAfter.URL, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt":     "쉽게 설명해줘",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send turn 2 = %d: %s", code, raw)
	}
	waitThreadStatus(t, afterStore, threadID, model.ThreadIdle)
	expectNoTitlerCall(t, afterTitler, "ordinary turn 2 after resumed turn 1 already refined")
}

func TestFirstTurnRefineSurvivesCrashRestartWithoutPausedTurn(t *testing.T) {
	dir := t.TempDir()
	gate := &gatedReplyTurn{started: make(chan struct{}, 1), release: make(chan struct{}), reply: "unused"}
	beforeTitler := newQueuedTitler("Slack Issue Investigation")
	before, beforeStore := newRestartableTitlerServer(t, dir, gate, beforeTitler)
	tsBefore := httptest.NewServer(before.Handler())
	defer tsBefore.Close()

	var pOut struct{ Project model.Project }
	_, raw := postJSONForTest(t, tsBefore.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	_ = json.Unmarshal(raw, &pOut)
	var tOut struct{ Thread model.Thread }
	_, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads", map[string]any{
		"projectId":   pOut.Project.ID,
		"model":       "agy/gemini-4-neon-high",
		"titleStyle":  "custom",
		"titleFormat": "English keywords only max up to three words without a verb",
	})
	_ = json.Unmarshal(raw, &tOut)
	threadID := tOut.Thread.ID

	_, _ = postJSONForTest(t, tsBefore.URL, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt":     "https://anymorph-inc.slack.com/archives/C0C6N1T4C2E/p1797394562625279 이슈 조사해",
		"background": true,
	})
	<-gate.started
	<-beforeTitler.calls
	waitStoredTitle(t, beforeStore, threadID, "Slack Issue Investigation")

	// Simulate an ungraceful crash: stop before's goroutine, then clear PausedTurn while keeping ThreadRunning.
	before.PauseTurnsForRestart(5 * time.Second)
	if _, err := beforeStore.MarkThread(threadID, func(m *model.Thread) {
		m.Status = model.ThreadRunning
		m.PausedTurn = nil
	}); err != nil {
		t.Fatal(err)
	}

	resumedAgent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "조사 완료. sync_followup 경쟁사 분석 작업 15분 타임아웃 장애 확인."},
		},
	}
	afterTitler := newQueuedTitler("Sync Followup Timeout")
	after, afterStore := newRestartableTitlerServer(t, dir, resumedAgent, afterTitler)
	if n := after.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("resumed turns = %d, want 1", n)
	}
	waitThreadStatus(t, afterStore, threadID, model.ThreadIdle)

	select {
	case req := <-afterTitler.calls:
		if req.CurrentTitle != "Slack Issue Investigation" {
			t.Fatalf("crash-resume refine CurrentTitle = %q, want %q", req.CurrentTitle, "Slack Issue Investigation")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("expected post-turn-1 title refine after ungraceful crash restart")
	}
	waitStoredTitle(t, afterStore, threadID, "Sync Followup Timeout")
}

func TestFirstTurnRefineSkipsPreTitledThreadAfterRestart(t *testing.T) {
	dir := t.TempDir()
	gate := &gatedReplyTurn{started: make(chan struct{}, 1), release: make(chan struct{}), reply: "unused"}
	beforeTitler := newQueuedTitler("덮어쓰면 안 됨")
	before, _ := newRestartableTitlerServer(t, dir, gate, beforeTitler)
	tsBefore := httptest.NewServer(before.Handler())
	defer tsBefore.Close()

	var pOut struct{ Project model.Project }
	_, raw := postJSONForTest(t, tsBefore.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	_ = json.Unmarshal(raw, &pOut)
	var tOut struct{ Thread model.Thread }
	_, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads", map[string]any{
		"projectId": pOut.Project.ID,
		"model":     "agy/gemini-4-neon-high",
		"title":     "일일 헬스체크",
	})
	_ = json.Unmarshal(raw, &tOut)
	threadID := tOut.Thread.ID

	_, _ = postJSONForTest(t, tsBefore.URL, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt":     "점검 시작",
		"background": true,
	})
	<-gate.started
	before.PauseTurnsForRestart(5 * time.Second)

	resumedAgent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "정기 점검 완료."},
		},
	}
	afterTitler := newQueuedTitler("덮어쓰면 안 됨")
	after, afterStore := newRestartableTitlerServer(t, dir, resumedAgent, afterTitler)
	if n := after.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("resumed turns = %d, want 1", n)
	}
	waitThreadStatus(t, afterStore, threadID, model.ThreadIdle)
	expectNoTitlerCall(t, afterTitler, "pre-titled thread after restart")
	th, _ := afterStore.GetThread(threadID)
	if th.Title != "일일 헬스체크" {
		t.Fatalf("stored title = %q, want %q", th.Title, "일일 헬스체크")
	}
}

func TestFirstTurnRefineSurvivesEmptyReplyAndInternalResume(t *testing.T) {
	dir := t.TempDir()
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: ""},
			{text: "조사 완료. User-Agent 누락으로 WAF 403 차단 발생."},
		},
	}
	titler := newQueuedTitler("Issue Investigation", "WAF User-Agent")
	srv, st := newRestartableTitlerServer(t, dir, agent, titler)
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	var pOut struct{ Project model.Project }
	code, raw := postJSONForTest(t, ts.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	if code != http.StatusCreated {
		t.Fatalf("create project = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &pOut)

	var tOut struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads", map[string]any{
		"projectId":   pOut.Project.ID,
		"model":       "agy/gemini-4-neon-high",
		"titleStyle":  "custom",
		"titleFormat": "English keywords only max up to three words without a verb",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &tOut)
	threadID := tOut.Thread.ID

	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt":     "https://anymorph-inc.slack.com/archives/C0C6N1T4C2E/p1 이슈 조사해",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, threadID, model.ThreadIdle)
	<-titler.calls
	waitStoredTitle(t, st, threadID, "Issue Investigation")
	expectNoTitlerCall(t, titler, "empty first reply must wait for non-empty reply")

	th, err := st.GetThread(threadID)
	if err != nil {
		t.Fatal(err)
	}
	lt := newLiveTurnWithLang("ko")
	srv.turnMu.Lock()
	srv.turns[threadID] = lt
	srv.turnMu.Unlock()
	started, err := srv.startTurn(lt, th, "aaron", model.PromptInput{
		Prompt:         "승인이 완료되었습니다. 작업을 이어서 진행하세요.",
		InternalResume: true,
	})
	if err != nil {
		t.Fatalf("internal resume startTurn: %v", err)
	}
	go started.run()
	waitThreadStatus(t, st, threadID, model.ThreadIdle)

	select {
	case req := <-titler.calls:
		if req.CurrentTitle != "Issue Investigation" {
			t.Fatalf("InternalResume refine CurrentTitle = %q, want %q", req.CurrentTitle, "Issue Investigation")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("expected post-turn-1 title refine after InternalResume")
	}
	waitStoredTitle(t, st, threadID, "WAF User-Agent")
}

func TestForkFirstTurnRefreshesDefaultForkTitleOnce(t *testing.T) {
	dir := t.TempDir()
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "인프라 성능 전반 감사 완료."},
			{text: "ClickHouse TTL과 ZSTD 압축 코덱 적용으로 디스크 60% 절감 가능."},
			{text: "쉽게 설명했습니다."},
		},
	}
	titler := newQueuedTitler("Infrastructure Performance Audit", "Infrastructure Performance Audit", "ClickHouse Disk Storage")
	srv, st := newRestartableTitlerServer(t, dir, agent, titler)
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	var pOut struct{ Project model.Project }
	code, raw := postJSONForTest(t, ts.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	if code != http.StatusCreated {
		t.Fatalf("create project = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &pOut)

	var tOut struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads", map[string]any{
		"projectId":   pOut.Project.ID,
		"model":       "agy/gemini-4-neon-high",
		"titleStyle":  "custom",
		"titleFormat": "English keywords only max up to three words without a verb",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &tOut)
	srcID := tOut.Thread.ID

	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+srcID+"/messages", map[string]any{
		"prompt":     "인프라 성능 감사해줘",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send src turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, srcID, model.ThreadIdle)
	<-titler.calls
	<-titler.calls
	waitStoredTitle(t, st, srcID, "Infrastructure Performance Audit")

	var fOut struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+srcID+"/fork", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("fork thread = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &fOut)
	forkID := fOut.Thread.ID
	if !isForkDefaultTitle(fOut.Thread.Title) {
		t.Fatalf("fork initial title = %q, want default fork title", fOut.Thread.Title)
	}
	if fOut.Thread.PendingTitleRefine {
		t.Fatalf("wire fork response must strip PendingTitleRefine")
	}

	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+forkID+"/messages", map[string]any{
		"prompt":     "ClickHouse 디스크 사용량만 따로 줄이는 방법 찾아줘",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send fork turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, forkID, model.ThreadIdle)

	select {
	case req := <-titler.calls:
		if req.CurrentTitle != "" {
			t.Fatalf("fork first turn CurrentTitle = %q, want empty so default (Fork) placeholder is replaced", req.CurrentTitle)
		}
		if !req.OmitIssueKeys || strings.Contains(req.Request, "Active issue") {
			t.Fatalf("fork refine request = %+v, want OmitIssueKeys without Active issue", req)
		}
		if !strings.Contains(req.Request, "ClickHouse") {
			t.Fatalf("fork refine request missing new fork turn: %q", req.Request)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("expected title re-evaluation after fork's first turn")
	}
	waitStoredTitle(t, st, forkID, "ClickHouse Disk Storage")

	// Subsequent ordinary turn on the fork must not re-evaluate again.
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+forkID+"/messages", map[string]any{
		"prompt":     "쉽게 설명해줘",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send fork turn 2 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, forkID, model.ThreadIdle)
	expectNoTitlerCall(t, titler, "ordinary turn 2 on fork after first turn already refined")
}

func TestForkFirstTurnSkipsExplicitTitleAndDisabledAutoRefresh(t *testing.T) {
	dir := t.TempDir()
	agent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "첫 번째 분기 응답 완료."},
			{text: "두 번째 분기 응답 완료."},
			{text: "세 번째 분기 응답 완료."},
		},
	}
	titler := newQueuedTitler("덮어쓰면 안 됨")
	srv, st := newRestartableTitlerServer(t, dir, agent, titler)
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	var pOut struct{ Project model.Project }
	_, raw := postJSONForTest(t, ts.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	_ = json.Unmarshal(raw, &pOut)
	var tOut struct{ Thread model.Thread }
	_, raw = postJSONForTest(t, ts.URL, "/v1/code/threads", map[string]any{
		"projectId": pOut.Project.ID,
		"model":     "agy/gemini-4-neon-high",
		"title":     "원본 스레드",
	})
	_ = json.Unmarshal(raw, &tOut)
	srcID := tOut.Thread.ID

	// 1. Explicit title on fork must not be overwritten.
	var explicitFork struct{ Thread model.Thread }
	code, raw := postJSONForTest(t, ts.URL, "/v1/code/threads/"+srcID+"/fork", map[string]any{"title": "별도 실험"})
	if code != http.StatusCreated {
		t.Fatalf("explicit fork = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &explicitFork)
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+explicitFork.Thread.ID+"/messages", map[string]any{
		"prompt":     "새 실험 진행",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send explicit fork turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, explicitFork.Thread.ID, model.ThreadIdle)
	expectNoTitlerCall(t, titler, "fork created with explicit title")
	if got, _ := st.GetThread(explicitFork.Thread.ID); got.Title != "별도 실험" {
		t.Fatalf("explicit fork title = %q, want %q", got.Title, "별도 실험")
	}

	// 2. Default fork manually renamed before its first turn must stay locked and skip refinement.
	var renamedFork struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+srcID+"/fork", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("renamed fork = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &renamedFork)
	var patchBuf bytes.Buffer
	_ = json.NewEncoder(&patchBuf).Encode(map[string]any{"title": "직접 지정한 분기"})
	patchReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/v1/code/threads/"+renamedFork.Thread.ID, &patchBuf)
	patchReq.Header.Set("Content-Type", "application/json")
	patchReq.Header.Set("X-Morph-Member", "aaron")
	patchResp, err := http.DefaultClient.Do(patchReq)
	if err != nil || patchResp.StatusCode != http.StatusOK {
		t.Fatalf("patch fork title failed: resp=%v err=%v", patchResp, err)
	}
	_ = patchResp.Body.Close()
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+renamedFork.Thread.ID+"/messages", map[string]any{
		"prompt":     "수동 이름 유지 확인",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send renamed fork turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, renamedFork.Thread.ID, model.ThreadIdle)
	expectNoTitlerCall(t, titler, "fork manually renamed before first turn")
	if got, _ := st.GetThread(renamedFork.Thread.ID); got.Title != "직접 지정한 분기" {
		t.Fatalf("renamed fork title = %q, want %q", got.Title, "직접 지정한 분기")
	}

	// 3. Default fork with titleAutoRefresh disabled must stay unchanged.
	var cfgBuf bytes.Buffer
	_ = json.NewEncoder(&cfgBuf).Encode(map[string]any{"titleAutoRefresh": false})
	cfgReq, _ := http.NewRequest(http.MethodPut, ts.URL+"/v1/code/harness/config", &cfgBuf)
	cfgReq.Header.Set("Content-Type", "application/json")
	cfgReq.Header.Set("X-Morph-Member", "aaron")
	cfgResp, err := http.DefaultClient.Do(cfgReq)
	if err != nil || cfgResp.StatusCode != http.StatusOK {
		t.Fatalf("disable titleAutoRefresh failed: resp=%v err=%v", cfgResp, err)
	}
	_ = cfgResp.Body.Close()
	var disabledFork struct{ Thread model.Thread }
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+srcID+"/fork", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("disabled auto-refresh fork = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &disabledFork)
	wantTitle := disabledFork.Thread.Title
	code, raw = postJSONForTest(t, ts.URL, "/v1/code/threads/"+disabledFork.Thread.ID+"/messages", map[string]any{
		"prompt":     "다른 주제로 분기",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send disabled auto-refresh fork turn 1 = %d: %s", code, raw)
	}
	waitThreadStatus(t, st, disabledFork.Thread.ID, model.ThreadIdle)
	expectNoTitlerCall(t, titler, "fork when titleAutoRefresh is off")
	if got, _ := st.GetThread(disabledFork.Thread.ID); got.Title != wantTitle {
		t.Fatalf("disabled auto-refresh fork title = %q, want %q", got.Title, wantTitle)
	}
}

func TestForkFirstTurnRefineSurvivesDaemonRestart(t *testing.T) {
	dir := t.TempDir()
	gate := &gatedReplyTurn{started: make(chan struct{}, 1), release: make(chan struct{}), reply: "unused"}
	beforeTitler := newQueuedTitler("unused")
	before, _ := newRestartableTitlerServer(t, dir, gate, beforeTitler)
	tsBefore := httptest.NewServer(before.Handler())
	defer tsBefore.Close()

	var pOut struct{ Project model.Project }
	_, raw := postJSONForTest(t, tsBefore.URL, "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	_ = json.Unmarshal(raw, &pOut)
	var tOut struct{ Thread model.Thread }
	_, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads", map[string]any{
		"projectId":   pOut.Project.ID,
		"model":       "agy/gemini-4-neon-high",
		"title":       "Infrastructure Performance Audit",
		"titleStyle":  "custom",
		"titleFormat": "English keywords only max up to three words without a verb",
	})
	_ = json.Unmarshal(raw, &tOut)

	var fOut struct{ Thread model.Thread }
	code, raw := postJSONForTest(t, tsBefore.URL, "/v1/code/threads/"+tOut.Thread.ID+"/fork", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("fork thread = %d: %s", code, raw)
	}
	_ = json.Unmarshal(raw, &fOut)
	forkID := fOut.Thread.ID

	code, raw = postJSONForTest(t, tsBefore.URL, "/v1/code/threads/"+forkID+"/messages", map[string]any{
		"prompt":     "Redis 캐시 레이어 분리 설계해줘",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("send fork turn 1 = %d: %s", code, raw)
	}
	<-gate.started
	before.PauseTurnsForRestart(5 * time.Second)

	resumedAgent := &scriptedReplyTurn{
		replies: []struct {
			text   string
			blocks []model.TurnBlock
		}{
			{text: "Redis 캐시 레이어 분리 아키텍처 설계 완료."},
		},
	}
	afterTitler := newQueuedTitler("Redis Cache Layer")
	after, afterStore := newRestartableTitlerServer(t, dir, resumedAgent, afterTitler)
	if n := after.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("resumed turns = %d, want 1", n)
	}
	waitThreadStatus(t, afterStore, forkID, model.ThreadIdle)

	select {
	case req := <-afterTitler.calls:
		if req.CurrentTitle != "" {
			t.Fatalf("restarted fork refine CurrentTitle = %q, want empty", req.CurrentTitle)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("expected fork first-turn title refine after daemon restart")
	}
	waitStoredTitle(t, afterStore, forkID, "Redis Cache Layer")
}
