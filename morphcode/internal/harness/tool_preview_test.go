package harness

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestExtractToolPreviewWebSearchMarkdownAndBounds(t *testing.T) {
	var b strings.Builder
	b.WriteString("Web search for \"morph\" (lite, source exa): 12 results\n")
	for i := 1; i <= 12; i++ {
		fmt.Fprintf(&b, "\n## %d. Result Title %d\nURL: https://example.com/item/%d\nSite: example.com\nPublished: 2026-12-01\nScore: 0.90\n\nSnippet: %s\n",
			i, i, i, strings.Repeat("word ", 120))
	}
	got := extractToolPreview("mcp__morph-web__web_search", "", nil, b.String(), "ok")
	if len(got) != 10 {
		t.Fatalf("expected 10 preview items max, got %d", len(got))
	}
	if got[0].Title != "Result Title 1" || got[0].URL != "https://example.com/item/1" {
		t.Fatalf("unexpected first item: %+v", got[0])
	}
	if strings.HasPrefix(got[0].Text, "Snippet:") {
		t.Fatalf("expected Snippet prefix stripped, got %q", got[0].Text)
	}
	totalBody := 0
	for _, it := range got {
		totalBody += len([]rune(it.Text))
	}
	if totalBody > toolPreviewMaxTotalBodyChars {
		t.Fatalf("total preview body %d exceeded %d", totalBody, toolPreviewMaxTotalBodyChars)
	}
}

func TestExtractToolPreviewWebScrapeMarkdownAndJSON(t *testing.T) {
	md := "# Pricing Guide\nURL: https://querying.ai/pricing\nSite: querying.ai\n\n" + strings.Repeat("Plan details. ", 300)
	got := extractToolPreview("mcp_morph-web_web_scrape", "Run mcp_morph-web_web_scrape", nil, md, "ok")
	if len(got) != 1 {
		t.Fatalf("expected 1 item, got %d", len(got))
	}
	if got[0].Title != "Pricing Guide" || got[0].URL != "https://querying.ai/pricing" {
		t.Fatalf("unexpected item: %+v", got[0])
	}
	if len([]rune(got[0].Text)) == 0 || len([]rune(got[0].Text)) > toolPreviewMaxTotalBodyChars {
		t.Fatalf("unexpected text length: %d", len([]rune(got[0].Text)))
	}

	rawJSON := `{"url":"https://querying.ai/docs","title":"Docs","markdown":"Intro paragraph\nSecond line"}`
	gotJSON := extractToolPreview("mcp__morph-plugins__querying_web_scrape", "", nil, rawJSON, "ok")
	if len(gotJSON) != 1 || gotJSON[0].Title != "Docs" || gotJSON[0].URL != "https://querying.ai/docs" || !strings.Contains(gotJSON[0].Text, "Intro paragraph") {
		t.Fatalf("unexpected JSON scrape preview: %+v", gotJSON)
	}
}

func TestExtractToolPreviewCodeToolsMarkdownAndJSON(t *testing.T) {
	codeSearchMD := "Code search for \"Router\" (source: index): 1 hits\n\n## 1. github:honojs/hono — src/router.ts:10-25\nfunction Router · typescript · MIT\nPermalink: https://github.com/honojs/hono/blob/main/src/router.ts#L10-L25\ncontextToken: secret-opaque-token\n\n```typescript\nexport function Router() {}\n```\n"
	got := extractToolPreview("mcp__morph-code__code_search", "", nil, codeSearchMD, "ok")
	if len(got) != 1 {
		t.Fatalf("expected 1 code search item, got %d", len(got))
	}
	if got[0].URL != "https://github.com/honojs/hono/blob/main/src/router.ts#L10-L25" {
		t.Fatalf("expected permalink URL, got %+v", got[0])
	}
	if strings.Contains(got[0].Text, "secret-opaque-token") {
		t.Fatalf("contextToken must not leak into preview text: %q", got[0].Text)
	}

	codeContextMD := "# github:honojs/hono — src/router.ts:10-20\nsha abc · MIT\nPermalink: https://github.com/honojs/hono/blob/main/src/router.ts#L10-L20\n\n```\nconst x = 1\n```\n"
	gotCtx := extractToolPreview("mcp__morph-code__code_context", "", nil, codeContextMD, "ok")
	if len(gotCtx) != 1 || gotCtx[0].URL != "https://github.com/honojs/hono/blob/main/src/router.ts#L10-L20" || !strings.Contains(gotCtx[0].Text, "const x = 1") {
		t.Fatalf("unexpected code_context preview: %+v", gotCtx)
	}

	codeDocsJSON := `{"docs":[{"title":"Routing","repoId":"honojs/hono","sourceUrl":"https://hono.dev/docs/api/routing","markdown":"App routing guide"}]}`
	gotDocs := extractToolPreview("mcp__morph-plugins__querying_code_docs", "", nil, codeDocsJSON, "ok")
	if len(gotDocs) != 1 || gotDocs[0].Title != "Routing" || gotDocs[0].URL != "https://hono.dev/docs/api/routing" {
		t.Fatalf("unexpected code_docs JSON preview: %+v", gotDocs)
	}
}

