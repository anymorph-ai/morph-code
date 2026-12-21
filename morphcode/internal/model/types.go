package model

import (
	"slices"
	"strconv"
	"strings"
	"time"
)

type Provider string

const (
	ProviderAgy          Provider = "agy"
	ProviderClaude       Provider = "claude"
	ProviderCodex        Provider = "codex"
	ProviderDeepSeek     Provider = "deepseek"
	ProviderOrchestrator Provider = "orchestrator"
)

const (
	// ModelOrchestrator is the virtual model ID users select in the model picker to run the
	// morphcode Go Orchestrator backed by HarnessConfig.OrchestratorModel and WorkerHarnesses.
	ModelOrchestrator        = "orchestrator"
	DefaultOrchestratorModel = "claude/claude-sonnet-5-5"
)

type ExecutionTarget string

const (
	TargetCloud ExecutionTarget = "cloud"
	TargetLocal ExecutionTarget = "local"
)

// Normalized returns local by default in the local-first daemon, preserving cloud if explicitly set.
func (t ExecutionTarget) Normalized() ExecutionTarget {
	if t == TargetCloud {
		return TargetCloud
	}
	return TargetLocal
}

type AccessMode string

const (
	AccessDefaultPermissions AccessMode = "default_permissions"
	AccessFullAccess         AccessMode = "full_access"
	AccessPlan               AccessMode = "plan"
)

// Normalized maps shorthand aliases and empty/unknown values to a canonical AccessMode
// so persisted threads and API responses never emit an unrecognized mode string.
func (m AccessMode) Normalized() AccessMode {
	switch strings.ToLower(strings.TrimSpace(string(m))) {
	case string(AccessFullAccess), "full", "full-access", "fullaccess":
		return AccessFullAccess
	case string(AccessPlan):
		return AccessPlan
	default:
		return AccessDefaultPermissions
	}
}

type ReasoningEffort string

const (
	EffortLow    ReasoningEffort = "low"
	EffortMedium ReasoningEffort = "medium"
	EffortHigh   ReasoningEffort = "high"
	EffortXHigh  ReasoningEffort = "xhigh"
	EffortMax    ReasoningEffort = "max"
)

// Efforts are the reasoning efforts Morph Code offers, lowest first. Claude and Codex models take all of them; an agy
// model takes the tiers agy lists for it, and DeepSeek the three levels its API takes.
var Efforts = []ReasoningEffort{EffortLow, EffortMedium, EffortHigh, EffortXHigh, EffortMax}

// Valid reports whether Morph Code offers the effort.
func (e ReasoningEffort) Valid() bool {
	return slices.Contains(Efforts, e)
}

// Nearest is the level a model runs the effort at, among its levels lowest first: the effort itself when the model
// has it, else the nearest level above it, so a turn never reasons less than picked, else the model's highest. A
// model that takes no effort, and an effort Morph Code does not offer, leave the effort as it is.
func (e ReasoningEffort) Nearest(levels []ReasoningEffort) ReasoningEffort {
	if len(levels) == 0 || !e.Valid() || slices.Contains(levels, e) {
		return e
	}
	for _, level := range levels {
		if slices.Index(Efforts, level) > slices.Index(Efforts, e) {
			return level
		}
	}
	return levels[len(levels)-1]
}

type ThreadStatus string

const (
	ThreadIdle             ThreadStatus = "idle"
	ThreadRunning          ThreadStatus = "running"
	ThreadAwaitingApproval ThreadStatus = "awaiting_approval"
	ThreadError            ThreadStatus = "error"
)

type ApprovalDecision string

const (
	ApprovalPending     ApprovalDecision = "pending"
	ApprovalAllowOnce   ApprovalDecision = "allow_once"
	ApprovalAllowThread ApprovalDecision = "allow_thread"
	ApprovalAllowPrefix ApprovalDecision = "allow_prefix"
	ApprovalDenied      ApprovalDecision = "denied"
)

// SensitiveActionKinds never permit allow_thread or allow_prefix (must be confirmed per action).
var SensitiveActionKinds = map[string]bool{
	"auth_or_payment":       true,
	"vault_secret_use":      true,
	"local_bank_transfer":   true,
	"send_customer_message": true,
	"send_team_message":     true,
	"space_write":           true,
	"local_kakao_send":      true,
	"local_hometax_issue":   true,
	"plan_approval":         true,
}

func AllowsThreadWideApproval(actionKind string) bool {
	return !SensitiveActionKinds[actionKind]
}

// AllowsPrefixApproval reports whether a reusable command/action prefix allowlist rule may be saved.
func AllowsPrefixApproval(actionKind string) bool {
	return AllowsThreadWideApproval(actionKind)
}

// ApprovalRule remembers an approved command or action prefix for a member (globally or per project).
type ApprovalRule struct {
	ID         string `json:"id"`
	MemberID   string `json:"memberId"`
	ProjectID  string `json:"projectId,omitempty"`
	ActionKind string `json:"actionKind,omitempty"`
	Prefix     string `json:"prefix"`
	CreatedAt  string `json:"createdAt"`
}

// TokenUsage tracks input, output, cached, and active context window token counts for a thread.
// ContextBreakdown estimates how the active context window is split across system, tool, cache, and chat tokens.
type ContextBreakdown struct {
	SystemTokens       int64 `json:"systemTokens,omitempty"`
	ToolTokens         int64 `json:"toolTokens,omitempty"`
	CacheTokens        int64 `json:"cacheTokens,omitempty"`
	ConversationTokens int64 `json:"conversationTokens,omitempty"`
}

// AutoTier classifies the computational tier chosen by Morph Code's Auto model router.
type AutoTier string

const (
	AutoTierFast     AutoTier = "fast"
	AutoTierBalanced AutoTier = "balanced"
	AutoTierDeep     AutoTier = "deep"
)

// AutoRoutingDecision records why the Auto router selected a concrete provider, model, and effort for a turn.
type AutoRoutingDecision struct {
	Tier           AutoTier        `json:"tier"`
	Domain         string          `json:"domain,omitempty"` // coding, design, research, chat
	Provider       Provider        `json:"provider"`
	ModelID        string          `json:"modelId"` // full provider/wire model id
	Effort         ReasoningEffort `json:"effort,omitempty"`
	Reason         string          `json:"reason"`               // first_turn, plan_mode, warm_sticky, warm_effort_adjust, escalated, ttl_expired, low_context, compaction_reset, fallback
	Classifier     string          `json:"classifier,omitempty"` // rule, llm, sticky
	ClassifierMs   int64           `json:"classifierMs,omitempty"`
	CachePreserved bool            `json:"cachePreserved,omitempty"`
}

type TokenUsage struct {
	InputTokens      int64             `json:"inputTokens"`
	OutputTokens     int64             `json:"outputTokens"`
	ReasoningTokens  int64             `json:"reasoningTokens,omitempty"`
	CacheReadTokens  int64             `json:"cacheReadTokens,omitempty"`
	CacheWriteTokens int64             `json:"cacheWriteTokens,omitempty"`
	ContextTokens    int64             `json:"contextTokens"`
	ContextWindow    int64             `json:"contextWindow"`
	TotalCostUSD     float64           `json:"totalCostUsd,omitempty"`
	Breakdown        *ContextBreakdown `json:"breakdown,omitempty"`
}

// CompactionMeta records a context compaction event on a turn block or system message.
// Display layers render only a concise divider ("Compacted") with optional token counts;
// Summary is internal handoff context for non-native fallback sessions and is never shown as chat prose.
type CompactionMeta struct {
	Trigger    string `json:"trigger,omitempty"` // "auto" or "manual"
	Native     bool   `json:"native,omitempty"`
	PreTokens  int64  `json:"preTokens,omitempty"`
	PostTokens int64  `json:"postTokens,omitempty"`
	Summary    string `json:"summary,omitempty"`
}

// ProjectScript is a member-configured command attached to a project (setup, dev, test, lint, custom), or one a
// repository declares in its morph.json. RunOnWorktree is the original flag; RunOnWorktreeCreate is its morph.json
// spelling, and either runs the script in a thread's new worktree.
type ProjectScript struct {
	ID            string `json:"id"`
	Name          string `json:"name"`
	Command       string `json:"command"`
	Kind          string `json:"kind"` // setup, dev, test, lint, custom
	RunOnWorktree bool   `json:"runOnWorktree,omitempty"`
	Icon          string `json:"icon,omitempty"`   // play, test, lint, configure, build, debug
	Source        string `json:"source,omitempty"` // project, morph.json
	// RunOnWorktreeCreate runs the script in a thread's worktree right after it is created. Async (default true)
	// lets the thread start without waiting for it.
	RunOnWorktreeCreate bool  `json:"runOnWorktreeCreate,omitempty"`
	Async               *bool `json:"async,omitempty"`
	// StopOnSettle marks a long-running script (a dev server) to stop when its thread settles; RunOnSettle runs the
	// script in the thread's worktree when the thread settles or is archived.
	StopOnSettle    bool   `json:"stopOnSettle,omitempty"`
	RunOnSettle     bool   `json:"runOnSettle,omitempty"`
	PreviewURL      string `json:"previewUrl,omitempty"`
	AutoOpenPreview bool   `json:"autoOpenPreview,omitempty"`
}

// RunsOnWorktreeCreate reports whether the script runs in a thread's new worktree.
func (s ProjectScript) RunsOnWorktreeCreate() bool { return s.RunOnWorktree || s.RunOnWorktreeCreate }

// IsAsyncWorktreeCreate reports whether a worktree-create script runs in the background; unset means async.
func (s ProjectScript) IsAsyncWorktreeCreate() bool { return s.Async == nil || *s.Async }

// PreviewPreset configures one lightweight managed preview target for a repository.
type PreviewPreset struct {
	ID                 string            `json:"id"`
	Name               string            `json:"name"`
	Cwd                string            `json:"cwd,omitempty"`
	Command            string            `json:"command,omitempty"`
	BuildCommand       string            `json:"buildCommand,omitempty"`
	DistDir            string            `json:"distDir,omitempty"`
	Path               string            `json:"path,omitempty"`
	ReadyPath          string            `json:"readyPath,omitempty"`
	Mode               string            `json:"mode,omitempty"` // "dev" or "static"
	Env                map[string]string `json:"env,omitempty"`
	IdleTimeoutSeconds int               `json:"idleTimeoutSeconds,omitempty"`
	Source             string            `json:"source,omitempty"` // "morph.json", "script", "auto"
}

// RepoPreviewConfig configures managed previews in morph.json.
type RepoPreviewConfig struct {
	DefaultPreset      string          `json:"defaultPreset,omitempty"`
	IdleTimeoutSeconds int             `json:"idleTimeoutSeconds,omitempty"`
	Presets            []PreviewPreset `json:"presets,omitempty"`
}

