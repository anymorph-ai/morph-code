package store

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var idCounter atomic.Uint64

func nextID(prefix string) string {
	return fmt.Sprintf("%s-%d-%d", prefix, time.Now().UnixNano(), idCounter.Add(1))
}

var (
	ErrNotFound            = errors.New("not found")
	ErrThreadApprovalBlock = errors.New("sensitive action does not allow thread-wide approval")
)

type persistedState struct {
	Projects     map[string]*model.Project            `json:"projects"`
	Threads      map[string]*model.Thread             `json:"threads"`
	Messages     map[string][]model.Message           `json:"messages,omitempty"`
	Approvals    map[string]*model.Approval           `json:"approvals"`
	Artifacts    map[string]*model.Artifact           `json:"artifacts"`
	Plugins      map[string][]model.PluginConnection  `json:"plugins"` // memberId -> plugins
	Schedules    map[string]*model.Schedule           `json:"schedules"`
	Workflows    map[string]*model.WorkflowDefinition `json:"workflows,omitempty"`
	WorkflowRuns map[string]*model.WorkflowRun        `json:"workflowRuns,omitempty"`
}

const (
	defaultMaxCachedMessageThreads  = 128
	defaultMaxCachedSubagentThreads = 32
)

type msgMetaEntry struct {
	count  int
	lastID string
}

type cachedThreadMessages struct {
	msgs     []model.Message
	lastUsed atomic.Int64
}

type msgLoadCall struct {
	done chan struct{}
	msgs []model.Message
}

type threadGroupMemberEntry struct {
	threadID string
	addedAt  string
}

// Store persists Morph Code workspaces, threads, messages, approvals, artifacts, plugins, and schedules
// in a crash-safe SQLite WAL database while keeping an in-memory read mirror for metadata and a bounded
// lazy-loaded LRU cache for thread messages.
type Store struct {
	mu                       sync.RWMutex
	filePath                 string
	dbPath                   string
	db                       *sql.DB
	readDB                   *sql.DB
	readSelectMessages       *sql.Stmt
	readSelectMsgMeta        *sql.Stmt
	stmts                    *preparedStmts
	state                    persistedState
	messages                 map[string]*cachedThreadMessages
	subagentMessages         map[string]*cachedThreadMessages
	msgMeta                  map[string]msgMetaEntry
	maxCachedMessageThreads  int
	maxCachedSubagentThreads int
	msgAccessClock           atomic.Int64
	msgWriteSeq              uint64
	msgLoadsMu               sync.Mutex
	msgLoads                 map[string]*msgLoadCall
	// Secondary indexes for O(1) per-thread approval and artifact lookups (guarded by s.mu).
	approvalsByThread map[string]map[string]*model.Approval
	artifactsByThread map[string]map[string]*model.Artifact
	// In-memory mirror of thread_groups and thread_group_members (guarded by s.mu).
	threadGroups       map[string]*model.ThreadGroup
	threadGroupMembers map[string][]threadGroupMemberEntry
	threadToGroup      map[string]string
	// Lock-free monotonic generation counters for O(1) ETag computation.
	globalGen             atomic.Uint64
	anyGen                atomic.Uint64
	memberGens            sync.Map // string -> *atomic.Uint64
	subagentGlobalGen     atomic.Uint64
	subagentAnyGen        atomic.Uint64
	subagentGens          sync.Map // string -> *atomic.Uint64
	threadRevs            sync.Map // string -> *atomic.Uint64
	threadGroupGlobalGen  atomic.Uint64
	threadGroupMemberGens sync.Map // string -> *atomic.Uint64
	// changed closes at the next change and is then replaced, so whoever follows the workspace wakes once per change.
	changed       chan struct{}
	memberChanged map[string]chan struct{}
}

func NewStore(filePath string) (*Store, error) {
	dbPath, legacyJSON := resolveStorePaths(filePath)
	db, err := openSQLite(dbPath)
	if err != nil {
		return nil, err
	}
	stmts, err := prepareStoreStmts(db)
	if err != nil {
		_ = db.Close()
		return nil, err
	}

	s := &Store{
		filePath: filePath,
		dbPath:   dbPath,
		db:       db,
		stmts:    stmts,
		state: persistedState{
			Projects:     make(map[string]*model.Project),
			Threads:      make(map[string]*model.Thread),
			Approvals:    make(map[string]*model.Approval),
			Artifacts:    make(map[string]*model.Artifact),
			Plugins:      make(map[string][]model.PluginConnection),
			Schedules:    make(map[string]*model.Schedule),
			Workflows:    make(map[string]*model.WorkflowDefinition),
			WorkflowRuns: make(map[string]*model.WorkflowRun),
		},
		messages:                 make(map[string]*cachedThreadMessages),
		subagentMessages:         make(map[string]*cachedThreadMessages),
		msgMeta:                  make(map[string]msgMetaEntry),
		maxCachedMessageThreads:  defaultMaxCachedMessageThreads,
		maxCachedSubagentThreads: defaultMaxCachedSubagentThreads,
		msgLoads:                 make(map[string]*msgLoadCall),
		approvalsByThread:        make(map[string]map[string]*model.Approval),
		artifactsByThread:        make(map[string]map[string]*model.Artifact),
		threadGroups:             make(map[string]*model.ThreadGroup),
		threadGroupMembers:       make(map[string][]threadGroupMemberEntry),
		threadToGroup:            make(map[string]string),
		changed:                  make(chan struct{}),
		memberChanged:            make(map[string]chan struct{}),
	}
	s.globalGen.Store(1)
	s.anyGen.Store(1)
	s.threadGroupGlobalGen.Store(1)

	if err := s.migrateLegacyJSONIfNeeded(legacyJSON); err != nil {
		stmts.Close()
		_ = db.Close()
		return nil, err
	}
	if err := s.loadFromDB(); err != nil {
		stmts.Close()
		_ = db.Close()
		return nil, err
	}
	if dbPath != ":memory:" {
		if rdb, rstmt, rmeta, err := openSQLiteReadPool(dbPath); err != nil {
			log.Printf("store: open read pool for %s (falling back to writer db): %v", dbPath, err)
		} else {
			s.readDB = rdb
			s.readSelectMessages = rstmt
			s.readSelectMsgMeta = rmeta
		}
	}
	return s, nil
}

// Close flushes and closes the underlying SQLite connection.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.readSelectMsgMeta != nil {
		_ = s.readSelectMsgMeta.Close()
		s.readSelectMsgMeta = nil
	}
	if s.readSelectMessages != nil {
		_ = s.readSelectMessages.Close()
		s.readSelectMessages = nil
	}
	if s.readDB != nil {
		_ = s.readDB.Close()
		s.readDB = nil
	}
	if s.db == nil {
		return nil
	}
	if s.stmts != nil {
		s.stmts.Close()
		s.stmts = nil
	}
	if s.dbPath != ":memory:" {
		_, _ = s.db.Exec("PRAGMA wal_checkpoint(TRUNCATE);")
	}
	err := s.db.Close()
	s.db = nil
	return err
}

func bumpAtomicCounter(m *sync.Map, key string) {
	if v, ok := m.Load(key); ok {
		v.(*atomic.Uint64).Add(1)
		return
	}
	actual, _ := m.LoadOrStore(key, &atomic.Uint64{})
	actual.(*atomic.Uint64).Add(1)
}

func readAtomicCounter(m *sync.Map, key string) uint64 {
	if v, ok := m.Load(key); ok {
		return v.(*atomic.Uint64).Load()
	}
	return 0
}

