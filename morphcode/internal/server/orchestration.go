package server

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// handleDelegateThread creates a child thread under parent {id}, optionally in an isolated git worktree,
// starts a background turn with the given brief, and notifies (and optionally wakes) the parent when done.
func (s *Server) handleDelegateThread(w http.ResponseWriter, r *http.Request) {
	parentID := r.PathValue("id")
	parent, ok := s.memberThread(r, parentID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	proj, err := s.store.GetProject(parent.ProjectID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Brief      string                `json:"brief"`
		Prompt     string                `json:"prompt"`
		Task       string                `json:"task"`
		Title      string                `json:"title"`
		Worktree   bool                  `json:"worktree"`
		Isolation  string                `json:"isolation"`
		Branch     string                `json:"branch"`
		BaseBranch string                `json:"baseBranch"`
		Model      string                `json:"model"`
		Provider   model.Provider        `json:"provider"`
		Effort     model.ReasoningEffort `json:"effort"`
		AccessMode model.AccessMode      `json:"accessMode"`
		WakeParent bool                  `json:"wakeParent"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	brief := firstNonEmpty(body.Brief, body.Prompt, body.Task)
	if brief == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "brief_required"})
		return
	}
	useWorktree := body.Worktree || strings.EqualFold(strings.TrimSpace(body.Isolation), "worktree")

	memberID := memberFromReq(r)
	modelID := strings.TrimSpace(body.Model)
	if modelID == "" {
		modelID = parent.Model
	}
	provider := body.Provider
	if provider == "" {
		provider, _ = router.ResolveModelProvider(modelID, brief)
	}
	effort := body.Effort
	if effort == "" {
		effort = parent.ReasoningEffort
	}
	accessMode := body.AccessMode
	if accessMode == "" {
		accessMode = parent.AccessMode
	}
	title := strings.TrimSpace(body.Title)
	if title == "" {
		title = titleFromPrompt(brief)
	}
	if title == "" {
		title = i18n.T(r.Context(), "위임 작업", "Delegated Task")
	}

	childID := store.NewThreadID()
	childSpec := model.Thread{
		ID:              childID,
		ProjectID:       proj.ID,
		MemberID:        memberID,
		ParentThreadID:  parent.ID,
		Title:           title,
		Model:           modelID,
		Provider:        provider,
		ExecutionTarget: parent.ExecutionTarget,
		AccessMode:      accessMode,
		ReasoningEffort: effort,
		TitleStyle:      parent.TitleStyle,
		TitleFormat:     parent.TitleFormat,
	}

	if useWorktree && proj.WorkspacePath != "" {
		branch := strings.TrimSpace(body.Branch)
		if branch == "" {
			branch = "morph/delegate-" + childID[max(0, len(childID)-8):]
		}
		if wtPath, wtErr := gitops.CreateWorktree(r.Context(), proj.WorkspacePath, branch, strings.TrimSpace(body.BaseBranch)); wtErr == nil {
			childSpec.WorktreePath = wtPath
			childSpec.Branch = branch
			childSpec.BaseBranch = strings.TrimSpace(body.BaseBranch)
		}
	}

	child, err := s.createThread(r.Context(), proj, childSpec, strings.TrimSpace(body.BaseBranch))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	lt, reserved := s.reserveTurnForMember(child.ID, memberID)
	if !reserved {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	started, err := s.startTurn(lt, child, memberID, model.PromptInput{
		Prompt:          brief,
		Model:           modelID,
		ExecutionTarget: child.ExecutionTarget,
		AccessMode:      accessMode,
		ReasoningEffort: effort,
	})
	if err != nil {
		writeTurnError(w, err)
		return
	}
	if started.run != nil {
		go func() {
			started.run()
			s.notifyParentDelegateDone(parent.ID, child.ID, memberID, body.WakeParent)
		}()
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"thread":         started.thread,
		"childThread":    started.thread,
		"parentThreadId": parent.ID,
		"userMessage":    started.userMessage,
	})
}

func (s *Server) notifyParentDelegateDone(parentID, childID, memberID string, wakeParent bool) {
	ctx := s.langContext(memberID)
	child, err := s.store.GetThread(childID)
	if err != nil {
		return
	}
	parent, err := s.store.GetThread(parentID)
	if err != nil {
		return
	}
	summary := latestThreadSummary(s.store.ListMessages(childID))
	note := formatDelegateHandoffCtx(ctx, child, summary)
	msg, err := s.store.AppendMessage(model.Message{
		ThreadID: parentID,
		Role:     "system",
		Content:  note,
	})
	if err == nil {
		s.broadcast(model.StreamEvent{
			Type:      "delegate_completed",
			ThreadID:  parentID,
			MessageID: msg.ID,
			Message:   &msg,
			Timestamp: time.Now().UTC().Format(time.RFC3339),
		})
	}
	if !wakeParent {
		return
	}
	lt, ok := s.reserveTurnForMember(parentID, memberID)
	if !ok {
		return
	}
	started, err := s.startTurn(lt, parent, memberID, model.PromptInput{
		Prompt: i18n.Tf(ctx,
			"하위 스레드(%s) 작업이 완료되었습니다. 아래 결과를 바탕으로 후속 작업을 진행해 주세요:\n\n%s",
			"Child thread (%s) completed. Continue follow-up work based on the result below:\n\n%s",
			child.Title, note,
		),
	})
	if err == nil && started.run != nil {
		go started.run()
	}
}

// handleListChildThreads lists all child threads delegated from {id} with live status and latest summary.
func (s *Server) handleListChildThreads(w http.ResponseWriter, r *http.Request) {
	parentID := r.PathValue("id")
	if _, ok := s.memberThread(r, parentID); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	memberID := memberFromReq(r)
	type childView struct {
		Thread        model.Thread       `json:"thread"`
		Status        model.ThreadStatus `json:"status"`
		LatestSummary string             `json:"latestSummary,omitempty"`
	}
	children := make([]childView, 0)
	for _, th := range s.store.ListThreads(memberID, "") {
		if th.ParentThreadID != parentID || th.IsHiddenChild() {
			continue
		}
		children = append(children, childView{
			Thread:        th,
			Status:        th.Status,
			LatestSummary: latestThreadSummary(s.store.ListMessages(th.ID)),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"children": children})
}

// handleMergeBackThread summarizes/transfers a child or forked thread's outcome back into targetThreadId.
func (s *Server) handleMergeBackThread(w http.ResponseWriter, r *http.Request) {
	sourceID := r.PathValue("id")
	source, ok := s.memberThread(r, sourceID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		TargetThreadID string `json:"targetThreadId"`
		Summary        string `json:"summary"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	targetID := strings.TrimSpace(body.TargetThreadID)
	if targetID == "" {
		targetID = source.ParentThreadID
	}
	if targetID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "target_thread_id_required"})
		return
	}
	if _, ok := s.memberThread(r, targetID); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "target_thread_not_found"})
		return
	}

	msgs := s.store.ListMessages(sourceID)
	summary := strings.TrimSpace(body.Summary)
	if summary == "" {
		summary = latestThreadSummary(msgs)
	}
	var changedFiles []string
	seenFiles := make(map[string]bool)
	for _, m := range msgs {
		for _, fc := range m.FileChanges {
			if fc.Path != "" && !seenFiles[fc.Path] {
				seenFiles[fc.Path] = true
				changedFiles = append(changedFiles, fc.Path)
			}
		}
	}
	handoff := formatDelegateHandoffCtx(r.Context(), source, summary)
	if len(changedFiles) > 0 {
		handoff += i18n.T(r.Context(), "\n변경 파일: ", "\nChanged files: ") + strings.Join(changedFiles, ", ")
	}
	msg, err := s.store.AppendMessage(model.Message{
		ThreadID: targetID,
		Role:     "system",
		Content:  handoff,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.broadcast(model.StreamEvent{
		Type:      "merge_back",
		ThreadID:  targetID,
		MessageID: msg.ID,
		Message:   &msg,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"message":        msg,
		"sourceThreadId": sourceID,
		"targetThreadId": targetID,
		"changedFiles":   changedFiles,
	})
}

func latestThreadSummary(msgs []model.Message) string {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" {
			text := strings.TrimSpace(msgs[i].Content)
			if text == "" {
				continue
			}
			runes := []rune(text)
			if len(runes) > 600 {
				return string(runes[:600]) + "..."
			}
			return text
		}
	}
	return ""
}

func formatDelegateHandoff(child model.Thread, summary string) string {
	return formatDelegateHandoffCtx(context.Background(), child, summary)
}

func formatDelegateHandoffCtx(ctx context.Context, child model.Thread, summary string) string {
	var b strings.Builder
	b.WriteString(i18n.Tf(ctx, "[하위 작업 핸드오프: %s (%s)]\n", "[Subtask Handoff: %s (%s)]\n", child.Title, child.Status))
	if child.Branch != "" {
		b.WriteString(i18n.Tf(ctx, "브랜치: %s\n", "Branch: %s\n", child.Branch))
	}
	if summary != "" {
		b.WriteString(summary)
	} else {
		b.WriteString(i18n.T(ctx, "(응답 요약 없음)", "(No response summary)"))
	}
	return b.String()
}

// Keep unused context import check clean when extending.
var _ context.Context
