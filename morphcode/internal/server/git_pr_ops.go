package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// registerExtendedWorkspaceRoutes adds the git remote, pull request, commit history, code review and worktree routes,
// the workspace tree, skills, harness config, project scripts and export routes, and the CLI session routes.
func (s *Server) registerExtendedWorkspaceRoutes() {
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/push", s.auth(s.handleGitPush))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/pull", s.auth(s.handleGitPull))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/fetch", s.auth(s.handleGitFetch))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/stash", s.auth(s.handleGitStash))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/branch-diff", s.auth(s.handleGitBranchDiff))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/commit-message", s.auth(s.handleGitCommitMessage))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/pr", s.auth(s.handleGitPRStatus))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/prs", s.auth(s.handleGitPRList))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/pr/create", s.auth(s.handleGitPRCreate))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/pr/merge", s.auth(s.handleGitPRMerge))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/worktree/remove", s.auth(s.handleGitWorktreeRemove))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/worktree/apply", s.auth(s.handleGitWorktreeApply))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/pr/details", s.auth(s.handleGitPRDetails))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/pr/ci-logs", s.auth(s.handleGitPRCILogs))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/pr/reply", s.auth(s.handleGitPRReply))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/log", s.auth(s.handleGitLog))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/commit-diff", s.auth(s.handleGitCommitDiff))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/review", s.auth(s.handleGitReview))

	s.mux.HandleFunc("GET /v1/code/projects/{id}/tree", s.auth(s.handleWorkspaceTree))
	s.mux.HandleFunc("GET /v1/code/skills", s.auth(s.handleListSkills))
	s.mux.HandleFunc("PUT /v1/code/skills/sync", s.auth(s.handleSyncAccountSkills))
	s.mux.HandleFunc("GET /v1/code/skills/{slug}", s.auth(s.handleGetSkill))
	s.mux.HandleFunc("PUT /v1/code/skills/{slug}", s.auth(s.handlePutSkill))
	s.mux.HandleFunc("PATCH /v1/code/skills/{slug}", s.auth(s.handlePatchSkill))
	s.mux.HandleFunc("DELETE /v1/code/skills/{slug}", s.auth(s.handleDeleteSkill))
	s.mux.HandleFunc("GET /v1/code/harness/config", s.auth(s.handleGetHarnessConfig))
	s.mux.HandleFunc("PUT /v1/code/harness/config", s.auth(s.handlePutHarnessConfig))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/scripts", s.auth(s.handleListProjectScripts))
	s.mux.HandleFunc("PUT /v1/code/projects/{id}/scripts", s.auth(s.handlePutProjectScripts))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/scripts/{scriptId}/run", s.auth(s.handleRunProjectScript))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/config", s.auth(s.handleGetProjectConfig))
	s.mux.HandleFunc("PATCH /v1/code/projects/{id}/config", s.auth(s.handleUpdateProjectConfig))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/worktrees/cleanup", s.auth(s.handleCleanupProjectWorktrees))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/export", s.auth(s.handleExportThread))
	// The CLI session routes register here, so server.go must not register them a second time.
	s.registerCLISessionRoutes()
}

// gitTarget is the project a git request names, the thread it names if any, and the folder it works in: the
// thread's worktree when it has one, else the project's workspace.
type gitTarget struct {
	project model.Project
	thread  *model.Thread
	workDir string
}

// resolveGitTarget reads the request's project and its thread, from threadID or the threadId query parameter. It
// answers 404 itself for another member's project, or a thread that is not the member's or not in the project.
func (s *Server) resolveGitTarget(w http.ResponseWriter, r *http.Request, threadID string) (gitTarget, bool) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return gitTarget{}, false
	}
	target := gitTarget{project: proj, workDir: proj.WorkspacePath}
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		threadID = strings.TrimSpace(r.URL.Query().Get("threadId"))
	}
	if threadID == "" {
		return target, true
	}
	th, ok := s.memberThread(r, threadID)
	if !ok || th.ProjectID != proj.ID {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return gitTarget{}, false
	}
	target.thread = &th
	if strings.TrimSpace(th.WorktreePath) != "" {
		target.workDir = th.WorktreePath
	}
	return target, true
}

// baseBranch is the branch a comparison or pull request starts from: the request's, the thread's, or empty for the
// repository's default branch.
func (t gitTarget) baseBranch(requested string) string {
	if b := strings.TrimSpace(requested); b != "" {
		return b
	}
	if t.thread != nil {
		return strings.TrimSpace(t.thread.BaseBranch)
	}
	return ""
}

// decodeOptionalJSON reads a JSON body into v and accepts an empty body. It answers 400 itself for malformed JSON.
func decodeOptionalJSON(w http.ResponseWriter, r *http.Request, v any) bool {
	if err := json.NewDecoder(r.Body).Decode(v); err != nil && !errors.Is(err, io.EOF) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return false
	}
	return true
}

// writeGitResult answers a git command with its output and the folder's status, or with its error and output.
func writeGitResult(w http.ResponseWriter, r *http.Request, workDir, output string, err error, extra map[string]any) {
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "output": output})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	resp := map[string]any{"ok": true, "output": output, "git": status}
	for k, v := range extra {
		resp[k] = v
	}
	writeJSON(w, http.StatusOK, resp)
}

// pushThreadBranch pushes the target's branch to origin.
func (s *Server) pushThreadBranch(r *http.Request, target gitTarget, remote, branch string, setUpstream, forceWithLease bool) (string, error) {
	return gitops.Push(r.Context(), target.workDir, remote, branch, setUpstream, forceWithLease)
}

const (
	prCacheTTL        = 15 * time.Second
	maxPRCacheEntries = 256
)

type prCacheKey struct {
	kind    string // "pr" or "pr_details"
	workDir string
	branch  string
	number  int
}

type prCacheEntry struct {
	workDir       string
	available     bool
	pr            *model.GitPullRequest
	ghUnavailable bool
	body          []byte
	etag          string
	expiresAt     time.Time
}

type prResponseCache struct {
	mu      sync.RWMutex
	entries map[prCacheKey]prCacheEntry
}

func newPRResponseCache() *prResponseCache {
	return &prResponseCache{entries: make(map[prCacheKey]prCacheEntry)}
}

func (c *prResponseCache) get(key prCacheKey) (prCacheEntry, bool) {
	if c == nil {
		return prCacheEntry{}, false
	}
	now := time.Now()
	c.mu.RLock()
	e, ok := c.entries[key]
	c.mu.RUnlock()
	if !ok || !now.Before(e.expiresAt) {
		return prCacheEntry{}, false
	}
	return e, true
}

func (c *prResponseCache) put(key prCacheKey, entry prCacheEntry) {
	if c == nil {
		return
	}
	now := time.Now()
	entry.workDir = key.workDir
	entry.expiresAt = now.Add(prCacheTTL)
	c.mu.Lock()
	if len(c.entries) >= maxPRCacheEntries {
		for k, v := range c.entries {
			if !now.Before(v.expiresAt) {
				delete(c.entries, k)
			}
		}
		if len(c.entries) >= maxPRCacheEntries {
			clear(c.entries)
		}
	}
	c.entries[key] = entry
	c.mu.Unlock()
}

func (c *prResponseCache) invalidateWorkDir(workDir string) {
	if c == nil {
		return
	}
	clean := filepath.Clean(strings.TrimSpace(workDir))
	if clean == "" {
		return
	}
	c.mu.Lock()
	for k, v := range c.entries {
		if v.workDir == clean {
			delete(c.entries, k)
		}
	}
	c.mu.Unlock()
}

