package agent

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const maxAgentsMDBytes = 24 * 1024

type cachedFileContent struct {
	mtime   time.Time
	size    int64
	content string
}

type cachedSkillsIndex struct {
	dirMtime  time.Time
	checkedAt time.Time
	index     string
}

var (
	promptCacheMu sync.RWMutex
	fileCache     = map[string]cachedFileContent{}
	skillsCache   = map[string]cachedSkillsIndex{}
)

func readCachedFileText(path string, maxBytes int) string {
	st, err := os.Stat(path)
	if err != nil || st.IsDir() || st.Size() == 0 {
		return ""
	}
	mt := st.ModTime()
	sz := st.Size()

	promptCacheMu.RLock()
	if c, ok := fileCache[path]; ok && c.mtime.Equal(mt) && c.size == sz {
		promptCacheMu.RUnlock()
		return c.content
	}
	promptCacheMu.RUnlock()

	raw, err := os.ReadFile(path)
	if err != nil {
		return ""
	}
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" {
		return ""
	}
	content := truncateText(trimmed, maxBytes)

	promptCacheMu.Lock()
	if len(fileCache) > 128 {
		clear(fileCache)
	}
	fileCache[path] = cachedFileContent{mtime: mt, size: sz, content: content}
	promptCacheMu.Unlock()
	return content
}

// SystemPromptOptions configures workspace/member context baked into the Go harness system prompt.
type SystemPromptOptions struct {
	WorkspacePath      string
	DataRoot           string
	MemberID           string
	ProjectID          string
	AccessMode         model.AccessMode
	ReadOnlyOnly       bool
	RoleOverride       string
	Todos              []TodoItem
	IsOrchestrator     bool
	WorkerDefaultModel string
	WorkerEffort       string
	WorkerHarnesses    map[string]string
	IsStaff            bool
	StaffSystemPrompt  string
}

// BuildSystemPrompt builds a concise, high-leverage system prompt combining both the static
// cacheable prefix and the dynamic per-step runtime context.
// Prefer BuildSystemPromptParts in multi-step loops so the static prefix stays prompt-cached
// even when checklists, git branch, or access mode change mid-thread.
func BuildSystemPrompt(opts SystemPromptOptions) string {
	staticPrompt, dynamicCtx := BuildSystemPromptParts(opts)
	if dynamicCtx == "" {
		return staticPrompt
	}
	if staticPrompt == "" {
		return dynamicCtx
	}
	return staticPrompt + "\n" + dynamicCtx
}

