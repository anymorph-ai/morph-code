package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func TestDynamicCustomProviderCRUDDiscoverAndRunTurn(t *testing.T) {
	// Mock OpenAI-compatible external provider (e.g. OpenRouter / Groq / Ollama).
	var seenAuth, seenModel string
	extProvider := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuth = r.Header.Get("Authorization")
		switch r.URL.Path {
		case "/v1/models":
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"data":[{"id":"qwen3-coder","name":"Qwen3 Coder","context_length":262144}]}`))
		case "/v1/chat/completions":
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			seenModel, _ = body["model"].(string)
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, "data: {\"id\":\"c1\",\"model\":\"qwen3-coder\",\"choices\":[{\"delta\":{\"content\":\"Custom provider works!\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5,\"total_tokens\":15}}\n\n")
			fmt.Fprint(w, "data: [DONE]\n\n")
		default:
			http.NotFound(w, r)
		}
	}))
	defer extProvider.Close()

	dataDir := t.TempDir()
	st, err := store.NewStore(dataDir + "/state.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()

	srv := New(st, router.NewProviderStore(), Options{
		DataRoot: dataDir,
		APIToken: "test-token",
	})
	httpSrv := httptest.NewServer(srv.Handler())
	defer httpSrv.Close()

	doJSON := func(method, path string, body any) (int, []byte) {
		var rdr *bytes.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		} else {
			rdr = bytes.NewReader(nil)
		}
		req, _ := http.NewRequest(method, httpSrv.URL+path, rdr)
		req.Header.Set("Authorization", "Bearer test-token")
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-Morph-Member", "local")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", method, path, err)
		}
		defer resp.Body.Close()
		var out bytes.Buffer
		_, _ = out.ReadFrom(resp.Body)
		return resp.StatusCode, out.Bytes()
	}

	// 1. Register a brand-new custom provider with auto-discovery.
	code, raw := doJSON(http.MethodPost, "/v1/code/providers", map[string]any{
		"id":             "openrouter",
		"name":           "OpenRouter",
		"protocol":       "openai_chat",
		"baseUrl":        extProvider.URL + "/v1",
		"apiKey":         "sk-or-secret-key",
		"discoverModels": true,
	})
	if code != http.StatusOK {
		t.Fatalf("upsert provider HTTP %d: %s", code, string(raw))
	}
	if strings.Contains(string(raw), "sk-or-secret-key") {
		t.Fatalf("API key must NEVER leak in HTTP response: %s", string(raw))
	}

	// 2. Verify GET /v1/code/models immediately includes openrouter/qwen3-coder.
	code, raw = doJSON(http.MethodGet, "/v1/code/models", nil)
	if code != http.StatusOK || !strings.Contains(string(raw), `"openrouter/qwen3-coder"`) {
		t.Fatalf("expected custom model in /v1/code/models: %d %s", code, string(raw))
	}

	// 3. Create project + thread on openrouter/qwen3-coder and execute a real turn!
	ws := t.TempDir()
	code, raw = doJSON(http.MethodPost, "/v1/code/projects", map[string]any{
		"name": "p1", "workspacePath": ws, "defaultTarget": "cloud", "defaultModel": "openrouter/qwen3-coder",
	})
	if code != http.StatusOK && code != http.StatusCreated {
		t.Fatalf("create project %d: %s", code, string(raw))
	}
	var projEnv struct {
		Project struct{ ID string } `json:"project"`
	}
	_ = json.Unmarshal(raw, &projEnv)

	code, raw = doJSON(http.MethodPost, "/v1/code/threads", map[string]any{
		"projectId": projEnv.Project.ID, "title": "custom", "model": "openrouter/qwen3-coder", "accessMode": "full_access",
	})
	var thEnv struct {
		Thread struct{ ID string } `json:"thread"`
	}
	_ = json.Unmarshal(raw, &thEnv)

	code, raw = doJSON(http.MethodPost, "/v1/code/threads/"+thEnv.Thread.ID+"/messages", map[string]any{
		"prompt": "say hi",
	})
	if code != http.StatusOK || !strings.Contains(string(raw), "Custom provider works!") {
		t.Fatalf("custom provider turn failed (%d): %s", code, string(raw))
	}
	if seenAuth != "Bearer sk-or-secret-key" || seenModel != "qwen3-coder" {
		t.Fatalf("unexpected upstream request: auth=%q model=%q", seenAuth, seenModel)
	}

	// 4. Delete custom provider cleanly.
	code, _ = doJSON(http.MethodDelete, "/v1/code/providers/openrouter", nil)
	if code != http.StatusOK {
		t.Fatalf("delete provider failed: %d", code)
	}
}

func TestProviderHarnessConfigGetPutAndValidation(t *testing.T) {
	dataDir := t.TempDir()
	st, err := store.NewStore(dataDir + "/state.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()
	srv := New(st, router.NewProviderStore(), Options{
		ListenAddr: "127.0.0.1:0",
		DataRoot:   dataDir,
		APIToken:   "test-token",
	})

	doJSON := func(method, path string, body any) (int, map[string]any) {
		var rdr io.Reader
		if body != nil {
			b, _ := json.Marshal(body)
			rdr = bytes.NewReader(b)
		}
		req := httptest.NewRequest(method, path, rdr)
		req.Header.Set("Authorization", "Bearer test-token")
		req.Header.Set("X-Morph-Member", "local")
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, req)
		var out map[string]any
		_ = json.Unmarshal(rec.Body.Bytes(), &out)
		return rec.Code, out
	}

	// 1. Default GET returns claude/codex="morphcode", default orchestratorModel, and nativeCliAvailable.
	code, out := doJSON(http.MethodGet, "/v1/code/harness/config", nil)
	if code != http.StatusOK {
		t.Fatalf("GET harness/config failed (%d): %v", code, out)
	}
	cfg, _ := out["config"].(map[string]any)
	ph, _ := cfg["providerHarnesses"].(map[string]any)
	if ph["claude"] != "morphcode" || ph["codex"] != "morphcode" {
		t.Fatalf("unexpected default providerHarnesses: %#v", ph)
	}
	wh, _ := cfg["workerHarnesses"].(map[string]any)
	if wh["claude"] != "morphcode" || wh["codex"] != "morphcode" {
		t.Fatalf("unexpected default workerHarnesses: %#v", wh)
	}
	if cfg["orchestratorModel"] != model.DefaultOrchestratorModel {
		t.Fatalf("unexpected default orchestratorModel: %#v", cfg["orchestratorModel"])
	}
	if _, hasAvail := cfg["nativeCliAvailable"].(map[string]any); !hasAvail {
		t.Fatalf("expected nativeCliAvailable map in config, got %#v", cfg)
	}

	// 2. Partial PUT updates only the requested provider and orchestrator settings while preserving others.
	code, out = doJSON(http.MethodPut, "/v1/code/harness/config", map[string]any{
		"providerHarnesses":  map[string]string{"claude": "native"},
		"orchestratorModel":  "codex/gpt-6.2-sol",
		"workerDefaultModel": "claude/claude-sonnet-5-5",
		"workerEffort":       "high",
	})
	if code != http.StatusOK {
		t.Fatalf("PUT harness/config failed (%d): %v", code, out)
	}
	cfg, _ = out["config"].(map[string]any)
	ph, _ = cfg["providerHarnesses"].(map[string]any)
	if ph["claude"] != "native" || ph["codex"] != "morphcode" {
		t.Fatalf("expected claude=native, codex=morphcode, got %#v", ph)
	}
	if cfg["orchestratorModel"] != "codex/gpt-6.2-sol" || cfg["workerDefaultModel"] != "claude/claude-sonnet-5-5" || cfg["workerEffort"] != "high" {
		t.Fatalf("unexpected orchestrator config: %#v", cfg)
	}

	// 2b. /v1/code/models lists the selectable "orchestrator" model reflecting the configured backing model.
	code, mOut := doJSON(http.MethodGet, "/v1/code/models", nil)
	if code != http.StatusOK {
		t.Fatalf("GET /v1/code/models failed (%d): %v", code, mOut)
	}
	modelsRaw, _ := mOut["models"].([]any)
	foundOrch := false
	for _, item := range modelsRaw {
		m, _ := item.(map[string]any)
		if m["id"] == model.ModelOrchestrator {
			foundOrch = true
			if detail, _ := m["detail"].(string); !strings.Contains(detail, "GPT-6.2 Sol") {
				t.Fatalf("expected orchestrator model detail to mention GPT-6.2 Sol, got %q", detail)
			}
		}
	}
	if !foundOrch {
		t.Fatalf("expected selectable orchestrator model in /v1/code/models")
	}

	// 3. Invalid engine or provider is rejected cleanly with 400.
	for _, bad := range []map[string]any{
		{"providerHarnesses": map[string]string{"claude": "bogus"}},
		{"providerHarnesses": map[string]string{"unknown": "native"}},
		{"orchestratorModel": "orchestrator"},
		{"workerDefaultModel": "orchestrator"},
		{"workerEffort": "turbo"},
	} {
		code, _ = doJSON(http.MethodPut, "/v1/code/harness/config", bad)
		if code != http.StatusBadRequest {
			t.Fatalf("expected 400 for %v, got %d", bad, code)
		}
	}
}
