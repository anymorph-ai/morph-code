package agent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestHashlineEditAndStaleAnchorRejection(t *testing.T) {
	src := "package main\n\nfunc hello() string {\n\treturn \"old\"\n}\n"
	lines, _ := splitFileLines(src)
	anchor4 := "4:" + LineHash(lines[3])

	updated, err := ApplyHashlineEdits(src, []HashlineEdit{
		{Op: "replace", Start: anchor4, Content: "\treturn \"new\""},
		{Op: "insert_after", Start: "1:" + LineHash(lines[0]), Content: "// generated"},
	})
	if err != nil {
		t.Fatalf("ApplyHashlineEdits failed: %v", err)
	}
	if !strings.Contains(updated, "// generated") || !strings.Contains(updated, `return "new"`) {
		t.Fatalf("unexpected edited content:\n%s", updated)
	}

	// Stale hash must be rejected cleanly with helpful context.
	_, err = ApplyHashlineEdits(updated, []HashlineEdit{
		{Op: "replace", Start: "4:0000", Content: "bad"},
	})
	if err == nil || !strings.Contains(err.Error(), "hash mismatch") {
		t.Fatalf("expected hash mismatch error, got %v", err)
	}
}

func TestSearchReplaceExactAndFuzzyWhitespace(t *testing.T) {
	src := "func add(a, b int) int {\n    return a + b\n}\n"
	out, n, err := ApplySearchReplace(src, "return a + b", "return a + b + 1", false)
	if err != nil || n != 1 || !strings.Contains(out, "a + b + 1") {
		t.Fatalf("exact replace failed: n=%d err=%v out=%q", n, err, out)
	}
	// Fuzzy indent mismatch fallback
	out2, n2, err := ApplySearchReplace(src, "  return a + b", "    return a * b", false)
	if err != nil || n2 != 1 || !strings.Contains(out2, "return a * b") {
		t.Fatalf("fuzzy replace failed: n=%d err=%v out=%q", n2, err, out2)
	}
}

func TestFSToolsGrepFindAndBash(t *testing.T) {
	dir := t.TempDir()
	env := ToolEnv{WorkspacePath: dir}

	reg := NewDefaultRegistry(false)

	// Write
	_, writeH, _ := reg.Get("write")
	wRes := writeH(context.Background(), env, json.RawMessage(`{"path":"pkg/foo.go","content":"package pkg\n\nfunc Greet() string {\n\treturn \"hi\"\n}\n"}`))
	if wRes.IsError {
		t.Fatalf("write failed: %s", wRes.Text())
	}

	// Read with hashline
	_, readH, _ := reg.Get("read")
	rRes := readH(context.Background(), env, json.RawMessage(`{"path":"pkg/foo.go"}`))
	if rRes.IsError || !strings.Contains(rRes.Text(), "3:") || !strings.Contains(rRes.Text(), "func Greet()") {
		t.Fatalf("read failed: %s", rRes.Text())
	}

	// Grep
	_, grepH, _ := reg.Get("grep")
	gRes := grepH(context.Background(), env, json.RawMessage(`{"pattern":"Greet"}`))
	if gRes.IsError || !strings.Contains(gRes.Text(), "pkg/foo.go:3:") {
		t.Fatalf("grep failed: %s", gRes.Text())
	}

	// Find
	_, findH, _ := reg.Get("find")
	fRes := findH(context.Background(), env, json.RawMessage(`{"pattern":"*.go"}`))
	if fRes.IsError || !strings.Contains(fRes.Text(), "pkg/foo.go") {
		t.Fatalf("find failed: %s", fRes.Text())
	}

	// Edit via search-replace
	_, editH, _ := reg.Get("edit")
	eRes := editH(context.Background(), env, json.RawMessage(`{"path":"pkg/foo.go","old_text":"return \"hi\"","new_text":"return \"hello\""}`))
	if eRes.IsError || !strings.Contains(eRes.DiffPreview, `+"`[0:1]) {
		// Check diff contains + line
		if eRes.IsError || !strings.Contains(eRes.DiffPreview, `return "hello"`) {
			t.Fatalf("edit failed: err=%v text=%s diff=%s", eRes.IsError, eRes.Text(), eRes.DiffPreview)
		}
	}

	// Bash
	_, bashH, _ := reg.Get("bash")
	bRes := bashH(context.Background(), env, json.RawMessage(`{"command":"echo morph-ok && ls pkg"}`))
	if bRes.IsError || !strings.Contains(bRes.Text(), "morph-ok") || !strings.Contains(bRes.Text(), "foo.go") {
		t.Fatalf("bash failed: err=%v out=%s", bRes.IsError, bRes.Text())
	}
}

func TestHTTPMCPDiscoveryAndCall(t *testing.T) {
	mcpSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			ID     any            `json:"id"`
			Method string         `json:"method"`
			Params map[string]any `json:"params"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		w.Header().Set("Content-Type", "application/json")
		switch req.Method {
		case "initialize":
			_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": req.ID, "result": map[string]any{"protocolVersion": "2024-11-05"}})
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0", "id": req.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{"name": "search_web", "description": "Search web", "inputSchema": map[string]any{"type": "object", "properties": map[string]any{"q": map[string]any{"type": "string"}}}},
					},
				},
			})
		case "tools/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0", "id": req.ID,
				"result": map[string]any{
					"content": []map[string]any{{"type": "text", "text": "result for query"}},
				},
			})
		}
	}))
	defer mcpSrv.Close()

	cfgPath := filepath.Join(t.TempDir(), "mcp.json")
	cfgBytes, _ := json.Marshal(map[string]any{
		"mcpServers": map[string]any{
			"morph-web":  map[string]any{"url": mcpSrv.URL},
			"morph-code": map[string]any{"url": mcpSrv.URL},
		},
	})
	_ = os.WriteFile(cfgPath, cfgBytes, 0o600)

	reg := NewDefaultRegistry(false)
	DiscoverAndRegisterHTTPMCP(context.Background(), reg, cfgPath, false)

	def, handler, ok := reg.Get("mcp__morph-web__search_web")
	if !ok || !def.ReadOnly {
		t.Fatalf("expected discovered read-only mcp__morph-web__search_web tool, ok=%v def=%+v", ok, def)
	}
	out := handler(context.Background(), ToolEnv{}, json.RawMessage(`{"q":"morph"}`))
	if out.IsError || !strings.Contains(out.Text(), "result for query") {
		t.Fatalf("MCP tool call failed: %+v", out)
	}

	// Restricted network mode must skip morph-web and morph-code.
	reg2 := NewDefaultRegistry(false)
	DiscoverAndRegisterHTTPMCP(context.Background(), reg2, cfgPath, true)
	for _, name := range []string{"mcp__morph-web__search_web", "mcp__morph-code__search_web"} {
		if _, _, exists := reg2.Get(name); exists {
			t.Fatalf("restricted network mode must not register %s", name)
		}
	}
}
