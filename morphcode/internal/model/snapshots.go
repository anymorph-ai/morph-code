package model

import (
	"errors"
	"strings"
	"unicode/utf8"
)

const (
	// MaxSnapshotTitleRunes caps a named workspace snapshot's title.
	MaxSnapshotTitleRunes = 120
	// MaxSnapshotNoteRunes caps a named workspace snapshot's note.
	MaxSnapshotNoteRunes = 1000
	// MaxSnapshotPatchBytes caps the unified patch returned when comparing a snapshot with the live workspace.
	MaxSnapshotPatchBytes = 256 * 1024
)

var (
	ErrSnapshotTitleRequired = errors.New("snapshot_title_required")
	ErrSnapshotTitleTooLong  = errors.New("snapshot_title_too_long")
	ErrSnapshotNoteTooLong   = errors.New("snapshot_note_too_long")
)

// WorkspaceSnapshot is a named point-in-time copy of a thread's working folder, stored as checkpoint trees.
// It never carries the daemon's private object-store paths.
type WorkspaceSnapshot struct {
	ID                string   `json:"id"`
	ProjectID         string   `json:"projectId"`
	ThreadID          string   `json:"threadId"`
	MemberID          string   `json:"memberId,omitempty"`
	Title             string   `json:"title"`
	Note              string   `json:"note,omitempty"`
	Branch            string   `json:"branch,omitempty"`
	HeadSHA           string   `json:"headSha,omitempty"`
	TreeSHA           string   `json:"treeSha,omitempty"`
	FileCount         int      `json:"fileCount"`
	Insertions        int      `json:"insertions"`
	Deletions         int      `json:"deletions"`
	AutoBeforeRestore bool     `json:"autoBeforeRestore"`
	Skipped           []string `json:"skipped,omitempty"`
	CreatedAt         string   `json:"createdAt"`
}

// WorkspaceSnapshotDiff compares a snapshot (old side) with the live workspace (new side).
type WorkspaceSnapshotDiff struct {
	SnapshotID string          `json:"snapshotId"`
	Files      []GitFileChange `json:"files"`
	Patch      string          `json:"patch"`
	Truncated  bool            `json:"truncated"`
	Insertions int             `json:"insertions"`
	Deletions  int             `json:"deletions"`
}

// WorkspaceSnapshotRestoreResult reports a restore of the live workspace to a snapshot.
type WorkspaceSnapshotRestoreResult struct {
	Snapshot       WorkspaceSnapshot  `json:"snapshot"`
	BackupSnapshot *WorkspaceSnapshot `json:"backupSnapshot,omitempty"`
	Restored       []string           `json:"restored"`
	Conflicts      []string           `json:"conflicts,omitempty"`
	Skipped        []string           `json:"skipped,omitempty"`
	Unchanged      bool               `json:"unchanged"`
}

// NormalizeSnapshotInput trims a snapshot's title and note and enforces their limits.
func NormalizeSnapshotInput(title, note string) (string, string, error) {
	title = strings.TrimSpace(title)
	note = strings.TrimSpace(note)
	if title == "" {
		return "", "", ErrSnapshotTitleRequired
	}
	if utf8.RuneCountInString(title) > MaxSnapshotTitleRunes {
		return "", "", ErrSnapshotTitleTooLong
	}
	if utf8.RuneCountInString(note) > MaxSnapshotNoteRunes {
		return "", "", ErrSnapshotNoteTooLong
	}
	return title, note, nil
}

// TruncateSnapshotTitle cuts s to at most MaxSnapshotTitleRunes runes.
func TruncateSnapshotTitle(s string) string {
	if utf8.RuneCountInString(s) <= MaxSnapshotTitleRunes {
		return s
	}
	r := []rune(s)
	return string(r[:MaxSnapshotTitleRunes-1]) + "…"
}
