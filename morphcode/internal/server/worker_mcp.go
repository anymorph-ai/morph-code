package server

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"maps"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

type activeWorkerTurn struct {
	req harness.TurnRequest
}

func (s *Server) workerMCPURL() string {
	base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/")
	if base == "" {
		return ""
	}
	return base + harness.WorkerMCPPath
}

// attachWorkerMCP registers an active thread turn so official CLI adapters (agy acp, claude, codex)
// can call morphcode's local loopback `morph-worker` MCP tools (`run_worker`, `list_worker_models`)
// to delegate subtasks across providers, models, and reasoning efforts without nesting into workers.
func (s *Server) attachWorkerMCP(req *harness.TurnRequest) func() {
	url := s.workerMCPURL()
	if url == "" || req == nil || req.ThreadID == "" || req.IsStaff || req.IsInternalMemory {
		return func() {}
	}

	s.workerTurnMu.Lock()
	if s.workerThreadTokens == nil {
		s.workerThreadTokens = make(map[string]string)
	}
	if s.workerTurns == nil {
		s.workerTurns = make(map[string]activeWorkerTurn)
	}
	token := s.workerThreadTokens[req.ThreadID]
	if token == "" {
		var b [24]byte
		_, _ = rand.Read(b[:])
		token = "mw1_" + hex.EncodeToString(b[:])
		s.workerThreadTokens[req.ThreadID] = token
	}
	req.WorkerMCPURL = url
	req.WorkerMCPToken = token
	snap := *req
	s.workerTurns[token] = activeWorkerTurn{req: snap}
	s.workerTurnMu.Unlock()

	return func() {
		s.workerTurnMu.Lock()
		if cur, ok := s.workerTurns[token]; ok && cur.req.ThreadID == snap.ThreadID {
			delete(s.workerTurns, token)
		}
		s.workerTurnMu.Unlock()
	}
}

// evictWorkerThreadToken drops any cached loopback worker MCP bearer token when a thread is deleted.
func (s *Server) evictWorkerThreadToken(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	s.workerTurnMu.Lock()
	if tok, ok := s.workerThreadTokens[threadID]; ok {
		delete(s.workerThreadTokens, threadID)
		delete(s.workerTurns, tok)
	}
	s.workerTurnMu.Unlock()
}

func (s *Server) lookupWorkerTurn(r *http.Request) (harness.TurnRequest, bool) {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return harness.TurnRequest{}, false
	}
	token := strings.TrimSpace(auth[len("bearer "):])
	if token == "" {
		return harness.TurnRequest{}, false
	}
	s.workerTurnMu.RLock()
	active, ok := s.workerTurns[token]
	s.workerTurnMu.RUnlock()
	if !ok {
		return harness.TurnRequest{}, false
	}
	return active.req, true
}

func workerMCPTools(req harness.TurnRequest) []map[string]any {
	tools := []map[string]any{
		{
			"name":  harness.WorkerMCPToolName,
			"title": "Run worker agent",
			"description": "Delegate a self-contained research, implementation, review, or test subtask to a Morph Code worker " +
				"running in this workspace and wait for its concise summary. Multiple read_only calls can run in parallel. " +
				"Omit 'model' to use the member's configured default worker model and effort.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"role": map[string]any{
						"type":        "string",
						"description": "Short role name (e.g. 'Codebase Researcher', 'Implementation Worker', 'Test Runner').",
					},
					"task": map[string]any{
						"type":        "string",
						"description": "Clear instructions, scope, and what to return.",
					},
					"read_only": map[string]any{
						"type":        "boolean",
						"description": "Set true to restrict the worker to research. Code workers otherwise run with Bypass permissions outside Plan mode.",
					},
					"model": map[string]any{
						"type":        "string",
						"description": "Optional model ID override (e.g. 'claude/claude-opus-5-5', 'claude/claude-sonnet-5-5', 'codex/gpt-6.2-sol', 'agy/gemini-4-neon-high', 'deepseek/deepseek-v4.1-flash-eco'). Call list_worker_models to inspect available IDs and efforts.",
					},
					"effort": map[string]any{
						"type":        "string",
						"enum":        []string{"low", "medium", "high", "xhigh", "max"},
						"description": "Optional reasoning effort override for this worker turn.",
					},
					"workspace_path": map[string]any{
						"type":        "string",
						"description": "Optional relative or absolute directory inside the thread workspace or a sibling git worktree of the same repository.",
					},
					"harness": map[string]any{
						"type":        "string",
						"enum":        []string{"morphcode", "native"},
						"description": "Optional worker harness override ('morphcode' or 'native'). Antigravity (agy) always uses official native CLI.",
					},
				},
				"required":             []string{"task"},
				"additionalProperties": false,
			},
		},
		{
			"name":        harness.WorkerListModelsToolName,
			"title":       "List worker models",
			"description": "Return concrete model IDs, display names, supported reasoning efforts, and current availability accepted by run_worker.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
		},
		{
			"name":  harness.WorkerRenameThreadToolName,
			"title": "Rename this Morph Code thread",
			"description": "Rename the current Morph Code thread (this chat room) as shown in the sidebar and header. " +
				"Use it whenever the user asks to change, set, or rename this chat's title. The new title is locked, " +
				"so automatic title refresh will not overwrite it.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"title": map[string]any{
						"type":        "string",
						"description": "New thread title (single line, up to 120 characters).",
					},
				},
				"required":             []string{"title"},
				"additionalProperties": false,
			},
		},
		workerMCPThreadTool(agent.ReadThreadToolDef(), "Read a Morph Code thread"),
		workerMCPThreadTool(agent.ListThreadsToolDef(), "List Morph Code threads"),
		workerMCPThreadTool(agent.StartThreadToolDef(), "Start a new Morph Code thread"),
	}
	if req.OpenPreview != nil {
		tools = append(tools, workerMCPThreadTool(agent.OpenPreviewToolDef(), "Open live UI preview in Morph sidebar"))
	}
	return tools
}

