package harness

import (
	"encoding/json"
	"fmt"
	"strconv"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Stored steps keep only the tail of their output, the part people read when they open a step.
const (
	storedOutputTailChars       = 2000
	storedContentTailChars      = 1000
	storedCommandMaxChars       = 2048
	storedDiffMaxChars          = 4096
	snapshotRunningTailChars    = 8192
	snapshotCompletedThinkChars = 512
)

// TurnTimeline records one turn's stream events in the order they happened: the model's notes, its
// reasoning and every tool step. A text or reasoning delta extends the segment at the end of the timeline
// when that segment has the same kind and is still open; anything else in between starts a new segment,
// so a note written after a command becomes its own entry. A step event closes the open segment even when
// it updates a step recorded earlier, so a note written while a command ran stays apart from the text that
// follows the command.
// TurnTimeline is not safe for concurrent use; the caller serializes Apply with its broadcasts.
type TurnTimeline struct {
	entries     []model.TurnBlock
	index       map[string]int
	segments    int
	seededCount int
	openIdx     int
	openBuf     strings.Builder
}

func NewTurnTimeline() *TurnTimeline {
	return &TurnTimeline{index: make(map[string]int), openIdx: -1}
}

func (t *TurnTimeline) flushOpen() {
	if t.openIdx >= 0 && t.openIdx < len(t.entries) {
		t.entries[t.openIdx].Content = t.openBuf.String()
	}
	t.openBuf.Reset()
	t.openIdx = -1
}

// Seed pre-populates the timeline with work recorded before a daemon restart so the resumed turn continues
// the same work log seamlessly. Any open text/thinking segments are closed and segment IDs advance past
// seeded seg-N IDs so new deltas never collide.
func (t *TurnTimeline) Seed(blocks []model.TurnBlock) {
	if len(blocks) == 0 {
		return
	}
	t.flushOpen()
	for _, b := range blocks {
		if b.Kind == model.BlockText || b.Kind == model.BlockThinking {
			if b.Status == "running" || b.Status == "" {
				b.Status = "ok"
			}
		}
		if strings.HasPrefix(b.ID, "seg-") {
			if n, err := strconv.Atoi(strings.TrimPrefix(b.ID, "seg-")); err == nil && n > t.segments {
				t.segments = n
			}
		}
		t.upsert(b)
	}
	t.seededCount = len(t.entries)
}

// PreservePrefix marks all blocks currently recorded on the timeline as preserved across subsequent
// turn_reset events (such as an account retry right after a mid-turn model switch) and ensures Finish
// does not mistake pre-handoff text for the switched model's final answer.
func (t *TurnTimeline) PreservePrefix() {
	t.flushOpen()
	for i := range t.entries {
		if t.entries[i].Kind == model.BlockText || t.entries[i].Kind == model.BlockThinking {
			if t.entries[i].Status == "running" || t.entries[i].Status == "" {
				t.entries[i].Status = "ok"
			}
		}
	}
	t.seededCount = len(t.entries)
}

// Apply records ev and names the segment a text or reasoning delta extends in ev.Block, so clients can
// rebuild the same timeline. It reports whether the event should be sent to clients.
func (t *TurnTimeline) Apply(ev *model.StreamEvent) bool {
	switch ev.Type {
	case "turn_reset":
		t.openBuf.Reset()
		t.openIdx = -1
		if t.seededCount > 0 && t.seededCount <= len(t.entries) {
			t.entries = append([]model.TurnBlock(nil), t.entries[:t.seededCount]...)
			t.index = make(map[string]int, len(t.entries))
			maxSeg := 0
			for i, b := range t.entries {
				t.index[b.ID] = i
				if strings.HasPrefix(b.ID, "seg-") {
					if n, err := strconv.Atoi(strings.TrimPrefix(b.ID, "seg-")); err == nil && n > maxSeg {
						maxSeg = n
					}
				}
			}
			t.segments = maxSeg
		} else {
			t.entries = nil
			t.index = make(map[string]int)
			t.segments = 0
		}
		return false
	case "delta", "thinking":
		if ev.Delta == "" {
			return true
		}
		kind := model.BlockText
		if ev.Type == "thinking" {
			kind = model.BlockThinking
		}
		last := len(t.entries) - 1
		if last < 0 || t.entries[last].Kind != kind || t.entries[last].Status != "running" {
			t.flushOpen()
			t.segments++
			t.upsert(model.TurnBlock{ID: fmt.Sprintf("seg-%d", t.segments), Kind: kind, Status: "running"})
			last = len(t.entries) - 1
			t.openIdx = last
			t.openBuf.Reset()
		} else if t.openIdx != last {
			t.flushOpen()
			t.openIdx = last
			t.openBuf.WriteString(t.entries[last].Content)
		}
		t.openBuf.WriteString(ev.Delta)
		ev.Block = &model.TurnBlock{ID: t.entries[last].ID, Kind: kind}
	case "text_end":
		// An adapter finished one message; the next text starts a new segment.
		if last := len(t.entries) - 1; last >= 0 && t.entries[last].Kind == model.BlockText {
			t.flushOpen()
			t.entries[last].Status = "ok"
		}
		return false
	case "tool_call", "terminal", "approval_required", "approval_decided", "question_required", "question_answered", "user_input", "html_preview", "compaction", "model_switch", "image", "artifact":
		if ev.Block != nil {
			if last := len(t.entries) - 1; last >= 0 && t.entries[last].Status == "running" &&
				(t.entries[last].Kind == model.BlockText || t.entries[last].Kind == model.BlockThinking) {
				t.flushOpen()
				t.entries[last].Status = "ok"
			}
			merged := t.upsert(*ev.Block)
			*ev.Block = merged
		}
	}
	return true
}

func (t *TurnTimeline) upsert(b model.TurnBlock) model.TurnBlock {
	if pos, ok := t.index[b.ID]; ok {
		prev := t.entries[pos]
		if b.SubagentThreadID == "" && prev.SubagentThreadID != "" {
			b.SubagentThreadID = prev.SubagentThreadID
		}
		if b.SubagentModel == "" && prev.SubagentModel != "" {
			b.SubagentModel = prev.SubagentModel
		}
		if b.SubagentEffort == "" && prev.SubagentEffort != "" {
			b.SubagentEffort = prev.SubagentEffort
		}
		if b.SubagentRole == "" && prev.SubagentRole != "" {
			b.SubagentRole = prev.SubagentRole
		}
		if b.SubagentSummary == "" && prev.SubagentSummary != "" {
			b.SubagentSummary = prev.SubagentSummary
		}
		if len(b.ToolPreview) == 0 && len(prev.ToolPreview) > 0 {
			b.ToolPreview = prev.ToolPreview
		}
		if b.ToolKind == model.ToolKindAgent && (b.SubagentStatus == "" || b.SubagentStatus == "running") {
			switch b.Status {
			case "ok":
				b.SubagentStatus = "completed"
			case "error":
				b.SubagentStatus = "failed"
			}
		}
		t.entries[pos] = b
		return b
	}
	if b.ToolKind == model.ToolKindAgent && b.SubagentStatus == "" {
		switch b.Status {
		case "ok":
			b.SubagentStatus = "completed"
		case "error":
			b.SubagentStatus = "failed"
		case "running":
			b.SubagentStatus = "running"
		}
	}
	t.index[b.ID] = len(t.entries)
	t.entries = append(t.entries, b)
	return b
}

func isTrimmableContentKind(k model.TurnBlockKind) bool {
	return k != model.BlockText &&
		k != model.BlockThinking &&
		k != model.BlockUserInput &&
		k != model.BlockQuestion &&
		k != model.TurnBlockSecretRequest &&
		k != model.TurnBlockHTMLPreview &&
		k != model.BlockCompaction &&
		k != model.BlockModelSwitch &&
		k != model.BlockImage &&
		k != model.BlockArtifact &&
		k != model.BlockQuote
}

// Snapshot returns a compact view of the entries recorded so far, for a client that joins mid-turn.
// Completed tool/terminal blocks are trimmed to stored bounds and completed thinking blocks keep a
// short tail, while live running blocks keep up to an 8KB tail so reconnect snapshots stay compact.
func (t *TurnTimeline) Snapshot() []model.TurnBlock {
	out := make([]model.TurnBlock, len(t.entries))
	for i, b := range t.entries {
		if i == t.openIdx {
			b.Content = t.openBuf.String()
		}
		running := b.Status == "running"
		switch b.Kind {
		case model.BlockThinking:
			if running {
				b.Content = tailChars(b.Content, snapshotRunningTailChars)
			} else {
				b.Content = tailChars(b.Content, snapshotCompletedThinkChars)
			}
		case model.BlockText:
			// Preserve streamed assistant prose intact on reconnect.
		default:
			if running {
				b.Stdout = tailChars(b.Stdout, snapshotRunningTailChars)
				b.Stderr = tailChars(b.Stderr, snapshotRunningTailChars)
				if isTrimmableContentKind(b.Kind) {
					b.Content = tailChars(b.Content, snapshotRunningTailChars)
				}
			} else {
				b.Stdout = tailChars(b.Stdout, storedOutputTailChars)
				b.Stderr = tailChars(b.Stderr, storedOutputTailChars)
				if isTrimmableContentKind(b.Kind) {
					b.Content = tailChars(b.Content, storedContentTailChars)
				}
			}
			if b.Kind == model.BlockTerminal && (b.Stdout != "" || b.Stderr != "") {
				b.Content = ""
			}
			b.Command = headChars(b.Command, storedCommandMaxChars)
			b.Diff = headChars(b.Diff, storedDiffMaxChars)
		}
		out[i] = b
	}
	return out
}

// LinkSubagent attaches a newly created subagent thread ID, model, and reasoning effort to the matching
// agent tool block in the timeline, returning the updated block when a match is found.
func (t *TurnTimeline) LinkSubagent(parentToolCallID, role, subagentThreadID, modelID string, effort model.ReasoningEffort) (model.TurnBlock, bool) {
	if subagentThreadID == "" {
		return model.TurnBlock{}, false
	}
	matchIdx := -1
	if parentToolCallID != "" {
		for i := len(t.entries) - 1; i >= 0; i-- {
			if t.entries[i].ToolCallID == parentToolCallID {
				matchIdx = i
				break
			}
		}
	}
	if matchIdx < 0 {
		trimmedRole := strings.TrimSpace(role)
		// First try an unlinked running agent block whose role or title matches.
		if trimmedRole != "" {
			for i := len(t.entries) - 1; i >= 0; i-- {
				b := t.entries[i]
				if b.ToolKind != model.ToolKindAgent || b.SubagentThreadID != "" {
					continue
				}
				if b.Status != "running" && b.SubagentStatus != "running" {
					continue
				}
				if strings.EqualFold(strings.TrimSpace(b.SubagentRole), trimmedRole) ||
					strings.Contains(strings.ToLower(b.Title), strings.ToLower(trimmedRole)) {
					matchIdx = i
					break
				}
			}
		}
		// Fall back to the most recent unlinked running agent block (e.g. morph-worker run_worker).
		if matchIdx < 0 {
			for i := len(t.entries) - 1; i >= 0; i-- {
				b := t.entries[i]
				if b.ToolKind != model.ToolKindAgent || b.SubagentThreadID != "" {
					continue
				}
				if b.Status == "running" || b.SubagentStatus == "running" {
					matchIdx = i
					break
				}
			}
		}
	}
	if matchIdx < 0 {
		return model.TurnBlock{}, false
	}
	b := t.entries[matchIdx]
	b.SubagentThreadID = subagentThreadID
	if modelID != "" {
		b.SubagentModel = modelID
	}
	if effort.Valid() {
		b.SubagentEffort = effort
	}
	if role != "" && b.SubagentRole == "" {
		b.SubagentRole = role
	}
	t.entries[matchIdx] = b
	return b, true
}

// Finish splits the turn into its answer and its work log. The answer is the last text the model wrote;
// adapters that never stream text fall back to responseText. Steps still running are closed, and tool
// output is cut to its tail before the log is stored.
func (t *TurnTimeline) Finish(responseText string) (string, []model.TurnBlock) {
	t.flushOpen()
	answer := strings.TrimSpace(responseText)
	answerPos := -1
	for i := len(t.entries) - 1; i >= t.seededCount; i-- {
		if t.entries[i].Kind == model.BlockText && strings.TrimSpace(t.entries[i].Content) != "" {
			answerPos = i
			answer = strings.TrimSpace(t.entries[i].Content)
			break
		}
	}
	return answer, t.closedSteps(answerPos)
}

// WorkLog returns every entry closed and trimmed, for a turn that was stopped or failed before answering.
func (t *TurnTimeline) WorkLog() []model.TurnBlock {
	t.flushOpen()
	return t.closedSteps(-1)
}

func (t *TurnTimeline) closedSteps(skip int) []model.TurnBlock {
	steps := make([]model.TurnBlock, 0, len(t.entries))
	var prevMeta bashStatusStepMeta
	for i, raw := range t.entries {
		if i == skip {
			continue
		}
		// Raw chain-of-thought streams live for mid-turn status, but is omitted from stored blocks
		// so message storage and payloads stay compact and thinking never re-enters later context.
		if raw.Kind == model.BlockThinking {
			continue
		}
		b := raw
		if b.Kind == model.BlockText {
			b.Content = strings.TrimSpace(b.Content)
			if b.Content == "" {
				continue
			}
		} else if isTrimmableContentKind(b.Kind) {
			b.Content = tailChars(b.Content, storedContentTailChars)
		}
		if b.Kind != model.BlockLocalApproval && (b.Status == "running" || b.Status == "pending" || b.Status == "") {
			b.Status = "ok"
		}
		b.Stdout = tailChars(b.Stdout, storedOutputTailChars)
		b.Stderr = tailChars(b.Stderr, storedOutputTailChars)
		if b.Kind == model.BlockTerminal && (b.Stdout != "" || b.Stderr != "") {
			b.Content = ""
		}
		b.Command = headChars(b.Command, storedCommandMaxChars)
		b.Diff = headChars(b.Diff, storedDiffMaxChars)
		if len(b.ToolPreview) > 0 {
			b.ToolPreview = boundToolPreview(b.ToolPreview)
		}

		// Coalesce consecutive non-error bash_status polls targeting the same job_id when earlier
		// polls are intermediate/running polls, preserving the final block's output and poll count.
		curMeta := classifyBashStatusStep(raw)
		if curMeta.isBashStatus &&
			prevMeta.isBashStatus &&
			len(steps) > 0 &&
			curMeta.jobID != "" &&
			curMeta.jobID == prevMeta.jobID &&
			prevMeta.intermediate &&
			raw.Status != "error" {
			prev := steps[len(steps)-1]
			if b.Content == "" && b.Stdout == "" && b.Stderr == "" {
				b.Content = prev.Content
				b.Stdout = prev.Stdout
				b.Stderr = prev.Stderr
			}
			totalPolls := prevMeta.pollCount + curMeta.pollCount
			b.Title = formatCoalescedBashStatusTitle(b.Title, curMeta.jobID, totalPolls)
			steps[len(steps)-1] = b
			curMeta.pollCount = totalPolls
			prevMeta = curMeta
			continue
		}

		steps = append(steps, b)
		prevMeta = curMeta
	}
	return steps
}

type bashStatusStepMeta struct {
	isBashStatus bool
	jobID        string
	intermediate bool
	pollCount    int
}

func isBashStatusBlock(b model.TurnBlock) bool {
	if b.Kind != model.BlockToolCall && b.Kind != model.BlockTerminal {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(b.ToolName), "bash_status")
}

func classifyBashStatusStep(raw model.TurnBlock) bashStatusStepMeta {
	if !isBashStatusBlock(raw) {
		return bashStatusStepMeta{}
	}
	_, pollCount := splitPollCountSuffix(raw.Title)
	return bashStatusStepMeta{
		isBashStatus: true,
		jobID:        extractBashStatusJobID(raw),
		intermediate: isIntermediateBashStatusPoll(raw),
		pollCount:    pollCount,
	}
}

func isIntermediateBashStatusPoll(raw model.TurnBlock) bool {
	if raw.Status == "error" || raw.ExitCode != nil {
		return false
	}
	if raw.Status == "running" || raw.Status == "pending" {
		return true
	}
	trimmed := strings.TrimSpace(raw.Content)
	if trimmed == "" {
		return false
	}
	if trimmed == "(no new output since last poll)" {
		return true
	}
	sections := splitBashStatusSections(trimmed)
	if len(sections) == 0 {
		return false
	}
	for _, sec := range sections {
		firstLine, _, _ := strings.Cut(sec, "\n")
		low := strings.ToLower(strings.TrimSpace(firstLine))
		if !strings.Contains(low, "running") || strings.Contains(low, "exited") {
			return false
		}
	}
	return true
}

func extractBashStatusJobID(b model.TurnBlock) string {
	if ids := bashStatusJobIDsFromContent(b.Content); len(ids) > 0 {
		return strings.Join(ids, ",")
	}
	if id := extractJobIDFromTitle(b.Title); id != "" {
		return id
	}
	if id := extractJobIDFromCommand(b.Command); id != "" {
		return id
	}
	if id := extractJobIDKeyValue(b.Content); id != "" {
		return id
	}
	if firstLine, _, _ := strings.Cut(strings.TrimSpace(b.Content), "\n"); firstLine != "" {
		if id := extractBgToken(firstLine); id != "" {
			return id
		}
	}
	return ""
}

// splitBashStatusSections splits multi-job bash_status output on "\n\n---\n\n" only when the
// following section starts with a "Job <id>:" header so "---" inside command output does not split.
func splitBashStatusSections(trimmed string) []string {
	if trimmed == "" {
		return nil
	}
	const sep = "\n\n---\n\n"
	parts := strings.Split(trimmed, sep)
	if len(parts) == 1 {
		return parts
	}
	out := []string{parts[0]}
	for _, p := range parts[1:] {
		pTrim := strings.TrimSpace(p)
		firstLine, _, _ := strings.Cut(pTrim, "\n")
		if parseJobHeaderID(firstLine) != "" {
			out = append(out, pTrim)
		} else {
			out[len(out)-1] += sep + p
		}
	}
	return out
}

func bashStatusJobIDsFromContent(content string) []string {
	trimmed := strings.TrimSpace(content)
	if trimmed == "" {
		return nil
	}
	var ids []string
	seen := make(map[string]bool)
	for _, sec := range splitBashStatusSections(trimmed) {
		firstLine, _, _ := strings.Cut(sec, "\n")
		if id := parseJobHeaderID(firstLine); id != "" && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	return ids
}

func parseJobHeaderID(line string) string {
	s := strings.TrimSpace(line)
	if len(s) < 5 || !strings.EqualFold(s[:4], "job ") {
		return ""
	}
	rest := strings.TrimSpace(s[4:])
	colon := strings.IndexByte(rest, ':')
	if colon <= 0 {
		return ""
	}
	id := strings.TrimSpace(rest[:colon])
	if id == "" || strings.ContainsAny(id, " \t\r\n") {
		return ""
	}
	return id
}

func extractJobIDFromTitle(title string) string {
	clean, _ := splitPollCountSuffix(strings.TrimSpace(title))
	if clean == "" {
		return ""
	}
	low := strings.ToLower(clean)
	if strings.HasPrefix(low, "check job ") {
		rest := strings.TrimSpace(clean[len("check job "):])
		if tok := firstJobToken(rest); tok != "" {
			return tok
		}
	}
	if id := extractJobIDKeyValue(clean); id != "" {
		return id
	}
	return extractBgToken(clean)
}

func extractJobIDFromCommand(cmd string) string {
	trimmed := strings.TrimSpace(cmd)
	if trimmed == "" {
		return ""
	}
	if strings.HasPrefix(trimmed, "{") {
		var args struct {
			JobID  string   `json:"job_id"`
			JobIDs []string `json:"job_ids"`
		}
		if json.Unmarshal([]byte(trimmed), &args) == nil {
			var ids []string
			seen := make(map[string]bool)
			for _, raw := range args.JobIDs {
				id := strings.TrimSpace(raw)
				if id != "" && !seen[id] {
					seen[id] = true
					ids = append(ids, id)
				}
			}
			if id := strings.TrimSpace(args.JobID); id != "" && !seen[id] {
				ids = append(ids, id)
			}
			if len(ids) > 0 {
				return strings.Join(ids, ",")
			}
		}
	}
	if id := extractJobIDKeyValue(trimmed); id != "" {
		return id
	}
	if tok := extractBgToken(trimmed); tok != "" {
		return tok
	}
	if !strings.ContainsAny(trimmed, " \t\r\n") && firstJobToken(trimmed) == trimmed {
		return trimmed
	}
	return ""
}

func extractJobIDKeyValue(s string) string {
	low := strings.ToLower(s)
	for _, key := range []string{"job_id", "jobid"} {
		idx := 0
		for {
			pos := strings.Index(low[idx:], key)
			if pos < 0 {
				break
			}
			after := idx + pos + len(key)
			i := after
			for i < len(s) && (s[i] == '"' || s[i] == '\'' || s[i] == ' ' || s[i] == '\t') {
				i++
			}
			if i < len(s) && (s[i] == '=' || s[i] == ':') {
				i++
				for i < len(s) && (s[i] == ' ' || s[i] == '\t' || s[i] == '"' || s[i] == '\'') {
					i++
				}
				if tok := firstJobToken(s[i:]); tok != "" {
					return tok
				}
			}
			idx = after
		}
	}
	return ""
}

func isJobIDChar(c byte) bool {
	return (c >= 'a' && c <= 'z') ||
		(c >= 'A' && c <= 'Z') ||
		(c >= '0' && c <= '9') ||
		c == '-' || c == '_' || c == '.'
}

func firstJobToken(s string) string {
	s = strings.TrimLeft(s, " \t\"'`")
	end := 0
	for end < len(s) && isJobIDChar(s[end]) {
		end++
	}
	return strings.TrimRight(s[:end], ".")
}

func extractBgToken(s string) string {
	low := strings.ToLower(s)
	idx := 0
	for {
		pos := strings.Index(low[idx:], "bg-")
		if pos < 0 {
			return ""
		}
		start := idx + pos
		if start == 0 || !isJobIDChar(s[start-1]) {
			end := start + 3
			for end < len(s) && isJobIDChar(s[end]) {
				end++
			}
			tok := strings.TrimRight(s[start:end], ".")
			if len(tok) > 3 {
				return tok
			}
		}
		idx = start + 3
	}
}

func splitPollCountSuffix(title string) (string, int) {
	trimmed := strings.TrimSpace(title)
	const prefix = " (polled "
	const suffix = " times)"
	if !strings.HasSuffix(trimmed, suffix) {
		return trimmed, 1
	}
	openIdx := strings.LastIndex(trimmed, prefix)
	if openIdx < 0 {
		return trimmed, 1
	}
	numStr := trimmed[openIdx+len(prefix) : len(trimmed)-len(suffix)]
	n, err := strconv.Atoi(numStr)
	if err != nil || n < 2 {
		return trimmed, 1
	}
	return strings.TrimSpace(trimmed[:openIdx]), n
}

func formatCoalescedBashStatusTitle(title, jobID string, count int) string {
	if count <= 1 {
		return title
	}
	base, _ := splitPollCountSuffix(title)
	if base == "" {
		if jobID != "" && !strings.Contains(jobID, ",") {
			base = "Check job " + jobID
		} else {
			base = "Check background job"
		}
	}
	return fmt.Sprintf("%s (polled %d times)", base, count)
}

func headChars(s string, max int) string {
	if len(s) <= max {
		return s
	}
	n := max
	// Back up off any UTF-8 continuation bytes so we end on a complete character boundary.
	for n > 0 && s[n]&0xC0 == 0x80 {
		n--
	}
	return s[:n]
}

func tailChars(s string, max int) string {
	if len(s) <= max {
		return s
	}
	cut := s[len(s)-max:]
	// Start on a whole UTF-8 character.
	for len(cut) > 0 && cut[0]&0xC0 == 0x80 {
		cut = cut[1:]
	}
	return cut
}
