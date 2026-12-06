package router

import (
	"os"
	"path/filepath"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestResolveModelProvider(t *testing.T) {
	cases := []struct {
		modelID  string
		prompt   string
		provider model.Provider
		wire     string
	}{
		{"claude/claude-opus-5-5", "", model.ProviderClaude, "claude-opus-5-5"},
		{"claude-sonnet-4-5", "", model.ProviderClaude, "claude-sonnet-4-5"},
		{"codex/gpt-6.2-sol", "", model.ProviderCodex, "gpt-6.2-sol"},
		{"gpt-5.4", "", model.ProviderCodex, "gpt-5.4"},
		{"deepseek/deepseek-chat", "", model.ProviderDeepSeek, "deepseek-chat"},
		{"deepseek-reasoner", "", model.ProviderDeepSeek, "deepseek-reasoner"},
		{"openrouter/anthropic/claude-sonnet-4", "", model.Provider("openrouter"), "anthropic/claude-sonnet-4"},
		{"orchestrator", "", model.ProviderOrchestrator, ""},
		{"auto", "아키텍처 설계", model.ProviderClaude, "claude-fable-5-2"},
		{"auto", "research tradeoffs", model.ProviderCodex, "gpt-6.2-astra"},
		{"auto", "fix typo", model.ProviderClaude, "claude-sonnet-5-5"},
	}
	for _, tc := range cases {
		p, w := ResolveModelProvider(tc.modelID, tc.prompt)
		if p != tc.provider || w != tc.wire {
			t.Errorf("ResolveModelProvider(%q, %q) = (%q, %q), want (%q, %q)",
				tc.modelID, tc.prompt, p, w, tc.provider, tc.wire)
		}
	}
}

func TestProviderStorePersistenceAndEnvFallback(t *testing.T) {
	dir := t.TempDir()
	storePath := filepath.Join(dir, "providers.json")

	t.Setenv("ANTHROPIC_API_KEY", "env-anthropic-key")
	t.Setenv("OPENAI_API_KEY", "")
	t.Setenv("DEEPSEEK_API_KEY", "")

	ps := NewProviderStore()
	if err := ps.AttachStore(storePath); err != nil {
		t.Fatalf("attach store: %v", err)
	}
	if got := ps.APIKey(model.ProviderClaude); got != "env-anthropic-key" {
		t.Fatalf("expected env fallback key, got %q", got)
	}
	if err := ps.SetAPIKey(model.ProviderDeepSeek, "ds-local-key"); err != nil {
		t.Fatalf("set api key: %v", err)
	}
	if _, err := ps.Upsert(model.CustomProvider{
		ID:       "ollama",
		Name:     "Ollama",
		Protocol: model.ProtocolOpenAIChat,
		BaseURL:  "http://127.0.0.1:11434/v1",
		Enabled:  true,
		Models:   []model.CustomModelSpec{{ID: "qwen2.5-coder:32b"}},
	}, true); err != nil {
		t.Fatalf("upsert custom provider: %v", err)
	}

	info, err := os.Stat(storePath)
	if err != nil {
		t.Fatalf("stat providers.json: %v", err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", info.Mode().Perm())
	}

	reloaded := NewProviderStore()
	if err := reloaded.AttachStore(storePath); err != nil {
		t.Fatalf("reload store: %v", err)
	}
	if got := reloaded.APIKey(model.ProviderDeepSeek); got != "ds-local-key" {
		t.Fatalf("expected persisted deepseek key, got %q", got)
	}
	ep, err := reloaded.ResolveEndpoint(model.ProviderDeepSeek, "")
	if err != nil {
		t.Fatalf("resolve deepseek endpoint: %v", err)
	}
	if ep.BaseURL != "https://api.deepseek.com/v1" || ep.APIKey != "ds-local-key" {
		t.Fatalf("unexpected endpoint: %+v", ep)
	}
	cp, wire, ok := reloaded.MatchModel("ollama/qwen2.5-coder:32b")
	if !ok || cp.ID != "ollama" || wire != "qwen2.5-coder:32b" {
		t.Fatalf("expected custom match, got ok=%v cp=%+v wire=%q", ok, cp, wire)
	}
}
