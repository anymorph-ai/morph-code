package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestDefaultAnthropicMaxTokensAdaptiveAndEffortMapping(t *testing.T) {
	maxCases := []struct {
		model  string
		custom bool
		want   int
	}{
		{"claude-opus-5-5", false, 128000},
		{"claude-sonnet-5-5", false, 128000},
		{"claude-haiku-5-5", false, 128000},
		{"claude-fable-5-2", false, 128000},
		{"claude-opus-4-7", false, 128000},
		{"claude-opus-4-6", false, 128000},
		{"claude-sonnet-4-6", false, 128000},
		{"claude-sonnet-4-5-20250929", false, 64000},
		{"claude-opus-4-5", false, 64000},
		{"claude-haiku-4-5", false, 64000},
		{"claude-sonnet-4-20250514", false, 64000},
		{"claude-opus-4-1-20250805", false, 32000},
		{"claude-opus-4-20250514", false, 32000},
		{"claude-3-7-sonnet-20250219", false, 16384},
		{"claude-opus-5-5", true, 16384},
		{"custom-model", true, 16384},
	}
	for _, tc := range maxCases {
		if got := defaultAnthropicMaxTokens(tc.model, tc.custom); got != tc.want {
			t.Errorf("defaultAnthropicMaxTokens(%q, custom=%v) = %d, want %d", tc.model, tc.custom, got, tc.want)
		}
	}

	adaptiveCases := []struct {
		model  string
		custom bool
		want   bool
	}{
		{"claude-opus-5-5", false, true},
		{"claude-haiku-5-5", false, true},
		{"claude-fable-5-2", false, true},
		{"claude-opus-4-6", false, true},
		{"claude-sonnet-4-6", false, true},
		{"claude-haiku-4-5", false, false},
		{"claude-sonnet-4-5", false, false},
		{"claude-opus-5-5", true, false},
	}
	for _, tc := range adaptiveCases {
		if got := supportsAnthropicAdaptiveThinking(tc.model, tc.custom); got != tc.want {
			t.Errorf("supportsAnthropicAdaptiveThinking(%q, custom=%v) = %v, want %v", tc.model, tc.custom, got, tc.want)
		}
	}

	if got := mapAnthropicEffort(model.EffortXHigh, "claude-opus-5-5"); got != "xhigh" {
		t.Fatalf("expected opus-5-5 xhigh -> xhigh, got %q", got)
	}
	if got := mapAnthropicEffort(model.EffortXHigh, "claude-opus-4-7"); got != "xhigh" {
		t.Fatalf("expected opus-4-7 xhigh -> xhigh, got %q", got)
	}
	if got := mapAnthropicEffort(model.EffortXHigh, "claude-opus-4-6"); got != "high" {
		t.Fatalf("expected opus-4-6 xhigh fallback -> high, got %q", got)
	}
	if got := mapAnthropicEffort(model.EffortMax, "claude-opus-4-6"); got != "max" {
		t.Fatalf("expected opus-4-6 max -> max, got %q", got)
	}
}

