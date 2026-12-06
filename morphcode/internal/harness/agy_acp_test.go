package harness

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestAgyACPAdapterTurnAndModelDiscovery(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-agy")
	script := `#!/bin/sh
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"agy-sess-1","models":{"currentModelId":"gemini-4-neon-medium","availableModels":[{"modelId":"gemini-4-neon-low"},{"modelId":"gemini-4-neon-medium"},{"modelId":"gemini-4-neon-high"}]},"modes":{"currentModeId":"default","availableModes":[{"id":"default"},{"id":"plan"},{"id":"auto"}]}}}\n' "$id"
      ;;
    *'"method":"session/set_model"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
      ;;
    *'"method":"session/set_mode"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-sess-1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"Inspecting repo"}}}}\n'
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-sess-1","update":{"sessionUpdate":"tool_call","toolCallId":"tc-1","name":"read_file","kind":"read","title":"Read main.go","status":"completed"}}}\n'
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"agy-sess-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello from official agy ACP."}}}}\n'
      printf '{"jsonrpc":"2.0","id":%s,"result":{"usage":{"inputTokens":120,"outputTokens":40,"totalTokens":160}}}\n' "$id"
      ;;
  esac
done
`
	if err := os.WriteFile(fakeBin, []byte(script), 0o755); err != nil {
		t.Fatalf("write fake agy: %v", err)
	}

	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()

	var events []model.StreamEvent
	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		ThreadID:        "th-agy-1",
		WorkspacePath:   tmp,
		DataRoot:        tmp,
		WireModel:       "gemini-4-neon-medium",
		ReasoningEffort: model.EffortHigh,
		AccessMode:      model.AccessFullAccess,
		Prompt:          "Say hello",
	}, func(ev model.StreamEvent) {
		events = append(events, ev)
	})
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}
	if res.ResponseText != "Hello from official agy ACP." {
		t.Fatalf("unexpected response text: %q", res.ResponseText)
	}
	if res.ActualModelID != "agy/gemini-4-neon-high" {
		t.Fatalf("expected effort-resolved model agy/gemini-4-neon-high, got %q", res.ActualModelID)
	}
	if res.SessionID != "agy-sess-1" {
		t.Fatalf("unexpected session id: %q", res.SessionID)
	}
	avail := adapter.AvailableModels()
	if len(avail) != 3 {
		t.Fatalf("expected 3 discovered models, got %v", avail)
	}
	var sawThinking, sawTool, sawDelta bool
	for _, ev := range events {
		switch ev.Type {
		case "thinking":
			if strings.Contains(ev.Delta, "Inspecting") {
				sawThinking = true
			}
		case "tool_call":
			sawTool = true
		case "delta":
			if strings.Contains(ev.Delta, "Hello from official agy ACP") {
				sawDelta = true
			}
		}
	}
	if !sawThinking || !sawTool || !sawDelta {
		t.Fatalf("missing streamed events: thinking=%v tool=%v delta=%v", sawThinking, sawTool, sawDelta)
	}
}