// PreviewSession describes the daemon's currently managed preview server instance.
type PreviewSession struct {
	ID                 string `json:"id"`
	ProjectID          string `json:"projectId"`
	ThreadID           string `json:"threadId,omitempty"`
	Branch             string `json:"branch,omitempty"`
	Worktree           bool   `json:"worktree,omitempty"`
	Cwd                string `json:"cwd"`
	PresetID           string `json:"presetId"`
	PresetName         string `json:"presetName"`
	Mode               string `json:"mode"`  // "dev" or "static"
	State              string `json:"state"` // "starting", "building", "ready", "sleeping", "error", "stopped"
	URL                string `json:"url,omitempty"`
	BaseURL            string `json:"baseUrl,omitempty"`
	Path               string `json:"path,omitempty"`
	Port               int    `json:"port,omitempty"`
	PID                int    `json:"pid,omitempty"`
	RSSBytes           int64  `json:"rssBytes,omitempty"`
	IdleTimeoutSeconds int    `json:"idleTimeoutSeconds,omitempty"`
	StartedAt          string `json:"startedAt,omitempty"`
	ReadyAt            string `json:"readyAt,omitempty"`
	LastActivityAt     string `json:"lastActivityAt,omitempty"`
	Error              string `json:"error,omitempty"`
	Logs               string `json:"logs,omitempty"`
}

// PreviewStatusResponse reports discovered preview presets and managed preview sessions in the pool.
type PreviewStatusResponse struct {
	Presets         []PreviewPreset  `json:"presets"`
	DefaultPreset   string           `json:"defaultPreset,omitempty"`
	Session         *PreviewSession  `json:"session,omitempty"`
	ActiveSession   *PreviewSession  `json:"activeSession,omitempty"`
	Sessions        []PreviewSession `json:"sessions,omitempty"`
	LiveDevCount    int              `json:"liveDevCount,omitempty"`
	MaxLiveDevSlots int              `json:"maxLiveDevSlots,omitempty"`
	TotalRSSBytes   int64            `json:"totalRssBytes,omitempty"`
}

// RepoProjectConfig is the project configuration a repository checks in as morph.json at its root.
type RepoProjectConfig struct {
	IconPath                    string             `json:"iconPath,omitempty"`
	DefaultThreadEnvMode        string             `json:"defaultThreadEnvMode,omitempty"` // local, worktree, cloud
	WorktreeSubmodules          string             `json:"worktreeSubmodules,omitempty"`   // recursive, top-level, none
	WorktreeSparsePatternsPath  string             `json:"worktreeSparsePatternsPath,omitempty"`
	AutoCleanupWorktreeOnSettle *bool              `json:"autoCleanupWorktreeOnSettle,omitempty"`
	Scripts                     []ProjectScript    `json:"scripts,omitempty"`
	Preview                     *RepoPreviewConfig `json:"preview,omitempty"`
}

// EffectiveProjectConfig is a project's configuration after member overrides, morph.json, and built-in defaults.
type EffectiveProjectConfig struct {
	DefaultThreadEnvMode        string             `json:"defaultThreadEnvMode,omitempty"`
	IconPath                    string             `json:"iconPath,omitempty"`
	WorktreeSubmodules          string             `json:"worktreeSubmodules,omitempty"`
	WorktreeSparsePatternsPath  string             `json:"worktreeSparsePatternsPath,omitempty"`
	AutoCleanupWorktreeOnSettle bool               `json:"autoCleanupWorktreeOnSettle"`
	HasRepoConfig               bool               `json:"hasRepoConfig"`
	ConfigError                 string             `json:"configError,omitempty"`
	Scripts                     []ProjectScript    `json:"scripts"`
	Preview                     *RepoPreviewConfig `json:"preview,omitempty"`
}

// WorktreeCleanupEntry reports what happened to one thread's worktree during cleanup.
type WorktreeCleanupEntry struct {
	ThreadID     string `json:"threadId"`
	WorktreePath string `json:"worktreePath"`
	Branch       string `json:"branch,omitempty"`
	Status       string `json:"status"` // cleaned, skipped_dirty, skipped_running, skipped_shared, skipped_main, error
	Reason       string `json:"reason,omitempty"`
}

// WorktreeCleanupResult lists the worktrees a cleanup removed and the ones it kept.
type WorktreeCleanupResult struct {
	Cleaned []WorktreeCleanupEntry `json:"cleaned"`
	Skipped []WorktreeCleanupEntry `json:"skipped"`
}

// Account holds routing metadata and credentials for one subscription/API account.
// Credentials are never serialized into API responses.
type Account struct {
	ID              string     `json:"id"`
	Provider        Provider   `json:"provider"`
	Email           string     `json:"email"`
	AvatarURL       string     `json:"avatarUrl,omitempty"`
	Plan            string     `json:"plan"` // ultra, pro, max20x, team, plus, free, api
	AccessToken     string     `json:"-"`
	RefreshToken    string     `json:"-"`
	APIKey          string     `json:"-"`
	BaseURL         string     `json:"baseUrl,omitempty"`
	ExpiresAt       *time.Time `json:"expiresAt,omitempty"`
	AccountUUID     string     `json:"accountUuid,omitempty"`
	ProjectID       string     `json:"projectId,omitempty"`
	ProfileDir      string     `json:"profileDir,omitempty"`
	ProxyURL        string     `json:"-"`
	ProxyLabel      string     `json:"proxyLabel,omitempty"`
	Quota5hPct      float64    `json:"quota5hPct"`
	Quota7dPct      float64    `json:"quota7dPct"`
	Reset5hAt       *time.Time `json:"reset5hAt,omitempty"`
	Reset7dAt       *time.Time `json:"reset7dAt,omitempty"`
	QuotaUpdatedAt  *time.Time `json:"quotaUpdatedAt,omitempty"`
	EstimatedTokens int64      `json:"estimatedTokens"`
	IsOwnerSeat     bool       `json:"isOwnerSeat"`
	OwnerMemberID   string     `json:"ownerMemberId,omitempty"`
	Paused          bool       `json:"paused"`
	PreferDrain     bool       `json:"preferDrain,omitempty"`
	LastWarmupAt    *time.Time `json:"lastWarmupAt,omitempty"`
	CooldownUntil   *time.Time `json:"cooldownUntil,omitempty"`
	LastError       string     `json:"lastError,omitempty"`
	// NeedsVerification holds the account out of routing until its provider lifts an identity check, as Google does
	// when it asks the owner of an Antigravity account to verify it in a browser. The next usage check that passes
	// clears it. VerificationURL is the page the provider named for the check, empty when it named none.
	NeedsVerification bool   `json:"needsVerification,omitempty"`
	VerificationURL   string `json:"verificationUrl,omitempty"`
	// SyncSource names the source an account was mirrored or synced from, such as "cloud:aaron", "maclogin:aaron@mac",
	// or "relay:aaron". The originating daemon refreshes the token and the sync brings only the access token. Empty for
	// an account signed in to this morphcode daemon itself.
	SyncSource string `json:"syncSource,omitempty"`
}

// AccountPublicView is safe to return over HTTP APIs and render in Morph settings.
type AccountPublicView struct {
	ID              string     `json:"id"`
	Provider        Provider   `json:"provider"`
	Email           string     `json:"email"`
	AvatarURL       string     `json:"avatarUrl,omitempty"`
	Plan            string     `json:"plan"`
	BaseURL         string     `json:"baseUrl,omitempty"`
	AccountUUID     string     `json:"accountUuid,omitempty"`
	ProjectID       string     `json:"projectId,omitempty"`
	ProfileDir      string     `json:"profileDir,omitempty"`
	ProxyLabel      string     `json:"proxyLabel,omitempty"`
	Quota5hPct      float64    `json:"quota5hPct"`
	Quota7dPct      float64    `json:"quota7dPct"`
	Reset5hAt       *time.Time `json:"reset5hAt,omitempty"`
	Reset7dAt       *time.Time `json:"reset7dAt,omitempty"`
	QuotaUpdatedAt  *time.Time `json:"quotaUpdatedAt,omitempty"`
	ExpiresAt       *time.Time `json:"expiresAt,omitempty"`
	HasRefreshToken bool       `json:"hasRefreshToken,omitempty"`
	EstimatedTokens int64      `json:"estimatedTokens"`
	IsOwnerSeat     bool       `json:"isOwnerSeat"`
	OwnerMemberID   string     `json:"ownerMemberId,omitempty"`
	Paused          bool       `json:"paused"`
	PreferDrain     bool       `json:"preferDrain,omitempty"`
	LastWarmupAt    *time.Time `json:"lastWarmupAt,omitempty"`
	Pinned          bool       `json:"pinned,omitempty"`
	Healthy         bool       `json:"healthy"`
	NeedsReauth     bool       `json:"needsReauth,omitempty"`
	ProxyDuplicate  bool       `json:"proxyDuplicate,omitempty"`
	CooldownUntil   *time.Time `json:"cooldownUntil,omitempty"`
	LastError       string     `json:"lastError,omitempty"`
	// CutoffWindow ("5h" or "7d") and CutoffLimitPct (used % threshold, e.g. 98, 99, 100)
	// are populated when routing excludes the account due to a quota cutoff rather than an active cooldown.
	CutoffWindow   string  `json:"cutoffWindow,omitempty"`
	CutoffLimitPct float64 `json:"cutoffLimitPct,omitempty"`
	// NeedsVerification and VerificationURL mirror Account: routing skips the account until its owner passes the
	// provider's identity check at VerificationURL.
	NeedsVerification bool   `json:"needsVerification,omitempty"`
	VerificationURL   string `json:"verificationUrl,omitempty"`
	SyncSource        string `json:"syncSource,omitempty"`
}

type ModelOption struct {
	ID                string `json:"id"`
	Name              string `json:"name"`
	Provider          string `json:"provider"`
	Detail            string `json:"detail"`
	Available         bool   `json:"available"`
	UnavailableReason string `json:"unavailableReason,omitempty"`
	// Efforts are the reasoning efforts the model runs at, lowest first; empty for a model that takes none, such as
	// an agy model listed without tiers. Apps that find no list fall back to the four levels runners offered before.
	Efforts []ReasoningEffort `json:"efforts"`
}

// ProjectKind tells a member's folder projects from the project that holds their conversations.
type ProjectKind string

const (
	// ProjectFolder is a folder the member works in, usually one git repository.
	ProjectFolder ProjectKind = ""
	// ProjectChats holds the member's conversations that belong to no folder, such as mail or research. Each
	// member has one per host, and each of its threads works in a folder of its own (Thread.WorktreePath).
	ProjectChats ProjectKind = "chats"
)

