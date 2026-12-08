package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Role identifies a message sender in the canonical conversation history.
type Role string

const (
	RoleUser         Role = "user"
	RoleAssistant    Role = "assistant"
	RoleToolResult   Role = "tool_result"
	RoleConfigUpdate Role = "config_update"
)

// BlockType identifies one content block inside a canonical message.
type BlockType string

const (
	BlockText     BlockType = "text"
	BlockThinking BlockType = "thinking"
	BlockToolCall BlockType = "tool_call"
	BlockImage    BlockType = "image"
)

// ContentBlock is a single structured piece of a message (text, thinking, tool call, or image).
type ContentBlock struct {
	Type BlockType `json:"type"`

	// Text content (BlockText)
	Text string `json:"text,omitempty"`

	// Thinking content (BlockThinking)
	Thinking          string `json:"thinking,omitempty"`
	ThinkingSignature string `json:"thinkingSignature,omitempty"`
	EncryptedContent  string `json:"encryptedContent,omitempty"`
	Redacted          bool   `json:"redacted,omitempty"`

	// Tool call (BlockToolCall)
	ID               string          `json:"id,omitempty"`
	Name             string          `json:"name,omitempty"`
	Arguments        json.RawMessage `json:"arguments,omitempty"`
	ThoughtSignature string          `json:"thoughtSignature,omitempty"`

	// Image (BlockImage)
	MimeType string `json:"mimeType,omitempty"`
	Data     string `json:"data,omitempty"` // base64-encoded image bytes
}

// Message is a provider-neutral conversation turn stored in session history and translated
// cleanly at the provider wire boundary (Anthropic, OpenAI Responses, DeepSeek / OpenAI-compatible).
type Message struct {
	Role       Role           `json:"role"`
	Content    []ContentBlock `json:"content,omitempty"`
	ToolCallID string         `json:"toolCallId,omitempty"` // RoleToolResult
	ToolName   string         `json:"toolName,omitempty"`   // RoleToolResult
	IsError    bool           `json:"isError,omitempty"`    // RoleToolResult
	Provider        model.Provider        `json:"provider,omitempty"`        // Assistant message origin provider
	ModelID         string                `json:"modelId,omitempty"`         // Assistant message origin model
	ReasoningEffort model.ReasoningEffort `json:"reasoningEffort,omitempty"` // RoleConfigUpdate effort transition
}

// TextContent concatenates all text blocks in a message.
func (m Message) TextContent() string {
	var b strings.Builder
	for _, blk := range m.Content {
		if blk.Type == BlockText && blk.Text != "" {
			b.WriteString(blk.Text)
		}
	}
	return b.String()
}

// ToolCalls returns all tool_call blocks inside an assistant message.
func (m Message) ToolCalls() []ContentBlock {
	var out []ContentBlock
	for _, blk := range m.Content {
		if blk.Type == BlockToolCall {
			out = append(out, blk)
		}
	}
	return out
}

// ToolDef describes a callable tool passed to every LLM provider.
type ToolDef struct {
	Name        string         `json:"name"`
	Description string         `json:"description"`
	Parameters  map[string]any `json:"parameters"`
	ReadOnly    bool           `json:"-"`
	Mutating    bool           `json:"-"`
	Kind        string         `json:"-"` // model.ToolKind*
}

// Usage captures token accounting returned by one LLM completion step.
type Usage struct {
	InputTokens      int64
	OutputTokens     int64
	CacheReadTokens  int64
	CacheWriteTokens int64
	TotalTokens      int64
}

// StopReason classifies why an LLM step ended.
type StopReason string

const (
	StopEndTurn   StopReason = "stop"
	StopToolUse   StopReason = "tool_use"
	StopMaxTokens StopReason = "length"
	StopPauseTurn StopReason = "pause_turn"
	StopError     StopReason = "error"
)

// StreamCallbacks receives real-time deltas while one LLM step streams.
type StreamCallbacks struct {
	OnTextDelta     func(delta string)
	OnThinkingDelta func(delta string)
	OnToolCall      func(tc ContentBlock)
}

// LLMRequest is a single provider-agnostic completion request sent directly to an upstream LLM API.
type LLMRequest struct {
	Provider         model.Provider
	WireModel        string
	CustomProviderID string
	CustomProtocol   model.CustomProviderProtocol
	BaseURL          string
	APIKey           string
	Headers          map[string]string
	MemberID         string
	ThreadID         string
	SessionID        string
	SystemPrompt     string
	// DynamicContext holds volatile per-turn/per-step state (date, git branch, active checklist, access mode)
	// placed AFTER the cached static SystemPrompt prefix so prompt caching stays intact across steps.
	DynamicContext      string
	Messages            []Message
	Tools               []ToolDef
	ReasoningEffort     model.ReasoningEffort
	BaseReasoningEffort model.ReasoningEffort
	ServiceTier         string
	MaxTokens        int
	// ToolChoice optionally forces tool usage ("auto", "none", "any").
	ToolChoice string
}

