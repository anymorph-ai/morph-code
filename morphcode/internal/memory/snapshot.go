package memory

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"time"
)

const MaxSnapshots = 10

type snapshotManifest struct {
	ID        string       `json:"id"`
	CreatedAt time.Time    `json:"createdAt"`
	Items     []MemoryItem `json:"items"`
}

// CreateSnapshot backs up all current memory_items and rendered global/project Markdown files
// into snapshots/<YYYYMMDDTHHMMSSZ>/ before a Phase 2 write, pruning snapshots past MaxSnapshots.
func CreateSnapshot(st *Store, now time.Time) (SnapshotInfo, error) {
	if st == nil {
		return SnapshotInfo{}, fmt.Errorf("store required")
	}
	if now.IsZero() {
		now = time.Now().UTC()
	}
	id := now.UTC().Format("20060102T150405Z")
	snapDir := filepath.Join(st.Root(), "snapshots", id)
	// Avoid same-second collision.
	if _, err := os.Stat(snapDir); err == nil {
		id = fmt.Sprintf("%s-%s", id, randomNonceHex(2))
		snapDir = filepath.Join(st.Root(), "snapshots", id)
	}
	if err := os.MkdirAll(snapDir, 0o700); err != nil {
		return SnapshotInfo{}, fmt.Errorf("create snapshot dir: %w", err)
	}

	items, err := st.ListItems(ItemFilter{})
	if err != nil {
		return SnapshotInfo{}, fmt.Errorf("list items for snapshot: %w", err)
	}
	manifest := snapshotManifest{
		ID:        id,
		CreatedAt: now.UTC(),
		Items:     items,
	}
	rawManifest, err := json.MarshalIndent(manifest, "", "  ")
	if err != nil {
		return SnapshotInfo{}, err
	}
	if err := writeFileAtomic(filepath.Join(snapDir, "items.json"), rawManifest, 0o600); err != nil {
		return SnapshotInfo{}, err
	}

	// Copy global/ and projects/ markdown files into snapshot.
	for _, sub := range []string{"global", "projects"} {
		src := filepath.Join(st.Root(), sub)
		dst := filepath.Join(snapDir, sub)
		_ = copyTreeFiles(src, dst)
	}

	_ = pruneOldSnapshots(st, MaxSnapshots)
	return SnapshotInfo{
		ID:        id,
		Path:      snapDir,
		CreatedAt: now.UTC(),
		ItemCount: len(items),
	}, nil
}

// ListSnapshots lists available rollback snapshots newest first.
func ListSnapshots(st *Store) ([]SnapshotInfo, error) {
	if st == nil {
		return nil, nil
	}
	dir := filepath.Join(st.Root(), "snapshots")
	entries, err := os.ReadDir(dir)
	if err != nil {
		if os.IsNotExist(err) {
			return []SnapshotInfo{}, nil
		}
		return nil, err
	}
	var out []SnapshotInfo
	for _, e := range entries {
		if !e.IsDir() {
			continue
		}
		snapDir := filepath.Join(dir, e.Name())
		info := SnapshotInfo{
			ID:   e.Name(),
			Path: snapDir,
		}
		if raw, err := os.ReadFile(filepath.Join(snapDir, "items.json")); err == nil {
			var m snapshotManifest
			if json.Unmarshal(raw, &m) == nil {
				info.CreatedAt = m.CreatedAt
				info.ItemCount = len(m.Items)
			}
		}
		if info.CreatedAt.IsZero() {
			if fi, err := e.Info(); err == nil {
				info.CreatedAt = fi.ModTime().UTC()
			}
		}
		out = append(out, info)
	}
	sort.Slice(out, func(i, j int) bool {
		if !out[i].CreatedAt.Equal(out[j].CreatedAt) {
			return out[i].CreatedAt.After(out[j].CreatedAt)
		}
		return out[i].ID > out[j].ID
	})
	return out, nil
}

