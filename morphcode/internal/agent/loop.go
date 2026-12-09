package agent

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultMaxLoopSteps       = 80
	maxParallelReadOnlyTools  = 6
	defaultAutoCompactPct     = 80
	maxTransientStepRetries      = 2
	maxTokenContinueLimit        = 2
	maxThinkingOnlyContinueLimit = 1
	maxPauseTurnContinueLimit    = 3
	compactionCooldownSteps      = 6
	doomLoopWarnThreshold     = 3
	doomLoopAbortThreshold    = 6
)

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
	OnTextDelta     func(delta string)
	OnTextEnd       func()
	OnThinkingDelta func(delta string)
	OnToolStart     func(tc ContentBlock, def ToolDef)
	OnToolProgress  func(tc ContentBlock, stdout, stderr string)
	OnToolEnd       func(tc ContentBlock, def ToolDef, out ToolOutput)
	OnUsage         func(stepUsage Usage, contextTokens int64, totalSteps int)
	// OnBeforeTool decides whether a tool call may run. mode is the turn's access mode at that call, which an
	// approved plan can change mid-turn, so a gate reads it here rather than from the mode the turn started in.
	OnBeforeTool    func(ctx context.Context, tc ContentBlock, def ToolDef, mode model.AccessMode) BeforeToolDecision
	OnAfterTool     func(ctx context.Context, tc ContentBlock, def ToolDef, out ToolOutput)
	OnCompacted     func(summary string)
}

// LoopConfig controls one complete multi-step Go agent turn.
type LoopConfig struct {
	Stream                  StreamFunc
	BaseRequest             LLMRequest
	Registry                *ToolRegistry
	ToolEnv                 ToolEnv
	AccessMode              model.AccessMode
	ContextWindow           int64
	AutoCompactEnabled      bool
	AutoCompactThresholdPct int
	MaxSteps                int
	SessionStore            *SessionStore
	// DynamicContextFunc, when set, refreshes req.DynamicContext before each LLM step so volatile
	// state (todos, git branch, access mode) stays up-to-date without mutating the cached SystemPrompt.
	DynamicContextFunc      func(accessMode model.AccessMode) string
}

