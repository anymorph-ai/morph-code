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

func (c *StdioMCPClient) readLoop(stdout io.Reader) {
	defer c.Close()
	sc := bufio.NewScanner(stdout)
	sc.Buffer(make([]byte, 32*1024), 4*1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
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
		close(c.closed)
		_ = c.stdin.Close()
		if c.cmd != nil && c.cmd.Process != nil {
			_ = c.cmd.Process.Kill()
			_ = c.cmd.Wait()
		}
	})
}

// DiscoverAndRegisterStdioMCP launches configured stdio MCP servers, registers their tools into r,
// and returns a cleanup function that shuts down all spawned stdio MCP processes when the turn ends.
func DiscoverAndRegisterStdioMCP(ctx context.Context, r *ToolRegistry, servers map[string]StdioMCPConfig, buildEnv func([]string) []string) func() {
	if len(servers) == 0 {
		return func() {}
	}
	var mu sync.Mutex
	var clients []*StdioMCPClient
	var wg sync.WaitGroup

	type discovered struct {
		client *StdioMCPClient
		tools  []struct {
			Name        string         `json:"name"`
			Description string         `json:"description"`
			InputSchema map[string]any `json:"inputSchema"`
		}
	}
	var found []discovered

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
				Tools []struct {
					Name        string         `json:"name"`
					Description string         `json:"description"`
					InputSchema map[string]any `json:"inputSchema"`
				} `json:"tools"`
			}
			if json.Unmarshal(resRaw, &listed) != nil || len(listed.Tools) == 0 {
				cl.Close()
				return
			}
			mu.Lock()
			clients = append(clients, cl)
			found = append(found, discovered{client: cl, tools: listed.Tools})
			mu.Unlock()
		}(srvName, cfg)
	}
	wg.Wait()

	for _, d := range found {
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
			readOnly := isReadOnlyMCPTool(srvName, toolName)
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

	return func() {
		for _, cl := range clients {
			cl.Close()
		}
	}
}
