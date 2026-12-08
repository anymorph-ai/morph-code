package agent

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Session holds the full structured conversation state of one Morph Code thread for the Go harness.
type Session struct {
	ID                  string                `json:"id"`
	ThreadID            string                `json:"threadId"`
	Messages            []Message             `json:"messages"`
	Todos               []TodoItem            `json:"todos,omitempty"`
	CompactionCount     int                   `json:"compactionCount,omitempty"`
	BaseReasoningEffort model.ReasoningEffort `json:"baseReasoningEffort,omitempty"`
	LastReasoningEffort model.ReasoningEffort `json:"lastReasoningEffort,omitempty"`
	UpdatedAt           time.Time             `json:"updatedAt"`
	FileTracker         *FileReadTracker      `json:"-"`
}

// EnsureFileTracker returns the session's in-memory file read/write tracker, initializing it lazily.
func (s *Session) EnsureFileTracker() *FileReadTracker {
	if s == nil {
		return nil
	}
	if s.FileTracker == nil {
		s.FileTracker = NewFileReadTracker()
	}
	return s.FileTracker
}

// Clone returns a deep copy of the session under a new ID and threadID (for native /fork).
func (s *Session) Clone(newID, newThreadID string) *Session {
	raw, _ := json.Marshal(s)
	var cp Session
	_ = json.Unmarshal(raw, &cp)
	cp.ID = newID
	cp.ThreadID = newThreadID
	cp.UpdatedAt = time.Now().UTC()
	return &cp
}

// SessionStore persists Go harness sessions atomically on disk so turns resume across daemon restarts
// and /fork clones provider-agnostic conversation state instantaneously.
type SessionStore struct {
	Dir string
	mu  sync.Mutex
}

func NewSessionStore(dir string) *SessionStore {
	return &SessionStore{Dir: dir}
}

func (st *SessionStore) sessionPath(id string) string {
	safe := sanitizePathSegment(id)
	if safe == "" {
		safe = "default"
	}
	return filepath.Join(st.Dir, safe+".json")
}

func (st *SessionStore) Load(id string) (*Session, error) {
	if st == nil || strings.TrimSpace(st.Dir) == "" || strings.TrimSpace(id) == "" {
		return nil, os.ErrNotExist
	}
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
	st.mu.Lock()
	defer st.mu.Unlock()
	if err := os.MkdirAll(st.Dir, 0o700); err != nil {
		return err
	}
	sess.UpdatedAt = time.Now().UTC()
	raw, err := json.Marshal(sess)
	if err != nil {
		return err
	}
	p := st.sessionPath(sess.ID)
	tmp, err := os.CreateTemp(st.Dir, ".sess-*")
	if err != nil {
		return err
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
	st.mu.Lock()
	defer st.mu.Unlock()
	_ = os.Remove(st.sessionPath(id))
}
