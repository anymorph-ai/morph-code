package harness

import (
	"context"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestClaudePersistentWarmWorkerReusesProcessAcrossTurns(t *testing.T) {
	tmp := t.TempDir()
	spawnLog := filepath.Join(tmp, "spawns.log")
	fakeBin := filepath.Join(tmp, "fake-claude-warm")

	// Simulates a 120ms cold start on process launch, then serves multiple stream-json turns over stdin.
	writeScript(t, fakeBin, `#!/bin/sh
printf 'SPAWN %s\n' "$*" >> "`+spawnLog+`"
sleep 0.12
n=0
while IFS= read -r line; do
  n=$((n + 1))
  printf '{"type":"system","session_id":"warm-sess-1"}\n'
  printf '{"type":"result","session_id":"warm-sess-1","is_error":false,"result":"TURN_%d"}\n' "$n"
done
printf 'EOF\n' >> "`+spawnLog+`"
`)

	adapter := NewClaudeCLIAdapter(fakeBin)
	defer adapter.Close()

	baseReq := TurnRequest{
		MemberID:      "local",
		ThreadID:      "th-warm-claude",
		WorkspacePath: tmp,
		DataRoot:      tmp,
		WireModel:     "claude-sonnet-4-5",
		AccessMode:    model.AccessDefaultPermissions,
		QuestionHandler: func(context.Context, UserQuestionRequest) (model.QuestionResponse, error) {
			return model.QuestionResponse{}, nil
		},
	}

	// Turn 1: cold spawn (~120ms).
	req1 := baseReq
	req1.Prompt = "first"
	t1 := time.Now()
	res1, err := adapter.RunTurn(context.Background(), req1, nil)
	d1 := time.Since(t1)
	if err != nil || res1.ResponseText != "TURN_1" {
		t.Fatalf("turn 1 failed: res=%+v err=%v", res1, err)
	}

	// Turn 2 & Turn 3: warm reuse (0ms process spawn, same session, much faster than cold start).
	req2 := baseReq
	req2.Prompt = "second"
	t2 := time.Now()
	res2, err := adapter.RunTurn(context.Background(), req2, nil)
	d2 := time.Since(t2)
	if err != nil || res2.ResponseText != "TURN_2" {
		t.Fatalf("turn 2 failed: res=%+v err=%v", res2, err)
	}

	req3 := baseReq
	req3.Prompt = "third"
	t3 := time.Now()
	res3, err := adapter.RunTurn(context.Background(), req3, nil)
	d3 := time.Since(t3)
	if err != nil || res3.ResponseText != "TURN_3" {
		t.Fatalf("turn 3 failed: res=%+v err=%v", res3, err)
	}

	logText := readLog(t, spawnLog)
	if got := strings.Count(logText, "SPAWN "); got != 1 {
		t.Fatalf("expected 1 warm spawn across 3 turns, got %d:\n%s", got, logText)
	}
	if d2 >= 100*time.Millisecond || d3 >= 100*time.Millisecond {
		t.Fatalf("expected warm turns < 100ms (cold was %v), got turn2=%v turn3=%v", d1, d2, d3)
	}
	t.Logf("claude warm worker: turn1_cold=%v turn2_warm=%v turn3_warm=%v", d1, d2, d3)

	// Switching model must retire old warm worker and respawn with --resume warm-sess-1.
	req4 := baseReq
	req4.WireModel = "claude-opus-4-5"
	req4.Prompt = "switch model"
	res4, err := adapter.RunTurn(context.Background(), req4, nil)
	if err != nil || res4.ResponseText != "TURN_1" {
		t.Fatalf("turn 4 (model switch) failed: res=%+v err=%v", res4, err)
	}
	logText = readLog(t, spawnLog)
	if got := strings.Count(logText, "SPAWN "); got != 2 {
		t.Fatalf("expected 2nd spawn on model switch, got %d:\n%s", got, logText)
	}
	if !strings.Contains(logText, "--resume warm-sess-1") {
		t.Fatalf("expected respawn to resume warm-sess-1:\n%s", logText)
	}

	// ResetThread closes stdin cleanly (EOF).
	adapter.ResetThread("th-warm-claude")
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if strings.Contains(readLog(t, spawnLog), "EOF") {
			return
		}
		time.Sleep(15 * time.Millisecond)
	}
	t.Fatalf("expected EOF in spawn log, got:\n%s", readLog(t, spawnLog))
}
