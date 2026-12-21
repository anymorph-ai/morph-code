package gitops

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const maxDiffBytes = 128 * 1024

func runGit(ctx context.Context, dir string, args ...string) (string, error) {
	return runGitEnv(ctx, dir, nil, args...)
}

// runGitEnv runs git in dir with env as its whole environment, or with this process's environment for a nil env.
func runGitEnv(ctx context.Context, dir string, env []string, args ...string) (string, error) {
	gitBin, err := GitBinary()
	if err != nil {
		return "", err
	}
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, gitBin, append([]string{"-C", dir}, args...)...)
	cmd.Env = env
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(errBuf.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", errors.New(msg)
	}
	return out.String(), nil
}

// RemoteURL is the address of the remote name of the repository at dir.
// When git is not installed (e.g. a clean Mac without Xcode CLT), it reads `.git/config` directly in Go so
// GitHub repository detection and Cloud mode remain available without triggering an Xcode CLT install prompt.
func RemoteURL(ctx context.Context, dir, name string) (string, error) {
	out, err := runGit(ctx, dir, "remote", "get-url", name)
	if err == nil {
		return strings.TrimSpace(out), nil
	}
	if fallback, fbErr := readGitConfigRemoteURL(dir, name); fbErr == nil {
		return fallback, nil
	}
	return strings.TrimSpace(out), err
}

// readGitConfigRemoteURL walks upward from dir to locate the git config (handling `.git` directories and
// worktree `gitdir:` pointer files with optional `commondir`) and extracts `url` under `[remote "<name>"]`.
func readGitConfigRemoteURL(dir, name string) (string, error) {
	targetRemote := strings.TrimSpace(name)
	if targetRemote == "" {
		return "", errors.New("empty remote name")
	}
	configPath, err := findGitConfigPath(dir)
	if err != nil {
		return "", err
	}
	raw, err := os.ReadFile(configPath)
	if err != nil {
		return "", err
	}
	inTargetSection := false
	for _, rawLine := range strings.Split(string(raw), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			header := strings.TrimSpace(line[1 : len(line)-1])
			inTargetSection = false
			if len(header) >= 7 && strings.EqualFold(header[:6], "remote") {
				rest := strings.TrimSpace(header[6:])
				if strings.HasPrefix(rest, `"`) && strings.HasSuffix(rest, `"`) && len(rest) >= 2 {
					secName := rest[1 : len(rest)-1]
					inTargetSection = secName == targetRemote
				}
			}
			continue
		}
		if !inTargetSection {
			continue
		}
		key, val, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		if strings.EqualFold(strings.TrimSpace(key), "url") {
			val = strings.TrimSpace(val)
			if len(val) >= 2 && strings.HasPrefix(val, `"`) && strings.HasSuffix(val, `"`) {
				val = val[1 : len(val)-1]
			}
			if val != "" {
				return val, nil
			}
		}
	}
	return "", fmt.Errorf("remote %q not found in %s", targetRemote, configPath)
}

func findGitConfigPath(dir string) (string, error) {
	cur, err := filepath.Abs(strings.TrimSpace(dir))
	if err != nil {
		return "", err
	}
	for {
		dotGit := filepath.Join(cur, ".git")
		info, statErr := os.Stat(dotGit)
		if statErr == nil {
			gitDir := dotGit
			if !info.IsDir() {
				raw, readErr := os.ReadFile(dotGit)
				if readErr != nil {
					return "", readErr
				}
				firstLine := strings.TrimSpace(strings.Split(string(raw), "\n")[0])
				if !strings.HasPrefix(strings.ToLower(firstLine), "gitdir:") {
					return "", errors.New("invalid .git file")
				}
				resolved := strings.TrimSpace(firstLine[len("gitdir:"):])
				if !filepath.IsAbs(resolved) {
					resolved = filepath.Clean(filepath.Join(cur, resolved))
				}
				gitDir = resolved
			}
			// Check gitDir/config first; for linked worktrees, fall back to commondir/config.
			cfg := filepath.Join(gitDir, "config")
			if st, cErr := os.Stat(cfg); cErr == nil && !st.IsDir() {
				return cfg, nil
			}
			if commonRaw, cErr := os.ReadFile(filepath.Join(gitDir, "commondir")); cErr == nil {
				common := strings.TrimSpace(string(commonRaw))
				if common != "" {
					if !filepath.IsAbs(common) {
						common = filepath.Clean(filepath.Join(gitDir, common))
					}
					commonCfg := filepath.Join(common, "config")
					if st, stErr := os.Stat(commonCfg); stErr == nil && !st.IsDir() {
						return commonCfg, nil
					}
				}
			}
			return "", errors.New("git config not found")
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return "", errors.New("not a git repository")
		}
		cur = parent
	}
}

// SyncClone brings the clone of url at dir up to date, cloning it there first. header goes with every request git
// makes, through the environment, so the credential it carries stays out of the clone's configuration and out of
// the process list.
func SyncClone(ctx context.Context, url, dir, header string) error {
	env := append(os.Environ(),
		"GIT_TERMINAL_PROMPT=0",
		"GIT_CONFIG_COUNT=1",
		"GIT_CONFIG_KEY_0=http.extraHeader",
		"GIT_CONFIG_VALUE_0="+header,
	)
	if _, err := os.Stat(filepath.Join(dir, ".git")); err == nil {
		if _, err := runGitEnv(ctx, dir, env, "remote", "set-url", "origin", url); err != nil {
			return err
		}
		_, err := runGitEnv(ctx, dir, env, "fetch", "--prune", "--quiet", "origin")
		return err
	}
	parent := filepath.Dir(dir)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return err
	}
	// The clone moves to dir only once it is whole, so a clone that fails leaves nothing a later one trips on.
	tmp, err := os.MkdirTemp(parent, ".clone-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(tmp)
	if _, err := runGitEnv(ctx, parent, env, "clone", "--quiet", url, tmp); err != nil {
		return err
	}
	return os.Rename(tmp, dir)
}

