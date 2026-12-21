package agent

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestSubagentToolSchemaHasParallelSafeAndCanonicalModelDocs(t *testing.T) {
	reg := NewDefaultRegistry(true)
	def, _, ok := reg.Get("subagent")
	if !ok {
		t.Fatal("subagent tool missing from default registry")
	}
	props, _ := def.Parameters["properties"].(map[string]any)
	if props == nil {
		t.Fatalf("missing properties map in subagent schema: %+v", def.Parameters)
	}
	ps, _ := props["parallel_safe"].(map[string]any)
	if ps == nil || ps["type"] != "boolean" {
		t.Fatalf("expected boolean parallel_safe property in subagent schema, got %+v", ps)
	}
	modelProp, _ := props["model"].(map[string]any)
	modelDesc, _ := modelProp["description"].(string)
	for _, want := range []string{"claude/claude-opus-5-5", "codex/gpt-6.2-sol", "agy/gemini-4-neon-high"} {
		if !strings.Contains(modelDesc, want) {
			t.Fatalf("expected subagent model description to include %q, got %q", want, modelDesc)
		}
	}
	if strings.Contains(def.Description, "list_worker_models") || strings.Contains(modelDesc, "list_worker_models") {
		t.Fatalf("native subagent tool must not instruct agents to call non-existent list_worker_models")
	}
	wsProp, _ := props["workspace_path"].(map[string]any)
	wsDesc, _ := wsProp["description"].(string)
	if !strings.Contains(strings.ToLower(wsDesc), "worktree") {
		t.Fatalf("expected workspace_path description to mention git worktrees, got %q", wsDesc)
	}
}

