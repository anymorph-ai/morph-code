package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type spyWorkerAdapter struct {
	runs          int
	lastModel     string
	lastEffort    model.ReasoningEffort
	lastAccess    model.AccessMode
	lastPrompt    string
	lastWorkspace string
}

func (a *spyWorkerAdapter) RunTurn(_ context.Context, req harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
	a.runs++
	a.lastAccess = req.AccessMode
	a.lastModel = req.ModelID
	a.lastEffort = req.ReasoningEffort
	a.lastPrompt = req.Prompt
	a.lastWorkspace = req.WorkspacePath
	return &harness.TurnResult{ResponseText: "worker-done:" + req.ModelID}, nil
}

func (a *spyWorkerAdapter) Close() error { return nil }

func TestAgyOrchestratorWorkerMCPDispatchesClaudeWorker(t *testing.T) {
	st, err := store.NewStore(t.TempDir() + "/morph.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()

	pool := router.NewProviderStore()

	claudeSpy := &spyWorkerAdapter{}
	agySpy := &spyWorkerAdapter{}
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderAgy:    agySpy,
			model.ProviderClaude: claudeSpy,
		},
		NativeCLIAdapters: map[model.Provider]harness.Adapter{
			model.ProviderAgy:    agySpy,
			model.ProviderClaude: claudeSpy,
		},
	}

	srv := New(st, pool, Options{
		DataRoot:     t.TempDir(),
		APIToken:     "test-token",
		ProxyBaseURL: "http://127.0.0.1:4411",
		Orchestrator: orch,
	})

	req := harness.TurnRequest{
		MemberID:           "aaron",
		ThreadID:           "th-agy-orch",
		WorkspacePath:      t.TempDir(),
		ModelID:            model.ModelOrchestrator,
		OrchestratorModel:  "agy/gemini-4-neon-medium",
		WorkerDefaultModel: "claude/claude-sonnet-5-5",
		WorkerEffort:       model.EffortHigh,
		WorkerHarnesses:    map[string]string{"claude": model.HarnessEngineNative, "agy": model.HarnessEngineNative},
		AccessMode:         model.AccessFullAccess,
		ReasoningEffort:    model.EffortLow,
	}
	cleanup := srv.attachWorkerMCP(&req)
	defer cleanup()

	if req.WorkerMCPURL == "" || req.WorkerMCPToken == "" {
		t.Fatalf("expected WorkerMCPURL and WorkerMCPToken to be populated, got url=%q tok=%q", req.WorkerMCPURL, req.WorkerMCPToken)
	}

	callMCP := func(token string, body map[string]any) *httptest.ResponseRecorder {
		raw, _ := json.Marshal(body)
		httpReq := httptest.NewRequest(http.MethodPost, harness.WorkerMCPPath, bytes.NewReader(raw))
		httpReq.RemoteAddr = "127.0.0.1:54321"
		if token != "" {
			httpReq.Header.Set("Authorization", "Bearer "+token)
		}
		httpReq.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, httpReq)
		return rec
	}

	// 1. Unauthorized token is rejected.
	if rec := callMCP("wrong-token", map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/list"}); rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for wrong token, got %d", rec.Code)
	}

	// 2. tools/list advertises run_worker.
	rec := callMCP(req.WorkerMCPToken, map[string]any{"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), harness.WorkerMCPToolName) {
		t.Fatalf("expected run_worker in tools/list, got %d: %s", rec.Code, rec.Body.String())
	}

	// 3. tools/call runs Claude worker with configured WorkerDefaultModel & WorkerEffort.
	rec = callMCP(req.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0",
		"id":      3,
		"method":  "tools/call",
		"params": map[string]any{
			"name": harness.WorkerMCPToolName,
			"arguments": map[string]any{
				"role":      "Coder",
				"task":      "implement feature x",
				"read_only": false,
			},
		},
	})
	if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), "worker-done:claude/claude-sonnet-5-5") {
		t.Fatalf("expected claude worker output, got %d: %s", rec.Code, rec.Body.String())
	}
	if claudeSpy.runs != 1 || claudeSpy.lastEffort != model.EffortHigh {
		t.Fatalf("expected claude worker run with effort=high, got runs=%d effort=%q", claudeSpy.runs, claudeSpy.lastEffort)
	}
}

