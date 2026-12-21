package server

import (
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// ENG-7636: sibling repositories attached to a project, the thread worktrees in them, and git requests routed by repo.

func multiRepoDir(t *testing.T, name string) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), name)
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	resolved, err := filepath.EvalSymlinks(dir)
	if err != nil {
		t.Fatal(err)
	}
	return resolved
}

func TestProjectReposRoundTrip(t *testing.T) {
	h := newExtHarness(t)
	primary := multiRepoDir(t, "app")
	proj := h.project("aaron", primary)
	sibling := multiRepoDir(t, "api")
	base := "/v1/code/projects/" + proj.ID + "/repos"

	listed := h.mustCall(http.StatusOK, "GET", base, nil)
	if repos, _ := listed["additionalRepos"].([]any); len(repos) != 0 {
		t.Fatalf("new project lists repos: %v", listed["additionalRepos"])
	}
	if p, _ := listed["primary"].(map[string]any); p["id"] != "primary" || p["path"] != primary {
		t.Fatalf("primary = %v", listed["primary"])
	}

	// A trailing slash and a "." segment canonicalize to the same folder.
	added := h.mustCall(http.StatusCreated, "POST", base, map[string]any{"path": sibling + "/./", "defaultBranch": " main "})
	repo, _ := added["repo"].(map[string]any)
	repoID, _ := repo["id"].(string)
	if repoID == "" || repo["path"] != sibling || repo["name"] != "api" || repo["defaultBranch"] != "main" {
		t.Fatalf("added repo = %v", repo)
	}
	if repo["addedAt"] == "" || repo["addedAt"] == nil {
		t.Fatalf("added repo has no addedAt: %v", repo)
	}
	stored, err := h.st.GetProject(proj.ID)
	if err != nil {
		t.Fatal(err)
	}
	if len(stored.AdditionalRepos) != 1 || stored.AdditionalRepos[0].Path != sibling {
		t.Fatalf("stored repos = %+v", stored.AdditionalRepos)
	}

	status, out, raw := h.call("aaron", "POST", base, map[string]any{"path": sibling})
	if status != http.StatusConflict || out["error"] != "repo_already_attached" || out["repoId"] != repoID {
		t.Fatalf("duplicate attach: %d %s", status, raw)
	}
	status, out, raw = h.call("aaron", "POST", base, map[string]any{"path": primary})
	if status != http.StatusConflict || out["error"] != "repo_already_attached" {
		t.Fatalf("attaching the primary workspace: %d %s", status, raw)
	}
	status, out, raw = h.call("aaron", "POST", base, map[string]any{"path": filepath.Join(sibling, "missing")})
	if status != http.StatusBadRequest || out["error"] != "invalid_repo_path" {
		t.Fatalf("missing path: %d %s", status, raw)
	}

	listed = h.mustCall(http.StatusOK, "GET", base, nil)
	if repos, _ := listed["additionalRepos"].([]any); len(repos) != 1 {
		t.Fatalf("listed repos = %v", listed["additionalRepos"])
	}

	removed := h.mustCall(http.StatusOK, "DELETE", base+"/"+repoID, nil)
	if removed["deleted"] != true || removed["repoId"] != repoID {
		t.Fatalf("remove = %v", removed)
	}
	if _, err := os.Stat(sibling); err != nil {
		t.Fatalf("detaching removed the folder on disk: %v", err)
	}
	stored, _ = h.st.GetProject(proj.ID)
	if len(stored.AdditionalRepos) != 0 {
		t.Fatalf("repo still attached: %+v", stored.AdditionalRepos)
	}
	status, out, raw = h.call("aaron", "DELETE", base+"/"+repoID, nil)
	if status != http.StatusNotFound || out["error"] != "repo_not_found" {
		t.Fatalf("second delete: %d %s", status, raw)
	}
}