func TestStreamAnthropicAdaptivePayloadAndLegacyBudgetCap(t *testing.T) {
	var seen []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seen = append(seen, body)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m1\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":10}}}\n\n")
		fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n")
		fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	for _, tc := range []struct {
		model  string
		effort model.ReasoningEffort
	}{
		{"claude-opus-5-5", model.EffortXHigh},
		{"claude-opus-5-5", model.EffortMax},
		{"claude-opus-4-1-20250805", model.EffortMax},
	} {
		if _, err := client.StreamCompletion(context.Background(), LLMRequest{
			Provider:        model.ProviderClaude,
			WireModel:       tc.model,
			BaseURL: srv.URL, APIKey: "test-key",
			ReasoningEffort: tc.effort,
			Messages:        []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		}, StreamCallbacks{}); err != nil {
			t.Fatalf("stream %+v failed: %v", tc, err)
		}
	}

	if seen[0]["max_tokens"] != float64(128000) || seen[1]["max_tokens"] != float64(128000) {
		t.Fatalf("expected constant 128000 max_tokens on opus-5-5, got %v and %v", seen[0]["max_tokens"], seen[1]["max_tokens"])
	}
	th := seen[0]["thinking"].(map[string]any)
	if th["type"] != "adaptive" || th["display"] != "summarized" {
		t.Fatalf("expected adaptive+summarized thinking, got %+v", th)
	}
	if seen[0]["output_config"].(map[string]any)["effort"] != "xhigh" {
		t.Fatalf("expected effort=xhigh, got %+v", seen[0]["output_config"])
	}
	if seen[1]["output_config"].(map[string]any)["effort"] != "max" {
		t.Fatalf("expected effort=max, got %+v", seen[1]["output_config"])
	}
	// Legacy Opus 4.1 must cap budget below its 32000 model ceiling instead of bumping to 40960.
	if seen[2]["max_tokens"] != float64(32000) {
		t.Fatalf("expected opus-4-1 max_tokens capped at 32000, got %v", seen[2]["max_tokens"])
	}
	legacyBudget := seen[2]["thinking"].(map[string]any)["budget_tokens"].(float64)
	if legacyBudget >= 32000 {
		t.Fatalf("expected opus-4-1 budget_tokens < 32000, got %v", legacyBudget)
	}
}

func TestBuildAnthropicMessagesPreservesOmittedRedactedAndDatedSnapshotThinking(t *testing.T) {
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderClaude,
			ModelID:  "claude-opus-5-5-20261101",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "", ThinkingSignature: "sig-omitted-1"},
				{Type: BlockThinking, Redacted: true, EncryptedContent: "opaque-redacted-blob"},
			},
		},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "continue"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderClaude,
			ModelID:  "claude-sonnet-5-5",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "cross model", ThinkingSignature: "sig-other-model"},
				{Type: BlockText, Text: "sonnet reply"},
			},
		},
	}

	wire := buildAnthropicMessages(msgs, "claude-opus-5-5", true)
	if len(wire) != 4 {
		t.Fatalf("expected thinking-only assistant turn preserved (4 wire messages), got %d: %+v", len(wire), wire)
	}
	asst1 := wire[1]["content"].([]map[string]any)
	if len(asst1) != 2 {
		t.Fatalf("expected omitted thinking + redacted_thinking blocks, got %+v", asst1)
	}
	if asst1[0]["type"] != "thinking" || asst1[0]["thinking"] != "" || asst1[0]["signature"] != "sig-omitted-1" {
		t.Fatalf("unexpected omitted thinking block: %+v", asst1[0])
	}
	if asst1[1]["type"] != "redacted_thinking" || asst1[1]["data"] != "opaque-redacted-blob" {
		t.Fatalf("unexpected redacted_thinking block: %+v", asst1[1])
	}
	// Cross-model signature must still be stripped to avoid 400 invalid signature.
	asst2 := wire[3]["content"].([]map[string]any)
	if len(asst2) != 1 || asst2[0]["type"] != "text" {
		t.Fatalf("expected cross-model thinking stripped, got %+v", asst2)
	}
}

