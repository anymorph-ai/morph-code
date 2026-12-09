package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	deepSeekMaxToolOutputBytes = 32 * 1024
	deepSeekMaxGlobMatches     = 200
	deepSeekMaxGrepMatches     = 100
	deepSeekDefaultReadLines   = 250
	deepSeekDefaultBashTimeout = 60 * time.Second
	deepSeekMaxBashTimeout     = 180 * time.Second
)

type deepSeekToolDef struct {
	Type     string               `json:"type"`
	Function deepSeekToolFunction `json:"function"`
}

type deepSeekToolFunction struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	Parameters  map[string]any `json:"parameters"`
}

func deepSeekToolsForMode(mode model.AccessMode) []deepSeekToolDef {
	tools := []deepSeekToolDef{
		{
			Type: "function",
			Function: deepSeekToolFunction{
				Name:        "Read",
				Description: "Read a file from the workspace with line numbers.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"file_path": map[string]any{"type": "string", "description": "Relative or absolute path to the file."},
						"offset":    map[string]any{"type": "integer", "description": "1-based starting line number (optional)."},
						"limit":     map[string]any{"type": "integer", "description": "Maximum number of lines to return (optional)."},
					},
					"required": []string{"file_path"},
				},
			},
		},
		{
			Type: "function",
			Function: deepSeekToolFunction{
				Name:        "ListDir",
				Description: "List files and subdirectories in a directory.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"path": map[string]any{"type": "string", "description": "Directory path (defaults to workspace root)."},
					},
				},
			},
		},
		{
			Type: "function",
			Function: deepSeekToolFunction{
				Name:        "Glob",
				Description: "Find files in the workspace matching a glob pattern (e.g. '*.go', 'src/**/*.ts').",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"pattern": map[string]any{"type": "string", "description": "Glob pattern to match file paths or names."},
						"path":    map[string]any{"type": "string", "description": "Optional subdirectory to search inside."},
					},
					"required": []string{"pattern"},
				},
			},
		},
		{
			Type: "function",
			Function: deepSeekToolFunction{
				Name:        "Grep",
				Description: "Search file contents in the workspace using a regular expression.",
				Parameters: map[string]any{
					"type": "object",
					"properties": map[string]any{
						"pattern": map[string]any{"type": "string", "description": "Regular expression pattern to search for."},
						"path":    map[string]any{"type": "string", "description": "Optional file or subdirectory to search."},
						"glob":    map[string]any{"type": "string", "description": "Optional filename glob filter (e.g. '*.go')."},
					},
					"required": []string{"pattern"},
				},
			},
		},
	}

	if mode != model.AccessPlan {
		tools = append(tools,
			deepSeekToolDef{
				Type: "function",
				Function: deepSeekToolFunction{
					Name:        "Edit",
					Description: "Replace an exact string in a file. Fails if old_string is not found or matches multiple times unless replace_all is true.",
					Parameters: map[string]any{
						"type": "object",
						"properties": map[string]any{
							"file_path":   map[string]any{"type": "string", "description": "Relative or absolute path to the file to edit."},
							"old_string":  map[string]any{"type": "string", "description": "Exact text to replace."},
							"new_string":  map[string]any{"type": "string", "description": "Replacement text."},
							"replace_all": map[string]any{"type": "boolean", "description": "Replace every occurrence of old_string when true."},
						},
						"required": []string{"file_path", "old_string", "new_string"},
					},
				},
			},
			deepSeekToolDef{
				Type: "function",
				Function: deepSeekToolFunction{
					Name:        "Write",
					Description: "Create or overwrite a file with the given content.",
					Parameters: map[string]any{
						"type": "object",
						"properties": map[string]any{
							"file_path": map[string]any{"type": "string", "description": "Relative or absolute path to the file."},
							"content":   map[string]any{"type": "string", "description": "Full file contents to write."},
						},
						"required": []string{"file_path", "content"},
					},
				},
			},
			deepSeekToolDef{
				Type: "function",
				Function: deepSeekToolFunction{
					Name:        "Bash",
					Description: "Run a shell command in the workspace directory.",
					Parameters: map[string]any{
						"type": "object",
						"properties": map[string]any{
							"command":    map[string]any{"type": "string", "description": "Shell command to execute."},
							"timeout_ms": map[string]any{"type": "integer", "description": "Optional timeout in milliseconds (default 60000, max 180000)."},
						},
						"required": []string{"command"},
					},
				},
			},
		)
	}
	return tools
}

