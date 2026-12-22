package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestStreamingToolPreExecOverlapsWithAnthropicSSE(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	toolStarted := make(chan struct{})
	var eventsMu sync.Mutex
	var events []string
	recordEvent := func(ev string) {
		eventsMu.Lock()
		events = append(events, ev)
		eventsMu.Unlock()
	}

	reg.Register(ToolDef{Name: "read_a", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		select {
		case <-toolStarted:
		default:
			close(toolStarted)
		}
		time.Sleep(25 * time.Millisecond)
		return toolOK("content-a")
	})

	step := 0
	var startedBeforeStreamEnd atomic.Bool
	streamFn := func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
		step++
		if step == 1 {
			pr, pw := io.Pipe()
			go func() {
				defer pw.Close()
				_, _ = io.WriteString(pw, "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-5-5\"}}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"checking\"}}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tc1\",\"name\":\"read_a\"}}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"p\\\":\\\"x\\\"}\"}}\n\n")
				_, _ = io.WriteString(pw, "event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":1}\n\n")

				// Wait for speculative pre-execution to start BEFORE closing the SSE stream.
				select {
				case <-toolStarted:
					startedBeforeStreamEnd.Store(true)
				case <-time.After(1 * time.Second):
				}
				_, _ = io.WriteString(pw, "event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":20}}\n\n")
				_, _ = io.WriteString(pw, "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
			}()
			return parseAnthropicSSE(pr, model.ProviderClaude, "claude-sonnet-5-5", false, cb)
		}
		return &LLMResponse{
			StopReason: StopEndTurn,
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
		}, nil
	}

	sess := &Session{ID: "s-overlap", ThreadID: "t-overlap"}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:      streamFn,
		BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
		Registry:    reg,
		AccessMode:  model.AccessFullAccess,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{
		OnTextEnd: func() { recordEvent("text_end") },
		OnToolStart: func(tc ContentBlock, _ ToolDef) {
			recordEvent("tool_start:" + tc.ID)
		},
		OnToolEnd: func(tc ContentBlock, _ ToolDef, _ ToolOutput) {
			recordEvent("tool_end:" + tc.ID)
		},
		OnAfterTool: func(_ context.Context, tc ContentBlock, _ ToolDef, _ ToolOutput) {
			recordEvent("after_tool:" + tc.ID)
		},
	})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if res.ResponseText != "done" {
		t.Fatalf("unexpected response text: %q", res.ResponseText)
	}
	if !startedBeforeStreamEnd.Load() {
		t.Fatalf("expected read_a to start executing BEFORE SSE stream completed")
	}

	// Timeline callbacks must still fire strictly in post-stream order.
	want := []string{"text_end", "tool_start:tc1", "tool_end:tc1", "after_tool:tc1", "text_end"}
	eventsMu.Lock()
	got := append([]string(nil), events...)
	eventsMu.Unlock()
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("unexpected callback ordering:\ngot:  %v\nwant: %v", got, want)
	}
}

func TestStreamingToolPreExecBarrierStopsAtMutatingTool(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	var mu sync.Mutex
	var order []string
	var writeDone atomic.Bool
	read1Started := make(chan struct{})
	var read2RanBeforeWrite atomic.Bool

	reg.Register(ToolDef{Name: "read_tool", ReadOnly: true}, func(_ context.Context, _ ToolEnv, args json.RawMessage) ToolOutput {
		var p struct {
			Which string `json:"which"`
		}
		_ = json.Unmarshal(args, &p)
		if p.Which == "first" {
			select {
			case <-read1Started:
			default:
				close(read1Started)
			}
		} else if p.Which == "after_write" && !writeDone.Load() {
			read2RanBeforeWrite.Store(true)
		}
		mu.Lock()
		order = append(order, "read:"+p.Which)
		mu.Unlock()
		return toolOK("ok:" + p.Which)
	})
	reg.Register(ToolDef{Name: "write_tool", Mutating: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		time.Sleep(20 * time.Millisecond)
		writeDone.Store(true)
		mu.Lock()
		order = append(order, "write")
		mu.Unlock()
		return toolOK("written")
	})

	step := 0
	var read1Overlapped atomic.Bool
	streamFn := func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
		step++
		if step == 1 {
			tc1 := ContentBlock{Type: BlockToolCall, ID: "c1", Name: "read_tool", Arguments: json.RawMessage(`{"which":"first"}`)}
			tc2 := ContentBlock{Type: BlockToolCall, ID: "c2", Name: "write_tool", Arguments: json.RawMessage(`{}`)}
			tc3 := ContentBlock{Type: BlockToolCall, ID: "c3", Name: "read_tool", Arguments: json.RawMessage(`{"which":"after_write"}`)}

			if cb.OnToolCall != nil {
				cb.OnToolCall(tc1)
				select {
				case <-read1Started:
					read1Overlapped.Store(true)
				case <-time.After(500 * time.Millisecond):
				}
				cb.OnToolCall(tc2)
				cb.OnToolCall(tc3)
			}
			// Give any buggy speculative goroutine for tc3 a chance to run before returning.
			time.Sleep(30 * time.Millisecond)
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{tc1, tc2, tc3},
				},
			}, nil
		}
		return &LLMResponse{
			StopReason: StopEndTurn,
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		}, nil
	}

	sess := &Session{ID: "s-barrier", ThreadID: "t-barrier"}
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:      streamFn,
		BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
		Registry:    reg,
		AccessMode:  model.AccessFullAccess,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if !read1Overlapped.Load() {
		t.Fatalf("expected leading read_tool to pre-execute before mutating barrier")
	}
	if read2RanBeforeWrite.Load() {
		t.Fatalf("read_tool after write_tool ran before write_tool finished (barrier violated)")
	}
	mu.Lock()
	gotOrder := strings.Join(order, ",")
	mu.Unlock()
	if gotOrder != "read:first,write,read:after_write" {
		t.Fatalf("unexpected execution order: %s", gotOrder)
	}
}

