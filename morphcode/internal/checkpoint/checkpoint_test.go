package checkpoint

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func write(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func read(t *testing.T, path string) string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(data)
}

func exists(path string) bool {
	_, err := os.Lstat(path)
	return err == nil
}

func gitIn(t *testing.T, dir string, args ...string) string {
	t.Helper()
	full := append([]string{"-c", "user.email=qa@morph.test", "-c", "user.name=QA", "-c", "commit.gpgsign=false"}, args...)
	cmd := exec.Command("git", full...)
	cmd.Dir = dir
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("git %v: %v\n%s", args, err, out)
	}
	return strings.TrimSpace(string(out))
}

func newRepo(t *testing.T, dir string) {
	t.Helper()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		t.Fatal(err)
	}
	gitIn(t, dir, "init", "-q")
	write(t, filepath.Join(dir, "README.md"), "hello\n")
	gitIn(t, dir, "add", "README.md")
	gitIn(t, dir, "commit", "-q", "-m", "init")
}

// runTurn snapshots dir, applies change, snapshots again and returns the recorded turn.
func runTurn(t *testing.T, s *Store, dir string, change func()) Turn {
	t.Helper()
	ctx := context.Background()
	before, err := s.Snapshot(ctx, dir)
	if err != nil {
		t.Fatalf("snapshot before: %v", err)
	}
	change()
	after, err := s.Snapshot(ctx, dir)
	if err != nil {
		t.Fatalf("snapshot after: %v", err)
	}
	turn := Turn{ID: NewID(), Before: before, After: after}
	if err := s.SaveTurn(turn); err != nil {
		t.Fatal(err)
	}
	loaded, err := s.LoadTurn(turn.ID)
	if err != nil {
		t.Fatal(err)
	}
	return loaded
}

func changesByPath(changes []model.GitFileChange) map[string]model.GitFileChange {
	out := make(map[string]model.GitFileChange, len(changes))
	for _, c := range changes {
		out[c.Path] = c
	}
	return out
}

func TestFolderOutsideRepositoryListsAndRevertsTurnChanges(t *testing.T) {
	ws := t.TempDir()
	s := New(t.TempDir())
	write(t, filepath.Join(ws, "notes.txt"), "one\ntwo\n")
	write(t, filepath.Join(ws, "old.txt"), "remove me\n")
	write(t, filepath.Join(ws, "keep.txt"), "untouched\n")

	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "notes.txt"), "one\ntwo\nthree\n")
		_ = os.Remove(filepath.Join(ws, "old.txt"))
		write(t, filepath.Join(ws, "src", "new.go"), "package main\n")
	})

	changes, err := s.Changes(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	got := changesByPath(changes)
	if len(got) != 3 || got["notes.txt"].Status != "M" || got["notes.txt"].Additions != 1 ||
		got["old.txt"].Status != "D" || got["src/new.go"].Status != "A" {
		t.Fatalf("unexpected changes: %+v", changes)
	}

	res, err := s.Revert(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Restored) != 3 || len(res.Conflicts) != 0 {
		t.Fatalf("unexpected revert result: %+v", res)
	}
	if read(t, filepath.Join(ws, "notes.txt")) != "one\ntwo\n" || read(t, filepath.Join(ws, "old.txt")) != "remove me\n" {
		t.Fatal("changed and deleted files must be put back")
	}
	if exists(filepath.Join(ws, "src", "new.go")) || exists(filepath.Join(ws, "src")) {
		t.Fatal("a file the turn added must be removed with its emptied folder")
	}
	if read(t, filepath.Join(ws, "keep.txt")) != "untouched\n" {
		t.Fatal("files the turn did not touch must stay")
	}
}

func TestRevertLeavesFilesChangedAgainAfterTheTurn(t *testing.T) {
	ws := t.TempDir()
	s := New(t.TempDir())
	write(t, filepath.Join(ws, "a.txt"), "a1\n")
	write(t, filepath.Join(ws, "b.txt"), "b1\n")

	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "a.txt"), "a2\n")
		write(t, filepath.Join(ws, "b.txt"), "b2\n")
	})
	// Another tab edits a.txt after the turn.
	write(t, filepath.Join(ws, "a.txt"), "a3 from another tab\n")

	res, err := s.Revert(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Conflicts) != 1 || res.Conflicts[0] != "a.txt" || len(res.Restored) != 1 || res.Restored[0] != "b.txt" {
		t.Fatalf("unexpected revert result: %+v", res)
	}
	if read(t, filepath.Join(ws, "a.txt")) != "a3 from another tab\n" || read(t, filepath.Join(ws, "b.txt")) != "b1\n" {
		t.Fatal("only the file left as the turn wrote it may be put back")
	}
}