// RollbackSnapshot atomically restores memory_items, FTS5 index, and global/projects markdown
// from snapshots/<snapshotID>/.
func RollbackSnapshot(st *Store, snapshotID string, now time.Time) error {
	if st == nil {
		return fmt.Errorf("store required")
	}
	cleanID := filepath.Base(strings.TrimSpace(snapshotID))
	if cleanID == "" || cleanID == "." || cleanID == ".." || strings.ContainsAny(cleanID, `/\`) {
		return ErrNotFound
	}
	snapDir := filepath.Join(st.Root(), "snapshots", cleanID)
	raw, err := os.ReadFile(filepath.Join(snapDir, "items.json"))
	if err != nil {
		if os.IsNotExist(err) {
			return ErrNotFound
		}
		return err
	}
	var manifest snapshotManifest
	if err := json.Unmarshal(raw, &manifest); err != nil {
		return fmt.Errorf("corrupt snapshot manifest: %w", err)
	}

	// Restore SQLite items + FTS5 inside a single transaction.
	st.mu.Lock()
	tx, err := st.db.Begin()
	if err != nil {
		st.mu.Unlock()
		return err
	}
	if _, err := tx.Exec(`DELETE FROM memory_items`); err != nil {
		_ = tx.Rollback()
		st.mu.Unlock()
		return err
	}
	if _, err := tx.Exec(`DELETE FROM memory_items_fts`); err != nil {
		_ = tx.Rollback()
		st.mu.Unlock()
		return err
	}
	for _, it := range manifest.Items {
		entitiesJSON, _ := json.Marshal(it.Entities)
		if len(it.Entities) == 0 {
			entitiesJSON = []byte("[]")
		}
		if _, err := tx.Exec(`
			INSERT INTO memory_items (
				id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
				superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
				first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
				share_suggested, share_reason
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
			it.ID, string(it.Scope), it.RepoKey, string(it.Kind), it.Title, it.Content,
			it.Confidence, string(it.Stability), string(it.Source), boolToInt(it.Pinned), string(it.Status),
			it.SupersededBy, string(entitiesJSON), it.EvidenceQuote, it.SourceThreadID, it.SourceMsgSeq,
			it.ObservedDate, it.FirstSeenAt.UTC().Format(time.RFC3339Nano),
			it.LastConfirmedAt.UTC().Format(time.RFC3339Nano), it.ConfirmCount, it.UsageCount,
			formatTimePtr(it.LastUsedAt), it.UpdatedAt.UTC().Format(time.RFC3339Nano), it.SuggestedPrune,
			boolToInt(it.ShareSuggested), it.ShareReason,
		); err != nil {
			_ = tx.Rollback()
			st.mu.Unlock()
			return err
		}
		if err := syncItemFTSTx(tx, it); err != nil {
			_ = tx.Rollback()
			st.mu.Unlock()
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		st.mu.Unlock()
		return err
	}
	st.mu.Unlock()

	// Restore global/ and projects/ markdown files.
	for _, sub := range []string{"global", "projects"} {
		dst := filepath.Join(st.Root(), sub)
		_ = os.RemoveAll(dst)
		_ = os.MkdirAll(dst, 0o700)
		_ = copyTreeFiles(filepath.Join(snapDir, sub), dst)
	}

	_, _ = st.RecordRun(MemoryRun{
		Phase:       "rollback",
		Status:      "done",
		SnapshotDir: cleanID,
		CreatedAt:   now.UTC(),
	})
	return nil
}

func pruneOldSnapshots(st *Store, keep int) error {
	list, err := ListSnapshots(st)
	if err != nil || len(list) <= keep {
		return err
	}
	for _, old := range list[keep:] {
		if old.Path != "" {
			_ = os.RemoveAll(old.Path)
		}
	}
	return nil
}

func copyTreeFiles(srcDir, dstDir string) error {
	info, err := os.Stat(srcDir)
	if err != nil || !info.IsDir() {
		return nil
	}
	return filepath.Walk(srcDir, func(path string, fi os.FileInfo, walkErr error) error {
		if walkErr != nil {
			return nil
		}
		rel, err := filepath.Rel(srcDir, path)
		if err != nil || rel == "." {
			return nil
		}
		target := filepath.Join(dstDir, rel)
		if fi.IsDir() {
			return os.MkdirAll(target, 0o700)
		}
		raw, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		return writeFileAtomic(target, raw, 0o600)
	})
}
