package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestBuildSystemPromptPartsKeepsStaticPrefixImmutableAcrossTodosAndMode(t *testing.T) {
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "AGENTS.md"), []byte("Always run go test."), 0o644)

	opts1 := SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessPlan,
		Todos:         []TodoItem{{Title: "Step 1", Status: "in_progress"}},
	}
	opts2 := SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessFullAccess,
		Todos:         []TodoItem{{Title: "Step 1", Status: "done"}, {Title: "Step 2", Status: "in_progress"}},
	}

	static1, dyn1 := BuildSystemPromptParts(opts1)
	static2, dyn2 := BuildSystemPromptParts(opts2)

	if static1 != static2 {
		t.Fatalf("expected static prefix to remain byte-identical when todos/mode change:\n---1---\n%s\n---2---\n%s", static1, static2)
	}
	if !strings.Contains(static1, "Always run go test.") {
		t.Fatalf("expected AGENTS.md in static prefix")
	}
	if strings.Contains(static1, "Step 1") || strings.Contains(static1, "Plan mode") {
		t.Fatalf("volatile todo/mode state leaked into static prefix:\n%s", static1)
	}
	if !strings.Contains(dyn1, "Plan mode") || !strings.Contains(dyn1, "Step 1") {
		t.Fatalf("expected dynamic context 1 to contain mode and todo, got:\n%s", dyn1)
	}
	if !strings.Contains(dyn2, "Full access") || !strings.Contains(dyn2, "Step 2") {
		t.Fatalf("expected dynamic context 2 to contain updated mode and todo, got:\n%s", dyn2)
	}
}

func TestProviderAnthropicCustomOmitsOAuthHeadersAndAppendsUncachedDynamicContext(t *testing.T) {
	var (
		seenBeta     string
		seenUA       string
		seenToolName string
		seenSystem   []any
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		seenBeta = r.Header.Get("anthropic-beta")
		seenUA = r.Header.Get("User-Agent")
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seenSystem, _ = body["system"].([]any)
		if tools, ok := body["tools"].([]any); ok && len(tools) > 0 {
			seenToolName, _ = tools[0].(map[string]any)["name"].(string)
		}
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_c1\",\"model\":\"custom-claude\",\"usage\":{\"input_tokens\":50}}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_c1\",\"name\":\"read\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"x.go\\\"}\"}}\n\n")
		fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":10}}\n\n")
		fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	res, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:         model.Provider("custom:my-anthropic"),
		CustomProviderID: "my-anthropic",
		CustomProtocol:   model.ProtocolAnthropic,
		WireModel:        "custom-claude",
		BaseURL: srv.URL, APIKey: "test-key",
		SystemPrompt:     "Static system rules.",
		DynamicContext:   "Runtime state:\n- Date: 2026-12-07",
		Messages:         []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		Tools:            []ToolDef{{Name: "read", Description: "Read file"}},
	}, StreamCallbacks{})
	if err != nil {
		t.Fatalf("custom anthropic error: %v", err)
	}
	if seenBeta != "" {
		t.Fatalf("expected no OAuth anthropic-beta header on custom provider, got %q", seenBeta)
	}
	if strings.Contains(seenUA, "claude-cli") {
		t.Fatalf("expected no claude-cli User-Agent on custom provider, got %q", seenUA)
	}
	if seenToolName != "read" {
		t.Fatalf("expected unprefixed tool name 'read' on custom provider, got %q", seenToolName)
	}
	if len(seenSystem) != 2 {
		t.Fatalf("expected 2 system blocks (static + dynamic, no OAuth identity), got %d: %+v", len(seenSystem), seenSystem)
	}
	b0 := seenSystem[0].(map[string]any)
	b1 := seenSystem[1].(map[string]any)
	if b0["cache_control"] != nil {
		t.Fatalf("expected custom provider static system block to omit Anthropic cache_control")
	}
	if b1["cache_control"] != nil {
		t.Fatalf("expected dynamic context block to be uncached")
	}
	if res.Message.Provider != model.Provider("custom:my-anthropic") {
		t.Fatalf("expected custom provider on response, got %q", res.Message.Provider)
	}
	tcs := res.Message.ToolCalls()
	if len(tcs) != 1 || tcs[0].Name != "read" {
		t.Fatalf("expected tool call 'read', got %+v", tcs)
	}
}

