package agent

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const maxSSEScannerBytes = 16 * 1024 * 1024 // 16 MiB max single SSE event line

// ProviderClient dispatches streaming LLM completions to all 4 Morph Code providers
// (Anthropic Claude, OpenAI Codex Responses, Google Antigravity CCA, DeepSeek Chat Completions)
// through morphcode's local PassthroughProxy.
type ProviderClient struct {
	HTTPClient *http.Client
}

// NewProviderClient returns a ProviderClient configured for long-lived SSE streaming turns.
func NewProviderClient() *ProviderClient {
	return &ProviderClient{
		HTTPClient: &http.Client{
			// No overall Client.Timeout because streaming turns can legitimately run for many minutes;
			// per-turn cancellation and idle timeouts are handled via ctx.
			Transport: &http.Transport{
				MaxIdleConns:          32,
				MaxIdleConnsPerHost:   16,
				IdleConnTimeout:       90 * time.Second,
				ResponseHeaderTimeout: 3 * time.Minute,
				DisableCompression:    true,
			},
		},
	}
}

func (c *ProviderClient) httpClient() *http.Client {
	if c != nil && c.HTTPClient != nil {
		return c.HTTPClient
	}
	return http.DefaultClient
}

// StreamCompletion routes req to the appropriate native wire driver for req.Provider.
func (c *ProviderClient) StreamCompletion(ctx context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
	req.Messages = NormalizeMessages(req.Messages)

	if strings.TrimSpace(req.CustomProviderID) != "" {
		switch req.CustomProtocol {
		case model.ProtocolAnthropic:
			return c.streamAnthropic(ctx, req, cb)
		case model.ProtocolOpenAIResponses:
			return c.streamCodex(ctx, req, cb)
		default:
			return c.streamOpenAICompat(ctx, req, cb)
		}
	}

	switch req.Provider {
	case model.ProviderClaude:
		return c.streamAnthropic(ctx, req, cb)
	case model.ProviderCodex:
		return c.streamCodex(ctx, req, cb)
	case model.ProviderDeepSeek:
		return c.streamOpenAICompat(ctx, req, cb)
	default:
		return nil, fmt.Errorf("unsupported agent provider: %s", req.Provider)
	}
}

func classifyHTTPError(provider model.Provider, resp *http.Response) *ProviderError {
	bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 8192))
	msg := strings.TrimSpace(string(bodyBytes))
	if msg == "" {
		msg = resp.Status
	}
	code := resp.StatusCode
	rateLimited := code == http.StatusTooManyRequests || code == 529
	unavailable := code == http.StatusBadGateway || code == http.StatusServiceUnavailable ||
		code == http.StatusGatewayTimeout || (code >= 520 && code <= 524)
	retryable := rateLimited || unavailable || code == http.StatusInternalServerError ||
		code == http.StatusRequestTimeout || code == 525 || code == 526
	payloadTooLarge := code == http.StatusRequestEntityTooLarge || IsPayloadTooLargeMessage(msg)
	contextOverflow := payloadTooLarge || IsContextOverflowMessage(msg)
	invalidThinkingSig := code == http.StatusBadRequest && IsInvalidThinkingSignatureMessage(msg)
	return &ProviderError{
		Provider:                 provider,
		StatusCode:               code,
		Message:                  msg,
		RateLimited:              rateLimited,
		ContextOverflow:          contextOverflow,
		PayloadTooLarge:          payloadTooLarge,
		InvalidThinkingSignature: invalidThinkingSig,
		Retryable:                retryable,
		UpstreamUnavailable:      unavailable,
	}
}

// classifyTransportError wraps non-canceled HTTP transport and SSE stream read failures into a
// structured ProviderError so RunLoop can safely retry pre-output disconnects (connection reset,
// unexpected EOF, header timeouts, HTTP/2 resets) while leaving caller cancellation and
// deterministic buffer overflows untouched.
func classifyTransportError(ctx context.Context, provider model.Provider, op string, err error) error {
	if err == nil {
		return nil
	}
	if ctx != nil && ctx.Err() != nil {
		return ctx.Err()
	}
	if errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return err
	}
	if errors.Is(err, bufio.ErrTooLong) {
		return &ProviderError{
			Provider:   provider,
			StatusCode: http.StatusBadGateway,
			Message:    fmt.Sprintf("%s: stream event exceeded %d-byte buffer limit", op, maxSSEScannerBytes),
			Retryable:  false,
		}
	}
	lower := strings.ToLower(err.Error())
	unavailable := strings.Contains(lower, "connection refused") ||
		strings.Contains(lower, "no such host")
	return &ProviderError{
		Provider:            provider,
		StatusCode:          http.StatusBadGateway,
		Message:             fmt.Sprintf("%s: %v", op, err),
		Retryable:           true,
		UpstreamUnavailable: unavailable,
	}
}

func setMorphProxyHeaders(h http.Header, req LLMRequest) {
	if req.MemberID != "" {
		h.Set("X-Morph-Member", req.MemberID)
	}
	if req.ThreadID != "" {
		h.Set("X-Morph-Thread", req.ThreadID)
	}
}

func applyCustomHeaders(h http.Header, headers map[string]string) {
	for k, v := range headers {
		if strings.TrimSpace(k) != "" {
			h.Set(k, v)
		}
	}
}