func (s *Store) bumpGlobalGen() {
	s.globalGen.Add(1)
	s.anyGen.Add(1)
}

func (s *Store) bumpMemberGen(memberID string) {
	s.anyGen.Add(1)
	memberID = strings.TrimSpace(memberID)
	if memberID == "" {
		s.globalGen.Add(1)
		return
	}
	bumpAtomicCounter(&s.memberGens, memberID)
}

func (s *Store) bumpThreadRev(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	bumpAtomicCounter(&s.threadRevs, threadID)
}

func (s *Store) bumpThreadGroupsGen(memberID string) {
	memberID = strings.TrimSpace(memberID)
	if memberID == "" {
		s.threadGroupGlobalGen.Add(1)
		return
	}
	bumpAtomicCounter(&s.threadGroupMemberGens, memberID)
}

func (s *Store) bumpSubagentGen(memberID string) {
	s.subagentAnyGen.Add(1)
	memberID = strings.TrimSpace(memberID)
	if memberID == "" {
		s.subagentGlobalGen.Add(1)
		return
	}
	bumpAtomicCounter(&s.subagentGens, memberID)
}

// SubagentGeneration returns lock-free monotonic generation counters for subagent thread mutations
// belonging to memberID and global subagent state. Only included in ETag when includeSubagent=true.
func (s *Store) SubagentGeneration(memberID string) (memberGen, globalGen uint64) {
	if s == nil {
		return 0, 0
	}
	globalGen = s.subagentGlobalGen.Load()
	if m := strings.TrimSpace(memberID); m != "" {
		memberGen = readAtomicCounter(&s.subagentGens, m)
	}
	return memberGen, globalGen
}

// AnySubagentGeneration returns a lock-free monotonic counter incremented on every subagent mutation.
func (s *Store) AnySubagentGeneration() uint64 {
	if s == nil {
		return 0
	}
	return s.subagentAnyGen.Load()
}

// StateGeneration returns lock-free monotonic generation counters for memberID and global/shared state.
func (s *Store) StateGeneration(memberID string) (memberGen, globalGen uint64) {
	if s == nil {
		return 0, 0
	}
	globalGen = s.globalGen.Load()
	if m := strings.TrimSpace(memberID); m != "" {
		memberGen = readAtomicCounter(&s.memberGens, m)
	}
	return memberGen, globalGen
}

// AnyGeneration returns a lock-free monotonic counter incremented on every store mutation across all members.
func (s *Store) AnyGeneration() uint64 {
	if s == nil {
		return 0
	}
	return s.anyGen.Load()
}

// ThreadRevision returns a lock-free monotonic counter incremented whenever threadID's metadata, messages,
// approvals, or artifacts mutate.
func (s *Store) ThreadRevision(threadID string) uint64 {
	if s == nil {
		return 0
	}
	return readAtomicCounter(&s.threadRevs, strings.TrimSpace(threadID))
}

// ThreadGroupsGeneration returns lock-free monotonic generation counters for memberID's thread groups.
func (s *Store) ThreadGroupsGeneration(memberID string) (memberGen, globalGen uint64) {
	if s == nil {
		return 0, 0
	}
	globalGen = s.threadGroupGlobalGen.Load()
	if m := strings.TrimSpace(memberID); m != "" {
		memberGen = readAtomicCounter(&s.threadGroupMemberGens, m)
	}
	return memberGen, globalGen
}

// HasReadPool reports whether the store has an active dedicated read-only WAL SQLite connection pool.
func (s *Store) HasReadPool() bool {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.readDB != nil && s.readSelectMessages != nil
}

// CachedMessageThreadCount reports how many threads currently have messages resident in the in-memory LRU caches.
func (s *Store) CachedMessageThreadCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.messages) + len(s.subagentMessages)
}

// CachedUserMessageThreadCount reports how many non-subagent threads have messages resident in the main LRU cache.
func (s *Store) CachedUserMessageThreadCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.messages)
}

// CachedSubagentMessageThreadCount reports how many subagent threads have messages resident in the subagent LRU cache.
func (s *Store) CachedSubagentMessageThreadCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.subagentMessages)
}

func msgMetaOf(msgs []model.Message) msgMetaEntry {
	if len(msgs) == 0 {
		return msgMetaEntry{}
	}
	return msgMetaEntry{count: len(msgs), lastID: msgs[len(msgs)-1].ID}
}

func (s *Store) indexApprovalLocked(a *model.Approval) {
	if a == nil || a.ThreadID == "" {
		return
	}
	m := s.approvalsByThread[a.ThreadID]
	if m == nil {
		m = make(map[string]*model.Approval)
		s.approvalsByThread[a.ThreadID] = m
	}
	m[a.ID] = a
}

func (s *Store) unindexApprovalLocked(a *model.Approval) {
	if a == nil || a.ThreadID == "" {
		return
	}
	if m := s.approvalsByThread[a.ThreadID]; m != nil {
		delete(m, a.ID)
		if len(m) == 0 {
			delete(s.approvalsByThread, a.ThreadID)
		}
	}
}

func (s *Store) indexArtifactLocked(a *model.Artifact) {
	if a == nil || a.ThreadID == "" {
		return
	}
	m := s.artifactsByThread[a.ThreadID]
	if m == nil {
		m = make(map[string]*model.Artifact)
		s.artifactsByThread[a.ThreadID] = m
	}
	m[a.ID] = a
}

func (s *Store) unindexArtifactLocked(a *model.Artifact) {
	if a == nil || a.ThreadID == "" {
		return
	}
	if m := s.artifactsByThread[a.ThreadID]; m != nil {
		delete(m, a.ID)
		if len(m) == 0 {
			delete(s.artifactsByThread, a.ThreadID)
		}
	}
}

func (s *Store) isSubagentThreadLocked(threadID string) bool {
	if th, ok := s.state.Threads[threadID]; ok && th.IsSubagent() {
		return true
	}
	return false
}

func (s *Store) getCachedMessagesEntryRLocked(threadID string) *cachedThreadMessages {
	if e, ok := s.messages[threadID]; ok {
		return e
	}
	if e, ok := s.subagentMessages[threadID]; ok {
		return e
	}
	return nil
}

func (s *Store) putMessageCacheLocked(threadID string, msgs []model.Message) {
	tick := s.msgAccessClock.Add(1)
	entry := &cachedThreadMessages{msgs: msgs}
	entry.lastUsed.Store(tick)

	var cache map[string]*cachedThreadMessages
	var limit int
	if s.isSubagentThreadLocked(threadID) {
		delete(s.messages, threadID)
		cache = s.subagentMessages
		limit = s.maxCachedSubagentThreads
		if limit <= 0 {
			limit = defaultMaxCachedSubagentThreads
		}
	} else {
		delete(s.subagentMessages, threadID)
		cache = s.messages
		limit = s.maxCachedMessageThreads
		if limit <= 0 {
			limit = defaultMaxCachedMessageThreads
		}
	}
	cache[threadID] = entry
	s.msgMeta[threadID] = msgMetaOf(msgs)

	for len(cache) > limit {
		var victimID string
		var minTick int64
		for id, e := range cache {
			if id == threadID {
				continue
			}
			used := e.lastUsed.Load()
			if victimID == "" || used < minTick {
				victimID = id
				minTick = used
			}
		}
		if victimID == "" {
			break
		}
		delete(cache, victimID)
	}
}

func (s *Store) forgetMessageCacheLocked(threadID string) {
	delete(s.messages, threadID)
	delete(s.subagentMessages, threadID)
	delete(s.msgMeta, threadID)
}

