package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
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

type extHarness struct {
	t    *testing.T
	srv  *Server
	st   *store.Store
	ts   *httptest.Server
	root string
}

func newExtHarness(t *testing.T) *extHarness {
	t.Helper()
	root := t.TempDir()
	st, err := store.NewStore(filepath.Join(root, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	providers := router.NewProviderStore()
	orch := &harness.Orchestrator{Providers: providers, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: stubAdapter{}}}
	srv := New(st, providers, Options{DataRoot: filepath.Join(root, "data"), APIToken: "test-secret", Orchestrator: orch})
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return &extHarness{t: t, srv: srv, st: st, ts: ts, root: root}
}

func (h *extHarness) call(member, method, path string, body any) (int, map[string]any, string) {
	h.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			h.t.Fatal(err)
		}
	}
	req, _ := http.NewRequest(method, h.ts.URL+path, &buf)
	req.Header.Set("Authorization", "Bearer test-secret")
	req.Header.Set("X-Morph-Member", member)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		h.t.Fatal(err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	out := map[string]any{}
	_ = json.Unmarshal(raw, &out)
	return resp.StatusCode, out, string(raw)
}

func (h *extHarness) mustCall(want int, method, path string, body any) map[string]any {
	h.t.Helper()
	status, out, raw := h.call("aaron", method, path, body)
	if status != want {
		h.t.Fatalf("%s %s: status %d, want %d: %s", method, path, status, want, raw)
	}
	return out
}

func (h *extHarness) project(memberID, workspace string) model.Project {
	h.t.Helper()
	p, err := h.st.CreateProject(model.Project{MemberID: memberID, Name: filepath.Base(workspace), WorkspacePath: workspace, DefaultTarget: model.TargetLocal})
	if err != nil {
		h.t.Fatal(err)
	}
	return p
}

func gitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return string(out)
}

func writeFileIn(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func clonedRepo(t *testing.T) string {
	t.Helper()
	root := t.TempDir()
	origin := filepath.Join(root, "origin.git")
	gitIn(t, root, "init", "-q", "--bare", "-b", "main", origin)
	clone := filepath.Join(root, "clone")
	gitIn(t, root, "clone", "-q", origin, clone)
	for _, kv := range [][2]string{{"user.email", "test@example.com"}, {"user.name", "Morph Test"}, {"commit.gpgsign", "false"}} {
		gitIn(t, clone, "config", kv[0], kv[1])
	}
	gitIn(t, clone, "checkout", "-q", "-b", "main")
	writeFileIn(t, filepath.Join(clone, "README.md"), "# demo\n")
	writeFileIn(t, filepath.Join(clone, ".gitignore"), ".env\n.prepared\n")
	gitIn(t, clone, "add", ".")
	gitIn(t, clone, "commit", "-q", "-m", "initial")
	gitIn(t, clone, "push", "-q", "-u", "origin", "main")
	return clone
}

type sseReader struct {
	t      *testing.T
	resp   *http.Response
	reader *bufio.Reader
}

func openStream(t *testing.T, url string) *sseReader {
	t.Helper()
	req, _ := http.NewRequest("GET", url, nil)
	req.Header.Set("X-Morph-Member", "aaron")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("open stream: %v", err)
	}
	return &sseReader{t: t, resp: resp, reader: bufio.NewReader(resp.Body)}
}

func (s *sseReader) next(eventType string) model.StreamEvent {
	s.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		line, err := s.reader.ReadString('\n')
		if err != nil {
			s.t.Fatalf("stream ended before %q: %v", eventType, err)
		}
		if !strings.HasPrefix(line, "data:") {
			continue
		}
		var ev model.StreamEvent
		if json.Unmarshal([]byte(strings.TrimSpace(strings.TrimPrefix(line, "data:"))), &ev) != nil {
			continue
		}
		if ev.Type == eventType {
			return ev
		}
	}
	s.t.Fatalf("timed out waiting for %q", eventType)
	return model.StreamEvent{}
}

