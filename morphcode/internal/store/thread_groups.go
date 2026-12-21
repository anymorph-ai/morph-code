package store

import (
	"database/sql"
	"errors"
	"fmt"
	"sort"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Thread groups are persisted in SQLite and mirrored in memory (under s.mu) so ListThreadGroups
// and GetThreadGroup serve directly from RAM without N+1 SQLite queries.

const threadGroupColumns = "id, member_id, name, sort_order, collapsed, created_at, updated_at"

type rowScanner interface {
	Scan(dest ...any) error
}

func scanThreadGroup(row rowScanner) (model.ThreadGroup, error) {
	var g model.ThreadGroup
	var collapsed int
	if err := row.Scan(&g.ID, &g.MemberID, &g.Name, &g.SortOrder, &collapsed, &g.CreatedAt, &g.UpdatedAt); err != nil {
		return model.ThreadGroup{}, err
	}
	g.Collapsed = collapsed != 0
	g.ThreadIDs = []string{}
	return g, nil
}

func boolInt(v bool) int {
	if v {
		return 1
	}
	return 0
}

func (s *Store) materializeThreadGroupLocked(g *model.ThreadGroup) model.ThreadGroup {
	out := *g
	entries := s.threadGroupMembers[g.ID]
	ids := make([]string, 0, len(entries))
	for _, e := range entries {
		if _, ok := s.state.Threads[e.threadID]; ok {
			ids = append(ids, e.threadID)
		}
	}
	out.ThreadIDs = ids
	return out
}

func (s *Store) removeThreadFromGroupListLocked(groupID, threadID string) bool {
	entries := s.threadGroupMembers[groupID]
	for i, e := range entries {
		if e.threadID == threadID {
			s.threadGroupMembers[groupID] = append(entries[:i], entries[i+1:]...)
			return true
		}
	}
	return false
}

func (s *Store) removeThreadFromGroupMirrorLocked(threadID string) {
	gid, ok := s.threadToGroup[threadID]
	if !ok {
		return
	}
	s.removeThreadFromGroupListLocked(gid, threadID)
	delete(s.threadToGroup, threadID)
	if g := s.threadGroups[gid]; g != nil {
		s.bumpThreadGroupsGen(g.MemberID)
	}
}

func (s *Store) setThreadGroupMembershipLocked(groupID, threadID, addedAt string) {
	if oldGID, ok := s.threadToGroup[threadID]; ok {
		s.removeThreadFromGroupListLocked(oldGID, threadID)
		if oldG := s.threadGroups[oldGID]; oldG != nil && oldGID != groupID {
			s.bumpThreadGroupsGen(oldG.MemberID)
		}
	}
	s.threadToGroup[threadID] = groupID
	entries := append(s.threadGroupMembers[groupID], threadGroupMemberEntry{
		threadID: threadID,
		addedAt:  addedAt,
	})
	sortThreadGroupMembers(entries)
	s.threadGroupMembers[groupID] = entries
}

func (s *Store) getThreadGroupLocked(id string) (model.ThreadGroup, error) {
	if s.db == nil {
		return model.ThreadGroup{}, errors.New("store is closed")
	}
	g, ok := s.threadGroups[id]
	if !ok {
		return model.ThreadGroup{}, ErrNotFound
	}
	return s.materializeThreadGroupLocked(g), nil
}

// ListThreadGroups returns memberID's groups ordered by sortOrder, then creation time.
func (s *Store) ListThreadGroups(memberID string) ([]model.ThreadGroup, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if s.db == nil {
		return []model.ThreadGroup{}, errors.New("store is closed")
	}
	member := strings.TrimSpace(memberID)
	groups := make([]model.ThreadGroup, 0)
	for _, g := range s.threadGroups {
		if g.MemberID != member {
			continue
		}
		groups = append(groups, s.materializeThreadGroupLocked(g))
	}
	sort.Slice(groups, func(i, j int) bool {
		if groups[i].SortOrder != groups[j].SortOrder {
			return groups[i].SortOrder < groups[j].SortOrder
		}
		if groups[i].CreatedAt != groups[j].CreatedAt {
			return groups[i].CreatedAt < groups[j].CreatedAt
		}
		return groups[i].ID < groups[j].ID
	})
	return groups, nil
}

// GetThreadGroup returns the group with its live thread IDs, or ErrNotFound.
func (s *Store) GetThreadGroup(id string) (model.ThreadGroup, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.getThreadGroupLocked(id)
}

// CreateThreadGroup stores a new group and moves g.ThreadIDs into it, replacing any prior membership.
// Every thread must exist; ownership is checked by the caller.
func (s *Store) CreateThreadGroup(g model.ThreadGroup) (model.ThreadGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, tid := range g.ThreadIDs {
		if _, ok := s.state.Threads[tid]; !ok {
			return model.ThreadGroup{}, fmt.Errorf("%w: thread %s", ErrNotFound, tid)
		}
	}
	if g.ID == "" {
		g.ID = nextID("tg")
	}
	now := nowISO()
	if g.CreatedAt == "" {
		g.CreatedAt = now
	}
	g.UpdatedAt = now
	if err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT INTO thread_groups ("+threadGroupColumns+") VALUES (?, ?, ?, ?, ?, ?, ?);",
			g.ID, g.MemberID, g.Name, g.SortOrder, boolInt(g.Collapsed), g.CreatedAt, g.UpdatedAt); err != nil {
			return err
		}
		for _, tid := range g.ThreadIDs {
			if _, err := tx.Exec("INSERT OR REPLACE INTO thread_group_members (thread_id, group_id, added_at) VALUES (?, ?, ?);", tid, g.ID, now); err != nil {
				return err
			}
		}
		return nil
	}); err != nil {
		return model.ThreadGroup{}, fmt.Errorf("create thread group: %w", err)
	}
	stored := g
	stored.ThreadIDs = nil
	s.threadGroups[stored.ID] = &stored
	for _, tid := range g.ThreadIDs {
		s.setThreadGroupMembershipLocked(stored.ID, tid, now)
	}
	s.bumpThreadGroupsGen(stored.MemberID)
	s.signalMemberChangedLocked(stored.MemberID)
	return s.getThreadGroupLocked(stored.ID)
}

