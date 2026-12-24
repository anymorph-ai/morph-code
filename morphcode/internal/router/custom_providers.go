package router

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var reservedProviderIDs = map[string]bool{
	"claude":       true,
	"anthropic":    true,
	"codex":        true,
	"openai":       true,
	"deepseek":     true,
	"auto":         true,
	"combo":        true,
	"orchestrator": true,
}

type storedCustomProvider struct {
	ID        string                       `json:"id"`
	Name      string                       `json:"name"`
	Protocol  model.CustomProviderProtocol `json:"protocol"`
	BaseURL   string                       `json:"baseUrl"`
	APIKey    string                       `json:"apiKey,omitempty"`
	Headers   map[string]string            `json:"headers,omitempty"`
	Models    []model.CustomModelSpec      `json:"models,omitempty"`
	Enabled   bool                         `json:"enabled"`
	CreatedAt string                       `json:"createdAt,omitempty"`
	UpdatedAt string                       `json:"updatedAt,omitempty"`
}

type providersVaultFile struct {
	APIKeys   map[string]string      `json:"apiKeys,omitempty"`
	BaseURLs  map[string]string      `json:"baseUrls,omitempty"`
	Providers []storedCustomProvider `json:"providers"`
}

// ProviderStore manages optional user API keys for built-in providers (Anthropic, OpenAI, DeepSeek)
// and dynamic user-registered custom LLM providers, persisted in 0600 providers.json.
type ProviderStore struct {
	mu        sync.RWMutex
	filePath  string
	apiKeys   map[model.Provider]string
	baseURLs  map[model.Provider]string
	providers map[string]*model.CustomProvider
}

// CustomProviderRegistry is an alias for ProviderStore kept for API clarity.
type CustomProviderRegistry = ProviderStore

func NewProviderStore() *ProviderStore {
	return &ProviderStore{
		apiKeys:   make(map[model.Provider]string),
		baseURLs:  make(map[model.Provider]string),
		providers: make(map[string]*model.CustomProvider),
	}
}

func NewCustomProviderRegistry() *CustomProviderRegistry {
	return NewProviderStore()
}

func (r *CustomProviderRegistry) AttachStore(filePath string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.filePath = filePath
	raw, err := os.ReadFile(filePath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil
		}
		return err
	}
	var doc providersVaultFile
	if err := json.Unmarshal(raw, &doc); err != nil {
		return err
	}
	for k, v := range doc.APIKeys {
		p := normalizeBuiltinProvider(k)
		if p != "" && strings.TrimSpace(v) != "" {
			r.apiKeys[p] = strings.TrimSpace(v)
		}
	}
	for k, v := range doc.BaseURLs {
		p := normalizeBuiltinProvider(k)
		if p != "" && strings.TrimSpace(v) != "" {
			r.baseURLs[p] = strings.TrimRight(strings.TrimSpace(v), "/")
		}
	}
	for _, sp := range doc.Providers {
		id := normalizeProviderID(sp.ID)
		if id == "" {
			continue
		}
		cp := &model.CustomProvider{
			ID:        id,
			Name:      sp.Name,
			Protocol:  normalizeProtocol(sp.Protocol),
			BaseURL:   strings.TrimRight(strings.TrimSpace(sp.BaseURL), "/"),
			APIKey:    sp.APIKey,
			HasAPIKey: strings.TrimSpace(sp.APIKey) != "",
			Headers:   cloneStringMap(sp.Headers),
			Models:    append([]model.CustomModelSpec(nil), sp.Models...),
			Enabled:   sp.Enabled,
			CreatedAt: sp.CreatedAt,
			UpdatedAt: sp.UpdatedAt,
		}
		r.providers[id] = cp
	}
	return nil
}

