package server

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func (s *Server) handleListApprovals(w http.ResponseWriter, r *http.Request) {
	pendingOnly := r.URL.Query().Get("pending") == "1"
	writeJSON(w, http.StatusOK, map[string]any{
		"approvals": s.store.ListApprovals(memberFromReq(r), pendingOnly),
	})
}

func (s *Server) handleDecideApproval(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	memberID := memberFromReq(r)
	apr, err := s.store.GetApproval(id)
	if err != nil || !ownedBy(apr.MemberID, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "approval_not_found"})
		return
	}
	var body struct {
		Decision model.ApprovalDecision `json:"decision"`
		Reason   string                 `json:"reason"`
		Prefix   string                 `json:"prefix"`
		Scope    string                 `json:"scope"`
		// TargetAccessMode and ClearContext are the member's choice on a plan approval: the mode the
		// implementation runs in, and whether it starts in a new session with only the plan.
		TargetAccessMode model.AccessMode `json:"targetAccessMode"`
		ClearContext     bool             `json:"clearContext"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	switch body.Decision {
	case model.ApprovalAllowOnce, model.ApprovalAllowThread, model.ApprovalAllowPrefix, model.ApprovalDenied:
	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_decision"})
		return
	}
	switch body.TargetAccessMode {
	case "", model.AccessDefaultPermissions, model.AccessFullAccess, model.AccessPlan:
	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_target_access_mode"})
		return
	}
	if body.Decision == model.ApprovalAllowThread && !model.AllowsThreadWideApproval(apr.ActionKind) {
		writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": store.ErrThreadApprovalBlock.Error() + ": " + apr.ActionKind})
		return
	}
	var rule *model.ApprovalRule
	if body.Decision == model.ApprovalAllowPrefix {
		if !model.AllowsPrefixApproval(apr.ActionKind) {
			writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": store.ErrPrefixApprovalBlock.Error() + ": " + apr.ActionKind})
			return
		}
		projectID := apr.ProjectID
		switch strings.ToLower(strings.TrimSpace(body.Scope)) {
		case "", "project":
		case "global":
			projectID = ""
		default:
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_scope"})
			return
		}
		prefix := strings.TrimSpace(body.Prefix)
		if prefix == "" {
			prefix = apr.CommandPrefix
		}
		if prefix == "" {
			prefix = harness.CommandPrefixOf(apr.CommandPreview)
		}
		saved, err := s.store.CreateApprovalRule(model.ApprovalRule{
			MemberID:   memberID,
			ProjectID:  projectID,
			ActionKind: apr.ActionKind,
			Prefix:     prefix,
		})
		if err != nil {
			writeApprovalRuleError(w, err)
			return
		}
		rule = &saved
	}
	updated, err := s.store.DecideApprovalWithReason(id, body.Decision, memberID, body.Reason)
	if err != nil {
		status := http.StatusBadRequest
		if errors.Is(err, store.ErrNotFound) {
			status = http.StatusNotFound
		} else if errors.Is(err, store.ErrThreadApprovalBlock) || errors.Is(err, store.ErrPrefixApprovalBlock) {
			status = http.StatusUnprocessableEntity
		}
		writeJSON(w, status, map[string]any{"error": err.Error()})
		return
	}
	// An approved plan switches the thread to the mode the member picked for the implementation.
	var choice *planChoice
	var thread *model.Thread
	if updated.ActionKind == planApprovalKind && body.Decision != model.ApprovalDenied {
		mode := body.TargetAccessMode
		if mode == "" {
			mode = model.AccessDefaultPermissions
		}
		choice = &planChoice{targetAccessMode: mode, clearContext: body.ClearContext}
		updated.TargetAccessMode, updated.ClearContext = mode, body.ClearContext
		if th, err := s.store.MarkThread(updated.ThreadID, func(t *model.Thread) { t.AccessMode = mode }); err == nil {
			thread = &th
		}
	}
	s.aprMu.Lock()
	ch, waiting := s.pendingApr[id]
	s.aprMu.Unlock()
	if waiting {
		if choice != nil {
			planChoices.Store(planChoiceKey{server: s, approvalID: id}, *choice)
		}
		if th, err := s.store.MarkThread(updated.ThreadID, func(t *model.Thread) {
			if t.Status == model.ThreadIdle || t.Status == model.ThreadAwaitingApproval {
				t.Status = model.ThreadRunning
			}
		}); err == nil {
			thread = &th
		}
		select {
		case ch <- body.Decision:
		default:
		}
	}
	block := approvalBlock(updated)
	s.publish(model.StreamEvent{
		Type:      "approval_decided",
		ThreadID:  updated.ThreadID,
		Approval:  &updated,
		Block:     &block,
		Thread:    thread,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
	response := map[string]any{"approval": updated}
	if rule != nil {
		response["rule"] = rule
	}
	if thread != nil {
		response["thread"] = thread
	}
	writeJSON(w, http.StatusOK, response)
}

const (
	questionWaitMaxSeconds = 40
	questionPendingTTL     = 15 * time.Minute
)

func (s *Server) handleCreateSecretRequest(w http.ResponseWriter, r *http.Request) {
	s.createInteractiveQuestionHTTP(w, r, r.PathValue("id"), true)
}

func (s *Server) handleCreateQuestion(w http.ResponseWriter, r *http.Request) {
	s.createInteractiveQuestionHTTP(w, r, "", false)
}

func (s *Server) createInteractiveQuestionHTTP(w http.ResponseWriter, r *http.Request, pathThreadID string, forceSecret bool) {
	var body struct {
		ThreadID    string               `json:"threadId"`
		Kind        string               `json:"kind"`
		Label       string               `json:"label"`
		Title       string               `json:"title"`
		Reason      string               `json:"reason"`
		Message     string               `json:"message"`
		Question    string               `json:"question"`
		Placeholder string               `json:"placeholder"`
		URL         string               `json:"url"`
		FieldID       string               `json:"fieldId"`
		EnvKey        string               `json:"envKey"`
		CLIPreset     string               `json:"cliPreset"`
		SaveToProject bool                 `json:"saveToProject"`
		IsSecret      bool                 `json:"isSecret"`
		Questions   []model.QuestionItem `json:"questions"`
		WaitSeconds int                  `json:"waitSeconds"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	threadID := firstNonEmpty(pathThreadID, body.ThreadID)
	if threadID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "thread_id_required"})
		return
	}
	th, ok := s.memberThread(r, threadID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}

	isSecret := forceSecret || strings.EqualFold(strings.TrimSpace(body.Kind), "secret") || body.IsSecret
	title := firstNonEmpty(body.Title, body.Label)
	if title == "" {
		if isSecret {
			title = i18n.T(r.Context(), "시크릿 입력 요청", "Secret Input Required")
		} else {
			title = i18n.T(r.Context(), "확인이 필요합니다", "Confirmation Required")
		}
	}
	message := firstNonEmpty(body.Reason, body.Message, body.Question)
	if u := strings.TrimSpace(body.URL); u != "" {
		if message == "" {
			message = u
		} else if !strings.Contains(message, u) {
			message = message + "\n" + u
		}
	}

	items := make([]model.QuestionItem, 0, max(1, len(body.Questions)))
	if len(body.Questions) > 0 {
		for idx, it := range body.Questions {
			if strings.TrimSpace(it.ID) == "" {
				it.ID = fmt.Sprintf("q%d", idx+1)
			}
			if isSecret {
				it.IsSecret = true
			}
			items = append(items, it)
		}
	} else {
		fieldID := firstNonEmpty(body.FieldID, "secret")
		promptText := firstNonEmpty(body.Question, body.Reason, body.Label, title)
		if promptText == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "question_required"})
			return
		}
		items = append(items, model.QuestionItem{
			ID:            fieldID,
			Header:        firstNonEmpty(body.Label, title),
			Question:      promptText,
			AllowOther:    true,
			IsSecret:      isSecret,
			EnvKey:        strings.TrimSpace(body.EnvKey),
			CLIPreset:     strings.ToLower(strings.TrimSpace(body.CLIPreset)),
			SaveToProject: body.SaveToProject,
		})
	}
	isSecret = isSecret || hasSecretQuestion(items)

	memberID := memberFromReq(r)
	now := time.Now().UTC().Format(time.RFC3339)
	id := fmt.Sprintf("q-%d-%d", time.Now().UnixNano(), s.seq.Add(1))
	q := model.UserQuestion{
		ID:        id,
		ThreadID:  th.ID,
		ProjectID: th.ProjectID,
		MemberID:  memberID,
		Title:     title,
		Message:   message,
		Questions: items,
		Status:    "pending",
		CreatedAt: now,
	}

	ch := make(chan model.QuestionResponse, 1)
	s.qMu.Lock()
	s.pendingQ[id] = ch
	s.pendingQuestions[id] = q
	s.questionOwners[id] = memberID
	s.qMu.Unlock()
	s.store.NotifyMemberChanged(memberID)

	time.AfterFunc(questionPendingTTL, func() {
		s.qMu.Lock()
		expired := false
		if s.pendingQ[id] == ch {
			delete(s.pendingQ, id)
			delete(s.pendingQuestions, id)
			delete(s.questionOwners, id)
			expired = true
		}
		s.qMu.Unlock()
		if expired {
			s.store.NotifyMemberChanged(memberID)
		}
	})

	blkKind := model.BlockQuestion
	if isSecret {
		blkKind = model.TurnBlockSecretRequest
	}
	blk := model.TurnBlock{
		ID:         "blk-q-" + id,
		Kind:       blkKind,
		Title:      q.Title,
		Content:    q.Message,
		Status:     "pending",
		QuestionID: id,
		Questions:  q.Questions,
	}
	if s.turnFor(th.ID) != nil {
		s.publish(model.StreamEvent{
			Type:      "question_required",
			ThreadID:  th.ID,
			Block:     &blk,
			Question:  &q,
			Timestamp: now,
		})
	} else {
		msg, err := s.store.AppendMessage(model.Message{
			ThreadID: th.ID,
			Role:     "assistant",
			Content:  q.Title,
			Blocks:   []model.TurnBlock{blk},
		})
		ev := model.StreamEvent{
			Type:      "question_required",
			ThreadID:  th.ID,
			Block:     &blk,
			Question:  &q,
			Timestamp: now,
		}
		if err == nil {
			ev.MessageID = msg.ID
			ev.Message = &msg
		}
		s.broadcast(ev)
	}

	pendingStatus := "pending"
	if isSecret {
		pendingStatus = "awaiting_secret"
	}

	if body.WaitSeconds > 0 {
		wait := time.Duration(min(body.WaitSeconds, questionWaitMaxSeconds)) * time.Second
		timer := time.NewTimer(wait)
		defer timer.Stop()
		select {
		case resp := <-ch:
			s.qMu.Lock()
			if s.pendingQ[id] == ch {
				delete(s.pendingQ, id)
				delete(s.questionOwners, id)
			}
			s.qMu.Unlock()
			status := "answered"
			if resp.Action == "decline" {
				status = "declined"
			}
			writeJSON(w, http.StatusOK, map[string]any{
				"questionId": id,
				"status":     status,
				"action":     resp.Action,
				"answers":    resp.Answers,
			})
			return
		case <-timer.C:
		case <-r.Context().Done():
			return
		}
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"questionId": id,
		"question":   q,
		"status":     pendingStatus,
	})
}