// LoopResult summarizes the completed turn for TurnResult construction.
type LoopResult struct {
	ResponseText             string
	ActualModel              string
	TotalUsage               Usage
	LastContextTokens        int64
	ToolSteps                int
	RateLimited              bool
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
	maxSteps := cfg.MaxSteps
	if maxSteps <= 0 {
		maxSteps = defaultMaxLoopSteps
	}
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

	sess.Messages = append(sess.Messages, userMsg)
	_ = cfg.SessionStore.Save(sess)

	result := &LoopResult{
		ActualModel: cfg.BaseRequest.WireModel,
	}
	currentAccessMode := cfg.AccessMode
	lastCompactionStep := -compactionCooldownSteps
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
			_ = cfg.SessionStore.Save(sess)
		}
	}

	for step := 0; step < maxSteps; step++ {
		if ctx.Err() != nil {
			rollbackThinkingOnly()
			return result, ctx.Err()
		}

		stepDynamicCtx := cfg.BaseRequest.DynamicContext
		if cfg.DynamicContextFunc != nil {
			stepDynamicCtx = cfg.DynamicContextFunc(currentAccessMode)
		}

		// Two-stage proactive context management before approaching the model's context window:
		// Stage 1: zero-cost micro-compaction of bulky older tool results.
		// Stage 2: LLM summary compaction if context still exceeds the threshold.
		if cfg.AutoCompactEnabled {
			estTokens := EstimateMessagesTokens(sess.Messages) + EstimateMessagesTokens([]Message{{
				Role:    RoleUser,
				Content: []ContentBlock{{Type: BlockText, Text: cfg.BaseRequest.SystemPrompt + "\n" + stepDynamicCtx}},
			}})
			curTokens := estTokens
			if result.LastContextTokens > curTokens {
				curTokens = result.LastContextTokens
			}
			threshold := contextWindow * int64(compactPct) / 100
			microThreshold := threshold * 75 / 100
			if curTokens >= microThreshold && len(sess.Messages) > defaultMicroCompactKeepRecent {
				if pruned, nPruned, _ := MicroCompactMessages(sess.Messages, defaultMicroCompactKeepRecent, defaultMicroCompactMinBytes); nPruned > 0 {
					sess.Messages = pruned
					_ = cfg.SessionStore.Save(sess)
					// Re-estimate after micro-compaction; reset LastContextTokens so we don't over-trigger stage 2.
					curTokens = EstimateMessagesTokens(sess.Messages) + EstimateMessagesTokens([]Message{{
						Role:    RoleUser,
						Content: []ContentBlock{{Type: BlockText, Text: cfg.BaseRequest.SystemPrompt + "\n" + stepDynamicCtx}},
					}})
					result.LastContextTokens = curTokens
				}
			}
			if curTokens >= threshold && step-lastCompactionStep >= compactionCooldownSteps && len(sess.Messages) > 8 {
				if compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, cfg.BaseRequest, sess.Messages, 6); cErr == nil && summary != "" {
					sess.Messages = compacted
					sess.CompactionCount++
					sess.BaseReasoningEffort = turnEffort
					sess.LastReasoningEffort = turnEffort
					lastCompactionStep = step
					result.LastContextTokens = EstimateMessagesTokens(sess.Messages)
					_ = cfg.SessionStore.Save(sess)
					if cb.OnCompacted != nil {
						cb.OnCompacted(summary)
					}
				}
			}
		}

		req := cfg.BaseRequest
		req.BaseReasoningEffort = sess.BaseReasoningEffort
		req.DynamicContext = stepDynamicCtx
		req.Messages = sess.Messages
		req.Tools = cfg.Registry.Definitions()

		var resp *LLMResponse
		var stepErr error
		overflowRecoveredThisStep := false

		for attempt := 0; attempt <= maxTransientStepRetries; attempt++ {
			emittedAny := false
			resp, stepErr = cfg.Stream(ctx, req, StreamCallbacks{
				OnTextDelta: func(d string) {
					emittedAny = true
					if cb.OnTextDelta != nil {
						cb.OnTextDelta(d)
					}
				},
				OnThinkingDelta: func(d string) {
					emittedAny = true
					if cb.OnThinkingDelta != nil {
						cb.OnThinkingDelta(d)
					}
				},
			})
			if stepErr == nil {
				break
			}
			var pErr *ProviderError
			if errors.As(stepErr, &pErr) {
				if pErr.RateLimited {
					result.RateLimited = true
				}
				// Automatic context-overflow recovery: try micro-compaction first, then LLM compaction.
				if pErr.ContextOverflow && !overflowRecoveredThisStep && len(sess.Messages) > 4 {
					overflowRecoveredThisStep = true
					if pruned, nPruned, saved := MicroCompactMessages(sess.Messages, 4, 1024); nPruned > 0 && saved > 8192 {
						sess.Messages = pruned
						req.Messages = sess.Messages
						_ = cfg.SessionStore.Save(sess)
						continue
					}
					if compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, cfg.BaseRequest, sess.Messages, 4); cErr == nil && summary != "" {
						sess.Messages = compacted
						sess.CompactionCount++
						sess.BaseReasoningEffort = turnEffort
						sess.LastReasoningEffort = turnEffort
						req.BaseReasoningEffort = sess.BaseReasoningEffort
						lastCompactionStep = step
						req.Messages = sess.Messages
						_ = cfg.SessionStore.Save(sess)
						if cb.OnCompacted != nil {
							cb.OnCompacted(summary)
						}
						continue
					}
				}
				if pErr.Retryable && !emittedAny && attempt < maxTransientStepRetries {
					select {
					case <-ctx.Done():
						rollbackThinkingOnly()
						return result, ctx.Err()
					case <-time.After(time.Duration(attempt+1) * 1500 * time.Millisecond):
						continue
					}
				}
			}
			break
		}
		if stepErr != nil {
			rollbackThinkingOnly()
			return result, stepErr
		}
		if resp == nil {
			rollbackThinkingOnly()
			return result, errors.New("provider returned empty response")
		}
		if resp.ActualModel != "" {
			result.ActualModel = resp.ActualModel
		}

		// Accumulate token usage & report live context size.
		result.TotalUsage.InputTokens += resp.Usage.InputTokens
		result.TotalUsage.OutputTokens += resp.Usage.OutputTokens
		result.TotalUsage.CacheReadTokens += resp.Usage.CacheReadTokens
		result.TotalUsage.CacheWriteTokens += resp.Usage.CacheWriteTokens
		result.TotalUsage.TotalTokens += resp.Usage.TotalTokens
		stepContext := stepContextTokens(req.Provider, req.CustomProtocol, resp.Usage)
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

		sess.Messages = append(sess.Messages, resp.Message)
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
		_ = cfg.SessionStore.Save(sess)

		if len(toolCalls) == 0 {
			// Check if live user steering arrived while the model was answering.
			if steered := steer.Drain(); len(steered) > 0 {
				continuationBuf.Reset()
				maxTokenContinuations = 0
				thinkingOnlyContinuations = 0
				thinkingOnlyRollbackIdx = -1
				pauseTurnContinuations = 0
				sess.Messages = append(sess.Messages, buildSteerMessage(steered))
				_ = cfg.SessionStore.Save(sess)
				continue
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
					_ = cfg.SessionStore.Save(sess)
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
						_ = cfg.SessionStore.Save(sess)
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
						_ = cfg.SessionStore.Save(sess)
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
						_ = cfg.SessionStore.Save(sess)
						continue
					}
					return result, fmt.Errorf("response truncated: reached output token limit after %d continuation attempts", maxTokenContinuations)
				}
			}
			return result, nil
		}

		continuationBuf.Reset()
		maxTokenContinuations = 0
		pauseTurnContinuations = 0

		// Execute tool calls: contiguous read-only runs execute in parallel; mutating/interactive calls run sequentially.
		toolResults, planCleared, approvedPlan, targetMode := executeToolBatch(ctx, cfg, currentAccessMode, toolCalls, steer, cb)
		result.ToolSteps += len(toolCalls)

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
		_ = cfg.SessionStore.Save(sess)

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
			_ = cfg.SessionStore.Save(sess)
		}

		// Inject any live steering messages right after the tool results before the next LLM step.
		if steered := steer.Drain(); len(steered) > 0 {
			sess.Messages = append(sess.Messages, buildSteerMessage(steered))
			_ = cfg.SessionStore.Save(sess)
		}
	}

	rollbackThinkingOnly()
	return result, fmt.Errorf("agent loop reached maximum step limit (%d)", maxSteps)
}

