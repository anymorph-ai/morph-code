package harness

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// --- ClaudeCLIAdapter ---

// ClaudeCLIAdapter runs the official `claude -p --output-format stream-json --verbose` pointed at morphcode's
// local Go 1:1 passthrough router with `--resume` session continuity and tool-call streaming. When the turn can
// ask the member (approvals or questions), it runs Claude Code's bidirectional stream-json protocol: the prompt
// and any mid-turn input travel on stdin, and permission prompts arrive as `control_request` messages answered
// with `control_response` (`--permission-prompt-tool stdio`).
type ClaudeCLIAdapter struct {
	BinaryPath string
	mu         sync.Mutex
	sessionMap map[string]string            // morphThreadID -> claude session_id (or ForkSessionPrefix+source)
	live       map[string]*claudeLive       // morphThreadID -> running interactive process
	warm       map[string]*warmClaudeWorker // morphThreadID -> persistent warm interactive process
}

// claudeWarmIdleTTL shuts down an idle persistent Claude CLI process after this long without a turn.
var claudeWarmIdleTTL = 10 * time.Minute

const claudeMaxWarmWorkers = 16

type claudeWorkerSpec struct {
	binaryPath              string
	workspacePath           string
	memberID                string
	configDir               string
	wireModel               string
	accessMode              model.AccessMode
	reasoningEffort         model.ReasoningEffort
	networkSandbox          string
	autoCompactKey          string
	projectEnvKey           string
	mcpConfigKey            string
	disableClaudeAutoMemory bool
}

type claudeRawLine struct {
	text string
	err  error
}

type warmClaudeWorker struct {
	adapter       *ClaudeCLIAdapter
	threadID      string
	spec          claudeWorkerSpec
	plugins       pluginBinding
	cmd           *exec.Cmd
	cancel        context.CancelFunc
	live          *claudeLive
	mcpConfigPath string
	stderrBuf     *cappedBuffer
	lines         chan claudeRawLine
	done          chan struct{}
	waitErr       error

	mu        sync.Mutex
	busy      bool
	sessionID string
	lastUsed  time.Time
	idleTimer *time.Timer
	closeOnce sync.Once
}

func (w *warmClaudeWorker) isAlive() bool {
	select {
	case <-w.done:
		return false
	default:
		return true
	}
}

func (w *warmClaudeWorker) closeGraceful() {
	w.closeOnce.Do(func() {
		w.mu.Lock()
		if w.idleTimer != nil {
			w.idleTimer.Stop()
			w.idleTimer = nil
		}
		w.mu.Unlock()
		if w.live != nil {
			w.live.close()
		}
		// Give the CLI a brief window to exit on stdin EOF before forcing kill.
		select {
		case <-w.done:
		case <-time.After(1500 * time.Millisecond):
			if w.cancel != nil {
				w.cancel()
			}
			<-w.done
		}
	})
}

func (w *warmClaudeWorker) killNow() {
	w.closeOnce.Do(func() {
		w.mu.Lock()
		if w.idleTimer != nil {
			w.idleTimer.Stop()
			w.idleTimer = nil
		}
		w.mu.Unlock()
		if w.live != nil {
			w.live.close()
		}
		if w.cancel != nil {
			w.cancel()
		}
		<-w.done
	})
}

func (w *warmClaudeWorker) armIdleEviction() {
	ttl := claudeWarmIdleTTL
	if ttl <= 0 {
		return
	}
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.busy || !w.isAlive() {
		return
	}
	if w.idleTimer != nil {
		w.idleTimer.Stop()
	}
	w.idleTimer = time.AfterFunc(ttl, func() {
		w.adapter.evictWarmIfIdle(w.threadID, w)
	})
}

func (w *warmClaudeWorker) stopIdleEviction() {
	w.mu.Lock()
	if w.idleTimer != nil {
		w.idleTimer.Stop()
		w.idleTimer = nil
	}
	w.mu.Unlock()
}

// claudeSteerIdle closes an interactive run's stdin when it has been silent this long while a steered message
// is actively running.
var claudeSteerIdle = 2 * time.Minute

// claudeSteerPostResultIdle is the grace period after a `result` event when more user messages were sent
// than results received. It allows enough TTFT headroom for a steered Turn 2 to begin streaming, while still
// closing stdin if Claude folded the steered prompt into the completed turn.
var claudeSteerPostResultIdle = 20 * time.Second

var errClaudeInputClosed = errors.New("claude input closed")

// claudeLive is the stdin side of one interactive Claude run. In one-shot mode stdin closes once every user
// message has its result; in persistent keepAlive mode onResult signals turnDone so the CLI stays warm.
type claudeLive struct {
	mu        sync.Mutex
	stdin     io.WriteCloser
	sent      int
	results   int
	controls  int
	closed    bool
	keepAlive bool
	turnDone  chan struct{}
	idle      *time.Timer
}

func (l *claudeLive) beginTurn() chan struct{} {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.idle != nil {
		l.idle.Stop()
	}
	l.sent = 0
	l.results = 0
	l.controls = 0
	l.turnDone = make(chan struct{})
	return l.turnDone
}

func (l *claudeLive) writeLocked(v any) error {
	if l.closed {
		return errClaudeInputClosed
	}
	raw, err := json.Marshal(v)
	if err != nil {
		return err
	}
	_, err = l.stdin.Write(append(raw, '\n'))
	return err
}

func (l *claudeLive) write(v any) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.writeLocked(v)
}

// sendUser writes a user message. A run that already took its last result takes no more input.
func (l *claudeLive) sendUser(msg any) error {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.closed {
		return ErrSteerUnsupported
	}
	if err := l.writeLocked(msg); err != nil {
		return err
	}
	l.sent++
	return nil
}

func (l *claudeLive) closeLocked() {
	if l.closed {
		return
	}
	l.closed = true
	if l.idle != nil {
		l.idle.Stop()
	}
	_ = l.stdin.Close()
}

func (l *claudeLive) close() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.closeLocked()
}

// onResult counts a finished user message. In keepAlive mode it signals turnDone without closing stdin
// once every sent message has its result; otherwise it closes stdin so the CLI exits.
func (l *claudeLive) onResult() {
	l.mu.Lock()
	defer l.mu.Unlock()
	l.results++
	if l.results >= l.sent {
		if l.keepAlive {
			if l.idle != nil {
				l.idle.Stop()
			}
			if l.turnDone != nil {
				select {
				case <-l.turnDone:
				default:
					close(l.turnDone)
				}
			}
			return
		}
		l.closeLocked()
		return
	}
	d := claudeSteerPostResultIdle
	if claudeSteerIdle < d {
		d = claudeSteerIdle
	}
	l.armIdleWithLocked(d)
}

// onActivity pushes back the idle close while output keeps arriving.
func (l *claudeLive) onActivity() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.idle != nil && !l.closed {
		l.idle.Reset(claudeSteerIdle)
	}
}

func (l *claudeLive) armIdleLocked() {
	l.armIdleWithLocked(claudeSteerIdle)
}

func (l *claudeLive) armIdleWithLocked(d time.Duration) {
	if l.closed {
		return
	}
	if l.idle == nil {
		l.idle = time.AfterFunc(d, l.idleClose)
		return
	}
	l.idle.Reset(d)
}

// idleClose closes stdin unless a permission prompt is waiting on the member.
func (l *claudeLive) idleClose() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.controls > 0 {
		l.armIdleLocked()
		return
	}
	l.closeLocked()
}

func (l *claudeLive) beginControl() {
	l.mu.Lock()
	l.controls++
	l.mu.Unlock()
}

func (l *claudeLive) endControl() {
	l.mu.Lock()
	l.controls--
	l.mu.Unlock()
}

func NewClaudeCLIAdapter(binaryPath string) *ClaudeCLIAdapter {
	if binaryPath == "" {
		binaryPath = "claude"
	}
	return &ClaudeCLIAdapter{
		BinaryPath: binaryPath,
		sessionMap: make(map[string]string),
		live:       make(map[string]*claudeLive),
		warm:       make(map[string]*warmClaudeWorker),
	}
}

// claudeRunInfo is what one CLI run left behind, for deciding whether to retry it in a fresh session.
type claudeRunInfo struct {
	sessionID        string
	produced         bool
	compactPreTokens int64
}

// HasNativeAutoCompact reports that Claude Code CLI performs automatic context compaction natively
// using CLAUDE_CODE_AUTO_COMPACT_WINDOW / DISABLE_AUTO_COMPACT.
func (c *ClaudeCLIAdapter) HasNativeAutoCompact() bool { return true }

// SupportsDeferredPreTurnSnapshot reports that ClaudeCLIAdapter waits for the pre-turn snapshot
// right before starting the Claude CLI process.
func (c *ClaudeCLIAdapter) SupportsDeferredPreTurnSnapshot() bool { return true }