func TestProviderOpenAICompatPreservesProviderAndAttachesDynamicContext(t *testing.T) {
	var seenMessages []any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seenMessages, _ = body["messages"].([]any)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"id\":\"cmpl_v1\",\"model\":\"deepseek-v4.1-flash-eco\",\"choices\":[{\"delta\":{\"content\":\"ok\"},\"finish_reason\":\"stop\"}]}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	res, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:       model.ProviderDeepSeek,
		WireModel:      "deepseek-v4.1-flash-eco",
		BaseURL: srv.URL, APIKey: "test-key",
		SystemPrompt:   "Static prompt",
		DynamicContext: "Runtime state:\n- Date: 2026-12-07",
		Messages:       []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hello"}}}},
	}, StreamCallbacks{})
	if err != nil {
		t.Fatalf("deepseek stream error: %v", err)
	}
	if res.Message.Provider != model.ProviderDeepSeek {
		t.Fatalf("expected ProviderDeepSeek, got %q", res.Message.Provider)
	}
	if len(seenMessages) != 2 {
		t.Fatalf("expected 2 messages (system + user), got %d", len(seenMessages))
	}
	sysMsg := seenMessages[0].(map[string]any)["content"].(string)
	usrMsg := seenMessages[1].(map[string]any)["content"].(string)
	if sysMsg != "Static prompt" {
		t.Fatalf("expected immutable static system message, got %q", sysMsg)
	}
	if !strings.Contains(usrMsg, "<runtime_context>") || !strings.Contains(usrMsg, "Date: 2026-12-07") {
		t.Fatalf("expected dynamic context attached to tail user message, got %q", usrMsg)
	}
}

func TestProviderCodexAppendsDynamicContextAtInputTail(t *testing.T) {
	var (
		seenInstructions string
		seenInput        []any
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seenInstructions, _ = body["instructions"].(string)
		seenInput, _ = body["input"].([]any)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"done\"}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-6.2-sol\",\"usage\":{\"input_tokens\":50,\"output_tokens\":5}}}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	_, err := client.StreamCompletion(context.Background(), LLMRequest{
		Provider:       model.ProviderCodex,
		WireModel:      "gpt-6.2-sol",
		BaseURL: srv.URL, APIKey: "test-key",
		SystemPrompt:   "Static Codex instructions",
		DynamicContext: "Runtime state:\n- Git branch: feat/test",
		Messages:       []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
	}, StreamCallbacks{})
	if err != nil {
		t.Fatalf("codex stream error: %v", err)
	}
	if seenInstructions != "You are Morph Code." {
		t.Fatalf("expected short fixed top-level instructions, got %q", seenInstructions)
	}
	if len(seenInput) != 3 {
		t.Fatalf("expected 3 input items (leading static developer + user + tail dynamic developer), got %d", len(seenInput))
	}
	lead := seenInput[0].(map[string]any)
	leadText := lead["content"].([]any)[0].(map[string]any)["text"].(string)
	if lead["role"] != "developer" || leadText != "Static Codex instructions" {
		t.Fatalf("expected leading developer message with static system prompt, got %+v", lead)
	}
	tail := seenInput[2].(map[string]any)
	if tail["role"] != "developer" {
		t.Fatalf("expected tail role 'developer', got %v", tail["role"])
	}
}

