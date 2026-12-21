package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// checkpointTimeout bounds one workspace snapshot or revert, so a very large workspace delays its turn by at
// most this long and the turn then runs without a checkpoint.
const checkpointTimeout = 30 * time.Second

// Limits for the conversation an agent session gets when it starts without it: long messages keep both
// their opening and closing parts (with a larger budget for the latest message so trailing conclusions and
// follow-up proposals stay intact), and the combined history keeps its most recent part. A note names at
// most noteFileLimit files.
const (
	historyMessageChars     = 2000
	historyLastMessageChars = 6000
	historyChars            = 16000
	historyEllipsisKO       = "\n…(중략)…\n"
	historyEllipsisEN       = "\n…(omitted)…\n"
	noteFileLimit           = 20
)

func (s *Server) handleSteerThread(w http.ResponseWriter, r *http.Request) {
	th, in, ok := s.decodePromptInput(w, r)
	if !ok {
		return
	}
	s.steerOrStart(w, r.Context(), th, memberFromReq(r), in)
}

func (s *Server) handleQueueAdd(w http.ResponseWriter, r *http.Request) {
	th, in, ok := s.decodePromptInput(w, r)
	if !ok {
		return
	}
	s.queueOrStart(w, r.Context(), th, memberFromReq(r), in, false)
}

func (s *Server) handleQueueEdit(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Prompt string `json:"prompt"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Prompt) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
		return
	}
	s.changeQueue(w, r, func(queue []model.QueuedPrompt) ([]model.QueuedPrompt, bool) {
		i := queueIndex(queue, r.PathValue("itemId"))
		if i < 0 {
			return queue, false
		}
		edited := slices.Clone(queue)
		edited[i].Prompt = strings.TrimSpace(body.Prompt)
		return edited, true
	})
}

func (s *Server) handleQueueDelete(w http.ResponseWriter, r *http.Request) {
	s.changeQueue(w, r, func(queue []model.QueuedPrompt) ([]model.QueuedPrompt, bool) {
		i := queueIndex(queue, r.PathValue("itemId"))
		if i < 0 {
			return queue, false
		}
		return slices.Concat(queue[:i], queue[i+1:]), true
	})
}

// handleQueueReorder puts the listed requests first, in the order listed, and keeps the rest after them.
func (s *Server) handleQueueReorder(w http.ResponseWriter, r *http.Request) {
	var body struct {
		IDs []string `json:"ids"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_order"})
		return
	}
	s.changeQueue(w, r, func(queue []model.QueuedPrompt) ([]model.QueuedPrompt, bool) {
		ordered := make([]model.QueuedPrompt, 0, len(queue))
		for _, id := range body.IDs {
			if i := queueIndex(queue, id); i >= 0 && queueIndex(ordered, id) < 0 {
				ordered = append(ordered, queue[i])
			}
		}
		for _, item := range queue {
			if queueIndex(ordered, item.ID) < 0 {
				ordered = append(ordered, item)
			}
		}
		return ordered, true
	})
}

// handleQueueSendNow sends a queued request without waiting for the running turn to end: into that turn, or
// as a turn of its own when none runs.
func (s *Server) handleQueueSendNow(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.memberThread(r, r.PathValue("id")); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var item model.QueuedPrompt
	found := false
	s.turnMu.Lock()
	thread, err := s.store.UpdateThread(r.PathValue("id"), func(t *model.Thread) {
		if i := queueIndex(t.Queue, r.PathValue("itemId")); i >= 0 {
			item, found = t.Queue[i], true
			t.Queue = slices.Concat(t.Queue[:i], t.Queue[i+1:])
		}
	})
	s.turnMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "queue_item_not_found"})
		return
	}
	s.broadcastQueue(thread)
	s.steerOrStart(w, r.Context(), thread, memberFromReq(r), item.PromptInput)
}