// Compact runs Claude Code's native `/compact` command inside the thread's active CLI session via `--resume`,
// keeping the session alive and returning the updated token usage.
func (c *ClaudeCLIAdapter) Compact(ctx context.Context, req TurnRequest) (*CompactResult, error) {
	c.mu.Lock()
	sessionID := c.sessionMap[req.ThreadID]
	c.mu.Unlock()
	if sessionID == "" {
		sessionID = strings.TrimSpace(req.ResumeSessionID)
	}
	if sessionID == "" || strings.HasPrefix(sessionID, ForkSessionPrefix) {
		return nil, ErrCompactUnsupported
	}
	compactReq := req
	compactReq.Prompt = "/compact"
	if focus := strings.TrimSpace(req.Prompt); focus != "" {
		if strings.HasPrefix(focus, "/compact") {
			compactReq.Prompt = focus
		} else {
			compactReq.Prompt = "/compact " + focus
		}
	}
	compactReq.Images = nil
	compactReq.HistoryImages = nil
	compactReq.MemoryPrefetchHints = ""
	compactReq.ApprovalHandler = nil
	compactReq.ApprovalFeedbackHandler = nil
	compactReq.QuestionHandler = nil
	c.dropWarmWorker(req.ThreadID)
	res, info, err := c.runOnce(ctx, compactReq, nil, sessionID, "")
	if err != nil {
		if isUnknownSessionError(err) {
			c.mu.Lock()
			if c.sessionMap[req.ThreadID] == sessionID {
				delete(c.sessionMap, req.ThreadID)
			}
			c.mu.Unlock()
			return nil, fmt.Errorf("%w: %v", ErrCompactUnsupported, err)
		}
		return nil, err
	}
	var postTokens int64
	if res != nil && res.Usage != nil {
		postTokens = res.Usage.ContextTokens
	}
	var usage *model.TokenUsage
	if res != nil {
		usage = res.Usage
	}
	return &CompactResult{
		PreTokens:  info.compactPreTokens,
		PostTokens: postTokens,
		Usage:      usage,
	}, nil
}

func (c *ClaudeCLIAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	c.mu.Lock()
	stored := c.sessionMap[req.ThreadID]
	c.mu.Unlock()
	if stored == "" {
		// The daemon restarted, or the thread was forked: continue the session the server kept.
		stored = strings.TrimSpace(req.ResumeSessionID)
	}
	resumeID, forkFrom := stored, ""
	if strings.HasPrefix(stored, ForkSessionPrefix) {
		resumeID, forkFrom = "", strings.TrimPrefix(stored, ForkSessionPrefix)
	}
	res, info, err := c.runOnce(ctx, req, emit, resumeID, forkFrom)
	if err != nil && (resumeID != "" || forkFrom != "") && info.sessionID == "" && !info.produced && ctx.Err() == nil && isUnknownSessionError(err) {
		// The stored session expired or lives on another machine: start over with the conversation as text.
		c.mu.Lock()
		if c.sessionMap[req.ThreadID] == stored {
			delete(c.sessionMap, req.ThreadID)
		}
		c.mu.Unlock()
		res, _, err = c.runOnce(ctx, req, emit, "", "")
	}
	return res, err
}

// isUnknownSessionError reports whether the CLI refused --resume because it does not know the session.
func isUnknownSessionError(err error) bool {
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "no conversation found") {
		return true
	}
	return strings.Contains(lower, "session") &&
		(strings.Contains(lower, "not found") || strings.Contains(lower, "expired") || strings.Contains(lower, "invalid") || strings.Contains(lower, "does not exist"))
}

func (c *ClaudeCLIAdapter) buildWorkerSpec(req TurnRequest, configDir string, mcpCfg *mcpFileFormat) claudeWorkerSpec {
	var mcpKey string
	if mcpCfg != nil {
		// Key on server names + URLs + non-volatile headers so per-turn local thread headers or unchanged
		// configs still reuse the warm worker; plugin revision/token expiry are tracked via pluginBinding.
		if raw, err := json.Marshal(mcpCfg); err == nil {
			mcpKey = string(raw)
		}
	}
	autoKey := "default"
	if req.AutoCompactEnabled != nil && !*req.AutoCompactEnabled {
		autoKey = "disabled"
	} else if req.AutoCompactTokens > 0 {
		autoKey = fmt.Sprintf("tokens:%d", req.AutoCompactTokens)
	}
	var envKey string
	if projEnv := req.currentProjectEnv(); len(projEnv) > 0 {
		if raw, err := json.Marshal(projEnv); err == nil {
			envKey = string(raw)
		}
	}
	return claudeWorkerSpec{
		binaryPath:              resolveOfficialCLI(c.BinaryPath),
		workspacePath:           req.WorkspacePath,
		memberID:                req.MemberID,
		configDir:               configDir,
		wireModel:               req.WireModel,
		accessMode:              req.AccessMode,
		reasoningEffort:         req.ReasoningEffort,
		networkSandbox:          req.NetworkSandbox,
		autoCompactKey:          autoKey,
		projectEnvKey:           envKey,
		mcpConfigKey:            mcpKey,
		disableClaudeAutoMemory: req.DisableClaudeAutoMemory,
	}
}

func (c *ClaudeCLIAdapter) evictWarmIfIdle(threadID string, w *warmClaudeWorker) {
	c.mu.Lock()
	cur := c.warm[threadID]
	if cur != w {
		c.mu.Unlock()
		return
	}
	w.mu.Lock()
	busy := w.busy
	w.mu.Unlock()
	if busy {
		c.mu.Unlock()
		return
	}
	delete(c.warm, threadID)
	c.mu.Unlock()
	w.closeGraceful()
}

func (c *ClaudeCLIAdapter) dropWarmWorker(threadID string) {
	if threadID == "" {
		return
	}
	c.mu.Lock()
	w := c.warm[threadID]
	delete(c.warm, threadID)
	c.mu.Unlock()
	if w != nil {
		w.closeGraceful()
	}
}

func (c *ClaudeCLIAdapter) evictOldestIdleWarmLocked() *warmClaudeWorker {
	var oldestKey string
	var oldest *warmClaudeWorker
	for k, w := range c.warm {
		w.mu.Lock()
		busy := w.busy
		lu := w.lastUsed
		w.mu.Unlock()
		if busy {
			continue
		}
		if oldest == nil || lu.Before(oldest.lastUsed) {
			oldestKey = k
			oldest = w
		}
	}
	if oldest != nil {
		delete(c.warm, oldestKey)
	}
	return oldest
}

