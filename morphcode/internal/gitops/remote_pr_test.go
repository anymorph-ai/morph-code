package gitops

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"unicode/utf8"
)

func mustGit(t *testing.T, dir string, args ...string) string {
	t.Helper()
	out, err := runGit(context.Background(), dir, args...)
	if err != nil {
		t.Fatalf("git %v: %v", args, err)
	}
	return out
}

func writeTestFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
}

func configureUser(t *testing.T, dir string) {
	t.Helper()
	mustGit(t, dir, "config", "user.email", "test@example.com")
	mustGit(t, dir, "config", "user.name", "Morph Test")
	mustGit(t, dir, "config", "commit.gpgsign", "false")
}

// initRemoteRepo makes a bare origin with one commit on main and a clone of it with main tracking origin/main.
func initRemoteRepo(t *testing.T) (origin, clone string) {
	t.Helper()
	root := t.TempDir()
	origin = filepath.Join(root, "origin.git")
	mustGit(t, root, "init", "-q", "--bare", "-b", "main", origin)
	seed := filepath.Join(root, "seed")
	mustGit(t, root, "init", "-q", "-b", "main", seed)
	configureUser(t, seed)
	writeTestFile(t, filepath.Join(seed, "README.md"), "# demo\n")
	writeTestFile(t, filepath.Join(seed, ".gitignore"), ".env\n.env.local\n")
	mustGit(t, seed, "add", ".")
	mustGit(t, seed, "commit", "-q", "-m", "initial")
	mustGit(t, seed, "remote", "add", "origin", origin)
	mustGit(t, seed, "push", "-q", "-u", "origin", "main")
	clone = cloneOf(t, origin, "clone")
	return origin, clone
}

func cloneOf(t *testing.T, origin, name string) string {
	t.Helper()
	dir := filepath.Join(t.TempDir(), name)
	mustGit(t, filepath.Dir(dir), "clone", "-q", origin, dir)
	configureUser(t, dir)
	return dir
}

func commitFile(t *testing.T, dir, rel, content, message string) {
	t.Helper()
	writeTestFile(t, filepath.Join(dir, rel), content)
	mustGit(t, dir, "add", "--", rel)
	mustGit(t, dir, "commit", "-q", "-m", message)
}

func TestStatusRemoteFieldsWithPushFetchPull(t *testing.T) {
	ctx := context.Background()
	origin, a := initRemoteRepo(t)
	b := cloneOf(t, origin, "other")

	st, err := Status(ctx, a)
	if err != nil {
		t.Fatal(err)
	}
	if !st.HasRemote || st.BaseBranch != "main" || st.Ahead != 0 || st.Behind != 0 || st.StashCount != 0 {
		t.Fatalf("unexpected fresh clone status: %+v", st)
	}

	commitFile(t, a, "app.go", "package app\n", "feat: add app")
	if st, _ = Status(ctx, a); st.Ahead != 1 || st.Behind != 0 {
		t.Fatalf("expected 1 ahead of upstream, got ahead=%d behind=%d", st.Ahead, st.Behind)
	}
	out, err := Push(ctx, a, "", "", true, false)
	if err != nil {
		t.Fatalf("Push: %v (%s)", err, out)
	}
	if !strings.Contains(out, "main") {
		t.Fatalf("push output should name the branch: %q", out)
	}
	if st, _ = Status(ctx, a); st.Ahead != 0 {
		t.Fatalf("expected nothing ahead after push, got %d", st.Ahead)
	}

	if _, err := Fetch(ctx, b); err != nil {
		t.Fatalf("Fetch: %v", err)
	}
	if st, _ = Status(ctx, b); st.Behind != 1 {
		t.Fatalf("expected other clone 1 behind after fetch, got %+v", st)
	}
	if _, err := Pull(ctx, b, true); err != nil {
		t.Fatalf("Pull: %v", err)
	}
	if _, err := os.Stat(filepath.Join(b, "app.go")); err != nil {
		t.Fatalf("pulled file missing: %v", err)
	}

	writeTestFile(t, filepath.Join(b, "README.md"), "# changed\n")
	if _, err := StashPush(ctx, b, "wip readme", false); err != nil {
		t.Fatal(err)
	}
	if st, _ = Status(ctx, b); st.StashCount != 1 || len(st.Files) != 0 {
		t.Fatalf("expected one stash and a clean tree, got stash=%d files=%+v", st.StashCount, st.Files)
	}
}

