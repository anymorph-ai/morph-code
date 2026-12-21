package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// sideChatAdapter records the turns and forks the server asks for. The request "Run the long task" runs until
// release closes, after it reports a step and some text.
type sideChatAdapter struct {
	mu      sync.Mutex
	turns   []harness.TurnRequest
	forks   []sideFork
	started chan struct{}
	release chan struct{}
}

type sideFork struct {
	source, threadID string
	sideChat         bool
}

func (a *sideChatAdapter) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	a.mu.Lock()
	a.turns = append(a.turns, req)
	a.mu.Unlock()
	if req.ResumeSessionID == "" && req.OnSessionID != nil {
		req.OnSessionID(model.ProviderClaude, "sess-"+req.ThreadID, "")
	}
	if req.Prompt == "Run the long task" {
		emit(model.StreamEvent{Type: "tool_call", ThreadID: req.ThreadID, Block: &model.TurnBlock{ID: "t1", Kind: model.BlockToolCall, Title: "Running go test ./...", Status: "running"}})
		emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: "Halfway through the migration"})
		close(a.started)
		select {
		case <-a.release:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
		return &harness.TurnResult{ResponseText: "Migration finished"}, nil
	}
	return &harness.TurnResult{ResponseText: "answer"}, nil
}

func (a *sideChatAdapter) ForkThread(_ context.Context, req harness.TurnRequest, source string) (string, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	a.forks = append(a.forks, sideFork{source: source, threadID: req.ThreadID, sideChat: req.SideChat})
	return "fork-of-" + source, nil
}

func (a *sideChatAdapter) Close() error { return nil }

func (a *sideChatAdapter) lastTurn(t *testing.T, threadID string) harness.TurnRequest {
	t.Helper()
	a.mu.Lock()
	defer a.mu.Unlock()
	for i := len(a.turns) - 1; i >= 0; i-- {
		if a.turns[i].ThreadID == threadID {
			return a.turns[i]
		}
	}
	t.Fatalf("no turn ran on %s", threadID)
	return harness.TurnRequest{}
}

type sideChatEnv struct {
	t       *testing.T
	srv     *Server
	st      *store.Store
	adapter *sideChatAdapter
	ts      *httptest.Server
	project model.Project
}

func newSideChatEnv(t *testing.T) *sideChatEnv {
	t.Helper()
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { st.Close() })
	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(tmp, "providers.json")); err != nil {
		t.Fatal(err)
	}
	adapter := &sideChatAdapter{started: make(chan struct{}), release: make(chan struct{})}
	orch := &harness.Orchestrator{
		Providers: providers,
		Adapters:  map[model.Provider]harness.Adapter{model.ProviderClaude: adapter},
	}
	srv := New(st, providers, Options{DataRoot: tmp, APIToken: "test-secret", Orchestrator: orch})
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	env := &sideChatEnv{t: t, srv: srv, st: st, adapter: adapter, ts: ts}
	var out struct{ Project model.Project }
	env.call(http.MethodPost, "/v1/code/projects", map[string]any{"name": "Demo", "workspacePath": t.TempDir()}, http.StatusCreated, &out)
	env.project = out.Project
	return env
}

func (e *sideChatEnv) call(method, path string, body any, wantStatus int, out any) {
	e.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		_ = json.NewEncoder(&buf).Encode(body)
	}
	req, _ := http.NewRequest(method, e.ts.URL+path, &buf)
	req.Header.Set("Authorization", "Bearer test-secret")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept-Language", "en")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	var raw bytes.Buffer
	_, _ = raw.ReadFrom(resp.Body)
	if resp.StatusCode != wantStatus {
		e.t.Fatalf("%s %s: status %d, want %d: %s", method, path, resp.StatusCode, wantStatus, raw.String())
	}
	if out != nil {
		if err := json.Unmarshal(raw.Bytes(), out); err != nil {
			e.t.Fatalf("%s %s: decode: %v", method, path, err)
		}
	}
}

func (e *sideChatEnv) newThread() model.Thread {
	var out struct{ Thread model.Thread }
	e.call(http.MethodPost, "/v1/code/threads", map[string]any{"projectId": e.project.ID, "title": "Migrate", "model": "claude/claude-sonnet-5-5"}, http.StatusCreated, &out)
	return out.Thread
}

func (e *sideChatEnv) send(threadID, prompt string) model.Message {
	var out struct {
		Reply model.Message `json:"reply"`
	}
	e.call(http.MethodPost, "/v1/code/threads/"+threadID+"/messages", map[string]any{"prompt": prompt}, http.StatusOK, &out)
	return out.Reply
}

func (e *sideChatEnv) openSide(parentID string) model.Thread {
	var out struct{ Thread model.Thread }
	e.call(http.MethodPost, "/v1/code/threads/"+parentID+"/side", nil, http.StatusCreated, &out)
	return out.Thread
}

