package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type memorySSEEvent struct {
	MemberID string
	Type     string
	Payload  any
}

type serverMemoryThreadProvider struct {
	s *Server
}

func (p *serverMemoryThreadProvider) ListMemberIDs() []string {
	seen := make(map[string]bool)
	for _, th := range p.s.store.ListThreads("", "") {
		m := strings.TrimSpace(th.MemberID)
		if m != "" {
			seen[m] = true
		}
	}
	out := make([]string, 0, len(seen))
	for m := range seen {
		out = append(out, m)
	}
	return out
}

func (p *serverMemoryThreadProvider) ListMemberThreads(memberID string) []memory.ThreadRecord {
	threads := p.s.store.ListThreads(memberID, "")
	projects := p.s.store.ListProjects(memberID)
	projByID := make(map[string]model.Project, len(projects))
	for _, pr := range projects {
		projByID[pr.ID] = pr
	}
	out := make([]memory.ThreadRecord, 0, len(threads))
	for _, th := range threads {
		// A side chat is a throwaway question about another thread, not work to learn from.
		if th.IsHiddenChild() {
			continue
		}
		ws := strings.TrimSpace(th.WorktreePath)
		if ws == "" {
			if pr, ok := projByID[th.ProjectID]; ok {
				ws = pr.WorkspacePath
			}
		}
		imported := strings.HasPrefix(th.ID, "imp-") || strings.HasPrefix(th.Title, "[Imported]")
		out = append(out, memory.ThreadRecord{
			Thread:        th,
			WorkspacePath: ws,
			Imported:      imported,
			Internal:      strings.HasPrefix(th.ProjectID, "staff-"),
		})
	}
	return out
}

func (p *serverMemoryThreadProvider) ListThreadMessages(threadID string) []model.Message {
	return p.s.store.ListMessages(threadID)
}

func (p *serverMemoryThreadProvider) ActiveTurnCount() int {
	p.s.turnMu.Lock()
	defer p.s.turnMu.Unlock()
	return len(p.s.turns)
}

func (p *serverMemoryThreadProvider) ResolveProjectRepoKey(projectID string) string {
	pid := strings.TrimSpace(projectID)
	if pid == "" {
		return ""
	}
	projects := p.s.store.ListProjects("")
	for _, pr := range projects {
		if pr.ID == pid {
			if rk, _ := memory.ResolveRepoKey(pr.WorkspacePath); rk != "" {
				return rk
			}
		}
	}
	// Canonical fallback only when unambiguous across distinct members.
	canon := memory.CanonicalKey(pid)
	var matchedRepo string
	var matchedOwner string
	for _, pr := range projects {
		if memory.CanonicalKey(pr.ID) != canon {
			continue
		}
		rk, _ := memory.ResolveRepoKey(pr.WorkspacePath)
		if rk == "" {
			continue
		}
		if matchedRepo != "" && matchedOwner != pr.MemberID {
			return ""
		}
		matchedRepo = rk
		matchedOwner = pr.MemberID
	}
	return matchedRepo
}

func (s *Server) resolveMemberProjectRepoKey(memberID, projectID string) string {
	pid := strings.TrimSpace(projectID)
	if pid == "" {
		return ""
	}
	projects := s.listMemberProjects(memberID)
	for _, pr := range projects {
		if !s.recordOwnedBy(pr.MemberID, memberID) {
			continue
		}
		if pr.ID == pid {
			rk, _ := memory.ResolveRepoKey(pr.WorkspacePath)
			return rk
		}
	}
	canon := memory.CanonicalKey(pid)
	for _, pr := range projects {
		if !s.recordOwnedBy(pr.MemberID, memberID) {
			continue
		}
		if memory.CanonicalKey(pr.ID) == canon {
			rk, _ := memory.ResolveRepoKey(pr.WorkspacePath)
			return rk
		}
	}
	return ""
}

func envBoolTruthy(key string) bool {
	switch strings.ToLower(strings.TrimSpace(os.Getenv(key))) {
	case "1", "true", "yes", "on":
		return true
	default:
		return false
	}
}