func TestPushRejectsDetachedHeadAndOptionLikeNames(t *testing.T) {
	ctx := context.Background()
	_, a := initRemoteRepo(t)
	if _, err := Push(ctx, a, "--receive-pack=evil", "main", false, false); err == nil {
		t.Fatal("expected option-like remote to be rejected")
	}
	mustGit(t, a, "checkout", "-q", "--detach")
	if _, err := Push(ctx, a, "", "", false, false); err == nil || !strings.Contains(err.Error(), "detached") {
		t.Fatalf("expected detached HEAD error, got %v", err)
	}
}

func TestStashPushListPopIncludesUntracked(t *testing.T) {
	ctx := context.Background()
	_, dir := initRemoteRepo(t)
	writeTestFile(t, filepath.Join(dir, "README.md"), "# edited\n")
	writeTestFile(t, filepath.Join(dir, "notes.txt"), "draft\n")

	if _, err := StashPush(ctx, dir, "before refactor", true); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "notes.txt")); !os.IsNotExist(err) {
		t.Fatal("untracked file should be stashed")
	}
	list, err := StashList(ctx, dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(list) != 1 || list[0].Ref != "stash@{0}" || !strings.Contains(list[0].Message, "before refactor") {
		t.Fatalf("unexpected stash list: %+v", list)
	}
	if _, err := StashPop(ctx, dir); err != nil {
		t.Fatal(err)
	}
	if data, _ := os.ReadFile(filepath.Join(dir, "notes.txt")); string(data) != "draft\n" {
		t.Fatalf("untracked file not restored: %q", data)
	}
	if list, _ = StashList(ctx, dir); len(list) != 0 {
		t.Fatalf("expected empty stash list after pop, got %+v", list)
	}
}

func TestCommitWithOptionsAmend(t *testing.T) {
	ctx := context.Background()
	_, dir := initRemoteRepo(t)
	writeTestFile(t, filepath.Join(dir, "a.txt"), "a\n")
	mustGit(t, dir, "add", "a.txt")
	first, err := CommitWithOptions(ctx, dir, "feat: add a", false)
	if err != nil || first == "" {
		t.Fatalf("commit: %q %v", first, err)
	}
	writeTestFile(t, filepath.Join(dir, "b.txt"), "b\n")
	mustGit(t, dir, "add", "b.txt")
	amended, err := CommitWithOptions(ctx, dir, "", true)
	if err != nil {
		t.Fatalf("amend without message: %v", err)
	}
	if amended == first {
		t.Fatal("amend should rewrite the commit")
	}
	if subject := strings.TrimSpace(mustGit(t, dir, "log", "-1", "--format=%s")); subject != "feat: add a" {
		t.Fatalf("amend --no-edit should keep the subject, got %q", subject)
	}
	if _, err := CommitWithOptions(ctx, dir, "feat: add a and b", true); err != nil {
		t.Fatal(err)
	}
	if subject := strings.TrimSpace(mustGit(t, dir, "log", "-1", "--format=%s")); subject != "feat: add a and b" {
		t.Fatalf("amend with message should reword, got %q", subject)
	}
	if count := strings.TrimSpace(mustGit(t, dir, "rev-list", "--count", "HEAD")); count != "2" {
		t.Fatalf("amend should not add commits, got %s", count)
	}
	if _, err := CommitWithOptions(ctx, dir, " ", false); err == nil {
		t.Fatal("a plain commit still needs a message")
	}
}

func TestBranchDiffAgainstDefaultBaseAndTruncation(t *testing.T) {
	ctx := context.Background()
	_, dir := initRemoteRepo(t)
	mustGit(t, dir, "checkout", "-q", "-b", "feature/login")
	commitFile(t, dir, "src/login.go", "package src\n\nfunc Login() {}\n", "feat: login")
	writeTestFile(t, filepath.Join(dir, "README.md"), "# demo\nmore\n")
	mustGit(t, dir, "commit", "-q", "-am", "docs: readme")

	diff, err := BranchDiff(ctx, dir, "")
	if err != nil {
		t.Fatal(err)
	}
	if diff.BaseBranch != "main" || diff.HeadBranch != "feature/login" || diff.Ahead != 2 || diff.Behind != 0 {
		t.Fatalf("unexpected branch diff header: %+v", diff)
	}
	byPath := map[string]string{}
	for _, f := range diff.Files {
		byPath[f.Path] = f.Status
	}
	if byPath["src/login.go"] != "A" || byPath["README.md"] != "M" || len(diff.Files) != 2 {
		t.Fatalf("unexpected files: %+v", diff.Files)
	}
	for _, f := range diff.Files {
		if f.Path == "src/login.go" && f.Additions != 3 {
			t.Fatalf("expected 3 added lines, got %+v", f)
		}
	}
	if !strings.Contains(diff.Diff, "+func Login() {}") {
		t.Fatalf("diff missing content: %s", diff.Diff)
	}

	if _, err := BranchDiff(ctx, dir, "does-not-exist"); err == nil {
		t.Fatal("expected unknown base error")
	}

	big := strings.Repeat("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcde\n", 10000)
	commitFile(t, dir, "big.txt", big, "chore: big file")
	diff, err = BranchDiff(ctx, dir, "origin/main")
	if err != nil {
		t.Fatal(err)
	}
	if diff.BaseBranch != "origin/main" || len(diff.Diff) > maxBranchDiffBytes+200 || !strings.Contains(diff.Diff, "[diff truncated") {
		t.Fatalf("expected truncated diff against origin/main, base=%s len=%d", diff.BaseBranch, len(diff.Diff))
	}
}

