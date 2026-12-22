package server

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"maps"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	// maxTreeEntries caps one folder listing.
	maxTreeEntries = 2000
	// maxAgentsMDBytes caps an AGENTS.md a member saves.
	maxAgentsMDBytes = 512 * 1024
	// maxSkillBytes caps a single account SKILL.md a member saves.
	maxSkillBytes = 256 * 1024
	// maxExportBlockChars caps a command output or diff inside an exported transcript.
	maxExportBlockChars = 4000
)

// treeSkipDirs are folders the workspace tree leaves out: version control, dependencies, build output and the
// repository's other worktrees.
var treeSkipDirs = map[string]bool{
	".git": true, "node_modules": true, ".build": true, "DerivedData": true, ".next": true, "target": true,
	".worktrees": true,
}

var (
	mcpNameRe          = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)
	skillSlugRe        = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}$`)
	teamMemberIDRe     = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,63}$`)
	envKeyRe           = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	headerKeyRe        = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$`)
	reservedSkillSlugs = map[string]bool{
		"sync": true,
		"team": true,
	}
	scriptKinds = map[string]bool{
		"setup": true, "dev": true, "run": true, "build": true, "test": true, "lint": true,
		"format": true, "preview": true, "clean": true, "custom": true,
	}
	reservedMCPs = map[string]bool{
		harness.PluginsServerName:   true,
		harness.WorkerMCPServerName: true,
		harness.MemoryMCPServerName: true,
		harness.SwarmMCPServerName:  true,
		harness.FigmaMCPServerName:  true,
		"morph-web":                 true,
		"morph-code":                true,
	}
)

// listMessagesPaginated is the page of a thread's messages a client loads, see store.ListMessagesPaginated.
func (s *Server) listMessagesPaginated(threadID, beforeID string, limit int) ([]model.Message, bool, int, bool) {
	return s.store.ListMessagesPaginated(threadID, beforeID, limit)
}

// memberRoot is the member's folder under the daemon's data folder, named the way harness.SyncCommonHarness names it.
func (s *Server) memberRoot(memberID string) string {
	var b strings.Builder
	for _, r := range strings.ToLower(strings.TrimSpace(memberID)) {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	name := b.String()
	if name == "" {
		name = "member"
	}
	return filepath.Join(s.opts.DataRoot, "members", name)
}

func (s *Server) handleWorkspaceTree(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	rel := filepath.Clean(strings.TrimSpace(r.URL.Query().Get("path")))
	if rel == "." || rel == "/" {
		rel = ""
	}
	if filepath.IsAbs(rel) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path_must_be_relative"})
		return
	}
	// Symlinks are resolved before the check, so a link inside the workspace cannot list a folder outside it.
	realRoot, err := filepath.EvalSymlinks(target.workDir)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "workspace_missing"})
		return
	}
	requested := filepath.Join(realRoot, rel)
	if !pathWithinRoot(requested, realRoot) {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "path_outside_workspace"})
		return
	}
	realDir, err := filepath.EvalSymlinks(requested)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "path_not_found"})
		return
	}
	if !pathWithinRoot(realDir, realRoot) {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "path_outside_workspace"})
		return
	}
	dirInfo, err := os.Stat(realDir)
	if err != nil || !dirInfo.IsDir() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_a_directory"})
		return
	}
	dirEntries, err := os.ReadDir(realDir)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_a_directory"})
		return
	}
	type treeEntryMeta struct {
		entry       model.WorkspaceTreeEntry
		modTimeNano int64
	}
	items := make([]treeEntryMeta, 0, min(len(dirEntries), maxTreeEntries))
	truncated := false
	for _, de := range dirEntries {
		if treeSkipDirs[de.Name()] {
			continue
		}
		if len(items) == maxTreeEntries {
			truncated = true
			break
		}
		info, err := os.Stat(filepath.Join(realDir, de.Name()))
		if err != nil {
			continue
		}
		entry := model.WorkspaceTreeEntry{
			Name:  de.Name(),
			Path:  filepath.ToSlash(filepath.Join(rel, de.Name())),
			IsDir: info.IsDir(),
		}
		if !entry.IsDir {
			entry.SizeBytes = info.Size()
			entry.Ext = strings.TrimPrefix(strings.ToLower(filepath.Ext(de.Name())), ".")
		}
		items = append(items, treeEntryMeta{
			entry:       entry,
			modTimeNano: info.ModTime().UnixNano(),
		})
	}
	sort.Slice(items, func(i, j int) bool {
		if items[i].entry.IsDir != items[j].entry.IsDir {
			return items[i].entry.IsDir
		}
		return strings.ToLower(items[i].entry.Name) < strings.ToLower(items[j].entry.Name)
	})
	h := sha256.New()
	_, _ = h.Write([]byte(realDir))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(strconv.FormatInt(dirInfo.ModTime().UnixNano(), 10)))
	if truncated {
		_, _ = h.Write([]byte(":1"))
	} else {
		_, _ = h.Write([]byte(":0"))
	}
	entries := make([]model.WorkspaceTreeEntry, len(items))
	for i, it := range items {
		entries[i] = it.entry
		_, _ = h.Write([]byte{0})
		_, _ = h.Write([]byte(it.entry.Name))
		if it.entry.IsDir {
			_, _ = h.Write([]byte("|d|"))
		} else {
			_, _ = h.Write([]byte("|f|"))
		}
		_, _ = h.Write([]byte(strconv.FormatInt(it.entry.SizeBytes, 10)))
		_, _ = h.Write([]byte("|"))
		_, _ = h.Write([]byte(strconv.FormatInt(it.modTimeNano, 10)))
	}
	etag := `W/"tree-` + hex.EncodeToString(h.Sum(nil)[:8]) + `"`
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"root":      target.workDir,
		"path":      filepath.ToSlash(rel),
		"entries":   entries,
		"truncated": truncated,
	})
}

// skillRoot is one folder skills are read from.
type skillRoot struct {
	dir    string
	source string
	scope  string // project, account, local
}

func (s *Server) memberSkillsDir(memberID string) string {
	return filepath.Join(s.memberRoot(memberID), "skills")
}

func validateSkillSlug(slug string) error {
	if !skillSlugRe.MatchString(slug) || reservedSkillSlugs[slug] {
		return fmt.Errorf("invalid_skill_slug")
	}
	return nil
}

// skillRoots lists the folders skills come from, most specific first: the project's, the member's own, then the
// host's Codex, Claude and agents skills.
func (s *Server) skillRoots(memberID, workspace string) []skillRoot {
	var roots []skillRoot
	if workspace != "" {
		for _, rel := range []string{".agents/skills", ".claude/skills", "skills"} {
			roots = append(roots, skillRoot{dir: filepath.Join(workspace, rel), source: "project", scope: "project"})
		}
	}
	roots = append(roots, skillRoot{dir: s.memberSkillsDir(memberID), source: "global", scope: "account"})
	if home, err := os.UserHomeDir(); err == nil {
		for _, rel := range []string{".codex/skills", ".claude/skills", ".agents/skills"} {
			roots = append(roots, skillRoot{dir: filepath.Join(home, rel), source: "global", scope: "local"})
		}
	}
	return roots
}

// scanSkills reads the skills in root: each non-hidden folder holding a SKILL.md, one level down, or two for
// grouped non-hidden skill folders. Hidden folders such as .trash and .system are skipped.
func scanSkills(root skillRoot, includeBody bool) []model.SkillItem {
	skills := []model.SkillItem{}
	var walk func(dir string, depth int)
	walk = func(dir string, depth int) {
		entries, err := os.ReadDir(dir)
		if err != nil {
			return
		}
		for _, de := range entries {
			if strings.HasPrefix(de.Name(), ".") {
				continue
			}
			skillDir := filepath.Join(dir, de.Name())
			info, err := os.Stat(skillDir)
			if err != nil || !info.IsDir() {
				continue
			}
			skillPath := filepath.Join(skillDir, "SKILL.md")
			fileInfo, err := os.Stat(skillPath)
			if err != nil || fileInfo.IsDir() {
				if depth == 1 {
					walk(skillDir, depth+1)
				}
				continue
			}
			data, err := os.ReadFile(skillPath)
			if err != nil {
				continue
			}
			raw := string(data)
			name, description, shared, _, body := splitSkillDocument(raw)
			if name == "" {
				name = de.Name()
			}
			slug := de.Name()
			editable := root.scope == "account" && depth == 1 && validateSkillSlug(slug) == nil
			item := model.SkillItem{
				Slug:        slug,
				Name:        name,
				Description: description,
				Source:      root.source,
				Scope:       root.scope,
				Editable:    editable,
				Shared:      editable && shared,
				AutoInvoke:  model.SkillAllowsAutoInvoke(raw, root.scope == "account"),
				Path:        skillPath,
				UpdatedAt:   fileInfo.ModTime().UTC().Format(time.RFC3339),
			}
			if includeBody {
				item.Body = body
				item.Content = raw
			}
			skills = append(skills, item)
		}
	}
	walk(root.dir, 1)
	return skills
}

func unquoteFrontmatterScalar(value string) string {
	value = strings.TrimSpace(value)
	if len(value) >= 2 && value[0] == '"' && value[len(value)-1] == '"' {
		if unquoted, err := strconv.Unquote(value); err == nil {
			return unquoted
		}
	}
	return strings.Trim(value, "\"'")
}

// splitSkillDocument parses a SKILL.md into name, description, shared flag, preserved extra frontmatter lines, and markdown body.
func splitSkillDocument(content string) (name, description string, shared bool, extraFrontmatter []string, body string) {
	normalized := strings.ReplaceAll(content, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	if len(lines) == 0 || strings.TrimSpace(lines[0]) != "---" {
		return "", "", false, nil, strings.TrimSpace(normalized)
	}
	isIndented := func(line string) bool { return strings.HasPrefix(line, " ") || strings.HasPrefix(line, "\t") }
	endIdx := -1
	for i := 1; i < len(lines); i++ {
		if strings.TrimSpace(lines[i]) == "---" {
			endIdx = i
			break
		}
	}
	if endIdx < 0 {
		return "", "", false, nil, strings.TrimSpace(normalized)
	}
	values := map[string]string{}
	for i := 1; i < endIdx; i++ {
		line := lines[i]
		key, value, ok := strings.Cut(line, ":")
		if !ok || isIndented(line) {
			if strings.TrimSpace(line) != "" {
				extraFrontmatter = append(extraFrontmatter, line)
			}
			continue
		}
		keyTrimmed := strings.TrimSpace(key)
		valueTrimmed := strings.TrimSpace(value)
		blockStart := i
		if strings.HasPrefix(valueTrimmed, ">") || strings.HasPrefix(valueTrimmed, "|") {
			separator := " "
			if strings.HasPrefix(valueTrimmed, "|") {
				separator = "\n"
			}
			var block []string
			for i+1 < endIdx && (isIndented(lines[i+1]) || strings.TrimSpace(lines[i+1]) == "") {
				i++
				if trimmed := strings.TrimSpace(lines[i]); trimmed != "" {
					block = append(block, trimmed)
				}
			}
			valueTrimmed = strings.Join(block, separator)
		} else {
			valueTrimmed = unquoteFrontmatterScalar(valueTrimmed)
		}
		lowerKey := strings.ToLower(keyTrimmed)
		if lowerKey == "name" || lowerKey == "description" {
			values[lowerKey] = valueTrimmed
			continue
		}
		if lowerKey == "shared" {
			shared = strings.EqualFold(strings.TrimSpace(valueTrimmed), "true")
			continue
		}
		if lowerKey == "auto-invoke" || lowerKey == "auto_invoke" || lowerKey == "autoinvoke" ||
			lowerKey == "disable-model-invocation" || lowerKey == "disable_model_invocation" || lowerKey == "disablemodelinvocation" {
			continue
		}
		for j := blockStart; j <= i; j++ {
			extraFrontmatter = append(extraFrontmatter, lines[j])
		}
	}
	bodyLines := lines[endIdx+1:]
	body = strings.TrimLeft(strings.Join(bodyLines, "\n"), "\n")
	body = strings.TrimRight(body, "\n")
	return values["name"], values["description"], shared, extraFrontmatter, body
}

// parseSkillFrontmatter reads name and description from a SKILL.md's YAML frontmatter, including a description
// written as a folded (>) or literal (|) block.
func parseSkillFrontmatter(content string) (name, description string) {
	name, description, _, _, _ = splitSkillDocument(content)
	return name, description
}

func formatYAMLScalar(value string) string {
	collapsed := strings.Join(strings.Fields(strings.ReplaceAll(value, "\r\n", "\n")), " ")
	if collapsed == "" {
		return ""
	}
	needsQuote := strings.ContainsAny(collapsed, ":#\"'[]{}|>*&!%@`\\") ||
		strings.HasPrefix(collapsed, "-") ||
		strings.HasPrefix(collapsed, "?")
	if needsQuote {
		return strconv.Quote(collapsed)
	}
	return collapsed
}

