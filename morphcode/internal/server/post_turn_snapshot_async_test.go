package server

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func TestPostTurnSnapshotDefersBehindDoneWhenSlowAndBroadcastsMessageUpdated(t *testing.T) {
	oldWait := postTurnInlineSnapshotWait
	oldHook := recordTurnFilesHook
	postTurnInlineSnapshotWait = 20 * time.Millisecond
	recordTurnFilesHook = func(s *Server, threadID string, before checkpoint.Snapshot, dir string, timeout time.Duration) (string, []model.GitFileChange) {
		time.Sleep(180 * time.Millisecond)
		return "ckp-async-1", []model.GitFileChange{{Path: "edited.txt", Status: "M", Additions: 1}}
	}
	defer func() {
		postTurnInlineSnapshotWait = oldWait
		recordTurnFilesHook = oldHook
	}()

	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "edited.txt"), []byte("before\n"), 0o644)
	st, err := store.NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{model.ProviderClaude: &testDeferredMutatingAdapter{}},
	}
	srv := New(st, pool, Options{DataRoot: t.TempDir(), Orchestrator: orch, LocalOnly: true})
	proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "ws", WorkspacePath: ws, Kind: model.ProjectFolder})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "test", Model: "claude/claude-sonnet-5-5"})

	// Subscribe to thread broadcasts to capture both `done` and async `message_updated`.
	evCh, _ := srv.subscribe(th.ID)
	defer srv.unsubscribe(th.ID, evCh)

	lt, ok := srv.reserveTurn(th.ID)
	if !ok {
		t.Fatal("reserveTurn failed")
	}
	started, err := srv.startTurn(lt, th, "aaron", model.PromptInput{Prompt: "edit file"})
	if err != nil {
		t.Fatal(err)
	}

	turnStart := time.Now()
	started.run()
	doneElapsed := time.Since(turnStart)

	if doneElapsed >= 140*time.Millisecond {
		t.Fatalf("expected `done` not to wait for 180ms post-turn snapshot, took %v", doneElapsed)
	}

	// Wait for the async `message_updated` broadcast carrying the checkpoint and file changes.
	var updatedEv *model.StreamEvent
	deadline := time.After(2 * time.Second)
	for updatedEv == nil {
		select {
		case ev := <-evCh:
			if ev.Type == "message_updated" {
				evCopy := ev
				updatedEv = &evCopy
			}
		case <-deadline:
			t.Fatal("timed out waiting for async message_updated event")
		}
	}
	if updatedEv.Message == nil || updatedEv.Message.CheckpointID != "ckp-async-1" || len(updatedEv.Message.FileChanges) != 1 {
		t.Fatalf("unexpected message_updated payload: %+v", updatedEv.Message)
	}

	// Store must also persist the updated CheckpointID and FileChanges.
	srv.waitPendingPostTurnSnapshot(context.Background(), th.ID)
	stored, err := st.GetMessage(th.ID, updatedEv.Message.ID)
	if err != nil {
		t.Fatalf("GetMessage: %v", err)
	}
	if stored.CheckpointID != "ckp-async-1" || len(stored.FileChanges) != 1 || stored.FileChanges[0].Path != "edited.txt" {
		t.Fatalf("expected persisted checkpoint after async update, got %+v", stored)
	}
	t.Logf("async post-turn snapshot: done_elapsed=%v (snapshot=180ms deferred to message_updated)", doneElapsed)
}

