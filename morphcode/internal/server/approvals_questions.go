package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net/http"
	"os"
	"path/filepath"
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
		"approvals": s.listMemberApprovals(memberFromReq(r), pendingOnly),
	})
}

func (s *Server) handleDecideApproval(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	memberID := memberFromReq(r)
	apr, err := s.store.GetApproval(id)
	if err != nil || !s.recordOwnedBy(apr.MemberID, memberID) {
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
		// VaultPasscode unlocks the member's password-sealed Remote Approval 1Password Vault for one
		// approved `vault_secret_use` operation. Never logged or persisted.
		VaultPasscode string `json:"vaultPasscode"`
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
	s.aprMu.Lock()
	ch, waiting := s.pendingApr[id]
	s.aprMu.Unlock()
	keepRunning := waiting || s.turnFor(apr.ThreadID) != nil
	if apr.InTurn && !keepRunning {
		if apr.Status == model.ApprovalPending {
			updated, decNow, decErr := s.store.DecidePendingApprovalWithOptions(id, model.ApprovalDenied, "system-expired", store.DecideApprovalOptions{
				Reason: "approval expired after turn ended",
			})
			if decErr == nil && decNow {
				var thread *model.Thread
				if th, tErr := s.store.GetThread(apr.ThreadID); tErr == nil {
					thread = &th
				}
				block := approvalBlock(updated)
				s.publish(model.StreamEvent{
					Type:      "approval_decided",
					ThreadID:  apr.ThreadID,
					Approval:  &updated,
					Block:     &block,
					Thread:    thread,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}
		}
		writeJSON(w, http.StatusConflict, map[string]any{"error": "approval_expired"})
		return
	}
	if apr.Status != model.ApprovalPending {
		response := map[string]any{"approval": apr, "alreadyDecided": true}
		if th, tErr := s.store.GetThread(apr.ThreadID); tErr == nil {
			response["thread"] = &th
		}
		writeJSON(w, http.StatusOK, response)
		return
	}
	if !apr.InTurn && !waiting && isPluginApprovalExpired(apr, time.Now()) {
		updated, decNow, decErr := s.store.DecidePendingApprovalWithOptions(id, model.ApprovalDenied, "system-expired", store.DecideApprovalOptions{
			Reason:      "approval expired after 24h",
			KeepRunning: keepRunning,
		})
		if decErr == nil && decNow {
			var thread *model.Thread
			if th, tErr := s.store.GetThread(apr.ThreadID); tErr == nil {
				thread = &th
			}
			block := approvalBlock(updated)
			s.publish(model.StreamEvent{
				Type:      "approval_decided",
				ThreadID:  apr.ThreadID,
				Approval:  &updated,
				Block:     &block,
				Thread:    thread,
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		}
		writeJSON(w, http.StatusConflict, map[string]any{"error": "approval_expired"})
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
	willResume := !waiting && shouldAutoResumeApproval(apr, body.Decision, body.Reason)
	updated, decidedNow, err := s.store.DecidePendingApprovalWithOptions(id, body.Decision, memberID, store.DecideApprovalOptions{
		Reason:      body.Reason,
		KeepRunning: keepRunning || willResume,
	})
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
	if !decidedNow {
		response := map[string]any{"approval": updated, "alreadyDecided": true}
		if th, tErr := s.store.GetThread(updated.ThreadID); tErr == nil {
			response["thread"] = &th
		}
		writeJSON(w, http.StatusOK, response)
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
	var runResumedTurn func()
	if keepRunning {
		if waiting && choice != nil {
			planChoices.Store(planChoiceKey{server: s, approvalID: id}, *choice)
		}
		if th, err := s.store.MarkThread(updated.ThreadID, func(t *model.Thread) {
			if t.Status == model.ThreadIdle {
				t.Status = model.ThreadRunning
			}
		}); err == nil {
			thread = &th
		}
		if waiting {
			select {
			case ch <- body.Decision:
			default:
			}
		} else if willResume {
			resumedThread, runFn := s.scheduleApprovalResume(updated, memberID)
			if resumedThread != nil {
				thread = resumedThread
			}
			runResumedTurn = runFn
		}
	} else if willResume {
		resumedThread, runFn := s.scheduleApprovalResume(updated, memberID)
		if resumedThread != nil {
			thread = resumedThread
		}
		runResumedTurn = runFn
		if runResumedTurn == nil && s.turnFor(updated.ThreadID) == nil {
			if idle, mErr := s.store.MarkThread(updated.ThreadID, func(t *model.Thread) {
				if t.Status == model.ThreadRunning {
					t.Status = model.ThreadIdle
				}
			}); mErr == nil {
				thread = &idle
			}
		}
	}
	if thread == nil {
		if th, err := s.store.GetThread(updated.ThreadID); err == nil {
			thread = &th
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
	if runResumedTurn != nil {
		go runResumedTurn()
	}
	response := map[string]any{"approval": updated}
	if rule != nil {
		response["rule"] = rule
	}
	if thread != nil {
		response["thread"] = thread
	}
	writeJSON(w, http.StatusOK, response)
}

func shouldAutoResumeApproval(apr model.Approval, decision model.ApprovalDecision, reason string) bool {
	src := effectiveApprovalSource(apr)
	if src != model.ApprovalSourcePlugin && src != model.ApprovalSourceGitPush {
		return false
	}
	switch decision {
	case model.ApprovalAllowOnce, model.ApprovalAllowThread:
		return true
	case model.ApprovalDenied:
		return strings.TrimSpace(reason) != ""
	default:
		return false
	}
}

func isPluginApprovalExpired(apr model.Approval, now time.Time) bool {
	src := effectiveApprovalSource(apr)
	if src != model.ApprovalSourcePlugin && src != model.ApprovalSourceGitPush {
		return false
	}
	raw := strings.TrimSpace(apr.CreatedAt)
	if raw == "" {
		return false
	}
	created, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return false
	}
	return now.Sub(created) >= pluginApprovalTTL
}

func (s *Server) markApprovalConsumed(threadID, approvalID string) {
	if approvalID == "" {
		return
	}
	now := time.Now()
	s.turnMu.Lock()
	if s.consumedApprovals == nil {
		s.consumedApprovals = make(map[string]time.Time)
	}
	if len(s.consumedApprovals) > 256 {
		cutoff := now.Add(-10 * time.Minute)
		for k, ts := range s.consumedApprovals {
			if ts.Before(cutoff) {
				delete(s.consumedApprovals, k)
			}
		}
	}
	s.consumedApprovals[approvalID] = now
	if threadID != "" {
		if list := s.pendingApprovalResumes[threadID]; len(list) > 0 {
			filtered := list[:0]
			for _, item := range list {
				if item.ID != approvalID {
					filtered = append(filtered, item)
				}
			}
			if len(filtered) == 0 {
				delete(s.pendingApprovalResumes, threadID)
			} else {
				s.pendingApprovalResumes[threadID] = filtered
			}
		}
	}
	s.turnMu.Unlock()
}

func (s *Server) enqueuePendingApprovalResumeLocked(apr model.Approval) {
	if s.pendingApprovalResumes == nil {
		s.pendingApprovalResumes = make(map[string][]model.Approval)
	}
	for _, existing := range s.pendingApprovalResumes[apr.ThreadID] {
		if existing.ID == apr.ID {
			return
		}
	}
	s.pendingApprovalResumes[apr.ThreadID] = append(s.pendingApprovalResumes[apr.ThreadID], apr)
}

func (s *Server) takePendingApprovalResumesLocked(threadID string) []model.Approval {
	list := s.pendingApprovalResumes[threadID]
	if len(list) == 0 {
		return nil
	}
	delete(s.pendingApprovalResumes, threadID)
	out := make([]model.Approval, len(list))
	copy(out, list)
	return out
}

func (s *Server) clearPendingApprovalResumesForThreadLocked(threadID string) {
	delete(s.pendingApprovalResumes, threadID)
}

func (s *Server) scheduleApprovalResume(apr model.Approval, memberID string) (*model.Thread, func()) {
	s.turnMu.Lock()
	if s.stopping {
		s.turnMu.Unlock()
		return nil, nil
	}
	if _, consumed := s.consumedApprovals[apr.ID]; consumed {
		s.turnMu.Unlock()
		return nil, nil
	}
	if s.turns[apr.ThreadID] != nil {
		s.enqueuePendingApprovalResumeLocked(apr)
		s.turnMu.Unlock()
		return nil, nil
	}
	th, err := s.store.GetThread(apr.ThreadID)
	if err != nil {
		s.turnMu.Unlock()
		return nil, nil
	}
	lt := newLiveTurnWithLang(s.memberLang(memberID))
	s.turns[apr.ThreadID] = lt
	s.turnMu.Unlock()
	s.bumpMemberStateGen(memberID)

	started, err := s.startTurn(lt, th, memberID, model.PromptInput{
		Prompt:         approvalResumePromptCtx(s.langContext(memberID), []model.Approval{apr}),
		InternalResume: true,
	})
	if err != nil {
		log.Printf("approval_resume: thread %s: %v", apr.ThreadID, err)
		return nil, nil
	}
	return &started.thread, started.run
}

func approvalResumePromptCtx(ctx context.Context, aprs []model.Approval) string {
	var lines []string
	for _, apr := range aprs {
		title := strings.TrimSpace(apr.Title)
		if title == "" {
			title = apr.ActionKind
		}
		src := effectiveApprovalSource(apr)
		if apr.Status == model.ApprovalDenied {
			reason := strings.TrimSpace(apr.DecisionReason)
			lines = append(lines, i18n.Tf(ctx,
				"- 승인 카드 `%s` (%s)가 다음 피드백과 함께 거절되었습니다: %s\n  거절된 원 액션을 그대로 다시 실행하거나 `morph_wait_approval`을 호출하지 말고, 피드백을 반영해 후속 대응하세요.",
				"- Approval card `%s` (%s) was declined with feedback: %s\n  Do not retry the declined action as-is or call `morph_wait_approval`; address the feedback instead.",
				apr.ID, title, reason,
			))
			continue
		}
		if src == model.ApprovalSourceGitPush {
			lines = append(lines, i18n.Tf(ctx,
				"- GitHub push 승인 카드 `%s` (%s)가 승인(%s)되었습니다.\n  동일한 커밋과 브랜치로 `git push`를 다시 실행해 푸시를 완료하고 남은 작업을 마무리하세요.",
				"- GitHub push approval card `%s` (%s) was approved (%s).\n  Re-run `git push` with the same commit and branch to complete the push, then finish the remaining work.",
				apr.ID, title, string(apr.Status),
			))
			continue
		}
		lines = append(lines, i18n.Tf(ctx,
			"- 플러그인 승인 카드 `%s` (%s)가 승인(%s)되었습니다.\n  `morph_wait_approval`을 `approval_id: %q`로 호출해 보류된 액션을 실행하고 결과를 확인한 뒤 남은 작업을 마무리하세요. 같은 액션의 원 도구를 새로 호출하지 마세요.",
			"- Plugin approval card `%s` (%s) was approved (%s).\n  Call `morph_wait_approval` with `approval_id: %q` to execute the pending action, verify its result, and finish the remaining work. Do not invoke the original write tool again.",
			apr.ID, title, string(apr.Status), apr.ID,
		))
	}
	header := i18n.T(ctx,
		"[승인 결정 반영 — 작업 재개]\n사용자가 대기 중이던 승인 카드에 응답했습니다. 이미 완료한 작업은 반복하지 말고 아래 결정에 따라 이어서 처리하세요.\n",
		"[Approval decided — resume task]\nThe member answered the pending approval card(s). Do not repeat already-completed work; continue according to the decision(s) below.\n",
	)
	return header + strings.Join(lines, "\n")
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
		ThreadID      string               `json:"threadId"`
		Kind          string               `json:"kind"`
		Label         string               `json:"label"`
		Title         string               `json:"title"`
		Reason        string               `json:"reason"`
		Message       string               `json:"message"`
		Question      string               `json:"question"`
		Placeholder   string               `json:"placeholder"`
		URL           string               `json:"url"`
		FieldID       string               `json:"fieldId"`
		EnvKey        string               `json:"envKey"`
		CLIPreset     string               `json:"cliPreset"`
		SaveToProject bool                 `json:"saveToProject"`
		IsSecret      bool                 `json:"isSecret"`
		Questions     []model.QuestionItem `json:"questions"`
		WaitSeconds   int                  `json:"waitSeconds"`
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
	s.notifyQuestion(q)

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

	if !ok || !s.recordOwnedBy(owner, memberID) {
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
		if !s.recordOwnedBy(q.MemberID, memberID) {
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
	r.Body = http.MaxBytesReader(w, r.Body, 2*model.MaxQuestionTotalBytes)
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
	for i := range body.Attachments {
		body.Attachments[i].StagedPath = ""
	}
	var decoded [][]byte
	if action == "accept" && len(body.Attachments) > 0 {
		atts, blobs, err := model.ValidateAndDecodeQuestionAttachments(body.Attachments)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_attachments", "detail": err.Error()})
			return
		}
		body.Attachments, decoded = atts, blobs
	} else {
		body.Attachments = nil
	}

	if len(decoded) > 0 {
		s.qMu.Lock()
		peek, ok := s.pendingQuestions[id]
		s.qMu.Unlock()
		if !ok || peek.Status != "pending" || !s.recordOwnedBy(peek.MemberID, memberID) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "question_not_found"})
			return
		}
		if err := s.stageQuestionAttachments(peek.ThreadID, id, body.Attachments, decoded); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "attachment_staging_failed"})
			return
		}
	}

	s.qMu.Lock()
	q, ok := s.pendingQuestions[id]
	ch := s.pendingQ[id]
	if !ok || q.Status != "pending" || !s.recordOwnedBy(q.MemberID, memberID) {
		s.qMu.Unlock()
		removeStagedQuestionAttachments(body.Attachments)
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "question_not_found"})
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	redactedAnswers := redactSecretAnswers(q.Questions, body.Answers)
	if action == "accept" {
		q.Status = "answered"
		q.Answers = redactedAnswers
		q.Attachments = model.QuestionAttachmentSummary(body.Attachments)
	} else {
		q.Status = "declined"
	}
	q.AnsweredAt = now
	delete(s.pendingQuestions, id)
	s.qMu.Unlock()
	s.store.NotifyMemberChanged(memberOr(q.MemberID, memberID))

	// If a secret question requested saving an env var to the project, persist it cleanly before answering.
	if action == "accept" && q.ProjectID != "" {
		if synced := body.Answers["__synced__"]; len(synced) == 0 || synced[0] != "true" {
			toSave := map[string]string{}
			for _, item := range q.Questions {
				key := strings.TrimSpace(item.EnvKey)
				if key == "" || !item.SaveToProject {
					continue
				}
				if vals := body.Answers[item.ID]; len(vals) > 0 && strings.TrimSpace(vals[0]) != "" {
					toSave[key] = strings.TrimSpace(vals[0])
				}
			}
			if len(toSave) > 0 {
				_ = s.saveProjectEnvValues(memberOr(q.MemberID, memberID), q.ProjectID, toSave, "manual")
			}
		}
	}

	// Pass real answer values ONLY in-memory to the waiting CLI callback.
	delivered := false
	if ch != nil {
		select {
		case ch <- body:
			delivered = true
		default:
		}
	}
	if !delivered {
		removeStagedQuestionAttachments(body.Attachments)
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

// safeQuestionPathSegment keeps only filesystem-safe characters for staging directory and file names.
func safeQuestionPathSegment(s string) string {
	var b strings.Builder
	for _, r := range s {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	out := strings.Trim(b.String(), ".")
	if out == "" {
		return "unknown"
	}
	return out
}

// stageQuestionAttachments writes decoded attachment bytes under the data root and assigns StagedPath.
func (s *Server) stageQuestionAttachments(threadID, questionID string, atts []model.QuestionAttachment, blobs [][]byte) error {
	if s.opts.DataRoot == "" {
		return errors.New("data root not configured")
	}
	dir := filepath.Join(s.opts.DataRoot, "question-attachments", safeQuestionPathSegment(threadID))
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	safeQID := safeQuestionPathSegment(questionID)
	batchSeq := s.seq.Add(1)
	for i := range atts {
		path := filepath.Join(dir, fmt.Sprintf("q-%s-%d-%d-%s", safeQID, batchSeq, i, atts[i].Name))
		if err := os.WriteFile(path, blobs[i], 0o600); err != nil {
			_ = os.Remove(path)
			removeStagedQuestionAttachments(atts[:i])
			return err
		}
		atts[i].StagedPath = path
	}
	return nil
}

func removeStagedQuestionAttachments(atts []model.QuestionAttachment) {
	for i := range atts {
		if atts[i].StagedPath != "" {
			_ = os.Remove(atts[i].StagedPath)
			atts[i].StagedPath = ""
		}
	}
}