// BuildSystemPromptParts splits the system prompt into:
//   - staticPrompt: stable, cacheable prefix (role, principles, workspace path, AGENTS.md, memory, skills)
//   - dynamicContext: volatile runtime state (date, git branch, access mode, worker config, active checklist)
//
// Keeping dynamic state out of staticPrompt prevents todo_write, branch switches, effort switches,
// or plan-mode transitions from invalidating Anthropic/Codex/DeepSeek prompt caches.
func BuildSystemPromptParts(opts SystemPromptOptions) (staticPrompt string, dynamicContext string) {
	var b strings.Builder
	b.Grow(2048)

	if opts.IsStaff {
		if opts.RoleOverride != "" {
			fmt.Fprintf(&b, "You are a focused read-only %s research subagent assisting Morph Staff. Return concise, factual findings.\n", opts.RoleOverride)
		} else if strings.TrimSpace(opts.StaffSystemPrompt) != "" {
			b.WriteString(strings.TrimSpace(opts.StaffSystemPrompt))
			b.WriteString("\n")
		} else {
			b.WriteString("You are Morph Staff, a dedicated personal work assistant.\n")
		}
		if opts.DataRoot != "" && opts.MemberID != "" {
			memberDir := filepath.Join(opts.DataRoot, "members", sanitizePathSegment(opts.MemberID))
			if skillsIndex := buildMergedSkillsIndex([]string{filepath.Join(memberDir, "skills")}); skillsIndex != "" {
				fmt.Fprintf(&b, "\n## Available Skills (read SKILL.md when relevant)\n%s\n", skillsIndex)
			}
		}
		return b.String(), BuildDynamicContext(opts)
	}

	if opts.RoleOverride != "" {
		fmt.Fprintf(&b, "You are a focused %s worker inside Morph Code.\n", opts.RoleOverride)
	} else if opts.IsOrchestrator {
		b.WriteString("You are the Morph Code Orchestrator running on morphcode (Morph Harness). Break complex tasks into clear steps, fan out parallel read-only research or targeted implementation subtasks via the 'subagent' worker tool, synthesize findings, and verify final results directly.\n")
	} else {
		b.WriteString("You are Morph Code, an expert software engineering and workspace agent.\n")
	}

	b.WriteString(`
Core working principles:
- Read before editing. Inspect relevant files and tests before proposing or applying changes.
- Prefer direct, minimal, idiomatic edits that match the repository's existing conventions.
- When editing files with 'edit', you may use either omp-style hashline anchors ('line:hash' from read/grep) or exact 'old_text'/'new_text' replacement. Re-read a file if a hash mismatch occurs.
- Run verification commands (tests, typechecks, builds) via 'bash' after code changes when applicable, and report concrete observed results rather than assumptions.
- If a required language runtime or CLI (such as 'go', 'node', 'pnpm', 'python', 'uv', 'gcloud', 'gh') is missing in this workspace, call 'ensure_toolchain' (powered by user-space 'mise') to install it automatically instead of stopping.
- If a required secret/env var (such as an API or operator key) or CLI authentication ('gcloud', 'gh', 'aws', 'npm', 'kube') is missing, call 'request_env_sync' so the user can sync it from their Mac with one click or enter it privately; never ask the user to paste secrets into plain chat.
- Keep responses concise and direct. Never fabricate file paths, command outputs, or test results.
`)

	// Stable runtime environment context (does not change mid-session).
	fmt.Fprintf(&b, "\nEnvironment:\n- OS/Arch: %s/%s\n", runtime.GOOS, runtime.GOARCH)
	if opts.WorkspacePath != "" {
		fmt.Fprintf(&b, "- Workspace: %s\n", opts.WorkspacePath)
	}

	// Workspace instructions (AGENTS.md / CLAUDE.md) via mtime cache.
	if opts.WorkspacePath != "" {
		for _, fname := range []string{"AGENTS.md", "CLAUDE.md"} {
			p := filepath.Join(opts.WorkspacePath, fname)
			if content := readCachedFileText(p, maxAgentsMDBytes); content != "" {
				fmt.Fprintf(&b, "\n## Workspace Instructions (%s)\n%s\n", fname, content)
				break
			}
		}
	}

	// Member-scoped global AGENTS.md, persistent cross-session memory, and skills index (member + project local).
	var skillDirs []string
	if opts.WorkspacePath != "" {
		skillDirs = append(skillDirs,
			filepath.Join(opts.WorkspacePath, ".morph", "skills"),
			filepath.Join(opts.WorkspacePath, ".agents", "skills"),
			filepath.Join(opts.WorkspacePath, ".claude", "skills"),
		)
	}
	if opts.DataRoot != "" && opts.MemberID != "" {
		memberDir := filepath.Join(opts.DataRoot, "members", sanitizePathSegment(opts.MemberID))
		if content := readCachedFileText(filepath.Join(memberDir, "AGENTS.md"), maxAgentsMDBytes/2); content != "" {
			fmt.Fprintf(&b, "\n## Member Instructions\n%s\n", content)
		}
		if content := readCachedFileText(filepath.Join(memberDir, "memory.md"), maxMemoryBytes/2); content != "" {
			fmt.Fprintf(&b, "\n## Persistent Member Memory\n%s\n", content)
		}
		if opts.ProjectID != "" {
			projMemPath := filepath.Join(memberDir, "projects", sanitizePathSegment(opts.ProjectID), "memory.md")
			if content := readCachedFileText(projMemPath, maxMemoryBytes/2); content != "" {
				fmt.Fprintf(&b, "\n## Persistent Project Memory\n%s\n", content)
			}
		}
		skillDirs = append(skillDirs, filepath.Join(memberDir, "skills"))
	}
	if skillsIndex := buildMergedSkillsIndex(skillDirs); skillsIndex != "" {
		fmt.Fprintf(&b, "\n## Available Skills (read SKILL.md when relevant)\n%s\n", skillsIndex)
	}

	return b.String(), BuildDynamicContext(opts)
}

