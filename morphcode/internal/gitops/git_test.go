package gitops

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func initTestRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	ctx := context.Background()
	if _, err := runGit(ctx, dir, "init", "-q"); err != nil {
		t.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "config", "user.email", "test@anymorph.ai"); err != nil {
		t.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "config", "user.name", "Morph Test"); err != nil {
		t.Fatal(err)
	}
	content := strings.Join([]string{
		"line1", "line2", "line3", "line4", "line5",
		"line6", "line7", "line8", "line9", "line10",
		"line11", "line12", "line13", "line14", "line15",
	}, "\n") + "\n"
	if err := os.WriteFile(filepath.Join(dir, "app.txt"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "add", "."); err != nil {
		t.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "commit", "-q", "-m", "initial"); err != nil {
		t.Fatal(err)
	}
	return dir
}

func TestHunkProofRejectsShiftedHunk(t *testing.T) {
	for _, action := range []string{"stage", "unstage", "discard"} {
		t.Run(action, func(t *testing.T) {
			dir, ctx := initTestRepo(t), context.Background()
			path := filepath.Join(dir, "app.txt")
			original, err := os.ReadFile(path)
			if err != nil {
				t.Fatal(err)
			}
			staged := action == "unstage"
			write := func(contents string) {
				if err := os.WriteFile(path, []byte(contents), 0o644); err != nil {
					t.Fatal(err)
				}
				if staged {
					if err := StageFile(ctx, dir, "app.txt", false); err != nil {
						t.Fatal(err)
					}
				}
			}
			lastEdit := strings.Replace(string(original), "line15", "last-edit", 1)
			write(lastEdit)
			shown, err := FileDiff(ctx, dir, "app.txt", staged)
			if err != nil || len(shown.Hunks) != 1 || shown.Hunks[0].HunkProof == "" {
				t.Fatalf("displayed diff: %+v, %v", shown, err)
			}
			write("first-edit" + strings.TrimPrefix(lastEdit, "line1"))
			before, err := FileDiff(ctx, dir, "app.txt", staged)
			if err != nil || len(before.Hunks) != 2 {
				t.Fatalf("current diff: %+v, %v", before, err)
			}
			for _, proof := range []string{"", shown.Hunks[0].HunkProof, before.Hunks[1].HunkProof} {
				if err := ApplyHunk(ctx, dir, "app.txt", 0, action, proof); err == nil {
					t.Fatalf("accepted incorrect proof %q", proof)
				}
			}
			after, err := FileDiff(ctx, dir, "app.txt", staged)
			if err != nil || before.Diff != after.Diff {
				t.Fatalf("diff changed after rejection: %+v, %v", after, err)
			}
			if err := ApplyHunk(ctx, dir, "app.txt", 0, action, after.Hunks[0].HunkProof); err != nil {
				t.Fatalf("valid proof rejected: %v", err)
			}
		})
	}
}
func TestFileDiffAndHunkStageUnstageDiscardAndCommit(t *testing.T) {
	dir := initTestRepo(t)
	ctx := context.Background()

	// Edit two separated regions so git produces 2 distinct hunks.
	edited := strings.Join([]string{
		"line1-edited", "line2", "line3", "line4", "line5",
		"line6", "line7", "line8", "line9", "line10",
		"line11", "line12", "line13", "line14", "line15-edited",
	}, "\n") + "\n"
	if err := os.WriteFile(filepath.Join(dir, "app.txt"), []byte(edited), 0o644); err != nil {
		t.Fatal(err)
	}

	diff, err := FileDiff(ctx, dir, "app.txt", false)
	if err != nil {
		t.Fatalf("FileDiff failed: %v", err)
	}
	if len(diff.Hunks) != 2 {
		t.Fatalf("expected 2 hunks, got %d: %s", len(diff.Hunks), diff.Diff)
	}

	// Stage only hunk 0.
	if err := ApplyHunk(ctx, dir, "app.txt", 0, "stage", diff.Hunks[0].HunkProof); err != nil {
		t.Fatalf("ApplyHunk stage failed: %v", err)
	}
	st, err := Status(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(st.Files) != 1 || !st.Files[0].Staged || !st.Files[0].Unstaged {
		t.Fatalf("expected both staged and unstaged after partial hunk stage: %+v", st.Files)
	}

	// Discard remaining unstaged hunk (hunk 0 of unstaged diff = line15-edited).
	remaining, err := FileDiff(ctx, dir, "app.txt", false)
	if err != nil || len(remaining.Hunks) != 1 {
		t.Fatalf("remaining diff: %+v, %v", remaining, err)
	}
	if err := ApplyHunk(ctx, dir, "app.txt", 0, "discard", remaining.Hunks[0].HunkProof); err != nil {
		t.Fatalf("ApplyHunk discard failed: %v", err)
	}
	raw, _ := os.ReadFile(filepath.Join(dir, "app.txt"))
	if !strings.Contains(string(raw), "line1-edited") || strings.Contains(string(raw), "line15-edited") {
		t.Fatalf("unexpected file contents after discarding second hunk: %s", string(raw))
	}

	// Commit staged hunk 0.
	sha, err := Commit(ctx, dir, "feat: keep first hunk")
	if err != nil || sha == "" {
		t.Fatalf("Commit failed: sha=%q err=%v", sha, err)
	}

	// Untracked file diff + revert.
	if err := os.WriteFile(filepath.Join(dir, "new.txt"), []byte("hello\nworld\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	uDiff, err := FileDiff(ctx, dir, "new.txt", false)
	if err != nil {
		t.Fatalf("untracked FileDiff failed: %v", err)
	}
	if !uDiff.Untracked || len(uDiff.Hunks) != 1 || uDiff.Additions != 2 {
		t.Fatalf("unexpected untracked diff: %+v", uDiff)
	}
	if err := StageFile(ctx, dir, "new.txt", false); err != nil {
		t.Fatal(err)
	}
	if err := RevertFile(ctx, dir, "new.txt"); err != nil {
		t.Fatalf("RevertFile on newly staged file failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "new.txt")); !os.IsNotExist(err) {
		t.Fatalf("expected reverted newly staged file to be removed")
	}
}

func BenchmarkGitStatusClean(b *testing.B) {
	dir := b.TempDir()
	ctx := context.Background()
	for _, args := range [][]string{
		{"init", "-q"},
		{"config", "user.email", "test@anymorph.ai"},
		{"config", "user.name", "Morph Bench"},
	} {
		if _, err := runGit(ctx, dir, args...); err != nil {
			b.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "README.md"), []byte("# Bench\n"), 0o644); err != nil {
		b.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "add", "."); err != nil {
		b.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "commit", "-q", "-m", "init"); err != nil {
		b.Fatal(err)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		st, err := Status(ctx, dir)
		if err != nil || !st.IsRepo {
			b.Fatalf("Status failed: %v", err)
		}
	}
}

func BenchmarkGitStatusDirty(b *testing.B) {
	dir := b.TempDir()
	ctx := context.Background()
	for _, args := range [][]string{
		{"init", "-q"},
		{"config", "user.email", "test@anymorph.ai"},
		{"config", "user.name", "Morph Bench"},
	} {
		if _, err := runGit(ctx, dir, args...); err != nil {
			b.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(dir, "app.go"), []byte("package main\nfunc main(){}\n"), 0o644); err != nil {
		b.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "add", "."); err != nil {
		b.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "commit", "-q", "-m", "init"); err != nil {
		b.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "app.go"), []byte("package main\nfunc main(){ println(\"hi\") }\n"), 0o644); err != nil {
		b.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(dir, "staged.txt"), []byte("staged\n"), 0o644); err != nil {
		b.Fatal(err)
	}
	if _, err := runGit(ctx, dir, "add", "staged.txt"); err != nil {
		b.Fatal(err)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		st, err := Status(ctx, dir)
		if err != nil || len(st.Files) != 2 {
			b.Fatalf("Status failed: %v %+v", err, st)
		}
	}
}

func TestLogCommitsParsesSubjectsAndNumstat(t *testing.T) {
	ctx := context.Background()
	dir := initTestRepo(t)
	configureUser(t, dir)
	commitFile(t, dir, "src/a.go", "package src\n\nfunc A() {}\n", "feat: add a")
	writeTestFile(t, filepath.Join(dir, "src/a.go"), "package src\n\nfunc A() { _ = 1 }\n")
	writeTestFile(t, filepath.Join(dir, "docs/readme.md"), "# docs\nmore\n")
	mustGit(t, dir, "add", ".")
	mustGit(t, dir, "commit", "-q", "-m", "fix: tweak a | with pipes\tand tab")

	commits, err := LogCommits(ctx, dir, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(commits) != 3 {
		t.Fatalf("want 3 commits, got %d: %+v", len(commits), commits)
	}
	top := commits[0]
	if top.Subject != "fix: tweak a | with pipes\tand tab" || top.Author != "Morph Test" {
		t.Fatalf("unexpected top commit %+v", top)
	}
	if len(top.SHA) < 40 || !strings.HasPrefix(top.SHA, top.ShortSHA) || top.ShortSHA == "" {
		t.Fatalf("unexpected sha fields %+v", top)
	}
	if top.FilesChanged != 2 || top.Additions != 3 || top.Deletions != 1 {
		t.Fatalf("unexpected numstat totals %+v", top)
	}
	if !strings.Contains(top.Date, "T") || top.RelativeDate == "" {
		t.Fatalf("date must be ISO-8601 with a relative form: %+v", top)
	}
	if commits[2].Subject != "initial" || commits[2].FilesChanged != 1 || commits[2].Additions != 15 {
		t.Fatalf("unexpected root commit %+v", commits[2])
	}

	limited, err := LogCommits(ctx, dir, 1)
	if err != nil || len(limited) != 1 || limited[0].SHA != top.SHA {
		t.Fatalf("limit 1 should return the newest commit, got %+v %v", limited, err)
	}
	if clamp, err := LogCommits(ctx, dir, 10_000); err != nil || len(clamp) != 3 {
		t.Fatalf("large limits are clamped, got %d %v", len(clamp), err)
	}
}

func TestLogCommitsEmptyRepoAndNonRepo(t *testing.T) {
	ctx := context.Background()
	empty := t.TempDir()
	mustGit(t, empty, "init", "-q")
	commits, err := LogCommits(ctx, empty, 10)
	if err != nil || commits == nil || len(commits) != 0 {
		t.Fatalf("empty repo should give an empty slice, got %#v %v", commits, err)
	}
	if _, err := LogCommits(ctx, t.TempDir(), 10); err == nil {
		t.Fatal("a folder that is not a repository should fail")
	}
}

func TestCommitDiffRootRegularMergeAndValidation(t *testing.T) {
	ctx := context.Background()
	dir := initTestRepo(t)
	configureUser(t, dir)
	root := strings.TrimSpace(mustGit(t, dir, "rev-parse", "HEAD"))
	base := strings.TrimSpace(mustGit(t, dir, "rev-parse", "--abbrev-ref", "HEAD"))

	rootDiff, err := CommitDiff(ctx, dir, root)
	if err != nil {
		t.Fatal(err)
	}
	if rootDiff.Commit.SHA != root || rootDiff.Commit.Subject != "initial" || len(rootDiff.Files) != 1 ||
		rootDiff.Files[0].Status != "A" || rootDiff.Files[0].Additions != 15 || !strings.Contains(rootDiff.Diff, "+line15") {
		t.Fatalf("unexpected root commit diff %+v", rootDiff)
	}

	writeTestFile(t, filepath.Join(dir, "app.txt"), "line1 changed\n")
	writeTestFile(t, filepath.Join(dir, "new.go"), "package main\n")
	mustGit(t, dir, "add", ".")
	mustGit(t, dir, "commit", "-q", "-m", "feat: change")
	change, err := CommitDiff(ctx, dir, "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	if change.Commit.Subject != "feat: change" || len(change.Files) != 2 || change.Commit.FilesChanged != 2 ||
		change.Commit.Additions != 2 || change.Commit.Deletions != 15 {
		t.Fatalf("unexpected change diff %+v", change)
	}
	if !strings.Contains(change.Diff, "+line1 changed") || !strings.Contains(change.Diff, "+package main") {
		t.Fatalf("diff is missing changes:\n%s", change.Diff)
	}

	mustGit(t, dir, "checkout", "-q", "-b", "side", "HEAD~1")
	commitFile(t, dir, "side.txt", "side\n", "feat: side")
	mustGit(t, dir, "checkout", "-q", base)
	mustGit(t, dir, "merge", "-q", "--no-ff", "-m", "merge side", "side")
	merge, err := CommitDiff(ctx, dir, "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	if merge.Commit.Subject != "merge side" || len(merge.Files) != 1 || merge.Files[0].Path != "side.txt" {
		t.Fatalf("a merge commit compares with its first parent, got %+v", merge)
	}

	for _, bad := range []string{"", "--output=/tmp/pwned", "-p", "HEAD main", "HEAD\n", "a..b", "HEAD;rm"} {
		if _, err := CommitDiff(ctx, dir, bad); err == nil {
			t.Fatalf("CommitDiff(%q) should be rejected", bad)
		}
	}
	if _, err := CommitDiff(ctx, dir, "0123456789abcdef0123456789abcdef01234567"); err == nil {
		t.Fatal("unknown commits should fail")
	}
}

func TestCommitDiffCapsLargeDiffOnLineBoundary(t *testing.T) {
	ctx := context.Background()
	dir := initTestRepo(t)
	configureUser(t, dir)
	var b strings.Builder
	for i := 0; i < 30000; i++ {
		b.WriteString("a fairly long line of generated content number ")
		b.WriteString(strings.Repeat("x", 8))
		b.WriteString("\n")
	}
	commitFile(t, dir, "big.txt", b.String(), "chore: big")
	res, err := CommitDiff(ctx, dir, "HEAD")
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Diff) > maxCommitDiffBytes+200 || !strings.Contains(res.Diff, "[diff truncated") {
		t.Fatalf("diff should be capped, got %d bytes", len(res.Diff))
	}
	body := res.Diff[:strings.Index(res.Diff, "\n... [diff truncated")]
	if !strings.HasSuffix(body, "x") {
		t.Fatalf("the cap should end on a whole line, got tail %q", body[len(body)-20:])
	}
	if res.Files[0].Additions != 30000 {
		t.Fatalf("file stats come from the whole commit: %+v", res.Files)
	}
}

func TestWorkingDiffIncludesStagedUnstagedAndUntracked(t *testing.T) {
	ctx := context.Background()
	dir := initTestRepo(t)
	writeTestFile(t, filepath.Join(dir, "app.txt"), "line1 edited\n")
	writeTestFile(t, filepath.Join(dir, "staged.go"), "package main\n")
	mustGit(t, dir, "add", "staged.go")
	writeTestFile(t, filepath.Join(dir, "pkg/new_file.ts"), "console.log('hi')\n")
	diff, err := WorkingDiff(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"+line1 edited", "+package main", "b/pkg/new_file.ts", "+console.log('hi')"} {
		if !strings.Contains(diff, want) {
			t.Fatalf("working diff missing %q:\n%s", want, diff)
		}
	}

	empty := t.TempDir()
	mustGit(t, empty, "init", "-q")
	writeTestFile(t, filepath.Join(empty, "first.py"), "print('x')\n")
	diff, err = WorkingDiff(ctx, empty)
	if err != nil || !strings.Contains(diff, "+print('x')") {
		t.Fatalf("repo without commits should still diff new files, got %q %v", diff, err)
	}
}
