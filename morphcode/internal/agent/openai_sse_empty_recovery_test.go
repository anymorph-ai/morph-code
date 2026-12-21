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
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestParseOpenAICompatSSEErrorDetectionAndClassification(t *testing.T) {
	t.Run("inline 502 error with provider metadata before DONE", func(t *testing.T) {
		sse := strings.Join([]string{
			`data: {"id":"gen-1","model":"deepseek/deepseek-v4.1-flash-ultrafast","error":{"code":502,"message":"Provider returned error","metadata":{"provider_name":"Amazon Bedrock","raw":"throttled"}}}`,
			`data: [DONE]`,
			``,
		}, "\n")
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) {
			t.Fatalf("expected ProviderError, got %v", err)
		}
		if pErr.StatusCode != 502 || !pErr.Retryable || pErr.RateLimited || pErr.ContextOverflow {
			t.Fatalf("unexpected error classification: %+v", pErr)
		}
		if !strings.Contains(pErr.Message, "Amazon Bedrock") || !strings.Contains(pErr.Message, "throttled") {
			t.Fatalf("expected metadata details in error message, got %q", pErr.Message)
		}
	})

	t.Run("inline 429 rate limit error", func(t *testing.T) {
		sse := "data: {\"error\":{\"code\":429,\"message\":\"Rate limit exceeded\",\"type\":\"rate_limit_error\"}}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || pErr.StatusCode != 429 || !pErr.RateLimited || !pErr.Retryable {
			t.Fatalf("expected retryable 429 RateLimited ProviderError, got %+v", err)
		}
	})

	t.Run("inline context overflow error is non-retryable and flagged", func(t *testing.T) {
		sse := "data: {\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"maximum context length is 128000 tokens\",\"type\":\"invalid_request_error\"}}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-eco", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || !pErr.ContextOverflow || pErr.Retryable || pErr.StatusCode != 400 {
			t.Fatalf("expected non-retryable 400 ContextOverflow ProviderError, got %+v", err)
		}
	})

	t.Run("inline 400 client error is non-retryable", func(t *testing.T) {
		sse := "data: {\"error\":{\"code\":400,\"message\":\"invalid tool schema\",\"type\":\"invalid_request_error\"}}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-eco", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || pErr.StatusCode != 400 || pErr.Retryable {
			t.Fatalf("expected non-retryable 400 ProviderError, got %+v", err)
		}
	})

	t.Run("string error payload", func(t *testing.T) {
		sse := "data: {\"error\":\"upstream timeout\"}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || !pErr.Retryable || !strings.Contains(pErr.Message, "upstream timeout") {
			t.Fatalf("expected retryable string error, got %+v", err)
		}
	})

	t.Run("event error with JSON and plain text data", func(t *testing.T) {
		sseJSON := "event: error\ndata: {\"message\":\"gateway reset\"}\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sseJSON), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || !pErr.Retryable || !strings.Contains(pErr.Message, "gateway reset") {
			t.Fatalf("expected retryable ProviderError for JSON event:error, got %+v", err)
		}

		ssePlain := "event: error\ndata: upstream closed unexpectedly\n\n"
		_, err = parseOpenAICompatSSE(bytes.NewBufferString(ssePlain), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		pErr = nil
		if !errors.As(err, &pErr) || !pErr.Retryable || !strings.Contains(pErr.Message, "upstream closed unexpectedly") {
			t.Fatalf("expected retryable ProviderError for plain event:error, got %+v", err)
		}
	})

	t.Run("finish_reason error alone and followed by richer error chunk", func(t *testing.T) {
		sseAlone := "data: {\"id\":\"g1\",\"choices\":[{\"delta\":{},\"finish_reason\":\"error\"}]}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sseAlone), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || !pErr.Retryable || !strings.Contains(pErr.Message, "finish_reason=error") {
			t.Fatalf("expected retryable finish_reason=error ProviderError, got %+v", err)
		}

		sseFollowed := strings.Join([]string{
			`data: {"id":"g2","choices":[{"delta":{},"finish_reason":"error"}]}`,
			`data: {"error":{"code":503,"message":"Bedrock overloaded"}}`,
			`data: [DONE]`,
			``,
		}, "\n")
		_, err = parseOpenAICompatSSE(bytes.NewBufferString(sseFollowed), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		pErr = nil
		if !errors.As(err, &pErr) || pErr.StatusCode != 503 || !pErr.Retryable || !strings.Contains(pErr.Message, "Bedrock overloaded") {
			t.Fatalf("expected richer 503 ProviderError from subsequent chunk, got %+v", err)
		}
	})

	t.Run("choice-level error field", func(t *testing.T) {
		sse := "data: {\"choices\":[{\"delta\":{},\"error\":{\"code\":502,\"message\":\"choice upstream failure\"}}]}\n\ndata: [DONE]\n\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || pErr.StatusCode != 502 || !strings.Contains(pErr.Message, "choice upstream failure") {
			t.Fatalf("expected choice-level ProviderError, got %+v", err)
		}
	})

	t.Run("HTTP 200 raw non-SSE JSON error body", func(t *testing.T) {
		rawBody := "{\n  \"error\": {\n    \"code\": 502,\n    \"message\": \"Bad gateway from upstream\"\n  }\n}\n"
		_, err := parseOpenAICompatSSE(bytes.NewBufferString(rawBody), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || pErr.StatusCode != 502 || !pErr.Retryable || !strings.Contains(pErr.Message, "Bad gateway from upstream") {
			t.Fatalf("expected structured non-SSE 502 ProviderError, got %+v", err)
		}
	})

	t.Run("explicit null error does not trigger false positive", func(t *testing.T) {
		sse := "data: {\"id\":\"ok1\",\"model\":\"deepseek/deepseek-v4.1-flash-ultrafast\",\"error\":null,\"choices\":[{\"delta\":{\"content\":\"Hello\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n"
		res, err := parseOpenAICompatSSE(bytes.NewBufferString(sse), model.ProviderDeepSeek, "deepseek/deepseek-v4.1-flash-ultrafast", StreamCallbacks{})
		if err != nil {
			t.Fatalf("unexpected error on null error field: %v", err)
		}
		if res.Message.TextContent() != "Hello" {
			t.Fatalf("unexpected content: %q", res.Message.TextContent())
		}
	})
}

