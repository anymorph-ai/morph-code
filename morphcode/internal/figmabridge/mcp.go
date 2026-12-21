package figmabridge

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"
)

const (
	// MCPServerName is the MCP server identifier exposed to agy, claude, codex, and pi.
	MCPServerName = "morph-figma"
	// MCPPath is the loopback HTTP MCP endpoint served by morphcode.
	MCPPath = "/v1/figma/mcp"

	ToolStatus      = "figma_status"
	ToolGetTree     = "figma_get_tree"
	ToolGetStyles   = "figma_get_styles"
	ToolListFonts   = "figma_list_fonts"
	ToolExportNodes = "figma_export_nodes"
	ToolFocusNode   = "figma_focus_node"
	ToolExec        = "figma_exec"
)

// ReadOnlyTools lists the morph-figma tools that never mutate Figma document content.
var ReadOnlyTools = []string{
	ToolStatus,
	ToolGetTree,
	ToolGetStyles,
	ToolListFonts,
	ToolExportNodes,
	ToolFocusNode,
}

var mcpProtocolVersions = []string{"2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"}

const mcpInstructions = "Morph's native Figma Desktop bridge (morph-figma). Connects directly to the user's open Figma Desktop " +
	"file via the Morph Figma Bridge plugin with full access to local macOS fonts (Pretendard, NanumSquare, etc.), Auto Layout, " +
	"Text Styles, Color Variables, Component Instances, and 1.5x PNG/JPG/SVG exports. Always inspect styles/variables (figma_get_styles) " +
	"and fonts (figma_list_fonts) before editing with figma_exec, and visually verify edits via figma_export_nodes."

// TurnContext carries per-turn metadata into the MCP handler.
type TurnContext struct {
	MemberID      string
	ThreadID      string
	WorkspacePath string
	ReadOnly      bool
	BridgeWSURL   string
}