func (c *ClaudeCLIAdapter) runInteractiveWarm(ctx context.Context, req TurnRequest, emit EmitFunc, resumeID, forkFrom string) (*TurnResult, claudeRunInfo, error) {
	var info claudeRunInfo
	configDir := claudeConfigDir(req)
	_ = os.MkdirAll(configDir, 0o700)

	var mcpCfg *mcpFileFormat
	if cfg, err := turnMCPConfig(req); err == nil {
		mcpCfg = &cfg
	}
	spec := c.buildWorkerSpec(req, configDir, mcpCfg)

	var w *warmClaudeWorker
	var reused bool
	var stale *warmClaudeWorker

	if req.ThreadID != "" {
		c.mu.Lock()
		if existing, ok := c.warm[req.ThreadID]; ok && existing != nil {
			existing.mu.Lock()
			canReuse := !existing.busy &&
				existing.isAlive() &&
				forkFrom == "" &&
				existing.spec == spec &&
				!pluginsStale(existing.plugins, req) &&
				(resumeID == "" || existing.sessionID == "" || existing.sessionID == resumeID)
			if canReuse {
				existing.busy = true
				existing.lastUsed = time.Now()
				w = existing
				reused = true
			} else if !existing.busy {
				delete(c.warm, req.ThreadID)
				stale = existing
			}
			existing.mu.Unlock()
		}
		c.mu.Unlock()
	}
	if stale != nil {
		stale.closeGraceful()
	}
	if w != nil {
		w.stopIdleEviction()
	}

	promptText := req.Prompt
	turnImages := req.Images
	if !reused && resumeID == "" && forkFrom == "" {
		promptText = PromptWithHistoryCtx(ctx, req.HistorySummary, promptText)
		turnImages = MergeTurnImages(req.HistoryImages, req.Images)
	}
	promptText = prependMemoryPrefetchHints(req, promptText)

	if w == nil {
		args := []string{
			"-p",
			"--output-format", "stream-json",
			"--verbose",
			"--include-partial-messages",
			"--permission-mode", ClaudePermissionMode(req.AccessMode),
			"--input-format", "stream-json",
			"--permission-prompt-tool", "stdio",
		}
		if resumeID != "" {
			args = append(args, "--resume", resumeID)
		} else if forkFrom != "" {
			args = append(args, "--resume", forkFrom, "--fork-session")
		}
		if req.WireModel != "" {
			args = append(args, "--model", req.WireModel)
		}
		if req.ReasoningEffort != "" {
			args = append(args, "--effort", string(req.ReasoningEffort))
		}
		if resumeID == "" && forkFrom == "" {
			if appendPrompt := claudeAppendSystemPrompt(req, configDir); appendPrompt != "" {
				args = append(args, "--append-system-prompt", appendPrompt)
			}
		} else {
		}
		var mcpConfigPath string
		if mcpCfg != nil {
			configPath, err := writeTurnMCPConfig(configDir, *mcpCfg)
			if err != nil {
				return nil, info, fmt.Errorf("write claude mcp config: %w", err)
			}
			mcpConfigPath = configPath
			args = append(args, "--mcp-config", configPath)
			if _, ok := mcpCfg.MCPServers[MemoryMCPServerName]; ok {
				args = append(args, "--allowedTools",
					"mcp__"+MemoryMCPServerName+"__memory_search,mcp__"+MemoryMCPServerName+"__memory_read,mcp__"+MemoryMCPServerName+"__memory_list")
			}
			if _, ok := mcpCfg.MCPServers[SwarmMCPServerName]; ok {
				args = append(args, "--allowedTools", "mcp__"+SwarmMCPServerName)
			}
			if _, ok := mcpCfg.MCPServers[FigmaMCPServerName]; ok {
				if req.AccessMode == model.AccessFullAccess {
					args = append(args, "--allowedTools", "mcp__"+FigmaMCPServerName)
				} else {
					args = append(args, "--allowedTools", claudeAutoApprovedFigmaTools())
				}
			}
			if _, ok := mcpCfg.MCPServers[WorkerMCPServerName]; ok {
				if req.IsOrchestrator || req.AccessMode == model.AccessFullAccess {
					args = append(args, "--allowedTools", "mcp__"+WorkerMCPServerName)
				} else {
					args = append(args, "--allowedTools", claudeAutoApprovedWorkerTools())
				}
			}
		}

		workerCtx, workerCancel := context.WithCancel(context.Background())
		cmd := exec.CommandContext(workerCtx, spec.binaryPath, args...)
		cmd.WaitDelay = 300 * time.Millisecond
		if req.WorkspacePath != "" {
			cmd.Dir = req.WorkspacePath
		}
		cmd.Env = applyClaudeCompactionEnv(
			AugmentMemberToolchainEnv(
				MergeProjectEnv(
					ApplyNetworkSandbox(BuildClaudeEnv(req.APIKey, req.MemberID, req.ThreadID, os.Environ()), req.NetworkSandbox),
					req.currentProjectEnv(),
				),
				"",
			),
			req,
		)
		if req.DisableClaudeAutoMemory {
			cmd.Env = append(cmd.Env, "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1")
		}

		stdout, err := cmd.StdoutPipe()
		if err != nil {
			workerCancel()
			if mcpConfigPath != "" {
				_ = os.Remove(mcpConfigPath)
			}
			return nil, info, err
		}
		stdin, err := cmd.StdinPipe()
		if err != nil {
			workerCancel()
			if mcpConfigPath != "" {
				_ = os.Remove(mcpConfigPath)
			}
			return nil, info, err
		}
		stderrBuf := &cappedBuffer{max: 4096}
		cmd.Stderr = stderrBuf
		req.waitPreTurnSnapshot()
		if err := cmd.Start(); err != nil {
			workerCancel()
			if mcpConfigPath != "" {
				_ = os.Remove(mcpConfigPath)
			}
			return nil, info, fmt.Errorf("start claude cli: %w", err)
		}

		w = &warmClaudeWorker{
			adapter:       c,
			threadID:      req.ThreadID,
			spec:          spec,
			plugins:       pluginBindingOf(req),
			cmd:           cmd,
			cancel:        workerCancel,
			live:          &claudeLive{stdin: stdin, keepAlive: true},
			mcpConfigPath: mcpConfigPath,
			stderrBuf:     stderrBuf,
			lines:         make(chan claudeRawLine, 64),
			done:          make(chan struct{}),
			busy:          true,
			sessionID:     resumeID,
			lastUsed:      time.Now(),
		}
		go func() {
			defer close(w.done)
			defer close(w.lines)
			defer func() {
				if w.mcpConfigPath != "" {
					_ = os.Remove(w.mcpConfigPath)
				}
			}()
			reader := bufio.NewReaderSize(stdout, 64*1024)
			for {
				rawLine, rErr := reader.ReadBytes('\n')
				if len(rawLine) > 0 {
					w.lines <- claudeRawLine{text: strings.TrimSpace(string(rawLine))}
				}
				if rErr != nil {
					if !errors.Is(rErr, io.EOF) {
						w.lines <- claudeRawLine{err: rErr}
					}
					break
				}
			}
			w.waitErr = w.cmd.Wait()
		}()

		if req.ThreadID != "" {
			var evicted *warmClaudeWorker
			c.mu.Lock()
			if c.warm == nil {
				c.warm = make(map[string]*warmClaudeWorker)
			}
			if len(c.warm) >= claudeMaxWarmWorkers {
				evicted = c.evictOldestIdleWarmLocked()
			}
			c.warm[req.ThreadID] = w
			c.mu.Unlock()
			if evicted != nil {
				go evicted.closeGraceful()
			}
		}
	} else {
		req.waitPreTurnSnapshot()
	}

	turnDone := w.live.beginTurn()
	c.mu.Lock()
	c.live[req.ThreadID] = w.live
	c.mu.Unlock()
	defer func() {
		c.mu.Lock()
		if c.live[req.ThreadID] == w.live {
			delete(c.live, req.ThreadID)
		}
		c.mu.Unlock()
	}()

	if err := w.live.sendUser(claudeUserMessage(ctx, promptText, turnImages)); err != nil {
		c.dropWarmIfMatch(req.ThreadID, w)
		w.killNow()
		return nil, info, fmt.Errorf("send claude prompt: %w", err)
	}

	st := &claudeStream{
		adapter:    c,
		ctx:        ctx,
		req:        req,
		emit:       emit,
		live:       w.live,
		toolBlocks: make(map[string]*model.TurnBlock),
		reported:   resumeID,
	}
	defer st.closeSubagents()

	var readErr error
	var exited bool
	var cancelled bool

turnLoop:
	for {
		select {
		case raw, ok := <-w.lines:
			if !ok {
				exited = true
				break turnLoop
			}
			if raw.err != nil {
				readErr = raw.err
				continue
			}
			if strings.HasPrefix(raw.text, "{") {
				var ev map[string]any
				if jsonErr := json.Unmarshal([]byte(raw.text), &ev); jsonErr == nil {
					w.live.onActivity()
					st.handle(ev)
				}
			}
			select {
			case <-turnDone:
				break turnLoop
			default:
			}
		case <-turnDone:
			break turnLoop
		case <-ctx.Done():
			cancelled = true
			break turnLoop
		}
	}

	if cancelled {
		c.dropWarmIfMatch(req.ThreadID, w)
		w.killNow()
		exited = true
	} else if exited {
		<-w.done
		c.dropWarmIfMatch(req.ThreadID, w)
	}

	info.sessionID = st.sessionID
	info.produced = st.produced
	info.compactPreTokens = st.lastCompactPreTokens

	var waitErr error
	if exited {
		waitErr = w.waitErr
		if cancelled && waitErr == nil {
			waitErr = ctx.Err()
		}
	}
	if waitErr == nil && readErr != nil && ctx.Err() == nil {
		waitErr = fmt.Errorf("read claude stdout: %w", readErr)
	}
	succeeded := waitErr == nil && st.errMsg == ""
	if st.sessionID != "" && req.ThreadID != "" && (succeeded || ctx.Err() != nil) {
		c.mu.Lock()
		c.sessionMap[req.ThreadID] = st.sessionID
		c.mu.Unlock()
	}

	if !exited {
		if !succeeded || req.ThreadID == "" {
			c.dropWarmIfMatch(req.ThreadID, w)
			w.closeGraceful()
		} else {
			w.mu.Lock()
			if st.sessionID != "" {
				w.sessionID = st.sessionID
			}
			w.busy = false
			w.lastUsed = time.Now()
			w.mu.Unlock()
			w.armIdleEviction()
		}
	}

	if waitErr != nil {
		detail := strings.TrimSpace(st.errMsg)
		if detail == "" {
			detail = w.stderrBuf.String()
		}
		if detail != "" {
			wrapped := fmt.Errorf("claude cli failed: %s (%w)", detail, waitErr)
			return &TurnResult{RateLimited: isRateLimitError(wrapped)}, info, wrapped
		}
		return &TurnResult{RateLimited: isRateLimitError(waitErr)}, info, waitErr
	}
	if st.errMsg != "" {
		wrapped := errors.New(st.errMsg)
		return &TurnResult{RateLimited: isRateLimitError(wrapped)}, info, wrapped
	}

	text := st.turnText()
	estTokens := int64(len(req.Prompt)+len(text)) / 3
	if st.exactTokens > 0 {
		estTokens = st.exactTokens
	}
	res := &TurnResult{
		ResponseText:    text,
		EstimatedTokens: estTokens,
		SessionID:       st.sessionID,
		Usage:           st.usage(),
	}
	st.mu.Lock()
	res.PlanApprovedClearContext = st.planApprovedClearContext
	res.ApprovedPlan = st.approvedPlan
	res.TargetAccessMode = st.targetAccessMode
	st.mu.Unlock()
	return res, info, nil
}

func (c *ClaudeCLIAdapter) dropWarmIfMatch(threadID string, w *warmClaudeWorker) {
	if threadID == "" {
		return
	}
	c.mu.Lock()
	if c.warm[threadID] == w {
		delete(c.warm, threadID)
	}
	c.mu.Unlock()
}

