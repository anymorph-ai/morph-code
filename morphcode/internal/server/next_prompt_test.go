package server

import (
	"context"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// scriptedPrompter suggests a fixed next request and records each turn it was asked about.
type scriptedPrompter struct {
	prompt string
	calls  chan harness.NextPromptRequest
}

func (p *scriptedPrompter) SuggestNextPrompt(_ context.Context, req harness.NextPromptRequest) (string, error) {
	p.calls <- req
	return p.prompt, nil
}

func newNextPromptServer(t *testing.T, adapter harness.Adapter, prompter harness.NextPrompter) *controlServer {
	t.Helper()
	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot:     dataRoot,
		Orchestrator: &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: adapter}},
		Titler:       staticTitler{title: "작업"},
		NextPrompter: prompter,
	})
	srv.nextPromptMinInterval = 0
	c := &controlServer{t: t, ts: httptest.NewServer(srv.Handler()), workspace: workspace}
	t.Cleanup(c.ts.Close)
	var proj struct{ Project model.Project }
	c.must(http.StatusCreated, "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": workspace}, &proj)
	var th struct{ Thread model.Thread }
	c.must(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{"projectId": proj.Project.ID, "model": "agy/gemini-4-neon-high"}, &th)
	c.threadID = th.Thread.ID
	return c
}

func (c *controlServer) storedThread() model.Thread {
	c.t.Helper()
	var out struct{ Threads []model.Thread }
	c.must(http.StatusOK, "GET", "/v1/code/threads", nil, &out)
	for _, th := range out.Threads {
		if th.ID == c.threadID {
			return th
		}
	}
	c.t.Fatalf("thread %s is not listed", c.threadID)
	return model.Thread{}
}

// A turn that answers leaves a suggested next request on the thread, and the member's next request clears it.
func TestAnsweredTurnSuggestsTheNextRequest(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "배포 ㄱㄱ", calls: make(chan harness.NextPromptRequest, 4)}
	c := newNextPromptServer(t, agent, prompter)
	stream := c.stream()
	c.send("제목 버그 고쳐줘")

	got := <-prompter.calls
	if got.Request != "제목 버그 고쳐줘" || got.Reply == "" || got.ThreadID != c.threadID || got.MemberID != "aaron" {
		t.Fatalf("prompter asked %+v, want the turn's request and reply", got)
	}
	ev := stream.next("next_prompt")
	if ev.Thread == nil || ev.Thread.NextPrompt != "배포 ㄱㄱ" {
		t.Fatalf("next_prompt event thread %+v, want the suggestion", ev.Thread)
	}
	if th := c.storedThread(); th.NextPrompt != "배포 ㄱㄱ" {
		t.Fatalf("stored next prompt %q, want the suggestion", th.NextPrompt)
	}

	agent.hold(1)
	c.send("배포 ㄱㄱ")
	deadline := time.Now().Add(5 * time.Second)
	for c.storedThread().NextPrompt != "" {
		if time.Now().After(deadline) {
			t.Fatal("the next request kept the old suggestion")
		}
		time.Sleep(20 * time.Millisecond)
	}
	agent.releaseOne(t)
}

// Without a Morph server to ask, a turn ends without a suggestion.
func TestTurnWithoutAPrompterLeavesNoSuggestion(t *testing.T) {
	agent := newTurnScript()
	c := newNextPromptServer(t, agent, nil)
	stream := c.stream()
	c.send("안녕")
	stream.next("done")
	if th := c.storedThread(); th.NextPrompt != "" {
		t.Fatalf("next prompt %q, want none", th.NextPrompt)
	}
}

func TestNextPromptReadsEarlierTurns(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "배포 ㄱㄱ", calls: make(chan harness.NextPromptRequest, 4)}
	c := newNextPromptServer(t, agent, prompter)
	stream := c.stream()
	c.send("첫 요청 ㄱㄱ")
	first := <-prompter.calls
	if len(first.Earlier) != 0 {
		t.Fatalf("first turn earlier %+v, want none", first.Earlier)
	}
	stream.next("next_prompt")

	c.send("두 번째 요청")
	second := <-prompter.calls
	if len(second.Earlier) != 1 || second.Earlier[0].Request != "첫 요청 ㄱㄱ" || !strings.HasPrefix(second.Earlier[0].Reply, "answered:") {
		t.Fatalf("second turn earlier %+v, want the first turn", second.Earlier)
	}
	if second.Request != "두 번째 요청" {
		t.Fatalf("second turn request %q", second.Request)
	}
}

