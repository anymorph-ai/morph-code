package server

import (
	"bytes"
	"context"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
)

type ghRepoFile struct {
	Owner string
	Repo  string
	// Segments holds every path segment after `/blob/`, `/raw/`, or `/{owner}/{repo}/` on raw.githubusercontent.com.
	// Keeping the segments allows handling both single-segment refs (commit SHAs, `main`) and slash branches (`feat/foo`).
	Segments []string
}

// parseGitHubRepoFileURL parses GitHub blob/raw and raw.githubusercontent.com file URLs.
// Rejects traversal segments, NUL bytes, and flag-like refs so callers can safely pass refs to git.
func parseGitHubRepoFileURL(rawURL string) (ghRepoFile, bool) {
	trimmed := strings.TrimSpace(rawURL)
	if trimmed == "" {
		return ghRepoFile{}, false
	}
	u, err := url.Parse(trimmed)
	if err != nil || (u.Scheme != "https" && u.Scheme != "http") {
		return ghRepoFile{}, false
	}
	host := strings.ToLower(strings.TrimSpace(u.Hostname()))
	rawPath := strings.TrimPrefix(u.Path, "/")
	if rawPath == "" {
		return ghRepoFile{}, false
	}
	parts := strings.Split(rawPath, "/")
	for i, seg := range parts {
		if unesc, err := url.PathUnescape(seg); err == nil {
			seg = unesc
		}
		if seg == "" || seg == "." || seg == ".." || strings.ContainsRune(seg, '\x00') || strings.Contains(seg, "\\") {
			return ghRepoFile{}, false
		}
		parts[i] = seg
	}

	var owner, repo string
	var rest []string
	switch host {
	case "github.com", "www.github.com":
		// /{owner}/{repo}/blob/{ref...}/{path...}
		// /{owner}/{repo}/raw/{ref...}/{path...}
		if len(parts) < 5 {
			return ghRepoFile{}, false
		}
		if parts[2] != "blob" && parts[2] != "raw" {
			return ghRepoFile{}, false
		}
		owner, repo = parts[0], parts[1]
		rest = parts[3:]
	case "raw.githubusercontent.com":
		// /{owner}/{repo}/{ref...}/{path...}
		// /{owner}/{repo}/refs/heads/{branch...}/{path...}
		// /{owner}/{repo}/refs/tags/{tag...}/{path...}
		if len(parts) < 4 {
			return ghRepoFile{}, false
		}
		owner, repo = parts[0], parts[1]
		rest = parts[2:]
		if len(rest) >= 4 && rest[0] == "refs" && (rest[1] == "heads" || rest[1] == "tags") {
			rest = rest[2:]
		}
	default:
		return ghRepoFile{}, false
	}

	if len(rest) < 2 {
		return ghRepoFile{}, false
	}
	if strings.HasPrefix(rest[0], "-") {
		return ghRepoFile{}, false
	}
	return ghRepoFile{
		Owner:    strings.ToLower(owner),
		Repo:     strings.ToLower(strings.TrimSuffix(repo, ".git")),
		Segments: rest,
	}, true
}

// candidateRefPaths returns (ref, filePath) splits ordered from single-segment ref (SHA / `main`)
// to multi-segment branch names (`aaron/profile-home`, up to 3 segments).
func (g ghRepoFile) candidateRefPaths() [][2]string {
	maxRefSegs := 3
	if len(g.Segments)-1 < maxRefSegs {
		maxRefSegs = len(g.Segments) - 1
	}
	out := make([][2]string, 0, maxRefSegs)
	for split := 1; split <= maxRefSegs; split++ {
		ref := strings.Join(g.Segments[:split], "/")
		if strings.HasPrefix(ref, "-") || strings.Contains(ref, ":") || strings.Contains(ref, "..") {
			continue
		}
		rel := path.Clean(strings.Join(g.Segments[split:], "/"))
		if rel == "" || rel == "." || rel == ".." || strings.HasPrefix(rel, "/") || strings.HasPrefix(rel, "../") {
			continue
		}
		out = append(out, [2]string{ref, rel})
	}
	return out
}

