package agent

import (
	"crypto/sha256"
	"fmt"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"sort"
	"strings"
)

const (
	maxWorkspaceRulesBytes         = 12 * 1024
	maxNestedInstructionFileBytes  = 8 * 1024
	maxNestedInstructionTotalBytes = 16 * 1024
)

var (
	rootInstructionRelPaths = []string{
		"AGENTS.md",
		"AGENTS.override.md",
		"CLAUDE.md",
		filepath.Join(".claude", "CLAUDE.md"),
	}
	nestedInstructionNames = []string{
		"AGENTS.md",
		"AGENTS.override.md",
		"CLAUDE.md",
	}
)

type workspaceInstructionDoc struct {
	RelPath      string
	ResolvedPath string
	Content      string
	Sum          [32]byte
}

type workspaceRuleDoc struct {
	RelPath      string
	ResolvedPath string
	Body         string
	Paths        []string
	Sum          [32]byte
}

func resolveWithinWorkspace(workspace, target string) (string, bool) {
	if strings.TrimSpace(workspace) == "" || strings.TrimSpace(target) == "" {
		return "", false
	}
	realWS, err := filepath.EvalSymlinks(workspace)
	if err != nil {
		realWS = filepath.Clean(workspace)
	}
	realTarget, err := filepath.EvalSymlinks(target)
	if err != nil {
		return "", false
	}
	rel, err := filepath.Rel(realWS, realTarget)
	if err != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
		return "", false
	}
	return realTarget, true
}

func isPathWithinWorkspace(workspace, target string) bool {
	if strings.TrimSpace(workspace) == "" || strings.TrimSpace(target) == "" {
		return false
	}
	cleanWS := filepath.Clean(workspace)
	cleanTarget := filepath.Clean(target)
	if realWS, err := filepath.EvalSymlinks(cleanWS); err == nil {
		cleanWS = realWS
	}
	if realTarget, err := filepath.EvalSymlinks(cleanTarget); err == nil {
		cleanTarget = realTarget
	} else if parentReal, err := filepath.EvalSymlinks(filepath.Dir(cleanTarget)); err == nil {
		cleanTarget = filepath.Join(parentReal, filepath.Base(cleanTarget))
	}
	rel, err := filepath.Rel(cleanWS, cleanTarget)
	if err != nil {
		return false
	}
	return rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

// loadWorkspaceRootInstructions loads root-level AGENTS.md, AGENTS.override.md, CLAUDE.md, and
// .claude/CLAUDE.md in priority order, deduplicating symlinks and identical content within maxAgentsMDBytes.
func loadWorkspaceRootInstructions(workspace string) []workspaceInstructionDoc {
	if strings.TrimSpace(workspace) == "" {
		return nil
	}
	seenPaths := make(map[string]bool, len(rootInstructionRelPaths))
	seenSums := make(map[[32]byte]bool, len(rootInstructionRelPaths))
	remaining := maxAgentsMDBytes
	var docs []workspaceInstructionDoc

	for _, rel := range rootInstructionRelPaths {
		if remaining <= 0 {
			break
		}
		candidate := filepath.Join(workspace, rel)
		resolved, ok := resolveWithinWorkspace(workspace, candidate)
		if !ok || seenPaths[resolved] {
			continue
		}
		content := readCachedFileText(candidate, remaining)
		if content == "" {
			continue
		}
		sum := sha256.Sum256([]byte(content))
		seenPaths[resolved] = true
		if seenSums[sum] {
			continue
		}
		seenSums[sum] = true
		remaining -= len(content)
		docs = append(docs, workspaceInstructionDoc{
			RelPath:      filepath.ToSlash(rel),
			ResolvedPath: resolved,
			Content:      content,
			Sum:          sum,
		})
	}
	return docs
}

// loadWorkspaceRules scans <workspace>/.claude/rules for markdown rule files and splits them into
// unconditional rules (no paths/globs frontmatter) and path-scoped rules.
func loadWorkspaceRules(workspace string) (unconditional []workspaceRuleDoc, scoped []workspaceRuleDoc) {
	if strings.TrimSpace(workspace) == "" {
		return nil, nil
	}
	rulesRoot := filepath.Join(workspace, ".claude", "rules")
	info, err := os.Stat(rulesRoot)
	if err != nil || !info.IsDir() {
		return nil, nil
	}
	if _, ok := resolveWithinWorkspace(workspace, rulesRoot); !ok {
		return nil, nil
	}

	var mdFiles []string
	_ = filepath.WalkDir(rulesRoot, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if p != rulesRoot && strings.HasPrefix(d.Name(), ".") {
			if d.IsDir() {
				return filepath.SkipDir
			}
			return nil
		}
		if d.IsDir() {
			return nil
		}
		if strings.EqualFold(filepath.Ext(d.Name()), ".md") {
			mdFiles = append(mdFiles, p)
		}
		return nil
	})
	if len(mdFiles) == 0 {
		return nil, nil
	}
	sort.Strings(mdFiles)

	seenPaths := make(map[string]bool, len(mdFiles))
	seenSums := make(map[[32]byte]bool, len(mdFiles))
	remaining := maxWorkspaceRulesBytes

	for _, p := range mdFiles {
		resolved, ok := resolveWithinWorkspace(workspace, p)
		if !ok || seenPaths[resolved] {
			continue
		}
		raw := readCachedFileText(p, maxNestedInstructionFileBytes)
		if raw == "" {
			continue
		}
		paths, body := parseRuleFrontmatter(raw)
		body = strings.TrimSpace(body)
		if body == "" {
			continue
		}
		rel, err := filepath.Rel(workspace, p)
		if err != nil {
			continue
		}
		rel = filepath.ToSlash(rel)
		sum := sha256.Sum256([]byte(body))
		seenPaths[resolved] = true
		if len(paths) > 0 {
			scoped = append(scoped, workspaceRuleDoc{
				RelPath:      rel,
				ResolvedPath: resolved,
				Body:         body,
				Paths:        paths,
				Sum:          sum,
			})
			continue
		}
		if seenSums[sum] || remaining <= 0 {
			continue
		}
		seenSums[sum] = true
		if len(body) > remaining {
			body = truncateText(body, remaining)
		}
		remaining -= len(body)
		unconditional = append(unconditional, workspaceRuleDoc{
			RelPath:      rel,
			ResolvedPath: resolved,
			Body:         body,
			Sum:          sum,
		})
	}
	return unconditional, scoped
}