type Project struct {
	ID            string          `json:"id"`
	MemberID      string          `json:"memberId"`
	Name          string          `json:"name"`
	Kind          ProjectKind     `json:"kind,omitempty"`
	WorkspacePath string          `json:"workspacePath"`
	RepoURL       string          `json:"repoUrl,omitempty"`
	DefaultTarget ExecutionTarget `json:"defaultTarget"`
	DefaultModel  string          `json:"defaultModel"`
	Scripts       []ProjectScript `json:"scripts,omitempty"`
	// AutoCleanupWorktreeOnSettle and DefaultThreadEnvMode override the repository's morph.json when set.
	AutoCleanupWorktreeOnSettle *bool  `json:"autoCleanupWorktreeOnSettle,omitempty"`
	DefaultThreadEnvMode        string `json:"defaultThreadEnvMode,omitempty"`
	// AdditionalRepos are sibling repositories the project works across beside WorkspacePath (ENG-7636).
	AdditionalRepos []ProjectRepo `json:"additionalRepos,omitempty"`
	CreatedAt       string        `json:"createdAt"`
	UpdatedAt       string        `json:"updatedAt"`
}

// TitleStyle is how a new thread is named from its first request.
type TitleStyle string

const (
	// TitleStyleSummary is a short noun phrase, the default.
	TitleStyleSummary TitleStyle = "summary"
	// TitleStyleBracket puts the request's issue key or topic in brackets before the summary.
	TitleStyleBracket TitleStyle = "bracket"
	// TitleStyleCustom follows a format the member wrote, in TitleFormat.
	TitleStyleCustom TitleStyle = "custom"
	// TitleStyleRequest keeps the request's opening words and makes no title.
	TitleStyleRequest TitleStyle = "request"
)

// Valid reports whether the style is one Morph knows; empty is the default style.
func (s TitleStyle) Valid() bool {
	switch s {
	case "", TitleStyleSummary, TitleStyleBracket, TitleStyleCustom, TitleStyleRequest:
		return true
	}
	return false
}

type ThreadLinkedPR struct {
	Number         int    `json:"number"`
	Repo           string `json:"repo,omitempty"`
	URL            string `json:"url"`
	Title          string `json:"title,omitempty"`
	State          string `json:"state,omitempty"`          // open, closed, merged
	ChecksState    string `json:"checksState,omitempty"`    // pending, passing, failing
	ReviewDecision string `json:"reviewDecision,omitempty"` // APPROVED, CHANGES_REQUESTED, REVIEW_REQUIRED
	HeadSHA        string `json:"headSha,omitempty"`
	Watched        bool   `json:"watched,omitempty"`
	WatchUntil     string `json:"watchUntil,omitempty"` // checks, merged
}

type ThreadLinkedIssue struct {
	Key      string `json:"key"`
	Title    string `json:"title,omitempty"`
	URL      string `json:"url,omitempty"`
	Provider string `json:"provider,omitempty"` // linear, github, jira
	State    string `json:"state,omitempty"`
}

// ThreadLinearClose is a Linear issue a thread's archive moved to a completed state. Bringing the thread back into
// the list returns the issue to PreviousState when it is still completed.
type ThreadLinearClose struct {
	Key           string `json:"key"`
	PreviousState string `json:"previousState"`
	ClosedAt      string `json:"closedAt"`
}

type ThreadPRGuide struct {
	HeadSHA      string   `json:"headSha,omitempty"`
	PRNumber     int      `json:"prNumber,omitempty"`
	PRURL        string   `json:"prUrl,omitempty"`
	Title        string   `json:"title,omitempty"`
	Summary      string   `json:"summary"`
	Why          string   `json:"why,omitempty"`
	KeyFiles     []string `json:"keyFiles,omitempty"`
	Risks        []string `json:"risks,omitempty"`
	Verification string   `json:"verification,omitempty"`
	Markdown     string   `json:"markdown,omitempty"`
	UpdatedAt    string   `json:"updatedAt"`
}

// ThreadKind tells a side chat from a regular thread, which has no kind.
type ThreadKind string

const (
	// ThreadKindSide is a side chat: a read-only conversation that starts from its parent thread's context without
	// adding to it, so a member can ask about the work while the parent keeps running. It stays out of thread
	// lists and goes with its parent until the member continues it as a thread of its own.
	ThreadKindSide ThreadKind = "side"
	// ThreadKindSubagent is a read-only child thread that records a delegated subagent's prompt, intermediate
	// tool steps, and final Markdown reply for display in the right inspector panel. It stays out of sidebar
	// lists, notifications, memory extraction, and checkpoints, and is deleted with its parent thread.
	ThreadKindSubagent ThreadKind = "subagent"
)

type Thread struct {
	ID               string     `json:"id"`
	ProjectID        string     `json:"projectId"`
	MemberID         string     `json:"memberId"`
	ParentThreadID   string     `json:"parentThreadId,omitempty"`
	ParentToolCallID string     `json:"parentToolCallId,omitempty"`
	SubagentRole     string     `json:"subagentRole,omitempty"`
	Kind             ThreadKind `json:"kind,omitempty"`
	// SideParentMessageID is, for a side chat, the parent's last message the side chat knows: the parent's
	// conversation up to it is the side chat's history, and later messages reach it with its next request.
	SideParentMessageID string          `json:"sideParentMessageId,omitempty"`
	Title               string          `json:"title"`
	Model               string          `json:"model"`
	Provider            Provider        `json:"provider"`
	LastActiveProvider  Provider        `json:"lastActiveProvider,omitempty"`
	ExecutionTarget     ExecutionTarget `json:"executionTarget"`
	AccessMode          AccessMode      `json:"accessMode,omitempty"`
	ReasoningEffort     ReasoningEffort `json:"reasoningEffort,omitempty"`
	ServiceTier         string          `json:"serviceTier,omitempty"`
	// A thread started by another turn may pin its initial provider's harness without changing project preferences.
	HarnessProvider Provider `json:"harnessProvider,omitempty"`
	HarnessEngine   string   `json:"harnessEngine,omitempty"`
	Branch          string   `json:"branch,omitempty"`
	BaseBranch      string   `json:"baseBranch,omitempty"`
	WorktreePath    string   `json:"worktreePath,omitempty"` // works here instead of the project folder: a worktree on Branch, or a conversation's folder
	// RetiredWorktree is the worktree a cleanup removed after the thread was archived or settled. The thread gets it
	// back when it is brought back into the list or runs again (see ensureThreadWorktree).
	RetiredWorktree *RetiredWorktree `json:"retiredWorktree,omitempty"`
	// WorktreeRetireAt is when the worktree of a thread just archived or settled is cleaned up. The wait leaves time to
	// undo the archive; bringing the thread back clears it.
	WorktreeRetireAt   string       `json:"worktreeRetireAt,omitempty"`
	Status             ThreadStatus `json:"status"`
	Pinned             bool         `json:"pinned,omitempty"`
	RoutedAccountID    string       `json:"routedAccountId,omitempty"`
	RoutedAccountLabel string       `json:"routedAccountLabel,omitempty"`
	// ProviderSessions stores resumable provider session/thread IDs keyed by provider (e.g. "claude", "codex", "agy").
	ProviderSessions         map[string]string `json:"providerSessions,omitempty"`
	ProviderSessionAccountID string            `json:"providerSessionAccountId,omitempty"`
	Usage                    *TokenUsage       `json:"usage,omitempty"`
	SneakyProfile            string            `json:"sneakyProfile,omitempty"`
	SneakyLiveViewURL        string            `json:"sneakyLiveViewUrl,omitempty"`
	ScheduleID               string            `json:"scheduleId,omitempty"` // the scheduled task that started this thread for a run
	UnreadCount              int               `json:"unreadCount"`
	// TitleStyle is how the thread is named from its first request, and TitleFormat the member's format for the
	// custom style. TitleLocked is set when the member manually renames the thread so background refreshes keep it.
	// PendingTitleRefine persists that an auto-named opening or forked thread still awaits its single post-turn-1
	// title refinement across daemon restarts and approval resumes.
	TitleStyle         TitleStyle `json:"titleStyle,omitempty"`
	TitleFormat        string     `json:"titleFormat,omitempty"`
	TitleLocked        bool       `json:"titleLocked,omitempty"`
	PendingTitleRefine bool       `json:"pendingTitleRefine,omitempty"`
	// NextPrompt is the request the member is likely to send next, suggested after the last turn answered. The
	// composer shows it greyed out and Tab fills it in. A new turn clears it.
	NextPrompt string `json:"nextPrompt,omitempty"`
	// Queue holds requests sent while a turn ran, to run in order once it ends.
	Queue []QueuedPrompt `json:"queue,omitempty"`
	// ResumeCount is how many times the daemon restarted during the thread's running turn and picked it up again.
	// A turn that ends clears it.
	ResumeCount int `json:"resumeCount,omitempty"`
	// PausedTurn holds in-progress work from a turn paused by a daemon restart so the next daemon continues the
	// same timeline seamlessly without writing an interruption message into the chat.
	PausedTurn *PausedTurnState `json:"pausedTurn,omitempty"`
	// Goal is the persistent /goal objective restated to the agent on every turn while it is active.
	Goal *ThreadGoal `json:"goal,omitempty"`
	// ArchivedAt is when the member put the thread away. It is empty for a thread in the list.
	ArchivedAt        string              `json:"archivedAt,omitempty"`
	SettledAt         string              `json:"settledAt,omitempty"`
	SnoozedUntil      string              `json:"snoozedUntil,omitempty"`
	SnoozedScheduleID string              `json:"snoozedScheduleId,omitempty"`
	ReviewRequestedAt string              `json:"reviewRequestedAt,omitempty"`
	ReviewReason      string              `json:"reviewReason,omitempty"`
	ReviewScheduleID  string              `json:"reviewScheduleId,omitempty"`
	ReviewRunID       string              `json:"reviewRunId,omitempty"`
	LinkedPRs         []ThreadLinkedPR    `json:"linkedPrs,omitempty"`
	LinkedIssues      []ThreadLinkedIssue `json:"linkedIssues,omitempty"`
	// LinearSyncedArchive is the ArchivedAt whose Linear sync already ran, so one archive closes its issue once.
	// LinearClosed lists the issues that archive moved to completed.
	LinearSyncedArchive string              `json:"linearSyncedArchive,omitempty"`
	LinearClosed        []ThreadLinearClose `json:"linearClosed,omitempty"`
	PRGuide             *ThreadPRGuide      `json:"prGuide,omitempty"`
	// AdditionalWorktrees are the thread's worktrees in the project's sibling repositories, on Branch.
	AdditionalWorktrees []ThreadWorktree `json:"additionalWorktrees,omitempty"`
	// MemoryMode overrides local auto-memory behavior for this thread: "" / "inherit", "team_only", "read_only", or "off".
	MemoryMode string `json:"memoryMode,omitempty"`
	// MemorySnapshot freezes the <morph_memory> summary injected at session start so prompt caches stay intact.
	MemorySnapshot       string `json:"memorySnapshot,omitempty"`
	MemoryTokens         int    `json:"memoryTokens,omitempty"`
	SharedMemoryTokens   int    `json:"sharedMemoryTokens,omitempty"`
	PersonalMemoryTokens int    `json:"personalMemoryTokens,omitempty"`
	MemoryUpdatedAt      string `json:"memoryUpdatedAt,omitempty"`
	// LastAuto* tracks the last Auto-routed turn on this thread so follow-ups preserve warm prompt caches
	// and apply provider-aware effort modulation or unidirectional escalation.
	LastAutoProvider         Provider        `json:"lastAutoProvider,omitempty"`
	LastAutoModel            string          `json:"lastAutoModel,omitempty"`
	LastAutoTier             AutoTier        `json:"lastAutoTier,omitempty"`
	LastAutoEffort           ReasoningEffort `json:"lastAutoEffort,omitempty"`
	LastAutoTurnAt           string          `json:"lastAutoTurnAt,omitempty"`
	LastAutoCompactionCount  int             `json:"lastAutoCompactionCount,omitempty"`
	LastAutoConsecutiveError int             `json:"lastAutoConsecutiveError,omitempty"`
	CreatedAt                string          `json:"createdAt"`
	UpdatedAt                string          `json:"updatedAt"`
	// MessageRevision changes for in-place message edits without changing thread recency.
	MessageRevision uint64 `json:"messageRevision,omitempty"`
}

