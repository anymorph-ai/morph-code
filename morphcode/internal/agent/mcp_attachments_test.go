package agent

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
)

// pdfFixture is a binary PDF-like payload with bytes that are not valid UTF-8, so a text round trip would corrupt it.
var pdfFixture = append([]byte("%PDF-1.4\n%\xe2\xe3\xcf\xd3\n"), 0x00, 0xff, 0x80, 0x0a, '%', '%', 'E', 'O', 'F', '\n')

func writeAttachmentFixture(t *testing.T, dir, name string, data []byte) string {
	t.Helper()
	p := filepath.Join(dir, name)
	if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(p, data, 0o644); err != nil {
		t.Fatal(err)
	}
	return p
}

func TestResolvePluginAttachmentPathsAttachesOriginalPDFBytes(t *testing.T) {
	ws := t.TempDir()
	writeAttachmentFixture(t, ws, "uploads/견적서.pdf", pdfFixture)

	args := map[string]any{
		"to":   "kim@customer.co.kr",
		"body": "견적서를 첨부합니다.",
		"attachments": []any{
			map[string]any{"path": "uploads/견적서.pdf"},
			map[string]any{"filename": "notes.md", "content": "# 메모"},
		},
	}
	if err := resolvePluginAttachmentPaths("gmail_create_draft", args, ws); err != nil {
		t.Fatal(err)
	}
	atts := args["attachments"].([]any)
	pdf := atts[0].(map[string]any)
	if pdf["filename"] != "견적서.pdf" {
		t.Fatalf("filename should default to the path basename, got %v", pdf["filename"])
	}
	if _, ok := pdf["path"]; ok {
		t.Fatal("path must not be forwarded to the remote gateway")
	}
	got, err := base64.StdEncoding.DecodeString(pdf["content_base64"].(string))
	if err != nil || !bytes.Equal(got, pdfFixture) {
		t.Fatalf("content_base64 must carry the original PDF bytes, err=%v got=%q", err, got)
	}
	if md := atts[1].(map[string]any); md["content"] != "# 메모" || md["content_base64"] != nil {
		t.Fatalf("text attachments without path must stay untouched, got %+v", md)
	}
}

func TestResolvePluginAttachmentPathsUnwrapsMorphPluginCall(t *testing.T) {
	ws := t.TempDir()
	abs := writeAttachmentFixture(t, ws, "report.pdf", pdfFixture)

	// arguments as an object, absolute path, explicit filename kept.
	args := map[string]any{
		"name":      "gmail_create_draft",
		"arguments": map[string]any{"body": "hi", "attachments": []any{map[string]any{"path": abs, "filename": "월간보고.pdf"}}},
	}
	if err := resolvePluginAttachmentPaths("morph_plugin_call", args, "/nonexistent"); err != nil {
		t.Fatal(err)
	}
	att := args["arguments"].(map[string]any)["attachments"].([]any)[0].(map[string]any)
	if att["filename"] != "월간보고.pdf" || att["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) {
		t.Fatalf("unexpected morph_plugin_call attachment %+v", att)
	}

	// arguments and attachments both JSON-encoded strings, as some models emit them.
	args = map[string]any{
		"provider":  "google",
		"tool":      "gmail_update_draft",
		"arguments": `{"draft_id":"r1","attachments":"[{\"path\":\"report.pdf\"}]"}`,
	}
	if err := resolvePluginAttachmentPaths("morph_plugin_call", args, ws); err != nil {
		t.Fatal(err)
	}
	inner := args["arguments"].(map[string]any)
	att = inner["attachments"].([]any)[0].(map[string]any)
	if inner["draft_id"] != "r1" || att["filename"] != "report.pdf" || att["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) {
		t.Fatalf("unexpected string-encoded morph_plugin_call attachment %+v", inner)
	}
}

