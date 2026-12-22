package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type inProcessHarness struct {
	t   *testing.T
	srv *Server
	st  *store.Store
}

func newInProcessSnoozeHarness(t *testing.T) *inProcessHarness {
	t.Helper()
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	pool := router.NewProviderStore()
	orch := &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: stubAdapter{}}}
	srv := New(st, pool, Options{DataRoot: tmp, APIToken: "test-secret", Orchestrator: orch, LocalOnly: true})
	return &inProcessHarness{t: t, srv: srv, st: st}
}

func (h *inProcessHarness) call(member, method, path string, body any) (int, map[string]any) {
	h.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		_ = json.NewEncoder(&buf).Encode(body)
	}
	req := httptest.NewRequest(method, "http://127.0.0.1:4410"+path, &buf)
	req.RemoteAddr = "127.0.0.1:12345"
	req.Header.Set("Authorization", "Bearer test-secret")
	req.Header.Set("X-Morph-Member", member)
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.srv.Handler().ServeHTTP(rec, req)
	out := map[string]any{}
	_ = json.Unmarshal(rec.Body.Bytes(), &out)
	return rec.Code, out
}

func (h *inProcessHarness) waitIdle(threadID string) {
	h.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for h.srv.turnFor(threadID) != nil {
		if time.Now().After(deadline) {
			h.t.Fatalf("turn in %s did not finish", threadID)
		}
		time.Sleep(10 * time.Millisecond)
	}
}

func TestSmartSnoozeScheduleWakeupAndReviewLifecycle(t *testing.T) {
	h := newInProcessSnoozeHarness(t)

	status, proj := h.call("aaron", "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": t.TempDir()})
	if status != http.StatusCreated {
		t.Fatalf("create project: %d %v", status, proj)
	}
	projectID := field(proj, "project", "id").(string)
	_, thRes := h.call("aaron", "POST", "/v1/code/threads", map[string]any{"projectId": projectID, "title": "Deploy PR #42"})
	threadID := field(thRes, "thread", "id").(string)

	// 1. Smart snooze with a prompt creates a one-shot snooze_wakeup schedule and links the thread.
	status, snoozed := h.call("aaron", "POST", "/v1/code/threads/"+threadID+"/snooze", map[string]any{
		"afterSeconds": 60,
		"prompt":       "CI와 PR 코멘트 상태를 확인해 줘",
		"title":        "PR #42 체크",
	})
	if status != http.StatusOK {
		t.Fatalf("smart snooze failed: %d %v", status, snoozed)
	}
	schedID := field(snoozed, "schedule", "id").(string)
	if field(snoozed, "schedule", "purpose") != string(model.SchedulePurposeSnoozeWakeup) || field(snoozed, "schedule", "oneShot") != true {
		t.Fatalf("expected oneShot snooze_wakeup schedule, got %v", snoozed["schedule"])
	}
	if field(snoozed, "thread", "snoozedScheduleId") != schedID || field(snoozed, "thread", "snoozedUntil") == nil {
		t.Fatalf("expected thread snoozed until schedule %s, got %v", schedID, snoozed["thread"])
	}

	// 2. When due, runDueSchedules runs the prompt, clears snooze, and surfaces the thread in Review.
	past := time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)
	if _, err := h.st.UpdateSchedule(schedID, func(sc *model.Schedule) error { sc.NextRunAt = past; return nil }); err != nil {
		t.Fatal(err)
	}
	h.srv.runDueSchedules(time.Now())
	h.waitIdle(threadID)

	th, err := h.st.GetThread(threadID)
	if err != nil {
		t.Fatal(err)
	}
	if th.SnoozedUntil != "" || th.SnoozedScheduleID != "" {
		t.Fatalf("snooze must clear when scheduled wakeup runs, got until=%q sched=%q", th.SnoozedUntil, th.SnoozedScheduleID)
	}
	if th.ReviewRequestedAt == "" || th.ReviewReason != model.ReviewReasonSnoozeWakeup || th.ReviewScheduleID != schedID || th.ReviewRunID == "" {
		t.Fatalf("woken thread must enter Review with snooze_wakeup metadata, got %+v", th)
	}
	sc, _ := h.st.GetSchedule(schedID)
	if sc.Enabled || sc.NextRunAt != "" {
		t.Fatalf("one-shot wakeup schedule must auto-disable after running, got %+v", sc)
	}

	// 3. Dismiss Review via PATCH.
	status, dismissed := h.call("aaron", "PATCH", "/v1/code/threads/"+threadID, map[string]any{"review": "dismiss"})
	if status != http.StatusOK || field(dismissed, "thread", "reviewRequestedAt") != nil {
		t.Fatalf("expected review dismissed, got %d %v", status, dismissed)
	}

	// 4. Smart snooze followed by manual unsnooze deletes the linked one-shot snooze_wakeup schedule.
	status, snoozed2 := h.call("aaron", "POST", "/v1/code/threads/"+threadID+"/snooze", map[string]any{
		"afterSeconds": 300,
		"prompt":       "나중에 다시 확인",
	})
	if status != http.StatusOK {
		t.Fatalf("second smart snooze failed: %d %v", status, snoozed2)
	}
	schedID2 := field(snoozed2, "schedule", "id").(string)
	status, unsnoozed := h.call("aaron", "PATCH", "/v1/code/threads/"+threadID, map[string]any{"snoozedUntil": nil})
	if status != http.StatusOK || field(unsnoozed, "thread", "snoozedScheduleId") != nil {
		t.Fatalf("expected unsnooze, got %d %v", status, unsnoozed)
	}
	if _, err := h.st.GetSchedule(schedID2); err == nil {
		t.Fatalf("manual unsnooze must cancel orphaned snooze_wakeup schedule %s", schedID2)
	}
}