// Tools returns the MCP tool definitions for morph-figma.
func Tools(readOnly bool) []map[string]any {
	roAnn := map[string]any{"readOnlyHint": true, "destructiveHint": false, "idempotentHint": true, "openWorldHint": false}
	writeAnn := map[string]any{"readOnlyHint": false, "destructiveHint": false, "idempotentHint": false, "openWorldHint": false}

	tools := []map[string]any{
		{
			"name":  ToolStatus,
			"title": "Figma bridge status",
			"description": "List connected Figma Desktop plugin sessions (file name, file key, pages, current page, selection count). " +
				"Call this first to confirm a Figma file is connected before reading or editing.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
		{
			"name":  ToolGetTree,
			"title": "Inspect Figma page or node tree",
			"description": "Read structured Figma node hierarchy for a page (by trimmed page_name or current page) or specific node_id, " +
				"including coordinates, size, Auto Layout, text content, fontName, textStyleId, fills/strokes, boundVariables, and component properties.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id":     map[string]any{"type": "string", "description": "Optional connected sessionId from figma_status (defaults to most recently active)."},
					"page_name":      map[string]any{"type": "string", "description": "Optional page name (matched after .trim()). Omit to inspect the current page."},
					"node_id":        map[string]any{"type": "string", "description": "Optional specific node ID to inspect instead of the entire page."},
					"depth":          map[string]any{"type": "integer", "minimum": 1, "maximum": 12, "description": "Traversal depth (default 4)."},
					"max_nodes":      map[string]any{"type": "integer", "minimum": 1, "maximum": 2000, "description": "Maximum nodes returned (default 400)."},
					"include_styles": map[string]any{"type": "boolean", "description": "Include fills, strokes, effects, text styles, and bound variables (default true)."},
				},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
		{
			"name":  ToolGetStyles,
			"title": "List Figma text styles, paint styles, and variables",
			"description": "Read local Figma text styles (e.g. PageCategory-KR, PageTitle48, Body26, Source), paint styles, effect styles, " +
				"and local variable collections/tokens (e.g. Foreground/*, Background/*, Stroke/*, Color/*) so edits bind real design tokens.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id":        map[string]any{"type": "string", "description": "Optional sessionId from figma_status."},
					"include_variables": map[string]any{"type": "boolean", "description": "Include local variable collections and variables (default true)."},
				},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
		{
			"name":  ToolListFonts,
			"title": "List available fonts in Figma Desktop",
			"description": "List fonts actually installed and loadable in Figma Desktop (e.g. Pretendard, NanumSquare) with exact {family, styles} " +
				"names so text edits never hit missing-font errors or fallbacks.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id": map[string]any{"type": "string", "description": "Optional sessionId from figma_status."},
					"query":      map[string]any{"type": "string", "description": "Optional case-insensitive substring filter (e.g. 'Pretendard', 'NanumSquare')."},
					"limit":      map[string]any{"type": "integer", "minimum": 1, "maximum": 200, "description": "Max font families to return (default 50)."},
				},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
		{
			"name":  ToolExportNodes,
			"title": "Export Figma nodes to PNG, JPG, or SVG files",
			"description": "Export one or more Figma nodes at a chosen scale (default 1.5x) via node.exportAsync and save them directly " +
				"to disk inside output_dir (within the workspace). Use PNG at 1x/1.5x for visual QA inspection and JPG at 1.5x for deck PDF export.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id": map[string]any{"type": "string", "description": "Optional sessionId from figma_status."},
					"node_ids": map[string]any{
						"type":        "array",
						"items":       map[string]any{"type": "string"},
						"minItems":    1,
						"maxItems":    50,
						"description": "Ordered Figma node IDs to export.",
					},
					"format":     map[string]any{"type": "string", "enum": []string{"PNG", "JPG", "SVG"}, "description": "Export format (default PNG)."},
					"scale":      map[string]any{"type": "number", "minimum": 0.5, "maximum": 4, "description": "Export scale multiplier (default 1.5). Ignored for SVG."},
					"output_dir": map[string]any{"type": "string", "description": "Directory path (relative to workspace or absolute inside workspace) to write exported files. Defaults to .figma-exports."},
					"filenames": map[string]any{
						"type":        "array",
						"items":       map[string]any{"type": "string"},
						"description": "Optional ordered filenames matching node_ids (e.g. ['01-cover.jpg']). Extensions added automatically if omitted.",
					},
				},
				"required":             []string{"node_ids"},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
		{
			"name":        ToolFocusNode,
			"title":       "Focus Figma viewport on a page or node",
			"description": "Switch Figma Desktop to a page and scroll/zoom the viewport to a specific node so the user can inspect changes live.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id": map[string]any{"type": "string", "description": "Optional sessionId from figma_status."},
					"page_name":  map[string]any{"type": "string", "description": "Optional page name (matched after .trim())."},
					"node_id":    map[string]any{"type": "string", "description": "Optional node ID to select and zoom into."},
				},
				"additionalProperties": false,
			},
			"annotations": roAnn,
		},
	}

	if !readOnly {
		tools = append(tools, map[string]any{
			"name":  ToolExec,
			"title": "Execute Figma Plugin API script",
			"description": "Run async JavaScript directly inside Figma Desktop's Plugin API (use_figma equivalent with full local fonts). " +
				"Scope provides `figma`, `args`, and `helpers` (`loadFont`, `setText`, `findPage`, `applyTextStyle`, `applyVariableFill`, `applyVariableStroke`, `serializeNode`). " +
				"Return a JSON-serializable value. Each call commits a single Figma Undo step by default.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"session_id":  map[string]any{"type": "string", "description": "Optional sessionId from figma_status."},
					"code":        map[string]any{"type": "string", "description": "Async JS function body using `figma`, `args`, and `helpers`. Use `return ...` to return structured data."},
					"args":        map[string]any{"type": "object", "description": "Optional JSON arguments passed as `args` into the script."},
					"commit_undo": map[string]any{"type": "boolean", "description": "Commit a single Figma undo checkpoint after execution (default true)."},
					"timeout_sec": map[string]any{"type": "integer", "minimum": 5, "maximum": 300, "description": "Execution timeout in seconds (default 60)."},
				},
				"required":             []string{"code"},
				"additionalProperties": false,
			},
			"annotations": writeAnn,
		})
	}
	return tools
}

