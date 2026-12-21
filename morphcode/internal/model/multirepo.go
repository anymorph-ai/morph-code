package model

import (
	"errors"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

// MaxProjectAdditionalRepos caps the sibling repositories one project can attach.
const MaxProjectAdditionalRepos = 12

// ProjectRepo is a sibling repository attached to a project next to its primary workspace.
type ProjectRepo struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	Path          string `json:"path"`
	DefaultBranch string `json:"defaultBranch,omitempty"`
	AddedAt       string `json:"addedAt"`
}

// ThreadWorktree is a thread's worktree in one of its project's sibling repositories, on the thread's branch.
type ThreadWorktree struct {
	RepoID       string `json:"repoId"`
	Name         string `json:"name"`
	RepoPath     string `json:"repoPath"`
	WorktreePath string `json:"worktreePath"`
	Branch       string `json:"branch"`
	BaseBranch   string `json:"baseBranch,omitempty"`
}

// NormalizeProjectRepoName trims name, defaults it to the folder name of path, and rejects names that are empty,
// "." or "..", hold control characters, or run past 80 characters.
func NormalizeProjectRepoName(name, path string) (string, error) {
	n := strings.TrimSpace(name)
	if n == "" {
		n = strings.TrimSpace(filepath.Base(filepath.Clean(strings.TrimSpace(path))))
	}
	if n == "" || n == "." || n == ".." || n == string(filepath.Separator) {
		return "", errors.New("repo name is required")
	}
	if utf8.RuneCountInString(n) > 80 {
		return "", errors.New("repo name is longer than 80 characters")
	}
	for _, r := range n {
		if unicode.IsControl(r) {
			return "", errors.New("repo name contains control characters")
		}
	}
	return n, nil
}
