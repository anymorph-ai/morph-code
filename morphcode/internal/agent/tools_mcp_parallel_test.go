package agent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestHTTPMCPRespectsAnnotationsAndParallelizesReadOnlyTools(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	var (
		activeCalls atomic.Int32
		maxParallel atomic.Int32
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
							"name":        "linear_issues",
							"description": "Non-prefix read-only tool with readOnlyHint=true",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
							"annotations": map[string]any{"readOnlyHint": true, "destructiveHint": false},
						},
						{
							"name":        "gmail_inbox",
							"description": "Another non-prefix read-only tool with readOnlyHint=true",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
							"annotations": map[string]any{"readOnlyHint": true, "destructiveHint": false},
						},
						{
							"name":        "get_and_destroy_resource",
							"description": "Prefix looks read-only but destructiveHint=true",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
							"annotations": map[string]any{"readOnlyHint": false, "destructiveHint": true},
						},
						{
							"name":        "morph_plugin_call",
							"description": "Dispatch wrapper",
							"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
							"annotations": map[string]any{"readOnlyHint": false, "destructiveHint": false},
						},
					},
				},
			})
		case "tools/call":
			cur := activeCalls.Add(1)
			for {
				prev := maxParallel.Load()
				if cur <= prev || maxParallel.CompareAndSwap(prev, cur) {
					break
				}
			}
			time.Sleep(60 * time.Millisecond)
			activeCalls.Add(-1)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result": map[string]any{
					"content": []map[string]any{{"type": "text", "text": "ok:" + body.Params.Name}},
				},
			})
		}
	}))
	defer srv.Close()

	reg := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg, map[string]MCPServerConfig{
		"morph-plugins": {URL: srv.URL + "/mcp"},
	}, false)

	// 1. readOnlyHint=true must override missing get_/list_ prefix.
	linDef, _, ok := reg.Get("mcp__morph-plugins__linear_issues")
	if !ok {
		t.Fatal("missing linear_issues tool")
	}
	if !linDef.ReadOnly || linDef.Mutating {
		t.Fatalf("expected linear_issues ReadOnly=true Mutating=false from readOnlyHint, got ReadOnly=%v Mutating=%v", linDef.ReadOnly, linDef.Mutating)
	}

	// 2. destructiveHint=true must override get_ prefix.
	destDef, _, ok := reg.Get("mcp__morph-plugins__get_and_destroy_resource")
	if !ok {
		t.Fatal("missing get_and_destroy_resource tool")
	}
	if destDef.ReadOnly || !destDef.Mutating {
		t.Fatalf("expected destructive tool ReadOnly=false Mutating=true, got ReadOnly=%v Mutating=%v", destDef.ReadOnly, destDef.Mutating)
	}

	// 3. morph_plugin_call targeting read-only tools is parallel-safe; targeting mutating tools is NOT.
	if !isParallelSafeToolCall(reg, ContentBlock{
		Type:      BlockToolCall,
		Name:      "mcp__morph-plugins__morph_plugin_call",
		Arguments: json.RawMessage(`{"name":"gmail_search","arguments":{"query":"invoice"}}`),
	}, model.AccessFullAccess) {
		t.Fatal("expected read-only morph_plugin_call (gmail_search) to be parallel-safe")
	}
	if isParallelSafeToolCall(reg, ContentBlock{
		Type:      BlockToolCall,
		Name:      "mcp__morph-plugins__morph_plugin_call",
		Arguments: json.RawMessage(`{"name":"gmail_send_message","arguments":{"to":"a@b.com"}}`),
	}, model.AccessFullAccess) {
		t.Fatal("expected mutating morph_plugin_call (gmail_send_message) NOT to be parallel-safe")
	}
	if isParallelSafeToolCall(reg, ContentBlock{
		Type:      BlockToolCall,
		Name:      "mcp__morph-plugins__morph_plugin_call",
		Arguments: json.RawMessage(`{"name":"linear_create_issue","arguments":{"title":"x"}}`),
	}, model.AccessFullAccess) {
		t.Fatal("expected mutating morph_plugin_call (linear_create_issue) NOT to be parallel-safe")
	}

	// 4. executeToolBatch runs 4 read-only MCP calls (direct + morph_plugin_call) concurrently.
	calls := []ContentBlock{
		{Type: BlockToolCall, ID: "c1", Name: "mcp__morph-plugins__linear_issues", Arguments: json.RawMessage(`{}`)},
		{Type: BlockToolCall, ID: "c2", Name: "mcp__morph-plugins__gmail_inbox", Arguments: json.RawMessage(`{}`)},
		{Type: BlockToolCall, ID: "c3", Name: "mcp__morph-plugins__morph_plugin_call", Arguments: json.RawMessage(`{"name":"calendar_list_events","arguments":{}}`)},
		{Type: BlockToolCall, ID: "c4", Name: "mcp__morph-plugins__morph_plugin_call", Arguments: json.RawMessage(`{"provider":"slack","tool":"list_conversations","arguments":{}}`)},
	}
	start := time.Now()
	results, _, _, _ := executeToolBatch(context.Background(), LoopConfig{Registry: reg}, model.AccessFullAccess, calls, &SteerQueue{}, LoopCallbacks{})
	elapsed := time.Since(start)

	if len(results) != 4 {
		t.Fatalf("expected 4 results, got %d", len(results))
	}
	if maxParallel.Load() < 4 {
		t.Fatalf("expected all 4 read-only MCP calls to execute in parallel, got maxParallel=%d elapsed=%v", maxParallel.Load(), elapsed)
	}
	t.Logf("morphcode 4 read-only MCP calls elapsed=%v maxParallel=%d", elapsed, maxParallel.Load())
}

func TestStdioMCPRespectsAnnotations(t *testing.T) {
	tTrue := true
	tFalse := false
	reg := NewDefaultRegistry(false)
	RegisterStdioMCPTools(reg, []DiscoveredStdioMCP{{
		client: &StdioMCPClient{Name: "custom"},
		tools: []discoveredStdioTool{
			{
				Name:        "inspect_vault",
				Description: "read-only via annotation",
				Annotations: &mcpToolAnnotations{ReadOnlyHint: &tTrue, DestructiveHint: &tFalse},
			},
			{
				Name:        "read_and_wipe",
				Description: "destructive overrides prefix",
				Annotations: &mcpToolAnnotations{ReadOnlyHint: &tTrue, DestructiveHint: &tTrue},
			},
		},
	}})

	defRO, _, ok := reg.Get("mcp__custom__inspect_vault")
	if !ok || !defRO.ReadOnly || defRO.Mutating {
		t.Fatalf("expected inspect_vault ReadOnly=true Mutating=false, got ok=%v def=%+v", ok, defRO)
	}
	defDest, _, ok := reg.Get("mcp__custom__read_and_wipe")
	if !ok || defDest.ReadOnly || !defDest.Mutating {
		t.Fatalf("expected read_and_wipe ReadOnly=false Mutating=true, got ok=%v def=%+v", ok, defDest)
	}
}
