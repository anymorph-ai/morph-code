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
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type activeMemoryTurn struct {
	memberID        string
	threadID        string
	repoKey         string
	personalRepoKey string
	readOnly        bool
	personalEnabled bool
}

func (s *Server) memoryMCPURL() string {
	base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/")
	if base == "" {
		return ""
	}
	return base + harness.MemoryMCPPath
}

func (s *Server) evictMemoryThreadToken(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	s.memoryTurnMu.Lock()
	if tok, ok := s.memoryThreadTokens[threadID]; ok {
		delete(s.memoryThreadTokens, threadID)
		delete(s.memoryTurns, tok)
	}
	s.memoryTurnMu.Unlock()
}

func (s *Server) attachMemoryForTurn(th *model.Thread, req *harness.TurnRequest) func() {
	return s.attachWorkflowMemory(th, req, slashExpansion{})
}

func (s *Server) attachWorkflowMemory(th *model.Thread, req *harness.TurnRequest, _ slashExpansion) func() {
	if req == nil || req.IsStaff || req.IsInternalMemory {
		return func() {}
	}
	req.MemoryPrefetchHints = ""
	mode := memory.MemoryModeInherit
	if th != nil {
		mode = memory.NormalizeThreadMemoryMode(th.MemoryMode)
	}
	if mode == memory.MemoryModeOff {
		req.MemoryDisabled = true
		return func() {}
	}

	var (
		st              *memory.Store
		personalCfg     memory.Config
		personalEnabled bool
	)
	if s.memoryMgr != nil {
		if loaded, err := s.memoryMgr.StoreFor(req.MemberID); err == nil && loaded != nil {
			st = loaded
			if cfg, cErr := st.LoadConfig(); cErr == nil {
				personalCfg = cfg
				personalEnabled = cfg.Enabled
			}
		}
	}
	if !personalEnabled {
		return func() {}
	}

	rawRepoKey, _ := memory.ResolveRepoKey(req.WorkspacePath)
	personalRepoKey := rawRepoKey
	if personalCfg.IsRepoExcluded(personalRepoKey) {
		personalRepoKey = ""
	}

	snapshot := ""
	if th != nil {
		snapshot = strings.TrimSpace(th.MemorySnapshot)
	}
	if snapshot == "" {
		dual := memory.BuildDualInjectionSummary(st, rawRepoKey, mode, memory.MaxDualInjectedTokens)
		if dual.Text != "" {
			snapshot = dual.Text
			if th != nil && th.ID != "" {
				updatedStr := time.Now().UTC().Format(time.RFC3339)
				if dual.UpdatedAt != nil && !dual.UpdatedAt.IsZero() {
					updatedStr = dual.UpdatedAt.UTC().Format(time.RFC3339)
				}
				th.MemorySnapshot = snapshot
				th.MemoryTokens = dual.TotalTokens
				th.PersonalMemoryTokens = dual.PersonalTokens
				th.MemoryUpdatedAt = updatedStr
				_, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
					if t.MemorySnapshot == "" {
						t.MemorySnapshot = snapshot
						t.MemoryTokens = dual.TotalTokens
						t.PersonalMemoryTokens = dual.PersonalTokens
						t.MemoryUpdatedAt = updatedStr
					}
				})
			}
		}
	}

	if strings.TrimSpace(req.Prompt) != "" {
		req.MemoryPrefetchHints = memory.BuildTurnPrefetchHints(
			st,
			rawRepoKey,
			mode,
			req.Prompt,
			nil,
			memory.MaxPrefetchTokens,
		)
	}

	readOnly := mode == memory.MemoryModeReadOnly || req.AccessMode == model.AccessPlan
	req.MemorySummaryPrompt = snapshot
	req.MemoryReadOnly = readOnly
	req.DisableCodexNativeMemory = personalCfg.DisableCodexNativeMemory
	req.DisableClaudeAutoMemory = personalCfg.DisableClaudeAutoMemory

	return s.registerMemoryTurn(req, activeMemoryTurn{
		memberID:        req.MemberID,
		threadID:        req.ThreadID,
		repoKey:         rawRepoKey,
		personalRepoKey: personalRepoKey,
		readOnly:        readOnly,
		personalEnabled: personalEnabled,
	})
}

