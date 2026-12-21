package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestUseAppendOnlyDynamicContextAllProviders(t *testing.T) {
	wantTrue := []LLMRequest{
		{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5"},
		{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash"},
		{Provider: model.ProviderClaude, CustomProviderID: "custom-anth", CustomProtocol: model.ProtocolAnthropic},
		{Provider: model.ProviderDeepSeek, CustomProviderID: "custom-oai", CustomProtocol: model.ProtocolOpenAIChat},
		{Provider: model.ProviderCodex, CustomProviderID: "custom-resp", CustomProtocol: model.ProtocolOpenAIResponses},
		{CustomProviderID: "custom-default"},
	}
	for _, req := range wantTrue {
		if !useAppendOnlyDynamicContext(req) {
			t.Errorf("expected useAppendOnlyDynamicContext(%+v) = true", req)
		}
	}

	wantFalse := []LLMRequest{
		{Provider: model.ProviderAgy, WireModel: "gemini-4-neon-high"},
		{},
	}
	for _, req := range wantFalse {
		if useAppendOnlyDynamicContext(req) {
			t.Errorf("expected useAppendOnlyDynamicContext(%+v) = false", req)
		}
	}
}

func TestRunLoopAppendOnlyDynamicContextForClaudeDeepSeekAndNeverSplitsToolPair(t *testing.T) {
	// Direct guard: syncDynamicContextMessage must NEVER append right after RoleAssistant(tool_calls).
	guardSess := &Session{
		ID: "s-guard",
		Messages: []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "read", Arguments: json.RawMessage(`{}`)}}},
		},
	}
	if syncDynamicContextMessage(guardSess, "Runtime state: branch=main") {
		t.Fatalf("syncDynamicContextMessage must not insert RoleContextUpdate immediately after RoleAssistant(tool_calls)")
	}
	if len(guardSess.Messages) != 2 {
		t.Fatalf("expected session messages untouched, got len=%d", len(guardSess.Messages))
	}

	providers := []struct {
		name string
		base LLMRequest
	}{
		{name: "claude", base: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"}},
		{name: "deepseek", base: LLMRequest{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash"}},
		{name: "custom_openai", base: LLMRequest{Provider: model.Provider("custom:my-oai"), CustomProviderID: "my-oai", CustomProtocol: model.ProtocolOpenAIChat, WireModel: "my-model"}},
	}

	for _, tc := range providers {
		t.Run(tc.name, func(t *testing.T) {
			reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
			dyn := "Runtime state:\n- Branch: main"
			reg.Register(ToolDef{Name: "step_tool", ReadOnly: true}, func(_ context.Context, _ ToolEnv, raw json.RawMessage) ToolOutput {
				if strings.Contains(string(raw), "flip") {
					dyn = "Runtime state:\n- Branch: feat/wave2"
				}
				return toolOK("ok")
			})

			var reqs []LLMRequest
			step := 0
			stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				step++
				cp := req
				cp.Messages = append([]Message(nil), req.Messages...)
				reqs = append(reqs, cp)
				switch step {
				case 1:
					return &LLMResponse{
						StopReason: StopToolUse,
						Message: Message{
							Role:    RoleAssistant,
							Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "step_tool", Arguments: json.RawMessage(`{}`)}},
						},
					}, nil
				case 2:
					return &LLMResponse{
						StopReason: StopToolUse,
						Message: Message{
							Role:    RoleAssistant,
							Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "step_tool", Arguments: json.RawMessage(`{"flip":true}`)}},
						},
					}, nil
				default:
					return &LLMResponse{
						StopReason: StopEndTurn,
						Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
					}, nil
				}
			}

			sess := &Session{ID: "s-" + tc.name, ThreadID: "t-" + tc.name}
			_, err := RunLoop(context.Background(), LoopConfig{
				Stream:             stream,
				BaseRequest:        tc.base,
				Registry:           reg,
				AccessMode:         model.AccessFullAccess,
				DynamicContextFunc: func(_ model.AccessMode) string { return dyn },
			}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}}, nil, LoopCallbacks{})
			if err != nil {
				t.Fatalf("RunLoop failed: %v", err)
			}
			if len(reqs) != 3 {
				t.Fatalf("expected 3 steps, got %d", len(reqs))
			}
			for i, r := range reqs {
				if r.DynamicContext != "" {
					t.Fatalf("step %d: expected empty req.DynamicContext, got %q", i+1, r.DynamicContext)
				}
				// Verify RoleContextUpdate is NEVER between RoleAssistant(tool_calls) and RoleToolResult.
				for mi := 0; mi+1 < len(r.Messages); mi++ {
					if r.Messages[mi].Role == RoleAssistant && len(r.Messages[mi].ToolCalls()) > 0 && r.Messages[mi+1].Role == RoleContextUpdate {
						t.Fatalf("step %d: RoleContextUpdate wedged after RoleAssistant(tool_calls) at index %d", i+1, mi)
					}
				}
			}
			// Step 1: [RoleContextUpdate(main), RoleUser(start)]
			if len(reqs[0].Messages) != 2 || reqs[0].Messages[0].Role != RoleContextUpdate || reqs[0].Messages[1].Role != RoleUser {
				t.Fatalf("step 1 unexpected messages: %+v", reqs[0].Messages)
			}
			// Step 2 (unchanged dyn): no duplicate RoleContextUpdate.
			if len(reqs[1].Messages) != 4 {
				t.Fatalf("step 2 expected 4 messages (no duplicate RoleContextUpdate), got %d", len(reqs[1].Messages))
			}
			// Step 3 (dyn changed after tool 2): appended after RoleToolResult.
			if len(reqs[2].Messages) != 7 || reqs[2].Messages[5].Role != RoleToolResult || reqs[2].Messages[6].Role != RoleContextUpdate || !strings.Contains(reqs[2].Messages[6].TextContent(), "feat/wave2") {
				t.Fatalf("step 3 expected RoleContextUpdate after RoleToolResult, got %+v", reqs[2].Messages)
			}
		})
	}
}

