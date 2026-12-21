package store

import (
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestSchedulesClaimEachDueRunOnceAndKeepTheirLatestRuns(t *testing.T) {
	statePath := filepath.Join(t.TempDir(), "state.json")
	st, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	proj, _ := st.CreateProject(model.Project{Name: "Repo", MemberID: "aaron"})
	now := time.Date(2026, 11, 29, 9, 0, 0, 0, time.UTC)
	due, err := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Title: "daily", Prompt: "p", RRule: "FREQ=DAILY", Enabled: true, NextRunAt: now.Add(-time.Minute).Format(time.RFC3339)})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Title: "later", Prompt: "p", RRule: "FREQ=DAILY", Enabled: true, NextRunAt: now.Add(time.Hour).Format(time.RFC3339)})
	_, _ = st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Title: "paused", Prompt: "p", RRule: "FREQ=DAILY", Enabled: false, NextRunAt: now.Add(-time.Hour).Format(time.RFC3339)})
	if _, err := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: "missing", Prompt: "p"}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("a task in a missing project must fail, got %v", err)
	}

	following := now.Add(24 * time.Hour).Format(time.RFC3339)
	next := func(model.Schedule, time.Time) string { return following }
	claimed := st.ClaimDueSchedules(now, next)
	if len(claimed) != 1 || claimed[0].ID != due.ID {
		t.Fatalf("only the enabled task that is due runs, got %+v", claimed)
	}
	if again := st.ClaimDueSchedules(now, next); len(again) != 0 {
		t.Fatalf("a claimed run must not start twice, got %+v", again)
	}
	if got, _ := st.GetSchedule(due.ID); got.NextRunAt != following {
		t.Fatalf("claiming moves the task to its next run, got %q", got.NextRunAt)
	}

	for i := 0; i < model.MaxScheduleRuns+3; i++ {
		if _, err := st.RecordScheduleRun(due.ID, model.ScheduleRun{Trigger: "schedule", Status: model.ScheduleRunStarted, ThreadID: "t"}); err != nil {
			t.Fatal(err)
		}
	}
	reopened, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	got, err := reopened.GetSchedule(due.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(got.Runs) != model.MaxScheduleRuns || got.LastRunAt == "" {
		t.Fatalf("a task keeps its latest %d runs and its last run time, got %d runs, last %q", model.MaxScheduleRuns, len(got.Runs), got.LastRunAt)
	}
	if list := reopened.ListSchedules("aaron"); len(list) != 3 {
		t.Fatalf("expected the member's 3 tasks, got %d", len(list))
	}
	if list := reopened.ListSchedules("sooyoung"); len(list) != 0 {
		t.Fatalf("another member must not see the tasks, got %d", len(list))
	}
}

func TestDeletingAThreadOrProjectRemovesItsScheduledTasks(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	proj, _ := st.CreateProject(model.Project{Name: "Repo", MemberID: "aaron"})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron"})
	inThread, _ := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, ThreadID: th.ID, Prompt: "follow up"})
	standalone, _ := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Prompt: "report"})

	st.DeleteThread(th.ID)
	if _, err := st.GetSchedule(inThread.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("a task in a deleted thread must go with it, got %v", err)
	}
	if _, err := st.GetSchedule(standalone.ID); err != nil {
		t.Fatalf("a task that starts its own threads stays, got %v", err)
	}
	st.DeleteProject(proj.ID)
	if _, err := st.GetSchedule(standalone.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("a task in a deleted project must go with it, got %v", err)
	}
}

