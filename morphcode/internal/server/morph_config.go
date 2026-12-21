package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	morphConfigFileName         = "morph.json"
	maxMorphConfigBytes         = 128 * 1024
	maxMorphConfigScripts       = 50
	worktreeCreateScriptTimeout = 2 * time.Minute
	settleScriptTimeout         = 60 * time.Second

	morphConfigScriptSource  = "morph.json"
	projectScriptSource      = "project"
	maxShellHookOutputBytes  = 32 * 1024
	worktreeCleanupTimeout   = 30 * time.Second
	maxProjectConfigBodySize = 16 * 1024
)

// Worktree cleanup entry statuses.
const (
	worktreeCleanupCleaned        = "cleaned"
	worktreeCleanupSkippedMain    = "skipped_main"
	worktreeCleanupSkippedRunning = "skipped_running"
	worktreeCleanupSkippedShared  = "skipped_shared"
	worktreeCleanupSkippedDirty   = "skipped_dirty"
	worktreeCleanupError          = "error"
)

var (
	morphConfigEnvModes       = map[string]bool{"": true, "local": true, "worktree": true, "cloud": true}
	morphConfigSubmoduleModes = map[string]bool{"": true, "recursive": true, "top-level": true, "none": true}
	morphConfigScriptKinds    = map[string]bool{
		"setup": true, "dev": true, "run": true, "build": true, "test": true,
		"lint": true, "format": true, "preview": true, "clean": true, "custom": true,
	}
	morphConfigIconPattern   = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$`)
	morphConfigSlugInvalid   = regexp.MustCompile(`[^a-z0-9]+`)
	morphConfigEnvKeyPattern = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]{0,127}$`)
	morphConfigPreviewModes  = map[string]bool{"": true, "dev": true, "static": true}
)

// loadRepoMorphConfig reads and validates <workspacePath>/morph.json.
// It returns (nil, false, nil) when the file does not exist.
func loadRepoMorphConfig(workspacePath string) (*model.RepoProjectConfig, bool, error) {
	workspacePath = strings.TrimSpace(workspacePath)
	if workspacePath == "" {
		return nil, false, nil
	}
	cfgPath := filepath.Join(workspacePath, morphConfigFileName)
	if _, err := os.Lstat(cfgPath); err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, false, nil
		}
		return nil, true, fmt.Errorf("morph.json: %w", err)
	}

	realRoot, err := filepath.EvalSymlinks(workspacePath)
	if err != nil {
		return nil, true, fmt.Errorf("morph.json: resolve workspace: %w", err)
	}
	realCfg, err := filepath.EvalSymlinks(cfgPath)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, true, errors.New("morph.json: broken symlink")
		}
		return nil, true, fmt.Errorf("morph.json: resolve file: %w", err)
	}
	if !pathWithinRoot(realCfg, realRoot) {
		return nil, true, errors.New("morph.json: resolves outside the workspace")
	}
	info, err := os.Stat(realCfg)
	if err != nil {
		return nil, true, fmt.Errorf("morph.json: %w", err)
	}
	if !info.Mode().IsRegular() {
		return nil, true, errors.New("morph.json: not a regular file")
	}
	if info.Size() > maxMorphConfigBytes {
		return nil, true, fmt.Errorf("morph.json: file exceeds %d bytes", maxMorphConfigBytes)
	}

	f, err := os.Open(realCfg)
	if err != nil {
		return nil, true, fmt.Errorf("morph.json: %w", err)
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxMorphConfigBytes+1))
	if err != nil {
		return nil, true, fmt.Errorf("morph.json: %w", err)
	}
	if len(data) > maxMorphConfigBytes {
		return nil, true, fmt.Errorf("morph.json: file exceeds %d bytes", maxMorphConfigBytes)
	}

	var cfg model.RepoProjectConfig
	if err := json.Unmarshal(data, &cfg); err != nil {
		return nil, true, fmt.Errorf("morph.json: invalid JSON: %w", err)
	}
	if err := validateRepoMorphConfig(&cfg); err != nil {
		return nil, true, fmt.Errorf("morph.json: %w", err)
	}
	return &cfg, true, nil
}

