package harness

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestCodexReasoningExclusionConfigAndMidTurnCompaction(t *testing.T) {
	tmp := t.TempDir()
	logPath := filepath.Join(tmp, "codex_compact.log")
	fakeBin := filepath.Join(tmp, "fake-codex-compact")
	writeScript(t, fakeBin, `#!/bin/sh
rpc_log="`+logPath+`"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -E 's/.*"id":([0-9]+).*/\1/')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"userAgent":"fake-codex"}}\n' "$id"
      ;;
    *'"method":"thread/start"'*)
      printf 'THREAD_START %s\n' "$line" >> "$rpc_log"
      printf '{"jsonrpc":"2.0","id":%s,"result":{"thread":{"id":"cthr-1"}}}\n' "$id"
      ;;
    *'"method":"turn/start"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"turn":{"id":"cturn-1","status":"inProgress"}}}\n' "$id"
      # Before compaction: 200k input + 30k output (25k reasoning) -> active context 205k (not 230k).
      printf '{"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{"threadId":"cthr-1","tokenUsage":{"total":{"totalTokens":230000,"inputTokens":200000,"cachedInputTokens":150000,"outputTokens":30000,"reasoningOutputTokens":25000},"last":{"totalTokens":230000,"inputTokens":200000,"cachedInputTokens":150000,"outputTokens":30000,"reasoningOutputTokens":25000},"modelContextWindow":272000}}}\n'
      printf '{"jsonrpc":"2.0","method":"item/started","params":{"threadId":"cthr-1","item":{"id":"cmp-1","type":"contextCompaction"}}}\n'
      printf '{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"cthr-1","item":{"id":"cmp-1","type":"contextCompaction"}}}\n'
      # After compaction: 32k input + 10k output (9k reasoning) -> active context 33k.
      printf '{"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{"threadId":"cthr-1","tokenUsage":{"total":{"totalTokens":272000,"inputTokens":232000,"cachedInputTokens":160000,"outputTokens":40000,"reasoningOutputTokens":34000},"last":{"totalTokens":42000,"inputTokens":32000,"cachedInputTokens":10000,"outputTokens":10000,"reasoningOutputTokens":9000},"modelContextWindow":272000}}}\n'
      printf '{"jsonrpc":"2.0","method":"item/completed","params":{"threadId":"cthr-1","item":{"id":"msg-1","type":"agentMessage","text":"Compacted cleanly."}}}\n'
      printf '{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"cthr-1","turn":{"id":"cturn-1","status":"completed"}}}\n'
      ;;
  esac
done
`)
	adapter := NewCodexAppServerAdapter(fakeBin)
	defer adapter.Close()
	if !adapter.HasNativeAutoCompact() {
		t.Fatal("Codex adapter must report native auto-compaction")
	}

	enabled := true
	req := TurnRequest{
		MemberID: "local", ThreadID: "th-codex-cmp", WorkspacePath: tmp, DataRoot: tmp,
		WireModel: "gpt-6.2-sol", Prompt: "refactor",
		AutoCompactEnabled: &enabled, AutoCompactTokens: 500_000,
	}

	var mu sync.Mutex
	var compactionEvents []model.StreamEvent
	var usageEvents []model.TokenUsage
	emit := func(ev model.StreamEvent) {
		mu.Lock()
		defer mu.Unlock()
		if ev.Type == "compaction" {
			compactionEvents = append(compactionEvents, ev)
		}
		if ev.Type == "token_usage" && ev.Usage != nil {
			usageEvents = append(usageEvents, *ev.Usage)
		}
	}

	res, err := adapter.RunTurn(context.Background(), req, emit)
	if err != nil {
		t.Fatal(err)
	}
	log := readLog(t, logPath)
	if !strings.Contains(log, `"model_auto_compact_token_limit":500000`) || strings.Contains(log, "model_post_turn_compact_threshold_percent") {
		t.Fatalf("expected Codex auto-compact token limit forwarded in thread/start config, got:\n%s", log)
	}
	if res.Usage == nil || res.Usage.ContextTokens != 33_000 || res.Usage.ReasoningTokens != 34_000 {
		t.Fatalf("expected post-compaction ContextTokens=33000 (excluding 9000 reasoning) and ReasoningTokens=34000, got %+v", res.Usage)
	}
	if len(usageEvents) < 2 || usageEvents[0].ContextTokens != 205_000 {
		t.Fatalf("expected first usage event ContextTokens=205000 (excluding 25000 reasoning), got %+v", usageEvents)
	}
	if len(compactionEvents) < 3 {
		t.Fatalf("expected running, completed, and post-token-updated compaction events, got %d: %+v", len(compactionEvents), compactionEvents)
	}
	if compactionEvents[0].Block == nil || compactionEvents[0].Block.Status != "running" {
		t.Fatalf("expected first compaction event running, got %+v", compactionEvents[0])
	}
	lastCmp := compactionEvents[len(compactionEvents)-1].Block
	if lastCmp == nil || lastCmp.Kind != model.BlockCompaction || lastCmp.Status != "ok" || lastCmp.Compaction == nil {
		t.Fatalf("expected final compaction block with metadata, got %+v", lastCmp)
	}
	if lastCmp.Compaction.PreTokens != 205_000 || lastCmp.Compaction.PostTokens != 33_000 || !lastCmp.Compaction.Native {
		t.Fatalf("expected PreTokens=205000 PostTokens=33000 Native=true, got %+v", lastCmp.Compaction)
	}
}

