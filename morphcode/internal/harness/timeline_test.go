package harness

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func applyAll(t *testing.T, tl *TurnTimeline, events ...model.StreamEvent) []model.StreamEvent {
	t.Helper()
	var sent []model.StreamEvent
	for _, ev := range events {
		ev := ev
		if tl.Apply(&ev) {
			sent = append(sent, ev)
		}
	}
	return sent
}

func TestTurnTimelineKeepsNotesAndStepsInOrderAndSplitsAnswer(t *testing.T) {
	tl := NewTurnTimeline()
	exit := 0
	sent := applyAll(t, tl,
		model.StreamEvent{Type: "thinking", Delta: "**Reading the repo**\n\nLooking around."},
		model.StreamEvent{Type: "delta", Delta: "I'll check the "},
		model.StreamEvent{Type: "delta", Delta: "tests first."},
		model.StreamEvent{Type: "terminal", Block: &model.TurnBlock{ID: "blk-1", Kind: model.BlockTerminal, Command: "go test ./...", Status: "running"}},
		model.StreamEvent{Type: "delta", Delta: "Tests are running."},
		model.StreamEvent{Type: "terminal", Block: &model.TurnBlock{ID: "blk-1", Kind: model.BlockTerminal, Command: "go test ./...", Stdout: strings.Repeat("x", 5000) + "PASS", ExitCode: &exit, Status: "ok"}},
		model.StreamEvent{Type: "tool_call", Block: &model.TurnBlock{ID: "blk-edit", Kind: model.BlockToolCall, ToolName: "fileChange", Title: "Edited app.go", FilePath: "app.go", Status: "running"}},
		model.StreamEvent{Type: "delta", Delta: "All tests pass."},
	)

	// Text deltas carry the segment they extend; the note after a step starts a new segment.
	if sent[0].Type != "thinking" || sent[0].Block == nil || sent[0].Block.Kind != model.BlockThinking {
		t.Fatalf("expected thinking streamed live during the turn, got %+v", sent[0])
	}
	if sent[1].Block == nil || sent[1].Block.ID != sent[2].Block.ID || sent[1].Block.Kind != model.BlockText {
		t.Fatalf("expected both opening deltas in one text segment, got %+v %+v", sent[1].Block, sent[2].Block)
	}
	if sent[4].Block == nil || sent[4].Block.ID == sent[1].Block.ID {
		t.Fatalf("expected a new segment after the command, got %+v", sent[4].Block)
	}

	// While running, Snapshot keeps thinking for mid-turn status, but Finish omits raw thinking from persisted blocks.
	snap := tl.Snapshot()
	if len(snap) == 0 || snap[0].Kind != model.BlockThinking {
		t.Fatalf("expected live snapshot to keep thinking while running, got %+v", snap)
	}

	answer, steps := tl.Finish("fallback ignored")
	if answer != "All tests pass." {
		t.Fatalf("expected the last note as the answer, got %q", answer)
	}
	kinds := make([]string, 0, len(steps))
	for _, s := range steps {
		kinds = append(kinds, string(s.Kind))
	}
	if got := strings.Join(kinds, ","); got != "text,terminal,text,tool_call" {
		t.Fatalf("unexpected step order (raw thinking must be omitted from stored blocks): %s", got)
	}
	if steps[0].Content != "I'll check the tests first." {
		t.Fatalf("unexpected first note %q", steps[0].Content)
	}
	term := steps[1]
	if term.Status != "ok" || len(term.Stdout) > 2000 || !strings.HasSuffix(term.Stdout, "PASS") {
		t.Fatalf("expected a closed step keeping only the output tail, got status=%s len=%d", term.Status, len(term.Stdout))
	}
	if steps[3].Status != "ok" {
		t.Fatalf("expected the edit closed when the turn ends, got %q", steps[3].Status)
	}
}