// handleRewindThread edits a request: the conversation goes back to before it, with the files the turns since
// then changed when restoreFiles is set, and the edited request runs from there in a new agent session.
func (s *Server) handleRewindThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		model.PromptInput
		MessageID    string `json:"messageId"`
		RestoreFiles bool   `json:"restoreFiles"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Empty() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
		return
	}
	lt, ok := s.reserveTurn(id, r.Context())
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	msgs := s.store.ListMessages(id)
	at := slices.IndexFunc(msgs, func(m model.Message) bool { return m.ID == body.MessageID })
	if at < 0 {
		s.releaseTurn(id, lt)
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "message_not_found"})
		return
	}
	if msgs[at].Role != "user" {
		s.releaseTurn(id, lt)
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_a_user_message"})
		return
	}
	var restored, conflicts []string
	if body.RestoreFiles {
		var err error
		restored, conflicts, err = s.revertMessages(msgs[at:])
		if err != nil {
			s.releaseTurn(id, lt)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "revert_failed: " + err.Error(), "restored": restored})
			return
		}
	}
	if _, err := s.store.TruncateMessages(id, body.MessageID); err != nil {
		s.releaseTurn(id, lt)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	// The agent's session still holds the part of the conversation the edit replaces.
	s.resetThreadSessions(id)
	started, err := s.startTurn(lt, th, memberFromReq(r), body.PromptInput)
	if err != nil {
		writeTurnError(w, err)
		return
	}
	if started.run != nil {
		go started.run()
	}
	response := startedResponse(started)
	response["restored"] = restored
	response["conflicts"] = conflicts
	writeJSON(w, http.StatusAccepted, response)
}

// handleRevertTurn puts back the files a turn changed and leaves a note in the conversation, which the agent
// reads with the next request. Reverting that note brings the turn's files back.
func (s *Server) handleRevertTurn(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		MessageID string `json:"messageId"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)
	// No turn may change the files while they are put back.
	lt, ok := s.reserveTurn(id, r.Context())
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	defer s.releaseTurn(id, lt)
	target, err := s.store.GetMessage(id, body.MessageID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "message_not_found"})
		return
	}
	if target.CheckpointID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "no_checkpoint"})
		return
	}
	turn, err := s.checkpoints.LoadTurn(target.CheckpointID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "checkpoint_not_found"})
		return
	}
	before, snapErr := s.snapshotWorkspace(r.Context(), turn.Before.Dir)
	ctx, cancel := context.WithTimeout(i18n.WithLang(context.Background(), i18n.FromContext(r.Context())), checkpointTimeout)
	defer cancel()
	res, err := s.checkpoints.Revert(ctx, turn)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "revert_failed: " + err.Error(), "restored": res.Restored})
		return
	}
	if len(res.Restored) == 0 {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "nothing_to_revert", "conflicts": res.Conflicts})
		return
	}

	content := i18n.Tf(r.Context(),
		"파일 %d개의 변경을 되돌렸습니다.",
		"Reverted changes in %d file(s).",
		len(res.Restored),
	)
	if target.Role == "system" {
		content = i18n.Tf(r.Context(),
			"되돌리기를 취소해 파일 %d개를 다시 적용했습니다.",
			"Undid the revert and reapplied %d file(s).",
			len(res.Restored),
		)
	}
	if len(res.Conflicts) > 0 {
		content += i18n.Tf(r.Context(),
			" 그 뒤에 다시 바뀐 파일 %d개는 그대로 두었습니다.",
			" Left %d file(s) untouched because they were modified afterward.",
			len(res.Conflicts),
		)
	}
	note := model.Message{ThreadID: id, Role: "system", Content: content, RevertOf: target.ID}
	if snapErr != nil {
		log.Printf("checkpoint: thread %s: snapshot before the revert: %v", id, snapErr)
	} else {
		note.CheckpointID, note.FileChanges = s.recordTurnFiles(id, before, turn.Before.Dir)
	}
	note, _ = s.store.AppendMessage(note)
	writeJSON(w, http.StatusOK, map[string]any{
		"message":   note,
		"restored":  res.Restored,
		"conflicts": res.Conflicts,
		"skipped":   res.Skipped,
	})
}

