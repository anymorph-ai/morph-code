package agent

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/claudeua"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	anthropicVersion       = "2023-06-01"
	defaultAnthropicOrigin = "https://api.anthropic.com"
	anthropicBetas         = "interleaved-thinking-2025-05-14,context-management-2025-06-27,prompt-caching-scope-2026-01-05,effort-2025-11-24"
	anthropicToolPrefix    = "_"
)

func applyAnthropicToolPrefix(name string) string {
	if strings.HasPrefix(name, anthropicToolPrefix) {
		return name
	}
	return anthropicToolPrefix + name
}

func stripAnthropicToolPrefix(name string) string {
	return strings.TrimPrefix(name, anthropicToolPrefix)
}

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
		maxTokens = defaultAnthropicMaxTokens(wireModel, isCustom)
	}

	// Build system blocks: official Claude OAuth requires the identity block; custom Anthropic-compat
	// providers get only the user's system prompt. DynamicContext is appended AFTER the cached static
	// block so volatile state (todos, git branch, date) never busts the static prefix cache.
	var systemBlocks []map[string]any
	if sp := strings.TrimSpace(req.SystemPrompt); sp != "" {
		blk := map[string]any{
			"type": "text",
			"text": sp,
		}
		if !isCustom && !req.DisablePromptCache {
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

	useToolPrefix := false

	// Build wire messages (merging consecutive user/tool_result turns as required by Anthropic).
	wireMessages := buildAnthropicMessages(prepareRequestImages(req.Messages), wireModel, useToolPrefix)
	if len(wireMessages) == 0 {
		wireMessages = []map[string]any{{"role": "user", "content": "Continue."}}
	}
	if !isCustom && !req.DisablePromptCache {
		// Mark the last user message with a prompt-cache breakpoint so multi-step loops reuse prefix cache.
		markLastAnthropicUserCache(wireMessages)
	}

	payload := map[string]any{
		"model":      wireModel,
		"max_tokens": maxTokens,
		"stream":     true,
		"messages":   wireMessages,
	}
	if len(systemBlocks) > 0 {
		payload["system"] = systemBlocks
	}

	// Tools with prefixing on official Claude OAuth to avoid built-in OAuth tool name collisions (matching omp).
	if len(req.Tools) > 0 {
		wireTools := make([]map[string]any, 0, len(req.Tools))
		for i, t := range req.Tools {
			schema := t.Parameters
			if schema == nil {
				schema = map[string]any{"type": "object", "properties": map[string]any{}}
			}
			toolName := t.Name
			if useToolPrefix {
				toolName = applyAnthropicToolPrefix(t.Name)
			}
			wt := map[string]any{
				"name":         toolName,
				"description":  t.Description,
				"input_schema": schema,
			}
			if !isCustom && !req.DisablePromptCache && i == len(req.Tools)-1 {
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
		effort := mapAnthropicEffort(req.ReasoningEffort, wireModel)
		payload["output_config"] = map[string]any{"effort": effort}
		if supportsAnthropicAdaptiveThinking(wireModel, isCustom) {
			payload["thinking"] = map[string]any{
				"type":    "adaptive",
				"display": "summarized",
			}
		} else {
			budget := anthropicThinkingBudget(req.ReasoningEffort, maxTokens)
			if budget > 0 {
				if !isCustom && req.MaxTokens <= 0 && maxTokens > 8192 && budget >= maxTokens {
					budget = maxTokens - 8192
				}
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
	// On official Claude requests with thinking enabled/adaptive, let Anthropic's server-side
	// context management clear old thinking turns beyond the last 2 turns so historical signed
	// thinking blocks remain intact on the wire (preventing 400 signature errors and prefix-cache
	// invalidation).
	if !isCustom && payload["thinking"] != nil {
		payload["context_management"] = map[string]any{
			"edits": []map[string]any{{
				"type": "clear_thinking_20251015",
				"keep": map[string]any{
					"type":  "thinking_turns",
					"value": 2,
				},
			}},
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
		httpReq.Header.Set("x-api-key", apiKey)
	}
	if !isCustom {
		httpReq.Header.Set("anthropic-beta", anthropicBetas)
		httpReq.Header.Set("User-Agent", claudeua.UserAgent())
	}
	applyCustomHeaders(httpReq.Header, req.Headers)

	prov := req.Provider
	if prov == "" {
		prov = model.ProviderClaude
	}
	resp, err := c.httpClient().Do(httpReq)
	if err != nil {
		return nil, classifyTransportError(ctx, prov, "anthropic request", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		pErr := classifyHTTPError(prov, resp)
		return &LLMResponse{RateLimited: pErr.RateLimited, ActualModel: wireModel}, pErr
	}

	res, parseErr := parseAnthropicSSE(resp.Body, prov, wireModel, useToolPrefix, cb)
	if parseErr != nil && ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return res, parseErr
}

func normalizeAnthropicModelID(id string) string {
	s := strings.ToLower(strings.TrimSpace(id))
	s = strings.TrimPrefix(s, "claude/")
	s = strings.TrimPrefix(s, "anthropic/")
	s = strings.TrimSuffix(s, "[1m]")
	s = strings.TrimSuffix(s, "-1m")
	if len(s) > 9 && (s[len(s)-9] == '-' || s[len(s)-9] == '@') {
		allDigits := true
		for i := len(s) - 8; i < len(s); i++ {
			if s[i] < '0' || s[i] > '9' {
				allDigits = false
				break
			}
		}
		if allDigits {
			s = s[:len(s)-9]
		}
	}
	return s
}

func anthropicSameModelFamily(msgModel, wireModel string) bool {
	if strings.TrimSpace(msgModel) == "" {
		return true
	}
	return normalizeAnthropicModelID(msgModel) == normalizeAnthropicModelID(wireModel)
}

func parseClaudeVersion(norm string) (major, minor int, ok bool) {
	parts := strings.Split(norm, "-")
	for i := 1; i < len(parts); i++ {
		p := parts[i]
		if p == "" {
			continue
		}
		if dot := strings.IndexByte(p, '.'); dot > 0 {
			maj, ok1 := parseSmallUint(p[:dot])
			min, ok2 := parseSmallUint(p[dot+1:])
			if ok1 && ok2 {
				return maj, min, true
			}
			continue
		}
		if maj, ok1 := parseSmallUint(p); ok1 {
			if i+1 < len(parts) {
				if min, ok2 := parseSmallUint(parts[i+1]); ok2 {
					return maj, min, true
				}
			}
			return maj, 0, true
		}
	}
	return 0, 0, false
}

func parseSmallUint(s string) (int, bool) {
	if len(s) == 0 || len(s) > 2 {
		return 0, false
	}
	val := 0
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return 0, false
		}
		val = val*10 + int(s[i]-'0')
	}
	return val, true
}

func isClaudeMythosPreview(norm string) bool {
	return strings.HasPrefix(norm, "claude-") && strings.Contains(norm, "mythos-preview")
}

// defaultAnthropicMaxTokens returns a model-ceiling output limit that stays constant across
// reasoning effort switches (preserving prompt cache prefixes) while giving adaptive thinking
// headroom so deep reasoning does not starve text or tool_use blocks.
func defaultAnthropicMaxTokens(wireModel string, isCustom bool) int {
	if isCustom {
		return 16384
	}
	norm := normalizeAnthropicModelID(wireModel)
	if !strings.HasPrefix(norm, "claude-") {
		return 16384
	}
	if isClaudeMythosPreview(norm) {
		return 128000
	}
	major, minor, ok := parseClaudeVersion(norm)
	if !ok {
		return 16384
	}
	if major >= 5 || (major == 4 && minor >= 6) {
		return 128000
	}
	if major == 4 && (minor >= 5 || strings.Contains(norm, "sonnet")) {
		return 64000
	}
	if major == 4 && strings.Contains(norm, "opus") {
		return 32000
	}
	return 16384
}

func supportsAnthropicAdaptiveThinking(wireModel string, isCustom bool) bool {
	if isCustom {
		return false
	}
	norm := normalizeAnthropicModelID(wireModel)
	if !strings.HasPrefix(norm, "claude-") {
		return false
	}
	if isClaudeMythosPreview(norm) {
		return true
	}
	major, minor, ok := parseClaudeVersion(norm)
	if !ok {
		return false
	}
	if major >= 5 {
		return true
	}
	if strings.Contains(norm, "haiku") {
		return false
	}
	return major == 4 && minor >= 6
}

// claudeAlwaysOnThinking reports whether the Claude model runs adaptive thinking by default
// even when thinking/effort parameters are omitted (Claude 5+ and Mythos Preview). For those
// models, omitting effort falls back to medium/high thinking instead of turning thinking off.
func claudeAlwaysOnThinking(wireModel string) bool {
	trimmed := strings.TrimSpace(wireModel)
	if trimmed == "" {
		// streamAnthropic defaults an empty wireModel to claude-sonnet-5-5.
		return true
	}
	norm := normalizeAnthropicModelID(trimmed)
	if !strings.HasPrefix(norm, "claude-") {
		return false
	}
	if isClaudeMythosPreview(norm) {
		return true
	}
	major, _, ok := parseClaudeVersion(norm)
	return ok && major >= 5
}

func supportsAnthropicXHighEffort(wireModel string) bool {
	norm := normalizeAnthropicModelID(wireModel)
	if !strings.HasPrefix(norm, "claude-") {
		return false
	}
	major, minor, ok := parseClaudeVersion(norm)
	if !ok {
		return false
	}
	return major >= 5 || (major == 4 && minor >= 7)
}

func mapAnthropicEffort(e model.ReasoningEffort, wireModel string) string {
	switch e {
	case model.EffortLow:
		return "low"
	case model.EffortMedium:
		return "medium"
	case model.EffortHigh:
		return "high"
	case model.EffortXHigh:
		if supportsAnthropicXHighEffort(wireModel) {
			return "xhigh"
		}
		return "high"
	case model.EffortMax:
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

func isValidAnthropicToolIDByte(c byte) bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
}

// sanitizeAnthropicToolID enforces Anthropic's `^[a-zA-Z0-9_-]{1,64}$` tool_use.id / tool_use_id
// constraint. Already-valid IDs return byte-for-byte unchanged to preserve prompt-cache prefixes;
// invalid or overlong IDs (e.g. from cross-provider switches) get deterministic sanitization plus
// an 8-hex SHA-256 suffix so distinct IDs never collide.
func sanitizeAnthropicToolID(id string) string {
	if len(id) >= 1 && len(id) <= 64 {
		valid := true
		for i := 0; i < len(id); i++ {
			if !isValidAnthropicToolIDByte(id[i]) {
				valid = false
				break
			}
		}
		if valid {
			return id
		}
	}
	if strings.TrimSpace(id) == "" {
		return "toolu_morph"
	}
	var b strings.Builder
	b.Grow(min(len(id), 55) + 9)
	for i := 0; i < len(id) && b.Len() < 55; i++ {
		if isValidAnthropicToolIDByte(id[i]) {
			b.WriteByte(id[i])
		} else {
			b.WriteByte('_')
		}
	}
	sum := sha256.Sum256([]byte(id))
	b.WriteByte('_')
	b.WriteString(hex.EncodeToString(sum[:4]))
	return b.String()
}

func buildAnthropicMessages(msgs []Message, wireModel string, useToolPrefix bool) []map[string]any {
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

	var unmatchedToolIDs map[string]bool
	var pendingContextBlocks []map[string]any
	flushPendingContext := func() {
		if len(pendingContextBlocks) == 0 {
			return
		}
		appendRole("user", pendingContextBlocks)
		pendingContextBlocks = nil
	}

	for _, m := range msgs {
		if m.Role != RoleToolResult && m.Role != RoleContextUpdate {
			unmatchedToolIDs = nil
			flushPendingContext()
		}
		switch m.Role {
		case RoleContextUpdate:
			if formatted := formatRuntimeContextUpdate(m.TextContent()); formatted != "" {
				blk := map[string]any{"type": "text", "text": formatted}
				if len(unmatchedToolIDs) > 0 {
					pendingContextBlocks = append(pendingContextBlocks, blk)
				} else {
					flushPendingContext()
					appendRole("user", []map[string]any{blk})
				}
			}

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
			sanitizedID := sanitizeAnthropicToolID(m.ToolCallID)
			tr := map[string]any{
				"type":        "tool_result",
				"tool_use_id": sanitizedID,
				"content":     contentItems,
			}
			if m.IsError {
				tr["is_error"] = true
			}
			appendRole("user", []map[string]any{tr})
			if len(unmatchedToolIDs) > 0 {
				delete(unmatchedToolIDs, sanitizedID)
				if len(unmatchedToolIDs) == 0 {
					flushPendingContext()
				}
			}

		case RoleAssistant:
			var blocks []map[string]any
			var toolIDs map[string]bool
			sameProvider := m.Provider == model.ProviderClaude && anthropicSameModelFamily(m.ModelID, wireModel)
			for _, b := range m.Content {
				switch b.Type {
				case BlockThinking:
					if !sameProvider {
						continue
					}
					if b.Redacted && b.EncryptedContent != "" {
						blocks = append(blocks, map[string]any{
							"type": "redacted_thinking",
							"data": b.EncryptedContent,
						})
					} else if b.ThinkingSignature != "" {
						// Preserve omitted adaptive thinking blocks (thinking == "" with encrypted signature).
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
					inputObj := map[string]any{}
					if len(b.Arguments) > 0 {
						var parsed map[string]any
						if json.Unmarshal(b.Arguments, &parsed) == nil && parsed != nil {
							inputObj = parsed
						} else {
							var anyVal any
							if json.Unmarshal(b.Arguments, &anyVal) == nil && anyVal != nil {
								inputObj = map[string]any{"value": anyVal}
							}
						}
					}
					toolName := b.Name
					if useToolPrefix {
						toolName = applyAnthropicToolPrefix(b.Name)
					}
					sanitizedID := sanitizeAnthropicToolID(b.ID)
					if toolIDs == nil {
						toolIDs = make(map[string]bool)
					}
					toolIDs[sanitizedID] = true
					blocks = append(blocks, map[string]any{
						"type":  "tool_use",
						"id":    sanitizedID,
						"name":  toolName,
						"input": inputObj,
					})
				}
			}
			appendRole("assistant", blocks)
			if len(toolIDs) > 0 {
				unmatchedToolIDs = toolIDs
			}
		}
	}
	flushPendingContext()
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
	Type  string `json:"type"`
	Index int    `json:"index"`
	Error *struct {
		Message string `json:"message"`
	} `json:"error"`
	Message *struct {
		ID    string `json:"id"`
		Model string `json:"model"`
		Usage *struct {
			InputTokens              int64 `json:"input_tokens"`
			CacheReadInputTokens     int64 `json:"cache_read_input_tokens"`
			CacheCreationInputTokens int64 `json:"cache_creation_input_tokens"`
			CacheCreation            *struct {
				Ephemeral1hInputTokens int64 `json:"ephemeral_1h_input_tokens"`
			} `json:"cache_creation"`
		} `json:"usage"`
	} `json:"message"`
	ContentBlock *struct {
		Type      string `json:"type"`
		ID        string `json:"id"`
		Name      string `json:"name"`
		Text      string `json:"text"`
		Thinking  string `json:"thinking"`
		Signature string `json:"signature"`
		Data      string `json:"data"`
	} `json:"content_block"`
	Delta *struct {
		Type        string `json:"type"`
		Text        string `json:"text"`
		Thinking    string `json:"thinking"`
		Signature   string `json:"signature"`
		PartialJSON string `json:"partial_json"`
		StopReason  string `json:"stop_reason"`
	} `json:"delta"`
	Usage *struct {
		InputTokens              int64 `json:"input_tokens"`
		OutputTokens             int64 `json:"output_tokens"`
		CacheReadInputTokens     int64 `json:"cache_read_input_tokens"`
		CacheCreationInputTokens int64 `json:"cache_creation_input_tokens"`
		CacheCreation            *struct {
			Ephemeral1hInputTokens int64 `json:"ephemeral_1h_input_tokens"`
		} `json:"cache_creation"`
	} `json:"usage"`
}

func parseAnthropicSSE(body interface{ Read([]byte) (int, error) }, provider model.Provider, defaultModel string, useToolPrefix bool, cb StreamCallbacks) (*LLMResponse, error) {
	sc := bufio.NewScanner(body)
	bufPtr := getSSEBuf()
	defer putSSEBuf(bufPtr)
	sc.Buffer(*bufPtr, maxSSEScannerBytes)

	type activeBlock struct {
		kind      string
		id        string
		name      string
		data      string
		text      strings.Builder
		thinking  strings.Builder
		signature strings.Builder
		jsonArgs  strings.Builder
		emitted   bool
	}
	blocksByIdx := make(map[int]*activeBlock, 4)
	var blockOrder []int

	res := &LLMResponse{
		Message:     Message{Role: RoleAssistant, Provider: provider, ModelID: defaultModel},
		ActualModel: defaultModel,
		StopReason:  StopEndTurn,
	}

	var (
		eventType      string
		rawStopReason  string
		sawStopReason  bool
		sawMessageStop bool
	)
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
				PayloadTooLarge: IsPayloadTooLargeMessage(msg),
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
					if u.CacheCreation != nil {
						res.Usage.CacheWrite1hTokens += u.CacheCreation.Ephemeral1hInputTokens
					}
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
				if useToolPrefix {
					ab.name = stripAnthropicToolPrefix(ev.ContentBlock.Name)
				} else {
					ab.name = ev.ContentBlock.Name
				}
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
				if initSig := ev.ContentBlock.Signature; initSig != "" {
					ab.signature.WriteString(initSig)
				}
			} else if kind == "redacted_thinking" {
				ab.data = ev.ContentBlock.Data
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

		case "content_block_stop":
			ab := blocksByIdx[ev.Index]
			if ab == nil {
				continue
			}
			// Require non-empty valid JSON before emitting mid-stream so a max_tokens cutoff that
			// closes an empty tool_use block right before message_delta is never speculatively run.
			if ab.kind == "tool_use" && !ab.emitted && cb.OnToolCall != nil &&
				strings.TrimSpace(ab.id) != "" && strings.TrimSpace(ab.name) != "" {
				rawArgs := strings.TrimSpace(ab.jsonArgs.String())
				if rawArgs != "" && json.Valid([]byte(rawArgs)) {
					ab.emitted = true
					cb.OnToolCall(ContentBlock{
						Type:      BlockToolCall,
						ID:        ab.id,
						Name:      ab.name,
						Arguments: json.RawMessage(rawArgs),
					})
				}
			}

		case "message_delta":
			if ev.Delta != nil && ev.Delta.StopReason != "" {
				sawStopReason = true
				rawStopReason = ev.Delta.StopReason
				switch ev.Delta.StopReason {
				case "tool_use":
					res.StopReason = StopToolUse
				case "max_tokens":
					res.StopReason = StopMaxTokens
				case "pause_turn":
					res.StopReason = StopPauseTurn
				case "refusal":
					res.StopReason = StopRefusal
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
				if u.CacheCreation != nil && u.CacheCreation.Ephemeral1hInputTokens > 0 {
					res.Usage.CacheWrite1hTokens = u.CacheCreation.Ephemeral1hInputTokens
				}
			}

		case "message_stop":
			sawMessageStop = true
		}
	}
	if err := sc.Err(); err != nil {
		return nil, classifyTransportError(context.Background(), provider, "read anthropic stream", err)
	}
	if !sawMessageStop && !sawStopReason {
		return nil, &ProviderError{
			Provider:   provider,
			StatusCode: 502,
			Message:    "anthropic stream terminated before completion",
			Retryable:  true,
		}
	}

	hitMaxTokens := rawStopReason == "max_tokens" || res.StopReason == StopMaxTokens
	hasToolCalls := false
	for i, idx := range blockOrder {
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
		case "redacted_thinking":
			if ab.data != "" {
				res.Message.Content = append(res.Message.Content, ContentBlock{
					Type:             BlockThinking,
					EncryptedContent: ab.data,
					Redacted:         true,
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
			invalidJSON := rawArgs != "" && !json.Valid([]byte(rawArgs))
			truncatedTrailing := hitMaxTokens && i == len(blockOrder)-1
			missingMeta := strings.TrimSpace(ab.id) == "" || strings.TrimSpace(ab.name) == ""
			if invalidJSON || truncatedTrailing || missingMeta {
				name := strings.TrimSpace(ab.name)
				if name == "" {
					name = "unknown"
				}
				res.TruncatedToolCalls = append(res.TruncatedToolCalls, name)
				continue
			}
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
			if !ab.emitted && cb.OnToolCall != nil {
				ab.emitted = true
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
			Message:    fmt.Sprintf("anthropic stream returned incomplete tool call (%s)", strings.Join(res.TruncatedToolCalls, ", ")),
			Retryable:  true,
		}
	} else if hasToolCalls {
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
