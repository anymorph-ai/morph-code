package server

import (
	"encoding/json"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

func (s *Server) handleListCustomProviders(w http.ResponseWriter, r *http.Request) {
	providers := s.providers.List()
	if providers == nil {
		providers = []model.CustomProvider{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"providers":    providers,
		"presets":      model.BuiltinCustomProviderPresetsForLang(i18n.FromContext(r.Context())),
		"providerKeys": s.providers.BuiltinKeyStatus(),
		"cliAvailable": harness.DetectNativeCLIAvailability(),
	})
}

func (s *Server) handleListProviderKeys(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"providerKeys": s.providers.BuiltinKeyStatus(),
		"cliAvailable": harness.DetectNativeCLIAvailability(),
		"baseUrls": map[string]string{
			string(model.ProviderClaude):   s.providers.BaseURL(model.ProviderClaude),
			string(model.ProviderCodex):    s.providers.BaseURL(model.ProviderCodex),
			string(model.ProviderDeepSeek): s.providers.BaseURL(model.ProviderDeepSeek),
		},
	})
}

func (s *Server) handleSetProviderKey(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Provider string  `json:"provider"`
		APIKey   *string `json:"apiKey"`
		BaseURL  *string `json:"baseUrl"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	p := model.Provider(strings.ToLower(strings.TrimSpace(req.Provider)))
	if req.APIKey != nil {
		if err := s.providers.SetAPIKey(p, *req.APIKey); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
	}
	if req.BaseURL != nil {
		if err := s.providers.SetBaseURL(p, *req.BaseURL); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":           true,
		"providerKeys": s.providers.BuiltinKeyStatus(),
		"cliAvailable": harness.DetectNativeCLIAvailability(),
	})
}

func (s *Server) handleUpsertCustomProvider(w http.ResponseWriter, r *http.Request) {
	var req struct {
		ID             string                       `json:"id"`
		Name           string                       `json:"name"`
		Protocol       model.CustomProviderProtocol `json:"protocol"`
		BaseURL        string                       `json:"baseUrl"`
		APIKey         string                       `json:"apiKey"`
		Headers        map[string]string            `json:"headers"`
		Models         []model.CustomModelSpec      `json:"models"`
		Enabled        *bool                        `json:"enabled"`
		DiscoverModels bool                         `json:"discoverModels"`
	}
	if err := json.NewDecoder(r.Body).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	enabled := true
	if req.Enabled != nil {
		enabled = *req.Enabled
	}
	saved, err := s.providers.Upsert(model.CustomProvider{
		ID:       req.ID,
		Name:     req.Name,
		Protocol: req.Protocol,
		BaseURL:  req.BaseURL,
		APIKey:   req.APIKey,
		Headers:  req.Headers,
		Models:   req.Models,
		Enabled:  enabled,
	}, true)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}

	var discoverErr string
	if req.DiscoverModels && len(saved.Models) == 0 {
		discovered, dErr := router.DiscoverCustomProviderModels(r.Context(), saved)
		if dErr != nil {
			discoverErr = dErr.Error()
		} else if len(discovered) > 0 {
			saved.Models = discovered
			if updated, uErr := s.providers.Upsert(*saved, true); uErr == nil {
				saved = updated
			}
		}
	}

	pub := *saved
	pub.APIKey = ""
	resp := map[string]any{"provider": pub}
	if discoverErr != "" {
		resp["discoverWarning"] = discoverErr
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleDeleteCustomProvider(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	if id == "" || !s.providers.Delete(id) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "provider_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": id})
}

func (s *Server) handleDiscoverCustomProviderModels(w http.ResponseWriter, r *http.Request) {
	id := strings.TrimSpace(r.PathValue("id"))
	cp, ok := s.providers.Get(id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "provider_not_found"})
		return
	}
	var req struct {
		Save bool `json:"save"`
	}
	_ = json.NewDecoder(r.Body).Decode(&req)

	discovered, err := router.DiscoverCustomProviderModels(r.Context(), cp)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	if req.Save {
		cp.Models = discovered
		if updated, uErr := s.providers.Upsert(*cp, true); uErr == nil {
			cp = updated
		}
	}
	pub := *cp
	pub.APIKey = ""
	writeJSON(w, http.StatusOK, map[string]any{
		"provider": pub,
		"models":   discovered,
	})
}
