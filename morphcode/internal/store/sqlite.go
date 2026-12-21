package store

import (
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	_ "modernc.org/sqlite"
)

const sqliteSchema = `
CREATE TABLE IF NOT EXISTS meta (
	key TEXT PRIMARY KEY,
	value TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS projects (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL,
	kind TEXT NOT NULL,
	workspace_path TEXT NOT NULL,
	updated_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_projects_member ON projects(member_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS threads (
	id TEXT PRIMARY KEY,
	project_id TEXT NOT NULL,
	member_id TEXT NOT NULL,
	status TEXT NOT NULL,
	updated_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_threads_member ON threads(member_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_threads_project ON threads(project_id, updated_at DESC);

CREATE TABLE IF NOT EXISTS messages (
	id TEXT PRIMARY KEY,
	thread_id TEXT NOT NULL,
	seq INTEGER NOT NULL,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_messages_thread_seq ON messages(thread_id, seq ASC);

CREATE TABLE IF NOT EXISTS approvals (
	id TEXT PRIMARY KEY,
	thread_id TEXT NOT NULL,
	project_id TEXT NOT NULL,
	member_id TEXT NOT NULL,
	status TEXT NOT NULL,
	action_kind TEXT NOT NULL,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_approvals_thread ON approvals(thread_id);

CREATE TABLE IF NOT EXISTS artifacts (
	id TEXT PRIMARY KEY,
	project_id TEXT NOT NULL,
	thread_id TEXT NOT NULL,
	member_id TEXT NOT NULL,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_artifacts_thread ON artifacts(thread_id);


CREATE TABLE IF NOT EXISTS workspace_snapshots (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL,
	project_id TEXT NOT NULL,
	thread_id TEXT NOT NULL,
	auto_before_restore INTEGER NOT NULL DEFAULT 0,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL,
	checkpoint_json TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_workspace_snapshots_thread ON workspace_snapshots(thread_id, created_at DESC);

CREATE TABLE IF NOT EXISTS plugins (
	member_id TEXT PRIMARY KEY,
	payload TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS schedules (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL,
	project_id TEXT NOT NULL,
	thread_id TEXT NOT NULL,
	enabled INTEGER NOT NULL,
	next_run_at TEXT NOT NULL,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_schedules_member ON schedules(member_id, created_at DESC);

CREATE TABLE IF NOT EXISTS workflows (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL,
	project_id TEXT NOT NULL,
	webhook_token TEXT NOT NULL,
	enabled INTEGER NOT NULL,
	updated_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_workflows_member ON workflows(member_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_workflows_token ON workflows(webhook_token) WHERE webhook_token != '';

CREATE TABLE IF NOT EXISTS workflow_runs (
	id TEXT PRIMARY KEY,
	workflow_id TEXT NOT NULL,
	member_id TEXT NOT NULL,
	status TEXT NOT NULL,
	delivery_key TEXT NOT NULL,
	updated_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_workflow_runs_member ON workflow_runs(member_id, updated_at DESC);
CREATE INDEX IF NOT EXISTS idx_workflow_runs_delivery ON workflow_runs(workflow_id, delivery_key) WHERE delivery_key != '';

CREATE TABLE IF NOT EXISTS thread_groups (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL DEFAULT '',
	name TEXT NOT NULL,
	sort_order INTEGER NOT NULL DEFAULT 0,
	collapsed INTEGER NOT NULL DEFAULT 0,
	created_at TEXT NOT NULL,
	updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_thread_groups_member ON thread_groups(member_id, sort_order, created_at);

CREATE TABLE IF NOT EXISTS thread_group_members (
	thread_id TEXT PRIMARY KEY,
	group_id TEXT NOT NULL,
	added_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_thread_group_members_group ON thread_group_members(group_id);

CREATE TABLE IF NOT EXISTS next_prompt_feedback (
	id TEXT PRIMARY KEY,
	member_id TEXT NOT NULL,
	thread_id TEXT NOT NULL,
	project_id TEXT NOT NULL DEFAULT '',
	outcome TEXT NOT NULL,
	created_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_next_prompt_feedback_member ON next_prompt_feedback(member_id, created_at DESC, id DESC);

CREATE TABLE IF NOT EXISTS next_prompt_profiles (
	member_id TEXT PRIMARY KEY,
	updated_at TEXT NOT NULL,
	payload TEXT NOT NULL
);
`