func TestMessageEditRecoversFromWorkspaceSnapshotWithoutStreamReplay(t *testing.T) {
	for _, name := range []string{"local", "cloud"} {
		t.Run(name, func(t *testing.T) {
			dir := t.TempDir()
			st, err := store.NewStore(filepath.Join(dir, "state.db"))
			if err != nil {
				t.Fatal(err)
			}
			defer st.Close()
			pool := router.NewProviderStore()
			srv := New(st, pool, Options{DataRoot: dir, LocalOnly: name == "local"})
			proj, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "workspace"})
			th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "thread"})
			msg, err := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "assistant", Content: "done"})
			if err != nil {
				t.Fatal(err)
			}
			read := func(path string, result any) {
				t.Helper()
				req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1"+path, nil)
				req.Header.Set("X-Morph-Member", "aaron")
				rec := httptest.NewRecorder()
				srv.Handler().ServeHTTP(rec, req)
				if rec.Code != http.StatusOK {
					t.Fatalf("GET %s: %d %s", path, rec.Code, rec.Body.String())
				}
				if err := json.Unmarshal(rec.Body.Bytes(), result); err != nil {
					t.Fatal(err)
				}
			}
			var state struct{ Threads []model.Thread }
			read("/v1/code/state", &state)
			if len(state.Threads) != 1 {
				t.Fatalf("unexpected threads: %+v", state.Threads)
			}
			before := state.Threads[0]

			// The client was disconnected, so it only receives the persisted state and page on reconnect.
			if _, err := st.UpdateMessage(th.ID, msg.ID, func(m *model.Message) {
				m.CheckpointID = "checkpoint"
				m.FileChanges = []model.GitFileChange{{Path: "edited.txt"}}
			}); err != nil {
				t.Fatal(err)
			}
			read("/v1/code/state", &state)
			if len(state.Threads) != 1 || state.Threads[0].MessageRevision != before.MessageRevision+1 || state.Threads[0].UpdatedAt != before.UpdatedAt {
				t.Fatalf("snapshot did not signal an edit without changing recency: %+v", state.Threads)
			}
			var page struct {
				Thread   model.Thread
				Messages []model.Message
			}
			read("/v1/code/threads/"+th.ID+"/messages?limit=80", &page)
			if page.Thread.MessageRevision != state.Threads[0].MessageRevision || len(page.Messages) != 1 ||
				page.Messages[0].ID != msg.ID || page.Messages[0].CheckpointID != "checkpoint" || len(page.Messages[0].FileChanges) != 1 {
				t.Fatalf("messages did not recover the checkpoint and file changes: %+v", page)
			}
		})
	}
}
func TestRewindWaitsForDeferredPostTurnSnapshotBeforeRestoringFiles(t *testing.T) {
	oldWait := postTurnInlineSnapshotWait
	oldHook := recordTurnFilesHook
	postTurnInlineSnapshotWait = 1 * time.Millisecond
	var delayed atomic.Bool
	recordTurnFilesHook = func(s *Server, threadID string, before checkpoint.Snapshot, dir string, timeout time.Duration) (string, []model.GitFileChange) {
		if delayed.CompareAndSwap(false, true) {
			time.Sleep(120 * time.Millisecond)
		}
		ctx, cancel := context.WithTimeout(context.Background(), timeout)
		defer cancel()
		after, err := s.checkpoints.Snapshot(ctx, dir)
		if err != nil {
			return "", nil
		}
		record := checkpoint.Turn{ID: checkpoint.NewID(), ThreadID: threadID, Before: before, After: after}
		changes, err := s.checkpoints.Changes(ctx, record)
		if err != nil || len(changes) == 0 {
			return "", nil
		}
		if err := s.checkpoints.SaveTurn(record); err != nil {
			return "", nil
		}
		return record.ID, changes
	}
	defer func() {
		postTurnInlineSnapshotWait = oldWait
		recordTurnFilesHook = oldHook
	}()

	agent := newTurnScript()
	c := newControlServer(t, agent)
	if err := os.WriteFile(filepath.Join(c.workspace, "a.txt"), []byte("v1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	agent.setEdit(func(call int, req harness.TurnRequest) {
		if call == 1 {
			_ = os.WriteFile(filepath.Join(req.WorkspacePath, "a.txt"), []byte("v2\n"), 0o644)
		}
	})
	stream := c.stream()
	first := c.send("edit a")
	stream.next("done")

	// Immediately rewind with restoreFiles=true while the 120ms deferred post-turn snapshot is still in flight.
	var rewound struct {
		Restored []string `json:"restored"`
	}
	c.must(202, "POST", c.path("/rewind"), map[string]any{
		"messageId":    first.ID,
		"prompt":       "retry",
		"restoreFiles": true,
	}, &rewound)
	if len(rewound.Restored) != 1 || c.file("a.txt") != "v1\n" {
		t.Fatalf("expected rewind to wait for deferred post-turn snapshot and restore a.txt, got restored=%v content=%q", rewound.Restored, c.file("a.txt"))
	}
	stream.next("done")
}