func deepSeekSystemPrompt(req TurnRequest) string {
	ws := strings.TrimSpace(req.WorkspacePath)
	if ws == "" {
		if req.AccessMode == model.AccessPlan {
			return "Plan mode is active. Provide concise, actionable read-only analysis and a concrete step-by-step plan."
		}
		return ""
	}
	var b strings.Builder
	b.WriteString("You are a coding agent working inside Morph Code.\n")
	b.WriteString("Workspace directory: ")
	b.WriteString(ws)
	b.WriteString("\n")
	switch req.AccessMode {
	case model.AccessPlan:
		b.WriteString("Access mode: plan (read-only). Inspect files with Read, ListDir, Glob, and Grep, then produce a concise, actionable step-by-step plan without modifying files.\n")
	case model.AccessFullAccess:
		b.WriteString("Access mode: full_access. You can inspect, edit, and create files and run shell commands with the provided tools.\n")
	default:
		b.WriteString("Access mode: default_permissions. Prefer Read, Glob, Grep, Edit, and Write for file work, and use Bash for tests, builds, or git commands.\n")
	}
	b.WriteString("Verify your edits before giving your final answer, and keep responses concise.")
	return b.String()
}

type deepSeekToolResult struct {
	Output   string
	Diff     string
	Command  string
	Stdout   string
	Stderr   string
	ExitCode *int
	IsError  bool
}

func executeDeepSeekTool(ctx context.Context, req TurnRequest, tc deepSeekToolCall, emit EmitFunc) deepSeekToolResult {
	name := strings.TrimSpace(tc.Function.Name)
	callID := strings.TrimSpace(tc.ID)
	if callID == "" {
		callID = fmt.Sprintf("ds-tool-%d", time.Now().UnixNano())
	}
	blockID := "blk-ds-" + callID

	toolKind, title, commandPreview := describeDeepSeekToolCall(ctx, req.WorkspacePath, name, tc.Function.Arguments)
	emitBlock := func(status string, res *deepSeekToolResult) {
		if emit == nil {
			return
		}
		blk := model.TurnBlock{
			ID:         blockID,
			Kind:       model.BlockToolCall,
			Title:      title,
			Status:     status,
			ToolName:   name,
			ToolCallID: callID,
			ToolKind:   toolKind,
			Command:    commandPreview,
		}
		if res != nil {
			blk.Content = deepSeekTruncateTail(res.Output, storedOutputTailChars)
			if res.Command != "" {
				blk.Command = res.Command
			}
			if res.Diff != "" {
				blk.Diff = res.Diff
			}
			if res.Stdout != "" {
				blk.Stdout = deepSeekTruncateTail(res.Stdout, storedOutputTailChars)
			}
			if res.Stderr != "" {
				blk.Stderr = deepSeekTruncateTail(res.Stderr, storedOutputTailChars)
			}
			blk.ExitCode = res.ExitCode
		}
		emit(model.StreamEvent{
			Type:      "tool_call",
			ThreadID:  req.ThreadID,
			Block:     &blk,
			Timestamp: time.Now().UTC().Format(time.RFC3339),
		})
	}

	emitBlock("running", nil)

	var res deepSeekToolResult
	switch name {
	case "Read":
		res = runDeepSeekRead(req.WorkspacePath, tc.Function.Arguments)
	case "ListDir":
		res = runDeepSeekListDir(req.WorkspacePath, tc.Function.Arguments)
	case "Glob":
		res = runDeepSeekGlob(req.WorkspacePath, tc.Function.Arguments)
	case "Grep":
		res = runDeepSeekGrep(req.WorkspacePath, tc.Function.Arguments)
	case "Edit":
		if req.AccessMode == model.AccessPlan {
			res = deepSeekToolResult{Output: "Plan mode is read-only; Edit is disabled.", IsError: true}
		} else {
			res = runDeepSeekEdit(ctx, req, tc.Function.Arguments)
		}
	case "Write":
		if req.AccessMode == model.AccessPlan {
			res = deepSeekToolResult{Output: "Plan mode is read-only; Write is disabled.", IsError: true}
		} else {
			res = runDeepSeekWrite(ctx, req, tc.Function.Arguments)
		}
	case "Bash":
		if req.AccessMode == model.AccessPlan {
			res = deepSeekToolResult{Output: "Plan mode is read-only; Bash is disabled.", IsError: true}
		} else {
			res = runDeepSeekBash(ctx, req, tc.Function.Arguments)
		}
	default:
		res = deepSeekToolResult{Output: fmt.Sprintf("Unknown tool: %s", name), IsError: true}
	}

	status := "ok"
	if res.IsError {
		status = "error"
	}
	emitBlock(status, &res)
	return res
}

