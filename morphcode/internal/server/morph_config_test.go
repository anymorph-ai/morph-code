package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const morphConfigTestModel = "agy/gemini-4-neon-high"

func mcBool(v bool) *bool { return &v }

// writeMorphConfig writes cfg as <dir>/morph.json.
func writeMorphConfig(t *testing.T, dir string, cfg any) {
	t.Helper()
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	writeFileIn(t, filepath.Join(dir, morphConfigFileName), string(data))
}

// newMorphConfigRepo makes a git repository with one commit on main and returns its symlink-free path.
func newMorphConfigRepo(t *testing.T) string {
	t.Helper()
	dir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	repo := filepath.Join(dir, "repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	gitIn(t, repo, "init", "-q", "-b", "main")
	for _, kv := range [][2]string{{"user.email", "test@example.com"}, {"user.name", "Morph Test"}, {"commit.gpgsign", "false"}} {
		gitIn(t, repo, "config", kv[0], kv[1])
	}
	writeFileIn(t, filepath.Join(repo, "README.md"), "# demo\n")
	return repo
}

func commitAll(t *testing.T, repo, msg string) {
	t.Helper()
	gitIn(t, repo, "add", ".")
	gitIn(t, repo, "commit", "-q", "-m", msg)
}

func waitUntil(t *testing.T, timeout time.Duration, what string, cond func() bool) {
	t.Helper()
	deadline := time.Now().Add(timeout)
	for !cond() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func pathExists(p string) bool {
	_, err := os.Stat(p)
	return err == nil
}

func scriptByID(scripts []model.ProjectScript, id string) (model.ProjectScript, bool) {
	for _, sc := range scripts {
		if sc.ID == id {
			return sc, true
		}
	}
	return model.ProjectScript{}, false
}

func TestLoadRepoMorphConfigValidationAndSymlinkEscape(t *testing.T) {
	t.Run("missing", func(t *testing.T) {
		cfg, exists, err := loadRepoMorphConfig(t.TempDir())
		if cfg != nil || exists || err != nil {
			t.Fatalf("missing morph.json: got (%v, %v, %v), want (nil, false, nil)", cfg, exists, err)
		}
		cfg, exists, err = loadRepoMorphConfig("  ")
		if cfg != nil || exists || err != nil {
			t.Fatalf("empty workspace: got (%v, %v, %v), want (nil, false, nil)", cfg, exists, err)
		}
	})

	t.Run("valid", func(t *testing.T) {
		ws := t.TempDir()
		writeMorphConfig(t, ws, map[string]any{
			"iconPath":                    "./assets/icon.png",
			"defaultThreadEnvMode":        " worktree ",
			"worktreeSubmodules":          "top-level",
			"autoCleanupWorktreeOnSettle": false,
			"scripts": []map[string]any{
				{"name": "Dev Server", "command": "npm run dev", "kind": "dev", "previewUrl": "http://localhost:3000"},
				{"name": "Dev  Server!", "command": "npm run dev -- --alt"},
				{"id": "custom-id", "name": "Lint", "command": "npm run lint", "kind": "lint"},
				{"name": "테스트", "command": "go test ./...", "kind": "test", "runOnWorktreeCreate": true, "async": false},
			},
		})
		cfg, exists, err := loadRepoMorphConfig(ws)
		if err != nil || !exists || cfg == nil {
			t.Fatalf("valid morph.json: got (%v, %v, %v)", cfg, exists, err)
		}
		if cfg.IconPath != "assets/icon.png" {
			t.Errorf("iconPath = %q, want assets/icon.png", cfg.IconPath)
		}
		if cfg.DefaultThreadEnvMode != "worktree" {
			t.Errorf("defaultThreadEnvMode = %q, want worktree", cfg.DefaultThreadEnvMode)
		}
		if cfg.WorktreeSubmodules != "top-level" {
			t.Errorf("worktreeSubmodules = %q, want top-level", cfg.WorktreeSubmodules)
		}
		if cfg.AutoCleanupWorktreeOnSettle == nil || *cfg.AutoCleanupWorktreeOnSettle {
			t.Errorf("autoCleanupWorktreeOnSettle = %v, want false", cfg.AutoCleanupWorktreeOnSettle)
		}
		wantIDs := []string{"repo:dev-server", "repo:dev-server-2", "custom-id", "repo:script"}
		if len(cfg.Scripts) != len(wantIDs) {
			t.Fatalf("scripts = %d, want %d: %+v", len(cfg.Scripts), len(wantIDs), cfg.Scripts)
		}
		for i, want := range wantIDs {
			sc := cfg.Scripts[i]
			if sc.ID != want {
				t.Errorf("scripts[%d].id = %q, want %q", i, sc.ID, want)
			}
			if sc.Source != morphConfigScriptSource {
				t.Errorf("scripts[%d].source = %q, want %q", i, sc.Source, morphConfigScriptSource)
			}
		}
		if cfg.Scripts[1].Kind != "custom" {
			t.Errorf("default kind = %q, want custom", cfg.Scripts[1].Kind)
		}
		if cfg.Scripts[0].PreviewURL != "http://localhost:3000" {
			t.Errorf("previewUrl = %q", cfg.Scripts[0].PreviewURL)
		}
		if sc := cfg.Scripts[3]; !sc.RunsOnWorktreeCreate() || sc.IsAsyncWorktreeCreate() {
			t.Errorf("sync worktree-create flags lost: %+v", sc)
		}

		again, _, err := loadRepoMorphConfig(ws)
		if err != nil {
			t.Fatal(err)
		}
		for i := range again.Scripts {
			if again.Scripts[i].ID != cfg.Scripts[i].ID {
				t.Errorf("script IDs are not deterministic: %q vs %q", again.Scripts[i].ID, cfg.Scripts[i].ID)
			}
		}
	})

	t.Run("symlink outside workspace", func(t *testing.T) {
		ws := t.TempDir()
		outside := t.TempDir()
		writeMorphConfig(t, outside, map[string]any{"defaultThreadEnvMode": "local"})
		if err := os.Symlink(filepath.Join(outside, morphConfigFileName), filepath.Join(ws, morphConfigFileName)); err != nil {
			t.Fatal(err)
		}
		cfg, exists, err := loadRepoMorphConfig(ws)
		if cfg != nil || !exists || err == nil || !strings.Contains(err.Error(), "outside the workspace") {
			t.Fatalf("escaping symlink: got (%v, %v, %v), want outside-workspace error", cfg, exists, err)
		}
		eff := effectiveProjectConfig(model.Project{WorkspacePath: ws})
		if eff.ConfigError == "" || eff.DefaultThreadEnvMode != "" {
			t.Fatalf("escaping symlink must not leak config: %+v", eff)
		}
	})

	t.Run("symlink inside workspace", func(t *testing.T) {
		ws := t.TempDir()
		writeMorphConfig(t, filepath.Join(ws, "config"), map[string]any{"defaultThreadEnvMode": "local"})
		if err := os.Symlink(filepath.Join("config", morphConfigFileName), filepath.Join(ws, morphConfigFileName)); err != nil {
			t.Fatal(err)
		}
		cfg, exists, err := loadRepoMorphConfig(ws)
		if err != nil || !exists || cfg == nil || cfg.DefaultThreadEnvMode != "local" {
			t.Fatalf("in-workspace symlink: got (%v, %v, %v)", cfg, exists, err)
		}
	})

	tooMany := make([]map[string]any, maxMorphConfigScripts+1)
	for i := range tooMany {
		tooMany[i] = map[string]any{"name": fmt.Sprintf("s%d", i), "command": "true"}
	}
	invalid := []struct {
		name    string
		write   func(t *testing.T, ws string)
		wantErr string
	}{
		{"invalid env mode", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"defaultThreadEnvMode": "spaceship"})
		}, "defaultThreadEnvMode"},
		{"non-http preview url", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"scripts": []map[string]any{{"name": "Dev", "command": "x", "previewUrl": "javascript:alert(1)"}}})
		}, "previewUrl"},
		{"preview url without host", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"scripts": []map[string]any{{"name": "Dev", "command": "x", "previewUrl": "http://"}}})
		}, "previewUrl"},
		{"too many scripts", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"scripts": tooMany})
		}, "too many scripts"},
		{"file too large", func(t *testing.T, ws string) {
			body := `{"defaultThreadEnvMode": "local"` + strings.Repeat(" ", maxMorphConfigBytes) + `}`
			writeFileIn(t, filepath.Join(ws, morphConfigFileName), body)
		}, "exceeds"},
		{"invalid json", func(t *testing.T, ws string) {
			writeFileIn(t, filepath.Join(ws, morphConfigFileName), `{"scripts": [`)
		}, "invalid JSON"},
		{"absolute icon path", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"iconPath": "/etc/passwd"})
		}, "iconPath"},
		{"escaping icon path", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"iconPath": "../secret.png"})
		}, "iconPath"},
		{"duplicate script id", func(t *testing.T, ws string) {
			writeMorphConfig(t, ws, map[string]any{"scripts": []map[string]any{
				{"id": "a", "name": "One", "command": "x"}, {"id": "a", "name": "Two", "command": "y"},
			}})
		}, "duplicate id"},
	}
	member := model.ProjectScript{ID: "script-1", Name: "Member Build", Command: "make", Kind: "build"}
	for _, tc := range invalid {
		t.Run(tc.name, func(t *testing.T) {
			ws := t.TempDir()
			tc.write(t, ws)
			cfg, exists, err := loadRepoMorphConfig(ws)
			if cfg != nil || !exists || err == nil || !strings.Contains(err.Error(), tc.wantErr) {
				t.Fatalf("got (%v, %v, %v), want error containing %q", cfg, exists, err, tc.wantErr)
			}
			eff := effectiveProjectConfig(model.Project{WorkspacePath: ws, Scripts: []model.ProjectScript{member}})
			if eff.ConfigError == "" || !eff.HasRepoConfig {
				t.Fatalf("configError/hasRepoConfig not reported: %+v", eff)
			}
			if eff.DefaultThreadEnvMode != "" || !eff.AutoCleanupWorktreeOnSettle || eff.WorktreeSubmodules != "recursive" {
				t.Fatalf("broken morph.json must fall back to defaults: %+v", eff)
			}
			if len(eff.Scripts) != 1 || eff.Scripts[0].ID != "script-1" || eff.Scripts[0].Source != projectScriptSource {
				t.Fatalf("member scripts must survive a broken morph.json: %+v", eff.Scripts)
			}
		})
	}
}