func (c *ClaudeCLIAdapter) runOnce(ctx context.Context, req TurnRequest, emit EmitFunc, resumeID, forkFrom string) (*TurnResult, claudeRunInfo, error) {
	interactive := req.hasApprovalHandler() || req.QuestionHandler != nil
	if interactive {
		return c.runInteractiveWarm(ctx, req, emit, resumeID, forkFrom)
	}
	var info claudeRunInfo
	configDir := claudeConfigDir(req)
	_ = os.MkdirAll(configDir, 0o700)

	promptText := req.Prompt
	turnImages := req.Images
	if resumeID == "" && forkFrom == "" {
		turnImages = MergeTurnImages(req.HistoryImages, req.Images)
	}
	if !interactive && len(turnImages) > 0 {
		promptText = withImagePathNote(ctx, promptText, turnImages)
	}
	if resumeID == "" && forkFrom == "" {
		promptText = PromptWithHistoryCtx(ctx, req.HistorySummary, promptText)
	}
	promptText = prependMemoryPrefetchHints(req, promptText)
	if resumeID != "" || forkFrom != "" {
	}

	args := []string{"-p"}
	if !interactive {
		args = append(args, promptText)
	}
	args = append(args,
		"--output-format", "stream-json",
		"--verbose",
		"--include-partial-messages",
		"--permission-mode", ClaudePermissionMode(req.AccessMode),
	)
	if interactive {
		args = append(args, "--input-format", "stream-json", "--permission-prompt-tool", "stdio")
	}
	if resumeID != "" {
		args = append(args, "--resume", resumeID)
	} else if forkFrom != "" {
		args = append(args, "--resume", forkFrom, "--fork-session")
	}
	if req.WireModel != "" {
		args = append(args, "--model", req.WireModel)
	}
	if req.ReasoningEffort != "" {
		// Claude Code's xhigh and max are two levels, so the member's pick goes as it is.
		args = append(args, "--effort", string(req.ReasoningEffort))
	}
	if resumeID == "" && forkFrom == "" {
		if appendPrompt := claudeAppendSystemPrompt(req, configDir); appendPrompt != "" {
			args = append(args, "--append-system-prompt", appendPrompt)
		}
	}
	if mcpConfig, err := turnMCPConfig(req); err == nil {
		configPath, err := writeTurnMCPConfig(configDir, mcpConfig)
		if err != nil {
			return nil, info, fmt.Errorf("write claude mcp config: %w", err)
		}
		defer os.Remove(configPath)
		args = append(args, "--mcp-config", configPath)
		if _, ok := mcpConfig.MCPServers[MemoryMCPServerName]; ok {
			// Read-only local memory tools run without interrupting permission prompts.
			args = append(args, "--allowedTools",
				"mcp__"+MemoryMCPServerName+"__memory_search,mcp__"+MemoryMCPServerName+"__memory_read,mcp__"+MemoryMCPServerName+"__memory_list")
		}
		if _, ok := mcpConfig.MCPServers[SwarmMCPServerName]; ok {
			args = append(args, "--allowedTools", "mcp__"+SwarmMCPServerName)
		}
		if _, ok := mcpConfig.MCPServers[FigmaMCPServerName]; ok {
			if req.AccessMode == model.AccessFullAccess {
				args = append(args, "--allowedTools", "mcp__"+FigmaMCPServerName)
			} else {
				args = append(args, "--allowedTools", claudeAutoApprovedFigmaTools())
			}
		}
		if _, ok := mcpConfig.MCPServers[WorkerMCPServerName]; ok {
			if req.IsOrchestrator || req.AccessMode == model.AccessFullAccess {
				args = append(args, "--allowedTools", "mcp__"+WorkerMCPServerName)
			} else {
				args = append(args, "--allowedTools", claudeAutoApprovedWorkerTools())
			}
		}
	}

	cmd := exec.CommandContext(ctx, resolveOfficialCLI(c.BinaryPath), args...)
	cmd.WaitDelay = 300 * time.Millisecond
	if req.WorkspacePath != "" {
		cmd.Dir = req.WorkspacePath
	}
	cmd.Env = applyClaudeCompactionEnv(
		AugmentMemberToolchainEnv(
			MergeProjectEnv(
				ApplyNetworkSandbox(BuildClaudeEnv(req.APIKey, req.MemberID, req.ThreadID, os.Environ()), req.NetworkSandbox),
				req.currentProjectEnv(),
			),
			"",
		),
		req,
	)
	if req.DisableClaudeAutoMemory {
		cmd.Env = append(cmd.Env, "CLAUDE_CODE_DISABLE_AUTO_MEMORY=1")
	}

	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return nil, info, err
	}
	var stdin io.WriteCloser
	if interactive {
		if stdin, err = cmd.StdinPipe(); err != nil {
			return nil, info, err
		}
	}
	stderrBuf := &cappedBuffer{max: 4096}
	cmd.Stderr = stderrBuf
	req.waitPreTurnSnapshot()
	if err := cmd.Start(); err != nil {
		return nil, info, fmt.Errorf("start claude cli: %w", err)
	}

	var live *claudeLive
	if interactive {
		live = &claudeLive{stdin: stdin}
		c.mu.Lock()
		c.live[req.ThreadID] = live
		c.mu.Unlock()
		defer func() {
			c.mu.Lock()
			if c.live[req.ThreadID] == live {
				delete(c.live, req.ThreadID)
			}
			c.mu.Unlock()
			live.close()
		}()
		if err := live.sendUser(claudeUserMessage(ctx, promptText, turnImages)); err != nil {
			_ = cmd.Process.Kill()
			_ = cmd.Wait()
			return nil, info, fmt.Errorf("send claude prompt: %w", err)
		}
	}

	st := &claudeStream{
		adapter:    c,
		ctx:        ctx,
		req:        req,
		emit:       emit,
		live:       live,
		toolBlocks: make(map[string]*model.TurnBlock),
		reported:   resumeID,
	}
	defer st.closeSubagents()
	reader := bufio.NewReaderSize(stdout, 64*1024)
	var readErr error
	for {
		rawLine, err := reader.ReadBytes('\n')
		if len(rawLine) > 0 {
			line := strings.TrimSpace(string(rawLine))
			if strings.HasPrefix(line, "{") {
				var ev map[string]any
				if jsonErr := json.Unmarshal([]byte(line), &ev); jsonErr == nil {
					if live != nil {
						live.onActivity()
					}
					st.handle(ev)
				}
			}
		}
		if err != nil {
			if !errors.Is(err, io.EOF) {
				readErr = err
			}
			break
		}
	}
	waitErr := cmd.Wait()
	if waitErr == nil && readErr != nil && ctx.Err() == nil {
		waitErr = fmt.Errorf("read claude stdout: %w", readErr)
	}
	info.sessionID = st.sessionID
	info.produced = st.produced
	info.compactPreTokens = st.lastCompactPreTokens
	succeeded := waitErr == nil && st.errMsg == ""
	// A stopped run keeps its session too, so the thread's next run, such as a steered continuation, resumes it.
	if st.sessionID != "" && req.ThreadID != "" && (succeeded || ctx.Err() != nil) {
		c.mu.Lock()
		c.sessionMap[req.ThreadID] = st.sessionID
		c.mu.Unlock()
	}
	if err := waitErr; err != nil {
		detail := strings.TrimSpace(st.errMsg)
		if detail == "" {
			detail = stderrBuf.String()
		}
		if detail != "" {
			wrapped := fmt.Errorf("claude cli failed: %s (%w)", detail, err)
			return &TurnResult{RateLimited: isRateLimitError(wrapped)}, info, wrapped
		}
		return &TurnResult{RateLimited: isRateLimitError(err)}, info, err
	}
	if st.errMsg != "" {
		wrapped := errors.New(st.errMsg)
		return &TurnResult{RateLimited: isRateLimitError(wrapped)}, info, wrapped
	}

	text := st.turnText()
	estTokens := int64(len(req.Prompt)+len(text)) / 3
	if st.exactTokens > 0 {
		estTokens = st.exactTokens
	}
	res := &TurnResult{
		ResponseText:    text,
		EstimatedTokens: estTokens,
		SessionID:       st.sessionID,
		Usage:           st.usage(),
	}
	st.mu.Lock()
	res.PlanApprovedClearContext = st.planApprovedClearContext
	res.ApprovedPlan = st.approvedPlan
	res.TargetAccessMode = st.targetAccessMode
	st.mu.Unlock()
	return res, info, nil
}

// applyClaudeCompactionEnv passes the member's auto-compaction harness setting into Claude Code CLI through its
// official environment variables. CLAUDE_CODE_AUTO_COMPACT_WINDOW sets the window compaction is measured against
// (the CLI caps it to the model's window and compacts a summary buffer before it); DISABLE_AUTO_COMPACT turns it off.
func applyClaudeCompactionEnv(env []string, req TurnRequest) []string {
	out := filterEnv(env, map[string]bool{
		"CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": true,
		"CLAUDE_CODE_AUTO_COMPACT_WINDOW": true,
		"DISABLE_AUTO_COMPACT":            true,
	})
	if req.AutoCompactEnabled != nil && !*req.AutoCompactEnabled {
		return append(out, "DISABLE_AUTO_COMPACT=1")
	}
	if req.AutoCompactTokens > 0 {
		return append(out, fmt.Sprintf("CLAUDE_CODE_AUTO_COMPACT_WINDOW=%d", req.AutoCompactTokens))
	}
	return out
}

// claudeConfigDir is the member's CLAUDE_CONFIG_DIR, where Claude Code keeps its settings and plan files.
func claudeConfigDir(req TurnRequest) string {
	return filepath.Join(req.DataRoot, "members", sanitizeIdentifier(req.MemberID), "claude")
}

// withImagePathNote names attached image files in front of a prompt for a CLI run that cannot take image blocks.
func withImagePathNote(ctx context.Context, prompt string, images []model.ImageInput) string {
	var paths []string
	for _, img := range images {
		if p := strings.TrimSpace(img.Path); p != "" {
			paths = append(paths, p)
		}
	}
	if len(paths) == 0 {
		return prompt
	}
	return i18n.Tf(ctx, "[첨부 이미지 파일: %s]\n\n%s", "[Attached image files: %s]\n\n%s", strings.Join(paths, ", "), prompt)
}

// claudeUserMessage is a stream-json user message with the text and the images as base64 blocks.
func claudeUserMessage(ctx context.Context, text string, images []model.ImageInput) map[string]any {
	content := []map[string]any{}
	var unreadable []model.ImageInput
	for _, img := range images {
		if b64, mimeType, ok := encodeImageBase64(img); ok {
			content = append(content, map[string]any{
				"type":   "image",
				"source": map[string]any{"type": "base64", "media_type": mimeType, "data": b64},
			})
		} else {
			unreadable = append(unreadable, img)
		}
	}
	content = append(content, map[string]any{"type": "text", "text": withImagePathNote(ctx, text, unreadable)})
	return map[string]any{
		"type":    "user",
		"message": map[string]any{"role": "user", "content": content},
	}
}

