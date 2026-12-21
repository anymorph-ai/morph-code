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
	RoleUser          Role = "user"
	RoleAssistant     Role = "assistant"
	RoleToolResult    Role = "tool_result"
	RoleConfigUpdate  Role = "config_update"
	RoleContextUpdate Role = "context_update"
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
// cleanly at the provider wire boundary (Anthropic, Codex Responses, Antigravity CCA, DeepSeek).
type Message struct {
	Role            Role                  `json:"role"`
	Content         []ContentBlock        `json:"content,omitempty"`
	ToolCallID      string                `json:"toolCallId,omitempty"`      // RoleToolResult
	ToolName        string                `json:"toolName,omitempty"`        // RoleToolResult
	IsError         bool                  `json:"isError,omitempty"`         // RoleToolResult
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

// HasThinking reports whether the message contains any thinking content or encrypted/signed thinking metadata.
func (m Message) HasThinking() bool {
	for _, blk := range m.Content {
		if blk.Type == BlockThinking && (strings.TrimSpace(blk.Thinking) != "" || blk.ThinkingSignature != "" || blk.EncryptedContent != "") {
			return true
		}
	}
	return false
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
	InputTokens        int64
	OutputTokens       int64
	CacheReadTokens    int64
	CacheWriteTokens   int64
	CacheWrite1hTokens int64
	TotalTokens        int64
}

// StopReason classifies why an LLM step ended.
type StopReason string

const (
	StopEndTurn   StopReason = "stop"
	StopToolUse   StopReason = "tool_use"
	StopMaxTokens StopReason = "length"
	StopPauseTurn StopReason = "pause_turn"
	StopRefusal   StopReason = "refusal"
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
	CodexTurnState      string
	MaxTokens           int
	// ToolChoice optionally forces tool usage ("auto", "none", "any").
	ToolChoice string
	// DisablePromptCache omits ephemeral prompt-cache breakpoints on providers that charge a
	// cache-write premium (e.g. Anthropic 1.25x), avoiding wasted writes on one-shot auxiliary calls.
	DisablePromptCache bool
}

// LLMResponse is the finalized assistant message + usage from one LLM step.
type LLMResponse struct {
	Message            Message
	Usage              Usage
	StopReason         StopReason
	ActualModel        string
	RateLimited        bool
	ResponseID         string
	CodexTurnState     string
	TruncatedToolCalls []string
}

// ProviderError represents a structured HTTP error from an upstream provider.
type ProviderError struct {
	Provider                 model.Provider
	StatusCode               int
	Message                  string
	RateLimited              bool
	ContextOverflow          bool
	PayloadTooLarge          bool
	InvalidThinkingSignature bool
	Retryable                bool
	// UpstreamUnavailable marks an HTTP 502/503/504/520-524 answered before any output, which is
	// what a proxy or gateway returns while the upstream (e.g. Cloud morphcode during a deploy) restarts.
	UpstreamUnavailable bool
}

func (e *ProviderError) Error() string {
	if strings.TrimSpace(string(e.Provider)) == "" {
		return fmt.Sprintf("upstream HTTP %d: %s", e.StatusCode, e.Message)
	}
	return fmt.Sprintf("%s upstream HTTP %d: %s", e.Provider, e.StatusCode, e.Message)
}

// IsPayloadTooLargeMessage detects HTTP/body-size rejection messages from proxies and LLM APIs
// (such as PassthroughProxy request_body_too_large, Anthropic request_too_large, and relay payload_too_large).
func IsPayloadTooLargeMessage(msg string) bool {
	lower := strings.ToLower(msg)
	patterns := []string{
		"request_body_too_large",
		"request_too_large",
		"payload_too_large",
		"request entity too large",
		"entity too large",
		"body too large",
		"request exceeds the maximum size",
		"request size exceeds",
		"content too large",
		"payload size exceeds",
		"max_request_size",
	}
	for _, p := range patterns {
		if strings.Contains(lower, p) {
			return true
		}
	}
	return false
}

// IsContextOverflowMessage detects provider context-length and payload-size errors across
// Anthropic, OpenAI, Google, DeepSeek, and proxy hops.
func IsContextOverflowMessage(msg string) bool {
	if IsPayloadTooLargeMessage(msg) {
		return true
	}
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

// IsInvalidThinkingSignatureMessage detects HTTP 400 errors caused by a corrupted, modified, or
// cross-model-incompatible thinking signature (Anthropic) or reasoning encrypted_content (Codex).
func IsInvalidThinkingSignatureMessage(msg string) bool {
	lower := strings.ToLower(msg)
	if strings.Contains(lower, "invalid signature in thinking") ||
		strings.Contains(lower, "expected thinking or redacted_thinking") {
		return true
	}
	if strings.Contains(lower, "thinking") && strings.Contains(lower, "signature") &&
		(strings.Contains(lower, "invalid") || strings.Contains(lower, "corrupt") || strings.Contains(lower, "modified")) {
		return true
	}
	if strings.Contains(lower, "encrypted_content") &&
		(strings.Contains(lower, "invalid") || strings.Contains(lower, "decrypt") ||
			strings.Contains(lower, "corrupt") || strings.Contains(lower, "mismatch") ||
			strings.Contains(lower, "cannot be")) {
		return true
	}
	return false
}

// NormalizeMessages ensures message history has strictly paired tool calls and tool results
// before sending to any provider (inspired by omp's transformMessages). This guarantees that
// switching models mid-thread, interrupting a turn mid-tool, injecting context updates between
// turns, or resuming after crash never triggers a 400 unpaired or duplicate tool_use / tool_result rejection.
func NormalizeMessages(msgs []Message) []Message {
	if len(msgs) == 0 {
		return nil
	}

	foldStrayToolResult := func(m Message) (Message, bool) {
		txt := strings.TrimSpace(m.TextContent())
		if txt == "" {
			return Message{}, false
		}
		return Message{
			Role: RoleUser,
			Content: []ContentBlock{{
				Type: BlockText,
				Text: fmt.Sprintf("[Previous %s result]: %s", m.ToolName, truncateText(txt, 4000)),
			}},
		}, true
	}

	consumedCallIDs := make(map[string]bool)
	out := make([]Message, 0, len(msgs))
	for i := 0; i < len(msgs); i++ {
		m := msgs[i]
		switch m.Role {
		case RoleToolResult:
			// Any tool_result not immediately following its owning assistant message is non-contiguous
			// or orphaned (e.g. a RoleContextUpdate or RoleUser sat in between, or a duplicate arrived).
			// Fold unseen text as a user note so providers never reject an unexpected tool_use_id.
			if m.ToolCallID == "" || !consumedCallIDs[m.ToolCallID] {
				if note, ok := foldStrayToolResult(m); ok {
					out = append(out, note)
				}
			}

		case RoleAssistant:
			tcs := m.ToolCalls()
			out = append(out, m)
			if len(tcs) == 0 {
				continue
			}
			expected := make(map[string]bool, len(tcs))
			for _, tc := range tcs {
				if tc.ID != "" {
					expected[tc.ID] = true
				}
			}
			// Consume contiguous tool_result messages immediately following this assistant message.
			// Keep only results matching this assistant's tool calls (deduplicated 1:1); fold any
			// stray tool_results belonging to other turns into plain text notes after the batch.
			answered := make(map[string]bool, len(tcs))
			var strayNotes []Message
			j := i + 1
			for j < len(msgs) && msgs[j].Role == RoleToolResult {
				tr := msgs[j]
				if tr.ToolCallID != "" && expected[tr.ToolCallID] && !answered[tr.ToolCallID] {
					answered[tr.ToolCallID] = true
					consumedCallIDs[tr.ToolCallID] = true
					out = append(out, tr)
				} else if tr.ToolCallID == "" || !consumedCallIDs[tr.ToolCallID] {
					if note, ok := foldStrayToolResult(tr); ok {
						strayNotes = append(strayNotes, note)
					}
				}
				j++
			}
			// Synthesize placeholder tool_result for any unanswered tool_call (e.g. interrupted turn).
			for _, tc := range tcs {
				if tc.ID != "" {
					consumedCallIDs[tc.ID] = true
				}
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
			if len(strayNotes) > 0 {
				out = append(out, strayNotes...)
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
