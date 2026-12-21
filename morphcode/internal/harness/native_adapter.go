package harness

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

const (
	maxCachedNativeSessions = 24
	maxPinnedStaticPrompts  = 512
)

type cachedNativeSession struct {
	sess     *agent.Session
	lastUsed time.Time
}

// NativeAdapter is Morph Code's built-in pure-Go coding-agent harness (Morph Harness / morphcode)
// that drives all providers (Antigravity/Gemini, Claude, Codex, DeepSeek, and custom providers)
// directly over HTTP/SSE through morphcode's PassthroughProxy — zero external CLI binaries,
// zero Node.js, zero pi required.
//
// It implements Adapter, Steerer, SessionResetter, Forker, Compactor, and IdleEvictor uniformly.
type NativeAdapter struct {
	Client *agent.ProviderClient
	// StreamOverride allows unit tests to inject a deterministic LLM stream without HTTP.
	StreamOverride agent.StreamFunc

	mu                sync.Mutex
	sessions          map[string]*cachedNativeSession // threadID -> LRU-bounded in-memory session
	steers            map[string]*agent.SteerQueue    // threadID -> live mid-turn steer queue
	stores            map[string]*agent.SessionStore
	stdioPool         *agent.StdioMCPPool
	sessionBgJobs     sync.Map     // sessionID -> *agent.BackgroundProcessManager
	pinnedPrompts     sync.Map     // "sessionID|cwd|role|model" -> staticPrompt
	pinnedPromptCount atomic.Int64 // bounded to maxPinnedStaticPrompts
}

// NewNativeAdapter constructs the unified Go built-in morphcode harness adapter.
func NewNativeAdapter() *NativeAdapter {
	return &NativeAdapter{
		Client:    agent.NewProviderClient(),
		sessions:  make(map[string]*cachedNativeSession),
		steers:    make(map[string]*agent.SteerQueue),
		stores:    make(map[string]*agent.SessionStore),
		stdioPool: agent.NewStdioMCPPool(),
	}
}

func (a *NativeAdapter) putSessionLocked(threadID string, sess *agent.Session) []string {
	a.sessions[threadID] = &cachedNativeSession{
		sess:     sess,
		lastUsed: time.Now(),
	}
	var evictedSessionIDs []string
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
		if evicted := a.sessions[oldestKey]; evicted != nil && evicted.sess != nil && evicted.sess.ID != "" {
			evictedSessionIDs = append(evictedSessionIDs, evicted.sess.ID)
		}
		delete(a.sessions, oldestKey)
	}
	return evictedSessionIDs
}

func (a *NativeAdapter) cleanupEvictedSessions(sessionIDs []string) {
	for _, sid := range sessionIDs {
		a.evictPinnedPromptsForSession(sid)
		a.closeBgJobsForSession(sid)
	}
}

func (a *NativeAdapter) bgJobsForSession(sessionID string) *agent.BackgroundProcessManager {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return agent.NewBackgroundProcessManager()
	}
	if existing, ok := a.sessionBgJobs.Load(sid); ok {
		if mgr, ok := existing.(*agent.BackgroundProcessManager); ok && mgr != nil {
			return mgr
		}
	}
	mgr := agent.NewBackgroundProcessManager()
	actual, _ := a.sessionBgJobs.LoadOrStore(sid, mgr)
	return actual.(*agent.BackgroundProcessManager)
}

func (a *NativeAdapter) closeBgJobsForSession(sessionID string) {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return
	}
	if val, ok := a.sessionBgJobs.LoadAndDelete(sid); ok {
		if mgr, ok := val.(*agent.BackgroundProcessManager); ok && mgr != nil {
			mgr.Close()
		}
	}
}

func (a *NativeAdapter) closeAllSessionBgJobs() {
	a.sessionBgJobs.Range(func(k, _ any) bool {
		if val, ok := a.sessionBgJobs.LoadAndDelete(k); ok {
			if mgr, ok := val.(*agent.BackgroundProcessManager); ok && mgr != nil {
				mgr.Close()
			}
		}
		return true
	})
}

// EvictIdle drops in-memory sessions that have been idle longer than maxIdle.
// Their persisted state stays on disk in SessionStore and reloads transparently on the next turn.
func (a *NativeAdapter) EvictIdle(maxIdle time.Duration) int {
	if maxIdle <= 0 {
		return 0
	}
	cutoff := time.Now().Add(-maxIdle)
	evicted := 0
	var evictedSessionIDs []string
	a.mu.Lock()
	for k, v := range a.sessions {
		if _, running := a.steers[k]; running {
			continue
		}
		if v == nil || v.lastUsed.Before(cutoff) {
			if v != nil && v.sess != nil && v.sess.ID != "" {
				evictedSessionIDs = append(evictedSessionIDs, v.sess.ID)
			}
			delete(a.sessions, k)
			evicted++
		}
	}
	a.mu.Unlock()
	a.cleanupEvictedSessions(evictedSessionIDs)
	if a.stdioPool != nil {
		evicted += a.stdioPool.EvictIdle(maxIdle)
	}
	return evicted
}

func turnPromptRole(req TurnRequest) string {
	switch {
	case req.IsStaff:
		return "staff"
	case req.IsOrchestrator:
		return "orchestrator"
	case req.IsSubagent:
		return "subagent"
	default:
		return "code"
	}
}

func staticPromptPinKey(sessionID, cwd, role, modelID string) string {
	return sessionID + "|" + cwd + "|" + role + "|" + modelID
}

// pinnedStaticPromptParts pins the static system prompt for the lifetime of a session+cwd+role+model
// so mid-session edits to AGENTS.md or background memory_summary.md re-renders do not silently mutate
// the cached static prefix and bust provider KV caches. New sessions always pick up fresh files.
func (a *NativeAdapter) pinnedStaticPromptParts(sessionID, cwd, role, modelID string, opts agent.SystemPromptOptions) (staticPrompt string, dynamicCtx string) {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return agent.BuildSystemPromptParts(opts)
	}
	key := staticPromptPinKey(sid, cwd, role, modelID)
	if cached, ok := a.pinnedPrompts.Load(key); ok {
		if sp, ok := cached.(string); ok {
			return sp, agent.BuildDynamicContext(opts)
		}
	}
	staticPrompt, dynamicCtx = agent.BuildSystemPromptParts(opts)
	if a.pinnedPromptCount.Load() >= maxPinnedStaticPrompts {
		a.clearPinnedPrompts()
	}
	if _, loaded := a.pinnedPrompts.LoadOrStore(key, staticPrompt); !loaded {
		a.pinnedPromptCount.Add(1)
	}
	return staticPrompt, dynamicCtx
}

func (a *NativeAdapter) evictPinnedPromptsForSession(sessionID string) {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return
	}
	prefix := sid + "|"
	a.pinnedPrompts.Range(func(k, _ any) bool {
		if ks, ok := k.(string); ok && strings.HasPrefix(ks, prefix) {
			if _, loaded := a.pinnedPrompts.LoadAndDelete(k); loaded {
				if a.pinnedPromptCount.Add(-1) < 0 {
					a.pinnedPromptCount.Store(0)
				}
			}
		}
		return true
	})
}

