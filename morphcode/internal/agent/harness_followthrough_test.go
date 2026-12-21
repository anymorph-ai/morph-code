package agent

import (
	"context"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestBuildSystemPromptIncludesFollowThroughAndAntiRefusalGuidance(t *testing.T) {
	staticPrompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: t.TempDir(),
		AccessMode:    model.AccessFullAccess,
	})

	for _, want := range []string{
		"instructions to do the work immediately",
		"do not refuse",
		"User instructions take precedence",
		"never ask twice",
		"complete every authorized and independent part",
		"Before ending your turn",
	} {
		if !strings.Contains(staticPrompt, want) {
			t.Errorf("expected static system prompt to contain %q, got:\n%s", want, staticPrompt)
		}
	}
}

func TestBuildSystemPromptOrchestratorDelegationAndWorkerRules(t *testing.T) {
	orchStatic, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath:  t.TempDir(),
		IsOrchestrator: true,
	})
	for _, want := range []string{
		"critical-path",
		"independent sidecar",
		"subagent",
	} {
		if !strings.Contains(orchStatic, want) {
			t.Errorf("expected orchestrator prompt to contain %q, got:\n%s", want, orchStatic)
		}
	}

	workerStatic, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: t.TempDir(),
		RoleOverride:  "Codebase Researcher",
		ReadOnlyOnly:  true,
	})
	for _, want := range []string{
		"parent orchestrator",
		"Do not ask the user questions",
	} {
		if !strings.Contains(workerStatic, want) {
			t.Errorf("expected worker prompt to contain %q, got:\n%s", want, workerStatic)
		}
	}
}

func TestBuildSystemPromptUnattendedPreservesStaticCachePrefix(t *testing.T) {
	ws := t.TempDir()
	staticInteractive, dynInteractive := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessFullAccess,
		Unattended:    false,
	})
	staticUnattended, dynUnattended := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessFullAccess,
		Unattended:    true,
	})

	if staticInteractive != staticUnattended {
		t.Fatalf("expected Unattended flag to live in dynamic context so static prefix stays cache-identical")
	}
	if strings.Contains(dynInteractive, "Unattended") {
		t.Fatalf("did not expect Unattended directive in interactive dynamic context:\n%s", dynInteractive)
	}
	for _, want := range []string{
		"Unattended",
		"Never end the turn with a question",
		"reasonable default",
	} {
		if !strings.Contains(dynUnattended, want) {
			t.Errorf("expected unattended dynamic context to contain %q, got:\n%s", want, dynUnattended)
		}
	}
}

func TestCompactionPromptPreservesUserConstraintsAndApprovals(t *testing.T) {
	var capturedSys string
	stubStream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		capturedSys = req.SystemPrompt
		return &LLMResponse{
			Message: Message{
				Role:    RoleAssistant,
				Content: []ContentBlock{{Type: BlockText, Text: "Compacted summary."}},
			},
		}, nil
	}

	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "Run all internal tests without asking again."}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Running tests now."}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "Also update compaction prompt."}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Working on compaction."}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "Keep changes minimal."}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Done."}}},
	}

	_, summary, err := CompactMessages(context.Background(), stubStream, LLMRequest{
		Provider:  model.ProviderClaude,
		WireModel: "claude-sonnet-4-6",
	}, msgs, 2)
	if err != nil {
		t.Fatalf("CompactMessages failed: %v", err)
	}
	if summary != "Compacted summary." {
		t.Fatalf("unexpected summary %q", summary)
	}
	for _, want := range []string{
		"non-tool-result user messages",
		"previously granted permissions/approvals",
		"verbatim",
		"immediate",
	} {
		if !strings.Contains(strings.ToLower(capturedSys), strings.ToLower(want)) {
			t.Errorf("expected compaction system prompt to contain %q, got:\n%s", want, capturedSys)
		}
	}
}
