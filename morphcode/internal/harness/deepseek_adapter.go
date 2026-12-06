package harness

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const deepSeekMaxToolRounds = 24

type deepSeekToolCallFunction struct {
	Name      string `json:"name"`
	Arguments string `json:"arguments"`
}

type deepSeekToolCall struct {
	ID       string                   `json:"id"`
	Type     string                   `json:"type"`
	Function deepSeekToolCallFunction `json:"function"`
}

type deepSeekMessage struct {
	Role       string             `json:"role"`
	Content    string             `json:"content"`
	ToolCallID string             `json:"tool_call_id,omitempty"`
	Name       string             `json:"name,omitempty"`
	ToolCalls  []deepSeekToolCall `json:"tool_calls,omitempty"`
}

type deepSeekUsage struct {
	PromptTokens            int64 `json:"prompt_tokens"`
	CompletionTokens        int64 `json:"completion_tokens"`
	TotalTokens             int64 `json:"total_tokens"`
	PromptCacheHitTokens    int64 `json:"prompt_cache_hit_tokens"`
	CompletionTokensDetails *struct {
		ReasoningTokens int64 `json:"reasoning_tokens"`
	} `json:"completion_tokens_details"`
	PromptTokensDetails *struct {
		CachedTokens int64 `json:"cached_tokens"`
	} `json:"prompt_tokens_details"`
}

// DeepSeekEfforts are the reasoning efforts DeepSeek's API takes, lowest first
// (https://api-docs.deepseek.com/guides/thinking_mode). A turn at another effort sends the nearest one above it.
var DeepSeekEfforts = []model.ReasoningEffort{model.EffortLow, model.EffortHigh, model.EffortMax}

// DeepSeekAdapter executes Morph Code turns directly against OpenAI-compatible DeepSeek endpoints,
// supporting streaming deltas, reasoning tokens, multi-step workspace tool calls with approval gates,
// and per-thread conversation history.
type DeepSeekAdapter struct {
	Client   *http.Client
	mu       sync.Mutex
	sessions map[string][]deepSeekMessage
}

func NewDeepSeekAdapter() *DeepSeekAdapter {
	return &DeepSeekAdapter{
		Client:   &http.Client{Timeout: 5 * time.Minute},
		sessions: make(map[string][]deepSeekMessage),
	}
}

func (a *DeepSeekAdapter) ResetThread(threadID string) {
	if strings.TrimSpace(threadID) == "" {
		return
	}
	a.mu.Lock()
	delete(a.sessions, threadID)
	a.mu.Unlock()
}

func (a *DeepSeekAdapter) Close() error {
	a.mu.Lock()
	a.sessions = make(map[string][]deepSeekMessage)
	a.mu.Unlock()
	return nil
}

func deepSeekEndpointAndModel(req TurnRequest) (string, string) {
	wireModel := strings.TrimSpace(req.WireModel)
	if wireModel == "" {
		wireModel = "deepseek-chat"
	}
	baseURL := strings.TrimRight(strings.TrimSpace(req.BaseURL), "/")
	if baseURL == "" {
		baseURL = "https://api.deepseek.com/v1"
	}
	return baseURL + "/chat/completions", wireModel
}

