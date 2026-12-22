package harness

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// SubagentThreadSpec describes a delegated subagent execution that should be recorded
// as an independent read-only ThreadKindSubagent child thread.
type SubagentThreadSpec struct {
	ParentThreadID   string
	ParentToolCallID string
	Role             string
	Title            string
	Task             string
	ModelID          string
	Provider         model.Provider
	ReasoningEffort  model.ReasoningEffort
	AccessMode       model.AccessMode
	WorkspacePath    string
}

// SubagentSession receives live stream events for one subagent thread and persists
// its final assistant reply when finished.
type SubagentSession interface {
	ThreadID() string
	Emit(ev model.StreamEvent)
	Finish(responseText string, err error)
}

// subagentMetaUpdater is optionally implemented by SubagentSession to update the subagent thread's
// resolved model and reasoning effort when discovered after creation (e.g. from Agy's transcript).
type subagentMetaUpdater interface {
	UpdateMeta(modelID string, effort model.ReasoningEffort)
}

// SubagentRecorder creates a hidden read-only ThreadKindSubagent child thread for a delegated worker.
type SubagentRecorder func(spec SubagentThreadSpec) (SubagentSession, error)

// SubagentLinkFunc notifies the parent turn when a subagent thread is created so the parent's
// subagent card immediately receives subagentThreadId, subagentModel, and subagentEffort while still running.
type SubagentLinkFunc func(parentToolCallID, role, task, subagentThreadID, modelID string, effort model.ReasoningEffort)

var uuidRegexp = regexp.MustCompile(`[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`)

var agyConvIDKeys = []string{
	"conversationId",
	"conversation_id",
	"subagentConversationId",
	"subagent_conversation_id",
	"threadId",
	"thread_id",
	"sessionId",
	"session_id",
	"id",
}

func findUUIDInValue(v any, depth int) string {
	if v == nil || depth > 6 {
		return ""
	}
	switch x := v.(type) {
	case string:
		trimmed := strings.TrimSpace(x)
		if trimmed == "" {
			return ""
		}
		if strings.HasPrefix(trimmed, "{") || strings.HasPrefix(trimmed, "[") {
			var parsed any
			if json.Unmarshal([]byte(trimmed), &parsed) == nil {
				if id := findUUIDInValue(parsed, depth+1); id != "" {
					return id
				}
			}
		}
		return uuidRegexp.FindString(trimmed)
	case map[string]any:
		for _, key := range agyConvIDKeys {
			if val, ok := x[key]; ok {
				if s, ok := val.(string); ok {
					if id := uuidRegexp.FindString(strings.TrimSpace(s)); id != "" {
						return id
					}
				}
			}
		}
		for _, val := range x {
			if id := findUUIDInValue(val, depth+1); id != "" {
				return id
			}
		}
	case []any:
		for _, el := range x {
			if id := findUUIDInValue(el, depth+1); id != "" {
				return id
			}
		}
	}
	return ""
}

// extractAgyConversationID extracts a subagent conversation UUID returned by Agy ACP's invoke_subagent tool.
func extractAgyConversationID(rawOutput any, outText string) string {
	return extractAgyConversationIDFromUpdate(rawOutput, nil, nil, outText)
}

// extractAgyConversationIDFromUpdate searches rawOutput, content, _meta, and extracted text for a subagent UUID.
func extractAgyConversationIDFromUpdate(rawOutput any, contentRaw json.RawMessage, meta map[string]any, outText string) string {
	if id := findUUIDInValue(rawOutput, 0); id != "" {
		return id
	}
	if len(meta) > 0 {
		if id := findUUIDInValue(meta, 0); id != "" {
			return id
		}
	}
	if strings.TrimSpace(outText) != "" {
		if id := findUUIDInValue(outText, 0); id != "" {
			return id
		}
	}
	if len(contentRaw) > 0 {
		var parsed any
		if json.Unmarshal(contentRaw, &parsed) == nil {
			if id := findUUIDInValue(parsed, 0); id != "" {
				return id
			}
		}
		if id := uuidRegexp.FindString(string(contentRaw)); id != "" {
			return id
		}
	}
	return ""
}