// RemoteBranchOr is origin's branch as a start point when the clone at dir has it, and origin's default branch
// otherwise.
func RemoteBranchOr(ctx context.Context, dir, branch string) string {
	name := strings.TrimSpace(branch)
	if name != "" {
		if _, err := runGit(ctx, dir, "show-ref", "--verify", "--quiet", "refs/remotes/origin/"+name); err == nil {
			return "origin/" + name
		}
	}
	return "origin/HEAD"
}

// BranchExists reports whether the repository at dir has the local branch.
func BranchExists(ctx context.Context, dir, branch string) bool {
	_, err := runGit(ctx, dir, "show-ref", "--verify", "--quiet", "refs/heads/"+branch)
	return err == nil
}

// CommitsAhead returns how many commits HEAD in dir is ahead of baseRef (0 on error or no commits ahead).
func CommitsAhead(ctx context.Context, dir, baseRef string) int {
	ref := strings.TrimSpace(baseRef)
	if ref == "" {
		ref = "origin/HEAD"
	}
	out, err := runGit(ctx, dir, "rev-list", "--count", ref+"..HEAD")
	if err != nil {
		return 0
	}
	n, err := strconv.Atoi(strings.TrimSpace(out))
	if err != nil || n < 0 {
		return 0
	}
	return n
}

// PushBranchWithHeader pushes HEAD in dir to origin's branch using an environment-injected HTTP auth header
// so the credential never enters .git/config or process arguments. Refuses pushing directly to main/master.
func PushBranchWithHeader(ctx context.Context, dir, branch, header string) error {
	cleanBranch := strings.TrimSpace(branch)
	if cleanBranch == "" || cleanBranch == "main" || cleanBranch == "master" {
		return fmt.Errorf("refusing to push protected or empty branch %q", cleanBranch)
	}
	env := append(os.Environ(),
		"GIT_TERMINAL_PROMPT=0",
		"GIT_CONFIG_COUNT=1",
		"GIT_CONFIG_KEY_0=http.extraHeader",
		"GIT_CONFIG_VALUE_0="+header,
	)
	_, err := runGitEnv(ctx, dir, env, "push", "--set-upstream", "origin", "HEAD:refs/heads/"+cleanBranch)
	return err
}

// SetWorktreeConfig writes settings only the worktree at dir reads, such as the credential its pushes carry, which
// the repository's other worktrees then do not see. Each setting is a key and its value.
func SetWorktreeConfig(ctx context.Context, dir string, settings [][2]string) error {
	if _, err := runGit(ctx, dir, "config", "extensions.worktreeConfig", "true"); err != nil {
		return err
	}
	for _, setting := range settings {
		if _, err := runGit(ctx, dir, "config", "--worktree", setting[0], setting[1]); err != nil {
			return err
		}
	}
	return nil
}

// StatusOptions controls optional work performed by StatusWithOptions.
type StatusOptions struct {
	// IncludeDiff runs `git diff` and `git diff --cached` to populate GitStatus.Diff.
	// Disabled by default because UI diff views fetch per-file diffs on demand via /git/diff.
	IncludeDiff bool
}

// Status collects current branch, branches, changed files (+add/-del), and worktrees.
// Unified diff text (Diff) is omitted by default; use StatusWithOptions with IncludeDiff=true when needed.
func Status(ctx context.Context, dir string) (*model.GitStatus, error) {
	return StatusWithOptions(ctx, dir, StatusOptions{})
}

