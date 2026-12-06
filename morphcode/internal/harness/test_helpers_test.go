package harness

import (
	"context"
	"os"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

func writeScript(t *testing.T, path, content string) {
	t.Helper()
	if err := os.WriteFile(path, []byte(content), 0o755); err != nil {
		t.Fatalf("write script %s: %v", path, err)
	}
}

func readLog(t *testing.T, path string) string {
	t.Helper()
	raw, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read log %s: %v", path, err)
	}
	return string(raw)
}

func TestOpenSourceCLIConfigHasNoProxyHijacking(t *testing.T) {
	claudeEnv := BuildClaudeEnv("", "local", "th-1", []string{"PATH=/usr/bin", "MORPHCODE_API_TOKEN=secret"})
	for _, entry := range claudeEnv {
		if strings.HasPrefix(entry, "ANTHROPIC_BASE_URL=") || strings.HasPrefix(entry, "MORPHCODE_API_TOKEN=") {
			t.Fatalf("unexpected env var in direct Claude CLI env: %s", entry)
		}
	}
	codexEnv := BuildCodexEnv("", "local", "th-1", []string{"PATH=/usr/bin", "MORPHCODE_BRIDGE_TOKEN=secret"})
	for _, entry := range codexEnv {
		if strings.HasPrefix(entry, "OPENAI_BASE_URL=") || strings.HasPrefix(entry, "MORPHCODE_BRIDGE_TOKEN=") {
			t.Fatalf("unexpected env var in direct Codex CLI env: %s", entry)
		}
	}
	args := CodexAppServerArgs()
	if len(args) != 1 || args[0] != "app-server" {
		t.Fatalf("expected clean codex app-server args, got %v", args)
	}
}

type stubHarnessAdapter struct {
	got TurnRequest
}

func (s *stubHarnessAdapter) RunTurn(_ context.Context, req TurnRequest, _ EmitFunc) (*TurnResult, error) {
	s.got = req
	return &TurnResult{ResponseText: "ok:" + req.WireModel}, nil
}

func (s *stubHarnessAdapter) Close() error { return nil }

func TestOrchestratorDispatchesDirectProviderConfig(t *testing.T) {
	providers := router.NewProviderStore()
	if err := providers.SetAPIKey(model.ProviderClaude, "sk-ant-local-test"); err != nil {
		t.Fatal(err)
	}
	stub := &stubHarnessAdapter{}
	orch := &Orchestrator{
		Providers: providers,
		Adapters:  map[model.Provider]Adapter{model.ProviderClaude: stub},
	}
	res, err := orch.Dispatch(context.Background(), TurnRequest{
		MemberID: "local",
		ThreadID: "th-direct",
		ModelID:  "claude/claude-sonnet-5-5",
		Prompt:   "hello",
	}, nil)
	if err != nil {
		t.Fatalf("Dispatch failed: %v", err)
	}
	if res.ResponseText != "ok:claude-sonnet-5-5" {
		t.Fatalf("unexpected result: %+v", res)
	}
	if stub.got.APIKey != "sk-ant-local-test" || stub.got.BaseURL != "https://api.anthropic.com" {
		t.Fatalf("expected direct official Anthropic endpoint, got base=%q key=%q", stub.got.BaseURL, stub.got.APIKey)
	}
}