func TestEstimateMessagesTokensIncludesReasoningOpaqueFieldsAndRealisticImageCost(t *testing.T) {
	base := EstimateMessagesTokens([]Message{{
		Role:    RoleAssistant,
		Content: []ContentBlock{{Type: BlockText, Text: "ok"}},
	}})

	withEncrypted := EstimateMessagesTokens([]Message{{
		Role: RoleAssistant,
		Content: []ContentBlock{
			{
				Type:              BlockThinking,
				Thinking:          "short",
				EncryptedContent:  strings.Repeat("E", 30_000),
				ThinkingSignature: strings.Repeat("S", 15_000),
			},
			{Type: BlockText, Text: "ok"},
		},
	}})
	// 45,000 opaque bytes / 3 = +15,000 tokens.
	if delta := withEncrypted - base; delta < 14_500 || delta > 15_500 {
		t.Fatalf("expected EncryptedContent+ThinkingSignature to add ~15000 tokens, got delta=%d (base=%d with=%d)", delta, base, withEncrypted)
	}

	withOneImage := EstimateMessagesTokens([]Message{{
		Role: RoleUser,
		Content: []ContentBlock{
			{Type: BlockText, Text: "check this"},
			{Type: BlockImage, MimeType: "image/png", Data: strings.Repeat("A", 200_000)},
		},
	}})
	withTextOnly := EstimateMessagesTokens([]Message{{
		Role:    RoleUser,
		Content: []ContentBlock{{Type: BlockText, Text: "check this"}},
	}})
	if delta := withOneImage - withTextOnly; delta != 2500 {
		t.Fatalf("expected BlockImage to contribute 2500 tokens regardless of base64 length, got delta=%d", delta)
	}
}

