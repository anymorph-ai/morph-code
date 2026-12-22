package memory

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

func TestResolveRepoKeySharesAcrossGitWorktrees(t *testing.T) {
	tmp := t.TempDir()
	mainRepo := filepath.Join(tmp, "repo-main")
	wtRepo := filepath.Join(tmp, "repo-wt")

	runGit := func(dir string, args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_AUTHOR_NAME=Test",
			"GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=Test",
			"GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, out)
		}
	}

	if err := os.MkdirAll(mainRepo, 0o755); err != nil {
		t.Fatal(err)
	}
	runGit(mainRepo, "init", "-b", "main")
	runGit(mainRepo, "remote", "add", "origin", "git@github.com:Anymorph-AI/Morph.git")
	if err := os.WriteFile(filepath.Join(mainRepo, "README.md"), []byte("hi\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(mainRepo, "add", "README.md")
	runGit(mainRepo, "-c", "commit.gpgsign=false", "commit", "-m", "init")
	runGit(mainRepo, "worktree", "add", "-b", "feat/test", wtRepo)

	k1, label1 := ResolveRepoKey(mainRepo)
	k2, label2 := ResolveRepoKey(wtRepo)
	if k1 == "" || k1 != k2 {
		t.Fatalf("expected identical repoKey across worktrees, got k1=%q k2=%q", k1, k2)
	}
	if !strings.HasPrefix(k1, "morph-") {
		t.Fatalf("expected morph- prefix, got %q", k1)
	}
	if label1 != "github.com/anymorph-ai/morph" || label2 != label1 {
		t.Fatalf("unexpected remote labels: %q vs %q", label1, label2)
	}

	// ProjectChats maps to global ("")
	if rk, _ := ResolveRepoKey("ProjectChats"); rk != "" {
		t.Fatalf("expected ProjectChats -> empty repoKey, got %q", rk)
	}
}

func TestNormalizeGitRemoteVariants(t *testing.T) {
	want := "github.com/anymorph-ai/morph"
	for _, raw := range []string{
		"git@github.com:anymorph-ai/morph.git",
		"https://github.com/Anymorph-AI/Morph.git",
		"https://user:secret@github.com/anymorph-ai/morph",
		"ssh://git@github.com:22/anymorph-ai/morph.git",
	} {
		if got := normalizeGitRemote(raw); got != want {
			t.Fatalf("normalizeGitRemote(%q) = %q, want %q", raw, got, want)
		}
	}
}

func TestMigrateLegacyMemoryMDIsIdempotentAndPreservesBackup(t *testing.T) {
	dataRoot := t.TempDir()
	memberDir := filepath.Join(dataRoot, "members", "aaron")
	projDir := filepath.Join(memberDir, "projects", "proj-1")
	if err := os.MkdirAll(projDir, 0o700); err != nil {
		t.Fatal(err)
	}
	globalMD := filepath.Join(memberDir, "memory.md")
	projMD := filepath.Join(projDir, "memory.md")

	if err := os.WriteFile(globalMD, []byte("- [2026-12-01] Always respond concisely in Korean\n- Avoid emojis in reports\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(projMD, []byte("- Run go test -race ./... before push\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	st, err := OpenStore(MemoryRoot(dataRoot, "aaron"))
	if err != nil {
		t.Fatalf("OpenStore: %v", err)
	}
	defer st.Close()

	n, err := MigrateLegacyMemoryMD(st, dataRoot, "aaron", func(projectID string) string {
		if projectID == "proj-1" {
			return "morph-aabbccddeeff"
		}
		return ""
	})
	if err != nil {
		t.Fatalf("MigrateLegacyMemoryMD: %v", err)
	}
	if n != 3 {
		t.Fatalf("expected 3 imported items, got %d", n)
	}

	// Backup files exist, originals moved.
	if _, err := os.Stat(globalMD + ".migrated.bak"); err != nil {
		t.Fatalf("expected global .migrated.bak: %v", err)
	}
	if _, err := os.Stat(projMD + ".migrated.bak"); err != nil {
		t.Fatalf("expected project .migrated.bak: %v", err)
	}

	items, err := st.ListItems(ItemFilter{Status: StatusActive})
	if err != nil || len(items) != 3 {
		t.Fatalf("expected 3 active items, got %d (err=%v)", len(items), err)
	}
	for _, it := range items {
		if it.Source != SourceLegacyImport || !it.Pinned {
			t.Fatalf("expected legacy_import + pinned, got %+v", it)
		}
	}

	// Second call must be a no-op.
	n2, err := MigrateLegacyMemoryMD(st, dataRoot, "aaron", nil)
	if err != nil || n2 != 0 {
		t.Fatalf("expected idempotent 0 on re-run, got n=%d err=%v", n2, err)
	}
}

func TestResolveRepoKeyTTLCache(t *testing.T) {
	ClearRepoKeyCache()
	defer ClearRepoKeyCache()

	dir := t.TempDir()
	k1, l1 := ResolveRepoKey(dir)
	if k1 == "" || l1 == "" {
		t.Fatalf("expected non-empty repoKey for dir")
	}
	// Populate cache and confirm hit even after directory is removed, then confirm ClearRepoKeyCache clears it.
	if err := os.RemoveAll(dir); err != nil {
		t.Fatal(err)
	}
	k2, l2 := ResolveRepoKey("  " + dir + "  ")
	if k2 != k1 || l2 != l1 {
		t.Fatalf("expected cached hit (%q,%q), got (%q,%q)", k1, l1, k2, l2)
	}
	ClearRepoKeyCache()
	repoKeyCacheMu.RLock()
	cacheLen := len(repoKeyCache)
	repoKeyCacheMu.RUnlock()
	if cacheLen != 0 {
		t.Fatalf("expected empty cache after ClearRepoKeyCache, got %d", cacheLen)
	}
}
