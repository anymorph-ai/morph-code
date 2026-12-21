package memory

import (
	"encoding/json"
	"time"
)

// Scope defines whether a memory item applies globally to a member or to a single canonical repository.
type Scope string

const (
	ScopeGlobal  Scope = "global"
	ScopeProject Scope = "project"
)

// ItemKind classifies the nature of a stored memory item.
type ItemKind string

const (
	KindPreference ItemKind = "preference"
	KindFeedback   ItemKind = "feedback"
	KindDecision   ItemKind = "decision"
	KindPitfall    ItemKind = "pitfall"
	KindWorkflow   ItemKind = "workflow"
	KindFact       ItemKind = "fact"
	KindReference  ItemKind = "reference"
)

// Stability marks how long an extracted memory is expected to remain relevant.
type Stability string

const (
	StabilityDurable    Stability = "durable"
	StabilityActiveWork Stability = "active_work"
	StabilityEphemeral  Stability = "ephemeral"
)

// Source records how a memory item was created.
type Source string

const (
	SourceAuto         Source = "auto"
	SourceManual       Source = "manual"
	SourceLegacyImport Source = "legacy_import"
)

// ItemStatus tracks the lifecycle state of a memory item.
type ItemStatus string

const (
	StatusActive     ItemStatus = "active"
	StatusSuperseded ItemStatus = "superseded"
	StatusArchived   ItemStatus = "archived"
	StatusForgotten  ItemStatus = "forgotten"
)

// JobType identifies background pipeline work units.
type JobType string

const (
	JobExtract     JobType = "extract"
	JobConsolidate JobType = "consolidate"
)

// JobState tracks lease queue state transitions.
type JobState string

const (
	JobPending  JobState = "pending"
	JobRunning  JobState = "running"
	JobDone     JobState = "done"
	JobFailed   JobState = "failed"
	JobDeferred JobState = "deferred"
)

// ThreadMemoryMode controls how an individual thread interacts with local memory.
type ThreadMemoryMode string

const (
	MemoryModeInherit  ThreadMemoryMode = "inherit"
	MemoryModeReadOnly ThreadMemoryMode = "read_only"
	MemoryModeTeamOnly ThreadMemoryMode = "team_only"
	MemoryModeOff      ThreadMemoryMode = "off"
)

// NormalizeThreadMemoryMode normalizes empty or unknown values to inherit.
func NormalizeThreadMemoryMode(raw string) ThreadMemoryMode {
	switch raw {
	case string(MemoryModeReadOnly):
		return MemoryModeReadOnly
	case string(MemoryModeTeamOnly):
		return MemoryModeTeamOnly
	case string(MemoryModeOff):
		return MemoryModeOff
	default:
		return MemoryModeInherit
	}
}

// Config is persisted in <DataRoot>/members/<memberKey>/memories/memory.config.json.
type Config struct {
	Enabled                    bool     `json:"enabled"`
	AllowToolAssistedMemories  bool     `json:"allowToolAssistedMemories"`
	IncludeImportedSessions    bool     `json:"includeImportedSessions"`
	ExtractModel               string   `json:"extractModel"`
	ExtractReasoningEffort     string   `json:"extractReasoningEffort"`
	ConsolidateModel           string   `json:"consolidateModel"`
	IdleMinutes                int      `json:"idleMinutes"`
	ConsolidateMinOutputs      int      `json:"consolidateMinOutputs"`
	ConsolidateCooldownMinutes int      `json:"consolidateCooldownMinutes"`
	ConsolidateMaxAgeHours     int      `json:"consolidateMaxAgeHours"`
	MinAgyQuotaPct             int      `json:"minAgyQuotaPct"`
	MaxGlobalSummaryTokens     int      `json:"maxGlobalSummaryTokens"`
	MaxProjectSummaryTokens    int      `json:"maxProjectSummaryTokens"`
	MaxGlobalMemoryTokens      int      `json:"maxGlobalMemoryTokens"`
	MaxProjectMemoryTokens     int      `json:"maxProjectMemoryTokens"`
	DisableCodexNativeMemory   bool     `json:"disableCodexNativeMemory"`
	DisableClaudeAutoMemory    bool     `json:"disableClaudeAutoMemory"`
	ExcludedRepoKeys           []string `json:"excludedRepoKeys"`
}