func describeDeepSeekToolCall(ctx context.Context, workspace, name, rawArgs string) (toolKind, title, cmdPreview string) {
	var args map[string]any
	_ = json.Unmarshal([]byte(rawArgs), &args)
	strArg := func(k string) string {
		if v, ok := args[k].(string); ok {
			return strings.TrimSpace(v)
		}
		return ""
	}
	shortPath := func(p string) string {
		if p == "" {
			return "."
		}
		if workspace != "" {
			if rel, err := filepath.Rel(workspace, p); err == nil && !strings.HasPrefix(rel, "..") {
				return rel
			}
		}
		return p
	}
	switch name {
	case "Read":
		return model.ToolKindRead, i18n.T(ctx, "확인 ", "Read ") + shortPath(strArg("file_path")), ""
	case "ListDir":
		return model.ToolKindRead, i18n.T(ctx, "목록 ", "List ") + shortPath(strArg("path")), ""
	case "Glob":
		return model.ToolKindSearch, i18n.T(ctx, "탐색 ", "Find ") + strArg("pattern"), ""
	case "Grep":
		return model.ToolKindSearch, i18n.T(ctx, "검색 ", "Search ") + strArg("pattern"), ""
	case "Edit":
		return model.ToolKindEdit, i18n.T(ctx, "수정 ", "Edit ") + shortPath(strArg("file_path")), ""
	case "Write":
		return model.ToolKindEdit, i18n.T(ctx, "작성 ", "Write ") + shortPath(strArg("file_path")), ""
	case "Bash":
		cmd := NormalizeCommandPreview(strArg("command"))
		if cmd == "" {
			cmd = "bash"
		}
		return model.ToolKindExecute, i18n.T(ctx, "실행 ", "Run ") + cmd, cmd
	default:
		return model.ToolKindOther, name, ""
	}
}

func resolveToolPath(workspace, rawPath string) (absPath string, insideWorkspace bool, err error) {
	p := strings.TrimSpace(rawPath)
	if p == "" {
		if workspace == "" {
			return "", false, errors.New("path is required")
		}
		p = workspace
	} else if !filepath.IsAbs(p) {
		if workspace == "" {
			return "", false, errors.New("relative path requires workspace")
		}
		p = filepath.Join(workspace, p)
	}
	clean := filepath.Clean(p)
	if workspace == "" {
		return clean, false, nil
	}
	wsClean := filepath.Clean(workspace)
	rel, relErr := filepath.Rel(wsClean, clean)
	inside := relErr == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
	return clean, inside, nil
}