func TestTurnTimelineRecordsCompactionAndOmitsRawThinkingOnWorkLog(t *testing.T) {
	tl := NewTurnTimeline()
	meta := &model.CompactionMeta{Trigger: "auto", Native: true, PreTokens: 182_000, PostTokens: 31_000}
	applyAll(t, tl,
		model.StreamEvent{Type: "thinking", Delta: strings.Repeat("reasoning ", 500)},
		model.StreamEvent{Type: "compaction", Block: &model.TurnBlock{ID: "blk-cmp-1", Kind: model.BlockCompaction, Title: "컨텍스트 압축 중", Status: "running", Compaction: &model.CompactionMeta{Trigger: "auto", Native: true}}},
		model.StreamEvent{Type: "compaction", Block: &model.TurnBlock{ID: "blk-cmp-1", Kind: model.BlockCompaction, Title: "컨텍스트 압축됨", Status: "ok", Compaction: meta}},
		model.StreamEvent{Type: "delta", Delta: "Continuing after compaction."},
	)

	answer, steps := tl.Finish("")
	if answer != "Continuing after compaction." {
		t.Fatalf("expected post-compaction answer, got %q", answer)
	}
	if len(steps) != 1 || steps[0].Kind != model.BlockCompaction || steps[0].Compaction == nil || steps[0].Compaction.PreTokens != 182_000 {
		t.Fatalf("expected compaction boundary preserved and thinking dropped, got %+v", steps)
	}
	for _, b := range tl.WorkLog() {
		if b.Kind == model.BlockThinking {
			t.Fatalf("WorkLog must also omit raw thinking blocks, got %+v", b)
		}
	}
}

func TestTurnTimelineFallsBackToResponseTextAndClosesRunningSteps(t *testing.T) {
	tl := NewTurnTimeline()
	applyAll(t, tl,
		model.StreamEvent{Type: "tool_call", Block: &model.TurnBlock{ID: "blk-read", Kind: model.BlockToolCall, ToolName: "Read", Status: "running"}},
		model.StreamEvent{Type: "approval_required", Block: &model.TurnBlock{ID: "blk-apr-1", Kind: model.BlockLocalApproval, Status: "pending"}},
		model.StreamEvent{Type: "approval_decided", Block: &model.TurnBlock{ID: "blk-apr-1", Kind: model.BlockLocalApproval, Status: "allow_once"}},
	)
	answer, steps := tl.Finish("  done without streaming  ")
	if answer != "done without streaming" {
		t.Fatalf("expected the adapter's response text, got %q", answer)
	}
	if len(steps) != 2 || steps[0].Status != "ok" || steps[1].Status != "allow_once" {
		t.Fatalf("expected the read closed and the approval decision kept, got %+v", steps)
	}
}

func TestTurnTimelineTextEndSeparatesConsecutiveMessages(t *testing.T) {
	tl := NewTurnTimeline()
	sent := applyAll(t, tl,
		model.StreamEvent{Type: "delta", Delta: "Plan noted."},
		model.StreamEvent{Type: "text_end"},
		model.StreamEvent{Type: "delta", Delta: "Final answer."},
	)
	if len(sent) != 2 {
		t.Fatalf("text_end is internal and must not be sent, got %d events", len(sent))
	}
	answer, steps := tl.Finish("")
	if answer != "Final answer." || len(steps) != 1 || steps[0].Content != "Plan noted." {
		t.Fatalf("expected two separate messages, got answer=%q steps=%+v", answer, steps)
	}
	snap := tl.Snapshot()
	if len(snap) != 2 {
		t.Fatalf("snapshot must keep every entry recorded so far, got %d", len(snap))
	}
}