// claudeStream follows one Claude CLI run's stream-json output.
type claudeStream struct {
	adapter *ClaudeCLIAdapter
	ctx     context.Context
	req     TurnRequest
	emit    EmitFunc
	live    *claudeLive

	// mu guards the turn's text and the plan approval, which permission prompts read and write while the
	// output keeps streaming.
	mu                sync.Mutex
	resultText        strings.Builder
	assistantFallback strings.Builder
	exactTokens       int64
	errMsg            string
	sessionID         string
	reported          string
	produced          bool
	toolBlocks        map[string]*model.TurnBlock
	toolCanonical     map[string]string

	// inputTokens counts cache writes too; cacheWrite is their share.
	inputTokens     int64
	outputTokens    int64
	cacheRead       int64
	cacheWrite      int64
	contextTokens   int64
	reportedCostUSD float64
	// contextWindow is the window the CLI measures the turn's model against, once a result has reported it.
	contextWindow int64
	// The parts of the latest main-agent API call, which make up contextTokens.
	lastInput      int64
	lastOutput     int64
	lastCacheRead  int64
	lastCacheWrite int64

	planApprovedClearContext bool
	approvedPlan             string
	targetAccessMode         model.AccessMode

	compactions          int
	activeCompactBlock   *model.TurnBlock
	lastCompactBlock     *model.TurnBlock
	lastCompactPreTokens int64

	subagentSessions map[string]SubagentSession
	subagentStreamed map[string]bool
}

func (st *claudeStream) closeSubagents() {
	for tid, sess := range st.subagentSessions {
		var finalText string
		var err error
		if tb := st.toolBlocks[tid]; tb != nil {
			finalText = strings.TrimSpace(tb.SubagentSummary)
			if finalText == "" {
				finalText = strings.TrimSpace(tb.Content)
			}
			if tb.Status == "error" || tb.SubagentStatus == "failed" {
				err = fmt.Errorf("subagent failed")
			}
		}
		sess.Finish(finalText, err)
		delete(st.subagentSessions, tid)
	}
}

func (st *claudeStream) send(ev model.StreamEvent) {
	if st.emit != nil {
		st.emit(ev)
	}
}

func (st *claudeStream) usage() *model.TokenUsage {
	if st.inputTokens == 0 && st.outputTokens == 0 && st.contextTokens == 0 {
		return nil
	}
	ctxTokens := st.contextTokens
	lastInput, lastRead, lastWrite := st.lastInput, st.lastCacheRead, st.lastCacheWrite
	if ctxTokens == 0 {
		// Exclude output_tokens (which includes extended thinking tokens dropped on later turns).
		ctxTokens = st.inputTokens + st.cacheRead
		lastInput, lastRead, lastWrite = max(st.inputTokens-st.cacheWrite, 0), st.cacheRead, st.cacheWrite
	}
	cost := st.reportedCostUSD
	if cost == 0 {
		cost = EstimateTurnCostUSD(turnModelID(st.req), st.inputTokens-st.cacheWrite, st.outputTokens, st.cacheRead, st.cacheWrite)
	}
	// Until the CLI reports its window, the model table gives the figure.
	window := st.contextWindow
	if window <= 0 {
		window = ContextWindowForModel(turnModelID(st.req))
	}
	return &model.TokenUsage{
		InputTokens:      st.inputTokens,
		OutputTokens:     st.outputTokens,
		CacheReadTokens:  st.cacheRead,
		CacheWriteTokens: st.cacheWrite,
		ContextTokens:    ctxTokens,
		ContextWindow:    window,
		TotalCostUSD:     cost,
		Breakdown:        EstimateContextBreakdown(lastInput, 0, lastRead, lastWrite, st.mainToolSteps()),
	}
}

// claudeReportedContextWindow reads the window out of a result event's modelUsage, which maps each model the run
// used to its usage and to the context window the CLI measures it against. The entry of the turn's own model
// counts. A lone entry under another name is the turn's model too, because the CLI resolves an alias such as
// "sonnet" to the full name. When several entries match none of them, or the window is not positive, it returns
// 0 and the model table decides.
func claudeReportedContextWindow(modelUsage any, turnModel string) int64 {
	entries, ok := modelUsage.(map[string]any)
	if !ok || len(entries) == 0 {
		return 0
	}
	windowOf := func(entry any) int64 {
		fields, _ := entry.(map[string]any)
		window, _ := fields["contextWindow"].(float64)
		if window <= 0 {
			return 0
		}
		return int64(window)
	}
	want := claudeModelKey(turnModel)
	for name, entry := range entries {
		if claudeModelKey(name) == want {
			return windowOf(entry)
		}
	}
	if len(entries) == 1 {
		for _, entry := range entries {
			return windowOf(entry)
		}
	}
	return 0
}

// claudeModelKey is a Claude model name without its provider prefix and its 1M variant marker, to compare the
// name Morph asks for with the name the CLI reports.
func claudeModelKey(name string) string {
	key := strings.ToLower(strings.TrimSpace(name))
	if i := strings.LastIndex(key, "/"); i >= 0 {
		key = key[i+1:]
	}
	return strings.TrimSuffix(key, "[1m]")
}

// mainToolSteps counts the main agent's tool calls, which stay in its context; a subagent's do not.
func (st *claudeStream) mainToolSteps() int {
	steps := 0
	for _, tb := range st.toolBlocks {
		if tb.ParentToolCallID == "" {
			steps++
		}
	}
	return steps
}

// turnText is the turn's answer so far: the result text, or the assistant messages before a result.
func (st *claudeStream) turnText() string {
	st.mu.Lock()
	defer st.mu.Unlock()
	if text := strings.TrimSpace(st.resultText.String()); text != "" {
		return text
	}
	return strings.TrimSpace(st.assistantFallback.String())
}

func (st *claudeStream) appendResultText(txt string) {
	st.mu.Lock()
	st.resultText.WriteString(txt)
	st.mu.Unlock()
}

// recordPlanApproval keeps a plan the member approved for a new session, for the turn result.
func (st *claudeStream) recordPlanApproval(plan string, mode model.AccessMode) {
	st.mu.Lock()
	defer st.mu.Unlock()
	st.planApprovedClearContext = true
	st.approvedPlan = plan
	st.targetAccessMode = mode
}