// resolveStorePaths turns a caller-supplied path (either *.db, *.json, or empty for in-memory) into
// the SQLite database path and an optional legacy JSON state path to migrate once.
func resolveStorePaths(filePath string) (dbPath string, legacyJSONPath string) {
	trimmed := strings.TrimSpace(filePath)
	if trimmed == "" {
		return ":memory:", ""
	}
	if strings.HasSuffix(strings.ToLower(trimmed), ".json") {
		base := strings.TrimSuffix(trimmed, filepath.Ext(trimmed))
		return base + ".db", trimmed
	}
	base := strings.TrimSuffix(trimmed, filepath.Ext(trimmed))
	return trimmed, base + ".json"
}

func openSQLite(dbPath string) (*sql.DB, error) {
	inMemory := dbPath == ":memory:"
	if !inMemory {
		if err := os.MkdirAll(filepath.Dir(dbPath), 0o700); err != nil {
			return nil, fmt.Errorf("create store dir: %w", err)
		}
	}
	db, err := sql.Open("sqlite", dbPath)
	if err != nil {
		return nil, fmt.Errorf("open sqlite %s: %w", dbPath, err)
	}
	// Single connection serializes writers cleanly under s.mu and preserves :memory: lifetime.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)

	pragmas := []string{
		"PRAGMA busy_timeout = 5000;",
		"PRAGMA temp_store = MEMORY;",
		"PRAGMA cache_size = -4000;",
	}
	if !inMemory {
		pragmas = append(pragmas,
			"PRAGMA journal_mode = WAL;",
			"PRAGMA synchronous = NORMAL;",
			"PRAGMA mmap_size = 33554432;",
			"PRAGMA journal_size_limit = 33554432;",
		)
	}
	for _, p := range pragmas {
		if _, err := db.Exec(p); err != nil {
			_ = db.Close()
			return nil, fmt.Errorf("sqlite pragma %s: %w", p, err)
		}
	}
	if _, err := db.Exec(sqliteSchema); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("sqlite schema: %w", err)
	}
	if err := runAdditiveMigrations(db); err != nil {
		_ = db.Close()
		return nil, fmt.Errorf("sqlite migrations: %w", err)
	}
	if !inMemory {
		_ = os.Chmod(dbPath, 0o600)
	}
	return db, nil
}

// openSQLiteReadPool opens a dedicated read-only WAL connection pool (up to 4 concurrent readers)
// so cold message reads never contend on the serialized writer connection or s.mu.
// Must be called after openSQLite has activated WAL mode and initialized the schema.
func openSQLiteReadPool(dbPath string) (*sql.DB, *sql.Stmt, *sql.Stmt, error) {
	if dbPath == "" || dbPath == ":memory:" {
		return nil, nil, nil, nil
	}
	absPath, err := filepath.Abs(dbPath)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("resolve sqlite read path %s: %w", dbPath, err)
	}
	uri := (&url.URL{
		Scheme:   "file",
		Path:     filepath.ToSlash(absPath),
		RawQuery: "_pragma=query_only(ON)&_pragma=busy_timeout(5000)&_pragma=temp_store(MEMORY)&_pragma=cache_size(-4000)",
	}).String()
	rdb, err := sql.Open("sqlite", uri)
	if err != nil {
		return nil, nil, nil, fmt.Errorf("open sqlite read pool %s: %w", dbPath, err)
	}
	rdb.SetMaxOpenConns(4)
	rdb.SetMaxIdleConns(4)
	if err := rdb.Ping(); err != nil {
		_ = rdb.Close()
		return nil, nil, nil, fmt.Errorf("ping sqlite read pool %s: %w", dbPath, err)
	}
	stmt, err := rdb.Prepare("SELECT payload FROM messages WHERE thread_id = ? ORDER BY seq ASC;")
	if err != nil {
		_ = rdb.Close()
		return nil, nil, nil, fmt.Errorf("prepare sqlite read stmt: %w", err)
	}
	metaStmt, err := rdb.Prepare(selectMessageMetaQuery)
	if err != nil {
		_ = stmt.Close()
		_ = rdb.Close()
		return nil, nil, nil, fmt.Errorf("prepare sqlite read meta stmt: %w", err)
	}
	return rdb, stmt, metaStmt, nil
}

