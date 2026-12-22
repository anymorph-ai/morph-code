package memory

import (
	"math"
	"sort"
	"time"
)

const (
	// ActiveWorkDecayDays archives active_work auto items not confirmed for 21 days.
	ActiveWorkDecayDays = 21
	// DurableUnusedDecayDays archives unused single-confirmation durable auto items after 45 days.
	DurableUnusedDecayDays = 45
)

// ScoreItem computes the deterministic ranking score for an active memory item:
// score = pinned*100 + 2.0*log1p(confirm_count) + 1.5*log1p(usage_count) + confidence*2.0 - 0.04*daysSinceConfirmed.
func ScoreItem(item MemoryItem, now time.Time) float64 {
	pinnedBonus := 0.0
	if item.Pinned {
		pinnedBonus = 100.0
	}
	confirmCount := float64(maxInt(0, item.ConfirmCount))
	usageCount := float64(maxInt(0, item.UsageCount))
	conf := item.Confidence
	if conf <= 0 {
		conf = 0.5
	}
	if conf > 1.0 {
		conf = 1.0
	}
	days := 0.0
	ref := item.LastConfirmedAt
	if ref.IsZero() {
		ref = item.UpdatedAt
	}
	if !ref.IsZero() && now.After(ref) {
		days = now.Sub(ref).Hours() / 24.0
	}
	return pinnedBonus + 2.0*math.Log1p(confirmCount) + 1.5*math.Log1p(usageCount) + conf*2.0 - 0.04*days
}

// SortItemsByScore returns a copy of items sorted descending by ScoreItem (with deterministic tie-breaking).
func SortItemsByScore(items []MemoryItem, now time.Time) []MemoryItem {
	out := append([]MemoryItem(nil), items...)
	sort.Slice(out, func(i, j int) bool {
		si := ScoreItem(out[i], now)
		sj := ScoreItem(out[j], now)
		if math.Abs(si-sj) > 1e-9 {
			return si > sj
		}
		if !out[i].LastConfirmedAt.Equal(out[j].LastConfirmedAt) {
			return out[i].LastConfirmedAt.After(out[j].LastConfirmedAt)
		}
		return out[i].ID < out[j].ID
	})
	return out
}

// ShouldArchiveByDecay determines whether an active item has decayed past its retention window.
// Manual and pinned items NEVER expire automatically.
func ShouldArchiveByDecay(item MemoryItem, now time.Time) (bool, string) {
	if item.Status != StatusActive {
		return false, ""
	}
	if item.Pinned || item.Source == SourceManual || item.Source == SourceLegacyImport {
		return false, ""
	}
	ref := item.LastConfirmedAt
	if ref.IsZero() {
		ref = item.UpdatedAt
	}
	if ref.IsZero() || !now.After(ref) {
		return false, ""
	}
	days := now.Sub(ref).Hours() / 24.0
	if item.Stability == StabilityActiveWork && days >= ActiveWorkDecayDays {
		return true, "active_work_expired_21d"
	}
	if item.Stability == StabilityDurable && days >= DurableUnusedDecayDays && item.UsageCount == 0 && item.ConfirmCount <= 1 {
		return true, "durable_unused_expired_45d"
	}
	return false, ""
}

// ApplyDecay archives expired auto items in the store and returns the archived item IDs.
func ApplyDecay(st *Store, now time.Time) ([]string, error) {
	items, err := st.ListItems(ItemFilter{Status: StatusActive})
	if err != nil {
		return nil, err
	}
	var archived []string
	for _, it := range items {
		if ok, _ := ShouldArchiveByDecay(it, now); ok {
			if err := st.ArchiveItem(it.ID, now); err != nil {
				return archived, err
			}
			archived = append(archived, it.ID)
		}
	}
	return archived, nil
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}