func TestWorkerMCPAttachedOnStandardTurnWithModelEffortAndWorkspace(t *testing.T) {
	st, err := store.NewStore(t.TempDir() + "/morph.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()

	pool := router.NewProviderStore()

	claudeSpy := &spyWorkerAdapter{}
	agySpy := &spyWorkerAdapter{}
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderAgy:    agySpy,
			model.ProviderClaude: claudeSpy,
		},
		NativeCLIAdapters: map[model.Provider]harness.Adapter{
			model.ProviderAgy:    agySpy,
			model.ProviderClaude: claudeSpy,
		},
	}

	srv := New(st, pool, Options{
		DataRoot:     t.TempDir(),
		APIToken:     "test-token",
		ProxyBaseURL: "http://127.0.0.1:4411",
		Orchestrator: orch,
	})

	staffReq := harness.TurnRequest{MemberID: "aaron", ThreadID: "th-staff", ModelID: "agy/gemini-4-neon-xhigh", IsStaff: true}
	srv.attachWorkerMCP(&staffReq)()
	if staffReq.WorkerMCPURL != "" || staffReq.WorkerMCPToken != "" {
		t.Fatalf("staff turn must not attach morph-worker")
	}

	memReq := harness.TurnRequest{MemberID: "aaron", ThreadID: "th-mem", ModelID: "agy/gemini-4-neon-xhigh", IsInternalMemory: true}
	srv.attachWorkerMCP(&memReq)()
	if memReq.WorkerMCPURL != "" || memReq.WorkerMCPToken != "" {
		t.Fatalf("internal memory turn must not attach morph-worker")
	}

	wsRoot := t.TempDir()
	subWT := filepath.Join(wsRoot, ".worktrees", "feature-a")
	if err := os.MkdirAll(subWT, 0o755); err != nil {
		t.Fatalf("mkdir worktree: %v", err)
	}
	wantSubWT, err := filepath.EvalSymlinks(subWT)
	if err != nil {
		t.Fatalf("eval symlinks: %v", err)
	}

	req := harness.TurnRequest{
		MemberID:        "aaron",
		ThreadID:        "th-agy-direct",
		WorkspacePath:   wsRoot,
		ModelID:         "agy/gemini-4-neon-xhigh",
		AccessMode:      model.AccessDefaultPermissions,
		ReasoningEffort: model.EffortXHigh,
	}
	req.StartThread = srv.newThreadStarter(req)
	cleanup := srv.attachWorkerMCP(&req)
	defer cleanup()
	if req.WorkerMCPURL == "" || req.WorkerMCPToken == "" {
		t.Fatalf("expected standard turn to attach morph-worker MCP")
	}

	callTool := func(id int, name string, arguments map[string]any) (bool, string) {
		t.Helper()
		raw, _ := json.Marshal(map[string]any{
			"jsonrpc": "2.0",
			"id":      id,
			"method":  "tools/call",
			"params":  map[string]any{"name": name, "arguments": arguments},
		})
		httpReq := httptest.NewRequest(http.MethodPost, harness.WorkerMCPPath, bytes.NewReader(raw))
		httpReq.RemoteAddr = "127.0.0.1:54321"
		httpReq.Header.Set("Authorization", "Bearer "+req.WorkerMCPToken)
		httpReq.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, httpReq)
		if rec.Code != http.StatusOK {
			t.Fatalf("tool %s HTTP %d: %s", name, rec.Code, rec.Body.String())
		}
		var env struct {
			Result struct {
				IsError bool `json:"isError"`
				Content []struct {
					Text string `json:"text"`
				} `json:"content"`
			} `json:"result"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &env); err != nil {
			t.Fatalf("decode response: %v (%s)", err, rec.Body.String())
		}
		text := ""
		if len(env.Result.Content) > 0 {
			text = env.Result.Content[0].Text
		}
		return env.Result.IsError, text
	}

	p, err := st.CreateProject(model.Project{MemberID: req.MemberID, Name: "Morph", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	failed, text := callTool(30, "start_thread", map[string]any{"project": p.ID, "prompt": "check build", "model": "claude/claude-opus-5-5", "effort": "high"})
	if failed || !strings.Contains(text, `"status":"running"`) || !strings.Contains(text, "morph://code/thread/") {
		t.Fatalf("start_thread: %s", text)
	}
	children := st.ListThreads(req.MemberID, p.ID)
	if len(children) != 1 || children[0].AccessMode != req.AccessMode || children[0].Model != "claude/claude-opus-5-5" || children[0].ReasoningEffort != model.EffortHigh {
		t.Fatalf("MCP did not start requested thread: %+v", children)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if cur, err := st.GetThread(children[0].ID); err == nil && cur.Status != model.ThreadRunning {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	// list_worker_models omits virtual meta-models.
	isErr, listText := callTool(1, harness.WorkerListModelsToolName, map[string]any{})
	if isErr {
		t.Fatalf("list_worker_models failed: %s", listText)
	}
	var catalog struct {
		Models []struct {
			ID string `json:"id"`
		} `json:"models"`
	}
	if err := json.Unmarshal([]byte(listText), &catalog); err != nil {
		t.Fatalf("decode catalog: %v (%s)", err, listText)
	}
	for _, m := range catalog.Models {
		if m.ID == "auto" || m.ID == model.ModelOrchestrator {
			t.Fatalf("list_worker_models must omit virtual model %q", m.ID)
		}
	}

	// Explicit Claude model, effort override, and relative worktree workspace_path.
	isErr, out := callTool(2, harness.WorkerMCPToolName, map[string]any{
		"role":           "Implementer",
		"task":           "build it",
		"read_only":      false,
		"model":          "claude/claude-opus-5-5",
		"effort":         "high",
		"workspace_path": ".worktrees/feature-a",
	})
	if isErr || out != "worker-done:claude/claude-opus-5-5" {
		t.Fatalf("unexpected claude dispatch: isErr=%v out=%q", isErr, out)
	}
	if claudeSpy.lastEffort != model.EffortHigh || claudeSpy.lastWorkspace != wantSubWT {
		t.Fatalf("got effort=%q workspace=%q, want high and %q", claudeSpy.lastEffort, claudeSpy.lastWorkspace, wantSubWT)
	}

	// Agy model with explicit -high tier does not inherit parent xhigh when effort is omitted.
	isErr, out = callTool(3, harness.WorkerMCPToolName, map[string]any{
		"role":  "QA",
		"task":  "verify it",
		"model": "agy/gemini-4-neon-high",
	})
	if isErr || out != "worker-done:agy/gemini-4-neon-high" || agySpy.lastEffort != model.EffortHigh {
		t.Fatalf("unexpected agy tier dispatch: isErr=%v out=%q effort=%q", isErr, out, agySpy.lastEffort)
	}

	if claudeSpy.lastAccess != model.AccessDefaultPermissions || agySpy.lastAccess != model.AccessDefaultPermissions {
		t.Fatalf("writable and default workers must inherit parent access mode without escalating: %q, %q", claudeSpy.lastAccess, agySpy.lastAccess)
	}
	isErr, out = callTool(4, harness.WorkerMCPToolName, map[string]any{"task": "inspect", "model": "claude/claude-opus-5-5", "read_only": true})
	if isErr || claudeSpy.lastAccess != model.AccessPlan {
		t.Fatalf("read-only worker: %q, %s", claudeSpy.lastAccess, out)
	}
	// Bare wire ID and mixed-case provider prefix resolve cleanly.
	for i, input := range []string{"claude-opus-5-5", "Claude/claude-opus-5-5"} {
		isErr, out = callTool(10+i, harness.WorkerMCPToolName, map[string]any{
			"task":  "check",
			"model": input,
		})
		if isErr || !strings.Contains(out, "claude-opus-5-5") {
			t.Fatalf("model %q failed: isErr=%v out=%q", input, isErr, out)
		}
	}

	prevRuns := claudeSpy.runs + agySpy.runs
	for i, badArgs := range []map[string]any{
		{"task": "x", "model": "opus 5.5"},
		{"task": "x", "model": model.ModelOrchestrator},
		{"task": "x", "model": "claude/"},
		{"task": "x", "model": "claude/claude-opus-5-5", "effort": "turbo"},
		{"task": "x", "workspace_path": "../outside"},
	} {
		isErr, _ = callTool(20+i, harness.WorkerMCPToolName, badArgs)
		if !isErr {
			t.Fatalf("expected error for args %v", badArgs)
		}
	}
	if claudeSpy.runs+agySpy.runs != prevRuns {
		t.Fatalf("invalid worker calls must not invoke adapters")
	}

	firstToken := req.WorkerMCPToken
	srv.evictWorkerThreadToken(req.ThreadID)
	req2 := req
	req2.WorkerMCPToken = ""
	cleanup2 := srv.attachWorkerMCP(&req2)
	defer cleanup2()
	if req2.WorkerMCPToken == firstToken {
		t.Fatalf("expected fresh token after evictWorkerThreadToken")
	}
}