func TestEffectiveProjectConfigInheritanceAndScriptMerge(t *testing.T) {
	repoCfg := map[string]any{
		"defaultThreadEnvMode":        "worktree",
		"autoCleanupWorktreeOnSettle": false,
		"iconPath":                    "icon.png",
		"scripts": []map[string]any{
			{"name": "Dev", "command": "echo repo-script-ok", "kind": "dev"},
			{"id": "repo-test", "name": "Test", "command": "npm test", "kind": "test"},
			{"name": "Lint", "command": "npm run lint", "kind": "lint"},
		},
	}

	t.Run("built-in defaults", func(t *testing.T) {
		eff := effectiveProjectConfig(model.Project{WorkspacePath: t.TempDir()})
		if eff.HasRepoConfig || eff.ConfigError != "" || eff.DefaultThreadEnvMode != "" ||
			!eff.AutoCleanupWorktreeOnSettle || eff.WorktreeSubmodules != "recursive" || len(eff.Scripts) != 0 {
			t.Fatalf("unexpected defaults: %+v", eff)
		}
	})

	ws := t.TempDir()
	writeMorphConfig(t, ws, repoCfg)

	t.Run("morph.json over defaults", func(t *testing.T) {
		eff := effectiveProjectConfig(model.Project{WorkspacePath: ws})
		if !eff.HasRepoConfig || eff.DefaultThreadEnvMode != "worktree" || eff.AutoCleanupWorktreeOnSettle ||
			eff.IconPath != "icon.png" || eff.WorktreeSubmodules != "recursive" {
			t.Fatalf("morph.json must win over defaults: %+v", eff)
		}
		if len(eff.Scripts) != 3 {
			t.Fatalf("scripts = %+v", eff.Scripts)
		}
	})

	t.Run("project over morph.json", func(t *testing.T) {
		eff := effectiveProjectConfig(model.Project{
			WorkspacePath:               ws,
			DefaultThreadEnvMode:        "cloud",
			AutoCleanupWorktreeOnSettle: mcBool(true),
		})
		if eff.DefaultThreadEnvMode != "cloud" || !eff.AutoCleanupWorktreeOnSettle {
			t.Fatalf("project overrides must win: %+v", eff)
		}
		eff = effectiveProjectConfig(model.Project{WorkspacePath: t.TempDir(), AutoCleanupWorktreeOnSettle: mcBool(false)})
		if eff.AutoCleanupWorktreeOnSettle {
			t.Fatalf("project override must win over built-in default: %+v", eff)
		}
	})

	t.Run("script merge", func(t *testing.T) {
		eff := effectiveProjectConfig(model.Project{WorkspacePath: ws, Scripts: []model.ProjectScript{
			{ID: "script-1", Name: " dEV ", Command: "make dev", Kind: "dev"},
			{ID: "repo-test", Name: "My Tests", Command: "make test", Kind: "test"},
			{ID: "script-2", Name: "Extra", Command: "make extra", Kind: "custom"},
		}})
		want := []struct{ id, command, source string }{
			{"script-1", "make dev", projectScriptSource},
			{"repo-test", "make test", projectScriptSource},
			{"repo:lint", "npm run lint", morphConfigScriptSource},
			{"script-2", "make extra", projectScriptSource},
		}
		if len(eff.Scripts) != len(want) {
			t.Fatalf("scripts = %+v", eff.Scripts)
		}
		for i, w := range want {
			sc := eff.Scripts[i]
			if sc.ID != w.id || sc.Command != w.command || sc.Source != w.source {
				t.Errorf("scripts[%d] = %+v, want id=%s command=%q source=%s", i, sc, w.id, w.command, w.source)
			}
		}
	})

	t.Run("http routes", func(t *testing.T) {
		h := newExtHarness(t)
		hws := t.TempDir()
		writeMorphConfig(t, hws, repoCfg)
		proj := h.project("aaron", hws)
		base := "/v1/code/projects/" + proj.ID

		got := h.mustCall(http.StatusOK, "GET", base+"/config", nil)
		if got["hasRepoConfig"] != true || got["defaultThreadEnvMode"] != "worktree" || got["autoCleanupWorktreeOnSettle"] != false {
			t.Fatalf("GET config: %+v", got)
		}
		if scripts, _ := got["scripts"].([]any); len(scripts) != 3 {
			t.Fatalf("GET config scripts: %+v", got["scripts"])
		}

		patched := h.mustCall(http.StatusOK, "PATCH", base+"/config", map[string]any{
			"autoCleanupWorktreeOnSettle": true, "defaultThreadEnvMode": "cloud",
		})
		cfg, _ := patched["config"].(map[string]any)
		if cfg["autoCleanupWorktreeOnSettle"] != true || cfg["defaultThreadEnvMode"] != "cloud" {
			t.Fatalf("PATCH config response: %+v", patched)
		}
		if p, _ := patched["project"].(map[string]any); p["autoCleanupWorktreeOnSettle"] != true || p["defaultThreadEnvMode"] != "cloud" {
			t.Fatalf("PATCH must persist overrides on the project: %+v", patched["project"])
		}
		stored, err := h.st.GetProject(proj.ID)
		if err != nil || stored.AutoCleanupWorktreeOnSettle == nil || !*stored.AutoCleanupWorktreeOnSettle || stored.DefaultThreadEnvMode != "cloud" {
			t.Fatalf("stored project overrides: %+v (%v)", stored, err)
		}
		if got := h.mustCall(http.StatusOK, "GET", base+"/config", nil); got["defaultThreadEnvMode"] != "cloud" || got["autoCleanupWorktreeOnSettle"] != true {
			t.Fatalf("GET after PATCH: %+v", got)
		}
		h.mustCall(http.StatusBadRequest, "PATCH", base+"/config", map[string]any{"defaultThreadEnvMode": "spaceship"})
		h.mustCall(http.StatusNotFound, "PATCH", "/v1/code/projects/does-not-exist/config", map[string]any{})
		h.mustCall(http.StatusNotFound, "GET", "/v1/code/projects/does-not-exist/config", nil)
		if status, _, _ := h.call("ethan", "GET", base+"/config", nil); status != http.StatusNotFound {
			t.Fatalf("another member must not read the config: %d", status)
		}

		h.mustCall(http.StatusOK, "PUT", base+"/scripts", map[string]any{"scripts": []map[string]any{
			{"name": "lint", "command": "echo member-lint", "kind": "lint"},
		}})
		listed := h.mustCall(http.StatusOK, "GET", base+"/scripts", nil)
		raw, _ := json.Marshal(listed["scripts"])
		var scripts []model.ProjectScript
		if err := json.Unmarshal(raw, &scripts); err != nil {
			t.Fatal(err)
		}
		if len(scripts) != 3 {
			t.Fatalf("GET scripts: %+v", scripts)
		}
		if dev, ok := scriptByID(scripts, "repo:dev"); !ok || dev.Source != morphConfigScriptSource {
			t.Fatalf("repo dev script missing: %+v", scripts)
		}
		if _, ok := scriptByID(scripts, "repo:lint"); ok {
			t.Fatalf("member lint must override repo lint by name: %+v", scripts)
		}
		var lint model.ProjectScript
		for _, sc := range scripts {
			if strings.EqualFold(sc.Name, "lint") {
				lint = sc
			}
		}
		if lint.Source != projectScriptSource || lint.Command != "echo member-lint" {
			t.Fatalf("member lint override: %+v", lint)
		}
		if listed["config"] == nil {
			t.Fatalf("GET scripts must include the effective config: %+v", listed)
		}

		ran := h.mustCall(http.StatusOK, "POST", base+"/scripts/repo:dev/run", map[string]any{})
		if stdout, _ := ran["stdout"].(string); !strings.Contains(stdout, "repo-script-ok") || ran["exitCode"] != float64(0) {
			t.Fatalf("running a repo script: %+v", ran)
		}
		h.mustCall(http.StatusNotFound, "POST", base+"/scripts/repo:missing/run", map[string]any{})
	})
}

