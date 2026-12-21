package model

import (
	"errors"
	"fmt"
	"strings"
	"unicode/utf8"
)

// ThreadGroupMaxNameRunes caps a thread group's display name.
const ThreadGroupMaxNameRunes = 80

// ThreadGroup is a member-owned, cross-repo sidebar folder of threads.
// A thread belongs to at most one group; deleting a group leaves its threads untouched.
type ThreadGroup struct {
	ID        string   `json:"id"`
	MemberID  string   `json:"memberId"`
	Name      string   `json:"name"`
	SortOrder int      `json:"sortOrder"`
	Collapsed bool     `json:"collapsed"`
	ThreadIDs []string `json:"threadIds"`
	CreatedAt string   `json:"createdAt"`
	UpdatedAt string   `json:"updatedAt"`
}

// NormalizeThreadGroupName trims raw and rejects empty names or names longer than ThreadGroupMaxNameRunes.
func NormalizeThreadGroupName(raw string) (string, error) {
	name := strings.TrimSpace(raw)
	if name == "" {
		return "", errors.New("name is required")
	}
	if utf8.RuneCountInString(name) > ThreadGroupMaxNameRunes {
		return "", fmt.Errorf("name must be at most %d characters", ThreadGroupMaxNameRunes)
	}
	return name, nil
}
