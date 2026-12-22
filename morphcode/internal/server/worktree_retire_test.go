package server

import (
	"context"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// worktreeRetireEnv is a server whose agent records its turns, with a project in a git repository whose morph.json
// writes .created in each new worktree and appends to settleMarker on settle.
type worktreeRetireEnv struct {
	*sideChatEnv
	repo         string
	settleMarker string
}

func newWorktreeRetireEnv(t *testing.T, delay time.Duration) *worktreeRetireEnv {
	t.Helper()
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()
	adapter := &sideChatAdapter{started: make(chan struct{}), release: make(chan struct{})}
	orch := &harness.Orchestrator{Providers: pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderClaude: adapter}}
	srv := New(st, pool, Options{DataRoot: tmp, APIToken: "test-secret", Orchestrator: orch})
	srv.setWorktreeRetireDelay(delay)
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)

	repo := newMorphConfigRepo(t)
	settleDir, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	settleMarker := filepath.Join(settleDir, "settled.txt")
	writeFileIn(t, filepath.Join(repo, ".gitignore"), ".created\n")
	writeMorphConfig(t, repo, map[string]any{
		"scripts": []map[string]any{
			{"name": "Create Marker", "command": "echo made >> .created", "kind": "setup", "runOnWorktreeCreate": true, "async": false},
			{"name": "Settle Marker", "command": fmt.Sprintf("pwd -P >> '%s'", settleMarker), "kind": "clean", "runOnSettle": true},
		},
	})
	commitAll(t, repo, "initial")

	env := &worktreeRetireEnv{sideChatEnv: &sideChatEnv{t: t, srv: srv, st: st, adapter: adapter, ts: ts}, repo: repo, settleMarker: settleMarker}
	var out struct{ Project model.Project }
	env.call(http.MethodPost, "/v1/code/projects", map[string]any{"name": "Demo", "workspacePath": repo}, http.StatusCreated, &out)
	env.project = out.Project
	return env
}

func (e *worktreeRetireEnv) worktreeThread(branch string) model.Thread {
	e.t.Helper()
	var out struct{ Thread model.Thread }
	e.call(http.MethodPost, "/v1/code/threads", map[string]any{
		"projectId": e.project.ID, "title": branch, "model": "claude/claude-sonnet-5-5", "worktree": true, "branch": branch,
	}, http.StatusCreated, &out)
	if out.Thread.WorktreePath == "" || filepath.Clean(out.Thread.WorktreePath) == filepath.Clean(e.repo) {
		e.t.Fatalf("thread must get its own worktree: %+v", out.Thread)
	}
	return out.Thread
}

func (e *worktreeRetireEnv) archive(id string, archived bool) model.Thread {
	e.t.Helper()
	var out struct{ Thread model.Thread }
	e.call(http.MethodPatch, "/v1/code/threads/"+id, map[string]any{"archived": archived}, http.StatusOK, &out)
	return out.Thread
}

func (e *worktreeRetireEnv) thread(id string) model.Thread {
	e.t.Helper()
	th, err := e.st.GetThread(id)
	if err != nil {
		e.t.Fatal(err)
	}
	return th
}

func (e *worktreeRetireEnv) settleRuns() int {
	data, _ := os.ReadFile(e.settleMarker)
	return strings.Count(string(data), "\n")
}

// forceRetireDue makes the thread's waiting cleanup due now and runs it, as its timer would.
func (e *worktreeRetireEnv) forceRetireDue(id string) {
	e.t.Helper()
	if _, err := e.st.MarkThread(id, func(t *model.Thread) {
		if t.WorktreeRetireAt != "" {
			t.WorktreeRetireAt = time.Now().UTC().Add(-time.Second).Format(time.RFC3339Nano)
		}
	}); err != nil {
		e.t.Fatal(err)
	}
	e.srv.retireThreadWorktree(id)
}

func (e *worktreeRetireEnv) hasRetireTimer(id string) bool {
	e.srv.retireMu.Lock()
	defer e.srv.retireMu.Unlock()
	return e.srv.retireTimers[id] != nil
}

func headOf(t *testing.T, dir string) string {
	t.Helper()
	return strings.TrimSpace(gitIn(t, dir, "rev-parse", "HEAD"))
}

func branchIn(t *testing.T, dir string) string {
	t.Helper()
	return strings.TrimSpace(gitIn(t, dir, "rev-parse", "--abbrev-ref", "HEAD"))
}