func TestNextPromptUsesOnlyActiveGoalAndMemberCorrections(t *testing.T) {
	goal := &model.ThreadGoal{Text: "로그인 개선", Status: model.GoalStatusActive, Criteria: []string{"지연 100ms 이하"}}
	steps := []model.TurnBlock{
		{Kind: model.BlockUserInput, Content: "서버만"},
		{Kind: model.BlockThinking, Content: "private"},
		{Kind: model.BlockUserInput, Content: "배포는 하지 마"},
	}
	req := nextPromptRequest(model.Thread{Goal: goal}, "고쳐줘", "수정 완료", steps)
	if !strings.Contains(req.Goal, goal.Text) || !strings.Contains(req.Goal, goal.Criteria[0]) {
		t.Errorf("missing goal or criteria: %q", req.Goal)
	}
	if !strings.HasPrefix(req.Request, "고쳐줘") || !strings.Contains(req.Request, "서버만") || !strings.HasSuffix(req.Request, "배포는 하지 마") || strings.Contains(req.Request, "private") {
		t.Errorf("unexpected request: %q", req.Request)
	}
	for _, status := range []string{model.GoalStatusPaused, model.GoalStatusCompleted} {
		goal.Status = status
		if nextPromptRequest(model.Thread{Goal: goal}, "ok", "done", nil).Goal != "" {
			t.Errorf("included %s goal", status)
		}
	}
}

type scriptedDistiller struct {
	summary string
	calls   chan harness.NextPromptProfileRequest
	gate    chan struct{}
}

func (d *scriptedDistiller) DistillNextPromptProfile(_ context.Context, req harness.NextPromptProfileRequest) (string, error) {
	if d.gate != nil {
		<-d.gate
	}
	d.calls <- req
	return d.summary, nil
}

func newNextPromptLearningServer(t *testing.T, adapter harness.Adapter, prompter harness.NextPrompter, distiller harness.NextPromptProfileDistiller) (*controlServer, *Server, *store.Store) {
	t.Helper()
	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot:            dataRoot,
		Orchestrator:        &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: adapter}},
		Titler:              staticTitler{title: "작업"},
		NextPrompter:        prompter,
		NextPromptDistiller: distiller,
	})
	srv.nextPromptDistillCooldown = 0
	srv.nextPromptMinInterval = 0
	c := &controlServer{t: t, ts: httptest.NewServer(srv.Handler()), workspace: workspace}
	t.Cleanup(c.ts.Close)
	var proj struct{ Project model.Project }
	c.must(http.StatusCreated, "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": workspace}, &proj)
	var th struct{ Thread model.Thread }
	c.must(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{"projectId": proj.Project.ID, "model": "agy/gemini-4-neon-high"}, &th)
	c.threadID = th.Thread.ID
	return c, srv, st
}