func renderSkillDocument(slug, description, body string, shared, autoInvoke bool, extraFrontmatter []string) string {
	var b strings.Builder
	b.WriteString("---\n")
	b.WriteString("name: ")
	b.WriteString(slug)
	b.WriteString("\n")
	if formattedDesc := formatYAMLScalar(description); formattedDesc != "" {
		b.WriteString("description: ")
		b.WriteString(formattedDesc)
		b.WriteString("\n")
	}
	if shared {
		b.WriteString("shared: true\n")
	}
	if autoInvoke {
		b.WriteString("auto-invoke: true\n")
	} else {
		b.WriteString("disable-model-invocation: true\n")
	}
	for _, line := range extraFrontmatter {
		b.WriteString(line)
		b.WriteString("\n")
	}
	b.WriteString("---\n\n")
	normalizedBody := strings.ReplaceAll(body, "\r\n", "\n")
	normalizedBody = strings.TrimRight(normalizedBody, "\n")
	b.WriteString(normalizedBody)
	b.WriteString("\n")
	return b.String()
}

func skillDetailFromFile(slug, source, scope, skillPath string, editable bool) (model.SkillDetail, error) {
	info, err := os.Stat(skillPath)
	if err != nil {
		return model.SkillDetail{}, err
	}
	data, err := os.ReadFile(skillPath)
	if err != nil {
		return model.SkillDetail{}, err
	}
	raw := string(data)
	name, description, shared, _, body := splitSkillDocument(raw)
	if name == "" {
		name = slug
	}
	return model.SkillDetail{
		Slug:        slug,
		Name:        name,
		Description: description,
		Source:      source,
		Scope:       scope,
		Editable:    editable,
		Shared:      scope == "account" && shared,
		AutoInvoke:  model.SkillAllowsAutoInvoke(raw, scope == "account"),
		Path:        skillPath,
		UpdatedAt:   info.ModTime().UTC().Format(time.RFC3339),
		Body:        body,
		Content:     raw,
	}, nil
}

func (s *Server) handleListSkills(w http.ResponseWriter, r *http.Request) {
	workspace := ""
	if projectID := strings.TrimSpace(r.URL.Query().Get("projectId")); projectID != "" {
		proj, ok := s.memberProject(r, projectID)
		if !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return
		}
		workspace = proj.WorkspacePath
	}
	scopeFilter := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("scope")))
	includeBody := r.URL.Query().Get("includeBody") == "1" || strings.EqualFold(r.URL.Query().Get("includeBody"), "true")
	memberID := memberFromReq(r)

	roots := s.skillRoots(memberID, workspace)
	if scopeFilter == "account" {
		roots = []skillRoot{{dir: s.memberSkillsDir(memberID), source: "global", scope: "account"}}
	}

	seen := map[string]bool{}
	skills := []model.SkillItem{}
	for _, root := range roots {
		if scopeFilter != "" && root.scope != scopeFilter {
			continue
		}
		for _, skill := range scanSkills(root, includeBody) {
			if seen[skill.Name] {
				continue
			}
			seen[skill.Name] = true
			skills = append(skills, skill)
		}
	}
	sort.SliceStable(skills, func(i, j int) bool { return skills[i].Name < skills[j].Name })
	writeJSON(w, http.StatusOK, map[string]any{"skills": skills})
}

func (s *Server) handleGetSkill(w http.ResponseWriter, r *http.Request) {
	slug := strings.TrimSpace(r.PathValue("slug"))
	memberID := memberFromReq(r)
	allowReadOnly := r.URL.Query().Get("allowReadOnly") == "1" || strings.EqualFold(r.URL.Query().Get("allowReadOnly"), "true")

	if err := validateSkillSlug(slug); err == nil {
		skillsRoot := s.memberSkillsDir(memberID)
		skillPath := filepath.Join(skillsRoot, slug, "SKILL.md")
		if pathWithinRoot(skillPath, skillsRoot) {
			if detail, err := skillDetailFromFile(slug, "global", "account", skillPath, true); err == nil {
				writeJSON(w, http.StatusOK, map[string]any{"skill": detail})
				return
			}
		}
	} else if !allowReadOnly {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}

	if allowReadOnly {
		workspace := ""
		if projectID := strings.TrimSpace(r.URL.Query().Get("projectId")); projectID != "" {
			if proj, ok := s.memberProject(r, projectID); ok {
				workspace = proj.WorkspacePath
			}
		}
		for _, root := range s.skillRoots(memberID, workspace) {
			for _, item := range scanSkills(root, true) {
				if item.Slug == slug || item.Name == slug {
					detail := model.SkillDetail{
						Slug:        item.Slug,
						Name:        item.Name,
						Description: item.Description,
						Source:      item.Source,
						Scope:       item.Scope,
						Editable:    item.Editable,
						Shared:      item.Shared,
						AutoInvoke:  item.AutoInvoke,
						Path:        item.Path,
						UpdatedAt:   item.UpdatedAt,
						Body:        item.Body,
						Content:     item.Content,
					}
					writeJSON(w, http.StatusOK, map[string]any{"skill": detail})
					return
				}
			}
		}
	}

	writeJSON(w, http.StatusNotFound, map[string]any{"error": "skill_not_found"})
}

func (s *Server) handlePutSkill(w http.ResponseWriter, r *http.Request) {
	slug := strings.TrimSpace(r.PathValue("slug"))
	if err := validateSkillSlug(slug); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}
	var req struct {
		Description string `json:"description"`
		Body        string `json:"body"`
		Content     string `json:"content"`
		Shared      *bool  `json:"shared,omitempty"`
		AutoInvoke  *bool  `json:"autoInvoke,omitempty"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxSkillBytes*2)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}

	memberID := memberFromReq(r)
	skillsRoot := s.memberSkillsDir(memberID)
	skillDir := filepath.Join(skillsRoot, slug)
	skillPath := filepath.Join(skillDir, "SKILL.md")
	if !pathWithinRoot(skillPath, skillsRoot) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}

	var rendered string
	if req.Content != "" {
		if len(req.Content) > maxSkillBytes {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large"})
			return
		}
		if strings.TrimSpace(req.Content) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_skill_body"})
			return
		}
		rendered = strings.ReplaceAll(req.Content, "\r\n", "\n")
		if !strings.HasSuffix(rendered, "\n") {
			rendered += "\n"
		}
		if req.Shared != nil || req.AutoInvoke != nil {
			parsedName, parsedDesc, parsedShared, parsedExtra, parsedBody := splitSkillDocument(rendered)
			if parsedName == "" {
				parsedName = slug
			}
			shared := parsedShared
			if req.Shared != nil {
				shared = *req.Shared
			}
			autoInvoke := model.SkillAllowsAutoInvoke(rendered, true)
			if req.AutoInvoke != nil {
				autoInvoke = *req.AutoInvoke
			}
			rendered = renderSkillDocument(parsedName, parsedDesc, parsedBody, shared, autoInvoke, parsedExtra)
			if len(rendered) > maxSkillBytes {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large"})
				return
			}
		}
	} else {
		if strings.TrimSpace(req.Body) == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_skill_body"})
			return
		}
		var existingShared bool
		var existingAutoInvoke bool
		var extra []string
		if existing, err := os.ReadFile(skillPath); err == nil {
			existingRaw := string(existing)
			_, _, existingShared, extra, _ = splitSkillDocument(existingRaw)
			existingAutoInvoke = model.SkillAllowsAutoInvoke(existingRaw, true)
		}
		shared := existingShared
		if req.Shared != nil {
			shared = *req.Shared
		}
		autoInvoke := existingAutoInvoke
		if req.AutoInvoke != nil {
			autoInvoke = *req.AutoInvoke
		}
		rendered = renderSkillDocument(slug, req.Description, req.Body, shared, autoInvoke, extra)
		if len(rendered) > maxSkillBytes {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large"})
			return
		}
	}

	if err := os.MkdirAll(skillDir, 0o700); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := store.WriteFileAtomic(skillPath, []byte(rendered), 0o600); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	detail, err := skillDetailFromFile(slug, "global", "account", skillPath, true)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"skill": detail})
}

func (s *Server) handlePatchSkill(w http.ResponseWriter, r *http.Request) {
	slug := strings.TrimSpace(r.PathValue("slug"))
	if err := validateSkillSlug(slug); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}
	var req struct {
		Shared     *bool `json:"shared,omitempty"`
		AutoInvoke *bool `json:"autoInvoke,omitempty"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if req.Shared == nil && req.AutoInvoke == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing_patch_fields"})
		return
	}

	memberID := memberFromReq(r)
	skillsRoot := s.memberSkillsDir(memberID)
	skillPath := filepath.Join(skillsRoot, slug, "SKILL.md")
	if !pathWithinRoot(skillPath, skillsRoot) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}
	existing, err := os.ReadFile(skillPath)
	if errors.Is(err, fs.ErrNotExist) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "skill_not_found"})
		return
	} else if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	existingRaw := string(existing)
	parsedName, description, shared, extra, body := splitSkillDocument(existingRaw)
	if parsedName == "" {
		parsedName = slug
	}
	if req.Shared != nil {
		shared = *req.Shared
	}
	autoInvoke := model.SkillAllowsAutoInvoke(existingRaw, true)
	if req.AutoInvoke != nil {
		autoInvoke = *req.AutoInvoke
	}
	rendered := renderSkillDocument(parsedName, description, body, shared, autoInvoke, extra)
	if len(rendered) > maxSkillBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large"})
		return
	}
	if err := store.WriteFileAtomic(skillPath, []byte(rendered), 0o600); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	detail, err := skillDetailFromFile(slug, "global", "account", skillPath, true)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"skill": detail})
}