// ServeMCP handles one Streamable HTTP JSON-RPC 2.0 MCP request for morph-figma.
func (h *Hub) ServeMCP(w http.ResponseWriter, r *http.Request, tc TurnContext, serverVersion string) {
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}

	var msg struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 2<<20)).Decode(&msg); err != nil {
		writeHTTPJSON(w, http.StatusBadRequest, map[string]any{
			"jsonrpc": "2.0",
			"id":      nil,
			"error":   map[string]any{"code": -32700, "message": "Parse error"},
		})
		return
	}
	if strings.HasPrefix(msg.Method, "notifications/") {
		w.WriteHeader(http.StatusAccepted)
		return
	}

	reply := func(result any) {
		writeHTTPJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"result":  result,
		})
	}
	replyErr := func(code int, message string) {
		writeHTTPJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"error":   map[string]any{"code": code, "message": message},
		})
	}

	switch msg.Method {
	case "initialize":
		var params struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		_ = json.Unmarshal(msg.Params, &params)
		ver := mcpProtocolVersions[0]
		for _, v := range mcpProtocolVersions {
			if v == params.ProtocolVersion {
				ver = v
				break
			}
		}
		reply(map[string]any{
			"protocolVersion": ver,
			"capabilities":    map[string]any{"tools": map[string]any{"listChanged": false}},
			"serverInfo":      map[string]any{"name": MCPServerName, "version": serverVersion},
			"instructions":    mcpInstructions,
		})
	case "ping":
		reply(map[string]any{})
	case "tools/list":
		reply(map[string]any{"tools": Tools(tc.ReadOnly)})
	case "tools/call":
		var params struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(msg.Params, &params); err != nil {
			replyErr(-32602, "invalid tool call params")
			return
		}
		text, isErr := h.dispatchTool(r.Context(), tc, params.Name, params.Arguments)
		reply(map[string]any{
			"content": []map[string]any{{"type": "text", "text": text}},
			"isError": isErr,
		})
	default:
		replyErr(-32601, "Method not found: "+msg.Method)
	}
}

// CallTool invokes one named morph-figma tool directly (used by MCP tools/call and authenticated HTTP APIs).
func (h *Hub) CallTool(ctx context.Context, tc TurnContext, name string, rawArgs json.RawMessage) (string, bool) {
	return h.dispatchTool(ctx, tc, name, rawArgs)
}

func (h *Hub) dispatchTool(ctx context.Context, tc TurnContext, name string, rawArgs json.RawMessage) (string, bool) {
	switch name {
	case ToolStatus:
		sessions := h.ListSessions(tc.MemberID)
		out := map[string]any{
			"connected": len(sessions) > 0,
			"sessions":  sessions,
		}
		if tc.BridgeWSURL != "" {
			out["bridgeWsUrl"] = tc.BridgeWSURL
		}
		if len(sessions) == 0 {
			out["hint"] = "Open the target file in Figma Desktop and run Plugins -> Development -> Morph Figma Bridge, then connect."
		}
		b, _ := json.MarshalIndent(out, "", "  ")
		return string(b), false

	case ToolGetTree:
		var in struct {
			SessionID     string `json:"session_id"`
			PageName      string `json:"page_name"`
			NodeID        string `json:"node_id"`
			Depth         int    `json:"depth"`
			MaxNodes      int    `json:"max_nodes"`
			IncludeStyles *bool  `json:"include_styles"`
		}
		_ = json.Unmarshal(rawArgs, &in)
		if in.Depth <= 0 {
			in.Depth = 4
		}
		if in.Depth > 12 {
			in.Depth = 12
		}
		if in.MaxNodes <= 0 {
			in.MaxNodes = 400
		}
		if in.MaxNodes > 2000 {
			in.MaxNodes = 2000
		}
		includeStyles := true
		if in.IncludeStyles != nil {
			includeStyles = *in.IncludeStyles
		}
		res, err := h.Call(ctx, tc.MemberID, in.SessionID, "get_tree", map[string]any{
			"pageName":      strings.TrimSpace(in.PageName),
			"nodeId":        strings.TrimSpace(in.NodeID),
			"depth":         in.Depth,
			"maxNodes":      in.MaxNodes,
			"includeStyles": includeStyles,
		})
		if err != nil {
			return err.Error(), true
		}
		return formatRawJSON(res), false

	case ToolGetStyles:
		var in struct {
			SessionID        string `json:"session_id"`
			IncludeVariables *bool  `json:"include_variables"`
		}
		_ = json.Unmarshal(rawArgs, &in)
		incVars := true
		if in.IncludeVariables != nil {
			incVars = *in.IncludeVariables
		}
		res, err := h.Call(ctx, tc.MemberID, in.SessionID, "get_styles", map[string]any{
			"includeVariables": incVars,
		})
		if err != nil {
			return err.Error(), true
		}
		return formatRawJSON(res), false

	case ToolListFonts:
		var in struct {
			SessionID string `json:"session_id"`
			Query     string `json:"query"`
			Limit     int    `json:"limit"`
		}
		_ = json.Unmarshal(rawArgs, &in)
		if in.Limit <= 0 {
			in.Limit = 50
		}
		if in.Limit > 200 {
			in.Limit = 200
		}
		res, err := h.Call(ctx, tc.MemberID, in.SessionID, "list_fonts", map[string]any{
			"query": strings.TrimSpace(in.Query),
			"limit": in.Limit,
		})
		if err != nil {
			return err.Error(), true
		}
		return formatRawJSON(res), false

	case ToolFocusNode:
		var in struct {
			SessionID string `json:"session_id"`
			PageName  string `json:"page_name"`
			NodeID    string `json:"node_id"`
		}
		_ = json.Unmarshal(rawArgs, &in)
		res, err := h.Call(ctx, tc.MemberID, in.SessionID, "focus_node", map[string]any{
			"pageName": strings.TrimSpace(in.PageName),
			"nodeId":   strings.TrimSpace(in.NodeID),
		})
		if err != nil {
			return err.Error(), true
		}
		return formatRawJSON(res), false

	case ToolExportNodes:
		return h.handleExportNodes(ctx, tc, rawArgs)

	case ToolExec:
		if tc.ReadOnly {
			return "figma_exec is disabled in read-only / Plan mode", true
		}
		var in struct {
			SessionID  string         `json:"session_id"`
			Code       string         `json:"code"`
			Args       map[string]any `json:"args"`
			CommitUndo *bool          `json:"commit_undo"`
			TimeoutSec int            `json:"timeout_sec"`
		}
		if err := json.Unmarshal(rawArgs, &in); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		if strings.TrimSpace(in.Code) == "" {
			return "code is required", true
		}
		commitUndo := true
		if in.CommitUndo != nil {
			commitUndo = *in.CommitUndo
		}
		timeout := defaultRPCTimeout
		if in.TimeoutSec >= 5 && in.TimeoutSec <= 300 {
			timeout = time.Duration(in.TimeoutSec) * time.Second
		}
		callCtx, cancel := context.WithTimeout(ctx, timeout)
		defer cancel()
		res, err := h.Call(callCtx, tc.MemberID, in.SessionID, "exec", map[string]any{
			"code":       in.Code,
			"args":       in.Args,
			"commitUndo": commitUndo,
		})
		if err != nil {
			return err.Error(), true
		}
		return formatRawJSON(res), false

	default:
		return "unknown morph-figma tool: " + name, true
	}
}

