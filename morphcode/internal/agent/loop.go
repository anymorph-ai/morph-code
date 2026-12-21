package agent

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"mime"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	maxParallelReadOnlyTools          = 6
	maxParallelSubagents              = 4
	maxInlineToolOutputBytes          = 32 * 1024
	inlineToolOutputHeadBytes         = 20 * 1024
	inlineToolOutputTailBytes         = 8 * 1024
	defaultAutoCompactPct             = 80
	defaultPromptCacheWarmTTL         = 5 * time.Minute
	turnBoundaryMicroCompactMinTokens = int64(110_000)
	warmCacheBatchPruneMinBytes       = int64(64 * 1024) // ~16,000 estimated tokens (~2-3 capped 32KB tool outputs)
	maxTransientStepRetries           = 2
	maxTokenContinueLimit             = 2
	maxThinkingOnlyContinueLimit      = 1
	maxPauseTurnContinueLimit         = 3
	compactionCooldownSteps           = 6
	microCompactCooldownSteps         = 6
	doomLoopWarnThreshold             = 3
	doomLoopAbortThreshold            = 6
)

// defaultSubagentTimeout bounds each subagent tool call independently when the parent context has
// no shorter deadline. Exposed as a var so tests can exercise per-worker timeouts deterministically.
var defaultSubagentTimeout = 10 * time.Minute

// proactiveMaxWireBytes triggers pre-send compaction/shrinking before the serialized request body
// approaches provider HTTP limits (e.g. Anthropic 32 MiB, OpenAI/Codex limits).
var proactiveMaxWireBytes int64 = 20 * 1024 * 1024

func isPromptCacheWarm(sess *Session, now time.Time) bool {
	if sess == nil || sess.LastLLMCallAt.IsZero() {
		return false
	}
	elapsed := now.Sub(sess.LastLLMCallAt)
	return elapsed >= 0 && elapsed < defaultPromptCacheWarmTTL
}

// useAppendOnlyDynamicContext reports whether runtime dynamic context should be recorded as
// append-only in-history RoleContextUpdate messages instead of a floating system/user suffix on
// every step. Avoiding mid-prefix system/user mutation preserves prefix KV caches across Claude,
// Codex, DeepSeek, and OpenAI/Anthropic-compatible custom providers.
func useAppendOnlyDynamicContext(req LLMRequest) bool {
	if strings.TrimSpace(req.CustomProviderID) != "" {
		switch req.CustomProtocol {
		case model.ProtocolAnthropic, model.ProtocolOpenAIResponses, model.ProtocolOpenAIChat, "":
			return true
		default:
			return false
		}
	}
	switch req.Provider {
	case model.ProviderCodex, model.ProviderClaude, model.ProviderDeepSeek:
		return true
	default:
		return false
	}
}

func syncDynamicContextMessage(sess *Session, dynamicCtx string) bool {
	if sess == nil {
		return false
	}
	trimmed := strings.TrimSpace(dynamicCtx)
	if trimmed == "" || trimmed == sess.LastDynamicContext {
		return false
	}
	// Never place RoleContextUpdate immediately after an assistant message with pending tool calls,
	// which would wedge it between RoleAssistant(tool_calls) and RoleToolResult.
	if n := len(sess.Messages); n > 0 && sess.Messages[n-1].Role == RoleAssistant && len(sess.Messages[n-1].ToolCalls()) > 0 {
		return false
	}
	if sess.LastDynamicContext == "" && lastDynamicContextInMessages(sess.Messages) == trimmed {
		sess.LastDynamicContext = trimmed
		return false
	}
	sess.Messages = append(sess.Messages, Message{
		Role:    RoleContextUpdate,
		Content: []ContentBlock{{Type: BlockText, Text: trimmed}},
	})
	sess.LastDynamicContext = trimmed
	return true
}

func lastDynamicContextInMessages(msgs []Message) string {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == RoleContextUpdate {
			if txt := strings.TrimSpace(msgs[i].TextContent()); txt != "" {
				return txt
			}
		}
	}
	return ""
}

func estimateToolsTokens(tools []ToolDef) int64 {
	if len(tools) == 0 {
		return 0
	}
	raw, err := json.Marshal(tools)
	if err != nil || len(raw) == 0 {
		return 0
	}
	return int64(len(raw)) / 4
}

func estimateSessionTokens(msgs []Message, sysPrompt, dynamicCtx string, appendOnlyDyn bool, toolTokens int64) int64 {
	sysText := sysPrompt
	if !appendOnlyDyn && strings.TrimSpace(dynamicCtx) != "" {
		sysText += "\n" + dynamicCtx
	}
	return EstimateMessagesTokens(msgs) + EstimateMessagesTokens([]Message{{
		Role:    RoleUser,
		Content: []ContentBlock{{Type: BlockText, Text: sysText}},
	}}) + toolTokens
}

func currentContextTokens(sess *Session, sysPrompt, dynamicCtx string, appendOnlyDyn bool, toolTokens int64) int64 {
	if sess != nil && sess.LastContextTokens > 0 && len(sess.Messages) >= sess.LastContextMsgCount {
		cur := sess.LastContextTokens
		if len(sess.Messages) > sess.LastContextMsgCount {
			cur += EstimateMessagesTokens(sess.Messages[sess.LastContextMsgCount:])
		}
		return cur
	}
	return estimateSessionTokens(sess.Messages, sysPrompt, dynamicCtx, appendOnlyDyn, toolTokens)
}

// applyMicroCompactToSession applies MicroCompactMessages output to sess while preserving real
// provider token telemetry (decrementing LastContextTokens rather than discarding it to 0).
func applyMicroCompactToSession(sess *Session, oldMsgs, pruned []Message, savedBytes int64) {
	if sess == nil {
		return
	}
	dropped := len(oldMsgs) - len(pruned)
	sess.Messages = pruned
	if sess.LastContextTokens > 0 {
		savedTokens := savedBytes / 4
		if estBefore := EstimateMessagesTokens(oldMsgs); estBefore > 0 {
			if estDelta := estBefore - EstimateMessagesTokens(pruned); estDelta >= 0 && estDelta < savedTokens {
				savedTokens = estDelta
			}
		}
		sess.LastContextTokens = max(0, sess.LastContextTokens-savedTokens)
		if sess.LastContextTokens == 0 {
			sess.LastContextMsgCount = 0
		} else if dropped > 0 {
			sess.LastContextMsgCount = max(0, sess.LastContextMsgCount-dropped)
			if sess.LastContextMsgCount > len(sess.Messages) {
				sess.LastContextMsgCount = len(sess.Messages)
			}
		}
	} else {
		sess.LastContextMsgCount = 0
	}
}

var transientStepRetryBaseDelay = 1500 * time.Millisecond

// upstreamUnavailableRetryWindow bounds how long one step keeps retrying HTTP 502/503/504 answered
// before any output. A Cloud morphcode deploy restarts the daemon and its proxy answers 502 for about
// 30s, so the generic two retries (4.5s) are not enough.
var upstreamUnavailableRetryWindow = 60 * time.Second

const upstreamUnavailableRetryMaxDelay = 5 * time.Second

// upstreamUnavailableRetryDelay backs off exponentially from transientStepRetryBaseDelay, capped at 5s.
func upstreamUnavailableRetryDelay(retry int) time.Duration {
	d := transientStepRetryBaseDelay
	for i := 1; i < retry && d < upstreamUnavailableRetryMaxDelay; i++ {
		d *= 2
	}
	if d > upstreamUnavailableRetryMaxDelay {
		d = upstreamUnavailableRetryMaxDelay
	}
	return d
}

func isEmptyAssistantResponse(resp *LLMResponse) bool {
	if resp == nil {
		return true
	}
	if resp.StopReason == StopMaxTokens || resp.StopReason == StopPauseTurn || resp.StopReason == StopRefusal {
		return false
	}
	if len(resp.TruncatedToolCalls) > 0 {
		return false
	}
	if strings.TrimSpace(resp.Message.TextContent()) != "" {
		return false
	}
	if len(resp.Message.ToolCalls()) > 0 {
		return false
	}
	if resp.Message.HasThinking() {
		return false
	}
	return true
}

// SteerInput holds user steering text + images injected into a running turn.
type SteerInput struct {
	Prompt string
	Images []model.ImageInput
}

// SteerQueue buffers live mid-turn user steering inputs for an active Go harness turn.
type SteerQueue struct {
	mu    sync.Mutex
	items []SteerInput
}