// parseRuleFrontmatter extracts optional `paths`/`globs` patterns from YAML frontmatter and returns
// the remaining rule body.
func parseRuleFrontmatter(content string) (paths []string, body string) {
	normalized := strings.ReplaceAll(content, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	if len(lines) == 0 || strings.TrimSpace(lines[0]) != "---" {
		return nil, normalized
	}
	endIdx := -1
	for i := 1; i < len(lines); i++ {
		if strings.TrimSpace(lines[i]) == "---" {
			endIdx = i
			break
		}
	}
	if endIdx < 0 {
		return nil, normalized
	}

	fmLines := lines[1:endIdx]
	for i := 0; i < len(fmLines); i++ {
		line := fmLines[i]
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") {
			continue
		}
		key, val, ok := strings.Cut(trimmed, ":")
		if !ok {
			continue
		}
		lk := strings.ToLower(strings.TrimSpace(key))
		if lk != "paths" && lk != "globs" {
			continue
		}
		val = strings.TrimSpace(val)
		if val == "" {
			for i+1 < len(fmLines) {
				next := fmLines[i+1]
				nt := strings.TrimSpace(next)
				if nt == "" {
					i++
					continue
				}
				if !strings.HasPrefix(next, " ") && !strings.HasPrefix(next, "\t") && !strings.HasPrefix(nt, "-") {
					break
				}
				i++
				if strings.HasPrefix(nt, "-") {
					item := strings.Trim(strings.TrimSpace(strings.TrimPrefix(nt, "-")), `"'`)
					if item != "" {
						paths = append(paths, item)
					}
				}
			}
			continue
		}
		if strings.HasPrefix(val, "[") && strings.HasSuffix(val, "]") {
			inner := strings.TrimSpace(val[1 : len(val)-1])
			for _, part := range strings.Split(inner, ",") {
				item := strings.Trim(strings.TrimSpace(part), `"'`)
				if item != "" {
					paths = append(paths, item)
				}
			}
			continue
		}
		for _, part := range strings.Split(val, ",") {
			item := strings.Trim(strings.TrimSpace(part), `"'`)
			if item != "" {
				paths = append(paths, item)
			}
		}
	}

	body = strings.Join(lines[endIdx+1:], "\n")
	return paths, body
}