// unquoteAgyTranscriptValue unwraps JSON-encoded string literals that Agy writes into transcript.jsonl
// tool_calls[].args (for example `"\"git status -sb\""` -> `"git status -sb"`).
func unquoteAgyTranscriptValue(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if len(trimmed) >= 2 && trimmed[0] == '"' && trimmed[len(trimmed)-1] == '"' {
		var unquoted string
		if json.Unmarshal([]byte(trimmed), &unquoted) == nil {
			return unquoted
		}
	}
	return raw
}

func unquoteAgyTranscriptArgs(args map[string]any) map[string]any {
	if len(args) == 0 {
		return args
	}
	out := make(map[string]any, len(args))
	for k, v := range args {
		if s, ok := v.(string); ok {
			out[k] = unquoteAgyTranscriptValue(s)
		} else {
			out[k] = v
		}
	}
	return out
}

type agyTranscriptEntry struct {
	StepIndex       int      `json:"step_index"`
	Source          string   `json:"source"`
	Type            string   `json:"type"`
	Status          string   `json:"status"`
	Error           string   `json:"error"`
	ExitCode        *int     `json:"exit_code"`
	CreatedAt       string   `json:"created_at"`
	Model           string   `json:"model"`
	Thinking        string   `json:"thinking"`
	Response        string   `json:"response"`
	Text            string   `json:"text"`
	Content         string   `json:"content"`
	TruncatedFields []string `json:"truncated_fields"`
	ToolCalls       []struct {
		Name string         `json:"name"`
		Args map[string]any `json:"args"`
	} `json:"tool_calls"`
}

type agyPendingTranscriptTool struct {
	blk           *model.TurnBlock
	hidden        bool
	isSendMessage bool
}

type agySubagentClaimer struct {
	mu      sync.Mutex
	claimed map[string]bool
}

func newAgySubagentClaimer() *agySubagentClaimer {
	return &agySubagentClaimer{claimed: make(map[string]bool)}
}

