package model

import (
	"encoding/json"
	"strings"
	"testing"
)

// An effort a model lacks runs at the nearest level above it, so a turn never reasons less than picked, or at the
// model's highest level when none is above it.
func TestNearestEffortIsTheLevelOrTheNearestAboveIt(t *testing.T) {
	deepSeek := []ReasoningEffort{EffortLow, EffortHigh, EffortMax}
	neon := []ReasoningEffort{EffortMedium, EffortHigh, EffortXHigh}
	cases := []struct {
		effort ReasoningEffort
		levels []ReasoningEffort
		want   ReasoningEffort
	}{
		{EffortLow, deepSeek, EffortLow},
		{EffortMedium, deepSeek, EffortHigh},
		{EffortXHigh, deepSeek, EffortMax},
		{EffortLow, neon, EffortMedium},
		{EffortMax, neon, EffortXHigh},
		// A model that takes no effort, and an effort Morph Code does not offer, leave the effort as it is.
		{EffortMax, nil, EffortMax},
		{"ultra", deepSeek, "ultra"},
	}
	for _, c := range cases {
		if got := c.effort.Nearest(c.levels); got != c.want {
			t.Errorf("%q among %v: want %q, got %q", c.effort, c.levels, c.want, got)
		}
	}
}

func TestScheduleEffectiveReviewOnRun(t *testing.T) {
	yes, no := true, false
	cases := []struct {
		name string
		sc   Schedule
		want bool
	}{
		{"daily default on", Schedule{RRule: "FREQ=DAILY;BYHOUR=9"}, true},
		{"one-shot default on", Schedule{OneShot: true}, true},
		{"snooze wakeup default on", Schedule{Purpose: SchedulePurposeSnoozeWakeup}, true},
		{"15m minutely default on", Schedule{RRule: "FREQ=MINUTELY;INTERVAL=15"}, true},
		{"5m minutely loop default off", Schedule{RRule: "FREQ=MINUTELY;INTERVAL=5"}, false},
		{"1m minutely implicit interval default off", Schedule{RRule: "FREQ=MINUTELY"}, false},
		{"explicit override true on 5m loop", Schedule{RRule: "FREQ=MINUTELY;INTERVAL=5", ReviewOnRun: &yes}, true},
		{"explicit override false on daily", Schedule{RRule: "FREQ=DAILY;BYHOUR=9", ReviewOnRun: &no}, false},
	}
	for _, c := range cases {
		if got := c.sc.EffectiveReviewOnRun(); got != c.want {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}

func TestAccessModeNormalized(t *testing.T) {
	cases := []struct {
		in   AccessMode
		want AccessMode
	}{
		{"", AccessDefaultPermissions},
		{AccessDefaultPermissions, AccessDefaultPermissions},
		{"default", AccessDefaultPermissions},
		{AccessFullAccess, AccessFullAccess},
		{"full", AccessFullAccess},
		{"FULL", AccessFullAccess},
		{"full-access", AccessFullAccess},
		{AccessPlan, AccessPlan},
		{"PLAN", AccessPlan},
		{"unexpected", AccessDefaultPermissions},
	}
	for _, c := range cases {
		if got := c.in.Normalized(); got != c.want {
			t.Errorf("AccessMode(%q).Normalized() = %q, want %q", c.in, got, c.want)
		}
	}
}

func TestTurnBlockToolPreviewJSON(t *testing.T) {
	blk := TurnBlock{
		ID:       "blk-1",
		Kind:     BlockToolCall,
		ToolName: "mcp__morph-plugins__space_search",
		Status:   "ok",
		ToolPreview: []ToolPreviewItem{
			{Title: "Strategy", URL: "morph://space/Core/Strategy.md", Text: "Org strategy"},
			{Title: "Only Title"},
		},
	}
	raw, err := json.Marshal(blk)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if !strings.Contains(string(raw), `"toolPreview":[`) {
		t.Fatalf("expected toolPreview JSON field, got %s", raw)
	}
	var decoded TurnBlock
	if err := json.Unmarshal(raw, &decoded); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if len(decoded.ToolPreview) != 2 || decoded.ToolPreview[0].URL != "morph://space/Core/Strategy.md" || decoded.ToolPreview[1].Title != "Only Title" {
		t.Fatalf("unexpected decoded ToolPreview: %+v", decoded.ToolPreview)
	}
	emptyRaw, err := json.Marshal(TurnBlock{ID: "blk-2", Kind: BlockToolCall})
	if err != nil {
		t.Fatalf("marshal empty: %v", err)
	}
	if strings.Contains(string(emptyRaw), "toolPreview") {
		t.Fatalf("expected omitempty on empty ToolPreview, got %s", emptyRaw)
	}
}