func (s *Server) initMemoryManager() {
	if strings.TrimSpace(s.opts.DataRoot) == "" {
		return
	}
	s.memorySubs = make(map[chan memorySSEEvent]struct{})
	localCompleter := memory.FuncCompleter(s.completeInternalMemory)
	s.memoryMgr = memory.NewManager(memory.ManagerOptions{
		DataRoot:          s.opts.DataRoot,
		BackgroundEnabled: s.isLocalMacBridge(),
		Threads:           &serverMemoryThreadProvider{s: s},
		Phase1Completer:   localCompleter,
		Phase2Completer:   localCompleter,
		OnEvent:           s.broadcastMemoryEvent,
	})
}

// StartMemoryWorker starts the background local auto-memory pipeline.
func (s *Server) StartMemoryWorker(ctx context.Context) {
	if s.memoryMgr != nil {
		s.memoryMgr.Start(ctx)
	}
}

func (s *Server) completeInternalMemory(ctx context.Context, req memory.CompletionRequest) (memory.CompletionResult, error) {
	if s.orch == nil {
		return memory.CompletionResult{}, fmt.Errorf("orchestrator not configured")
	}
	workDir, err := os.MkdirTemp("", "morph-memory-")
	if err != nil {
		return memory.CompletionResult{}, err
	}
	defer os.RemoveAll(workDir)

	prompt := strings.TrimSpace(req.UserPrompt)
	if sys := strings.TrimSpace(req.SystemPrompt); sys != "" {
		prompt = sys + "\n\n" + prompt
	}
	modelID := strings.TrimSpace(req.ModelID)
	if modelID == "" || strings.EqualFold(modelID, "gpt-6-luna") {
		modelID = "auto"
	}
	effort := model.ReasoningEffort(strings.TrimSpace(req.ReasoningEffort))
	if !effort.Valid() {
		effort = model.EffortLow
	}
	if req.Timeout > 0 {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, req.Timeout)
		defer cancel()
	}
	turnReq := harness.TurnRequest{
		MemberID:            req.MemberID,
		ProjectID:           "internal-memory",
		WorkspacePath:       workDir,
		Prompt:              prompt,
		ModelID:             modelID,
		ExecutionTarget:     model.TargetLocal,
		AccessMode:          model.AccessPlan,
		ReasoningEffort:     effort,
		DataRoot:            s.opts.DataRoot,
		UseExclusiveMCP:     true,
		ExclusiveMCPServers: nil,
		IsInternalMemory:    true,
		EphemeralSession:    true,
	}
	res, err := s.orch.Dispatch(ctx, turnReq, nil)
	if err != nil {
		return memory.CompletionResult{}, err
	}
	out := memory.CompletionResult{
		ModelUsed:       modelID,
		ReasoningEffort: string(effort),
	}
	if res != nil {
		out.Content = res.ResponseText
		if res.ActualModelID != "" {
			out.ModelUsed = res.ActualModelID
		}
		if res.Provider != "" {
			out.ProviderUsed = string(res.Provider)
		}
		if res.Usage != nil {
			out.InputTokens = int(res.Usage.InputTokens)
			out.OutputTokens = int(res.Usage.OutputTokens)
			out.CachedTokens = int(res.Usage.CacheReadTokens)
		}
	}
	return out, nil
}

const memoryEventBuffer = 256

func (s *Server) subscribeMemoryEvents() chan memorySSEEvent {
	ch := make(chan memorySSEEvent, memoryEventBuffer)
	s.memorySubMu.Lock()
	if s.memorySubs == nil {
		s.memorySubs = make(map[chan memorySSEEvent]struct{})
	}
	s.memorySubs[ch] = struct{}{}
	s.memorySubMu.Unlock()
	return ch
}

func (s *Server) unsubscribeMemoryEvents(ch chan memorySSEEvent) {
	s.memorySubMu.Lock()
	delete(s.memorySubs, ch)
	s.memorySubMu.Unlock()
}