// MemoryItem is the canonical structured memory record stored in memory.db.
type MemoryItem struct {
	ID              string     `json:"id"`
	Scope           Scope      `json:"scope"`
	RepoKey         string     `json:"repoKey,omitempty"`
	Kind            ItemKind   `json:"kind"`
	Title           string     `json:"title"`
	Content         string     `json:"content"`
	Confidence      float64    `json:"confidence"`
	Stability       Stability  `json:"stability"`
	Source          Source     `json:"source"`
	Pinned          bool       `json:"pinned"`
	Status          ItemStatus `json:"status"`
	SupersededBy    string     `json:"supersededBy,omitempty"`
	Entities        []string   `json:"entities,omitempty"`
	EvidenceQuote   string     `json:"evidenceQuote,omitempty"`
	SourceThreadID  string     `json:"sourceThreadId,omitempty"`
	SourceMsgSeq    int        `json:"sourceMsgSeq,omitempty"`
	ObservedDate    string     `json:"observedDate,omitempty"`
	FirstSeenAt     time.Time  `json:"firstSeenAt"`
	LastConfirmedAt time.Time  `json:"lastConfirmedAt"`
	ConfirmCount    int        `json:"confirmCount"`
	UsageCount      int        `json:"usageCount"`
	LastUsedAt      *time.Time `json:"lastUsedAt,omitempty"`
	UpdatedAt       time.Time  `json:"updatedAt"`
	SuggestedPrune  string     `json:"suggestedPrune,omitempty"`
	ShareSuggested  bool       `json:"shareSuggested,omitempty"`
	ShareReason     string     `json:"shareReason,omitempty"`
}

// PersonalSyncResult reports the outcome of a last-write-wins sync of personal memory_items.
type PersonalSyncResult struct {
	Applied    int          `json:"applied"`
	Skipped    int          `json:"skipped"`
	ServerTime time.Time    `json:"serverTime"`
	Items      []MemoryItem `json:"items"`
}

// MemoryJob represents a lease-managed job in memory_jobs.
type MemoryJob struct {
	ID             string     `json:"id"`
	JobType        JobType    `json:"jobType"`
	TargetKey      string     `json:"targetKey"`
	State          JobState   `json:"state"`
	LeaseOwner     string     `json:"leaseOwner,omitempty"`
	LeaseExpiresAt *time.Time `json:"leaseExpiresAt,omitempty"`
	Attempts       int        `json:"attempts"`
	NextRetryAt    *time.Time `json:"nextRetryAt,omitempty"`
	LastError      string     `json:"lastError,omitempty"`
	UpdatedAt      time.Time  `json:"updatedAt"`
}

// MemoryWatermark tracks incremental extraction progress per thread.
type MemoryWatermark struct {
	ThreadID           string     `json:"threadId"`
	RepoKey            string     `json:"repoKey,omitempty"`
	LastExtractedSeq   int        `json:"lastExtractedSeq"`
	LastExtractedMsgAt *time.Time `json:"lastExtractedMsgAt,omitempty"`
	LastHash           string     `json:"lastHash,omitempty"`
	ExtractCount       int        `json:"extractCount"`
	SkippedReason      string     `json:"skippedReason,omitempty"`
	UpdatedAt          time.Time  `json:"updatedAt"`
}

// Stage1Item is a single validated extraction item from Phase 1.
type Stage1Item struct {
	Kind           ItemKind      `json:"kind"`
	Scope          Scope         `json:"scope"`
	Title          string        `json:"title"`
	Content        string        `json:"content"`
	Confidence     float64       `json:"confidence"`
	Stability      Stability     `json:"stability"`
	Entities       []string      `json:"entities"`
	EvidenceQuote  string        `json:"evidence_quote"`
	SourceMsgSeq   int           `json:"source_msg_seq"`
	ObservedDate   string        `json:"observed_date"`
	SupersedesHint string        `json:"supersedes_hint"`
	ShareCandidate bool      `json:"shareCandidate,omitempty"`
	ShareReason    string    `json:"shareReason,omitempty"`
}

// UnmarshalJSON accepts both camelCase (shareCandidate/shareReason) and snake_case
// (share_candidate/share_reason) emitted by Phase 1 structured JSON output.
func (s *Stage1Item) UnmarshalJSON(data []byte) error {
	type stage1ItemAlias Stage1Item
	var aux struct {
		stage1ItemAlias
		SnakeShareCandidate *bool   `json:"share_candidate"`
		SnakeShareReason    *string `json:"share_reason"`
	}
	if err := json.Unmarshal(data, &aux); err != nil {
		return err
	}
	*s = Stage1Item(aux.stage1ItemAlias)
	if !s.ShareCandidate && aux.SnakeShareCandidate != nil {
		s.ShareCandidate = *aux.SnakeShareCandidate
	}
	if s.ShareReason == "" && aux.SnakeShareReason != nil {
		s.ShareReason = *aux.SnakeShareReason
	}
	return nil
}

// Stage1Payload is the strict JSON output schema produced by Phase 1 (gpt-6-luna).
type Stage1Payload struct {
	NoDurableSignal bool         `json:"no_durable_signal"`
	RolloutSlug     string       `json:"rollout_slug"`
	RolloutSummary  string       `json:"rollout_summary"`
	Items           []Stage1Item `json:"items"`
}

