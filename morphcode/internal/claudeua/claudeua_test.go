package claudeua

import (
	"testing"
	"time"
)

func TestVersionFloorAndLocalUpgrade(t *testing.T) {
	origProbe := probeCLIFunc
	origNow := nowFunc
	t.Cleanup(func() {
		probeCLIFunc = origProbe
		nowFunc = origNow
		resetCacheForTest()
	})
	t.Setenv(EnvVersion, "")

	now := time.Date(2026, 12, 8, 14, 0, 0, 0, time.UTC)
	nowFunc = func() time.Time { return now }

	// Missing local CLI -> uses built-in floor.
	resetCacheForTest()
	probeCLIFunc = func() string { return "" }
	if got := Version(); got != DefaultVersion {
		t.Fatalf("expected DefaultVersion %q, got %q", DefaultVersion, got)
	}

	// Older local CLI -> still uses built-in floor.
	resetCacheForTest()
	probeCLIFunc = func() string { return "2.1.280 (Claude Code)" }
	if got := Version(); got != DefaultVersion {
		t.Fatalf("older CLI must not downgrade floor: expected %q, got %q", DefaultVersion, got)
	}

	// Newer local CLI -> adopts newer version and caches it until TTL expires.
	resetCacheForTest()
	calls := 0
	probeCLIFunc = func() string {
		calls++
		return "2.1.355 (Claude Code)"
	}
	if got := UserAgent(); got != "claude-cli/2.1.355 (external, cli)" {
		t.Fatalf("expected upgraded User-Agent, got %q", got)
	}
	if got := Version(); got != "2.1.355" || calls != 1 {
		t.Fatalf("expected cached version with 1 probe call, got %q (calls=%d)", got, calls)
	}

	// Advance clock past TTL -> re-probes.
	now = now.Add(probeCacheTTL + time.Second)
	if got := Version(); got != "2.1.355" || calls != 2 {
		t.Fatalf("expected re-probe after TTL, got %q (calls=%d)", got, calls)
	}

	// Explicit env override takes precedence immediately.
	t.Setenv(EnvVersion, "2.1.400")
	if got := UserAgent(); got != "claude-cli/2.1.400 (external, cli)" {
		t.Fatalf("expected env override User-Agent, got %q", got)
	}
}

func TestUpgradeStaleUserAgent(t *testing.T) {
	origProbe := probeCLIFunc
	t.Cleanup(func() {
		probeCLIFunc = origProbe
		resetCacheForTest()
	})
	t.Setenv(EnvVersion, "")
	resetCacheForTest()
	probeCLIFunc = func() string { return "" }

	cases := []struct {
		name string
		in   string
		want string
	}{
		{
			name: "stale 2.1.280 upgraded preserving suffix",
			in:   "claude-cli/2.1.280 (external, cli)",
			want: "claude-cli/" + DefaultVersion + " (external, cli)",
		},
		{
			name: "stale version without suffix gets canonical UA",
			in:   "claude-cli/2.1.280",
			want: DefaultUserAgent,
		},
		{
			name: "current floor preserved",
			in:   DefaultUserAgent,
			want: DefaultUserAgent,
		},
		{
			name: "newer real CLI preserved",
			in:   "claude-cli/2.1.399 (external, cli)",
			want: "claude-cli/2.1.399 (external, cli)",
		},
		{
			name: "non-claude-cli User-Agent untouched",
			in:   "curl/8.7.1",
			want: "curl/8.7.1",
		},
		{
			name: "empty User-Agent untouched",
			in:   "",
			want: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := UpgradeStaleUserAgent(tc.in); got != tc.want {
				t.Fatalf("UpgradeStaleUserAgent(%q) = %q, want %q", tc.in, got, tc.want)
			}
		})
	}
}