func (c *agySubagentClaimer) TryClaim(convID string) bool {
	if c == nil || strings.TrimSpace(convID) == "" {
		return true
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.claimed[convID] {
		return false
	}
	c.claimed[convID] = true
	return true
}

func (c *agySubagentClaimer) IsClaimed(convID string) bool {
	if c == nil || strings.TrimSpace(convID) == "" {
		return false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.claimed[convID]
}

type agySubagentTailerConfig struct {
	ProfileDir      string
	ParentSessionID string
	SubConvID       string
	Role            string
	Prompt          string
	Claimer         *agySubagentClaimer
	Sess            SubagentSession
	OnModelResolved func(modelID string, effort model.ReasoningEffort)
	OnComplete      func(finalText string, err error)
}

type agyParentQueuedCall struct {
	name   string
	role   string
	prompt string
}

type agyParentCandidate struct {
	convID string
	score  int
}

type agyParentDiscoveryEntry struct {
	Type      string `json:"type"`
	Content   string `json:"content"`
	ToolCalls []struct {
		Name string         `json:"name"`
		Args map[string]any `json:"args"`
	} `json:"tool_calls"`
}

const agySendMessageSettleDelay = 2 * time.Second

// agySubagentTranscriptTailer tails an Agy ACP subagent's transcript.jsonl file and translates
// its planner responses and tool steps into StreamEvents on the subagent's Morph thread.
// When Agy does not include the subagent conversationId in the invoke_subagent tool_call_update,
// the tailer discovers it from the parent session's transcript.jsonl.
type agySubagentTranscriptTailer struct {
	profileDir      string
	parentPath      string
	parentSessionID string
	role            string
	promptPrefix    string
	claimer         *agySubagentClaimer
	sess            SubagentSession
	onModelResolved func(modelID string, effort model.ReasoningEffort)
	onComplete      func(finalText string, err error)

	ctx    context.Context
	cancel context.CancelFunc
	done   chan struct{}

	mu               sync.Mutex
	subConvID        string
	path             string
	fullPath         string
	fileOffset       int64
	fullFileOffset   int64
	parentOffset     int64
	parentPending    []byte
	parentQueue      []agyParentQueuedCall
	parentCandidates []agyParentCandidate
	lastText         string
	sentReportText   string
	sentReport       bool
	sentReportAt     time.Time
	hadAnyToolCalls  bool
	resolvedModel    string
	resolvedEffort   model.ReasoningEffort
	stepSeq          int
	pendingList      []agyPendingTranscriptTool
	completed        bool
}

func startAgySubagentTranscriptTailer(parentCtx context.Context, cfg agySubagentTailerConfig) *agySubagentTranscriptTailer {
	profileDir := strings.TrimSpace(cfg.ProfileDir)
	subConvID := strings.TrimSpace(cfg.SubConvID)
	parentSessID := strings.TrimSpace(cfg.ParentSessionID)
	if profileDir == "" || cfg.Sess == nil {
		return nil
	}
	if subConvID == "" && parentSessID == "" {
		return nil
	}
	if subConvID != "" && cfg.Claimer != nil {
		cfg.Claimer.TryClaim(subConvID)
	}
	promptPrefix := strings.TrimSpace(cfg.Prompt)
	if len(promptPrefix) > 120 {
		promptPrefix = promptPrefix[:120]
	}
	ctx, cancel := context.WithCancel(parentCtx)
	t := &agySubagentTranscriptTailer{
		profileDir:      profileDir,
		parentSessionID: parentSessID,
		role:            strings.TrimSpace(cfg.Role),
		promptPrefix:    promptPrefix,
		claimer:         cfg.Claimer,
		sess:            cfg.Sess,
		onModelResolved: cfg.OnModelResolved,
		onComplete:      cfg.OnComplete,
		ctx:             ctx,
		cancel:          cancel,
		done:            make(chan struct{}),
		subConvID:       subConvID,
	}
	if parentSessID != "" {
		t.parentPath = filepath.Join(profileDir, AgyAppDataDir, "brain", parentSessID, ".system_generated", "logs", "transcript.jsonl")
	}
	if subConvID != "" {
		logsDir := filepath.Join(profileDir, AgyAppDataDir, "brain", subConvID, ".system_generated", "logs")
		t.path = filepath.Join(logsDir, "transcript.jsonl")
		t.fullPath = filepath.Join(logsDir, "transcript_full.jsonl")
	}
	go t.run()
	return t
}

// SetConversationID binds a subagent conversation UUID discovered later from an ACP tool_call_update.
func (t *agySubagentTranscriptTailer) SetConversationID(subConvID string) {
	subConvID = strings.TrimSpace(subConvID)
	if t == nil || subConvID == "" {
		return
	}
	t.mu.Lock()
	if t.subConvID != "" {
		t.mu.Unlock()
		return
	}
	if t.claimer != nil {
		t.claimer.TryClaim(subConvID)
	}
	logsDir := filepath.Join(t.profileDir, AgyAppDataDir, "brain", subConvID, ".system_generated", "logs")
	t.subConvID = subConvID
	t.path = filepath.Join(logsDir, "transcript.jsonl")
	t.fullPath = filepath.Join(logsDir, "transcript_full.jsonl")
	t.mu.Unlock()
}

func (t *agySubagentTranscriptTailer) run() {
	defer close(t.done)
	ticker := time.NewTicker(350 * time.Millisecond)
	defer ticker.Stop()
	for {
		if t.pollOnce(false) {
			return
		}
		select {
		case <-t.ctx.Done():
			t.pollOnce(true)
			return
		case <-ticker.C:
		}
	}
}

// StopAndDrain halts polling after one final read and returns the last assistant response text observed.
func (t *agySubagentTranscriptTailer) StopAndDrain() string {
	if t == nil {
		return ""
	}
	t.cancel()
	<-t.done
	t.mu.Lock()
	defer t.mu.Unlock()
	if strings.TrimSpace(t.sentReportText) != "" {
		return strings.TrimSpace(t.sentReportText)
	}
	return strings.TrimSpace(t.lastText)
}

// pollOnce reads any complete lines appended to the subagent transcript.
// It returns true when the subagent has completed and onComplete has been invoked.
func (t *agySubagentTranscriptTailer) pollOnce(draining bool) bool {
	t.mu.Lock()
	if t.completed {
		t.mu.Unlock()
		return true
	}
	path := t.path
	parentPath := t.parentPath
	offset := t.fileOffset
	t.mu.Unlock()

	if path == "" && parentPath != "" {
		if found := t.discoverFromParentTranscript(parentPath, draining); found != "" {
			t.SetConversationID(found)
			t.mu.Lock()
			path = t.path
			offset = t.fileOffset
			t.mu.Unlock()
		}
	}
	if path == "" {
		return false
	}

	f, err := os.Open(path)
	if err != nil {
		return false
	}
	defer f.Close()

	if offset > 0 {
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return false
		}
	}
	reader := bufio.NewReaderSize(f, 64*1024)
	readAny := false
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			hasNewline := line[len(line)-1] == '\n'
			if hasNewline || draining {
				offset += int64(len(line))
				t.mu.Lock()
				t.fileOffset = offset
				t.mu.Unlock()
				raw := strings.TrimSpace(string(line))
				if raw != "" {
					readAny = true
					if t.processLine(raw) {
						return true
					}
				}
			}
		}
		if err != nil {
			break
		}
	}

	// If the subagent already sent its report via send_message and its GENERIC result settled
	// without any follow-up steps for agySendMessageSettleDelay, treat the subagent as complete.
	if !readAny && !draining {
		t.mu.Lock()
		readyToSettle := !t.completed && t.sentReport && len(t.pendingList) == 0 &&
			!t.sentReportAt.IsZero() && time.Since(t.sentReportAt) >= agySendMessageSettleDelay
		t.mu.Unlock()
		if readyToSettle {
			return t.triggerComplete(nil)
		}
	}
	return false
}

