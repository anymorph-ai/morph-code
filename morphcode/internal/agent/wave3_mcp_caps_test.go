package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"
)

type wave3RoundTripFunc func(*http.Request) (*http.Response, error)

func (f wave3RoundTripFunc) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

func jsonHTTPResponse(body any) *http.Response {
	raw, _ := json.Marshal(body)
	return &http.Response{
		StatusCode: http.StatusOK,
		Header:     http.Header{"Content-Type": []string{"application/json"}},
		Body:       io.NopCloser(bytes.NewReader(raw)),
	}
}

func TestWave3CapMCPToolText32KBBudgetSpill0600AndUTF8(t *testing.T) {
	if maxMCPToolTextBytes != 32*1024 {
		t.Fatalf("maxMCPToolTextBytes = %d, want %d", maxMCPToolTextBytes, 32*1024)
	}

	// Small payload (<= 32KB) passes through untouched without spilling.
	small := strings.Repeat("가나다abc\n", 100)
	if got := capMCPToolText("querying", "get_task", small); got != small {
		t.Fatalf("small payload was modified: len=%d want=%d", len(got), len(small))
	}

	// Oversized multibyte payload (> 32KB) is capped <= 32KB, valid UTF-8, preserves head+tail,
	// and spills full content to a 0600 morphcode-mcp-*.txt temp file.
	big := "HEAD-START-MARKER\n" + strings.Repeat("가나다라마바사🚀0123456789\n", 2500) + "\nTAIL-END-MARKER"
	if len(big) <= maxMCPToolTextBytes {
		t.Fatalf("fixture too small: %d", len(big))
	}
	capped := capMCPToolText("querying", "get_task", big)
	if len(capped) > maxMCPToolTextBytes {
		t.Fatalf("capped MCP text exceeded 32KB budget: got %d > %d", len(capped), maxMCPToolTextBytes)
	}
	if !utf8.ValidString(capped) {
		t.Fatalf("capped MCP text split a UTF-8 rune")
	}
	if !strings.Contains(capped, "HEAD-START-MARKER") || !strings.Contains(capped, "TAIL-END-MARKER") {
		t.Fatalf("expected balanced head/tail markers preserved")
	}
	re := regexp.MustCompile(`saved to ([^;\n]+)`)
	m := re.FindStringSubmatch(capped)
	if len(m) < 2 {
		t.Fatalf("expected spilled temp file path in notice, got tail: %s", capped[max(0, len(capped)-300):])
	}
	spilledPath := strings.TrimSpace(m[1])
	t.Cleanup(func() { _ = os.Remove(spilledPath) })

	if !strings.HasPrefix(filepath.Base(spilledPath), "morphcode-mcp-") {
		t.Fatalf("expected morphcode-mcp-*.txt temp file prefix, got %s", spilledPath)
	}
	info, err := os.Stat(spilledPath)
	if err != nil {
		t.Fatalf("stat spilled file %s: %v", spilledPath, err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("spilled file permissions = %04o, want 0600", perm)
	}
	raw, err := os.ReadFile(spilledPath)
	if err != nil {
		t.Fatalf("read spilled file: %v", err)
	}
	if string(raw) != big {
		t.Fatalf("spilled content mismatch: got %d bytes want %d", len(raw), len(big))
	}
}

func TestWave3CapMCPMultiBlockEnforcesCombined32KBBudget(t *testing.T) {
	extractSpillPath := func(s string) string {
		re := regexp.MustCompile(`saved to ([^;\n]+)`)
		if m := re.FindStringSubmatch(s); len(m) >= 2 {
			return strings.TrimSpace(m[1])
		}
		return ""
	}

	t.Run("multiple_text_blocks_each_under_32KB_cannot_bypass_combined_cap", func(t *testing.T) {
		b1 := "BLOCK1-HEAD\n" + strings.Repeat("한글블록1-", 1800)
		b2 := "BLOCK2-MID\n" + strings.Repeat("한글블록2-", 1800)
		b3 := strings.Repeat("한글블록3-", 1800) + "\nBLOCK3-TAIL"
		if len(b1) >= maxMCPToolTextBytes || len(b2) >= maxMCPToolTextBytes || len(b3) >= maxMCPToolTextBytes {
			t.Fatalf("each individual block must be < 32KB: %d %d %d", len(b1), len(b2), len(b3))
		}
		if len(b1)+len(b2)+len(b3) <= maxMCPToolTextBytes {
			t.Fatalf("combined blocks must exceed 32KB")
		}

		client := &HTTPMCPClient{
			Name: "multiblock",
			URL:  "https://mcp.example/multiblock",
			Client: &http.Client{Transport: wave3RoundTripFunc(func(r *http.Request) (*http.Response, error) {
				var req struct {
					ID any `json:"id"`
				}
				_ = json.NewDecoder(r.Body).Decode(&req)
				return jsonHTTPResponse(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result": map[string]any{
						"content": []map[string]any{
							{"type": "text", "text": b1},
							{"type": "text", "text": b2},
							{"type": "text", "text": b3},
						},
					},
				}), nil
			})},
		}

		reg := NewDefaultRegistry(false)
		RegisterHTTPMCPTools(reg, []DiscoveredHTTPMCP{{
			client: client,
			tools:  []discoveredMCPTool{{Name: "fetch_many"}},
		}})
		_, handler, ok := reg.Get("mcp__multiblock__fetch_many")
		if !ok {
			t.Fatal("missing mcp__multiblock__fetch_many")
		}

		out := handler(context.Background(), ToolEnv{}, json.RawMessage(`{}`))
		if out.IsError {
			t.Fatalf("unexpected error: %s", out.Text())
		}
		totalBytes := 0
		for _, blk := range out.Blocks {
			if blk.Type == BlockText {
				totalBytes += len(blk.Text)
				if !utf8.ValidString(blk.Text) {
					t.Fatalf("invalid UTF-8 in capped block")
				}
			}
		}
		if totalBytes > maxMCPToolTextBytes {
			t.Fatalf("combined multi-block text exceeded 32KB budget: got %d > %d", totalBytes, maxMCPToolTextBytes)
		}
		joined := out.Text()
		if !strings.Contains(joined, "BLOCK1-HEAD") || !strings.Contains(joined, "BLOCK3-TAIL") {
			t.Fatalf("expected head of block 1 and tail of block 3 preserved")
		}
		spilledPath := extractSpillPath(joined)
		if spilledPath == "" {
			t.Fatalf("expected spill path in multi-block output")
		}
		t.Cleanup(func() { _ = os.Remove(spilledPath) })
		raw, err := os.ReadFile(spilledPath)
		if err != nil {
			t.Fatalf("read spilled file: %v", err)
		}
		wantFull := b1 + "\n" + b2 + "\n" + b3
		if string(raw) != wantFull {
			t.Fatalf("spilled full content mismatch: got %d bytes want %d", len(raw), len(wantFull))
		}
	})

	t.Run("interleaved_image_preserved_and_total_text_capped", func(t *testing.T) {
		t1 := "PRE-IMG\n" + strings.Repeat("가나다라", 1800)  // ~21KB
		t2 := strings.Repeat("마바사아", 1800) + "\nPOST-IMG" // ~21KB
		blocks := []ContentBlock{
			{Type: BlockText, Text: t1},
			{Type: BlockImage, MimeType: "image/png", Data: "iVBORw0KGgo="},
			{Type: BlockText, Text: t2},
		}
		capped := capMCPContentBlocks("browser", "snapshot", blocks)
		imgCount := 0
		totalText := 0
		var spillPath string
		for _, blk := range capped {
			switch blk.Type {
			case BlockImage:
				imgCount++
				if blk.Data != "iVBORw0KGgo=" {
					t.Fatalf("image data altered: %q", blk.Data)
				}
			case BlockText:
				totalText += len(blk.Text)
				if !utf8.ValidString(blk.Text) {
					t.Fatalf("invalid UTF-8 in interleaved capped text block")
				}
				if p := extractSpillPath(blk.Text); p != "" {
					spillPath = p
				}
			}
		}
		if imgCount != 1 {
			t.Fatalf("expected 1 preserved image block, got %d", imgCount)
		}
		if totalText > maxMCPToolTextBytes {
			t.Fatalf("combined interleaved text exceeded 32KB: got %d > %d", totalText, maxMCPToolTextBytes)
		}
		if spillPath == "" {
			t.Fatalf("expected spill file path in interleaved capped output")
		}
		t.Cleanup(func() { _ = os.Remove(spillPath) })
		info, err := os.Stat(spillPath)
		if err != nil || info.Mode().Perm() != 0o600 {
			t.Fatalf("expected 0600 spill file, err=%v mode=%v", err, info.Mode())
		}
	})

	t.Run("multi_block_under_budget_untouched", func(t *testing.T) {
		blocks := []ContentBlock{
			{Type: BlockText, Text: strings.Repeat("a", 8000)},
			{Type: BlockText, Text: strings.Repeat("b", 8000)},
		}
		out := capMCPContentBlocks("srv", "tool", blocks)
		if len(out) != 2 || len(out[0].Text) != 8000 || len(out[1].Text) != 8000 {
			t.Fatalf("under-budget multi-block output should stay untouched")
		}
	})
}

