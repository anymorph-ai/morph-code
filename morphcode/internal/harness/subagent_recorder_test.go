package harness

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type stubSubagentSession struct {
	threadID string

	mu         sync.Mutex
	events     []model.StreamEvent
	finished   bool
	finalText  string
	finishErr  error
	modelID    string
	effort     model.ReasoningEffort
	finishCh   chan struct{}
	finishOnce sync.Once
}

func newStubSubagentSession(id string) *stubSubagentSession {
	return &stubSubagentSession{
		threadID: id,
		finishCh: make(chan struct{}),
	}
}

func (s *stubSubagentSession) ThreadID() string { return s.threadID }

func (s *stubSubagentSession) Emit(ev model.StreamEvent) {
	s.mu.Lock()
	s.events = append(s.events, ev)
	s.mu.Unlock()
}

func (s *stubSubagentSession) UpdateMeta(modelID string, effort model.ReasoningEffort) {
	s.mu.Lock()
	if modelID != "" {
		s.modelID = modelID
	}
	if effort.Valid() {
		s.effort = effort
	}
	s.mu.Unlock()
}

func (s *stubSubagentSession) Finish(responseText string, err error) {
	s.mu.Lock()
	if !s.finished {
		s.finished = true
		s.finalText = responseText
		s.finishErr = err
	}
	s.mu.Unlock()
	s.finishOnce.Do(func() { close(s.finishCh) })
}

func TestExtractAgyConversationIDFromUpdate(t *testing.T) {
	want := "11111111-2222-3333-4444-555555555555"

	if got := extractAgyConversationIDFromUpdate(map[string]any{"conversationId": want}, nil, nil, ""); got != want {
		t.Fatalf("flat rawOutput: got %q, want %q", got, want)
	}
	if got := extractAgyConversationIDFromUpdate(map[string]any{
		"result": map[string]any{"data": map[string]any{"conversation_id": want}},
	}, nil, nil, ""); got != want {
		t.Fatalf("nested rawOutput: got %q, want %q", got, want)
	}
	if got := extractAgyConversationIDFromUpdate(nil, nil, map[string]any{"subagentConversationId": want}, ""); got != want {
		t.Fatalf("meta: got %q, want %q", got, want)
	}
	objContent := json.RawMessage(`{"type":"text","text":"Launched background subagent conversationId=` + want + `"}`)
	if got := extractAgyConversationIDFromUpdate(nil, objContent, nil, ""); got != want {
		t.Fatalf("object content: got %q, want %q", got, want)
	}
	arrContent := json.RawMessage(`[{"type":"content","content":{"type":"text","text":"{\"conversationId\":\"` + want + `\"}"}}]`)
	if got := extractAgyConversationIDFromUpdate(nil, arrContent, nil, ""); got != want {
		t.Fatalf("array content: got %q, want %q", got, want)
	}
}

