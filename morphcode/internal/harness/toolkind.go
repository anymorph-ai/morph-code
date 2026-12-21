package harness

import (
	"context"
	"encoding/json"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// browserToolHints mark tools that drive a web browser: Sneaky, Playwright, Chrome DevTools or agy's
// browser subagent.
var browserToolHints = []string{"browser", "sneaky", "playwright", "chrome", "puppeteer", "preview_"}

// agentToolHints mark subagent / delegation / workflow tools so they appear cleanly as agents instead of
// leaking raw internal tool names under generic "도구".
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

func isEightHex(s string) bool {
	if len(s) != 8 {
		return false
	}
	for i := 0; i < len(s); i++ {
		c := s[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return false
		}
	}
	return true
}

// morphServerToolName extracts the tool name from a Morph loopback MCP call in Claude (`mcp__<server>__<tool>`)
// or agy (`mcp_<server>_<tool>` or `mcp_<server>_<8hex>_<tool>`), ignoring any leading "Run ".
func morphServerToolName(serverName, raw string) (string, bool) {
	name := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(raw), "Run "))
	if rest, ok := strings.CutPrefix(name, "mcp__"+serverName+"__"); ok && rest != "" {
		return rest, true
	}
	if rest, ok := strings.CutPrefix(name, "mcp_"+serverName+"_"); ok && rest != "" {
		if len(rest) > 9 && rest[8] == '_' && isEightHex(rest[:8]) {
			return rest[9:], true
		}
		return rest, true
	}
	return "", false
}

func morphPluginsToolName(raw string) (string, bool) {
	return morphServerToolName(PluginsServerName, raw)
}

func morphWorkerToolName(raw string) (string, bool) {
	return morphServerToolName(WorkerMCPServerName, raw)
}

// webToolProvider names querying.ai for a step that called Morph's own web/code tools or querying.ai plugin tools:
// Claude names them mcp__morph-web__<tool> / mcp__morph-code__<tool> / mcp__morph-plugins__querying_<tool>, and agy
// mcp_morph-web_<tool> / mcp_morph-code_<tool> / mcp_morph-plugins[_<hash>]_querying_<tool>, sometimes behind "Run ".
// Other web tools name nothing.
func webToolProvider(names ...string) string {
	for _, name := range names {
		name = strings.TrimPrefix(strings.TrimSpace(name), "Run ")
		if isMorphQueryingTool(name) {
			return model.ToolProviderQueryingAI
		}
		if tool, ok := morphPluginsToolName(name); ok && strings.HasPrefix(tool, "querying_") {
			return model.ToolProviderQueryingAI
		}
	}
	return ""
}

// isMorphQueryingTool reports whether name calls the daemon's morph-web or morph-code MCP server, as Claude
// (mcp__<server>__<tool>) or agy (mcp_<server>_<tool>) names it.
func isMorphQueryingTool(name string) bool { return false }

func morphWebToolKind(name string) string {
	lower := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(name), "Run ")))
	switch {
	case strings.HasSuffix(lower, "_code_repos"), strings.HasSuffix(lower, "_code_search"), strings.HasSuffix(lower, "_code_releases"):
		return model.ToolKindSearch
	case strings.HasSuffix(lower, "_code_docs"), strings.HasSuffix(lower, "_code_context"):
		return model.ToolKindRead
	default:
		return model.ToolKindWeb
	}
}

