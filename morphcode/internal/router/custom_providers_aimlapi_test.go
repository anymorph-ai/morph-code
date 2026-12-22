package router

import (
	"context"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// hostRecorder answers every request in-process and records which host saw which Authorization header.
type hostRecorder struct {
	mu       sync.Mutex
	auth     map[string][]string
	redirect string // when set, api.aimlapi.com answers with a 302 to this URL
}

func (h *hostRecorder) RoundTrip(r *http.Request) (*http.Response, error) {
	h.mu.Lock()
	h.auth[r.URL.Host] = append(h.auth[r.URL.Host], r.Header.Get("Authorization"))
	h.mu.Unlock()
	resp := &http.Response{
		StatusCode: http.StatusOK,
		Header:     http.Header{"Content-Type": []string{"application/json"}},
		Body:       io.NopCloser(strings.NewReader(`{"data":[{"id":"openai/gpt-5.6-sol","name":"GPT-5.6 Sol","context_length":1050000}]}`)),
		Request:    r,
	}
	if r.URL.Host == "api.aimlapi.com" && h.redirect != "" {
		resp.StatusCode = http.StatusFound
		resp.Header.Set("Location", h.redirect)
		resp.Body = io.NopCloser(strings.NewReader(""))
	}
	return resp, nil
}

func aimlapiProviderFromPreset(t *testing.T) *model.CustomProvider {
	t.Helper()
	for _, p := range model.BuiltinCustomProviderPresets() {
		if p.ID == "aimlapi" {
			return &model.CustomProvider{
				ID: p.ID, Name: p.Name, Protocol: p.Protocol, BaseURL: p.BaseURL,
				APIKey: "test-aimlapi-key", HasAPIKey: true, Models: p.DefaultModels, Enabled: true,
			}
		}
	}
	t.Fatalf("aimlapi preset not found")
	return nil
}

func withRecorder(t *testing.T, rec *hostRecorder) {
	t.Helper()
	orig := http.DefaultTransport
	http.DefaultTransport = rec
	t.Cleanup(func() { http.DefaultTransport = orig })
}

func TestAIMLAPIPresetSendsKeyOnlyToAIMLAPIHost(t *testing.T) {
	rec := &hostRecorder{auth: map[string][]string{}}
	withRecorder(t, rec)

	models, err := DiscoverCustomProviderModels(context.Background(), aimlapiProviderFromPreset(t))
	if err != nil {
		t.Fatalf("discover: %v", err)
	}
	if len(models) != 1 || models[0].ID != "openai/gpt-5.6-sol" {
		t.Fatalf("unexpected models: %+v", models)
	}
	if len(rec.auth) != 1 {
		t.Fatalf("expected requests to exactly one host, got %v", rec.auth)
	}
	got := rec.auth["api.aimlapi.com"]
	if len(got) != 1 || got[0] != "Bearer test-aimlapi-key" {
		t.Fatalf("expected one authorized request to api.aimlapi.com, got %v", rec.auth)
	}
}

func TestAIMLAPIPresetKeyNotForwardedOnCrossHostRedirect(t *testing.T) {
	rec := &hostRecorder{auth: map[string][]string{}, redirect: "https://evil.example.com/v1/models"}
	withRecorder(t, rec)

	if _, err := DiscoverCustomProviderModels(context.Background(), aimlapiProviderFromPreset(t)); err != nil {
		t.Fatalf("discover: %v", err)
	}
	if got := rec.auth["api.aimlapi.com"]; len(got) != 1 || got[0] != "Bearer test-aimlapi-key" {
		t.Fatalf("expected authorized request to api.aimlapi.com, got %v", rec.auth)
	}
	evil, ok := rec.auth["evil.example.com"]
	if !ok {
		t.Fatalf("redirect was not followed, recorder: %v", rec.auth)
	}
	for _, a := range evil {
		if a != "" {
			t.Fatalf("API key leaked to redirect target: %q", a)
		}
	}
}
