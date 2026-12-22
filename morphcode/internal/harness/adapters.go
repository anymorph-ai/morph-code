package harness

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"mime"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

// ToolApprovalRequest describes an interactive tool/command/file-change approval requested
// by a running official CLI (`codex app-server` or `claude`).
type ToolApprovalRequest struct {
	ThreadID   string
	ProjectID  string
	MemberID   string
	Target     model.ExecutionTarget
	ActionKind string // tool_command, tool_file_change, tool_execution, plan_approval
	// ToolName is the CLI's own name of the tool, such as "Bash" or "Edit", for the member's permission rules.
	ToolName string
	Title    string
	Summary  string
	Payload  string
	// CommandPreview is the command a tool_command runs, DiffPreview the change a tool_file_change makes, and
	// CommandPrefix the reusable prefix an allowlist rule would save (see CommandPrefixOf).
	CommandPreview string
	DiffPreview    string
	CommandPrefix  string
	// PlanContent is the Markdown plan a plan_approval asks the member to approve.
	PlanContent string
}

type ApprovalHandlerFunc func(ctx context.Context, req ToolApprovalRequest) (model.ApprovalDecision, error)

// UserQuestionRequest describes a structured multi-choice / free-text question raised by a running
// official CLI (`codex app-server` item/tool/requestUserInput or `claude`).
type UserQuestionRequest struct {
	ThreadID  string
	ProjectID string
	MemberID  string
	Title     string
	Message   string
	Questions []model.QuestionItem
}

type QuestionHandlerFunc func(ctx context.Context, req UserQuestionRequest) (model.QuestionResponse, error)

type TurnRequest struct {
	MemberID        string
	ProjectID       string
	WorkspacePath   string
	ThreadID        string
	Prompt          string
	Images          []model.ImageInput
	ModelID             string
	Provider            model.Provider
	WireModel           string
	CustomProviderID    string
	CustomProtocol      model.CustomProviderProtocol
	CustomContextWindow int64
	ExecutionTarget     model.ExecutionTarget
	AccessMode          model.AccessMode
	ReasoningEffort     model.ReasoningEffort
	BaseURL             string
	APIKey              string
	Headers             map[string]string
	ResolveEndpoint     func(provider model.Provider, customID string) (router.EndpointConfig, error)
	DataRoot            string
	MCPConfigPath       string
	// HistorySummary is the thread's conversation before this request. An adapter puts it in front of the
	// prompt only when it starts a new provider session for the thread, after an edit, a restart or a handoff.
	HistorySummary string
	// HistoryImages are user-attached images from earlier messages in the thread. An adapter attaches them
	// before req.Images only when it starts a new provider session for the thread, mirroring HistorySummary.
	HistoryImages   []model.ImageInput
	ApprovalHandler ApprovalHandlerFunc
	// ApprovalFeedbackHandler is ApprovalHandler with the member's feedback, such as the reason for a denial.
	// Adapters prefer it when set.
	ApprovalFeedbackHandler ApprovalFeedbackHandlerFunc
	QuestionHandler         QuestionHandlerFunc
	// ProviderSessions are the thread's stored provider sessions keyed by provider. Dispatch picks the one of the
	// provider that runs the turn into ResumeSessionID.
	ProviderSessions map[string]string
	// ResumeSessionID is the provider session an adapter continues when it holds none for the thread in memory,
	// as after a daemon restart.
	ResumeSessionID string
	// OnSessionID is told about every provider session an adapter creates or discovers for the thread, so the
	// server can persist it.
	OnSessionID func(provider model.Provider, sessionID string, accountID string)
	// PluginsURL and PluginsToken reach an optional HTTP MCP server for one agent session.
	PluginsURL         string
	PluginsToken       string
	PluginsLocalThread string
	PluginsExpiresAt   time.Time
	PluginsRevision    string
	// WorkerMCPURL and WorkerMCPToken attach morphcode's loopback `morph-worker` MCP server on official-CLI turns.
	WorkerMCPURL   string
	WorkerMCPToken string
	// Local auto-memory loopback MCP wiring shared across harnesses.
	MemoryMCPURL   string
	MemoryMCPToken string
	// Native Morph Swarm loopback MCP server wiring shared across harnesses.
	SwarmMCPURL   string
	SwarmMCPToken string
	// Native Morph Figma Desktop bridge loopback MCP server wiring shared across harnesses.
	FigmaMCPURL   string
	FigmaMCPToken string
	// NetworkSandbox is the user's network mode for the agent: inherit, restricted or open.
	NetworkSandbox string
	// AutoCompactEnabled and AutoCompactTokens mirror the user's harness auto-compaction settings so the
	// official CLIs enforce them natively rather than resetting sessions externally.
	AutoCompactEnabled *bool
	AutoCompactTokens  int64
	// ServiceTier selects the provider's speed tier when supported (e.g. Codex "fast" or "default").
	ServiceTier string
	// HookRunner runs project/user HarnessHooks for PreToolUse, PostToolUse, Notification, and Stop events.
	HookRunner HookRunnerFunc
	// ProviderHarnesses maps providers ("claude", "codex") to "morphcode" (built-in Go Morph Harness)
	// or "native" (official provider CLI).
	ProviderHarnesses map[string]string
	// IsOrchestrator marks a turn triggered via the selectable "orchestrator" model.
	IsOrchestrator bool
	// Unattended marks a scheduled/background turn where no user is watching interactively to answer questions.
	Unattended         bool
	OrchestratorModel  string
	WorkerDefaultModel string
	WorkerEffort       model.ReasoningEffort
	WorkerHarnesses    map[string]string
	// ExtraWorkerModels carries live AGY and enabled custom-provider models for pre-flight worker model validation.
	ExtraWorkerModels []WorkerModelEntry
	// DispatchWorker is injected by Orchestrator so morphcode's subagent tool can spawn local worker turns.
	DispatchWorker func(ctx context.Context, req TurnRequest) (*TurnResult, error)
	// WorkerEmit receives live stream events when DispatchWorker runs a subagent turn.
	WorkerEmit EmitFunc
	// SubagentRecorder creates a hidden read-only ThreadKindSubagent child thread for delegated subagents.
	SubagentRecorder SubagentRecorder
	// OnSubagentLinked notifies the parent turn as soon as a subagent thread is created for a tool call.
	OnSubagentLinked SubagentLinkFunc
	// ScheduleOps connects morphcode's built-in schedule_create / schedule_list / schedule_delete tools
	// directly to the daemon's unified persistent scheduler.
	ScheduleOps agent.ScheduleOps
	// RenameThread renames this turn's thread (built-in `rename_thread` tool and the `morph-worker` MCP copy).
	RenameThread func(ctx context.Context, title string) (string, error)
	// ThreadOps reads the user's other threads (`read_thread` / `list_threads`).
	ThreadOps   agent.ThreadOps
	StartThread agent.ThreadStarter
	// OpenPreview starts or reuses the managed lightweight preview runtime and opens the Preview sidebar.
	OpenPreview agent.PreviewOpener
	// ProjectEnv holds the project's configured environment variables at turn start.
	// ProjectEnvProvider, when set, fetches the live map before every command so values synced mid-turn take effect immediately.
	ProjectEnv         map[string]string
	ProjectEnvProvider func() map[string]string
	// IsStaff is kept false in local Morph Code (reserved for tool scoping checks).
	IsStaff              bool
	SystemPromptOverride string
	// SideChat marks a side chat's turn: its provider session is a throwaway copy of the parent's, which an adapter
	// keeps out of the provider's own history where it can (Codex ephemeral threads).
	SideChat bool
	// IsSubagent marks a resumed subagent child turn: it cannot start threads or spawn nested subagents/workers.
	IsSubagent bool
	// UseExclusiveMCP tells turnMCPConfig to expose ONLY ExclusiveMCPServers.
	UseExclusiveMCP     bool
	ExclusiveMCPServers []MCPServerSpec
	// IsInternalMemory marks a background memory consolidation turn running in read-only isolated mode.
	IsInternalMemory bool
	// GlobalInstructions carries resolved global AGENTS.md/GEMINI.md rules across all harnesses.
	GlobalInstructions       string
	GlobalInstructionsSource string
	// IncludeAmbientHomeSkills allows the embedded Go harness to include ~/.codex/skills, ~/.claude/skills, and ~/.agents/skills.
	IncludeAmbientHomeSkills bool
	MemorySummaryPrompt      string
	MemoryReadOnly           bool
	MemoryDisabled           bool
	MemoryTeamOnly           bool
	MemoryPrefetchHints      string
	DisableCodexNativeMemory bool
	DisableClaudeAutoMemory  bool
	// SaveProjectEnv persists one or more project-scoped env vars.
	SaveProjectEnv func(values map[string]string, source string) error
	// WaitPreTurnSnapshot blocks until the asynchronous pre-turn workspace checkpoint snapshot settles.
	WaitPreTurnSnapshot func()
	// ForceFreshSession prevents reusing a cached per-thread worker session.
	ForceFreshSession bool
	// EphemeralSession runs the turn in an isolated one-off session without reading or persisting cached state.
	EphemeralSession bool
	// AutoContext carries thread history for Auto model routing when ModelID is "auto".
	AutoContext *AutoRouteContext
	// AutoDecision records the resolved Pareto Auto routing decision for this turn (read-only subagent offload).
	AutoDecision *model.AutoRoutingDecision
}

func (r TurnRequest) currentProjectEnv() map[string]string {
	if r.ProjectEnvProvider != nil {
		if live := r.ProjectEnvProvider(); len(live) > 0 {
			return live
		}
	}
	return r.ProjectEnv
}

// ClaudePermissionMode maps Morph Code access modes onto official Claude Code CLI `--permission-mode`.
func ClaudePermissionMode(mode model.AccessMode) string {
	switch mode {
	case model.AccessFullAccess:
		return "bypassPermissions"
	case model.AccessPlan:
		return "plan"
	default:
		return "acceptEdits"
	}
}

// CodexSandboxAndPolicy maps Morph Code access modes onto official `codex app-server` sandbox and approvalPolicy.
func CodexSandboxAndPolicy(mode model.AccessMode) (sandbox string, approvalPolicy string) {
	switch mode {
	case model.AccessFullAccess:
		return "danger-full-access", "never"
	case model.AccessPlan:
		return "read-only", "on-request"
	default:
		return "workspace-write", "on-request"
	}
}

type TurnResult struct {
	ResponseText         string
	EstimatedTokens      int64
	ActualModelID        string
	Provider             model.Provider
	SessionTitle         string
	RateLimited          bool
	ToolSteps            int
	ReadOnlyToolSteps    int
	CompletedToolSummary string
	// SessionID is the provider session the turn ran in.
	SessionID string
	// Usage is the turn's token usage with the thread's context size after it, when the provider reported it.
	Usage *model.TokenUsage
	// PlanApprovedClearContext reports that the member approved the plan in ApprovedPlan and asked for the
	// implementation to start in a new session, in TargetAccessMode, so the server starts that turn.
	PlanApprovedClearContext bool
	ApprovedPlan             string
	TargetAccessMode         model.AccessMode
	AutoDecision             *model.AutoRoutingDecision
}

type EmitFunc func(ev model.StreamEvent)

type Adapter interface {
	RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error)
	Close() error
}

// ErrSteerUnsupported reports that an adapter cannot add input to a running turn. The server then stops the
// provider call and continues the turn with the input in the same session.
var ErrSteerUnsupported = errors.New("adapter cannot add input to a running turn")

// Steerer is an adapter that adds input to a turn while it runs, as Codex's turn/steer does.
type Steerer interface {
	Steer(ctx context.Context, req TurnRequest, prompt string, images []model.ImageInput) error
}

// SessionResetter is an adapter that keeps a provider session per thread and can forget it, so the thread's
// next turn starts a new session from the history the server passes.
type SessionResetter interface {
	ResetThread(threadID string)
}

// PromptWithHistory puts the earlier conversation in front of a request, for a provider session that starts
// without it.
func PromptWithHistory(history, prompt string) string {
	return PromptWithHistoryCtx(context.Background(), history, prompt)
}

// PromptWithHistoryCtx puts the earlier conversation in front of a request using the language in ctx.
func PromptWithHistoryCtx(ctx context.Context, history, prompt string) string {
	if strings.TrimSpace(history) == "" {
		return prompt
	}
	return i18n.Tf(ctx, "[이전 대화]\n%s\n\n[요청]\n%s", "[Previous Conversation]\n%s\n\n[Request]\n%s", history, prompt)
}

// JSONRPCClient drives a persistent warm child process (such as `codex app-server`)
// over bidirectional line-delimited JSON-RPC 2.0 stdio so turns start without cold-boot latency
// and server->client approval requests are answered without deadlocking the read loop.
type JSONRPCClient struct {
	cmd       *exec.Cmd
	stdin     io.WriteCloser
	mu        sync.Mutex
	nextID    atomic.Int64
	pending   map[int64]chan rpcMessage
	notifyFn  func(method string, params json.RawMessage)
	requestFn func(id json.RawMessage, method string, params json.RawMessage)
	closed    chan struct{}
	closeErr  error
	stderrBuf *cappedBuffer
}

type cappedBuffer struct {
	mu  sync.Mutex
	max int
	buf []byte
}

func (b *cappedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.max <= 0 {
		b.max = 4096
	}
	b.buf = append(b.buf, p...)
	if len(b.buf) > b.max {
		b.buf = b.buf[len(b.buf)-b.max:]
	}
	return len(p), nil
}

func (b *cappedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return strings.TrimSpace(string(b.buf))
}

type rpcMessage struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      json.RawMessage `json:"id,omitempty"`
	Method  string          `json:"method,omitempty"`
	Params  json.RawMessage `json:"params,omitempty"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *rpcError       `json:"error,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func StartJSONRPCProcess(
	ctx context.Context,
	binary string,
	args []string,
	cwd string,
	env []string,
	onNotify func(string, json.RawMessage),
) (*JSONRPCClient, error) {
	return StartBidirectionalJSONRPCProcess(ctx, binary, args, cwd, env, onNotify, nil)
}

func StartBidirectionalJSONRPCProcess(
	ctx context.Context,
	binary string,
	args []string,
	cwd string,
	env []string,
	onNotify func(string, json.RawMessage),
	onRequest func(json.RawMessage, string, json.RawMessage),
) (*JSONRPCClient, error) {
	return StartBidirectionalJSONRPCProcessForMember(ctx, "", false, binary, args, cwd, env, onNotify, onRequest)
}

// StartBidirectionalJSONRPCProcessForMember starts a JSON-RPC child process.
func StartBidirectionalJSONRPCProcessForMember(
	ctx context.Context,
	_ string,
	_ bool,
	binary string,
	args []string,
	cwd string,
	env []string,
	onNotify func(string, json.RawMessage),
	onRequest func(json.RawMessage, string, json.RawMessage),
) (*JSONRPCClient, error) {
	cmd := exec.CommandContext(ctx, binary, args...)
	if cwd != "" {
		cmd.Dir = cwd
	}
	cmd.Env = SanitizeChildEnv(env)
	stdin, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	stderrBuf := &cappedBuffer{max: 4096}
	cmd.Stderr = stderrBuf
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	client := &JSONRPCClient{
		cmd:       cmd,
		stdin:     stdin,
		pending:   make(map[int64]chan rpcMessage),
		notifyFn:  onNotify,
		requestFn: onRequest,
		closed:    make(chan struct{}),
		stderrBuf: stderrBuf,
	}
	go client.readLoop(stdout)
	return client, nil
}

func (c *JSONRPCClient) SetRequestHandler(fn func(id json.RawMessage, method string, params json.RawMessage)) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.requestFn = fn
}