func TestParallelWritableSubagentsParallelSafeAndDistinctWorkspaces(t *testing.T) {
	ws := t.TempDir()

	t.Run("parallel_safe_runs_concurrently_and_not_counted_as_readonly", func(t *testing.T) {
		var active atomic.Int32
		var maxConcurrent atomic.Int32
		bothStarted := make(chan struct{})
		var startedCount atomic.Int32

		env := ToolEnv{
			WorkspacePath: ws,
			RunSubagent: func(_ context.Context, req SubagentRequest) (string, error) {
				cur := active.Add(1)
				for {
					prev := maxConcurrent.Load()
					if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
						break
					}
				}
				if startedCount.Add(1) == 2 {
					close(bothStarted)
				}
				select {
				case <-bothStarted:
				case <-time.After(300 * time.Millisecond):
				}
				active.Add(-1)
				return "done:" + req.Role, nil
			},
		}

		step := 0
		stream := func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			step++
			if step == 1 {
				return &LLMResponse{
					StopReason: StopToolUse,
					Message: Message{
						Role: RoleAssistant,
						Content: []ContentBlock{
							{Type: BlockToolCall, ID: "s1", Name: "subagent", Arguments: json.RawMessage(`{"role":"W1","task":"edit a","parallel_safe":true}`)},
							{Type: BlockToolCall, ID: "s2", Name: "subagent", Arguments: json.RawMessage(`{"role":"W2","task":"edit b","parallel_safe":true}`)},
						},
					},
				}, nil
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "all done"}}},
			}, nil
		}

		res, err := RunLoop(context.Background(), LoopConfig{
			Stream:     stream,
			Registry:   NewDefaultRegistry(true),
			ToolEnv:    env,
			AccessMode: model.AccessFullAccess,
		}, &Session{ID: "sub-ps", ThreadID: "th-ps"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if maxConcurrent.Load() < 2 {
			t.Fatalf("expected parallel_safe subagents to overlap, maxConcurrent=%d", maxConcurrent.Load())
		}
		if res.ToolSteps != 2 || res.ReadOnlyToolSteps != 0 {
			t.Fatalf("writable parallel_safe subagents must not be counted as ReadOnlyToolSteps: ToolSteps=%d ReadOnlyToolSteps=%d", res.ToolSteps, res.ReadOnlyToolSteps)
		}
	})

	t.Run("distinct_workspace_paths_run_in_parallel", func(t *testing.T) {
		var active atomic.Int32
		var maxConcurrent atomic.Int32
		bothStarted := make(chan struct{})
		var startedCount atomic.Int32

		env := ToolEnv{
			WorkspacePath: ws,
			RunSubagent: func(_ context.Context, req SubagentRequest) (string, error) {
				cur := active.Add(1)
				for {
					prev := maxConcurrent.Load()
					if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
						break
					}
				}
				if startedCount.Add(1) == 2 {
					close(bothStarted)
				}
				select {
				case <-bothStarted:
				case <-time.After(300 * time.Millisecond):
				}
				active.Add(-1)
				return "ws:" + req.WorkspacePath, nil
			},
		}

		results, _, _, _ := executeToolBatch(context.Background(), LoopConfig{
			Registry: NewDefaultRegistry(true),
			ToolEnv:  env,
		}, model.AccessFullAccess, []ContentBlock{
			{Type: BlockToolCall, ID: "w1", Name: "subagent", Arguments: json.RawMessage(`{"role":"A","task":"work A","workspace_path":"wt-a"}`)},
			{Type: BlockToolCall, ID: "w2", Name: "subagent", Arguments: json.RawMessage(`{"role":"B","task":"work B","workspace_path":"wt-b"}`)},
		}, nil, LoopCallbacks{})
		if maxConcurrent.Load() < 2 {
			t.Fatalf("expected distinct workspace_path subagents to run in parallel, maxConcurrent=%d", maxConcurrent.Load())
		}
		if results[0].TextContent() != "ws:wt-a" || results[1].TextContent() != "ws:wt-b" {
			t.Fatalf("unexpected ordered results: %q, %q", results[0].TextContent(), results[1].TextContent())
		}
	})

	t.Run("same_workspace_path_remains_serialized", func(t *testing.T) {
		var active atomic.Int32
		var maxConcurrent atomic.Int32

		env := ToolEnv{
			WorkspacePath: ws,
			RunSubagent: func(_ context.Context, req SubagentRequest) (string, error) {
				cur := active.Add(1)
				for {
					prev := maxConcurrent.Load()
					if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
						break
					}
				}
				time.Sleep(25 * time.Millisecond)
				active.Add(-1)
				return "ok:" + req.Role, nil
			},
		}

		// Both target the same normalized workspace path ("wt-a" vs "./wt-a").
		executeToolBatch(context.Background(), LoopConfig{
			Registry: NewDefaultRegistry(true),
			ToolEnv:  env,
		}, model.AccessFullAccess, []ContentBlock{
			{Type: BlockToolCall, ID: "s1", Name: "subagent", Arguments: json.RawMessage(`{"role":"A","task":"a","workspace_path":"wt-a"}`)},
			{Type: BlockToolCall, ID: "s2", Name: "subagent", Arguments: json.RawMessage(`{"role":"B","task":"b","workspace_path":"./wt-a"}`)},
		}, nil, LoopCallbacks{})
		if maxConcurrent.Load() != 1 {
			t.Fatalf("expected overlapping workspace_path subagents to serialize, maxConcurrent=%d", maxConcurrent.Load())
		}
	})
}

func TestParallelSubagentConcurrencyBoundedToFour(t *testing.T) {
	var active atomic.Int32
	var maxConcurrent atomic.Int32

	env := ToolEnv{
		WorkspacePath: t.TempDir(),
		RunSubagent: func(_ context.Context, req SubagentRequest) (string, error) {
			cur := active.Add(1)
			for {
				prev := maxConcurrent.Load()
				if cur <= prev || maxConcurrent.CompareAndSwap(prev, cur) {
					break
				}
			}
			time.Sleep(40 * time.Millisecond)
			active.Add(-1)
			return "done:" + req.Role, nil
		},
	}

	calls := make([]ContentBlock, 7)
	for i := range calls {
		raw, _ := json.Marshal(map[string]any{
			"role":          "W" + string(rune('1'+i)),
			"task":          "parallel task",
			"parallel_safe": true,
		})
		calls[i] = ContentBlock{Type: BlockToolCall, ID: "sub-" + string(rune('1'+i)), Name: "subagent", Arguments: raw}
	}

	results, _, _, _ := executeToolBatch(context.Background(), LoopConfig{
		Registry: NewDefaultRegistry(true),
		ToolEnv:  env,
	}, model.AccessFullAccess, calls, nil, LoopCallbacks{})

	if maxConcurrent.Load() < 2 {
		t.Fatalf("expected concurrent execution across workers, maxConcurrent=%d", maxConcurrent.Load())
	}
	if maxConcurrent.Load() > maxParallelSubagents {
		t.Fatalf("expected concurrency bounded to %d, got %d", maxParallelSubagents, maxConcurrent.Load())
	}
	for i, r := range results {
		want := "done:W" + string(rune('1'+i))
		if r.IsError || r.TextContent() != want {
			t.Fatalf("result[%d] = (err=%v, %q), want %q", i, r.IsError, r.TextContent(), want)
		}
	}
}

