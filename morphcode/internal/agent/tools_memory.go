package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const maxMemoryBytes = 16 * 1024

func registerMemoryTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "memory_read",
		Description: "Read persistent cross-session memory (project-scoped and/or global member memory) saved from previous threads.",
		ReadOnly:    true,
		Kind:        model.ToolKindRead,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"scope": map[string]any{"type": "string", "enum": []string{"both", "project", "global"}, "description": "Which memory file to read (default 'both')."},
			},
		},
	}, execMemoryReadTool)

	r.Register(ToolDef{
		Name:        "memory_write",
		Description: "Persist durable cross-session notes (user preferences, project build/test commands, architectural decisions, recurring pitfalls) into project or global memory.md so future threads start with this context automatically.",
		ReadOnly:    false,
		Mutating:    false,
		Kind:        model.ToolKindEdit,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"scope":   map[string]any{"type": "string", "enum": []string{"project", "global"}, "description": "Store in project memory (default) or global member memory."},
				"mode":    map[string]any{"type": "string", "enum": []string{"append", "replace"}, "description": "Append a concise entry (default) or replace the full memory document."},
				"content": map[string]any{"type": "string", "description": "Markdown text to persist (concise bullet points recommended)."},
			},
			"required": []string{"content"},
		},
	}, execMemoryWriteTool)
}

func memoryFilePath(dataRoot, memberID, projectID, scope string) (string, error) {
	if strings.TrimSpace(dataRoot) == "" || strings.TrimSpace(memberID) == "" {
		return "", fmt.Errorf("memory store unavailable (missing data root or member)")
	}
	memberDir := filepath.Join(dataRoot, "members", sanitizePathSegment(memberID))
	if scope == "global" || strings.TrimSpace(projectID) == "" {
		return filepath.Join(memberDir, "memory.md"), nil
	}
	return filepath.Join(memberDir, "projects", sanitizePathSegment(projectID), "memory.md"), nil
}

func execMemoryReadTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Scope string `json:"scope"`
	}
	_ = json.Unmarshal(rawArgs, &args)
	scope := strings.ToLower(strings.TrimSpace(args.Scope))
	if scope == "" {
		scope = "both"
	}

	var b strings.Builder
	if scope == "both" || scope == "global" {
		if p, err := memoryFilePath(env.DataRoot, env.MemberID, "", "global"); err == nil {
			if raw, err := os.ReadFile(p); err == nil && strings.TrimSpace(string(raw)) != "" {
				fmt.Fprintf(&b, "## Global Memory (%s)\n%s\n\n", p, strings.TrimSpace(string(raw)))
			}
		}
	}
	if (scope == "both" || scope == "project") && strings.TrimSpace(env.ProjectID) != "" {
		if p, err := memoryFilePath(env.DataRoot, env.MemberID, env.ProjectID, "project"); err == nil {
			if raw, err := os.ReadFile(p); err == nil && strings.TrimSpace(string(raw)) != "" {
				fmt.Fprintf(&b, "## Project Memory (%s)\n%s\n", p, strings.TrimSpace(string(raw)))
			}
		}
	}
	if b.Len() == 0 {
		return toolOK("No saved memory entries yet.")
	}
	return toolOK(strings.TrimSpace(b.String()))
}

func execMemoryWriteTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Scope   string `json:"scope"`
		Mode    string `json:"mode"`
		Content string `json:"content"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	content := strings.TrimSpace(args.Content)
	if content == "" {
		return toolErr("content is required")
	}
	scope := strings.ToLower(strings.TrimSpace(args.Scope))
	if scope == "" {
		scope = "project"
	}
	if scope == "project" && strings.TrimSpace(env.ProjectID) == "" {
		scope = "global"
	}
	mode := strings.ToLower(strings.TrimSpace(args.Mode))
	if mode == "" {
		mode = "append"
	}

	targetPath, err := memoryFilePath(env.DataRoot, env.MemberID, env.ProjectID, scope)
	if err != nil {
		return toolErr("%v", err)
	}
	if err := os.MkdirAll(filepath.Dir(targetPath), 0o700); err != nil {
		return toolErr("create memory dir: %v", err)
	}

	var next string
	if mode == "replace" {
		next = content
	} else {
		existing := ""
		if raw, err := os.ReadFile(targetPath); err == nil {
			existing = strings.TrimSpace(string(raw))
		}
		stamp := time.Now().Format("2006-01-02")
		entry := content
		if !strings.HasPrefix(entry, "-") && !strings.HasPrefix(entry, "#") {
			entry = fmt.Sprintf("- [%s] %s", stamp, entry)
		}
		if existing != "" {
			next = existing + "\n" + entry
		} else {
			next = entry
		}
	}
	if len(next) > maxMemoryBytes {
		// Keep the most recent tail when appending past the cap.
		next = next[len(next)-maxMemoryBytes:]
		if nl := strings.IndexByte(next, '\n'); nl >= 0 && nl < 200 {
			next = next[nl+1:]
		}
	}
	next = strings.TrimSpace(next) + "\n"

	tmp, err := os.CreateTemp(filepath.Dir(targetPath), ".mem-*")
	if err != nil {
		return toolErr("write memory temp: %v", err)
	}
	tmpName := tmp.Name()
	if _, err := tmp.WriteString(next); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return toolErr("write memory: %v", err)
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return toolErr("close memory: %v", err)
	}
	_ = os.Chmod(tmpName, 0o600)
	if err := os.Rename(tmpName, targetPath); err != nil {
		_ = os.Remove(tmpName)
		return toolErr("commit memory: %v", err)
	}
	return toolOK(fmt.Sprintf("Saved %s memory (%d bytes) to %s.", scope, len(next), targetPath))
}
