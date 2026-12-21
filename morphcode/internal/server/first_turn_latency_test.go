package server

import (
	"context"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type testDeferredMutatingAdapter struct {
	dispatchEntered atomic.Bool
}

func (a *testDeferredMutatingAdapter) SupportsDeferredPreTurnSnapshot() bool { return true }
func (a *testDeferredMutatingAdapter) Close() error                          { return nil }
func (a *testDeferredMutatingAdapter) RunTurn(_ context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	a.dispatchEntered.Store(true)
	if req.WaitPreTurnSnapshot != nil {
		req.WaitPreTurnSnapshot()
	}
	_ = os.WriteFile(filepath.Join(req.WorkspacePath, "edited.txt"), []byte("after\n"), 0o644)
	emit(model.StreamEvent{
		Type:     "tool_call",
		ThreadID: req.ThreadID,
		Block: &model.TurnBlock{
			ID:       "blk-edit-1",
			Kind:     model.BlockToolCall,
			ToolKind: model.ToolKindEdit,
			Title:    "Edit edited.txt",
			Status:   "ok",
		},
	})
	return &harness.TurnResult{ResponseText: "edited"}, nil
}

func TestDeferredPreTurnSnapshotRecordsCheckpointOnMutation(t *testing.T) {
	ws := t.TempDir()
	if err := os.WriteFile(filepath.Join(ws, "edited.txt"), []byte("before\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	st, err := store.NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	ad := &testDeferredMutatingAdapter{}
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{model.ProviderClaude: ad},
	}
	srv := New(st, pool, Options{DataRoot: t.TempDir(), Orchestrator: orch, LocalOnly: true})
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "ws", WorkspacePath: ws, Kind: model.ProjectFolder})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "test", Model: "claude/claude-sonnet-5-5"})

	lt, ok := srv.reserveTurn(th.ID)
	if !ok {
		t.Fatal("reserveTurn failed")
	}
	started, err := srv.startTurn(lt, th, "aaron", model.PromptInput{Prompt: "edit file"})
	if err != nil {
		t.Fatal(err)
	}
	started.run()

	msgs := st.ListMessages(th.ID)
	if len(msgs) < 2 {
		t.Fatalf("expected user+assistant messages, got %d", len(msgs))
	}
	last := msgs[len(msgs)-1]
	if last.CheckpointID == "" || len(last.FileChanges) != 1 || last.FileChanges[0].Path != "edited.txt" {
		t.Fatalf("expected deferred snapshot checkpoint recording edited.txt, got id=%q changes=%+v", last.CheckpointID, last.FileChanges)
	}
}
