package harness

import (
	"fmt"
	"strconv"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Stored steps keep only the tail of their output, the part people read when they open a step.
const (
	storedOutputTailChars  = 2000
	storedContentTailChars = 1000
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
}

func NewTurnTimeline() *TurnTimeline {
	return &TurnTimeline{index: make(map[string]int)}
}

// Seed pre-populates the timeline with work recorded before a daemon restart so the resumed turn continues
// the same work log seamlessly. Any open text/thinking segments are closed and segment IDs advance past
// seeded seg-N IDs so new deltas never collide.
func (t *TurnTimeline) Seed(blocks []model.TurnBlock) {
	if len(blocks) == 0 {
		return
	}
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

// Apply records ev and names the segment a text or reasoning delta extends in ev.Block, so clients can
// rebuild the same timeline. It reports whether the event should be sent to clients.
func (t *TurnTimeline) Apply(ev *model.StreamEvent) bool {
	switch ev.Type {
	case "turn_reset":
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
			t.segments++
			t.upsert(model.TurnBlock{ID: fmt.Sprintf("seg-%d", t.segments), Kind: kind, Status: "running"})
			last = len(t.entries) - 1
		}
		t.entries[last].Content += ev.Delta
		ev.Block = &model.TurnBlock{ID: t.entries[last].ID, Kind: kind}
	case "text_end":
		// An adapter finished one message; the next text starts a new segment.
		if last := len(t.entries) - 1; last >= 0 && t.entries[last].Kind == model.BlockText {
			t.entries[last].Status = "ok"
		}
		return false
	case "tool_call", "terminal", "approval_required", "approval_decided", "question_required", "question_answered", "user_input", "html_preview", "compaction":
		if ev.Block != nil {
			if last := len(t.entries) - 1; last >= 0 && t.entries[last].Status == "running" &&
				(t.entries[last].Kind == model.BlockText || t.entries[last].Kind == model.BlockThinking) {
				t.entries[last].Status = "ok"
			}
			t.upsert(*ev.Block)
		}
	}
	return true
}

func (t *TurnTimeline) upsert(b model.TurnBlock) {
	if pos, ok := t.index[b.ID]; ok {
		t.entries[pos] = b
		return
	}
	t.index[b.ID] = len(t.entries)
	t.entries = append(t.entries, b)
}

// Snapshot returns the entries recorded so far, for a client that joins mid-turn.
func (t *TurnTimeline) Snapshot() []model.TurnBlock {
	out := make([]model.TurnBlock, len(t.entries))
	copy(out, t.entries)
	return out
}

// Finish splits the turn into its answer and its work log. The answer is the last text the model wrote;
// adapters that never stream text fall back to responseText. Steps still running are closed, and tool
// output is cut to its tail before the log is stored.
func (t *TurnTimeline) Finish(responseText string) (string, []model.TurnBlock) {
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
	return t.closedSteps(-1)
}

func (t *TurnTimeline) closedSteps(skip int) []model.TurnBlock {
	steps := make([]model.TurnBlock, 0, len(t.entries))
	for i, b := range t.entries {
		if i == skip {
			continue
		}
		// Raw chain-of-thought streams live for mid-turn status, but is omitted from stored blocks
		// so message storage and payloads stay compact and thinking never re-enters later context.
		if b.Kind == model.BlockThinking {
			continue
		}
		if b.Kind == model.BlockText {
			b.Content = strings.TrimSpace(b.Content)
			if b.Content == "" {
				continue
			}
		} else if b.Kind != model.BlockUserInput && b.Kind != model.BlockQuestion && b.Kind != model.TurnBlockSecretRequest && b.Kind != model.TurnBlockHTMLPreview && b.Kind != model.BlockCompaction {
			b.Content = tailChars(b.Content, storedContentTailChars)
		}
		if b.Kind != model.BlockLocalApproval && (b.Status == "running" || b.Status == "pending" || b.Status == "") {
			b.Status = "ok"
		}
		b.Stdout = tailChars(b.Stdout, storedOutputTailChars)
		b.Stderr = tailChars(b.Stderr, storedOutputTailChars)
		steps = append(steps, b)
	}
	return steps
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
