package memory

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
)

const configFileName = "memory.config.json"

// DefaultConfig returns safe opt-in defaults per ENG-7382 design decisions.
func DefaultConfig() Config {
	return Config{
		Enabled:                    false, // Opt-in until eval & dogfooding confirm promotion
		AllowToolAssistedMemories:  false,
		IncludeImportedSessions:    false,
		ExtractModel:               "gpt-6-luna",
		ExtractReasoningEffort:     "low",
		ConsolidateModel:           "agy/gemini-4-neon-medium",
		IdleMinutes:                20,
		ConsolidateMinOutputs:      3,
		ConsolidateCooldownMinutes: 30,
		ConsolidateMaxAgeHours:     4,
		MinAgyQuotaPct:             20,
		MaxGlobalSummaryTokens:     MaxGlobalSummaryTokens,
		MaxProjectSummaryTokens:    MaxProjectSummaryTokens,
		MaxGlobalMemoryTokens:      MaxGlobalMemoryTokens,
		MaxProjectMemoryTokens:     MaxProjectMemoryTokens,
		DisableCodexNativeMemory:   true,
		DisableClaudeAutoMemory:    false,
		ExcludedRepoKeys:           []string{},
	}
}

// NormalizeConfig clamps invalid or out-of-range fields back to safe defaults.
func NormalizeConfig(cfg Config) Config {
	def := DefaultConfig()
	cfg.ExtractModel = strings.TrimSpace(cfg.ExtractModel)
	if cfg.ExtractModel == "" {
		cfg.ExtractModel = def.ExtractModel
	}
	switch strings.ToLower(strings.TrimSpace(cfg.ExtractReasoningEffort)) {
	case "none", "low":
		cfg.ExtractReasoningEffort = strings.ToLower(strings.TrimSpace(cfg.ExtractReasoningEffort))
	default:
		cfg.ExtractReasoningEffort = def.ExtractReasoningEffort
	}
	cfg.ConsolidateModel = strings.TrimSpace(cfg.ConsolidateModel)
	if cfg.ConsolidateModel == "" {
		cfg.ConsolidateModel = def.ConsolidateModel
	}
	if cfg.IdleMinutes <= 0 || cfg.IdleMinutes > 24*60 {
		cfg.IdleMinutes = def.IdleMinutes
	}
	if cfg.ConsolidateMinOutputs <= 0 || cfg.ConsolidateMinOutputs > 50 {
		cfg.ConsolidateMinOutputs = def.ConsolidateMinOutputs
	}
	if cfg.ConsolidateCooldownMinutes < 0 || cfg.ConsolidateCooldownMinutes > 24*60 {
		cfg.ConsolidateCooldownMinutes = def.ConsolidateCooldownMinutes
	}
	if cfg.ConsolidateMaxAgeHours <= 0 || cfg.ConsolidateMaxAgeHours > 168 {
		cfg.ConsolidateMaxAgeHours = def.ConsolidateMaxAgeHours
	}
	if cfg.MinAgyQuotaPct < 0 || cfg.MinAgyQuotaPct > 95 {
		cfg.MinAgyQuotaPct = def.MinAgyQuotaPct
	}
	if cfg.MaxGlobalSummaryTokens < 200 || cfg.MaxGlobalSummaryTokens > MaxGlobalSummaryTokens {
		cfg.MaxGlobalSummaryTokens = def.MaxGlobalSummaryTokens
	}
	if cfg.MaxProjectSummaryTokens < 300 || cfg.MaxProjectSummaryTokens > MaxProjectSummaryTokens {
		cfg.MaxProjectSummaryTokens = def.MaxProjectSummaryTokens
	}
	if cfg.MaxGlobalMemoryTokens < 500 || cfg.MaxGlobalMemoryTokens > MaxGlobalMemoryTokens {
		cfg.MaxGlobalMemoryTokens = def.MaxGlobalMemoryTokens
	}
	if cfg.MaxProjectMemoryTokens < 500 || cfg.MaxProjectMemoryTokens > MaxProjectMemoryTokens {
		cfg.MaxProjectMemoryTokens = def.MaxProjectMemoryTokens
	}
	if cfg.ExcludedRepoKeys == nil {
		cfg.ExcludedRepoKeys = []string{}
	} else {
		seen := make(map[string]bool, len(cfg.ExcludedRepoKeys))
		cleaned := make([]string, 0, len(cfg.ExcludedRepoKeys))
		for _, k := range cfg.ExcludedRepoKeys {
			k = strings.TrimSpace(k)
			if k == "" || seen[k] {
				continue
			}
			seen[k] = true
			cleaned = append(cleaned, k)
		}
		cfg.ExcludedRepoKeys = cleaned
	}
	return cfg
}

// IsRepoExcluded checks whether repoKey is in the user's exclusion list.
func (c Config) IsRepoExcluded(repoKey string) bool {
	if repoKey == "" {
		return false
	}
	for _, k := range c.ExcludedRepoKeys {
		if k == repoKey {
			return true
		}
	}
	return false
}

// ConfigPath returns the path to memory.config.json under root.
func ConfigPath(memRoot string) string {
	return filepath.Join(memRoot, configFileName)
}

// LoadConfig reads memory.config.json, returning DefaultConfig if the file does not exist.
func LoadConfig(memRoot string) (Config, error) {
	raw, err := os.ReadFile(ConfigPath(memRoot))
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return DefaultConfig(), nil
		}
		return DefaultConfig(), err
	}
	cfg := DefaultConfig()
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return DefaultConfig(), err
	}
	return NormalizeConfig(cfg), nil
}

// SaveConfig atomically persists memory.config.json with mode 0600 inside a 0700 directory.
func SaveConfig(memRoot string, cfg Config) (Config, error) {
	cfg = NormalizeConfig(cfg)
	if err := os.MkdirAll(memRoot, 0o700); err != nil {
		return cfg, err
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return cfg, err
	}
	data = append(data, '\n')
	if err := writeFileAtomic(ConfigPath(memRoot), data, 0o600); err != nil {
		return cfg, err
	}
	return cfg, nil
}
