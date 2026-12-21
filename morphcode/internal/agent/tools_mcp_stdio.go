package agent

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// StdioMCPConfig describes a local command-based MCP server (`command`, `args`, `env`).
type StdioMCPConfig struct {
	Command string
	Args    []string
	Env     map[string]string
}

// StdioMCPClient drives a newline-delimited JSON-RPC 2.0 MCP server over stdin/stdout in pure Go.
type StdioMCPClient struct {
	Name    string
	cmd     *exec.Cmd
	stdin   io.WriteCloser
	mu      sync.Mutex
	writeMu sync.Mutex
	nextID  atomic.Int64
	pending map[int64]chan stdioRPCResp
	closed  chan struct{}
	once    sync.Once
}

type stdioRPCResp struct {
	result json.RawMessage
	err    error
}

// StartStdioMCP spawns a local stdio MCP server and performs the MCP `initialize` handshake.
func StartStdioMCP(ctx context.Context, name string, cfg StdioMCPConfig, buildEnv func([]string) []string) (*StdioMCPClient, error) {
	if strings.TrimSpace(cfg.Command) == "" {
		return nil, errors.New("stdio MCP command is empty")
	}
	binPath, err := exec.LookPath(cfg.Command)
	if err != nil {
		return nil, fmt.Errorf("stdio MCP %s binary %q not found: %w", name, cfg.Command, err)
	}
	cmd := exec.Command(binPath, cfg.Args...)
	env := os.Environ()
	if buildEnv != nil {
		env = buildEnv(env)
	}
	for k, v := range cfg.Env {
		env = append(env, k+"="+v)
	}
	cmd.Env = env

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		_ = stdin.Close()
		return nil, err
	}
	cmd.Stderr = io.Discard

	if err := cmd.Start(); err != nil {
		_ = stdin.Close()
		return nil, fmt.Errorf("start stdio MCP %s: %w", name, err)
	}

	cl := &StdioMCPClient{
		Name:    name,
		cmd:     cmd,
		stdin:   stdin,
		pending: make(map[int64]chan stdioRPCResp),
		closed:  make(chan struct{}),
	}
	go cl.readLoop(stdout)

	initCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	if _, err := cl.Call(initCtx, "initialize", map[string]any{
		"protocolVersion": "2024-11-05",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "morphcode", "version": "0.3.0"},
	}); err != nil {
		cl.Close()
		return nil, fmt.Errorf("initialize stdio MCP %s: %w", name, err)
	}
	_ = cl.notify("notifications/initialized", map[string]any{})
	return cl, nil
}

const maxStdioMCPLineBytes = 36 * 1024 * 1024 // 36 MiB (matches HTTP MCP limit)

func readStdioMCPLine(br *bufio.Reader, maxBytes int) ([]byte, bool, error) {
	var buf []byte
	overflow := false
	for {
		frag, err := br.ReadSlice('\n')
		if err == bufio.ErrBufferFull {
			if !overflow {
				if len(buf)+len(frag) > maxBytes {
					overflow = true
					buf = nil
				} else {
					buf = append(buf, frag...)
				}
			}
			continue
		}
		if !overflow {
			if len(buf)+len(frag) > maxBytes {
				overflow = true
				buf = nil
			} else {
				buf = append(buf, frag...)
			}
		}
		if err == io.EOF {
			if len(buf) == 0 && !overflow {
				return nil, false, io.EOF
			}
			return buf, overflow, nil
		}
		if err != nil {
			return nil, overflow, err
		}
		return buf, overflow, nil
	}
}

