package harness

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type stubAutoClassifier struct {
	res   AutoClassification
	err   error
	delay time.Duration
	calls int
}

func (s *stubAutoClassifier) Classify(ctx context.Context, _ AutoClassifyRequest) (AutoClassification, error) {
	s.calls++
	if s.delay > 0 {
		select {
		case <-time.After(s.delay):
		case <-ctx.Done():
			return AutoClassification{}, ctx.Err()
		}
	}
	return s.res, s.err
}

func allProvidersRunnable(model.Provider) bool { return true }

func TestSelectAutoRouteColdTiering(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

	tests := []struct {
		name       string
		prompt     string
		accessMode model.AccessMode
		wantTier   model.AutoTier
		wantProv   model.Provider
		wantEffort model.ReasoningEffort
		wantReason string
	}{
		{
			name:       "trivial greeting picks fast agy flash low",
			prompt:     "안녕",
			wantTier:   model.AutoTierFast,
			wantProv:   model.ProviderAgy,
			wantEffort: model.EffortLow,
			wantReason: "first_turn",
		},
		{
			name:       "typo fix picks fast tier",
			prompt:     "오타 고쳐줘",
			wantTier:   model.AutoTierFast,
			wantProv:   model.ProviderAgy,
			wantEffort: model.EffortLow,
			wantReason: "first_turn",
		},
		{
			name:       "plan mode forces deep design claude",
			prompt:     "로그인 흐름 정리해줘",
			accessMode: model.AccessPlan,
			wantTier:   model.AutoTierDeep,
			wantProv:   model.ProviderClaude,
			wantEffort: model.EffortHigh,
			wantReason: "plan_mode",
		},
		{
			name:       "architecture design picks deep claude fable",
			prompt:     "전체 아키텍처 설계 다시 잡자",
			wantTier:   model.AutoTierDeep,
			wantProv:   model.ProviderClaude,
			wantEffort: model.EffortHigh,
			wantReason: "first_turn",
		},
		{
			name:       "research comparison picks deep codex astra",
			prompt:     "경쟁사 기능 비교 분석 리서치 해줘",
			wantTier:   model.AutoTierDeep,
			wantProv:   model.ProviderCodex,
			wantEffort: model.EffortHigh,
			wantReason: "first_turn",
		},
		{
			name:       "stacktrace debugging picks deep claude opus",
			prompt:     "panic: runtime error: invalid memory address or nil pointer dereference\ngoroutine 1 [running]:",
			wantTier:   model.AutoTierDeep,
			wantProv:   model.ProviderClaude,
			wantEffort: model.EffortHigh,
			wantReason: "first_turn",
		},
		{
			name:       "normal feature implementation picks balanced",
			prompt:     "Add pagination support to the threads list endpoint and update handler tests",
			wantTier:   model.AutoTierBalanced,
			wantProv:   model.ProviderAgy,
			wantEffort: model.EffortMedium,
			wantReason: "first_turn",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			sel, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
				Prompt:     tc.prompt,
				AccessMode: tc.accessMode,
				Now:        now,
				CanRun:     allProvidersRunnable,
			})
			if !ok {
				t.Fatalf("expected route selection")
			}
			if sel.Decision.Tier != tc.wantTier {
				t.Fatalf("tier=%q, want %q (decision=%+v)", sel.Decision.Tier, tc.wantTier, sel.Decision)
			}
			if sel.Provider != tc.wantProv {
				t.Fatalf("provider=%q, want %q (decision=%+v)", sel.Provider, tc.wantProv, sel.Decision)
			}
			if sel.Effort != tc.wantEffort {
				t.Fatalf("effort=%q, want %q", sel.Effort, tc.wantEffort)
			}
			if sel.Decision.Reason != tc.wantReason {
				t.Fatalf("reason=%q, want %q", sel.Decision.Reason, tc.wantReason)
			}
		})
	}
}