func (s *Server) handleDeleteSkill(w http.ResponseWriter, r *http.Request) {
	slug := strings.TrimSpace(r.PathValue("slug"))
	if err := validateSkillSlug(slug); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}
	memberID := memberFromReq(r)
	skillsRoot := s.memberSkillsDir(memberID)
	skillDir := filepath.Join(skillsRoot, slug)
	skillPath := filepath.Join(skillDir, "SKILL.md")
	if !pathWithinRoot(skillDir, skillsRoot) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug"})
		return
	}
	if _, err := os.Stat(skillPath); errors.Is(err, fs.ErrNotExist) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "skill_not_found"})
		return
	} else if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := os.RemoveAll(skillDir); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "slug": slug})
}

func (s *Server) handleSyncAccountSkills(w http.ResponseWriter, r *http.Request) {
	var req struct {
		Skills []struct {
			Slug        string `json:"slug"`
			Description string `json:"description"`
			Body        string `json:"body"`
			Content     string `json:"content"`
			Shared      *bool  `json:"shared,omitempty"`
			AutoInvoke  *bool  `json:"autoInvoke,omitempty"`
		} `json:"skills"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxSkillBytes*64)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if req.Skills == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing_skills"})
		return
	}

	type preparedSkill struct {
		slug     string
		rendered string
	}
	prepared := make([]preparedSkill, 0, len(req.Skills))
	wanted := map[string]bool{}
	for _, sk := range req.Skills {
		slug := strings.TrimSpace(sk.Slug)
		if err := validateSkillSlug(slug); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_slug", "slug": slug})
			return
		}
		if wanted[slug] {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "duplicate_skill_slug", "slug": slug})
			return
		}
		wanted[slug] = true
		var rendered string
		if sk.Content != "" {
			if len(sk.Content) > maxSkillBytes {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large", "slug": slug})
				return
			}
			rendered = strings.ReplaceAll(sk.Content, "\r\n", "\n")
			if !strings.HasSuffix(rendered, "\n") {
				rendered += "\n"
			}
		} else {
			if strings.TrimSpace(sk.Body) == "" {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_skill_body", "slug": slug})
				return
			}
			shared := sk.Shared != nil && *sk.Shared
			autoInvoke := sk.AutoInvoke != nil && *sk.AutoInvoke
			rendered = renderSkillDocument(slug, sk.Description, sk.Body, shared, autoInvoke, nil)
			if len(rendered) > maxSkillBytes {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large", "slug": slug})
				return
			}
		}
		prepared = append(prepared, preparedSkill{slug: slug, rendered: rendered})
	}

	memberID := memberFromReq(r)
	skillsRoot := s.memberSkillsDir(memberID)
	if err := os.MkdirAll(skillsRoot, 0o700); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	for _, ps := range prepared {
		skillDir := filepath.Join(skillsRoot, ps.slug)
		skillPath := filepath.Join(skillDir, "SKILL.md")
		if existing, err := os.ReadFile(skillPath); err == nil && string(existing) == ps.rendered {
			continue
		}
		if err := os.MkdirAll(skillDir, 0o700); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		if err := store.WriteFileAtomic(skillPath, []byte(ps.rendered), 0o600); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}

	// Remove stale managed 1-level account skills not present in the authoritative snapshot.
	if entries, err := os.ReadDir(skillsRoot); err == nil {
		for _, de := range entries {
			name := de.Name()
			if strings.HasPrefix(name, ".") || !de.IsDir() || wanted[name] {
				continue
			}
			if validateSkillSlug(name) != nil {
				continue
			}
			skillDir := filepath.Join(skillsRoot, name)
			if _, err := os.Stat(filepath.Join(skillDir, "SKILL.md")); err == nil && pathWithinRoot(skillDir, skillsRoot) {
				_ = os.RemoveAll(skillDir)
			}
		}
	}

	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	skills := scanSkills(skillRoot{dir: skillsRoot, source: "global", scope: "account"}, false)
	sort.SliceStable(skills, func(i, j int) bool { return skills[i].Name < skills[j].Name })
	writeJSON(w, http.StatusOK, map[string]any{"synced": len(prepared), "skills": skills})
}

// customMCPFile holds the member's own MCP servers, with their env values, in custom-mcp.json.
type customMCPFile struct {
	Servers []model.MCPServerConfig `json:"servers"`
}

func (s *Server) customMCPPath(memberID string) string {
	return filepath.Join(s.memberRoot(memberID), "custom-mcp.json")
}

func (s *Server) readCustomMCP(memberID string) ([]model.MCPServerConfig, error) {
	data, err := os.ReadFile(s.customMCPPath(memberID))
	if errors.Is(err, fs.ErrNotExist) {
		return []model.MCPServerConfig{}, nil
	}
	if err != nil {
		return nil, err
	}
	var file customMCPFile
	if err := json.Unmarshal(data, &file); err != nil {
		return nil, fmt.Errorf("read custom-mcp.json: %w", err)
	}
	return file.Servers, nil
}

// readMCPSpecs reads the servers in the member's mcp.json, so a sync rewrites it without dropping the ones the app
// synced there.
func readMCPSpecs(path string) ([]harness.MCPServerSpec, error) {
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	var doc struct {
		MCPServers map[string]harness.MCPServerSpec `json:"mcpServers"`
	}
	if err := json.Unmarshal(data, &doc); err != nil {
		return nil, fmt.Errorf("read mcp.json: %w", err)
	}
	specs := make([]harness.MCPServerSpec, 0, len(doc.MCPServers))
	for name, spec := range doc.MCPServers {
		spec.Name = name
		specs = append(specs, spec)
	}
	sort.Slice(specs, func(i, j int) bool { return specs[i].Name < specs[j].Name })
	return specs, nil
}

// syncMemberHarness writes the member's AGENTS.md, skills folder and MCP servers into the agy, claude and codex
// homes through harness.SyncCommonHarness. The member's custom MCP servers replace the ones named in
// previousCustom, or the current ones for a nil previousCustom, and every other server in mcp.json stays.
func (s *Server) syncMemberHarness(memberID string, previousCustom []model.MCPServerConfig) error {
	root := s.memberRoot(memberID)
	custom, err := s.readCustomMCP(memberID)
	if err != nil {
		return err
	}
	if previousCustom == nil {
		previousCustom = custom
	}
	existing, err := readMCPSpecs(filepath.Join(root, "mcp.json"))
	if err != nil {
		return err
	}
	replaced := map[string]bool{}
	for _, srv := range append(previousCustom, custom...) {
		replaced[srv.Name] = true
	}
	servers := []harness.MCPServerSpec{}
	for _, spec := range existing {
		if !replaced[spec.Name] {
			servers = append(servers, spec)
		}
	}
	for _, srv := range custom {
		if srv.Enabled {
			servers = append(servers, harness.MCPServerSpec{
				Name: srv.Name, Type: srv.Transport, URL: srv.URL, Command: srv.Command, Args: srv.Args, Headers: srv.Headers, Env: srv.Env,
			})
		}
	}
	in := harness.HarnessSyncInput{MemberID: memberID, DataRoot: s.opts.DataRoot, MCPServers: servers}
	if info, err := os.Stat(filepath.Join(root, "AGENTS.md")); err == nil && info.Mode().IsRegular() {
		in.AgentsMDSource = filepath.Join(root, "AGENTS.md")
	}
	if info, err := os.Stat(filepath.Join(root, "skills")); err == nil && info.IsDir() {
		in.SkillsSource = filepath.Join(root, "skills")
	}
	_, err = harness.SyncCommonHarness(in)
	return err
}

// ensureIsolatedMemberSkills lazily reconciles CLI skill symlinks to `auto-skills` on the first turn.
func (s *Server) ensureIsolatedMemberSkills(memberID string) {
	if strings.TrimSpace(memberID) == "" {
		return
	}
	srcDir := s.memberSkillsDir(memberID)
	if info, err := os.Stat(srcDir); err != nil || !info.IsDir() {
		return
	}
	stateRoot := s.memberRoot(memberID)
	autoSkills := filepath.Join(stateRoot, "auto-skills")
	needsSync := false
	if info, err := os.Stat(autoSkills); err != nil || !info.IsDir() {
		needsSync = true
	}
	if !needsSync {
		for _, link := range []string{
			filepath.Join(stateRoot, "agy", "config", "skills"),
			filepath.Join(stateRoot, "claude", "skills"),
			filepath.Join(stateRoot, "codex", "skills"),
			filepath.Join(stateRoot, "pi", "skills"),
		} {
			if target, err := os.Readlink(link); err != nil || filepath.Clean(target) != filepath.Clean(autoSkills) {
				needsSync = true
				break
			}
		}
	}
	if !needsSync {
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		log.Printf("morphcode: ensureIsolatedMemberSkills(%s) failed: %v", memberID, err)
	}
}

// publicMCPServers lists custom servers with their env/header keys and without their secret values.
func publicMCPServers(servers []model.MCPServerConfig) []model.MCPServerConfig {
	out := make([]model.MCPServerConfig, 0, len(servers))
	for _, srv := range servers {
		keys := make([]string, 0, len(srv.Env))
		for k := range srv.Env {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		srv.Env = nil
		srv.EnvKeys = keys
		hKeys := make([]string, 0, len(srv.Headers))
		for k := range srv.Headers {
			hKeys = append(hKeys, k)
		}
		sort.Strings(hKeys)
		srv.Headers = nil
		srv.HeaderKeys = hKeys
		srv.Source = "custom"
		out = append(out, srv)
	}
	return out
}

// resolveGlobalInstructions returns the member's global AGENTS.md/GEMINI.md instructions.
// On single-user local Mac bridges (LocalOnly), missing <memberRoot>/AGENTS.md falls back to ambient
// ~/.agents/AGENTS.md, ~/.codex/AGENTS.md, ~/.claude/CLAUDE.md, or ~/.gemini/GEMINI.md.
func (s *Server) resolveGlobalInstructions(memberID string) harness.GlobalInstructions {
	return harness.ResolveGlobalInstructions(s.opts.DataRoot, memberID, s.opts.LocalOnly, "")
}

func (s *Server) attachGlobalInstructions(req *harness.TurnRequest) {
	if req == nil || req.IsInternalMemory {
		return
	}
	req.IncludeAmbientHomeSkills = s.opts.LocalOnly
	if req.IsStaff {
		return
	}
	gi := s.resolveGlobalInstructions(req.MemberID)
	req.GlobalInstructions = gi.Content
	req.GlobalInstructionsSource = gi.SourcePath
}

// harnessConfig reads the member's global AGENTS.md, custom MCP servers, and harness settings.
func (s *Server) harnessConfig(memberID string, proj *model.Project) (model.HarnessConfig, error) {
	projectID := ""
	if proj != nil {
		projectID = proj.ID
	}
	cfg, err := s.harnessSettings(memberID, projectID)
	if err != nil {
		return cfg, err
	}
	cfg.AgentsMDPath = filepath.Join(s.memberRoot(memberID), "AGENTS.md")
	if data, err := os.ReadFile(cfg.AgentsMDPath); err == nil {
		cfg.AgentsMD = string(data)
	} else if os.IsNotExist(err) {
		if gi := s.resolveGlobalInstructions(memberID); gi.SourcePath != "" {
			cfg.AgentsMD = gi.Content
			cfg.AgentsMDPath = gi.SourcePath
		}
	}
	servers, err := s.readCustomMCP(memberID)
	if err != nil {
		return cfg, err
	}
	cfg.MCPServers = publicMCPServers(servers)
	cfg.NativeCLIAvailable = harness.DetectNativeCLIAvailability()
	return cfg, nil
}

// harnessProject reads the optional projectId of a harness config request. It answers 404 itself for a project that
// is not the member's.
func (s *Server) harnessProject(w http.ResponseWriter, r *http.Request, projectID string) (*model.Project, bool) {
	if strings.TrimSpace(projectID) == "" {
		return nil, true
	}
	proj, ok := s.memberProject(r, strings.TrimSpace(projectID))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return nil, false
	}
	return &proj, true
}

func (s *Server) handleGetHarnessConfig(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.harnessProject(w, r, r.URL.Query().Get("projectId"))
	if !ok {
		return
	}
	cfg, err := s.harnessConfig(memberFromReq(r), proj)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"config": cfg})
}

// mergeMCPServers validates the servers a member saves and fills in env values they left out from the saved ones.
// EnvKeys, when sent, is the full list of keys to keep; an empty or missing value keeps the saved value.
func mergeMCPServers(incoming, saved []model.MCPServerConfig) ([]model.MCPServerConfig, error) {
	savedByName := map[string]model.MCPServerConfig{}
	for _, srv := range saved {
		savedByName[srv.Name] = srv
	}
	seen := map[string]bool{}
	out := make([]model.MCPServerConfig, 0, len(incoming))
	for _, srv := range incoming {
		srv.Name = strings.TrimSpace(srv.Name)
		if !mcpNameRe.MatchString(srv.Name) {
			return nil, fmt.Errorf("invalid MCP server name %q", srv.Name)
		}
		if reservedMCPs[srv.Name] {
			return nil, fmt.Errorf("MCP server name %q is reserved", srv.Name)
		}
		if seen[srv.Name] {
			return nil, fmt.Errorf("duplicate MCP server name %q", srv.Name)
		}
		seen[srv.Name] = true
		if srv.Transport == "" {
			srv.Transport = "stdio"
			if srv.URL != "" {
				srv.Transport = "http"
			}
		}
		switch srv.Transport {
		case "stdio":
			if strings.TrimSpace(srv.Command) == "" {
				return nil, fmt.Errorf("MCP server %q needs a command", srv.Name)
			}
		case "http":
			if !strings.HasPrefix(srv.URL, "https://") && !strings.HasPrefix(srv.URL, "http://") {
				return nil, fmt.Errorf("MCP server %q needs an http(s) URL", srv.Name)
			}
		default:
			return nil, fmt.Errorf("MCP server %q has unsupported transport %q", srv.Name, srv.Transport)
		}
		previous := savedByName[srv.Name].Env
		keys := srv.EnvKeys
		if keys == nil {
			for k := range previous {
				keys = append(keys, k)
			}
		}
		for k := range srv.Env {
			keys = append(keys, k)
		}
		env := map[string]string{}
		for _, k := range keys {
			if !envKeyRe.MatchString(k) {
				return nil, fmt.Errorf("MCP server %q has invalid env key %q", srv.Name, k)
			}
			value := srv.Env[k]
			if value == "" {
				value = previous[k]
			}
			env[k] = value
		}
		srv.Env = env
		if len(env) == 0 {
			srv.Env = nil
		}
		srv.EnvKeys = nil

		prevHeaders := savedByName[srv.Name].Headers
		hKeys := srv.HeaderKeys
		if hKeys == nil {
			for k := range prevHeaders {
				hKeys = append(hKeys, k)
			}
		}
		for k := range srv.Headers {
			hKeys = append(hKeys, k)
		}
		headers := map[string]string{}
		for _, k := range hKeys {
			if !headerKeyRe.MatchString(k) {
				return nil, fmt.Errorf("MCP server %q has invalid header key %q", srv.Name, k)
			}
			value := srv.Headers[k]
			if value == "" {
				value = prevHeaders[k]
			}
			if value != "" {
				headers[k] = value
			}
		}
		srv.Headers = headers
		if len(headers) == 0 {
			srv.Headers = nil
		}
		srv.HeaderKeys = nil
		srv.Source = "custom"
		out = append(out, srv)
	}
	return out, nil
}

func (s *Server) handlePutHarnessConfig(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ProjectID            string                         `json:"projectId"`
		AgentsMD             *string                        `json:"agentsMd"`
		MCPServers           *[]model.MCPServerConfig       `json:"mcpServers"`
		Hooks                *[]model.HarnessHook           `json:"hooks"`
		PermissionRules      *[]model.HarnessPermissionRule `json:"permissionRules"`
		AutoCompactEnabled   *bool                          `json:"autoCompactEnabled"`
		AutoCompactTokens    *int64                         `json:"autoCompactTokens"`
		NetworkSandbox       *string                        `json:"networkSandbox"`
		ProviderHarnesses    *map[string]string             `json:"providerHarnesses"`
		OrchestratorModel    *string                        `json:"orchestratorModel"`
		WorkerDefaultModel   *string                        `json:"workerDefaultModel"`
		WorkerEffort         *string                        `json:"workerEffort"`
		WorkerHarnesses      *map[string]string             `json:"workerHarnesses"`
		DefaultModel         *string                        `json:"defaultModel"`
		DefaultEffortByModel *map[string]string             `json:"defaultEffortByModel"`
		TitleAutoRefresh     *bool                          `json:"titleAutoRefresh"`
		LinearAutoClose      *bool                          `json:"linearAutoClose"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxAgentsMDBytes*3)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	proj, ok := s.harnessProject(w, r, body.ProjectID)
	if !ok {
		return
	}
	if body.AgentsMD != nil && len(*body.AgentsMD) > maxAgentsMDBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "instructions_too_large"})
		return
	}
	memberID := memberFromReq(r)
	root := s.memberRoot(memberID)
	saved, err := s.readCustomMCP(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	var merged []model.MCPServerConfig
	if body.MCPServers != nil {
		if merged, err = mergeMCPServers(*body.MCPServers, saved); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
	}
	settings, status, err := s.prepareHarnessSettings(memberID, proj, harnessSettingsChange{
		hooks: body.Hooks, rules: body.PermissionRules, autoCompactEnabled: body.AutoCompactEnabled,
		autoCompactTokens: body.AutoCompactTokens, networkSandbox: body.NetworkSandbox,
		providerHarnesses: body.ProviderHarnesses,
		orchestratorModel: body.OrchestratorModel, workerDefaultModel: body.WorkerDefaultModel,
		workerEffort: body.WorkerEffort, workerHarnesses: body.WorkerHarnesses,
		defaultModel: body.DefaultModel, defaultEffortByModel: body.DefaultEffortByModel,
		titleAutoRefresh: body.TitleAutoRefresh, linearAutoClose: body.LinearAutoClose,
	})
	if err != nil {
		writeJSON(w, status, map[string]any{"error": err.Error()})
		return
	}
	// Everything is validated before the first write, so a bad request changes nothing.
	if err := os.MkdirAll(root, 0o700); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if body.AgentsMD != nil {
		if err := store.WriteFileAtomic(filepath.Join(root, "AGENTS.md"), []byte(*body.AgentsMD), 0o600); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}
	if body.MCPServers != nil {
		data, err := json.MarshalIndent(customMCPFile{Servers: merged}, "", "  ")
		if err == nil {
			err = store.WriteFileAtomic(s.customMCPPath(memberID), data, 0o600)
		}
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}
	for _, file := range settings {
		err := os.MkdirAll(filepath.Dir(file.path), 0o700)
		if err == nil {
			err = store.WriteFileAtomic(file.path, file.data, 0o600)
		}
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		invalidateHarnessSettingsCache(file.path)
	}
	if len(settings) > 0 {
		s.bumpMemberStateGen(memberID)
	}
	if err := s.syncMemberHarness(memberID, saved); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "harness_sync_failed: " + err.Error()})
		return
	}
	cfg, err := s.harnessConfig(memberID, proj)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"config": cfg})
}

