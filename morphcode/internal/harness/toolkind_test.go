package harness

import (
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestToolKindsSortStepsAcrossAdapters(t *testing.T) {
	cases := []struct {
		name string
		got  string
		want string
	}{
		{"agy read", agyToolKind("read", "view_file"), model.ToolKindRead},
		{"agy read by name fallback", agyToolKind("other", "read_file"), model.ToolKindRead},
		{"agy delete", agyToolKind("delete", ""), model.ToolKindEdit},
		{"agy fetch", agyToolKind("fetch", "read_url_content"), model.ToolKindWeb},
		{"agy browser", agyToolKind("other", "browser_subagent"), model.ToolKindBrowser},
		{"agy subagent by name", agyToolKind("other", "invoke_subagent"), model.ToolKindAgent},
		{"agy subagent by title only", agyToolKind("", "", "Run invoke_subagent"), model.ToolKindAgent},
		{"agy workflow", agyToolKind("other", "run_workflow"), model.ToolKindAgent},
		{"agy unknown", agyToolKind("", ""), model.ToolKindOther},
		{"claude grep", claudeToolKind("Grep"), model.ToolKindSearch},
		{"claude edit", claudeToolKind("MultiEdit"), model.ToolKindEdit},
		{"claude agent", claudeToolKind("Agent"), model.ToolKindAgent},
		{"claude task", claudeToolKind("Task"), model.ToolKindAgent},
		{"claude sneaky mcp", claudeToolKind("mcp__sneaky__navigate"), model.ToolKindBrowser},
		{"claude other mcp", claudeToolKind("mcp__linear__create_issue"), model.ToolKindOther},
	}
	for _, c := range cases {
		if c.got != c.want {
			t.Errorf("%s: got %q, want %q", c.name, c.got, c.want)
		}
	}
}

func TestHumanizeAgyToolTitleRemovesInternalNames(t *testing.T) {
	if got := humanizeAgyTitle(model.ToolKindAgent, "invoke_subagent", "Run invoke_subagent", map[string]any{"Role": "Codebase Researcher"}); got != "Codebase Researcher" {
		t.Fatalf("expected subagent role title, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindAgent, "invoke_subagent", "Run invoke_subagent", nil); got != "" {
		t.Fatalf("expected bare Run invoke_subagent to clear, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindOther, "update_steps", "Run update_steps", nil); got != "Update plan" {
		t.Fatalf("expected English label for update_steps, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindSearch, "grep_search", "Run grep_search", map[string]any{"Query": "CodeLiveTurnView"}); got != "CodeLiveTurnView" {
		t.Fatalf("expected search query detail, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindOther, "mcp__linear__create_issue", "Run mcp__linear__create_issue", nil); got != "linear · create issue" {
		t.Fatalf("expected cleaned MCP label, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindOther, "mcp_morph-plugins_morph_thread_list", "Run mcp_morph-plugins_morph_thread_list", nil); got != "Morph · Thread list" {
		t.Fatalf("expected clean morph-plugins label without raw mcp prefix, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindOther, "mcp_morph-plugins_4b66f8a4_github_list_pull_requests", "Run mcp_morph-plugins_4b66f8a4_github_list_pull_requests", map[string]any{"repo": "anymorph-ai/morph"}); got != "GitHub · List pull requests · anymorph-ai/morph" {
		t.Fatalf("expected clean hashed morph-plugins label, got %q", got)
	}
	// Unwraps morph_plugin_call dispatcher to show the actual target plugin & tool.
	if got := humanizeAgyTitle(model.ToolKindOther, "mcp_morph-plugins_4b66f8a4_morph_plugin_call", "", map[string]any{
		"name":      "querying_read_social",
		"arguments": map[string]any{"url": "https://x.com/anymorph/1"},
	}); got != "querying.ai · Read social · https://x.com/anymorph/1" {
		t.Fatalf("expected unwrapped morph_plugin_call label, got %q", got)
	}
	if got := humanizeAgyTitle(model.ToolKindOther, "mcp_morph-plugins_4b66f8a4_morph_plugin_call", "", map[string]any{
		"provider":  "querying",
		"tool":      "web_search",
		"arguments": map[string]any{"query": "anymorph geo"},
	}); got != "anymorph geo" {
		t.Fatalf("expected unwrapped provider+tool web search query, got %q", got)
	}
	if label, kind, provider := describeMorphPluginTool("gmail_search", map[string]any{"query": "in:drafts"}); label != "Gmail · Search · in:drafts" || kind != model.ToolKindSearch || provider != "gmail" {
		t.Fatalf("expected Gmail provider and label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("gmail_list_drafts", nil); label != "Gmail · List drafts" || kind != model.ToolKindRead || provider != "gmail" {
		t.Fatalf("expected Gmail list drafts label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("gmail_send_message", map[string]any{"to": "kim@customer.co.kr", "subject": "견적서 송부"}); label != "Gmail · Send email · 견적서 송부" || kind != model.ToolKindEdit || provider != "gmail" {
		t.Fatalf("expected Gmail send email label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("gmail_send_draft", map[string]any{"draft_id": "r-123"}); label != "Gmail · Send draft · r-123" || kind != model.ToolKindEdit || provider != "gmail" {
		t.Fatalf("expected Gmail send draft label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("gmail_update_draft", map[string]any{"draft_id": "r-123", "subject": "제목 수정"}); label != "Gmail · Update draft · 제목 수정" || kind != model.ToolKindEdit || provider != "gmail" {
		t.Fatalf("expected Gmail update draft label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("calendar_list_events", nil); label != "Calendar · List events" || kind != model.ToolKindOther || provider != "google_calendar" {
		t.Fatalf("expected Calendar provider and label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("team_read_attachment", map[string]any{"filename": "견적서.pdf"}); label != "Morph Team · Read attachment · 견적서.pdf" || kind != model.ToolKindRead || provider != "morph" {
		t.Fatalf("expected team_read_attachment label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("slack_read_file", map[string]any{"file_id": "F123"}); label != "Slack · Read file · F123" || kind != model.ToolKindRead || provider != "slack" {
		t.Fatalf("expected slack_read_file label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
	if label, kind, provider := describeMorphPluginTool("slack_upload_file", map[string]any{"filename": "spec.pdf"}); label != "Slack · Upload file · spec.pdf" || kind != model.ToolKindEdit || provider != "slack" {
		t.Fatalf("expected slack_upload_file label, got label=%q kind=%q provider=%q", label, kind, provider)
	}
}

func TestCodexCommandKindReadsParsedActions(t *testing.T) {
	read := []any{map[string]any{"type": "read", "name": "server.go", "path": "/repo/server.go", "command": "sed -n 1,80p server.go"}}
	if kind, path := codexCommandKind(read); kind != model.ToolKindRead || path != "/repo/server.go" {
		t.Fatalf("expected a read of server.go, got %q %q", kind, path)
	}
	search := []any{map[string]any{"type": "search", "query": "TODO"}, map[string]any{"type": "read", "path": "a.go"}}
	if kind, _ := codexCommandKind(search); kind != model.ToolKindSearch {
		t.Fatalf("expected a search, got %q", kind)
	}
	mixed := []any{map[string]any{"type": "read", "path": "a.go"}, map[string]any{"type": "unknown", "command": "go test ./..."}}
	if kind, path := codexCommandKind(mixed); kind != model.ToolKindExecute || path != "" {
		t.Fatalf("expected a command run, got %q %q", kind, path)
	}
	if kind, _ := codexCommandKind(nil); kind != model.ToolKindExecute {
		t.Fatalf("expected a command run without parsed actions, got %q", kind)
	}
}
