package memory

import (
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// MigrateLegacyMemoryMD performs a one-time non-destructive import of legacy flat
// `<dataRoot>/members/<member>/memory.md` and `projects/<projectID>/memory.md` files
// into memory.db as pinned `legacy_import` items, preserving each original as `.migrated.bak`.
func MigrateLegacyMemoryMD(st *Store, dataRoot, memberID string, resolveProjectRepoKey func(projectID string) string) (int, error) {
	if st == nil || strings.TrimSpace(dataRoot) == "" || strings.TrimSpace(memberID) == "" {
		return 0, nil
	}
	memberDir := filepath.Join(strings.TrimSpace(dataRoot), "members", CanonicalKey(memberID))
	cfg, _ := st.LoadConfig()
	now := time.Now().UTC()
	imported := 0

	// 1. Global legacy memory.md
	globalPath := filepath.Join(memberDir, "memory.md")
	if n, err := migrateSingleLegacyFile(st, globalPath, ScopeGlobal, "", cfg, now); err != nil {
		return imported, err
	} else {
		imported += n
	}

	// 2. Project legacy memory.md files
	projectsDir := filepath.Join(memberDir, "projects")
	if entries, err := os.ReadDir(projectsDir); err == nil {
		for _, e := range entries {
			if !e.IsDir() {
				continue
			}
			projID := e.Name()
			projFile := filepath.Join(projectsDir, projID, "memory.md")
			repoKey := CanonicalKey(projID)
			if resolveProjectRepoKey != nil {
				if resolved := strings.TrimSpace(resolveProjectRepoKey(projID)); resolved != "" {
					repoKey = resolved
				}
			}
			n, err := migrateSingleLegacyFile(st, projFile, ScopeProject, repoKey, cfg, now)
			if err != nil {
				return imported, err
			}
			imported += n
		}
	}
	return imported, nil
}

func migrateSingleLegacyFile(st *Store, filePath string, scope Scope, repoKey string, cfg Config, now time.Time) (int, error) {
	raw, err := os.ReadFile(filePath)
	if err != nil {
		if os.IsNotExist(err) {
			return 0, nil
		}
		return 0, err
	}
	text := strings.TrimSpace(string(raw))
	if text == "" {
		return 0, nil
	}
	bakPath := filePath + ".migrated.bak"
	if _, err := os.Stat(bakPath); err == nil {
		// Already migrated previously; do not duplicate.
		return 0, nil
	}

	entries := parseLegacyMarkdownEntries(text)
	count := 0
	for i, entry := range entries {
		clean, _ := RedactSecrets(entry)
		clean = strings.TrimSpace(clean)
		if clean == "" {
			continue
		}
		title := deriveShortTitle(clean)
		if title == "" {
			title = fmt.Sprintf("Legacy Note %d", i+1)
		}
		_, err := st.UpsertItem(MemoryItem{
			Scope:           scope,
			RepoKey:         repoKey,
			Kind:            KindFact,
			Title:           title,
			Content:         clean,
			Confidence:      1.0,
			Stability:       StabilityDurable,
			Source:          SourceLegacyImport,
			Pinned:          true,
			Status:          StatusActive,
			ObservedDate:    now.Format("2006-01-02"),
			FirstSeenAt:     now,
			LastConfirmedAt: now,
			ConfirmCount:    1,
			UpdatedAt:       now,
		})
		if err != nil {
			return count, err
		}
		count++
	}

	if count > 0 {
		_ = st.RerenderScope(scope, repoKey, cfg, true, now)
	}
	// Preserve original file as .migrated.bak (atomic rename).
	if err := os.Rename(filePath, bakPath); err != nil {
		return count, fmt.Errorf("backup legacy memory file %s: %w", filePath, err)
	}
	_ = os.Chmod(bakPath, 0o600)
	return count, nil
}

func parseLegacyMarkdownEntries(text string) []string {
	lines := strings.Split(text, "\n")
	var entries []string
	var buf []string
	flush := func() {
		joined := strings.TrimSpace(strings.Join(buf, "\n"))
		if joined != "" {
			entries = append(entries, joined)
		}
		buf = nil
	}
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" {
			flush()
			continue
		}
		if strings.HasPrefix(trimmed, "#") {
			flush()
			continue
		}
		if strings.HasPrefix(trimmed, "- ") || strings.HasPrefix(trimmed, "* ") {
			flush()
			item := strings.TrimSpace(trimmed[2:])
			// Strip optional legacy date stamp prefix like "[2026-12-08] "
			if strings.HasPrefix(item, "[") && len(item) > 12 && item[11] == ']' {
				item = strings.TrimSpace(item[12:])
			}
			if item != "" {
				entries = append(entries, item)
			}
			continue
		}
		buf = append(buf, trimmed)
	}
	flush()
	return entries
}

func deriveShortTitle(content string) string {
	line := oneLineCompact(content)
	runes := []rune(line)
	if len(runes) <= 56 {
		return line
	}
	return strings.TrimSpace(string(runes[:53])) + "..."
}
