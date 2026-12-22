package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestOpenAICompatStripsCompletedTurnReasoningKeepsActiveTurn(t *testing.T) {
	msgs := []Message{
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state v1"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 1 question"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			ModelID:  "deepseek/deepseek-v4.1-flash-eco",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "turn 1 step 1 thinking"},
				{Type: BlockToolCall, ID: "c1", Name: "read", Arguments: json.RawMessage(`{"path":"a.go"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "file a"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			ModelID:  "deepseek/deepseek-v4.1-flash-eco",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "turn 1 final thinking"},
				{Type: BlockText, Text: "turn 1 answer"},
			},
		},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 2 question"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			ModelID:  "deepseek/deepseek-v4.1-flash-eco",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "turn 2 step 1 thinking"},
				{Type: BlockToolCall, ID: "c2", Name: "grep", Arguments: json.RawMessage(`{"pattern":"foo"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "grep", Content: []ContentBlock{{Type: BlockText, Text: "match 1"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			ModelID:  "deepseek/deepseek-v4.1-flash-eco",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "turn 2 step 2 thinking"},
				{Type: BlockToolCall, ID: "c3", Name: "read", Arguments: json.RawMessage(`{"path":"b.go"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "c3", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "file b"}}},
		// Trailing RoleContextUpdate is synthetic runtime metadata and MUST NOT count as a new user turn.
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state v2"}}},
	}

	wire := buildOpenAICompatMessages("Static system", "", msgs)

	// Locate assistant wire messages in order.
	var assistants []map[string]any
	for _, wm := range wire {
		if wm["role"] == "assistant" {
			assistants = append(assistants, wm)
		}
	}
	if len(assistants) != 4 {
		t.Fatalf("expected 4 assistant wire messages, got %d: %+v", len(assistants), assistants)
	}
	// Completed Turn 1 tool-call assistant and final-text assistant must omit reasoning_content.
	if _, has := assistants[0]["reasoning_content"]; has {
		t.Fatalf("completed turn 1 tool-call assistant must strip reasoning_content, got %+v", assistants[0])
	}
	if _, has := assistants[1]["reasoning_content"]; has {
		t.Fatalf("completed turn 1 final assistant must strip reasoning_content, got %+v", assistants[1])
	}
	// Active Turn 2 tool-call chain must preserve reasoning_content even with trailing RoleContextUpdate.
	if got := assistants[2]["reasoning_content"]; got != "turn 2 step 1 thinking" {
		t.Fatalf("active turn 2 step 1 must keep reasoning_content, got %#v", got)
	}
	if got := assistants[3]["reasoning_content"]; got != "turn 2 step 2 thinking" {
		t.Fatalf("active turn 2 step 2 must keep reasoning_content, got %#v", got)
	}
}

func TestOpenAICompatRoleContextUpdateAppendOnlyAndToolOrdering(t *testing.T) {
	// 1. Append-only prefix stability: RoleContextUpdate emits a standalone user message without
	// retroactively mutating earlier RoleUser messages (even if dynamicContext is also non-empty).
	step1Msgs := []Message{
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Branch: main"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "inspect repo"}}},
	}
	step2Msgs := append(append([]Message(nil), step1Msgs...),
		Message{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "plan"},
				{Type: BlockToolCall, ID: "call_1", Name: "read", Arguments: json.RawMessage(`{}`)},
			},
		},
		Message{Role: RoleToolResult, ToolCallID: "call_1", Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		Message{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "<runtime_context>\nBranch: feat/x\n</runtime_context>"}}},
	)

	w1 := buildOpenAICompatMessages("sys", "fallback should be ignored when RoleContextUpdate exists", step1Msgs)
	w2 := buildOpenAICompatMessages("sys", "fallback should be ignored when RoleContextUpdate exists", step2Msgs)

	if len(w1) != 3 {
		t.Fatalf("step 1: expected 3 wire messages (system, context_update, user), got %d: %+v", len(w1), w1)
	}
	if w1[1]["role"] != "user" || w1[1]["content"] != "<runtime_context>\nBranch: main\n</runtime_context>" {
		t.Fatalf("step 1: unexpected context_update wire message: %+v", w1[1])
	}
	if w1[2]["role"] != "user" || w1[2]["content"] != "inspect repo" {
		t.Fatalf("step 1: RoleUser must not be mutated when RoleContextUpdate is present, got %+v", w1[2])
	}
	if len(w2) != 6 {
		t.Fatalf("step 2: expected 6 wire messages, got %d: %+v", len(w2), w2)
	}
	// Prefix of step 2 must match step 1 byte-for-byte.
	for i := range w1 {
		b1, _ := json.Marshal(w1[i])
		b2, _ := json.Marshal(w2[i])
		if string(b1) != string(b2) {
			t.Fatalf("prefix diverged at index %d:\nstep1=%s\nstep2=%s", i, b1, b2)
		}
	}
	// Pre-wrapped <runtime_context> must not be double-wrapped.
	if w2[5]["role"] != "user" || w2[5]["content"] != "<runtime_context>\nBranch: feat/x\n</runtime_context>" {
		t.Fatalf("step 2: unexpected tail context_update: %+v", w2[5])
	}

	// 2. Interleaved RoleContextUpdate between assistant(tool_calls) and matching tool results (with tool image)
	// must be deferred AFTER all matching tool messages and AFTER flushToolImages().
	interleaved := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "screenshot and status"}}},
		{
			Role: RoleAssistant,
			Content: []ContentBlock{
				{Type: BlockToolCall, ID: "tc_1", Name: "screenshot", Arguments: json.RawMessage(`{}`)},
				{Type: BlockToolCall, ID: "tc_2", Name: "status", Arguments: json.RawMessage(`{}`)},
			},
		},
		{
			Role:       RoleToolResult,
			ToolCallID: "tc_1",
			Content: []ContentBlock{
				{Type: BlockText, Text: "captured"},
				{Type: BlockImage, MimeType: "image/png", Data: "iVBORw0KGgo="},
			},
		},
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Todo updated"}}},
		{Role: RoleToolResult, ToolCallID: "tc_2", Content: []ContentBlock{{Type: BlockText, Text: "clean"}}},
	}
	wire := buildOpenAICompatMessages("sys", "", interleaved)
	// Expected: system, user, assistant(tool_calls), tool(tc_1), tool(tc_2), user([tool image]), user(<runtime_context>)
	if len(wire) != 7 {
		t.Fatalf("expected 7 wire messages, got %d: %+v", len(wire), wire)
	}
	if wire[3]["role"] != "tool" || wire[3]["tool_call_id"] != "tc_1" ||
		wire[4]["role"] != "tool" || wire[4]["tool_call_id"] != "tc_2" {
		t.Fatalf("expected contiguous tool responses right after assistant(tool_calls), got %+v", wire[2:5])
	}
	if wire[5]["role"] != "user" {
		t.Fatalf("expected flushed tool image user message at index 5, got %+v", wire[5])
	}
	if _, ok := wire[5]["content"].([]map[string]any); !ok {
		t.Fatalf("expected multipart image user message at index 5, got %+v", wire[5])
	}
	if wire[6]["role"] != "user" || wire[6]["content"] != "<runtime_context>\nTodo updated\n</runtime_context>" {
		t.Fatalf("expected deferred RoleContextUpdate at index 6, got %+v", wire[6])
	}
}

func TestAnthropicImmutableSystemRoleContextUpdateAndClearThinking(t *testing.T) {
	// 1. Wire-level HTTP verification of streamAnthropic:
	//    - Official Claude with adaptive thinking & DynamicContext=="" -> 2-block immutable system + clear_thinking_20251015.
	//    - Official legacy Claude with enabled thinking -> includes clear_thinking_20251015.
	//    - Official Claude without thinking (empty ReasoningEffort) -> omits context_management (prevents 400).
	//    - Custom Anthropic-compat provider with ReasoningEffort -> omits context_management.
	var seenBodies []map[string]any
	var seenBetas []string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenBetas = append(seenBetas, r.Header.Get("anthropic-beta"))
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seenBodies = append(seenBodies, body)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m_w2\",\"model\":\"claude-sonnet-5-5\",\"usage\":{\"input_tokens\":50}}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n")
		fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n")
		fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	defer srv.Close()

	baseMsgs := []Message{
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state v1"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "check code"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderClaude,
			ModelID:  "claude-sonnet-5-5",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "prior thought", ThinkingSignature: "sig_valid_1"},
				{Type: BlockToolCall, ID: "toolu_1", Name: "read", Arguments: json.RawMessage(`{"path":"a.go"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "toolu_1", Content: []ContentBlock{{Type: BlockText, Text: "package main"}}},
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime state v2"}}},
	}

	client := NewProviderClient()
	cases := []LLMRequest{
		{
			Provider:        model.ProviderClaude,
			WireModel:       "claude-sonnet-5-5",
			BaseURL: srv.URL, APIKey: "test-key",
			SystemPrompt:    "Static system prompt.",
			DynamicContext:  "",
			ReasoningEffort: model.EffortHigh,
			Messages:        baseMsgs,
		},
		{
			Provider:        model.ProviderClaude,
			WireModel:       "claude-sonnet-4-5",
			BaseURL: srv.URL, APIKey: "test-key",
			SystemPrompt:    "Static system prompt.",
			DynamicContext:  "",
			ReasoningEffort: model.EffortMedium,
			Messages:        []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		},
		{
			Provider:        model.ProviderClaude,
			WireModel:       "claude-sonnet-5-5",
			BaseURL: srv.URL, APIKey: "test-key",
			SystemPrompt:    "Static system prompt.",
			DynamicContext:  "",
			ReasoningEffort: "", // thinking disabled -> must not send clear_thinking_20251015
			Messages:        []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		},
		{
			Provider:         model.Provider("custom:my-anth"),
			CustomProviderID: "my-anth",
			CustomProtocol:   model.ProtocolAnthropic,
			WireModel:        "claude-sonnet-5-5",
			BaseURL: srv.URL, APIKey: "test-key",
			SystemPrompt:     "Static system prompt.",
			DynamicContext:   "",
			ReasoningEffort:  model.EffortHigh,
			Messages:         []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		},
	}
	for i, req := range cases {
		if _, err := client.StreamCompletion(context.Background(), req, StreamCallbacks{}); err != nil {
			t.Fatalf("case %d stream failed: %v", i, err)
		}
	}

	// Case 0: Direct adaptive Claude with DynamicContext=="":
	sys0, _ := seenBodies[0]["system"].([]any)
	if len(sys0) != 1 {
		t.Fatalf("case 0: expected immutable 1-block cached static system, got %d: %+v", len(sys0), sys0)
	}
	if sys0[0].(map[string]any)["cache_control"] == nil {
		t.Fatalf("case 0: expected cache_control on static system block, got %+v", sys0[0])
	}
	if !strings.Contains(seenBetas[0], "context-management-2025-06-27") {
		t.Fatalf("case 0: expected context-management beta header, got %q", seenBetas[0])
	}
	assertClearThinkingEdit := func(idx int, body map[string]any) {
		t.Helper()
		cm, ok := body["context_management"].(map[string]any)
		if !ok {
			t.Fatalf("case %d: expected context_management object, got %#v", idx, body["context_management"])
		}
		edits, ok := cm["edits"].([]any)
		if !ok || len(edits) != 1 {
			t.Fatalf("case %d: expected 1 context_management edit, got %#v", idx, cm["edits"])
		}
		edit0, _ := edits[0].(map[string]any)
		if edit0["type"] != "clear_thinking_20251015" {
			t.Fatalf("case %d: expected clear_thinking_20251015, got %#v", idx, edit0)
		}
		keep, _ := edit0["keep"].(map[string]any)
		if keep["type"] != "thinking_turns" || keep["value"] != float64(2) {
			t.Fatalf("case %d: expected keep thinking_turns=2, got %#v", idx, keep)
		}
	}
	assertClearThinkingEdit(0, seenBodies[0])
	assertClearThinkingEdit(1, seenBodies[1])

	// Signed thinking block on wire must stay preserved so server-side clear_thinking handles pruning safely.
	raw0, _ := json.Marshal(seenBodies[0]["messages"])
	if !strings.Contains(string(raw0), `"signature":"sig_valid_1"`) {
		t.Fatalf("case 0: expected valid signed thinking block preserved on wire, got %s", raw0)
	}
	// Case 2 (no thinking) and Case 3 (custom provider) must omit context_management.
	if _, has := seenBodies[2]["context_management"]; has {
		t.Fatalf("case 2: must omit context_management when thinking is not configured, got %#v", seenBodies[2]["context_management"])
	}
	if _, has := seenBodies[3]["context_management"]; has {
		t.Fatalf("case 3: custom Anthropic-compat provider must omit context_management, got %#v", seenBodies[3]["context_management"])
	}

	// 2. buildAnthropicMessages RoleContextUpdate ordering & tool_use/tool_result preservation:
	interleaved := []Message{
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime v1"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "run two tools"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderClaude,
			ModelID:  "claude-sonnet-5-5",
			Content: []ContentBlock{
				{Type: BlockToolCall, ID: "tu_1", Name: "read", Arguments: json.RawMessage(`{}`)},
				{Type: BlockToolCall, ID: "tu_2", Name: "grep", Arguments: json.RawMessage(`{}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "tu_1", Content: []ContentBlock{{Type: BlockText, Text: "r1"}}},
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime v2"}}},
		{Role: RoleToolResult, ToolCallID: "tu_2", Content: []ContentBlock{{Type: BlockText, Text: "r2"}}},
		{Role: RoleAssistant, Provider: model.ProviderClaude, ModelID: "claude-sonnet-5-5", Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
	}
	wire := buildAnthropicMessages(interleaved, "claude-sonnet-5-5", true)
	if len(wire) != 4 {
		t.Fatalf("expected 4 strictly alternating messages [user, assistant, user, assistant], got %d: %+v", len(wire), wire)
	}
	wantRoles := []string{"user", "assistant", "user", "assistant"}
	for i, want := range wantRoles {
		if wire[i]["role"] != want {
			t.Fatalf("wire[%d]: got role=%v want %s", i, wire[i]["role"], want)
		}
	}
	user0 := wire[0]["content"].([]map[string]any)
	if len(user0) != 2 || user0[0]["text"] != "<runtime_context>\nRuntime v1\n</runtime_context>" || user0[1]["text"] != "run two tools" {
		t.Fatalf("wire[0] content mismatch: %+v", user0)
	}
	// In wire[2], BOTH tool_result blocks must precede the deferred <runtime_context> text block!
	user2 := wire[2]["content"].([]map[string]any)
	if len(user2) != 3 {
		t.Fatalf("wire[2]: expected 3 blocks [tool_result, tool_result, runtime_context], got %+v", user2)
	}
	if user2[0]["type"] != "tool_result" || user2[0]["tool_use_id"] != "tu_1" ||
		user2[1]["type"] != "tool_result" || user2[1]["tool_use_id"] != "tu_2" ||
		user2[2]["type"] != "text" || user2[2]["text"] != "<runtime_context>\nRuntime v2\n</runtime_context>" {
		t.Fatalf("wire[2] ordering broken: %+v", user2)
	}
}

func TestCodexStripsCompletedTurnEncryptedReasoningKeepsActiveTurn(t *testing.T) {
	msgs := []Message{
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime v1"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 1"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderCodex,
			ModelID:  "gpt-6.2-sol",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "t1 step 1", EncryptedContent: "enc_turn1_step1"},
				{Type: BlockToolCall, ID: "call_1", Name: "read", Arguments: json.RawMessage(`{"path":"a.go"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "call_1", Content: []ContentBlock{{Type: BlockText, Text: "content a"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderCodex,
			ModelID:  "gpt-6.2-sol",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "t1 final", EncryptedContent: "enc_turn1_final"},
				{Type: BlockText, Text: "turn 1 complete"},
			},
		},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 2"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderCodex,
			ModelID:  "gpt-6.2-sol",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "t2 step 1", EncryptedContent: "enc_turn2_active"},
				{Type: BlockToolCall, ID: "call_2", Name: "grep", Arguments: json.RawMessage(`{"pattern":"x"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "call_2", Content: []ContentBlock{{Type: BlockText, Text: "hit"}}},
		// Trailing RoleContextUpdate must not hide active turn's reasoning.
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "Runtime v2"}}},
	}

	items := buildCodexInputItemsForModel(msgs, "gpt-6.2-sol")
	raw, _ := json.Marshal(items)
	s := string(raw)

	if strings.Contains(s, "enc_turn1_step1") || strings.Contains(s, "enc_turn1_final") {
		t.Fatalf("completed turn 1 encrypted_content must be omitted from Codex input: %s", s)
	}
	if !strings.Contains(s, "enc_turn2_active") {
		t.Fatalf("active turn 2 encrypted_content must be preserved: %s", s)
	}
	// Completed turn 1 tool call, tool output, and assistant text must remain intact.
	if !strings.Contains(s, `"call_id":"call_1"`) || !strings.Contains(s, `"turn 1 complete"`) {
		t.Fatalf("completed turn 1 non-reasoning history must remain intact: %s", s)
	}
	// Cross-model switch must still strip active-turn encrypted_content too.
	diffModelRaw, _ := json.Marshal(buildCodexInputItemsForModel(msgs, "gpt-6.3-astra"))
	if strings.Contains(string(diffModelRaw), "enc_turn2_active") {
		t.Fatalf("cross-model Codex switch must still omit active encrypted_content: %s", diffModelRaw)
	}
}

func TestBuildSystemPromptPartsSharesLeadingStaticPrefixAcrossRoles(t *testing.T) {
	ws := t.TempDir()
	if err := os.WriteFile(filepath.Join(ws, "AGENTS.md"), []byte("# Repo Rules\nAlways write tests.\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	rulesDir := filepath.Join(ws, ".claude", "rules")
	if err := os.MkdirAll(rulesDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(rulesDir, "style.md"), []byte("Keep functions small.\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	baseOpts := SystemPromptOptions{
		WorkspacePath:      ws,
		MemberInstructions: "Prefer concise Go code.",
	}
	mainStatic, _ := BuildSystemPromptParts(baseOpts)

	orchOpts := baseOpts
	orchOpts.IsOrchestrator = true
	orchStatic, _ := BuildSystemPromptParts(orchOpts)

	workerAOpts := baseOpts
	workerAOpts.RoleOverride = "Codebase Researcher"
	workerAStatic, _ := BuildSystemPromptParts(workerAOpts)

	workerBOpts := baseOpts
	workerBOpts.RoleOverride = "Database Debugger"
	workerBStatic, _ := BuildSystemPromptParts(workerBOpts)

	// Main agent static prompt must be an exact leading prefix of Orchestrator and both Workers!
	for name, prompt := range map[string]string{
		"orchestrator": orchStatic,
		"workerA":      workerAStatic,
		"workerB":      workerBStatic,
	} {
		if !strings.HasPrefix(prompt, mainStatic) {
			t.Fatalf("%s static prompt does not share byte-identical leading prefix with main agent!\n--- main (%d bytes) ---\n%s\n--- %s (%d bytes) ---\n%s",
				name, len(mainStatic), mainStatic, name, len(prompt), prompt)
		}
	}
	if !strings.Contains(workerAStatic[len(mainStatic):], "Codebase Researcher") {
		t.Fatalf("expected RoleOverride in trailing section of workerA, got suffix: %q", workerAStatic[len(mainStatic):])
	}
	if !strings.Contains(workerBStatic[len(mainStatic):], "Database Debugger") {
		t.Fatalf("expected RoleOverride in trailing section of workerB, got suffix: %q", workerBStatic[len(mainStatic):])
	}
	if !strings.Contains(orchStatic[len(mainStatic):], "Morph Code Orchestrator") {
		t.Fatalf("expected orchestrator role in trailing section, got suffix: %q", orchStatic[len(mainStatic):])
	}

	// Staff subagents with different RoleOverride values also share an identical leading prefix.
	staffA, _ := BuildSystemPromptParts(SystemPromptOptions{IsStaff: true, RoleOverride: "Email Triage"})
	staffB, _ := BuildSystemPromptParts(SystemPromptOptions{IsStaff: true, RoleOverride: "Calendar Scout"})
	marker := "\n## Active Role\n"
	idxA := strings.Index(staffA, marker)
	idxB := strings.Index(staffB, marker)
	if idxA <= 0 || idxA != idxB || staffA[:idxA] != staffB[:idxB] {
		t.Fatalf("staff subagents must share leading static prefix before Active Role:\nA=%q\nB=%q", staffA, staffB)
	}
}

func TestImageLimitsWave2RealisticBudgets(t *testing.T) {
	// 1. Count cap = 16, drop batch = 4.
	if got := countImages(prepareRequestImages(imageMessages(t, 16))); got != 16 {
		t.Fatalf("expected 16 images kept at limit, got %d", got)
	}
	if got := countImages(prepareRequestImages(imageMessages(t, 17))); got != 13 {
		t.Fatalf("expected 17 images -> drop batch 4 -> 13 kept, got %d", got)
	}
	if got := countImages(prepareRequestImages(imageMessages(t, 20))); got != 16 {
		t.Fatalf("expected 20 images -> drop batch 4 -> 16 kept, got %d", got)
	}

	// 2. Long edge cap = 1568px.
	wide := testPNGBase64(t, 2400, 1200)
	fitted, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: wide})
	if !ok || fitted.Type != BlockImage {
		t.Fatalf("expected fitted image block, got %+v", fitted)
	}
	w, h, _ := decodedSize(t, fitted.Data)
	if w != 1568 || h != 784 {
		t.Fatalf("expected 2400x1200 scaled to 1568x784, got %dx%d", w, h)
	}

	// 3. Aggregate base64 byte cap = 4 MiB.
	// Create 8 distinct ~700KB noisy PNGs (~5.6 MiB total > 4 MiB budget).
	msgs := make([]Message, 0, 8)
	for i := 0; i < 8; i++ {
		msgs = append(msgs, Message{
			Role:       RoleToolResult,
			ToolCallID: fmt.Sprintf("img_%d", i),
			Content: []ContentBlock{
				{Type: BlockText, Text: "shot"},
				{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 420, 420, uint32(100+i))},
			},
		})
	}
	if rawTotal := totalImageBase64Bytes(msgs); rawTotal <= 4*1024*1024 {
		t.Fatalf("fixture total %d did not exceed 4 MiB", rawTotal)
	}
	out := prepareRequestImages(msgs)
	if got := totalImageBase64Bytes(out); got > 4*1024*1024 {
		t.Fatalf("expected total image bytes <= 4 MiB, got %d", got)
	}
	if out[len(out)-1].Content[1].Type != BlockImage {
		t.Fatalf("expected newest image preserved within 4 MiB budget")
	}
}
