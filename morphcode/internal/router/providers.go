package router

import (
	"errors"
	"fmt"
	"os"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var ErrProviderNotConfigured = errors.New("provider api key or custom provider is not configured")

// EndpointConfig holds the resolved direct HTTP endpoint and credentials for a provider turn.
type EndpointConfig struct {
	Provider         model.Provider
	CustomProviderID string
	Protocol         model.CustomProviderProtocol
	BaseURL          string
	APIKey           string
	Headers          map[string]string
}

func normalizeBuiltinProvider(raw string) model.Provider {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "claude", "anthropic":
		return model.ProviderClaude
	case "codex", "openai":
		return model.ProviderCodex
	case "deepseek":
		return model.ProviderDeepSeek
	default:
		return ""
	}
}

// DefaultBaseURL returns the official upstream API base URL for a built-in provider.
func DefaultBaseURL(provider model.Provider) string {
	switch provider {
	case model.ProviderClaude:
		return "https://api.anthropic.com"
	case model.ProviderCodex:
		return "https://api.openai.com/v1"
	case model.ProviderDeepSeek:
		return "https://api.deepseek.com/v1"
	default:
		return ""
	}
}

// EnvAPIKey reads the standard local environment variable API key for a built-in provider.
func EnvAPIKey(provider model.Provider) string {
	switch provider {
	case model.ProviderClaude:
		return strings.TrimSpace(os.Getenv("ANTHROPIC_API_KEY"))
	case model.ProviderCodex:
		return strings.TrimSpace(os.Getenv("OPENAI_API_KEY"))
	case model.ProviderDeepSeek:
		return strings.TrimSpace(os.Getenv("DEEPSEEK_API_KEY"))
	default:
		return ""
	}
}

// EnvBaseURL reads an optional standard local base URL override for a built-in provider.
func EnvBaseURL(provider model.Provider) string {
	switch provider {
	case model.ProviderClaude:
		return strings.TrimRight(strings.TrimSpace(os.Getenv("ANTHROPIC_BASE_URL")), "/")
	case model.ProviderCodex:
		return strings.TrimRight(strings.TrimSpace(os.Getenv("OPENAI_BASE_URL")), "/")
	case model.ProviderDeepSeek:
		return strings.TrimRight(strings.TrimSpace(os.Getenv("DEEPSEEK_BASE_URL")), "/")
	default:
		return ""
	}
}

// APIKey returns the configured API key for a built-in provider (local providers.json first, then env).
func (r *ProviderStore) APIKey(provider model.Provider) string {
	p := normalizeBuiltinProvider(string(provider))
	if p == "" {
		return ""
	}
	if r != nil {
		r.mu.RLock()
		key := strings.TrimSpace(r.apiKeys[p])
		r.mu.RUnlock()
		if key != "" {
			return key
		}
	}
	return EnvAPIKey(p)
}

// HasAPIKey reports whether a built-in provider has an API key configured in providers.json or the environment.
func (r *ProviderStore) HasAPIKey(provider model.Provider) bool {
	return r.APIKey(provider) != ""
}

