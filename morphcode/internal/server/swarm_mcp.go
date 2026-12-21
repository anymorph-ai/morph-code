package server

import (
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type activeSwarmTurn struct {
	threadID            string
	coordinatorThreadID string
	memberID            string
	actorName           string
	isWorker            bool
}

func (s *Server) swarmMCPURL() string {
	base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/")
	if base == "" {
		return ""
	}
	return base + harness.SwarmMCPPath
}

// attachSwarmForTurn attaches the loopback `morph-swarm` MCP server whenever the turn invokes /swarm or /teamwork,
// or when the thread already belongs to an active Swarm (as coordinator or worker).
func (s *Server) attachSwarmForTurn(th *model.Thread, req *harness.TurnRequest, enableSwarm bool) func() {
	url := s.swarmMCPURL()
	if url == "" || th == nil || req == nil || req.IsStaff || req.IsInternalMemory {
		return func() {}
	}
	if !enableSwarm && !s.hasActiveSwarm(th.ID) {
		return func() {}
	}
	coordID, actorName, isWorker := s.swarmIdentityForThread(th.ID)
	if enableSwarm && !isWorker {
		mgr := s.swarmStore()
		mgr.mu.Lock()
		s.ensureSwarmLocked(coordID, th.MemberID)
		mgr.mu.Unlock()
	}

	s.swarmTurnMu.Lock()
	if s.swarmThreadTokens == nil {
		s.swarmThreadTokens = make(map[string]string)
	}
	if s.swarmTurns == nil {
		s.swarmTurns = make(map[string]activeSwarmTurn)
	}
	token := s.swarmThreadTokens[th.ID]
	if token == "" {
		var b [24]byte
		_, _ = rand.Read(b[:])
		token = "ms1_" + hex.EncodeToString(b[:])
		s.swarmThreadTokens[th.ID] = token
	}
	req.SwarmMCPURL = url
	req.SwarmMCPToken = token
	s.swarmTurns[token] = activeSwarmTurn{
		threadID:            th.ID,
		coordinatorThreadID: coordID,
		memberID:            th.MemberID,
		actorName:           actorName,
		isWorker:            isWorker,
	}
	s.swarmTurnMu.Unlock()

	return func() {
		s.swarmTurnMu.Lock()
		if cur, ok := s.swarmTurns[token]; ok && cur.threadID == th.ID {
			delete(s.swarmTurns, token)
		}
		s.swarmTurnMu.Unlock()
	}
}

func (s *Server) lookupSwarmTurn(r *http.Request) (activeSwarmTurn, bool) {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return activeSwarmTurn{}, false
	}
	token := strings.TrimSpace(auth[len("bearer "):])
	if token == "" {
		return activeSwarmTurn{}, false
	}
	s.swarmTurnMu.RLock()
	active, ok := s.swarmTurns[token]
	s.swarmTurnMu.RUnlock()
	return active, ok
}

