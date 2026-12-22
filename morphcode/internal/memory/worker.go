package memory

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	WarmupDelay         = 15 * time.Second
	ScanInterval        = 2 * time.Minute
	MaxExtractWorkers   = 2
	ExtractLeaseTTL     = 5 * time.Minute
	DebounceNotifyDelay = 5 * time.Second
)

// ThreadRecord is the minimal thread snapshot the memory manager needs from morphcode's state store.
type ThreadRecord struct {
	Thread        model.Thread
	WorkspacePath string
	Imported      bool
	Internal      bool
}

// ThreadProvider supplies member threads and messages without creating an import cycle with internal/store.
type ThreadProvider interface {
	ListMemberIDs() []string
	ListMemberThreads(memberID string) []ThreadRecord
	ListThreadMessages(threadID string) []model.Message
	ActiveTurnCount() int
	ResolveProjectRepoKey(projectID string) string
}

// EventSink receives lightweight memory_status / memory_updated notifications for SSE broadcast.
type EventSink func(memberID, eventType string, payload any)

// ShareCandidatesSink receives policy-cleared durable team-memory candidates extracted from coding sessions.
type ShareCandidatesSink func(ctx context.Context, memberID, repoKey, threadID string, items []Stage1Item)

// Manager coordinates per-member memory stores, legacy migration, and background Phase 1/2 workers.
type Manager struct {
	dataRoot           string
	backgroundEnabled  bool
	threads            ThreadProvider
	phase1Completer    MemoryCompleter
	phase2Completer    MemoryCompleter
	quota              QuotaProvider
	onEvent            EventSink
	onShareCandidates  ShareCandidatesSink
	nowFn              func() time.Time
	warmupDelay        time.Duration
	scanInterval       time.Duration

	mu       sync.Mutex
	openMu   sync.Mutex
	stores   map[string]*Store
	migrated map[string]bool

	wakeCh chan string
	stopCh chan struct{}
	once   sync.Once
	wg     sync.WaitGroup
}

// ManagerOptions configures a Manager instance.
type ManagerOptions struct {
	DataRoot          string
	BackgroundEnabled bool // true only on local Mac bridge by default (ENG-7382 Decision 3)
	Threads           ThreadProvider
	Phase1Completer   MemoryCompleter
	Phase2Completer   MemoryCompleter
	Quota             QuotaProvider
	OnEvent           EventSink
	OnShareCandidates ShareCandidatesSink
	NowFn             func() time.Time
	WarmupDelay       time.Duration
	ScanInterval      time.Duration
}

// NewManager creates a memory Manager. Call Start(ctx) to launch background scanning.
func NewManager(opts ManagerOptions) *Manager {
	nowFn := opts.NowFn
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	warmup := opts.WarmupDelay
	if warmup <= 0 {
		warmup = WarmupDelay
	}
	interval := opts.ScanInterval
	if interval <= 0 {
		interval = ScanInterval
	}
	return &Manager{
		dataRoot:          strings.TrimSpace(opts.DataRoot),
		backgroundEnabled: opts.BackgroundEnabled,
		threads:           opts.Threads,
		phase1Completer:   opts.Phase1Completer,
		phase2Completer:   opts.Phase2Completer,
		quota:             opts.Quota,
		onEvent:           opts.OnEvent,
		onShareCandidates: opts.OnShareCandidates,
		nowFn:             nowFn,
		warmupDelay:       warmup,
		scanInterval:      interval,
		stores:            make(map[string]*Store),
		migrated:          make(map[string]bool),
		wakeCh:            make(chan string, 32),
		stopCh:            make(chan struct{}),
	}
}

