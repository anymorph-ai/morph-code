package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	workflowMaxNameRunes        = 100
	workflowMaxDescriptionRunes = 500
	workflowMaxTags             = 12
	workflowMaxTagRunes         = 40
	workflowMaxSteps            = 16
	workflowMaxPromptRunes      = 8000
	workflowMaxQuestionRunes    = 200
	workflowMaxDetailRunes      = 1000
	workflowMaxChoices          = 8
	workflowMaxChoiceRunes      = 80
	workflowMaxDeliveryKeyLen   = 200
	workflowMaxPayloadBytes     = 64 << 10
	workflowMaxBodyBytes        = 1 << 20
	workflowMaxSignalBytes      = 32 << 10
	workflowWebhookRatePerMin   = 60
	workflowRunListDefaultLimit = 50
	workflowRunListMaxLimit     = 200
)

var (
	errWorkflowRunNotWaiting = errors.New("workflow_run_not_waiting_input")
	errWorkflowRunTerminal   = errors.New("workflow_run_terminal")
)

func (s *Server) registerWorkflowRoutes() {
	s.mux.HandleFunc("GET /v1/code/workflows", s.auth(s.handleListWorkflows))
	s.mux.HandleFunc("POST /v1/code/workflows", s.auth(s.handleCreateWorkflow))
	s.mux.HandleFunc("GET /v1/code/workflows/{id}", s.auth(s.handleGetWorkflow))
	s.mux.HandleFunc("PATCH /v1/code/workflows/{id}", s.auth(s.handleUpdateWorkflow))
	s.mux.HandleFunc("DELETE /v1/code/workflows/{id}", s.auth(s.handleDeleteWorkflow))
	s.mux.HandleFunc("POST /v1/code/workflows/{id}/rotate-hook", s.auth(s.handleRotateWorkflowHook))
	s.mux.HandleFunc("POST /v1/code/workflows/{id}/runs", s.auth(s.handleTriggerWorkflowRun))
	s.mux.HandleFunc("GET /v1/code/workflow-runs", s.auth(s.handleListWorkflowRuns))
	s.mux.HandleFunc("GET /v1/code/workflow-runs/{runId}", s.auth(s.handleGetWorkflowRun))
	s.mux.HandleFunc("POST /v1/code/workflow-runs/{runId}/signal", s.auth(s.handleSignalWorkflowRun))
	s.mux.HandleFunc("POST /v1/code/workflow-runs/{runId}/cancel", s.auth(s.handleCancelWorkflowRun))
	s.mux.HandleFunc("POST /v1/code/workflow-runs/{runId}/resume", s.auth(s.handleResumeWorkflowRun))
	// Public: the unguessable hook token is the credential.
	s.mux.HandleFunc("POST /v1/code/workflow-hooks/{hookToken}", s.handleWorkflowWebhook)
}

// workflowInput is the create/patch body. Nil fields are left unchanged on PATCH.
type workflowInput struct {
	Name        *string               `json:"name"`
	Description *string               `json:"description"`
	ProjectID   *string               `json:"projectId"`
	Enabled     *bool                 `json:"enabled"`
	TriggerType *string               `json:"triggerType"`
	Tags        *[]string             `json:"tags"`
	Steps       *[]model.WorkflowStep `json:"steps"`
}

func workflowNow() string {
	return time.Now().UTC().Format(time.RFC3339)
}

func runeLen(s string) int { return utf8.RuneCountInString(s) }

func normalizeWorkflowTags(tags []string) ([]string, error) {
	out := make([]string, 0, len(tags))
	seen := make(map[string]bool, len(tags))
	for _, t := range tags {
		t = strings.TrimSpace(t)
		if t == "" || seen[t] {
			continue
		}
		if runeLen(t) > workflowMaxTagRunes {
			return nil, fmt.Errorf("tag must be at most %d characters", workflowMaxTagRunes)
		}
		seen[t] = true
		out = append(out, t)
	}
	if len(out) > workflowMaxTags {
		return nil, fmt.Errorf("at most %d tags are allowed", workflowMaxTags)
	}
	return out, nil
}

