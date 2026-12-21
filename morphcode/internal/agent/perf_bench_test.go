package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func buildBenchWorkspace(b *testing.B, fileCount int) string {
	b.Helper()
	dir := b.TempDir()
	_ = os.WriteFile(filepath.Join(dir, ".gitignore"), []byte("*.log\nvendor/\n"), 0o644)
	_ = os.WriteFile(filepath.Join(dir, "AGENTS.md"), []byte("# Workspace\nFollow Go conventions.\n"), 0o644)
	var body strings.Builder
	for l := 0; l < 120; l++ {
		fmt.Fprintf(&body, "func helperLine_%d(x int) int { return x * %d }\n", l, l+1)
	}
	baseContent := body.String()
	for i := 0; i < fileCount; i++ {
		sub := filepath.Join(dir, fmt.Sprintf("pkg%02d", i%10))
		_ = os.MkdirAll(sub, 0o755)
		content := baseContent
		if i%25 == 0 {
			content += "const MorphHarnessNeedle = \"fast-go-engine\"\n"
		}
		_ = os.WriteFile(filepath.Join(sub, fmt.Sprintf("file_%03d.go", i)), []byte(content), 0o644)
	}
	return dir
}

func BenchmarkGrepLiteral(b *testing.B) {
	ws := buildBenchWorkspace(b, 200)
	rawArgs, _ := json.Marshal(map[string]any{
		"pattern": "MorphHarnessNeedle",
		"literal": true,
	})
	env := ToolEnv{WorkspacePath: ws}
	ctx := context.Background()
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		out := execGrepTool(ctx, env, rawArgs)
		if out.IsError {
			b.Fatalf("grep failed: %s", out.Text())
		}
	}
}

func BenchmarkBuildSystemPrompt(b *testing.B) {
	ws := buildBenchWorkspace(b, 5)
	opts := SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessFullAccess,
	}
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		_ = BuildSystemPrompt(opts)
	}
}

func BenchmarkParseAnthropicSSE(b *testing.B) {
	var sse bytes.Buffer
	sse.WriteString("event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"model\":\"claude-sonnet-5-5\",\"usage\":{\"input_tokens\":500}}}\n\n")
	sse.WriteString("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n")
	for i := 0; i < 200; i++ {
		sse.WriteString("event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hello world token \"}}\n\n")
	}
	sse.WriteString("event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":200}}\n\n")
	payload := sse.Bytes()
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		_, err := parseAnthropicSSE(bytes.NewReader(payload), model.ProviderClaude, "claude-sonnet-5-5", true, StreamCallbacks{})
		if err != nil {
			b.Fatal(err)
		}
	}
}
