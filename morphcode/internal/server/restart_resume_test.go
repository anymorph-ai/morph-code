package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type recordingAdapter struct {
	mu   sync.Mutex
	reqs []harness.TurnRequest
}

func (a *recordingAdapter) RunTurn(_ context.Context, req harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
	a.mu.Lock()
	a.reqs = append(a.reqs, req)
	a.mu.Unlock()
	return &harness.TurnResult{ResponseText: "Finished the rest."}, nil
}

func (a *recordingAdapter) Close() error { return nil }

func (a *recordingAdapter) requests() []harness.TurnRequest {
	a.mu.Lock()
	defer a.mu.Unlock()
	return append([]harness.TurnRequest(nil), a.reqs...)
}

type gatedAdapter struct {
	mu      sync.Mutex
	started chan struct{}
	release chan struct{}
}

func (g *gatedAdapter) arm() {
	g.mu.Lock()
	g.started = make(chan struct{})
	g.release = make(chan struct{})
	g.mu.Unlock()
}

func (g *gatedAdapter) waitStarted(t *testing.T) {
	t.Helper()
	g.mu.Lock()
	ch := g.started
	g.mu.Unlock()
	select {
	case <-ch:
	case <-time.After(5 * time.Second):
		t.Fatal("timed out waiting for gated turn to start")
	}
}

func (g *gatedAdapter) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	if emit != nil {
		emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: "Checking workspace..."})
		emit(model.StreamEvent{
			Type:     "tool_call",
			ThreadID: req.ThreadID,
			Block: &model.TurnBlock{
				ID:       "blk-pre-1",
				Kind:     model.BlockToolCall,
				ToolName: "read",
				Title:    "Read main.go",
				Status:   "ok",
			},
		})
	}
	g.mu.Lock()
	started := g.started
	release := g.release
	g.mu.Unlock()
	close(started)
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-release:
		return &harness.TurnResult{ResponseText: "Done."}, nil
	}
}

func (g *gatedAdapter) Close() error { return nil }

type sseStreamReader struct {
	resp *http.Response
	sc   *bufio.Scanner
}

func openTestStream(t *testing.T, url string) *sseStreamReader {
	t.Helper()
	resp, err := http.Get(url)
	if err != nil {
		t.Fatalf("open stream: %v", err)
	}
	sc := bufio.NewScanner(resp.Body)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	return &sseStreamReader{resp: resp, sc: sc}
}

func (r *sseStreamReader) next(t *testing.T, wantType string) model.StreamEvent {
	t.Helper()
	var evType string
	for r.sc.Scan() {
		line := r.sc.Text()
		if strings.HasPrefix(line, "event: ") {
			evType = strings.TrimPrefix(line, "event: ")
			continue
		}
		if strings.HasPrefix(line, "data: ") {
			if evType == wantType {
				var ev model.StreamEvent
				if err := json.Unmarshal([]byte(strings.TrimPrefix(line, "data: ")), &ev); err != nil {
					t.Fatalf("decode %s event: %v", wantType, err)
				}
				return ev
			}
			evType = ""
		}
	}
	t.Fatalf("stream ended before %q event (err=%v)", wantType, r.sc.Err())
	return model.StreamEvent{}
}

func (r *sseStreamReader) close() {
	_ = r.resp.Body.Close()
}

func restartTestServer(t *testing.T, dir string, adapter harness.Adapter) (*Server, *store.Store) {
	t.Helper()
	st, err := store.NewStore(filepath.Join(dir, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(dir, "providers.json")); err != nil {
		t.Fatal(err)
	}
	srv := New(st, providers, Options{
		DataRoot: dir,
		Orchestrator: &harness.Orchestrator{
			Providers: providers,
			Adapters: map[model.Provider]harness.Adapter{
				model.ProviderClaude: adapter,
				model.ProviderAgy:    adapter,
			},
		},
	})
	return srv, st
}

func waitThreadStatus(t *testing.T, st *store.Store, threadID string, status model.ThreadStatus) model.Thread {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if th, err := st.GetThread(threadID); err == nil && th.Status == status {
			return th
		}
		time.Sleep(20 * time.Millisecond)
	}
	th, _ := st.GetThread(threadID)
	t.Fatalf("thread never became %s, last %+v", status, th)
	return model.Thread{}
}

