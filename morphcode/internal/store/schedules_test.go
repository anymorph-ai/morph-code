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