func runDeepSeekRead(workspace, rawArgs string) deepSeekToolResult {
	var args struct {
		FilePath string `json:"file_path"`
		Offset   int    `json:"offset"`
		Limit    int    `json:"limit"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Read arguments: " + err.Error(), IsError: true}
	}
	if strings.TrimSpace(args.FilePath) == "" {
		return deepSeekToolResult{Output: "file_path is required", IsError: true}
	}
	absPath, _, err := resolveToolPath(workspace, args.FilePath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	if !utf8.Valid(data) && bytes.IndexByte(data, 0) >= 0 {
		return deepSeekToolResult{Output: fmt.Sprintf("binary file (%d bytes)", len(data)), IsError: true}
	}
	lines := strings.Split(string(data), "\n")
	start := 0
	if args.Offset > 1 {
		start = args.Offset - 1
	}
	if start >= len(lines) {
		return deepSeekToolResult{Output: fmt.Sprintf("file has %d lines; offset %d is out of range", len(lines), args.Offset)}
	}
	limit := args.Limit
	if limit <= 0 {
		limit = deepSeekDefaultReadLines
	}
	end := min(start+limit, len(lines))
	var b strings.Builder
	for i := start; i < end; i++ {
		line := fmt.Sprintf("%d: %s\n", i+1, lines[i])
		if b.Len()+len(line) > deepSeekMaxToolOutputBytes {
			b.WriteString("...(truncated)\n")
			break
		}
		b.WriteString(line)
	}
	if end < len(lines) {
		fmt.Fprintf(&b, "...(%d more lines; pass offset=%d to continue)", len(lines)-end, end+1)
	}
	return deepSeekToolResult{Output: b.String()}
}

func runDeepSeekListDir(workspace, rawArgs string) deepSeekToolResult {
	var args struct {
		Path string `json:"path"`
	}
	_ = json.Unmarshal([]byte(rawArgs), &args)
	absPath, _, err := resolveToolPath(workspace, args.Path)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	entries, err := os.ReadDir(absPath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	var b strings.Builder
	for i, e := range entries {
		if i >= deepSeekMaxGlobMatches {
			fmt.Fprintf(&b, "...(%d more entries)\n", len(entries)-i)
			break
		}
		if e.IsDir() {
			fmt.Fprintf(&b, "%s/\n", e.Name())
		} else if info, err := e.Info(); err == nil {
			fmt.Fprintf(&b, "%s (%d B)\n", e.Name(), info.Size())
		} else {
			fmt.Fprintf(&b, "%s\n", e.Name())
		}
	}
	if b.Len() == 0 {
		return deepSeekToolResult{Output: "(empty directory)"}
	}
	return deepSeekToolResult{Output: b.String()}
}

func shouldSkipWalkDir(name string) bool {
	switch name {
	case ".git", "node_modules", ".build", ".worktrees", ".derived-mac-release":
		return true
	}
	return strings.HasPrefix(name, ".derived-")
}

func matchGlobPattern(pattern, relPath string) bool {
	pattern = filepath.ToSlash(strings.TrimSpace(pattern))
	rel := filepath.ToSlash(relPath)
	if pattern == "" || pattern == "*" || pattern == "**" || pattern == "**/*" {
		return true
	}
	if strings.Contains(pattern, "**") {
		// Support simple "**/" and "/**" patterns by converting to regex.
		var re strings.Builder
		re.WriteString("^")
		for i := 0; i < len(pattern); i++ {
			if i+1 < len(pattern) && pattern[i] == '*' && pattern[i+1] == '*' {
				if i+2 < len(pattern) && pattern[i+2] == '/' {
					re.WriteString("(?:.*/)?")
					i += 2
				} else {
					re.WriteString(".*")
					i++
				}
				continue
			}
			switch pattern[i] {
			case '*':
				re.WriteString("[^/]*")
			case '?':
				re.WriteString("[^/]")
			default:
				re.WriteString(regexp.QuoteMeta(string(pattern[i])))
			}
		}
		re.WriteString("$")
		if rx, err := regexp.Compile(re.String()); err == nil {
			return rx.MatchString(rel)
		}
	}
	if ok, _ := filepath.Match(pattern, rel); ok {
		return true
	}
	if !strings.Contains(pattern, "/") {
		if ok, _ := filepath.Match(pattern, filepath.Base(rel)); ok {
			return true
		}
	}
	return false
}

func runDeepSeekGlob(workspace, rawArgs string) deepSeekToolResult {
	var args struct {
		Pattern string `json:"pattern"`
		Path    string `json:"path"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Glob arguments: " + err.Error(), IsError: true}
	}
	if strings.TrimSpace(args.Pattern) == "" {
		return deepSeekToolResult{Output: "pattern is required", IsError: true}
	}
	root, _, err := resolveToolPath(workspace, args.Path)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	var matches []string
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		if d.IsDir() {
			if p != root && shouldSkipWalkDir(d.Name()) {
				return filepath.SkipDir
			}
			return nil
		}
		rel, err := filepath.Rel(root, p)
		if err != nil {
			return nil
		}
		if matchGlobPattern(args.Pattern, rel) {
			matches = append(matches, filepath.ToSlash(rel))
			if len(matches) >= deepSeekMaxGlobMatches {
				return fs.SkipAll
			}
		}
		return nil
	})
	sort.Strings(matches)
	if len(matches) == 0 {
		return deepSeekToolResult{Output: "No files matched."}
	}
	out := strings.Join(matches, "\n")
	if len(matches) >= deepSeekMaxGlobMatches {
		out += fmt.Sprintf("\n...(capped at %d matches)", deepSeekMaxGlobMatches)
	}
	return deepSeekToolResult{Output: out}
}