// --- Harness settings: hooks, permission rules, auto-compaction and the network mode ---

// Auto-compaction runs when a thread's context reaches this many tokens. Each CLI caps it to the model's window.
const (
	defaultAutoCompactTokens int64 = 500_000
	minAutoCompactTokens     int64 = 100_000
	maxAutoCompactTokens     int64 = 1_000_000
)

const (
	networkSandboxInherit = "inherit"
	harnessScopeGlobal    = "global"
	harnessScopeProject   = "project"
)

var (
	harnessHookEvents   = map[string]bool{"PreToolUse": true, "PostToolUse": true, "Notification": true, "Stop": true}
	networkSandboxModes = map[string]bool{networkSandboxInherit: true, harness.NetworkSandboxRestricted: true, "open": true}
	// permissionEffectRank orders rule effects: deny wins over ask, and ask over allow.
	permissionEffectRank = map[string]int{"allow": 1, "ask": 2, "deny": 3}
	harnessIDRe          = regexp.MustCompile(`[^A-Za-z0-9_-]`)
)

// errSensitivePermissionRule refuses an allow rule for an action the 4-stage gate always asks the member about.
var errSensitivePermissionRule = errors.New("sensitive_action_allow_forbidden")

// permissionRuleShellMetaChars chain, substitute or redirect shell commands. An allow rule with a pattern never
// covers a target holding one, as a saved prefix rule never covers a chained command.
const permissionRuleShellMetaChars = ";&|`$()<>\n\r"

