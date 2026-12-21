package server

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// errProjectRepoNotFound is a repo id the project has not attached. Callers answer 404 repo_not_found and never
// fall back to the primary workspace.
var errProjectRepoNotFound = errors.New("repo_not_found")

func (s *Server) registerMultiRepoRoutes() {
	s.mux.HandleFunc("GET /v1/code/projects/{id}/repos", s.auth(s.handleListProjectRepos))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/repos", s.auth(s.handleAddProjectRepo))
	s.mux.HandleFunc("DELETE /v1/code/projects/{id}/repos/{repoId}", s.auth(s.handleRemoveProjectRepo))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/worktrees/sync", s.auth(s.handleSyncThreadWorktrees))
}

func (s *Server) handleListProjectRepos(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	repos := proj.AdditionalRepos
	if repos == nil {
		repos = []model.ProjectRepo{}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"primary":         map[string]any{"id": "primary", "name": proj.Name, "path": proj.WorkspacePath},
		"additionalRepos": repos,
	})
}

func (s *Server) handleAddProjectRepo(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	if proj.Kind == model.ProjectChats {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "project_kind_unsupported"})
		return
	}
	var body struct {
		Path          string `json:"path"`
		Name          string `json:"name"`
		DefaultBranch string `json:"defaultBranch"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	repoPath, err := canonicalRepoPath(body.Path)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_repo_path", "detail": err.Error()})
		return
	}
	name, err := model.NormalizeProjectRepoName(body.Name, repoPath)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_repo_name", "detail": err.Error()})
		return
	}
	if primary, pErr := canonicalRepoPath(proj.WorkspacePath); (pErr == nil && primary == repoPath) || filepath.Clean(proj.WorkspacePath) == repoPath {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "repo_already_attached"})
		return
	}
	for _, existing := range proj.AdditionalRepos {
		if ex, eErr := canonicalRepoPath(existing.Path); (eErr == nil && ex == repoPath) || filepath.Clean(existing.Path) == repoPath {
			writeJSON(w, http.StatusConflict, map[string]any{"error": "repo_already_attached", "repoId": existing.ID})
			return
		}
	}
	if len(proj.AdditionalRepos) >= model.MaxProjectAdditionalRepos {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "too_many_repos", "max": model.MaxProjectAdditionalRepos})
		return
	}
	now := time.Now().UTC().Format(time.RFC3339)
	repo := model.ProjectRepo{
		ID:            newProjectRepoID(),
		Name:          name,
		Path:          repoPath,
		DefaultBranch: strings.TrimSpace(body.DefaultBranch),
		AddedAt:       now,
	}
	updated, err := s.store.UpdateProject(proj.ID, func(p *model.Project) {
		p.AdditionalRepos = append(p.AdditionalRepos, repo)
		p.UpdatedAt = now
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"project": updated, "repo": repo})
}

// handleRemoveProjectRepo detaches a sibling repository. It never touches the files on disk.
func (s *Server) handleRemoveProjectRepo(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	repoID := strings.TrimSpace(r.PathValue("repoId"))
	found := false
	for _, repo := range proj.AdditionalRepos {
		if repo.ID == repoID {
			found = true
			break
		}
	}
	if !found {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "repo_not_found"})
		return
	}
	updated, err := s.store.UpdateProject(proj.ID, func(p *model.Project) {
		kept := make([]model.ProjectRepo, 0, len(p.AdditionalRepos))
		for _, repo := range p.AdditionalRepos {
			if repo.ID != repoID {
				kept = append(kept, repo)
			}
		}
		p.AdditionalRepos = kept
		p.UpdatedAt = time.Now().UTC().Format(time.RFC3339)
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"project": updated, "deleted": true, "repoId": repoID})
}

// handleSyncThreadWorktrees gives the thread a worktree on its branch in every attached sibling repository that
// lacks one. When any creation fails, only the worktrees made by this call are removed.
func (s *Server) handleSyncThreadWorktrees(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	proj, ok := s.memberProject(r, th.ProjectID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	branch := strings.TrimSpace(th.Branch)
	if branch == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "thread_branch_required"})
		return
	}
	have := map[string]bool{}
	for _, wt := range th.AdditionalWorktrees {
		have[wt.RepoID] = true
	}
	var made []createdSiblingWorktree
	var added []model.ThreadWorktree
	ctx := r.Context()
	for _, repo := range proj.AdditionalRepos {
		if have[repo.ID] || !isGitRepoDir(repo.Path) {
			continue
		}
		base := strings.TrimSpace(repo.DefaultBranch)
		existed := gitops.BranchExists(ctx, repo.Path, branch)
		wtPath, err := gitops.CreateWorktree(ctx, repo.Path, branch, base)
		if err != nil {
			rollbackSiblingWorktrees(made)
			writeJSON(w, http.StatusInternalServerError, map[string]any{
				"error":  "worktree_sync_failed",
				"repoId": repo.ID,
				"detail": fmt.Sprintf("create worktree for %s (%s): %v", repo.Name, repo.Path, err),
			})
			return
		}
		made = append(made, createdSiblingWorktree{repoPath: repo.Path, worktreePath: wtPath, branch: branch, newBranch: !existed})
		if base == "" {
			base = gitops.DefaultBranch(ctx, repo.Path)
		}
		added = append(added, model.ThreadWorktree{
			RepoID:       repo.ID,
			Name:         repo.Name,
			RepoPath:     repo.Path,
			WorktreePath: wtPath,
			Branch:       branch,
			BaseBranch:   base,
		})
	}
	if len(added) > 0 {
		updated, err := s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.AdditionalWorktrees = append(t.AdditionalWorktrees, added...)
		})
		if err != nil {
			rollbackSiblingWorktrees(made)
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "worktree_sync_failed", "detail": err.Error()})
			return
		}
		th = updated
	}
	worktrees := th.AdditionalWorktrees
	if worktrees == nil {
		worktrees = []model.ThreadWorktree{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": th, "additionalWorktrees": worktrees})
}

// createdSiblingWorktree is a worktree one sync call made, and whether the call also created its branch.
type createdSiblingWorktree struct {
	repoPath, worktreePath, branch string
	newBranch                      bool
}

// rollbackSiblingWorktrees removes the worktrees one sync call made, and the branches it created for them. It runs
// on a fresh context so a cancelled request still cleans up.
func rollbackSiblingWorktrees(made []createdSiblingWorktree) {
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	for i := len(made) - 1; i >= 0; i-- {
		c := made[i]
		_ = gitops.RemoveWorktree(ctx, c.repoPath, c.worktreePath, c.branch, c.newBranch, true)
	}
}

// resolveRepoWorkDir is the folder a git request for rawRepoID works in. Empty or "primary" is defaultDir; an
// attached sibling repository is the thread's worktree in it when synced, else the repository itself. An unknown
// id is errProjectRepoNotFound.
func resolveRepoWorkDir(proj model.Project, th *model.Thread, defaultDir, rawRepoID string) (string, error) {
	repoID := strings.TrimSpace(rawRepoID)
	if repoID == "" || repoID == "primary" {
		return defaultDir, nil
	}
	for _, repo := range proj.AdditionalRepos {
		if repo.ID != repoID {
			continue
		}
		if th != nil {
			for _, wt := range th.AdditionalWorktrees {
				if wt.RepoID == repoID && strings.TrimSpace(wt.WorktreePath) != "" {
					return wt.WorktreePath, nil
				}
			}
		}
		return repo.Path, nil
	}
	return "", errProjectRepoNotFound
}

// formatPromptWithAdditionalRepos tells the agent about the project's sibling repositories and where to work in
// each. A project without any leaves the prompt as it is.
func formatPromptWithAdditionalRepos(prompt string, proj model.Project, th model.Thread) string {
	if len(proj.AdditionalRepos) == 0 {
		return prompt
	}
	var b strings.Builder
	b.WriteString("[Attached sibling repositories]\n")
	for _, repo := range proj.AdditionalRepos {
		path := repo.Path
		branch := ""
		for _, wt := range th.AdditionalWorktrees {
			if wt.RepoID == repo.ID && strings.TrimSpace(wt.WorktreePath) != "" {
				path = wt.WorktreePath
				branch = wt.Branch
				break
			}
		}
		fmt.Fprintf(&b, "- %s (id: %s): %s", repo.Name, repo.ID, path)
		if branch != "" {
			fmt.Fprintf(&b, " [branch: %s]", branch)
		}
		b.WriteString("\n")
	}
	b.WriteString("\n")
	return b.String() + prompt
}

func canonicalRepoPath(raw string) (string, error) {
	p := strings.TrimSpace(raw)
	if p == "" {
		return "", errors.New("path is required")
	}
	abs, err := filepath.Abs(p)
	if err != nil {
		return "", err
	}
	resolved, err := filepath.EvalSymlinks(abs)
	if err != nil {
		return "", err
	}
	info, err := os.Stat(resolved)
	if err != nil {
		return "", err
	}
	if !info.IsDir() {
		return "", errors.New("path is not a directory")
	}
	return filepath.Clean(resolved), nil
}

func isGitRepoDir(dir string) bool {
	if strings.TrimSpace(dir) == "" {
		return false
	}
	_, err := os.Stat(filepath.Join(dir, ".git"))
	return err == nil
}

func newProjectRepoID() string {
	var b [8]byte
	if _, err := rand.Read(b[:]); err != nil {
		return fmt.Sprintf("repo-%d", time.Now().UnixNano())
	}
	return "repo-" + hex.EncodeToString(b[:])
}