func (s *Server) broadcastMemoryEvent(memberID, eventType string, payload any) {
	ev := memorySSEEvent{
		MemberID: memory.CanonicalKey(memberID),
		Type:     eventType,
		Payload:  payload,
	}
	s.memorySubMu.Lock()
	for ch := range s.memorySubs {
		select {
		case ch <- ev:
		default:
			delete(s.memorySubs, ch)
			close(ch)
		}
	}
	s.memorySubMu.Unlock()
}

func (s *Server) registerMemoryRoutes() {
	s.mux.HandleFunc(harness.MemoryMCPPath, s.handleMemoryMCP)
	s.mux.HandleFunc("GET /v1/code/memory/config", s.auth(s.handleGetMemoryConfig))
	s.mux.HandleFunc("PUT /v1/code/memory/config", s.auth(s.handlePutMemoryConfig))
	s.mux.HandleFunc("GET /v1/code/memory/status", s.auth(s.handleGetMemoryStatus))
	s.mux.HandleFunc("GET /v1/code/memory/items", s.auth(s.handleListMemoryItems))
	s.mux.HandleFunc("POST /v1/code/memory/items", s.auth(s.handleCreateMemoryItem))
	s.mux.HandleFunc("PATCH /v1/code/memory/items/{id}", s.auth(s.handlePatchMemoryItem))
	s.mux.HandleFunc("DELETE /v1/code/memory/items/{id}", s.auth(s.handleDeleteMemoryItem))
	s.mux.HandleFunc("GET /v1/code/memory/summaries", s.auth(s.handleGetMemorySummaries))
	s.mux.HandleFunc("PUT /v1/code/memory/summaries", s.auth(s.handlePutMemorySummaries))
	s.mux.HandleFunc("GET /v1/code/memory/rollouts", s.auth(s.handleListMemoryRollouts))
	s.mux.HandleFunc("GET /v1/code/memory/rollouts/{slug}", s.auth(s.handleGetMemoryRollout))
	s.mux.HandleFunc("GET /v1/code/memory/runs", s.auth(s.handleListMemoryRuns))
	s.mux.HandleFunc("GET /v1/code/memory/snapshots", s.auth(s.handleListMemorySnapshots))
	s.mux.HandleFunc("POST /v1/code/memory/extract", s.auth(s.handleTriggerMemoryExtract))
	s.mux.HandleFunc("POST /v1/code/memory/consolidate", s.auth(s.handleTriggerMemoryConsolidate))
	s.mux.HandleFunc("POST /v1/code/memory/rollback/{snapshotId}", s.auth(s.handleRollbackMemorySnapshot))
	s.mux.HandleFunc("POST /v1/code/memory/reset", s.auth(s.handleResetMemory))
	s.mux.HandleFunc("POST /v1/code/memory/sync", s.auth(s.handleSyncPersonalMemory))
	s.mux.HandleFunc("GET /v1/code/memory/events", s.auth(s.handleMemoryEventsSSE))
}

func (s *Server) memoryMemberFromReq(r *http.Request) string {
	m := strings.TrimSpace(memberFromReq(r))
	if m == "" {
		return "local"
	}
	return m
}

func (s *Server) resolveQueryRepoKey(r *http.Request, memberID string) string {
	if rk := strings.TrimSpace(r.URL.Query().Get("repoKey")); rk != "" {
		return rk
	}
	if pid := strings.TrimSpace(r.URL.Query().Get("projectId")); pid != "" {
		return s.resolveMemberProjectRepoKey(memberID, pid)
	}
	return ""
}

func (s *Server) handleGetMemoryConfig(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	st, err := s.memoryMgr.StoreFor(s.memoryMemberFromReq(r))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	cfg, err := st.LoadConfig()
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, cfg)
}

func (s *Server) handlePutMemoryConfig(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	cfg, _ := st.LoadConfig()
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&cfg); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	saved, err := st.SaveConfig(cfg)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.memoryMgr.Emit(memberID, "memory_status", s.memoryMgr.Status(memberID))
	writeJSON(w, http.StatusOK, saved)
}