// harnessSettingsFile is a member's or a project's saved harness settings.
type harnessSettingsFile struct {
	Hooks                []model.HarnessHook           `json:"hooks,omitempty"`
	PermissionRules      []model.HarnessPermissionRule `json:"permissionRules,omitempty"`
	AutoCompactEnabled   *bool                         `json:"autoCompactEnabled,omitempty"`
	AutoCompactTokens    int64                         `json:"autoCompactTokens,omitempty"`
	NetworkSandbox       string                        `json:"networkSandbox,omitempty"`
	ProviderHarnesses    map[string]string             `json:"providerHarnesses,omitempty"`
	OrchestratorModel    string                        `json:"orchestratorModel,omitempty"`
	WorkerDefaultModel   string                        `json:"workerDefaultModel,omitempty"`
	WorkerEffort         string                        `json:"workerEffort,omitempty"`
	WorkerHarnesses      map[string]string             `json:"workerHarnesses,omitempty"`
	DefaultModel         string                        `json:"defaultModel,omitempty"`
	DefaultEffortByModel map[string]string             `json:"defaultEffortByModel,omitempty"`
	TitleAutoRefresh     *bool                         `json:"titleAutoRefresh,omitempty"`
	LinearAutoClose      *bool                         `json:"linearAutoClose,omitempty"`
}

func defaultProviderHarnesses() map[string]string {
	return map[string]string{
		string(model.ProviderClaude): model.HarnessEngineMorphcode,
		string(model.ProviderCodex):  model.HarnessEngineMorphcode,
		string(model.ProviderAgy):    model.HarnessEngineNative,
	}
}

func normalizeProviderHarnesses(in map[string]string) (map[string]string, error) {
	allowedProviders := map[string]bool{
		string(model.ProviderClaude): true,
		string(model.ProviderCodex):  true,
		string(model.ProviderAgy):    true,
	}
	out := defaultProviderHarnesses()
	for rawKey, rawVal := range in {
		k := strings.ToLower(strings.TrimSpace(rawKey))
		if !allowedProviders[k] {
			return nil, fmt.Errorf("invalid harness provider %q (expected claude, codex, or agy)", rawKey)
		}
		v := strings.ToLower(strings.TrimSpace(rawVal))
		if k == string(model.ProviderAgy) {
			if v != "" && v != model.HarnessEngineNative {
				return nil, fmt.Errorf("agy cannot use %q harness; official agy CLI (native) is required", rawVal)
			}
			out[k] = model.HarnessEngineNative
			continue
		}
		switch v {
		case "", model.HarnessEngineMorphcode:
			out[k] = model.HarnessEngineMorphcode
		case model.HarnessEngineNative:
			out[k] = model.HarnessEngineNative
		default:
			return nil, fmt.Errorf("invalid harness engine %q for %s (expected morphcode or native)", rawVal, k)
		}
	}
	return out, nil
}

func normalizeOrchestratorModel(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return model.DefaultOrchestratorModel, nil
	}
	low := strings.ToLower(trimmed)
	if low == "auto" || low == model.ModelOrchestrator {
		return "", fmt.Errorf("orchestratorModel must be a concrete provider model, not %q", raw)
	}
	return trimmed, nil
}

func normalizeWorkerDefaultModel(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	low := strings.ToLower(trimmed)
	if low == "auto" || low == model.ModelOrchestrator {
		return "", fmt.Errorf("workerDefaultModel must be empty or a concrete provider model, not %q", raw)
	}
	return trimmed, nil
}

func normalizeWorkerEffort(raw string) (string, error) {
	trimmed := strings.ToLower(strings.TrimSpace(raw))
	if trimmed == "" {
		return "", nil
	}
	switch model.ReasoningEffort(trimmed) {
	case model.EffortLow, model.EffortMedium, model.EffortHigh, model.EffortXHigh, model.EffortMax:
		return trimmed, nil
	default:
		return "", fmt.Errorf("invalid workerEffort %q (expected empty, low, medium, high, xhigh, or max)", raw)
	}
}

// harnessSettingsPath is the member's settings file, or a project's settings file inside the member's folder.
func (s *Server) harnessSettingsPath(memberID, projectID string) string {
	if projectID == "" {
		return filepath.Join(s.memberRoot(memberID), "harness-settings.json")
	}
	return filepath.Join(s.memberRoot(memberID), "projects", harnessIDRe.ReplaceAllString(projectID, "_"), "harness-settings.json")
}

type cachedHarnessSettings struct {
	modTimeNano int64
	size        int64
	file        harnessSettingsFile
}

const maxHarnessSettingsCacheEntries = 512

var harnessSettingsCache = struct {
	mu      sync.RWMutex
	entries map[string]cachedHarnessSettings
}{entries: make(map[string]cachedHarnessSettings)}

func cloneHarnessSettingsFile(in harnessSettingsFile) harnessSettingsFile {
	out := in
	if in.Hooks != nil {
		out.Hooks = append([]model.HarnessHook(nil), in.Hooks...)
	}
	if in.PermissionRules != nil {
		out.PermissionRules = append([]model.HarnessPermissionRule(nil), in.PermissionRules...)
	}
	if in.AutoCompactEnabled != nil {
		v := *in.AutoCompactEnabled
		out.AutoCompactEnabled = &v
	}
	if in.ProviderHarnesses != nil {
		out.ProviderHarnesses = maps.Clone(in.ProviderHarnesses)
	}
	if in.WorkerHarnesses != nil {
		out.WorkerHarnesses = maps.Clone(in.WorkerHarnesses)
	}
	if in.DefaultEffortByModel != nil {
		out.DefaultEffortByModel = maps.Clone(in.DefaultEffortByModel)
	}
	if in.TitleAutoRefresh != nil {
		v := *in.TitleAutoRefresh
		out.TitleAutoRefresh = &v
	}
	if in.LinearAutoClose != nil {
		v := *in.LinearAutoClose
		out.LinearAutoClose = &v
	}
	return out
}

func invalidateHarnessSettingsCache(path string) {
	harnessSettingsCache.mu.Lock()
	delete(harnessSettingsCache.entries, filepath.Clean(path))
	harnessSettingsCache.mu.Unlock()
}

func readHarnessSettings(path string) (harnessSettingsFile, error) {
	var file harnessSettingsFile
	cleanPath := filepath.Clean(path)
	info, statErr := os.Stat(cleanPath)
	if errors.Is(statErr, fs.ErrNotExist) {
		harnessSettingsCache.mu.RLock()
		_, cached := harnessSettingsCache.entries[cleanPath]
		harnessSettingsCache.mu.RUnlock()
		if cached {
			invalidateHarnessSettingsCache(cleanPath)
		}
		return file, nil
	}
	if statErr != nil {
		return file, statErr
	}
	modNano := info.ModTime().UnixNano()
	size := info.Size()

	harnessSettingsCache.mu.RLock()
	if entry, ok := harnessSettingsCache.entries[cleanPath]; ok && entry.modTimeNano == modNano && entry.size == size {
		cached := cloneHarnessSettingsFile(entry.file)
		harnessSettingsCache.mu.RUnlock()
		return cached, nil
	}
	harnessSettingsCache.mu.RUnlock()

	data, err := os.ReadFile(cleanPath)
	if errors.Is(err, fs.ErrNotExist) {
		invalidateHarnessSettingsCache(cleanPath)
		return file, nil
	}
	if err != nil {
		return file, err
	}
	if err := json.Unmarshal(data, &file); err != nil {
		return file, fmt.Errorf("read %s: %w", filepath.Base(cleanPath), err)
	}

	harnessSettingsCache.mu.Lock()
	if len(harnessSettingsCache.entries) >= maxHarnessSettingsCacheEntries {
		clear(harnessSettingsCache.entries)
	}
	harnessSettingsCache.entries[cleanPath] = cachedHarnessSettings{
		modTimeNano: modNano,
		size:        size,
		file:        cloneHarnessSettingsFile(file),
	}
	harnessSettingsCache.mu.Unlock()
	return file, nil
}

// clampAutoCompactTokens keeps a token limit within 100k..1M, and an unset one at the 500k default.
func clampAutoCompactTokens(tokens int64) int64 {
	if tokens <= 0 {
		return defaultAutoCompactTokens
	}
	return min(max(tokens, minAutoCompactTokens), maxAutoCompactTokens)
}

