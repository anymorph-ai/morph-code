package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const compactionSystemPrompt = `You compact an ongoing coding agent conversation into a concise, lossless handoff summary so work can continue without losing context, constraints, or previously granted permissions.
Include:
1. Primary Goal, User Constraints & Approvals: capture the user's explicit goal, scope, and all non-tool-result user messages, preferences, constraints, and previously granted permissions/approvals verbatim so the next turn never re-asks already granted permissions or drifts from user rules.
2. Decisions & Key Codebase Findings: decisions made, exact file paths, symbols, commands, and verified observations.
3. Applied Changes vs Remaining Steps: what has already been modified or verified vs pending steps.
4. Errors, Fixes & Blockers: errors encountered, how they were resolved, test outcomes, and genuine blockers or open questions.
5. Immediate Current Work & Next Step: exact state immediately before compaction, including direct quotes of the latest user instruction and active subtask to prevent scope drift.
Be factual, structured, and concise. Do not invent details.`

const compactionForkUserPrompt = `[System compaction request — DO NOT call any tools]
Stop all tool execution and output ONLY a concise, lossless handoff summary of this conversation so work can continue seamlessly after compacting earlier turns. Do NOT invoke any tools, do NOT ask questions, and do NOT continue the task — reply with plain structured text only.

Include:
1. Primary Goal, User Constraints & Approvals: capture the user's explicit goal, scope, and all non-tool-result user messages, preferences, constraints, and previously granted permissions/approvals verbatim so the next turn never re-asks already granted permissions or drifts from user rules.
2. Decisions & Key Codebase Findings: decisions made, exact file paths, symbols, commands, and verified observations.
3. Applied Changes vs Remaining Steps: what has already been modified or verified vs pending steps.
4. Errors, Fixes & Blockers: errors encountered, how they were resolved, test outcomes, and genuine blockers or open questions.
5. Immediate Current Work & Next Step: exact state immediately before compaction, including direct quotes of the latest user instruction and active subtask to prevent scope drift.

Be factual, structured, and concise. Do not invent details.`

const (
	// estimatedTokensPerImage approximates provider vision token cost for a typical screenshot
	// (~1.6K-3K tokens across Anthropic/OpenAI/Gemini tile encoders).
	estimatedTokensPerImage int64 = 2500
)

// EstimateMessagesTokens roughly estimates token count across canonical session messages,
// including opaque reasoning payloads/signatures and realistic per-image visual token cost.
func EstimateMessagesTokens(msgs []Message) int64 {
	var chars int64
	var imageTokens int64
	for _, m := range msgs {
		chars += 16
		for _, b := range m.Content {
			switch b.Type {
			case BlockText:
				chars += int64(len(b.Text))
			case BlockThinking:
				chars += int64(len(b.Thinking) + len(b.EncryptedContent) + len(b.ThinkingSignature))
			case BlockToolCall:
				chars += int64(len(b.Name) + len(b.Arguments) + 32)
			case BlockImage:
				imageTokens += estimatedTokensPerImage
			}
		}
	}
	return chars/3 + imageTokens + 1
}

const (
	defaultMicroCompactKeepRecent = 8
	defaultMicroCompactMinBytes   = 2048
	microCompactErrorMinBytes     = 4096
	compactionMaxTokens           = 16384
)

// compactionReasoningEffort picks the lowest safe reasoning effort for compaction summarization.
// Always-on thinking models (Claude 5+, Codex, DeepSeek, NEAR AI, Agy) default to medium/high
// reasoning when effort is omitted, which can starve or slow summary output; custom endpoints
// and Claude 4.x keep thinking off when effort is omitted.
func compactionReasoningEffort(req LLMRequest) model.ReasoningEffort {
	if strings.TrimSpace(req.CustomProviderID) != "" {
		return ""
	}
	switch req.Provider {
	case model.ProviderClaude:
		if claudeAlwaysOnThinking(req.WireModel) {
			return model.EffortLow
		}
		return ""
	case model.ProviderCodex, model.ProviderDeepSeek:
		return model.EffortLow
	default:
		return ""
	}
}