func swarmMCPTools(isWorker bool) []map[string]any {
	tools := []map[string]any{
		{
			"name":        "swarm_status",
			"title":       "Swarm status",
			"description": "Inspect the current Morph Swarm title, goal, all workers (name, threadId, model, workspace/branch, status, latestSummary), and recent shared board posts.",
			"inputSchema": map[string]any{
				"type":                 "object",
				"properties":           map[string]any{},
				"additionalProperties": false,
			},
		},
		{
			"name":        "swarm_board_read",
			"title":       "Read swarm board",
			"description": "Read recent messages posted on the shared swarm message board.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"limit": map[string]any{
						"type":        "integer",
						"description": "Max recent messages to return (default 20, max 100).",
					},
				},
				"additionalProperties": false,
			},
		},
		{
			"name":        "swarm_board_post",
			"title":       "Post to swarm board",
			"description": "Post a message to the shared swarm board. Mentioning @<worker-name> (or @all) automatically wakes waiting workers to act on the message.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"body": map[string]any{
						"type":        "string",
						"description": "Message body. Include @<worker-name> to wake a waiting worker.",
					},
				},
				"required":             []string{"body"},
				"additionalProperties": false,
			},
		},
	}
	if isWorker {
		return tools
	}
	return append(tools,
		map[string]any{
			"name":        "swarm_title",
			"title":       "Set swarm title & goal",
			"description": "Set a short title and goal for the active Morph Swarm.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"title": map[string]any{"type": "string", "description": "Short swarm title"},
					"goal":  map[string]any{"type": "string", "description": "Optional concise goal summary"},
				},
				"required":             []string{"title"},
				"additionalProperties": false,
			},
		},
		map[string]any{
			"name":        "swarm_add",
			"title":       "Add swarm worker",
			"description": "Spawn one or more named worker threads in this swarm (harness-agnostic: pin any model like claude/..., codex/..., agy/..., deepseek/..., or omit to inherit). Use workspace='worktree' for parallel code edits.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"name": map[string]any{
						"type":        "string",
						"description": "Lowercase worker roster name (a-z, 0-9, -, _, max 24 chars). When tasks is provided, spawns <name>-1..k.",
					},
					"brief": map[string]any{
						"type":        "string",
						"description": "Clear assignment: what the worker owns, constraints, and what done looks like.",
					},
					"tasks": map[string]any{
						"type":        "array",
						"items":       map[string]any{"type": "string"},
						"description": "Optional per-worker slices to spawn a sharded group (<name>-1..<name>-k).",
					},
					"workspace": map[string]any{
						"type":        "string",
						"enum":        []string{"inherit", "worktree", "share", "branch"},
						"description": "'inherit' (default) shares the coordinator workspace; 'worktree' (alias 'share'/'branch') creates an isolated git worktree and branch.",
					},
					"model": map[string]any{
						"type":        "string",
						"description": "Optional model ID override (e.g. 'claude/claude-sonnet-5-5', 'codex/gpt-6.2-sol', 'agy/gemini-4-neon-medium'). Omit to inherit coordinator model.",
					},
					"effort": map[string]any{
						"type":        "string",
						"enum":        []string{"low", "medium", "high", "xhigh", "max"},
						"description": "Optional reasoning effort override.",
					},
					"base_branch": map[string]any{
						"type":        "string",
						"description": "Optional base branch when workspace='worktree'.",
					},
				},
				"required":             []string{"name", "brief"},
				"additionalProperties": false,
			},
		},
		map[string]any{
			"name":        "swarm_wait",
			"title":       "Wait for swarm workers",
			"description": "Wait for active swarm workers to finish their current turns without polling, returning their updated statuses and summaries.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"workers": map[string]any{
						"type":        "array",
						"items":       map[string]any{"type": "string"},
						"description": "Optional list of worker names to wait for. Omit to wait for all active workers.",
					},
					"timeout_seconds": map[string]any{
						"type":        "integer",
						"description": "Max seconds to wait (default 90, max 180).",
					},
				},
				"additionalProperties": false,
			},
		},
		map[string]any{
			"name":        "swarm_kill",
			"title":       "Kill swarm worker",
			"description": "Stop a worker thread permanently and optionally remove its isolated git worktree.",
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"name": map[string]any{
						"type":        "string",
						"description": "Worker name to kill.",
					},
					"remove_worktree": map[string]any{
						"type":        "boolean",
						"description": "If true, also remove the worker's isolated git worktree directory (default false).",
					},
				},
				"required":             []string{"name"},
				"additionalProperties": false,
			},
		},
	)
}