// IsSide reports whether the thread is a side chat.
func (t Thread) IsSide() bool { return t.Kind == ThreadKindSide }

// IsSubagent reports whether the thread is a read-only subagent child thread.
func (t Thread) IsSubagent() bool { return t.Kind == ThreadKindSubagent }

// IsHiddenChild reports whether the thread is an auxiliary child thread (side chat or subagent)
// excluded from regular thread lists, search, notifications, and memory extraction.
func (t Thread) IsHiddenChild() bool { return t.IsSide() || t.IsSubagent() }

// RetiredWorktree records a thread's worktree a cleanup removed, so the thread can get the same folder back on the
// same branch, or at the same commit for a worktree that had none checked out.
type RetiredWorktree struct {
	Path string `json:"path"`
	// Branch is the branch checked out in the worktree, empty for a detached HEAD.
	Branch string `json:"branch,omitempty"`
	// Head is the worktree's commit, empty when the folder was already gone.
	Head      string `json:"head,omitempty"`
	RetiredAt string `json:"retiredAt,omitempty"`
}

// PausedTurnState keeps the accumulated work of a turn paused by a graceful daemon restart so the resumed turn
// merges its timeline and file changes into one continuous reply.
type PausedTurnState struct {
	Blocks       []TurnBlock     `json:"blocks,omitempty"`
	StartedAt    string          `json:"startedAt,omitempty"`
	CheckpointID string          `json:"checkpointId,omitempty"`
	FileChanges  []GitFileChange `json:"fileChanges,omitempty"`
	// Images carries inline base64 images that have no disk path or artifact ID to reconstruct from.
	Images []ImageInput `json:"images,omitempty"`
}

// PromptInput is a request a member sends to a thread, with the settings to run it with. Settings left
// empty fall back to the thread's.
type PromptInput struct {
	Prompt      string       `json:"prompt"`
	Images      []ImageInput `json:"images,omitempty"`
	Attachments []ImageInput `json:"attachments,omitempty"`
	// Quotes are passages of the conversation the member quoted with the request. The request stores them as
	// quote cards, apart from its text.
	Quotes []QuoteInput `json:"quotes,omitempty"`
	// References are threads, pull requests, projects and models the member mentioned with @ or # in the
	// composer. The server resolves them against its store before the agent sees them.
	References []ContextReference `json:"references,omitempty"`
	// InputSource marks how the request was authored (for example "voice" for live speech-to-text) so the agent
	// receives a concise ASR-correction note while the stored user message keeps the member's words unchanged.
	InputSource     string          `json:"inputSource,omitempty"`
	Model           string          `json:"model,omitempty"`
	ExecutionTarget ExecutionTarget `json:"executionTarget,omitempty"`
	AccessMode      AccessMode      `json:"accessMode,omitempty"`
	ReasoningEffort ReasoningEffort `json:"reasoningEffort,omitempty"`
	ServiceTier     string          `json:"serviceTier,omitempty"`
	ClientMessageID string          `json:"clientMessageId,omitempty"`
	// Headless marks a request from an automated client with no UI to answer an approval card (morphd sends a
	// morph's whole job description, memory and plan as the prompt). The prompt-keyword local approval card is
	// skipped, so a word such as 이체 in a memo does not stop the turn. Access mode and tool approvals still apply.
	Headless bool `json:"headless,omitempty"`
	// ScheduleID marks a request a scheduled task posted. The server's scheduler sets it, never a request.
	ScheduleID    string `json:"-"`
	ScheduleRunID string `json:"-"`
	// Resume continues the thread's stored request Prompt, whose turn the daemon's restart stopped, instead of
	// adding a new request. The server sets it, never a request.
	Resume bool `json:"-"`
	// InternalResume runs a server-initiated continuation turn (such as after a plugin or git push approval is
	// decided once its wait window closed) without storing a synthetic user message or wrapping Prompt as a
	// daemon restart. The server sets it, never a request.
	InternalResume bool `json:"-"`
}

// InputSourceVoice marks a request authored via live speech-to-text dictation.
const InputSourceVoice = "voice"

// SanitizeInputSource normalizes recognized request input sources and drops unknown values.
func SanitizeInputSource(raw string) string {
	if strings.EqualFold(strings.TrimSpace(raw), InputSourceVoice) {
		return InputSourceVoice
	}
	return ""
}

// Empty reports whether the request has neither text, images, file attachments, a quoted passage, nor a
// context reference.
func (p PromptInput) Empty() bool {
	return strings.TrimSpace(p.Prompt) == "" && len(p.Images) == 0 && len(p.Attachments) == 0 && !HasQuotes(p.Quotes) &&
		len(SanitizeReferences(p.References)) == 0
}

// Context reference kinds a request can carry: @thread, #PR, @project and @model mentions.
const (
	RefKindThread  = "thread"
	RefKindPR      = "pr"
	RefKindProject = "project"
	RefKindModel   = "model"
)

// Limits of the context references one request carries: at most MaxContextReferences of them, with labels and
// titles cut to MaxContextReferenceRunes characters.
const (
	MaxContextReferences     = 12
	MaxContextReferenceRunes = 200
)

// ContextReference is a thread, pull request, project or model the member mentioned in the composer.
type ContextReference struct {
	Kind          string `json:"kind"` // thread, pr, project, model
	ID            string `json:"id"`
	Label         string `json:"label"`
	Title         string `json:"title,omitempty"`
	URL           string `json:"url,omitempty"`
	Number        int    `json:"number,omitempty"`
	Branch        string `json:"branch,omitempty"`
	WorkspacePath string `json:"workspacePath,omitempty"`
	ModelID       string `json:"modelId,omitempty"`
}

// SanitizeReferences is how a request's context references are kept: strings trimmed, unknown kinds and
// references without an ID (or, for a pull request, without an ID or a number) dropped, duplicates of the same
// kind and ID dropped, at most MaxContextReferences of them, labels and titles cut to MaxContextReferenceRunes
// characters, and URLs other than http(s) cleared. It returns nil when none is left. Applying it again changes
// nothing.
func SanitizeReferences(refs []ContextReference) []ContextReference {
	var out []ContextReference
	seen := map[string]bool{}
	for _, r := range refs {
		if len(out) >= MaxContextReferences {
			break
		}
		ref := ContextReference{
			Kind:          strings.ToLower(strings.TrimSpace(r.Kind)),
			ID:            strings.TrimSpace(r.ID),
			Label:         truncateRunes(strings.TrimSpace(r.Label), MaxContextReferenceRunes),
			Title:         truncateRunes(strings.TrimSpace(r.Title), MaxContextReferenceRunes),
			URL:           strings.TrimSpace(r.URL),
			Number:        r.Number,
			Branch:        strings.TrimSpace(r.Branch),
			WorkspacePath: strings.TrimSpace(r.WorkspacePath),
			ModelID:       strings.TrimSpace(r.ModelID),
		}
		switch ref.Kind {
		case RefKindThread, RefKindProject, RefKindModel:
		case RefKindPR:
			if ref.Number < 0 {
				ref.Number = 0
			}
			if ref.ID == "" && ref.Number > 0 {
				ref.ID = strconv.Itoa(ref.Number)
			}
		default:
			continue
		}
		if ref.ID == "" {
			continue
		}
		if ref.Kind != RefKindPR {
			ref.Number = 0
		}
		if ref.URL != "" && !strings.HasPrefix(ref.URL, "http://") && !strings.HasPrefix(ref.URL, "https://") {
			ref.URL = ""
		}
		key := ref.Kind + ":" + ref.ID
		if seen[key] {
			continue
		}
		seen[key] = true
		out = append(out, ref)
	}
	return out
}

// truncateRunes cuts s to at most limit characters.
func truncateRunes(s string, limit int) string {
	if runes := []rune(s); len(runes) > limit {
		return string(runes[:limit])
	}
	return s
}

// QuoteInput is a passage of the conversation the member quoted with a request.
type QuoteInput struct {
	Text              string `json:"text"`
	SourceMessageID   string `json:"sourceMessageId,omitempty"` // the message the passage came from
	SourceKind        string `json:"sourceKind,omitempty"`      // "answer" or "note" for now; free-form
	SourceBlockID     string `json:"sourceBlockId,omitempty"`   // turn block ID when quoted from a specific note
	SourceSegmentID   int    `json:"sourceSegmentId,omitempty"` // prose segment ID within the source Markdown view
	SourceUTF16Start  int    `json:"sourceUtf16Start,omitempty"`
	SourceUTF16Length int    `json:"sourceUtf16Length,omitempty"`
}

// Limits of the passages one request quotes: at most MaxQuotes of them, each cut to MaxQuoteRunes characters.
const (
	MaxQuotes     = 20
	MaxQuoteRunes = 8000
)

// HasQuotes reports whether any of quotes has text.
func HasQuotes(quotes []QuoteInput) bool {
	return slices.ContainsFunc(quotes, func(q QuoteInput) bool { return strings.TrimSpace(q.Text) != "" })
}

