package harness

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

const maxCachedNativeSessions = 24

type cachedNativeSession struct {
	sess     *agent.Session
	lastUsed time.Time
}

// NativeAdapter is Morph Code's built-in pure-Go coding-agent harness (Morph Harness / morphcode)
// that drives Claude, OpenAI/Codex, DeepSeek, and custom providers directly over HTTP/SSE using
// the user's own API keys — zero external CLI binaries or Node.js required.
//
// It implements Adapter, Steerer, SessionResetter, Forker, Compactor, and IdleEvictor uniformly.
type NativeAdapter struct {
	Client *agent.ProviderClient
	// StreamOverride allows unit tests to inject a deterministic LLM stream without HTTP.
	StreamOverride agent.StreamFunc

	mu       sync.Mutex
	sessions map[string]*cachedNativeSession // threadID -> LRU-bounded in-memory session
	steers   map[string]*agent.SteerQueue    // threadID -> live mid-turn steer queue
	stores   map[string]*agent.SessionStore
}

// NewNativeAdapter constructs the unified Go built-in morphcode harness adapter.
func NewNativeAdapter() *NativeAdapter {
	return &NativeAdapter{
		Client:   agent.NewProviderClient(),
		sessions: make(map[string]*cachedNativeSession),
		steers:   make(map[string]*agent.SteerQueue),
		stores:   make(map[string]*agent.SessionStore),
	}
}

func (a *NativeAdapter) putSessionLocked(threadID string, sess *agent.Session) {
	a.sessions[threadID] = &cachedNativeSession{
		sess:     sess,
		lastUsed: time.Now(),
	}
	for len(a.sessions) > maxCachedNativeSessions {
		var oldestKey string
		var oldestTime time.Time
		for k, v := range a.sessions {
			if k == threadID {
				continue
			}
			// Never evict a thread that currently has a running turn.
			if _, running := a.steers[k]; running {
				continue
			}
			if oldestKey == "" || v.lastUsed.Before(oldestTime) {
				oldestKey = k
				oldestTime = v.lastUsed
			}
		}
		if oldestKey == "" {
			break
		}
		delete(a.sessions, oldestKey)
	}
}

// EvictIdle drops in-memory sessions that have been idle longer than maxIdle.
// Their persisted state stays on disk in SessionStore and reloads transparently on the next turn.
func (a *NativeAdapter) EvictIdle(maxIdle time.Duration) int {
	if maxIdle <= 0 {
		return 0
	}
	cutoff := time.Now().Add(-maxIdle)
	evicted := 0
	a.mu.Lock()
	for k, v := range a.sessions {
		if _, running := a.steers[k]; running {
			continue
		}
		if v == nil || v.lastUsed.Before(cutoff) {
			delete(a.sessions, k)
			evicted++
		}
	}
	a.mu.Unlock()
	return evicted
}

func (a *NativeAdapter) streamFn() agent.StreamFunc {
	if a.StreamOverride != nil {
		return a.StreamOverride
	}
	if a.Client == nil {
		a.Client = agent.NewProviderClient()
	}
	return a.Client.StreamCompletion
}

func (a *NativeAdapter) sessionStore(dataRoot string) *agent.SessionStore {
	if strings.TrimSpace(dataRoot) == "" {
		return nil
	}
	dir := filepath.Join(dataRoot, "agent-sessions")
	a.mu.Lock()
	defer a.mu.Unlock()
	if st, ok := a.stores[dir]; ok {
		return st
	}
	st := agent.NewSessionStore(dir)
	a.stores[dir] = st
	return st
}

func newNativeSessionID(threadID string) string {
	var b [6]byte
	_, _ = rand.Read(b[:])
	base := sanitizeIdentifier(threadID)
	if base == "" {
		base = "session"
	}
	return fmt.Sprintf("ns-%s-%s", base, hex.EncodeToString(b[:]))
}

func (a *NativeAdapter) loadOrCreateSession(req TurnRequest, store *agent.SessionStore) (*agent.Session, bool) {
	a.mu.Lock()
	if existing, ok := a.sessions[req.ThreadID]; ok && existing != nil && existing.sess != nil {
		existing.lastUsed = time.Now()
		a.mu.Unlock()
		return existing.sess, false
	}
	a.mu.Unlock()

	resumeID := strings.TrimSpace(req.ResumeSessionID)
	if strings.HasPrefix(resumeID, ForkSessionPrefix) {
		srcID := strings.TrimPrefix(resumeID, ForkSessionPrefix)
		newID := newNativeSessionID(req.ThreadID)
		if store != nil && strings.HasPrefix(srcID, "ns-") {
			if forked, err := store.Fork(srcID, newID, req.ThreadID); err == nil && forked != nil {
				a.mu.Lock()
				a.putSessionLocked(req.ThreadID, forked)
				a.mu.Unlock()
				return forked, false
			}
		}
		resumeID = newID
	}

	// Ignore session IDs created by external native CLIs (e.g. claude/codex UUIDs) when switching back to morphcode.
	if resumeID != "" && !strings.HasPrefix(resumeID, "ns-") {
		resumeID = ""
	}

	if resumeID != "" && store != nil {
		if loaded, err := store.Load(resumeID); err == nil && loaded != nil {
			loaded.ThreadID = req.ThreadID
			a.mu.Lock()
			a.putSessionLocked(req.ThreadID, loaded)
			a.mu.Unlock()
			return loaded, false
		}
	}

	sessID := resumeID
	if sessID == "" {
		sessID = newNativeSessionID(req.ThreadID)
	}
	sess := &agent.Session{
		ID:       sessID,
		ThreadID: req.ThreadID,
	}
	a.mu.Lock()
	a.putSessionLocked(req.ThreadID, sess)
	a.mu.Unlock()
	return sess, true
}