func TestGenerateCommitMessage(t *testing.T) {
	ctx := context.Background()
	_, dir := initRemoteRepo(t)

	if _, err := GenerateCommitMessage(ctx, dir, false); err == nil {
		t.Fatal("expected an error for a clean tree")
	}

	writeTestFile(t, filepath.Join(dir, "internal/gitops/remote.go"), "package gitops\n\nfunc Push() {}\n")
	writeTestFile(t, filepath.Join(dir, "internal/gitops/remote_test.go"), "package gitops\n")
	msg, err := GenerateCommitMessage(ctx, dir, false)
	if err != nil {
		t.Fatal(err)
	}
	subject, body, _ := strings.Cut(msg, "\n\n")
	if subject != "feat(gitops): add remote.go and remote_test.go" {
		t.Fatalf("unexpected subject %q", subject)
	}
	if !strings.Contains(body, "- Add internal/gitops/remote.go (+3)") {
		t.Fatalf("unexpected body %q", body)
	}

	if _, err := GenerateCommitMessage(ctx, dir, true); err == nil {
		t.Fatal("stagedOnly with nothing staged should fail")
	}
	writeTestFile(t, filepath.Join(dir, "README.md"), "# demo\nusage\n")
	mustGit(t, dir, "add", "README.md")
	msg, err = GenerateCommitMessage(ctx, dir, true)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(msg, "docs: update README.md\n\n- Update README.md (+1/-0)") {
		t.Fatalf("unexpected staged docs message %q", msg)
	}
}

func TestCreateWorktreeWithOptionsCopiesEnvAndRunsSetup(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)
	writeTestFile(t, filepath.Join(repo, ".env"), "API_KEY=local\n")
	outside := filepath.Join(t.TempDir(), "secret.env")
	writeTestFile(t, outside, "STOLEN=1\n")
	if err := os.Symlink(outside, filepath.Join(repo, ".env.local")); err != nil {
		t.Fatal(err)
	}
	writeTestFile(t, filepath.Join(repo, ".morph/setup.sh"), "#!/bin/sh\necho setup ran in \"$PWD\"\ntouch .setup-done\n")
	if err := os.Chmod(filepath.Join(repo, ".morph/setup.sh"), 0o755); err != nil {
		t.Fatal(err)
	}

	if _, _, err := CreateWorktreeWithOptions(ctx, repo, "feat/x", "no-such-base", true, ""); err == nil {
		t.Fatal("expected missing base branch error")
	}

	wt, output, err := CreateWorktreeWithOptions(ctx, repo, "feat/x", "main", true, "")
	if err != nil {
		t.Fatalf("CreateWorktreeWithOptions: %v (%s)", err, output)
	}
	info, err := os.Stat(filepath.Join(wt, ".env"))
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf(".env should be copied with 0600, got %v %v", info, err)
	}
	if _, err := os.Lstat(filepath.Join(wt, ".env.local")); !os.IsNotExist(err) {
		t.Fatal("symlinked .env.local must not be copied")
	}
	if !strings.Contains(output, "setup ran in") {
		t.Fatalf("setup output missing: %q", output)
	}
	if _, err := os.Stat(filepath.Join(wt, ".setup-done")); err != nil {
		t.Fatal("setup script should run inside the worktree")
	}

	wt2, output, err := CreateWorktreeWithOptions(ctx, repo, "feat/y", "", false, "echo failing; exit 3")
	if !errors.Is(err, ErrSetupFailed) || wt2 == "" || !strings.Contains(output, "failing") {
		t.Fatalf("expected kept worktree with setup failure, got wt=%q out=%q err=%v", wt2, output, err)
	}
	if _, err := os.Stat(filepath.Join(wt2, ".env")); !os.IsNotExist(err) {
		t.Fatal("copyEnv=false must not copy .env")
	}
}

