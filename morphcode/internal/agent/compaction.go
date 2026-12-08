package agent

import (
	"context"
	"fmt"
	"strings"
)

const compactionSystemPrompt = `You compact an ongoing coding agent conversation into a concise, lossless handoff summary so work can continue without losing context.
Include:
1. User's goal & key requirements
2. Decisions made and important codebase findings (exact file paths, symbols, commands)
3. Changes already applied vs remaining steps
4. Any blockers, test outcomes, or open questions
Be factual, structured, and concise. Do not invent details.`

// EstimateMessagesTokens roughly estimates token count across canonical session messages.
func EstimateMessagesTokens(msgs []Message) int64 {
	var chars int64
	for _, m := range msgs {
		chars += 16
		for _, b := range m.Content {
			switch b.Type {
			case BlockText:
				chars += int64(len(b.Text))
			case BlockThinking:
				chars += int64(len(b.Thinking))
			case BlockToolCall:
				chars += int64(len(b.Name) + len(b.Arguments) + 32)
			case BlockImage:
				chars += 4000 // ~1000-1300 tokens per image
			}
		}
	}
	return chars/3 + 1
}

const (
	defaultMicroCompactKeepRecent = 8
	defaultMicroCompactMinBytes   = 2048
	microCompactErrorMinBytes     = 4096
)

// MicroCompactMessages performs zero-LLM-cost stage-1 compaction by folding bulky, older tool
// outputs (outside the most recent keepRecent messages) into concise stubs while preserving
// tool_call / tool_result pairing and recent working context verbatim.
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
	var (
		prunedCount int
		savedBytes  int64
		out         []Message
	)

	for i := 0; i < cutoff; i++ {
		m := msgs[i]
		if m.Role != RoleToolResult {
			if out != nil {
				out[i] = m
			}
			continue
		}
		threshold := minBytesToPrune
		if m.IsError && threshold < microCompactErrorMinBytes {
			threshold = microCompactErrorMinBytes
		}
		txt := m.TextContent()
		if len(txt) < threshold || strings.HasPrefix(txt, "[pruned earlier ") {
			if out != nil {
				out[i] = m
			}
			continue
		}
		if out == nil {
			out = make([]Message, len(msgs))
			copy(out, msgs)
		}
		firstLine := firstNonEmptyLine(txt, 140)
		toolLabel := m.ToolName
		if toolLabel == "" {
			toolLabel = "tool"
		}
		stub := fmt.Sprintf("[pruned earlier %s output (%d bytes): %s — re-run %s if full content is needed]", toolLabel, len(txt), firstLine, toolLabel)
		newBlocks := make([]ContentBlock, 0, len(m.Content))
		replacedText := false
		for _, blk := range m.Content {
			if blk.Type == BlockText {
				if !replacedText {
					newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: stub})
					replacedText = true
				}
				continue
			}
			newBlocks = append(newBlocks, blk)
		}
		if !replacedText {
			newBlocks = append(newBlocks, ContentBlock{Type: BlockText, Text: stub})
		}
		m.Content = newBlocks
		out[i] = m
		prunedCount++
		if delta := int64(len(txt) - len(stub)); delta > 0 {
			savedBytes += delta
		}
	}

	if out == nil {
		return msgs, 0, 0
	}
	return out, prunedCount, savedBytes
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

// CompactMessages summarizes older conversation turns while preserving the most recent tail verbatim.
// If the LLM summarization call fails or streamFn is nil, falls back to a deterministic trimmed transcript
// so compaction never crashes or stalls a thread.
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
		compReq := baseReq
		compReq.SystemPrompt = compactionSystemPrompt
		compReq.DynamicContext = ""
		compReq.Tools = nil
		compReq.ToolChoice = ""
		compReq.ReasoningEffort = ""
		compReq.BaseReasoningEffort = ""
		compReq.MaxTokens = 2048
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
