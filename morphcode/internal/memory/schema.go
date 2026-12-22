package memory

const memorySQLiteSchema = `
CREATE TABLE IF NOT EXISTS memory_jobs (
	id               TEXT PRIMARY KEY,
	job_type         TEXT NOT NULL,
	target_key       TEXT NOT NULL,
	state            TEXT NOT NULL,
	lease_owner      TEXT NOT NULL DEFAULT '',
	lease_expires_at TEXT NOT NULL DEFAULT '',
	attempts         INTEGER NOT NULL DEFAULT 0,
	next_retry_at    TEXT NOT NULL DEFAULT '',
	last_error       TEXT NOT NULL DEFAULT '',
	updated_at       TEXT NOT NULL,
	UNIQUE(job_type, target_key)
);

CREATE INDEX IF NOT EXISTS idx_memory_jobs_state ON memory_jobs(job_type, state, next_retry_at);

CREATE TABLE IF NOT EXISTS memory_watermarks (
	thread_id             TEXT PRIMARY KEY,
	repo_key              TEXT NOT NULL DEFAULT '',
	last_extracted_seq    INTEGER NOT NULL DEFAULT 0,
	last_extracted_msg_at TEXT NOT NULL DEFAULT '',
	last_hash             TEXT NOT NULL DEFAULT '',
	extract_count         INTEGER NOT NULL DEFAULT 0,
	skipped_reason        TEXT NOT NULL DEFAULT '',
	updated_at            TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS stage1_outputs (
	id                  TEXT PRIMARY KEY,
	thread_id           TEXT NOT NULL,
	repo_key            TEXT NOT NULL DEFAULT '',
	seq_from            INTEGER NOT NULL DEFAULT 0,
	seq_to              INTEGER NOT NULL DEFAULT 0,
	slug                TEXT NOT NULL DEFAULT '',
	rollout_summary     TEXT NOT NULL DEFAULT '',
	raw_json            TEXT NOT NULL,
	model_used          TEXT NOT NULL DEFAULT '',
	tokens_in           INTEGER NOT NULL DEFAULT 0,
	tokens_out          INTEGER NOT NULL DEFAULT 0,
	created_at          TEXT NOT NULL,
	consolidated_run_id TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_stage1_unconsolidated ON stage1_outputs(consolidated_run_id, created_at);
CREATE INDEX IF NOT EXISTS idx_stage1_thread ON stage1_outputs(thread_id, created_at);

CREATE TABLE IF NOT EXISTS memory_items (
	id                TEXT PRIMARY KEY,
	scope             TEXT NOT NULL,
	repo_key          TEXT NOT NULL DEFAULT '',
	kind              TEXT NOT NULL,
	title             TEXT NOT NULL,
	content           TEXT NOT NULL,
	confidence        REAL NOT NULL DEFAULT 0.8,
	stability         TEXT NOT NULL DEFAULT 'durable',
	source            TEXT NOT NULL DEFAULT 'auto',
	pinned            INTEGER NOT NULL DEFAULT 0,
	status            TEXT NOT NULL DEFAULT 'active',
	superseded_by     TEXT NOT NULL DEFAULT '',
	entities_json     TEXT NOT NULL DEFAULT '[]',
	evidence_quote    TEXT NOT NULL DEFAULT '',
	source_thread_id  TEXT NOT NULL DEFAULT '',
	source_msg_seq    INTEGER NOT NULL DEFAULT 0,
	observed_date     TEXT NOT NULL DEFAULT '',
	first_seen_at     TEXT NOT NULL,
	last_confirmed_at TEXT NOT NULL,
	confirm_count     INTEGER NOT NULL DEFAULT 1,
	usage_count       INTEGER NOT NULL DEFAULT 0,
	last_used_at      TEXT NOT NULL DEFAULT '',
	updated_at        TEXT NOT NULL,
	suggested_prune   TEXT NOT NULL DEFAULT '',
	share_suggested   INTEGER NOT NULL DEFAULT 0,
	share_reason      TEXT NOT NULL DEFAULT ''
);

CREATE INDEX IF NOT EXISTS idx_memory_items_scope ON memory_items(scope, repo_key, status);
CREATE INDEX IF NOT EXISTS idx_memory_items_status ON memory_items(status, updated_at);

CREATE VIRTUAL TABLE IF NOT EXISTS memory_items_fts USING fts5(
	id UNINDEXED,
	scope UNINDEXED,
	repo_key UNINDEXED,
	title,
	content,
	entities,
	tokenize='unicode61'
);

CREATE VIRTUAL TABLE IF NOT EXISTS memory_rollouts_fts USING fts5(
	thread_id UNINDEXED,
	repo_key UNINDEXED,
	slug,
	rollout_summary,
	tokenize='unicode61'
);

CREATE TABLE IF NOT EXISTS memory_citations (
	id        TEXT PRIMARY KEY,
	item_id   TEXT NOT NULL,
	thread_id TEXT NOT NULL DEFAULT '',
	tool_name TEXT NOT NULL,
	query     TEXT NOT NULL DEFAULT '',
	cited_at  TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_memory_citations_item ON memory_citations(item_id, cited_at);

CREATE TABLE IF NOT EXISTS memory_runs (
	id               TEXT PRIMARY KEY,
	phase            TEXT NOT NULL,
	model_id         TEXT NOT NULL DEFAULT '',
	reasoning_effort TEXT NOT NULL DEFAULT '',
	routed_account   TEXT NOT NULL DEFAULT '',
	input_count      INTEGER NOT NULL DEFAULT 0,
	tokens_in        INTEGER NOT NULL DEFAULT 0,
	tokens_out       INTEGER NOT NULL DEFAULT 0,
	duration_ms      INTEGER NOT NULL DEFAULT 0,
	budget_retried   INTEGER NOT NULL DEFAULT 0,
	budget_fallback  INTEGER NOT NULL DEFAULT 0,
	status           TEXT NOT NULL,
	error            TEXT NOT NULL DEFAULT '',
	snapshot_dir     TEXT NOT NULL DEFAULT '',
	created_at       TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_memory_runs_phase ON memory_runs(phase, created_at);
`