func (a *NativeAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	store := a.sessionStore(req.DataRoot)
	sess, isFresh := a.loadOrCreateSession(req, store)
	sessionProvider := req.Provider
	if req.IsOrchestrator {
		sessionProvider = model.ProviderOrchestrator
	}
	req.reportSession(sessionProvider, sess.ID, "")

	steer := &agent.SteerQueue{}
	a.mu.Lock()
	a.steers[req.ThreadID] = steer
	a.mu.Unlock()
	defer func() {
		a.mu.Lock()
		if a.steers[req.ThreadID] == steer {
			delete(a.steers, req.ThreadID)
		}
		a.mu.Unlock()
	}()

	reg := agent.NewDefaultRegistry(true)
	closeMCP := a.registerTurnMCPTools(ctx, reg, req)
	defer closeMCP()

	bgJobs := agent.NewBackgroundProcessManager()
	defer bgJobs.Close()

	toolEnv := agent.ToolEnv{
		WorkspacePath:     req.WorkspacePath,
		DataRoot:          req.DataRoot,
		MemberID:          req.MemberID,
		ProjectID:         req.ProjectID,
		ThreadID:          req.ThreadID,
		AccessMode:        req.AccessMode,
		RestrictedNetwork: req.NetworkSandbox == NetworkSandboxRestricted,
		BgJobs:            bgJobs,
		FileTracker:       sess.EnsureFileTracker(),
		ScheduleOps:       req.ScheduleOps,
		BuildCommandEnv: func(base []string) []string {
			env := ApplyNetworkSandbox(SanitizeChildEnv(base), req.NetworkSandbox)
			env = MergeProjectEnv(env, req.currentProjectEnv())
			return AugmentMemberToolchainEnv(env, "")
		},
		SaveProjectEnv: req.SaveProjectEnv,
		SetTodos: func(todos []agent.TodoItem) {
			sess.Todos = todos
		},
		GetTodos: func() []agent.TodoItem {
			return append([]agent.TodoItem(nil), sess.Todos...)
		},
		AskUser: func(qCtx context.Context, title, message string, questions []model.QuestionItem) (model.QuestionResponse, error) {
			if req.QuestionHandler == nil {
				return model.QuestionResponse{Action: "decline"}, nil
			}
			return req.QuestionHandler(qCtx, UserQuestionRequest{
				ThreadID:  req.ThreadID,
				ProjectID: req.ProjectID,
				MemberID:  req.MemberID,
				Title:     title,
				Message:   message,
				Questions: questions,
			})
		},
		SubmitPlan: func(pCtx context.Context, title, plan string) (bool, model.AccessMode, bool, string, error) {
			if !req.hasApprovalHandler() {
				return true, model.AccessDefaultPermissions, false, "", nil
			}
			if strings.TrimSpace(title) == "" {
				title = i18n.T(pCtx, "구현 계획 승인", "Approve Implementation Plan")
			}
			outcome, err := req.requestApproval(pCtx, ToolApprovalRequest{
				ThreadID:    req.ThreadID,
				ProjectID:   req.ProjectID,
				MemberID:    req.MemberID,
				Target:      req.ExecutionTarget,
				ActionKind:  "plan_approval",
				ToolName:    "submit_plan",
				Title:       title,
				Summary:     truncateStr(plan, 240),
				PlanContent: plan,
			})
			if err != nil {
				return false, "", false, "", err
			}
			target := outcome.TargetAccessMode
			if target == "" {
				target = model.AccessDefaultPermissions
			}
			return outcome.Allowed(), target, outcome.ClearContext, outcome.Reason, nil
		},
		RunSubagent: func(subCtx context.Context, subReq agent.SubagentRequest) (string, error) {
			return a.runSubagentTurn(subCtx, req, subReq)
		},
	}

	promptText := strings.TrimSpace(req.Prompt)
	if isFresh && len(sess.Messages) == 0 && strings.TrimSpace(req.HistorySummary) != "" {
		promptText = PromptWithHistoryCtx(ctx, req.HistorySummary, promptText)
	}
	userBlocks := make([]agent.ContentBlock, 0, 1+len(req.Images))
	if promptText != "" {
		userBlocks = append(userBlocks, agent.ContentBlock{Type: agent.BlockText, Text: promptText})
	}
	for _, img := range req.Images {
		if img.DataBase64 != "" {
			mt := img.MimeType
			if mt == "" {
				mt = "image/png"
			}
			userBlocks = append(userBlocks, agent.ContentBlock{
				Type:     agent.BlockImage,
				MimeType: mt,
				Data:     img.DataBase64,
			})
		}
	}
	if len(userBlocks) == 0 {
		userBlocks = append(userBlocks, agent.ContentBlock{Type: agent.BlockText, Text: "Continue."})
	}

	promptOpts := agent.SystemPromptOptions{
		WorkspacePath:      req.WorkspacePath,
		DataRoot:           req.DataRoot,
		MemberID:           req.MemberID,
		ProjectID:          req.ProjectID,
		AccessMode:         req.AccessMode,
		Todos:              sess.Todos,
		IsOrchestrator:     req.IsOrchestrator,
		WorkerDefaultModel: req.WorkerDefaultModel,
		WorkerEffort:       string(req.WorkerEffort),
		WorkerHarnesses:    req.WorkerHarnesses,
	}
	staticPrompt, dynamicCtx := agent.BuildSystemPromptParts(promptOpts)

	window := req.CustomContextWindow
	if window <= 0 {
		window = ContextWindowForModel(turnModelID(req))
	}
	autoCompact := req.AutoCompactEnabled == nil || *req.AutoCompactEnabled
	compactPct := 80
	if req.AutoCompactTokens > 0 && window > 0 {
		if pct := int((req.AutoCompactTokens * 100) / window); pct >= 50 && pct <= 95 {
			compactPct = pct
		}
	}

	var latestUsage *model.TokenUsage
	blockSeq := 0
	var blockMu sync.Mutex
	blockIDs := make(map[string]string)

	getBlockID := func(callID string) string {
		blockMu.Lock()
		defer blockMu.Unlock()
		if id, ok := blockIDs[callID]; ok {
			return id
		}
		blockSeq++
		id := fmt.Sprintf("native-tool-%d-%s", blockSeq, callID)
		blockIDs[callID] = id
		return id
	}

	loopCfg := agent.LoopConfig{
		Stream: a.streamFn(),
		BaseRequest: agent.LLMRequest{
			Provider:         req.Provider,
			WireModel:        req.WireModel,
			CustomProviderID: req.CustomProviderID,
			CustomProtocol:   req.CustomProtocol,
			BaseURL:          req.BaseURL,
			APIKey:           req.APIKey,
			Headers:          req.Headers,
			MemberID:         req.MemberID,
			ThreadID:         req.ThreadID,
			SessionID:        sess.ID,
			SystemPrompt:     staticPrompt,
			DynamicContext:   dynamicCtx,
			ReasoningEffort:  req.ReasoningEffort,
			ServiceTier:      req.ServiceTier,
		},
		Registry:                reg,
		ToolEnv:                 toolEnv,
		AccessMode:              req.AccessMode,
		ContextWindow:           window,
		AutoCompactEnabled:      autoCompact,
		AutoCompactThresholdPct: compactPct,
		SessionStore:            store,
		DynamicContextFunc: func(mode model.AccessMode) string {
			stepOpts := promptOpts
			stepOpts.AccessMode = mode
			stepOpts.Todos = sess.Todos
			return agent.BuildDynamicContext(stepOpts)
		},
	}

	loopRes, err := agent.RunLoop(ctx, loopCfg, sess, agent.Message{Role: agent.RoleUser, Content: userBlocks}, steer, agent.LoopCallbacks{
		OnTextDelta: func(delta string) {
			if emit != nil && delta != "" {
				emit(model.StreamEvent{
					Type:      "delta",
					ThreadID:  req.ThreadID,
					Delta:     delta,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}
		},
		OnTextEnd: func() {
			if emit != nil {
				emit(model.StreamEvent{
					Type:      "text_end",
					ThreadID:  req.ThreadID,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}
		},
		OnThinkingDelta: func(delta string) {
			if emit != nil && delta != "" {
				emit(model.StreamEvent{
					Type:      "thinking",
					ThreadID:  req.ThreadID,
					Delta:     delta,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}
		},
		OnBeforeTool: nativeBeforeTool(req, ""),
		OnToolStart: func(tc agent.ContentBlock, def agent.ToolDef) {
			if emit == nil {
				return
			}
			evType := "tool_call"
			blkKind := model.BlockToolCall
			var cmdPreview string
			if tc.Name == "bash" {
				evType = "terminal"
				blkKind = model.BlockTerminal
				var m map[string]any
				if json.Unmarshal(tc.Arguments, &m) == nil {
					cmdPreview, _ = m["command"].(string)
				}
			}
			blk := &model.TurnBlock{
				ID:           getBlockID(tc.ID),
				Kind:         blkKind,
				Title:        agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
				Status:       "running",
				Command:      cmdPreview,
				ToolKind:     def.Kind,
				ToolProvider: webToolProvider(tc.Name),
			}
			emit(model.StreamEvent{
				Type:      evType,
				ThreadID:  req.ThreadID,
				Block:     blk,
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		},
		OnToolProgress: func(tc agent.ContentBlock, stdout, stderr string) {
			if emit == nil || tc.Name != "bash" {
				return
			}
			var m map[string]any
			_ = json.Unmarshal(tc.Arguments, &m)
			cmdPreview, _ := m["command"].(string)
			emit(model.StreamEvent{
				Type:     "terminal",
				ThreadID: req.ThreadID,
				Block: &model.TurnBlock{
					ID:       getBlockID(tc.ID),
					Kind:     model.BlockTerminal,
					Title:    agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
					Status:   "running",
					Command:  cmdPreview,
					Stdout:   stdout,
					Stderr:   stderr,
					ToolKind: model.ToolKindExecute,
				},
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		},
		OnToolEnd: func(tc agent.ContentBlock, def agent.ToolDef, out agent.ToolOutput) {
			if emit == nil {
				return
			}
			status := "ok"
			if out.IsError {
				status = "error"
			}
			evType := "tool_call"
			blkKind := model.BlockToolCall
			var cmdPreview string
			if tc.Name == "bash" {
				evType = "terminal"
				blkKind = model.BlockTerminal
				var m map[string]any
				if json.Unmarshal(tc.Arguments, &m) == nil {
					cmdPreview, _ = m["command"].(string)
				}
			}
			content := out.Text()
			if out.DiffPreview != "" {
				content = out.DiffPreview
			}
			emit(model.StreamEvent{
				Type:     evType,
				ThreadID: req.ThreadID,
				Block: &model.TurnBlock{
					ID:           getBlockID(tc.ID),
					Kind:         blkKind,
					Title:        agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
					Status:       status,
					Content:      truncateStr(content, 4000),
					Command:      cmdPreview,
					Stdout:       out.Stdout,
					Stderr:       out.Stderr,
					ExitCode:     out.ExitCode,
					ToolKind:     def.Kind,
					ToolProvider: webToolProvider(tc.Name),
				},
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		},
		OnAfterTool: nativeAfterTool(req),
		OnUsage: func(stepUsage agent.Usage, contextTokens int64, totalSteps int) {
			u := &model.TokenUsage{
				InputTokens:      stepUsage.InputTokens,
				OutputTokens:     stepUsage.OutputTokens,
				CacheReadTokens:  stepUsage.CacheReadTokens,
				CacheWriteTokens: stepUsage.CacheWriteTokens,
				ContextTokens:    contextTokens,
				ContextWindow:    window,
			}
			if req.Provider == model.ProviderClaude || req.CustomProtocol == model.ProtocolAnthropic {
				// Anthropic's InputTokens is already uncached; pre-compute exact cost so fillUsageEstimates
				// doesn't subtract CacheReadTokens a second time.
				u.TotalCostUSD = EstimateTurnCostUSD(turnModelID(req), stepUsage.InputTokens, stepUsage.OutputTokens, stepUsage.CacheReadTokens, stepUsage.CacheWriteTokens)
			}
			fillUsageEstimates(u, turnModelID(req), stepUsage.CacheReadTokens+stepUsage.CacheWriteTokens, totalSteps)
			latestUsage = u
			if emit != nil {
				emit(tokenUsageEvent(req.ThreadID, u, time.Now().UTC().Format(time.RFC3339)))
			}
		},
	})

	req.runHook(ctx, HookInvocation{
		Event:   "Stop",
		IsError: err != nil,
		Message: func() string {
			if loopRes != nil {
				return loopRes.ResponseText
			}
			return ""
		}(),
	})

	if loopRes == nil {
		return nil, err
	}

	totalUsage := &model.TokenUsage{
		InputTokens:      loopRes.TotalUsage.InputTokens,
		OutputTokens:     loopRes.TotalUsage.OutputTokens,
		CacheReadTokens:  loopRes.TotalUsage.CacheReadTokens,
		CacheWriteTokens: loopRes.TotalUsage.CacheWriteTokens,
		ContextTokens:    loopRes.LastContextTokens,
		ContextWindow:    window,
	}
	if latestUsage != nil && totalUsage.ContextTokens == 0 {
		totalUsage.ContextTokens = latestUsage.ContextTokens
	}
	if req.Provider == model.ProviderClaude || req.CustomProtocol == model.ProtocolAnthropic {
		totalUsage.TotalCostUSD = EstimateTurnCostUSD(turnModelID(req), loopRes.TotalUsage.InputTokens, loopRes.TotalUsage.OutputTokens, loopRes.TotalUsage.CacheReadTokens, loopRes.TotalUsage.CacheWriteTokens)
	}
	fillUsageEstimates(totalUsage, turnModelID(req), totalUsage.CacheReadTokens+totalUsage.CacheWriteTokens, loopRes.ToolSteps)

	estTokens := loopRes.TotalUsage.TotalTokens
	if estTokens == 0 {
		estTokens = EstimateTokens(req.Prompt) + EstimateTokens(loopRes.ResponseText)
	}

	return &TurnResult{
		ResponseText:             loopRes.ResponseText,
		EstimatedTokens:          estTokens,
		ActualModelID:            loopRes.ActualModel,
		RateLimited:              loopRes.RateLimited,
		SessionID:                sess.ID,
		Usage:                    totalUsage,
		PlanApprovedClearContext: loopRes.PlanApprovedClearContext,
		ApprovedPlan:             loopRes.ApprovedPlan,
		TargetAccessMode:         loopRes.TargetAccessMode,
	}, err
}

func (a *NativeAdapter) registerTurnMCPTools(ctx context.Context, reg *agent.ToolRegistry, req TurnRequest) func() {
	cfg, err := turnMCPConfig(req)
	if err != nil || len(cfg.MCPServers) == 0 {
		return func() {}
	}
	httpServers := make(map[string]agent.MCPServerConfig)
	stdioServers := make(map[string]agent.StdioMCPConfig)
	for name, srv := range cfg.MCPServers {
		if strings.TrimSpace(srv.URL) != "" {
			httpServers[name] = agent.MCPServerConfig{
				URL:     srv.URL,
				Headers: srv.Headers,
			}
		} else if strings.TrimSpace(srv.Command) != "" {
			stdioServers[name] = agent.StdioMCPConfig{
				Command: srv.Command,
				Args:    srv.Args,
				Env:     srv.Env,
			}
		}
	}
	restricted := req.NetworkSandbox == NetworkSandboxRestricted
	agent.DiscoverAndRegisterMCPServers(ctx, reg, httpServers, restricted)
	return agent.DiscoverAndRegisterStdioMCP(ctx, reg, stdioServers, func(base []string) []string {
		env := ApplyNetworkSandbox(SanitizeChildEnv(base), req.NetworkSandbox)
		return AugmentMemberToolchainEnv(MergeProjectEnv(env, req.currentProjectEnv()), "")
	})
}

// RunWorker executes one worker subtask on behalf of an Orchestrator turn.
func (o *Orchestrator) RunWorker(ctx context.Context, parentReq TurnRequest, subReq agent.SubagentRequest) (string, error) {
	parentReq = o.resolveOrchestratorRequest(parentReq)
	if parentReq.Provider == "" || parentReq.WireModel == "" {
		p, w := router.ResolveModelProvider(parentReq.ModelID, "")
		parentReq.Provider = p
		parentReq.WireModel = w
	}
	parentReq.DispatchWorker = func(subCtx context.Context, workerReq TurnRequest) (*TurnResult, error) {
		workerReq.IsOrchestrator = false
		workerReq.OrchestratorModel = ""
		workerReq.WorkerDefaultModel = ""
		workerReq.WorkerEffort = ""
		workerReq.DispatchWorker = nil
		return o.Dispatch(subCtx, workerReq, nil)
	}
	na := o.findNativeAdapter()
	if na == nil {
		// Fall back to direct worker dispatch when Orchestrator has no NativeAdapter (e.g. stub-only tests).
		targetModel := strings.TrimSpace(subReq.ModelOverride)
		if targetModel == "" {
			targetModel = strings.TrimSpace(parentReq.WorkerDefaultModel)
		}
		if targetModel == "" {
			targetModel = parentReq.ModelID
		}
		workerReq := parentReq
		workerReq.ModelID = targetModel
		workerReq.Provider = ""
		workerReq.WireModel = ""
		workerReq.Prompt = fmt.Sprintf("[Worker Role: %s]\n%s", subReq.Role, subReq.Task)
		if subReq.AccessMode != "" {
			workerReq.AccessMode = subReq.AccessMode
		}
		if subReq.ReadOnly {
			workerReq.AccessMode = model.AccessPlan
		}
		if parentReq.WorkerEffort != "" {
			workerReq.ReasoningEffort = parentReq.WorkerEffort
		}
		workerReq.ProviderSessions = nil
		workerReq.ResumeSessionID = ""
		workerReq.OnSessionID = nil
		res, err := parentReq.DispatchWorker(ctx, workerReq)
		if err != nil {
			return "", err
		}
		if res == nil || strings.TrimSpace(res.ResponseText) == "" {
			return "(worker completed without text output)", nil
		}
		return res.ResponseText, nil
	}
	return na.runSubagentTurn(ctx, parentReq, subReq)
}

func (a *NativeAdapter) runSubagentTurn(ctx context.Context, parentReq TurnRequest, subReq agent.SubagentRequest) (string, error) {
	role := subReq.Role
	task := subReq.Task
	readOnly := subReq.ReadOnly
	modelOverride := strings.TrimSpace(subReq.ModelOverride)
	if modelOverride == "" {
		modelOverride = strings.TrimSpace(parentReq.WorkerDefaultModel)
	}

	// A subagent starts from the mode its parent was in when it delegated, which an approved plan may have changed
	// since the turn began, and a read-only one never leaves Plan mode.
	subAccess := subReq.AccessMode
	if subAccess == "" {
		subAccess = parentReq.AccessMode
	}
	if readOnly {
		subAccess = model.AccessPlan
	}
	subEffort := parentReq.ReasoningEffort
	if parentReq.WorkerEffort != "" {
		subEffort = parentReq.WorkerEffort
	}
	subProvider := parentReq.Provider
	subWire := parentReq.WireModel
	subCustomID := parentReq.CustomProviderID
	subCustomProto := parentReq.CustomProtocol
	targetModelID := turnModelID(parentReq)
	useDispatch := false
	if modelOverride != "" {
		targetModelID = modelOverride
		p, w := parseSubagentModelOverride(modelOverride)
		if p != "" && w != "" {
			if p != parentReq.Provider {
				useDispatch = true
			}
			subProvider = p
			subWire = w
			subCustomID = ""
			subCustomProto = ""
		} else if strings.Contains(modelOverride, "/") {
			useDispatch = true
		}
	}

	workerHarness := strings.ToLower(strings.TrimSpace(subReq.HarnessOverride))
	if workerHarness == "" && parentReq.WorkerHarnesses != nil {
		workerHarness = strings.ToLower(strings.TrimSpace(parentReq.WorkerHarnesses[string(subProvider)]))
	}
	hasNativeCLI := subProvider == model.ProviderClaude || subProvider == model.ProviderCodex
	if (useDispatch || (workerHarness == model.HarnessEngineNative && hasNativeCLI)) && parentReq.DispatchWorker != nil {
		workerPrompt := fmt.Sprintf("[Worker Role: %s]\n%s", role, task)
		if readOnly {
			workerPrompt = "[Read-only research worker: inspect files/tests only; do not edit files or run mutating commands.]\n" + workerPrompt
		}
		var randBytes [4]byte
		_, _ = rand.Read(randBytes[:])
		workerReq := parentReq
		workerReq.ThreadID = fmt.Sprintf("%s-w-%s", parentReq.ThreadID, hex.EncodeToString(randBytes[:]))
		workerReq.Prompt = workerPrompt
		workerReq.Images = nil
		workerReq.ModelID = targetModelID
		workerReq.BaseURL = ""
		workerReq.APIKey = ""
		workerReq.Headers = nil
		workerReq.CustomProviderID = ""
		workerReq.CustomProtocol = ""
		if workerHarness == model.HarnessEngineNative && hasNativeCLI {
			workerReq.Provider = subProvider
			workerReq.WireModel = subWire
			workerReq.ProviderHarnesses = map[string]string{string(subProvider): model.HarnessEngineNative}
		} else {
			workerReq.Provider = ""
			workerReq.WireModel = ""
			workerReq.ProviderHarnesses = nil
		}
		workerReq.AccessMode = subAccess
		workerReq.ReasoningEffort = subEffort
		workerReq.HistorySummary = ""
		workerReq.ProviderSessions = nil
		workerReq.ResumeSessionID = ""
		workerReq.OnSessionID = nil
		workerReq.IsOrchestrator = false
		workerReq.OrchestratorModel = ""
		workerReq.WorkerDefaultModel = ""
		workerReq.WorkerEffort = ""
		res, err := parentReq.DispatchWorker(ctx, workerReq)
		if err != nil {
			return "", err
		}
		if res == nil || strings.TrimSpace(res.ResponseText) == "" {
			return "(worker completed without text output)", nil
		}
		return res.ResponseText, nil
	}

	subReg := agent.NewDefaultRegistry(false) // prevent recursive worker spawning
	if readOnly {
		subReg.RemoveMutating()
	}
	subSess := &agent.Session{
		ID:       newNativeSessionID(parentReq.ThreadID + "-sub"),
		ThreadID: parentReq.ThreadID,
	}
	subSys := agent.BuildSystemPrompt(agent.SystemPromptOptions{
		WorkspacePath: parentReq.WorkspacePath,
		DataRoot:      parentReq.DataRoot,
		MemberID:      parentReq.MemberID,
		ProjectID:     parentReq.ProjectID,
		AccessMode:    subAccess,
		ReadOnlyOnly:  readOnly,
		RoleOverride:  role,
	})
	subEnv := agent.ToolEnv{
		WorkspacePath:     parentReq.WorkspacePath,
		DataRoot:          parentReq.DataRoot,
		MemberID:          parentReq.MemberID,
		ProjectID:         parentReq.ProjectID,
		ThreadID:          parentReq.ThreadID,
		AccessMode:        subAccess,
		RestrictedNetwork: parentReq.NetworkSandbox == NetworkSandboxRestricted,
		BuildCommandEnv: func(base []string) []string {
			env := ApplyNetworkSandbox(SanitizeChildEnv(base), parentReq.NetworkSandbox)
			env = MergeProjectEnv(env, parentReq.currentProjectEnv())
			return AugmentMemberToolchainEnv(env, "")
		},
	}
	res, err := agent.RunLoop(ctx, agent.LoopConfig{
		Stream: a.streamFn(),
		BaseRequest: agent.LLMRequest{
			Provider:         subProvider,
			WireModel:        subWire,
			CustomProviderID: subCustomID,
			CustomProtocol:   subCustomProto,
			BaseURL:          parentReq.BaseURL,
			APIKey:           parentReq.APIKey,
			Headers:          parentReq.Headers,
			MemberID:         parentReq.MemberID,
			ThreadID:         parentReq.ThreadID,
			SessionID:        subSess.ID,
			SystemPrompt:     subSys,
			ReasoningEffort:  subEffort,
		},
		Registry:   subReg,
		ToolEnv:    subEnv,
		AccessMode: subAccess,
		MaxSteps:   25,
	}, subSess, agent.Message{
		Role:    agent.RoleUser,
		Content: []agent.ContentBlock{{Type: agent.BlockText, Text: task}},
	}, nil, agent.LoopCallbacks{
		// The worker's tool calls pass the same hooks and approvals as its parent's, shown on the parent's
		// thread under the worker's role so the member can tell who is asking.
		OnBeforeTool: nativeBeforeTool(parentReq, role),
		OnAfterTool:  nativeAfterTool(parentReq),
	})
	if err != nil {
		return "", err
	}
	if strings.TrimSpace(res.ResponseText) == "" {
		return "(subagent completed without text output)", nil
	}
	return res.ResponseText, nil
}

func parseSubagentModelOverride(raw string) (model.Provider, string) {
	s := strings.TrimSpace(raw)
	low := strings.ToLower(s)
	switch {
	case strings.HasPrefix(low, "claude/"):
		return model.ProviderClaude, s[len("claude/"):]
	case strings.HasPrefix(low, "codex/"):
		return model.ProviderCodex, s[len("codex/"):]
	case strings.HasPrefix(low, "deepseek/"):
		return model.ProviderDeepSeek, s[len("deepseek/"):]
	default:
		return "", ""
	}
}

// nativeBeforeTool is the check every Morph Harness tool call passes before it runs, for a turn and for each
// subagent the turn delegates to: the member's PreToolUse hooks, then, for a mutating tool while the turn is in
// Default Permissions mode, the member's approval. mode is the access mode at the call, so a plan approved into
// Default Permissions mid-turn asks from then on. subagentRole names the subagent asking, "" for the turn itself.
func nativeBeforeTool(req TurnRequest, subagentRole string) func(context.Context, agent.ContentBlock, agent.ToolDef, model.AccessMode) agent.BeforeToolDecision {
	return func(ctx context.Context, tc agent.ContentBlock, def agent.ToolDef, mode model.AccessMode) agent.BeforeToolDecision {
		var inputMap map[string]any
		_ = json.Unmarshal(tc.Arguments, &inputMap)

		hookOut := req.runHook(ctx, HookInvocation{
			Event:     "PreToolUse",
			ToolName:  tc.Name,
			ToolInput: inputMap,
		})
		if hookOut.Blocked {
			reason := hookOut.Reason
			if reason == "" {
				reason = "Blocked by PreToolUse hook."
			}
			return agent.BeforeToolDecision{Allowed: false, Reason: reason}
		}

		if def.Mutating && mode == model.AccessDefaultPermissions && req.hasApprovalHandler() {
			tar := buildNativeApprovalRequest(ctx, req, tc, def, inputMap)
			if subagentRole != "" {
				tar.Title = fmt.Sprintf("[Subagent: %s] %s", subagentRole, tar.Title)
			}
			outcome, err := req.requestApproval(ctx, tar)
			if err != nil {
				return agent.BeforeToolDecision{Allowed: false, Reason: fmt.Sprintf("Approval error: %v", err)}
			}
			if !outcome.Allowed() {
				return agent.BeforeToolDecision{Allowed: false, Reason: denialMessageCtx(ctx, outcome.Reason)}
			}
		}
		return agent.BeforeToolDecision{Allowed: true}
	}
}

// nativeAfterTool runs the member's PostToolUse hooks after a Morph Harness tool call, for a turn or a subagent.
func nativeAfterTool(req TurnRequest) func(context.Context, agent.ContentBlock, agent.ToolDef, agent.ToolOutput) {
	return func(ctx context.Context, tc agent.ContentBlock, _ agent.ToolDef, out agent.ToolOutput) {
		var inputMap map[string]any
		_ = json.Unmarshal(tc.Arguments, &inputMap)
		req.runHook(ctx, HookInvocation{
			Event:      "PostToolUse",
			ToolName:   tc.Name,
			ToolInput:  inputMap,
			ToolOutput: out.Text(),
			IsError:    out.IsError,
		})
	}
}

func buildNativeApprovalRequest(ctx context.Context, req TurnRequest, tc agent.ContentBlock, def agent.ToolDef, inputMap map[string]any) ToolApprovalRequest {
	tar := ToolApprovalRequest{
		ThreadID:   req.ThreadID,
		ProjectID:  req.ProjectID,
		MemberID:   req.MemberID,
		Target:     req.ExecutionTarget,
		ActionKind: "tool_execution",
		ToolName:   tc.Name,
		Title:      agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
		Payload:    truncateStr(string(tc.Arguments), 2000),
	}
	switch tc.Name {
	case "bash":
		tar.ActionKind = "tool_command"
		if cmd, _ := inputMap["command"].(string); cmd != "" {
			tar.CommandPreview = NormalizeCommandPreview(cmd)
			tar.CommandPrefix = CommandPrefixOf(cmd)
			tar.Summary = tar.CommandPreview
		}
	case "edit", "write", "delete_file", "move_file":
		tar.ActionKind = "tool_file_change"
		if p, _ := inputMap["path"].(string); p != "" {
			tar.Summary = p
		} else if from, _ := inputMap["from"].(string); from != "" {
			to, _ := inputMap["to"].(string)
			tar.Summary = from + " -> " + to
		}
		if tc.Name == "edit" {
			oldText, _ := inputMap["old_text"].(string)
			newText, _ := inputMap["new_text"].(string)
			if oldText != "" || newText != "" {
				p, _ := inputMap["path"].(string)
				tar.DiffPreview = agent.UnifiedDiffPreview(p, oldText, newText)
			}
		}
	default:
		tar.Summary = tar.Title
	}
	return tar
}

// Steer injects live user input into a currently running NativeAdapter turn.
func (a *NativeAdapter) Steer(_ context.Context, req TurnRequest, prompt string, images []model.ImageInput) error {
	a.mu.Lock()
	q := a.steers[req.ThreadID]
	a.mu.Unlock()
	if q == nil {
		return ErrSteerUnsupported
	}
	q.Push(agent.SteerInput{Prompt: prompt, Images: images})
	return nil
}

// ResetThread clears the thread's in-memory session so its next turn starts fresh.
func (a *NativeAdapter) ResetThread(threadID string) {
	if strings.TrimSpace(threadID) == "" {
		return
	}
	a.mu.Lock()
	delete(a.sessions, threadID)
	a.mu.Unlock()
}

// ForkThread clones sourceSessionID into a brand-new native session for req.ThreadID.
func (a *NativeAdapter) ForkThread(_ context.Context, req TurnRequest, sourceSessionID string) (string, error) {
	sourceSessionID = strings.TrimSpace(sourceSessionID)
	if sourceSessionID == "" {
		return "", ErrForkUnsupported
	}
	store := a.sessionStore(req.DataRoot)
	newID := newNativeSessionID(req.ThreadID)
	if store != nil {
		forked, err := store.Fork(sourceSessionID, newID, req.ThreadID)
		if err == nil && forked != nil {
			a.mu.Lock()
			a.putSessionLocked(req.ThreadID, forked)
			a.mu.Unlock()
			return newID, nil
		}
	}
	// Fallback to in-memory copy if session hasn't flushed to disk yet. A side chat forks a session its thread may be
	// running right now, which the copy would race, so it replays the conversation instead.
	if req.SideChat {
		return "", ErrForkUnsupported
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	for _, entry := range a.sessions {
		if entry != nil && entry.sess != nil && entry.sess.ID == sourceSessionID {
			cp := entry.sess.Clone(newID, req.ThreadID)
			a.putSessionLocked(req.ThreadID, cp)
			if store != nil {
				_ = store.Save(cp)
			}
			return newID, nil
		}
	}
	return "", ErrForkUnsupported
}

// Compact summarizes earlier conversation turns in the thread's session natively.
func (a *NativeAdapter) Compact(ctx context.Context, req TurnRequest) (*CompactResult, error) {
	store := a.sessionStore(req.DataRoot)
	sess, _ := a.loadOrCreateSession(req, store)
	if sess == nil || len(sess.Messages) <= 4 {
		return &CompactResult{}, nil
	}
	baseReq := agent.LLMRequest{
		Provider:         req.Provider,
		WireModel:        req.WireModel,
		CustomProviderID: req.CustomProviderID,
		CustomProtocol:   req.CustomProtocol,
		BaseURL:          req.BaseURL,
		APIKey:           req.APIKey,
		Headers:          req.Headers,
		MemberID:         req.MemberID,
		ThreadID:         req.ThreadID,
		SessionID:        sess.ID,
	}
	compacted, _, err := agent.CompactMessages(ctx, a.streamFn(), baseReq, sess.Messages, 6)
	if err != nil {
		return nil, err
	}
	sess.Messages = compacted
	sess.CompactionCount++
	if store != nil {
		_ = store.Save(sess)
	}
	return &CompactResult{}, nil
}

func (a *NativeAdapter) Close() error {
	a.mu.Lock()
	a.sessions = make(map[string]*cachedNativeSession)
	a.steers = make(map[string]*agent.SteerQueue)
	a.mu.Unlock()
	return nil
}