// agyToolKind sorts an agy step by its ACP tool kind (read, edit, delete, move, search, execute, fetch,
// think or other) and inspects tool name/title when ACP omits or generalizes the kind.
func agyToolKind(acpKind string, names ...string) string {
	for _, name := range names {
		if tool, ok := morphWorkerToolName(name); ok {
			return morphWorkerToolKind(tool)
		}
		if tool, ok := morphPluginsToolName(name); ok {
			switch tool {
			case "querying_web_search", "querying_web_scrape":
				return model.ToolKindWeb
			case "team_list_rooms", "team_read_messages", "team_read_thread", "team_read_attachment", "team_list_members":
				return model.ToolKindRead
			case "team_search":
				return model.ToolKindSearch
			case "team_post_message", "team_edit_message", "team_delete_message", "team_react", "team_manage_channel":
				return model.ToolKindEdit
			case "slack_list_conversations", "slack_read_conversation", "slack_read_file", "slack_list_users":
				return model.ToolKindRead
			case "slack_search_messages":
				return model.ToolKindSearch
			case "slack_post_message", "slack_update_message", "slack_delete_message", "slack_upload_file", "slack_add_reaction":
				return model.ToolKindEdit
			case "gmail_search":
				return model.ToolKindSearch
			case "gmail_read_thread", "gmail_list_drafts":
				return model.ToolKindRead
			case "gmail_create_draft", "gmail_update_draft", "gmail_delete_draft", "gmail_send_message", "gmail_send_draft":
				return model.ToolKindEdit
			case "querying_code_repos", "querying_code_search", "querying_code_releases":
				return model.ToolKindSearch
			case "querying_code_docs", "querying_code_context":
				return model.ToolKindRead
			case "space_list", "space_read":
				return model.ToolKindRead
			case "space_search":
				return model.ToolKindSearch
			case "space_create", "space_update", "space_archive":
				return model.ToolKindEdit
			}
		}
	}
	if isBrowserTool(names...) {
		return model.ToolKindBrowser
	}
	if isAgentTool(names...) {
		return model.ToolKindAgent
	}
	switch strings.ToLower(strings.TrimSpace(acpKind)) {
	case "read":
		return model.ToolKindRead
	case "edit", "delete", "move":
		return model.ToolKindEdit
	case "search":
		return model.ToolKindSearch
	case "execute":
		return model.ToolKindExecute
	case "fetch":
		return model.ToolKindWeb
	}
	for _, name := range names {
		lower := strings.ToLower(strings.TrimSpace(strings.TrimPrefix(name, "Run ")))
		switch {
		case strings.Contains(lower, "read_file"),
			strings.Contains(lower, "view_file"),
			strings.Contains(lower, "view_code_item"),
			strings.Contains(lower, "list_dir"),
			strings.Contains(lower, "list_resources"),
			strings.Contains(lower, "read_resource"):
			return model.ToolKindRead
		case strings.Contains(lower, "edit_file"),
			strings.Contains(lower, "write_file"),
			strings.Contains(lower, "write_to_file"),
			strings.Contains(lower, "replace_file_content"):
			return model.ToolKindEdit
		case strings.Contains(lower, "grep_search"),
			strings.Contains(lower, "find_by_name"),
			strings.Contains(lower, "search_code"),
			lower == "glob":
			return model.ToolKindSearch
		case strings.Contains(lower, "search_web"),
			strings.Contains(lower, "web_search"),
			strings.Contains(lower, "read_url_content"),
			strings.Contains(lower, "web_fetch"):
			return model.ToolKindWeb
		case strings.Contains(lower, "run_command"),
			strings.Contains(lower, "command_status"),
			strings.Contains(lower, "send_command_input"):
			return model.ToolKindExecute
		}
	}
	return model.ToolKindOther
}

// piToolKind sorts a pi coding-agent step by its tool name; bridged MCP tools use mcp__<server>__<tool>.
func piToolKind(name string) string {
	switch strings.ToLower(strings.TrimSpace(name)) {
	case "read":
		return model.ToolKindRead
	case "edit", "write":
		return model.ToolKindEdit
	case "grep", "find", "ls":
		return model.ToolKindSearch
	case "bash", "powershell":
		return model.ToolKindExecute
	}
	if isMorphQueryingTool(name) {
		return morphWebToolKind(name)
	}
	if tool, ok := morphWorkerToolName(name); ok {
		return morphWorkerToolKind(tool)
	}
	if isBrowserTool(name) {
		return model.ToolKindBrowser
	}
	if isAgentTool(name) {
		return model.ToolKindAgent
	}
	return model.ToolKindOther
}

