package agent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// FileReadTracker tracks content hashes of files read or written during a session so `edit`
// detects external modifications (stale reads) before overwriting concurrent user or git changes.
type FileReadTracker struct {
	mu     sync.RWMutex
	hashes map[string][32]byte
}

func NewFileReadTracker() *FileReadTracker {
	return &FileReadTracker{hashes: make(map[string][32]byte)}
}

// Record stores the SHA-256 content hash of absPath as last observed by the agent.
func (t *FileReadTracker) Record(absPath string, data []byte) {
	if t == nil || absPath == "" {
		return
	}
	sum := sha256.Sum256(data)
	t.mu.Lock()
	t.hashes[filepath.Clean(absPath)] = sum
	t.mu.Unlock()
}

// CheckStale returns true if absPath was previously read/written in this session and its current
// content differs from the last observed hash (indicating an external modification).
func (t *FileReadTracker) CheckStale(absPath string, currentData []byte) bool {
	if t == nil || absPath == "" {
		return false
	}
	t.mu.RLock()
	prev, ok := t.hashes[filepath.Clean(absPath)]
	t.mu.RUnlock()
	if !ok {
		return false
	}
	return sha256.Sum256(currentData) != prev
}

// Forget removes absPath from the tracker after deletion or rename so recreating the path later
// does not trigger a false stale-file warning.
func (t *FileReadTracker) Forget(absPath string) {
	if t == nil || absPath == "" {
		return
	}
	t.mu.Lock()
	delete(t.hashes, filepath.Clean(absPath))
	t.mu.Unlock()
}

const (
	defaultReadLineLimit = 300
	maxReadLineLimit     = 2000
	maxReadBytes         = 128 * 1024
	maxImageBytes        = 8 * 1024 * 1024
)

func resolveToolPath(workspace, rawPath string) (string, error) {
	p := strings.TrimSpace(rawPath)
	if p == "" {
		if workspace != "" {
			return filepath.Clean(workspace), nil
		}
		return "", errors.New("path is required")
	}
	if strings.HasPrefix(p, "~/") {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			p = filepath.Join(home, p[2:])
		}
	}
	if !filepath.IsAbs(p) && workspace != "" {
		p = filepath.Join(workspace, p)
	}
	return filepath.Clean(p), nil
}

func displayRelPath(workspace, absPath string) string {
	if workspace != "" {
		if rel, err := filepath.Rel(workspace, absPath); err == nil && !strings.HasPrefix(rel, "..") {
			return rel
		}
	}
	return absPath
}

func imageMimeForPath(path string) string {
	switch strings.ToLower(filepath.Ext(path)) {
	case ".png":
		return "image/png"
	case ".jpg", ".jpeg":
		return "image/jpeg"
	case ".gif":
		return "image/gif"
	case ".webp":
		return "image/webp"
	default:
		return ""
	}
}

func registerFSTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name: "read",
		Description: "Read a file (with line numbers and 4-hex hashline tags 'N:hhhh| text' for precise editing), an image, or list a directory. Use offset and limit for large files.",
		ReadOnly: true,
		Kind:     model.ToolKindRead,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path":   map[string]any{"type": "string", "description": "Path to file or directory (relative to workspace or absolute)."},
				"offset": map[string]any{"type": "integer", "description": "1-based starting line number (default 1)."},
				"limit":  map[string]any{"type": "integer", "description": "Maximum lines to read (default 300, max 2000)."},
			},
			"required": []string{"path"},
		},
	}, execReadTool)

	r.Register(ToolDef{
		Name: "edit",
		Description: "Edit an existing file using either omp-style hashline edits (preferred when you read lines with 'N:hhhh|' tags) OR exact old_text/new_text replacement.",
		Mutating: true,
		Kind:     model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path":        map[string]any{"type": "string", "description": "Path to the file to edit."},
				"old_text":    map[string]any{"type": "string", "description": "Exact existing text to replace (for search-and-replace mode)."},
				"new_text":    map[string]any{"type": "string", "description": "Replacement text (for search-and-replace mode)."},
				"replace_all": map[string]any{"type": "boolean", "description": "Replace every occurrence of old_text (default false)."},
				"edits": map[string]any{
					"type":        "array",
					"description": "Hashline patch operations anchored to 'line:hash' tags from read/grep.",
					"items": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"op":      map[string]any{"type": "string", "enum": []string{"replace", "insert_before", "insert_after", "delete"}},
							"start":   map[string]any{"type": "string", "description": "Start anchor 'line:hash' (e.g. '12:a3f1')."},
							"end":     map[string]any{"type": "string", "description": "Optional inclusive end anchor 'line:hash' for replace/delete."},
							"content": map[string]any{"type": "string", "description": "New text lines for replace/insert_before/insert_after."},
						},
						"required": []string{"op", "start"},
					},
				},
			},
			"required": []string{"path"},
		},
	}, execEditTool)

	r.Register(ToolDef{
		Name:        "write",
		Description: "Create a new file or completely overwrite an existing file. Automatically creates parent directories.",
		Mutating:    true,
		Kind:        model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path":    map[string]any{"type": "string", "description": "Path to the file to write."},
				"content": map[string]any{"type": "string", "description": "Full text content to write."},
			},
			"required": []string{"path", "content"},
		},
	}, execWriteTool)

	r.Register(ToolDef{
		Name:        "delete_file",
		Description: "Delete a single file from the workspace (cannot delete directories).",
		Mutating:    true,
		Kind:        model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path": map[string]any{"type": "string", "description": "Path to the file to delete."},
			},
			"required": []string{"path"},
		},
	}, execDeleteFileTool)

	r.Register(ToolDef{
		Name:        "move_file",
		Description: "Rename or move a file within the workspace, creating destination parent directories if needed.",
		Mutating:    true,
		Kind:        model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"from": map[string]any{"type": "string", "description": "Existing file path."},
				"to":   map[string]any{"type": "string", "description": "Destination file path."},
			},
			"required": []string{"from", "to"},
		},
	}, execMoveFileTool)

	r.Register(ToolDef{
		Name:        "ls",
		Description: "List files and directories at a given path with file sizes.",
		ReadOnly:    true,
		Kind:        model.ToolKindSearch,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path": map[string]any{"type": "string", "description": "Directory path (default workspace root)."},
			},
		},
	}, execLSTool)
}

func execReadTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path   string `json:"path"`
		Offset int    `json:"offset"`
		Limit  int    `json:"limit"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	absPath, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	info, err := os.Stat(absPath)
	if err != nil {
		return toolErr("stat %s: %v", args.Path, err)
	}
	if info.IsDir() {
		return listDirFormatted(absPath)
	}
	if mime := imageMimeForPath(absPath); mime != "" {
		if info.Size() > maxImageBytes {
			return toolErr("image %s is too large (%d bytes, max %d)", args.Path, info.Size(), maxImageBytes)
		}
		data, err := os.ReadFile(absPath)
		if err != nil {
			return toolErr("read image %s: %v", args.Path, err)
		}
		return ToolOutput{
			Blocks: []ContentBlock{
				{Type: BlockText, Text: fmt.Sprintf("Read image %s (%s, %d bytes)", displayRelPath(env.WorkspacePath, absPath), mime, len(data))},
				{Type: BlockImage, MimeType: mime, Data: base64.StdEncoding.EncodeToString(data)},
			},
		}
	}

	raw, err := os.ReadFile(absPath)
	if err != nil {
		return toolErr("read %s: %v", args.Path, err)
	}
	if isBinaryData(raw) {
		return toolErr("%s appears to be a binary file (%d bytes)", args.Path, len(raw))
	}
	env.FileTracker.Record(absPath, raw)

	lines, _ := splitFileLines(string(raw))
	totalLines := len(lines)
	if totalLines == 0 {
		return toolOK(fmt.Sprintf("%s (empty file, 0 lines)", displayRelPath(env.WorkspacePath, absPath)))
	}

	offset := args.Offset
	if offset < 1 {
		offset = 1
	}
	limit := args.Limit
	if limit <= 0 {
		limit = defaultReadLineLimit
	}
	if limit > maxReadLineLimit {
		limit = maxReadLineLimit
	}
	if offset > totalLines {
		return toolOK(fmt.Sprintf("%s has %d lines; offset %d is past EOF.", displayRelPath(env.WorkspacePath, absPath), totalLines, offset))
	}
	end := min(offset-1+limit, totalLines)
	slice := lines[offset-1 : end]

	var b strings.Builder
	fmt.Fprintf(&b, "File: %s (lines %d-%d of %d)\n", displayRelPath(env.WorkspacePath, absPath), offset, end, totalLines)
	for i, line := range slice {
		if b.Len() > maxReadBytes {
			fmt.Fprintf(&b, "... [truncated at %d bytes; use offset=%d to continue]\n", maxReadBytes, offset+i)
			break
		}
		fmt.Fprintf(&b, "%d:%s| %s\n", offset+i, LineHash(line), line)
	}
	if end < totalLines {
		fmt.Fprintf(&b, "... (%d more lines; call read with offset=%d)\n", totalLines-end, end+1)
	}
	return toolOK(b.String())
}

func execEditTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path       string         `json:"path"`
		OldText    string         `json:"old_text"`
		NewText    string         `json:"new_text"`
		ReplaceAll bool           `json:"replace_all"`
		Edits      []HashlineEdit `json:"edits"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	absPath, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	raw, err := os.ReadFile(absPath)
	if err != nil {
		return toolErr("read %s: %v", args.Path, err)
	}
	if env.FileTracker.CheckStale(absPath, raw) {
		return toolErr("file %s was modified externally since you last read it; call 'read' to inspect the latest contents before editing", displayRelPath(env.WorkspacePath, absPath))
	}
	before := string(raw)

	var after string
	if len(args.Edits) > 0 {
		after, err = ApplyHashlineEdits(before, args.Edits)
		if err != nil {
			return toolErr("hashline edit failed on %s: %v", args.Path, err)
		}
	} else if args.OldText != "" {
		after, _, err = ApplySearchReplace(before, args.OldText, args.NewText, args.ReplaceAll)
		if err != nil {
			return toolErr("edit failed on %s: %v", args.Path, err)
		}
	} else {
		return toolErr("edit requires either 'edits' (hashline operations) or 'old_text'+'new_text'")
	}

	if err := atomicWriteFile(absPath, []byte(after)); err != nil {
		return toolErr("write %s: %v", args.Path, err)
	}
	env.FileTracker.Record(absPath, []byte(after))
	rel := displayRelPath(env.WorkspacePath, absPath)
	diff := UnifiedDiffPreview(rel, before, after)
	if diff == "" {
		return toolOK(fmt.Sprintf("No changes made to %s (content identical).", rel))
	}
	return ToolOutput{
		Blocks:      []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("Edited %s:\n%s", rel, diff)}},
		DiffPreview: diff,
	}
}

func execWriteTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path    string `json:"path"`
		Content string `json:"content"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	absPath, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	var before string
	if existing, err := os.ReadFile(absPath); err == nil {
		before = string(existing)
	}
	if err := os.MkdirAll(filepath.Dir(absPath), 0o755); err != nil {
		return toolErr("mkdir %s: %v", filepath.Dir(absPath), err)
	}
	if err := atomicWriteFile(absPath, []byte(args.Content)); err != nil {
		return toolErr("write %s: %v", args.Path, err)
	}
	env.FileTracker.Record(absPath, []byte(args.Content))
	rel := displayRelPath(env.WorkspacePath, absPath)
	diff := UnifiedDiffPreview(rel, before, args.Content)
	lines, _ := splitFileLines(args.Content)
	return ToolOutput{
		Blocks:      []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("Wrote %s (%d lines, %d bytes)", rel, len(lines), len(args.Content))}},
		DiffPreview: diff,
	}
}

func execDeleteFileTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path string `json:"path"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	absPath, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	info, err := os.Stat(absPath)
	if err != nil {
		return toolErr("stat %s: %v", args.Path, err)
	}
	if info.IsDir() {
		return toolErr("%s is a directory; delete_file only removes files", args.Path)
	}
	var before string
	if info.Size() <= maxReadBytes {
		if raw, rErr := os.ReadFile(absPath); rErr == nil && !isBinaryData(raw) {
			before = string(raw)
		}
	}
	if err := os.Remove(absPath); err != nil {
		return toolErr("delete %s: %v", args.Path, err)
	}
	env.FileTracker.Forget(absPath)
	rel := displayRelPath(env.WorkspacePath, absPath)
	diff := UnifiedDiffPreview(rel, before, "")
	return ToolOutput{
		Blocks:      []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("Deleted %s", rel)}},
		DiffPreview: diff,
	}
}

func execMoveFileTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		From string `json:"from"`
		To   string `json:"to"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	absFrom, err := resolveToolPath(env.WorkspacePath, args.From)
	if err != nil {
		return toolErr("from: %v", err)
	}
	absTo, err := resolveToolPath(env.WorkspacePath, args.To)
	if err != nil {
		return toolErr("to: %v", err)
	}
	if err := os.MkdirAll(filepath.Dir(absTo), 0o755); err != nil {
		return toolErr("mkdir %s: %v", filepath.Dir(absTo), err)
	}
	if err := os.Rename(absFrom, absTo); err != nil {
		return toolErr("move %s -> %s: %v", args.From, args.To, err)
	}
	env.FileTracker.Forget(absFrom)
	if movedData, rErr := os.ReadFile(absTo); rErr == nil {
		env.FileTracker.Record(absTo, movedData)
	}
	return toolOK(fmt.Sprintf("Moved %s -> %s", displayRelPath(env.WorkspacePath, absFrom), displayRelPath(env.WorkspacePath, absTo)))
}

func execLSTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path string `json:"path"`
	}
	_ = json.Unmarshal(rawArgs, &args)
	absPath, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	return listDirFormatted(absPath)
}

func listDirFormatted(dir string) ToolOutput {
	entries, err := os.ReadDir(dir)
	if err != nil {
		return toolErr("read dir %s: %v", dir, err)
	}
	sort.Slice(entries, func(i, j int) bool {
		di, dj := entries[i].IsDir(), entries[j].IsDir()
		if di != dj {
			return di
		}
		return entries[i].Name() < entries[j].Name()
	})
	var b strings.Builder
	fmt.Fprintf(&b, "Directory: %s (%d entries)\n", dir, len(entries))
	limit := 200
	for i, e := range entries {
		if i >= limit {
			fmt.Fprintf(&b, "... (%d more entries)\n", len(entries)-limit)
			break
		}
		if e.IsDir() {
			fmt.Fprintf(&b, "  %s/\n", e.Name())
		} else {
			if info, err := e.Info(); err == nil {
				fmt.Fprintf(&b, "  %s (%d B)\n", e.Name(), info.Size())
			} else {
				fmt.Fprintf(&b, "  %s\n", e.Name())
			}
		}
	}
	return toolOK(b.String())
}

func atomicWriteFile(path string, data []byte) error {
	mode := os.FileMode(0o644)
	if info, err := os.Stat(path); err == nil {
		mode = info.Mode().Perm()
	}
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".morph-write-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	_ = os.Chmod(tmpName, mode)
	if err := os.Rename(tmpName, path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

func isBinaryData(data []byte) bool {
	sample := data
	if len(sample) > 8192 {
		sample = sample[:8192]
	}
	if bytes.IndexByte(sample, 0) >= 0 {
		return true
	}
	return !utf8.Valid(sample) && len(sample) > 64
}
