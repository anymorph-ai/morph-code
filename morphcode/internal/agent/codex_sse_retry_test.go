package agent

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (f roundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

func sseHTTPResponse(body string) *http.Response {
	return &http.Response{
		StatusCode: http.StatusOK,
		Status:     "200 OK",
		Header:     http.Header{"Content-Type": []string{"text/event-stream"}},
		Body:       io.NopCloser(strings.NewReader(body)),
	}
}

func TestParseCodexSSERetryClassification(t *testing.T) {
	tests := []struct {
		name            string
		sse             string
		wantRetryable   bool
		wantRateLimited bool
		wantOverflow    bool
		wantStatusCode  int
	}{
		{
			name: "response.failed server_error with OpenAI generic retry message",
			sse: `data: {"type":"response.failed","response":{"id":"resp_1","status":"failed","error":{"code":"server_error","message":"An error occurred while processing your request. You can retry your request, or contact us through our help center at help.openai.com if the error persists. Please include the request ID a5934fa2-a33a-4c5b-92cb-5e6d508f0aa7 in your message."}}}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "response.failed server_error with terse message",
			sse: `data: {"type":"response.failed","response":{"id":"resp_2","error":{"code":"server_error","message":"Internal failure"}}}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "top-level error event with server_error code",
			sse: `data: {"type":"error","code":"server_error","message":"Temporary backend fault","param":null}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "nested error event with server_error type",
			sse: `data: {"type":"error","error":{"type":"server_error","message":"Unexpected fault"}}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "response.failed retry message without error code",
			sse: `data: {"type":"response.failed","response":{"error":{"message":"An error occurred while processing your request. You can retry your request."}}}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "response.failed rate_limit_exceeded",
			sse: `data: {"type":"response.failed","response":{"error":{"code":"rate_limit_exceeded","message":"Rate limit reached"}}}` + "\n\n",
			wantRetryable:   true,
			wantRateLimited: true,
			wantOverflow:    false,
			wantStatusCode:  http.StatusTooManyRequests,
		},
		{
			name: "response.failed context_length_exceeded detected from code",
			sse: `data: {"type":"response.failed","response":{"error":{"code":"context_length_exceeded","message":"Input is over the limit"}}}` + "\n\n",
			wantRetryable:   false,
			wantRateLimited: false,
			wantOverflow:    true,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "invalid_request_error stays non-retryable even with try again wording",
			sse: `data: {"type":"error","error":{"type":"invalid_request_error","code":"invalid_value","message":"Bad parameter, please try again with valid input"}}` + "\n\n",
			wantRetryable:   false,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
		{
			name: "invalid_prompt stays non-retryable",
			sse: `data: {"type":"response.failed","response":{"error":{"code":"invalid_prompt","message":"Invalid prompt"}}}` + "\n\n",
			wantRetryable:   false,
			wantRateLimited: false,
			wantOverflow:    false,
			wantStatusCode:  http.StatusInternalServerError,
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			_, err := parseCodexSSE(bytes.NewBufferString(tc.sse), model.ProviderCodex, "gpt-6.3-astra", StreamCallbacks{})
			var pErr *ProviderError
			if !errors.As(err, &pErr) {
				t.Fatalf("expected *ProviderError, got %T (%v)", err, err)
			}
			if pErr.Retryable != tc.wantRetryable {
				t.Errorf("Retryable=%v, want %v (err=%+v)", pErr.Retryable, tc.wantRetryable, pErr)
			}
			if pErr.RateLimited != tc.wantRateLimited {
				t.Errorf("RateLimited=%v, want %v (err=%+v)", pErr.RateLimited, tc.wantRateLimited, pErr)
			}
			if pErr.ContextOverflow != tc.wantOverflow {
				t.Errorf("ContextOverflow=%v, want %v (err=%+v)", pErr.ContextOverflow, tc.wantOverflow, pErr)
			}
			if pErr.StatusCode != tc.wantStatusCode {
				t.Errorf("StatusCode=%d, want %d (err=%+v)", pErr.StatusCode, tc.wantStatusCode, pErr)
			}
		})
	}
}

func TestRunLoopRetriesCodexSSEFailureAfterThinkingDelta(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 5*time.Second)

	var calls atomic.Int32
	var seenTurnStates []string
	var thinkingDeltas []string
	client := &ProviderClient{
		HTTPClient: &http.Client{
			Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
				n := calls.Add(1)
				seenTurnStates = append(seenTurnStates, r.Header.Get("x-codex-turn-state"))
				if n == 1 {
					return sseHTTPResponse(
						"data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Checking Slack thread...\"}\n\n" +
							"data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp_fail\",\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"An error occurred while processing your request. You can retry your request, or contact us through our help center at help.openai.com if the error persists. Please include the request ID a5934fa2-a33a-4c5b-92cb-5e6d508f0aa7 in your message.\"}}}\n\n",
					), nil
				}
				return sseHTTPResponse(
					"data: {\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"Retrying check...\"}\n\n" +
						"data: {\"type\":\"response.output_text.delta\",\"delta\":\"Checked.\"}\n\n" +
						"data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_ok\",\"model\":\"gpt-6.3-astra\",\"usage\":{\"input_tokens\":120,\"output_tokens\":10}}}\n\n",
				), nil
			}),
		},
	}

	sess := &Session{
		ID:                  "s-codex-sse-retry",
		ThreadID:            "t-codex-sse-retry",
		CodexTurnState:      "ts-pinned-worker",
		CodexTurnStateModel: "gpt-6.3-astra",
		LastLLMCallAt:       time.Now().UTC(),
	}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream: client.StreamCompletion,
		BaseRequest: LLMRequest{
			Provider:     model.ProviderCodex,
			WireModel:    "gpt-6.3-astra",
			BaseURL: "http://proxy.test", APIKey: "test-key",
			SystemPrompt: "System",
		},
		Registry: NewDefaultRegistry(false),
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "check"}}}, nil, LoopCallbacks{
		OnThinkingDelta: func(d string) {
			thinkingDeltas = append(thinkingDeltas, d)
		},
	})
	if err != nil {
		t.Fatalf("expected RunLoop to retry after thinking-only SSE server_error, got %v", err)
	}
	if res.ResponseText != "Checked." {
		t.Fatalf("expected recovered response text, got %q", res.ResponseText)
	}
	if got := calls.Load(); got != 2 {
		t.Fatalf("expected 2 attempts, got %d", got)
	}
	if len(thinkingDeltas) != 2 || thinkingDeltas[0] != "Checking Slack thread..." {
		t.Fatalf("expected thinking delta before failure and on retry, got %v", thinkingDeltas)
	}
	if len(seenTurnStates) != 2 || seenTurnStates[0] != "ts-pinned-worker" || seenTurnStates[1] != "" {
		t.Fatalf("expected x-codex-turn-state cleared on retry, got %v", seenTurnStates)
	}
}

func TestRunLoopDoesNotRetryCodexSSEFailureAfterTextDelta(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 5*time.Second)

	var calls atomic.Int32
	client := &ProviderClient{
		HTTPClient: &http.Client{
			Transport: roundTripFunc(func(_ *http.Request) (*http.Response, error) {
				calls.Add(1)
				return sseHTTPResponse(
					"data: {\"type\":\"response.output_text.delta\",\"delta\":\"Partial answer\"}\n\n" +
						"data: {\"type\":\"response.failed\",\"response\":{\"id\":\"resp_fail\",\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"An error occurred while processing your request. You can retry your request.\"}}}\n\n",
				), nil
			}),
		},
	}

	_, err := RunLoop(context.Background(), LoopConfig{
		Stream: client.StreamCompletion,
		BaseRequest: LLMRequest{
			Provider:     model.ProviderCodex,
			WireModel:    "gpt-6.3-astra",
			BaseURL: "http://proxy.test", APIKey: "test-key",
			SystemPrompt: "System",
		},
		Registry: NewDefaultRegistry(false),
	}, &Session{ID: "s-codex-partial", ThreadID: "t-codex-partial"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "check"}}}, nil, LoopCallbacks{})
	if err == nil {
		t.Fatalf("expected error after partial text output")
	}
	if got := calls.Load(); got != 1 {
		t.Fatalf("expected no retry after text delta, got %d attempts", got)
	}
}