func TestMicroCompactMessagesPrunesStaleThinkingUserImagesAndContextUpdates(t *testing.T) {
	oldUserImg := strings.Repeat("U", 10_000)
	recentUserImg := strings.Repeat("R", 10_000)
	bulkyTool := "File: big.go\n" + strings.Repeat("line\n", 1000)
	enc := strings.Repeat("X", 6000)
	sig := strings.Repeat("Y", 3000)

	msgs := []Message{
		// 0: superseded context update -> DROP
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state: branch=old"}}},
		// 1: old user turn with image -> prune image to stub
		{Role: RoleUser, Content: []ContentBlock{
			{Type: BlockText, Text: "look at old screenshot"},
			{Type: BlockImage, MimeType: "image/png", Data: oldUserImg},
		}},
		// 2: completed-turn assistant with thinking + tool call -> strip thinking, keep tool call
		{Role: RoleAssistant, Provider: model.ProviderClaude, Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "deep thought", ThinkingSignature: sig, EncryptedContent: enc},
			{Type: BlockToolCall, ID: "c1", Name: "read", Arguments: json.RawMessage(`{"path":"big.go"}`)},
		}},
		// 3: old bulky tool result -> stub
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: bulkyTool}}},
		// 4: completed-turn assistant with ONLY thinking -> strip thinking, insert integrity stub
		{Role: RoleAssistant, Provider: model.ProviderCodex, Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "only thinking", EncryptedContent: enc},
		}},
		// 5: completed-turn assistant with thinking + visible text -> strip thinking, keep text
		{Role: RoleAssistant, Provider: model.ProviderClaude, Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "wrap up", ThinkingSignature: sig},
			{Type: BlockText, Text: "turn 1 done"},
		}},
		// 6: second superseded context update -> DROP (index 10 is latest)
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state: branch=mid"}}},
		// 7: latest user turn boundary (latestUserIdx = 7), with image OUTSIDE keepRecent? Keep keepRecent=5 -> cutoff=8!
		// Wait: put latest user turn at index 7 (< cutoff=8) with active-turn assistant at index 8 (inside keepRecent)
		// AND another active-turn assistant BEFORE cutoff to explicitly verify latestUserIdx protection!
		{Role: RoleUser, Content: []ContentBlock{
			{Type: BlockText, Text: "turn 2 active"},
			{Type: BlockImage, MimeType: "image/jpeg", Data: recentUserImg},
		}},
		// 8: active-turn assistant BEFORE cutoff -> MUST KEEP thinking intact!
		{Role: RoleAssistant, Provider: model.ProviderClaude, Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "active turn thinking 1", ThinkingSignature: sig},
			{Type: BlockToolCall, ID: "c2", Name: "read", Arguments: json.RawMessage(`{"path":"a.go"}`)},
		}},
		// 9: active-turn tool result
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "small"}}},
		// 10: latest context update -> KEEP!
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state: branch=latest"}}},
		// 11: recent assistant inside keepRecent
		{Role: RoleAssistant, Provider: model.ProviderClaude, Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "active turn thinking 2", ThinkingSignature: sig},
			{Type: BlockText, Text: "working"},
		}},
	}

	// keepRecent = 3 -> cutoff = 12 - 3 = 9.
	// So indices 0..8 are < cutoff, while latestUserIdx = 7, lastCtxIdx = 10.
	// Note index 7 (RoleUser) is < cutoff so its image gets pruned; let's also check a separate case for recent user image preservation.
	pruned, count, saved := MicroCompactMessages(msgs, 3, 1024)
	if count == 0 || saved <= 20_000 {
		t.Fatalf("expected substantial pruning, got count=%d saved=%d", count, saved)
	}
	// Two superseded RoleContextUpdate messages (indices 0 and 6) were dropped -> len drops from 12 to 10.
	if len(pruned) != 10 {
		t.Fatalf("expected 10 messages after dropping 2 superseded RoleContextUpdate, got %d", len(pruned))
	}

	// Verify only the latest RoleContextUpdate remains.
	var ctxUpdates []string
	for _, m := range pruned {
		if m.Role == RoleContextUpdate {
			ctxUpdates = append(ctxUpdates, m.TextContent())
		}
	}
	if len(ctxUpdates) != 1 || !strings.Contains(ctxUpdates[0], "branch=latest") {
		t.Fatalf("expected only latest RoleContextUpdate kept, got %v", ctxUpdates)
	}

	// Old user message (now index 0) had image replaced with compact stub and text preserved.
	if pruned[0].Role != RoleUser || !strings.Contains(pruned[0].TextContent(), "look at old screenshot") || !strings.Contains(pruned[0].TextContent(), "[pruned earlier user image (image/png, 10000 bytes)]") {
		t.Fatalf("expected old user image pruned to stub, got %+v", pruned[0])
	}
	for _, b := range pruned[0].Content {
		if b.Type == BlockImage {
			t.Fatalf("expected no BlockImage left in pruned old user message")
		}
	}

	// Prior-turn assistant with tool call (now index 1): thinking stripped, tool call preserved.
	if pruned[1].HasThinking() || len(pruned[1].ToolCalls()) != 1 || pruned[1].ToolCalls()[0].ID != "c1" {
		t.Fatalf("expected prior-turn thinking stripped and tool_call c1 preserved, got %+v", pruned[1])
	}
	// Tool result (now index 2): bulky text pruned.
	if !strings.HasPrefix(pruned[2].TextContent(), "[pruned earlier read output") {
		t.Fatalf("expected bulky old tool result stubbed, got %q", pruned[2].TextContent())
	}
	// Prior-turn thinking-only assistant (now index 3): non-empty integrity stub preserved, no thinking.
	if pruned[3].HasThinking() || len(pruned[3].Content) == 0 || strings.TrimSpace(pruned[3].TextContent()) == "" {
		t.Fatalf("expected thinking-only assistant to keep non-empty valid text stub, got %+v", pruned[3])
	}
	// Prior-turn assistant with text (now index 4): thinking stripped, text preserved.
	if pruned[4].HasThinking() || pruned[4].TextContent() != "turn 1 done" {
		t.Fatalf("expected prior-turn assistant text preserved without thinking, got %+v", pruned[4])
	}
	// Active-turn assistant BEFORE cutoff (originally index 8, now index 6): MUST KEEP thinking untouched!
	if !pruned[6].HasThinking() || len(pruned[6].ToolCalls()) != 1 || pruned[6].ToolCalls()[0].ID != "c2" {
		t.Fatalf("expected active-turn assistant (idx >= latestUserIdx) to retain thinking verbatim, got %+v", pruned[6])
	}

	// Second pass must be idempotent.
	pruned2, count2, saved2 := MicroCompactMessages(pruned, 3, 1024)
	if count2 != 0 || saved2 != 0 || len(pruned2) != len(pruned) {
		t.Fatalf("expected idempotent second pass, got count2=%d saved2=%d len=%d", count2, saved2, len(pruned2))
	}

	// Recent RoleUser image inside keepRecent must be preserved verbatim.
	msgsRecent := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "old"}, {Type: BlockImage, MimeType: "image/png", Data: oldUserImg}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "recent"}, {Type: BlockImage, MimeType: "image/jpeg", Data: recentUserImg}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "working"}}},
	}
	prunedRecent, countRecent, _ := MicroCompactMessages(msgsRecent, 2, 1024)
	if countRecent != 1 {
		t.Fatalf("expected only old user image pruned, got count=%d", countRecent)
	}
	hasRecentImg := false
	for _, b := range prunedRecent[2].Content {
		if b.Type == BlockImage && b.Data == recentUserImg {
			hasRecentImg = true
		}
	}
	if !hasRecentImg {
		t.Fatalf("expected recent user image inside keepRecent preserved verbatim, got %+v", prunedRecent[2])
	}
}

