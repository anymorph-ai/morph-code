package server

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	pluginApprovalTTL             = 10 * time.Minute
	autoApprovalReceiptTTL        = 15 * time.Minute
	autoApprovalReceiptMaxEntries = 512
)

type autoApprovalReceiptKey struct {
	threadID  string
	requestID string
}

type autoApprovalReceiptEntry struct {
	key       autoApprovalReceiptKey
	approval  model.Approval
	expiresAt time.Time
}

type autoApprovalReceiptCache struct {
	mu      sync.Mutex
	entries map[autoApprovalReceiptKey]autoApprovalReceiptEntry
	byID    map[string]autoApprovalReceiptKey
	now     func() time.Time
	ttl     time.Duration
	maxSize int
}

func newAutoApprovalReceiptCache() *autoApprovalReceiptCache {
	return &autoApprovalReceiptCache{
		entries: make(map[autoApprovalReceiptKey]autoApprovalReceiptEntry),
		byID:    make(map[string]autoApprovalReceiptKey),
		now:     time.Now,
		ttl:     autoApprovalReceiptTTL,
		maxSize: autoApprovalReceiptMaxEntries,
	}
}

func (c *autoApprovalReceiptCache) deleteEntryLocked(key autoApprovalReceiptKey, entry autoApprovalReceiptEntry) {
	delete(c.entries, key)
	if entry.approval.ID != "" {
		if mapped, ok := c.byID[entry.approval.ID]; ok && mapped == key {
			delete(c.byID, entry.approval.ID)
		}
	}
}

func (c *autoApprovalReceiptCache) pruneLocked(now time.Time) {
	maxSize := c.maxSize
	if maxSize <= 0 {
		maxSize = autoApprovalReceiptMaxEntries
	}
	for k, e := range c.entries {
		if !now.Before(e.expiresAt) {
			c.deleteEntryLocked(k, e)
		}
	}
	for len(c.entries) >= maxSize {
		var oldestKey autoApprovalReceiptKey
		var oldestEntry autoApprovalReceiptEntry
		found := false
		for k, e := range c.entries {
			if !found || e.expiresAt.Before(oldestEntry.expiresAt) {
				oldestKey = k
				oldestEntry = e
				found = true
			}
		}
		if !found {
			break
		}
		c.deleteEntryLocked(oldestKey, oldestEntry)
	}
}

