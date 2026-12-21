package memory

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	MaxExtractTranscriptChars = 110_000 // leaves headroom below Worker 120,000-char ceiling for nonce framing + digest
	ChunkOverlapTurns         = 2
	MaxAgentsDigestChars      = 1500
	nativeErrorHeadBytes      = 500
)

// NormalizedTranscript holds the redacted, chunked, loop-stripped delta messages for Phase 1.
type NormalizedTranscript struct {
	Chunks             []string
	FullRedactedText   string
	SeqFrom            int
	SeqTo              int
	CompletedTurns     int
	SubstantiveSignal  bool
	ToolAssisted       bool
	SecretRedactions   int
	ContentHash        string
	AgentsRulesDigest  string
}

// NormalizeTranscript extracts delta messages (seq > lastExtractedSeq), strips injected memory tags,
// augments truncated NativeAdapter error heads when available, detects tool-assisted sessions,
// applies 1st-pass local secret redaction, and splits into turn-boundary chunks <= MaxExtractTranscriptChars.
func NormalizeTranscript(
	thread model.Thread,
	messages []model.Message,
	lastExtractedSeq int,
	dataRoot string,
	workspacePath string,
	memberID string,
) NormalizedTranscript {
	out := NormalizedTranscript{
		SeqFrom: lastExtractedSeq + 1,
		SeqTo:   len(messages),
	}
	if len(messages) == 0 || lastExtractedSeq >= len(messages) {
		out.SeqFrom = lastExtractedSeq
		out.SeqTo = lastExtractedSeq
		return out
	}

	nativeHeads := loadNativeSessionErrorHeads(dataRoot, thread)
	var turnLines []string
	var userTurns, assistantTurns int
	var hasFileChanges, hasUserCorrection bool

	for idx := lastExtractedSeq; idx < len(messages); idx++ {
		seq := idx + 1
		msg := messages[idx]
		parsedTS := parseTimeVal(msg.CreatedAt)
		ts := "unknown-date"
		if !parsedTS.IsZero() {
			ts = parsedTS.UTC().Format("2006-01-02")
		}

		cleanContent := StripMemoryTags(msg.Content)
		if msg.Role == "user" {
			userTurns++
			if looksLikeCorrectionOrPreference(cleanContent) {
				hasUserCorrection = true
			}
			line := fmt.Sprintf("[seq=%d role=user ts=%s]\n%s", seq, ts, truncateRunes(cleanContent, 6000))
			turnLines = append(turnLines, line)
			continue
		}
		if msg.Role == "system" {
			continue
		}

		// Assistant turn
		assistantTurns++
		var sb strings.Builder
		var files []string
		for _, fc := range msg.FileChanges {
			if strings.TrimSpace(fc.Path) != "" {
				files = append(files, fc.Path)
			}
		}
		if len(files) > 0 {
			hasFileChanges = true
		}
		if len(files) > 12 {
			files = append(files[:12], fmt.Sprintf("+%dmore", len(files)-12))
		}
		if len(files) > 0 {
			fmt.Fprintf(&sb, "[seq=%d role=assistant ts=%s files=%s]\n", seq, ts, strings.Join(files, ","))
		} else {
			fmt.Fprintf(&sb, "[seq=%d role=assistant ts=%s]\n", seq, ts)
		}

		for _, blk := range msg.Blocks {
			if isToolAssistedBlock(blk) {
				out.ToolAssisted = true
			}
			if blk.Kind == model.BlockThinking {
				continue
			}
			if blk.Kind == model.BlockToolCall || blk.Kind == model.BlockTerminal {
				toolSummary := formatToolBlock(blk, nativeHeads)
				if toolSummary != "" {
					sb.WriteString(toolSummary)
					sb.WriteByte('\n')
				}
			}
		}
		if cleanContent != "" {
			sb.WriteString(truncateRunes(cleanContent, 4000))
		}
		turnLines = append(turnLines, strings.TrimSpace(sb.String()))
	}

	out.CompletedTurns = minInt(userTurns, assistantTurns)
	out.SubstantiveSignal = out.CompletedTurns >= 2 || (out.CompletedTurns >= 1 && (hasUserCorrection || hasFileChanges))

	// 1st-pass local secret redaction on every turn before chunking or external transmission.
	redactedTurns := make([]string, len(turnLines))
	for i, t := range turnLines {
		redacted, n := RedactSecrets(t)
		redactedTurns[i] = redacted
		out.SecretRedactions += n
	}

	out.FullRedactedText = strings.Join(redactedTurns, "\n\n")
	sum := sha256.Sum256([]byte(out.FullRedactedText))
	out.ContentHash = hex.EncodeToString(sum[:])[:16]
	out.Chunks = chunkTurns(redactedTurns, MaxExtractTranscriptChars, ChunkOverlapTurns)
	out.AgentsRulesDigest = BuildAgentsDigest(workspacePath, dataRoot, memberID)
	return out
}

