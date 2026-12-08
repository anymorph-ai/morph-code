package harness

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestExtractAgyWarningError(t *testing.T) {
	cases := []struct {
		name  string
		input string
		want  string
		ok    bool
	}{
		{
			name:  "not found 404",
			input: "⚠ NOT_FOUND (code 404): Requested entity was not found.",
			want:  "NOT_FOUND (code 404): Requested entity was not found.",
			ok:    true,
		},
		{
			name:  "resource exhausted 429 with variation selector",
			input: "⚠️ RESOURCE_EXHAUSTED (code 429): Quota exceeded for project.",
			want:  "RESOURCE_EXHAUSTED (code 429): Quota exceeded for project.",
			ok:    true,
		},
		{
			name:  "unavailable 503",
			input: "⚠ UNAVAILABLE (code 503): The service is currently unavailable.",
			want:  "UNAVAILABLE (code 503): The service is currently unavailable.",
			ok:    true,
		},
		{
			name:  "unauthenticated 401",
			input: "⚠ UNAUTHENTICATED (code 401): Credentials expired.",
			want:  "UNAUTHENTICATED (code 401): Credentials expired.",
			ok:    true,
		},
		{
			name:  "normal warning prose is not an upstream error",
			input: "⚠ Note: back up your config file before continuing.",
			want:  "",
			ok:    false,
		},
		{
			name:  "multiline assistant note mentioning 404 is not an upstream banner",
			input: "⚠ Warning\nPrevious log had NOT_FOUND (code 404).",
			want:  "",
			ok:    false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, ok := extractAgyWarningError(tc.input)
			if ok != tc.ok || got != tc.want {
				t.Fatalf("extractAgyWarningError(%q) = (%q, %v), want (%q, %v)", tc.input, got, ok, tc.want, tc.ok)
			}
		})
	}
}

func TestAgyACPAdapterRetriesMidTurn404WarningInSameSession(t *testing.T) {
	origDelay := agyTransientRetryDelay
	agyTransientRetryDelay = time.Millisecond
	t.Cleanup(func() { agyTransientRetryDelay = origDelay })

	tmp := t.TempDir()
	countFile := filepath.Join(tmp, "prompt-count.txt")
	rpcLog := filepath.Join(tmp, "rpc.log")
	fakeBin := filepath.Join(tmp, "fake-agy")
	script := `#!/bin/sh
count_file="` + countFile + `"
rpc_log="` + rpcLog + `"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-mid-404","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-neon-high"}]},"modes":{"currentModeId":"auto"}}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$rpc_log"
      n=0
      if [ -f "$count_file" ]; then n=$(cat "$count_file"); fi
      n=$((n + 1))
      printf '%d' "$n" > "$count_file"
      if [ "$n" -eq 1 ]; then
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-mid-404","update":{"sessionUpdate":"tool_call","toolCallId":"tc-1","name":"read_file","title":"Read AGENTS.md","status":"completed"}}}\n'
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-mid-404","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"⚠ NOT_FOUND (code 404): Requested entity was not found."}}}}\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
      else
        printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-mid-404","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Recovered mid-turn cleanly."}}}}\n'
        printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn","usage":{"totalTokens":1234}}}\n' "$id"
      fi
      ;;
  esac
done
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()

	var deltas []string
	var toolCalls int
	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID:      "th-mid-404",
		WorkspacePath: tmp,
		DataRoot:      tmp,
		Prompt:        "implement feature",
		WireModel:     "gemini-4-neon-high",
		AccessMode:    model.AccessFullAccess,
	}, func(ev model.StreamEvent) {
		switch ev.Type {
		case "delta":
			deltas = append(deltas, ev.Delta)
		case "tool_call":
			toolCalls++
		}
	})
	if err != nil {
		t.Fatalf("expected mid-turn 404 to recover in-session, got err=%v", err)
	}
	if res == nil || res.ResponseText != "Recovered mid-turn cleanly." {
		t.Fatalf("unexpected result after recovery: %+v", res)
	}
	if toolCalls != 1 {
		t.Fatalf("expected 1 preserved tool_call event, got %d", toolCalls)
	}
	joinedDeltas := strings.Join(deltas, "")
	if strings.Contains(joinedDeltas, "NOT_FOUND") || strings.Contains(joinedDeltas, "⚠") {
		t.Fatalf("warning error banner must not leak into streamed deltas, got %q", joinedDeltas)
	}
	rpcBytes, err := os.ReadFile(rpcLog)
	if err != nil {
		t.Fatal(err)
	}
	lines := strings.Split(strings.TrimSpace(string(rpcBytes)), "\n")
	if len(lines) != 2 {
		t.Fatalf("expected 2 session/prompt calls (initial + continuation retry), got %d:\n%s", len(lines), string(rpcBytes))
	}
	if !strings.Contains(lines[1], `"sessionId":"sess-mid-404"`) || !strings.Contains(lines[1], "Do not repeat already-completed tool calls") {
		t.Fatalf("expected retry on same sessionId with continuation prompt, got: %s", lines[1])
	}
}

func TestAgyACPAdapterReusedSession404CreatesFreshSessionOnRetry(t *testing.T) {
	origDelay := agyTransientRetryDelay
	agyTransientRetryDelay = time.Millisecond
	t.Cleanup(func() { agyTransientRetryDelay = origDelay })

	tmp := t.TempDir()
	sessCountFile := filepath.Join(tmp, "sess-count.txt")
	rpcLog := filepath.Join(tmp, "rpc.log")
	fakeBin := filepath.Join(tmp, "fake-agy-reuse")
	script := `#!/bin/sh
sess_file="` + sessCountFile + `"
rpc_log="` + rpcLog + `"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      s=0
      if [ -f "$sess_file" ]; then s=$(cat "$sess_file"); fi
      s=$((s + 1))
      printf '%d' "$s" > "$sess_file"
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-%d","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-neon-high"}]},"modes":{"currentModeId":"auto"}}}\n' "$id" "$s"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$rpc_log"
      case "$line" in
        *'"turn-2"'*'"sessionId":"sess-1"'*)
          printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"⚠ NOT_FOUND (code 404): Requested entity was not found."}}}}\n'
          printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
          ;;
        *'"sessionId":"sess-2"'*)
          printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-2","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Fresh session ok"}}}}\n'
          printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
          ;;
        *)
          printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"First turn ok"}}}}\n'
          printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
          ;;
      esac
      ;;
  esac
