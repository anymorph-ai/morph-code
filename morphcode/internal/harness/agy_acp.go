package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"slices"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// AgyMode maps Morph Code's access mode to Antigravity CLI's ACP mode id.
func AgyMode(mode model.AccessMode) string {
	switch mode {
	case model.AccessPlan:
		return "plan"
	case model.AccessFullAccess:
		return "auto"
	default:
		return "default"
	}
}

// AgyACPAdapter drives the user's locally installed official `agy acp` CLI over bidirectional
// JSON-RPC stdio using their own local `agy` authentication. It supports session reuse/resume,
// live thinking/text/tool streaming, interactive permission & elicitation dialogs, clean
// cancellation (`session/cancel`), native `/compact`, and dynamic model discovery.
type AgyACPAdapter struct {
	BinaryPath string
	mu         sync.Mutex
	warm       *warmAgyWorker
	starting   chan struct{}
	models     []string
}

type agySessionMeta struct {
	sessionID       string
	cwd             string
	currentModelID  string
	availableModels []string
	currentModeID   string
	availableModes  []string
	plugins         pluginBinding
	feedback        string
}

const (
	agyCancelGrace   = 2 * time.Second
	agyResumeTimeout = 15 * time.Second
	// agyMaxInSessionTransientRetries bounds automatic in-session retries on transient upstream 404/5xx errors.
	agyMaxInSessionTransientRetries = 1
)

// agyTransientRetryDelay is the brief backoff before an in-session agy retry (overridden in tests).
var agyTransientRetryDelay = 1500 * time.Millisecond

type warmAgyWorker struct {
	client          *JSONRPCClient
	compactOverride string
	mu              sync.Mutex
	sessions        map[string]*agySessionState // sessionID -> active turn state
	sessionMap      map[string]*agySessionMeta  // morphThreadID -> reusable ACP session
	lastUsed        time.Time
}

type agySessionState struct {
	ctx           context.Context
	req           TurnRequest
	emit          EmitFunc
	threadID      string
	text          strings.Builder
	lastSegment   strings.Builder
	warningErr    string
	title         string
	toolBlocks    map[string]*model.TurnBlock
	meta          *agySessionMeta
	contextUsed   int64
	contextSize   int64
	compactions   int
	inCompactCall bool
}

func NewAgyACPAdapter(binaryPath string) *AgyACPAdapter {
	if strings.TrimSpace(binaryPath) == "" {
		if found := findOfficialCLI("agy"); found != "" {
			binaryPath = found
		} else {
			binaryPath = "agy"
		}
	}
	return &AgyACPAdapter{BinaryPath: binaryPath}
}

// AvailableModels returns the cached list of model IDs discovered from the local `agy acp` worker.
func (a *AgyACPAdapter) AvailableModels() []string {
	a.mu.Lock()
	defer a.mu.Unlock()
	if len(a.models) == 0 {
		return nil
	}
	out := make([]string, len(a.models))
	copy(out, a.models)
	return out
}

// WarmUp pre-starts a warm `agy acp` worker and discovers available models in the background.
func (a *AgyACPAdapter) WarmUp(ctx context.Context, dataRoot string) {
	ws := filepath.Join(dataRoot, "workspaces")
	_ = os.MkdirAll(ws, 0o700)
	req := TurnRequest{
		DataRoot:      dataRoot,
		WorkspacePath: ws,
	}
	w, err := a.getOrStartWorker(req)
	if err != nil {
		return
	}
	probeCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	sessRaw, err := w.client.Call(probeCtx, "session/new", map[string]any{
		"cwd":        ws,
		"mcpServers": []any{},
	})
	if err != nil {
		return
	}
	meta := parseAgySessionNew(sessRaw, ws)
	if len(meta.availableModels) > 0 {
		a.mu.Lock()
		a.models = meta.availableModels
		a.mu.Unlock()
	}
}

func (a *AgyACPAdapter) getOrStartWorker(req TurnRequest) (*warmAgyWorker, error) {
	for {
		a.mu.Lock()
		if existing := a.warm; existing != nil {
			select {
			case <-existing.client.closed:
				a.warm = nil
			default:
				existing.mu.Lock()
				busy := len(existing.sessions) > 0
				stale := existing.compactOverride != agyCompactOverride(req)
				if !stale || busy {
					existing.lastUsed = time.Now()
					existing.mu.Unlock()
					a.mu.Unlock()
					return existing, nil
				}
				existing.mu.Unlock()
				_ = existing.client.Close()
				a.warm = nil
			}
		}
		if waitCh := a.starting; waitCh != nil {
			a.mu.Unlock()
			<-waitCh
			continue
		}
		done := make(chan struct{})
		a.starting = done
		a.mu.Unlock()

		w, err := a.startWorker(req)

		a.mu.Lock()
		a.starting = nil
		if err == nil {
			w.mu.Lock()
			w.lastUsed = time.Now()
			w.mu.Unlock()
			a.warm = w
		}
		close(done)
		a.mu.Unlock()
		return w, err
	}
}

func (a *AgyACPAdapter) startWorker(req TurnRequest) (*warmAgyWorker, error) {
	env := AugmentMemberToolchainEnv(MergeProjectEnv(os.Environ(), req.currentProjectEnv()), "")
	compactOverride := agyCompactOverride(req)
	env = filterEnv(env, map[string]bool{agyCompactOverrideEnv: true})
	if compactOverride != "" {
		env = append(env, agyCompactOverrideEnv+"="+compactOverride)
	}

	w := &warmAgyWorker{
		compactOverride: compactOverride,
		sessions:        make(map[string]*agySessionState),
		sessionMap:      make(map[string]*agySessionMeta),
		lastUsed:        time.Now(),
	}

	bin := resolveOfficialCLI(a.BinaryPath)
	if bin == "" {
		bin = resolveOfficialCLI("agy")
	}

	var client *JSONRPCClient
	var err error
	client, err = StartBidirectionalJSONRPCProcess(
		context.Background(),
		bin,
		[]string{"acp"},
		req.WorkspacePath,
		env,
		func(method string, params json.RawMessage) {
			a.handleAgyNotification(w, method, params)
		},
		func(id json.RawMessage, method string, params json.RawMessage) {
			a.handleAgyRequest(w, client, id, method, params)
		},
	)
	if err != nil {
		return nil, fmt.Errorf("start agy acp: %w", err)
	}
	w.client = client

	initCtx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	if _, err := client.Call(initCtx, "initialize", map[string]any{
		"protocolVersion": 1,
		"clientInfo":      map[string]any{"name": "morphcode", "version": "4.0.0"},
		"clientCapabilities": map[string]any{
			"elicitation": map[string]any{"form": map[string]any{}},
		},
	}); err != nil {
		_ = client.Close()
		return nil, fmt.Errorf("agy acp initialize: %w", err)
	}

	return w, nil
}