func (s *sseReader) close() { _ = s.resp.Body.Close() }

type turnScript struct {
	mu      sync.Mutex
	calls   []harness.TurnRequest
	resets  []string
	steered []string
	held    int
	release chan struct{}
	edit    func(call int, req harness.TurnRequest)
}

func newTurnScript() *turnScript {
	return &turnScript{release: make(chan struct{})}
}

func (f *turnScript) hold(n int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.held += n
}

func (f *turnScript) setEdit(edit func(call int, req harness.TurnRequest)) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.edit = edit
}

func (f *turnScript) snapshot() (steered, resets []string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.steered...), append([]string(nil), f.resets...)
}

func (f *turnScript) releaseOne(t *testing.T) {
	t.Helper()
	select {
	case f.release <- struct{}{}:
	case <-time.After(5 * time.Second):
		t.Fatal("no call was waiting to be released")
	}
}

func (f *turnScript) call(t *testing.T, n int) harness.TurnRequest {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		f.mu.Lock()
		if len(f.calls) >= n {
			req := f.calls[n-1]
			f.mu.Unlock()
			return req
		}
		f.mu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("the agent never got call %d", n)
	return harness.TurnRequest{}
}

func (f *turnScript) callCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.calls)
}

func (f *turnScript) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	f.mu.Lock()
	f.calls = append(f.calls, req)
	n := len(f.calls)
	wait := f.held > 0
	if wait {
		f.held--
	}
	edit := f.edit
	f.mu.Unlock()
	if edit != nil {
		emit(model.StreamEvent{
			Type:     "tool_call",
			ThreadID: req.ThreadID,
			Block:    &model.TurnBlock{ID: fmt.Sprintf("edit-%d", n), Kind: model.BlockToolCall, ToolKind: model.ToolKindEdit, ToolName: "edit_file", Status: "ok"},
		})
		edit(n, req)
	}
	emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: "working"})
	if wait {
		select {
		case <-f.release:
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	}
	answer := "answered: " + strings.SplitN(req.Prompt, "\n", 2)[0]
	emit(model.StreamEvent{Type: "text_end", ThreadID: req.ThreadID})
	emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: answer})
	return &harness.TurnResult{ResponseText: answer}, nil
}

func (f *turnScript) Close() error { return nil }

func (f *turnScript) ResetThread(threadID string) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.resets = append(f.resets, threadID)
}

type steeringScript struct{ *turnScript }

func (f steeringScript) Steer(_ context.Context, _ harness.TurnRequest, prompt string, _ []model.ImageInput) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.steered = append(f.steered, prompt)
	return nil
}

type controlServer struct {
	t         *testing.T
	ts        *httptest.Server
	threadID  string
	workspace string
}

func newControlServer(t *testing.T, adapter harness.Adapter) *controlServer {
	t.Helper()
	return newControlServerWithTitler(t, adapter, nil)
}

func newControlServerWithTitler(t *testing.T, adapter harness.Adapter, titler harness.Titler) *controlServer {
	t.Helper()
	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	providers := router.NewProviderStore()
	srv := New(st, providers, Options{
		DataRoot:     dataRoot,
		Orchestrator: &harness.Orchestrator{Providers: providers, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: adapter}},
		Titler:       titler,
	})
	c := &controlServer{t: t, ts: httptest.NewServer(srv.Handler()), workspace: workspace}
	t.Cleanup(c.ts.Close)

	var proj struct{ Project model.Project }
	c.must(http.StatusCreated, "POST", "/v1/code/projects", map[string]any{"name": "Repo", "workspacePath": workspace}, &proj)
	var th struct{ Thread model.Thread }
	c.must(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{"projectId": proj.Project.ID, "model": "agy/gemini-4-neon-high"}, &th)
	c.threadID = th.Thread.ID
	return c
}