// loadThreadMessagesLocked returns the thread's messages, lazily loading from SQLite into the bounded LRU cache on miss.
// Caller must hold s.mu.Lock().
func (s *Store) loadThreadMessagesLocked(threadID string) []model.Message {
	if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
		entry.lastUsed.Store(s.msgAccessClock.Add(1))
		return entry.msgs
	}
	loaded, err := s.queryMessagesLocked(threadID)
	if err != nil {
		log.Printf("store: load messages for thread %s: %v", threadID, err)
		return nil
	}
	if loaded == nil {
		loaded = []model.Message{}
	}
	s.putMessageCacheLocked(threadID, loaded)
	return loaded
}

// loadThreadMessagesShared loads threadID's messages outside s.mu using per-thread singleflight
// against the dedicated read-only WAL connection pool, acquiring s.mu.Lock() only briefly to
// insert the decoded immutable slice into the bounded LRU cache.
func (s *Store) loadThreadMessagesShared(threadID string) []model.Message {
	s.msgLoadsMu.Lock()
	if call, ok := s.msgLoads[threadID]; ok {
		s.msgLoadsMu.Unlock()
		<-call.done
		return call.msgs
	}
	call := &msgLoadCall{done: make(chan struct{})}
	s.msgLoads[threadID] = call
	s.msgLoadsMu.Unlock()

	defer func() {
		s.msgLoadsMu.Lock()
		delete(s.msgLoads, threadID)
		s.msgLoadsMu.Unlock()
		close(call.done)
	}()

	for attempt := 0; attempt < 2; attempt++ {
		s.mu.RLock()
		if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
			entry.lastUsed.Store(s.msgAccessClock.Add(1))
			msgs := entry.msgs
			s.mu.RUnlock()
			call.msgs = msgs
			return msgs
		}
		seqBefore := s.msgWriteSeq
		readStmt := s.readSelectMessages
		var fallbackStmt *sql.Stmt
		if readStmt == nil && s.stmts != nil {
			fallbackStmt = s.stmts.selectMessagesByThread
		}
		closed := s.db == nil
		s.mu.RUnlock()

		if closed {
			call.msgs = []model.Message{}
			return call.msgs
		}

		stmt := readStmt
		if stmt == nil {
			stmt = fallbackStmt
		}
		loaded, err := queryMessagesWithStmt(stmt, threadID)
		if err != nil {
			log.Printf("store: load messages for thread %s: %v", threadID, err)
			call.msgs = []model.Message{}
			return call.msgs
		}
		if loaded == nil {
			loaded = []model.Message{}
		}

		s.mu.Lock()
		if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
			entry.lastUsed.Store(s.msgAccessClock.Add(1))
			msgs := entry.msgs
			s.mu.Unlock()
			call.msgs = msgs
			return msgs
		}
		if s.msgWriteSeq == seqBefore {
			s.putMessageCacheLocked(threadID, loaded)
			s.mu.Unlock()
			call.msgs = loaded
			return loaded
		}
		s.mu.Unlock()
	}

	s.mu.Lock()
	msgs := s.loadThreadMessagesLocked(threadID)
	s.mu.Unlock()
	call.msgs = msgs
	return msgs
}

// withThreadMessages invokes fn with an immutable slice of threadID's messages.
// On cache hit it acquires only s.mu.RLock() and records LRU recency atomically without copying;
// on miss it loads lock-free via singleflight before invoking fn.
func (s *Store) withThreadMessages(threadID string, fn func(src []model.Message)) {
	s.mu.RLock()
	if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
		entry.lastUsed.Store(s.msgAccessClock.Add(1))
		fn(entry.msgs)
		s.mu.RUnlock()
		return
	}
	s.mu.RUnlock()

	msgs := s.loadThreadMessagesShared(threadID)
	fn(msgs)
}

func (s *Store) getMessagesSnapshot(threadID string) []model.Message {
	var out []model.Message
	s.withThreadMessages(threadID, func(src []model.Message) {
		out = make([]model.Message, len(src))
		copy(out, src)
	})
	return out
}

// MessageSummary returns the message count and last message ID for threadID in O(1) from the in-memory
// metadata map (or via a lightweight COUNT/LIMIT 1 SQL query on cold miss, never unmarshaling message JSON).
func (s *Store) MessageSummary(threadID string) (count int, lastMsgID string) {
	s.mu.RLock()
	if meta, ok := s.msgMeta[threadID]; ok {
		s.mu.RUnlock()
		return meta.count, meta.lastID
	}
	if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
		meta := msgMetaOf(entry.msgs)
		s.mu.RUnlock()
		return meta.count, meta.lastID
	}
	seqBefore := s.msgWriteSeq
	stmt := s.readSelectMsgMeta
	if stmt == nil && s.stmts != nil {
		stmt = s.stmts.selectMessageMeta
	}
	closed := s.db == nil
	s.mu.RUnlock()

	if closed || stmt == nil {
		return 0, ""
	}
	if err := stmt.QueryRow(threadID, threadID).Scan(&count, &lastMsgID); err != nil {
		log.Printf("store: query message summary for thread %s: %v", threadID, err)
		return 0, ""
	}

	s.mu.Lock()
	defer s.mu.Unlock()
	if meta, ok := s.msgMeta[threadID]; ok {
		return meta.count, meta.lastID
	}
	if s.msgWriteSeq == seqBefore {
		if _, exists := s.state.Threads[threadID]; exists {
			s.msgMeta[threadID] = msgMetaEntry{count: count, lastID: lastMsgID}
		}
		return count, lastMsgID
	}
	// A concurrent write occurred during the unlocked query; re-read from cache or writer stmt.
	if entry := s.getCachedMessagesEntryRLocked(threadID); entry != nil {
		meta := msgMetaOf(entry.msgs)
		s.msgMeta[threadID] = meta
		return meta.count, meta.lastID
	}
	if s.stmts != nil && s.stmts.selectMessageMeta != nil {
		if err := s.stmts.selectMessageMeta.QueryRow(threadID, threadID).Scan(&count, &lastMsgID); err == nil {
			if _, exists := s.state.Threads[threadID]; exists {
				s.msgMeta[threadID] = msgMetaEntry{count: count, lastID: lastMsgID}
			}
		}
	}
	return count, lastMsgID
}

// DBPath returns the SQLite file path (or ":memory:").
func (s *Store) DBPath() string {
	return s.dbPath
}

// Changed returns a channel that closes at the next change to the workspace.
func (s *Store) Changed() <-chan struct{} {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.changed
}

// ChangedForMember returns a channel that closes at the next change belonging to memberID.
// When memberID is empty, it follows all workspace changes.
func (s *Store) ChangedForMember(memberID string) <-chan struct{} {
	memberID = strings.TrimSpace(memberID)
	if memberID == "" {
		return s.Changed()
	}
	s.mu.RLock()
	if ch, ok := s.memberChanged[memberID]; ok {
		s.mu.RUnlock()
		return ch
	}
	s.mu.RUnlock()

	s.mu.Lock()
	defer s.mu.Unlock()
	ch, ok := s.memberChanged[memberID]
	if !ok {
		ch = make(chan struct{})
		s.memberChanged[memberID] = ch
	}
	return ch
}

func (s *Store) signalChangedLocked() {
	s.bumpGlobalGen()
	close(s.changed)
	s.changed = make(chan struct{})
	for m, ch := range s.memberChanged {
		close(ch)
		s.memberChanged[m] = make(chan struct{})
	}
}

