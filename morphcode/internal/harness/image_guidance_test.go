package harness

import (
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
)

func TestChatImagePromptHintInjection(t *testing.T) {
	req := TurnRequest{
		MemberID:      "aaron",
		WorkspacePath: t.TempDir(),
		DataRoot:      t.TempDir(),
	}
	if got := chatImagePromptHint(req); !strings.Contains(got, "[Morph Code Images]") || !strings.Contains(got, "workspace-relative") {
		t.Fatalf("expected chat image hint for normal turn, got %q", got)
	}
	if got := chatImagePromptHint(TurnRequest{IsStaff: true}); got != "" {
		t.Fatalf("staff turn should not include code chat image hint, got %q", got)
	}
	if got := chatImagePromptHint(TurnRequest{IsInternalMemory: true}); got != "" {
		t.Fatalf("internal memory turn should not include code chat image hint, got %q", got)
	}

	claudeDir := filepath.Join(req.DataRoot, "claude")
	claudeSys := claudeAppendSystemPrompt(req, claudeDir)
	if !strings.Contains(claudeSys, "[Morph Code Images]") {
		t.Fatalf("expected claudeAppendSystemPrompt to contain chat image hint, got:\n%s", claudeSys)
	}

	staticPrompt, _ := agent.BuildSystemPromptParts(agent.SystemPromptOptions{
		WorkspacePath: req.WorkspacePath,
		DataRoot:      req.DataRoot,
		MemberID:      req.MemberID,
	})
	if !strings.Contains(staticPrompt, "workspace-relative") || !strings.Contains(staticPrompt, "GitHub") {
		t.Fatalf("expected native static system prompt to guide local/workspace-relative image embedding, got:\n%s", staticPrompt)
	}
}