func (r *CustomProviderRegistry) Upsert(in model.CustomProvider, keepExistingKeyIfBlank bool) (*model.CustomProvider, error) {
	id := normalizeProviderID(in.ID)
	if id == "" {
		return nil, errors.New("provider id is required (lowercase letters, digits, hyphens)")
	}
	if reservedProviderIDs[id] {
		return nil, fmt.Errorf("provider id %q is reserved for built-in providers", id)
	}
	baseURL := strings.TrimRight(strings.TrimSpace(in.BaseURL), "/")
	u, err := url.Parse(baseURL)
	if err != nil || (u.Scheme != "http" && u.Scheme != "https") || u.Host == "" {
		return nil, fmt.Errorf("invalid baseUrl %q (must be http:// or https://)", in.BaseURL)
	}
	name := strings.TrimSpace(in.Name)
	if name == "" {
		name = id
	}
	proto := normalizeProtocol(in.Protocol)
	now := time.Now().UTC().Format(time.RFC3339)

	r.mu.Lock()
	defer r.mu.Unlock()

	existing := r.providers[id]
	apiKey := strings.TrimSpace(in.APIKey)
	if apiKey == "" && keepExistingKeyIfBlank && existing != nil {
		apiKey = existing.APIKey
	}
	createdAt := now
	if existing != nil && existing.CreatedAt != "" {
		createdAt = existing.CreatedAt
	}

	cleanModels := make([]model.CustomModelSpec, 0, len(in.Models))
	seen := make(map[string]bool)
	for _, m := range in.Models {
		mid := strings.TrimSpace(m.ID)
		if mid == "" || seen[mid] {
			continue
		}
		seen[mid] = true
		m.ID = mid
		if strings.TrimSpace(m.Name) == "" {
			m.Name = mid
		}
		cleanModels = append(cleanModels, m)
	}

	cp := &model.CustomProvider{
		ID:        id,
		Name:      name,
		Protocol:  proto,
		BaseURL:   baseURL,
		APIKey:    apiKey,
		HasAPIKey: apiKey != "",
		Headers:   cloneStringMap(in.Headers),
		Models:    cleanModels,
		Enabled:   in.Enabled,
		CreatedAt: createdAt,
		UpdatedAt: now,
	}
	r.providers[id] = cp
	if err := r.saveLocked(); err != nil {
		return nil, err
	}
	return cloneCustomProvider(cp), nil
}

func (r *CustomProviderRegistry) Delete(id string) bool {
	key := normalizeProviderID(id)
	r.mu.Lock()
	defer r.mu.Unlock()
	if _, ok := r.providers[key]; !ok {
		return false
	}
	delete(r.providers, key)
	_ = r.saveLocked()
	return true
}

func (r *CustomProviderRegistry) Get(id string) (*model.CustomProvider, bool) {
	if r == nil {
		return nil, false
	}
	key := normalizeProviderID(id)
	r.mu.RLock()
	defer r.mu.RUnlock()
	cp, ok := r.providers[key]
	if !ok || cp == nil {
		return nil, false
	}
	return cloneCustomProvider(cp), true
}

func (r *CustomProviderRegistry) List() []model.CustomProvider {
	if r == nil {
		return nil
	}
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]model.CustomProvider, 0, len(r.providers))
	for _, cp := range r.providers {
		c := *cloneCustomProvider(cp)
		c.APIKey = ""
		out = append(out, c)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].ID < out[j].ID
	})
	return out
}

// MatchModel checks whether a modelID like "<providerID>/<wireModel>" belongs to a registered custom provider.
func (r *CustomProviderRegistry) MatchModel(modelID string) (*model.CustomProvider, string, bool) {
	if r == nil {
		return nil, "", false
	}
	prefix, rest, hasSlash := strings.Cut(strings.TrimSpace(modelID), "/")
	if !hasSlash || prefix == "" || rest == "" {
		return nil, "", false
	}
	cp, ok := r.Get(prefix)
	if !ok || !cp.Enabled {
		return nil, "", false
	}
	return cp, strings.TrimSpace(rest), true
}