// decodePromptInput reads the member's thread a request names and the request sent to it.
func (s *Server) decodePromptInput(w http.ResponseWriter, r *http.Request) (model.Thread, model.PromptInput, bool) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return model.Thread{}, model.PromptInput{}, false
	}
	var in model.PromptInput
	if err := json.NewDecoder(r.Body).Decode(&in); err != nil || in.Empty() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
		return model.Thread{}, model.PromptInput{}, false
	}
	return th, in, true
}

// steerOrStart sends input into the thread's running turn, or starts a turn with it when none runs. Input
// the running turn no longer takes goes to the front of the queue, so it runs next.
func (s *Server) steerOrStart(w http.ResponseWriter, ctx context.Context, th model.Thread, memberID string, in model.PromptInput) {
	if lt := s.turnFor(th.ID); lt != nil && s.steer(lt, in) {
		response := map[string]any{"steered": true}
		if current, err := s.store.GetThread(th.ID); err == nil {
			response["thread"] = current
		}
		writeJSON(w, http.StatusOK, response)
		return
	}
	s.queueOrStart(w, ctx, th, memberID, in, true)
}

// steer sends input into a running turn: through the agent when it takes input mid-call, otherwise by
// stopping the provider call so the turn continues with the input. It reports false when the turn takes no
// more input.
func (s *Server) steer(lt *liveTurn, in model.PromptInput) bool {
	lt.mu.Lock()
	if lt.closing || lt.finished {
		lt.mu.Unlock()
		return false
	}
	req := lt.req
	_, _, attachments := s.attachmentInputs(lt.ctx, in.Attachments)
	// The work log shows the input where it arrived, before whatever the agent does with it.
	block := model.TurnBlock{
		ID:      fmt.Sprintf("blk-usr-%d", s.seq.Add(1)),
		Kind:    model.BlockUserInput,
		Content: strings.TrimSpace(in.Prompt),
		Status:  "ok",
		Images:  slices.Concat(imageBlocks(in.Images), attachments),
	}
	ev := model.StreamEvent{Type: "user_input", ThreadID: req.ThreadID, Block: &block, Timestamp: time.Now().UTC().Format(time.RFC3339)}
	if lt.timeline.Apply(&ev) {
		s.broadcast(ev)
	}
	lt.mu.Unlock()

	prompt, images := s.expandInput(lt.ctx, in)
	if len(images) == 0 && s.resolvePendingQuestionWithSteer(req.ThreadID, prompt) {
		return true
	}
	if err := s.orch.Steer(lt.ctx, req, prompt, images); err == nil {
		return true
	}
	lt.mu.Lock()
	defer lt.mu.Unlock()
	if lt.closing || lt.finished {
		return false
	}
	lt.pendingInput = append(lt.pendingInput, in)
	if lt.interrupt != nil {
		lt.interrupt()
	}
	return true
}

// queueOrStart puts input in the thread's queue while a turn runs, at the front when it should run next, or
// starts a turn with it when none runs.
func (s *Server) queueOrStart(w http.ResponseWriter, ctx context.Context, th model.Thread, memberID string, in model.PromptInput, front bool) {
	s.turnMu.Lock()
	if s.turns[th.ID] == nil {
		lt := newLiveTurn(ctx)
		s.turns[th.ID] = lt
		s.turnMu.Unlock()
		started, err := s.startTurn(lt, th, memberID, in)
		if err != nil {
			writeTurnError(w, err)
			return
		}
		if started.run != nil {
			go started.run()
		}
		writeJSON(w, http.StatusAccepted, startedResponse(started))
		return
	}
	item := s.newQueuedPrompt(in)
	thread, err := s.store.UpdateThread(th.ID, func(t *model.Thread) {
		if front {
			t.Queue = slices.Concat([]model.QueuedPrompt{item}, t.Queue)
		} else {
			t.Queue = slices.Concat(t.Queue, []model.QueuedPrompt{item})
		}
	})
	s.turnMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	s.broadcastQueue(thread)
	writeJSON(w, http.StatusAccepted, map[string]any{"thread": thread, "queued": true})
}

