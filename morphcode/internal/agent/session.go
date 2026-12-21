package agent

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Session holds the full structured conversation state of one Morph Code thread for the Go harness.
type Session struct {
	ID                         string                `json:"id"`
	ThreadID                   string                `json:"threadId"`
	Messages                   []Message             `json:"messages"`
	Todos                      []TodoItem            `json:"todos,omitempty"`
	CompactionCount            int                   `json:"compactionCount,omitempty"`
	BaseReasoningEffort        model.ReasoningEffort `json:"baseReasoningEffort,omitempty"`
	LastReasoningEffort        model.ReasoningEffort `json:"lastReasoningEffort,omitempty"`
	LastDynamicContext         string                `json:"lastDynamicContext,omitempty"`
	CodexTurnState             string                `json:"codexTurnState,omitempty"`
	CodexTurnStateModel        string                `json:"codexTurnStateModel,omitempty"`
	LastContextTokens          int64                 `json:"lastContextTokens,omitempty"`
	LastContextMsgCount        int                   `json:"lastContextMsgCount,omitempty"`
	LastLLMCallAt              time.Time             `json:"lastLlmCallAt,omitempty"`
	DeliveredInstructionHashes []string              `json:"deliveredInstructionHashes,omitempty"`
	UpdatedAt                  time.Time             `json:"updatedAt"`
	FileTracker                *FileReadTracker      `json:"-"`
}

// MarshalJSON snapshots live delivered nested-instruction hashes from FileTracker into
// DeliveredInstructionHashes so direct JSON marshaling and Clone preserve delivery state.
func (s Session) MarshalJSON() ([]byte, error) {
	type sessionAlias Session
	alias := sessionAlias(s)
	if s.FileTracker != nil {
		alias.DeliveredInstructionHashes = mergeUniqueSortedStrings(s.DeliveredInstructionHashes, s.FileTracker.DeliveredInstructionHashes())
	}
	return json.Marshal(alias)
}

// ResetContextTracking clears cached prompt-state metadata after session history is truncated
// or compacted so the next turn re-anchors runtime context, turn state, and token counts cleanly.
func (s *Session) ResetContextTracking() {
	if s == nil {
		return
	}
	s.LastDynamicContext = ""
	s.CodexTurnState = ""
	s.CodexTurnStateModel = ""
	s.LastContextTokens = 0
	s.LastContextMsgCount = 0
}

// RollbackTrailingMessages drops trailing messages beyond keepCount while preserving prompt-cache
// anchors (LastDynamicContext restored from retained messages and CodexTurnState kept sticky when
// keepCount > 0) so resuming the primary model after a rolled-back turn keeps prefix cache hits.
func (s *Session) RollbackTrailingMessages(keepCount int) bool {
	if s == nil || keepCount < 0 || keepCount >= len(s.Messages) {
		return false
	}
	s.Messages = s.Messages[:keepCount]
	if s.LastContextMsgCount > len(s.Messages) {
		s.LastContextTokens = 0
		s.LastContextMsgCount = 0
	}
	s.LastDynamicContext = lastDynamicContextInMessages(s.Messages)
	if keepCount == 0 {
		s.CodexTurnState = ""
		s.CodexTurnStateModel = ""
	}
	return true
}

// EnsureFileTracker returns the session's in-memory file read/write tracker, initializing it lazily
// and restoring any persisted delivered nested-instruction hashes.
func (s *Session) EnsureFileTracker() *FileReadTracker {
	if s == nil {
		return nil
	}
	if s.FileTracker == nil {
		s.FileTracker = NewFileReadTracker()
		if len(s.DeliveredInstructionHashes) > 0 {
			s.FileTracker.RestoreDeliveredInstructionHashes(s.DeliveredInstructionHashes)
		}
	}
	return s.FileTracker
}

func mergeUniqueSortedStrings(a, b []string) []string {
	if len(a) == 0 && len(b) == 0 {
		return nil
	}
	seen := make(map[string]struct{}, len(a)+len(b))
	out := make([]string, 0, len(a)+len(b))
	for _, list := range [][]string{a, b} {
		for _, item := range list {
			item = strings.TrimSpace(item)
			if item == "" {
				continue
			}
			if _, ok := seen[item]; ok {
				continue
			}
			seen[item] = struct{}{}
			out = append(out, item)
		}
	}
	if len(out) == 0 {
		return nil
	}
	sort.Strings(out)
	return out
}