func (a *NativeAdapter) clearPinnedPrompts() {
	a.pinnedPrompts.Range(func(k, _ any) bool {
		a.pinnedPrompts.Delete(k)
		return true
	})
	a.pinnedPromptCount.Store(0)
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

// recordingStreamFn wraps streamFn so every completed Go-harness LLM call (main steps,
// auto-continuations, subagent turns, and compactions) is appended to <dataRoot>/usage/YYYY-MM-DD.jsonl.
func (a *NativeAdapter) recordingStreamFn(dataRoot, purpose, fallbackAccountID string) agent.StreamFunc {
	return a.streamFn()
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
	if req.EphemeralSession {
		return &agent.Session{
			ID:       newNativeSessionID(req.ThreadID),
			ThreadID: req.ThreadID,
		}, true
	}

	if !req.ForceFreshSession {
		a.mu.Lock()
		if existing, ok := a.sessions[req.ThreadID]; ok && existing != nil && existing.sess != nil {
			existing.lastUsed = time.Now()
			a.mu.Unlock()
			return existing.sess, false
		}
		a.mu.Unlock()
	}

	resumeID := ""
	if !req.ForceFreshSession {
		resumeID = strings.TrimSpace(req.ResumeSessionID)
	}
	if strings.HasPrefix(resumeID, ForkSessionPrefix) {
		srcID := strings.TrimPrefix(resumeID, ForkSessionPrefix)
		newID := newNativeSessionID(req.ThreadID)
		if store != nil && strings.HasPrefix(srcID, "ns-") {
			if forked, err := store.Fork(srcID, newID, req.ThreadID); err == nil && forked != nil {
				a.mu.Lock()
				evicted := a.putSessionLocked(req.ThreadID, forked)
				a.mu.Unlock()
				a.cleanupEvictedSessions(evicted)
				return forked, false
			}
		}
		resumeID = newID
	}

	// Ignore session IDs created by external native CLIs (e.g. claude/codex/agy UUIDs) when switching back to morphcode.
	if resumeID != "" && !strings.HasPrefix(resumeID, "ns-") {
		resumeID = ""
	}

	if resumeID != "" && store != nil {
		if loaded, err := store.Load(resumeID); err == nil && loaded != nil {
			loaded.ThreadID = req.ThreadID
			a.mu.Lock()
			evicted := a.putSessionLocked(req.ThreadID, loaded)
			a.mu.Unlock()
			a.cleanupEvictedSessions(evicted)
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
	evicted := a.putSessionLocked(req.ThreadID, sess)
	a.mu.Unlock()
	a.cleanupEvictedSessions(evicted)
	return sess, true
}

func (a *NativeAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	store := a.sessionStore(req.DataRoot)
	if req.EphemeralSession {
		store = nil
	}
	sess, isFresh := a.loadOrCreateSession(req, store)
	sessionProvider := req.Provider
	if req.IsOrchestrator {
		sessionProvider = model.ProviderOrchestrator
	}
	if !req.EphemeralSession {
		req.reportSession(sessionProvider, sess.ID, "")
	}

	steer := &agent.SteerQueue{}
	if !req.EphemeralSession {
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
	}

	// Build tool registry: Staff mode gets non-coding built-in tools + Staff MCP; Code mode gets full coding suite.
	var reg *agent.ToolRegistry
	if req.IsStaff {
		reg = agent.NewStaffRegistry(true)
	} else {
		reg = agent.NewDefaultRegistry(!req.IsSubagent)
		if req.StartThread == nil {
			reg.Remove(agent.StartThreadToolName)
		}
		if req.OpenPreview == nil {
			reg.Remove(agent.OpenPreviewToolName)
		}
	}
	closeMCP := a.registerTurnMCPTools(ctx, reg, req)
	defer closeMCP()
	if req.MemoryMCPURL != "" {
		if _, _, hasMCPMemory := reg.Get("mcp__" + MemoryMCPServerName + "__memory_search"); hasMCPMemory {
			reg.Remove("memory_read")
			reg.Remove("memory_write")
		}
	}

	var bgJobs *agent.BackgroundProcessManager
	if req.EphemeralSession {
		bgJobs = agent.NewBackgroundProcessManager()
		defer bgJobs.Close()
	} else {
		bgJobs = a.bgJobsForSession(sess.ID)
	}

	toolEnv := agent.ToolEnv{
		WorkspacePath:       req.WorkspacePath,
		DataRoot:            req.DataRoot,
		MemberID:            req.MemberID,
		ProjectID:           req.ProjectID,
		ThreadID:            req.ThreadID,
		AccessMode:          req.AccessMode,
		RestrictedNetwork:   req.NetworkSandbox == NetworkSandboxRestricted,
		MemoryDisabled:      req.MemoryDisabled,
		MemoryReadOnly:      req.MemoryReadOnly || req.AccessMode == model.AccessPlan,
		MemoryTeamOnly:      req.MemoryTeamOnly,
		EnforceMemoryConfig: true,
		BgJobs:              bgJobs,
		FileTracker:         sess.EnsureFileTracker(),
		ScheduleOps:         req.ScheduleOps,
		RenameThread:        req.RenameThread,
		ThreadOps:           req.ThreadOps,
		StartThread:         req.StartThread,
		OpenPreview:         req.OpenPreview,
		BuildCommandEnv: func(base []string) []string {
			home := ""
			env := ApplyNetworkSandbox(SanitizeChildEnv(base), req.NetworkSandbox)
			env = MergeProjectEnv(env, req.currentProjectEnv())
			return AugmentMemberToolchainEnv(env, home)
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
	turnImages := req.Images
	trimmedHistory := strings.TrimSpace(req.HistorySummary)
	if isFresh && len(sess.Messages) == 0 {
		if trimmedHistory != "" {
			injectHistorySummaryMessage(ctx, sess, trimmedHistory, req.HistoryImages)
		} else if len(req.HistoryImages) > 0 {
			turnImages = MergeTurnImages(req.HistoryImages, req.Images)
		}
	} else if trimmedHistory != "" {
		lastProv, lastModel := lastAssistantOrigin(sess)
		modelSwitched := (lastProv != "" && req.Provider != "" && lastProv != req.Provider) ||
			(lastModel != "" && req.WireModel != "" && !strings.EqualFold(lastModel, req.WireModel))
		if hasCrossModelDeltaPrefix(promptText) || (sessionHasHistorySummary(sess) && modelSwitched) {
			removePriorHistorySummaries(sess)
			injectHistorySummaryMessage(ctx, sess, trimmedHistory, req.HistoryImages)
		}
	}
	userBlocks := make([]agent.ContentBlock, 0, 1+len(turnImages))
	if promptText != "" {
		userBlocks = append(userBlocks, agent.ContentBlock{Type: agent.BlockText, Text: promptText})
	}
	for _, img := range turnImages {
		if b64, mt, ok := encodeImageBase64(img); ok {
			userBlocks = append(userBlocks, agent.ContentBlock{
				Type:     agent.BlockImage,
				MimeType: mt,
				Data:     b64,
			})
		}
	}
	if len(userBlocks) == 0 {
		userBlocks = append(userBlocks, agent.ContentBlock{Type: agent.BlockText, Text: "Continue."})
	}

	promptOpts := agent.SystemPromptOptions{
		WorkspacePath:            req.WorkspacePath,
		DataRoot:                 req.DataRoot,
		MemberID:                 req.MemberID,
		ProjectID:                req.ProjectID,
		ThreadID:                 req.ThreadID,
		AccessMode:               req.AccessMode,
		PreviewAvailable:         req.OpenPreview != nil && !req.IsStaff && !req.IsSubagent,
		Unattended:               req.Unattended,
		Todos:                    sess.Todos,
		IsOrchestrator:           req.IsOrchestrator,
		WorkerDefaultModel:       req.WorkerDefaultModel,
		WorkerEffort:             string(req.WorkerEffort),
		WorkerHarnesses:          req.WorkerHarnesses,
		IsStaff:                  req.IsStaff,
		StaffSystemPrompt:        req.SystemPromptOverride,
		MemberInstructions:       req.GlobalInstructions,
		MemorySummary:            req.MemorySummaryPrompt,
		DisableMemoryFiles:       req.MemoryDisabled,
		MemoryTeamOnly:           req.MemoryTeamOnly,
		MemoryPrefetchHints:      strings.TrimSpace(req.MemoryPrefetchHints),
		IncludeAmbientHomeSkills: req.IncludeAmbientHomeSkills,
	}
	pinSessionID := ""
	if !req.EphemeralSession {
		pinSessionID = sess.ID
	}
	staticPrompt, dynamicCtx := a.pinnedStaticPromptParts(pinSessionID, req.WorkspacePath, turnPromptRole(req), turnModelID(req), promptOpts)

	window, autoCompact, compactThresholdTokens, compactPct := resolveNativeAutoCompact(req, turnModelID(req), req.CustomContextWindow)

	var latestUsage *model.TokenUsage
	blockSeq := 0
	compactSeq := 0
	activeCompactID := ""
	var blockMu sync.Mutex
	blockIDs := make(map[string]string)
	type subagentLink struct {
		threadID string
		modelID  string
		effort   model.ReasoningEffort
	}
	subagentLinks := make(map[string]subagentLink)
	activeSubagentBlocks := make(map[string]*model.TurnBlock)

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

	parentLinkFn := req.OnSubagentLinked
	subReqWithLink := req
	subReqWithLink.OnSubagentLinked = func(parentToolCallID, role, task, subagentThreadID, modelID string, effort model.ReasoningEffort) {
		if parentToolCallID != "" && subagentThreadID != "" {
			blockMu.Lock()
			subagentLinks[parentToolCallID] = subagentLink{threadID: subagentThreadID, modelID: modelID, effort: effort}
			blk := activeSubagentBlocks[parentToolCallID]
			var updated *model.TurnBlock
			if blk != nil {
				blk.SubagentThreadID = subagentThreadID
				if modelID != "" {
					blk.SubagentModel = modelID
				}
				if effort.Valid() {
					blk.SubagentEffort = effort
				}
				if role != "" && blk.SubagentRole == "" {
					blk.SubagentRole = role
				}
				cp := *blk
				updated = &cp
			}
			blockMu.Unlock()
			if updated != nil && emit != nil {
				emit(model.StreamEvent{
					Type:      "tool_call",
					ThreadID:  req.ThreadID,
					Block:     updated,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}
		}
		if parentLinkFn != nil {
			parentLinkFn(parentToolCallID, role, task, subagentThreadID, modelID, effort)
		}
	}
	toolEnv.RunSubagent = func(subCtx context.Context, subReq agent.SubagentRequest) (string, error) {
		return a.runSubagentTurn(subCtx, subReqWithLink, subReq)
	}

	turnPurpose := "turn"
	if req.IsSubagent {
		turnPurpose = "subagent"
	}
	turnAccountID := ""
	loopCfg := agent.LoopConfig{
		Stream: a.recordingStreamFn(req.DataRoot, turnPurpose, turnAccountID),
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
		Registry:                   reg,
		ToolEnv:                    toolEnv,
		AccessMode:                 req.AccessMode,
		ContextWindow:              window,
		AutoCompactEnabled:         autoCompact,
		AutoCompactThresholdPct:    compactPct,
		AutoCompactThresholdTokens: compactThresholdTokens,
		SessionStore:               store,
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
		OnBeforeTool: func(tCtx context.Context, tc agent.ContentBlock, def agent.ToolDef, mode model.AccessMode) agent.BeforeToolDecision {
			var inputMap map[string]any
			_ = json.Unmarshal(tc.Arguments, &inputMap)

			// 1. PreToolUse harness hooks.
			hookOut := req.runHook(tCtx, HookInvocation{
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

			// 2. Dots 4-stage approval for mutating coding tools in default_permissions mode.
			// Use the loop's current effective mode so a plan approved into Default Permissions asks from then on.
			if !req.IsStaff && def.Mutating && mode == model.AccessDefaultPermissions && req.hasApprovalHandler() {
				tar := buildNativeApprovalRequest(tCtx, req, tc, def, inputMap)
				outcome, aErr := req.requestApproval(tCtx, tar)
				if aErr != nil {
					return agent.BeforeToolDecision{Allowed: false, Reason: fmt.Sprintf("Approval error: %v", aErr)}
				}
				if !outcome.Allowed() {
					return agent.BeforeToolDecision{Allowed: false, Reason: denialMessage(tCtx, outcome.Reason)}
				}
			}
			if def.Mutating || tc.Name == "subagent" {
				req.waitPreTurnSnapshot()
			}
			return agent.BeforeToolDecision{Allowed: true}
		},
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
			title, toolKind, toolProvider, filePath := resolveNativeToolBlockMeta(ctx, tc.Name, tc.Arguments, def.Kind)
			blk := &model.TurnBlock{
				ID:           getBlockID(tc.ID),
				Kind:         blkKind,
				Title:        title,
				Status:       "running",
				ToolName:     tc.Name,
				ToolCallID:   tc.ID,
				Command:      cmdPreview,
				FilePath:     filePath,
				ToolKind:     toolKind,
				ToolProvider: toolProvider,
			}
			if tc.Name == "subagent" || def.Kind == model.ToolKindAgent {
				var m map[string]any
				_ = json.Unmarshal(tc.Arguments, &m)
				role := firstStringField(m, "role", "Role")
				if role == "" {
					if ro, _ := m["read_only"].(bool); ro {
						role = "Researcher"
					} else {
						role = "Worker"
					}
				}
				blk.SubagentRole = truncateStr(role, 80)
				blk.SubagentStatus = "running"
				if taskTitle := firstStringField(m, "task", "Task", "description"); taskTitle != "" {
					blk.Title = truncateStr(taskTitle, 160)
				}
				blockMu.Lock()
				if link, ok := subagentLinks[tc.ID]; ok {
					blk.SubagentThreadID = link.threadID
					blk.SubagentModel = link.modelID
					blk.SubagentEffort = link.effort
				}
				cp := *blk
				activeSubagentBlocks[tc.ID] = &cp
				blockMu.Unlock()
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
					ID:         getBlockID(tc.ID),
					Kind:       model.BlockTerminal,
					Title:      agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
					Status:     "running",
					ToolName:   tc.Name,
					ToolCallID: tc.ID,
					Command:    cmdPreview,
					Stdout:     stdout,
					Stderr:     stderr,
					ToolKind:   model.ToolKindExecute,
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
			rawOutText := out.Text()
			content := rawOutText
			if out.DiffPreview != "" {
				content = out.DiffPreview
			}
			if blkKind == model.BlockTerminal && (out.Stdout != "" || out.Stderr != "") {
				content = ""
			}
			title, toolKind, toolProvider, filePath := resolveNativeToolBlockMeta(ctx, tc.Name, tc.Arguments, def.Kind)
			var inputMap map[string]any
			if len(tc.Arguments) > 0 {
				_ = json.Unmarshal(tc.Arguments, &inputMap)
			}
			nowTS := time.Now().UTC().Format(time.RFC3339)
			blk := &model.TurnBlock{
				ID:           getBlockID(tc.ID),
				Kind:         blkKind,
				Title:        title,
				Status:       status,
				ToolName:     tc.Name,
				ToolCallID:   tc.ID,
				Content:      truncateStr(content, 4000),
				Command:      cmdPreview,
				FilePath:     filePath,
				Stdout:       out.Stdout,
				Stderr:       out.Stderr,
				ExitCode:     out.ExitCode,
				ToolKind:     toolKind,
				ToolProvider: toolProvider,
				ToolPreview:  extractToolPreview(tc.Name, "", inputMap, rawOutText, status),
			}
			if tc.Name == "subagent" || def.Kind == model.ToolKindAgent {
				var m map[string]any
				_ = json.Unmarshal(tc.Arguments, &m)
				role := firstStringField(m, "role", "Role")
				if role == "" {
					if ro, _ := m["read_only"].(bool); ro {
						role = "Researcher"
					} else {
						role = "Worker"
					}
				}
				blk.SubagentRole = truncateStr(role, 80)
				if out.IsError {
					blk.SubagentStatus = "failed"
				} else {
					blk.SubagentStatus = "completed"
				}
				blk.SubagentSummary = truncateStr(strings.TrimSpace(content), 600)
				if taskTitle := firstStringField(m, "task", "Task", "description"); taskTitle != "" {
					blk.Title = truncateStr(taskTitle, 160)
				}
				blockMu.Lock()
				if link, ok := subagentLinks[tc.ID]; ok {
					blk.SubagentThreadID = link.threadID
					blk.SubagentModel = link.modelID
					blk.SubagentEffort = link.effort
				}
				delete(activeSubagentBlocks, tc.ID)
				blockMu.Unlock()
			}
			emit(model.StreamEvent{
				Type:      evType,
				ThreadID:  req.ThreadID,
				Block:     blk,
				Timestamp: nowTS,
			})
			if !out.IsError && def.Kind != model.ToolKindRead {
				emitted := 0
				for idx, b := range out.Blocks {
					if b.Type != agent.BlockImage || !validInlineImage(b.MimeType, b.Data) {
						continue
					}
					imgBlk := makeInlineImageBlock(
						fmt.Sprintf("blk-img-%s-%d", sanitizeIdentifier(tc.ID), idx),
						title,
						b.MimeType,
						b.Data,
					)
					emit(model.StreamEvent{
						Type:      "image",
						ThreadID:  req.ThreadID,
						Block:     &imgBlk,
						Timestamp: nowTS,
					})
					emitted++
					if emitted >= maxToolResultInlineImages {
						break
					}
				}
			}
		},
		OnAfterTool: func(tCtx context.Context, tc agent.ContentBlock, _ agent.ToolDef, out agent.ToolOutput) {
			var inputMap map[string]any
			_ = json.Unmarshal(tc.Arguments, &inputMap)
			req.runHook(tCtx, HookInvocation{
				Event:      "PostToolUse",
				ToolName:   tc.Name,
				ToolInput:  inputMap,
				ToolOutput: out.Text(),
				IsError:    out.IsError,
			})
		},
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
		OnCompactionStart: func(preTokens int64) {
			if emit == nil {
				return
			}
			compactSeq++
			activeCompactID = fmt.Sprintf("blk-native-compact-%d", compactSeq)
			emit(model.StreamEvent{
				Type:     "compaction",
				ThreadID: req.ThreadID,
				Block: &model.TurnBlock{
					ID:     activeCompactID,
					Kind:   model.BlockCompaction,
					Title:  i18n.T(ctx, "컨텍스트 압축 중", "Compacting context"),
					Status: "running",
					Compaction: &model.CompactionMeta{
						Trigger:   "auto",
						Native:    true,
						PreTokens: preTokens,
					},
				},
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		},
		OnCompactionEnd: func(preTokens, postTokens int64, ok bool) {
			if emit == nil {
				return
			}
			id := activeCompactID
			if id == "" {
				compactSeq++
				id = fmt.Sprintf("blk-native-compact-%d", compactSeq)
			}
			activeCompactID = ""
			status := "ok"
			title := i18n.T(ctx, "컨텍스트 압축됨", "Context compacted")
			if !ok {
				status = "error"
				title = i18n.T(ctx, "컨텍스트 압축 실패", "Context compaction failed")
			}
			emit(model.StreamEvent{
				Type:     "compaction",
				ThreadID: req.ThreadID,
				Block: &model.TurnBlock{
					ID:     id,
					Kind:   model.BlockCompaction,
					Title:  title,
					Status: status,
					Compaction: &model.CompactionMeta{
						Trigger:    "auto",
						Native:     true,
						PreTokens:  preTokens,
						PostTokens: postTokens,
					},
				},
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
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
		ToolSteps:                loopRes.ToolSteps,
		ReadOnlyToolSteps:        loopRes.ReadOnlyToolSteps,
		SessionID:                sess.ID,
		Usage:                    totalUsage,
		PlanApprovedClearContext: loopRes.PlanApprovedClearContext,
		ApprovedPlan:             loopRes.ApprovedPlan,
		TargetAccessMode:         loopRes.TargetAccessMode,
	}, err
}

// RollbackSessionMessages truncates a Go harness session (both live in-memory cache and disk)
// back to keepCount messages while preserving prompt-cache anchors so the next turn keeps prefix hits.
func (a *NativeAdapter) RollbackSessionMessages(dataRoot, sessionID string, keepCount int) {
	sid := strings.TrimSpace(sessionID)
	if a == nil || sid == "" || keepCount < 0 {
		return
	}
	store := a.sessionStore(dataRoot)
	if store != nil {
		store.Flush(sid)
	}

	var live *agent.Session
	a.mu.Lock()
	for _, entry := range a.sessions {
		if entry != nil && entry.sess != nil && entry.sess.ID == sid {
			live = entry.sess
			break
		}
	}
	if live != nil {
		changed := live.RollbackTrailingMessages(keepCount)
		a.mu.Unlock()
		if changed && store != nil {
			_ = store.Save(live)
		}
		return
	}
	a.mu.Unlock()

	if store == nil {
		return
	}
	sess, err := store.Load(sid)
	if err != nil || sess == nil {
		return
	}
	if sess.RollbackTrailingMessages(keepCount) {
		_ = store.Save(sess)
	}
}

func (a *NativeAdapter) registerTurnMCPTools(ctx context.Context, reg *agent.ToolRegistry, req TurnRequest) func() {
	if cfg, err := turnMCPConfig(req); err == nil {
		a.registerMCPConfigTools(ctx, reg, req, cfg)
	}
	return func() {}
}

func (a *NativeAdapter) registerSubagentSpaceTools(ctx context.Context, reg *agent.ToolRegistry, req TurnRequest) {
	cfg, err := turnMCPConfig(req)
	srv, ok := cfg.MCPServers[PluginsServerName]
	if err != nil || !ok {
		return
	}
	// Do not inherit unrelated MCP tools or the generic dispatcher inside an in-process subagent.
	if req.AccessMode == model.AccessPlan {
		return
	}
	a.registerMCPConfigTools(ctx, reg, req, mcpFileFormat{MCPServers: map[string]mcpServerEntry{PluginsServerName: srv}})
}

func (a *NativeAdapter) registerMCPConfigTools(ctx context.Context, reg *agent.ToolRegistry, req TurnRequest, cfg mcpFileFormat) {
	httpServers := make(map[string]agent.MCPServerConfig)
	stdioServers := make(map[string]agent.StdioMCPConfig)
	for name, srv := range cfg.MCPServers {
		if name == WorkerMCPServerName {
			// NativeAdapter exposes the in-process subagent tool directly; skip the loopback MCP copy.
			continue
		}
		if strings.TrimSpace(srv.URL) != "" {
			hdrs := make(map[string]string, len(srv.Headers)+1)
			for k, v := range srv.Headers {
				hdrs[k] = v
			}
			// Request auto-compact mode on morph-plugins so Go Harness matches Codex/Agy and avoids
			// bloating first-turn LLM payloads with 180+ unused plugin schemas (~260KB).
			if name == PluginsServerName {
				if _, exists := hdrs[PluginsMCPModeHeader]; !exists {
					hdrs[PluginsMCPModeHeader] = "auto"
				}
				if _, exists := hdrs[PluginsAttachmentDownloadHeader]; !exists {
					hdrs[PluginsAttachmentDownloadHeader] = "1"
				}
			}
			cacheTag := ""
			if name == PluginsServerName {
				cacheTag = req.PluginsRevision
			}
			httpServers[name] = agent.MCPServerConfig{
				URL:      srv.URL,
				Headers:  hdrs,
				CacheTag: cacheTag,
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
	buildStdioEnv := func(base []string) []string {
		env := ApplyNetworkSandbox(SanitizeChildEnv(base), req.NetworkSandbox)
		return AugmentMemberToolchainEnv(MergeProjectEnv(env, req.currentProjectEnv()), "")
	}

	var (
		httpDiscovered  []agent.DiscoveredHTTPMCP
		stdioDiscovered []agent.DiscoveredStdioMCP
		wg              sync.WaitGroup
	)
	if len(httpServers) > 0 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			httpDiscovered = agent.DiscoverHTTPMCPServers(ctx, httpServers, restricted)
		}()
	}
	if len(stdioServers) > 0 {
		if a.stdioPool == nil {
			a.mu.Lock()
			if a.stdioPool == nil {
				a.stdioPool = agent.NewStdioMCPPool()
			}
			a.mu.Unlock()
		}
		wg.Add(1)
		go func() {
			defer wg.Done()
			stdioDiscovered = a.stdioPool.Discover(ctx, stdioServers, buildStdioEnv)
		}()
	}
	wg.Wait()

	agent.RegisterHTTPMCPTools(reg, httpDiscovered)
	agent.RegisterStdioMCPTools(reg, stdioDiscovered)
}

// RunWorker executes one worker subtask on behalf of an Orchestrator turn (either called directly from
// NativeAdapter's `subagent` tool or via the loopback `morph-worker` MCP server from an official-CLI orchestrator
// like `agy acp`).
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
		workerReq.WorkerMCPURL = ""
		workerReq.WorkerMCPToken = ""
		workerReq.DispatchWorker = nil
		workerReq.SubagentRecorder = nil
		workerReq.OnSubagentLinked = nil
		workerReq.RenameThread = nil
		workerReq.StartThread = nil
		workerReq.OpenPreview = nil
		workerEmit := workerReq.WorkerEmit
		workerReq.WorkerEmit = nil
		if parentReq.MemoryTeamOnly {
			workerReq.MemoryTeamOnly = true
		}
		if parentReq.MemoryReadOnly || workerReq.AccessMode == model.AccessPlan {
			workerReq.MemoryReadOnly = true
		}
		if parentReq.MemoryDisabled {
			workerReq.MemoryDisabled = true
		}
		if workerReq.ThreadID != "" && workerReq.ThreadID != parentReq.ThreadID {
			defer o.ResetThread(workerReq.ThreadID)
		}
		res, err := o.Dispatch(subCtx, workerReq, workerEmit)
		return res, err
	}
	if len(parentReq.ExtraWorkerModels) == 0 {
		parentReq.ExtraWorkerModels = o.extraWorkerModels()
	}
	na := o.findNativeAdapter()
	if na == nil {
		// Direct dispatch when Orchestrator has no NativeAdapter (e.g. stub-only tests).
		workerWorkspace, err := resolveWorkerWorkspacePath(parentReq.WorkspacePath, subReq.WorkspacePath)
		if err != nil {
			return "", err
		}
		modelOverride := strings.TrimSpace(subReq.ModelOverride)
		explicitModel := modelOverride != ""
		if modelOverride == "" {
			modelOverride = strings.TrimSpace(parentReq.WorkerDefaultModel)
		}
		targetModel := parentReq.ModelID
		subProvider := parentReq.Provider
		subWire := parentReq.WireModel
		if modelOverride != "" {
			p, w, canonical, custom, err := parseSubagentModelOverrideWithExtra(modelOverride, parentReq.ExtraWorkerModels)
			if err != nil {
				return "", err
			}
			if custom {
				targetModel = canonical
				subProvider = ""
				subWire = ""
			} else {
				subProvider = p
				subWire = w
				targetModel = canonical
			}
		}
		subEffort, err := resolveSubagentEffort(subReq, parentReq, subProvider, subWire, explicitModel)
		if err != nil {
			return "", err
		}
		workerReq := parentReq
		workerReq.IsSubagent = true
		workerReq.WorkspacePath = workerWorkspace
		workerReq.ModelID = targetModel
		workerReq.Provider = ""
		workerReq.WireModel = ""
		workerReq.Prompt = fmt.Sprintf("[Worker Role: %s]\n%s", subReq.Role, subReq.Task)
		workerReq.AccessMode = subagentAccessMode(parentReq, subReq)
		workerReq.ReasoningEffort = subEffort
		workerReq.ProviderSessions = nil
		workerReq.ResumeSessionID = ""
		workerReq.OnSessionID = nil
		var subRec SubagentSession
		if parentReq.SubagentRecorder != nil {
			title := strings.TrimSpace(subReq.Role)
			if title == "" {
				title = truncateStr(strings.TrimSpace(subReq.Task), 80)
			}
			if created, recErr := parentReq.SubagentRecorder(SubagentThreadSpec{
				ParentThreadID:   parentReq.ThreadID,
				ParentToolCallID: subReq.ParentToolCallID,
				Role:             subReq.Role,
				Title:            title,
				Task:             subReq.Task,
				ModelID:          targetModel,
				Provider:         subProvider,
				ReasoningEffort:  subEffort,
				AccessMode:       workerReq.AccessMode,
				WorkspacePath:    workerWorkspace,
			}); recErr == nil && created != nil {
				subRec = created
				if parentReq.OnSubagentLinked != nil {
					parentReq.OnSubagentLinked(subReq.ParentToolCallID, subReq.Role, subReq.Task, created.ThreadID(), targetModel, subEffort)
				}
				workerReq.WorkerEmit = func(ev model.StreamEvent) {
					subRec.Emit(ev)
				}
			}
		}
		res, err := parentReq.DispatchWorker(ctx, workerReq)
		if err != nil {
			if subRec != nil {
				subRec.Finish("", err)
			}
			return "", err
		}
		outText := ""
		if res != nil {
			outText = res.ResponseText
		}
		if subRec != nil {
			subRec.Finish(outText, nil)
		}
		if strings.TrimSpace(outText) == "" {
			return "(worker completed without text output)", nil
		}
		return outText, nil
	}
	return na.runSubagentTurn(ctx, parentReq, subReq)
}

// Subagents inherit the parent's current access mode (including mode changes after plan approval).
// Read-only or Plan-mode tasks always stay in Plan mode.
func subagentAccessMode(parent TurnRequest, sub agent.SubagentRequest) model.AccessMode {
	eff := sub.AccessMode
	if eff == "" {
		eff = parent.AccessMode
	}
	eff = eff.Normalized()
	if sub.ReadOnly || eff == model.AccessPlan || parent.IsStaff || parent.IsInternalMemory {
		return model.AccessPlan
	}
	return eff
}

func (a *NativeAdapter) runSubagentTurn(ctx context.Context, parentReq TurnRequest, subReq agent.SubagentRequest) (string, error) {
	role := subReq.Role
	task := subReq.Task
	subAccess := subagentAccessMode(parentReq, subReq)
	readOnly := subAccess == model.AccessPlan
	workerWorkspace, err := resolveWorkerWorkspacePath(parentReq.WorkspacePath, subReq.WorkspacePath)
	if err != nil {
		return "", err
	}
	modelOverride := strings.TrimSpace(subReq.ModelOverride)
	explicitModel := modelOverride != ""
	if modelOverride == "" {
		modelOverride = strings.TrimSpace(parentReq.WorkerDefaultModel)
	}

	subProvider := parentReq.Provider
	subWire := parentReq.WireModel
	subCustomID := parentReq.CustomProviderID
	subCustomProto := parentReq.CustomProtocol
	targetModelID := turnModelID(parentReq)
	useCustomDispatch := false
	usedAutoFast := false
	var autoFastEffort model.ReasoningEffort
	if modelOverride != "" {
		p, w, canonical, custom, err := parseSubagentModelOverrideWithExtra(modelOverride, parentReq.ExtraWorkerModels)
		if err != nil {
			return "", err
		}
		if custom {
			targetModelID = canonical
			useCustomDispatch = true
		} else {
			subProvider = p
			subWire = w
			subCustomID = ""
			subCustomProto = ""
			targetModelID = canonical
		}
	} else if readOnly && parentReq.AutoDecision != nil {
		subProvider, subWire, autoFastEffort = ResolveAutoSubagentModel(subProvider, subWire)
		subCustomID = ""
		subCustomProto = ""
		if strings.Contains(subWire, "/") {
			targetModelID = subWire
		} else {
			targetModelID = string(subProvider) + "/" + subWire
		}
		usedAutoFast = true
	}
	subEffort, err := resolveSubagentEffort(subReq, parentReq, subProvider, subWire, explicitModel)
	if err != nil {
		return "", err
	}
	if usedAutoFast && strings.TrimSpace(subReq.EffortOverride) == "" && parentReq.WorkerEffort == "" {
		subEffort = autoFastEffort
	}

	// Determine whether this worker runs on morphcode's Go Morph Harness or the provider's official native CLI.
	// Antigravity (agy) always runs on official agy CLI (direct OAuth on morphcode is disabled).
	workerHarness := strings.ToLower(strings.TrimSpace(subReq.HarnessOverride))
	if workerHarness == "" && parentReq.WorkerHarnesses != nil {
		workerHarness = strings.ToLower(strings.TrimSpace(parentReq.WorkerHarnesses[string(subProvider)]))
	}
	if workerHarness == "" && parentReq.ProviderHarnesses != nil {
		workerHarness = strings.ToLower(strings.TrimSpace(parentReq.ProviderHarnesses[string(subProvider)]))
	}
	if subProvider == model.ProviderAgy {
		workerHarness = model.HarnessEngineNative
	}
	isBig3 := subProvider == model.ProviderClaude || subProvider == model.ProviderCodex || subProvider == model.ProviderAgy
	if subProvider == model.ProviderAgy && parentReq.DispatchWorker == nil {
		return "", fmt.Errorf("antigravity (agy) worker requires official agy CLI adapter; morphcode direct OAuth is disabled")
	}

	var subRec SubagentSession
	if parentReq.SubagentRecorder != nil {
		title := strings.TrimSpace(role)
		if title == "" {
			title = truncateStr(strings.TrimSpace(task), 80)
		}
		if created, recErr := parentReq.SubagentRecorder(SubagentThreadSpec{
			ParentThreadID:   parentReq.ThreadID,
			ParentToolCallID: subReq.ParentToolCallID,
			Role:             role,
			Title:            title,
			Task:             task,
			ModelID:          targetModelID,
			Provider:         subProvider,
			ReasoningEffort:  subEffort,
			AccessMode:       subAccess,
			WorkspacePath:    workerWorkspace,
		}); recErr == nil && created != nil {
			subRec = created
			if parentReq.OnSubagentLinked != nil {
				parentReq.OnSubagentLinked(subReq.ParentToolCallID, role, task, created.ThreadID(), targetModelID, subEffort)
			}
		}
	}

	if (useCustomDispatch || (workerHarness == model.HarnessEngineNative && isBig3)) && parentReq.DispatchWorker != nil {
		workerPrompt := fmt.Sprintf("[Worker Role: %s]\n%s", role, task)
		if readOnly {
			workerPrompt = "[Read-only research worker: inspect files/tests only; do not edit files or run mutating commands.]\n" + workerPrompt
		}
		var randBytes [4]byte
		_, _ = rand.Read(randBytes[:])
		workerReq := parentReq
		workerReq.IsSubagent = true
		workerReq.StartThread = nil
		workerReq.OpenPreview = nil
		workerReq.WorkspacePath = workerWorkspace
		workerReq.ThreadID = fmt.Sprintf("%s-w-%s", parentReq.ThreadID, hex.EncodeToString(randBytes[:]))
		workerReq.Prompt = workerPrompt
		workerReq.Images = nil
		workerReq.ModelID = targetModelID
		if !useCustomDispatch {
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
		workerReq.HistoryImages = nil
		workerReq.ProviderSessions = nil
		workerReq.ResumeSessionID = ""
		workerReq.OnSessionID = nil
		workerReq.IsOrchestrator = false
		workerReq.OrchestratorModel = ""
		workerReq.WorkerDefaultModel = ""
		workerReq.WorkerEffort = ""
		workerReq.SubagentRecorder = nil
		workerReq.OnSubagentLinked = nil
		if readOnly {
			workerReq.MemoryReadOnly = true
		}
		if subRec != nil {
			workerReq.WorkerEmit = func(ev model.StreamEvent) {
				subRec.Emit(ev)
			}
		}
		res, err := parentReq.DispatchWorker(ctx, workerReq)
		if err != nil {
			if subRec != nil {
				subRec.Finish("", err)
			}
			return "", err
		}
		outText := ""
		if res != nil {
			outText = res.ResponseText
		}
		if subRec != nil {
			subRec.Finish(outText, nil)
		}
		if strings.TrimSpace(outText) == "" {
			return "(worker completed without text output)", nil
		}
		return outText, nil
	}

	var subReg *agent.ToolRegistry
	if parentReq.IsStaff {
		subReg = agent.NewStaffRegistry(false)
	} else {
		subReg = agent.NewDefaultRegistry(false) // prevent recursive worker spawning
		if !parentReq.IsInternalMemory {
			spaceReq := parentReq
			spaceReq.AccessMode = subAccess
			a.registerSubagentSpaceTools(ctx, subReg, spaceReq)
		}
	}
	if readOnly {
		subReg.RemoveMutating()
	}
	// Only the thread's own agent renames the thread; a delegated worker never does.
	subReg.Remove(agent.RenameThreadToolName)
	subReg.Remove(agent.StartThreadToolName)
	subReg.Remove(agent.OpenPreviewToolName)
	subSess := &agent.Session{
		ID:       newNativeSessionID(parentReq.ThreadID + "-sub"),
		ThreadID: parentReq.ThreadID,
	}
	subPromptThreadID := parentReq.ThreadID
	if subRec != nil && strings.TrimSpace(subRec.ThreadID()) != "" {
		subPromptThreadID = subRec.ThreadID()
	}
	subPromptOpts := agent.SystemPromptOptions{
		WorkspacePath:            workerWorkspace,
		DataRoot:                 parentReq.DataRoot,
		MemberID:                 parentReq.MemberID,
		ProjectID:                parentReq.ProjectID,
		ThreadID:                 subPromptThreadID,
		AccessMode:               subAccess,
		ReadOnlyOnly:             readOnly,
		RoleOverride:             role,
		IsStaff:                  parentReq.IsStaff,
		MemberInstructions:       parentReq.GlobalInstructions,
		MemorySummary:            parentReq.MemorySummaryPrompt,
		DisableMemoryFiles:       parentReq.MemoryDisabled,
		MemoryTeamOnly:           parentReq.MemoryTeamOnly,
		IncludeAmbientHomeSkills: parentReq.IncludeAmbientHomeSkills,
	}
	subStaticPrompt, subDynamicCtx := agent.BuildSystemPromptParts(subPromptOpts)
	subBgJobs := agent.NewBackgroundProcessManager()
	defer subBgJobs.Close()
	subEnv := agent.ToolEnv{
		WorkspacePath:       workerWorkspace,
		DataRoot:            parentReq.DataRoot,
		MemberID:            parentReq.MemberID,
		ProjectID:           parentReq.ProjectID,
		ThreadID:            parentReq.ThreadID,
		AccessMode:          subAccess,
		RestrictedNetwork:   parentReq.NetworkSandbox == NetworkSandboxRestricted,
		MemoryDisabled:      parentReq.MemoryDisabled,
		MemoryReadOnly:      readOnly || parentReq.MemoryReadOnly,
		MemoryTeamOnly:      parentReq.MemoryTeamOnly,
		EnforceMemoryConfig: true,
		BgJobs:              subBgJobs,
		FileTracker:         subSess.EnsureFileTracker(),
		// A worker reads the member's other threads as the thread's own agent does; it only reads.
		ThreadOps: parentReq.ThreadOps,
		BuildCommandEnv: func(base []string) []string {
			home := ""
			env := ApplyNetworkSandbox(SanitizeChildEnv(base), parentReq.NetworkSandbox)
			env = MergeProjectEnv(env, parentReq.currentProjectEnv())
			return AugmentMemberToolchainEnv(env, home)
		},
	}
	subCustomWindow := int64(0)
	if modelOverride == "" {
		subCustomWindow = parentReq.CustomContextWindow
	}
	subWindow, subAutoCompact, subCompactThresholdTokens, subCompactPct := resolveNativeAutoCompact(parentReq, targetModelID, subCustomWindow)

	var subCallbacks agent.LoopCallbacks
	if subRec != nil {
		subThreadID := subRec.ThreadID()
		var subBlockMu sync.Mutex
		subBlockSeq := 0
		subBlockIDs := make(map[string]string)
		getSubBlockID := func(callID string) string {
			subBlockMu.Lock()
			defer subBlockMu.Unlock()
			if id, ok := subBlockIDs[callID]; ok {
				return id
			}
			subBlockSeq++
			id := fmt.Sprintf("sub-tool-%d-%s", subBlockSeq, callID)
			subBlockIDs[callID] = id
			return id
		}
		subCallbacks = agent.LoopCallbacks{
			OnTextDelta: func(delta string) {
				if delta != "" {
					subRec.Emit(model.StreamEvent{
						Type:      "delta",
						ThreadID:  subThreadID,
						Delta:     delta,
						Timestamp: time.Now().UTC().Format(time.RFC3339),
					})
				}
			},
			OnTextEnd: func() {
				subRec.Emit(model.StreamEvent{
					Type:      "text_end",
					ThreadID:  subThreadID,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			},
			OnThinkingDelta: func(delta string) {
				if delta != "" {
					subRec.Emit(model.StreamEvent{
						Type:      "thinking",
						ThreadID:  subThreadID,
						Delta:     delta,
						Timestamp: time.Now().UTC().Format(time.RFC3339),
					})
				}
			},
			OnToolStart: func(tc agent.ContentBlock, def agent.ToolDef) {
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
				title, toolKind, toolProvider, filePath := resolveNativeToolBlockMeta(ctx, tc.Name, tc.Arguments, def.Kind)
				subRec.Emit(model.StreamEvent{
					Type:     evType,
					ThreadID: subThreadID,
					Block: &model.TurnBlock{
						ID:           getSubBlockID(tc.ID),
						Kind:         blkKind,
						Title:        title,
						Status:       "running",
						ToolName:     tc.Name,
						ToolCallID:   tc.ID,
						Command:      cmdPreview,
						FilePath:     filePath,
						ToolKind:     toolKind,
						ToolProvider: toolProvider,
					},
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			},
			OnToolProgress: func(tc agent.ContentBlock, stdout, stderr string) {
				if tc.Name != "bash" {
					return
				}
				var m map[string]any
				_ = json.Unmarshal(tc.Arguments, &m)
				cmdPreview, _ := m["command"].(string)
				subRec.Emit(model.StreamEvent{
					Type:     "terminal",
					ThreadID: subThreadID,
					Block: &model.TurnBlock{
						ID:         getSubBlockID(tc.ID),
						Kind:       model.BlockTerminal,
						Title:      agent.ToolDisplayTitleCtx(ctx, tc.Name, tc.Arguments),
						Status:     "running",
						ToolName:   tc.Name,
						ToolCallID: tc.ID,
						Command:    cmdPreview,
						Stdout:     stdout,
						Stderr:     stderr,
						ToolKind:   model.ToolKindExecute,
					},
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			},
			OnToolEnd: func(tc agent.ContentBlock, def agent.ToolDef, out agent.ToolOutput) {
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
				rawOutText := out.Text()
				content := rawOutText
				if out.DiffPreview != "" {
					content = out.DiffPreview
				}
				if blkKind == model.BlockTerminal && (out.Stdout != "" || out.Stderr != "") {
					content = ""
				}
				title, toolKind, toolProvider, filePath := resolveNativeToolBlockMeta(ctx, tc.Name, tc.Arguments, def.Kind)
				var inputMap map[string]any
				if len(tc.Arguments) > 0 {
					_ = json.Unmarshal(tc.Arguments, &inputMap)
				}
				subRec.Emit(model.StreamEvent{
					Type:     evType,
					ThreadID: subThreadID,
					Block: &model.TurnBlock{
						ID:           getSubBlockID(tc.ID),
						Kind:         blkKind,
						Title:        title,
						Status:       status,
						ToolName:     tc.Name,
						ToolCallID:   tc.ID,
						Content:      truncateStr(content, 4000),
						Command:      cmdPreview,
						FilePath:     filePath,
						Stdout:       out.Stdout,
						Stderr:       out.Stderr,
						ExitCode:     out.ExitCode,
						ToolKind:     toolKind,
						ToolProvider: toolProvider,
						ToolPreview:  extractToolPreview(tc.Name, "", inputMap, rawOutText, status),
					},
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			},
		}
	}

	subCallbacks.OnBeforeTool = func(tCtx context.Context, tc agent.ContentBlock, def agent.ToolDef, mode model.AccessMode) agent.BeforeToolDecision {
		var inputMap map[string]any
		_ = json.Unmarshal(tc.Arguments, &inputMap)
		hookOut := parentReq.runHook(tCtx, HookInvocation{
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
		if !parentReq.IsStaff && def.Mutating && mode == model.AccessDefaultPermissions && parentReq.hasApprovalHandler() {
			tar := buildNativeApprovalRequest(tCtx, parentReq, tc, def, inputMap)
			if role != "" {
				tar.Title = fmt.Sprintf("[Subagent: %s] %s", role, tar.Title)
			}
			outcome, aErr := parentReq.requestApproval(tCtx, tar)
			if aErr != nil {
				return agent.BeforeToolDecision{Allowed: false, Reason: fmt.Sprintf("Approval error: %v", aErr)}
			}
			if !outcome.Allowed() {
				return agent.BeforeToolDecision{Allowed: false, Reason: denialMessage(tCtx, outcome.Reason)}
			}
		}
		if def.Mutating {
			parentReq.waitPreTurnSnapshot()
		}
		return agent.BeforeToolDecision{Allowed: true}
	}
	subCallbacks.OnAfterTool = func(tCtx context.Context, tc agent.ContentBlock, _ agent.ToolDef, out agent.ToolOutput) {
		var inputMap map[string]any
		_ = json.Unmarshal(tc.Arguments, &inputMap)
		parentReq.runHook(tCtx, HookInvocation{
			Event:      "PostToolUse",
			ToolName:   tc.Name,
			ToolInput:  inputMap,
			ToolOutput: out.Text(),
			IsError:    out.IsError,
		})
	}

	workerBaseURL := parentReq.BaseURL
	workerAPIKey := parentReq.APIKey
	workerHeaders := parentReq.Headers
	if parentReq.ResolveEndpoint != nil && (subProvider != parentReq.Provider || subCustomID != parentReq.CustomProviderID) {
		if ep, epErr := parentReq.ResolveEndpoint(subProvider, subCustomID); epErr == nil {
			workerBaseURL = ep.BaseURL
			workerAPIKey = ep.APIKey
			workerHeaders = ep.Headers
		}
	}

	subAccountID := ""
	res, err := agent.RunLoop(ctx, agent.LoopConfig{
		Stream: a.recordingStreamFn(parentReq.DataRoot, "subagent", subAccountID),
		BaseRequest: agent.LLMRequest{
			Provider:         subProvider,
			WireModel:        subWire,
			CustomProviderID: subCustomID,
			CustomProtocol:   subCustomProto,
			BaseURL:          workerBaseURL,
			APIKey:           workerAPIKey,
			Headers:          workerHeaders,
			MemberID:         parentReq.MemberID,
			ThreadID:         parentReq.ThreadID,
			SessionID:        subSess.ID,
			SystemPrompt:     subStaticPrompt,
			DynamicContext:   subDynamicCtx,
			ReasoningEffort:  subEffort,
		},
		Registry:                   subReg,
		ToolEnv:                    subEnv,
		AccessMode:                 subAccess,
		ContextWindow:              subWindow,
		AutoCompactEnabled:         subAutoCompact,
		AutoCompactThresholdPct:    subCompactPct,
		AutoCompactThresholdTokens: subCompactThresholdTokens,
		DynamicContextFunc: func(mode model.AccessMode) string {
			stepOpts := subPromptOpts
			stepOpts.AccessMode = mode
			stepOpts.Todos = subSess.Todos
			return agent.BuildDynamicContext(stepOpts)
		},
	}, subSess, agent.Message{
		Role:    agent.RoleUser,
		Content: []agent.ContentBlock{{Type: agent.BlockText, Text: task}},
	}, nil, subCallbacks)
	if err != nil {
		if subRec != nil {
			subRec.Finish("", err)
		}
		return "", err
	}
	if subRec != nil {
		subRec.Finish(res.ResponseText, nil)
	}
	if strings.TrimSpace(res.ResponseText) == "" {
		return "(subagent completed without text output)", nil
	}
	return res.ResponseText, nil
}

const historySummaryMarker = "<!-- morphcode:history-summary -->"

func formatMarkedHistorySummary(ctx context.Context, history string) string {
	header := i18n.T(ctx, "[이전 대화]", "[Previous Conversation]")
	return historySummaryMarker + "\n" + header + "\n" + strings.TrimSpace(history)
}

func hasHistorySummaryMarker(m agent.Message) bool {
	if m.Role != agent.RoleUser {
		return false
	}
	for _, b := range m.Content {
		if b.Type == agent.BlockText && strings.Contains(b.Text, historySummaryMarker) {
			return true
		}
	}
	return false
}

func hasCrossModelDeltaPrefix(prompt string) bool {
	trimmed := strings.TrimSpace(prompt)
	return strings.HasPrefix(trimmed, "[이전 세션 이후 다른 모델에서 진행된 대화 요약]") ||
		strings.HasPrefix(trimmed, "[Summary of conversation with another model since previous session]")
}

func sessionHasHistorySummary(sess *agent.Session) bool {
	if sess == nil {
		return false
	}
	for _, m := range sess.Messages {
		if hasHistorySummaryMarker(m) {
			return true
		}
	}
	return false
}

func lastAssistantOrigin(sess *agent.Session) (model.Provider, string) {
	if sess == nil {
		return "", ""
	}
	for i := len(sess.Messages) - 1; i >= 0; i-- {
		m := sess.Messages[i]
		if m.Role == agent.RoleAssistant && (m.Provider != "" || m.ModelID != "") {
			return m.Provider, m.ModelID
		}
	}
	return "", ""
}

// removePriorHistorySummaries drops any earlier RoleUser message carrying historySummaryMarker
// (or strips only the marked text block if mixed with regular user text) so repeated cross-model
// switches do not stack stale multi-kilobyte summaries.
func removePriorHistorySummaries(sess *agent.Session) int {
	if sess == nil || len(sess.Messages) == 0 {
		return 0
	}
	removed := 0
	out := make([]agent.Message, 0, len(sess.Messages))
	for _, m := range sess.Messages {
		if !hasHistorySummaryMarker(m) {
			out = append(out, m)
			continue
		}
		var kept []agent.ContentBlock
		hasNonSummaryText := false
		for _, b := range m.Content {
			if b.Type == agent.BlockText && strings.Contains(b.Text, historySummaryMarker) {
				continue
			}
			if b.Type == agent.BlockText && strings.TrimSpace(b.Text) != "" {
				hasNonSummaryText = true
			}
			kept = append(kept, b)
		}
		removed++
		if hasNonSummaryText {
			cp := m
			cp.Content = kept
			out = append(out, cp)
		}
	}
	if removed > 0 {
		sess.Messages = out
		sess.ResetContextTracking()
	}
	return removed
}

func injectHistorySummaryMessage(ctx context.Context, sess *agent.Session, summary string, historyImages []model.ImageInput) {
	if sess == nil || strings.TrimSpace(summary) == "" {
		return
	}
	removePriorHistorySummaries(sess)

	existingImages := make(map[string]struct{})
	for _, m := range sess.Messages {
		for _, b := range m.Content {
			if b.Type == agent.BlockImage && b.Data != "" {
				existingImages[b.Data] = struct{}{}
			}
		}
	}
	blocks := make([]agent.ContentBlock, 0, 1+len(historyImages))
	blocks = append(blocks, agent.ContentBlock{
		Type: agent.BlockText,
		Text: formatMarkedHistorySummary(ctx, summary),
	})
	for _, img := range historyImages {
		if b64, mt, ok := encodeImageBase64(img); ok {
			if _, dup := existingImages[b64]; dup {
				continue
			}
			existingImages[b64] = struct{}{}
			blocks = append(blocks, agent.ContentBlock{
				Type:     agent.BlockImage,
				MimeType: mt,
				Data:     b64,
			})
		}
	}
	sess.Messages = append(sess.Messages, agent.Message{
		Role:    agent.RoleUser,
		Content: blocks,
	})
}

// WorkerModelEntry describes one concrete worker model accepted by `subagent` and `run_worker`.
type WorkerModelEntry struct {
	ID       string
	Name     string
	Provider model.Provider
	Wire     string
	Custom   bool
	Aliases  []string
}

var builtinWorkerModels = []WorkerModelEntry{
	{
		ID:       "claude/claude-opus-5-5",
		Name:     "Claude Opus 5.5",
		Provider: model.ProviderClaude,
		Wire:     "claude-opus-5-5",
		Aliases: []string{
			"claude-opus-4-5", "claude/claude-opus-4-5",
			"claude-opus-4-6", "claude/claude-opus-4-6",
			"claude-opus-4-7", "claude/claude-opus-4-7",
			"claude-opus-4-8", "claude/claude-opus-4-8",
		},
	},
	{
		ID:       "claude/claude-sonnet-5-5",
		Name:     "Claude Sonnet 5.5",
		Provider: model.ProviderClaude,
		Wire:     "claude-sonnet-5-5",
		Aliases: []string{
			"claude-sonnet-4-5", "claude/claude-sonnet-4-5",
			"claude-sonnet-4-6", "claude/claude-sonnet-4-6",
		},
	},
	{
		ID:       "claude/claude-fable-5-2",
		Name:     "Claude Fable 5.2",
		Provider: model.ProviderClaude,
		Wire:     "claude-fable-5-2",
	},
	{
		ID:       "codex/gpt-6.3-astra",
		Name:     "GPT-6.3 Astra",
		Provider: model.ProviderCodex,
		Wire:     "gpt-6.3-astra",
	},
	{
		ID:       "codex/gpt-6.2-sol",
		Name:     "GPT-6.2 Sol",
		Provider: model.ProviderCodex,
		Wire:     "gpt-6.2-sol",
	},
	{
		ID:       "agy/gemini-4-neon-low",
		Name:     "Gemini 4 Neon Low",
		Provider: model.ProviderAgy,
		Wire:     "gemini-4-neon-low",
	},
	{
		ID:       "agy/gemini-4-neon-medium",
		Name:     "Gemini 4 Neon",
		Provider: model.ProviderAgy,
		Wire:     "gemini-4-neon-medium",
		Aliases:  []string{"gemini-4-neon", "agy/gemini-4-neon", "Gemini 4 Neon Medium"},
	},
	{
		ID:       "agy/gemini-4-neon-high",
		Name:     "Gemini 4 Neon High",
		Provider: model.ProviderAgy,
		Wire:     "gemini-4-neon-high",
	},
	{
		ID:       "agy/gemini-4-neon-xhigh",
		Name:     "Gemini 4 Neon XHigh",
		Provider: model.ProviderAgy,
		Wire:     "gemini-4-neon-xhigh",
	},
	{
		ID:       "agy/gemini-helium-low",
		Name:     "Gemini Helium Low",
		Provider: model.ProviderAgy,
		Wire:     "gemini-helium-low",
	},
	{
		ID:       "agy/gemini-helium-medium",
		Name:     "Gemini Helium Medium",
		Provider: model.ProviderAgy,
		Wire:     "gemini-helium-medium",
	},
	{
		ID:       "agy/gemini-helium-high",
		Name:     "Gemini Helium",
		Provider: model.ProviderAgy,
		Wire:     "gemini-helium-high",
		Aliases:  []string{"gemini-helium", "agy/gemini-helium", "Gemini Helium High"},
	},
	{
		ID:       "agy/gemini-helium-xhigh",
		Name:     "Gemini Helium XHigh",
		Provider: model.ProviderAgy,
		Wire:     "gemini-helium-xhigh",
	},
	{
		ID:       "agy/gemini-3.8-flash-low",
		Name:     "Gemini 3.8 Flash Low",
		Provider: model.ProviderAgy,
		Wire:     "gemini-3.8-flash-low",
	},
	{
		ID:       "agy/gemini-3.8-flash-medium",
		Name:     "Gemini 3.8 Flash Medium",
		Provider: model.ProviderAgy,
		Wire:     "gemini-3.8-flash-medium",
	},
	{
		ID:       "agy/gemini-3.8-flash-high",
		Name:     "Gemini 3.8 Flash",
		Provider: model.ProviderAgy,
		Wire:     "gemini-3.8-flash-high",
		Aliases:  []string{"gemini-3.8-flash", "agy/gemini-3.8-flash", "Gemini 3.8 Flash High"},
	},
	{
		ID:       "agy/gemini-3.8-flash-xhigh",
		Name:     "Gemini 3.8 Flash XHigh",
		Provider: model.ProviderAgy,
		Wire:     "gemini-3.8-flash-xhigh",
	},
	{
		ID:       "agy/gemini-pro-orchestrator-neon",
		Name:     "Gemini Pro Orchestrator Neon",
		Provider: model.ProviderAgy,
		Wire:     "gemini-pro-orchestrator-neon",
	},
	{
		ID:       "deepseek/deepseek-v4.1-flash-ultrafast",
		Name:     "DeepSeek Ultrafast",
		Provider: model.ProviderDeepSeek,
		Wire:     "deepseek/deepseek-v4.1-flash-ultrafast",
		Aliases:  []string{"deepseek-v4.1-flash-ultrafast"},
	},
	{
		ID:       "deepseek/deepseek-v4.1-flash-eco",
		Name:     "DeepSeek Eco",
		Provider: model.ProviderDeepSeek,
		Wire:     "deepseek/deepseek-v4.1-flash-eco",
		Aliases:  []string{"deepseek-v4.1-flash-eco"},
	},
}

// BuiltinWorkerModels returns a copy of the canonical built-in worker model catalog.
func BuiltinWorkerModels() []WorkerModelEntry {
	out := make([]WorkerModelEntry, len(builtinWorkerModels))
	copy(out, builtinWorkerModels)
	return out
}

// IsVirtualWorkerModel reports whether id refers to a virtual routing alias rather than a concrete worker model.
func IsVirtualWorkerModel(id string) bool {
	low := strings.ToLower(strings.TrimSpace(id))
	return low == "" || low == "auto" || low == "combo/auto" || low == model.ModelOrchestrator
}

// CanonicalWorkerModelIDs returns the primary canonical worker model IDs for error reporting.
func CanonicalWorkerModelIDs(extra ...WorkerModelEntry) []string {
	primary := []string{
		"claude/claude-opus-5-5",
		"claude/claude-sonnet-5-5",
		"claude/claude-fable-5-2",
		"codex/gpt-6.3-astra",
		"codex/gpt-6.2-sol",
		"agy/gemini-4-neon-medium",
		"agy/gemini-4-neon-high",
		"agy/gemini-4-neon-xhigh",
		"agy/gemini-helium-high",
		"agy/gemini-3.8-flash-high",
		"deepseek/deepseek-v4.1-flash-eco",
		"deepseek/deepseek-v4.1-flash-ultrafast",
	}
	seen := make(map[string]bool, len(primary)+len(extra))
	for _, id := range primary {
		seen[strings.ToLower(id)] = true
	}
	for _, e := range extra {
		id := strings.TrimSpace(e.ID)
		if id == "" || IsVirtualWorkerModel(id) {
			continue
		}
		low := strings.ToLower(id)
		if !seen[low] {
			seen[low] = true
			primary = append(primary, id)
		}
	}
	return primary
}

func isHallucinatedVendorPrefix(prefix string) bool {
	switch strings.ToLower(strings.TrimSpace(prefix)) {
	case "anthropic", "openai", "google", "gemini", "meta", "xai", "mistral", "cohere", "bedrock", "vertex", "azure":
		return true
	default:
		return false
	}
}

// ResolveWorkerModel validates and normalizes a worker model override (canonical ID, bare wire ID,
// display name, or supported alias) against the built-in catalog plus any dynamic extra models
// (live AGY models or registered custom providers). Unknown built-in or hallucinated model IDs fail
// fast locally with an error listing valid canonical model IDs.
func ResolveWorkerModel(raw string, extra ...WorkerModelEntry) (model.Provider, string, string, bool, error) {
	s := strings.TrimSpace(raw)
	if s == "" {
		return "", "", "", false, nil
	}
	validList := strings.Join(CanonicalWorkerModelIDs(extra...), ", ")
	if IsVirtualWorkerModel(s) {
		return "", "", "", false, fmt.Errorf("virtual model %q cannot be assigned to a worker; valid models: %s", s, validList)
	}

	catalog := make([]WorkerModelEntry, 0, len(builtinWorkerModels)+len(extra))
	catalog = append(catalog, builtinWorkerModels...)
	catalog = append(catalog, extra...)

	// Pass 1: exact canonical ID, bare wire ID (for built-ins), or explicit alias match.
	for _, entry := range catalog {
		if strings.EqualFold(entry.ID, s) {
			if entry.Custom {
				return "", "", entry.ID, true, nil
			}
			wire := entry.Wire
			if wire == "" {
				_, wire = router.ResolveModelProvider(entry.ID, "")
			}
			prov := entry.Provider
			if prov == "" {
				prov, _ = router.ResolveModelProvider(entry.ID, "")
			}
			return prov, wire, canonicalWorkerModelID(prov, wire), false, nil
		}
		if !entry.Custom && entry.Wire != "" && strings.EqualFold(entry.Wire, s) {
			return entry.Provider, entry.Wire, canonicalWorkerModelID(entry.Provider, entry.Wire), false, nil
		}
		for _, alias := range entry.Aliases {
			if strings.EqualFold(alias, s) {
				if entry.Custom {
					return "", "", entry.ID, true, nil
				}
				return entry.Provider, entry.Wire, canonicalWorkerModelID(entry.Provider, entry.Wire), false, nil
			}
		}
	}

	// Pass 2: unambiguous display-name match across built-in and extra catalog entries.
	var matchedEntry *WorkerModelEntry
	matchedIDs := make(map[string]struct{})
	for i := range catalog {
		entry := &catalog[i]
		name := strings.TrimSpace(entry.Name)
		if name != "" && strings.EqualFold(name, s) {
			matchedEntry = entry
			matchedIDs[strings.ToLower(entry.ID)] = struct{}{}
		}
	}
	if len(matchedIDs) == 1 && matchedEntry != nil {
		if matchedEntry.Custom {
			return "", "", matchedEntry.ID, true, nil
		}
		wire := matchedEntry.Wire
		prov := matchedEntry.Provider
		if prov == "" || wire == "" {
			prov, wire = router.ResolveModelProvider(matchedEntry.ID, "")
		}
		return prov, wire, canonicalWorkerModelID(prov, wire), false, nil
	}

	// Pass 3: classify remaining slash-delimited inputs.
	if left, right, ok := strings.Cut(s, "/"); ok {
		leftTrim := strings.TrimSpace(left)
		rightTrim := strings.TrimSpace(right)
		if leftTrim == "" || rightTrim == "" {
			return "", "", "", false, fmt.Errorf("incomplete worker model %q; valid models: %s", s, validList)
		}
		if router.IsBuiltinModelPrefix(leftTrim) || isHallucinatedVendorPrefix(leftTrim) {
			return "", "", "", false, fmt.Errorf("unknown worker model %q; valid models: %s", s, validList)
		}
		// User-registered custom provider model (e.g. via cloud relay where local registry may be empty).
		return "", "", leftTrim + "/" + rightTrim, true, nil
	}

	return "", "", "", false, fmt.Errorf("unknown worker model %q; valid models: %s", s, validList)
}

func (o *Orchestrator) extraWorkerModels() []WorkerModelEntry {
	if o == nil {
		return nil
	}
	var extra []WorkerModelEntry
	if o.Providers != nil {
		for _, cp := range o.Providers.List() {
			if !cp.Enabled {
				continue
			}
			for _, cm := range cp.Models {
				id := strings.TrimSpace(cp.ID) + "/" + strings.TrimSpace(cm.ID)
				extra = append(extra, WorkerModelEntry{
					ID:     id,
					Name:   strings.TrimSpace(cm.Name),
					Custom: true,
				})
			}
		}
	}
	if agyAd, ok := o.Adapters[model.ProviderAgy].(*AgyACPAdapter); ok && agyAd != nil {
		for _, mid := range agyAd.AvailableModels() {
			mid = strings.TrimSpace(mid)
			if mid == "" {
				continue
			}
			extra = append(extra, WorkerModelEntry{
				ID:       "agy/" + mid,
				Provider: model.ProviderAgy,
				Wire:     mid,
			})
		}
	}
	return extra
}

func canonicalWorkerModelID(provider model.Provider, wire string) string {
	if provider == model.ProviderDeepSeek && strings.HasPrefix(strings.ToLower(wire), "deepseek/") {
		return wire
	}
	return string(provider) + "/" + wire
}

func parseSubagentModelOverride(raw string) (model.Provider, string, bool, error) {
	p, w, _, custom, err := ResolveWorkerModel(raw)
	return p, w, custom, err
}

func parseSubagentModelOverrideWithExtra(raw string, extra []WorkerModelEntry) (model.Provider, string, string, bool, error) {
	return ResolveWorkerModel(raw, extra...)
}

func resolveSubagentEffort(subReq agent.SubagentRequest, parentReq TurnRequest, subProvider model.Provider, subWire string, explicitModel bool) (model.ReasoningEffort, error) {
	if raw := strings.ToLower(strings.TrimSpace(subReq.EffortOverride)); raw != "" {
		eff := model.ReasoningEffort(raw)
		if !eff.Valid() {
			return "", fmt.Errorf("invalid worker effort %q; valid values are low, medium, high, xhigh, max", subReq.EffortOverride)
		}
		return eff, nil
	}
	if explicitModel && subProvider == model.ProviderAgy {
		if tier, ok := explicitAgyTier(subWire); ok {
			return tier, nil
		}
	}
	if parentReq.WorkerEffort != "" {
		return parentReq.WorkerEffort, nil
	}
	return parentReq.ReasoningEffort, nil
}

func resolveWorkerWorkspacePath(parentWorkspace, override string) (string, error) {
	trimmed := strings.TrimSpace(override)
	if trimmed == "" {
		return parentWorkspace, nil
	}
	base := strings.TrimSpace(parentWorkspace)
	if base == "" {
		return "", fmt.Errorf("workspace_path override requires a thread workspace")
	}
	baseAbs, err := filepath.Abs(base)
	if err != nil {
		return "", fmt.Errorf("resolve thread workspace: %w", err)
	}
	baseReal, err := filepath.EvalSymlinks(baseAbs)
	if err != nil {
		return "", fmt.Errorf("resolve thread workspace: %w", err)
	}
	cand := trimmed
	if !filepath.IsAbs(cand) {
		cand = filepath.Join(baseAbs, cand)
	}
	candAbs, err := filepath.Abs(cand)
	if err != nil {
		return "", fmt.Errorf("resolve workspace_path %q: %w", override, err)
	}
	candReal, err := filepath.EvalSymlinks(candAbs)
	if err != nil {
		return "", fmt.Errorf("workspace_path %q does not exist: %w", override, err)
	}
	info, err := os.Stat(candReal)
	if err != nil || !info.IsDir() {
		return "", fmt.Errorf("workspace_path %q is not a directory", override)
	}
	if isWithinDir(baseReal, candReal) {
		return candReal, nil
	}
	if isSameGitRepositoryWorktree(baseReal, candReal) {
		return candReal, nil
	}
	return "", fmt.Errorf("workspace_path %q must stay within the thread workspace or a sibling git worktree of the same repository", override)
}

func isWithinDir(root, candidate string) bool {
	rel, err := filepath.Rel(root, candidate)
	return err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func isSameGitRepositoryWorktree(parentReal, candReal string) bool {
	parentCommon, ok := gitCommonDir(parentReal)
	if !ok {
		return false
	}
	candCommon, ok := gitCommonDir(candReal)
	if !ok || candCommon != parentCommon {
		return false
	}
	for _, wt := range gitWorktreeRoots(parentReal) {
		if isWithinDir(wt, candReal) {
			return true
		}
	}
	return false
}

func gitCommonDir(dir string) (string, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	insideOut, err := exec.CommandContext(ctx, "git", "-C", dir, "rev-parse", "--is-inside-work-tree").Output()
	if err != nil || strings.TrimSpace(string(insideOut)) != "true" {
		return "", false
	}
	out, err := exec.CommandContext(ctx, "git", "-C", dir, "rev-parse", "--git-common-dir").Output()
	if err != nil {
		return "", false
	}
	common := strings.TrimSpace(string(out))
	if common == "" {
		return "", false
	}
	if !filepath.IsAbs(common) {
		common = filepath.Join(dir, common)
	}
	abs, err := filepath.Abs(common)
	if err != nil {
		return "", false
	}
	if realPath, err := filepath.EvalSymlinks(abs); err == nil {
		return filepath.Clean(realPath), true
	}
	return filepath.Clean(abs), true
}

func gitWorktreeRoots(dir string) []string {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	out, err := exec.CommandContext(ctx, "git", "-C", dir, "worktree", "list", "--porcelain").Output()
	if err != nil {
		return nil
	}
	var roots []string
	for _, line := range strings.Split(string(out), "\n") {
		if !strings.HasPrefix(line, "worktree ") {
			continue
		}
		p := strings.TrimSpace(strings.TrimPrefix(line, "worktree "))
		if p == "" {
			continue
		}
		abs, err := filepath.Abs(p)
		if err != nil {
			continue
		}
		if realPath, err := filepath.EvalSymlinks(abs); err == nil {
			roots = append(roots, filepath.Clean(realPath))
		} else {
			roots = append(roots, filepath.Clean(abs))
		}
	}
	return roots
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
	var sessID string
	a.mu.Lock()
	if entry := a.sessions[threadID]; entry != nil && entry.sess != nil {
		sessID = entry.sess.ID
	}
	delete(a.sessions, threadID)
	a.mu.Unlock()
	if sessID != "" {
		a.evictPinnedPromptsForSession(sessID)
		a.closeBgJobsForSession(sessID)
	}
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
			evicted := a.putSessionLocked(req.ThreadID, forked)
			a.mu.Unlock()
			a.cleanupEvictedSessions(evicted)
			return newID, nil
		}
	}
	// Fallback to in-memory copy if session hasn't flushed to disk yet. A side chat forks a session its thread may be
	// running right now, which the copy would race, so it replays the conversation instead.
	if req.SideChat {
		return "", ErrForkUnsupported
	}
	var evicted []string
	found := false
	a.mu.Lock()
	for _, entry := range a.sessions {
		if entry != nil && entry.sess != nil && entry.sess.ID == sourceSessionID {
			cp := entry.sess.Clone(newID, req.ThreadID)
			evicted = a.putSessionLocked(req.ThreadID, cp)
			if store != nil {
				_ = store.Save(cp)
			}
			found = true
			break
		}
	}
	a.mu.Unlock()
	if found {
		a.cleanupEvictedSessions(evicted)
		return newID, nil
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
	preTokens := agent.EstimateMessagesTokens(sess.Messages)
	compactAccountID := ""
	compacted, summary, err := agent.CompactMessages(ctx, a.recordingStreamFn(req.DataRoot, "compact", compactAccountID), baseReq, sess.Messages, 6)
	if err != nil {
		return nil, err
	}
	if summary == "" {
		return &CompactResult{}, nil
	}
	sess.Messages = compacted
	sess.CompactionCount++
	sess.ResetContextTracking()
	if store != nil {
		_ = store.Save(sess)
	}
	postTokens := agent.EstimateMessagesTokens(sess.Messages)
	window := req.CustomContextWindow
	if window <= 0 {
		window = ContextWindowForModel(turnModelID(req))
	}
	return &CompactResult{
		PreTokens:  preTokens,
		PostTokens: postTokens,
		Usage: &model.TokenUsage{
			ContextTokens: postTokens,
			ContextWindow: window,
		},
	}, nil
}

func resolveNativeAutoCompact(req TurnRequest, modelID string, customWindow int64) (window int64, enabled bool, thresholdTokens int64, thresholdPct int) {
	window = customWindow
	if window <= 0 {
		window = ContextWindowForModel(modelID)
	}
	enabled = req.AutoCompactEnabled == nil || *req.AutoCompactEnabled
	thresholdPct = 80
	if req.AutoCompactTokens > 0 && window > 0 {
		thresholdTokens = MorphAutoCompactThreshold(req.AutoCompactTokens, window)
	} else if econ := DefaultAutoCompactThresholdTokens(modelID); econ > 0 && window > 0 {
		if econ < window*int64(thresholdPct)/100 {
			thresholdTokens = econ
		}
	}
	return window, enabled, thresholdTokens, thresholdPct
}

// SupportsDeferredPreTurnSnapshot reports that NativeAdapter waits for the pre-turn workspace snapshot
// right before the first mutating tool (or subagent) executes, eliminating blocking before first LLM TTFT.
func (a *NativeAdapter) SupportsDeferredPreTurnSnapshot() bool { return true }

func (a *NativeAdapter) Close() error {
	a.mu.Lock()
	a.sessions = make(map[string]*cachedNativeSession)
	a.steers = make(map[string]*agent.SteerQueue)
	pool := a.stdioPool
	a.mu.Unlock()
	a.clearPinnedPrompts()
	a.closeAllSessionBgJobs()
	if pool != nil {
		pool.Close()
	}
	return nil
}
