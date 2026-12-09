package server

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	// maxTreeEntries caps one folder listing.
	maxTreeEntries = 2000
	// maxSkillBytes caps a SKILL.md a member saves.
	maxSkillBytes = 256 * 1024
	// maxAgentsMDBytes caps an AGENTS.md a member saves.
	maxAgentsMDBytes = 512 * 1024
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
	skillNameRe  = regexp.MustCompile(`^[a-z0-9][a-z0-9_-]{0,63}$`)
	mcpNameRe    = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$`)
	envKeyRe     = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
	headerKeyRe  = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$`)
	scriptKinds  = map[string]bool{"setup": true, "dev": true, "test": true, "lint": true, "custom": true}
	reservedMCPs = map[string]bool{harness.PluginsServerName: true}
)

// listMessagesPaginated is the page of a thread's messages a client loads, see store.ListMessagesPaginated.
func (s *Server) listMessagesPaginated(threadID, beforeID string, limit int) ([]model.Message, bool, int) {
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
	dirEntries, err := os.ReadDir(realDir)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_a_directory"})
		return
	}
	entries := []model.WorkspaceTreeEntry{}
	truncated := false
	for _, de := range dirEntries {
		if treeSkipDirs[de.Name()] {
			continue
		}
		if len(entries) == maxTreeEntries {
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
		entries = append(entries, entry)
	}
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].IsDir != entries[j].IsDir {
			return entries[i].IsDir
		}
		return strings.ToLower(entries[i].Name) < strings.ToLower(entries[j].Name)
	})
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
	// editable marks the member's own skills folder, whose skills are returned with their content.
	editable bool
}

// skillRoots lists the folders skills come from, most specific first: the project's, the member's own, then the
// host's Codex, Claude and agents skills.
func (s *Server) skillRoots(memberID, workspace string) []skillRoot {
	var roots []skillRoot
	if workspace != "" {
		for _, rel := range []string{".agents/skills", ".claude/skills", "skills"} {
			roots = append(roots, skillRoot{dir: filepath.Join(workspace, rel), source: "project"})
		}
	}
	roots = append(roots, skillRoot{dir: filepath.Join(s.memberRoot(memberID), "skills"), source: "global", editable: true})
	if home, err := os.UserHomeDir(); err == nil {
		for _, rel := range []string{".codex/skills", ".claude/skills", ".agents/skills"} {
			roots = append(roots, skillRoot{dir: filepath.Join(home, rel), source: "global"})
		}
	}
	return roots
}

// scanSkills reads the skills in root: each non-hidden folder holding a SKILL.md, one level down, or two for
// grouped non-hidden skill folders. Hidden folders such as .trash and .system are skipped.
func scanSkills(root skillRoot) []model.SkillItem {
	var skills []model.SkillItem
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
			data, err := os.ReadFile(skillPath)
			if err != nil {
				if depth == 1 {
					walk(skillDir, depth+1)
				}
				continue
			}
			name, description := parseSkillFrontmatter(string(data))
			if name == "" {
				name = de.Name()
			}
			item := model.SkillItem{Name: name, Description: description, Source: root.source, Path: skillPath}
			if root.editable {
				item.Content = string(data)
			}
			skills = append(skills, item)
		}
	}
	walk(root.dir, 1)
	return skills
}