func isCommitSHARef(ref string) bool {
	if len(ref) < 7 || len(ref) > 40 {
		return false
	}
	for i := 0; i < len(ref); i++ {
		c := ref[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

// parseGitHubRemoteSlug extracts (owner, repo) from SSH or HTTPS GitHub remote URLs.
func parseGitHubRemoteSlug(remoteURL string) (owner, repo string, ok bool) {
	s := strings.TrimSpace(remoteURL)
	if s == "" {
		return "", "", false
	}
	var tail string
	switch {
	case strings.HasPrefix(s, "git@github.com:"):
		tail = strings.TrimPrefix(s, "git@github.com:")
	case strings.HasPrefix(s, "ssh://git@github.com/"):
		tail = strings.TrimPrefix(s, "ssh://git@github.com/")
	case strings.HasPrefix(s, "https://github.com/"), strings.HasPrefix(s, "http://github.com/"):
		u, err := url.Parse(s)
		if err != nil {
			return "", "", false
		}
		tail = strings.TrimPrefix(u.Path, "/")
	default:
		if u, err := url.Parse(s); err == nil && strings.EqualFold(u.Hostname(), "github.com") {
			tail = strings.TrimPrefix(u.Path, "/")
		} else {
			return "", "", false
		}
	}
	tail = strings.TrimSuffix(strings.Trim(tail, "/"), ".git")
	parts := strings.Split(tail, "/")
	if len(parts) < 2 || parts[0] == "" || parts[1] == "" {
		return "", "", false
	}
	return strings.ToLower(parts[0]), strings.ToLower(parts[1]), true
}

type cachedGitSlug struct {
	owner     string
	repo      string
	ok        bool
	checkedAt time.Time
}

var (
	gitSlugCacheMu sync.RWMutex
	gitSlugCache   = map[string]cachedGitSlug{}
)

func gitRemoteGitHubSlug(dir string) (string, string, bool) {
	cleanDir := filepath.Clean(strings.TrimSpace(dir))
	if cleanDir == "" || cleanDir == "." {
		return "", "", false
	}
	now := time.Now()
	gitSlugCacheMu.RLock()
	if entry, found := gitSlugCache[cleanDir]; found && now.Sub(entry.checkedAt) < 60*time.Second {
		gitSlugCacheMu.RUnlock()
		return entry.owner, entry.repo, entry.ok
	}
	gitSlugCacheMu.RUnlock()

	owner, repo, ok := probeGitRemoteGitHubSlug(cleanDir)

	gitSlugCacheMu.Lock()
	if len(gitSlugCache) > 256 {
		clear(gitSlugCache)
	}
	gitSlugCache[cleanDir] = cachedGitSlug{owner: owner, repo: repo, ok: ok, checkedAt: now}
	gitSlugCacheMu.Unlock()
	return owner, repo, ok
}

func probeGitRemoteGitHubSlug(dir string) (string, string, bool) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return "", "", false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	// Fast path: origin remote.
	if out, err := exec.CommandContext(ctx, gitBin, "-C", dir, "remote", "get-url", "origin").Output(); err == nil {
		if owner, repo, ok := parseGitHubRemoteSlug(string(out)); ok {
			return owner, repo, true
		}
	}
	// Fallback: inspect all configured remotes in case the primary remote isn't named origin.
	if out, err := exec.CommandContext(ctx, gitBin, "-C", dir, "remote", "-v").Output(); err == nil {
		for _, line := range strings.Split(string(out), "\n") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				if owner, repo, ok := parseGitHubRemoteSlug(fields[1]); ok {
					return owner, repo, true
				}
			}
		}
	}
	return "", "", false
}

func gitShowFileBytes(dir, ref, relPath string, maxBytes int64) ([]byte, bool) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return nil, false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()

	spec := ref + ":" + relPath
	cmd := exec.CommandContext(ctx, gitBin, "-C", dir, "show", spec)
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, false
	}
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	if err := cmd.Start(); err != nil {
		return nil, false
	}
	data, readErr := io.ReadAll(io.LimitReader(stdout, maxBytes+1))
	waitErr := cmd.Wait()
	if readErr != nil || waitErr != nil || len(data) == 0 || int64(len(data)) > maxBytes {
		return nil, false
	}
	return data, true
}

type resolvedGitHubFile struct {
	Data         []byte
	RelPath      string
	OnDiskPath   string
	ImmutableRef bool
}

// resolveGitHubFileInDirs resolves a GitHub blob/raw URL against local git checkouts belonging to the member.
// Only repositories whose configured GitHub remote matches the URL's owner/repo are consulted.
// Prefers exact `git show <ref>:<path>` (works across branches/worktrees sharing the git object store),
// and falls back to the checked-out file on disk within pathWithinRoot.
func resolveGitHubFileInDirs(rawURL string, dirs []string, maxBytes int64) (resolvedGitHubFile, bool) {
	gh, ok := parseGitHubRepoFileURL(rawURL)
	if !ok || len(dirs) == 0 {
		return resolvedGitHubFile{}, false
	}
	splits := gh.candidateRefPaths()
	if len(splits) == 0 {
		return resolvedGitHubFile{}, false
	}

	var matchingDirs []string
	seenDirs := make(map[string]bool, len(dirs))
	for _, rawDir := range dirs {
		cleanDir := filepath.Clean(strings.TrimSpace(rawDir))
		if cleanDir == "" || cleanDir == "." || seenDirs[cleanDir] {
			continue
		}
		seenDirs[cleanDir] = true
		owner, repo, matched := gitRemoteGitHubSlug(cleanDir)
		if !matched || owner != gh.Owner || repo != gh.Repo {
			continue
		}
		matchingDirs = append(matchingDirs, cleanDir)
	}
	if len(matchingDirs) == 0 {
		return resolvedGitHubFile{}, false
	}

	// Pass 1: exact git ref object lookup (`git show <ref>:<relPath>`).
	for _, dir := range matchingDirs {
		for _, pair := range splits {
			ref, rel := pair[0], pair[1]
			if data, ok := gitShowFileBytes(dir, ref, rel, maxBytes); ok {
				diskPath := filepath.Join(dir, filepath.FromSlash(rel))
				if !pathWithinRoot(diskPath, dir) {
					diskPath = ""
				}
				return resolvedGitHubFile{
					Data:         data,
					RelPath:      rel,
					OnDiskPath:   diskPath,
					ImmutableRef: isCommitSHARef(ref),
				}, true
			}
		}
	}

	// Pass 2: fallback to local working tree file (e.g. ref not fetched locally or uncommitted edit).
	for _, dir := range matchingDirs {
		for _, pair := range splits {
			_, rel := pair[0], pair[1]
			cand := filepath.Clean(filepath.Join(dir, filepath.FromSlash(rel)))
			if !pathWithinRoot(cand, dir) {
				continue
			}
			info, err := os.Stat(cand)
			if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxBytes {
				continue
			}
			data, err := os.ReadFile(cand)
			if err != nil || len(data) == 0 {
				continue
			}
			return resolvedGitHubFile{
				Data:         data,
				RelPath:      rel,
				OnDiskPath:   cand,
				ImmutableRef: false,
			}, true
		}
	}
	return resolvedGitHubFile{}, false
}
