package model

import "testing"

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
