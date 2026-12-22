package model

import (
	"net/url"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestRedactHandoffSecretsRedactsKnownSecretFormats(t *testing.T) {
	secrets := map[string]string{
		"pem":         "-----BEGIN RSA PRIVATE KEY-----\nMIIEfakefakefakefake\nabcdef\n-----END RSA PRIVATE KEY-----",
		"bearer":      "Authorization: Bearer abcdefghijklmnopqrstuvwxyz012345",
		"bare bearer": "use bearer ZYXWVUTSRQPONMLKJIHGFEDCBA9876 now",
		"openai":      "sk-abcdefghijklmnopqrstuvwxyz0123",
		"anthropic":   "sk-ant-api03-abcdefghijklmnop",
		"github":      "ghp_abcdefghijklmnopqrstuvwxyz0123",
		"github pat":  "github_pat_11ABCDEFG0abcdefghijklmnop",
		"linear":      "lin_api_abcdefghijklmnopqrst",
		"slack":       "xoxb-1234567890-abcdefghijkl",
		"google":      "AIza" + strings.Repeat("A", 35),
		"aws":         "AKIA" + strings.Repeat("B", 16),
		"morph sess":  "morph_sess_v1.payloadPart.signaturePart",
		"vt":          "vt_abcdefghijklmnopqrst",
	}
	for name, secret := range secrets {
		out := RedactHandoffSecrets("before " + secret + " after")
		if !strings.Contains(out, redactedMarker) {
			t.Fatalf("%s: expected redaction, got %q", name, out)
		}
		if strings.Contains(out, secret) {
			t.Fatalf("%s: secret leaked: %q", name, out)
		}
		if !strings.HasPrefix(out, "before ") || !strings.HasSuffix(out, " after") {
			t.Fatalf("%s: surrounding text must survive: %q", name, out)
		}
	}

	kv := RedactHandoffSecrets("password=hunter2hunter api_key: \"abcdef123456\"")
	if strings.Contains(kv, "hunter2hunter") || strings.Contains(kv, "abcdef123456") {
		t.Fatalf("password/api_key values must be redacted: %q", kv)
	}
	if !strings.Contains(kv, "password="+redactedMarker) || !strings.Contains(kv, "api_key: \""+redactedMarker+"\"") {
		t.Fatalf("keys must be kept with redacted values: %q", kv)
	}
}

func TestRedactHandoffSecretsKeepsSecretPointers(t *testing.T) {
	in := "password=op://vault/item/field api_key=${OPENAI_API_KEY} see op://vault/item/field and ${ENV_VAR}"
	if out := RedactHandoffSecrets(in); out != in {
		t.Fatalf("secret references must be preserved:\n got %q\nwant %q", out, in)
	}
	if RedactHandoffSecrets("") != "" {
		t.Fatal("empty input stays empty")
	}
}

func TestBuildNewThreadDeepLinkPrefillsOnly(t *testing.T) {
	link := BuildNewThreadDeepLink(" proj_1 ", "Handoff: 결제", "claude-opus", "high", "worktree", "feat/x", "이어서 작업해 주세요")
	if !strings.HasPrefix(link, "morph://code/new?") {
		t.Fatalf("unexpected link %q", link)
	}
	lower := strings.ToLower(link)
	if strings.Contains(lower, "autosend") || strings.Contains(lower, "autostart") {
		t.Fatalf("deep link must never carry auto-send/start flags: %q", link)
	}
	u, err := url.Parse(link)
	if err != nil {
		t.Fatal(err)
	}
	if u.Scheme != "morph" || u.Host != "code" || u.Path != "/new" {
		t.Fatalf("unexpected link target %q", link)
	}
	q := u.Query()
	want := map[string]string{
		"project": "proj_1",
		"title":   "Handoff: 결제",
		"model":   "claude-opus",
		"effort":  "high",
		"envMode": "worktree",
		"branch":  "feat/x",
		"prompt":  "이어서 작업해 주세요",
	}
	for k, v := range want {
		if got := q.Get(k); got != v {
			t.Fatalf("%s = %q, want %q", k, got, v)
		}
	}
	if len(q) != len(want) {
		t.Fatalf("unexpected extra params: %v", q)
	}
	if empty := BuildNewThreadDeepLink("", "", "", "", "", "", ""); empty != "morph://code/new" {
		t.Fatalf("empty link = %q", empty)
	}
}

func TestBuildNewThreadDeepLinkStaysWithinLimitOnRuneBoundary(t *testing.T) {
	prompt := strings.Repeat("한글프롬프트", 1000)
	link := BuildNewThreadDeepLink("proj_1", "제목", "model", "high", "local", "main", prompt)
	if len(link) > MaxHandoffDeepLinkLen {
		t.Fatalf("link is %d bytes, max %d", len(link), MaxHandoffDeepLinkLen)
	}
	u, err := url.Parse(link)
	if err != nil {
		t.Fatal(err)
	}
	got := u.Query().Get("prompt")
	if got == "" || !utf8.ValidString(got) {
		t.Fatalf("prompt must be a non-empty valid UTF-8 prefix, got %q", got)
	}
	if !strings.HasPrefix(prompt, got) {
		t.Fatal("prompt must be a prefix of the original")
	}
	if u.Query().Get("project") != "proj_1" || u.Query().Get("branch") != "main" {
		t.Fatalf("other fields must survive trimming: %v", u.Query())
	}
}

func TestFormatHandoffMarkdownIncludesSections(t *testing.T) {
	md := FormatHandoffMarkdown(PortableHandoff{
		SourceTitle:       "결제 리팩터",
		SourceProjectName: "morph",
		SourceBranch:      "feat/pay",
		SourceModel:       "claude-opus",
		GoalText:          "결제 흐름 정리",
		GoalStatus:        "active",
		Note:              "token sk-abcdefghijklmnopqrstuvwxyz0123 is in env",
		ChangedFiles:      []string{"a.go", " ", "b/c.swift"},
		RecentMessages: []HandoffMessage{
			{Role: "user", Text: "please continue"},
			{Role: "assistant", Text: "done with step 1"},
			{Role: "assistant", Text: "   "},
		},
	})
	for _, want := range []string{
		"# Handoff: 결제 리팩터",
		"- **Project:** morph",
		"- **Branch:** feat/pay",
		"- **Model:** claude-opus",
		"- **Goal:** 결제 흐름 정리",
		"- **Goal status:** active",
		"## Note",
		"## Changed files",
		"- `a.go`",
		"- `b/c.swift`",
		"## Recent conversation",
		"**user:**\n\nplease continue",
		"**assistant:**\n\ndone with step 1",
	} {
		if !strings.Contains(md, want) {
			t.Fatalf("markdown missing %q:\n%s", want, md)
		}
	}
	if strings.Contains(md, "sk-abcdefghijklmnopqrstuvwxyz0123") {
		t.Fatalf("markdown must be redacted:\n%s", md)
	}
}

func TestFormatHandoffMarkdownClipsOnUTF8Boundary(t *testing.T) {
	var msgs []HandoffMessage
	for i := 0; i < 20; i++ {
		msgs = append(msgs, HandoffMessage{Role: "user", Text: strings.Repeat("가", 3000)})
	}
	md := FormatHandoffMarkdown(PortableHandoff{SourceTitle: "큰 스레드", Note: strings.Repeat("나", 5000), RecentMessages: msgs})
	if len(md) > MaxHandoffMarkdownBytes {
		t.Fatalf("markdown is %d bytes, max %d", len(md), MaxHandoffMarkdownBytes)
	}
	if !utf8.ValidString(md) {
		t.Fatal("markdown must be cut on a UTF-8 boundary")
	}
	if !strings.HasPrefix(md, "# Handoff: 큰 스레드") {
		t.Fatalf("unexpected head %q", md[:40])
	}
}