func TestRepositoryIsNeverWrittenAndModesAndLinksComeBack(t *testing.T) {
	ws := filepath.Join(t.TempDir(), "repo")
	newRepo(t, ws)
	write(t, filepath.Join(ws, "run.sh"), "echo hi\n")
	if err := os.Chmod(filepath.Join(ws, "run.sh"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("README.md", filepath.Join(ws, "link.md")); err != nil {
		t.Fatal(err)
	}
	write(t, filepath.Join(ws, "scratch.txt"), "untracked before\n")
	gitIn(t, ws, "add", "run.sh", "link.md")
	gitIn(t, ws, "commit", "-q", "-m", "tools")
	statusBefore := gitIn(t, ws, "status", "--porcelain")
	objectsBefore := gitIn(t, ws, "count-objects", "-v")
	indexBefore := read(t, filepath.Join(ws, ".git", "index"))

	s := New(t.TempDir())
	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "README.md"), "hello\nchanged\n")
		_ = os.Remove(filepath.Join(ws, "run.sh"))
		_ = os.Remove(filepath.Join(ws, "link.md"))
		write(t, filepath.Join(ws, "scratch.txt"), "untracked after\n")
	})
	if got := gitIn(t, ws, "count-objects", "-v"); got != objectsBefore {
		t.Fatalf("snapshots must not write into the repository's objects:\n%s\n%s", objectsBefore, got)
	}
	if read(t, filepath.Join(ws, ".git", "index")) != indexBefore {
		t.Fatal("snapshots must not touch the repository's index")
	}

	res, err := s.Revert(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(res.Restored)
	if strings.Join(res.Restored, ",") != "README.md,link.md,run.sh,scratch.txt" {
		t.Fatalf("unexpected restored files: %+v", res)
	}
	info, err := os.Stat(filepath.Join(ws, "run.sh"))
	if err != nil || info.Mode().Perm()&0o100 == 0 {
		t.Fatalf("the script must come back executable: %v %v", info, err)
	}
	if target, err := os.Readlink(filepath.Join(ws, "link.md")); err != nil || target != "README.md" {
		t.Fatalf("the link must come back as a link: %q %v", target, err)
	}
	if read(t, filepath.Join(ws, "scratch.txt")) != "untracked before\n" {
		t.Fatal("an untracked file must come back too")
	}
	if got := gitIn(t, ws, "status", "--porcelain"); got != statusBefore {
		t.Fatalf("the repository must look as before the turn:\n%q\n%q", statusBefore, got)
	}
}

func TestRepositoriesInsideTheWorkspaceAreFollowed(t *testing.T) {
	ws := t.TempDir()
	s := New(t.TempDir())
	newRepo(t, filepath.Join(ws, "app"))
	empty := filepath.Join(ws, "fresh")
	if err := os.MkdirAll(empty, 0o755); err != nil {
		t.Fatal(err)
	}
	gitIn(t, empty, "init", "-q")
	write(t, filepath.Join(empty, "draft.txt"), "no commit yet\n")

	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "app", "README.md"), "hello\nfrom the turn\n")
		write(t, filepath.Join(ws, "fresh", "draft.txt"), "edited\n")
		newRepo(t, filepath.Join(ws, "cloned"))
	})

	changes, err := s.Changes(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	got := changesByPath(changes)
	if got["app/README.md"].Status != "M" || got["fresh/draft.txt"].Status != "M" || got["cloned/"].Status != "A" {
		t.Fatalf("unexpected changes: %+v", changes)
	}

	res, err := s.Revert(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	if read(t, filepath.Join(ws, "app", "README.md")) != "hello\n" || read(t, filepath.Join(ws, "fresh", "draft.txt")) != "no commit yet\n" {
		t.Fatal("files inside repositories in the workspace must come back")
	}
	if len(res.Skipped) != 1 || res.Skipped[0] != "cloned/" || !exists(filepath.Join(ws, "cloned", "README.md")) {
		t.Fatalf("a repository the turn created stays and is reported: %+v", res)
	}
}

func TestLargeFilesAndCrowdedFoldersAreLeftOut(t *testing.T) {
	ws := t.TempDir()
	s := New(t.TempDir())
	s.MaxFileBytes = 64
	s.MaxFolderFiles = 5
	write(t, filepath.Join(ws, "small.txt"), "small\n")
	write(t, filepath.Join(ws, "big.bin"), strings.Repeat("x", 200))
	for i := 0; i < 8; i++ {
		write(t, filepath.Join(ws, "cache", "part", strings.Repeat("c", i+1)+".json"), "{}\n")
	}

	snap, err := s.Snapshot(context.Background(), ws)
	if err != nil {
		t.Fatal(err)
	}
	sort.Strings(snap.Skipped)
	if strings.Join(snap.Skipped, ",") != "big.bin,cache/" {
		t.Fatalf("unexpected skipped paths: %v", snap.Skipped)
	}

	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "small.txt"), "small changed\n")
		write(t, filepath.Join(ws, "big.bin"), strings.Repeat("y", 300))
		write(t, filepath.Join(ws, "cache", "part", "c.json"), "{\"changed\":true}\n")
	})
	changes, err := s.Changes(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	if len(changes) != 1 || changes[0].Path != "small.txt" {
		t.Fatalf("only files inside the limits are tracked: %+v", changes)
	}
}