func TestCodexEffortSwitchPreservesRootEffortAndEmitsConfigurationUpdate(t *testing.T) {
	var seenBodies []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seenBodies = append(seenBodies, body)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"type\":\"response.output_text.delta\",\"delta\":\"ok\"}\n\n")
		fmt.Fprint(w, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-6.2-sol\",\"usage\":{\"input_tokens\":100,\"output_tokens\":2}}}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	sess := &Session{ID: "sess-codex-effort", ThreadID: "th-codex-effort"}
	runTurn := func(effort model.ReasoningEffort, prompt string) {
		t.Helper()
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: client.StreamCompletion,
			BaseRequest: LLMRequest{
				Provider:        model.ProviderCodex,
				WireModel:       "gpt-6.2-sol",
				BaseURL: srv.URL, APIKey: "test-key",
				SystemPrompt:    "Static Codex rules",
				ReasoningEffort: effort,
			},
			Registry: NewDefaultRegistry(false),
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: prompt}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("turn %q (%s) failed: %v", prompt, effort, err)
		}
	}

	runTurn(model.EffortMedium, "turn 1")
	runTurn(model.EffortHigh, "turn 2")
	runTurn(model.EffortHigh, "turn 3")

	if len(seenBodies) != 3 {
		t.Fatalf("expected 3 requests, got %d", len(seenBodies))
	}
	for i, b := range seenBodies {
		rsn, _ := b["reasoning"].(map[string]any)
		if rsn["effort"] != "medium" {
			t.Fatalf("turn %d: expected immutable root reasoning.effort=medium, got %+v", i+1, rsn)
		}
	}
	// Turn 2 and Turn 3 should contain exactly one configuration_update(effort=high) between turn 1 and turn 2.
	for _, idx := range []int{1, 2} {
		items, _ := seenBodies[idx]["input"].([]any)
		cfgCount := 0
		for _, it := range items {
			m, _ := it.(map[string]any)
			if m["type"] == "configuration_update" {
				cfgCount++
				r, _ := m["reasoning"].(map[string]any)
				if r["effort"] != "high" {
					t.Fatalf("turn %d: expected configuration_update effort=high, got %+v", idx+1, m)
				}
			}
		}
		if cfgCount != 1 {
			t.Fatalf("turn %d: expected exactly 1 configuration_update item, got %d", idx+1, cfgCount)
		}
	}
}

func TestMicroCompactMessagesFoldsOldBulkyToolResultsPreservingRecent(t *testing.T) {
	bulky := "File: big.go (lines 1-300 of 300)\n" + strings.Repeat("func foo() { return }\n", 200)
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "read big.go"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "read"}}},
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: bulky}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "read"}}},
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: bulky}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
	}

	pruned, count, saved := MicroCompactMessages(msgs, 3, 1024)
	if count != 1 || saved <= 2000 {
		t.Fatalf("expected 1 old bulky tool result pruned with >2000 saved bytes, got count=%d saved=%d", count, saved)
	}
	if !strings.HasPrefix(pruned[2].TextContent(), "[pruned earlier read output") {
		t.Fatalf("expected old tool result stubbed, got: %s", pruned[2].TextContent())
	}
	// Recent tool result inside keepRecent=3 must remain untouched.
	if pruned[4].TextContent() != bulky {
		t.Fatalf("expected recent tool result to remain verbatim")
	}
	// Running again should be idempotent.
	_, count2, _ := MicroCompactMessages(pruned, 3, 1024)
	if count2 != 0 {
		t.Fatalf("expected idempotent second micro-compact, got count2=%d", count2)
	}
}

func TestBashSpillsTruncatedOutputToTempLogFile(t *testing.T) {
	ws := t.TempDir()
	reg := NewDefaultRegistry(false)
	_, handler, ok := reg.Get("bash")
	if !ok {
		t.Fatal("bash tool missing")
	}
	// Emit > 48KB of output so head+tail truncation triggers and spills full output to a temp log file.
	out := handler(context.Background(), ToolEnv{WorkspacePath: ws}, json.RawMessage(`{"command":"awk 'BEGIN{for(i=1;i<=1200;i++) printf \"LINE_%d_%040d\\n\", i, i}'"}`))
	if out.IsError {
		t.Fatalf("unexpected bash error: %s", out.Text())
	}
	txt := out.Text()
	if !strings.Contains(txt, "full output saved to ") {
		t.Fatalf("expected spilled temp log hint in truncated bash output, got:\n%s", txt)
	}
	re := regexp.MustCompile(`full output saved to ([^;\n]+)`)
	m := re.FindStringSubmatch(txt)
	if len(m) < 2 {
		t.Fatalf("could not parse spilled log path from: %s", txt)
	}
	logPath := strings.TrimSpace(m[1])
	defer os.Remove(logPath)
	raw, err := os.ReadFile(logPath)
	if err != nil {
		t.Fatalf("read spilled log %s: %v", logPath, err)
	}
	if !strings.Contains(string(raw), "LINE_600_") {
		t.Fatalf("expected middle line LINE_600_ to be preserved in spilled log file")
	}
}