// harnessSettings is the settings a thread in the project runs with: the member's hooks and rules with the
// project's, and the project's auto-compaction and network mode where it sets them.
func (s *Server) harnessSettings(memberID, projectID string) (model.HarnessConfig, error) {
	global, err := readHarnessSettings(s.harnessSettingsPath(memberID, ""))
	if err != nil {
		return model.HarnessConfig{}, err
	}
	enabled := true
	if global.AutoCompactEnabled != nil {
		enabled = *global.AutoCompactEnabled
	}
	cfg := model.HarnessConfig{
		Hooks:             withHookScope(global.Hooks, harnessScopeGlobal),
		PermissionRules:   withRuleScope(global.PermissionRules, harnessScopeGlobal),
		AutoCompactTokens: clampAutoCompactTokens(global.AutoCompactTokens),
		NetworkSandbox:    networkSandboxInherit,
		ProviderHarnesses: defaultProviderHarnesses(),
		OrchestratorModel: model.DefaultOrchestratorModel,
		WorkerHarnesses:   defaultProviderHarnesses(),
	}
	if normalizedOrch, err := normalizeOrchestratorModel(global.OrchestratorModel); err == nil {
		cfg.OrchestratorModel = normalizedOrch
	}
	if normalizedWorker, err := normalizeWorkerDefaultModel(global.WorkerDefaultModel); err == nil {
		cfg.WorkerDefaultModel = normalizedWorker
	}
	if normalizedEffort, err := normalizeWorkerEffort(global.WorkerEffort); err == nil {
		cfg.WorkerEffort = normalizedEffort
	}
	if dm := strings.TrimSpace(global.DefaultModel); dm != "" {
		cfg.DefaultModel = dm
	}
	if len(global.DefaultEffortByModel) > 0 {
		efforts := make(map[string]string, len(global.DefaultEffortByModel))
		for k, v := range global.DefaultEffortByModel {
			key := strings.ToLower(strings.TrimSpace(k))
			ev := model.ReasoningEffort(strings.ToLower(strings.TrimSpace(v)))
			if key != "" && ev.Valid() {
				efforts[key] = string(ev)
			}
		}
		if len(efforts) > 0 {
			cfg.DefaultEffortByModel = efforts
		}
	}
	for k, v := range global.ProviderHarnesses {
		if k == string(model.ProviderAgy) {
			cfg.ProviderHarnesses[k] = model.HarnessEngineNative
			continue
		}
		if v == model.HarnessEngineMorphcode || v == model.HarnessEngineNative {
			cfg.ProviderHarnesses[k] = v
		}
	}
	for k, v := range global.WorkerHarnesses {
		if k == string(model.ProviderAgy) {
			cfg.WorkerHarnesses[k] = model.HarnessEngineNative
			continue
		}
		if v == model.HarnessEngineMorphcode || v == model.HarnessEngineNative {
			cfg.WorkerHarnesses[k] = v
		}
	}
	if global.NetworkSandbox != "" {
		cfg.NetworkSandbox = global.NetworkSandbox
	}
	if global.TitleAutoRefresh != nil {
		on := *global.TitleAutoRefresh
		cfg.TitleAutoRefresh = &on
	}
	if global.LinearAutoClose != nil {
		on := *global.LinearAutoClose
		cfg.LinearAutoClose = &on
	}
	if projectID != "" {
		project, err := readHarnessSettings(s.harnessSettingsPath(memberID, projectID))
		if err != nil {
			return model.HarnessConfig{}, err
		}
		cfg.Hooks = append(cfg.Hooks, withHookScope(project.Hooks, harnessScopeProject)...)
		cfg.PermissionRules = append(cfg.PermissionRules, withRuleScope(project.PermissionRules, harnessScopeProject)...)
		if project.AutoCompactEnabled != nil {
			enabled = *project.AutoCompactEnabled
		}
		if project.AutoCompactTokens > 0 {
			cfg.AutoCompactTokens = clampAutoCompactTokens(project.AutoCompactTokens)
		}
		if project.NetworkSandbox != "" && project.NetworkSandbox != networkSandboxInherit {
			cfg.NetworkSandbox = project.NetworkSandbox
		}
		if strings.TrimSpace(project.OrchestratorModel) != "" {
			if normalizedOrch, err := normalizeOrchestratorModel(project.OrchestratorModel); err == nil {
				cfg.OrchestratorModel = normalizedOrch
			}
		}
		if strings.TrimSpace(project.WorkerDefaultModel) != "" {
			if normalizedWorker, err := normalizeWorkerDefaultModel(project.WorkerDefaultModel); err == nil {
				cfg.WorkerDefaultModel = normalizedWorker
			}
		}
		if strings.TrimSpace(project.WorkerEffort) != "" {
			if normalizedEffort, err := normalizeWorkerEffort(project.WorkerEffort); err == nil {
				cfg.WorkerEffort = normalizedEffort
			}
		}
		for k, v := range project.ProviderHarnesses {
			if k == string(model.ProviderAgy) {
				cfg.ProviderHarnesses[k] = model.HarnessEngineNative
				continue
			}
			if v == model.HarnessEngineMorphcode || v == model.HarnessEngineNative {
				cfg.ProviderHarnesses[k] = v
			}
		}
		for k, v := range project.WorkerHarnesses {
			if k == string(model.ProviderAgy) {
				cfg.WorkerHarnesses[k] = model.HarnessEngineNative
				continue
			}
			if v == model.HarnessEngineMorphcode || v == model.HarnessEngineNative {
				cfg.WorkerHarnesses[k] = v
			}
		}
	}
	cfg.AutoCompactEnabled = &enabled
	return cfg, nil
}

// LoadHarnessSettings is the hooks, permission rules, auto-compaction and network mode a member's thread in the
// project runs with. A settings file it cannot read is logged and leaves the defaults.
func (s *Server) LoadHarnessSettings(memberID, projectID string) model.HarnessConfig {
	cfg, err := s.harnessSettings(memberID, projectID)
	if err != nil {
		log.Printf("harness settings: member %s project %s: %v", memberID, projectID, err)
		enabled := true
		return model.HarnessConfig{AutoCompactEnabled: &enabled, AutoCompactTokens: defaultAutoCompactTokens, NetworkSandbox: networkSandboxInherit}
	}
	return cfg
}

// EvaluateHarnessPermission is the member's rule for a tool call on a target, such as a command or a file path:
// "deny", "ask", "allow", or "" when no rule matches. Project and global rules both count, deny wins over ask
// and ask over allow. A settings file it cannot read makes every call ask.
func (s *Server) EvaluateHarnessPermission(memberID, projectID, toolName, target string) string {
	return s.harnessPermission(memberID, projectID, []string{toolName}, target)
}

// harnessPermission is EvaluateHarnessPermission for a call that any of several tool names describe.
func (s *Server) harnessPermission(memberID, projectID string, tools []string, target string) string {
	cfg, err := s.harnessSettings(memberID, projectID)
	if err != nil {
		log.Printf("harness permissions: member %s project %s: %v", memberID, projectID, err)
		return "ask"
	}
	best := ""
	for _, rule := range cfg.PermissionRules {
		if !permissionRuleCoversTool(rule.Tool, tools) || !permissionPatternMatches(rule.Pattern, target) {
			continue
		}
		if rule.Effect == "allow" && !isWildcardPattern(rule.Pattern) && strings.ContainsAny(target, permissionRuleShellMetaChars) {
			continue
		}
		if permissionEffectRank[rule.Effect] > permissionEffectRank[best] {
			best = rule.Effect
		}
	}
	return best
}

func permissionRuleCoversTool(ruleTool string, tools []string) bool {
	ruleTool = strings.TrimSpace(ruleTool)
	if ruleTool == "*" {
		return true
	}
	for _, tool := range tools {
		if tool != "" && strings.EqualFold(ruleTool, strings.TrimSpace(tool)) {
			return true
		}
	}
	return false
}

func isWildcardPattern(pattern string) bool {
	switch strings.TrimSpace(pattern) {
	case "", "*", "**":
		return true
	}
	return false
}

// permissionPatternMatches reports whether a rule pattern covers a target: a wildcard covers everything, a
// "prefix:*" or plain pattern a command starting with it, a glob such as "secrets/*" a path, and a domain a URL
// on it or its subdomains.
func permissionPatternMatches(pattern, target string) bool {
	pattern = strings.TrimSpace(pattern)
	if isWildcardPattern(pattern) {
		return true
	}
	target = strings.TrimSpace(target)
	if target == "" {
		return false
	}
	pattern = strings.TrimPrefix(pattern, "./")
	target = strings.TrimPrefix(target, "./")
	if prefix, ok := strings.CutSuffix(pattern, ":*"); ok {
		return target == prefix || strings.HasPrefix(target, prefix+" ")
	}
	if strings.ContainsAny(pattern, "*?") {
		return globPattern(pattern).MatchString(target)
	}
	if u, err := url.Parse(target); err == nil && u.Host != "" {
		domain := strings.TrimPrefix(pattern, "domain:")
		return strings.EqualFold(u.Hostname(), domain) || strings.HasSuffix(strings.ToLower(u.Hostname()), "."+strings.ToLower(domain))
	}
	return target == pattern || strings.HasPrefix(target, pattern+" ") || strings.HasPrefix(target, strings.TrimSuffix(pattern, "/")+"/")
}

// globPattern turns a rule glob into an anchored expression where * and ** match any run of characters and ?
// one character.
func globPattern(pattern string) *regexp.Regexp {
	var b strings.Builder
	b.WriteString("^")
	for _, r := range pattern {
		switch r {
		case '*':
			b.WriteString(".*")
		case '?':
			b.WriteString(".")
		default:
			b.WriteString(regexp.QuoteMeta(string(r)))
		}
	}
	b.WriteString("$")
	return regexp.MustCompile(b.String())
}

func withHookScope(hooks []model.HarnessHook, scope string) []model.HarnessHook {
	out := make([]model.HarnessHook, 0, len(hooks))
	for _, hook := range hooks {
		hook.Scope = scope
		out = append(out, hook)
	}
	return out
}

func withRuleScope(rules []model.HarnessPermissionRule, scope string) []model.HarnessPermissionRule {
	out := make([]model.HarnessPermissionRule, 0, len(rules))
	for _, rule := range rules {
		rule.Scope = scope
		out = append(out, rule)
	}
	return out
}

// newHarnessEntryID names a hook or rule saved without an id.
func newHarnessEntryID(prefix string) string {
	buf := make([]byte, 6)
	_, _ = rand.Read(buf)
	return prefix + "-" + hex.EncodeToString(buf)
}

// harnessEntryScope is a saved entry's scope: global by default, project only with a project to save it in.
func harnessEntryScope(scope string, hasProject bool) (string, error) {
	switch strings.ToLower(strings.TrimSpace(scope)) {
	case "", harnessScopeGlobal:
		return harnessScopeGlobal, nil
	case harnessScopeProject:
		if !hasProject {
			return "", errors.New("project_required")
		}
		return harnessScopeProject, nil
	}
	return "", fmt.Errorf("invalid scope %q", scope)
}

// normalizeHooks validates the hooks a member saves and splits them into the member's and the project's.
func normalizeHooks(in []model.HarnessHook, hasProject bool) (global, project []model.HarnessHook, err error) {
	global, project = []model.HarnessHook{}, []model.HarnessHook{}
	for _, hook := range in {
		hook.Event = strings.TrimSpace(hook.Event)
		if !harnessHookEvents[hook.Event] {
			return nil, nil, fmt.Errorf("invalid hook event %q", hook.Event)
		}
		hook.Command = strings.TrimSpace(hook.Command)
		if hook.Command == "" {
			return nil, nil, errors.New("a hook needs a command")
		}
		hook.Matcher = strings.TrimSpace(hook.Matcher)
		if hook.ID = strings.TrimSpace(hook.ID); hook.ID == "" {
			hook.ID = newHarnessEntryID("hook")
		}
		if hook.Scope, err = harnessEntryScope(hook.Scope, hasProject); err != nil {
			return nil, nil, err
		}
		if hook.Scope == harnessScopeProject {
			project = append(project, hook)
		} else {
			global = append(global, hook)
		}
	}
	return global, project, nil
}