func hasValidRPCID(raw json.RawMessage) bool {
	trimmed := strings.TrimSpace(string(raw))
	return trimmed != "" && trimmed != "null"
}

func (c *JSONRPCClient) readLoop(r io.Reader) {
	defer func() {
		c.mu.Lock()
		for k := range c.pending {
			delete(c.pending, k)
		}
		c.mu.Unlock()
		close(c.closed)
	}()
	scanner := bufio.NewScanner(r)
	scanner.Buffer(make([]byte, 64*1024), 16*1024*1024)
	for scanner.Scan() {
		line := strings.TrimSpace(scanner.Text())
		if line == "" || !strings.HasPrefix(line, "{") {
			continue
		}
		var msg rpcMessage
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			continue
		}
		hasID := hasValidRPCID(msg.ID)
		if hasID && msg.Method != "" {
			// Server -> Client JSON-RPC Request (e.g. approval / permission request).
			// Dispatch in a goroutine so readLoop continues processing concurrently.
			c.mu.Lock()
			reqFn := c.requestFn
			c.mu.Unlock()
			idCopy := append(json.RawMessage(nil), msg.ID...)
			paramsCopy := append(json.RawMessage(nil), msg.Params...)
			if reqFn != nil {
				go reqFn(idCopy, msg.Method, paramsCopy)
			} else {
				_ = c.RespondError(idCopy, -32601, "client method handler not registered: "+msg.Method)
			}
			continue
		}
		if hasID {
			var intID int64
			if err := json.Unmarshal(msg.ID, &intID); err == nil {
				c.mu.Lock()
				ch, ok := c.pending[intID]
				if ok {
					delete(c.pending, intID)
				}
				c.mu.Unlock()
				if ok {
					ch <- msg
				}
			}
		} else if msg.Method != "" && c.notifyFn != nil {
			c.notifyFn(msg.Method, msg.Params)
		}
	}
	c.closeErr = scanner.Err()
	_ = c.cmd.Wait()
}

func (c *JSONRPCClient) Notify(method string, params any) error {
	var rawParams json.RawMessage
	if params != nil {
		var err error
		rawParams, err = json.Marshal(params)
		if err != nil {
			return err
		}
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	payload, _ := json.Marshal(rpcMessage{
		JSONRPC: "2.0",
		Method:  method,
		Params:  rawParams,
	})
	_, err := c.stdin.Write(append(payload, '\n'))
	return err
}

func (c *JSONRPCClient) Respond(id json.RawMessage, result any) error {
	rawRes, err := json.Marshal(result)
	if err != nil {
		return err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	payload, _ := json.Marshal(rpcMessage{
		JSONRPC: "2.0",
		ID:      id,
		Result:  rawRes,
	})
	_, writeErr := c.stdin.Write(append(payload, '\n'))
	return writeErr
}

func (c *JSONRPCClient) RespondError(id json.RawMessage, code int, message string) error {
	c.mu.Lock()
	defer c.mu.Unlock()
	payload, _ := json.Marshal(rpcMessage{
		JSONRPC: "2.0",
		ID:      id,
		Error:   &rpcError{Code: code, Message: message},
	})
	_, writeErr := c.stdin.Write(append(payload, '\n'))
	return writeErr
}

func (c *JSONRPCClient) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	id := c.nextID.Add(1)
	rawParams, err := json.Marshal(params)
	if err != nil {
		return nil, err
	}
	idRaw := json.RawMessage(strconv.FormatInt(id, 10))
	ch := make(chan rpcMessage, 1)
	c.mu.Lock()
	c.pending[id] = ch
	payload, _ := json.Marshal(rpcMessage{
		JSONRPC: "2.0",
		ID:      idRaw,
		Method:  method,
		Params:  rawParams,
	})
	_, writeErr := c.stdin.Write(append(payload, '\n'))
	if writeErr != nil {
		delete(c.pending, id)
	}
	c.mu.Unlock()
	if writeErr != nil {
		return nil, writeErr
	}
	defer func() {
		c.mu.Lock()
		delete(c.pending, id)
		c.mu.Unlock()
	}()

	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-c.closed:
		if detail := c.stderrBuf.String(); detail != "" {
			return nil, fmt.Errorf("rpc process exited unexpectedly: %s", detail)
		}
		return nil, fmt.Errorf("rpc process exited unexpectedly")
	case resp := <-ch:
		if resp.Error != nil {
			return nil, fmt.Errorf("rpc error %d: %s", resp.Error.Code, resp.Error.Message)
		}
		return resp.Result, nil
	}
}

func (c *JSONRPCClient) Close() error {
	_ = c.stdin.Close()
	if c.cmd.Process != nil {
		_ = c.cmd.Process.Kill()
	}
	return nil
}

// --- MCP Config Helpers for All 3 Official CLIs ---

// PluginsServerName is the MCP server name of optional HTTP plugins in every CLI.
const PluginsServerName = "morph-plugins"

// PluginsMCPModeHeader asks an HTTP MCP gateway for a client-appropriate tool list.
const PluginsMCPModeHeader = "X-Morph-MCP-Mode"

const pluginRefreshMargin = 2 * time.Hour

// pluginBinding tracks the MCP configuration revision a warm Codex or Agy session connected with.
type pluginBinding struct {
	expiresAt      time.Time
	revision       string
	workerEnabled  bool
	memoryEnabled  bool
	memoryReadOnly bool
	memoryTeamOnly bool
	swarmEnabled   bool
	figmaEnabled   bool
	figmaReadOnly  bool
}

func pluginBindingOf(req TurnRequest) pluginBinding {
	return pluginBinding{
		expiresAt:      req.PluginsExpiresAt,
		revision:       req.PluginsRevision,
		workerEnabled:  isWorkerMCPActive(req),
		memoryEnabled:  !req.IsStaff && !req.IsInternalMemory && req.MemoryMCPURL != "" && req.MemoryMCPToken != "",
		memoryReadOnly: req.MemoryReadOnly || req.AccessMode == model.AccessPlan,
		memoryTeamOnly: req.MemoryTeamOnly,
		swarmEnabled:   !req.IsStaff && !req.IsInternalMemory && req.SwarmMCPURL != "" && req.SwarmMCPToken != "",
		figmaEnabled:   isFigmaMCPActive(req),
		figmaReadOnly:  isFigmaMCPActive(req) && req.AccessMode == model.AccessPlan,
	}
}

func pluginsStale(current pluginBinding, req TurnRequest) bool {
	next := pluginBindingOf(req)
	if current.revision != next.revision ||
		current.workerEnabled != next.workerEnabled ||
		current.memoryEnabled != next.memoryEnabled ||
		current.memoryReadOnly != next.memoryReadOnly ||
		current.memoryTeamOnly != next.memoryTeamOnly ||
		current.swarmEnabled != next.swarmEnabled ||
		current.figmaEnabled != next.figmaEnabled ||
		current.figmaReadOnly != next.figmaReadOnly {
		return true
	}
	if req.PluginsToken == "" {
		return false
	}
	return !current.expiresAt.IsZero() && time.Until(current.expiresAt) < pluginRefreshMargin
}