func TestRunLoopHybridParallelismMaxTokensAndDoomLoopGuard(t *testing.T) {
	// 1. Hybrid parallelism: [slow_ro_1, slow_ro_2, mutate_1, slow_ro_3, slow_ro_4]
	reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
	var activeRO atomic.Int32
	var maxConcurrentRO atomic.Int32
	var order []string
	reg.Register(ToolDef{Name: "slow_ro", ReadOnly: true}, func(_ context.Context, _ ToolEnv, args json.RawMessage) ToolOutput {
		cur := activeRO.Add(1)
		for {
			prev := maxConcurrentRO.Load()
			if cur <= prev || maxConcurrentRO.CompareAndSwap(prev, cur) {
				break
			}
		}
		time.Sleep(30 * time.Millisecond)
		activeRO.Add(-1)
		return toolOK(string(args))
	})
	reg.Register(ToolDef{Name: "mutate", Mutating: true}, func(_ context.Context, _ ToolEnv, args json.RawMessage) ToolOutput {
		order = append(order, "mutate:"+string(args))
		return toolOK("mutated")
	})

	step := 0
	stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		step++
		switch step {
		case 1:
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{
						{Type: BlockToolCall, ID: "1", Name: "slow_ro", Arguments: json.RawMessage(`{"n":1}`)},
						{Type: BlockToolCall, ID: "2", Name: "slow_ro", Arguments: json.RawMessage(`{"n":2}`)},
						{Type: BlockToolCall, ID: "3", Name: "mutate", Arguments: json.RawMessage(`{"n":3}`)},
						{Type: BlockToolCall, ID: "4", Name: "slow_ro", Arguments: json.RawMessage(`{"n":4}`)},
						{Type: BlockToolCall, ID: "5", Name: "slow_ro", Arguments: json.RawMessage(`{"n":5}`)},
					},
				},
			}, nil
		case 2:
			// Simulate StopMaxTokens cutoff on first text answer.
			return &LLMResponse{
				StopReason: StopMaxTokens,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Part 1"}}},
			}, nil
		default:
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Part 2"}}},
			}, nil
		}
	}

	sess := &Session{ID: "ns-hybrid", ThreadID: "th-hybrid"}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:   stream,
		Registry: reg,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("hybrid loop error: %v", err)
	}
	if maxConcurrentRO.Load() < 2 {
		t.Fatalf("expected contiguous read-only runs to execute in parallel even with a mutating call in the batch, maxConcurrentRO=%d", maxConcurrentRO.Load())
	}
	if len(order) != 1 {
		t.Fatalf("expected mutate called once, got %v", order)
	}
	if res.ResponseText != "Part 1\nPart 2" {
		t.Fatalf("expected StopMaxTokens auto-continuation to join parts, got %q", res.ResponseText)
	}

	// 2. Doom-loop guard: repeated failing tool calls inject guard hint at 3 and abort at 6.
	failReg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
	failReg.Register(ToolDef{Name: "broken_edit", Mutating: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		return toolErr("old_text not found")
	})
	sawGuardHint := false
	failStream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		for _, m := range req.Messages {
			if m.Role == RoleUser && strings.Contains(m.TextContent(), "[Harness guard]") {
				sawGuardHint = true
			}
		}
		return &LLMResponse{
			StopReason: StopToolUse,
			Message: Message{
				Role: RoleAssistant,
				Content: []ContentBlock{{
					Type:      BlockToolCall,
					ID:        fmt.Sprintf("call_%d", len(req.Messages)),
					Name:      "broken_edit",
					Arguments: json.RawMessage(`{"path":"a.go","old_text":"nope"}`),
				}},
			},
		}, nil
	}
	_, doomErr := RunLoop(context.Background(), LoopConfig{
		Stream:   failStream,
		Registry: failReg,
	}, &Session{ID: "ns-doom", ThreadID: "th-doom"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "fix"}}}, nil, LoopCallbacks{})
	if doomErr == nil || !strings.Contains(doomErr.Error(), "repeated identical tool call") {
		t.Fatalf("expected doom-loop abort error, got: %v", doomErr)
	}
	if !sawGuardHint {
		t.Fatalf("expected [Harness guard] warning message to be injected before aborting")
	}
}