func validateRepoMorphConfig(cfg *model.RepoProjectConfig) error {
	cfg.DefaultThreadEnvMode = strings.TrimSpace(cfg.DefaultThreadEnvMode)
	if !morphConfigEnvModes[cfg.DefaultThreadEnvMode] {
		return fmt.Errorf("invalid defaultThreadEnvMode %q", cfg.DefaultThreadEnvMode)
	}
	cfg.WorktreeSubmodules = strings.TrimSpace(cfg.WorktreeSubmodules)
	if !morphConfigSubmoduleModes[cfg.WorktreeSubmodules] {
		return fmt.Errorf("invalid worktreeSubmodules %q", cfg.WorktreeSubmodules)
	}
	var err error
	if cfg.IconPath, err = validateMorphConfigRelPath("iconPath", cfg.IconPath); err != nil {
		return err
	}
	if cfg.WorktreeSparsePatternsPath, err = validateMorphConfigRelPath("worktreeSparsePatternsPath", cfg.WorktreeSparsePatternsPath); err != nil {
		return err
	}
	if len(cfg.Scripts) > maxMorphConfigScripts {
		return fmt.Errorf("too many scripts (%d > %d)", len(cfg.Scripts), maxMorphConfigScripts)
	}

	usedIDs := make(map[string]bool, len(cfg.Scripts))
	for i := range cfg.Scripts {
		sc := &cfg.Scripts[i]
		sc.ID = strings.TrimSpace(sc.ID)
		if sc.ID != "" {
			if usedIDs[sc.ID] {
				return fmt.Errorf("scripts[%d]: duplicate id %q", i, sc.ID)
			}
			usedIDs[sc.ID] = true
		}
	}
	for i := range cfg.Scripts {
		sc := &cfg.Scripts[i]
		if err := validateMorphConfigScript(sc); err != nil {
			return fmt.Errorf("scripts[%d]: %w", i, err)
		}
		if sc.ID == "" {
			sc.ID = uniqueRepoScriptID(sc.Name, usedIDs)
			usedIDs[sc.ID] = true
		}
		sc.Source = morphConfigScriptSource
	}
	if cfg.Preview != nil {
		if err := validateRepoPreviewConfig(cfg.Preview); err != nil {
			return fmt.Errorf("preview: %w", err)
		}
	}
	return nil
}