// morphWorkerToolKind sorts a morph-worker MCP tool: model listing reads, renaming the thread and reading other
// threads are housekeeping (a thread is not a file, so they stay out of the "Read N files" count), and run_worker
// delegates to an agent.
func morphWorkerToolKind(tool string) string {
	switch tool {
	case WorkerListModelsToolName:
		return model.ToolKindRead
	case WorkerRenameThreadToolName, WorkerReadThreadToolName, WorkerListThreadsToolName, WorkerStartThreadToolName, WorkerOpenPreviewToolName:
		return model.ToolKindOther
	}
	return model.ToolKindAgent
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
	if isMorphQueryingTool(name) {
		return morphWebToolKind(name)
	}
	if tool, ok := morphWorkerToolName(name); ok {
		return morphWorkerToolKind(tool)
	}
	if tool, ok := morphPluginsToolName(name); ok {
		switch tool {
		case "querying_web_search", "querying_web_scrape":
			return model.ToolKindWeb
		case "querying_code_repos", "querying_code_search", "querying_code_releases":
			return model.ToolKindSearch
		case "querying_code_docs", "querying_code_context":
			return model.ToolKindRead
		case "team_list_rooms", "team_read_messages", "team_read_thread", "team_read_attachment", "team_list_members":
			return model.ToolKindRead
		case "team_search":
			return model.ToolKindSearch
		case "team_post_message", "team_edit_message", "team_delete_message", "team_react", "team_manage_channel":
			return model.ToolKindEdit
		case "slack_list_conversations", "slack_read_conversation", "slack_read_file", "slack_list_users":
			return model.ToolKindRead
		case "slack_search_messages":
			return model.ToolKindSearch
		case "slack_post_message", "slack_update_message", "slack_delete_message", "slack_upload_file", "slack_add_reaction":
			return model.ToolKindEdit
		case "gmail_search":
			return model.ToolKindSearch
		case "gmail_read_thread", "gmail_list_drafts":
			return model.ToolKindRead
		case "gmail_create_draft", "gmail_update_draft", "gmail_delete_draft", "gmail_send_message", "gmail_send_draft":
			return model.ToolKindEdit
		case "space_list", "space_read":
			return model.ToolKindRead
		case "space_search":
			return model.ToolKindSearch
		case "space_create", "space_update", "space_archive":
			return model.ToolKindEdit
		}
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

// unwrapMorphPluginCall extracts the underlying morph-plugins tool name and argument map, unwrapping
// `morph_plugin_call` so compact/auto dispatcher calls display and classify identically to direct tool calls.
func unwrapMorphPluginCall(toolName, rawTitle string, inputMap map[string]any) (pluginTool string, effectiveInput map[string]any, ok bool) {
	if t, matched := morphPluginsToolName(toolName); matched {
		pluginTool, ok = t, true
	} else if t, matched := morphPluginsToolName(rawTitle); matched {
		pluginTool, ok = t, true
	}
	if !ok {
		return "", inputMap, false
	}
	effectiveInput = inputMap
	if pluginTool == "morph_plugin_call" && len(inputMap) > 0 {
		target := strings.TrimSpace(firstStringField(inputMap, "name"))
		if target == "" {
			prov := strings.ToLower(strings.TrimSpace(firstStringField(inputMap, "provider")))
			shortTool := strings.TrimSpace(firstStringField(inputMap, "tool"))
			if prov != "" && shortTool != "" {
				if strings.HasPrefix(shortTool, prov+"_") {
					target = shortTool
				} else {
					target = prov + "_" + shortTool
				}
			}
		}
		if target != "" {
			pluginTool = target
			if nested, ok := inputMap["arguments"].(map[string]any); ok {
				effectiveInput = nested
			} else if rawArgs, ok := inputMap["arguments"].(string); ok && strings.TrimSpace(rawArgs) != "" {
				var parsed map[string]any
				if json.Unmarshal([]byte(rawArgs), &parsed) == nil && parsed != nil {
					effectiveInput = parsed
				}
			}
		}
	}
	return pluginTool, effectiveInput, true
}

func sentenceCaseWords(raw string) string {
	replaced := strings.ReplaceAll(strings.TrimSpace(raw), "_", " ")
	replaced = strings.ReplaceAll(replaced, "-", " ")
	if replaced == "" {
		return ""
	}
	var b strings.Builder
	runes := []rune(replaced)
	for i, r := range runes {
		if i > 0 && r >= 'A' && r <= 'Z' {
			prev := runes[i-1]
			nextIsLower := i+1 < len(runes) && runes[i+1] >= 'a' && runes[i+1] <= 'z'
			if (prev >= 'a' && prev <= 'z') || (prev >= '0' && prev <= '9') || (prev >= 'A' && prev <= 'Z' && nextIsLower) {
				b.WriteByte(' ')
			}
		}
		b.WriteRune(r)
	}
	fields := strings.Fields(b.String())
	if len(fields) == 0 {
		return ""
	}
	for i, w := range fields {
		isAcronym := len(w) > 1 && w == strings.ToUpper(w) && w != strings.ToLower(w)
		if isAcronym {
			continue
		}
		lower := strings.ToLower(w)
		if i == 0 {
			fields[i] = strings.ToUpper(lower[:1]) + lower[1:]
		} else {
			fields[i] = lower
		}
	}
	return strings.Join(fields, " ")
}

func morphPluginServicePrefix(pluginTool string) (service string, action string, provider string) {
	lower := strings.ToLower(strings.TrimSpace(pluginTool))
	switch {
	case strings.HasPrefix(lower, "querying_"):
		return "querying.ai", pluginTool[len("querying_"):], model.ToolProviderQueryingAI
	case strings.HasPrefix(lower, "github_"):
		return "GitHub", pluginTool[len("github_"):], "github"
	case strings.HasPrefix(lower, "linear_"):
		return "Linear", pluginTool[len("linear_"):], "linear"
	case strings.HasPrefix(lower, "slack_"):
		return "Slack", pluginTool[len("slack_"):], "slack"
	case strings.HasPrefix(lower, "team_"):
		return "Morph Team", pluginTool[len("team_"):], "morph"
	case strings.HasPrefix(lower, "space_"):
		return "Space", pluginTool[len("space_"):], "morph"
	case strings.HasPrefix(lower, "gmail_"):
		return "Gmail", pluginTool[len("gmail_"):], "gmail"
	case strings.HasPrefix(lower, "calendar_"):
		return "Calendar", pluginTool[len("calendar_"):], "google_calendar"
	case strings.HasPrefix(lower, "notion_"):
		return "Notion", pluginTool[len("notion_"):], "notion"
	case strings.HasPrefix(lower, "cloudflare_"):
		return "Cloudflare", pluginTool[len("cloudflare_"):], "cloudflare"
	case strings.HasPrefix(lower, "morph_"):
		return "Morph", pluginTool[len("morph_"):], ""
	default:
		if idx := strings.IndexByte(pluginTool, '_'); idx > 0 {
			srv := pluginTool[:idx]
			return strings.ToUpper(srv[:1]) + srv[1:], pluginTool[idx+1:], ""
		}
		return "Morph", pluginTool, ""
	}
}

// describeMorphPluginTool produces a clean human label, toolKind, and provider for any morph-plugins tool
// (without leaking "mcp", "morph-plugins", or 8-char agy hashes).
func describeMorphPluginTool(pluginTool string, inputMap map[string]any) (label string, kind string, provider string) {
	lower := strings.ToLower(strings.TrimSpace(pluginTool))
	switch lower {
	case "morph_plugins_status":
		return "Check connected plugins", model.ToolKindOther, ""
	case "morph_plugin_search":
		if q := firstStringField(inputMap, "provider", "query"); q != "" {
			return "Search plugin tools · " + truncateStr(strings.TrimSpace(q), 60), model.ToolKindSearch, ""
		}
		return "Search plugin tools", model.ToolKindSearch, ""
	case "morph_plugin_call":
		return "Call plugin tool", model.ToolKindOther, ""
	case "morph_wait_approval":
		return "Wait for approval", model.ToolKindOther, ""
	case "querying_web_search":
		if q := firstStringField(inputMap, "query", "Query"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindWeb, model.ToolProviderQueryingAI
		}
		return "Web search", model.ToolKindWeb, model.ToolProviderQueryingAI
	case "querying_web_scrape":
		if u := firstStringField(inputMap, "url", "Url", "URL"); u != "" {
			return truncateStr(strings.TrimSpace(u), 80), model.ToolKindWeb, model.ToolProviderQueryingAI
		}
		return "Read web page", model.ToolKindWeb, model.ToolProviderQueryingAI
	case "querying_code_repos":
		if q := firstStringField(inputMap, "query", "topic", "language"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindSearch, model.ToolProviderQueryingAI
		}
		return "Find OSS repos", model.ToolKindSearch, model.ToolProviderQueryingAI
	case "querying_code_docs":
		if q := firstStringField(inputMap, "repo", "query"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindRead, model.ToolProviderQueryingAI
		}
		return "Read OSS docs", model.ToolKindRead, model.ToolProviderQueryingAI
	case "querying_code_search":
		if q := firstStringField(inputMap, "query"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindSearch, model.ToolProviderQueryingAI
		}
		return "Search OSS code", model.ToolKindSearch, model.ToolProviderQueryingAI
	case "querying_code_context":
		if q := firstStringField(inputMap, "path", "repo", "contextToken"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindRead, model.ToolProviderQueryingAI
		}
		return "Read OSS source", model.ToolKindRead, model.ToolProviderQueryingAI
	case "querying_code_releases":
		if q := firstStringField(inputMap, "repos"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80), model.ToolKindSearch, model.ToolProviderQueryingAI
		}
		return "Read OSS releases", model.ToolKindSearch, model.ToolProviderQueryingAI
	case "team_list_rooms":
		if s := firstStringField(inputMap, "source", "query"); s != "" && s != "all" {
			return "Morph Team · List rooms · " + truncateStr(strings.TrimSpace(s), 60), model.ToolKindRead, "morph"
		}
		return "Morph Team · List rooms", model.ToolKindRead, "morph"
	case "team_read_messages":
		if r := firstStringField(inputMap, "room_id"); r != "" {
			return "Morph Team · Read messages · " + truncateStr(strings.TrimSpace(r), 60), model.ToolKindRead, "morph"
		}
		return "Morph Team · Read messages", model.ToolKindRead, "morph"
	case "team_read_thread":
		if r := firstStringField(inputMap, "room_id", "thread_id"); r != "" {
			return "Morph Team · Read thread · " + truncateStr(strings.TrimSpace(r), 60), model.ToolKindRead, "morph"
		}
		return "Morph Team · Read thread", model.ToolKindRead, "morph"
	case "team_read_attachment":
		if d := firstStringField(inputMap, "filename", "file_id", "room_id"); d != "" {
			return "Morph Team · Read attachment · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindRead, "morph"
		}
		return "Morph Team · Read attachment", model.ToolKindRead, "morph"
	case "team_search":
		if q := firstStringField(inputMap, "query"); q != "" {
			return "Morph Team · Search · " + truncateStr(strings.TrimSpace(q), 60), model.ToolKindSearch, "morph"
		}
		return "Morph Team · Search", model.ToolKindSearch, "morph"
	case "team_post_message":
		if r := firstStringField(inputMap, "room_id"); r != "" {
			return "Morph Team · Send message · " + truncateStr(strings.TrimSpace(r), 60), model.ToolKindEdit, "morph"
		}
		return "Morph Team · Send message", model.ToolKindEdit, "morph"
	case "slack_list_conversations":
		if q := firstStringField(inputMap, "query", "workspace"); q != "" {
			return "Slack · List channels · " + truncateStr(strings.TrimSpace(q), 60), model.ToolKindRead, "slack"
		}
		return "Slack · List channels", model.ToolKindRead, "slack"
	case "slack_read_conversation":
		if ch := firstStringField(inputMap, "channel"); ch != "" {
			return "Slack · Read messages · " + truncateStr(strings.TrimSpace(ch), 60), model.ToolKindRead, "slack"
		}
		return "Slack · Read messages", model.ToolKindRead, "slack"
	case "slack_read_file":
		if f := firstStringField(inputMap, "file_id", "save_to"); f != "" {
			return "Slack · Read file · " + truncateStr(strings.TrimSpace(f), 60), model.ToolKindRead, "slack"
		}
		return "Slack · Read file", model.ToolKindRead, "slack"
	case "slack_post_message":
		if ch := firstStringField(inputMap, "channel"); ch != "" {
			return "Slack · Send message · " + truncateStr(strings.TrimSpace(ch), 60), model.ToolKindEdit, "slack"
		}
		return "Slack · Send message", model.ToolKindEdit, "slack"
	case "slack_upload_file":
		if d := firstStringField(inputMap, "filename", "path", "channel"); d != "" {
			return "Slack · Upload file · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "slack"
		}
		return "Slack · Upload file", model.ToolKindEdit, "slack"
	case "gmail_list_drafts":
		if a := firstStringField(inputMap, "account"); a != "" {
			return "Gmail · List drafts · " + truncateStr(strings.TrimSpace(a), 60), model.ToolKindRead, "gmail"
		}
		return "Gmail · List drafts", model.ToolKindRead, "gmail"
	case "gmail_read_thread":
		if tid := firstStringField(inputMap, "thread_id"); tid != "" {
			return "Gmail · Read thread · " + truncateStr(strings.TrimSpace(tid), 60), model.ToolKindRead, "gmail"
		}
		return "Gmail · Read thread", model.ToolKindRead, "gmail"
	case "gmail_create_draft":
		if d := firstStringField(inputMap, "subject", "to", "thread_id"); d != "" {
			return "Gmail · Create draft · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "gmail"
		}
		return "Gmail · Create draft", model.ToolKindEdit, "gmail"
	case "gmail_update_draft":
		if d := firstStringField(inputMap, "subject", "to", "draft_id", "thread_id"); d != "" {
			return "Gmail · Update draft · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "gmail"
		}
		return "Gmail · Update draft", model.ToolKindEdit, "gmail"
	case "gmail_delete_draft":
		if d := firstStringField(inputMap, "draft_id", "thread_id"); d != "" {
			return "Gmail · Delete draft · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "gmail"
		}
		return "Gmail · Delete draft", model.ToolKindEdit, "gmail"
	case "gmail_send_message":
		if d := firstStringField(inputMap, "subject", "to", "thread_id"); d != "" {
			return "Gmail · Send email · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "gmail"
		}
		return "Gmail · Send email", model.ToolKindEdit, "gmail"
	case "gmail_send_draft":
		if d := firstStringField(inputMap, "draft_id", "thread_id"); d != "" {
			return "Gmail · Send draft · " + truncateStr(strings.TrimSpace(d), 60), model.ToolKindEdit, "gmail"
		}
		return "Gmail · Send draft", model.ToolKindEdit, "gmail"
	case "space_list":
		return "Space · List pages", model.ToolKindRead, "morph"
	case "space_search":
		if q := firstStringField(inputMap, "query"); q != "" {
			return "Space · Search · " + truncateStr(strings.TrimSpace(q), 60), model.ToolKindSearch, "morph"
		}
		return "Space · Search", model.ToolKindSearch, "morph"
	case "space_read":
		if p := firstStringField(inputMap, "path"); p != "" {
			return "Space · Read · " + truncateStr(strings.TrimSpace(p), 60), model.ToolKindRead, "morph"
		}
		return "Space · Read page", model.ToolKindRead, "morph"
	case "space_create":
		if p := firstStringField(inputMap, "path", "title"); p != "" {
			return "Space · Create · " + truncateStr(strings.TrimSpace(p), 60), model.ToolKindEdit, "morph"
		}
		return "Space · Create page", model.ToolKindEdit, "morph"
	case "space_update":
		if p := firstStringField(inputMap, "path", "title"); p != "" {
			return "Space · Update · " + truncateStr(strings.TrimSpace(p), 60), model.ToolKindEdit, "morph"
		}
		return "Space · Update page", model.ToolKindEdit, "morph"
	case "space_archive":
		return "Space · Archive pages", model.ToolKindEdit, "morph"
	}

	service, action, prov := morphPluginServicePrefix(pluginTool)
	humanAction := sentenceCaseWords(action)
	detail := firstStringField(inputMap, "query", "repo", "url", "title", "subject", "to", "room_id", "channel", "filename", "file_id", "issue_id", "draft_id", "thread_id")
	if detail != "" {
		detail = truncateStr(strings.TrimSpace(detail), 60)
	}
	if humanAction == "" {
		label = service
	} else if detail != "" {
		label = service + " · " + humanAction + " · " + detail
	} else {
		label = service + " · " + humanAction
	}

	kind = model.ToolKindOther
	switch {
	case strings.Contains(lower, "web_search") || strings.Contains(lower, "web_scrape"):
		kind = model.ToolKindWeb
	case strings.Contains(lower, "search"):
		kind = model.ToolKindSearch
	}
	return label, kind, prov
}

// humanizeAgyTitle turns raw ACP tool titles (e.g. "Run invoke_subagent", "Run update_steps",
// "mcp__linear__create_issue", "mcp_morph-plugins_morph_thread_list") into clean human-readable labels.
func humanizeAgyTitle(toolKind, toolName, rawTitle string, inputMap map[string]any) string {
	if pluginTool, effInput, ok := unwrapMorphPluginCall(toolName, rawTitle, inputMap); ok {
		label, _, _ := describeMorphPluginTool(pluginTool, effInput)
		return label
	}
	switch toolKind {
	case model.ToolKindAgent:
		if role := firstStringField(inputMap, "Role", "role", "Description", "description", "TypeName", "typeName"); role != "" {
			return truncateStr(strings.TrimSpace(role), 80)
		}
	case model.ToolKindSearch:
		if q := firstStringField(inputMap, "Query", "query", "Pattern", "pattern"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80)
		}
	case model.ToolKindWeb:
		if q := firstStringField(inputMap, "query", "Query", "url", "Url", "URL"); q != "" {
			return truncateStr(strings.TrimSpace(q), 80)
		}
	}
	return humanizeRawToolLabel(toolName, rawTitle)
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
	if tool, ok := morphWorkerToolName(stripped); ok {
		switch tool {
		case WorkerListModelsToolName:
			return "List worker models"
		case WorkerStartThreadToolName:
			return "Start thread"
		case WorkerRenameThreadToolName:
			return "Rename thread"
		case WorkerReadThreadToolName:
			return "Read thread"
		case WorkerListThreadsToolName:
			return "List threads"
		case WorkerOpenPreviewToolName:
			return "Open preview"
		}
		return "Run worker"
	}
	if pluginTool, ok := morphPluginsToolName(stripped); ok {
		label, _, _ := describeMorphPluginTool(pluginTool, nil)
		return label
	}
	if strings.HasPrefix(lower, "mcp__") {
		return humanizeMCPIdentifier(stripped)
	}
	if strings.HasPrefix(lower, "mcp_") {
		return humanizeAgyMCPIdentifier(stripped)
	}
	if strings.HasPrefix(candidate, "Run ") && isSnakeCaseIdentifier(stripped) {
		return strings.ReplaceAll(stripped, "_", " ")
	}
	if isSnakeCaseIdentifier(candidate) && strings.EqualFold(candidate, strings.TrimSpace(toolName)) {
		return strings.ReplaceAll(candidate, "_", " ")
	}
	return candidate
}