// normalizeRules validates the permission rules a member saves and splits them into the member's and the
// project's. An allow rule for a sensitive action is refused: the 4-stage gate always asks the member.
func normalizeRules(in []model.HarnessPermissionRule, hasProject bool) (global, project []model.HarnessPermissionRule, err error) {
	global, project = []model.HarnessPermissionRule{}, []model.HarnessPermissionRule{}
	for _, rule := range in {
		rule.Effect = strings.ToLower(strings.TrimSpace(rule.Effect))
		if permissionEffectRank[rule.Effect] == 0 {
			return nil, nil, fmt.Errorf("invalid permission effect %q", rule.Effect)
		}
		rule.Tool = strings.TrimSpace(rule.Tool)
		if rule.Tool == "" {
			return nil, nil, errors.New("a permission rule needs a tool")
		}
		rule.Pattern = strings.TrimSpace(rule.Pattern)
		if rule.Effect == "allow" && (model.SensitiveActionKinds[strings.ToLower(rule.Tool)] || model.SensitiveActionKinds[strings.ToLower(rule.Pattern)]) {
			return nil, nil, fmt.Errorf("%w: %s", errSensitivePermissionRule, rule.Tool)
		}
		if rule.ID = strings.TrimSpace(rule.ID); rule.ID == "" {
			rule.ID = newHarnessEntryID("rule")
		}
		if rule.Scope, err = harnessEntryScope(rule.Scope, hasProject); err != nil {
			return nil, nil, err
		}
		if rule.Scope == harnessScopeProject {
			project = append(project, rule)
		} else {
			global = append(global, rule)
		}
	}
	return global, project, nil
}

// claudePermissionRule writes a rule the way Claude Code's settings.json reads it, such as "Bash(npm test:*)",
// "Read(./secrets/**)" or "WebFetch(domain:example.com)". A rule Claude cannot express returns "" and stays
// enforced by the daemon's approval gate only.
func claudePermissionRule(rule model.HarnessPermissionRule) string {
	tool, pattern := strings.TrimSpace(rule.Tool), strings.TrimSpace(rule.Pattern)
	switch strings.ToLower(tool) {
	case "*":
		return ""
	case "mcp":
		if isWildcardPattern(pattern) {
			return ""
		}
		return "mcp__" + strings.TrimPrefix(pattern, "mcp__")
	}
	if isWildcardPattern(pattern) {
		return tool
	}
	switch strings.ToLower(tool) {
	case "bash":
		prefix := strings.TrimSpace(strings.TrimSuffix(strings.TrimSuffix(pattern, ":*"), "*"))
		return "Bash(" + prefix + ":*)"
	case "webfetch":
		return "WebFetch(domain:" + strings.TrimPrefix(pattern, "domain:") + ")"
	}
	return tool + "(" + pattern + ")"
}

// claudeSettingsWithHarness rewrites the hooks and the allow, ask and deny lists of a Claude Code settings.json
// from the member's enabled hooks and rules, and keeps every other setting.
func claudeSettingsWithHarness(existing []byte, hooks []model.HarnessHook, rules []model.HarnessPermissionRule) ([]byte, error) {
	doc := map[string]any{}
	if len(bytes.TrimSpace(existing)) > 0 {
		if err := json.Unmarshal(existing, &doc); err != nil {
			return nil, fmt.Errorf("read claude settings.json: %w", err)
		}
	}
	hookMap := map[string][]any{}
	for _, hook := range hooks {
		if !hook.Enabled {
			continue
		}
		entry := map[string]any{"hooks": []any{map[string]any{"type": "command", "command": hook.Command}}}
		if hook.Matcher != "" {
			entry["matcher"] = hook.Matcher
		}
		hookMap[hook.Event] = append(hookMap[hook.Event], entry)
	}
	if len(hookMap) == 0 {
		delete(doc, "hooks")
	} else {
		doc["hooks"] = hookMap
	}
	perms, _ := doc["permissions"].(map[string]any)
	if perms == nil {
		perms = map[string]any{}
	}
	lists := map[string][]string{}
	for _, rule := range rules {
		if entry := claudePermissionRule(rule); entry != "" {
			lists[rule.Effect] = append(lists[rule.Effect], entry)
		}
	}
	for _, effect := range []string{"allow", "ask", "deny"} {
		if len(lists[effect]) == 0 {
			delete(perms, effect)
		} else {
			perms[effect] = lists[effect]
		}
	}
	if len(perms) == 0 {
		delete(doc, "permissions")
	} else {
		doc["permissions"] = perms
	}
	return json.MarshalIndent(doc, "", "  ")
}

// harnessSettingsChange is the part of a harness config request that changes the saved settings. A nil field
// keeps the saved value.
type harnessSettingsChange struct {
	hooks                *[]model.HarnessHook
	rules                *[]model.HarnessPermissionRule
	autoCompactEnabled   *bool
	autoCompactTokens    *int64
	networkSandbox       *string
	providerHarnesses    *map[string]string
	orchestratorModel    *string
	workerDefaultModel   *string
	workerEffort         *string
	workerHarnesses      *map[string]string
	defaultModel         *string
	defaultEffortByModel *map[string]string
	titleAutoRefresh     *bool
	linearAutoClose      *bool
}

// settingsWrite is a settings file a harness config request rewrites.
type settingsWrite struct {
	path string
	data []byte
}

// prepareHarnessSettings validates a settings change and returns the files it rewrites: the member's settings,
// the project's settings, and Claude Code's settings.json when the hooks or rules change. Entries with the
// project scope go to the project's file; Claude Code gets the member's global hooks and rules, since one
// settings.json serves every project. A refused change returns its HTTP status.
func (s *Server) prepareHarnessSettings(memberID string, proj *model.Project, change harnessSettingsChange) ([]settingsWrite, int, error) {
	if change == (harnessSettingsChange{}) {
		return nil, 0, nil
	}
	globalPath := s.harnessSettingsPath(memberID, "")
	global, err := readHarnessSettings(globalPath)
	if err != nil {
		return nil, http.StatusInternalServerError, err
	}
	var project harnessSettingsFile
	projectPath := ""
	if proj != nil {
		projectPath = s.harnessSettingsPath(memberID, proj.ID)
		if project, err = readHarnessSettings(projectPath); err != nil {
			return nil, http.StatusInternalServerError, err
		}
	}
	if change.hooks != nil {
		globalHooks, projectHooks, err := normalizeHooks(*change.hooks, proj != nil)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		global.Hooks, project.Hooks = globalHooks, projectHooks
	}
	if change.rules != nil {
		globalRules, projectRules, err := normalizeRules(*change.rules, proj != nil)
		if errors.Is(err, errSensitivePermissionRule) {
			return nil, http.StatusUnprocessableEntity, err
		}
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		global.PermissionRules, project.PermissionRules = globalRules, projectRules
	}
	if change.autoCompactEnabled != nil {
		enabled := *change.autoCompactEnabled
		global.AutoCompactEnabled = &enabled
	}
	if change.autoCompactTokens != nil {
		global.AutoCompactTokens = clampAutoCompactTokens(*change.autoCompactTokens)
	}
	if change.networkSandbox != nil {
		mode := strings.ToLower(strings.TrimSpace(*change.networkSandbox))
		if mode == "" {
			mode = networkSandboxInherit
		}
		if !networkSandboxModes[mode] {
			return nil, http.StatusBadRequest, fmt.Errorf("invalid network sandbox %q", *change.networkSandbox)
		}
		global.NetworkSandbox = mode
	}
	if change.providerHarnesses != nil {
		normalized, err := normalizeProviderHarnesses(*change.providerHarnesses)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		if global.ProviderHarnesses == nil {
			global.ProviderHarnesses = defaultProviderHarnesses()
		}
		for k, v := range normalized {
			// Only overwrite keys explicitly provided in the request, preserving other providers.
			for reqKey := range *change.providerHarnesses {
				if strings.EqualFold(strings.TrimSpace(reqKey), k) {
					global.ProviderHarnesses[k] = v
				}
			}
		}
	}
	if change.orchestratorModel != nil {
		normalized, err := normalizeOrchestratorModel(*change.orchestratorModel)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		global.OrchestratorModel = normalized
	}
	if change.workerDefaultModel != nil {
		normalized, err := normalizeWorkerDefaultModel(*change.workerDefaultModel)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		global.WorkerDefaultModel = normalized
	}
	if change.workerEffort != nil {
		normalized, err := normalizeWorkerEffort(*change.workerEffort)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		global.WorkerEffort = normalized
	}
	if change.workerHarnesses != nil {
		normalized, err := normalizeProviderHarnesses(*change.workerHarnesses)
		if err != nil {
			return nil, http.StatusBadRequest, err
		}
		if global.WorkerHarnesses == nil {
			global.WorkerHarnesses = defaultProviderHarnesses()
		}
		for k, v := range normalized {
			for reqKey := range *change.workerHarnesses {
				if strings.EqualFold(strings.TrimSpace(reqKey), k) {
					global.WorkerHarnesses[k] = v
				}
			}
		}
	}
	if change.defaultModel != nil {
		dm := strings.TrimSpace(*change.defaultModel)
		if len(dm) > 200 || strings.ContainsAny(dm, "\r\n\x00") {
			return nil, http.StatusBadRequest, errors.New("invalid_default_model")
		}
		global.DefaultModel = dm
	}
	if change.defaultEffortByModel != nil {
		if len(*change.defaultEffortByModel) > 200 {
			return nil, http.StatusBadRequest, errors.New("too_many_default_efforts")
		}
		if global.DefaultEffortByModel == nil {
			global.DefaultEffortByModel = make(map[string]string, len(*change.defaultEffortByModel))
		}
		for k, v := range *change.defaultEffortByModel {
			key := strings.ToLower(strings.TrimSpace(k))
			if key == "" || len(key) > 200 || strings.ContainsAny(key, "\r\n\x00") {
				return nil, http.StatusBadRequest, errors.New("invalid_default_effort_model")
			}
			val := strings.ToLower(strings.TrimSpace(v))
			if val == "" {
				delete(global.DefaultEffortByModel, key)
				continue
			}
			ev := model.ReasoningEffort(val)
			if !ev.Valid() {
				return nil, http.StatusBadRequest, errors.New("invalid_default_effort")
			}
			global.DefaultEffortByModel[key] = string(ev)
		}
	}
	if change.titleAutoRefresh != nil {
		on := *change.titleAutoRefresh
		global.TitleAutoRefresh = &on
	}
	if change.linearAutoClose != nil {
		on := *change.linearAutoClose
		global.LinearAutoClose = &on
	}

	data, err := json.MarshalIndent(global, "", "  ")
	if err != nil {
		return nil, http.StatusInternalServerError, err
	}
	writes := []settingsWrite{{path: globalPath, data: data}}
	entriesChanged := change.hooks != nil || change.rules != nil
	if proj != nil && entriesChanged {
		if data, err = json.MarshalIndent(project, "", "  "); err != nil {
			return nil, http.StatusInternalServerError, err
		}
		writes = append(writes, settingsWrite{path: projectPath, data: data})
	}
	if entriesChanged {
		claudePath := filepath.Join(s.memberRoot(memberID), "claude", "settings.json")
		existing, err := os.ReadFile(claudePath)
		if err != nil && !errors.Is(err, fs.ErrNotExist) {
			return nil, http.StatusInternalServerError, err
		}
		if data, err = claudeSettingsWithHarness(existing, global.Hooks, global.PermissionRules); err != nil {
			return nil, http.StatusInternalServerError, err
		}
		writes = append(writes, settingsWrite{path: claudePath, data: data})
	}
	return writes, 0, nil
}

