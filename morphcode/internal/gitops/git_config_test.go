package gitops

import (
	"os"
	"path/filepath"
	"testing"
)

func TestReadGitConfigRemoteURL(t *testing.T) {
	t.Run("standard repo and nested subdirectory", func(t *testing.T) {
		root := t.TempDir()
		gitDir := filepath.Join(root, ".git")
		if err := os.MkdirAll(gitDir, 0o755); err != nil {
			t.Fatal(err)
		}
		cfg := `[core]
	repositoryformatversion = 0
[remote "upstream"]
	url = https://github.com/other/repo.git
[remote "origin"]
	url = git@github.com:anymorph-ai/morph.git
	fetch = +refs/heads/*:refs/remotes/origin/*
`
		if err := os.WriteFile(filepath.Join(gitDir, "config"), []byte(cfg), 0o644); err != nil {
			t.Fatal(err)
		}

		sub := filepath.Join(root, "apple", "Apps")
		if err := os.MkdirAll(sub, 0o755); err != nil {
			t.Fatal(err)
		}

		got, err := readGitConfigRemoteURL(sub, "origin")
		if err != nil {
			t.Fatalf("readGitConfigRemoteURL failed: %v", err)
		}
		if got != "git@github.com:anymorph-ai/morph.git" {
			t.Fatalf("got %q, want git@github.com:anymorph-ai/morph.git", got)
		}

		gotUpstream, err := readGitConfigRemoteURL(root, "upstream")
		if err != nil || gotUpstream != "https://github.com/other/repo.git" {
			t.Fatalf("got upstream %q err=%v", gotUpstream, err)
		}
	})

	t.Run("worktree gitdir file with commondir", func(t *testing.T) {
		base := t.TempDir()
		mainGit := filepath.Join(base, "main", ".git")
		wtGit := filepath.Join(mainGit, "worktrees", "feat-1")
		wtDir := filepath.Join(base, "wt-feat-1")
		if err := os.MkdirAll(wtGit, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.MkdirAll(wtDir, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(mainGit, "config"), []byte("[remote \"origin\"]\n\turl = https://github.com/anymorph-ai/morph\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(wtGit, "commondir"), []byte("../..\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(wtDir, ".git"), []byte("gitdir: "+wtGit+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}

		got, err := readGitConfigRemoteURL(wtDir, "origin")
		if err != nil {
			t.Fatalf("worktree remote failed: %v", err)
		}
		if got != "https://github.com/anymorph-ai/morph" {
			t.Fatalf("got %q, want https://github.com/anymorph-ai/morph", got)
		}
	})

	t.Run("missing remote or non-repo returns error", func(t *testing.T) {
		dir := t.TempDir()
		if _, err := readGitConfigRemoteURL(dir, "origin"); err == nil {
			t.Fatal("expected error for non-git dir")
		}
	})
}
