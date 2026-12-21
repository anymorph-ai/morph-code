package gitops

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	// remoteTimeout bounds a push, pull or fetch, which waits on the network.
	remoteTimeout = 30 * time.Second
	// setupTimeout bounds a new worktree's setup script.
	setupTimeout = 60 * time.Second
	// maxBranchDiffBytes caps the branch diff a client receives.
	maxBranchDiffBytes = 512 * 1024
	// maxSetupOutputBytes caps the setup script output a client receives.
	maxSetupOutputBytes = 64 * 1024
)

// ghBinary is the GitHub CLI the PR functions run. Tests point it at a stand-in script.
var ghBinary = "gh"

// ErrSetupFailed marks a worktree that was created but whose setup script failed, so a caller can keep the
// worktree and show the script's output.
var ErrSetupFailed = errors.New("worktree setup script failed")

// envFilesToCopy are the repository's top-level environment files a new worktree gets a copy of.
var envFilesToCopy = []string{".env", ".env.local", ".env.development"}

// runGitCombined runs git with prompts turned off and returns its stdout and stderr together, since push, pull and
// fetch report progress on stderr.
func runGitCombined(ctx context.Context, dir string, timeout time.Duration, args ...string) (string, error) {
	gitBin, err := GitBinary()
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, gitBin, append([]string{"-C", dir}, args...)...)
	cmd.Env = append(os.Environ(), "GIT_TERMINAL_PROMPT=0")
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err = cmd.Run()
	text := strings.TrimSpace(out.String())
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return text, fmt.Errorf("git %s timed out after %s", args[0], timeout)
		}
		if text == "" {
			text = err.Error()
		}
		return text, errors.New(text)
	}
	return text, nil
}

// CurrentBranch is the branch checked out at dir, or "HEAD" when it is detached.
func CurrentBranch(ctx context.Context, dir string) (string, error) {
	out, err := runGit(ctx, dir, "rev-parse", "--abbrev-ref", "HEAD")
	return strings.TrimSpace(out), err
}

// DefaultBranch is the repository's default branch name: origin's HEAD when known, else a local or remote main or
// master. It is empty when none of them exists.
func DefaultBranch(ctx context.Context, dir string) string {
	if out, err := runGit(ctx, dir, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD"); err == nil {
		if name := strings.TrimPrefix(strings.TrimSpace(out), "origin/"); name != "" {
			return name
		}
	}
	for _, name := range []string{"main", "master"} {
		if BranchExists(ctx, dir, name) || refExists(ctx, dir, "refs/remotes/origin/"+name) {
			return name
		}
	}
	return ""
}

func refExists(ctx context.Context, dir, ref string) bool {
	_, err := runGit(ctx, dir, "rev-parse", "--verify", "--quiet", ref+"^{commit}")
	return err == nil
}

// resolveBaseRef is the ref a comparison against base uses: the local branch when there is one, else origin's.
// A base that names a remote branch or any other commit is used as given.
func resolveBaseRef(ctx context.Context, dir, base string) (string, error) {
	name := strings.TrimSpace(base)
	if name == "" {
		name = DefaultBranch(ctx, dir)
	}
	if name == "" {
		return "", errors.New("base branch not found: the repository has no main or master branch")
	}
	if strings.HasPrefix(name, "-") {
		return "", fmt.Errorf("invalid base branch %q", name)
	}
	if BranchExists(ctx, dir, name) {
		return name, nil
	}
	if refExists(ctx, dir, "refs/remotes/origin/"+name) {
		return "origin/" + name, nil
	}
	if refExists(ctx, dir, name) {
		return name, nil
	}
	return "", fmt.Errorf("base branch %q not found", name)
}

// aheadBehind counts the commits HEAD has that ref lacks (ahead) and the commits ref has that HEAD lacks (behind).
func aheadBehind(ctx context.Context, dir, ref string) (ahead, behind int, err error) {
	out, err := runGit(ctx, dir, "rev-list", "--left-right", "--count", ref+"...HEAD")
	if err != nil {
		return 0, 0, err
	}
	fields := strings.Fields(out)
	if len(fields) != 2 {
		return 0, 0, fmt.Errorf("unexpected rev-list output %q", out)
	}
	behind, _ = strconv.Atoi(fields[0])
	ahead, _ = strconv.Atoi(fields[1])
	return ahead, behind, nil
}

// fillRemoteStatus adds the base branch, remote, stash count and ahead/behind counts to a status. Ahead and behind
// compare with the branch's upstream when it has one, and with the base branch before its first push.
func fillRemoteStatus(ctx context.Context, dir string, res *model.GitStatus) {
	res.BaseBranch = DefaultBranch(ctx, dir)
	if remotes, err := runGit(ctx, dir, "remote"); err == nil {
		res.HasRemote = strings.TrimSpace(remotes) != ""
	}
	if stashes, err := runGit(ctx, dir, "stash", "list"); err == nil && strings.TrimSpace(stashes) != "" {
		res.StashCount = len(strings.Split(strings.TrimSpace(stashes), "\n"))
	}
	compareRef := ""
	if _, err := runGit(ctx, dir, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"); err == nil {
		compareRef = "@{u}"
	} else if res.BaseBranch != "" && res.BaseBranch != res.Branch {
		compareRef, _ = resolveBaseRef(ctx, dir, res.BaseBranch)
	}
	if compareRef != "" {
		res.Ahead, res.Behind, _ = aheadBehind(ctx, dir, compareRef)
	}
}

// Push sends branch to remote, origin and the current branch by default.
func Push(ctx context.Context, dir, remote, branch string, setUpstream, forceWithLease bool) (string, error) {
	remote = strings.TrimSpace(remote)
	if remote == "" {
		remote = "origin"
	}
	branch = strings.TrimSpace(branch)
	if branch == "" {
		current, err := CurrentBranch(ctx, dir)
		if err != nil {
			return "", err
		}
		branch = current
	}
	if branch == "HEAD" {
		return "", errors.New("cannot push a detached HEAD: check out a branch first")
	}
	if strings.HasPrefix(remote, "-") || strings.HasPrefix(branch, "-") {
		return "", errors.New("invalid remote or branch name")
	}
	args := []string{"push"}
	if setUpstream {
		args = append(args, "--set-upstream")
	}
	if forceWithLease {
		args = append(args, "--force-with-lease")
	}
	args = append(args, remote, branch)
	return runGitCombined(ctx, dir, remoteTimeout, args...)
}

// Pull brings the current branch up to date with its upstream, rebasing local commits or merging.
func Pull(ctx context.Context, dir string, rebase bool) (string, error) {
	mode := "--no-rebase"
	if rebase {
		mode = "--rebase"
	}
	return runGitCombined(ctx, dir, remoteTimeout, "pull", mode)
}

