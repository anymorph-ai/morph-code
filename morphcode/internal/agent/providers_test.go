package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestProviderClientAnthropicStream(t *testing.T) {
	var seenToolName string
	var seenAPIKey string
	var seenPath string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenPath = r.URL.Path
		seenAPIKey = r.Header.Get("x-api-key")
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if tools, ok := body["tools"].([]any); ok && len(tools) > 0 {
			seenToolName, _ = tools[0].(map[string]any)["name"].(string)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_1\",\"model\":\"claude-sonnet-5-5\",\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":50}}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"checking\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"signature_delta\",\"signature\":\"sig123\"}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"Let me read.\"}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"read\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"a.go\\\"}\"}}\n\n")
		fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":25}}\n\n")
		fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	var gotText, gotThink string
	res, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:        model.ProviderClaude,
		WireModel:       "claude-sonnet-5-5",
		BaseURL:         srv.URL,
		APIKey:          "sk-ant-test",
		SystemPrompt:    "Be helpful.",
		ReasoningEffort: model.EffortMedium,
		Messages:        []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		Tools:           []ToolDef{{Name: "read", Description: "Read file"}},
	}, StreamCallbacks{
		OnTextDelta:     func(d string) { gotText += d },
		OnThinkingDelta: func(d string) { gotThink += d },
	})
	if err != nil {
		t.Fatalf("anthropic stream error: %v", err)
	}
	if seenPath != "/v1/messages" {
		t.Fatalf("expected /v1/messages, got %q", seenPath)
	}
	if seenAPIKey != "sk-ant-test" {
		t.Fatalf("expected x-api-key header, got %q", seenAPIKey)
	}
	if seenToolName != "read" {
		t.Fatalf("expected tool name read, got %q", seenToolName)
	}
	if gotText != "Let me read." || gotThink != "checking" {
		t.Fatalf("unexpected deltas: text=%q think=%q", gotText, gotThink)
	}
	tcs := res.Message.ToolCalls()
	if len(tcs) != 1 || tcs[0].Name != "read" || res.StopReason != StopToolUse {
		t.Fatalf("expected tool call 'read', got %+v stop=%s", tcs, res.StopReason)
	}
	if res.Usage.InputTokens != 100 || res.Usage.CacheReadTokens != 50 || res.Usage.OutputTokens != 25 {
		t.Fatalf("unexpected usage: %+v", res.Usage)
	}
}

func TestProviderClientCodexStream(t *testing.T) {
	var seenAuth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuth = r.Header.Get("Authorization")
		if !strings.HasSuffix(r.URL.Path, "/responses") {
			t.Errorf("unexpected codex path: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"thinking\"}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Hello Codex\"}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_item.added\",\"item\":{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"bash\"}}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"delta\":\"{\\\"command\\\":\\\"ls\\\"}\"}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.output_item.done\",\"item\":{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_1\",\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"model\":\"gpt-6.2-sol\",\"usage\":{\"input_tokens\":200,\"output_tokens\":40,\"input_tokens_details\":{\"cached_tokens\":80}}}}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	res, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:     model.ProviderCodex,
		WireModel:    "gpt-6.2-sol",
		BaseURL:      srv.URL,
		APIKey:       "sk-openai-test",
		SystemPrompt: "System",
		Messages:     []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "list"}}}},
		Tools:        []ToolDef{{Name: "bash", Description: "Run shell"}},
	}, StreamCallbacks{})
	if err != nil {
		t.Fatalf("codex stream error: %v", err)
	}
	if seenAuth != "Bearer sk-openai-test" {
		t.Fatalf("expected Bearer auth header, got %q", seenAuth)
	}
	if res.Message.TextContent() != "Hello Codex" || res.StopReason != StopToolUse {
		t.Fatalf("unexpected codex result: %+v", res)
	}
	if res.Usage.CacheReadTokens != 80 || res.Usage.InputTokens != 200 {
		t.Fatalf("unexpected codex usage: %+v", res.Usage)
	}
}

func TestProviderClientDeepSeekStream(t *testing.T) {
	var seenAuth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenAuth = r.Header.Get("Authorization")
		if !strings.HasSuffix(r.URL.Path, "/chat/completions") {
			t.Errorf("unexpected deepseek path: %s", r.URL.Path)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"id\":\"cmpl_1\",\"model\":\"deepseek-chat\",\"choices\":[{\"delta\":{\"reasoning_content\":\"think\",\"tool_calls\":[{\"index\":0,\"id\":\"call_ds1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}\n\n")
		fmt.Fprint(w, "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"main.go\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":30,\"total_tokens\":150}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	res, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:  model.ProviderDeepSeek,
		WireModel: "deepseek-chat",
		BaseURL:   srv.URL,
		APIKey:    "sk-ds-test",
		Messages:  []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "read main.go"}}}},
		Tools:     []ToolDef{{Name: "read", Description: "Read"}},
	}, StreamCallbacks{})
	if err != nil {
		t.Fatalf("deepseek stream error: %v", err)
	}
	if seenAuth != "Bearer sk-ds-test" {
		t.Fatalf("expected Bearer auth header, got %q", seenAuth)
	}
	tcs := res.Message.ToolCalls()
	if len(tcs) != 1 || tcs[0].Name != "read" || string(tcs[0].Arguments) != `{"path":"main.go"}` {
		t.Fatalf("unexpected deepseek tool calls: %+v", tcs)
	}
	if res.Usage.TotalTokens != 150 {
		t.Fatalf("unexpected deepseek usage: %+v", res.Usage)
	}
}

func TestNormalizeMessagesRepairsOrphans(t *testing.T) {
	msgs := []Message{
		{Role: RoleToolResult, ToolCallID: "orphan_id", ToolName: "bash", Content: []ContentBlock{{Type: BlockText, Text: "old output"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "call_missing_result", Name: "read"}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next question"}}},
	}
	norm := NormalizeMessages(msgs)
	if len(norm) != 4 {
		t.Fatalf("expected 4 repaired messages, got %d: %+v", len(norm), norm)
	}
	if norm[0].Role != RoleUser {
		t.Fatalf("expected orphan tool_result folded to user, got %s", norm[0].Role)
	}
	if norm[2].Role != RoleToolResult || norm[2].ToolCallID != "call_missing_result" || !norm[2].IsError {
		t.Fatalf("expected synthesized interrupted tool_result, got %+v", norm[2])
	}
}