// changeQueue edits the thread's queue with change, which reports whether it found the request it edits, and
// sends the new queue to the thread's streams. The queue is replaced, never changed in place, since threads
// read earlier share it.
func (s *Server) changeQueue(w http.ResponseWriter, r *http.Request, change func([]model.QueuedPrompt) ([]model.QueuedPrompt, bool)) {
	if _, ok := s.memberThread(r, r.PathValue("id")); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	found := false
	s.turnMu.Lock()
	thread, err := s.store.UpdateThread(r.PathValue("id"), func(t *model.Thread) {
		t.Queue, found = change(t.Queue)
	})
	s.turnMu.Unlock()
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "queue_item_not_found"})
		return
	}
	s.broadcastQueue(thread)
	writeJSON(w, http.StatusOK, map[string]any{"thread": thread})
}

func (s *Server) broadcastQueue(th model.Thread) {
	s.broadcast(model.StreamEvent{Type: "queue", ThreadID: th.ID, Thread: &th, Timestamp: time.Now().UTC().Format(time.RFC3339)})
}

func queueIndex(queue []model.QueuedPrompt, id string) int {
	return slices.IndexFunc(queue, func(item model.QueuedPrompt) bool { return item.ID == id })
}

func (s *Server) newQueuedPrompt(in model.PromptInput) model.QueuedPrompt {
	in.Prompt = strings.TrimSpace(in.Prompt)
	return model.QueuedPrompt{
		ID:          fmt.Sprintf("cq-%d-%d", time.Now().UnixNano(), s.seq.Add(1)),
		PromptInput: in,
		CreatedAt:   time.Now().UTC().Format(time.RFC3339),
	}
}

// startedResponse is the answer for a request stored on its thread: the thread and the request, and the
// reply with its approval when the request waits for one.
func startedResponse(started startedTurn) map[string]any {
	response := map[string]any{"thread": started.thread, "userMessage": started.userMessage}
	if started.approval != nil {
		response["reply"] = started.reply
		response["approval"] = started.approval
	}
	return response
}

// withInput is the turn's next provider call with the input sent while the turn ran. Before the first call
// the input joins the request. After that the call continues the interrupted work with it in the same
// provider session. The request is repeated in case the session never got it, and the history, which now
// holds the request, covers a session that has to start over.
func (s *Server) withInput(ctx context.Context, req harness.TurnRequest, request string, inputs []model.PromptInput, first bool) harness.TurnRequest {
	var texts []string
	var images []model.ImageInput
	for _, in := range inputs {
		text, inImages := s.expandInput(ctx, in)
		if text != "" {
			texts = append(texts, text)
		}
		images = append(images, inImages...)
	}
	added := strings.Join(texts, "\n\n")
	if first {
		req.Prompt += "\n\n" + i18n.T(ctx, "[추가 지시]", "[Additional Instructions]") + "\n" + added
		req.Images = slices.Concat(req.Images, images)
		return req
	}
	req.Prompt = i18n.Tf(ctx,
		"[진행 중이던 요청]\n%s\n\n[작업 중 받은 지시]\n%s\n\n위 지시를 반영해 하던 작업을 이어서 진행하세요. 이미 끝낸 작업은 반복하지 마세요.",
		"[In-progress request]\n%s\n\n[Instructions received during work]\n%s\n\nContinue the ongoing work taking these instructions into account. Do not repeat work already completed.",
		strings.TrimSpace(request), added,
	)
	req.Images = images
	msgs := s.store.ListMessages(req.ThreadID)
	req.HistorySummary = historySummary(ctx, compactedHistory(msgs, len(msgs)))
	return req
}