func (c *autoApprovalReceiptCache) get(threadID, requestID string) (model.Approval, bool) {
	if c == nil || requestID == "" {
		return model.Approval{}, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	key := autoApprovalReceiptKey{threadID: threadID, requestID: requestID}
	entry, ok := c.entries[key]
	if !ok {
		return model.Approval{}, false
	}
	if !now.Before(entry.expiresAt) {
		c.deleteEntryLocked(key, entry)
		return model.Approval{}, false
	}
	return entry.approval, true
}

func (c *autoApprovalReceiptCache) getByID(id string) (model.Approval, bool) {
	if c == nil || id == "" {
		return model.Approval{}, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	key, ok := c.byID[id]
	if !ok {
		return model.Approval{}, false
	}
	entry, ok := c.entries[key]
	if !ok {
		delete(c.byID, id)
		return model.Approval{}, false
	}
	if !now.Before(entry.expiresAt) {
		c.deleteEntryLocked(key, entry)
		return model.Approval{}, false
	}
	return entry.approval, true
}

func (c *autoApprovalReceiptCache) getOrPut(threadID, requestID string, apr model.Approval) (model.Approval, bool) {
	if c == nil || requestID == "" {
		return apr, false
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	key := autoApprovalReceiptKey{threadID: threadID, requestID: requestID}
	if existing, ok := c.entries[key]; ok {
		if now.Before(existing.expiresAt) {
			return existing.approval, true
		}
		c.deleteEntryLocked(key, existing)
	}
	c.pruneLocked(now)
	ttl := c.ttl
	if ttl <= 0 {
		ttl = autoApprovalReceiptTTL
	}
	entry := autoApprovalReceiptEntry{
		key:       key,
		approval:  apr,
		expiresAt: now.Add(ttl),
	}
	c.entries[key] = entry
	if apr.ID != "" {
		c.byID[apr.ID] = key
	}
	return apr, false
}

func (c *autoApprovalReceiptCache) putByID(threadID string, apr model.Approval) {
	if c == nil || apr.ID == "" {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	now := c.now()
	c.pruneLocked(now)
	ttl := c.ttl
	if ttl <= 0 {
		ttl = autoApprovalReceiptTTL
	}
	key := autoApprovalReceiptKey{threadID: threadID, requestID: apr.ID}
	c.entries[key] = autoApprovalReceiptEntry{
		key:       key,
		approval:  apr,
		expiresAt: now.Add(ttl),
	}
	c.byID[apr.ID] = key
}

func isAutoApprovedStateNoise(apr model.Approval) bool {
	if apr.Status != model.ApprovalAllowOnce {
		return false
	}
	reason := strings.TrimSpace(apr.DecisionReason)
	if reason == "" {
		return false
	}
	if model.SensitiveActionKinds[apr.ActionKind] {
		return false
	}
	return strings.HasPrefix(reason, "full_access") ||
		strings.HasPrefix(reason, "auto_approved") ||
		strings.HasPrefix(reason, "thread_approval") ||
		strings.HasPrefix(reason, "approval_rule")
}

func pluginApprovalSource(actionKind string) string {
	if strings.TrimSpace(actionKind) == "push_git_branch" {
		return model.ApprovalSourceGitPush
	}
	return model.ApprovalSourcePlugin
}

func effectiveApprovalSource(apr model.Approval) string {
	if s := strings.TrimSpace(apr.Source); s != "" {
		return s
	}
	if apr.InTurn {
		return model.ApprovalSourceInTurn
	}
	return model.ApprovalSourceStandalone
}

func writeFileAtomic0600(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	if err := tmp.Chmod(0o600); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		_ = os.Remove(tmpName)
		return err
	}
	if err := tmp.Close(); err != nil {
		_ = os.Remove(tmpName)
		return err
	}
	return os.Rename(tmpName, path)
}

func writeThreadError(w http.ResponseWriter, err error) {
	if errors.Is(err, store.ErrNotFound) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if strings.Contains(strings.ToLower(err.Error()), "not a git repository") {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "not_git_repo"})
		return
	}
	writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
}

func githubRepo(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	s = strings.TrimSuffix(s, ".git")
	s = strings.TrimSuffix(s, "/")
	for _, prefix := range []string{"https://github.com/", "http://github.com/", "git@github.com:", "ssh://git@github.com/"} {
		if rest, ok := strings.CutPrefix(s, prefix); ok {
			parts := strings.Split(rest, "/")
			if len(parts) >= 2 && parts[0] != "" && parts[1] != "" {
				return parts[0] + "/" + parts[1]
			}
		}
	}
	return ""
}

func folderRepoURL(ctx context.Context, dir string) string {
	dir = strings.TrimSpace(dir)
	if dir == "" {
		return ""
	}
	cmd := exec.CommandContext(ctx, "git", "-C", dir, "remote", "get-url", "origin")
	out, err := cmd.Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func (s *Server) projectEnvFile(memberID, projectID string) string {
	return filepath.Join(s.memberStateRoot(memberID), "project-env", sanitizePathPart(projectID)+".json")
}

func (s *Server) loadProjectEnvValues(memberID, projectID string) map[string]string {
	if strings.TrimSpace(projectID) == "" {
		return nil
	}
	raw, err := os.ReadFile(s.projectEnvFile(memberID, projectID))
	if err != nil {
		return nil
	}
	var vals map[string]string
	if json.Unmarshal(raw, &vals) != nil {
		return nil
	}
	return vals
}

func (s *Server) saveProjectEnvValues(memberID, projectID string, updates map[string]string, _ string) error {
	if strings.TrimSpace(projectID) == "" || len(updates) == 0 {
		return nil
	}
	existing := s.loadProjectEnvValues(memberID, projectID)
	if existing == nil {
		existing = make(map[string]string, len(updates))
	}
	for k, v := range updates {
		k = strings.TrimSpace(k)
		if k == "" {
			continue
		}
		if v == "" {
			delete(existing, k)
		} else {
			existing[k] = v
		}
	}
	data, err := json.MarshalIndent(existing, "", "  ")
	if err != nil {
		return err
	}
	return writeFileAtomic0600(s.projectEnvFile(memberID, projectID), data)
}

func (s *Server) memberChangedChannels(memberID string) (<-chan struct{}, <-chan struct{}, <-chan struct{}) {
	ch := s.store.ChangedForMember(memberID)
	if s.opts.LocalOnly {
		return ch, s.store.ChangedForMember("local"), s.store.ChangedForMember("default")
	}
	return ch, nil, nil
}

func (s *Server) startMemberTurn(lt *liveTurn, th model.Thread, memberID string, in model.PromptInput) (startedTurn, error) {
	return s.startTurn(lt, th, memberID, in)
}

func (s *Server) cloudRepoOf(_ model.Project) string { return "" }

func (s *Server) isReportThread(_ string) bool { return false }

func (s *Server) morphTextService(_, _ string) (string, string, error) {
	return "", "", nil
}

// wakeSnoozedThreadForAttention ends a thread's snooze early once it waits on the user and surfaces it in Review.
func (s *Server) wakeSnoozedThreadForAttention(th model.Thread) model.Thread {
	if th.SnoozedUntil == "" && th.SnoozedScheduleID == "" {
		return th
	}
	now := time.Now().UTC().Format(time.RFC3339)
	updated, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
		t.WakeSnoozeForAttention(now)
	})
	if err != nil {
		return th
	}
	return updated
}

func (s *Server) notifyApproval(apr model.Approval) {
	if th, err := s.store.GetThread(apr.ThreadID); err == nil {
		s.wakeSnoozedThreadForAttention(th)
	}
}

func (s *Server) notifyQuestion(q model.UserQuestion) {
	if th, err := s.store.GetThread(q.ThreadID); err == nil {
		s.wakeSnoozedThreadForAttention(th)
	}
}