// Fetch updates every remote's branches and drops the ones that are gone.
func Fetch(ctx context.Context, dir string) (string, error) {
	return runGitCombined(ctx, dir, remoteTimeout, "fetch", "--all", "--prune")
}

// StashPush saves the working tree's changes in a new stash.
func StashPush(ctx context.Context, dir, message string, includeUntracked bool) (string, error) {
	args := []string{"stash", "push"}
	if includeUntracked {
		args = append(args, "--include-untracked")
	}
	if msg := strings.TrimSpace(message); msg != "" {
		args = append(args, "-m", msg)
	}
	return runGitCombined(ctx, dir, remoteTimeout, args...)
}

// StashPop applies the latest stash and drops it.
func StashPop(ctx context.Context, dir string) (string, error) {
	return runGitCombined(ctx, dir, remoteTimeout, "stash", "pop")
}

// StashList lists saved stashes, newest first.
func StashList(ctx context.Context, dir string) ([]model.GitStashEntry, error) {
	out, err := runGit(ctx, dir, "stash", "list", "--format=%gd%x09%s")
	if err != nil {
		return nil, err
	}
	entries := []model.GitStashEntry{}
	for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
		ref, message, ok := strings.Cut(line, "\t")
		if !ok {
			continue
		}
		entries = append(entries, model.GitStashEntry{Ref: ref, Message: message})
	}
	return entries, nil
}

// CommitWithOptions commits the staged changes, or with amend rewrites the last commit. An amend without a message
// keeps the last commit's message.
func CommitWithOptions(ctx context.Context, dir, message string, amend bool) (string, error) {
	if !amend {
		return Commit(ctx, dir, message)
	}
	args := []string{"commit", "--amend"}
	if msg := strings.TrimSpace(message); msg != "" {
		args = append(args, "-m", msg)
	} else {
		args = append(args, "--no-edit")
	}
	if _, err := runGit(ctx, dir, args...); err != nil {
		return "", err
	}
	sha, err := runGit(ctx, dir, "rev-parse", "--short", "HEAD")
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(sha), nil
}

// parseNameStatusNumstat joins "git diff --name-status" and "git diff --numstat" output, both run with
// --no-renames, into file changes.
func parseNameStatusNumstat(nameStatus, numstat string) []model.GitFileChange {
	adds := map[string]int{}
	dels := map[string]int{}
	for _, line := range strings.Split(strings.TrimSpace(numstat), "\n") {
		parts := strings.SplitN(line, "\t", 3)
		if len(parts) < 3 {
			continue
		}
		a, _ := strconv.Atoi(parts[0])
		d, _ := strconv.Atoi(parts[1])
		adds[parts[2]] += a
		dels[parts[2]] += d
	}
	files := []model.GitFileChange{}
	for _, line := range strings.Split(strings.TrimSpace(nameStatus), "\n") {
		status, filePath, ok := strings.Cut(line, "\t")
		if !ok {
			continue
		}
		files = append(files, model.GitFileChange{
			Path:      filePath,
			Status:    status[:1],
			Additions: adds[filePath],
			Deletions: dels[filePath],
		})
	}
	return files
}

// BranchDiff compares HEAD with the point where it left baseBranch (base...HEAD), the changes a pull request of the
// branch would show. An empty baseBranch uses the repository's default branch.
func BranchDiff(ctx context.Context, dir, baseBranch string) (*model.GitBranchDiff, error) {
	baseRef, err := resolveBaseRef(ctx, dir, baseBranch)
	if err != nil {
		return nil, err
	}
	head, err := CurrentBranch(ctx, dir)
	if err != nil {
		return nil, err
	}
	res := &model.GitBranchDiff{BaseBranch: baseRef, HeadBranch: head, Files: []model.GitFileChange{}}
	if res.Ahead, res.Behind, err = aheadBehind(ctx, dir, baseRef); err != nil {
		return nil, err
	}
	rangeArg := baseRef + "...HEAD"
	nameStatus, err := runGit(ctx, dir, "diff", "--no-renames", "--name-status", rangeArg)
	if err != nil {
		return nil, err
	}
	numstat, err := runGit(ctx, dir, "diff", "--no-renames", "--numstat", rangeArg)
	if err != nil {
		return nil, err
	}
	res.Files = parseNameStatusNumstat(nameStatus, numstat)
	diff, err := runGit(ctx, dir, "diff", "--no-renames", "--no-color", rangeArg)
	if err != nil {
		return nil, err
	}
	if len(diff) > maxBranchDiffBytes {
		diff = diff[:maxBranchDiffBytes] + fmt.Sprintf("\n... [diff truncated: %d bytes in total, first %d KB shown]\n", len(diff), maxBranchDiffBytes/1024)
	}
	res.Diff = diff
	return res, nil
}

// GenerateCommitMessage writes a Conventional Commit message for the changes from their file list and line counts:
// a subject line, then one bullet per file. With stagedOnly it describes the staged changes, else every change in
// the working tree.
func GenerateCommitMessage(ctx context.Context, dir string, stagedOnly bool) (string, error) {
	files, err := pendingChanges(ctx, dir, stagedOnly)
	if err != nil {
		return "", err
	}
	if len(files) == 0 {
		if stagedOnly {
			return "", errors.New("no staged changes to describe")
		}
		return "", errors.New("no changes to describe")
	}
	return buildCommitMessage(files), nil
}

// pendingChanges lists staged changes, plus unstaged and untracked ones unless stagedOnly, with line counts.
func pendingChanges(ctx context.Context, dir string, stagedOnly bool) ([]model.GitFileChange, error) {
	nameStatus, err := runGit(ctx, dir, "diff", "--cached", "--no-renames", "--name-status")
	if err != nil {
		return nil, err
	}
	numstat, err := runGit(ctx, dir, "diff", "--cached", "--no-renames", "--numstat")
	if err != nil {
		return nil, err
	}
	files := parseNameStatusNumstat(nameStatus, numstat)
	if stagedOnly {
		return files, nil
	}
	seen := map[string]int{}
	for i, f := range files {
		seen[f.Path] = i
	}
	unstagedStatus, err := runGit(ctx, dir, "diff", "--no-renames", "--name-status")
	if err != nil {
		return nil, err
	}
	unstagedNumstat, err := runGit(ctx, dir, "diff", "--no-renames", "--numstat")
	if err != nil {
		return nil, err
	}
	for _, f := range parseNameStatusNumstat(unstagedStatus, unstagedNumstat) {
		if i, ok := seen[f.Path]; ok {
			files[i].Additions += f.Additions
			files[i].Deletions += f.Deletions
			continue
		}
		seen[f.Path] = len(files)
		files = append(files, f)
	}
	untracked, err := runGit(ctx, dir, "ls-files", "--others", "--exclude-standard")
	if err != nil {
		return nil, err
	}
	for _, p := range strings.Split(strings.TrimSpace(untracked), "\n") {
		if p == "" {
			continue
		}
		if _, ok := seen[p]; ok {
			continue
		}
		files = append(files, model.GitFileChange{Path: p, Status: "A", Additions: countFileLines(filepath.Join(dir, p))})
	}
	return files, nil
}