func isParallelSafeToolCall(reg *ToolRegistry, tc ContentBlock) bool {
	def, _, ok := reg.Get(tc.Name)
	if !ok || tc.Name == "ask_user" || tc.Name == "submit_plan" {
		return false
	}
	if tc.Name == "subagent" {
		var subArgs struct {
			ReadOnly *bool `json:"read_only"`
		}
		_ = json.Unmarshal(tc.Arguments, &subArgs)
		return subArgs.ReadOnly == nil || *subArgs.ReadOnly
	}
	return def.ReadOnly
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
	results = make([]Message, len(toolCalls))

	runOne := func(idx int, tc ContentBlock) ToolOutput {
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

		// Approval gate + PreToolUse hooks.
		if cb.OnBeforeTool != nil {
			dec := cb.OnBeforeTool(ctx, tc, def, accessMode)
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
		if cb.OnToolProgress != nil {
			env.OnProgress = func(stdout, stderr string) {
				cb.OnToolProgress(tc, stdout, stderr)
			}
		}

		args := tc.Arguments
		if len(args) == 0 {
			args = json.RawMessage(`{}`)
		}
		out := handler(ctx, env, args)

		if cb.OnToolEnd != nil {
			cb.OnToolEnd(tc, def, out)
		}
		if cb.OnAfterTool != nil {
			cb.OnAfterTool(ctx, tc, def, out)
		}
		return out
	}

	// Hybrid execution: contiguous runs of read-only tool calls execute in parallel (preserving
	// result order), while mutating/interactive calls execute sequentially with steering checks.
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

		// Find contiguous read-only run starting at i.
		runEnd := i
		for runEnd < len(toolCalls) && isParallelSafeToolCall(cfg.Registry, toolCalls[runEnd]) {
			runEnd++
		}
		if runEnd-i >= 2 {
			sem := make(chan struct{}, maxParallelReadOnlyTools)
			var wg sync.WaitGroup
			for j := i; j < runEnd; j++ {
				wg.Add(1)
				go func(idx int, call ContentBlock) {
					defer wg.Done()
					sem <- struct{}{}
					defer func() { <-sem }()
					out := runOne(idx, call)
					results[idx] = toolOutputToMessage(call, out)
				}(j, toolCalls[j])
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
	}
	return Message{
		Role:       RoleToolResult,
		ToolCallID: tc.ID,
		ToolName:   tc.Name,
		IsError:    out.IsError,
		Content:    blocks,
	}
}

func buildSteerMessage(items []SteerInput) Message {
	var blocks []ContentBlock
	var texts []string
	for _, it := range items {
		if t := strings.TrimSpace(it.Prompt); t != "" {
			texts = append(texts, t)
		}
		for _, img := range it.Images {
			if img.DataBase64 != "" {
				blocks = append(blocks, ContentBlock{
					Type:     BlockImage,
					MimeType: img.MimeType,
					Data:     img.DataBase64,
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
