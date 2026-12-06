package agent

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// ProviderClient dispatches streaming LLM completions directly to configured upstream APIs
// (Anthropic Messages, OpenAI Responses, DeepSeek / OpenAI-compatible, and custom providers).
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
	rateLimited := resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == 529
	retryable := rateLimited || resp.StatusCode == http.StatusInternalServerError ||
		resp.StatusCode == http.StatusBadGateway || resp.StatusCode == http.StatusServiceUnavailable ||
		resp.StatusCode == http.StatusGatewayTimeout
	return &ProviderError{
		Provider:        provider,
		StatusCode:      resp.StatusCode,
		Message:         msg,
		RateLimited:     rateLimited,
		ContextOverflow: IsContextOverflowMessage(msg),
		Retryable:       retryable,
	}
}

func applyCustomHeaders(h http.Header, headers map[string]string) {
	for k, v := range headers {
		if strings.TrimSpace(k) != "" {
			h.Set(k, v)
		}
	}
}
