package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/schedule"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// schedulerTick is how often the daemon looks for scheduled runs and /loop ticks that are due.
const schedulerTick = 10 * time.Second

// defaultScheduleTimezone is the team's wall clock for tasks that do not name one.
const defaultScheduleTimezone = "Asia/Seoul"

const (
	maxScheduleTitle  = 80
	maxSchedulePrompt = 8000
)

var errThreadBusy = errors.New("thread busy")

// RunScheduler starts scheduled tasks as they come due until ctx ends. A run missed while the daemon was down starts
// once when it comes back, and the task then continues from its next run.
func (s *Server) RunScheduler(ctx context.Context) {
	ticker := time.NewTicker(schedulerTick)
	defer ticker.Stop()
	for {
		s.runDueSchedules(time.Now())
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
		}
	}
}

func (s *Server) runDueSchedules(now time.Time) {
	for _, sc := range s.store.ClaimDueSchedules(now, nextRunAt) {
		s.startScheduledRun(s.langContext(sc.MemberID), sc, "schedule")
	}
}

// nextRunAt is the task's first run after `after`, or "" when its rule has no more runs.
func nextRunAt(sc model.Schedule, after time.Time) string {
	if sc.OneShot {
		if sc.RunAt == "" {
			return ""
		}
		t, err := time.Parse(time.RFC3339, sc.RunAt)
		if err != nil {
			return ""
		}
		return t.UTC().Format(time.RFC3339)
	}
	rule, err := schedule.Parse(sc.RRule)
	if err != nil {
		return ""
	}
	loc, err := time.LoadLocation(sc.Timezone)
	if err != nil {
		return ""
	}
	anchor, err := time.Parse(time.RFC3339, sc.CreatedAt)
	if err != nil {
		anchor = after
	}
	next, ok := rule.Next(after, anchor, loc)
	if !ok {
		return ""
	}
	return next.UTC().Format(time.RFC3339)
}

// startScheduledRun runs a task once, in its thread or in a new thread of its project, and records the run. A thread
// still busy with an earlier turn skips the run.
func (s *Server) startScheduledRun(ctx context.Context, sc model.Schedule, trigger string) model.ScheduleRun {
	run := model.ScheduleRun{Trigger: trigger, Status: model.ScheduleRunStarted}
	if err := s.launchScheduledRun(ctx, sc, &run); err != nil {
		if errors.Is(err, errThreadBusy) {
			run.Status = model.ScheduleRunSkipped
			run.Note = i18n.T(ctx, "이전 실행이 아직 끝나지 않아 건너뛰었습니다.", "Skipped because the previous run is still in progress.")
		} else {
			run.Status = model.ScheduleRunFailed
			run.Note = redactCredentials(err.Error())
		}
		log.Printf("schedule %s: run %s: %v", sc.ID, run.Status, err)
	}
	if recorded, err := s.store.RecordScheduleRun(sc.ID, run); err == nil && len(recorded.Runs) > 0 {
		return recorded.Runs[0]
	}
	return run
}

func (s *Server) launchScheduledRun(ctx context.Context, sc model.Schedule, run *model.ScheduleRun) error {
	proj, err := s.store.GetProject(sc.ProjectID)
	if err != nil {
		return fmt.Errorf("project %s no longer exists", sc.ProjectID)
	}
	modelID := firstNonEmpty(sc.Model, proj.DefaultModel)
	target := proj.DefaultTarget
	var th model.Thread
	if sc.ThreadID != "" {
		th, err = s.store.GetThread(sc.ThreadID)
		if err != nil {
			return fmt.Errorf("thread %s no longer exists", sc.ThreadID)
		}
		run.ThreadID = th.ID
		modelID = firstNonEmpty(sc.Model, th.Model)
		target = th.ExecutionTarget
	} else {
		provider, _ := router.ResolveModelProvider(modelID, sc.Prompt)
		th, err = s.createThread(ctx, proj, model.Thread{
			ProjectID:       proj.ID,
			MemberID:        sc.MemberID,
			Title:           sc.Title,
			Model:           modelID,
			Provider:        provider,
			ExecutionTarget: target,
			AccessMode:      sc.AccessMode,
			ReasoningEffort: sc.ReasoningEffort,
			ScheduleID:      sc.ID,
		}, "")
		if err != nil {
			return err
		}
		run.ThreadID = th.ID
	}
	lt, ok := s.reserveTurn(th.ID, ctx)
	if !ok {
		return errThreadBusy
	}
	started, err := s.startTurn(lt, th, sc.MemberID, model.PromptInput{
		Prompt:          sc.Prompt,
		Model:           modelID,
		ExecutionTarget: target,
		AccessMode:      firstNonEmpty(sc.AccessMode, model.AccessDefaultPermissions),
		ReasoningEffort: firstNonEmpty(sc.ReasoningEffort, model.EffortMedium),
		ScheduleID:      sc.ID,
	})
	if err != nil {
		return err
	}
	// A request that needs a local approval waits on its approval card instead of running now.
	if started.approval == nil {
		go started.run()
	}
	return nil
}