// UpdateThreadGroup saves name, sortOrder, and collapsed. ID, owner, creation time, and membership are kept.
func (s *Store) UpdateThreadGroup(g model.ThreadGroup) (model.ThreadGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.getThreadGroupLocked(g.ID)
	if err != nil {
		return model.ThreadGroup{}, err
	}
	updatedAt := nowISO()
	if err := s.runTx(func(tx *sql.Tx) error {
		_, err := tx.Exec("UPDATE thread_groups SET name = ?, sort_order = ?, collapsed = ?, updated_at = ? WHERE id = ?;",
			g.Name, g.SortOrder, boolInt(g.Collapsed), updatedAt, g.ID)
		return err
	}); err != nil {
		return model.ThreadGroup{}, fmt.Errorf("update thread group %s: %w", g.ID, err)
	}
	if stored := s.threadGroups[g.ID]; stored != nil {
		stored.Name = g.Name
		stored.SortOrder = g.SortOrder
		stored.Collapsed = g.Collapsed
		stored.UpdatedAt = updatedAt
	}
	s.bumpThreadGroupsGen(cur.MemberID)
	s.signalMemberChangedLocked(cur.MemberID)
	return s.getThreadGroupLocked(g.ID)
}

// DeleteThreadGroup removes the group and its memberships. The threads themselves are untouched.
func (s *Store) DeleteThreadGroup(id string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.getThreadGroupLocked(id)
	if err != nil {
		return err
	}
	if err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM thread_group_members WHERE group_id = ?;", id); err != nil {
			return err
		}
		_, err := tx.Exec("DELETE FROM thread_groups WHERE id = ?;", id)
		return err
	}); err != nil {
		return fmt.Errorf("delete thread group %s: %w", id, err)
	}
	for _, e := range s.threadGroupMembers[id] {
		if s.threadToGroup[e.threadID] == id {
			delete(s.threadToGroup, e.threadID)
		}
	}
	delete(s.threadGroupMembers, id)
	delete(s.threadGroups, id)
	s.bumpThreadGroupsGen(cur.MemberID)
	s.signalMemberChangedLocked(cur.MemberID)
	return nil
}

// AssignThreadToGroup moves threadID into groupID, replacing any prior group membership atomically.
// An empty addedAt uses the current time.
func (s *Store) AssignThreadToGroup(groupID, threadID, addedAt string) (model.ThreadGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.getThreadGroupLocked(groupID)
	if err != nil {
		return model.ThreadGroup{}, err
	}
	if _, ok := s.state.Threads[threadID]; !ok {
		return model.ThreadGroup{}, fmt.Errorf("%w: thread %s", ErrNotFound, threadID)
	}
	if addedAt == "" {
		addedAt = nowISO()
	}
	updatedAt := nowISO()
	if err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("INSERT OR REPLACE INTO thread_group_members (thread_id, group_id, added_at) VALUES (?, ?, ?);", threadID, groupID, addedAt); err != nil {
			return err
		}
		_, err := tx.Exec("UPDATE thread_groups SET updated_at = ? WHERE id = ?;", updatedAt, groupID)
		return err
	}); err != nil {
		return model.ThreadGroup{}, fmt.Errorf("assign thread %s to group %s: %w", threadID, groupID, err)
	}
	s.setThreadGroupMembershipLocked(groupID, threadID, addedAt)
	if stored := s.threadGroups[groupID]; stored != nil {
		stored.UpdatedAt = updatedAt
	}
	s.bumpThreadGroupsGen(cur.MemberID)
	s.signalMemberChangedLocked(cur.MemberID)
	return s.getThreadGroupLocked(groupID)
}

// RemoveThreadFromGroup drops threadID from groupID. Removing a thread that is not in the group is a no-op.
func (s *Store) RemoveThreadFromGroup(groupID, threadID string) (model.ThreadGroup, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	cur, err := s.getThreadGroupLocked(groupID)
	if err != nil {
		return model.ThreadGroup{}, err
	}
	removed := false
	updatedAt := nowISO()
	if err := s.runTx(func(tx *sql.Tx) error {
		res, err := tx.Exec("DELETE FROM thread_group_members WHERE thread_id = ? AND group_id = ?;", threadID, groupID)
		if err != nil {
			return err
		}
		if n, _ := res.RowsAffected(); n == 0 {
			return nil
		}
		removed = true
		_, err = tx.Exec("UPDATE thread_groups SET updated_at = ? WHERE id = ?;", updatedAt, groupID)
		return err
	}); err != nil {
		return model.ThreadGroup{}, fmt.Errorf("remove thread %s from group %s: %w", threadID, groupID, err)
	}
	if removed {
		s.removeThreadFromGroupListLocked(groupID, threadID)
		if s.threadToGroup[threadID] == groupID {
			delete(s.threadToGroup, threadID)
		}
		if stored := s.threadGroups[groupID]; stored != nil {
			stored.UpdatedAt = updatedAt
		}
		s.bumpThreadGroupsGen(cur.MemberID)
	}
	s.signalMemberChangedLocked(cur.MemberID)
	return s.getThreadGroupLocked(groupID)
}
