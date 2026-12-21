package memory

import (
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"
	"unicode"

	_ "modernc.org/sqlite"
)

var (
	ErrNotFound      = errors.New("memory record not found")
	ErrLeaseMismatch = errors.New("memory job lease owner mismatch")
)

// ItemFilter filters memory_items queries.
type ItemFilter struct {
	Scope   Scope
	RepoKey string
	Status  ItemStatus
	Kind    ItemKind
	Pinned  *bool
	Query   string
	Limit   int
}

// Store owns the per-member local memory directory and dedicated SQLite WAL+FTS5 database.
// All DB operations use short transactions; external LLM calls MUST NEVER run while holding a DB tx.
type Store struct {
	root string
	db   *sql.DB
	mu   sync.Mutex
}

// OpenStore initializes the directory layout (0700) and opens memory.db (0600, WAL, FTS5).
func OpenStore(memRoot string) (*Store, error) {
	if strings.TrimSpace(memRoot) == "" {
		return nil, fmt.Errorf("memory root is required")
	}
	for _, dir := range []string{
		memRoot,
		filepath.Join(memRoot, "global"),
		filepath.Join(memRoot, "projects"),
		filepath.Join(memRoot, "rollout_summaries"),
		filepath.Join(memRoot, "notes"),
		filepath.Join(memRoot, "staging"),
		filepath.Join(memRoot, "snapshots"),
	} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("create memory dir %s: %w", dir, err)
		}
		_ = os.Chmod(dir, 0o700)
	}

	dbPath := filepath.Join(memRoot, "memory.db")
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open memory.db: %w", err)
	}
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	if err := applySQLitePragmas(db, []string{
		"PRAGMA busy_timeout=5000;",
		"PRAGMA journal_mode=WAL;",
		"PRAGMA synchronous=NORMAL;",
		"PRAGMA foreign_keys=ON;",
	}); err != nil {
		_ = db.Close()
		return nil, err
	}
	if err := execSQLiteWithBusyRetry(db, memorySQLiteSchema); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("init memory schema: %w", err)
	}
	if err := migrateMemoryItemsSchema(db); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("migrate memory schema: %w", err)
	}
	_ = os.Chmod(dbPath, 0o600)

	return &Store{root: memRoot, db: db}, nil
}

func isSQLiteBusyErr(err error) bool {
	if err == nil {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "sqlite_busy") ||
		strings.Contains(msg, "database is locked") ||
		strings.Contains(msg, "database table is locked")
}

func execSQLiteWithBusyRetry(db *sql.DB, query string) error {
	var lastErr error
	for attempt := 0; attempt < 12; attempt++ {
		if _, err := db.Exec(query); err == nil {
			return nil
		} else {
			lastErr = err
			if !isSQLiteBusyErr(err) {
				return err
			}
			time.Sleep(time.Duration(15*(attempt+1)) * time.Millisecond)
		}
	}
	return lastErr
}

func applySQLitePragmas(db *sql.DB, pragmas []string) error {
	for _, pragma := range pragmas {
		if err := execSQLiteWithBusyRetry(db, pragma); err != nil {
			return fmt.Errorf("apply pragma %q: %w", pragma, err)
		}
	}
	return nil
}

func migrateMemoryItemsSchema(db *sql.DB) error {
	rows, err := db.Query(`PRAGMA table_info(memory_items)`)
	if err != nil {
		return err
	}
	cols := make(map[string]bool)
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		cols[strings.ToLower(strings.TrimSpace(name))] = true
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return err
	}
	_ = rows.Close()

	if !cols["share_suggested"] {
		if _, err := db.Exec(`ALTER TABLE memory_items ADD COLUMN share_suggested INTEGER NOT NULL DEFAULT 0`); err != nil {
			return err
		}
	}
	if !cols["share_reason"] {
		if _, err := db.Exec(`ALTER TABLE memory_items ADD COLUMN share_reason TEXT NOT NULL DEFAULT ''`); err != nil {
			return err
		}
	}
	return nil
}

// Root returns the member's memory root directory.
func (s *Store) Root() string {
	return s.root
}

// Close closes the underlying SQLite database.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.db == nil {
		return nil
	}
	err := s.db.Close()
	s.db = nil
	return err
}

// Config loads the member's memory.config.json.
func (s *Store) LoadConfig() (Config, error) {
	return LoadConfig(s.root)
}

// SaveConfig atomically saves memory.config.json.
func (s *Store) SaveConfig(cfg Config) (Config, error) {
	return SaveConfig(s.root, cfg)
}

// --- Lease Job Queue (memory_jobs) ---

// ClaimJob atomically claims or re-acquires an expired/retryable job for leaseOwner.
// Returns (job, true, nil) if claimed, or (zero, false, nil) if currently held by another active lease.
func (s *Store) ClaimJob(jobType JobType, targetKey, leaseOwner string, ttl time.Duration, now time.Time) (MemoryJob, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	if ttl <= 0 {
		ttl = 5 * time.Minute
	}
	nowStr := now.UTC().Format(time.RFC3339Nano)
	expStr := now.UTC().Add(ttl).Format(time.RFC3339Nano)

	tx, err := s.db.Begin()
	if err != nil {
		return MemoryJob{}, false, err
	}
	defer func() { _ = tx.Rollback() }()

	var existing MemoryJob
	var leaseExpRaw, nextRetryRaw, updatedRaw string
	err = tx.QueryRow(`
		SELECT id, job_type, target_key, state, lease_owner, lease_expires_at, attempts, next_retry_at, last_error, updated_at
		FROM memory_jobs WHERE job_type = ? AND target_key = ?`,
		string(jobType), targetKey,
	).Scan(&existing.ID, &existing.JobType, &existing.TargetKey, &existing.State, &existing.LeaseOwner,
		&leaseExpRaw, &existing.Attempts, &nextRetryRaw, &existing.LastError, &updatedRaw)

	if err == nil {
		existing.LeaseExpiresAt = parseTimePtr(leaseExpRaw)
		existing.NextRetryAt = parseTimePtr(nextRetryRaw)
		existing.UpdatedAt = parseTimeVal(updatedRaw)

		if existing.State == JobRunning && existing.LeaseOwner != leaseOwner &&
			existing.LeaseExpiresAt != nil && existing.LeaseExpiresAt.After(now) {
			return existing, false, nil
		}
		if (existing.State == JobFailed || existing.State == JobDeferred) &&
			existing.NextRetryAt != nil && existing.NextRetryAt.After(now) {
			return existing, false, nil
		}
		attempts := existing.Attempts + 1
		if _, err := tx.Exec(`
			UPDATE memory_jobs
			SET state = ?, lease_owner = ?, lease_expires_at = ?, attempts = ?, next_retry_at = '', updated_at = ?
			WHERE id = ?`,
			string(JobRunning), leaseOwner, expStr, attempts, nowStr, existing.ID,
		); err != nil {
			return MemoryJob{}, false, err
		}
		if err := tx.Commit(); err != nil {
			return MemoryJob{}, false, err
		}
		existing.State = JobRunning
		existing.LeaseOwner = leaseOwner
		exp := now.UTC().Add(ttl)
		existing.LeaseExpiresAt = &exp
		existing.Attempts = attempts
		existing.NextRetryAt = nil
		existing.UpdatedAt = now.UTC()
		return existing, true, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return MemoryJob{}, false, err
	}

	id := newID("mjob")
	if _, err := tx.Exec(`
		INSERT INTO memory_jobs (id, job_type, target_key, state, lease_owner, lease_expires_at, attempts, next_retry_at, last_error, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, 1, '', '', ?)`,
		id, string(jobType), targetKey, string(JobRunning), leaseOwner, expStr, nowStr,
	); err != nil {
		return MemoryJob{}, false, err
	}
	if err := tx.Commit(); err != nil {
		return MemoryJob{}, false, err
	}
	exp := now.UTC().Add(ttl)
	return MemoryJob{
		ID:             id,
		JobType:        jobType,
		TargetKey:      targetKey,
		State:          JobRunning,
		LeaseOwner:     leaseOwner,
		LeaseExpiresAt: &exp,
		Attempts:       1,
		UpdatedAt:      now.UTC(),
	}, true, nil
}

