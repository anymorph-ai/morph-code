package harness

import (
	"context"
	"path/filepath"
	"sync"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A Claude turn is measured against the window the CLI reports for its model. Morph's own table lags the models:
// it once gave Sonnet 5.5 200k while the CLI runs it at 1M, so threads compacted at 170k instead of 850k.
func TestClaudeMeasuresContextAgainstTheWindowTheCLIReports(t *testing.T) {
	cases := []struct {
		name       string
		wireModel  string
		modelUsage string // the result event's modelUsage object, "" for a result that has none
		want       int64
	}{
		{
			name:       "the reported window wins over the table",
			wireModel:  "claude-sonnet-5-5",
			modelUsage: `{"claude-sonnet-5-5":{"contextWindow":2000000,"maxOutputTokens":128000}}`,
			want:       2_000_000,
		},
		{
			name:       "the turn's own model is picked among several",
			wireModel:  "claude/claude-opus-5-5",
			modelUsage: `{"claude-haiku-5-5":{"contextWindow":500000},"claude-opus-5-5":{"contextWindow":1000000}}`,
			want:       1_000_000,
		},
		{
			name:       "a [1m] key still names the model",
			wireModel:  "claude-sonnet-4-5[1m]",
			modelUsage: `{"claude-sonnet-4-5[1m]":{"contextWindow":1000000}}`,
			want:       1_000_000,
		},
		{
			name:       "a single entry under the model's resolved name is the turn's model",
			wireModel:  "sonnet",
			modelUsage: `{"claude-sonnet-5-5":{"contextWindow":1000000}}`,
			want:       1_000_000,
		},
		{
			name:       "several entries and none is the turn's model: the table decides",
			wireModel:  "sonnet",
			modelUsage: `{"claude-haiku-5-5":{"contextWindow":1000000},"claude-opus-5-5":{"contextWindow":1000000}}`,
			want:       200_000,
		},
		{
			name:       "a zero window is not a window: the table decides",
			wireModel:  "claude-sonnet-4-5",
			modelUsage: `{"claude-sonnet-4-5":{"contextWindow":0}}`,
			want:       200_000,
		},
		{
			name:       "a result without modelUsage: the table decides",
			wireModel:  "claude-sonnet-5-5",
			modelUsage: "",
			want:       1_000_000,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			tmp := t.TempDir()
			modelUsageField := ""
			if tc.modelUsage != "" {
				modelUsageField = `,"modelUsage":` + tc.modelUsage
			}
			fakeBin := filepath.Join(tmp, "fake-claude-window")
			writeScript(t, fakeBin, `#!/bin/sh
cat <<'EOF'
{"type":"system","session_id":"win-sess"}
{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}],"usage":{"input_tokens":5,"cache_read_input_tokens":80000,"cache_creation_input_tokens":172,"output_tokens":3}}}
{"type":"result","session_id":"win-sess","is_error":false,"result":"OK","usage":{"input_tokens":5,"output_tokens":3,"cache_read_input_tokens":80000,"cache_creation_input_tokens":172}`+modelUsageField+`}
EOF
`)
			var mu sync.Mutex
			var events []model.StreamEvent
			emit := func(ev model.StreamEvent) {
				if ev.Type == "token_usage" {
					mu.Lock()
					events = append(events, ev)
					mu.Unlock()
				}
			}
			req := TurnRequest{
				MemberID: "local", ThreadID: "th-window", WorkspacePath: tmp, DataRoot: tmp,
				Prompt: "hello", WireModel: tc.wireModel,
			}
			res, err := NewClaudeCLIAdapter(fakeBin).RunTurn(context.Background(), req, emit)
			if err != nil || res == nil || res.Usage == nil {
				t.Fatalf("run failed: %+v %v", res, err)
			}
			if res.Usage.ContextTokens != 80_177 {
				t.Fatalf("context tokens = %d, want the last call's input context 80177 (excluding output/thinking)", res.Usage.ContextTokens)
			}
			if res.Usage.ContextWindow != tc.want {
				t.Fatalf("context window = %d, want %d", res.Usage.ContextWindow, tc.want)
			}
			mu.Lock()
			defer mu.Unlock()
			if len(events) == 0 {
				t.Fatal("expected token_usage events")
			}
			if last := events[len(events)-1]; last.Usage == nil || last.Usage.ContextWindow != tc.want {
				t.Fatalf("the last token_usage event must carry window %d, got %+v", tc.want, last.Usage)
			}
		})
	}
}

func TestClaudeContextTokensExcludeThinkingOutput(t *testing.T) {
	tmp := t.TempDir()
	fakeBin := filepath.Join(tmp, "fake-claude-thinking-usage")
	writeScript(t, fakeBin, `#!/bin/sh
cat <<'EOF'
{"type":"system","session_id":"think-sess"}
{"type":"assistant","message":{"content":[{"type":"thinking","thinking":"deep reasoning"},{"type":"text","text":"answer"}],"usage":{"input_tokens":1000,"cache_read_input_tokens":50000,"cache_creation_input_tokens":2000,"output_tokens":45000}}}
{"type":"result","session_id":"think-sess","is_error":false,"result":"answer","usage":{"input_tokens":1000,"cache_read_input_tokens":50000,"cache_creation_input_tokens":2000,"output_tokens":45000},"modelUsage":{"claude-opus-5-5":{"contextWindow":1000000}}}
EOF
`)
	req := TurnRequest{
		MemberID: "local", ThreadID: "th-think", WorkspacePath: tmp, DataRoot: tmp,
		Prompt: "analyze", WireModel: "claude-opus-5-5",
	}
	res, err := NewClaudeCLIAdapter(fakeBin).RunTurn(context.Background(), req, nil)
	if err != nil || res == nil || res.Usage == nil {
		t.Fatalf("run failed: %+v %v", res, err)
	}
	// ContextTokens must count prompt input occupancy (input + cache_read + cache_creation = 53,000),
	// not output_tokens (which includes extended thinking tokens dropped on subsequent turns).
	if res.Usage.ContextTokens != 53_000 {
		t.Fatalf("context tokens = %d, want 53000 (excluding 45000 output/thinking tokens)", res.Usage.ContextTokens)
	}
	if res.Usage.OutputTokens != 45_000 {
		t.Fatalf("output tokens = %d, want 45000 preserved for billing/display", res.Usage.OutputTokens)
	}
}