// MicroCompactMessages performs zero-LLM-cost stage-1 compaction outside the most recent
// keepRecent messages while preserving tool_call / tool_result pairing, active-turn reasoning,
// and recent working context verbatim:
//   - Folds bulky older tool outputs and tool-result images into concise stubs.
//   - Strips BlockThinking blocks (text, EncryptedContent, ThinkingSignature) from RoleAssistant
//     messages in completed prior user turns (strictly before the latest RoleUser boundary).
//   - Replaces old RoleUser images with compact text stubs.
//   - Drops superseded older RoleContextUpdate messages, keeping the most recent one.
func MicroCompactMessages(msgs []Message, keepRecent, minBytesToPrune int) ([]Message, int, int64) {
	if keepRecent <= 0 {
		keepRecent = defaultMicroCompactKeepRecent
	}
	if minBytesToPrune <= 0 {
		minBytesToPrune = defaultMicroCompactMinBytes
	}
	if len(msgs) <= keepRecent {
		return msgs, 0, 0
	}

	cutoff := len(msgs) - keepRecent
	latestUserIdx := -1
	lastCtxIdx := -1
	for i := len(msgs) - 1; i >= 0; i-- {
		if latestUserIdx < 0 && msgs[i].Role == RoleUser {
			latestUserIdx = i
		}
		if lastCtxIdx < 0 && msgs[i].Role == RoleContextUpdate {
			lastCtxIdx = i
		}
		if latestUserIdx >= 0 && lastCtxIdx >= 0 {
			break
		}
	}

	var (
		prunedCount int
		savedBytes  int64
		out         []Message
	)
	ensureOut := func(idx int) {
		if out == nil {
			out = make([]Message, 0, len(msgs))
			out = append(out, msgs[:idx]...)
		}
	}

	for i := 0; i < cutoff; i++ {
		m := msgs[i]
		switch m.Role {
		case RoleContextUpdate:
			if i < lastCtxIdx {
				ensureOut(i)
				prunedCount++
				savedBytes += int64(len(m.TextContent()) + 16)
				continue
			}
			if out != nil {
				out = append(out, m)
			}

		case RoleAssistant:
			if i >= latestUserIdx {
				if out != nil {
					out = append(out, m)
				}
				continue
			}
			hasThinking := false
			var thinkingBytes int64
			for _, blk := range m.Content {
				if blk.Type == BlockThinking {
					hasThinking = true
					thinkingBytes += int64(len(blk.Thinking) + len(blk.EncryptedContent) + len(blk.ThinkingSignature))
				}
			}
			if !hasThinking {
				if out != nil {
					out = append(out, m)
				}
				continue
			}
			newBlocks := make([]ContentBlock, 0, len(m.Content))
			for _, blk := range m.Content {
				if blk.Type == BlockThinking {
					continue
				}
				newBlocks = append(newBlocks, blk)
			}
			if len(newBlocks) == 0 {
				const stub = "(thinking omitted)"
				newBlocks = []ContentBlock{{Type: BlockText, Text: stub}}
				thinkingBytes -= int64(len(stub))
			}
			ensureOut(i)
			m.Content = newBlocks
			out = append(out, m)
			prunedCount++
			if thinkingBytes > 0 {
				savedBytes += thinkingBytes
			}

		case RoleUser:
			hasImage := false
			for _, blk := range m.Content {
				if blk.Type == BlockImage && blk.Data != "" {
					hasImage = true
					break
				}
			}
			if !hasImage {
				if out != nil {
					out = append(out, m)
				}
				continue
			}
			newBlocks := make([]ContentBlock, 0, len(m.Content))
			for _, blk := range m.Content {
				if blk.Type == BlockImage {
					if blk.Data == "" {
						continue
					}
					mimeLabel := blk.MimeType
					if mimeLabel == "" {
						mimeLabel = "image"
					}
					imgStub := fmt.Sprintf("[pruned earlier user image (%s, %d bytes)]", mimeLabel, len(blk.Data))
					newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: imgStub})
					if delta := int64(len(blk.Data) - len(imgStub)); delta > 0 {
						savedBytes += delta
					}
					continue
				}
				newBlocks = append(newBlocks, blk)
			}
			ensureOut(i)
			m.Content = newBlocks
			out = append(out, m)
			prunedCount++

		case RoleToolResult:
			threshold := minBytesToPrune
			if m.IsError && threshold < microCompactErrorMinBytes {
				threshold = microCompactErrorMinBytes
			}
			txt := m.TextContent()
			pruneText := len(txt) >= threshold && !strings.HasPrefix(txt, "[pruned earlier ")
			hasImage := false
			for _, blk := range m.Content {
				if blk.Type == BlockImage && blk.Data != "" {
					hasImage = true
					break
				}
			}
			if !pruneText && !hasImage {
				if out != nil {
					out = append(out, m)
				}
				continue
			}
			ensureOut(i)
			toolLabel := m.ToolName
			if toolLabel == "" {
				toolLabel = "tool"
			}
			var textStub string
			if pruneText {
				textStub = microCompactTextStub(toolLabel, txt)
			}
			newBlocks := make([]ContentBlock, 0, len(m.Content))
			replacedText := false
			for _, blk := range m.Content {
				switch blk.Type {
				case BlockText:
					if pruneText {
						if !replacedText {
							newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: textStub})
							replacedText = true
						}
						continue
					}
					newBlocks = append(newBlocks, blk)
				case BlockImage:
					if blk.Data == "" {
						continue
					}
					mimeLabel := blk.MimeType
					if mimeLabel == "" {
						mimeLabel = "image"
					}
					imgStub := microCompactImageStub(toolLabel, mimeLabel, len(blk.Data))
					newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: imgStub})
					if delta := int64(len(blk.Data) - len(imgStub)); delta > 0 {
						savedBytes += delta
					}
				default:
					newBlocks = append(newBlocks, blk)
				}
			}
			if pruneText && !replacedText {
				newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: textStub})
			}
			m.Content = newBlocks
			out = append(out, m)
			prunedCount++
			if pruneText {
				if delta := int64(len(txt) - len(textStub)); delta > 0 {
					savedBytes += delta
				}
			}

		default:
			if out != nil {
				out = append(out, m)
			}
		}
	}

	if out == nil {
		return msgs, 0, 0
	}
	out = append(out, msgs[cutoff:]...)
	return out, prunedCount, savedBytes
}