func TestApplyWorktreeToMainModesAndRemoveWorktree(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)

	wt, err := CreateWorktree(ctx, repo, "feat/merge", "main")
	if err != nil {
		t.Fatal(err)
	}
	commitFile(t, wt, "merged.txt", "merged\n", "feat: merged file")

	writeTestFile(t, filepath.Join(repo, "README.md"), "# dirty\n")
	if _, err := ApplyWorktreeToMain(ctx, repo, wt, "", "merge"); err == nil || !strings.Contains(err.Error(), "uncommitted") {
		t.Fatalf("expected dirty main refusal, got %v", err)
	}
	mustGit(t, repo, "checkout", "--", "README.md")

	if _, err := ApplyWorktreeToMain(ctx, repo, repo, "", "merge"); err == nil || !strings.Contains(err.Error(), "main checkout") {
		t.Fatalf("expected main checkout refusal, got %v", err)
	}
	if _, err := ApplyWorktreeToMain(ctx, repo, wt, "", "rebase-everything"); err == nil {
		t.Fatal("expected unsupported mode error")
	}
	if _, err := ApplyWorktreeToMain(ctx, repo, wt, "main", "merge"); err != nil {
		t.Fatalf("merge: %v", err)
	}
	if parents := strings.Fields(mustGit(t, repo, "log", "-1", "--format=%P")); len(parents) != 2 {
		t.Fatalf("expected a merge commit, parents=%v", parents)
	}

	sq, err := CreateWorktree(ctx, repo, "feat/squash", "main")
	if err != nil {
		t.Fatal(err)
	}
	commitFile(t, sq, "squashed.txt", "one\n", "wip 1")
	commitFile(t, sq, "squashed.txt", "one\ntwo\n", "wip 2")
	if _, err := ApplyWorktreeToMain(ctx, repo, sq, "", "squash"); err != nil {
		t.Fatalf("squash: %v", err)
	}
	if staged := mustGit(t, repo, "diff", "--cached", "--name-only"); strings.TrimSpace(staged) != "squashed.txt" {
		t.Fatalf("squash should stage the branch's changes, got %q", staged)
	}
	mustGit(t, repo, "commit", "-q", "-m", "feat: squashed")

	patchWT, err := CreateWorktree(ctx, repo, "feat/patch", "main")
	if err != nil {
		t.Fatal(err)
	}
	commitFile(t, patchWT, "committed.txt", "c\n", "feat: committed")
	writeTestFile(t, filepath.Join(patchWT, "README.md"), "# patched\n")
	writeTestFile(t, filepath.Join(patchWT, "untracked.txt"), "u\n")
	mustGit(t, patchWT, "add", "README.md")
	if _, err := ApplyWorktreeToMain(ctx, repo, patchWT, "", "patch"); err != nil {
		t.Fatalf("patch: %v", err)
	}
	for rel, want := range map[string]string{"README.md": "# patched\n", "untracked.txt": "u\n", "committed.txt": "c\n"} {
		if data, _ := os.ReadFile(filepath.Join(repo, rel)); string(data) != want {
			t.Fatalf("patch mode: %s = %q, want %q", rel, data, want)
		}
	}
	if staged := mustGit(t, patchWT, "diff", "--cached", "--name-only"); strings.TrimSpace(staged) != "README.md" {
		t.Fatalf("patch mode must leave the worktree's index alone, got %q", staged)
	}

	if err := RemoveWorktree(ctx, repo, repo, "", true, true); err == nil {
		t.Fatal("removing the main checkout must be refused")
	}
	if err := RemoveWorktree(ctx, repo, patchWT, "", true, false); err == nil {
		t.Fatal("a dirty worktree should need force")
	}
	if err := RemoveWorktree(ctx, repo, patchWT, "", true, true); err != nil {
		t.Fatalf("force remove: %v", err)
	}
	if _, err := os.Stat(patchWT); !os.IsNotExist(err) || BranchExists(ctx, repo, "feat/patch") {
		t.Fatal("worktree folder and branch should be gone")
	}
	if err := RemoveWorktree(ctx, repo, wt, "", false, false); err != nil {
		t.Fatalf("remove merged worktree: %v", err)
	}
	if !BranchExists(ctx, repo, "feat/merge") {
		t.Fatal("deleteBranch=false must keep the branch")
	}
}