// StatusWithOptions collects current branch, branches, changed files (+add/-del), worktrees, and optionally unified diff.
func StatusWithOptions(ctx context.Context, dir string, opts StatusOptions) (*model.GitStatus, error) {
	cleanDir := filepath.Clean(strings.TrimSpace(dir))
	res := &model.GitStatus{
		Workspace: cleanDir,
		Branches:  []string{},
		Files:     []model.GitFileChange{},
		Worktrees: []model.GitWorktree{},
	}
	if cleanDir == "" {
		return res, nil
	}
	topAndBranch, err := runGit(ctx, cleanDir, "rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD")
	if err != nil {
		return res, nil
	}
	revLines := strings.Split(strings.TrimSpace(topAndBranch), "\n")
	if len(revLines) == 0 || strings.TrimSpace(revLines[0]) == "" {
		return res, nil
	}
	res.IsRepo = true
	repoRoot := strings.TrimSpace(revLines[0])
	if len(revLines) >= 2 {
		res.Branch = strings.TrimSpace(revLines[1])
	}

	// Phase 1: run independent read-only git queries concurrently (branches, porcelain status, worktrees, remote/stash status).
	var (
		rawBranches  string
		branchesErr  error
		porcelain    string
		porcelainErr error
		wtRaw        string
		wtErr        error
		wg1          sync.WaitGroup
	)
	wg1.Add(4)
	go func() {
		defer wg1.Done()
		rawBranches, branchesErr = runGit(ctx, cleanDir, "for-each-ref", "--format=%(refname:short)", "refs/heads")
	}()
	go func() {
		defer wg1.Done()
		porcelain, porcelainErr = runGit(ctx, cleanDir, "status", "--porcelain=v1")
	}()
	go func() {
		defer wg1.Done()
		wtRaw, wtErr = runGit(ctx, cleanDir, "worktree", "list", "--porcelain")
	}()
	go func() {
		defer wg1.Done()
		fillRemoteStatus(ctx, cleanDir, res)
	}()
	wg1.Wait()

	if branchesErr == nil {
		for _, line := range strings.Split(strings.TrimSpace(rawBranches), "\n") {
			if b := strings.TrimSpace(line); b != "" {
				res.Branches = append(res.Branches, b)
			}
		}
	}

	hasStaged := false
	hasUnstaged := false
	if porcelainErr == nil {
		for _, line := range strings.Split(porcelain, "\n") {
			if len(line) < 4 {
				continue
			}
			x, y := line[0], line[1]
			untracked := x == '?' && y == '?'
			staged := !untracked && x != ' '
			unstaged := !untracked && y != ' '
			if staged {
				hasStaged = true
			}
			if unstaged {
				hasUnstaged = true
			}
			code := strings.TrimSpace(line[:2])
			if code == "" {
				code = "M"
			}
			if untracked {
				code = "?"
			}
			path := strings.TrimSpace(line[3:])
			if idx := strings.Index(path, " -> "); idx >= 0 {
				path = strings.TrimSpace(path[idx+4:])
			}
			res.Files = append(res.Files, model.GitFileChange{
				Path:      path,
				Status:    code,
				Staged:    staged,
				Unstaged:  unstaged,
				Untracked: untracked,
			})
		}
	}

	// Phase 2: only spawn git diff subprocesses when staged or unstaged changes actually exist, and run them concurrently.
	// Full unified diff text is only collected when opts.IncludeDiff is explicitly requested.
	if hasStaged || hasUnstaged {
		var (
			unstagedNumstat string
			stagedNumstat   string
			stagedDiff      string
			unstagedDiff    string
			wg2             sync.WaitGroup
		)
		if hasUnstaged {
			wg2.Add(1)
			go func() {
				defer wg2.Done()
				if ns, err := runGit(ctx, cleanDir, "diff", "--numstat"); err == nil {
					unstagedNumstat = ns
				}
			}()
			if opts.IncludeDiff {
				wg2.Add(1)
				go func() {
					defer wg2.Done()
					if d, err := runGit(ctx, cleanDir, "diff"); err == nil {
						unstagedDiff = d
					}
				}()
			}
		}
		if hasStaged {
			wg2.Add(1)
			go func() {
				defer wg2.Done()
				if ns, err := runGit(ctx, cleanDir, "diff", "--cached", "--numstat"); err == nil {
					stagedNumstat = ns
				}
			}()
			if opts.IncludeDiff {
				wg2.Add(1)
				go func() {
					defer wg2.Done()
					if d, err := runGit(ctx, cleanDir, "diff", "--cached"); err == nil {
						stagedDiff = d
					}
				}()
			}
		}
		wg2.Wait()

		adds := map[string]int{}
		dels := map[string]int{}
		parseNumstat := func(raw string) {
			for _, line := range strings.Split(strings.TrimSpace(raw), "\n") {
				parts := strings.Split(line, "\t")
				if len(parts) < 3 {
					continue
				}
				a, _ := strconv.Atoi(parts[0])
				d, _ := strconv.Atoi(parts[1])
				p := strings.TrimSpace(parts[2])
				adds[p] += a
				dels[p] += d
			}
		}
		parseNumstat(unstagedNumstat)
		parseNumstat(stagedNumstat)
		for i := range res.Files {
			p := res.Files[i].Path
			res.Files[i].Additions = adds[p]
			res.Files[i].Deletions = dels[p]
		}

		if opts.IncludeDiff {
			var diffBuf strings.Builder
			if strings.TrimSpace(stagedDiff) != "" {
				diffBuf.WriteString(stagedDiff)
			}
			if strings.TrimSpace(unstagedDiff) != "" {
				if diffBuf.Len() > 0 {
					diffBuf.WriteString("\n")
				}
				diffBuf.WriteString(unstagedDiff)
			}
			fullDiff := diffBuf.String()
			if len(fullDiff) > maxDiffBytes {
				fullDiff = fullDiff[:maxDiffBytes] + "\n... [diff truncated]"
			}
			res.Diff = fullDiff
		}
	}

	if wtErr == nil {
		var cur *model.GitWorktree
		for _, line := range strings.Split(wtRaw, "\n") {
			line = strings.TrimSpace(line)
			switch {
			case strings.HasPrefix(line, "worktree "):
				if cur != nil {
					res.Worktrees = append(res.Worktrees, *cur)
				}
				p := strings.TrimSpace(strings.TrimPrefix(line, "worktree "))
				cur = &model.GitWorktree{Path: p, IsMain: filepath.Clean(p) == filepath.Clean(repoRoot)}
			case strings.HasPrefix(line, "HEAD ") && cur != nil:
				head := strings.TrimSpace(strings.TrimPrefix(line, "HEAD "))
				if len(head) > 8 {
					head = head[:8]
				}
				cur.Head = head
			case strings.HasPrefix(line, "branch ") && cur != nil:
				b := strings.TrimSpace(strings.TrimPrefix(line, "branch "))
				cur.Branch = strings.TrimPrefix(b, "refs/heads/")
			}
		}
		if cur != nil {
			res.Worktrees = append(res.Worktrees, *cur)
		}
	}

	return res, nil
}

