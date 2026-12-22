package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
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
	// maxHistoryImages bounds how many earlier user-attached images are carried into a fresh provider session
	// on cross-engine handoff (e.g. Claude/Codex -> agy) so multi-screenshot threads stay within provider limits.
	maxHistoryImages = 8
)

func (s *Server) handleSteerThread(w http.ResponseWriter, r *http.Request) {
	th, in, ok := s.decodePromptInput(w, r)
	if !ok {
		return
	}
	s.steerOrStart(w, th, memberFromReq(r), in)
}

// handleSwitchThreadModel switches the active turn's model, reasoning effort, or access mode mid-turn
// (interrupting the current provider call and handing work off cleanly), or updates the thread's
// saved settings when no turn is running.
func (s *Server) handleSwitchThreadModel(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Model           string                `json:"model"`
		ReasoningEffort model.ReasoningEffort `json:"reasoningEffort"`
		AccessMode      model.AccessMode      `json:"accessMode"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	body.Model = strings.TrimSpace(body.Model)
	if body.Model == "" && !body.ReasoningEffort.Valid() && body.AccessMode == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "model_required"})
		return
	}
	if body.AccessMode != "" {
		body.AccessMode = body.AccessMode.Normalized()
	}

	if lt := s.turnFor(id); lt != nil {
		lt.mu.Lock()
		reqSnap := lt.req
		closing := lt.closing || lt.finished
		lt.mu.Unlock()
		if !closing {
			if body.Model != "" {
				if err := s.validateTargetModelAvailable(r.Context(), reqSnap, body.Model); err != nil {
					writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": err.Error()})
					return
				}
			}
			switched, running, updated := s.queueMidTurnModelSwitch(lt, id, body.Model, body.ReasoningEffort, body.AccessMode, true)
			if running {
				if updated.ID == "" {
					if cur, err := s.store.GetThread(id); err == nil {
						updated = cur
					} else {
						updated = th
					}
				}
				writeJSON(w, http.StatusOK, map[string]any{
					"switched": switched,
					"running":  true,
					"thread":   updated,
				})
				return
			}
		}
	}

	// No active turn (or turn already closing): persist the requested settings for the next turn.
	updated, err := s.store.UpdateThread(id, func(t *model.Thread) {
		if body.Model != "" {
			t.Model = body.Model
		}
		if body.ReasoningEffort.Valid() {
			t.ReasoningEffort = body.ReasoningEffort
		}
		if body.AccessMode != "" {
			t.AccessMode = body.AccessMode
		}
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"switched": false,
		"running":  false,
		"thread":   updated,
	})
}

func (s *Server) handleQueueAdd(w http.ResponseWriter, r *http.Request) {
	th, in, ok := s.decodePromptInput(w, r)
	if !ok {
		return
	}
	s.queueOrStart(w, th, memberFromReq(r), in, false)
}

// handleQueueEdit changes a queued request's text. The passages it quoted and its files stay as they are, so
// its text may be left empty when they remain.
func (s *Server) handleQueueEdit(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Prompt string `json:"prompt"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
		return
	}
	prompt := strings.TrimSpace(body.Prompt)
	if th, ok := s.memberThread(r, r.PathValue("id")); ok {
		if i := queueIndex(th.Queue, r.PathValue("itemId")); i >= 0 {
			edited := th.Queue[i]
			edited.Prompt = prompt
			if edited.Empty() {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
				return
			}
		}
	}
	s.changeQueue(w, r, func(queue []model.QueuedPrompt) ([]model.QueuedPrompt, bool) {
		i := queueIndex(queue, r.PathValue("itemId"))
		if i < 0 {
			return queue, false
		}
		edited := slices.Clone(queue)
		edited[i].Prompt = prompt
		if edited[i].Empty() {
			// Checked above; an empty request is never stored.
			return queue, true
		}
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
	s.steerOrStart(w, thread, memberFromReq(r), item.PromptInput)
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
	lt, ok := s.reserveTurn(id)
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	// Wait for any deferred post-turn checkpoint snapshot from the preceding turn before inspecting
	// message checkpoints for file restoration.
	s.waitPendingPostTurnSnapshot(r.Context(), id)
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
	started, err := s.startMemberTurn(lt, th, memberFromReq(r), body.PromptInput)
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
	lt, ok := s.reserveTurn(id)
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	defer s.releaseTurn(id, lt)
	s.waitPendingPostTurnSnapshot(r.Context(), id)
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

	content := i18n.Tf(r.Context(), "파일 %d개의 변경을 되돌렸습니다.", "Reverted changes in %d file(s).", len(res.Restored))
	if target.Role == "system" {
		content = i18n.Tf(r.Context(), "되돌리기를 취소해 파일 %d개를 다시 적용했습니다.", "Undid revert and reapplied changes in %d file(s).", len(res.Restored))
	}
	if len(res.Conflicts) > 0 {
		content += i18n.Tf(r.Context(), " 그 뒤에 다시 바뀐 파일 %d개는 그대로 두었습니다.", " Left %d file(s) modified afterwards unchanged.", len(res.Conflicts))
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
func (s *Server) steerOrStart(w http.ResponseWriter, th model.Thread, memberID string, in model.PromptInput) {
	if lt := s.turnFor(th.ID); lt != nil {
		steered, switched, err := s.steer(lt, memberID, in)
		if err != nil {
			writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": err.Error()})
			return
		}
		if steered {
			response := map[string]any{"steered": true}
			if switched {
				response["switched"] = true
			}
			if current, err := s.store.GetThread(th.ID); err == nil {
				response["thread"] = current
			}
			writeJSON(w, http.StatusOK, response)
			return
		}
	}
	s.queueOrStart(w, th, memberID, in, true)
}

// steer sends input into a running turn: through the agent when it takes input mid-call, otherwise by
// stopping the provider call so the turn continues with the input. When the request names a different
// model or reasoning effort, steer validates availability first and interrupts the current provider call
// so the same turn hands off cleanly to the new model. It reports steered=false, err=nil when the turn
// takes no more input.
func (s *Server) steer(lt *liveTurn, memberID string, in model.PromptInput) (bool, bool, error) {
	in.Quotes = model.SanitizeQuotes(in.Quotes)
	in.References = s.promptReferences(memberID, in.Prompt, in.References)
	in.InputSource = model.SanitizeInputSource(in.InputSource)
	in.Model = strings.TrimSpace(in.Model)
	if in.AccessMode != "" {
		in.AccessMode = in.AccessMode.Normalized()
	}
	if len(in.Images) > 0 {
		resolved := make([]model.ImageInput, len(in.Images))
		for i, img := range in.Images {
			resolved[i] = s.resolveAttachment(img)
		}
		in.Images = resolved
	}

	lt.mu.Lock()
	if lt.closing || lt.finished {
		lt.mu.Unlock()
		return false, false, nil
	}
	req := lt.req
	effectiveModel, effectiveEffort := effectiveActiveModelAndEffort(lt)
	hasPendingSwitch := lt.pendingSwitch != nil
	lt.mu.Unlock()

	wantsSwitch := isMidTurnModelSwitchRequested(effectiveModel, effectiveEffort, in.Model, in.ReasoningEffort)
	if wantsSwitch {
		if in.Model != "" {
			if err := s.validateTargetModelAvailable(lt.ctx, req, in.Model); err != nil {
				return false, false, err
			}
		}
	}

	switched := false
	if wantsSwitch {
		applied, running, _ := s.queueMidTurnModelSwitch(lt, req.ThreadID, in.Model, in.ReasoningEffort, in.AccessMode, false)
		if !running {
			return false, false, nil
		}
		switched = applied
	}

	lt.mu.Lock()
	if lt.closing || lt.finished {
		lt.mu.Unlock()
		return false, false, nil
	}
	req = lt.req
	// A correction must not leave the initial send command active.
	lt.memberPrompt = ""
	hasPendingSwitch = lt.pendingSwitch != nil
	_, _, attachments := s.attachmentInputs(in.Attachments)
	// The work log shows the input where it arrived, before whatever the agent does with it, with the passages
	// it quoted as quote cards apart from its text.
	block := model.TurnBlock{
		ID:      fmt.Sprintf("blk-usr-%d", s.seq.Add(1)),
		Kind:    model.BlockUserInput,
		Content: strings.TrimSpace(in.Prompt),
		Status:  "ok",
		Images:  slices.Concat(imageBlocks(in.Images), attachments),
		Quotes:  quoteBlocks(in.Quotes),
	}
	ev := model.StreamEvent{Type: "user_input", ThreadID: req.ThreadID, TurnID: lt.id, Block: &block, Timestamp: time.Now().UTC().Format(time.RFC3339)}
	if lt.timeline.Apply(&ev) {
		s.broadcast(ev)
	}
	if switched || hasPendingSwitch {
		lt.pendingInput = append(lt.pendingInput, in)
		if lt.interrupt != nil {
			lt.interrupt()
		}
		lt.mu.Unlock()
		return true, switched, nil
	}
	lt.mu.Unlock()

	prompt, images := s.expandInputForTurnCtx(lt.ctx, req.MemberID, req.WorkspacePath, in)
	if len(images) == 0 && s.resolvePendingQuestionWithSteer(req.ThreadID, prompt) {
		return true, false, nil
	}
	if err := s.orch.Steer(lt.ctx, req, prompt, images); err == nil {
		return true, false, nil
	}
	lt.mu.Lock()
	defer lt.mu.Unlock()
	if lt.closing || lt.finished {
		return false, false, nil
	}
	lt.pendingInput = append(lt.pendingInput, in)
	if lt.interrupt != nil {
		lt.interrupt()
	}
	return true, false, nil
}

func canonicalModelFamily(raw string) string {
	id := strings.ToLower(strings.TrimSpace(raw))
	if id == "" {
		return ""
	}
	if id == "combo/auto" {
		return "auto"
	}
	if !strings.Contains(id, "/") {
		switch {
		case strings.HasPrefix(id, "claude-"):
			id = "claude/" + id
		case strings.HasPrefix(id, "gpt-"):
			id = "codex/" + id
		case strings.HasPrefix(id, "gemini-"):
			id = "agy/" + id
		case strings.HasPrefix(id, "deepseek-"):
			id = "deepseek/" + id
		}
	}
	if strings.HasPrefix(id, "agy/") {
		for _, tier := range []string{"-xhigh", "-high", "-medium", "-low"} {
			if strings.HasSuffix(id, tier) {
				return strings.TrimSuffix(id, tier)
			}
		}
	}
	return id
}

func effectiveActiveModelAndEffort(lt *liveTurn) (string, model.ReasoningEffort) {
	m := strings.TrimSpace(lt.req.ModelID)
	eff := lt.req.ReasoningEffort
	if lt.pendingSwitch != nil {
		if lt.pendingSwitch.Model != "" {
			m = lt.pendingSwitch.Model
		}
		if lt.pendingSwitch.ReasoningEffort.Valid() {
			eff = lt.pendingSwitch.ReasoningEffort
		}
	}
	return m, eff
}

func displayModelForSwitch(req harness.TurnRequest) string {
	if isAutoModel(req.ModelID) && req.AutoDecision != nil && strings.TrimSpace(req.AutoDecision.ModelID) != "" {
		return strings.TrimSpace(req.AutoDecision.ModelID)
	}
	return strings.TrimSpace(req.ModelID)
}

func isMidTurnModelSwitchRequested(currentModel string, currentEffort model.ReasoningEffort, targetModel string, targetEffort model.ReasoningEffort) bool {
	targetModel = strings.TrimSpace(targetModel)
	if targetModel != "" && canonicalModelFamily(targetModel) != canonicalModelFamily(currentModel) {
		return true
	}
	if targetEffort.Valid() && currentEffort.Valid() && targetEffort != currentEffort {
		return true
	}
	return false
}

func (s *Server) validateTargetModelAvailable(ctx context.Context, req harness.TurnRequest, targetModel string) error {
	targetModel = strings.TrimSpace(targetModel)
	if targetModel == "" || s.orch == nil {
		return nil
	}
	if s.providers != nil {
		if _, _, matched := s.providers.MatchModel(targetModel); matched {
			return nil
		}
	}
	return s.orch.CheckModelAvailability(ctx, req, targetModel)
}

// queueMidTurnModelSwitch records a pending model/effort/accessMode switch on lt, updates the thread
// record and live timeline with a model_switch divider, and optionally interrupts the active call.
// Repeated switches before the next provider call starts coalesce onto the same divider block (latest-wins).
func (s *Server) queueMidTurnModelSwitch(
	lt *liveTurn,
	threadID string,
	targetModel string,
	targetEffort model.ReasoningEffort,
	targetAccess model.AccessMode,
	interruptNow bool,
) (switched bool, running bool, updatedThread model.Thread) {
	targetModel = strings.TrimSpace(targetModel)
	if targetAccess != "" {
		targetAccess = targetAccess.Normalized()
	}

	var switchBlock model.TurnBlock
	var nextModel string
	var nextEffort model.ReasoningEffort
	var nextAccess model.AccessMode
	var turnID string

	lt.mu.Lock()
	if lt.closing || lt.finished {
		lt.mu.Unlock()
		return false, false, model.Thread{}
	}
	effModel, effEffort := effectiveActiveModelAndEffort(lt)
	effAccess := lt.req.AccessMode
	if lt.pendingSwitch != nil && lt.pendingSwitch.AccessMode != "" {
		effAccess = lt.pendingSwitch.AccessMode
	}
	changed := isMidTurnModelSwitchRequested(effModel, effEffort, targetModel, targetEffort) ||
		(targetAccess != "" && targetAccess != effAccess)
	if !changed {
		lt.mu.Unlock()
		return false, true, model.Thread{}
	}

	nextModel = effModel
	if targetModel != "" {
		nextModel = targetModel
	}
	nextEffort = effEffort
	if targetEffort.Valid() {
		nextEffort = targetEffort
	}
	nextAccess = effAccess
	if targetAccess != "" {
		nextAccess = targetAccess
	}

	var fromModel string
	var fromEffort model.ReasoningEffort
	var blockID string
	if lt.pendingSwitch != nil {
		fromModel = lt.pendingSwitch.FromModel
		fromEffort = lt.pendingSwitch.FromEffort
		blockID = lt.pendingSwitch.BlockID
	} else {
		fromModel = displayModelForSwitch(lt.req)
		fromEffort = lt.req.ReasoningEffort
		blockID = fmt.Sprintf("blk-msw-%d", s.seq.Add(1))
	}

	lt.pendingSwitch = &midTurnModelSwitch{
		BlockID:         blockID,
		FromModel:       fromModel,
		FromEffort:      fromEffort,
		Model:           nextModel,
		ReasoningEffort: nextEffort,
		AccessMode:      nextAccess,
	}
	switchBlock = model.TurnBlock{
		ID:     blockID,
		Kind:   model.BlockModelSwitch,
		Status: "ok",
		ModelSwitch: &model.ModelSwitchMeta{
			FromModel:  fromModel,
			ToModel:    nextModel,
			FromEffort: fromEffort,
			ToEffort:   nextEffort,
		},
	}
	turnID = lt.id
	now := time.Now().UTC().Format(time.RFC3339)
	timelineEv := model.StreamEvent{
		Type:      "model_switch",
		ThreadID:  threadID,
		TurnID:    turnID,
		Block:     &switchBlock,
		Timestamp: now,
	}
	appliedToTimeline := lt.timeline.Apply(&timelineEv)
	if interruptNow && lt.interrupt != nil {
		lt.interrupt()
	}
	lt.mu.Unlock()

	if updated, err := s.store.UpdateThread(threadID, func(t *model.Thread) {
		if nextModel != "" {
			t.Model = nextModel
			if !isAutoModel(nextModel) {
				t.LastAutoTurnAt = ""
				t.LastAutoConsecutiveError = 0
			}
		}
		if nextEffort.Valid() {
			t.ReasoningEffort = nextEffort
		}
		if nextAccess != "" {
			t.AccessMode = nextAccess
		}
		if t.Status == model.ThreadAwaitingApproval {
			t.Status = model.ThreadRunning
		}
	}); err == nil {
		updatedThread = updated
	}
	if appliedToTimeline {
		if updatedThread.ID != "" {
			timelineEv.Thread = &updatedThread
		}
		s.broadcast(timelineEv)
	}
	return true, true, updatedThread
}

// queueOrStart puts input in the thread's queue while a turn runs, at the front when it should run next, or
// starts a turn with it when none runs.
func (s *Server) queueOrStart(w http.ResponseWriter, th model.Thread, memberID string, in model.PromptInput, front bool) {
	s.turnMu.Lock()
	if s.turns[th.ID] == nil {
		lt := newLiveTurnWithLang(s.memberLang(memberID))
		s.turns[th.ID] = lt
		s.turnMu.Unlock()
		s.bumpMemberStateGen(memberID)
		started, err := s.startMemberTurn(lt, th, memberID, in)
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
	item := s.newQueuedPrompt(memberID, in)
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

func (s *Server) newQueuedPrompt(memberID string, in model.PromptInput) model.QueuedPrompt {
	in.Prompt = strings.TrimSpace(in.Prompt)
	in.Quotes = model.SanitizeQuotes(in.Quotes)
	in.References = s.promptReferences(memberID, in.Prompt, in.References)
	return model.QueuedPrompt{
		ID:          fmt.Sprintf("cq-%d-%d", time.Now().UnixNano(), s.seq.Add(1)),
		PromptInput: in,
		CreatedAt:   time.Now().UTC().Format(time.RFC3339),
	}
}

// startedResponse is the answer for a request stored on its thread: the thread and the request, and the
// reply with its approval when the request waits for one.
func startedResponse(started startedTurn) map[string]any {
	response := map[string]any{"thread": wireThread(started.thread), "userMessage": wireMessage(started.userMessage)}
	if started.approval != nil {
		response["reply"] = wireMessage(started.reply)
		response["approval"] = started.approval
	}
	return response
}

// withInput is the turn's next provider call with the input sent while the turn ran. Before the first call
// the input joins the request. After that the call continues the interrupted work with it in the same
// provider session. The request, with the passages it quoted, is repeated in case the session never got it,
// and the history, which now holds the request, covers a session that has to start over.
func (s *Server) withInput(req harness.TurnRequest, request string, quotes []model.QuoteInput, turnImages []model.ImageInput, inputs []model.PromptInput, first bool) harness.TurnRequest {
	turnCtx := s.langContext(req.MemberID)
	var texts []string
	var images []model.ImageInput
	for _, in := range inputs {
		text, inImages := s.expandInputForTurnCtx(turnCtx, req.MemberID, req.WorkspacePath, in)
		if text != "" {
			texts = append(texts, text)
		}
		images = append(images, inImages...)
	}
	added := strings.Join(texts, "\n\n")
	if first {
		req.Prompt += i18n.T(turnCtx, "\n\n[추가 지시]\n", "\n\n[Additional Instructions]\n") + added
		req.Images = harness.MergeTurnImages(req.Images, images)
		return req
	}
	expandedRequest := s.expandPromptSlashCommand(req.MemberID, req.WorkspacePath, request).ExpandedPrompt
	req.Prompt = i18n.Tf(turnCtx,
		"[진행 중이던 요청]\n%s\n\n[작업 중 받은 지시]\n%s\n\n위 지시를 반영해 하던 작업을 이어서 진행하세요. 이미 끝낸 작업은 반복하지 마세요.",
		"[In-progress request]\n%s\n\n[Instructions received mid-task]\n%s\n\nContinue the task incorporating the instructions above. Do not repeat work already completed.",
		strings.TrimSpace(quotedPromptCtx(turnCtx, quotes, expandedRequest)), added,
	)
	req.Images = harness.MergeTurnImages(turnImages, images)
	msgs := s.store.ListMessages(req.ThreadID)
	histMsgs := compactedHistory(msgs, len(msgs))
	req.HistorySummary = historySummaryCtx(turnCtx, histMsgs)
	req.HistoryImages = harness.MergeTurnImages(s.collectMessageImages(histMsgs, maxHistoryImages), turnImages)
	return req
}

// applyMidTurnModelSwitch reconfigures req for the newly requested model/effort/accessMode and builds a
// continuation prompt. Cross-engine switches inject a structured summary of work already completed by
// the interrupted model (from timelineSnap) and preserve attached images from the current turn and prior
// history; switches within the same Go NativeAdapter session preserve sess.Messages directly without
// replaying redundant summaries or duplicating already-delivered images.
func (s *Server) applyMidTurnModelSwitch(
	th *model.Thread,
	req harness.TurnRequest,
	request string,
	quotes []model.QuoteInput,
	turnImages []model.ImageInput,
	sw *midTurnModelSwitch,
	inputs []model.PromptInput,
	timelineSnap []model.TurnBlock,
	first bool,
) harness.TurnRequest {
	turnCtx := s.langContext(req.MemberID)
	prevModel := sw.FromModel
	if prevModel == "" {
		prevModel = displayModelForSwitch(req)
	}
	prevProvider := req.Provider
	if prevProvider == "" {
		prevProvider, _ = s.resolveModelProvider(prevModel, request)
	}

	newModel := strings.TrimSpace(sw.Model)
	if newModel == "" {
		newModel = req.ModelID
	}
	newEffort := sw.ReasoningEffort
	if !newEffort.Valid() {
		newEffort = req.ReasoningEffort
	}
	newAccess := sw.AccessMode
	if newAccess == "" {
		newAccess = req.AccessMode
	}

	latestThread := *th
	if cur, err := s.store.GetThread(th.ID); err == nil {
		latestThread = cur
		*th = cur
	}
	msgs := s.store.ListMessages(req.ThreadID)

	var texts []string
	var newInputImages []model.ImageInput
	for _, in := range inputs {
		text, inImages := s.expandInputForTurnCtx(turnCtx, req.MemberID, req.WorkspacePath, in)
		if text != "" {
			texts = append(texts, text)
		}
		newInputImages = append(newInputImages, inImages...)
	}
	added := strings.Join(texts, "\n\n")
	timelineImages := s.collectTimelineUserImages(timelineSnap, sw.BlockID)
	allTurnImages := harness.MergeTurnImages(turnImages, timelineImages, newInputImages)

	// Clear stale provider-bound routing state from the previous model before re-resolving.
	req.ModelID = newModel
	req.ReasoningEffort = newEffort
	req.AccessMode = newAccess
	req.Provider = ""
	req.WireModel = ""
	req.CustomProviderID = ""
	req.CustomProtocol = ""
	req.CustomContextWindow = 0
	req.IsOrchestrator = strings.EqualFold(newModel, model.ModelOrchestrator)
	req.AutoDecision = nil
	req.AutoContext = nil
	req.ResumeSessionID = ""
	req.ProviderSessions = maps.Clone(latestThread.ProviderSessions)

	var nextProvider model.Provider
	if isAutoModel(newModel) {
		autoInput := model.PromptInput{Prompt: request, ReasoningEffort: newEffort, AccessMode: newAccess}
		autoCtx := s.buildAutoRouteContext(latestThread, req.MemberID, msgs, autoInput)
		req.AutoContext = autoCtx
		if s.orch != nil {
			if sel, selErr := s.orch.ResolveAutoTurn(turnCtx, harness.TurnRequest{
				MemberID:          req.MemberID,
				ProjectID:         req.ProjectID,
				ThreadID:          req.ThreadID,
				Prompt:            request,
				Images:            allTurnImages,
				ModelID:           newModel,
				AccessMode:        newAccess,
				ReasoningEffort:   newEffort,
				AutoContext:       autoCtx,
				ProviderHarnesses: req.ProviderHarnesses,
			}); selErr == nil {
				dec := sel.Decision
				req.Provider = sel.Provider
				req.WireModel = sel.WireModel
				if sel.Effort.Valid() {
					req.ReasoningEffort = sel.Effort
				}
				req.AutoDecision = &dec
				nextProvider = sel.Provider
			}
		}
		if nextProvider == "" {
			nextProvider, _ = s.resolveModelProvider(newModel, request)
		}
	} else {
		nextProvider, _ = s.resolveModelProvider(newModel, request)
	}

	if first {
		if len(inputs) > 0 {
			req = s.withInput(req, request, quotes, turnImages, inputs, true)
		}
		return req
	}

	sameNative := s.orch != nil && s.orch.UsesSameNativeSession(prevProvider, nextProvider, req)
	crossEngine := !sameNative && prevProvider != nextProvider

	var delta string
	var deltaImages []model.ImageInput
	if crossEngine {
		delta, deltaImages = s.providerSwitchDeltaCtx(turnCtx, msgs, nextProvider, req)
	}

	var b strings.Builder
	if delta != "" {
		b.WriteString(delta)
		b.WriteString("\n\n")
	}
	expandedRequest := s.expandPromptSlashCommand(req.MemberID, req.WorkspacePath, request).ExpandedPrompt
	b.WriteString(i18n.T(turnCtx, "[진행 중이던 요청]\n", "[In-progress request]\n"))
	b.WriteString(strings.TrimSpace(quotedPromptCtx(turnCtx, quotes, expandedRequest)))

	if crossEngine {
		if handoff := buildMidTurnHandoffSummaryCtx(turnCtx, timelineSnap, sw.BlockID); handoff != "" {
			b.WriteString("\n\n")
			b.WriteString(i18n.Tf(
				turnCtx,
				"[이전 모델(%s)이 지금까지 수행한 작업]\n%s",
				"[Work completed so far by previous model (%s)]\n%s",
				prevModel, handoff,
			))
		}
	}
	if added != "" {
		b.WriteString("\n\n")
		b.WriteString(i18n.T(turnCtx, "[작업 중 받은 지시]\n", "[Instructions received mid-task]\n"))
		b.WriteString(added)
	}
	b.WriteString("\n\n")
	if crossEngine {
		b.WriteString(i18n.T(
			turnCtx,
			"작업 중간에 모델이 전환되었습니다. 직전 모델의 도구 실행이 중단됐을 수 있으니 필요하면 현재 파일과 git status 상태를 먼저 확인하고, 이미 완료한 작업은 반복하지 말고 이어서 완료하세요.",
			"The model was switched mid-task. A tool call from the previous model may have been interrupted, so check current files and git status if needed, avoid repeating completed work, and finish the task.",
		))
	} else {
		b.WriteString(i18n.T(
			turnCtx,
			"작업 중간에 모델 또는 추론 강도가 전환되었습니다. 이미 완료한 작업은 반복하지 말고 위 지시를 반영해 이어서 완료하세요.",
			"The model or reasoning effort was switched mid-task. Continue from where you left off without repeating completed work.",
		))
	}

	req.Prompt = b.String()
	histMsgs := compactedHistory(msgs, len(msgs))
	req.HistorySummary = historySummaryCtx(turnCtx, histMsgs)
	req.HistoryImages = harness.MergeTurnImages(s.collectMessageImages(histMsgs, maxHistoryImages), turnImages, timelineImages)
	if sameNative {
		req.Images = newInputImages
	} else {
		req.Images = harness.MergeTurnImages(deltaImages, allTurnImages)
	}
	return req
}

// buildMidTurnHandoffSummaryCtx produces a concise, bounded summary of completed tool calls, edited
// files, intermediate assistant commentary, and steered user inputs from the interrupted turn so a new
// provider engine can pick up cleanly without repeating work.
func buildMidTurnHandoffSummaryCtx(ctx context.Context, blocks []model.TurnBlock, stopAtBlockID string) string {
	const (
		maxToolItems  = 16
		maxTextItems  = 3
		maxItemRunes  = 280
		maxTextRunes  = 500
		maxTotalRunes = 6000
	)
	var (
		toolLines  []string
		editedPath []string
		seenPath   = map[string]bool{}
		notes      []string
		userInputs []string
	)
	for _, blk := range blocks {
		if stopAtBlockID != "" && blk.ID == stopAtBlockID {
			break
		}
		switch blk.Kind {
		case model.BlockToolCall, model.BlockTerminal, model.BlockDiff:
			label := strings.TrimSpace(blk.Title)
			if label == "" {
				label = strings.TrimSpace(blk.Command)
			}
			if label == "" {
				label = strings.TrimSpace(blk.ToolName)
			}
			if label == "" {
				continue
			}
			status := strings.TrimSpace(blk.Status)
			if status == "" || status == "running" {
				status = "interrupted"
			}
			line := fmt.Sprintf("- [%s] %s", status, truncateRunes(label, maxItemRunes))
			if out := strings.TrimSpace(blk.Stdout); out != "" && status != "interrupted" {
				line += " → " + truncateRunes(strings.Join(strings.Fields(out), " "), 140)
			}
			toolLines = append(toolLines, line)
			if blk.ToolKind == model.ToolKindEdit || blk.Kind == model.BlockDiff {
				p := strings.TrimSpace(blk.FilePath)
				if p == "" {
					p = strings.TrimSpace(blk.Title)
				}
				if p != "" && !seenPath[p] {
					seenPath[p] = true
					editedPath = append(editedPath, p)
				}
			}
		case model.BlockText:
			if txt := strings.TrimSpace(blk.Content); txt != "" {
				notes = append(notes, truncateRunes(txt, maxTextRunes))
			}
		case model.BlockUserInput:
			txt := strings.TrimSpace(blk.Content)
			if imgNote := imageSummaryNoteCtx(ctx, blk.Images); imgNote != "" {
				if txt != "" {
					txt += " " + imgNote
				} else {
					txt = imgNote
				}
			}
			if txt != "" {
				userInputs = append(userInputs, truncateRunes(txt, 320))
			}
		}
	}

	var sections []string
	if len(editedPath) > 0 {
		sections = append(sections, i18n.T(ctx, "수정한 파일: ", "Modified files: ")+strings.Join(editedPath, ", "))
	}
	if len(toolLines) > 0 {
		if len(toolLines) > maxToolItems {
			toolLines = toolLines[len(toolLines)-maxToolItems:]
		}
		sections = append(sections, i18n.T(ctx, "수행한 도구 단계:\n", "Tool steps executed:\n")+strings.Join(toolLines, "\n"))
	}
	if len(notes) > 0 {
		if len(notes) > maxTextItems {
			notes = notes[len(notes)-maxTextItems:]
		}
		sections = append(sections, i18n.T(ctx, "중간 메모:\n", "Intermediate notes:\n")+strings.Join(notes, "\n\n"))
	}
	if len(userInputs) > 0 {
		sections = append(sections, i18n.T(ctx, "이전 추가 지시:\n- ", "Earlier mid-turn instructions:\n- ")+strings.Join(userInputs, "\n- "))
	}
	combined := strings.TrimSpace(strings.Join(sections, "\n\n"))
	return truncateRunes(combined, maxTotalRunes)
}

func truncateRunes(s string, limit int) string {
	runes := []rune(s)
	if len(runes) <= limit || limit <= 0 {
		return s
	}
	return string(runes[:limit]) + "…"
}

// handleForkThreadNative branches a thread into a new one. The fork copies the conversation up to upToMessageId
// (all of it when empty). A full fork continues the provider session natively when the provider can fork it
// (Codex `thread/fork`, Claude `--fork-session`); otherwise the fork starts a new session from the copied
// conversation. createWorktree gives the fork a git worktree of its own on branch (fork/<id> by default) made
// from baseBranch or the source thread's branch, so the two threads never share files.
//
// A thread forks while a turn runs on it too, without disturbing the turn: the fork takes the finished
// conversation before the running turn's request and starts a session of its own, since the provider session is
// mid-turn, as it is during a compaction. excludedRunningTurn tells a fork that reaches up to a running turn so.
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
	s.waitPendingPostTurnSnapshot(r.Context(), src.ID)
	srcMsgs := s.store.ListMessages(src.ID)
	runningAt, busy, running := s.runningTurnStart(src, srcMsgs)
	finished := srcMsgs[:runningAt]
	upTo := strings.TrimSpace(body.UpToMessageID)
	if upTo == "" {
		upTo = strings.TrimSpace(body.MessageID)
	}
	if upTo != "" {
		at := slices.IndexFunc(finished, func(m model.Message) bool { return m.ID == upTo })
		if at < 0 {
			if slices.ContainsFunc(srcMsgs[runningAt:], func(m model.Message) bool { return m.ID == upTo }) {
				writeJSON(w, http.StatusConflict, map[string]any{"error": "message_in_running_turn"})
				return
			}
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "message_not_found"})
			return
		}
		if at == len(finished)-1 {
			// Up to the last finished message is the whole conversation.
			upTo = ""
		}
	}
	if busy && len(finished) == 0 {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "nothing_finished_to_fork"})
		return
	}
	title := strings.TrimSpace(body.Title)
	explicitTitle := title != ""
	if title == "" {
		base := strings.TrimSpace(src.Title)
		if base == "" {
			base = i18n.T(r.Context(), "새 스레드", "New Thread")
		}
		title = base + i18n.T(r.Context(), " (분기)", " (Fork)")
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
		ID:                 forkID,
		ProjectID:          src.ProjectID,
		MemberID:           memberID,
		Title:              title,
		Model:              src.Model,
		Provider:           src.Provider,
		ExecutionTarget:    src.ExecutionTarget,
		AccessMode:         src.AccessMode,
		ReasoningEffort:    src.ReasoningEffort,
		Branch:             branch,
		BaseBranch:         baseBranch,
		WorktreePath:       worktreePath,
		TitleStyle:         src.TitleStyle,
		TitleFormat:        src.TitleFormat,
		PendingTitleRefine: !explicitTitle && src.TitleStyle != model.TitleStyleRequest,
	}
	if upTo == "" && !busy && src.Usage != nil {
		usage := *src.Usage
		fork.Usage = &usage
	}
	forked, err := s.store.CreateThread(fork)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	copied := make([]model.Message, 0, len(finished))
	forkedIDs := make(map[string]string, len(finished))
	for _, m := range finished {
		cp := m
		cp.ID = ""
		cp.ThreadID = forked.ID
		cp.Blocks = forkedQuoteBlocks(m.Blocks, forkedIDs)
		if saved, aErr := s.store.AppendMessage(cp); aErr == nil {
			copied = append(copied, saved)
			forkedIDs[m.ID] = saved.ID
		}
		if upTo != "" && m.ID == upTo {
			break
		}
	}

	nativeFork := false
	if upTo == "" && !busy {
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
	respThread := forked
	respThread.PendingTitleRefine = false
	writeJSON(w, http.StatusCreated, map[string]any{
		"thread":              respThread,
		"messages":            copied,
		"nativeFork":          nativeFork,
		"excludedRunningTurn": running && upTo == "",
	})
}

// runningTurnStart reports where in msgs the unfinished part of the work on th starts, whether anything holds the
// thread (busy), and whether that is a turn, rather than a compaction or a revert. A turn's unfinished part starts
// at the stored request it answers, or past the end when it has stored none, as a turn continuing after an
// approval. A turn the daemon's restart paused counts as running on the last request until it resumes.
func (s *Server) runningTurnStart(th model.Thread, msgs []model.Message) (at int, busy, turn bool) {
	requestID := ""
	if lt := s.turnFor(th.ID); lt != nil {
		lt.mu.Lock()
		requestID = lt.requestMessageID
		turn = requestID != "" || lt.req.ThreadID != ""
		lt.mu.Unlock()
	} else if th.Status == model.ThreadRunning && th.PausedTurn != nil {
		requestID = lastUserMessageID(msgs)
		turn = true
	} else {
		return len(msgs), false, false
	}
	if requestID != "" {
		if i := slices.IndexFunc(msgs, func(m model.Message) bool { return m.ID == requestID }); i >= 0 {
			return i, true, turn
		}
	}
	return len(msgs), true, turn
}

// lastUserMessageID is the latest request in msgs, empty when there is none.
func lastUserMessageID(msgs []model.Message) string {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			return msgs[i].ID
		}
	}
	return ""
}

