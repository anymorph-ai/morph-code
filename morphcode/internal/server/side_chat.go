package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"slices"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A side chat lets a member ask about a thread's work while it keeps running, as Codex's side chat and
// Antigravity's side question do. It is a hidden child thread on the parent's model, permission mode, folder
// and branch. Its first request copies the parent's provider session, so it starts from the whole conversation
// natively where the provider can fork one (Codex, Claude Code, agy, Morph Harness), and from the conversation
// as text where it cannot. Nothing of it reaches the parent's messages or provider session. The member closes
// it, deletes it, or continues it as a thread of its own.

const (
	sideChatTitleKO = "사이드 챗"
	sideChatTitleEN = "Side Chat"

	// sideProgressSteps and sideProgressChars bound what a side chat request carries of the parent's running turn.
	sideProgressSteps = 12
	sideProgressChars = 6000
	// sideUpdateChars bounds the parent's conversation since the side chat last looked, which its next request carries.
	sideUpdateChars = 6000
)

const (
	sideChatBoundaryKO = `[사이드 챗]
메인 작업에서 연 사이드 챗입니다. 이전 대화는 메인 작업의 것이고, 메인 작업은 이 대화와 상관없이 따로 계속 진행됩니다. 참고용으로만 쓰세요.
- 여기서는 사용자의 질문에만 답하세요. 메인 작업을 이어서 하거나, 다시 하거나, 마무리하지 마세요.
- 사용자가 명시적으로 요청하지 않는 한 파일 수정, git 상태 변경, 패키지 설치, 오래 도는 프로세스 실행은 하지 마세요. 메인 작업이 지금 같은 폴더에서 작업 중일 수 있습니다.
- 계획을 작성하거나 제출하지 말고, plan 모드를 끝내자고 요청하지도 말고, 채팅으로 바로 답하세요.
- 답은 핵심만 간결하게 하세요.`
	sideChatBoundaryEN = `[Side chat]
This is a side chat opened from the main thread. The conversation before it belongs to the main thread, which keeps going on its own regardless of this chat. Use it only as context.
- Answer the member's questions here. Do not continue, redo, or finish the main thread's task.
- Unless the member explicitly asks, do not edit files, change git state, install packages, or start long-running processes. The main thread may be working in the same folder right now.
- Do not write or submit a plan, and do not ask to leave plan mode; answer in chat directly.
- Keep answers focused and concise.`

	sideChatPlanDeniedKO = "사이드 챗에서는 계획을 제출하지 않습니다. 채팅으로 바로 답하세요."
	sideChatPlanDeniedEN = "Side chats do not submit plans. Answer in chat directly."
)

var errSideChatNoCheckpoint = errors.New("side chats keep no checkpoint")

func isSideChatDefaultTitle(title string) bool {
	return title == sideChatTitleKO || title == sideChatTitleEN
}

// handleCreateSideChat opens a side chat on a thread. The body may pick the model, effort, and access mode;
// the side chat inherits the parent's otherwise, which lets its first request fork the parent's provider session.
func (s *Server) handleCreateSideChat(w http.ResponseWriter, r *http.Request) {
	parent, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if parent.IsHiddenChild() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "side_chat_nested"})
		return
	}
	var body struct {
		Model           string                `json:"model"`
		ReasoningEffort model.ReasoningEffort `json:"reasoningEffort"`
		AccessMode      model.AccessMode      `json:"accessMode"`
	}
	if r.ContentLength != 0 {
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil && !errors.Is(err, io.EOF) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
			return
		}
	}
	accessMode := parent.AccessMode.Normalized()
	if body.AccessMode != "" {
		accessMode = body.AccessMode.Normalized()
	}
	side := model.Thread{
		ProjectID:       parent.ProjectID,
		MemberID:        memberFromReq(r),
		ParentThreadID:  parent.ID,
		Kind:            model.ThreadKindSide,
		Title:           i18n.T(r.Context(), sideChatTitleKO, sideChatTitleEN),
		Model:           parent.Model,
		Provider:        parent.Provider,
		ExecutionTarget: parent.ExecutionTarget,
		AccessMode:      accessMode,
		ReasoningEffort: parent.ReasoningEffort,
		ServiceTier:     parent.ServiceTier,
		Branch:          parent.Branch,
		BaseBranch:      parent.BaseBranch,
		WorktreePath:    parent.WorktreePath,
		TitleStyle:      parent.TitleStyle,
		TitleFormat:     parent.TitleFormat,
	}
	if m := strings.TrimSpace(body.Model); m != "" && m != parent.Model {
		side.Model = m
		side.Provider, _ = s.resolveModelProvider(m, "")
	}
	if body.ReasoningEffort != "" {
		side.ReasoningEffort = body.ReasoningEffort
	}
	created, err := s.store.CreateThread(side)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"thread": created})
}