// SanitizeQuotes is how a request's quoted passages are kept: line breaks as LF, the text trimmed, blank ones
// dropped, at most MaxQuotes of them, and each cut to MaxQuoteRunes characters and an ellipsis. It returns nil
// when none is left. Applying it again changes nothing.
func SanitizeQuotes(quotes []QuoteInput) []QuoteInput {
	var out []QuoteInput
	for _, q := range quotes {
		text := strings.ReplaceAll(q.Text, "\r\n", "\n")
		text = strings.TrimSpace(strings.ReplaceAll(text, "\r", "\n"))
		if text == "" {
			continue
		}
		if runes := []rune(text); len(runes) > MaxQuoteRunes {
			text = string(runes[:MaxQuoteRunes]) + "…"
		}
		segID, utf16Start, utf16Len := 0, 0, 0
		if q.SourceUTF16Length > 0 {
			if q.SourceSegmentID > 0 {
				segID = q.SourceSegmentID
			}
			if q.SourceUTF16Start > 0 {
				utf16Start = q.SourceUTF16Start
			}
			utf16Len = q.SourceUTF16Length
		}
		out = append(out, QuoteInput{
			Text:              text,
			SourceMessageID:   strings.TrimSpace(q.SourceMessageID),
			SourceKind:        strings.TrimSpace(q.SourceKind),
			SourceBlockID:     strings.TrimSpace(q.SourceBlockID),
			SourceSegmentID:   segID,
			SourceUTF16Start:  utf16Start,
			SourceUTF16Length: utf16Len,
		})
		if len(out) == MaxQuotes {
			break
		}
	}
	return out
}

// QueuedPrompt is a request waiting on a thread's running turn, with the settings it was sent with.
type QueuedPrompt struct {
	ID string `json:"id"`
	PromptInput
	CreatedAt string `json:"createdAt"`
}

type TurnBlockKind string

const (
	BlockText            TurnBlockKind = "text"
	BlockThinking        TurnBlockKind = "thinking"
	BlockToolCall        TurnBlockKind = "tool_call"
	BlockTerminal        TurnBlockKind = "terminal"
	BlockDiff            TurnBlockKind = "diff"
	BlockImage           TurnBlockKind = "image"
	BlockArtifact        TurnBlockKind = "artifact"
	BlockBrowserLiveView TurnBlockKind = "browser_live_view"
	BlockLocalApproval   TurnBlockKind = "local_approval"
	// BlockQuestion is a structured question card the agent paused to ask the member.
	BlockQuestion TurnBlockKind = "question"
	// BlockUserInput is a message the member sent into the turn while it ran.
	BlockUserInput TurnBlockKind = "user_input"
	// BlockQuote is a passage of the conversation the member quoted with a request, shown as a quote card apart
	// from the request's text.
	BlockQuote TurnBlockKind = "quote"
	// TurnBlockSecretRequest is a private secret-entry prompt whose value is redacted before storage/broadcast.
	TurnBlockSecretRequest TurnBlockKind = "secret_request"
	// TurnBlockHTMLPreview is an inline rendered HTML/chart visual card emitted by an agent or plugin.
	TurnBlockHTMLPreview TurnBlockKind = "html_preview"
	// BlockCompaction records a native or fallback context compaction boundary in a turn's timeline.
	BlockCompaction TurnBlockKind = "compaction"
	// BlockModelSwitch records a mid-turn model or reasoning-effort handoff boundary in a turn's timeline.
	BlockModelSwitch TurnBlockKind = "model_switch"
)

// ModelSwitchMeta carries the source and target model/effort of a mid-turn handoff block.
type ModelSwitchMeta struct {
	FromModel  string          `json:"fromModel,omitempty"`
	ToModel    string          `json:"toModel,omitempty"`
	FromEffort ReasoningEffort `json:"fromEffort,omitempty"`
	ToEffort   ReasoningEffort `json:"toEffort,omitempty"`
}

// Tool step categories, so a client can sum up what a turn did ("3 files read, 2 commands run").
const (
	ToolKindRead    = "read"
	ToolKindSearch  = "search"
	ToolKindEdit    = "edit"
	ToolKindExecute = "execute"
	ToolKindWeb     = "web"
	ToolKindBrowser = "browser"
	ToolKindAgent   = "agent"
	ToolKindOther   = "other"
)

// ToolProviderQueryingAI marks a step served by Morph's querying.ai web tools, so clients show its logo.
const ToolProviderQueryingAI = "queryingai"

type ImageInput struct {
	ID         string `json:"id,omitempty"`
	Path       string `json:"path,omitempty"`
	Name       string `json:"name,omitempty"`
	MimeType   string `json:"mimeType,omitempty"`
	SizeBytes  int64  `json:"sizeBytes,omitempty"`
	DataBase64 string `json:"dataBase64,omitempty"`
	URL        string `json:"url,omitempty"`
}

// ToolPreviewItem is one structured source or read preview entry preserved on a completed tool step.
type ToolPreviewItem struct {
	Title string `json:"title"`
	URL   string `json:"url,omitempty"`
	Text  string `json:"text,omitempty"`
}

type TurnBlock struct {
	ID                    string              `json:"id"`
	Kind                  TurnBlockKind       `json:"kind"`
	Title                 string              `json:"title,omitempty"`
	Content               string              `json:"content,omitempty"`
	Status                string              `json:"status,omitempty"` // running, ok, error, pending, approved, denied
	ToolName              string              `json:"toolName,omitempty"`
	ToolCallID            string              `json:"toolCallId,omitempty"`
	ParentToolCallID      string              `json:"parentToolCallId,omitempty"`
	ToolKind              string              `json:"toolKind,omitempty"` // one of the ToolKind categories
	SubagentRole          string              `json:"subagentRole,omitempty"`
	SubagentStatus        string              `json:"subagentStatus,omitempty"`
	SubagentSummary       string              `json:"subagentSummary,omitempty"`
	SubagentThreadID      string              `json:"subagentThreadId,omitempty"`
	SubagentModel         string              `json:"subagentModel,omitempty"`
	SubagentEffort        ReasoningEffort     `json:"subagentEffort,omitempty"`
	ToolProvider          string              `json:"toolProvider,omitempty"` // the service a step reached, such as ToolProviderQueryingAI
	ToolPreview           []ToolPreviewItem   `json:"toolPreview,omitempty"`
	Command               string              `json:"command,omitempty"`
	Stdout                string              `json:"stdout,omitempty"`
	Stderr                string              `json:"stderr,omitempty"`
	ExitCode              *int                `json:"exitCode,omitempty"`
	Diff                  string              `json:"diff,omitempty"`
	ArtifactID            string              `json:"artifactId,omitempty"`
	ArtifactKind          string              `json:"artifactKind,omitempty"`
	MimeType              string              `json:"mimeType,omitempty"`
	FilePath              string              `json:"filePath,omitempty"`
	ImageURL              string              `json:"imageUrl,omitempty"`
	SourceURL             string              `json:"sourceUrl,omitempty"`
	ImageWidth            int                 `json:"imageWidth,omitempty"`
	ImageHeight           int                 `json:"imageHeight,omitempty"`
	LiveViewURL           string              `json:"liveViewUrl,omitempty"`
	BrowserProfile        string              `json:"browserProfile,omitempty"`
	ApprovalID            string              `json:"approvalId,omitempty"`
	ActionKind            string              `json:"actionKind,omitempty"`
	AllowThreadAllowed    bool                `json:"allowThreadAllowed,omitempty"`
	RequiresVaultPasscode bool                `json:"requiresVaultPasscode,omitempty"`
	QuestionID            string              `json:"questionId,omitempty"`
	Questions             []QuestionItem      `json:"questions,omitempty"`
	QuestionAnswers       map[string][]string `json:"questionAnswers,omitempty"`
	// HTML and Height are used by TurnBlockHTMLPreview visual cards.
	HTML   string `json:"html,omitempty"`
	Height int    `json:"height,omitempty"`
	// Images are the pictures and files that came with a user_input block.
	Images []TurnBlock `json:"images,omitempty"`
	// Quotes are the quote blocks of the passages that came with a user_input block.
	Quotes []TurnBlock `json:"quotes,omitempty"`
	// SourceMessageID, SourceKind, and optional range hints name where a quote block's passage came from:
	// the message, what it was there ("answer" or "note"), and its prose coordinates for exact jump/selection.
	SourceMessageID   string `json:"sourceMessageId,omitempty"`
	SourceKind        string `json:"sourceKind,omitempty"`
	SourceBlockID     string `json:"sourceBlockId,omitempty"`
	SourceSegmentID   int    `json:"sourceSegmentId,omitempty"`
	SourceUTF16Start  int    `json:"sourceUtf16Start,omitempty"`
	SourceUTF16Length int    `json:"sourceUtf16Length,omitempty"`
	// Compaction carries metadata for BlockCompaction entries.
	Compaction *CompactionMeta `json:"compaction,omitempty"`
	// ModelSwitch carries metadata for BlockModelSwitch entries.
	ModelSwitch *ModelSwitchMeta `json:"modelSwitch,omitempty"`
}

type Message struct {
	ID              string               `json:"id"`
	ThreadID        string               `json:"threadId"`
	Role            string               `json:"role"` // user, assistant, system
	Content         string               `json:"content"`
	InputSource     string               `json:"inputSource,omitempty"`
	Blocks          []TurnBlock          `json:"blocks,omitempty"`
	Model           string               `json:"model,omitempty"`
	Provider        Provider             `json:"provider,omitempty"`
	RoutedAccount   string               `json:"routedAccount,omitempty"`
	ExecutionTarget ExecutionTarget      `json:"executionTarget,omitempty"`
	AccessMode      AccessMode           `json:"accessMode,omitempty"`
	ReasoningEffort ReasoningEffort      `json:"reasoningEffort,omitempty"`
	AutoDecision    *AutoRoutingDecision `json:"autoDecision,omitempty"`
	ScheduleID      string               `json:"scheduleId,omitempty"` // the scheduled task that posted this request
	// CheckpointID names the workspace's files before and after the turn that wrote this reply, or before and
	// after the revert a system note records, so the change can be put back.
	CheckpointID string `json:"checkpointId,omitempty"`
	// FileChanges are the files that turn or revert changed.
	FileChanges []GitFileChange `json:"fileChanges,omitempty"`
	// RevertOf names the message whose changes a system note put back: a reply for a revert, or an earlier
	// note for a revert undone.
	RevertOf string `json:"revertOf,omitempty"`
	// Compaction marks a system message as a context compaction divider instead of a revert note.
	Compaction *CompactionMeta `json:"compaction,omitempty"`
	// References are the threads, pull requests, projects and models the member referenced with the request.
	References []ContextReference `json:"references,omitempty"`
	CreatedAt  string             `json:"createdAt"`
}

// ApprovalSource identifies which subsystem created an approval card so post-wait decisions know how to resume.
const (
	ApprovalSourceInTurn     = "in_turn"
	ApprovalSourcePlugin     = "plugin"
	ApprovalSourceGitPush    = "git_push"
	ApprovalSourceStandalone = "standalone"
)

