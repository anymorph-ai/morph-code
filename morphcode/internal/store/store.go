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
	Projects  map[string]*model.Project           `json:"projects"`
	Threads   map[string]*model.Thread            `json:"threads"`
	Messages  map[string][]model.Message          `json:"messages,omitempty"`
	Approvals map[string]*model.Approval          `json:"approvals"`
	Artifacts map[string]*model.Artifact          `json:"artifacts"`
	Plugins   map[string][]model.PluginConnection `json:"plugins"` // memberId -> plugins
	Schedules map[string]*model.Schedule          `json:"schedules"`
}

const defaultMaxCachedMessageThreads = 24

// Store persists Morph Code workspaces, threads, messages, approvals, artifacts, plugins, and schedules
// in a crash-safe SQLite WAL database while keeping an in-memory read mirror for metadata and a bounded
// lazy-loaded LRU cache for thread messages.
type Store struct {
	mu                      sync.RWMutex
	filePath                string
	dbPath                  string
	db                      *sql.DB
	stmts                   *preparedStmts
	state                   persistedState
	messages                map[string][]model.Message
	messageOrder            []string
	maxCachedMessageThreads int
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
			Projects:  make(map[string]*model.Project),
			Threads:   make(map[string]*model.Thread),
			Approvals: make(map[string]*model.Approval),
			Artifacts: make(map[string]*model.Artifact),
			Plugins:   make(map[string][]model.PluginConnection),
			Schedules: make(map[string]*model.Schedule),
		},
		messages:                make(map[string][]model.Message),
		maxCachedMessageThreads: defaultMaxCachedMessageThreads,
		changed:                 make(chan struct{}),
		memberChanged:           make(map[string]chan struct{}),
	}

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
	return s, nil
}