func TestStreamingToolPreExecAbortsOnMidStreamErrorAndRetriesCleanly(t *testing.T) {
	origDelay := transientStepRetryBaseDelay
	transientStepRetryBaseDelay = 5 * time.Millisecond
	defer func() { transientStepRetryBaseDelay = origDelay }()

	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	var cancelledCount atomic.Int32
	var completedCount atomic.Int32
	startedCh := make(chan struct{}, 2)

	reg.Register(ToolDef{Name: "slow_read", ReadOnly: true}, func(ctx context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		startedCh <- struct{}{}
		select {
		case <-ctx.Done():
			cancelledCount.Add(1)
			return toolErr("cancelled")
		case <-time.After(15 * time.Millisecond):
			completedCount.Add(1)
			return toolOK("ok")
		}
	})

	var toolStartEvents atomic.Int32
	var attempts atomic.Int32
	streamFn := func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
		n := attempts.Add(1)
		if n == 1 {
			// Emit one tool mid-stream, wait until it starts, then fail stream with retryable 502.
			if cb.OnToolCall != nil {
				cb.OnToolCall(ContentBlock{Type: BlockToolCall, ID: "ghost_1", Name: "slow_read", Arguments: json.RawMessage(`{}`)})
			}
			<-startedCh
			return nil, &ProviderError{
				Provider:   model.ProviderClaude,
				StatusCode: 502,
				Message:    "upstream stream dropped",
				Retryable:  true,
			}
		}
		if n == 2 {
			tc := ContentBlock{Type: BlockToolCall, ID: "real_1", Name: "slow_read", Arguments: json.RawMessage(`{}`)}
			if cb.OnToolCall != nil {
				cb.OnToolCall(tc)
			}
			return &LLMResponse{
				StopReason: StopToolUse,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{tc}},
			}, nil
		}
		return &LLMResponse{
			StopReason: StopEndTurn,
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "recovered"}}},
		}, nil
	}

	sess := &Session{ID: "s-retry", ThreadID: "t-retry"}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:      streamFn,
		BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
		Registry:    reg,
		AccessMode:  model.AccessFullAccess,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{
		OnToolStart: func(tc ContentBlock, _ ToolDef) {
			if tc.ID == "ghost_1" {
				t.Errorf("ghost tool_start emitted for aborted stream")
			}
			toolStartEvents.Add(1)
		},
	})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if res.ResponseText != "recovered" {
		t.Fatalf("expected recovered, got %q", res.ResponseText)
	}
	if cancelledCount.Load() != 1 {
		t.Fatalf("expected aborted stream pre-exec to be cancelled once, got %d", cancelledCount.Load())
	}
	if completedCount.Load() != 1 || toolStartEvents.Load() != 1 {
		t.Fatalf("expected exactly 1 completed tool and 1 tool_start event, got completed=%d starts=%d", completedCount.Load(), toolStartEvents.Load())
	}
}