// Clone returns a deep copy of the session under a new ID and threadID (for native /fork).
func (s *Session) Clone(newID, newThreadID string) *Session {
	raw, _ := json.Marshal(s)
	var cp Session
	_ = json.Unmarshal(raw, &cp)
	cp.ID = newID
	cp.ThreadID = newThreadID
	cp.CodexTurnState = ""
	cp.CodexTurnStateModel = ""
	cp.UpdatedAt = time.Now().UTC()
	return &cp
}

// SessionStore persists Go harness sessions atomically on disk so turns resume across daemon restarts
// and /fork clones provider-agnostic conversation state instantaneously.
// SaveAsync coalesces intermediate step writes off the hot loop; Flush/Load/Save/Delete serialize
// cleanly against any in-flight async write for the same session ID.
type SessionStore struct {
	Dir      string
	mu       sync.Mutex
	dirReady bool

	asyncMu  sync.Mutex
	pending  map[string]*Session
	inFlight map[string]chan struct{}
	draining bool
}

func NewSessionStore(dir string) *SessionStore {
	return &SessionStore{Dir: dir}
}

func cloneSessionForSave(sess *Session) *Session {
	cp := *sess
	cp.FileTracker = nil
	if len(sess.Messages) > 0 {
		cp.Messages = make([]Message, len(sess.Messages))
		copy(cp.Messages, sess.Messages)
	} else {
		cp.Messages = nil
	}
	if len(sess.Todos) > 0 {
		cp.Todos = make([]TodoItem, len(sess.Todos))
		copy(cp.Todos, sess.Todos)
	} else {
		cp.Todos = nil
	}
	if sess.FileTracker != nil {
		cp.DeliveredInstructionHashes = mergeUniqueSortedStrings(sess.DeliveredInstructionHashes, sess.FileTracker.DeliveredInstructionHashes())
	} else if len(sess.DeliveredInstructionHashes) > 0 {
		cp.DeliveredInstructionHashes = append([]string(nil), sess.DeliveredInstructionHashes...)
	} else {
		cp.DeliveredInstructionHashes = nil
	}
	return &cp
}

func (st *SessionStore) sessionPath(id string) string {
	safe := sanitizePathSegment(id)
	if safe == "" {
		safe = "default"
	}
	return filepath.Join(st.Dir, safe+".json")
}