// fakeGH writes a stand-in for the GitHub CLI that answers pr view, create and merge from files in its folder.
func fakeGH(t *testing.T) (dir string) {
	t.Helper()
	dir = t.TempDir()
	script := `#!/bin/sh
state="$(dirname "$0")"
echo "$@" >> "$state/calls.log"
case "$1 $2" in
"pr view")
  if [ -f "$state/created" ]; then cat "$state/pr.json"; else echo 'no pull requests found for branch "feat/pr"' >&2; exit 1; fi ;;
"pr create")
  touch "$state/created"; echo "https://github.com/acme/demo/pull/7" ;;
"pr merge")
  sed 's/"OPEN"/"MERGED"/' "$state/pr.json" > "$state/pr.tmp" && mv "$state/pr.tmp" "$state/pr.json"; echo "Merged pull request #7" ;;
esac
`
	writeTestFile(t, filepath.Join(dir, "gh"), script)
	if err := os.Chmod(filepath.Join(dir, "gh"), 0o755); err != nil {
		t.Fatal(err)
	}
	pr := `{"number":7,"title":"feat: pr","state":"OPEN","url":"https://github.com/acme/demo/pull/7","baseRefName":"main","headRefName":"feat/pr","isDraft":true,"mergeable":"MERGEABLE","reviewDecision":"REVIEW_REQUIRED","statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://ci/1"},{"__typename":"StatusContext","context":"deploy","state":"PENDING","targetUrl":"https://ci/2"}]}`
	writeTestFile(t, filepath.Join(dir, "pr.json"), pr)
	return dir
}

func TestPRStatusCreateAndMergeThroughGH(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)

	previous := ghBinary
	t.Cleanup(func() { ghBinary = previous })

	ghBinary = "morph-test-missing-gh"
	if available, pr, err := PRStatus(ctx, repo); available || pr != nil || err != nil {
		t.Fatalf("missing gh should be unavailable, got %v %v %v", available, pr, err)
	}

	state := fakeGH(t)
	ghBinary = filepath.Join(state, "gh")
	available, pr, err := PRStatus(ctx, repo)
	if !available || pr != nil || err != nil {
		t.Fatalf("no PR yet should be available with nil pr, got %v %v %v", available, pr, err)
	}

	pr, err = CreatePR(ctx, repo, "feat: pr", "body text", "main", true)
	if err != nil {
		t.Fatal(err)
	}
	if pr.Number != 7 || !pr.IsDraft || pr.ReviewStatus != "REVIEW_REQUIRED" || len(pr.Checks) != 2 {
		t.Fatalf("unexpected pr: %+v", pr)
	}
	if pr.Checks[0].Conclusion != "SUCCESS" || pr.Checks[1].Name != "deploy" || pr.Checks[1].Status != "IN_PROGRESS" {
		t.Fatalf("unexpected checks: %+v", pr.Checks)
	}

	out, merged, err := MergePR(ctx, repo, 0, "", true)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(out, "Merged") || merged == nil || merged.State != "MERGED" {
		t.Fatalf("unexpected merge result %q %+v", out, merged)
	}
	if _, _, err := MergePR(ctx, repo, 7, "octopus", false); err == nil {
		t.Fatal("expected unsupported merge method error")
	}

	calls, _ := os.ReadFile(filepath.Join(state, "calls.log"))
	for _, want := range []string{"pr create --title feat: pr --body body text --base main --draft", "pr merge 7 --squash --delete-branch"} {
		if !strings.Contains(string(calls), want) {
			t.Fatalf("gh calls missing %q:\n%s", want, calls)
		}
	}
}

func TestActionsRunIDFromDetailsURL(t *testing.T) {
	cases := map[string]int64{
		"https://github.com/acme/demo/actions/runs/123456/job/789":            123456,
		"https://github.com/acme/demo/actions/runs/42":                        42,
		"https://github.com/acme/demo/actions/runs/42?check_suite_focus=true": 42,
		"https://ci.example.com/build/9":                                      0,
		"":                                                                    0,
		"https://github.com/acme/demo/actions/runs/notanumber":                0,
	}
	for url, want := range cases {
		if got := actionsRunID(url); got != want {
			t.Fatalf("actionsRunID(%q) = %d, want %d", url, got, want)
		}
	}
}