func TestSubagentDefaultIsWritableAndSerial(t *testing.T) {
	reg := NewDefaultRegistry(true)
	for _, tc := range []struct {
		args     string
		readOnly bool
	}{
		{`{"task":"implement"}`, false},
		{`{"task":"implement","read_only":false}`, false},
		{`{"task":"inspect","read_only":true}`, true},
	} {
		var called bool
		env := ToolEnv{RunSubagent: func(_ context.Context, req SubagentRequest) (string, error) {
			called = true
			if req.ReadOnly != tc.readOnly {
				t.Errorf("%s: read_only=%v", tc.args, req.ReadOnly)
			}
			return "done", nil
		}}
		if out := execToolForTest(t, reg, env, "subagent", tc.args); out.IsError || !called {
			t.Fatal(out.Text())
		}
		call := ContentBlock{Name: "subagent", Arguments: json.RawMessage(tc.args)}
		if isParallelSafeToolCall(reg, call, model.AccessDefaultPermissions) != tc.readOnly {
			t.Errorf("wrong parallelism: %s", tc.args)
		}
	}
}

func TestStreamingToolPreExecExcludesSubagentAndRespectsBeforeHook(t *testing.T) {
	reg := NewDefaultRegistry(true)
	if isSpeculativeStreamToolCall(reg, ContentBlock{ID: "sub1", Name: "subagent", Arguments: json.RawMessage(`{"read_only":true}`)}, model.AccessFullAccess) {
		t.Fatalf("subagent must not be speculatively pre-executed during SSE stream")
	}

	var handlerCalled atomic.Bool
	var afterToolCalled atomic.Bool
	var endOut ToolOutput
	customReg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	customReg.Register(ToolDef{Name: "blocked_read", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		handlerCalled.Store(true)
		return toolOK("should not run")
	})

	step := 0
	streamFn := func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
		step++
		if step == 1 {
			tc := ContentBlock{Type: BlockToolCall, ID: "b1", Name: "blocked_read", Arguments: json.RawMessage(`{}`)}
			if cb.OnToolCall != nil {
				cb.OnToolCall(tc)
			}
			return &LLMResponse{
				StopReason: StopToolUse,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{tc}},
			}, nil
		}
		return &LLMResponse{
			StopReason: StopEndTurn,
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
		}, nil
	}

	sess := &Session{ID: "s-hook", ThreadID: "t-hook"}
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:      streamFn,
		BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
		Registry:    customReg,
		AccessMode:  model.AccessFullAccess,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{
		OnBeforeTool: func(_ context.Context, _ ContentBlock, _ ToolDef, _ model.AccessMode) BeforeToolDecision {
			return BeforeToolDecision{Allowed: false, Reason: "blocked by policy"}
		},
		OnToolEnd: func(_ ContentBlock, _ ToolDef, out ToolOutput) {
			endOut = out
		},
		OnAfterTool: func(_ context.Context, _ ContentBlock, _ ToolDef, _ ToolOutput) {
			afterToolCalled.Store(true)
		},
	})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if handlerCalled.Load() {
		t.Fatalf("blocked tool handler should never have been called")
	}
	if afterToolCalled.Load() {
		t.Fatalf("OnAfterTool must not run for a blocked tool")
	}
	if !endOut.IsError || !strings.Contains(endOut.Text(), "blocked by policy") {
		t.Fatalf("expected blocked error output, got %+v", endOut)
	}
}