func TestScheduledRunsReviewPolicyAndSnoozeUntilNextRun(t *testing.T) {
	h := newInProcessSnoozeHarness(t)
	status, proj := h.call("aaron", "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": t.TempDir()})
	if status != http.StatusCreated {
		t.Fatalf("create project: %d %v", status, proj)
	}
	projectID := field(proj, "project", "id").(string)

	// 1. Standalone daily schedule creates a new thread surfaced in Review.
	status, dailyRes := h.call("aaron", "POST", "/v1/code/schedules", map[string]any{
		"title":     "아침 브리핑",
		"prompt":    "PR 요약",
		"projectId": projectID,
		"rrule":     "FREQ=DAILY;BYHOUR=9;BYMINUTE=0",
	})
	if status != http.StatusCreated {
		t.Fatalf("create daily schedule: %d %v", status, dailyRes)
	}
	dailyID := field(dailyRes, "schedule", "id").(string)
	_, runRes := h.call("aaron", "POST", "/v1/code/schedules/"+dailyID+"/run", nil)
	runThreadID := field(runRes, "run", "threadId").(string)
	h.waitIdle(runThreadID)

	runTh, _ := h.st.GetThread(runThreadID)
	if runTh.ReviewRequestedAt == "" || runTh.ReviewReason != model.ReviewReasonScheduledRun || runTh.ReviewScheduleID != dailyID || runTh.ReviewRunID == "" {
		t.Fatalf("daily scheduled run thread must enter Review, got %+v", runTh)
	}

	// 2. High-frequency 5m loop defaults to NOT surfacing in Review unless snoozed on that schedule.
	_, thRes := h.call("aaron", "POST", "/v1/code/threads", map[string]any{"projectId": projectID, "title": "Loop thread"})
	loopThreadID := field(thRes, "thread", "id").(string)
	status, loopRes := h.call("aaron", "POST", "/v1/code/schedules", map[string]any{
		"prompt":   "check tests",
		"threadId": loopThreadID,
		"rrule":    "FREQ=MINUTELY;INTERVAL=5",
	})
	if status != http.StatusCreated {
		t.Fatalf("create 5m loop: %d %v", status, loopRes)
	}
	loopID := field(loopRes, "schedule", "id").(string)
	_, _ = h.call("aaron", "POST", "/v1/code/schedules/"+loopID+"/run", nil)
	h.waitIdle(loopThreadID)
	loopTh, _ := h.st.GetThread(loopThreadID)
	if loopTh.ReviewRequestedAt != "" {
		t.Fatalf("high-frequency 5m loop should not spam Review by default, got %+v", loopTh)
	}

	// 3. Snoozing the thread until that routine schedule wakes it into Review on run,
	// and manual unsnooze keeps the routine schedule alive.
	status, linked := h.call("aaron", "POST", "/v1/code/threads/"+loopThreadID+"/snooze", map[string]any{"scheduleId": loopID})
	if status != http.StatusOK || field(linked, "thread", "snoozedScheduleId") != loopID {
		t.Fatalf("snooze until routine schedule failed: %d %v", status, linked)
	}
	// Manual unsnooze must NOT delete the routine schedule.
	status, _ = h.call("aaron", "PATCH", "/v1/code/threads/"+loopThreadID, map[string]any{"snoozedUntil": nil})
	if status != http.StatusOK {
		t.Fatalf("unsnooze failed: %d", status)
	}
	if _, err := h.st.GetSchedule(loopID); err != nil {
		t.Fatalf("unsnoozing must NOT delete a normal routine schedule: %v", err)
	}

	// Re-link and run -> wakes into Review with snooze_wakeup reason!
	_, _ = h.call("aaron", "POST", "/v1/code/threads/"+loopThreadID+"/snooze", map[string]any{"scheduleId": loopID})
	_, _ = h.call("aaron", "POST", "/v1/code/schedules/"+loopID+"/run", nil)
	h.waitIdle(loopThreadID)
	loopTh, _ = h.st.GetThread(loopThreadID)
	if loopTh.SnoozedScheduleID != "" || loopTh.ReviewReason != model.ReviewReasonSnoozeWakeup || loopTh.ReviewScheduleID != loopID {
		t.Fatalf("snooze linked to routine must wake into Review on run, got %+v", loopTh)
	}

	// 4. User sending a normal reply clears Review automatically.
	status, _ = h.call("aaron", "POST", "/v1/code/threads/"+loopThreadID+"/messages", map[string]any{"prompt": "thanks, continue", "background": true})
	if status != http.StatusAccepted {
		t.Fatalf("send user reply: %d", status)
	}
	h.waitIdle(loopThreadID)
	loopTh, _ = h.st.GetThread(loopThreadID)
	if loopTh.ReviewRequestedAt != "" {
		t.Fatalf("user reply must clear Review automatically, got %+v", loopTh)
	}
}

