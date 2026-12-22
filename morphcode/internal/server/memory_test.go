package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func newTestMemoryServer(t *testing.T) (*Server, *store.Store, string) {
	t.Helper()
	dataRoot := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.db"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })
	pool := router.NewProviderStore()

	srv := New(st, pool, Options{
		DataRoot:     dataRoot,
		ProxyBaseURL: "http://127.0.0.1:4411",
		APIToken:     "test-token",
		HostRuntime:  "local-mac-bridge",
		LocalOnly:    true,
	})
	t.Cleanup(func() {
		if srv.memoryMgr != nil {
			srv.memoryMgr.Close()
		}
	})
	return srv, st, dataRoot
}

func doJSONReq(t *testing.T, h http.Handler, method, path string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatal(err)
		}
	}
	req := httptest.NewRequest(method, "http://127.0.0.1:4411"+path, &buf)
	req.RemoteAddr = "127.0.0.1:54321"
	req.Header.Set("Content-Type", "application/json")
	if _, hasAuth := headers["Authorization"]; !hasAuth {
		req.Header.Set("Authorization", "Bearer test-token")
	}
	req.Header.Set("X-Morph-Member", "aaron")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestMemoryHTTPAPIAndMCPReadOnlySeparationAndCitations(t *testing.T) {
	srv, st, _ := newTestMemoryServer(t)
	h := srv.Handler()

	// 1. Default config has Enabled=false (opt-in)
	rec := doJSONReq(t, h, http.MethodGet, "/v1/code/memory/config", nil, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET config status=%d body=%s", rec.Code, rec.Body.String())
	}
	var cfg memory.Config
	if err := json.Unmarshal(rec.Body.Bytes(), &cfg); err != nil {
		t.Fatal(err)
	}
	if cfg.Enabled {
		t.Fatalf("expected default Enabled=false (opt-in)")
	}

	// Enable memory via PUT /v1/code/memory/config
	cfg.Enabled = true
	rec = doJSONReq(t, h, http.MethodPut, "/v1/code/memory/config", cfg, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("PUT config status=%d body=%s", rec.Code, rec.Body.String())
	}

	// 2. Create a project and thread, verify PATCH /v1/code/threads/{id} updates memoryMode
	ws := t.TempDir()
	proj, err := st.CreateProject(model.Project{Name: "demo", MemberID: "aaron", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "Demo"})
	if err != nil {
		t.Fatal(err)
	}
	rec = doJSONReq(t, h, http.MethodPatch, "/v1/code/threads/"+th.ID, map[string]any{"memoryMode": "read_only"}, nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("PATCH thread memoryMode status=%d body=%s", rec.Code, rec.Body.String())
	}
	updatedTh, _ := st.GetThread(th.ID)
	if updatedTh.MemoryMode != "read_only" {
		t.Fatalf("expected memoryMode=read_only, got %q", updatedTh.MemoryMode)
	}
	// Reset back to inherit for RW MCP test
	_ = doJSONReq(t, h, http.MethodPatch, "/v1/code/threads/"+th.ID, map[string]any{"memoryMode": "inherit"}, nil)
	updatedTh, _ = st.GetThread(th.ID)

	// 3. Create manual memory item via HTTP API
	rec = doJSONReq(t, h, http.MethodPost, "/v1/code/memory/items", map[string]any{
		"scope":   "global",
		"kind":    "preference",
		"title":   "간결한 보고체",
		"content": "한국어 답변은 항상 ~습니다 체로 간결하게 씁니다.",
	}, nil)
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST item status=%d body=%s", rec.Code, rec.Body.String())
	}
	var created memory.MemoryItem
	_ = json.Unmarshal(rec.Body.Bytes(), &created)

	// 4. Attach memory to turn: freezes MemorySnapshot and issues mm1_* loopback MCP token
	turnReq := harness.TurnRequest{
		MemberID:      "aaron",
		ProjectID:     proj.ID,
		WorkspacePath: ws,
		ThreadID:      th.ID,
		AccessMode:    model.AccessFullAccess,
	}
	cleanup := srv.attachMemoryForTurn(&updatedTh, &turnReq)
	defer cleanup()

	if !strings.HasPrefix(turnReq.MemoryMCPToken, "mm1_") || turnReq.MemoryMCPURL == "" {
		t.Fatalf("expected mm1_ token & URL, got url=%q tok=%q", turnReq.MemoryMCPURL, turnReq.MemoryMCPToken)
	}
	if !strings.Contains(turnReq.MemorySummaryPrompt, "<morph_memory") || !strings.Contains(turnReq.MemorySummaryPrompt, "간결한 보고체") {
		t.Fatalf("expected <morph_memory> snapshot with saved item, got: %s", turnReq.MemorySummaryPrompt)
	}
	if !turnReq.DisableCodexNativeMemory {
		t.Fatalf("expected DisableCodexNativeMemory=true by default when enabled")
	}

	// Verify session-fixed snapshot stays frozen on turn 2 even after a new item is added (prompt cache preservation)
	_ = doJSONReq(t, h, http.MethodPost, "/v1/code/memory/items", map[string]any{
		"scope":   "global",
		"kind":    "fact",
		"title":   "새 항목",
		"content": "세션 도중 추가된 기억입니다.",
	}, nil)
	turnReq2 := harness.TurnRequest{MemberID: "aaron", ProjectID: proj.ID, WorkspacePath: ws, ThreadID: th.ID}
	cleanup2 := srv.attachMemoryForTurn(&updatedTh, &turnReq2)
	defer cleanup2()
	if turnReq2.MemorySummaryPrompt != turnReq.MemorySummaryPrompt {
		t.Fatalf("expected frozen session snapshot to preserve prompt cache")
	}

	// 5. Call loopback `morph-memory` MCP tools/list (RW -> 5 tools, RO header -> 3 tools)
	mcpHeaders := map[string]string{"Authorization": "Bearer " + turnReq.MemoryMCPToken}
	listRW := doJSONReq(t, h, http.MethodPost, harness.MemoryMCPPath, map[string]any{
		"jsonrpc": "2.0", "id": 1, "method": "tools/list",
	}, mcpHeaders)
	if listRW.Code != http.StatusOK || !strings.Contains(listRW.Body.String(), "memory_save") || !strings.Contains(listRW.Body.String(), "memory_forget") {
		t.Fatalf("expected 5 RW memory MCP tools, got code=%d body=%s", listRW.Code, listRW.Body.String())
	}

	roHeaders := map[string]string{
		"Authorization":               "Bearer " + turnReq.MemoryMCPToken,
		harness.MemoryMCPReadOnlyHeader: "1",
	}
	listRO := doJSONReq(t, h, http.MethodPost, harness.MemoryMCPPath, map[string]any{
		"jsonrpc": "2.0", "id": 2, "method": "tools/list",
	}, roHeaders)
	if listRO.Code != http.StatusOK || strings.Contains(listRO.Body.String(), "memory_save") || strings.Contains(listRO.Body.String(), "memory_forget") || strings.Contains(listRO.Body.String(), "memory_propose_shared") {
		t.Fatalf("read-only subagent must NOT see write memory tools: %s", listRO.Body.String())
	}
	callSaveRO := doJSONReq(t, h, http.MethodPost, harness.MemoryMCPPath, map[string]any{
		"jsonrpc": "2.0", "id": 3, "method": "tools/call",
		"params": map[string]any{"name": "memory_save", "arguments": map[string]any{"title": "x", "content": "y"}},
	}, roHeaders)
	if !strings.Contains(callSaveRO.Body.String(), `"isError":true`) {
		t.Fatalf("expected read-only memory_save call rejected: %s", callSaveRO.Body.String())
	}

	// 6. Call memory_search via MCP -> bumps usage_count citation feedback!
	searchCall := doJSONReq(t, h, http.MethodPost, harness.MemoryMCPPath, map[string]any{
		"jsonrpc": "2.0", "id": 4, "method": "tools/call",
		"params": map[string]any{"name": "memory_search", "arguments": map[string]any{"query": "보고체"}},
	}, mcpHeaders)
	if searchCall.Code != http.StatusOK || !strings.Contains(searchCall.Body.String(), created.ID) {
		t.Fatalf("expected memory_search hit for %s, got: %s", created.ID, searchCall.Body.String())
	}
	memStore, _ := srv.memoryMgr.StoreFor("aaron")
	reloaded, _ := memStore.GetItem(created.ID)
	if reloaded.UsageCount < 1 || reloaded.LastUsedAt == nil {
		t.Fatalf("expected citation usage_count >= 1 after memory_search, got %+v", reloaded)
	}

	// 7. Reset clears everything cleanly
	resetRec := doJSONReq(t, h, http.MethodPost, "/v1/code/memory/reset", nil, nil)
	if resetRec.Code != http.StatusOK {
		t.Fatalf("POST reset status=%d body=%s", resetRec.Code, resetRec.Body.String())
	}
	statusRec := doJSONReq(t, h, http.MethodGet, "/v1/code/memory/status", nil, nil)
	var stOut memory.Status
	_ = json.Unmarshal(statusRec.Body.Bytes(), &stOut)
	if stOut.TotalItems != 0 {
		t.Fatalf("expected 0 items after reset, got %d", stOut.TotalItems)
	}
}
