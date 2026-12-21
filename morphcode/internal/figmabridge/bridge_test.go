package figmabridge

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
	"time"
)

func dialTestPlugin(t *testing.T, wsURL, origin, token, memberID, fileName string) (*testWSConn, string) {
	t.Helper()
	hdr := http.Header{}
	if origin != "" {
		hdr.Set("Origin", origin)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, err := dialTestWS(ctx, wsURL, hdr)
	if err != nil {
		t.Fatalf("DialWS: %v", err)
	}
	hello, _ := json.Marshal(map[string]any{
		"type":          "hello",
		"token":         token,
		"memberId":      memberID,
		"fileKey":       "4nD18eSmNENpw9YCMis3B4",
		"fileName":      fileName,
		"editorType":    "figma",
		"pluginVersion": "0.1.0",
		"currentPage":   map[string]any{"id": "1:1", "name": "[KR] Service Deck"},
		"pages": []map[string]any{
			{"id": "1:1", "name": "[KR] Service Deck"},
			{"id": "1:2", "name": "[EN] Service Deck"},
		},
	})
	if err := conn.WriteText(string(hello)); err != nil {
		t.Fatalf("WriteText hello: %v", err)
	}
	raw, err := conn.ReadMessage(nil)
	if err != nil {
		t.Fatalf("ReadMessage welcome: %v", err)
	}
	var welcome struct {
		Type      string `json:"type"`
		SessionID string `json:"sessionId"`
		Error     string `json:"error"`
	}
	if err := json.Unmarshal([]byte(raw), &welcome); err != nil {
		t.Fatalf("unmarshal welcome: %v", err)
	}
	if welcome.Type != "welcome" || welcome.SessionID == "" {
		t.Fatalf("expected welcome, got %+v (raw=%s)", welcome, raw)
	}
	return conn, welcome.SessionID
}

func TestLoadOrCreateTokenPersists(t *testing.T) {
	dir := t.TempDir()
	tok1, err := LoadOrCreateToken(dir)
	if err != nil {
		t.Fatalf("LoadOrCreateToken first: %v", err)
	}
	if !strings.HasPrefix(tok1, BridgeTokenPrefix) {
		t.Fatalf("unexpected token prefix: %q", tok1)
	}
	tok2, err := LoadOrCreateToken(dir)
	if err != nil {
		t.Fatalf("LoadOrCreateToken second: %v", err)
	}
	if tok1 != tok2 {
		t.Fatalf("expected persistent token, got %q != %q", tok1, tok2)
	}
}

func TestOriginAndTokenAuth(t *testing.T) {
	hub := NewHub("0.3.0-test", func(token, reqMember string) (string, bool) {
		if ConstantTimeTokenMatch(token, "mfb1_secret") {
			return "aaron", true
		}
		return "", false
	})
	ts := httptest.NewServer(http.HandlerFunc(hub.HandleWebSocket))
	defer ts.Close()
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http")

	// 1. Disallowed web origin must be rejected with 403 before upgrade.
	hdr := http.Header{"Origin": []string{"https://evil.example"}}
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	if _, err := dialTestWS(ctx, wsURL, hdr); err == nil {
		t.Fatal("expected forbidden origin error")
	}

	// 2. Origin: null (Figma plugin sandbox) with invalid token must be rejected.
	conn, err := dialTestWS(ctx, wsURL, http.Header{"Origin": []string{"null"}})
	if err != nil {
		t.Fatalf("DialWS null origin: %v", err)
	}
	defer conn.Close()
	_ = conn.WriteText(`{"type":"hello","token":"wrong"}`)
	raw, err := conn.ReadMessage(nil)
	if err != nil {
		t.Fatalf("ReadMessage unauthorized: %v", err)
	}
	if !strings.Contains(raw, "unauthorized") {
		t.Fatalf("expected unauthorized error, got %s", raw)
	}
}

func TestMemberIsolationAndConcurrentRPC(t *testing.T) {
	hub := NewHub("0.3.0-test", func(token, reqMember string) (string, bool) {
		switch token {
		case "tok-aaron":
			return "aaron", true
		case "tok-chaewon":
			return "chaewon", true
		default:
			return "", false
		}
	})
	ts := httptest.NewServer(http.HandlerFunc(hub.HandleWebSocket))
	defer ts.Close()
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http")

	aaronWS, aaronSID := dialTestPlugin(t, wsURL, "null", "tok-aaron", "aaron", "Design-Deck")
	defer aaronWS.Close()
	chaewonWS, _ := dialTestPlugin(t, wsURL, "https://www.figma.com", "tok-chaewon", "chaewon", "Other-File")
	defer chaewonWS.Close()

	// Member isolation: each member sees only their own session.
	aaronSessions := hub.ListSessions("aaron")
	if len(aaronSessions) != 1 || aaronSessions[0].FileName != "Design-Deck" {
		t.Fatalf("unexpected aaron sessions: %+v", aaronSessions)
	}
	if _, err := hub.Call(context.Background(), "chaewon", aaronSID, "get_styles", nil); err == nil {
		t.Fatal("chaewon must not be able to call aaron's session")
	}

	// Simulate Figma plugin responder handling concurrent RPC calls + large payload (>70KB, 16-bit/64-bit WS length).
	largeBlob := strings.Repeat("A", 70*1024)
	go func() {
		for {
			raw, err := aaronWS.ReadMessage(nil)
			if err != nil {
				return
			}
			var req struct {
				Type   string          `json:"type"`
				ID     string          `json:"id"`
				Method string          `json:"method"`
				Params json.RawMessage `json:"params"`
			}
			if err := json.Unmarshal([]byte(raw), &req); err != nil || req.Type != "request" {
				continue
			}
			var resp map[string]any
			switch req.Method {
			case "big_echo":
				resp = map[string]any{"type": "response", "id": req.ID, "ok": true, "result": map[string]any{"data": largeBlob}}
			case "fail_me":
				resp = map[string]any{"type": "response", "id": req.ID, "ok": false, "error": "Font Pretendard not loaded"}
			default:
				resp = map[string]any{"type": "response", "id": req.ID, "ok": true, "result": map[string]any{"method": req.Method}}
			}
			b, _ := json.Marshal(resp)
			_ = aaronWS.WriteText(string(b))
		}
	}()

	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			res, err := hub.Call(context.Background(), "aaron", "", "big_echo", map[string]any{"i": idx})
			if err != nil {
				t.Errorf("call %d failed: %v", idx, err)
				return
			}
			if !bytes.Contains(res, []byte(largeBlob[:64])) || len(res) < 70*1024 {
				t.Errorf("call %d truncated: len=%d", idx, len(res))
			}
		}(i)
	}
	wg.Wait()

	if _, err := hub.Call(context.Background(), "aaron", "", "fail_me", nil); err == nil || !strings.Contains(err.Error(), "Pretendard") {
		t.Fatalf("expected plugin error propagation, got %v", err)
	}
}

