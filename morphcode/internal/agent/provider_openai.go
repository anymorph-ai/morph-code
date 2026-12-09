package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const defaultDeepSeekBaseURL = "https://api.deepseek.com/v1"

var deepSeekEfforts = []model.ReasoningEffort{model.EffortLow, model.EffortHigh, model.EffortMax}

func (c *ProviderClient) streamOpenAICompat(ctx context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
	wireModel := strings.TrimSpace(req.WireModel)
	isCustom := strings.TrimSpace(req.CustomProviderID) != ""
	baseURL := strings.TrimRight(strings.TrimSpace(req.BaseURL), "/")
	if !isCustom {
		if wireModel == "" {
			wireModel = "deepseek-chat"
		}
		if baseURL == "" {
			baseURL = defaultDeepSeekBaseURL
		}
		if strings.TrimSpace(req.APIKey) == "" {
			return nil, fmt.Errorf("deepseek API key is required (set DEEPSEEK_API_KEY or configure in providers.json)")
		}
	} else if baseURL == "" {
		return nil, fmt.Errorf("custom provider %q requires a baseUrl", req.CustomProviderID)
	}
	endpoint := baseURL + "/chat/completions"

	wireMessages := buildOpenAICompatMessages(req.SystemPrompt, req.DynamicContext, req.Messages)

	payload := map[string]any{
		"model":          wireModel,
		"messages":       wireMessages,
		"stream":         true,
		"stream_options": map[string]any{"include_usage": true},
	}
	if req.MaxTokens > 0 {
		payload["max_tokens"] = req.MaxTokens
	}
	if !isCustom && req.ReasoningEffort.Valid() {
		payload["reasoning_effort"] = string(req.ReasoningEffort.Nearest(deepSeekEfforts))
	}
	if len(req.Tools) > 0 {
		wireTools := make([]map[string]any, 0, len(req.Tools))
		for _, t := range req.Tools {
			params := t.Parameters
			if params == nil {
				params = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			wireTools = append(wireTools, map[string]any{
				"type": "function",
				"function": map[string]any{
					"name":        t.Name,
					"description": t.Description,
					"parameters":  params,
				},
			})
		}
		payload["tools"] = wireTools
		if req.ToolChoice == "none" {
			payload["tool_choice"] = "none"
		} else if req.ToolChoice == "any" {
			payload["tool_choice"] = "required"
		} else {
			payload["tool_choice"] = "auto"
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
	if apiKey := strings.TrimSpace(req.APIKey); apiKey != "" {
		httpReq.Header.Set("Authorization", "Bearer "+apiKey)
	}
	applyCustomHeaders(httpReq.Header, req.Headers)

	resp, err := c.httpClient().Do(httpReq)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()

	prov := req.Provider
	if prov == "" {
		prov = model.ProviderDeepSeek
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		pErr := classifyHTTPError(prov, resp)
		return &LLMResponse{RateLimited: pErr.RateLimited, ActualModel: wireModel}, pErr
	}

	return parseOpenAICompatSSE(resp.Body, prov, wireModel, cb)
}

func buildOpenAICompatMessages(systemPrompt, dynamicContext string, msgs []Message) []map[string]any {
	out := make([]map[string]any, 0, len(msgs)+1)
	if sp := strings.TrimSpace(systemPrompt); sp != "" {
		out = append(out, map[string]any{"role": "system", "content": sp})
	}
	for _, m := range msgs {
		switch m.Role {
		case RoleUser:
			hasImage := false
			for _, b := range m.Content {
				if b.Type == BlockImage && b.Data != "" {
					hasImage = true
					break
				}
			}
			if !hasImage {
				if txt := m.TextContent(); strings.TrimSpace(txt) != "" {
					out = append(out, map[string]any{"role": "user", "content": txt})
				}
			} else {
				var parts []map[string]any
				for _, b := range m.Content {
					switch b.Type {
					case BlockText:
						if strings.TrimSpace(b.Text) != "" {
							parts = append(parts, map[string]any{"type": "text", "text": b.Text})
						}
					case BlockImage:
						if b.Data != "" {
							mt := b.MimeType
							if mt == "" {
								mt = "image/png"
							}
							parts = append(parts, map[string]any{
								"type": "image_url",
								"image_url": map[string]any{
									"url": fmt.Sprintf("data:%s;base64,%s", mt, b.Data),
								},
							})
						}
					}
				}
				if len(parts) > 0 {
					out = append(out, map[string]any{"role": "user", "content": parts})
				}
			}

		case RoleAssistant:
			msg := map[string]any{"role": "assistant"}
			var textBuf, thinkBuf strings.Builder
			var wireCalls []map[string]any
			for _, b := range m.Content {
				switch b.Type {
				case BlockThinking:
					thinkBuf.WriteString(b.Thinking)
				case BlockText:
					textBuf.WriteString(b.Text)
				case BlockToolCall:
					argsStr := strings.TrimSpace(string(b.Arguments))
					if argsStr == "" {
						argsStr = "{}"
					}
					wireCalls = append(wireCalls, map[string]any{
						"id":   b.ID,
						"type": "function",
						"function": map[string]any{
							"name":      b.Name,
							"arguments": argsStr,
						},
					})
				}
			}
			if textBuf.Len() > 0 {
				msg["content"] = textBuf.String()
			} else {
				msg["content"] = ""
			}
			// DeepSeek thinking mode expects reasoning_content replayed on assistant tool-call turns.
			if thinkBuf.Len() > 0 && len(wireCalls) > 0 {
				msg["reasoning_content"] = thinkBuf.String()
			}
			if len(wireCalls) > 0 {
				msg["tool_calls"] = wireCalls
			}
			out = append(out, msg)

		case RoleToolResult:
			txt := m.TextContent()
			if txt == "" {
				txt = "(ok)"
			}
			out = append(out, map[string]any{
				"role":         "tool",
				"tool_call_id": m.ToolCallID,
				"content":      txt,
			})
		}
	}
	if dc := strings.TrimSpace(dynamicContext); dc != "" {
		appendDynamicContextToLastUser(out, dc)
	}
	return out
}

// appendDynamicContextToLastUser attaches volatile runtime state to the tail user message so
// the leading system prompt and earlier conversation stay prefix-cached on DeepSeek/OpenAI-compat
// servers without breaking strict assistant(tool_calls) -> tool ordering.
func appendDynamicContextToLastUser(wireMsgs []map[string]any, dynamicCtx string) {
	block := "\n\n<runtime_context>\n" + dynamicCtx + "\n</runtime_context>"
	for i := len(wireMsgs) - 1; i >= 0; i-- {
		if wireMsgs[i]["role"] != "user" {
			continue
		}
		switch c := wireMsgs[i]["content"].(type) {
		case string:
			wireMsgs[i]["content"] = c + block
			return
		case []map[string]any:
			wireMsgs[i]["content"] = append(c, map[string]any{"type": "text", "text": strings.TrimPrefix(block, "\n\n")})
			return
		}
	}
}

func parseOpenAICompatSSE(body interface{ Read([]byte) (int, error) }, provider model.Provider, defaultModel string, cb StreamCallbacks) (*LLMResponse, error) {
	sc := bufio.NewScanner(body)
	bufPtr := getSSEBuf()
	defer putSSEBuf(bufPtr)
	sc.Buffer(*bufPtr, 8*1024*1024)

	res := &LLMResponse{
		Message:     Message{Role: RoleAssistant, Provider: provider, ModelID: defaultModel},
		ActualModel: defaultModel,
		StopReason:  StopEndTurn,
	}

	var textBuf strings.Builder
	var thinkBuf strings.Builder

	type accCall struct {
		id   string
		name string
		args strings.Builder
	}
	calls := make(map[int]*accCall, 4)

	var sawTerminal bool
	for sc.Scan() {
		lineBytes := sc.Bytes()
		if isSSEDoneLine(lineBytes) {
			sawTerminal = true
			continue
		}
		dataBytes, ok := extractSSEDataBytes(lineBytes)
		if !ok {
			continue
		}

		var chunk struct {
			ID      string `json:"id"`
			Model   string `json:"model"`
			Choices []struct {
				FinishReason string `json:"finish_reason"`
				Delta        struct {
					Content          string `json:"content"`
					ReasoningContent string `json:"reasoning_content"`
					Reasoning        string `json:"reasoning"`
					ToolCalls        []struct {
						Index    int    `json:"index"`
						ID       string `json:"id"`
						Function struct {
							Name      string `json:"name"`
							Arguments string `json:"arguments"`
						} `json:"function"`
					} `json:"tool_calls"`
				} `json:"delta"`
			} `json:"choices"`
			Usage *struct {
				PromptTokens        int64 `json:"prompt_tokens"`
				CompletionTokens    int64 `json:"completion_tokens"`
				TotalTokens         int64 `json:"total_tokens"`
				PromptTokensDetails *struct {
					CachedTokens int64 `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"usage"`
		}
		if json.Unmarshal(dataBytes, &chunk) != nil {
			continue
		}
		if chunk.ID != "" {
			res.ResponseID = chunk.ID
		}
		if chunk.Model != "" {
			res.ActualModel = chunk.Model
			res.Message.ModelID = chunk.Model
		}
		if chunk.Usage != nil {
			res.Usage.InputTokens = chunk.Usage.PromptTokens
			res.Usage.OutputTokens = chunk.Usage.CompletionTokens
			res.Usage.TotalTokens = chunk.Usage.TotalTokens
			if chunk.Usage.PromptTokensDetails != nil {
				res.Usage.CacheReadTokens = chunk.Usage.PromptTokensDetails.CachedTokens
			}
			if res.Usage.TotalTokens == 0 {
				res.Usage.TotalTokens = res.Usage.InputTokens + res.Usage.OutputTokens
			}
		}

		for _, ch := range chunk.Choices {
			rc := ch.Delta.ReasoningContent
			if rc == "" {
				rc = ch.Delta.Reasoning
			}
			if rc != "" {
				thinkBuf.WriteString(rc)
				if cb.OnThinkingDelta != nil {
					cb.OnThinkingDelta(rc)
				}
			}
			if ch.Delta.Content != "" {
				textBuf.WriteString(ch.Delta.Content)
				if cb.OnTextDelta != nil {
					cb.OnTextDelta(ch.Delta.Content)
				}
			}
			for _, tc := range ch.Delta.ToolCalls {
				ac := calls[tc.Index]
				if ac == nil {
					ac = &accCall{}
					calls[tc.Index] = ac
				}
				if tc.ID != "" {
					ac.id = tc.ID
				}
				if tc.Function.Name != "" {
					ac.name += tc.Function.Name
				}
				if tc.Function.Arguments != "" {
					ac.args.WriteString(tc.Function.Arguments)
				}
			}
			if ch.FinishReason != "" {
				sawTerminal = true
			}
			if ch.FinishReason == "length" {
				res.StopReason = StopMaxTokens
			} else if ch.FinishReason == "tool_calls" {
				res.StopReason = StopToolUse
			}
		}
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("read deepseek stream: %w", err)
	}
	if !sawTerminal {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: 502,
			Message:    "openai-compat stream terminated before completion",
			Retryable:  true,
		}
	}

	if thinkBuf.Len() > 0 {
		res.Message.Content = append(res.Message.Content, ContentBlock{
			Type:     BlockThinking,
			Thinking: thinkBuf.String(),
		})
	}
	if textBuf.Len() > 0 {
		res.Message.Content = append(res.Message.Content, ContentBlock{
			Type: BlockText,
			Text: textBuf.String(),
		})
	}
	hitMaxTokens := res.StopReason == StopMaxTokens
	hasToolCalls := false
	if len(calls) > 0 {
		idxs := make([]int, 0, len(calls))
		for idx := range calls {
			idxs = append(idxs, idx)
		}
		sort.Ints(idxs)
		for i, idx := range idxs {
			ac := calls[idx]
			if ac.name == "" {
				continue
			}
			cid := ac.id
			if cid == "" {
				cid = fmt.Sprintf("ds_call_%d", idx)
			}
			argsStr := strings.TrimSpace(ac.args.String())
			invalidJSON := argsStr != "" && !json.Valid([]byte(argsStr))
			if invalidJSON || (hitMaxTokens && i == len(idxs)-1) {
				res.TruncatedToolCalls = append(res.TruncatedToolCalls, ac.name)
				continue
			}
			if argsStr == "" {
				argsStr = "{}"
			}
			tc := ContentBlock{
				Type:      BlockToolCall,
				ID:        cid,
				Name:      ac.name,
				Arguments: json.RawMessage(argsStr),
			}
			res.Message.Content = append(res.Message.Content, tc)
			hasToolCalls = true
			if cb.OnToolCall != nil {
				cb.OnToolCall(tc)
			}
		}
	}
	if hitMaxTokens {
		res.StopReason = StopMaxTokens
	} else if len(res.TruncatedToolCalls) > 0 && !hasToolCalls {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: 502,
			Message:    fmt.Sprintf("openai-compat stream returned incomplete tool call (%s)", strings.Join(res.TruncatedToolCalls, ", ")),
			Retryable:  true,
		}
	} else if hasToolCalls {
		res.StopReason = StopToolUse
	}
	return res, nil
}
