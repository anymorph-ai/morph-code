package memory

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

const repoKeyCacheTTL = 30 * time.Second

type repoKeyCacheEntry struct {
	repoKey   string
	label     string
	expiresAt time.Time
}

var (
	repoKeyCacheMu sync.RWMutex
	repoKeyCache   = make(map[string]repoKeyCacheEntry)
)

// ClearRepoKeyCache empties the ResolveRepoKey TTL cache (intended for tests).
func ClearRepoKeyCache() {
	repoKeyCacheMu.Lock()
	clear(repoKeyCache)
	repoKeyCacheMu.Unlock()
}

// CanonicalKey is the single source of truth for normalizing member IDs, project keys, and slugs
// into filesystem-safe lowercase identifiers.
func CanonicalKey(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	b.Grow(len(raw))
	lastSep := false
	for _, r := range raw {
		switch {
		case (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9'):
			b.WriteRune(r)
			lastSep = false
		case r == '-' || r == '_':
			if b.Len() > 0 && !lastSep {
				b.WriteRune(r)
				lastSep = true
			}
		case r == ' ' || r == '/' || r == '\\' || r == '.':
			if b.Len() > 0 && !lastSep {
				b.WriteByte('-')
				lastSep = true
			}
		}
	}
	out := strings.Trim(b.String(), "-_")
	if out == "" {
		return "default"
	}
	if len(out) > 64 {
		out = strings.TrimRight(out[:64], "-_")
	}
	if out == "" {
		return "default"
	}
	return out
}

// MemoryRoot returns the member's local memory directory: <DataRoot>/members/<memberKey>/memories.
func MemoryRoot(dataRoot, memberID string) string {
	return filepath.Join(strings.TrimSpace(dataRoot), "members", CanonicalKey(memberID), "memories")
}

// ResolveRepoKey computes a deterministic canonical repository key shared across all git worktrees
// of the same repository. Empty paths and ProjectChats map to "" (global scope).
// Results are cached in memory for 30 seconds keyed by the trimmed workspace path.
func ResolveRepoKey(workspacePath string) (repoKey string, label string) {
	ws := strings.TrimSpace(workspacePath)
	if ws == "" || strings.EqualFold(ws, "ProjectChats") || strings.EqualFold(filepath.Base(ws), "ProjectChats") {
		return "", "global"
	}

	now := time.Now()
	repoKeyCacheMu.RLock()
	if entry, ok := repoKeyCache[ws]; ok && now.Before(entry.expiresAt) {
		repoKeyCacheMu.RUnlock()
		return entry.repoKey, entry.label
	}
	repoKeyCacheMu.RUnlock()

	rk, lbl := computeRepoKey(ws)

	repoKeyCacheMu.Lock()
	repoKeyCache[ws] = repoKeyCacheEntry{
		repoKey:   rk,
		label:     lbl,
		expiresAt: time.Now().Add(repoKeyCacheTTL),
	}
	repoKeyCacheMu.Unlock()
	return rk, lbl
}

func computeRepoKey(ws string) (repoKey string, label string) {
	absWS, err := filepath.Abs(ws)
	if err != nil {
		absWS = ws
	}
	if realWS, err := filepath.EvalSymlinks(absWS); err == nil && realWS != "" {
		absWS = realWS
	}

	if commonDir := gitCommonDir(absWS); commonDir != "" {
		if origin := normalizeGitRemote(gitOriginURL(absWS)); origin != "" {
			slug := repoSlugFromRemote(origin)
			return fmtRepoKey(slug, origin), origin
		}
		// Local git repo without origin: key off the resolved git-common-dir so every worktree matches.
		repoRoot := filepath.Dir(commonDir)
		if filepath.Base(commonDir) != ".git" {
			repoRoot = commonDir
		}
		slug := CanonicalKey(filepath.Base(repoRoot))
		return fmtRepoKey(slug, commonDir), filepath.Base(repoRoot)
	}

	slug := CanonicalKey(filepath.Base(absWS))
	return fmtRepoKey(slug, absWS), filepath.Base(absWS)
}

// GitHubRepoKey matches the normalized github.com origin of a local checkout.
func GitHubRepoKey(fullName string) string {
	origin := normalizeGitRemote("github.com/" + strings.Trim(fullName, "/"))
	return fmtRepoKey(repoSlugFromRemote(origin), origin)
}

func fmtRepoKey(slug, fingerprint string) string {
	slug = CanonicalKey(slug)
	if len(slug) > 32 {
		slug = strings.TrimRight(slug[:32], "-_")
	}
	if slug == "" {
		slug = "repo"
	}
	sum := sha256.Sum256([]byte(fingerprint))
	return slug + "-" + hex.EncodeToString(sum[:])[:12]
}

func gitCommonDir(workspacePath string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", "-C", workspacePath, "rev-parse", "--git-common-dir")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	raw := strings.TrimSpace(string(out))
	if raw == "" {
		return ""
	}
	if !filepath.IsAbs(raw) {
		raw = filepath.Join(workspacePath, raw)
	}
	if abs, err := filepath.Abs(raw); err == nil {
		raw = abs
	}
	if realPath, err := filepath.EvalSymlinks(raw); err == nil && realPath != "" {
		raw = realPath
	}
	return filepath.Clean(raw)
}

func gitOriginURL(workspacePath string) string {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, "git", "-C", workspacePath, "config", "--get", "remote.origin.url")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

// normalizeGitRemote normalizes SSH/HTTPS git remotes (e.g. git@github.com:Org/Repo.git) into
// lowercase host/path form (github.com/org/repo) while stripping any embedded userinfo.
func normalizeGitRemote(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	// Strip scheme if present.
	for _, prefix := range []string{"https://", "http://", "ssh://", "git://"} {
		if strings.HasPrefix(strings.ToLower(s), prefix) {
			s = s[len(prefix):]
			break
		}
	}
	// Strip userinfo (user:pass@ or git@) whenever '@' precedes the first path slash.
	if at := strings.IndexByte(s, '@'); at >= 0 {
		slash := strings.IndexByte(s, '/')
		if slash < 0 || at < slash {
			s = s[at+1:]
		}
	}
	// Convert SCP-style host:org/repo into host/org/repo (but preserve port numbers if numeric).
	if colon := strings.IndexByte(s, ':'); colon >= 0 {
		slash := strings.IndexByte(s, '/')
		if slash < 0 || colon < slash {
			after := s[colon+1:]
			// Check if after starts with digits followed by '/' (explicit port).
			portEnd := strings.IndexByte(after, '/')
			isPort := portEnd > 0
			if isPort {
				for _, r := range after[:portEnd] {
					if r < '0' || r > '9' {
						isPort = false
						break
					}
				}
			}
			if isPort {
				s = s[:colon] + after[portEnd:]
			} else {
				s = s[:colon] + "/" + after
			}
		}
	}
	s = strings.TrimSuffix(strings.Trim(s, "/"), ".git")
	s = strings.ToLower(strings.TrimSpace(s))
	if s == "" || !strings.Contains(s, "/") {
		return ""
	}
	return s
}

func repoSlugFromRemote(normalized string) string {
	parts := strings.Split(normalized, "/")
	for i := len(parts) - 1; i >= 0; i-- {
		if strings.TrimSpace(parts[i]) != "" {
			return CanonicalKey(parts[i])
		}
	}
	return "repo"
}