func agyToolKind(rawKind, name, title string) string {
	switch strings.ToLower(strings.TrimSpace(rawKind)) {
	case "read":
		return model.ToolKindRead
	case "edit", "write":
		return model.ToolKindEdit
	case "search", "grep", "find":
		return model.ToolKindSearch
	case "execute", "command", "bash", "shell":
		return model.ToolKindExecute
	case "fetch", "web":
		return model.ToolKindWeb
	}
	if isBrowserTool(name, title) {
		return model.ToolKindBrowser
	}
	if isAgentTool(name, title) {
		return model.ToolKindAgent
	}
	lowName := strings.ToLower(strings.TrimSpace(name))
	switch {
	case strings.Contains(lowName, "read") || strings.Contains(lowName, "view_file"):
		return model.ToolKindRead
	case strings.Contains(lowName, "write") || strings.Contains(lowName, "edit") || strings.Contains(lowName, "replace"):
		return model.ToolKindEdit
	case strings.Contains(lowName, "grep") || strings.Contains(lowName, "search") || strings.Contains(lowName, "find") || strings.Contains(lowName, "list_dir"):
		return model.ToolKindSearch
	case strings.Contains(lowName, "command") || strings.Contains(lowName, "exec") || strings.Contains(lowName, "bash"):
		return model.ToolKindExecute
	}
	return model.ToolKindOther
}

func humanizeAgyTitle(kind, name, title string, input map[string]any) string {
	if t := strings.TrimSpace(title); t != "" {
		return t
	}
	if cmd := firstStringField(input, "CommandLine", "command"); cmd != "" {
		return truncateStr(cmd, 80)
	}
	if p := firstStringField(input, "AbsolutePath", "TargetFile", "FilePath", "Path", "path", "file_path"); p != "" {
		base := filepath.Base(p)
		switch kind {
		case model.ToolKindRead:
			return "Read " + base
		case model.ToolKindEdit:
			return "Edit " + base
		default:
			return base
		}
	}
	if n := strings.TrimSpace(name); n != "" {
		return n
	}
	return "Tool call"
}