// CreateWorktree creates an isolated git worktree under `<repoRoot>/.worktrees/<safe-branch>`.
func CreateWorktree(ctx context.Context, repoDir, branch, baseBranch string) (string, error) {
	cleanBranch := strings.TrimSpace(branch)
	if cleanBranch == "" {
		return "", errors.New("branch name is required")
	}
	if strings.Contains(cleanBranch, "..") || strings.ContainsAny(cleanBranch, " \t\n~^:?*\\") {
		return "", errors.New("invalid branch name")
	}
	top, err := runGit(ctx, repoDir, "rev-parse", "--show-toplevel")
	if err != nil {
		return "", fmt.Errorf("not a git repository: %w", err)
	}
	repoRoot := strings.TrimSpace(top)
	if err := excludeWorktrees(ctx, repoRoot); err != nil {
		return "", err
	}
	wtPath := worktreePathFor(repoRoot, cleanBranch)
	if err := os.MkdirAll(filepath.Dir(wtPath), 0o755); err != nil {
		return "", err
	}

	// If branch already exists locally, attach it; otherwise create from baseBranch (or HEAD).
	if BranchExists(ctx, repoRoot, cleanBranch) {
		if _, err := runGit(ctx, repoRoot, "worktree", "add", wtPath, cleanBranch); err != nil {
			return "", err
		}
		return wtPath, nil
	}
	// The new branch tracks nothing, so its first push makes a branch of the same name instead of going to the base.
	args := []string{"worktree", "add", "--no-track", "-b", cleanBranch, wtPath}
	if strings.TrimSpace(baseBranch) != "" {
		args = append(args, strings.TrimSpace(baseBranch))
	}
	if _, err := runGit(ctx, repoRoot, args...); err != nil {
		return "", err
	}
	return wtPath, nil
}