func TestTurnTimelineStepUpdateEndsTheNoteWrittenWhileItRan(t *testing.T) {
	// agy reports a command it started earlier as finished in place, without a text_end between messages.
	tl := NewTurnTimeline()
	exit := 0
	sent := applyAll(t, tl,
		model.StreamEvent{Type: "terminal", Block: &model.TurnBlock{ID: "blk-build", Kind: model.BlockTerminal, Command: "npm run build", Status: "running"}},
		model.StreamEvent{Type: "delta", Delta: "빌드가 끝나기를 기다리고 있습니다."},
		model.StreamEvent{Type: "terminal", Block: &model.TurnBlock{ID: "blk-build", Kind: model.BlockTerminal, Command: "npm run build", ExitCode: &exit, Status: "ok"}},
		model.StreamEvent{Type: "delta", Delta: "빌드가 성공했습니다."},
	)
	if sent[1].Block == nil || sent[3].Block == nil || sent[1].Block.ID == sent[3].Block.ID {
		t.Fatalf("expected the text after the update in a new segment, got %+v %+v", sent[1].Block, sent[3].Block)
	}

	answer, steps := tl.Finish("")
	if answer != "빌드가 성공했습니다." {
		t.Fatalf("expected only the text written after the command finished, got %q", answer)
	}
	if len(steps) != 2 || steps[0].Kind != model.BlockTerminal || steps[0].Status != "ok" || steps[1].Content != "빌드가 끝나기를 기다리고 있습니다." {
		t.Fatalf("expected the finished command and the waiting note in the work log, got %+v", steps)
	}
}

func TestTurnTimelineKeepsASteeredMessageWholeBetweenNotes(t *testing.T) {
	tl := NewTurnTimeline()
	apply := func(ev model.StreamEvent) { tl.Apply(&ev) }
	long := strings.Repeat("긴 지시 ", 400)
	apply(model.StreamEvent{Type: "delta", Delta: "Reading the code."})
	apply(model.StreamEvent{Type: "user_input", Block: &model.TurnBlock{ID: "usr-1", Kind: model.BlockUserInput, Content: long, Status: "ok"}})
	apply(model.StreamEvent{Type: "delta", Delta: "Switching to pnpm."})

	answer, steps := tl.Finish("")
	if answer != "Switching to pnpm." {
		t.Fatalf("the text after the steered message is the answer, got %q", answer)
	}
	if len(steps) != 2 || steps[0].Content != "Reading the code." || steps[1].Kind != model.BlockUserInput {
		t.Fatalf("expected the note and the steered message in order, got %+v", steps)
	}
	if steps[1].Content != long {
		t.Fatalf("a steered message must be stored whole, got %d of %d bytes", len(steps[1].Content), len(long))
	}
}

func TestCodexReasoningSummaryPartAddedSeparatesHeadings(t *testing.T) {
	adapter := &CodexAppServerAdapter{}
	tl := NewTurnTimeline()
	w := &warmCodexWorker{
		turns: map[string]*codexTurnState{
			"codex-th-1": {
				morphThreadID: "morph-th-1",
				codexThreadID: "codex-th-1",
				toolBlocks:    make(map[string]*model.TurnBlock),
				itemDiffs:     make(map[string]string),
				emit: func(ev model.StreamEvent) {
					tl.Apply(&ev)
				},
			},
		},
	}

	adapter.handleCodexNotification(w, "item/reasoning/summaryPartAdded", json.RawMessage(`{"threadId":"codex-th-1","summaryIndex":0}`))
	adapter.handleCodexNotification(w, "item/reasoning/summaryTextDelta", json.RawMessage(`{"threadId":"codex-th-1","delta":"**Checking files**\n\nLooking around."}`))
	adapter.handleCodexNotification(w, "item/reasoning/summaryPartAdded", json.RawMessage(`{"threadId":"codex-th-1","summaryIndex":1}`))
	adapter.handleCodexNotification(w, "item/reasoning/summaryTextDelta", json.RawMessage(`{"threadId":"codex-th-1","delta":"**Running tests**\n\nExecuting swift test."}`))

	snap := tl.Snapshot()
	if len(snap) != 1 || snap[0].Kind != model.BlockThinking {
		t.Fatalf("expected 1 thinking block, got %+v", snap)
	}
	want := "**Checking files**\n\nLooking around.\n\n**Running tests**\n\nExecuting swift test."
	if snap[0].Content != want {
		t.Fatalf("expected separated reasoning parts %q, got %q", want, snap[0].Content)
	}
}