// Undoing an archive within the wait keeps the worktree as it was: the cleanup waiting for it never runs.
func TestArchiveUndoKeepsWorktree(t *testing.T) {
	e := newWorktreeRetireEnv(t, time.Hour)
	th := e.worktreeThread("feat/undo")
	wt := th.WorktreePath
	writeFileIn(t, filepath.Join(wt, "build", "cache.bin"), "ignored but precious\n")
	writeFileIn(t, filepath.Join(wt, ".gitignore"), ".created\nbuild/\n")
	gitIn(t, wt, "add", ".gitignore")
	gitIn(t, wt, "commit", "-q", "-m", "ignore build")

	archived := e.archive(th.ID, true)
	if archived.WorktreeRetireAt == "" || !e.hasRetireTimer(th.ID) {
		t.Fatalf("archiving must schedule the worktree cleanup: %+v", archived)
	}
	if !pathExists(wt) || e.settleRuns() != 0 {
		t.Fatal("archiving must not clean up the worktree at once")
	}

	restored := e.archive(th.ID, false)
	if restored.WorktreeRetireAt != "" || e.hasRetireTimer(th.ID) {
		t.Fatalf("undoing the archive must drop the waiting cleanup: %+v", restored)
	}
	// A timer that fired anyway finds the thread back in the list.
	e.srv.retireThreadWorktree(th.ID)
	if _, err := e.st.MarkThread(th.ID, func(t *model.Thread) {
		t.WorktreeRetireAt = time.Now().UTC().Add(-time.Second).Format(time.RFC3339Nano)
	}); err != nil {
		t.Fatal(err)
	}
	e.srv.retireThreadWorktree(th.ID)
	got := e.thread(th.ID)
	if got.WorktreePath != wt || got.RetiredWorktree != nil || got.WorktreeRetireAt != "" {
		t.Fatalf("an undone archive must keep the thread's worktree: %+v", got)
	}
	if data, err := os.ReadFile(filepath.Join(wt, "build", "cache.bin")); err != nil || string(data) != "ignored but precious\n" {
		t.Fatalf("an undone archive must keep ignored files: %q %v", data, err)
	}
	if e.settleRuns() != 0 {
		t.Fatal("an undone archive must not run settle scripts")
	}

	// Archived again, a cleanup whose wait is not over waits on.
	e.archive(th.ID, true)
	e.srv.retireThreadWorktree(th.ID)
	if !pathExists(wt) || e.thread(th.ID).WorktreeRetireAt == "" || !e.hasRetireTimer(th.ID) {
		t.Fatal("a cleanup that fires early must wait for its time")
	}

	// Once its time comes, the cleanup runs the settle scripts, removes the worktree and records it.
	e.forceRetireDue(th.ID)
	got = e.thread(th.ID)
	if pathExists(wt) || got.WorktreePath != "" || got.WorktreeRetireAt != "" || e.settleRuns() != 1 {
		t.Fatalf("a due cleanup must remove the worktree after the settle scripts: %+v", got)
	}
	if rec := got.RetiredWorktree; rec == nil || rec.Path != filepath.Clean(wt) || rec.Branch != "feat/undo" ||
		rec.Head != strings.TrimSpace(gitIn(t, e.repo, "rev-parse", "feat/undo")) || rec.RetiredAt == "" {
		t.Fatalf("the cleanup must record the removed worktree: %+v", got.RetiredWorktree)
	}
}