func TestSnoozeScheduleSyncWakeAndPrunePersistAcrossReopen(t *testing.T) {
	statePath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	proj, _ := st.CreateProject(model.Project{Name: "Repo", MemberID: "aaron"})
	now := time.Date(2026, 12, 9, 9, 0, 0, 0, time.UTC)

	// 1. Thread snoozed until a bound schedule synchronizes when rescheduled, disabled, or deleted.
	thLinked, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "linked"})
	sc, err := st.CreateSchedule(model.Schedule{
		MemberID:  "aaron",
		ProjectID: proj.ID,
		ThreadID:  thLinked.ID,
		Title:     "PR check",
		Prompt:    "check PR",
		RRule:     "FREQ=DAILY;BYHOUR=10",
		Enabled:   true,
		NextRunAt: now.Add(time.Hour).Format(time.RFC3339),
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.MarkThread(thLinked.ID, func(th *model.Thread) {
		th.SnoozedScheduleID = sc.ID
		th.SnoozedUntil = sc.NextRunAt
	}); err != nil {
		t.Fatal(err)
	}

	// Reschedule moves linked thread's snoozedUntil.
	later := now.Add(3 * time.Hour).Format(time.RFC3339)
	if _, err := st.UpdateSchedule(sc.ID, func(s *model.Schedule) error {
		s.NextRunAt = later
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	gotLinked, _ := st.GetThread(thLinked.ID)
	if gotLinked.SnoozedScheduleID != sc.ID || gotLinked.SnoozedUntil != later {
		t.Fatalf("rescheduling must sync linked snoozedUntil, got %+v", gotLinked)
	}

	// Verify persistence across reopen.
	_ = st.Close()
	st, err = NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	gotLinked, _ = st.GetThread(thLinked.ID)
	if gotLinked.SnoozedScheduleID != sc.ID || gotLinked.SnoozedUntil != later {
		t.Fatalf("snoozedScheduleId must survive SQLite reopen, got %+v", gotLinked)
	}

	// Disabling schedule clears linked snooze so the thread never stays hidden forever.
	if _, err := st.UpdateSchedule(sc.ID, func(s *model.Schedule) error {
		s.Enabled = false
		s.NextRunAt = ""
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	gotLinked, _ = st.GetThread(thLinked.ID)
	if gotLinked.SnoozedScheduleID != "" || gotLinked.SnoozedUntil != "" {
		t.Fatalf("disabling schedule must clear linked snooze, got %+v", gotLinked)
	}

	// Re-link and delete schedule -> also clears snooze.
	sc2, _ := st.CreateSchedule(model.Schedule{
		MemberID:  "aaron",
		ProjectID: proj.ID,
		ThreadID:  thLinked.ID,
		Prompt:    "check again",
		Enabled:   true,
		NextRunAt: later,
	})
	_, _ = st.MarkThread(thLinked.ID, func(th *model.Thread) {
		th.SnoozedScheduleID = sc2.ID
		th.SnoozedUntil = later
	})
	if !st.DeleteSchedule(sc2.ID) {
		t.Fatalf("expected DeleteSchedule to succeed")
	}
	gotLinked, _ = st.GetThread(thLinked.ID)
	if gotLinked.SnoozedScheduleID != "" || gotLinked.SnoozedUntil != "" {
		t.Fatalf("deleting schedule must clear linked snooze, got %+v", gotLinked)
	}

	// 2. WakeDueTimeSnoozes wakes expired time-only snoozes into Review, skipping future/archived/schedule-linked ones.
	thDue, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "due", SnoozedUntil: now.Add(-time.Minute).Format(time.RFC3339)})
	thFuture, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "future", SnoozedUntil: now.Add(time.Hour).Format(time.RFC3339)})
	thArchived, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "archived", ArchivedAt: now.Add(-time.Hour).Format(time.RFC3339), SnoozedUntil: now.Add(-time.Minute).Format(time.RFC3339)})
	thSchedDue, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "sched-due", SnoozedScheduleID: "sch-x", SnoozedUntil: now.Add(-time.Minute).Format(time.RFC3339)})

	woken := st.WakeDueTimeSnoozes(now)
	if len(woken) != 1 || woken[0].ID != thDue.ID {
		t.Fatalf("expected only time-only due thread to wake, got %+v", woken)
	}
	gotDue, _ := st.GetThread(thDue.ID)
	if gotDue.SnoozedUntil != "" || gotDue.ReviewRequestedAt == "" || gotDue.ReviewReason != model.ReviewReasonSnoozeExpired {
		t.Fatalf("woken thread must clear snooze and enter review, got %+v", gotDue)
	}
	if gotFuture, _ := st.GetThread(thFuture.ID); gotFuture.SnoozedUntil == "" || gotFuture.ReviewRequestedAt != "" {
		t.Fatalf("future snooze must stay snoozed, got %+v", gotFuture)
	}
	if gotArch, _ := st.GetThread(thArchived.ID); gotArch.ReviewRequestedAt != "" {
		t.Fatalf("archived thread must not enter review, got %+v", gotArch)
	}
	if gotSched, _ := st.GetThread(thSchedDue.ID); gotSched.SnoozedScheduleID != "sch-x" || gotSched.ReviewRequestedAt != "" {
		t.Fatalf("schedule-linked snooze must wait for its schedule, got %+v", gotSched)
	}

	// 3. PruneCompletedSnoozeWakeups removes old disabled snooze_wakeup schedules only.
	oldTime := now.Add(-10 * 24 * time.Hour).Format(time.RFC3339)
	oldWakeup, _ := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Prompt: "old", OneShot: true, Purpose: model.SchedulePurposeSnoozeWakeup, Enabled: false})
	oldRoutine, _ := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Prompt: "routine", RRule: "FREQ=DAILY", Enabled: false})
	activeWakeup, _ := st.CreateSchedule(model.Schedule{MemberID: "aaron", ProjectID: proj.ID, Prompt: "active", OneShot: true, Purpose: model.SchedulePurposeSnoozeWakeup, Enabled: true, NextRunAt: later})
	// Backdate UpdatedAt directly on store state to test cutoff pruning.
	st.mu.Lock()
	st.state.Schedules[oldWakeup.ID].UpdatedAt = oldTime
	st.state.Schedules[oldRoutine.ID].UpdatedAt = oldTime
	st.state.Schedules[activeWakeup.ID].UpdatedAt = oldTime
	st.mu.Unlock()

	if pruned := st.PruneCompletedSnoozeWakeups(now.Add(-7 * 24 * time.Hour)); pruned != 1 {
		t.Fatalf("expected 1 pruned snooze_wakeup schedule, got %d", pruned)
	}
	if _, err := st.GetSchedule(oldWakeup.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("old completed snooze_wakeup must be pruned")
	}
	if _, err := st.GetSchedule(oldRoutine.ID); err != nil {
		t.Fatalf("disabled normal routine must NOT be pruned")
	}
	if _, err := st.GetSchedule(activeWakeup.ID); err != nil {
		t.Fatalf("active snooze_wakeup must NOT be pruned")
	}
}

func TestInterruptedSnoozedThreadWakesIntoReview(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "Repo"})
	future := time.Now().Add(6 * time.Hour).UTC().Format(time.RFC3339)
	snoozed, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "snoozed", Status: model.ThreadRunning, SnoozedUntil: future})
	plain, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "plain", Status: model.ThreadRunning})

	if n := st.ResetInterruptedThreads(); n != 2 {
		t.Fatalf("expected both running threads reset, got %d", n)
	}
	// The daemon stopped during a snoozed thread's turn: the failure must not stay hidden until the wake time.
	th, _ := st.GetThread(snoozed.ID)
	if th.Status != model.ThreadError || th.SnoozedUntil != "" || th.ReviewRequestedAt == "" || th.ReviewReason != model.ReviewReasonSnoozeInterrupted {
		t.Fatalf("an interrupted snoozed thread must wake into Review, got %+v", th)
	}
	if th, _ := st.GetThread(plain.ID); th.Status != model.ThreadError || th.ReviewRequestedAt != "" {
		t.Fatalf("an interrupted thread that was not snoozed must not request Review, got %+v", th)
	}
}