// estimateMicroCompactSavingsBytes estimates token-equivalent bytes (at ~4 bytes/token) that
// MicroCompactMessages would reclaim outside keepRecent without allocating. Images contribute
// their token-equivalent byte footprint (estimatedTokensPerImage*4) rather than raw base64 size
// so a single screenshot does not falsely trigger warm-cache mid-loop batch pruning.
func estimateMicroCompactSavingsBytes(msgs []Message, keepRecent, minBytesToPrune int) int64 {
	if keepRecent <= 0 {
		keepRecent = defaultMicroCompactKeepRecent
	}
	if minBytesToPrune <= 0 {
		minBytesToPrune = defaultMicroCompactMinBytes
	}
	if len(msgs) <= keepRecent {
		return 0
	}
	cutoff := len(msgs) - keepRecent
	latestUserIdx := -1
	lastCtxIdx := -1
	for i := len(msgs) - 1; i >= 0; i-- {
		if latestUserIdx < 0 && msgs[i].Role == RoleUser {
			latestUserIdx = i
		}
		if lastCtxIdx < 0 && msgs[i].Role == RoleContextUpdate {
			lastCtxIdx = i
		}
		if latestUserIdx >= 0 && lastCtxIdx >= 0 {
			break
		}
	}
	const approxStubBytes int64 = 160
	var savings int64
	for i := 0; i < cutoff; i++ {
		m := msgs[i]
		switch m.Role {
		case RoleContextUpdate:
			if i < lastCtxIdx {
				savings += int64(len(m.TextContent()) + 16)
			}
		case RoleAssistant:
			if i < latestUserIdx {
				for _, blk := range m.Content {
					if blk.Type == BlockThinking {
						savings += int64(len(blk.Thinking) + len(blk.EncryptedContent) + len(blk.ThinkingSignature))
					}
				}
			}
		case RoleUser:
			for _, blk := range m.Content {
				if blk.Type == BlockImage && blk.Data != "" {
					savings += estimatedTokensPerImage * 4
				}
			}
		case RoleToolResult:
			threshold := minBytesToPrune
			if m.IsError && threshold < microCompactErrorMinBytes {
				threshold = microCompactErrorMinBytes
			}
			txt := m.TextContent()
			if len(txt) >= threshold && !strings.HasPrefix(txt, "[pruned earlier ") {
				if delta := int64(len(txt)) - approxStubBytes; delta > 0 {
					savings += delta
				}
			}
			for _, blk := range m.Content {
				if blk.Type == BlockImage && blk.Data != "" {
					savings += estimatedTokensPerImage * 4
				}
			}
		}
	}
	return savings
}