func TestParallelSubagentPerWorkerTimeoutAndPartialResultPreservation(t *testing.T) {
	origTimeout := defaultSubagentTimeout
	defaultSubagentTimeout = 90 * time.Millisecond
	t.Cleanup(func() { defaultSubagentTimeout = origTimeout })

	parentCtx := context.Background()
	env := ToolEnv{
		WorkspacePath: t.TempDir(),
		RunSubagent: func(ctx context.Context, req SubagentRequest) (string, error) {
			switch req.Role {
			case "FastOK":
				time.Sleep(10 * time.Millisecond)
				return "fast-result", nil
			case "TimedOut":
				<-ctx.Done()
				return "", ctx.Err()
			case "ExplicitFail":
				time.Sleep(15 * time.Millisecond)
				return "", errors.New("worker boom")
			case "SlowOK":
				time.Sleep(30 * time.Millisecond)
				return "slow-ok-result", nil
			default:
				return "other", nil
			}
		},
	}

	calls := []ContentBlock{
		{Type: BlockToolCall, ID: "c1", Name: "subagent", Arguments: json.RawMessage(`{"role":"FastOK","task":"t1","parallel_safe":true}`)},
		{Type: BlockToolCall, ID: "c2", Name: "subagent", Arguments: json.RawMessage(`{"role":"TimedOut","task":"t2","parallel_safe":true}`)},
		{Type: BlockToolCall, ID: "c3", Name: "subagent", Arguments: json.RawMessage(`{"role":"ExplicitFail","task":"t3","parallel_safe":true}`)},
		{Type: BlockToolCall, ID: "c4", Name: "subagent", Arguments: json.RawMessage(`{"role":"SlowOK","task":"t4","parallel_safe":true}`)},
	}

	results, _, _, _ := executeToolBatch(parentCtx, LoopConfig{
		Registry: NewDefaultRegistry(true),
		ToolEnv:  env,
	}, model.AccessFullAccess, calls, nil, LoopCallbacks{})

	if parentCtx.Err() != nil {
		t.Fatalf("parent context must remain uncancelled, got %v", parentCtx.Err())
	}
	if results[0].IsError || results[0].TextContent() != "fast-result" {
		t.Fatalf("expected FastOK preserved, got err=%v text=%q", results[0].IsError, results[0].TextContent())
	}
	if !results[1].IsError || !strings.Contains(results[1].TextContent(), "deadline exceeded") {
		t.Fatalf("expected TimedOut worker to fail with deadline exceeded, got err=%v text=%q", results[1].IsError, results[1].TextContent())
	}
	if !results[2].IsError || !strings.Contains(results[2].TextContent(), "worker boom") {
		t.Fatalf("expected ExplicitFail worker error, got err=%v text=%q", results[2].IsError, results[2].TextContent())
	}
	if results[3].IsError || results[3].TextContent() != "slow-ok-result" {
		t.Fatalf("expected SlowOK preserved despite sibling timeout/error, got err=%v text=%q", results[3].IsError, results[3].TextContent())
	}
}