func TestPreviewSourceLinks(t *testing.T) {
	mail := parseGmailSearchPreview(`{"results":[{"subject":"Test","thread_id":"a1b2","account":"a+b@example.com"}]}`)
	if len(mail) != 1 || mail[0].URL != "https://mail.google.com/mail/?authuser=a%2Bb%40example.com#all/a1b2" {
		t.Fatalf("unexpected Gmail link: %+v", mail)
	}
	slack := parseTeamMessagesPreview(`{"room":{"id":"p:slack:acct:C12345"},"messages":[{"author":"Test","externalId":"1797423423.554689"}]}`)
	if len(slack) != 1 || slack[0].URL != "https://slack.com/archives/C12345/p1797423423554689" {
		t.Fatalf("unexpected Slack link: %+v", slack)
	}
	if slackSource("p:gmail:acct:C12345", "1797423423.554689") != "" || slackSource("#engineering", "1797423423.554689") != "" {
		t.Fatal("cannot infer a Slack link without a channel ID")
	}
}
func TestExtractToolPreviewSpaceGmailSlackTeam(t *testing.T) {
	// Space search
	spaceSearchJSON := `{"orgId":"org-1","documents":[{"title":"Strategy","path":"Core/Strategy.md","url":"morph://space/Core/Strategy.md","excerpt":"Quarterly priorities"}]}`
	got := extractToolPreview("mcp__morph-plugins__space_search", "", nil, spaceSearchJSON, "ok")
	if len(got) != 1 || got[0].Title != "Strategy" || got[0].URL != "morph://space/Core/Strategy.md" || got[0].Text != "Quarterly priorities" {
		t.Fatalf("unexpected space_search preview: %+v", got)
	}

	// Space read via morph_plugin_call
	spaceReadJSON := `{"orgId":"org-1","title":"Release","path":"Engineering/Release.md","url":"morph://space/Engineering/Release.md","body":"Step 1: Run tests\nStep 2: Merge","revision":"rev-9"}`
	gotRead := extractToolPreview("mcp__morph-plugins__morph_plugin_call", "", map[string]any{
		"name":      "space_read",
		"arguments": map[string]any{"path": "Engineering/Release.md"},
	}, spaceReadJSON, "ok")
	if len(gotRead) != 1 || gotRead[0].URL != "morph://space/Engineering/Release.md" || !strings.Contains(gotRead[0].Text, "Step 1: Run tests") {
		t.Fatalf("unexpected space_read preview: %+v", gotRead)
	}

	// Gmail search & read thread
	gmailSearchJSON := `{"results":[{"subject":"Q4 Invoice","from":"billing@vendor.com","snippet":"Attached is the Q4 invoice"}]}`
	gotGmail := extractToolPreview("mcp__morph-plugins__gmail_search", "", nil, gmailSearchJSON, "ok")
	if len(gotGmail) != 1 || gotGmail[0].Title != "Q4 Invoice" || !strings.Contains(gotGmail[0].Text, "billing@vendor.com") {
		t.Fatalf("unexpected gmail_search preview: %+v", gotGmail)
	}

	gmailThreadJSON := `{"subject":"Contract","messages":[{"from":"alice@co.com","body":"Looks good to me."}]}`
	gotGmailThread := extractToolPreview("mcp__morph-plugins__gmail_read_thread", "", nil, gmailThreadJSON, "ok")
	if len(gotGmailThread) != 1 || gotGmailThread[0].Title != "Contract" || !strings.Contains(gotGmailThread[0].Text, "Looks good to me.") {
		t.Fatalf("unexpected gmail_read_thread preview: %+v", gotGmailThread)
	}

	// Slack read conversation
	slackJSON := `{"channel":"#eng","messages":[{"user":"Alice","text":"Deployed v2"},{"user":"Bob","text":"Verified"}]}`
	gotSlack := extractToolPreview("mcp__morph-plugins__slack_read_conversation", "", nil, slackJSON, "ok")
	if len(gotSlack) != 2 || gotSlack[0].Title != "Alice" || gotSlack[1].Text != "Verified" {
		t.Fatalf("unexpected slack preview: %+v", gotSlack)
	}

	// Team search & read messages
	teamSearchJSON := `{"count":1,"hits":[{"roomTitle":"#product","authorName":"Aaron","text":"Ship ENG-8237"}]}`
	gotTeamSearch := extractToolPreview("mcp__morph-plugins__team_search", "", nil, teamSearchJSON, "ok")
	if len(gotTeamSearch) != 1 || !strings.Contains(gotTeamSearch[0].Title, "#product") || gotTeamSearch[0].Text != "Ship ENG-8237" {
		t.Fatalf("unexpected team_search preview: %+v", gotTeamSearch)
	}

	teamReadJSON := `{"room":{"title":"#general"},"messages":[{"author":"Jun","text":"All green"}]}`
	gotTeamRead := extractToolPreview("mcp__morph-plugins__team_read_messages", "", nil, teamReadJSON, "ok")
	if len(gotTeamRead) != 1 || gotTeamRead[0].Title != "Jun" || gotTeamRead[0].Text != "All green" {
		t.Fatalf("unexpected team_read_messages preview: %+v", gotTeamRead)
	}
}