// fakeGHDetails writes a stand-in GitHub CLI for pull request details, review threads, CI logs and replies. Files in
// its folder switch its behaviour: graphql_fail fails every GraphQL call, failed_empty makes --log-failed print
// nothing, all_green answers a pull request whose checks all passed.
func fakeGHDetails(t *testing.T) (dir string) {
	t.Helper()
	dir = t.TempDir()
	script := `#!/bin/sh
state="$(dirname "$0")"
printf '%s\n' "$*" >> "$state/calls.log"
case "$1 $2" in
"pr view")
  case "$*" in *" 999 "*) echo 'GraphQL: Could not resolve to a PullRequest with the number of 999. (repository.pullRequest)' >&2; exit 1 ;; esac
  if [ -f "$state/all_green" ]; then cat "$state/pr_green.json"; else cat "$state/pr_detail.json"; fi ;;
"repo view")
  if [ -f "$state/graphql_fail" ]; then echo 'HTTP 502: bad gateway' >&2; exit 1; fi
  echo '{"nameWithOwner":"acme/demo"}' ;;
"api graphql")
  if [ -f "$state/graphql_fail" ]; then echo 'HTTP 502: bad gateway' >&2; exit 1; fi
  case "$*" in
  *addPullRequestReviewThreadReply*) echo '{"data":{"addPullRequestReviewThreadReply":{"comment":{"id":"PRRC_new"}}}}' ;;
  *resolveReviewThread*) echo '{"data":{"resolveReviewThread":{"thread":{"id":"PRRT_1","isResolved":true}}}}' ;;
  *) cat "$state/threads.json" ;;
  esac ;;
"run view")
  case "$*" in
  *--log-failed*) if [ ! -f "$state/failed_empty" ]; then cat "$state/failed.log"; fi ;;
  *--log*) cat "$state/full.log" ;;
  esac ;;
"pr comment")
  echo "https://github.com/acme/demo/pull/7#issuecomment-1" ;;
esac
`
	writeTestFile(t, filepath.Join(dir, "gh"), script)
	if err := os.Chmod(filepath.Join(dir, "gh"), 0o755); err != nil {
		t.Fatal(err)
	}
	pr := `{"number":7,"title":"feat: details","body":"Implements the details view.","state":"OPEN","url":"https://github.com/acme/demo/pull/7","baseRefName":"main","headRefName":"feat/details","isDraft":false,"mergeable":"MERGEABLE","reviewDecision":"CHANGES_REQUESTED",
"statusCheckRollup":[
 {"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","detailsUrl":"https://github.com/acme/demo/actions/runs/555/job/1"},
 {"__typename":"StatusContext","context":"deploy","state":"FAILURE","targetUrl":"https://vercel.example.com/deploy/1"},
 {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://github.com/acme/demo/actions/runs/123456/job/789"}],
"comments":[{"id":"IC_1","author":{"login":"octocat"},"body":"Looks close.","createdAt":"2026-11-30T10:00:00Z","url":"https://github.com/acme/demo/pull/7#issuecomment-1"}]}`
	writeTestFile(t, filepath.Join(dir, "pr_detail.json"), pr)
	green := strings.Replace(strings.Replace(pr, `"state":"FAILURE"`, `"state":"SUCCESS"`, 1), `"conclusion":"FAILURE"`, `"conclusion":"SUCCESS"`, 1)
	writeTestFile(t, filepath.Join(dir, "pr_green.json"), green)
	threads := `{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
 {"id":"PRRT_1","path":"internal/api.go","line":42,"originalLine":40,"isResolved":false,"comments":{"nodes":[
   {"id":"PRRC_1","author":{"login":"reviewer"},"body":"Handle the error here.","createdAt":"2026-11-30T11:00:00Z","url":"https://github.com/acme/demo/pull/7#discussion_r1"},
   {"id":"PRRC_2","author":null,"body":"Ghost reply","createdAt":"2026-11-30T12:00:00Z","url":""}]}},
 {"id":"PRRT_2","path":"README.md","line":null,"originalLine":3,"isResolved":true,"comments":{"nodes":[]}}]}}}}}`
	writeTestFile(t, filepath.Join(dir, "threads.json"), threads)
	var failed strings.Builder
	for i := 1; i <= 20; i++ {
		failed.WriteString("build\tRun tests\t2026-11-30T10:00:00Z \x1b[31mfailed line ")
		failed.WriteString(strconv.Itoa(i))
		failed.WriteString("\x1b[0m\n")
	}
	writeTestFile(t, filepath.Join(dir, "failed.log"), failed.String())
	writeTestFile(t, filepath.Join(dir, "full.log"), "build\tSetup\tok\nbuild\tRun tests\tFULL LOG TAIL\n")
	return dir
}

