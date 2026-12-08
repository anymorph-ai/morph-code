package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	anthropicVersion       = "2023-06-01"
	defaultAnthropicOrigin = "https://api.anthropic.com"
)

func (c *ProviderClient) streamAnthropic(ctx context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
	wireModel := strings.TrimSpace(req.WireModel)
	if wireModel == "" {
		wireModel = "claude-sonnet-5-5"
	}
	baseURL := strings.TrimRight(strings.TrimSpace(req.BaseURL), "/")
	if baseURL == "" {
		baseURL = defaultAnthropicOrigin
	}
	endpoint := baseURL + "/v1/messages"
	if strings.HasSuffix(baseURL, "/v1") {
		endpoint = baseURL + "/messages"
	}
	isCustom := strings.TrimSpace(req.CustomProviderID) != ""
	if !isCustom && strings.TrimSpace(req.APIKey) == "" {
		return nil, fmt.Errorf("anthropic API key is required (set ANTHROPIC_API_KEY or configure in providers.json)")
	}

	maxTokens := req.MaxTokens
	if maxTokens <= 0 {
		maxTokens = 16384
	}

	// Build system blocks. DynamicContext is appended AFTER the cached static block so
	// volatile state (todos, git branch, date) never busts the static prefix cache.
	var systemBlocks []map[string]any
	if sp := strings.TrimSpace(req.SystemPrompt); sp != "" {
		blk := map[string]any{
			"type": "text",
			"text": sp,
		}
		if !isCustom {
			blk["cache_control"] = map[string]any{"type": "ephemeral"}
		}
		systemBlocks = append(systemBlocks, blk)
	}
	if dc := strings.TrimSpace(req.DynamicContext); dc != "" {
		systemBlocks = append(systemBlocks, map[string]any{
			"type": "text",
			"text": dc,
		})
	}

	// Build wire messages (merging consecutive user/tool_result turns as required by Anthropic).
	wireMessages := buildAnthropicMessages(req.Messages, req.WireModel)
	if len(wireMessages) == 0 {
		wireMessages = []map[string]any{{"role": "user", "content": "Continue."}}
	}
	// Mark the last user message with a prompt-cache breakpoint so multi-step loops reuse prefix cache.
	markLastAnthropicUserCache(wireMessages)

	payload := map[string]any{
		"model":      wireModel,
		"max_tokens": maxTokens,
		"stream":     true,
		"messages":   wireMessages,
	}
	if len(systemBlocks) > 0 {
		payload["system"] = systemBlocks
	}

	if len(req.Tools) > 0 {
		wireTools := make([]map[string]any, 0, len(req.Tools))
		for i, t := range req.Tools {
			schema := t.Parameters
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			wt := map[string]any{
				"name":         t.Name,
				"description":  t.Description,
				"input_schema": schema,
			}
			if i == len(req.Tools)-1 {
				wt["cache_control"] = map[string]any{"type": "ephemeral"}
			}
			wireTools = append(wireTools, wt)
		}
		payload["tools"] = wireTools
		if req.ToolChoice == "none" {
			payload["tool_choice"] = map[string]any{"type": "none"}
		} else if req.ToolChoice == "any" {
			payload["tool_choice"] = map[string]any{"type": "any"}
		}
	}

	// Adaptive thinking / reasoning effort.
	// Modern Claude models (4.6+, 5.x) support type="adaptive" with output_config.effort so
	// changing reasoning effort mid-session does not change thinking.budget_tokens or bust
	// Anthropic's prompt cache on the conversation history.
	if req.ReasoningEffort.Valid() {
		effort := mapAnthropicEffort(req.ReasoningEffort)
		payload["output_config"] = map[string]any{"effort": effort}
		if supportsAnthropicAdaptiveThinking(wireModel, isCustom) {
			payload["thinking"] = map[string]any{"type": "adaptive"}
		} else {
			budget := anthropicThinkingBudget(req.ReasoningEffort, maxTokens)
			if budget > 0 {
				payload["thinking"] = map[string]any{
					"type":          "enabled",
					"budget_tokens": budget,
				}
				if maxTokens <= budget {
					payload["max_tokens"] = budget + 8192
				}
			}
		}
	}

	bodyBytes, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}

	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, endpoint, bytes.NewReader(bodyBytes))
	if err != nil {
		return nil, err
	}
	httpReq.Header.Set("Content-Type", "application/json")
	httpReq.Header.Set("Accept", "text/event-stream")
	httpReq.Header.Set("anthropic-version", anthropicVersion)
	if apiKey := strings.TrimSpace(req.APIKey); apiKey != "" {
		httpReq.Header.Set("x-api-key", apiKey)
	}
	applyCustomHeaders(httpReq.Header, req.Headers)

	resp, err := c.httpClient().Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	prov := req.Provider
	if prov == "" {
		prov = model.ProviderClaude
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		pErr := classifyHTTPError(prov, resp)
		return &LLMResponse{RateLimited: pErr.RateLimited, ActualModel: wireModel}, pErr
	}

	return parseAnthropicSSE(resp.Body, prov, wireModel, cb)
}

