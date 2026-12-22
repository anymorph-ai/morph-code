package agent

import (
	"context"
	"encoding/json"
	"sync/atomic"
	"testing"
)

func TestExecBashProgressLoopSkipsUnchangedOutput(t *testing.T) {
	var progressCalls atomic.Int32
	env := ToolEnv{
		WorkspacePath: t.TempDir(),
		OnProgress: func(stdout, stderr string) {
			progressCalls.Add(1)
		},
	}
	// Prints once immediately, then stays silent for ~1.9s (covering two 800ms progress ticks).
	// Only the first tick (where output length grew from 0 -> 6) should fire OnProgress.
	raw, _ := json.Marshal(map[string]any{
		"command": "printf 'hello\\n'; sleep 1.9",
	})
	out := execBashTool(context.Background(), env, raw)
	if out.IsError {
		t.Fatalf("expected command success, got error: %+v", out)
	}
	if calls := progressCalls.Load(); calls != 1 {
		t.Fatalf("expected exactly 1 progress emit for unchanged output across multiple 800ms ticks, got %d", calls)
	}
}
