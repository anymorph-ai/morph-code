package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	// AutoWarmContextTokens is the context threshold above which preserving an existing warm prompt cache
	// outweighs switching to a cheaper or different model.
	AutoWarmContextTokens int64 = 15_000
	// AutoCacheTTL is the window during which a provider's ephemeral prompt cache is treated as warm.
	AutoCacheTTL = 5 * time.Minute
	// AutoClassifierTimeout caps the latency of the lightweight LLM fallback classifier so Auto routing
	// never noticeably stalls turn start.
	AutoClassifierTimeout = 450 * time.Millisecond
	// autoQuotaLowThresholdPct deprioritizes providers whose best eligible account is close to exhaustion.
	autoQuotaLowThresholdPct = 15.0
	// autoClassifierMaxPromptRunes bounds how much of a user prompt is sent to the lightweight classifier.
	autoClassifierMaxPromptRunes = 1600
)

// AutoRouteContext carries thread-level history needed by the Pareto Auto router to protect warm prompt caches
// and decide when to modulate effort vs escalate.
type AutoRouteContext struct {
	PrevProvider       model.Provider
	PrevModel          string
	PrevTier           model.AutoTier
	PrevEffort         model.ReasoningEffort
	PrevTurnAt         time.Time
	PrevContextTokens  int64
	CompactedSincePrev bool
	ConsecutiveErrors  int
	// UserExplicitEffort is non-empty when the member deliberately picked an effort other than the default.
	UserExplicitEffort model.ReasoningEffort
	ServiceURL         string
	ServiceToken       string
}

// AutoClassification is the semantic difficulty/domain output of the 2-stage classifier.
type AutoClassification struct {
	Tier   model.AutoTier
	Effort model.ReasoningEffort
	Domain string // coding, design, research, chat
}

// AutoClassifyRequest is passed to AutoClassifier for ambiguous cold/re-evaluation turns.
type AutoClassifyRequest struct {
	MemberID     string
	ThreadID     string
	Prompt       string
	ImagesCount  int
	AccessMode   model.AccessMode
	ServiceURL   string
	ServiceToken string
}

// AutoClassifier classifies ambiguous user requests via a lightweight, zero-quota-cost model.
type AutoClassifier interface {
	Classify(ctx context.Context, req AutoClassifyRequest) (AutoClassification, error)
}

// AutoRouteInput bundles all inputs for one pure Auto routing decision.
type AutoRouteInput struct {
	MemberID    string
	ThreadID    string
	Prompt      string
	ImagesCount int
	AccessMode  model.AccessMode
	AutoContext *AutoRouteContext
	Now         time.Time
	CanRun      func(model.Provider) bool
	QuotaPct    func(model.Provider) (float64, bool)
	IsWarm      func(model.Provider) bool
	Classifier  AutoClassifier
}

// AutoRouteSelection is the resolved concrete execution target plus observability metadata.
type AutoRouteSelection struct {
	Provider  model.Provider
	WireModel string
	Effort    model.ReasoningEffort
	Decision  model.AutoRoutingDecision
}

// ProviderSupportsCacheSafeEffort reports whether changing reasoning effort mid-session preserves
// the provider's prompt cache prefix.
// Empirically verified via TestLiveCachePreservation*:
//   - Claude 5.x (adaptive thinking + output_config.effort): ~100% cache read across low<->high.
//   - Codex GPT-6.2 (RoleConfigUpdate + pinned root effort): ~98-99% cache read across low<->high.
//   - Antigravity (session/set_model swaps tier-suffixed model ID): 0% cache read on tier change.
func ProviderSupportsCacheSafeEffort(p model.Provider) bool {
	return p == model.ProviderClaude || p == model.ProviderCodex
}

func isAutoModelID(modelID string) bool {
	trimmed := strings.TrimSpace(strings.ToLower(modelID))
	return trimmed == "" || trimmed == "auto" || trimmed == "combo/auto"
}

func tierRank(t model.AutoTier) int {
	switch t {
	case model.AutoTierFast:
		return 1
	case model.AutoTierBalanced:
		return 2
	case model.AutoTierDeep:
		return 3
	default:
		return 2
	}
}

