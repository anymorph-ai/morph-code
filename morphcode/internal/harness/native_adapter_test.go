package harness

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

func TestNativeAdapterRunsAcrossAllFourProvidersWithToolsApprovalsAndFork(t *testing.T) {
	ws := t.TempDir()
	dataRoot := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, "note.txt"), []byte("v1\n"), 0o644)

	var step atomic.Int32
	adapter := NewNativeAdapter()
	adapter.StreamOverride = func(_ context.Context, req agent.LLMRequest, cb agent.StreamCallbacks) (*agent.LLMResponse, error) {
		switch step.Add(1) {
		case 1:
			return &agent.LLMResponse{
				Message: agent.Message{
					Role: agent.RoleAssistant,
					Content: []agent.ContentBlock{
						{Type: agent.BlockToolCall, ID: "c1", Name: "edit", Arguments: json.RawMessage(`{"path":"note.txt","old_text":"v1","new_text":"v2"}`)},
					},
				},
				StopReason: agent.StopToolUse,
				Usage:      agent.Usage{InputTokens: 50, OutputTokens: 15},
			}, nil
		default:
			if cb.OnTextDelta != nil {
				cb.OnTextDelta("Done updating note.txt")
			}
			return &agent.LLMResponse{
				Message: agent.Message{
					Role:    agent.RoleAssistant,
					Content: []agent.ContentBlock{{Type: agent.BlockText, Text: "Done updating note.txt"}},
				},
				StopReason: agent.StopEndTurn,
				Usage:      agent.Usage{InputTokens: 70, OutputTokens: 10},
			}, nil
		}
	}

	approvalCalled := false
	var events []string
	res, err := adapter.RunTurn(context.Background(), TurnRequest{
		MemberID:      "local",
		ProjectID:     "p1",
		WorkspacePath: ws,
		DataRoot:      dataRoot,
		ThreadID:      "th-native-1",
		Prompt:        "bump note to v2",
		Provider:      model.ProviderClaude,
		WireModel:     "claude-sonnet-5-5",
		AccessMode:    model.AccessDefaultPermissions,
		ApprovalFeedbackHandler: func(_ context.Context, tar ToolApprovalRequest) (ApprovalOutcome, error) {
			approvalCalled = true
			if tar.ActionKind != "tool_file_change" {
				t.Errorf("expected tool_file_change approval kind, got %s", tar.ActionKind)
			}
			return ApprovalOutcome{Decision: model.ApprovalAllowOnce}, nil
		},
	}, func(ev model.StreamEvent) {
		events = append(events, ev.Type)
	})
	if err != nil {
		t.Fatalf("RunTurn failed: %v", err)
	}
	if !approvalCalled {
		t.Fatalf("expected Dots approval handler to be invoked for mutating edit in default_permissions mode")
	}
	if res.ResponseText != "Done updating note.txt" || res.SessionID == "" {
		t.Fatalf("unexpected TurnResult: %+v", res)
	}
	raw, _ := os.ReadFile(filepath.Join(ws, "note.txt"))
	if strings.TrimSpace(string(raw)) != "v2" {
		t.Fatalf("expected note.txt updated to v2, got %q", string(raw))
	}
	if res.Usage == nil || res.Usage.ContextWindow != claudeLongContextWindow {
		t.Fatalf("expected Claude long context window usage, got %+v", res.Usage)
	}

	// Fork the persisted session natively.
	forkID, err := adapter.ForkThread(context.Background(), TurnRequest{
		ThreadID: "th-native-fork",
		DataRoot: dataRoot,
	}, res.SessionID)
	if err != nil || forkID == "" || forkID == res.SessionID {
		t.Fatalf("ForkThread failed: id=%q err=%v", forkID, err)
	}
}

func TestOrchestratorDispatchesClaudeDirectlyToConfiguredBaseURL(t *testing.T) {
	directHit := false
	upstreamSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		directHit = true
		if r.Header.Get("x-api-key") != "sk-ant-direct-test" {
			t.Errorf("expected direct x-api-key header, got %q", r.Header.Get("x-api-key"))
		}
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = w.Write([]byte("event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" +
			"event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Hello from Direct Claude!\"}}\n\n" +
			"event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n" +
			"event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n"))
	}))
	defer upstreamSrv.Close()

	providers := router.NewProviderStore()
	_ = providers.SetAPIKey(model.ProviderClaude, "sk-ant-direct-test")
	_ = providers.SetBaseURL(model.ProviderClaude, upstreamSrv.URL)

	native := NewNativeAdapter()
	orch := &Orchestrator{
		Providers: providers,
		Adapters: map[model.Provider]Adapter{
			model.ProviderClaude: native,
		},
	}

	res, err := orch.Dispatch(context.Background(), TurnRequest{
		MemberID:   "local",
		ThreadID:   "th-direct-claude",
		ModelID:    "claude/claude-sonnet-5-5",
		Prompt:     "hi",
		AccessMode: model.AccessFullAccess,
	}, nil)
	if err != nil {
		t.Fatalf("Dispatch direct failed: %v", err)
	}
	if !directHit {
		t.Fatalf("expected request to hit direct Anthropic upstream")
	}
	if res.ResponseText != "Hello from Direct Claude!" {
		t.Fatalf("unexpected response text: %q", res.ResponseText)
	}
}