func TestToolOutputGlobal32KBCapSpillsUTF8SafeAndPreservesImages(t *testing.T) {
	t.Run("under_cap_unchanged", func(t *testing.T) {
		small := strings.Repeat("a", 1024)
		msg := toolOutputToMessage(ContentBlock{ID: "t1", Name: "read"}, toolOK(small))
		if msg.TextContent() != small {
			t.Fatalf("expected small output unchanged")
		}
	})

	t.Run("over_cap_spills_0600_utf8_safe_and_keeps_image", func(t *testing.T) {
		part1 := "HEAD_MARKER\n" + strings.Repeat("한글출력테스트-0123456789\n", 1500)
		part2 := strings.Repeat("MIDDLE_ROW_데이터\n", 1000) + "TAIL_MARKER_END"
		fullExpected := part1 + "\n" + part2
		if len(fullExpected) <= maxInlineToolOutputBytes {
			t.Fatalf("fixture too small: %d", len(fullExpected))
		}

		out := ToolOutput{
			Blocks: []ContentBlock{
				{Type: BlockText, Text: part1},
				{Type: BlockImage, MimeType: "image/png", Data: "iVBORw0KGgo="},
				{Type: BlockText, Text: part2},
			},
		}
		msg := toolOutputToMessage(ContentBlock{ID: "t2", Name: "custom_big"}, out)
		if len(msg.Content) != 2 {
			t.Fatalf("expected 1 capped text block + 1 preserved image block, got %d blocks", len(msg.Content))
		}
		if msg.Content[1].Type != BlockImage || msg.Content[1].Data != "iVBORw0KGgo=" {
			t.Fatalf("expected image block preserved, got %+v", msg.Content[1])
		}
		capped := msg.Content[0].Text
		if len(capped) > maxInlineToolOutputBytes {
			t.Fatalf("expected capped inline text <= %d bytes, got %d", maxInlineToolOutputBytes, len(capped))
		}
		if !utf8.ValidString(capped) {
			t.Fatalf("capped text split a multibyte UTF-8 rune")
		}
		if !strings.HasPrefix(capped, "HEAD_MARKER\n") || !strings.Contains(capped, "TAIL_MARKER_END") {
			t.Fatalf("expected head and tail preserved in capped text")
		}
		re := regexp.MustCompile(`full output saved to ([^;\n]+); inspect with read/grep`)
		m := re.FindStringSubmatch(capped)
		if len(m) < 2 {
			t.Fatalf("expected spill notice in capped text, got tail: %q", capped[max(0, len(capped)-240):])
		}
		spilledPath := strings.TrimSpace(m[1])
		t.Cleanup(func() { _ = os.Remove(spilledPath) })

		info, err := os.Stat(spilledPath)
		if err != nil {
			t.Fatalf("stat spilled file: %v", err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Fatalf("expected 0600 permissions on spilled temp file, got %o", perm)
		}
		raw, err := os.ReadFile(spilledPath)
		if err != nil {
			t.Fatalf("read spilled file: %v", err)
		}
		if string(raw) != fullExpected {
			t.Fatalf("spilled content mismatch: got %d bytes, want %d bytes", len(raw), len(fullExpected))
		}
	})

	t.Run("already_spilled_near_cap_not_double_spilled", func(t *testing.T) {
		already := strings.Repeat("x", maxInlineToolOutputBytes+100) + "\n[full output saved to /tmp/existing.log; use read or grep to inspect truncated sections]"
		msg := toolOutputToMessage(ContentBlock{ID: "t3", Name: "bash"}, toolOK(already))
		if msg.TextContent() != already {
			t.Fatalf("expected already-spilled text near cap not to be double-spilled")
		}
	})
}

func TestDoomLoopGuardExemptsRunningBashStatusBlockingPolls(t *testing.T) {
	t.Run("running_wait_seconds_positive_exempt", func(t *testing.T) {
		reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
		var polls atomic.Int32
		reg.Register(ToolDef{Name: "bash_status", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			n := polls.Add(1)
			if n <= 8 {
				return toolOK("Job bg-1: running (elapsed 30.0s)\nCommand: go test ./...")
			}
			return toolOK("Job bg-1: exited (code 0) (elapsed 270.0s)\nCommand: go test ./...\n\n[stdout]\nPASS")
		})

		var step atomic.Int32
		stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			for _, m := range req.Messages {
				if m.Role == RoleUser && strings.Contains(m.TextContent(), "[Harness guard]") {
					t.Errorf("blocking bash_status poll must not inject doom-loop guard warning")
				}
			}
			n := step.Add(1)
			if n <= 9 {
				return &LLMResponse{
					StopReason: StopToolUse,
					Message: Message{
						Role: RoleAssistant,
						Content: []ContentBlock{{
							Type:      BlockToolCall,
							ID:        "poll-" + string(rune('0'+n)),
							Name:      "bash_status",
							Arguments: json.RawMessage(`{"job_id":"bg-1","wait_seconds":30}`),
						}},
					},
				}, nil
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "tests passed"}}},
			}, nil
		}

		res, err := RunLoop(context.Background(), LoopConfig{
			Stream:   stream,
			Registry: reg,
		}, &Session{ID: "poll-ok", ThreadID: "th-poll-ok"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "wait for tests"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("expected running bash_status polls to succeed without doom-loop abort, got: %v", err)
		}
		if res.ResponseText != "tests passed" || polls.Load() != 9 {
			t.Fatalf("unexpected result=%q polls=%d", res.ResponseText, polls.Load())
		}
	})

	for _, tc := range []struct {
		name   string
		args   string
		output ToolOutput
	}{
		{
			name:   "zero_wait_busy_spin_still_aborts",
			args:   `{"job_id":"bg-1","wait_seconds":0}`,
			output: toolOK("Job bg-1: running (elapsed 1.0s)\nCommand: sleep 60"),
		},
		{
			name:   "already_exited_job_still_aborts",
			args:   `{"job_id":"bg-1","wait_seconds":30}`,
			output: toolOK("Job bg-1: exited (code 0) (elapsed 5.0s)\nCommand: echo running"),
		},
		{
			name:   "error_result_still_aborts",
			args:   `{"job_id":"bg-missing","wait_seconds":30}`,
			output: toolErr("unknown background job"),
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
			reg.Register(ToolDef{Name: "bash_status", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
				return tc.output
			})
			var n atomic.Int32
			stream := func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				i := n.Add(1)
				return &LLMResponse{
					StopReason: StopToolUse,
					Message: Message{
						Role: RoleAssistant,
						Content: []ContentBlock{{
							Type:      BlockToolCall,
							ID:        "p-" + string(rune('a'+i)),
							Name:      "bash_status",
							Arguments: json.RawMessage(tc.args),
						}},
					},
				}, nil
			}
			_, err := RunLoop(context.Background(), LoopConfig{
				Stream:   stream,
				Registry: reg,
			}, &Session{ID: "poll-abort", ThreadID: "th-poll-abort"}, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "poll"}}}, nil, LoopCallbacks{})
			if err == nil || !strings.Contains(err.Error(), "repeated identical tool call") {
				t.Fatalf("expected doom-loop abort for %s, got: %v", tc.name, err)
			}
		})
	}
}