func TestAgySubagentTranscriptTailerUnquotesUsesFullTranscriptAndCompletes(t *testing.T) {
	profileDir := t.TempDir()
	subConvID := "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	logsDir := filepath.Join(profileDir, AgyAppDataDir, "brain", subConvID, ".system_generated", "logs")
	if err := os.MkdirAll(logsDir, 0o755); err != nil {
		t.Fatalf("mkdir logs: %v", err)
	}

	compactLines := []string{
		`{"step_index":0,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","content":"Audit SwiftUI"}`,
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T14:40:00Z","model":"gemini-4-neon-xhigh","thinking":"Inspecting rendering","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status -sb\"","WaitMsBeforeAsync":"5000"}},{"name":"read_file","args":{"Path":"\"/repo/TeamChatView.swift\""}}]}`,
		`{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-15T14:40:01Z","content":"clean"}`,
		`{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-15T14:40:02Z","content":"struct TeamChatView {}"}`,
		`{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T14:40:03Z","model":"gemini-4-neon-xhigh","tool_calls":[{"name":"send_message","args":{"Recipient":"\"parent\"","Message":"\"# Audit\\n<truncated>\\nEnd\""}}],"truncated_fields":["tool_calls"]}`,
		`{"step_index":5,"source":"MODEL","type":"GENERIC","status":"DONE","created_at":"2026-12-15T14:40:04Z","content":"Message delivered."}`,
		`{"step_index":6,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T14:40:05Z","model":"gemini-4-neon-xhigh","response":"Sent audit report to parent."}`,
	}
	fullLines := append([]string(nil), compactLines...)
	fullLines[4] = `{"step_index":4,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-15T14:40:03Z","model":"gemini-4-neon-xhigh","tool_calls":[{"name":"send_message","args":{"Recipient":"\"parent\"","Message":"\"# Audit\\n- Finding 1\\n- Finding 2\""}}]}`

	if err := os.WriteFile(filepath.Join(logsDir, "transcript.jsonl"), []byte(strings.Join(compactLines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("write compact transcript: %v", err)
	}
	if err := os.WriteFile(filepath.Join(logsDir, "transcript_full.jsonl"), []byte(strings.Join(fullLines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("write full transcript: %v", err)
	}

	sess := newStubSubagentSession("sub-1")
	var gotModel string
	var gotEffort model.ReasoningEffort
	var completedText string
	completedCh := make(chan struct{}, 1)

	tailer := startAgySubagentTranscriptTailer(context.Background(), agySubagentTailerConfig{
		ProfileDir: profileDir,
		SubConvID:  subConvID,
		Sess:       sess,
		OnModelResolved: func(modelID string, effort model.ReasoningEffort) {
			gotModel = modelID
			gotEffort = effort
		},
		OnComplete: func(finalText string, err error) {
			completedText = finalText
			select {
			case completedCh <- struct{}{}:
			default:
			}
		},
	})
	defer tailer.StopAndDrain()

	select {
	case <-completedCh:
	case <-time.After(3 * time.Second):
		t.Fatal("timed out waiting for subagent tailer completion")
	}

	if gotModel != "agy/gemini-4-neon-xhigh" || gotEffort != model.EffortXHigh {
		t.Fatalf("expected resolved model agy/gemini-4-neon-xhigh / xhigh, got %q / %q", gotModel, gotEffort)
	}
	wantReport := "# Audit\n- Finding 1\n- Finding 2"
	if completedText != wantReport {
		t.Fatalf("expected full unquoted send_message report %q, got %q", wantReport, completedText)
	}

	sess.mu.Lock()
	defer sess.mu.Unlock()
	var sawCmd, sawRead, sawDelta bool
	for _, ev := range sess.events {
		if ev.Type == "terminal" && ev.Block != nil && ev.Block.Command == "git status -sb" && ev.Block.Status == "ok" {
			sawCmd = true
		}
		if ev.Type == "tool_call" && ev.Block != nil && ev.Block.FilePath == "/repo/TeamChatView.swift" && ev.Block.Status == "ok" {
			sawRead = true
		}
		if ev.Type == "delta" && ev.Delta == wantReport {
			sawDelta = true
		}
	}
	if !sawCmd || !sawRead || !sawDelta {
		t.Fatalf("missing expected unquoted events: sawCmd=%v sawRead=%v sawDelta=%v events=%+v", sawCmd, sawRead, sawDelta, sess.events)
	}
}

func TestAgyAsyncInvokeSubagentParentTranscriptDiscoveryAndLifecycle(t *testing.T) {
	profileDir := t.TempDir()
	parentConvID := "10000000-0000-0000-0000-000000000001"
	subConv1 := "20000000-0000-0000-0000-000000000001"
	subConv2 := "20000000-0000-0000-0000-000000000002"

	parentLogs := filepath.Join(profileDir, AgyAppDataDir, "brain", parentConvID, ".system_generated", "logs")
	sub1Logs := filepath.Join(profileDir, AgyAppDataDir, "brain", subConv1, ".system_generated", "logs")
	sub2Logs := filepath.Join(profileDir, AgyAppDataDir, "brain", subConv2, ".system_generated", "logs")
	for _, dir := range []string{parentLogs, sub1Logs, sub2Logs} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatalf("mkdir %s: %v", dir, err)
		}
	}

	var recMu sync.Mutex
	created := map[string]*stubSubagentSession{}
	var specs []SubagentThreadSpec
	var parentEvents []model.StreamEvent
	var parentEvMu sync.Mutex

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	state := &agySessionState{
		ctx: ctx,
		req: TurnRequest{
			ThreadID:        "parent-thread-1",
			ModelID:         "agy/gemini-4-neon-high",
			Provider:        model.ProviderAgy,
			ReasoningEffort: model.EffortXHigh,
			SubagentRecorder: func(spec SubagentThreadSpec) (SubagentSession, error) {
				recMu.Lock()
				defer recMu.Unlock()
				specs = append(specs, spec)
				sess := newStubSubagentSession("sub-thread-" + spec.ParentToolCallID)
				created[spec.ParentToolCallID] = sess
				return sess, nil
			},
		},
		emit: func(ev model.StreamEvent) {
			parentEvMu.Lock()
			parentEvents = append(parentEvents, ev)
			parentEvMu.Unlock()
		},
		threadID:   "parent-thread-1",
		toolBlocks: make(map[string]*model.TurnBlock),
		meta: &agySessionMeta{
			sessionID:      parentConvID,
			currentModelID: "gemini-4-neon-xhigh",
		},
	}
	w := &warmAgyWorker{
		profileDir: profileDir,
		sessions:   map[string]*agySessionState{parentConvID: state},
	}
	adapter := NewAgyACPAdapter("agy")

	sendUpdate := func(update map[string]any) {
		params, _ := json.Marshal(map[string]any{
			"sessionId": parentConvID,
			"update":    update,
		})
		adapter.handleAgyNotification(w, "session/update", params)
	}

	// Call 1 starts with empty status (ACP optional default) and completes launch with NO rawOutput/content.
	sendUpdate(map[string]any{
		"sessionUpdate": "tool_call",
		"toolCallId":    "tc-sub-1",
		"name":          "invoke_subagent",
		"title":         "Run invoke_subagent",
		"rawInput": map[string]any{
			"TypeName": "research",
			"Role":     "Team SwiftUI Perf Auditor",
			"Prompt":   "Audit SwiftUI rendering bottlenecks.",
			"Model":    "inherit",
		},
	})
	sendUpdate(map[string]any{
		"sessionUpdate": "tool_call_update",
		"toolCallId":    "tc-sub-1",
		"name":          "invoke_subagent",
		"status":        "completed",
	})

	// Call 2 launches in parallel, also with empty rawOutput/content.
	sendUpdate(map[string]any{
		"sessionUpdate": "tool_call",
		"toolCallId":    "tc-sub-2",
		"name":          "invoke_subagent",
		"title":         "Run invoke_subagent",
		"status":        "in_progress",
		"rawInput": map[string]any{
			"TypeName": "research",
			"Role":     "Team Server Latency Auditor",
			"Prompt":   "Audit server Durable Object latency.",
			"Model":    "flash",
		},
	})
	sendUpdate(map[string]any{
		"sessionUpdate": "tool_call_update",
		"toolCallId":    "tc-sub-2",
		"name":          "invoke_subagent",
		"status":        "completed",
	})

	// Management tools must NOT spawn fake subagent threads.
	sendUpdate(map[string]any{
		"sessionUpdate": "tool_call",
		"toolCallId":    "tc-mgmt-1",
		"name":          "manage_subagents",
		"title":         "Run manage_subagents",
		"status":        "completed",
		"rawInput":      map[string]any{"Action": "list"},
	})

	recMu.Lock()
	if len(specs) != 2 {
		t.Fatalf("expected exactly 2 subagent threads (excluding manage_subagents), got %d", len(specs))
	}
	if specs[0].ReasoningEffort != model.EffortXHigh || specs[0].ModelID != "agy/gemini-4-neon-xhigh" {
		t.Fatalf("expected inherited effort xhigh and agy/gemini-4-neon-xhigh, got %+v", specs[0])
	}
	sess1 := created["tc-sub-1"]
	sess2 := created["tc-sub-2"]
	recMu.Unlock()

	// Both subagents must still be running (NOT prematurely completed with empty reply!).
	sess1.mu.Lock()
	if sess1.finished {
		t.Fatal("subagent 1 finished prematurely upon invoke_subagent launch")
	}
	sess1.mu.Unlock()
	sess2.mu.Lock()
	if sess2.finished {
		t.Fatal("subagent 2 finished prematurely upon invoke_subagent launch")
	}
	sess2.mu.Unlock()

	w.mu.Lock()
	if state.toolBlocks["tc-sub-1"].Status != "running" || state.toolBlocks["tc-sub-1"].SubagentStatus != "running" {
		t.Fatalf("expected tc-sub-1 parent card to stay running, got status=%q subagentStatus=%q", state.toolBlocks["tc-sub-1"].Status, state.toolBlocks["tc-sub-1"].SubagentStatus)
	}
	if state.toolBlocks["tc-sub-1"].SubagentEffort != model.EffortXHigh {
		t.Fatalf("expected tc-sub-1 SubagentEffort=xhigh, got %q", state.toolBlocks["tc-sub-1"].SubagentEffort)
	}
	w.mu.Unlock()

	// Write parent transcript mapping both invoke_subagent calls to their subagent conversation UUIDs.
	parentLines := []string{
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Team SwiftUI Perf Auditor\"","Prompt":"\"Audit SwiftUI rendering bottlenecks.\""}},{"name":"invoke_subagent","args":{"Role":"\"Team Server Latency Auditor\"","Prompt":"\"Audit server Durable Object latency.\""}}]}`,
		`{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Launched subagent. conversationId: ` + subConv1 + `"}`,
		`{"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","content":"Launched subagent. conversationId: ` + subConv2 + `"}`,
	}
	if err := os.WriteFile(filepath.Join(parentLogs, "transcript.jsonl"), []byte(strings.Join(parentLines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("write parent transcript: %v", err)
	}

	// Write subagent transcripts.
	sub1Lines := []string{
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-xhigh","tool_calls":[{"name":"read_file","args":{"Path":"\"/repo/TeamChatView.swift\""}}]}`,
		`{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"ok"}`,
		`{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-xhigh","tool_calls":[{"name":"send_message","args":{"Recipient":"\"` + parentConvID + `\"","Message":"\"SwiftUI audit complete.\""}}]}`,
		`{"step_index":4,"source":"MODEL","type":"GENERIC","status":"DONE","content":"sent"}`,
		`{"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-xhigh","response":"Done."}`,
	}
	sub2Lines := []string{
		`{"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-3.8-flash-medium","tool_calls":[{"name":"send_message","args":{"Recipient":"\"` + parentConvID + `\"","Message":"\"Server audit complete.\""}}]}`,
		`{"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","content":"sent"}`,
		`{"step_index":3,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-3.8-flash-medium","response":"Done."}`,
	}
	if err := os.WriteFile(filepath.Join(sub1Logs, "transcript.jsonl"), []byte(strings.Join(sub1Lines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("write sub1 transcript: %v", err)
	}
	if err := os.WriteFile(filepath.Join(sub2Logs, "transcript.jsonl"), []byte(strings.Join(sub2Lines, "\n")+"\n"), 0o644); err != nil {
		t.Fatalf("write sub2 transcript: %v", err)
	}

	for name, sess := range map[string]*stubSubagentSession{"sub1": sess1, "sub2": sess2} {
		select {
		case <-sess.finishCh:
		case <-time.After(4 * time.Second):
			t.Fatalf("timed out waiting for %s to finish", name)
		}
	}

	sess1.mu.Lock()
	if sess1.finalText != "SwiftUI audit complete." {
		t.Fatalf("sub1 finalText=%q, want %q", sess1.finalText, "SwiftUI audit complete.")
	}
	sess1.mu.Unlock()

	sess2.mu.Lock()
	if sess2.finalText != "Server audit complete." {
		t.Fatalf("sub2 finalText=%q, want %q", sess2.finalText, "Server audit complete.")
	}
	if sess2.modelID != "agy/gemini-3.8-flash-medium" || sess2.effort != model.EffortMedium {
		t.Fatalf("sub2 resolved model/effort = %q / %q, want agy/gemini-3.8-flash-medium / medium", sess2.modelID, sess2.effort)
	}
	sess2.mu.Unlock()

	w.mu.Lock()
	if state.toolBlocks["tc-sub-1"].SubagentStatus != "completed" || state.toolBlocks["tc-sub-1"].Status != "ok" {
		t.Fatalf("expected tc-sub-1 parent card completed, got %+v", state.toolBlocks["tc-sub-1"])
	}
	if state.toolBlocks["tc-sub-2"].SubagentStatus != "completed" || state.toolBlocks["tc-sub-2"].SubagentModel != "agy/gemini-3.8-flash-medium" || state.toolBlocks["tc-sub-2"].SubagentEffort != model.EffortMedium {
		t.Fatalf("expected tc-sub-2 parent card completed with resolved model/effort, got %+v", state.toolBlocks["tc-sub-2"])
	}
	w.mu.Unlock()

	state.closeSubagents(w)
}