// Close flushes and closes the underlying SQLite connection.
func (s *Store) Close() error {
	s.mu.Lock()
	defer s.mu.Unlock()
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

// CachedMessageThreadCount reports how many threads currently have messages resident in the in-memory LRU cache.
func (s *Store) CachedMessageThreadCount() int {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return len(s.messages)
}

func (s *Store) touchMessageCacheLocked(threadID string) {
	for i, id := range s.messageOrder {
		if id == threadID {
			if i != len(s.messageOrder)-1 {
				s.messageOrder = append(append(s.messageOrder[:i], s.messageOrder[i+1:]...), threadID)
			}
			return
		}
	}
	s.messageOrder = append(s.messageOrder, threadID)
	limit := s.maxCachedMessageThreads
	if limit <= 0 {
		limit = defaultMaxCachedMessageThreads
	}
	for len(s.messages) > limit && len(s.messageOrder) > 1 {
		evict := s.messageOrder[0]
		s.messageOrder = s.messageOrder[1:]
		if evict != threadID {
			delete(s.messages, evict)
		}
	}
}

func (s *Store) forgetMessageCacheLocked(threadID string) {
	delete(s.messages, threadID)
	for i, id := range s.messageOrder {
		if id == threadID {
			s.messageOrder = append(s.messageOrder[:i], s.messageOrder[i+1:]...)
			break
		}
	}
}

// loadThreadMessagesLocked returns the thread's messages, lazily loading from SQLite into the bounded LRU cache on miss.
// Caller must hold s.mu.Lock().
func (s *Store) loadThreadMessagesLocked(threadID string) []model.Message {
	if msgs, ok := s.messages[threadID]; ok {
		s.touchMessageCacheLocked(threadID)
		return msgs
	}
	loaded, err := s.queryMessagesLocked(threadID)
	if err != nil {
		log.Printf("store: load messages for thread %s: %v", threadID, err)
		return nil
	}
	if loaded == nil {
		loaded = []model.Message{}
	}
	s.messages[threadID] = loaded
	s.touchMessageCacheLocked(threadID)
	return loaded
}

func (s *Store) getMessagesSnapshot(threadID string) []model.Message {
	s.mu.RLock()
	if msgs, ok := s.messages[threadID]; ok {
		out := make([]model.Message, len(msgs))
		copy(out, msgs)
		s.mu.RUnlock()
		return out
	}
	s.mu.RUnlock()

	s.mu.Lock()
	defer s.mu.Unlock()
	msgs := s.loadThreadMessagesLocked(threadID)
	out := make([]model.Message, len(msgs))
	copy(out, msgs)
	return out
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
	close(s.changed)
	s.changed = make(chan struct{})
	for m, ch := range s.memberChanged {
		close(ch)
		s.memberChanged[m] = make(chan struct{})
	}
}

func (s *Store) signalMemberChangedLocked(memberID string) {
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
		p.DefaultModel = "claude/claude-sonnet-5-5"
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
		if _, err := tx.Exec("DELETE FROM threads WHERE project_id = ?;", id); err != nil {
			return err
		}
		for _, tid := range threadIDs {
			if _, err := tx.Exec("DELETE FROM messages WHERE thread_id = ?;", tid); err != nil {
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
	for _, tid := range threadIDs {
		delete(s.state.Threads, tid)
		s.forgetMessageCacheLocked(tid)
	}
	for aid, ap := range s.state.Approvals {
		if ap.ProjectID == id {
			delete(s.state.Approvals, aid)
		}
	}
	for arid, ar := range s.state.Artifacts {
		if ar.ProjectID == id {
			delete(s.state.Artifacts, arid)
		}
	}
	for sid, sc := range s.state.Schedules {
		if sc.ProjectID == id {
			delete(s.state.Schedules, sid)
		}
	}
	s.signalChangedLocked()
	return true
}

func (s *Store) DeleteThread(id string) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Threads[id]; !ok {
		return false
	}
	err := s.runTx(func(tx *sql.Tx) error {
		if _, err := tx.Exec("DELETE FROM threads WHERE id = ?;", id); err != nil {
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
		return nil
	})
	if err != nil {
		log.Printf("store: delete thread %s: %v", id, err)
		return false
	}
	delete(s.state.Threads, id)
	s.forgetMessageCacheLocked(id)
	for aid, ap := range s.state.Approvals {
		if ap.ThreadID == id {
			delete(s.state.Approvals, aid)
		}
	}
	for sid, sc := range s.state.Schedules {
		if sc.ThreadID == id {
			delete(s.state.Schedules, sid)
		}
	}
	s.signalChangedLocked()
	return true
}

func (s *Store) HasThreadWideApproval(threadID, actionKind string) bool {
	if !model.AllowsThreadWideApproval(actionKind) {
		return false
	}
	s.mu.RLock()
	defer s.mu.RUnlock()
	for _, ap := range s.state.Approvals {
		if ap.ThreadID == threadID && ap.Status == model.ApprovalAllowThread && ap.ActionKind == actionKind {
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
	for _, ap := range s.state.Approvals {
		if ap.ThreadID == threadID && ap.Status == model.ApprovalAllowThread && ap.ActionKind == actionKind {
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
		t.Title = "새 작업"
	}
	if t.Model == "" {
		t.Model = "claude/claude-sonnet-5-5"
	}
	if t.Provider == "" {
		t.Provider = model.ProviderClaude
	}
	t.ExecutionTarget = t.ExecutionTarget.Normalized()
	if t.AccessMode == "" {
		t.AccessMode = model.AccessDefaultPermissions
	}
	if t.ReasoningEffort == "" {
		t.ReasoningEffort = model.EffortMedium
	}
	if t.Status == "" {
		t.Status = model.ThreadIdle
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
	s.signalMemberChangedLocked(t.MemberID)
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
	updated := *t
	mut(&updated)
	if err := s.upsertThreadDirect(updated); err != nil {
		return model.Thread{}, err
	}
	*t = updated
	s.signalMemberChangedLocked(updated.MemberID)
	return updated, nil
}

// interruptedNote is the reply a thread gets when its turn was running as the daemon stopped and does not resume.
const (
	interruptedNoteKO = "서버가 다시 시작되어 이 작업이 중단되었습니다. 다시 요청해 주세요."
	interruptedNoteEN = "This task was interrupted because the server restarted. Please try again."
)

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
	if err := s.failInterruptedWithNoteLocked(interruptedNoteKO, ids...); err != nil {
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

// FailInterruptedThreadCtx marks one thread whose turn was running when the daemon stopped as failed, using the
// language stored in ctx for the interruption notice.
func (s *Store) FailInterruptedThreadCtx(ctx context.Context, id string) (model.Thread, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if _, ok := s.state.Threads[id]; !ok {
		return model.Thread{}, ErrNotFound
	}
	note := i18n.T(ctx, interruptedNoteKO, interruptedNoteEN)
	if err := s.failInterruptedWithNoteLocked(note, id); err != nil {
		return model.Thread{}, err
	}
	return *s.state.Threads[id], nil
}

// failInterruptedWithNoteLocked fails the threads ids, which exist, with note in one transaction. s.mu is held.
func (s *Store) failInterruptedWithNoteLocked(note string, ids ...string) error {
	type resetItem struct {
		thread model.Thread
		msg    model.Message
		seq    int
	}
	items := make([]resetItem, 0, len(ids))
	now := nowISO()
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
	for _, it := range items {
		cp := it.thread
		s.state.Threads[it.thread.ID] = &cp
		s.messages[it.thread.ID] = append(s.loadThreadMessagesLocked(it.thread.ID), it.msg)
		s.touchMessageCacheLocked(it.thread.ID)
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
	s.messages[m.ThreadID] = append(existing, m)
	s.touchMessageCacheLocked(m.ThreadID)
	*t = updatedThread
	s.signalMemberChangedLocked(updatedThread.MemberID)
	return m, nil
}

func (s *Store) ListMessages(threadID string) []model.Message {
	return s.getMessagesSnapshot(threadID)
}

// ListMessagesPaginated returns a page of a thread's messages in order, with whether older ones remain and how many
// the thread has. limit <= 0 returns them all. Otherwise it returns the limit messages just before beforeID, or the
// latest limit messages when beforeID is empty, and nothing when beforeID is not in the thread.
func (s *Store) ListMessagesPaginated(threadID, beforeID string, limit int) ([]model.Message, bool, int) {
	src := s.getMessagesSnapshot(threadID)
	total := len(src)
	end := total
	if beforeID != "" {
		end = -1
		for i, m := range src {
			if m.ID == beforeID {
				end = i
				break
			}
		}
		if end < 0 {
			return []model.Message{}, false, total
		}
	}
	start := 0
	if limit > 0 && end-limit > 0 {
		start = end - limit
	}
	out := make([]model.Message, end-start)
	copy(out, src[start:end])
	return out, start > 0, total
}

func (s *Store) GetMessage(threadID, messageID string) (model.Message, error) {
	for _, m := range s.getMessagesSnapshot(threadID) {
		if m.ID == messageID {
			return m, nil
		}
	}
	return model.Message{}, ErrNotFound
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
		if err := s.runTx(func(tx *sql.Tx) error { return replaceMessagesTx(tx, threadID, kept) }); err != nil {
			return nil, err
		}
		s.messages[threadID] = kept
		s.touchMessageCacheLocked(threadID)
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
	s.messages[id] = all
	s.touchMessageCacheLocked(id)
	s.signalMemberChangedLocked(updated.MemberID)
	return updated, append([]model.Message(nil), all...), nil
}

func (s *Store) CreateApproval(a model.Approval) (model.Approval, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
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
		return model.Approval{}, err
	}
	cp := a
	s.state.Approvals[a.ID] = &cp
	if updatedThread != nil {
		s.state.Threads[a.ThreadID] = updatedThread
	}
	s.signalMemberChangedLocked(a.MemberID)
	return a, nil
}

func (s *Store) DecideApproval(id string, decision model.ApprovalDecision, decidedBy string) (model.Approval, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	a, ok := s.state.Approvals[id]
	if !ok {
		return model.Approval{}, ErrNotFound
	}
	if decision == model.ApprovalAllowThread && !model.AllowsThreadWideApproval(a.ActionKind) {
		return model.Approval{}, fmt.Errorf("%w: %s", ErrThreadApprovalBlock, a.ActionKind)
	}
	updatedApproval := *a
	updatedApproval.Status = decision
	updatedApproval.DecidedBy = decidedBy
	updatedApproval.DecidedAt = nowISO()

	var updatedThread *model.Thread
	if t, exists := s.state.Threads[a.ThreadID]; exists && t.Status == model.ThreadAwaitingApproval {
		cp := *t
		cp.Status = model.ThreadIdle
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
		return model.Approval{}, err
	}

	*a = updatedApproval
	if updatedThread != nil {
		s.state.Threads[a.ThreadID] = updatedThread
	}
	if len(changedMsgs) > 0 {
		s.messages[a.ThreadID] = nextMsgs
		s.touchMessageCacheLocked(a.ThreadID)
	}
	s.signalMemberChangedLocked(updatedApproval.MemberID)
	return updatedApproval, nil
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
	cp := art
	s.state.Artifacts[art.ID] = &cp
	s.signalChangedLocked()
	return art, nil
}

func (s *Store) ListArtifacts(projectID, threadID string) []model.Artifact {
	s.mu.RLock()
	defer s.mu.RUnlock()
	out := make([]model.Artifact, 0, len(s.state.Artifacts))
	for _, a := range s.state.Artifacts {
		if projectID != "" && a.ProjectID != projectID {
			continue
		}
		if threadID != "" && a.ThreadID != threadID {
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
	return []model.PluginConnection{}
}

func (s *Store) ListPlugins(memberID string) []model.PluginConnection {
	s.mu.RLock()
	defer s.mu.RUnlock()
	if existing, ok := s.state.Plugins[memberID]; ok && len(existing) > 0 {
		out := make([]model.PluginConnection, len(existing))
		copy(out, existing)
		return out
	}
	return DefaultPlugins()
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