func (a *AgyACPAdapter) handleAgyNotification(w *warmAgyWorker, method string, params json.RawMessage) {
	if method != "session/update" {
		return
	}
	var envelope struct {
		SessionID string          `json:"sessionId"`
		Update    json.RawMessage `json:"update"`
	}
	if err := json.Unmarshal(params, &envelope); err != nil {
		return
	}
	var update struct {
		SessionUpdate string          `json:"sessionUpdate"`
		Title         string          `json:"title"`
		ToolCallID    string          `json:"toolCallId"`
		Name          string          `json:"name"`
		Status        string          `json:"status"`
		Kind          string          `json:"kind"`
		Content       json.RawMessage `json:"content"`
		RawInput      map[string]any  `json:"rawInput"`
		Args          map[string]any  `json:"args"`
		RawOutput     any             `json:"rawOutput"`
		Used          int64           `json:"used"`
		Size          int64           `json:"size"`
	}
	if err := json.Unmarshal(envelope.Update, &update); err != nil {
		return
	}

	w.mu.Lock()
	state := w.sessions[envelope.SessionID]
	if state == nil && envelope.SessionID == "" && len(w.sessions) == 1 {
		for _, only := range w.sessions {
			state = only
		}
	}
	if state == nil {
		w.mu.Unlock()
		return
	}
	emit := state.emit
	tid := state.threadID
	nowTS := time.Now().UTC().Format(time.RFC3339)

	var emitEvs []model.StreamEvent

	switch update.SessionUpdate {
	case "usage_update":
		if update.Used > 0 {
			prevUsed := state.contextUsed
			state.contextUsed = update.Used
			if update.Size > 0 {
				state.contextSize = update.Size
			}
			window := state.contextSize
			if window == 0 {
				window = ContextWindowForModel(turnModelID(state.req))
			}
			if !state.inCompactCall && prevUsed > 0 && prevUsed-update.Used >= 20_000 && update.Used*100 <= prevUsed*65 {
				state.compactions++
				blk := model.TurnBlock{
					ID:     fmt.Sprintf("blk-agy-compact-%d", state.compactions),
					Kind:   model.BlockCompaction,
					Title:  "Context compacted",
					Status: "ok",
					Compaction: &model.CompactionMeta{
						Trigger:    "auto",
						Native:     true,
						PreTokens:  prevUsed,
						PostTokens: update.Used,
					},
				}
				emitEvs = append(emitEvs, model.StreamEvent{Type: "compaction", ThreadID: tid, Block: &blk, Timestamp: nowTS})
			}
			usage := &model.TokenUsage{ContextTokens: state.contextUsed, ContextWindow: window}
			fillUsageEstimates(usage, turnModelID(state.req), 0, len(state.toolBlocks))
			emitEvs = append(emitEvs, tokenUsageEvent(tid, usage, nowTS))
		}
	case "compaction", "context_compaction", "checkpoint":
		status := normalizeToolStatus(update.Status)
		if status == "" {
			status = "ok"
		}
		title := "Context compacted"
		if status == "running" {
			title = "Compacting context"
		}
		id := strings.TrimSpace(update.ToolCallID)
		if id == "" {
			if status == "running" || state.compactions == 0 {
				state.compactions++
			}
			id = fmt.Sprintf("blk-agy-compact-%d", state.compactions)
		} else {
			id = "blk-agy-compact-" + sanitizeIdentifier(id)
		}
		blk := model.TurnBlock{
			ID:     id,
			Kind:   model.BlockCompaction,
			Title:  title,
			Status: status,
			Compaction: &model.CompactionMeta{
				Trigger:    "auto",
				Native:     true,
				PreTokens:  state.contextUsed,
				PostTokens: update.Used,
			},
		}
		emitEvs = append(emitEvs, model.StreamEvent{Type: "compaction", ThreadID: tid, Block: &blk, Timestamp: nowTS})
	case "agent_message_chunk":
		var c struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(update.Content, &c) == nil && c.Text != "" {
			// agy acp emits upstream API errors (e.g. "⚠ NOT_FOUND (code 404): Requested entity was not found.")
			// as an agent_message_chunk and then resolves session/prompt with no JSON-RPC error. Capture it
			// instead of streaming it as normal assistant prose so RunTurn can retry cleanly.
			if warnMsg, ok := extractAgyWarningError(c.Text); ok {
				state.warningErr = warnMsg
				break
			}
			state.text.WriteString(c.Text)
			state.lastSegment.WriteString(c.Text)
			emitEvs = append(emitEvs, model.StreamEvent{
				Type:      "delta",
				ThreadID:  tid,
				Delta:     c.Text,
				Timestamp: nowTS,
			})
		}
	case "agent_thought_chunk":
		var c struct {
			Type string `json:"type"`
			Text string `json:"text"`
		}
		if json.Unmarshal(update.Content, &c) == nil && c.Text != "" {
			emitEvs = append(emitEvs, model.StreamEvent{
				Type:      "thinking",
				ThreadID:  tid,
				Delta:     c.Text,
				Timestamp: nowTS,
			})
		}
	case "session_info_update":
		if t := strings.TrimSpace(update.Title); t != "" {
			state.title = t
			emitEvs = append(emitEvs, model.StreamEvent{
				Type:      "session_title",
				ThreadID:  tid,
				Title:     t,
				Timestamp: nowTS,
			})
		}
	case "tool_call", "tool_call_update":
		state.lastSegment.Reset()
		callID := strings.TrimSpace(update.ToolCallID)
		if callID == "" {
			callID = fmt.Sprintf("agy-tool-%d", len(state.toolBlocks)+1)
		}
		inputMap := update.RawInput
		if len(inputMap) == 0 {
			inputMap = update.Args
		}
		blk, exists := state.toolBlocks[callID]
		if !exists {
			kind := model.BlockToolCall
			if strings.EqualFold(update.Kind, "execute") || strings.EqualFold(update.Name, "run_command") {
				kind = model.BlockTerminal
			}
			tKind := agyToolKind(update.Kind, update.Name, update.Title)
			tProvider := webToolProvider(update.Name, update.Title)
			title := humanizeAgyTitle(tKind, update.Name, update.Title, inputMap)
			blk = &model.TurnBlock{
				ID:           "blk-" + sanitizeIdentifier(callID),
				Kind:         kind,
				ToolCallID:   callID,
				ToolName:     update.Name,
				ToolKind:     tKind,
				ToolProvider: tProvider,
				Title:        title,
				Status:       normalizeToolStatus(update.Status),
			}
			state.toolBlocks[callID] = blk
		}
		if update.Name != "" {
			blk.ToolName = update.Name
		}
		if update.Kind != "" || update.Name != "" || update.Title != "" || len(inputMap) > 0 {
			blk.ToolKind = agyToolKind(update.Kind, blk.ToolName, update.Title)
			blk.ToolProvider = webToolProvider(blk.ToolName, update.Title)
		}
		if update.Title != "" || len(inputMap) > 0 {
			rawTitle := update.Title
			if rawTitle == "" {
				rawTitle = blk.Title
			}
			if cleaned := humanizeAgyTitle(blk.ToolKind, blk.ToolName, rawTitle, inputMap); cleaned != "" || update.Title != "" {
				blk.Title = cleaned
			}
		}
		if update.Status != "" {
			blk.Status = normalizeToolStatus(update.Status)
		}
		if cmdStr, ok := inputMap["CommandLine"].(string); ok && cmdStr != "" {
			blk.Kind = model.BlockTerminal
			blk.ToolKind = model.ToolKindExecute
			blk.Command = cmdStr
		} else if cmdStr, ok := inputMap["command"].(string); ok && cmdStr != "" {
			blk.Kind = model.BlockTerminal
			blk.ToolKind = model.ToolKindExecute
			blk.Command = cmdStr
		}
		if p := firstStringField(inputMap, "AbsolutePath", "TargetFile", "FilePath", "Path", "path", "file_path"); p != "" {
			blk.FilePath = p
		}
		if outText := extractToolOutputText(update.RawOutput, update.Content); outText != "" {
			if blk.Kind == model.BlockTerminal {
				blk.Stdout = truncateStr(outText, 12000)
			} else {
				blk.Content = truncateStr(outText, 4000)
			}
		}
		blkCopy := *blk
		evType := "tool_call"
		if blk.Kind == model.BlockTerminal {
			evType = "terminal"
		}
		emitEvs = append(emitEvs, model.StreamEvent{
			Type:      evType,
			ThreadID:  tid,
			Block:     &blkCopy,
			Timestamp: nowTS,
		})
	}
	w.mu.Unlock()

	if emit != nil {
		for _, ev := range emitEvs {
			emit(ev)
		}
	}
}