func TestExtractToolPreviewSafetyAndURLAllowlist(t *testing.T) {
	// Rejects non-http(s)/morph://space/ URLs and credentials in URLs.
	raw := `{"results":[
		{"title":"Bad JS","url":"javascript:alert(1)","text":"x"},
		{"title":"Bad File","url":"file:///etc/passwd","text":"x"},
		{"title":"Bad Op","url":"op://vault/item/secret","text":"x"},
		{"title":"Bad Creds","url":"https://user:pass@example.com/secret","text":"x"},
		{"title":"Good HTTP","url":"https://example.com/ok","text":"ok"},
		{"title":"Good Space","url":"morph://space/Core/Guide.md","text":"guide"}
	]}`
	got := extractToolPreview("mcp__morph-plugins__querying_web_search", "", nil, raw, "ok")
	if len(got) != 6 {
		t.Fatalf("expected 6 items (with disallowed URLs stripped, not crashing), got %d", len(got))
	}
	for i := 0; i < 4; i++ {
		if got[i].URL != "" {
			t.Fatalf("expected unsafe URL stripped for item %d (%s), got %q", i, got[i].Title, got[i].URL)
		}
	}
	if got[4].URL != "https://example.com/ok" || got[5].URL != "morph://space/Core/Guide.md" {
		t.Fatalf("expected valid URLs preserved, got %q and %q", got[4].URL, got[5].URL)
	}

	// Failed/running tool calls produce no preview.
	if p := extractToolPreview("mcp__morph-plugins__querying_web_search", "", nil, raw, "error"); len(p) != 0 {
		t.Fatalf("expected nil preview on error status, got %+v", p)
	}
	if p := extractToolPreview("mcp__morph-plugins__querying_web_search", "", nil, raw, "running"); len(p) != 0 {
		t.Fatalf("expected nil preview on running status, got %+v", p)
	}

	// Privileged or unrelated tools produce no preview.
	if p := extractToolPreview("mcp__morph-plugins__onepassword_get_item_fields", "", nil, `{"results":[{"title":"API Key","url":"https://example.com","text":"secret"}]}`, "ok"); len(p) != 0 {
		t.Fatalf("expected nil preview for 1password tool, got %+v", p)
	}
	if p := extractToolPreview("bash", "", nil, `{"results":[{"title":"env","text":"SECRET=1"}]}`, "ok"); len(p) != 0 {
		t.Fatalf("expected nil preview for bash tool, got %+v", p)
	}
}

func TestTurnTimelinePreservesToolPreviewWhenTrimmingContent(t *testing.T) {
	tl := NewTurnTimeline()
	longContent := strings.Repeat("z", 5000)
	preview := []model.ToolPreviewItem{
		{Title: "Strategy", URL: "morph://space/Core/Strategy.md", Text: "Top summary"},
	}
	tl.Apply(&model.StreamEvent{
		Type: "tool_call",
		Block: &model.TurnBlock{
			ID:          "blk-space",
			Kind:        model.BlockToolCall,
			ToolName:    "mcp__morph-plugins__space_read",
			Title:       "Space · Read · Core/Strategy.md",
			Status:      "ok",
			Content:     longContent,
			ToolPreview: preview,
		},
	})
	_, steps := tl.Finish("done")
	if len(steps) != 1 {
		t.Fatalf("expected 1 step, got %d", len(steps))
	}
	if len(steps[0].Content) != storedContentTailChars {
		t.Fatalf("expected content trimmed to %d, got %d", storedContentTailChars, len(steps[0].Content))
	}
	if len(steps[0].ToolPreview) != 1 || steps[0].ToolPreview[0].URL != "morph://space/Core/Strategy.md" {
		t.Fatalf("expected ToolPreview preserved after timeline trim, got %+v", steps[0].ToolPreview)
	}
}