const selectMessageMetaQuery = "SELECT COUNT(*), COALESCE((SELECT id FROM messages WHERE thread_id = ? ORDER BY seq DESC LIMIT 1), '') FROM messages WHERE thread_id = ?;"

// runAdditiveMigrations safely adds new columns and indexes to existing SQLite databases.
func runAdditiveMigrations(db *sql.DB) error {
	existing := make(map[string]bool)
	rows, err := db.Query("PRAGMA table_info(threads);")
	if err != nil {
		return err
	}
	for rows.Next() {
		var cid int
		var name, colType string
		var notNull, pk int
		var dflt sql.NullString
		if err := rows.Scan(&cid, &name, &colType, &notNull, &dflt, &pk); err != nil {
			_ = rows.Close()
			return err
		}
		existing[strings.ToLower(name)] = true
	}
	_ = rows.Close()

	cols := []struct {
		name string
		ddl  string
	}{
		{"parent_thread_id", "ALTER TABLE threads ADD COLUMN parent_thread_id TEXT NOT NULL DEFAULT '';"},
		{"settled_at", "ALTER TABLE threads ADD COLUMN settled_at TEXT NOT NULL DEFAULT '';"},
		{"snoozed_until", "ALTER TABLE threads ADD COLUMN snoozed_until TEXT NOT NULL DEFAULT '';"},
		{"snoozed_schedule_id", "ALTER TABLE threads ADD COLUMN snoozed_schedule_id TEXT NOT NULL DEFAULT '';"},
		{"review_requested_at", "ALTER TABLE threads ADD COLUMN review_requested_at TEXT NOT NULL DEFAULT '';"},
		{"goal_json", "ALTER TABLE threads ADD COLUMN goal_json TEXT NOT NULL DEFAULT '';"},
	}
	for _, c := range cols {
		if !existing[c.name] {
			if _, err := db.Exec(c.ddl); err != nil {
				return err
			}
		}
	}
	if _, err := db.Exec("CREATE INDEX IF NOT EXISTS idx_threads_parent ON threads(parent_thread_id);"); err != nil {
		return err
	}
	if _, err := db.Exec("CREATE INDEX IF NOT EXISTS idx_threads_snoozed_schedule ON threads(snoozed_schedule_id) WHERE snoozed_schedule_id != '';"); err != nil {
		return err
	}
	if _, err := db.Exec("CREATE INDEX IF NOT EXISTS idx_threads_review ON threads(member_id, review_requested_at DESC) WHERE review_requested_at != '';"); err != nil {
		return err
	}
	return nil
}

