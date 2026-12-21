package agent

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// makeTimedAnthropicToolStepSSE streams a realistic multi-tool Anthropic SSE response over a pipe,
// emitting each tool_use block after perBlockDelay so benchmarks measure real overlap between SSE
// decoding and parallel read-only tool execution.
func makeTimedAnthropicToolStepSSE(
	tools []struct {
		ID   string
		Name string
		Args string
	},
	perBlockDelay time.Duration,
	tailDelay time.Duration,
) io.Reader {
	pr, pw := io.Pipe()
	go func() {
		defer pw.Close()
		write := func(s string) {
			_, _ = io.WriteString(pw, s)
		}
		write("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-5-5\",\"usage\":{\"input_tokens\":1200}}}\n\n")
		for idx, tc := range tools {
			startEv, _ := json.Marshal(map[string]any{
				"type":  "content_block_start",
				"index": idx,
				"content_block": map[string]any{
					"type": "tool_use",
					"id":   tc.ID,
					"name": tc.Name,
				},
			})
			write("event: content_block_start\ndata: " + string(startEv) + "\n\n")
			time.Sleep(perBlockDelay)
			deltaEv, _ := json.Marshal(map[string]any{
				"type":  "content_block_delta",
				"index": idx,
				"delta": map[string]any{
					"type":         "input_json_delta",
					"partial_json": tc.Args,
				},
			})
			write("event: content_block_delta\ndata: " + string(deltaEv) + "\n\n")
			stopEv, _ := json.Marshal(map[string]any{
				"type":  "content_block_stop",
				"index": idx,
			})
			write("event: content_block_stop\ndata: " + string(stopEv) + "\n\n")
		}
		if tailDelay > 0 {
			time.Sleep(tailDelay)
		}
		write("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":180}}\n\n")
		write("event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n")
	}()
	return pr
}

// BenchmarkHarnessMultiToolStreamingStep measures end-to-end step wall-clock latency and
// post-stream tool wait time when the LLM streams 4 read-only tool calls (1 slower search/MCP
// call + 3 fast file reads).
func BenchmarkHarnessMultiToolStreamingStep(b *testing.B) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	reg.Register(ToolDef{
		Name:     "slow_search",
		ReadOnly: true,
	}, func(ctx context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		select {
		case <-time.After(80 * time.Millisecond):
			return toolOK("search result")
		case <-ctx.Done():
			return toolErr("cancelled")
		}
	})
	reg.Register(ToolDef{
		Name:     "fast_read",
		ReadOnly: true,
	}, func(ctx context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		select {
		case <-time.After(20 * time.Millisecond):
			return toolOK("file content")
		case <-ctx.Done():
			return toolErr("cancelled")
		}
	})

	stepTools := []struct {
		ID   string
		Name string
		Args string
	}{
		{ID: "tc_1", Name: "slow_search", Args: `{"q":"harness"}`},
		{ID: "tc_2", Name: "fast_read", Args: `{"path":"a.go"}`},
		{ID: "tc_3", Name: "fast_read", Args: `{"path":"b.go"}`},
		{ID: "tc_4", Name: "fast_read", Args: `{"path":"c.go"}`},
	}

	var totalPostStreamNs int64
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		var stepIdx atomic.Int32
		var streamDoneAt atomic.Int64
		var toolsDoneAt atomic.Int64
		streamFn := func(_ context.Context, _ LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
			if stepIdx.Add(1) == 1 {
				r := makeTimedAnthropicToolStepSSE(stepTools, 25*time.Millisecond, 15*time.Millisecond)
				resp, err := parseAnthropicSSE(r, model.ProviderClaude, "claude-sonnet-5-5", false, cb)
				streamDoneAt.Store(time.Now().UnixNano())
				return resp, err
			}
			toolsDoneAt.Store(time.Now().UnixNano())
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message: Message{
					Role:    RoleAssistant,
					Content: []ContentBlock{{Type: BlockText, Text: "done"}},
				},
			}, nil
		}

		sess := &Session{ID: fmt.Sprintf("bench-stream-%d", i), ThreadID: "t-bench"}
		_, err := RunLoop(context.Background(), LoopConfig{
			Stream:      streamFn,
			BaseRequest: LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
			Registry:    reg,
			AccessMode:  model.AccessFullAccess,
		}, sess, Message{
			Role:    RoleUser,
			Content: []ContentBlock{{Type: BlockText, Text: "inspect files"}},
		}, nil, LoopCallbacks{})
		if err != nil {
			b.Fatalf("RunLoop failed: %v", err)
		}
		if sDone, tDone := streamDoneAt.Load(), toolsDoneAt.Load(); tDone > sDone && sDone > 0 {
			totalPostStreamNs += tDone - sDone
		}
	}
	b.StopTimer()
	if b.N > 0 {
		avgPostStreamMs := float64(totalPostStreamNs) / float64(b.N) / float64(time.Millisecond)
		b.ReportMetric(avgPostStreamMs, "post_stream_ms/step")
	}
}

