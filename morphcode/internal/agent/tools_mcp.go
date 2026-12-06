package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// MCPServerConfig matches the mcpServers entry written by SyncCommonHarness (`mcp-servers.json`).
type MCPServerConfig struct {
	URL     string            `json:"url,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
}

type mcpConfigFile struct {
	MCPServers map[string]MCPServerConfig `json:"mcpServers"`
}

// HTTPMCPClient speaks JSON-RPC 2.0 over Streamable HTTP / SSE to user-configured HTTP MCP servers.
type HTTPMCPClient struct {
	Name      string
	URL       string
	Headers   map[string]string
	Client    *http.Client
	mu        sync.Mutex
	sessionID string
	reqID     atomic.Int64
}

func (c *HTTPMCPClient) rpc(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := c.reqID.Add(1)
	if params == nil {
		params = map[string]any{}
	}
	body, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	if err != nil {
		return nil, err
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.URL, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	for k, v := range c.Headers {
		req.Header.Set(k, v)
	}
	c.mu.Lock()
	sid := c.sessionID
	c.mu.Unlock()
	if sid != "" {
		req.Header.Set("Mcp-Session-Id", sid)
	}

	httpClient := c.Client
	if httpClient == nil {
		httpClient = sharedMCPCallClient
	}
	resp, err := httpClient.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	if newSID := strings.TrimSpace(resp.Header.Get("Mcp-Session-Id")); newSID != "" {
		c.mu.Lock()
		c.sessionID = newSID
		c.mu.Unlock()
	}

	raw, err := io.ReadAll(io.LimitReader(resp.Body, 4*1024*1024))
	if err != nil {
		return nil, err
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("MCP %s HTTP %d: %s", c.Name, resp.StatusCode, truncateText(strings.TrimSpace(string(raw)), 300))
	}

	payload := raw
	if strings.Contains(strings.ToLower(resp.Header.Get("Content-Type")), "text/event-stream") {
		var lastData string
		for _, line := range strings.Split(string(raw), "\n") {
			line = strings.TrimSpace(line)
			if strings.HasPrefix(line, "data:") {
				d := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
				if d != "" && d != "[DONE]" {
					lastData = d
				}
			}
		}
		if lastData == "" {
			return json.RawMessage(`{}`), nil
		}
		payload = []byte(lastData)
	}

	var env struct {
		Result json.RawMessage `json:"result"`
		Error  *struct {
			Code    int    `json:"code"`
			Message string `json:"message"`
		} `json:"error"`
	}
	if err := json.Unmarshal(payload, &env); err != nil {
		return nil, fmt.Errorf("MCP %s invalid JSON: %w", c.Name, err)
	}
	if env.Error != nil {
		return nil, fmt.Errorf("MCP %s error (%d): %s", c.Name, env.Error.Code, env.Error.Message)
	}
	return env.Result, nil
}

// DiscoverAndRegisterHTTPMCP loads HTTP MCP servers from mcpConfigPath
// and registers every discovered tool into r as `mcp__<server>__<tool>`.
func DiscoverAndRegisterHTTPMCP(ctx context.Context, r *ToolRegistry, mcpConfigPath string, restrictedNetwork bool) {
	if strings.TrimSpace(mcpConfigPath) == "" {
		return
	}
	raw, err := os.ReadFile(mcpConfigPath)
	if err != nil || len(raw) == 0 {
		return
	}
	var cfg mcpConfigFile
	if err := json.Unmarshal(raw, &cfg); err != nil {
		return
	}
	DiscoverAndRegisterMCPServers(ctx, r, cfg.MCPServers, restrictedNetwork)
}

type discoveredMCPTool struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	InputSchema map[string]any `json:"inputSchema"`
}

type cachedMCPDiscovery struct {
	client    *HTTPMCPClient
	tools     []discoveredMCPTool
	expiresAt time.Time
}

var (
	mcpDiscoveryCacheMu sync.RWMutex
	mcpDiscoveryCache   = map[string]cachedMCPDiscovery{}
)

func mcpDiscoveryCacheKey(name string, sc MCPServerConfig) string {
	var b strings.Builder
	b.WriteString(name)
	b.WriteByte('|')
	b.WriteString(sc.URL)
	if len(sc.Headers) > 0 {
		// Deterministic key over header keys+values (never logged).
		keys := make([]string, 0, len(sc.Headers))
		for k := range sc.Headers {
			keys = append(keys, k)
		}
		// Simple insertion sort for tiny map (typically 1-3 headers).
		for i := 1; i < len(keys); i++ {
			for j := i; j > 0 && keys[j] < keys[j-1]; j-- {
				keys[j], keys[j-1] = keys[j-1], keys[j]
			}
		}
		for _, k := range keys {
			b.WriteByte('|')
			b.WriteString(k)
			b.WriteByte('=')
			b.WriteString(sc.Headers[k])
		}
	}
	return b.String()
}

// DiscoverAndRegisterMCPServers connects to an in-memory map of HTTP MCP servers in parallel
// and registers every discovered tool into r as `mcp__<server>__<tool>`.
// Discovered tool schemas and HTTP MCP sessions are cached for 2 minutes to eliminate per-turn TTFT overhead.
func DiscoverAndRegisterMCPServers(ctx context.Context, r *ToolRegistry, servers map[string]MCPServerConfig, restrictedNetwork bool) {
	if len(servers) == 0 {
		return
	}

	type discovered struct {
		client *HTTPMCPClient
		tools  []discoveredMCPTool
	}

	var wg sync.WaitGroup
	var mu sync.Mutex
	var results []discovered
	now := time.Now()

	for serverName, srv := range servers {
		if strings.TrimSpace(srv.URL) == "" {
			continue
		}
		if restrictedNetwork {
			continue
		}
		cacheKey := mcpDiscoveryCacheKey(serverName, srv)
		mcpDiscoveryCacheMu.RLock()
		cached, hit := mcpDiscoveryCache[cacheKey]
		mcpDiscoveryCacheMu.RUnlock()
		if hit && now.Before(cached.expiresAt) && cached.client != nil && len(cached.tools) > 0 {
			results = append(results, discovered{client: cached.client, tools: cached.tools})
			continue
		}

		wg.Add(1)
		go func(name string, sc MCPServerConfig, key string) {
			defer wg.Done()
			discCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()

			cl := &HTTPMCPClient{Name: name, URL: sc.URL, Headers: sc.Headers, Client: sharedMCPDiscoverClient}
			// Best-effort initialize (some stateless HTTP MCP gateways accept tools/list directly).
			_, _ = cl.rpc(discCtx, "initialize", map[string]any{
				"protocolVersion": "2024-11-05",
				"capabilities":    map[string]any{},
				"clientInfo":      map[string]any{"name": "morphcode", "version": "4.0.0"},
			})
			resRaw, err := cl.rpc(discCtx, "tools/list", map[string]any{})
			if err != nil {
				return
			}
			var listed struct {
				Tools []discoveredMCPTool `json:"tools"`
			}
			if json.Unmarshal(resRaw, &listed) != nil || len(listed.Tools) == 0 {
				return
			}
			cl.Client = sharedMCPCallClient
			mcpDiscoveryCacheMu.Lock()
			if len(mcpDiscoveryCache) > 64 {
				clear(mcpDiscoveryCache)
			}
			mcpDiscoveryCache[key] = cachedMCPDiscovery{
				client:    cl,
				tools:     listed.Tools,
				expiresAt: time.Now().Add(2 * time.Minute),
			}
			mcpDiscoveryCacheMu.Unlock()

			mu.Lock()
			results = append(results, discovered{client: cl, tools: listed.Tools})
			mu.Unlock()
		}(serverName, srv, cacheKey)
	}
	wg.Wait()

	for _, d := range results {
		srvName := d.client.Name
		client := d.client
		for _, t := range d.tools {
			if t.Name == "" {
				continue
			}
			fullName := "mcp__" + srvName + "__" + t.Name
			toolName := t.Name
			desc := strings.TrimSpace(t.Description)
			if desc == "" {
				desc = fmt.Sprintf("MCP tool %s from %s", toolName, srvName)
			}
			schema := t.InputSchema
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			kind := classifyMCPToolKind(srvName, toolName)
			readOnly := isReadOnlyMCPTool(srvName, toolName)

			r.Register(ToolDef{
				Name:        fullName,
				Description: desc,
				Parameters:  schema,
				ReadOnly:    readOnly,
				Mutating:    !readOnly,
				Kind:        kind,
			}, func(callCtx context.Context, _ ToolEnv, rawArgs json.RawMessage) ToolOutput {
				var parsedArgs map[string]any
				if len(rawArgs) > 0 {
					_ = json.Unmarshal(rawArgs, &parsedArgs)
				}
				if parsedArgs == nil {
					parsedArgs = map[string]any{}
				}
				resRaw, err := client.rpc(callCtx, "tools/call", map[string]any{
					"name":      toolName,
					"arguments": parsedArgs,
				})
				if err != nil {
					return toolErr("MCP %s.%s failed: %v", srvName, toolName, err)
				}
				var callRes struct {
					IsError bool `json:"isError"`
					Content []struct {
						Type     string `json:"type"`
						Text     string `json:"text"`
						Data     string `json:"data"`
						MimeType string `json:"mimeType"`
					} `json:"content"`
				}
				if err := json.Unmarshal(resRaw, &callRes); err != nil {
					return toolOK(string(resRaw))
				}
				var blocks []ContentBlock
				for _, item := range callRes.Content {
					switch item.Type {
					case "image":
						if item.Data != "" {
							blocks = append(blocks, ContentBlock{Type: BlockImage, MimeType: item.MimeType, Data: item.Data})
						}
					default:
						if item.Text != "" {
							blocks = append(blocks, ContentBlock{Type: BlockText, Text: item.Text})
						}
					}
				}
				if len(blocks) == 0 {
					blocks = []ContentBlock{{Type: BlockText, Text: string(resRaw)}}
				}
				return ToolOutput{Blocks: blocks, IsError: callRes.IsError}
			})
		}
	}
}

func classifyMCPToolKind(serverName, toolName string) string {
	lower := strings.ToLower(serverName + "__" + toolName)
	if strings.Contains(lower, "web_search") || strings.Contains(lower, "web_fetch") {
		return model.ToolKindWeb
	}
	if strings.Contains(lower, "browser") || strings.Contains(lower, "preview_") {
		return model.ToolKindBrowser
	}
	return model.ToolKindOther
}

func isReadOnlyMCPTool(_ string, toolName string) bool {
	lower := strings.ToLower(toolName)
	for _, prefix := range []string{"get_", "list_", "read_", "search_", "fetch_", "find_", "check_", "status", "snapshot", "query"} {
		if strings.HasPrefix(lower, prefix) || strings.Contains(lower, "_"+prefix) {
			return true
		}
	}
	return false
}