func (s *Store) signalMemberChangedLocked(memberID string) {
	s.bumpMemberGen(memberID)
	close(s.changed)
	s.changed = make(chan struct{})
	memberID = strings.TrimSpace(memberID)
	if memberID == "" {
		for m, ch := range s.memberChanged {
			close(ch)
			s.memberChanged[m] = make(chan struct{})
		}
		return
	}
	if ch, ok := s.memberChanged[memberID]; ok {
		close(ch)
		s.memberChanged[memberID] = make(chan struct{})
	}
}

// NotifyMemberChanged wakes workspace event streams for memberID when ephemeral in-memory state
// (such as pending interactive questions) changes without writing to SQLite.
func (s *Store) NotifyMemberChanged(memberID string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.signalMemberChangedLocked(memberID)
}

func (s *Store) runTx(fn func(tx *sql.Tx) error) error {
	if s.db == nil {
		return errors.New("store is closed")
	}
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	if err := fn(tx); err != nil {
		_ = tx.Rollback()
		return err
	}
	return tx.Commit()
}

func nowISO() string {
	return time.Now().UTC().Format(time.RFC3339)
}

// writeFileAtomic replaces path with data readable by the daemon's user alone.
func writeFileAtomic(path string, data []byte) error {
	return WriteFileAtomic(path, data, 0o600)
}

// WriteFileAtomic replaces path with data through a temporary file of its own in the same folder, synced to disk
// before the rename, so a crash leaves either the old file or the new one and two writers never share a temp file.
func WriteFileAtomic(path string, data []byte, perm os.FileMode) (err error) {
	dir := filepath.Dir(path)
	f, err := os.CreateTemp(dir, ".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	defer func() {
		if err != nil {
			_ = os.Remove(tmp)
		}
	}()
	if _, err = f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Chmod(perm); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err = f.Close(); err != nil {
		return err
	}
	if err = os.Rename(tmp, path); err != nil {
		return err
	}
	if d, dirErr := os.Open(dir); dirErr == nil {
		_ = d.Sync()
		_ = d.Close()
	}
	return nil
}

func (s *Store) CreateProject(p model.Project) (model.Project, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.createProjectLocked(p)
}

func (s *Store) createProjectLocked(p model.Project) (model.Project, error) {
	if strings.TrimSpace(p.Name) == "" {
		return model.Project{}, errors.New("project name is required")
	}
	if p.ID == "" {
		p.ID = nextID("proj")
	}
	p.DefaultTarget = p.DefaultTarget.Normalized()
	if p.DefaultModel == "" {
		p.DefaultModel = "agy/gemini-4-neon-medium"
	}
	now := nowISO()
	if p.CreatedAt == "" {
		p.CreatedAt = now
	}
	p.UpdatedAt = now
	if err := s.upsertProjectDirect(p); err != nil {
		return model.Project{}, err
	}
	cp := p
	s.state.Projects[p.ID] = &cp
	s.signalMemberChangedLocked(p.MemberID)
	return p, nil
}

// earlierDefaultNames are the names morphcode and the app gave the projects they made on their own before
// conversations had a project of their own: an empty cloud folder and the Mac's ~/project.
var earlierDefaultNames = map[string]bool{"Workspace": true, "Local Mac": true}

// EnsureChatsProject returns the member's conversations project. A member without one gets their oldest earlier
// default project, which keeps its folder and threads, and otherwise fresh.
func (s *Store) EnsureChatsProject(memberID string, fresh model.Project) (model.Project, error) {
	s.mu.RLock()
	for _, p := range s.state.Projects {
		if p.MemberID == memberID && p.Kind == model.ProjectChats {
			found := *p
			s.mu.RUnlock()
			return found, nil
		}
	}
	s.mu.RUnlock()

	s.mu.Lock()
	defer s.mu.Unlock()
	var earliest *model.Project
	for _, p := range s.state.Projects {
		if p.MemberID != memberID {
			continue
		}
		if p.Kind == model.ProjectChats {
			return *p, nil
		}
		older := earliest == nil || p.CreatedAt < earliest.CreatedAt || (p.CreatedAt == earliest.CreatedAt && p.ID < earliest.ID)
		if earlierDefaultNames[p.Name] && older {
			earliest = p
		}
	}
	if earliest == nil {
		fresh.MemberID = memberID
		fresh.Kind = model.ProjectChats
		return s.createProjectLocked(fresh)
	}
	updated := *earliest
	updated.Kind = model.ProjectChats
	if err := s.runTx(func(tx *sql.Tx) error { return upsertProjectTx(tx, updated) }); err != nil {
		return model.Project{}, err
	}
	*earliest = updated
	s.signalChangedLocked()
	return updated, nil
}

// FolderProject returns the member's folder project for the folder at path, if they have one.
func (s *Store) FolderProject(memberID, path string) (model.Project, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, p := range s.state.Projects {
		if p.MemberID == memberID && p.Kind == model.ProjectFolder && filepath.Clean(p.WorkspacePath) == filepath.Clean(path) {
			return *p, true
		}
	}
	return model.Project{}, false
}

func (s *Store) ListProjects(memberID string) []model.Project {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.Project, 0, len(s.state.Projects))
	for _, p := range s.state.Projects {
		if memberID != "" && p.MemberID != "" && p.MemberID != memberID {
			continue
		}
		out = append(out, *p)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].ID > out[j].ID
	})
	return out
}

func (s *Store) GetProject(id string) (model.Project, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	p, ok := s.state.Projects[id]
	if !ok {
		return model.Project{}, ErrNotFound
	}
	return *p, nil
}

// MarkProject changes what a project records about its folder, such as its GitHub repository, and leaves its time,
// so the project keeps its place in the list.
func (s *Store) MarkProject(id string, mut func(*model.Project)) (model.Project, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	p, ok := s.state.Projects[id]
	if !ok {
		return model.Project{}, ErrNotFound
	}
	updated := *p
	mut(&updated)
	if err := s.runTx(func(tx *sql.Tx) error { return upsertProjectTx(tx, updated) }); err != nil {
		return model.Project{}, err
	}
	*p = updated
	s.signalMemberChangedLocked(updated.MemberID)
	return updated, nil
}

// UpdateProject changes a project's settings, such as its scripts, and stamps its time.
func (s *Store) UpdateProject(id string, mutate func(*model.Project)) (model.Project, error) {
	return s.MarkProject(id, func(p *model.Project) {
		mutate(p)
		p.UpdatedAt = nowISO()
	})
}

func (s *Store) DeleteProject(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Projects[id]; !ok {
		return false
	}
	var threadIDs []string
	for tid, th := range s.state.Threads {
		if th.ProjectID == id {
			threadIDs = append(threadIDs, tid)
		}
	}
	err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM projects WHERE id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM workspace_snapshots WHERE project_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM threads WHERE project_id = ?;", id); err != nil {
			return err
		}
		for _, tid := range threadIDs {
			if _, err := tx.Exec("DELETE FROM messages WHERE thread_id = ?;", tid); err != nil {
				return err
			}
			if _, err := tx.Exec("DELETE FROM thread_group_members WHERE thread_id = ?;", tid); err != nil {
				return err
			}
		}
		if _, err := tx.Exec("DELETE FROM approvals WHERE project_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM artifacts WHERE project_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM schedules WHERE project_id = ?;", id); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		log.Printf("store: delete project %s: %v", id, err)
		return false
	}
	delete(s.state.Projects, id)
	if len(threadIDs) > 0 {
		s.msgWriteSeq++
	}
	for _, tid := range threadIDs {
		delete(s.state.Threads, tid)
		s.forgetMessageCacheLocked(tid)
		s.removeThreadFromGroupMirrorLocked(tid)
		s.bumpThreadRev(tid)
	}
	s.threadGroupGlobalGen.Add(1)
	for aid, ap := range s.state.Approvals {
		if ap.ProjectID == id {
			delete(s.state.Approvals, aid)
			s.unindexApprovalLocked(ap)
		}
	}
	for arid, ar := range s.state.Artifacts {
		if ar.ProjectID == id {
			delete(s.state.Artifacts, arid)
			s.unindexArtifactLocked(ar)
		}
	}
	for sid, sc := range s.state.Schedules {
		if sc.ProjectID == id {
			delete(s.state.Schedules, sid)
		}
	}
	s.subagentGlobalGen.Add(1)
	s.subagentAnyGen.Add(1)
	s.signalChangedLocked()
	return true
}