// excludeWorktrees keeps the repository's .worktrees folder out of its changes through the repository's own
// info/exclude, which no commit carries.
func excludeWorktrees(ctx context.Context, repoRoot string) error {
	out, err := runGit(ctx, repoRoot, "rev-parse", "--git-common-dir")
	if err != nil {
		return err
	}
	commonDir := strings.TrimSpace(out)
	if !filepath.IsAbs(commonDir) {
		commonDir = filepath.Join(repoRoot, commonDir)
	}
	excludePath := filepath.Join(commonDir, "info", "exclude")
	current, err := os.ReadFile(excludePath)
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	for _, line := range strings.Split(string(current), "\n") {
		if strings.TrimSpace(line) == "/.worktrees/" {
			return nil
		}
	}
	if err := os.MkdirAll(filepath.Dir(excludePath), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(excludePath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	line := "/.worktrees/\n"
	if len(current) > 0 && !strings.HasSuffix(string(current), "\n") {
		line = "\n" + line
	}
	_, err = f.WriteString(line)
	return err
}

func Checkout(ctx context.Context, repoDir, branch string) error {
	b := strings.TrimSpace(branch)
	if b == "" {
		return errors.New("branch is required")
	}
	_, err := runGit(ctx, repoDir, "checkout", b)
	return err
}

func cleanRelPath(relPath string) (string, error) {
	clean := filepath.Clean(strings.TrimSpace(relPath))
	if clean == "" || clean == "." || strings.HasPrefix(clean, "..") || filepath.IsAbs(clean) {
		return "", errors.New("invalid relative file path")
	}
	return clean, nil
}

func runGitWithInput(ctx context.Context, dir string, stdin string, args ...string) (string, error) {
	gitBin, err := GitBinary()
	if err != nil {
		return "", err
	}
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, gitBin, append([]string{"-C", dir}, args...)...)
	cmd.Stdin = strings.NewReader(stdin)
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		msg := strings.TrimSpace(errBuf.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", errors.New(msg)
	}
	return out.String(), nil
}

func RevertFile(ctx context.Context, repoDir, relPath string) error {
	clean, err := cleanRelPath(relPath)
	if err != nil {
		return err
	}
	if status, err := runGit(ctx, repoDir, "--literal-pathspecs", "status", "--porcelain=v1", "--", clean); err == nil {
		trimmed := strings.TrimSpace(status)
		if strings.HasPrefix(trimmed, "??") {
			return os.Remove(filepath.Join(repoDir, clean))
		}
		if strings.HasPrefix(status, "A ") || strings.HasPrefix(status, "AM") {
			_, _ = runGit(ctx, repoDir, "--literal-pathspecs", "reset", "HEAD", "--", clean)
			return os.Remove(filepath.Join(repoDir, clean))
		}
	}
	// Unstage first so staged modifications also restore back to HEAD.
	_, _ = runGit(ctx, repoDir, "--literal-pathspecs", "reset", "HEAD", "--", clean)
	_, err = runGit(ctx, repoDir, "--literal-pathspecs", "checkout", "--", clean)
	return err
}

func StageFile(ctx context.Context, repoDir, relPath string, all bool) error {
	if all {
		_, err := runGit(ctx, repoDir, "add", "-A")
		return err
	}
	clean, err := cleanRelPath(relPath)
	if err != nil {
		return err
	}
	_, err = runGit(ctx, repoDir, "--literal-pathspecs", "add", "--", clean)
	return err
}

func UnstageFile(ctx context.Context, repoDir, relPath string, all bool) error {
	if all {
		_, err := runGit(ctx, repoDir, "reset", "HEAD")
		return err
	}
	clean, err := cleanRelPath(relPath)
	if err != nil {
		return err
	}
	_, err = runGit(ctx, repoDir, "--literal-pathspecs", "reset", "HEAD", "--", clean)
	return err
}

func Commit(ctx context.Context, repoDir, message string) (string, error) {
	msg := strings.TrimSpace(message)
	if msg == "" {
		return "", errors.New("commit message is required")
	}
	if _, err := runGit(ctx, repoDir, "commit", "-m", msg); err != nil {
		return "", err
	}
	sha, err := runGit(ctx, repoDir, "rev-parse", "--short", "HEAD")
	if err != nil {
		return "", nil
	}
	return strings.TrimSpace(sha), nil
}

// FileDiff returns the unified diff and individual hunks for one file (including untracked files).
func FileDiff(ctx context.Context, repoDir, relPath string, staged bool) (*model.GitFileDiff, error) {
	clean, err := cleanRelPath(relPath)
	if err != nil {
		return nil, err
	}
	res := &model.GitFileDiff{
		Path:   clean,
		Staged: staged,
		Hunks:  []model.GitDiffHunk{},
	}

	var raw string
	if staged {
		raw, err = runGit(ctx, repoDir, "--literal-pathspecs", "diff", "--cached", "--no-color", "--no-ext-diff", "--no-textconv", "--", clean)
		if err != nil {
			return nil, err
		}
	} else {
		raw, err = runGit(ctx, repoDir, "--literal-pathspecs", "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--", clean)
		if err != nil {
			return nil, err
		}
		if strings.TrimSpace(raw) == "" {
			if status, sErr := runGit(ctx, repoDir, "--literal-pathspecs", "status", "--porcelain=v1", "--", clean); sErr == nil && strings.HasPrefix(strings.TrimSpace(status), "??") {
				res.Untracked = true
				raw = diffUntrackedFile(ctx, repoDir, clean)
			}
		}
	}
	truncated := len(raw) > maxDiffBytes
	if truncated {
		raw = raw[:maxDiffBytes] + "\n... [diff truncated]"
	}
	res.Diff = raw
	res.Hunks, res.Additions, res.Deletions = ParseUnifiedHunks(raw)
	if !truncated && !res.Untracked && len(res.Hunks) > 0 && strings.Count(raw, "\ndiff --git ") == 0 && strings.HasPrefix(raw, "diff --git ") {
		// A proof binds the displayed snapshot and hunk position to the worktree, path, and index side.
		snapshot := sha256.Sum256([]byte(raw))
		for i := range res.Hunks {
			identity := fmt.Sprintf("%q:%q:%t:%d:%x", filepath.Clean(repoDir), clean, staged, i, snapshot)
			res.Hunks[i].HunkProof = fmt.Sprintf("%x", sha256.Sum256([]byte(identity)))
		}
	}
	return res, nil
}

func diffUntrackedFile(ctx context.Context, repoDir, relPath string) string {
	gitBin, err := GitBinary()
	if err != nil {
		return ""
	}
	// `git diff --no-index` returns exit code 1 when files differ; read stdout directly.
	if _, ok := ctx.Deadline(); !ok {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
	}
	cmd := exec.CommandContext(ctx, gitBin, "-C", repoDir, "diff", "--no-index", "--no-color", "--", "/dev/null", relPath)
	var out bytes.Buffer
	cmd.Stdout = &out
	_ = cmd.Run()
	return out.String()
}

// ParseUnifiedHunks splits a single-file unified diff into standalone patches applyable via `git apply`.
func ParseUnifiedHunks(raw string) ([]model.GitDiffHunk, int, int) {
	if strings.TrimSpace(raw) == "" {
		return []model.GitDiffHunk{}, 0, 0
	}
	lines := strings.Split(strings.TrimSuffix(raw, "\n"), "\n")
	var headerLines []string
	var hunks []model.GitDiffHunk
	var cur *model.GitDiffHunk
	adds, dels := 0, 0

	flush := func() {
		if cur == nil {
			return
		}
		var patch strings.Builder
		for _, hl := range headerLines {
			patch.WriteString(hl)
			patch.WriteByte('\n')
		}
		for _, l := range cur.Lines {
			patch.WriteString(l)
			patch.WriteByte('\n')
		}
		cur.Patch = patch.String()
		hunks = append(hunks, *cur)
		cur = nil
	}

	for _, line := range lines {
		if strings.HasPrefix(line, "@@ ") {
			flush()
			oldStart, oldLines, newStart, newLines := parseHunkHeader(line)
			cur = &model.GitDiffHunk{
				Index:    len(hunks),
				Header:   line,
				OldStart: oldStart,
				OldLines: oldLines,
				NewStart: newStart,
				NewLines: newLines,
				Lines:    []string{line},
			}
			continue
		}
		if cur == nil {
			headerLines = append(headerLines, line)
			continue
		}
		if strings.HasPrefix(line, "+") && !strings.HasPrefix(line, "+++") {
			adds++
		} else if strings.HasPrefix(line, "-") && !strings.HasPrefix(line, "---") {
			dels++
		}
		cur.Lines = append(cur.Lines, line)
	}
	flush()
	return hunks, adds, dels
}

func parseHunkHeader(header string) (oldStart, oldLines, newStart, newLines int) {
	// Format: @@ -10,5 +12,7 @@ optional context
	fields := strings.Fields(header)
	if len(fields) < 3 {
		return 0, 0, 0, 0
	}
	parseRange := func(tok string) (int, int) {
		tok = strings.TrimLeft(tok, "-+")
		if a, b, ok := strings.Cut(tok, ","); ok {
			s, _ := strconv.Atoi(a)
			l, _ := strconv.Atoi(b)
			return s, l
		}
		s, _ := strconv.Atoi(tok)
		return s, 1
	}
	oldStart, oldLines = parseRange(fields[1])
	newStart, newLines = parseRange(fields[2])
	return
}

// ApplyHunk stages, unstages, or discards a single hunk of a tracked file using `git apply`.
func ApplyHunk(ctx context.Context, repoDir, relPath string, hunkIndex int, action, proof string) error {
	if proof == "" {
		return errors.New("hunk proof required; refresh the file diff")
	}
	staged := action == "unstage"
	diff, err := FileDiff(ctx, repoDir, relPath, staged)
	if err != nil {
		return err
	}
	if hunkIndex < 0 || hunkIndex >= len(diff.Hunks) {
		return fmt.Errorf("hunk index %d out of range (%d hunks)", hunkIndex, len(diff.Hunks))
	}
	if diff.Hunks[hunkIndex].HunkProof != proof {
		return errors.New("hunk diff changed; refresh the file diff")
	}
	patch := diff.Hunks[hunkIndex].Patch
	switch action {
	case "stage":
		_, err = runGitWithInput(ctx, repoDir, patch, "apply", "--cached", "--recount", "-")
	case "unstage":
		_, err = runGitWithInput(ctx, repoDir, patch, "apply", "--cached", "-R", "--recount", "-")
	case "discard":
		_, err = runGitWithInput(ctx, repoDir, patch, "apply", "-R", "--recount", "-")
	default:
		return fmt.Errorf("unsupported hunk action: %s", action)
	}
	return err
}

const (
	fileListCacheTTL        = 8 * time.Second
	maxFileListCacheEntries = 64
	maxWalkCachedFiles      = 50_000
)

type cachedFileSnapshot struct {
	files     []string
	lower     []string
	version   string
	expiresAt time.Time
}

var fileListCache = struct {
	mu      sync.RWMutex
	entries map[string]cachedFileSnapshot
}{entries: make(map[string]cachedFileSnapshot)}

// InvalidateFileListCache drops the cached file listing snapshot for dir (or all entries if dir is empty).
func InvalidateFileListCache(dir string) {
	fileListCache.mu.Lock()
	defer fileListCache.mu.Unlock()
	if strings.TrimSpace(dir) == "" {
		clear(fileListCache.entries)
		return
	}
	delete(fileListCache.entries, filepath.Clean(strings.TrimSpace(dir)))
}

func loadFileSnapshot(ctx context.Context, dir string) (cachedFileSnapshot, error) {
	cleanDir := filepath.Clean(strings.TrimSpace(dir))
	now := time.Now()
	fileListCache.mu.RLock()
	if snap, ok := fileListCache.entries[cleanDir]; ok && now.Before(snap.expiresAt) {
		fileListCache.mu.RUnlock()
		return snap, nil
	}
	fileListCache.mu.RUnlock()

	var files []string
	if out, err := runGit(ctx, cleanDir, "ls-files", "--cached", "--others", "--exclude-standard"); err == nil {
		for _, line := range strings.Split(strings.TrimSpace(out), "\n") {
			if p := strings.TrimSpace(line); p != "" {
				files = append(files, p)
			}
		}
	} else {
		skipDirs := map[string]bool{
			".git": true, "node_modules": true, ".build": true, ".derived": true,
			".worktrees": true, "dist": true, "build": true, ".next": true,
		}
		_ = filepath.WalkDir(cleanDir, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if d.IsDir() {
				if path != cleanDir && skipDirs[d.Name()] {
					return filepath.SkipDir
				}
				return nil
			}
			rel, rErr := filepath.Rel(cleanDir, path)
			if rErr != nil {
				return nil
			}
			files = append(files, rel)
			if len(files) >= maxWalkCachedFiles {
				return fs.SkipAll
			}
			return nil
		})
		sort.Strings(files)
	}

	lower := make([]string, len(files))
	h := sha256.New()
	for i, f := range files {
		lower[i] = strings.ToLower(f)
		_, _ = h.Write([]byte(f))
		_, _ = h.Write([]byte{0})
	}
	snap := cachedFileSnapshot{
		files:     files,
		lower:     lower,
		version:   hex.EncodeToString(h.Sum(nil)[:8]),
		expiresAt: now.Add(fileListCacheTTL),
	}

	fileListCache.mu.Lock()
	if len(fileListCache.entries) >= maxFileListCacheEntries {
		for k, v := range fileListCache.entries {
			if !now.Before(v.expiresAt) {
				delete(fileListCache.entries, k)
			}
		}
		if len(fileListCache.entries) >= maxFileListCacheEntries {
			clear(fileListCache.entries)
		}
	}
	fileListCache.entries[cleanDir] = snap
	fileListCache.mu.Unlock()
	return snap, nil
}