// forkedQuoteBlocks points the quote cards in blocks, and those of input sent into a turn, at the fork's copies
// of the messages they quoted, as forkedIDs maps them. The blocks are copied before they change, since the source
// thread's messages share them.
func forkedQuoteBlocks(blocks []model.TurnBlock, forkedIDs map[string]string) []model.TurnBlock {
	if !slices.ContainsFunc(blocks, func(b model.TurnBlock) bool { return b.Kind == model.BlockQuote || len(b.Quotes) > 0 }) {
		return blocks
	}
	out := slices.Clone(blocks)
	for i := range out {
		if id, ok := forkedIDs[out[i].SourceMessageID]; ok && out[i].Kind == model.BlockQuote {
			out[i].SourceMessageID = id
		}
		if len(out[i].Quotes) > 0 {
			out[i].Quotes = forkedQuoteBlocks(out[i].Quotes, forkedIDs)
		}
	}
	return out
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

// recordTurnFilesHook allows unit tests to observe or delay post-turn snapshot recording.
var recordTurnFilesHook func(s *Server, threadID string, before checkpoint.Snapshot, dir string, timeout time.Duration) (string, []model.GitFileChange)

func (s *Server) recordTurnFilesWithTimeout(threadID string, before checkpoint.Snapshot, dir string, timeout time.Duration) (string, []model.GitFileChange) {
	if recordTurnFilesHook != nil {
		return recordTurnFilesHook(s, threadID, before, dir, timeout)
	}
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
func historySummary(msgs []model.Message) string {
	return historySummaryCtx(context.Background(), msgs)
}

func historySummaryCtx(ctx context.Context, msgs []model.Message) string {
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
			text = withUserContextSummaryCtx(ctx, m.Blocks, text)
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

// Limits for the passages a request quoted when the conversation is replayed as text: each keeps its opening
// on one line, and a request shows at most summaryQuoteLimit of them.
const (
	summaryQuoteChars = 200
	summaryQuoteLimit = 3
)

// quoteSummaryLinesCtx are the passages quoted in blocks as "> passage" lines, for a conversation replayed as
// text such as the history a new agent session reads. The passages came from earlier in the conversation, so a
// short opening is enough to tell what the request points at.
func quoteSummaryLinesCtx(ctx context.Context, blocks []model.TurnBlock) []string {
	var lines []string
	more := 0
	for _, b := range blocks {
		if b.Kind != model.BlockQuote {
			continue
		}
		text := strings.Join(strings.Fields(b.Content), " ")
		if text == "" {
			continue
		}
		if len(lines) == summaryQuoteLimit {
			more++
			continue
		}
		if runes := []rune(text); len(runes) > summaryQuoteChars {
			text = string(runes[:summaryQuoteChars]) + "…"
		}
		lines = append(lines, "> "+text)
	}
	if more > 0 {
		lines = append(lines, i18n.Tf(ctx, "> (인용 %d개 더)", "> (%d more quoted)", more))
	}
	return lines
}

// withQuoteSummaryCtx puts the passages a request quoted, as quoteSummaryLinesCtx lines, in front of its text.
func withQuoteSummaryCtx(ctx context.Context, blocks []model.TurnBlock, text string) string {
	lines := quoteSummaryLinesCtx(ctx, blocks)
	if len(lines) == 0 {
		return text
	}
	if text != "" {
		lines = append(lines, text)
	}
	return strings.Join(lines, "\n")
}

// imageSummaryNoteCtx summarizes image blocks attached to a user request or steered input as a short note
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

// withUserContextSummaryCtx puts quoted passages and any attached-image summary note with the request text.
func withUserContextSummaryCtx(ctx context.Context, blocks []model.TurnBlock, text string) string {
	out := withQuoteSummaryCtx(ctx, blocks, text)
	if imgNote := imageSummaryNoteCtx(ctx, blocks); imgNote != "" {
		if out != "" {
			return out + "\n" + imgNote
		}
		return imgNote
	}
	return out
}

func (s *Server) collectBlockImages(blocks []model.TurnBlock) []model.ImageInput {
	var out []model.ImageInput
	for _, blk := range blocks {
		if blk.Kind != model.BlockArtifact && blk.Kind != model.BlockImage {
			continue
		}
		raw := model.ImageInput{
			ID:       blk.ArtifactID,
			Path:     blk.FilePath,
			Name:     blk.Title,
			MimeType: blk.MimeType,
			URL:      blk.ImageURL,
		}
		resolved := s.resolveAttachment(raw)
		if blk.Kind != model.BlockImage && blk.ArtifactKind != "image" && !isImageAttachment(resolved) {
			continue
		}
		if strings.TrimSpace(resolved.DataBase64) == "" &&
			strings.TrimSpace(resolved.Path) == "" &&
			strings.TrimSpace(resolved.URL) == "" {
			continue
		}
		out = append(out, resolved)
	}
	return out
}

// collectMessageImages extracts user-attached images (and mid-turn steered user input images stored on
// assistant replies) from msgs in chronological order, deduplicated and capped to the most recent limit.
func (s *Server) collectMessageImages(msgs []model.Message, limit int) []model.ImageInput {
	var all []model.ImageInput
	for _, m := range msgs {
		switch m.Role {
		case "user":
			all = append(all, s.collectBlockImages(m.Blocks)...)
		case "assistant":
			for _, blk := range m.Blocks {
				if blk.Kind == model.BlockUserInput && len(blk.Images) > 0 {
					all = append(all, s.collectBlockImages(blk.Images)...)
				}
			}
		}
	}
	merged := harness.MergeTurnImages(all)
	if limit > 0 && len(merged) > limit {
		merged = merged[len(merged)-limit:]
	}
	return merged
}

// collectTimelineUserImages extracts images attached to steered user inputs recorded in the running turn's
// timeline before stopAtBlockID (if non-empty).
func (s *Server) collectTimelineUserImages(blocks []model.TurnBlock, stopAtBlockID string) []model.ImageInput {
	var all []model.ImageInput
	for _, blk := range blocks {
		if stopAtBlockID != "" && blk.ID == stopAtBlockID {
			break
		}
		if blk.Kind == model.BlockUserInput && len(blk.Images) > 0 {
			all = append(all, s.collectBlockImages(blk.Images)...)
		}
	}
	return harness.MergeTurnImages(all)
}

func (s *Server) collectPromptInputImages(ctx context.Context, inputs []model.PromptInput) []model.ImageInput {
	var out []model.ImageInput
	for _, in := range inputs {
		_, imgs := s.expandInputCtx(ctx, in)
		out = append(out, imgs...)
	}
	return harness.MergeTurnImages(out)
}

// pendingNotes joins the notes left after the conversation's last request or reply, such as a revert, which
// the agent has not read yet, and returns them with the position where they start. Compaction markers are
// excluded: native compaction needs no prompt note, and fallback compaction summaries reach a fresh session
// cleanly through HistorySummary.
func pendingNotes(msgs []model.Message) (string, int) {
	return pendingNotesCtx(context.Background(), msgs)
}

func pendingNotesCtx(ctx context.Context, msgs []model.Message) (string, int) {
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
