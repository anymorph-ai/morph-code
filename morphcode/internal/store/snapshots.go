package store

import (
	"database/sql"
	"encoding/json"
	"log"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func (s *Store) snapshotReadDB() *sql.DB {
	s.mu.RLock()
	rdb := s.readDB
	db := s.db
	s.mu.RUnlock()
	if rdb != nil {
		return rdb
	}
	return db
}

// ListWorkspaceSnapshots returns a thread's named workspace snapshots, newest first.
func (s *Store) ListWorkspaceSnapshots(threadID string) []model.WorkspaceSnapshot {
	out := []model.WorkspaceSnapshot{}
	db := s.snapshotReadDB()
	if db == nil {
		return out
	}
	rows, err := db.Query("SELECT payload FROM workspace_snapshots WHERE thread_id = ? ORDER BY created_at DESC, id DESC;", threadID)
	if err != nil {
		log.Printf("store: list workspace snapshots %s: %v", threadID, err)
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var payload string
		if err := rows.Scan(&payload); err != nil {
			continue
		}
		var snap model.WorkspaceSnapshot
		if err := json.Unmarshal([]byte(payload), &snap); err != nil {
			continue
		}
		out = append(out, snap)
	}
	return out
}

// GetWorkspaceSnapshot returns a snapshot's metadata with its stored checkpoint JSON.
func (s *Store) GetWorkspaceSnapshot(id string) (model.WorkspaceSnapshot, string, bool) {
	db := s.snapshotReadDB()
	if db == nil {
		return model.WorkspaceSnapshot{}, "", false
	}
	var payload, checkpointJSON string
	err := db.QueryRow("SELECT payload, checkpoint_json FROM workspace_snapshots WHERE id = ?;", id).Scan(&payload, &checkpointJSON)
	if err != nil {
		return model.WorkspaceSnapshot{}, "", false
	}
	var snap model.WorkspaceSnapshot
	if err := json.Unmarshal([]byte(payload), &snap); err != nil {
		return model.WorkspaceSnapshot{}, "", false
	}
	return snap, checkpointJSON, true
}

// CreateWorkspaceSnapshot stores a snapshot's metadata and the checkpoint it points at.
func (s *Store) CreateWorkspaceSnapshot(snap model.WorkspaceSnapshot, checkpointJSON string) error {
	payload, err := json.Marshal(snap)
	if err != nil {
		return err
	}
	auto := 0
	if snap.AutoBeforeRestore {
		auto = 1
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.runTx(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT INTO workspace_snapshots
			(id, member_id, project_id, thread_id, auto_before_restore, created_at, payload, checkpoint_json)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?);`,
			snap.ID, snap.MemberID, snap.ProjectID, snap.ThreadID, auto, snap.CreatedAt, string(payload), checkpointJSON)
		return err
	}); err != nil {
		return err
	}
	s.signalMemberChangedLocked(snap.MemberID)
	return nil
}

// DeleteWorkspaceSnapshot removes a snapshot's metadata. The checkpoint objects stay in the object store.
func (s *Store) DeleteWorkspaceSnapshot(id, memberID string) (bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var deleted bool
	if err := s.runTx(func(tx *sql.Tx) error {
		res, err := tx.Exec("DELETE FROM workspace_snapshots WHERE id = ?;", id)
		if err != nil {
			return err
		}
		n, _ := res.RowsAffected()
		deleted = n > 0
		return nil
	}); err != nil {
		return false, err
	}
	if deleted {
		s.signalMemberChangedLocked(memberID)
	}
	return deleted, nil
}

// NewWorkspaceSnapshotID returns a fresh snapshot id.
func NewWorkspaceSnapshotID() string {
	return nextID("snap")
}

// NowISO is the store's timestamp format.
func NowISO() string {
	return nowISO()
}