// SearchFiles lists workspace files quickly (cached git ls-files snapshot when available,
// else bounded WalkDir) filtered in memory for `@file` composer mentions.
func SearchFiles(ctx context.Context, dir, query string, limit int) ([]string, error) {
	files, _, err := SearchFilesWithVersion(ctx, dir, query, limit)
	return files, err
}

// SearchFilesWithVersion is SearchFiles plus a stable snapshot version hash suitable for weak ETags.
func SearchFilesWithVersion(ctx context.Context, dir, query string, limit int) ([]string, string, error) {
	if limit <= 0 || limit > 200 {
		limit = 80
	}
	snap, err := loadFileSnapshot(ctx, dir)
	if err != nil {
		return nil, "", err
	}
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]string, 0, min(limit, len(snap.files)))
	for i, p := range snap.files {
		if q == "" || strings.Contains(snap.lower[i], q) {
			out = append(out, p)
			if len(out) >= limit {
				break
			}
		}
	}
	return out, snap.version, nil
}

// FastCurrentBranch resolves the checked-out branch name directly from .git/HEAD without
// spawning a git subprocess, falling back to CurrentBranch when .git/HEAD cannot be parsed.
func FastCurrentBranch(ctx context.Context, dir string) string {
	if b, ok := readGitHeadBranch(dir); ok {
		return b
	}
	b, _ := CurrentBranch(ctx, dir)
	return b
}