func (s *Server) invalidatePRCache(workDir string) {
	if s != nil && s.prCache != nil {
		s.prCache.invalidateWorkDir(workDir)
	}
}

func weakPayloadETag(prefix string, body []byte) string {
	sum := sha256.Sum256(body)
	return `W/"` + prefix + `-` + hex.EncodeToString(sum[:8]) + `"`
}

func writeCachedJSONWithETag(w http.ResponseWriter, r *http.Request, etag string, body []byte) {
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(body)
}

func (s *Server) handleGitPush(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		Remote   string `json:"remote"`
		Branch   string `json:"branch"`
		// SetUpstream defaults to true, so the first push of a branch tracks it.
		SetUpstream    *bool `json:"setUpstream"`
		ForceWithLease bool  `json:"forceWithLease"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	setUpstream := body.SetUpstream == nil || *body.SetUpstream
	out, err := s.pushThreadBranch(r, target, body.Remote, body.Branch, setUpstream, body.ForceWithLease)
	if err == nil {
		s.invalidatePRCache(target.workDir)
	}
	writeGitResult(w, r, target.workDir, out, err, nil)
}

func (s *Server) handleGitPull(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		Rebase   bool   `json:"rebase"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	out, err := gitops.Pull(r.Context(), target.workDir, body.Rebase)
	if err == nil {
		s.invalidatePRCache(target.workDir)
	}
	writeGitResult(w, r, target.workDir, out, err, nil)
}

func (s *Server) handleGitFetch(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	out, err := gitops.Fetch(r.Context(), target.workDir)
	writeGitResult(w, r, target.workDir, out, err, nil)
}

func (s *Server) handleGitStash(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		// Action is push (the default), pop or list.
		Action           string `json:"action"`
		Message          string `json:"message"`
		IncludeUntracked bool   `json:"includeUntracked"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	var out string
	var err error
	switch strings.TrimSpace(body.Action) {
	case "", "push":
		out, err = gitops.StashPush(r.Context(), target.workDir, body.Message, body.IncludeUntracked)
	case "pop":
		out, err = gitops.StashPop(r.Context(), target.workDir)
	case "list":
	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported_stash_action"})
		return
	}
	stashes, listErr := gitops.StashList(r.Context(), target.workDir)
	if err == nil {
		err = listErr
	}
	writeGitResult(w, r, target.workDir, out, err, map[string]any{"stashes": stashes})
}

func (s *Server) handleGitBranchDiff(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	workDir, err := resolveRepoWorkDir(target.project, target.thread, target.workDir, r.URL.Query().Get("repo"))
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "repo_not_found"})
		return
	}
	diff, err := gitops.BranchDiff(r.Context(), workDir, target.baseBranch(r.URL.Query().Get("base")))
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"diff": diff})
}

func (s *Server) handleGitCommitMessage(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID   string `json:"threadId"`
		StagedOnly bool   `json:"stagedOnly"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	msg, err := gitops.GenerateCommitMessage(r.Context(), target.workDir, body.StagedOnly)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"message": msg})
}

func (s *Server) handleGitPRStatus(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	if isMorphRelayOrigin(r.Context(), target.workDir) {
		resp := map[string]any{
			"available": false,
			"relay":     true,
			"reason":    "origin_is_morph_git_relay",
		}
		if target.thread != nil && len(target.thread.LinkedPRs) > 0 {
			resp["linkedPrs"] = target.thread.LinkedPRs
		}
		writeJSONWithETag(w, r, http.StatusOK, resp)
		return
	}
	cleanDir := filepath.Clean(strings.TrimSpace(target.workDir))
	branch := gitops.FastCurrentBranch(r.Context(), cleanDir)
	cacheKey := prCacheKey{kind: "pr", workDir: cleanDir, branch: branch}
	if cached, hit := s.prCache.get(cacheKey); hit {
		if cached.ghUnavailable {
			resp := map[string]any{"available": false, "reason": "gh_unavailable"}
			if target.thread != nil && len(target.thread.LinkedPRs) > 0 {
				resp["linkedPrs"] = target.thread.LinkedPRs
			}
			writeJSONWithETag(w, r, http.StatusOK, resp)
			return
		}
		writeCachedJSONWithETag(w, r, cached.etag, cached.body)
		return
	}
	available, pr, err := gitops.PRStatus(r.Context(), target.workDir)
	if err != nil {
		if errors.Is(err, gitops.ErrGHUnavailable) {
			s.prCache.put(cacheKey, prCacheEntry{ghUnavailable: true})
			resp := map[string]any{"available": false, "reason": "gh_unavailable"}
			if target.thread != nil && len(target.thread.LinkedPRs) > 0 {
				resp["linkedPrs"] = target.thread.LinkedPRs
			}
			writeJSONWithETag(w, r, http.StatusOK, resp)
			return
		}
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "available": available})
		return
	}
	body, mErr := json.Marshal(map[string]any{"available": available, "pr": pr})
	if mErr != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "marshal_failed"})
		return
	}
	etag := weakPayloadETag("pr", body)
	s.prCache.put(cacheKey, prCacheEntry{
		available: available,
		pr:        pr,
		body:      body,
		etag:      etag,
	})
	writeCachedJSONWithETag(w, r, etag, body)
}

func (s *Server) handleGitPRCreate(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		Title    string `json:"title"`
		Body     string `json:"body"`
		Base     string `json:"base"`
		Draft    bool   `json:"draft"`
		// Push pushes the branch to origin before opening the pull request.
		Push bool `json:"push"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	if body.Push {
		if out, err := s.pushThreadBranch(r, target, "", "", true, false); err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "output": out})
			return
		}
	}
	if isMorphRelayOrigin(r.Context(), target.workDir) {
		writeJSON(w, http.StatusOK, map[string]any{
			"available": false,
			"relay":     true,
			"error":     "gh_relay_unsupported",
			"message": i18n.T(r.Context(),
				"origin이 Morph git relay URL이라 gh CLI로 직접 PR을 열 수 없습니다. GitHub 플러그인을 통해 PR을 생성해 주세요.",
				"origin uses a Morph git relay URL, so gh CLI cannot open a PR directly. Please create the PR via the GitHub plugin.",
			),
		})
		return
	}
	base := target.baseBranch(body.Base)
	if base == "" {
		base = gitops.DefaultBranch(r.Context(), target.workDir)
	}
	pr, err := gitops.CreatePR(r.Context(), target.workDir, body.Title, body.Body, base, body.Draft)
	if err != nil {
		if errors.Is(err, gitops.ErrGHUnavailable) {
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{"available": false, "error": "gh_unavailable", "message": err.Error()})
			return
		}
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.invalidatePRCache(target.workDir)
	if target.thread != nil && pr != nil {
		repo, num := parsePRRef(pr.URL, "", pr.Number)
		_, _ = s.store.MarkThread(target.thread.ID, func(t *model.Thread) {
			for _, existing := range t.LinkedPRs {
				if samePRRef(existing, pr.URL, repo, num) {
					return
				}
			}
			t.LinkedPRs = append(t.LinkedPRs, model.ThreadLinkedPR{
				Number: num,
				Repo:   repo,
				URL:    pr.URL,
				Title:  pr.Title,
				State:  strings.ToLower(firstNonEmpty(pr.State, "open")),
			})
		})
	}
	writeJSON(w, http.StatusCreated, map[string]any{"pr": pr})
}

func (s *Server) handleGitPRMerge(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		// Number is the pull request to merge; 0 merges the branch's pull request.
		Number       int    `json:"number"`
		Method       string `json:"method"`
		DeleteBranch bool   `json:"deleteBranch"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	if isMorphRelayOrigin(r.Context(), target.workDir) {
		writeJSON(w, http.StatusOK, map[string]any{
			"available": false,
			"relay":     true,
			"error":     "gh_relay_unsupported",
			"message": i18n.T(r.Context(),
				"origin이 Morph git relay URL이라 gh CLI로 직접 머지할 수 없습니다. GitHub 플러그인을 통해 머지해 주세요.",
				"origin uses a Morph git relay URL, so gh CLI cannot merge directly. Please merge via the GitHub plugin.",
			),
		})
		return
	}
	out, pr, err := gitops.MergePR(r.Context(), target.workDir, body.Number, body.Method, body.DeleteBranch)
	if err != nil {
		if errors.Is(err, gitops.ErrGHUnavailable) {
			writeJSON(w, http.StatusServiceUnavailable, map[string]any{"available": false, "error": "gh_unavailable", "message": err.Error()})
			return
		}
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error(), "output": out})
		return
	}
	s.invalidatePRCache(target.workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "output": out, "pr": pr})
}