func (e *sideChatEnv) listedIDs(query string) []string {
	var out struct{ Threads []model.Thread }
	e.call(http.MethodGet, "/v1/code/threads"+query, nil, http.StatusOK, &out)
	ids := make([]string, 0, len(out.Threads))
	for _, th := range out.Threads {
		ids = append(ids, th.ID)
	}
	return ids
}

func TestSideChatForksParentWhileItRunsAndStaysOutOfIt(t *testing.T) {
	e := newSideChatEnv(t)
	parent := e.newThread()
	e.send(parent.ID, "Remember the codeword PINEAPPLE")

	mainDone := make(chan struct{})
	go func() {
		defer close(mainDone)
		e.send(parent.ID, "Run the long task")
	}()
	released := false
	release := func() {
		if !released {
			released = true
			close(e.adapter.release)
		}
	}
	// A failing check must not leave the parent's turn holding the test server open.
	t.Cleanup(release)
	select {
	case <-e.adapter.started:
	case <-time.After(5 * time.Second):
		t.Fatal("the parent's long turn never started")
	}

	side := e.openSide(parent.ID)
	if !side.IsSide() || side.ParentThreadID != parent.ID || side.AccessMode != parent.AccessMode.Normalized() {
		t.Fatalf("side chat = %+v, want a side chat of %s inheriting accessMode %s", side, parent.ID, parent.AccessMode.Normalized())
	}
	if side.WorktreePath != parent.WorktreePath || side.Model != parent.Model {
		t.Fatalf("side chat does not run where its parent does: %+v", side)
	}
	if ids := e.listedIDs(""); slices.Contains(ids, side.ID) || !slices.Contains(ids, parent.ID) {
		t.Fatalf("thread list = %v, want the parent without the side chat", ids)
	}
	if ids := e.listedIDs("?includeSide=true"); !slices.Contains(ids, side.ID) {
		t.Fatalf("thread list with side chats = %v, want the side chat", ids)
	}

	// Asking while the parent runs: the side chat forks the parent's session and learns the running turn.
	if reply := e.send(side.ID, "What are you doing right now?"); reply.Content != "answer" {
		t.Fatalf("side reply = %q", reply.Content)
	}
	e.adapter.mu.Lock()
	forks := slices.Clone(e.adapter.forks)
	e.adapter.mu.Unlock()
	if len(forks) != 1 || forks[0].source != "sess-"+parent.ID || forks[0].threadID != side.ID || !forks[0].sideChat {
		t.Fatalf("forks = %+v, want one side fork of the parent's session", forks)
	}
	first := e.adapter.lastTurn(t, side.ID)
	if !first.SideChat || first.AccessMode != parent.AccessMode.Normalized() || first.ResumeSessionID != "fork-of-sess-"+parent.ID {
		t.Fatalf("side turn sideChat=%v access=%s resume=%q", first.SideChat, first.AccessMode, first.ResumeSessionID)
	}
	for _, want := range []string{"[Side chat]", "[Main thread right now]", "Running go test ./... (running)", "Halfway through the migration", "Request: Run the long task", "[Question]\nWhat are you doing right now?"} {
		if !strings.Contains(first.Prompt, want) {
			t.Fatalf("side prompt misses %q:\n%s", want, first.Prompt)
		}
	}
	if !strings.Contains(first.HistorySummary, "PINEAPPLE") {
		t.Fatalf("side history misses the parent's conversation: %q", first.HistorySummary)
	}

	release()
	select {
	case <-mainDone:
	case <-time.After(5 * time.Second):
		t.Fatal("the parent's long turn never finished")
	}

	// The next question catches up on what the parent said since, without forking again.
	e.send(side.ID, "Did it finish?")
	second := e.adapter.lastTurn(t, side.ID)
	if !strings.Contains(second.Prompt, "[Main thread since then]\nMorph: Halfway through the migration") {
		t.Fatalf("second side prompt misses the parent's update:\n%s", second.Prompt)
	}
	if strings.Contains(second.Prompt, "[Main thread right now]") {
		t.Fatalf("second side prompt describes a parent turn that has ended:\n%s", second.Prompt)
	}
	e.adapter.mu.Lock()
	forkCount := len(e.adapter.forks)
	e.adapter.mu.Unlock()
	if forkCount != 1 {
		t.Fatalf("forks = %d, want the first question's only", forkCount)
	}

	// Nothing of the side chat reaches the parent.
	for _, m := range e.st.ListMessages(parent.ID) {
		if strings.Contains(m.Content, "right now") || strings.Contains(m.Content, "Did it finish") {
			t.Fatalf("parent holds a side chat message: %+v", m)
		}
	}
	gotParent, _ := e.st.GetThread(parent.ID)
	if gotParent.ProviderSessions[string(model.ProviderClaude)] != "sess-"+parent.ID {
		t.Fatalf("parent session = %v", gotParent.ProviderSessions)
	}
	gotSide, _ := e.st.GetThread(side.ID)
	if gotSide.UnreadCount != 0 || gotSide.Title != "What are you doing right now?" {
		t.Fatalf("side chat unread=%d title=%q", gotSide.UnreadCount, gotSide.Title)
	}
	if len(e.st.ListMessages(side.ID)) != 4 {
		t.Fatalf("side chat messages = %d, want its two questions and answers", len(e.st.ListMessages(side.ID)))
	}
}