func (q *SteerQueue) Push(in SteerInput) {
	if q == nil {
		return
	}
	q.mu.Lock()
	q.items = append(q.items, in)
	q.mu.Unlock()
}

func (q *SteerQueue) Drain() []SteerInput {
	if q == nil {
		return nil
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	if len(q.items) == 0 {
		return nil
	}
	out := q.items
	q.items = nil
	return out
}

func (q *SteerQueue) HasPending() bool {
	if q == nil {
		return false
	}
	q.mu.Lock()
	defer q.mu.Unlock()
	return len(q.items) > 0
}

// BeforeToolDecision communicates whether a tool call may proceed or was blocked by plan mode,
// user approval denial, or a PreToolUse harness hook.
type BeforeToolDecision struct {
	Allowed bool
	Reason  string
}

// LoopCallbacks connects the core Go agent loop to Morph Code's SSE timeline, approval cards, and hooks.
type LoopCallbacks struct {
	OnTextDelta       func(delta string)
	OnTextEnd         func()
	OnThinkingDelta   func(delta string)
	OnToolStart       func(tc ContentBlock, def ToolDef)
	OnToolProgress    func(tc ContentBlock, stdout, stderr string)
	OnToolEnd         func(tc ContentBlock, def ToolDef, out ToolOutput)
	OnUsage           func(stepUsage Usage, contextTokens int64, totalSteps int)
	OnBeforeTool      func(ctx context.Context, tc ContentBlock, def ToolDef, mode model.AccessMode) BeforeToolDecision
	OnAfterTool       func(ctx context.Context, tc ContentBlock, def ToolDef, out ToolOutput)
	OnCompactionStart func(preTokens int64)
	OnCompactionEnd   func(preTokens, postTokens int64, ok bool)
	OnCompacted       func(summary string)
}

// LoopConfig controls one complete multi-step Go agent turn.
type LoopConfig struct {
	Stream                     StreamFunc
	BaseRequest                LLMRequest
	Registry                   *ToolRegistry
	ToolEnv                    ToolEnv
	AccessMode                 model.AccessMode
	ContextWindow              int64
	AutoCompactEnabled         bool
	AutoCompactThresholdPct    int
	AutoCompactThresholdTokens int64
	// MaxSteps bounds the number of LLM roundtrips when > 0; <= 0 runs unlimited
	// (guarded by doom-loop detection, auto-compaction, and context cancellation).
	MaxSteps     int
	SessionStore *SessionStore
	// DynamicContextFunc, when set, refreshes req.DynamicContext before each LLM step so volatile
	// state (todos, git branch, access mode) stays up-to-date without mutating the cached SystemPrompt.
	DynamicContextFunc func(accessMode model.AccessMode) string
	// Now optionally overrides wall-clock time for deterministic prompt-cache TTL tests.
	Now func() time.Time
}

// LoopResult summarizes the completed turn for TurnResult construction.
type LoopResult struct {
	ResponseText             string
	ActualModel              string
	TotalUsage               Usage
	LastContextTokens        int64
	ToolSteps                int
	ReadOnlyToolSteps        int
	RateLimited              bool
	Refused                  bool
	PlanApprovedClearContext bool
	ApprovedPlan             string
	TargetAccessMode         model.AccessMode
}

// RunLoop executes a full omp-inspired coding-agent turn: streaming LLM completions, parallel
// read-only tool calls, serialized mutating calls with Dots approvals + hooks, mid-turn steering,
// and automatic context compaction.
func RunLoop(
	ctx context.Context,
	cfg LoopConfig,
	sess *Session,
	userMsg Message,
	steer *SteerQueue,
	cb LoopCallbacks,
) (*LoopResult, error) {
	if cfg.Stream == nil {
		return nil, errors.New("agent loop requires Stream function")
	}
	if cfg.Registry == nil {
		cfg.Registry = NewDefaultRegistry(false)
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	if sess != nil {
		defer cfg.SessionStore.Flush(sess.ID)
	}
	maxSteps := cfg.MaxSteps
	compactPct := cfg.AutoCompactThresholdPct
	if compactPct <= 0 {
		compactPct = defaultAutoCompactPct
	}
	contextWindow := cfg.ContextWindow
	if contextWindow <= 0 {
		contextWindow = 200_000
	}

	// Track reasoning effort transitions in session history so providers like Codex Responses can
	// keep the root reasoning.effort immutable and emit an in-stream configuration_update item
	// without busting the prompt cache prefix.
	turnEffort := cfg.BaseRequest.ReasoningEffort
	if !turnEffort.Valid() {
		turnEffort = model.EffortMedium
	}
	if !sess.BaseReasoningEffort.Valid() {
		sess.BaseReasoningEffort = turnEffort
		sess.LastReasoningEffort = turnEffort
	} else if len(sess.Messages) > 0 && turnEffort != sess.LastReasoningEffort {
		sess.Messages = append(sess.Messages, Message{
			Role:            RoleConfigUpdate,
			ReasoningEffort: turnEffort,
		})
		sess.LastReasoningEffort = turnEffort
	}

	appendOnlyDyn := useAppendOnlyDynamicContext(cfg.BaseRequest)
	isCodexNative := cfg.BaseRequest.Provider == model.ProviderCodex && strings.TrimSpace(cfg.BaseRequest.CustomProviderID) == ""
	toolsForEstimate := cfg.BaseRequest.Tools
	if len(toolsForEstimate) == 0 && cfg.Registry != nil {
		toolsForEstimate = cfg.Registry.Definitions()
	}
	toolTokens := estimateToolsTokens(toolsForEstimate)
	currentAccessMode := cfg.AccessMode
	resolveDynamicCtx := func() string {
		if cfg.DynamicContextFunc != nil {
			return cfg.DynamicContextFunc(currentAccessMode)
		}
		return cfg.BaseRequest.DynamicContext
	}
	if appendOnlyDyn {
		syncDynamicContextMessage(sess, resolveDynamicCtx())
	}

	sess.Messages = append(sess.Messages, userMsg)
	cfg.SessionStore.SaveAsync(sess)

	result := &LoopResult{
		ActualModel: cfg.BaseRequest.WireModel,
	}
	lastCompactionStep := -compactionCooldownSteps
	lastMicroCompactStep := -microCompactCooldownSteps
	var codexTurnState string
	if isCodexNative && sess.CodexTurnState != "" && sess.CodexTurnStateModel == cfg.BaseRequest.WireModel && isPromptCacheWarm(sess, nowFn()) {
		codexTurnState = sess.CodexTurnState
	}
	clearCodexTurnState := func() {
		codexTurnState = ""
		sess.CodexTurnState = ""
		sess.CodexTurnStateModel = ""
	}
	maxTokenContinuations := 0
	thinkingOnlyContinuations := 0
	thinkingOnlyRollbackIdx := -1
	pauseTurnContinuations := 0
	var lastCallSig string
	repeatCallCount := 0
	var lastFailSig string
	repeatFailCount := 0
	var continuationBuf strings.Builder

	rollbackThinkingOnly := func() {
		if thinkingOnlyRollbackIdx >= 0 && thinkingOnlyRollbackIdx <= len(sess.Messages) {
			sess.Messages = sess.Messages[:thinkingOnlyRollbackIdx]
			thinkingOnlyRollbackIdx = -1
			if sess.LastContextMsgCount > len(sess.Messages) {
				sess.LastContextTokens = 0
				sess.LastContextMsgCount = 0
			}
			if appendOnlyDyn {
				sess.LastDynamicContext = lastDynamicContextInMessages(sess.Messages)
			}
			cfg.SessionStore.SaveAsync(sess)
		}
	}

	for step := 0; maxSteps <= 0 || step < maxSteps; step++ {
		if ctx.Err() != nil {
			rollbackThinkingOnly()
			return result, ctx.Err()
		}

		stepDynamicCtx := resolveDynamicCtx()

		// Two-stage proactive context management before approaching the model's context window:
		// Stage 1: zero-cost micro-compaction of bulky older tool results.
		// Stage 2: LLM summary compaction if context still exceeds the threshold.
		if cfg.AutoCompactEnabled {
			curTokens := currentContextTokens(sess, cfg.BaseRequest.SystemPrompt, stepDynamicCtx, appendOnlyDyn, toolTokens)
			threshold := contextWindow * int64(compactPct) / 100
			if cfg.AutoCompactThresholdTokens > 0 {
				maxSafe := contextWindow * 95 / 100
				if cfg.AutoCompactThresholdTokens < maxSafe {
					threshold = cfg.AutoCompactThresholdTokens
				} else {
					threshold = maxSafe
				}
			}
			microThreshold := threshold * 75 / 100
			// Balance hot provider KV caches against runaway context growth:
			// 1. Cold cache: prune eagerly once above microThreshold.
			// 2. Turn boundary (step == 0): when context is >= 110K, prune completed prior-turn
			//    thinking, stale images, and bulky tool results once at the start of the turn.
			// 3. Mid-loop while cache is warm: batch-prune on cooldown when hitting threshold OR
			//    when reclaimable older outputs exceed 128KB (~32K tokens) so giant outputs don't snowball.
			cacheWarm := isPromptCacheWarm(sess, nowFn())
			turnBoundaryPrune := step == 0 && curTokens >= turnBoundaryMicroCompactMinTokens
			warmBatchReady := step-lastMicroCompactStep >= microCompactCooldownSteps &&
				(curTokens >= threshold || estimateMicroCompactSavingsBytes(sess.Messages, defaultMicroCompactKeepRecent, defaultMicroCompactMinBytes) >= warmCacheBatchPruneMinBytes)
			allowMicroCompact := (!cacheWarm && curTokens >= microThreshold) || turnBoundaryPrune || warmBatchReady
			if allowMicroCompact && len(sess.Messages) > defaultMicroCompactKeepRecent {
				oldMsgs := sess.Messages
				if pruned, nPruned, savedBytes := MicroCompactMessages(oldMsgs, defaultMicroCompactKeepRecent, defaultMicroCompactMinBytes); nPruned > 0 {
					applyMicroCompactToSession(sess, oldMsgs, pruned, savedBytes)
					lastMicroCompactStep = step
					cfg.SessionStore.SaveAsync(sess)
					curTokens = currentContextTokens(sess, cfg.BaseRequest.SystemPrompt, stepDynamicCtx, appendOnlyDyn, toolTokens)
					result.LastContextTokens = curTokens
				}
			}
			if curTokens >= threshold && step-lastCompactionStep >= compactionCooldownSteps && len(sess.Messages) > 8 {
				preTokens := curTokens
				if cb.OnCompactionStart != nil {
					cb.OnCompactionStart(preTokens)
				}
				compactBase := cfg.BaseRequest
				if cacheWarm && strings.TrimSpace(compactBase.SystemPrompt) != "" {
					if defs := cfg.Registry.Definitions(); len(defs) > 0 {
						compactBase.Tools = defs
					}
					compactBase.BaseReasoningEffort = sess.BaseReasoningEffort
					compactBase.CodexTurnState = codexTurnState
					if appendOnlyDyn {
						compactBase.DynamicContext = ""
					}
				} else {
					compactBase.SystemPrompt = ""
					compactBase.Tools = nil
				}
				compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, compactBase, sess.Messages, 6)
				if cErr == nil && summary != "" {
					sess.Messages = compacted
					sess.CompactionCount++
					sess.ResetContextTracking()
					clearCodexTurnState()
					sess.BaseReasoningEffort = turnEffort
					sess.LastReasoningEffort = turnEffort
					lastCompactionStep = step
					lastMicroCompactStep = step
					postTokens := EstimateMessagesTokens(sess.Messages)
					result.LastContextTokens = postTokens
					cfg.SessionStore.SaveAsync(sess)
					if cb.OnCompactionEnd != nil {
						cb.OnCompactionEnd(preTokens, postTokens, true)
					}
					if cb.OnCompacted != nil {
						cb.OnCompacted(summary)
					}
				} else if cb.OnCompactionEnd != nil {
					cb.OnCompactionEnd(preTokens, preTokens, false)
				}
			}
		}

		// Proactive wire-payload guard (always active, independent of token AutoCompactEnabled):
		// prevents screenshot-heavy or encrypted_content-heavy sessions from ever tripping upstream
		// HTTP 413 request-body limits even when token count is far below the model's context window.
		if proactiveMaxWireBytes > 0 {
			wireBytes := EstimateRequestWireBytes(cfg.BaseRequest.SystemPrompt, stepDynamicCtx, sess.Messages)
			if wireBytes >= proactiveMaxWireBytes {
				if len(sess.Messages) > 4 {
					oldMsgs := sess.Messages
					if pruned, nPruned, savedBytes := MicroCompactMessages(oldMsgs, 4, 1024); nPruned > 0 {
						applyMicroCompactToSession(sess, oldMsgs, pruned, savedBytes)
						lastMicroCompactStep = step
						cfg.SessionStore.SaveAsync(sess)
						wireBytes = EstimateRequestWireBytes(cfg.BaseRequest.SystemPrompt, stepDynamicCtx, sess.Messages)
					}
				}
				if wireBytes >= proactiveMaxWireBytes && len(sess.Messages) > 2 {
					keepTail := 6
					if len(sess.Messages) <= keepTail+1 {
						keepTail = max(1, len(sess.Messages)-2)
					}
					preTokens := EstimateMessagesTokens(sess.Messages)
					if cb.OnCompactionStart != nil {
						cb.OnCompactionStart(preTokens)
					}
					coldBase := cfg.BaseRequest
					coldBase.SystemPrompt = ""
					coldBase.Tools = nil
					compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, coldBase, sess.Messages, keepTail)
					if cErr == nil && summary != "" {
						sess.Messages = compacted
						sess.CompactionCount++
						sess.ResetContextTracking()
						clearCodexTurnState()
						sess.BaseReasoningEffort = turnEffort
						sess.LastReasoningEffort = turnEffort
						lastCompactionStep = step
						lastMicroCompactStep = step
						postTokens := EstimateMessagesTokens(sess.Messages)
						result.LastContextTokens = postTokens
						cfg.SessionStore.SaveAsync(sess)
						if cb.OnCompactionEnd != nil {
							cb.OnCompactionEnd(preTokens, postTokens, true)
						}
						if cb.OnCompacted != nil {
							cb.OnCompacted(summary)
						}
						wireBytes = EstimateRequestWireBytes(cfg.BaseRequest.SystemPrompt, stepDynamicCtx, sess.Messages)
					} else if cb.OnCompactionEnd != nil {
						cb.OnCompactionEnd(preTokens, preTokens, false)
					}
				}
				if wireBytes >= proactiveMaxWireBytes {
					if shrunk, saved := ShrinkMessagesForPayloadLimit(sess.Messages); saved > 0 {
						sess.Messages = shrunk
						sess.ResetContextTracking()
						clearCodexTurnState()
						sess.BaseReasoningEffort = turnEffort
						sess.LastReasoningEffort = turnEffort
						cfg.SessionStore.SaveAsync(sess)
					}
				}
			}
		}

		if appendOnlyDyn {
			if syncDynamicContextMessage(sess, stepDynamicCtx) {
				cfg.SessionStore.SaveAsync(sess)
			}
		}

		req := cfg.BaseRequest
		req.BaseReasoningEffort = sess.BaseReasoningEffort
		req.CodexTurnState = codexTurnState
		if appendOnlyDyn {
			req.DynamicContext = ""
		} else {
			req.DynamicContext = stepDynamicCtx
		}
		req.Messages = sess.Messages
		req.Tools = cfg.Registry.Definitions()

		var resp *LLMResponse
		var stepErr error
		var preExec *streamingToolExecutor
		microOverflowRecoveredThisStep := false
		llmOverflowRecoveredThisStep := false
		emergencyPayloadRecoveredThisStep := false
		thinkingSignatureRecoveredThisStep := false
		var outageStart time.Time
		outageRetries := 0

		for attempt := 0; attempt <= maxTransientStepRetries; attempt++ {
			if preExec != nil {
				preExec.Abort()
				preExec = nil
			}
			emittedText := false
			preExec = newStreamingToolExecutor(ctx, cfg, currentAccessMode, steer, cb)
			resp, stepErr = cfg.Stream(ctx, req, StreamCallbacks{
				OnTextDelta: func(d string) {
					if strings.TrimSpace(d) != "" {
						emittedText = true
					}
					if cb.OnTextDelta != nil {
						cb.OnTextDelta(d)
					}
				},
				OnThinkingDelta: func(d string) {
					if cb.OnThinkingDelta != nil {
						cb.OnThinkingDelta(d)
					}
				},
				OnToolCall: preExec.Submit,
			})
			speculativeMutated := false
			if stepErr == nil {
				if resp == nil || resp.StopReason == StopError || isEmptyAssistantResponse(resp) {
					speculativeMutated = preExec.HasMutating()
					preExec.Abort()
					preExec = nil
					prov := req.Provider
					if prov == "" && resp != nil {
						prov = resp.Message.Provider
					}
					msg := "provider returned empty response"
					if resp != nil && resp.StopReason == StopError {
						msg = "provider ended stream with error stop reason"
					}
					stepErr = &ProviderError{
						Provider:   prov,
						StatusCode: http.StatusBadGateway,
						Message:    msg,
						Retryable:  true,
					}
					resp = nil
					clearCodexTurnState()
					req.CodexTurnState = ""
				} else {
					break
				}
			} else {
				speculativeMutated = preExec.HasMutating()
				preExec.Abort()
				preExec = nil
				clearCodexTurnState()
				req.CodexTurnState = ""
			}
			var pErr *ProviderError
			if errors.As(stepErr, &pErr) {
				if pErr.RateLimited {
					result.RateLimited = true
				}
				if pErr.InvalidThinkingSignature && !thinkingSignatureRecoveredThisStep {
					thinkingSignatureRecoveredThisStep = true
					if cleaned, nStripped := StripThinkingSignatures(sess.Messages); nStripped > 0 {
						sess.Messages = cleaned
						sess.ResetContextTracking()
						clearCodexTurnState()
						req.CodexTurnState = ""
						if appendOnlyDyn {
							syncDynamicContextMessage(sess, stepDynamicCtx)
						}
						req.Messages = sess.Messages
						cfg.SessionStore.SaveAsync(sess)
						attempt--
						continue
					}
				}
				// Automatic context-overflow and HTTP 413 payload-too-large recovery:
				// Tier 1: zero-LLM micro-compaction of bulky older tool outputs and tool images.
				// Tier 2: LLM summary compaction of older conversation history.
				// Tier 3 (PayloadTooLarge): emergency payload shrink (strip encrypted reasoning,
				// trim recent oversized tool outputs, compress remaining images to <= 2 MiB).
				if pErr.ContextOverflow || pErr.PayloadTooLarge {
					if !microOverflowRecoveredThisStep && len(sess.Messages) > 4 {
						microOverflowRecoveredThisStep = true
						oldMsgs := sess.Messages
						if pruned, nPruned, saved := MicroCompactMessages(oldMsgs, 4, 1024); nPruned > 0 && saved > 8192 {
							applyMicroCompactToSession(sess, oldMsgs, pruned, saved)
							lastMicroCompactStep = step
							req.Messages = sess.Messages
							cfg.SessionStore.SaveAsync(sess)
							attempt--
							continue
						}
					}
					if !llmOverflowRecoveredThisStep && len(sess.Messages) > 2 {
						llmOverflowRecoveredThisStep = true
						keepTail := 4
						if len(sess.Messages) <= keepTail+1 {
							keepTail = max(1, len(sess.Messages)-2)
						}
						preTokens := result.LastContextTokens
						if est := EstimateMessagesTokens(sess.Messages); est > preTokens {
							preTokens = est
						}
						if cb.OnCompactionStart != nil {
							cb.OnCompactionStart(preTokens)
						}
						coldBase := cfg.BaseRequest
						coldBase.SystemPrompt = ""
						coldBase.Tools = nil
						compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, coldBase, sess.Messages, keepTail)
						if cErr == nil && summary != "" {
							sess.Messages = compacted
							sess.CompactionCount++
							sess.ResetContextTracking()
							clearCodexTurnState()
							sess.BaseReasoningEffort = turnEffort
							sess.LastReasoningEffort = turnEffort
							req.BaseReasoningEffort = sess.BaseReasoningEffort
							req.CodexTurnState = ""
							if appendOnlyDyn {
								syncDynamicContextMessage(sess, stepDynamicCtx)
							}
							lastCompactionStep = step
							postTokens := EstimateMessagesTokens(sess.Messages)
							result.LastContextTokens = postTokens
							req.Messages = sess.Messages
							cfg.SessionStore.SaveAsync(sess)
							if cb.OnCompactionEnd != nil {
								cb.OnCompactionEnd(preTokens, postTokens, true)
							}
							if cb.OnCompacted != nil {
								cb.OnCompacted(summary)
							}
							attempt--
							continue
						} else if cb.OnCompactionEnd != nil {
							cb.OnCompactionEnd(preTokens, preTokens, false)
						}
					}
					if pErr.PayloadTooLarge && !emergencyPayloadRecoveredThisStep {
						emergencyPayloadRecoveredThisStep = true
						if shrunk, saved := ShrinkMessagesForPayloadLimit(sess.Messages); saved > 0 {
							sess.Messages = shrunk
							sess.ResetContextTracking()
							clearCodexTurnState()
							sess.BaseReasoningEffort = turnEffort
							sess.LastReasoningEffort = turnEffort
							req.BaseReasoningEffort = sess.BaseReasoningEffort
							req.CodexTurnState = ""
							if appendOnlyDyn {
								syncDynamicContextMessage(sess, stepDynamicCtx)
							}
							postTokens := EstimateMessagesTokens(sess.Messages)
							result.LastContextTokens = postTokens
							req.Messages = sess.Messages
							cfg.SessionStore.SaveAsync(sess)
							attempt--
							continue
						}
					}
				}
				// Upstream restart (deploy) or gateway outage: keep retrying for a bounded window without
				// spending the generic retry budget, then fail with the provider error.
				if pErr.UpstreamUnavailable && !emittedText && !speculativeMutated {
					if outageStart.IsZero() {
						outageStart = time.Now()
					}
					if time.Since(outageStart) < upstreamUnavailableRetryWindow {
						outageRetries++
						select {
						case <-ctx.Done():
							rollbackThinkingOnly()
							return result, ctx.Err()
						case <-time.After(upstreamUnavailableRetryDelay(outageRetries)):
							attempt-- // offset the loop increment: outage retries are bounded by the window
							continue
						}
					}
					break
				}
				if pErr.Retryable && !emittedText && !speculativeMutated && attempt < maxTransientStepRetries {
					select {
					case <-ctx.Done():
						rollbackThinkingOnly()
						return result, ctx.Err()
					case <-time.After(time.Duration(attempt+1) * transientStepRetryBaseDelay):
						continue
					}
				}
			}
			break
		}
		if stepErr != nil {
			preExec.Abort()
			rollbackThinkingOnly()
			return result, stepErr
		}
		if resp == nil {
			preExec.Abort()
			rollbackThinkingOnly()
			return result, errors.New("provider returned empty response")
		}
		sess.LastLLMCallAt = nowFn().UTC()
		if resp.CodexTurnState != "" {
			codexTurnState = resp.CodexTurnState
			if isCodexNative {
				sess.CodexTurnState = resp.CodexTurnState
				sess.CodexTurnStateModel = cfg.BaseRequest.WireModel
			}
		}
		if resp.ActualModel != "" {
			result.ActualModel = resp.ActualModel
		}

		// Accumulate token usage & report live context size.
		result.TotalUsage.InputTokens += resp.Usage.InputTokens
		result.TotalUsage.OutputTokens += resp.Usage.OutputTokens
		result.TotalUsage.CacheReadTokens += resp.Usage.CacheReadTokens
		result.TotalUsage.CacheWriteTokens += resp.Usage.CacheWriteTokens
		result.TotalUsage.CacheWrite1hTokens += resp.Usage.CacheWrite1hTokens
		result.TotalUsage.TotalTokens += resp.Usage.TotalTokens
		reportedContext := stepContextTokens(req.Provider, req.CustomProtocol, resp.Usage)
		stepContext := reportedContext
		if stepContext == 0 {
			stepContext = EstimateMessagesTokens(sess.Messages)
		}
		result.LastContextTokens = stepContext
		if cb.OnUsage != nil {
			cb.OnUsage(resp.Usage, stepContext, result.ToolSteps)
		}

		if cb.OnTextEnd != nil && strings.TrimSpace(resp.Message.TextContent()) != "" {
			cb.OnTextEnd()
		}

		preAppendIdx := len(sess.Messages)
		stepText := strings.TrimSpace(resp.Message.TextContent())
		toolCalls := resp.Message.ToolCalls()
		hadTruncatedTools := len(resp.TruncatedToolCalls) > 0

		if resp.Message.Provider == "" {
			resp.Message.Provider = req.Provider
		}
		if resp.Message.ModelID == "" {
			resp.Message.ModelID = result.ActualModel
		}
		sess.Messages = append(sess.Messages, resp.Message)
		if reportedContext > 0 {
			sess.LastContextTokens = reportedContext
			sess.LastContextMsgCount = len(sess.Messages)
		}
		if stepText != "" {
			if continuationBuf.Len() > 0 {
				continuationBuf.WriteString("\n")
				continuationBuf.WriteString(stepText)
				result.ResponseText = continuationBuf.String()
			} else {
				result.ResponseText = stepText
			}
		}
		if stepText != "" || len(toolCalls) > 0 {
			thinkingOnlyContinuations = 0
			thinkingOnlyRollbackIdx = -1
		}
		cfg.SessionStore.SaveAsync(sess)

		if len(toolCalls) == 0 {
			preExec.Abort()
			preExec = nil
			// Check if live user steering arrived while the model was answering.
			if steered := steer.Drain(); len(steered) > 0 {
				continuationBuf.Reset()
				maxTokenContinuations = 0
				thinkingOnlyContinuations = 0
				thinkingOnlyRollbackIdx = -1
				pauseTurnContinuations = 0
				sess.Messages = append(sess.Messages, buildSteerMessage(steered))
				cfg.SessionStore.SaveAsync(sess)
				continue
			}
			// Propagate explicit model policy refusals immediately so the orchestrator can
			// run a clean single-turn fallback without retrying the refusing model.
			if resp.StopReason == StopRefusal {
				result.Refused = true
				return result, nil
			}
			// Continue when the provider pauses a long-running server-side turn.
			if resp.StopReason == StopPauseTurn {
				if pauseTurnContinuations < maxPauseTurnContinueLimit {
					pauseTurnContinuations++
					if continuationBuf.Len() == 0 && stepText != "" {
						continuationBuf.WriteString(stepText)
					}
					sess.Messages = append(sess.Messages, Message{
						Role:    RoleUser,
						Content: []ContentBlock{{Type: BlockText, Text: "[Continue.]"}},
					})
					cfg.SessionStore.SaveAsync(sess)
					continue
				}
				rollbackThinkingOnly()
				return result, fmt.Errorf("agent loop stopped: provider paused turn %d times without completing", pauseTurnContinuations)
			}
			// Classify max_tokens cutoffs instead of silently returning nil after retries run out.
			if resp.StopReason == StopMaxTokens {
				switch {
				case hadTruncatedTools:
					if maxTokenContinuations < maxTokenContinueLimit {
						maxTokenContinuations++
						if continuationBuf.Len() == 0 && stepText != "" {
							continuationBuf.WriteString(stepText)
						}
						sess.Messages = append(sess.Messages, Message{
							Role: RoleUser,
							Content: []ContentBlock{{
								Type: BlockText,
								Text: fmt.Sprintf("[Your previous tool call (%s) was cut off at the output token limit before its arguments completed and was NOT executed. Keep reasoning concise and re-issue the tool call with smaller arguments or split large edits into smaller steps.]", strings.Join(resp.TruncatedToolCalls, ", ")),
							}},
						})
						cfg.SessionStore.SaveAsync(sess)
						continue
					}
					rollbackThinkingOnly()
					return result, fmt.Errorf("response truncated: tool call (%s) exceeded the output token limit after %d continuation attempt(s)", strings.Join(resp.TruncatedToolCalls, ", "), maxTokenContinuations)

				case stepText == "":
					if thinkingOnlyRollbackIdx < 0 {
						thinkingOnlyRollbackIdx = preAppendIdx
					}
					if thinkingOnlyContinuations < maxThinkingOnlyContinueLimit {
						thinkingOnlyContinuations++
						sess.Messages = append(sess.Messages, Message{
							Role: RoleUser,
							Content: []ContentBlock{{
								Type: BlockText,
								Text: "[Your previous response hit the output token limit during thinking before producing any text or tool call. Do not repeat lengthy reasoning; proceed directly with the next concise tool call or answer.]",
							}},
						})
						cfg.SessionStore.SaveAsync(sess)
						continue
					}
					rollbackThinkingOnly()
					return result, fmt.Errorf("response truncated: reached output token limit (%d output tokens) during thinking before producing any text or tool call; lower reasoning effort or break the task into smaller steps", resp.Usage.OutputTokens)

				default:
					if maxTokenContinuations < maxTokenContinueLimit {
						maxTokenContinuations++
						if continuationBuf.Len() == 0 {
							continuationBuf.WriteString(stepText)
						}
						sess.Messages = append(sess.Messages, Message{
							Role: RoleUser,
							Content: []ContentBlock{{
								Type: BlockText,
								Text: "[Continue seamlessly from where your previous response was cut off at the output token limit. Do not repeat already-written text.]",
							}},
						})
						cfg.SessionStore.SaveAsync(sess)
						continue
					}
					return result, fmt.Errorf("response truncated: reached output token limit after %d continuation attempts", maxTokenContinuations)
				}
			}
			if stepText == "" {
				if thinkingOnlyRollbackIdx < 0 {
					thinkingOnlyRollbackIdx = preAppendIdx
				}
				if thinkingOnlyContinuations < maxThinkingOnlyContinueLimit {
					thinkingOnlyContinuations++
					sess.Messages = append(sess.Messages, Message{
						Role: RoleUser,
						Content: []ContentBlock{{
							Type: BlockText,
							Text: "[Your previous response ended after thinking without producing any text or tool call. Proceed directly with the next tool call or final answer.]",
						}},
					})
					cfg.SessionStore.SaveAsync(sess)
					continue
				}
				rollbackThinkingOnly()
				return result, errors.New("provider ended turn after thinking without producing any text or tool call")
			}
			return result, nil
		}

		continuationBuf.Reset()
		maxTokenContinuations = 0
		pauseTurnContinuations = 0

		// Execute tool calls: contiguous read-only runs execute in parallel (reusing any
		// speculative pre-execution started during SSE streaming); mutating/interactive calls run sequentially.
		toolResults, planCleared, approvedPlan, targetMode := executeToolBatchWithPreExec(ctx, cfg, currentAccessMode, toolCalls, steer, cb, preExec)
		preExec.Abort()
		preExec = nil
		result.ToolSteps += len(toolCalls)
		for _, tc := range toolCalls {
			if isStrictlyReadOnlyToolCall(cfg.Registry, tc) {
				result.ReadOnlyToolSteps++
			}
		}

		for _, tr := range toolResults {
			sess.Messages = append(sess.Messages, tr)
		}
		if hadTruncatedTools {
			sess.Messages = append(sess.Messages, Message{
				Role: RoleUser,
				Content: []ContentBlock{{
					Type: BlockText,
					Text: fmt.Sprintf("[Harness note] Your trailing tool call (%s) was truncated at the output token limit before completing and was skipped. Continue using the completed tool results above, and re-issue that call in smaller steps if still needed.", strings.Join(resp.TruncatedToolCalls, ", ")),
				}},
			})
		}
		cfg.SessionStore.SaveAsync(sess)

		if targetMode != "" {
			currentAccessMode = targetMode
			cfg.ToolEnv.AccessMode = targetMode
		}
		if planCleared {
			result.PlanApprovedClearContext = true
			result.ApprovedPlan = approvedPlan
			result.TargetAccessMode = targetMode
			return result, nil
		}

		// Doom-loop guard: detect repeated identical or consecutively failing tool calls.
		// Exempt legitimate blocking bash_status polls (wait_seconds > 0 while the job is running)
		// so long-running background builds/tests can be monitored without premature abort.
		if isExemptPollingBatch(toolCalls, toolResults) {
			lastCallSig = ""
			repeatCallCount = 0
			lastFailSig = ""
			repeatFailCount = 0
		} else {
			batchSig := toolBatchSignature(toolCalls)
			if batchSig == lastCallSig {
				repeatCallCount++
			} else {
				lastCallSig = batchSig
				repeatCallCount = 1
			}
			allFailed := len(toolResults) > 0
			for _, tr := range toolResults {
				if !tr.IsError {
					allFailed = false
					break
				}
			}
			if allFailed && batchSig == lastFailSig {
				repeatFailCount++
			} else if allFailed {
				lastFailSig = batchSig
				repeatFailCount = 1
			} else {
				lastFailSig = ""
				repeatFailCount = 0
			}

			if repeatCallCount >= doomLoopAbortThreshold || repeatFailCount >= doomLoopAbortThreshold {
				return result, fmt.Errorf("agent loop stopped: repeated identical tool call (%s) %d times without progress", toolCalls[0].Name, max(repeatCallCount, repeatFailCount))
			}
			if repeatFailCount == doomLoopWarnThreshold || repeatCallCount == doomLoopWarnThreshold+1 {
				sess.Messages = append(sess.Messages, Message{
					Role: RoleUser,
					Content: []ContentBlock{{
						Type: BlockText,
						Text: fmt.Sprintf("[Harness guard] You have repeated the same tool call (%s) %d times in a row without progress. Stop repeating the exact same call; inspect the root cause with a different approach (re-read the file, adjust arguments, or try another tool), or report the blocker clearly.", toolCalls[0].Name, max(repeatCallCount, repeatFailCount)),
					}},
				})
				cfg.SessionStore.SaveAsync(sess)
			}
		}

		// Inject any live steering messages right after the tool results before the next LLM step.
		if steered := steer.Drain(); len(steered) > 0 {
			sess.Messages = append(sess.Messages, buildSteerMessage(steered))
			cfg.SessionStore.SaveAsync(sess)
		}
	}

	rollbackThinkingOnly()
	return result, fmt.Errorf("agent loop reached maximum step limit (%d)", maxSteps)
}