func TestEditClosestBlockHintIndentPreservationAndStaleDetection(t *testing.T) {
	ws := t.TempDir()
	filePath := filepath.Join(ws, "sample.go")
	initial := "package main\n\nfunc greet(name string) string {\n\tmsg := \"hello \" + name\n\treturn msg\n}\n"
	if err := os.WriteFile(filePath, []byte(initial), 0o644); err != nil {
		t.Fatal(err)
	}

	// 1. Closest block hint on failed search/replace includes hashline anchors.
	_, _, err := ApplySearchReplace(initial, "func greet(name string) {\n    msg := \"hi \" + name\n}", "x", false)
	if err == nil {
		t.Fatal("expected search/replace error for mismatched text")
	}
	if !strings.Contains(err.Error(), "Closest lines") || !strings.Contains(err.Error(), "| \tmsg := ") {
		t.Fatalf("expected closest block hashline hint, got: %v", err)
	}

	// 2. Hashline mismatch includes surrounding lines.
	_, hErr := ApplyHashlineEdits(initial, []HashlineEdit{{Op: "replace", Start: "4:0000", Content: "x"}})
	if hErr == nil || !strings.Contains(hErr.Error(), "current lines around 4:") {
		t.Fatalf("expected surrounding hashline context on mismatch, got: %v", hErr)
	}

	// 3. Indentation-preserving whitespace fallback.
	updated, n, err := ApplySearchReplace(initial, "msg := \"hello \" + name\nreturn msg", "msg := \"hi \" + name\nreturn msg", false)
	if err != nil || n != 1 {
		t.Fatalf("expected whitespace fallback match, err=%v n=%d", err, n)
	}
	if !strings.Contains(updated, "\tmsg := \"hi \" + name\n\treturn msg") {
		t.Fatalf("expected base tab indentation to be preserved, got:\n%s", updated)
	}

	// 4. Stale file detection via FileReadTracker.
	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, editFn, _ := reg.Get("edit")
	tracker := NewFileReadTracker()
	env := ToolEnv{WorkspacePath: ws, FileTracker: tracker}

	if out := readFn(context.Background(), env, json.RawMessage(`{"path":"sample.go"}`)); out.IsError {
		t.Fatalf("read failed: %s", out.Text())
	}
	// Simulate external modification (e.g. user or git checkout).
	modifiedExternally := strings.Replace(initial, "hello ", "bonjour ", 1)
	if err := os.WriteFile(filePath, []byte(modifiedExternally), 0o644); err != nil {
		t.Fatal(err)
	}
	// Old text the model remembers from before the external change no longer matches: the edit
	// fails and tells the model the file changed since its last read.
	staleOut := editFn(context.Background(), env, json.RawMessage(`{"path":"sample.go","old_text":"hello ","new_text":"salut "}`))
	if !staleOut.IsError || !strings.Contains(staleOut.Text(), "modified externally") {
		t.Fatalf("expected stale external-modification error, got: %+v", staleOut)
	}
	// Old text that matches the current content applies on top of the external change.
	okOut := editFn(context.Background(), env, json.RawMessage(`{"path":"sample.go","old_text":"bonjour ","new_text":"salut "}`))
	if okOut.IsError || !strings.Contains(okOut.Text(), "changed on disk since your last read") {
		t.Fatalf("expected edit on current content to succeed with a note, got: %s", okOut.Text())
	}
	// Re-reading refreshes the tracker; later edits carry no stale note.
	if out := readFn(context.Background(), env, json.RawMessage(`{"path":"sample.go"}`)); out.IsError {
		t.Fatalf("re-read failed: %s", out.Text())
	}
	again := editFn(context.Background(), env, json.RawMessage(`{"path":"sample.go","old_text":"salut ","new_text":"hola "}`))
	if again.IsError || strings.Contains(again.Text(), "changed on disk") {
		t.Fatalf("expected clean edit after re-read, got: %s", again.Text())
	}
}