func countFileLines(filePath string) int {
	data, err := os.ReadFile(filePath)
	if err != nil || bytes.IndexByte(data, 0) >= 0 {
		return 0
	}
	lines := bytes.Count(data, []byte("\n"))
	if len(data) > 0 && data[len(data)-1] != '\n' {
		lines++
	}
	return lines
}

// commitType picks the Conventional Commit type the changed files suggest.
func commitType(files []model.GitFileChange) string {
	allMatch := func(match func(p string) bool) bool {
		for _, f := range files {
			if !match(f.Path) {
				return false
			}
		}
		return true
	}
	isDoc := func(p string) bool {
		ext := strings.ToLower(path.Ext(p))
		return ext == ".md" || ext == ".mdx" || ext == ".txt" || ext == ".rst" || strings.HasPrefix(p, "docs/")
	}
	isTest := func(p string) bool {
		base := path.Base(p)
		return strings.HasSuffix(base, "_test.go") || strings.Contains(base, ".test.") || strings.Contains(base, ".spec.") ||
			strings.HasPrefix(base, "test_") || strings.Contains("/"+p, "/tests/") || strings.Contains("/"+p, "/__tests__/")
	}
	isCI := func(p string) bool {
		return strings.HasPrefix(p, ".github/workflows/") || strings.HasPrefix(p, ".circleci/")
	}
	isBuild := func(p string) bool {
		switch path.Base(p) {
		case "go.mod", "go.sum", "package.json", "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "Cargo.toml",
			"Cargo.lock", "Dockerfile", "Makefile", "project.yml", "Package.swift", "Package.resolved":
			return true
		}
		return false
	}
	switch {
	case allMatch(isDoc):
		return "docs"
	case allMatch(isTest):
		return "test"
	case allMatch(isCI):
		return "ci"
	case allMatch(isBuild):
		return "build"
	}
	for _, f := range files {
		if f.Status == "A" && !isTest(f.Path) && !isDoc(f.Path) {
			return "feat"
		}
	}
	return "chore"
}

// commitScope is the last folder every changed file sits in, such as "gitops" for files in internal/gitops.
func commitScope(files []model.GitFileChange) string {
	common := strings.Split(path.Dir(files[0].Path), "/")
	for _, f := range files[1:] {
		parts := strings.Split(path.Dir(f.Path), "/")
		n := 0
		for n < len(common) && n < len(parts) && common[n] == parts[n] {
			n++
		}
		common = common[:n]
	}
	if len(common) == 0 || common[len(common)-1] == "." {
		return ""
	}
	return strings.ToLower(common[len(common)-1])
}

func joinNames(names []string) string {
	if len(names) == 1 {
		return names[0]
	}
	return strings.Join(names[:len(names)-1], ", ") + " and " + names[len(names)-1]
}

func buildCommitMessage(files []model.GitFileChange) string {
	verbs := map[string]string{"A": "add", "D": "remove"}
	verb := ""
	names := make([]string, 0, len(files))
	for _, f := range files {
		v := verbs[f.Status]
		if v == "" {
			v = "update"
		}
		if verb == "" {
			verb = v
		} else if verb != v {
			verb = "update"
		}
		names = append(names, path.Base(f.Path))
	}
	object := fmt.Sprintf("%d files", len(files))
	if len(names) <= 3 {
		object = joinNames(names)
	}
	header := commitType(files)
	if scope := commitScope(files); scope != "" {
		header += "(" + scope + ")"
	}
	subject := header + ": " + verb + " " + object
	if len(subject) > 72 {
		subject = fmt.Sprintf("%s: %s %d files", header, verb, len(files))
	}

	var body strings.Builder
	const maxBullets = 20
	for i, f := range files {
		if i == maxBullets {
			fmt.Fprintf(&body, "- ...and %d more files\n", len(files)-maxBullets)
			break
		}
		switch f.Status {
		case "A":
			fmt.Fprintf(&body, "- Add %s (+%d)\n", f.Path, f.Additions)
		case "D":
			fmt.Fprintf(&body, "- Remove %s (-%d)\n", f.Path, f.Deletions)
		default:
			fmt.Fprintf(&body, "- Update %s (+%d/-%d)\n", f.Path, f.Additions, f.Deletions)
		}
	}
	return subject + "\n\n" + strings.TrimRight(body.String(), "\n")
}

// repoRootOf is the top folder of the checkout at dir.
func repoRootOf(ctx context.Context, dir string) (string, error) {
	top, err := runGit(ctx, dir, "rev-parse", "--show-toplevel")
	if err != nil {
		return "", fmt.Errorf("not a git repository: %w", err)
	}
	return strings.TrimSpace(top), nil
}

// CopyEnvFiles copies the repository's top-level .env files into a new worktree when the worktree lacks them. Only
// regular files are copied, so a symlink that points outside the repository is never followed.
func CopyEnvFiles(repoRoot, worktreePath string) ([]string, error) {
	var copied []string
	for _, name := range envFilesToCopy {
		src := filepath.Join(repoRoot, name)
		info, err := os.Lstat(src)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		dst := filepath.Join(worktreePath, name)
		if _, err := os.Lstat(dst); err == nil {
			continue
		}
		if err := copyFileMode(src, dst, 0o600); err != nil {
			return copied, err
		}
		copied = append(copied, name)
	}
	return copied, nil
}

func copyFileMode(src, dst string, perm os.FileMode) error {
	in, err := os.Open(src)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dst, os.O_WRONLY|os.O_CREATE|os.O_EXCL, perm)
	if err != nil {
		return err
	}
	if _, err := io.Copy(out, in); err != nil {
		out.Close()
		os.Remove(dst)
		return err
	}
	return out.Close()
}

