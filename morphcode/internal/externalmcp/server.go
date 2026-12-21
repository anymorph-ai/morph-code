// Package externalmcp implements a newline-delimited JSON-RPC 2.0 stdio MCP
// server that exposes Morph Code threads to external agents.
package externalmcp

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"

	"github.com/anymorph-ai/morph-code/morphcode/internal/morphcli"
)

// ProtocolVersion is the MCP protocol revision this server speaks.
const ProtocolVersion = "2024-11-05"

const maxLineBytes = 4 << 20

// Options configures the server.
type Options struct {
	ReadOnly bool
	Version  string
}

// Server is a stdio MCP server backed by a morphcli.Client.
type Server struct {
	client *morphcli.Client
	opts   Options
	mu     sync.Mutex
}

// New returns a Server.
func New(client *morphcli.Client, opts Options) *Server {
	if strings.TrimSpace(opts.Version) == "" {
		opts.Version = "dev"
	}
	return &Server{client: client, opts: opts}
}

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type rpcResponse struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id"`
	Result  any             `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

// Serve reads requests from in and writes responses to out until EOF or ctx
// cancellation. Only JSON-RPC messages are ever written to out.
func (s *Server) Serve(ctx context.Context, in io.Reader, out io.Writer) error {
	r := bufio.NewReaderSize(in, 64<<10)
	for {
		if err := ctx.Err(); err != nil {
			return err
		}
		line, err := readLine(r)
		if len(strings.TrimSpace(string(line))) > 0 {
			if resp := s.handleLine(ctx, line); resp != nil {
				if werr := s.write(out, resp); werr != nil {
					return werr
				}
			}
		}
		if err != nil {
			if errors.Is(err, io.EOF) {
				return nil
			}
			if errors.Is(err, errLineTooLong) {
				if werr := s.write(out, &rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "request line exceeds 4 MB"}}); werr != nil {
					return werr
				}
				continue
			}
			return err
		}
	}
}

var errLineTooLong = errors.New("line too long")

// readLine reads one '\n'-terminated line bounded to maxLineBytes. Oversized
// lines are drained and reported as errLineTooLong.
func readLine(r *bufio.Reader) ([]byte, error) {
	var buf []byte
	for {
		chunk, err := r.ReadSlice('\n')
		if len(buf)+len(chunk) > maxLineBytes {
			for errors.Is(err, bufio.ErrBufferFull) {
				_, err = r.ReadSlice('\n')
			}
			if err != nil && !errors.Is(err, io.EOF) {
				return nil, err
			}
			return nil, errLineTooLong
		}
		buf = append(buf, chunk...)
		if errors.Is(err, bufio.ErrBufferFull) {
			continue
		}
		return buf, err
	}
}

func (s *Server) write(out io.Writer, resp *rpcResponse) error {
	data, err := json.Marshal(resp)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err = out.Write(append(data, '\n'))
	return err
}

func (s *Server) handleLine(ctx context.Context, line []byte) *rpcResponse {
	var req rpcRequest
	if err := json.Unmarshal(line, &req); err != nil {
		return &rpcResponse{JSONRPC: "2.0", ID: json.RawMessage("null"), Error: &rpcError{Code: -32700, Message: "parse error"}}
	}
	isNotification := len(req.ID) == 0 || string(req.ID) == "null"
	if req.JSONRPC != "2.0" || req.Method == "" {
		if isNotification {
			return nil
		}
		return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Error: &rpcError{Code: -32600, Message: "invalid request"}}
	}
	result, rerr := s.dispatch(ctx, req)
	if isNotification {
		return nil
	}
	if rerr != nil {
		return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Error: rerr}
	}
	return &rpcResponse{JSONRPC: "2.0", ID: req.ID, Result: result}
}

func (s *Server) dispatch(ctx context.Context, req rpcRequest) (any, *rpcError) {
	switch req.Method {
	case "initialize":
		return map[string]any{
			"protocolVersion": ProtocolVersion,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": "morph", "version": s.opts.Version},
		}, nil
	case "notifications/initialized", "notifications/cancelled":
		return map[string]any{}, nil
	case "ping":
		return map[string]any{}, nil
	case "tools/list":
		return map[string]any{"tools": s.listTools()}, nil
	case "tools/call":
		var p struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if len(req.Params) > 0 {
			if err := json.Unmarshal(req.Params, &p); err != nil {
				return nil, &rpcError{Code: -32602, Message: "invalid params"}
			}
		}
		if strings.TrimSpace(p.Name) == "" {
			return nil, &rpcError{Code: -32602, Message: "tool name is required"}
		}
		return s.callTool(ctx, p.Name, p.Arguments), nil
	default:
		return nil, &rpcError{Code: -32601, Message: "method not found: " + req.Method}
	}
}

// ---- tools ----

type toolDef struct {
	Name        string
	Description string
	Mutating    bool
	Props       map[string]any
	Required    []string
}

func str(desc string) map[string]any { return map[string]any{"type": "string", "description": desc} }
func integer(desc string, min, max int) map[string]any {
	return map[string]any{"type": "integer", "description": desc, "minimum": min, "maximum": max}
}

var tools = []toolDef{
	{Name: "morph_status", Description: "Check that the local Morph Code daemon is reachable and list available models.", Props: map[string]any{}},
	{Name: "morph_list_projects", Description: "List Morph Code projects.", Props: map[string]any{}},
	{Name: "morph_list_threads", Description: "List Morph Code threads, optionally filtered by project id and a title/branch substring.", Props: map[string]any{
		"projectId": str("Only return threads in this project."),
		"query":     str("Case-insensitive substring matched against thread title and branch."),
	}},
	{Name: "morph_get_thread", Description: "Get a thread's metadata and its most recent messages.", Props: map[string]any{
		"threadId":     str("Thread id."),
		"messageLimit": integer("Number of trailing messages to return (default 20).", 1, 200),
	}, Required: []string{"threadId"}},
	{Name: "morph_get_diff", Description: "Get the git status/diff summary of a thread's working tree.", Props: map[string]any{
		"threadId": str("Thread id."),
	}, Required: []string{"threadId"}},
	{Name: "morph_list_snapshots", Description: "List saved snapshots for a thread.", Props: map[string]any{
		"threadId": str("Thread id."),
	}, Required: []string{"threadId"}},
	{Name: "morph_create_thread", Mutating: true, Description: "Create a new Morph Code thread in a project, optionally sending a first prompt.", Props: map[string]any{
		"projectId": str("Project id."),
		"title":     str("Thread title."),
		"modelId":   str("Model id."),
		"effort":    str("Reasoning effort."),
		"target":    map[string]any{"type": "string", "enum": []string{"local", "cloud"}, "description": "Where the thread runs."},
		"prompt":    str("Optional first prompt."),
	}, Required: []string{"projectId"}},
	{Name: "morph_send_prompt", Mutating: true, Description: "Send a prompt to an existing thread.", Props: map[string]any{
		"threadId":        str("Thread id."),
		"prompt":          str("Prompt text."),
		"modelId":         str("Optional model override."),
		"effort":          str("Optional reasoning effort."),
		"clientMessageId": str("Optional idempotency key."),
	}, Required: []string{"threadId", "prompt"}},
	{Name: "morph_stop_turn", Mutating: true, Description: "Stop the running turn of a thread.", Props: map[string]any{
		"threadId": str("Thread id."),
	}, Required: []string{"threadId"}},
	{Name: "morph_create_snapshot", Mutating: true, Description: "Save a snapshot of a thread.", Props: map[string]any{
		"threadId": str("Thread id."),
		"title":    str("Snapshot title."),
		"note":     str("Optional note."),
	}, Required: []string{"threadId", "title"}},
	{Name: "morph_create_handoff", Mutating: true, Description: "Create a handoff summary for a thread.", Props: map[string]any{
		"threadId":    str("Thread id."),
		"note":        str("Optional note for the receiver."),
		"maxMessages": integer("Maximum messages to include.", 1, 200),
	}, Required: []string{"threadId"}},
}

func findTool(name string) (toolDef, bool) {
	for _, t := range tools {
		if t.Name == name {
			return t, true
		}
	}
	return toolDef{}, false
}

func (s *Server) listTools() []map[string]any {
	out := make([]map[string]any, 0, len(tools))
	for _, t := range tools {
		if t.Mutating && s.opts.ReadOnly {
			continue
		}
		schema := map[string]any{"type": "object", "properties": t.Props, "additionalProperties": false}
		if len(t.Required) > 0 {
			schema["required"] = t.Required
		}
		out = append(out, map[string]any{
			"name":        t.Name,
			"description": t.Description,
			"inputSchema": schema,
			"annotations": map[string]any{"readOnlyHint": !t.Mutating},
		})
	}
	return out
}

func toolError(msg string) map[string]any {
	return map[string]any{"content": []map[string]any{{"type": "text", "text": msg}}, "isError": true}
}

func toolResult(raw json.RawMessage) map[string]any {
	return map[string]any{"content": []map[string]any{{"type": "text", "text": string(raw)}}}
}

func (s *Server) callTool(ctx context.Context, name string, rawArgs json.RawMessage) map[string]any {
	def, ok := findTool(name)
	if !ok {
		return toolError("unknown tool: " + name)
	}
	if def.Mutating && s.opts.ReadOnly {
		return toolError("tool disabled in read-only mode: " + name)
	}
	args := map[string]any{}
	if len(rawArgs) > 0 && string(rawArgs) != "null" {
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return toolError("arguments must be a JSON object")
		}
	}
	for k := range args {
		if _, known := def.Props[k]; !known {
			return toolError(fmt.Sprintf("unknown argument %q for %s", k, name))
		}
	}
	for _, k := range def.Required {
		if strings.TrimSpace(argString(args, k)) == "" {
			return toolError(fmt.Sprintf("missing required argument %q", k))
		}
	}
	if s.client == nil {
		return toolError("morph code client is not configured")
	}
	raw, err := s.exec(ctx, name, args)
	if err != nil {
		return toolError(err.Error())
	}
	return toolResult(raw)
}

func (s *Server) exec(ctx context.Context, name string, a map[string]any) (json.RawMessage, error) {
	c := s.client
	switch name {
	case "morph_status":
		health, err := c.Health(ctx)
		if err != nil {
			return nil, err
		}
		models, err := c.ListModels(ctx)
		if err != nil {
			return nil, err
		}
		return json.Marshal(map[string]any{"url": c.BaseURL(), "readOnly": s.opts.ReadOnly, "health": health, "models": models})
	case "morph_list_projects":
		return c.ListProjects(ctx)
	case "morph_list_threads":
		return c.ListThreads(ctx, argString(a, "projectId"), argString(a, "query"))
	case "morph_get_thread":
		return c.GetThread(ctx, argString(a, "threadId"), argInt(a, "messageLimit"))
	case "morph_get_diff":
		return c.ThreadDiff(ctx, argString(a, "threadId"))
	case "morph_list_snapshots":
		return c.ListSnapshots(ctx, argString(a, "threadId"))
	case "morph_create_thread":
		t := argString(a, "target")
		if t != "" && t != "local" && t != "cloud" {
			return nil, errors.New(`target must be "local" or "cloud"`)
		}
		return morphcli.CreateThreadWithPrompt(ctx, c, morphcli.NewThreadRequest{
			ProjectID: argString(a, "projectId"),
			Title:     argString(a, "title"),
			Model:     argString(a, "modelId"),
			Effort:    argString(a, "effort"),
			Target:    t,
			Prompt:    argString(a, "prompt"),
		})
	case "morph_send_prompt":
		return c.SendMessage(ctx, argString(a, "threadId"), morphcli.PromptRequest(
			argString(a, "prompt"), argString(a, "modelId"), argString(a, "effort"), argString(a, "clientMessageId")))
	case "morph_stop_turn":
		return c.CancelThread(ctx, argString(a, "threadId"))
	case "morph_create_snapshot":
		return c.CreateSnapshot(ctx, argString(a, "threadId"), argString(a, "title"), argString(a, "note"))
	case "morph_create_handoff":
		return c.CreateHandoff(ctx, argString(a, "threadId"), argString(a, "note"), argInt(a, "maxMessages"))
	}
	return nil, errors.New("unknown tool: " + name)
}

func argString(a map[string]any, k string) string {
	if v, ok := a[k].(string); ok {
		return v
	}
	return ""
}

func argInt(a map[string]any, k string) int {
	if v, ok := a[k].(float64); ok {
		return int(v)
	}
	return 0
}

// RenderMCPConfigJSON renders an `mcpServers` config snippet for MCP clients.
// The token is always a ${MORPH_CODE_TOKEN} placeholder, never a real value.
func RenderMCPConfigJSON(binary string, readOnly bool) (string, error) {
	binary = strings.TrimSpace(binary)
	if binary == "" {
		binary = "morph"
	}
	args := []string{"mcp"}
	if readOnly {
		args = append(args, "--read-only")
	}
	cfg := map[string]any{
		"mcpServers": map[string]any{
			"morph": map[string]any{
				"command": binary,
				"args":    args,
				"env": map[string]string{
					"MORPH_CODE_URL":   morphcli.DefaultBaseURL,
					"MORPH_CODE_TOKEN": "${MORPH_CODE_TOKEN}",
				},
			},
		},
	}
	data, err := json.MarshalIndent(cfg, "", "  ")
	if err != nil {
		return "", err
	}
	return string(data) + "\n", nil
}