func TestBuildOpenAICompatMessagesSkipsEmptyAssistantHistory(t *testing.T) {
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "question"}}},
		{
			Role:     RoleAssistant,
			Provider: model.ProviderDeepSeek,
			ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
			Content: []ContentBlock{
				{Type: BlockThinking, Thinking: "plan"},
				{Type: BlockToolCall, ID: "call_1", Name: "web_fetch", Arguments: json.RawMessage(`{"url":"https://example.com"}`)},
			},
		},
		{Role: RoleToolResult, ToolCallID: "call_1", ToolName: "web_fetch", Content: []ContentBlock{{Type: BlockText, Text: "page text"}}},
		// Pre-fix empty assistant message saved on disk.
		{Role: RoleAssistant, Provider: model.ProviderDeepSeek, ModelID: "deepseek/deepseek-v4.1-flash-ultrafast"},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "follow up"}}},
	}

	wire := buildOpenAICompatMessages("sys", "", msgs)
	// Expect: system, user, assistant(tool_calls), tool, user (empty assistant skipped).
	if len(wire) != 5 {
		t.Fatalf("expected 5 wire messages (empty assistant omitted), got %d: %+v", len(wire), wire)
	}
	if wire[2]["role"] != "assistant" || wire[2]["tool_calls"] == nil {
		t.Fatalf("expected tool-call assistant preserved, got %+v", wire[2])
	}
	if _, hasReasoning := wire[2]["reasoning_content"]; hasReasoning {
		t.Fatalf("expected completed prior-turn reasoning_content stripped, got %+v", wire[2])
	}
	if wire[3]["role"] != "tool" || wire[4]["role"] != "user" || wire[4]["content"] != "follow up" {
		t.Fatalf("expected empty assistant removed between tool and follow-up user, got %+v", wire[3:])
	}
}

