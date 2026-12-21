package agent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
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
// It also tracks nested workspace instructions delivered in the session so each file is injected
// once unless its content changes on disk.
type FileReadTracker struct {
	mu                    sync.RWMutex
	hashes                map[string]trackedFile
	deliveredInstructions map[string][32]byte
	deliveredSums         map[[32]byte]struct{}
}

type trackedFile struct {
	sum   [32]byte
	lines []uint16 // per-line hashes of the last observed content
}

func NewFileReadTracker() *FileReadTracker {
	return &FileReadTracker{
		hashes:                make(map[string]trackedFile),
		deliveredInstructions: make(map[string][32]byte),
		deliveredSums:         make(map[[32]byte]struct{}),
	}
}

// ShouldDeliverInstruction reports whether the instruction file at key with content hash sum
// has not yet been delivered in this session (or changed since last delivery).
func (t *FileReadTracker) ShouldDeliverInstruction(key string, sum [32]byte) bool {
	if t == nil || key == "" {
		return true
	}
	cleanKey := filepath.Clean(key)
	t.mu.RLock()
	prev, hasKey := t.deliveredInstructions[cleanKey]
	_, hasSum := t.deliveredSums[sum]
	t.mu.RUnlock()
	if hasKey {
		return prev != sum
	}
	return !hasSum
}

// MarkInstructionDelivered records that the instruction file at key with hash sum was delivered.
func (t *FileReadTracker) MarkInstructionDelivered(key string, sum [32]byte) {
	if t == nil || key == "" {
		return
	}
	cleanKey := filepath.Clean(key)
	t.mu.Lock()
	if t.deliveredInstructions == nil {
		t.deliveredInstructions = make(map[string][32]byte)
	}
	if t.deliveredSums == nil {
		t.deliveredSums = make(map[[32]byte]struct{})
	}
	if prev, hadPrev := t.deliveredInstructions[cleanKey]; hadPrev && prev != sum {
		stillUsed := false
		for k, v := range t.deliveredInstructions {
			if k != cleanKey && v == prev {
				stillUsed = true
				break
			}
		}
		if !stillUsed {
			delete(t.deliveredSums, prev)
		}
	}
	t.deliveredInstructions[cleanKey] = sum
	t.deliveredSums[sum] = struct{}{}
	t.mu.Unlock()
}

// DeliveredInstructionHashes returns a sorted list of hex-encoded SHA-256 hashes of all nested
// workspace instructions delivered in this session so they can be persisted across reloads.
func (t *FileReadTracker) DeliveredInstructionHashes() []string {
	if t == nil {
		return nil
	}
	t.mu.RLock()
	seen := make(map[[32]byte]struct{}, len(t.deliveredSums)+len(t.deliveredInstructions))
	for sum := range t.deliveredSums {
		seen[sum] = struct{}{}
	}
	for _, sum := range t.deliveredInstructions {
		seen[sum] = struct{}{}
	}
	t.mu.RUnlock()
	if len(seen) == 0 {
		return nil
	}
	out := make([]string, 0, len(seen))
	for sum := range seen {
		out = append(out, hex.EncodeToString(sum[:]))
	}
	sort.Strings(out)
	return out
}

// RestoreDeliveredInstructionHashes seeds the tracker with previously persisted SHA-256 hex hashes
// so already-delivered nested instructions are not re-injected after a session reload.
func (t *FileReadTracker) RestoreDeliveredInstructionHashes(hashes []string) {
	if t == nil || len(hashes) == 0 {
		return
	}
	t.mu.Lock()
	if t.deliveredSums == nil {
		t.deliveredSums = make(map[[32]byte]struct{}, len(hashes))
	}
	for _, raw := range hashes {
		b, err := hex.DecodeString(strings.TrimSpace(raw))
		if err != nil || len(b) != 32 {
			continue
		}
		var sum [32]byte
		copy(sum[:], b)
		t.deliveredSums[sum] = struct{}{}
	}
	t.mu.Unlock()
}

// Record stores the SHA-256 content hash and per-line hashes of absPath as last observed by the agent.
func (t *FileReadTracker) Record(absPath string, data []byte) {
	if t == nil || absPath == "" {
		return
	}
	lines, _ := splitFileLines(string(data))
	lh := make([]uint16, len(lines))
	for i, l := range lines {
		lh[i] = lineHash16(l)
	}
	entry := trackedFile{sum: sha256.Sum256(data), lines: lh}
	t.mu.Lock()
	t.hashes[filepath.Clean(absPath)] = entry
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
	return sha256.Sum256(currentData) != prev.sum
}