func (s *Server) handleWaitQuestion(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	memberID := memberFromReq(r)
	var body struct {
		WaitSeconds int `json:"waitSeconds"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	waitSec := body.WaitSeconds
	if waitSec <= 0 {
		waitSec = questionWaitMaxSeconds
	}
	waitSec = min(waitSec, questionWaitMaxSeconds)

	s.qMu.Lock()
	ch, ok := s.pendingQ[id]
	owner := s.questionOwners[id]
	q, stillPending := s.pendingQuestions[id]
	if owner == "" && stillPending {
		owner = q.MemberID
	}
	s.qMu.Unlock()

	if !ok || !ownedBy(owner, memberID) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "question_not_found"})
		return
	}

	timer := time.NewTimer(time.Duration(waitSec) * time.Second)
	defer timer.Stop()
	select {
	case resp := <-ch:
		s.qMu.Lock()
		if s.pendingQ[id] == ch {
			delete(s.pendingQ, id)
			delete(s.questionOwners, id)
		}
		s.qMu.Unlock()
		status := "answered"
		if resp.Action == "decline" {
			status = "declined"
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"questionId": id,
			"status":     status,
			"action":     resp.Action,
			"answers":    resp.Answers,
		})
	case <-timer.C:
		pendingStatus := "awaiting_secret"
		if stillPending && !hasSecretQuestion(q.Questions) {
			pendingStatus = "pending"
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"questionId": id,
			"status":     pendingStatus,
		})
	case <-r.Context().Done():
		return
	}
}

// listPendingQuestions returns all pending interactive questions visible to memberID,
// optionally narrowed to a single thread, in deterministic newest-first order.
func (s *Server) listPendingQuestions(memberID, threadFilter string) []model.UserQuestion {
	s.qMu.Lock()
	out := make([]model.UserQuestion, 0, len(s.pendingQuestions))
	for _, q := range s.pendingQuestions {
		if q.Status != "pending" {
			continue
		}
		if !ownedBy(q.MemberID, memberID) {
			continue
		}
		if threadFilter != "" && q.ThreadID != threadFilter {
			continue
		}
		out = append(out, q)
	}
	s.qMu.Unlock()
	slices.SortFunc(out, func(a, b model.UserQuestion) int {
		if a.CreatedAt != b.CreatedAt {
			return strings.Compare(b.CreatedAt, a.CreatedAt)
		}
		return strings.Compare(b.ID, a.ID)
	})
	return out
}

func (s *Server) handleListQuestions(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	threadFilter := strings.TrimSpace(r.URL.Query().Get("threadId"))
	writeJSON(w, http.StatusOK, map[string]any{"questions": s.listPendingQuestions(memberID, threadFilter)})
}

func (s *Server) handleAnswerQuestion(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	memberID := memberFromReq(r)
	var body model.QuestionResponse
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	action := strings.ToLower(strings.TrimSpace(body.Action))
	if action == "" {
		action = "accept"
	}
	if action != "accept" && action != "decline" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_action"})
		return
	}
	body.Action = action

	s.qMu.Lock()
	q, ok := s.pendingQuestions[id]
	ch := s.pendingQ[id]
	if !ok || !ownedBy(q.MemberID, memberID) {
		s.qMu.Unlock()
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "question_not_found"})
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	redactedAnswers := redactSecretAnswers(q.Questions, body.Answers)
	if action == "accept" {
		q.Status = "answered"
		q.Answers = redactedAnswers
	} else {
		q.Status = "declined"
	}
	q.AnsweredAt = now
	delete(s.pendingQuestions, id)
	s.qMu.Unlock()
	s.store.NotifyMemberChanged(memberOr(q.MemberID, memberID))

	// Pass real answer values ONLY in-memory to the waiting CLI callback.
	if ch != nil {
		select {
		case ch <- body:
		default:
		}
	}

	blkKind := model.BlockQuestion
	if hasSecretQuestion(q.Questions) {
		blkKind = model.TurnBlockSecretRequest
	}
	s.publish(model.StreamEvent{
		Type:     "question_answered",
		ThreadID: q.ThreadID,
		Question: &q,
		Block: &model.TurnBlock{
			ID:              "blk-q-" + q.ID,
			Kind:            blkKind,
			Title:           q.Title,
			Content:         q.Message,
			Status:          q.Status,
			QuestionID:      q.ID,
			Questions:       q.Questions,
			QuestionAnswers: redactedAnswers,
		},
		Timestamp: now,
	})
	writeJSON(w, http.StatusOK, map[string]any{"question": q})
}

// resolvePendingQuestionWithSteer unblocks a turn paused on a non-secret interactive question when the member
// replies through the thread composer instead of the question card. Secret requests are never auto-answered.
func (s *Server) resolvePendingQuestionWithSteer(threadID, prompt string) bool {
	text := strings.TrimSpace(prompt)
	if threadID == "" || text == "" {
		return false
	}
	s.qMu.Lock()
	var matchedID string
	var q model.UserQuestion
	var ch chan model.QuestionResponse
	for id, candidate := range s.pendingQuestions {
		if candidate.ThreadID != threadID || candidate.Status != "pending" {
			continue
		}
		if hasSecretQuestion(candidate.Questions) || len(candidate.Questions) == 0 {
			continue
		}
		matchedID = id
		q = candidate
		ch = s.pendingQ[id]
		break
	}
	if matchedID == "" {
		s.qMu.Unlock()
		return false
	}
	now := time.Now().UTC().Format(time.RFC3339)
	answers := make(map[string][]string, len(q.Questions))
	for _, item := range q.Questions {
		if item.ID != "" {
			answers[item.ID] = []string{text}
		}
	}
	q.Status = "answered"
	q.Answers = answers
	q.AnsweredAt = now
	delete(s.pendingQuestions, matchedID)
	s.qMu.Unlock()

	s.store.NotifyMemberChanged(q.MemberID)
	if ch != nil {
		select {
		case ch <- model.QuestionResponse{Action: "accept", Answers: answers}:
		default:
		}
	}
	s.publish(model.StreamEvent{
		Type:     "question_answered",
		ThreadID: q.ThreadID,
		Question: &q,
		Block: &model.TurnBlock{
			ID:              "blk-q-" + q.ID,
			Kind:            model.BlockQuestion,
			Title:           q.Title,
			Content:         q.Message,
			Status:          q.Status,
			QuestionID:      q.ID,
			Questions:       q.Questions,
			QuestionAnswers: answers,
		},
		Timestamp: now,
	})
	return true
}

func hasSecretQuestion(items []model.QuestionItem) bool {
	for _, it := range items {
		if it.IsSecret {
			return true
		}
	}
	return false
}

func redactSecretAnswers(items []model.QuestionItem, answers map[string][]string) map[string][]string {
	if len(answers) == 0 {
		return nil
	}
	secretIDs := make(map[string]bool)
	for _, it := range items {
		if it.IsSecret {
			secretIDs[it.ID] = true
		}
	}
	out := make(map[string][]string, len(answers))
	for k, vals := range answers {
		if secretIDs[k] {
			redacted := make([]string, len(vals))
			for i := range vals {
				redacted[i] = "[REDACTED]"
			}
			out[k] = redacted
		} else {
			cp := make([]string, len(vals))
			copy(cp, vals)
			out[k] = cp
		}
	}
	return out
}

// handleEmitVisual allows agents or plugins to emit an inline rendered HTML/chart card into a thread's timeline.
func (s *Server) handleEmitVisual(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Title  string `json:"title"`
		HTML   string `json:"html"`
		Height int    `json:"height"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	html := strings.TrimSpace(body.HTML)
	if html == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "html_required"})
		return
	}
	if len(html) > 512*1024 {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "html_too_large"})
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	blk := model.TurnBlock{
		ID:     "blk-vis-" + id + "-" + now,
		Kind:   model.TurnBlockHTMLPreview,
		Title:  strings.TrimSpace(body.Title),
		HTML:   html,
		Height: body.Height,
		Status: "ok",
	}
	if lt := s.turnFor(id); lt != nil {
		s.publishTurn(lt, model.StreamEvent{
			Type:      "html_preview",
			ThreadID:  id,
			Block:     &blk,
			Timestamp: now,
		})
		writeJSON(w, http.StatusCreated, map[string]any{"block": blk})
		return
	}
	msg, err := s.store.AppendMessage(model.Message{
		ThreadID: id,
		Role:     "assistant",
		Content:  blk.Title,
		Blocks:   []model.TurnBlock{blk},
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.broadcast(model.StreamEvent{
		Type:      "html_preview",
		ThreadID:  id,
		MessageID: msg.ID,
		Message:   &msg,
		Block:     &blk,
		Timestamp: now,
	})
	writeJSON(w, http.StatusCreated, map[string]any{"block": blk, "message": msg})
}

func (s *Server) handleGetArtifact(w http.ResponseWriter, r *http.Request) {
	art, ok := s.memberArtifact(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"artifact": art})
}