// runWorktreeSetup runs setupCmd, or the repository's executable .morph/setup.sh when setupCmd is empty, in the
// worktree. It returns the script's output and whether a script ran.
func runWorktreeSetup(ctx context.Context, repoRoot, worktreePath, setupCmd string) (string, bool, error) {
	command := strings.TrimSpace(setupCmd)
	if command == "" {
		for _, root := range []string{worktreePath, repoRoot} {
			script := filepath.Join(root, ".morph", "setup.sh")
			if info, err := os.Stat(script); err == nil && info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0 {
				command = script
				break
			}
		}
	}
	if command == "" {
		return "", false, nil
	}
	ctx, cancel := context.WithTimeout(ctx, setupTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, "sh", "-c", command)
	cmd.Dir = worktreePath
	cmd.Env = append(os.Environ(), "MORPH_ROOT_PATH="+repoRoot, "MORPH_WORKTREE_PATH="+worktreePath)
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	output := out.String()
	if len(output) > maxSetupOutputBytes {
		output = output[len(output)-maxSetupOutputBytes:]
	}
	if err != nil {
		if ctx.Err() == context.DeadlineExceeded {
			return output, true, fmt.Errorf("%w: timed out after %s", ErrSetupFailed, setupTimeout)
		}
		return output, true, fmt.Errorf("%w: %v", ErrSetupFailed, err)
	}
	return output, true, nil
}

// CreateWorktreeWithOptions creates a worktree like CreateWorktree, from baseBranch when given, then copies the
// repository's .env files into it with copyEnv and runs setupCmd, or the repository's .morph/setup.sh. A failed
// setup keeps the worktree and returns its path and output with an error wrapping ErrSetupFailed.
func CreateWorktreeWithOptions(ctx context.Context, repoDir, branch, baseBranch string, copyEnv bool, setupCmd string) (string, string, error) {
	repoRoot, err := repoRootOf(ctx, repoDir)
	if err != nil {
		return "", "", err
	}
	base := strings.TrimSpace(baseBranch)
	if base != "" {
		if strings.HasPrefix(base, "-") || !refExists(ctx, repoRoot, base) {
			return "", "", fmt.Errorf("base branch %q not found", base)
		}
	}
	wtPath, err := CreateWorktree(ctx, repoRoot, branch, base)
	if err != nil {
		return "", "", err
	}
	if copyEnv {
		if _, err := CopyEnvFiles(repoRoot, wtPath); err != nil {
			return wtPath, "", fmt.Errorf("copy env files: %w", err)
		}
	}
	output, _, err := runWorktreeSetup(ctx, repoRoot, wtPath, setupCmd)
	return wtPath, output, err
}

// samePath compares two folders after resolving symlinks, such as macOS's /var and /private/var.
func samePath(a, b string) bool {
	resolve := func(p string) string {
		if real, err := filepath.EvalSymlinks(p); err == nil {
			return real
		}
		return filepath.Clean(p)
	}
	return resolve(a) == resolve(b)
}

// listWorktrees reads the repository's worktrees; the first one is the main checkout.
func listWorktrees(ctx context.Context, dir string) ([]model.GitWorktree, error) {
	raw, err := runGit(ctx, dir, "worktree", "list", "--porcelain")
	if err != nil {
		return nil, err
	}
	var out []model.GitWorktree
	for _, line := range strings.Split(raw, "\n") {
		switch {
		case strings.HasPrefix(line, "worktree "):
			out = append(out, model.GitWorktree{Path: strings.TrimPrefix(line, "worktree "), IsMain: len(out) == 0})
		case strings.HasPrefix(line, "branch ") && len(out) > 0:
			out[len(out)-1].Branch = strings.TrimPrefix(strings.TrimPrefix(line, "branch "), "refs/heads/")
		case strings.HasPrefix(line, "HEAD ") && len(out) > 0:
			out[len(out)-1].Head = strings.TrimPrefix(line, "HEAD ")
		}
	}
	return out, nil
}

// linkedWorktree finds worktreePath among the repository's worktrees and refuses the main checkout.
func linkedWorktree(ctx context.Context, repoDir, worktreePath string) (main, linked model.GitWorktree, err error) {
	if strings.TrimSpace(worktreePath) == "" {
		return main, linked, errors.New("worktree path is required")
	}
	worktrees, err := listWorktrees(ctx, repoDir)
	if err != nil {
		return main, linked, err
	}
	if len(worktrees) == 0 {
		return main, linked, errors.New("repository has no worktrees")
	}
	main = worktrees[0]
	if samePath(main.Path, worktreePath) {
		return main, linked, errors.New("refusing to touch the main checkout: only linked worktrees can be removed or applied")
	}
	for _, wt := range worktrees[1:] {
		if samePath(wt.Path, worktreePath) {
			return main, wt, nil
		}
	}
	return main, linked, fmt.Errorf("%s is not a worktree of this repository", worktreePath)
}

// RemoveWorktree removes a linked worktree and, with deleteBranch, its branch. It refuses the main checkout. force
// removes a worktree with uncommitted changes and deletes an unmerged branch.
func RemoveWorktree(ctx context.Context, repoDir, worktreePath, branch string, deleteBranch, force bool) error {
	main, linked, err := linkedWorktree(ctx, repoDir, worktreePath)
	if err != nil {
		return err
	}
	args := []string{"worktree", "remove"}
	if force {
		args = append(args, "--force")
	}
	if _, err := runGit(ctx, main.Path, append(args, linked.Path)...); err != nil {
		return err
	}
	if !deleteBranch {
		return nil
	}
	name := strings.TrimSpace(branch)
	if name == "" {
		name = linked.Branch
	}
	if name == "" {
		return nil
	}
	flag := "-d"
	if force {
		flag = "-D"
	}
	_, err = runGit(ctx, main.Path, "branch", flag, "--", name)
	return err
}

// isClean reports whether dir has no staged or unstaged changes to tracked files.
func isClean(ctx context.Context, dir string) (bool, error) {
	out, err := runGit(ctx, dir, "status", "--porcelain", "--untracked-files=no")
	if err != nil {
		return false, err
	}
	return strings.TrimSpace(out) == "", nil
}

// ApplyWorktreeToMain brings a linked worktree's work into the main checkout, on targetBranch or its current branch:
// "merge" (the default) merges the worktree's branch with a merge commit, "squash" stages the branch's changes for
// one commit, and "patch" applies everything the worktree changed since it left the target, committed or not, as
// unstaged changes. The main checkout must be clean; a merge that conflicts is undone.
func ApplyWorktreeToMain(ctx context.Context, repoDir, worktreePath, targetBranch, mode string) (string, error) {
	main, linked, err := linkedWorktree(ctx, repoDir, worktreePath)
	if err != nil {
		return "", err
	}
	if clean, err := isClean(ctx, main.Path); err != nil {
		return "", err
	} else if !clean {
		return "", errors.New("the main checkout has uncommitted changes: commit or stash them before applying the worktree")
	}
	target := strings.TrimSpace(targetBranch)
	if target != "" && target != main.Branch {
		if strings.HasPrefix(target, "-") {
			return "", fmt.Errorf("invalid target branch %q", target)
		}
		if _, err := runGit(ctx, main.Path, "checkout", target); err != nil {
			return "", fmt.Errorf("check out %s: %w", target, err)
		}
	}
	switch strings.TrimSpace(mode) {
	case "", "merge":
		return mergeWorktreeBranch(ctx, main.Path, linked, false)
	case "squash":
		return mergeWorktreeBranch(ctx, main.Path, linked, true)
	case "patch":
		return applyWorktreePatch(ctx, main.Path, linked.Path)
	default:
		return "", fmt.Errorf("unsupported apply mode %q: use merge, squash or patch", mode)
	}
}