func TestParallelEditWriteDistinctPathsAndSamePathSerialization(t *testing.T) {
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "a.txt"), []byte("a0\n"), 0o644)
	_ = os.WriteFile(filepath.Join(ws, "b.txt"), []byte("b0\n"), 0o644)
	_ = os.MkdirAll(filepath.Join(ws, "sub"), 0o755)

	makeTimedEditWriteRegistry := func(active, maxConc *atomic.Int32, barrier chan struct{}, needCount int32) *ToolRegistry {
		var started atomic.Int32
		reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
		runTimed := func(name string) ToolHandler {
			return func(_ context.Context, _ ToolEnv, args json.RawMessage) ToolOutput {
				cur := active.Add(1)
				for {
					prev := maxConc.Load()
					if cur <= prev || maxConc.CompareAndSwap(prev, cur) {
						break
					}
				}
				if barrier != nil && started.Add(1) == needCount {
					close(barrier)
				}
				if barrier != nil {
					select {
					case <-barrier:
					case <-time.After(250 * time.Millisecond):
					}
				} else {
					time.Sleep(25 * time.Millisecond)
				}
				active.Add(-1)
				return toolOK(name + ":" + string(args))
			}
		}
		reg.Register(ToolDef{Name: "edit", Mutating: true, Kind: model.ToolKindEdit}, runTimed("edit"))
		reg.Register(ToolDef{Name: "write", Mutating: true, Kind: model.ToolKindEdit}, runTimed("write"))
		reg.Register(ToolDef{Name: "read", ReadOnly: true, Kind: model.ToolKindRead}, runTimed("read"))
		reg.Register(ToolDef{Name: "grep", ReadOnly: true, Kind: model.ToolKindSearch}, runTimed("grep"))
		return reg
	}

	t.Run("distinct_paths_run_in_parallel_under_full_access", func(t *testing.T) {
		var active, maxConc atomic.Int32
		barrier := make(chan struct{})
		reg := makeTimedEditWriteRegistry(&active, &maxConc, barrier, 3)

		executeToolBatch(context.Background(), LoopConfig{
			Registry: reg,
			ToolEnv:  ToolEnv{WorkspacePath: ws},
		}, model.AccessFullAccess, []ContentBlock{
			{Type: BlockToolCall, ID: "e1", Name: "edit", Arguments: json.RawMessage(`{"path":"a.txt"}`)},
			{Type: BlockToolCall, ID: "e2", Name: "edit", Arguments: json.RawMessage(`{"path":"b.txt"}`)},
			{Type: BlockToolCall, ID: "w1", Name: "write", Arguments: json.RawMessage(`{"path":"c.txt","content":"hi"}`)},
		}, nil, LoopCallbacks{
			// Even with an OnBeforeTool hook (e.g. PreToolUse hooks in NativeAdapter), FullAccess runs parallel edits.
			OnBeforeTool: func(_ context.Context, _ ContentBlock, _ ToolDef, _ model.AccessMode) BeforeToolDecision {
				return BeforeToolDecision{Allowed: true}
			},
		})
		if maxConc.Load() < 2 {
			t.Fatalf("expected distinct-path edit/write batch to execute in parallel under FullAccess, maxConc=%d", maxConc.Load())
		}
	})

	t.Run("same_normalized_path_stays_serialized", func(t *testing.T) {
		var active, maxConc atomic.Int32
		reg := makeTimedEditWriteRegistry(&active, &maxConc, nil, 0)

		executeToolBatch(context.Background(), LoopConfig{
			Registry: reg,
			ToolEnv:  ToolEnv{WorkspacePath: ws},
		}, model.AccessFullAccess, []ContentBlock{
			{Type: BlockToolCall, ID: "e1", Name: "edit", Arguments: json.RawMessage(`{"path":"a.txt"}`)},
			{Type: BlockToolCall, ID: "e2", Name: "edit", Arguments: json.RawMessage(`{"path":"sub/../a.txt"}`)},
		}, nil, LoopCallbacks{})
		if maxConc.Load() != 1 {
			t.Fatalf("expected overlapping normalized file paths to serialize, maxConc=%d", maxConc.Load())
		}
	})

	t.Run("default_permissions_with_approval_hook_stays_serialized", func(t *testing.T) {
		var active, maxConc atomic.Int32
		reg := makeTimedEditWriteRegistry(&active, &maxConc, nil, 0)

		executeToolBatch(context.Background(), LoopConfig{
			Registry: reg,
			ToolEnv:  ToolEnv{WorkspacePath: ws},
		}, model.AccessDefaultPermissions, []ContentBlock{
			{Type: BlockToolCall, ID: "e1", Name: "edit", Arguments: json.RawMessage(`{"path":"a.txt"}`)},
			{Type: BlockToolCall, ID: "e2", Name: "edit", Arguments: json.RawMessage(`{"path":"b.txt"}`)},
		}, nil, LoopCallbacks{
			OnBeforeTool: func(_ context.Context, _ ContentBlock, _ ToolDef, _ model.AccessMode) BeforeToolDecision {
				return BeforeToolDecision{Allowed: true}
			},
		})
		if maxConc.Load() != 1 {
			t.Fatalf("expected edits in default_permissions with approval hook to serialize, maxConc=%d", maxConc.Load())
		}
	})

	t.Run("streaming_preexec_parallelizes_distinct_edits_and_barriers_conflicts", func(t *testing.T) {
		var mu sync.Mutex
		started := map[string]bool{}
		bothCh := make(chan struct{})
		var editCount atomic.Int32

		reg := &ToolRegistry{defs: map[string]ToolDef{}, handlers: map[string]ToolHandler{}}
		reg.Register(ToolDef{Name: "edit", Mutating: true, Kind: model.ToolKindEdit}, func(_ context.Context, env ToolEnv, _ json.RawMessage) ToolOutput {
			mu.Lock()
			started[env.ToolCallID] = true
			mu.Unlock()
			if editCount.Add(1) == 2 {
				close(bothCh)
			}
			time.Sleep(15 * time.Millisecond)
			return toolOK("edited:" + env.ToolCallID)
		})
		reg.Register(ToolDef{Name: "read", ReadOnly: true, Kind: model.ToolKindRead}, func(_ context.Context, env ToolEnv, _ json.RawMessage) ToolOutput {
			mu.Lock()
			started[env.ToolCallID] = true
			mu.Unlock()
			return toolOK("read:" + env.ToolCallID)
		})

		pe := newStreamingToolExecutor(context.Background(), LoopConfig{
			Registry: reg,
			ToolEnv:  ToolEnv{WorkspacePath: ws},
		}, model.AccessFullAccess, nil, LoopCallbacks{})
		defer pe.Abort()

		// Two distinct-path edits both pre-execute during streaming.
		pe.Submit(ContentBlock{Type: BlockToolCall, ID: "ed-a", Name: "edit", Arguments: json.RawMessage(`{"path":"a.txt"}`)})
		pe.Submit(ContentBlock{Type: BlockToolCall, ID: "ed-b", Name: "edit", Arguments: json.RawMessage(`{"path":"b.txt"}`)})
		// Conflicting edit on same normalized path hits barrier and must NOT pre-execute.
		pe.Submit(ContentBlock{Type: BlockToolCall, ID: "ed-a2", Name: "edit", Arguments: json.RawMessage(`{"path":"./sub/../a.txt"}`)})
		// Subsequent read after barrier also must NOT pre-execute.
		pe.Submit(ContentBlock{Type: BlockToolCall, ID: "rd-after", Name: "read", Arguments: json.RawMessage(`{"path":"b.txt"}`)})

		select {
		case <-bothCh:
		case <-time.After(1 * time.Second):
			t.Fatal("timed out waiting for distinct streaming edits to pre-execute")
		}
		if !pe.HasMutating() {
			t.Fatal("expected HasMutating() == true after speculative edit")
		}
		if pe.Take(ContentBlock{Type: BlockToolCall, ID: "ed-a2", Name: "edit", Arguments: json.RawMessage(`{"path":"./sub/../a.txt"}`)}) != nil {
			t.Fatal("conflicting same-path edit must not have been pre-executed")
		}
		if pe.Take(ContentBlock{Type: BlockToolCall, ID: "rd-after", Name: "read", Arguments: json.RawMessage(`{"path":"b.txt"}`)}) != nil {
			t.Fatal("read after barrier must not have been pre-executed")
		}
		if pe.Take(ContentBlock{Type: BlockToolCall, ID: "ed-a", Name: "edit", Arguments: json.RawMessage(`{"path":"a.txt"}`)}) == nil ||
			pe.Take(ContentBlock{Type: BlockToolCall, ID: "ed-b", Name: "edit", Arguments: json.RawMessage(`{"path":"b.txt"}`)}) == nil {
			t.Fatal("expected both distinct edits to be pre-executed and claimable via Take")
		}
	})
}