// validateWorkflowSteps normalizes and validates steps in place, assigning step-N IDs to blank ones.
func validateWorkflowSteps(steps []model.WorkflowStep) ([]model.WorkflowStep, error) {
	if len(steps) == 0 {
		return nil, errors.New("at least one step is required")
	}
	if len(steps) > workflowMaxSteps {
		return nil, fmt.Errorf("at most %d steps are allowed", workflowMaxSteps)
	}
	out := make([]model.WorkflowStep, len(steps))
	seen := make(map[string]bool, len(steps))
	for i, st := range steps {
		st.ID = strings.TrimSpace(st.ID)
		if st.ID == "" {
			st.ID = "step-" + strconv.Itoa(i+1)
		}
		if seen[st.ID] {
			return nil, fmt.Errorf("step %d: duplicate step id %q", i+1, st.ID)
		}
		seen[st.ID] = true
		st.Name = strings.TrimSpace(st.Name)
		if runeLen(st.Name) > workflowMaxNameRunes {
			return nil, fmt.Errorf("step %d: name must be at most %d characters", i+1, workflowMaxNameRunes)
		}
		if st.Kind == "" {
			st.Kind = model.WorkflowStepPrompt
		}
		switch st.Kind {
		case model.WorkflowStepPrompt:
			st.Prompt = strings.TrimSpace(st.Prompt)
			if st.Prompt == "" {
				return nil, fmt.Errorf("step %d: prompt is required", i+1)
			}
			if runeLen(st.Prompt) > workflowMaxPromptRunes {
				return nil, fmt.Errorf("step %d: prompt must be at most %d characters", i+1, workflowMaxPromptRunes)
			}
			st.Model = strings.TrimSpace(st.Model)
			switch st.AccessMode {
			case "", model.AccessDefaultPermissions, model.AccessFullAccess, model.AccessPlan:
			default:
				return nil, fmt.Errorf("step %d: invalid accessMode %q", i+1, st.AccessMode)
			}
			switch st.ReasoningEffort {
			case "", model.EffortLow, model.EffortMedium, model.EffortHigh, model.EffortXHigh, model.EffortMax:
			default:
				return nil, fmt.Errorf("step %d: invalid reasoningEffort %q", i+1, st.ReasoningEffort)
			}
			st.QuestionTitle, st.QuestionDetail, st.Choices, st.RequireReason = "", "", nil, false
		case model.WorkflowStepAsk:
			st.QuestionTitle = strings.TrimSpace(st.QuestionTitle)
			st.QuestionDetail = strings.TrimSpace(st.QuestionDetail)
			if st.QuestionTitle == "" {
				return nil, fmt.Errorf("step %d: questionTitle is required", i+1)
			}
			if runeLen(st.QuestionTitle) > workflowMaxQuestionRunes {
				return nil, fmt.Errorf("step %d: questionTitle must be at most %d characters", i+1, workflowMaxQuestionRunes)
			}
			if runeLen(st.QuestionDetail) > workflowMaxDetailRunes {
				return nil, fmt.Errorf("step %d: questionDetail must be at most %d characters", i+1, workflowMaxDetailRunes)
			}
			choices := make([]string, 0, len(st.Choices))
			for _, c := range st.Choices {
				c = strings.TrimSpace(c)
				if c == "" {
					continue
				}
				if runeLen(c) > workflowMaxChoiceRunes {
					return nil, fmt.Errorf("step %d: choice must be at most %d characters", i+1, workflowMaxChoiceRunes)
				}
				choices = append(choices, c)
			}
			if len(choices) > workflowMaxChoices {
				return nil, fmt.Errorf("step %d: at most %d choices are allowed", i+1, workflowMaxChoices)
			}
			st.Choices = choices
			st.Prompt, st.Model, st.AccessMode, st.ReasoningEffort = "", "", "", ""
		default:
			return nil, fmt.Errorf("step %d: invalid kind %q", i+1, st.Kind)
		}
		out[i] = st
	}
	return out, nil
}

