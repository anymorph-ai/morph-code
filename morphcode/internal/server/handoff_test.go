package server

import (
	"net/http"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const handoffTestSecret = "sk-abcdefghijklmnopqrstuvwxyz0123"

func TestHandoffExportReturnsRedactedBundle(t *testing.T) {
	h := newExtHarness(t)
	if h.srv.opts.LocalOnly {
		t.Fatal("handoff isolation tests must run against a shared (non-LocalOnly) server")
	}
	proj := h.project("aaron", t.TempDir())
	th, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "결제 리팩터", Model: "claude-opus", Branch: "feat/pay"})
	if err != nil {
		t.Fatal(err)
	}
	for _, m := range []model.Message{
		{ThreadID: th.ID, Role: "user", Content: "use key " + handoffTestSecret + " to continue"},
		{ThreadID: th.ID, Role: "assistant", Content: "step 1 done"},
	} {
		if _, err := h.st.AppendMessage(m); err != nil {
			t.Fatal(err)
		}
	}

	out := h.mustCall(http.StatusOK, "POST", "/v1/code/threads/"+th.ID+"/handoff", map[string]any{"note": "password=hunter2hunter", "maxMessages": 5})
	bundle, ok := out["handoff"].(map[string]any)
	if !ok {
		t.Fatalf("missing handoff: %v", out)
	}
	if bundle["sourceThreadId"] != th.ID || bundle["sourceProjectId"] != proj.ID || bundle["version"] != float64(model.PortableHandoffVersion) {
		t.Fatalf("unexpected metadata: %v", bundle)
	}
	link, _ := bundle["deepLinkUrl"].(string)
	if !strings.HasPrefix(link, "morph://code/new?") || len(link) > model.MaxHandoffDeepLinkLen {
		t.Fatalf("unexpected deepLinkUrl %q", link)
	}
	if lower := strings.ToLower(link); strings.Contains(lower, "autosend") || strings.Contains(lower, "autostart") {
		t.Fatalf("deep link must only prefill: %q", link)
	}
	md, _ := bundle["summaryMarkdown"].(string)
	if !strings.Contains(md, "# Handoff: 결제 리팩터") || !strings.Contains(md, "step 1 done") {
		t.Fatalf("unexpected summaryMarkdown:\n%s", md)
	}
	msgs, _ := bundle["recentMessages"].([]any)
	if len(msgs) != 2 {
		t.Fatalf("want 2 recent messages, got %v", bundle["recentMessages"])
	}
	_, _, raw := h.call("aaron", "POST", "/v1/code/threads/"+th.ID+"/handoff", map[string]any{"note": "password=hunter2hunter"})
	if strings.Contains(raw, handoffTestSecret) || strings.Contains(raw, "hunter2hunter") {
		t.Fatalf("export must not leak secrets: %s", raw)
	}
}

func TestHandoffImportCreatesIdleThreadWithRedactedPrefill(t *testing.T) {
	h := newExtHarness(t)
	proj := h.project("aaron", t.TempDir())

	out := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads/from-handoff", map[string]any{
		"projectId":       proj.ID,
		"summaryMarkdown": "# Handoff: 결제\n\ntoken " + handoffTestSecret + "\nkeep op://vault/item/field",
		"handoff":         map[string]any{"sourceTitle": "결제"},
	})
	th, ok := out["thread"].(map[string]any)
	if !ok {
		t.Fatalf("missing thread: %v", out)
	}
	if th["status"] != string(model.ThreadIdle) {
		t.Fatalf("imported thread must stay idle, got %v", th["status"])
	}
	if th["projectId"] != proj.ID || th["memberId"] != "aaron" || th["title"] != "Handoff: 결제" {
		t.Fatalf("unexpected thread %v", th)
	}
	prefill, _ := out["prefillPrompt"].(string)
	if strings.Contains(prefill, handoffTestSecret) || !strings.Contains(prefill, "[REDACTED]") || !strings.Contains(prefill, "op://vault/item/field") {
		t.Fatalf("prefillPrompt must be redacted but keep pointers: %q", prefill)
	}
	msgs := h.st.ListMessages(th["id"].(string))
	if len(msgs) != 0 {
		t.Fatalf("import must not send a turn, got %d messages", len(msgs))
	}

	if status, body, raw := h.call("aaron", "POST", "/v1/code/threads/from-handoff", map[string]any{"projectId": proj.ID, "summaryMarkdown": "   "}); status != http.StatusBadRequest || body["error"] != "empty_handoff" {
		t.Fatalf("empty handoff: %d %s", status, raw)
	}
	huge := strings.Repeat("a", model.MaxHandoffMarkdownBytes*2+1)
	if status, body, raw := h.call("aaron", "POST", "/v1/code/threads/from-handoff", map[string]any{"projectId": proj.ID, "summaryMarkdown": huge}); status != http.StatusBadRequest || body["error"] != "handoff_too_large" {
		t.Fatalf("oversized handoff: %d %.200s", status, raw)
	}
}