func TestNextPromptFeedbackCaptureAndInjection(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "배포 ㄱㄱ", calls: make(chan harness.NextPromptRequest, 8)}
	c, _, st := newNextPromptLearningServer(t, agent, prompter, nil)
	stream := c.stream()

	// Turn 1: produces suggestion "배포 ㄱㄱ".
	c.send("버그 고쳐줘")
	<-prompter.calls
	stream.next("next_prompt")

	// Turn 2: exact accept of "배포 ㄱㄱ".
	c.send("배포 ㄱㄱ")
	turn2Req := <-prompter.calls
	stream.next("next_prompt")
	if len(turn2Req.RecentFeedback) != 1 || turn2Req.RecentFeedback[0].Outcome != model.NextPromptOutcomeExact ||
		turn2Req.RecentFeedback[0].Suggested != "배포 ㄱㄱ" || turn2Req.RecentFeedback[0].Actual != "배포 ㄱㄱ" ||
		!strings.HasPrefix(turn2Req.RecentFeedback[0].PrevReply, "answered:") {
		t.Fatalf("turn 2 feedback = %+v, want exact accept with prev reply", turn2Req.RecentFeedback)
	}

	// Turn 3: minor edit.
	c.send("배포까지 ㄱㄱ")
	turn3Req := <-prompter.calls
	stream.next("next_prompt")
	if len(turn3Req.RecentFeedback) != 2 || turn3Req.RecentFeedback[0].Outcome != model.NextPromptOutcomeEdited {
		t.Fatalf("turn 3 feedback = %+v, want edited newest first", turn3Req.RecentFeedback)
	}

	// Turn 4: unrelated prompt -> ignored, and secrets must be redacted before storage.
	c.send("왜 토큰 sk-ant-api03-1234567890abcdef1234567890 안되지?")
	<-prompter.calls
	stream.next("next_prompt")

	rows := st.ListNextPromptFeedback("aaron", 10)
	if len(rows) != 3 {
		t.Fatalf("stored feedback count = %d, want 3", len(rows))
	}
	if rows[0].Outcome != model.NextPromptOutcomeIgnored || strings.Contains(rows[0].Actual, "sk-ant-api03") || !strings.Contains(rows[0].Actual, "[REDACTED_ANTHROPIC_KEY]") {
		t.Fatalf("latest feedback = %+v, want ignored and redacted", rows[0])
	}
}