type mcpServerEntry struct {
	Type    string            `json:"type,omitempty"`
	URL     string            `json:"url,omitempty"`
	Command string            `json:"command,omitempty"`
	Args    []string          `json:"args,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
	Env     map[string]string `json:"env,omitempty"`
}

type mcpFileFormat struct {
	MCPServers map[string]mcpServerEntry `json:"mcpServers"`
}

// turnMCPConfig reads the local mcp.json for one turn.
func turnMCPConfig(req TurnRequest) (mcpFileFormat, error) {
	var parsed mcpFileFormat
	if req.UseExclusiveMCP {
		parsed.MCPServers = map[string]mcpServerEntry{}
		for _, srv := range req.ExclusiveMCPServers {
			name := strings.TrimSpace(srv.Name)
			if name == "" {
				continue
			}
			parsed.MCPServers[name] = mcpServerEntry{
				Type:    srv.Type,
				URL:     srv.URL,
				Command: srv.Command,
				Args:    srv.Args,
				Headers: srv.Headers,
				Env:     srv.Env,
			}
		}
		return parsed, nil
	}
	hasInternalMCP := req.PluginsToken != "" || isWorkerMCPActive(req) || isFigmaMCPActive(req) ||
		(req.MemoryMCPURL != "" && req.MemoryMCPToken != "") ||
		(req.SwarmMCPURL != "" && req.SwarmMCPToken != "")
	raw, err := os.ReadFile(req.MCPConfigPath)
	if err != nil && !(errors.Is(err, os.ErrNotExist) && hasInternalMCP) {
		return parsed, err
	}
	if err == nil {
		if err := json.Unmarshal(raw, &parsed); err != nil {
			return parsed, err
		}
	}
	if parsed.MCPServers == nil {
		parsed.MCPServers = map[string]mcpServerEntry{}
	}
	if req.PluginsURL != "" && req.PluginsToken != "" {
		headers := map[string]string{"Authorization": "Bearer " + req.PluginsToken}
		if strings.TrimSpace(req.PluginsLocalThread) != "" {
			headers["X-Morph-Local-Thread"] = strings.TrimSpace(req.PluginsLocalThread)
		}
		parsed.MCPServers[PluginsServerName] = mcpServerEntry{
			Type:    "http",
			URL:     req.PluginsURL,
			Headers: headers,
		}
	}
	if isWorkerMCPActive(req) {
		parsed.MCPServers[WorkerMCPServerName] = mcpServerEntry{
			Type:    "http",
			URL:     req.WorkerMCPURL,
			Headers: map[string]string{"Authorization": "Bearer " + req.WorkerMCPToken},
		}
	}
	if !req.IsStaff && !req.IsInternalMemory && req.MemoryMCPURL != "" && req.MemoryMCPToken != "" {
		hdrs := map[string]string{"Authorization": "Bearer " + req.MemoryMCPToken}
		if req.MemoryReadOnly || req.AccessMode == model.AccessPlan {
			hdrs[MemoryMCPReadOnlyHeader] = "true"
		}
		if req.MemoryTeamOnly {
			hdrs[MemoryMCPTeamOnlyHeader] = "true"
		}
		parsed.MCPServers[MemoryMCPServerName] = mcpServerEntry{
			Type:    "http",
			URL:     req.MemoryMCPURL,
			Headers: hdrs,
		}
	}
	if !req.IsStaff && !req.IsInternalMemory && req.SwarmMCPURL != "" && req.SwarmMCPToken != "" {
		parsed.MCPServers[SwarmMCPServerName] = mcpServerEntry{
			Type:    "http",
			URL:     req.SwarmMCPURL,
			Headers: map[string]string{"Authorization": "Bearer " + req.SwarmMCPToken},
		}
	}
	if isFigmaMCPActive(req) {
		hdrs := map[string]string{"Authorization": "Bearer " + req.FigmaMCPToken}
		if req.AccessMode == model.AccessPlan {
			hdrs[FigmaMCPReadOnlyHeader] = "true"
		}
		parsed.MCPServers[FigmaMCPServerName] = mcpServerEntry{
			Type:    "http",
			URL:     req.FigmaMCPURL,
			Headers: hdrs,
		}
	}
	return parsed, nil
}

// codexThreadConfig passes every MCP server of the turn plus native auto-compaction settings into Codex
// `thread/start` and `thread/fork`.
func codexThreadConfig(req TurnRequest) map[string]any {
	config := map[string]any{}
	if req.AutoCompactEnabled != nil && !*req.AutoCompactEnabled {
		config["model_post_turn_compact_threshold_percent"] = 0
	} else if req.AutoCompactTokens > 0 {
		// Codex caps the limit at 90% of the model's window itself.
		config["model_auto_compact_token_limit"] = req.AutoCompactTokens
	}
	mcpConfig, err := turnMCPConfig(req)
	if err == nil && len(mcpConfig.MCPServers) > 0 {
		names := make([]string, 0, len(mcpConfig.MCPServers))
		for k := range mcpConfig.MCPServers {
			names = append(names, k)
		}
		sort.Strings(names)

		for _, name := range names {
			srv := mcpConfig.MCPServers[name]
			safeName := sanitizeIdentifier(name)
			if safeName == "" {
				continue
			}
			prefix := "mcp_servers." + safeName + "."
			switch {
			case srv.URL != "":
				config[prefix+"url"] = srv.URL
				hdrs := make(map[string]string, len(srv.Headers)+1)
				for k, v := range srv.Headers {
					hdrs[k] = v
				}
				if name == PluginsServerName {
					hdrs[PluginsMCPModeHeader] = "auto"
				}
				if len(hdrs) > 0 {
					config[prefix+"http_headers"] = hdrs
				}
				config[prefix+"tool_timeout_sec"] = 120
			case srv.Command != "":
				config[prefix+"command"] = srv.Command
				if len(srv.Args) > 0 {
					config[prefix+"args"] = append([]string(nil), srv.Args...)
				}
				if len(srv.Env) > 0 {
					envs := make(map[string]string, len(srv.Env))
					for k, v := range srv.Env {
						envs[k] = v
					}
					config[prefix+"env"] = envs
				}
				config[prefix+"tool_timeout_sec"] = 120
			default:
				continue
			}
			if req.AccessMode == model.AccessFullAccess {
				config[prefix+"default_tools_approval_mode"] = "approve"
			}
		}
	}
	if len(config) == 0 {
		return nil
	}
	return config
}

// writeTurnMCPConfig writes one turn's MCP configuration to a file only the daemon's user can read, so the plugin
// token in it stays out of the process list. The caller removes the file after the turn.
func writeTurnMCPConfig(dir string, config mcpFileFormat) (string, error) {
	raw, err := json.Marshal(config)
	if err != nil {
		return "", err
	}
	file, err := os.CreateTemp(dir, "mcp-turn-*.json")
	if err != nil {
		return "", err
	}
	defer file.Close()
	if _, err := file.Write(raw); err != nil {
		_ = os.Remove(file.Name())
		return "", err
	}
	return file.Name(), nil
}

// loadACPMCPServers converts the turn's MCP configuration into the ACP `session/new` mcpServers array.
func loadACPMCPServers(req TurnRequest) []any {
	parsed, err := turnMCPConfig(req)
	if err != nil || len(parsed.MCPServers) == 0 {
		return []any{}
	}
	names := make([]string, 0, len(parsed.MCPServers))
	for k := range parsed.MCPServers {
		names = append(names, k)
	}
	sort.Strings(names)

	out := make([]any, 0, len(names))
	for _, name := range names {
		srv := parsed.MCPServers[name]
		if srv.URL != "" {
			mergedHeaders := make(map[string]string, len(srv.Headers)+1)
			for hk, hv := range srv.Headers {
				mergedHeaders[hk] = hv
			}
			if name == PluginsServerName {
				mergedHeaders[PluginsMCPModeHeader] = "compact"
			}
			hKeys := make([]string, 0, len(mergedHeaders))
			for hk := range mergedHeaders {
				hKeys = append(hKeys, hk)
			}
			sort.Strings(hKeys)
			hdrs := make([]map[string]string, 0, len(hKeys))
			for _, hk := range hKeys {
				hdrs = append(hdrs, map[string]string{"name": hk, "value": mergedHeaders[hk]})
			}
			out = append(out, map[string]any{
				"type":    "http",
				"name":    name,
				"url":     srv.URL,
				"headers": hdrs,
			})
		} else if srv.Command != "" {
			args := srv.Args
			if args == nil {
				args = []string{}
			}
			eKeys := make([]string, 0, len(srv.Env))
			for ek := range srv.Env {
				eKeys = append(eKeys, ek)
			}
			sort.Strings(eKeys)
			envs := make([]map[string]string, 0, len(eKeys))
			for _, ek := range eKeys {
				envs = append(envs, map[string]string{"name": ek, "value": srv.Env[ek]})
			}
			out = append(out, map[string]any{
				"name":    name,
				"command": srv.Command,
				"args":    args,
				"env":     envs,
			})
		}
	}
	return out
}

// syncCodexMCPConfig writes managed `[mcp_servers.<name>]` entries into the isolated CODEX_HOME/config.toml,
// including HTTP headers and stdio env vars, and clears the managed block when no MCP servers remain.
func syncCodexMCPConfig(codexHome, mcpConfigPath string) {
	if strings.TrimSpace(codexHome) == "" || strings.TrimSpace(mcpConfigPath) == "" {
		return
	}
	var parsed mcpFileFormat
	if raw, err := os.ReadFile(mcpConfigPath); err == nil && len(raw) > 0 {
		_ = json.Unmarshal(raw, &parsed)
	}
	names := make([]string, 0, len(parsed.MCPServers))
	for k := range parsed.MCPServers {
		names = append(names, k)
	}
	sort.Strings(names)

	var block strings.Builder
	if len(names) > 0 {
		block.WriteString("# morphcode-mcp-start\n")
		for _, name := range names {
			srv := parsed.MCPServers[name]
			safeName := sanitizeIdentifier(name)
			if safeName == "" {
				continue
			}
			block.WriteString(fmt.Sprintf("[mcp_servers.%s]\n", safeName))
			if srv.URL != "" {
				block.WriteString(fmt.Sprintf("url = %q\n", srv.URL))
				block.WriteString("tool_timeout_sec = 120\n")
				if len(srv.Headers) > 0 {
					hKeys := make([]string, 0, len(srv.Headers))
					for k := range srv.Headers {
						hKeys = append(hKeys, k)
					}
					sort.Strings(hKeys)
					parts := make([]string, 0, len(hKeys))
					for _, k := range hKeys {
						parts = append(parts, fmt.Sprintf("%s = %q", k, srv.Headers[k]))
					}
					block.WriteString(fmt.Sprintf("http_headers = { %s }\n", strings.Join(parts, ", ")))
				}
			}
			if srv.Command != "" {
				block.WriteString(fmt.Sprintf("command = %q\n", srv.Command))
				block.WriteString("tool_timeout_sec = 120\n")
				if len(srv.Args) > 0 {
					quoted := make([]string, 0, len(srv.Args))
					for _, a := range srv.Args {
						quoted = append(quoted, fmt.Sprintf("%q", a))
					}
					block.WriteString(fmt.Sprintf("args = [%s]\n", strings.Join(quoted, ", ")))
				}
				if len(srv.Env) > 0 {
					block.WriteString(fmt.Sprintf("\n[mcp_servers.%s.env]\n", safeName))
					eKeys := make([]string, 0, len(srv.Env))
					for k := range srv.Env {
						eKeys = append(eKeys, k)
					}
					sort.Strings(eKeys)
					for _, k := range eKeys {
						block.WriteString(fmt.Sprintf("%s = %q\n", k, srv.Env[k]))
					}
				}
			}
			block.WriteString("\n")
		}
		block.WriteString("# morphcode-mcp-end\n")
	}

	cfgPath := filepath.Join(codexHome, "config.toml")
	existing, readErr := os.ReadFile(cfgPath)
	if len(names) == 0 && readErr != nil {
		return
	}
	content := string(existing)
	startIdx := strings.Index(content, "# morphcode-mcp-start")
	endIdx := strings.Index(content, "# morphcode-mcp-end")
	if startIdx >= 0 && endIdx > startIdx {
		endIdx += len("# morphcode-mcp-end")
		if endIdx < len(content) && content[endIdx] == '\n' {
			endIdx++
		}
		content = content[:startIdx] + block.String() + content[endIdx:]
	} else if block.Len() > 0 {
		if content != "" && !strings.HasSuffix(content, "\n") {
			content += "\n"
		}
		content += block.String()
	} else {
		return
	}
	_ = writeFileAtomic(cfgPath, []byte(content), 0o600)
}

func encodeImageBase64(img model.ImageInput) (b64 string, mimeType string, ok bool) {
	mimeType = strings.TrimSpace(img.MimeType)
	if strings.TrimSpace(img.DataBase64) != "" {
		if mimeType == "" {
			mimeType = "image/png"
		}
		return strings.TrimSpace(img.DataBase64), mimeType, true
	}
	if strings.TrimSpace(img.Path) != "" {
		data, err := os.ReadFile(strings.TrimSpace(img.Path))
		if err != nil || len(data) == 0 {
			return "", "", false
		}
		if mimeType == "" {
			mimeType = mime.TypeByExtension(strings.ToLower(filepath.Ext(img.Path)))
			if mimeType == "" {
				mimeType = "image/png"
			}
		}
		return base64.StdEncoding.EncodeToString(data), mimeType, true
	}
	return "", "", false
}

// --- CodexAppServerAdapter ---

// CodexAppServerAdapter drives official `codex app-server` over bidirectional JSON-RPC stdio
// pointed at morphcode's local Go 1:1 passthrough router with inline HTTP SSE provider overrides,
// live tool/terminal/diff streaming, interactive approvals, native image input, and clean `turn/interrupt`.
type CodexAppServerAdapter struct {
	BinaryPath string
	mu         sync.Mutex
	warm       map[string]*warmCodexWorker
	starting   map[string]chan struct{}
}

type warmCodexWorker struct {
	client    *JSONRPCClient
	mu        sync.Mutex
	turns     map[string]*codexTurnState // codexThreadId -> active turn
	threadMap map[string]string          // morphThreadId -> codexThreadId
	threadCwd map[string]string          // morphThreadId -> workspace path
	plugins   map[string]pluginBinding   // morphThreadId -> plugin token its Codex thread connected with
	lastUsed  time.Time
}

type codexTurnState struct {
	ctx           context.Context
	req           TurnRequest
	emit          EmitFunc
	morphThreadID string
	codexThreadID string
	turnID        string
	text          strings.Builder
	// lastMessage is the full text of the latest completed agent message, the turn's answer.
	lastMessage string
	toolBlocks  map[string]*model.TurnBlock
	// itemDiffs holds each file-change item's patch, for the approval card that asks to apply it.
	itemDiffs        map[string]string
	totalTokens      int64
	usage            *model.TokenUsage
	preCompactTokens int64
	compacted        bool
	compactBlock     *model.TurnBlock
	errMsg           string
	done             chan struct{}
	closed           bool
}

func (s *codexTurnState) finish() {
	if !s.closed {
		s.closed = true
		close(s.done)
	}
}

func NewCodexAppServerAdapter(binaryPath string) *CodexAppServerAdapter {
	if binaryPath == "" {
		binaryPath = "codex"
	}
	return &CodexAppServerAdapter{
		BinaryPath: binaryPath,
		warm:       make(map[string]*warmCodexWorker),
		starting:   make(map[string]chan struct{}),
	}
}

// CodexAppServerArgs builds official `codex` CLI args for app-server using the user's own local Codex auth.
func CodexAppServerArgs() []string {
	return []string{"app-server"}
}

// WarmUp pre-starts a warm `codex app-server` worker in the background on daemon startup.
func (c *CodexAppServerAdapter) WarmUp(memberID, dataRoot string) {
	ws := filepath.Join(dataRoot, "workspaces")
	_ = os.MkdirAll(ws, 0o700)
	_, _ = c.getOrStartWorker(TurnRequest{
		MemberID:      memberID,
		DataRoot:      dataRoot,
		WorkspacePath: ws,
		MCPConfigPath: filepath.Join(dataRoot, "members", sanitizeIdentifier(memberID), "mcp.json"),
	})
}

func (c *CodexAppServerAdapter) getOrStartWorker(req TurnRequest) (*warmCodexWorker, error) {
	codexHome := filepath.Join(req.DataRoot, "members", sanitizeIdentifier(req.MemberID), "codex")
	if err := os.MkdirAll(codexHome, 0o700); err != nil {
		return nil, err
	}
	syncCodexMCPConfig(codexHome, req.MCPConfigPath)

	for {
		c.mu.Lock()
		if existing, ok := c.warm[req.MemberID]; ok {
			select {
			case <-existing.client.closed:
				delete(c.warm, req.MemberID)
			default:
				existing.mu.Lock()
				existing.lastUsed = time.Now()
				existing.mu.Unlock()
				c.mu.Unlock()
				return existing, nil
			}
		}
		if waitCh, inFlight := c.starting[req.MemberID]; inFlight {
			c.mu.Unlock()
			<-waitCh
			continue
		}
		done := make(chan struct{})
		if c.starting == nil {
			c.starting = make(map[string]chan struct{})
		}
		c.starting[req.MemberID] = done
		c.mu.Unlock()

		w, err := c.startWorker(req, codexHome)

		c.mu.Lock()
		delete(c.starting, req.MemberID)
		if err == nil {
			w.mu.Lock()
			w.lastUsed = time.Now()
			w.mu.Unlock()
			c.warm[req.MemberID] = w
		}
		close(done)
		c.mu.Unlock()
		return w, err
	}
}

func (c *CodexAppServerAdapter) startWorker(req TurnRequest, codexHome string) (*warmCodexWorker, error) {
	w := &warmCodexWorker{
		turns:     make(map[string]*codexTurnState),
		threadMap: make(map[string]string),
		threadCwd: make(map[string]string),
		plugins:   make(map[string]pluginBinding),
		lastUsed:  time.Now(),
	}
	env := AugmentMemberToolchainEnv(
		MergeProjectEnv(BuildCodexEnv(req.APIKey, req.MemberID, req.ThreadID, os.Environ()), req.currentProjectEnv()),
		"",
	)
	args := CodexAppServerArgs()
	var client *JSONRPCClient
	var err error
	client, err = StartBidirectionalJSONRPCProcessForMember(
		context.Background(),
		req.MemberID,
		false,
		resolveOfficialCLI(c.BinaryPath),
		args,
		req.WorkspacePath,
		env,
		func(method string, params json.RawMessage) {
			c.handleCodexNotification(w, method, params)
		},
		func(id json.RawMessage, method string, params json.RawMessage) {
			c.handleCodexRequest(w, client, id, method, params)
		},
	)
	if err != nil {
		return nil, fmt.Errorf("start codex app-server: %w", err)
	}
	w.client = client

	initCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if _, err := client.Call(initCtx, "initialize", map[string]any{
		"clientInfo": map[string]any{"name": "morphcode", "version": "0.2.0"},
	}); err != nil {
		_ = client.Close()
		return nil, fmt.Errorf("codex app-server initialize: %w", err)
	}
	_ = client.Notify("initialized", map[string]any{})

	return w, nil
}

func (c *CodexAppServerAdapter) handleCodexNotification(w *warmCodexWorker, method string, params json.RawMessage) {
	var envelope struct {
		ThreadID string `json:"threadId"`
	}
	_ = json.Unmarshal(params, &envelope)

	w.mu.Lock()
	state := w.turns[envelope.ThreadID]
	if state == nil && envelope.ThreadID == "" && len(w.turns) == 1 {
		for _, only := range w.turns {
			state = only
		}
	}
	if state == nil {
		w.mu.Unlock()
		return
	}
	emit := state.emit
	mtid := state.morphThreadID
	nowTS := time.Now().UTC().Format(time.RFC3339)
	var emitEv *model.StreamEvent
	var emitExtra *model.StreamEvent
	var emitMore []model.StreamEvent

	switch method {
	case "item/agentMessage/delta", "item/plan/delta":
		var d struct {
			Delta string `json:"delta"`
		}
		if json.Unmarshal(params, &d) == nil && d.Delta != "" {
			state.text.WriteString(d.Delta)
			emitEv = &model.StreamEvent{
				Type:      "delta",
				ThreadID:  mtid,
				Delta:     d.Delta,
				Timestamp: nowTS,
			}
		}
	case "turn/plan/updated":
		var pu struct {
			Explanation string `json:"explanation"`
			Plan        []struct {
				Step   string `json:"step"`
				Status string `json:"status"`
			} `json:"plan"`
		}
		if json.Unmarshal(params, &pu) == nil && len(pu.Plan) > 0 {
			var lines []string
			if strings.TrimSpace(pu.Explanation) != "" {
				lines = append(lines, strings.TrimSpace(pu.Explanation))
			}
			for _, item := range pu.Plan {
				mark := "[ ]"
				switch strings.ToLower(item.Status) {
				case "completed":
					mark = "[x]"
				case "inprogress", "in_progress":
					mark = "[~]"
				}
				lines = append(lines, fmt.Sprintf("%s %s", mark, item.Step))
			}
			tb := &model.TurnBlock{
				ID:       "blk-codex-plan",
				Kind:     model.BlockToolCall,
				ToolName: "plan",
				ToolKind: model.ToolKindOther,
				Title:    "Plan",
				Content:  strings.Join(lines, "\n"),
				Status:   "running",
			}
			state.toolBlocks[tb.ID] = tb
			cp := *tb
			emitEv = &model.StreamEvent{Type: "tool_call", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
		}
	case "item/reasoning/summaryPartAdded":
		var p struct {
			SummaryIndex int `json:"summaryIndex"`
		}
		if json.Unmarshal(params, &p) == nil && p.SummaryIndex > 0 {
			emitEv = &model.StreamEvent{
				Type:      "thinking",
				ThreadID:  mtid,
				Delta:     "\n\n",
				Timestamp: nowTS,
			}
		}
	case "item/reasoning/summaryTextDelta", "item/reasoning/textDelta":
		var d struct {
			Delta string `json:"delta"`
		}
		if json.Unmarshal(params, &d) == nil && d.Delta != "" {
			emitEv = &model.StreamEvent{
				Type:      "thinking",
				ThreadID:  mtid,
				Delta:     d.Delta,
				Timestamp: nowTS,
			}
		}
	case "item/started":
		var is struct {
			Item map[string]any `json:"item"`
		}
		if json.Unmarshal(params, &is) == nil && is.Item != nil {
			itemType, _ := is.Item["type"].(string)
			if itemType == "contextCompaction" {
				itemID, _ := is.Item["id"].(string)
				if itemID == "" {
					itemID = "codex-compact"
				}
				if state.usage != nil && state.usage.ContextTokens > 0 {
					state.preCompactTokens = state.usage.ContextTokens
				}
				tb := &model.TurnBlock{
					ID:     "blk-compact-" + sanitizeIdentifier(itemID),
					Kind:   model.BlockCompaction,
					Title:  i18n.T(state.ctx, "컨텍스트 압축 중", "Compacting context"),
					Status: "running",
					Compaction: &model.CompactionMeta{
						Trigger:   "auto",
						Native:    true,
						PreTokens: state.preCompactTokens,
					},
				}
				state.compactBlock = tb
				cp := *tb
				emitEv = &model.StreamEvent{Type: "compaction", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
			} else {
				if diff := codexItemDiff(is.Item); diff != "" {
					if id, _ := is.Item["id"].(string); id != "" {
						state.itemDiffs[id] = diff
					}
				}
				if tb := buildCodexItemBlock(is.Item, "running"); tb != nil {
					state.toolBlocks[tb.ToolCallID] = tb
					emitEv = codexStepEvent(tb, mtid, nowTS)
				}
			}
		}
	case "item/commandExecution/outputDelta":
		var od struct {
			ItemID string `json:"itemId"`
			Delta  string `json:"delta"`
		}
		if json.Unmarshal(params, &od) == nil && od.Delta != "" {
			tb := state.toolBlocks[od.ItemID]
			if tb == nil {
				tb = &model.TurnBlock{
					ID:         "blk-" + sanitizeIdentifier(od.ItemID),
					Kind:       model.BlockTerminal,
					ToolCallID: od.ItemID,
					ToolKind:   model.ToolKindExecute,
					Title:      "Command",
					Status:     "running",
				}
				state.toolBlocks[od.ItemID] = tb
			}
			tb.Stdout = truncateStr(tb.Stdout+od.Delta, 12000)
			cp := *tb
			emitEv = &model.StreamEvent{Type: "terminal", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
		}
	case "item/completed":
		var ic struct {
			Item map[string]any `json:"item"`
		}
		if json.Unmarshal(params, &ic) == nil && ic.Item != nil {
			itemType, _ := ic.Item["type"].(string)
			if itemType == "agentMessage" {
				if txt, ok := ic.Item["text"].(string); ok && txt != "" {
					state.lastMessage = txt
				}
				// The next message starts a new note in the turn's timeline.
				emitEv = &model.StreamEvent{Type: "text_end", ThreadID: mtid, Timestamp: nowTS}
			} else if itemType == "contextCompaction" {
				itemID, _ := ic.Item["id"].(string)
				if itemID == "" {
					itemID = "codex-compact"
				}
				state.compacted = true
				id := "blk-compact-" + sanitizeIdentifier(itemID)
				if state.compactBlock != nil && state.compactBlock.ID != "" {
					id = state.compactBlock.ID
				}
				tb := &model.TurnBlock{
					ID:     id,
					Kind:   model.BlockCompaction,
					Title:  i18n.T(state.ctx, "컨텍스트 압축됨", "Context compacted"),
					Status: "ok",
					Compaction: &model.CompactionMeta{
						Trigger:   "auto",
						Native:    true,
						PreTokens: state.preCompactTokens,
					},
				}
				state.compactBlock = tb
				cp := *tb
				emitEv = &model.StreamEvent{Type: "compaction", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
			} else if tb := buildCodexItemBlock(ic.Item, "ok"); tb != nil {
				if prev, exists := state.toolBlocks[tb.ToolCallID]; exists {
					if tb.Stdout == "" {
						tb.Stdout = prev.Stdout
					}
					if tb.Command == "" {
						tb.Command = prev.Command
					}
					if tb.Title == "" {
						tb.Title = prev.Title
					}
				}
				state.toolBlocks[tb.ToolCallID] = tb
				emitEv = codexStepEvent(tb, mtid, nowTS)
				if tb.Status != "error" && tb.ToolKind != model.ToolKindRead {
					imgs := extractToolResultImages(ic.Item["result"])
					if len(imgs) == 0 {
						imgs = extractToolResultImages(ic.Item["content"])
					}
					for idx, img := range imgs {
						imgBlk := makeInlineImageBlock(
							fmt.Sprintf("blk-img-%s-%d", sanitizeIdentifier(tb.ToolCallID), idx),
							tb.Title,
							img.MimeType,
							img.Data,
						)
						emitMore = append(emitMore, model.StreamEvent{
							Type:      "image",
							ThreadID:  mtid,
							Block:     &imgBlk,
							Timestamp: nowTS,
						})
					}
				}
			}
		}
	case "thread/compacted":
		// Deprecated Codex app-server notification; still honored if no contextCompaction item arrived.
		if !state.compacted {
			state.compacted = true
			if state.preCompactTokens == 0 && state.usage != nil {
				state.preCompactTokens = state.usage.ContextTokens
			}
			tb := &model.TurnBlock{
				ID:     "blk-compact-legacy",
				Kind:   model.BlockCompaction,
				Title:  i18n.T(state.ctx, "컨텍스트 압축됨", "Context compacted"),
				Status: "ok",
				Compaction: &model.CompactionMeta{
					Trigger:   "auto",
					Native:    true,
					PreTokens: state.preCompactTokens,
				},
			}
			state.compactBlock = tb
			cp := *tb
			emitEv = &model.StreamEvent{Type: "compaction", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
		}
	case "thread/tokenUsage/updated":
		var tu struct {
			TokenUsage struct {
				Total codexTokenCounts `json:"total"`
				Last  codexTokenCounts `json:"last"`
				// ModelContextWindow is the context window Codex measures the thread against.
				ModelContextWindow int64 `json:"modelContextWindow"`
			} `json:"tokenUsage"`
		}
		if json.Unmarshal(params, &tu) == nil && (tu.TokenUsage.Total.TotalTokens > 0 || tu.TokenUsage.Last.TotalTokens > 0 || tu.TokenUsage.Last.InputTokens > 0) {
			state.totalTokens = tu.TokenUsage.Total.TotalTokens
			// Active context for the next turn excludes reasoningOutputTokens, which are not carried as input.
			last := tu.TokenUsage.Last
			ctxTokens := int64(0)
			if last.InputTokens > 0 {
				ctxTokens = last.InputTokens + max(last.OutputTokens-last.ReasoningOutputTokens, 0)
			} else if last.TotalTokens > 0 {
				ctxTokens = max(last.TotalTokens-last.ReasoningOutputTokens, 0)
			} else {
				ctxTokens = tu.TokenUsage.Total.InputTokens + max(tu.TokenUsage.Total.OutputTokens-tu.TokenUsage.Total.ReasoningOutputTokens, 0)
			}
			usage := &model.TokenUsage{
				InputTokens:     tu.TokenUsage.Total.InputTokens,
				OutputTokens:    tu.TokenUsage.Total.OutputTokens,
				ReasoningTokens: tu.TokenUsage.Total.ReasoningOutputTokens,
				CacheReadTokens: tu.TokenUsage.Total.CachedInputTokens,
				ContextTokens:   ctxTokens,
				ContextWindow:   tu.TokenUsage.ModelContextWindow,
			}
			if usage.ContextWindow == 0 {
				usage.ContextWindow = ContextWindowForModel(turnModelID(state.req))
			}
			fillUsageEstimates(usage, turnModelID(state.req), tu.TokenUsage.Last.CachedInputTokens, len(state.toolBlocks))
			state.usage = usage
			ev := tokenUsageEvent(mtid, usage, nowTS)
			emitEv = &ev
			if state.compacted && state.compactBlock != nil && state.compactBlock.Compaction != nil && state.compactBlock.Compaction.PostTokens == 0 && usage.ContextTokens > 0 {
				state.compactBlock.Compaction.PostTokens = usage.ContextTokens
				cp := *state.compactBlock
				meta := *state.compactBlock.Compaction
				cp.Compaction = &meta
				emitExtra = &model.StreamEvent{Type: "compaction", ThreadID: mtid, Block: &cp, Timestamp: nowTS}
			}
		}
	case "turn/completed":
		var tc struct {
			Turn struct {
				Status string `json:"status"`
				Error  *struct {
					Message string `json:"message"`
				} `json:"error"`
			} `json:"turn"`
		}
		if json.Unmarshal(params, &tc) == nil {
			if tc.Turn.Error != nil && tc.Turn.Error.Message != "" {
				state.errMsg = tc.Turn.Error.Message
			} else if strings.EqualFold(tc.Turn.Status, "failed") {
				state.errMsg = "codex turn failed"
			}
		}
		state.finish()
	case "turn/failed", "error":
		var te struct {
			Message string `json:"message"`
			Error   *struct {
				Message string `json:"message"`
			} `json:"error"`
		}
		_ = json.Unmarshal(params, &te)
		switch {
		case te.Error != nil && te.Error.Message != "":
			state.errMsg = te.Error.Message
		case te.Message != "":
			state.errMsg = te.Message
		default:
			state.errMsg = "codex app-server " + method
		}
		state.finish()
	}
	w.mu.Unlock()

	if emitEv != nil && emit != nil {
		emit(*emitEv)
	}
	if emitExtra != nil && emit != nil {
		emit(*emitExtra)
	}
	if emit != nil {
		for _, ev := range emitMore {
			emit(ev)
		}
	}
}

func (c *CodexAppServerAdapter) handleCodexRequest(w *warmCodexWorker, client *JSONRPCClient, id json.RawMessage, method string, params json.RawMessage) {
	var p struct {
		ThreadID    string         `json:"threadId"`
		ItemID      string         `json:"itemId"`
		Command     any            `json:"command"`
		Reason      string         `json:"reason"`
		Cwd         string         `json:"cwd"`
		FileChanges map[string]any `json:"fileChanges"`
	}
	_ = json.Unmarshal(params, &p)

	w.mu.Lock()
	state := w.turns[p.ThreadID]
	if state == nil && len(w.turns) == 1 {
		for _, only := range w.turns {
			state = only
		}
	}
	itemDiff := ""
	if state != nil {
		itemDiff = state.itemDiffs[p.ItemID]
	}
	w.mu.Unlock()

	if method == "item/tool/requestUserInput" {
		c.handleCodexUserInput(state, client, id, params)
		return
	}
	if method == "mcpServer/elicitation/request" {
		c.handleCodexElicitation(state, client, id, params)
		return
	}

	isLegacy := method == "execCommandApproval" || method == "applyPatchApproval"
	isApproval := method == "item/commandExecution/requestApproval" ||
		method == "item/fileChange/requestApproval" ||
		isLegacy

	if !isApproval {
		_ = client.RespondError(id, -32601, "unsupported codex client request: "+method)
		return
	}

	decision := model.ApprovalAllowOnce
	reason := ""
	if state != nil {
		switch state.req.AccessMode {
		case model.AccessFullAccess:
			decision = model.ApprovalAllowThread
		case model.AccessPlan:
			decision = model.ApprovalDenied
		default:
			if state.req.hasApprovalHandler() {
				actionKind := "tool_command"
				title := i18n.T(state.ctx, "명령 실행 승인", "Approve Command Execution")
				if strings.Contains(strings.ToLower(method), "file") || strings.Contains(strings.ToLower(method), "patch") {
					actionKind = "tool_file_change"
					title = i18n.T(state.ctx, "파일 수정 승인", "Approve File Changes")
				}
				cmdSummary := formatCodexCommand(p.Command)
				if cmdSummary != "" {
					title = cmdSummary
				}
				summary := strings.TrimSpace(p.Reason)
				if summary == "" {
					summary = i18n.Tf(state.ctx, "Codex가 %s 작업을 실행하려고 합니다.", "Codex wants to run %s.", title)
				}
				tar := ToolApprovalRequest{
					ThreadID:   state.req.ThreadID,
					ProjectID:  state.req.ProjectID,
					MemberID:   state.req.MemberID,
					Target:     state.req.ExecutionTarget,
					ActionKind: actionKind,
					Title:      title,
					Summary:    summary,
					Payload:    string(params),
				}
				if actionKind == "tool_command" && cmdSummary != "" {
					tar.CommandPreview = NormalizeCommandPreview(cmdSummary)
					tar.CommandPrefix = CommandPrefixOf(cmdSummary)
				}
				if actionKind == "tool_file_change" {
					tar.DiffPreview = itemDiff
					if tar.DiffPreview == "" {
						tar.DiffPreview = codexLegacyPatchPreview(p.FileChanges)
					}
				}
				outcome, err := state.req.requestApproval(state.ctx, tar)
				if err != nil {
					decision = model.ApprovalDenied
				} else {
					decision = outcome.Decision
					reason = strings.TrimSpace(outcome.Reason)
				}
			}
		}
	}

	if isLegacy {
		var dec any = "approved"
		switch decision {
		case model.ApprovalAllowThread:
			dec = "approved_for_session"
		case model.ApprovalDenied:
			rejection := "denied by user"
			if reason != "" {
				var dctx context.Context
				if state != nil {
					dctx = state.ctx
				}
				rejection = denialMessage(dctx, reason)
			}
			dec = map[string]any{"denied": map[string]any{"rejection": rejection}}
		}
		_ = client.Respond(id, map[string]any{"decision": dec})
		return
	}

	decStr := "accept"
	switch decision {
	case model.ApprovalAllowThread:
		decStr = "acceptForSession"
	case model.ApprovalDenied:
		decStr = "decline"
	}
	_ = client.Respond(id, map[string]any{"decision": decStr})
	if decision == model.ApprovalDenied && reason != "" && state != nil {
		// A v2 decline carries no message, so the member's reason joins the running turn as input.
		c.steerFeedback(w, state, reason)
	}
}

// steerFeedback adds the member's reason for a denied tool call to the running Codex turn, so the agent reads
// it right after the decline.
func (c *CodexAppServerAdapter) steerFeedback(w *warmCodexWorker, state *codexTurnState, reason string) {
	w.mu.Lock()
	codexThreadID, turnID := state.codexThreadID, state.turnID
	w.mu.Unlock()
	if codexThreadID == "" || turnID == "" {
		return
	}
	ctx, cancel := context.WithTimeout(state.ctx, 10*time.Second)
	defer cancel()
	if _, err := w.client.Call(ctx, "turn/steer", map[string]any{
		"threadId":       codexThreadID,
		"expectedTurnId": turnID,
		"input":          codexInputs(i18n.T(state.ctx, "[승인 거절 사유] ", "[Approval Denial Reason] ")+denialMessage(state.ctx, reason), nil),
	}); err != nil {
		log.Printf("codex: thread %s could not deliver the denial reason: %v", state.morphThreadID, err)
	}
}

// handleCodexElicitation turns an MCP server's elicitation (a form it asks the member to fill) into the member's
// question card and answers it the MCP way: {action, content}.
func (c *CodexAppServerAdapter) handleCodexElicitation(state *codexTurnState, client *JSONRPCClient, id json.RawMessage, params json.RawMessage) {
	type elicitation struct {
		Message         string `json:"message"`
		RequestedSchema struct {
			Properties map[string]json.RawMessage `json:"properties"`
		} `json:"requestedSchema"`
	}
	var p struct {
		ServerName string `json:"serverName"`
		elicitation
		Request *elicitation `json:"request"`
		Params  *elicitation `json:"params"`
	}
	_ = json.Unmarshal(params, &p)
	form := p.elicitation
	for _, nested := range []*elicitation{p.Request, p.Params} {
		if nested != nil && len(form.RequestedSchema.Properties) == 0 {
			if len(nested.RequestedSchema.Properties) > 0 {
				form.RequestedSchema = nested.RequestedSchema
			}
			if form.Message == "" {
				form.Message = nested.Message
			}
		}
	}
	questions, otherFields := parseMCPElicitationSchema(form.RequestedSchema.Properties)
	if state == nil || state.req.QuestionHandler == nil || len(questions) == 0 {
		_ = client.Respond(id, map[string]any{"action": "decline"})
		return
	}
	title := "Input Required"
	if name := strings.TrimSpace(p.ServerName); name != "" {
		title = name + " Input Required"
	}
	resp, err := state.req.QuestionHandler(state.ctx, UserQuestionRequest{
		ThreadID:  state.req.ThreadID,
		ProjectID: state.req.ProjectID,
		MemberID:  state.req.MemberID,
		Title:     title,
		Message:   strings.TrimSpace(form.Message),
		Questions: questions,
	})
	if err != nil || !strings.EqualFold(resp.Action, "accept") {
		_ = client.Respond(id, map[string]any{"action": "decline"})
		return
	}
	content := encodeMCPElicitationAnswers(questions, otherFields, resp.Answers)
	appendAgyAttachmentNote(content, resp.Attachments)
	_ = client.Respond(id, map[string]any{
		"action":  "accept",
		"content": content,
	})
}

// appendAgyAttachmentNote exposes attached files to elicitation consumers without dropping them.
func appendAgyAttachmentNote(content map[string]any, atts []model.QuestionAttachment) {
	if content == nil || len(atts) == 0 {
		return
	}
	content["attachments"] = model.FormatQuestionAttachmentsNote(atts)
}

func parseMCPElicitationSchema(props map[string]json.RawMessage) ([]model.QuestionItem, map[string]string) {
	if len(props) == 0 {
		return nil, nil
	}
	type propSchema struct {
		Type        string   `json:"type"`
		Title       string   `json:"title"`
		Description string   `json:"description"`
		Format      string   `json:"format"`
		IsSecret    bool     `json:"isSecret"`
		Secret      bool     `json:"secret"`
		WriteOnly   bool     `json:"writeOnly"`
		Enum        []string `json:"enum"`
		OneOf       []struct {
			Const       string `json:"const"`
			Title       string `json:"title"`
			Description string `json:"description"`
		} `json:"oneOf"`
		Items *struct {
			Type  string   `json:"type"`
			Enum  []string `json:"enum"`
			AnyOf []struct {
				Const       string `json:"const"`
				Title       string `json:"title"`
				Description string `json:"description"`
			} `json:"anyOf"`
			OneOf []struct {
				Const       string `json:"const"`
				Title       string `json:"title"`
				Description string `json:"description"`
			} `json:"oneOf"`
		} `json:"items"`
	}

	otherFields := make(map[string]string)
	keys := make([]string, 0, len(props))
	for k := range props {
		if strings.HasSuffix(k, "_other") {
			base := strings.TrimSuffix(k, "_other")
			if _, hasBase := props[base]; hasBase {
				otherFields[base] = k
				continue
			}
		}
		keys = append(keys, k)
	}
	sort.Slice(keys, func(i, j int) bool {
		ni, ei := strconv.Atoi(strings.TrimPrefix(keys[i], "q"))
		nj, ej := strconv.Atoi(strings.TrimPrefix(keys[j], "q"))
		if ei == nil && ej == nil && strings.HasPrefix(keys[i], "q") && strings.HasPrefix(keys[j], "q") {
			return ni < nj
		}
		return keys[i] < keys[j]
	})

	questions := make([]model.QuestionItem, 0, len(keys))
	for _, k := range keys {
		var ps propSchema
		if json.Unmarshal(props[k], &ps) != nil {
			continue
		}
		q := model.QuestionItem{
			ID:         k,
			Question:   strings.TrimSpace(ps.Title),
			AllowOther: otherFields[k] != "",
			IsSecret:   ps.IsSecret || ps.Secret || ps.WriteOnly || strings.EqualFold(strings.TrimSpace(ps.Format), "password"),
		}
		if q.Question == "" {
			q.Question = strings.TrimSpace(ps.Description)
		}
		if q.Question == "" {
			q.Question = k
		}
		if ps.Type == "array" {
			q.MultiSelect = true
			if ps.Items != nil {
				for _, opt := range ps.Items.AnyOf {
					label := strings.TrimSpace(opt.Title)
					if label == "" {
						label = opt.Const
					}
					q.Options = append(q.Options, model.QuestionOption{
						Value:       opt.Const,
						Label:       label,
						Description: strings.TrimSpace(opt.Description),
					})
				}
				if len(q.Options) == 0 {
					for _, opt := range ps.Items.OneOf {
						label := strings.TrimSpace(opt.Title)
						if label == "" {
							label = opt.Const
						}
						q.Options = append(q.Options, model.QuestionOption{
							Value:       opt.Const,
							Label:       label,
							Description: strings.TrimSpace(opt.Description),
						})
					}
				}
				if len(q.Options) == 0 {
					for _, v := range ps.Items.Enum {
						q.Options = append(q.Options, model.QuestionOption{Value: v, Label: v})
					}
				}
			}
		} else {
			for _, opt := range ps.OneOf {
				label := strings.TrimSpace(opt.Title)
				if label == "" {
					label = opt.Const
				}
				q.Options = append(q.Options, model.QuestionOption{
					Value:       opt.Const,
					Label:       label,
					Description: strings.TrimSpace(opt.Description),
				})
			}
			if len(q.Options) == 0 {
				for _, v := range ps.Enum {
					q.Options = append(q.Options, model.QuestionOption{Value: v, Label: v})
				}
			}
		}
		if len(q.Options) == 0 {
			q.AllowOther = true
		}
		questions = append(questions, q)
	}
	return questions, otherFields
}

func encodeMCPElicitationAnswers(questions []model.QuestionItem, otherFields map[string]string, answers map[string][]string) map[string]any {
	content := make(map[string]any)
	for _, q := range questions {
		vals := answers[q.ID]
		if len(vals) == 0 {
			continue
		}
		optVals := make(map[string]bool, len(q.Options))
		for _, opt := range q.Options {
			optVals[opt.Value] = true
		}
		var selected []string
		var custom []string
		for _, raw := range vals {
			v := strings.TrimSpace(raw)
			if v == "" {
				continue
			}
			if strings.HasPrefix(v, "other:") {
				if txt := strings.TrimSpace(strings.TrimPrefix(v, "other:")); txt != "" {
					custom = append(custom, txt)
				}
				continue
			}
			if len(optVals) == 0 || !optVals[v] {
				custom = append(custom, v)
			} else {
				selected = append(selected, v)
			}
		}
		if q.MultiSelect {
			if len(selected) > 0 {
				content[q.ID] = selected
			}
		} else if len(q.Options) > 0 {
			if len(selected) > 0 {
				content[q.ID] = selected[0]
			}
		} else if len(custom) > 0 {
			content[q.ID] = strings.Join(custom, ", ")
		}
		if otherKey := otherFields[q.ID]; otherKey != "" && len(custom) > 0 {
			content[otherKey] = strings.Join(custom, ", ")
		}
	}
	return content
}

// codexTokenCounts is one of Codex's token usage breakdowns.
type codexTokenCounts struct {
	TotalTokens           int64 `json:"totalTokens"`
	InputTokens           int64 `json:"inputTokens"`
	CachedInputTokens     int64 `json:"cachedInputTokens"`
	OutputTokens          int64 `json:"outputTokens"`
	ReasoningOutputTokens int64 `json:"reasoningOutputTokens"`
}

// codexItemDiff is the patch of a Codex fileChange item, for the approval card.
func codexItemDiff(item map[string]any) string {
	if t, _ := item["type"].(string); t != "fileChange" {
		return ""
	}
	changes, _ := item["changes"].([]any)
	var parts []string
	for _, raw := range changes {
		cm, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		path, _ := cm["path"].(string)
		diff := firstStringField(cm, "diff", "unified_diff", "content")
		if diff == "" {
			continue
		}
		if path != "" && !strings.HasPrefix(diff, "---") {
			diff = fmt.Sprintf("--- a/%s\n+++ b/%s\n%s", path, path, diff)
		}
		parts = append(parts, diff)
	}
	return truncateStr(strings.Join(parts, "\n"), 8000)
}

// codexLegacyPatchPreview is the patch of a legacy applyPatchApproval request.
func codexLegacyPatchPreview(fileChanges map[string]any) string {
	if len(fileChanges) == 0 {
		return ""
	}
	paths := make([]string, 0, len(fileChanges))
	for path := range fileChanges {
		paths = append(paths, path)
	}
	sort.Strings(paths)
	var parts []string
	for _, path := range paths {
		change, _ := fileChanges[path].(map[string]any)
		if inner, ok := change["update"].(map[string]any); ok {
			change = inner
		}
		diff := firstStringField(change, "unified_diff", "diff", "content")
		parts = append(parts, fmt.Sprintf("--- a/%s\n+++ b/%s\n%s", path, path, diff))
	}
	return truncateStr(strings.Join(parts, "\n"), 8000)
}

func (c *CodexAppServerAdapter) handleCodexUserInput(state *codexTurnState, client *JSONRPCClient, id json.RawMessage, params json.RawMessage) {
	var p struct {
		ThreadID  string `json:"threadId"`
		Questions []struct {
			ID       string `json:"id"`
			Header   string `json:"header"`
			Question string `json:"question"`
			IsOther  bool   `json:"isOther"`
			IsSecret bool   `json:"isSecret"`
			Options  []struct {
				Label       string `json:"label"`
				Description string `json:"description"`
			} `json:"options"`
		} `json:"questions"`
	}
	_ = json.Unmarshal(params, &p)

	if state == nil || state.req.QuestionHandler == nil || len(p.Questions) == 0 {
		_ = client.Respond(id, map[string]any{"answers": map[string]any{}})
		return
	}

	items := make([]model.QuestionItem, 0, len(p.Questions))
	for _, q := range p.Questions {
		opts := make([]model.QuestionOption, 0, len(q.Options))
		for _, o := range q.Options {
			opts = append(opts, model.QuestionOption{
				Value:       o.Label,
				Label:       o.Label,
				Description: o.Description,
			})
		}
		items = append(items, model.QuestionItem{
			ID:         q.ID,
			Header:     q.Header,
			Question:   q.Question,
			Options:    opts,
			AllowOther: q.IsOther || len(opts) == 0,
			IsSecret:   q.IsSecret,
		})
	}

	resp, err := state.req.QuestionHandler(state.ctx, UserQuestionRequest{
		ThreadID:  state.req.ThreadID,
		ProjectID: state.req.ProjectID,
		MemberID:  state.req.MemberID,
		Title:     i18n.T(state.ctx, "확인이 필요합니다", "Confirmation Required"),
		Questions: items,
	})
	if err != nil || !strings.EqualFold(resp.Action, "accept") {
		_ = client.Respond(id, map[string]any{"answers": map[string]any{}})
		return
	}

	answers := make(map[string]any, len(items))
	for _, q := range items {
		rawVals := resp.Answers[q.ID]
		cleaned := make([]string, 0, len(rawVals))
		for _, v := range rawVals {
			v = strings.TrimSpace(strings.TrimPrefix(v, "other:"))
			if v != "" {
				cleaned = append(cleaned, v)
			}
		}
		if len(cleaned) > 0 {
			answers[q.ID] = map[string]any{"answers": cleaned}
		}
	}
	if note := model.FormatQuestionAttachmentsNote(resp.Attachments); note != "" && len(items) > 0 {
		first := items[0].ID
		var existing []string
		if m, ok := answers[first].(map[string]any); ok {
			existing, _ = m["answers"].([]string)
		}
		answers[first] = map[string]any{"answers": append(existing, note)}
	}
	_ = client.Respond(id, map[string]any{"answers": answers})
}

// CodexTurnSandboxPolicy builds the v2 TurnStartParams.sandboxPolicy object so switching
// accessMode mid-thread (e.g. default -> plan -> full_access) takes effect immediately.
func CodexTurnSandboxPolicy(mode model.AccessMode, cwd string) map[string]any {
	switch mode {
	case model.AccessFullAccess:
		return map[string]any{"type": "dangerFullAccess"}
	case model.AccessPlan:
		return map[string]any{"type": "readOnly", "networkAccess": false}
	default:
		roots := []string{}
		if strings.TrimSpace(cwd) != "" {
			roots = []string{cwd}
		}
		return map[string]any{
			"type":          "workspaceWrite",
			"writableRoots": roots,
			"networkAccess": false,
		}
	}
}

func (c *CodexAppServerAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	w, err := c.getOrStartWorker(req)
	if err != nil {
		return nil, err
	}

	w.mu.Lock()
	codexThreadID := w.threadMap[req.ThreadID]
	prevCwd := w.threadCwd[req.ThreadID]
	plugins := w.plugins[req.ThreadID]
	if codexThreadID != "" && prevCwd != "" && req.WorkspacePath != "" && filepath.Clean(prevCwd) != filepath.Clean(req.WorkspacePath) {
		delete(w.threadMap, req.ThreadID)
		delete(w.threadCwd, req.ThreadID)
		delete(w.plugins, req.ThreadID)
		codexThreadID = ""
	}
	w.mu.Unlock()
	if codexThreadID == "" && strings.TrimSpace(req.ResumeSessionID) != "" && req.ThreadID != "" {
		// The daemon restarted: pick the thread's Codex thread back up instead of replaying the conversation.
		if resumed, rErr := c.resumeThread(ctx, w, req, req.ResumeSessionID); rErr == nil {
			codexThreadID = resumed
			plugins = pluginBindingOf(req)
		} else {
			log.Printf("codex: thread %s starts a new Codex thread, thread/resume %s failed: %v", req.ThreadID, req.ResumeSessionID, rErr)
		}
	}
	promptText := req.Prompt
	if codexThreadID == "" {
		promptText = PromptWithHistoryCtx(ctx, req.HistorySummary, req.Prompt)
	}

	sandbox, approvalPolicy := CodexSandboxAndPolicy(req.AccessMode)
	if codexThreadID != "" && pluginsStale(plugins, req) {
		// Forking keeps the conversation and connects the copy to the plugin gateway with the turn's token.
		forkParams := map[string]any{"threadId": codexThreadID, "cwd": req.WorkspacePath, "sandbox": sandbox, "approvalPolicy": approvalPolicy}
		if config := codexThreadConfig(req); config != nil {
			forkParams["config"] = config
		}
		markCodexEphemeral(forkParams, req, true)
		var forked struct {
			Thread struct {
				ID string `json:"id"`
			} `json:"thread"`
		}
		raw, err := w.client.Call(ctx, "thread/fork", forkParams)
		if err == nil {
			err = json.Unmarshal(raw, &forked)
		}
		if err == nil && forked.Thread.ID != "" {
			codexThreadID = forked.Thread.ID
			w.mu.Lock()
			w.threadMap[req.ThreadID] = codexThreadID
			w.threadCwd[req.ThreadID] = req.WorkspacePath
			w.plugins[req.ThreadID] = pluginBindingOf(req)
			w.mu.Unlock()
			req.reportSession(model.ProviderCodex, codexThreadID, "")
		} else {
			// The turn still runs on the thread as it is. Its plugin tools may be out of date or refuse the old token.
			log.Printf("codex: thread %s keeps its old plugin connection, fork failed: %v", req.ThreadID, err)
		}
	}
	if codexThreadID == "" {
		startParams := map[string]any{
			"cwd":            req.WorkspacePath,
			"sandbox":        sandbox,
			"approvalPolicy": approvalPolicy,
		}
		if req.WireModel != "" {
			startParams["model"] = req.WireModel
		}
		if config := codexThreadConfig(req); config != nil {
			startParams["config"] = config
		}
		markCodexEphemeral(startParams, req, false)
		thRaw, err := w.client.Call(ctx, "thread/start", startParams)
		if err != nil {
			return &TurnResult{RateLimited: isRateLimitError(err)}, err
		}
		var th struct {
			Thread struct {
				ID string `json:"id"`
			} `json:"thread"`
		}
		_ = json.Unmarshal(thRaw, &th)
		codexThreadID = th.Thread.ID
		if codexThreadID == "" {
			return nil, errors.New("codex thread/start returned empty thread id")
		}
		if req.ThreadID != "" {
			w.mu.Lock()
			w.threadMap[req.ThreadID] = codexThreadID
			w.threadCwd[req.ThreadID] = req.WorkspacePath
			w.plugins[req.ThreadID] = pluginBindingOf(req)
			w.mu.Unlock()
		}
		req.reportSession(model.ProviderCodex, codexThreadID, "")
	}

	state := &codexTurnState{
		ctx:           ctx,
		req:           req,
		emit:          emit,
		morphThreadID: req.ThreadID,
		codexThreadID: codexThreadID,
		toolBlocks:    make(map[string]*model.TurnBlock),
		itemDiffs:     make(map[string]string),
		done:          make(chan struct{}),
	}
	w.mu.Lock()
	w.turns[codexThreadID] = state
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		delete(w.turns, codexThreadID)
		w.mu.Unlock()
	}()

	turnParams := map[string]any{
		"threadId":       codexThreadID,
		"input":          codexInputs(promptText, req.Images),
		"cwd":            req.WorkspacePath,
		"approvalPolicy": approvalPolicy,
		"sandboxPolicy":  CodexTurnSandboxPolicy(req.AccessMode, req.WorkspacePath),
	}
	if req.WireModel != "" {
		turnParams["model"] = req.WireModel
	}
	if req.ReasoningEffort != "" {
		turnParams["effort"] = string(req.ReasoningEffort)
	}
	turnRaw, err := w.client.Call(ctx, "turn/start", turnParams)
	if err != nil {
		return &TurnResult{RateLimited: isRateLimitError(err)}, err
	}
	var started struct {
		Turn struct {
			ID string `json:"id"`
		} `json:"turn"`
	}
	_ = json.Unmarshal(turnRaw, &started)
	w.mu.Lock()
	state.turnID = started.Turn.ID
	w.mu.Unlock()

	select {
	case <-state.done:
	case <-ctx.Done():
		// Send official `turn/interrupt` so Codex stops burning tokens and frees the thread immediately.
		if started.Turn.ID != "" {
			intCtx, intCancel := context.WithTimeout(context.Background(), 3*time.Second)
			_, _ = w.client.Call(intCtx, "turn/interrupt", map[string]any{
				"threadId": codexThreadID,
				"turnId":   started.Turn.ID,
			})
			intCancel()
		}
		return nil, ctx.Err()
	case <-w.client.closed:
		if detail := w.client.stderrBuf.String(); detail != "" {
			return nil, fmt.Errorf("codex app-server exited during turn: %s", detail)
		}
		return nil, errors.New("codex app-server exited during turn")
	}

	w.mu.Lock()
	text := strings.TrimSpace(state.lastMessage)
	if text == "" {
		text = strings.TrimSpace(state.text.String())
	}
	errMsg := state.errMsg
	totalTokens := state.totalTokens
	usage := state.usage
	w.mu.Unlock()

	if errMsg != "" {
		wrapped := errors.New(errMsg)
		return &TurnResult{RateLimited: isRateLimitError(wrapped)}, wrapped
	}

	estTokens := int64(len(req.Prompt)+len(text)) / 3
	if totalTokens > 0 {
		estTokens = totalTokens
	}
	return &TurnResult{
		ResponseText:    text,
		EstimatedTokens: estTokens,
		SessionID:       codexThreadID,
		Usage:           usage,
	}, nil
}

// codexThreadParams are the settings a Codex thread starts, resumes or forks with.
func codexThreadParams(req TurnRequest) map[string]any {
	sandbox, approvalPolicy := CodexSandboxAndPolicy(req.AccessMode)
	params := map[string]any{
		"cwd":            req.WorkspacePath,
		"sandbox":        sandbox,
		"approvalPolicy": approvalPolicy,
	}
	if config := codexThreadConfig(req); config != nil {
		params["config"] = config
	}
	return params
}

// markCodexEphemeral keeps a side chat's Codex thread in memory only, so it never joins the member's Codex history.
// Codex returns an ephemeral fork without its turns, which the adapter does not read anyway.
func markCodexEphemeral(params map[string]any, req TurnRequest, fork bool) {
	if !req.SideChat {
		return
	}
	params["ephemeral"] = true
	if fork {
		params["excludeTurns"] = true
	}
}

// resumeThread loads a Codex thread a daemon restart left behind with the official `thread/resume`, and maps the
// Morph thread to it.
func (c *CodexAppServerAdapter) resumeThread(ctx context.Context, w *warmCodexWorker, req TurnRequest, sessionID string) (string, error) {
	params := codexThreadParams(req)
	params["threadId"] = sessionID
	if req.WireModel != "" {
		params["model"] = req.WireModel
	}
	raw, err := w.client.Call(ctx, "thread/resume", params)
	if err != nil {
		return "", err
	}
	var res struct {
		Thread struct {
			ID string `json:"id"`
		} `json:"thread"`
	}
	_ = json.Unmarshal(raw, &res)
	id := strings.TrimSpace(res.Thread.ID)
	if id == "" {
		id = sessionID
	}
	w.mu.Lock()
	w.threadMap[req.ThreadID] = id
	w.threadCwd[req.ThreadID] = req.WorkspacePath
	w.plugins[req.ThreadID] = pluginBindingOf(req)
	w.mu.Unlock()
	if id != sessionID {
		req.reportSession(model.ProviderCodex, id, "")
	}
	return id, nil
}

// ForkThread copies the source Codex thread into a new one for req.ThreadID with the official `thread/fork`, so
// the forked Morph thread continues the whole conversation natively.
func (c *CodexAppServerAdapter) ForkThread(ctx context.Context, req TurnRequest, sourceSessionID string) (string, error) {
	src := strings.TrimSpace(sourceSessionID)
	if src == "" || req.ThreadID == "" {
		return "", ErrForkUnsupported
	}
	w, err := c.getOrStartWorker(req)
	if err != nil {
		return "", err
	}
	params := codexThreadParams(req)
	params["threadId"] = src
	markCodexEphemeral(params, req, true)
	raw, err := w.client.Call(ctx, "thread/fork", params)
	if err != nil {
		return "", err
	}
	var forked struct {
		Thread struct {
			ID string `json:"id"`
		} `json:"thread"`
	}
	if err := json.Unmarshal(raw, &forked); err != nil || forked.Thread.ID == "" {
		return "", errors.New("codex thread/fork returned no thread id")
	}
	w.mu.Lock()
	w.threadMap[req.ThreadID] = forked.Thread.ID
	w.threadCwd[req.ThreadID] = req.WorkspacePath
	w.plugins[req.ThreadID] = pluginBindingOf(req)
	w.mu.Unlock()
	return forked.Thread.ID, nil
}

// HasNativeAutoCompact reports that `codex app-server` manages automatic context compaction natively.
func (c *CodexAppServerAdapter) HasNativeAutoCompact() bool { return true }

// Compact runs Codex's native compaction of the thread's context with the official `thread/compact/start`
// and waits for Codex's compaction turn lifecycle (`contextCompaction` + `turn/completed`) so updated
// token usage is captured. A thread with no Codex thread yet reports ErrCompactUnsupported.
func (c *CodexAppServerAdapter) Compact(ctx context.Context, req TurnRequest) (*CompactResult, error) {
	w, err := c.getOrStartWorker(req)
	if err != nil {
		return nil, err
	}
	w.mu.Lock()
	codexThreadID := w.threadMap[req.ThreadID]
	w.mu.Unlock()
	if codexThreadID == "" && strings.TrimSpace(req.ResumeSessionID) != "" {
		if codexThreadID, err = c.resumeThread(ctx, w, req, req.ResumeSessionID); err != nil {
			return nil, fmt.Errorf("%w: %v", ErrCompactUnsupported, err)
		}
	}
	if codexThreadID == "" {
		return nil, ErrCompactUnsupported
	}

	state := &codexTurnState{
		ctx:           ctx,
		req:           req,
		morphThreadID: req.ThreadID,
		codexThreadID: codexThreadID,
		toolBlocks:    make(map[string]*model.TurnBlock),
		itemDiffs:     make(map[string]string),
		done:          make(chan struct{}),
	}
	w.mu.Lock()
	w.turns[codexThreadID] = state
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		if w.turns[codexThreadID] == state {
			delete(w.turns, codexThreadID)
		}
		w.mu.Unlock()
	}()

	if _, err := w.client.Call(ctx, "thread/compact/start", map[string]any{"threadId": codexThreadID}); err != nil {
		return nil, err
	}
	select {
	case <-state.done:
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-w.client.closed:
		return nil, errors.New("codex app-server exited during compaction")
	}

	w.mu.Lock()
	errMsg := state.errMsg
	usage := state.usage
	preTokens := state.preCompactTokens
	w.mu.Unlock()
	if errMsg != "" {
		return nil, errors.New(errMsg)
	}
	var postTokens int64
	if usage != nil {
		postTokens = usage.ContextTokens
	}
	return &CompactResult{
		PreTokens:  preTokens,
		PostTokens: postTokens,
		Usage:      usage,
	}, nil
}

func (c *CodexAppServerAdapter) Close() error {
	c.mu.Lock()
	defer c.mu.Unlock()
	for k, w := range c.warm {
		_ = w.client.Close()
		delete(c.warm, k)
	}
	return nil
}

// EvictIdle closes warm codex app-server workers that have no active turns and have been idle longer than maxIdle.
func (c *CodexAppServerAdapter) EvictIdle(maxIdle time.Duration) int {
	if maxIdle <= 0 {
		return 0
	}
	now := time.Now()
	c.mu.Lock()
	defer c.mu.Unlock()
	evicted := 0
	for key, w := range c.warm {
		w.mu.Lock()
		busy := len(w.turns) > 0
		idle := !w.lastUsed.IsZero() && now.Sub(w.lastUsed) >= maxIdle
		w.mu.Unlock()
		if !busy && idle {
			_ = w.client.Close()
			delete(c.warm, key)
			evicted++
		}
	}
	return evicted
}

// Steer adds input to the thread's running Codex turn with the official `turn/steer`. A turn that is just
// starting gets a moment to learn its turn id.
func (c *CodexAppServerAdapter) Steer(ctx context.Context, req TurnRequest, prompt string, images []model.ImageInput) error {
	c.mu.Lock()
	w := c.warm[req.MemberID]
	c.mu.Unlock()
	if w == nil {
		return ErrSteerUnsupported
	}
	deadline := time.Now().Add(3 * time.Second)
	for {
		w.mu.Lock()
		codexThreadID := w.threadMap[req.ThreadID]
		state := w.turns[codexThreadID]
		turnID := ""
		if state != nil {
			turnID = state.turnID
		}
		w.mu.Unlock()
		if state == nil {
			return ErrSteerUnsupported
		}
		if turnID != "" {
			_, err := w.client.Call(ctx, "turn/steer", map[string]any{
				"threadId":       codexThreadID,
				"expectedTurnId": turnID,
				"input":          codexInputs(prompt, images),
			})
			return err
		}
		if time.Now().After(deadline) {
			return ErrSteerUnsupported
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(25 * time.Millisecond):
		}
	}
}

// ResetThread forgets the thread's Codex thread, so its next turn starts a new one.
func (c *CodexAppServerAdapter) ResetThread(threadID string) {
	c.mu.Lock()
	defer c.mu.Unlock()
	for _, w := range c.warm {
		w.mu.Lock()
		delete(w.threadMap, threadID)
		delete(w.threadCwd, threadID)
		w.mu.Unlock()
	}
}

// codexInputs is a request as Codex user input: the text, then images by local path or URL.
func codexInputs(text string, images []model.ImageInput) []map[string]any {
	inputs := []map[string]any{{"type": "text", "text": text}}
	for _, img := range images {
		if strings.TrimSpace(img.Path) != "" {
			inputs = append(inputs, map[string]any{
				"type": "localImage",
				"path": strings.TrimSpace(img.Path),
			})
		} else if strings.TrimSpace(img.URL) != "" {
			inputs = append(inputs, map[string]any{
				"type": "image",
				"url":  strings.TrimSpace(img.URL),
			})
		}
	}
	return inputs
}

// --- Item / Tool Formatting Helpers ---

// codexStepEvent announces a copy of a Codex tool step; commands travel as terminal events.
func codexStepEvent(tb *model.TurnBlock, threadID, timestamp string) *model.StreamEvent {
	cp := *tb
	evType := "tool_call"
	if tb.Kind == model.BlockTerminal {
		evType = "terminal"
	}
	return &model.StreamEvent{Type: evType, ThreadID: threadID, Block: &cp, Timestamp: timestamp}
}

// firstStringField returns the first non-empty string among the named fields of a tool input.
func firstStringField(input map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := input[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

func buildCodexItemBlock(item map[string]any, defaultStatus string) *model.TurnBlock {
	itemType, _ := item["type"].(string)
	itemID, _ := item["id"].(string)
	if itemID == "" {
		itemID = fmt.Sprintf("%s-%d", itemType, time.Now().UnixNano())
	}
	status := defaultStatus
	if s, ok := item["status"].(string); ok && s != "" {
		status = normalizeToolStatus(s)
	}

	switch itemType {
	case "commandExecution":
		cmdStr := formatCodexCommand(item["command"])
		toolKind, readPath := codexCommandKind(item["commandActions"])
		tb := &model.TurnBlock{
			ID:         "blk-" + sanitizeIdentifier(itemID),
			Kind:       model.BlockTerminal,
			ToolCallID: itemID,
			ToolName:   "commandExecution",
			ToolKind:   toolKind,
			Title:      cmdStr,
			Command:    cmdStr,
			FilePath:   readPath,
			Status:     status,
		}
		if out, ok := item["aggregatedOutput"].(string); ok && out != "" {
			tb.Stdout = truncateStr(out, 12000)
		}
		if ec, ok := item["exitCode"].(float64); ok {
			v := int(ec)
			tb.ExitCode = &v
			if v != 0 {
				tb.Status = "error"
			}
		}
		return tb
	case "fileChange":
		var paths []string
		if changes, ok := item["changes"].([]any); ok {
			for _, raw := range changes {
				if cm, ok := raw.(map[string]any); ok {
					if p, ok := cm["path"].(string); ok && p != "" {
						paths = append(paths, p)
					}
				}
			}
		}
		title := "Edited file"
		if len(paths) == 1 {
			title = "Edited " + filepath.Base(paths[0])
		} else if len(paths) > 1 {
			title = fmt.Sprintf("Edited %d files (%s)", len(paths), filepath.Base(paths[0]))
		}
		tb := &model.TurnBlock{
			ID:         "blk-" + sanitizeIdentifier(itemID),
			Kind:       model.BlockToolCall,
			ToolCallID: itemID,
			ToolName:   "fileChange",
			ToolKind:   model.ToolKindEdit,
			Title:      title,
			Status:     status,
		}
		if len(paths) > 0 {
			tb.FilePath = paths[0]
		}
		return tb
	case "mcpToolCall":
		toolName, _ := item["tool"].(string)
		serverName, _ := item["server"].(string)
		title := humanizeRawToolLabel(toolName, toolName)
		if serverName != "" && title != "" {
			title = serverName + " · " + title
		} else if serverName != "" && toolName != "" {
			title = serverName + " · " + strings.ReplaceAll(toolName, "_", " ")
		}
		toolKind := model.ToolKindOther
		toolProvider := ""
		if serverName == PluginsServerName {
			args, _ := item["arguments"].(map[string]any)
			pluginTool, effArgs, _ := unwrapMorphPluginCall("mcp__"+PluginsServerName+"__"+toolName, "", args)
			if pluginTool == "" {
				pluginTool = toolName
			}
			pLabel, pKind, pProv := describeMorphPluginTool(pluginTool, effArgs)
			if pLabel != "" {
				title = pLabel
			} else if toolName != "" {
				title = humanizeRawToolLabel(toolName, toolName)
			}
			if pKind != "" {
				toolKind = pKind
			}
			if pProv != "" {
				toolProvider = pProv
			}
		} else if isBrowserTool(serverName, toolName) {
			toolKind = model.ToolKindBrowser
		} else if isAgentTool(serverName, toolName) {
			toolKind = model.ToolKindAgent
		}
		rawOut := extractToolOutputText(item["result"], nil)
		args, _ := item["arguments"].(map[string]any)
		fullToolName := toolName
		if serverName != "" {
			fullToolName = "mcp__" + serverName + "__" + toolName
		}
		return &model.TurnBlock{
			ID:           "blk-" + sanitizeIdentifier(itemID),
			Kind:         model.BlockToolCall,
			ToolCallID:   itemID,
			ToolName:     toolName,
			ToolKind:     toolKind,
			ToolProvider: toolProvider,
			ToolPreview:  extractToolPreview(fullToolName, title, args, rawOut, status),
			Title:        title,
			Content:      truncateStr(rawOut, 4000),
			Status:       status,
		}
	case "collabAgentToolCall":
		toolName, _ := item["tool"].(string)
		title := firstStringField(item, "prompt", "receiverThreadId", "agentRole", "role")
		if title == "" {
			title = humanizeRawToolLabel(toolName, toolName)
		}
		return &model.TurnBlock{
			ID:         "blk-" + sanitizeIdentifier(itemID),
			Kind:       model.BlockToolCall,
			ToolCallID: itemID,
			ToolName:   toolName,
			ToolKind:   model.ToolKindAgent,
			Title:      truncateStr(title, 80),
			Status:     status,
		}
	case "webSearch":
		q, _ := item["query"].(string)
		title := "Web search"
		if q != "" {
			title = "Search: " + truncateStr(q, 80)
		}
		return &model.TurnBlock{
			ID:         "blk-" + sanitizeIdentifier(itemID),
			Kind:       model.BlockToolCall,
			ToolCallID: itemID,
			ToolName:   "webSearch",
			ToolKind:   model.ToolKindWeb,
			Title:      title,
			Status:     status,
		}
	default:
		return nil
	}
}

func formatCodexCommand(raw any) string {
	switch v := raw.(type) {
	case string:
		return strings.TrimSpace(v)
	case []any:
		parts := make([]string, 0, len(v))
		for _, el := range v {
			if s, ok := el.(string); ok {
				parts = append(parts, s)
			}
		}
		return strings.TrimSpace(strings.Join(parts, " "))
	default:
		return ""
	}
}

func normalizeToolStatus(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "completed", "ok", "succeeded", "done":
		return "ok"
	case "failed", "error", "declined", "cancelled":
		return "error"
	case "in_progress", "inprogress", "running", "pending":
		return "running"
	default:
		if raw == "" {
			return "ok"
		}
		return strings.ToLower(raw)
	}
}

func extractToolOutputText(rawOutput any, contentRaw json.RawMessage) string {
	if s, ok := rawOutput.(string); ok && strings.TrimSpace(s) != "" {
		return s
	}
	if m, ok := rawOutput.(map[string]any); ok {
		for _, k := range []string{"output", "stdout", "text", "content"} {
			if s, ok := m[k].(string); ok && strings.TrimSpace(s) != "" {
				return s
			}
		}
		if arr, ok := m["content"].([]any); ok {
			if s := extractToolOutputText(arr, nil); strings.TrimSpace(s) != "" {
				return s
			}
		}
	}
	if arr, ok := rawOutput.([]any); ok {
		var parts []string
		for _, el := range arr {
			if m, ok := el.(map[string]any); ok {
				if s, ok := m["text"].(string); ok && s != "" {
					parts = append(parts, s)
				}
			}
		}
		if len(parts) > 0 {
			return strings.Join(parts, "\n")
		}
	}
	if len(contentRaw) > 0 {
		var items []struct {
			Content struct {
				Text string `json:"text"`
			} `json:"content"`
			Text string `json:"text"`
		}
		if json.Unmarshal(contentRaw, &items) == nil {
			var parts []string
			for _, it := range items {
				if it.Content.Text != "" {
					parts = append(parts, it.Content.Text)
				} else if it.Text != "" {
					parts = append(parts, it.Text)
				}
			}
			if len(parts) > 0 {
				return strings.Join(parts, "\n")
			}
		}
	}
	return ""
}

func truncateStr(s string, max int) string {
	if max <= 0 || len(s) <= max {
		return s
	}
	runes := []rune(s)
	if len(runes) <= max {
		return s
	}
	return string(runes[:max]) + "\n... [truncated]"
}

// RunWorkspaceCommand executes safe terminal commands inside the project workspace.
func RunWorkspaceCommand(ctx context.Context, cwd string, command string) (stdout, stderr string, exitCode int, err error) {
	return RunWorkspaceCommandWithEnv(ctx, cwd, command, nil)
}

func RunWorkspaceCommandWithEnv(ctx context.Context, cwd string, command string, projectEnv map[string]string) (stdout, stderr string, exitCode int, err error) {
	if strings.TrimSpace(command) == "" {
		return "", "", 1, errors.New("empty command")
	}
	cmd := exec.CommandContext(ctx, "sh", "-c", command)
	if cwd != "" {
		cmd.Dir = cwd
	}
	cmd.Env = MergeProjectEnv(SanitizeChildEnv(os.Environ()), projectEnv)
	var outB, errB strings.Builder
	cmd.Stdout = &outB
	cmd.Stderr = &errB
	runErr := cmd.Run()
	code := 0
	if runErr != nil {
		var exitErr *exec.ExitError
		if errors.As(runErr, &exitErr) {
			code = exitErr.ExitCode()
			runErr = nil
		} else {
			code = 1
		}
	}
	return outB.String(), errB.String(), code, runErr
}

// DetectNativeCLIAvailability checks whether official agy, claude, and codex CLIs exist on disk
// without spawning any process.
func DetectNativeCLIAvailability() map[string]bool {
	return map[string]bool{
		string(model.ProviderAgy):    findOfficialCLI("agy") != "",
		string(model.ProviderClaude): findOfficialCLI("claude") != "",
		string(model.ProviderCodex):  findOfficialCLI("codex") != "",
	}
}

func resolveOfficialCLI(binaryPath string) string {
	trimmed := strings.TrimSpace(binaryPath)
	if trimmed == "" {
		return trimmed
	}
	if strings.ContainsRune(trimmed, os.PathSeparator) || strings.ContainsRune(trimmed, '/') {
		return trimmed
	}
	if resolved := findOfficialCLI(trimmed); resolved != "" {
		return resolved
	}
	return trimmed
}

func findOfficialCLI(name string) string {
	if p, err := exec.LookPath(name); err == nil && p != "" {
		return p
	}
	home, _ := os.UserHomeDir()
	candidates := []string{
		filepath.Join("/opt/homebrew/bin", name),
		filepath.Join("/usr/local/bin", name),
	}
	if home != "" {
		candidates = append(candidates,
			filepath.Join(home, ".local", "bin", name),
			filepath.Join(home, ".npm-global", "bin", name),
			filepath.Join(home, ".bun", "bin", name),
			filepath.Join(home, ".cargo", "bin", name),
		)
	}
	for _, p := range candidates {
		if info, err := os.Stat(p); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return p
		}
	}
	return ""
}

// Orchestrator dispatches turns across morphcode's built-in Go Morph Harness or per-provider
// official CLI adapters using the user's own local CLI auth or configured API keys.
type Orchestrator struct {
	Providers         *router.ProviderStore
	Adapters          map[model.Provider]Adapter
	NativeCLIAdapters map[model.Provider]Adapter
	AutoClassifier    AutoClassifier
}

// NativeCLIAvailabilityGen returns a monotonic counter bumped whenever native CLI detection refreshes.
func NativeCLIAvailabilityGen() uint64 {
	return nativeCLIGen.Load()
}

var nativeCLIGen atomic.Uint64

// isAdapterBinaryAvailable reports whether a real CLI adapter whose BinaryPath is a bare/default name
// can actually be located on disk. Mock adapters, NativeAdapter, and adapters configured with explicit
// paths (such as test fakes) always return true.
func isAdapterBinaryAvailable(a Adapter) bool {
	if a == nil {
		return false
	}
	var bin string
	switch ad := a.(type) {
	case *ClaudeCLIAdapter:
		bin = strings.TrimSpace(ad.BinaryPath)
		if bin == "" {
			bin = "claude"
		}
	case *CodexAppServerAdapter:
		bin = strings.TrimSpace(ad.BinaryPath)
		if bin == "" {
			bin = "codex"
		}
	case *AgyACPAdapter:
		bin = strings.TrimSpace(ad.BinaryPath)
		if bin == "" {
			bin = "agy"
		}
	default:
		return true
	}
	if filepath.IsAbs(bin) || strings.ContainsRune(bin, filepath.Separator) {
		return true
	}
	return findOfficialCLI(bin) != ""
}

// NativeCLIAvailable reports whether the official native CLI adapter for provider is available on disk.
func (o *Orchestrator) NativeCLIAvailable(provider model.Provider) bool {
	if o == nil {
		return false
	}
	if provider == model.ProviderAgy {
		a, ok := o.selectAdapter(provider, TurnRequest{})
		return ok && isAdapterBinaryAvailable(a)
	}
	a := o.NativeCLIAdapters[provider]
	return a != nil && isAdapterBinaryAvailable(a)
}

func (o *Orchestrator) canRunProvider(provider model.Provider, req TurnRequest) bool {
	if o == nil {
		return false
	}
	adapter, ok := o.selectAdapter(provider, req)
	if !ok || adapter == nil {
		return false
	}
	switch ad := adapter.(type) {
	case *AgyACPAdapter, *ClaudeCLIAdapter, *CodexAppServerAdapter:
		return isAdapterBinaryAvailable(ad)
	case *NativeAdapter:
		if ad.StreamOverride != nil {
			return true
		}
		if o.Providers != nil && o.Providers.HasAPIKey(provider) {
			return true
		}
		if provider == model.ProviderClaude || provider == model.ProviderCodex {
			return o.NativeCLIAvailable(provider)
		}
		return false
	default:
		return true
	}
}

// UsesSameNativeSession reports whether switching from prevProvider to nextProvider keeps the
// thread inside the same built-in Go NativeAdapter session.
func (o *Orchestrator) UsesSameNativeSession(prevProvider, nextProvider model.Provider, req TurnRequest) bool {
	if o == nil || prevProvider == "" || nextProvider == "" {
		return false
	}
	prevAdapter, ok1 := o.selectAdapter(prevProvider, req)
	nextAdapter, ok2 := o.selectAdapter(nextProvider, req)
	if !ok1 || !ok2 || prevAdapter == nil || prevAdapter != nextAdapter {
		return false
	}
	_, isNative := prevAdapter.(*NativeAdapter)
	return isNative
}

// CheckModelAvailability validates whether targetModel can run locally before interrupting an active turn.
func (o *Orchestrator) CheckModelAvailability(ctx context.Context, req TurnRequest, targetModel string) error {
	if o == nil {
		return nil
	}
	trimmed := strings.TrimSpace(targetModel)
	if trimmed == "" {
		return nil
	}
	low := strings.ToLower(trimmed)
	if low == "auto" || low == "combo/auto" {
		for _, p := range []model.Provider{model.ProviderAgy, model.ProviderClaude, model.ProviderCodex, model.ProviderDeepSeek} {
			if o.canRunProvider(p, req) {
				return nil
			}
		}
		if o.Providers == nil && (len(o.Adapters) > 0 || len(o.NativeCLIAdapters) > 0) {
			return nil
		}
		return fmt.Errorf("%s", i18n.T(ctx, "가용한 AI 엔진이 없습니다. CLI를 설치하거나 설정에서 API 키를 입력해 주세요", "No available AI engine. Install a CLI or configure an API key in Settings"))
	}
	if low == model.ModelOrchestrator {
		resolved := o.resolveOrchestratorRequest(TurnRequest{
			MemberID:          req.MemberID,
			ModelID:           model.ModelOrchestrator,
			OrchestratorModel: req.OrchestratorModel,
			ProviderHarnesses: req.ProviderHarnesses,
			IsOrchestrator:    true,
		})
		return o.CheckModelAvailability(ctx, resolved, resolved.ModelID)
	}
	if o.Providers != nil {
		if _, _, matched := o.Providers.MatchModel(trimmed); matched {
			if o.findNativeAdapter() == nil {
				return fmt.Errorf("%s", i18n.T(ctx, "커스텀 프로바이더 어댑터를 사용할 수 없습니다", "Custom provider adapter is unavailable"))
			}
			return nil
		}
	}
	provider, _ := router.ResolveModelProvider(trimmed, "")
	adapter, ok := o.selectAdapter(provider, req)
	if !ok || adapter == nil {
		return fmt.Errorf("%s", i18n.Tf(ctx, "%s 모델 어댑터가 설정되어 있지 않습니다", "No adapter configured for %s", provider))
	}
	if o.Providers != nil && !o.canRunProvider(provider, req) {
		return fmt.Errorf("%s", i18n.Tf(ctx, "%s 엔진이 설정되어 있지 않습니다", "%s engine is not configured", provider))
	}
	return nil
}

// ResolveAutoTurn selects the concrete provider, wire model, and effort for an "auto" TurnRequest.
func (o *Orchestrator) ResolveAutoTurn(ctx context.Context, req TurnRequest) (AutoRouteSelection, error) {
	canRun := func(p model.Provider) bool { return o.canRunProvider(p, req) }
	if o.Providers == nil {
		canRun = func(p model.Provider) bool {
			a, ok := o.selectAdapter(p, req)
			return ok && a != nil
		}
	}
	sel, ok := SelectAutoRoute(ctx, AutoRouteInput{
		MemberID:    req.MemberID,
		ThreadID:    req.ThreadID,
		Prompt:      req.Prompt,
		ImagesCount: len(req.Images),
		AccessMode:  req.AccessMode,
		AutoContext: req.AutoContext,
		CanRun:      canRun,
		Classifier:  o.AutoClassifier,
	})
	if !ok {
		return AutoRouteSelection{}, fmt.Errorf("%s", i18n.T(ctx, "가용한 AI 엔진이 없습니다. CLI를 설치하거나 설정에서 API 키를 입력해 주세요", "No available AI engine. Install a CLI or configure an API key in Settings"))
	}
	return sel, nil
}

// DeferredSnapshotAdapter is implemented by adapters that guarantee they call req.WaitPreTurnSnapshot()
// before performing any workspace mutation, allowing the server to overlap git snapshotting with session
// setup and first-token LLM latency.
type DeferredSnapshotAdapter interface {
	SupportsDeferredPreTurnSnapshot() bool
}

// SupportsDeferredPreTurnSnapshot reports whether the adapter selected for req guarantees calling
// req.WaitPreTurnSnapshot() before any workspace mutation.
func (o *Orchestrator) SupportsDeferredPreTurnSnapshot(req TurnRequest) bool {
	if o == nil {
		return false
	}
	req = o.resolveOrchestratorRequest(req)
	if o.Providers != nil {
		if _, _, matched := o.Providers.MatchModel(req.ModelID); matched {
			return o.findNativeAdapter() != nil
		}
	}
	provider, _ := router.ResolveModelProvider(req.ModelID, req.Prompt)
	adapter, ok := o.selectAdapter(provider, req)
	if !ok || adapter == nil {
		return false
	}
	if d, ok := adapter.(DeferredSnapshotAdapter); ok {
		return d.SupportsDeferredPreTurnSnapshot()
	}
	return false
}

func (o *Orchestrator) allUniqueAdapters() []Adapter {
	seen := make(map[Adapter]bool, len(o.Adapters)+len(o.NativeCLIAdapters))
	out := make([]Adapter, 0, len(o.Adapters)+len(o.NativeCLIAdapters))
	for _, a := range o.Adapters {
		if a != nil && !seen[a] {
			seen[a] = true
			out = append(out, a)
		}
	}
	for _, a := range o.NativeCLIAdapters {
		if a != nil && !seen[a] {
			seen[a] = true
			out = append(out, a)
		}
	}
	return out
}

func (o *Orchestrator) findNativeAdapter() *NativeAdapter {
	for _, a := range o.Adapters {
		if na, ok := a.(*NativeAdapter); ok {
			return na
		}
	}
	return nil
}

// resolveOrchestratorRequest expands the selectable "orchestrator" model ID to the member's
// configured backing model (OrchestratorModel) while pinning IsOrchestrator=true so the turn
// runs on morphcode's Go Morph Harness and stores its session under ProviderOrchestrator.
func (o *Orchestrator) resolveOrchestratorRequest(req TurnRequest) TurnRequest {
	isOrch := req.IsOrchestrator ||
		strings.EqualFold(strings.TrimSpace(req.ModelID), model.ModelOrchestrator) ||
		req.Provider == model.ProviderOrchestrator
	if !isOrch {
		return req
	}
	req.IsOrchestrator = true
	if req.ResumeSessionID == "" && req.ProviderSessions != nil {
		req.ResumeSessionID = req.ProviderSessions[string(model.ProviderOrchestrator)]
	}
	if req.Provider == model.ProviderOrchestrator {
		req.Provider = ""
	}
	if strings.EqualFold(strings.TrimSpace(req.ModelID), model.ModelOrchestrator) || strings.TrimSpace(req.ModelID) == "" {
		backing := strings.TrimSpace(req.OrchestratorModel)
		low := strings.ToLower(backing)
		if backing == "" || low == "auto" || low == model.ModelOrchestrator {
			backing = model.DefaultOrchestratorModel
		}
		req.ModelID = backing
	}
	return req
}

// selectAdapter resolves whether provider runs on the built-in Go morphcode harness
// or the provider's official local CLI adapter.
func (o *Orchestrator) selectAdapter(provider model.Provider, req TurnRequest) (Adapter, bool) {
	// Antigravity (agy) always runs through the official local `agy acp` CLI adapter.
	if provider == model.ProviderAgy {
		if a, ok := o.NativeCLIAdapters[model.ProviderAgy]; ok && a != nil {
			return a, true
		}
		if a, ok := o.Adapters[model.ProviderAgy]; ok && a != nil {
			if _, isNative := a.(*NativeAdapter); !isNative {
				return a, true
			}
		}
		return nil, false
	}
	if req.IsOrchestrator || provider == model.ProviderOrchestrator {
		if na := o.findNativeAdapter(); na != nil {
			return na, true
		}
	}
	explicitHarness := ""
	if req.ProviderHarnesses != nil {
		explicitHarness = strings.ToLower(strings.TrimSpace(req.ProviderHarnesses[string(provider)]))
		if explicitHarness == model.HarnessEngineNative {
			if a, ok := o.NativeCLIAdapters[provider]; ok && a != nil {
				return a, true
			}
		}
	}
	// If no API key is configured for Claude/Codex (and the caller did not explicitly request Morph Code's built-in harness),
	// automatically prefer the user's local official CLI when available.
	if explicitHarness != model.HarnessEngineMorphcode &&
		(provider == model.ProviderClaude || provider == model.ProviderCodex) &&
		(o.Providers == nil || !o.Providers.HasAPIKey(provider)) {
		if a, ok := o.NativeCLIAdapters[provider]; ok && a != nil {
			return a, true
		}
	}
	a, ok := o.Adapters[provider]
	return a, ok && a != nil
}

// Close terminates all warm adapter child processes cleanly during shutdown.
func (o *Orchestrator) Close() error {
	if o == nil {
		return nil
	}
	var firstErr error
	for _, a := range o.allUniqueAdapters() {
		if err := a.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
	}
	return firstErr
}

// EvictIdle closes idle warm CLI workers and idle in-memory sessions across all adapters.
func (o *Orchestrator) EvictIdle(maxIdle time.Duration) int {
	if o == nil || maxIdle <= 0 {
		return 0
	}
	type idleEvictor interface {
		EvictIdle(maxIdle time.Duration) int
	}
	evicted := 0
	for _, a := range o.allUniqueAdapters() {
		if ev, ok := a.(idleEvictor); ok {
			evicted += ev.EvictIdle(maxIdle)
		}
	}
	return evicted
}

func (o *Orchestrator) applyEndpoint(req *TurnRequest, provider model.Provider, customID string) {
	if o == nil || o.Providers == nil {
		return
	}
	ep, err := o.Providers.ResolveEndpoint(provider, customID)
	if err != nil {
		return
	}
	if req.BaseURL == "" {
		req.BaseURL = ep.BaseURL
	}
	if req.APIKey == "" {
		req.APIKey = ep.APIKey
	}
	if len(req.Headers) == 0 && len(ep.Headers) > 0 {
		req.Headers = ep.Headers
	}
	if req.CustomProtocol == "" && ep.Protocol != "" {
		req.CustomProtocol = ep.Protocol
	}
}

func (o *Orchestrator) Dispatch(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	if req.IsInternalMemory {
		req.AccessMode = model.AccessPlan
		req.UseExclusiveMCP = true
		req.ExclusiveMCPServers = nil
		req.HookRunner = nil
		req.ThreadID = ""
		req.IsOrchestrator = false
	}
	req = o.resolveOrchestratorRequest(req)
	if req.ResolveEndpoint == nil && o.Providers != nil {
		req.ResolveEndpoint = o.Providers.ResolveEndpoint
	}
	if req.DispatchWorker == nil {
		req.DispatchWorker = func(subCtx context.Context, workerReq TurnRequest) (*TurnResult, error) {
			workerReq.IsOrchestrator = false
			workerReq.OrchestratorModel = ""
			workerReq.WorkerDefaultModel = ""
			workerReq.WorkerEffort = ""
			workerReq.DispatchWorker = nil // prevent nested worker recursion
			return o.Dispatch(subCtx, workerReq, workerReq.WorkerEmit)
		}
	}
	// 1. Dynamic user-registered custom providers (`<customProviderID>/<wireModel>`).
	if o.Providers != nil {
		if cp, customWire, matched := o.Providers.MatchModel(req.ModelID); matched {
			req.Provider = model.Provider(cp.ID)
			req.WireModel = customWire
			req.CustomProviderID = cp.ID
			req.CustomProtocol = cp.Protocol
			o.applyEndpoint(&req, req.Provider, cp.ID)
			for _, m := range cp.Models {
				if m.ID == customWire && m.ContextWindow > 0 {
					req.CustomContextWindow = m.ContextWindow
					break
				}
			}
			if req.ResumeSessionID == "" && req.ProviderSessions != nil {
				req.ResumeSessionID = req.ProviderSessions[cp.ID]
			}
			nativeAdapter := o.findNativeAdapter()
			if nativeAdapter == nil {
				return nil, fmt.Errorf("no morphcode harness adapter available for custom provider %s", cp.ID)
			}
			return nativeAdapter.RunTurn(ctx, req, emit)
		}
	}

	var provider model.Provider
	var wireModel string
	if isAutoModelID(req.ModelID) {
		if req.AutoDecision != nil && req.Provider != "" && req.WireModel != "" && o.canRunProvider(req.Provider, req) {
			provider = req.Provider
			wireModel = req.WireModel
			if req.AutoDecision.Effort.Valid() {
				req.ReasoningEffort = req.AutoDecision.Effort
			}
		} else {
			sel, selErr := o.ResolveAutoTurn(ctx, req)
			if selErr != nil {
				return nil, selErr
			}
			provider = sel.Provider
			wireModel = sel.WireModel
			if sel.Effort.Valid() {
				req.ReasoningEffort = sel.Effort
			}
			dec := sel.Decision
			req.AutoDecision = &dec
		}
		if emit != nil && req.AutoDecision != nil {
			dec := *req.AutoDecision
			emit(model.StreamEvent{
				Type:         "auto_routed",
				ThreadID:     req.ThreadID,
				AutoDecision: &dec,
				Timestamp:    time.Now().UTC().Format(time.RFC3339),
			})
		}
	} else {
		provider, wireModel = router.ResolveModelProvider(req.ModelID, req.Prompt)
	}
	req.Provider = provider
	req.WireModel = wireModel
	o.applyEndpoint(&req, provider, req.CustomProviderID)
	if req.ResumeSessionID == "" && req.ProviderSessions != nil {
		// Continue the session this provider kept for the thread before the daemon restarted.
		req.ResumeSessionID = req.ProviderSessions[string(provider)]
	}

	adapter, ok := o.selectAdapter(provider, req)
	if !ok {
		return nil, fmt.Errorf("no adapter configured for provider %s", provider)
	}
	_, isNative := adapter.(*NativeAdapter)
	// Never pass a morphcode Go session ID ("ns-...") into an external official CLI when switching harnesses mid-thread.
	if !isNative && strings.HasPrefix(strings.TrimSpace(req.ResumeSessionID), "ns-") {
		req.ResumeSessionID = ""
	}

	res, runErr := adapter.RunTurn(ctx, req, emit)
	if res != nil {
		if res.Provider == "" {
			res.Provider = provider
		}
		if req.AutoDecision != nil && res.AutoDecision == nil {
			dec := *req.AutoDecision
			res.AutoDecision = &dec
		}
	}
	return res, runErr
}

// Steer adds input to the thread's running turn through the adapter running it, when that adapter can take
// input mid-turn. Otherwise it returns ErrSteerUnsupported.
func (o *Orchestrator) Steer(ctx context.Context, req TurnRequest, prompt string, images []model.ImageInput) error {
	req = o.resolveOrchestratorRequest(req)
	if o.Providers != nil {
		if cp, customWire, matched := o.Providers.MatchModel(req.ModelID); matched {
			if na := o.findNativeAdapter(); na != nil {
				req.Provider = model.Provider(cp.ID)
				req.WireModel = customWire
				req.CustomProviderID = cp.ID
				req.CustomProtocol = cp.Protocol
				o.applyEndpoint(&req, req.Provider, cp.ID)
				return na.Steer(ctx, req, prompt, images)
			}
		}
	}
	provider, wireModel := router.ResolveModelProvider(req.ModelID, req.Prompt)
	adapter, ok := o.selectAdapter(provider, req)
	if !ok {
		return ErrSteerUnsupported
	}
	steerer, ok := adapter.(Steerer)
	if !ok {
		return ErrSteerUnsupported
	}
	req.Provider = provider
	req.WireModel = wireModel
	o.applyEndpoint(&req, provider, req.CustomProviderID)
	return steerer.Steer(ctx, req, prompt, images)
}

// ResetThread makes every adapter forget the thread's provider session, so its next turn starts a new one.
func (o *Orchestrator) ResetThread(threadID string) {
	for _, adapter := range o.allUniqueAdapters() {
		if resetter, ok := adapter.(SessionResetter); ok {
			resetter.ResetThread(threadID)
		}
	}
}

// ForkThread copies the provider session sourceSessionID into req.ThreadID through the provider's adapter. It
// returns ErrForkUnsupported when that adapter cannot fork.
func (o *Orchestrator) ForkThread(ctx context.Context, provider model.Provider, req TurnRequest, sourceSessionID string) (string, error) {
	if strings.TrimSpace(sourceSessionID) == "" {
		return "", ErrForkUnsupported
	}
	if provider == model.ProviderOrchestrator || strings.EqualFold(strings.TrimSpace(req.ModelID), model.ModelOrchestrator) {
		req.IsOrchestrator = true
	}
	adapter, ok := o.selectAdapter(provider, req)
	if !ok {
		return "", ErrForkUnsupported
	}
	forker, ok := adapter.(Forker)
	if !ok {
		return "", ErrForkUnsupported
	}
	req.Provider = provider
	o.applyEndpoint(&req, provider, req.CustomProviderID)
	return forker.ForkThread(ctx, req, sourceSessionID)
}

// HasNativeAutoCompact reports whether provider's adapter delegates automatic compaction to its official CLI.
func (o *Orchestrator) HasNativeAutoCompact(provider model.Provider) bool {
	if native, ok := o.Adapters[provider].(NativeAutoCompactor); ok {
		return native.HasNativeAutoCompact()
	}
	return false
}

// Compact compacts the thread's provider session natively through the adapter of the provider that runs the
// thread's model. It returns ErrCompactUnsupported when that adapter has no native compaction.
func (o *Orchestrator) Compact(ctx context.Context, req TurnRequest) (*CompactResult, error) {
	req = o.resolveOrchestratorRequest(req)
	if o.Providers != nil {
		if cp, customWire, matched := o.Providers.MatchModel(req.ModelID); matched {
			if na := o.findNativeAdapter(); na != nil {
				req.Provider = model.Provider(cp.ID)
				req.WireModel = customWire
				req.CustomProviderID = cp.ID
				req.CustomProtocol = cp.Protocol
				o.applyEndpoint(&req, req.Provider, cp.ID)
				if req.ResumeSessionID == "" && req.ProviderSessions != nil {
					req.ResumeSessionID = req.ProviderSessions[cp.ID]
				}
				return na.Compact(ctx, req)
			}
		}
	}
	provider, wireModel := router.ResolveModelProvider(req.ModelID, req.Prompt)
	if req.Provider != "" {
		provider = req.Provider
	}
	adapter, ok := o.selectAdapter(provider, req)
	if !ok {
		return nil, ErrCompactUnsupported
	}
	compactor, ok := adapter.(Compactor)
	if !ok {
		return nil, ErrCompactUnsupported
	}
	req.Provider = provider
	if req.WireModel == "" {
		req.WireModel = wireModel
	}
	o.applyEndpoint(&req, provider, req.CustomProviderID)
	if req.ResumeSessionID == "" && req.ProviderSessions != nil {
		req.ResumeSessionID = req.ProviderSessions[string(provider)]
	}
	if _, isNative := adapter.(*NativeAdapter); !isNative && strings.HasPrefix(strings.TrimSpace(req.ResumeSessionID), "ns-") {
		req.ResumeSessionID = ""
	}
	return compactor.Compact(ctx, req)
}

// DispatchResult carries the outcome of DispatchWithFallback, including whether a fallback model answered.
type DispatchResult struct {
	Turn           *TurnResult
	ModelUsed      string
	ProviderUsed   model.Provider
	FallbackUsed   bool
	PrimaryFailure string
}

func (o *Orchestrator) DispatchWithFallback(ctx context.Context, req TurnRequest, fallbackModels []string, emit EmitFunc) (*DispatchResult, error) {
	primaryModel := strings.TrimSpace(req.ModelID)
	if primaryModel == "" {
		primaryModel = "claude/claude-sonnet-5-5"
		req.ModelID = primaryModel
	}

	res, err := o.Dispatch(ctx, req, emit)
	if err == nil && res != nil {
		provider, _ := router.ResolveModelProvider(primaryModel, req.Prompt)
		used := primaryModel
		if res.ActualModelID != "" {
			used = res.ActualModelID
		}
		return &DispatchResult{
			Turn:         res,
			ModelUsed:    used,
			ProviderUsed: provider,
			FallbackUsed: false,
		}, nil
	}

	primaryErrMsg := ""
	if err != nil {
		primaryErrMsg = err.Error()
	}

	triedModels := map[string]bool{strings.ToLower(primaryModel): true}
	for _, fb := range fallbackModels {
		fb = strings.TrimSpace(fb)
		if fb == "" || strings.EqualFold(fb, "none") || triedModels[strings.ToLower(fb)] {
			continue
		}
		triedModels[strings.ToLower(fb)] = true
		fbReq := req
		fbReq.ModelID = fb
		fbRes, fbErr := o.Dispatch(ctx, fbReq, emit)
		if fbErr == nil && fbRes != nil {
			fbProvider, _ := router.ResolveModelProvider(fb, req.Prompt)
			used := fb
			if fbRes.ActualModelID != "" {
				used = fbRes.ActualModelID
			}
			return &DispatchResult{
				Turn:           fbRes,
				ModelUsed:      used,
				ProviderUsed:   fbProvider,
				FallbackUsed:   true,
				PrimaryFailure: primaryErrMsg,
			}, nil
		}
	}

	if err != nil {
		return nil, err
	}
	return nil, fmt.Errorf("no configured provider succeeded for %s", primaryModel)
}

func isRateLimitError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "429") ||
		strings.Contains(lower, "rate limit") ||
		strings.Contains(lower, "quota") ||
		strings.Contains(lower, "overloaded") ||
		strings.Contains(lower, "resource_exhausted")
}