func (c *StdioMCPClient) readLoop(stdout io.Reader) {
	defer c.Close()
	br := bufio.NewReaderSize(stdout, 64*1024)
	for {
		rawLine, overflow, err := readStdioMCPLine(br, maxStdioMCPLineBytes)
		if err != nil {
			return
		}
		if overflow {
			continue
		}
		line := strings.TrimSpace(string(rawLine))
		if line == "" || line[0] != '{' {
			continue
		}
		var msg struct {
			ID     *int64          `json:"id"`
			Result json.RawMessage `json:"result"`
			Error  *struct {
				Code    int    `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		if json.Unmarshal([]byte(line), &msg) != nil || msg.ID == nil {
			continue
		}
		c.mu.Lock()
		ch := c.pending[*msg.ID]
		delete(c.pending, *msg.ID)
		c.mu.Unlock()
		if ch != nil {
			if msg.Error != nil {
				ch <- stdioRPCResp{err: fmt.Errorf("MCP %s error (%d): %s", c.Name, msg.Error.Code, msg.Error.Message)}
			} else {
				ch <- stdioRPCResp{result: msg.Result}
			}
		}
	}
}

func (c *StdioMCPClient) notify(method string, params any) error {
	raw, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"method":  method,
		"params":  params,
	})
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	_, err = c.stdin.Write(append(raw, '\n'))
	return err
}

func (c *StdioMCPClient) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := c.nextID.Add(1)
	if params == nil {
		params = map[string]any{}
	}
	raw, err := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	if err != nil {
		return nil, err
	}
	ch := make(chan stdioRPCResp, 1)
	c.mu.Lock()
	select {
	case <-c.closed:
		c.mu.Unlock()
		return nil, errors.New("stdio MCP client closed")
	default:
		c.pending[id] = ch
	}
	c.mu.Unlock()

	c.writeMu.Lock()
	_, writeErr := c.stdin.Write(append(raw, '\n'))
	c.writeMu.Unlock()
	if writeErr != nil {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, writeErr
	}

	select {
	case resp := <-ch:
		return resp.result, resp.err
	case <-c.closed:
		return nil, errors.New("stdio MCP server exited")
	case <-ctx.Done():
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
		return nil, ctx.Err()
	}
}

func (c *StdioMCPClient) Close() {
	c.once.Do(func() {
		if c.closed != nil {
			close(c.closed)
		}
		if c.stdin != nil {
			_ = c.stdin.Close()
		}
		if c.cmd != nil && c.cmd.Process != nil {
			_ = c.cmd.Process.Kill()
			_ = c.cmd.Wait()
		}
	})
}

type discoveredStdioTool struct {
	Name        string              `json:"name"`
	Description string              `json:"description"`
	InputSchema map[string]any      `json:"inputSchema"`
	Annotations *mcpToolAnnotations `json:"annotations,omitempty"`
}

// DiscoveredStdioMCP holds a running stdio MCP client and its discovered tool schemas.
type DiscoveredStdioMCP struct {
	client *StdioMCPClient
	tools  []discoveredStdioTool
}

func sortDiscoveredStdioTools(in []discoveredStdioTool) []discoveredStdioTool {
	if len(in) == 0 {
		return nil
	}
	out := make([]discoveredStdioTool, len(in))
	copy(out, in)
	slices.SortStableFunc(out, func(a, b discoveredStdioTool) int {
		return strings.Compare(a.Name, b.Name)
	})
	return out
}

func sortDiscoveredStdioMCP(in []DiscoveredStdioMCP) []DiscoveredStdioMCP {
	if len(in) == 0 {
		return nil
	}
	out := make([]DiscoveredStdioMCP, 0, len(in))
	for _, d := range in {
		if d.client == nil {
			continue
		}
		out = append(out, DiscoveredStdioMCP{
			client: d.client,
			tools:  sortDiscoveredStdioTools(d.tools),
		})
	}
	slices.SortStableFunc(out, func(a, b DiscoveredStdioMCP) int {
		return strings.Compare(a.client.Name, b.client.Name)
	})
	return out
}

type warmStdioEntry struct {
	client   *StdioMCPClient
	tools    []discoveredStdioTool
	lastUsed time.Time
}

// StdioMCPPool keeps warm stdio MCP child processes (such as `1password-mcp`) alive across turns
// so turns skip per-turn spawn + initialize + tools/list latency.
type StdioMCPPool struct {
	mu       sync.Mutex
	entries  map[string]*warmStdioEntry
	starting map[string]chan struct{}
}

func NewStdioMCPPool() *StdioMCPPool {
	return &StdioMCPPool{
		entries:  make(map[string]*warmStdioEntry),
		starting: make(map[string]chan struct{}),
	}
}

func stdioPoolKey(name string, sc StdioMCPConfig) string {
	var b strings.Builder
	b.WriteString(name)
	b.WriteByte('|')
	b.WriteString(strings.TrimSpace(sc.Command))
	for _, a := range sc.Args {
		b.WriteByte('\x00')
		b.WriteString(a)
	}
	if len(sc.Env) > 0 {
		keys := make([]string, 0, len(sc.Env))
		for k := range sc.Env {
			keys = append(keys, k)
		}
		for i := 1; i < len(keys); i++ {
			for j := i; j > 0 && keys[j] < keys[j-1]; j-- {
				keys[j], keys[j-1] = keys[j-1], keys[j]
			}
		}
		for _, k := range keys {
			b.WriteByte('|')
			b.WriteString(k)
			b.WriteByte('=')
			b.WriteString(sc.Env[k])
		}
	}
	return b.String()
}

func (p *StdioMCPPool) acquireOne(ctx context.Context, name string, sc StdioMCPConfig, buildEnv func([]string) []string) (*warmStdioEntry, error) {
	key := stdioPoolKey(name, sc)
	for {
		p.mu.Lock()
		if p.entries == nil {
			p.entries = make(map[string]*warmStdioEntry)
		}
		if p.starting == nil {
			p.starting = make(map[string]chan struct{})
		}
		if e, ok := p.entries[key]; ok && e != nil && e.client != nil {
			select {
			case <-e.client.closed:
				delete(p.entries, key)
			default:
				e.lastUsed = time.Now()
				p.mu.Unlock()
				return e, nil
			}
		}
		if waitCh, inFlight := p.starting[key]; inFlight {
			p.mu.Unlock()
			select {
			case <-waitCh:
				continue
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		done := make(chan struct{})
		p.starting[key] = done
		p.mu.Unlock()

		cl, err := StartStdioMCP(ctx, name, sc, buildEnv)
		var listed struct {
			Tools []discoveredStdioTool `json:"tools"`
		}
		if err == nil {
			listCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			resRaw, listErr := cl.Call(listCtx, "tools/list", map[string]any{})
			cancel()
			if listErr != nil || json.Unmarshal(resRaw, &listed) != nil || len(listed.Tools) == 0 {
				cl.Close()
				if listErr != nil {
					err = listErr
				} else {
					err = errors.New("stdio MCP returned no tools")
				}
			}
		}

		p.mu.Lock()
		delete(p.starting, key)
		var entry *warmStdioEntry
		if err == nil {
			entry = &warmStdioEntry{
				client:   cl,
				tools:    sortDiscoveredStdioTools(listed.Tools),
				lastUsed: time.Now(),
			}
			p.entries[key] = entry
		}
		close(done)
		p.mu.Unlock()
		return entry, err
	}
}

// Discover acquires warm (or freshly started) stdio MCP servers in parallel without mutating any ToolRegistry.
func (p *StdioMCPPool) Discover(ctx context.Context, servers map[string]StdioMCPConfig, buildEnv func([]string) []string) []DiscoveredStdioMCP {
	if len(servers) == 0 {
		return nil
	}
	var mu sync.Mutex
	var found []DiscoveredStdioMCP
	var wg sync.WaitGroup
	for srvName, cfg := range servers {
		if strings.TrimSpace(cfg.Command) == "" {
			continue
		}
		wg.Add(1)
		go func(name string, sc StdioMCPConfig) {
			defer wg.Done()
			entry, err := p.acquireOne(ctx, name, sc, buildEnv)
			if err != nil || entry == nil {
				return
			}
			mu.Lock()
			found = append(found, DiscoveredStdioMCP{client: entry.client, tools: entry.tools})
			mu.Unlock()
		}(srvName, cfg)
	}
	wg.Wait()
	return sortDiscoveredStdioMCP(found)
}

// EvictIdle shuts down pooled stdio MCP processes idle longer than maxIdle.
func (p *StdioMCPPool) EvictIdle(maxIdle time.Duration) int {
	if p == nil || maxIdle <= 0 {
		return 0
	}
	cutoff := time.Now().Add(-maxIdle)
	var toClose []*StdioMCPClient
	p.mu.Lock()
	for k, e := range p.entries {
		if e == nil || e.client == nil || e.lastUsed.Before(cutoff) {
			if e != nil && e.client != nil {
				toClose = append(toClose, e.client)
			}
			delete(p.entries, k)
		}
	}
	p.mu.Unlock()
	for _, cl := range toClose {
		cl.Close()
	}
	return len(toClose)
}

// Close shuts down all warm stdio MCP processes held by the pool.
func (p *StdioMCPPool) Close() {
	if p == nil {
		return
	}
	p.mu.Lock()
	entries := p.entries
	p.entries = make(map[string]*warmStdioEntry)
	p.mu.Unlock()
	for _, e := range entries {
		if e != nil && e.client != nil {
			e.client.Close()
		}
	}
}

// RegisterStdioMCPTools registers discovered stdio MCP tools into r in deterministic order
// without mutating caller slices.
func RegisterStdioMCPTools(r *ToolRegistry, found []DiscoveredStdioMCP) {
	sorted := sortDiscoveredStdioMCP(found)
	for _, d := range sorted {
		srvName := d.client.Name
		client := d.client
		for _, t := range d.tools {
			if t.Name == "" {
				continue
			}
			fullName := formatMCPToolName(srvName, t.Name)
			toolName := t.Name
			desc := strings.TrimSpace(t.Description)
			if desc == "" {
				desc = fmt.Sprintf("MCP tool %s from %s", toolName, srvName)
			}
			schema := t.InputSchema
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			readOnly := resolveMCPToolReadOnly(srvName, toolName, t.Annotations)
			r.Register(ToolDef{
				Name:        fullName,
				Description: desc,
				Parameters:  schema,
				ReadOnly:    readOnly,
				Mutating:    !readOnly,
				Kind:        classifyMCPToolKind(srvName, toolName),
			}, func(callCtx context.Context, _ ToolEnv, rawArgs json.RawMessage) ToolOutput {
				var parsed map[string]any
				if len(rawArgs) > 0 {
					_ = json.Unmarshal(rawArgs, &parsed)
				}
				if parsed == nil {
					parsed = map[string]any{}
				}
				resRaw, err := client.Call(callCtx, "tools/call", map[string]any{
					"name":      toolName,
					"arguments": parsed,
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
					return toolOK(capMCPToolText(srvName, toolName, string(resRaw)))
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
							blocks = append(blocks, ContentBlock{Type: BlockText, Text: capMCPToolText(srvName, toolName, item.Text)})
						}
					}
				}
				if len(blocks) == 0 {
					blocks = []ContentBlock{{Type: BlockText, Text: capMCPToolText(srvName, toolName, string(resRaw))}}
				}
				return ToolOutput{Blocks: blocks, IsError: callRes.IsError}
			})
		}
	}
}

// DiscoverAndRegisterStdioMCP launches configured stdio MCP servers, registers their tools into r,
// and returns a cleanup function that shuts down all spawned stdio MCP processes when the turn ends.
func DiscoverAndRegisterStdioMCP(ctx context.Context, r *ToolRegistry, servers map[string]StdioMCPConfig, buildEnv func([]string) []string) func() {
	if len(servers) == 0 {
		return func() {}
	}
	var mu sync.Mutex
	var clients []*StdioMCPClient
	var found []DiscoveredStdioMCP
	var wg sync.WaitGroup

	for srvName, cfg := range servers {
		if strings.TrimSpace(cfg.Command) == "" {
			continue
		}
		wg.Add(1)
		go func(name string, sc StdioMCPConfig) {
			defer wg.Done()
			cl, err := StartStdioMCP(ctx, name, sc, buildEnv)
			if err != nil {
				return
			}
			listCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
			defer cancel()
			resRaw, err := cl.Call(listCtx, "tools/list", map[string]any{})
			if err != nil {
				cl.Close()
				return
			}
			var listed struct {
				Tools []discoveredStdioTool `json:"tools"`
			}
			if json.Unmarshal(resRaw, &listed) != nil || len(listed.Tools) == 0 {
				cl.Close()
				return
			}
			mu.Lock()
			clients = append(clients, cl)
			found = append(found, DiscoveredStdioMCP{client: cl, tools: listed.Tools})
			mu.Unlock()
		}(srvName, cfg)
	}
	wg.Wait()

	RegisterStdioMCPTools(r, found)

	return func() {
		for _, cl := range clients {
			cl.Close()
		}
	}
}