func messageHash(m Message) [32]byte {
	raw, _ := json.Marshal(m)
	return sha256.Sum256(raw)
}

func estimateSingleMessageTokens(m Message) int64 {
	return EstimateMessagesTokens([]Message{m})
}

// BenchmarkHarnessWarmCacheMicroCompact simulates a 10-step coding turn inside an active warm
// KV cache window (62%..78% context utilization) and measures exact prefix KV cache hit rate,
// number of mid-turn cache busts, and uncached prefill tokens paid.
func BenchmarkHarnessWarmCacheMicroCompact(b *testing.B) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	reg.Register(ToolDef{
		Name:     "read_chunk",
		ReadOnly: true,
	}, func(_ context.Context, _ ToolEnv, args json.RawMessage) ToolOutput {
		// ~1,100 tokens (~3.3KB) per tool output (> defaultMicroCompactMinBytes = 2048).
		return toolOK(strings.Repeat("code line ", 330) + string(args))
	})

	// Realistic ~21K-token static system prompt + project context (~63KB) so recent working
	// messages + system prompt stay inside the 60%..78% context band (30K..39K of a 50K window,
	// safely below the 40K compaction threshold) as older tool results slide past keepRecent=8.
	staticSysPrompt := strings.Repeat("You are an expert Go engineer. Follow repo rules.\n", 1280)

	seedMessages := func() []Message {
		msgs := make([]Message, 0, 11)
		msgs = append(msgs, Message{
			Role:    RoleUser,
			Content: []ContentBlock{{Type: BlockText, Text: "Analyze the architecture across packages"}},
		})
		for i := 0; i < 5; i++ {
			cid := fmt.Sprintf("seed_%d", i)
			msgs = append(msgs, Message{
				Role: RoleAssistant,
				Content: []ContentBlock{{
					Type:      BlockToolCall,
					ID:        cid,
					Name:      "read_chunk",
					Arguments: json.RawMessage(fmt.Sprintf(`{"n":%d}`, i)),
				}},
			})
			// ~1,200 tokens each (~3.6KB) -> 5 * 1,200 = ~6,000 tokens.
			msgs = append(msgs, Message{
				Role:       RoleToolResult,
				ToolCallID: cid,
				ToolName:   "read_chunk",
				Content:    []ContentBlock{{Type: BlockText, Text: strings.Repeat(fmt.Sprintf("pkg%02d-fn ", i), 400)}},
			})
		}
		return msgs
	}

	sysPromptTokens := EstimateMessagesTokens([]Message{{
		Role:    RoleUser,
		Content: []ContentBlock{{Type: BlockText, Text: staticSysPrompt}},
	}})

	const stepsPerTurn = 10
	var totalInputTokens int64
	var totalCachedTokens int64
	var totalCacheBusts int64

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		sess := &Session{
			ID:       fmt.Sprintf("bench-cache-%d", i),
			ThreadID: "t-cache",
			Messages: seedMessages(),
		}
		var prevHashes []([32]byte)
		var step int

		streamFn := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			step++
			curHashes := make([][32]byte, len(req.Messages))
			stepTotalTok := sysPromptTokens
			stepCachedTok := int64(0)
			prefixMatch := true
			busted := false
			if step > 1 {
				// SystemPrompt prefix stays cached across steps.
				stepCachedTok = sysPromptTokens
			}

			for idx, m := range req.Messages {
				h := messageHash(m)
				curHashes[idx] = h
				tok := estimateSingleMessageTokens(m)
				stepTotalTok += tok
				if prefixMatch && idx < len(prevHashes) {
					if prevHashes[idx] == h {
						stepCachedTok += tok
					} else {
						prefixMatch = false
						busted = true
					}
				} else {
					prefixMatch = false
				}
			}
			// Count steps 2..stepsPerTurn to measure mid-turn warm prefix cache stability.
			if step > 1 {
				totalInputTokens += stepTotalTok
				totalCachedTokens += stepCachedTok
				if busted {
					totalCacheBusts++
				}
			}
			prevHashes = curHashes

			usage := Usage{
				InputTokens:     stepTotalTok - stepCachedTok,
				CacheReadTokens: stepCachedTok,
				OutputTokens:    120,
				TotalTokens:     stepTotalTok + 120,
			}
			if step >= stepsPerTurn {
				return &LLMResponse{
					StopReason: StopEndTurn,
					Usage:      usage,
					Message: Message{
						Role:    RoleAssistant,
						Content: []ContentBlock{{Type: BlockText, Text: "all done"}},
					},
				}, nil
			}
			return &LLMResponse{
				StopReason: StopToolUse,
				Usage:      usage,
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{{
						Type:      BlockToolCall,
						ID:        fmt.Sprintf("step_tc_%d", step),
						Name:      "read_chunk",
						Arguments: json.RawMessage(fmt.Sprintf(`{"step":%d}`, step)),
					}},
				},
			}, nil
		}

		_, err := RunLoop(context.Background(), LoopConfig{
			Stream: streamFn,
			BaseRequest: LLMRequest{
				Provider:     model.ProviderClaude,
				WireModel:    "claude-sonnet-5-5",
				SystemPrompt: staticSysPrompt,
			},
			Registry:                reg,
			AccessMode:              model.AccessFullAccess,
			ContextWindow:           50_000,
			AutoCompactEnabled:      true,
			AutoCompactThresholdPct: 80,
		}, sess, Message{
			Role:    RoleUser,
			Content: []ContentBlock{{Type: BlockText, Text: "continue investigation"}},
		}, nil, LoopCallbacks{})
		if err != nil {
			b.Fatalf("RunLoop failed: %v", err)
		}
	}
	b.StopTimer()
	if b.N > 0 && totalInputTokens > 0 {
		hitPct := float64(totalCachedTokens) * 100.0 / float64(totalInputTokens)
		uncachedPerTurn := float64(totalInputTokens-totalCachedTokens) / float64(b.N)
		bustsPerTurn := float64(totalCacheBusts) / float64(b.N)
		b.ReportMetric(hitPct, "cache_hit_pct")
		b.ReportMetric(bustsPerTurn, "cache_busts/turn")
		b.ReportMetric(uncachedPerTurn, "uncached_tok/turn")
	}
}