// worktreeOf is the worktree a remove or apply request names: the request's path, else the thread's worktree.
func worktreeOf(target gitTarget, requested string) string {
	if p := strings.TrimSpace(requested); p != "" {
		return p
	}
	if target.thread != nil {
		return strings.TrimSpace(target.thread.WorktreePath)
	}
	return ""
}

func (s *Server) handleGitWorktreeRemove(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID     string `json:"threadId"`
		WorktreePath string `json:"worktreePath"`
		Branch       string `json:"branch"`
		DeleteBranch bool   `json:"deleteBranch"`
		Force        bool   `json:"force"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	wtPath := worktreeOf(target, body.WorktreePath)
	if wtPath == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worktree_required"})
		return
	}
	if err := gitops.RemoveWorktree(r.Context(), target.project.WorkspacePath, wtPath, body.Branch, body.DeleteBranch, body.Force); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	resp := map[string]any{"ok": true, "worktreePath": wtPath}
	// The thread that worked in the removed worktree is put away, since its folder is gone.
	if target.thread != nil && pathWithinRoot(target.thread.WorktreePath, wtPath) {
		archived, err := s.store.MarkThread(target.thread.ID, func(t *model.Thread) {
			if t.ArchivedAt == "" {
				t.ArchivedAt = time.Now().UTC().Format(time.RFC3339)
			}
		})
		if err == nil {
			resp["thread"] = archived
		}
	}
	status, _ := gitops.Status(r.Context(), target.project.WorkspacePath)
	resp["git"] = status
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handleGitWorktreeApply(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID     string `json:"threadId"`
		WorktreePath string `json:"worktreePath"`
		TargetBranch string `json:"targetBranch"`
		// Mode is merge (the default), squash or patch.
		Mode string `json:"mode"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	wtPath := worktreeOf(target, body.WorktreePath)
	if wtPath == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worktree_required"})
		return
	}
	out, err := gitops.ApplyWorktreeToMain(r.Context(), target.project.WorkspacePath, wtPath, body.TargetBranch, body.Mode)
	if err == nil {
		s.invalidatePRCache(target.project.WorkspacePath)
	}
	writeGitResult(w, r, target.project.WorkspacePath, out, err, nil)
}

// queryInt reads an optional whole-number query parameter; empty is 0. It answers 400 itself for anything else.
func queryInt(w http.ResponseWriter, r *http.Request, key string) (int, bool) {
	raw := strings.TrimSpace(r.URL.Query().Get(key))
	if raw == "" {
		return 0, true
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n < 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_" + strings.ToLower(key)})
		return 0, false
	}
	return n, true
}

// writePRError answers a pull request call's failure with a code a client can act on and gh's message.
func writePRError(w http.ResponseWriter, err error) {
	status, code := http.StatusBadGateway, "gh_failed"
	switch {
	case errors.Is(err, gitops.ErrGHUnavailable):
		status, code = http.StatusServiceUnavailable, "gh_unavailable"
	case errors.Is(err, gitops.ErrNoPullRequest):
		status, code = http.StatusNotFound, "pr_not_found"
	case errors.Is(err, gitops.ErrNoFailingCheck):
		status, code = http.StatusNotFound, "no_failing_check"
	case errors.Is(err, gitops.ErrCheckNotFound):
		status, code = http.StatusNotFound, "check_not_found"
	case errors.Is(err, gitops.ErrCheckHasNoRun):
		status, code = http.StatusUnprocessableEntity, "check_has_no_run"
	}
	writeJSON(w, status, map[string]any{"error": code, "message": err.Error()})
}

// handleGitPRDetails answers the pull request's details with available set, as /git/pr does: available is false
// when gh cannot be used, and pr is missing when the branch or number has no pull request.
func (s *Server) handleGitPRDetails(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	number, ok := queryInt(w, r, "number")
	if !ok {
		return
	}
	cleanDir := filepath.Clean(strings.TrimSpace(target.workDir))
	branch := gitops.FastCurrentBranch(r.Context(), cleanDir)
	cacheKey := prCacheKey{kind: "pr_details", workDir: cleanDir, branch: branch, number: number}
	if cached, hit := s.prCache.get(cacheKey); hit {
		writeCachedJSONWithETag(w, r, cached.etag, cached.body)
		return
	}
	details, err := gitops.PRDetails(r.Context(), target.workDir, number)
	var payload map[string]any
	switch {
	case errors.Is(err, gitops.ErrGHUnavailable):
		payload = map[string]any{"available": false}
	case errors.Is(err, gitops.ErrNoPullRequest):
		payload = map[string]any{"available": true}
	case err != nil:
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "available": true})
		return
	default:
		payload = map[string]any{
			"available":     true,
			"pr":            details.PR,
			"body":          details.Body,
			"reviewThreads": details.ReviewThreads,
			"issueComments": details.IssueComments,
		}
	}
	body, mErr := json.Marshal(payload)
	if mErr != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "marshal_failed"})
		return
	}
	etag := weakPayloadETag("prd", body)
	s.prCache.put(cacheKey, prCacheEntry{
		body: body,
		etag: etag,
	})
	writeCachedJSONWithETag(w, r, etag, body)
}

func (s *Server) handleGitPRCILogs(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	number, ok := queryInt(w, r, "number")
	if !ok {
		return
	}
	tailLines, ok := queryInt(w, r, "tailLines")
	if !ok {
		return
	}
	logs, err := gitops.PRCILogs(r.Context(), target.workDir, number, r.URL.Query().Get("check"), tailLines)
	if err != nil {
		writePRError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, logs)
}