// isParallelSafeToolCall reports whether tc may run concurrently with neighbouring read-only calls.
// Bash is mutating in general, but a command the shell parser proves read-only (git status, grep,
// sed -n, cat …) runs in parallel under full access, where no approval card is shown.
func isParallelSafeToolCall(reg *ToolRegistry, tc ContentBlock, accessMode model.AccessMode) bool {
	def, _, ok := reg.Get(tc.Name)
	if !ok || tc.Name == "ask_user" || tc.Name == "submit_plan" {
		return false
	}
	if tc.Name == "bash" {
		if accessMode != model.AccessFullAccess {
			return false
		}
		var bashArgs struct {
			Command         string `json:"command"`
			RunInBackground bool   `json:"run_in_background"`
		}
		if json.Unmarshal(tc.Arguments, &bashArgs) != nil || bashArgs.RunInBackground {
			return false
		}
		return isReadOnlyBashCommand(bashArgs.Command)
	}
	if tc.Name == "subagent" {
		var subArgs struct {
			ReadOnly     bool `json:"read_only"`
			ParallelSafe bool `json:"parallel_safe"`
		}
		return json.Unmarshal(tc.Arguments, &subArgs) == nil && (subArgs.ReadOnly || subArgs.ParallelSafe)
	}
	if tc.Name == "mcp__morph-plugins__morph_plugin_call" {
		var callArgs struct {
			Name     string `json:"name"`
			Provider string `json:"provider"`
			Tool     string `json:"tool"`
		}
		if json.Unmarshal(tc.Arguments, &callArgs) == nil {
			target := strings.TrimSpace(callArgs.Name)
			if target == "" && strings.TrimSpace(callArgs.Provider) != "" && strings.TrimSpace(callArgs.Tool) != "" {
				prov := strings.ToLower(strings.TrimSpace(callArgs.Provider))
				tool := strings.TrimSpace(callArgs.Tool)
				if strings.HasPrefix(strings.ToLower(tool), prov+"_") {
					target = tool
				} else {
					target = prov + "_" + tool
				}
			}
			return isStrictlyReadOnlyPluginTarget(target)
		}
		return false
	}
	return def.ReadOnly
}

