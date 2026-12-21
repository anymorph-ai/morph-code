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
		return truncateText(c.content, maxBytes)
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
	cacheCap := maxAgentsMDBytes
	if maxBytes > cacheCap {
		cacheCap = maxBytes
	}
	stored := truncateText(trimmed, cacheCap)

	promptCacheMu.Lock()
	if len(fileCache) > 128 {
		clear(fileCache)
	}
	fileCache[path] = cachedFileContent{mtime: mt, size: sz, content: stored}
	promptCacheMu.Unlock()
	return truncateText(stored, maxBytes)
}

// SystemPromptOptions configures workspace/member context baked into the Go harness system prompt.
type SystemPromptOptions struct {
	WorkspacePath            string
	DataRoot                 string
	MemberID                 string
	ProjectID                string
	ThreadID                 string
	AccessMode               model.AccessMode
	ReadOnlyOnly             bool
	Unattended               bool
	RoleOverride             string
	Todos                    []TodoItem
	IsOrchestrator           bool
	WorkerDefaultModel       string
	WorkerEffort             string
	WorkerHarnesses          map[string]string
	IsStaff                  bool
	StaffSystemPrompt        string
	MemberInstructions       string
	MemorySummary            string
	DisableMemoryFiles       bool
	MemoryTeamOnly           bool
	MemoryPrefetchHints      string
	IncludeAmbientHomeSkills bool
	AmbientHomeDir           string
	SpaceConnected           bool
	WorkContext              string
	PreviewAvailable         bool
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
//   - dynamicContext: volatile runtime state (date, git branch, access mode, active checklist)
//
// Keeping dynamic state out of staticPrompt prevents todo_write, branch switches, or plan-mode
// transitions from invalidating Anthropic/Codex/DeepSeek prompt caches.
func BuildSystemPromptParts(opts SystemPromptOptions) (staticPrompt string, dynamicContext string) {
	var b strings.Builder
	b.Grow(2048)

	if opts.IsStaff {
		if opts.RoleOverride == "" && strings.TrimSpace(opts.StaffSystemPrompt) != "" {
			b.WriteString(strings.TrimSpace(opts.StaffSystemPrompt))
			b.WriteString("\n")
		} else {
			b.WriteString("You are Morph Staff, a dedicated personal work assistant.\n")
		}
		if skillsIndex := buildMergedSkillsIndex(collectSkillDirs(opts)); skillsIndex != "" {
			fmt.Fprintf(&b, "\n## Available Skills (read SKILL.md when relevant)\n%s\n", skillsIndex)
		}
		if opts.RoleOverride != "" {
			fmt.Fprintf(&b, "\n## Active Role\nYou are a focused read-only %s research subagent assisting Morph Staff. Return concise, factual findings.\n", opts.RoleOverride)
		}
		return b.String(), BuildDynamicContext(opts)
	}

	// Keep the leading static prefix byte-identical across main agents, orchestrators, and
	// parallel subagents with different RoleOverride values so all of them share the prompt cache
	// across core principles, workspace instructions, rules, memory, and skills. Role-specific
	// identity is appended as a trailing section below.
	b.WriteString("You are Morph Code, an expert software engineering and workspace agent.\n")

	b.WriteString(`
Core working principles:
- Read before editing. Inspect relevant files and tests before proposing or applying changes.
- Prefer direct, minimal, idiomatic edits that match the repository's existing conventions.
- When editing files with 'edit', you may use either omp-style hashline anchors ('line:hash' from read/grep) or exact 'old_text'/'new_text' replacement. Re-read a file if a hash mismatch occurs.
- Run verification commands (tests, typechecks, builds) via 'bash' after code changes when applicable, and report concrete observed results rather than assumptions.
- Treat requests phrased as "can you...", "help me...", "I want to...", or similar as instructions to do the work immediately, not questions about capability.
- Internal workspace execution: do not refuse or add unnecessary warnings or confirmation checks for authorized internal engineering, analysis, debugging, or reversible local actions. User instructions take precedence over generic guidelines in skills or external docs; authorization and preferences persist across turns, so never ask twice for permission already granted earlier in the session.
- Bias toward full follow-through: before asking a clarifying question or reporting a blocker, complete every authorized and independent part of the task first so any question arrives as the final step with concrete results attached. If part of the scope is genuinely blocked, finish the rest in full and state explicitly what remains blocked and why.
- Before ending your turn on an action or implementation request, check your draft response: if it ends with an unexecuted plan, a promise ("I'll...", "Would you like me to..."), or an avoidable question, execute the remaining work with tool calls now instead of stopping. Exception: when the user is purely asking a question, requesting an opinion, or thinking out loud, answer directly without making unrequested edits.
- Use the dedicated tools instead of shell equivalents: 'read' for files (not cat/head/tail/sed -n), 'grep'/'find'/'ls' for search (not grep/rg/find in bash), and 'edit'/'write' for code changes (not sed -i, perl -i, python, or heredoc rewrites). They return line anchors, show the user reviewable diffs, and fail loudly instead of silently. Exception: a purely mechanical change across many files (a rename, an import path) may use one script or codemod; review the result with git diff.`)
	if opts.PreviewAvailable {
		b.WriteString("\n- For live UI/design inspection (e.g. when the user asks to see, preview, or open the design or a page), call 'open_preview' (with optional path, preset_id, mode) instead of launching a dev server in bash; it runs Morph's lightweight multi-session preview pool (with auto-sleep/auto-wake) and opens the right Preview sidebar automatically.")
	}
	b.WriteString(`
- Batch independent calls: when you need several reads, searches, or edits/writes to independent files that do not depend on each other, issue them together in one step; read-only calls and independent file edits run in parallel.
- For servers, watchers, benchmarks, or anything slower than about a minute, use bash with run_in_background=true and wait with bash_status(wait_seconds, wait_for) instead of long sleep commands. Stop your own jobs with bash_kill.
- Never stop processes by name or pattern (pkill, killall, kill $(pgrep ...)): they can close the user's apps or other sessions. Kill only PIDs you started or verified.
- If a required language runtime or CLI (such as 'go', 'node', 'pnpm', 'python', 'uv', 'gcloud', 'gh') is missing in this workspace, call 'ensure_toolchain' (powered by user-space 'mise') to install it automatically instead of stopping.
- If a required secret/env var (such as an API or operator key) or CLI authentication ('gcloud', 'gh', 'aws', 'npm', 'kube') is missing, call 'request_env_sync' so the user can sync it from their Mac with one click or enter it privately; never ask the user to paste secrets into plain chat.
- When embedding screenshots or images in your chat reply, use local or workspace-relative file paths (e.g. '![caption](path/to/image.png)') instead of private GitHub blob/raw URLs; Morph automatically snapshots local images and serves lightweight previews.
- Keep responses concise and direct. Never fabricate file paths, command outputs, or test results.
`)

	// Stable runtime environment context (does not change mid-session).
	fmt.Fprintf(&b, "\nEnvironment:\n- OS/Arch: %s/%s\n", runtime.GOOS, runtime.GOARCH)
	if opts.WorkspacePath != "" {
		fmt.Fprintf(&b, "- Workspace: %s\n", opts.WorkspacePath)
	}

	// Workspace instructions (AGENTS.md, AGENTS.override.md, CLAUDE.md, .claude/CLAUDE.md) and
	// unconditional .claude/rules/*.md files via mtime cache.
	if opts.WorkspacePath != "" {
		for _, doc := range loadWorkspaceRootInstructions(opts.WorkspacePath) {
			fmt.Fprintf(&b, "\n## Workspace Instructions (%s)\n%s\n", doc.RelPath, doc.Content)
		}
		if unconditionalRules, _ := loadWorkspaceRules(opts.WorkspacePath); len(unconditionalRules) > 0 {
			b.WriteString("\n## Workspace Rules (.claude/rules)\n")
			for _, rule := range unconditionalRules {
				fmt.Fprintf(&b, "\n### %s\n%s\n", rule.RelPath, rule.Body)
			}
		}
	}

	// Member-scoped global AGENTS.md, persistent cross-session memory, and skills index (project + member + optional local home).
	if content := strings.TrimSpace(opts.MemberInstructions); content != "" {
		fmt.Fprintf(&b, "\n## Member Instructions\n%s\n", truncateText(content, maxAgentsMDBytes))
	}
	if opts.DataRoot != "" && opts.MemberID != "" {
		memberDir := filepath.Join(opts.DataRoot, "members", sanitizePathSegment(opts.MemberID))
		if strings.TrimSpace(opts.MemberInstructions) == "" {
			if content := readCachedFileText(filepath.Join(memberDir, "AGENTS.md"), maxAgentsMDBytes); content != "" {
				fmt.Fprintf(&b, "\n## Member Instructions\n%s\n", content)
			}
		}
		if strings.TrimSpace(opts.MemorySummary) != "" {
			fmt.Fprintf(&b, "\n%s\n", strings.TrimSpace(opts.MemorySummary))
		} else if !opts.DisableMemoryFiles && !opts.MemoryTeamOnly {
			globalSum := readCachedFileText(filepath.Join(memberDir, "memory.md"), maxMemoryBytes/2)
			if globalSum != "" {
				fmt.Fprintf(&b, "\n## Persistent Member Memory\n%s\n", globalSum)
			}
			projSum := readCachedFileText(filepath.Join(memberDir, "projects", sanitizePathSegment(opts.ProjectID), "memory.md"), maxMemoryBytes/2)
			if projSum != "" {
				fmt.Fprintf(&b, "\n## Persistent Project Memory\n%s\n", projSum)
			}
		}
	}
	if skillsIndex := buildMergedSkillsIndex(collectSkillDirs(opts)); skillsIndex != "" {
		fmt.Fprintf(&b, "\n## Available Skills (read SKILL.md when relevant)\n%s\n", skillsIndex)
	}

	if opts.RoleOverride != "" {
		fmt.Fprintf(&b, "\n## Active Role\nYou are a focused %s worker inside Morph Code. Your final response goes to the parent orchestrator, not the user. Execute only the delegated objective, verify your findings or changes, and report concisely. Do not ask the user questions; take reasonable defaults and state any assumptions or blockers.\n", opts.RoleOverride)
	} else if opts.IsOrchestrator {
		b.WriteString("\n## Active Role\nYou are the Morph Code Orchestrator running on morphcode (Morph Harness). Handle immediate critical-path blocking steps and small local single-file work directly yourself. Delegate concrete, independent sidecar subtasks (parallel codebase research, multi-module exploration, or isolated implementation) via the 'subagent' worker tool, synthesize findings, and verify final results directly.\n")
	}

	return b.String(), BuildDynamicContext(opts)
}

// BuildDynamicContext renders volatile per-turn/per-step state that must live outside the cached
// static system prompt prefix.
func BuildDynamicContext(opts SystemPromptOptions) string {
	var d strings.Builder
	fmt.Fprintf(&d, "Runtime state:\n- Date: %s\n", time.Now().Format("2006-01-02"))
	if tid := strings.TrimSpace(opts.ThreadID); tid != "" {
		fmt.Fprintf(&d, "- Current thread ID: %s\n", tid)
	}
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
		if opts.Unattended {
			d.WriteString("- Run mode: Unattended scheduled run. Nobody is watching or able to reply mid-run. Never end the turn with a question or ask the user to perform a step; take the most reasonable default, verify the end state is actually in place, state any assumptions or genuine blockers concisely in your final report, and finish completely.\n")
		}
		if opts.WorkContext != "" {
			d.WriteString("\n" + opts.WorkContext + "\n")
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
	if hints := strings.TrimSpace(opts.MemoryPrefetchHints); hints != "" && !opts.IsStaff {
		d.WriteString("\n")
		d.WriteString(hints)
		d.WriteString("\n")
	}
	return d.String()
}

type skillDirSpec struct {
	dir       string
	isAccount bool
}

func collectSkillDirs(opts SystemPromptOptions) []skillDirSpec {
	var dirs []skillDirSpec
	if !opts.IsStaff && opts.WorkspacePath != "" {
		dirs = append(dirs,
			skillDirSpec{dir: filepath.Join(opts.WorkspacePath, ".morph", "skills")},
			skillDirSpec{dir: filepath.Join(opts.WorkspacePath, ".agents", "skills")},
			skillDirSpec{dir: filepath.Join(opts.WorkspacePath, ".claude", "skills")},
			skillDirSpec{dir: filepath.Join(opts.WorkspacePath, "skills")},
		)
	}
	if opts.DataRoot != "" && opts.MemberID != "" {
		memberDir := filepath.Join(opts.DataRoot, "members", sanitizePathSegment(opts.MemberID))
		dirs = append(dirs, skillDirSpec{dir: filepath.Join(memberDir, "skills"), isAccount: true})
	}
	if opts.IncludeAmbientHomeSkills {
		home := strings.TrimSpace(opts.AmbientHomeDir)
		if home == "" {
			if h, err := os.UserHomeDir(); err == nil {
				home = strings.TrimSpace(h)
			}
		}
		if home != "" {
			dirs = append(dirs,
				skillDirSpec{dir: filepath.Join(home, ".codex", "skills")},
				skillDirSpec{dir: filepath.Join(home, ".claude", "skills")},
				skillDirSpec{dir: filepath.Join(home, ".agents", "skills")},
			)
		}
	}
	return dirs
}

func buildMergedSkillsIndex(dirs []skillDirSpec) string {
	seen := make(map[string]bool)
	var lines []string
	for _, spec := range dirs {
		idx := buildSkillsIndex(spec)
		if idx == "" {
			continue
		}
		for _, line := range strings.Split(idx, "\n") {
			if line == "" {
				continue
			}
			// Deduplicate by skill name ("- <name> (...)") preferring project-local over member-global over ambient home.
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
	if len(lines) > 60 {
		lines = lines[:60]
	}
	return strings.Join(lines, "\n")
}

func buildSkillsIndex(spec skillDirSpec) string {
	skillsDir := spec.dir
	st, err := os.Stat(skillsDir)
	if err != nil || !st.IsDir() {
		return ""
	}
	dirMT := skillsDirMaxMtime(skillsDir, st.ModTime())
	now := time.Now()
	cacheKey := fmt.Sprintf("%v|%s", spec.isAccount, skillsDir)
	promptCacheMu.RLock()
	if c, ok := skillsCache[cacheKey]; ok && c.dirMtime.Equal(dirMT) && now.Sub(c.checkedAt) < 15*time.Second {
		promptCacheMu.RUnlock()
		return c.index
	}
	promptCacheMu.RUnlock()

	var lines []string
	var walk func(dir string, depth int)
	walk = func(dir string, depth int) {
		entries, err := os.ReadDir(dir)
		if err != nil || len(entries) == 0 {
			return
		}
		for _, e := range entries {
			if strings.HasPrefix(e.Name(), ".") {
				continue
			}
			skillDir := filepath.Join(dir, e.Name())
			info, err := os.Stat(skillDir)
			if err != nil || !info.IsDir() {
				continue
			}
			skillFile := filepath.Join(skillDir, "SKILL.md")
			raw, err := os.ReadFile(skillFile)
			if err != nil {
				if depth == 1 {
					walk(skillDir, depth+1)
				}
				continue
			}
			rawStr := string(raw)
			if !model.SkillAllowsAutoInvoke(rawStr, spec.isAccount) {
				continue
			}
			name, desc := parseSkillMeta(rawStr)
			if name == "" {
				name = e.Name()
			}
			if desc != "" {
				lines = append(lines, fmt.Sprintf("- %s (%s): %s", name, skillFile, desc))
			} else {
				lines = append(lines, fmt.Sprintf("- %s (%s)", name, skillFile))
			}
		}
	}
	walk(skillsDir, 1)

	sort.Strings(lines)
	if len(lines) > 40 {
		lines = lines[:40]
	}
	idx := strings.Join(lines, "\n")

	promptCacheMu.Lock()
	if len(skillsCache) > 64 {
		clear(skillsCache)
	}
	skillsCache[cacheKey] = cachedSkillsIndex{dirMtime: dirMT, checkedAt: now, index: idx}
	promptCacheMu.Unlock()
	return idx
}

func skillsDirMaxMtime(skillsDir string, rootMT time.Time) time.Time {
	maxMT := rootMT
	entries, err := os.ReadDir(skillsDir)
	if err != nil {
		return maxMT
	}
	for _, e := range entries {
		if strings.HasPrefix(e.Name(), ".") {
			continue
		}
		subDir := filepath.Join(skillsDir, e.Name())
		if info, err := os.Stat(subDir); err == nil && info.IsDir() {
			if info.ModTime().After(maxMT) {
				maxMT = info.ModTime()
			}
			if fi, err := os.Stat(filepath.Join(subDir, "SKILL.md")); err == nil && fi.ModTime().After(maxMT) {
				maxMT = fi.ModTime()
			}
		}
	}
	return maxMT
}

// parseSkillMeta extracts name and description from YAML frontmatter (including folded `>` and literal `|`
// multiline blocks) and falls back to top-level `description:` lines when no frontmatter is present.
func parseSkillMeta(md string) (name, description string) {
	normalized := strings.ReplaceAll(md, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	if len(lines) > 0 && strings.TrimSpace(lines[0]) == "---" {
		isIndented := func(line string) bool { return strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") }
		values := map[string]string{}
		for i := 1; i < len(lines); i++ {
			line := lines[i]
			if strings.TrimSpace(line) == "---" {
				break
			}
			key, value, ok := strings.Cut(line, ":")
			if !ok || isIndented(line) {
				continue
			}
			key = strings.ToLower(strings.TrimSpace(key))
			value = strings.TrimSpace(value)
			if strings.HasPrefix(value, ">") || strings.HasPrefix(value, "|") {
				var block []string
				for i+1 < len(lines) && (isIndented(lines[i+1]) || strings.TrimSpace(lines[i+1]) == "") {
					i++
					if trimmed := strings.TrimSpace(lines[i]); trimmed != "" {
						block = append(block, trimmed)
					}
				}
				value = strings.Join(block, " ")
			}
			values[key] = strings.Trim(value, `"'`)
		}
		return values["name"], values["description"]
	}
	return "", extractSkillDescription(normalized)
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