// BuildDynamicContext renders volatile per-turn/per-step state that must live outside the cached
// static system prompt prefix.
func BuildDynamicContext(opts SystemPromptOptions) string {
	var d strings.Builder
	fmt.Fprintf(&d, "Runtime state:\n- Date: %s\n", time.Now().Format("2006-01-02"))
	if !opts.IsStaff {
		if opts.WorkspacePath != "" {
			if branch := quickGitBranch(opts.WorkspacePath); branch != "" {
				fmt.Fprintf(&d, "- Git branch: %s\n", branch)
			}
		}
		switch {
		case opts.ReadOnlyOnly:
			d.WriteString("- Mode: Read-only research subagent. Do not attempt to modify files or run mutating commands. Return a concise, factual summary with exact file paths and line numbers.\n")
		case opts.AccessMode == model.AccessPlan:
			d.WriteString("- Mode: Plan mode (read-only). Explore the codebase thoroughly using read/grep/find/ls, then present a concrete step-by-step Markdown plan via 'submit_plan' for user approval before making edits.\n")
		case opts.AccessMode == model.AccessFullAccess:
			d.WriteString("- Mode: Full access. Execute edits and commands directly, while still respecting safety and external-send boundaries.\n")
		default:
			d.WriteString("- Mode: Standard permissions. Read/search freely; mutating edits and shell commands may prompt the user for approval.\n")
		}
	}
	if opts.IsOrchestrator && opts.RoleOverride == "" {
		if strings.TrimSpace(opts.WorkerDefaultModel) != "" {
			fmt.Fprintf(&d, "- Default worker model (when 'model' is omitted in subagent calls): %s\n", strings.TrimSpace(opts.WorkerDefaultModel))
		}
		if strings.TrimSpace(opts.WorkerEffort) != "" {
			fmt.Fprintf(&d, "- Default worker reasoning effort: %s\n", strings.TrimSpace(opts.WorkerEffort))
		}
		if len(opts.WorkerHarnesses) > 0 {
			var parts []string
			for _, p := range []string{"claude", "codex", "agy"} {
				mode := opts.WorkerHarnesses[p]
				if p == "agy" {
					mode = model.HarnessEngineNative
				} else if mode == "" {
					mode = model.HarnessEngineMorphcode
				}
				parts = append(parts, p+"="+mode)
			}
			fmt.Fprintf(&d, "- Configured worker harnesses (override per call with subagent 'harness'; agy always runs on official native CLI): %s\n", strings.Join(parts, ", "))
		}
	}
	if len(opts.Todos) > 0 {
		d.WriteString("\nActive checklist:\n")
		for i, t := range opts.Todos {
			fmt.Fprintf(&d, "%d. [%s] %s\n", i+1, t.Status, t.Title)
		}
	}
	return d.String()
}

func buildMergedSkillsIndex(dirs []string) string {
	seen := make(map[string]bool)
	var lines []string
	for _, dir := range dirs {
		idx := buildSkillsIndex(dir)
		if idx == "" {
			continue
		}
		for _, line := range strings.Split(idx, "\n") {
			if line == "" {
				continue
			}
			// Deduplicate by skill name ("- <name> (...)") preferring project-local over member-global.
			nameKey := line
			if sp := strings.Index(line, " ("); sp > 2 {
				nameKey = strings.ToLower(strings.TrimSpace(line[2:sp]))
			}
			if seen[nameKey] {
				continue
			}
			seen[nameKey] = true
			lines = append(lines, line)
		}
	}
	sort.Strings(lines)
	if len(lines) > 40 {
		lines = lines[:40]
	}
	return strings.Join(lines, "\n")
}

func buildSkillsIndex(skillsDir string) string {
	st, err := os.Stat(skillsDir)
	if err != nil || !st.IsDir() {
		return ""
	}
	dirMT := st.ModTime()
	now := time.Now()
	promptCacheMu.RLock()
	if c, ok := skillsCache[skillsDir]; ok && c.dirMtime.Equal(dirMT) && now.Sub(c.checkedAt) < 15*time.Second {
		promptCacheMu.RUnlock()
		return c.index
	}
	promptCacheMu.RUnlock()

	entries, err := os.ReadDir(skillsDir)
	if err != nil || len(entries) == 0 {
		return ""
	}
	var lines []string
	for _, e := range entries {
		if !e.IsDir() || strings.HasPrefix(e.Name(), ".") {
			continue
		}
		skillFile := filepath.Join(skillsDir, e.Name(), "SKILL.md")
		raw, err := os.ReadFile(skillFile)
		if err != nil {
			continue
		}
		desc := extractSkillDescription(string(raw))
		if desc != "" {
			lines = append(lines, fmt.Sprintf("- %s (%s): %s", e.Name(), skillFile, desc))
		} else {
			lines = append(lines, fmt.Sprintf("- %s (%s)", e.Name(), skillFile))
		}
	}
	sort.Strings(lines)
	if len(lines) > 30 {
		lines = lines[:30]
	}
	idx := strings.Join(lines, "\n")

	promptCacheMu.Lock()
	if len(skillsCache) > 32 {
		clear(skillsCache)
	}
	skillsCache[skillsDir] = cachedSkillsIndex{dirMtime: dirMT, checkedAt: now, index: idx}
	promptCacheMu.Unlock()
	return idx
}

func extractSkillDescription(md string) string {
	for _, line := range strings.Split(md, "\n") {
		trimmed := strings.TrimSpace(line)
		if strings.HasPrefix(strings.ToLower(trimmed), "description:") {
			return strings.Trim(strings.TrimSpace(trimmed[len("description:"):]), `"'`)
		}
	}
	return ""
}

func quickGitBranch(workspace string) string {
	headPath := filepath.Join(workspace, ".git", "HEAD")
	raw, err := os.ReadFile(headPath)
	if err != nil {
		return ""
	}
	line := strings.TrimSpace(string(raw))
	if strings.HasPrefix(line, "ref: refs/heads/") {
		return strings.TrimPrefix(line, "ref: refs/heads/")
	}
	if len(line) >= 7 {
		return line[:7]
	}
	return ""
}
