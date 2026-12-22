package agent

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestClassifyTransportErrorAndCloudflareStatuses(t *testing.T) {
	// 1. Caller cancellation and deadline must propagate verbatim (never retried).
	canceledCtx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := classifyTransportError(canceledCtx, model.ProviderCodex, "request", context.Canceled); !errors.Is(err, context.Canceled) {
		t.Fatalf("expected context.Canceled verbatim, got %v", err)
	}
	var pErr *ProviderError
	if errors.As(classifyTransportError(canceledCtx, model.ProviderCodex, "request", context.Canceled), &pErr) {
		t.Fatalf("canceled context must not be wrapped as retryable ProviderError")
	}

	// 2. Non-canceled transport/EOF error becomes retryable ProviderError.
	eofErr := classifyTransportError(context.Background(), model.ProviderClaude, "read stream", io.ErrUnexpectedEOF)
	if !errors.As(eofErr, &pErr) || !pErr.Retryable {
		t.Fatalf("expected retryable ProviderError for unexpected EOF, got %+v", eofErr)
	}

	// 3. bufio.ErrTooLong is deterministic and must NOT be marked retryable.
	longErr := classifyTransportError(context.Background(), model.ProviderCodex, "read stream", bufio.ErrTooLong)
	if !errors.As(longErr, &pErr) || pErr.Retryable {
		t.Fatalf("expected non-retryable ProviderError for bufio.ErrTooLong, got %+v", longErr)
	}

	// 4. Cloudflare 520..526 and HTTP 408 are retryable; 520..524 are UpstreamUnavailable.
	for _, tc := range []struct {
		code            int
		wantRetryable   bool
		wantUnavailable bool
	}{
		{http.StatusRequestTimeout, true, false},
		{520, true, true},
		{521, true, true},
		{522, true, true},
		{523, true, true},
		{524, true, true},
		{525, true, false},
		{526, true, false},
	} {
		resp := &http.Response{StatusCode: tc.code, Status: fmt.Sprintf("%d", tc.code), Body: io.NopCloser(strings.NewReader(""))}
		got := classifyHTTPError(model.ProviderCodex, resp)
		if got.Retryable != tc.wantRetryable || got.UpstreamUnavailable != tc.wantUnavailable {
			t.Errorf("HTTP %d: got retryable=%v unavailable=%v, want %v/%v", tc.code, got.Retryable, got.UpstreamUnavailable, tc.wantRetryable, tc.wantUnavailable)
		}
	}
}

func TestProviderClientRetriesTransportEOFBeforeOutputAndStopsAfterPartialText(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 50*time.Millisecond)

	t.Run("retries_eof_before_any_output", func(t *testing.T) {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if calls.Add(1) == 1 {
				// Hijack and abruptly close TCP connection to trigger unexpected EOF before response headers.
				if hj, ok := w.(http.Hijacker); ok {
					conn, _, err := hj.Hijack()
					if err == nil {
						_ = conn.Close()
						return
					}
				}
			}
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"recovered\"}\n\n")
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"gpt-6.3-astra\",\"usage\":{\"input_tokens\":10,\"output_tokens\":2}}}\n\n")
		}))
		defer srv.Close()

		client := NewProviderClient()
		sess := &Session{ID: "s-eof", ThreadID: "t-eof", CodexTurnState: "stale-ts", CodexTurnStateModel: "gpt-6.3-astra", LastLLMCallAt: time.Now()}
		res, err := RunLoop(context.Background(), LoopConfig{
			Stream: client.StreamCompletion,
			BaseRequest: LLMRequest{
				Provider:     model.ProviderCodex,
				WireModel:    "gpt-6.3-astra",
				BaseURL: srv.URL, APIKey: "test-key",
			},
			Registry: NewDefaultRegistry(false),
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("expected transport EOF before output to retry and succeed, got: %v", err)
		}
		if res.ResponseText != "recovered" || calls.Load() != 2 {
			t.Fatalf("unexpected result=%q calls=%d", res.ResponseText, calls.Load())
		}
	})

	t.Run("does_not_retry_mid_stream_disconnect_after_partial_text", func(t *testing.T) {
		var calls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			w.Header().Set("Content-Type", "text/event-stream")
			w.WriteHeader(http.StatusOK)
			_, _ = fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial text\"}\n\n")
			if fl, ok := w.(http.Flusher); ok {
				fl.Flush()
			}
			// Drop connection mid-stream without response.completed.
			if hj, ok := w.(http.Hijacker); ok {
				if conn, _, err := hj.Hijack(); err == nil {
					_ = conn.Close()
				}
			}
		}))
		defer srv.Close()

		client := NewProviderClient()
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: client.StreamCompletion,
			BaseRequest: LLMRequest{
				Provider:     model.ProviderCodex,
				WireModel:    "gpt-6.3-astra",
				BaseURL: srv.URL, APIKey: "test-key",
			},
			Registry: NewDefaultRegistry(false),
		}, &Session{ID: "s-mid", ThreadID: "t-mid"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}, nil, LoopCallbacks{})
		if err == nil {
			t.Fatalf("expected error on mid-stream disconnect")
		}
		if calls.Load() != 1 {
			t.Fatalf("must NOT retry after partial text was streamed, got calls=%d", calls.Load())
		}
	})
}