type Approval struct {
	ID                    string           `json:"id"`
	ThreadID              string           `json:"threadId"`
	ProjectID             string           `json:"projectId"`
	MemberID              string           `json:"memberId"`
	Target                ExecutionTarget  `json:"target"`
	ActionKind            string           `json:"actionKind"`
	Title                 string           `json:"title"`
	Summary               string           `json:"summary"`
	Payload               string           `json:"payload"`
	CommandPreview        string           `json:"commandPreview,omitempty"`
	DiffPreview           string           `json:"diffPreview,omitempty"`
	PlanContent           string           `json:"planContent,omitempty"`
	CommandPrefix         string           `json:"commandPrefix,omitempty"`
	AllowThreadAllowed    bool             `json:"allowThreadAllowed"`
	AllowPrefixAllowed    bool             `json:"allowPrefixAllowed,omitempty"`
	RequiresVaultPasscode bool             `json:"requiresVaultPasscode,omitempty"`
	InTurn                bool             `json:"inTurn,omitempty"`
	Source                string           `json:"source,omitempty"`
	RequestMessageID      string           `json:"requestMessageId,omitempty"`
	Status                ApprovalDecision `json:"status"`
	DecisionReason        string           `json:"decisionReason,omitempty"`
	TargetAccessMode      AccessMode       `json:"targetAccessMode,omitempty"`
	ClearContext          bool             `json:"clearContext,omitempty"`
	DecidedBy             string           `json:"decidedBy,omitempty"`
	DecidedAt             string           `json:"decidedAt,omitempty"`
	ResultSummary         string           `json:"resultSummary,omitempty"`
	CreatedAt             string           `json:"createdAt"`
}

// QuestionOption is one selectable choice in a structured agent question.
type QuestionOption struct {
	Value       string `json:"value"`
	Label       string `json:"label"`
	Description string `json:"description,omitempty"`
}

// QuestionItem is a single prompt inside an interactive Ask/Answer card.
type QuestionItem struct {
	ID            string           `json:"id"`
	Header        string           `json:"header,omitempty"`
	Question      string           `json:"question"`
	Options       []QuestionOption `json:"options,omitempty"`
	MultiSelect   bool             `json:"multiSelect,omitempty"`
	AllowOther    bool             `json:"allowOther,omitempty"`
	IsSecret      bool             `json:"isSecret,omitempty"`
	EnvKey        string           `json:"envKey,omitempty"`
	CLIPreset     string           `json:"cliPreset,omitempty"`
	SaveToProject bool             `json:"saveToProject,omitempty"`
}

// ProjectEnvVar is the safe public metadata of one project-scoped Cloud/workspace env variable.
// Plaintext values are never returned over HTTP.
type ProjectEnvVar struct {
	Key           string `json:"key"`
	MaskedPreview string `json:"maskedPreview"`
	Source        string `json:"source,omitempty"` // manual, mac_sync
	UpdatedAt     string `json:"updatedAt,omitempty"`
}

// DetectedRuntime describes one language/CLI runtime referenced by a repository manifest (e.g. go.mod, mise.toml).
type DetectedRuntime struct {
	Name        string `json:"name"`
	Version     string `json:"version,omitempty"`
	Source      string `json:"source,omitempty"` // go.mod, mise.toml, .nvmrc, pyproject.toml, etc.
	Installed   bool   `json:"installed"`
	BinaryPath  string `json:"binaryPath,omitempty"`
	InstallSpec string `json:"installSpec,omitempty"` // e.g. "go@1.25", "node@22"
}

// CLIAuthStatus summarizes whether one allowlisted developer CLI (gcloud, gh, aws, npm, kube)
// has credentials configured inside the member's isolated Cloud home directory.
type CLIAuthStatus struct {
	ID         string `json:"id"`
	Label      string `json:"label"`
	Installed  bool   `json:"installed"`
	Configured bool   `json:"configured"`
	SyncedAt   string `json:"syncedAt,omitempty"`
	DeviceName string `json:"deviceName,omitempty"`
	Detail     string `json:"detail,omitempty"`
}

// ProjectEnvState is returned by GET /v1/code/projects/{id}/env so clients can render
// detected runtimes, configured/missing env keys, and member CLI auth status in one place.
type ProjectEnvState struct {
	ProjectID      string            `json:"projectId"`
	MiseInstalled  bool              `json:"miseInstalled"`
	MisePath       string            `json:"misePath,omitempty"`
	EnvVars        []ProjectEnvVar   `json:"envVars"`
	MissingEnvKeys []string          `json:"missingEnvKeys"`
	Runtimes       []DetectedRuntime `json:"runtimes"`
	CLIAuth        []CLIAuthStatus   `json:"cliAuth"`
}

// EnvBootstrapResult reports the outcome of POST /v1/code/projects/{id}/env/bootstrap.
type EnvBootstrapResult struct {
	MiseInstalled bool            `json:"miseInstalled"`
	Installed     []string        `json:"installed"`
	Skipped       []string        `json:"skipped,omitempty"`
	Errors        []string        `json:"errors,omitempty"`
	State         ProjectEnvState `json:"state"`
}

// LocalEnvSource describes one local Mac repository matching a Cloud project and its discovered `.env*` key names.
type LocalEnvSource struct {
	ProjectID     string   `json:"projectId,omitempty"`
	Name          string   `json:"name"`
	WorkspacePath string   `json:"workspacePath"`
	GitHubRepo    string   `json:"githubRepo,omitempty"`
	EnvFiles      []string `json:"envFiles"`
	Keys          []string `json:"keys"`
}

// LocalEnvSourcesResponse is returned by the local Mac bridge's GET /v1/code/env/local-sources.
// Only key names and non-secret CLI auth metadata are ever returned.
type LocalEnvSourcesResponse struct {
	DeviceName string           `json:"deviceName,omitempty"`
	Projects   []LocalEnvSource `json:"projects"`
	CLIAuth    []CLIAuthStatus  `json:"cliAuth"`
}

// UserQuestion represents a live or answered interactive question from an agent turn.
type UserQuestion struct {
	ID        string              `json:"id"`
	ThreadID  string              `json:"threadId"`
	ProjectID string              `json:"projectId"`
	MemberID  string              `json:"memberId"`
	Title     string              `json:"title,omitempty"`
	Message   string              `json:"message,omitempty"`
	Questions []QuestionItem      `json:"questions"`
	Status    string              `json:"status"` // pending, answered, declined
	Answers   map[string][]string `json:"answers,omitempty"`
	// Attachments holds redacted metadata only (no payloads or server paths).
	Attachments []QuestionAttachment `json:"attachments,omitempty"`
	CreatedAt   string               `json:"createdAt"`
	AnsweredAt  string               `json:"answeredAt,omitempty"`
}

// QuestionResponse is the member's answer payload delivered back to a waiting adapter.
type QuestionResponse struct {
	Action      string               `json:"action"` // accept, decline
	Answers     map[string][]string  `json:"answers,omitempty"`
	Attachments []QuestionAttachment `json:"attachments,omitempty"`
}

type Artifact struct {
	ID            string `json:"id"`
	ProjectID     string `json:"projectId"`
	ThreadID      string `json:"threadId"`
	MemberID      string `json:"memberId"`
	Name          string `json:"name"`
	Kind          string `json:"kind"` // document, image, data, file
	MimeType      string `json:"mimeType"`
	SizeBytes     int64  `json:"sizeBytes"`
	FilePath      string `json:"filePath"`
	SnapshotPath  string `json:"snapshotPath,omitempty"`
	ThumbPath     string `json:"thumbPath,omitempty"`
	ThumbMimeType string `json:"thumbMimeType,omitempty"`
	ContentHash   string `json:"contentHash,omitempty"`
	SourceURL     string `json:"sourceUrl,omitempty"`
	ImageWidth    int    `json:"imageWidth,omitempty"`
	ImageHeight   int    `json:"imageHeight,omitempty"`
	ContentURL    string `json:"contentUrl,omitempty"`
	PreviewText   string `json:"previewText,omitempty"`
	CreatedAt     string `json:"createdAt"`
}

// Schedule is a scheduled task: a prompt an agent runs on a recurrence rule, the way Codex runs automations. A task
// with ThreadID runs in that thread each time; one without starts a new thread in ProjectID for every run.
// ReviewReason explains why a thread was surfaced into the Review queue.
const (
	ReviewReasonScheduledRun  = "scheduled_run"
	ReviewReasonSnoozeWakeup  = "snooze_wakeup"
	ReviewReasonSnoozeExpired = "snooze_expired"
	// ReviewReasonSnoozeInterrupted is a snoozed thread that asked for approval, asked a question or failed.
	ReviewReasonSnoozeInterrupted = "snooze_interrupted"
)

// WakeSnoozeForAttention ends the thread's snooze early because it now needs the member: it asked for approval,
// asked a question or failed. The thread goes to Review with ReviewReasonSnoozeInterrupted. A turn that completes
// never calls this, so a snoozed thread keeps working out of sight until its wake time. A schedule the snooze was
// waiting on stays as it is and still runs. It reports whether the thread was snoozed.
func (t *Thread) WakeSnoozeForAttention(now string) bool {
	if t.SnoozedUntil == "" && t.SnoozedScheduleID == "" {
		return false
	}
	if t.ArchivedAt != "" || t.SettledAt != "" {
		return false
	}
	t.SnoozedUntil = ""
	t.SnoozedScheduleID = ""
	t.ReviewRequestedAt = now
	t.ReviewReason = ReviewReasonSnoozeInterrupted
	t.ReviewScheduleID = ""
	t.ReviewRunID = ""
	return true
}

// SchedulePurpose distinguishes normal recurring/one-shot routines from snooze-linked wakeup tasks.
type SchedulePurpose string

const (
	SchedulePurposeRoutine      SchedulePurpose = ""
	SchedulePurposeSnoozeWakeup SchedulePurpose = "snooze_wakeup"
)

type Schedule struct {
	ID       string `json:"id"`
	MemberID string `json:"memberId"`
	Title    string `json:"title"`
	Prompt   string `json:"prompt"`
	// ProjectID is where runs start new threads, and the project of ThreadID for a task in a thread.
	ProjectID string `json:"projectId"`
	ThreadID  string `json:"threadId,omitempty"`
	// RRule is the recurrence (RFC 5545 subset, see internal/schedule) in Timezone's wall clock.
	RRule           string          `json:"rrule"`
	RunAt           string          `json:"runAt,omitempty"`   // RFC3339 fire time for one-shot schedules
	OneShot         bool            `json:"oneShot,omitempty"` // fires once and auto-disables
	Timezone        string          `json:"timezone"`
	Model           string          `json:"model"`
	ReasoningEffort ReasoningEffort `json:"reasoningEffort,omitempty"`
	AccessMode      AccessMode      `json:"accessMode,omitempty"`
	Enabled         bool            `json:"enabled"`
	Purpose         SchedulePurpose `json:"purpose,omitempty"`
	ReviewOnRun     *bool           `json:"reviewOnRun,omitempty"`
	NextRunAt       string          `json:"nextRunAt,omitempty"`
	LastRunAt       string          `json:"lastRunAt,omitempty"`
	// Runs are the latest runs, newest first.
	Runs []ScheduleRun `json:"runs"`
	// CreatedBy is "member" for a task made in the app and "agent" for one an agent made after the member approved it.
	CreatedBy string `json:"createdBy"`
	CreatedAt string `json:"createdAt"`
	UpdatedAt string `json:"updatedAt"`
}