// rawMessagesWireBytes returns the raw un-capped byte footprint of msgs including base64 images,
// tool arguments, thinking text, encrypted reasoning payloads, and signatures.
func rawMessagesWireBytes(msgs []Message) (nonImageBytes, imageBytes int64) {
	for _, m := range msgs {
		nonImageBytes += 64
		for _, b := range m.Content {
			switch b.Type {
			case BlockText:
				nonImageBytes += int64(len(b.Text))
			case BlockThinking:
				nonImageBytes += int64(len(b.Thinking) + len(b.EncryptedContent) + len(b.ThinkingSignature))
			case BlockToolCall:
				nonImageBytes += int64(len(b.Name) + len(b.Arguments) + 64)
			case BlockImage:
				imageBytes += int64(len(b.Data))
			}
		}
	}
	return nonImageBytes, imageBytes
}

// EstimateRequestWireBytes estimates the serialized HTTP JSON payload size of an outgoing LLM request,
// including reasoning encrypted_content/signatures and the post-budget image payload.
func EstimateRequestWireBytes(systemPrompt, dynamicContext string, msgs []Message) int64 {
	nonImg, img := rawMessagesWireBytes(msgs)
	nonImg += int64(len(systemPrompt) + len(dynamicContext))
	if img > maxProviderTotalImageBase64Bytes {
		img = maxProviderTotalImageBase64Bytes
	}
	// Include ~6% JSON escaping/structural overhead on non-image fields.
	return nonImg + nonImg/16 + img
}

const (
	emergencyToolResultMaxBytes    = 8 * 1024
	emergencyToolResultHeadBytes   = 4 * 1024
	emergencyToolResultTailBytes   = 2 * 1024
	emergencyMessageTextMaxBytes   = 256 * 1024
	emergencyMessageTextHeadBytes  = 128 * 1024
	emergencyMessageTextTailBytes  = 64 * 1024
	emergencyThinkingMaxChars      = 2048
	emergencyImageMaxLongEdge      = 1024
	emergencyImageMaxPerImageBytes = 256 * 1024
	emergencyImageMaxTotalBytes    = 2 * 1024 * 1024
	emergencyNonImageFoldThreshold = 256 * 1024
)