func TestNextPromptProfileBootstrapDistillationIsolationAndReuse(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "테스트 돌려줘", calls: make(chan harness.NextPromptRequest, 8)}
	distiller := &scriptedDistiller{
		summary: "Voice: 한국어 반말, 짧고 핵심만\nTiki-taka: 설명 끝나면 왜 안되는지 파고들고 바로 구현 요청",
		calls:   make(chan harness.NextPromptProfileRequest, 4),
		gate:    make(chan struct{}),
	}
	c, srv, st := newNextPromptLearningServer(t, agent, prompter, distiller)
	srv.nextPromptMinFeedbackRefresh = 2
	th, err := st.GetThread(c.threadID)
	if err != nil {
		t.Fatalf("active thread missing: %v", err)
	}

	// Seed another real thread for Aaron with 3 real follow-up transitions.
	pastThread, err := st.CreateThread(model.Thread{
		ProjectID: th.ProjectID,
		MemberID:  "aaron",
		Title:     "과거 대화",
		Model:     "agy/gemini-4-neon-high",
		Status:    model.ThreadIdle,
	})
	if err != nil {
		t.Fatalf("CreateThread(past): %v", err)
	}
	seedMsgs := []struct{ role, content string }{
		{"user", "원인 찾아줘"},
		{"assistant", "캐시 키 충돌입니다."},
		{"user", "그럼 바로 고쳐줘"},
		{"assistant", "수정 완료했습니다."},
		{"user", "테스트도 돌려봐"},
		{"assistant", "테스트 통과했습니다."},
		{"user", "PR 올려줘"},
	}
	for _, sm := range seedMsgs {
		if _, err := st.AppendMessage(model.Message{ThreadID: pastThread.ID, Role: sm.role, Content: sm.content}); err != nil {
			t.Fatalf("AppendMessage: %v", err)
		}
	}

	// Seed threads that MUST NOT leak into Aaron's profile or transitions:
	// 1. Another member ("bob")
	bobThread, _ := st.CreateThread(model.Thread{ProjectID: "proj-bob", MemberID: "bob", Title: "Bob", Status: model.ThreadIdle})
	_, _ = st.AppendMessage(model.Message{ThreadID: bobThread.ID, Role: "assistant", Content: "Bob reply"})
	_, _ = st.AppendMessage(model.Message{ThreadID: bobThread.ID, Role: "user", Content: "BOB_PRIVATE_PROMPT"})
	_, _ = st.SaveNextPromptProfile(model.NextPromptProfile{MemberID: "bob", Summary: "BOB_PROFILE"})
	// 2. Scheduled automated thread for Aaron
	schedThread, _ := st.CreateThread(model.Thread{ProjectID: th.ProjectID, MemberID: "aaron", ScheduleID: "sch-1", Title: "Cron", Status: model.ThreadIdle})
	_, _ = st.AppendMessage(model.Message{ThreadID: schedThread.ID, Role: "assistant", Content: "Cron reply"})
	_, _ = st.AppendMessage(model.Message{ThreadID: schedThread.ID, Role: "user", Content: "CRON_AUTOMATED_PROMPT"})
	// 3. Hidden side chat for Aaron
	sideThread, _ := st.CreateThread(model.Thread{ProjectID: th.ProjectID, MemberID: "aaron", Kind: model.ThreadKindSide, Title: "Side", Status: model.ThreadIdle})
	_, _ = st.AppendMessage(model.Message{ThreadID: sideThread.ID, Role: "assistant", Content: "Side reply"})
	_, _ = st.AppendMessage(model.Message{ThreadID: sideThread.ID, Role: "user", Content: "SIDE_THROW_AWAY"})

	stream := c.stream()
	// Turn 1: no distilled profile yet, so cold-start cross-thread transitions are attached,
	// and background distillation bootstraps Aaron's profile.
	c.send("지금 구조 어때?")
	turn1Req := <-prompter.calls
	if turn1Req.MemberProfile != "" {
		t.Fatalf("expected empty profile before bootstrap, got %q", turn1Req.MemberProfile)
	}
	if len(turn1Req.RecentTransitions) != 3 {
		t.Fatalf("cold-start transitions = %+v, want 3 from Aaron's past thread", turn1Req.RecentTransitions)
	}
	for _, tr := range turn1Req.RecentTransitions {
		if strings.Contains(tr.MemberFollowUp, "BOB_PRIVATE") || strings.Contains(tr.MemberFollowUp, "CRON_") || strings.Contains(tr.MemberFollowUp, "SIDE_") {
			t.Fatalf("leaked ineligible transition: %+v", tr)
		}
	}
	close(distiller.gate)

	select {
	case distillReq := <-distiller.calls:
		if distillReq.MemberID != "aaron" || len(distillReq.Transitions) != 3 {
			t.Fatalf("distill req = %+v, want aaron with 3 transitions", distillReq)
		}
		for _, tr := range distillReq.Transitions {
			if strings.Contains(tr.MemberFollowUp, "BOB_PRIVATE") || strings.Contains(tr.MemberFollowUp, "CRON_") || strings.Contains(tr.MemberFollowUp, "SIDE_") {
				t.Fatalf("distill leaked ineligible transition: %+v", tr)
			}
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for background profile bootstrap")
	}
	stream.next("next_prompt")

	// Wait briefly for SaveNextPromptProfile to commit after DistillNextPromptProfile returned.
	deadline := time.Now().Add(5 * time.Second)
	for {
		if prof, ok := st.GetNextPromptProfile("aaron"); ok && prof.Summary == distiller.summary {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("timed out waiting for saved next prompt profile")
		}
		time.Sleep(15 * time.Millisecond)
	}

	// Turn 2: distilled profile is now injected into NextPromptRequest, and 1 feedback reaction is below threshold (2).
	c.send("그럼 적용해줘")
	turn2Req := <-prompter.calls
	if turn2Req.MemberProfile != distiller.summary {
		t.Fatalf("turn 2 MemberProfile = %q, want %q", turn2Req.MemberProfile, distiller.summary)
	}
	stream.next("next_prompt")
	select {
	case extra := <-distiller.calls:
		t.Fatalf("unexpected re-distillation below refresh threshold: %+v", extra)
	case <-time.After(150 * time.Millisecond):
	}

	// Turn 3: 2nd feedback reaction hits nextPromptMinFeedbackRefresh and triggers incremental refinement with ExistingProfile.
	c.send("테스트 돌려줘")
	<-prompter.calls
	stream.next("next_prompt")
	select {
	case refineReq := <-distiller.calls:
		if refineReq.ExistingProfile != distiller.summary || len(refineReq.Feedback) < 2 {
			t.Fatalf("refine req = %+v, want existing profile and >=2 feedback entries", refineReq)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for incremental profile refresh")
	}
}

func TestNextPromptSkipsSubagentScheduleAndWorkflowThreads(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "배포 ㄱㄱ", calls: make(chan harness.NextPromptRequest, 8)}
	c, srv, st := newNextPromptLearningServer(t, agent, prompter, nil)
	baseTh, err := st.GetThread(c.threadID)
	if err != nil {
		t.Fatalf("base thread: %v", err)
	}

	// 1. Child/subagent thread with ParentThreadID != "" (e.g. swarm worker or delegated child).
	childTh, err := st.CreateThread(model.Thread{
		ProjectID:      baseTh.ProjectID,
		MemberID:       "aaron",
		ParentThreadID: baseTh.ID,
		Title:          "swarm: worker-1",
		Model:          "agy/gemini-4-neon-high",
		Status:         model.ThreadIdle,
	})
	if err != nil {
		t.Fatalf("CreateThread(child): %v", err)
	}

	// 2. Scheduled background thread (ScheduleID != "").
	schedTh, err := st.CreateThread(model.Thread{
		ProjectID:  baseTh.ProjectID,
		MemberID:   "aaron",
		ScheduleID: "sch-nightly",
		Title:      "Nightly audit",
		Model:      "agy/gemini-4-neon-high",
		Status:     model.ThreadIdle,
	})
	if err != nil {
		t.Fatalf("CreateThread(schedule): %v", err)
	}

	// 3. Automated workflow run thread.
	wfTh, err := st.CreateThread(model.Thread{
		ProjectID: baseTh.ProjectID,
		MemberID:  "aaron",
		Title:     "PR Triage Workflow",
		Model:     "agy/gemini-4-neon-high",
		Status:    model.ThreadIdle,
	})
	if err != nil {
		t.Fatalf("CreateThread(workflow): %v", err)
	}
	if _, err := st.CreateWorkflow(model.WorkflowDefinition{
		ID:          "wf-1",
		ProjectID:   baseTh.ProjectID,
		MemberID:    "aaron",
		Name:        "PR Triage Workflow",
		TriggerType: model.WorkflowTriggerManual,
	}); err != nil {
		t.Fatalf("CreateWorkflow: %v", err)
	}
	if _, err := st.CreateWorkflowRun(model.WorkflowRun{
		ID:         "wfr-1",
		WorkflowID: "wf-1",
		MemberID:   "aaron",
		ThreadID:   wfTh.ID,
		Status:     model.WorkflowRunRunning,
	}); err != nil {
		t.Fatalf("CreateWorkflowRun: %v", err)
	}

	for _, tc := range []struct {
		name     string
		threadID string
	}{
		{"child_parent_thread_id", childTh.ID},
		{"scheduled_thread", schedTh.ID},
		{"workflow_run_thread", wfTh.ID},
	} {
		t.Run(tc.name, func(t *testing.T) {
			tcCtrl := &controlServer{t: t, ts: c.ts, workspace: c.workspace, threadID: tc.threadID}
			stream := tcCtrl.stream()
			tcCtrl.send("자동 작업 실행")
			stream.next("done")
			select {
			case got := <-prompter.calls:
				t.Fatalf("expected %s to skip SuggestNextPrompt, got %+v", tc.name, got)
			case <-time.After(150 * time.Millisecond):
			}
			gotTh, err := st.GetThread(tc.threadID)
			if err != nil {
				t.Fatal(err)
			}
			if gotTh.NextPrompt != "" {
				t.Fatalf("expected empty NextPrompt for %s, got %q", tc.name, gotTh.NextPrompt)
			}
		})
	}

	// 4. Scheduled user message fired into an existing interactive thread must also be skipped.
	if _, err := st.AppendMessage(model.Message{
		ThreadID:   baseTh.ID,
		Role:       "user",
		Content:    "scheduled check",
		ScheduleID: "sch-followup",
	}); err != nil {
		t.Fatalf("AppendMessage(scheduled): %v", err)
	}
	if srv.isNextPromptTriggerEligible(baseTh.ID, "aaron") {
		t.Fatal("expected thread whose latest user message has ScheduleID to be ineligible")
	}
}