func TestProviderMidStreamOnToolCallAllParsers(t *testing.T) {
	t.Run("codex_responses", func(t *testing.T) {
		pr, pw := io.Pipe()
		firstEmitted := make(chan ContentBlock, 2)
		var count atomic.Int32
		var emittedBeforeEOF atomic.Bool

		go func() {
			defer pw.Close()
			_, _ = io.WriteString(pw, "data: {\"type\":\"response.output_item.added\",\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read\"}}\n\n")
			_, _ = io.WriteString(pw, "data: {\"type\":\"response.function_call_arguments.done\",\"item_id\":\"fc_1\",\"arguments\":\"{\\\"path\\\":\\\"a.go\\\"}\"}\n\n")
			select {
			case <-firstEmitted:
				emittedBeforeEOF.Store(true)
			case <-time.After(1 * time.Second):
			}
			_, _ = io.WriteString(pw, "data: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.go\\\"}\"}}\n\n")
			_, _ = io.WriteString(pw, "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"r1\",\"model\":\"gpt-6.2-sol\"}}\n\n")
		}()

		resp, err := parseCodexSSE(pr, model.ProviderCodex, "gpt-6.2-sol", StreamCallbacks{
			OnToolCall: func(tc ContentBlock) {
				count.Add(1)
				firstEmitted <- tc
			},
		})
		if err != nil {
			t.Fatalf("parseCodexSSE failed: %v", err)
		}
		if !emittedBeforeEOF.Load() {
			t.Fatalf("expected Codex OnToolCall to fire mid-stream before response.completed")
		}
		if count.Load() != 1 || len(resp.Message.ToolCalls()) != 1 {
			t.Fatalf("expected exactly 1 emitted tool call (no duplicate), got count=%d calls=%d", count.Load(), len(resp.Message.ToolCalls()))
		}
	})

	t.Run("openai_compat", func(t *testing.T) {
		pr, pw := io.Pipe()
		firstEmitted := make(chan ContentBlock, 4)
		var count atomic.Int32
		var emittedBeforeEOF atomic.Bool

		go func() {
			defer pw.Close()
			_, _ = io.WriteString(pw, "data: {\"id\":\"c1\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_0\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a.go\\\"}\"}}]}}]}\n\n")
			_, _ = io.WriteString(pw, "data: {\"id\":\"c1\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":1,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"b.go\\\"}\"}}]}}]}\n\n")
			select {
			case <-firstEmitted:
				emittedBeforeEOF.Store(true)
			case <-time.After(1 * time.Second):
			}
			_, _ = io.WriteString(pw, "data: {\"id\":\"c1\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"delta\":{}}]}\n\n")
			_, _ = io.WriteString(pw, "data: [DONE]\n\n")
		}()

		resp, err := parseOpenAICompatSSE(pr, model.ProviderDeepSeek, "deepseek-v4.1-flash", StreamCallbacks{
			OnToolCall: func(tc ContentBlock) {
				count.Add(1)
				firstEmitted <- tc
			},
		})
		if err != nil {
			t.Fatalf("parseOpenAICompatSSE failed: %v", err)
		}
		if !emittedBeforeEOF.Load() {
			t.Fatalf("expected OpenAI-compat OnToolCall to fire for index 0 as soon as index 1 started")
		}
		if count.Load() != 2 || len(resp.Message.ToolCalls()) != 2 {
			t.Fatalf("expected exactly 2 unique tool call emissions, got count=%d calls=%d", count.Load(), len(resp.Message.ToolCalls()))
		}
	})
}