func (s *Store) loadFromDB() error {
	loadRows := func(query string, visit func(payload []byte) error) error {
		rows, err := s.db.Query(query)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var raw string
			if err := rows.Scan(&raw); err != nil {
				return err
			}
			if err := visit([]byte(raw)); err != nil {
				return err
			}
		}
		return rows.Err()
	}

	if err := loadRows("SELECT payload FROM projects;", func(raw []byte) error {
		var p model.Project
		if err := json.Unmarshal(raw, &p); err != nil {
			return fmt.Errorf("decode project: %w", err)
		}
		p.DefaultTarget = p.DefaultTarget.Normalized()
		s.state.Projects[p.ID] = &p
		return nil
	}); err != nil {
		return err
	}

	if err := loadRows("SELECT payload FROM threads;", func(raw []byte) error {
		var th model.Thread
		if err := json.Unmarshal(raw, &th); err != nil {
			return fmt.Errorf("decode thread: %w", err)
		}
		th.ExecutionTarget = th.ExecutionTarget.Normalized()
		th.AccessMode = th.AccessMode.Normalized()
		s.state.Threads[th.ID] = &th
		return nil
	}); err != nil {
		return err
	}

	// Messages are loaded lazily per thread via an LRU cache on first access so startup time
	// and steady-state daemon RAM remain flat regardless of total historical conversation volume.

	if err := loadRows("SELECT payload FROM approvals;", func(raw []byte) error {
		var a model.Approval
		if err := json.Unmarshal(raw, &a); err != nil {
			return fmt.Errorf("decode approval: %w", err)
		}
		s.state.Approvals[a.ID] = &a
		s.indexApprovalLocked(&a)
		return nil
	}); err != nil {
		return err
	}

	if err := loadRows("SELECT payload FROM artifacts;", func(raw []byte) error {
		var a model.Artifact
		if err := json.Unmarshal(raw, &a); err != nil {
			return fmt.Errorf("decode artifact: %w", err)
		}
		s.state.Artifacts[a.ID] = &a
		s.indexArtifactLocked(&a)
		return nil
	}); err != nil {
		return err
	}

	rows, err := s.db.Query("SELECT member_id, payload FROM plugins;")
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var memberID, raw string
		if err := rows.Scan(&memberID, &raw); err != nil {
			return err
		}
		var conns []model.PluginConnection
		if err := json.Unmarshal([]byte(raw), &conns); err != nil {
			return fmt.Errorf("decode plugins for %s: %w", memberID, err)
		}
		s.state.Plugins[memberID] = conns
	}
	if err := rows.Err(); err != nil {
		return err
	}

	if err := loadRows("SELECT payload FROM schedules;", func(raw []byte) error {
		var sc model.Schedule
		if err := json.Unmarshal(raw, &sc); err != nil {
			return fmt.Errorf("decode schedule: %w", err)
		}
		if sc.Runs == nil {
			sc.Runs = []model.ScheduleRun{}
		}
		s.state.Schedules[sc.ID] = &sc
		return nil
	}); err != nil {
		return err
	}

	if err := loadRows("SELECT payload FROM workflows;", func(raw []byte) error {
		var wf model.WorkflowDefinition
		if err := json.Unmarshal(raw, &wf); err != nil {
			return fmt.Errorf("decode workflow: %w", err)
		}
		if wf.Steps == nil {
			wf.Steps = []model.WorkflowStep{}
		}
		s.state.Workflows[wf.ID] = &wf
		return nil
	}); err != nil {
		return err
	}

	if err := loadRows("SELECT payload FROM workflow_runs;", func(raw []byte) error {
		var run model.WorkflowRun
		if err := json.Unmarshal(raw, &run); err != nil {
			return fmt.Errorf("decode workflow run: %w", err)
		}
		if run.StepStates == nil {
			run.StepStates = []model.WorkflowStepState{}
		}
		s.state.WorkflowRuns[run.ID] = &run
		return nil
	}); err != nil {
		return err
	}

	tgRows, err := s.db.Query("SELECT " + threadGroupColumns + " FROM thread_groups;")
	if err != nil {
		return err
	}
	for tgRows.Next() {
		g, scanErr := scanThreadGroup(tgRows)
		if scanErr != nil {
			_ = tgRows.Close()
			return scanErr
		}
		cp := g
		s.threadGroups[cp.ID] = &cp
	}
	if err := tgRows.Err(); err != nil {
		_ = tgRows.Close()
		return err
	}
	_ = tgRows.Close()

	tgmRows, err := s.db.Query("SELECT thread_id, group_id, added_at FROM thread_group_members ORDER BY added_at ASC, thread_id ASC;")
	if err != nil {
		return err
	}
	for tgmRows.Next() {
		var tid, gid, addedAt string
		if scanErr := tgmRows.Scan(&tid, &gid, &addedAt); scanErr != nil {
			_ = tgmRows.Close()
			return scanErr
		}
		if _, ok := s.threadGroups[gid]; !ok {
			continue
		}
		s.threadToGroup[tid] = gid
		s.threadGroupMembers[gid] = append(s.threadGroupMembers[gid], threadGroupMemberEntry{
			threadID: tid,
			addedAt:  addedAt,
		})
	}
	if err := tgmRows.Err(); err != nil {
		_ = tgmRows.Close()
		return err
	}
	_ = tgmRows.Close()
	for gid := range s.threadGroupMembers {
		sortThreadGroupMembers(s.threadGroupMembers[gid])
	}
	return nil
}