// StoreFor returns (lazily opening and running 1-time legacy migration) the Store for memberID.
func (m *Manager) StoreFor(memberID string) (*Store, error) {
	key := CanonicalKey(memberID)
	m.mu.Lock()
	if st, ok := m.stores[key]; ok {
		m.mu.Unlock()
		return st, nil
	}
	m.mu.Unlock()

	// Serialize first-time SQLite WAL initialization per process so parallel Settings/API requests
	// do not race to open and switch memory.db into WAL mode concurrently.
	m.openMu.Lock()
	m.mu.Lock()
	if existing, ok := m.stores[key]; ok {
		m.mu.Unlock()
		m.openMu.Unlock()
		return existing, nil
	}
	m.mu.Unlock()

	st, err := OpenStore(MemoryRoot(m.dataRoot, key))
	if err != nil {
		m.openMu.Unlock()
		return nil, err
	}

	m.mu.Lock()
	m.stores[key] = st
	needMigrate := !m.migrated[key]
	m.migrated[key] = true
	m.mu.Unlock()
	m.openMu.Unlock()

	if needMigrate {
		var resolver func(string) string
		if m.threads != nil {
			resolver = m.threads.ResolveProjectRepoKey
		}
		_, _ = MigrateLegacyMemoryMD(st, m.dataRoot, key, resolver)
	}
	return st, nil
}

// Start launches the background scanner goroutine (no-op if BackgroundEnabled is false).
func (m *Manager) Start(ctx context.Context) {
	if !m.backgroundEnabled {
		return
	}
	m.wg.Add(1)
	go func() {
		defer m.wg.Done()
		select {
		case <-ctx.Done():
			return
		case <-m.stopCh:
			return
		case <-time.After(m.warmupDelay):
		}

		ticker := time.NewTicker(m.scanInterval)
		defer ticker.Stop()

		m.runScanCycle(ctx)
		for {
			select {
			case <-ctx.Done():
				return
			case <-m.stopCh:
				return
			case <-ticker.C:
				m.runScanCycle(ctx)
			case memberID := <-m.wakeCh:
				// Debounce quick bursts of thread settlements.
				select {
				case <-ctx.Done():
					return
				case <-m.stopCh:
					return
				case <-time.After(DebounceNotifyDelay):
				}
				m.scanMember(ctx, memberID)
			}
		}
	}()
}

// Close stops background workers and closes all open per-member memory.db handles.
func (m *Manager) Close() {
	m.once.Do(func() {
		close(m.stopCh)
	})
	m.wg.Wait()

	m.mu.Lock()
	defer m.mu.Unlock()
	for k, st := range m.stores {
		_ = st.Close()
		delete(m.stores, k)
	}
}

// NotifyThreadSettled signals the background scanner that a thread finished a turn.
func (m *Manager) NotifyThreadSettled(memberID string) {
	if !m.backgroundEnabled || strings.TrimSpace(memberID) == "" {
		return
	}
	select {
	case m.wakeCh <- CanonicalKey(memberID):
	default:
	}
}

// Emit broadcasts a memory SSE event if an EventSink is registered.
func (m *Manager) Emit(memberID, eventType string, payload any) {
	if m.onEvent != nil {
		m.onEvent(memberID, eventType, payload)
	}
}

func (m *Manager) runScanCycle(ctx context.Context) {
	if m.threads == nil {
		return
	}
	for _, memberID := range m.threads.ListMemberIDs() {
		if ctx.Err() != nil {
			return
		}
		m.scanMember(ctx, memberID)
	}
}

func (m *Manager) scanMember(ctx context.Context, memberID string) {
	st, err := m.StoreFor(memberID)
	if err != nil {
		return
	}
	cfg, err := st.LoadConfig()
	if err != nil || !cfg.Enabled {
		return
	}

	// 1. Phase 1: find eligible idle threads and extract with concurrency cap (2, or 1 if active streaming).
	if m.phase1Completer != nil && m.threads != nil {
		candidates := m.eligibleExtractCandidates(st, cfg, memberID)
		maxConc := MaxExtractWorkers
		if m.threads.ActiveTurnCount() > 0 {
			maxConc = 1
		}
		if len(candidates) > 0 {
			sem := make(chan struct{}, maxConc)
			var wg sync.WaitGroup
			for _, cand := range candidates {
				if ctx.Err() != nil {
					break
				}
				sem <- struct{}{}
				wg.Add(1)
				go func(rec ThreadRecord) {
					defer wg.Done()
					defer func() { <-sem }()
					_, _ = m.ExtractThread(ctx, memberID, rec, false)
				}(cand)
			}
			wg.Wait()
		}
	}

	// 2. Phase 2: check trigger conditions and consolidate if due.
	if m.phase2Completer != nil && m.shouldRunPhase2(st, cfg) {
		_, _ = m.Consolidate(ctx, memberID, false)
	}
}

