package store

import (
	"crypto/rand"
	"crypto/subtle"
	"database/sql"
	"encoding/hex"
	"fmt"
	"sort"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	// MaxTerminalWorkflowRuns caps finished runs kept per workflow; active runs are never pruned.
	MaxTerminalWorkflowRuns = 200
	defaultWorkflowRunLimit = 50
)

// GenerateWebhookToken returns a fresh secret webhook token: "mwh_" + 64 hex chars from 32 random bytes.
func GenerateWebhookToken() (string, error) {
	var buf [32]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", fmt.Errorf("generate webhook token: %w", err)
	}
	return "mwh_" + hex.EncodeToString(buf[:]), nil
}

// CreateWorkflow stores a new workflow definition in an existing project.
// A webhook-triggered workflow without a token gets a freshly generated one.
func (s *Store) CreateWorkflow(wf model.WorkflowDefinition) (model.WorkflowDefinition, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Projects[wf.ProjectID]; !ok {
		return model.WorkflowDefinition{}, fmt.Errorf("%w: project %s", ErrNotFound, wf.ProjectID)
	}
	if wf.ID == "" {
		wf.ID = nextID("wf")
	}
	if wf.TriggerType == "" {
		wf.TriggerType = model.WorkflowTriggerManual
	}
	if wf.TriggerType == model.WorkflowTriggerWebhook && wf.WebhookToken == "" {
		token, err := GenerateWebhookToken()
		if err != nil {
			return model.WorkflowDefinition{}, err
		}
		wf.WebhookToken = token
	}
	now := nowISO()
	if wf.CreatedAt == "" {
		wf.CreatedAt = now
	}
	wf.UpdatedAt = now
	stored := copyWorkflow(&wf)
	if err := s.runTx(func(tx *sql.Tx) error { return upsertWorkflowTx(tx, stored) }); err != nil {
		return model.WorkflowDefinition{}, err
	}
	s.state.Workflows[stored.ID] = &stored
	s.signalMemberChangedLocked(stored.MemberID)
	return copyWorkflow(&stored), nil
}

func (s *Store) GetWorkflow(id string) (model.WorkflowDefinition, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	wf, ok := s.state.Workflows[id]
	if !ok {
		return model.WorkflowDefinition{}, ErrNotFound
	}
	return copyWorkflow(wf), nil
}

// GetWorkflowByWebhookToken finds the workflow owning token, comparing in constant time per candidate.
func (s *Store) GetWorkflowByWebhookToken(token string) (model.WorkflowDefinition, error) {
	if token == "" {
		return model.WorkflowDefinition{}, ErrNotFound
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, wf := range s.state.Workflows {
		if wf.WebhookToken == "" {
			continue
		}
		if subtle.ConstantTimeCompare([]byte(wf.WebhookToken), []byte(token)) == 1 {
			return copyWorkflow(wf), nil
		}
	}
	return model.WorkflowDefinition{}, ErrNotFound
}

// ListWorkflows returns a member's workflows, most recently updated first.
func (s *Store) ListWorkflows(memberID string) []model.WorkflowDefinition {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.WorkflowDefinition, 0)
	for _, wf := range s.state.Workflows {
		if wf.MemberID == memberID {
			out = append(out, copyWorkflow(wf))
		}
	}
	sort.Slice(out, func(i, j int) bool {
		ai, aj := workflowSortKey(out[i]), workflowSortKey(out[j])
		return ai > aj || (ai == aj && out[i].ID > out[j].ID)
	})
	return out
}

func workflowSortKey(wf model.WorkflowDefinition) string {
	if wf.UpdatedAt != "" {
		return wf.UpdatedAt
	}
	return wf.CreatedAt
}