// ShrinkMessagesForPayloadLimit is the last-resort HTTP 413 / wire-budget reducer. It strips opaque
// reasoning ciphertext/signatures, trims oversized tool outputs (including recent ones), compresses
// remaining images into a strict 2 MiB budget, and folds bulky history if non-image bytes remain high.
func ShrinkMessagesForPayloadLimit(msgs []Message) ([]Message, int64) {
	if len(msgs) == 0 {
		return msgs, 0
	}
	beforeNonImg, beforeImg := rawMessagesWireBytes(msgs)
	beforeTotal := beforeNonImg + beforeImg

	out := make([]Message, len(msgs))
	copy(out, msgs)

	// 1. Strip encrypted reasoning blobs / signatures and trim oversized tool results (including recent).
	for i := range out {
		m := out[i]
		var newBlocks []ContentBlock
		mutated := false
		for bi, b := range m.Content {
			switch b.Type {
			case BlockThinking:
				if b.EncryptedContent != "" || b.ThinkingSignature != "" || b.Redacted || len(b.Thinking) > emergencyThinkingMaxChars {
					if !mutated {
						newBlocks = append([]ContentBlock(nil), m.Content[:bi]...)
						mutated = true
					}
					if !b.Redacted && strings.TrimSpace(b.Thinking) != "" {
						b.Thinking = truncateText(b.Thinking, emergencyThinkingMaxChars)
						b.EncryptedContent = ""
						b.ThinkingSignature = ""
						newBlocks = append(newBlocks, b)
					}
					continue
				}
			case BlockText:
				if m.Role == RoleToolResult && len(b.Text) > emergencyToolResultMaxBytes {
					if !mutated {
						newBlocks = append([]ContentBlock(nil), m.Content[:bi]...)
						mutated = true
					}
					b.Text = headTailTruncateUTF8(b.Text, emergencyToolResultHeadBytes, emergencyToolResultTailBytes) +
						"\n[trimmed to fit provider request size limit]"
					newBlocks = append(newBlocks, b)
					continue
				}
				if m.Role != RoleToolResult && len(b.Text) > emergencyMessageTextMaxBytes {
					if !mutated {
						newBlocks = append([]ContentBlock(nil), m.Content[:bi]...)
						mutated = true
					}
					b.Text = headTailTruncateUTF8(b.Text, emergencyMessageTextHeadBytes, emergencyMessageTextTailBytes) +
						"\n[trimmed to fit provider request size limit]"
					newBlocks = append(newBlocks, b)
					continue
				}
			}
			if mutated {
				newBlocks = append(newBlocks, b)
			}
		}
		if mutated {
			if len(newBlocks) == 0 && m.Role == RoleAssistant {
				newBlocks = []ContentBlock{{Type: BlockText, Text: "(reasoning omitted to fit request size limit)"}}
			}
			m.Content = newBlocks
			out[i] = m
		}
	}

	// 2. Aggressively compress remaining images into a tight emergency budget (max 2 MiB total).
	out, _, _ = shrinkImagesForEmergencyBudget(out, emergencyImageMaxLongEdge, emergencyImageMaxPerImageBytes, emergencyImageMaxTotalBytes)

	// 3. If non-image text/tool history is still bulky and multiple turns exist, fold older turns.
	afterNonImg, _ := rawMessagesWireBytes(out)
	if afterNonImg > emergencyNonImageFoldThreshold && len(out) > 2 {
		split := len(out) - 1
		for split > 0 && out[split].Role == RoleToolResult {
			split--
		}
		if split > 0 {
			summary := truncateText(renderTranscriptForCompaction(out[:split], 24*1024), 6000)
			folded := make([]Message, 0, len(out)-split+1)
			folded = append(folded, Message{
				Role: RoleUser,
				Content: []ContentBlock{{
					Type: BlockText,
					Text: "[Compacted earlier conversation summary to fit provider request size limit]\n" + summary,
				}},
			})
			folded = append(folded, out[split:]...)
			out = folded
		}
	}

	out = NormalizeMessages(out)
	afterNonImg, afterImg := rawMessagesWireBytes(out)
	saved := beforeTotal - (afterNonImg + afterImg)
	if saved < 0 {
		saved = 0
	}
	return out, saved
}

// StripThinkingSignatures removes opaque provider thinking signatures, redacted thinking blobs,
// and encrypted reasoning payloads across msgs while keeping visible text and tool calls intact.
// Used reactively when upstream returns HTTP 400 for an invalid or mismatched thinking signature.
func StripThinkingSignatures(msgs []Message) ([]Message, int) {
	if len(msgs) == 0 {
		return msgs, 0
	}
	var out []Message
	stripped := 0
	for i, m := range msgs {
		if m.Role != RoleAssistant {
			continue
		}
		mutated := false
		var newBlocks []ContentBlock
		for bi, b := range m.Content {
			if b.Type == BlockThinking && (b.ThinkingSignature != "" || b.EncryptedContent != "" || b.Redacted) {
				if !mutated {
					newBlocks = append([]ContentBlock(nil), m.Content[:bi]...)
					mutated = true
				}
				stripped++
				continue
			}
			if mutated {
				newBlocks = append(newBlocks, b)
			}
		}
		if mutated {
			if out == nil {
				out = make([]Message, len(msgs))
				copy(out, msgs)
			}
			if len(newBlocks) == 0 {
				newBlocks = []ContentBlock{{Type: BlockText, Text: "(thinking omitted)"}}
			}
			m.Content = newBlocks
			out[i] = m
		}
	}
	if out == nil {
		return msgs, 0
	}
	return out, stripped
}

func firstNonEmptyLine(s string, maxChars int) string {
	for _, line := range strings.Split(s, "\n") {
		t := strings.TrimSpace(line)
		if t != "" {
			return truncateText(t, maxChars)
		}
	}
	return "(output)"
}

const (
	maxPluginSearchStubNames = 25
	maxPluginSearchStubChars = 300
)