func firstNonEmpty[T ~string](values ...T) T {
	for _, v := range values {
		if strings.TrimSpace(string(v)) != "" {
			return v
		}
	}
	return ""
}

// scheduleInput is a create or update request. Fields left out keep their value on update.
type scheduleInput struct {
	Title     *string `json:"title"`
	Prompt    *string `json:"prompt"`
	ProjectID string  `json:"projectId"`
	ThreadID  string  `json:"threadId"`
	// SourceThreadID is the thread an agent asked from. A task without ThreadID then starts its runs in that
	// thread's project with its settings.
	SourceThreadID  string                 `json:"sourceThreadId"`
	RRule           *string                `json:"rrule"`
	RunAt           *string                `json:"runAt"`
	AfterSeconds    *int                   `json:"afterSeconds"`
	Timezone        *string                `json:"timezone"`
	Model           *string                `json:"model"`
	ReasoningEffort *model.ReasoningEffort `json:"reasoningEffort"`
	AccessMode      *model.AccessMode      `json:"accessMode"`
	Enabled         *bool                  `json:"enabled"`
	// CreatedBy is "agent" when the member's plugin gateway creates the task after the member approved it.
	CreatedBy string `json:"createdBy"`
}

// applySchedule checks the input and writes it into sc, then sets the next run.
func (s *Server) applySchedule(sc *model.Schedule, in scheduleInput, now time.Time) error {
	if in.Prompt != nil {
		prompt := strings.TrimSpace(*in.Prompt)
		if prompt == "" {
			return errors.New("prompt is required")
		}
		if utf8.RuneCountInString(prompt) > maxSchedulePrompt {
			return fmt.Errorf("prompt is longer than %d characters", maxSchedulePrompt)
		}
		sc.Prompt = prompt
	}
	if in.Title != nil {
		sc.Title = strings.TrimSpace(*in.Title)
	}
	if sc.Title == "" {
		sc.Title = titleFromPrompt(sc.Prompt)
	}
	if runes := []rune(sc.Title); len(runes) > maxScheduleTitle {
		sc.Title = string(runes[:maxScheduleTitle])
	}
	if in.RunAt != nil || in.AfterSeconds != nil {
		rawRunAt := ""
		if in.RunAt != nil {
			rawRunAt = *in.RunAt
		}
		afterSec := 0
		if in.AfterSeconds != nil {
			afterSec = *in.AfterSeconds
		}
		fireAt, err := schedule.ParseOneShot(rawRunAt, afterSec, now)
		if err != nil {
			return err
		}
		sc.OneShot = true
		sc.RunAt = fireAt.UTC().Format(time.RFC3339)
		sc.RRule = ""
	} else if in.RRule != nil {
		rule, err := schedule.Parse(*in.RRule)
		if err != nil {
			return err
		}
		sc.OneShot = false
		sc.RunAt = ""
		sc.RRule = rule.String()
	}
	if !sc.OneShot && sc.RRule == "" {
		return errors.New("rrule, runAt, or afterSeconds is required")
	}
	if in.Timezone != nil {
		sc.Timezone = strings.TrimSpace(*in.Timezone)
	}
	if sc.Timezone == "" {
		sc.Timezone = defaultScheduleTimezone
	}
	if _, err := time.LoadLocation(sc.Timezone); err != nil {
		return fmt.Errorf("timezone %q is not a known IANA zone", sc.Timezone)
	}
	if in.Model != nil {
		sc.Model = strings.TrimSpace(*in.Model)
	}
	if in.ReasoningEffort != nil {
		if !in.ReasoningEffort.Valid() {
			return fmt.Errorf("reasoningEffort %q is not one of low, medium, high, xhigh, max", *in.ReasoningEffort)
		}
		sc.ReasoningEffort = *in.ReasoningEffort
	}
	if in.AccessMode != nil {
		switch *in.AccessMode {
		case model.AccessDefaultPermissions, model.AccessFullAccess, model.AccessPlan:
			sc.AccessMode = *in.AccessMode
		default:
			return fmt.Errorf("accessMode %q is not one of default_permissions, full_access, plan", *in.AccessMode)
		}
	}
	if in.Enabled != nil {
		sc.Enabled = *in.Enabled
	}
	sc.NextRunAt = ""
	if sc.Enabled {
		if sc.CreatedAt == "" {
			sc.CreatedAt = now.UTC().Format(time.RFC3339)
		}
		sc.NextRunAt = nextRunAt(*sc, now)
		if sc.NextRunAt == "" {
			return errors.New("this rule never runs; check BYMONTHDAY and INTERVAL")
		}
	}
	return nil
}

func (s *Server) handleListSchedules(w http.ResponseWriter, r *http.Request) {
	out := s.store.ListSchedules(memberFromReq(r))
	if out == nil {
		out = []model.Schedule{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"schedules": out})
}