func TestStoreInsideTheWorkspaceIsLeftOut(t *testing.T) {
	ws := t.TempDir()
	s := New(filepath.Join(ws, "checkpoints"))
	write(t, filepath.Join(ws, "a.txt"), "a\n")
	turn := runTurn(t, s, ws, func() {
		write(t, filepath.Join(ws, "a.txt"), "b\n")
	})
	changes, err := s.Changes(context.Background(), turn)
	if err != nil {
		t.Fatal(err)
	}
	if len(changes) != 1 || changes[0].Path != "a.txt" {
		t.Fatalf("the store's own files must not show up as changes: %+v", changes)
	}
}

func TestHomeFolderIsTooBroadToSnapshot(t *testing.T) {
	home := t.TempDir()
	t.Setenv("HOME", home)
	s := New(filepath.Join(t.TempDir(), "checkpoints"))
	if _, err := s.Snapshot(context.Background(), home); err == nil {
		t.Fatal("a turn in the home folder must run without a snapshot")
	}
}

func TestMultiRepoParentFolderIsTooBroadToSnapshot(t *testing.T) {
	ws := t.TempDir()
	for i := 0; i < 4; i++ {
		repo := filepath.Join(ws, fmt.Sprintf("repo-%d", i))
		if err := os.MkdirAll(filepath.Join(repo, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	s := New(filepath.Join(t.TempDir(), "checkpoints"))
	s.MaxNestedRepos = 3
	if _, err := s.Snapshot(context.Background(), ws); err == nil {
		t.Fatal("a broad multi-repo parent folder must skip snapshotting so turns stay fast")
	}
}

func TestMultiRepoParentFolderWithOwnGitIsAlsoTooBroad(t *testing.T) {
	ws := t.TempDir()
	newRepo(t, ws)
	for i := 0; i < 4; i++ {
		repo := filepath.Join(ws, fmt.Sprintf("repo-%d", i))
		if err := os.MkdirAll(filepath.Join(repo, ".git"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	s := New(filepath.Join(t.TempDir(), "checkpoints"))
	s.MaxNestedRepos = 3
	if _, err := s.Snapshot(context.Background(), ws); err == nil {
		t.Fatal("a multi-repo parent folder that also has its own .git must still skip snapshotting")
	}

	// A plain subfolder inside that broad parent must snapshot itself rather than climbing up to the parent.
	sub := filepath.Join(ws, "plain-scratch")
	write(t, filepath.Join(sub, "note.txt"), "hello\n")
	snap, err := s.Snapshot(context.Background(), sub)
	if err != nil {
		t.Fatalf("subfolder inside broad git parent should still snapshot cleanly: %v", err)
	}
	if snap.Dir != evalDir(t, sub) {
		t.Fatalf("snapshot climbed into broad parent %q instead of staying in %q", snap.Dir, sub)
	}
}

func evalDir(t *testing.T, dir string) string {
	t.Helper()
	abs, err := filepath.Abs(dir)
	if err != nil {
		t.Fatal(err)
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		return resolved
	}
	return abs
}

func TestSnapshotRecoversFromStaleStoreIndexLock(t *testing.T) {
	ws := t.TempDir()
	newRepo(t, ws)
	s := New(filepath.Join(t.TempDir(), "checkpoints"))

	first, err := s.Snapshot(context.Background(), ws)
	if err != nil {
		t.Fatalf("first snapshot failed: %v", err)
	}
	if len(first.Roots) != 1 {
		t.Fatalf("expected 1 root, got %d", len(first.Roots))
	}

	// Simulate a previous pre-turn snapshot killed by SIGKILL mid-`git add`, leaving a 0-byte index.lock behind.
	staleLock := filepath.Join(first.Roots[0].Store, "index.lock")
	if err := os.WriteFile(staleLock, nil, 0o600); err != nil {
		t.Fatal(err)
	}

	write(t, filepath.Join(ws, "README.md"), "hello after crash\n")
	second, err := s.Snapshot(context.Background(), ws)
	if err != nil {
		t.Fatalf("snapshot must self-heal stale store index.lock, got: %v", err)
	}
	if second.Roots[0].Tree == first.Roots[0].Tree {
		t.Fatal("expected updated tree after recovering from stale index.lock")
	}
	if exists(staleLock) {
		t.Fatal("stale index.lock must be cleaned up after snapshot")
	}
}

func TestSnapshotNeverRemovesUserRepoIndexLock(t *testing.T) {
	ws := t.TempDir()
	newRepo(t, ws)
	s := New(filepath.Join(t.TempDir(), "checkpoints"))

	userLock := filepath.Join(ws, ".git", "index.lock")
	if err := os.WriteFile(userLock, []byte("user-owned"), 0o600); err != nil {
		t.Fatal(err)
	}
	defer func() { _ = os.Remove(userLock) }()

	if _, err := s.Snapshot(context.Background(), ws); err != nil {
		t.Fatalf("snapshot should read repo without touching user index.lock: %v", err)
	}
	if !exists(userLock) {
		t.Fatal("checkpoint snapshot must never delete the user repository's .git/index.lock")
	}
}
