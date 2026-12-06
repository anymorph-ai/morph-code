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
	maxTransientStepRetries   = 2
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
	OnBeforeTool    func(ctx context.Context, tc ContentBlock, def ToolDef) BeforeToolDecision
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

	sess.Messages = append(sess.Messages, userMsg)
	_ = cfg.SessionStore.Save(sess)

	result := &LoopResult{
		ActualModel: cfg.BaseRequest.WireModel,
	}
	currentAccessMode := cfg.AccessMode
	compactedThisTurn := false

	for step := 0; step < maxSteps; step++ {
		if ctx.Err() != nil {
			return result, ctx.Err()
		}

		// Auto-compact proactively before approaching the model's context window.
		if cfg.AutoCompactEnabled && !compactedThisTurn {
			estTokens := EstimateMessagesTokens(sess.Messages) + EstimateMessagesTokens([]Message{{
				Role:    RoleUser,
				Content: []ContentBlock{{Type: BlockText, Text: cfg.BaseRequest.SystemPrompt}},
			}})
			threshold := contextWindow * int64(compactPct) / 100
			if estTokens >= threshold && len(sess.Messages) > 8 {
				if compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, cfg.BaseRequest, sess.Messages, 6); cErr == nil && summary != "" {
					sess.Messages = compacted
					sess.CompactionCount++
					compactedThisTurn = true
					_ = cfg.SessionStore.Save(sess)
					if cb.OnCompacted != nil {
						cb.OnCompacted(summary)
					}
				}
			}
		}

		req := cfg.BaseRequest
		req.Messages = sess.Messages
		req.Tools = cfg.Registry.Definitions()

		var resp *LLMResponse
		var stepErr error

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
				// Automatic context-overflow recovery: compact once and retry cleanly.
				if pErr.ContextOverflow && !compactedThisTurn && len(sess.Messages) > 4 {
					if compacted, summary, cErr := CompactMessages(ctx, cfg.Stream, cfg.BaseRequest, sess.Messages, 4); cErr == nil && summary != "" {
						sess.Messages = compacted
						sess.CompactionCount++
						compactedThisTurn = true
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
						return result, ctx.Err()
					case <-time.After(time.Duration(attempt+1) * 1500 * time.Millisecond):
						continue
					}
				}
			}
			break
		}
		if stepErr != nil {
			return result, stepErr
		}
		if resp == nil {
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
		stepContext := resp.Usage.InputTokens + resp.Usage.CacheReadTokens + resp.Usage.CacheWriteTokens + resp.Usage.OutputTokens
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

		sess.Messages = append(sess.Messages, resp.Message)
		if txt := strings.TrimSpace(resp.Message.TextContent()); txt != "" {
			result.ResponseText = txt
		}
		_ = cfg.SessionStore.Save(sess)

		toolCalls := resp.Message.ToolCalls()
		if len(toolCalls) == 0 {
			// Check if live user steering arrived while the model was answering.
			if steered := steer.Drain(); len(steered) > 0 {
				sess.Messages = append(sess.Messages, buildSteerMessage(steered))
				_ = cfg.SessionStore.Save(sess)
				continue
			}
			return result, nil
		}

		// Execute tool calls: read-only calls run in parallel, mutating/interactive calls run sequentially.
		toolResults, planCleared, approvedPlan, targetMode := executeToolBatch(ctx, cfg, currentAccessMode, toolCalls, steer, cb)
		result.ToolSteps += len(toolCalls)

		for _, tr := range toolResults {
			sess.Messages = append(sess.Messages, tr)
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

		// Inject any live steering messages right after the tool results before the next LLM step.
		if steered := steer.Drain(); len(steered) > 0 {
			sess.Messages = append(sess.Messages, buildSteerMessage(steered))
			_ = cfg.SessionStore.Save(sess)
		}
	}

	return result, fmt.Errorf("agent loop reached maximum step limit (%d)", maxSteps)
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

	// Determine if all tool calls in this batch are pure read-only (including read_only subagents!) for parallel execution.
	allReadOnly := len(toolCalls) > 1
	if allReadOnly {
		for _, tc := range toolCalls {
			def, _, ok := cfg.Registry.Get(tc.Name)
			if !ok || tc.Name == "ask_user" || tc.Name == "submit_plan" {
				allReadOnly = false
				break
			}
			if tc.Name == "subagent" {
				var subArgs struct {
					ReadOnly *bool `json:"read_only"`
				}
				_ = json.Unmarshal(tc.Arguments, &subArgs)
				if subArgs.ReadOnly != nil && !*subArgs.ReadOnly {
					allReadOnly = false
					break
				}
				continue
			}
			if !def.ReadOnly {
				allReadOnly = false
				break
			}
		}
	}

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
			dec := cb.OnBeforeTool(ctx, tc, def)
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

	if allReadOnly {
		sem := make(chan struct{}, maxParallelReadOnlyTools)
		var wg sync.WaitGroup
		for i, tc := range toolCalls {
			wg.Add(1)
			go func(idx int, call ContentBlock) {
				defer wg.Done()
				sem <- struct{}{}
				defer func() { <-sem }()
				out := runOne(idx, call)
				results[idx] = toolOutputToMessage(call, out)
			}(i, tc)
		}
		wg.Wait()
		return results, false, "", ""
	}

	// Sequential execution for mutating/interactive calls; honors mid-turn steering interrupts cleanly.
	for i, tc := range toolCalls {
		if i > 0 && steer.HasPending() {
			results[i] = Message{
				Role:       RoleToolResult,
				ToolCallID: tc.ID,
				ToolName:   tc.Name,
				IsError:    true,
				Content:    []ContentBlock{{Type: BlockText, Text: "[Skipped because user sent new steering instructions.]"}},
			}
			continue
		}
		if ctx.Err() != nil {
			results[i] = Message{
				Role:       RoleToolResult,
				ToolCallID: tc.ID,
				ToolName:   tc.Name,
				IsError:    true,
				Content:    []ContentBlock{{Type: BlockText, Text: "[Cancelled.]"}},
			}
			continue
		}
		out := runOne(i, tc)
		results[i] = toolOutputToMessage(tc, out)
		if out.PlanApproved {
			targetMode = out.TargetAccessMode
			approvedPlan = out.ApprovedPlan
			if out.ClearContext {
				planCleared = true
				// Fill remaining calls cleanly if any.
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