// Stage1Output is a persisted Phase 1 extraction record waiting for Phase 2 consolidation.
type Stage1Output struct {
	ID                string    `json:"id"`
	ThreadID          string    `json:"threadId"`
	RepoKey           string    `json:"repoKey,omitempty"`
	SeqFrom           int       `json:"seqFrom"`
	SeqTo             int       `json:"seqTo"`
	Slug              string    `json:"slug"`
	RolloutSummary    string    `json:"rolloutSummary"`
	RawJSON           string    `json:"rawJson"`
	ModelUsed         string    `json:"modelUsed"`
	TokensIn          int       `json:"tokensIn"`
	TokensOut         int       `json:"tokensOut"`
	CreatedAt         time.Time `json:"createdAt"`
	ConsolidatedRunID string    `json:"consolidatedRunId,omitempty"`
}

// RolloutSummary represents a stored per-thread summary file/index entry.
type RolloutSummary struct {
	ThreadID       string    `json:"threadId"`
	RepoKey        string    `json:"repoKey,omitempty"`
	Slug           string    `json:"slug"`
	FileName       string    `json:"fileName"`
	RolloutSummary string    `json:"rolloutSummary"`
	Content        string    `json:"content,omitempty"`
	UpdatedAt      time.Time `json:"updatedAt"`
}

// MemoryCitation records a retrieval hit for ranking feedback.
type MemoryCitation struct {
	ID       string    `json:"id"`
	ItemID   string    `json:"itemId"`
	ThreadID string    `json:"threadId,omitempty"`
	ToolName string    `json:"toolName"`
	Query    string    `json:"query,omitempty"`
	CitedAt  time.Time `json:"citedAt"`
}

// MemoryRun logs one Phase 1 or Phase 2 execution for observability and UI diagnostics.
type MemoryRun struct {
	ID              string    `json:"id"`
	Phase           string    `json:"phase"`
	ModelID         string    `json:"modelId"`
	ReasoningEffort string    `json:"reasoningEffort,omitempty"`
	RoutedAccount   string    `json:"routedAccount,omitempty"`
	InputCount      int       `json:"inputCount"`
	TokensIn        int       `json:"tokensIn"`
	TokensOut       int       `json:"tokensOut"`
	DurationMS      int64     `json:"durationMs"`
	BudgetRetried   bool      `json:"budgetRetried"`
	BudgetFallback  bool      `json:"budgetFallback"`
	Status          string    `json:"status"`
	Error           string    `json:"error,omitempty"`
	SnapshotDir     string    `json:"snapshotDir,omitempty"`
	CreatedAt       time.Time `json:"createdAt"`
}

// SnapshotInfo describes a pre-consolidation backup snapshot available for rollback.
type SnapshotInfo struct {
	ID        string    `json:"id"`
	Path      string    `json:"path,omitempty"`
	CreatedAt time.Time `json:"createdAt"`
	ItemCount int       `json:"itemCount"`
}

// SearchResult wraps a matched memory item or rollout summary with relevance score.
type SearchResult struct {
	Item    *MemoryItem     `json:"item,omitempty"`
	Rollout *RolloutSummary `json:"rollout,omitempty"`
	Score   float64         `json:"score"`
	Snippet string          `json:"snippet,omitempty"`
}

// Status summarizes live pipeline state for GET /v1/code/memory/status.
type Status struct {
	Enabled               bool       `json:"enabled"`
	PendingExtractCount   int        `json:"pendingExtractCount"`
	UnconsolidatedCount   int        `json:"unconsolidatedCount"`
	TotalItems            int        `json:"totalItems"`
	ActiveItems           int        `json:"activeItems"`
	PinnedItems           int        `json:"pinnedItems"`
	SuggestedPruneCount   int        `json:"suggestedPruneCount"`
	RolloutCount          int        `json:"rolloutCount"`
	SnapshotCount         int        `json:"snapshotCount"`
	LastExtractAt         *time.Time `json:"lastExtractAt,omitempty"`
	LastConsolidateAt     *time.Time `json:"lastConsolidateAt,omitempty"`
	LastError             string     `json:"lastError,omitempty"`
	LastErrorPhase        string     `json:"lastErrorPhase,omitempty"`
	AgyQuotaRemainingPct  *float64   `json:"agyQuotaRemainingPct,omitempty"`
	AgyQuotaGuardBlocked  bool       `json:"agyQuotaGuardBlocked"`
	MinAgyQuotaPct        int        `json:"minAgyQuotaPct"`
	Consolidating         bool       `json:"consolidating"`
	Extracting            bool       `json:"extracting"`
	RepoKeys              []string   `json:"repoKeys"`
}

// SummariesResponse carries global and optional project markdown documents.
type SummariesResponse struct {
	RepoKey              string `json:"repoKey,omitempty"`
	GlobalSummary        string `json:"globalSummary"`
	GlobalSummaryTokens  int    `json:"globalSummaryTokens"`
	GlobalHandbook       string `json:"globalHandbook"`
	GlobalHandbookTokens int    `json:"globalHandbookTokens"`
	ProjectSummary       string `json:"projectSummary,omitempty"`
	ProjectSummaryTokens int    `json:"projectSummaryTokens"`
	ProjectHandbook      string `json:"projectHandbook,omitempty"`
	ProjectHandbookTokens int   `json:"projectHandbookTokens"`
}
