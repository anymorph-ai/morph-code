package agent

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"sort"
	"strconv"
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

	wireMessages := buildOpenAICompatMessages(req.SystemPrompt, req.DynamicContext, prepareRequestImages(req.Messages))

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

	prov := req.Provider
	if prov == "" {
		prov = model.ProviderDeepSeek
	}
	resp, err := c.httpClient().Do(httpReq)
	if err != nil {
		return nil, classifyTransportError(ctx, prov, "openai-compat request", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		pErr := classifyHTTPError(prov, resp)
		return &LLMResponse{RateLimited: pErr.RateLimited, ActualModel: wireModel}, pErr
	}

	res, parseErr := parseOpenAICompatSSE(resp.Body, prov, wireModel, cb)
	if parseErr != nil && ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return res, parseErr
}

func formatRuntimeContextUpdate(raw string) string {
	txt := strings.TrimSpace(raw)
	if txt == "" {
		return ""
	}
	if strings.HasPrefix(txt, "<runtime_context>") && strings.HasSuffix(txt, "</runtime_context>") {
		return txt
	}
	return "<runtime_context>\n" + txt + "\n</runtime_context>"
}

func messageHasUserContent(m Message) bool {
	for _, b := range m.Content {
		if b.Type == BlockText && strings.TrimSpace(b.Text) != "" {
			return true
		}
		if b.Type == BlockImage && b.Data != "" {
			return true
		}
	}
	return false
}

// lastUserMessageIndex returns the index of the latest actual RoleUser turn in msgs, ignoring
// synthetic metadata entries such as RoleContextUpdate and empty user shells.
func lastUserMessageIndex(msgs []Message) int {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == RoleUser && messageHasUserContent(msgs[i]) {
			return i
		}
	}
	return -1
}