func TestResolvePluginAttachmentPathsRejectsUnreadableFiles(t *testing.T) {
	ws := t.TempDir()
	writeAttachmentFixture(t, ws, "empty.pdf", nil)
	if err := os.MkdirAll(filepath.Join(ws, "folder"), 0o755); err != nil {
		t.Fatal(err)
	}
	for path, want := range map[string]string{
		"missing.pdf": "no such file",
		"empty.pdf":   "is empty",
		"folder":      "not a regular file",
	} {
		args := map[string]any{"attachments": []any{map[string]any{"path": path}}}
		err := resolvePluginAttachmentPaths("gmail_create_draft", args, ws)
		if err == nil || !strings.Contains(err.Error(), want) {
			t.Fatalf("path %s: expected error containing %q, got %v", path, want, err)
		}
	}

	// Explicit content_base64 wins over path and the path is dropped instead of failing.
	args := map[string]any{"attachments": []any{map[string]any{"path": "missing.pdf", "filename": "a.pdf", "content_base64": "JVBERg=="}}}
	if err := resolvePluginAttachmentPaths("gmail_create_draft", args, ws); err != nil {
		t.Fatal(err)
	}
	att := args["attachments"].([]any)[0].(map[string]any)
	if att["content_base64"] != "JVBERg==" || att["path"] != nil {
		t.Fatalf("expected explicit bytes kept and path dropped, got %+v", att)
	}
}