// EffectiveReviewOnRun reports whether runs of this schedule should surface the thread in the Review queue.
// Explicit ReviewOnRun wins; otherwise snooze-wakeup and normal routines default to true, while high-frequency
// minutely loops (interval < 15 minutes) default to false to avoid review queue noise.
func (sc Schedule) EffectiveReviewOnRun() bool {
	if sc.ReviewOnRun != nil {
		return *sc.ReviewOnRun
	}
	if sc.Purpose == SchedulePurposeSnoozeWakeup || sc.OneShot {
		return true
	}
	return !isHighFrequencyMinutelyRRule(sc.RRule)
}

func isHighFrequencyMinutelyRRule(rrule string) bool {
	upper := strings.ToUpper(strings.TrimSpace(rrule))
	if upper == "" {
		return false
	}
	isMinutely := false
	interval := 1
	for _, part := range strings.Split(upper, ";") {
		kv := strings.SplitN(strings.TrimSpace(part), "=", 2)
		if len(kv) != 2 {
			continue
		}
		switch kv[0] {
		case "FREQ":
			if kv[1] == "MINUTELY" {
				isMinutely = true
			}
		case "INTERVAL":
			var n int
			for _, ch := range kv[1] {
				if ch < '0' || ch > '9' {
					n = 0
					break
				}
				n = n*10 + int(ch-'0')
			}
			if n > 0 {
				interval = n
			}
		}
	}
	return isMinutely && interval < 15
}

// ScheduleRun is one time a scheduled task ran or was skipped.
type ScheduleRun struct {
	ID       string `json:"id"`
	ThreadID string `json:"threadId,omitempty"`
	// Trigger is "schedule" for a run the recurrence started and "manual" for 지금 실행.
	Trigger string `json:"trigger"`
	// Status is "started", "skipped" (the thread was still busy) or "failed" (the run could not start).
	Status    string `json:"status"`
	Note      string `json:"note,omitempty"`
	StartedAt string `json:"startedAt"`
}

const (
	ScheduleRunStarted = "started"
	ScheduleRunSkipped = "skipped"
	ScheduleRunFailed  = "failed"
)

// MaxScheduleRuns is how many runs a scheduled task keeps.
const MaxScheduleRuns = 20

type PluginConnection struct {
	Provider     string   `json:"provider"` // google, slack, github, linear, sneaky
	Label        string   `json:"label"`
	Connected    bool     `json:"connected"`
	AccountLabel string   `json:"accountLabel,omitempty"`
	Scopes       []string `json:"scopes,omitempty"`
	MCPInjected  bool     `json:"mcpInjected"`
	UpdatedAt    string   `json:"updatedAt,omitempty"`
}

type GitFileChange struct {
	Path      string `json:"path"`
	Status    string `json:"status"` // M, A, D, R, ?
	Additions int    `json:"additions"`
	Deletions int    `json:"deletions"`
	Staged    bool   `json:"staged,omitempty"`
	Unstaged  bool   `json:"unstaged,omitempty"`
	Untracked bool   `json:"untracked,omitempty"`
}

// GitDiffHunk is one @@ ... @@ section of a file's unified diff, directly applicable by git apply.
type GitDiffHunk struct {
	Index     int      `json:"index"`
	Header    string   `json:"header"`
	OldStart  int      `json:"oldStart"`
	OldLines  int      `json:"oldLines"`
	NewStart  int      `json:"newStart"`
	NewLines  int      `json:"newLines"`
	Patch     string   `json:"patch"`
	Lines     []string `json:"lines"`
	HunkProof string   `json:"hunkProof,omitempty"`
}

// GitFileDiff is a per-file unified diff with parsed hunks for hunk-level stage/unstage/discard.
type GitFileDiff struct {
	Path      string        `json:"path"`
	Staged    bool          `json:"staged"`
	Untracked bool          `json:"untracked,omitempty"`
	Additions int           `json:"additions"`
	Deletions int           `json:"deletions"`
	Diff      string        `json:"diff"`
	Hunks     []GitDiffHunk `json:"hunks"`
}

// TerminalSessionInfo describes one live interactive PTY shell session.
type TerminalSessionInfo struct {
	ID        string `json:"id"`
	ProjectID string `json:"projectId"`
	ThreadID  string `json:"threadId,omitempty"`
	Cwd       string `json:"cwd"`
	Shell     string `json:"shell"`
	Cols      int    `json:"cols"`
	Rows      int    `json:"rows"`
	Running   bool   `json:"running"`
	ExitCode  *int   `json:"exitCode,omitempty"`
	CreatedAt string `json:"createdAt"`
}

type GitWorktree struct {
	Path   string `json:"path"`
	Branch string `json:"branch"`
	Head   string `json:"head"`
	IsMain bool   `json:"isMain,omitempty"`
}

type GitStatus struct {
	IsRepo     bool            `json:"isRepo"`
	Workspace  string          `json:"workspace"`
	Branch     string          `json:"branch"`
	BaseBranch string          `json:"baseBranch,omitempty"`
	Ahead      int             `json:"ahead,omitempty"`
	Behind     int             `json:"behind,omitempty"`
	HasRemote  bool            `json:"hasRemote,omitempty"`
	StashCount int             `json:"stashCount,omitempty"`
	Branches   []string        `json:"branches"`
	Files      []GitFileChange `json:"files"`
	Diff       string          `json:"diff"`
	Worktrees  []GitWorktree   `json:"worktrees"`
}

// GitCheckRun describes one CI check on a pull request.
type GitCheckRun struct {
	Name       string `json:"name"`
	Status     string `json:"status"`
	Conclusion string `json:"conclusion"`
	URL        string `json:"url,omitempty"`
	RunID      int64  `json:"runId,omitempty"`
}

// GitPRReviewComment is one comment in a pull request review thread or issue timeline.
type GitPRReviewComment struct {
	ID        string `json:"id"`
	Author    string `json:"author"`
	Body      string `json:"body"`
	CreatedAt string `json:"createdAt"`
	URL       string `json:"url,omitempty"`
}

// GitPRReviewThread groups inline code review comments on a PR file/line.
type GitPRReviewThread struct {
	ID         string               `json:"id"`
	Path       string               `json:"path"`
	Line       int                  `json:"line,omitempty"`
	IsResolved bool                 `json:"isResolved"`
	Comments   []GitPRReviewComment `json:"comments"`
}

// GitPRDetails combines PR metadata, unresolved/resolved review threads, and issue comments.
type GitPRDetails struct {
	PR            GitPullRequest       `json:"pr"`
	Body          string               `json:"body,omitempty"`
	ReviewThreads []GitPRReviewThread  `json:"reviewThreads"`
	IssueComments []GitPRReviewComment `json:"issueComments"`
}

// GitCILogResponse returns the tail of a failing or selected GitHub Actions check log.
type GitCILogResponse struct {
	OK        bool   `json:"ok"`
	Check     string `json:"check,omitempty"`
	RunID     int64  `json:"runId,omitempty"`
	Log       string `json:"log"`
	Truncated bool   `json:"truncated,omitempty"`
}

// GitCommitEntry summarizes one commit from git log.
type GitCommitEntry struct {
	SHA          string `json:"sha"`
	ShortSHA     string `json:"shortSha"`
	Subject      string `json:"subject"`
	Author       string `json:"author"`
	Date         string `json:"date"`
	RelativeDate string `json:"relativeDate"`
	FilesChanged int    `json:"filesChanged,omitempty"`
	Additions    int    `json:"additions,omitempty"`
	Deletions    int    `json:"deletions,omitempty"`
}

// GitCommitDiff returns a single commit's metadata, changed files, and unified diff.
type GitCommitDiff struct {
	Commit GitCommitEntry  `json:"commit"`
	Files  []GitFileChange `json:"files"`
	Diff   string          `json:"diff"`
}

// CodeReviewFinding is one structured finding from an AI code review pass.
type CodeReviewFinding struct {
	ID         string `json:"id"`
	Severity   string `json:"severity"` // critical, high, medium, low
	File       string `json:"file"`
	Line       int    `json:"line,omitempty"`
	Title      string `json:"title"`
	Detail     string `json:"detail"`
	Suggestion string `json:"suggestion,omitempty"`
}

// CodeReviewResponse holds the result of an automated code review over working-tree or branch changes.
type CodeReviewResponse struct {
	OK       bool                `json:"ok"`
	Scope    string              `json:"scope"` // working, branch
	Summary  string              `json:"summary"`
	Findings []CodeReviewFinding `json:"findings"`
	Model    string              `json:"model,omitempty"`
}

// CLISessionSummary describes a local Claude Code or Codex CLI session discovered on disk.
type CLISessionSummary struct {
	ID           string `json:"id"`
	Provider     string `json:"provider"` // claude, codex
	Cwd          string `json:"cwd"`
	ProjectName  string `json:"projectName"`
	Title        string `json:"title"`
	UpdatedAt    string `json:"updatedAt"`
	MessageCount int    `json:"messageCount"`
	SourcePath   string `json:"sourcePath,omitempty"`
}

// CLISessionHandoff describes how to resume a Morph Code thread inside an external terminal CLI.
type CLISessionHandoff struct {
	Provider  string `json:"provider"`
	SessionID string `json:"sessionId,omitempty"`
	Cwd       string `json:"cwd,omitempty"`
	Command   string `json:"command,omitempty"`
	Available bool   `json:"available"`
	Reason    string `json:"reason,omitempty"`
}

// GitPullRequest summarizes the GitHub pull request associated with the active branch.
type GitPullRequest struct {
	Number       int           `json:"number"`
	Title        string        `json:"title"`
	State        string        `json:"state"`
	URL          string        `json:"url"`
	BaseBranch   string        `json:"baseBranch"`
	HeadBranch   string        `json:"headBranch"`
	IsDraft      bool          `json:"isDraft,omitempty"`
	Mergeable    string        `json:"mergeable,omitempty"`
	ReviewStatus string        `json:"reviewStatus,omitempty"`
	Checks       []GitCheckRun `json:"checks,omitempty"`
}

// GitPRSummary is one pull request of a repository's list, as the composer's #PR picker shows it.
type GitPRSummary struct {
	Number      int    `json:"number"`
	Title       string `json:"title"`
	State       string `json:"state"`
	URL         string `json:"url"`
	HeadRefName string `json:"headRefName,omitempty"`
	BaseRefName string `json:"baseRefName,omitempty"`
	Author      string `json:"author,omitempty"`
	UpdatedAt   string `json:"updatedAt,omitempty"`
	IsDraft     bool   `json:"isDraft,omitempty"`
}