// collectNestedInstructionsForPath finds undelivered subdirectory AGENTS.md / AGENTS.override.md /
// CLAUDE.md files along the path from workspace root (exclusive) down to absPath, plus any matching
// path-scoped `.claude/rules/*.md` files. Delivered docs are recorded in tracker so each session
// receives each file once unless its content changes on disk.
func collectNestedInstructionsForPath(workspace, absPath string, tracker *FileReadTracker) string {
	if strings.TrimSpace(workspace) == "" || strings.TrimSpace(absPath) == "" {
		return ""
	}
	if !isPathWithinWorkspace(workspace, absPath) {
		return ""
	}

	cleanWS := filepath.Clean(workspace)
	if realWS, err := filepath.EvalSymlinks(cleanWS); err == nil {
		cleanWS = realWS
	}
	cleanTarget := filepath.Clean(absPath)
	targetResolved := cleanTarget
	if realTarget, err := filepath.EvalSymlinks(cleanTarget); err == nil {
		targetResolved = realTarget
	} else if parentReal, err := filepath.EvalSymlinks(filepath.Dir(cleanTarget)); err == nil {
		targetResolved = filepath.Join(parentReal, filepath.Base(cleanTarget))
	}

	relTarget, err := filepath.Rel(cleanWS, targetResolved)
	if err != nil || relTarget == "." || relTarget == ".." || strings.HasPrefix(relTarget, ".."+string(filepath.Separator)) {
		return ""
	}
	relTargetSlash := filepath.ToSlash(relTarget)

	// Walk from immediate child of workspace root down to the directory containing absPath
	// (or absPath itself when reading a directory).
	targetDirRel := filepath.Dir(relTarget)
	if st, err := os.Stat(targetResolved); err == nil && st.IsDir() {
		targetDirRel = relTarget
	}

	var subDirs []string
	if targetDirRel != "." && targetDirRel != "" {
		parts := strings.Split(filepath.ToSlash(targetDirRel), "/")
		cur := cleanWS
		for _, part := range parts {
			if part == "" || part == "." {
				continue
			}
			cur = filepath.Join(cur, part)
			subDirs = append(subDirs, cur)
		}
	}

	seenPaths := map[string]bool{targetResolved: true}
	seenSums := map[[32]byte]bool{}
	// Pre-seed root workspace instruction hashes (at the same maxNestedInstructionFileBytes cap
	// used below) so identical copies in subdirectories — such as `.worktrees/<name>/AGENTS.md`
	// or `CLAUDE.md` — are never re-injected on top of the root system prompt.
	for _, rel := range rootInstructionRelPaths {
		candidate := filepath.Join(cleanWS, rel)
		resolved, ok := resolveWithinWorkspace(cleanWS, candidate)
		if !ok {
			continue
		}
		seenPaths[resolved] = true
		if content := readCachedFileText(candidate, maxNestedInstructionFileBytes); content != "" {
			seenSums[sha256.Sum256([]byte(content))] = true
		}
	}
	remaining := maxNestedInstructionTotalBytes
	var blocks []string

	appendDoc := func(relPath, resolvedPath, content string, sum [32]byte) {
		if remaining <= 0 || content == "" {
			return
		}
		if seenPaths[resolvedPath] || seenSums[sum] {
			return
		}
		seenPaths[resolvedPath] = true
		seenSums[sum] = true
		if tracker != nil && !tracker.ShouldDeliverInstruction(resolvedPath, sum) {
			return
		}
		body := content
		if len(body) > remaining {
			body = truncateText(body, remaining)
		}
		remaining -= len(body)
		blocks = append(blocks, fmt.Sprintf("<workspace_instructions path=%q>\n%s\n</workspace_instructions>", relPath, body))
		if tracker != nil {
			tracker.MarkInstructionDelivered(resolvedPath, sum)
		}
	}

	// 1. Subdirectory AGENTS.md / AGENTS.override.md / CLAUDE.md (outermost to innermost).
	for _, dir := range subDirs {
		if remaining <= 0 {
			break
		}
		for _, fname := range nestedInstructionNames {
			candidate := filepath.Join(dir, fname)
			resolved, ok := resolveWithinWorkspace(cleanWS, candidate)
			if !ok || seenPaths[resolved] {
				continue
			}
			content := readCachedFileText(candidate, maxNestedInstructionFileBytes)
			if content == "" {
				continue
			}
			relInst, err := filepath.Rel(cleanWS, candidate)
			if err != nil {
				continue
			}
			sum := sha256.Sum256([]byte(content))
			appendDoc(filepath.ToSlash(relInst), resolved, content, sum)
		}
	}

	// 2. Path-scoped `.claude/rules/*.md` matching relTargetSlash.
	if remaining > 0 {
		_, scopedRules := loadWorkspaceRules(cleanWS)
		for _, rule := range scopedRules {
			if remaining <= 0 {
				break
			}
			if matchesAnyRuleGlob(rule.Paths, relTargetSlash) {
				appendDoc(rule.RelPath, rule.ResolvedPath, rule.Body, rule.Sum)
			}
		}
	}

	if len(blocks) == 0 {
		return ""
	}
	return "\n" + strings.Join(blocks, "\n")
}