func supportsAnthropicAdaptiveThinking(wireModel string, isCustom bool) bool {
	if isCustom {
		return false
	}
	lower := strings.ToLower(strings.TrimSpace(wireModel))
	if !strings.HasPrefix(lower, "claude-") || strings.Contains(lower, "haiku") {
		return false
	}
	for _, marker := range []string{"-4-6", "-4.6", "-4-7", "-4.7", "-4-8", "-4.8", "-4-9", "-4.9", "-5-", "-5.", "-6-", "-6."} {
		if strings.Contains(lower, marker) {
			return true
		}
	}
	return false
}

func mapAnthropicEffort(e model.ReasoningEffort) string {
	switch e {
	case model.EffortLow:
		return "low"
	case model.EffortMedium:
		return "medium"
	case model.EffortHigh:
		return "high"
	case model.EffortXHigh, model.EffortMax:
		return "max"
	default:
		return "medium"
	}
}

func anthropicThinkingBudget(e model.ReasoningEffort, maxTokens int) int {
	switch e {
	case model.EffortLow:
		return 2048
	case model.EffortMedium:
		return 6144
	case model.EffortHigh:
		return 12288
	case model.EffortXHigh:
		return 20480
	case model.EffortMax:
		return 32768
	default:
		return 0
	}
}

func buildAnthropicMessages(msgs []Message, wireModel string) []map[string]any {
	var out []map[string]any
	appendRole := func(role string, blocks []map[string]any) {
		if len(blocks) == 0 {
			return
		}
		if len(out) > 0 && out[len(out)-1]["role"] == role {
			existing := out[len(out)-1]["content"].([]map[string]any)
			out[len(out)-1]["content"] = append(existing, blocks...)
			return
		}
		out = append(out, map[string]any{"role": role, "content": blocks})
	}

	for _, m := range msgs {
		switch m.Role {
		case RoleUser:
			var blocks []map[string]any
			for _, b := range m.Content {
				switch b.Type {
				case BlockText:
					if strings.TrimSpace(b.Text) != "" {
						blocks = append(blocks, map[string]any{"type": "text", "text": b.Text})
					}
				case BlockImage:
					if b.Data != "" {
						mt := b.MimeType
						if mt == "" {
							mt = "image/png"
						}
						blocks = append(blocks, map[string]any{
							"type": "image",
							"source": map[string]any{
								"type":       "base64",
								"media_type": mt,
								"data":       b.Data,
							},
						})
					}
				}
			}
			appendRole("user", blocks)

		case RoleToolResult:
			var contentItems []map[string]any
			for _, b := range m.Content {
				switch b.Type {
				case BlockText:
					contentItems = append(contentItems, map[string]any{"type": "text", "text": b.Text})
				case BlockImage:
					if b.Data != "" {
						mt := b.MimeType
						if mt == "" {
							mt = "image/png"
						}
						contentItems = append(contentItems, map[string]any{
							"type": "image",
							"source": map[string]any{
								"type":       "base64",
								"media_type": mt,
								"data":       b.Data,
							},
						})
					}
				}
			}
			if len(contentItems) == 0 {
				contentItems = append(contentItems, map[string]any{"type": "text", "text": "(empty)"})
			}
			tr := map[string]any{
				"type":        "tool_result",
				"tool_use_id": m.ToolCallID,
				"content":     contentItems,
			}
			if m.IsError {
				tr["is_error"] = true
			}
			appendRole("user", []map[string]any{tr})

		case RoleAssistant:
			var blocks []map[string]any
			sameProvider := m.Provider == model.ProviderClaude && (m.ModelID == "" || m.ModelID == wireModel)
			for _, b := range m.Content {
				switch b.Type {
				case BlockThinking:
					if sameProvider && b.ThinkingSignature != "" && b.Thinking != "" {
						blocks = append(blocks, map[string]any{
							"type":      "thinking",
							"thinking":  b.Thinking,
							"signature": b.ThinkingSignature,
						})
					}
				case BlockText:
					if strings.TrimSpace(b.Text) != "" {
						blocks = append(blocks, map[string]any{"type": "text", "text": b.Text})
					}
				case BlockToolCall:
					var inputObj any = map[string]any{}
					if len(b.Arguments) > 0 {
						var parsed any
						if json.Unmarshal(b.Arguments, &parsed) == nil && parsed != nil {
							inputObj = parsed
						}
					}
					blocks = append(blocks, map[string]any{
						"type":  "tool_use",
						"id":    b.ID,
						"name":  b.Name,
						"input": inputObj,
					})
				}
			}
			appendRole("assistant", blocks)
		}
	}
	return out
}