func TestStepContextTokensAvoidsDoubleCountingOpenAICachedTokens(t *testing.T) {
	// Anthropic: input_tokens excludes cache_read & cache_write.
	claudeCtx := stepContextTokens(model.ProviderClaude, "", Usage{
		InputTokens:      4,
		CacheReadTokens:  10539,
		CacheWriteTokens: 333,
		OutputTokens:     50,
	})
	if claudeCtx != 10926 {
		t.Fatalf("expected Claude context 10926, got %d", claudeCtx)
	}

	// DeepSeek / Codex: input_tokens already includes cached_tokens.
	dsCtx := stepContextTokens(model.ProviderDeepSeek, "", Usage{
		InputTokens:     6951,
		CacheReadTokens: 6656,
		OutputTokens:    23,
	})
	if dsCtx != 6974 {
		t.Fatalf("expected DeepSeek context 6974 (no double-count), got %d", dsCtx)
	}
	codexCtx := stepContextTokens(model.ProviderCodex, "", Usage{
		InputTokens:     5445,
		CacheReadTokens: 1792,
		OutputTokens:    8,
	})
	if codexCtx != 5453 {
		t.Fatalf("expected Codex context 5453 (no double-count), got %d", codexCtx)
	}
}

func TestCompactionClearsDynamicContextAndTrackerForgetsDeletedMovedPaths(t *testing.T) {
	// 1. CompactMessages must clear DynamicContext on the summarization call.
	var seenDynamic string
	msgs := make([]Message, 10)
	for i := range msgs {
		if i%2 == 0 {
			msgs[i] = Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("user %d", i)}}}
		} else {
			msgs[i] = Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("asst %d", i)}}}
		}
	}
	_, summary, err := CompactMessages(context.Background(), func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		seenDynamic = req.DynamicContext
		return &LLMResponse{Message: Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "summary"}}}}, nil
	}, LLMRequest{DynamicContext: "Runtime state:\n- Active checklist: foo"}, msgs, 4)
	if err != nil || summary != "summary" {
		t.Fatalf("compaction failed: err=%v summary=%q", err, summary)
	}
	if seenDynamic != "" {
		t.Fatalf("expected DynamicContext cleared on compaction call, got %q", seenDynamic)
	}

	// 2. FileReadTracker forgets deleted/moved paths so recreating them doesn't false-trigger stale.
	ws := t.TempDir()
	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, delFn, _ := reg.Get("delete_file")
	_, editFn, _ := reg.Get("edit")
	tracker := NewFileReadTracker()
	env := ToolEnv{WorkspacePath: ws, FileTracker: tracker}

	p := filepath.Join(ws, "tmp.txt")
	_ = os.WriteFile(p, []byte("v1\n"), 0o644)
	_ = readFn(context.Background(), env, json.RawMessage(`{"path":"tmp.txt"}`))
	if out := delFn(context.Background(), env, json.RawMessage(`{"path":"tmp.txt"}`)); out.IsError {
		t.Fatalf("delete_file failed: %s", out.Text())
	}
	// External recreation at the same path after deletion should not trip stale detection.
	_ = os.WriteFile(p, []byte("v2\n"), 0o644)
	if out := editFn(context.Background(), env, json.RawMessage(`{"path":"tmp.txt","old_text":"v2","new_text":"v3"}`)); out.IsError {
		t.Fatalf("expected edit on recreated file after delete_file to succeed, got: %s", out.Text())
	}
}