func validateRepoPreviewConfig(cfg *model.RepoPreviewConfig) error {
	const maxPreviewPresets = 20
	if cfg.IdleTimeoutSeconds < 0 || cfg.IdleTimeoutSeconds > 7200 {
		return fmt.Errorf("idleTimeoutSeconds must be between 0 and 7200")
	}
	if len(cfg.Presets) > maxPreviewPresets {
		return fmt.Errorf("too many presets (%d > %d)", len(cfg.Presets), maxPreviewPresets)
	}
	usedIDs := make(map[string]bool, len(cfg.Presets))
	for i := range cfg.Presets {
		p := &cfg.Presets[i]
		p.ID = strings.TrimSpace(p.ID)
		if p.ID != "" {
			if usedIDs[p.ID] {
				return fmt.Errorf("presets[%d]: duplicate id %q", i, p.ID)
			}
			usedIDs[p.ID] = true
		}
	}
	for i := range cfg.Presets {
		p := &cfg.Presets[i]
		p.Name = strings.TrimSpace(p.Name)
		if p.Name == "" {
			return fmt.Errorf("presets[%d]: name is required", i)
		}
		p.Mode = strings.ToLower(strings.TrimSpace(p.Mode))
		if !morphConfigPreviewModes[p.Mode] {
			return fmt.Errorf("presets[%d] (%q): invalid mode %q", i, p.Name, p.Mode)
		}
		if p.Mode == "" {
			p.Mode = "dev"
		}
		var err error
		if p.Cwd, err = validateMorphConfigRelPath("cwd", p.Cwd); err != nil {
			return fmt.Errorf("presets[%d] (%q): %w", i, p.Name, err)
		}
		if p.DistDir, err = validateMorphConfigRelPath("distDir", p.DistDir); err != nil {
			return fmt.Errorf("presets[%d] (%q): %w", i, p.Name, err)
		}
		p.Command = strings.TrimSpace(p.Command)
		p.BuildCommand = strings.TrimSpace(p.BuildCommand)
		if p.Mode == "dev" && p.Command == "" {
			return fmt.Errorf("presets[%d] (%q): command is required for dev mode", i, p.Name)
		}
		if p.Mode == "static" && p.BuildCommand == "" && p.DistDir == "" && p.Command == "" {
			return fmt.Errorf("presets[%d] (%q): buildCommand or distDir is required for static mode", i, p.Name)
		}
		p.Path = strings.TrimSpace(p.Path)
		if p.Path != "" && !strings.HasPrefix(p.Path, "/") {
			return fmt.Errorf("presets[%d] (%q): path must start with /", i, p.Name)
		}
		p.ReadyPath = strings.TrimSpace(p.ReadyPath)
		if p.ReadyPath != "" && !strings.HasPrefix(p.ReadyPath, "/") {
			return fmt.Errorf("presets[%d] (%q): readyPath must start with /", i, p.Name)
		}
		if p.IdleTimeoutSeconds < 0 || p.IdleTimeoutSeconds > 7200 {
			return fmt.Errorf("presets[%d] (%q): idleTimeoutSeconds must be between 0 and 7200", i, p.Name)
		}
		for k := range p.Env {
			if !morphConfigEnvKeyPattern.MatchString(k) {
				return fmt.Errorf("presets[%d] (%q): invalid env key %q", i, p.Name, k)
			}
		}
		if p.ID == "" {
			p.ID = uniqueRepoScriptID(p.Name, usedIDs)
			usedIDs[p.ID] = true
		}
		p.Source = morphConfigScriptSource
	}
	cfg.DefaultPreset = strings.TrimSpace(cfg.DefaultPreset)
	if cfg.DefaultPreset != "" && !usedIDs[cfg.DefaultPreset] {
		return fmt.Errorf("defaultPreset %q does not match any preset id", cfg.DefaultPreset)
	}
	return nil
}

func validateMorphConfigRelPath(field, p string) (string, error) {
	p = strings.TrimSpace(p)
	if p == "" {
		return "", nil
	}
	if filepath.IsAbs(p) || strings.HasPrefix(p, "/") || strings.HasPrefix(p, "\\") {
		return "", fmt.Errorf("%s must be relative to the workspace", field)
	}
	clean := filepath.Clean(filepath.FromSlash(p))
	if clean == "." || clean == ".." || strings.HasPrefix(clean, ".."+string(filepath.Separator)) {
		return "", fmt.Errorf("%s must stay within the workspace", field)
	}
	return filepath.ToSlash(clean), nil
}

func validateMorphConfigScript(sc *model.ProjectScript) error {
	sc.Name = strings.TrimSpace(sc.Name)
	if sc.Name == "" {
		return errors.New("name is required")
	}
	if strings.TrimSpace(sc.Command) == "" {
		return fmt.Errorf("%q: command is required", sc.Name)
	}
	sc.Kind = strings.TrimSpace(sc.Kind)
	if sc.Kind == "" {
		sc.Kind = "custom"
	}
	if !morphConfigScriptKinds[sc.Kind] {
		return fmt.Errorf("%q: invalid kind %q", sc.Name, sc.Kind)
	}
	sc.Icon = strings.TrimSpace(sc.Icon)
	if sc.Icon != "" && !morphConfigIconPattern.MatchString(sc.Icon) {
		return fmt.Errorf("%q: invalid icon %q", sc.Name, sc.Icon)
	}
	sc.PreviewURL = strings.TrimSpace(sc.PreviewURL)
	if sc.PreviewURL != "" {
		u, err := url.Parse(sc.PreviewURL)
		if err != nil || (u.Scheme != "http" && u.Scheme != "https") {
			return fmt.Errorf("%q: previewUrl must use http:// or https://", sc.Name)
		}
		if u.Host == "" {
			return fmt.Errorf("%q: previewUrl is missing a host", sc.Name)
		}
	}
	return nil
}