func readGitHeadBranch(dir string) (string, bool) {
	cur, err := filepath.Abs(strings.TrimSpace(dir))
	if err != nil {
		return "", false
	}
	for {
		dotGit := filepath.Join(cur, ".git")
		info, statErr := os.Stat(dotGit)
		if statErr == nil {
			gitDir := dotGit
			if !info.IsDir() {
				raw, readErr := os.ReadFile(dotGit)
				if readErr != nil {
					return "", false
				}
				firstLine := strings.TrimSpace(strings.Split(string(raw), "\n")[0])
				if !strings.HasPrefix(strings.ToLower(firstLine), "gitdir:") {
					return "", false
				}
				resolved := strings.TrimSpace(firstLine[len("gitdir:"):])
				if !filepath.IsAbs(resolved) {
					resolved = filepath.Clean(filepath.Join(cur, resolved))
				}
				gitDir = resolved
			}
			headRaw, headErr := os.ReadFile(filepath.Join(gitDir, "HEAD"))
			if headErr != nil {
				return "", false
			}
			line := strings.TrimSpace(strings.Split(string(headRaw), "\n")[0])
			if line == "" {
				return "", false
			}
			if ref, ok := strings.CutPrefix(line, "ref:"); ok {
				ref = strings.TrimSpace(ref)
				ref = strings.TrimPrefix(ref, "refs/heads/")
				return ref, true
			}
			// Detached HEAD commit SHA.
			return line, true
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return "", false
		}
		cur = parent
	}
}

const (
	// defaultCommitLogLimit and maxCommitLogLimit bound how many commits LogCommits lists.
	defaultCommitLogLimit = 40
	maxCommitLogLimit     = 200
	// maxCommitDiffBytes caps the patch CommitDiff returns.
	maxCommitDiffBytes = 256 * 1024
	// maxWorkingDiffBytes caps the uncommitted diff WorkingDiff returns.
	maxWorkingDiffBytes = 256 * 1024
	// maxWorkingDiffUntracked caps how many new files WorkingDiff reads.
	maxWorkingDiffUntracked = 200
)

// commitLogFormat starts each commit with a record separator and splits its fields with unit separators, so subjects
// with tabs, pipes or newlines in their body stay whole: full SHA, short SHA, subject, author, ISO-8601 author date
// and relative date.
const commitLogFormat = "%x1e%H%x1f%h%x1f%s%x1f%an%x1f%aI%x1f%ar"

