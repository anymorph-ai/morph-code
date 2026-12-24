package router

import (
	"context"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestDiscoverCustomProviderModelsContextWindow(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/models" {
			http.NotFound(w, r)
			return
		}
		if got := r.Header.Get("Authorization"); got != "" {
			t.Errorf("keyless discovery sent Authorization %q", got)
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"object":"list","data":[
			{"id":"openrouter-style","context_length":200000},
			{"id":"vllm-style","object":"model","owned_by":"vllm","max_model_len":32768},
			{"id":"both","context_length":131072,"max_model_len":65536},
			{"id":"unknown"}
		]}`))
	}))
	defer srv.Close()

	models, err := DiscoverCustomProviderModels(context.Background(), &model.CustomProvider{
		ID: "local", Protocol: model.ProtocolOpenAIChat, BaseURL: srv.URL + "/v1",
	})
	if err != nil {
		t.Fatalf("discover: %v", err)
	}
	want := map[string]int64{
		"openrouter-style": 200000,
		"vllm-style":       32768,
		"both":             131072,
		"unknown":          0,
	}
	if len(models) != len(want) {
		t.Fatalf("got %d models, want %d: %+v", len(models), len(want), models)
	}
	for _, m := range models {
		if m.ContextWindow != want[m.ID] {
			t.Errorf("%s: ContextWindow = %d, want %d", m.ID, m.ContextWindow, want[m.ID])
		}
	}
}