func formatToolBlock(blk model.TurnBlock, nativeHeads map[string]string) string {
	tool := strings.TrimSpace(blk.ToolName)
	if tool == "" {
		tool = string(blk.Kind)
	}
	// Only preserve tool invocations that carry durable signal (command failures, edits, searches, or explicit summaries).
	isErr := blk.Status == "error" || (blk.ExitCode != nil && *blk.ExitCode != 0)
	var parts []string
	parts = append(parts, "tool="+tool)
	if blk.Command != "" {
		parts = append(parts, "cmd="+truncateRunes(oneLineCompact(blk.Command), 160))
	}
	if blk.FilePath != "" {
		parts = append(parts, "file="+blk.FilePath)
	}
	if blk.ExitCode != nil {
		parts = append(parts, fmt.Sprintf("exit=%d", *blk.ExitCode))
	}
	if isErr {
		if head := nativeHeads[blk.ToolCallID]; head != "" {
			parts = append(parts, "head="+truncateRunes(oneLineCompact(head), nativeErrorHeadBytes))
		}
		tail := strings.TrimSpace(blk.Stderr)
		if tail == "" {
			tail = strings.TrimSpace(blk.Content)
		}
		if tail != "" {
			parts = append(parts, "tail="+truncateRunes(oneLineCompact(tail), 400))
		}
	} else if blk.Title != "" && (tool == "edit" || tool == "write" || tool == "bash") {
		parts = append(parts, "title="+truncateRunes(oneLineCompact(blk.Title), 140))
	} else {
		return ""
	}
	return "[" + strings.Join(parts, " ") + "]"
}

func isToolAssistedBlock(blk model.TurnBlock) bool {
	tool := strings.ToLower(strings.TrimSpace(blk.ToolName))
	if tool == "" {
		return false
	}
	switch {
	case strings.Contains(tool, "web_search"),
		strings.Contains(tool, "websearch"),
		strings.Contains(tool, "web_fetch"),
		strings.Contains(tool, "webfetch"),
		strings.Contains(tool, "search_web"),
		strings.Contains(tool, "read_url"):
		return true
	case strings.HasPrefix(tool, "mcp__"):
		// Local morph-memory and morph-worker MCP calls are internal, not external web/MCP tool-assisted sessions.
		if strings.HasPrefix(tool, "mcp__morph-memory__") || strings.HasPrefix(tool, "mcp__morph-worker__") {
			return false
		}
		return true
	}
	return false
}

func looksLikeCorrectionOrPreference(text string) bool {
	lower := strings.ToLower(text)
	hints := []string{
		"말고", "쓰지 마", "쓰지마", "항상", "절대", "앞으로", "기억해", "규칙", "선호", "대신",
		"don't use", "do not use", "instead of", "always use", "never use", "prefer ", "remember ", "stop using",
	}
	for _, h := range hints {
		if strings.Contains(lower, h) {
			return true
		}
	}
	return false
}