// GitBranchDiff compares the active branch against its base branch (base...HEAD).
type GitBranchDiff struct {
	BaseBranch string          `json:"baseBranch"`
	HeadBranch string          `json:"headBranch"`
	Ahead      int             `json:"ahead"`
	Behind     int             `json:"behind"`
	Files      []GitFileChange `json:"files"`
	Diff       string          `json:"diff"`
}

// GitStashEntry describes one saved git stash.
type GitStashEntry struct {
	Ref     string `json:"ref"`
	Message string `json:"message"`
}

// WorkspaceTreeEntry describes a file or folder inside a project workspace.
type WorkspaceTreeEntry struct {
	Name      string `json:"name"`
	Path      string `json:"path"`
	IsDir     bool   `json:"isDir"`
	SizeBytes int64  `json:"sizeBytes,omitempty"`
	Ext       string `json:"ext,omitempty"`
}

// SkillItem represents a discoverable skill (SKILL.md) usable as a slash command or context guide.
type SkillItem struct {
	Slug        string `json:"slug,omitempty"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`               // global, project, builtin
	Scope       string `json:"scope,omitempty"`      // account, local, project
	Editable    bool   `json:"editable,omitempty"`   // true for member account skills under members/<memberID>/skills
	Shared      bool   `json:"shared,omitempty"`     // true when an account skill is opted in to org team visibility
	AutoInvoke  bool   `json:"autoInvoke,omitempty"` // true when agents/Staff may auto-invoke the skill without `/slug`
	Path        string `json:"path"`
	UpdatedAt   string `json:"updatedAt,omitempty"` // RFC3339 timestamp of SKILL.md mtime
	Body        string `json:"body,omitempty"`      // populated when includeBody=1
	Content     string `json:"content,omitempty"`   // raw SKILL.md populated when includeBody=1
}

// SkillDetail represents a single skill's metadata and markdown instructions.
type SkillDetail struct {
	Slug        string `json:"slug"`
	Name        string `json:"name"`
	Description string `json:"description"`
	Source      string `json:"source"`
	Scope       string `json:"scope"`
	Editable    bool   `json:"editable"`
	Shared      bool   `json:"shared,omitempty"`
	AutoInvoke  bool   `json:"autoInvoke,omitempty"`
	Path        string `json:"path"`
	UpdatedAt   string `json:"updatedAt,omitempty"`
	Body        string `json:"body"`
	Content     string `json:"content,omitempty"`
}

// TeamSkillItem represents an account skill shared by another member in the same organization.
type TeamSkillItem struct {
	Slug           string `json:"slug"`
	Name           string `json:"name"`
	Description    string `json:"description"`
	OwnerMemberID  string `json:"ownerMemberId"`
	OwnerName      string `json:"ownerName,omitempty"`
	OwnerAvatarURL string `json:"ownerAvatarUrl,omitempty"`
	UpdatedAt      string `json:"updatedAt,omitempty"`
}

// TeamSkillDetail represents a shared team member skill's metadata and full markdown body for preview and copy.
type TeamSkillDetail struct {
	Slug           string `json:"slug"`
	Name           string `json:"name"`
	Description    string `json:"description"`
	OwnerMemberID  string `json:"ownerMemberId"`
	OwnerName      string `json:"ownerName,omitempty"`
	OwnerAvatarURL string `json:"ownerAvatarUrl,omitempty"`
	UpdatedAt      string `json:"updatedAt,omitempty"`
	Body           string `json:"body"`
	Content        string `json:"content,omitempty"`
}

// MCPServerConfig represents one configured MCP server entry in the member's harness config.
type MCPServerConfig struct {
	Name       string            `json:"name"`
	Transport  string            `json:"transport"` // stdio, http
	Command    string            `json:"command,omitempty"`
	Args       []string          `json:"args,omitempty"`
	URL        string            `json:"url,omitempty"`
	Headers    map[string]string `json:"headers,omitempty"`
	HeaderKeys []string          `json:"headerKeys,omitempty"`
	Env        map[string]string `json:"env,omitempty"`
	EnvKeys    []string          `json:"envKeys,omitempty"`
	Enabled    bool              `json:"enabled"`
	Source     string            `json:"source,omitempty"` // custom, plugin, builtin
}

// HarnessHook represents a lifecycle hook (PreToolUse, PostToolUse, Notification, Stop) synced to CLI settings.
type HarnessHook struct {
	ID      string `json:"id"`
	Event   string `json:"event"`   // PreToolUse, PostToolUse, Notification, Stop
	Matcher string `json:"matcher"` // tool name or regex, e.g. "Bash", "Edit|Write", "*"
	Command string `json:"command"`
	Scope   string `json:"scope"` // global, project
	Enabled bool   `json:"enabled"`
}

// HarnessPermissionRule represents a granular allow/ask/deny permission rule for tools, paths, or domains.
type HarnessPermissionRule struct {
	ID      string `json:"id"`
	Effect  string `json:"effect"`  // allow, ask, deny
	Tool    string `json:"tool"`    // Bash, Read, Write, Edit, WebFetch, MCP, etc.
	Pattern string `json:"pattern"` // command prefix, file glob, or domain pattern
	Scope   string `json:"scope"`   // global, project
}

const (
	HarnessEngineMorphcode = "morphcode"
	HarnessEngineNative    = "native"
)

// HarnessConfig exposes editable global AGENTS.md instructions, MCP servers, hooks, permissions,
// auto-compaction settings, network sandbox mode, and per-provider execution harness selection.
type HarnessConfig struct {
	AgentsMD           string                  `json:"agentsMd"`
	AgentsMDPath       string                  `json:"agentsMdPath,omitempty"`
	ProjectAgentsMD    string                  `json:"projectAgentsMd,omitempty"`
	ProjectAgentsPath  string                  `json:"projectAgentsPath,omitempty"`
	MCPServers         []MCPServerConfig       `json:"mcpServers"`
	Hooks              []HarnessHook           `json:"hooks,omitempty"`
	PermissionRules    []HarnessPermissionRule `json:"permissionRules,omitempty"`
	AutoCompactEnabled *bool                   `json:"autoCompactEnabled,omitempty"`
	AutoCompactTokens  int64                   `json:"autoCompactTokens,omitempty"`
	NetworkSandbox     string                  `json:"networkSandbox,omitempty"` // inherit, restricted, open
	ProviderHarnesses  map[string]string       `json:"providerHarnesses,omitempty"`
	NativeCLIAvailable map[string]bool         `json:"nativeCliAvailable,omitempty"`
	// OrchestratorModel selects the backing provider/model used when the user chooses the "orchestrator" model
	// (always executed on morphcode's Go Morph Harness; agy direct OAuth is disallowed).
	// WorkerDefaultModel optionally overrides the default worker model when the orchestrator omits a model argument.
	// WorkerHarnesses configures per-provider worker execution ("morphcode" vs "native" CLI; agy is always "native").
	OrchestratorModel    string            `json:"orchestratorModel,omitempty"`
	WorkerDefaultModel   string            `json:"workerDefaultModel,omitempty"`
	WorkerEffort         string            `json:"workerEffort,omitempty"`
	WorkerHarnesses      map[string]string `json:"workerHarnesses,omitempty"`
	DefaultModel         string            `json:"defaultModel,omitempty"`
	DefaultEffortByModel map[string]string `json:"defaultEffortByModel,omitempty"`
	// TitleAutoRefresh is whether threads are retitled on their own mid-conversation (a new issue, a compaction or a
	// linked issue). Nil, the member never set it, means on.
	TitleAutoRefresh *bool `json:"titleAutoRefresh,omitempty"`
	// LinearAutoClose is whether archiving a thread moves its Linear issue to a completed state and bringing it back
	// returns the issue. Nil, the member never set it, means on.
	LinearAutoClose *bool `json:"linearAutoClose,omitempty"`
}

type StreamEvent struct {
	Type         string               `json:"type"`
	ThreadID     string               `json:"threadId"`
	TurnID       string               `json:"turnId,omitempty"`
	MessageID    string               `json:"messageId,omitempty"`
	Block        *TurnBlock           `json:"block,omitempty"`
	Approval     *Approval            `json:"approval,omitempty"`
	Question     *UserQuestion        `json:"question,omitempty"`
	Usage        *TokenUsage          `json:"usage,omitempty"`
	AutoDecision *AutoRoutingDecision `json:"autoDecision,omitempty"`
	// Message is the stored reply on done and error, and the turn so far on snapshot.
	Message *Message `json:"message,omitempty"`
	// UserMessage is the stored user request that started the turn (on user_message, snapshot, done, and error).
	UserMessage *Message `json:"userMessage,omitempty"`
	// PrevMessageID is the stored message ID immediately preceding the event's first appended message
	// (UserMessage when present, otherwise Message). Empty when the message is the thread's first message.
	PrevMessageID string `json:"prevMessageId,omitempty"`
	// MessageCount is the thread's total stored message count right after the event's message(s) were persisted.
	MessageCount int `json:"messageCount,omitempty"`
	// Thread is the thread's state on ready, done and error.
	Thread *Thread `json:"thread,omitempty"`
	// Preview is the managed preview session on preview_open.
	Preview   *PreviewSession `json:"preview,omitempty"`
	Delta     string          `json:"delta,omitempty"`
	Account   string          `json:"account,omitempty"`
	Title     string          `json:"title,omitempty"`
	Error     string          `json:"error,omitempty"`
	Timestamp string          `json:"timestamp"`
}

// NextPromptFeedbackOutcome records how a member reacted to a suggested next prompt on their next turn.
type NextPromptFeedbackOutcome string

const (
	NextPromptOutcomeExact   NextPromptFeedbackOutcome = "exact"
	NextPromptOutcomeEdited  NextPromptFeedbackOutcome = "edited"
	NextPromptOutcomeIgnored NextPromptFeedbackOutcome = "ignored"
)

// NextPromptFeedback is one implicit feedback pair captured when a member sends a follow-up after a suggestion.
type NextPromptFeedback struct {
	ID        string                    `json:"id"`
	MemberID  string                    `json:"memberId"`
	ThreadID  string                    `json:"threadId"`
	ProjectID string                    `json:"projectId,omitempty"`
	PrevReply string                    `json:"prevReply,omitempty"`
	Suggested string                    `json:"suggested"`
	Actual    string                    `json:"actual"`
	Outcome   NextPromptFeedbackOutcome `json:"outcome"`
	CreatedAt string                    `json:"createdAt"`
}

// NextPromptProfile holds the distilled per-member conversational rhythm and follow-up style guide.
type NextPromptProfile struct {
	MemberID      string `json:"memberId"`
	Summary       string `json:"summary"`
	SampleCount   int    `json:"sampleCount"`
	FeedbackCount int    `json:"feedbackCount"`
	UpdatedAt     string `json:"updatedAt"`
}