func microCompactTextStub(toolLabel, txt string) string {
	preview := ""
	if isMorphPluginSearchTool(toolLabel) {
		preview = summarizeMorphPluginSearchOutput(txt)
	}
	if preview == "" {
		preview = firstNonEmptyLine(txt, 140)
	}
	if isReadOnlyMicroCompactTool(toolLabel) {
		return fmt.Sprintf("[pruned earlier %s output (%d bytes): %s — re-run %s if full content is needed]", toolLabel, len(txt), preview, toolLabel)
	}
	return fmt.Sprintf("[pruned earlier %s output (%d bytes): %s — DO NOT re-run %s; inspect current state via read/git diff if needed]", toolLabel, len(txt), preview, toolLabel)
}

func microCompactImageStub(toolLabel, mimeLabel string, dataLen int) string {
	if isReadOnlyMicroCompactTool(toolLabel) {
		return fmt.Sprintf("[pruned earlier %s image (%s, %d bytes) — re-run %s if needed]", toolLabel, mimeLabel, dataLen, toolLabel)
	}
	return fmt.Sprintf("[pruned earlier %s image (%s, %d bytes) — DO NOT re-run %s; inspect current state via read/git diff if needed]", toolLabel, mimeLabel, dataLen, toolLabel)
}

func isMorphPluginSearchTool(toolName string) bool {
	lower := strings.ToLower(strings.TrimSpace(toolName))
	return lower == "morph_plugin_search" ||
		strings.HasSuffix(lower, "__morph_plugin_search") ||
		strings.HasSuffix(lower, "_morph_plugin_search")
}

// isReadOnlyMicroCompactTool conservatively reports whether toolName is safe to re-run without
// side effects. Unknown or side-effecting tools return false so pruned stubs instruct the model
// NOT to re-run them.
func isReadOnlyMicroCompactTool(toolName string) bool {
	lower := strings.ToLower(strings.TrimSpace(toolName))
	if lower == "" || lower == "tool" {
		return false
	}
	server := ""
	base := lower
	if strings.HasPrefix(lower, "mcp__") {
		if parts := strings.SplitN(lower, "__", 3); len(parts) == 3 {
			server = parts[1]
			base = parts[2]
		}
	}

	switch base {
	case "edit", "write", "delete_file", "move_file",
		"bash", "bash_kill", "subagent",
		"todo_write", "ask_user", "submit_plan",
		"rename_thread", "start_thread", "open_preview",
		"memory_write", "memory_save",
		"schedule_create", "schedule_delete", "schedule_update",
		"ensure_toolchain", "request_env_sync",
		"morph_plugin_call", "morph_wait_approval", "morph_render_html":
		return false
	case "read", "grep", "find", "ls",
		"web_search", "web_fetch", "web_scrape", "querying_web_search", "querying_web_scrape",
		"read_thread", "list_threads",
		"bash_status", "schedule_list", "env_status", "todo_read",
		"memory_read", "memory_search", "memory_list",
		"space_read", "space_search", "space_list",
		"morph_plugin_search", "morph_plugins_status",
		"gmail_search", "gmail_read_thread", "gmail_list_drafts",
		"team_list_rooms", "team_read_messages", "team_read_thread", "team_read_attachment", "team_search",
		"code_repos", "code_docs", "code_search", "code_context", "code_releases":
		return true
	}

	tokens := strings.FieldsFunc(base, func(r rune) bool {
		return r == '_' || r == '-' || r == '.' || r == ':'
	})
	if len(tokens) == 0 {
		return false
	}
	hasReadToken := false
	for _, tok := range tokens {
		switch tok {
		case "create", "update", "delete", "remove", "send", "post", "write", "edit",
			"merge", "close", "draft", "reply", "comment", "archive", "assign",
			"publish", "deploy", "run", "execute", "exec", "trigger", "revoke", "cancel",
			"move", "rename", "link", "unlink", "upload", "invite", "save", "upsert", "set",
			"add", "put", "patch", "mutate", "destroy", "rerun", "kill", "start", "stop",
			"restart", "click", "type", "fill", "submit", "press", "navigate", "append",
			"authenticate", "call", "wait":
			return false
		case "get", "list", "read", "search", "fetch", "find", "check", "status",
			"snapshot", "query", "scrape", "inspect", "describe", "show", "view",
			"lookup", "stat", "diff", "log":
			hasReadToken = true
		}
	}
	if server == "morph-web" || server == "morph-code" {
		return true
	}
	return hasReadToken
}

