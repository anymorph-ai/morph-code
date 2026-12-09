package harness

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// scriptedStream answers each session's model calls in order, so a test can script a turn and the subagent it
// delegates to separately. The first session to call is the turn's; any other is its subagent's. A session whose
// replies run out ends its turn with "done".
type scriptedStream struct {
	mu          sync.Mutex
	turn        []agent.ContentBlock
	sub         []agent.ContentBlock
	turnPos     int
	subPos      int
	turnSession string
}

func (s *scriptedStream) stream(_ context.Context, req agent.LLMRequest, _ agent.StreamCallbacks) (*agent.LLMResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.turnSession == "" {
		s.turnSession = req.SessionID
	}
	script, pos := &s.turn, &s.turnPos
	if req.SessionID != s.turnSession {
		script, pos = &s.sub, &s.subPos
	}
	if *pos < len(*script) {
		call := (*script)[*pos]
		*pos++
		return &agent.LLMResponse{
			Message:    agent.Message{Role: agent.RoleAssistant, Content: []agent.ContentBlock{call}},
			StopReason: agent.StopToolUse,
		}, nil
	}
	return &agent.LLMResponse{
		Message:    agent.Message{Role: agent.RoleAssistant, Content: []agent.ContentBlock{{Type: agent.BlockText, Text: "done"}}},
		StopReason: agent.StopEndTurn,
	}, nil
}

func toolCall(id, name, args string) agent.ContentBlock {
	return agent.ContentBlock{Type: agent.BlockToolCall, ID: id, Name: name, Arguments: json.RawMessage(args)}
}

// A subagent that may edit files runs the same checks as the agent that delegated to it: the member's
// PreToolUse hooks see its tool calls, and in Default Permissions mode its edits wait for the member's approval.
func TestNativeSubagentToolCallsPassHooksAndApprovals(t *testing.T) {
	ws := t.TempDir()
	notePath := filepath.Join(ws, "note.txt")
	if err := os.WriteFile(notePath, []byte("v1\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	script := &scriptedStream{
		turn: []agent.ContentBlock{toolCall("t1", "subagent", `{"role":"Worker","task":"bump note to v2","read_only":false}`)},
		sub:  []agent.ContentBlock{toolCall("s1", "edit", `{"path":"note.txt","old_text":"v1","new_text":"v2"}`)},
	}
	adapter := NewNativeAdapter()
	adapter.StreamOverride = script.stream

	var mu sync.Mutex
	var approvals []ToolApprovalRequest
	var hookedTools []string
	_, err := adapter.RunTurn(context.Background(), TurnRequest{
		MemberID:      "local",
		ProjectID:     "p1",
		WorkspacePath: ws,
		DataRoot:      t.TempDir(),
		ThreadID:      "th-gate",
		Prompt:        "delegate the bump",
		Provider:      model.ProviderClaude,
		WireModel:     "claude-sonnet-5-5",
		AccessMode:    model.AccessDefaultPermissions,
		ApprovalFeedbackHandler: func(_ context.Context, tar ToolApprovalRequest) (ApprovalOutcome, error) {
			mu.Lock()
			approvals = append(approvals, tar)
			mu.Unlock()
			return ApprovalOutcome{Decision: model.ApprovalDenied, Reason: "not now"}, nil
		},
		HookRunner: func(_ context.Context, inv HookInvocation) HookOutcome {
			mu.Lock()
			if inv.Event == "PreToolUse" {
				hookedTools = append(hookedTools, inv.ToolName)
			}
			mu.Unlock()
			return HookOutcome{}
		},
	}, nil)
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}

	if len(approvals) != 1 {
		t.Fatalf("expected the subagent's edit to ask for approval once, got %d approvals: %+v", len(approvals), approvals)
	}
	got := approvals[0]
	if got.ActionKind != "tool_file_change" || got.ToolName != "edit" || got.ThreadID != "th-gate" {
		t.Fatalf("expected an edit approval on the delegating thread, got %+v", got)
	}
	if !strings.Contains(got.Title, "Worker") {
		t.Fatalf("expected the approval title to name the subagent, got %q", got.Title)
	}
	if !containsString(hookedTools, "edit") {
		t.Fatalf("expected PreToolUse hooks to see the subagent's edit, saw %v", hookedTools)
	}
	raw, _ := os.ReadFile(notePath)
	if strings.TrimSpace(string(raw)) != "v1" {
		t.Fatalf("a denied subagent edit must leave the file alone, got %q", string(raw))
	}
}