// handlePromoteSideChat continues a side chat as a thread of its own: a child of the thread it came from, listed with
// the others, keeping its permission mode (or falling back to its parent's) in the same folder. The parent's
// conversation the side chat knew goes in front of its messages, so the thread reads whole, and its provider session
// carries on.
func (s *Server) handlePromoteSideChat(w http.ResponseWriter, r *http.Request) {
	side, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if !side.IsSide() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_a_side_chat"})
		return
	}
	if s.turnFor(side.ID) != nil {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "side_chat_running"})
		return
	}
	accessMode := model.AccessDefaultPermissions
	if side.AccessMode != "" {
		accessMode = side.AccessMode.Normalized()
	}
	var history []model.Message
	parentTitle := ""
	if parent, err := s.store.GetThread(side.ParentThreadID); err == nil {
		if side.AccessMode == "" && parent.AccessMode != "" {
			accessMode = parent.AccessMode.Normalized()
		}
		parentTitle = strings.TrimSpace(parent.Title)
		history = sideKnownParentMessages(s.store.ListMessages(parent.ID), side.SideParentMessageID)
	}
	promoted, msgs, err := s.store.PromoteSideChat(side.ID, history, func(t *model.Thread) {
		t.Kind = ""
		t.SideParentMessageID = ""
		t.AccessMode = accessMode
		if isSideChatDefaultTitle(t.Title) {
			base := parentTitle
			if base == "" {
				base = i18n.T(r.Context(), "새 스레드", "New Thread")
			}
			t.Title = i18n.Tf(r.Context(), "%s (사이드 챗)", "%s (Side Chat)", base)
		}
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.broadcast(model.StreamEvent{Type: "title", ThreadID: promoted.ID, Thread: &promoted, Timestamp: time.Now().UTC().Format(time.RFC3339)})
	writeJSON(w, http.StatusOK, map[string]any{"thread": promoted, "messages": msgs})
}

// sideKnownParentMessages is the parent's conversation up to and including upTo, the part a side chat knows. It is
// empty when upTo is, as for a side chat opened on a thread without messages or not asked anything yet.
func sideKnownParentMessages(parentMsgs []model.Message, upTo string) []model.Message {
	if upTo == "" {
		return nil
	}
	at := slices.IndexFunc(parentMsgs, func(m model.Message) bool { return m.ID == upTo })
	if at < 0 {
		// The parent was rewound past it: the side chat knew more than the parent keeps.
		return parentMsgs
	}
	return parentMsgs[:at+1]
}

// deleteSideChats deletes the side chats of a thread being deleted, stopping any that is answering.
func (s *Server) deleteSideChats(memberID, parentID string) {
	for _, th := range s.listMemberThreads(memberID, "") {
		if !th.IsSide() || th.ParentThreadID != parentID {
			continue
		}
		if lt := s.turnFor(th.ID); lt != nil {
			lt.cancel()
		}
		s.store.DeleteThread(th.ID)
	}
}

// isSideChat reports whether threadID is a side chat.
func (s *Server) isSideChat(threadID string) bool {
	th, err := s.store.GetThread(threadID)
	return err == nil && th.IsSide()
}

// sideChatParentRetired reports whether a side chat's parent no longer holds its folder: the parent is retiringID,
// the thread whose worktree is being cleaned up, or it was archived, settled, or deleted.
func (s *Server) sideChatParentRetired(side model.Thread, retiringID string) bool {
	if side.ParentThreadID == "" || side.ParentThreadID == retiringID {
		return true
	}
	parent, err := s.store.GetThread(side.ParentThreadID)
	return err != nil || parent.ArchivedAt != "" || parent.SettledAt != ""
}

// sideChatContext prepares a side chat request. The first one forks the parent's provider session and records how
// far the side chat knows the parent's conversation; a later one catches up on the parent's messages since. It
// returns the side chat as it now is, the text that goes in front of the request, and the conversation an agent
// session that starts over gets: the parent's part the side chat knows, then the side chat's own messages before
// the notes from notesFrom on, which reach the agent with the request.
func (s *Server) sideChatContext(ctx context.Context, side model.Thread, modelID string, earlier []model.Message, notesFrom int) (model.Thread, string, string, []model.ImageInput) {
	own := compactedHistory(earlier, notesFrom)
	parts := []string{i18n.T(ctx, sideChatBoundaryKO, sideChatBoundaryEN)}
	parent, err := s.store.GetThread(side.ParentThreadID)
	if err != nil {
		return side, strings.Join(parts, "\n\n"), historySummaryCtx(ctx, own), s.collectMessageImages(own, maxHistoryImages)
	}
	parentMsgs := s.store.ListMessages(parent.ID)
	lastParentID := ""
	if n := len(parentMsgs); n > 0 {
		lastParentID = parentMsgs[n-1].ID
	}
	asked := slices.ContainsFunc(earlier, func(m model.Message) bool { return m.Role == "user" })
	var since []model.Message
	if !asked {
		s.forkSideSession(ctx, side, parent, modelID)
	} else if side.SideParentMessageID != "" {
		if at := slices.IndexFunc(parentMsgs, func(m model.Message) bool { return m.ID == side.SideParentMessageID }); at >= 0 {
			since = parentMsgs[at+1:]
		}
	} else {
		since = parentMsgs
	}
	known := side.SideParentMessageID
	if !asked || len(since) > 0 {
		known = lastParentID
	}
	if known != side.SideParentMessageID {
		if updated, err := s.store.MarkThread(side.ID, func(t *model.Thread) { t.SideParentMessageID = known }); err == nil {
			side = updated
		}
	}
	if update := sideParentUpdate(ctx, since); update != "" {
		parts = append(parts, update)
	}
	if progress := s.sideParentProgress(ctx, parent, parentMsgs); progress != "" {
		parts = append(parts, progress)
	}
	knownMsgs := sideKnownParentMessages(parentMsgs, side.SideParentMessageID)
	combined := slices.Concat(compactedHistory(knownMsgs, len(knownMsgs)), own)
	history := historySummaryCtx(ctx, combined)
	return side, strings.Join(parts, "\n\n"), history, s.collectMessageImages(combined, maxHistoryImages)
}

// sideChatRequest is a side chat request as the agent gets it: the side chat's context, then the member's question.
func sideChatRequest(ctx context.Context, sideContext, prompt string) string {
	if strings.TrimSpace(sideContext) == "" {
		return prompt
	}
	return sideContext + "\n\n" + i18n.T(ctx, "[질문]", "[Question]") + "\n" + prompt
}

// forkSideSession copies the parent's provider session for the model the side chat runs, so the side chat continues
// the whole conversation natively. Without a session to copy, or where the provider cannot fork one, the side chat's
// agent session starts over with the conversation as text.
func (s *Server) forkSideSession(ctx context.Context, side, parent model.Thread, modelID string) {
	provider := parent.Provider
	if modelID != parent.Model || provider == "" {
		provider, _ = s.resolveModelProvider(modelID, "")
	}
	key := string(provider)
	source := strings.TrimSpace(parent.ProviderSessions[key])
	if source == "" || side.ProviderSessions[key] != "" {
		return
	}
	req := s.sessionTurnRequest(side, side.MemberID)
	req.ModelID = modelID
	forkCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	session, err := s.orch.ForkThread(forkCtx, provider, req, source)
	switch {
	case err == nil && session != "":
		s.persistProviderSession(side.ID, provider, session, parent.ProviderSessionAccountID)
	case err != nil && !errors.Is(err, harness.ErrForkUnsupported):
		log.Printf("side chat: thread %s: %s fork of %s failed, the side chat replays the conversation: %v", side.ID, provider, parent.ID, err)
	}
}

// sideParentUpdate tells a side chat what the parent said since it last looked.
func sideParentUpdate(ctx context.Context, since []model.Message) string {
	text := historySummaryCtx(ctx, since)
	if strings.TrimSpace(text) == "" {
		return ""
	}
	if runes := []rune(text); len(runes) > sideUpdateChars {
		text = "…" + string(runes[len(runes)-sideUpdateChars:])
	}
	return i18n.T(ctx, "[이후 메인 작업 대화]", "[Main thread since then]") + "\n" + text
}

// sideParentProgress describes the parent's running turn, which no stored message holds yet: how long it has run,
// its request, its latest steps and what it is saying.
func (s *Server) sideParentProgress(ctx context.Context, parent model.Thread, parentMsgs []model.Message) string {
	lt := s.turnFor(parent.ID)
	if lt == nil {
		return ""
	}
	lt.mu.Lock()
	blocks := lt.timeline.Snapshot()
	startedAt := lt.startedAt
	lt.mu.Unlock()

	var b strings.Builder
	b.WriteString(i18n.T(ctx, "[메인 작업 현재 진행 상황]", "[Main thread right now]"))
	b.WriteString("\n")
	elapsed := time.Since(startedAt).Round(time.Second)
	if parent.Status == model.ThreadAwaitingApproval {
		b.WriteString(i18n.Tf(ctx, "상태: 실행 중 (%s째), 사용자 승인 대기", "Status: running for %s, waiting for the member's approval", elapsed))
	} else {
		b.WriteString(i18n.Tf(ctx, "상태: 실행 중 (%s째)", "Status: running for %s", elapsed))
	}
	b.WriteString("\n")
	for i := len(parentMsgs) - 1; i >= 0; i-- {
		if parentMsgs[i].Role == "user" {
			b.WriteString(i18n.T(ctx, "요청: ", "Request: ") + clipRunes(strings.TrimSpace(parentMsgs[i].Content), 600) + "\n")
			break
		}
	}
	var steps []string
	latestText := ""
	for _, blk := range blocks {
		switch blk.Kind {
		case model.BlockText:
			if t := strings.TrimSpace(blk.Content); t != "" {
				latestText = t
			}
		case model.BlockThinking, model.BlockUserInput:
		default:
			if line := sideStepLine(blk); line != "" {
				steps = append(steps, line)
			}
		}
	}
	if len(steps) > sideProgressSteps {
		steps = steps[len(steps)-sideProgressSteps:]
	}
	if len(steps) > 0 {
		b.WriteString(i18n.T(ctx, "최근 단계:", "Latest steps:") + "\n")
		for _, step := range steps {
			b.WriteString("- " + step + "\n")
		}
	}
	if latestText != "" {
		b.WriteString(i18n.T(ctx, "최근 응답: ", "Latest reply: ") + clipRunes(latestText, 1500) + "\n")
	}
	return clipRunes(strings.TrimSpace(b.String()), sideProgressChars)
}

// sideStepLine is one step of a running turn in a line: what it did and how it went.
func sideStepLine(blk model.TurnBlock) string {
	label := ""
	for _, candidate := range []string{blk.Title, blk.Command, blk.FilePath, blk.ToolName} {
		if t := strings.TrimSpace(candidate); t != "" {
			label = t
			break
		}
	}
	if label == "" {
		return ""
	}
	label = clipRunes(strings.Join(strings.Fields(label), " "), 200)
	if status := strings.TrimSpace(blk.Status); status != "" {
		return fmt.Sprintf("%s (%s)", label, status)
	}
	return label
}
