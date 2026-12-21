package agent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync"
	"sync/atomic"
	"testing"
)

func TestHTTPMCPCacheIgnoresVolatileHeadersAndBindsFreshPerTurnHeaders(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	var (
		initCalls    atomic.Int32
		listCalls    atomic.Int32
		mu           sync.Mutex
		seenCallAuth []string
		seenCallTh   []string
		seenCallMac  []string
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		switch body.Method {
		case "initialize":
			initCalls.Add(1)
			_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": body.ID, "result": map[string]any{}})
		case "tools/list":
			listCalls.Add(1)
			mode := r.Header.Get("X-Morph-MCP-Mode")
			toolName := "full_tool"
			if mode == "auto" {
				toolName = "auto_tool"
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result": map[string]any{
					"tools": []map[string]any{{
						"name":        toolName,
						"description": "test tool",
						"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
					}},
				},
			})
		case "tools/call":
			mu.Lock()
			seenCallAuth = append(seenCallAuth, r.Header.Get("Authorization"))
			seenCallTh = append(seenCallTh, r.Header.Get("X-Morph-Local-Thread"))
			seenCallMac = append(seenCallMac, r.Header.Get("X-Morph-Mac-Id"))
			mu.Unlock()
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": "ok"}}},
			})
		}
	}))
	defer srv.Close()

	// Turn 1: cold stateless tools/list skips initialize (0 init calls, 1 list call).
	reg1 := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg1, map[string]MCPServerConfig{
		"morph-plugins": {
			URL:      srv.URL + "/v1/mcp/aaron",
			CacheTag: "github,linear",
			Headers: map[string]string{
				"Authorization":        "Bearer token-turn-1",
				"X-Morph-Local-Thread": "cth-1",
				"X-Morph-Mac-Id":       "mac-1",
				"X-Morph-MCP-Mode":     "auto",
			},
		},
	}, false)
	if initCalls.Load() != 0 || listCalls.Load() != 1 {
		t.Fatalf("expected 0 init + 1 list on stateless server, got init=%d list=%d", initCalls.Load(), listCalls.Load())
	}

	// Turn 2: different thread + fresh bearer token still hits discovery cache,
	// yet tools/call uses Turn 2's exact Authorization and X-Morph-Local-Thread headers.
	reg2 := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg2, map[string]MCPServerConfig{
		"morph-plugins": {
			URL:      srv.URL + "/v1/mcp/aaron",
			CacheTag: "github,linear",
			Headers: map[string]string{
				"Authorization":        "Bearer token-turn-2",
				"X-Morph-Local-Thread": "cth-2",
				"X-Morph-Mac-Id":       "mac-2",
				"X-Morph-MCP-Mode":     "auto",
			},
		},
	}, false)
	if listCalls.Load() != 1 {
		t.Fatalf("expected cache hit on Turn 2, got listCalls=%d", listCalls.Load())
	}
	_, handler, ok := reg2.Get("mcp__morph-plugins__auto_tool")
	if !ok {
		t.Fatalf("expected auto_tool registered on Turn 2")
	}
	out := handler(context.Background(), ToolEnv{}, json.RawMessage(`{}`))
	if out.IsError {
		t.Fatalf("unexpected tool error: %s", out.Text())
	}
	mu.Lock()
	if len(seenCallAuth) != 1 || seenCallAuth[0] != "Bearer token-turn-2" || seenCallTh[0] != "cth-2" || seenCallMac[0] != "mac-2" {
		t.Fatalf("cached tool call leaked wrong headers: auth=%v thread=%v mac=%v", seenCallAuth, seenCallTh, seenCallMac)
	}
	mu.Unlock()

	// Turn 3: changing CacheTag (connected plugins changed) misses cache and re-fetches.
	reg3 := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg3, map[string]MCPServerConfig{
		"morph-plugins": {
			URL:      srv.URL + "/v1/mcp/aaron",
			CacheTag: "github,linear,slack",
			Headers: map[string]string{
				"Authorization":    "Bearer token-turn-3",
				"X-Morph-MCP-Mode": "auto",
			},
		},
	}, false)
	if listCalls.Load() != 2 {
		t.Fatalf("expected cache miss when CacheTag changes, got listCalls=%d", listCalls.Load())
	}
}

func TestHTTPMCPStatefulFallbackInitializesBeforeToolsList(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	var initCalls atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		if body.Method == "initialize" {
			initCalls.Add(1)
			w.Header().Set("Mcp-Session-Id", "sess-123")
			_ = json.NewEncoder(w).Encode(map[string]any{"jsonrpc": "2.0", "id": body.ID, "result": map[string]any{}})
			return
		}
		if r.Header.Get("Mcp-Session-Id") != "sess-123" {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte(`{"error":"session_required"}`))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{
			"jsonrpc": "2.0",
			"id":      body.ID,
			"result": map[string]any{
				"tools": []map[string]any{{
					"name":        "stateful_tool",
					"description": "requires session",
					"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
				}},
			},
		})
	}))
	defer srv.Close()

	reg := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg, map[string]MCPServerConfig{
		"stateful": {URL: srv.URL + "/mcp"},
	}, false)
	if initCalls.Load() != 1 {
		t.Fatalf("expected 1 initialize fallback call, got %d", initCalls.Load())
	}
	if _, _, ok := reg.Get("mcp__stateful__stateful_tool"); !ok {
		t.Fatalf("expected stateful_tool to be registered after initialize fallback")
	}
}