func sortThreadGroupMembers(entries []threadGroupMemberEntry) {
	sort.Slice(entries, func(i, j int) bool {
		if entries[i].addedAt != entries[j].addedAt {
			return entries[i].addedAt < entries[j].addedAt
		}
		return entries[i].threadID < entries[j].threadID
	})
}

// migrateLegacyJSONIfNeeded imports an existing pre-SQLite state.json + messages/*.json atomically once.
// Corrupt legacy JSON fails closed instead of silently wiping history.
func (s *Store) migrateLegacyJSONIfNeeded(legacyJSONPath string) error {
	if legacyJSONPath == "" {
		return nil
	}
	var migrated string
	err := s.db.QueryRow("SELECT value FROM meta WHERE key = 'migrated_from_json';").Scan(&migrated)
	if err == nil && migrated == "1" {
		return nil
	}
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return err
	}

	data, readErr := os.ReadFile(legacyJSONPath)
	if readErr != nil {
		if errors.Is(readErr, os.ErrNotExist) {
			return nil
		}
		return fmt.Errorf("read legacy state %s: %w", legacyJSONPath, readErr)
	}
	if len(strings.TrimSpace(string(data))) == 0 {
		return nil
	}

	var legacy persistedState
	if err := json.Unmarshal(data, &legacy); err != nil {
		return fmt.Errorf("parse legacy state %s: %w", legacyJSONPath, err)
	}

	msgsByThread := make(map[string][]model.Message)
	for tid, list := range legacy.Messages {
		msgsByThread[tid] = append([]model.Message(nil), list...)
	}
	legacyMessagesDir := filepath.Join(filepath.Dir(legacyJSONPath), "messages")
	if entries, err := os.ReadDir(legacyMessagesDir); err == nil {
		for _, entry := range entries {
			if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") {
				continue
			}
			raw, err := os.ReadFile(filepath.Join(legacyMessagesDir, entry.Name()))
			if err != nil {
				return fmt.Errorf("read legacy messages %s: %w", entry.Name(), err)
			}
			if len(strings.TrimSpace(string(raw))) == 0 {
				continue
			}
			var msgs []model.Message
			if err := json.Unmarshal(raw, &msgs); err != nil {
				return fmt.Errorf("parse legacy messages %s: %w", entry.Name(), err)
			}
			if len(msgs) > 0 {
				msgsByThread[msgs[0].ThreadID] = msgs
			}
		}
	}

	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback() }()

	for _, p := range legacy.Projects {
		if p == nil {
			continue
		}
		p.DefaultTarget = p.DefaultTarget.Normalized()
		if err := upsertProjectTx(tx, *p); err != nil {
			return err
		}
	}
	for _, th := range legacy.Threads {
		if th == nil {
			continue
		}
		th.ExecutionTarget = th.ExecutionTarget.Normalized()
		th.AccessMode = th.AccessMode.Normalized()
		if err := upsertThreadTx(tx, *th); err != nil {
			return err
		}
	}
	for tid, msgs := range msgsByThread {
		if err := replaceMessagesTx(tx, tid, msgs); err != nil {
			return err
		}
	}
	for _, a := range legacy.Approvals {
		if a == nil {
			continue
		}
		if err := upsertApprovalTx(tx, *a); err != nil {
			return err
		}
	}
	for _, a := range legacy.Artifacts {
		if a == nil {
			continue
		}
		if err := upsertArtifactTx(tx, *a); err != nil {
			return err
		}
	}
	for memberID, conns := range legacy.Plugins {
		if err := upsertPluginsTx(tx, memberID, conns); err != nil {
			return err
		}
	}
	for _, sc := range legacy.Schedules {
		if sc == nil {
			continue
		}
		if err := upsertScheduleTx(tx, *sc); err != nil {
			return err
		}
	}
	if _, err := tx.Exec("INSERT OR REPLACE INTO meta (key, value) VALUES ('migrated_from_json', '1');"); err != nil {
		return err
	}
	if err := tx.Commit(); err != nil {
		return err
	}

	// Preserve original JSON as a .bak backup so operators can inspect or recover if needed.
	_ = os.Rename(legacyJSONPath, legacyJSONPath+".migrated")
	return nil
}