// LLMResponse is the finalized assistant message + usage from one LLM step.
type LLMResponse struct {
	Message            Message
	Usage              Usage
	StopReason         StopReason
	ActualModel        string
	RateLimited        bool
	ResponseID         string
	TruncatedToolCalls []string
}

// ProviderError represents a structured HTTP error from an upstream provider.
type ProviderError struct {
	Provider        model.Provider
	StatusCode      int
	Message         string
	RateLimited     bool
	ContextOverflow bool
	Retryable       bool
}

func (e *ProviderError) Error() string {
	return fmt.Sprintf("%s upstream HTTP %d: %s", e.Provider, e.StatusCode, e.Message)
}

// IsContextOverflowMessage detects provider context-length errors across Anthropic, OpenAI, Google, and DeepSeek.
func IsContextOverflowMessage(msg string) bool {
	lower := strings.ToLower(msg)
	patterns := []string{
		"context_length_exceeded",
		"prompt is too long",
		"maximum context length",
		"exceeds the maximum number of tokens",
		"input is too long",
		"token count exceeds",
		"request payload size exceeds",
		"too many tokens",
		"context window",
	}
	for _, p := range patterns {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}

// NormalizeMessages ensures message history has strictly paired tool calls and tool results
// before sending to any provider (inspired by omp's transformMessages). This guarantees that
// switching models mid-thread, interrupting a turn mid-tool, or resuming after crash never
// triggers a 400 unpaired tool_use / tool_result rejection.
func NormalizeMessages(msgs []Message) []Message {
	if len(msgs) == 0 {
		return nil
	}
	// Collect all tool_call IDs emitted by assistant messages and all tool_result IDs returned.
	callIDs := make(map[string]string) // id -> name
	for _, m := range msgs {
		if m.Role == RoleAssistant {
			for _, tc := range m.ToolCalls() {
				if tc.ID != "" {
					callIDs[tc.ID] = tc.Name
				}
			}
		}
	}

	out := make([]Message, 0, len(msgs))
	for i := 0; i < len(msgs); i++ {
		m := msgs[i]
		switch m.Role {
		case RoleToolResult:
			// Drop or fold orphan tool_result whose assistant tool_call does not exist.
			if m.ToolCallID == "" || callIDs[m.ToolCallID] == "" {
				txt := strings.TrimSpace(m.TextContent())
				if txt != "" {
					out = append(out, Message{
						Role: RoleUser,
						Content: []ContentBlock{{
							Type: BlockText,
							Text: fmt.Sprintf("[Previous %s result]: %s", m.ToolName, truncateText(txt, 4000)),
						}},
					})
				}
				continue
			}
			out = append(out, m)

		case RoleAssistant:
			tcs := m.ToolCalls()
			out = append(out, m)
			if len(tcs) == 0 {
				continue
			}
			// Look ahead across contiguous tool_result messages to see which call IDs are answered.
			answered := make(map[string]bool, len(tcs))
			j := i + 1
			for j < len(msgs) && msgs[j].Role == RoleToolResult {
				if msgs[j].ToolCallID != "" {
					answered[msgs[j].ToolCallID] = true
				}
				out = append(out, msgs[j])
				j++
			}
			// Synthesize placeholder tool_result for any unanswered tool_call (e.g. interrupted turn).
			for _, tc := range tcs {
				if !answered[tc.ID] {
					out = append(out, Message{
						Role:       RoleToolResult,
						ToolCallID: tc.ID,
						ToolName:   tc.Name,
						IsError:    true,
						Content: []ContentBlock{{
							Type: BlockText,
							Text: "[Tool call was interrupted before producing a result.]",
						}},
					})
				}
			}
			i = j - 1

		default:
			out = append(out, m)
		}
	}
	return out
}

func truncateText(s string, maxChars int) string {
	if maxChars <= 0 || len(s) <= maxChars {
		return s
	}
	runes := []rune(s)
	if len(runes) <= maxChars {
		return s
	}
	return string(runes[:maxChars]) + "\n...[truncated]"
}

// StreamFunc is an injectable LLM completion function (for unit tests and subagents).
type StreamFunc func(ctx context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error)