// isStrictlyReadOnlyToolCall reports whether tc is genuinely side-effect-free (excluding writable
// parallel_safe subagents and file edits) for refusal-handoff accounting in ReadOnlyToolSteps.
func isStrictlyReadOnlyToolCall(reg *ToolRegistry, tc ContentBlock) bool {
	if tc.Name == "subagent" {
		var subArgs struct {
			ReadOnly bool `json:"read_only"`
		}
		return json.Unmarshal(tc.Arguments, &subArgs) == nil && subArgs.ReadOnly
	}
	return isParallelSafeToolCall(reg, tc, model.AccessFullAccess)
}

func isExemptPollingBatch(toolCalls []ContentBlock, toolResults []Message) bool {
	if len(toolCalls) == 0 || len(toolCalls) != len(toolResults) {
		return false
	}
	for i, tc := range toolCalls {
		if tc.Name != "bash_status" {
			return false
		}
		var args struct {
			WaitSeconds int `json:"wait_seconds"`
		}
		if json.Unmarshal(tc.Arguments, &args) != nil || args.WaitSeconds <= 0 {
			return false
		}
		tr := toolResults[i]
		if tr.IsError || !isRunningBashStatusOutput(tr.TextContent()) {
			return false
		}
	}
	return true
}

func isRunningBashStatusOutput(text string) bool {
	firstLine, _, _ := strings.Cut(strings.TrimSpace(text), "\n")
	low := strings.ToLower(firstLine)
	return strings.Contains(low, "running") && !strings.Contains(low, "exited")
}