// SetAPIKey saves or clears an optional user API key for a built-in provider in 0600 providers.json.
func (r *ProviderStore) SetAPIKey(provider model.Provider, apiKey string) error {
	p := normalizeBuiltinProvider(string(provider))
	if p == "" {
		return fmt.Errorf("unsupported built-in provider %q", provider)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	trimmed := strings.TrimSpace(apiKey)
	if trimmed == "" {
		delete(r.apiKeys, p)
	} else {
		r.apiKeys[p] = trimmed
	}
	return r.saveLocked()
}

// BaseURL returns the effective API base URL for a built-in provider.
func (r *ProviderStore) BaseURL(provider model.Provider) string {
	p := normalizeBuiltinProvider(string(provider))
	if p == "" {
		return ""
	}
	if r != nil {
		r.mu.RLock()
		u := strings.TrimRight(strings.TrimSpace(r.baseURLs[p]), "/")
		r.mu.RUnlock()
		if u != "" {
			return u
		}
	}
	if envURL := EnvBaseURL(p); envURL != "" {
		return envURL
	}
	return DefaultBaseURL(p)
}

// SetBaseURL saves or clears an optional base URL override for a built-in provider.
func (r *ProviderStore) SetBaseURL(provider model.Provider, baseURL string) error {
	p := normalizeBuiltinProvider(string(provider))
	if p == "" {
		return fmt.Errorf("unsupported built-in provider %q", provider)
	}
	r.mu.Lock()
	defer r.mu.Unlock()
	trimmed := strings.TrimRight(strings.TrimSpace(baseURL), "/")
	if trimmed == "" {
		delete(r.baseURLs, p)
	} else {
		r.baseURLs[p] = trimmed
	}
	return r.saveLocked()
}

// BuiltinKeyStatus returns whether each built-in provider has an API key configured (from local config or env).
func (r *ProviderStore) BuiltinKeyStatus() map[string]bool {
	return map[string]bool{
		string(model.ProviderClaude):   r.HasAPIKey(model.ProviderClaude),
		string(model.ProviderCodex):    r.HasAPIKey(model.ProviderCodex),
		string(model.ProviderDeepSeek): r.HasAPIKey(model.ProviderDeepSeek),
	}
}

// ResolveEndpoint returns the direct upstream EndpointConfig for a built-in or custom provider.
func (r *ProviderStore) ResolveEndpoint(provider model.Provider, customProviderID string) (EndpointConfig, error) {
	if id := strings.TrimSpace(customProviderID); id != "" {
		cp, ok := r.Get(id)
		if !ok || !cp.Enabled {
			return EndpointConfig{}, fmt.Errorf("%w: custom provider %q", ErrProviderNotConfigured, id)
		}
		return EndpointConfig{
			Provider:         model.Provider(cp.ID),
			CustomProviderID: cp.ID,
			Protocol:         cp.Protocol,
			BaseURL:          cp.BaseURL,
			APIKey:           cp.APIKey,
			Headers:          cloneStringMap(cp.Headers),
		}, nil
	}

	p := normalizeBuiltinProvider(string(provider))
	if p == "" {
		if cp, ok := r.Get(string(provider)); ok && cp.Enabled {
			return EndpointConfig{
				Provider:         model.Provider(cp.ID),
				CustomProviderID: cp.ID,
				Protocol:         cp.Protocol,
				BaseURL:          cp.BaseURL,
				APIKey:           cp.APIKey,
				Headers:          cloneStringMap(cp.Headers),
			}, nil
		}
		return EndpointConfig{}, fmt.Errorf("%w: %s", ErrProviderNotConfigured, provider)
	}

	proto := model.ProtocolOpenAIChat
	switch p {
	case model.ProviderClaude:
		proto = model.ProtocolAnthropic
	case model.ProviderCodex:
		proto = model.ProtocolOpenAIResponses
	case model.ProviderDeepSeek:
		proto = model.ProtocolOpenAIChat
	}

	return EndpointConfig{
		Provider: p,
		Protocol: proto,
		BaseURL:  r.BaseURL(p),
		APIKey:   r.APIKey(p),
	}, nil
}

// ResolveModelProvider maps a Morph Code model id to its execution provider and wire model id.
func ResolveModelProvider(modelID string, prompt string) (model.Provider, string) {
	raw := strings.TrimSpace(modelID)
	id := strings.ToLower(raw)
	if id == "" || id == "auto" || id == "combo/auto" {
		return selectAutoModel(prompt)
	}
	if id == model.ModelOrchestrator {
		return model.ProviderOrchestrator, ""
	}
	switch {
	case strings.HasPrefix(id, "agy/"):
		return model.ProviderAgy, raw[len("agy/"):]
	case strings.HasPrefix(id, "antigravity/"):
		return model.ProviderAgy, raw[len("antigravity/"):]
	case strings.HasPrefix(id, "claude/"):
		return model.ProviderClaude, raw[len("claude/"):]
	case strings.HasPrefix(id, "claude-"):
		return model.ProviderClaude, raw
	case strings.HasPrefix(id, "codex/"):
		return model.ProviderCodex, raw[len("codex/"):]
	case strings.HasPrefix(id, "openai/"):
		return model.ProviderCodex, raw[len("openai/"):]
	case strings.HasPrefix(id, "gpt-"), strings.HasPrefix(id, "o1"), strings.HasPrefix(id, "o3"), strings.HasPrefix(id, "o4"):
		return model.ProviderCodex, raw
	case strings.HasPrefix(id, "deepseek/"):
		return model.ProviderDeepSeek, raw[len("deepseek/"):]
	case strings.HasPrefix(id, "deepseek-"):
		return model.ProviderDeepSeek, raw
	default:
		if prefix, rest, hasSlash := strings.Cut(raw, "/"); hasSlash && prefix != "" && rest != "" {
			return model.Provider(normalizeProviderID(prefix)), strings.TrimSpace(rest)
		}
		return model.ProviderClaude, raw
	}
}

// IsBuiltinModelPrefix reports whether prefix names a built-in provider prefix (claude, codex, openai, agy, deepseek).
func IsBuiltinModelPrefix(prefix string) bool {
	switch strings.ToLower(strings.TrimSpace(prefix)) {
	case "claude", "anthropic", "codex", "openai", "agy", "antigravity", "deepseek":
		return true
	default:
		return false
	}
}

func selectAutoModel(prompt string) (model.Provider, string) {
	lower := strings.ToLower(prompt)
	switch {
	case strings.Contains(lower, "리서치") || strings.Contains(lower, "비교") || strings.Contains(lower, "분석") || strings.Contains(lower, "research"):
		return model.ProviderCodex, "gpt-6.3-astra"
	case strings.Contains(lower, "설계") || strings.Contains(lower, "기획") || strings.Contains(lower, "아키텍처") || strings.Contains(lower, "design"):
		return model.ProviderClaude, "claude-fable-5-2"
	default:
		return model.ProviderClaude, "claude-sonnet-5-5"
	}
}
