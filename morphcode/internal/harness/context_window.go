package harness

import (
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Context window sizes of the model families Morph Code runs, in tokens.
const (
	claudeContextWindow     int64 = 200_000
	claudeLongContextWindow int64 = 1_000_000
	codexContextWindow      int64 = 272_000
	geminiContextWindow     int64 = 1_000_000
	deepSeekContextWindow   int64 = 500_000
	defaultContextWindow    int64 = 200_000
)

// claudeNativeLongContext names the Claude models that run a 1M window without the long-context variant. It
// follows the native_1m entries of Claude Code's own model table (2.1.332). A Claude turn reports the window the
// CLI measures it against, and that figure wins over this list (see claudeReportedContextWindow).
var claudeNativeLongContext = []string{
	"claude-haiku-5", "claude-sonnet-5", "claude-opus-5", "claude-fable-5", "claude-mythos-5",
	"claude-opus-4-7", "claude-opus-4-8",
}

func hasClaudeNativeLongContext(id string) bool {
	for _, name := range claudeNativeLongContext {
		if strings.Contains(id, name) {
			return true
		}
	}
	return false
}

// ContextWindowForModel is the context window of a Morph Code model ID, with or without its provider prefix
// ("claude/claude-sonnet-5-5", "gpt-6.2-sol", "agy/gemini-4-neon-high", "deepseek-v4.1-flash"). It is the figure
// to use before a provider has reported its own.
func ContextWindowForModel(modelID string) int64 {
	id := strings.ToLower(strings.TrimSpace(modelID))
	switch {
	case id == "":
		return defaultContextWindow
	case strings.Contains(id, "deepseek"):
		return deepSeekContextWindow
	case strings.Contains(id, "gemini") || strings.HasPrefix(id, "agy/") || id == "agy":
		return geminiContextWindow
	case strings.Contains(id, "claude") || strings.Contains(id, "sonnet") || strings.Contains(id, "opus") || strings.Contains(id, "haiku"):
		if strings.Contains(id, "[1m]") || strings.HasSuffix(id, "-1m") || hasClaudeNativeLongContext(id) {
			return claudeLongContextWindow
		}
		return claudeContextWindow
	case strings.Contains(id, "gpt") || strings.Contains(id, "codex") || strings.HasPrefix(id, "o3") || strings.HasPrefix(id, "o4"):
		return codexContextWindow
	}
	return defaultContextWindow
}

// turnModelID is the model a turn runs, for its context window.
func turnModelID(req TurnRequest) string {
	if wire := strings.TrimSpace(req.WireModel); wire != "" {
		return wire
	}
	return req.ModelID
}

// tokenUsageEvent announces a turn's latest token usage.
func tokenUsageEvent(threadID string, usage *model.TokenUsage, timestamp string) model.StreamEvent {
	cp := *usage
	return model.StreamEvent{Type: "token_usage", ThreadID: threadID, Usage: &cp, Timestamp: timestamp}
}

// EstimateTokens is a rough token count for text the provider never measured, such as a compaction summary.
func EstimateTokens(text string) int64 {
	if text == "" {
		return 0
	}
	return int64(len(text))/3 + 1
}

// modelPrice is a model family's list price in USD per million tokens.
type modelPrice struct {
	input  float64
	output float64
}

// Prompt-cache reads bill at a tenth of the input price and cache writes at 1.25 times it.
const (
	cacheReadPriceFactor  = 0.1
	cacheWritePriceFactor = 1.25
)

// modelPriceFor is the list price of a Morph Code model ID's family. A model it does not know is priced like
// a mid-tier model, and an empty ID costs nothing.
func modelPriceFor(modelID string) modelPrice {
	id := strings.ToLower(strings.TrimSpace(modelID))
	switch {
	case id == "":
		return modelPrice{}
	case strings.Contains(id, "deepseek"):
		return modelPrice{input: 0.28, output: 0.42}
	case strings.Contains(id, "gemini") || strings.HasPrefix(id, "agy/") || id == "agy":
		if strings.Contains(id, "flash") || strings.Contains(id, "lite") {
			return modelPrice{input: 0.5, output: 3}
		}
		return modelPrice{input: 2, output: 12}
	case strings.Contains(id, "opus"):
		return modelPrice{input: 5, output: 25}
	case strings.Contains(id, "haiku"):
		return modelPrice{input: 1, output: 5}
	case strings.Contains(id, "claude") || strings.Contains(id, "sonnet"):
		return modelPrice{input: 3, output: 15}
	case strings.Contains(id, "gpt") || strings.Contains(id, "codex") || strings.HasPrefix(id, "o3") || strings.HasPrefix(id, "o4"):
		if strings.Contains(id, "mini") {
			return modelPrice{input: 0.25, output: 2}
		}
		if strings.Contains(id, "astra") {
			return modelPrice{input: 8, output: 40}
		}
		return modelPrice{input: 1.75, output: 14}
	}
	return modelPrice{input: 3, output: 15}
}

// EstimateTurnCostUSD is what a turn's tokens cost at the model's list price. inputTokens counts the input that
// missed the prompt cache; cache reads and writes are priced from the input price.
func EstimateTurnCostUSD(modelID string, inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens int64) float64 {
	price := modelPriceFor(modelID)
	const perToken = 1.0 / 1_000_000
	return (float64(max(inputTokens, 0))*price.input +
		float64(max(outputTokens, 0))*price.output +
		float64(max(cacheReadTokens, 0))*price.input*cacheReadPriceFactor +
		float64(max(cacheWriteTokens, 0))*price.input*cacheWritePriceFactor) * perToken
}

// Rough sizes of the parts of an agent's context the providers do not report.
const (
	// systemContextEstimate is the agent's system prompt with its tool definitions.
	systemContextEstimate int64 = 12_000
	// toolStepContextEstimate is one tool call with its output.
	toolStepContextEstimate int64 = 1_500
)

// EstimateContextBreakdown splits a context of the given tokens into the system prompt, the tool calls, the
// earlier conversation the prompt cache served and the rest of the conversation. The parts add up to the
// context exactly; nil means there is no context to split.
func EstimateContextBreakdown(inputTokens, outputTokens, cacheReadTokens, cacheWriteTokens int64, toolSteps int) *model.ContextBreakdown {
	cached := max(cacheReadTokens, 0) + max(cacheWriteTokens, 0)
	total := max(inputTokens, 0) + max(outputTokens, 0) + cached
	if total == 0 {
		return nil
	}
	system := min(total, systemContextEstimate)
	// The system prompt sits at the front of the cached prefix; the rest of the prefix is earlier conversation.
	cache := min(max(cached-system, 0), total-system)
	rest := total - system - cache
	tools := min(rest, int64(max(toolSteps, 0))*toolStepContextEstimate)
	return &model.ContextBreakdown{
		SystemTokens:       system,
		ToolTokens:         tools,
		CacheTokens:        cache,
		ConversationTokens: rest - tools,
	}
}

// fillUsageEstimates adds the estimated cost and context breakdown to a usage a provider reported without them.
// InputTokens counts the cached input too, as Codex and Antigravity report it, and cachedContext is the part
// of the current context the prompt cache served.
func fillUsageEstimates(usage *model.TokenUsage, modelID string, cachedContext int64, toolSteps int) {
	if usage.TotalCostUSD == 0 {
		uncached := max(usage.InputTokens-usage.CacheReadTokens, 0)
		usage.TotalCostUSD = EstimateTurnCostUSD(modelID, uncached, usage.OutputTokens, usage.CacheReadTokens, usage.CacheWriteTokens)
	}
	cached := min(max(cachedContext, 0), max(usage.ContextTokens, 0))
	usage.Breakdown = EstimateContextBreakdown(max(usage.ContextTokens, 0)-cached, 0, cached, 0, toolSteps)
}

// morphAutoCompactWindowSharePct caps Morph's own auto-compaction at this share of a model's window, so a model
// whose window is under the member's token limit still compacts before it fills.
const morphAutoCompactWindowSharePct = 85

// MorphAutoCompactThreshold is the context size at which Morph compacts a thread whose CLI has no compaction of
// its own: the member's token limit, or 85% of the model's window when that is smaller. Zero means never.
func MorphAutoCompactThreshold(limit, window int64) int64 {
	if limit <= 0 || window <= 0 {
		return 0
	}
	return min(limit, window*morphAutoCompactWindowSharePct/100)
}

// Economic auto-compaction ceilings in tokens when the user has not configured an explicit token limit.
// These cap large-window models before long-prompt billing cliffs (e.g. DeepSeek 256K) and quadratic
// context bloat while keeping ContextWindowForModel reporting the true raw model window.
const (
	deepSeekDefaultAutoCompactTokens int64 = 224_000
	claude1MDefaultAutoCompactTokens int64 = 210_000
	codexDefaultAutoCompactTokens    int64 = 208_000
)

// DefaultAutoCompactThresholdTokens returns the recommended economic auto-compaction ceiling in tokens
// for modelID when no explicit user override is set. Returns 0 when the model should fall back to its
// standard percentage threshold (e.g. 80% of 200K = 160K).
func DefaultAutoCompactThresholdTokens(modelID string) int64 {
	id := strings.ToLower(strings.TrimSpace(modelID))
	switch {
	case id == "":
		return 0
	case strings.Contains(id, "deepseek"):
		return deepSeekDefaultAutoCompactTokens
	case strings.Contains(id, "claude") || strings.Contains(id, "sonnet") || strings.Contains(id, "opus") || strings.Contains(id, "haiku"):
		if strings.Contains(id, "[1m]") || strings.HasSuffix(id, "-1m") || hasClaudeNativeLongContext(id) {
			return claude1MDefaultAutoCompactTokens
		}
		return 0
	case strings.Contains(id, "gpt") || strings.Contains(id, "codex") || strings.HasPrefix(id, "o3") || strings.HasPrefix(id, "o4"):
		return codexDefaultAutoCompactTokens
	default:
		return 0
	}
}