// handleForkThreadNative branches a thread into a new one. The fork copies the conversation up to upToMessageId
// (all of it when empty). A full fork continues the provider session natively when the provider can fork it
// (Codex `thread/fork`, Claude `--fork-session`); otherwise the fork starts a new session from the copied
// conversation. createWorktree gives the fork a git worktree of its own on branch (fork/<id> by default) made
// from baseBranch or the source thread's branch, so the two threads never share files.
func (s *Server) handleForkThreadNative(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	src, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		MessageID      string `json:"messageId"`
		UpToMessageID  string `json:"upToMessageId"`
		Title          string `json:"title"`
		CreateWorktree bool   `json:"createWorktree"`
		Branch         string `json:"branch"`
		BaseBranch     string `json:"baseBranch"`
	}
	if r.ContentLength != 0 {
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil && !errors.Is(err, io.EOF) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
			return
		}
	}
	srcMsgs := s.store.ListMessages(src.ID)
	upTo := strings.TrimSpace(body.UpToMessageID)
	if upTo == "" {
		upTo = strings.TrimSpace(body.MessageID)
	}
	if upTo != "" {
		at := slices.IndexFunc(srcMsgs, func(m model.Message) bool { return m.ID == upTo })
		if at < 0 {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "message_not_found"})
			return
		}
		if at == len(srcMsgs)-1 {
			// Up to the last message is the whole conversation.
			upTo = ""
		}
	}
	title := strings.TrimSpace(body.Title)
	if title == "" {
		base := strings.TrimSpace(src.Title)
		if base == "" {
			base = i18n.T(r.Context(), "새 작업", "New Thread")
		}
		title = i18n.Tf(r.Context(), "%s (분기)", "%s (Fork)", base)
	}
	memberID := memberFromReq(r)
	forkID := store.NewThreadID()
	branch, baseBranch, worktreePath := src.Branch, src.BaseBranch, src.WorktreePath
	if body.CreateWorktree {
		proj, ok := s.memberProject(r, src.ProjectID)
		if !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return
		}
		if proj.Kind == model.ProjectChats {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worktree_needs_a_folder_project"})
			return
		}
		branch = strings.TrimSpace(body.Branch)
		if branch == "" {
			branch = "fork/" + shortThreadID(forkID)
		}
		baseBranch = strings.TrimSpace(body.BaseBranch)
		if baseBranch == "" {
			baseBranch = src.Branch
		}
		// Checking out a large repository takes longer than one git command's default limit.
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
		wtPath, err := gitops.CreateWorktree(ctx, proj.WorkspacePath, branch, baseBranch)
		cancel()
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		worktreePath = wtPath
	}
	fork := model.Thread{
		ID:              forkID,
		ProjectID:       src.ProjectID,
		MemberID:        memberID,
		Title:           title,
		Model:           src.Model,
		Provider:        src.Provider,
		ExecutionTarget: src.ExecutionTarget,
		AccessMode:      src.AccessMode,
		ReasoningEffort: src.ReasoningEffort,
		Branch:          branch,
		BaseBranch:      baseBranch,
		WorktreePath:    worktreePath,
		TitleStyle:      src.TitleStyle,
		TitleFormat:     src.TitleFormat,
	}
	if upTo == "" && src.Usage != nil {
		usage := *src.Usage
		fork.Usage = &usage
	}
	forked, err := s.store.CreateThread(fork)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	copied := make([]model.Message, 0, len(srcMsgs))
	for _, m := range srcMsgs {
		cp := m
		cp.ID = ""
		cp.ThreadID = forked.ID
		if saved, aErr := s.store.AppendMessage(cp); aErr == nil {
			copied = append(copied, saved)
		}
		if upTo != "" && m.ID == upTo {
			break
		}
	}

	nativeFork := false
	if upTo == "" {
		provider := src.Provider
		if provider == "" {
			provider, _ = router.ResolveModelProvider(src.Model, "")
		}
		if sourceSession := src.ProviderSessions[string(provider)]; sourceSession != "" {
			ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
			newSession, fErr := s.orch.ForkThread(ctx, provider, s.sessionTurnRequest(forked, memberID), sourceSession)
			cancel()
			switch {
			case fErr == nil && newSession != "":
				s.persistProviderSession(forked.ID, provider, newSession, src.ProviderSessionAccountID)
				nativeFork = true
			case fErr != nil && !errors.Is(fErr, harness.ErrForkUnsupported):
				log.Printf("fork: thread %s: native %s fork failed, the fork replays the conversation: %v", src.ID, provider, fErr)
			}
		}
	}
	if current, err := s.store.GetThread(forked.ID); err == nil {
		forked = current
	}
	writeJSON(w, http.StatusCreated, map[string]any{
		"thread":     forked,
		"messages":   copied,
		"nativeFork": nativeFork,
	})
}

