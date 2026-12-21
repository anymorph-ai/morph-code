package server

import (
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A request's context references are trimmed, deduped by kind and id, capped, and stripped of unsafe values.
func TestSanitizeReferences(t *testing.T) {
	long := strings.Repeat("가", model.MaxContextReferenceRunes+50)
	in := []model.ContextReference{
		{Kind: " Thread ", ID: " thr-1 ", Label: long, Title: long},
		{Kind: "thread", ID: "thr-1", Label: "duplicate"},
		{Kind: "issue", ID: "ENG-1"},
		{Kind: "thread", ID: "  "},
		{Kind: "pr", Number: 42, URL: "javascript:alert(1)", Title: "Fix login"},
		{Kind: "pr", ID: "7", Number: 7, URL: "https://github.com/acme/demo/pull/7"},
		{Kind: "project", ID: "proj-1", Number: 9, URL: "file:///etc/passwd"},
	}
	got := model.SanitizeReferences(in)
	want := []model.ContextReference{
		{Kind: "thread", ID: "thr-1", Label: string([]rune(long)[:model.MaxContextReferenceRunes]), Title: string([]rune(long)[:model.MaxContextReferenceRunes])},
		{Kind: "pr", ID: "42", Number: 42, Title: "Fix login"},
		{Kind: "pr", ID: "7", Number: 7, URL: "https://github.com/acme/demo/pull/7"},
		{Kind: "project", ID: "proj-1"},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("sanitized references:\nwant %+v\ngot  %+v", want, got)
	}
	if n := len([]rune(got[0].Label)); n != model.MaxContextReferenceRunes {
		t.Fatalf("label must be cut to %d runes, got %d", model.MaxContextReferenceRunes, n)
	}
	if again := model.SanitizeReferences(got); !slices.Equal(again, got) {
		t.Fatalf("sanitizing twice must change nothing:\nfirst  %+v\nsecond %+v", got, again)
	}

	var many []model.ContextReference
	for i := range model.MaxContextReferences + 8 {
		many = append(many, model.ContextReference{Kind: "model", ID: "m-" + strconv.Itoa(i)})
	}
	capped := model.SanitizeReferences(many)
	if len(capped) != model.MaxContextReferences || capped[len(capped)-1].ID != "m-"+strconv.Itoa(model.MaxContextReferences-1) {
		t.Fatalf("expected the first %d references, got %d: %+v", model.MaxContextReferences, len(capped), capped)
	}

	if out := model.SanitizeReferences([]model.ContextReference{{Kind: "issue", ID: "x"}, {Kind: "pr"}}); out != nil {
		t.Fatalf("nothing usable must sanitize to nil, got %+v", out)
	}
}

// Thread and project references keep only the member's own records, with title, branch and path read from the
// store; another member's ids are dropped so their metadata never reaches the prompt.
func TestResolvePromptReferencesCrossMemberIsolation(t *testing.T) {
	h := newExtHarness(t)
	projA := h.project("aaron", t.TempDir())
	projB := h.project("jenny", t.TempDir())
	thA, err := h.st.CreateThread(model.Thread{ProjectID: projA.ID, MemberID: "aaron", Title: "Refactor auth", Branch: "feat/auth"})
	if err != nil {
		t.Fatal(err)
	}
	thB, err := h.st.CreateThread(model.Thread{ProjectID: projB.ID, MemberID: "jenny", Title: "Jenny secret plan", Branch: "jenny/secret"})
	if err != nil {
		t.Fatal(err)
	}
	thA, _ = h.st.GetThread(thA.ID)
	projA, _ = h.st.GetProject(projA.ID)

	got := h.srv.resolvePromptReferences("aaron", []model.ContextReference{
		{Kind: "thread", ID: thA.ID, Label: "spoofed", Title: "spoofed", Branch: "spoofed", WorkspacePath: "/spoofed"},
		{Kind: "thread", ID: thB.ID, Label: "guess"},
		{Kind: "project", ID: projA.ID, Label: "spoofed", WorkspacePath: "/spoofed"},
		{Kind: "project", ID: projB.ID, Label: "guess"},
		{Kind: "thread", ID: "thr-missing"},
		{Kind: "pr", Number: 5, Title: "Fix login"},
	})
	want := []model.ContextReference{
		{Kind: "thread", ID: thA.ID, Label: thA.Title, Title: thA.Title, Branch: thA.Branch},
		{Kind: "project", ID: projA.ID, Label: projA.Name, Title: projA.Name, WorkspacePath: projA.WorkspacePath},
		{Kind: "pr", ID: "5", Number: 5, Title: "Fix login"},
	}
	if !slices.Equal(got, want) {
		t.Fatalf("resolved references:\nwant %+v\ngot  %+v", want, got)
	}
	if thA.Title == "spoofed" || thA.Branch == "spoofed" || projA.WorkspacePath == "/spoofed" {
		t.Fatalf("store values must not be the spoofed ones: %+v %+v", thA, projA)
	}

	raw, _ := json.Marshal(got)
	for _, leak := range []string{thB.ID, projB.ID, "Jenny secret plan", "jenny/secret", projB.WorkspacePath, "spoofed"} {
		if strings.Contains(string(raw), leak) {
			t.Fatalf("resolved references leak %q: %s", leak, raw)
		}
	}
	if out := h.srv.resolvePromptReferences("jenny", []model.ContextReference{{Kind: "thread", ID: thA.ID}, {Kind: "project", ID: projA.ID}}); out != nil {
		t.Fatalf("aaron's records must not resolve for jenny: %+v", out)
	}
}

// A request's references are stored on the user message apart from its text, and reach the agent as a
// [Referenced context] block in front of the prompt.
func TestSendMessageWithReferencesStoresOnMessageAndFormatsPrompt(t *testing.T) {
	agent := newTurnScript()
	c := newControlServer(t, agent)

	var health struct {
		Capabilities []string `json:"capabilities"`
	}
	c.must(http.StatusOK, "GET", "/health", nil, &health)
	if !slices.Contains(health.Capabilities, "references") {
		t.Fatalf("health must advertise references: %v", health.Capabilities)
	}

	var out struct{ UserMessage model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{
		"prompt":     "fix the bug",
		"background": true,
		"references": []map[string]any{
			{"kind": "thread", "id": c.threadID, "label": "spoofed label"},
			{"kind": "thread", "id": "thr-missing", "label": "ghost"},
			{"kind": "pr", "number": 42, "title": "Fix login", "url": "https://github.com/acme/demo/pull/42"},
			{"kind": "model", "id": "agy/gemini-4-neon-high", "modelId": "agy/gemini-4-neon-high"},
		},
	}, &out)

	msg := out.UserMessage
	if msg.Content != "fix the bug" {
		t.Fatalf("the stored text must stay as typed, got %q", msg.Content)
	}
	if len(msg.References) != 3 {
		t.Fatalf("expected the thread, PR and model references, got %+v", msg.References)
	}
	if ref := msg.References[0]; ref.Kind != model.RefKindThread || ref.ID != c.threadID || ref.Label == "spoofed label" {
		t.Fatalf("the thread reference must come from the store, got %+v", ref)
	}
	if ref := msg.References[1]; ref.Kind != model.RefKindPR || ref.ID != "42" || ref.Number != 42 {
		t.Fatalf("unexpected PR reference: %+v", ref)
	}

	prompt := agent.call(t, 1).Prompt
	for _, want := range []string{
		"[Referenced context]\n",
		`thread_id="` + c.threadID + `"`,
		`- Pull Request #42: "Fix login" (https://github.com/acme/demo/pull/42)`,
		"- Referenced model: agy/gemini-4-neon-high",
		"\n\nfix the bug",
	} {
		if !strings.Contains(prompt, want) {
			t.Fatalf("agent prompt must contain %q, got %q", want, prompt)
		}
	}
	if strings.Contains(prompt, "thr-missing") || strings.Contains(prompt, "spoofed label") {
		t.Fatalf("dropped or spoofed values reached the agent: %q", prompt)
	}

	var stored *model.Message
	for _, m := range c.messages() {
		if m.Role == "user" {
			stored = &m
			break
		}
	}
	if stored == nil || stored.Content != "fix the bug" || !slices.Equal(stored.References, msg.References) {
		t.Fatalf("the stored user message must keep the references apart from its text, got %+v", stored)
	}
}

// The #PR picker lists the project's pull requests for its owner and answers 404 to another member.
func TestGitPRListRouteScope(t *testing.T) {
	ghDir := t.TempDir()
	writeFileIn(t, filepath.Join(ghDir, "gh"), "#!/bin/sh\n"+
		"case \"$1 $2\" in\n"+
		"\"pr list\") echo '[{\"number\":7,\"title\":\"feat: refs\",\"state\":\"OPEN\",\"url\":\"https://github.com/acme/demo/pull/7\",\"headRefName\":\"feat/refs\",\"baseRefName\":\"main\",\"author\":{\"login\":\"aaron\"},\"updatedAt\":\"2026-12-01T00:00:00Z\",\"isDraft\":false}]' ;;\n"+
		"esac\n")
	if err := os.Chmod(filepath.Join(ghDir, "gh"), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", ghDir+string(os.PathListSeparator)+os.Getenv("PATH"))

	h := newExtHarness(t)
	proj := h.project("aaron", clonedRepo(t))
	path := "/v1/code/projects/" + proj.ID + "/git/prs"

	out := h.mustCall(http.StatusOK, "GET", path, nil)
	if out["available"] != true {
		t.Fatalf("expected gh available: %+v", out)
	}
	prs, ok := out["prs"].([]any)
	if !ok || len(prs) != 1 {
		t.Fatalf("expected one pull request: %+v", out)
	}

	if status, _, raw := h.call("jenny", "GET", path, nil); status != http.StatusNotFound {
		t.Fatalf("another member must get 404, got %d %s", status, raw)
	}
}