// parseSkillFrontmatter reads name and description from a SKILL.md's YAML frontmatter, including a description
// written as a folded (>) or literal (|) block.
func parseSkillFrontmatter(content string) (name, description string) {
	lines := strings.Split(strings.ReplaceAll(content, "\r\n", "\n"), "\n")
	if len(lines) == 0 || strings.TrimSpace(lines[0]) != "---" {
		return "", ""
	}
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
		key = strings.TrimSpace(key)
		value = strings.TrimSpace(value)
		if strings.HasPrefix(value, ">") || strings.HasPrefix(value, "|") {
			separator := " "
			if strings.HasPrefix(value, "|") {
				separator = "\n"
			}
			var block []string
			for i+1 < len(lines) && (isIndented(lines[i+1]) || strings.TrimSpace(lines[i+1]) == "") {
				i++
				if trimmed := strings.TrimSpace(lines[i]); trimmed != "" {
					block = append(block, trimmed)
				}
			}
			value = strings.Join(block, separator)
		}
		values[key] = strings.Trim(value, "\"'")
	}
	return values["name"], values["description"]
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
	seen := map[string]bool{}
	skills := []model.SkillItem{}
	for _, root := range s.skillRoots(memberFromReq(r), workspace) {
		for _, skill := range scanSkills(root) {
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

// skillName validates a skill name from the URL: lowercase letters, digits, - and _.
func skillName(w http.ResponseWriter, r *http.Request) (string, bool) {
	name := strings.ToLower(strings.TrimSpace(r.PathValue("name")))
	if !skillNameRe.MatchString(name) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_skill_name"})
		return "", false
	}
	return name, true
}

func (s *Server) handlePutSkill(w http.ResponseWriter, r *http.Request) {
	name, ok := skillName(w, r)
	if !ok {
		return
	}
	var body struct {
		Description string `json:"description"`
		// Content is the SKILL.md text. Without frontmatter, one is written from the name and description.
		Content string `json:"content"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxSkillBytes*2)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	content := body.Content
	if !strings.HasPrefix(strings.TrimSpace(content), "---") {
		description := strings.ReplaceAll(strings.TrimSpace(body.Description), "\n", " ")
		if description == "" {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "description_required"})
			return
		}
		content = fmt.Sprintf("---\nname: %s\ndescription: %s\n---\n\n%s", name, description, strings.TrimLeft(content, "\n"))
	}
	if len(content) > maxSkillBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "skill_too_large"})
		return
	}
	memberID := memberFromReq(r)
	skillPath := filepath.Join(s.memberRoot(memberID), "skills", name, "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(skillPath), 0o700); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := store.WriteFileAtomic(skillPath, []byte(content), 0o600); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "harness_sync_failed: " + err.Error()})
		return
	}
	parsedName, description := parseSkillFrontmatter(content)
	if parsedName == "" {
		parsedName = name
	}
	writeJSON(w, http.StatusOK, map[string]any{"skill": model.SkillItem{
		Name: parsedName, Description: description, Source: "global", Path: skillPath, Content: content,
	}})
}

func (s *Server) handleDeleteSkill(w http.ResponseWriter, r *http.Request) {
	name, ok := skillName(w, r)
	if !ok {
		return
	}
	memberID := memberFromReq(r)
	skillDir := filepath.Join(s.memberRoot(memberID), "skills", name)
	if _, err := os.Stat(filepath.Join(skillDir, "SKILL.md")); err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "skill_not_found"})
		return
	}
	if err := os.RemoveAll(skillDir); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := s.syncMemberHarness(memberID, nil); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "harness_sync_failed: " + err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "name": name})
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

// projectAgentsPath is the project's instructions file: AGENTS.md, else an existing CLAUDE.md, else a new
// AGENTS.md. A symlinked file resolves to its target, which must stay inside the workspace.
func projectAgentsPath(workspace string) (string, error) {
	candidate := filepath.Join(workspace, "AGENTS.md")
	if _, err := os.Lstat(candidate); err != nil {
		if _, claudeErr := os.Lstat(filepath.Join(workspace, "CLAUDE.md")); claudeErr != nil {
			return candidate, nil
		}
		candidate = filepath.Join(workspace, "CLAUDE.md")
	}
	resolved, err := filepath.EvalSymlinks(candidate)
	if err != nil {
		return "", err
	}
	realWorkspace, err := filepath.EvalSymlinks(workspace)
	if err != nil {
		return "", err
	}
	if !pathWithinRoot(resolved, realWorkspace) {
		return "", errors.New("project instructions file points outside the workspace")
	}
	return resolved, nil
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

// harnessConfig reads the member's AGENTS.md, custom MCP servers and harness settings, and the project's
// instructions and settings for a project.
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
	}
	if proj != nil && proj.WorkspacePath != "" {
		path, err := projectAgentsPath(proj.WorkspacePath)
		if err != nil {
			return cfg, err
		}
		cfg.ProjectAgentsPath = path
		if data, err := os.ReadFile(path); err == nil {
			cfg.ProjectAgentsMD = string(data)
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
		ProjectID          string                         `json:"projectId"`
		AgentsMD           *string                        `json:"agentsMd"`
		ProjectAgentsMD    *string                        `json:"projectAgentsMd"`
		MCPServers         *[]model.MCPServerConfig       `json:"mcpServers"`
		Hooks              *[]model.HarnessHook           `json:"hooks"`
		PermissionRules    *[]model.HarnessPermissionRule `json:"permissionRules"`
		AutoCompactEnabled *bool                          `json:"autoCompactEnabled"`
		AutoCompactTokens  *int64                         `json:"autoCompactTokens"`
		NetworkSandbox     *string                        `json:"networkSandbox"`
		ProviderHarnesses  *map[string]string             `json:"providerHarnesses"`
		OrchestratorModel  *string                        `json:"orchestratorModel"`
		WorkerDefaultModel *string                        `json:"workerDefaultModel"`
		WorkerEffort       *string                        `json:"workerEffort"`
		WorkerHarnesses    *map[string]string             `json:"workerHarnesses"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxAgentsMDBytes*3)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	proj, ok := s.harnessProject(w, r, body.ProjectID)
	if !ok {
		return
	}
	if body.ProjectAgentsMD != nil && proj == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "project_required"})
		return
	}
	for _, text := range []*string{body.AgentsMD, body.ProjectAgentsMD} {
		if text != nil && len(*text) > maxAgentsMDBytes {
			writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "instructions_too_large"})
			return
		}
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
	projectPath := ""
	if body.ProjectAgentsMD != nil {
		if projectPath, err = projectAgentsPath(proj.WorkspacePath); err != nil {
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
	if body.ProjectAgentsMD != nil {
		if err := store.WriteFileAtomic(projectPath, []byte(*body.ProjectAgentsMD), existingPerm(projectPath, 0o644)); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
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

// existingPerm keeps a file's permissions when it is rewritten, or uses fallback for a new file.
func existingPerm(path string, fallback os.FileMode) os.FileMode {
	if info, err := os.Stat(path); err == nil {
		return info.Mode().Perm()
	}
	return fallback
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
	Hooks              []model.HarnessHook           `json:"hooks,omitempty"`
	PermissionRules    []model.HarnessPermissionRule `json:"permissionRules,omitempty"`
	AutoCompactEnabled *bool                         `json:"autoCompactEnabled,omitempty"`
	AutoCompactTokens  int64                         `json:"autoCompactTokens,omitempty"`
	NetworkSandbox     string                        `json:"networkSandbox,omitempty"`
	ProviderHarnesses  map[string]string             `json:"providerHarnesses,omitempty"`
	OrchestratorModel  string                        `json:"orchestratorModel,omitempty"`
	WorkerDefaultModel string                        `json:"workerDefaultModel,omitempty"`
	WorkerEffort       string                        `json:"workerEffort,omitempty"`
	WorkerHarnesses    map[string]string             `json:"workerHarnesses,omitempty"`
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
		if k == string(model.ProviderAgy) {
			out[k] = model.HarnessEngineNative
			continue
		}
		v := strings.ToLower(strings.TrimSpace(rawVal))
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

func readHarnessSettings(path string) (harnessSettingsFile, error) {
	var file harnessSettingsFile
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return file, nil
	}
	if err != nil {
		return file, err
	}
	if err := json.Unmarshal(data, &file); err != nil {
		return file, fmt.Errorf("read %s: %w", filepath.Base(path), err)
	}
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
	hooks              *[]model.HarnessHook
	rules              *[]model.HarnessPermissionRule
	autoCompactEnabled *bool
	autoCompactTokens  *int64
	networkSandbox     *string
	providerHarnesses  *map[string]string
	orchestratorModel  *string
	workerDefaultModel *string
	workerEffort       *string
	workerHarnesses    *map[string]string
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
	scripts := proj.Scripts
	if scripts == nil {
		scripts = []model.ProjectScript{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"scripts": scripts})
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
	for _, script := range proj.Scripts {
		if script.ID == r.PathValue("scriptId") {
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
		"markdown": threadMarkdown(r.Context(), th, s.store.ListMessages(th.ID)),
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
func threadMarkdown(ctx context.Context, th model.Thread, msgs []model.Message) string {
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
			fmt.Fprintf(&b, "\n---\n\n*%s · %s*\n", compactionExportLabel(ctx, m.Compaction), m.CreatedAt)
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
		if content := strings.TrimSpace(m.Content); content != "" {
			b.WriteString(content + "\n")
		}
		writeExportBlocks(ctx, &b, m)
		if len(m.FileChanges) > 0 {
			b.WriteString("\n**Changed files**\n\n")
			for _, f := range m.FileChanges {
				fmt.Fprintf(&b, "- %s %s (+%d/-%d)\n", f.Status, f.Path, f.Additions, f.Deletions)
			}
		}
	}
	return b.String()
}

func compactionExportLabel(ctx context.Context, meta *model.CompactionMeta) string {
	label := i18n.T(ctx, compactMarkerContent, compactMarkerContentEN)
	if meta == nil {
		return label
	}
	if meta.PreTokens > 0 && meta.PostTokens > 0 {
		return fmt.Sprintf("%s (%d → %d tokens)", label, meta.PreTokens, meta.PostTokens)
	}
	if meta.PreTokens > 0 {
		return fmt.Sprintf("%s (%d tokens)", label, meta.PreTokens)
	}
	return label
}

// writeExportBlocks writes a message's command output and diffs as code blocks and its other steps as a list.
func writeExportBlocks(ctx context.Context, b *strings.Builder, m model.Message) {
	var steps []string
	for _, blk := range m.Blocks {
		switch blk.Kind {
		case model.BlockText:
			if strings.TrimSpace(m.Content) == "" && strings.TrimSpace(blk.Content) != "" {
				b.WriteString(strings.TrimSpace(blk.Content) + "\n")
			}
		case model.BlockCompaction:
			b.WriteString("\n> " + compactionExportLabel(ctx, blk.Compaction) + "\n")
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
			b.WriteString("\n> " + strings.ReplaceAll(strings.TrimSpace(blk.Content), "\n", "\n> ") + "\n")
		}
	}
	if len(steps) > 0 {
		b.WriteString("\n**Steps**\n\n" + strings.Join(steps, "\n") + "\n")
	}
}
