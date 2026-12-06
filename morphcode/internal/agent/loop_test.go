package agent

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestRunLoopMultiStepEditAndSessionPersistence(t *testing.T) {
	ws := t.TempDir()
	sessDir := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "hello.txt"), []byte("hello world\n"), 0o644)

	var step atomic.Int32
	mockStream := func(_ context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
		n := step.Add(1)
		switch n {
		case 1:
			return &LLMResponse{
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{
						{Type: BlockToolCall, ID: "tc1", Name: "read", Arguments: json.RawMessage(`{"path":"hello.txt"}`)},
					},
				},
				StopReason: StopToolUse,
				Usage:      Usage{InputTokens: 100, OutputTokens: 20},
			}, nil
		case 2:
			return &LLMResponse{
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{
						{Type: BlockToolCall, ID: "tc2", Name: "edit", Arguments: json.RawMessage(`{"path":"hello.txt","old_text":"hello world","new_text":"hello morph"}`)},
					},
				},
				StopReason: StopToolUse,
				Usage:      Usage{InputTokens: 150, OutputTokens: 25},
			}, nil
		default:
			if cb.OnTextDelta != nil {
				cb.OnTextDelta("Updated hello.txt.")
			}
			return &LLMResponse{
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Updated hello.txt."}}},
				StopReason: StopEndTurn,
				Usage:      Usage{InputTokens: 180, OutputTokens: 15},
			}, nil
		}
	}

	store := NewSessionStore(sessDir)
	sess := &Session{ID: "sess-1", ThreadID: "th-1"}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:       mockStream,
		Registry:     NewDefaultRegistry(false),
		ToolEnv:      ToolEnv{WorkspacePath: ws},
		AccessMode:   model.AccessFullAccess,
		SessionStore: store,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "change world to morph"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if res.ResponseText != "Updated hello.txt." || res.ToolSteps != 2 {
		t.Fatalf("unexpected loop result: %+v", res)
	}
	raw, _ := os.ReadFile(filepath.Join(ws, "hello.txt"))
	if strings.TrimSpace(string(raw)) != "hello morph" {
		t.Fatalf("expected file updated to 'hello morph', got %q", string(raw))
	}

	// Verify session persisted and can be forked cleanly.
	loaded, err := store.Load("sess-1")
	if err != nil || len(loaded.Messages) != 6 {
		t.Fatalf("expected 6 persisted messages, err=%v len=%d", err, len(loaded.Messages))
	}
	forked, err := store.Fork("sess-1", "sess-fork", "th-2")
	if err != nil || forked.ID != "sess-fork" || len(forked.Messages) != 6 {
		t.Fatalf("fork failed: err=%v forked=%+v", err, forked)
	}
}

func TestRunLoopPlanModeBlocksEditAndSupportsSubmitPlan(t *testing.T) {
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "a.txt"), []byte("x\n"), 0o644)

	var step atomic.Int32
	mockStream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		switch step.Add(1) {
		case 1:
			return &LLMResponse{
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{
						{Type: BlockToolCall, ID: "tc1", Name: "write", Arguments: json.RawMessage(`{"path":"a.txt","content":"hacked"}`)},
					},
				},
				StopReason: StopToolUse,
			}, nil
		default:
			// Verify previous tool result rejected write in plan mode.
			last := req.Messages[len(req.Messages)-1]
			if last.Role != RoleToolResult || !last.IsError || !strings.Contains(last.TextContent(), "Plan mode") {
				t.Errorf("expected plan mode block message, got %+v", last)
			}
			return &LLMResponse{
				Message: Message{
					Role: RoleAssistant,
					Content: []ContentBlock{
						{Type: BlockToolCall, ID: "tc2", Name: "submit_plan", Arguments: json.RawMessage(`{"title":"Plan","plan":"# Step 1\nEdit a.txt"}`)},
					},
				},
				StopReason: StopToolUse,
			}, nil
		}
	}

	sess := &Session{ID: "plan-1", ThreadID: "th-plan"}
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:     mockStream,
		Registry:   NewDefaultRegistry(false),
		AccessMode: model.AccessPlan,
		ToolEnv: ToolEnv{
			WorkspacePath: ws,
			SubmitPlan: func(_ context.Context, _, _ string) (bool, model.AccessMode, bool, string, error) {
				return true, model.AccessFullAccess, true, "", nil
			},
		},
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "plan edit"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop plan error: %v", err)
	}
	if !res.PlanApprovedClearContext || res.TargetAccessMode != model.AccessFullAccess {
		t.Fatalf("expected plan clear-context approval, got %+v", res)
	}
	raw, _ := os.ReadFile(filepath.Join(ws, "a.txt"))
	if strings.TrimSpace(string(raw)) != "x" {
		t.Fatalf("file must remain untouched in plan mode, got %q", string(raw))
	}
}

func TestRunLoopMidTurnSteeringAndOverflowCompaction(t *testing.T) {
	steer := &SteerQueue{}
	var step atomic.Int32

	mockStream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		// Compaction summarization call has Tools == nil.
		if len(req.Tools) == 0 {
			return &LLMResponse{
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Summary of earlier turns."}}},
				StopReason: StopEndTurn,
			}, nil
		}
		switch step.Add(1) {
		case 1:
			// Simulate context overflow on first call to trigger auto-compaction recovery!
			return nil, &ProviderError{
				Provider:        model.ProviderClaude,
				StatusCode:      400,
				Message:         "prompt is too long: 210000 tokens",
				ContextOverflow: true,
			}
		case 2:
			// Push live steering while answering!
			steer.Push(SteerInput{Prompt: "also mention Go"})
			return &LLMResponse{
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "First draft"}}},
				StopReason: StopEndTurn,
			}, nil
		default:
			// Confirm steered input reached model.
			last := req.Messages[len(req.Messages)-1]
			if !strings.Contains(last.TextContent(), "also mention Go") {
				t.Errorf("expected steer input in messages, got %q", last.TextContent())
			}
			return &LLMResponse{
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Final with Go"}}},
				StopReason: StopEndTurn,
			}, nil
		}
	}

	sess := &Session{
		ID:       "ovf-1",
		ThreadID: "th-ovf",
		Messages: []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "old 1"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ans 1"}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "old 2"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ans 2"}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "old 3"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ans 3"}}},
		},
	}

	compacted := false
	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:             mockStream,
		Registry:           NewDefaultRegistry(false),
		AccessMode:         model.AccessFullAccess,
		AutoCompactEnabled: true,
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "new request"}}}, steer, LoopCallbacks{
		OnCompacted: func(string) { compacted = true },
	})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if !compacted || sess.CompactionCount != 1 {
		t.Fatalf("expected auto-compaction on overflow, compacted=%v count=%d", compacted, sess.CompactionCount)
	}
	if res.ResponseText != "Final with Go" {
		t.Fatalf("expected steered final answer, got %q", res.ResponseText)
	}
}