func TestSelectAutoRouteWarmCacheStickyAndProviderAwareEffort(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

	// 1. Claude warm Deep (>=15k, within 5m): simple follow-up NEVER downgrades model, drops effort to low (cache-safe!).
	selClaude, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "응 테스트 돌려봐",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderClaude,
			PrevModel:         "claude-opus-5-5",
			PrevTier:          model.AutoTierDeep,
			PrevEffort:        model.EffortHigh,
			PrevTurnAt:        now.Add(-90 * time.Second),
			PrevContextTokens: 42_000,
		},
	})
	if !ok {
		t.Fatal("expected route")
	}
	if selClaude.Provider != model.ProviderClaude || selClaude.WireModel != "claude-opus-5-5" {
		t.Fatalf("Claude warm cache should stay on claude/claude-opus-5-5, got %s/%s", selClaude.Provider, selClaude.WireModel)
	}
	if selClaude.Effort != model.EffortLow {
		t.Fatalf("Claude warm cache should modulate effort to low, got %q", selClaude.Effort)
	}
	if !selClaude.Decision.CachePreserved || selClaude.Decision.Reason != "warm_effort_adjust" {
		t.Fatalf("unexpected Claude warm decision: %+v", selClaude.Decision)
	}

	// 2. Codex warm Balanced (>=15k, within 5m): simple follow-up stays on gpt-6.2-sol and modulates effort to low (cache-safe!).
	selCodex, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "ok commit it",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderCodex,
			PrevModel:         "gpt-6.2-sol",
			PrevTier:          model.AutoTierBalanced,
			PrevEffort:        model.EffortMedium,
			PrevTurnAt:        now.Add(-60 * time.Second),
			PrevContextTokens: 25_000,
		},
	})
	if !ok || selCodex.Provider != model.ProviderCodex || selCodex.WireModel != "gpt-6.2-sol" || selCodex.Effort != model.EffortLow || !selCodex.Decision.CachePreserved {
		t.Fatalf("unexpected Codex warm decision: %+v", selCodex)
	}

	// 3. AGY warm Balanced (>=15k, within 5m): empirically verified session/set_model busts cache on tier change,
	// so BOTH model AND effort tier must remain sticky (medium, NOT downgraded to low).
	selAgy, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "응 진행해",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderAgy,
			PrevModel:         "gemini-4-neon-medium",
			PrevTier:          model.AutoTierBalanced,
			PrevEffort:        model.EffortMedium,
			PrevTurnAt:        now.Add(-45 * time.Second),
			PrevContextTokens: 30_000,
		},
	})
	if !ok {
		t.Fatal("expected AGY route")
	}
	if selAgy.Provider != model.ProviderAgy || selAgy.WireModel != "gemini-4-neon-medium" || selAgy.Effort != model.EffortMedium {
		t.Fatalf("AGY warm cache must lock model+effort to avoid set_model cache miss, got %s/%s effort=%s",
			selAgy.Provider, selAgy.WireModel, selAgy.Effort)
	}
	if !selAgy.Decision.CachePreserved || selAgy.Decision.Reason != "warm_sticky" {
		t.Fatalf("unexpected AGY warm decision: %+v", selAgy.Decision)
	}
}

func TestSelectAutoRouteUnidirectionalEscalationAndReEvalTriggers(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

	// 1. Warm Fast -> Deep architecture escalates upward.
	esc, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "이 서비스 전체 아키텍처 설계 다시 잡자",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderAgy,
			PrevModel:         "gemini-3.8-flash-low",
			PrevTier:          model.AutoTierFast,
			PrevEffort:        model.EffortLow,
			PrevTurnAt:        now.Add(-30 * time.Second),
			PrevContextTokens: 20_000,
		},
	})
	if !ok || esc.Decision.Tier != model.AutoTierDeep || esc.Decision.Reason != "escalated" || esc.Decision.CachePreserved {
		t.Fatalf("expected warm Fast->Deep escalation, got %+v", esc)
	}

	// 2. Warm Balanced with ConsecutiveErrors >= 2 escalates to Deep.
	errEsc, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "계속 같은 오류가 나는데 다시 고쳐봐",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderAgy,
			PrevModel:         "gemini-4-neon-medium",
			PrevTier:          model.AutoTierBalanced,
			PrevEffort:        model.EffortMedium,
			PrevTurnAt:        now.Add(-30 * time.Second),
			PrevContextTokens: 30_000,
			ConsecutiveErrors: 2,
		},
	})
	if !ok || errEsc.Decision.Tier != model.AutoTierDeep || errEsc.Decision.Reason != "escalated" {
		t.Fatalf("expected error-triggered escalation to Deep, got %+v", errEsc)
	}

	// 3. TTL expired (>5m) re-evaluates to Fast for a trivial prompt even if context was large.
	ttlRes, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "오타 고쳐줘",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderClaude,
			PrevModel:         "claude-opus-5-5",
			PrevTier:          model.AutoTierDeep,
			PrevEffort:        model.EffortHigh,
			PrevTurnAt:        now.Add(-6 * time.Minute),
			PrevContextTokens: 80_000,
		},
	})
	if !ok || ttlRes.Decision.Tier != model.AutoTierFast || ttlRes.Decision.Reason != "ttl_expired" {
		t.Fatalf("expected ttl_expired re-evaluation to Fast, got %+v", ttlRes)
	}

	// 4. Compaction reset re-evaluates even within TTL.
	cmpRes, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "오타 고쳐줘",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:       model.ProviderClaude,
			PrevModel:          "claude-opus-5-5",
			PrevTier:           model.AutoTierDeep,
			PrevEffort:         model.EffortHigh,
			PrevTurnAt:         now.Add(-30 * time.Second),
			PrevContextTokens:  30_000,
			CompactedSincePrev: true,
		},
	})
	if !ok || cmpRes.Decision.Tier != model.AutoTierFast || cmpRes.Decision.Reason != "compaction_reset" {
		t.Fatalf("expected compaction_reset re-evaluation, got %+v", cmpRes)
	}

	// 5. Low context (<15k) same tier keeps previous provider sticky for cache reuse.
	sameTierLight, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "Add a unit test for the new validation helper in internal/router",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			PrevProvider:      model.ProviderClaude,
			PrevModel:         "claude-sonnet-5-5",
			PrevTier:          model.AutoTierBalanced,
			PrevEffort:        model.EffortMedium,
			PrevTurnAt:        now.Add(-45 * time.Second),
			PrevContextTokens: 6_000,
		},
	})
	if !ok || sameTierLight.Provider != model.ProviderClaude || sameTierLight.WireModel != "claude-sonnet-5-5" || !sameTierLight.Decision.CachePreserved {
		t.Fatalf("expected light same-tier turn to stay sticky on claude-sonnet-5-5, got %+v", sameTierLight)
	}
}