// applyWorkflowInput applies and validates in onto wf. ProjectID ownership is checked by the caller.
func applyWorkflowInput(wf *model.WorkflowDefinition, in workflowInput) error {
	if in.Name != nil {
		wf.Name = strings.TrimSpace(*in.Name)
	}
	if wf.Name == "" {
		return errors.New("name is required")
	}
	if runeLen(wf.Name) > workflowMaxNameRunes {
		return fmt.Errorf("name must be at most %d characters", workflowMaxNameRunes)
	}
	if in.Description != nil {
		wf.Description = strings.TrimSpace(*in.Description)
	}
	if runeLen(wf.Description) > workflowMaxDescriptionRunes {
		return fmt.Errorf("description must be at most %d characters", workflowMaxDescriptionRunes)
	}
	if in.ProjectID != nil {
		wf.ProjectID = strings.TrimSpace(*in.ProjectID)
	}
	if in.Enabled != nil {
		wf.Enabled = *in.Enabled
	}
	if in.Tags != nil {
		tags, err := normalizeWorkflowTags(*in.Tags)
		if err != nil {
			return err
		}
		wf.Tags = tags
	}
	if in.Steps != nil {
		steps, err := validateWorkflowSteps(*in.Steps)
		if err != nil {
			return err
		}
		wf.Steps = steps
	} else if len(wf.Steps) == 0 {
		return errors.New("at least one step is required")
	}
	if in.TriggerType != nil {
		wf.TriggerType = model.WorkflowTriggerType(strings.TrimSpace(*in.TriggerType))
	}
	switch wf.TriggerType {
	case "", model.WorkflowTriggerManual:
		wf.TriggerType = model.WorkflowTriggerManual
		wf.WebhookToken = ""
	case model.WorkflowTriggerWebhook:
		if wf.WebhookToken == "" {
			token, err := store.GenerateWebhookToken()
			if err != nil {
				return fmt.Errorf("generate webhook token: %w", err)
			}
			wf.WebhookToken = token
		}
	default:
		return fmt.Errorf("invalid triggerType %q", wf.TriggerType)
	}
	return nil
}

func workflowStoreStatus(err error) int {
	if errors.Is(err, store.ErrNotFound) {
		return http.StatusNotFound
	}
	return http.StatusInternalServerError
}

// ownedWorkflow loads a workflow and writes a 404 when it is missing or belongs to another member.
func (s *Server) ownedWorkflow(w http.ResponseWriter, r *http.Request) (model.WorkflowDefinition, string, bool) {
	memberID := memberFromReq(r)
	wf, err := s.store.GetWorkflow(strings.TrimSpace(r.PathValue("id")))
	if err != nil || !s.recordOwnedBy(wf.MemberID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "workflow_not_found"})
		return model.WorkflowDefinition{}, memberID, false
	}
	return wf, memberID, true
}

func (s *Server) ownedWorkflowRun(w http.ResponseWriter, r *http.Request) (model.WorkflowRun, bool) {
	memberID := memberFromReq(r)
	run, err := s.store.GetWorkflowRun(strings.TrimSpace(r.PathValue("runId")))
	if err != nil || !s.recordOwnedBy(run.MemberID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "workflow_run_not_found"})
		return model.WorkflowRun{}, false
	}
	return run, true
}

func (s *Server) memberOwnsProject(projectID, memberID string) bool {
	if projectID == "" {
		return false
	}
	proj, err := s.store.GetProject(projectID)
	return err == nil && s.recordOwnedBy(proj.MemberID, memberID)
}

func (s *Server) handleListWorkflows(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"workflows": s.store.ListWorkflows(memberFromReq(r))})
}

func (s *Server) handleCreateWorkflow(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	var in workflowInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, workflowMaxBodyBytes)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	wf := model.WorkflowDefinition{
		MemberID: memberID,
		OrgID:    strings.TrimSpace(r.Header.Get("X-Morph-Org")),
		Enabled:  true,
	}
	if in.Steps == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "at least one step is required"})
		return
	}
	if err := applyWorkflowInput(&wf, in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if !s.memberOwnsProject(wf.ProjectID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	created, err := s.store.CreateWorkflow(wf)
	if err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"workflow": created})
}