// workerMCPThreadTool is a built-in thread tool as the morph-worker MCP lists it: the same name, description and
// arguments, so an official CLI reads threads exactly as morphcode's own agent does.
func workerMCPThreadTool(def agent.ToolDef, title string) map[string]any {
	schema := maps.Clone(def.Parameters)
	schema["additionalProperties"] = false
	return map[string]any{
		"name":        def.Name,
		"title":       title,
		"description": def.Description,
		"inputSchema": schema,
		"annotations": map[string]any{"readOnlyHint": def.ReadOnly, "destructiveHint": false},
	}
}

// workerMCPThreadCall runs read_thread or list_threads for the turn behind a morph-worker MCP call and returns the
// tool's text and whether it failed. A turn without thread access gets an error, never another member's threads.
func workerMCPThreadCall(ctx context.Context, ops agent.ThreadOps, name string, rawArgs json.RawMessage) (string, bool) {
	if ops == nil {
		return "reading threads is not available in this turn", true
	}
	var text string
	var err error
	if name == harness.WorkerReadThreadToolName {
		var in agent.ThreadReadInput
		if in, err = agent.ParseThreadReadArgs(rawArgs); err == nil {
			text, err = ops.Read(ctx, in)
		}
	} else {
		var in agent.ThreadListInput
		if in, err = agent.ParseThreadListArgs(rawArgs); err == nil {
			text, err = ops.List(ctx, in)
		}
	}
	if err != nil {
		return err.Error(), true
	}
	return text, false
}