func TestParseAnthropicSSETruncatedToolUseRedactedAndIncompleteStream(t *testing.T) {
	// 1. Truncated trailing tool_use at max_tokens (empty partial_json, matching real bash({}) repro).
	sseTrunc := strings.Join([]string{
		`event: message_start`,
		`data: {"type":"message_start","message":{"id":"m1","model":"claude-opus-5-5","usage":{"input_tokens":100}}}`,
		``,
		`event: content_block_start`,
		`data: {"type":"content_block_start","index":0,"content_block":{"type":"redacted_thinking","data":"red_xyz"}}`,
		``,
		`event: content_block_start`,
		`data: {"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`,
		``,
		`event: content_block_delta`,
		`data: {"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Preparing build."}}`,
		``,
		`event: content_block_start`,
		`data: {"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"tu_trunc","name":"_bash"}}`,
		``,
		`event: content_block_stop`,
		`data: {"type":"content_block_stop","index":2}`,
		``,
		`event: message_delta`,
		`data: {"type":"message_delta","delta":{"stop_reason":"max_tokens"},"usage":{"output_tokens":16384}}`,
		``,
		`event: message_stop`,
		`data: {"type":"message_stop"}`,
		``,
	}, "\n")

	res, err := parseAnthropicSSE(bytes.NewBufferString(sseTrunc), model.ProviderClaude, "claude-opus-5-5", true, StreamCallbacks{})
	if err != nil {
		t.Fatalf("unexpected parse error: %v", err)
	}
	if res.StopReason != StopMaxTokens {
		t.Fatalf("expected StopMaxTokens preserved (not overwritten by StopToolUse), got %s", res.StopReason)
	}
	if len(res.Message.ToolCalls()) != 0 {
		t.Fatalf("expected truncated trailing bash tool call dropped, got %+v", res.Message.ToolCalls())
	}
	if len(res.TruncatedToolCalls) != 1 || res.TruncatedToolCalls[0] != "bash" {
		t.Fatalf("expected TruncatedToolCalls=[bash], got %+v", res.TruncatedToolCalls)
	}
	if len(res.Message.Content) != 2 || !res.Message.Content[0].Redacted || res.Message.Content[0].EncryptedContent != "red_xyz" {
		t.Fatalf("expected redacted_thinking + text preserved, got %+v", res.Message.Content)
	}

	// 2. Truncated stream ending without message_delta stop_reason or message_stop returns retryable error.
	sseDropped := "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m2\",\"model\":\"claude-opus-5-5\"}}\n\n" +
		"event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Working...\"}}\n\n"
	_, dropErr := parseAnthropicSSE(bytes.NewBufferString(sseDropped), model.ProviderClaude, "claude-opus-5-5", true, StreamCallbacks{})
	var pErr *ProviderError
	if !errors.As(dropErr, &pErr) || !pErr.Retryable {
		t.Fatalf("expected retryable ProviderError for incomplete SSE stream, got %v", dropErr)
	}

	// 3. pause_turn maps to StopPauseTurn (not StopEndTurn).
	ssePause := "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m3\",\"model\":\"claude-opus-5-5\"}}\n\n" +
		"event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"pause_turn\"},\"usage\":{\"output_tokens\":40}}\n\n" +
		"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"
	pauseRes, err := parseAnthropicSSE(bytes.NewBufferString(ssePause), model.ProviderClaude, "claude-opus-5-5", true, StreamCallbacks{})
	if err != nil || pauseRes.StopReason != StopPauseTurn {
		t.Fatalf("expected StopPauseTurn, got res=%+v err=%v", pauseRes, err)
	}
}

func TestParseCodexAndOpenAISSETruncatedToolUseAndDrop(t *testing.T) {
	// Codex response.incomplete with unfinished function_call.
	codexSSE := strings.Join([]string{
		`data: {"type":"response.output_item.added","item":{"id":"fc_1","type":"function_call","call_id":"call_1","name":"bash"}}`,
		`data: {"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"command\":\"echo"}`,
		`data: {"type":"response.incomplete","response":{"id":"r1","model":"gpt-6.2-sol"}}`,
		``,
	}, "\n")
	cres, err := parseCodexSSE(bytes.NewBufferString(codexSSE), model.ProviderCodex, "gpt-6.2-sol", StreamCallbacks{})
	if err != nil {
		t.Fatalf("codex parse error: %v", err)
	}
	if cres.StopReason != StopMaxTokens || len(cres.Message.ToolCalls()) != 0 || len(cres.TruncatedToolCalls) != 1 {
		t.Fatalf("expected incomplete codex tool call dropped with StopMaxTokens, got %+v", cres)
	}
	if _, err := parseCodexSSE(bytes.NewBufferString(`data: {"type":"response.output_text.delta","delta":"partial"}`+"\n"), model.ProviderCodex, "gpt-6.2-sol", StreamCallbacks{}); err == nil {
		t.Fatalf("expected error on codex stream without terminal event")
	}

	// OpenAI-compat finish_reason=length with truncated tool call.
	oaiSSE := strings.Join([]string{
		`data: {"id":"c1","model":"deepseek","choices":[{"delta":{"tool_calls":[{"index":0,"id":"tc1","function":{"name":"write","arguments":"{\"path\":\"a"}}]},"finish_reason":"length"}]}`,
		`data: [DONE]`,
		``,
	}, "\n")
	ores, err := parseOpenAICompatSSE(bytes.NewBufferString(oaiSSE), model.ProviderDeepSeek, "deepseek", StreamCallbacks{})
	if err != nil {
		t.Fatalf("openai parse error: %v", err)
	}
	if ores.StopReason != StopMaxTokens || len(ores.Message.ToolCalls()) != 0 || len(ores.TruncatedToolCalls) != 1 {
		t.Fatalf("expected incomplete openai tool call dropped with StopMaxTokens, got %+v", ores)
	}
	if _, err := parseOpenAICompatSSE(bytes.NewBufferString(`data: {"id":"c2","choices":[{"delta":{"content":"hi"}}]}`+"\n"), model.ProviderDeepSeek, "deepseek", StreamCallbacks{}); err == nil {
		t.Fatalf("expected error on openai stream without finish_reason or [DONE]")
	}
}