func useGH(t *testing.T, path string) {
	t.Helper()
	previous := ghBinary
	t.Cleanup(func() { ghBinary = previous })
	ghBinary = path
}

func TestPRDetailsReadsMetadataThreadsAndComments(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)
	state := fakeGHDetails(t)
	useGH(t, filepath.Join(state, "gh"))

	details, err := PRDetails(ctx, repo, 7)
	if err != nil {
		t.Fatal(err)
	}
	if details.PR.Number != 7 || details.Body != "Implements the details view." || details.PR.ReviewStatus != "CHANGES_REQUESTED" {
		t.Fatalf("unexpected metadata %+v", details)
	}
	if len(details.PR.Checks) != 3 || details.PR.Checks[0].RunID != 555 || details.PR.Checks[2].RunID != 123456 || details.PR.Checks[1].RunID != 0 {
		t.Fatalf("check run IDs must come from Actions URLs: %+v", details.PR.Checks)
	}
	if len(details.IssueComments) != 1 || details.IssueComments[0].Author != "octocat" || details.IssueComments[0].ID != "IC_1" {
		t.Fatalf("unexpected issue comments %+v", details.IssueComments)
	}
	if len(details.ReviewThreads) != 2 {
		t.Fatalf("want 2 review threads, got %+v", details.ReviewThreads)
	}
	first := details.ReviewThreads[0]
	if first.ID != "PRRT_1" || first.Path != "internal/api.go" || first.Line != 42 || first.IsResolved || len(first.Comments) != 2 ||
		first.Comments[0].Author != "reviewer" || first.Comments[1].Author != "" {
		t.Fatalf("unexpected first thread %+v", first)
	}
	if second := details.ReviewThreads[1]; second.Line != 3 || !second.IsResolved || second.Comments == nil {
		t.Fatalf("an outdated thread falls back to its original line, with an empty comment list: %+v", second)
	}
	calls, _ := os.ReadFile(filepath.Join(state, "calls.log"))
	for _, want := range []string{"pr view 7 --json number,title,state,url,baseRefName,headRefName,isDraft,mergeable,reviewDecision,statusCheckRollup,body,comments", "-f owner=acme", "-f name=demo", "-F number=7"} {
		if !strings.Contains(string(calls), want) {
			t.Fatalf("gh calls missing %q:\n%s", want, calls)
		}
	}

	// GraphQL failing keeps the metadata and comments.
	writeTestFile(t, filepath.Join(state, "graphql_fail"), "")
	details, err = PRDetails(ctx, repo, 0)
	if err != nil {
		t.Fatalf("a GraphQL failure must not fail the whole call: %v", err)
	}
	if details.ReviewThreads == nil || len(details.ReviewThreads) != 0 || len(details.IssueComments) != 1 || details.PR.Number != 7 {
		t.Fatalf("unexpected degraded details %+v", details)
	}

	if _, err := PRDetails(ctx, repo, 999); !errors.Is(err, ErrNoPullRequest) {
		t.Fatalf("unknown PR should be ErrNoPullRequest, got %v", err)
	}
	ghBinary = "morph-test-missing-gh"
	if _, err := PRDetails(ctx, repo, 7); !errors.Is(err, ErrGHUnavailable) {
		t.Fatalf("missing gh should be ErrGHUnavailable, got %v", err)
	}
}