func TestNextPromptPerThreadCooldownAndInFlightDedup(t *testing.T) {
	agent := newTurnScript()
	prompter := &scriptedPrompter{prompt: "배포 ㄱㄱ", calls: make(chan harness.NextPromptRequest, 8)}

	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot:     dataRoot,
		Orchestrator: &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: agent}},
		Titler:       staticTitler{title: "작업"},
		NextPrompter: prompter,
	})
	if srv.nextPromptMinInterval != defaultNextPromptMinInterval {
		t.Fatalf("default nextPromptMinInterval = %v, want %v", srv.nextPromptMinInterval, defaultNextPromptMinInterval)
	}

	c := &controlServer{t: t, ts: httptest.NewServer(srv.Handler()), workspace: workspace}
	t.Cleanup(c.ts.Close)
	var proj struct{ Project model.Project }
	c.must(http.StatusCreated, "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": workspace}, &proj)
	var th struct{ Thread model.Thread }
	c.must(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{"projectId": proj.Project.ID, "model": "agy/gemini-4-neon-high"}, &th)
	c.threadID = th.Thread.ID
	stream := c.stream()

	// Turn 1 triggers SuggestNextPrompt.
	c.send("첫 요청")
	<-prompter.calls
	stream.next("next_prompt")

	// Rapid Turn 2 within the 15s cooldown is debounced and does not invoke prompter.
	c.send("바로 이어서 두 번째 요청")
	stream.next("done")
	select {
	case extra := <-prompter.calls:
		t.Fatalf("expected rapid second turn within cooldown to be skipped, got %+v", extra)
	case <-time.After(150 * time.Millisecond):
	}

	// Lower cooldown and wait for it to elapse; Turn 3 triggers SuggestNextPrompt again.
	srv.nextPromptGuardMu.Lock()
	srv.nextPromptMinInterval = 40 * time.Millisecond
	srv.nextPromptGuardMu.Unlock()
	time.Sleep(60 * time.Millisecond)

	c.send("쿨다운 지난 후 요청")
	select {
	case <-prompter.calls:
	case <-time.After(5 * time.Second):
		t.Fatal("expected turn after cooldown elapsed to trigger SuggestNextPrompt")
	}
	stream.next("next_prompt")

	// Verify concurrent duplicate triggers on the same thread are deduplicated even when minInterval == 0.
	gate := make(chan struct{})
	started := make(chan struct{}, 2)
	var concurrentCalls atomic.Int32
	blockingPrompter := wrapServerNextPrompter(srv, nextPromptFunc(func(ctx context.Context, req harness.NextPromptRequest) (string, error) {
		concurrentCalls.Add(1)
		started <- struct{}{}
		<-gate
		return "ok", nil
	}))
	srv.nextPromptGuardMu.Lock()
	srv.nextPromptMinInterval = 0
	srv.nextPromptGuardMu.Unlock()

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = blockingPrompter.SuggestNextPrompt(context.Background(), harness.NextPromptRequest{
			MemberID: "aaron",
			ThreadID: c.threadID,
			Request:  "a",
			Reply:    "b",
		})
	}()
	<-started
	go func() {
		defer wg.Done()
		_, _ = blockingPrompter.SuggestNextPrompt(context.Background(), harness.NextPromptRequest{
			MemberID: "aaron",
			ThreadID: c.threadID,
			Request:  "a",
			Reply:    "b",
		})
	}()
	time.Sleep(50 * time.Millisecond)
	close(gate)
	wg.Wait()
	if concurrentCalls.Load() != 1 {
		t.Fatalf("expected concurrent duplicate triggers to dedup to 1 call, got %d", concurrentCalls.Load())
	}
}

type nextPromptFunc func(ctx context.Context, req harness.NextPromptRequest) (string, error)

func (f nextPromptFunc) SuggestNextPrompt(ctx context.Context, req harness.NextPromptRequest) (string, error) {
	return f(ctx, req)
}