func TestSideChatPromotesToThreadWithParentConversation(t *testing.T) {
	e := newSideChatEnv(t)
	parent := e.newThread()
	e.send(parent.ID, "Remember the codeword PINEAPPLE")
	side := e.openSide(parent.ID)
	e.send(side.ID, "Why this approach?")
	e.send(parent.ID, "Keep going")

	var out struct {
		Thread   model.Thread    `json:"thread"`
		Messages []model.Message `json:"messages"`
	}
	e.call(http.MethodPost, "/v1/code/threads/"+side.ID+"/promote", nil, http.StatusOK, &out)
	if out.Thread.IsSide() || out.Thread.ParentThreadID != parent.ID || out.Thread.AccessMode != model.AccessDefaultPermissions {
		t.Fatalf("promoted thread = %+v", out.Thread)
	}
	var contents []string
	for _, m := range out.Messages {
		contents = append(contents, m.Content)
	}
	want := []string{"Remember the codeword PINEAPPLE", "answer", "Why this approach?", "answer"}
	if !slices.Equal(contents, want) {
		t.Fatalf("promoted messages = %q, want %q", contents, want)
	}
	for _, m := range out.Messages {
		if m.ThreadID != side.ID {
			t.Fatalf("promoted message %s belongs to %s", m.ID, m.ThreadID)
		}
	}
	// The side chat's answer ran in Plan mode only to stay read-only, so the thread offers no plan to implement.
	if last := out.Messages[len(out.Messages)-1]; last.Role != "assistant" || last.AccessMode != "" {
		t.Fatalf("side chat answer = %s in %q, want an answer without a mode", last.Role, last.AccessMode)
	}
	if parentMsgs := e.st.ListMessages(parent.ID); len(parentMsgs) != 4 {
		t.Fatalf("parent messages = %d, want 4 untouched", len(parentMsgs))
	}
	if ids := e.listedIDs(""); !slices.Contains(ids, side.ID) {
		t.Fatalf("thread list = %v, want the promoted thread", ids)
	}
	e.call(http.MethodPost, "/v1/code/threads/"+side.ID+"/promote", nil, http.StatusBadRequest, nil)

	// A promoted thread runs with its parent's permission mode and keeps its session.
	e.send(side.ID, "Now implement it")
	turn := e.adapter.lastTurn(t, side.ID)
	if turn.SideChat || turn.AccessMode != model.AccessDefaultPermissions || strings.Contains(turn.Prompt, "[Side chat]") {
		t.Fatalf("promoted turn sideChat=%v access=%s prompt=%q", turn.SideChat, turn.AccessMode, turn.Prompt)
	}
	if turn.ResumeSessionID != "fork-of-sess-"+parent.ID {
		t.Fatalf("promoted turn resumes %q, want the side chat's forked session", turn.ResumeSessionID)
	}
}

func TestSideChatRulesAndCleanup(t *testing.T) {
	e := newSideChatEnv(t)
	parent := e.newThread()
	side := e.openSide(parent.ID)

	e.call(http.MethodPost, "/v1/code/threads/"+side.ID+"/side", nil, http.StatusBadRequest, nil)
	e.call(http.MethodPost, "/v1/code/threads/"+parent.ID+"/promote", nil, http.StatusBadRequest, nil)

	// A request asking for full access is honored on the side chat without changing the parent's access mode.
	var out struct {
		Reply model.Message `json:"reply"`
	}
	e.call(http.MethodPost, "/v1/code/threads/"+side.ID+"/messages", map[string]any{"prompt": "hi", "accessMode": "full_access"}, http.StatusOK, &out)
	if turn := e.adapter.lastTurn(t, side.ID); turn.AccessMode != model.AccessFullAccess {
		t.Fatalf("side turn access = %s, want full_access", turn.AccessMode)
	}
	// Without a parent session there is nothing to fork.
	if len(e.adapter.forks) != 0 {
		t.Fatalf("forks = %+v, want none", e.adapter.forks)
	}

	// A plan the side chat submits never reaches the member.
	outcome, err := e.srv.requestToolApproval(context.Background(), harness.ToolApprovalRequest{ThreadID: side.ID, ActionKind: planApprovalKind, Title: "Plan"})
	if err != nil || outcome.Decision != model.ApprovalDenied {
		t.Fatalf("side plan approval = %+v, %v, want denied", outcome, err)
	}
	for _, ap := range e.st.ListApprovals("", false) {
		if ap.ThreadID == side.ID {
			t.Fatalf("side plan approval left a card: %+v", ap)
		}
	}

	// Deleting the parent deletes its side chats.
	e.call(http.MethodDelete, "/v1/code/threads/"+parent.ID, nil, http.StatusOK, nil)
	if _, err := e.st.GetThread(side.ID); err == nil {
		t.Fatal("side chat outlived its parent")
	}
}