func (a *DeepSeekAdapter) RunTurn(ctx context.Context, req TurnRequest, emit EmitFunc) (*TurnResult, error) {
	endpoint, wireModel := deepSeekEndpointAndModel(req)

	userPrompt := strings.TrimSpace(req.Prompt)
	a.mu.Lock()
	history := append([]deepSeekMessage(nil), a.sessions[req.ThreadID]...)
	a.mu.Unlock()

	if len(history) == 0 && strings.TrimSpace(req.HistorySummary) != "" {
		userPrompt = strings.TrimSpace(req.HistorySummary) + "\n\n" + userPrompt
	}

	messages := make([]deepSeekMessage, 0, len(history)+8)
	if sysPrompt := deepSeekSystemPrompt(req); sysPrompt != "" {
		messages = append(messages, deepSeekMessage{Role: "system", Content: sysPrompt})
	}
	messages = append(messages, history...)
	messages = append(messages, deepSeekMessage{Role: "user", Content: userPrompt})

	var tools []deepSeekToolDef
	if strings.TrimSpace(req.WorkspacePath) != "" {
		tools = deepSeekToolsForMode(req.AccessMode)
	}

	var (
		totalInputTokens     int64
		totalOutputTokens    int64
		totalReasoningTokens int64
		totalCacheRead       int64
		lastContextTokens    int64
		estimatedTokens      int64
		actualModel          = wireModel
		finalText            string
		hasAnyUsage          bool
	)

	maxRounds := 1
	if len(tools) > 0 {
		maxRounds = deepSeekMaxToolRounds
	}

	for round := 0; round < maxRounds; round++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		roundText, toolCalls, roundModel, roundUsage, rateLimited, err := a.callCompletion(ctx, endpoint, wireModel, req, messages, tools, emit)
		if rateLimited {
			return &TurnResult{RateLimited: true, ActualModelID: actualModel}, err
		}
		if err != nil {
			return nil, err
		}
		if roundModel != "" {
			actualModel = roundModel
		}
		if roundUsage != nil && (roundUsage.PromptTokens > 0 || roundUsage.CompletionTokens > 0 || roundUsage.TotalTokens > 0) {
			hasAnyUsage = true
			var reasoningTokens int64
			if roundUsage.CompletionTokensDetails != nil {
				reasoningTokens = roundUsage.CompletionTokensDetails.ReasoningTokens
			}
			cacheRead := roundUsage.PromptCacheHitTokens
			if cacheRead == 0 && roundUsage.PromptTokensDetails != nil {
				cacheRead = roundUsage.PromptTokensDetails.CachedTokens
			}
			inputTokens := roundUsage.PromptTokens
			if inputTokens == 0 && roundUsage.CompletionTokens == 0 {
				inputTokens = roundUsage.TotalTokens
			}
			// DeepSeek multi-turn history omits reasoning_content, so active context excludes reasoning_tokens.
			visibleCompletion := max(roundUsage.CompletionTokens-reasoningTokens, 0)
			lastContextTokens = inputTokens + visibleCompletion
			totalInputTokens += inputTokens
			totalOutputTokens += roundUsage.CompletionTokens
			totalReasoningTokens += reasoningTokens
			totalCacheRead += cacheRead
			if roundUsage.TotalTokens > 0 {
				estimatedTokens += roundUsage.TotalTokens
			}
		}

		trimmedText := strings.TrimSpace(roundText)
		if trimmedText != "" {
			finalText = trimmedText
		}

		if len(toolCalls) == 0 || len(tools) == 0 {
			break
		}

		// Close any pre-tool note segment so TurnTimeline separates intermediate text from the final answer.
		if emit != nil && trimmedText != "" {
			emit(model.StreamEvent{
				Type:      "text_end",
				ThreadID:  req.ThreadID,
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		}

		messages = append(messages, deepSeekMessage{
			Role:      "assistant",
			Content:   roundText,
			ToolCalls: toolCalls,
		})
		for _, tc := range toolCalls {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			res := executeDeepSeekTool(ctx, req, tc, emit)
			messages = append(messages, deepSeekMessage{
				Role:       "tool",
				ToolCallID: tc.ID,
				Name:       tc.Function.Name,
				Content:    res.Output,
			})
		}
	}

	if estimatedTokens == 0 {
		estimatedTokens = int64((len(userPrompt) + len(finalText) + 3) / 4)
	}

	var usage *model.TokenUsage
	if hasAnyUsage {
		usage = &model.TokenUsage{
			InputTokens:     totalInputTokens,
			OutputTokens:    totalOutputTokens,
			ReasoningTokens: totalReasoningTokens,
			CacheReadTokens: totalCacheRead,
			ContextTokens:   lastContextTokens,
			ContextWindow:   ContextWindowForModel(actualModel),
		}
		fillUsageEstimates(usage, actualModel, totalCacheRead, 0)
		if emit != nil {
			emit(tokenUsageEvent(req.ThreadID, usage, time.Now().UTC().Format(time.RFC3339)))
		}
	}

	if req.ThreadID != "" && finalText != "" {
		a.mu.Lock()
		next := append(history,
			deepSeekMessage{Role: "user", Content: userPrompt},
			deepSeekMessage{Role: "assistant", Content: finalText},
		)
		if len(next) > 40 {
			next = next[len(next)-40:]
		}
		a.sessions[req.ThreadID] = next
		a.mu.Unlock()
	}

	return &TurnResult{
		ResponseText:    finalText,
		EstimatedTokens: estimatedTokens,
		ActualModelID:   actualModel,
		Usage:           usage,
	}, nil
}

func (a *DeepSeekAdapter) callCompletion(
	ctx context.Context,
	endpoint string,
	wireModel string,
	req TurnRequest,
	messages []deepSeekMessage,
	tools []deepSeekToolDef,
	emit EmitFunc,
) (responseText string, toolCalls []deepSeekToolCall, actualModel string, rawUsage *deepSeekUsage, rateLimited bool, err error) {
	payload := map[string]any{
		"model":          wireModel,
		"messages":       messages,
		"stream":         true,
		"stream_options": map[string]any{"include_usage": true},
	}
	if len(tools) > 0 {
		payload["tools"] = tools
	}
	// Without an effort DeepSeek thinks at its default, high.
	if req.ReasoningEffort.Valid() {
		payload["reasoning_effort"] = req.ReasoningEffort.Nearest(DeepSeekEfforts)
	}
	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return "", nil, wireModel, nil, false, err
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(bodyBytes))
	if err != nil {
		return "", nil, wireModel, nil, false, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "text/event-stream")
	if apiKey := strings.TrimSpace(req.APIKey); apiKey != "" {
		httpReq.Header.Set("Authorization", "Bearer "+apiKey)
	}
	for k, v := range req.Headers {
		if strings.TrimSpace(k) != "" {
			httpReq.Header.Set(k, v)
		}
	}

	client := a.Client
	if client == nil {
		client = http.DefaultClient
	}
	resp, err := client.Do(httpReq)
	if err != nil {
		return "", nil, wireModel, nil, false, err
	}
	defer resp.Body.Close()

	providerName := string(req.Provider)
	if providerName == "" {
		providerName = string(model.ProviderDeepSeek)
	}
	if resp.StatusCode == http.StatusTooManyRequests || resp.StatusCode == 529 {
		return "", nil, wireModel, nil, true, fmt.Errorf("%s rate limited (HTTP %d)", providerName, resp.StatusCode)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		errBody, _ := io.ReadAll(io.LimitReader(resp.Body, 4096))
		msg := strings.TrimSpace(string(errBody))
		if msg == "" {
			msg = resp.Status
		}
		return "", nil, wireModel, nil, false, fmt.Errorf("%s upstream HTTP %d: %s", providerName, resp.StatusCode, msg)
	}

	var textBuf strings.Builder
	actualModel = wireModel

	contentType := strings.ToLower(resp.Header.Get("Content-Type"))
	if strings.Contains(contentType, "text/event-stream") {
		accCalls := map[int]*deepSeekToolCall{}
		sc := bufio.NewScanner(resp.Body)
		sc.Buffer(make([]byte, 16*1024), 2*1024*1024)
		for sc.Scan() {
			line := strings.TrimSpace(sc.Text())
			if line == "" || !strings.HasPrefix(line, "data:") {
				continue
			}
			data := strings.TrimSpace(strings.TrimPrefix(line, "data:"))
			if data == "" || data == "[DONE]" {
				continue
			}
			var chunk struct {
				Model   string `json:"model"`
				Choices []struct {
					Delta struct {
						Content          string `json:"content"`
						ReasoningContent string `json:"reasoning_content"`
						Reasoning        string `json:"reasoning"`
						ToolCalls        []struct {
							Index    int    `json:"index"`
							ID       string `json:"id"`
							Type     string `json:"type"`
							Function struct {
								Name      string `json:"name"`
								Arguments string `json:"arguments"`
							} `json:"function"`
						} `json:"tool_calls"`
					} `json:"delta"`
				} `json:"choices"`
				Usage *deepSeekUsage `json:"usage"`
			}
			if json.Unmarshal([]byte(data), &chunk) != nil {
				continue
			}
			if chunk.Model != "" {
				actualModel = chunk.Model
			}
			if chunk.Usage != nil {
				u := *chunk.Usage
				rawUsage = &u
			}
			for _, c := range chunk.Choices {
				reasoning := c.Delta.ReasoningContent
				if reasoning == "" {
					reasoning = c.Delta.Reasoning
				}
				if reasoning != "" && emit != nil {
					emit(model.StreamEvent{
						Type:      "thinking",
						ThreadID:  req.ThreadID,
						Delta:     reasoning,
						Timestamp: time.Now().UTC().Format(time.RFC3339),
					})
				}
				if c.Delta.Content != "" {
					textBuf.WriteString(c.Delta.Content)
					if emit != nil {
						emit(model.StreamEvent{
							Type:      "delta",
							ThreadID:  req.ThreadID,
							Delta:     c.Delta.Content,
							Timestamp: time.Now().UTC().Format(time.RFC3339),
						})
					}
				}
				for _, tc := range c.Delta.ToolCalls {
					cur, ok := accCalls[tc.Index]
					if !ok {
						cur = &deepSeekToolCall{Type: "function"}
						accCalls[tc.Index] = cur
					}
					if tc.ID != "" {
						cur.ID = tc.ID
					}
					if tc.Type != "" {
						cur.Type = tc.Type
					}
					if tc.Function.Name != "" {
						cur.Function.Name += tc.Function.Name
					}
					if tc.Function.Arguments != "" {
						cur.Function.Arguments += tc.Function.Arguments
					}
				}
			}
		}
		if err := sc.Err(); err != nil {
			return "", nil, actualModel, rawUsage, false, fmt.Errorf("read %s stream: %w", providerName, err)
		}
		if len(accCalls) > 0 {
			indices := make([]int, 0, len(accCalls))
			for idx := range accCalls {
				indices = append(indices, idx)
			}
			sort.Ints(indices)
			for _, idx := range indices {
				tc := accCalls[idx]
				if tc.Function.Name == "" {
					continue
				}
				if tc.ID == "" {
					tc.ID = fmt.Sprintf("call_%d", idx)
				}
				if tc.Type == "" {
					tc.Type = "function"
				}
				toolCalls = append(toolCalls, *tc)
			}
		}
	} else {
		var doc struct {
			Model   string `json:"model"`
			Choices []struct {
				Message struct {
					Content   string             `json:"content"`
					ToolCalls []deepSeekToolCall `json:"tool_calls"`
				} `json:"message"`
			} `json:"choices"`
			Usage *deepSeekUsage `json:"usage"`
		}
		if err := json.NewDecoder(resp.Body).Decode(&doc); err != nil {
			return "", nil, actualModel, nil, false, fmt.Errorf("decode %s response: %w", providerName, err)
		}
		if doc.Model != "" {
			actualModel = doc.Model
		}
		if doc.Usage != nil {
			u := *doc.Usage
			rawUsage = &u
		}
		if len(doc.Choices) > 0 {
			msg := doc.Choices[0].Message
			if msg.Content != "" {
				textBuf.WriteString(msg.Content)
				if emit != nil {
					emit(model.StreamEvent{
						Type:      "delta",
						ThreadID:  req.ThreadID,
						Delta:     msg.Content,
						Timestamp: time.Now().UTC().Format(time.RFC3339),
					})
				}
			}
			for i, tc := range msg.ToolCalls {
				if tc.Function.Name == "" {
					continue
				}
				if tc.ID == "" {
					tc.ID = fmt.Sprintf("call_%d", i)
				}
				if tc.Type == "" {
					tc.Type = "function"
				}
				toolCalls = append(toolCalls, tc)
			}
		}
	}

	return textBuf.String(), toolCalls, actualModel, rawUsage, false, nil
}
