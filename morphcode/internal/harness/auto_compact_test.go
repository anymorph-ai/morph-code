package harness

import "testing"

func TestMorphAutoCompactThreshold(t *testing.T) {
	cases := []struct {
		limit, window, want int64
	}{
		{500_000, 1_000_000, 500_000}, // a 1M model compacts at the member's limit
		{500_000, 128_000, 108_800},   // a window under the limit compacts at 85% of it
		{400_000, 272_000, 231_200},
		{0, 1_000_000, 0},
		{500_000, 0, 0},
	}
	for _, c := range cases {
		if got := MorphAutoCompactThreshold(c.limit, c.window); got != c.want {
			t.Errorf("MorphAutoCompactThreshold(%d, %d) = %d, want %d", c.limit, c.window, got, c.want)
		}
	}
}
