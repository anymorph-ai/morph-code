package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func newSubagentTestServer(t *testing.T) *Server {
	t.Helper()
	st, err := store.NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatalf("new store: %v", err)
	}
	pool := router.NewProviderStore()
	return New(st, pool, Options{})
}

func TestSubagentThreadLifecycleStreamingHidingAndCleanup(t *testing.T) {
	srv := newSubagentTestServer(t)
	proj, err := srv.store.CreateProject(model.Project{
		MemberID:      "m1",
		Name:          "demo",
		WorkspacePath: t.TempDir(),
	})
	if err != nil {
		t.Fatalf("create project: %v", err)
	}
	parent, err := srv.store.CreateThread(model.Thread{
		ProjectID: proj.ID,
		MemberID:  "m1",
		Title:     "Parent thread",
		Model:     "claude/claude-sonnet-5-5",
		Provider:  model.ProviderClaude,
	})
	if err != nil {
		t.Fatalf("create parent thread: %v", err)
	}

	recorder := srv.newSubagentRecorder(parent, "m1")
	sess, err := recorder(harness.SubagentThreadSpec{
		ParentThreadID:   parent.ID,
		ParentToolCallID: "call-1",
		Role:             "UI Profiler",
		Title:            "Profile Space rendering",
		Task:             "Inspect Space view rendering and find bottlenecks.",
		ModelID:          "agy/gemini-4-neon-high",
		Provider:         model.ProviderAgy,
		ReasoningEffort:  model.EffortHigh,
		AccessMode:       model.AccessPlan,
	})
	if err != nil {
		t.Fatalf("create subagent session: %v", err)
	}
	subID := sess.ThreadID()

	// Stored thread has kind=subagent, status=running, and initial user task message.
	subTh, err := srv.store.GetThread(subID)
	if err != nil {
		t.Fatalf("get subagent thread: %v", err)
	}
	if !subTh.IsSubagent() || !subTh.IsHiddenChild() {
		t.Fatalf("expected subagent hidden child, got kind=%q", subTh.Kind)
	}
	if subTh.Status != model.ThreadRunning {
		t.Fatalf("expected running status, got %q", subTh.Status)
	}
	if subTh.ParentThreadID != parent.ID || subTh.ParentToolCallID != "call-1" || subTh.SubagentRole != "UI Profiler" {
		t.Fatalf("unexpected subagent linkage: %+v", subTh)
	}
	msgs := srv.store.ListMessages(subID)
	if len(msgs) != 1 || msgs[0].Role != "user" || msgs[0].Content != "Inspect Space view rendering and find bottlenecks." {
		t.Fatalf("unexpected initial messages: %+v", msgs)
	}

	// Hidden from /v1/code/threads (even with includeSide=true) and /v1/code/state.
	for _, path := range []string{"/v1/code/threads?includeSide=true", "/v1/code/state?includeSide=true"} {
		req := httptest.NewRequest(http.MethodGet, path, nil)
		req.Header.Set("X-Morph-Member", "m1")
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("%s: status %d: %s", path, rec.Code, rec.Body.String())
		}
		var body struct {
			Threads []model.Thread `json:"threads"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatalf("%s: decode: %v", path, err)
		}
		for _, th := range body.Threads {
			if th.ID == subID {
				t.Fatalf("%s leaked subagent thread %s", path, subID)
			}
		}
	}

	// Readable via /v1/code/threads/{id}/messages.
	getReq := httptest.NewRequest(http.MethodGet, "/v1/code/threads/"+subID+"/messages", nil)
	getReq.Header.Set("X-Morph-Member", "m1")
	getRec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(getRec, getReq)
	if getRec.Code != http.StatusOK {
		t.Fatalf("GET messages failed: %d %s", getRec.Code, getRec.Body.String())
	}

	// Rejects user messages (read-only).
	postReq := httptest.NewRequest(http.MethodPost, "/v1/code/threads/"+subID+"/messages", bytes.NewBufferString(`{"prompt":"hello"}`))
	postReq.Header.Set("X-Morph-Member", "m1")
	postRec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(postRec, postReq)
	if postRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for read-only subagent prompt, got %d: %s", postRec.Code, postRec.Body.String())
	}

	// Stream tool step and text delta, then verify mid-run SSE snapshot captures them.
	sess.Emit(model.StreamEvent{
		Type: "tool_call",
		Block: &model.TurnBlock{
			ID:       "blk-read-1",
			Kind:     model.BlockToolCall,
			Title:    "Read SpaceView.swift",
			ToolKind: model.ToolKindRead,
			Status:   "ok",
		},
	})
	sess.Emit(model.StreamEvent{Type: "delta", Delta: "Found primary bottleneck in Observation."})

	sub, snap := srv.subscribeStream(subID)
	defer srv.unsubscribeStream(subID, sub)
	if snap == nil || snap.Type != "snapshot" || snap.Message == nil {
		t.Fatalf("expected live snapshot for running subagent, got %+v", snap)
	}
	if len(snap.Message.Blocks) != 2 {
		t.Fatalf("expected 2 live blocks in snapshot, got %d: %+v", len(snap.Message.Blocks), snap.Message.Blocks)
	}

	// UpdateMeta persists resolved model/effort and broadcasts thread_updated.
	if updater, ok := sess.(interface {
		UpdateMeta(modelID string, effort model.ReasoningEffort)
	}); ok {
		updater.UpdateMeta("agy/gemini-4-neon-xhigh", model.EffortXHigh)
		select {
		case ev := <-sub.ch:
			if ev.Type != "thread_updated" || ev.Thread == nil || ev.Thread.Model != "agy/gemini-4-neon-xhigh" || ev.Thread.ReasoningEffort != model.EffortXHigh {
				t.Fatalf("unexpected thread_updated event: %+v", ev)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("timed out waiting for subagent thread_updated event")
		}
	}

	// Finish persists full assistant reply, clears running status, and broadcasts done.
	sess.Finish("Found primary bottleneck in Observation.", nil)
	select {
	case ev := <-sub.ch:
		if ev.Type != "done" || ev.Message == nil || ev.Message.Content != "Found primary bottleneck in Observation." {
			t.Fatalf("unexpected done event: %+v", ev)
		}
		if len(ev.Message.Blocks) != 1 || ev.Message.Blocks[0].Title != "Read SpaceView.swift" {
			t.Fatalf("expected work-log tool block in final message, got %+v", ev.Message.Blocks)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for subagent done event")
	}

	doneTh, err := srv.store.GetThread(subID)
	if err != nil {
		t.Fatalf("get finished subagent thread: %v", err)
	}
	if doneTh.Status != model.ThreadIdle {
		t.Fatalf("expected idle status after Finish, got %q", doneTh.Status)
	}
	allMsgs := srv.store.ListMessages(subID)
	if len(allMsgs) != 2 || allMsgs[1].Role != "assistant" || allMsgs[1].Content != "Found primary bottleneck in Observation." {
		t.Fatalf("unexpected persisted messages after Finish: %+v", allMsgs)
	}

	// Deleting parent thread deletes child subagent threads.
	delReq := httptest.NewRequest(http.MethodDelete, "/v1/code/threads/"+parent.ID, nil)
	delReq.Header.Set("X-Morph-Member", "m1")
	delRec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(delRec, delReq)
	if delRec.Code != http.StatusOK {
		t.Fatalf("delete parent failed: %d %s", delRec.Code, delRec.Body.String())
	}
	if _, err := srv.store.GetThread(subID); err == nil {
		t.Fatalf("expected subagent thread %s to be deleted with parent", subID)
	}
}

func TestLinkSubagentToParentTurnImmediateAndPending(t *testing.T) {
	srv := newSubagentTestServer(t)
	proj, _ := srv.store.CreateProject(model.Project{
		MemberID:      "m1",
		Name:          "demo",
		WorkspacePath: t.TempDir(),
	})
	parent, _ := srv.store.CreateThread(model.Thread{
		ProjectID: proj.ID,
		MemberID:  "m1",
		Title:     "Parent",
		Model:     "claude/claude-sonnet-5-5",
	})

	lt, ok := srv.reserveTurnForMember(parent.ID, "m1")
	if !ok {
		t.Fatal("failed to reserve parent turn")
	}
	defer srv.releaseTurn(parent.ID, lt)

	// Case 1: Existing running agent block linked immediately.
	srv.publishTurn(lt, model.StreamEvent{
		Type:     "tool_call",
		ThreadID: parent.ID,
		Block: &model.TurnBlock{
			ID:           "blk-w1",
			Kind:         model.BlockToolCall,
			ToolCallID:   "tc-1",
			ToolName:     "run_worker",
			ToolKind:     model.ToolKindAgent,
			SubagentRole: "Storage Auditor",
			Title:        "Storage Auditor",
			Status:       "running",
		},
	})
	srv.linkSubagentToParentTurn(parent.ID, "", "Storage Auditor", "sub-thread-1", "agy/gemini-4-neon-high", model.EffortXHigh)
	snap := lt.timeline.Snapshot()
	if len(snap) != 1 || snap[0].SubagentThreadID != "sub-thread-1" || snap[0].SubagentModel != "agy/gemini-4-neon-high" || snap[0].SubagentEffort != model.EffortXHigh {
		t.Fatalf("expected immediate link on timeline block, got %+v", snap)
	}

	// Case 2: Link arrives BEFORE parent tool_call notification (pending queue).
	srv.linkSubagentToParentTurn(parent.ID, "", "Server Auditor", "sub-thread-2", "codex/gpt-6.2-sol", model.EffortHigh)
	srv.publishTurn(lt, model.StreamEvent{
		Type:     "tool_call",
		ThreadID: parent.ID,
		Block: &model.TurnBlock{
			ID:           "blk-w2",
			Kind:         model.BlockToolCall,
			ToolCallID:   "tc-2",
			ToolName:     "run_worker",
			ToolKind:     model.ToolKindAgent,
			SubagentRole: "Server Auditor",
			Title:        "Server Auditor",
			Status:       "running",
		},
	})
	snap = lt.timeline.Snapshot()
	if len(snap) != 2 || snap[1].SubagentThreadID != "sub-thread-2" || snap[1].SubagentModel != "codex/gpt-6.2-sol" || snap[1].SubagentEffort != model.EffortHigh {
		t.Fatalf("expected pending link attached on publishTurn, got %+v", snap)
	}
}

// TestPauseTurnsForRestartPausesLiveSubagent keeps a live subagent's accumulated work on its child thread
// instead of appending an error reply, so the next daemon can resume it.
func TestPauseTurnsForRestartPausesLiveSubagent(t *testing.T) {
	srv := newSubagentTestServer(t)
	proj, err := srv.store.CreateProject(model.Project{
		MemberID:      "m1",
		Name:          "demo",
		WorkspacePath: t.TempDir(),
	})
	if err != nil {
		t.Fatalf("create project: %v", err)
	}
	parent, err := srv.store.CreateThread(model.Thread{
		ProjectID: proj.ID,
		MemberID:  "m1",
		Title:     "Parent",
		Model:     "claude/claude-sonnet-5-5",
		Provider:  model.ProviderClaude,
	})
	if err != nil {
		t.Fatalf("create parent: %v", err)
	}
	recorder := srv.newSubagentRecorder(parent, "m1")
	sess, err := recorder(harness.SubagentThreadSpec{
		ParentThreadID:   parent.ID,
		ParentToolCallID: "call-1",
		Role:             "Researcher",
		Task:             "Inspect the parser",
		ModelID:          "agy/gemini-4-neon-high",
		Provider:         model.ProviderAgy,
		AccessMode:       model.AccessPlan,
	})
	if err != nil {
		t.Fatalf("create subagent session: %v", err)
	}
	subID := sess.ThreadID()
	sess.Emit(model.StreamEvent{Type: "tool_call", Block: &model.TurnBlock{
		ID: "blk-read", Kind: model.BlockToolCall, Title: "Read parser.go", ToolKind: model.ToolKindRead, Status: "ok",
	}})
	sess.Emit(model.StreamEvent{Type: "delta", Delta: "Reading the parser"})

	srv.PauseTurnsForRestart(time.Second)
	sess.Finish("", context.Canceled)

	got, err := srv.store.GetThread(subID)
	if err != nil {
		t.Fatalf("get paused subagent: %v", err)
	}
	if got.Status != model.ThreadRunning {
		t.Fatalf("expected paused subagent to stay running, got %q", got.Status)
	}
	if got.PausedTurn == nil || len(got.PausedTurn.Blocks) != 2 {
		t.Fatalf("expected paused subagent work log on thread, got %+v", got.PausedTurn)
	}
	if got.PausedTurn.StartedAt == "" {
		t.Fatalf("expected paused subagent start time, got %+v", got.PausedTurn)
	}
	if msgs := srv.store.ListMessages(subID); len(msgs) != 1 || msgs[0].Role != "user" {
		t.Fatalf("pausing a subagent must not append an interruption reply, got %+v", msgs)
	}
	if srv.subagentTurnFor(subID) != nil {
		t.Fatal("paused subagent must leave the live subagent map for the next daemon")
	}
}

func TestResumeInterruptedTurnsSettlesOrphanedSubagent(t *testing.T) {
	srv := newSubagentTestServer(t)
	proj, _ := srv.store.CreateProject(model.Project{
		MemberID:      "m1",
		Name:          "demo",
		WorkspacePath: t.TempDir(),
	})
	sub, err := srv.store.CreateThread(model.Thread{
		ProjectID:      proj.ID,
		MemberID:       "m1",
		ParentThreadID: "parent-1",
		Kind:           model.ThreadKindSubagent,
		Title:          "Orphaned Subagent",
		Status:         model.ThreadRunning,
	})
	if err != nil {
		t.Fatalf("create orphaned subagent: %v", err)
	}
	resumed := srv.ResumeInterruptedTurns()
	if resumed != 0 {
		t.Fatalf("expected 0 resumed turns for orphaned subagent, got %d", resumed)
	}
	got, err := srv.store.GetThread(sub.ID)
	if err != nil {
		t.Fatalf("get subagent after restart: %v", err)
	}
	if got.Status != model.ThreadIdle {
		t.Fatalf("expected orphaned subagent to settle to idle, got %q", got.Status)
	}
}