// A PreToolUse hook that blocks a tool blocks it inside a subagent too.
func TestNativeSubagentToolCallsHonorBlockingHooks(t *testing.T) {
	ws := t.TempDir()
	script := &scriptedStream{
		turn: []agent.ContentBlock{toolCall("t1", "subagent", `{"role":"Worker","task":"clean up","read_only":false}`)},
		sub:  []agent.ContentBlock{toolCall("s1", "write", `{"path":"out.txt","content":"x"}`)},
	}
	adapter := NewNativeAdapter()
	adapter.StreamOverride = script.stream

	_, err := adapter.RunTurn(context.Background(), TurnRequest{
		MemberID:      "local",
		WorkspacePath: ws,
		DataRoot:      t.TempDir(),
		ThreadID:      "th-gate-hook",
		Prompt:        "delegate",
		Provider:      model.ProviderClaude,
		WireModel:     "claude-sonnet-5-5",
		AccessMode:    model.AccessFullAccess,
		HookRunner: func(_ context.Context, inv HookInvocation) HookOutcome {
			if inv.Event == "PreToolUse" && inv.ToolName == "write" {
				return HookOutcome{Blocked: true, Reason: "writes are blocked"}
			}
			return HookOutcome{}
		},
	}, nil)
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}
	if _, err := os.Stat(filepath.Join(ws, "out.txt")); !os.IsNotExist(err) {
		t.Fatalf("a hook-blocked subagent write must not create the file (stat err=%v)", err)
	}
}

// A plan approved into Default Permissions keeps the turn going in that mode, and its edits ask for approval
// from then on instead of running unchecked because the turn started in Plan mode.
func TestNativeTurnAsksForApprovalAfterPlanSwitchesToDefault(t *testing.T) {
	ws := t.TempDir()
	notePath := filepath.Join(ws, "note.txt")
	if err := os.WriteFile(notePath, []byte("v1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	script := &scriptedStream{
		turn: []agent.ContentBlock{
			toolCall("t1", "submit_plan", `{"title":"Bump","plan":"1. Bump note.txt to v2"}`),
			toolCall("t2", "edit", `{"path":"note.txt","old_text":"v1","new_text":"v2"}`),
		},
	}
	adapter := NewNativeAdapter()
	adapter.StreamOverride = script.stream

	var fileApprovals int
	_, err := adapter.RunTurn(context.Background(), TurnRequest{
		MemberID:      "local",
		WorkspacePath: ws,
		DataRoot:      t.TempDir(),
		ThreadID:      "th-gate-plan",
		Prompt:        "plan then bump",
		Provider:      model.ProviderClaude,
		WireModel:     "claude-sonnet-5-5",
		AccessMode:    model.AccessPlan,
		ApprovalFeedbackHandler: func(_ context.Context, tar ToolApprovalRequest) (ApprovalOutcome, error) {
			if tar.ActionKind == "plan_approval" {
				return ApprovalOutcome{Decision: model.ApprovalAllowOnce, TargetAccessMode: model.AccessDefaultPermissions}, nil
			}
			fileApprovals++
			return ApprovalOutcome{Decision: model.ApprovalDenied}, nil
		},
	}, nil)
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}
	if fileApprovals != 1 {
		t.Fatalf("expected the edit after the plan approval to ask for approval once, got %d", fileApprovals)
	}
	raw, _ := os.ReadFile(notePath)
	if strings.TrimSpace(string(raw)) != "v1" {
		t.Fatalf("a denied edit must leave the file alone, got %q", string(raw))
	}
}

// A subagent delegated after a plan approval works in the mode the plan switched to, not the Plan mode the
// turn started in.
func TestNativeSubagentFollowsAccessModeAfterPlanApproval(t *testing.T) {
	ws := t.TempDir()
	notePath := filepath.Join(ws, "note.txt")
	if err := os.WriteFile(notePath, []byte("v1\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	script := &scriptedStream{
		turn: []agent.ContentBlock{
			toolCall("t1", "submit_plan", `{"title":"Bump","plan":"1. Delegate the bump"}`),
			toolCall("t2", "subagent", `{"role":"Worker","task":"bump note to v2","read_only":false}`),
		},
		sub: []agent.ContentBlock{toolCall("s1", "edit", `{"path":"note.txt","old_text":"v1","new_text":"v2"}`)},
	}
	adapter := NewNativeAdapter()
	adapter.StreamOverride = script.stream

	var fileApprovals int
	_, err := adapter.RunTurn(context.Background(), TurnRequest{
		MemberID:      "local",
		WorkspacePath: ws,
		DataRoot:      t.TempDir(),
		ThreadID:      "th-gate-plan-delegate",
		Prompt:        "plan then delegate",
		Provider:      model.ProviderClaude,
		WireModel:     "claude-sonnet-5-5",
		AccessMode:    model.AccessPlan,
		ApprovalFeedbackHandler: func(_ context.Context, tar ToolApprovalRequest) (ApprovalOutcome, error) {
			if tar.ActionKind == "plan_approval" {
				return ApprovalOutcome{Decision: model.ApprovalAllowOnce, TargetAccessMode: model.AccessDefaultPermissions}, nil
			}
			fileApprovals++
			return ApprovalOutcome{Decision: model.ApprovalAllowOnce}, nil
		},
	}, nil)
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}
	if fileApprovals != 1 {
		t.Fatalf("expected the subagent's edit to ask for approval once, got %d", fileApprovals)
	}
	raw, _ := os.ReadFile(notePath)
	if strings.TrimSpace(string(raw)) != "v2" {
		t.Fatalf("an approved subagent edit after the plan should apply, got %q", string(raw))
	}
}

func containsString(list []string, want string) bool {
	for _, s := range list {
		if s == want {
			return true
		}
	}
	return false
}
