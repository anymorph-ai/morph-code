package harness

import (
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// browserToolHints mark tools that drive a web browser: Playwright, Chrome DevTools, or preview tools.
var browserToolHints = []string{"browser", "playwright", "chrome", "puppeteer", "preview_"}

// agentToolHints mark subagent / delegation / workflow tools so they appear cleanly as agents instead of
// leaking raw internal tool names under generic labels.
var agentToolHints = []string{
	"invoke_subagent",
	"define_subagent",
	"manage_subagents",
	"subagent",
	"spawn_agent",
	"delegate_task",
	"run_workflow",
	"collab_agent",
	"collabagent",
}

func isBrowserTool(names ...string) bool {
	for _, name := range names {
		lower := strings.ToLower(name)
		for _, hint := range browserToolHints {
			if strings.Contains(lower, hint) {
				return true
			}
		}
	}
	return false
}

func isAgentTool(names ...string) bool {
	for _, name := range names {
		lower := strings.ToLower(name)
		for _, hint := range agentToolHints {
			if strings.Contains(lower, hint) {
				return true
			}
		}
	}
	return false
}

func webToolProvider(_ ...string) string {
	return ""
}

// claudeToolKind sorts a Claude Code step by its tool name; MCP tools arrive as mcp__<server>__<tool>.
func claudeToolKind(name string) string {
	switch name {
	case "Read", "NotebookRead":
		return model.ToolKindRead
	case "Write", "Edit", "MultiEdit", "NotebookEdit":
		return model.ToolKindEdit
	case "Grep", "Glob", "LS":
		return model.ToolKindSearch
	case "Bash", "BashOutput", "KillShell":
		return model.ToolKindExecute
	case "WebFetch", "WebSearch":
		return model.ToolKindWeb
	case "Agent", "Task":
		return model.ToolKindAgent
	}
	if isBrowserTool(name) {
		return model.ToolKindBrowser
	}
	if isAgentTool(name) {
		return model.ToolKindAgent
	}
	return model.ToolKindOther
}

// codexCommandKind sorts a Codex command by the actions Codex parsed from it: a command that only reads
// files is a read, one that also lists or searches them is a search, and anything else runs as a command.
// A read reports the first file it read.
func codexCommandKind(rawActions any) (kind string, readPath string) {
	actions, _ := rawActions.([]any)
	if len(actions) == 0 {
		return model.ToolKindExecute, ""
	}
	kind = model.ToolKindRead
	for _, raw := range actions {
		action, _ := raw.(map[string]any)
		switch action["type"] {
		case "read":
			if path, ok := action["path"].(string); ok && readPath == "" {
				readPath = path
			}
		case "listFiles", "search":
			kind = model.ToolKindSearch
		default:
			return model.ToolKindExecute, ""
		}
	}
	return kind, readPath
}

func humanizeRawToolLabel(toolName, rawTitle string) string {
	candidate := strings.TrimSpace(rawTitle)
	if candidate == "" {
		candidate = strings.TrimSpace(toolName)
	}
	if candidate == "" {
		return ""
	}
	stripped := candidate
	if strings.HasPrefix(stripped, "Run ") {
		stripped = strings.TrimSpace(strings.TrimPrefix(stripped, "Run "))
	}
	lower := strings.ToLower(stripped)
	switch lower {
	case "invoke_subagent", "spawn_agent", "delegate_task", "subagent", "browser_subagent",
		"read_file", "view_file", "edit_file", "write_file", "write_to_file", "replace_file_content",
		"multi_replace_file_content", "run_command", "grep_search", "find_by_name", "search_web", "web_search":
		return ""
	case "define_subagent":
		return "Define subagent"
	case "manage_subagents":
		return "Check subagents"
	case "send_message":
		return "Message subagent"
	case "run_workflow":
		return "Run workflow"
	case "update_steps":
		return "Update plan"
	case "ask_question":
		return "Ask question"
	case "manage_task":
		return "Check task"
	case "schedule":
		return "Schedule task"
	case "list_resources", "read_resource":
		return "Read resource"
	}
	if strings.HasPrefix(lower, "mcp__") {
		return humanizeMCPIdentifier(stripped)
	}
	if strings.HasPrefix(candidate, "Run ") && isSnakeCaseIdentifier(stripped) {
		return strings.ReplaceAll(stripped, "_", " ")
	}
	if isSnakeCaseIdentifier(candidate) && strings.EqualFold(candidate, strings.TrimSpace(toolName)) {
		return strings.ReplaceAll(candidate, "_", " ")
	}
	return candidate
}

func humanizeMCPIdentifier(raw string) string {
	trimmed := strings.TrimPrefix(raw, "mcp__")
	parts := strings.Split(trimmed, "__")
	if len(parts) >= 2 {
		server := strings.TrimSpace(parts[0])
		tool := strings.ReplaceAll(strings.TrimSpace(strings.Join(parts[1:], " ")), "_", " ")
		if server != "" && tool != "" {
			return server + " · " + tool
		}
	}
	return strings.ReplaceAll(trimmed, "_", " ")
}

func isSnakeCaseIdentifier(s string) bool {
	if s == "" || !strings.Contains(s, "_") || strings.ContainsAny(s, " /\t\n") {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-') {
			return false
		}
	}
	return true
}