func TestHandoffRoutesIsolateMembers(t *testing.T) {
	h := newExtHarness(t)
	if h.srv.opts.LocalOnly {
		t.Fatal("expected a shared (non-LocalOnly) server")
	}
	proj := h.project("aaron", t.TempDir())
	th, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "private"})
	if err != nil {
		t.Fatal(err)
	}
	if status, _, raw := h.call("mallory", "POST", "/v1/code/threads/"+th.ID+"/handoff", map[string]any{}); status != http.StatusNotFound {
		t.Fatalf("another member's thread must read as missing, got %d %s", status, raw)
	}
	if status, _, raw := h.call("mallory", "POST", "/v1/code/threads/from-handoff", map[string]any{"projectId": proj.ID, "summaryMarkdown": "# Handoff"}); status != http.StatusNotFound {
		t.Fatalf("importing into another member's project must 404, got %d %s", status, raw)
	}
	for _, other := range h.st.ListThreads("mallory", proj.ID) {
		t.Fatalf("no thread may be created for another member: %+v", other)
	}
}

func TestHandoffImportPreservesAndValidatesTitleStyle(t *testing.T) {
	h := newExtHarness(t)
	proj := h.project("aaron", t.TempDir())

	out := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads/from-handoff", map[string]any{
		"projectId":       proj.ID,
		"summaryMarkdown": "# Handoff",
		"titleStyle":      "custom",
		"titleFormat":     "  keyword only  ",
	})
	th, _ := out["thread"].(map[string]any)
	if th["titleStyle"] != string(model.TitleStyleCustom) || th["titleFormat"] != "keyword only" {
		t.Fatalf("imported thread title style = %v / %v, want custom / keyword only", th["titleStyle"], th["titleFormat"])
	}

	out2 := h.mustCall(http.StatusCreated, "POST", "/v1/code/threads/from-handoff", map[string]any{
		"projectId":       proj.ID,
		"summaryMarkdown": "# Handoff",
		"titleStyle":      "bracket",
		"titleFormat":     "ignored",
	})
	th2, _ := out2["thread"].(map[string]any)
	if th2["titleStyle"] != string(model.TitleStyleBracket) || th2["titleFormat"] != nil {
		t.Fatalf("non-custom handoff must drop titleFormat, got %v / %v", th2["titleStyle"], th2["titleFormat"])
	}

	if status, body, raw := h.call("aaron", "POST", "/v1/code/threads/from-handoff", map[string]any{
		"projectId":       proj.ID,
		"summaryMarkdown": "# Handoff",
		"titleStyle":      "custom",
		"titleFormat":     "   ",
	}); status != http.StatusBadRequest || body["error"] != "custom_title_style_needs_a_format" {
		t.Fatalf("custom without format: %d %s", status, raw)
	}
	if status, body, raw := h.call("aaron", "POST", "/v1/code/threads/from-handoff", map[string]any{
		"projectId":       proj.ID,
		"summaryMarkdown": "# Handoff",
		"titleStyle":      "emoji",
	}); status != http.StatusBadRequest || body["error"] != "unknown_title_style" {
		t.Fatalf("unknown style: %d %s", status, raw)
	}
}