type preparedStmts struct {
	upsertProject          *sql.Stmt
	upsertThread           *sql.Stmt
	appendMessage          *sql.Stmt
	selectMessagesByThread *sql.Stmt
	selectMessageMeta      *sql.Stmt
	upsertApproval         *sql.Stmt
	upsertArtifact         *sql.Stmt
	upsertPlugins          *sql.Stmt
	upsertSchedule         *sql.Stmt
}

func prepareStoreStmts(db *sql.DB) (*preparedStmts, error) {
	specs := []struct {
		target **sql.Stmt
		query  string
	}{}
	st := &preparedStmts{}
	specs = append(specs,
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertProject, "INSERT OR REPLACE INTO projects (id, member_id, kind, workspace_path, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertThread, "INSERT OR REPLACE INTO threads (id, project_id, member_id, status, updated_at, payload, parent_thread_id, settled_at, snoozed_until, snoozed_schedule_id, review_requested_at, goal_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.appendMessage, "INSERT OR REPLACE INTO messages (id, thread_id, seq, created_at, payload) VALUES (?, ?, ?, ?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.selectMessagesByThread, "SELECT payload FROM messages WHERE thread_id = ? ORDER BY seq ASC;"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.selectMessageMeta, selectMessageMetaQuery},
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertApproval, "INSERT OR REPLACE INTO approvals (id, thread_id, project_id, member_id, status, action_kind, created_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertArtifact, "INSERT OR REPLACE INTO artifacts (id, project_id, thread_id, member_id, created_at, payload) VALUES (?, ?, ?, ?, ?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertPlugins, "INSERT OR REPLACE INTO plugins (member_id, payload) VALUES (?, ?);"},
		struct {
			target **sql.Stmt
			query  string
		}{&st.upsertSchedule, "INSERT OR REPLACE INTO schedules (id, member_id, project_id, thread_id, enabled, next_run_at, created_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?);"},
	)
	for _, spec := range specs {
		stmt, err := db.Prepare(spec.query)
		if err != nil {
			st.Close()
			return nil, fmt.Errorf("prepare statement: %w", err)
		}
		*spec.target = stmt
	}
	return st, nil
}

func (p *preparedStmts) Close() {
	if p == nil {
		return
	}
	for _, st := range []*sql.Stmt{
		p.upsertProject,
		p.upsertThread,
		p.appendMessage,
		p.selectMessagesByThread,
		p.selectMessageMeta,
		p.upsertApproval,
		p.upsertArtifact,
		p.upsertPlugins,
		p.upsertSchedule,
	} {
		if st != nil {
			_ = st.Close()
		}
	}
}

func queryMessagesWithStmt(stmt *sql.Stmt, threadID string) ([]model.Message, error) {
	if stmt == nil {
		return nil, errors.New("store is closed")
	}
	rows, err := stmt.Query(threadID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []model.Message
	for rows.Next() {
		var raw string
		if err := rows.Scan(&raw); err != nil {
			return nil, err
		}
		var m model.Message
		if err := json.Unmarshal([]byte(raw), &m); err != nil {
			return nil, fmt.Errorf("decode message for %s: %w", threadID, err)
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, err
	}
	return out, nil
}

func (s *Store) queryMessagesLocked(threadID string) ([]model.Message, error) {
	if s.db == nil || s.stmts == nil {
		return nil, errors.New("store is closed")
	}
	return queryMessagesWithStmt(s.stmts.selectMessagesByThread, threadID)
}

func (s *Store) upsertProjectDirect(p model.Project) error {
	if s.db == nil || s.stmts == nil {
		return errors.New("store is closed")
	}
	raw, err := json.Marshal(p)
	if err != nil {
		return err
	}
	_, err = s.stmts.upsertProject.Exec(p.ID, p.MemberID, string(p.Kind), p.WorkspacePath, p.UpdatedAt, string(raw))
	return err
}

func (s *Store) upsertThreadDirect(th model.Thread) error {
	if s.db == nil || s.stmts == nil {
		return errors.New("store is closed")
	}
	raw, err := json.Marshal(th)
	if err != nil {
		return err
	}
	_, err = s.stmts.upsertThread.Exec(th.ID, th.ProjectID, th.MemberID, string(th.Status), th.UpdatedAt, string(raw), th.ParentThreadID, th.SettledAt, th.SnoozedUntil, th.SnoozedScheduleID, th.ReviewRequestedAt, threadGoalJSON(th))
	return err
}

func (s *Store) appendMessageAndTouchThread(m model.Message, seq int, th model.Thread) error {
	if s.db == nil || s.stmts == nil {
		return errors.New("store is closed")
	}
	msgRaw, err := json.Marshal(m)
	if err != nil {
		return err
	}
	thRaw, err := json.Marshal(th)
	if err != nil {
		return err
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	if _, err := tx.Stmt(s.stmts.appendMessage).Exec(m.ID, m.ThreadID, seq, m.CreatedAt, string(msgRaw)); err != nil {
		_ = tx.Rollback()
		return err
	}
	if _, err := tx.Stmt(s.stmts.upsertThread).Exec(th.ID, th.ProjectID, th.MemberID, string(th.Status), th.UpdatedAt, string(thRaw), th.ParentThreadID, th.SettledAt, th.SnoozedUntil, th.SnoozedScheduleID, th.ReviewRequestedAt, threadGoalJSON(th)); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}

func (s *Store) upsertApprovalDirect(a model.Approval) error {
	if s.db == nil || s.stmts == nil {
		return errors.New("store is closed")
	}
	raw, err := json.Marshal(a)
	if err != nil {
		return err
	}
	_, err = s.stmts.upsertApproval.Exec(a.ID, a.ThreadID, a.ProjectID, a.MemberID, string(a.Status), a.ActionKind, a.CreatedAt, string(raw))
	return err
}

func (s *Store) upsertScheduleDirect(sc model.Schedule) error {
	if s.db == nil || s.stmts == nil {
		return errors.New("store is closed")
	}
	raw, err := json.Marshal(sc)
	if err != nil {
		return err
	}
	enabled := 0
	if sc.Enabled {
		enabled = 1
	}
	_, err = s.stmts.upsertSchedule.Exec(sc.ID, sc.MemberID, sc.ProjectID, sc.ThreadID, enabled, sc.NextRunAt, sc.CreatedAt, string(raw))
	return err
}

type sqlExecer interface {
	Exec(query string, args ...any) (sql.Result, error)
}

func upsertProjectTx(ex sqlExecer, p model.Project) error {
	raw, err := json.Marshal(p)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO projects (id, member_id, kind, workspace_path, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?);",
		p.ID, p.MemberID, string(p.Kind), p.WorkspacePath, p.UpdatedAt, string(raw),
	)
	return err
}

func upsertThreadTx(ex sqlExecer, th model.Thread) error {
	raw, err := json.Marshal(th)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO threads (id, project_id, member_id, status, updated_at, payload, parent_thread_id, settled_at, snoozed_until, snoozed_schedule_id, review_requested_at, goal_json) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
		th.ID, th.ProjectID, th.MemberID, string(th.Status), th.UpdatedAt, string(raw), th.ParentThreadID, th.SettledAt, th.SnoozedUntil, th.SnoozedScheduleID, th.ReviewRequestedAt, threadGoalJSON(th),
	)
	return err
}

// threadGoalJSON is the thread's goal mirrored into its own column so it can be queried without decoding the
// payload. The payload stays the source of truth on load; an absent goal is stored as ”.
func threadGoalJSON(th model.Thread) string {
	if th.Goal == nil {
		return ""
	}
	raw, err := json.Marshal(th.Goal)
	if err != nil {
		return ""
	}
	return string(raw)
}

func appendMessageTx(ex sqlExecer, m model.Message, seq int) error {
	raw, err := json.Marshal(m)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO messages (id, thread_id, seq, created_at, payload) VALUES (?, ?, ?, ?, ?);",
		m.ID, m.ThreadID, seq, m.CreatedAt, string(raw),
	)
	return err
}

func updateMessagePayloadTx(ex sqlExecer, m model.Message) error {
	raw, err := json.Marshal(m)
	if err != nil {
		return err
	}
	_, err = ex.Exec("UPDATE messages SET payload = ? WHERE id = ?;", string(raw), m.ID)
	return err
}

func replaceMessagesTx(ex sqlExecer, threadID string, msgs []model.Message) error {
	if _, err := ex.Exec("DELETE FROM messages WHERE thread_id = ?;", threadID); err != nil {
		return err
	}
	for idx, m := range msgs {
		if err := appendMessageTx(ex, m, idx); err != nil {
			return err
		}
	}
	return nil
}

func upsertApprovalTx(ex sqlExecer, a model.Approval) error {
	raw, err := json.Marshal(a)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO approvals (id, thread_id, project_id, member_id, status, action_kind, created_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
		a.ID, a.ThreadID, a.ProjectID, a.MemberID, string(a.Status), a.ActionKind, a.CreatedAt, string(raw),
	)
	return err
}

func upsertArtifactTx(ex sqlExecer, a model.Artifact) error {
	raw, err := json.Marshal(a)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO artifacts (id, project_id, thread_id, member_id, created_at, payload) VALUES (?, ?, ?, ?, ?, ?);",
		a.ID, a.ProjectID, a.ThreadID, a.MemberID, a.CreatedAt, string(raw),
	)
	return err
}