func (s *Server) registerMemoryTurn(req *harness.TurnRequest, turn activeMemoryTurn) func() {
	url := s.memoryMCPURL()
	if url == "" || req.ThreadID == "" {
		return func() {}
	}
	s.memoryTurnMu.Lock()
	if s.memoryThreadTokens == nil {
		s.memoryThreadTokens = make(map[string]string)
	}
	if s.memoryTurns == nil {
		s.memoryTurns = make(map[string]activeMemoryTurn)
	}
	token := s.memoryThreadTokens[req.ThreadID]
	if token == "" {
		var b [24]byte
		_, _ = rand.Read(b[:])
		token = "mm1_" + hex.EncodeToString(b[:])
		s.memoryThreadTokens[req.ThreadID] = token
	}
	req.MemoryMCPURL = url
	req.MemoryMCPToken = token
	s.memoryTurns[token] = turn
	s.memoryTurnMu.Unlock()

	threadID := req.ThreadID
	return func() {
		s.memoryTurnMu.Lock()
		if cur, ok := s.memoryTurns[token]; ok && cur.threadID == threadID {
			delete(s.memoryTurns, token)
		}
		s.memoryTurnMu.Unlock()
	}
}

func (s *Server) lookupMemoryTurn(r *http.Request) (activeMemoryTurn, bool) {
	auth := strings.TrimSpace(r.Header.Get("Authorization"))
	if !strings.HasPrefix(strings.ToLower(auth), "bearer ") {
		return activeMemoryTurn{}, false
	}
	token := strings.TrimSpace(auth[len("bearer "):])
	if token == "" {
		return activeMemoryTurn{}, false
	}
	s.memoryTurnMu.RLock()
	active, ok := s.memoryTurns[token]
	s.memoryTurnMu.RUnlock()
	if !ok {
		return activeMemoryTurn{}, false
	}
	if strings.TrimSpace(r.Header.Get(harness.MemoryMCPReadOnlyHeader)) == "1" {
		active.readOnly = true
	}
	return active, true
}

