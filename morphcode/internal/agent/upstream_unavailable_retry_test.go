package agent

import (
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

func TestClassifyHTTPErrorMarksGatewayStatusesUpstreamUnavailable(t *testing.T) {
	cases := map[int]bool{
		http.StatusBadGateway:          true,
		http.StatusServiceUnavailable:  true,
		http.StatusGatewayTimeout:      true,
		http.StatusInternalServerError: false,
		http.StatusTooManyRequests:     false,
		http.StatusBadRequest:          false,
	}
	for status, want := range cases {
		resp := &http.Response{StatusCode: status, Status: http.StatusText(status), Body: io.NopCloser(strings.NewReader(""))}
		got := classifyHTTPError(model.ProviderCodex, resp).UpstreamUnavailable
		if got != want {
			t.Errorf("HTTP %d: UpstreamUnavailable=%v, want %v", status, got, want)
		}
	}
}

func setUpstreamRetryTiming(t *testing.T, base, window time.Duration) {
	t.Helper()
	origBase, origWindow := transientStepRetryBaseDelay, upstreamUnavailableRetryWindow
	transientStepRetryBaseDelay = base
	upstreamUnavailableRetryWindow = window
	t.Cleanup(func() {
		transientStepRetryBaseDelay = origBase
		upstreamUnavailableRetryWindow = origWindow
	})
}

func unavailableErr() error {
	return &ProviderError{Provider: model.ProviderCodex, StatusCode: http.StatusBadGateway, Message: "502 Bad Gateway", Retryable: true, UpstreamUnavailable: true}
}

// A Cloud morphcode restart (deploy) leaves the proxy answering 502 for ~30s. The turn must ride it out
// instead of failing after the generic two retries.
func TestRunLoopRidesOutUpstreamRestartBeyondGenericRetries(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 5*time.Second)

	failures := maxTransientStepRetries + 4
	var calls atomic.Int32
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			if int(calls.Add(1)) <= failures {
				return nil, unavailableErr()
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "back"}}},
			}, nil
		},
		BaseRequest: LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:    NewDefaultRegistry(false),
	}, &Session{ID: "s-outage", ThreadID: "t-outage"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed during a short upstream outage: %v", err)
	}
	if res.ResponseText != "back" {
		t.Fatalf("expected recovered response, got %q", res.ResponseText)
	}
	if got := int(calls.Load()); got != failures+1 {
		t.Fatalf("expected %d attempts, got %d", failures+1, got)
	}
}

func TestRunLoopFailsExplicitlyWhenUpstreamStaysDownPastWindow(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 40*time.Millisecond)

	var calls atomic.Int32
	start := time.Now()
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			calls.Add(1)
			return nil, unavailableErr()
		},
		BaseRequest: LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:    NewDefaultRegistry(false),
	}, &Session{ID: "s-down", ThreadID: "t-down"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	var pErr *ProviderError
	if !errors.As(err, &pErr) || pErr.StatusCode != http.StatusBadGateway {
		t.Fatalf("expected the 502 ProviderError after the window, got %v", err)
	}
	if elapsed := time.Since(start); elapsed < 40*time.Millisecond || elapsed > 2*time.Second {
		t.Fatalf("expected to give up shortly after the 40ms window, took %v", elapsed)
	}
	if calls.Load() <= int32(maxTransientStepRetries+1) {
		t.Fatalf("expected more than the generic %d attempts inside the window, got %d", maxTransientStepRetries+1, calls.Load())
	}
}

func TestRunLoopDoesNotRetryUpstreamOutageAfterPartialOutput(t *testing.T) {
	setUpstreamRetryTiming(t, time.Millisecond, 5*time.Second)

	var calls atomic.Int32
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
			calls.Add(1)
			if cb.OnTextDelta != nil {
				cb.OnTextDelta("partial")
			}
			return nil, unavailableErr()
		},
		BaseRequest: LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:    NewDefaultRegistry(false),
	}, &Session{ID: "s-partial", ThreadID: "t-partial"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	if err == nil {
		t.Fatalf("expected failure after partial output")
	}
	if calls.Load() != 1 {
		t.Fatalf("expected no retry after partial output, got %d attempts", calls.Load())
	}
}