// chunkTurns splits turn entries along turn boundaries keeping each chunk <= maxChars
// with an overlap of `overlap` turns so cross-turn decisions aren't lost at split boundaries.
func chunkTurns(turns []string, maxChars, overlap int) []string {
	if len(turns) == 0 {
		return nil
	}
	if maxChars <= 0 {
		maxChars = MaxExtractTranscriptChars
	}
	var chunks []string
	start := 0
	for start < len(turns) {
		var cur []string
		curLen := 0
		end := start
		for end < len(turns) {
			piece := turns[end]
			if len(piece) > maxChars {
				piece = truncateRunes(piece, maxChars-64)
			}
			addLen := len(piece)
			if len(cur) > 0 {
				addLen += 2
			}
			if len(cur) > 0 && curLen+addLen > maxChars {
				break
			}
			cur = append(cur, piece)
			curLen += addLen
			end++
		}
		chunks = append(chunks, strings.Join(cur, "\n\n"))
		if end >= len(turns) {
			break
		}
		nextStart := end - overlap
		if nextStart <= start {
			nextStart = end
		}
		start = nextStart
	}
	return chunks
}

// loadNativeSessionErrorHeads inspects <dataRoot>/agent-sessions/ns-*.json for NativeAdapter
// threads to recover the first 500 bytes of failed tool outputs truncated by timeline.go.
func loadNativeSessionErrorHeads(dataRoot string, thread model.Thread) map[string]string {
	heads := make(map[string]string)
	if strings.TrimSpace(dataRoot) == "" || len(thread.ProviderSessions) == 0 {
		return heads
	}
	for _, sid := range thread.ProviderSessions {
		if !strings.HasPrefix(sid, "ns-") {
			continue
		}
		p := filepath.Join(dataRoot, "agent-sessions", filepath.Base(sid)+".json")
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		var sess struct {
			Messages []struct {
				Role       string `json:"role"`
				ToolCallID string `json:"toolCallId"`
				IsError    bool   `json:"isError"`
				Content    string `json:"content"`
			} `json:"messages"`
		}
		if err := json.Unmarshal(raw, &sess); err != nil {
			continue
		}
		for _, m := range sess.Messages {
			if m.Role == "tool" && m.ToolCallID != "" && m.Content != "" && (m.IsError || strings.Contains(strings.ToLower(m.Content), "error")) {
				head := m.Content
				if len(head) > nativeErrorHeadBytes {
					head = head[:nativeErrorHeadBytes]
				}
				heads[m.ToolCallID] = head
			}
		}
	}
	return heads
}

// BuildAgentsDigest extracts section headings and key concise bullets (<= 1,500 chars)
// from workspace AGENTS.md/CLAUDE.md and member global AGENTS.md so Phase 1/2 suppress
// duplicating already-checked-in static instructions.
func BuildAgentsDigest(workspacePath, dataRoot, memberID string) string {
	var paths []string
	if strings.TrimSpace(workspacePath) != "" {
		for _, name := range []string{"AGENTS.md", "CLAUDE.md"} {
			p := filepath.Join(workspacePath, name)
			if _, err := os.Stat(p); err == nil {
				paths = append(paths, p)
				break
			}
		}
	}
	if strings.TrimSpace(dataRoot) != "" && strings.TrimSpace(memberID) != "" {
		p := filepath.Join(dataRoot, "members", CanonicalKey(memberID), "AGENTS.md")
		if _, err := os.Stat(p); err == nil {
			paths = append(paths, p)
		}
	}
	if len(paths) == 0 {
		return ""
	}
	var sb strings.Builder
	for _, p := range paths {
		raw, err := os.ReadFile(p)
		if err != nil {
			continue
		}
		fmt.Fprintf(&sb, "[%s]\n", filepath.Base(p))
		for _, line := range strings.Split(string(raw), "\n") {
			t := strings.TrimSpace(line)
			if t == "" {
				continue
			}
			if strings.HasPrefix(t, "#") || strings.HasPrefix(t, "- ") || strings.HasPrefix(t, "* ") {
				sb.WriteString(truncateRunes(t, 120))
				sb.WriteByte('\n')
				if sb.Len() >= MaxAgentsDigestChars {
					break
				}
			}
		}
		if sb.Len() >= MaxAgentsDigestChars {
			break
		}
	}
	digest, _ := RedactSecrets(truncateRunes(strings.TrimSpace(sb.String()), MaxAgentsDigestChars))
	return digest
}

func truncateRunes(s string, max int) string {
	if max <= 0 {
		return ""
	}
	runes := []rune(s)
	if len(runes) <= max {
		return s
	}
	return string(runes[:max]) + "..."
}

func minInt(a, b int) int {
	if a < b {
		return a
	}
	return b
}