func markLastAnthropicUserCache(msgs []map[string]any) {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i]["role"] != "user" {
			continue
		}
		blocks, ok := msgs[i]["content"].([]map[string]any)
		if !ok || len(blocks) == 0 {
			return
		}
		blocks[len(blocks)-1]["cache_control"] = map[string]any{"type": "ephemeral"}
		return
	}
}

type anthropicSSEEvent struct {
	Type         string `json:"type"`
	Index        int    `json:"index"`
	Error        *struct {
		Message string `json:"message"`
	} `json:"error"`
	Message      *struct {
		ID    string `json:"id"`
		Model string `json:"model"`
		Usage *struct {
			InputTokens              int64 `json:"input_tokens"`
			CacheReadInputTokens     int64 `json:"cache_read_input_tokens"`
			CacheCreationInputTokens int64 `json:"cache_creation_input_tokens"`
		} `json:"usage"`
	} `json:"message"`
	ContentBlock *struct {
		Type     string `json:"type"`
		ID       string `json:"id"`
		Name     string `json:"name"`
		Text     string `json:"text"`
		Thinking string `json:"thinking"`
	} `json:"content_block"`
	Delta        *struct {
		Type        string `json:"type"`
		Text        string `json:"text"`
		Thinking    string `json:"thinking"`
		Signature   string `json:"signature"`
		PartialJSON string `json:"partial_json"`
		StopReason  string `json:"stop_reason"`
	} `json:"delta"`
	Usage        *struct {
		InputTokens              int64 `json:"input_tokens"`
		OutputTokens             int64 `json:"output_tokens"`
		CacheReadInputTokens     int64 `json:"cache_read_input_tokens"`
		CacheCreationInputTokens int64 `json:"cache_creation_input_tokens"`
	} `json:"usage"`
}