func TestWave3MorphPluginSearchCachesSchemasAndCompactsOutput(t *testing.T) {
	defaultPluginSchemaCache.clear()
	t.Cleanup(defaultPluginSchemaCache.clear)

	// Build a realistic 20-tool morph_plugin_search JSON response (>20KB raw).
	toolsList := make([]map[string]any, 0, 20)
	for i := 0; i < 20; i++ {
		name := fmt.Sprintf("linear_tool_%02d", i+1)
		if i == 0 {
			name = "linear_create_issue"
		}
		if i == 19 {
			name = "linear_archive_issue"
		}
		toolsList = append(toolsList, map[string]any{
			"name":        name,
			"description": fmt.Sprintf("Perform operation %d on Linear workspace issues.\nDetailed usage notes: %s", i+1, strings.Repeat("extra verbose schema docs ", 15)),
			"readOnly":    i%2 == 0,
			"inputSchema": map[string]any{
				"type":                 "object",
				"additionalProperties": false,
				"required":             []string{"team_id", "title"},
				"properties": map[string]any{
					"team_id":  map[string]any{"type": "string", "description": strings.Repeat("UUID of Linear team ", 10)},
					"title":    map[string]any{"type": "string", "description": strings.Repeat("Issue title text ", 10)},
					"priority": map[string]any{"type": "integer", "description": "0=none, 1=urgent, 2=high, 3=normal, 4=low"},
					"labels":   map[string]any{"type": "array", "items": map[string]any{"type": "string"}},
					"state":    map[string]any{"type": "string", "enum": []string{"todo", "in_progress", "done"}},
				},
			},
		})
	}
	rawSearchPayload, _ := json.Marshal(map[string]any{
		"total_tools": 142,
		"providers":   map[string]int{"linear": 20, "github": 35, "google": 18},
		"matched":     25,
		"returned":    20,
		"tools":       toolsList,
		"hint":        `Invoke any tool via morph_plugin_call with { "name": "<tool_name>", "arguments": { ... } }.`,
	})
	if len(rawSearchPayload) < 16*1024 {
		t.Fatalf("expected large raw search fixture >16KB, got %d", len(rawSearchPayload))
	}

	var remoteCalls atomic.Int32
	serverURL := "https://morph.example/v1/mcp/wave3-search"
	makeClient := func(token string) *HTTPMCPClient {
		return &HTTPMCPClient{
			Name:    MorphPluginsServerName,
			URL:     serverURL,
			Headers: map[string]string{"Authorization": "Bearer " + token},
			Client: &http.Client{Transport: wave3RoundTripFunc(func(r *http.Request) (*http.Response, error) {
				var req struct {
					ID     any `json:"id"`
					Params struct {
						Name string `json:"name"`
					} `json:"params"`
				}
				_ = json.NewDecoder(r.Body).Decode(&req)
				remoteCalls.Add(1)
				if req.Params.Name == "morph_plugin_search" {
					return jsonHTTPResponse(map[string]any{
						"jsonrpc": "2.0",
						"id":      req.ID,
						"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": string(rawSearchPayload)}}},
					}), nil
				}
				return jsonHTTPResponse(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": `{"ok":true}`}}},
				}), nil
			})},
		}
	}

	// Turn 1: call morph_plugin_search -> compact output + all 20 schemas cached.
	reg1 := NewDefaultRegistry(false)
	RegisterHTTPMCPTools(reg1, []DiscoveredHTTPMCP{{
		client: makeClient("token-turn-1"),
		tools: []discoveredMCPTool{
			{Name: "morph_plugin_search"},
			{Name: "morph_plugin_call"},
		},
	}})
	_, searchHandler, ok := reg1.Get("mcp__morph-plugins__morph_plugin_search")
	if !ok {
		t.Fatal("missing morph_plugin_search")
	}
	out := searchHandler(context.Background(), ToolEnv{}, json.RawMessage(`{"provider":"linear"}`))
	if out.IsError {
		t.Fatalf("unexpected search error: %s", out.Text())
	}
	txt := out.Text()
	if len(txt) > maxCompactPluginSearchBytes {
		t.Fatalf("compact morph_plugin_search exceeded 8KB: got %d", len(txt))
	}
	if len(txt) >= len(rawSearchPayload)/3 {
		t.Fatalf("expected dramatic compaction from %d bytes, got %d bytes", len(rawSearchPayload), len(txt))
	}
	if !utf8.ValidString(txt) {
		t.Fatalf("compact morph_plugin_search output is not valid UTF-8")
	}
	for _, want := range []string{
		"total_tools=142",
		"matched=25",
		"returned=20",
		"linear_create_issue(team_id: string, title: string, labels?: string[], priority?: integer, state?: todo|in_progress|done)",
		"+5 more returned tools omitted",
		"cached locally",
	} {
		if !strings.Contains(txt, want) {
			t.Fatalf("compact morph_plugin_search output missing %q:\n%s", want, txt)
		}
	}
	// Tool #20 (beyond the 15-tool display cap) must NOT appear in display, yet MUST be cached for Turn 2 validation!
	if strings.Contains(txt, "linear_archive_issue(") {
		t.Fatalf("expected display capped at 15 tools, but found 20th tool linear_archive_issue in:\n%s", txt)
	}

	// Turn 2 (new registry + rotated bearer token): tool #20 schema is STILL cached and validates locally with 0 RPC!
	reg2 := NewDefaultRegistry(false)
	RegisterHTTPMCPTools(reg2, []DiscoveredHTTPMCP{{
		client: makeClient("token-turn-2"),
		tools: []discoveredMCPTool{
			{Name: "morph_plugin_search"},
			{Name: "morph_plugin_call"},
		},
	}})
	_, callHandler2, ok := reg2.Get("mcp__morph-plugins__morph_plugin_call")
	if !ok {
		t.Fatal("missing morph_plugin_call on Turn 2")
	}
	beforeCalls := remoteCalls.Load()
	badTurn2 := callHandler2(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"linear_archive_issue","arguments":{}}`))
	if !badTurn2.IsError {
		t.Fatalf("expected Turn 2 local validation error for cached 20th tool, got ok: %s", badTurn2.Text())
	}
	if remoteCalls.Load() != beforeCalls {
		t.Fatalf("Turn 2 local validation wasted a remote RPC (%d -> %d)", beforeCalls, remoteCalls.Load())
	}
	if !strings.Contains(badTurn2.Text(), "team_id") || !strings.Contains(badTurn2.Text(), "title") {
		t.Fatalf("expected missing required fields in Turn 2 error, got: %s", badTurn2.Text())
	}
}

func TestWave3MorphPluginCallAutoWrapsMisplacedArgsAndValidatesLocally(t *testing.T) {
	defaultPluginSchemaCache.clear()
	t.Cleanup(defaultPluginSchemaCache.clear)

	var (
		mu             sync.Mutex
		remoteRPCs     int
		seenCallParams []map[string]any
	)

	searchJSON, _ := json.Marshal(map[string]any{
		"total_tools": 2,
		"matched":     2,
		"returned":    2,
		"tools": []map[string]any{
			{
				"name":        "linear_create_issue",
				"description": "Create a Linear issue",
				"inputSchema": map[string]any{
					"type":                 "object",
					"additionalProperties": false,
					"required":             []string{"team_id", "title"},
					"properties": map[string]any{
						"team_id":  map[string]any{"type": "string"},
						"title":    map[string]any{"type": "string"},
						"priority": map[string]any{"type": "integer"},
					},
				},
			},
			{
				"name":        "gmail_search",
				"description": "Search Gmail messages",
				"inputSchema": map[string]any{
					"type":     "object",
					"required": []string{"query"},
					"properties": map[string]any{
						"query":       map[string]any{"type": "string"},
						"account":     map[string]any{"type": "string"},
						"max_results": map[string]any{"type": "integer"},
					},
				},
			},
		},
	})

	client := &HTTPMCPClient{
		Name: MorphPluginsServerName,
		URL:  "https://morph.example/v1/mcp/wave3-call",
		Client: &http.Client{Transport: wave3RoundTripFunc(func(r *http.Request) (*http.Response, error) {
			var req struct {
				ID     any `json:"id"`
				Params struct {
					Name      string         `json:"name"`
					Arguments map[string]any `json:"arguments"`
				} `json:"params"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			if req.Params.Name == "morph_plugin_search" {
				return jsonHTTPResponse(map[string]any{
					"jsonrpc": "2.0",
					"id":      req.ID,
					"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": string(searchJSON)}}},
				}), nil
			}
			mu.Lock()
			remoteRPCs++
			seenCallParams = append(seenCallParams, req.Params.Arguments)
			mu.Unlock()
			return jsonHTTPResponse(map[string]any{
				"jsonrpc": "2.0",
				"id":      req.ID,
				"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": `{"ok":true}`}}},
			}), nil
		})},
	}

	reg := NewDefaultRegistry(false)
	RegisterHTTPMCPTools(reg, []DiscoveredHTTPMCP{{
		client: client,
		tools: []discoveredMCPTool{
			{Name: "morph_plugin_search"},
			{Name: "morph_plugin_call"},
		},
	}})
	_, searchFn, _ := reg.Get("mcp__morph-plugins__morph_plugin_search")
	_, callFn, _ := reg.Get("mcp__morph-plugins__morph_plugin_call")

	// Seed schema cache via morph_plugin_search.
	if out := searchFn(context.Background(), ToolEnv{}, json.RawMessage(`{}`)); out.IsError {
		t.Fatalf("search failed: %s", out.Text())
	}

	// 1. Misplaced top-level params are auto-wrapped cleanly into `arguments`.
	out1 := callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"gmail_search","query":"invoice","max_results":5}`))
	if out1.IsError {
		t.Fatalf("auto-wrapped call failed: %s", out1.Text())
	}
	mu.Lock()
	if remoteRPCs != 1 {
		t.Fatalf("expected 1 remote RPC, got %d", remoteRPCs)
	}
	got1 := seenCallParams[0]
	mu.Unlock()
	if _, leaked := got1["query"]; leaked {
		t.Fatalf("top-level misplaced key 'query' was not removed: %+v", got1)
	}
	inner1, _ := got1["arguments"].(map[string]any)
	if inner1["query"] != "invoice" || inner1["max_results"] != float64(5) {
		t.Fatalf("auto-wrapped arguments unexpected: %+v", inner1)
	}

	// 2. Auto-wrapping merges extra top-level keys without overwriting existing keys inside `arguments`.
	out2 := callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"gmail_search","arguments":{"query":"keep-inner"},"query":"ignore-top","account":"aaron@anymorph.ai"}`))
	if out2.IsError {
		t.Fatalf("merge auto-wrap failed: %s", out2.Text())
	}
	mu.Lock()
	got2 := seenCallParams[1]
	mu.Unlock()
	inner2, _ := got2["arguments"].(map[string]any)
	if inner2["query"] != "keep-inner" || inner2["account"] != "aaron@anymorph.ai" {
		t.Fatalf("existing arguments key was overwritten or extra key missing: %+v", inner2)
	}
	if _, leaked := got2["account"]; leaked {
		t.Fatalf("extra key leaked at top level: %+v", got2)
	}

	// 3. Missing required fields fail locally in 1-2 lines WITHOUT hitting remote server.
	mu.Lock()
	callsBefore := remoteRPCs
	mu.Unlock()
	outMissing := callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"linear_create_issue","arguments":{"priority":1}}`))
	if !outMissing.IsError {
		t.Fatalf("expected local validation error for missing required fields")
	}
	mu.Lock()
	callsAfterMissing := remoteRPCs
	mu.Unlock()
	if callsAfterMissing != callsBefore {
		t.Fatalf("missing-required validation hit remote server (%d -> %d)", callsBefore, callsAfterMissing)
	}
	errText := outMissing.Text()
	if len(errText) > maxLocalValidationErrBytes {
		t.Fatalf("local validation error too verbose (%d bytes): %s", len(errText), errText)
	}
	if strings.Count(errText, "\n") > 2 {
		t.Fatalf("expected 1-2 line compact error, got:\n%s", errText)
	}
	for _, want := range []string{"missing required", "team_id", "title", "linear_create_issue(team_id: string, title: string, priority?: integer)"} {
		if !strings.Contains(errText, want) {
			t.Fatalf("validation error missing %q:\n%s", want, errText)
		}
	}

	// 4. Unknown top-level parameter when additionalProperties == false fails locally WITHOUT hitting remote server.
	outUnknown := callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"linear_create_issue","arguments":{"team_id":"ENG","title":"Bug","wrong_param":123}}`))
	if !outUnknown.IsError {
		t.Fatalf("expected local validation error for unknown param when additionalProperties=false")
	}
	mu.Lock()
	callsAfterUnknown := remoteRPCs
	mu.Unlock()
	if callsAfterUnknown != callsBefore {
		t.Fatalf("unknown-param validation hit remote server (%d -> %d)", callsBefore, callsAfterUnknown)
	}
	if !strings.Contains(outUnknown.Text(), "unknown param(s): wrong_param") {
		t.Fatalf("expected unknown param name in error, got: %s", outUnknown.Text())
	}

	// 5. Misplaced required args auto-wrap BEFORE validation, so valid misplaced args succeed!
	outWrappedValid := callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"linear_create_issue","team_id":"ENG","title":"Fix caps"}`))
	if outWrappedValid.IsError {
		t.Fatalf("expected misplaced valid required args to auto-wrap and succeed, got: %s", outWrappedValid.Text())
	}
	mu.Lock()
	if remoteRPCs != callsBefore+1 {
		t.Fatalf("expected remote RPC after valid auto-wrapped call, got %d", remoteRPCs)
	}
	mu.Unlock()

	// 6. TTL expiry check and race-free concurrent usage.
	cache := newPluginSchemaCache()
	now := time.Now()
	s, ok := parsePluginToolSchema("demo", "desc", map[string]any{"required": []string{"x"}}, now)
	if !ok {
		t.Fatal("parsePluginToolSchema failed")
	}
	cache.put("scope", s, now)
	if _, hit := cache.get("scope", "demo", now.Add(pluginSchemaCacheTTL-time.Second)); !hit {
		t.Fatal("expected cache hit before TTL")
	}
	if _, hit := cache.get("scope", "demo", now.Add(pluginSchemaCacheTTL+time.Second)); hit {
		t.Fatal("expected cache miss after TTL")
	}

	var wg sync.WaitGroup
	for g := 0; g < 8; g++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			if i%2 == 0 {
				_ = searchFn(context.Background(), ToolEnv{}, json.RawMessage(`{}`))
			} else {
				_ = callFn(context.Background(), ToolEnv{}, json.RawMessage(`{"name":"linear_create_issue","arguments":{}}`))
			}
		}(g)
	}
	wg.Wait()
}