func TestRunLoopStopMaxTokensNeverEndsSilentlyAndRollsBackThinkingOnly(t *testing.T) {
	// 1. Thinking-only StopMaxTokens tries once and rolls back temporary messages on second failure.
	calls := 0
	sess := &Session{ID: "ns-think-fail", ThreadID: "th-1"}
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			calls++
			if calls == 2 {
				last := req.Messages[len(req.Messages)-1]
				if last.Role != RoleUser || !strings.Contains(last.TextContent(), "during thinking") {
					t.Errorf("expected thinking-only recovery prompt, got %+v", last)
				}
			}
			return &LLMResponse{
				StopReason: StopMaxTokens,
				Usage:      Usage{OutputTokens: 128000},
				Message: Message{
					Role:     RoleAssistant,
					Provider: model.ProviderClaude,
					ModelID:  "claude-opus-5-5",
					Content:  []ContentBlock{{Type: BlockThinking, ThinkingSignature: "sig-only"}},
				},
			}, nil
		},
		Registry: NewDefaultRegistry(false),
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "solve"}}}, nil, LoopCallbacks{})
	if err == nil || !strings.Contains(err.Error(), "during thinking") {
		t.Fatalf("expected explicit error after thinking-only max_tokens, got err=%v", err)
	}
	if calls != 2 {
		t.Fatalf("expected 1 initial + 1 thinking-only recovery attempt (2 total), got %d", calls)
	}
	if len(sess.Messages) != 1 || sess.Messages[0].Role != RoleUser {
		t.Fatalf("expected failed thinking-only scratch messages rolled back, got %d messages: %+v", len(sess.Messages), sess.Messages)
	}

	// 2. Partial text StopMaxTokens returns explicit error once maxTokenContinueLimit (2) is exhausted.
	textCalls := 0
	res, textErr := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			textCalls++
			return &LLMResponse{
				StopReason: StopMaxTokens,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("chunk %d", textCalls)}}},
			}, nil
		},
		Registry: NewDefaultRegistry(false),
	}, &Session{ID: "ns-text-fail", ThreadID: "th-2"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "write"}}}, nil, LoopCallbacks{})
	if textErr == nil || !strings.Contains(textErr.Error(), "output token limit") {
		t.Fatalf("expected explicit error after exhausting text continuations, got err=%v", textErr)
	}
	if textCalls != 3 {
		t.Fatalf("expected 3 attempts (1 + 2 continuations), got %d", textCalls)
	}
	if res == nil || !strings.Contains(res.ResponseText, "chunk 1") || !strings.Contains(res.ResponseText, "chunk 3") {
		t.Fatalf("expected partial accumulated text retained on result, got %+v", res)
	}

	// 3. Truncated tool call skips broken execution and recovers on retry.
	toolExecs := 0
	reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
	reg.Register(ToolDef{Name: "bash", Mutating: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		toolExecs++
		return toolOK("ran")
	})
	truncStep := 0
	truncRes, truncErr := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			truncStep++
			switch truncStep {
			case 1:
				return &LLMResponse{
					StopReason:         StopMaxTokens,
					TruncatedToolCalls: []string{"bash"},
					Message:            Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Running setup."}}},
				}, nil
			case 2:
				last := req.Messages[len(req.Messages)-1]
				if !strings.Contains(last.TextContent(), "was NOT executed") {
					t.Errorf("expected truncated tool recovery prompt, got %+v", last)
				}
				return &LLMResponse{
					StopReason: StopToolUse,
					Message: Message{Role: RoleAssistant, Content: []ContentBlock{
						{Type: BlockToolCall, ID: "ok_1", Name: "bash", Arguments: json.RawMessage(`{"command":"echo ok"}`)},
					}},
				}, nil
			default:
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Done."}}},
				}, nil
			}
		},
		Registry: reg,
	}, &Session{ID: "ns-tool-rec", ThreadID: "th-3"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "run"}}}, nil, LoopCallbacks{})
	if truncErr != nil || toolExecs != 1 || truncRes.ResponseText != "Done." {
		t.Fatalf("expected clean truncated tool recovery, res=%+v err=%v toolExecs=%d", truncRes, truncErr, toolExecs)
	}

	// 4. Compaction sets explicit low effort on always-on thinking models (Claude 5+, Codex, etc.)
	// and uses an 8192-token summary cap so thinking tokens never starve compaction output.
	var compactReq LLMRequest
	msgs := make([]Message, 10)
	for i := range msgs {
		if i%2 == 0 {
			msgs[i] = Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "u"}}}
		} else {
			msgs[i] = Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "a"}}}
		}
	}
	_, _, cErr := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		compactReq = req
		return &LLMResponse{StopReason: StopEndTurn, Message: Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}}}, nil
	}, LLMRequest{
		Provider:            model.ProviderClaude,
		WireModel:           "claude-opus-5-5",
		ReasoningEffort:     model.EffortMax,
		BaseReasoningEffort: model.EffortMax,
	}, msgs, 4)
	if cErr != nil || compactReq.ReasoningEffort != model.EffortLow || compactReq.BaseReasoningEffort != model.EffortLow || compactReq.MaxTokens != compactionMaxTokens {
		t.Fatalf("expected Claude 5+ compaction to use low effort and %d max_tokens, got effort=%q base=%q max=%d err=%v",
			compactionMaxTokens, compactReq.ReasoningEffort, compactReq.BaseReasoningEffort, compactReq.MaxTokens, cErr)
	}
}

