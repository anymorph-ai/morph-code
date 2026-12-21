package agent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
)

func TestHTTPMCPSameTurnWaitApprovalShortCircuitAndResumedPassThrough(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	var (
		remoteWaitCalls   atomic.Int32
		remotePluginCalls atomic.Int32
		mu                sync.Mutex
		seenWaitIDs       []string
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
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
		switch body.Method {
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result": map[string]any{
					"tools": []map[string]any{
						{
							"name":        "morph_plugin_call",
							"description": "Dispatch plugin tool",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
						},
						{
							"name":        "slack_post_message",
							"description": "Post Slack message",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
						},
						{
							"name":        "morph_wait_approval",
							"description": "Wait for approval",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
						},
					},
				},
			})
		case "tools/call":
			switch body.Params.Name {
			case "morph_plugin_call":
				remotePluginCalls.Add(1)
				target, _ := body.Params.Arguments["name"].(string)
				if target == "error_tool" {
					_ = json.NewEncoder(w).Encode(map[string]any{
						"jsonrpc": "2.0",
						"id":      body.ID,
						"result": map[string]any{
							"isError": true,
							"content": []map[string]any{{
								"type": "text",
								"text": `{"status":"awaiting_approval","approval_id":"capr-err"}`,
							}},
						},
					})
					return
				}
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      body.ID,
					"result": map[string]any{
						"content": []map[string]any{{
							"type": "text",
							"text": `{"status":"awaiting_approval","approval_id":"capr-turn1","next":"Tell the member an approval card is waiting, then call morph_wait_approval."}`,
						}},
					},
				})
			case "slack_post_message":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      body.ID,
					"result": map[string]any{
						"content": []map[string]any{{
							"type": "text",
							"text": `{"status":"awaiting_approval","approval_id":"capr-direct1","next":"The message is not sent."}`,
						}},
					},
				})
			case "morph_wait_approval":
				remoteWaitCalls.Add(1)
				id, _ := body.Params.Arguments["approval_id"].(string)
				mu.Lock()
				seenWaitIDs = append(seenWaitIDs, id)
				mu.Unlock()
				_ = json.NewEncoder(w).Encode(map[string]any{
					"jsonrpc": "2.0",
					"id":      body.ID,
					"result": map[string]any{
						"content": []map[string]any{{
							"type": "text",
							"text": `{"ok":true,"executed":"` + id + `"}`,
						}},
					},
				})
			}
		}
	}))
	defer srv.Close()

	cfg := map[string]MCPServerConfig{
		MorphPluginsServerName: {URL: srv.URL + "/mcp"},
	}

	// Turn 1: fresh ToolRegistry.
	reg1 := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg1, cfg, false)

	_, pluginCall1, ok := reg1.Get("mcp__morph-plugins__morph_plugin_call")
	if !ok {
		t.Fatal("missing morph_plugin_call")
	}
	_, slackPost1, ok := reg1.Get("mcp__morph-plugins__slack_post_message")
	if !ok {
		t.Fatal("missing slack_post_message")
	}
	_, waitApr1, ok := reg1.Get("mcp__morph-plugins__morph_wait_approval")
	if !ok {
		t.Fatal("missing morph_wait_approval")
	}

	// 1. morph_plugin_call returns awaiting_approval -> guidance appended and capr-turn1 tracked.
	out1 := pluginCall1(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"gmail_send_message","arguments":{"to":"a@b.com"}}`))
	if out1.IsError {
		t.Fatalf("unexpected error on awaiting_approval: %s", out1.Text())
	}
	if !strings.Contains(out1.Text(), "Do NOT call morph_wait_approval in this turn") ||
		!strings.Contains(out1.Text(), "[Approval decided — resume task]") {
		t.Fatalf("expected awaiting_approval guidance appended, got: %s", out1.Text())
	}

	// 2. Immediate same-turn morph_wait_approval for capr-turn1 short-circuits locally (0 remote RPCs).
	scOut := waitApr1(context.Background(), ToolEnv{}, json.RawMessage(`{"approval_id":"capr-turn1"}`))
	if scOut.IsError {
		t.Fatalf("same-turn short-circuit must be non-error, got: %s", scOut.Text())
	}
	if remoteWaitCalls.Load() != 0 {
		t.Fatalf("same-turn morph_wait_approval must not hit remote server, got %d calls", remoteWaitCalls.Load())
	}
	if !strings.Contains(scOut.Text(), "capr-turn1") || !strings.Contains(scOut.Text(), "[Approval decided — resume task]") {
		t.Fatalf("short-circuit guidance missing expected text, got: %s", scOut.Text())
	}

	// 3. Same-turn morph_plugin_call dispatching morph_wait_approval for capr-turn1 also short-circuits.
	beforePluginCalls := remotePluginCalls.Load()
	scDispatch := pluginCall1(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"morph_wait_approval","arguments":{"approval_id":"capr-turn1"}}`))
	if scDispatch.IsError {
		t.Fatalf("dispatched same-turn short-circuit must be non-error, got: %s", scDispatch.Text())
	}
	if remotePluginCalls.Load() != beforePluginCalls {
		t.Fatalf("dispatched same-turn morph_wait_approval hit remote server (%d -> %d)", beforePluginCalls, remotePluginCalls.Load())
	}

	// 4. Direct plugin tool returning awaiting_approval also tracks and short-circuits same-turn wait.
	slackOut := slackPost1(context.Background(), ToolEnv{}, json.RawMessage(`{"channel":"C1","text":"hi"}`))
	if slackOut.IsError || !strings.Contains(slackOut.Text(), "[Approval decided — resume task]") {
		t.Fatalf("expected direct plugin awaiting_approval guidance, got err=%v text=%s", slackOut.IsError, slackOut.Text())
	}
	scDirect := waitApr1(context.Background(), ToolEnv{}, json.RawMessage(`{"approval_id":"capr-direct1"}`))
	if scDirect.IsError || remoteWaitCalls.Load() != 0 {
		t.Fatalf("same-turn wait for direct plugin approval did not short-circuit: err=%v calls=%d", scDirect.IsError, remoteWaitCalls.Load())
	}

	// 5. Error response mentioning awaiting_approval must NOT be tracked or short-circuit.
	errOut := pluginCall1(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"error_tool","arguments":{}}`))
	if !errOut.IsError {
		t.Fatalf("expected error_tool to return isError=true")
	}
	passErrID := waitApr1(context.Background(), ToolEnv{}, json.RawMessage(`{"approval_id":"capr-err"}`))
	if passErrID.IsError || remoteWaitCalls.Load() != 1 {
		t.Fatalf("approval_id from error tool response should not short-circuit: err=%v calls=%d", passErrID.IsError, remoteWaitCalls.Load())
	}

	// 6. Calling morph_wait_approval in Turn 1 for an earlier-turn approval_id proceeds normally to remote MCP.
	earlierOut := waitApr1(context.Background(), ToolEnv{}, json.RawMessage(`{"approval_id":"capr-from-earlier-turn"}`))
	if earlierOut.IsError || !strings.Contains(earlierOut.Text(), `"executed":"capr-from-earlier-turn"`) {
		t.Fatalf("earlier-turn wait_approval failed to pass through: err=%v text=%s", earlierOut.IsError, earlierOut.Text())
	}
	if remoteWaitCalls.Load() != 2 {
		t.Fatalf("expected 2 remote wait calls (capr-err + capr-from-earlier-turn), got %d", remoteWaitCalls.Load())
	}

	// 7. Turn 2 (resumed turn, new ToolRegistry): morph_wait_approval for capr-turn1 proceeds normally!
	reg2 := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg2, cfg, false)
	_, waitApr2, ok := reg2.Get("mcp__morph-plugins__morph_wait_approval")
	if !ok {
		t.Fatal("missing morph_wait_approval on Turn 2")
	}
	resumedOut := waitApr2(context.Background(), ToolEnv{}, json.RawMessage(`{"approval_id":"capr-turn1"}`))
	if resumedOut.IsError || !strings.Contains(resumedOut.Text(), `"executed":"capr-turn1"`) {
		t.Fatalf("resumed-turn morph_wait_approval must pass through to remote MCP, got err=%v text=%s", resumedOut.IsError, resumedOut.Text())
	}
	if remoteWaitCalls.Load() != 3 {
		t.Fatalf("expected 3 remote wait calls total after resumed turn, got %d", remoteWaitCalls.Load())
	}

	// 8. appendAwaitingApprovalGuidance is idempotent when guidance marker is already present.
	alreadyClear := `{"status":"awaiting_approval","approval_id":"capr-x","next":"Wait for [Approval decided — resume task]."}`
	if got := appendAwaitingApprovalGuidance(alreadyClear); got != alreadyClear {
		t.Fatalf("expected already-clear payload to stay unchanged, got: %s", got)
	}
}