func TestNormalizeMessagesStrictPairingDropsStrayAndDuplicateToolResults(t *testing.T) {
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "read"}}},
		// Context update injected between assistant tool_call and its tool_result!
		{Role: RoleContextUpdate, Content: []ContentBlock{{Type: BlockText, Text: "cwd changed"}}},
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "late result"}}},
		// Duplicate tool_result for same ID:
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "dup result"}}},
		// Second assistant with c2 followed by a stray c1 result AND c2 result:
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "bash"}}},
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "wrong turn"}}},
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "bash", Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "bash", Content: []ContentBlock{{Type: BlockText, Text: "dup c2"}}},
	}

	out := NormalizeMessages(msgs)

	// Verify invariant: every RoleToolResult MUST immediately follow a RoleAssistant (or another
	// RoleToolResult from that same assistant) whose ToolCalls contain its ToolCallID, with zero duplicates.
	var activeExpected map[string]bool
	seenResultIDs := map[string]int{}
	for idx, m := range out {
		switch m.Role {
		case RoleAssistant:
			activeExpected = map[string]bool{}
			for _, tc := range m.ToolCalls() {
				activeExpected[tc.ID] = true
			}
		case RoleToolResult:
			if activeExpected == nil || !activeExpected[m.ToolCallID] {
				t.Fatalf("msg[%d]: stray/unmatched RoleToolResult id=%q activeExpected=%v", idx, m.ToolCallID, activeExpected)
			}
			seenResultIDs[m.ToolCallID]++
			if seenResultIDs[m.ToolCallID] > 1 {
				t.Fatalf("msg[%d]: duplicate RoleToolResult for id=%q", idx, m.ToolCallID)
			}
		default:
			activeExpected = nil
		}
	}
	if seenResultIDs["c1"] != 1 || seenResultIDs["c2"] != 1 {
		t.Fatalf("expected exactly one paired tool_result for c1 and c2, got %v", seenResultIDs)
	}
}