// summarizeMorphPluginSearchOutput extracts discovered tool names from morph_plugin_search output
// (supporting both raw JSON payloads and compacted bulleted summaries) so micro-compaction
// preserves the discovered names instead of only {"total_tools":...} or header stats.
func summarizeMorphPluginSearchOutput(txt string) string {
	type toolEntry struct {
		Name string `json:"name"`
	}
	var payload struct {
		Tools []toolEntry `json:"tools"`
	}
	var names []string
	if err := json.Unmarshal([]byte(txt), &payload); err == nil && len(payload.Tools) > 0 {
		for _, t := range payload.Tools {
			if n := strings.TrimSpace(t.Name); n != "" {
				names = append(names, n)
			}
		}
	} else if idx := strings.Index(txt, `"tools"`); idx >= 0 {
		// Fallback for truncated or trailed JSON payloads: stream complete entries from the tools array.
		rest := txt[idx:]
		if arrStart := strings.IndexByte(rest, '['); arrStart >= 0 {
			dec := json.NewDecoder(strings.NewReader(rest[arrStart:]))
			if tok, err := dec.Token(); err == nil && tok == json.Delim('[') {
				for dec.More() {
					var entry toolEntry
					if err := dec.Decode(&entry); err != nil {
						break
					}
					if n := strings.TrimSpace(entry.Name); n != "" {
						names = append(names, n)
					}
				}
			}
		}
	}
	if len(names) == 0 {
		// Compacted bulleted morph_plugin_search format: "- <tool_name>(args...) — description".
		for _, line := range strings.Split(txt, "\n") {
			trimmed := strings.TrimSpace(line)
			if !strings.HasPrefix(trimmed, "- ") {
				continue
			}
			rest := strings.TrimSpace(strings.TrimPrefix(trimmed, "- "))
			if rest == "" {
				continue
			}
			if cut := strings.IndexAny(rest, "( \t—:"); cut > 0 {
				rest = rest[:cut]
			}
			if n := strings.TrimSpace(rest); n != "" {
				names = append(names, n)
			}
		}
	}
	if len(names) == 0 {
		return ""
	}

	seen := make(map[string]struct{}, len(names))
	unique := make([]string, 0, len(names))
	for _, n := range names {
		if _, ok := seen[n]; ok {
			continue
		}
		seen[n] = struct{}{}
		unique = append(unique, n)
	}

	var kept []string
	curLen := 0
	for _, n := range unique {
		if len(kept) >= maxPluginSearchStubNames {
			break
		}
		addLen := len(n)
		if len(kept) > 0 {
			addLen += 2 // ", "
		}
		if len(kept) > 0 && curLen+addLen > maxPluginSearchStubChars {
			break
		}
		if len(kept) == 0 && len(n) > maxPluginSearchStubChars {
			n = truncateText(n, maxPluginSearchStubChars)
			addLen = len(n)
		}
		kept = append(kept, n)
		curLen += addLen
	}
	if len(kept) == 0 {
		return ""
	}
	if omitted := len(unique) - len(kept); omitted > 0 {
		return fmt.Sprintf("tools: %s (+%d more)", strings.Join(kept, ", "), omitted)
	}
	return fmt.Sprintf("tools: %s", strings.Join(kept, ", "))
}

// IsCompactionRequest reports whether req is an internal conversation-compaction call
// (either a warm-prefix fork compaction or the standalone compaction fallback).
func IsCompactionRequest(req LLMRequest) bool {
	if req.SystemPrompt == compactionSystemPrompt {
		return true
	}
	if n := len(req.Messages); n > 0 && req.Messages[n-1].Role == RoleUser {
		return strings.HasPrefix(req.Messages[n-1].TextContent(), "[System compaction request")
	}
	return false
}