func TestEstimateSessionTokensAccountsForToolSchemas(t *testing.T) {
	msgs := []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hello"}}}}
	noTools := estimateSessionTokens(msgs, "sys", "", true, 0)
	bigTools := []ToolDef{
		{
			Name:        "big_tool",
			Description: strings.Repeat("description ", 400),
			Parameters: map[string]any{
				"type": "object",
				"properties": map[string]any{
					"payload": map[string]any{"type": "string", "description": strings.Repeat("schema ", 400)},
				},
			},
		},
	}
	toolToks := estimateToolsTokens(bigTools)
	if toolToks < 1500 {
		t.Fatalf("expected sizable tool schema token estimate (~len/4), got %d", toolToks)
	}
	withTools := estimateSessionTokens(msgs, "sys", "", true, toolToks)
	if withTools-noTools != toolToks {
		t.Fatalf("expected estimateSessionTokens to add toolTokens (%d), got diff=%d", toolToks, withTools-noTools)
	}
}

func TestRunLoopMicroCompactDecrementsLastContextTokensWithoutZeroing(t *testing.T) {
	baseTime := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
	bulky := strings.Repeat("output-line ", 3400) // ~40,800 bytes -> ~10,160 tokens saved
	sess := &Session{
		ID:            "s-dec",
		ThreadID:      "t-dec",
		LastLLMCallAt: baseTime.Add(-10 * time.Minute), // cold cache -> triggers micro-compact
		Messages: []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "t1"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "read", Arguments: json.RawMessage(`{}`)}}},
			{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: bulky}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "a1"}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "t2"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "a2"}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "t3"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "a3"}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "t4"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "a4"}}},
		},
	}
	sess.LastContextTokens = 165_000
	sess.LastContextMsgCount = len(sess.Messages)

	// Threshold = 80% of 200K = 160K. After decrementing ~10K tokens, LastContextTokens should be
	// ~154.8K (NOT zeroed to 0, and now safely below 160K so Stage-2 LLM compaction does NOT fire!).
	var capturedLastTokens int64
	var compactFired atomic.Bool
	stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		if IsCompactionRequest(req) {
			compactFired.Store(true)
		}
		capturedLastTokens = sess.LastContextTokens
		return &LLMResponse{
			StopReason: StopEndTurn,
			Usage:      Usage{InputTokens: 155_000, OutputTokens: 50},
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		}, nil
	}

	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:                  stream,
		BaseRequest:             LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-4-6"},
		Registry:                &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}},
		ContextWindow:           200_000,
		AutoCompactEnabled:      true,
		AutoCompactThresholdPct: 80,
		Now:                     func() time.Time { return baseTime },
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if compactFired.Load() {
		t.Fatalf("expected MicroCompact decrement to bring context below threshold and postpone Stage-2 compaction")
	}
	if capturedLastTokens < 150_000 || capturedLastTokens >= 165_000 {
		t.Fatalf("expected sess.LastContextTokens decremented cleanly (~154.8K, not zeroed), got %d", capturedLastTokens)
	}
}