func TestAnthropicAdaptiveThinkingKeepsEffortChangeCacheStable(t *testing.T) {
	var seen []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		seen = append(seen, body)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_a\",\"model\":\"claude-sonnet-5-5\",\"usage\":{\"input_tokens\":50}}}\n\n")
		fmt.Fprint(w, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
		fmt.Fprint(w, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"ok\"}}\n\n")
		fmt.Fprint(w, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n")
		fmt.Fprint(w, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}))
	defer srv.Close()

	client := NewProviderClient()
	for _, tc := range []struct {
		model  string
		effort model.ReasoningEffort
		custom string
	}{
		{"claude-sonnet-5-5", model.EffortMedium, ""},
		{"claude-sonnet-5-5", model.EffortHigh, ""},
		{"claude-sonnet-4-5", model.EffortHigh, ""},
		{"claude-sonnet-5-5", model.EffortHigh, "my-custom"},
	} {
		req := LLMRequest{
			Provider:         model.ProviderClaude,
			WireModel:        tc.model,
			CustomProviderID: tc.custom,
			CustomProtocol:   model.ProtocolAnthropic,
			BaseURL: srv.URL, APIKey: "test-key",
			SystemPrompt:     "Static system.",
			ReasoningEffort:  tc.effort,
			Messages:         []Message{{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "hi"}}}},
		}
		if tc.custom != "" {
			req.Provider = model.Provider("custom:" + tc.custom)
		}
		if _, err := client.StreamCompletion(context.Background(), req, StreamCallbacks{}); err != nil {
			t.Fatalf("stream error for %+v: %v", tc, err)
		}
	}

	if len(seen) != 4 {
		t.Fatalf("expected 4 requests, got %d", len(seen))
	}
	// Modern official Claude: adaptive thinking (no budget_tokens) + constant max_tokens across effort changes.
	for i, wantEffort := range []string{"medium", "high"} {
		th, _ := seen[i]["thinking"].(map[string]any)
		if th["type"] != "adaptive" {
			t.Fatalf("req %d: expected thinking.type=adaptive, got %+v", i, th)
		}
		if _, hasBudget := th["budget_tokens"]; hasBudget {
			t.Fatalf("req %d: adaptive thinking must not set budget_tokens, got %+v", i, th)
		}
		oc, _ := seen[i]["output_config"].(map[string]any)
		if oc["effort"] != wantEffort {
			t.Fatalf("req %d: expected output_config.effort=%q, got %+v", i, wantEffort, oc)
		}
	}
	if seen[0]["max_tokens"] != seen[1]["max_tokens"] {
		t.Fatalf("expected max_tokens unchanged across adaptive effort switch: %v vs %v", seen[0]["max_tokens"], seen[1]["max_tokens"])
	}
	// Legacy 4.5 and custom provider fall back to enabled + budget_tokens.
	for _, idx := range []int{2, 3} {
		th, _ := seen[idx]["thinking"].(map[string]any)
		if th["type"] != "enabled" || th["budget_tokens"] == nil {
			t.Fatalf("req %d: expected legacy enabled+budget_tokens fallback, got %+v", idx, th)
		}
	}
}

func TestOrchestratorWorkerEffortLivesInDynamicContext(t *testing.T) {
	ws := t.TempDir()
	static1, dyn1 := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath:      ws,
		IsOrchestrator:     true,
		WorkerDefaultModel: "claude/claude-sonnet-5-5",
		WorkerEffort:       "medium",
	})
	static2, dyn2 := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath:      ws,
		IsOrchestrator:     true,
		WorkerDefaultModel: "codex/gpt-6.2-sol",
		WorkerEffort:       "high",
	})
	if static1 != static2 {
		t.Fatalf("expected static prefix identical when WorkerEffort/WorkerDefaultModel change")
	}
	if strings.Contains(static1, "Default worker") {
		t.Fatalf("worker config leaked into static prefix:\n%s", static1)
	}
	if !strings.Contains(dyn1, "medium") || !strings.Contains(dyn2, "high") {
		t.Fatalf("expected WorkerEffort in dynamic context, got dyn1=%q dyn2=%q", dyn1, dyn2)
	}
}