func (s *Store) DeleteThread(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	existingThread, ok := s.state.Threads[id]
	if !ok {
		return false
	}
	wasSubagent := existingThread.IsSubagent()
	memberID := existingThread.MemberID
	err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM threads WHERE id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM workspace_snapshots WHERE thread_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM messages WHERE thread_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM approvals WHERE thread_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM schedules WHERE thread_id = ?;", id); err != nil {
			return err
		}
		if _, err := tx.Exec("DELETE FROM thread_group_members WHERE thread_id = ?;", id); err != nil {
			return err
		}
		return nil
	})
	if err != nil {
		log.Printf("store: delete thread %s: %v", id, err)
		return false
	}
	delete(s.state.Threads, id)
	s.msgWriteSeq++
	s.forgetMessageCacheLocked(id)
	s.removeThreadFromGroupMirrorLocked(id)
	s.bumpThreadRev(id)
	if !wasSubagent {
		s.threadGroupGlobalGen.Add(1)
	}
	if byThread := s.approvalsByThread[id]; byThread != nil {
		for aid := range byThread {
			delete(s.state.Approvals, aid)
		}
		delete(s.approvalsByThread, id)
	}
	for sid, sc := range s.state.Schedules {
		if sc.ThreadID == id {
			delete(s.state.Schedules, sid)
		}
	}
	if wasSubagent {
		s.bumpSubagentGen(memberID)
	} else {
		s.signalChangedLocked()
	}
	return true
}