// VerifyLease verifies that the job is still actively leased by leaseOwner.
func (s *Store) VerifyLease(jobID, leaseOwner string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	var owner, state string
	err := s.db.QueryRow(`SELECT lease_owner, state FROM memory_jobs WHERE id = ?`, jobID).Scan(&owner, &state)
	if errors.Is(err, sql.ErrNoRows) {
		return ErrNotFound
	}
	if err != nil {
		return err
	}
	if state != string(JobRunning) || owner != leaseOwner {
		return ErrLeaseMismatch
	}
	return nil
}

// CompleteJob marks a leased job done, verifying lease ownership first.
func (s *Store) CompleteJob(jobID, leaseOwner string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	res, err := s.db.Exec(`
		UPDATE memory_jobs
		SET state = ?, lease_owner = '', lease_expires_at = '', attempts = 0, next_retry_at = '', last_error = '', updated_at = ?
		WHERE id = ? AND lease_owner = ?`,
		string(JobDone), now.UTC().Format(time.RFC3339Nano), jobID, leaseOwner,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrLeaseMismatch
	}
	return nil
}

// FailJob marks a leased job failed with exponential backoff.
func (s *Store) FailJob(jobID, leaseOwner, errMsg string, backoff time.Duration, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if backoff <= 0 {
		backoff = 2 * time.Minute
	}
	nextRetry := now.UTC().Add(backoff).Format(time.RFC3339Nano)
	res, err := s.db.Exec(`
		UPDATE memory_jobs
		SET state = ?, lease_owner = '', lease_expires_at = '', next_retry_at = ?, last_error = ?, updated_at = ?
		WHERE id = ? AND lease_owner = ?`,
		string(JobFailed), nextRetry, errMsg, now.UTC().Format(time.RFC3339Nano), jobID, leaseOwner,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrLeaseMismatch
	}
	return nil
}

// DeferJob marks a leased job deferred (e.g. agy_quota_low) without treating it as a hard failure.
func (s *Store) DeferJob(jobID, leaseOwner, reason string, retryAfter time.Duration, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if retryAfter <= 0 {
		retryAfter = 10 * time.Minute
	}
	nextRetry := now.UTC().Add(retryAfter).Format(time.RFC3339Nano)
	res, err := s.db.Exec(`
		UPDATE memory_jobs
		SET state = ?, lease_owner = '', lease_expires_at = '', next_retry_at = ?, last_error = ?, updated_at = ?
		WHERE id = ? AND lease_owner = ?`,
		string(JobDeferred), nextRetry, reason, now.UTC().Format(time.RFC3339Nano), jobID, leaseOwner,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrLeaseMismatch
	}
	return nil
}

// ActiveJobCount returns the number of currently running jobs of the given type.
func (s *Store) ActiveJobCount(jobType JobType, now time.Time) int {
	s.mu.Lock()
	defer s.mu.Unlock()
	var count int
	_ = s.db.QueryRow(`
		SELECT COUNT(*) FROM memory_jobs
		WHERE job_type = ? AND state = 'running' AND lease_expires_at > ?`,
		string(jobType), now.UTC().Format(time.RFC3339Nano),
	).Scan(&count)
	return count
}

// --- Watermarks ---

func (s *Store) GetWatermark(threadID string) (MemoryWatermark, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var wm MemoryWatermark
	var msgAtRaw, updatedRaw string
	err := s.db.QueryRow(`
		SELECT thread_id, repo_key, last_extracted_seq, last_extracted_msg_at, last_hash, extract_count, skipped_reason, updated_at
		FROM memory_watermarks WHERE thread_id = ?`, threadID,
	).Scan(&wm.ThreadID, &wm.RepoKey, &wm.LastExtractedSeq, &msgAtRaw, &wm.LastHash, &wm.ExtractCount, &wm.SkippedReason, &updatedRaw)
	if errors.Is(err, sql.ErrNoRows) {
		return MemoryWatermark{}, false, nil
	}
	if err != nil {
		return MemoryWatermark{}, false, err
	}
	wm.LastExtractedMsgAt = parseTimePtr(msgAtRaw)
	wm.UpdatedAt = parseTimeVal(updatedRaw)
	return wm, true, nil
}

func (s *Store) UpsertWatermark(wm MemoryWatermark) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if wm.UpdatedAt.IsZero() {
		wm.UpdatedAt = time.Now().UTC()
	}
	_, err := s.db.Exec(`
		INSERT INTO memory_watermarks (thread_id, repo_key, last_extracted_seq, last_extracted_msg_at, last_hash, extract_count, skipped_reason, updated_at)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(thread_id) DO UPDATE SET
			repo_key = excluded.repo_key,
			last_extracted_seq = excluded.last_extracted_seq,
			last_extracted_msg_at = excluded.last_extracted_msg_at,
			last_hash = excluded.last_hash,
			extract_count = excluded.extract_count,
			skipped_reason = excluded.skipped_reason,
			updated_at = excluded.updated_at`,
		wm.ThreadID, wm.RepoKey, wm.LastExtractedSeq, formatTimePtr(wm.LastExtractedMsgAt),
		wm.LastHash, wm.ExtractCount, wm.SkippedReason, wm.UpdatedAt.UTC().Format(time.RFC3339Nano),
	)
	return err
}

// --- Stage 1 Outputs ---