func TestMorphPluginsHTTPToolSendsLocalPDFAsOriginalBytes(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	var (
		mu       sync.Mutex
		received = map[string]map[string]any{}
	)
	newServer := func(label string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var body struct {
				ID     any    `json:"id"`
				Method string `json:"method"`
				Params struct {
					Name      string         `json:"name"`
					Arguments map[string]any `json:"arguments"`
				} `json:"params"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			w.Header().Set("Content-Type", "application/json")
			result := map[string]any{"content": []map[string]any{{"type": "text", "text": "ok"}}}
			if body.Method == "tools/list" {
				result = map[string]any{"tools": []map[string]any{{
					"name":        "gmail_create_draft",
					"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
				}}}
			} else if body.Method == "tools/call" {
				mu.Lock()
				received[label] = body.Params.Arguments
				mu.Unlock()
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": body.ID, "result": result})
		}))
	}
	plugins := newServer("plugins")
	defer plugins.Close()
	custom := newServer("custom")
	defer custom.Close()

	reg := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg, map[string]MCPServerConfig{
		MorphPluginsServerName: {URL: plugins.URL + "/mcp"},
		"custom-mail":          {URL: custom.URL + "/mcp"},
	}, false)

	ws := t.TempDir()
	writeAttachmentFixture(t, ws, "견적서.pdf", pdfFixture)
	callArgs := json.RawMessage(`{"to":"kim@customer.co.kr","body":"첨부합니다","attachments":[{"path":"견적서.pdf"}]}`)
	env := ToolEnv{WorkspacePath: ws}

	_, handler, ok := reg.Get("mcp__morph-plugins__gmail_create_draft")
	if !ok {
		t.Fatal("missing morph-plugins gmail_create_draft")
	}
	if out := handler(context.Background(), env, callArgs); out.IsError {
		t.Fatalf("unexpected error: %+v", out.Blocks)
	}
	_, customHandler, ok := reg.Get("mcp__custom-mail__gmail_create_draft")
	if !ok {
		t.Fatal("missing custom gmail_create_draft")
	}
	customHandler(context.Background(), env, callArgs)

	mu.Lock()
	defer mu.Unlock()
	att := received["plugins"]["attachments"].([]any)[0].(map[string]any)
	if att["filename"] != "견적서.pdf" || att["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) || att["path"] != nil {
		t.Fatalf("morph-plugins must receive the original PDF bytes, got %+v", att)
	}
	// Other MCP servers never get local files read on their behalf.
	if other := received["custom"]["attachments"].([]any)[0].(map[string]any); other["path"] != "견적서.pdf" || other["content_base64"] != nil {
		t.Fatalf("non-plugin MCP args must be forwarded unchanged, got %+v", other)
	}

	// A missing file fails locally with a clear error instead of sending a draft without the PDF.
	out := handler(context.Background(), env, json.RawMessage(`{"body":"x","attachments":[{"path":"없음.pdf"}]}`))
	if !out.IsError || !strings.Contains(out.Blocks[0].Text, "없음.pdf") {
		t.Fatalf("expected local read error, got %+v", out)
	}
}

func TestResolvePluginAttachmentPathsInRootsHandlesAddAttachmentsAndEnforcesContainment(t *testing.T) {
	ws := t.TempDir()
	homeDir := t.TempDir()
	outside := t.TempDir()

	writeAttachmentFixture(t, ws, "quote.pdf", pdfFixture)
	writeAttachmentFixture(t, homeDir, "docs/spec.pdf", pdfFixture)
	secretFile := writeAttachmentFixture(t, outside, "secret.txt", []byte("top-secret"))
	if err := os.Symlink(secretFile, filepath.Join(ws, "escape.txt")); err != nil {
		t.Fatal(err)
	}

	// 1. add_attachments resolves workspace-relative and member-home ~/ paths inside allowedRoots.
	args := map[string]any{
		"draft_id": "r-1",
		"add_attachments": []any{
			map[string]any{"path": "quote.pdf"},
			map[string]any{"path": "~/docs/spec.pdf"},
		},
	}
	if err := ResolvePluginAttachmentPathsInRoots("gmail_update_draft", args, ws, homeDir, []string{ws, homeDir}); err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	atts := args["add_attachments"].([]any)
	if len(atts) != 2 {
		t.Fatalf("expected 2 attachments, got %d", len(atts))
	}
	for _, raw := range atts {
		att := raw.(map[string]any)
		if att["path"] != nil || att["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) {
			t.Fatalf("expected resolved bytes and stripped path, got %+v", att)
		}
	}

	// 2. Direct path outside allowedRoots is blocked.
	badArgs := map[string]any{"attachments": []any{map[string]any{"path": secretFile}}}
	if err := ResolvePluginAttachmentPathsInRoots("gmail_send_message", badArgs, ws, homeDir, []string{ws, homeDir}); err == nil || !strings.Contains(err.Error(), "outside allowed workspace roots") {
		t.Fatalf("expected outside allowed roots error, got %v", err)
	}

	// 3. Symlink inside workspace escaping outside allowedRoots is blocked.
	symlinkArgs := map[string]any{"attachments": []any{map[string]any{"path": "escape.txt"}}}
	if err := ResolvePluginAttachmentPathsInRoots("gmail_send_message", symlinkArgs, ws, homeDir, []string{ws, homeDir}); err == nil || !strings.Contains(err.Error(), "outside allowed workspace roots") {
		t.Fatalf("expected symlink escape to be blocked, got %v", err)
	}
}

func TestResolveSlackUploadFileTopLevelPathAndDownloads(t *testing.T) {
	ws := t.TempDir()
	homeDir := t.TempDir()
	outside := t.TempDir()
	writeAttachmentFixture(t, ws, "docs/스펙.pdf", pdfFixture)
	if err := os.Symlink(outside, filepath.Join(ws, "out-link")); err != nil {
		t.Fatal(err)
	}

	// 1. Direct slack_upload_file resolves top-level path -> content_base64 + filename.
	args := map[string]any{"channel": "#engineering", "path": "docs/스펙.pdf"}
	if err := ResolvePluginAttachmentPathsInRoots("slack_upload_file", args, ws, homeDir, []string{ws, homeDir}); err != nil {
		t.Fatalf("direct slack_upload_file failed: %v", err)
	}
	if args["filename"] != "스펙.pdf" || args["path"] != nil || args["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) {
		t.Fatalf("unexpected resolved slack_upload_file args: %+v", args)
	}

	// 2. Wrapped morph_plugin_call (provider+tool) also resolves top-level path for slack_upload_file.
	wrapped := map[string]any{
		"provider":  "slack",
		"tool":      "upload_file",
		"arguments": map[string]any{"channel": "C123", "path": "docs/스펙.pdf"},
	}
	if err := ResolvePluginAttachmentPathsInRoots("morph_plugin_call", wrapped, ws, homeDir, []string{ws, homeDir}); err != nil {
		t.Fatalf("wrapped slack_upload_file failed: %v", err)
	}
	inner := wrapped["arguments"].(map[string]any)
	if inner["filename"] != "스펙.pdf" || inner["path"] != nil || inner["content_base64"] != base64.StdEncoding.EncodeToString(pdfFixture) {
		t.Fatalf("unexpected wrapped slack_upload_file args: %+v", inner)
	}

	// 3. MaterializePluginAttachmentDownloadsInRoots saves binary to .morph-uploads/downloads/ and strips _morph_file_download.
	payloadJSON, _ := json.Marshal(map[string]any{
		"ok":       true,
		"fileId":   "F_PDF1",
		"filename": "견적서.pdf",
		"kind":     "binary",
		"_morph_file_download": map[string]any{
			"file_id":        "F_PDF1",
			"filename":       "견적서.pdf",
			"mime_type":      "application/pdf",
			"content_base64": base64.StdEncoding.EncodeToString(pdfFixture),
		},
	})
	rewritten, changed := MaterializePluginAttachmentDownloadsInRoots(string(payloadJSON), ws, homeDir, []string{ws, homeDir})
	if !changed {
		t.Fatal("expected download materialization to rewrite payload")
	}
	if strings.Contains(rewritten, "_morph_file_download") || strings.Contains(rewritten, base64.StdEncoding.EncodeToString(pdfFixture)) {
		t.Fatalf("rewritten payload must strip _morph_file_download and raw base64: %s", rewritten)
	}
	var res map[string]any
	if err := json.Unmarshal([]byte(rewritten), &res); err != nil {
		t.Fatal(err)
	}
	localPath, _ := res["local_path"].(string)
	wantPath := filepath.Join(ws, ".morph-uploads", "downloads", "F_PDF1-견적서.pdf")
	if localPath != wantPath {
		t.Fatalf("expected local_path=%q, got %q", wantPath, localPath)
	}
	gotBytes, err := os.ReadFile(localPath)
	if err != nil || !bytes.Equal(gotBytes, pdfFixture) {
		t.Fatalf("downloaded file bytes mismatch: err=%v got=%q", err, gotBytes)
	}

	// 4. Custom save_to inside workspace writes there; symlink/escape outside allowedRoots is blocked and strips base64.
	customJSON, _ := json.Marshal(map[string]any{
		"ok": true,
		"_morph_file_download": map[string]any{
			"file_id":        "F_PDF2",
			"filename":       "quote.pdf",
			"content_base64": base64.StdEncoding.EncodeToString(pdfFixture),
			"save_to":        "exports/custom.pdf",
		},
	})
	customOut, changed := MaterializePluginAttachmentDownloadsInRoots(string(customJSON), ws, homeDir, []string{ws, homeDir})
	if !changed {
		t.Fatal("expected custom save_to rewrite")
	}
	var customRes map[string]any
	_ = json.Unmarshal([]byte(customOut), &customRes)
	if customRes["local_path"] != filepath.Join(ws, "exports", "custom.pdf") {
		t.Fatalf("unexpected custom local_path: %+v", customRes)
	}

	for _, badSave := range []string{filepath.Join(outside, "pwn.pdf"), "out-link/pwn.pdf", "../pwn.pdf"} {
		escapeJSON, _ := json.Marshal(map[string]any{
			"ok": true,
			"_morph_file_download": map[string]any{
				"file_id":        "F_BAD",
				"filename":       "pwn.pdf",
				"content_base64": base64.StdEncoding.EncodeToString(pdfFixture),
				"save_to":        badSave,
			},
		})
		out, ch := MaterializePluginAttachmentDownloadsInRoots(string(escapeJSON), ws, homeDir, []string{ws, homeDir})
		if !ch || strings.Contains(out, "_morph_file_download") || !strings.Contains(out, "download_error") {
			t.Fatalf("save_to=%q must fail safely and strip base64, got %s", badSave, out)
		}
		if _, statErr := os.Stat(filepath.Join(outside, "pwn.pdf")); !os.IsNotExist(statErr) {
			t.Fatalf("save_to=%q wrote outside allowedRoots!", badSave)
		}
	}
}