func TestClaudeNativeCompactionEnvEventsAndManualCompact(t *testing.T) {
	tmp := t.TempDir()
	logPath := filepath.Join(tmp, "claude_compact.log")
	fakeBin := filepath.Join(tmp, "fake-claude-compact")
	writeScript(t, fakeBin, `#!/bin/sh
log="`+logPath+`"
printf 'ARGS: %s\n' "$*" >> "$log"
printf 'WINDOW=%s PCT=%s DISABLE=%s\n' "$CLAUDE_CODE_AUTO_COMPACT_WINDOW" "$CLAUDE_AUTOCOMPACT_PCT_OVERRIDE" "$DISABLE_AUTO_COMPACT" >> "$log"
case "$*" in
  *"/compact"*)
    printf '{"type":"system","session_id":"csess-1","subtype":"status","status":"compacting"}\n'
    printf '{"type":"system","session_id":"csess-1","subtype":"compact_boundary","compact_metadata":{"trigger":"manual","pre_tokens":180000}}\n'
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"Compacted"}],"usage":{"input_tokens":400,"cache_read_input_tokens":28000,"cache_creation_input_tokens":600,"output_tokens":120}}}\n'
    printf '{"type":"result","session_id":"csess-1","is_error":false,"result":"Compacted","usage":{"input_tokens":400,"cache_read_input_tokens":28000,"cache_creation_input_tokens":600,"output_tokens":120},"modelUsage":{"claude-opus-5-5":{"contextWindow":1000000}}}\n'
    ;;
  *)
    printf '{"type":"system","session_id":"csess-1"}\n'
    printf '{"type":"system","session_id":"csess-1","subtype":"status","status":"compacting"}\n'
    printf '{"type":"system","session_id":"csess-1","subtype":"compact_boundary","compact_metadata":{"trigger":"auto","pre_tokens":840000}}\n'
    printf '{"type":"assistant","message":{"content":[{"type":"text","text":"Done"}],"usage":{"input_tokens":500,"cache_read_input_tokens":42000,"cache_creation_input_tokens":500,"output_tokens":12000}}}\n'
    printf '{"type":"result","session_id":"csess-1","is_error":false,"result":"Done","usage":{"input_tokens":500,"cache_read_input_tokens":42000,"cache_creation_input_tokens":500,"output_tokens":12000},"modelUsage":{"claude-opus-5-5":{"contextWindow":1000000}}}\n'
    ;;
esac
`)
	adapter := NewClaudeCLIAdapter(fakeBin)
	if !adapter.HasNativeAutoCompact() {
		t.Fatal("Claude adapter must report native auto-compaction")
	}

	enabled := true
	req := TurnRequest{
		MemberID: "local", ThreadID: "th-claude-cmp", WorkspacePath: tmp, DataRoot: tmp,
		WireModel: "claude-opus-5-5", Prompt: "keep going",
		AutoCompactEnabled: &enabled, AutoCompactTokens: 500_000,
	}
	var cmpBlocks []model.TurnBlock
	res, err := adapter.RunTurn(context.Background(), req, func(ev model.StreamEvent) {
		if ev.Type == "compaction" && ev.Block != nil {
			cmpBlocks = append(cmpBlocks, *ev.Block)
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	if res.Usage == nil || res.Usage.ContextTokens != 43_000 {
		t.Fatalf("expected post-compaction input context 43000 (excluding 12000 output/thinking), got %+v", res.Usage)
	}
	if len(cmpBlocks) < 3 {
		t.Fatalf("expected running, compact_boundary, and post-token update compaction blocks, got %+v", cmpBlocks)
	}
	if cmpBlocks[0].Status != "running" {
		t.Fatalf("expected running compaction block first, got %+v", cmpBlocks[0])
	}
	last := cmpBlocks[len(cmpBlocks)-1]
	if last.Status != "ok" || last.Compaction == nil || last.Compaction.Trigger != "auto" || last.Compaction.PreTokens != 840_000 || last.Compaction.PostTokens != 43_000 {
		t.Fatalf("unexpected Claude compaction block: %+v", last)
	}

	// Manual /compact uses native `--resume csess-1` and returns updated usage without resetting the session.
	disabled := false
	compactReq := req
	compactReq.Prompt = ""
	compactReq.AutoCompactEnabled = &disabled
	compactRes, err := adapter.Compact(context.Background(), compactReq)
	if err != nil {
		t.Fatal(err)
	}
	if compactRes == nil || compactRes.PreTokens != 180_000 || compactRes.PostTokens != 29_000 || compactRes.Usage == nil || compactRes.Usage.ContextTokens != 29_000 {
		t.Fatalf("unexpected Claude native CompactResult: %+v", compactRes)
	}
	log := readLog(t, logPath)
	if !strings.Contains(log, "WINDOW=500000 PCT= DISABLE=\n") || !strings.Contains(log, "WINDOW= PCT= DISABLE=1") {
		t.Fatalf("expected official Claude auto-compact env vars, got:\n%s", log)
	}
	if !strings.Contains(log, "--resume csess-1") || !strings.Contains(log, "-p /compact") {
		t.Fatalf("expected native /compact sent over --resume csess-1, got:\n%s", log)
	}

	// A thread with no session yet reports ErrCompactUnsupported.
	none := req
	none.ThreadID = "th-no-session"
	if _, err := adapter.Compact(context.Background(), none); !errors.Is(err, ErrCompactUnsupported) {
		t.Fatalf("expected ErrCompactUnsupported for sessionless thread, got %v", err)
	}
}

func TestDeepSeekUsageExcludesReasoningAndHasNoNativeAutoCompact(t *testing.T) {
	var body map[string]any
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: {\"model\":\"deepseek-v4.1-flash-eco\",\"choices\":[{\"delta\":{\"reasoning_content\":\"chain of thought\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"model\":\"deepseek-v4.1-flash-eco\",\"choices\":[{\"delta\":{\"content\":\"Final answer\"}}]}\n\n")
		fmt.Fprint(w, "data: {\"model\":\"deepseek-v4.1-flash-eco\",\"choices\":[],\"usage\":{\"prompt_tokens\":10000,\"completion_tokens\":6000,\"total_tokens\":16000,\"prompt_cache_hit_tokens\":4000,\"completion_tokens_details\":{\"reasoning_tokens\":5500}}}\n\n")
		fmt.Fprint(w, "data: [DONE]\n\n")
	}))
	defer upstream.Close()

	adapter := NewDeepSeekAdapter()
	orch := &Orchestrator{Adapters: map[model.Provider]Adapter{model.ProviderDeepSeek: adapter}}
	if orch.HasNativeAutoCompact(model.ProviderDeepSeek) {
		t.Fatal("DeepSeek HTTP adapter must not report native CLI auto-compaction")
	}

	var usageEvents []model.TokenUsage
	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID: "th-ds-usage", Prompt: "solve", BaseURL: upstream.URL,
	}, func(ev model.StreamEvent) {
		if ev.Type == "token_usage" && ev.Usage != nil {
			usageEvents = append(usageEvents, *ev.Usage)
		}
	})
	if err != nil {
		t.Fatal(err)
	}
	// ContextTokens = prompt_tokens(10000) + visible completion(6000 - 5500 = 500) = 10500.
	if res.Usage == nil || res.Usage.ContextTokens != 10_500 || res.Usage.ReasoningTokens != 5_500 || res.Usage.CacheReadTokens != 4_000 {
		t.Fatalf("unexpected DeepSeek usage: %+v", res.Usage)
	}
	if len(usageEvents) != 1 || usageEvents[0].ContextTokens != 10_500 {
		t.Fatalf("expected token_usage SSE emitted for DeepSeek, got %+v", usageEvents)
	}
}