func (s *Server) handleSwarmMCP(w http.ResponseWriter, r *http.Request) {
	if !isDirectLocalCall(r) {
		http.Error(w, `{"error":"swarm_mcp_local_only"}`, http.StatusForbidden)
		return
	}
	if r.Method != http.MethodPost {
		w.Header().Set("Allow", http.MethodPost)
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	active, ok := s.lookupSwarmTurn(r)
	if !ok {
		http.Error(w, `{"error":"invalid_swarm_token"}`, http.StatusUnauthorized)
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
	replyToolJSON := func(v any, isErr bool) {
		raw, _ := json.MarshalIndent(v, "", "  ")
		reply(map[string]any{
			"content": []map[string]any{{"type": "text", "text": string(raw)}},
			"isError": isErr,
		})
	}
	replyToolErr := func(errMsg string) {
		reply(map[string]any{
			"content": []map[string]any{{"type": "text", "text": errMsg}},
			"isError": true,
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
			"serverInfo":      map[string]any{"name": harness.SwarmMCPServerName, "version": Version},
			"instructions":    "Coordinate multi-agent Morph Swarm workers across any model/harness with shared board and optional git worktree isolation.",
		})
	case "ping":
		reply(map[string]any{})
	case "tools/list":
		reply(map[string]any{"tools": swarmMCPTools(active.isWorker)})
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
		case "swarm_status":
			snap := s.getSwarmSnapshot(active.coordinatorThreadID)
			replyToolJSON(map[string]any{"swarm": snap}, false)

		case "swarm_board_read":
			var args struct {
				Limit int `json:"limit"`
			}
			_ = json.Unmarshal(callParams.Arguments, &args)
			limit := args.Limit
			if limit <= 0 {
				limit = 20
			}
			if limit > 100 {
				limit = 100
			}
			snap := s.getSwarmSnapshot(active.coordinatorThreadID)
			var msgs []SwarmMessage
			if snap != nil {
				msgs = snap.Board
				if len(msgs) > limit {
					msgs = msgs[len(msgs)-limit:]
				}
			}
			replyToolJSON(map[string]any{"messages": msgs}, false)

		case "swarm_board_post":
			var args struct {
				Body string `json:"body"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			posted, woken, err := s.postSwarmBoard(active.coordinatorThreadID, active.memberID, active.actorName, args.Body)
			if err != nil {
				replyToolErr(err.Error())
				return
			}
			replyToolJSON(map[string]any{"message": posted, "wokenWorkers": woken}, false)

		case "swarm_title":
			if active.isWorker {
				replyToolErr("swarm_title is coordinator-only")
				return
			}
			var args struct {
				Title string `json:"title"`
				Goal  string `json:"goal"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			snap := s.setSwarmTitle(active.coordinatorThreadID, active.memberID, args.Title, args.Goal)
			replyToolJSON(map[string]any{"swarm": snap}, false)

		case "swarm_add":
			if active.isWorker {
				replyToolErr("swarm_add is coordinator-only")
				return
			}
			var args struct {
				Name       string   `json:"name"`
				Brief      string   `json:"brief"`
				Tasks      []string `json:"tasks"`
				Workspace  string   `json:"workspace"`
				Model      string   `json:"model"`
				Effort     string   `json:"effort"`
				BaseBranch string   `json:"base_branch"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			workers, err := s.addSwarmWorkers(r.Context(), active.coordinatorThreadID, active.memberID, swarmWorkerSpec{
				Name:       args.Name,
				Brief:      args.Brief,
				Tasks:      args.Tasks,
				Workspace:  args.Workspace,
				Model:      args.Model,
				Effort:     model.ReasoningEffort(strings.TrimSpace(args.Effort)),
				BaseBranch: args.BaseBranch,
			})
			if err != nil {
				replyToolErr(err.Error())
				return
			}
			replyToolJSON(map[string]any{"workers": workers}, false)

		case "swarm_wait":
			if active.isWorker {
				replyToolErr("swarm_wait is coordinator-only")
				return
			}
			var args struct {
				Workers        []string `json:"workers"`
				TimeoutSeconds int      `json:"timeout_seconds"`
			}
			_ = json.Unmarshal(callParams.Arguments, &args)
			timeout := time.Duration(args.TimeoutSeconds) * time.Second
			snap, timedOut := s.waitSwarmWorkers(r.Context(), active.coordinatorThreadID, args.Workers, timeout)
			replyToolJSON(map[string]any{"swarm": snap, "timedOut": timedOut}, false)

		case "swarm_kill":
			if active.isWorker {
				replyToolErr("swarm_kill is coordinator-only")
				return
			}
			var args struct {
				Name           string `json:"name"`
				RemoveWorktree bool   `json:"remove_worktree"`
			}
			if err := json.Unmarshal(callParams.Arguments, &args); err != nil {
				replyErr(-32602, "Invalid arguments")
				return
			}
			worker, err := s.killSwarmWorker(r.Context(), active.coordinatorThreadID, args.Name, args.RemoveWorktree)
			if err != nil {
				replyToolErr(err.Error())
				return
			}
			replyToolJSON(map[string]any{"worker": worker}, false)

		default:
			replyErr(-32602, fmt.Sprintf("Unknown tool: %s", callParams.Name))
		}
	default:
		replyErr(-32601, fmt.Sprintf("Method not found: %s", msg.Method))
	}
}
