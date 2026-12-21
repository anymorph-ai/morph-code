package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func swarmMCPCall(t *testing.T, srv *Server, token, method string, params any) map[string]any {
	t.Helper()
	payload := map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  method,
		"params":  params,
	}
	raw, err := json.Marshal(payload)
	if err != nil {
		t.Fatalf("marshal mcp payload: %v", err)
	}
	req := httptest.NewRequest(http.MethodPost, harness.SwarmMCPPath, bytes.NewReader(raw))
	req.RemoteAddr = "127.0.0.1:54321"
	req.Header.Set("Content-Type", "application/json")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for %s, got %d: %s", method, rec.Code, rec.Body.String())
	}
	var out map[string]any
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode mcp response: %v", err)
	}
	return out
}

func TestSwarmLifecycleAndMCP(t *testing.T) {
	st, err := store.NewStore(t.TempDir() + "/morph.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	spy := &spyWorkerAdapter{}
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderClaude: spy,
			model.ProviderCodex:  spy,
		},
		NativeCLIAdapters: map[model.Provider]harness.Adapter{
			model.ProviderClaude: spy,
			model.ProviderCodex:  spy,
		},
	}
	srv := New(st, pool, Options{
		DataRoot:     t.TempDir(),
		ProxyBaseURL: "http://127.0.0.1:4411",
		Orchestrator: orch,
	})

	proj, err := srv.store.CreateProject(model.Project{
		MemberID:      "default",
		Name:          "swarm-proj",
		WorkspacePath: t.TempDir(),
	})
	if err != nil {
		t.Fatalf("create project: %v", err)
	}
	coord, err := srv.store.CreateThread(model.Thread{
		ProjectID: proj.ID,
		MemberID:  "default",
		Title:     "Swarm Coordinator",
		Model:     "claude/claude-sonnet-5-5",
	})
	if err != nil {
		t.Fatalf("create thread: %v", err)
	}

	// Ordinary turn without /swarm should not attach swarm MCP.
	ordinaryReq := harness.TurnRequest{ThreadID: coord.ID}
	cleanupOrdinary := srv.attachSwarmForTurn(&coord, &ordinaryReq, false)
	defer cleanupOrdinary()
	if ordinaryReq.SwarmMCPURL != "" || ordinaryReq.SwarmMCPToken != "" {
		t.Fatalf("did not expect swarm MCP on ordinary turn")
	}

	// Turn with /swarm attaches loopback MCP token.
	swarmReq := harness.TurnRequest{ThreadID: coord.ID}
	cleanupSwarm := srv.attachSwarmForTurn(&coord, &swarmReq, true)
	defer cleanupSwarm()
	if swarmReq.SwarmMCPURL == "" || !strings.HasPrefix(swarmReq.SwarmMCPToken, "ms1_") {
		t.Fatalf("expected swarm MCP URL and ms1_ token, got url=%q tok=%q", swarmReq.SwarmMCPURL, swarmReq.SwarmMCPToken)
	}

	// Coordinator tools/list exposes full coordinator toolset.
	listResp := swarmMCPCall(t, srv, swarmReq.SwarmMCPToken, "tools/list", map[string]any{})
	resObj := listResp["result"].(map[string]any)
	tools := resObj["tools"].([]any)
	if len(tools) < 7 {
		t.Fatalf("expected >=7 coordinator swarm tools, got %d", len(tools))
	}

	// Set title & goal.
	_ = swarmMCPCall(t, srv, swarmReq.SwarmMCPToken, "tools/call", map[string]any{
		"name": "swarm_title",
		"arguments": map[string]any{
			"title": "병렬 리팩터링",
			"goal":  "백엔드와 프론트엔드 병렬 구현",
		},
	})

	// Spawn a worker with a different model (harness-agnostic pinning).
	addResp := swarmMCPCall(t, srv, swarmReq.SwarmMCPToken, "tools/call", map[string]any{
		"name": "swarm_add",
		"arguments": map[string]any{
			"name":      "backend",
			"brief":     "API 엔드포인트 점검",
			"workspace": "inherit",
			"model":     "codex/gpt-6.2-sol",
		},
	})
	addRes := addResp["result"].(map[string]any)
	if isErr, _ := addRes["isError"].(bool); isErr {
		t.Fatalf("swarm_add failed: %v", addRes)
	}

	// Wait for worker completion.
	waitResp := swarmMCPCall(t, srv, swarmReq.SwarmMCPToken, "tools/call", map[string]any{
		"name": "swarm_wait",
		"arguments": map[string]any{
			"timeout_seconds": 10,
		},
	})
	waitRes := waitResp["result"].(map[string]any)
	if isErr, _ := waitRes["isError"].(bool); isErr {
		t.Fatalf("swarm_wait failed: %v", waitRes)
	}

	// Verify REST GET /v1/code/threads/{id}/swarm reflects title, worker, model, and board messages.
	httpReq := httptest.NewRequest(http.MethodGet, "/v1/code/threads/"+coord.ID+"/swarm", nil)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, httpReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET swarm expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var restResp struct {
		Swarm *SwarmState `json:"swarm"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &restResp); err != nil {
		t.Fatalf("decode REST swarm: %v", err)
	}
	if restResp.Swarm == nil || restResp.Swarm.Title != "병렬 리팩터링" {
		t.Fatalf("unexpected REST swarm: %+v", restResp.Swarm)
	}
	if len(restResp.Swarm.Workers) != 1 || restResp.Swarm.Workers[0].Name != "backend" {
		t.Fatalf("expected 1 backend worker, got %+v", restResp.Swarm.Workers)
	}
	worker := restResp.Swarm.Workers[0]
	if worker.Model != "codex/gpt-6.2-sol" {
		t.Fatalf("expected pinned model codex/gpt-6.2-sol, got %q", worker.Model)
	}
	if worker.Status == swarmStatusWorking {
		t.Fatalf("expected worker to finish waiting, still working")
	}

	// Worker thread gets worker-scoped MCP (board + status only, cannot call swarm_add).
	workerThread, err := srv.store.GetThread(worker.ThreadID)
	if err != nil {
		t.Fatalf("get worker thread: %v", err)
	}
	workerTurnReq := harness.TurnRequest{ThreadID: workerThread.ID}
	cleanupW := srv.attachSwarmForTurn(&workerThread, &workerTurnReq, false)
	defer cleanupW()
	if workerTurnReq.SwarmMCPToken == "" {
		t.Fatalf("expected worker thread to automatically attach swarm MCP")
	}
	wList := swarmMCPCall(t, srv, workerTurnReq.SwarmMCPToken, "tools/list", map[string]any{})
	wTools := wList["result"].(map[string]any)["tools"].([]any)
	if len(wTools) != 3 {
		t.Fatalf("expected 3 worker tools (status, board_read, board_post), got %d", len(wTools))
	}
	denied := swarmMCPCall(t, srv, workerTurnReq.SwarmMCPToken, "tools/call", map[string]any{
		"name":      "swarm_add",
		"arguments": map[string]any{"name": "nested", "brief": "nope"},
	})
	if isErr, _ := denied["result"].(map[string]any)["isError"].(bool); !isErr {
		t.Fatalf("expected worker swarm_add to be rejected")
	}

	// Posting @backend on the board wakes the waiting worker.
	postResp := swarmMCPCall(t, srv, swarmReq.SwarmMCPToken, "tools/call", map[string]any{
		"name":      "swarm_board_post",
		"arguments": map[string]any{"body": "@backend 테스트 케이스도 하나 추가해줘"},
	})
	postRes := postResp["result"].(map[string]any)
	if isErr, _ := postRes["isError"].(bool); isErr {
		t.Fatalf("swarm_board_post failed: %v", postRes)
	}
	// Wait briefly for the woken turn to finish.
	_, _ = srv.waitSwarmWorkers(t.Context(), coord.ID, []string{"backend"}, 5*time.Second)

	// Kill worker via REST endpoint.
	killReq := httptest.NewRequest(http.MethodPost, "/v1/code/threads/"+coord.ID+"/swarm/workers/backend/kill", bytes.NewBufferString(`{}`))
	killRec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(killRec, killReq)
	if killRec.Code != http.StatusOK {
		t.Fatalf("POST kill expected 200, got %d: %s", killRec.Code, killRec.Body.String())
	}
	afterKill := srv.getSwarmSnapshot(coord.ID)
	if afterKill.Workers[0].Status != swarmStatusKilled {
		t.Fatalf("expected worker status killed, got %q", afterKill.Workers[0].Status)
	}
}