func (s *Server) handleWorkerMCP(w http.ResponseWriter, r *http.Request) {
	if !isDirectLocalCall(r) {
		http.Error(w, `{"error":"worker_mcp_local_only"}`, http.StatusForbidden)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	parentReq, ok := s.lookupWorkerTurn(r)
	if !ok {
		http.Error(w, `{"error":"invalid_worker_token"}`, http.StatusUnauthorized)
		return
	}

	var msg struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      json.RawMessage `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&msg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{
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
		writeJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"result":  result,
		})
	}
	replyErr := func(code int, message string) {
		writeJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"error":   map[string]any{"code": code, "message": message},
		})
	}

	switch msg.Method {
	case "initialize":
		var initParams struct {
			ProtocolVersion string `json:"protocolVersion"`
		}
		_ = json.Unmarshal(msg.Params, &initParams)
		ver := strings.TrimSpace(initParams.ProtocolVersion)
		if ver == "" {
			ver = "2025-03-26"
		}
		reply(map[string]any{
			"protocolVersion": ver,
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo":      map[string]any{"name": harness.WorkerMCPServerName, "version": Version},
			"instructions":    "Delegate research, implementation, review, or testing subtasks to Morph Code workers via run_worker. Read the member's other Morph Code threads via read_thread and list_threads.",
		})
	case "ping":
		reply(map[string]any{})
	case "tools/list":
		reply(map[string]any{"tools": workerMCPTools(parentReq)})
	case "tools/call":
		var callParams struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(msg.Params, &callParams); err != nil {
			replyErr(-32602, "Invalid params")
			return
		}
		switch callParams.Name {
		case harness.WorkerRenameThreadToolName:
			var args struct {
				Title string `json:"title"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			text, isErr := "", false
			if parentReq.RenameThread == nil {
				text, isErr = "renaming the thread is not available in this turn", true
			} else if title, err := parentReq.RenameThread(r.Context(), args.Title); err != nil {
				text, isErr = "rename thread: "+err.Error(), true
			} else {
				text = fmt.Sprintf("Renamed this thread to %q.", title)
			}
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": text}},
				"isError": isErr,
			})
		case harness.WorkerStartThreadToolName:
			text, err := parentReq.StartThread.Call(r.Context(), callParams.Arguments)
			if err != nil {
				text = err.Error()
			}
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": text}},
				"isError": err != nil,
			})
		case harness.WorkerOpenPreviewToolName:
			text, err := parentReq.OpenPreview.Call(r.Context(), callParams.Arguments)
			if err != nil {
				text = err.Error()
			}
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": text}},
				"isError": err != nil,
			})
		case harness.WorkerReadThreadToolName, harness.WorkerListThreadsToolName:
			text, isErr := workerMCPThreadCall(r.Context(), parentReq.ThreadOps, callParams.Name, callParams.Arguments)
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": text}},
				"isError": isErr,
			})
		case harness.WorkerListModelsToolName:
			payload, _ := json.Marshal(map[string]any{"models": s.workerModelCatalog(r.Context(), parentReq.MemberID)})
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": string(payload)}},
				"isError": false,
			})
		case harness.WorkerMCPToolName:
			var args struct {
				Role          string `json:"role"`
				Task          string `json:"task"`
				ReadOnly      bool   `json:"read_only"`
				Model         string `json:"model"`
				Effort        string `json:"effort"`
				WorkspacePath string `json:"workspace_path"`
				Harness       string `json:"harness"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			task := strings.TrimSpace(args.Task)
			if task == "" {
				reply(map[string]any{
					"content": []map[string]any{{"type": "text", "text": "task is required"}},
					"isError": true,
				})
				return
			}
			role := strings.TrimSpace(args.Role)
			if role == "" {
				role = "Worker"
			}
			resolvedModel, resolveErr := s.resolveWorkerModelInput(r.Context(), parentReq.MemberID, args.Model)
			if resolveErr != nil {
				reply(map[string]any{
					"content": []map[string]any{{"type": "text", "text": resolveErr.Error()}},
					"isError": true,
				})
				return
			}
			out, err := s.runMCPWorker(r.Context(), parentReq, agent.SubagentRequest{
				Role:            role,
				Task:            task,
				ReadOnly:        args.ReadOnly,
				ModelOverride:   resolvedModel,
				EffortOverride:  strings.TrimSpace(args.Effort),
				WorkspacePath:   strings.TrimSpace(args.WorkspacePath),
				HarnessOverride: strings.TrimSpace(args.Harness),
			})
			if err != nil {
				reply(map[string]any{
					"content": []map[string]any{{"type": "text", "text": err.Error()}},
					"isError": true,
				})
				return
			}
			reply(map[string]any{
				"content": []map[string]any{{"type": "text", "text": out}},
				"isError": false,
			})
		default:
			replyErr(-32602, fmt.Sprintf("Unknown tool: %s", callParams.Name))
		}
	default:
		replyErr(-32601, fmt.Sprintf("Method not found: %s", msg.Method))
	}
}

type workerModelSummary struct {
	ID                string                  `json:"id"`
	Name              string                  `json:"name"`
	Provider          string                  `json:"provider"`
	Efforts           []model.ReasoningEffort `json:"efforts,omitempty"`
	Available         bool                    `json:"available"`
	UnavailableReason string                  `json:"unavailableReason,omitempty"`
}

func isVirtualWorkerModel(id string) bool {
	return harness.IsVirtualWorkerModel(id)
}

func (s *Server) workerModelCatalog(ctx context.Context, memberID string) []workerModelSummary {
	all := s.buildAvailableModels(ctx, memberID)
	out := make([]workerModelSummary, 0, len(all))
	for _, m := range all {
		if isVirtualWorkerModel(m.ID) {
			continue
		}
		out = append(out, workerModelSummary{
			ID:                m.ID,
			Name:              m.Name,
			Provider:          m.Provider,
			Efforts:           m.Efforts,
			Available:         m.Available,
			UnavailableReason: m.UnavailableReason,
		})
	}
	return out
}

func (s *Server) resolveWorkerModelInput(ctx context.Context, memberID, raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", nil
	}
	catalog := s.workerModelCatalog(ctx, memberID)
	extra := make([]harness.WorkerModelEntry, 0, len(catalog))
	for _, m := range catalog {
		prefix, _, hasSlash := strings.Cut(m.ID, "/")
		isCustom := hasSlash && !router.IsBuiltinModelPrefix(prefix)
		entry := harness.WorkerModelEntry{
			ID:     m.ID,
			Name:   m.Name,
			Custom: isCustom,
		}
		if !isCustom {
			entry.Provider, entry.Wire = router.ResolveModelProvider(m.ID, "")
		}
		extra = append(extra, entry)
	}
	_, _, canonical, _, err := harness.ResolveWorkerModel(trimmed, extra...)
	if err != nil {
		return "", err
	}
	return canonical, nil
}

func (s *Server) runMCPWorker(ctx context.Context, parentReq harness.TurnRequest, subReq agent.SubagentRequest) (string, error) {
	if s.orch == nil {
		return "", fmt.Errorf("orchestrator not configured")
	}
	return s.orch.RunWorker(ctx, parentReq, subReq)
}