func mergeWorktreeBranch(ctx context.Context, mainPath string, linked model.GitWorktree, squash bool) (string, error) {
	if linked.Branch == "" {
		return "", errors.New("the worktree has a detached HEAD: use patch mode or check out a branch")
	}
	if clean, err := isClean(ctx, linked.Path); err != nil {
		return "", err
	} else if !clean {
		return "", errors.New("the worktree has uncommitted changes: commit them first or use patch mode")
	}
	args := []string{"merge", "--no-ff", "--no-edit", linked.Branch}
	if squash {
		args = []string{"merge", "--squash", linked.Branch}
	}
	out, err := runGitCombined(ctx, mainPath, remoteTimeout, args...)
	if err != nil {
		// A conflicted merge is undone, so the main checkout is left as it was.
		if squash {
			_, _ = runGit(ctx, mainPath, "reset", "--merge")
		} else {
			_, _ = runGit(ctx, mainPath, "merge", "--abort")
		}
		return out, fmt.Errorf("merge of %s failed and was undone: %w", linked.Branch, err)
	}
	return out, nil
}

// applyWorktreePatch diffs the worktree's files, untracked ones included, against where it left the main checkout's
// branch, through a scratch index so the worktree's own staging is untouched, and applies the diff to the main
// checkout. git apply changes nothing when any part of the patch fails.
func applyWorktreePatch(ctx context.Context, mainPath, worktreePath string) (string, error) {
	base, err := runGit(ctx, mainPath, "merge-base", "HEAD", worktreeHead(ctx, worktreePath))
	if err != nil {
		return "", fmt.Errorf("find where the worktree left the target: %w", err)
	}
	scratch, err := os.MkdirTemp("", "morph-apply-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(scratch)
	env := append(os.Environ(), "GIT_INDEX_FILE="+filepath.Join(scratch, "index"))
	if _, err := runGitEnv(ctx, worktreePath, env, "read-tree", "HEAD"); err != nil {
		return "", err
	}
	if _, err := runGitEnv(ctx, worktreePath, env, "add", "-A"); err != nil {
		return "", err
	}
	patch, err := runGitEnv(ctx, worktreePath, env, "diff", "--cached", "--binary", "--no-color", strings.TrimSpace(base))
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(patch) == "" {
		return "", errors.New("the worktree has no changes to apply")
	}
	if _, err := runGitWithInput(ctx, mainPath, patch, "apply", "--binary", "-"); err != nil {
		return "", fmt.Errorf("patch does not apply cleanly: %w", err)
	}
	files, _ := runGitWithInput(ctx, mainPath, patch, "apply", "--numstat", "-")
	return fmt.Sprintf("applied %d files as unstaged changes", len(strings.Split(strings.TrimSpace(files), "\n"))), nil
}

func worktreeHead(ctx context.Context, worktreePath string) string {
	out, err := runGit(ctx, worktreePath, "rev-parse", "HEAD")
	if err != nil {
		return "HEAD"
	}
	return strings.TrimSpace(out)
}

// runGH runs the GitHub CLI in dir with its prompts turned off.
func runGH(ctx context.Context, dir string, args ...string) (string, error) {
	return runGHTimeout(ctx, dir, remoteTimeout, args...)
}

// runGHTimeout runs the GitHub CLI in dir with its prompts turned off, for at most timeout.
func runGHTimeout(ctx context.Context, dir string, timeout time.Duration, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, ghBinary, args...)
	cmd.Dir = dir
	cmd.Env = append(os.Environ(), "GH_PROMPT_DISABLED=1", "GIT_TERMINAL_PROMPT=0", "NO_COLOR=1")
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(errBuf.String())
		if msg == "" {
			msg = err.Error()
		}
		return out.String(), errors.New(msg)
	}
	return out.String(), nil
}

// ghUnavailable reports whether an error means the GitHub CLI cannot be used here at all.
func ghUnavailable(err error) bool {
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "gh auth login") || strings.Contains(msg, "not logged in") ||
		strings.Contains(msg, "authentication") || strings.Contains(msg, "executable file not found")
}

// ghNoPR reports whether gh found no pull request for the branch.
func ghNoPR(err error) bool {
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "no pull requests found") || strings.Contains(msg, "no open pull requests") ||
		strings.Contains(msg, "could not resolve to a pullrequest")
}

type ghCheck struct {
	TypeName   string `json:"__typename"`
	Name       string `json:"name"`
	Status     string `json:"status"`
	Conclusion string `json:"conclusion"`
	DetailsURL string `json:"detailsUrl"`
	Context    string `json:"context"`
	State      string `json:"state"`
	TargetURL  string `json:"targetUrl"`
}

type ghPullRequest struct {
	Number            int       `json:"number"`
	Title             string    `json:"title"`
	State             string    `json:"state"`
	URL               string    `json:"url"`
	BaseRefName       string    `json:"baseRefName"`
	HeadRefName       string    `json:"headRefName"`
	IsDraft           bool      `json:"isDraft"`
	Mergeable         string    `json:"mergeable"`
	ReviewDecision    string    `json:"reviewDecision"`
	StatusCheckRollup []ghCheck `json:"statusCheckRollup"`
}

const prViewFields = "number,title,state,url,baseRefName,headRefName,isDraft,mergeable,reviewDecision,statusCheckRollup"

// parsePullRequest turns gh's JSON for one pull request into the model. A commit status (StatusContext) reports one
// state where a check run reports a status and a conclusion.
func parsePullRequest(raw string) (*model.GitPullRequest, error) {
	var pr ghPullRequest
	if err := json.Unmarshal([]byte(raw), &pr); err != nil {
		return nil, fmt.Errorf("read gh pr view output: %w", err)
	}
	return pullRequestModel(pr), nil
}

// pullRequestModel turns gh's pull request into the model, with each GitHub Actions check's run ID read from its URL.
func pullRequestModel(pr ghPullRequest) *model.GitPullRequest {
	out := &model.GitPullRequest{
		Number:       pr.Number,
		Title:        pr.Title,
		State:        pr.State,
		URL:          pr.URL,
		BaseBranch:   pr.BaseRefName,
		HeadBranch:   pr.HeadRefName,
		IsDraft:      pr.IsDraft,
		Mergeable:    pr.Mergeable,
		ReviewStatus: pr.ReviewDecision,
	}
	for _, c := range pr.StatusCheckRollup {
		check := model.GitCheckRun{Name: c.Name, Status: c.Status, Conclusion: c.Conclusion, URL: c.DetailsURL}
		if c.TypeName == "StatusContext" {
			check = model.GitCheckRun{Name: c.Context, Status: "COMPLETED", Conclusion: c.State, URL: c.TargetURL}
			if c.State == "PENDING" || c.State == "EXPECTED" {
				check.Status = "IN_PROGRESS"
				check.Conclusion = ""
			}
		}
		check.RunID = actionsRunID(check.URL)
		out.Checks = append(out.Checks, check)
	}
	return out
}