// shortThreadID is the tail of a thread id, for a branch name.
func shortThreadID(id string) string {
	clean := strings.TrimPrefix(id, "cth-")
	if len(clean) > 8 {
		clean = clean[len(clean)-8:]
	}
	return clean
}

func (s *Server) snapshotWorkspace(parent context.Context, dir string) (checkpoint.Snapshot, error) {
	if parent == nil {
		parent = context.Background()
	}
	ctx, cancel := context.WithTimeout(parent, checkpointTimeout)
	defer cancel()
	return s.checkpoints.Snapshot(ctx, dir)
}

// recordTurnFiles snapshots the workspace again and saves it with the snapshot taken before a turn or a
// revert. It returns the record's id with the files changed in between, or nothing when no file changed.
func (s *Server) recordTurnFiles(threadID string, before checkpoint.Snapshot, dir string) (string, []model.GitFileChange) {
	return s.recordTurnFilesWithTimeout(threadID, before, dir, checkpointTimeout)
}

func (s *Server) recordTurnFilesWithTimeout(threadID string, before checkpoint.Snapshot, dir string, timeout time.Duration) (string, []model.GitFileChange) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	after, err := s.checkpoints.Snapshot(ctx, dir)
	if err != nil {
		log.Printf("checkpoint: thread %s: snapshot after: %v", threadID, err)
		return "", nil
	}
	record := checkpoint.Turn{ID: checkpoint.NewID(), ThreadID: threadID, Before: before, After: after}
	changes, err := s.checkpoints.Changes(ctx, record)
	if err != nil {
		log.Printf("checkpoint: thread %s: changed files: %v", threadID, err)
		return "", nil
	}
	if len(changes) == 0 {
		return "", nil
	}
	if err := s.checkpoints.SaveTurn(record); err != nil {
		log.Printf("checkpoint: thread %s: save: %v", threadID, err)
		return "", nil
	}
	return record.ID, changes
}

// timelineHasWorkspaceMutation reports whether a turn's timeline recorded any step that could have
// modified workspace files. Pure chat ("ㅎㅇ") and read-only research turns skip the post-turn
// filesystem snapshot completely.
func timelineHasWorkspaceMutation(steps []model.TurnBlock) bool {
	for _, b := range steps {
		switch b.Kind {
		case model.BlockTerminal, model.BlockDiff:
			return true
		case model.BlockToolCall:
			switch b.ToolKind {
			case model.ToolKindRead, model.ToolKindSearch, model.ToolKindWeb:
				continue
			default:
				return true
			}
		}
	}
	return false
}

// revertMessages puts back the files changed by the turns and reverts among msgs, newest first. It returns
// the files it put back and those it left because they changed again since.
func (s *Server) revertMessages(msgs []model.Message) ([]string, []string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), checkpointTimeout)
	defer cancel()
	var restored, conflicts []string
	for _, m := range slices.Backward(msgs) {
		if m.CheckpointID == "" {
			continue
		}
		turn, err := s.checkpoints.LoadTurn(m.CheckpointID)
		if err != nil {
			return restored, conflicts, err
		}
		res, err := s.checkpoints.Revert(ctx, turn)
		restored = append(restored, res.Restored...)
		conflicts = append(conflicts, res.Conflicts...)
		if err != nil {
			return restored, conflicts, err
		}
	}
	slices.Sort(restored)
	slices.Sort(conflicts)
	return slices.Compact(restored), slices.Compact(conflicts), nil
}