func TestProjectReposMemberIsolation(t *testing.T) {
	h := newExtHarness(t)
	if h.srv.opts.LocalOnly {
		t.Fatal("isolation must be checked on a shared (non LocalOnly) server")
	}
	proj := h.project("aaron", multiRepoDir(t, "app"))
	sibling := multiRepoDir(t, "api")
	base := "/v1/code/projects/" + proj.ID + "/repos"
	added := h.mustCall(http.StatusCreated, "POST", base, map[string]any{"path": sibling})
	repoID, _ := added["repo"].(map[string]any)["id"].(string)
	th, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Branch: "feat/x"})
	if err != nil {
		t.Fatal(err)
	}

	for _, c := range []struct {
		method, path string
		body         any
		want         string
	}{
		{"GET", base, nil, "project_not_found"},
		{"POST", base, map[string]any{"path": multiRepoDir(t, "web")}, "project_not_found"},
		{"DELETE", base + "/" + repoID, nil, "project_not_found"},
		{"POST", "/v1/code/threads/" + th.ID + "/worktrees/sync", map[string]any{}, "thread_not_found"},
	} {
		status, out, raw := h.call("dana", c.method, c.path, c.body)
		if status != http.StatusNotFound || out["error"] != c.want {
			t.Fatalf("dana %s %s: %d %s", c.method, c.path, status, raw)
		}
	}
	stored, _ := h.st.GetProject(proj.ID)
	if len(stored.AdditionalRepos) != 1 || stored.AdditionalRepos[0].ID != repoID {
		t.Fatalf("another member changed the repos: %+v", stored.AdditionalRepos)
	}
}

func TestResolveRepoWorkDir(t *testing.T) {
	proj := model.Project{AdditionalRepos: []model.ProjectRepo{
		{ID: "r1", Name: "api", Path: "/src/api"},
		{ID: "r2", Name: "web", Path: "/src/web"},
	}}
	th := &model.Thread{AdditionalWorktrees: []model.ThreadWorktree{
		{RepoID: "r2", Name: "web", RepoPath: "/src/web", WorktreePath: "/wt/web", Branch: "feat/x"},
	}}

	for _, c := range []struct {
		name, repo, want string
		th           *model.Thread
	}{
		{"empty is the default", "", "/wt/app", th},
		{"primary is the default", "primary", "/wt/app", th},
		{"padded primary is the default", "  primary ", "/wt/app", th},
		{"sibling without worktree is the repo", "r1", "/src/api", th},
		{"sibling with worktree is the worktree", "r2", "/wt/web", th},
		{"sibling without thread is the repo", "r2", "/src/web", nil},
	} {
		got, err := resolveRepoWorkDir(proj, c.th, "/wt/app", c.repo)
		if err != nil || got != c.want {
			t.Fatalf("%s: got %q, %v; want %q", c.name, got, err, c.want)
		}
	}
	if _, err := resolveRepoWorkDir(proj, th, "/wt/app", "nope"); !errors.Is(err, errProjectRepoNotFound) {
		t.Fatalf("unknown repo: err = %v, want errProjectRepoNotFound", err)
	}
}

func TestGitStatusUnknownRepoIsNotFound(t *testing.T) {
	h := newExtHarness(t)
	dir := multiRepoDir(t, "app")
	gitIn(t, dir, "init", "-q", "-b", "main")
	proj := h.project("aaron", dir)
	status, out, raw := h.call("aaron", "GET", "/v1/code/projects/"+proj.ID+"/git/status?repo=unknown", nil)
	if status != http.StatusNotFound || out["error"] != "repo_not_found" {
		t.Fatalf("unknown repo status: %d %s", status, raw)
	}
}

func TestFormatPromptWithAdditionalRepos(t *testing.T) {
	if got := formatPromptWithAdditionalRepos("fix it", model.Project{}, model.Thread{}); got != "fix it" {
		t.Fatalf("no repos changed the prompt: %q", got)
	}
	proj := model.Project{AdditionalRepos: []model.ProjectRepo{
		{ID: "r1", Name: "api", Path: "/src/api"},
		{ID: "r2", Name: "web", Path: "/src/web"},
	}}
	th := model.Thread{AdditionalWorktrees: []model.ThreadWorktree{
		{RepoID: "r2", Name: "web", RepoPath: "/src/web", WorktreePath: "/wt/web", Branch: "feat/x"},
	}}
	got := formatPromptWithAdditionalRepos("fix it", proj, th)
	if !strings.HasPrefix(got, "[Attached sibling repositories]\n") || !strings.HasSuffix(got, "\n\nfix it") {
		t.Fatalf("prompt = %q", got)
	}
	for _, want := range []string{"- api (id: r1): /src/api\n", "- web (id: r2): /wt/web [branch: feat/x]\n"} {
		if !strings.Contains(got, want) {
			t.Fatalf("prompt %q lacks %q", got, want)
		}
	}
}