func TestNativeToolMetadataPreservesProviderTitleAndAvoidsSpaceFilePath(t *testing.T) {
	ctx := context.Background()

	// Direct Space read: concise title, morph provider, NO filePath.
	title, kind, prov, fp := resolveNativeToolBlockMeta(ctx, "mcp__morph-plugins__space_read", json.RawMessage(`{"path":"Core/Strategy.md"}`), model.ToolKindOther)
	if title != "Space · Read · Core/Strategy.md" || kind != model.ToolKindRead || prov != "morph" || fp != "" {
		t.Fatalf("space_read meta = (%q, %q, %q, %q)", title, kind, prov, fp)
	}

	// Wrapped morph_plugin_call for Space read: unwrapped title, provider, NO filePath.
	title, kind, prov, fp = resolveNativeToolBlockMeta(ctx, "mcp__morph-plugins__morph_plugin_call", json.RawMessage(`{"name":"space_read","arguments":{"path":"Engineering/Release.md"}}`), model.ToolKindOther)
	if title != "Space · Read · Engineering/Release.md" || kind != model.ToolKindRead || prov != "morph" || fp != "" {
		t.Fatalf("wrapped space_read meta = (%q, %q, %q, %q)", title, kind, prov, fp)
	}

	// Wrapped morph_plugin_call for querying_web_search: concise query title & queryingai provider.
	title, kind, prov, fp = resolveNativeToolBlockMeta(ctx, "mcp__morph-plugins__morph_plugin_call", json.RawMessage(`{"name":"querying_web_search","arguments":{"query":"anymorph pricing"}}`), model.ToolKindOther)
	if title != "anymorph pricing" || kind != model.ToolKindWeb || prov != model.ToolProviderQueryingAI || fp != "" {
		t.Fatalf("wrapped querying_web_search meta = (%q, %q, %q, %q)", title, kind, prov, fp)
	}

	// Local read tool still keeps filePath.
	_, _, _, fp = resolveNativeToolBlockMeta(ctx, "read", json.RawMessage(`{"path":"main.go"}`), model.ToolKindRead)
	if fp != "main.go" {
		t.Fatalf("expected local read to keep FilePath main.go, got %q", fp)
	}
}