func TestRestartPausesRunningTurnsAndTheNextDaemonResumesThem(t *testing.T) {
	dir := t.TempDir()
	gated := &gatedAdapter{}
	gated.arm()
	before, beforeStore := restartTestServer(t, dir, gated)
	ts := httptest.NewServer(before.Handler())
	defer ts.Close()

	post := func(path string, body any) (int, []byte) {
		var buf bytes.Buffer
		_ = json.NewEncoder(&buf).Encode(body)
		req, _ := http.NewRequest("POST", ts.URL+path, &buf)
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		var out bytes.Buffer
		_, _ = out.ReadFrom(resp.Body)
		return resp.StatusCode, out.Bytes()
	}

	var pOut struct{ Project model.Project }
	_, raw := post("/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": dir})
	_ = json.Unmarshal(raw, &pOut)
	var tOut struct{ Thread model.Thread }
	_, raw = post("/v1/code/threads", map[string]any{"projectId": pOut.Project.ID, "model": "claude/claude-sonnet-5-5"})
	_ = json.Unmarshal(raw, &tOut)
	threadID := tOut.Thread.ID

	if code, raw := post("/v1/code/threads/"+threadID+"/messages", map[string]any{"prompt": "run the tests", "background": true}); code != http.StatusAccepted {
		t.Fatalf("send: %d %s", code, raw)
	}
	gated.waitStarted(t)

	// /health must report activeTurns=1 while the turn is running.
	healthResp, err := http.Get(ts.URL + "/health")
	if err != nil {
		t.Fatal(err)
	}
	var healthBody struct {
		ActiveTurns int `json:"activeTurns"`
	}
	_ = json.NewDecoder(healthResp.Body).Decode(&healthBody)
	_ = healthResp.Body.Close()
	if healthBody.ActiveTurns != 1 {
		t.Fatalf("expected activeTurns=1 during running turn, got %d", healthBody.ActiveTurns)
	}

	stream := openTestStream(t, ts.URL+"/v1/code/threads/"+threadID+"/stream")
	defer stream.close()
	stream.next(t, "snapshot")

	before.PauseTurnsForRestart(5 * time.Second)

	// Pausing must NOT store a fake interruption assistant message; instead the thread stays
	// running with its accumulated blocks persisted on PausedTurn.
	pausedThread, err := beforeStore.GetThread(threadID)
	if err != nil || pausedThread.Status != model.ThreadRunning {
		t.Fatalf("a paused thread stays running for the next daemon, got %+v (err=%v)", pausedThread, err)
	}
	if pausedThread.PausedTurn == nil || len(pausedThread.PausedTurn.Blocks) != 2 {
		t.Fatalf("the paused turn must persist its work log on the thread, got %+v", pausedThread.PausedTurn)
	}
	if msgs := beforeStore.ListMessages(threadID); len(msgs) != 1 || msgs[0].Role != "user" {
		t.Fatalf("pausing for restart must not append an interruption reply, got %+v", msgs)
	}
	if code, _ := post("/v1/code/threads/"+threadID+"/messages", map[string]any{"prompt": "late", "background": true}); code == http.StatusAccepted {
		t.Fatal("a stopping daemon must not start new turns")
	}

	recorder := &recordingAdapter{}
	after, st := restartTestServer(t, dir, recorder)
	if n := after.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("expected one resumed turn, got %d", n)
	}
	th := waitThreadStatus(t, st, threadID, model.ThreadIdle)
	if th.ResumeCount != 0 || th.PausedTurn != nil {
		t.Fatalf("a finished turn clears resume count and pausedTurn, got count=%d paused=%+v", th.ResumeCount, th.PausedTurn)
	}
	reqs := recorder.requests()
	if len(reqs) != 1 {
		t.Fatalf("expected one resumed request, got %d", len(reqs))
	}
	if !strings.Contains(reqs[0].Prompt, "run the tests") {
		t.Fatalf("the resumed turn must carry the original request, got %q", reqs[0].Prompt)
	}
	msgs := st.ListMessages(threadID)
	if len(msgs) != 2 || msgs[0].Role != "user" || msgs[1].Role != "assistant" || msgs[1].Content != "Finished the rest." {
		t.Fatalf("resuming produces one clean assistant reply with no interruption notes, got %+v", msgs)
	}
	if len(msgs[1].Blocks) != 2 {
		t.Fatalf("the final reply must preserve pre-restart work blocks, got %+v", msgs[1].Blocks)
	}
}

func TestGracefulRestartsResumeBeyondCrashLimit(t *testing.T) {
	dir := t.TempDir()
	recorder := &recordingAdapter{}
	_, st := restartTestServer(t, dir, recorder)
	proj, err := st.CreateProject(model.Project{Name: "Repo", WorkspacePath: dir, MemberID: "local"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Model: "claude/claude-sonnet-5-5"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: "finish the long task"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.UpdateThread(th.ID, func(t *model.Thread) {
		t.Status = model.ThreadRunning
		t.ResumeCount = maxCrashAutoResumes + 1
		t.PausedTurn = &model.PausedTurnState{
			Blocks:    []model.TurnBlock{{ID: "blk-1", Kind: model.BlockToolCall, ToolName: "read", Status: "ok"}},
			StartedAt: time.Now().Add(-2 * time.Minute).UTC().Format(time.RFC3339),
		}
	}); err != nil {
		t.Fatal(err)
	}

	srv, st := restartTestServer(t, dir, recorder)
	if n := srv.ResumeInterruptedTurns(); n != 1 {
		t.Fatalf("expected graceful pause to resume beyond crash cap, got %d", n)
	}
	got := waitThreadStatus(t, st, th.ID, model.ThreadIdle)
	if got.ResumeCount != 0 || got.PausedTurn != nil {
		t.Fatalf("expected clean completion, got %+v", got)
	}
	msgs := st.ListMessages(th.ID)
	if len(msgs) != 2 || msgs[1].Content != "Finished the rest." || len(msgs[1].Blocks) != 1 {
		t.Fatalf("expected one merged reply with prior block, got %+v", msgs)
	}
}

func TestResumeGivesUpAfterRepeatedCrashRestarts(t *testing.T) {
	dir := t.TempDir()
	recorder := &recordingAdapter{}
	_, st := restartTestServer(t, dir, recorder)
	proj, err := st.CreateProject(model.Project{Name: "Repo", WorkspacePath: dir, MemberID: "local"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Model: "claude/claude-sonnet-5-5"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: "crash loop task"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.UpdateThread(th.ID, func(t *model.Thread) {
		t.Status = model.ThreadRunning
		t.ResumeCount = maxCrashAutoResumes
	}); err != nil {
		t.Fatal(err)
	}

	srv, st := restartTestServer(t, dir, recorder)
	if n := srv.ResumeInterruptedTurns(); n != 0 {
		t.Fatalf("expected ungraceful crash loop to give up, got resumed=%d", n)
	}
	got, err := st.GetThread(th.ID)
	if err != nil || got.Status != model.ThreadError || got.ResumeCount != 0 {
		t.Fatalf("expected thread failed after crash cap, got %+v (err=%v)", got, err)
	}
}