func (s *Store) HasThreadWideApproval(threadID, actionKind string) bool {
	if !model.AllowsThreadWideApproval(actionKind) {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ap := range s.approvalsByThread[threadID] {
		if ap.Status == model.ApprovalAllowThread && ap.ActionKind == actionKind {
			return true
		}
	}
	return false
}

// ThreadWideApprovalFor returns the member's earlier "allow for this thread" decision for exactly this action kind.
// Plugin actions use it so that allowing every tool in a thread does not also allow them.
func (s *Store) ThreadWideApprovalFor(threadID, actionKind string) (model.Approval, bool) {
	if !model.AllowsThreadWideApproval(actionKind) {
		return model.Approval{}, false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ap := range s.approvalsByThread[threadID] {
		if ap.Status == model.ApprovalAllowThread && ap.ActionKind == actionKind {
			return *ap, true
		}
	}
	return model.Approval{}, false
}

// NewThreadID is the id CreateThread gives a thread without one, for a caller that needs the id first.
func NewThreadID() string {
	return nextID("cth")
}

func (s *Store) CreateThread(t model.Thread) (model.Thread, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Projects[t.ProjectID]; !ok {
		return model.Thread{}, fmt.Errorf("%w: project %s", ErrNotFound, t.ProjectID)
	}
	if t.ID == "" {
		t.ID = NewThreadID()
	}
	if strings.TrimSpace(t.Title) == "" {
		t.Title = i18n.Pick(i18n.DefaultLang, "새 스레드", "New Thread")
	}
	if t.Model == "" {
		t.Model = "agy/gemini-4-neon-medium"
	}
	if t.Provider == "" {
		t.Provider = model.ProviderAgy
	}
	t.ExecutionTarget = t.ExecutionTarget.Normalized()
	t.AccessMode = t.AccessMode.Normalized()
	if t.ReasoningEffort == "" {
		t.ReasoningEffort = model.EffortMedium
	}
	if t.Status == "" {
		t.Status = model.ThreadIdle
	}
	if t.SneakyProfile == "" && t.MemberID != "" {
		t.SneakyProfile = "morph-member-" + strings.ToLower(t.MemberID)
	}
	now := nowISO()
	if t.CreatedAt == "" {
		t.CreatedAt = now
	}
	t.UpdatedAt = now
	if err := s.upsertThreadDirect(t); err != nil {
		return model.Thread{}, err
	}
	cp := t
	s.state.Threads[t.ID] = &cp
	s.msgMeta[t.ID] = msgMetaEntry{}
	s.bumpThreadRev(t.ID)
	if t.IsSubagent() {
		s.bumpSubagentGen(t.MemberID)
	} else {
		s.signalMemberChangedLocked(t.MemberID)
	}
	return t, nil
}

// UpdateThread changes a thread as part of its work, such as a turn starting or ending, and stamps the time,
// which moves the thread to the top of the list.
func (s *Store) UpdateThread(id string, mut func(*model.Thread)) (model.Thread, error) {
	return s.MarkThread(id, func(t *model.Thread) {
		mut(t)
		t.UpdatedAt = nowISO()
	})
}

// MarkThread changes how the list shows a thread, such as its name, read state or archive, and leaves the time
// of its last work, so the thread keeps its place in the list.
func (s *Store) MarkThread(id string, mut func(*model.Thread)) (model.Thread, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.state.Threads[id]
	if !ok {
		return model.Thread{}, ErrNotFound
	}
	wasSubagent := t.IsSubagent()
	updated := *t
	mut(&updated)
	updated.ExecutionTarget = updated.ExecutionTarget.Normalized()
	updated.AccessMode = updated.AccessMode.Normalized()
	if err := s.upsertThreadDirect(updated); err != nil {
		return model.Thread{}, err
	}
	*t = updated
	s.bumpThreadRev(id)
	if wasSubagent && updated.IsSubagent() {
		s.bumpSubagentGen(updated.MemberID)
	} else {
		s.signalMemberChangedLocked(updated.MemberID)
	}
	return updated, nil
}

// MarkThreadQuiet updates thread fields in memory (and optionally flushes to SQLite when persist is true)
// without bumping memberGen, anyGen, threadRevs, or waking workspace change streams.
func (s *Store) MarkThreadQuiet(id string, persist bool, mut func(*model.Thread)) (model.Thread, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.state.Threads[id]
	if !ok {
		return model.Thread{}, ErrNotFound
	}
	updated := *t
	mut(&updated)
	updated.ExecutionTarget = updated.ExecutionTarget.Normalized()
	updated.AccessMode = updated.AccessMode.Normalized()
	if persist {
		if err := s.upsertThreadDirect(updated); err != nil {
			return model.Thread{}, err
		}
	}
	*t = updated
	return updated, nil
}

// interruptedNoteForLang returns the reply a thread gets when its turn was running as the daemon stopped and does not resume.
func interruptedNoteForLang(lang i18n.Lang) string {
	return i18n.Pick(lang,
		"서버가 다시 시작되어 이 작업이 중단되었습니다. 다시 요청해 주세요.",
		"This task was interrupted because the server restarted. Please try again.",
	)
}

// ResetInterruptedThreads marks threads whose turn was running when the daemon stopped as failed, with a
// note in the thread. A local action waiting on approval runs no turn and stays as it is. It returns how many
// threads it reset.
func (s *Store) ResetInterruptedThreads() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	var ids []string
	for id, t := range s.state.Threads {
		if t.Status == model.ThreadRunning {
			ids = append(ids, id)
		}
	}
	if len(ids) == 0 {
		return 0
	}
	if err := s.failInterruptedLocked(i18n.DefaultLang, ids...); err != nil {
		log.Printf("store: reset interrupted threads: %v", err)
		return 0
	}
	return len(ids)
}

// FailInterruptedThread marks one thread whose turn was running when the daemon stopped as failed, with a note in
// the thread, for a turn that does not resume.
func (s *Store) FailInterruptedThread(id string) (model.Thread, error) {
	return s.FailInterruptedThreadCtx(context.Background(), id)
}

// FailInterruptedThreadCtx marks one thread whose turn was running when the daemon stopped as failed,
// localized using the language attached to ctx.
func (s *Store) FailInterruptedThreadCtx(ctx context.Context, id string) (model.Thread, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Threads[id]; !ok {
		return model.Thread{}, ErrNotFound
	}
	if err := s.failInterruptedLocked(i18n.FromContext(ctx), id); err != nil {
		return model.Thread{}, err
	}
	return *s.state.Threads[id], nil
}

// failInterruptedLocked fails the threads ids, which exist, with a localized interrupted note in one transaction. s.mu is held.
func (s *Store) failInterruptedLocked(lang i18n.Lang, ids ...string) error {
	type resetItem struct {
		thread model.Thread
		msg    model.Message
		seq    int
	}
	items := make([]resetItem, 0, len(ids))
	now := nowISO()
	note := interruptedNoteForLang(lang)
	for _, id := range ids {
		updated := *s.state.Threads[id]
		var pausedBlocks []model.TurnBlock
		if updated.PausedTurn != nil && len(updated.PausedTurn.Blocks) > 0 {
			pausedBlocks = append([]model.TurnBlock(nil), updated.PausedTurn.Blocks...)
		}
		updated.Status = model.ThreadError
		updated.ResumeCount = 0
		updated.PausedTurn = nil
		updated.UnreadCount++
		updated.UpdatedAt = now
		// A snoozed thread that fails comes back, so the failure is not left hidden until the wake time.
		updated.WakeSnoozeForAttention(now)
		msg := model.Message{
			ID:        nextID("cmsg"),
			ThreadID:  id,
			Role:      "assistant",
			Content:   note,
			Blocks:    pausedBlocks,
			CreatedAt: now,
		}
		existing := s.loadThreadMessagesLocked(id)
		items = append(items, resetItem{thread: updated, msg: msg, seq: len(existing)})
	}
	err := s.runTx(func(tx *sql.Tx) error {
		for _, it := range items {
			if err := upsertThreadTx(tx, it.thread); err != nil {
				return err
			}
			if err := appendMessageTx(tx, it.msg, it.seq); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	s.msgWriteSeq++
	hasSubagent := false
	for _, it := range items {
		cp := it.thread
		if cp.IsSubagent() {
			hasSubagent = true
		}
		s.state.Threads[it.thread.ID] = &cp
		existing := s.loadThreadMessagesLocked(it.thread.ID)
		next := append(existing[:len(existing):len(existing)], it.msg)
		s.putMessageCacheLocked(it.thread.ID, next)
		s.bumpThreadRev(it.thread.ID)
	}
	if hasSubagent {
		s.subagentGlobalGen.Add(1)
		s.subagentAnyGen.Add(1)
	}
	s.signalChangedLocked()
	return nil
}

func (s *Store) GetThread(id string) (model.Thread, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	t, ok := s.state.Threads[id]
	if !ok {
		return model.Thread{}, ErrNotFound
	}
	return *t, nil
}

func (s *Store) ListThreads(memberID, projectID string) []model.Thread {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.Thread, 0, len(s.state.Threads))
	for _, t := range s.state.Threads {
		if memberID != "" && t.MemberID != "" && t.MemberID != memberID {
			continue
		}
		if projectID != "" && t.ProjectID != projectID {
			continue
		}
		out = append(out, *t)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].ID > out[j].ID
	})
	return out
}

func (s *Store) AppendMessage(m model.Message) (model.Message, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.state.Threads[m.ThreadID]
	if !ok {
		// The thread was deleted, for example while its turn was still finishing.
		return model.Message{}, fmt.Errorf("%w: thread %s", ErrNotFound, m.ThreadID)
	}
	if m.ID == "" {
		m.ID = nextID("cmsg")
	}
	if m.CreatedAt == "" {
		m.CreatedAt = nowISO()
	}
	updatedThread := *t
	updatedThread.UpdatedAt = m.CreatedAt
	existing := s.loadThreadMessagesLocked(m.ThreadID)
	seq := len(existing)
	if err := s.appendMessageAndTouchThread(m, seq, updatedThread); err != nil {
		return model.Message{}, err
	}
	s.msgWriteSeq++
	next := append(existing[:len(existing):len(existing)], m)
	s.putMessageCacheLocked(m.ThreadID, next)
	*t = updatedThread
	s.bumpThreadRev(m.ThreadID)
	if updatedThread.IsSubagent() {
		s.bumpSubagentGen(updatedThread.MemberID)
	} else {
		s.signalMemberChangedLocked(updatedThread.MemberID)
	}
	return m, nil
}

func (s *Store) ListMessages(threadID string) []model.Message {
	return s.getMessagesSnapshot(threadID)
}

// ListMessagesPaginated returns a page of a thread's messages in order, with whether older ones remain, how many
// the thread has, and whether a non-empty beforeID cursor was not found (e.g. after rewind/truncation).
// limit <= 0 returns them all. Otherwise it returns the limit messages just before beforeID, or the latest limit
// messages when beforeID is empty, and an empty slice with cursorInvalidated=true when beforeID is not in the thread.
func (s *Store) ListMessagesPaginated(threadID, beforeID string, limit int) ([]model.Message, bool, int, bool) {
	var (
		out               []model.Message
		hasMore           bool
		total             int
		cursorInvalidated bool
	)
	s.withThreadMessages(threadID, func(src []model.Message) {
		total = len(src)
		end := total
		if beforeID != "" {
			end = -1
			for i := total - 1; i >= 0; i-- {
				if src[i].ID == beforeID {
					end = i
					break
				}
			}
			if end < 0 {
				out = []model.Message{}
				cursorInvalidated = true
				return
			}
		}
		start := 0
		if limit > 0 && end-limit > 0 {
			start = end - limit
		}
		out = make([]model.Message, end-start)
		copy(out, src[start:end])
		hasMore = start > 0
	})
	return out, hasMore, total, cursorInvalidated
}

// ListMessagesAfter returns only the messages strictly after afterID in order.
// When afterID is found, found is true and msgs is a non-nil slice (possibly empty when up to date).
// When afterID is not found (e.g. after rewind/truncation), found is false and msgs is nil.
func (s *Store) ListMessagesAfter(threadID, afterID string) ([]model.Message, int, bool) {
	if afterID == "" {
		return nil, 0, false
	}
	var (
		out   []model.Message
		total int
		found bool
	)
	s.withThreadMessages(threadID, func(src []model.Message) {
		total = len(src)
		for i := total - 1; i >= 0; i-- {
			if src[i].ID == afterID {
				found = true
				start := i + 1
				out = make([]model.Message, total-start)
				copy(out, src[start:])
				return
			}
		}
	})
	return out, total, found
}

func (s *Store) GetMessage(threadID, messageID string) (model.Message, error) {
	var found model.Message
	var ok bool
	s.withThreadMessages(threadID, func(src []model.Message) {
		for _, m := range src {
			if m.ID == messageID {
				found = m
				ok = true
				return
			}
		}
	})
	if ok {
		return found, nil
	}
	return model.Message{}, ErrNotFound
}

// UpdateMessage mutates an existing message in place and persists the updated payload to SQLite.
func (s *Store) UpdateMessage(threadID, messageID string, mutate func(*model.Message)) (model.Message, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.state.Threads[threadID]
	if !ok {
		return model.Message{}, fmt.Errorf("%w: thread %s", ErrNotFound, threadID)
	}
	existing := s.loadThreadMessagesLocked(threadID)
	idx := -1
	for i := range existing {
		if existing[i].ID == messageID {
			idx = i
			break
		}
	}
	if idx < 0 {
		return model.Message{}, ErrNotFound
	}
	updated := existing[idx]
	if mutate != nil {
		mutate(&updated)
	}
	updatedThread := *t
	updatedThread.MessageRevision++
	if err := s.runTx(func(tx *sql.Tx) error {
		if err := updateMessagePayloadTx(tx, updated); err != nil {
			return err
		}
		return upsertThreadTx(tx, updatedThread)
	}); err != nil {
		return model.Message{}, err
	}
	next := make([]model.Message, len(existing))
	copy(next, existing)
	next[idx] = updated
	s.msgWriteSeq++
	s.putMessageCacheLocked(threadID, next)
	*t = updatedThread
	s.bumpThreadRev(threadID)
	if updatedThread.IsSubagent() {
		s.bumpSubagentGen(updatedThread.MemberID)
	} else {
		s.signalMemberChangedLocked(t.MemberID)
	}
	return updated, nil
}

// TruncateMessages removes a message and every message after it, for a request edited and sent again, and
// returns what it removed.
func (s *Store) TruncateMessages(threadID, messageID string) ([]model.Message, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	msgs := s.loadThreadMessagesLocked(threadID)
	for i, m := range msgs {
		if m.ID != messageID {
			continue
		}
		kept := msgs[:i:i]
		removed := append([]model.Message(nil), msgs[i:]...)
		t, hasThread := s.state.Threads[threadID]
		var updatedThread model.Thread
		if hasThread {
			updatedThread = *t
			updatedThread.MessageRevision++
		}
		if err := s.runTx(func(tx *sql.Tx) error {
			if err := replaceMessagesTx(tx, threadID, kept); err != nil {
				return err
			}
			if hasThread {
				return upsertThreadTx(tx, updatedThread)
			}
			return nil
		}); err != nil {
			return nil, err
		}
		if hasThread {
			*t = updatedThread
		}
		s.msgWriteSeq++
		s.putMessageCacheLocked(threadID, kept)
		s.bumpThreadRev(threadID)
		s.signalChangedLocked()
		return removed, nil
	}
	return nil, ErrNotFound
}

// PromoteSideChat turns side chat id into a thread of its own in one step: mut changes the thread, and history, the
// parent's conversation the side chat started from, goes in front of its messages under new ids. It returns the
// thread and all its messages.
func (s *Store) PromoteSideChat(id string, history []model.Message, mut func(*model.Thread)) (model.Thread, []model.Message, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t, ok := s.state.Threads[id]
	if !ok {
		return model.Thread{}, nil, fmt.Errorf("%w: thread %s", ErrNotFound, id)
	}
	updated := *t
	mut(&updated)
	updated.UpdatedAt = nowISO()
	existing := s.loadThreadMessagesLocked(id)
	all := make([]model.Message, 0, len(history)+len(existing))
	for _, m := range history {
		m.ID = nextID("cmsg")
		m.ThreadID = id
		all = append(all, m)
	}
	all = append(all, existing...)
	err := s.runTx(func(tx *sql.Tx) error {
		if err := upsertThreadTx(tx, updated); err != nil {
			return err
		}
		return replaceMessagesTx(tx, id, all)
	})
	if err != nil {
		return model.Thread{}, nil, err
	}
	*t = updated
	s.msgWriteSeq++
	s.putMessageCacheLocked(id, all)
	s.bumpThreadRev(id)
	s.signalMemberChangedLocked(updated.MemberID)
	return updated, append([]model.Message(nil), all...), nil
}

func (s *Store) CreateApproval(a model.Approval) (model.Approval, error) {
	created, _, err := s.CreateApprovalOnce(a, "")
	return created, err
}

// CreateApprovalOnce atomically reserves a broker-derived request ID. Existing cards are immutable on retry.
func (s *Store) CreateApprovalOnce(a model.Approval, requestID string) (model.Approval, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if requestID != "" {
		if prior := s.state.Approvals[requestID]; prior != nil {
			return *prior, true, nil
		}
		a.ID = requestID
	}
	if a.ID == "" {
		a.ID = nextID("capr")
	}
	a.AllowThreadAllowed = model.AllowsThreadWideApproval(a.ActionKind)
	if a.Status == "" {
		a.Status = model.ApprovalPending
	}
	if a.CreatedAt == "" {
		a.CreatedAt = nowISO()
	}
	var updatedThread *model.Thread
	if t, ok := s.state.Threads[a.ThreadID]; ok && a.Status == model.ApprovalPending {
		cp := *t
		cp.Status = model.ThreadAwaitingApproval
		cp.UpdatedAt = a.CreatedAt
		updatedThread = &cp
	}
	err := s.runTx(func(tx *sql.Tx) error {
		if err := upsertApprovalTx(tx, a); err != nil {
			return err
		}
		if updatedThread != nil {
			return upsertThreadTx(tx, *updatedThread)
		}
		return nil
	})
	if err != nil {
		return model.Approval{}, false, err
	}
	if prev, exists := s.state.Approvals[a.ID]; exists {
		s.unindexApprovalLocked(prev)
	}
	cp := a
	s.state.Approvals[a.ID] = &cp
	s.indexApprovalLocked(&cp)
	if updatedThread != nil {
		s.state.Threads[a.ThreadID] = updatedThread
	}
	s.bumpThreadRev(a.ThreadID)
	s.signalMemberChangedLocked(a.MemberID)
	return a, false, nil
}

// DecideApprovalOptions controls optional behavior when recording an approval decision.
type DecideApprovalOptions struct {
	Reason      string
	KeepRunning bool
}

func (s *Store) DecideApproval(id string, decision model.ApprovalDecision, decidedBy string) (model.Approval, error) {
	return s.DecideApprovalWithOptions(id, decision, decidedBy, DecideApprovalOptions{})
}

func (s *Store) DecideApprovalWithOptions(id string, decision model.ApprovalDecision, decidedBy string, opts DecideApprovalOptions) (model.Approval, error) {
	updated, _, err := s.decideApproval(id, decision, decidedBy, opts, false)
	return updated, err
}

// DecidePendingApprovalWithOptions atomically decides id only when it is still pending. When the approval was
// already decided earlier, it returns the stored approval unchanged with decided=false so retries or multi-device
// clicks never overwrite a decision or trigger duplicate follow-up work.
func (s *Store) DecidePendingApprovalWithOptions(id string, decision model.ApprovalDecision, decidedBy string, opts DecideApprovalOptions) (model.Approval, bool, error) {
	return s.decideApproval(id, decision, decidedBy, opts, true)
}

func (s *Store) decideApproval(id string, decision model.ApprovalDecision, decidedBy string, opts DecideApprovalOptions, onlyIfPending bool) (model.Approval, bool, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	a, ok := s.state.Approvals[id]
	if !ok {
		return model.Approval{}, false, ErrNotFound
	}
	if onlyIfPending && a.Status != model.ApprovalPending {
		return *a, false, nil
	}
	if decision == model.ApprovalAllowThread && !model.AllowsThreadWideApproval(a.ActionKind) {
		return model.Approval{}, false, fmt.Errorf("%w: %s", ErrThreadApprovalBlock, a.ActionKind)
	}
	if decision == model.ApprovalAllowPrefix && !model.AllowsPrefixApproval(a.ActionKind) {
		return model.Approval{}, false, fmt.Errorf("%w: %s", ErrPrefixApprovalBlock, a.ActionKind)
	}
	updatedApproval := *a
	updatedApproval.Status = decision
	updatedApproval.DecidedBy = decidedBy
	updatedApproval.DecidedAt = nowISO()
	if reason := strings.TrimSpace(opts.Reason); reason != "" {
		updatedApproval.DecisionReason = reason
	}

	hasOtherPending := false
	for otherID, other := range s.approvalsByThread[a.ThreadID] {
		if otherID != id && other.Status == model.ApprovalPending {
			hasOtherPending = true
			break
		}
	}

	var updatedThread *model.Thread
	if t, exists := s.state.Threads[a.ThreadID]; exists && t.Status == model.ThreadAwaitingApproval && !hasOtherPending {
		cp := *t
		if opts.KeepRunning {
			cp.Status = model.ThreadRunning
		} else {
			cp.Status = model.ThreadIdle
		}
		cp.UpdatedAt = updatedApproval.DecidedAt
		updatedThread = &cp
	}

	origMsgs := s.loadThreadMessagesLocked(a.ThreadID)
	nextMsgs := make([]model.Message, len(origMsgs))
	var changedMsgs []model.Message
	for mi := range origMsgs {
		m := origMsgs[mi]
		msgChanged := false
		if len(m.Blocks) > 0 {
			blocks := make([]model.TurnBlock, len(m.Blocks))
			copy(blocks, m.Blocks)
			for bi := range blocks {
				if blocks[bi].ApprovalID == id {
					blocks[bi].Status = string(decision)
					msgChanged = true
				}
			}
			m.Blocks = blocks
		}
		if msgChanged {
			changedMsgs = append(changedMsgs, m)
		}
		nextMsgs[mi] = m
	}

	err := s.runTx(func(tx *sql.Tx) error {
		if err := upsertApprovalTx(tx, updatedApproval); err != nil {
			return err
		}
		if updatedThread != nil {
			if err := upsertThreadTx(tx, *updatedThread); err != nil {
				return err
			}
		}
		for _, cm := range changedMsgs {
			if err := updateMessagePayloadTx(tx, cm); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return model.Approval{}, false, err
	}

	*a = updatedApproval
	if updatedThread != nil {
		s.state.Threads[a.ThreadID] = updatedThread
	}
	if len(changedMsgs) > 0 {
		s.msgWriteSeq++
		s.putMessageCacheLocked(a.ThreadID, nextMsgs)
	}
	s.bumpThreadRev(a.ThreadID)
	s.signalMemberChangedLocked(updatedApproval.MemberID)
	return updatedApproval, true, nil
}

func (s *Store) GetApproval(id string) (model.Approval, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	a, ok := s.state.Approvals[id]
	if !ok {
		return model.Approval{}, ErrNotFound
	}
	return *a, nil
}

func (s *Store) ListApprovals(memberID string, pendingOnly bool) []model.Approval {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.Approval, 0, len(s.state.Approvals))
	for _, a := range s.state.Approvals {
		if memberID != "" && a.MemberID != "" && a.MemberID != memberID {
			continue
		}
		if pendingOnly && a.Status != model.ApprovalPending {
			continue
		}
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
	return out
}

// ListApprovalsByThread returns all approvals for threadID sorted newest first in O(approvals in thread).
func (s *Store) ListApprovalsByThread(threadID string) []model.Approval {
	s.mu.RLock()
	defer s.mu.RUnlock()
	byThread := s.approvalsByThread[threadID]
	if len(byThread) == 0 {
		return []model.Approval{}
	}
	out := make([]model.Approval, 0, len(byThread))
	for _, a := range byThread {
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
	return out
}

func (s *Store) SaveArtifact(art model.Artifact) (model.Artifact, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if art.ID == "" {
		art.ID = nextID("cart")
	}
	if art.CreatedAt == "" {
		art.CreatedAt = nowISO()
	}
	if err := s.runTx(func(tx *sql.Tx) error { return upsertArtifactTx(tx, art) }); err != nil {
		return model.Artifact{}, err
	}
	if prev, exists := s.state.Artifacts[art.ID]; exists {
		s.unindexArtifactLocked(prev)
	}
	cp := art
	s.state.Artifacts[art.ID] = &cp
	s.indexArtifactLocked(&cp)
	if art.ThreadID != "" {
		s.bumpThreadRev(art.ThreadID)
	}
	s.signalChangedLocked()
	return art, nil
}

func (s *Store) ListArtifacts(projectID, threadID string) []model.Artifact {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if threadID != "" {
		byThread := s.artifactsByThread[threadID]
		if len(byThread) == 0 {
			return []model.Artifact{}
		}
		out := make([]model.Artifact, 0, len(byThread))
		for _, a := range byThread {
			if projectID != "" && a.ProjectID != projectID {
				continue
			}
			out = append(out, *a)
		}
		sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
		return out
	}
	out := make([]model.Artifact, 0, len(s.state.Artifacts))
	for _, a := range s.state.Artifacts {
		if projectID != "" && a.ProjectID != projectID {
			continue
		}
		out = append(out, *a)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].CreatedAt > out[j].CreatedAt })
	return out
}

func (s *Store) GetArtifact(id string) (model.Artifact, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	a, ok := s.state.Artifacts[id]
	if !ok {
		return model.Artifact{}, ErrNotFound
	}
	return *a, nil
}

func DefaultPlugins() []model.PluginConnection {
	return DefaultPluginsForLang(i18n.DefaultLang)
}

func DefaultPluginsForLang(_ i18n.Lang) []model.PluginConnection {
	return []model.PluginConnection{}
}

func (s *Store) ListPlugins(memberID string) []model.PluginConnection {
	return s.ListPluginsForLang(memberID, i18n.DefaultLang)
}

func (s *Store) ListPluginsForLang(memberID string, lang i18n.Lang) []model.PluginConnection {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if existing, ok := s.state.Plugins[memberID]; ok && len(existing) > 0 {
		out := make([]model.PluginConnection, len(existing))
		copy(out, existing)
		return out
	}
	return DefaultPluginsForLang(lang)
}

func (s *Store) UpsertPlugin(memberID string, conn model.PluginConnection) []model.PluginConnection {
	s.mu.Lock()
	defer s.mu.Unlock()
	existing := s.state.Plugins[memberID]
	var list []model.PluginConnection
	if len(existing) == 0 {
		list = DefaultPlugins()
	} else {
		list = make([]model.PluginConnection, len(existing))
		copy(list, existing)
	}
	conn.UpdatedAt = nowISO()
	replaced := false
	for i := range list {
		if list[i].Provider == conn.Provider {
			list[i] = conn
			replaced = true
			break
		}
	}
	if !replaced {
		list = append(list, conn)
	}
	if err := s.runTx(func(tx *sql.Tx) error { return upsertPluginsTx(tx, memberID, list) }); err != nil {
		log.Printf("store: upsert plugin for %s: %v", memberID, err)
		return existing
	}
	s.state.Plugins[memberID] = list
	s.signalChangedLocked()
	out := make([]model.PluginConnection, len(list))
	copy(out, list)
	return out
}