// commitRefPattern is what CommitDiff accepts as a commit: a SHA or a ref such as main, HEAD~2 or v1.2^{commit}.
var commitRefPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._/~^@{}-]*$`)

// hasCommits reports whether the repository at dir has a HEAD commit.
func hasCommits(ctx context.Context, dir string) bool {
	_, err := runGit(ctx, dir, "rev-parse", "--verify", "--quiet", "HEAD^{commit}")
	return err == nil
}

// LogCommits lists the newest commits reachable from HEAD with their line counts. limit defaults to 40 and is
// clamped to 1..200. A repository without commits gives an empty list; a folder that is no repository an error.
func LogCommits(ctx context.Context, dir string, limit int) ([]model.GitCommitEntry, error) {
	switch {
	case limit <= 0:
		limit = defaultCommitLogLimit
	case limit > maxCommitLogLimit:
		limit = maxCommitLogLimit
	}
	if _, err := runGit(ctx, dir, "rev-parse", "--git-dir"); err != nil {
		return nil, err
	}
	if !hasCommits(ctx, dir) {
		return []model.GitCommitEntry{}, nil
	}
	out, err := runGit(ctx, dir, "log", "-n", strconv.Itoa(limit), "--no-color", "--no-renames", "--format="+commitLogFormat, "--numstat")
	if err != nil {
		return nil, err
	}
	return parseCommitLog(out), nil
}

// parseCommitLog reads git log output in commitLogFormat, each commit optionally followed by its --numstat lines.
func parseCommitLog(raw string) []model.GitCommitEntry {
	entries := []model.GitCommitEntry{}
	for _, record := range strings.Split(raw, "\x1e") {
		record = strings.TrimLeft(record, "\r\n")
		if strings.TrimSpace(record) == "" {
			continue
		}
		header, rest, _ := strings.Cut(record, "\n")
		fields := strings.Split(header, "\x1f")
		if len(fields) < 6 {
			continue
		}
		entry := model.GitCommitEntry{
			SHA:          fields[0],
			ShortSHA:     fields[1],
			Subject:      fields[2],
			Author:       fields[3],
			Date:         fields[4],
			RelativeDate: strings.TrimSpace(fields[5]),
		}
		for _, line := range strings.Split(rest, "\n") {
			parts := strings.SplitN(line, "\t", 3)
			if len(parts) < 3 {
				continue
			}
			entry.FilesChanged++
			// Binary files report "-" for both counts.
			a, _ := strconv.Atoi(parts[0])
			d, _ := strconv.Atoi(parts[1])
			entry.Additions += a
			entry.Deletions += d
		}
		entries = append(entries, entry)
	}
	return entries
}

// validateCommitRef rejects anything but a single commit name, so a request cannot pass git an option such as
// --output=, a range, or a second argument.
func validateCommitRef(ref string) error {
	if ref == "" {
		return errors.New("commit is required")
	}
	if len(ref) > 256 || strings.Contains(ref, "..") || !commitRefPattern.MatchString(ref) {
		return fmt.Errorf("invalid commit %q", ref)
	}
	return nil
}

// CommitDiff returns one commit's metadata, changed files and unified patch, capped at 256 KiB on a line boundary. A
// merge commit is compared with its first parent and a root commit with the empty tree.
func CommitDiff(ctx context.Context, dir string, sha string) (*model.GitCommitDiff, error) {
	if err := validateCommitRef(sha); err != nil {
		return nil, err
	}
	resolved, err := runGit(ctx, dir, "rev-parse", "--verify", "--quiet", sha+"^{commit}")
	if err != nil {
		return nil, fmt.Errorf("commit %q not found", sha)
	}
	full := strings.TrimSpace(resolved)
	meta, err := runGit(ctx, dir, "log", "-1", "--no-color", "--format="+commitLogFormat, full)
	if err != nil {
		return nil, err
	}
	entries := parseCommitLog(meta)
	if len(entries) == 0 {
		return nil, fmt.Errorf("commit %q could not be read", sha)
	}
	parents, err := runGit(ctx, dir, "rev-list", "--parents", "-n", "1", full)
	if err != nil {
		return nil, err
	}
	var nameArgs, numArgs, patchArgs []string
	if fields := strings.Fields(parents); len(fields) > 1 {
		pair := []string{fields[1], full}
		nameArgs = append([]string{"diff", "--no-renames", "--name-status"}, pair...)
		numArgs = append([]string{"diff", "--no-renames", "--numstat"}, pair...)
		patchArgs = append([]string{"diff", "--no-renames", "--no-color"}, pair...)
	} else {
		tree := []string{"diff-tree", "-r", "--root", "--no-commit-id", "--no-renames"}
		nameArgs = append(append([]string{}, tree...), "--name-status", full)
		numArgs = append(append([]string{}, tree...), "--numstat", full)
		patchArgs = append(append([]string{}, tree...), "-p", "--no-color", full)
	}
	nameStatus, err := runGit(ctx, dir, nameArgs...)
	if err != nil {
		return nil, err
	}
	numstat, err := runGit(ctx, dir, numArgs...)
	if err != nil {
		return nil, err
	}
	patch, err := runGit(ctx, dir, patchArgs...)
	if err != nil {
		return nil, err
	}
	res := &model.GitCommitDiff{Commit: entries[0], Files: parseNameStatusNumstat(nameStatus, numstat)}
	res.Commit.FilesChanged, res.Commit.Additions, res.Commit.Deletions = len(res.Files), 0, 0
	for _, f := range res.Files {
		res.Commit.Additions += f.Additions
		res.Commit.Deletions += f.Deletions
	}
	res.Diff = capDiffOnLine(patch, maxCommitDiffBytes)
	return res, nil
}

// capDiffOnLine cuts a diff longer than maxBytes at the last whole line that fits and notes the cut.
func capDiffOnLine(diff string, maxBytes int) string {
	if len(diff) <= maxBytes {
		return diff
	}
	cut := diff[:maxBytes]
	if i := strings.LastIndexByte(cut, '\n'); i > 0 {
		cut = cut[:i]
	}
	return cut + fmt.Sprintf("\n... [diff truncated: %d bytes in total, first %d KB shown]\n", len(diff), maxBytes/1024)
}

// WorkingDiff is every uncommitted change at dir as one unified diff: staged and unstaged edits against HEAD, then
// each new untracked file, capped at 256 KiB on a line boundary. A repository without commits diffs the index and
// the working tree instead.
func WorkingDiff(ctx context.Context, dir string) (string, error) {
	var b strings.Builder
	if hasCommits(ctx, dir) {
		tracked, err := runGit(ctx, dir, "diff", "--no-color", "--no-renames", "HEAD")
		if err != nil {
			return "", err
		}
		b.WriteString(tracked)
	} else {
		staged, err := runGit(ctx, dir, "diff", "--cached", "--no-color", "--no-renames")
		if err != nil {
			return "", err
		}
		unstaged, err := runGit(ctx, dir, "diff", "--no-color", "--no-renames")
		if err != nil {
			return "", err
		}
		b.WriteString(staged)
		b.WriteString(unstaged)
	}
	untracked, err := runGit(ctx, dir, "ls-files", "--others", "--exclude-standard", "-z")
	if err != nil {
		return "", err
	}
	count := 0
	for _, rel := range strings.Split(untracked, "\x00") {
		if rel == "" {
			continue
		}
		if count >= maxWorkingDiffUntracked || b.Len() > maxWorkingDiffBytes {
			break
		}
		count++
		patch := diffUntrackedFile(ctx, dir, rel)
		if patch == "" {
			continue
		}
		if b.Len() > 0 && !strings.HasSuffix(b.String(), "\n") {
			b.WriteString("\n")
		}
		b.WriteString(patch)
	}
	return capDiffOnLine(b.String(), maxWorkingDiffBytes), nil
}