func (t *agySubagentTranscriptTailer) discoverFromParentTranscript(parentPath string, draining bool) string {
	f, err := os.Open(parentPath)
	if err != nil {
		return ""
	}
	defer f.Close()

	t.mu.Lock()
	offset := t.parentOffset
	pending := t.parentPending
	queue := t.parentQueue
	candidates := t.parentCandidates
	t.mu.Unlock()

	if info, statErr := f.Stat(); statErr == nil {
		if info.Size() < offset {
			offset = 0
			pending = nil
			queue = nil
			candidates = nil
		} else if info.Size() == offset && len(candidates) == 0 && (!draining || len(pending) == 0) {
			return ""
		}
	}

	if offset > 0 {
		if _, err := f.Seek(offset, io.SeekStart); err != nil {
			return ""
		}
	}

	processParentRaw := func(raw string) {
		raw = strings.TrimSpace(raw)
		if raw == "" {
			return
		}
		var entry agyParentDiscoveryEntry
		if json.Unmarshal([]byte(raw), &entry) != nil {
			return
		}
		switch entry.Type {
		case "PLANNER_RESPONSE":
			for _, tc := range entry.ToolCalls {
				args := unquoteAgyTranscriptArgs(tc.Args)
				queue = append(queue, agyParentQueuedCall{
					name:   tc.Name,
					role:   strings.TrimSpace(firstStringField(args, "Role", "role", "TypeName", "typeName")),
					prompt: strings.TrimSpace(firstStringField(args, "Prompt", "prompt", "Task", "task")),
				})
			}
		case "GENERIC":
			if len(queue) == 0 {
				return
			}
			qc := queue[0]
			queue = queue[1:]
			if !strings.EqualFold(qc.name, "invoke_subagent") {
				return
			}
			convID := uuidRegexp.FindString(entry.Content)
			if convID == "" || convID == t.parentSessionID {
				return
			}
			if t.claimer != nil && t.claimer.IsClaimed(convID) {
				return
			}
			if score := t.matchParentCallScore(qc.role, qc.prompt); score > 0 {
				candidates = append(candidates, agyParentCandidate{convID: convID, score: score})
			}
		}
	}

	reader := bufio.NewReaderSize(f, 64*1024)
	for {
		line, err := reader.ReadBytes('\n')
		if len(line) > 0 {
			hasNewline := line[len(line)-1] == '\n'
			offset += int64(len(line))
			if hasNewline {
				if len(pending) > 0 {
					line = append(pending, line...)
					pending = nil
				}
				processParentRaw(string(line))
			} else if draining {
				if len(pending) > 0 {
					line = append(pending, line...)
					pending = nil
				}
				processParentRaw(string(line))
			} else {
				pending = append(pending, line...)
			}
		}
		if err != nil {
			break
		}
	}
	if draining && len(pending) > 0 {
		processParentRaw(string(pending))
		pending = nil
	}

	// Prune already-claimed candidates and try claiming the highest-scoring remaining candidate.
	remaining := candidates[:0]
	for _, c := range candidates {
		if t.claimer != nil && t.claimer.IsClaimed(c.convID) {
			continue
		}
		remaining = append(remaining, c)
	}
	candidates = remaining

	claimed := ""
	for len(candidates) > 0 {
		bestIdx := -1
		for i, c := range candidates {
			if bestIdx < 0 || c.score > candidates[bestIdx].score {
				bestIdx = i
			}
		}
		if bestIdx < 0 {
			break
		}
		best := candidates[bestIdx]
		candidates = append(candidates[:bestIdx], candidates[bestIdx+1:]...)
		if t.claimer == nil || t.claimer.TryClaim(best.convID) {
			claimed = best.convID
			break
		}
	}

	t.mu.Lock()
	t.parentOffset = offset
	if claimed != "" {
		t.parentPending = nil
		t.parentQueue = nil
		t.parentCandidates = nil
	} else {
		t.parentPending = pending
		t.parentQueue = queue
		t.parentCandidates = candidates
	}
	t.mu.Unlock()
	return claimed
}