func (s *Store) SaveStage1Output(out Stage1Output) (Stage1Output, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if out.ID == "" {
		out.ID = newID("s1")
	}
	if out.CreatedAt.IsZero() {
		out.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.Exec(`
		INSERT INTO stage1_outputs (id, thread_id, repo_key, seq_from, seq_to, slug, rollout_summary, raw_json, model_used, tokens_in, tokens_out, created_at, consolidated_run_id)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		out.ID, out.ThreadID, out.RepoKey, out.SeqFrom, out.SeqTo, out.Slug,
		out.RolloutSummary, out.RawJSON, out.ModelUsed, out.TokensIn, out.TokensOut,
		out.CreatedAt.UTC().Format(time.RFC3339Nano), out.ConsolidatedRunID,
	)
	return out, err
}

func (s *Store) ListUnconsolidatedStage1(limit int) ([]Stage1Output, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if limit <= 0 {
		limit = 24
	}
	rows, err := s.db.Query(`
		SELECT id, thread_id, repo_key, seq_from, seq_to, slug, rollout_summary, raw_json, model_used, tokens_in, tokens_out, created_at, consolidated_run_id
		FROM stage1_outputs
		WHERE consolidated_run_id = ''
		ORDER BY created_at ASC
		LIMIT ?`, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var list []Stage1Output
	for rows.Next() {
		var o Stage1Output
		var createdRaw string
		if err := rows.Scan(&o.ID, &o.ThreadID, &o.RepoKey, &o.SeqFrom, &o.SeqTo, &o.Slug,
			&o.RolloutSummary, &o.RawJSON, &o.ModelUsed, &o.TokensIn, &o.TokensOut, &createdRaw, &o.ConsolidatedRunID); err != nil {
			return nil, err
		}
		o.CreatedAt = parseTimeVal(createdRaw)
		list = append(list, o)
	}
	return list, rows.Err()
}

func (s *Store) CountUnconsolidatedStage1() (int, *time.Time, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var count int
	var oldest sql.NullString
	err := s.db.QueryRow(`SELECT COUNT(*), MIN(created_at) FROM stage1_outputs WHERE consolidated_run_id = ''`).Scan(&count, &oldest)
	if err != nil {
		return 0, nil, err
	}
	var oldestPtr *time.Time
	if oldest.Valid && oldest.String != "" {
		oldestPtr = parseTimePtr(oldest.String)
	}
	return count, oldestPtr, nil
}

func (s *Store) MarkStage1Consolidated(ids []string, runID string) error {
	if len(ids) == 0 {
		return nil
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	stmt, err := tx.Prepare(`UPDATE stage1_outputs SET consolidated_run_id = ? WHERE id = ?`)
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, id := range ids {
		if _, err := stmt.Exec(runID, id); err != nil {
			return err
		}
	}
	return tx.Commit()
}

// --- Memory Items & FTS5 ---

func (s *Store) UpsertItem(it MemoryItem) (MemoryItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UTC()
	if it.ID == "" {
		it.ID = newID("mem")
	}
	if it.Scope == "" {
		if it.RepoKey != "" {
			it.Scope = ScopeProject
		} else {
			it.Scope = ScopeGlobal
		}
	}
	if it.Scope == ScopeGlobal {
		it.RepoKey = ""
	}
	if it.Kind == "" {
		it.Kind = KindFact
	}
	if it.Stability == "" {
		it.Stability = StabilityDurable
	}
	if it.Source == "" {
		it.Source = SourceManual
	}
	if it.Status == "" {
		it.Status = StatusActive
	}
	if it.Confidence <= 0 {
		it.Confidence = 0.85
	}
	if it.ConfirmCount <= 0 {
		it.ConfirmCount = 1
	}
	if it.FirstSeenAt.IsZero() {
		it.FirstSeenAt = now
	}
	if it.LastConfirmedAt.IsZero() {
		it.LastConfirmedAt = now
	}
	if it.UpdatedAt.IsZero() {
		it.UpdatedAt = now
	}
	if it.ObservedDate == "" {
		it.ObservedDate = now.Format("2006-01-02")
	}

	// Enforce 2nd-pass redaction on persisted titles & contents.
	it.Title, _ = RedactSecrets(strings.TrimSpace(it.Title))
	it.Content, _ = RedactSecrets(strings.TrimSpace(it.Content))
	it.EvidenceQuote, _ = RedactSecrets(strings.TrimSpace(it.EvidenceQuote))
	it.ShareReason, _ = RedactSecrets(strings.TrimSpace(it.ShareReason))

	entitiesJSON, _ := json.Marshal(it.Entities)
	if len(it.Entities) == 0 {
		entitiesJSON = []byte("[]")
	}

	tx, err := s.db.Begin()
	if err != nil {
		return it, err
	}
	defer func() { _ = tx.Rollback() }()

	if _, err := tx.Exec(`
		INSERT INTO memory_items (
			id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
			superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
			first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
			share_suggested, share_reason
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
		ON CONFLICT(id) DO UPDATE SET
			scope = excluded.scope,
			repo_key = excluded.repo_key,
			kind = excluded.kind,
			title = excluded.title,
			content = excluded.content,
			confidence = excluded.confidence,
			stability = excluded.stability,
			source = excluded.source,
			pinned = excluded.pinned,
			status = excluded.status,
			superseded_by = excluded.superseded_by,
			entities_json = excluded.entities_json,
			evidence_quote = excluded.evidence_quote,
			source_thread_id = excluded.source_thread_id,
			source_msg_seq = excluded.source_msg_seq,
			observed_date = excluded.observed_date,
			last_confirmed_at = excluded.last_confirmed_at,
			confirm_count = excluded.confirm_count,
			usage_count = excluded.usage_count,
			last_used_at = excluded.last_used_at,
			updated_at = excluded.updated_at,
			suggested_prune = excluded.suggested_prune,
			share_suggested = excluded.share_suggested,
			share_reason = excluded.share_reason`,
		it.ID, string(it.Scope), it.RepoKey, string(it.Kind), it.Title, it.Content,
		it.Confidence, string(it.Stability), string(it.Source), boolToInt(it.Pinned), string(it.Status),
		it.SupersededBy, string(entitiesJSON), it.EvidenceQuote, it.SourceThreadID, it.SourceMsgSeq,
		it.ObservedDate, it.FirstSeenAt.UTC().Format(time.RFC3339Nano),
		it.LastConfirmedAt.UTC().Format(time.RFC3339Nano), it.ConfirmCount, it.UsageCount,
		formatTimePtr(it.LastUsedAt), it.UpdatedAt.UTC().Format(time.RFC3339Nano), it.SuggestedPrune,
		boolToInt(it.ShareSuggested), it.ShareReason,
	); err != nil {
		return it, err
	}

	if err := syncItemFTSTx(tx, it); err != nil {
		return it, err
	}
	if err := tx.Commit(); err != nil {
		return it, err
	}

	// Keep manual/pinned ad-hoc note mirrored under notes/<id>.md for human inspection.
	if it.Source == SourceManual || it.Pinned {
		_ = s.WriteNote(it)
	}
	return it, nil
}

func syncItemFTSTx(tx *sql.Tx, it MemoryItem) error {
	if _, err := tx.Exec(`DELETE FROM memory_items_fts WHERE id = ?`, it.ID); err != nil {
		return err
	}
	if it.Status == StatusForgotten {
		return nil
	}
	entitiesText := strings.Join(it.Entities, " ")
	_, err := tx.Exec(`
		INSERT INTO memory_items_fts (id, scope, repo_key, title, content, entities)
		VALUES (?, ?, ?, ?, ?, ?)`,
		it.ID, string(it.Scope), it.RepoKey, it.Title, it.Content, entitiesText,
	)
	return err
}

func (s *Store) GetItem(id string) (MemoryItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	row := s.db.QueryRow(`
		SELECT id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
		       superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
		       first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
		       share_suggested, share_reason
		FROM memory_items WHERE id = ?`, id)
	it, err := scanMemoryItem(row)
	if errors.Is(err, sql.ErrNoRows) {
		return MemoryItem{}, ErrNotFound
	}
	return it, err
}

func (s *Store) ListItems(f ItemFilter) ([]MemoryItem, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	var conds []string
	var args []any
	if f.Scope != "" {
		conds = append(conds, "scope = ?")
		args = append(args, string(f.Scope))
	}
	if f.RepoKey != "" {
		conds = append(conds, "repo_key = ?")
		args = append(args, f.RepoKey)
	}
	if f.Status != "" {
		conds = append(conds, "status = ?")
		args = append(args, string(f.Status))
	}
	if f.Kind != "" {
		conds = append(conds, "kind = ?")
		args = append(args, string(f.Kind))
	}
	if f.Pinned != nil {
		conds = append(conds, "pinned = ?")
		args = append(args, boolToInt(*f.Pinned))
	}
	if q := strings.TrimSpace(f.Query); q != "" {
		like := "%" + strings.ToLower(q) + "%"
		conds = append(conds, "(lower(title) LIKE ? OR lower(content) LIKE ? OR lower(entities_json) LIKE ?)")
		args = append(args, like, like, like)
	}

	query := `
		SELECT id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
		       superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
		       first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
		       share_suggested, share_reason
		FROM memory_items`
	if len(conds) > 0 {
		query += " WHERE " + strings.Join(conds, " AND ")
	}
	query += " ORDER BY pinned DESC, updated_at DESC"
	if f.Limit > 0 {
		query += fmt.Sprintf(" LIMIT %d", f.Limit)
	}

	rows, err := s.db.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var list []MemoryItem
	for rows.Next() {
		it, err := scanMemoryItem(rows)
		if err != nil {
			return nil, err
		}
		list = append(list, it)
	}
	return list, rows.Err()
}

// SearchItems performs FTS5 BM25 search with Korean/substring LIKE fallback and recency/usage reranking.
func (s *Store) SearchItems(query string, scope Scope, repoKey string, kind ItemKind, includeArchived bool, limit int) ([]SearchResult, error) {
	if limit <= 0 {
		limit = 10
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UTC()
	seen := make(map[string]SearchResult)

	ftsQ := buildFTSQuery(query)
	if ftsQ != "" {
		rows, err := s.db.Query(`
			SELECT m.id, m.scope, m.repo_key, m.kind, m.title, m.content, m.confidence, m.stability, m.source,
			       m.pinned, m.status, m.superseded_by, m.entities_json, m.evidence_quote, m.source_thread_id,
			       m.source_msg_seq, m.observed_date, m.first_seen_at, m.last_confirmed_at, m.confirm_count,
			       m.usage_count, m.last_used_at, m.updated_at, m.suggested_prune, m.share_suggested, m.share_reason,
			       bm25(memory_items_fts)
			FROM memory_items_fts
			JOIN memory_items m ON m.id = memory_items_fts.id
			WHERE memory_items_fts MATCH ?
			ORDER BY bm25(memory_items_fts) ASC
			LIMIT ?`, ftsQ, limit*3,
		)
		if err == nil {
			for rows.Next() {
				var it MemoryItem
				var bm25Val float64
				var entitiesRaw, firstRaw, lastConfRaw, lastUsedRaw, updatedRaw string
				var pinnedInt, shareSuggestedInt int
				if scanErr := rows.Scan(
					&it.ID, &it.Scope, &it.RepoKey, &it.Kind, &it.Title, &it.Content, &it.Confidence,
					&it.Stability, &it.Source, &pinnedInt, &it.Status, &it.SupersededBy, &entitiesRaw,
					&it.EvidenceQuote, &it.SourceThreadID, &it.SourceMsgSeq, &it.ObservedDate,
					&firstRaw, &lastConfRaw, &it.ConfirmCount, &it.UsageCount, &lastUsedRaw, &updatedRaw,
					&it.SuggestedPrune, &shareSuggestedInt, &it.ShareReason, &bm25Val,
				); scanErr != nil {
					continue
				}
				hydrateScannedItem(&it, pinnedInt, shareSuggestedInt, entitiesRaw, firstRaw, lastConfRaw, lastUsedRaw, updatedRaw)
				if !matchesSearchFilter(it, scope, repoKey, kind, includeArchived) {
					continue
				}
				// SQLite bm25() returns negative scores where more negative = better match.
				rel := math.Abs(bm25Val) + 1.0
				score := rel*3.0 + ScoreItem(it, now)*0.15
				itCopy := it
				seen[it.ID] = SearchResult{Item: &itCopy, Score: score, Snippet: it.Content}
			}
			_ = rows.Close()
		}
	}

	// Substring fallback (crucial for Korean agglutinative morphology and partial identifiers).
	tokens := extractSearchTokens(query)
	if len(tokens) > 0 && len(seen) < limit {
		var likeConds []string
		var args []any
		for _, tok := range tokens {
			p := "%" + tok + "%"
			likeConds = append(likeConds, "(lower(title) LIKE ? OR lower(content) LIKE ? OR lower(entities_json) LIKE ?)")
			args = append(args, p, p, p)
		}
		sqlStr := `
			SELECT id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
			       superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
			       first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
			       share_suggested, share_reason
			FROM memory_items WHERE (` + strings.Join(likeConds, " OR ") + `) LIMIT ?`
		args = append(args, limit*4)
		if rows, err := s.db.Query(sqlStr, args...); err == nil {
			for rows.Next() {
				it, err := scanMemoryItem(rows)
				if err != nil {
					continue
				}
				if _, exists := seen[it.ID]; exists {
					continue
				}
				if !matchesSearchFilter(it, scope, repoKey, kind, includeArchived) {
					continue
				}
				hits := 0
				hay := strings.ToLower(it.Title + " " + it.Content + " " + strings.Join(it.Entities, " "))
				for _, tok := range tokens {
					if strings.Contains(hay, tok) {
						hits++
					}
				}
				score := float64(hits)*1.5 + ScoreItem(it, now)*0.15
				itCopy := it
				seen[it.ID] = SearchResult{Item: &itCopy, Score: score, Snippet: it.Content}
			}
			_ = rows.Close()
		}
	}

	results := make([]SearchResult, 0, len(seen))
	for _, r := range seen {
		results = append(results, r)
	}
	sort.Slice(results, func(i, j int) bool {
		if math.Abs(results[i].Score-results[j].Score) > 1e-9 {
			return results[i].Score > results[j].Score
		}
		return results[i].Item.ID < results[j].Item.ID
	})
	if len(results) > limit {
		results = results[:limit]
	}
	return results, nil
}

func matchesSearchFilter(it MemoryItem, scope Scope, repoKey string, kind ItemKind, includeArchived bool) bool {
	if it.Status == StatusForgotten || it.Status == StatusSuperseded {
		return false
	}
	if !includeArchived && it.Status == StatusArchived {
		return false
	}
	if scope != "" && it.Scope != scope {
		return false
	}
	if repoKey != "" && it.Scope == ScopeProject && it.RepoKey != repoKey {
		return false
	}
	if kind != "" && it.Kind != kind {
		return false
	}
	return true
}

func (s *Store) ForgetItem(id string, now time.Time) error {
	return s.setItemStatus(id, StatusForgotten, "", now)
}

func (s *Store) RestoreItem(id string, now time.Time) error {
	return s.setItemStatus(id, StatusActive, "", now)
}

func (s *Store) ArchiveItem(id string, now time.Time) error {
	return s.setItemStatus(id, StatusArchived, "", now)
}

func (s *Store) SupersedeItem(oldID, newID string, now time.Time) error {
	return s.setItemStatus(oldID, StatusSuperseded, newID, now)
}

func (s *Store) setItemStatus(id string, status ItemStatus, supersededBy string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	res, err := tx.Exec(`
		UPDATE memory_items
		SET status = ?, superseded_by = CASE WHEN ? != '' THEN ? ELSE superseded_by END, updated_at = ?
		WHERE id = ?`,
		string(status), supersededBy, supersededBy, now.UTC().Format(time.RFC3339Nano), id,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	if status == StatusForgotten {
		_, _ = tx.Exec(`DELETE FROM memory_items_fts WHERE id = ?`, id)
	} else {
		row := tx.QueryRow(`
			SELECT id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
			       superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
			       first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
			       share_suggested, share_reason
			FROM memory_items WHERE id = ?`, id)
		if it, err := scanMemoryItem(row); err == nil {
			_ = syncItemFTSTx(tx, it)
		}
	}
	return tx.Commit()
}

func (s *Store) ConfirmItem(id string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	res, err := s.db.Exec(`
		UPDATE memory_items
		SET confirm_count = confirm_count + 1, last_confirmed_at = ?, updated_at = ?, status = 'active'
		WHERE id = ?`,
		now.UTC().Format(time.RFC3339Nano), now.UTC().Format(time.RFC3339Nano), id,
	)
	if err != nil {
		return err
	}
	n, _ := res.RowsAffected()
	if n == 0 {
		return ErrNotFound
	}
	return nil
}

func (s *Store) SetSuggestedPrune(id, reason string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	_, err := s.db.Exec(`UPDATE memory_items SET suggested_prune = ?, updated_at = ? WHERE id = ?`,
		reason, now.UTC().Format(time.RFC3339Nano), id)
	return err
}

// SyncPersonalItems performs a last-write-wins (by UpdatedAt) merge of incoming personal memory_items
// and returns the delta of DB items with UpdatedAt > sinceUpdatedAt (including StatusForgotten tombstones).
// It enforces 2-pass secret redaction, skips prompt-injection payloads, preserves forgotten tombstones so
// deleted items stay deleted, and NEVER touches rollout_summaries or stage1_outputs.
func (s *Store) SyncPersonalItems(incoming []MemoryItem, sinceUpdatedAt *time.Time) (PersonalSyncResult, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	now := time.Now().UTC()
	res := PersonalSyncResult{
		ServerTime: now,
		Items:      []MemoryItem{},
	}

	tx, err := s.db.Begin()
	if err != nil {
		return res, err
	}
	defer func() { _ = tx.Rollback() }()

	for _, inc := range incoming {
		inc.ID = strings.TrimSpace(inc.ID)
		if inc.ID == "" {
			res.Skipped++
			continue
		}
		if inc.UpdatedAt.IsZero() {
			inc.UpdatedAt = now
		} else {
			inc.UpdatedAt = inc.UpdatedAt.UTC()
		}
		if inc.Status == "" {
			inc.Status = StatusActive
		}

		// 2-pass secret redaction (defensive idempotent pass).
		inc.Title, _ = RedactSecrets(strings.TrimSpace(inc.Title))
		inc.Title, _ = RedactSecrets(inc.Title)
		inc.Content, _ = RedactSecrets(strings.TrimSpace(inc.Content))
		inc.Content, _ = RedactSecrets(inc.Content)
		inc.EvidenceQuote, _ = RedactSecrets(strings.TrimSpace(inc.EvidenceQuote))
		inc.EvidenceQuote, _ = RedactSecrets(inc.EvidenceQuote)
		inc.ShareReason, _ = RedactSecrets(strings.TrimSpace(inc.ShareReason))
		inc.ShareReason, _ = RedactSecrets(inc.ShareReason)

		if inc.Status != StatusForgotten {
			if inc.Title == "" && inc.Content == "" {
				res.Skipped++
				continue
			}
			if injected, _ := DetectPromptInjection(inc.Title, inc.Content, inc.EvidenceQuote); injected {
				res.Skipped++
				continue
			}
			if IsRedactedCoreValue(inc.Title, inc.Content) {
				res.Skipped++
				continue
			}
		}

		var existingStatusRaw, existingUpdatedRaw string
		err := tx.QueryRow(`SELECT status, updated_at FROM memory_items WHERE id = ?`, inc.ID).Scan(&existingStatusRaw, &existingUpdatedRaw)
		if err == nil {
			existingStatus := ItemStatus(existingStatusRaw)
			existingUpdated := parseTimeVal(existingUpdatedRaw)
			// Honor forgotten tombstone so deleted items stay deleted across offline syncs.
			if existingStatus == StatusForgotten && inc.Status != StatusForgotten {
				res.Skipped++
				continue
			}
			if !inc.UpdatedAt.After(existingUpdated) {
				res.Skipped++
				continue
			}
		} else if !errors.Is(err, sql.ErrNoRows) {
			return res, err
		}

		if inc.Scope == "" {
			if inc.RepoKey != "" {
				inc.Scope = ScopeProject
			} else {
				inc.Scope = ScopeGlobal
			}
		}
		if inc.Scope == ScopeGlobal {
			inc.RepoKey = ""
		}
		if inc.Kind == "" {
			inc.Kind = KindFact
		} else {
			inc.Kind = normalizeItemKind(inc.Kind)
		}
		if inc.Stability == "" {
			inc.Stability = StabilityDurable
		}
		if inc.Source == "" {
			inc.Source = SourceManual
		}
		if inc.Confidence <= 0 {
			inc.Confidence = 0.85
		}
		if inc.ConfirmCount <= 0 {
			inc.ConfirmCount = 1
		}
		if inc.FirstSeenAt.IsZero() {
			inc.FirstSeenAt = inc.UpdatedAt
		}
		if inc.LastConfirmedAt.IsZero() {
			inc.LastConfirmedAt = inc.UpdatedAt
		}
		if inc.ObservedDate == "" {
			inc.ObservedDate = inc.UpdatedAt.Format("2006-01-02")
		}
		entitiesJSON, _ := json.Marshal(inc.Entities)
		if len(inc.Entities) == 0 {
			entitiesJSON = []byte("[]")
		}

		if _, err := tx.Exec(`
			INSERT INTO memory_items (
				id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
				superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
				first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
				share_suggested, share_reason
			) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
			ON CONFLICT(id) DO UPDATE SET
				scope = excluded.scope,
				repo_key = excluded.repo_key,
				kind = excluded.kind,
				title = excluded.title,
				content = excluded.content,
				confidence = excluded.confidence,
				stability = excluded.stability,
				source = excluded.source,
				pinned = excluded.pinned,
				status = excluded.status,
				superseded_by = excluded.superseded_by,
				entities_json = excluded.entities_json,
				evidence_quote = excluded.evidence_quote,
				source_thread_id = excluded.source_thread_id,
				source_msg_seq = excluded.source_msg_seq,
				observed_date = excluded.observed_date,
				last_confirmed_at = excluded.last_confirmed_at,
				confirm_count = excluded.confirm_count,
				usage_count = excluded.usage_count,
				last_used_at = excluded.last_used_at,
				updated_at = excluded.updated_at,
				suggested_prune = excluded.suggested_prune,
				share_suggested = excluded.share_suggested,
				share_reason = excluded.share_reason`,
			inc.ID, string(inc.Scope), inc.RepoKey, string(inc.Kind), inc.Title, inc.Content,
			inc.Confidence, string(inc.Stability), string(inc.Source), boolToInt(inc.Pinned), string(inc.Status),
			inc.SupersededBy, string(entitiesJSON), inc.EvidenceQuote, inc.SourceThreadID, inc.SourceMsgSeq,
			inc.ObservedDate, inc.FirstSeenAt.UTC().Format(time.RFC3339Nano),
			inc.LastConfirmedAt.UTC().Format(time.RFC3339Nano), inc.ConfirmCount, inc.UsageCount,
			formatTimePtr(inc.LastUsedAt), inc.UpdatedAt.UTC().Format(time.RFC3339Nano), inc.SuggestedPrune,
			boolToInt(inc.ShareSuggested), inc.ShareReason,
		); err != nil {
			return res, err
		}
		if err := syncItemFTSTx(tx, inc); err != nil {
			return res, err
		}
		res.Applied++
	}

	// Read delta inside the same snapshot using exact time.Time comparison (avoids RFC3339Nano lexicographic pitfalls).
	rows, err := tx.Query(`
		SELECT id, scope, repo_key, kind, title, content, confidence, stability, source, pinned, status,
		       superseded_by, entities_json, evidence_quote, source_thread_id, source_msg_seq, observed_date,
		       first_seen_at, last_confirmed_at, confirm_count, usage_count, last_used_at, updated_at, suggested_prune,
		       share_suggested, share_reason
		FROM memory_items`)
	if err != nil {
		return res, err
	}
	var sinceUTC time.Time
	hasSince := sinceUpdatedAt != nil && !sinceUpdatedAt.IsZero()
	if hasSince {
		sinceUTC = sinceUpdatedAt.UTC()
	}
	for rows.Next() {
		it, scanErr := scanMemoryItem(rows)
		if scanErr != nil {
			_ = rows.Close()
			return res, scanErr
		}
		if hasSince && !it.UpdatedAt.After(sinceUTC) {
			continue
		}
		res.Items = append(res.Items, it)
	}
	if err := rows.Err(); err != nil {
		_ = rows.Close()
		return res, err
	}
	_ = rows.Close()

	if err := tx.Commit(); err != nil {
		return res, err
	}

	sort.Slice(res.Items, func(i, j int) bool {
		if !res.Items[i].UpdatedAt.Equal(res.Items[j].UpdatedAt) {
			return res.Items[i].UpdatedAt.Before(res.Items[j].UpdatedAt)
		}
		return res.Items[i].ID < res.Items[j].ID
	})
	return res, nil
}

// RecordCitation bumps usage_count/last_used_at and appends an audit row in memory_citations.
func (s *Store) RecordCitation(itemID, threadID, toolName, query string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	ts := now.UTC().Format(time.RFC3339Nano)
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	if _, err := tx.Exec(`
		UPDATE memory_items SET usage_count = usage_count + 1, last_used_at = ? WHERE id = ?`,
		ts, itemID,
	); err != nil {
		return err
	}
	if _, err := tx.Exec(`
		INSERT INTO memory_citations (id, item_id, thread_id, tool_name, query, cited_at)
		VALUES (?, ?, ?, ?, ?, ?)`,
		newID("cit"), itemID, threadID, toolName, query, ts,
	); err != nil {
		return err
	}
	return tx.Commit()
}

// --- Rollout Summaries ---

func (s *Store) SaveRolloutSummary(r RolloutSummary, markdownContent string) error {
	if r.ThreadID == "" {
		return fmt.Errorf("threadId required")
	}
	slug := CanonicalKey(r.Slug)
	if slug == "" || slug == "default" {
		slug = "session"
	}
	fileName := fmt.Sprintf("%s-%s.md", CanonicalKey(r.ThreadID), slug)
	path := filepath.Join(s.root, "rollout_summaries", fileName)

	cleanSummary, _ := RedactSecrets(strings.TrimSpace(r.RolloutSummary))
	cleanBody, _ := RedactSecrets(strings.TrimSpace(markdownContent))
	if cleanBody == "" {
		cleanBody = fmt.Sprintf("# %s\n\n- threadId: `%s`\n- repoKey: `%s`\n- updatedAt: `%s`\n\n%s\n",
			slug, r.ThreadID, r.RepoKey, time.Now().UTC().Format(time.RFC3339), cleanSummary)
	}
	if err := writeFileAtomic(path, []byte(cleanBody+"\n"), 0o600); err != nil {
		return err
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	_, _ = tx.Exec(`DELETE FROM memory_rollouts_fts WHERE thread_id = ?`, r.ThreadID)
	if _, err := tx.Exec(`
		INSERT INTO memory_rollouts_fts (thread_id, repo_key, slug, rollout_summary)
		VALUES (?, ?, ?, ?)`,
		r.ThreadID, r.RepoKey, fileName, cleanSummary,
	); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) SearchRollouts(query, repoKey string, limit int) ([]SearchResult, error) {
	if limit <= 0 {
		limit = 5
	}
	s.mu.Lock()
	defer s.mu.Unlock()

	ftsQ := buildFTSQuery(query)
	if ftsQ == "" {
		return nil, nil
	}
	rows, err := s.db.Query(`
		SELECT thread_id, repo_key, slug, rollout_summary, bm25(memory_rollouts_fts)
		FROM memory_rollouts_fts
		WHERE memory_rollouts_fts MATCH ?
		ORDER BY bm25(memory_rollouts_fts) ASC
		LIMIT ?`, ftsQ, limit*2,
	)
	if err != nil {
		return nil, nil
	}
	defer rows.Close()

	var out []SearchResult
	for rows.Next() {
		var r RolloutSummary
		var bm25Val float64
		if err := rows.Scan(&r.ThreadID, &r.RepoKey, &r.FileName, &r.RolloutSummary, &bm25Val); err != nil {
			continue
		}
		if repoKey != "" && r.RepoKey != "" && r.RepoKey != repoKey {
			continue
		}
		r.Slug = strings.TrimSuffix(r.FileName, ".md")
		rCopy := r
		out = append(out, SearchResult{
			Rollout: &rCopy,
			Score:   math.Abs(bm25Val) + 1.0,
			Snippet: r.RolloutSummary,
		})
		if len(out) >= limit {
			break
		}
	}
	return out, nil
}

func (s *Store) ListRollouts(repoKey string, limit int) ([]RolloutSummary, error) {
	if limit <= 0 {
		limit = 50
	}
	dir := filepath.Join(s.root, "rollout_summaries")
	entries, err := os.ReadDir(dir)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return []RolloutSummary{}, nil
		}
		return nil, err
	}

	// Build metadata index from FTS table for repoKey & threadID lookup.
	s.mu.Lock()
	meta := make(map[string]RolloutSummary)
	if rows, qErr := s.db.Query(`SELECT thread_id, repo_key, slug, rollout_summary FROM memory_rollouts_fts`); qErr == nil {
		for rows.Next() {
			var r RolloutSummary
			if rows.Scan(&r.ThreadID, &r.RepoKey, &r.FileName, &r.RolloutSummary) == nil {
				meta[r.FileName] = r
			}
		}
		_ = rows.Close()
	}
	s.mu.Unlock()

	var list []RolloutSummary
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".md") {
			continue
		}
		info, _ := e.Info()
		r := meta[e.Name()]
		r.FileName = e.Name()
		r.Slug = strings.TrimSuffix(e.Name(), ".md")
		if info != nil {
			r.UpdatedAt = info.ModTime().UTC()
		}
		if repoKey != "" && r.RepoKey != repoKey {
			continue
		}
		list = append(list, r)
	}
	sort.Slice(list, func(i, j int) bool {
		return list[i].UpdatedAt.After(list[j].UpdatedAt)
	})
	if len(list) > limit {
		list = list[:limit]
	}
	return list, nil
}

func (s *Store) ReadRollout(slugOrFile string) (RolloutSummary, error) {
	name := filepath.Base(strings.TrimSpace(slugOrFile))
	if name == "" || name == "." || name == ".." {
		return RolloutSummary{}, ErrNotFound
	}
	if !strings.HasSuffix(name, ".md") {
		name += ".md"
	}
	path := filepath.Join(s.root, "rollout_summaries", name)
	raw, err := os.ReadFile(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return RolloutSummary{}, ErrNotFound
		}
		return RolloutSummary{}, err
	}
	info, _ := os.Stat(path)
	var updated time.Time
	if info != nil {
		updated = info.ModTime().UTC()
	}
	return RolloutSummary{
		FileName: name,
		Slug:     strings.TrimSuffix(name, ".md"),
		Content:  string(raw),
		UpdatedAt: updated,
	}, nil
}

// --- Runs ---

func (s *Store) RecordRun(run MemoryRun) (MemoryRun, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if run.ID == "" {
		run.ID = newID("mrun")
	}
	if run.CreatedAt.IsZero() {
		run.CreatedAt = time.Now().UTC()
	}
	_, err := s.db.Exec(`
		INSERT INTO memory_runs (
			id, phase, model_id, reasoning_effort, routed_account, input_count,
			tokens_in, tokens_out, duration_ms, budget_retried, budget_fallback,
			status, error, snapshot_dir, created_at
		) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
		run.ID, run.Phase, run.ModelID, run.ReasoningEffort, run.RoutedAccount, run.InputCount,
		run.TokensIn, run.TokensOut, run.DurationMS, boolToInt(run.BudgetRetried), boolToInt(run.BudgetFallback),
		run.Status, run.Error, run.SnapshotDir, run.CreatedAt.UTC().Format(time.RFC3339Nano),
	)
	return run, err
}

func (s *Store) ListRuns(limit int) ([]MemoryRun, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if limit <= 0 {
		limit = 30
	}
	rows, err := s.db.Query(`
		SELECT id, phase, model_id, reasoning_effort, routed_account, input_count,
		       tokens_in, tokens_out, duration_ms, budget_retried, budget_fallback,
		       status, error, snapshot_dir, created_at
		FROM memory_runs
		ORDER BY created_at DESC
		LIMIT ?`, limit,
	)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var list []MemoryRun
	for rows.Next() {
		var r MemoryRun
		var retried, fallback int
		var createdRaw string
		if err := rows.Scan(
			&r.ID, &r.Phase, &r.ModelID, &r.ReasoningEffort, &r.RoutedAccount, &r.InputCount,
			&r.TokensIn, &r.TokensOut, &r.DurationMS, &retried, &fallback,
			&r.Status, &r.Error, &r.SnapshotDir, &createdRaw,
		); err != nil {
			return nil, err
		}
		r.BudgetRetried = retried != 0
		r.BudgetFallback = fallback != 0
		r.CreatedAt = parseTimeVal(createdRaw)
		list = append(list, r)
	}
	return list, rows.Err()
}

func (s *Store) LatestRun(phase, status string) (*MemoryRun, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	var conds []string
	var args []any
	if phase != "" {
		conds = append(conds, "phase = ?")
		args = append(args, phase)
	}
	if status != "" {
		conds = append(conds, "status = ?")
		args = append(args, status)
	}
	q := `SELECT id, phase, model_id, reasoning_effort, routed_account, input_count,
		         tokens_in, tokens_out, duration_ms, budget_retried, budget_fallback,
		         status, error, snapshot_dir, created_at
		  FROM memory_runs`
	if len(conds) > 0 {
		q += " WHERE " + strings.Join(conds, " AND ")
	}
	q += " ORDER BY created_at DESC LIMIT 1"

	var r MemoryRun
	var retried, fallback int
	var createdRaw string
	err := s.db.QueryRow(q, args...).Scan(
		&r.ID, &r.Phase, &r.ModelID, &r.ReasoningEffort, &r.RoutedAccount, &r.InputCount,
		&r.TokensIn, &r.TokensOut, &r.DurationMS, &retried, &fallback,
		&r.Status, &r.Error, &r.SnapshotDir, &createdRaw,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	r.BudgetRetried = retried != 0
	r.BudgetFallback = fallback != 0
	r.CreatedAt = parseTimeVal(createdRaw)
	return &r, nil
}

// --- Markdown Files on Disk (0700 / 0600 atomic) ---

func (s *Store) SummaryPath(scope Scope, repoKey string) string {
	if scope == ScopeGlobal || repoKey == "" {
		return filepath.Join(s.root, "global", "memory_summary.md")
	}
	return filepath.Join(s.root, "projects", CanonicalKey(repoKey), "memory_summary.md")
}

func (s *Store) HandbookPath(scope Scope, repoKey string) string {
	if scope == ScopeGlobal || repoKey == "" {
		return filepath.Join(s.root, "global", "MEMORY.md")
	}
	return filepath.Join(s.root, "projects", CanonicalKey(repoKey), "MEMORY.md")
}

func (s *Store) ReadSummary(scope Scope, repoKey string) (string, *time.Time) {
	p := s.SummaryPath(scope, repoKey)
	raw, err := os.ReadFile(p)
	if err != nil {
		return "", nil
	}
	var mod *time.Time
	if info, err := os.Stat(p); err == nil {
		t := info.ModTime().UTC()
		mod = &t
	}
	return string(raw), mod
}

func (s *Store) WriteSummary(scope Scope, repoKey, content string) error {
	clean, _ := RedactSecrets(strings.TrimSpace(content))
	if clean != "" {
		clean += "\n"
	}
	return writeFileAtomic(s.SummaryPath(scope, repoKey), []byte(clean), 0o600)
}

func (s *Store) ReadHandbook(scope Scope, repoKey string) (string, *time.Time) {
	p := s.HandbookPath(scope, repoKey)
	raw, err := os.ReadFile(p)
	if err != nil {
		return "", nil
	}
	var mod *time.Time
	if info, err := os.Stat(p); err == nil {
		t := info.ModTime().UTC()
		mod = &t
	}
	return string(raw), mod
}

func (s *Store) WriteHandbook(scope Scope, repoKey, content string) error {
	clean, _ := RedactSecrets(strings.TrimSpace(content))
	if clean != "" {
		clean += "\n"
	}
	return writeFileAtomic(s.HandbookPath(scope, repoKey), []byte(clean), 0o600)
}

func (s *Store) WriteNote(it MemoryItem) error {
	p := filepath.Join(s.root, "notes", CanonicalKey(it.ID)+".md")
	return writeFileAtomic(p, []byte(RenderNoteMarkdown(it)), 0o600)
}

func (s *Store) WriteStagingRaw(content string) error {
	clean, _ := RedactSecrets(content)
	return writeFileAtomic(filepath.Join(s.root, "staging", "raw_memories.md"), []byte(clean), 0o600)
}

// RerenderScope deterministically regenerates MEMORY.md and (if empty or forced) memory_summary.md for a scope.
func (s *Store) RerenderScope(scope Scope, repoKey string, cfg Config, refreshSummary bool, now time.Time) error {
	items, err := s.ListItems(ItemFilter{Scope: scope, RepoKey: repoKey, Status: StatusActive})
	if err != nil {
		return err
	}
	maxMem := cfg.MaxGlobalMemoryTokens
	maxSum := cfg.MaxGlobalSummaryTokens
	if scope == ScopeProject {
		maxMem = cfg.MaxProjectMemoryTokens
		maxSum = cfg.MaxProjectSummaryTokens
	}
	handbook := RenderHandbook(scope, repoKey, items, maxMem, now)
	if err := s.WriteHandbook(scope, repoKey, handbook); err != nil {
		return err
	}
	existingSum, _ := s.ReadSummary(scope, repoKey)
	if refreshSummary || strings.TrimSpace(existingSum) == "" || len(items) == 0 {
		summary := RenderFallbackSummary(scope, repoKey, items, maxSum, now)
		if err := s.WriteSummary(scope, repoKey, summary); err != nil {
			return err
		}
	}
	return nil
}

// ListRepoKeys returns all distinct project repoKeys present in items or disk directories.
func (s *Store) ListRepoKeys() []string {
	seen := make(map[string]bool)
	s.mu.Lock()
	if rows, err := s.db.Query(`SELECT DISTINCT repo_key FROM memory_items WHERE repo_key != '' AND status != 'forgotten'`); err == nil {
		for rows.Next() {
			var k string
			if rows.Scan(&k) == nil && k != "" {
				seen[k] = true
			}
		}
		_ = rows.Close()
	}
	s.mu.Unlock()
	if entries, err := os.ReadDir(filepath.Join(s.root, "projects")); err == nil {
		for _, e := range entries {
			if e.IsDir() && e.Name() != "" {
				seen[e.Name()] = true
			}
		}
	}
	out := make([]string, 0, len(seen))
	for k := range seen {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}

// Counts returns (total, active, pinned, suggestedPrune) item counts.
func (s *Store) ItemCounts() (total, active, pinned, suggestedPrune int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM memory_items WHERE status != 'forgotten'`).Scan(&total)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM memory_items WHERE status = 'active'`).Scan(&active)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM memory_items WHERE status = 'active' AND pinned = 1`).Scan(&pinned)
	_ = s.db.QueryRow(`SELECT COUNT(*) FROM memory_items WHERE status = 'active' AND suggested_prune != ''`).Scan(&suggestedPrune)
	return
}

// ResetAll clears all SQLite memory tables and rendered Markdown/rollout/note/snapshot files while preserving memory.config.json.
func (s *Store) ResetAll() error {
	s.mu.Lock()
	defer s.mu.Unlock()

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()
	for _, stmt := range []string{
		`DELETE FROM memory_jobs`,
		`DELETE FROM memory_watermarks`,
		`DELETE FROM stage1_outputs`,
		`DELETE FROM memory_items`,
		`DELETE FROM memory_items_fts`,
		`DELETE FROM memory_rollouts_fts`,
		`DELETE FROM memory_citations`,
		`DELETE FROM memory_runs`,
	} {
		if _, err := tx.Exec(stmt); err != nil {
			return err
		}
	}
	if err := tx.Commit(); err != nil {
		return err
	}

	for _, sub := range []string{"global", "projects", "rollout_summaries", "notes", "staging", "snapshots"} {
		dir := filepath.Join(s.root, sub)
		_ = os.RemoveAll(dir)
		_ = os.MkdirAll(dir, 0o700)
	}
	return nil
}

// --- Internal helpers ---

type rowScanner interface {
	Scan(dest ...any) error
}

func scanMemoryItem(row rowScanner) (MemoryItem, error) {
	var it MemoryItem
	var entitiesRaw, firstRaw, lastConfRaw, lastUsedRaw, updatedRaw string
	var pinnedInt, shareSuggestedInt int
	err := row.Scan(
		&it.ID, &it.Scope, &it.RepoKey, &it.Kind, &it.Title, &it.Content, &it.Confidence,
		&it.Stability, &it.Source, &pinnedInt, &it.Status, &it.SupersededBy, &entitiesRaw,
		&it.EvidenceQuote, &it.SourceThreadID, &it.SourceMsgSeq, &it.ObservedDate,
		&firstRaw, &lastConfRaw, &it.ConfirmCount, &it.UsageCount, &lastUsedRaw, &updatedRaw,
		&it.SuggestedPrune, &shareSuggestedInt, &it.ShareReason,
	)
	if err != nil {
		return MemoryItem{}, err
	}
	hydrateScannedItem(&it, pinnedInt, shareSuggestedInt, entitiesRaw, firstRaw, lastConfRaw, lastUsedRaw, updatedRaw)
	return it, nil
}

func hydrateScannedItem(it *MemoryItem, pinnedInt, shareSuggestedInt int, entitiesRaw, firstRaw, lastConfRaw, lastUsedRaw, updatedRaw string) {
	it.Pinned = pinnedInt != 0
	it.ShareSuggested = shareSuggestedInt != 0
	if entitiesRaw != "" && entitiesRaw != "[]" {
		_ = json.Unmarshal([]byte(entitiesRaw), &it.Entities)
	}
	it.FirstSeenAt = parseTimeVal(firstRaw)
	it.LastConfirmedAt = parseTimeVal(lastConfRaw)
	it.LastUsedAt = parseTimePtr(lastUsedRaw)
	it.UpdatedAt = parseTimeVal(updatedRaw)
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(dir, ".tmp-mem-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Chmod(tmpName, perm); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	if err := os.Rename(tmpName, path); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

func newID(prefix string) string {
	var b [8]byte
	_, _ = rand.Read(b[:])
	return fmt.Sprintf("%s-%s", prefix, hex.EncodeToString(b[:]))
}

func boolToInt(b bool) int {
	if b {
		return 1
	}
	return 0
}

func formatTimePtr(t *time.Time) string {
	if t == nil || t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339Nano)
}

func parseTimePtr(raw string) *time.Time {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return nil
	}
	t := parseTimeVal(raw)
	if t.IsZero() {
		return nil
	}
	return &t
}

func parseTimeVal(raw string) time.Time {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return time.Time{}
	}
	if t, err := time.Parse(time.RFC3339Nano, raw); err == nil {
		return t.UTC()
	}
	if t, err := time.Parse(time.RFC3339, raw); err == nil {
		return t.UTC()
	}
	return time.Time{}
}

func extractSearchTokens(query string) []string {
	var tokens []string
	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			tok := strings.ToLower(cur.String())
			if len([]rune(tok)) >= 2 {
				tokens = append(tokens, tok)
			}
			cur.Reset()
		}
	}
	for _, r := range query {
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' || r == '-' {
			cur.WriteRune(r)
		} else {
			flush()
		}
	}
	flush()
	if len(tokens) == 0 {
		trimmed := strings.ToLower(strings.TrimSpace(query))
		if trimmed != "" {
			return []string{trimmed}
		}
	}
	if len(tokens) > 8 {
		tokens = tokens[:8]
	}
	return tokens
}

func buildFTSQuery(query string) string {
	tokens := extractSearchTokens(query)
	if len(tokens) == 0 {
		return ""
	}
	parts := make([]string, 0, len(tokens))
	for _, tok := range tokens {
		escaped := strings.ReplaceAll(tok, `"`, "")
		if escaped == "" {
			continue
		}
		parts = append(parts, `"`+escaped+`"`)
	}
	if len(parts) == 0 {
		return ""
	}
	return strings.Join(parts, " OR ")
}