func normalizeComparablePath(p string) string {
	clean := filepath.Clean(p)
	if runtime.GOOS == "darwin" || runtime.GOOS == "windows" {
		return strings.ToLower(clean)
	}
	return clean
}

// extractNormalizedToolPath extracts and canonicalizes the `path` argument of file tools (`read`,
// `edit`, `write`). Returns ok=false if missing, unparseable, or unable to resolve safely.
func extractNormalizedToolPath(workspace string, tc ContentBlock) (string, bool) {
	var args struct {
		Path string `json:"path"`
	}
	if err := json.Unmarshal(tc.Arguments, &args); err != nil {
		return "", false
	}
	raw := strings.TrimSpace(args.Path)
	if raw == "" {
		return "", false
	}
	resolved, err := resolveToolPath(workspace, raw)
	if err != nil || resolved == "" {
		return "", false
	}
	absPath, err := filepath.Abs(resolved)
	if err != nil {
		return "", false
	}
	if realPath, err := filepath.EvalSymlinks(absPath); err == nil {
		return normalizeComparablePath(realPath), true
	}
	// File may not exist yet (e.g. write creating a new file); resolve its parent directory if possible.
	if realDir, err := filepath.EvalSymlinks(filepath.Dir(absPath)); err == nil {
		return normalizeComparablePath(filepath.Join(realDir, filepath.Base(absPath))), true
	}
	return normalizeComparablePath(absPath), true
}

