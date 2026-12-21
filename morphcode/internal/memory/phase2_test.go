package memory

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func TestPhase2QuotaGuardDeferAndForceOverride(t *testing.T) {
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 8, 14, 0, 0, 0, time.UTC)
	_, _ = st.SaveStage1Output(Stage1Output{
		ThreadID: "th-1", RepoKey: "morph-aaa111222333", SeqFrom: 1, SeqTo: 4,
		Slug: "test", RolloutSummary: "summary", RawJSON: `{"items":[]}`, CreatedAt: now,
	})

	calls := 0
	comp := FuncCompleter(func(_ context.Context, req CompletionRequest) (CompletionResult, error) {
		calls++
		return CompletionResult{
			Content:      `{"item_actions":[],"global_summary_md":"# Global Memory Summary (v1)\n- concise","project_summaries_md":{"morph-aaa111222333":"# Project Memory Summary (v1)\n- go test"},"contradictions":[],"suggested_prunes":[]}`,
			ModelUsed:    "agy/gemini-4-neon-medium",
			ProviderUsed: "agy",
			InputTokens:  400,
			OutputTokens: 120,
		}, nil
	})

	cfg := DefaultConfig()
	cfg.Enabled = true
	cfg.MinAgyQuotaPct = 20

	lowQuota := QuotaProviderFunc(func(_ string, _ time.Time) (float64, bool) { return 12.5, true })
	res, err := RunPhase2Consolidate(context.Background(), Phase2Input{
		Store: st, Completer: comp, Quota: lowQuota, Config: cfg, MemberID: "aaron", Force: false, Now: now,
	})
	if err != nil {
		t.Fatalf("RunPhase2Consolidate: %v", err)
	}
	if !res.Deferred || !strings.Contains(res.DeferReason, "agy_quota_low") {
		t.Fatalf("expected deferred for agy_quota_low, got %+v", res)
	}
	if calls != 0 {
		t.Fatalf("expected 0 Neon calls when deferred, got %d", calls)
	}

	// Force=true bypasses quota guard (after backoff window or with fresh time).
	resForce, err := RunPhase2Consolidate(context.Background(), Phase2Input{
		Store: st, Completer: comp, Quota: lowQuota, Config: cfg, MemberID: "aaron", Force: true, Now: now.Add(20 * time.Minute),
	})
	if err != nil {
		t.Fatalf("RunPhase2Consolidate force: %v", err)
	}
	if resForce.Deferred || resForce.Skipped || calls != 1 {
		t.Fatalf("expected forced consolidation to succeed, got res=%+v calls=%d", resForce, calls)
	}
}