func TestWarmCacheProtectsMicroCompactUntilCeiling(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	baseTime := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)

	makeSeedSession := func(lastCall time.Time) *Session {
		msgs := make([]Message, 0, 13)
		msgs = append(msgs, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}})
		for i := 0; i < 6; i++ {
			cid := fmt.Sprintf("c%d", i)
			msgs = append(msgs, Message{
				Role:    RoleAssistant,
				Content: []ContentBlock{{Type: BlockToolCall, ID: cid, Name: "read", Arguments: json.RawMessage(`{}`)}},
			})
			// ~3,000 tokens each (~9KB) -> 6 * 3,000 = ~18,000 tokens.
			msgs = append(msgs, Message{
				Role:       RoleToolResult,
				ToolCallID: cid,
				ToolName:   "read",
				Content:    []ContentBlock{{Type: BlockText, Text: strings.Repeat("payload-chunk ", 650)}},
			})
		}
		return &Session{
			ID:            "s-warm",
			ThreadID:      "t-warm",
			Messages:      msgs,
			LastLLMCallAt: lastCall,
		}
	}

	// Context window = 28,000, threshold (80%) = 22,400, microThreshold (75% of threshold) = 16,800.
	// Seed messages are ~18,000 tokens: above microThreshold (16,800), below threshold (22,400).
	t.Run("warm_cache_skips_microcompact_below_threshold", func(t *testing.T) {
		sess := makeSeedSession(baseTime.Add(-30 * time.Second))
		origFirstResult := sess.Messages[2].TextContent()

		var seenFirstResult string
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				seenFirstResult = req.Messages[2].TextContent()
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
				}, nil
			},
			BaseRequest:             LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
			Registry:                reg,
			ContextWindow:           28_000,
			AutoCompactEnabled:      true,
			AutoCompactThresholdPct: 80,
			Now:                     func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if seenFirstResult != origFirstResult {
			t.Fatalf("warm cache should NOT have mutated earlier tool result below compaction ceiling")
		}
		if !sess.LastLLMCallAt.Equal(baseTime) {
			t.Fatalf("expected LastLLMCallAt updated to %v, got %v", baseTime, sess.LastLLMCallAt)
		}
	})

	t.Run("cold_cache_runs_microcompact_eagerly", func(t *testing.T) {
		sess := makeSeedSession(baseTime.Add(-6 * time.Minute)) // expired past 5m TTL
		var seenFirstResult string
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				seenFirstResult = req.Messages[2].TextContent()
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
				}, nil
			},
			BaseRequest:             LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
			Registry:                reg,
			ContextWindow:           28_000,
			AutoCompactEnabled:      true,
			AutoCompactThresholdPct: 80,
			Now:                     func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if !strings.HasPrefix(seenFirstResult, "[pruned earlier ") {
			t.Fatalf("cold cache should prune bulky older tool result eagerly, got prefix %q", truncateText(seenFirstResult, 60))
		}
	})

	t.Run("warm_cache_still_runs_microcompact_at_ceiling", func(t *testing.T) {
		// Lower context window to 22,000 so threshold (80%) = 17,600 <= ~18,000 seed tokens.
		sess := makeSeedSession(baseTime.Add(-10 * time.Second))
		var seenFirstResult string
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				seenFirstResult = req.Messages[2].TextContent()
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
				}, nil
			},
			BaseRequest:             LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
			Registry:                reg,
			ContextWindow:           22_000,
			AutoCompactEnabled:      true,
			AutoCompactThresholdPct: 80,
			Now:                     func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if !strings.HasPrefix(seenFirstResult, "[pruned earlier ") {
			t.Fatalf("warm cache at ceiling should run MicroCompact to postpone Stage-2 compaction, got prefix %q", truncateText(seenFirstResult, 60))
		}
	})

	t.Run("warm_cache_cooldown_prevents_per_step_microcompact_bust", func(t *testing.T) {
		toolReg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
		toolReg.Register(ToolDef{Name: "big_read", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
			return toolOK(strings.Repeat("fresh-tool-output ", 220))
		})
		sess := makeSeedSession(baseTime.Add(-10 * time.Second))
		step := 0
		var step2Snap, step3Snap, step4Snap []string
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
				if len(req.Tools) == 0 {
					return nil, fmt.Errorf("skip stage-2 LLM summary in test")
				}
				step++
				snap := make([]string, len(req.Messages))
				for i, m := range req.Messages {
					snap[i] = m.TextContent()
				}
				switch step {
				case 2:
					step2Snap = snap
				case 3:
					step3Snap = snap
				case 4:
					step4Snap = snap
				}
				if step <= 3 {
					return &LLMResponse{
						StopReason: StopToolUse,
						Usage:      Usage{InputTokens: 20_000, OutputTokens: 100},
						Message: Message{
							Role:    RoleAssistant,
							Content: []ContentBlock{{Type: BlockToolCall, ID: fmt.Sprintf("call-%d", step), Name: "big_read", Arguments: json.RawMessage(`{}`)}},
						},
					}, nil
				}
				return &LLMResponse{
					StopReason: StopEndTurn,
					Usage:      Usage{InputTokens: 20_000, OutputTokens: 50},
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
				}, nil
			},
			BaseRequest:             LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
			Registry:                toolReg,
			AccessMode:              model.AccessFullAccess,
			ContextWindow:           22_000,
			AutoCompactEnabled:      true,
			AutoCompactThresholdPct: 80,
			Now:                     func() time.Time { return baseTime },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop failed: %v", err)
		}
		if len(step2Snap) == 0 || len(step3Snap) <= len(step2Snap) || len(step4Snap) <= len(step3Snap) {
			t.Fatalf("expected steps 2->3->4 to grow cleanly during cooldown, got %d -> %d -> %d", len(step2Snap), len(step3Snap), len(step4Snap))
		}
		for i := range step2Snap {
			if step3Snap[i] != step2Snap[i] {
				t.Fatalf("warm-cache MicroCompact mutated prefix at message %d between step 2 and step 3", i)
			}
		}
		for i := range step3Snap {
			if step4Snap[i] != step3Snap[i] {
				t.Fatalf("warm-cache MicroCompact mutated prefix at message %d between step 3 and step 4", i)
			}
		}
	})
}

func TestRunLoopReplaysCodexTurnStateAcrossStepsAndResetsOnError(t *testing.T) {
	origDelay := transientStepRetryBaseDelay
	transientStepRetryBaseDelay = 2 * time.Millisecond
	defer func() { transientStepRetryBaseDelay = origDelay }()

	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	reg.Register(ToolDef{Name: "noop", ReadOnly: true}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		return toolOK("ok")
	})

	var seenTurnStates []string
	call := 0
	streamFn := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		call++
		seenTurnStates = append(seenTurnStates, req.CodexTurnState)
		switch call {
		case 1:
			return &LLMResponse{
				StopReason:     StopToolUse,
				CodexTurnState: "ts-1",
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "noop", Arguments: json.RawMessage(`{}`)}},
				},
			}, nil
		case 2:
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "noop", Arguments: json.RawMessage(`{}`)}},
				},
			}, nil
		case 3:
			return nil, &ProviderError{Provider: model.ProviderCodex, StatusCode: 502, Message: "transient", Retryable: true}
		default:
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
			}, nil
		}
	}

	sess := &Session{ID: "s-ts", ThreadID: "t-ts"}
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:      streamFn,
		BaseRequest: LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:    reg,
		AccessMode:  model.AccessFullAccess,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "go"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	want := []string{"", "ts-1", "ts-1", ""}
	if len(seenTurnStates) != len(want) {
		t.Fatalf("expected %d calls, got %d (%v)", len(want), len(seenTurnStates), seenTurnStates)
	}
	for i := range want {
		if seenTurnStates[i] != want[i] {
			t.Fatalf("call %d: expected CodexTurnState=%q, got %q (all=%v)", i, want[i], seenTurnStates[i], seenTurnStates)
		}
	}
}