func (t *agySubagentTranscriptTailer) matchParentCallScore(role, prompt string) int {
	roleMatch := t.role != "" && role != "" && strings.EqualFold(role, t.role)
	promptMatch := false
	if t.promptPrefix != "" && prompt != "" {
		prefix := t.promptPrefix
		if len(prefix) > 60 {
			prefix = prefix[:60]
		}
		promptMatch = strings.HasPrefix(prompt, prefix) || strings.Contains(prompt, prefix)
	}
	switch {
	case roleMatch && promptMatch:
		return 4
	case promptMatch:
		return 3
	case roleMatch:
		return 2
	case t.role == "" && t.promptPrefix == "":
		return 1
	default:
		return 0
	}
}

func (t *agySubagentTranscriptTailer) readFullTranscriptStep(stepIndex int) (agyTranscriptEntry, bool) {
	t.mu.Lock()
	fullPath := t.fullPath
	startOffset := t.fullFileOffset
	t.mu.Unlock()
	if fullPath == "" {
		return agyTranscriptEntry{}, false
	}
	f, err := os.Open(fullPath)
	if err != nil {
		return agyTranscriptEntry{}, false
	}
	defer f.Close()

	if info, statErr := f.Stat(); statErr == nil && info.Size() < startOffset {
		startOffset = 0
		t.mu.Lock()
		t.fullFileOffset = 0
		t.mu.Unlock()
	}

	scanRange := func(from, stopAt int64) (agyTranscriptEntry, int64, bool) {
		if _, err := f.Seek(from, io.SeekStart); err != nil {
			return agyTranscriptEntry{}, from, false
		}
		reader := bufio.NewReaderSize(f, 64*1024)
		cur := from
		for {
			if stopAt >= 0 && cur >= stopAt {
				break
			}
			line, err := reader.ReadBytes('\n')
			if len(line) > 0 {
				hasNewline := line[len(line)-1] == '\n'
				nextCur := cur + int64(len(line))
				if len(line) <= 2*1024*1024 {
					raw := strings.TrimSpace(string(line))
					if raw != "" {
						var entry agyTranscriptEntry
						if json.Unmarshal([]byte(raw), &entry) == nil && entry.StepIndex == stepIndex {
							adv := cur
							if hasNewline {
								adv = nextCur
							}
							return entry, adv, true
						}
					}
				}
				if hasNewline {
					cur = nextCur
				}
			}
			if err != nil {
				break
			}
		}
		return agyTranscriptEntry{}, cur, false
	}

	if entry, adv, ok := scanRange(startOffset, -1); ok {
		t.mu.Lock()
		if adv > t.fullFileOffset {
			t.fullFileOffset = adv
		}
		t.mu.Unlock()
		return entry, true
	}
	if startOffset > 0 {
		if entry, _, ok := scanRange(0, startOffset); ok {
			return entry, true
		}
	}
	return agyTranscriptEntry{}, false
}