func TestAnthropicAndCodexToolIDInputAndMCPNameSanitization(t *testing.T) {
	// 1. Valid IDs stay byte-for-byte identical (prompt-cache stability!).
	if got := sanitizeAnthropicToolID("toolu_01ABC_xyz-9"); got != "toolu_01ABC_xyz-9" {
		t.Fatalf("valid Anthropic tool ID must stay unchanged, got %q", got)
	}
	if got := sanitizeAnthropicToolID("call_123456"); got != "call_123456" {
		t.Fatalf("valid Codex tool ID must stay unchanged, got %q", got)
	}

	// 2. Invalid/long IDs map deterministically to ^[a-zA-Z0-9_-]{1,64}$ without collisions.
	validIDRe := regexp.MustCompile(`^[a-zA-Z0-9_-]{1,64}$`)
	bad1 := "call_abc|item:123/foo.bar " + strings.Repeat("x", 70) + "_A"
	bad2 := "call_abc|item:123/foo.bar " + strings.Repeat("x", 70) + "_B"
	s1 := sanitizeAnthropicToolID(bad1)
	s2 := sanitizeAnthropicToolID(bad2)
	if !validIDRe.MatchString(s1) || !validIDRe.MatchString(s2) {
		t.Fatalf("sanitized Anthropic IDs invalid: %q %q", s1, s2)
	}
	if s1 == s2 {
		t.Fatalf("distinct long IDs collided in sanitizeAnthropicToolID: %q", s1)
	}
	if sanitizeCodexCallID(strings.Repeat("k", 70)+"_1") == sanitizeCodexCallID(strings.Repeat("k", 70)+"_2") {
		t.Fatalf("distinct long IDs collided in sanitizeCodexCallID")
	}

	// 3. buildAnthropicMessages sanitizes tool_use.id + tool_result.tool_use_id identically
	//    and guarantees tool_use.input is ALWAYS a JSON object even for array/string args.
	wire := buildAnthropicMessages([]Message{
		{Role: RoleAssistant, Content: []ContentBlock{
			{Type: BlockToolCall, ID: bad1, Name: "read", Arguments: json.RawMessage(`["not","an","object"]`)},
		}},
		{Role: RoleToolResult, ToolCallID: bad1, ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
	}, "claude-opus-5-5", true)
	if len(wire) != 2 {
		t.Fatalf("expected 2 wire messages, got %d", len(wire))
	}
	tu := wire[0]["content"].([]map[string]any)[0]
	tr := wire[1]["content"].([]map[string]any)[0]
	if tu["id"] != s1 || tr["tool_use_id"] != s1 {
		t.Fatalf("tool_use.id (%v) and tool_result.tool_use_id (%v) mismatch want %q", tu["id"], tr["tool_use_id"], s1)
	}
	if _, ok := tu["input"].(map[string]any); !ok {
		t.Fatalf("tool_use.input must always be JSON object, got %T (%v)", tu["input"], tu["input"])
	}

	// 4. formatMCPToolName keeps normal names intact and sanitizes long/dotted names to <= 63 chars.
	if got := formatMCPToolName("morph-plugins", "space_read"); got != "mcp__morph-plugins__space_read" {
		t.Fatalf("normal MCP tool name changed: %q", got)
	}
	n1 := formatMCPToolName("my.corp:server", "very_long_tool_name_"+strings.Repeat("a", 50)+"_1")
	n2 := formatMCPToolName("my.corp:server", "very_long_tool_name_"+strings.Repeat("a", 50)+"_2")
	validToolRe := regexp.MustCompile(`^[a-zA-Z0-9_-]{1,63}$`)
	if !validToolRe.MatchString(n1) || !validToolRe.MatchString(n2) || n1 == n2 {
		t.Fatalf("sanitized MCP tool names invalid or collided: %q %q", n1, n2)
	}
}

func TestCodexEncryptedContentModelScopingAndThinkingSignature400Recovery(t *testing.T) {
	// 1. Codex encrypted_content kept for same model family (cache hit), omitted on model switch.
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}},
		{Role: RoleAssistant, Provider: model.ProviderCodex, ModelID: "gpt-6.2-sol", Content: []ContentBlock{
			{Type: BlockThinking, Thinking: "old thought", EncryptedContent: "enc-from-6.2"},
			{Type: BlockText, Text: "ans"},
		}},
	}
	sameModelItems := buildCodexInputItemsForModel(msgs, "gpt-6.2-sol")
	sameJSON, _ := json.Marshal(sameModelItems)
	if !strings.Contains(string(sameJSON), "enc-from-6.2") {
		t.Fatalf("expected encrypted_content preserved for same Codex model family")
	}
	diffModelItems := buildCodexInputItemsForModel(msgs, "gpt-6.3-astra")
	diffJSON, _ := json.Marshal(diffModelItems)
	if strings.Contains(string(diffJSON), "enc-from-6.2") {
		t.Fatalf("expected encrypted_content omitted when switching Codex model family")
	}

	// 2. HTTP 400 invalid thinking signature triggers automatic StripThinkingSignatures + retry.
	var calls atomic.Int32
	sess := &Session{
		ID:       "s-sig",
		ThreadID: "t-sig",
		Messages: []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "q1"}}},
			{Role: RoleAssistant, Provider: model.ProviderClaude, ModelID: "claude-opus-5-5", Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "step 1", ThinkingSignature: "corrupt-sig-xyz"},
				{Type: BlockText, Text: "a1"},
			}},
		},
	}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			n := calls.Add(1)
			raw, _ := json.Marshal(req.Messages)
			if n == 1 {
				if !strings.Contains(string(raw), "corrupt-sig-xyz") {
					t.Fatalf("normal attempt 1 must preserve thinking signature for prompt cache")
				}
				return nil, &ProviderError{
					Provider:                 model.ProviderClaude,
					StatusCode:               http.StatusBadRequest,
					Message:                  `{"type":"error","error":{"type":"invalid_request_error","message":"messages.1.content.0: Invalid signature in thinking block"}}`,
					InvalidThinkingSignature: true,
				}
			}
			if strings.Contains(string(raw), "corrupt-sig-xyz") {
				t.Fatalf("attempt 2 after signature recovery still contained corrupt signature")
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "recovered after strip"}}},
			}, nil
		},
		BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-opus-5-5"},
		Registry:    NewDefaultRegistry(false),
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "continue"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("expected automatic recovery from invalid thinking signature 400, got: %v", err)
	}
	if res.ResponseText != "recovered after strip" || calls.Load() != 2 {
		t.Fatalf("unexpected recovery result=%q calls=%d", res.ResponseText, calls.Load())
	}
}

