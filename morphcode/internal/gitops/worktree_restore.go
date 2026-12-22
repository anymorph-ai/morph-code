package gitops

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// Ways RestoreWorktree brings a worktree back.
const (
	// RestoredExisting found the worktree already there, put back by an earlier request.
	RestoredExisting = "existing"
	// RestoredBranch checked out the worktree's branch again.
	RestoredBranch = "branch"
	// RestoredBranchFromCommit made the deleted branch again at the worktree's last commit.
	RestoredBranchFromCommit = "branch_from_commit"
	// RestoredBranchFromRemote made the deleted branch again from origin's branch of the same name.
	RestoredBranchFromRemote = "branch_from_remote"
	// RestoredDetached checked out the worktree's commit with no branch, as it was, or because another worktree
	// has its branch.
	RestoredDetached = "detached"
	// RestoredFresh started over from the base: neither the branch nor the commit is left.
	RestoredFresh = "fresh"
)

// worktreePathFor is where CreateWorktree puts branch's worktree in the repository at repoRoot.
func worktreePathFor(repoRoot, branch string) string {
	safeDir := strings.NewReplacer("/", "-", "\\", "-").Replace(strings.TrimSpace(branch))
	return filepath.Join(repoRoot, ".worktrees", safeDir)
}

// DefaultWorktreePath is the folder CreateWorktree makes for branch in the repository at repoDir.
func DefaultWorktreePath(ctx context.Context, repoDir, branch string) (string, error) {
	if err := checkBranchName(branch); err != nil {
		return "", err
	}
	repoRoot, err := repoRootOf(ctx, repoDir)
	if err != nil {
		return "", err
	}
	return worktreePathFor(repoRoot, branch), nil
}

// WorktreeState is the branch checked out in the worktree at dir, empty for a detached HEAD, and its commit.
func WorktreeState(ctx context.Context, dir string) (branch, head string, err error) {
	out, err := runGit(ctx, dir, "rev-parse", "--verify", "HEAD")
	if err != nil {
		return "", "", err
	}
	head = strings.TrimSpace(out)
	if ref, err := runGit(ctx, dir, "symbolic-ref", "--quiet", "--short", "HEAD"); err == nil {
		branch = strings.TrimSpace(ref)
	}
	return branch, head, nil
}

// CommitReferenced reports whether commit is in the history of a local branch, a tag, or a remote-tracking branch,
// so it outlives a worktree that has it checked out with no branch.
func CommitReferenced(ctx context.Context, dir, commit string) (bool, error) {
	if err := validateCommitRef(commit); err != nil {
		return false, err
	}
	out, err := runGit(ctx, dir, "for-each-ref", "--count=1", "--format=%(refname)", "--contains", commit,
		"refs/heads", "refs/tags", "refs/remotes")
	if err != nil {
		return false, err
	}
	return strings.TrimSpace(out) != "", nil
}

// RestoreWorktree brings back a removed worktree of the repository at repoDir at path. It checks out branch when the
// repository still has it, else makes it again at head, else from origin's branch of the same name. Without a branch
// it checks out head. When none of these is left it starts over from base, or the main checkout's commit without
// one. It reports which of these it did. A folder already at path is used when it is a worktree of the repository
// and refused otherwise.
func RestoreWorktree(ctx context.Context, repoDir, path, branch, head, base string) (string, error) {
	path = strings.TrimSpace(path)
	if path == "" || !filepath.IsAbs(path) {
		return "", fmt.Errorf("invalid worktree path %q", path)
	}
	path = filepath.Clean(path)
	branch = strings.TrimSpace(branch)
	if branch != "" {
		if err := checkBranchName(branch); err != nil {
			return "", err
		}
	}
	head = strings.TrimSpace(head)
	if head != "" && validateCommitRef(head) != nil {
		head = ""
	}
	repoRoot, err := repoRootOf(ctx, repoDir)
	if err != nil {
		return "", err
	}
	if samePath(repoRoot, path) {
		return "", errors.New("refusing to restore a worktree over the main checkout")
	}
	// A worktree whose folder was deleted by hand stays registered, which blocks its path and its branch.
	if _, err := runGit(ctx, repoRoot, "worktree", "prune"); err != nil {
		return "", err
	}
	if _, err := os.Lstat(path); err == nil {
		if _, _, err := linkedWorktree(ctx, repoRoot, path); err == nil {
			return RestoredExisting, nil
		}
		return "", fmt.Errorf("%s already exists and is not a worktree of this repository", path)
	}
	if err := excludeWorktrees(ctx, repoRoot); err != nil {
		return "", err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return "", err
	}
	add := func(args ...string) error {
		_, err := runGit(ctx, repoRoot, append([]string{"worktree", "add"}, args...)...)
		return err
	}
	hasHead := head != "" && refExists(ctx, repoRoot, head)

	if branch != "" {
		if BranchExists(ctx, repoRoot, branch) {
			if err := add(path, branch); err == nil {
				return RestoredBranch, nil
			}
			// Another worktree has the branch checked out: work beside it on the same commit.
			start := branch
			if hasHead {
				start = head
			}
			if err := add("--detach", path, start); err != nil {
				return "", err
			}
			return RestoredDetached, nil
		}
		if hasHead {
			if err := add("--no-track", "-b", branch, path, head); err != nil {
				return "", err
			}
			return RestoredBranchFromCommit, nil
		}
		if refExists(ctx, repoRoot, "refs/remotes/origin/"+branch) {
			if err := add("-b", branch, path, "origin/"+branch); err != nil {
				return "", err
			}
			return RestoredBranchFromRemote, nil
		}
		args := []string{"--no-track", "-b", branch, path}
		if start := restoreBase(ctx, repoRoot, base); start != "" {
			args = append(args, start)
		}
		if err := add(args...); err != nil {
			return "", err
		}
		return RestoredFresh, nil
	}
	if hasHead {
		if err := add("--detach", path, head); err != nil {
			return "", err
		}
		return RestoredDetached, nil
	}
	start := restoreBase(ctx, repoRoot, base)
	if start == "" {
		start = "HEAD"
	}
	if err := add("--detach", path, start); err != nil {
		return "", err
	}
	return RestoredFresh, nil
}

// restoreBase is the start point base names in the repository: the local branch, else origin's, else empty for the
// main checkout's commit.
func restoreBase(ctx context.Context, repoRoot, base string) string {
	name := strings.TrimSpace(base)
	if name == "" || strings.HasPrefix(name, "-") {
		return ""
	}
	if BranchExists(ctx, repoRoot, name) {
		return name
	}
	if refExists(ctx, repoRoot, "refs/remotes/origin/"+name) {
		return "origin/" + name
	}
	return ""
}

// checkBranchName refuses a branch name git would read as an option, a range, or a pattern.
func checkBranchName(branch string) error {
	name := strings.TrimSpace(branch)
	if name == "" {
		return errors.New("branch name is required")
	}
	if strings.HasPrefix(name, "-") || strings.Contains(name, "..") || strings.ContainsAny(name, " \t\n~^:?*\\") {
		return fmt.Errorf("invalid branch name %q", name)
	}
	return nil
}
