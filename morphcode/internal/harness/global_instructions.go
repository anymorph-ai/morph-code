package harness

import (
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"unicode/utf8"
)

// MaxGlobalInstructionsBytes caps global AGENTS.md/GEMINI.md instructions injected into agent turns.
const MaxGlobalInstructionsBytes = 24 * 1024

// GlobalInstructions holds the resolved global instruction text and its primary source path.
type GlobalInstructions struct {
	Content    string
	SourcePath string
}

// ResolveGlobalInstructions returns a member's global instructions with clear priority:
//  1. `<dataRoot>/members/<member>/AGENTS.md` if that file exists (even if empty, honoring an explicit clear).
//  2. Only when `localOnly` is true (single-user Mac bridge) and `<memberRoot>/AGENTS.md` does not exist:
//     ambient CLI global instruction files under `ambientHome` (default `os.UserHomeDir()`):
//     `~/.agents/AGENTS.md`, `~/.agents/AGENTS.override.md`, `~/.codex/AGENTS.md`,
//     `~/.codex/AGENTS.override.md`, `~/.claude/CLAUDE.md`, `~/.gemini/GEMINI.md`,
//     deduplicated by resolved symlink path and trimmed content hash.
//
// Multi-tenant cloud daemons (`localOnly == false`) never read ambient host home files.
func ResolveGlobalInstructions(dataRoot, memberID string, localOnly bool, ambientHome string) GlobalInstructions {
	member := sanitizeIdentifier(memberID)
	if strings.TrimSpace(dataRoot) != "" && member != "" {
		memberPath := filepath.Join(dataRoot, "members", member, "AGENTS.md")
		info, err := os.Stat(memberPath)
		if err == nil && !info.IsDir() {
			raw, rErr := os.ReadFile(memberPath)
			if rErr != nil {
				return GlobalInstructions{SourcePath: memberPath}
			}
			return GlobalInstructions{
				Content:    truncateUTF8Bytes(string(raw), MaxGlobalInstructionsBytes),
				SourcePath: memberPath,
			}
		}
		if err != nil && !errors.Is(err, os.ErrNotExist) {
			return GlobalInstructions{}
		}
	}

	if !localOnly {
		return GlobalInstructions{}
	}

	home := strings.TrimSpace(ambientHome)
	if home == "" {
		var err error
		home, err = os.UserHomeDir()
		if err != nil || strings.TrimSpace(home) == "" {
			return GlobalInstructions{}
		}
	}

	candidates := []string{
		filepath.Join(home, ".agents", "AGENTS.md"),
		filepath.Join(home, ".agents", "AGENTS.override.md"),
		filepath.Join(home, ".codex", "AGENTS.md"),
		filepath.Join(home, ".codex", "AGENTS.override.md"),
		filepath.Join(home, ".claude", "CLAUDE.md"),
		filepath.Join(home, ".gemini", "GEMINI.md"),
	}

	seenPaths := make(map[string]bool, len(candidates))
	seenHashes := make(map[string]bool, len(candidates))
	var chunks []string
	primaryPath := ""

	for _, p := range candidates {
		info, err := os.Stat(p)
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		resolved := p
		if eval, err := filepath.EvalSymlinks(p); err == nil && eval != "" {
			resolved = eval
		}
		if seenPaths[resolved] {
			continue
		}
		seenPaths[resolved] = true

		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		text := string(raw)
		trimmed := strings.TrimSpace(text)
		if trimmed == "" {
			continue
		}
		h := GlobalInstructionsHash(trimmed)
		if seenHashes[h] {
			continue
		}
		seenHashes[h] = true

		if primaryPath == "" {
			primaryPath = p
		}
		chunks = append(chunks, text)
	}

	if len(chunks) == 0 {
		return GlobalInstructions{}
	}
	if len(chunks) == 1 {
		return GlobalInstructions{
			Content:    truncateUTF8Bytes(chunks[0], MaxGlobalInstructionsBytes),
			SourcePath: primaryPath,
		}
	}
	joined := strings.Join(chunks, "\n\n")
	return GlobalInstructions{
		Content:    truncateUTF8Bytes(joined, MaxGlobalInstructionsBytes),
		SourcePath: primaryPath,
	}
}

// FormatGlobalInstructionsPrompt wraps global instructions in an authoritative XML block
// placed ahead of recall-only <morph_memory> snapshots.
func FormatGlobalInstructionsPrompt(content, sourcePath string) string {
	body := strings.TrimSpace(content)
	if body == "" {
		return ""
	}
	body = truncateUTF8Bytes(body, MaxGlobalInstructionsBytes)
	if src := strings.TrimSpace(sourcePath); src != "" {
		return fmt.Sprintf("<global_instructions source=%q>\n%s\n</global_instructions>", src, body)
	}
	return fmt.Sprintf("<global_instructions>\n%s\n</global_instructions>", body)
}

// GlobalInstructionsHash returns a stable SHA-256 hex digest of trimmed instruction content.
func GlobalInstructionsHash(content string) string {
	trimmed := strings.TrimSpace(content)
	if trimmed == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(trimmed))
	return hex.EncodeToString(sum[:])
}

func hasNonEmptyFile(path string) bool {
	if strings.TrimSpace(path) == "" {
		return false
	}
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() == 0 {
		return false
	}
	raw, err := os.ReadFile(path)
	if err != nil {
		return false
	}
	return strings.TrimSpace(string(raw)) != ""
}

func claudeAppendSystemPrompt(req TurnRequest, configDir string) string {
	if req.IsStaff || req.IsInternalMemory {
		return ""
	}
	var parts []string
	if !hasNonEmptyFile(filepath.Join(configDir, "CLAUDE.md")) {
		if gi := FormatGlobalInstructionsPrompt(req.GlobalInstructions, req.GlobalInstructionsSource); gi != "" {
			parts = append(parts, gi)
		}
	}
	if mem := strings.TrimSpace(req.MemorySummaryPrompt); mem != "" {
		parts = append(parts, mem)
	}
	if workerHint := strings.TrimSpace(workerPromptHint(req)); workerHint != "" {
		parts = append(parts, workerHint)
	}
	if imgHint := strings.TrimSpace(chatImagePromptHint(req)); imgHint != "" {
		parts = append(parts, imgHint)
	}
	return strings.Join(parts, "\n\n")
}

func prependCodexGlobalInstructions(req TurnRequest, codexHome, promptText string) string {
	if req.IsStaff || req.IsInternalMemory {
		return promptText
	}
	if hasNonEmptyFile(filepath.Join(codexHome, "AGENTS.md")) {
		return promptText
	}
	gi := FormatGlobalInstructionsPrompt(req.GlobalInstructions, req.GlobalInstructionsSource)
	if gi == "" {
		return promptText
	}
	if strings.TrimSpace(promptText) == "" {
		return gi
	}
	return gi + "\n\n" + promptText
}

func truncateUTF8Bytes(s string, maxBytes int) string {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}