func (c *controlServer) do(method, path string, body any) (int, []byte) {
	c.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		_ = json.NewEncoder(&buf).Encode(body)
	}
	req, _ := http.NewRequest(method, c.ts.URL+path, &buf)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Morph-Member", "aaron")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		c.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	var out bytes.Buffer
	_, _ = out.ReadFrom(resp.Body)
	return resp.StatusCode, out.Bytes()
}

func (c *controlServer) must(status int, method, path string, body, out any) {
	c.t.Helper()
	code, raw := c.do(method, path, body)
	if code != status {
		c.t.Fatalf("%s %s: expected %d, got %d %s", method, path, status, code, raw)
	}
	if out != nil {
		if err := json.Unmarshal(raw, out); err != nil {
			c.t.Fatalf("%s %s: %v %s", method, path, err, raw)
		}
	}
}

func (c *controlServer) path(suffix string) string {
	return "/v1/code/threads/" + c.threadID + suffix
}

func (c *controlServer) stream() *sseReader {
	s := openStream(c.t, c.ts.URL+c.path("/stream"))
	c.t.Cleanup(s.close)
	return s
}

func (c *controlServer) send(prompt string) model.Message {
	c.t.Helper()
	var out struct{ UserMessage model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{"prompt": prompt, "background": true}, &out)
	return out.UserMessage
}

func (c *controlServer) messages() []model.Message {
	c.t.Helper()
	var out struct{ Messages []model.Message }
	c.must(http.StatusOK, "GET", c.path("/messages"), nil, &out)
	return out.Messages
}

func (c *controlServer) file(name string) string {
	data, err := os.ReadFile(filepath.Join(c.workspace, name))
	if err != nil {
		return "<missing>"
	}
	return string(data)
}

func (c *controlServer) storedTitle() string {
	c.t.Helper()
	var out struct{ Threads []model.Thread }
	c.must(http.StatusOK, "GET", "/v1/code/threads", nil, &out)
	for _, th := range out.Threads {
		if th.ID == c.threadID {
			return th.Title
		}
	}
	c.t.Fatalf("thread %s is not listed", c.threadID)
	return ""
}

func (c *controlServer) newStyledThread(style, format string) int {
	c.t.Helper()
	var list struct{ Threads []model.Thread }
	c.must(http.StatusOK, "GET", "/v1/code/threads", nil, &list)
	body := map[string]any{"projectId": list.Threads[0].ProjectID, "model": "agy/gemini-4-neon-high", "titleStyle": style, "titleFormat": format}
	status, raw := c.do("POST", "/v1/code/threads", body)
	if status == http.StatusCreated {
		var th struct{ Thread model.Thread }
		if err := json.Unmarshal(raw, &th); err != nil {
			c.t.Fatal(err)
		}
		c.threadID = th.Thread.ID
	}
	return status
}

func runTestGit(t *testing.T, dir string, args ...string) {
	t.Helper()
	cmd := exec.Command("git", args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(),
		"GIT_AUTHOR_NAME=Morph Test",
		"GIT_AUTHOR_EMAIL=test@morph.local",
		"GIT_COMMITTER_NAME=Morph Test",
		"GIT_COMMITTER_EMAIL=test@morph.local",
	)
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
	}
}

type titledTurn struct{ title string }

func (a titledTurn) RunTurn(_ context.Context, _ harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
	return &harness.TurnResult{ResponseText: "done", SessionTitle: a.title}, nil
}

func (titledTurn) Close() error { return nil }

type staticTitler struct{ title string }

func (s staticTitler) GenerateTitle(context.Context, harness.TitleRequest) (string, error) {
	return s.title, nil
}

func field(m map[string]any, keys ...string) any {
	var v any = m
	for _, k := range keys {
		obj, ok := v.(map[string]any)
		if !ok {
			return nil
		}
		v = obj[k]
	}
	return v
}