func (s *Server) handleGetMemoryStatus(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	writeJSON(w, http.StatusOK, s.memoryMgr.Status(s.memoryMemberFromReq(r)))
}

func (s *Server) handleListMemoryItems(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	scope := memory.Scope(strings.TrimSpace(r.URL.Query().Get("scope")))
	status := memory.ItemStatus(strings.TrimSpace(r.URL.Query().Get("status")))
	kind := memory.ItemKind(strings.TrimSpace(r.URL.Query().Get("kind")))
	repoKey := s.resolveQueryRepoKey(r, memberID)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	if limit <= 0 || limit > 200 {
		limit = 100
	}

	if q != "" && (status == "" || status == memory.StatusActive || status == memory.StatusArchived) {
		hits, err := st.SearchItems(q, scope, repoKey, kind, status == memory.StatusArchived, limit)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		items := make([]memory.MemoryItem, 0, len(hits))
		for _, h := range hits {
			if h.Item != nil {
				items = append(items, *h.Item)
			}
		}
		writeJSON(w, http.StatusOK, map[string]any{"items": items})
		return
	}

	items, err := st.ListItems(memory.ItemFilter{
		Scope:   scope,
		RepoKey: repoKey,
		Status:  status,
		Kind:    kind,
		Query:   q,
		Limit:   limit,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if items == nil {
		items = []memory.MemoryItem{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"items": items})
}

func (s *Server) handleCreateMemoryItem(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	var body struct {
		Scope     memory.Scope    `json:"scope"`
		RepoKey   string          `json:"repoKey"`
		ProjectID string          `json:"projectId"`
		Kind      memory.ItemKind `json:"kind"`
		Title     string          `json:"title"`
		Content   string          `json:"content"`
		Pinned    *bool           `json:"pinned"`
		Entities  []string        `json:"entities"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	content := strings.TrimSpace(body.Content)
	title := strings.TrimSpace(body.Title)
	if content == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "content_required"})
		return
	}
	if title == "" {
		runes := []rune(strings.Join(strings.Fields(content), " "))
		if len(runes) > 56 {
			title = strings.TrimSpace(string(runes[:53])) + "..."
		} else {
			title = string(runes)
		}
	}
	if injected, reason := memory.DetectPromptInjection(title, content); injected {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt_injection_rejected", "reason": reason})
		return
	}
	cleanTitle, _ := memory.RedactSecrets(title)
	cleanContent, _ := memory.RedactSecrets(content)
	if memory.IsRedactedCoreValue(cleanTitle, cleanContent) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "secret_value_rejected"})
		return
	}

	repoKey := strings.TrimSpace(body.RepoKey)
	if repoKey == "" && strings.TrimSpace(body.ProjectID) != "" {
		repoKey = s.resolveMemberProjectRepoKey(memberID, body.ProjectID)
	}
	scope := body.Scope
	if scope == "" {
		if repoKey != "" {
			scope = memory.ScopeProject
		} else {
			scope = memory.ScopeGlobal
		}
	}
	if scope == memory.ScopeGlobal {
		repoKey = ""
	}
	pinned := true
	if body.Pinned != nil {
		pinned = *body.Pinned
	}
	kind := body.Kind
	if kind == "" {
		kind = memory.KindFact
	}
	now := time.Now().UTC()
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
		Entities:        body.Entities,
		ObservedDate:    now.Format("2006-01-02"),
		FirstSeenAt:     now,
		LastConfirmedAt: now,
		ConfirmCount:    1,
		UpdatedAt:       now,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	cfg, _ := st.LoadConfig()
	_ = st.RerenderScope(scope, repoKey, cfg, true, now)
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "create", "itemId": saved.ID})
	writeJSON(w, http.StatusCreated, saved)
}

func (s *Server) handlePatchMemoryItem(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	id := r.PathValue("id")
	item, err := st.GetItem(id)
	if errors.Is(err, memory.ErrNotFound) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "memory_item_not_found"})
		return
	}
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	prevScope, prevRepoKey := item.Scope, item.RepoKey

	var body struct {
		Title          *string            `json:"title"`
		Content        *string            `json:"content"`
		Kind           *memory.ItemKind   `json:"kind"`
		Scope          *memory.Scope      `json:"scope"`
		RepoKey        *string            `json:"repoKey"`
		ProjectID      *string            `json:"projectId"`
		Pinned         *bool              `json:"pinned"`
		Status         *memory.ItemStatus `json:"status"`
		SuggestedPrune *string            `json:"suggestedPrune"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if body.Title != nil {
		item.Title = strings.TrimSpace(*body.Title)
	}
	if body.Content != nil {
		item.Content = strings.TrimSpace(*body.Content)
	}
	if injected, reason := memory.DetectPromptInjection(item.Title, item.Content); injected {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt_injection_rejected", "reason": reason})
		return
	}
	cleanTitle, _ := memory.RedactSecrets(item.Title)
	cleanContent, _ := memory.RedactSecrets(item.Content)
	if injected, reason := memory.DetectPromptInjection(cleanTitle, cleanContent); injected {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt_injection_rejected", "reason": reason})
		return
	}
	if memory.IsRedactedCoreValue(cleanTitle, cleanContent) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "secret_rejected"})
		return
	}
	item.Title = cleanTitle
	item.Content = cleanContent
	if body.Kind != nil && *body.Kind != "" {
		item.Kind = *body.Kind
	}
	if body.Scope != nil && *body.Scope != "" {
		item.Scope = *body.Scope
	}
	if body.RepoKey != nil {
		item.RepoKey = strings.TrimSpace(*body.RepoKey)
	} else if body.ProjectID != nil && strings.TrimSpace(*body.ProjectID) != "" {
		item.RepoKey = s.resolveMemberProjectRepoKey(memberID, *body.ProjectID)
	}
	if item.Scope == memory.ScopeGlobal {
		item.RepoKey = ""
	}
	if item.Scope == memory.ScopeProject && strings.TrimSpace(item.RepoKey) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "repo_key_required"})
		return
	}
	if body.Pinned != nil {
		item.Pinned = *body.Pinned
	}
	if body.Status != nil && *body.Status != "" {
		item.Status = *body.Status
	}
	if body.SuggestedPrune != nil {
		cleanPrune, _ := memory.RedactSecrets(strings.TrimSpace(*body.SuggestedPrune))
		item.SuggestedPrune = cleanPrune
	}
	now := time.Now().UTC()
	item.UpdatedAt = now
	saved, err := st.UpsertItem(item)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	cfg, _ := st.LoadConfig()
	_ = st.RerenderScope(saved.Scope, saved.RepoKey, cfg, true, now)
	if prevScope != saved.Scope || prevRepoKey != saved.RepoKey {
		_ = st.RerenderScope(prevScope, prevRepoKey, cfg, true, now)
	}
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "patch", "itemId": saved.ID})
	writeJSON(w, http.StatusOK, saved)
}