// UpdateWorkflow applies mut to a copy of the workflow and stores it only when mut succeeds.
// The ID, owner, and creation time cannot be changed by mut.
func (s *Store) UpdateWorkflow(id string, mut func(*model.WorkflowDefinition) error) (model.WorkflowDefinition, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	wf, ok := s.state.Workflows[id]
	if !ok {
		return model.WorkflowDefinition{}, ErrNotFound
	}
	updated := copyWorkflow(wf)
	if err := mut(&updated); err != nil {
		return model.WorkflowDefinition{}, err
	}
	updated.ID, updated.MemberID, updated.CreatedAt = wf.ID, wf.MemberID, wf.CreatedAt
	updated.UpdatedAt = nowISO()
	updated = copyWorkflow(&updated)
	if err := s.runTx(func(tx *sql.Tx) error { return upsertWorkflowTx(tx, updated) }); err != nil {
		return model.WorkflowDefinition{}, err
	}
	*wf = updated
	s.signalMemberChangedLocked(wf.MemberID)
	return copyWorkflow(wf), nil
}

// DeleteWorkflow removes the workflow and all of its runs in one transaction.
func (s *Store) DeleteWorkflow(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	wf, ok := s.state.Workflows[id]
	if !ok {
		return ErrNotFound
	}
	if err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM workflow_runs WHERE workflow_id = ?;", id); err != nil {
			return err
		}
		_, err := tx.Exec("DELETE FROM workflows WHERE id = ?;", id)
		return err
	}); err != nil {
		return fmt.Errorf("delete workflow %s: %w", id, err)
	}
	for rid, run := range s.state.WorkflowRuns {
		if run.WorkflowID == id {
			delete(s.state.WorkflowRuns, rid)
		}
	}
	delete(s.state.Workflows, id)
	s.signalMemberChangedLocked(wf.MemberID)
	return nil
}