func humanizeAgyMCPIdentifier(raw string) string {
	trimmed := strings.TrimPrefix(raw, "mcp_")
	idx := strings.IndexByte(trimmed, '_')
	if idx <= 0 || idx+1 >= len(trimmed) {
		return strings.ReplaceAll(trimmed, "_", " ")
	}
	server := strings.TrimSpace(trimmed[:idx])
	rest := trimmed[idx+1:]
	if len(rest) > 9 && rest[8] == '_' && isEightHex(rest[:8]) {
		rest = rest[9:]
	}
	tool := strings.ReplaceAll(strings.TrimSpace(rest), "_", " ")
	if server != "" && tool != "" {
		return server + " · " + tool
	}
	return strings.ReplaceAll(trimmed, "_", " ")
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

func isSpacePluginTool(toolName, rawTitle string, inputMap map[string]any) bool {
	if pluginTool, _, ok := unwrapMorphPluginCall(toolName, rawTitle, inputMap); ok {
		return strings.HasPrefix(strings.ToLower(strings.TrimSpace(pluginTool)), "space_")
	}
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(toolName)), "space_")
}

// resolveNativeToolBlockMeta computes the display title, toolKind, toolProvider, and local filePath for a
// native-adapter tool call, unwrapping morph-plugins (including morph_plugin_call) and morph-web/morph-code
// MCP calls while avoiding setting local filePath for Space wiki paths.
func resolveNativeToolBlockMeta(ctx context.Context, toolName string, rawArgs json.RawMessage, defaultKind string) (title, toolKind, toolProvider, filePath string) {
	var inputMap map[string]any
	if len(rawArgs) > 0 {
		_ = json.Unmarshal(rawArgs, &inputMap)
	}
	title = agent.ToolDisplayTitleCtx(ctx, toolName, rawArgs)
	toolKind = defaultKind
	toolProvider = webToolProvider(toolName)
	filePath = extractToolFilePath(rawArgs)

	if pluginTool, effInput, ok := unwrapMorphPluginCall(toolName, "", inputMap); ok {
		pLabel, pKind, pProv := describeMorphPluginTool(pluginTool, effInput)
		if pLabel != "" {
			title = pLabel
		}
		if pKind != "" && pKind != model.ToolKindOther {
			toolKind = pKind
		}
		if pProv != "" {
			toolProvider = pProv
		}
		if strings.HasPrefix(strings.ToLower(strings.TrimSpace(pluginTool)), "space_") {
			filePath = ""
		}
		return title, toolKind, toolProvider, filePath
	}


	return title, toolKind, toolProvider, filePath
}
