package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A thread goal is the persistent /goal objective. While active it is restated in front of every turn's
// prompt (never in the stored user message), and its iteration counts the turns run toward it.

func goalNowISO() string { return time.Now().UTC().Format(time.RFC3339) }

// cloneGoal copies a goal so store state is never mutated through a shared pointer.
func cloneGoal(g *model.ThreadGoal) *model.ThreadGoal {
	if g == nil {
		return nil
	}
	cp := *g
	if g.Criteria != nil {
		cp.Criteria = append([]string(nil), g.Criteria...)
	}
	return &cp
}

func (s *Server) broadcastThreadGoal(th model.Thread) {
	s.broadcast(model.StreamEvent{Type: "goal", ThreadID: th.ID, Thread: &th, Timestamp: goalNowISO()})
}

// setThreadGoal stores goal (nil clears it) on the thread and tells the thread's listeners.
func (s *Server) setThreadGoal(id string, goal *model.ThreadGoal) (model.Thread, error) {
	updated, err := s.store.UpdateThread(id, func(t *model.Thread) {
		t.Goal = cloneGoal(goal)
	})
	if err != nil {
		return model.Thread{}, err
	}
	s.broadcastThreadGoal(updated)
	return updated, nil
}

func (s *Server) handleGetThreadGoal(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"goal": th.Goal})
}

func (s *Server) handlePutThreadGoal(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Text     string   `json:"text"`
		Criteria []string `json:"criteria"`
		Status   string   `json:"status"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	text, criteria, status, err := model.ValidateAndNormalizeGoal(body.Text, body.Criteria, body.Status)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	now := goalNowISO()
	updated, err := s.setThreadGoal(th.ID, &model.ThreadGoal{Text: text, Status: status, Criteria: criteria, CreatedAt: now, UpdatedAt: now})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"goal": updated.Goal})
}

func (s *Server) handlePatchThreadGoal(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Text     *string   `json:"text"`
		Criteria *[]string `json:"criteria"`
		Status   *string   `json:"status"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64<<10)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if th.Goal == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "goal_not_found"})
		return
	}
	goal := cloneGoal(th.Goal)
	if body.Text != nil {
		text, err := model.NormalizeGoalText(*body.Text)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		goal.Text = text
	}
	if body.Criteria != nil {
		criteria, err := model.NormalizeGoalCriteria(*body.Criteria)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		goal.Criteria = criteria
	}
	if body.Status != nil {
		status := strings.ToLower(strings.TrimSpace(*body.Status))
		if !model.ValidGoalStatus(status) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": model.ErrGoalInvalidStatus.Error()})
			return
		}
		goal.Status = status
	}
	goal.UpdatedAt = goalNowISO()
	updated, err := s.setThreadGoal(th.ID, goal)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"goal": updated.Goal})
}

func (s *Server) handleDeleteThreadGoal(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if _, err := s.setThreadGoal(th.ID, nil); err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"goal": nil})
}

// formatPromptWithGoal puts the thread's active goal in front of a turn's prompt. A paused, completed or
// missing goal leaves the prompt as it is.
func formatPromptWithGoal(prompt string, goal *model.ThreadGoal) string {
	if goal == nil || goal.Status != model.GoalStatusActive || strings.TrimSpace(goal.Text) == "" {
		return prompt
	}
	var b strings.Builder
	b.WriteString("[Persistent Thread Goal]\n")
	fmt.Fprintf(&b, "Status: %s (iteration %d)\n", goal.Status, goal.Iteration)
	fmt.Fprintf(&b, "Goal: %s\n", goal.Text)
	if len(goal.Criteria) > 0 {
		b.WriteString("Success criteria:\n")
		for _, c := range goal.Criteria {
			fmt.Fprintf(&b, "- %s\n", c)
		}
	}
	b.WriteString("Keep working toward this goal across turns. When every criterion is met, say so clearly.\n")
	b.WriteString("[/Persistent Thread Goal]\n\n")
	b.WriteString(prompt)
	return b.String()
}