done
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()

	if _, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID:      "th-reuse",
		WorkspacePath: tmp,
		DataRoot:      tmp,
		Prompt:        "turn-1",
		WireModel:     "gemini-4-neon-high",
		AccessMode:    model.AccessFullAccess,
	}, nil); err != nil {
		t.Fatalf("turn-1 failed: %v", err)
	}

	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID:       "th-reuse",
		WorkspacePath:  tmp,
		DataRoot:       tmp,
		Prompt:         "turn-2",
		HistorySummary: "User: turn-1\nAssistant: First turn ok",
		WireModel:      "gemini-4-neon-high",
		AccessMode:     model.AccessFullAccess,
	}, nil)
	if err != nil {
		t.Fatalf("turn-2 expected fresh-session recovery, got err=%v", err)
	}
	if res.ResponseText != "Fresh session ok" || res.SessionID != "sess-2" {
		t.Fatalf("expected fresh session sess-2 recovery, got %+v", res)
	}
	rpcBytes, _ := os.ReadFile(rpcLog)
	if !strings.Contains(string(rpcBytes), "First turn ok") {
		t.Fatalf("expected fresh session retry to include HistorySummary, got:\n%s", string(rpcBytes))
	}
}

func TestAgyACPAdapterDoesNotRetry429WarningInSession(t *testing.T) {
	origDelay := agyTransientRetryDelay
	agyTransientRetryDelay = time.Millisecond
	t.Cleanup(func() { agyTransientRetryDelay = origDelay })

	tmp := t.TempDir()
	rpcLog := filepath.Join(tmp, "rpc.log")
	fakeBin := filepath.Join(tmp, "fake-agy-429")
	script := `#!/bin/sh
rpc_log="` + rpcLog + `"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-429","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-neon-high"}]},"modes":{"currentModeId":"auto"}}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$rpc_log"
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-429","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"⚠ RESOURCE_EXHAUSTED (code 429): Quota exceeded."}}}}\n'
      printf '{"jsonrpc":"2.0","id":%s,"result":{"stopReason":"end_turn"}}\n' "$id"
      ;;
  esac
done
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}

	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()

	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID:      "th-429",
		WorkspacePath: tmp,
		DataRoot:      tmp,
		Prompt:        "hello",
		WireModel:     "gemini-4-neon-high",
		AccessMode:    model.AccessFullAccess,
	}, nil)
	if err == nil {
		t.Fatalf("expected error on 429 warning banner, got nil (res=%+v)", res)
	}
	if res == nil || !res.RateLimited {
		t.Fatalf("expected RateLimited=true, got %+v", res)
	}
	rpcBytes, _ := os.ReadFile(rpcLog)
	lines := strings.Split(strings.TrimSpace(string(rpcBytes)), "\n")
	if len(lines) != 1 {
		t.Fatalf("expected 429 warning NOT to retry in-session, got %d prompt calls", len(lines))
	}
}