func (a *AgyACPAdapter) handleAgyRequest(w *warmAgyWorker, client *JSONRPCClient, id json.RawMessage, method string, params json.RawMessage) {
	if method == "elicitation/create" {
		a.handleAgyElicitation(w, client, id, params)
		return
	}
	if method != "session/request_permission" {
		_ = client.RespondError(id, -32601, "unsupported client request: "+method)
		return
	}
	var req struct {
		SessionID string `json:"sessionId"`
		ToolCall  struct {
			Title    string         `json:"title"`
			Kind     string         `json:"kind"`
			ToolCall string         `json:"toolCallId"`
			RawInput map[string]any `json:"rawInput"`
		} `json:"toolCall"`
		Options []struct {
			OptionID string `json:"optionId"`
			Name     string `json:"name"`
			Kind     string `json:"kind"`
		} `json:"options"`
	}
	_ = json.Unmarshal(params, &req)

	pickOption := func(preferKinds ...string) string {
		for _, want := range preferKinds {
			for _, opt := range req.Options {
				if strings.EqualFold(opt.Kind, want) {
					return opt.OptionID
				}
			}
		}
		if len(req.Options) > 0 {
			return req.Options[0].OptionID
		}
		return "allow_once"
	}

	w.mu.Lock()
	state := w.sessions[req.SessionID]
	if state == nil && len(w.sessions) == 1 {
		for _, only := range w.sessions {
			state = only
		}
	}
	w.mu.Unlock()

	decision := model.ApprovalAllowOnce
	reason := ""
	if state != nil {
		switch state.req.AccessMode {
		case model.AccessFullAccess:
			decision = model.ApprovalAllowThread
		case model.AccessPlan:
			if strings.EqualFold(req.ToolCall.Kind, "read") || strings.EqualFold(req.ToolCall.Kind, "search") {
				decision = model.ApprovalAllowOnce
			} else {
				decision = model.ApprovalDenied
			}
		default:
			if state.req.hasApprovalHandler() {
				actionKind := "tool_execution"
				if strings.EqualFold(req.ToolCall.Kind, "execute") {
					actionKind = "tool_command"
				} else if strings.EqualFold(req.ToolCall.Kind, "edit") {
					actionKind = "tool_file_change"
				}
				title := strings.TrimSpace(req.ToolCall.Title)
				if title == "" {
					title = i18n.T(state.ctx, "도구 실행 승인", "Tool execution approval")
				}
				payloadBytes, _ := json.Marshal(req.ToolCall.RawInput)
				tar := ToolApprovalRequest{
					ThreadID:   state.req.ThreadID,
					ProjectID:  state.req.ProjectID,
					MemberID:   state.req.MemberID,
					Target:     state.req.ExecutionTarget,
					ActionKind: actionKind,
					Title:      title,
					Summary:    i18n.Tf(state.ctx, "Antigravity가 %s 작업을 실행하려고 합니다.", "Antigravity wants to run %s.", title),
					Payload:    string(payloadBytes),
				}
				if cmd := firstStringField(req.ToolCall.RawInput, "CommandLine", "command"); cmd != "" {
					tar.CommandPreview = NormalizeCommandPreview(cmd)
					tar.CommandPrefix = CommandPrefixOf(cmd)
				}
				if actionKind == "tool_file_change" {
					path := firstStringField(req.ToolCall.RawInput, "TargetFile", "AbsolutePath", "FilePath", "path", "file_path")
					tar.DiffPreview = diffPreviewFromInput(path, req.ToolCall.RawInput)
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

	var optionID string
	switch decision {
	case model.ApprovalAllowThread:
		optionID = pickOption("allow_always", "allow_once")
	case model.ApprovalAllowOnce, model.ApprovalAllowPrefix:
		optionID = pickOption("allow_once", "allow_always")
	default:
		optionID = pickOption("reject_once", "reject_always")
		if reason != "" && state != nil {
			w.mu.Lock()
			if state.meta != nil {
				state.meta.feedback = reason
			}
			w.mu.Unlock()
		}
	}

	response := map[string]any{
		"outcome": map[string]any{
			"outcome":  "selected",
			"optionId": optionID,
		},
	}
	if reason != "" {
		var dctx context.Context
		if state != nil {
			dctx = state.ctx
		}
		response["_meta"] = map[string]any{"morph/rejectionReason": denialMessageCtx(dctx, reason)}
	}
	_ = client.Respond(id, response)
}

func (a *AgyACPAdapter) handleAgyElicitation(w *warmAgyWorker, client *JSONRPCClient, id json.RawMessage, params json.RawMessage) {
	var req struct {
		SessionID       string `json:"sessionId"`
		Message         string `json:"message"`
		Mode            string `json:"mode"`
		RequestedSchema struct {
			Properties map[string]json.RawMessage `json:"properties"`
			Required   []string                   `json:"required"`
		} `json:"requestedSchema"`
	}
	_ = json.Unmarshal(params, &req)

	w.mu.Lock()
	state := w.sessions[req.SessionID]
	if state == nil && len(w.sessions) == 1 {
		for _, only := range w.sessions {
			state = only
		}
	}
	w.mu.Unlock()

	questions, otherFields := parseAgyElicitationSchema(req.RequestedSchema.Properties)
	if state == nil || state.req.QuestionHandler == nil || len(questions) == 0 {
		_ = client.Respond(id, map[string]any{"action": "decline"})
		return
	}

	resp, err := state.req.QuestionHandler(state.ctx, UserQuestionRequest{
		ThreadID:  state.req.ThreadID,
		ProjectID: state.req.ProjectID,
		MemberID:  state.req.MemberID,
		Title:     "Input required",
		Message:   strings.TrimSpace(req.Message),
		Questions: questions,
	})
	if err != nil || !strings.EqualFold(resp.Action, "accept") {
		_ = client.Respond(id, map[string]any{"action": "decline"})
		return
	}

	content := encodeAgyElicitationAnswers(questions, otherFields, resp.Answers)
	_ = client.Respond(id, map[string]any{
		"action":  "accept",
		"content": content,
	})
}

func parseAgyElicitationSchema(props map[string]json.RawMessage) ([]model.QuestionItem, map[string]string) {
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

func encodeAgyElicitationAnswers(questions []model.QuestionItem, otherFields map[string]string, answers map[string][]string) map[string]any {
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

func parseAgySessionNew(sessRaw json.RawMessage, cwd string) *agySessionMeta {
	var sess struct {
		SessionID string `json:"sessionId"`
		Models    struct {
			CurrentModelID  string `json:"currentModelId"`
			AvailableModels []struct {
				ModelID string `json:"modelId"`
			} `json:"availableModels"`
		} `json:"models"`
		Modes struct {
			CurrentModeID  string `json:"currentModeId"`
			AvailableModes []struct {
				ID string `json:"id"`
			} `json:"availableModes"`
		} `json:"modes"`
	}
	_ = json.Unmarshal(sessRaw, &sess)
	models := make([]string, 0, len(sess.Models.AvailableModels))
	for _, m := range sess.Models.AvailableModels {
		if m.ModelID != "" {
			models = append(models, m.ModelID)
		}
	}
	modes := make([]string, 0, len(sess.Modes.AvailableModes))
	for _, m := range sess.Modes.AvailableModes {
		if m.ID != "" {
			modes = append(modes, m.ID)
		}
	}
	return &agySessionMeta{
		sessionID:       sess.SessionID,
		cwd:             cwd,
		currentModelID:  sess.Models.CurrentModelID,
		availableModels: models,
		currentModeID:   sess.Modes.CurrentModeID,
		availableModes:  modes,
	}
}

var agyTiers = []model.ReasoningEffort{model.EffortLow, model.EffortMedium, model.EffortHigh, model.EffortXHigh}

func agyBase(id string) string {
	for _, tier := range agyTiers {
		if base, ok := strings.CutSuffix(id, "-"+string(tier)); ok {
			return base
		}
	}
	return id
}

// AgyEfforts returns the effort tiers supported by an agy model id given the available list.
func AgyEfforts(id string, available []string) []model.ReasoningEffort {
	efforts := []model.ReasoningEffort{}
	base := agyBase(id)
	if base == id {
		return efforts
	}
	for _, tier := range agyTiers {
		if slices.Contains(available, base+"-"+string(tier)) {
			efforts = append(efforts, tier)
		}
	}
	return efforts
}

func extractEffortSuffix(modelID string, fallback model.ReasoningEffort) string {
	for _, suf := range []string{"-xhigh", "-high", "-medium", "-low"} {
		if strings.HasSuffix(strings.ToLower(modelID), suf) {
			return strings.TrimPrefix(suf, "-")
		}
	}
	if fallback != "" {
		return string(fallback)
	}
	return "high"
}

func resolveAgyModelID(wireModel string, effort model.ReasoningEffort, available []string, current string) string {
	target := strings.TrimSpace(wireModel)
	if len(available) == 0 {
		return target
	}
	if target == "" {
		return current
	}
	has := func(id string) bool {
		return slices.Contains(available, id)
	}
	base := agyBase(target)
	if tiers := AgyEfforts(target, available); effort.Valid() && len(tiers) > 0 {
		return base + "-" + string(effort.Nearest(tiers))
	}
	if has(target) {
		return target
	}
	eff := extractEffortSuffix(target, effort)
	for _, candidateEff := range []string{eff, "high", "medium", "low"} {
		if has(base + "-" + candidateEff) {
			return base + "-" + candidateEff
		}
	}
	if current != "" && has(current) {
		return current
	}
	return available[0]
}

func (a *AgyACPAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	w, err := a.getOrStartWorker(req)
	if err != nil {
		return nil, err
	}

	createNewSession := func() (*agySessionMeta, error) {
		mcpServers := loadACPMCPServers(req)
		sessRaw, sErr := w.client.Call(ctx, "session/new", map[string]any{
			"cwd":        req.WorkspacePath,
			"mcpServers": mcpServers,
		})
		if sErr != nil {
			return nil, sErr
		}
		meta := parseAgySessionNew(sessRaw, req.WorkspacePath)
		if meta.sessionID == "" {
			return nil, errors.New("agy acp session/new returned empty sessionId")
		}
		meta.plugins = pluginBindingOf(req)
		if len(meta.availableModels) > 0 {
			a.mu.Lock()
			a.models = meta.availableModels
			a.mu.Unlock()
		}
		if req.ThreadID != "" {
			w.mu.Lock()
			w.sessionMap[req.ThreadID] = meta
			w.mu.Unlock()
		}
		sessionProvider := model.ProviderAgy
		if req.IsOrchestrator {
			sessionProvider = model.ProviderOrchestrator
		}
		req.reportSession(sessionProvider, meta.sessionID, "")
		return meta, nil
	}

	var meta *agySessionMeta
	reused := false
	if req.ThreadID != "" {
		w.mu.Lock()
		existing := w.sessionMap[req.ThreadID]
		w.mu.Unlock()
		if existing != nil && existing.sessionID != "" && existing.cwd == req.WorkspacePath {
			meta = existing
			reused = true
		}
	}
	if meta == nil && req.ThreadID != "" && strings.TrimSpace(req.ResumeSessionID) != "" {
		if resumed, rErr := a.resumeSession(ctx, w, req); rErr == nil {
			meta = resumed
			reused = true
		} else {
			log.Printf("agy: thread %s starts a new session, resuming %s failed: %v", req.ThreadID, req.ResumeSessionID, rErr)
		}
	}
	if reused && pluginsStale(meta.plugins, req) {
		if _, err := w.client.Call(ctx, "session/resume", map[string]any{
			"sessionId":  meta.sessionID,
			"cwd":        req.WorkspacePath,
			"mcpServers": loadACPMCPServers(req),
		}); err != nil {
			log.Printf("agy: thread %s keeps previous plugin binding, session/resume failed: %v", req.ThreadID, err)
		} else {
			meta.plugins = pluginBindingOf(req)
		}
	}
	if meta == nil {
		var sErr error
		meta, sErr = createNewSession()
		if sErr != nil {
			return &TurnResult{RateLimited: isRateLimitError(sErr)}, sErr
		}
	}

	applyModelAndMode := func(m *agySessionMeta) error {
		targetModel := resolveAgyModelID(req.WireModel, req.ReasoningEffort, m.availableModels, m.currentModelID)
		if targetModel != "" && targetModel != m.currentModelID {
			if _, err := w.client.Call(ctx, "session/set_model", map[string]any{
				"sessionId": m.sessionID,
				"modelId":   targetModel,
			}); err != nil {
				return fmt.Errorf("agy acp set_model %s: %w", targetModel, err)
			}
			m.currentModelID = targetModel
		}
		if req.AccessMode != "" {
			targetMode := AgyMode(req.AccessMode)
			if targetMode != m.currentModeID {
				if _, err := w.client.Call(ctx, "session/set_mode", map[string]any{
					"sessionId": m.sessionID,
					"modeId":    targetMode,
				}); err != nil {
					if req.AccessMode == model.AccessFullAccess && targetMode == "auto" {
						if m.currentModeID != "accept-edits" {
							if _, fbErr := w.client.Call(ctx, "session/set_mode", map[string]any{
								"sessionId": m.sessionID,
								"modeId":    "accept-edits",
							}); fbErr == nil {
								m.currentModeID = "accept-edits"
							}
						}
					} else {
						return fmt.Errorf("agy acp set_mode %s: %w", targetMode, err)
					}
				} else {
					m.currentModeID = targetMode
				}
			}
		}
		return nil
	}

	if err := applyModelAndMode(meta); err != nil {
		if reused {
			if fresh, fErr := createNewSession(); fErr == nil {
				meta = fresh
				reused = false
				if err2 := applyModelAndMode(meta); err2 != nil {
					return &TurnResult{RateLimited: isRateLimitError(err2)}, err2
				}
			} else {
				return &TurnResult{RateLimited: isRateLimitError(err)}, err
			}
		} else {
			return &TurnResult{RateLimited: isRateLimitError(err)}, err
		}
	}

	state := &agySessionState{
		ctx:        ctx,
		req:        req,
		emit:       emit,
		threadID:   req.ThreadID,
		toolBlocks: make(map[string]*model.TurnBlock),
		meta:       meta,
	}
	w.mu.Lock()
	w.sessions[meta.sessionID] = state
	feedback := meta.feedback
	meta.feedback = ""
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		delete(w.sessions, meta.sessionID)
		w.mu.Unlock()
	}()

	buildPromptText := func(includeHistory bool) string {
		text := req.Prompt
		if includeHistory {
			text = PromptWithHistoryCtx(ctx, req.HistorySummary, req.Prompt)
		}
		if feedback != "" {
			text = "[Previous denial feedback] " + feedback + "\n\n" + text
		}
		return text
	}

	promptText := buildPromptText(!reused)
	promptParts := buildAgyPromptParts(promptText, req.Images)

	// Stopping sends the official `session/cancel` and waits for agy to answer the prompt, so the session is
	// free when the thread's next prompt arrives, such as the continuation of a steered turn.
	runPromptCall := func(parts []map[string]any) (json.RawMessage, error) {
		promptParams := map[string]any{
			"sessionId": meta.sessionID,
			"prompt":    parts,
		}
		promptCtx, abandonPrompt := context.WithCancel(context.Background())
		defer abandonPrompt()
		promptDone := make(chan struct{})
		go func(sessID string) {
			select {
			case <-ctx.Done():
				_ = w.client.Notify("session/cancel", map[string]any{"sessionId": sessID})
				select {
				case <-promptDone:
				case <-time.After(agyCancelGrace):
					// Drop the unresponsive session from sessionMap so the next turn starts cleanly.
					if req.ThreadID != "" {
						w.mu.Lock()
						if cur := w.sessionMap[req.ThreadID]; cur != nil && cur.sessionID == sessID {
							delete(w.sessionMap, req.ThreadID)
						}
						w.mu.Unlock()
					}
					abandonPrompt()
				}
			case <-promptDone:
			}
		}(meta.sessionID)
		raw, callErr := w.client.Call(promptCtx, "session/prompt", promptParams)
		close(promptDone)
		return raw, callErr
	}

	var promptRaw json.RawMessage
	err = nil
	curParts := promptParts
	for retry := 0; retry <= agyMaxInSessionTransientRetries; retry++ {
		promptRaw, err = runPromptCall(curParts)
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		w.mu.Lock()
		warnErr := state.warningErr
		if warnErr == "" && err == nil {
			seg := state.lastSegment.String()
			if parsed, ok := extractAgyWarningError(seg); ok {
				warnErr = parsed
				if cur := state.text.String(); strings.HasSuffix(cur, seg) {
					state.text.Reset()
					state.text.WriteString(strings.TrimSuffix(cur, seg))
				}
			}
		}
		toolSteps := len(state.toolBlocks)
		hasRealText := strings.TrimSpace(state.text.String()) != ""
		w.mu.Unlock()

		if err == nil && warnErr != "" {
			err = fmt.Errorf("agy acp upstream error: %s", warnErr)
		}
		if err == nil {
			break
		}

		if retry < agyMaxInSessionTransientRetries && isTransientAgyRetryableError(err) {
			log.Printf("agy: thread %s transient upstream error (toolSteps=%d, retry=%d): %v",
				req.ThreadID, toolSteps, retry+1, err)
			w.mu.Lock()
			state.warningErr = ""
			state.lastSegment.Reset()
			w.mu.Unlock()

			if agyTransientRetryDelay > 0 {
				timer := time.NewTimer(agyTransientRetryDelay)
				select {
				case <-ctx.Done():
					timer.Stop()
					return nil, ctx.Err()
				case <-timer.C:
				}
			}

			if toolSteps > 0 || hasRealText {
				curParts = []map[string]any{{
					"type": "text",
					"text": "The previous model call failed with a transient upstream error (" + err.Error() + "). Do not repeat already-completed tool calls or side effects; continue from where you left off and finish the response.",
				}}
			} else if reused && isAgyNotFoundError(err) {
				// Pre-work 404 on a reused session may be a stale backend session/entity; start a fresh session with history.
				w.mu.Lock()
				delete(w.sessionMap, req.ThreadID)
				delete(w.sessions, meta.sessionID)
				w.mu.Unlock()
				fresh, fErr := createNewSession()
				if fErr != nil {
					err = fErr
					break
				}
				if mErr := applyModelAndMode(fresh); mErr != nil {
					err = mErr
					break
				}
				meta = fresh
				reused = false
				state.meta = meta
				w.mu.Lock()
				w.sessions[meta.sessionID] = state
				w.mu.Unlock()
				promptText = buildPromptText(true)
				curParts = buildAgyPromptParts(promptText, req.Images)
			}
			continue
		}
		break
	}

	if err != nil {
		if reused && (strings.Contains(strings.ToLower(err.Error()), "session") || isAgyNotFoundError(err)) {
			w.mu.Lock()
			delete(w.sessionMap, req.ThreadID)
			w.mu.Unlock()
		}
		return &TurnResult{RateLimited: isRateLimitError(err)}, err
	}

	w.mu.Lock()
	text := strings.TrimSpace(state.text.String())
	title := strings.TrimSpace(state.title)
	contextUsed, contextSize := state.contextUsed, state.contextSize
	toolSteps := len(state.toolBlocks)
	w.mu.Unlock()

	var promptRes struct {
		Usage *struct {
			TotalTokens      int64 `json:"totalTokens"`
			InputTokens      int64 `json:"inputTokens"`
			OutputTokens     int64 `json:"outputTokens"`
			CachedReadTokens int64 `json:"cachedReadTokens"`
			ThoughtTokens    int64 `json:"thoughtTokens"`
			ThinkingTokens   int64 `json:"thinkingTokens"`
		} `json:"usage"`
		TokenUsage *struct {
			TotalTokens    int64 `json:"totalTokens"`
			InputTokens    int64 `json:"inputTokens"`
			OutputTokens   int64 `json:"outputTokens"`
			ThoughtTokens  int64 `json:"thoughtTokens"`
			ThinkingTokens int64 `json:"thinkingTokens"`
		} `json:"tokenUsage"`
	}
	_ = json.Unmarshal(promptRaw, &promptRes)

	estTokens := int64(len(promptText)+len(text)) / 3
	var usage *model.TokenUsage
	if u := promptRes.Usage; u != nil {
		if u.TotalTokens > 0 {
			estTokens = u.TotalTokens
		}
		reasoning := max(u.ThoughtTokens, u.ThinkingTokens)
		usage = &model.TokenUsage{
			InputTokens:     u.InputTokens,
			OutputTokens:    u.OutputTokens,
			ReasoningTokens: reasoning,
			CacheReadTokens: u.CachedReadTokens,
		}
		if usage.InputTokens == 0 && usage.OutputTokens == 0 {
			usage.InputTokens = u.TotalTokens
		}
	} else if u := promptRes.TokenUsage; u != nil {
		if u.TotalTokens > 0 {
			estTokens = u.TotalTokens
		}
		reasoning := max(u.ThoughtTokens, u.ThinkingTokens)
		usage = &model.TokenUsage{
			InputTokens:     u.InputTokens,
			OutputTokens:    u.OutputTokens,
			ReasoningTokens: reasoning,
		}
	}
	if usage == nil && contextUsed > 0 {
		usage = &model.TokenUsage{}
	}
	if usage != nil {
		usage.ContextTokens = contextUsed
		if usage.ContextTokens == 0 {
			visibleOut := max(usage.OutputTokens-usage.ReasoningTokens, 0)
			usage.ContextTokens = usage.InputTokens + usage.CacheReadTokens + visibleOut
		}
		usage.ContextWindow = contextSize
		if usage.ContextWindow == 0 {
			usage.ContextWindow = ContextWindowForModel("agy/" + meta.currentModelID)
		}
		costModel := "agy/" + meta.currentModelID
		if meta.currentModelID == "" && turnModelID(req) != "" {
			costModel = turnModelID(req)
		}
		fillUsageEstimates(usage, costModel, usage.CacheReadTokens, toolSteps)
		if emit != nil {
			emit(tokenUsageEvent(req.ThreadID, usage, time.Now().UTC().Format(time.RFC3339)))
		}
	}
	actualModel := ""
	if meta.currentModelID != "" {
		actualModel = "agy/" + meta.currentModelID
	}
	return &TurnResult{
		ResponseText:    text,
		EstimatedTokens: estTokens,
		ActualModelID:   actualModel,
		SessionTitle:    title,
		SessionID:       meta.sessionID,
		Usage:           usage,
	}, nil
}

func (a *AgyACPAdapter) resumeSession(ctx context.Context, w *warmAgyWorker, req TurnRequest) (*agySessionMeta, error) {
	sessionID := strings.TrimSpace(req.ResumeSessionID)
	params := map[string]any{
		"sessionId":  sessionID,
		"cwd":        req.WorkspacePath,
		"mcpServers": loadACPMCPServers(req),
	}
	var lastErr error
	for _, method := range []string{"session/resume", "session/load"} {
		callCtx, cancel := context.WithTimeout(ctx, agyResumeTimeout)
		raw, err := w.client.Call(callCtx, method, params)
		cancel()
		if err != nil {
			lastErr = err
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			continue
		}
		meta := parseAgySessionNew(raw, req.WorkspacePath)
		meta.sessionID = sessionID
		meta.plugins = pluginBindingOf(req)
		if len(meta.availableModels) > 0 {
			a.mu.Lock()
			a.models = meta.availableModels
			a.mu.Unlock()
		}
		w.mu.Lock()
		w.sessionMap[req.ThreadID] = meta
		w.mu.Unlock()
		return meta, nil
	}
	return nil, lastErr
}

// ForkThread copies the source agy session into a new one for req.ThreadID with ACP `session/fork`, which agy
// announces under sessionCapabilities, so the copy continues the whole conversation natively.
func (a *AgyACPAdapter) ForkThread(ctx context.Context, req TurnRequest, sourceSessionID string) (string, error) {
	src := strings.TrimSpace(sourceSessionID)
	if src == "" || req.ThreadID == "" {
		return "", ErrForkUnsupported
	}
	w, err := a.getOrStartWorker(req)
	if err != nil {
		return "", err
	}
	callCtx, cancel := context.WithTimeout(ctx, agyResumeTimeout)
	defer cancel()
	raw, err := w.client.Call(callCtx, "session/fork", map[string]any{
		"sessionId":  src,
		"cwd":        req.WorkspacePath,
		"mcpServers": loadACPMCPServers(req),
	})
	if err != nil {
		if strings.Contains(err.Error(), "rpc error -32601") {
			return "", ErrForkUnsupported
		}
		return "", err
	}
	meta := parseAgySessionNew(raw, req.WorkspacePath)
	if meta.sessionID == "" {
		return "", errors.New("agy acp session/fork returned empty sessionId")
	}
	meta.plugins = pluginBindingOf(req)
	if len(meta.availableModels) > 0 {
		a.mu.Lock()
		a.models = meta.availableModels
		a.mu.Unlock()
	}
	w.mu.Lock()
	w.sessionMap[req.ThreadID] = meta
	w.mu.Unlock()
	return meta.sessionID, nil
}

func (a *AgyACPAdapter) Close() error {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.warm != nil {
		_ = a.warm.client.Close()
		a.warm = nil
	}
	return nil
}

func (a *AgyACPAdapter) EvictIdle(maxIdle time.Duration) int {
	if maxIdle <= 0 {
		return 0
	}
	now := time.Now()
	a.mu.Lock()
	defer a.mu.Unlock()
	w := a.warm
	if w == nil {
		return 0
	}
	w.mu.Lock()
	busy := len(w.sessions) > 0
	idle := !w.lastUsed.IsZero() && now.Sub(w.lastUsed) >= maxIdle
	w.mu.Unlock()
	if !busy && idle {
		_ = w.client.Close()
		a.warm = nil
		return 1
	}
	return 0
}

const agyCompactOverrideEnv = "AGY_CLI_AUTO_COMPACT_OVERRIDE"

func agyCompactOverride(req TurnRequest) string {
	if req.AutoCompactEnabled != nil && !*req.AutoCompactEnabled {
		return ""
	}
	if req.AutoCompactTokens <= 0 {
		return ""
	}
	return strconv.FormatInt(req.AutoCompactTokens, 10)
}

func (a *AgyACPAdapter) HasNativeAutoCompact() bool { return true }

func (a *AgyACPAdapter) Compact(ctx context.Context, req TurnRequest) (*CompactResult, error) {
	w, err := a.getOrStartWorker(req)
	if err != nil {
		return nil, err
	}
	w.mu.Lock()
	meta := w.sessionMap[req.ThreadID]
	w.mu.Unlock()
	if meta == nil && strings.TrimSpace(req.ResumeSessionID) != "" {
		resumed, rErr := a.resumeSession(ctx, w, req)
		if rErr != nil {
			return nil, fmt.Errorf("%w: %v", ErrCompactUnsupported, rErr)
		}
		meta = resumed
	}
	if meta == nil || strings.TrimSpace(meta.sessionID) == "" {
		return nil, ErrCompactUnsupported
	}
	state := &agySessionState{
		ctx:           ctx,
		req:           req,
		threadID:      req.ThreadID,
		toolBlocks:    make(map[string]*model.TurnBlock),
		meta:          meta,
		inCompactCall: true,
	}
	w.mu.Lock()
	w.sessions[meta.sessionID] = state
	w.mu.Unlock()
	defer func() {
		w.mu.Lock()
		delete(w.sessions, meta.sessionID)
		w.mu.Unlock()
	}()

	compactPrompt := "/compact"
	if focus := strings.TrimSpace(req.Prompt); focus != "" {
		if strings.HasPrefix(focus, "/compact") {
			compactPrompt = focus
		} else {
			compactPrompt = "/compact " + focus
		}
	}
	promptRaw, err := w.client.Call(ctx, "session/prompt", map[string]any{
		"sessionId": meta.sessionID,
		"prompt":    []map[string]any{{"type": "text", "text": compactPrompt}},
	})
	if err != nil {
		return nil, err
	}
	w.mu.Lock()
	contextUsed, contextSize := state.contextUsed, state.contextSize
	w.mu.Unlock()

	var promptRes struct {
		Usage *struct {
			TotalTokens      int64 `json:"totalTokens"`
			InputTokens      int64 `json:"inputTokens"`
			OutputTokens     int64 `json:"outputTokens"`
			CachedReadTokens int64 `json:"cachedReadTokens"`
			ThoughtTokens    int64 `json:"thoughtTokens"`
			ThinkingTokens   int64 `json:"thinkingTokens"`
		} `json:"usage"`
	}
	_ = json.Unmarshal(promptRaw, &promptRes)

	var usage *model.TokenUsage
	if u := promptRes.Usage; u != nil {
		reasoning := max(u.ThoughtTokens, u.ThinkingTokens)
		usage = &model.TokenUsage{
			InputTokens:     u.InputTokens,
			OutputTokens:    u.OutputTokens,
			ReasoningTokens: reasoning,
			CacheReadTokens: u.CachedReadTokens,
		}
	}
	if usage == nil && contextUsed > 0 {
		usage = &model.TokenUsage{}
	}
	var postTokens int64
	if usage != nil {
		usage.ContextTokens = contextUsed
		if usage.ContextTokens == 0 {
			usage.ContextTokens = usage.InputTokens + usage.CacheReadTokens + max(usage.OutputTokens-usage.ReasoningTokens, 0)
		}
		usage.ContextWindow = contextSize
		if usage.ContextWindow == 0 {
			usage.ContextWindow = ContextWindowForModel(turnModelID(req))
		}
		fillUsageEstimates(usage, turnModelID(req), usage.CacheReadTokens, 0)
		postTokens = usage.ContextTokens
	}
	return &CompactResult{PostTokens: postTokens, Usage: usage}, nil
}

func (a *AgyACPAdapter) ResetThread(threadID string) {
	a.mu.Lock()
	defer a.mu.Unlock()
	if a.warm != nil {
		a.warm.mu.Lock()
		delete(a.warm.sessionMap, threadID)
		a.warm.mu.Unlock()
	}
}

func isAgyNotFoundError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "not_found") ||
		strings.Contains(lower, "requested entity was not found") ||
		strings.Contains(lower, "code 404") ||
		strings.Contains(lower, "http 404")
}

func isAgyAuthOrPermissionError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "not logged into antigravity") ||
		strings.Contains(lower, "unauthenticated") ||
		strings.Contains(lower, "permission_denied") ||
		strings.Contains(lower, "code 401") ||
		strings.Contains(lower, "http 401") ||
		strings.Contains(lower, "code 403") ||
		strings.Contains(lower, "http 403")
}

func isAgyTransient5xxError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "code 500") ||
		strings.Contains(lower, "http 500") ||
		strings.Contains(lower, "code 502") ||
		strings.Contains(lower, "http 502") ||
		strings.Contains(lower, "code 503") ||
		strings.Contains(lower, "http 503") ||
		strings.Contains(lower, "code 504") ||
		strings.Contains(lower, "http 504") ||
		strings.Contains(lower, "code 529") ||
		strings.Contains(lower, "unavailable") ||
		strings.Contains(lower, "deadline_exceeded") ||
		strings.Contains(lower, "transport error") ||
		(strings.Contains(lower, "internal") && (strings.Contains(lower, "code 5") || strings.Contains(lower, "internal (") || strings.Contains(lower, "internal:")))
}