func TestPhase2PinnedProtectionSupersedeBudgetRetryFallbackAndRollback(t *testing.T) {
	st, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	now := time.Date(2026, 12, 8, 15, 0, 0, 0, time.UTC)
	repoKey := "morph-112233445566"

	// Existing pinned manual item (MUST NOT be archived/superseded!)
	pinnedManual, err := st.UpsertItem(MemoryItem{
		Scope: ScopeGlobal, Kind: KindPreference, Title: "간결한 한국어 보고체",
		Content: "답변은 항상 ~습니다 체로 작성합니다.", Source: SourceManual, Pinned: true, Status: StatusActive,
		LastConfirmedAt: now,
	})
	if err != nil {
		t.Fatal(err)
	}
	// Existing auto item that will be superseded by contradiction resolution.
	oldAuto, err := st.UpsertItem(MemoryItem{
		Scope: ScopeProject, RepoKey: repoKey, Kind: KindWorkflow, Title: "npm 사용",
		Content: "프론트엔드 패키지는 npm install로 설치합니다.", Source: SourceAuto, Pinned: false, Status: StatusActive,
		LastConfirmedAt: now.Add(-24 * time.Hour),
	})
	if err != nil {
		t.Fatal(err)
	}

	_, err = st.SaveStage1Output(Stage1Output{
		ThreadID: "th-2", RepoKey: repoKey, SeqFrom: 1, SeqTo: 6, Slug: "switch-pnpm",
		RolloutSummary: "Switched from npm to pnpm.", RawJSON: `{"items":[{"title":"pnpm 사용"}]}`, CreatedAt: now,
	})
	if err != nil {
		t.Fatal(err)
	}

	// Simulate Neon returning an oversized global_summary_md TWICE so we verify:
	// 1) budget_retried=true (1 compression retry happens)
	// 2) budget_fallback=true (deterministic bullet-level summary takes over, strictly <= hard cap)
	// 3) archive targeting pinnedManual is blocked and turned into suggested_prune
	// 4) supersede targeting oldAuto succeeds and creates new pnpm item
	hugeSummary := "# Global Memory Summary (v1)\n" + strings.Repeat("- Very long repeated summary bullet explaining conventions and details across sessions.\n", 120)
	attempts := 0
	comp := FuncCompleter(func(_ context.Context, req CompletionRequest) (CompletionResult, error) {
		attempts++
		p := Phase2Payload{
			ItemActions: []Phase2Action{
				{
					Op:        "archive",
					TargetIDs: []string{pinnedManual.ID},
					Reason:    "Looks old",
				},
				{
					Op:        "supersede",
					TargetIDs: []string{oldAuto.ID},
					Item: Phase2ItemSpec{
						Scope: ScopeProject, RepoKey: repoKey, Kind: KindWorkflow,
						Title: "pnpm 사용", Content: "npm 대신 pnpm을 사용합니다.",
						Confidence: 0.96, Stability: StabilityDurable, Entities: []string{"pnpm"},
						ObservedDate: "2026-12-08",
					},
					Reason: "User switched from npm to pnpm",
				},
			},
			GlobalSummaryMD: hugeSummary,
			ProjectSummariesMD: map[string]string{
				repoKey: "# Project Memory Summary (v1)\n- **pnpm 사용**: npm 대신 pnpm을 사용합니다.",
			},
			Contradictions: []Phase2Contradiction{
				{OldItemID: oldAuto.ID, NewTitle: "pnpm 사용", Reason: "Replaced npm with pnpm"},
			},
		}
		raw, _ := json.Marshal(p)
		return CompletionResult{
			Content: string(raw), ModelUsed: "agy/gemini-4-neon-medium", ProviderUsed: "agy",
			RoutedAccount: "acct@anymorph.ai", InputTokens: 1000, OutputTokens: 300,
		}, nil
	})

	cfg := DefaultConfig()
	cfg.Enabled = true
	res, err := RunPhase2Consolidate(context.Background(), Phase2Input{
		Store: st, Completer: comp, Config: cfg, MemberID: "aaron", Now: now,
	})
	if err != nil {
		t.Fatalf("RunPhase2Consolidate: %v", err)
	}
	if attempts != 2 {
		t.Fatalf("expected 2 Neon attempts (initial + 1 compression retry), got %d", attempts)
	}
	if !res.BudgetRetried || !res.BudgetFallback {
		t.Fatalf("expected budgetRetried=true & budgetFallback=true, got %+v", res)
	}
	if res.PinnedProtected != 1 {
		t.Fatalf("expected PinnedProtected=1, got %d", res.PinnedProtected)
	}

	// Verify pinned item is STILL active and has suggestedPrune badge.
	reloadedPinned, err := st.GetItem(pinnedManual.ID)
	if err != nil || reloadedPinned.Status != StatusActive || reloadedPinned.SuggestedPrune == "" {
		t.Fatalf("expected pinned item protected with suggestedPrune, got %+v err=%v", reloadedPinned, err)
	}

	// Verify oldAuto is superseded with supersededBy populated.
	reloadedOld, err := st.GetItem(oldAuto.ID)
	if err != nil || reloadedOld.Status != StatusSuperseded || reloadedOld.SupersededBy == "" {
		t.Fatalf("expected oldAuto superseded with supersededBy, got %+v err=%v", reloadedOld, err)
	}

	// Verify global_summary.md obeys hard token cap after fallback.
	gSum, _ := st.ReadSummary(ScopeGlobal, "")
	if tok := EstimateTokens(gSum); tok == 0 || tok > cfg.MaxGlobalSummaryTokens {
		t.Fatalf("global_summary.md breached cap: tokens=%d max=%d", tok, cfg.MaxGlobalSummaryTokens)
	}

	// Verify snapshot was created and rollback restores oldAuto back to active!
	snaps, err := ListSnapshots(st)
	if err != nil || len(snaps) != 1 || snaps[0].ID != res.SnapshotID {
		t.Fatalf("expected 1 snapshot %q, got %+v err=%v", res.SnapshotID, snaps, err)
	}
	if err := RollbackSnapshot(st, res.SnapshotID, now.Add(time.Minute)); err != nil {
		t.Fatalf("RollbackSnapshot: %v", err)
	}
	afterRollbackOld, err := st.GetItem(oldAuto.ID)
	if err != nil || afterRollbackOld.Status != StatusActive {
		t.Fatalf("expected oldAuto restored to active after rollback, got %+v err=%v", afterRollbackOld, err)
	}
}