func allowsParallelEditWrite(accessMode model.AccessMode, hasBeforeHook bool) bool {
	if accessMode == model.AccessPlan {
		return false
	}
	return accessMode == model.AccessFullAccess || !hasBeforeHook
}

func canParallelEditWrite(reg *ToolRegistry, tc ContentBlock, accessMode model.AccessMode, workspace string, hasBeforeHook bool) (string, bool) {
	if reg == nil || (tc.Name != "edit" && tc.Name != "write") {
		return "", false
	}
	if !allowsParallelEditWrite(accessMode, hasBeforeHook) {
		return "", false
	}
	if _, _, ok := reg.Get(tc.Name); !ok {
		return "", false
	}
	return extractNormalizedToolPath(workspace, tc)
}

func subagentCallParallelInfo(baseWorkspace string, tc ContentBlock) (readOnly, parallelSafe bool, normWS string) {
	var subArgs struct {
		ReadOnly      bool   `json:"read_only"`
		ParallelSafe  bool   `json:"parallel_safe"`
		WorkspacePath string `json:"workspace_path"`
	}
	_ = json.Unmarshal(tc.Arguments, &subArgs)
	override := strings.TrimSpace(subArgs.WorkspacePath)
	if override == "" || override == "." {
		if strings.TrimSpace(baseWorkspace) != "" {
			if abs, err := filepath.Abs(baseWorkspace); err == nil {
				if realPath, err := filepath.EvalSymlinks(abs); err == nil {
					return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(realPath)
				}
				return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(abs)
			}
			return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(baseWorkspace)
		}
		return subArgs.ReadOnly, subArgs.ParallelSafe, "."
	}
	resolved, err := resolveToolPath(baseWorkspace, override)
	if err != nil {
		return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(override)
	}
	if abs, err := filepath.Abs(resolved); err == nil {
		if realPath, err := filepath.EvalSymlinks(abs); err == nil {
			return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(realPath)
		}
		return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(abs)
	}
	return subArgs.ReadOnly, subArgs.ParallelSafe, normalizeComparablePath(resolved)
}

