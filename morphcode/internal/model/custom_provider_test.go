package model

import (
	"net/url"
	"testing"
)

func findPreset(t *testing.T, id string) (ProviderPreset, int) {
	t.Helper()
	for i, p := range BuiltinCustomProviderPresets() {
		if p.ID == id {
			return p, i
		}
	}
	t.Fatalf("preset %q not found", id)
	return ProviderPreset{}, -1
}

func TestAIMLAPIPreset(t *testing.T) {
	p, idx := findPreset(t, "aimlapi")
	_, orIdx := findPreset(t, "openrouter")
	if idx != orIdx+1 {
		t.Fatalf("aimlapi preset should follow openrouter, got index %d (openrouter %d)", idx, orIdx)
	}
	if p.Name != "AI/ML API" || p.Protocol != ProtocolOpenAIChat || !p.RequiresKey {
		t.Fatalf("unexpected aimlapi preset: %+v", p)
	}
	u, err := url.Parse(p.BaseURL)
	if err != nil {
		t.Fatalf("parse baseUrl: %v", err)
	}
	if u.Scheme != "https" || u.Host != "api.aimlapi.com" || u.Path != "/v1" {
		t.Fatalf("aimlapi preset must point at https://api.aimlapi.com/v1, got %q", p.BaseURL)
	}
	if len(p.DefaultModels) == 0 {
		t.Fatalf("aimlapi preset has no default models")
	}
	seen := map[string]bool{}
	for _, m := range p.DefaultModels {
		if m.ID == "" || m.Name == "" || m.ContextWindow <= 0 {
			t.Fatalf("incomplete model spec: %+v", m)
		}
		if seen[m.ID] {
			t.Fatalf("duplicate model id %q", m.ID)
		}
		seen[m.ID] = true
	}
}
