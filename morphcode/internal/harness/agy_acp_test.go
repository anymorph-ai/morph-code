package harness

import (
	"context"
	"errors"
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

// fakeAgyForkScript is an agy ACP server that forks sessions, or answers session/fork as an unknown method when
// forkSupported is false, and logs every prompt's session.
func fakeAgyForkScript(logPath string, forkSupported bool) string {
	fork := `printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"agy-fork-1","models":{"currentModelId":"gemini-4-neon-medium","availableModels":[{"modelId":"gemini-4-neon-medium"}]},"modes":{"currentModeId":"default","availableModes":[{"id":"default"},{"id":"plan"}]}}}\n' "$id"`
	if !forkSupported {
		fork = `printf '{"jsonrpc":"2.0","id":%s,"error":{"code":-32601,"message":"Method not found: session/fork"}}\n' "$id"`
	}
	return `#!/bin/sh
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  sid=$(printf '%s' "$line" | sed -n 's/.*"sessionId":"\([^"]*\)".*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"agy-sess-1","models":{"currentModelId":"gemini-4-neon-medium","availableModels":[{"modelId":"gemini-4-neon-medium"}]},"modes":{"currentModeId":"default","availableModes":[{"id":"default"},{"id":"plan"}]}}}\n' "$id"
      ;;
    *'"method":"session/fork"'*)
      echo "fork $sid" >> ` + logPath + `
      ` + fork + `
      ;;
    *'"method":"session/set_model"'*|*'"method":"session/set_mode"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      echo "prompt $sid" >> ` + logPath + `
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"%s","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"from %s"}}}}\n' "$sid" "$sid"
      printf '{"jsonrpc":"2.0","id":%s,"result":{}}\n' "$id"
      ;;
  esac
done
`
}

func TestAgyACPAdapterForksSessionForAnotherThread(t *testing.T) {
	tmp := t.TempDir()
	logPath := filepath.Join(tmp, "calls.log")
	fakeBin := filepath.Join(tmp, "fake-agy")
	writeScript(t, fakeBin, fakeAgyForkScript(logPath, true))
	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()

	turn := func(threadID string) *TurnResult {
		t.Helper()
		res, err := adapter.RunTurn(context.Background(), TurnRequest{
			ThreadID: threadID, WorkspacePath: tmp, DataRoot: tmp, WireModel: "gemini-4-neon-medium", Prompt: "hi",
		}, func(model.StreamEvent) {})
		if err != nil {
			t.Fatalf("RunTurn %s: %v", threadID, err)
		}
		return res
	}
	if res := turn("th-parent"); res.SessionID != "agy-sess-1" {
		t.Fatalf("parent session = %q", res.SessionID)
	}
	forked, err := adapter.ForkThread(context.Background(), TurnRequest{ThreadID: "th-side", WorkspacePath: tmp, DataRoot: tmp}, "agy-sess-1")
	if err != nil || forked != "agy-fork-1" {
		t.Fatalf("ForkThread = %q, %v", forked, err)
	}
	res := turn("th-side")
	if res.SessionID != "agy-fork-1" || res.ResponseText != "from agy-fork-1" {
		t.Fatalf("side turn ran in %q and answered %q, want the fork", res.SessionID, res.ResponseText)
	}
	if log := readLog(t, logPath); !strings.Contains(log, "fork agy-sess-1") || !strings.Contains(log, "prompt agy-fork-1") {
		t.Fatalf("agy calls:\n%s", log)
	}
}

func TestAgyACPAdapterForkUnsupported(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-agy")
	writeScript(t, fakeBin, fakeAgyForkScript(filepath.Join(tmp, "calls.log"), false))
	adapter := NewAgyACPAdapter(fakeBin)
	defer adapter.Close()
	if _, err := adapter.ForkThread(context.Background(), TurnRequest{ThreadID: "th-side", WorkspacePath: tmp, DataRoot: tmp}, "agy-sess-1"); !errors.Is(err, ErrForkUnsupported) {
		t.Fatalf("ForkThread error = %v, want ErrForkUnsupported", err)
	}
}

func TestMarkCodexEphemeralOnlyForSideChats(t *testing.T) {
	params := map[string]any{}
	markCodexEphemeral(params, TurnRequest{}, true)
	if len(params) != 0 {
		t.Fatalf("regular thread params = %v, want none added", params)
	}
	markCodexEphemeral(params, TurnRequest{SideChat: true}, false)
	if params["ephemeral"] != true || params["excludeTurns"] != nil {
		t.Fatalf("side thread/start params = %v", params)
	}
	fork := map[string]any{}
	markCodexEphemeral(fork, TurnRequest{SideChat: true}, true)
	// Codex refuses an ephemeral fork that would return its turns.
	if fork["ephemeral"] != true || fork["excludeTurns"] != true {
		t.Fatalf("side thread/fork params = %v", fork)
	}
}
