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

const defaultOpenAIBaseURL = "https://api.openai.com/v1"

func (c *ProviderClient) streamCodex(ctx context.Context, req LLMRequest, cb StreamCallbacks) (*LLMResponse, error) {
	wireModel := strings.TrimSpace(req.WireModel)
	if wireModel == "" {
		wireModel = "gpt-6.2-sol"
	}
	baseURL := strings.TrimRight(strings.TrimSpace(req.BaseURL), "/")
	if baseURL == "" {
		baseURL = defaultOpenAIBaseURL
	}
	endpoint := baseURL + "/responses"
	isCustom := strings.TrimSpace(req.CustomProviderID) != ""
	if !isCustom && strings.TrimSpace(req.APIKey) == "" {
		return nil, fmt.Errorf("openai API key is required (set OPENAI_API_KEY or configure in providers.json)")
	}

	// Place the static system prompt as the leading developer message inside input rather than
	// top-level instructions: GPT-6.2+ treats top-level instructions as turn-scoped (uncached),
	// whereas a leading developer message in input is fully prompt-cached alongside tools and history.
	var inputItems []map[string]any
	if sp := strings.TrimSpace(req.SystemPrompt); sp != "" {
		inputItems = append(inputItems, map[string]any{
			"type":    "message",
			"role":    "developer",
			"content": []map[string]any{{"type": "input_text", "text": sp}},
		})
	}
	msgItems := buildCodexInputItems(req.Messages)
	if len(msgItems) == 0 {
		msgItems = []map[string]any{{
			"type":    "message",
			"role":    "user",
			"content": []map[string]any{{"type": "input_text", "text": "Continue."}},
		}}
	}
	inputItems = append(inputItems, msgItems...)
	// Place volatile runtime context at the tail of input so developer + prior conversation
	// remain an immutable prompt-cache prefix.
	if dc := strings.TrimSpace(req.DynamicContext); dc != "" {
		inputItems = append(inputItems, map[string]any{
			"type":    "message",
			"role":    "developer",
			"content": []map[string]any{{"type": "input_text", "text": dc}},
		})
	}

	payload := map[string]any{
		"model":        wireModel,
		"store":        false,
		"stream":       true,
		"instructions": "You are Morph Code.",
		"input":        inputItems,
		"include":      []string{"reasoning.encrypted_content"},
	}
	if req.SessionID != "" {
		payload["prompt_cache_key"] = req.SessionID
	} else if req.ThreadID != "" {
		payload["prompt_cache_key"] = req.ThreadID
	}

	// Keep the root reasoning.effort anchored to the session's initial effort so mid-session
	// effort changes emitted via RoleConfigUpdate ("configuration_update" input items) do not
	// invalidate the cached prefix.
	rootEffort := req.BaseReasoningEffort
	if !rootEffort.Valid() {
		rootEffort = req.ReasoningEffort
	}
	if rootEffort.Valid() {
		payload["reasoning"] = map[string]any{
			"effort":  string(rootEffort),
			"summary": "auto",
		}
	} else if !isCustom {
		payload["reasoning"] = map[string]any{
			"effort":  string(model.EffortMedium),
			"summary": "auto",
		}
	}

	if tier := strings.TrimSpace(req.ServiceTier); tier != "" && tier != "default" {
		if tier == "fast" {
			payload["service_tier"] = "priority"
		} else {
			payload["service_tier"] = tier
		}
	}

	if len(req.Tools) > 0 {
		wireTools := make([]map[string]any, 0, len(req.Tools))
		for _, t := range req.Tools {
			params := t.Parameters
			if params == nil {
				params = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			wireTools = append(wireTools, map[string]any{
				"type":        "function",
				"name":        t.Name,
				"description": t.Description,
				"parameters":  params,
				"strict":      false,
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
		prov = model.ProviderCodex
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		pErr := classifyHTTPError(prov, resp)
		return &LLMResponse{RateLimited: pErr.RateLimited, ActualModel: wireModel}, pErr
	}

	return parseCodexSSE(resp.Body, prov, wireModel, cb)
}

func sanitizeCodexCallID(id string) string {
	if idx := strings.IndexAny(id, "|\n"); idx > 0 {
		id = id[:idx]
	}
	if len(id) > 64 {
		id = id[:64]
	}
	if id == "" {
		return "call_morph"
	}
	return id
}

func buildCodexInputItems(msgs []Message) []map[string]any {
	var out []map[string]any
	for _, m := range msgs {
		switch m.Role {
		case RoleConfigUpdate:
			if m.ReasoningEffort.Valid() {
				out = append(out, map[string]any{
					"type": "configuration_update",
					"reasoning": map[string]any{
						"effort": string(m.ReasoningEffort),
					},
				})
			}
		case RoleUser:
			var parts []map[string]any
			for _, b := range m.Content {
				switch b.Type {
				case BlockText:
					if strings.TrimSpace(b.Text) != "" {
						parts = append(parts, map[string]any{"type": "input_text", "text": b.Text})
					}
				case BlockImage:
					if b.Data != "" {
						mt := b.MimeType
						if mt == "" {
							mt = "image/png"
						}
						parts = append(parts, map[string]any{
							"type":      "input_image",
							"image_url": fmt.Sprintf("data:%s;base64,%s", mt, b.Data),
						})
					}
				}
			}
			if len(parts) > 0 {
				out = append(out, map[string]any{
					"type":    "message",
					"role":    "user",
					"content": parts,
				})
			}

		case RoleAssistant:
			var textParts []map[string]any
			for _, b := range m.Content {
				switch b.Type {
				case BlockThinking:
					if m.Provider == model.ProviderCodex && b.EncryptedContent != "" {
						item := map[string]any{
							"type":              "reasoning",
							"encrypted_content": b.EncryptedContent,
						}
						if b.Thinking != "" {
							item["summary"] = []map[string]any{{"type": "summary_text", "text": b.Thinking}}
						} else {
							item["summary"] = []map[string]any{}
						}
						out = append(out, item)
					}
				case BlockText:
					if strings.TrimSpace(b.Text) != "" {
						textParts = append(textParts, map[string]any{"type": "output_text", "text": b.Text})
					}
				case BlockToolCall:
					if len(textParts) > 0 {
						out = append(out, map[string]any{
							"type":    "message",
							"role":    "assistant",
							"content": textParts,
						})
						textParts = nil
					}
					argsStr := strings.TrimSpace(string(b.Arguments))
					if argsStr == "" {
						argsStr = "{}"
					}
					out = append(out, map[string]any{
						"type":      "function_call",
						"call_id":   sanitizeCodexCallID(b.ID),
						"name":      b.Name,
						"arguments": argsStr,
					})
				}
			}
			if len(textParts) > 0 {
				out = append(out, map[string]any{
					"type":    "message",
					"role":    "assistant",
					"content": textParts,
				})
			}

		case RoleToolResult:
			var textBuf strings.Builder
			var images []ContentBlock
			for _, b := range m.Content {
				switch b.Type {
				case BlockText:
					if textBuf.Len() > 0 {
						textBuf.WriteString("\n")
					}
					textBuf.WriteString(b.Text)
				case BlockImage:
					if b.Data != "" {
						images = append(images, b)
					}
				}
			}
			outStr := textBuf.String()
			if outStr == "" {
				outStr = "(ok)"
			}
			out = append(out, map[string]any{
				"type":    "function_call_output",
				"call_id": sanitizeCodexCallID(m.ToolCallID),
				"output":  outStr,
			})
			if len(images) > 0 {
				var imgParts []map[string]any
				imgParts = append(imgParts, map[string]any{"type": "input_text", "text": "Attached image from tool output:"})
				for _, img := range images {
					mt := img.MimeType
					if mt == "" {
						mt = "image/png"
					}
					imgParts = append(imgParts, map[string]any{
						"type":      "input_image",
						"image_url": fmt.Sprintf("data:%s;base64,%s", mt, img.Data),
					})
				}
				out = append(out, map[string]any{
					"type":    "message",
					"role":    "user",
					"content": imgParts,
				})
			}
		}
	}
	return out
}

type codexSSEEvent struct {
	Type      string `json:"type"`
	Delta     string `json:"delta"`
	ItemID    string `json:"item_id"`
	Arguments string `json:"arguments"`
	Name      string `json:"name"`
	Message   string `json:"message"`
	Error     *struct {
		Message string `json:"message"`
	} `json:"error"`
	Item      *struct {
		Type             string `json:"type"`
		ID               string `json:"id"`
		CallID           string `json:"call_id"`
		Name             string `json:"name"`
		Arguments        string `json:"arguments"`
		EncryptedContent string `json:"encrypted_content"`
	} `json:"item"`
	Response  *struct {
		ID    string `json:"id"`
		Model string `json:"model"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
		Usage *struct {
			InputTokens        int64 `json:"input_tokens"`
			OutputTokens       int64 `json:"output_tokens"`
			TotalTokens        int64 `json:"total_tokens"`
			InputTokensDetails *struct {
				CachedTokens int64 `json:"cached_tokens"`
			} `json:"input_tokens_details"`
		} `json:"usage"`
	} `json:"response"`
}

func parseCodexSSE(body interface{ Read([]byte) (int, error) }, provider model.Provider, defaultModel string, cb StreamCallbacks) (*LLMResponse, error) {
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
	var thinkingBuf strings.Builder
	var encryptedReasoning string

	type pendingCall struct {
		itemID string
		callID string
		name   string
		args   strings.Builder
		done   bool
	}
	callsByItem := make(map[string]*pendingCall, 4)
	var callOrder []string

	var sawTerminal bool
	for sc.Scan() {
		dataBytes, ok := extractSSEDataBytes(sc.Bytes())
		if !ok {
			continue
		}
		var ev codexSSEEvent
		if json.Unmarshal(dataBytes, &ev) != nil {
			continue
		}

		switch ev.Type {
		case "error", "response.failed":
			msg := string(dataBytes)
			if ev.Response != nil && ev.Response.Error != nil && ev.Response.Error.Message != "" {
				msg = ev.Response.Error.Message
			} else if ev.Error != nil && ev.Error.Message != "" {
				msg = ev.Error.Message
			} else if ev.Message != "" {
				msg = ev.Message
			}
			return nil, &ProviderError{
				Provider:        provider,
				StatusCode:      500,
				Message:         msg,
				ContextOverflow: IsContextOverflowMessage(msg),
				Retryable:       strings.Contains(strings.ToLower(msg), "server_error") || strings.Contains(strings.ToLower(msg), "overloaded"),
			}

		case "response.output_text.delta":
			if ev.Delta != "" {
				textBuf.WriteString(ev.Delta)
				if cb.OnTextDelta != nil {
					cb.OnTextDelta(ev.Delta)
				}
			}

		case "response.reasoning_summary_text.delta":
			if ev.Delta != "" {
				thinkingBuf.WriteString(ev.Delta)
				if cb.OnThinkingDelta != nil {
					cb.OnThinkingDelta(ev.Delta)
				}
			}

		case "response.output_item.added":
			if ev.Item == nil {
				continue
			}
			if ev.Item.Type == "function_call" {
				itemID := ev.Item.ID
				callID := ev.Item.CallID
				if itemID == "" {
					itemID = callID
				}
				pc := &pendingCall{itemID: itemID, callID: callID, name: ev.Item.Name}
				if ev.Item.Arguments != "" {
					pc.args.WriteString(ev.Item.Arguments)
				}
				callsByItem[itemID] = pc
				callOrder = append(callOrder, itemID)
			}

		case "response.function_call_arguments.delta":
			if pc := callsByItem[ev.ItemID]; pc != nil && ev.Delta != "" {
				pc.args.WriteString(ev.Delta)
			}

		case "response.function_call_arguments.done":
			if pc := callsByItem[ev.ItemID]; pc != nil {
				if ev.Arguments != "" {
					pc.args.Reset()
					pc.args.WriteString(ev.Arguments)
				}
				if ev.Name != "" && pc.name == "" {
					pc.name = ev.Name
				}
				pc.done = true
			}

		case "response.output_item.done":
			if ev.Item == nil {
				continue
			}
			switch ev.Item.Type {
			case "reasoning":
				if ev.Item.EncryptedContent != "" {
					encryptedReasoning = ev.Item.EncryptedContent
				}
			case "function_call":
				itemID := ev.Item.ID
				callID := ev.Item.CallID
				if itemID == "" {
					itemID = callID
				}
				pc := callsByItem[itemID]
				if pc == nil {
					pc = &pendingCall{itemID: itemID, callID: callID, name: ev.Item.Name}
					callsByItem[itemID] = pc
					callOrder = append(callOrder, itemID)
				}
				if callID != "" {
					pc.callID = callID
				}
				if ev.Item.Name != "" {
					pc.name = ev.Item.Name
				}
				if ev.Item.Arguments != "" {
					pc.args.Reset()
					pc.args.WriteString(ev.Item.Arguments)
				}
				pc.done = true
			}

		case "response.completed", "response.done", "response.incomplete":
			sawTerminal = true
			if ev.Type == "response.incomplete" {
				res.StopReason = StopMaxTokens
			}
			if ev.Response != nil {
				if ev.Response.ID != "" {
					res.ResponseID = ev.Response.ID
				}
				if ev.Response.Model != "" {
					res.ActualModel = ev.Response.Model
					res.Message.ModelID = ev.Response.Model
				}
				if u := ev.Response.Usage; u != nil {
					var cached int64
					if u.InputTokensDetails != nil {
						cached = u.InputTokensDetails.CachedTokens
					}
					res.Usage.InputTokens = u.InputTokens
					res.Usage.OutputTokens = u.OutputTokens
					res.Usage.CacheReadTokens = cached
					res.Usage.TotalTokens = u.TotalTokens
					if res.Usage.TotalTokens == 0 {
						res.Usage.TotalTokens = u.InputTokens + u.OutputTokens
					}
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("read codex stream: %w", err)
	}
	if !sawTerminal {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: 502,
			Message:    "codex stream terminated before completion",
			Retryable:  true,
		}
	}

	if thinkingBuf.Len() > 0 || encryptedReasoning != "" {
		res.Message.Content = append(res.Message.Content, ContentBlock{
			Type:             BlockThinking,
			Thinking:         thinkingBuf.String(),
			EncryptedContent: encryptedReasoning,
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
	for _, itemID := range callOrder {
		pc := callsByItem[itemID]
		if pc == nil || pc.name == "" {
			continue
		}
		cid := pc.callID
		if cid == "" {
			cid = pc.itemID
		}
		argsStr := strings.TrimSpace(pc.args.String())
		invalidJSON := argsStr != "" && !json.Valid([]byte(argsStr))
		if invalidJSON || (hitMaxTokens && !pc.done) {
			res.TruncatedToolCalls = append(res.TruncatedToolCalls, pc.name)
			continue
		}
		if argsStr == "" {
			argsStr = "{}"
		}
		tc := ContentBlock{
			Type:      BlockToolCall,
			ID:        cid,
			Name:      pc.name,
			Arguments: json.RawMessage(argsStr),
		}
		res.Message.Content = append(res.Message.Content, tc)
		hasToolCalls = true
		if cb.OnToolCall != nil {
			cb.OnToolCall(tc)
		}
	}
	if hitMaxTokens {
		res.StopReason = StopMaxTokens
	} else if len(res.TruncatedToolCalls) > 0 && !hasToolCalls {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: 502,
			Message:    fmt.Sprintf("codex stream returned incomplete tool call (%s)", strings.Join(res.TruncatedToolCalls, ", ")),
			Retryable:  true,
		}
	} else if hasToolCalls {
		res.StopReason = StopToolUse
	}
	return res, nil
}

func sanitizePathSegment(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return b.String()
}