func (s *Server) handleGetWorkflow(w http.ResponseWriter, r *http.Request) {
	wf, memberID, ok := s.ownedWorkflow(w, r)
	if !ok {
		return
	}
	runs := s.store.ListWorkflowRuns(memberID, wf.ID, "", false, workflowRunListDefaultLimit)
	writeJSON(w, http.StatusOK, map[string]any{"workflow": wf, "runs": runs})
}

func (s *Server) handleUpdateWorkflow(w http.ResponseWriter, r *http.Request) {
	wf, memberID, ok := s.ownedWorkflow(w, r)
	if !ok {
		return
	}
	var in workflowInput
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, workflowMaxBodyBytes)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if in.ProjectID != nil {
		pid := strings.TrimSpace(*in.ProjectID)
		if pid != wf.ProjectID && !s.memberOwnsProject(pid, memberID) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return
		}
	}
	// Validate on a copy first so bad input maps to 400 rather than a store error.
	probe := wf
	probe.Steps = append([]model.WorkflowStep(nil), wf.Steps...)
	probe.Tags = append([]string(nil), wf.Tags...)
	if err := applyWorkflowInput(&probe, in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	updated, err := s.store.UpdateWorkflow(wf.ID, func(cur *model.WorkflowDefinition) error {
		return applyWorkflowInput(cur, in)
	})
	if err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"workflow": updated})
}

func (s *Server) handleDeleteWorkflow(w http.ResponseWriter, r *http.Request) {
	wf, _, ok := s.ownedWorkflow(w, r)
	if !ok {
		return
	}
	s.cancelWorkflowRunsForWorkflow(wf.ID)
	if err := s.store.DeleteWorkflow(wf.ID); err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleRotateWorkflowHook(w http.ResponseWriter, r *http.Request) {
	wf, _, ok := s.ownedWorkflow(w, r)
	if !ok {
		return
	}
	if wf.TriggerType != model.WorkflowTriggerWebhook {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "workflow_not_webhook"})
		return
	}
	token, err := store.GenerateWebhookToken()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "token_generation_failed"})
		return
	}
	updated, err := s.store.UpdateWorkflow(wf.ID, func(cur *model.WorkflowDefinition) error {
		if cur.TriggerType != model.WorkflowTriggerWebhook {
			return errors.New("workflow_not_webhook")
		}
		cur.WebhookToken = token
		return nil
	})
	if err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"workflow": updated})
}

func validWorkflowSubjectURL(u string) bool {
	return u == "" || strings.HasPrefix(u, "http://") || strings.HasPrefix(u, "https://")
}

func capWorkflowPayload(raw []byte) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	if !json.Valid([]byte(trimmed)) {
		b, _ := json.Marshal(trimmed)
		trimmed = string(b)
	}
	if len(trimmed) <= workflowMaxPayloadBytes {
		return trimmed
	}
	preview := trimmed[:workflowMaxPayloadBytes/2]
	for !utf8.ValidString(preview) && len(preview) > 0 {
		preview = preview[:len(preview)-1]
	}
	b, _ := json.Marshal(map[string]any{"truncated": true, "bytes": len(trimmed), "preview": preview})
	return string(b)
}

func newWorkflowRun(wf model.WorkflowDefinition, trigger, subjectURL, deliveryKey, payload string, tags []string) model.WorkflowRun {
	states := make([]model.WorkflowStepState, len(wf.Steps))
	for i, st := range wf.Steps {
		states[i] = model.WorkflowStepState{StepID: st.ID, StepIndex: i, Kind: st.Kind, Name: st.Name, Status: "pending"}
	}
	now := workflowNow()
	return model.WorkflowRun{
		WorkflowID:  wf.ID,
		MemberID:    wf.MemberID,
		OrgID:       wf.OrgID,
		ProjectID:   wf.ProjectID,
		Trigger:     trigger,
		Status:      model.WorkflowRunQueued,
		StepStates:  states,
		SubjectURL:  subjectURL,
		Tags:        tags,
		DeliveryKey: deliveryKey,
		PayloadJSON: payload,
		CreatedAt:   now,
		UpdatedAt:   now,
	}
}