func TestRunLoopCodexAppendOnlyDynamicContextPreservesPrefix(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	dynVersion := "Runtime state:\n- Branch: main\n- Todos: none"
	reg.Register(ToolDef{Name: "step_tool", ReadOnly: true}, func(_ context.Context, _ ToolEnv, raw json.RawMessage) ToolOutput {
		if strings.Contains(string(raw), "mutate_dyn") {
			dynVersion = "Runtime state:\n- Branch: feat/cache\n- Todos: 1 item"
		}
		return toolOK("tool-ok")
	})

	var stepReqs []LLMRequest
	call := 0
	streamFn := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		call++
		cp := req
		cp.Messages = append([]Message(nil), req.Messages...)
		stepReqs = append(stepReqs, cp)
		switch call {
		case 1:
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "step_tool", Arguments: json.RawMessage(`{}`)}},
				},
			}, nil
		case 2:
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "step_tool", Arguments: json.RawMessage(`{"mutate_dyn":true}`)}},
				},
			}, nil
		default:
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
			}, nil
		}
	}

	sess := &Session{ID: "s-dyn", ThreadID: "t-dyn"}
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream:             streamFn,
		BaseRequest:        LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:           reg,
		AccessMode:         model.AccessFullAccess,
		DynamicContextFunc: func(_ model.AccessMode) string { return dynVersion },
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if len(stepReqs) != 3 {
		t.Fatalf("expected 3 steps, got %d", len(stepReqs))
	}
	for i, r := range stepReqs {
		if r.DynamicContext != "" {
			t.Fatalf("step %d: expected empty trailing req.DynamicContext for Codex, got %q", i+1, r.DynamicContext)
		}
	}
	// Step 1: [context_update(v1), user("start")]
	if len(stepReqs[0].Messages) != 2 || stepReqs[0].Messages[0].Role != RoleContextUpdate || stepReqs[0].Messages[1].Role != RoleUser {
		t.Fatalf("step 1: expected [context_update, user], got %+v", stepReqs[0].Messages)
	}
	// Step 2 (unchanged dyn): strictly extends step 1 prefix with [assistant, tool_result] and NO duplicate context_update.
	if len(stepReqs[1].Messages) != 4 {
		t.Fatalf("step 2: expected 4 messages (strict append-only), got %d", len(stepReqs[1].Messages))
	}
	for i := range stepReqs[0].Messages {
		if stepReqs[1].Messages[i].Role != stepReqs[0].Messages[i].Role || stepReqs[1].Messages[i].TextContent() != stepReqs[0].Messages[i].TextContent() {
			t.Fatalf("step 2 mutated prefix at index %d", i)
		}
	}
	// Step 3 (dyn changed after tool 2): strictly extends step 2 prefix and appends one new RoleContextUpdate at tail.
	if len(stepReqs[2].Messages) != 7 || stepReqs[2].Messages[6].Role != RoleContextUpdate || !strings.Contains(stepReqs[2].Messages[6].TextContent(), "feat/cache") {
		t.Fatalf("step 3: expected appended RoleContextUpdate with updated branch at index 6, got len=%d last=%+v", len(stepReqs[2].Messages), stepReqs[2].Messages[len(stepReqs[2].Messages)-1])
	}
	for i := range stepReqs[1].Messages {
		if stepReqs[2].Messages[i].Role != stepReqs[1].Messages[i].Role || stepReqs[2].Messages[i].TextContent() != stepReqs[1].Messages[i].TextContent() {
			t.Fatalf("step 3 mutated prefix at index %d", i)
		}
	}
}

