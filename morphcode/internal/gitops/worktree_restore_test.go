package gitops

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRestoreWorktreeModes(t *testing.T) {
	ctx := context.Background()
	_, clone := initRemoteRepo(t)
	clone, err := filepath.EvalSymlinks(clone)
	if err != nil {
		t.Fatal(err)
	}
	head := func(dir string) string { return strings.TrimSpace(mustGit(t, dir, "rev-parse", "HEAD")) }
	branchOf := func(dir string) string {
		out, err := runGit(ctx, dir, "symbolic-ref", "--quiet", "--short", "HEAD")
		if err != nil {
			return ""
		}
		return strings.TrimSpace(out)
	}
	remove := func(path string) {
		t.Helper()
		if err := RemoveWorktree(ctx, clone, path, "", false, false); err != nil {
			t.Fatal(err)
		}
	}
	restore := func(path, branch, commit, base, want string) {
		t.Helper()
		mode, err := RestoreWorktree(ctx, clone, path, branch, commit, base)
		if err != nil || mode != want {
			t.Fatalf("restore %s on %q at %q: mode %q err %v, want %q", path, branch, commit, mode, err, want)
		}
	}

	// The branch is still there: the worktree checks it out again, with what the worktree committed.
	wt, err := CreateWorktree(ctx, clone, "feat/restore", "")
	if err != nil {
		t.Fatal(err)
	}
	if want, _ := DefaultWorktreePath(ctx, clone, "feat/restore"); want != wt {
		t.Fatalf("DefaultWorktreePath = %q, want %q", want, wt)
	}
	commitFile(t, wt, "work.txt", "work\n", "work")
	branch, commit, err := WorktreeState(ctx, wt)
	if err != nil || branch != "feat/restore" || commit != head(wt) {
		t.Fatalf("WorktreeState = %q %q %v", branch, commit, err)
	}
	remove(wt)
	restore(wt, branch, commit, "", RestoredBranch)
	if branchOf(wt) != "feat/restore" || head(wt) != commit {
		t.Fatalf("restored on %q at %s, want feat/restore at %s", branchOf(wt), head(wt), commit)
	}
	// Asking again finds it there.
	restore(wt, branch, commit, "", RestoredExisting)

	// A worktree folder deleted by hand stays registered with git, which a restore clears first.
	if err := os.RemoveAll(wt); err != nil {
		t.Fatal(err)
	}
	restore(wt, branch, commit, "", RestoredBranch)

	// The branch was deleted: it is made again at the worktree's commit.
	remove(wt)
	mustGit(t, clone, "branch", "-D", "feat/restore")
	restore(wt, branch, commit, "", RestoredBranchFromCommit)
	if branchOf(wt) != "feat/restore" || head(wt) != commit {
		t.Fatalf("remade branch on %q at %s, want feat/restore at %s", branchOf(wt), head(wt), commit)
	}

	// Another worktree has the branch: the restore works beside it on the same commit.
	remove(wt)
	other := filepath.Join(clone, ".worktrees", "other")
	mustGit(t, clone, "worktree", "add", other, "feat/restore")
	restore(wt, branch, commit, "", RestoredDetached)
	if branchOf(wt) != "" || head(wt) != commit {
		t.Fatalf("restore beside another worktree on %q at %s", branchOf(wt), head(wt))
	}
	remove(wt)
	remove(other)

	// A detached worktree comes back at its commit.
	restore(wt, "", commit, "", RestoredDetached)
	if branchOf(wt) != "" || head(wt) != commit {
		t.Fatalf("detached restore on %q at %s", branchOf(wt), head(wt))
	}
	remove(wt)

	// Neither the branch nor the commit is left: it starts over from the base.
	mustGit(t, clone, "branch", "-D", "feat/restore")
	restore(wt, "feat/restore", "0123456789abcdef0123456789abcdef01234567", "main", RestoredFresh)
	if branchOf(wt) != "feat/restore" || head(wt) != head(clone) {
		t.Fatalf("fresh restore on %q at %s, want feat/restore at main %s", branchOf(wt), head(wt), head(clone))
	}
	remove(wt)

	// A folder that is not a worktree of the repository, the main checkout, and option-like names are refused.
	stray := filepath.Join(clone, ".worktrees", "stray")
	writeTestFile(t, filepath.Join(stray, "keep.txt"), "mine\n")
	if _, err := RestoreWorktree(ctx, clone, stray, "feat/stray", "", ""); err == nil {
		t.Fatal("restoring over a folder that is not a worktree must fail")
	}
	if data, err := os.ReadFile(filepath.Join(stray, "keep.txt")); err != nil || string(data) != "mine\n" {
		t.Fatalf("a refused restore must leave the folder alone: %q %v", data, err)
	}
	if _, err := RestoreWorktree(ctx, clone, clone, "main", "", ""); err == nil {
		t.Fatal("restoring over the main checkout must fail")
	}
	if _, err := RestoreWorktree(ctx, clone, filepath.Join(clone, ".worktrees", "x"), "--force", "", ""); err == nil {
		t.Fatal("an option-like branch must be refused")
	}
	if _, err := RestoreWorktree(ctx, clone, "relative/path", "feat/x", "", ""); err == nil {
		t.Fatal("a relative path must be refused")
	}
}

func TestCommitReferenced(t *testing.T) {
	ctx := context.Background()
	_, clone := initRemoteRepo(t)
	wt, err := CreateWorktree(ctx, clone, "feat/detach", "")
	if err != nil {
		t.Fatal(err)
	}
	mustGit(t, wt, "checkout", "-q", "--detach")
	_, base, err := WorktreeState(ctx, wt)
	if err != nil {
		t.Fatal(err)
	}
	if ok, err := CommitReferenced(ctx, wt, base); err != nil || !ok {
		t.Fatalf("a commit on a branch is referenced: %v %v", ok, err)
	}
	commitFile(t, wt, "loose.txt", "loose\n", "loose")
	branch, loose, err := WorktreeState(ctx, wt)
	if err != nil || branch != "" {
		t.Fatalf("detached WorktreeState = %q %v", branch, err)
	}
	if ok, err := CommitReferenced(ctx, wt, loose); err != nil || ok {
		t.Fatalf("a detached commit no ref has is not referenced: %v %v", ok, err)
	}
	mustGit(t, clone, "tag", "keep", loose)
	if ok, err := CommitReferenced(ctx, wt, loose); err != nil || !ok {
		t.Fatalf("a tagged commit is referenced: %v %v", ok, err)
	}
	if _, err := CommitReferenced(ctx, wt, "--all"); err == nil {
		t.Fatal("an option-like commit must be refused")
	}
}