func (st *claudeStream) handle(ev map[string]any) {
	if sid, ok := ev["session_id"].(string); ok && strings.TrimSpace(sid) != "" {
		st.sessionID = strings.TrimSpace(sid)
		if st.sessionID != st.reported {
			st.reported = st.sessionID
			st.req.reportSession(model.ProviderClaude, st.sessionID, "")
		}
	}
	parent, _ := ev["parent_tool_use_id"].(string)
	nowTS := time.Now().UTC().Format(time.RFC3339)
	typ, _ := ev["type"].(string)
	switch typ {
	case "system":
		subtype, _ := ev["subtype"].(string)
		switch subtype {
		case "status":
			if status, _ := ev["status"].(string); strings.EqualFold(status, "compacting") {
				id := fmt.Sprintf("blk-claude-compact-%d", st.compactions+1)
				blk := &model.TurnBlock{
					ID:     id,
					Kind:   model.BlockCompaction,
					Title:  i18n.T(st.ctx, "컨텍스트 압축 중", "Compacting context"),
					Status: "running",
					Compaction: &model.CompactionMeta{
						Trigger:   "auto",
						Native:    true,
						PreTokens: st.contextTokens,
					},
				}
				st.activeCompactBlock = blk
				cp := *blk
				meta := *blk.Compaction
				cp.Compaction = &meta
				st.send(model.StreamEvent{Type: "compaction", ThreadID: st.req.ThreadID, Block: &cp, Timestamp: nowTS})
			}
		case "compact_boundary":
			st.compactions++
			id := fmt.Sprintf("blk-claude-compact-%d", st.compactions)
			if st.activeCompactBlock != nil && st.activeCompactBlock.ID != "" {
				id = st.activeCompactBlock.ID
			}
			trigger := "auto"
			preTokens := st.contextTokens
			if metaMap, ok := ev["compact_metadata"].(map[string]any); ok {
				if t, ok := metaMap["trigger"].(string); ok && strings.TrimSpace(t) != "" {
					trigger = strings.TrimSpace(t)
				}
				if pt, ok := metaMap["pre_tokens"].(float64); ok && pt > 0 {
					preTokens = int64(pt)
				}
			}
			blk := &model.TurnBlock{
				ID:     id,
				Kind:   model.BlockCompaction,
				Title:  i18n.T(st.ctx, "컨텍스트 압축됨", "Context compacted"),
				Status: "ok",
				Compaction: &model.CompactionMeta{
					Trigger:   trigger,
					Native:    true,
					PreTokens: preTokens,
				},
			}
			st.activeCompactBlock = nil
			st.lastCompactBlock = blk
			st.lastCompactPreTokens = preTokens
			cp := *blk
			meta := *blk.Compaction
			cp.Compaction = &meta
			st.send(model.StreamEvent{Type: "compaction", ThreadID: st.req.ThreadID, Block: &cp, Timestamp: nowTS})
		}
	case "control_request":
		if st.live != nil {
			// The member may take a while to decide; the stream keeps flowing meanwhile.
			go st.adapter.answerControlRequest(st.ctx, st.req, st.live, st, ev)
		}
	case "stream_event":
		inner, _ := ev["event"].(map[string]any)
		delta, _ := inner["delta"].(map[string]any)
		if parent != "" {
			if subSess := st.subagentSessions[parent]; subSess != nil {
				if txt, ok := delta["text"].(string); ok && txt != "" {
					if st.subagentStreamed == nil {
						st.subagentStreamed = make(map[string]bool)
					}
					st.subagentStreamed[parent] = true
					subSess.Emit(model.StreamEvent{Type: "delta", ThreadID: subSess.ThreadID(), Delta: txt, Timestamp: nowTS})
				} else if thought, ok := delta["thinking"].(string); ok && thought != "" {
					subSess.Emit(model.StreamEvent{Type: "thinking", ThreadID: subSess.ThreadID(), Delta: thought, Timestamp: nowTS})
				}
			}
			return
		}
		if txt, ok := delta["text"].(string); ok && txt != "" {
			st.produced = true
			st.appendResultText(txt)
			st.send(model.StreamEvent{Type: "delta", ThreadID: st.req.ThreadID, Delta: txt, Timestamp: nowTS})
		} else if thought, ok := delta["thinking"].(string); ok && thought != "" {
			st.produced = true
			st.send(model.StreamEvent{Type: "thinking", ThreadID: st.req.ThreadID, Delta: thought, Timestamp: nowTS})
		}
	case "assistant":
		msg, _ := ev["message"].(map[string]any)
		if parent == "" {
			st.recordAssistantUsage(msg, nowTS)
		}
		content, _ := msg["content"].([]any)
		for _, rawBlock := range content {
			blk, ok := rawBlock.(map[string]any)
			if !ok {
				continue
			}
			switch blk["type"] {
			case "text":
				if parent != "" {
					if subSess := st.subagentSessions[parent]; subSess != nil {
						if txt, ok := blk["text"].(string); ok && txt != "" && !st.subagentStreamed[parent] {
							subSess.Emit(model.StreamEvent{Type: "delta", ThreadID: subSess.ThreadID(), Delta: txt, Timestamp: nowTS})
						}
						if st.subagentStreamed != nil {
							st.subagentStreamed[parent] = false
						}
						subSess.Emit(model.StreamEvent{Type: "text_end", ThreadID: subSess.ThreadID(), Timestamp: nowTS})
					}
					continue
				}
				if txt, ok := blk["text"].(string); ok && txt != "" {
					st.produced = true
					st.mu.Lock()
					st.assistantFallback.WriteString(txt)
					st.mu.Unlock()
				}
				// The message is complete; the next text starts a new note in the turn's timeline.
				st.send(model.StreamEvent{Type: "text_end", ThreadID: st.req.ThreadID, Timestamp: nowTS})
			case "tool_use":
				st.produced = true
				tb := claudeToolBlock(blk, parent, len(st.toolBlocks)+1)
				if parent == "" && isClaudeSubagentTool(tb.ToolName) && st.req.SubagentRecorder != nil {
					inp, _ := blk["input"].(map[string]any)
					taskText := firstStringField(inp, "prompt", "description")
					if taskText == "" {
						taskText = tb.Title
					}
					subModel := firstStringField(inp, "model")
					if subModel == "" {
						subModel = turnModelID(st.req)
					}
					subEffort := model.ReasoningEffort(strings.ToLower(strings.TrimSpace(firstStringField(inp, "effort", "reasoning_effort"))))
					if !subEffort.Valid() {
						subEffort = st.req.ReasoningEffort
					}
					if created, err := st.req.SubagentRecorder(SubagentThreadSpec{
						ParentThreadID:   st.req.ThreadID,
						ParentToolCallID: tb.ToolCallID,
						Role:             tb.SubagentRole,
						Title:            tb.Title,
						Task:             taskText,
						ModelID:          subModel,
						Provider:         model.ProviderClaude,
						ReasoningEffort:  subEffort,
						AccessMode:       st.req.AccessMode,
						WorkspacePath:    st.req.WorkspacePath,
					}); err == nil && created != nil {
						if st.subagentSessions == nil {
							st.subagentSessions = make(map[string]SubagentSession)
						}
						st.subagentSessions[tb.ToolCallID] = created
						tb.SubagentThreadID = created.ThreadID()
						tb.SubagentModel = subModel
						tb.SubagentEffort = subEffort
					}
				}
				st.toolBlocks[tb.ToolCallID] = tb
				inp, _ := blk["input"].(map[string]any)
				if canon := canonicalPreviewTool(tb.ToolName, "", inp); canon != "" {
					if st.toolCanonical == nil {
						st.toolCanonical = make(map[string]string)
					}
					st.toolCanonical[tb.ToolCallID] = canon
				}
				st.sendBlock(tb, nowTS)
				if parent != "" {
					if subSess := st.subagentSessions[parent]; subSess != nil {
						cp := *tb
						cp.ParentToolCallID = ""
						evType := "tool_call"
						if cp.Kind == model.BlockTerminal {
							evType = "terminal"
						}
						subSess.Emit(model.StreamEvent{Type: evType, ThreadID: subSess.ThreadID(), Block: &cp, Timestamp: nowTS})
					}
				}
			}
		}
	case "user":
		msg, _ := ev["message"].(map[string]any)
		content, _ := msg["content"].([]any)
		for _, rawBlock := range content {
			blk, ok := rawBlock.(map[string]any)
			if !ok || blk["type"] != "tool_result" {
				continue
			}
			tid, _ := blk["tool_use_id"].(string)
			tb := st.toolBlocks[tid]
			if tb == nil {
				continue
			}
			isErr, _ := blk["is_error"].(bool)
			tb.Status = "ok"
			if isErr {
				tb.Status = "error"
			}
			out := extractToolOutputText(blk["content"], nil)
			if out != "" {
				if tb.Kind == model.BlockTerminal {
					tb.Stdout = truncateStr(out, 12000)
				} else {
					tb.Content = truncateStr(out, 4000)
					canon := st.toolCanonical[tid]
					if canon == "" {
						canon = canonicalPreviewTool(tb.ToolName, tb.Title, nil)
					}
					tb.ToolPreview = extractToolPreviewByCanonical(canon, out, tb.Status)
				}
			}
			if tb.ToolKind == model.ToolKindAgent {
				tb.SubagentStatus = "completed"
				if isErr {
					tb.SubagentStatus = "failed"
				}
				tb.SubagentSummary = truncateStr(strings.TrimSpace(out), 600)
			}
			st.sendBlock(tb, nowTS)
			if tb.ParentToolCallID != "" {
				if subSess := st.subagentSessions[tb.ParentToolCallID]; subSess != nil {
					cp := *tb
					cp.ParentToolCallID = ""
					evType := "tool_call"
					if cp.Kind == model.BlockTerminal {
						evType = "terminal"
					}
					subSess.Emit(model.StreamEvent{Type: evType, ThreadID: subSess.ThreadID(), Block: &cp, Timestamp: nowTS})
				}
			}
			if subSess := st.subagentSessions[tid]; subSess != nil {
				var finishErr error
				if isErr {
					if strings.TrimSpace(out) != "" {
						finishErr = fmt.Errorf("%s", strings.TrimSpace(out))
					} else {
						finishErr = fmt.Errorf("subagent failed")
					}
				}
				subSess.Finish(strings.TrimSpace(out), finishErr)
				delete(st.subagentSessions, tid)
			}
			if !isErr && tb.ToolKind != model.ToolKindRead {
				for idx, img := range extractToolResultImages(blk["content"]) {
					imgBlk := makeInlineImageBlock(
						fmt.Sprintf("blk-img-%s-%d", sanitizeIdentifier(tid), idx),
						tb.Title,
						img.MimeType,
						img.Data,
					)
					st.send(model.StreamEvent{
						Type:      "image",
						ThreadID:  st.req.ThreadID,
						Block:     &imgBlk,
						Timestamp: nowTS,
					})
				}
			}
		}
	case "result":
		// A run that resumes a session whose background command was still going first reports that command stopped,
		// as a turn of the CLI's own (origin task-notification), before it reads the member's message. That result
		// answers nothing the run sent, so the run waits on for the one that does.
		if origin, _ := ev["origin"].(map[string]any); origin != nil {
			if kind, _ := origin["kind"].(string); kind == "task-notification" {
				return
			}
		}
		if isErr, _ := ev["is_error"].(bool); isErr {
			if txt, ok := ev["result"].(string); ok && txt != "" {
				st.errMsg = txt
			} else {
				st.errMsg = "claude CLI returned error result"
			}
		} else if txt, ok := ev["result"].(string); ok && txt != "" {
			st.mu.Lock()
			st.resultText.Reset()
			st.resultText.WriteString(txt)
			st.mu.Unlock()
		}
		// The CLI reports the cost of its whole session so far, so the latest figure is the run's cost.
		if cost, ok := ev["total_cost_usd"].(float64); ok && cost > st.reportedCostUSD {
			st.reportedCostUSD = cost
		}
		// The CLI also names the window it measures the model against, so the meter and the auto-compaction
		// threshold follow the model itself instead of a table that can fall behind it.
		if window := claudeReportedContextWindow(ev["modelUsage"], turnModelID(st.req)); window > 0 {
			st.contextWindow = window
		}
		if usage, ok := ev["usage"].(map[string]any); ok {
			inTok, _ := usage["input_tokens"].(float64)
			outTok, _ := usage["output_tokens"].(float64)
			cacheRead, _ := usage["cache_read_input_tokens"].(float64)
			cacheWrite, _ := usage["cache_creation_input_tokens"].(float64)
			if total := int64(inTok + outTok + cacheRead + cacheWrite); total > 0 {
				st.exactTokens += total
			}
			st.inputTokens += int64(inTok + cacheWrite)
			st.outputTokens += int64(outTok)
			st.cacheRead += int64(cacheRead)
			st.cacheWrite += int64(cacheWrite)
			if u := st.usage(); u != nil {
				st.send(tokenUsageEvent(st.req.ThreadID, u, nowTS))
			}
		}
		if st.live != nil {
			st.live.onResult()
		}
	default:
		if delta, ok := ev["delta"].(string); ok && delta != "" {
			st.produced = true
			st.appendResultText(delta)
			st.send(model.StreamEvent{Type: "delta", ThreadID: st.req.ThreadID, Delta: delta, Timestamp: nowTS})
		}
	}
}