func stepContextTokens(provider model.Provider, customProto model.CustomProviderProtocol, u Usage) int64 {
	// Anthropic's input_tokens excludes cache_read/cache_creation tokens; OpenAI/Codex/DeepSeek
	// prompt_tokens/input_tokens already includes cached_tokens.
	isAnthropic := provider == model.ProviderClaude || customProto == model.ProtocolAnthropic
	if isAnthropic {
		return u.InputTokens + u.CacheReadTokens + u.CacheWriteTokens + u.OutputTokens
	}
	promptTotal := max(u.InputTokens, u.CacheReadTokens)
	return promptTotal + u.CacheWriteTokens + u.OutputTokens
}

func toolBatchSignature(toolCalls []ContentBlock) string {
	var b strings.Builder
	for i, tc := range toolCalls {
		if i > 0 {
			b.WriteByte('|')
		}
		b.WriteString(tc.Name)
		b.WriteByte(':')
		b.WriteString(strings.TrimSpace(string(tc.Arguments)))
	}
	return b.String()
}

func executeToolBatch(
	ctx context.Context,
	cfg LoopConfig,
	accessMode model.AccessMode,
	toolCalls []ContentBlock,
	steer *SteerQueue,
	cb LoopCallbacks,
) (results []Message, planCleared bool, approvedPlan string, targetMode model.AccessMode) {
	return executeToolBatchWithPreExec(ctx, cfg, accessMode, toolCalls, steer, cb, nil)
}

func executeToolBatchWithPreExec(
	ctx context.Context,
	cfg LoopConfig,
	accessMode model.AccessMode,
	toolCalls []ContentBlock,
	steer *SteerQueue,
	cb LoopCallbacks,
	preExec *streamingToolExecutor,
) (results []Message, planCleared bool, approvedPlan string, targetMode model.AccessMode) {
	results = make([]Message, len(toolCalls))

	collectPreExec := func(tc ContentBlock, entry *preExecEntry) (ToolOutput, bool) {
		if entry == nil {
			return ToolOutput{}, false
		}
		if cb.OnToolStart != nil {
			cb.OnToolStart(tc, entry.def)
		}
		if cb.OnToolProgress != nil {
			entry.setLiveProgress(func(stdout, stderr string) {
				cb.OnToolProgress(tc, stdout, stderr)
			})
		}
		<-entry.done
		if entry.aborted {
			return ToolOutput{}, false
		}
		if cb.OnToolEnd != nil {
			cb.OnToolEnd(tc, entry.def, entry.out)
		}
		if !entry.blocked && cb.OnAfterTool != nil {
			cb.OnAfterTool(ctx, tc, entry.def, entry.out)
		}
		return entry.out, true
	}

	runOne := func(idx int, tc ContentBlock) ToolOutput {
		if preExec != nil {
			if entry := preExec.Take(tc); entry != nil {
				if out, ok := collectPreExec(tc, entry); ok {
					return out
				}
			}
		}

		def, handler, ok := cfg.Registry.Get(tc.Name)
		if !ok {
			return toolErr("unknown tool %q", tc.Name)
		}

		// Plan mode hard read-only guard on mutating tools.
		if accessMode == model.AccessPlan && def.Mutating {
			out := toolErr("Plan mode is active (read-only). Present your plan via 'submit_plan' before making edits or running commands.")
			if cb.OnToolStart != nil {
				cb.OnToolStart(tc, def)
			}
			if cb.OnToolEnd != nil {
				cb.OnToolEnd(tc, def, out)
			}
			return out
		}

		// Blocked shell commands fail before the approval gate, so the user is never asked to
		// approve a command the bash tool would refuse anyway.
		if tc.Name == "bash" {
			var bashArgs struct {
				Command string `json:"command"`
			}
			if json.Unmarshal(tc.Arguments, &bashArgs) == nil {
				if err := checkBashCommandSafety(bashArgs.Command); err != nil {
					out := toolErr("%v", err)
					if cb.OnToolStart != nil {
						cb.OnToolStart(tc, def)
					}
					if cb.OnToolEnd != nil {
						cb.OnToolEnd(tc, def, out)
					}
					return out
				}
			}
		}

		// Give each subagent call an independent per-worker timeout (default 10m if parent context
		// has no shorter deadline) so a stalled worker times out on its own without cancelling siblings.
		callCtx := ctx
		if tc.Name == "subagent" && defaultSubagentTimeout > 0 {
			var cancelSub context.CancelFunc
			callCtx, cancelSub = context.WithTimeout(ctx, defaultSubagentTimeout)
			defer cancelSub()
		}

		// Approval gate + PreToolUse hooks.
		if cb.OnBeforeTool != nil {
			dec := cb.OnBeforeTool(callCtx, tc, def, accessMode)
			if !dec.Allowed {
				reason := strings.TrimSpace(dec.Reason)
				if reason == "" {
					reason = "Tool execution blocked."
				}
				out := toolErr("%s", reason)
				if cb.OnToolStart != nil {
					cb.OnToolStart(tc, def)
				}
				if cb.OnToolEnd != nil {
					cb.OnToolEnd(tc, def, out)
				}
				return out
			}
		}

		if cb.OnToolStart != nil {
			cb.OnToolStart(tc, def)
		}

		env := cfg.ToolEnv
		env.AccessMode = accessMode
		env.ToolCallID = tc.ID
		if steer != nil {
			env.SteerPending = steer.HasPending
		}
		if cb.OnToolProgress != nil {
			env.OnProgress = func(stdout, stderr string) {
				cb.OnToolProgress(tc, stdout, stderr)
			}
		}

		args := tc.Arguments
		if len(args) == 0 {
			args = json.RawMessage(`{}`)
		}
		out := handler(callCtx, env, args)

		if cb.OnToolEnd != nil {
			cb.OnToolEnd(tc, def, out)
		}
		if cb.OnAfterTool != nil {
			cb.OnAfterTool(callCtx, tc, def, out)
		}
		return out
	}

	// Hybrid execution: contiguous runs of parallel-safe tools, distinct-workspace/parallel_safe
	// subagents, or distinct-path edit/write calls (under Full Access or no approval hook) execute
	// in parallel while preserving result order; overlapping/mutating/interactive calls run serially.
	i := 0
	for i < len(toolCalls) {
		if i > 0 && steer.HasPending() {
			for j := i; j < len(toolCalls); j++ {
				results[j] = Message{
					Role:       RoleToolResult,
					ToolCallID: toolCalls[j].ID,
					ToolName:   toolCalls[j].Name,
					IsError:    true,
					Content:    []ContentBlock{{Type: BlockText, Text: "[Skipped because user sent new steering instructions.]"}},
				}
			}
			break
		}
		if ctx.Err() != nil {
			for j := i; j < len(toolCalls); j++ {
				results[j] = Message{
					Role:       RoleToolResult,
					ToolCallID: toolCalls[j].ID,
					ToolName:   toolCalls[j].Name,
					IsError:    true,
					Content:    []ContentBlock{{Type: BlockText, Text: "[Cancelled.]"}},
				}
			}
			break
		}

		// 1. Contiguous parallel-safe run (read-only tools + read_only/parallel_safe subagents).
		roEnd := i
		for roEnd < len(toolCalls) && isParallelSafeToolCall(cfg.Registry, toolCalls[roEnd], accessMode) {
			roEnd++
		}

		// 2. Contiguous subagent run combining read_only, parallel_safe, and distinct workspace_path workers.
		subEnd := i
		if toolCalls[i].Name == "subagent" {
			seenWS := make(map[string]bool)
			for subEnd < len(toolCalls) && toolCalls[subEnd].Name == "subagent" {
				readOnly, parallelSafe, normWS := subagentCallParallelInfo(cfg.ToolEnv.WorkspacePath, toolCalls[subEnd])
				if !readOnly {
					if !parallelSafe && seenWS[normWS] {
						break
					}
					seenWS[normWS] = true
				}
				subEnd++
			}
		}

		// 3. Contiguous independent edit/write run targeting distinct normalized file paths.
		editEnd := i
		if p0, ok := canParallelEditWrite(cfg.Registry, toolCalls[i], accessMode, cfg.ToolEnv.WorkspacePath, cb.OnBeforeTool != nil); ok {
			seenPaths := map[string]bool{p0: true}
			editEnd = i + 1
			for editEnd < len(toolCalls) {
				pk, ok := canParallelEditWrite(cfg.Registry, toolCalls[editEnd], accessMode, cfg.ToolEnv.WorkspacePath, cb.OnBeforeTool != nil)
				if !ok || seenPaths[pk] {
					break
				}
				seenPaths[pk] = true
				editEnd++
			}
		}

		runEnd := max(roEnd, max(subEnd, editEnd))
		if runEnd-i >= 2 {
			roSem := make(chan struct{}, maxParallelReadOnlyTools)
			subSem := make(chan struct{}, maxParallelSubagents)
			var wg sync.WaitGroup
			for j := i; j < runEnd; j++ {
				preEntry := preExec.Take(toolCalls[j])
				wg.Add(1)
				go func(idx int, call ContentBlock, entry *preExecEntry) {
					defer wg.Done()
					if entry != nil {
						if out, ok := collectPreExec(call, entry); ok {
							results[idx] = toolOutputToMessage(call, out)
							return
						}
					}
					targetSem := roSem
					if call.Name == "subagent" {
						targetSem = subSem
					}
					select {
					case targetSem <- struct{}{}:
						defer func() { <-targetSem }()
					case <-ctx.Done():
						results[idx] = Message{
							Role:       RoleToolResult,
							ToolCallID: call.ID,
							ToolName:   call.Name,
							IsError:    true,
							Content:    []ContentBlock{{Type: BlockText, Text: "[Cancelled.]"}},
						}
						return
					}
					if ctx.Err() != nil {
						results[idx] = Message{
							Role:       RoleToolResult,
							ToolCallID: call.ID,
							ToolName:   call.Name,
							IsError:    true,
							Content:    []ContentBlock{{Type: BlockText, Text: "[Cancelled.]"}},
						}
						return
					}
					out := runOne(idx, call)
					results[idx] = toolOutputToMessage(call, out)
				}(j, toolCalls[j], preEntry)
			}
			wg.Wait()
			i = runEnd
			continue
		}

		// Single read-only or mutating/interactive tool call: execute sequentially.
		tc := toolCalls[i]
		out := runOne(i, tc)
		results[i] = toolOutputToMessage(tc, out)
		if out.PlanApproved {
			targetMode = out.TargetAccessMode
			approvedPlan = out.ApprovedPlan
			if out.ClearContext {
				planCleared = true
				for j := i + 1; j < len(toolCalls); j++ {
					results[j] = Message{
						Role:       RoleToolResult,
						ToolCallID: toolCalls[j].ID,
						ToolName:   toolCalls[j].Name,
						Content:    []ContentBlock{{Type: BlockText, Text: "[Plan approved; starting fresh implementation session.]"}},
					}
				}
				return results, true, approvedPlan, targetMode
			}
		}
		i++
	}
	return results, false, approvedPlan, targetMode
}