func TestWorktreeCreateAndSettleHooksAndAutoCleanup(t *testing.T) {
	h := newExtHarness(t)
	h.srv.setWorktreeRetireDelay(0)
	repo := newMorphConfigRepo(t)
	settleDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	settleMarker := filepath.Join(settleDir, "settled.txt")
	writeFileIn(t, filepath.Join(repo, ".gitignore"), ".created\n")
	writeMorphConfig(t, repo, map[string]any{
		"scripts": []map[string]any{
			{"name": "Create Marker", "command": "pwd -P > .created", "kind": "setup", "runOnWorktreeCreate": true, "async": false},
			{"name": "Settle Marker", "command": fmt.Sprintf("pwd -P >> '%s'", settleMarker), "kind": "clean", "runOnSettle": true},
		},
	})
	commitAll(t, repo, "initial")
	proj := h.project("aaron", repo)
	base := "/v1/code/projects/" + proj.ID

	createWorktreeThread := func(branch string) model.Thread {
		t.Helper()
		out := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{
			"projectId": proj.ID, "title": branch, "model": morphConfigTestModel, "worktree": true, "branch": branch,
		})
		thMap, _ := out["thread"].(map[string]any)
		id, _ := thMap["id"].(string)
		th, err := h.st.GetThread(id)
		if err != nil {
			t.Fatalf("created thread %q: %v (%+v)", id, err, out)
		}
		if th.WorktreePath == "" || filepath.Clean(th.WorktreePath) == filepath.Clean(repo) {
			t.Fatalf("thread must get its own worktree: %+v", th)
		}
		return th
	}
	markThread := func(id string, mut func(*model.Thread)) model.Thread {
		t.Helper()
		th, err := h.st.MarkThread(id, mut)
		if err != nil {
			t.Fatal(err)
		}
		return th
	}
	now := time.Now().UTC().Format(time.RFC3339)

	// runOnWorktreeCreate (async: false) finishes inside the worktree before the create response.
	th := createWorktreeThread("feat/hooks")
	wt := th.WorktreePath
	created, err := os.ReadFile(filepath.Join(wt, ".created"))
	if err != nil {
		t.Fatalf("sync worktree-create hook did not run in the worktree: %v", err)
	}
	realWT, _ := filepath.EvalSymlinks(wt)
	if strings.TrimSpace(string(created)) != realWT {
		t.Fatalf("worktree-create hook ran in %q, want %q", strings.TrimSpace(string(created)), realWT)
	}
	if pathExists(filepath.Join(repo, ".created")) {
		t.Fatal("worktree-create hook must not run in the main checkout")
	}

	// A dirty worktree is never removed and keeps its uncommitted work.
	writeFileIn(t, filepath.Join(wt, "README.md"), "# demo\nuncommitted edit\n")
	writeFileIn(t, filepath.Join(wt, "notes.txt"), "keep me\n")
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	entry := h.srv.cleanupThreadWorktreeSafe(ctx, proj, th)
	cancel()
	if entry.Status != worktreeCleanupSkippedDirty || entry.ThreadID != th.ID {
		t.Fatalf("dirty worktree cleanup: %+v", entry)
	}
	if data, err := os.ReadFile(filepath.Join(wt, "notes.txt")); err != nil || string(data) != "keep me\n" {
		t.Fatalf("dirty cleanup must preserve uncommitted files: %q %v", data, err)
	}
	if got, _ := h.st.GetThread(th.ID); got.WorktreePath != wt {
		t.Fatalf("dirty cleanup must keep the stored worktree path: %+v", got)
	}

	// Once clean, settling runs runOnSettle in the worktree and removes it.
	if err := os.Remove(filepath.Join(wt, "notes.txt")); err != nil {
		t.Fatal(err)
	}
	gitIn(t, wt, "checkout", "--", "README.md")
	h.mustCall(http.StatusOK, "PATCH", "/v1/code/threads/"+th.ID, map[string]any{"settled": true})
	waitUntil(t, 30*time.Second, "settle cleanup", func() bool {
		got, err := h.st.GetThread(th.ID)
		return err == nil && got.WorktreePath == "" && !pathExists(wt)
	})
	settled, err := os.ReadFile(settleMarker)
	if err != nil {
		t.Fatalf("runOnSettle did not run: %v", err)
	}
	if strings.TrimSpace(string(settled)) != realWT {
		t.Fatalf("runOnSettle ran in %q, want %q", strings.TrimSpace(string(settled)), realWT)
	}
	if !pathExists(repo) || !pathExists(filepath.Join(repo, morphConfigFileName)) {
		t.Fatal("settle cleanup must never touch the main checkout")
	}

	// Archiving runs the same path.
	arch := createWorktreeThread("feat/archive")
	h.mustCall(http.StatusOK, "PATCH", "/v1/code/threads/"+arch.ID, map[string]any{"archived": true})
	waitUntil(t, 30*time.Second, "archive cleanup", func() bool {
		got, err := h.st.GetThread(arch.ID)
		return err == nil && got.WorktreePath == "" && !pathExists(arch.WorktreePath)
	})
	waitUntil(t, 10*time.Second, "second settle marker", func() bool {
		data, _ := os.ReadFile(settleMarker)
		return strings.Count(string(data), "\n") >= 2
	})

	// Bulk cleanup: clean settled -> cleaned, dirty -> skipped_dirty, shared -> skipped_shared, main -> skipped_main.
	clean := createWorktreeThread("feat/clean")
	markThread(clean.ID, func(t *model.Thread) { t.SettledAt = now })

	dirty := createWorktreeThread("feat/dirty")
	writeFileIn(t, filepath.Join(dirty.WorktreePath, "README.md"), "# demo\nwip\n")
	writeFileIn(t, filepath.Join(dirty.WorktreePath, "wip.txt"), "wip\n")
	markThread(dirty.ID, func(t *model.Thread) { t.ArchivedAt = now })

	active := createWorktreeThread("feat/shared")
	sharedTh, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "shared", Model: morphConfigTestModel})
	if err != nil {
		t.Fatal(err)
	}
	shared := markThread(sharedTh.ID, func(t *model.Thread) {
		t.WorktreePath = active.WorktreePath
		t.Branch = active.Branch
		t.SettledAt = now
	})

	mainTh, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "main", Model: morphConfigTestModel})
	if err != nil {
		t.Fatal(err)
	}
	mainTh = markThread(mainTh.ID, func(t *model.Thread) {
		t.WorktreePath = repo
		t.SettledAt = now
	})

	out := h.mustCall(http.StatusOK, "POST", base+"/worktrees/cleanup", nil)
	raw, _ := json.Marshal(out)
	var result struct {
		Cleaned []model.WorktreeCleanupEntry `json:"cleaned"`
		Skipped []model.WorktreeCleanupEntry `json:"skipped"`
		Git     *model.GitStatus             `json:"git"`
	}
	if err := json.Unmarshal(raw, &result); err != nil {
		t.Fatal(err)
	}
	statusOf := map[string]string{}
	for _, e := range append(append([]model.WorktreeCleanupEntry{}, result.Cleaned...), result.Skipped...) {
		statusOf[e.ThreadID] = e.Status
	}
	want := map[string]string{
		clean.ID:  worktreeCleanupCleaned,
		dirty.ID:  worktreeCleanupSkippedDirty,
		shared.ID: worktreeCleanupSkippedShared,
		mainTh.ID: worktreeCleanupSkippedMain,
	}
	for id, status := range want {
		if statusOf[id] != status {
			t.Errorf("thread %s: status %q, want %q (result %s)", id, statusOf[id], status, raw)
		}
	}
	if len(result.Cleaned) != 1 || len(result.Skipped) != 3 {
		t.Errorf("cleaned=%d skipped=%d, want 1/3: %s", len(result.Cleaned), len(result.Skipped), raw)
	}
	if _, ok := statusOf[active.ID]; ok {
		t.Errorf("active thread must not be considered for cleanup: %s", raw)
	}
	if _, ok := statusOf[th.ID]; ok {
		t.Errorf("already-cleaned thread must be skipped by the loop: %s", raw)
	}
	if result.Git == nil {
		t.Errorf("cleanup response must include the main checkout git status: %s", raw)
	}

	if pathExists(clean.WorktreePath) {
		t.Error("clean settled worktree must be removed")
	}
	if got, _ := h.st.GetThread(clean.ID); got.WorktreePath != "" {
		t.Errorf("cleaned thread must clear worktreePath: %+v", got)
	}
	if data, err := os.ReadFile(filepath.Join(dirty.WorktreePath, "wip.txt")); err != nil || string(data) != "wip\n" {
		t.Errorf("dirty worktree must keep uncommitted files: %q %v", data, err)
	}
	if got, _ := h.st.GetThread(dirty.ID); got.WorktreePath != dirty.WorktreePath {
		t.Errorf("dirty thread must keep worktreePath: %+v", got)
	}
	if !pathExists(active.WorktreePath) {
		t.Error("shared worktree must be kept")
	}
	if got, _ := h.st.GetThread(shared.ID); got.WorktreePath != active.WorktreePath {
		t.Errorf("shared thread must keep worktreePath: %+v", got)
	}
	if !pathExists(filepath.Join(repo, ".git")) || !pathExists(filepath.Join(repo, "README.md")) {
		t.Error("main checkout must never be removed")
	}
	if got, _ := h.st.GetThread(mainTh.ID); got.WorktreePath != repo {
		t.Errorf("main-checkout thread must keep worktreePath: %+v", got)
	}
	if wts := gitIn(t, repo, "worktree", "list", "--porcelain"); strings.Contains(wts, "feat-clean") || !strings.Contains(wts, "feat-dirty") {
		t.Errorf("git worktree list after cleanup:\n%s", wts)
	}
}