// recordAssistantUsage keeps the prompt context occupancy of the latest main-agent API call:
// input + cache_read + cache_creation, matching Claude Code's own context calculation and
// excluding output_tokens (which include extended thinking tokens dropped on subsequent turns).
func (st *claudeStream) recordAssistantUsage(msg map[string]any, nowTS string) {
	usage, ok := msg["usage"].(map[string]any)
	if !ok {
		return
	}
	inTok, _ := usage["input_tokens"].(float64)
	outTok, _ := usage["output_tokens"].(float64)
	cacheRead, _ := usage["cache_read_input_tokens"].(float64)
	cacheWrite, _ := usage["cache_creation_input_tokens"].(float64)
	inputContext := int64(inTok + cacheRead + cacheWrite)
	if inputContext <= 0 || inputContext == st.contextTokens {
		return
	}
	st.contextTokens = inputContext
	st.lastInput, st.lastOutput = int64(inTok), int64(outTok)
	st.lastCacheRead, st.lastCacheWrite = int64(cacheRead), int64(cacheWrite)
	if st.lastCompactBlock != nil && st.lastCompactBlock.Compaction != nil && st.lastCompactBlock.Compaction.PostTokens == 0 {
		st.lastCompactBlock.Compaction.PostTokens = inputContext
		cp := *st.lastCompactBlock
		meta := *st.lastCompactBlock.Compaction
		cp.Compaction = &meta
		st.send(model.StreamEvent{Type: "compaction", ThreadID: st.req.ThreadID, Block: &cp, Timestamp: nowTS})
	}
	if u := st.usage(); u != nil {
		st.send(tokenUsageEvent(st.req.ThreadID, u, nowTS))
	}
}

func (st *claudeStream) sendBlock(tb *model.TurnBlock, nowTS string) {
	cp := *tb
	evType := "tool_call"
	if tb.Kind == model.BlockTerminal {
		evType = "terminal"
	}
	st.send(model.StreamEvent{Type: evType, ThreadID: st.req.ThreadID, Block: &cp, Timestamp: nowTS})
}

// claudeToolBlock is the work-log step for a Claude tool_use block. A Task/Agent call is a subagent step, and a
// call made inside a subagent names that subagent's call as its parent.
func claudeToolBlock(blk map[string]any, parent string, ordinal int) *model.TurnBlock {
	idStr, _ := blk["id"].(string)
	nameStr, _ := blk["name"].(string)
	if idStr == "" {
		idStr = fmt.Sprintf("cl-tool-%d", ordinal)
	}
	inp, _ := blk["input"].(map[string]any)
	tb := &model.TurnBlock{
		ID:               "blk-" + sanitizeIdentifier(idStr),
		Kind:             model.BlockToolCall,
		ToolCallID:       idStr,
		ParentToolCallID: parent,
		ToolName:         nameStr,
		ToolKind:         claudeToolKind(nameStr),
		ToolProvider:     webToolProvider(nameStr),
		Title:            nameStr,
		Status:           "running",
	}
	switch {
	case isClaudeSubagentTool(nameStr):
		tb.ToolKind = model.ToolKindAgent
		tb.SubagentRole = firstStringField(inp, "subagent_type", "agent_type", "role")
		if tb.SubagentRole == "" {
			tb.SubagentRole = "general-purpose"
		}
		tb.SubagentStatus = "running"
		if detail := firstStringField(inp, "description", "prompt"); detail != "" {
			tb.Title = truncateStr(detail, 160)
		} else {
			tb.Title = humanizeRawToolLabel(nameStr, nameStr)
		}
	case isClaudeMorphWorkerTool(nameStr):
		tb.ToolKind = model.ToolKindAgent
		tb.SubagentRole = firstStringField(inp, "role", "Role")
		if tb.SubagentRole == "" {
			tb.SubagentRole = "Worker"
		}
		tb.SubagentStatus = "running"
		if detail := firstStringField(inp, "role", "Role", "task", "Task"); detail != "" {
			tb.Title = truncateStr(detail, 160)
		} else {
			tb.Title = "Run worker"
		}
	case strings.EqualFold(nameStr, "Bash"):
		tb.Kind = model.BlockTerminal
		if cmdStr, ok := inp["command"].(string); ok {
			tb.Command = cmdStr
			tb.Title = cmdStr
		}
	default:
		if pluginTool, effInput, ok := unwrapMorphPluginCall(nameStr, "", inp); ok {
			pLabel, pKind, pProv := describeMorphPluginTool(pluginTool, effInput)
			if pLabel != "" {
				tb.Title = pLabel
			}
			if pKind != "" && pKind != model.ToolKindOther {
				tb.ToolKind = pKind
			}
			if pProv != "" {
				tb.ToolProvider = pProv
			}
		} else if fp, ok := inp["file_path"].(string); ok && fp != "" {
			tb.FilePath = fp
			tb.Title = fmt.Sprintf("%s %s", nameStr, filepath.Base(fp))
		} else if detail := firstStringField(inp, "description", "subagent_type", "pattern", "query", "url", "path"); detail != "" {
			tb.Title = truncateStr(detail, 160)
		} else {
			tb.Title = humanizeRawToolLabel(nameStr, nameStr)
		}
	}
	return tb
}

func isClaudeSubagentTool(name string) bool {
	return strings.EqualFold(name, "Task") || strings.EqualFold(name, "Agent")
}

func isClaudeMorphWorkerTool(name string) bool {
	tool, ok := morphWorkerToolName(name)
	return ok && tool == WorkerMCPToolName
}

// claudeActionKind is the approval kind of a Claude tool.
func claudeActionKind(toolName string) string {
	switch toolName {
	case "Bash":
		return "tool_command"
	case "Edit", "Write", "MultiEdit", "NotebookEdit":
		return "tool_file_change"
	}
	return "tool_execution"
}

// answerControlRequest answers one `control_request` from the CLI: a permission prompt goes to the member's
// approval card, an AskUserQuestion goes to the member's question card and an ExitPlanMode goes to the member's
// plan approval card.
func (c *ClaudeCLIAdapter) answerControlRequest(ctx context.Context, req TurnRequest, live *claudeLive, st *claudeStream, ev map[string]any) {
	requestID, _ := ev["request_id"].(string)
	inner, _ := ev["request"].(map[string]any)
	subtype, _ := inner["subtype"].(string)
	if subtype != "can_use_tool" {
		_ = live.write(map[string]any{
			"type": "control_response",
			"response": map[string]any{
				"subtype":    "error",
				"request_id": requestID,
				"error":      "unsupported control request: " + subtype,
			},
		})
		return
	}
	live.beginControl()
	defer live.endControl()
	toolName, _ := inner["tool_name"].(string)
	input, _ := inner["input"].(map[string]any)
	if input == nil {
		input = map[string]any{}
	}
	var decision map[string]any
	switch toolName {
	case "AskUserQuestion":
		decision = c.answerQuestion(ctx, req, input)
	case "ExitPlanMode":
		decision = c.decidePlanApproval(ctx, req, input, st)
	default:
		decision = c.decidePermission(ctx, req, toolName, input)
	}
	_ = live.write(map[string]any{
		"type": "control_response",
		"response": map[string]any{
			"subtype":    "success",
			"request_id": requestID,
			"response":   decision,
		},
	})
}

func (c *ClaudeCLIAdapter) decidePermission(ctx context.Context, req TurnRequest, toolName string, input map[string]any) map[string]any {
	allow := map[string]any{"behavior": "allow", "updatedInput": input}
	if !req.hasApprovalHandler() {
		return allow
	}
	actionKind := claudeActionKind(toolName)
	tar := ToolApprovalRequest{
		ThreadID:   req.ThreadID,
		ProjectID:  req.ProjectID,
		MemberID:   req.MemberID,
		Target:     req.ExecutionTarget,
		ActionKind: actionKind,
		ToolName:   toolName,
		Title:      humanizeRawToolLabel(toolName, toolName),
	}
	payload, _ := json.Marshal(input)
	tar.Payload = string(payload)
	switch actionKind {
	case "tool_command":
		cmd, _ := input["command"].(string)
		tar.CommandPreview = NormalizeCommandPreview(cmd)
		tar.CommandPrefix = CommandPrefixOf(cmd)
		if tar.CommandPreview != "" {
			tar.Title = truncateStr(tar.CommandPreview, 160)
		}
	case "tool_file_change":
		path := firstStringField(input, "file_path", "notebook_path")
		tar.DiffPreview = diffPreviewFromInput(path, input)
		if path != "" {
			tar.Title = toolName + " " + filepath.Base(path)
		}
	}
	tar.Summary = i18n.Tf(ctx, "Claude가 %s 작업을 실행하려고 합니다.", "Claude wants to run %s.", tar.Title)
	if desc := firstStringField(input, "description"); desc != "" {
		tar.Summary = desc
	}
	outcome, err := req.requestApproval(ctx, tar)
	if err != nil || !outcome.Allowed() {
		return map[string]any{"behavior": "deny", "message": denialMessage(ctx, outcome.Reason)}
	}
	return allow
}