func uniqueRepoScriptID(name string, used map[string]bool) string {
	slug := strings.Trim(morphConfigSlugInvalid.ReplaceAllString(strings.ToLower(name), "-"), "-")
	if slug == "" {
		slug = "script"
	}
	base := "repo:" + slug
	id := base
	for n := 2; used[id]; n++ {
		id = fmt.Sprintf("%s-%d", base, n)
	}
	return id
}

// effectiveProjectConfig merges member project overrides > morph.json > built-in defaults.
func effectiveProjectConfig(proj model.Project) model.EffectiveProjectConfig {
	out := model.EffectiveProjectConfig{
		AutoCleanupWorktreeOnSettle: true,
		WorktreeSubmodules:          "recursive",
	}

	repo, exists, err := loadRepoMorphConfig(proj.WorkspacePath)
	out.HasRepoConfig = exists
	if err != nil {
		out.ConfigError = err.Error()
		repo = nil
	}

	scripts := make([]model.ProjectScript, 0, len(proj.Scripts))
	if repo != nil {
		if repo.DefaultThreadEnvMode != "" {
			out.DefaultThreadEnvMode = repo.DefaultThreadEnvMode
		}
		if repo.IconPath != "" {
			out.IconPath = repo.IconPath
		}
		if repo.WorktreeSubmodules != "" {
			out.WorktreeSubmodules = repo.WorktreeSubmodules
		}
		if repo.WorktreeSparsePatternsPath != "" {
			out.WorktreeSparsePatternsPath = repo.WorktreeSparsePatternsPath
		}
		if repo.AutoCleanupWorktreeOnSettle != nil {
			out.AutoCleanupWorktreeOnSettle = *repo.AutoCleanupWorktreeOnSettle
		}
		for _, sc := range repo.Scripts {
			sc.Source = morphConfigScriptSource
			scripts = append(scripts, sc)
		}
		out.Preview = repo.Preview
	}

	if mode := strings.TrimSpace(proj.DefaultThreadEnvMode); mode != "" {
		out.DefaultThreadEnvMode = mode
	}
	if proj.AutoCleanupWorktreeOnSettle != nil {
		out.AutoCleanupWorktreeOnSettle = *proj.AutoCleanupWorktreeOnSettle
	}

	for _, sc := range proj.Scripts {
		sc.Source = projectScriptSource
		replaced := false
		for i := range scripts {
			existing := scripts[i]
			if existing.Source != morphConfigScriptSource {
				continue
			}
			if (sc.ID != "" && existing.ID == sc.ID) ||
				(strings.TrimSpace(sc.Name) != "" && strings.EqualFold(strings.TrimSpace(existing.Name), strings.TrimSpace(sc.Name))) {
				scripts[i] = sc
				replaced = true
				break
			}
		}
		if !replaced {
			scripts = append(scripts, sc)
		}
	}
	out.Scripts = scripts
	return out
}

// cappedBuffer keeps at most limit bytes and silently discards the rest.
type cappedBuffer struct {
	buf       bytes.Buffer
	limit     int
	truncated bool
}

func (c *cappedBuffer) Write(p []byte) (int, error) {
	if remaining := c.limit - c.buf.Len(); remaining > 0 {
		if len(p) > remaining {
			c.buf.Write(p[:remaining])
			c.truncated = true
		} else {
			c.buf.Write(p)
		}
	} else if len(p) > 0 {
		c.truncated = true
	}
	return len(p), nil
}

// runShellHookCommand runs `sh -c command` in dir and returns combined output capped at 32 KiB.
func runShellHookCommand(ctx context.Context, dir, command string) (string, error) {
	cmd := exec.CommandContext(ctx, "sh", "-c", command)
	cmd.Dir = dir
	cmd.Env = os.Environ()
	cmd.WaitDelay = 5 * time.Second
	out := &cappedBuffer{limit: maxShellHookOutputBytes}
	cmd.Stdout = out
	cmd.Stderr = out
	err := cmd.Run()
	text := out.buf.String()
	if out.truncated {
		text += "\n[output truncated]"
	}
	if err != nil && ctx.Err() != nil {
		return text, fmt.Errorf("%w: %v", ctx.Err(), err)
	}
	return text, err
}

