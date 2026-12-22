package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"sync"
	"testing"
	"time"
)

func TestHTTPMCPDiscoveryAndRegistrationDeterministicOrder(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	makeServer := func(delay time.Duration, toolNames []string) *httptest.Server {
		return httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if delay > 0 {
				time.Sleep(delay)
			}
			var body struct {
				ID     any    `json:"id"`
				Method string `json:"method"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			w.Header().Set("Content-Type", "application/json")
			tools := make([]map[string]any, 0, len(toolNames))
			for _, tn := range toolNames {
				tools = append(tools, map[string]any{
					"name":        tn,
					"description": "desc " + tn,
					"inputSchema": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"b": map[string]any{"type": "string"},
							"a": map[string]any{"type": "string"},
						},
					},
				})
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result":  map[string]any{"tools": tools},
			})
		}))
	}

	srvZeta := makeServer(12*time.Millisecond, []string{"z_last", "a_first", "m_mid"})
	defer srvZeta.Close()
	srvAlpha := makeServer(2*time.Millisecond, []string{"delta", "beta", "alpha"})
	defer srvAlpha.Close()
	srvMu := makeServer(8*time.Millisecond, []string{"tool_2", "tool_1"})
	defer srvMu.Close()
	srvBeta := makeServer(5*time.Millisecond, []string{"zeta_op", "alpha_op"})
	defer srvBeta.Close()

	cfg := map[string]MCPServerConfig{
		"zeta":  {URL: srvZeta.URL + "/mcp"},
		"alpha": {URL: srvAlpha.URL + "/mcp"},
		"mu":    {URL: srvMu.URL + "/mcp"},
		"beta":  {URL: srvBeta.URL + "/mcp"},
	}

	wantOrder := []string{
		"mcp__alpha__alpha",
		"mcp__alpha__beta",
		"mcp__alpha__delta",
		"mcp__beta__alpha_op",
		"mcp__beta__zeta_op",
		"mcp__mu__tool_1",
		"mcp__mu__tool_2",
		"mcp__zeta__a_first",
		"mcp__zeta__m_mid",
		"mcp__zeta__z_last",
	}

	var baselineJSON []byte
	for i := 0; i < 20; i++ {
		if i%4 == 0 {
			// Periodically exercise cold concurrent goroutine discovery.
			mcpDiscoveryCacheMu.Lock()
			clear(mcpDiscoveryCache)
			mcpDiscoveryCacheMu.Unlock()
		}
		discovered := DiscoverHTTPMCPServers(context.Background(), cfg, false)
		if len(discovered) != 4 {
			t.Fatalf("iter %d: expected 4 servers, got %d", i, len(discovered))
		}
		gotServers := []string{discovered[0].client.Name, discovered[1].client.Name, discovered[2].client.Name, discovered[3].client.Name}
		wantServers := []string{"alpha", "beta", "mu", "zeta"}
		if !reflect.DeepEqual(gotServers, wantServers) {
			t.Fatalf("iter %d: server order = %v, want %v", i, gotServers, wantServers)
		}

		reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		RegisterHTTPMCPTools(reg, discovered)

		defs := reg.Definitions()
		gotNames := make([]string, len(defs))
		for idx, d := range defs {
			gotNames[idx] = d.Name
		}
		if !reflect.DeepEqual(gotNames, wantOrder) {
			t.Fatalf("iter %d: tool order = %v, want %v", i, gotNames, wantOrder)
		}

		raw, err := json.Marshal(defs)
		if err != nil {
			t.Fatalf("iter %d: marshal definitions: %v", i, err)
		}
		if baselineJSON == nil {
			baselineJSON = raw
		} else if !bytes.Equal(raw, baselineJSON) {
			t.Fatalf("iter %d: Definitions() JSON drifted across turns:\ngot:  %s\nwant: %s", i, raw, baselineJSON)
		}
	}

	// Concurrent warm-cache discovery + registration must be race-free and byte-identical.
	var wg sync.WaitGroup
	errCh := make(chan string, 16)
	for g := 0; g < 16; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			discovered := DiscoverHTTPMCPServers(context.Background(), cfg, false)
			// Mutate returned slice to confirm caller gets independent copies from cache.
			if len(discovered) > 0 && len(discovered[0].tools) > 1 {
				discovered[0].tools[0], discovered[0].tools[1] = discovered[0].tools[1], discovered[0].tools[0]
			}
			reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
			RegisterHTTPMCPTools(reg, discovered)
			raw, err := json.Marshal(reg.Definitions())
			if err != nil || !bytes.Equal(raw, baselineJSON) {
				errCh <- string(raw)
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for bad := range errCh {
		t.Fatalf("concurrent Definitions() JSON differed from baseline: %s", bad)
	}
}

func TestRegisterHTTPMCPToolsDefensiveSortDoesNotMutateCaller(t *testing.T) {
	zTools := []discoveredMCPTool{{Name: "z_op"}, {Name: "a_op"}}
	aTools := []discoveredMCPTool{{Name: "b_op"}, {Name: "a_op"}}
	input := []DiscoveredHTTPMCP{
		{client: &HTTPMCPClient{Name: "z-srv"}, tools: zTools},
		{client: &HTTPMCPClient{Name: "a-srv"}, tools: aTools},
	}

	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	RegisterHTTPMCPTools(reg, input)

	gotNames := make([]string, 0, 4)
	for _, d := range reg.Definitions() {
		gotNames = append(gotNames, d.Name)
	}
	wantNames := []string{
		"mcp__a-srv__a_op",
		"mcp__a-srv__b_op",
		"mcp__z-srv__a_op",
		"mcp__z-srv__z_op",
	}
	if !reflect.DeepEqual(gotNames, wantNames) {
		t.Fatalf("registered order = %v, want %v", gotNames, wantNames)
	}

	// Caller slices must remain in their original order.
	if input[0].client.Name != "z-srv" || input[1].client.Name != "a-srv" {
		t.Fatalf("RegisterHTTPMCPTools mutated caller outer slice: %v, %v", input[0].client.Name, input[1].client.Name)
	}
	if zTools[0].Name != "z_op" || zTools[1].Name != "a_op" {
		t.Fatalf("RegisterHTTPMCPTools mutated caller zTools slice: %+v", zTools)
	}
	if aTools[0].Name != "b_op" || aTools[1].Name != "a_op" {
		t.Fatalf("RegisterHTTPMCPTools mutated caller aTools slice: %+v", aTools)
	}
}

func TestStdioMCPPoolDiscoverAndRegisterDeterministicOrder(t *testing.T) {
	pool := NewStdioMCPPool()
	servers := map[string]StdioMCPConfig{
		"zeta-stdio":  {Command: "mock-zeta"},
		"alpha-stdio": {Command: "mock-alpha"},
		"mu-stdio":    {Command: "mock-mu"},
		"beta-stdio":  {Command: "mock-beta"},
	}

	// Pre-populate warm pool entries with intentionally unsorted tools so Discover exercises
	// concurrent map iteration + slice copying without mutating shared pool entries.
	seed := map[string][]discoveredStdioTool{
		"zeta-stdio":  {{Name: "z2"}, {Name: "a1"}, {Name: "m3"}},
		"alpha-stdio": {{Name: "delta"}, {Name: "alpha"}},
		"mu-stdio":    {{Name: "y_cmd"}, {Name: "x_cmd"}},
		"beta-stdio":  {{Name: "run_b"}, {Name: "run_a"}},
	}
	for name, tools := range seed {
		key := stdioPoolKey(name, servers[name])
		pool.entries[key] = &warmStdioEntry{
			client:   &StdioMCPClient{Name: name, closed: make(chan struct{})},
			tools:    tools,
			lastUsed: time.Now(),
		}
	}

	wantOrder := []string{
		"mcp__alpha-stdio__alpha",
		"mcp__alpha-stdio__delta",
		"mcp__beta-stdio__run_a",
		"mcp__beta-stdio__run_b",
		"mcp__mu-stdio__x_cmd",
		"mcp__mu-stdio__y_cmd",
		"mcp__zeta-stdio__a1",
		"mcp__zeta-stdio__m3",
		"mcp__zeta-stdio__z2",
	}

	var baselineJSON []byte
	for i := 0; i < 25; i++ {
		found := pool.Discover(context.Background(), servers, nil)
		if len(found) != 4 {
			t.Fatalf("iter %d: expected 4 stdio servers, got %d", i, len(found))
		}
		gotServers := []string{found[0].client.Name, found[1].client.Name, found[2].client.Name, found[3].client.Name}
		if !reflect.DeepEqual(gotServers, []string{"alpha-stdio", "beta-stdio", "mu-stdio", "zeta-stdio"}) {
			t.Fatalf("iter %d: stdio server order = %v", i, gotServers)
		}

		reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		RegisterStdioMCPTools(reg, found)
		defs := reg.Definitions()
		gotNames := make([]string, len(defs))
		for idx, d := range defs {
			gotNames[idx] = d.Name
		}
		if !reflect.DeepEqual(gotNames, wantOrder) {
			t.Fatalf("iter %d: stdio tool order = %v, want %v", i, gotNames, wantOrder)
		}
		raw, err := json.Marshal(defs)
		if err != nil {
			t.Fatalf("iter %d: marshal definitions: %v", i, err)
		}
		if baselineJSON == nil {
			baselineJSON = raw
		} else if !bytes.Equal(raw, baselineJSON) {
			t.Fatalf("iter %d: stdio Definitions() JSON drifted:\ngot:  %s\nwant: %s", i, raw, baselineJSON)
		}
	}

	// Concurrent Discover calls against the same warm pool must not race on entry.tools.
	var wg sync.WaitGroup
	errCh := make(chan string, 16)
	for g := 0; g < 16; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			found := pool.Discover(context.Background(), servers, nil)
			if len(found) > 0 && len(found[0].tools) > 1 {
				found[0].tools[0], found[0].tools[1] = found[0].tools[1], found[0].tools[0]
			}
			reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
			RegisterStdioMCPTools(reg, found)
			raw, err := json.Marshal(reg.Definitions())
			if err != nil || !bytes.Equal(raw, baselineJSON) {
				errCh <- string(raw)
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for bad := range errCh {
		t.Fatalf("concurrent stdio Definitions() JSON differed: %s", bad)
	}

	// Verify RegisterStdioMCPTools defensive sort does not mutate caller slices.
	callerTools := []discoveredStdioTool{{Name: "z_tool"}, {Name: "a_tool"}}
	callerSlice := []DiscoveredStdioMCP{
		{client: &StdioMCPClient{Name: "srv-b"}, tools: callerTools},
		{client: &StdioMCPClient{Name: "srv-a"}, tools: []discoveredStdioTool{{Name: "b"}, {Name: "a"}}},
	}
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	RegisterStdioMCPTools(reg, callerSlice)
	if callerSlice[0].client.Name != "srv-b" || callerTools[0].Name != "z_tool" {
		t.Fatalf("RegisterStdioMCPTools mutated caller slices: %+v / %+v", callerSlice[0].client.Name, callerTools)
	}
}