func (s *Server) handleListProjectScripts(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	cfg := effectiveProjectConfig(proj)
	if cfg.Scripts == nil {
		cfg.Scripts = []model.ProjectScript{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"scripts": cfg.Scripts, "config": cfg})
}

// normalizeScripts validates the scripts a member saves and gives each one without an ID a new one.
func normalizeScripts(scripts []model.ProjectScript) ([]model.ProjectScript, error) {
	out := make([]model.ProjectScript, 0, len(scripts))
	taken := map[string]bool{}
	for _, script := range scripts {
		script.ID = strings.TrimSpace(script.ID)
		script.Name = strings.TrimSpace(script.Name)
		script.Command = strings.TrimSpace(script.Command)
		script.Kind = strings.TrimSpace(script.Kind)
		if script.Kind == "" {
			script.Kind = "custom"
		}
		if script.Name == "" || script.Command == "" {
			return nil, errors.New("every script needs a name and a command")
		}
		if !scriptKinds[script.Kind] {
			return nil, fmt.Errorf("unsupported script kind %q", script.Kind)
		}
		if script.ID != "" && taken[script.ID] {
			return nil, fmt.Errorf("duplicate script id %q", script.ID)
		}
		taken[script.ID] = true
		out = append(out, script)
	}
	next := 1
	for i := range out {
		for out[i].ID == "" {
			candidate := fmt.Sprintf("script-%d", next)
			next++
			if !taken[candidate] {
				taken[candidate] = true
				out[i].ID = candidate
			}
		}
	}
	return out, nil
}

func (s *Server) handlePutProjectScripts(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Scripts []model.ProjectScript `json:"scripts"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	scripts, err := normalizeScripts(body.Scripts)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	updated, err := s.store.UpdateProject(proj.ID, func(p *model.Project) { p.Scripts = scripts })
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"project": updated, "scripts": scripts})
}

// handleRunProjectScript runs a saved script through the project exec route, which runs it in the thread's
// worktree or the project's folder and records the output in the thread.
func (s *Server) handleRunProjectScript(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		ThreadID string `json:"threadId"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	if body.ThreadID == "" {
		body.ThreadID = strings.TrimSpace(r.URL.Query().Get("threadId"))
	}
	var command string
	scriptID := r.PathValue("scriptId")
	for _, script := range effectiveProjectConfig(proj).Scripts {
		if script.ID == scriptID {
			command = script.Command
		}
	}
	if command == "" {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "script_not_found"})
		return
	}
	payload, err := json.Marshal(map[string]string{"threadId": body.ThreadID, "command": command})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	forward := r.Clone(r.Context())
	forward.Body = io.NopCloser(bytes.NewReader(payload))
	forward.ContentLength = int64(len(payload))
	s.handleExecCommand(w, forward)
}

func (s *Server) handleExportThread(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if format := r.URL.Query().Get("format"); format != "" && format != "markdown" && format != "md" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported_format"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"filename": exportFilename(th.Title),
		"markdown": threadMarkdownCtx(r.Context(), th, s.store.ListMessages(th.ID)),
	})
}

// exportFilename makes a file name from a thread title, keeping letters and digits in any script.
func exportFilename(title string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.TrimSpace(title) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' {
			b.WriteRune(r)
			dash = false
		} else if !dash && b.Len() > 0 {
			b.WriteRune('-')
			dash = true
		}
	}
	name := []rune(strings.Trim(b.String(), "-"))
	if len(name) > 80 {
		name = name[:80]
	}
	if len(name) == 0 {
		return "thread.md"
	}
	return strings.Trim(string(name), "-") + ".md"
}

// fenced wraps text in a code block whose fence is longer than any backtick run inside it.
func fenced(lang, text string) string {
	fence := "```"
	for strings.Contains(text, fence) {
		fence += "`"
	}
	return fence + lang + "\n" + strings.TrimRight(text, "\n") + "\n" + fence + "\n"
}

func truncateForExport(text string) string {
	if len(text) <= maxExportBlockChars {
		return text
	}
	runes := []rune(text)
	if len(runes) <= maxExportBlockChars {
		return text
	}
	return string(runes[:maxExportBlockChars]) + fmt.Sprintf("\n... [%d more characters]", len(runes)-maxExportBlockChars)
}

// threadMarkdown writes a thread's transcript: its settings, then each message with the steps and file changes of
// the turn. Thinking is left out.
func threadMarkdown(th model.Thread, msgs []model.Message) string {
	return threadMarkdownCtx(context.Background(), th, msgs)
}

func threadMarkdownCtx(ctx context.Context, th model.Thread, msgs []model.Message) string {
	var b strings.Builder
	title := strings.TrimSpace(th.Title)
	if title == "" {
		title = "Thread"
	}
	fmt.Fprintf(&b, "# %s\n\n", title)
	fmt.Fprintf(&b, "- Model: %s\n", th.Model)
	if th.Branch != "" {
		branch := th.Branch
		if th.BaseBranch != "" {
			branch += " (base " + th.BaseBranch + ")"
		}
		fmt.Fprintf(&b, "- Branch: %s\n", branch)
	}
	if th.WorktreePath != "" {
		fmt.Fprintf(&b, "- Worktree: %s\n", th.WorktreePath)
	}
	fmt.Fprintf(&b, "- Created: %s\n- Updated: %s\n", th.CreatedAt, th.UpdatedAt)

	roles := map[string]string{"user": "User", "assistant": "Assistant", "system": "System"}
	for _, m := range msgs {
		if isCompactionMessage(m) {
			fmt.Fprintf(&b, "\n---\n\n*%s · %s*\n", compactionExportLabelCtx(ctx, m.Compaction), m.CreatedAt)
			continue
		}
		role := roles[m.Role]
		if role == "" {
			role = m.Role
		}
		heading := role
		if m.Role == "assistant" && m.Model != "" {
			heading += " · " + m.Model
		}
		fmt.Fprintf(&b, "\n---\n\n## %s · %s\n\n", heading, m.CreatedAt)
		writeExportQuotes(&b, m.Blocks)
		if content := strings.TrimSpace(m.Content); content != "" {
			b.WriteString(content + "\n")
		}
		writeExportBlocksCtx(ctx, &b, m)
		if len(m.FileChanges) > 0 {
			b.WriteString("\n**Changed files**\n\n")
			for _, f := range m.FileChanges {
				fmt.Fprintf(&b, "- %s %s (+%d/-%d)\n", f.Status, f.Path, f.Additions, f.Deletions)
			}
		}
	}
	return b.String()
}

func compactionExportLabelCtx(ctx context.Context, meta *model.CompactionMeta) string {
	base := i18n.T(ctx, compactMarkerContent, compactMarkerContentEN)
	if meta == nil {
		return base
	}
	if meta.PreTokens > 0 && meta.PostTokens > 0 {
		return fmt.Sprintf("%s (%d → %d tokens)", base, meta.PreTokens, meta.PostTokens)
	}
	if meta.PreTokens > 0 {
		return fmt.Sprintf("%s (%d tokens)", base, meta.PreTokens)
	}
	return base
}

// writeExportBlocksCtx writes a message's command output and diffs as code blocks and its other steps as a list.
func writeExportBlocksCtx(ctx context.Context, b *strings.Builder, m model.Message) {
	var steps []string
	for _, blk := range m.Blocks {
		switch blk.Kind {
		case model.BlockText:
			if strings.TrimSpace(m.Content) == "" && strings.TrimSpace(blk.Content) != "" {
				b.WriteString(strings.TrimSpace(blk.Content) + "\n")
			}
		case model.BlockCompaction:
			b.WriteString("\n> " + compactionExportLabelCtx(ctx, blk.Compaction) + "\n")
		case model.BlockToolCall:
			name := blk.ToolName
			if name == "" {
				name = "tool"
			}
			steps = append(steps, fmt.Sprintf("- %s: %s (%s)", name, strings.TrimSpace(blk.Title), blk.Status))
		case model.BlockTerminal:
			output := blk.Stdout
			if blk.Stderr != "" {
				output += "\n" + blk.Stderr
			}
			b.WriteString("\n" + fenced("console", "$ "+blk.Command+"\n"+truncateForExport(strings.TrimRight(output, "\n"))))
			if blk.ExitCode != nil {
				fmt.Fprintf(b, "Exit code: %d\n", *blk.ExitCode)
			}
		case model.BlockDiff:
			b.WriteString("\n" + fenced("diff", truncateForExport(blk.Diff)))
		case model.BlockArtifact, model.BlockImage:
			steps = append(steps, "- File: "+strings.TrimSpace(blk.Title+" "+blk.FilePath))
		case model.BlockQuestion:
			steps = append(steps, fmt.Sprintf("- Question: %s (%s)", blk.Title, blk.Status))
		case model.BlockLocalApproval:
			steps = append(steps, fmt.Sprintf("- Approval: %s (%s)", blk.Title, blk.Status))
		case model.BlockUserInput:
			// Input sent into the turn is a block quote, with the passages it quoted nested in front of it.
			b.WriteString("\n")
			for _, q := range blk.Quotes {
				if text := strings.TrimSpace(q.Content); q.Kind == model.BlockQuote && text != "" {
					b.WriteString("> " + strings.ReplaceAll(blockquoteLines(truncateForExport(text)), "\n", "\n> ") + "\n>\n")
				}
			}
			b.WriteString("> " + strings.ReplaceAll(strings.TrimSpace(blk.Content), "\n", "\n> ") + "\n")
		}
	}
	if len(steps) > 0 {
		b.WriteString("\n**Steps**\n\n" + strings.Join(steps, "\n") + "\n")
	}
}

// writeExportQuotes writes the passages a request quoted as block quotes, ahead of its text.
func writeExportQuotes(b *strings.Builder, blocks []model.TurnBlock) {
	for _, blk := range blocks {
		if text := strings.TrimSpace(blk.Content); blk.Kind == model.BlockQuote && text != "" {
			b.WriteString(blockquoteLines(truncateForExport(text)) + "\n\n")
		}
	}
}