func TestCompactionEffortAndMaxTokensByProvider(t *testing.T) {
	msgs := make([]Message, 10)
	for i := range msgs {
		if i%2 == 0 {
			msgs[i] = Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "user turn"}}}
		} else {
			msgs[i] = Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "assistant turn"}}}
		}
	}

	cases := []struct {
		name       string
		baseReq    LLMRequest
		wantEffort model.ReasoningEffort
	}{
		{
			name:       "claude opus 5.5 lowers effort to low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5", ReasoningEffort: model.EffortXHigh, BaseReasoningEffort: model.EffortXHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude fable 5.2 lowers effort from default high to low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-fable-5-2"},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude empty wireModel defaults to sonnet 5.5 and uses low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude haiku 5.5 uses low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-haiku-5-5", ReasoningEffort: model.EffortHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude prefixed opus 5.5 uses low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude/claude-opus-5-5", ReasoningEffort: model.EffortHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude dated snapshot opus 5.5 uses low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5-20261101", ReasoningEffort: model.EffortHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude mythos preview uses low",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-mythos-preview", ReasoningEffort: model.EffortMax},
			wantEffort: model.EffortLow,
		},
		{
			name:       "claude 4.7 clears effort to keep thinking off",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-4-7", ReasoningEffort: model.EffortXHigh},
			wantEffort: "",
		},
		{
			name:       "claude 4.6 clears effort to keep thinking off",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-4-6", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "claude 4.5 clears effort to keep thinking off",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-4-5-20250929", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "claude 3.7 clears effort to keep thinking off",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-3-7-sonnet-20250219", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "codex sets low effort",
			baseReq:    LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol", ReasoningEffort: model.EffortXHigh, BaseReasoningEffort: model.EffortXHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "deepseek sets low effort",
			baseReq:    LLMRequest{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", ReasoningEffort: model.EffortHigh},
			wantEffort: model.EffortLow,
		},
		{
			name:       "custom provider overrides ProviderClaude guard",
			baseReq:    LLMRequest{Provider: model.ProviderClaude, CustomProviderID: "my-anth", CustomProtocol: model.ProtocolAnthropic, WireModel: "claude-opus-5-5", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "custom anthropic clears effort",
			baseReq:    LLMRequest{Provider: model.Provider("custom:my-anth"), CustomProviderID: "my-anth", CustomProtocol: model.ProtocolAnthropic, WireModel: "claude-opus-5-5", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "custom openai clears effort",
			baseReq:    LLMRequest{Provider: model.Provider("custom:my-oai"), CustomProviderID: "my-oai", CustomProtocol: model.ProtocolOpenAIChat, WireModel: "gpt-custom", ReasoningEffort: model.EffortHigh},
			wantEffort: "",
		},
		{
			name:       "empty provider clears effort",
			baseReq:    LLMRequest{ReasoningEffort: model.EffortMax, BaseReasoningEffort: model.EffortMax},
			wantEffort: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var got LLMRequest
			_, summary, err := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				got = req
				return &LLMResponse{StopReason: StopEndTurn, Message: Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "summary"}}}}, nil
			}, tc.baseReq, msgs, 4)
			if err != nil || summary != "summary" {
				t.Fatalf("CompactMessages failed: summary=%q err=%v", summary, err)
			}
			if got.ReasoningEffort != tc.wantEffort || got.BaseReasoningEffort != tc.wantEffort {
				t.Fatalf("effort=%q base=%q, want %q", got.ReasoningEffort, got.BaseReasoningEffort, tc.wantEffort)
			}
			if got.MaxTokens != compactionMaxTokens {
				t.Fatalf("MaxTokens=%d, want %d", got.MaxTokens, compactionMaxTokens)
			}
		})
	}

	// Verify invariant: any always-on thinking Claude model must use adaptive thinking and 128K default ceiling.
	for _, m := range []string{"claude-opus-5-5", "claude-fable-5-2", "claude-haiku-5-5", "claude-mythos-preview"} {
		if !claudeAlwaysOnThinking(m) || !supportsAnthropicAdaptiveThinking(m, false) || defaultAnthropicMaxTokens(m, false) != 128000 {
			t.Fatalf("model %s inconsistent: alwaysOn=%v adaptive=%v defaultMax=%d",
				m, claudeAlwaysOnThinking(m), supportsAnthropicAdaptiveThinking(m, false), defaultAnthropicMaxTokens(m, false))
		}
	}

	// End-to-end wire payload checks across Anthropic (Opus 5.5, Mythos Preview, Sonnet 4.5, custom),
	// Codex, and DeepSeek.
	var payloads []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		payloads = append(payloads, body)
		w.Header().Set("Content-Type", "text/event-stream")
		switch {
		case strings.HasSuffix(r.URL.Path, "/responses"):
			fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"short summary\"}\n\n")
			fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-6.2-sol\",\"usage\":{\"input_tokens\":5,\"output_tokens\":4}}}\n\n")
		case strings.HasSuffix(r.URL.Path, "/chat/completions"):
			fmt.Fprint(w, "data: {\"id\":\"c1\",\"model\":\"deepseek/deepseek-v4.1-flash-eco\",\"choices\":[{\"delta\":{\"content\":\"short summary\"},\"finish_reason\":\"stop\"}]}\n\n")
			fmt.Fprint(w, "data: [DONE]\n\n")
		default:
			fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"m\",\"model\":\"claude-opus-5-5\",\"usage\":{\"input_tokens\":5}}}\n\n")
			fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
			fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"short summary\"}}\n\n")
			fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":4}}\n\n")
			fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
		}
	}))
	defer srv.Close()

	client := NewProviderClient()
	wireReqs := []LLMRequest{
		{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortXHigh},
		{Provider: model.ProviderClaude, WireModel: "claude-mythos-preview", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortMax},
		{Provider: model.ProviderClaude, WireModel: "claude-sonnet-4-5", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortXHigh},
		{Provider: model.ProviderClaude, CustomProviderID: "my-anth", CustomProtocol: model.ProtocolAnthropic, WireModel: "claude-opus-5-5", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortHigh},
		{Provider: model.ProviderCodex, WireModel: "gpt-6.2-sol", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortXHigh, BaseReasoningEffort: model.EffortXHigh},
		{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-eco", BaseURL: srv.URL, APIKey: "test-key", ReasoningEffort: model.EffortHigh},
	}
	for i, base := range wireReqs {
		_, summary, err := CompactMessages(context.Background(), client.StreamCompletion, base, msgs, 4)
		if err != nil || summary != "short summary" {
			t.Fatalf("wire compaction #%d (%s/%s) failed: summary=%q err=%v", i, base.Provider, base.WireModel, summary, err)
		}
	}
	if len(payloads) != len(wireReqs) {
		t.Fatalf("expected %d wire payloads, got %d", len(wireReqs), len(payloads))
	}
	// 0 & 1: Opus 5.5 and Mythos Preview -> max_tokens=8192, output_config.effort="low", thinking.type="adaptive", no budget_tokens.
	for _, idx := range []int{0, 1} {
		if payloads[idx]["max_tokens"] != float64(compactionMaxTokens) {
			t.Fatalf("req %d max_tokens=%v, want %d", idx, payloads[idx]["max_tokens"], compactionMaxTokens)
		}
		if oc, _ := payloads[idx]["output_config"].(map[string]any); oc["effort"] != "low" {
			t.Fatalf("req %d output_config=%+v, want effort=low", idx, oc)
		}
		th, _ := payloads[idx]["thinking"].(map[string]any)
		if th["type"] != "adaptive" {
			t.Fatalf("req %d thinking=%+v, want adaptive", idx, th)
		}
		if _, hasBudget := th["budget_tokens"]; hasBudget {
			t.Fatalf("req %d adaptive thinking must not set budget_tokens: %+v", idx, th)
		}
	}
	// 2 & 3: Sonnet 4.5 and Custom Anthropic -> max_tokens=8192, no thinking, no output_config.
	for _, idx := range []int{2, 3} {
		if payloads[idx]["max_tokens"] != float64(compactionMaxTokens) {
			t.Fatalf("req %d max_tokens=%v, want %d", idx, payloads[idx]["max_tokens"], compactionMaxTokens)
		}
		if _, hasThinking := payloads[idx]["thinking"]; hasThinking {
			t.Fatalf("req %d must not enable thinking, got %+v", idx, payloads[idx]["thinking"])
		}
		if _, hasOC := payloads[idx]["output_config"]; hasOC {
			t.Fatalf("req %d must not send output_config, got %+v", idx, payloads[idx]["output_config"])
		}
	}
	// 4: Codex -> reasoning.effort="low".
	if r, _ := payloads[4]["reasoning"].(map[string]any); r["effort"] != "low" {
		t.Fatalf("codex compaction reasoning=%+v, want effort=low", r)
	}
	// 5: DeepSeek -> reasoning_effort="low", max_tokens=8192.
	if payloads[5]["reasoning_effort"] != "low" || payloads[5]["max_tokens"] != float64(compactionMaxTokens) {
		t.Fatalf("deepseek compaction payload=%+v, want reasoning_effort=low max_tokens=%d", payloads[5], compactionMaxTokens)
	}
}