func memoryMCPTools(turn activeMemoryTurn) []map[string]any {
	tools := []map[string]any{
		{
			"name":        "memory_search",
			"title":       "Search local memory",
			"description": "Search local personal memory (FTS5 + substring + recency/usage ranking) and optionally past session rollout summaries.",
			"annotations": map[string]any{"readOnlyHint": true, "destructiveHint": false},
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"query":            map[string]any{"type": "string", "description": "Search keywords or phrase."},
					"scope":            map[string]any{"type": "string", "enum": []string{"all", "global", "project"}, "description": "Scope filter (default 'all')."},
					"kind":             map[string]any{"type": "string", "enum": []string{"preference", "decision", "fact", "workflow", "pitfall", "feedback", "reference"}, "description": "Optional memory kind filter."},
					"include_rollouts": map[string]any{"type": "boolean", "description": "Also search past session rollout summaries."},
					"limit":            map[string]any{"type": "integer", "minimum": 1, "maximum": 20, "description": "Max results (default 8)."},
				},
				"required": []string{"query"},
			},
		},
		{
			"name":        "memory_read",
			"title":       "Read memory handbook or item",
			"description": "Read a detailed memory handbook (global, project, current), a specific memory item by ID, or a past session rollout summary by slug.",
			"annotations": map[string]any{"readOnlyHint": true, "destructiveHint": false},
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"target": map[string]any{"type": "string", "description": "Target: 'global', 'project', 'current', a memory item ID ('mem-...'), or 'rollout:<slug>'."},
				},
				"required": []string{"target"},
			},
		},
		{
			"name":        "memory_list",
			"title":       "List memory items",
			"description": "List saved local memory items filtered by scope, kind, or status.",
			"annotations": map[string]any{"readOnlyHint": true, "destructiveHint": false},
			"inputSchema": map[string]any{
				"type": "object",
				"properties": map[string]any{
					"scope":  map[string]any{"type": "string", "enum": []string{"all", "global", "project"}},
					"kind":   map[string]any{"type": "string", "enum": []string{"preference", "decision", "fact", "workflow", "pitfall", "feedback", "reference"}},
					"status": map[string]any{"type": "string", "enum": []string{"active", "superseded", "archived"}},
					"limit":  map[string]any{"type": "integer", "minimum": 1, "maximum": 50},
				},
			},
		},
	}
	if !turn.readOnly {
		tools = append(tools,
			map[string]any{
				"name":        "memory_save",
				"title":       "Save memory item",
				"description": "Explicitly save or update a durable preference, decision, workflow, pitfall, or fact in local memory.",
				"annotations": map[string]any{"readOnlyHint": false, "destructiveHint": false},
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"scope":   map[string]any{"type": "string", "enum": []string{"global", "project"}},
						"kind":    map[string]any{"type": "string", "enum": []string{"preference", "decision", "fact", "workflow", "pitfall", "feedback", "reference"}},
						"title":   map[string]any{"type": "string"},
						"content": map[string]any{"type": "string"},
						"pin":     map[string]any{"type": "boolean"},
					},
					"required": []string{"title", "content"},
				},
			},
			map[string]any{
				"name":        "memory_forget",
				"title":       "Forget memory item",
				"description": "Archive/remove a local memory item by ID or search query.",
				"annotations": map[string]any{"readOnlyHint": false, "destructiveHint": true},
				"inputSchema": map[string]any{
					"type": "object",
					"properties": map[string]any{
						"id":    map[string]any{"type": "string"},
						"query": map[string]any{"type": "string"},
					},
				},
			},
		)
	}
	return tools
}