func (s *Server) handleGitPRReply(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID string `json:"threadId"`
		// Number is the pull request to comment on; 0 is the branch's pull request.
		Number         int    `json:"number"`
		ReviewThreadID string `json:"reviewThreadId"`
		Body           string `json:"body"`
		Resolve        bool   `json:"resolve"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	if strings.TrimSpace(body.ReviewThreadID) == "" && strings.TrimSpace(body.Body) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "body_required"})
		return
	}
	if strings.TrimSpace(body.ReviewThreadID) != "" && strings.TrimSpace(body.Body) == "" && !body.Resolve {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "body_or_resolve_required"})
		return
	}
	if err := gitops.PRReply(r.Context(), target.workDir, body.Number, body.ReviewThreadID, body.Body, body.Resolve); err != nil {
		writePRError(w, err)
		return
	}
	s.invalidatePRCache(target.workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleGitLog(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	limit, ok := queryInt(w, r, "limit")
	if !ok {
		return
	}
	commits, err := gitops.LogCommits(r.Context(), target.workDir, limit)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"commits": commits})
}

func (s *Server) handleGitCommitDiff(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	sha := strings.TrimSpace(r.URL.Query().Get("sha"))
	if sha == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "sha_required"})
		return
	}
	diff, err := gitops.CommitDiff(r.Context(), target.workDir, sha)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, diff)
}

// handleGitReview reviews the working tree's uncommitted changes, or the branch against its base, and always answers
// with file:line findings: a model's review when one runs and answers well, else the built-in diff checks.
func (s *Server) handleGitReview(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ThreadID   string `json:"threadId"`
		Scope      string `json:"scope"`
		BaseBranch string `json:"baseBranch"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	target, ok := s.resolveGitTarget(w, r, body.ThreadID)
	if !ok {
		return
	}
	scope := strings.TrimSpace(body.Scope)
	if scope == "" {
		scope = reviewScopeWorking
	}
	var diff string
	switch scope {
	case reviewScopeWorking:
		d, err := gitops.WorkingDiff(r.Context(), target.workDir)
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		diff = d
	case reviewScopeBranch:
		d, err := gitops.BranchDiff(r.Context(), target.workDir, target.baseBranch(body.BaseBranch))
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		diff = d.Diff
	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported_review_scope"})
		return
	}
	threadID := ""
	if target.thread != nil {
		threadID = target.thread.ID
	}
	resp := s.reviewDiff(r.Context(), reviewLLMRequest{
		MemberID: memberFromReq(r),
		ThreadID: threadID,
		Scope:    scope,
		Diff:     diff,
	})
	s.invalidatePRCache(target.workDir)
	writeJSON(w, http.StatusOK, resp)
}

const (
	reviewScopeWorking = "working"
	reviewScopeBranch  = "branch"
	// staticReviewModel names the built-in diff checks in a review response.
	staticReviewModel = "morph-static-review"
	// llmReviewModel is the Claude model the model review pass asks for, and llmReviewModelName how a response names it.
	llmReviewModel     = "sonnet"
	llmReviewModelName = "claude/sonnet"
	// llmReviewTimeout bounds the model review pass.
	llmReviewTimeout = 120 * time.Second
	// maxLLMReviewDiffBytes caps the diff the model reads.
	maxLLMReviewDiffBytes = 120 * 1024
	// maxReviewFindings caps the findings one review returns, and maxFindingsPerRule those one check reports per file.
	maxReviewFindings  = 100
	maxFindingsPerRule = 5
	// largeFileEditLines is how many changed lines in one file make the review call the edit too large to review well.
	largeFileEditLines = 400
	// untestedSourceLines is how many added source lines without a test change make the review ask for tests.
	untestedSourceLines = 20
)

// reviewLLMRequest is a diff to review and who asks for it.
type reviewLLMRequest struct {
	MemberID string
	ThreadID string
	Scope    string
	Diff     string
}

// errReviewLLMUnavailable means no model can review right now, so the built-in checks answer alone.
var errReviewLLMUnavailable = errors.New("no healthy Claude account or claude CLI for a model review")

// reviewLLM runs the model review pass and returns the model's raw answer and the model's name. Tests replace it.
var reviewLLM = func(ctx context.Context, s *Server, req reviewLLMRequest) (string, string, error) {
	return s.claudeReview(ctx, req)
}

// reviewClaudeBinary is the Claude Code CLI the model review pass runs.
var reviewClaudeBinary = "claude"

const reviewSystemPromptKO = `You review a code diff as a senior engineer. Report only real problems in the added or changed lines:
bugs, security issues, data loss, race conditions, broken error handling, missing validation, leftover debug code and
missing tests for risky logic. Skip style nits and praise.
Reply with a JSON array only, no prose and no markdown fence. Each item:
{"severity": "critical|high|medium|low", "file": "<path exactly as in the diff header b/...>", "line": <line number in the new file>,
"title": "<short Korean noun phrase>", "detail": "<one or two Korean sentences on the problem>", "suggestion": "<one Korean sentence on the fix>"}
Reply [] when the diff has no real problem.`

const reviewSystemPromptEN = `You review a code diff as a senior engineer. Report only real problems in the added or changed lines:
bugs, security issues, data loss, race conditions, broken error handling, missing validation, leftover debug code and
missing tests for risky logic. Skip style nits and praise.
Reply with a JSON array only, no prose and no markdown fence. Each item:
{"severity": "critical|high|medium|low", "file": "<path exactly as in the diff header b/...>", "line": <line number in the new file>,
"title": "<short English noun phrase>", "detail": "<one or two English sentences on the problem>", "suggestion": "<one English sentence on the fix>"}
Reply [] when the diff has no real problem.`

// hasHealthyAccount reports whether the provider has a local CLI or configured API key.
func (s *Server) hasHealthyAccount(provider model.Provider, _ string) bool {
	if s.providers != nil && s.providers.APIKey(provider) != "" {
		return true
	}
	return harness.DetectNativeCLIAvailability()[string(provider)]
}

// claudeReview asks Claude Code for a review of the diff, using the user's local claude CLI or ANTHROPIC_API_KEY.
func (s *Server) claudeReview(ctx context.Context, req reviewLLMRequest) (string, string, error) {
	if !s.hasHealthyAccount(model.ProviderClaude, req.MemberID) {
		return "", "", errReviewLLMUnavailable
	}
	bin, err := exec.LookPath(reviewClaudeBinary)
	if err != nil {
		return "", "", errReviewLLMUnavailable
	}
	// An empty folder keeps any project's instructions and files out of the review call.
	workDir, err := os.MkdirTemp("", "morph-review-")
	if err != nil {
		return "", "", err
	}
	defer os.RemoveAll(workDir)
	diff := req.Diff
	if len(diff) > maxLLMReviewDiffBytes {
		diff = diff[:maxLLMReviewDiffBytes]
		if i := strings.LastIndexByte(diff, '\n'); i > 0 {
			diff = diff[:i]
		}
	}
	ctx, cancel := context.WithTimeout(ctx, llmReviewTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin,
		"-p",
		"--model", llmReviewModel,
		"--system-prompt", i18n.T(ctx, reviewSystemPromptKO, reviewSystemPromptEN),
		"--tools", "",
		"--strict-mcp-config",
		"--setting-sources", "",
		"--no-session-persistence",
		"--output-format", "text",
	)
	cmd.WaitDelay = 300 * time.Millisecond
	cmd.Dir = workDir
	cmd.Stdin = strings.NewReader("Review this " + req.Scope + " diff:\n\n" + diff)
	threadID := req.ThreadID
	if threadID == "" {
		threadID = "code-review"
	}
	var apiKey string
	if s.providers != nil {
		apiKey = s.providers.APIKey(model.ProviderClaude)
	}
	cmd.Env = harness.BuildClaudeEnv(apiKey, req.MemberID, threadID, os.Environ())
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	out, err := cmd.Output()
	if err != nil {
		msg := strings.TrimSpace(stderr.String())
		if len(msg) > 512 {
			msg = msg[:512]
		}
		return "", "", fmt.Errorf("claude review: %w: %s", err, msg)
	}
	return string(out), llmReviewModelName, nil
}