// goalSummary is a one-line description of the thread's goal for the member.
func goalSummary(ctx context.Context, goal *model.ThreadGoal) string {
	if goal == nil {
		return i18n.T(ctx, "설정된 목표가 없습니다.", "No goal is set.")
	}
	status := goal.Status
	switch goal.Status {
	case model.GoalStatusActive:
		status = i18n.T(ctx, "진행 중", "active")
	case model.GoalStatusPaused:
		status = i18n.T(ctx, "일시정지", "paused")
	case model.GoalStatusCompleted:
		status = i18n.T(ctx, "완료", "completed")
	}
	summary := fmt.Sprintf(i18n.T(ctx, "목표(%s, %d회차): %s", "Goal (%s, iteration %d): %s"), status, goal.Iteration, goal.Text)
	if n := len(goal.Criteria); n > 0 {
		summary += fmt.Sprintf(i18n.T(ctx, " · 기준 %d개", " · %d criteria"), n)
	}
	return summary
}

// applyGoalSlashControl handles the /goal controls that need no agent turn: status, pause, resume, done and
// clear. It reports whether it answered the request; "set" and anything else are left to the turn.
func (s *Server) applyGoalSlashControl(w http.ResponseWriter, r *http.Request, th *model.Thread, action, arg string) bool {
	_ = arg
	ctx := s.langContext(memberFromReq(r))
	var next *model.ThreadGoal
	switch action {
	case "status":
		writeJSON(w, http.StatusOK, map[string]any{
			"goalControl": true, "action": action, "goal": th.Goal, "notice": goalSummary(ctx, th.Goal), "thread": th,
		})
		return true
	case "clear":
		next = nil
	case "pause", "resume", "done":
		if th.Goal == nil {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "goal_not_found", "notice": goalSummary(ctx, nil)})
			return true
		}
		next = cloneGoal(th.Goal)
		switch action {
		case "pause":
			next.Status = model.GoalStatusPaused
		case "resume":
			next.Status = model.GoalStatusActive
		case "done":
			next.Status = model.GoalStatusCompleted
		}
		next.UpdatedAt = goalNowISO()
	default:
		return false
	}
	updated, err := s.setThreadGoal(th.ID, next)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return true
	}
	*th = updated
	notice := goalSummary(ctx, updated.Goal)
	if action == "clear" {
		notice = i18n.T(ctx, "목표를 지웠습니다.", "Goal cleared.")
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"goalControl": true, "action": action, "goal": updated.Goal, "notice": notice, "thread": updated,
	})
	return true
}

// prepareGoalTurn runs for every fresh (non-resume) turn: a "/goal <text>" request (including multi-chip
// combinations such as "/safe-work /goal <text>" or "/goal /safe-work <text>") sets a new active goal, and
// an active goal counts one more iteration. It returns the thread with its goal as stored.
func (s *Server) prepareGoalTurn(th model.Thread, rawPrompt string, slash slashExpansion) model.Thread {
	var goal *model.ThreadGoal
	var goalArg string
	if action, arg, ok := model.ParseGoalSlashCommand(rawPrompt); ok && action == "set" {
		goalArg = arg
		if slash.HasCommand("goal") && strings.TrimSpace(slash.Args) != "" {
			goalArg = slash.Args
		}
	} else if slash.HasCommand("goal") && strings.TrimSpace(slash.Args) != "" {
		goalArg = slash.Args
	}
	if goalArg != "" {
		if text, err := model.NormalizeGoalText(goalArg); err == nil {
			now := goalNowISO()
			goal = &model.ThreadGoal{Text: text, Status: model.GoalStatusActive, CreatedAt: now, UpdatedAt: now}
		}
	}
	if goal == nil {
		if th.Goal == nil || th.Goal.Status != model.GoalStatusActive {
			return th
		}
		goal = cloneGoal(th.Goal)
	}
	goal.Iteration++
	goal.UpdatedAt = goalNowISO()
	updated, err := s.setThreadGoal(th.ID, goal)
	if err != nil {
		// The thread vanished mid-request; its turn fails when it stores the request.
		th.Goal = goal
		return th
	}
	th.Goal = updated.Goal
	return th
}