func inferTierFromWireModel(wireModel string) model.AutoTier {
	low := strings.ToLower(strings.TrimSpace(wireModel))
	switch {
	case strings.Contains(low, "flash") || strings.Contains(low, "haiku") || strings.Contains(low, "mini"):
		return model.AutoTierFast
	case strings.Contains(low, "opus") || strings.Contains(low, "fable") || strings.Contains(low, "astra") ||
		strings.Contains(low, "neon-high") || strings.Contains(low, "neon-xhigh"):
		return model.AutoTierDeep
	default:
		return model.AutoTierBalanced
	}
}

type autoCandidate struct {
	Provider  model.Provider
	WireModel string
	BaseScore int
}

func candidatesForTierDomain(tier model.AutoTier, domain string) []autoCandidate {
	switch tier {
	case model.AutoTierFast:
		return []autoCandidate{
			{Provider: model.ProviderAgy, WireModel: "gemini-3.8-flash-low", BaseScore: 100},
			{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5", BaseScore: 90},
			{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol", BaseScore: 86},
			{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-ultrafast", BaseScore: 30},
		}
	case model.AutoTierDeep:
		switch domain {
		case "research":
			return []autoCandidate{
				{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra", BaseScore: 100},
				{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5", BaseScore: 92},
				{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-high", BaseScore: 86},
				{Provider: model.ProviderClaude, WireModel: "claude-fable-5-2", BaseScore: 84},
				{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", BaseScore: 20},
			}
		case "design":
			return []autoCandidate{
				{Provider: model.ProviderClaude, WireModel: "claude-fable-5-2", BaseScore: 100},
				{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5", BaseScore: 94},
				{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-high", BaseScore: 86},
				{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra", BaseScore: 84},
				{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", BaseScore: 20},
			}
		default: // coding / debugging
			return []autoCandidate{
				{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5", BaseScore: 100},
				{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol", BaseScore: 92},
				{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-high", BaseScore: 88},
				{Provider: model.ProviderClaude, WireModel: "claude-fable-5-2", BaseScore: 82},
				{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", BaseScore: 20},
			}
		}
	default: // Balanced
		return []autoCandidate{
			{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-medium", BaseScore: 100},
			{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol", BaseScore: 92},
			{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5", BaseScore: 90},
			{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", BaseScore: 25},
		}
	}
}

func defaultEffortForTier(tier model.AutoTier) model.ReasoningEffort {
	switch tier {
	case model.AutoTierFast:
		return model.EffortLow
	case model.AutoTierDeep:
		return model.EffortHigh
	default:
		return model.EffortMedium
	}
}

func applyUserEffortPreference(chosen, explicit model.ReasoningEffort, accessMode model.AccessMode) model.ReasoningEffort {
	if !chosen.Valid() {
		chosen = model.EffortMedium
	}
	if !explicit.Valid() {
		return chosen
	}
	// Plan mode always needs at least high reasoning.
	if accessMode == model.AccessPlan && effortRank(explicit) < effortRank(model.EffortHigh) {
		return chosen
	}
	// If the user explicitly selected high/xhigh/max, treat it as a floor.
	if effortRank(explicit) >= effortRank(model.EffortHigh) {
		if effortRank(explicit) > effortRank(chosen) {
			return explicit
		}
		return chosen
	}
	// If the user explicitly selected low, cap effort at low so fast preference is respected.
	if explicit == model.EffortLow {
		return model.EffortLow
	}
	return chosen
}

func effortRank(e model.ReasoningEffort) int {
	switch e {
	case model.EffortLow:
		return 1
	case model.EffortMedium:
		return 2
	case model.EffortHigh:
		return 3
	case model.EffortXHigh:
		return 4
	case model.EffortMax:
		return 5
	default:
		return 2
	}
}

// SelectAutoRoute runs the Pareto Auto router:
//  1. 0ms deterministic fast-path + optional 450ms lightweight LLM classifier for ambiguous cold turns.
//  2. Cache-first sticky policy (lock model on warm >=15k context within 5m TTL, forbid downgrade,
//     allow unidirectional escalation, modulate effort only on cache-safe providers Claude/Codex).
//  3. Quota- and warm-worker-aware 3-tier model selection across runnable providers.
func SelectAutoRoute(ctx context.Context, in AutoRouteInput) (AutoRouteSelection, bool) {
	now := in.Now
	if now.IsZero() {
		now = time.Now()
	}
	canRun := in.CanRun
	if canRun == nil {
		canRun = func(model.Provider) bool { return true }
	}

	ac := in.AutoContext
	var prevProvider model.Provider
	var prevModel string
	var prevTier model.AutoTier
	var prevEffort model.ReasoningEffort
	var prevTurnAt time.Time
	var prevContext int64
	var compacted bool
	var consecutiveErrs int
	var explicitEffort model.ReasoningEffort
	if ac != nil {
		prevProvider = ac.PrevProvider
		prevModel = strings.TrimSpace(ac.PrevModel)
		prevTier = ac.PrevTier
		if prevTier == "" && prevModel != "" {
			prevTier = inferTierFromWireModel(prevModel)
		}
		prevEffort = ac.PrevEffort
		prevTurnAt = ac.PrevTurnAt
		prevContext = ac.PrevContextTokens
		compacted = ac.CompactedSincePrev
		consecutiveErrs = ac.ConsecutiveErrors
		explicitEffort = ac.UserExplicitEffort
	}

	hasPrev := prevProvider != "" && prevModel != "" && canRun(prevProvider)
	withinTTL := hasPrev && !prevTurnAt.IsZero() && now.Sub(prevTurnAt) <= AutoCacheTTL
	isWarmHeavy := hasPrev && withinTTL && !compacted && prevContext >= AutoWarmContextTokens
	isWarmLight := hasPrev && withinTTL && !compacted && prevContext < AutoWarmContextTokens

	// Stage 1: Classify request need (0ms rule fast-path, then optional 450ms LLM fallback).
	classified, confident := classifyAutoRule(in.Prompt, in.ImagesCount, in.AccessMode, hasPrev && withinTTL && !compacted)
	classifierUsed := "rule"
	var classifierMs int64

	if !confident && in.Classifier != nil && ac != nil && strings.TrimSpace(ac.ServiceURL) != "" && strings.TrimSpace(ac.ServiceToken) != "" {
		cCtx, cancel := context.WithTimeout(ctx, AutoClassifierTimeout)
		start := time.Now()
		llmRes, err := in.Classifier.Classify(cCtx, AutoClassifyRequest{
			MemberID:     in.MemberID,
			ThreadID:     in.ThreadID,
			Prompt:       in.Prompt,
			ImagesCount:  in.ImagesCount,
			AccessMode:   in.AccessMode,
			ServiceURL:   ac.ServiceURL,
			ServiceToken: ac.ServiceToken,
		})
		classifierMs = time.Since(start).Milliseconds()
		cancel()
		if err == nil && llmRes.Tier != "" {
			classified = llmRes
			if !classified.Effort.Valid() {
				classified.Effort = defaultEffortForTier(classified.Tier)
			}
			if classified.Domain == "" {
				classified.Domain = "coding"
			}
			classifierUsed = "llm"
		}
	}

	if consecutiveErrs >= 2 && tierRank(classified.Tier) < tierRank(model.AutoTierDeep) {
		classified.Tier = model.AutoTierDeep
		classified.Effort = model.EffortHigh
	}
	targetEffort := applyUserEffortPreference(classified.Effort, explicitEffort, in.AccessMode)

	// Stage 2A: Warm heavy cache (>=15k tokens within TTL, no compaction).
	if isWarmHeavy {
		escalate := false
		if prevTier == model.AutoTierFast && tierRank(classified.Tier) > tierRank(model.AutoTierFast) {
			escalate = true
		} else if prevTier == model.AutoTierBalanced && classified.Tier == model.AutoTierDeep &&
			(in.AccessMode == model.AccessPlan || classified.Domain == "design" || classified.Domain == "research" || consecutiveErrs >= 2) {
			escalate = true
		}

		if !escalate {
			finalEffort, reason := stickyEffortForWarmProvider(prevProvider, prevEffort, targetEffort, explicitEffort)
			return AutoRouteSelection{
				Provider:  prevProvider,
				WireModel: prevModel,
				Effort:    finalEffort,
				Decision: model.AutoRoutingDecision{
					Tier:           prevTier,
					Domain:         classified.Domain,
					Provider:       prevProvider,
					ModelID:        formatAutoModelID(prevProvider, prevModel),
					Effort:         finalEffort,
					Reason:         reason,
					Classifier:     classifierUsed,
					ClassifierMs:   classifierMs,
					CachePreserved: true,
				},
			}, true
		}
	}

	// Stage 2B: Warm light cache (<15k tokens within TTL, same tier) — stay sticky to preserve prefix cache.
	if isWarmLight && classified.Tier == prevTier {
		finalEffort, reason := stickyEffortForWarmProvider(prevProvider, prevEffort, targetEffort, explicitEffort)
		return AutoRouteSelection{
			Provider:  prevProvider,
			WireModel: prevModel,
			Effort:    finalEffort,
			Decision: model.AutoRoutingDecision{
				Tier:           prevTier,
				Domain:         classified.Domain,
				Provider:       prevProvider,
				ModelID:        formatAutoModelID(prevProvider, prevModel),
				Effort:         finalEffort,
				Reason:         reason,
				Classifier:     classifierUsed,
				ClassifierMs:   classifierMs,
				CachePreserved: true,
			},
		}, true
	}

	// Stage 3: Cold / first turn / TTL expired / compaction reset / low-context tier switch / escalation.
	chosen, ok := pickBestCandidate(classified.Tier, classified.Domain, prevProvider, canRun, in.QuotaPct, in.IsWarm, now)
	if !ok {
		return AutoRouteSelection{}, false
	}

	reason := "first_turn"
	switch {
	case isWarmHeavy:
		reason = "escalated"
	case hasPrev && compacted:
		reason = "compaction_reset"
	case hasPrev && !withinTTL:
		reason = "ttl_expired"
	case hasPrev && tierRank(classified.Tier) > tierRank(prevTier):
		reason = "escalated"
	case hasPrev:
		reason = "low_context"
	case in.AccessMode == model.AccessPlan:
		reason = "plan_mode"
	}

	cachePreserved := false
	if hasPrev && withinTTL && !compacted && chosen.Provider == prevProvider && strings.EqualFold(chosen.WireModel, prevModel) {
		if ProviderSupportsCacheSafeEffort(chosen.Provider) || targetEffort == prevEffort || !prevEffort.Valid() {
			cachePreserved = true
		}
	}

	return AutoRouteSelection{
		Provider:  chosen.Provider,
		WireModel: chosen.WireModel,
		Effort:    targetEffort,
		Decision: model.AutoRoutingDecision{
			Tier:           classified.Tier,
			Domain:         classified.Domain,
			Provider:       chosen.Provider,
			ModelID:        formatAutoModelID(chosen.Provider, chosen.WireModel),
			Effort:         targetEffort,
			Reason:         reason,
			Classifier:     classifierUsed,
			ClassifierMs:   classifierMs,
			CachePreserved: cachePreserved,
		},
	}, true
}

func stickyEffortForWarmProvider(prevProvider model.Provider, prevEffort, targetEffort, explicitEffort model.ReasoningEffort) (model.ReasoningEffort, string) {
	if !prevEffort.Valid() {
		prevEffort = targetEffort
	}
	if ProviderSupportsCacheSafeEffort(prevProvider) {
		if targetEffort != prevEffort {
			return targetEffort, "warm_effort_adjust"
		}
		return prevEffort, "warm_sticky"
	}
	// Providers like AGY swap model IDs when changing effort tiers (verified to bust prefix cache).
	// Keep effort sticky unless the user explicitly overrode effort on this turn.
	if explicitEffort.Valid() && explicitEffort != prevEffort {
		return explicitEffort, "warm_effort_adjust"
	}
	return prevEffort, "warm_sticky"
}

func pickBestCandidate(
	tier model.AutoTier,
	domain string,
	prevProvider model.Provider,
	canRun func(model.Provider) bool,
	quotaPct func(model.Provider) (float64, bool),
	isWarm func(model.Provider) bool,
	_ time.Time,
) (autoCandidate, bool) {
	candidates := candidatesForTierDomain(tier, domain)
	bestIdx := -1
	bestScore := -1_000_000

	for i, c := range candidates {
		if !canRun(c.Provider) {
			continue
		}
		score := c.BaseScore
		if quotaPct != nil {
			if rem, known := quotaPct(c.Provider); known {
				switch {
				case rem < autoQuotaLowThresholdPct:
					score -= 40
				case rem >= 50:
					score += 6
				}
			}
		}
		if isWarm != nil && isWarm(c.Provider) {
			score += 5
		}
		if prevProvider != "" && c.Provider == prevProvider {
			score += 4
		}
		if score > bestScore {
			bestScore = score
			bestIdx = i
		}
	}
	if bestIdx >= 0 {
		return candidates[bestIdx], true
	}

	// Cross-tier fallback if every provider in the chosen tier is unavailable.
	fallbackOrder := []autoCandidate{
		{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-medium"},
		{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
		{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol"},
		{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco"},
	}
	for _, fb := range fallbackOrder {
		if canRun(fb.Provider) {
			return fb, true
		}
	}
	return autoCandidate{}, false
}

func formatAutoModelID(provider model.Provider, wireModel string) string {
	w := strings.TrimSpace(wireModel)
	if w == "" {
		return string(provider)
	}
	if strings.Contains(w, "/") {
		return w
	}
	return string(provider) + "/" + w
}

// classifyAutoRule runs the 0ms deterministic fast-path classifier.
// Returns confident=true when the request cleanly matches a deterministic rule without needing an LLM call.
func classifyAutoRule(prompt string, imagesCount int, accessMode model.AccessMode, hasWarmSession bool) (AutoClassification, bool) {
	trimmed := strings.TrimSpace(prompt)
	lower := strings.ToLower(trimmed)
	runeLen := utf8.RuneCountInString(trimmed)
	hasCodeFence := strings.Contains(trimmed, "```")
	hasStackTrace := containsAny(lower,
		"goroutine ", "panic:", "traceback (most recent", "stack trace", "segmentation fault",
		"fatal error:", "nullpointerexception", "typeerror:", "syntaxerror:", "at 0x",
	)

	// 1. Plan mode always maps to Deep design.
	if accessMode == model.AccessPlan {
		return AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "design"}, true
	}

	// 2. Strong Deep domain cues (design/architecture, deep research/comparison, hard debugging).
	hasResearchCue := containsAny(lower,
		"리서치", "심층 분석", "비교 분석", "벤치마크", "트레이드오프", "파레토",
		"deep research", "research ", "benchmark", "trade-off", "tradeoff", "compare ", "comparison",
		"조사해", "비교해", "분석해",
	)
	hasDesignCue := containsAny(lower,
		"아키텍처", "설계", "기획", "구조 잡", "구조 설계", "마이그레이션 계획", "리팩터링 계획", "리팩토링 계획",
		"architecture", "system design", "design doc", "rfc", "migration plan", "redesign",
	)
	hasHardDebugCue := hasStackTrace || containsAny(lower,
		"원인 분석", "근본 원인", "레이스 컨디션", "데드락", "메모리 누수", "크래시 원인", "디버깅해",
		"root cause", "race condition", "deadlock", "memory leak", "heisenbug", "flaky test", "investigate why",
	)
	if hasDesignCue {
		return AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "design"}, true
	}
	if hasResearchCue {
		return AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "research"}, true
	}
	if hasHardDebugCue {
		return AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "coding"}, true
	}

	// 3. Very long multi-part requests with code/logs default to Deep.
	if runeLen >= 1200 && (hasCodeFence || strings.Count(trimmed, "\n") >= 20) {
		return AutoClassification{Tier: model.AutoTierDeep, Effort: model.EffortHigh, Domain: "coding"}, true
	}

	// 4. Warm-session short continuation follow-ups ("응 진행해", "테스트 돌려봐", "커밋해줘", "ok").
	if hasWarmSession && imagesCount == 0 && !hasCodeFence && runeLen <= 160 {
		if isShortFollowUp(lower, runeLen) {
			return AutoClassification{Tier: model.AutoTierFast, Effort: model.EffortLow, Domain: "coding"}, true
		}
	}

	// 5. Trivial Fast requests (greetings, one-line lookups, typos, rename, lint, format, translate).
	if imagesCount == 0 && !hasCodeFence && runeLen <= 120 {
		if isTrivialFastPrompt(lower, runeLen) {
			domain := "chat"
			if containsAny(lower, "오타", "typo", "lint", "format", "rename", "이름 바꾸", "커밋", "commit", "git ", "status", "diff", "번역", "translate") {
				domain = "coding"
			}
			return AutoClassification{Tier: model.AutoTierFast, Effort: model.EffortLow, Domain: domain}, true
		}
	}

	// 6. Image attachments without explicit Deep signals → Balanced.
	if imagesCount > 0 {
		return AutoClassification{Tier: model.AutoTierBalanced, Effort: model.EffortMedium, Domain: "coding"}, true
	}

	// Ambiguous request: allow lightweight LLM classifier if configured, else default to Balanced.
	return AutoClassification{Tier: model.AutoTierBalanced, Effort: model.EffortMedium, Domain: "coding"}, false
}

func isShortFollowUp(lower string, runeLen int) bool {
	if runeLen <= 24 {
		return true
	}
	return containsAny(lower,
		"진행해", "계속해", "적용해", "커밋", "푸시", "배포", "머지", "테스트 돌려", "빌드해", "확인해줘",
		"고쳐줘", "수정해줘", "다시 해", "좋아", "오케이", "ㅇㅇ", "ㄱㄱ",
		"go ahead", "proceed", "continue", "looks good", "lgtm", "run tests", "commit", "push", "merge", "deploy", "ship it",
	)
}

func isTrivialFastPrompt(lower string, runeLen int) bool {
	if runeLen <= 14 {
		return true
	}
	return containsAny(lower,
		"안녕", "ㅎㅇ", "반가워", "고마워", "감사", "hello", "hi ", "hey", "thanks", "thank you",
		"오타", "typo", "lint", "포맷", "format", "prettier", "gofmt", "rename", "이름 바꾸",
		"번역해", "영어로", "한국어로", "translate", "요약해줘", "한 줄로", "git status", "git diff", "git log",
		"무슨 뜻", "뭐야?", "what is ", "what does ", "how do i ", "설명해줘",
	)
}

func containsAny(s string, needles ...string) bool {
	for _, n := range needles {
		if strings.Contains(s, n) {
			return true
		}
	}
	return false
}

// ResolveAutoSubagentModel picks a fast, tool-capable model and low effort for read-only subagents
// spawned inside an Auto-routed turn so exploration and summarization stay fast and cheap without
// polluting the parent thread's context or spending Deep-tier tokens.
func ResolveAutoSubagentModel(parentProvider model.Provider, parentWire string) (model.Provider, string, model.ReasoningEffort) {
	switch parentProvider {
	case model.ProviderClaude:
		return model.ProviderClaude, "claude-sonnet-5-5", model.EffortLow
	case model.ProviderCodex:
		return model.ProviderCodex, "gpt-6.2-sol", model.EffortLow
	case model.ProviderAgy:
		return model.ProviderAgy, "gemini-3.8-flash-low", model.EffortLow
	case model.ProviderDeepSeek:
		return model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", model.EffortLow
	default:
		return parentProvider, parentWire, model.EffortLow
	}
}

const autoClassifierInstructions = `Classify a coding/assistant user request into JSON with exactly 3 keys:
- "tier": "fast" (simple Q&A, greetings, typo/rename/lint, short lookup, simple summary), "balanced" (normal coding, feature implementation, writing tests, single-module edits), or "deep" (architecture/system design, multi-file refactor, complex debugging/root-cause analysis, deep research/trade-off comparison).
- "effort": "low", "medium", or "high".
- "domain": "coding", "design", "research", or "chat".
Reply with valid compact JSON only, no markdown or explanation.`

// MorphAutoClassifier calls Morph's lightweight server route (`POST /v1/route/<member>`, Azure GPT-6 Luna)
// with zero member subscription quota cost and a strict timeout.
type MorphAutoClassifier struct {
	Client *http.Client
}

func NewMorphAutoClassifier() *MorphAutoClassifier {
	return &MorphAutoClassifier{Client: &http.Client{Timeout: 2 * time.Second}}
}

func (c *MorphAutoClassifier) Classify(ctx context.Context, req AutoClassifyRequest) (AutoClassification, error) {
	base := strings.TrimRight(strings.TrimSpace(req.ServiceURL), "/")
	token := strings.TrimSpace(req.ServiceToken)
	if base == "" || token == "" {
		return AutoClassification{}, errors.New("auto classifier: missing Morph service credentials")
	}
	prompt := strings.TrimSpace(req.Prompt)
	if prompt == "" {
		return AutoClassification{}, errors.New("auto classifier: empty prompt")
	}
	if runes := []rune(prompt); len(runes) > autoClassifierMaxPromptRunes {
		prompt = string(runes[:autoClassifierMaxPromptRunes])
	}
	payload, err := json.Marshal(map[string]string{
		"instructions": autoClassifierInstructions,
		"request":      prompt,
	})
	if err != nil {
		return AutoClassification{}, err
	}
	member := url.PathEscape(strings.ToLower(strings.TrimSpace(req.MemberID)))
	if member == "" {
		member = "default"
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, base+"/v1/route/"+member, bytes.NewReader(payload))
	if err != nil {
		return AutoClassification{}, err
	}
	httpReq.Header.Set("Authorization", "Bearer "+token)
	httpReq.Header.Set("Content-Type", "application/json")
	client := c.Client
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(httpReq)
	if err != nil {
		return AutoClassification{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return AutoClassification{}, fmt.Errorf("auto classifier: HTTP %d: %s", resp.StatusCode, strings.TrimSpace(string(body)))
	}
	var out struct {
		Text string `json:"text"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4096)).Decode(&out); err != nil {
		return AutoClassification{}, err
	}
	return parseAutoClassificationJSON(out.Text)
}

func parseAutoClassificationJSON(raw string) (AutoClassification, error) {
	s := strings.TrimSpace(raw)
	s = strings.TrimPrefix(s, "```json")
	s = strings.TrimPrefix(s, "```")
	s = strings.TrimSuffix(s, "```")
	s = strings.TrimSpace(s)
	if start := strings.IndexByte(s, '{'); start >= 0 {
		if end := strings.LastIndexByte(s, '}'); end > start {
			s = s[start : end+1]
		}
	}
	var parsed struct {
		Tier   string `json:"tier"`
		Effort string `json:"effort"`
		Domain string `json:"domain"`
	}
	if err := json.Unmarshal([]byte(s), &parsed); err != nil {
		return AutoClassification{}, err
	}
	var tier model.AutoTier
	switch strings.ToLower(strings.TrimSpace(parsed.Tier)) {
	case "fast":
		tier = model.AutoTierFast
	case "balanced":
		tier = model.AutoTierBalanced
	case "deep":
		tier = model.AutoTierDeep
	default:
		return AutoClassification{}, fmt.Errorf("auto classifier: invalid tier %q", parsed.Tier)
	}
	effort := model.ReasoningEffort(strings.ToLower(strings.TrimSpace(parsed.Effort)))
	if !effort.Valid() {
		effort = defaultEffortForTier(tier)
	}
	domain := strings.ToLower(strings.TrimSpace(parsed.Domain))
	switch domain {
	case "coding", "design", "research", "chat":
	default:
		domain = "coding"
	}
	return AutoClassification{Tier: tier, Effort: effort, Domain: domain}, nil
}