// isTransientAgyRetryableError reports whether an agy acp error is worth retrying once inside the same
// ACP session (transient 404/5xx), excluding quota/rate-limit and auth/permission errors.
func isTransientAgyRetryableError(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) {
		return false
	}
	if isRateLimitError(err) || isAgyAuthOrPermissionError(err) {
		return false
	}
	return isAgyNotFoundError(err) || isAgyTransient5xxError(err)
}

// extractAgyWarningError detects official `agy acp` warning banners emitted as agent_message_chunk text
// (e.g. "⚠ NOT_FOUND (code 404): Requested entity was not found.") when the agent executor aborts on an
// upstream API/transport error without returning a JSON-RPC error.
func extractAgyWarningError(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "⚠") {
		return "", false
	}
	body := strings.TrimPrefix(trimmed, "⚠")
	body = strings.TrimPrefix(body, "\uFE0F")
	body = strings.TrimSpace(body)
	if body == "" || len(body) > 600 || strings.Contains(body, "\n") {
		return "", false
	}
	lower := strings.ToLower(body)
	for _, marker := range []string{
		"not_found",
		"requested entity was not found",
		"resource_exhausted",
		"unavailable",
		"deadline_exceeded",
		"unauthenticated",
		"permission_denied",
		"transport error",
		"not logged into antigravity",
		"(code 401)",
		"(code 403)",
		"(code 404)",
		"(code 429)",
		"(code 500)",
		"(code 502)",
		"(code 503)",
		"(code 504)",
		"(code 529)",
		"http 401",
		"http 403",
		"http 404",
		"http 429",
		"http 500",
		"http 502",
		"http 503",
		"http 504",
		"internal (code 5",
		"internal:",
	} {
		if strings.Contains(lower, marker) {
			return body, true
		}
	}
	return "", false
}

func buildAgyPromptParts(promptText string, images []model.ImageInput) []map[string]any {
	parts := []map[string]any{{"type": "text", "text": promptText}}
	for _, img := range images {
		if b64, mimeType, ok := encodeImageBase64(img); ok {
			parts = append(parts, map[string]any{
				"type":     "image",
				"data":     b64,
				"mimeType": mimeType,
			})
		}
	}
	return parts
}