// BenchmarkHarnessSessionPersistenceHotPath measures RunLoop wall-clock overhead spent persisting
// a realistic ~300KB session across a 10-step turn on disk.
func BenchmarkHarnessSessionPersistenceHotPath(b *testing.B) {
	reg := &ToolRegistry{defs: make(map[string]ToolDef), handlers: make(map[string]ToolHandler)}
	reg.Register(ToolDef{
		Name:     "noop_read",
		ReadOnly: true,
	}, func(_ context.Context, _ ToolEnv, _ json.RawMessage) ToolOutput {
		return toolOK("ok")
	})

	baseMsgs := make([]Message, 0, 40)
	for i := 0; i < 20; i++ {
		cid := fmt.Sprintf("hist_%d", i)
		baseMsgs = append(baseMsgs, Message{
			Role: RoleAssistant,
			Content: []ContentBlock{{
				Type:      BlockToolCall,
				ID:        cid,
				Name:      "noop_read",
				Arguments: json.RawMessage(`{"path":"pkg/file.go"}`),
			}},
		})
		baseMsgs = append(baseMsgs, Message{
			Role:       RoleToolResult,
			ToolCallID: cid,
			ToolName:   "noop_read",
			Content:    []ContentBlock{{Type: BlockText, Text: strings.Repeat("func sample() {}\n", 850)}}, // ~14KB each -> ~290KB total
		})
	}

	store := NewSessionStore(b.TempDir())
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		msgs := make([]Message, len(baseMsgs))
		copy(msgs, baseMsgs)
		sess := &Session{
			ID:       fmt.Sprintf("bench-persist-%d", i),
			ThreadID: "t-persist",
			Messages: msgs,
		}
		step := 0
		streamFn := func(_ context.Context, _ LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			step++
			if step >= 10 {
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message: Message{
						Role:    RoleAssistant,
						Content: []ContentBlock{{Type: BlockText, Text: "done"}},
					},
				}, nil
			}
			return &LLMResponse{
				StopReason: StopToolUse,
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{{
						Type:      BlockToolCall,
						ID:        fmt.Sprintf("p_%d", step),
						Name:      "noop_read",
						Arguments: json.RawMessage(fmt.Sprintf(`{"step":%d}`, step)),
					}},
				},
			}, nil
		}

		_, err := RunLoop(context.Background(), LoopConfig{
			Stream:       streamFn,
			BaseRequest:  LLMRequest{Provider: model.ProviderClaude, WireModel: "claude-sonnet-5-5"},
			Registry:     reg,
			AccessMode:   model.AccessFullAccess,
			SessionStore: store,
		}, sess, Message{
			Role:    RoleUser,
			Content: []ContentBlock{{Type: BlockText, Text: "run"}},
		}, nil, LoopCallbacks{})
		if err != nil {
			b.Fatalf("RunLoop failed: %v", err)
		}
	}
}