func TestRunLoopRetriesAndFailsExplicitlyOnEmptyStopEndTurn(t *testing.T) {
	origDelay := transientStepRetryBaseDelay
	transientStepRetryBaseDelay = time.Millisecond
	t.Cleanup(func() { transientStepRetryBaseDelay = origDelay })

	t.Run("recovers on retry after empty post-tool response without saving empty assistant", func(t *testing.T) {
		reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
		reg.Register(ToolDef{Name: "lookup", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			return toolOK("egress is $0.123/GB")
		})

		store := NewSessionStore(t.TempDir())
		sess := &Session{ID: "ns-empty-recover", ThreadID: "th-empty-recover"}

		var calls atomic.Int32
		res, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
				switch calls.Add(1) {
				case 1:
					return &LLMResponse{
						StopReason: StopToolUse,
						Message: Message{
							Role:     RoleAssistant,
							Provider: model.ProviderDeepSeek,
							ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
							Content: []ContentBlock{{
								Type:      BlockToolCall,
								ID:        "c1",
								Name:      "lookup",
								Arguments: json.RawMessage(`{}`),
							}},
						},
					}, nil
				case 2:
					// Empty StopEndTurn response (exact OpenGateway failure mode).
					return &LLMResponse{
						StopReason: StopEndTurn,
						Message: Message{
							Role:     RoleAssistant,
							Provider: model.ProviderDeepSeek,
							ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
						},
					}, nil
				default:
					if cb.OnTextDelta != nil {
						cb.OnTextDelta("Egress is $0.123/GB.")
					}
					return &LLMResponse{
						StopReason: StopEndTurn,
						Message: Message{
							Role:     RoleAssistant,
							Provider: model.ProviderDeepSeek,
							ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
							Content:  []ContentBlock{{Type: BlockText, Text: "Egress is $0.123/GB."}},
						},
					}, nil
				}
			},
			BaseRequest:  LLMRequest{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-ultrafast"},
			Registry:     reg,
			SessionStore: store,
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "egress fee?"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("expected retry to recover from empty response, got err=%v", err)
		}
		if res.ResponseText != "Egress is $0.123/GB." || calls.Load() != 3 {
			t.Fatalf("unexpected result=%+v calls=%d", res, calls.Load())
		}
		loaded, err := store.Load("ns-empty-recover")
		if err != nil {
			t.Fatalf("load session: %v", err)
		}
		// user, assistant(tool_call), tool_result, assistant(final text) — no empty assistant message!
		if len(loaded.Messages) != 4 {
			t.Fatalf("expected 4 persisted messages with no empty assistant, got %d: %+v", len(loaded.Messages), loaded.Messages)
		}
	})

	t.Run("fails explicitly after retries exhausted and never persists empty assistant", func(t *testing.T) {
		store := NewSessionStore(t.TempDir())
		sess := &Session{ID: "ns-empty-fail", ThreadID: "th-empty-fail"}

		var calls atomic.Int32
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				calls.Add(1)
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message: Message{
						Role:     RoleAssistant,
						Provider: model.ProviderDeepSeek,
						ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
					},
				}, nil
			},
			BaseRequest:  LLMRequest{Provider: model.ProviderDeepSeek, WireModel: "deepseek/deepseek-v4.1-flash-ultrafast"},
			Registry:     NewDefaultRegistry(false),
			SessionStore: store,
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hello"}}}, nil, LoopCallbacks{})
		var pErr *ProviderError
		if !errors.As(err, &pErr) || !strings.Contains(pErr.Message, "empty response") {
			t.Fatalf("expected explicit empty-response ProviderError, got %v", err)
		}
		if calls.Load() != maxTransientStepRetries+1 {
			t.Fatalf("expected %d attempts, got %d", maxTransientStepRetries+1, calls.Load())
		}
		if len(sess.Messages) != 1 || sess.Messages[0].Role != RoleUser {
			t.Fatalf("expected empty assistant never appended to session, got %+v", sess.Messages)
		}
		loaded, loadErr := store.Load("ns-empty-fail")
		if loadErr != nil || len(loaded.Messages) != 1 {
			t.Fatalf("expected persisted session to contain only user message, err=%v msgs=%+v", loadErr, loaded)
		}
	})

	t.Run("whitespace-only StopEndTurn retries cleanly", func(t *testing.T) {
		var calls atomic.Int32
		res, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
				if calls.Add(1) == 1 {
					if cb.OnTextDelta != nil {
						cb.OnTextDelta("   \n")
					}
					return &LLMResponse{
						StopReason: StopEndTurn,
						Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "   \n"}}},
					}, nil
				}
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Recovered"}}},
				}, nil
			},
			Registry: NewDefaultRegistry(false),
		}, &Session{ID: "ns-ws", ThreadID: "th-ws"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}, nil, LoopCallbacks{})
		if err != nil || res.ResponseText != "Recovered" || calls.Load() != 2 {
			t.Fatalf("expected whitespace-only StopEndTurn to retry and recover, res=%+v err=%v calls=%d", res, err, calls.Load())
		}
	})

	t.Run("end-to-end ProviderClient SSE error and bare DONE retry, while mid-stream error after text does not duplicate", func(t *testing.T) {
		for _, mode := range []string{"sse_error", "bare_done"} {
			t.Run(mode, func(t *testing.T) {
				reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
				reg.Register(ToolDef{Name: "ping", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
					return toolOK("pong")
				})

				var reqNum atomic.Int32
				srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
					w.Header().Set("Content-Type", "text/event-stream")
					switch reqNum.Add(1) {
					case 1:
						fmt.Fprint(w, "data: {\"id\":\"c1\",\"model\":\"deepseek/deepseek-v4.1-flash-ultrafast\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"tc1\",\"function\":{\"name\":\"ping\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n")
						fmt.Fprint(w, "data: [DONE]\n\n")
					case 2:
						if mode == "sse_error" {
							fmt.Fprint(w, "data: {\"error\":{\"code\":502,\"message\":\"Provider returned error\"}}\n\n")
							fmt.Fprint(w, "data: [DONE]\n\n")
						} else {
							fmt.Fprint(w, "data: [DONE]\n\n")
						}
					default:
						fmt.Fprint(w, "data: {\"id\":\"c3\",\"model\":\"deepseek/deepseek-v4.1-flash-ultrafast\",\"choices\":[{\"delta\":{\"content\":\"Final pong answer\"},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":10,\"total_tokens\":110}}\n\n")
						fmt.Fprint(w, "data: [DONE]\n\n")
					}
				}))
				defer srv.Close()

				client := NewProviderClient()
				sess := &Session{ID: "ns-e2e-" + mode, ThreadID: "th-e2e-" + mode}
				res, err := RunLoop(context.Background(), LoopConfig{
					Stream: client.StreamCompletion,
					BaseRequest: LLMRequest{
						Provider:     model.ProviderDeepSeek,
						WireModel:    "deepseek/deepseek-v4.1-flash-ultrafast",
						BaseURL: srv.URL, APIKey: "test-key",
					},
					Registry: reg,
				}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "ping"}}}, nil, LoopCallbacks{})
				if err != nil {
					t.Fatalf("mode %s expected retry recovery, got err=%v", mode, err)
				}
				if res.ResponseText != "Final pong answer" || reqNum.Load() != 3 {
					t.Fatalf("mode %s unexpected res=%+v reqNum=%d", mode, res, reqNum.Load())
				}
				if len(sess.Messages) != 4 {
					t.Fatalf("mode %s expected 4 clean session messages, got %d: %+v", mode, len(sess.Messages), sess.Messages)
				}
			})
		}

		// Mid-stream SSE error AFTER visible text deltas must NOT retry (prevents duplicated text).
		var midCalls atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			midCalls.Add(1)
			w.Header().Set("Content-Type", "text/event-stream")
			fmt.Fprint(w, "data: {\"id\":\"m1\",\"choices\":[{\"delta\":{\"content\":\"Partial answer\"}}]}\n\n")
			fmt.Fprint(w, "data: {\"error\":{\"code\":502,\"message\":\"stream dropped mid-turn\"}}\n\n")
			fmt.Fprint(w, "data: [DONE]\n\n")
		}))
		defer srv.Close()

		client := NewProviderClient()
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: client.StreamCompletion,
			BaseRequest: LLMRequest{
				Provider:     model.ProviderDeepSeek,
				WireModel:    "deepseek/deepseek-v4.1-flash-ultrafast",
				BaseURL: srv.URL, APIKey: "test-key",
			},
			Registry: NewDefaultRegistry(false),
		}, &Session{ID: "ns-mid", ThreadID: "th-mid"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}, nil, LoopCallbacks{})
		if err == nil || !strings.Contains(err.Error(), "stream dropped mid-turn") {
			t.Fatalf("expected mid-stream error surfaced, got %v", err)
		}
		if midCalls.Load() != 1 {
			t.Fatalf("expected no retry after visible text emitted, got %d calls", midCalls.Load())
		}
	})
}