func (s *Server) handleMemoryMCP(w http.ResponseWriter, r *http.Request) {
	if !isDirectLocalCall(r) {
		http.Error(w, `{"error":"memory_mcp_local_only"}`, http.StatusForbidden)
		return
	}
	if r.Method != http.MethodPost {
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	turn, ok := s.lookupMemoryTurn(r)
	if !ok {
		http.Error(w, `{"error":"unauthorized"}`, http.StatusUnauthorized)
		return
	}
	if s.memoryMgr == nil {
		http.Error(w, `{"error":"memory_unavailable"}`, http.StatusServiceUnavailable)
		return
	}
	var st *memory.Store
	if turn.personalEnabled {
		loaded, err := s.memoryMgr.StoreFor(turn.memberID)
		if err != nil {
			http.Error(w, `{"error":"memory_store_error"}`, http.StatusInternalServerError)
			return
		}
		st = loaded
	}

	var msg struct {
		JSONRPC string          `json:"jsonrpc"`
		ID      any             `json:"id"`
		Method  string          `json:"method"`
		Params  json.RawMessage `json:"params"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 4<<20)).Decode(&msg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"jsonrpc": "2.0",
			"id":      nil,
			"error":   map[string]any{"code": -32700, "message": "parse error"},
		})
		return
	}
	if msg.ID == nil && strings.HasPrefix(msg.Method, "notifications/") {
		w.WriteHeader(http.StatusAccepted)
		return
	}
	reply := func(res any) {
		writeJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"result":  res,
		})
	}
	replyErr := func(code int, message string) {
		writeJSON(w, http.StatusOK, map[string]any{
			"jsonrpc": "2.0",
			"id":      msg.ID,
			"error":   map[string]any{"code": code, "message": message},
		})
	}
	replyTool := func(text string, isErr bool) {
		reply(map[string]any{
			"content": []map[string]any{{"type": "text", "text": text}},
			"isError": isErr,
		})
	}

	switch msg.Method {
	case "initialize":
		reply(map[string]any{
			"protocolVersion": "2024-11-05",
			"capabilities":    map[string]any{"tools": map[string]any{}},
			"serverInfo":      map[string]any{"name": harness.MemoryMCPServerName, "version": Version},
		})
	case "ping":
		reply(map[string]any{})
	case "tools/list":
		reply(map[string]any{"tools": memoryMCPTools(turn)})
	case "tools/call":
		var callParams struct {
			Name      string          `json:"name"`
			Arguments json.RawMessage `json:"arguments"`
		}
		if err := json.Unmarshal(msg.Params, &callParams); err != nil {
			replyErr(-32602, "invalid tools/call params")
			return
		}
		text, isErr := s.execMemoryMCPTool(st, turn, callParams.Name, callParams.Arguments)
		replyTool(text, isErr)
	default:
		replyErr(-32601, fmt.Sprintf("Method not found: %s", msg.Method))
	}
}

func (s *Server) execMemoryMCPTool(st *memory.Store, turn activeMemoryTurn, toolName string, rawArgs json.RawMessage) (string, bool) {
	now := time.Now().UTC()
	if st == nil {
		return "local memory is disabled", true
	}
	switch toolName {
	case "memory_search":
		var args struct {
			Query           string `json:"query"`
			Scope           string `json:"scope"`
			Kind            string `json:"kind"`
			IncludeRollouts bool   `json:"include_rollouts"`
			Limit           int    `json:"limit"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		q := strings.TrimSpace(args.Query)
		if q == "" {
			return "query is required", true
		}
		limit := args.Limit
		if limit <= 0 {
			limit = 8
		}
		if limit > 20 {
			limit = 20
		}
		scopeArg := strings.ToLower(strings.TrimSpace(args.Scope))
		kind := memory.ItemKind(strings.TrimSpace(args.Kind))

		var persScope memory.Scope
		persRepo := turn.personalRepoKey
		skip := false
		switch scopeArg {
		case "global":
			persScope = memory.ScopeGlobal
			persRepo = ""
		case "project":
			if turn.personalRepoKey == "" {
				skip = true
			} else {
				persScope = memory.ScopeProject
			}
		default:
			if turn.personalRepoKey == "" {
				persScope = memory.ScopeGlobal
			}
		}
		var b strings.Builder
		if !skip {
			hits, err := st.SearchItems(q, persScope, persRepo, kind, false, limit)
			if err != nil {
				return "search failed: " + err.Error(), true
			}
			var filtered []memory.SearchResult
			for _, h := range hits {
				if h.Item == nil {
					continue
				}
				if h.Item.Scope == memory.ScopeProject && (turn.personalRepoKey == "" || h.Item.RepoKey != turn.personalRepoKey) {
					continue
				}
				filtered = append(filtered, h)
			}
			if len(filtered) > 0 {
				b.WriteString("## Matching Memory Items\n")
				for _, h := range filtered {
					_ = st.RecordCitation(h.Item.ID, turn.threadID, "memory_search", q, now)
					pin := ""
					if h.Item.Pinned {
						pin = " [pinned]"
					}
					fmt.Fprintf(&b, "- `%s` [%s/%s]%s **%s**: %s\n", h.Item.ID, h.Item.Scope, h.Item.Kind, pin, h.Item.Title, h.Item.Content)
				}
			}
		}
		if args.IncludeRollouts {
			rollouts, err := st.SearchRollouts(q, turn.personalRepoKey, 4)
			if err == nil && len(rollouts) > 0 {
				if b.Len() > 0 {
					b.WriteString("\n")
				}
				b.WriteString("## Matching Past Session Rollouts\n")
				for _, r := range rollouts {
					if r.Rollout != nil {
						fmt.Fprintf(&b, "- `rollout:%s` (%s): %s\n", r.Rollout.Slug, r.Rollout.UpdatedAt.Format("2006-01-02"), r.Rollout.RolloutSummary)
					}
				}
			}
		}
		if b.Len() == 0 {
			return fmt.Sprintf("No matching memory items found for %q.", q), false
		}
		return strings.TrimSpace(b.String()), false

	case "memory_read":
		var args struct {
			Target string `json:"target"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		key := strings.TrimSpace(args.Target)
		if key == "" {
			return "target is required", true
		}
		switch strings.ToLower(key) {
		case "global":
			raw, _ := st.ReadHandbook(memory.ScopeGlobal, "")
			if strings.TrimSpace(raw) == "" {
				return "Global memory handbook is empty.", false
			}
			return raw, false
		case "project", "current":
			if turn.personalRepoKey == "" {
				return "Current project has no scoped memory.", false
			}
			raw, _ := st.ReadHandbook(memory.ScopeProject, turn.personalRepoKey)
			if strings.TrimSpace(raw) == "" {
				return "Project memory handbook is empty.", false
			}
			return raw, false
		default:
			if slug, ok := strings.CutPrefix(key, "rollout:"); ok {
				ro, err := st.ReadRollout(strings.TrimSpace(slug))
				if err != nil {
					return "rollout not found: " + slug, true
				}
				return ro.RolloutSummary, false
			}
			it, err := st.GetItem(key)
			if err != nil {
				return "memory item not found: " + key, true
			}
			if it.Scope == memory.ScopeProject && it.RepoKey != "" && it.RepoKey != turn.personalRepoKey {
				return "memory item not accessible in current workspace scope: " + key, true
			}
			_ = st.RecordCitation(it.ID, turn.threadID, "memory_read", key, now)
			b, _ := json.MarshalIndent(it, "", "  ")
			return string(b), false
		}

	case "memory_list":
		var args struct {
			Scope  string `json:"scope"`
			Kind   string `json:"kind"`
			Status string `json:"status"`
			Limit  int    `json:"limit"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		limit := args.Limit
		if limit <= 0 {
			limit = 20
		}
		if limit > 50 {
			limit = 50
		}
		status := memory.ItemStatus(strings.TrimSpace(args.Status))
		if status == "" {
			status = memory.StatusActive
		}
		kind := memory.ItemKind(strings.TrimSpace(args.Kind))
		var items []memory.MemoryItem
		switch strings.ToLower(strings.TrimSpace(args.Scope)) {
		case "global":
			list, err := st.ListItems(memory.ItemFilter{Scope: memory.ScopeGlobal, Status: status, Kind: kind, Limit: limit})
			if err != nil {
				return "list failed: " + err.Error(), true
			}
			items = list
		case "project":
			if turn.personalRepoKey != "" {
				list, err := st.ListItems(memory.ItemFilter{Scope: memory.ScopeProject, RepoKey: turn.personalRepoKey, Status: status, Kind: kind, Limit: limit})
				if err != nil {
					return "list failed: " + err.Error(), true
				}
				items = list
			}
		default:
			globList, err := st.ListItems(memory.ItemFilter{Scope: memory.ScopeGlobal, Status: status, Kind: kind, Limit: limit})
			if err != nil {
				return "list failed: " + err.Error(), true
			}
			items = append(items, globList...)
			if turn.personalRepoKey != "" && len(items) < limit {
				projList, err := st.ListItems(memory.ItemFilter{Scope: memory.ScopeProject, RepoKey: turn.personalRepoKey, Status: status, Kind: kind, Limit: limit - len(items)})
				if err != nil {
					return "list failed: " + err.Error(), true
				}
				items = append(items, projList...)
			}
		}
		if len(items) == 0 {
			return "No memory items match the filter.", false
		}
		var b strings.Builder
		for _, it := range items {
			pin := ""
			if it.Pinned {
				pin = " [pinned]"
			}
			fmt.Fprintf(&b, "- `%s` [%s/%s]%s **%s**: %s\n", it.ID, it.Scope, it.Kind, pin, it.Title, it.Content)
		}
		return strings.TrimSpace(b.String()), false

	case "memory_save":
		if turn.readOnly {
			return "memory_save is unavailable in read-only mode", true
		}
		var args struct {
			Scope   string `json:"scope"`
			Kind    string `json:"kind"`
			Title   string `json:"title"`
			Content string `json:"content"`
			Pin     *bool  `json:"pin"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		title := strings.TrimSpace(args.Title)
		content := strings.TrimSpace(args.Content)
		if title == "" || content == "" {
			return "title and content are required", true
		}
		if injected, reason := memory.DetectPromptInjection(title, content); injected {
			return fmt.Sprintf("rejected unsafe memory content (%s)", reason), true
		}
		cleanTitle, _ := memory.RedactSecrets(title)
		cleanContent, _ := memory.RedactSecrets(content)
		if memory.IsRedactedCoreValue(cleanTitle, cleanContent) {
			return "refused to store secret or credential value in memory", true
		}
		scope := memory.ScopeProject
		repoKey := turn.personalRepoKey
		if strings.EqualFold(strings.TrimSpace(args.Scope), "global") || repoKey == "" {
			scope = memory.ScopeGlobal
			repoKey = ""
		}
		pinned := true
		if args.Pin != nil {
			pinned = *args.Pin
		}
		kind := memory.ItemKind(strings.TrimSpace(args.Kind))
		if kind == "" {
			kind = memory.KindFact
		}
		saved, err := st.UpsertItem(memory.MemoryItem{
			Scope:           scope,
			RepoKey:         repoKey,
			Kind:            kind,
			Title:           cleanTitle,
			Content:         cleanContent,
			Confidence:      1.0,
			Stability:       memory.StabilityDurable,
			Source:          memory.SourceManual,
			Pinned:          pinned,
			Status:          memory.StatusActive,
			SourceThreadID:  turn.threadID,
			ObservedDate:    now.Format("2006-01-02"),
			LastConfirmedAt: now,
		})
		if err != nil {
			return "save failed: " + err.Error(), true
		}
		cfg, _ := st.LoadConfig()
		_ = st.RerenderScope(scope, repoKey, cfg, true, now)
		if s.memoryMgr != nil {
			s.memoryMgr.Emit(turn.memberID, "memory_updated", map[string]any{"action": "save", "item": saved})
		}
		return fmt.Sprintf("Saved memory `%s` (%s/%s): **%s**", saved.ID, saved.Scope, saved.Kind, saved.Title), false

	case "memory_forget":
		if turn.readOnly {
			return "memory_forget is unavailable in read-only mode", true
		}
		var args struct {
			ID    string `json:"id"`
			Query string `json:"query"`
		}
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return "invalid arguments: " + err.Error(), true
		}
		targetID := strings.TrimSpace(args.ID)
		if targetID == "" && strings.TrimSpace(args.Query) != "" {
			hits, err := st.SearchItems(strings.TrimSpace(args.Query), "", turn.personalRepoKey, "", false, 3)
			if err != nil {
				return "search failed: " + err.Error(), true
			}
			for _, h := range hits {
				if h.Item != nil {
					targetID = h.Item.ID
					break
				}
			}
		}
		if targetID == "" {
			return "no matching memory item found to forget", true
		}
		it, err := st.GetItem(targetID)
		if err != nil {
			return "memory item not found: " + targetID, true
		}
		if it.Scope == memory.ScopeProject && it.RepoKey != "" && it.RepoKey != turn.personalRepoKey {
			return "memory item not accessible in current workspace scope: " + targetID, true
		}
		if err := st.ArchiveItem(targetID, now); err != nil {
			return "forget failed: " + err.Error(), true
		}
		cfg, _ := st.LoadConfig()
		_ = st.RerenderScope(it.Scope, it.RepoKey, cfg, true, now)
		if s.memoryMgr != nil {
			s.memoryMgr.Emit(turn.memberID, "memory_updated", map[string]any{"action": "forget", "id": targetID})
		}
		return fmt.Sprintf("Forgot memory `%s` (**%s**).", it.ID, it.Title), false

	default:
		return "unknown memory tool: " + toolName, true
	}
}