func (st *SessionStore) writeSnapshot(snap *Session) error {
	if st == nil || strings.TrimSpace(st.Dir) == "" || snap == nil || strings.TrimSpace(snap.ID) == "" {
		return nil
	}
	raw, err := json.Marshal(snap)
	if err != nil {
		return err
	}
	st.mu.Lock()
	defer st.mu.Unlock()
	if !st.dirReady {
		if err := os.MkdirAll(st.Dir, 0o700); err != nil {
			return err
		}
		st.dirReady = true
	}
	p := st.sessionPath(snap.ID)
	tmp, err := os.CreateTemp(st.Dir, ".sess-*")
	if err != nil {
		// Directory may have been removed externally; recreate once and retry.
		if mkErr := os.MkdirAll(st.Dir, 0o700); mkErr != nil {
			return err
		}
		tmp, err = os.CreateTemp(st.Dir, ".sess-*")
		if err != nil {
			return err
		}
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(raw); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	_ = os.Chmod(tmpName, 0o600)
	if err := os.Rename(tmpName, p); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return nil
}

func (st *SessionStore) drainAsync() {
	for {
		st.asyncMu.Lock()
		var id string
		var snap *Session
		for k, v := range st.pending {
			if _, busy := st.inFlight[k]; busy {
				continue
			}
			id, snap = k, v
			delete(st.pending, k)
			break
		}
		if snap == nil {
			// If nothing runnable is queued right now, check if any session is still waiting on inFlight.
			var waitCh chan struct{}
			for k := range st.pending {
				if ch, busy := st.inFlight[k]; busy {
					waitCh = ch
					break
				}
			}
			if waitCh != nil {
				st.asyncMu.Unlock()
				<-waitCh
				continue
			}
			st.draining = false
			st.asyncMu.Unlock()
			return
		}
		if st.inFlight == nil {
			st.inFlight = make(map[string]chan struct{})
		}
		done := make(chan struct{})
		st.inFlight[id] = done
		st.asyncMu.Unlock()

		_ = st.writeSnapshot(snap)

		st.asyncMu.Lock()
		delete(st.inFlight, id)
		close(done)
		st.asyncMu.Unlock()
	}
}

// SaveAsync queues an atomic disk write for sess off the caller's hot path, coalescing multiple
// intermediate saves for the same session ID into a single latest-state write.
func (st *SessionStore) SaveAsync(sess *Session) {
	if st == nil || strings.TrimSpace(st.Dir) == "" || sess == nil || strings.TrimSpace(sess.ID) == "" {
		return
	}
	sess.UpdatedAt = time.Now().UTC()
	snap := cloneSessionForSave(sess)

	st.asyncMu.Lock()
	if st.pending == nil {
		st.pending = make(map[string]*Session)
	}
	st.pending[snap.ID] = snap
	if !st.draining {
		st.draining = true
		go st.drainAsync()
	}
	st.asyncMu.Unlock()
}

// Flush blocks until all queued and in-flight async writes for id have been atomically persisted.
func (st *SessionStore) Flush(id string) {
	if st == nil || strings.TrimSpace(st.Dir) == "" || strings.TrimSpace(id) == "" {
		return
	}
	for {
		st.asyncMu.Lock()
		if ch, busy := st.inFlight[id]; busy {
			st.asyncMu.Unlock()
			<-ch
			continue
		}
		if snap, ok := st.pending[id]; ok {
			delete(st.pending, id)
			if st.inFlight == nil {
				st.inFlight = make(map[string]chan struct{})
			}
			done := make(chan struct{})
			st.inFlight[id] = done
			st.asyncMu.Unlock()

			_ = st.writeSnapshot(snap)

			st.asyncMu.Lock()
			delete(st.inFlight, id)
			close(done)
			st.asyncMu.Unlock()
			continue
		}
		st.asyncMu.Unlock()
		return
	}
}

func (st *SessionStore) cancelPendingAndWait(id string) {
	if st == nil || strings.TrimSpace(id) == "" {
		return
	}
	for {
		st.asyncMu.Lock()
		delete(st.pending, id)
		ch, busy := st.inFlight[id]
		st.asyncMu.Unlock()
		if !busy {
			return
		}
		<-ch
	}
}

func (st *SessionStore) Load(id string) (*Session, error) {
	if st == nil || strings.TrimSpace(st.Dir) == "" || strings.TrimSpace(id) == "" {
		return nil, os.ErrNotExist
	}
	st.Flush(id)
	st.mu.Lock()
	defer st.mu.Unlock()
	raw, err := os.ReadFile(st.sessionPath(id))
	if err != nil {
		return nil, err
	}
	var sess Session
	if err := json.Unmarshal(raw, &sess); err != nil {
		return nil, err
	}
	if sess.ID == "" {
		sess.ID = id
	}
	return &sess, nil
}

func (st *SessionStore) Save(sess *Session) error {
	if st == nil || strings.TrimSpace(st.Dir) == "" || sess == nil || strings.TrimSpace(sess.ID) == "" {
		return nil
	}
	st.cancelPendingAndWait(sess.ID)
	sess.UpdatedAt = time.Now().UTC()
	return st.writeSnapshot(cloneSessionForSave(sess))
}

func (st *SessionStore) Fork(sourceID, newID, newThreadID string) (*Session, error) {
	src, err := st.Load(sourceID)
	if err != nil {
		return nil, fmt.Errorf("load source session %s: %w", sourceID, err)
	}
	cloned := src.Clone(newID, newThreadID)
	if err := st.Save(cloned); err != nil {
		return nil, fmt.Errorf("save forked session %s: %w", newID, err)
	}
	return cloned, nil
}

func (st *SessionStore) Delete(id string) {
	if st == nil || strings.TrimSpace(st.Dir) == "" || strings.TrimSpace(id) == "" {
		return
	}
	st.cancelPendingAndWait(id)
	st.mu.Lock()
	defer st.mu.Unlock()
	_ = os.Remove(st.sessionPath(id))
}