func TestMCPToolsAndExportNodes(t *testing.T) {
	hub := NewHub("0.3.0-test", func(token, reqMember string) (string, bool) {
		return AnyMemberWildcard, token == "local-tok"
	})
	wsServer := httptest.NewServer(http.HandlerFunc(hub.HandleWebSocket))
	defer wsServer.Close()
	wsURL := "ws" + strings.TrimPrefix(wsServer.URL, "http")

	pluginWS, _ := dialTestPlugin(t, wsURL, "null", "local-tok", "", "Design-Deck")
	defer pluginWS.Close()

	fakePNG := []byte{0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x01}
	go func() {
		for {
			raw, err := pluginWS.ReadMessage(nil)
			if err != nil {
				return
			}
			var req struct {
				ID     string `json:"id"`
				Method string `json:"method"`
			}
			_ = json.Unmarshal([]byte(raw), &req)
			if req.Method == "export_nodes" {
				b, _ := json.Marshal(map[string]any{
					"type": "response",
					"id":   req.ID,
					"ok":   true,
					"result": map[string]any{
						"exports": []map[string]any{
							{
								"nodeId": "10:1",
								"name":   "01 - Cover",
								"width":  1920,
								"height": 1080,
								"format": "PNG",
								"base64": base64.StdEncoding.EncodeToString(fakePNG),
							},
						},
					},
				})
				_ = pluginWS.WriteText(string(b))
			}
		}
	}()

	wsDir := t.TempDir()
	callMCP := func(readOnly bool, body map[string]any) map[string]any {
		b, _ := json.Marshal(body)
		req := httptest.NewRequest(http.MethodPost, MCPPath, bytes.NewReader(b))
		rec := httptest.NewRecorder()
		hub.ServeMCP(rec, req, TurnContext{
			MemberID:      "aaron",
			ThreadID:      "th-1",
			WorkspacePath: wsDir,
			ReadOnly:      readOnly,
			BridgeWSURL:   wsURL,
		}, "0.3.0-test")
		if rec.Code != http.StatusOK {
			t.Fatalf("unexpected status %d: %s", rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode mcp resp: %v", err)
		}
		return out
	}

	// Read-only Plan mode must omit figma_exec and reject direct calls to it.
	listRO := callMCP(true, map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
	toolsRO := listRO["result"].(map[string]any)["tools"].([]any)
	for _, rawTool := range toolsRO {
		if rawTool.(map[string]any)["name"] == ToolExec {
			t.Fatal("figma_exec must be hidden in read-only mode")
		}
	}
	execRO := callMCP(true, map[string]any{
		"jsonrpc": "2.0", "id": 2, "method": "tools/call",
		"params": map[string]any{"name": ToolExec, "arguments": map[string]any{"code": "return 1"}},
	})
	if !execRO["result"].(map[string]any)["isError"].(bool) {
		t.Fatal("expected figma_exec to fail in read-only mode")
	}

	// Export nodes writes PNG inside workspace and rejects traversal outside workspace.
	badExport := callMCP(false, map[string]any{
		"jsonrpc": "2.0", "id": 3, "method": "tools/call",
		"params": map[string]any{
			"name": ToolExportNodes,
			"arguments": map[string]any{
				"node_ids":   []string{"10:1"},
				"output_dir": "../../etc",
			},
		},
	})
	if !badExport["result"].(map[string]any)["isError"].(bool) {
		t.Fatal("expected path traversal rejection")
	}

	goodExport := callMCP(false, map[string]any{
		"jsonrpc": "2.0", "id": 4, "method": "tools/call",
		"params": map[string]any{
			"name": ToolExportNodes,
			"arguments": map[string]any{
				"node_ids":   []string{"10:1"},
				"format":     "PNG",
				"scale":      1.5,
				"output_dir": "shots",
				"filenames":  []string{"cover"},
			},
		},
	})
	if goodExport["result"].(map[string]any)["isError"].(bool) {
		t.Fatalf("export failed: %+v", goodExport)
	}
	savedPath := filepath.Join(wsDir, "shots", "cover.png")
	gotBytes, err := os.ReadFile(savedPath)
	if err != nil {
		t.Fatalf("read exported file: %v", err)
	}
	if !bytes.Equal(gotBytes, fakePNG) {
		t.Fatalf("exported bytes mismatch: got %x want %x", gotBytes, fakePNG)
	}
}