func resolveAgyTranscriptModelMeta(rawModel string) (string, model.ReasoningEffort) {
	trimmed := strings.TrimSpace(rawModel)
	if trimmed == "" {
		return "", ""
	}
	wire := strings.TrimPrefix(trimmed, "agy/")
	canonical := trimmed
	if !strings.Contains(canonical, "/") {
		canonical = "agy/" + wire
	}
	effort, _ := explicitAgyTier(wire)
	return canonical, effort
}

func (t *agySubagentTranscriptTailer) triggerComplete(runErr error) bool {
	t.mu.Lock()
	if t.completed {
		t.mu.Unlock()
		return true
	}
	t.completed = true
	finalText := strings.TrimSpace(t.sentReportText)
	if finalText == "" {
		finalText = strings.TrimSpace(t.lastText)
	}
	cb := t.onComplete
	t.mu.Unlock()

	if cb != nil {
		cb(finalText, runErr)
	}
	return true
}

func (t *agySubagentTranscriptTailer) processLine(raw string) bool {
	var entry agyTranscriptEntry
	if json.Unmarshal([]byte(raw), &entry) != nil {
		return false
	}
	if entry.Type == "PLANNER_RESPONSE" && len(entry.TruncatedFields) > 0 {
		if full, ok := t.readFullTranscriptStep(entry.StepIndex); ok {
			entry = full
		}
	}
	ts := entry.CreatedAt
	if strings.TrimSpace(ts) == "" {
		ts = time.Now().UTC().Format(time.RFC3339)
	}

	switch entry.Type {
	case "PLANNER_RESPONSE":
		if mID, mEff := resolveAgyTranscriptModelMeta(entry.Model); mID != "" {
			t.mu.Lock()
			changed := mID != t.resolvedModel || (mEff.Valid() && mEff != t.resolvedEffort)
			if changed {
				t.resolvedModel = mID
				if mEff.Valid() {
					t.resolvedEffort = mEff
				}
			}
			cb := t.onModelResolved
			eff := t.resolvedEffort
			t.mu.Unlock()
			if changed && cb != nil {
				cb(mID, eff)
			}
		}
		if thinking := strings.TrimSpace(entry.Thinking); thinking != "" {
			t.sess.Emit(model.StreamEvent{
				Type:      "thinking",
				ThreadID:  t.sess.ThreadID(),
				Delta:     thinking,
				Timestamp: ts,
			})
		}
		respText := strings.TrimSpace(entry.Response)
		if respText == "" {
			respText = strings.TrimSpace(entry.Text)
		}
		if respText == "" && strings.TrimSpace(entry.Content) != "" && len(entry.ToolCalls) == 0 {
			respText = strings.TrimSpace(entry.Content)
		}
		if respText != "" {
			t.mu.Lock()
			alreadyReported := t.sentReport && strings.TrimSpace(t.sentReportText) != ""
			if !alreadyReported {
				t.lastText = respText
			}
			t.mu.Unlock()
			if !alreadyReported {
				t.sess.Emit(model.StreamEvent{
					Type:      "delta",
					ThreadID:  t.sess.ThreadID(),
					Delta:     respText,
					Timestamp: ts,
				})
				t.sess.Emit(model.StreamEvent{
					Type:      "text_end",
					ThreadID:  t.sess.ThreadID(),
					Timestamp: ts,
				})
			}
		}
		if len(entry.ToolCalls) > 0 {
			t.mu.Lock()
			t.hadAnyToolCalls = true
			t.mu.Unlock()
		}
		for _, tc := range entry.ToolCalls {
			args := unquoteAgyTranscriptArgs(tc.Args)
			t.stepSeq++
			callID := fmt.Sprintf("agy-sub-%d-%d", entry.StepIndex, t.stepSeq)
			// If this is send_message back to parent, capture the message content as the subagent's report
			// and keep a hidden placeholder in pendingList so the matching GENERIC result stays aligned.
			if strings.EqualFold(tc.Name, "send_message") {
				if msg := strings.TrimSpace(firstStringField(args, "Message", "message")); msg != "" {
					t.mu.Lock()
					t.lastText = msg
					t.sentReportText = msg
					t.pendingList = append(t.pendingList, agyPendingTranscriptTool{
						hidden:        true,
						isSendMessage: true,
					})
					t.mu.Unlock()
					t.sess.Emit(model.StreamEvent{
						Type:      "delta",
						ThreadID:  t.sess.ThreadID(),
						Delta:     msg,
						Timestamp: ts,
					})
					t.sess.Emit(model.StreamEvent{
						Type:      "text_end",
						ThreadID:  t.sess.ThreadID(),
						Timestamp: ts,
					})
					continue
				}
			}
			tKind := agyToolKind("", tc.Name, tc.Name)
			blkKind := model.BlockToolCall
			evType := "tool_call"
			cmdStr := ""
			if strings.EqualFold(tc.Name, "run_command") || tKind == model.ToolKindExecute {
				blkKind = model.BlockTerminal
				evType = "terminal"
				cmdStr = firstStringField(args, "CommandLine", "command")
			}
			title := humanizeAgyTitle(tKind, tc.Name, tc.Name, args)
			if title == "" {
				title = humanizeRawToolLabel(tc.Name, tc.Name)
			}
			if title == "" {
				title = tc.Name
			}
			fp := firstStringField(args, "AbsolutePath", "TargetFile", "FilePath", "Path", "path", "file_path")
			if isSpacePluginTool(tc.Name, tc.Name, args) {
				fp = ""
			}
			blk := &model.TurnBlock{
				ID:           "blk-" + sanitizeIdentifier(callID),
				Kind:         blkKind,
				ToolCallID:   callID,
				ToolName:     tc.Name,
				ToolKind:     tKind,
				ToolProvider: webToolProvider(tc.Name, ""),
				Title:        title,
				Command:      cmdStr,
				FilePath:     fp,
				Status:       "running",
			}
			t.mu.Lock()
			t.pendingList = append(t.pendingList, agyPendingTranscriptTool{blk: blk})
			t.mu.Unlock()
			cp := *blk
			t.sess.Emit(model.StreamEvent{
				Type:      evType,
				ThreadID:  t.sess.ThreadID(),
				Block:     &cp,
				Timestamp: ts,
			})
		}

		// Terminal PLANNER_RESPONSE (status DONE, no tool calls, no pending tools) indicates the
		// subagent's run has finished.
		if strings.EqualFold(entry.Status, "DONE") && len(entry.ToolCalls) == 0 {
			t.mu.Lock()
			shouldFinish := len(t.pendingList) == 0 && (t.sentReport || respText != "" || t.hadAnyToolCalls)
			t.mu.Unlock()
			if shouldFinish {
				return t.triggerComplete(nil)
			}
		}

	case "GENERIC":
		t.mu.Lock()
		if len(t.pendingList) == 0 {
			t.mu.Unlock()
			return false
		}
		item := t.pendingList[0]
		t.pendingList = t.pendingList[1:]
		status := "ok"
		if strings.EqualFold(entry.Status, "ERROR") || strings.TrimSpace(entry.Error) != "" {
			status = "error"
		}
		if item.isSendMessage && status != "error" {
			t.sentReport = true
			t.sentReportAt = time.Now()
		}
		t.mu.Unlock()
		if item.hidden || item.blk == nil {
			return false
		}
		blk := item.blk
		blk.Status = status
		blk.ExitCode = entry.ExitCode
		out := strings.TrimSpace(entry.Content)
		if out == "" {
			out = strings.TrimSpace(entry.Error)
		}
		if out != "" {
			if blk.Kind == model.BlockTerminal {
				blk.Stdout = truncateStr(out, 12000)
			} else {
				blk.Content = truncateStr(out, 4000)
			}
		}
		evType := "tool_call"
		if blk.Kind == model.BlockTerminal {
			evType = "terminal"
		}
		cp := *blk
		t.sess.Emit(model.StreamEvent{
			Type:      evType,
			ThreadID:  t.sess.ThreadID(),
			Block:     &cp,
			Timestamp: ts,
		})
	}
	return false
}
