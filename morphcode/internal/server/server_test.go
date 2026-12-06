package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type stubAdapter struct{}

func (stubAdapter) RunTurn(_ context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	if emit != nil {
		emit(model.StreamEvent{Type: "thinking", ThreadID: req.ThreadID, Delta: "analyzing"})
		emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: "ok: " + req.Prompt})
	}
	return &harness.TurnResult{
		ResponseText:    "ok: " + req.Prompt,
		EstimatedTokens: 250,
	}, nil
}

func (stubAdapter) Close() error { return nil }

func TestServerEndToEndProjectsThreadsExecAndProviderKeys(t *testing.T) {
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(tmp, "providers.json")); err != nil {
		t.Fatal(err)
	}
	orch := &harness.Orchestrator{
		Providers: providers,
		Adapters:  map[model.Provider]harness.Adapter{model.ProviderClaude: stubAdapter{}},
	}
	srv := New(st, providers, Options{DataRoot: tmp, APIToken: "test-secret", Orchestrator: orch})
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	doJSON := func(method, path string, body any) *http.Response {
		var buf bytes.Buffer
		if body != nil {
			_ = json.NewEncoder(&buf).Encode(body)
		}
		req, _ := http.NewRequest(method, ts.URL+path, &buf)
		req.Header.Set("Authorization", "Bearer test-secret")
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s failed: %v", method, path, err)
		}
		return resp
	}

	// 1. Unauthorized must fail closed.
	unauth, _ := http.Get(ts.URL + "/v1/code/state")
	if unauth.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 without bearer token, got %d", unauth.StatusCode)
	}
	_ = unauth.Body.Close()

	// 2. Health endpoint succeeds without auth and reports v4.0.0.
	hResp, err := http.Get(ts.URL + "/health")
	if err != nil || hResp.StatusCode != http.StatusOK {
		t.Fatalf("health failed: %v %v", hResp, err)
	}
	var health map[string]any
	_ = json.NewDecoder(hResp.Body).Decode(&health)
	_ = hResp.Body.Close()
	if health["version"] != Version {
		t.Fatalf("expected version %s, got %v", Version, health["version"])
	}

	// 3. Configure a built-in API key and verify it never leaks in GET responses.
	kResp := doJSON(http.MethodPost, "/v1/code/providers/keys", map[string]any{
		"provider": "claude",
		"apiKey":   "sk-ant-never-leak",
	})
	if kResp.StatusCode != http.StatusOK {
		t.Fatalf("set provider key status=%d", kResp.StatusCode)
	}
	var kRaw bytes.Buffer
	_, _ = kRaw.ReadFrom(kResp.Body)
	_ = kResp.Body.Close()
	if strings.Contains(kRaw.String(), "sk-ant-never-leak") {
		t.Fatalf("provider API key leaked in response: %s", kRaw.String())
	}

	// 4. Create project + thread + run turn.
	ws := t.TempDir()
	pResp := doJSON(http.MethodPost, "/v1/code/projects", map[string]any{"name": "Demo App", "workspacePath": ws})
	if pResp.StatusCode != http.StatusCreated {
		t.Fatalf("create project status=%d", pResp.StatusCode)
	}
	var pOut struct{ Project model.Project }
	_ = json.NewDecoder(pResp.Body).Decode(&pOut)
	_ = pResp.Body.Close()

	tResp := doJSON(http.MethodPost, "/v1/code/threads", map[string]any{
		"projectId": pOut.Project.ID, "title": "Build feature", "model": "claude/claude-sonnet-5-5",
	})
	if tResp.StatusCode != http.StatusCreated {
		t.Fatalf("create thread status=%d", tResp.StatusCode)
	}
	var tOut struct{ Thread model.Thread }
	_ = json.NewDecoder(tResp.Body).Decode(&tOut)
	_ = tResp.Body.Close()

	mResp := doJSON(http.MethodPost, "/v1/code/threads/"+tOut.Thread.ID+"/messages", map[string]any{
		"prompt": "ping morph code",
	})
	if mResp.StatusCode != http.StatusOK {
		t.Fatalf("send message status=%d", mResp.StatusCode)
	}
	var mOut struct {
		Reply model.Message `json:"reply"`
	}
	_ = json.NewDecoder(mResp.Body).Decode(&mOut)
	_ = mResp.Body.Close()
	if mOut.Reply.Content != "ok: ping morph code" {
		t.Fatalf("unexpected reply: %+v", mOut.Reply)
	}

	// 5. Execute workspace command.
	eResp := doJSON(http.MethodPost, "/v1/code/projects/"+pOut.Project.ID+"/exec", map[string]any{
		"command": "echo morphcode-ok",
	})
	if eResp.StatusCode != http.StatusOK {
		t.Fatalf("exec status=%d", eResp.StatusCode)
	}
	var eOut struct {
		Stdout   string `json:"stdout"`
		ExitCode int    `json:"exitCode"`
	}
	_ = json.NewDecoder(eResp.Body).Decode(&eOut)
	_ = eResp.Body.Close()
	if eOut.ExitCode != 0 || strings.TrimSpace(eOut.Stdout) != "morphcode-ok" {
		t.Fatalf("unexpected exec output: %+v", eOut)
	}
}