func TestTimeSnoozeExpiryNotificationAndFailedScheduleWakeup(t *testing.T) {
	h := newInProcessSnoozeHarness(t)

	status, proj := h.call("aaron", "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": t.TempDir()})
	if status != http.StatusCreated {
		t.Fatalf("create project: %d %v", status, proj)
	}
	projectID := field(proj, "project", "id").(string)
	_, thRes := h.call("aaron", "POST", "/v1/code/threads", map[string]any{"projectId": projectID, "title": "Check metrics"})
	threadID := field(thRes, "thread", "id").(string)

	// 1. Pure time snooze wakes via wakeDueSnoozes into Review.
	past := time.Now().Add(-time.Minute).UTC().Format(time.RFC3339)
	_, _ = h.call("aaron", "PATCH", "/v1/code/threads/"+threadID, map[string]any{"snoozedUntil": past})
	h.srv.wakeDueSnoozes(time.Now())

	th, _ := h.st.GetThread(threadID)
	if th.SnoozedUntil != "" || th.ReviewRequestedAt == "" || th.ReviewReason != model.ReviewReasonSnoozeExpired {
		t.Fatalf("expired time snooze must wake into Review, got %+v", th)
	}

	// 2. Failed scheduled launch still unsnoozes linked thread and surfaces it in Review.
	_, thFailRes := h.call("aaron", "POST", "/v1/code/threads", map[string]any{"projectId": projectID, "title": "Will fail"})
	failThreadID := field(thFailRes, "thread", "id").(string)
	_, scRes := h.call("aaron", "POST", "/v1/code/threads/"+failThreadID+"/snooze", map[string]any{
		"afterSeconds": 60,
		"prompt":       "run missing project",
	})
	failSchedID := field(scRes, "schedule", "id").(string)
	// Point schedule at a deleted/missing project so launchScheduledRun fails.
	sc, _ := h.st.GetSchedule(failSchedID)
	sc.ProjectID = "proj-missing"
	run := h.srv.startScheduledRun(sc, "schedule")
	if run.Status != model.ScheduleRunFailed {
		t.Fatalf("expected failed run, got %+v", run)
	}
	failTh, _ := h.st.GetThread(failThreadID)
	if failTh.SnoozedScheduleID != "" || failTh.SnoozedUntil != "" || failTh.ReviewRequestedAt == "" || failTh.ReviewReason != model.ReviewReasonSnoozeWakeup {
		t.Fatalf("failed wakeup must unsnooze thread and enter Review, got %+v", failTh)
	}
}