func (s *Server) handleDeleteMemoryItem(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	id := r.PathValue("id")
	item, err := st.GetItem(id)
	if errors.Is(err, memory.ErrNotFound) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "memory_item_not_found"})
		return
	}
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	now := time.Now().UTC()
	if err := st.ForgetItem(id, now); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	cfg, _ := st.LoadConfig()
	_ = st.RerenderScope(item.Scope, item.RepoKey, cfg, true, now)
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "forget", "itemId": id})
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "id": id, "status": memory.StatusForgotten})
}

func (s *Server) handleGetMemorySummaries(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	repoKey := s.resolveQueryRepoKey(r, memberID)
	gSum, _ := st.ReadSummary(memory.ScopeGlobal, "")
	gMem, _ := st.ReadHandbook(memory.ScopeGlobal, "")
	resp := memory.SummariesResponse{
		RepoKey:              repoKey,
		GlobalSummary:        gSum,
		GlobalSummaryTokens:  memory.EstimateTokens(gSum),
		GlobalHandbook:       gMem,
		GlobalHandbookTokens: memory.EstimateTokens(gMem),
	}
	if repoKey != "" {
		pSum, _ := st.ReadSummary(memory.ScopeProject, repoKey)
		pMem, _ := st.ReadHandbook(memory.ScopeProject, repoKey)
		resp.ProjectSummary = pSum
		resp.ProjectSummaryTokens = memory.EstimateTokens(pSum)
		resp.ProjectHandbook = pMem
		resp.ProjectHandbookTokens = memory.EstimateTokens(pMem)
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePutMemorySummaries(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	var body struct {
		Scope     memory.Scope `json:"scope"`
		RepoKey   string       `json:"repoKey"`
		ProjectID string       `json:"projectId"`
		Document  string       `json:"document"` // "summary" | "handbook"
		Content   string       `json:"content"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	body.RepoKey = strings.TrimSpace(body.RepoKey)
	if body.RepoKey == "" && strings.TrimSpace(body.ProjectID) != "" {
		body.RepoKey = s.resolveMemberProjectRepoKey(memberID, body.ProjectID)
	}
	if body.Scope == "" {
		body.Scope = memory.ScopeGlobal
	}
	if body.Scope == memory.ScopeGlobal {
		body.RepoKey = ""
	}
	if body.Scope == memory.ScopeProject && body.RepoKey == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "repo_key_required"})
		return
	}
	if injected, reason := memory.DetectPromptInjection(body.Content); injected {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt_injection_rejected", "reason": reason})
		return
	}
	cleanContent, _ := memory.RedactSecrets(strings.TrimSpace(body.Content))
	if injected, reason := memory.DetectPromptInjection(cleanContent); injected {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "prompt_injection_rejected", "reason": reason})
		return
	}
	doc := strings.ToLower(strings.TrimSpace(body.Document))
	if doc == "" {
		doc = "summary"
	}
	cfg, _ := st.LoadConfig()
	var maxTokens int
	if doc == "handbook" {
		if body.Scope == memory.ScopeProject {
			maxTokens = cfg.MaxProjectMemoryTokens
		} else {
			maxTokens = cfg.MaxGlobalMemoryTokens
		}
	} else {
		if body.Scope == memory.ScopeProject {
			maxTokens = cfg.MaxProjectSummaryTokens
		} else {
			maxTokens = cfg.MaxGlobalSummaryTokens
		}
	}
	tokens := memory.EstimateTokens(cleanContent)
	if maxTokens > 0 && tokens > maxTokens {
		writeJSON(w, http.StatusBadRequest, map[string]any{
			"error":     "summary_budget_exceeded",
			"tokens":    tokens,
			"maxTokens": maxTokens,
		})
		return
	}
	if doc == "handbook" {
		if err := st.WriteHandbook(body.Scope, body.RepoKey, cleanContent); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	} else {
		if err := st.WriteSummary(body.Scope, body.RepoKey, cleanContent); err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "summary_edit", "scope": body.Scope, "repoKey": body.RepoKey})
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":     true,
		"tokens": tokens,
	})
}

func (s *Server) handleListMemoryRollouts(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	repoKey := s.resolveQueryRepoKey(r, memberID)
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	list, err := st.ListRollouts(repoKey, limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if list == nil {
		list = []memory.RolloutSummary{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"rollouts": list})
}

func (s *Server) handleGetMemoryRollout(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	st, err := s.memoryMgr.StoreFor(s.memoryMemberFromReq(r))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	rollout, err := st.ReadRollout(r.PathValue("slug"))
	if errors.Is(err, memory.ErrNotFound) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "rollout_not_found"})
		return
	}
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, rollout)
}

func (s *Server) handleListMemoryRuns(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	st, err := s.memoryMgr.StoreFor(s.memoryMemberFromReq(r))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	limit, _ := strconv.Atoi(r.URL.Query().Get("limit"))
	runs, err := st.ListRuns(limit)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if runs == nil {
		runs = []memory.MemoryRun{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"runs": runs})
}

func (s *Server) handleListMemorySnapshots(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	st, err := s.memoryMgr.StoreFor(s.memoryMemberFromReq(r))
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	snaps, err := memory.ListSnapshots(st)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if snaps == nil {
		snaps = []memory.SnapshotInfo{}
	}
	writeJSON(w, http.StatusOK, map[string]any{"snapshots": snaps})
}

func (s *Server) handleTriggerMemoryExtract(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	var body struct {
		ThreadID string `json:"threadId"`
		Force    bool   `json:"force"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&body)

	if tid := strings.TrimSpace(body.ThreadID); tid != "" {
		th, err := s.store.GetThread(tid)
		if err != nil || !s.recordOwnedBy(th.MemberID, memberID) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
			return
		}
		ws := strings.TrimSpace(th.WorktreePath)
		if ws == "" {
			for _, pr := range s.listMemberProjects(memberID) {
				if pr.ID == th.ProjectID {
					ws = pr.WorkspacePath
					break
				}
			}
		}
		res, err := s.memoryMgr.ExtractThread(r.Context(), memberID, memory.ThreadRecord{
			Thread:        th,
			WorkspacePath: ws,
		}, body.Force)
		if err != nil {
			writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
			return
		}
		writeJSON(w, http.StatusOK, map[string]any{
			"ok":            true,
			"skipped":       res.Skipped,
			"skippedReason": res.SkippedReason,
			"keptItems":     res.KeptItems,
			"droppedItems":  res.DroppedItems,
		})
		return
	}

	extracted, err := s.memoryMgr.ExtractAllIdle(r.Context(), memberID, body.Force)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "extracted": extracted})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "extracted": extracted})
}