func buildOpenAICompatMessages(systemPrompt, dynamicContext string, msgs []Message) []map[string]any {
	out := make([]map[string]any, 0, len(msgs)+1)
	if sp := strings.TrimSpace(systemPrompt); sp != "" {
		out = append(out, map[string]any{"role": "system", "content": sp})
	}
	lastUserIdx := lastUserMessageIndex(msgs)

	var pendingToolImages []map[string]any
	flushToolImages := func() {
		if len(pendingToolImages) == 0 {
			return
		}
		parts := make([]map[string]any, 0, len(pendingToolImages)+1)
		parts = append(parts, map[string]any{"type": "text", "text": "[Attached image from tool output]"})
		parts = append(parts, pendingToolImages...)
		out = append(out, map[string]any{"role": "user", "content": parts})
		pendingToolImages = nil
	}
	var unmatchedToolIDs map[string]bool
	var pendingContextUpdates []string
	flushContextUpdates := func() {
		if len(pendingContextUpdates) == 0 {
			return
		}
		for _, ctxText := range pendingContextUpdates {
			out = append(out, map[string]any{"role": "user", "content": ctxText})
		}
		pendingContextUpdates = nil
	}

	hasContextUpdate := false
	for i, m := range msgs {
		if m.Role != RoleToolResult && m.Role != RoleContextUpdate {
			unmatchedToolIDs = nil
			flushToolImages()
			flushContextUpdates()
		}
		switch m.Role {
		case RoleContextUpdate:
			if formatted := formatRuntimeContextUpdate(m.TextContent()); formatted != "" {
				hasContextUpdate = true
				if len(unmatchedToolIDs) > 0 {
					pendingContextUpdates = append(pendingContextUpdates, formatted)
				} else {
					flushToolImages()
					flushContextUpdates()
					out = append(out, map[string]any{"role": "user", "content": formatted})
				}
			}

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
			// Skip empty historical assistant messages (neither visible text nor tool calls)
			// so pre-fix empty turns never poison follow-up OpenAI-compat requests.
			if strings.TrimSpace(textBuf.String()) == "" && len(wireCalls) == 0 {
				continue
			}
			if textBuf.Len() > 0 {
				msg["content"] = textBuf.String()
			} else {
				msg["content"] = ""
			}
			// DeepSeek thinking mode only needs reasoning_content replayed on assistant tool-call
			// turns within the current in-progress user turn; stripping completed prior user turns
			// avoids resending historical chain-of-thought tokens on every follow-up turn.
			if i > lastUserIdx && thinkBuf.Len() > 0 && len(wireCalls) > 0 {
				msg["reasoning_content"] = thinkBuf.String()
			}
			if len(wireCalls) > 0 {
				msg["tool_calls"] = wireCalls
				unmatchedToolIDs = make(map[string]bool, len(wireCalls))
				for _, wc := range wireCalls {
					if id, _ := wc["id"].(string); id != "" {
						unmatchedToolIDs[id] = true
					}
				}
			}
			out = append(out, msg)

		case RoleToolResult:
			txt := m.TextContent()
			for _, b := range m.Content {
				if b.Type == BlockImage && b.Data != "" {
					mt := b.MimeType
					if mt == "" {
						mt = "image/png"
					}
					pendingToolImages = append(pendingToolImages, map[string]any{
						"type": "image_url",
						"image_url": map[string]any{
							"url": fmt.Sprintf("data:%s;base64,%s", mt, b.Data),
						},
					})
				}
			}
			if txt == "" {
				txt = "(ok)"
			}
			out = append(out, map[string]any{
				"role":         "tool",
				"tool_call_id": m.ToolCallID,
				"content":      txt,
			})
			if len(unmatchedToolIDs) > 0 {
				delete(unmatchedToolIDs, m.ToolCallID)
			}
		}
	}
	flushToolImages()
	flushContextUpdates()
	if !hasContextUpdate {
		if dc := strings.TrimSpace(dynamicContext); dc != "" {
			appendDynamicContextToLastUser(out, dc)
		}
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
	sc.Buffer(*bufPtr, maxSSEScannerBytes)

	res := &LLMResponse{
		Message:     Message{Role: RoleAssistant, Provider: provider, ModelID: defaultModel},
		ActualModel: defaultModel,
		StopReason:  StopEndTurn,
	}

	var textBuf strings.Builder
	var thinkBuf strings.Builder

	type accCall struct {
		id          string
		name        string
		args        strings.Builder
		emitted     bool
		emittedArgs string
	}
	calls := make(map[int]*accCall, 4)

	var (
		eventType      string
		sawTerminal    bool
		sawErrorFinish bool
		nonSSEBuf      bytes.Buffer
	)
	for sc.Scan() {
		lineBytes := sc.Bytes()
		trimmed := bytes.TrimSpace(lineBytes)
		if len(trimmed) == 0 {
			eventType = ""
			continue
		}
		if evName, ok := extractSSEEventBytes(lineBytes); ok {
			eventType = strings.ToLower(string(evName))
			continue
		}
		if isSSEDoneLine(lineBytes) {
			sawTerminal = true
			eventType = ""
			continue
		}
		dataBytes, ok := extractSSEDataBytes(lineBytes)
		if !ok {
			if trimmed[0] != ':' && !bytes.HasPrefix(trimmed, []byte("id:")) && !bytes.HasPrefix(trimmed, []byte("retry:")) {
				if nonSSEBuf.Len() < 8192 {
					if nonSSEBuf.Len() > 0 {
						nonSSEBuf.WriteByte('\n')
					}
					nonSSEBuf.Write(trimmed)
				}
			}
			continue
		}

		var chunk struct {
			ID      string          `json:"id"`
			Model   string          `json:"model"`
			Type    string          `json:"type"`
			Message string          `json:"message"`
			Error   json.RawMessage `json:"error"`
			Choices []struct {
				FinishReason string          `json:"finish_reason"`
				Error        json.RawMessage `json:"error"`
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
				PromptTokens         int64 `json:"prompt_tokens"`
				CompletionTokens     int64 `json:"completion_tokens"`
				TotalTokens          int64 `json:"total_tokens"`
				PromptCacheHitTokens int64 `json:"prompt_cache_hit_tokens"`
				PromptTokensDetails  *struct {
					CachedTokens int64 `json:"cached_tokens"`
				} `json:"prompt_tokens_details"`
			} `json:"usage"`
		}
		if json.Unmarshal(dataBytes, &chunk) != nil {
			if eventType == "error" {
				return nil, parseOpenAICompatSSEError(provider, dataBytes)
			}
			continue
		}
		if hasNonNullJSON(chunk.Error) {
			return nil, parseOpenAICompatSSEError(provider, chunk.Error)
		}
		if eventType == "error" || strings.EqualFold(chunk.Type, "error") {
			return nil, parseOpenAICompatSSEError(provider, dataBytes)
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
			if chunk.Usage.PromptTokensDetails != nil && chunk.Usage.PromptTokensDetails.CachedTokens > 0 {
				res.Usage.CacheReadTokens = chunk.Usage.PromptTokensDetails.CachedTokens
			} else if chunk.Usage.PromptCacheHitTokens > 0 {
				res.Usage.CacheReadTokens = chunk.Usage.PromptCacheHitTokens
			}
			if res.Usage.TotalTokens == 0 {
				res.Usage.TotalTokens = res.Usage.InputTokens + res.Usage.OutputTokens
			}
		}

		for _, ch := range chunk.Choices {
			if hasNonNullJSON(ch.Error) {
				return nil, parseOpenAICompatSSEError(provider, ch.Error)
			}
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
				// OpenAI-compatible Chat Completions streams tool calls in ascending index order.
				// When a higher index arrives, any prior index with complete valid JSON arguments
				// is ready for speculative read-only pre-execution.
				if cb.OnToolCall != nil && tc.Index > 0 {
					for prevIdx := 0; prevIdx < tc.Index; prevIdx++ {
						prev := calls[prevIdx]
						if prev == nil || prev.emitted || prev.name == "" {
							continue
						}
						argsStr := strings.TrimSpace(prev.args.String())
						if argsStr == "" || !json.Valid([]byte(argsStr)) {
							continue
						}
						cid := prev.id
						if cid == "" {
							cid = fmt.Sprintf("ds_call_%d", prevIdx)
						}
						prev.emitted = true
						prev.emittedArgs = argsStr
						cb.OnToolCall(ContentBlock{
							Type:      BlockToolCall,
							ID:        cid,
							Name:      prev.name,
							Arguments: json.RawMessage(argsStr),
						})
					}
				}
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
			if fr := strings.ToLower(strings.TrimSpace(ch.FinishReason)); fr != "" {
				switch fr {
				case "error":
					sawErrorFinish = true
					res.StopReason = StopError
				case "length":
					sawTerminal = true
					res.StopReason = StopMaxTokens
				case "tool_calls", "function_call":
					sawTerminal = true
					res.StopReason = StopToolUse
				case "content_filter":
					sawTerminal = true
					res.StopReason = StopRefusal
				default:
					sawTerminal = true
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return nil, classifyTransportError(context.Background(), provider, "read deepseek stream", err)
	}
	if sawErrorFinish {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: http.StatusBadGateway,
			Message:    "openai-compat stream ended with finish_reason=error",
			Retryable:  true,
		}
	}
	if !sawTerminal {
		if nonSSEBuf.Len() > 0 {
			if pErr := parseNonSSEErrorBody(provider, nonSSEBuf.Bytes()); pErr != nil {
				return nil, pErr
			}
		}
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: http.StatusBadGateway,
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
			if (!ac.emitted || ac.emittedArgs != argsStr) && cb.OnToolCall != nil {
				ac.emitted = true
				ac.emittedArgs = argsStr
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

func hasNonNullJSON(raw json.RawMessage) bool {
	trimmed := bytes.TrimSpace(raw)
	return len(trimmed) > 0 && !bytes.Equal(trimmed, []byte("null")) && !bytes.Equal(trimmed, []byte(`""`))
}

func parseNonSSEErrorBody(provider model.Provider, body []byte) *ProviderError {
	var env struct {
		Type  string          `json:"type"`
		Error json.RawMessage `json:"error"`
	}
	if json.Unmarshal(body, &env) != nil {
		return nil
	}
	if hasNonNullJSON(env.Error) {
		return parseOpenAICompatSSEError(provider, env.Error)
	}
	if strings.EqualFold(env.Type, "error") {
		return parseOpenAICompatSSEError(provider, body)
	}
	return nil
}

func parseOpenAICompatSSEError(provider model.Provider, raw []byte) *ProviderError {
	trimmed := bytes.TrimSpace(raw)
	if len(trimmed) == 0 {
		return &ProviderError{
			Provider:   provider,
			StatusCode: http.StatusBadGateway,
			Message:    "openai-compat stream returned error",
			Retryable:  true,
		}
	}

	// Unwrap nested {"error": ...} envelopes (e.g. from `event: error` data lines).
	var outer struct {
		Error json.RawMessage `json:"error"`
	}
	if json.Unmarshal(trimmed, &outer) == nil && hasNonNullJSON(outer.Error) {
		trimmed = bytes.TrimSpace(outer.Error)
	}

	var (
		msg     string
		errType string
		codeStr string
		codeInt int
		status  int
	)

	var plainStr string
	if json.Unmarshal(trimmed, &plainStr) == nil {
		msg = strings.TrimSpace(plainStr)
	} else {
		var obj struct {
			Message  string `json:"message"`
			Detail   string `json:"detail"`
			Type     string `json:"type"`
			Code     any    `json:"code"`
			Status   int    `json:"status"`
			Metadata *struct {
				Raw          string `json:"raw"`
				ProviderName string `json:"provider_name"`
			} `json:"metadata"`
		}
		if json.Unmarshal(trimmed, &obj) == nil {
			errType = strings.TrimSpace(obj.Type)
			status = obj.Status
			switch v := obj.Code.(type) {
			case float64:
				codeInt = int(v)
				codeStr = strconv.Itoa(codeInt)
			case string:
				codeStr = strings.TrimSpace(v)
				if n, err := strconv.Atoi(codeStr); err == nil {
					codeInt = n
				}
			}
			msg = strings.TrimSpace(obj.Message)
			if msg == "" {
				msg = strings.TrimSpace(obj.Detail)
			}
			if msg == "" {
				msg = errType
			}
			if msg == "" {
				msg = codeStr
			}
			if obj.Metadata != nil {
				metaRaw := strings.TrimSpace(obj.Metadata.Raw)
				metaProv := strings.TrimSpace(obj.Metadata.ProviderName)
				if metaRaw != "" && !strings.Contains(msg, metaRaw) {
					detail := truncateText(metaRaw, 256)
					if metaProv != "" {
						msg = fmt.Sprintf("%s (%s: %s)", msg, metaProv, detail)
					} else if msg != "" {
						msg = fmt.Sprintf("%s (%s)", msg, detail)
					} else {
						msg = detail
					}
				} else if metaProv != "" && msg != "" && !strings.Contains(msg, metaProv) {
					msg = fmt.Sprintf("%s (%s)", msg, metaProv)
				}
			}
		}
	}
	if msg == "" {
		msg = truncateText(string(trimmed), 512)
	}

	combined := strings.ToLower(strings.Join([]string{msg, errType, codeStr}, " "))
	payloadTooLarge := status == http.StatusRequestEntityTooLarge || codeInt == http.StatusRequestEntityTooLarge || IsPayloadTooLargeMessage(combined)
	contextOverflow := payloadTooLarge || IsContextOverflowMessage(combined)

	statusCode := 0
	if codeInt >= 400 && codeInt <= 599 {
		statusCode = codeInt
	} else if status >= 400 && status <= 599 {
		statusCode = status
	}

	rateLimited := statusCode == http.StatusTooManyRequests || statusCode == 529 ||
		strings.Contains(combined, "rate_limit") ||
		strings.Contains(combined, "rate limit") ||
		strings.Contains(combined, "too many requests")

	if statusCode == 0 {
		switch {
		case payloadTooLarge:
			statusCode = http.StatusRequestEntityTooLarge
		case contextOverflow:
			statusCode = http.StatusBadRequest
		case rateLimited:
			statusCode = http.StatusTooManyRequests
		case isNonRetryableOpenAIError(combined):
			statusCode = http.StatusBadRequest
		default:
			statusCode = http.StatusBadGateway
		}
	}

	retryable := !contextOverflow && (rateLimited || statusCode == http.StatusRequestTimeout || statusCode >= 500)
	return &ProviderError{
		Provider:        provider,
		StatusCode:      statusCode,
		Message:         msg,
		RateLimited:     rateLimited,
		ContextOverflow: contextOverflow,
		PayloadTooLarge: payloadTooLarge,
		Retryable:       retryable,
	}
}

func isNonRetryableOpenAIError(lower string) bool {
	for _, pat := range []string{
		"invalid_request_error",
		"authentication_error",
		"permission_error",
		"not_found_error",
		"invalid_api_key",
		"insufficient_quota",
		"content_policy_violation",
		"model_not_found",
		"billing_hard_limit",
	} {
		if strings.Contains(lower, pat) {
			return true
		}
	}
	return false
}