// seen reports whether absPath was read or written through the file tools in this session.
func (t *FileReadTracker) seen(absPath string) bool {
	if t == nil || absPath == "" {
		return false
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	_, ok := t.hashes[filepath.Clean(absPath)]
	return ok
}

// lineHashes returns the per-line hashes of the last observed content of absPath, or nil.
func (t *FileReadTracker) lineHashes(absPath string) []uint16 {
	if t == nil || absPath == "" {
		return nil
	}
	t.mu.RLock()
	defer t.mu.RUnlock()
	return t.hashes[filepath.Clean(absPath)].lines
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
	maxReadBytes         = 48 * 1024
	maxImageBytes        = 8 * 1024 * 1024
	maxENOENTHintEntries = 15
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
		Name:        "read",
		Description: "Read a file (with line numbers and 4-hex hashline tags 'N:hhhh| text' for precise editing), an image, or list a directory. Use offset and limit for large files.",
		ReadOnly:    true,
		Kind:        model.ToolKindRead,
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
		Name:        "edit",
		Description: "Edit an existing file using either omp-style hashline edits (preferred when you read lines with 'N:hhhh|' tags) OR exact old_text/new_text replacement.",
		Mutating:    true,
		Kind:        model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path":        map[string]any{"type": "string", "description": "Path to the file to edit."},
				"old_text":    map[string]any{"type": "string", "description": "Exact existing text to replace (for search-and-replace mode)."},
				"new_text":    map[string]any{"type": "string", "description": "Replacement text (for search-and-replace mode)."},
				"replace_all": map[string]any{"type": "boolean", "description": "Replace every occurrence of old_text (default false)."},
				"edits": map[string]any{
					"type":        "array",
					"description": "Batch edit operations: either hashline patches ('op'+'start', optionally 'end'/'content') OR exact text replacements ('old_text'+'new_text', optionally 'replace_all').",
					"items": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"op":          map[string]any{"type": "string", "enum": []string{"replace", "insert_before", "insert_after", "delete"}},
							"start":       map[string]any{"type": "string", "description": "Start anchor 'line:hash' (e.g. '12:a3f1')."},
							"end":         map[string]any{"type": "string", "description": "Optional inclusive end anchor 'line:hash' for replace/delete."},
							"content":     map[string]any{"type": "string", "description": "New text lines for replace/insert_before/insert_after."},
							"old_text":    map[string]any{"type": "string", "description": "Exact existing text to replace (alternative to hashline op/start)."},
							"new_text":    map[string]any{"type": "string", "description": "Replacement text for old_text."},
							"replace_all": map[string]any{"type": "boolean", "description": "Replace every occurrence of old_text (default false)."},
						},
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
		if os.IsNotExist(err) || errors.Is(err, os.ErrNotExist) {
			return toolErr("stat %s: %v%s", args.Path, err, parentDirEntriesHint(env.WorkspacePath, absPath))
		}
		return toolErr("stat %s: %v", args.Path, err)
	}
	if info.IsDir() {
		out := listDirFormatted(env.WorkspacePath, absPath)
		if nested := collectNestedInstructionsForPath(env.WorkspacePath, absPath, env.FileTracker); nested != "" && len(out.Blocks) > 0 {
			out.Blocks[0].Text += nested
		}
		return out
	}
	if mime := imageMimeForPath(absPath); mime != "" {
		if info.Size() > maxImageBytes {
			return toolErr("image %s is too large (%d bytes, max %d)", args.Path, info.Size(), maxImageBytes)
		}
		data, err := os.ReadFile(absPath)
		if err != nil {
			return toolErr("read image %s: %v", args.Path, err)
		}
		caption := fmt.Sprintf("Read image %s (%s, %d bytes)", displayRelPath(env.WorkspacePath, absPath), mime, len(data))
		caption += collectNestedInstructionsForPath(env.WorkspacePath, absPath, env.FileTracker)
		return ToolOutput{
			Blocks: []ContentBlock{
				{Type: BlockText, Text: caption},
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
	nested := collectNestedInstructionsForPath(env.WorkspacePath, absPath, env.FileTracker)

	lines, _ := splitFileLines(string(raw))
	totalLines := len(lines)
	if totalLines == 0 {
		return toolOK(fmt.Sprintf("%s (empty file, 0 lines)", displayRelPath(env.WorkspacePath, absPath)) + nested)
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
		return toolOK(fmt.Sprintf("%s has %d lines; offset %d is past EOF.", displayRelPath(env.WorkspacePath, absPath), totalLines, offset) + nested)
	}
	end := min(offset-1+limit, totalLines)
	slice := lines[offset-1 : end]

	var b strings.Builder
	fmt.Fprintf(&b, "File: %s (lines %d-%d of %d)\n", displayRelPath(env.WorkspacePath, absPath), offset, end, totalLines)
	truncatedByBytes := false
	for i, line := range slice {
		if b.Len() >= maxReadBytes || (i > 0 && b.Len()+len(line)+16 > maxReadBytes) {
			fmt.Fprintf(&b, "... [truncated at %d bytes; use offset=%d to continue]\n", maxReadBytes, offset+i)
			truncatedByBytes = true
			break
		}
		fmt.Fprintf(&b, "%d:%s| %s\n", offset+i, LineHash(line), line)
	}
	if !truncatedByBytes && end < totalLines {
		fmt.Fprintf(&b, "... (%d more lines; call read with offset=%d)\n", totalLines-end, end+1)
	}
	if nested != "" {
		b.WriteString(nested)
	}
	return toolOK(b.String())
}

type editBatchItem struct {
	Op         string `json:"op"`
	Start      string `json:"start"`
	End        string `json:"end,omitempty"`
	Content    string `json:"content,omitempty"`
	OldText    string `json:"old_text,omitempty"`
	NewText    string `json:"new_text,omitempty"`
	ReplaceAll *bool  `json:"replace_all,omitempty"`
}

func execEditTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Path       string          `json:"path"`
		OldText    string          `json:"old_text"`
		NewText    string          `json:"new_text"`
		ReplaceAll bool            `json:"replace_all"`
		Edits      []editBatchItem `json:"edits"`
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
	stale := env.FileTracker.CheckStale(absPath, raw)
	rel := displayRelPath(env.WorkspacePath, absPath)
	before := string(raw)

	var after string
	var notes []string
	if len(args.Edits) > 0 {
		cur := before
		for idx := 0; idx < len(args.Edits); {
			item := args.Edits[idx]
			if item.OldText != "" {
				if strings.TrimSpace(item.Start) != "" || strings.TrimSpace(item.End) != "" {
					return toolErr("edit[%d] failed on %s: cannot mix hashline anchors ('start'/'end') with 'old_text'", idx, args.Path)
				}
				replaceAll := args.ReplaceAll
				if item.ReplaceAll != nil {
					replaceAll = *item.ReplaceAll
				}
				next, _, err := ApplySearchReplace(cur, item.OldText, item.NewText, replaceAll)
				if err != nil {
					return toolErr("edit[%d] failed on %s: %v%s", idx, args.Path, err, staleEditHint(stale, rel))
				}
				cur = next
				idx++
				continue
			}
			if strings.TrimSpace(item.Start) == "" && strings.TrimSpace(item.Op) == "" {
				return toolErr("edit[%d] failed on %s: requires either hashline ('op'+'start') or 'old_text'+'new_text'", idx, args.Path)
			}
			runStart := idx
			var hlRun []HashlineEdit
			for idx < len(args.Edits) && args.Edits[idx].OldText == "" {
				it := args.Edits[idx]
				if strings.TrimSpace(it.Start) == "" && strings.TrimSpace(it.Op) == "" {
					return toolErr("edit[%d] failed on %s: requires either hashline ('op'+'start') or 'old_text'+'new_text'", idx, args.Path)
				}
				hlRun = append(hlRun, HashlineEdit{
					Op:      it.Op,
					Start:   it.Start,
					End:     it.End,
					Content: it.Content,
				})
				idx++
			}
			res, err := applyHashlineEditsDetailed(cur, hlRun)
			if err != nil {
				hint := staleEditHint(stale, rel)
				if env.FileTracker != nil && !env.FileTracker.seen(absPath) {
					hint = fmt.Sprintf("\n(%s has not been read with 'read' in this session; hashline anchors come from 'read' or 'grep' output, not from cat or sed.)", rel)
				}
				if runStart > 0 {
					return toolErr("hashline edit failed on %s (edits[%d..%d]): %v%s", args.Path, runStart, idx-1, err, hint)
				}
				return toolErr("hashline edit failed on %s: %v%s", args.Path, err, hint)
			}
			if stale {
				if err := checkStaleHashlineEdits(env.FileTracker.lineHashes(absPath), cur, res.Edits); err != nil {
					return toolErr("file %s was modified externally since you last read it, and %v; call 'read' to inspect the latest contents before editing", rel, err)
				}
			}
			cur = res.Content
			notes = append(notes, res.Notes...)
		}
		after = cur
	} else if args.OldText != "" {
		after, _, err = ApplySearchReplace(before, args.OldText, args.NewText, args.ReplaceAll)
		if err != nil {
			return toolErr("edit failed on %s: %v%s", args.Path, err, staleEditHint(stale, rel))
		}
	} else {
		return toolErr("edit requires either 'edits' (hashline or old_text/new_text operations) or 'old_text'+'new_text'")
	}
	if stale {
		notes = append(notes, fmt.Sprintf("%s changed on disk since your last read or edit (for example by a formatter, a script, or the user). The edit target still matched the current content, so it was applied to the current version; other changes in the file were kept.", rel))
	}

	if err := atomicWriteFile(absPath, []byte(after)); err != nil {
		return toolErr("write %s: %v", args.Path, err)
	}
	env.FileTracker.Record(absPath, []byte(after))
	nested := collectNestedInstructionsForPath(env.WorkspacePath, absPath, env.FileTracker)
	diff := UnifiedDiffPreview(rel, before, after)
	if diff == "" {
		return toolOK(fmt.Sprintf("No changes made to %s (content identical).", rel) + nested)
	}
	text := formatCompactEditSummary(rel, before, after)
	if len(notes) > 0 {
		text += "\nNotes:\n- " + strings.Join(notes, "\n- ")
	}
	text += nested
	return ToolOutput{
		Blocks:      []ContentBlock{{Type: BlockText, Text: text}},
		DiffPreview: diff,
	}
}

func staleEditHint(stale bool, rel string) string {
	if !stale {
		return ""
	}
	return fmt.Sprintf("\n(%s was modified externally since you last read it; call 'read' to get the current content and fresh anchors.)", rel)
}

// checkStaleHashlineEdits allows hashline edits on a file that changed since the agent last saw it
// only when every anchor carried a matching hash and every replaced or deleted range is unchanged
// from the last observed content, so the edit cannot overwrite lines the agent never saw.
func checkStaleHashlineEdits(snapshot []uint16, current string, edits []resolvedHashlineEdit) error {
	lines, _ := splitFileLines(current)
	for i, ed := range edits {
		if !ed.verified {
			return fmt.Errorf("edit[%d] uses line-number-only anchors that cannot be verified against the new content", i)
		}
		if (ed.op != "replace" && ed.op != "delete") || ed.endIdx <= ed.startIdx {
			continue
		}
		want := make([]uint16, 0, ed.endIdx-ed.startIdx+1)
		for _, l := range lines[ed.startIdx : ed.endIdx+1] {
			want = append(want, lineHash16(l))
		}
		if !containsRun(snapshot, want) {
			return fmt.Errorf("lines %d-%d targeted by edit[%d] changed since you last read them", ed.startIdx+1, ed.endIdx+1, i)
		}
	}
	return nil
}

func containsRun(haystack, needle []uint16) bool {
	if len(needle) == 0 {
		return true
	}
outer:
	for i := 0; i+len(needle) <= len(haystack); i++ {
		for j, v := range needle {
			if haystack[i+j] != v {
				continue outer
			}
		}
		return true
	}
	return false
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
	nested := collectNestedInstructionsForPath(env.WorkspacePath, absPath, env.FileTracker)
	rel := displayRelPath(env.WorkspacePath, absPath)
	diff := UnifiedDiffPreview(rel, before, args.Content)
	lines, _ := splitFileLines(args.Content)
	return ToolOutput{
		Blocks:      []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("Wrote %s (%d lines, %d bytes)", rel, len(lines), len(args.Content)) + nested}},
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
	return listDirFormatted(env.WorkspacePath, absPath)
}

func listDirFormatted(workspace, dir string) ToolOutput {
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) || errors.Is(err, os.ErrNotExist) {
			return toolErr("read dir %s: %v%s", dir, err, parentDirEntriesHint(workspace, dir))
		}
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

// parentDirEntriesHint inspects the parent directory (or nearest existing ancestor up to 4 levels)
// of a missing path and formats up to maxENOENTHintEntries sibling names so the model can fix path
// typos immediately without an extra `ls` turn.
func parentDirEntriesHint(workspace, absPath string) string {
	parent := filepath.Dir(absPath)
	if parent == "" || parent == absPath {
		return ""
	}
	targetBase := filepath.Base(absPath)
	wantHidden := strings.HasPrefix(targetBase, ".")

	dir := parent
	var entries []os.DirEntry
	var err error
	walkedUp := false
	for depth := 0; depth < 4; depth++ {
		entries, err = os.ReadDir(dir)
		if err == nil {
			break
		}
		if !os.IsNotExist(err) && !errors.Is(err, os.ErrNotExist) {
			return ""
		}
		next := filepath.Dir(dir)
		if next == "" || next == dir {
			return ""
		}
		if workspace != "" && filepath.Clean(dir) == filepath.Clean(workspace) {
			return ""
		}
		dir = next
		walkedUp = true
	}
	if err != nil {
		return ""
	}

	dirLabel := displayRelPath(workspace, dir)
	if len(entries) == 0 {
		if walkedUp {
			return fmt.Sprintf("\nParent %s does not exist; %s is empty.", displayRelPath(workspace, parent), dirLabel)
		}
		return fmt.Sprintf("\nDirectory %s exists but is empty.", dirLabel)
	}

	sort.Slice(entries, func(i, j int) bool {
		ni, nj := entries[i].Name(), entries[j].Name()
		if !wantHidden {
			hi, hj := strings.HasPrefix(ni, "."), strings.HasPrefix(nj, ".")
			if hi != hj {
				return !hi
			}
		}
		di, dj := entries[i].IsDir(), entries[j].IsDir()
		if di != dj {
			return di
		}
		return ni < nj
	})

	shown := min(len(entries), maxENOENTHintEntries)
	names := make([]string, 0, shown)
	for i := 0; i < shown; i++ {
		name := entries[i].Name()
		if entries[i].IsDir() {
			name += "/"
		}
		names = append(names, name)
	}
	suffix := ""
	if len(entries) > shown {
		suffix = fmt.Sprintf(" (+%d more)", len(entries)-shown)
	}
	if walkedUp {
		return fmt.Sprintf("\nParent %s does not exist; entries in %s: %s%s", displayRelPath(workspace, parent), dirLabel, strings.Join(names, ", "), suffix)
	}
	return fmt.Sprintf("\nEntries in %s: %s%s", dirLabel, strings.Join(names, ", "), suffix)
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

const binaryProbeBytes = 8192

func isBinaryData(data []byte) bool {
	sample := data
	truncated := len(sample) > binaryProbeBytes
	if truncated {
		sample = sample[:binaryProbeBytes]
	}
	return isBinaryPrefix(sample, truncated)
}

// isBinaryPrefix reports whether sample appears to be binary data. When truncated is true,
// sample is a fixed-size prefix sliced from a larger file, so a single incomplete UTF-8
// rune split across the truncation boundary is trimmed before UTF-8 validation.
func isBinaryPrefix(sample []byte, truncated bool) bool {
	if bytes.IndexByte(sample, 0) >= 0 {
		return true
	}
	origLen := len(sample)
	if truncated {
		sample = trimIncompleteTrailingUTF8(sample)
	}
	return !utf8.Valid(sample) && origLen > 64
}

// trimIncompleteTrailingUTF8 trims a single incomplete UTF-8 sequence (1-3 bytes) at the
// very end of a truncated prefix. Complete runes and genuinely invalid bytes are preserved
// so corrupt or binary buffers still fail UTF-8 validation.
func trimIncompleteTrailingUTF8(sample []byte) []byte {
	n := len(sample)
	if n == 0 {
		return sample
	}
	// An incomplete UTF-8 sequence has a leading byte followed by 0-2 continuation bytes (0x80..0xBF).
	i := n - 1
	for cont := 0; i >= 0 && cont < utf8.UTFMax-2 && !utf8.RuneStart(sample[i]); cont++ {
		i--
	}
	if i < 0 || !utf8.RuneStart(sample[i]) {
		return sample
	}
	if !utf8.FullRune(sample[i:]) {
		return sample[:i]
	}
	return sample
}