func toolOutputToMessage(tc ContentBlock, out ToolOutput) Message {
	blocks := out.Blocks
	if len(blocks) == 0 {
		blocks = []ContentBlock{{Type: BlockText, Text: "(ok)"}}
	} else {
		blocks = capInlineToolOutputBlocks(blocks)
	}
	return Message{
		Role:       RoleToolResult,
		ToolCallID: tc.ID,
		ToolName:   tc.Name,
		IsError:    out.IsError,
		Content:    blocks,
	}
}

func capInlineToolOutputBlocks(blocks []ContentBlock) []ContentBlock {
	totalTextBytes := 0
	textBlockCount := 0
	for _, b := range blocks {
		if b.Type == BlockText && b.Text != "" {
			if textBlockCount > 0 {
				totalTextBytes++ // newline joiner
			}
			totalTextBytes += len(b.Text)
			textBlockCount++
		}
	}
	if totalTextBytes <= maxInlineToolOutputBytes {
		return blocks
	}

	var combined strings.Builder
	combined.Grow(totalTextBytes)
	var nonText []ContentBlock
	first := true
	for _, b := range blocks {
		if b.Type == BlockText {
			if b.Text == "" {
				continue
			}
			if !first {
				combined.WriteByte('\n')
			}
			first = false
			combined.WriteString(b.Text)
		} else {
			nonText = append(nonText, b)
		}
	}
	fullText := combined.String()
	if alreadySpilledNearCap(fullText) {
		return blocks
	}

	cappedText := capAndSpillInlineToolText(fullText)
	outBlocks := make([]ContentBlock, 0, 1+len(nonText))
	outBlocks = append(outBlocks, ContentBlock{Type: BlockText, Text: cappedText})
	outBlocks = append(outBlocks, nonText...)
	return outBlocks
}

func alreadySpilledNearCap(text string) bool {
	if len(text) > maxInlineToolOutputBytes+1024 {
		return false
	}
	return strings.Contains(text, "full output saved to ") ||
		(strings.Contains(text, "saved to ") && strings.Contains(text, "truncated"))
}

func trimUTF8PrefixBytes(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	i := maxBytes
	for i > 0 && !utf8.RuneStart(s[i]) {
		i--
	}
	return s[:i]
}

func trimUTF8SuffixBytes(s string, maxBytes int) string {
	if len(s) <= maxBytes {
		return s
	}
	i := len(s) - maxBytes
	for i < len(s) && !utf8.RuneStart(s[i]) {
		i++
	}
	return s[i:]
}

func spillToolOutputToTempFile(text string) string {
	f, err := os.CreateTemp("", "morphcode-tool-*.txt")
	if err != nil {
		return ""
	}
	path := f.Name()
	_ = f.Chmod(0o600)
	_, wErr := f.WriteString(text)
	cErr := f.Close()
	if wErr != nil || cErr != nil {
		_ = os.Remove(path)
		return ""
	}
	return path
}

func capAndSpillInlineToolText(fullText string) string {
	head := trimUTF8PrefixBytes(fullText, inlineToolOutputHeadBytes)
	tail := trimUTF8SuffixBytes(fullText, inlineToolOutputTailBytes)
	omitted := len(fullText) - len(head) - len(tail)
	if omitted <= 0 {
		return fullText
	}
	spilledPath := spillToolOutputToTempFile(fullText)
	if spilledPath != "" {
		return fmt.Sprintf("%s\n... [%d bytes omitted] ...\n%s\n[truncated %d bytes; full output saved to %s; inspect with read/grep]",
			head, omitted, tail, len(fullText), spilledPath)
	}
	return fmt.Sprintf("%s\n... [%d bytes omitted] ...\n%s\n[truncated %d bytes]",
		head, omitted, tail, len(fullText))
}

func buildSteerMessage(items []SteerInput) Message {
	var blocks []ContentBlock
	var texts []string
	for _, it := range items {
		if t := strings.TrimSpace(it.Prompt); t != "" {
			texts = append(texts, t)
		}
		for _, img := range it.Images {
			if data, mimeType, ok := encodeSteerImage(img); ok {
				blocks = append(blocks, ContentBlock{
					Type:     BlockImage,
					MimeType: mimeType,
					Data:     data,
				})
			}
		}
	}
	if len(texts) > 0 {
		blocks = append([]ContentBlock{{
			Type: BlockText,
			Text: "[User steering update]\n" + strings.Join(texts, "\n"),
		}}, blocks...)
	}
	if len(blocks) == 0 {
		blocks = []ContentBlock{{Type: BlockText, Text: "[User steering update]"}}
	}
	return Message{Role: RoleUser, Content: blocks}
}

func encodeSteerImage(img model.ImageInput) (data string, mimeType string, ok bool) {
	mimeType = strings.TrimSpace(img.MimeType)
	if b64 := strings.TrimSpace(img.DataBase64); b64 != "" {
		if mimeType == "" {
			mimeType = "image/png"
		}
		return b64, mimeType, true
	}
	if p := strings.TrimSpace(img.Path); p != "" {
		raw, err := os.ReadFile(p)
		if err != nil || len(raw) == 0 {
			return "", "", false
		}
		if mimeType == "" {
			mimeType = mime.TypeByExtension(strings.ToLower(filepath.Ext(p)))
			if mimeType == "" {
				mimeType = "image/png"
			}
		}
		return base64.StdEncoding.EncodeToString(raw), mimeType, true
	}
	return "", "", false
}