func (m *Manager) eligibleExtractCandidates(st *Store, cfg Config, memberID string) []ThreadRecord {
	if m.threads == nil {
		return nil
	}
	now := m.nowFn()
	idleDur := time.Duration(cfg.IdleMinutes) * time.Minute
	all := m.threads.ListMemberThreads(memberID)
	var eligible []ThreadRecord
	for _, rec := range all {
		if !m.isThreadEligibleForExtract(st, cfg, rec, now, idleDur, false) {
			continue
		}
		eligible = append(eligible, rec)
	}
	return eligible
}

func (m *Manager) isThreadEligibleForExtract(st *Store, cfg Config, rec ThreadRecord, now time.Time, idleDur time.Duration, force bool) bool {
	if rec.Internal || rec.Thread.ID == "" {
		return false
	}
	if rec.Thread.ParentThreadID != "" {
		// Subagent child threads are summarized in parent turns; skip standalone extraction.
		return false
	}
	if rec.Imported && !cfg.IncludeImportedSessions && !force {
		return false
	}
	mode := NormalizeThreadMemoryMode(rec.Thread.MemoryMode)
	if mode != MemoryModeInherit && !force {
		return false
	}
	if rec.Thread.Status == "running" {
		return false
	}
	repoKey, _ := ResolveRepoKey(rec.WorkspacePath)
	if cfg.IsRepoExcluded(repoKey) {
		return false
	}
	if !force {
		updated := parseTimeVal(rec.Thread.UpdatedAt)
		if updated.IsZero() || now.Sub(updated) < idleDur {
			return false
		}
	}
	msgs := m.threads.ListThreadMessages(rec.Thread.ID)
	if len(msgs) == 0 {
		return false
	}
	wm, _, err := st.GetWatermark(rec.Thread.ID)
	if err != nil {
		return false
	}
	return len(msgs) > wm.LastExtractedSeq
}

// ExtractThread runs Phase 1 extraction for one thread under a per-thread lease lock.
func (m *Manager) ExtractThread(ctx context.Context, memberID string, rec ThreadRecord, force bool) (Phase1Result, error) {
	if m.phase1Completer == nil {
		return Phase1Result{}, fmt.Errorf("phase1 extractor completer not configured")
	}
	st, err := m.StoreFor(memberID)
	if err != nil {
		return Phase1Result{}, err
	}
	cfg, err := st.LoadConfig()
	if err != nil {
		return Phase1Result{}, err
	}
	now := m.nowFn()
	if !force && !cfg.Enabled {
		return Phase1Result{Skipped: true, SkippedReason: "memory_disabled"}, nil
	}

	leaseOwner := newID("p1")
	job, claimed, err := st.ClaimJob(JobExtract, rec.Thread.ID, leaseOwner, ExtractLeaseTTL, now)
	if err != nil {
		return Phase1Result{}, err
	}
	if !claimed {
		return Phase1Result{Skipped: true, SkippedReason: "extract_lease_busy"}, nil
	}

	m.Emit(memberID, "memory_status", m.Status(memberID))

	repoKey, _ := ResolveRepoKey(rec.WorkspacePath)
	msgs := m.threads.ListThreadMessages(rec.Thread.ID)
	res, runErr := RunPhase1Extract(ctx, Phase1Input{
		Store:         st,
		Completer:     m.phase1Completer,
		Config:        cfg,
		DataRoot:      m.dataRoot,
		MemberID:      memberID,
		Thread:        rec.Thread,
		WorkspacePath: rec.WorkspacePath,
		RepoKey:       repoKey,
		Messages:      msgs,
		Now:           now,
	})
	if runErr != nil {
		_ = st.FailJob(job.ID, leaseOwner, runErr.Error(), computeBackoff(job.Attempts), m.nowFn())
		m.Emit(memberID, "memory_status", m.Status(memberID))
		return res, runErr
	}
	_ = st.CompleteJob(job.ID, leaseOwner, m.nowFn())
	m.Emit(memberID, "memory_status", m.Status(memberID))
	if res.Output != nil {
		m.Emit(memberID, "memory_updated", map[string]any{"phase": "extract", "threadId": rec.Thread.ID, "keptItems": res.KeptItems})
		if m.onShareCandidates != nil && repoKey != "" && !rec.Imported && NormalizeThreadMemoryMode(rec.Thread.MemoryMode) != MemoryModeOff && strings.TrimSpace(res.Output.RawJSON) != "" {
			var payload Stage1Payload
			if json.Unmarshal([]byte(res.Output.RawJSON), &payload) == nil {
				var shareable []Stage1Item
				for _, it := range payload.Items {
					if it.ShareCandidate {
						shareable = append(shareable, it)
					}
				}
				if len(shareable) > 0 {
					m.onShareCandidates(ctx, memberID, repoKey, rec.Thread.ID, shareable)
				}
			}
		}
	}
	return res, nil
}