func TestAdaptersPopulateToolPreview(t *testing.T) {
	// 1. Codex mcpToolCall with morph_plugin_call -> space_search
	codexBlk := buildCodexItemBlock(map[string]any{
		"id":     "item-1",
		"type":   "mcpToolCall",
		"server": PluginsServerName,
		"tool":   "morph_plugin_call",
		"arguments": map[string]any{
			"name":      "space_search",
			"arguments": map[string]any{"query": "strategy"},
		},
		"result": `{"documents":[{"title":"Strategy","path":"Core/Strategy.md","url":"morph://space/Core/Strategy.md","excerpt":"Focus on enterprise"}]}`,
		"status": "completed",
	}, "ok")
	if codexBlk == nil || len(codexBlk.ToolPreview) != 1 || codexBlk.ToolPreview[0].URL != "morph://space/Core/Strategy.md" {
		t.Fatalf("expected Codex mcpToolCall ToolPreview, got %+v", codexBlk)
	}
	if codexBlk.FilePath != "" || codexBlk.ToolProvider != "morph" {
		t.Fatalf("expected Codex space_search provider=morph and empty FilePath, got prov=%q fp=%q", codexBlk.ToolProvider, codexBlk.FilePath)
	}

	// 2. Claude stream tool_use (morph_plugin_call) + tool_result
	var claudeEvs []model.StreamEvent
	st := &claudeStream{
		req:        TurnRequest{ThreadID: "th-cl"},
		emit:       func(ev model.StreamEvent) { claudeEvs = append(claudeEvs, ev) },
		toolBlocks: make(map[string]*model.TurnBlock),
	}
	st.handle(map[string]any{
		"type": "assistant",
		"message": map[string]any{
			"content": []any{
				map[string]any{
					"type": "tool_use",
					"id":   "tu-1",
					"name": "mcp__morph-plugins__morph_plugin_call",
					"input": map[string]any{
						"name":      "gmail_search",
						"arguments": map[string]any{"query": "invoice"},
					},
				},
			},
		},
	})
	st.handle(map[string]any{
		"type": "user",
		"message": map[string]any{
			"content": []any{
				map[string]any{
					"type":        "tool_result",
					"tool_use_id": "tu-1",
					"content":     `{"results":[{"subject":"Invoice #42","from":"ar@acme.com","snippet":"Due Friday"}]}`,
				},
			},
		},
	})
	if len(claudeEvs) < 2 {
		t.Fatalf("expected at least 2 Claude events, got %d", len(claudeEvs))
	}
	lastCl := claudeEvs[len(claudeEvs)-1].Block
	if lastCl == nil || len(lastCl.ToolPreview) != 1 || lastCl.ToolPreview[0].Title != "Invoice #42" {
		t.Fatalf("expected Claude ToolPreview on morph_plugin_call result, got %+v", lastCl)
	}

	// 3. Native helper builds TurnBlock with ToolPreview and no Space FilePath
	tc := agent.ContentBlock{
		Type:      agent.BlockToolCall,
		ID:        "nat-1",
		Name:      "mcp__morph-plugins__space_read",
		Arguments: json.RawMessage(`{"path":"Core/Strategy.md"}`),
	}
	out := agent.ToolOutput{
		Blocks: []agent.ContentBlock{{
			Type: agent.BlockText,
			Text: `{"title":"Strategy","path":"Core/Strategy.md","url":"morph://space/Core/Strategy.md","body":"Win the market."}`,
		}},
	}
	title, kind, prov, fp := resolveNativeToolBlockMeta(context.Background(), tc.Name, tc.Arguments, model.ToolKindOther)
	var inputMap map[string]any
	_ = json.Unmarshal(tc.Arguments, &inputMap)
	natPreview := extractToolPreview(tc.Name, "", inputMap, out.Text(), "ok")
	if title != "Space · Read · Core/Strategy.md" || kind != model.ToolKindRead || prov != "morph" || fp != "" {
		t.Fatalf("unexpected native space metadata: %q %q %q %q", title, kind, prov, fp)
	}
	if len(natPreview) != 1 || natPreview[0].URL != "morph://space/Core/Strategy.md" {
		t.Fatalf("unexpected native space preview: %+v", natPreview)
	}

	// 4. Agy notification: tool_call (morph_plugin_call -> space_read) + tool_call_update (output only)
	var agyEvs []model.StreamEvent
	agyAdapter := &AgyACPAdapter{}
	worker := &warmAgyWorker{
		sessions: map[string]*agySessionState{
			"sess-1": {
				threadID:   "th-agy",
				emit:       func(ev model.StreamEvent) { agyEvs = append(agyEvs, ev) },
				toolBlocks: make(map[string]*model.TurnBlock),
			},
		},
	}
	agyAdapter.handleAgyNotification(worker, "session/update", json.RawMessage(`{
		"sessionId": "sess-1",
		"update": {
			"sessionUpdate": "tool_call",
			"toolCallId": "agy-1",
			"name": "mcp_morph-plugins_4b66f8a4_morph_plugin_call",
			"status": "in_progress",
			"rawInput": {"name": "space_read", "arguments": {"path": "Core/Strategy.md"}}
		}
	}`))
	agyAdapter.handleAgyNotification(worker, "session/update", json.RawMessage(`{
		"sessionId": "sess-1",
		"update": {
			"sessionUpdate": "tool_call_update",
			"toolCallId": "agy-1",
			"status": "completed",
			"rawOutput": "{\"title\":\"Strategy\",\"path\":\"Core/Strategy.md\",\"url\":\"morph://space/Core/Strategy.md\",\"body\":\"Focus on reliability.\"}"
		}
	}`))
	if len(agyEvs) < 2 {
		t.Fatalf("expected at least 2 Agy events, got %d", len(agyEvs))
	}
	lastAgy := agyEvs[len(agyEvs)-1].Block
	if lastAgy == nil || lastAgy.FilePath != "" || lastAgy.ToolProvider != "morph" {
		t.Fatalf("expected Agy space_read provider=morph and empty FilePath, got %+v", lastAgy)
	}
	if len(lastAgy.ToolPreview) != 1 || lastAgy.ToolPreview[0].URL != "morph://space/Core/Strategy.md" || lastAgy.ToolPreview[0].Text != "Focus on reliability." {
		t.Fatalf("expected Agy ToolPreview preserved across tool_call_update, got %+v", lastAgy.ToolPreview)
	}
}