func viewPullRequest(ctx context.Context, dir, selector string) (bool, *model.GitPullRequest, error) {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return false, nil, nil
	}
	args := []string{"pr", "view"}
	if selector != "" {
		args = append(args, selector)
	}
	raw, err := runGH(ctx, dir, append(args, "--json", prViewFields)...)
	if err != nil {
		switch {
		case ghNoPR(err):
			return true, nil, nil
		case ghUnavailable(err):
			return false, nil, nil
		}
		return true, nil, err
	}
	pr, err := parsePullRequest(raw)
	return true, pr, err
}

// PRStatus reads the pull request of the branch checked out at dir through the GitHub CLI. available is false when
// gh is missing or signed out; pr is nil when the branch has no pull request.
func PRStatus(ctx context.Context, dir string) (bool, *model.GitPullRequest, error) {
	return viewPullRequest(ctx, dir, "")
}

const (
	// prListTimeout bounds a pull request list, which the composer's #PR picker waits on.
	prListTimeout = 12 * time.Second
	// prListDefaultLimit and prListMaxLimit bound how many pull requests one list returns.
	prListDefaultLimit = 20
	prListMaxLimit     = 50
	prListFields       = "number,title,state,url,headRefName,baseRefName,author,updatedAt,isDraft"
)

// ghNoRepo reports whether gh found no GitHub repository at dir: no git repository, no remote, or no remote on a
// GitHub host.
func ghNoRepo(err error) bool {
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "no git remotes found") || strings.Contains(msg, "not a git repository") ||
		strings.Contains(msg, "known github host") || strings.Contains(msg, "could not determine base repo")
}

type ghPRListItem struct {
	Number      int    `json:"number"`
	Title       string `json:"title"`
	State       string `json:"state"`
	URL         string `json:"url"`
	HeadRefName string `json:"headRefName"`
	BaseRefName string `json:"baseRefName"`
	Author      struct {
		Login string `json:"login"`
	} `json:"author"`
	UpdatedAt string `json:"updatedAt"`
	IsDraft   bool   `json:"isDraft"`
}

// ListPullRequests lists the repository's pull requests in any state through the GitHub CLI, matching query with
// GitHub's search syntax when it is set. limit defaults to 20 and is capped at 50. available is false when gh is
// missing or signed out, or dir has no GitHub remote.
func ListPullRequests(ctx context.Context, dir, query string, limit int) (prs []model.GitPRSummary, available bool, err error) {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return nil, false, nil
	}
	if limit <= 0 {
		limit = prListDefaultLimit
	}
	if limit > prListMaxLimit {
		limit = prListMaxLimit
	}
	args := []string{"pr", "list", "--state", "all", "--limit", strconv.Itoa(limit), "--json", prListFields}
	if q := strings.TrimSpace(query); q != "" {
		args = append(args, "--search", q)
	}
	raw, err := runGHTimeout(ctx, dir, prListTimeout, args...)
	if err != nil {
		if ghUnavailable(err) || ghNoRepo(err) {
			return nil, false, nil
		}
		return nil, true, err
	}
	var items []ghPRListItem
	if err := json.Unmarshal([]byte(raw), &items); err != nil {
		return nil, true, fmt.Errorf("read gh pr list output: %w", err)
	}
	prs = make([]model.GitPRSummary, 0, len(items))
	for _, it := range items {
		prs = append(prs, model.GitPRSummary{
			Number:      it.Number,
			Title:       it.Title,
			State:       it.State,
			URL:         it.URL,
			HeadRefName: it.HeadRefName,
			BaseRefName: it.BaseRefName,
			Author:      it.Author.Login,
			UpdatedAt:   it.UpdatedAt,
			IsDraft:     it.IsDraft,
		})
	}
	return prs, true, nil
}

// CreatePR opens a pull request of the branch checked out at dir, which must already be pushed. An empty title
// fills the title and body from the branch's commits.
func CreatePR(ctx context.Context, dir, title, body, base string, draft bool) (*model.GitPullRequest, error) {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return nil, errors.New("GitHub CLI (gh) is not installed")
	}
	args := []string{"pr", "create"}
	if strings.TrimSpace(title) == "" {
		args = append(args, "--fill")
	} else {
		args = append(args, "--title", strings.TrimSpace(title), "--body", body)
	}
	if b := strings.TrimSpace(base); b != "" {
		args = append(args, "--base", b)
	}
	if draft {
		args = append(args, "--draft")
	}
	if _, err := runGH(ctx, dir, args...); err != nil {
		return nil, err
	}
	_, pr, err := PRStatus(ctx, dir)
	if err != nil {
		return nil, err
	}
	if pr == nil {
		return nil, errors.New("pull request was created but could not be read back")
	}
	return pr, nil
}

// MergePR merges pull request number, or the branch's pull request for 0, with "squash" (the default), "merge" or
// "rebase", and returns gh's output with the pull request after the merge.
func MergePR(ctx context.Context, dir string, number int, method string, deleteBranch bool) (string, *model.GitPullRequest, error) {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return "", nil, errors.New("GitHub CLI (gh) is not installed")
	}
	flags := map[string]string{"": "--squash", "squash": "--squash", "merge": "--merge", "rebase": "--rebase"}
	flag, ok := flags[strings.TrimSpace(method)]
	if !ok {
		return "", nil, fmt.Errorf("unsupported merge method %q: use squash, merge or rebase", method)
	}
	selector := ""
	if number > 0 {
		selector = strconv.Itoa(number)
	} else {
		_, pr, err := PRStatus(ctx, dir)
		if err != nil {
			return "", nil, err
		}
		if pr == nil {
			return "", nil, errors.New("this branch has no pull request")
		}
		selector = strconv.Itoa(pr.Number)
	}
	args := []string{"pr", "merge", selector, flag}
	if deleteBranch {
		args = append(args, "--delete-branch")
	}
	out, err := runGH(ctx, dir, args...)
	if err != nil {
		return out, nil, err
	}
	_, pr, viewErr := viewPullRequest(ctx, dir, selector)
	if viewErr != nil {
		return strings.TrimSpace(out), nil, nil
	}
	return strings.TrimSpace(out), pr, nil
}