func (s *Server) handleTriggerMemoryConsolidate(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	var body struct {
		Force bool `json:"force"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 1<<20)).Decode(&body)

	res, err := s.memoryMgr.Consolidate(r.Context(), memberID, body.Force)
	if err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":               true,
		"skipped":          res.Skipped,
		"skippedReason":    res.SkippedReason,
		"deferred":         res.Deferred,
		"deferReason":      res.DeferReason,
		"runId":            res.RunID,
		"snapshotId":       res.SnapshotID,
		"stage1Processed":  res.Stage1Processed,
		"actionsApplied":   res.ActionsApplied,
		"pinnedProtected":  res.PinnedProtected,
		"budgetRetried":    res.BudgetRetried,
		"budgetFallback":   res.BudgetFallback,
		"affectedRepoKeys": res.AffectedRepoKeys,
	})
}

func (s *Server) handleRollbackMemorySnapshot(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	snapID := r.PathValue("snapshotId")
	if err := memory.RollbackSnapshot(st, snapID, time.Now().UTC()); err != nil {
		if errors.Is(err, memory.ErrNotFound) {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "snapshot_not_found"})
			return
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "rollback", "snapshotId": snapID})
	s.memoryMgr.Emit(memberID, "memory_status", s.memoryMgr.Status(memberID))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "snapshotId": snapID})
}

func (s *Server) handleResetMemory(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if err := st.ResetAll(); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{"action": "reset"})
	s.memoryMgr.Emit(memberID, "memory_status", s.memoryMgr.Status(memberID))
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

type personalSyncState struct {
	LastSyncAt        *time.Time `json:"lastSyncAt,omitempty"`
	LastLocalUploadAt *time.Time `json:"lastLocalUploadAt,omitempty"`
}

func personalSyncStatePath(memRoot string) string {
	return filepath.Join(memRoot, "personal-sync-state.json")
}

func loadPersonalSyncState(memRoot string) personalSyncState {
	raw, err := os.ReadFile(personalSyncStatePath(memRoot))
	if err != nil {
		return personalSyncState{}
	}
	var st personalSyncState
	if json.Unmarshal(raw, &st) != nil {
		return personalSyncState{}
	}
	return st
}

func savePersonalSyncState(memRoot string, st personalSyncState) error {
	raw, err := json.MarshalIndent(st, "", "  ")
	if err != nil {
		return err
	}
	raw = append(raw, '\n')
	return writeFileAtomic0600(personalSyncStatePath(memRoot), raw)
}

func parseFlexibleRFC3339(raw string) (*time.Time, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return nil, nil
	}
	if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
		u := t.UTC()
		return &u, nil
	}
	t, err := time.Parse(time.RFC3339, s)
	if err != nil {
		return nil, err
	}
	u := t.UTC()
	return &u, nil
}

func collectPersonalSyncScopes(st *memory.Store, items []memory.MemoryItem) map[struct {
	scope   memory.Scope
	repoKey string
}]bool {
	type sk = struct {
		scope   memory.Scope
		repoKey string
	}
	out := make(map[sk]bool)
	for _, it := range items {
		sc := it.Scope
		rk := strings.TrimSpace(it.RepoKey)
		if sc == "" {
			if rk != "" {
				sc = memory.ScopeProject
			} else {
				sc = memory.ScopeGlobal
			}
		}
		if sc == memory.ScopeGlobal {
			rk = ""
		}
		out[sk{scope: sc, repoKey: rk}] = true
		if id := strings.TrimSpace(it.ID); id != "" {
			if prev, err := st.GetItem(id); err == nil {
				out[sk{scope: prev.Scope, repoKey: prev.RepoKey}] = true
			}
		}
	}
	return out
}

func (s *Server) handleSyncPersonalMemory(w http.ResponseWriter, r *http.Request) {
	if s.memoryMgr == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "memory_unavailable"})
		return
	}
	memberID := s.memoryMemberFromReq(r)
	st, err := s.memoryMgr.StoreFor(memberID)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	var body struct {
		Items          []memory.MemoryItem `json:"items"`
		SinceUpdatedAt string              `json:"sinceUpdatedAt"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 8<<20)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	sincePtr, err := parseFlexibleRFC3339(body.SinceUpdatedAt)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_since_updated_at"})
		return
	}
	affected := collectPersonalSyncScopes(st, body.Items)
	res, err := st.SyncPersonalItems(body.Items, sincePtr)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	if res.Applied > 0 {
		cfg, _ := st.LoadConfig()
		now := time.Now().UTC()
		for sk := range affected {
			_ = st.RerenderScope(sk.scope, sk.repoKey, cfg, true, now)
		}
		s.memoryMgr.Emit(memberID, "memory_updated", map[string]any{
			"action":  "sync",
			"applied": res.Applied,
			"skipped": res.Skipped,
		})
	}
	writeJSON(w, http.StatusOK, res)
}

func (s *Server) handleMemoryEventsSSE(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	memberKey := memory.CanonicalKey(s.memoryMemberFromReq(r))
	ch := s.subscribeMemoryEvents()
	defer s.unsubscribeMemoryEvents(ch)

	if s.memoryMgr != nil {
		if raw, err := json.Marshal(s.memoryMgr.Status(memberKey)); err == nil {
			_, _ = fmt.Fprintf(w, "event: memory_status\ndata: %s\n\n", raw)
			flusher.Flush()
		}
	}
	ticker := time.NewTicker(25 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
			_, _ = fmt.Fprintf(w, "event: ping\ndata: {\"type\":\"ping\"}\n\n")
			flusher.Flush()
		case ev, open := <-ch:
			if !open {
				_, _ = fmt.Fprint(w, "event: resync\ndata: {\"reason\":\"lagged\"}\n\n")
				flusher.Flush()
				return
			}
			if ev.MemberID != "" && ev.MemberID != memberKey {
				continue
			}
			if raw, err := json.Marshal(ev.Payload); err == nil {
				_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", ev.Type, raw)
				flusher.Flush()
			}
		}
	}
}