func TestRunLoopWarmCacheGuardTurnBoundaryAndGiantOutputBatchPrune(t *testing.T) {
	baseTime := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)

	t.Run("turn_boundary_prunes_once_at_110k_while_cache_warm", func(t *testing.T) {
		reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		reg.Register(ToolDef{Name: "noop", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			return toolOK("small")
		})
		sess := &Session{
			ID:            "s-tb",
			ThreadID:      "t-tb",
			LastLLMCallAt: baseTime.Add(-20 * time.Second), // warm cache!
			Messages: []Message{
				{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 1"}}},
				{Role: RoleAssistant, Provider: model.ProviderClaude, Content: []ContentBlock{
					{Type: BlockThinking, Thinking: "prior turn thought", ThinkingSignature: strings.Repeat("S", 4000)},
					{Type: BlockToolCall, ID: "c1", Name: "noop", Arguments: json.RawMessage(`{}`)},
				}},
				{Role: RoleToolResult, ToolCallID: "c1", ToolName: "noop", Content: []ContentBlock{{Type: BlockText, Text: strings.Repeat("old-out ", 600)}}},
				{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done 1"}}},
				{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 2"}}},
				{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done 2"}}},
				{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 3"}}},
				{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done 3"}}},
				{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 4"}}},
				{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done 4"}}},
			},
		}
		// 120K is >= 110K turn-boundary trigger, but well below 210K compaction ceiling.
		sess.LastContextTokens = 120_000
		sess.LastContextMsgCount = len(sess.Messages)

		var step1AsstHasThinking bool
		var step1OldResult string
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				step1AsstHasThinking = req.Messages[1].HasThinking()
				step1OldResult = req.Messages[2].TextContent()
				return &LLMResponse{
					StopReason: StopEndTurn,
					Usage:      Usage{InputTokens: 118_000, OutputTokens: 30},
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
				}, nil
			},
			BaseRequest:                LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5"},
			Registry:                   reg,
			ContextWindow:              1_000_000,
			AutoCompactEnabled:         true,
			AutoCompactThresholdTokens: 210_000,
			Now:                        func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "new turn"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if step1AsstHasThinking {
			t.Fatalf("expected turn-boundary MicroCompact at >=110K to strip completed prior-turn thinking")
		}
		if !strings.HasPrefix(step1OldResult, "[pruned earlier ") {
			t.Fatalf("expected turn-boundary MicroCompact at >=110K to prune old bulky tool output, got %q", truncateText(step1OldResult, 60))
		}
	})

	t.Run("mid_loop_warm_cache_batch_prunes_128kb_giant_outputs_on_cooldown", func(t *testing.T) {
		reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		giant := strings.Repeat("G", 70*1024) // 70KB per call -> 2 older calls = 140KB > 128KB threshold
		reg.Register(ToolDef{Name: "giant_read", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			return toolOK(giant)
		})

		sess := &Session{
			ID:            "s-giant",
			ThreadID:      "t-giant",
			LastLLMCallAt: baseTime.Add(-15 * time.Second), // warm cache!
		}
		step := 0
		prunedSeenAtStep := 0
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				step++
				for _, m := range req.Messages {
					if m.Role == RoleToolResult && strings.HasPrefix(m.TextContent(), "[pruned earlier ") {
						if prunedSeenAtStep == 0 {
							prunedSeenAtStep = step
						}
					}
				}
				if step <= 7 {
					return &LLMResponse{
						StopReason: StopToolUse,
						// Keep reported tokens low (60K << 110K and << 210K) so ONLY the >=128KB batch trigger fires.
						Usage: Usage{InputTokens: 60_000, OutputTokens: 50},
						Message: Message{
							Role:    RoleAssistant,
							Content: []ContentBlock{{Type: BlockToolCall, ID: fmt.Sprintf("g-%d", step), Name: "giant_read", Arguments: json.RawMessage(fmt.Sprintf(`{"i":%d}`, step))}},
						},
					}, nil
				}
				return &LLMResponse{
					StopReason: StopEndTurn,
					Usage:      Usage{InputTokens: 40_000, OutputTokens: 20},
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
				}, nil
			},
			BaseRequest:                LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5"},
			Registry:                   reg,
			AccessMode:                 model.AccessFullAccess,
			ContextWindow:              1_000_000,
			AutoCompactEnabled:         true,
			AutoCompactThresholdTokens: 210_000,
			Now:                        func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "scan giant files"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if prunedSeenAtStep == 0 {
			t.Fatalf("expected warm-cache mid-loop batch MicroCompact to prune >=128KB giant tool results outside keepRecent")
		}
	})
}

func TestCompactMessagesWarmPrefixForkAndFallbacks(t *testing.T) {
	if compactionMaxTokens != 16384 {
		t.Fatalf("expected compactionMaxTokens=16384, got %d", compactionMaxTokens)
	}

	msgs := make([]Message, 10)
	for i := range msgs {
		if i%2 == 0 {
			msgs[i] = Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("user %d", i)}}}
		} else {
			msgs[i] = Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("asst %d", i)}}}
		}
	}
	sampleTools := []ToolDef{
		{Name: "read", Description: "Read file", Parameters: map[string]any{"type": "object"}},
		{Name: "edit", Description: "Edit file", Parameters: map[string]any{"type": "object"}},
	}
	warmBase := LLMRequest{
		Provider:            model.ProviderCodex,
		WireModel:           "gpt-6.3-astra",
		SystemPrompt:        "You are Morph Code static system prompt.",
		DynamicContext:      "should be cleared",
		Tools:               sampleTools,
		ReasoningEffort:     model.EffortHigh,
		BaseReasoningEffort: model.EffortHigh,
		CodexTurnState:      "sticky-ts-1",
	}

	t.Run("warm_prefix_fork_preserves_system_tools_and_prefix", func(t *testing.T) {
		var calls []LLMRequest
		compacted, summary, err := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			calls = append(calls, req)
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Warm fork structured summary."}}},
			}, nil
		}, warmBase, msgs, 4)
		if err != nil {
			t.Fatalf("CompactMessages failed: %v", err)
		}
		if summary != "Warm fork structured summary." {
			t.Fatalf("unexpected summary: %q", summary)
		}
		if len(calls) != 1 {
			t.Fatalf("expected single warm-prefix fork call, got %d", len(calls))
		}
		got := calls[0]
		if !IsCompactionRequest(got) {
			t.Fatalf("expected IsCompactionRequest(got) == true")
		}
		if got.SystemPrompt != warmBase.SystemPrompt {
			t.Fatalf("expected SystemPrompt preserved verbatim, got %q", got.SystemPrompt)
		}
		if got.DynamicContext != "" {
			t.Fatalf("expected DynamicContext cleared on warm fork, got %q", got.DynamicContext)
		}
		if len(got.Tools) != len(sampleTools) || got.Tools[0].Name != "read" || got.Tools[1].Name != "edit" {
			t.Fatalf("expected Tools preserved verbatim, got %+v", got.Tools)
		}
		if got.BaseReasoningEffort != model.EffortHigh || got.CodexTurnState != "sticky-ts-1" {
			t.Fatalf("expected Codex cache anchors preserved (baseEffort=%q turnState=%q)", got.BaseReasoningEffort, got.CodexTurnState)
		}
		if got.MaxTokens != 16384 {
			t.Fatalf("expected MaxTokens=16384, got %d", got.MaxTokens)
		}
		if len(got.Messages) != len(msgs)+1 {
			t.Fatalf("expected len(msgs)+1=%d messages, got %d", len(msgs)+1, len(got.Messages))
		}
		for i := range msgs {
			if got.Messages[i].Role != msgs[i].Role || got.Messages[i].TextContent() != msgs[i].TextContent() {
				t.Fatalf("prefix mismatch at index %d: got %+v want %+v", i, got.Messages[i], msgs[i])
			}
		}
		last := got.Messages[len(got.Messages)-1]
		if last.Role != RoleUser || !strings.Contains(last.TextContent(), "DO NOT call any tools") {
			t.Fatalf("expected trailing RoleUser compaction instruction, got %+v", last)
		}
		if len(compacted) != 5 || !strings.Contains(compacted[0].TextContent(), "Warm fork structured summary.") {
			t.Fatalf("unexpected compacted messages: %+v", compacted)
		}
	})

	t.Run("warm_prefix_fork_falls_back_when_model_calls_tool", func(t *testing.T) {
		var calls []LLMRequest
		_, summary, err := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			calls = append(calls, req)
			if len(calls) == 1 {
				// Model tried to invoke a tool on warm-prefix fork.
				return &LLMResponse{
					StopReason: StopToolUse,
					Message: Message{
						Role: RoleAssistant,
						Content: []ContentBlock{
							{Type: BlockText, Text: "Let me check a file first"},
							{Type: BlockToolCall, ID: "bad-tc", Name: "read", Arguments: json.RawMessage(`{"path":"a.go"}`)},
						},
					},
				}, nil
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Classic fallback summary."}}},
			}, nil
		}, warmBase, msgs, 4)
		if err != nil {
			t.Fatalf("CompactMessages failed: %v", err)
		}
		if summary != "Classic fallback summary." {
			t.Fatalf("expected fallback summary, got %q", summary)
		}
		if len(calls) != 2 {
			t.Fatalf("expected 2 calls (warm fork + classic fallback), got %d", len(calls))
		}
		if calls[1].SystemPrompt != compactionSystemPrompt || len(calls[1].Tools) != 0 || calls[1].MaxTokens != 16384 {
			t.Fatalf("expected second call to use classic standalone compaction prompt with Tools=nil, got sys=%q tools=%d max=%d",
				calls[1].SystemPrompt, len(calls[1].Tools), calls[1].MaxTokens)
		}
	})

	t.Run("warm_prefix_fork_falls_back_when_empty_or_error", func(t *testing.T) {
		var calls []LLMRequest
		_, summary, err := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			calls = append(calls, req)
			if len(calls) == 1 {
				return nil, &ProviderError{Provider: model.ProviderCodex, StatusCode: 400, Message: "context_length_exceeded", ContextOverflow: true}
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Recovered standalone summary."}}},
			}, nil
		}, warmBase, msgs, 4)
		if err != nil || summary != "Recovered standalone summary." || len(calls) != 2 {
			t.Fatalf("expected fallback after warm-fork error, calls=%d summary=%q err=%v", len(calls), summary, err)
		}
	})

	t.Run("runloop_uses_warm_fork_when_cache_warm_and_standalone_when_cold", func(t *testing.T) {
		baseTime := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
		reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		reg.Register(ToolDef{Name: "noop", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			return toolOK("ok")
		})

		runCase := func(lastCall time.Time) LLMRequest {
			sess := &Session{
				ID:            "s-wf",
				ThreadID:      "t-wf",
				LastLLMCallAt: lastCall,
			}
			for i := 0; i < 6; i++ {
				sess.Messages = append(sess.Messages,
					Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("u%d", i)}}},
					Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("a%d", i)}}},
				)
			}
			sess.LastContextTokens = 230_000
			sess.LastContextMsgCount = len(sess.Messages)

			var seenCompact LLMRequest
			_, err := RunLoop(context.Background(), LoopConfig{
				Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
					if IsCompactionRequest(req) {
						seenCompact = req
						return &LLMResponse{
							StopReason: StopEndTurn,
							Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Summary."}}},
						}, nil
					}
					return &LLMResponse{
						StopReason: StopEndTurn,
						Usage:      Usage{InputTokens: 5000, OutputTokens: 20},
						Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Done"}}},
					}, nil
				},
				BaseRequest: LLMRequest{
					Provider:     model.ProviderClaude,
					WireModel:    "claude-opus-5-5",
					SystemPrompt: "Static Morph Code system prompt.",
				},
				Registry:                   reg,
				ContextWindow:              1_000_000,
				AutoCompactEnabled:         true,
				AutoCompactThresholdTokens: 210_000,
				Now:                        func() time.Time { return baseTime },
			}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "continue"}}}, nil, LoopCallbacks{})
			if err != nil {
				t.Fatalf("RunLoop failed: %v", err)
			}
			return seenCompact
		}

		warmReq := runCase(baseTime.Add(-30 * time.Second))
		if warmReq.SystemPrompt != "Static Morph Code system prompt." || len(warmReq.Tools) != 1 || warmReq.Tools[0].Name != "noop" {
			t.Fatalf("expected warm-cache RunLoop compaction to preserve SystemPrompt and Tools, got sys=%q tools=%+v", warmReq.SystemPrompt, warmReq.Tools)
		}

		coldReq := runCase(baseTime.Add(-10 * time.Minute))
		if coldReq.SystemPrompt != compactionSystemPrompt || len(coldReq.Tools) != 0 {
			t.Fatalf("expected cold-cache RunLoop compaction to use standalone prompt with Tools=nil, got sys=%q tools=%d", coldReq.SystemPrompt, len(coldReq.Tools))
		}
	})
}