// Errors the pull request detail, CI log and reply functions return, for a caller to answer each one plainly.
var (
	ErrGHUnavailable  = errors.New("GitHub CLI (gh) is not installed or not signed in")
	ErrNoPullRequest  = errors.New("no pull request found")
	ErrNoFailingCheck = errors.New("the pull request has no failing check")
	ErrCheckNotFound  = errors.New("check not found on the pull request")
	ErrCheckHasNoRun  = errors.New("check is not a GitHub Actions run, so its log cannot be read here")
)

const (
	// ciLogTimeout bounds downloading a run's log, which can be large.
	ciLogTimeout = 90 * time.Second
	// defaultCILogLines is how many trailing log lines PRCILogs returns by default; maxCILogLines caps a request.
	defaultCILogLines = 300
	maxCILogLines     = 5000
	// maxCILogBytes caps the log text PRCILogs returns.
	maxCILogBytes = 32 * 1024
)

// actionsRunURL finds a GitHub Actions run ID in a check's details URL (.../actions/runs/<id>/...).
var actionsRunURL = regexp.MustCompile(`/actions/runs/(\d+)`)

// ansiEscape matches terminal color and cursor sequences that tools print into CI logs.
var ansiEscape = regexp.MustCompile("\x1b\\[[0-9;?]*[A-Za-z]")

// actionsRunID is the GitHub Actions run ID in a check URL, or 0 when the check is not an Actions run.
func actionsRunID(url string) int64 {
	m := actionsRunURL.FindStringSubmatch(url)
	if m == nil {
		return 0
	}
	id, err := strconv.ParseInt(m[1], 10, 64)
	if err != nil {
		return 0
	}
	return id
}

// ghErr turns a gh failure into ErrNoPullRequest or ErrGHUnavailable when it means one of them.
func ghErr(err error) error {
	switch {
	case err == nil:
		return nil
	case ghNoPR(err):
		return fmt.Errorf("%w: %s", ErrNoPullRequest, err.Error())
	case ghUnavailable(err):
		return fmt.Errorf("%w: %s", ErrGHUnavailable, err.Error())
	}
	return err
}

type ghAuthor struct {
	Login string `json:"login"`
}

type ghComment struct {
	ID        string    `json:"id"`
	Author    *ghAuthor `json:"author"`
	Body      string    `json:"body"`
	CreatedAt string    `json:"createdAt"`
	URL       string    `json:"url"`
}

func (c ghComment) model() model.GitPRReviewComment {
	out := model.GitPRReviewComment{ID: c.ID, Body: c.Body, CreatedAt: c.CreatedAt, URL: c.URL}
	if c.Author != nil {
		out.Author = c.Author.Login
	}
	return out
}

type ghPullRequestDetail struct {
	ghPullRequest
	Body     string      `json:"body"`
	Comments []ghComment `json:"comments"`
}

const prDetailFields = prViewFields + ",body,comments"

// reviewThreadsQuery reads a pull request's first 50 review threads with their first 20 comments.
const reviewThreadsQuery = `query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: 50) {
        nodes {
          id path line originalLine isResolved
          comments(first: 20) { nodes { id author { login } body createdAt url } }
        }
      }
    }
  }
}`

const replyThreadMutation = `mutation($threadId: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {pullRequestReviewThreadId: $threadId, body: $body}) { comment { id } }
}`

const resolveThreadMutation = `mutation($threadId: ID!) {
  resolveReviewThread(input: {threadId: $threadId}) { thread { id isResolved } }
}`

// PRDetails reads pull request number, or the branch's pull request for 0, with its body, conversation comments and
// inline review threads. Review threads come from GraphQL; when that fails the details still come back, with no
// threads. It returns ErrGHUnavailable when gh cannot be used and ErrNoPullRequest when there is no such pull request.
func PRDetails(ctx context.Context, dir string, number int) (*model.GitPRDetails, error) {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return nil, ErrGHUnavailable
	}
	args := []string{"pr", "view"}
	if number > 0 {
		args = append(args, strconv.Itoa(number))
	}
	raw, err := runGH(ctx, dir, append(args, "--json", prDetailFields)...)
	if err != nil {
		return nil, ghErr(err)
	}
	var pr ghPullRequestDetail
	if err := json.Unmarshal([]byte(raw), &pr); err != nil {
		return nil, fmt.Errorf("read gh pr view output: %w", err)
	}
	out := &model.GitPRDetails{
		PR:            *pullRequestModel(pr.ghPullRequest),
		Body:          pr.Body,
		ReviewThreads: []model.GitPRReviewThread{},
		IssueComments: []model.GitPRReviewComment{},
	}
	for _, c := range pr.Comments {
		out.IssueComments = append(out.IssueComments, c.model())
	}
	if threads, err := prReviewThreads(ctx, dir, pr.Number); err == nil {
		out.ReviewThreads = threads
	}
	return out, nil
}

// prReviewThreads reads a pull request's inline review threads through gh's GraphQL API.
func prReviewThreads(ctx context.Context, dir string, number int) ([]model.GitPRReviewThread, error) {
	repoRaw, err := runGH(ctx, dir, "repo", "view", "--json", "nameWithOwner")
	if err != nil {
		return nil, err
	}
	var repo struct {
		NameWithOwner string `json:"nameWithOwner"`
	}
	if err := json.Unmarshal([]byte(repoRaw), &repo); err != nil {
		return nil, fmt.Errorf("read gh repo view output: %w", err)
	}
	owner, name, ok := strings.Cut(repo.NameWithOwner, "/")
	if !ok || owner == "" || name == "" {
		return nil, fmt.Errorf("unexpected repository name %q", repo.NameWithOwner)
	}
	// -f sends owner and name as strings even when they look like numbers; -F sends number as an Int.
	raw, err := runGH(ctx, dir, "api", "graphql", "-f", "query="+reviewThreadsQuery, "-f", "owner="+owner, "-f", "name="+name, "-F", "number="+strconv.Itoa(number))
	if err != nil {
		return nil, err
	}
	var resp struct {
		Data struct {
			Repository *struct {
				PullRequest *struct {
					ReviewThreads struct {
						Nodes []struct {
							ID           string `json:"id"`
							Path         string `json:"path"`
							Line         *int   `json:"line"`
							OriginalLine *int   `json:"originalLine"`
							IsResolved   bool   `json:"isResolved"`
							Comments     struct {
								Nodes []ghComment `json:"nodes"`
							} `json:"comments"`
						} `json:"nodes"`
					} `json:"reviewThreads"`
				} `json:"pullRequest"`
			} `json:"repository"`
		} `json:"data"`
		Errors []struct {
			Message string `json:"message"`
		} `json:"errors"`
	}
	if err := json.Unmarshal([]byte(raw), &resp); err != nil {
		return nil, fmt.Errorf("read review threads: %w", err)
	}
	if len(resp.Errors) > 0 {
		return nil, fmt.Errorf("review threads: %s", resp.Errors[0].Message)
	}
	if resp.Data.Repository == nil || resp.Data.Repository.PullRequest == nil {
		return nil, ErrNoPullRequest
	}
	threads := []model.GitPRReviewThread{}
	for _, n := range resp.Data.Repository.PullRequest.ReviewThreads.Nodes {
		th := model.GitPRReviewThread{ID: n.ID, Path: n.Path, IsResolved: n.IsResolved, Comments: []model.GitPRReviewComment{}}
		// An outdated thread has no line in the current diff; its original line still points at the code.
		switch {
		case n.Line != nil:
			th.Line = *n.Line
		case n.OriginalLine != nil:
			th.Line = *n.OriginalLine
		}
		for _, c := range n.Comments.Nodes {
			th.Comments = append(th.Comments, c.model())
		}
		threads = append(threads, th)
	}
	return threads, nil
}