func parseAnthropicSSE(body interface{ Read([]byte) (int, error) }, provider model.Provider, defaultModel string, cb StreamCallbacks) (*LLMResponse, error) {
	sc := bufio.NewScanner(body)
	bufPtr := getSSEBuf()
	defer putSSEBuf(bufPtr)
	sc.Buffer(*bufPtr, 8*1024*1024)

	type activeBlock struct {
		kind      string
		id        string
		name      string
		text      strings.Builder
		thinking  strings.Builder
		signature strings.Builder
		jsonArgs  strings.Builder
	}
	blocksByIdx := make(map[int]*activeBlock, 4)
	var blockOrder []int

	res := &LLMResponse{
		Message:     Message{Role: RoleAssistant, Provider: provider, ModelID: defaultModel},
		ActualModel: defaultModel,
		StopReason:  StopEndTurn,
	}

	var eventType string
	for sc.Scan() {
		lineBytes := sc.Bytes()
		if evName, ok := extractSSEEventBytes(lineBytes); ok {
			eventType = string(evName)
			continue
		}
		dataBytes, ok := extractSSEDataBytes(lineBytes)
		if !ok {
			continue
		}

		var ev anthropicSSEEvent
		if json.Unmarshal(dataBytes, &ev) != nil {
			continue
		}
		if ev.Type != "" {
			eventType = ev.Type
		}

		switch eventType {
		case "error":
			msg := ""
			if ev.Error != nil {
				msg = ev.Error.Message
			}
			if msg == "" {
				msg = string(dataBytes)
			}
			return nil, &ProviderError{
				Provider:        provider,
				StatusCode:      500,
				Message:         msg,
				ContextOverflow: IsContextOverflowMessage(msg),
				Retryable:       strings.Contains(strings.ToLower(msg), "overloaded"),
			}

		case "message_start":
			if ev.Message != nil {
				if ev.Message.ID != "" {
					res.ResponseID = ev.Message.ID
				}
				if ev.Message.Model != "" {
					res.ActualModel = ev.Message.Model
					res.Message.ModelID = ev.Message.Model
				}
				if u := ev.Message.Usage; u != nil {
					res.Usage.InputTokens += u.InputTokens
					res.Usage.CacheReadTokens += u.CacheReadInputTokens
					res.Usage.CacheWriteTokens += u.CacheCreationInputTokens
				}
			}

		case "content_block_start":
			if ev.ContentBlock == nil {
				continue
			}
			idx := ev.Index
			kind := ev.ContentBlock.Type
			ab := &activeBlock{kind: kind}
			if kind == "tool_use" {
				ab.id = ev.ContentBlock.ID
				ab.name = ev.ContentBlock.Name
			} else if kind == "text" {
				if initText := ev.ContentBlock.Text; initText != "" {
					ab.text.WriteString(initText)
					if cb.OnTextDelta != nil {
						cb.OnTextDelta(initText)
					}
				}
			} else if kind == "thinking" {
				if initThink := ev.ContentBlock.Thinking; initThink != "" {
					ab.thinking.WriteString(initThink)
					if cb.OnThinkingDelta != nil {
						cb.OnThinkingDelta(initThink)
					}
				}
			}
			blocksByIdx[idx] = ab
			blockOrder = append(blockOrder, idx)

		case "content_block_delta":
			ab := blocksByIdx[ev.Index]
			if ab == nil || ev.Delta == nil {
				continue
			}
			switch ev.Delta.Type {
			case "text_delta":
				if txt := ev.Delta.Text; txt != "" {
					ab.text.WriteString(txt)
					if cb.OnTextDelta != nil {
						cb.OnTextDelta(txt)
					}
				}
			case "thinking_delta":
				if th := ev.Delta.Thinking; th != "" {
					ab.thinking.WriteString(th)
					if cb.OnThinkingDelta != nil {
						cb.OnThinkingDelta(th)
					}
				}
			case "signature_delta":
				if sig := ev.Delta.Signature; sig != "" {
					ab.signature.WriteString(sig)
				}
			case "input_json_delta":
				if pj := ev.Delta.PartialJSON; pj != "" {
					ab.jsonArgs.WriteString(pj)
				}
			}

		case "message_delta":
			if ev.Delta != nil && ev.Delta.StopReason != "" {
				switch ev.Delta.StopReason {
				case "tool_use":
					res.StopReason = StopToolUse
				case "max_tokens":
					res.StopReason = StopMaxTokens
				default:
					res.StopReason = StopEndTurn
				}
			}
			if u := ev.Usage; u != nil {
				if u.OutputTokens > 0 {
					res.Usage.OutputTokens = u.OutputTokens
				}
				if u.InputTokens > 0 && res.Usage.InputTokens == 0 {
					res.Usage.InputTokens = u.InputTokens
				}
				if u.CacheReadInputTokens > 0 {
					res.Usage.CacheReadTokens = u.CacheReadInputTokens
				}
				if u.CacheCreationInputTokens > 0 {
					res.Usage.CacheWriteTokens = u.CacheCreationInputTokens
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("read anthropic stream: %w", err)
	}

	hasToolCalls := false
	for _, idx := range blockOrder {
		ab := blocksByIdx[idx]
		if ab == nil {
			continue
		}
		switch ab.kind {
		case "thinking":
			if ab.thinking.Len() > 0 || ab.signature.Len() > 0 {
				res.Message.Content = append(res.Message.Content, ContentBlock{
					Type:              BlockThinking,
					Thinking:          ab.thinking.String(),
					ThinkingSignature: ab.signature.String(),
				})
			}
		case "text":
			if ab.text.Len() > 0 {
				res.Message.Content = append(res.Message.Content, ContentBlock{
					Type: BlockText,
					Text: ab.text.String(),
				})
			}
		case "tool_use":
			rawArgs := strings.TrimSpace(ab.jsonArgs.String())
			if rawArgs == "" {
				rawArgs = "{}"
			}
			tc := ContentBlock{
				Type:      BlockToolCall,
				ID:        ab.id,
				Name:      ab.name,
				Arguments: json.RawMessage(rawArgs),
			}
			res.Message.Content = append(res.Message.Content, tc)
			hasToolCalls = true
			if cb.OnToolCall != nil {
				cb.OnToolCall(tc)
			}
		}
	}
	if hasToolCalls {
		res.StopReason = StopToolUse
	}
	res.Usage.TotalTokens = res.Usage.InputTokens + res.Usage.OutputTokens + res.Usage.CacheReadTokens + res.Usage.CacheWriteTokens
	return res, nil
}

func jsonInt64(v any) int64 {
	switch n := v.(type) {
	case float64:
		return int64(n)
	case int64:
		return n
	case int:
		return int64(n)
	case json.Number:
		i, _ := n.Int64()
		return i
	default:
		return 0
	}
}
