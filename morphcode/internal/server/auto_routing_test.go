package server_test

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/server"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type recordingAutoAdapter struct {
	mu          sync.Mutex
	calls       []harness.TurnRequest
	contextSize int64
	failNext    bool
}

func (a *recordingAutoAdapter) RunTurn(_ context.Context, req harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
	a.mu.Lock()
	a.calls = append(a.calls, req)
	ctxTok := a.contextSize
	fail := a.failNext
	a.mu.Unlock()
	if fail {
		return nil, context.DeadlineExceeded
	}
	return &harness.TurnResult{
		ResponseText:  "ok:" + req.WireModel + ":" + string(req.ReasoningEffort),
		Provider:      req.Provider,
		ActualModelID: string(req.Provider) + "/" + req.WireModel,
		Usage: &model.TokenUsage{
			InputTokens:     1000,
			OutputTokens:    50,
			CacheReadTokens: max(ctxTok-1000, 0),
			ContextTokens:   ctxTok,
			ContextWindow:   200_000,
		},
	}, nil
}

func (a *recordingAutoAdapter) Close() error { return nil }

func TestServerAutoRoutingPreservesWarmCacheAndRecordsMetadata(t *testing.T) {
	dataDir := t.TempDir()
	st, err := store.NewStore(dataDir + "/state.json")
	if err != nil {
		t.Fatalf("open store: %v", err)
	}

	pool := router.NewProviderStore()

	claudeAd := &recordingAutoAdapter{contextSize: 32_000}
	codexAd := &recordingAutoAdapter{contextSize: 32_000}
	agyAd := &recordingAutoAdapter{contextSize: 32_000}
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderClaude: claudeAd,
			model.ProviderCodex:  codexAd,
			model.ProviderAgy:    agyAd,
		},
	}

	srv := server.New(st, pool, server.Options{
		DataRoot:     dataDir,
		APIToken:     "test-tok",
		Orchestrator: orch,
		LocalOnly:    true,
	})
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	doJSON := func(method, path string, body any) map[string]any {
		raw, _ := json.Marshal(body)
		req, _ := http.NewRequest(method, ts.URL+path, bytes.NewReader(raw))
		req.Header.Set("Authorization", "Bearer test-tok")
		req.Header.Set("X-Morph-Member", "aaron")
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s failed: %v", method, path, err)
		}
		defer resp.Body.Close()
		var out map[string]any
		_ = json.NewDecoder(resp.Body).Decode(&out)
		if resp.StatusCode >= 400 {
			t.Fatalf("%s %s HTTP %d: %v", method, path, resp.StatusCode, out)
		}
		return out
	}

	proj := doJSON(http.MethodPost, "/v1/code/projects", map[string]any{"name": "auto-test", "workspacePath": t.TempDir()})
	projID := proj["project"].(map[string]any)["id"].(string)
	thResp := doJSON(http.MethodPost, "/v1/code/threads", map[string]any{"projectId": projID, "model": "auto"})
	threadID := thResp["thread"].(map[string]any)["id"].(string)

	waitIdle := func() model.Thread {
		deadline := time.Now().Add(5 * time.Second)
		for time.Now().Before(deadline) {
			th, getErr := st.GetThread(threadID)
			if getErr == nil && th.Status != model.ThreadRunning {
				return th
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("thread did not settle")
		return model.Thread{}
	}

	// Turn 1: Architecture design prompt -> Deep Claude Fable (high).
	doJSON(http.MethodPost, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt": "전체 시스템 아키텍처 설계해줘",
		"model":  "auto",
	})
	th1 := waitIdle()
	if th1.LastAutoProvider != model.ProviderClaude || th1.LastAutoModel != "claude-fable-5-2" || th1.LastAutoTier != model.AutoTierDeep || th1.LastAutoEffort != model.EffortHigh {
		t.Fatalf("unexpected Turn 1 thread auto state: %+v", th1)
	}

	// Turn 2: Simple follow-up while warm (32k context, <5m TTL) -> MUST stay sticky on Claude Fable,
	// modulate effort to low (cache-safe!), and NOT inject a provider-switch delta summary.
	doJSON(http.MethodPost, "/v1/code/threads/"+threadID+"/messages", map[string]any{
		"prompt": "응 테스트 돌려봐",
		"model":  "auto",
	})
	th2 := waitIdle()
	if th2.LastAutoProvider != model.ProviderClaude || th2.LastAutoModel != "claude-fable-5-2" || th2.LastAutoEffort != model.EffortLow {
		t.Fatalf("Turn 2 should stay sticky on claude-fable-5-2 with effort=low, got %+v", th2)
	}

	claudeAd.mu.Lock()
	if len(claudeAd.calls) != 2 {
		t.Fatalf("expected 2 Claude calls (0 AGY/Codex hops), got claude=%d agy=%d codex=%d", len(claudeAd.calls), len(agyAd.calls), len(codexAd.calls))
	}
	t2Call := claudeAd.calls[1]
	claudeAd.mu.Unlock()
	if strings.Contains(t2Call.Prompt, "다른 모델에서 진행된 대화 요약") || strings.Contains(t2Call.Prompt, "another model") {
		t.Fatalf("expected no bogus provider-switch delta on sticky Auto turn, got prompt=%q", t2Call.Prompt)
	}

	msgs := st.ListMessages(threadID)
	var lastAssistant model.Message
	for _, m := range msgs {
		if m.Role == "assistant" {
			lastAssistant = m
		}
	}
	if lastAssistant.AutoDecision == nil || !lastAssistant.AutoDecision.CachePreserved || lastAssistant.AutoDecision.Reason != "warm_effort_adjust" {
		t.Fatalf("expected Turn 2 assistant message to record warm_effort_adjust with CachePreserved=true, got %+v", lastAssistant.AutoDecision)
	}
}