// A thread brought back after its worktree was cleaned up gets the same folder back on the same branch, and a turn
// waits for it rather than running in the main checkout, even when the branch is gone.
func TestWorktreeRestoredOnUnarchiveAndTurnStart(t *testing.T) {
	e := newWorktreeRetireEnv(t, 0)
	th := e.worktreeThread("feat/restore")
	wt := th.WorktreePath
	writeFileIn(t, filepath.Join(wt, "work.txt"), "work\n")
	gitIn(t, wt, "add", "work.txt")
	gitIn(t, wt, "commit", "-q", "-m", "work")
	commit := headOf(t, wt)

	e.archive(th.ID, true)
	waitUntil(t, 30*time.Second, "archive cleanup", func() bool {
		got, err := e.st.GetThread(th.ID)
		return err == nil && got.WorktreePath == "" && got.RetiredWorktree != nil && !pathExists(wt)
	})

	// Unarchiving brings the worktree back in the background, with the create scripts run again.
	e.archive(th.ID, false)
	waitUntil(t, 30*time.Second, "restore on unarchive", func() bool {
		got, err := e.st.GetThread(th.ID)
		return err == nil && got.WorktreePath == wt && got.RetiredWorktree == nil && pathExists(filepath.Join(wt, ".created"))
	})
	if branchIn(t, wt) != "feat/restore" || headOf(t, wt) != commit {
		t.Fatalf("restored worktree on %q at %s, want feat/restore at %s", branchIn(t, wt), headOf(t, wt), commit)
	}

	// Cleaned up again, with the branch deleted meanwhile: a request remakes the branch at the worktree's commit and
	// runs there.
	e.archive(th.ID, true)
	waitUntil(t, 30*time.Second, "second archive cleanup", func() bool {
		got, err := e.st.GetThread(th.ID)
		return err == nil && got.WorktreePath == "" && !pathExists(wt)
	})
	gitIn(t, e.repo, "branch", "-D", "feat/restore")
	e.send(th.ID, "Keep going")
	if turn := e.adapter.lastTurn(t, th.ID); turn.WorkspacePath != wt {
		t.Fatalf("the turn ran in %q, want the restored worktree %q", turn.WorkspacePath, wt)
	}
	got := e.thread(th.ID)
	if got.WorktreePath != wt || got.RetiredWorktree != nil || got.ArchivedAt != "" {
		t.Fatalf("a request must bring the thread and its worktree back: %+v", got)
	}
	if branchIn(t, wt) != "feat/restore" || headOf(t, wt) != commit {
		t.Fatalf("remade branch on %q at %s, want feat/restore at %s", branchIn(t, wt), headOf(t, wt), commit)
	}

	// A thread whose worktree was cleaned up before cleanups were recorded gets its branch's folder back.
	legacy := e.worktreeThread("feat/legacy")
	legacyWT := legacy.WorktreePath
	gitIn(t, e.repo, "worktree", "remove", legacyWT)
	if _, err := e.st.MarkThread(legacy.ID, func(t *model.Thread) { t.WorktreePath = "" }); err != nil {
		t.Fatal(err)
	}
	e.send(legacy.ID, "Resume")
	if turn := e.adapter.lastTurn(t, legacy.ID); turn.WorkspacePath != legacyWT {
		t.Fatalf("the legacy thread ran in %q, want %q", turn.WorkspacePath, legacyWT)
	}
	if branchIn(t, legacyWT) != "feat/legacy" {
		t.Fatalf("legacy worktree on %q", branchIn(t, legacyWT))
	}

	// A worktree that cannot be made fails the request instead of running in the main checkout.
	broken := e.worktreeThread("feat/broken")
	gitIn(t, e.repo, "worktree", "remove", broken.WorktreePath)
	blocked := filepath.Join(e.repo, "README.md", "feat-broken")
	if _, err := e.st.MarkThread(broken.ID, func(t *model.Thread) {
		t.WorktreePath = ""
		t.RetiredWorktree = &model.RetiredWorktree{Path: blocked, Branch: "feat/broken"}
	}); err != nil {
		t.Fatal(err)
	}
	var failed map[string]any
	e.call(http.MethodPost, "/v1/code/threads/"+broken.ID+"/messages", map[string]any{"prompt": "Go"}, http.StatusInternalServerError, &failed)
	if msg, _ := failed["error"].(string); !strings.Contains(msg, "worktree_restore_failed") {
		t.Fatalf("restore failure: %+v", failed)
	}
	e.adapter.mu.Lock()
	for _, turn := range e.adapter.turns {
		if turn.ThreadID == broken.ID {
			t.Errorf("no turn may run without the thread's worktree: %+v", turn.WorkspacePath)
		}
	}
	e.adapter.mu.Unlock()
}