func TestSelectAutoRouteQuotaAndWarmScoring(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

	// AGY is normally preferred for Balanced, but when AGY remaining quota <15%, Codex takes over cleanly.
	sel, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "Implement retry backoff for the webhook sender",
		Now:    now,
		CanRun: allProvidersRunnable,
		QuotaPct: func(p model.Provider) (float64, bool) {
			switch p {
			case model.ProviderAgy:
				return 5.0, true
			case model.ProviderCodex:
				return 80.0, true
			case model.ProviderClaude:
				return 75.0, true
			default:
				return 0, false
			}
		},
	})
	if !ok || sel.Provider != model.ProviderCodex {
		t.Fatalf("expected low-quota AGY to yield to healthy Codex, got %+v", sel)
	}
}

func TestSelectAutoRouteHybridClassifierAndTimeoutFallback(t *testing.T) {
	now := time.Date(2026, 12, 10, 12, 0, 0, 0, time.UTC)

	// 1. Confident fast-path rule skips LLM classifier (0 calls).
	stub := &stubAutoClassifier{res: AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "design"}}
	sel, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "안녕",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			ServiceURL:   "https://example.invalid",
			ServiceToken: "tok",
		},
		Classifier: stub,
	})
	if !ok || stub.calls != 0 || sel.Decision.Classifier != "rule" {
		t.Fatalf("expected 0ms fast-path to skip LLM classifier, calls=%d decision=%+v", stub.calls, sel.Decision)
	}

	// 2. Ambiguous cold prompt invokes LLM classifier and honors Deep research classification.
	stubLLM := &stubAutoClassifier{res: AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "research"}}
	selLLM, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "우리 결제 파이프라인에서 어떤 PG사가 동남아 결제 승인율에 유리한지 봐줘",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			ServiceURL:   "https://example.invalid",
			ServiceToken: "tok",
		},
		Classifier: stubLLM,
	})
	if !ok || stubLLM.calls != 1 || selLLM.Decision.Classifier != "llm" || selLLM.Provider != model.ProviderCodex || selLLM.WireModel != "gpt-6.3-astra" {
		t.Fatalf("expected LLM classifier deep research -> codex/gpt-6.3-astra, calls=%d sel=%+v", stubLLM.calls, selLLM)
	}

	// 3. Slow classifier exceeding AutoClassifierTimeout falls back to Balanced rule without failing.
	slowStub := &stubAutoClassifier{
		res:   AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "design"},
		delay: AutoClassifierTimeout + 300*time.Millisecond,
	}
	start := time.Now()
	selSlow, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "결제 모듈의 정산 주기 처리 로직을 조금 다듬어줘",
		Now:    now,
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			ServiceURL:   "https://example.invalid",
			ServiceToken: "tok",
		},
		Classifier: slowStub,
	})
	elapsed := time.Since(start)
	if !ok || selSlow.Decision.Classifier != "rule" || selSlow.Decision.Tier != model.AutoTierBalanced {
		t.Fatalf("expected timeout fallback to rule Balanced, got %+v", selSlow)
	}
	if elapsed > AutoClassifierTimeout+250*time.Millisecond {
		t.Fatalf("classifier timeout exceeded hard cap: %v", elapsed)
	}
}