func (r *CustomProviderRegistry) saveLocked() error {
	if strings.TrimSpace(r.filePath) == "" {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(r.filePath), 0o700); err != nil {
		return err
	}
	ids := make([]string, 0, len(r.providers))
	for id := range r.providers {
		ids = append(ids, id)
	}
	sort.Strings(ids)
	doc := providersVaultFile{
		Providers: make([]storedCustomProvider, 0, len(ids)),
	}
	if len(r.apiKeys) > 0 {
		doc.APIKeys = make(map[string]string, len(r.apiKeys))
		for k, v := range r.apiKeys {
			if strings.TrimSpace(v) != "" {
				doc.APIKeys[string(k)] = v
			}
		}
	}
	if len(r.baseURLs) > 0 {
		doc.BaseURLs = make(map[string]string, len(r.baseURLs))
		for k, v := range r.baseURLs {
			if strings.TrimSpace(v) != "" {
				doc.BaseURLs[string(k)] = v
			}
		}
	}
	for _, id := range ids {
		cp := r.providers[id]
		doc.Providers = append(doc.Providers, storedCustomProvider{
			ID:        cp.ID,
			Name:      cp.Name,
			Protocol:  cp.Protocol,
			BaseURL:   cp.BaseURL,
			APIKey:    cp.APIKey,
			Headers:   cp.Headers,
			Models:    cp.Models,
			Enabled:   cp.Enabled,
			CreatedAt: cp.CreatedAt,
			UpdatedAt: cp.UpdatedAt,
		})
	}
	raw, err := json.MarshalIndent(doc, "", "  ")
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(r.filePath), ".providers-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	_ = tmp.Chmod(0o600)
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return os.Rename(tmpName, r.filePath)
}

// DiscoverCustomProviderModels queries `<BaseURL>/models` (OpenAI-compatible & Ollama formats)
// so users can populate models with one click after entering a BaseURL and API key.
// The context window comes from `context_length` (OpenRouter style) or, for self-hosted
// OpenAI-compatible servers such as vLLM and SGLang, from `max_model_len`.
func DiscoverCustomProviderModels(ctx context.Context, cp *model.CustomProvider) ([]model.CustomModelSpec, error) {
	if cp == nil || cp.BaseURL == "" {
		return nil, errors.New("provider baseUrl is empty")
	}
	endpoint := strings.TrimRight(cp.BaseURL, "/") + "/models"
	reqCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	if cp.APIKey != "" {
		if cp.Protocol == model.ProtocolAnthropic {
			req.Header.Set("x-api-key", cp.APIKey)
			req.Header.Set("anthropic-version", "2023-06-01")
		} else {
			req.Header.Set("Authorization", "Bearer "+cp.APIKey)
		}
	}
	for k, v := range cp.Headers {
		req.Header.Set(k, v)
	}
	resp, err := (&http.Client{Timeout: 12 * time.Second}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, 2*1024*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("GET %s HTTP %d: %s", endpoint, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var doc struct {
		Data []struct {
			ID            string `json:"id"`
			Name          string `json:"name"`
			ContextLength int64  `json:"context_length"`
			MaxModelLen   int64  `json:"max_model_len"`
		} `json:"data"`
		Models []struct {
			ID   string `json:"id"`
			Name string `json:"name"`
		} `json:"models"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return nil, fmt.Errorf("decode models list: %w", err)
	}

	var out []model.CustomModelSpec
	seen := make(map[string]bool)
	for _, d := range doc.Data {
		id := strings.TrimSpace(d.ID)
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		name := strings.TrimSpace(d.Name)
		if name == "" {
			name = id
		}
		window := d.ContextLength
		if window <= 0 {
			window = d.MaxModelLen
		}
		out = append(out, model.CustomModelSpec{
			ID:            id,
			Name:          name,
			ContextWindow: window,
		})
	}
	for _, m := range doc.Models {
		id := strings.TrimSpace(m.ID)
		if id == "" {
			id = strings.TrimSpace(m.Name)
		}
		if id == "" || seen[id] {
			continue
		}
		seen[id] = true
		name := strings.TrimSpace(m.Name)
		if name == "" {
			name = id
		}
		out = append(out, model.CustomModelSpec{ID: id, Name: name})
	}
	if len(out) > 200 {
		out = out[:200]
	}
	return out, nil
}

func normalizeProviderID(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return strings.Trim(b.String(), "-_")
}

func normalizeProtocol(p model.CustomProviderProtocol) model.CustomProviderProtocol {
	switch model.CustomProviderProtocol(strings.ToLower(strings.TrimSpace(string(p)))) {
	case model.ProtocolAnthropic:
		return model.ProtocolAnthropic
	case model.ProtocolOpenAIResponses:
		return model.ProtocolOpenAIResponses
	default:
		return model.ProtocolOpenAIChat
	}
}

func cloneStringMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}

func cloneCustomProvider(in *model.CustomProvider) *model.CustomProvider {
	if in == nil {
		return nil
	}
	cp := *in
	cp.Headers = cloneStringMap(in.Headers)
	cp.Models = append([]model.CustomModelSpec(nil), in.Models...)
	return &cp
}