func (s *Server) handleCreateSchedule(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	var in scheduleInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	sc := model.Schedule{MemberID: memberID, ProjectID: strings.TrimSpace(in.ProjectID), Enabled: true, CreatedBy: "member"}
	if in.CreatedBy == "agent" {
		sc.CreatedBy = "agent"
	}
	threadID := strings.TrimSpace(in.ThreadID)
	if threadID == "" && sc.ProjectID == "" {
		threadID = strings.TrimSpace(in.SourceThreadID)
	}
	if threadID != "" {
		th, err := s.store.GetThread(threadID)
		if err != nil || (th.MemberID != "" && th.MemberID != memberID) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
			return
		}
		if strings.TrimSpace(in.ThreadID) != "" {
			sc.ThreadID = th.ID
		}
		sc.ProjectID = th.ProjectID
		sc.Model = th.Model
		sc.ReasoningEffort = th.ReasoningEffort
		sc.AccessMode = th.AccessMode
	}
	proj, err := s.store.GetProject(sc.ProjectID)
	if err != nil || (proj.MemberID != "" && proj.MemberID != memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	if sc.Model == "" {
		sc.Model = proj.DefaultModel
	}
	if in.Prompt == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt is required"})
		return
	}
	if err := s.applySchedule(&sc, in, time.Now()); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	created, err := s.store.CreateSchedule(sc)
	if err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, store.ErrNotFound) {
			status = http.StatusNotFound
		}
		writeJSON(w, status, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"schedule": created})
}

// memberSchedule is the member's own task, or false after writing 404.
func (s *Server) memberSchedule(w http.ResponseWriter, r *http.Request) (model.Schedule, bool) {
	sc, err := s.store.GetSchedule(r.PathValue("id"))
	if err != nil || sc.MemberID != memberFromReq(r) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "schedule_not_found"})
		return model.Schedule{}, false
	}
	return sc, true
}

func (s *Server) handleUpdateSchedule(w http.ResponseWriter, r *http.Request) {
	sc, ok := s.memberSchedule(w, r)
	if !ok {
		return
	}
	var in scheduleInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	updated, err := s.store.UpdateSchedule(sc.ID, func(current *model.Schedule) error {
		return s.applySchedule(current, in, time.Now())
	})
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"schedule": updated})
}

func (s *Server) handleDeleteSchedule(w http.ResponseWriter, r *http.Request) {
	sc, ok := s.memberSchedule(w, r)
	if !ok {
		return
	}
	s.store.DeleteSchedule(sc.ID)
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": sc.ID})
}

// handleRunSchedule runs a task now, as 지금 실행 does, without moving its next run.
func (s *Server) handleRunSchedule(w http.ResponseWriter, r *http.Request) {
	sc, ok := s.memberSchedule(w, r)
	if !ok {
		return
	}
	run := s.startScheduledRun(r.Context(), sc, "manual")
	updated, _ := s.store.GetSchedule(sc.ID)
	writeJSON(w, http.StatusOK, map[string]any{"schedule": updated, "run": run})
}

type turnScheduleOps struct {
	srv        *Server
	memberID   string
	projectID  string
	threadID   string
	modelID    string
	effort     model.ReasoningEffort
	accessMode model.AccessMode
}

func (s *Server) newTurnScheduleOps(memberID, projectID, threadID, modelID string, effort model.ReasoningEffort, accessMode model.AccessMode) agent.ScheduleOps {
	return &turnScheduleOps{
		srv:        s,
		memberID:   memberID,
		projectID:  projectID,
		threadID:   threadID,
		modelID:    modelID,
		effort:     effort,
		accessMode: accessMode,
	}
}

func (o *turnScheduleOps) Create(_ context.Context, in agent.ScheduleCreateInput) (model.Schedule, error) {
	sc := model.Schedule{
		MemberID:        o.memberID,
		ProjectID:       o.projectID,
		Model:           o.modelID,
		ReasoningEffort: o.effort,
		AccessMode:      o.accessMode,
		Enabled:         true,
		CreatedBy:       "agent",
	}
	if in.BindToThread {
		sc.ThreadID = o.threadID
	}
	prompt := in.Prompt
	si := scheduleInput{
		Prompt: &prompt,
	}
	if strings.TrimSpace(in.Title) != "" {
		t := strings.TrimSpace(in.Title)
		si.Title = &t
	}
	if strings.TrimSpace(in.RunAt) != "" {
		ra := strings.TrimSpace(in.RunAt)
		si.RunAt = &ra
	} else if in.AfterSeconds > 0 {
		sec := in.AfterSeconds
		si.AfterSeconds = &sec
	} else if strings.TrimSpace(in.RRule) != "" {
		rr := strings.TrimSpace(in.RRule)
		si.RRule = &rr
	}
	if err := o.srv.applySchedule(&sc, si, time.Now()); err != nil {
		return model.Schedule{}, err
	}
	return o.srv.store.CreateSchedule(sc)
}

func (o *turnScheduleOps) List(_ context.Context) ([]model.Schedule, error) {
	return o.srv.store.ListSchedules(o.memberID), nil
}

func (o *turnScheduleOps) Delete(_ context.Context, id string) error {
	sc, err := o.srv.store.GetSchedule(id)
	if err != nil || sc.MemberID != o.memberID {
		return fmt.Errorf("schedule %s not found", id)
	}
	o.srv.store.DeleteSchedule(sc.ID)
	return nil
}