// A detached worktree is cleaned up only when a ref keeps its commit, and comes back at that commit.
func TestWorktreeCleanupKeepsUnreferencedDetachedCommits(t *testing.T) {
	e := newWorktreeRetireEnv(t, time.Hour)
	th := e.worktreeThread("feat/detached")
	wt := th.WorktreePath
	gitIn(t, wt, "checkout", "-q", "--detach")
	writeFileIn(t, filepath.Join(wt, "loose.txt"), "loose\n")
	gitIn(t, wt, "add", "loose.txt")
	gitIn(t, wt, "commit", "-q", "-m", "loose")
	loose := headOf(t, wt)

	e.archive(th.ID, true)
	e.forceRetireDue(th.ID)
	got := e.thread(th.ID)
	if !pathExists(wt) || got.WorktreePath != wt || got.RetiredWorktree != nil {
		t.Fatalf("a detached commit no ref has must keep its worktree: %+v", got)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	if entry := e.srv.cleanupThreadWorktreeSafe(ctx, e.project, got); entry.Status != worktreeCleanupSkippedDirty || entry.Reason != "unreferenced_commits" {
		t.Fatalf("detached cleanup: %+v", entry)
	}

	gitIn(t, e.repo, "tag", "keep-loose", loose)
	if entry := e.srv.cleanupThreadWorktreeSafe(ctx, e.project, got); entry.Status != worktreeCleanupCleaned {
		t.Fatalf("a tagged detached commit may be cleaned up: %+v", entry)
	}
	got = e.thread(th.ID)
	if rec := got.RetiredWorktree; rec == nil || rec.Branch != "" || rec.Head != loose {
		t.Fatalf("the detached worktree must be recorded at its commit: %+v", got.RetiredWorktree)
	}
	restored, err := e.srv.ensureThreadWorktree(ctx, e.thread(th.ID))
	if err != nil || restored.WorktreePath != wt || headOf(t, wt) != loose || branchIn(t, wt) != "HEAD" {
		t.Fatalf("detached restore: %+v %v", restored, err)
	}
}

// A side chat that asks after its parent's worktree was cleaned up gets the parent's worktree back, and the parent,
// still archived, has it cleaned up again after the wait.
func TestSideChatRestoresArchivedParentWorktree(t *testing.T) {
	e := newWorktreeRetireEnv(t, time.Hour)
	parent := e.worktreeThread("feat/side")
	wt := parent.WorktreePath
	side := e.openSide(parent.ID)
	if side.WorktreePath != wt {
		t.Fatalf("side chat must share the parent's worktree: %+v", side)
	}

	e.archive(parent.ID, true)
	e.forceRetireDue(parent.ID)
	if got := e.thread(side.ID); got.WorktreePath != "" || got.RetiredWorktree == nil || pathExists(wt) {
		t.Fatalf("the parent's cleanup must clear and record the side chat's worktree: %+v", got)
	}

	e.send(side.ID, "What changed?")
	if turn := e.adapter.lastTurn(t, side.ID); turn.WorkspacePath != wt {
		t.Fatalf("the side chat ran in %q, want its parent's worktree %q", turn.WorkspacePath, wt)
	}
	gotParent := e.thread(parent.ID)
	if gotParent.WorktreePath != wt || gotParent.ArchivedAt == "" || gotParent.WorktreeRetireAt == "" || !e.hasRetireTimer(parent.ID) {
		t.Fatalf("the archived parent must get its worktree back and a new cleanup: %+v", gotParent)
	}
	if got := e.thread(side.ID); got.WorktreePath != wt || got.RetiredWorktree != nil {
		t.Fatalf("the side chat must point at the restored worktree: %+v", got)
	}
}

// A cleanup that was waiting when the daemon stopped runs once the next daemon starts.
func TestResumeWorktreeRetiresAfterRestart(t *testing.T) {
	e := newWorktreeRetireEnv(t, time.Hour)
	th := e.worktreeThread("feat/restart")
	e.archive(th.ID, true)
	e.srv.cancelWorktreeRetire(th.ID)
	if _, err := e.st.MarkThread(th.ID, func(t *model.Thread) {
		t.WorktreeRetireAt = time.Now().UTC().Add(-time.Second).Format(time.RFC3339Nano)
	}); err != nil {
		t.Fatal(err)
	}
	if n := e.srv.ResumeWorktreeRetires(); n != 1 {
		t.Fatalf("ResumeWorktreeRetires = %d, want 1", n)
	}
	waitUntil(t, 30*time.Second, "resumed cleanup", func() bool {
		got, err := e.st.GetThread(th.ID)
		return err == nil && got.WorktreePath == "" && got.WorktreeRetireAt == "" && !pathExists(th.WorktreePath)
	})
}