func TestTurnTimelineSeedMergesAcrossRestartAndSurvivesTurnReset(t *testing.T) {
	tl := NewTurnTimeline()
	tl.Seed([]model.TurnBlock{
		{ID: "seg-1", Kind: model.BlockText, Content: "Checking files before restart.", Status: "running"},
		{ID: "blk-1", Kind: model.BlockToolCall, ToolName: "Read", Title: "Read app.go", Status: "ok"},
	})

	// A non-streaming resumed turn must not pick the pre-restart note as its final answer.
	answer, steps := tl.Finish("Finished after restart.")
	if answer != "Finished after restart." {
		t.Fatalf("expected post-restart responseText as answer, got %q", answer)
	}
	if len(steps) != 2 || steps[0].Content != "Checking files before restart." || steps[0].Status != "ok" {
		t.Fatalf("expected seeded work preserved in steps, got %+v", steps)
	}

	// New deltas must get fresh segment IDs and survive a turn_reset (account retry) without losing seeded blocks.
	sent := applyAll(t, tl,
		model.StreamEvent{Type: "delta", Delta: "Attempt 1 partial."},
		model.StreamEvent{Type: "turn_reset"},
		model.StreamEvent{Type: "tool_call", Block: &model.TurnBlock{ID: "blk-2", Kind: model.BlockToolCall, ToolName: "Edit", Title: "Edit app.go", Status: "ok"}},
		model.StreamEvent{Type: "delta", Delta: "All done now."},
	)
	if len(sent) < 3 || sent[0].Block == nil || sent[0].Block.ID == "seg-1" {
		t.Fatalf("expected new text delta after seed to allocate a fresh segment id, got %+v", sent)
	}
	answer, steps = tl.Finish("")
	if answer != "All done now." {
		t.Fatalf("expected post-reset streamed answer, got %q", answer)
	}
	if len(steps) != 3 || steps[0].ID != "seg-1" || steps[1].ID != "blk-1" || steps[2].ID != "blk-2" {
		t.Fatalf("expected seeded blocks plus post-reset step, got %+v", steps)
	}
}

func TestTurnTimelinePreservePrefixSurvivesPostSwitchTurnReset(t *testing.T) {
	tl := NewTurnTimeline()
	applyAll(t, tl,
		model.StreamEvent{Type: "delta", Delta: "DeepSeek partial work."},
		model.StreamEvent{Type: "tool_call", Block: &model.TurnBlock{ID: "blk-1", Kind: model.BlockToolCall, ToolName: "Read", Title: "Read main.go", Status: "ok"}},
		model.StreamEvent{Type: "model_switch", Block: &model.TurnBlock{
			ID:          "switch-1",
			Kind:        model.BlockModelSwitch,
			Status:      "ok",
			ModelSwitch: &model.ModelSwitchMeta{FromModel: "deepseek-reasoner", ToModel: "agy/gemini-4-neon-medium"},
		}},
	)
	tl.PreservePrefix()

	applyAll(t, tl,
		model.StreamEvent{Type: "delta", Delta: "Failed first account attempt."},
		model.StreamEvent{Type: "turn_reset"},
		model.StreamEvent{Type: "delta", Delta: "Neon final answer."},
	)

	answer, steps := tl.Finish("")
	if answer != "Neon final answer." {
		t.Fatalf("expected switched model answer, got %q", answer)
	}
	if len(steps) != 3 || steps[0].Content != "DeepSeek partial work." || steps[1].ID != "blk-1" || steps[2].Kind != model.BlockModelSwitch {
		t.Fatalf("expected pre-switch work and model_switch preserved after turn_reset, got %+v", steps)
	}
}