// ExtractAllIdle extracts all eligible idle threads for memberID (manual trigger or background).
func (m *Manager) ExtractAllIdle(ctx context.Context, memberID string, force bool) (int, error) {
	st, err := m.StoreFor(memberID)
	if err != nil {
		return 0, err
	}
	cfg, err := st.LoadConfig()
	if err != nil {
		return 0, err
	}
	if m.threads == nil {
		return 0, nil
	}
	now := m.nowFn()
	idleDur := time.Duration(cfg.IdleMinutes) * time.Minute
	extracted := 0
	var firstErr error
	for _, rec := range m.threads.ListMemberThreads(memberID) {
		if !m.isThreadEligibleForExtract(st, cfg, rec, now, idleDur, force) {
			continue
		}
		res, err := m.ExtractThread(ctx, memberID, rec, force)
		if err != nil && firstErr == nil {
			firstErr = err
			continue
		}
		if !res.Skipped {
			extracted++
		}
	}
	return extracted, firstErr
}

func (m *Manager) shouldRunPhase2(st *Store, cfg Config) bool {
	count, oldest, err := st.CountUnconsolidatedStage1()
	if err != nil || count == 0 {
		return false
	}
	now := m.nowFn()
	// Trigger B: >= 1 output and oldest unconsolidated output >= ConsolidateMaxAgeHours (default 4h).
	if oldest != nil && now.Sub(*oldest) >= time.Duration(cfg.ConsolidateMaxAgeHours)*time.Hour {
		return true
	}
	// Trigger A: >= ConsolidateMinOutputs (default 3) AND >= ConsolidateCooldownMinutes since last success.
	if count >= cfg.ConsolidateMinOutputs {
		lastOK, _ := st.LatestRun(string(PhaseConsolidate), "done")
		if lastOK == nil {
			return true
		}
		if now.Sub(lastOK.CreatedAt) >= time.Duration(cfg.ConsolidateCooldownMinutes)*time.Minute {
			return true
		}
	}
	return false
}