func (h *Hub) handleExportNodes(ctx context.Context, tc TurnContext, rawArgs json.RawMessage) (string, bool) {
	var in struct {
		SessionID string   `json:"session_id"`
		NodeIDs   []string `json:"node_ids"`
		Format    string   `json:"format"`
		Scale     float64  `json:"scale"`
		OutputDir string   `json:"output_dir"`
		Filenames []string `json:"filenames"`
	}
	if err := json.Unmarshal(rawArgs, &in); err != nil {
		return "invalid arguments: " + err.Error(), true
	}
	if len(in.NodeIDs) == 0 || len(in.NodeIDs) > 50 {
		return "node_ids must contain between 1 and 50 node IDs", true
	}
	format := strings.ToUpper(strings.TrimSpace(in.Format))
	if format == "" {
		format = "PNG"
	}
	if format != "PNG" && format != "JPG" && format != "SVG" {
		return "format must be PNG, JPG, or SVG", true
	}
	scale := in.Scale
	if scale == 0 {
		scale = 1.5
	}
	if scale < 0.5 || scale > 4 {
		return "scale must be between 0.5 and 4", true
	}

	outDir, err := resolveSafeOutputDir(tc.WorkspacePath, in.OutputDir)
	if err != nil {
		return err.Error(), true
	}
	if err := os.MkdirAll(outDir, 0o755); err != nil {
		return fmt.Sprintf("create output_dir: %v", err), true
	}

	callCtx, cancel := context.WithTimeout(ctx, 180*time.Second)
	defer cancel()
	raw, err := h.Call(callCtx, tc.MemberID, in.SessionID, "export_nodes", map[string]any{
		"nodeIds": in.NodeIDs,
		"format":  format,
		"scale":   scale,
	})
	if err != nil {
		return err.Error(), true
	}

	var resp struct {
		Exports []struct {
			NodeID string  `json:"nodeId"`
			Name   string  `json:"name"`
			Width  float64 `json:"width"`
			Height float64 `json:"height"`
			Format string  `json:"format"`
			Base64 string  `json:"base64"`
			Error  string  `json:"error,omitempty"`
		} `json:"exports"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return fmt.Sprintf("decode export response: %v", err), true
	}

	ext := "." + strings.ToLower(format)
	saved := make([]map[string]any, 0, len(resp.Exports))
	for i, exp := range resp.Exports {
		if exp.Error != "" {
			saved = append(saved, map[string]any{
				"nodeId": exp.NodeID,
				"name":   exp.Name,
				"error":  exp.Error,
			})
			continue
		}
		data, err := base64.StdEncoding.DecodeString(exp.Base64)
		if err != nil {
			saved = append(saved, map[string]any{
				"nodeId": exp.NodeID,
				"name":   exp.Name,
				"error":  "invalid base64 export data",
			})
			continue
		}
		var baseName string
		if i < len(in.Filenames) && strings.TrimSpace(in.Filenames[i]) != "" {
			baseName = sanitizeExportFilename(in.Filenames[i], ext)
		} else {
			baseName = sanitizeExportFilename(fmt.Sprintf("%02d-%s-%s", i+1, exp.Name, exp.NodeID), ext)
		}
		fullPath := filepath.Join(outDir, baseName)
		if err := os.WriteFile(fullPath, data, 0o644); err != nil {
			saved = append(saved, map[string]any{
				"nodeId": exp.NodeID,
				"name":   exp.Name,
				"error":  err.Error(),
			})
			continue
		}
		saved = append(saved, map[string]any{
			"nodeId": exp.NodeID,
			"name":   exp.Name,
			"path":   fullPath,
			"bytes":  len(data),
			"width":  exp.Width,
			"height": exp.Height,
			"format": format,
			"scale":  scale,
		})
	}

	outBytes, _ := json.MarshalIndent(map[string]any{
		"outputDir": outDir,
		"exports":   saved,
	}, "", "  ")
	return string(outBytes), false
}

func resolveSafeOutputDir(workspacePath, requested string) (string, error) {
	ws := strings.TrimSpace(workspacePath)
	req := strings.TrimSpace(requested)
	tempBase := filepath.Join(filepath.Clean(os.TempDir()), "morph-figma-exports")
	if ws == "" {
		if req == "" {
			return tempBase, nil
		}
		if filepath.IsAbs(req) {
			clean := filepath.Clean(req)
			if isWithinDir(tempBase, clean) {
				return clean, nil
			}
			return "", errors.New("output_dir must stay inside morph-figma-exports temp directory")
		}
		joined := filepath.Clean(filepath.Join(tempBase, req))
		if !isWithinDir(tempBase, joined) {
			return "", errors.New("output_dir escapes temp export directory")
		}
		return joined, nil
	}

	cleanWS := filepath.Clean(ws)
	if req == "" {
		return filepath.Join(cleanWS, ".figma-exports"), nil
	}
	if !filepath.IsAbs(req) {
		target := filepath.Clean(filepath.Join(cleanWS, req))
		if !isWithinDir(cleanWS, target) {
			return "", fmt.Errorf("relative output_dir %q escapes workspace %q", requested, cleanWS)
		}
		return target, nil
	}
	target := filepath.Clean(req)
	if !isWithinDir(cleanWS, target) && !isWithinDir(tempBase, target) {
		return "", fmt.Errorf("output_dir %q must be inside workspace %q or %q", requested, cleanWS, tempBase)
	}
	return target, nil
}

func isWithinDir(base, target string) bool {
	rel, err := filepath.Rel(base, target)
	if err != nil {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

var unsafeFilenameRe = regexp.MustCompile(`[^a-zA-Z0-9._\-\p{Hangul}]+`)

func sanitizeExportFilename(raw, ext string) string {
	name := filepath.Base(strings.TrimSpace(raw))
	name = unsafeFilenameRe.ReplaceAllString(name, "-")
	name = strings.Trim(name, "-.")
	if name == "" {
		name = "export"
	}
	if !strings.HasSuffix(strings.ToLower(name), strings.ToLower(ext)) {
		name += ext
	}
	return name
}

func formatRawJSON(raw json.RawMessage) string {
	var v any
	if err := json.Unmarshal(raw, &v); err != nil {
		return string(raw)
	}
	b, err := json.MarshalIndent(v, "", "  ")
	if err != nil {
		return string(raw)
	}
	return string(b)
}

func writeHTTPJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}
