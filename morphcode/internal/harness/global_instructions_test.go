package harness

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestResolveGlobalInstructionsPriorityAndIsolation(t *testing.T) {
	dataRoot := t.TempDir()
	home := t.TempDir()

	geminiPath := filepath.Join(home, ".gemini", "GEMINI.md")
	if err := os.MkdirAll(filepath.Dir(geminiPath), 0o700); err != nil {
		t.Fatal(err)
	}
	const sharedGuide = "# Team Shared Guide\n- Implementation requests include PR, merge, and deploy.\n"
	if err := os.WriteFile(geminiPath, []byte(sharedGuide), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. LocalOnly with no member AGENTS.md falls back to ambient ~/.gemini/GEMINI.md.
	got := ResolveGlobalInstructions(dataRoot, "hyunjae", true, home)
	if got.Content != sharedGuide || got.SourcePath != geminiPath {
		t.Fatalf("expected ambient ~/.gemini/GEMINI.md fallback, got content=%q source=%q", got.Content, got.SourcePath)
	}

	// 2. Identical content mirrored across ~/.codex/AGENTS.md and ~/.gemini/GEMINI.md is deduplicated.
	codexPath := filepath.Join(home, ".codex", "AGENTS.md")
	if err := os.MkdirAll(filepath.Dir(codexPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(codexPath, []byte(sharedGuide), 0o600); err != nil {
		t.Fatal(err)
	}
	got = ResolveGlobalInstructions(dataRoot, "hyunjae", true, home)
	if strings.Count(got.Content, "# Team Shared Guide") != 1 {
		t.Fatalf("expected identical ambient files to be deduplicated, got:\n%s", got.Content)
	}

	// 3. Distinct ambient files (~/.claude/CLAUDE.md + ~/.gemini/GEMINI.md) are both included.
	claudePath := filepath.Join(home, ".claude", "CLAUDE.md")
	if err := os.MkdirAll(filepath.Dir(claudePath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(claudePath, []byte("# Claude Extra\n- Prefer short diffs.\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	got = ResolveGlobalInstructions(dataRoot, "hyunjae", true, home)
	if !strings.Contains(got.Content, "# Team Shared Guide") || !strings.Contains(got.Content, "# Claude Extra") {
		t.Fatalf("expected distinct ambient files combined, got:\n%s", got.Content)
	}

	// 4. Cloud (!localOnly) MUST NEVER read ambient home files.
	cloudGot := ResolveGlobalInstructions(dataRoot, "hyunjae", false, home)
	if cloudGot.Content != "" || cloudGot.SourcePath != "" {
		t.Fatalf("cloud mode must never read ambient home files, got %+v", cloudGot)
	}

	// 5. Explicit member AGENTS.md takes precedence over ambient files in both local and cloud modes.
	memberPath := filepath.Join(dataRoot, "members", "hyunjae", "AGENTS.md")
	if err := os.MkdirAll(filepath.Dir(memberPath), 0o700); err != nil {
		t.Fatal(err)
	}
	const memberRules = "# Member Override\n- Ship directly.\n"
	if err := os.WriteFile(memberPath, []byte(memberRules), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, localOnly := range []bool{true, false} {
		over := ResolveGlobalInstructions(dataRoot, "hyunjae", localOnly, home)
		if over.Content != memberRules || over.SourcePath != memberPath {
			t.Fatalf("localOnly=%v: expected member override, got %+v", localOnly, over)
		}
	}

	// 6. Explicitly cleared (empty) member AGENTS.md suppresses ambient fallback.
	if err := os.WriteFile(memberPath, []byte(""), 0o600); err != nil {
		t.Fatal(err)
	}
	cleared := ResolveGlobalInstructions(dataRoot, "hyunjae", true, home)
	if cleared.Content != "" || cleared.SourcePath != memberPath {
		t.Fatalf("expected empty member AGENTS.md to suppress ambient fallback, got %+v", cleared)
	}
}

func TestResolveGlobalInstructionsAmbientOverrideAndIsolation(t *testing.T) {
	dataRoot := t.TempDir()
	home := t.TempDir()

	codexOverridePath := filepath.Join(home, ".codex", "AGENTS.override.md")
	if err := os.MkdirAll(filepath.Dir(codexOverridePath), 0o700); err != nil {
		t.Fatal(err)
	}
	const codexOverride = "# Codex Override\n- Prefer explicit failure over fallback.\n"
	if err := os.WriteFile(codexOverridePath, []byte(codexOverride), 0o600); err != nil {
		t.Fatal(err)
	}

	// 1. LocalOnly falls back to ~/.codex/AGENTS.override.md when no other file exists.
	got := ResolveGlobalInstructions(dataRoot, "aaron", true, home)
	if got.Content != codexOverride || got.SourcePath != codexOverridePath {
		t.Fatalf("expected ~/.codex/AGENTS.override.md fallback, got content=%q source=%q", got.Content, got.SourcePath)
	}

	// 2. Combines ~/.agents/AGENTS.override.md, ~/.codex/AGENTS.md, and ~/.codex/AGENTS.override.md in order and deduplicates identical copies.
	codexBasePath := filepath.Join(home, ".codex", "AGENTS.md")
	const codexBase = "# Codex Base\n- Write tests first.\n"
	if err := os.WriteFile(codexBasePath, []byte(codexBase), 0o600); err != nil {
		t.Fatal(err)
	}
	agentsOverridePath := filepath.Join(home, ".agents", "AGENTS.override.md")
	if err := os.MkdirAll(filepath.Dir(agentsOverridePath), 0o700); err != nil {
		t.Fatal(err)
	}
	const agentsOverride = "# Agents Override\n- Keep answers concise.\n"
	if err := os.WriteFile(agentsOverridePath, []byte(agentsOverride), 0o600); err != nil {
		t.Fatal(err)
	}
	// Duplicate content under ~/.agents/AGENTS.md should be deduplicated.
	if err := os.WriteFile(filepath.Join(home, ".agents", "AGENTS.md"), []byte(codexOverride), 0o600); err != nil {
		t.Fatal(err)
	}

	combined := ResolveGlobalInstructions(dataRoot, "aaron", true, home)
	for _, want := range []string{"# Agents Override", "# Codex Base", "# Codex Override"} {
		if !strings.Contains(combined.Content, want) {
			t.Fatalf("expected combined ambient instructions to contain %q, got:\n%s", want, combined.Content)
		}
	}
	if strings.Count(combined.Content, "# Codex Override") != 1 {
		t.Fatalf("expected duplicate override content to be deduplicated, got:\n%s", combined.Content)
	}

	// 3. Cloud (!localOnly) must NEVER read ambient AGENTS.override.md.
	cloud := ResolveGlobalInstructions(dataRoot, "aaron", false, home)
	if cloud.Content != "" || cloud.SourcePath != "" {
		t.Fatalf("cloud mode must never read ambient override files, got %+v", cloud)
	}

	// 4. Explicit member AGENTS.md suppresses ambient override fallback.
	memberPath := filepath.Join(dataRoot, "members", "aaron", "AGENTS.md")
	if err := os.MkdirAll(filepath.Dir(memberPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(memberPath, []byte(""), 0o600); err != nil {
		t.Fatal(err)
	}
	suppressed := ResolveGlobalInstructions(dataRoot, "aaron", true, home)
	if suppressed.Content != "" || suppressed.SourcePath != memberPath {
		t.Fatalf("expected empty member AGENTS.md to suppress ambient override, got %+v", suppressed)
	}
}

func TestAgyACPAdapterInjectsGlobalInstructionsOnceAndRefreshesOnEdit(t *testing.T) {
	tmp := t.TempDir()
	profileDir := filepath.Join(tmp, "profiles", "agy", "agy-gi")
	if err := os.MkdirAll(profileDir, 0o700); err != nil {
		t.Fatal(err)
	}
	rpcLog := filepath.Join(tmp, "rpc.log")
	fakeBin := filepath.Join(tmp, "fake-agy")
	script := `#!/bin/sh
rpc_log="` + rpcLog + `"
while IFS= read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":\([0-9]*\).*/\1/p')
  case "$line" in
    *'"method":"initialize"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":1}}\n' "$id"
      ;;
    *'"method":"session/new"'*)
      printf '{"jsonrpc":"2.0","id":%s,"result":{"sessionId":"sess-gi","models":{"currentModelId":"gemini-4-neon-high","availableModels":[{"modelId":"gemini-4-neon-high"}]},"modes":{"currentModeId":"auto"}}}\n' "$id"
      ;;
    *'"method":"session/prompt"'*)
      printf '%s\n' "$line" >> "$rpc_log"
      printf '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"sess-gi","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"ok"}}}}\n'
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

	baseReq := TurnRequest{
		ThreadID:                 "th-gi",
		MemberID:                 "local",
		WorkspacePath:            tmp,
		DataRoot:                 tmp,
		WireModel:                "gemini-4-neon-high",
		AccessMode:               model.AccessFullAccess,
		GlobalInstructions:       "# Shared Guide\n- Run tests before merge.",
		GlobalInstructionsSource: "/tmp/example/.gemini/GEMINI.md",
		MemorySummaryPrompt:      "<morph_memory>\n- Prefer pnpm\n</morph_memory>",
	}
	_ = profileDir

	// Turn 1: fresh session -> injects <global_instructions> before <morph_memory> and user prompt.
	req1 := baseReq
	req1.Prompt = "fix priority bug"
	if _, err := adapter.RunTurn(context.Background(), req1, nil); err != nil {
		t.Fatalf("turn 1: %v", err)
	}

	// Turn 2: reused session with unchanged global instructions -> must NOT re-inject.
	req2 := baseReq
	req2.Prompt = "follow up check"
	if _, err := adapter.RunTurn(context.Background(), req2, nil); err != nil {
		t.Fatalf("turn 2: %v", err)
	}

	// Turn 3: reused session after global instructions changed -> injects updated instructions once.
	req3 := baseReq
	req3.GlobalInstructions = "# Shared Guide v2\n- Always run race tests before merge."
	req3.Prompt = "run final check"
	if _, err := adapter.RunTurn(context.Background(), req3, nil); err != nil {
		t.Fatalf("turn 3: %v", err)
	}

	// Turn 4: internal memory turn must NEVER receive <global_instructions>.
	req4 := baseReq
	req4.ThreadID = "th-gi-internal"
	req4.IsInternalMemory = true
	req4.Prompt = "consolidate memory"
	if _, err := adapter.RunTurn(context.Background(), req4, nil); err != nil {
		t.Fatalf("turn 4: %v", err)
	}

	raw, err := os.ReadFile(rpcLog)
	if err != nil {
		t.Fatalf("read rpc log: %v", err)
	}
	lines := strings.Split(strings.TrimSpace(string(raw)), "\n")
	if len(lines) != 4 {
		t.Fatalf("expected 4 session/prompt calls, got %d:\n%s", len(lines), string(raw))
	}

	extractPrompt := func(line string) string {
		var msg struct {
			Params struct {
				Prompt []struct {
					Text string `json:"text"`
				} `json:"prompt"`
			} `json:"params"`
		}
		if err := json.Unmarshal([]byte(line), &msg); err != nil {
			t.Fatalf("unmarshal rpc line: %v", err)
		}
		if len(msg.Params.Prompt) == 0 {
			return ""
		}
		return msg.Params.Prompt[0].Text
	}

	p1 := extractPrompt(lines[0])
	giIdx := strings.Index(p1, "<global_instructions")
	memIdx := strings.Index(p1, "<morph_memory>")
	userIdx := strings.Index(p1, "fix priority bug")
	if giIdx < 0 || !strings.Contains(p1, "Run tests before merge.") {
		t.Fatalf("turn 1 missing <global_instructions>:\n%s", p1)
	}
	if memIdx < 0 || !(giIdx < memIdx && memIdx < userIdx) {
		t.Fatalf("expected <global_instructions> before <morph_memory> before prompt (gi=%d mem=%d user=%d):\n%s", giIdx, memIdx, userIdx, p1)
	}

	p2 := extractPrompt(lines[1])
	if strings.Contains(p2, "<global_instructions") || strings.Contains(p2, "Run tests before merge.") {
		t.Fatalf("turn 2 must not repeat unchanged <global_instructions>:\n%s", p2)
	}

	p3 := extractPrompt(lines[2])
	if !strings.Contains(p3, "<global_instructions") || !strings.Contains(p3, "Shared Guide v2") {
		t.Fatalf("turn 3 must inject updated <global_instructions>:\n%s", p3)
	}

	p4 := extractPrompt(lines[3])
	if strings.Contains(p4, "<global_instructions") {
		t.Fatalf("internal memory turn must not receive <global_instructions>:\n%s", p4)
	}
}

func TestClaudeCodexNativeGlobalInstructionsFallbackWithoutDuplication(t *testing.T) {
	dataRoot := t.TempDir()
	claudeDir := filepath.Join(dataRoot, "members", "hyunjae", "claude")
	codexDir := filepath.Join(dataRoot, "members", "hyunjae", "codex")
	if err := os.MkdirAll(claudeDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(codexDir, 0o700); err != nil {
		t.Fatal(err)
	}

	req := TurnRequest{
		MemberID:                 "hyunjae",
		DataRoot:                 dataRoot,
		WorkspacePath:            t.TempDir(),
		GlobalInstructions:       "# Shared Guide\n- PR = merge = deploy.",
		GlobalInstructionsSource: "/tmp/example/.gemini/GEMINI.md",
		MemorySummaryPrompt:      "<morph_memory>\n- Prefer pnpm\n</morph_memory>",
	}

	// Claude: no CLAUDE.md in CLAUDE_CONFIG_DIR -> appends <global_instructions> before <morph_memory>.
	claudeSys := claudeAppendSystemPrompt(req, claudeDir)
	if !strings.Contains(claudeSys, "<global_instructions") || !strings.Contains(claudeSys, "<morph_memory>") {
		t.Fatalf("expected both global instructions and memory when CLAUDE.md absent:\n%s", claudeSys)
	}
	if strings.Index(claudeSys, "<global_instructions") > strings.Index(claudeSys, "<morph_memory>") {
		t.Fatalf("expected global instructions before memory:\n%s", claudeSys)
	}

	// Claude: once CLAUDE.md exists in CLAUDE_CONFIG_DIR -> omit <global_instructions> to avoid duplication.
	if err := os.WriteFile(filepath.Join(claudeDir, "CLAUDE.md"), []byte(req.GlobalInstructions), 0o600); err != nil {
		t.Fatal(err)
	}
	claudeSysWithFile := claudeAppendSystemPrompt(req, claudeDir)
	if strings.Contains(claudeSysWithFile, "<global_instructions") || !strings.Contains(claudeSysWithFile, "<morph_memory>") {
		t.Fatalf("expected only memory when CLAUDE.md already exists:\n%s", claudeSysWithFile)
	}

	// Codex: no AGENTS.md in CODEX_HOME -> prepends <global_instructions>.
	codexPrompt := prependCodexGlobalInstructions(req, codexDir, "hello")
	if !strings.Contains(codexPrompt, "<global_instructions") || !strings.Contains(codexPrompt, "PR = merge = deploy.") {
		t.Fatalf("expected codex fallback injection when AGENTS.md absent:\n%s", codexPrompt)
	}
	// Codex: once AGENTS.md exists in CODEX_HOME -> does not duplicate.
	if err := os.WriteFile(filepath.Join(codexDir, "AGENTS.md"), []byte(req.GlobalInstructions), 0o600); err != nil {
		t.Fatal(err)
	}
	codexPromptWithFile := prependCodexGlobalInstructions(req, codexDir, "hello")
	if codexPromptWithFile != "hello" {
		t.Fatalf("expected no duplicate codex injection when AGENTS.md exists, got:\n%s", codexPromptWithFile)
	}

	// Native: MemberInstructions injects into static system prompt without reading disk twice.
	staticPrompt, _ := agent.BuildSystemPromptParts(agent.SystemPromptOptions{
		WorkspacePath:      req.WorkspacePath,
		DataRoot:           dataRoot,
		MemberID:           "hyunjae",
		MemberInstructions: req.GlobalInstructions,
	})
	if !strings.Contains(staticPrompt, "## Member Instructions") || !strings.Contains(staticPrompt, "PR = merge = deploy.") {
		t.Fatalf("expected native static prompt to contain MemberInstructions:\n%s", staticPrompt)
	}
}