func runDeepSeekGrep(workspace, rawArgs string) deepSeekToolResult {
	var args struct {
		Pattern string `json:"pattern"`
		Path    string `json:"path"`
		Glob    string `json:"glob"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Grep arguments: " + err.Error(), IsError: true}
	}
	if strings.TrimSpace(args.Pattern) == "" {
		return deepSeekToolResult{Output: "pattern is required", IsError: true}
	}
	rx, err := regexp.Compile(args.Pattern)
	if err != nil {
		return deepSeekToolResult{Output: "invalid regex: " + err.Error(), IsError: true}
	}
	root, _, err := resolveToolPath(workspace, args.Path)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	var b strings.Builder
	matchCount := 0
	scanFile := func(filePath, displayPath string) bool {
		info, err := os.Stat(filePath)
		if err != nil || info.IsDir() || info.Size() > 2*1024*1024 {
			return false
		}
		data, err := os.ReadFile(filePath)
		if err != nil || bytes.IndexByte(data, 0) >= 0 {
			return false
		}
		lines := strings.Split(string(data), "\n")
		for idx, line := range lines {
			if rx.MatchString(line) {
				entry := fmt.Sprintf("%s:%d:%s\n", displayPath, idx+1, line)
				if b.Len()+len(entry) > deepSeekMaxToolOutputBytes {
					b.WriteString("...(truncated)\n")
					return true
				}
				b.WriteString(entry)
				matchCount++
				if matchCount >= deepSeekMaxGrepMatches {
					b.WriteString(fmt.Sprintf("...(capped at %d matches)\n", deepSeekMaxGrepMatches))
					return true
				}
			}
		}
		return false
	}
	info, err := os.Stat(root)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	if !info.IsDir() {
		scanFile(root, filepath.Base(root))
	} else {
		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, walkErr error) error {
			if walkErr != nil {
				return nil
			}
			if d.IsDir() {
				if p != root && shouldSkipWalkDir(d.Name()) {
					return filepath.SkipDir
				}
				return nil
			}
			rel, err := filepath.Rel(root, p)
			if err != nil {
				return nil
			}
			if args.Glob != "" && !matchGlobPattern(args.Glob, rel) {
				return nil
			}
			if scanFile(p, filepath.ToSlash(rel)) {
				return fs.SkipAll
			}
			return nil
		})
	}
	if matchCount == 0 {
		return deepSeekToolResult{Output: "No matches found."}
	}
	return deepSeekToolResult{Output: b.String()}
}

func runDeepSeekEdit(ctx context.Context, req TurnRequest, rawArgs string) deepSeekToolResult {
	var args struct {
		FilePath   string `json:"file_path"`
		OldString  string `json:"old_string"`
		NewString  string `json:"new_string"`
		ReplaceAll bool   `json:"replace_all"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Edit arguments: " + err.Error(), IsError: true}
	}
	if strings.TrimSpace(args.FilePath) == "" || args.OldString == "" {
		return deepSeekToolResult{Output: "file_path and old_string are required", IsError: true}
	}
	absPath, inside, err := resolveToolPath(req.WorkspacePath, args.FilePath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	info, err := os.Stat(absPath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	orig := string(data)
	count := strings.Count(orig, args.OldString)
	if count == 0 {
		return deepSeekToolResult{Output: "old_string not found in file", IsError: true}
	}
	if count > 1 && !args.ReplaceAll {
		return deepSeekToolResult{Output: fmt.Sprintf("old_string matched %d times; provide more context or set replace_all=true", count), IsError: true}
	}
	var updated string
	if args.ReplaceAll {
		updated = strings.ReplaceAll(orig, args.OldString, args.NewString)
	} else {
		updated = strings.Replace(orig, args.OldString, args.NewString, 1)
	}
	diff := buildSimpleDiff(args.FilePath, args.OldString, args.NewString)
	// Edits inside the workspace follow accept-edits in default_permissions; outside workspace asks approval.
	if req.AccessMode != model.AccessFullAccess && !inside && req.hasApprovalHandler() {
		outcome, aprErr := req.requestApproval(ctx, ToolApprovalRequest{
			ThreadID:    req.ThreadID,
			ProjectID:   req.ProjectID,
			MemberID:    req.MemberID,
			Target:      req.ExecutionTarget,
			ActionKind:  "tool_file_change",
			ToolName:    "Edit",
			Title:       i18n.T(ctx, "워크스페이스 외부 파일 수정", "Edit file outside workspace"),
			Summary:     absPath,
			Payload:     rawArgs,
			DiffPreview: diff,
		})
		if aprErr != nil {
			return deepSeekToolResult{Output: "approval failed: " + aprErr.Error(), IsError: true}
		}
		if !outcome.Allowed() {
			return deepSeekToolResult{Output: denialMessageCtx(ctx, outcome.Reason), IsError: true}
		}
	}
	if err := os.WriteFile(absPath, []byte(updated), info.Mode().Perm()); err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	replaced := 1
	if args.ReplaceAll {
		replaced = count
	}
	return deepSeekToolResult{
		Output: fmt.Sprintf("Edited %s (%d replacement(s)).", args.FilePath, replaced),
		Diff:   diff,
	}
}

func runDeepSeekWrite(ctx context.Context, req TurnRequest, rawArgs string) deepSeekToolResult {
	var args struct {
		FilePath string `json:"file_path"`
		Content  string `json:"content"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Write arguments: " + err.Error(), IsError: true}
	}
	if strings.TrimSpace(args.FilePath) == "" {
		return deepSeekToolResult{Output: "file_path is required", IsError: true}
	}
	absPath, inside, err := resolveToolPath(req.WorkspacePath, args.FilePath)
	if err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	diff := buildSimpleDiff(args.FilePath, "", deepSeekTruncateTail(args.Content, 1500))
	if req.AccessMode != model.AccessFullAccess && !inside && req.hasApprovalHandler() {
		outcome, aprErr := req.requestApproval(ctx, ToolApprovalRequest{
			ThreadID:    req.ThreadID,
			ProjectID:   req.ProjectID,
			MemberID:    req.MemberID,
			Target:      req.ExecutionTarget,
			ActionKind:  "tool_file_change",
			ToolName:    "Write",
			Title:       i18n.T(ctx, "워크스페이스 외부 파일 작성", "Write file outside workspace"),
			Summary:     absPath,
			Payload:     rawArgs,
			DiffPreview: diff,
		})
		if aprErr != nil {
			return deepSeekToolResult{Output: "approval failed: " + aprErr.Error(), IsError: true}
		}
		if !outcome.Allowed() {
			return deepSeekToolResult{Output: denialMessageCtx(ctx, outcome.Reason), IsError: true}
		}
	}
	if err := os.MkdirAll(filepath.Dir(absPath), 0o755); err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	if err := os.WriteFile(absPath, []byte(args.Content), 0o644); err != nil {
		return deepSeekToolResult{Output: err.Error(), IsError: true}
	}
	return deepSeekToolResult{
		Output: fmt.Sprintf("Wrote %s (%d bytes).", args.FilePath, len(args.Content)),
		Diff:   diff,
	}
}

func runDeepSeekBash(ctx context.Context, req TurnRequest, rawArgs string) deepSeekToolResult {
	var args struct {
		Command   string `json:"command"`
		TimeoutMS int    `json:"timeout_ms"`
	}
	if err := json.Unmarshal([]byte(rawArgs), &args); err != nil {
		return deepSeekToolResult{Output: "invalid Bash arguments: " + err.Error(), IsError: true}
	}
	command := strings.TrimSpace(args.Command)
	if command == "" {
		return deepSeekToolResult{Output: "command is required", IsError: true}
	}
	preview := NormalizeCommandPreview(command)
	if req.AccessMode != model.AccessFullAccess && req.hasApprovalHandler() {
		outcome, aprErr := req.requestApproval(ctx, ToolApprovalRequest{
			ThreadID:       req.ThreadID,
			ProjectID:      req.ProjectID,
			MemberID:       req.MemberID,
			Target:         req.ExecutionTarget,
			ActionKind:     "tool_command",
			ToolName:       "Bash",
			Title:          i18n.T(ctx, "명령 실행", "Run command"),
			Summary:        preview,
			Payload:        rawArgs,
			CommandPreview: preview,
			CommandPrefix:  CommandPrefixOf(command),
		})
		if aprErr != nil {
			return deepSeekToolResult{Output: "approval failed: " + aprErr.Error(), Command: preview, IsError: true}
		}
		if !outcome.Allowed() {
			return deepSeekToolResult{Output: denialMessageCtx(ctx, outcome.Reason), Command: preview, IsError: true}
		}
	}

	timeout := deepSeekDefaultBashTimeout
	if args.TimeoutMS > 0 {
		timeout = time.Duration(args.TimeoutMS) * time.Millisecond
		if timeout > deepSeekMaxBashTimeout {
			timeout = deepSeekMaxBashTimeout
		}
	}
	cmdCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	cmd := exec.CommandContext(cmdCtx, "bash", "-lc", command)
	if strings.TrimSpace(req.WorkspacePath) != "" {
		cmd.Dir = req.WorkspacePath
	}
	cmd.Env = MergeProjectEnv(SanitizeChildEnv(os.Environ()), req.currentProjectEnv())

	var stdoutBuf, stderrBuf bytes.Buffer
	cmd.Stdout = &limitedBuffer{buf: &stdoutBuf, max: deepSeekMaxToolOutputBytes}
	cmd.Stderr = &limitedBuffer{buf: &stderrBuf, max: deepSeekMaxToolOutputBytes}

	runErr := cmd.Run()
	exitCode := 0
	if runErr != nil {
		var exitErr *exec.ExitError
		if errors.As(runErr, &exitErr) {
			exitCode = exitErr.ExitCode()
		} else {
			exitCode = -1
		}
	}
	stdoutStr := stdoutBuf.String()
	stderrStr := stderrBuf.String()

	var combined strings.Builder
	if stdoutStr != "" {
		combined.WriteString(stdoutStr)
	}
	if stderrStr != "" {
		if combined.Len() > 0 && !strings.HasSuffix(stdoutStr, "\n") {
			combined.WriteString("\n")
		}
		combined.WriteString(stderrStr)
	}
	if combined.Len() == 0 {
		if runErr != nil {
			combined.WriteString(runErr.Error())
		} else {
			combined.WriteString("(no output)")
		}
	}
	if exitCode != 0 {
		fmt.Fprintf(&combined, "\n[exit code %d]", exitCode)
	}
	return deepSeekToolResult{
		Output:   combined.String(),
		Command:  preview,
		Stdout:   stdoutStr,
		Stderr:   stderrStr,
		ExitCode: &exitCode,
		IsError:  runErr != nil,
	}
}

type limitedBuffer struct {
	buf       *bytes.Buffer
	max       int
	truncated bool
}

func (l *limitedBuffer) Write(p []byte) (int, error) {
	n := len(p)
	if l.buf.Len() < l.max {
		rem := l.max - l.buf.Len()
		if len(p) > rem {
			_, _ = l.buf.Write(p[:rem])
			if !l.truncated {
				_, _ = l.buf.WriteString("\n...(output truncated)")
				l.truncated = true
			}
		} else {
			_, _ = l.buf.Write(p)
		}
	}
	return n, nil
}

func buildSimpleDiff(path, oldText, newText string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "--- a/%s\n+++ b/%s\n", path, path)
	if oldText != "" {
		for _, line := range strings.Split(oldText, "\n") {
			fmt.Fprintf(&b, "-%s\n", line)
		}
	}
	if newText != "" {
		for _, line := range strings.Split(newText, "\n") {
			fmt.Fprintf(&b, "+%s\n", line)
		}
	}
	return deepSeekTruncateTail(b.String(), 4000)
}

func deepSeekTruncateTail(s string, maxChars int) string {
	if maxChars <= 0 || len(s) <= maxChars {
		return s
	}
	runes := []rune(s)
	if len(runes) <= maxChars {
		return s
	}
	return "…" + string(runes[len(runes)-maxChars:])
}