// reviewDiff reviews a diff: the built-in checks always run, and a model's findings replace theirs when the model
// answers with a usable JSON array. Hardcoded secrets the checks find are kept either way.
func (s *Server) reviewDiff(ctx context.Context, req reviewLLMRequest) model.CodeReviewResponse {
	files := parseReviewDiff(req.Diff)
	resp := model.CodeReviewResponse{OK: true, Scope: req.Scope, Findings: []model.CodeReviewFinding{}, Model: staticReviewModel}
	if len(files) == 0 {
		resp.Summary = i18n.T(ctx, "검토할 변경이 없습니다.", "No changes to review.")
		return resp
	}
	static := staticReviewFindings(ctx, files)
	findings := static
	if raw, modelName, err := reviewLLM(ctx, s, req); err == nil {
		if llm, ok := parseLLMFindings(raw, files); ok {
			findings = mergeSecretFindings(llm, static)
			resp.Model = modelName
		} else {
			log.Printf("morphcode: code review: model answer was not a usable findings array, using built-in checks")
		}
	} else if !errors.Is(err, errReviewLLMUnavailable) {
		log.Printf("morphcode: code review: model pass failed, using built-in checks: %v", err)
	}
	sortFindings(findings)
	if len(findings) > maxReviewFindings {
		findings = findings[:maxReviewFindings]
	}
	resp.Findings = findings
	resp.Summary = reviewSummary(ctx, files, findings, strings.Contains(req.Diff, "[diff truncated"))
	return resp
}

// reviewDiffFile is one file of a unified diff, with its added lines numbered as in the new file.
type reviewDiffFile struct {
	path      string
	added     []reviewDiffLine
	additions int
	deletions int
	isNew     bool
	isDeleted bool
	binary    bool
}

type reviewDiffLine struct {
	line int
	text string
}

// parseReviewDiff splits a unified diff into files and numbers each added line by its line in the new file.
func parseReviewDiff(diff string) []*reviewDiffFile {
	var files []*reviewDiffFile
	var cur *reviewDiffFile
	newLine := 0
	inHunk := false
	for _, line := range strings.Split(diff, "\n") {
		switch {
		case strings.HasPrefix(line, "diff --git "):
			cur = &reviewDiffFile{}
			// "diff --git a/x b/x": the +++ header names the file exactly; this is the fallback for binary files.
			if i := strings.LastIndex(line, " b/"); i >= 0 {
				cur.path = line[i+3:]
			}
			files = append(files, cur)
			inHunk = false
		case cur == nil:
		case !inHunk && strings.HasPrefix(line, "new file mode"):
			cur.isNew = true
		case !inHunk && strings.HasPrefix(line, "deleted file mode"):
			cur.isDeleted = true
		case !inHunk && strings.HasPrefix(line, "Binary files "):
			cur.binary = true
		case !inHunk && strings.HasPrefix(line, "--- "):
			if p := strings.TrimPrefix(line, "--- "); cur.path == "" && strings.HasPrefix(p, "a/") {
				cur.path = strings.TrimPrefix(p, "a/")
			}
		case !inHunk && strings.HasPrefix(line, "+++ "):
			if p := strings.TrimPrefix(line, "+++ "); strings.HasPrefix(p, "b/") {
				cur.path = strings.TrimPrefix(p, "b/")
			}
		case strings.HasPrefix(line, "@@"):
			inHunk = true
			newLine = hunkNewStart(line)
		case !inHunk:
		case strings.HasPrefix(line, "+"):
			cur.added = append(cur.added, reviewDiffLine{line: newLine, text: line[1:]})
			cur.additions++
			newLine++
		case strings.HasPrefix(line, "-"):
			cur.deletions++
		case strings.HasPrefix(line, " "):
			newLine++
		}
	}
	out := files[:0]
	for _, f := range files {
		if f.path != "" {
			out = append(out, f)
		}
	}
	return out
}

// hunkNewStart reads the new file's first line from a hunk header "@@ -a,b +c,d @@".
func hunkNewStart(header string) int {
	plus := strings.Index(header, " +")
	if plus < 0 {
		return 1
	}
	rest := header[plus+2:]
	end := strings.IndexAny(rest, ", @")
	if end >= 0 {
		rest = rest[:end]
	}
	n, err := strconv.Atoi(rest)
	if err != nil {
		return 1
	}
	return n
}

// reviewRule is one built-in check over added lines. exts limits it to files with those extensions; empty means
// every text file.
type reviewRule struct {
	id           string
	severity     string
	exts         []string
	skipTests    bool
	pattern      *regexp.Regexp
	title        string
	detail       string
	suggestion   string
	titleEN      string
	detailEN     string
	suggestionEN string
	// onCode checks the line with its string literals removed, so text inside quotes cannot trigger the check.
	onCode bool
}

var (
	jsExts     = []string{".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs", ".vue", ".svelte"}
	goExts     = []string{".go"}
	pyExts     = []string{".py"}
	swiftExts  = []string{".swift"}
	rustExts   = []string{".rs"}
	rubyExts   = []string{".rb"}
	sourceExts = map[string]bool{
		".go": true, ".js": true, ".jsx": true, ".ts": true, ".tsx": true, ".mjs": true, ".cjs": true, ".vue": true,
		".svelte": true, ".py": true, ".swift": true, ".rs": true, ".rb": true, ".java": true, ".kt": true, ".kts": true,
		".c": true, ".cc": true, ".cpp": true, ".h": true, ".hpp": true, ".m": true, ".mm": true, ".cs": true, ".php": true,
		".scala": true, ".dart": true,
	}
	// generatedFiles are lockfiles and generated code, where large edits are expected.
	generatedSuffixes = []string{
		"package-lock.json", "yarn.lock", "pnpm-lock.yaml", "go.sum", "Cargo.lock", "Podfile.lock", "Package.resolved",
		"poetry.lock", "Gemfile.lock", "composer.lock", ".min.js", ".min.css", ".pb.go", "_generated.go", ".generated.ts",
		".snap", ".svg",
	}
	// pythonExceptHeader is an except clause that ends its line, to pair with a pass on the next line.
	pythonExceptHeader = regexp.MustCompile(`^\s*except\b[^:]*:\s*$`)
	stringLiteral      = regexp.MustCompile(`"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|` + "`[^`]*`")
	// placeholderSecret marks values that only look like secrets: examples, templates and environment lookups.
	placeholderSecret = regexp.MustCompile(`(?i)example|dummy|changeme|placeholder|your[_-]|xxxx|\*\*\*\*|<[a-z_ -]+>|\$\{|\{\{|process\.env|os\.getenv|getenv\(|environ`)
)