func TestSystemPromptBatchingHintAndCurrentThreadID(t *testing.T) {
	static1, dyn1 := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: t.TempDir(),
		ThreadID:      "th-wave3-abc",
		AccessMode:    model.AccessFullAccess,
	})
	_, dyn2 := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: t.TempDir(),
		ThreadID:      "",
		AccessMode:    model.AccessFullAccess,
	})
	if !strings.Contains(static1, "independent file edits run in parallel") {
		t.Fatalf("expected strengthened parallel edit batching hint in static prompt")
	}
	if strings.Contains(static1, "th-wave3-abc") {
		t.Fatalf("ThreadID must live in dynamic context, not static prompt")
	}
	if !strings.Contains(dyn1, "- Current thread ID: th-wave3-abc\n") {
		t.Fatalf("expected Current thread ID in dynamic context, got:\n%s", dyn1)
	}
	if strings.Contains(dyn2, "Current thread ID:") {
		t.Fatalf("expected Current thread ID omitted when empty, got:\n%s", dyn2)
	}
	// Static prompt must remain byte-identical when only ThreadID changes.
	ws := t.TempDir()
	sA, _ := BuildSystemPromptParts(SystemPromptOptions{WorkspacePath: ws, ThreadID: "th-1"})
	sB, _ := BuildSystemPromptParts(SystemPromptOptions{WorkspacePath: ws, ThreadID: "th-2"})
	if sA != sB {
		t.Fatalf("expected static prompt identical across different ThreadID values")
	}
}