// BenchmarkHTTPMCPDiscoveryStaleRefresh measures turn-start blocking latency when an HTTP MCP
// discovery cache entry has just crossed the 5-minute freshness TTL against an 80ms MCP gateway.
func BenchmarkHTTPMCPDiscoveryStaleRefresh(b *testing.B) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		time.Sleep(80 * time.Millisecond)
		var body struct {
			ID any `json:"id"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"jsonrpc": "2.0",
			"id":      body.ID,
			"result": map[string]any{
				"tools": []map[string]any{{
					"name":        "search_docs",
					"description": "Search docs",
					"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
				}},
			},
		})
	}))
	defer srv.Close()

	cfg := map[string]MCPServerConfig{
		"morph-plugins": {
			URL:      srv.URL + "/mcp",
			CacheTag: "bench",
		},
	}
	key := mcpDiscoveryCacheKey("morph-plugins", cfg["morph-plugins"])

	// Prime once so we have a valid cached entry.
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()
	_ = DiscoverHTTPMCPServers(context.Background(), cfg, false)

	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		b.StopTimer()
		// Age the cache entry to 6 minutes old (expired past 5m fresh TTL, inside 30m SWR window).
		mcpDiscoveryCacheMu.Lock()
		entry := mcpDiscoveryCache[key]
		entry.expiresAt = time.Now().Add(-1 * time.Minute)
		mcpDiscoveryCache[key] = entry
		mcpDiscoveryCacheMu.Unlock()
		b.StartTimer()

		got := DiscoverHTTPMCPServers(context.Background(), cfg, false)
		if len(got) != 1 || len(got[0].tools) != 1 {
			b.Fatalf("expected 1 cached MCP server, got %d", len(got))
		}
	}
}