// A side chat shares its parent's worktree but is never archived or settled, so it must not keep the worktree once
// its parent is put away, and the cleanup clears its worktree path with the parent's.
func TestWorktreeCleanupFollowsSideChatParent(t *testing.T) {
	h := newExtHarness(t)
	h.srv.setWorktreeRetireDelay(0)
	repo := newMorphConfigRepo(t)
	commitAll(t, repo, "initial")
	proj := h.project("aaron", repo)
	now := time.Now().UTC().Format(time.RFC3339)

	createWorktreeThread := func(branch string) model.Thread {
		t.Helper()
		out := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads", map[string]any{
			"projectId": proj.ID, "title": branch, "model": morphConfigTestModel, "worktree": true, "branch": branch,
		})
		thMap, _ := out["thread"].(map[string]any)
		id, _ := thMap["id"].(string)
		th, err := h.st.GetThread(id)
		if err != nil || th.WorktreePath == "" || filepath.Clean(th.WorktreePath) == filepath.Clean(repo) {
			t.Fatalf("thread must get its own worktree: %+v %v (%+v)", th, err, out)
		}
		return th
	}
	openSideChat := func(parent model.Thread) model.Thread {
		t.Helper()
		out := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads/"+parent.ID+"/side", nil)
		thMap, _ := out["thread"].(map[string]any)
		id, _ := thMap["id"].(string)
		side, err := h.st.GetThread(id)
		if err != nil || !side.IsSide() || side.WorktreePath != parent.WorktreePath {
			t.Fatalf("side chat must share its parent's worktree: %+v %v (%+v)", side, err, out)
		}
		return side
	}
	markThread := func(id string, mut func(*model.Thread)) model.Thread {
		t.Helper()
		th, err := h.st.MarkThread(id, mut)
		if err != nil {
			t.Fatal(err)
		}
		return th
	}
	cleanup := func(th model.Thread) model.WorktreeCleanupEntry {
		t.Helper()
		ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		return h.srv.cleanupThreadWorktreeSafe(ctx, proj, th)
	}

	// A side chat that is answering keeps its archived parent's worktree.
	parent := createWorktreeThread("feat/side-parent")
	side := openSideChat(parent)
	markThread(side.ID, func(t *model.Thread) { t.Status = "running" })
	retiring := parent
	retiring.ArchivedAt = now
	if entry := cleanup(retiring); entry.Status != worktreeCleanupSkippedRunning || entry.Reason != "side_chat_running:"+side.ID {
		t.Fatalf("answering side chat: %+v", entry)
	}
	if !pathExists(parent.WorktreePath) {
		t.Fatal("an answering side chat's worktree must be kept")
	}

	// Archiving the parent removes the worktree despite its idle side chat and clears both worktree paths.
	markThread(side.ID, func(t *model.Thread) { t.Status = "idle" })
	h.mustCall(http.StatusOK, "PATCH", "/v1/code/threads/"+parent.ID, map[string]any{"archived": true})
	waitUntil(t, 30*time.Second, "archive cleanup with a side chat", func() bool {
		gotParent, err1 := h.st.GetThread(parent.ID)
		gotSide, err2 := h.st.GetThread(side.ID)
		return err1 == nil && err2 == nil && gotParent.WorktreePath == "" && gotSide.WorktreePath == "" && !pathExists(parent.WorktreePath)
	})
	if got, _ := h.st.GetThread(side.ID); !got.IsSide() || got.ArchivedAt != "" || got.ParentThreadID != parent.ID {
		t.Fatalf("cleanup must only clear the side chat's worktree path: %+v", got)
	}

	// A side chat of a thread still at work in the worktree keeps it for another thread sharing it.
	active := createWorktreeThread("feat/side-active")
	activeSide := openSideChat(active)
	sharedTh, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "shared", Model: morphConfigTestModel})
	if err != nil {
		t.Fatal(err)
	}
	shared := markThread(sharedTh.ID, func(t *model.Thread) {
		t.WorktreePath = active.WorktreePath
		t.Branch = active.Branch
		t.SettledAt = now
	})
	if entry := cleanup(shared); entry.Status != worktreeCleanupSkippedShared {
		t.Fatalf("worktree shared with an active thread and its side chat: %+v", entry)
	}

	// Once that thread is settled too, its side chat no longer holds the worktree.
	markThread(active.ID, func(t *model.Thread) { t.SettledAt = now })
	if entry := cleanup(shared); entry.Status != worktreeCleanupCleaned {
		t.Fatalf("worktree shared only with a settled thread's side chat: %+v", entry)
	}
	if pathExists(active.WorktreePath) {
		t.Error("worktree must be removed once the side chat's parent is settled")
	}
	if got, _ := h.st.GetThread(activeSide.ID); got.WorktreePath != "" {
		t.Errorf("side chat must clear the removed worktree path: %+v", got)
	}
	if !pathExists(filepath.Join(repo, ".git")) || !pathExists(filepath.Join(repo, "README.md")) {
		t.Error("main checkout must never be removed")
	}
}
