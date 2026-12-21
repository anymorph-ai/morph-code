package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	maxNextPromptFeedbackPerMember = 200
	nextPromptTimeLayout           = "2006-01-02T15:04:05.000000000Z"
)

func canonicalNextPromptMember(memberID string) string {
	return strings.ToLower(strings.TrimSpace(memberID))
}

func nowNextPromptISO() string {
	return time.Now().UTC().Format(nextPromptTimeLayout)
}

func normalizeNextPromptTimestamp(ts string) string {
	trimmed := strings.TrimSpace(ts)
	if trimmed == "" {
		return ""
	}
	if parsed, err := time.Parse(time.RFC3339Nano, trimmed); err == nil {
		return parsed.UTC().Format(nextPromptTimeLayout)
	}
	return trimmed
}

// RecordNextPromptFeedback stores one implicit next-prompt reaction for memberID and trims older rows
// beyond maxNextPromptFeedbackPerMember.
func (s *Store) RecordNextPromptFeedback(fb model.NextPromptFeedback) (model.NextPromptFeedback, error) {
	member := canonicalNextPromptMember(fb.MemberID)
	if member == "" {
		return model.NextPromptFeedback{}, errors.New("memberId is required")
	}
	fb.MemberID = member
	if strings.TrimSpace(fb.ID) == "" {
		fb.ID = nextID("npf")
	}
	if strings.TrimSpace(fb.CreatedAt) == "" {
		fb.CreatedAt = nowNextPromptISO()
	} else {
		fb.CreatedAt = normalizeNextPromptTimestamp(fb.CreatedAt)
	}
	payload, err := json.Marshal(fb)
	if err != nil {
		return model.NextPromptFeedback{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec(`INSERT OR REPLACE INTO next_prompt_feedback
			(id, member_id, thread_id, project_id, outcome, created_at, payload)
			VALUES (?, ?, ?, ?, ?, ?, ?);`,
			fb.ID, fb.MemberID, fb.ThreadID, fb.ProjectID, string(fb.Outcome), fb.CreatedAt, string(payload)); err != nil {
			return err
		}
		_, err := tx.Exec(`DELETE FROM next_prompt_feedback
			WHERE member_id = ?
			  AND id NOT IN (
			    SELECT id FROM next_prompt_feedback
			    WHERE member_id = ?
			    ORDER BY created_at DESC, id DESC
			    LIMIT ?
			  );`,
			fb.MemberID, fb.MemberID, maxNextPromptFeedbackPerMember)
		return err
	}); err != nil {
		return model.NextPromptFeedback{}, err
	}
	return fb, nil
}

// ListNextPromptFeedback returns memberID's most recent feedback records, newest first.
func (s *Store) ListNextPromptFeedback(memberID string, limit int) []model.NextPromptFeedback {
	out := []model.NextPromptFeedback{}
	member := canonicalNextPromptMember(memberID)
	if member == "" {
		return out
	}
	if limit <= 0 || limit > maxNextPromptFeedbackPerMember {
		limit = maxNextPromptFeedbackPerMember
	}
	db := s.snapshotReadDB()
	if db == nil {
		return out
	}
	rows, err := db.Query(`SELECT payload FROM next_prompt_feedback
		WHERE member_id = ?
		ORDER BY created_at DESC, id DESC
		LIMIT ?;`, member, limit)
	if err != nil {
		log.Printf("store: list next_prompt_feedback %s: %v", member, err)
		return out
	}
	defer rows.Close()
	for rows.Next() {
		var payload string
		if err := rows.Scan(&payload); err != nil {
			continue
		}
		var fb model.NextPromptFeedback
		if err := json.Unmarshal([]byte(payload), &fb); err != nil {
			continue
		}
		out = append(out, fb)
	}
	return out
}

// CountNextPromptFeedbackSince returns how many feedback rows memberID has recorded strictly after since.
// An empty since counts all stored rows for memberID.
func (s *Store) CountNextPromptFeedbackSince(memberID, since string) int {
	member := canonicalNextPromptMember(memberID)
	if member == "" {
		return 0
	}
	db := s.snapshotReadDB()
	if db == nil {
		return 0
	}
	var count int
	var err error
	if strings.TrimSpace(since) == "" {
		err = db.QueryRow(`SELECT COUNT(*) FROM next_prompt_feedback WHERE member_id = ?;`, member).Scan(&count)
	} else {
		err = db.QueryRow(`SELECT COUNT(*) FROM next_prompt_feedback WHERE member_id = ? AND created_at > ?;`, member, normalizeNextPromptTimestamp(since)).Scan(&count)
	}
	if err != nil {
		log.Printf("store: count next_prompt_feedback %s: %v", member, err)
		return 0
	}
	return count
}

// GetNextPromptProfile returns the stored per-member next-prompt style profile, if any.
func (s *Store) GetNextPromptProfile(memberID string) (model.NextPromptProfile, bool) {
	member := canonicalNextPromptMember(memberID)
	if member == "" {
		return model.NextPromptProfile{}, false
	}
	db := s.snapshotReadDB()
	if db == nil {
		return model.NextPromptProfile{}, false
	}
	var payload string
	if err := db.QueryRow(`SELECT payload FROM next_prompt_profiles WHERE member_id = ?;`, member).Scan(&payload); err != nil {
		return model.NextPromptProfile{}, false
	}
	var profile model.NextPromptProfile
	if err := json.Unmarshal([]byte(payload), &profile); err != nil {
		return model.NextPromptProfile{}, false
	}
	return profile, true
}

// SaveNextPromptProfile persists the distilled per-member next-prompt profile.
func (s *Store) SaveNextPromptProfile(profile model.NextPromptProfile) (model.NextPromptProfile, error) {
	member := canonicalNextPromptMember(profile.MemberID)
	if member == "" {
		return model.NextPromptProfile{}, errors.New("memberId is required")
	}
	profile.MemberID = member
	if strings.TrimSpace(profile.UpdatedAt) == "" {
		profile.UpdatedAt = nowNextPromptISO()
	} else {
		profile.UpdatedAt = normalizeNextPromptTimestamp(profile.UpdatedAt)
	}
	payload, err := json.Marshal(profile)
	if err != nil {
		return model.NextPromptProfile{}, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err := s.runTx(func(tx *sql.Tx) error {
		_, err := tx.Exec(`INSERT OR REPLACE INTO next_prompt_profiles (member_id, updated_at, payload) VALUES (?, ?, ?);`,
			profile.MemberID, profile.UpdatedAt, string(payload))
		return err
	}); err != nil {
		return model.NextPromptProfile{}, err
	}
	return profile, nil
}
