package server

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/figmabridge"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func newFigmaTestServer(t *testing.T, localOnly bool) (*Server, *httptest.Server) {
	t.Helper()
	st, err := store.NewStore(t.TempDir() + "/morph.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })

	pool := router.NewProviderStore()

	srv := New(st, pool, Options{
		DataRoot:  t.TempDir(),
		APIToken:  "test-token",
		LocalOnly: localOnly,
	})
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return srv, ts
}

func TestFigmaBridgeEndToEndLocalServer(t *testing.T) {
	srv, ts := newFigmaTestServer(t, true)

	// 1. Obtain persistent Figma bridge token via authenticated API.
	tokReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/code/figma/token", bytes.NewBufferString(`{}`))
	tokReq.Header.Set("Authorization", "Bearer test-token")
	tokRes, err := http.DefaultClient.Do(tokReq)
	if err != nil {
		t.Fatalf("POST /v1/code/figma/token: %v", err)
	}
	defer tokRes.Body.Close()
	if tokRes.StatusCode != http.StatusOK {
		t.Fatalf("unexpected token status %d", tokRes.StatusCode)
	}
	var tokBody struct {
		Token       string `json:"token"`
		BridgeWSURL string `json:"bridgeWsUrl"`
	}
	if err := json.NewDecoder(tokRes.Body).Decode(&tokBody); err != nil {
		t.Fatalf("decode token body: %v", err)
	}
	if !strings.HasPrefix(tokBody.Token, figmabridge.BridgeTokenPrefix) {
		t.Fatalf("unexpected bridge token: %q", tokBody.Token)
	}

	// 2. Connect simulated Figma Desktop plugin over WebSocket.
	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + figmabridge.BridgeWSPath
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	conn, err := dialTestWS(ctx, wsURL, http.Header{"Origin": []string{"null"}})
	if err != nil {
		t.Fatalf("DialWS: %v", err)
	}
	defer conn.Close()

	hello, _ := json.Marshal(map[string]any{
		"type":        "hello",
		"token":       tokBody.Token,
		"fileName":    "Demo-Deck",
		"currentPage": map[string]any{"id": "1:1", "name": "[KR] Service Deck"},
	})
	if err := conn.WriteText(string(hello)); err != nil {
		t.Fatalf("write hello: %v", err)
	}
	welcomeRaw, err := conn.ReadMessage(nil)
	if err != nil {
		t.Fatalf("read welcome: %v", err)
	}
	if !strings.Contains(welcomeRaw, `"type":"welcome"`) {
		t.Fatalf("unexpected welcome: %s", welcomeRaw)
	}

	go func() {
		for {
			raw, err := conn.ReadMessage(nil)
			if err != nil {
				return
			}
			var msg struct {
				Type   string `json:"type"`
				ID     string `json:"id"`
				Method string `json:"method"`
			}
			if err := json.Unmarshal([]byte(raw), &msg); err != nil || msg.Type != "request" {
				continue
			}
			resp, _ := json.Marshal(map[string]any{
				"type":   "response",
				"id":     msg.ID,
				"ok":     true,
				"result": map[string]any{"ok": true, "result": map[string]any{"updated": true}},
			})
			_ = conn.WriteText(string(resp))
		}
	}()

	// 3. Check GET /v1/code/figma/status reports connected session.
	stReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/code/figma/status", nil)
	stReq.Header.Set("Authorization", "Bearer test-token")
	stRes, err := http.DefaultClient.Do(stReq)
	if err != nil {
		t.Fatalf("GET /v1/code/figma/status: %v", err)
	}
	defer stRes.Body.Close()
	var stBody struct {
		Connected bool                      `json:"connected"`
		Sessions  []figmabridge.SessionInfo `json:"sessions"`
	}
	if err := json.NewDecoder(stRes.Body).Decode(&stBody); err != nil {
		t.Fatalf("decode status: %v", err)
	}
	if !stBody.Connected || len(stBody.Sessions) != 1 || stBody.Sessions[0].FileName != "Demo-Deck" {
		t.Fatalf("unexpected status: %+v", stBody)
	}

	// 4. Attach per-turn morph-figma MCP and invoke figma_exec over HTTP MCP.
	req := harness.TurnRequest{
		ThreadID:      "th-figma-e2e",
		MemberID:      "aaron",
		WorkspacePath: t.TempDir(),
		AccessMode:    model.AccessFullAccess,
	}
	cleanup := srv.attachFigmaMCP(&req)
	defer cleanup()
	if req.FigmaMCPToken == "" {
		t.Fatal("expected non-empty FigmaMCPToken")
	}

	callBody, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "tools/call",
		"params": map[string]any{
			"name":      figmabridge.ToolExec,
			"arguments": map[string]any{"code": "return { updated: true }"},
		},
	})
	mcpReq := httptest.NewRequest(http.MethodPost, harness.FigmaMCPPath, bytes.NewReader(callBody))
	mcpReq.RemoteAddr = "127.0.0.1:54321"
	mcpReq.Host = "127.0.0.1:4411"
	mcpReq.Header.Set("Authorization", "Bearer "+req.FigmaMCPToken)
	mcpRec := httptest.NewRecorder()
	srv.handleFigmaMCP(mcpRec, mcpReq)
	if mcpRec.Code != http.StatusOK || !strings.Contains(mcpRec.Body.String(), `\"updated\": true`) {
		t.Fatalf("unexpected MCP response (%d): %s", mcpRec.Code, mcpRec.Body.String())
	}

	// 5. Evicting thread token forces fresh token on next attach.
	oldTok := req.FigmaMCPToken
	srv.evictFigmaThreadToken(req.ThreadID)
	cleanup2 := srv.attachFigmaMCP(&req)
	defer cleanup2()
	if req.FigmaMCPToken == oldTok {
		t.Fatal("expected rotated token after evictFigmaThreadToken")
	}
}