// secretRules find credentials written into code. Their findings never echo the value.
var secretRules = []reviewRule{
	{id: "secret-private-key", severity: "critical", pattern: regexp.MustCompile(`-----BEGIN (?:RSA |EC |OPENSSH |DSA |PGP |ENCRYPTED )?PRIVATE KEY-----`)},
	{id: "secret-aws-key", severity: "critical", pattern: regexp.MustCompile(`\b(?:AKIA|ASIA)[0-9A-Z]{16}\b`)},
	{id: "secret-github-token", severity: "critical", pattern: regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{36,}\b|\bgithub_pat_[A-Za-z0-9_]{40,}\b`)},
	{id: "secret-api-key", severity: "critical", pattern: regexp.MustCompile(`\bsk-(?:ant-|proj-|live-)?[A-Za-z0-9_-]{24,}\b`)},
	{id: "secret-slack-token", severity: "critical", pattern: regexp.MustCompile(`\bxox[abposr]-[A-Za-z0-9-]{10,}\b`)},
	{id: "secret-google-key", severity: "critical", pattern: regexp.MustCompile(`\bAIza[0-9A-Za-z_-]{35}\b`)},
	{id: "secret-assignment", severity: "high", pattern: regexp.MustCompile(`(?i)\b(?:api[_-]?key|secret[_-]?key|client[_-]?secret|secret|token|auth[_-]?token|access[_-]?key|password|passwd|pwd)\b["']?\s*(?::=|=|:)\s*["']([^"'\s]{8,})["']`)},
}

// codeRules are the built-in checks besides secrets.
var codeRules = []reviewRule{
	{id: "debug-console", severity: "low", exts: jsExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\bconsole\.(?:log|debug|trace|dir)\s*\(|^\s*debugger\s*;?\s*$`),
		title: "디버그 출력 잔존", detail: "console 출력이나 debugger 문이 남아 있습니다.", suggestion: "디버그 코드를 지우거나 로거로 바꾸세요.",
		titleEN: "Leftover debug output", detailEN: "console output or a debugger statement remains.", suggestionEN: "Remove the debug code or replace it with a logger."},
	{id: "debug-go-print", severity: "low", exts: goExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\bfmt\.Print(?:ln|f)?\s*\(|^\s*println\s*\(`),
		title: "디버그 출력 잔존", detail: "fmt.Print 계열 출력이 표준 출력으로 나갑니다.", suggestion: "디버그용이면 지우고, 기록이 필요하면 log 패키지를 쓰세요.",
		titleEN: "Leftover debug output", detailEN: "fmt.Print output writes directly to stdout.", suggestionEN: "Remove it if used for debugging, or use the log package if logging is needed."},
	{id: "debug-python-print", severity: "low", exts: pyExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`^\s*print\s*\(|\bbreakpoint\s*\(\s*\)|\bpdb\.set_trace\s*\(`),
		title: "디버그 출력 잔존", detail: "print나 breakpoint 같은 디버그 코드가 남아 있습니다.", suggestion: "디버그 코드를 지우거나 logging으로 바꾸세요.",
		titleEN: "Leftover debug output", detailEN: "Debug statements such as print or breakpoint remain.", suggestionEN: "Remove the debug code or switch to the logging module."},
	{id: "debug-swift-print", severity: "low", exts: swiftExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`^\s*(?:print|debugPrint|dump)\s*\(`),
		title: "디버그 출력 잔존", detail: "print 계열 디버그 출력이 남아 있습니다.", suggestion: "지우거나 os.Logger로 바꾸세요.",
		titleEN: "Leftover debug output", detailEN: "Debug print output remains.", suggestionEN: "Remove it or replace it with os.Logger."},
	{id: "debug-rust-print", severity: "low", exts: rustExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\bdbg!\s*\(|^\s*println!\s*\(`),
		title: "디버그 출력 잔존", detail: "dbg!나 println! 디버그 출력이 남아 있습니다.", suggestion: "지우거나 log/tracing 매크로로 바꾸세요.",
		titleEN: "Leftover debug output", detailEN: "Debug output via dbg! or println! remains.", suggestionEN: "Remove it or switch to log/tracing macros."},
	{id: "debug-ruby", severity: "low", exts: rubyExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\bbinding\.pry\b|\bbyebug\b`),
		title: "디버거 호출 잔존", detail: "binding.pry나 byebug가 남아 있습니다.", suggestion: "디버거 호출을 지우세요.",
		titleEN: "Leftover debugger call", detailEN: "A binding.pry or byebug call remains.", suggestionEN: "Remove the debugger invocation."},
	{id: "todo-marker", severity: "low", pattern: regexp.MustCompile(`\b(?:TODO|FIXME|HACK|XXX)\b`),
		title: "미완료 표시", detail: "TODO, FIXME, HACK 같은 미완료 표시가 새로 추가됐습니다.", suggestion: "병합 전에 처리하거나 이슈로 옮기고 링크를 남기세요.",
		titleEN: "Unfinished marker", detailEN: "A new TODO, FIXME, or HACK marker was added.", suggestionEN: "Resolve it before merging, or move it to an issue and link it."},
	{id: "swallowed-error-go", severity: "medium", exts: goExts, onCode: true, pattern: regexp.MustCompile(`if\s+err\s*!=\s*nil\s*\{\s*\}`),
		title: "오류 무시", detail: "err를 확인하지만 아무 처리도 하지 않습니다.", suggestion: "오류를 반환하거나 기록하세요.",
		titleEN: "Swallowed error", detailEN: "err is checked, but the branch does nothing.", suggestionEN: "Return or log the error."},
	{id: "swallowed-error-js", severity: "medium", exts: jsExts, onCode: true, pattern: regexp.MustCompile(`catch\s*(?:\([^)]*\))?\s*\{\s*\}|\.catch\(\s*\(\s*\w*\s*\)\s*=>\s*(?:\{\s*\}|null|undefined)\s*\)`),
		title: "오류 무시", detail: "catch 블록이 비어 있어 실패가 조용히 사라집니다.", suggestion: "오류를 기록하거나 호출자에게 다시 던지세요.",
		titleEN: "Swallowed error", detailEN: "The catch block is empty, silently hiding failures.", suggestionEN: "Log the error or rethrow it to the caller."},
	{id: "swallowed-error-python", severity: "medium", exts: pyExts, onCode: true, pattern: regexp.MustCompile(`^\s*except(?:\s+[\w.,() ]+)?\s*:\s*pass\b|^\s*except\s*:\s*$`),
		title: "오류 무시", detail: "except가 모든 오류를 잡거나 pass로 넘깁니다.", suggestion: "잡을 예외를 좁히고 기록하거나 다시 올리세요.",
		titleEN: "Swallowed error", detailEN: "except catches overly broad errors or silently ignores them with pass.", suggestionEN: "Narrow the exception type and log or re-raise it."},
	{id: "swallowed-error-swift", severity: "medium", exts: swiftExts, onCode: true, pattern: regexp.MustCompile(`catch\s*\{\s*\}`),
		title: "오류 무시", detail: "catch 블록이 비어 있어 실패가 조용히 사라집니다.", suggestion: "오류를 기록하거나 사용자에게 알리세요.",
		titleEN: "Swallowed error", detailEN: "The catch block is empty, silently swallowing failures.", suggestionEN: "Log the error or surface it to the user."},
	{id: "force-unwrap-swift", severity: "medium", exts: swiftExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\btry!|\bas!|[\w\)\]]!(?:\.|\)|,|\s*$|\s+[^=\s])`),
		title: "강제 언래핑", detail: "try!, as! 또는 강제 언래핑(!)은 값이 없을 때 앱을 종료시킵니다.", suggestion: "if let, guard let 또는 do-catch로 처리하세요.",
		titleEN: "Force unwrap", detailEN: "try!, as!, or force unwrapping (!) crashes the app when a value is missing.", suggestionEN: "Handle it safely with if let, guard let, or do-catch."},
	{id: "unsafe-rust-unwrap", severity: "low", exts: rustExts, skipTests: true, onCode: true, pattern: regexp.MustCompile(`\.unwrap\(\)|\.expect\(`),
		title: "unwrap 사용", detail: "unwrap/expect는 실패 시 panic을 일으킵니다.", suggestion: "? 연산자나 match로 오류를 전달하세요.",
		titleEN: "Use of unwrap", detailEN: "unwrap/expect triggers a panic on failure.", suggestionEN: "Propagate the error using the ? operator or match."},
	{id: "unsafe-ts-escape", severity: "low", exts: jsExts, skipTests: true, pattern: regexp.MustCompile(`\bas\s+any\b|@ts-ignore|@ts-nocheck|eslint-disable`),
		title: "타입 검사 우회", detail: "as any, @ts-ignore, eslint-disable은 타입·린트 검사를 끕니다.", suggestion: "정확한 타입을 쓰거나 예외 사유를 주석으로 남기세요.",
		titleEN: "Type/lint check bypass", detailEN: "as any, @ts-ignore, or eslint-disable disables type or lint safety checks.", suggestionEN: "Use an explicit type or document why the suppression is required."},
	{id: "unsafe-eval", severity: "high", exts: append(append([]string{}, jsExts...), pyExts...), onCode: true, pattern: regexp.MustCompile(`(?:^|[^\w.])(?:eval|exec)\s*\(|new\s+Function\s*\(`),
		title: "동적 코드 실행", detail: "eval/exec는 입력이 섞이면 임의 코드 실행으로 이어집니다.", suggestion: "동적 실행 없이 구현하세요.",
		titleEN: "Dynamic code execution", detailEN: "eval/exec can lead to arbitrary code execution if untrusted input reaches it.", suggestionEN: "Implement this without dynamic code execution."},
	{id: "unsafe-html", severity: "medium", exts: jsExts, pattern: regexp.MustCompile(`dangerouslySetInnerHTML|\.innerHTML\s*=|v-html=`),
		title: "HTML 직접 주입", detail: "검증하지 않은 HTML을 넣으면 XSS가 생길 수 있습니다.", suggestion: "텍스트로 렌더링하거나 sanitizer를 거치세요.",
		titleEN: "Direct HTML injection", detailEN: "Injecting unvalidated HTML can introduce XSS vulnerabilities.", suggestionEN: "Render as plain text or sanitize the HTML first."},
	{id: "unsafe-shell", severity: "medium", exts: append(append([]string{}, goExts...), pyExts...), pattern: regexp.MustCompile(`shell\s*=\s*True|exec\.Command(?:Context)?\([^)]*"(?:ba)?sh",\s*"-c"`),
		title: "셸 경유 실행", detail: "셸을 거친 명령 실행은 입력이 섞이면 명령 주입이 됩니다.", suggestion: "셸 없이 인자 목록으로 실행하세요.",
		titleEN: "Shell command execution", detailEN: "Executing commands through a shell risks command injection if input is interpolated.", suggestionEN: "Pass arguments as an explicit list without invoking a shell."},
	{id: "unsafe-tls", severity: "high", exts: goExts, pattern: regexp.MustCompile(`InsecureSkipVerify:\s*true`),
		title: "TLS 검증 해제", detail: "InsecureSkipVerify는 중간자 공격을 허용합니다.", suggestion: "인증서 검증을 켜고 필요한 CA만 추가하세요.",
		titleEN: "TLS verification disabled", detailEN: "InsecureSkipVerify exposes connections to man-in-the-middle attacks.", suggestionEN: "Keep certificate verification enabled and configure only required CAs."},
}

func reviewExt(p string) string {
	return strings.ToLower(filepath.Ext(p))
}

func isReviewTestFile(p string) bool {
	base := filepath.Base(p)
	lower := strings.ToLower(base)
	return strings.HasSuffix(lower, "_test.go") || strings.Contains(lower, ".test.") || strings.Contains(lower, ".spec.") ||
		strings.HasPrefix(lower, "test_") || strings.HasSuffix(lower, "_test.py") || strings.HasSuffix(lower, "tests.swift") ||
		strings.HasSuffix(lower, "test.swift") || strings.HasSuffix(lower, "test.java") || strings.HasSuffix(lower, "test.kt") ||
		strings.Contains("/"+p, "/tests/") || strings.Contains("/"+p, "/test/") || strings.Contains("/"+p, "/__tests__/")
}

func isGeneratedFile(p string) bool {
	for _, suffix := range generatedSuffixes {
		if strings.HasSuffix(p, suffix) {
			return true
		}
	}
	return false
}

func ruleApplies(rule reviewRule, f *reviewDiffFile) bool {
	if rule.skipTests && isReviewTestFile(f.path) {
		return false
	}
	if len(rule.exts) == 0 {
		return true
	}
	ext := reviewExt(f.path)
	for _, e := range rule.exts {
		if e == ext {
			return true
		}
	}
	return false
}

// staticReviewFindings runs the built-in checks over the diff's added lines.
func staticReviewFindings(ctx context.Context, files []*reviewDiffFile) []model.CodeReviewFinding {
	findings := []model.CodeReviewFinding{}
	add := func(rule, severity string, f *reviewDiffFile, line int, title, detail, suggestion string) {
		findings = append(findings, model.CodeReviewFinding{
			ID:         fmt.Sprintf("%s:%s:%d", rule, f.path, line),
			Severity:   severity,
			File:       f.path,
			Line:       line,
			Title:      title,
			Detail:     detail,
			Suggestion: suggestion,
		})
	}
	sourceAdded := 0
	var mostChangedSource *reviewDiffFile
	testsChanged := false
	for _, f := range files {
		if f.binary || f.isDeleted {
			continue
		}
		if isReviewTestFile(f.path) {
			testsChanged = true
		} else if sourceExts[reviewExt(f.path)] && !isGeneratedFile(f.path) {
			sourceAdded += f.additions
			if mostChangedSource == nil || f.additions > mostChangedSource.additions {
				mostChangedSource = f
			}
		}
		generated := isGeneratedFile(f.path)
		perRule := map[string]int{}
		for i, l := range f.added {
			if !generated {
				for _, rule := range secretRules {
					m := rule.pattern.FindStringSubmatch(l.text)
					if m == nil || perRule[rule.id] >= maxFindingsPerRule {
						continue
					}
					if rule.id == "secret-assignment" && placeholderSecret.MatchString(m[0]) {
						continue
					}
					perRule[rule.id]++
					add(rule.id, rule.severity, f, l.line,
						i18n.T(ctx, "하드코딩된 비밀값 의심", "Possible hardcoded secret"),
						i18n.Tf(ctx,
							"비밀값으로 보이는 값(%s)이 코드에 들어갔습니다. 저장소 기록에 남으면 유출됩니다.",
							"A value that looks like a secret (%s) appears in the code and could leak in repository history.",
							redactSecret(m[0]),
						),
						i18n.T(ctx,
							"값을 지우고 환경 변수나 비밀 관리 도구에서 읽으세요. 이미 커밋했다면 키를 교체하세요.",
							"Remove the value and read it from environment variables or a secrets manager. Rotate the key if already committed.",
						),
					)
					break
				}
			}
			code := stringLiteral.ReplaceAllString(l.text, `""`)
			for _, rule := range codeRules {
				if !ruleApplies(rule, f) || perRule[rule.id] >= maxFindingsPerRule {
					continue
				}
				target := l.text
				if rule.onCode {
					target = code
				}
				matched := rule.pattern.MatchString(target)
				// An `if err != nil {` whose next added line closes it is an empty error block across two lines.
				if !matched && (rule.id == "swallowed-error-go" || rule.id == "swallowed-error-js" || rule.id == "swallowed-error-swift") && i+1 < len(f.added) &&
					f.added[i+1].line == l.line+1 && strings.TrimSpace(f.added[i+1].text) == "}" {
					matched = rule.pattern.MatchString(strings.TrimRight(code, " \t") + "}")
				}
				if !matched && rule.id == "swallowed-error-python" && i+1 < len(f.added) && f.added[i+1].line == l.line+1 &&
					strings.TrimSpace(f.added[i+1].text) == "pass" {
					matched = pythonExceptHeader.MatchString(code)
				}
				if !matched {
					continue
				}
				perRule[rule.id]++
				add(rule.id, rule.severity, f, l.line,
					i18n.T(ctx, rule.title, rule.titleEN),
					i18n.T(ctx, rule.detail, rule.detailEN),
					i18n.T(ctx, rule.suggestion, rule.suggestionEN),
				)
			}
		}
		if changed := f.additions + f.deletions; changed > largeFileEditLines && !generated {
			line := 0
			if len(f.added) > 0 {
				line = f.added[0].line
			}
			add("large-file-edit", "medium", f, line,
				i18n.T(ctx, "큰 단일 파일 변경", "Large single-file change"),
				i18n.Tf(ctx,
					"이 파일에서 %d줄(+%d/-%d)이 바뀌어 한 번에 검토하기 어렵습니다.",
					"%d lines (+%d/-%d) changed in this file, making it difficult to review at once.",
					changed, f.additions, f.deletions,
				),
				i18n.T(ctx,
					"기능 단위로 나누거나 기계적 변경과 로직 변경을 분리하세요.",
					"Split changes by feature or separate mechanical edits from logic changes.",
				),
			)
		}
	}
	if !testsChanged && mostChangedSource != nil && sourceAdded >= untestedSourceLines {
		add("missing-tests", "low", mostChangedSource, 0,
			i18n.T(ctx, "테스트 변경 없음", "No test changes"),
			i18n.Tf(ctx,
				"소스 코드가 %d줄 추가됐지만 테스트 파일은 바뀌지 않았습니다.",
				"%d lines of source code were added without any test file updates.",
				sourceAdded,
			),
			i18n.T(ctx,
				"바뀐 동작을 확인하는 테스트를 추가하세요.",
				"Add tests verifying the changed behavior.",
			),
		)
	}
	return findings
}

// redactSecret keeps a secret's first 4 characters, enough to find it, and hides the rest.
func redactSecret(match string) string {
	runes := []rune(strings.TrimSpace(match))
	if len(runes) > 24 {
		runes = runes[:24]
	}
	if len(runes) <= 4 {
		return "****"
	}
	return string(runes[:4]) + "****"
}

// parseLLMFindings reads a model's JSON array of findings. ok is false when the answer is no JSON array, or when
// none of a non-empty array's findings names a file the diff changed. Findings on other files are dropped.
func parseLLMFindings(raw string, files []*reviewDiffFile) ([]model.CodeReviewFinding, bool) {
	text := strings.TrimSpace(raw)
	start := strings.IndexByte(text, '[')
	end := strings.LastIndexByte(text, ']')
	if start < 0 || end <= start {
		return nil, false
	}
	var items []struct {
		Severity   string          `json:"severity"`
		File       string          `json:"file"`
		Line       json.RawMessage `json:"line"`
		Title      string          `json:"title"`
		Detail     string          `json:"detail"`
		Suggestion string          `json:"suggestion"`
	}
	if err := json.Unmarshal([]byte(text[start:end+1]), &items); err != nil {
		return nil, false
	}
	known := map[string]*reviewDiffFile{}
	for _, f := range files {
		known[f.path] = f
	}
	findings := []model.CodeReviewFinding{}
	for i, it := range items {
		file := strings.TrimPrefix(strings.TrimPrefix(strings.TrimSpace(it.File), "b/"), "./")
		f, ok := known[file]
		title := strings.TrimSpace(it.Title)
		if !ok || title == "" {
			continue
		}
		line := 0
		if len(it.Line) > 0 {
			var n float64
			if json.Unmarshal(it.Line, &n) == nil && n > 0 {
				line = int(n)
			} else {
				var s string
				if json.Unmarshal(it.Line, &s) == nil {
					line, _ = strconv.Atoi(strings.TrimSpace(s))
				}
			}
		}
		severity := strings.ToLower(strings.TrimSpace(it.Severity))
		switch severity {
		case "critical", "high", "medium", "low":
		case "major", "error":
			severity = "high"
		case "minor", "info", "nit", "warning":
			severity = "low"
		default:
			severity = "medium"
		}
		findings = append(findings, model.CodeReviewFinding{
			ID:         fmt.Sprintf("llm-%d:%s:%d", i+1, f.path, line),
			Severity:   severity,
			File:       f.path,
			Line:       line,
			Title:      title,
			Detail:     strings.TrimSpace(it.Detail),
			Suggestion: strings.TrimSpace(it.Suggestion),
		})
	}
	if len(items) > 0 && len(findings) == 0 {
		return nil, false
	}
	return findings, true
}

// mergeSecretFindings adds the built-in secret findings a model's review missed.
func mergeSecretFindings(llm, static []model.CodeReviewFinding) []model.CodeReviewFinding {
	seen := map[string]bool{}
	for _, f := range llm {
		seen[fmt.Sprintf("%s:%d", f.File, f.Line)] = true
	}
	for _, f := range static {
		if strings.HasPrefix(f.ID, "secret-") && !seen[fmt.Sprintf("%s:%d", f.File, f.Line)] {
			llm = append(llm, f)
		}
	}
	return llm
}

var severityRank = map[string]int{"critical": 0, "high": 1, "medium": 2, "low": 3}

func sortFindings(findings []model.CodeReviewFinding) {
	sort.SliceStable(findings, func(i, j int) bool {
		a, b := findings[i], findings[j]
		if severityRank[a.Severity] != severityRank[b.Severity] {
			return severityRank[a.Severity] < severityRank[b.Severity]
		}
		if a.File != b.File {
			return a.File < b.File
		}
		return a.Line < b.Line
	})
}

// reviewSummary is one localized line with the diff's size and the findings by severity.
func reviewSummary(ctx context.Context, files []*reviewDiffFile, findings []model.CodeReviewFinding, truncated bool) string {
	additions, deletions := 0, 0
	for _, f := range files {
		additions += f.additions
		deletions += f.deletions
	}
	counts := map[string]int{}
	for _, f := range findings {
		counts[f.Severity]++
	}
	summary := i18n.Tf(ctx, "파일 %d개(+%d/-%d) 검토", "Reviewed %d file(s) (+%d/-%d)", len(files), additions, deletions)
	if len(findings) == 0 {
		summary += i18n.T(ctx, ": 발견된 문제가 없습니다.", ": no issues found.")
	} else {
		parts := []string{}
		for _, sev := range []struct{ key, ko, en string }{
			{"critical", "치명", "critical"},
			{"high", "높음", "high"},
			{"medium", "중간", "medium"},
			{"low", "낮음", "low"},
		} {
			if counts[sev.key] > 0 {
				parts = append(parts, fmt.Sprintf("%s %d", i18n.T(ctx, sev.ko, sev.en), counts[sev.key]))
			}
		}
		summary += i18n.Tf(ctx, ": 문제 %d건(%s).", ": %d issue(s) (%s).", len(findings), strings.Join(parts, ", "))
	}
	if truncated {
		summary += i18n.T(ctx, " 변경이 커서 diff 일부만 검토했습니다.", " Only part of the diff was reviewed due to its size.")
	}
	return summary
}