func TestMorphAutoClassifierHTTPAndJSONParsing(t *testing.T) {
	var seenAuth, seenPath string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuth = r.Header.Get("Authorization")
		seenPath = r.URL.Path
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]string{
			"text": "```json\n{\"tier\":\"deep\",\"effort\":\"high\",\"domain\":\"design\"}\n```",
		})
	}))
	defer srv.Close()

	c := NewMorphAutoClassifier()
	got, err := c.Classify(context.Background(), AutoClassifyRequest{
		MemberID:     "aaron",
		ThreadID:     "th-1",
		Prompt:       "시스템 구조 잡아줘",
		ServiceURL:   srv.URL,
		ServiceToken: "secret-member-token",
	})
	if err != nil {
		t.Fatalf("Classify failed: %v", err)
	}
	if seenPath != "/v1/route/aaron" || seenAuth != "Bearer secret-member-token" {
		t.Fatalf("unexpected request path=%q auth=%q", seenPath, seenAuth)
	}
	if got.Tier != model.AutoTierDeep || got.Effort != model.EffortHigh || got.Domain != "design" {
		t.Fatalf("unexpected classification: %+v", got)
	}
}

func TestResolveAutoSubagentModelAndUserExplicitEffort(t *testing.T) {
	p, w, eff := ResolveAutoSubagentModel(model.ProviderClaude, "claude-opus-5-5")
	if p != model.ProviderClaude || w != "claude-sonnet-5-5" || eff != model.EffortLow {
		t.Fatalf("expected Claude auto read-only subagent -> sonnet low, got %s/%s %s", p, w, eff)
	}
	p, w, eff = ResolveAutoSubagentModel(model.ProviderAgy, "gemini-4-neon-high")
	if p != model.ProviderAgy || !strings.Contains(w, "flash") || eff != model.EffortLow {
		t.Fatalf("expected AGY auto read-only subagent -> flash low, got %s/%s %s", p, w, eff)
	}

	// Explicit user effort high acts as floor on Auto fast turn.
	sel, ok := SelectAutoRoute(context.Background(), AutoRouteInput{
		Prompt: "오타 고쳐줘",
		CanRun: allProvidersRunnable,
		AutoContext: &AutoRouteContext{
			UserExplicitEffort: model.EffortHigh,
		},
	})
	if !ok || sel.Effort != model.EffortHigh {
		t.Fatalf("expected explicit user high effort floor, got %+v", sel)
	}

	// End-to-end NativeAdapter read-only subagent offload in Auto mode.
	var capturedWorker TurnRequest
	na := NewNativeAdapter()
	_, err := na.runSubagentTurn(context.Background(), TurnRequest{
		MemberID:        "aaron",
		ThreadID:        "th-auto-sub",
		WorkspacePath:   t.TempDir(),
		ModelID:         "auto",
		Provider:        model.ProviderAgy,
		WireModel:       "gemini-4-neon-high",
		ReasoningEffort: model.EffortHigh,
		AutoDecision: &model.AutoRoutingDecision{
			Tier:     model.AutoTierDeep,
			Provider: model.ProviderAgy,
			ModelID:  "agy/gemini-4-neon-high",
			Effort:   model.EffortHigh,
			Reason:   "first_turn",
		},
		DispatchWorker: func(_ context.Context, req TurnRequest) (*TurnResult, error) {
			capturedWorker = req
			return &TurnResult{ResponseText: "done"}, nil
		},
	}, agent.SubagentRequest{
		Role:     "Codebase Researcher",
		Task:     "Find cache control lines",
		ReadOnly: true,
	})
	if err != nil {
		t.Fatalf("runSubagentTurn failed: %v", err)
	}
	if capturedWorker.Provider != model.ProviderAgy || capturedWorker.WireModel != "gemini-3.8-flash-low" || capturedWorker.ReasoningEffort != model.EffortLow {
		t.Fatalf("expected Auto read-only subagent to offload to agy/gemini-3.8-flash-low (low), got %s/%s effort=%s",
			capturedWorker.Provider, capturedWorker.WireModel, capturedWorker.ReasoningEffort)
	}
}