// historySummary is a conversation as plain text, for an agent session that starts without it.
func historySummary(ctx context.Context, msgs []model.Message) string {
	type entry struct {
		label string
		text  string
	}
	entries := make([]entry, 0, len(msgs))
	for _, m := range msgs {
		if summary := compactSummaryText(m); summary != "" {
			entries = append(entries, entry{
				label: i18n.T(ctx, "참고: ", "Note: "),
				text:  i18n.T(ctx, compactSummaryPrefix, compactSummaryPrefixEN) + "\n" + summary,
			})
			continue
		}
		if isCompactionMessage(m) {
			// Native compaction markers are UI dividers only and carry no history prose to replay.
			continue
		}
		text := strings.TrimSpace(m.Content)
		if m.Role == "user" {
			if imgNote := imageSummaryNoteCtx(ctx, m.Blocks); imgNote != "" {
				if text != "" {
					text += "\n" + imgNote
				} else {
					text = imgNote
				}
			}
		}
		if text == "" {
			continue
		}
		label := "Morph: "
		switch m.Role {
		case "user":
			label = i18n.T(ctx, "사용자: ", "User: ")
		case "system":
			label = i18n.T(ctx, "참고: ", "Note: ")
		}
		entries = append(entries, entry{label: label, text: text})
	}
	ellipsis := i18n.T(ctx, historyEllipsisKO, historyEllipsisEN)
	lines := make([]string, 0, len(entries))
	for i, e := range entries {
		limit := historyMessageChars
		if i == len(entries)-1 {
			limit = historyLastMessageChars
		}
		lines = append(lines, e.label+truncateHistoryText(e.text, limit, ellipsis))
	}
	history := strings.Join(lines, "\n\n")
	if runes := []rune(history); len(runes) > historyChars {
		history = "…" + string(runes[len(runes)-historyChars:])
	}
	return history
}

// truncateHistoryText keeps both the opening context and the closing conclusion/proposal of a long message.
func truncateHistoryText(text string, limit int, ellipsis string) string {
	runes := []rune(text)
	if len(runes) <= limit {
		return text
	}
	ellipsisLen := len([]rune(ellipsis))
	if limit <= ellipsisLen+1 {
		return string(runes[:limit])
	}
	budget := limit - ellipsisLen
	tailLen := (budget * 3) / 5
	headLen := budget - tailLen
	head := strings.TrimRight(string(runes[:headLen]), " \t\n\r")
	tail := strings.TrimLeft(string(runes[len(runes)-tailLen:]), " \t\n\r")
	return head + ellipsis + tail
}

// imageSummaryNoteCtx summarizes image blocks attached to a user request as a short note
// so text-only history and handoff summaries retain image context (and never drop image-only turns).
func imageSummaryNoteCtx(ctx context.Context, blocks []model.TurnBlock) string {
	var names []string
	for _, b := range blocks {
		isImg := b.Kind == model.BlockImage ||
			(b.Kind == model.BlockArtifact && (b.ArtifactKind == "image" || strings.HasPrefix(strings.ToLower(strings.TrimSpace(b.MimeType)), "image/")))
		if !isImg {
			continue
		}
		name := strings.TrimSpace(b.Title)
		if name == "" && strings.TrimSpace(b.FilePath) != "" {
			name = filepath.Base(strings.TrimSpace(b.FilePath))
		}
		if name == "" {
			name = i18n.T(ctx, "이미지", "image")
		}
		names = append(names, name)
	}
	if len(names) == 0 {
		return ""
	}
	return i18n.Tf(ctx, "[첨부 이미지: %s]", "[Attached image: %s]", strings.Join(names, ", "))
}

// pendingNotes joins the notes left after the conversation's last request or reply, such as a revert, which
// the agent has not read yet, and returns them with the position where they start. Compaction markers are
// excluded: native compaction needs no prompt note, and fallback compaction summaries reach a fresh session
// cleanly through HistorySummary.
func pendingNotes(ctx context.Context, msgs []model.Message) (string, int) {
	start := len(msgs)
	for start > 0 && msgs[start-1].Role == "system" && !isCompactionMessage(msgs[start-1]) {
		start--
	}
	var notes []string
	for _, m := range msgs[start:] {
		note := strings.TrimSpace(m.Content)
		var paths []string
		for _, change := range m.FileChanges {
			paths = append(paths, change.Path)
		}
		if len(paths) > noteFileLimit {
			paths = append(paths[:noteFileLimit], i18n.Tf(ctx, "외 %d개", "and %d more", len(paths)-noteFileLimit))
		}
		if len(paths) > 0 {
			note += " (" + strings.Join(paths, ", ") + ")"
		}
		notes = append(notes, note)
	}
	return strings.Join(notes, "\n"), start
}