func isSeparateWorktree(proj model.Project, th model.Thread) bool {
	wt := strings.TrimSpace(th.WorktreePath)
	if wt == "" {
		return false
	}
	return filepath.Clean(wt) != filepath.Clean(strings.TrimSpace(proj.WorkspacePath))
}

func resolvedCleanPath(p string) string {
	p = filepath.Clean(strings.TrimSpace(p))
	if real, err := filepath.EvalSymlinks(p); err == nil {
		return filepath.Clean(real)
	}
	return p
}

func runHookScript(timeout time.Duration, dir string, sc model.ProjectScript, label string, threadID string) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	out, err := runShellHookCommand(ctx, dir, sc.Command)
	if err != nil {
		tail := out
		if len(tail) > 2048 {
			tail = tail[len(tail)-2048:]
		}
		log.Printf("morph config: %s script %q (%s) failed for thread %s: %v\n%s", label, sc.Name, sc.ID, threadID, err, tail)
	}
}

// runWorktreeCreateHooks runs scripts marked runOnWorktreeCreate inside a freshly created worktree.
// Sync scripts run sequentially before returning; async scripts run sequentially in one goroutine.
func (s *Server) runWorktreeCreateHooks(proj model.Project, th model.Thread) {
	if !isSeparateWorktree(proj, th) {
		return
	}
	if strings.TrimSpace(th.ParentThreadID) != "" && th.AccessMode != model.AccessFullAccess {
		return
	}
	cfg := effectiveProjectConfig(proj)
	var syncScripts, asyncScripts []model.ProjectScript
	for _, sc := range cfg.Scripts {
		if !sc.RunsOnWorktreeCreate() || strings.TrimSpace(sc.Command) == "" {
			continue
		}
		if sc.IsAsyncWorktreeCreate() {
			asyncScripts = append(asyncScripts, sc)
		} else {
			syncScripts = append(syncScripts, sc)
		}
	}
	dir := th.WorktreePath
	for _, sc := range syncScripts {
		runHookScript(worktreeCreateScriptTimeout, dir, sc, "worktree-create", th.ID)
	}
	if len(asyncScripts) > 0 {
		go func() {
			defer func() {
				if r := recover(); r != nil {
					log.Printf("morph config: async worktree-create hooks panicked for thread %s: %v", th.ID, r)
				}
			}()
			for _, sc := range asyncScripts {
				runHookScript(worktreeCreateScriptTimeout, dir, sc, "worktree-create(async)", th.ID)
			}
		}()
	}
}

// onThreadSettledOrArchived stops thread terminals, runs settle scripts, and
// (when enabled) safely removes the thread's dedicated worktree.
func (s *Server) onThreadSettledOrArchived(proj model.Project, th model.Thread) {
	if !isSeparateWorktree(proj, th) {
		return
	}
	s.stopThreadTerminals(th.ID)

	cfg := effectiveProjectConfig(proj)
	var settleScripts []model.ProjectScript
	for _, sc := range cfg.Scripts {
		if sc.RunOnSettle && strings.TrimSpace(sc.Command) != "" {
			settleScripts = append(settleScripts, sc)
		}
	}
	if len(settleScripts) > 0 {
		if info, err := os.Stat(th.WorktreePath); err == nil && info.IsDir() {
			s.settleScriptMu.Lock()
			for _, sc := range settleScripts {
				runHookScript(settleScriptTimeout, th.WorktreePath, sc, "settle", th.ID)
			}
			s.settleScriptMu.Unlock()
		}
	}

	if !cfg.AutoCleanupWorktreeOnSettle {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), worktreeCleanupTimeout)
	defer cancel()
	entry := s.cleanupThreadWorktreeSafe(ctx, proj, th)
	if entry.Status == worktreeCleanupError {
		log.Printf("morph config: worktree cleanup failed for thread %s (%s): %s", th.ID, entry.WorktreePath, entry.Reason)
	}
}