func upsertPluginsTx(ex sqlExecer, memberID string, conns []model.PluginConnection) error {
	raw, err := json.Marshal(conns)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO plugins (member_id, payload) VALUES (?, ?);",
		memberID, string(raw),
	)
	return err
}

func upsertScheduleTx(ex sqlExecer, sc model.Schedule) error {
	raw, err := json.Marshal(sc)
	if err != nil {
		return err
	}
	enabled := 0
	if sc.Enabled {
		enabled = 1
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO schedules (id, member_id, project_id, thread_id, enabled, next_run_at, created_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?, ?);",
		sc.ID, sc.MemberID, sc.ProjectID, sc.ThreadID, enabled, sc.NextRunAt, sc.CreatedAt, string(raw),
	)
	return err
}

func upsertWorkflowTx(ex sqlExecer, wf model.WorkflowDefinition) error {
	raw, err := json.Marshal(wf)
	if err != nil {
		return err
	}
	enabled := 0
	if wf.Enabled {
		enabled = 1
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO workflows (id, member_id, project_id, webhook_token, enabled, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?);",
		wf.ID, wf.MemberID, wf.ProjectID, wf.WebhookToken, enabled, wf.UpdatedAt, string(raw),
	)
	return err
}

func upsertWorkflowRunTx(ex sqlExecer, run model.WorkflowRun) error {
	raw, err := json.Marshal(run)
	if err != nil {
		return err
	}
	_, err = ex.Exec(
		"INSERT OR REPLACE INTO workflow_runs (id, workflow_id, member_id, status, delivery_key, updated_at, payload) VALUES (?, ?, ?, ?, ?, ?, ?);",
		run.ID, run.WorkflowID, run.MemberID, string(run.Status), run.DeliveryKey, run.UpdatedAt, string(raw),
	)
	return err
}
