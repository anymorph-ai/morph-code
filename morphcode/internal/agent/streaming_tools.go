package agent

import (
	"context"
	"encoding/json"
	"strings"
	"sync"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// isSpeculativeStreamToolCall reports whether tc is safe to pre-execute while the LLM is still
// streaming the rest of the current step. It restricts speculative work to idempotent read-only
// tools and excludes `subagent` so a mid-stream network error never wastes a spawned LLM turn.
func isSpeculativeStreamToolCall(reg *ToolRegistry, tc ContentBlock, accessMode model.AccessMode) bool {
	if reg == nil || strings.TrimSpace(tc.ID) == "" || tc.Name == "subagent" {
		return false
	}
	return isParallelSafeToolCall(reg, tc, accessMode)
}

func canonicalToolArgs(raw json.RawMessage) string {
	s := strings.TrimSpace(string(raw))
	if s == "" {
		return "{}"
	}
	return s
}

type preExecEntry struct {
	tc      ContentBlock
	def     ToolDef
	argsStr string

	done    chan struct{}
	out     ToolOutput
	blocked bool
	aborted bool

	progressMu sync.Mutex
	onProgress func(stdout, stderr string)
}

func (e *preExecEntry) setLiveProgress(fn func(stdout, stderr string)) {
	e.progressMu.Lock()
	e.onProgress = fn
	e.progressMu.Unlock()
}

func (e *preExecEntry) emitProgress(stdout, stderr string) {
	e.progressMu.Lock()
	fn := e.onProgress
	e.progressMu.Unlock()
	if fn != nil {
		fn(stdout, stderr)
	}
}

// streamingToolExecutor overlaps read-only tool execution — and independent distinct-path
// edit/write calls when no approval prompt is required — with the remainder of an in-flight LLM
// SSE stream. As soon as any conflicting, interactive, or unknown tool arrives, a barrier halts
// further pre-execution so ordering between reads and writes is strictly preserved.
//
// UI callbacks (OnToolStart / OnToolProgress / OnToolEnd / OnAfterTool) are deferred until the
// stream completes and executeToolBatch collects each entry, ensuring zero ghost tool cards on
// retried/failed streams and identical timeline event ordering.
type streamingToolExecutor struct {
	ctx        context.Context
	cancel     context.CancelFunc
	cfg        LoopConfig
	accessMode model.AccessMode
	steer      *SteerQueue
	cb         LoopCallbacks

	sem chan struct{}

	mu             sync.Mutex
	closed         bool
	barrierHit     bool
	hasNonPathRead bool
	hasMutating    bool
	readPaths      map[string]bool
	mutatingPaths  map[string]bool
	entries        map[string]*preExecEntry
	wg             sync.WaitGroup
}

func newStreamingToolExecutor(
	parent context.Context,
	cfg LoopConfig,
	accessMode model.AccessMode,
	steer *SteerQueue,
	cb LoopCallbacks,
) *streamingToolExecutor {
	ctx, cancel := context.WithCancel(parent)
	return &streamingToolExecutor{
		ctx:           ctx,
		cancel:        cancel,
		cfg:           cfg,
		accessMode:    accessMode,
		steer:         steer,
		cb:            cb,
		sem:           make(chan struct{}, maxParallelReadOnlyTools),
		readPaths:     make(map[string]bool),
		mutatingPaths: make(map[string]bool),
		entries:       make(map[string]*preExecEntry, 4),
	}
}

// HasMutating reports whether any mutating edit/write call was speculatively started in this stream.
func (s *streamingToolExecutor) HasMutating() bool {
	if s == nil {
		return false
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.hasMutating
}

// Submit is called from provider SSE parsers as soon as one tool_use block finishes streaming.
func (s *streamingToolExecutor) Submit(tc ContentBlock) {
	if s == nil {
		return
	}
	s.mu.Lock()
	if s.closed || s.barrierHit {
		s.mu.Unlock()
		return
	}
	if s.steer != nil && s.steer.HasPending() {
		s.barrierHit = true
		s.mu.Unlock()
		return
	}
	if strings.TrimSpace(tc.ID) == "" {
		s.barrierHit = true
		s.mu.Unlock()
		return
	}
	if _, exists := s.entries[tc.ID]; exists {
		s.mu.Unlock()
		return
	}

	switch {
	case isSpeculativeStreamToolCall(s.cfg.Registry, tc, s.accessMode):
		if tc.Name == "read" {
			if p, ok := extractNormalizedToolPath(s.cfg.ToolEnv.WorkspacePath, tc); ok {
				if s.mutatingPaths[p] {
					s.barrierHit = true
					s.mu.Unlock()
					return
				}
				s.readPaths[p] = true
			} else {
				if s.hasMutating {
					s.barrierHit = true
					s.mu.Unlock()
					return
				}
				s.hasNonPathRead = true
			}
		} else {
			if s.hasMutating {
				s.barrierHit = true
				s.mu.Unlock()
				return
			}
			s.hasNonPathRead = true
		}
	default:
		normPath, ok := canParallelEditWrite(s.cfg.Registry, tc, s.accessMode, s.cfg.ToolEnv.WorkspacePath, s.cb.OnBeforeTool != nil)
		if !ok || s.hasNonPathRead || s.readPaths[normPath] || s.mutatingPaths[normPath] {
			s.barrierHit = true
			s.mu.Unlock()
			return
		}
		s.mutatingPaths[normPath] = true
		s.hasMutating = true
	}

	def, handler, ok := s.cfg.Registry.Get(tc.Name)
	if !ok {
		s.barrierHit = true
		s.mu.Unlock()
		return
	}

	argsStr := canonicalToolArgs(tc.Arguments)
	entry := &preExecEntry{
		tc:      tc,
		def:     def,
		argsStr: argsStr,
		done:    make(chan struct{}),
	}
	s.entries[tc.ID] = entry
	s.wg.Add(1)
	s.mu.Unlock()

	go s.runEntry(entry, handler)
}

func (s *streamingToolExecutor) runEntry(entry *preExecEntry, handler ToolHandler) {
	defer s.wg.Done()
	defer close(entry.done)

	select {
	case s.sem <- struct{}{}:
		defer func() { <-s.sem }()
	case <-s.ctx.Done():
		entry.aborted = true
		return
	}

	if s.ctx.Err() != nil {
		entry.aborted = true
		return
	}

	tc := entry.tc
	def := entry.def

	// Blocked shell commands fail before hooks/handlers, mirroring executeToolBatch.
	if tc.Name == "bash" {
		var bashArgs struct {
			Command string `json:"command"`
		}
		if json.Unmarshal(tc.Arguments, &bashArgs) == nil {
			if err := checkBashCommandSafety(bashArgs.Command); err != nil {
				entry.out = toolErr("%v", err)
				entry.blocked = true
				return
			}
		}
	}

	if s.cb.OnBeforeTool != nil {
		dec := s.cb.OnBeforeTool(s.ctx, tc, def, s.accessMode)
		if !dec.Allowed {
			reason := strings.TrimSpace(dec.Reason)
			if reason == "" {
				reason = "Tool execution blocked."
			}
			entry.out = toolErr("%s", reason)
			entry.blocked = true
			return
		}
	}

	if s.ctx.Err() != nil {
		entry.aborted = true
		return
	}

	env := s.cfg.ToolEnv
	env.AccessMode = s.accessMode
	env.ToolCallID = tc.ID
	if s.steer != nil {
		env.SteerPending = s.steer.HasPending
	}
	env.OnProgress = entry.emitProgress

	args := tc.Arguments
	if len(args) == 0 {
		args = json.RawMessage(`{}`)
	}
	entry.out = handler(s.ctx, env, args)
}

// Take removes and returns the pre-executed entry for tc if its ID, name, and canonical arguments
// match exactly; otherwise it returns nil so executeToolBatch runs tc normally.
func (s *streamingToolExecutor) Take(tc ContentBlock) *preExecEntry {
	if s == nil || strings.TrimSpace(tc.ID) == "" {
		return nil
	}
	s.mu.Lock()
	entry, ok := s.entries[tc.ID]
	if !ok {
		s.mu.Unlock()
		return nil
	}
	delete(s.entries, tc.ID)
	s.mu.Unlock()

	if entry.tc.Name != tc.Name || entry.argsStr != canonicalToolArgs(tc.Arguments) {
		return nil
	}
	return entry
}

// Abort cancels any unconsumed speculative work and waits for all background goroutines to exit.
func (s *streamingToolExecutor) Abort() {
	if s == nil {
		return
	}
	s.mu.Lock()
	s.closed = true
	s.mu.Unlock()
	s.cancel()
	s.wg.Wait()
}