func matchesAnyRuleGlob(patterns []string, relPath string) bool {
	relPath = strings.TrimPrefix(filepath.ToSlash(strings.TrimSpace(relPath)), "./")
	relPath = strings.TrimPrefix(relPath, "/")
	if relPath == "" {
		return false
	}
	for _, raw := range patterns {
		for _, expanded := range expandRuleBraces(strings.TrimSpace(raw)) {
			if matchRuleGlob(expanded, relPath) {
				return true
			}
		}
	}
	return false
}

func expandRuleBraces(pattern string) []string {
	open := strings.IndexByte(pattern, '{')
	if open < 0 {
		return []string{pattern}
	}
	closeIdx := strings.IndexByte(pattern[open:], '}')
	if closeIdx < 0 {
		return []string{pattern}
	}
	closeIdx += open
	prefix := pattern[:open]
	suffix := pattern[closeIdx+1:]
	alts := strings.Split(pattern[open+1:closeIdx], ",")
	var out []string
	for _, alt := range alts {
		for _, rest := range expandRuleBraces(suffix) {
			out = append(out, prefix+strings.TrimSpace(alt)+rest)
		}
	}
	return out
}

// matchRuleGlob matches slash-separated relative paths supporting `*`, `?`, and recursive `**`.
func matchRuleGlob(pattern, relPath string) bool {
	pattern = strings.TrimPrefix(filepath.ToSlash(strings.TrimSpace(pattern)), "./")
	pattern = strings.TrimPrefix(pattern, "/")
	if pattern == "" {
		return false
	}
	// Pattern without any slash matches against either full path or basename (like gitignore/Claude rules).
	if !strings.Contains(pattern, "/") {
		if ok, _ := path.Match(pattern, path.Base(relPath)); ok {
			return true
		}
	}
	patSegs := strings.Split(pattern, "/")
	pathSegs := strings.Split(relPath, "/")
	return matchSegments(patSegs, pathSegs)
}

func matchSegments(pat, segs []string) bool {
	for len(pat) > 0 {
		p := pat[0]
		if p == "**" {
			// Collapse consecutive ** segments.
			for len(pat) > 1 && pat[1] == "**" {
				pat = pat[1:]
			}
			if len(pat) == 1 {
				return true
			}
			for i := 0; i <= len(segs); i++ {
				if matchSegments(pat[1:], segs[i:]) {
					return true
				}
			}
			return false
		}
		if len(segs) == 0 {
			return false
		}
		ok, err := path.Match(p, segs[0])
		if err != nil || !ok {
			return false
		}
		pat = pat[1:]
		segs = segs[1:]
	}
	return len(segs) == 0
}
