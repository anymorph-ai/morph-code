package agent

import (
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

type cachedGitIgnore struct {
	matcher     *GitIgnoreMatcher
	gitignoreMT time.Time
	excludeMT   time.Time
	checkedAt   time.Time
}

var (
	gitIgnoreCacheMu sync.RWMutex
	gitIgnoreCache   = map[string]cachedGitIgnore{}
)

func fileModTime(path string) time.Time {
	if st, err := os.Stat(path); err == nil {
		return st.ModTime()
	}
	return time.Time{}
}

// LoadGitIgnoreCached returns a mtime-validated cached GitIgnoreMatcher for root.
func LoadGitIgnoreCached(root string) *GitIgnoreMatcher {
	root = strings.TrimSpace(root)
	if root == "" {
		return &GitIgnoreMatcher{}
	}
	giPath := filepath.Join(root, ".gitignore")
	exPath := filepath.Join(root, ".git", "info", "exclude")
	giMT := fileModTime(giPath)
	exMT := fileModTime(exPath)

	gitIgnoreCacheMu.RLock()
	if c, ok := gitIgnoreCache[root]; ok && c.gitignoreMT.Equal(giMT) && c.excludeMT.Equal(exMT) {
		gitIgnoreCacheMu.RUnlock()
		return c.matcher
	}
	gitIgnoreCacheMu.RUnlock()

	m := LoadGitIgnore(root)
	gitIgnoreCacheMu.Lock()
	if len(gitIgnoreCache) > 64 {
		clear(gitIgnoreCache)
	}
	gitIgnoreCache[root] = cachedGitIgnore{
		matcher:     m,
		gitignoreMT: giMT,
		excludeMT:   exMT,
		checkedAt:   time.Now(),
	}
	gitIgnoreCacheMu.Unlock()
	return m
}

type gitignoreRule struct {
	pattern  string
	negated  bool
	dirOnly  bool
	hasSlash bool
}

// GitIgnoreMatcher evaluates workspace .gitignore rules in pure Go (no external git/rg required).
type GitIgnoreMatcher struct {
	rules []gitignoreRule
}

// LoadGitIgnore reads <root>/.gitignore and <root>/.git/info/exclude when present.
func LoadGitIgnore(root string) *GitIgnoreMatcher {
	m := &GitIgnoreMatcher{}
	if strings.TrimSpace(root) == "" {
		return m
	}
	for _, rel := range []string{".gitignore", filepath.Join(".git", "info", "exclude")} {
		raw, err := os.ReadFile(filepath.Join(root, rel))
		if err != nil {
			continue
		}
		m.parse(string(raw))
	}
	return m
}

func (m *GitIgnoreMatcher) parse(content string) {
	for _, line := range strings.Split(content, "\n") {
		line = strings.TrimSpace(strings.TrimSuffix(line, "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		r := gitignoreRule{}
		if strings.HasPrefix(line, "!") {
			r.negated = true
			line = strings.TrimPrefix(line, "!")
		}
		if strings.HasSuffix(line, "/") {
			r.dirOnly = true
			line = strings.TrimSuffix(line, "/")
		}
		line = strings.TrimPrefix(line, "/")
		if line == "" {
			continue
		}
		r.hasSlash = strings.Contains(line, "/")
		r.pattern = line
		m.rules = append(m.rules, r)
	}
}

// Ignored reports whether relPath (relative to workspace root, forward-slashed) is ignored.
func (m *GitIgnoreMatcher) Ignored(relPath string, isDir bool) bool {
	if m == nil || len(m.rules) == 0 || relPath == "" || relPath == "." {
		return false
	}
	relPath = filepath.ToSlash(strings.TrimPrefix(relPath, "./"))
	base := filepath.Base(relPath)
	ignored := false
	for _, r := range m.rules {
		if r.dirOnly && !isDir {
			continue
		}
		matched := false
		if r.hasSlash {
			matched = globMatchPath(r.pattern, relPath)
		} else {
			if ok, _ := filepath.Match(r.pattern, base); ok {
				matched = true
			} else if strings.Contains(r.pattern, "**") {
				matched = globMatchPath(r.pattern, relPath)
			}
		}
		if matched {
			ignored = !r.negated
		}
	}
	return ignored
}

func globMatchPath(pattern, path string) bool {
	if pattern == path {
		return true
	}
	if strings.HasPrefix(pattern, "**/") {
		sub := strings.TrimPrefix(pattern, "**/")
		if ok, _ := filepath.Match(sub, filepath.Base(path)); ok {
			return true
		}
		if ok, _ := filepath.Match(sub, path); ok {
			return true
		}
		if strings.HasSuffix(path, "/"+sub) {
			return true
		}
	}
	if strings.HasSuffix(pattern, "/**") {
		prefix := strings.TrimSuffix(pattern, "/**")
		if path == prefix || strings.HasPrefix(path, prefix+"/") {
			return true
		}
	}
	ok, _ := filepath.Match(pattern, path)
	return ok
}
