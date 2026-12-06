package store

import (
	"database/sql"
	"fmt"
	"log"
	"slices"
	"sort"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// CreateSchedule stores a new scheduled task in an existing project and, for a task in a thread, an existing thread.
// Staff routines use virtual "staff-<member>" project IDs and skip Morph Code project/thread validation.
func (s *Store) CreateSchedule(sc model.Schedule) (model.Schedule, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if !strings.HasPrefix(sc.ProjectID, "staff-") {
		if _, ok := s.state.Projects[sc.ProjectID]; !ok {
			return model.Schedule{}, fmt.Errorf("%w: project %s", ErrNotFound, sc.ProjectID)
		}
		if _, ok := s.state.Threads[sc.ThreadID]; sc.ThreadID != "" && !ok {
			return model.Schedule{}, fmt.Errorf("%w: thread %s", ErrNotFound, sc.ThreadID)
		}
	}
	if sc.ID == "" {
		sc.ID = nextID("sch")
	}
	now := nowISO()
	if sc.CreatedAt == "" {
		sc.CreatedAt = now
	}
	sc.UpdatedAt = now
	if sc.Runs == nil {
		sc.Runs = []model.ScheduleRun{}
	}
	if err := s.upsertScheduleDirect(sc); err != nil {
		return model.Schedule{}, err
	}
	stored := sc
	s.state.Schedules[sc.ID] = &stored
	s.signalChangedLocked()
	return copySchedule(&stored), nil
}

func (s *Store) GetSchedule(id string) (model.Schedule, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	sc, ok := s.state.Schedules[id]
	if !ok {
		return model.Schedule{}, ErrNotFound
	}
	return copySchedule(sc), nil
}

// ListSchedules returns a member's scheduled tasks, newest first.
func (s *Store) ListSchedules(memberID string) []model.Schedule {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.Schedule, 0, len(s.state.Schedules))
	for _, sc := range s.state.Schedules {
		if sc.MemberID == memberID {
			out = append(out, copySchedule(sc))
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt > out[j].CreatedAt || (out[i].CreatedAt == out[j].CreatedAt && out[i].ID > out[j].ID)
	})
	return out
}

// UpdateSchedule applies mut to a copy of the task and stores it only when mut succeeds.
func (s *Store) UpdateSchedule(id string, mut func(*model.Schedule) error) (model.Schedule, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sc, ok := s.state.Schedules[id]
	if !ok {
		return model.Schedule{}, ErrNotFound
	}
	updated := copySchedule(sc)
	if err := mut(&updated); err != nil {
		return model.Schedule{}, err
	}
	updated.UpdatedAt = nowISO()
	if err := s.upsertScheduleDirect(updated); err != nil {
		return model.Schedule{}, err
	}
	*sc = updated
	s.signalChangedLocked()
	return copySchedule(sc), nil
}

func (s *Store) DeleteSchedule(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Schedules[id]; !ok {
		return false
	}
	if err := s.runTx(func(tx *sql.Tx) error {
		_, err := tx.Exec("DELETE FROM schedules WHERE id = ?;", id)
		return err
	}); err != nil {
		log.Printf("store: delete schedule %s: %v", id, err)
		return false
	}
	delete(s.state.Schedules, id)
	s.signalChangedLocked()
	return true
}

// ClaimDueSchedules moves every enabled task whose run is due to its following run, with next, and returns the tasks
// as they were before the move. A due run is claimed once, so overlapping ticks never start it twice. Runs missed
// while the daemon was down come due together and start once. next returns "" for a rule that never runs again.
func (s *Store) ClaimDueSchedules(now time.Time, next func(model.Schedule, time.Time) string) []model.Schedule {
	s.mu.Lock()
	defer s.mu.Unlock()
	var due []model.Schedule
	var updatedList []model.Schedule
	for _, sc := range s.state.Schedules {
		if !sc.Enabled || sc.NextRunAt == "" {
			continue
		}
		at, err := time.Parse(time.RFC3339, sc.NextRunAt)
		if err != nil || at.After(now) {
			continue
		}
		due = append(due, copySchedule(sc))
		updated := copySchedule(sc)
		if updated.OneShot {
			updated.Enabled = false
			updated.NextRunAt = ""
		} else {
			updated.NextRunAt = next(updated, now)
		}
		updatedList = append(updatedList, updated)
	}
	if len(updatedList) > 0 {
		err := s.runTx(func(tx *sql.Tx) error {
			for _, u := range updatedList {
				if err := upsertScheduleTx(tx, u); err != nil {
					return err
				}
			}
			return nil
		})
		if err != nil {
			log.Printf("store: claim due schedules: %v", err)
			return nil
		}
		for _, u := range updatedList {
			cp := u
			s.state.Schedules[u.ID] = &cp
		}
		s.signalChangedLocked()
	}
	sort.Slice(due, func(i, j int) bool { return due[i].NextRunAt < due[j].NextRunAt })
	return due
}

// RecordScheduleRun adds a run to the front of the task's runs, keeping the latest MaxScheduleRuns.
func (s *Store) RecordScheduleRun(id string, run model.ScheduleRun) (model.Schedule, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sc, ok := s.state.Schedules[id]
	if !ok {
		return model.Schedule{}, ErrNotFound
	}
	if run.ID == "" {
		run.ID = nextID("srun")
	}
	if run.StartedAt == "" {
		run.StartedAt = nowISO()
	}
	updated := copySchedule(sc)
	updated.Runs = append([]model.ScheduleRun{run}, updated.Runs...)
	if len(updated.Runs) > model.MaxScheduleRuns {
		updated.Runs = updated.Runs[:model.MaxScheduleRuns]
	}
	updated.LastRunAt = run.StartedAt
	if err := s.upsertScheduleDirect(updated); err != nil {
		return model.Schedule{}, err
	}
	*sc = updated
	s.signalChangedLocked()
	return copySchedule(sc), nil
}

func copySchedule(sc *model.Schedule) model.Schedule {
	out := *sc
	out.Runs = slices.Clone(sc.Runs)
	if out.Runs == nil {
		out.Runs = []model.ScheduleRun{}
	}
	return out
}