func TestRunLoopThinkingOnlyStopEndTurnRecoversOrRollsBack(t *testing.T) {
	t.Run("recovers after one nudge", func(t *testing.T) {
		var calls atomic.Int32
		sess := &Session{ID: "ns-think-end-ok", ThreadID: "th-1"}
		res, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				if calls.Add(1) == 1 {
					return &LLMResponse{
						StopReason: StopEndTurn,
						Message: Message{
							Role:     RoleAssistant,
							Provider: model.ProviderDeepSeek,
							ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
							Content:  []ContentBlock{{Type: BlockThinking, Thinking: "let me think..."}},
						},
					}, nil
				}
				last := req.Messages[len(req.Messages)-1]
				if last.Role != RoleUser || !strings.Contains(last.TextContent(), "without producing any text or tool call") {
					t.Errorf("expected thinking-only end_turn nudge, got %+v", last)
				}
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message: Message{
						Role:    RoleAssistant,
						Content: []ContentBlock{{Type: BlockText, Text: "Final answer after thinking."}},
					},
				}, nil
			},
			Registry: NewDefaultRegistry(false),
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "solve"}}}, nil, LoopCallbacks{})
		if err != nil || res.ResponseText != "Final answer after thinking." || calls.Load() != 2 {
			t.Fatalf("expected recovery after thinking-only StopEndTurn, res=%+v err=%v calls=%d", res, err, calls.Load())
		}
	})

	t.Run("rolls back scratch messages and errors when second attempt is also thinking-only", func(t *testing.T) {
		store := NewSessionStore(t.TempDir())
		sess := &Session{ID: "ns-think-end-fail", ThreadID: "th-2"}
		var calls atomic.Int32
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				calls.Add(1)
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message: Message{
						Role:     RoleAssistant,
						Provider: model.ProviderDeepSeek,
						ModelID:  "deepseek/deepseek-v4.1-flash-ultrafast",
						Content:  []ContentBlock{{Type: BlockThinking, Thinking: "still thinking"}},
					},
				}, nil
			},
			Registry:     NewDefaultRegistry(false),
			SessionStore: store,
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "solve"}}}, nil, LoopCallbacks{})
		if err == nil || !strings.Contains(err.Error(), "without producing any text or tool call") {
			t.Fatalf("expected explicit error for repeated thinking-only StopEndTurn, got %v", err)
		}
		if calls.Load() != 2 {
			t.Fatalf("expected 2 attempts (initial + 1 nudge), got %d", calls.Load())
		}
		if len(sess.Messages) != 1 || sess.Messages[0].Role != RoleUser {
			t.Fatalf("expected thinking-only scratch messages rolled back, got %+v", sess.Messages)
		}
		loaded, loadErr := store.Load("ns-think-end-fail")
		if loadErr != nil || len(loaded.Messages) != 1 {
			t.Fatalf("expected persisted session rolled back to user message, err=%v msgs=%+v", loadErr, loaded)
		}
	})
}
