package server

import (
	"context"
	"errors"
	"net/http"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// heldAdapter holds each turn until the test releases it, then answers or fails as the test says.
type heldAdapter struct {
	mu      sync.Mutex
	release chan error
	started chan struct{}
}

func (a *heldAdapter) arm() {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.release = make(chan error, 1)
	a.started = make(chan struct{})
}

func (a *heldAdapter) waitStarted(t *testing.T) {
	t.Helper()
	a.mu.Lock()
	started := a.started
	a.mu.Unlock()
	select {
	case <-started:
	case <-time.After(5 * time.Second):
		t.Fatal("the turn never started")
	}
}

func (a *heldAdapter) finish(err error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.release <- err
}

func (a *heldAdapter) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	a.mu.Lock()
	release, started := a.release, a.started
	a.mu.Unlock()
	close(started)
	select {
	case err := <-release:
		if err != nil {
			return nil, err
		}
	case <-ctx.Done():
		return nil, ctx.Err()
	}
	return &harness.TurnResult{ResponseText: "done: " + req.Prompt, EstimatedTokens: 10}, nil
}

func (a *heldAdapter) Close() error { return nil }

func newHeldSnoozeHarness(t *testing.T) (*inProcessHarness, *heldAdapter) {
	t.Helper()
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	pool := router.NewProviderStore()
	adapter := &heldAdapter{}
	orch := &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: adapter}}
	srv := New(st, pool, Options{DataRoot: tmp, APIToken: "test-secret", Orchestrator: orch, LocalOnly: true})
	return &inProcessHarness{t: t, srv: srv, st: st}, adapter
}

func newSnoozeThread(t *testing.T, h *inProcessHarness, title string) string {
	t.Helper()
	status, proj := h.call("aaron", "POST", "/v1/code/projects", map[string]any{"name": "Repo " + title, "workspacePath": t.TempDir()})
	if status != http.StatusCreated {
		t.Fatalf("create project: %d %v", status, proj)
	}
	_, thRes := h.call("aaron", "POST", "/v1/code/threads", map[string]any{"projectId": field(proj, "project", "id").(string), "title": title})
	return field(thRes, "thread", "id").(string)
}

func TestWakeSnoozeForAttentionOnTheThread(t *testing.T) {
	now := "2026-12-09T05:00:00Z"

	timed := model.Thread{SnoozedUntil: "2099-01-01T00:00:00Z", ReviewScheduleID: "old", ReviewRunID: "old"}
	if !timed.WakeSnoozeForAttention(now) {
		t.Fatal("a time-snoozed thread must wake")
	}
	if timed.SnoozedUntil != "" || timed.ReviewRequestedAt != now || timed.ReviewReason != model.ReviewReasonSnoozeInterrupted || timed.ReviewScheduleID != "" || timed.ReviewRunID != "" {
		t.Fatalf("woken thread must enter Review as snooze_interrupted, got %+v", timed)
	}

	linked := model.Thread{SnoozedUntil: "2099-01-01T00:00:00Z", SnoozedScheduleID: "sch-1"}
	if !linked.WakeSnoozeForAttention(now) || linked.SnoozedScheduleID != "" || linked.SnoozedUntil != "" {
		t.Fatalf("a schedule-snoozed thread must wake too, got %+v", linked)
	}

	awake := model.Thread{ReviewReason: model.ReviewReasonScheduledRun, ReviewRequestedAt: "earlier"}
	if awake.WakeSnoozeForAttention(now) || awake.ReviewReason != model.ReviewReasonScheduledRun || awake.ReviewRequestedAt != "earlier" {
		t.Fatalf("a thread that is not snoozed must stay as it is, got %+v", awake)
	}

	archived := model.Thread{SnoozedUntil: "2099-01-01T00:00:00Z", ArchivedAt: "earlier"}
	if archived.WakeSnoozeForAttention(now) || archived.ReviewRequestedAt != "" {
		t.Fatalf("an archived thread must not enter Review, got %+v", archived)
	}
}

func TestApprovalAndQuestionWakeASnoozedThread(t *testing.T) {
	h := newInProcessSnoozeHarness(t)
	future := time.Now().Add(6 * time.Hour).UTC().Format(time.RFC3339)

	// 1. An approval request ends a time snooze and surfaces the thread in Review.
	approvalThread := newSnoozeThread(t, h, "Needs approval")
	if status, res := h.call("aaron", "POST", "/v1/code/threads/"+approvalThread+"/snooze", map[string]any{"until": future}); status != http.StatusOK {
		t.Fatalf("snooze failed: %d %v", status, res)
	}
	h.srv.notifyApproval(model.Approval{ID: "apr-1", ThreadID: approvalThread, MemberID: "aaron", Title: "Run deploy"})
	th, _ := h.st.GetThread(approvalThread)
	if th.SnoozedUntil != "" || th.ReviewRequestedAt == "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("an approval must wake the snoozed thread into Review, got %+v", th)
	}

	// 2. A question does the same.
	questionThread := newSnoozeThread(t, h, "Needs answer")
	_, _ = h.call("aaron", "POST", "/v1/code/threads/"+questionThread+"/snooze", map[string]any{"until": future})
	h.srv.notifyQuestion(model.UserQuestion{ID: "q-1", ThreadID: questionThread, MemberID: "aaron", Title: "Which branch?"})
	th, _ = h.st.GetThread(questionThread)
	if th.SnoozedUntil != "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("a question must wake the snoozed thread into Review, got %+v", th)
	}

	// 3. A thread waiting on a wakeup schedule wakes too, and the schedule still runs later.
	linkedThread := newSnoozeThread(t, h, "Linked")
	status, snoozed := h.call("aaron", "POST", "/v1/code/threads/"+linkedThread+"/snooze", map[string]any{"afterSeconds": 3600, "prompt": "check CI"})
	if status != http.StatusOK {
		t.Fatalf("smart snooze failed: %d %v", status, snoozed)
	}
	schedID := field(snoozed, "schedule", "id").(string)
	h.srv.notifyApproval(model.Approval{ID: "apr-2", ThreadID: linkedThread, MemberID: "aaron", Title: "Push branch"})
	th, _ = h.st.GetThread(linkedThread)
	if th.SnoozedScheduleID != "" || th.SnoozedUntil != "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("an approval must wake a schedule-snoozed thread, got %+v", th)
	}
	if sc, err := h.st.GetSchedule(schedID); err != nil || !sc.Enabled || sc.NextRunAt == "" {
		t.Fatalf("the wakeup schedule must stay and still run, got %+v err=%v", sc, err)
	}

	// 4. A thread that is not snoozed does not enter Review because of an approval.
	plainThread := newSnoozeThread(t, h, "Plain")
	h.srv.notifyApproval(model.Approval{ID: "apr-3", ThreadID: plainThread, MemberID: "aaron", Title: "Run tests"})
	if th, _ = h.st.GetThread(plainThread); th.ReviewRequestedAt != "" || th.ReviewReason != "" {
		t.Fatalf("an approval in a thread that is not snoozed must not request Review, got %+v", th)
	}
}

