package server

import (
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type pendingSubagentLink struct {
	parentToolCallID string
	role             string
	subagentThreadID string
	modelID          string
	effort           model.ReasoningEffort
}

type liveSubagentSession struct {
	server    *Server
	thread    model.Thread
	startedAt time.Time

	mu       sync.Mutex
	timeline *harness.TurnTimeline
	finished bool
}

func (ls *liveSubagentSession) ThreadID() string {
	return ls.thread.ID
}

func (ls *liveSubagentSession) UpdateMeta(modelID string, effort model.ReasoningEffort) {
	modelID = strings.TrimSpace(modelID)
	if modelID == "" && !effort.Valid() {
		return
	}
	ls.mu.Lock()
	if ls.finished {
		ls.mu.Unlock()
		return
	}
	changed := false
	if modelID != "" && ls.thread.Model != modelID {
		ls.thread.Model = modelID
		changed = true
	}
	if effort.Valid() && ls.thread.ReasoningEffort != effort {
		ls.thread.ReasoningEffort = effort
		changed = true
	}
	nextModel := ls.thread.Model
	nextEffort := ls.thread.ReasoningEffort
	threadID := ls.thread.ID
	ls.mu.Unlock()
	if !changed {
		return
	}
	updated, err := ls.server.store.MarkThread(threadID, func(t *model.Thread) {
		if nextModel != "" {
			t.Model = nextModel
		}
		if nextEffort.Valid() {
			t.ReasoningEffort = nextEffort
		}
	})
	if err != nil {
		return
	}
	ls.server.broadcast(model.StreamEvent{
		Type:      "thread_updated",
		ThreadID:  threadID,
		Thread:    &updated,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
}

func (ls *liveSubagentSession) Emit(ev model.StreamEvent) {
	ev.ThreadID = ls.thread.ID
	if ev.Timestamp == "" {
		ev.Timestamp = time.Now().UTC().Format(time.RFC3339)
	}
	if isInlineDataImageBlock(ev.Block) {
		persisted := ls.server.persistInlineImageBlocks(ls.thread.ProjectID, ls.thread.ID, ls.thread.MemberID, ls.thread.WorktreePath, []model.TurnBlock{*ev.Block})
		if len(persisted) > 0 {
			ev.Block = &persisted[0]
		}
	}
	ls.mu.Lock()
	defer ls.mu.Unlock()
	if ls.finished {
		return
	}
	if ls.timeline.Apply(&ev) {
		ls.server.broadcast(ev)
	}
}

func (ls *liveSubagentSession) Finish(responseText string, runErr error) {
	pausing := ls.server.isShuttingDown()
	ls.mu.Lock()
	if ls.finished {
		ls.mu.Unlock()
		return
	}
	ls.finished = true
	var answer string
	var steps []model.TurnBlock
	if pausing {
		steps = ls.timeline.WorkLog()
	} else if runErr == nil {
		answer, steps = ls.timeline.Finish(responseText)
	} else {
		steps = ls.timeline.WorkLog()
		answer = strings.TrimSpace(responseText)
		if answer == "" {
			answer = runErr.Error()
		}
	}
	ls.mu.Unlock()

	ls.server.subagentMu.Lock()
	if ls.server.subagentTurns[ls.thread.ID] == ls {
		delete(ls.server.subagentTurns, ls.thread.ID)
	}
	ls.server.subagentMu.Unlock()

	if pausing {
		pausedState := &model.PausedTurnState{
			Blocks:    steps,
			StartedAt: ls.startedAt.UTC().Format(time.RFC3339),
		}
		_, _ = ls.server.store.MarkThread(ls.thread.ID, func(t *model.Thread) {
			t.Status = model.ThreadRunning
			t.PausedTurn = pausedState
		})
		ls.server.closeSubscribers(ls.thread.ID)
		return
	}

	now := time.Now().UTC().Format(time.RFC3339)
	reply := model.Message{
		ThreadID:        ls.thread.ID,
		Role:            "assistant",
		Content:         answer,
		Blocks:          steps,
		Model:           ls.thread.Model,
		Provider:        ls.thread.Provider,
		ExecutionTarget: ls.thread.ExecutionTarget,
		ReasoningEffort: ls.thread.ReasoningEffort,
	}
	if saved, err := ls.server.store.AppendMessage(reply); err == nil {
		reply = saved
	}

	nextStatus := model.ThreadIdle
	evType := "done"
	errStr := ""
	if runErr != nil {
		nextStatus = model.ThreadError
		evType = "error"
		errStr = runErr.Error()
	}
	updated, err := ls.server.store.MarkThread(ls.thread.ID, func(t *model.Thread) {
		t.Status = nextStatus
	})
	if err != nil {
		updated = ls.thread
		updated.Status = nextStatus
	}

	ls.server.broadcast(model.StreamEvent{
		Type:      evType,
		ThreadID:  ls.thread.ID,
		MessageID: reply.ID,
		Message:   &reply,
		Thread:    &updated,
		Error:     errStr,
		Timestamp: now,
	})
}

func (s *Server) subagentTurnFor(threadID string) *liveSubagentSession {
	s.subagentMu.RLock()
	defer s.subagentMu.RUnlock()
	if s.subagentTurns == nil {
		return nil
	}
	return s.subagentTurns[threadID]
}

// newSubagentRecorder returns a harness.SubagentRecorder that creates a hidden read-only
// ThreadKindSubagent child thread under parent, stores the subagent's prompt as the first user
// message, streams intermediate steps live, and persists the full reply on completion.
func (s *Server) newSubagentRecorder(parent model.Thread, memberID string) harness.SubagentRecorder {
	return func(spec harness.SubagentThreadSpec) (harness.SubagentSession, error) {
		role := strings.TrimSpace(spec.Role)
		title := strings.TrimSpace(spec.Title)
		if title == "" {
			title = role
		}
		if title == "" {
			title = clipRunes(strings.TrimSpace(spec.Task), 80)
		}
		if title == "" {
			title = "Subagent"
		}
		modelID := strings.TrimSpace(spec.ModelID)
		if modelID == "" {
			modelID = parent.Model
		}
		provider := spec.Provider
		if provider == "" && modelID != "" {
			provider, _ = s.resolveModelProvider(modelID, "")
		}
		if provider == "" {
			provider = parent.Provider
		}
		accessMode := spec.AccessMode
		if accessMode == "" {
			accessMode = parent.AccessMode.Normalized()
		}
		worktreePath := strings.TrimSpace(spec.WorkspacePath)
		if worktreePath == "" {
			worktreePath = parent.WorktreePath
		}
		subThread := model.Thread{
			ProjectID:        parent.ProjectID,
			MemberID:         memberID,
			ParentThreadID:   parent.ID,
			ParentToolCallID: strings.TrimSpace(spec.ParentToolCallID),
			SubagentRole:     role,
			Kind:             model.ThreadKindSubagent,
			Title:            title,
			Model:            modelID,
			Provider:         provider,
			ExecutionTarget:  parent.ExecutionTarget,
			AccessMode:       accessMode,
			ReasoningEffort:  spec.ReasoningEffort,
			Branch:           parent.Branch,
			BaseBranch:       parent.BaseBranch,
			WorktreePath:     worktreePath,
			Status:           model.ThreadRunning,
		}
		created, err := s.store.CreateThread(subThread)
		if err != nil {
			return nil, fmt.Errorf("create subagent thread: %w", err)
		}
		if task := strings.TrimSpace(spec.Task); task != "" {
			_, _ = s.store.AppendMessage(model.Message{
				ThreadID:        created.ID,
				Role:            "user",
				Content:         task,
				Model:           created.Model,
				Provider:        created.Provider,
				ExecutionTarget: created.ExecutionTarget,
				ReasoningEffort: created.ReasoningEffort,
			})
		}
		ls := &liveSubagentSession{
			server:    s,
			thread:    created,
			startedAt: time.Now().UTC(),
			timeline:  harness.NewTurnTimeline(),
		}
		s.subagentMu.Lock()
		if s.subagentTurns == nil {
			s.subagentTurns = make(map[string]*liveSubagentSession)
		}
		s.subagentTurns[created.ID] = ls
		s.subagentMu.Unlock()
		return ls, nil
	}
}

// linkSubagentToParentTurn connects a newly created subagent thread to its tool block on the parent
// turn's timeline so the parent card immediately receives subagentThreadId, subagentModel, and subagentEffort.
func (s *Server) linkSubagentToParentTurn(parentThreadID, parentToolCallID, role, subagentThreadID, modelID string, effort model.ReasoningEffort) {
	if parentThreadID == "" || subagentThreadID == "" {
		return
	}
	lt := s.turnFor(parentThreadID)
	if lt == nil {
		return
	}
	lt.mu.Lock()
	if lt.finished {
		lt.mu.Unlock()
		return
	}
	updated, ok := lt.timeline.LinkSubagent(parentToolCallID, role, subagentThreadID, modelID, effort)
	if !ok {
		lt.pendingSubagentLinks = append(lt.pendingSubagentLinks, pendingSubagentLink{
			parentToolCallID: parentToolCallID,
			role:             role,
			subagentThreadID: subagentThreadID,
			modelID:          modelID,
			effort:           effort,
		})
		lt.mu.Unlock()
		return
	}
	ev := model.StreamEvent{
		Type:      "tool_call",
		ThreadID:  parentThreadID,
		Block:     &updated,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	}
	s.broadcast(ev)
	lt.mu.Unlock()
}

// applyPendingSubagentLink consumes a matching pending link when a parent CLI emits a subagent
// tool_call notification slightly after the worker MCP call already created the subagent thread.
// Caller must hold lt.mu.
func applyPendingSubagentLink(lt *liveTurn, blk *model.TurnBlock) {
	if lt == nil || blk == nil || blk.ToolKind != model.ToolKindAgent || blk.SubagentThreadID != "" || len(lt.pendingSubagentLinks) == 0 {
		return
	}
	matchIdx := -1
	if blk.ToolCallID != "" {
		for i, p := range lt.pendingSubagentLinks {
			if p.parentToolCallID != "" && p.parentToolCallID == blk.ToolCallID {
				matchIdx = i
				break
			}
		}
	}
	if matchIdx < 0 {
		role := strings.TrimSpace(blk.SubagentRole)
		for i, p := range lt.pendingSubagentLinks {
			if p.parentToolCallID != "" {
				continue
			}
			if role != "" && strings.EqualFold(strings.TrimSpace(p.role), role) {
				matchIdx = i
				break
			}
		}
	}
	if matchIdx < 0 {
		for i, p := range lt.pendingSubagentLinks {
			if p.parentToolCallID == "" {
				matchIdx = i
				break
			}
		}
	}
	if matchIdx < 0 {
		return
	}
	link := lt.pendingSubagentLinks[matchIdx]
	lt.pendingSubagentLinks = append(lt.pendingSubagentLinks[:matchIdx], lt.pendingSubagentLinks[matchIdx+1:]...)
	blk.SubagentThreadID = link.subagentThreadID
	if link.modelID != "" && blk.SubagentModel == "" {
		blk.SubagentModel = link.modelID
	}
	if link.effort.Valid() && blk.SubagentEffort == "" {
		blk.SubagentEffort = link.effort
	}
	if link.role != "" && blk.SubagentRole == "" {
		blk.SubagentRole = link.role
	}
}

// deleteSubagentThreads deletes all subagent child threads belonging to parentID when the parent is deleted.
func (s *Server) deleteSubagentThreads(memberID, parentID string) {
	for _, th := range s.listMemberThreads(memberID, "") {
		if !th.IsSubagent() || th.ParentThreadID != parentID {
			continue
		}
		s.subagentMu.Lock()
		delete(s.subagentTurns, th.ID)
		s.subagentMu.Unlock()
		s.store.DeleteThread(th.ID)
	}
}