func TestStdioMCPClientHandlesOver4MiBLineAndSurvivesOversizedLine(t *testing.T) {
	pr, pw := io.Pipe()
	defer pr.Close()

	cl := &StdioMCPClient{
		Name:    "test-stdio",
		pending: map[int64]chan stdioRPCResp{},
		closed:  make(chan struct{}),
	}
	ch1 := make(chan stdioRPCResp, 1)
	ch2 := make(chan stdioRPCResp, 1)
	cl.pending[1] = ch1
	cl.pending[2] = ch2

	go cl.readLoop(pr)

	// 1. A 6 MiB JSON-RPC line (exceeding old 4 MiB bufio.Scanner cap) must succeed intact.
	bigVal := strings.Repeat("S", 6*1024*1024)
	line1 := fmt.Sprintf(`{"jsonrpc":"2.0","id":1,"result":{"data":%q}}`+"\n", bigVal)
	line2 := `{"jsonrpc":"2.0","id":2,"result":{"ok":true}}` + "\n"
	go func() {
		_, _ = io.WriteString(pw, line1)
		_, _ = io.WriteString(pw, line2)
		_ = pw.Close()
	}()

	r1 := <-ch1
	if r1.err != nil || len(r1.result) < 6*1024*1024 {
		t.Fatalf("expected 6 MiB stdio MCP line parsed cleanly, got err=%v len=%d", r1.err, len(r1.result))
	}
	r2 := <-ch2
	if r2.err != nil || !strings.Contains(string(r2.result), `"ok":true`) {
		t.Fatalf("expected follow-up stdio MCP line parsed cleanly, got err=%v res=%s", r2.err, string(r2.result))
	}
}
