package router

import (
	"context"
	"io"
	"net/http"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestTrustedRouterPresetDiscoversLargeCatalog(t *testing.T) {
	var preset model.ProviderPreset
	for _, p := range model.BuiltinCustomProviderPresets() {
		if p.ID == "trustedrouter" {
			preset = p
		} else if len(p.Headers) != 0 {
			t.Fatalf("preset %q must not gain headers: %v", p.ID, p.Headers)
		}
	}
	if preset.ID == "" {
		t.Fatal("trustedrouter preset not found")
	}

	// Trimmed from the live catalog, padded past the previous 2 MiB read limit.
	catalog := `{"data":[{"id":"anthropic/claude-sonnet-5.6","name":"Anthropic: Claude Sonnet 5.6","context_length":1000000,"description":"` +
		strings.Repeat("x", 3*1024*1024) + `"}]}`

	var seen []*http.Request
	orig := http.DefaultTransport
	http.DefaultTransport = roundTripFunc(func(r *http.Request) (*http.Response, error) {
		seen = append(seen, r)
		return &http.Response{StatusCode: http.StatusOK, Header: http.Header{}, Body: io.NopCloser(strings.NewReader(catalog)), Request: r}, nil
	})
	t.Cleanup(func() { http.DefaultTransport = orig })

	store := NewProviderStore()
	saved, err := store.Upsert(model.CustomProvider{
		ID: preset.ID, Name: preset.Name, Protocol: preset.Protocol, BaseURL: preset.BaseURL,
		APIKey: "test-key", Headers: preset.Headers, Models: preset.DefaultModels, Enabled: true,
	}, false)
	if err != nil {
		t.Fatalf("upsert: %v", err)
	}
	models, err := DiscoverCustomProviderModels(context.Background(), saved)
	if err != nil {
		t.Fatalf("discover: %v", err)
	}
	if len(models) != 1 || models[0].ID != "anthropic/claude-sonnet-5.6" || models[0].ContextWindow != 1_000_000 {
		t.Fatalf("unexpected models: %+v", models)
	}
	if len(seen) != 1 || seen[0].URL.String() != "https://api.trustedrouter.com/v1/models" {
		t.Fatalf("unexpected requests: %v", seen)
	}
	if got := seen[0].Header.Get("Authorization"); got != "Bearer test-key" {
		t.Fatalf("Authorization=%q", got)
	}
	if got := seen[0].Header.Get("X-Title"); got != "Morph Code" {
		t.Fatalf("X-Title=%q", got)
	}

	cp, wire, ok := store.MatchModel("trustedrouter/z-ai/glm-5.3")
	if !ok || cp.ID != "trustedrouter" || wire != "z-ai/glm-5.3" {
		t.Fatalf("MatchModel: provider=%+v wire=%q ok=%v", cp, wire, ok)
	}
}