// cleanupThreadWorktreeSafe removes a thread's worktree only when it is not the
// main checkout, not in use, not shared, and has no uncommitted changes or
// commits no branch, tag or remote branch has. A side chat shares its parent's
// worktree but is never archived or settled itself, so it holds the worktree
// only while its parent does: one whose parent is this thread or is put away
// does not count as sharing, and its worktree path is cleared along with this
// thread's. The removed worktree is recorded on those threads, so they get it
// back (see ensureThreadWorktree). Callers hold the worktree's lock
// (lockWorktreePath).
func (s *Server) cleanupThreadWorktreeSafe(ctx context.Context, proj model.Project, th model.Thread) model.WorktreeCleanupEntry {
	entry := model.WorktreeCleanupEntry{
		ThreadID:     th.ID,
		WorktreePath: th.WorktreePath,
		Branch:       th.Branch,
	}
	skip := func(status, reason string) model.WorktreeCleanupEntry {
		entry.Status = status
		entry.Reason = reason
		return entry
	}

	wt := strings.TrimSpace(th.WorktreePath)
	if wt == "" {
		return skip(worktreeCleanupSkippedMain, "no_worktree")
	}
	if filepath.Clean(wt) == filepath.Clean(strings.TrimSpace(proj.WorkspacePath)) ||
		resolvedCleanPath(wt) == resolvedCleanPath(proj.WorkspacePath) {
		return skip(worktreeCleanupSkippedMain, "main_workspace")
	}
	if th.Status == "running" || s.isTurnActive(th.ID) {
		return skip(worktreeCleanupSkippedRunning, "thread_running")
	}

	cleanWT := filepath.Clean(wt)
	sameWorktree := func(path string) bool {
		return strings.TrimSpace(path) != "" && filepath.Clean(strings.TrimSpace(path)) == cleanWT
	}
	var sideChats []string
	for _, other := range s.listMemberThreads(th.MemberID, proj.ID) {
		if other.ID == th.ID || other.ArchivedAt != "" || other.SettledAt != "" || !sameWorktree(other.WorktreePath) {
			continue
		}
		if other.IsHiddenChild() && s.sideChatParentRetired(other, th.ID) {
			if other.Status == "running" || s.isTurnActive(other.ID) {
				return skip(worktreeCleanupSkippedRunning, "side_chat_running:"+other.ID)
			}
			sideChats = append(sideChats, other.ID)
			continue
		}
		return skip(worktreeCleanupSkippedShared, "shared_with_thread:"+other.ID)
	}

	clearPath := func(retired model.RetiredWorktree) error {
		retired.RetiredAt = time.Now().UTC().Format(time.RFC3339)
		for _, id := range append([]string{th.ID}, sideChats...) {
			if _, err := s.store.MarkThread(id, func(t *model.Thread) {
				if sameWorktree(t.WorktreePath) {
					t.WorktreePath = ""
					rec := retired
					t.RetiredWorktree = &rec
				}
			}); err != nil {
				return err
			}
		}
		return nil
	}

	if _, err := os.Stat(wt); err != nil {
		if os.IsNotExist(err) {
			if err := clearPath(model.RetiredWorktree{Path: cleanWT, Branch: strings.TrimSpace(th.Branch)}); err != nil {
				return skip(worktreeCleanupError, "store_update_failed: "+err.Error())
			}
			return skip(worktreeCleanupCleaned, "worktree_already_absent")
		}
		return skip(worktreeCleanupError, "stat_failed: "+err.Error())
	}

	st, err := gitops.Status(ctx, wt)
	if err != nil {
		return skip(worktreeCleanupError, "git_status_failed: "+err.Error())
	}
	if len(st.Files) > 0 {
		return skip(worktreeCleanupSkippedDirty, "uncommitted_changes")
	}
	branch, head, err := gitops.WorktreeState(ctx, wt)
	if err != nil {
		return skip(worktreeCleanupError, "git_head_failed: "+err.Error())
	}
	if branch == "" {
		// A detached HEAD's commits that no ref has would be lost with the worktree.
		referenced, err := gitops.CommitReferenced(ctx, wt, head)
		if err != nil {
			return skip(worktreeCleanupError, "git_refs_failed: "+err.Error())
		}
		if !referenced {
			return skip(worktreeCleanupSkippedDirty, "unreferenced_commits")
		}
	}

	if s.previews != nil {
		s.previews.stopForWorkDir(wt)
	}
	if err := gitops.RemoveWorktree(ctx, proj.WorkspacePath, wt, th.Branch, false, false); err != nil {
		return skip(worktreeCleanupError, "remove_failed: "+err.Error())
	}
	if err := clearPath(model.RetiredWorktree{Path: cleanWT, Branch: branch, Head: head}); err != nil {
		return skip(worktreeCleanupError, "store_update_failed: "+err.Error())
	}
	return skip(worktreeCleanupCleaned, "removed")
}