func TestPRCILogsSelectsFailingCheckTailsAndFallsBack(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)
	state := fakeGHDetails(t)
	useGH(t, filepath.Join(state, "gh"))

	logs, err := PRCILogs(ctx, repo, 0, "", 5)
	if err != nil {
		t.Fatal(err)
	}
	if !logs.OK || logs.Check != "build" || logs.RunID != 123456 || !logs.Truncated {
		t.Fatalf("the first failing Actions check should be read: %+v", logs)
	}
	lines := strings.Split(logs.Log, "\n")
	if len(lines) != 5 || !strings.HasSuffix(lines[4], "failed line 20") || !strings.HasSuffix(lines[0], "failed line 16") {
		t.Fatalf("want the last 5 lines, got %q", logs.Log)
	}
	if strings.Contains(logs.Log, "\x1b[") {
		t.Fatalf("color codes should be stripped: %q", logs.Log)
	}

	full, err := PRCILogs(ctx, repo, 7, "", 0)
	if err != nil || full.Truncated || strings.Count(full.Log, "\n") != 19 {
		t.Fatalf("20 lines fit the default tail: %+v %v", full, err)
	}

	writeTestFile(t, filepath.Join(state, "failed_empty"), "")
	fallback, err := PRCILogs(ctx, repo, 7, "build", 0)
	if err != nil || !strings.Contains(fallback.Log, "FULL LOG TAIL") {
		t.Fatalf("an empty --log-failed falls back to --log: %+v %v", fallback, err)
	}
	named, err := PRCILogs(ctx, repo, 7, "LINT", 0)
	if err != nil || named.Check != "lint" || named.RunID != 555 {
		t.Fatalf("a named check is read even when it passed: %+v %v", named, err)
	}
	if _, err := PRCILogs(ctx, repo, 7, "nope", 0); !errors.Is(err, ErrCheckNotFound) {
		t.Fatalf("unknown check should be ErrCheckNotFound, got %v", err)
	}
	if _, err := PRCILogs(ctx, repo, 7, "deploy", 0); !errors.Is(err, ErrCheckHasNoRun) {
		t.Fatalf("a non-Actions check should be ErrCheckHasNoRun, got %v", err)
	}
	if _, err := PRCILogs(ctx, repo, 999, "", 0); !errors.Is(err, ErrNoPullRequest) {
		t.Fatalf("unknown PR should be ErrNoPullRequest, got %v", err)
	}
	writeTestFile(t, filepath.Join(state, "all_green"), "")
	if _, err := PRCILogs(ctx, repo, 7, "", 0); !errors.Is(err, ErrNoFailingCheck) {
		t.Fatalf("all green should be ErrNoFailingCheck, got %v", err)
	}
	calls, _ := os.ReadFile(filepath.Join(state, "calls.log"))
	for _, want := range []string{"run view 123456 --log-failed", "run view 123456 --log", "run view 555 --log-failed"} {
		if !strings.Contains(string(calls), want) {
			t.Fatalf("gh calls missing %q:\n%s", want, calls)
		}
	}
}

func TestTailLogCapsBytesOnLineBoundary(t *testing.T) {
	var b strings.Builder
	for i := 0; i < 200; i++ {
		b.WriteString(strings.Repeat("가", 100))
		b.WriteString(strconv.Itoa(i))
		b.WriteString("\n")
	}
	out, truncated := tailLog(b.String(), 300, maxCILogBytes)
	if !truncated || len(out) > maxCILogBytes || !strings.HasSuffix(out, "199") || !strings.HasPrefix(out, "가") {
		t.Fatalf("byte cap should keep whole trailing lines, got %d bytes truncated=%v prefix=%q", len(out), truncated, out[:6])
	}
	one, truncated := tailLog(strings.Repeat("é", maxCILogBytes), 10, maxCILogBytes)
	if !truncated || len(one) > maxCILogBytes || !utf8.ValidString(one) {
		t.Fatalf("a single huge line should be cut to valid UTF-8, got %d bytes", len(one))
	}
}

func TestPRReplyRepliesResolvesAndComments(t *testing.T) {
	ctx := context.Background()
	_, repo := initRemoteRepo(t)
	state := fakeGHDetails(t)
	useGH(t, filepath.Join(state, "gh"))

	if err := PRReply(ctx, repo, 7, "PRRT_1", "Fixed in abc123.", true); err != nil {
		t.Fatal(err)
	}
	if err := PRReply(ctx, repo, 7, "", "-looks good", false); err != nil {
		t.Fatal(err)
	}
	if err := PRReply(ctx, repo, 0, "PRRT_2", "", true); err != nil {
		t.Fatal(err)
	}
	if err := PRReply(ctx, repo, 7, "", "  ", false); err == nil {
		t.Fatal("an empty comment should be rejected")
	}
	if err := PRReply(ctx, repo, 7, "PRRT_1", "", false); err == nil {
		t.Fatal("a thread reply needs a body or resolve")
	}
	calls, _ := os.ReadFile(filepath.Join(state, "calls.log"))
	for _, want := range []string{"addPullRequestReviewThreadReply", "-f threadId=PRRT_1", "-f body=Fixed in abc123.", "resolveReviewThread", "-f threadId=PRRT_2", "pr comment 7 --body=-looks good"} {
		if !strings.Contains(string(calls), want) {
			t.Fatalf("gh calls missing %q:\n%s", want, calls)
		}
	}
	if strings.Count(string(calls), "resolveReviewThread") != 2 {
		t.Fatalf("resolve should run once per resolving call:\n%s", calls)
	}
}