func TestRunLoopPersistsCodexTurnStateAcrossWarmTurnsAndExpiresWhenCold(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	now := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)
	var seen []string
	call := 0
	streamFn := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		call++
		seen = append(seen, req.CodexTurnState)
		ts := ""
		if call == 1 {
			ts = "ts-turn-1"
		} else if call == 3 {
			ts = "ts-turn-3"
		}
		return &LLMResponse{
			StopReason:     StopEndTurn,
			CodexTurnState: ts,
			Message:        Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		}, nil
	}

	sess := &Session{ID: "s-persist-ts", ThreadID: "t-persist-ts"}
	runTurn := func(modelID, text string) {
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream:      streamFn,
			BaseRequest: LLMRequest{Provider: model.ProviderCodex, WireModel: modelID},
			Registry:    reg,
			Now:         func() time.Time { return now },
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: text}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("RunLoop(%q) failed: %v", text, err)
		}
	}

	// Turn 1 captures ts-turn-1.
	runTurn("gpt-6.3-astra", "turn 1")
	// Turn 2 after 45s (warm) reuses ts-turn-1.
	now = now.Add(45 * time.Second)
	runTurn("gpt-6.3-astra", "turn 2")
	// Turn 3 after 10m (cold) drops stale turn state and captures fresh ts-turn-3.
	now = now.Add(10 * time.Minute)
	runTurn("gpt-6.3-astra", "turn 3")
	// Turn 4 after 30s on a different model does NOT reuse gpt-6.3-astra turn state.
	now = now.Add(30 * time.Second)
	runTurn("gpt-6.2-sol", "turn 4")

	want := []string{"", "ts-turn-1", "", ""}
	if len(seen) != len(want) {
		t.Fatalf("expected %d calls, got %d (%v)", len(want), len(seen), seen)
	}
	for i := range want {
		if seen[i] != want[i] {
			t.Fatalf("turn %d: expected CodexTurnState=%q, got %q (all=%v)", i+1, want[i], seen[i], seen)
		}
	}

	// Clone must not inherit parent's CodexTurnState.
	sess.CodexTurnState = "ts-parent"
	sess.CodexTurnStateModel = "gpt-6.3-astra"
	cloned := sess.Clone("s-clone", "t-clone")
	if cloned.CodexTurnState != "" || cloned.CodexTurnStateModel != "" {
		t.Fatalf("expected cloned session to clear CodexTurnState, got %q / %q", cloned.CodexTurnState, cloned.CodexTurnStateModel)
	}
}

func TestRunLoopUsesProviderContextTokensToAvoidPrematureMicroCompact(t *testing.T) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	baseTime := time.Date(2026, 12, 14, 10, 0, 0, 0, time.UTC)

	// Build a session whose chars/3 estimate (~24,000 tokens) exceeds 80% of 25,000 (20,000),
	// while provider-reported LastContextTokens is 18,000 (below the 20,000 threshold).
	sess := &Session{
		ID:            "s-exact-tok",
		ThreadID:      "t-exact-tok",
		LastLLMCallAt: baseTime.Add(-15 * time.Second),
	}
	for i := 0; i < 6; i++ {
		cid := fmt.Sprintf("call-%d", i)
		sess.Messages = append(sess.Messages,
			Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "read"}}},
			Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: cid, Name: "read", Arguments: json.RawMessage(`{}`)}}},
			Message{Role: RoleToolResult, ToolCallID: cid, ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: strings.Repeat("word ", 2400)}}},
		)
	}
	sess.LastContextTokens = 18_000
	sess.LastContextMsgCount = len(sess.Messages)

	var seenFirstResult string
	_, err := RunLoop(context.Background(), LoopConfig{
		Stream: func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			seenFirstResult = req.Messages[2].TextContent()
			return &LLMResponse{
				StopReason: StopEndTurn,
				Usage:      Usage{InputTokens: 18_050, OutputTokens: 20},
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
			}, nil
		},
		BaseRequest:             LLMRequest{Provider: model.ProviderCodex, WireModel: "gpt-6.3-astra"},
		Registry:                reg,
		ContextWindow:           25_000,
		AutoCompactEnabled:      true,
		AutoCompactThresholdPct: 80,
		Now:                     func() time.Time { return baseTime },
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if strings.HasPrefix(seenFirstResult, "[pruned earlier ") {
		t.Fatalf("expected provider-reported LastContextTokens (18,000 < 20,000) to prevent premature MicroCompact, but tool result was pruned")
	}
	if sess.LastContextTokens != 18_070 || sess.LastContextMsgCount != len(sess.Messages) {
		t.Fatalf("expected updated LastContextTokens=18070 and msgCount=%d, got %d / %d", len(sess.Messages), sess.LastContextTokens, sess.LastContextMsgCount)
	}
}

