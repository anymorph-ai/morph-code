package model

import "github.com/anymorph-ai/morph-code/morphcode/internal/i18n"

// CustomProviderProtocol specifies the wire API spoken by a user-registered provider.
type CustomProviderProtocol string

const (
	ProtocolOpenAIChat      CustomProviderProtocol = "openai_chat"
	ProtocolOpenAIResponses CustomProviderProtocol = "openai_responses"
	ProtocolAnthropic       CustomProviderProtocol = "anthropic"
)

// CustomModelSpec describes one selectable model exposed by a CustomProvider.
type CustomModelSpec struct {
	ID            string `json:"id"`                      // Wire model id (e.g. "anthropic/claude-sonnet-4", "grok-4", "qwen2.5-coder:32b")
	Name          string `json:"name,omitempty"`          // Optional human-friendly display name
	ContextWindow int64  `json:"contextWindow,omitempty"` // Optional context window override (default 128000)
	Reasoning     bool   `json:"reasoning,omitempty"`     // Whether the model accepts reasoning_effort
}

// CustomProvider defines any user-configured OpenAI- or Anthropic-compatible LLM endpoint
// (OpenRouter, TrustedRouter, Groq, xAI, Together, Ollama, vLLM, Z.AI, Kimi, Mistral, self-hosted gateways).
type CustomProvider struct {
	ID        string                 `json:"id"`
	Name      string                 `json:"name"`
	Protocol  CustomProviderProtocol `json:"protocol"`
	BaseURL   string                 `json:"baseUrl"`
	APIKey    string                 `json:"-"` // Stored only in 0600 providers.json; never returned in API JSON.
	HasAPIKey bool                   `json:"hasApiKey"`
	Headers   map[string]string      `json:"headers,omitempty"`
	Models    []CustomModelSpec      `json:"models,omitempty"`
	Enabled   bool                   `json:"enabled"`
	CreatedAt string                 `json:"createdAt,omitempty"`
	UpdatedAt string                 `json:"updatedAt,omitempty"`
}

// ProviderPreset gives the UI one-click defaults for popular providers while allowing arbitrary custom URLs.
type ProviderPreset struct {
	ID            string                 `json:"id"`
	Name          string                 `json:"name"`
	Protocol      CustomProviderProtocol `json:"protocol"`
	BaseURL       string                 `json:"baseUrl"`
	RequiresKey   bool                   `json:"requiresKey"`
	Headers       map[string]string      `json:"headers,omitempty"` // Extra headers saved with the provider when its preset base URL is kept
	DefaultModels []CustomModelSpec      `json:"defaultModels,omitempty"`
}

// BuiltinCustomProviderPresets returns curated presets for quick setup in Morph Settings / CLI.
func BuiltinCustomProviderPresets() []ProviderPreset {
	return BuiltinCustomProviderPresetsForLang(i18n.DefaultLang)
}

// BuiltinCustomProviderPresetsForLang returns curated presets with labels localized for lang.
func BuiltinCustomProviderPresetsForLang(lang i18n.Lang) []ProviderPreset {
	return []ProviderPreset{
		{
			ID: "openrouter", Name: "OpenRouter", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://openrouter.ai/api/v1", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "anthropic/claude-sonnet-4", Name: "OpenRouter · Claude Sonnet 4", ContextWindow: 200_000},
				{ID: "google/gemini-2.5-pro", Name: "OpenRouter · Gemini 2.5 Pro", ContextWindow: 1_000_000},
				{ID: "deepseek/deepseek-chat-v3-0324", Name: "OpenRouter · DeepSeek V3", ContextWindow: 128_000},
			},
		},
		{
			ID: "trustedrouter", Name: "TrustedRouter", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.trustedrouter.com/v1", RequiresKey: true,
			Headers: map[string]string{"X-Title": "Morph Code"},
			DefaultModels: []CustomModelSpec{
				{ID: "anthropic/claude-sonnet-5.6", Name: "TrustedRouter · Claude Sonnet 5.6", ContextWindow: 1_000_000},
				{ID: "openai/gpt-6.2-sol", Name: "TrustedRouter · GPT-6.2 Sol", ContextWindow: 1_050_000},
				{ID: "google/gemini-3.8-flash", Name: "TrustedRouter · Gemini 3.8 Flash", ContextWindow: 1_048_576},
				{ID: "deepseek/deepseek-v4.1-flash", Name: "TrustedRouter · DeepSeek V4.1 Flash", ContextWindow: 1_048_576},
				{ID: "moonshotai/kimi-k3.1-pro", Name: "TrustedRouter · Kimi K3.1 Pro", ContextWindow: 1_048_576},
				{ID: "z-ai/glm-5.3", Name: "TrustedRouter · GLM 5.3", ContextWindow: 1_048_576},
			},
		},
		{
			ID: "xai", Name: "xAI (Grok)", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.x.ai/v1", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "grok-4", Name: "Grok 4", ContextWindow: 256_000, Reasoning: true},
				{ID: "grok-code-fast-1", Name: "Grok Code Fast", ContextWindow: 256_000},
			},
		},
		{
			ID: "groq", Name: "Groq", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.groq.com/openai/v1", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "moonshotai/kimi-k2-instruct", Name: "Groq · Kimi K2", ContextWindow: 131_072},
				{ID: "llama-3.3-70b-versatile", Name: "Groq · Llama 3.3 70B", ContextWindow: 128_000},
			},
		},
		{
			ID: "together", Name: "Together AI", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.together.xyz/v1", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "Qwen/Qwen3-Coder-480B-A35B-Instruct-FP8", Name: "Together · Qwen3 Coder", ContextWindow: 262_144},
			},
		},
		{
			ID: "zai", Name: "Z.AI (GLM)", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.z.ai/api/paas/v4", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "glm-4.6", Name: "GLM 4.6", ContextWindow: 200_000, Reasoning: true},
			},
		},
		{
			ID: "kimi", Name: "Moonshot (Kimi)", Protocol: ProtocolOpenAIChat,
			BaseURL: "https://api.moonshot.ai/v1", RequiresKey: true,
			DefaultModels: []CustomModelSpec{
				{ID: "kimi-k2-0905-preview", Name: "Kimi K2", ContextWindow: 256_000},
			},
		},
		{
			ID: "ollama", Name: i18n.Pick(lang, "Ollama (로컬)", "Ollama (Local)"), Protocol: ProtocolOpenAIChat,
			BaseURL: "http://127.0.0.1:11434/v1", RequiresKey: false,
			DefaultModels: []CustomModelSpec{
				{ID: "qwen2.5-coder:32b", Name: "Ollama · Qwen 2.5 Coder 32B", ContextWindow: 65_536},
			},
		},
	}
}