func TestSnoozedRunningThreadStaysHiddenWhenItCompletesAndWakesWhenItFails(t *testing.T) {
	h, adapter := newHeldSnoozeHarness(t)
	future := time.Now().Add(6 * time.Hour).UTC().Format(time.RFC3339)

	// 1. Snoozed while its turn runs, the thread stays snoozed when the turn completes.
	doneThread := newSnoozeThread(t, h, "Long task")
	adapter.arm()
	if status, res := h.call("aaron", "POST", "/v1/code/threads/"+doneThread+"/messages", map[string]any{"prompt": "run the migration", "background": true}); status >= 300 {
		t.Fatalf("send failed: %d %v", status, res)
	}
	adapter.waitStarted(t)
	if status, res := h.call("aaron", "POST", "/v1/code/threads/"+doneThread+"/snooze", map[string]any{"until": future}); status != http.StatusOK {
		t.Fatalf("snooze failed: %d %v", status, res)
	}
	adapter.finish(nil)
	h.waitIdle(doneThread)
	th, _ := h.st.GetThread(doneThread)
	if th.SnoozedUntil == "" || th.ReviewRequestedAt != "" {
		t.Fatalf("a completed turn must leave the snooze in place, got status=%s until=%q review=%q", th.Status, th.SnoozedUntil, th.ReviewRequestedAt)
	}

	// 2. A turn that fails ends the snooze and surfaces the thread in Review.
	failThread := newSnoozeThread(t, h, "Will fail")
	adapter.arm()
	if status, res := h.call("aaron", "POST", "/v1/code/threads/"+failThread+"/messages", map[string]any{"prompt": "deploy", "background": true}); status >= 300 {
		t.Fatalf("send failed: %d %v", status, res)
	}
	adapter.waitStarted(t)
	_, _ = h.call("aaron", "POST", "/v1/code/threads/"+failThread+"/snooze", map[string]any{"until": future})
	adapter.finish(errors.New("deploy script exited 1"))
	h.waitIdle(failThread)
	th, _ = h.st.GetThread(failThread)
	if th.Status != model.ThreadError || th.SnoozedUntil != "" || th.ReviewRequestedAt == "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("a failed turn must wake the snoozed thread into Review, got status=%s until=%q reason=%q", th.Status, th.SnoozedUntil, th.ReviewReason)
	}
}

func TestIndefiniteSnoozeStaysUntilWokenByHandOrAttention(t *testing.T) {
	h := newInProcessSnoozeHarness(t)
	const forever = "9999-12-31T23:59:59Z"
	threadID := newSnoozeThread(t, h, "Parked")

	status, res := h.call("aaron", "POST", "/v1/code/threads/"+threadID+"/snooze", map[string]any{"until": forever})
	if status != http.StatusOK || field(res, "thread", "snoozedUntil") != forever {
		t.Fatalf("indefinite snooze must be accepted as is, got %d %v", status, res)
	}

	// The sweep that wakes due snoozes leaves it alone, however far ahead it looks.
	h.srv.wakeDueSnoozes(time.Now().Add(50 * 365 * 24 * time.Hour))
	if th, _ := h.st.GetThread(threadID); th.SnoozedUntil != forever || th.ReviewRequestedAt != "" {
		t.Fatalf("an indefinite snooze must not expire, got %+v", th)
	}

	// It still wakes early when the thread needs the member.
	h.srv.notifyQuestion(model.UserQuestion{ID: "q-9", ThreadID: threadID, MemberID: "aaron", Title: "Continue?"})
	if th, _ := h.st.GetThread(threadID); th.SnoozedUntil != "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("a question must wake an indefinitely snoozed thread, got %+v", th)
	}

	// And the member can wake it by hand.
	_, _ = h.call("aaron", "PATCH", "/v1/code/threads/"+threadID, map[string]any{"snoozedUntil": forever})
	status, res = h.call("aaron", "PATCH", "/v1/code/threads/"+threadID, map[string]any{"snoozedUntil": nil})
	if status != http.StatusOK || field(res, "thread", "snoozedUntil") != nil {
		t.Fatalf("expected unsnooze, got %d %v", status, res)
	}
}
