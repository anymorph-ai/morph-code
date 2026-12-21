package memory

import (
	"fmt"
	"strings"
	"testing"
	"time"
)

func TestBuildLocalInjectionSummaryModesBudgetsAndStripTags(t *testing.T) {
	personal, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer personal.Close()

	pcfg := DefaultConfig()
	pcfg.Enabled = true
	_, _ = personal.SaveConfig(pcfg)

	now := time.Date(2026, 12, 8, 18, 0, 0, 0, time.UTC)
	repoKey := "morph-1234567890ab"

	_, _ = personal.UpsertItem(MemoryItem{
		Scope: ScopeGlobal, Kind: KindPreference, Title: "Formal Korean",
		Content: "답변은 항상 ~습니다 체로 간결하게 작성합니다.", Source: SourceManual, Pinned: true, LastConfirmedAt: now,
	})
	_, _ = personal.UpsertItem(MemoryItem{
		Scope: ScopeProject, RepoKey: repoKey, Kind: KindWorkflow, Title: "Race test",
		Content: "Run go test -race ./internal/memory/... before PR merge.", Source: SourceManual, LastConfirmedAt: now,
	})

	if off := BuildDualInjectionSummary(personal, repoKey, MemoryModeOff, 0); off.Text != "" || off.TotalTokens != 0 {
		t.Fatalf("expected empty result for MemoryModeOff, got %+v", off)
	}

	res := BuildDualInjectionSummary(personal, repoKey, MemoryModeInherit, 0)
	for _, want := range []string{
		`<morph_memory version="2">`,
		`<policy>`,
		`<personal_memory repo="morph-1234567890ab">`,
		`Formal Korean`,
		`Race test`,
	} {
		if !strings.Contains(res.Text, want) {
			t.Fatalf("missing %q in injection:\n%s", want, res.Text)
		}
	}
	if res.TotalTokens > MaxDualInjectedTokens {
		t.Fatalf("injection exceeded cap: %d > %d", res.TotalTokens, MaxDualInjectedTokens)
	}
	stripped := StripMemoryTags(res.Text + "\n\nActual user message")
	if stripped != "Actual user message" {
		t.Fatalf("StripMemoryTags failed to strip version=\"2\" block: got %q", stripped)
	}

	for i := 0; i < 60; i++ {
		_, _ = personal.UpsertItem(MemoryItem{
			Scope: ScopeGlobal, Kind: KindFact, Title: fmt.Sprintf("Personal rule %d", i),
			Content:         "Long personal working preference detail repeated to exceed budget thresholds cleanly without cutting mid sentence.",
			LastConfirmedAt: now,
		})
	}
	_ = personal.WriteSummary(ScopeGlobal, "", strings.Repeat("- Long personal line with lots of tokens and detailed explanations.\n", 180))

	capped := BuildDualInjectionSummary(personal, repoKey, MemoryModeInherit, 1200)
	if capped.TotalTokens > 1200 {
		t.Fatalf("expected totalTokens <= 1200, got %d", capped.TotalTokens)
	}
}

func TestBuildTurnPrefetchHintsDedupBudgetAndModes(t *testing.T) {
	personal, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer personal.Close()

	pcfg := DefaultConfig()
	pcfg.Enabled = true
	_, _ = personal.SaveConfig(pcfg)

	now := time.Date(2026, 12, 8, 19, 0, 0, 0, time.UTC)
	repoKey := "morph-999999999999"

	_, _ = personal.UpsertItem(MemoryItem{
		Scope: ScopeProject, RepoKey: repoKey, Kind: KindPitfall, Title: "wrangler migrations",
		Content: "Run wrangler d1 migrations apply with --remote only from main branch.", LastConfirmedAt: now,
	})
	for i := 1; i <= 4; i++ {
		_, _ = personal.UpsertItem(MemoryItem{
			Scope: ScopeProject, RepoKey: repoKey, Kind: KindFact,
			Title:           fmt.Sprintf("prefetch hint %d", i),
			Content:         fmt.Sprintf("Details about wrangler authworker schema token %d and deployment verification.", i),
			LastConfirmedAt: now,
		})
	}

	if got := BuildTurnPrefetchHints(personal, repoKey, MemoryModeOff, "check wrangler", nil, 0); got != "" {
		t.Fatalf("expected empty prefetch for off mode, got %q", got)
	}

	hints := BuildTurnPrefetchHints(personal, repoKey, MemoryModeInherit, "please check wrangler migrations", []string{"/repo/internal/authworker.go"}, 0)
	if !strings.HasPrefix(hints, "<turn_context>\n<memory_hints>\n") || !strings.HasSuffix(hints, "\n</memory_hints>\n</turn_context>") {
		t.Fatalf("unexpected prefetch wrapper:\n%s", hints)
	}
	if tok := EstimateTokens(hints); tok > MaxPrefetchTokens {
		t.Fatalf("prefetch exceeded %d tokens: got %d\n%s", MaxPrefetchTokens, tok, hints)
	}
	bulletCount := strings.Count(hints, "\n- [")
	if bulletCount == 0 || bulletCount > 3 {
		t.Fatalf("expected 1..3 bullet hints, got %d:\n%s", bulletCount, hints)
	}
	if !strings.Contains(hints, "authworker") {
		t.Fatalf("expected mentionedPaths basename hit (authworker) in hints:\n%s", hints)
	}
}