// CreateWorkflowRun stores a new run of an existing workflow and prunes the workflow's oldest finished runs
// beyond MaxTerminalWorkflowRuns in the same transaction.
func (s *Store) CreateWorkflowRun(run model.WorkflowRun) (model.WorkflowRun, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Workflows[run.WorkflowID]; !ok {
		return model.WorkflowRun{}, fmt.Errorf("%w: workflow %s", ErrNotFound, run.WorkflowID)
	}
	if run.ID == "" {
		run.ID = nextID("wrun")
	}
	if run.Status == "" {
		run.Status = model.WorkflowRunQueued
	}
	now := nowISO()
	if run.CreatedAt == "" {
		run.CreatedAt = now
	}
	run.UpdatedAt = now
	stored := copyWorkflowRun(&run)
	pruned := s.prunableWorkflowRunsLocked(stored)
	if err := s.runTx(func(tx *sql.Tx) error {
		if err := upsertWorkflowRunTx(tx, stored); err != nil {
			return err
		}
		for _, rid := range pruned {
			if _, err := tx.Exec("DELETE FROM workflow_runs WHERE id = ?;", rid); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		return model.WorkflowRun{}, err
	}
	for _, rid := range pruned {
		delete(s.state.WorkflowRuns, rid)
	}
	s.state.WorkflowRuns[stored.ID] = &stored
	s.signalMemberChangedLocked(stored.MemberID)
	return copyWorkflowRun(&stored), nil
}

// prunableWorkflowRunsLocked returns IDs of finished runs of added's workflow that fall beyond
// MaxTerminalWorkflowRuns once added is stored, newest first.
func (s *Store) prunableWorkflowRunsLocked(added model.WorkflowRun) []string {
	runs := []*model.WorkflowRun{&added}
	for _, r := range s.state.WorkflowRuns {
		if r.WorkflowID == added.WorkflowID && r.ID != added.ID {
			runs = append(runs, r)
		}
	}
	if len(runs) <= MaxTerminalWorkflowRuns {
		return nil
	}
	sortWorkflowRunsNewestFirst(runs)
	var ids []string
	for _, r := range runs[MaxTerminalWorkflowRuns:] {
		if r.Status.IsTerminal() {
			ids = append(ids, r.ID)
		}
	}
	return ids
}

func (s *Store) GetWorkflowRun(id string) (model.WorkflowRun, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	run, ok := s.state.WorkflowRuns[id]
	if !ok {
		return model.WorkflowRun{}, ErrNotFound
	}
	return copyWorkflowRun(run), nil
}

// FindWorkflowRunByDelivery returns the run already started for a webhook delivery, so redeliveries stay idempotent.
func (s *Store) FindWorkflowRunByDelivery(workflowID, deliveryKey string) (model.WorkflowRun, bool) {
	if deliveryKey == "" {
		return model.WorkflowRun{}, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, run := range s.state.WorkflowRuns {
		if run.WorkflowID == workflowID && run.DeliveryKey == deliveryKey {
			return copyWorkflowRun(run), true
		}
	}
	return model.WorkflowRun{}, false
}

// ListWorkflowRuns returns a member's runs, newest first, optionally filtered by workflow, status, or
// waiting-for-input state. limit defaults to 50 and is capped at 200.
func (s *Store) ListWorkflowRuns(memberID, workflowID string, status model.WorkflowRunStatus, needsInputOnly bool, limit int) []model.WorkflowRun {
	if limit <= 0 {
		limit = defaultWorkflowRunLimit
	}
	limit = min(limit, MaxTerminalWorkflowRuns)
	s.mu.RLock()
	defer s.mu.RUnlock()
	var matched []*model.WorkflowRun
	for _, run := range s.state.WorkflowRuns {
		if run.MemberID != memberID ||
			(workflowID != "" && run.WorkflowID != workflowID) ||
			(status != "" && run.Status != status) ||
			(needsInputOnly && run.Status != model.WorkflowRunWaitingInput) {
			continue
		}
		matched = append(matched, run)
	}
	sortWorkflowRunsNewestFirst(matched)
	if len(matched) > limit {
		matched = matched[:limit]
	}
	out := make([]model.WorkflowRun, 0, len(matched))
	for _, run := range matched {
		out = append(out, copyWorkflowRun(run))
	}
	return out
}

// UpdateWorkflowRun applies mut to a copy of the run and stores it only when mut succeeds.
// The ID, workflow, owner, and creation time cannot be changed by mut.
func (s *Store) UpdateWorkflowRun(id string, mut func(*model.WorkflowRun) error) (model.WorkflowRun, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	run, ok := s.state.WorkflowRuns[id]
	if !ok {
		return model.WorkflowRun{}, ErrNotFound
	}
	updated := copyWorkflowRun(run)
	if err := mut(&updated); err != nil {
		return model.WorkflowRun{}, err
	}
	updated.ID, updated.WorkflowID, updated.MemberID, updated.CreatedAt = run.ID, run.WorkflowID, run.MemberID, run.CreatedAt
	updated.UpdatedAt = nowISO()
	if updated.Status.IsTerminal() && updated.CompletedAt == "" {
		updated.CompletedAt = updated.UpdatedAt
	}
	updated = copyWorkflowRun(&updated)
	if err := s.runTx(func(tx *sql.Tx) error { return upsertWorkflowRunTx(tx, updated) }); err != nil {
		return model.WorkflowRun{}, err
	}
	*run = updated
	s.signalMemberChangedLocked(run.MemberID)
	return copyWorkflowRun(run), nil
}

// ListResumableWorkflowRuns returns queued or running runs, oldest first, for the daemon to resume at startup.
func (s *Store) ListResumableWorkflowRuns() []model.WorkflowRun {
	s.mu.RLock()
	defer s.mu.RUnlock()
	var out []model.WorkflowRun
	for _, run := range s.state.WorkflowRuns {
		if run.Status == model.WorkflowRunQueued || run.Status == model.WorkflowRunRunning {
			out = append(out, copyWorkflowRun(run))
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].CreatedAt < out[j].CreatedAt || (out[i].CreatedAt == out[j].CreatedAt && out[i].ID < out[j].ID)
	})
	return out
}

func sortWorkflowRunsNewestFirst(runs []*model.WorkflowRun) {
	sort.Slice(runs, func(i, j int) bool {
		return runs[i].CreatedAt > runs[j].CreatedAt || (runs[i].CreatedAt == runs[j].CreatedAt && runs[i].ID > runs[j].ID)
	})
}

func copyWorkflow(wf *model.WorkflowDefinition) model.WorkflowDefinition {
	return model.CopyWorkflowDefinition(*wf)
}

func copyWorkflowRun(run *model.WorkflowRun) model.WorkflowRun {
	return model.CopyWorkflowRun(*run)
}