// failingConclusions are the check conclusions that count as a failed check.
var failingConclusions = map[string]bool{"FAILURE": true, "ERROR": true, "TIMED_OUT": true, "STARTUP_FAILURE": true}

// selectCheck picks the check named checkName (any case), or the first failing check, preferring failing checks
// that are GitHub Actions runs.
func selectCheck(checks []model.GitCheckRun, checkName string) (model.GitCheckRun, error) {
	if name := strings.TrimSpace(checkName); name != "" {
		for _, c := range checks {
			if strings.EqualFold(c.Name, name) {
				if c.RunID == 0 {
					return c, fmt.Errorf("%w: %s", ErrCheckHasNoRun, c.Name)
				}
				return c, nil
			}
		}
		return model.GitCheckRun{}, fmt.Errorf("%w: %s", ErrCheckNotFound, name)
	}
	var failingWithoutRun *model.GitCheckRun
	for i, c := range checks {
		if !failingConclusions[strings.ToUpper(c.Conclusion)] {
			continue
		}
		if c.RunID != 0 {
			return c, nil
		}
		if failingWithoutRun == nil {
			failingWithoutRun = &checks[i]
		}
	}
	if failingWithoutRun != nil {
		return *failingWithoutRun, fmt.Errorf("%w: %s", ErrCheckHasNoRun, failingWithoutRun.Name)
	}
	return model.GitCheckRun{}, ErrNoFailingCheck
}

// PRCILogs reads the log of a check on pull request number, or the branch's pull request for 0: the check named
// checkName, else the first failing one. It reads the failed steps' log, or the whole run's when that is empty, and
// keeps the last tailLines lines (300 by default) within 32 KiB, with Truncated set when it cut anything.
func PRCILogs(ctx context.Context, dir string, number int, checkName string, tailLines int) (*model.GitCILogResponse, error) {
	selector := ""
	if number > 0 {
		selector = strconv.Itoa(number)
	}
	available, pr, err := viewPullRequest(ctx, dir, selector)
	if err != nil {
		return nil, ghErr(err)
	}
	if !available {
		return nil, ErrGHUnavailable
	}
	if pr == nil {
		return nil, ErrNoPullRequest
	}
	check, err := selectCheck(pr.Checks, checkName)
	if err != nil {
		return nil, err
	}
	runID := strconv.FormatInt(check.RunID, 10)
	logText, err := runGHTimeout(ctx, dir, ciLogTimeout, "run", "view", runID, "--log-failed")
	if err != nil || strings.TrimSpace(logText) == "" {
		full, fullErr := runGHTimeout(ctx, dir, ciLogTimeout, "run", "view", runID, "--log")
		if fullErr != nil {
			if err != nil {
				return nil, fmt.Errorf("read log of run %s: %w", runID, err)
			}
			return nil, fmt.Errorf("read log of run %s: %w", runID, fullErr)
		}
		logText = full
	}
	text, truncated := tailLog(ansiEscape.ReplaceAllString(logText, ""), tailLines, maxCILogBytes)
	return &model.GitCILogResponse{OK: true, Check: check.Name, RunID: check.RunID, Log: text, Truncated: truncated}, nil
}

// tailLog keeps the last lines of text (300 for 0 or less, at most 5000) within maxBytes, starting at a whole line
// when it can and always on a whole UTF-8 character. truncated reports whether anything was cut.
func tailLog(text string, lines, maxBytes int) (string, bool) {
	switch {
	case lines <= 0:
		lines = defaultCILogLines
	case lines > maxCILogLines:
		lines = maxCILogLines
	}
	text = strings.TrimRight(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	truncated := false
	all := strings.Split(text, "\n")
	if len(all) > lines {
		all = all[len(all)-lines:]
		truncated = true
	}
	out := strings.Join(all, "\n")
	if len(out) > maxBytes {
		out = out[len(out)-maxBytes:]
		truncated = true
		if i := strings.IndexByte(out, '\n'); i >= 0 && i < len(out)-1 {
			out = out[i+1:]
		}
		for len(out) > 0 && !utf8.RuneStart(out[0]) {
			out = out[1:]
		}
	}
	return out, truncated
}

// PRReply answers on a pull request. With reviewThreadID it replies to that review thread with body, and resolves
// the thread when resolve is set; without one it posts body as a comment on pull request number, or on the branch's
// pull request for 0.
func PRReply(ctx context.Context, dir string, number int, reviewThreadID, body string, resolve bool) error {
	if _, err := exec.LookPath(ghBinary); err != nil {
		return ErrGHUnavailable
	}
	threadID := strings.TrimSpace(reviewThreadID)
	text := strings.TrimSpace(body)
	if threadID == "" {
		if text == "" {
			return errors.New("comment body is required")
		}
		args := []string{"pr", "comment"}
		if number > 0 {
			args = append(args, strconv.Itoa(number))
		}
		// --body= keeps a body that starts with "-" from reading as a flag.
		_, err := runGH(ctx, dir, append(args, "--body="+text)...)
		return ghErr(err)
	}
	if text == "" && !resolve {
		return errors.New("a review thread reply needs a body or resolve")
	}
	if text != "" {
		if _, err := runGH(ctx, dir, "api", "graphql", "-f", "query="+replyThreadMutation, "-f", "threadId="+threadID, "-f", "body="+text); err != nil {
			return fmt.Errorf("reply to review thread: %w", ghErr(err))
		}
	}
	if resolve {
		if _, err := runGH(ctx, dir, "api", "graphql", "-f", "query="+resolveThreadMutation, "-f", "threadId="+threadID); err != nil {
			return fmt.Errorf("resolve review thread: %w", ghErr(err))
		}
	}
	return nil
}
