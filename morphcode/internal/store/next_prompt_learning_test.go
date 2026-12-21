package store

import (
	"fmt"
	"path/filepath"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestNextPromptFeedbackPersistenceIsolationAndCap(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}

	base := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
	for i := 0; i < maxNextPromptFeedbackPerMember+12; i++ {
		member := "Aaron"
		if i%2 == 1 {
			member = "aaron"
		}
		_, err := st.RecordNextPromptFeedback(model.NextPromptFeedback{
			MemberID:  member,
			ThreadID:  "cth-1",
			Suggested: fmt.Sprintf("suggest-%d", i),
			Actual:    fmt.Sprintf("actual-%d", i),
			Outcome:   model.NextPromptOutcomeEdited,
			CreatedAt: base.Add(time.Duration(i) * time.Second).Format(time.RFC3339Nano),
		})
		if err != nil {
			t.Fatalf("RecordNextPromptFeedback(%d): %v", i, err)
		}
	}
	// Separate member must remain completely isolated.
	if _, err := st.RecordNextPromptFeedback(model.NextPromptFeedback{
		MemberID:  "bob",
		ThreadID:  "cth-2",
		Suggested: "bob-s",
		Actual:    "bob-a",
		Outcome:   model.NextPromptOutcomeExact,
		CreatedAt: base.Add(500 * time.Second).Format(time.RFC3339Nano),
	}); err != nil {
		t.Fatalf("RecordNextPromptFeedback(bob): %v", err)
	}

	got := st.ListNextPromptFeedback("aaron", 500)
	if len(got) != maxNextPromptFeedbackPerMember {
		t.Fatalf("got %d feedback rows, want cap %d", len(got), maxNextPromptFeedbackPerMember)
	}
	wantNewest := fmt.Sprintf("actual-%d", maxNextPromptFeedbackPerMember+11)
	if got[0].Actual != wantNewest {
		t.Fatalf("newest actual = %q, want %q", got[0].Actual, wantNewest)
	}
	wantOldest := "actual-12"
	if got[len(got)-1].Actual != wantOldest {
		t.Fatalf("oldest retained actual = %q, want %q", got[len(got)-1].Actual, wantOldest)
	}

	cutoff := base.Add(time.Duration(maxNextPromptFeedbackPerMember+6) * time.Second).Format(time.RFC3339Nano)
	if n := st.CountNextPromptFeedbackSince("AARON", cutoff); n != 5 {
		t.Fatalf("CountNextPromptFeedbackSince = %d, want 5", n)
	}
	if n := st.CountNextPromptFeedbackSince("aaron", ""); n != maxNextPromptFeedbackPerMember {
		t.Fatalf("CountNextPromptFeedbackSince(all) = %d, want %d", n, maxNextPromptFeedbackPerMember)
	}
	if bobRows := st.ListNextPromptFeedback("bob", 10); len(bobRows) != 1 || bobRows[0].Actual != "bob-a" {
		t.Fatalf("bob feedback rows = %+v, want isolated 1 row", bobRows)
	}

	if err := st.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}
	st2, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer st2.Close()
	if reopened := st2.ListNextPromptFeedback("aaron", 5); len(reopened) != 5 || reopened[0].Actual != wantNewest {
		t.Fatalf("reopened feedback = %+v, want newest %q", reopened, wantNewest)
	}
}

func TestNextPromptProfileSaveGetAndIsolation(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	if _, ok := st.GetNextPromptProfile("aaron"); ok {
		t.Fatal("expected missing profile before save")
	}

	saved, err := st.SaveNextPromptProfile(model.NextPromptProfile{
		MemberID:      "Aaron",
		Summary:       "반말, 짧게 핵심만 찌름",
		SampleCount:   14,
		FeedbackCount: 6,
	})
	if err != nil {
		t.Fatalf("SaveNextPromptProfile: %v", err)
	}
	if saved.MemberID != "aaron" || saved.UpdatedAt == "" {
		t.Fatalf("unexpected saved profile: %+v", saved)
	}
	if _, ok := st.GetNextPromptProfile("bob"); ok {
		t.Fatal("profile leaked across members")
	}

	if _, err := st.SaveNextPromptProfile(model.NextPromptProfile{
		MemberID:      "aaron",
		Summary:       "업데이트된 티키타카 프로필",
		SampleCount:   22,
		FeedbackCount: 11,
	}); err != nil {
		t.Fatalf("update SaveNextPromptProfile: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatalf("Close: %v", err)
	}

	st2, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer st2.Close()
	got, ok := st2.GetNextPromptProfile("AARON")
	if !ok || got.Summary != "업데이트된 티키타카 프로필" || got.SampleCount != 22 || got.FeedbackCount != 11 {
		t.Fatalf("reopened profile = %+v, ok=%v", got, ok)
	}
}