// CompactMessages summarizes older conversation turns while preserving the most recent tail verbatim.
// When baseReq carries a non-empty SystemPrompt (warm session prefix), it first attempts a warm-prefix
// fork request preserving SystemPrompt, Tools, and the existing message prefix verbatim with a single
// trailing RoleUser summary instruction to reuse the provider KV cache. If that attempt errors,
// attempts a tool call, or returns empty text (or when SystemPrompt is empty), it falls back to the
// standalone compaction prompt and finally to a deterministic trimmed transcript.
func CompactMessages(ctx context.Context, streamFn StreamFunc, baseReq LLMRequest, msgs []Message, keepTail int) ([]Message, string, error) {
	if keepTail <= 0 {
		keepTail = 6
	}
	if len(msgs) <= keepTail+1 {
		return msgs, "", nil
	}

	// Ensure split point does not orphan a tool_result from its preceding assistant tool_call.
	split := len(msgs) - keepTail
	for split > 0 && msgs[split].Role == RoleToolResult {
		split--
	}
	if split <= 0 {
		return msgs, "", nil
	}

	older := msgs[:split]
	tail := append([]Message(nil), msgs[split:]...)

	transcript := renderTranscriptForCompaction(older, 48*1024)
	summary := ""

	if streamFn != nil {
		effort := compactionReasoningEffort(baseReq)
		if strings.TrimSpace(baseReq.SystemPrompt) != "" {
			warmReq := baseReq
			warmReq.DynamicContext = ""
			warmReq.MaxTokens = compactionMaxTokens
			warmReq.ReasoningEffort = effort
			if !warmReq.BaseReasoningEffort.Valid() {
				warmReq.BaseReasoningEffort = effort
			}
			forkMsgs := make([]Message, 0, len(msgs)+1)
			forkMsgs = append(forkMsgs, msgs...)
			forkMsgs = append(forkMsgs, Message{
				Role: RoleUser,
				Content: []ContentBlock{{
					Type: BlockText,
					Text: compactionForkUserPrompt,
				}},
			})
			warmReq.Messages = forkMsgs
			if res, err := streamFn(ctx, warmReq, StreamCallbacks{}); err == nil && res != nil && len(res.Message.ToolCalls()) == 0 {
				summary = strings.TrimSpace(res.Message.TextContent())
			}
		}
		if summary == "" {
			compReq := baseReq
			compReq.SystemPrompt = compactionSystemPrompt
			compReq.DynamicContext = ""
			compReq.Tools = nil
			compReq.ToolChoice = ""
			compReq.CodexTurnState = ""
			compReq.ReasoningEffort = effort
			compReq.BaseReasoningEffort = effort
			compReq.MaxTokens = compactionMaxTokens
			compReq.Messages = []Message{{
				Role: RoleUser,
				Content: []ContentBlock{{
					Type: BlockText,
					Text: "Summarize this earlier session history for seamless continuation:\n\n" + transcript,
				}},
			}}
			if res, err := streamFn(ctx, compReq, StreamCallbacks{}); err == nil && res != nil {
				summary = strings.TrimSpace(res.Message.TextContent())
			}
		}
	}

	if summary == "" {
		summary = truncateText(transcript, 6000)
	}

	compacted := make([]Message, 0, len(tail)+1)
	compacted = append(compacted, Message{
		Role: RoleUser,
		Content: []ContentBlock{{
			Type: BlockText,
			Text: "[Compacted earlier conversation summary]\n" + summary,
		}},
	})
	compacted = append(compacted, tail...)
	return NormalizeMessages(compacted), summary, nil
}

func renderTranscriptForCompaction(msgs []Message, maxBytes int) string {
	var b strings.Builder
	for _, m := range msgs {
		if b.Len() >= maxBytes {
			b.WriteString("\n...[earlier turns truncated]...\n")
			break
		}
		switch m.Role {
		case RoleUser:
			if t := strings.TrimSpace(m.TextContent()); t != "" {
				fmt.Fprintf(&b, "USER: %s\n\n", truncateText(t, 2000))
			}
		case RoleAssistant:
			if t := strings.TrimSpace(m.TextContent()); t != "" {
				fmt.Fprintf(&b, "ASSISTANT: %s\n", truncateText(t, 2000))
			}
			for _, tc := range m.ToolCalls() {
				fmt.Fprintf(&b, "TOOL_CALL %s(%s)\n", tc.Name, truncateText(string(tc.Arguments), 400))
			}
			b.WriteString("\n")
		case RoleToolResult:
			status := "ok"
			if m.IsError {
				status = "error"
			}
			fmt.Fprintf(&b, "TOOL_RESULT %s [%s]: %s\n", m.ToolName, status, truncateText(strings.TrimSpace(m.TextContent()), 800))
		}
	}
	return b.String()
}