// Consolidate executes Phase 2 consolidation for memberID.
func (m *Manager) Consolidate(ctx context.Context, memberID string, force bool) (Phase2Result, error) {
	if m.phase2Completer == nil {
		return Phase2Result{}, fmt.Errorf("phase2 consolidation completer not configured")
	}
	st, err := m.StoreFor(memberID)
	if err != nil {
		return Phase2Result{}, err
	}
	cfg, err := st.LoadConfig()
	if err != nil {
		return Phase2Result{}, err
	}
	if !force && !cfg.Enabled {
		return Phase2Result{Skipped: true, SkippedReason: "memory_disabled"}, nil
	}

	digests := map[string]string{}
	if globalDigest := BuildAgentsDigest("", m.dataRoot, memberID); globalDigest != "" {
		digests["global"] = globalDigest
	}
	if m.threads != nil {
		for _, rec := range m.threads.ListMemberThreads(memberID) {
			if rec.WorkspacePath == "" {
				continue
			}
			rk, _ := ResolveRepoKey(rec.WorkspacePath)
			if rk != "" && digests[rk] == "" {
				if d := BuildAgentsDigest(rec.WorkspacePath, "", ""); d != "" {
					digests[rk] = d
				}
			}
		}
	}

	m.Emit(memberID, "memory_status", m.Status(memberID))
	res, runErr := RunPhase2Consolidate(ctx, Phase2Input{
		Store:             st,
		Completer:         m.phase2Completer,
		Quota:             m.quota,
		Config:            cfg,
		DataRoot:          m.dataRoot,
		MemberID:          memberID,
		Force:             force,
		AgentsDigestByKey: digests,
		Now:               m.nowFn(),
	})
	m.Emit(memberID, "memory_status", m.Status(memberID))
	if runErr == nil && !res.Skipped && !res.Deferred {
		m.Emit(memberID, "memory_updated", map[string]any{
			"phase":            "consolidate",
			"runId":            res.RunID,
			"snapshotId":       res.SnapshotID,
			"affectedRepoKeys": res.AffectedRepoKeys,
		})
	}
	return res, runErr
}

// Status computes live pipeline status for memberID (used by GET /v1/code/memory/status & SSE).
func (m *Manager) Status(memberID string) Status {
	st, err := m.StoreFor(memberID)
	if err != nil {
		return Status{LastError: err.Error(), RepoKeys: []string{}}
	}
	cfg, _ := st.LoadConfig()
	now := m.nowFn()
	total, active, pinned, suggested := st.ItemCounts()
	unconsolidated, _, _ := st.CountUnconsolidatedStage1()
	rollouts, _ := st.ListRollouts("", 500)
	snaps, _ := ListSnapshots(st)
	pendingExtract := 0
	if cfg.Enabled && m.threads != nil {
		pendingExtract = len(m.eligibleExtractCandidates(st, cfg, memberID))
	}

	status := Status{
		Enabled:             cfg.Enabled,
		PendingExtractCount: pendingExtract,
		UnconsolidatedCount: unconsolidated,
		TotalItems:          total,
		ActiveItems:         active,
		PinnedItems:         pinned,
		SuggestedPruneCount: suggested,
		RolloutCount:        len(rollouts),
		SnapshotCount:       len(snaps),
		MinAgyQuotaPct:      cfg.MinAgyQuotaPct,
		Extracting:          st.ActiveJobCount(JobExtract, now) > 0,
		Consolidating:       st.ActiveJobCount(JobConsolidate, now) > 0,
		RepoKeys:            st.ListRepoKeys(),
	}
	if status.RepoKeys == nil {
		status.RepoKeys = []string{}
	}

	if lastExt, _ := st.LatestRun(string(PhaseExtract), "done"); lastExt != nil {
		t := lastExt.CreatedAt
		status.LastExtractAt = &t
	}
	if lastCon, _ := st.LatestRun(string(PhaseConsolidate), "done"); lastCon != nil {
		t := lastCon.CreatedAt
		status.LastConsolidateAt = &t
	}
	if lastRun, _ := st.LatestRun("", ""); lastRun != nil && (lastRun.Status == "failed" || lastRun.Status == "deferred") {
		status.LastError = lastRun.Error
		status.LastErrorPhase = lastRun.Phase
	}
	if m.quota != nil {
		if remPct, known := m.quota.BestAgyRemainingQuotaPct(memberID, now); known {
			v := remPct
			status.AgyQuotaRemainingPct = &v
			status.AgyQuotaGuardBlocked = cfg.MinAgyQuotaPct > 0 && remPct < float64(cfg.MinAgyQuotaPct)
		}
	}
	return status
}