// planClearContextMessageFor is what Claude reads when the member approves its plan for a new session.
func planClearContextMessageFor(ctx context.Context) string {
	return i18n.T(ctx, "계획이 승인되어 새 컨텍스트에서 구현을 시작합니다.", "The plan was approved; starting implementation in a new context.")
}

// maxPlanFileBytes caps a plan file read for the plan approval card.
const maxPlanFileBytes = 256 * 1024

// decidePlanApproval puts the plan Claude wants to leave plan mode with on the member's plan approval card. A
// denial sends the member's feedback back, so Claude revises the plan and stays in plan mode. An approval with
// a new context ends this turn and leaves the plan in the turn result, for the server to start the
// implementation in a new session. Any other approval lets Claude leave plan mode and implement in this turn.
func (c *ClaudeCLIAdapter) decidePlanApproval(ctx context.Context, req TurnRequest, input map[string]any, st *claudeStream) map[string]any {
	if !req.hasApprovalHandler() {
		return map[string]any{"behavior": "allow", "updatedInput": input}
	}
	planText := claudePlanText(req, input, st.turnText())
	payload, _ := json.Marshal(input)
	outcome, err := req.requestApproval(ctx, ToolApprovalRequest{
		ThreadID:    req.ThreadID,
		ProjectID:   req.ProjectID,
		MemberID:    req.MemberID,
		Target:      req.ExecutionTarget,
		ActionKind:  "plan_approval",
		ToolName:    "ExitPlanMode",
		Title:       i18n.T(ctx, "구현 계획 승인", "Approve Implementation Plan"),
		Summary:     i18n.T(ctx, "에이전트가 작성한 구현 계획을 검토하고 실행 모드를 선택하세요.", "Review the implementation plan and choose an execution mode."),
		Payload:     string(payload),
		PlanContent: planText,
	})
	if err != nil || !outcome.Allowed() {
		return map[string]any{"behavior": "deny", "message": denialMessage(ctx, outcome.Reason)}
	}
	if outcome.ClearContext {
		st.recordPlanApproval(planText, outcome.TargetAccessMode)
		return map[string]any{"behavior": "deny", "message": planClearContextMessageFor(ctx)}
	}
	return map[string]any{
		"behavior":     "allow",
		"updatedInput": input,
		"updatedPermissions": []any{map[string]any{
			"type":        "setMode",
			"mode":        claudeModeAfterPlan(outcome.TargetAccessMode),
			"destination": "session",
		}},
	}
}

// claudeModeAfterPlan is the permission mode a Claude session switches to when the member approves its plan in
// place. A CLI started in plan mode was not launched with bypassPermissions available and may refuse to switch
// into it, so full access implements with edits accepted while the server auto-approves non-sensitive tool
// requests for the full_access thread; a new-context approval starts a run in full access instead.
func claudeModeAfterPlan(mode model.AccessMode) string {
	if mode == model.AccessFullAccess {
		return ClaudePermissionMode(model.AccessDefaultPermissions)
	}
	return ClaudePermissionMode(mode)
}

// claudePlanText is the plan an ExitPlanMode call carries: its plan field, else the plan file it names inside the
// workspace or the member's Claude home, else the turn's text so far.
func claudePlanText(req TurnRequest, input map[string]any, turnText string) string {
	if plan := firstStringField(input, "plan"); plan != "" {
		return plan
	}
	if path := firstStringField(input, "planFilePath"); path != "" {
		if plan := readClaudePlanFile(req, path); plan != "" {
			return plan
		}
	}
	return strings.TrimSpace(turnText)
}

// readClaudePlanFile reads a plan file the CLI named, when it lies inside the workspace or the member's Claude
// home, so a plan approval card never shows another file the daemon can read.
func readClaudePlanFile(req TurnRequest, path string) string {
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		return ""
	}
	inside := false
	for _, root := range []string{req.WorkspacePath, claudeConfigDir(req)} {
		if strings.TrimSpace(root) == "" {
			continue
		}
		realRoot, err := filepath.EvalSymlinks(root)
		if err != nil {
			continue
		}
		if rel, err := filepath.Rel(realRoot, resolved); err == nil && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			inside = true
			break
		}
	}
	if !inside {
		return ""
	}
	f, err := os.Open(resolved)
	if err != nil {
		return ""
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxPlanFileBytes))
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(data))
}

// answerQuestion turns Claude's AskUserQuestion into the member's question card and returns the answers the way
// the tool reads them: the chosen option labels keyed by question text.
func (c *ClaudeCLIAdapter) answerQuestion(ctx context.Context, req TurnRequest, input map[string]any) map[string]any {
	rawQuestions, _ := input["questions"].([]any)
	if req.QuestionHandler == nil || len(rawQuestions) == 0 {
		return map[string]any{"behavior": "allow", "updatedInput": input}
	}
	items := make([]model.QuestionItem, 0, len(rawQuestions))
	texts := make(map[string]string, len(rawQuestions))
	for i, raw := range rawQuestions {
		q, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		item := model.QuestionItem{
			ID:       fmt.Sprintf("q%d", i+1),
			Header:   firstStringField(q, "header"),
			Question: firstStringField(q, "question"),
		}
		item.MultiSelect, _ = q["multiSelect"].(bool)
		if v, ok := q["isSecret"].(bool); ok && v {
			item.IsSecret = true
		} else if v, ok := q["is_secret"].(bool); ok && v {
			item.IsSecret = true
		} else if v, ok := q["secret"].(bool); ok && v {
			item.IsSecret = true
		}
		opts, _ := q["options"].([]any)
		for _, rawOpt := range opts {
			o, ok := rawOpt.(map[string]any)
			if !ok {
				continue
			}
			label := firstStringField(o, "label")
			if label == "" {
				continue
			}
			item.Options = append(item.Options, model.QuestionOption{Value: label, Label: label, Description: firstStringField(o, "description")})
		}
		item.AllowOther = true
		texts[item.ID] = item.Question
		items = append(items, item)
	}
	resp, err := req.QuestionHandler(ctx, UserQuestionRequest{
		ThreadID:  req.ThreadID,
		ProjectID: req.ProjectID,
		MemberID:  req.MemberID,
		Title:     i18n.T(ctx, "확인이 필요합니다", "Confirmation Required"),
		Questions: items,
	})
	if err != nil || !strings.EqualFold(resp.Action, "accept") {
		return map[string]any{"behavior": "deny", "message": i18n.T(ctx, "사용자가 질문에 답하지 않았습니다.", "The user did not answer the question.")}
	}
	answers := make(map[string]any, len(items))
	for _, item := range items {
		var vals []string
		for _, v := range resp.Answers[item.ID] {
			if v = strings.TrimSpace(strings.TrimPrefix(v, "other:")); v != "" {
				vals = append(vals, v)
			}
		}
		if len(vals) > 0 {
			answers[texts[item.ID]] = strings.Join(vals, ", ")
		}
	}
	updated := make(map[string]any, len(input)+1)
	for k, v := range input {
		updated[k] = v
	}
	updated["answers"] = answers
	if note := model.FormatQuestionAttachmentsNote(resp.Attachments); note != "" {
		answers["Attached files"] = note
	}
	return map[string]any{"behavior": "allow", "updatedInput": updated}
}

func (c *ClaudeCLIAdapter) Close() error {
	c.mu.Lock()
	workers := make([]*warmClaudeWorker, 0, len(c.warm))
	for k, w := range c.warm {
		workers = append(workers, w)
		delete(c.warm, k)
	}
	c.mu.Unlock()
	for _, w := range workers {
		w.closeGraceful()
	}
	return nil
}

// ResetThread forgets the thread's Claude session and shuts down any warm worker for it.
func (c *ClaudeCLIAdapter) ResetThread(threadID string) {
	c.mu.Lock()
	delete(c.sessionMap, threadID)
	w := c.warm[threadID]
	delete(c.warm, threadID)
	c.mu.Unlock()
	if w != nil {
		w.closeGraceful()
	}
}

// Steer writes the input as a new user message into the thread's running interactive Claude run. A run in `-p`
// mode, or one that already finished its last message, reports ErrSteerUnsupported and the server restarts the
// call with the input instead.
func (c *ClaudeCLIAdapter) Steer(ctx context.Context, req TurnRequest, prompt string, images []model.ImageInput) error {
	c.mu.Lock()
	live := c.live[req.ThreadID]
	c.mu.Unlock()
	if live == nil {
		return ErrSteerUnsupported
	}
	return live.sendUser(claudeUserMessage(ctx, prompt, images))
}

// ForkThread makes the thread's first run fork the source session with `--resume <source> --fork-session`.
// Claude Code forks only while running a turn, so the returned session is a fork marker the server stores until
// that run reports the new session.
func (c *ClaudeCLIAdapter) ForkThread(_ context.Context, req TurnRequest, sourceSessionID string) (string, error) {
	src := strings.TrimPrefix(strings.TrimSpace(sourceSessionID), ForkSessionPrefix)
	if src == "" || req.ThreadID == "" {
		return "", ErrForkUnsupported
	}
	marker := ForkSessionPrefix + src
	c.mu.Lock()
	c.sessionMap[req.ThreadID] = marker
	w := c.warm[req.ThreadID]
	delete(c.warm, req.ThreadID)
	c.mu.Unlock()
	if w != nil {
		w.closeGraceful()
	}
	return marker, nil
}