func mergeWorkflowTags(base, extra []string) []string {
	out := make([]string, 0, len(base)+len(extra))
	seen := make(map[string]bool, len(base)+len(extra))
	for _, t := range append(append([]string(nil), base...), extra...) {
		t = strings.TrimSpace(t)
		if t == "" || seen[t] || runeLen(t) > workflowMaxTagRunes {
			continue
		}
		seen[t] = true
		out = append(out, t)
		if len(out) >= workflowMaxTags*2 {
			break
		}
	}
	return out
}

func (s *Server) handleTriggerWorkflowRun(w http.ResponseWriter, r *http.Request) {
	wf, _, ok := s.ownedWorkflow(w, r)
	if !ok {
		return
	}
	var in struct {
		Input       json.RawMessage `json:"input"`
		SubjectURL  string          `json:"subjectUrl"`
		Tags        []string        `json:"tags"`
		DeliveryKey string          `json:"deliveryKey"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, workflowMaxBodyBytes)).Decode(&in); err != nil && !errors.Is(err, io.EOF) {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "payload_too_large"})
			return
		}
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	subjectURL := strings.TrimSpace(in.SubjectURL)
	if !validWorkflowSubjectURL(subjectURL) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "subjectUrl must be an http(s) URL"})
		return
	}
	deliveryKey := strings.TrimSpace(in.DeliveryKey)
	if len(deliveryKey) > workflowMaxDeliveryKeyLen {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "deliveryKey is too long"})
		return
	}
	if deliveryKey != "" {
		if existing, found := s.store.FindWorkflowRunByDelivery(wf.ID, deliveryKey); found {
			writeJSON(w, http.StatusOK, map[string]any{"deduplicated": true, "run": existing})
			return
		}
	}
	run := newWorkflowRun(wf, string(model.WorkflowTriggerManual), subjectURL, deliveryKey,
		capWorkflowPayload(in.Input), mergeWorkflowTags(wf.Tags, in.Tags))
	created, err := s.store.CreateWorkflowRun(run)
	if err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	s.startWorkflowRunAsync(created.ID)
	writeJSON(w, http.StatusAccepted, map[string]any{"deduplicated": false, "run": created})
}

// allowWorkflowWebhook applies a sliding one-minute window per workflow.
func (s *Server) allowWorkflowWebhook(workflowID string, now time.Time) bool {
	s.workflowMu.Lock()
	defer s.workflowMu.Unlock()
	if s.workflowRateHits == nil {
		s.workflowRateHits = make(map[string][]time.Time)
	}
	cutoff := now.Add(-time.Minute)
	hits := s.workflowRateHits[workflowID]
	kept := hits[:0]
	for _, t := range hits {
		if t.After(cutoff) {
			kept = append(kept, t)
		}
	}
	if len(kept) >= workflowWebhookRatePerMin {
		s.workflowRateHits[workflowID] = kept
		return false
	}
	s.workflowRateHits[workflowID] = append(kept, now)
	return true
}

func workflowPayloadString(m map[string]any, key string) string {
	if v, ok := m[key].(string); ok {
		return strings.TrimSpace(v)
	}
	return ""
}

func workflowWebhookSubjectURL(r *http.Request, payload map[string]any) string {
	candidates := []string{strings.TrimSpace(r.Header.Get("X-Morph-Subject-URL"))}
	if payload != nil {
		candidates = append(candidates,
			workflowPayloadString(payload, "subjectUrl"),
			workflowPayloadString(payload, "url"),
			workflowPayloadString(payload, "html_url"))
		for _, nested := range []string{"pull_request", "issue"} {
			if m, ok := payload[nested].(map[string]any); ok {
				candidates = append(candidates, workflowPayloadString(m, "html_url"))
			}
		}
	}
	for _, c := range candidates {
		if c != "" && validWorkflowSubjectURL(c) {
			return c
		}
	}
	return ""
}

func workflowWebhookTags(r *http.Request, payload map[string]any) []string {
	var tags []string
	if h := r.Header.Get("X-Morph-Tags"); h != "" {
		tags = append(tags, strings.Split(h, ",")...)
	}
	if payload != nil {
		if arr, ok := payload["tags"].([]any); ok {
			for _, v := range arr {
				if s, ok := v.(string); ok {
					tags = append(tags, s)
				}
			}
		}
	}
	return tags
}

func (s *Server) handleWorkflowWebhook(w http.ResponseWriter, r *http.Request) {
	hookToken := strings.TrimSpace(r.PathValue("hookToken"))
	if hookToken == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "not_found"})
		return
	}
	wf, err := s.store.GetWorkflowByWebhookToken(hookToken)
	if err != nil || wf.TriggerType != model.WorkflowTriggerWebhook {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "not_found"})
		return
	}
	if org := strings.TrimSpace(r.Header.Get("X-Morph-Org")); org != "" && wf.OrgID != "" && org != wf.OrgID {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "not_found"})
		return
	}
	if !wf.Enabled {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "workflow_disabled"})
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, r.Body, workflowMaxBodyBytes))
	if err != nil {
		var tooLarge *http.MaxBytesError
		if errors.As(err, &tooLarge) {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "payload_too_large"})
			return
		}
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_body"})
		return
	}
	deliveryKey := ""
	for _, h := range []string{"X-Morph-Delivery", "X-GitHub-Delivery", "X-Delivery-Id"} {
		if v := strings.TrimSpace(r.Header.Get(h)); v != "" {
			deliveryKey = v
			break
		}
	}
	if len(deliveryKey) > workflowMaxDeliveryKeyLen {
		deliveryKey = deliveryKey[:workflowMaxDeliveryKeyLen]
	}
	if deliveryKey != "" {
		if existing, found := s.store.FindWorkflowRunByDelivery(wf.ID, deliveryKey); found {
			writeJSON(w, http.StatusOK, map[string]any{"deduplicated": true, "run": existing})
			return
		}
	}
	if !s.allowWorkflowWebhook(wf.ID, time.Now()) {
		w.Header().Set("Retry-After", "60")
		writeJSON(w, http.StatusTooManyRequests, map[string]any{"error": "rate_limited"})
		return
	}
	var payload map[string]any
	_ = json.Unmarshal(body, &payload)
	run := newWorkflowRun(wf, string(model.WorkflowTriggerWebhook), workflowWebhookSubjectURL(r, payload), deliveryKey,
		capWorkflowPayload(body), mergeWorkflowTags(wf.Tags, workflowWebhookTags(r, payload)))
	created, err := s.store.CreateWorkflowRun(run)
	if err != nil {
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	s.startWorkflowRunAsync(created.ID)
	writeJSON(w, http.StatusAccepted, map[string]any{"deduplicated": false, "run": created})
}

func (s *Server) handleListWorkflowRuns(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	q := r.URL.Query()
	needsInput := q.Get("needsInput")
	limit := workflowRunListDefaultLimit
	if raw := strings.TrimSpace(q.Get("limit")); raw != "" {
		n, err := strconv.Atoi(raw)
		if err != nil || n <= 0 {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid limit"})
			return
		}
		limit = min(n, workflowRunListMaxLimit)
	}
	runs := s.store.ListWorkflowRuns(memberID,
		strings.TrimSpace(q.Get("workflowId")),
		model.WorkflowRunStatus(strings.TrimSpace(q.Get("status"))),
		needsInput == "true" || needsInput == "1",
		limit)
	writeJSON(w, http.StatusOK, map[string]any{"runs": runs})
}

func (s *Server) handleGetWorkflowRun(w http.ResponseWriter, r *http.Request) {
	run, ok := s.ownedWorkflowRun(w, r)
	if !ok {
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"run": run})
}

func (s *Server) handleSignalWorkflowRun(w http.ResponseWriter, r *http.Request) {
	run, ok := s.ownedWorkflowRun(w, r)
	if !ok {
		return
	}
	var in struct {
		Choice string `json:"choice"`
		Reason string `json:"reason"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, workflowMaxSignalBytes)).Decode(&in); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	choice, reason := strings.TrimSpace(in.Choice), strings.TrimSpace(in.Reason)
	if run.Status != model.WorkflowRunWaitingInput || run.PendingAsk == nil {
		writeJSON(w, http.StatusConflict, map[string]any{"error": errWorkflowRunNotWaiting.Error()})
		return
	}
	if len(run.PendingAsk.Choices) > 0 {
		if choice == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "choice is required"})
			return
		}
		valid := false
		for _, c := range run.PendingAsk.Choices {
			if c == choice {
				valid = true
				break
			}
		}
		if !valid {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "choice is not one of the offered choices"})
			return
		}
	}
	if run.PendingAsk.RequireReason && reason == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "reason is required"})
		return
	}
	more := false
	updated, err := s.store.UpdateWorkflowRun(run.ID, func(cur *model.WorkflowRun) error {
		if cur.Status != model.WorkflowRunWaitingInput || cur.PendingAsk == nil {
			return errWorkflowRunNotWaiting
		}
		now := workflowNow()
		idx := cur.PendingAsk.StepIndex
		if idx >= 0 && idx < len(cur.StepStates) {
			st := &cur.StepStates[idx]
			st.Status = "completed"
			st.SignalChoice = choice
			st.SignalReason = reason
			st.CompletedAt = now
		}
		cur.PendingAsk = nil
		cur.CurrentStepIndex = idx + 1
		cur.UpdatedAt = now
		if cur.CurrentStepIndex >= len(cur.StepStates) {
			cur.Status = model.WorkflowRunCompleted
			cur.CompletedAt = now
		} else {
			cur.Status = model.WorkflowRunQueued
			more = true
		}
		return nil
	})
	if err != nil {
		if errors.Is(err, errWorkflowRunNotWaiting) {
			writeJSON(w, http.StatusConflict, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	if more {
		s.startWorkflowRunAsync(updated.ID)
	}
	writeJSON(w, http.StatusOK, map[string]any{"run": updated})
}

func (s *Server) handleCancelWorkflowRun(w http.ResponseWriter, r *http.Request) {
	run, ok := s.ownedWorkflowRun(w, r)
	if !ok {
		return
	}
	if run.Status.IsTerminal() {
		writeJSON(w, http.StatusOK, map[string]any{"run": run})
		return
	}
	s.cancelWorkflowRunExecution(run.ID, run.ThreadID)
	updated, err := s.store.UpdateWorkflowRun(run.ID, func(cur *model.WorkflowRun) error {
		if cur.Status.IsTerminal() {
			return errWorkflowRunTerminal
		}
		now := workflowNow()
		if i := cur.CurrentStepIndex; i >= 0 && i < len(cur.StepStates) {
			st := &cur.StepStates[i]
			if st.Status != "completed" && st.Status != "failed" {
				st.Status = "cancelled"
				st.CompletedAt = now
			}
		}
		cur.Status = model.WorkflowRunCancelled
		cur.PendingAsk = nil
		cur.UpdatedAt = now
		cur.CompletedAt = now
		return nil
	})
	if err != nil {
		if errors.Is(err, errWorkflowRunTerminal) {
			if latest, gErr := s.store.GetWorkflowRun(run.ID); gErr == nil {
				writeJSON(w, http.StatusOK, map[string]any{"run": latest})
				return
			}
		}
		writeJSON(w, workflowStoreStatus(err), map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"run": updated})
}

func (s *Server) handleResumeWorkflowRun(w http.ResponseWriter, r *http.Request) {
	run, ok := s.ownedWorkflowRun(w, r)
	if !ok {
		return
	}
	if run.Status != model.WorkflowRunQueued && run.Status != model.WorkflowRunRunning {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "workflow_run_not_resumable", "status": run.Status})
		return
	}
	s.startWorkflowRunAsync(run.ID)
	writeJSON(w, http.StatusAccepted, map[string]any{"run": run})
}