// GET /projects/{id}/config
func (s *Server) handleGetProjectConfig(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "project not found"})
		return
	}
	writeJSON(w, http.StatusOK, effectiveProjectConfig(proj))
}

type updateProjectConfigRequest struct {
	AutoCleanupWorktreeOnSettle *bool   `json:"autoCleanupWorktreeOnSettle"`
	DefaultThreadEnvMode        *string `json:"defaultThreadEnvMode"`
}

// PATCH /projects/{id}/config
func (s *Server) handleUpdateProjectConfig(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "project not found"})
		return
	}
	var req updateProjectConfigRequest
	if err := json.NewDecoder(io.LimitReader(r.Body, maxProjectConfigBodySize)).Decode(&req); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]string{"error": "invalid JSON body"})
		return
	}
	var mode string
	if req.DefaultThreadEnvMode != nil {
		mode = strings.TrimSpace(*req.DefaultThreadEnvMode)
		if !morphConfigEnvModes[mode] {
			writeJSON(w, http.StatusBadRequest, map[string]string{"error": fmt.Sprintf("invalid defaultThreadEnvMode %q", mode)})
			return
		}
	}
	updated, err := s.store.UpdateProject(proj.ID, func(p *model.Project) {
		if req.AutoCleanupWorktreeOnSettle != nil {
			v := *req.AutoCleanupWorktreeOnSettle
			p.AutoCleanupWorktreeOnSettle = &v
		}
		if req.DefaultThreadEnvMode != nil {
			p.DefaultThreadEnvMode = mode
		}
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]string{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"project": updated,
		"config":  effectiveProjectConfig(updated),
	})
}

// POST /projects/{id}/worktrees/cleanup
func (s *Server) handleCleanupProjectWorktrees(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]string{"error": "project not found"})
		return
	}
	result := model.WorktreeCleanupResult{
		Cleaned: []model.WorktreeCleanupEntry{},
		Skipped: []model.WorktreeCleanupEntry{},
	}
	for _, th := range s.listMemberThreads(memberFromReq(r), proj.ID) {
		if th.ArchivedAt == "" && th.SettledAt == "" {
			continue
		}
		if strings.TrimSpace(th.WorktreePath) == "" {
			continue
		}
		ctx, cancel := context.WithTimeout(r.Context(), worktreeCleanupTimeout)
		unlock := s.lockWorktreePath(th.WorktreePath)
		// The thread may have been brought back, or its worktree cleaned up, while this waited for the lock.
		fresh, err := s.store.GetThread(th.ID)
		if err != nil || (fresh.ArchivedAt == "" && fresh.SettledAt == "") ||
			filepath.Clean(strings.TrimSpace(fresh.WorktreePath)) != filepath.Clean(strings.TrimSpace(th.WorktreePath)) {
			unlock()
			cancel()
			continue
		}
		entry := s.cleanupThreadWorktreeSafe(ctx, proj, fresh)
		unlock()
		cancel()
		if entry.Status == worktreeCleanupCleaned {
			result.Cleaned = append(result.Cleaned, entry)
		} else {
			result.Skipped = append(result.Skipped, entry)
		}
	}

	var git *model.GitStatus
	ctx, cancel := context.WithTimeout(r.Context(), worktreeCleanupTimeout)
	defer cancel()
	if st, err := gitops.Status(ctx, proj.WorkspacePath); err == nil {
		git = st
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"cleaned": result.Cleaned,
		"skipped": result.Skipped,
		"git":     git,
	})
}