func TestSessionStoreSaveAsyncCoalescesAndSerializes(t *testing.T) {
	store := NewSessionStore(t.TempDir())
	sess := &Session{ID: "ns-async-1", ThreadID: "t-1"}

	for i := 1; i <= 50; i++ {
		sess.Messages = append(sess.Messages, Message{
			Role:    RoleUser,
			Content: []ContentBlock{{Type: BlockText, Text: fmt.Sprintf("msg-%d", i)}},
		})
		store.SaveAsync(sess)
	}

	// Load must flush all pending async writes and return the exact latest snapshot (50 messages).
	loaded, err := store.Load("ns-async-1")
	if err != nil {
		t.Fatalf("Load failed: %v", err)
	}
	if len(loaded.Messages) != 50 || loaded.Messages[49].TextContent() != "msg-50" {
		t.Fatalf("expected 50 messages ending in msg-50, got len=%d last=%q", len(loaded.Messages), loaded.Messages[len(loaded.Messages)-1].TextContent())
	}

	// Concurrent SaveAsync followed immediately by Delete must leave no stray file on disk.
	sess.Messages = append(sess.Messages, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "msg-51"}}})
	store.SaveAsync(sess)
	store.Delete("ns-async-1")
	if _, err := store.Load("ns-async-1"); err == nil {
		t.Fatalf("expected deleted session to be absent on disk")
	}
}

func TestHTTPMCPDiscoveryStaleWhileRevalidate(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	clear(mcpDiscoveryRefreshing)
	mcpDiscoveryCacheMu.Unlock()

	var version atomic.Int32
	version.Store(1)
	var listCalls atomic.Int32
	refreshed := make(chan struct{}, 4)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(60 * time.Millisecond)
		var body struct {
			ID any `json:"id"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		n := listCalls.Add(1)
		v := version.Load()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"jsonrpc": "2.0",
			"id":      body.ID,
			"result": map[string]any{
				"tools": []map[string]any{{
					"name":        fmt.Sprintf("tool_v%d", v),
					"description": "swr test tool",
					"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
				}},
			},
		})
		if n >= 2 {
			select {
			case refreshed <- struct{}{}:
			default:
			}
		}
	}))
	defer srv.Close()

	cfg := map[string]MCPServerConfig{
		"swr-server": {URL: srv.URL + "/mcp", CacheTag: "v"},
	}
	key := mcpDiscoveryCacheKey("swr-server", cfg["swr-server"])

	// 1. Cold fetch populates v1 synchronously.
	got1 := DiscoverHTTPMCPServers(context.Background(), cfg, false)
	if len(got1) != 1 || got1[0].tools[0].Name != "tool_v1" {
		t.Fatalf("expected tool_v1 on cold fetch, got %+v", got1)
	}

	// 2. Age past 5m fresh TTL (inside 25m SWR window), bump server to v2.
	version.Store(2)
	mcpDiscoveryCacheMu.Lock()
	entry := mcpDiscoveryCache[key]
	entry.expiresAt = time.Now().Add(-1 * time.Minute)
	mcpDiscoveryCache[key] = entry
	mcpDiscoveryCacheMu.Unlock()

	start := time.Now()
	got2 := DiscoverHTTPMCPServers(context.Background(), cfg, false)
	elapsed := time.Since(start)
	if len(got2) != 1 || got2[0].tools[0].Name != "tool_v1" {
		t.Fatalf("expected stale tool_v1 immediately during SWR window, got %+v", got2)
	}
	if elapsed >= 40*time.Millisecond {
		t.Fatalf("expected SWR hit to return without blocking on 60ms server, took %v", elapsed)
	}

	// 3. Wait for background refresh to finish; next call returns fresh tool_v2 immediately.
	select {
	case <-refreshed:
	case <-time.After(2 * time.Second):
		t.Fatalf("timed out waiting for background SWR refresh")
	}
	// Give the cache write right after HTTP encode a brief moment to commit.
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		got3 := DiscoverHTTPMCPServers(context.Background(), cfg, false)
		if len(got3) == 1 && got3[0].tools[0].Name == "tool_v2" {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	got3 := DiscoverHTTPMCPServers(context.Background(), cfg, false)
	if len(got3) != 1 || got3[0].tools[0].Name != "tool_v2" {
		t.Fatalf("expected tool_v2 after background SWR refresh, got %+v", got3)
	}

	// 4. Hard expiry beyond SWR window (1 hour old) blocks synchronously and fetches tool_v3.
	version.Store(3)
	mcpDiscoveryCacheMu.Lock()
	entry = mcpDiscoveryCache[key]
	entry.expiresAt = time.Now().Add(-1 * time.Hour)
	mcpDiscoveryCache[key] = entry
	mcpDiscoveryCacheMu.Unlock()

	got4 := DiscoverHTTPMCPServers(context.Background(), cfg, false)
	if len(got4) != 1 || got4[0].tools[0].Name != "tool_v3" {
		t.Fatalf("expected synchronous tool_v3 after hard expiry beyond SWR window, got %+v", got4)
	}
}
