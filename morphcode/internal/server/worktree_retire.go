package server

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"log"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// A thread's worktree is cleaned up a while after the thread is archived or settled, not at once, so undoing the
// archive leaves the folder as it was: its terminals keep running, no settle script has run, and nothing in it is
// lost. A cleanup that did run records the worktree on the thread (model.RetiredWorktree), and the thread gets the
// same folder back on the same branch when it is brought back into the list or runs again, instead of working in
// the project's main checkout.

const (
	// defaultWorktreeRetireDelay outlasts the apps' Undo after an archive, five seconds, with room for a slow network.
	defaultWorktreeRetireDelay = time.Minute
	// worktreeRestoreTimeout bounds a restore: checking out a large repository, then its morph.json create scripts.
	worktreeRestoreTimeout = 5 * time.Minute
)

// lockWorktreePath takes the lock of one worktree folder, which its cleanup and its restore hold in turn, and returns
// its unlock.
func (s *Server) lockWorktreePath(path string) func() {
	v, _ := s.worktreeLocks.LoadOrStore(filepath.Clean(strings.TrimSpace(path)), &sync.Mutex{})
	mu := v.(*sync.Mutex)
	mu.Lock()
	return mu.Unlock
}

// worktreeRetireDue is when the worktree of a thread archived or settled now is cleaned up.
func (s *Server) worktreeRetireDue() string {
	s.retireMu.Lock()
	delay := s.worktreeRetireDelay
	s.retireMu.Unlock()
	return time.Now().UTC().Add(delay).Format(time.RFC3339Nano)
}

// setWorktreeRetireDelay changes how long a worktree outlives its thread's archive or settle.
func (s *Server) setWorktreeRetireDelay(d time.Duration) {
	s.retireMu.Lock()
	s.worktreeRetireDelay = d
	s.retireMu.Unlock()
}

// scheduleWorktreeRetire cleans up the thread's worktree at due, in place of a cleanup already waiting for it.
func (s *Server) scheduleWorktreeRetire(threadID, due string) {
	wait := time.Duration(0)
	if at, err := time.Parse(time.RFC3339Nano, due); err == nil {
		wait = max(time.Until(at), 0)
	}
	s.retireMu.Lock()
	defer s.retireMu.Unlock()
	if earlier := s.retireTimers[threadID]; earlier != nil {
		earlier.Stop()
	}
	var timer *time.Timer
	timer = time.AfterFunc(wait, func() {
		s.retireMu.Lock()
		if s.retireTimers[threadID] == timer {
			delete(s.retireTimers, threadID)
		}
		s.retireMu.Unlock()
		s.retireThreadWorktree(threadID)
	})
	s.retireTimers[threadID] = timer
}

// cancelWorktreeRetire drops the cleanup waiting for a thread brought back into the list.
func (s *Server) cancelWorktreeRetire(threadID string) {
	s.retireMu.Lock()
	defer s.retireMu.Unlock()
	if timer := s.retireTimers[threadID]; timer != nil {
		timer.Stop()
		delete(s.retireTimers, threadID)
	}
}

// ResumeWorktreeRetires picks up the worktree cleanups that were waiting when the daemon stopped. It returns how many.
func (s *Server) ResumeWorktreeRetires() int {
	n := 0
	for _, th := range s.store.ListThreads("", "") {
		if th.WorktreeRetireAt != "" {
			s.scheduleWorktreeRetire(th.ID, th.WorktreeRetireAt)
			n++
		}
	}
	return n
}

// retireThreadWorktree runs a thread's settle work once its wait is over: it stops the thread's terminals, runs the
// settle scripts and cleans up the worktree. A thread brought back meanwhile keeps all of it.
func (s *Server) retireThreadWorktree(threadID string) {
	defer func() {
		if r := recover(); r != nil {
			log.Printf("morph config: worktree cleanup panicked for thread %s: %v", threadID, r)
		}
	}()
	th, err := s.store.GetThread(threadID)
	if err != nil || th.WorktreeRetireAt == "" {
		return
	}
	wt := strings.TrimSpace(th.WorktreePath)
	if wt != "" {
		unlock := s.lockWorktreePath(wt)
		defer unlock()
	}
	var due string
	var early bool
	th, err = s.store.MarkThread(threadID, func(t *model.Thread) {
		due = t.WorktreeRetireAt
		if due == "" {
			return
		}
		// Archived again after this cleanup was set: the later wait counts.
		if at, err := time.Parse(time.RFC3339Nano, due); err == nil && time.Until(at) > 0 {
			early = true
			return
		}
		t.WorktreeRetireAt = ""
	})
	if err != nil || due == "" {
		return
	}
	if early {
		s.scheduleWorktreeRetire(threadID, due)
		return
	}
	if th.ArchivedAt == "" && th.SettledAt == "" {
		return
	}
	if strings.TrimSpace(th.WorktreePath) == "" || filepath.Clean(strings.TrimSpace(th.WorktreePath)) != filepath.Clean(wt) {
		return
	}
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil {
		return
	}
	s.onThreadSettledOrArchived(proj, th)
}

// worktreeToRestore is the worktree a thread needs back before it works: the one its cleanup recorded, the folder it
// works in when that folder is gone, or, for a thread whose worktree was cleaned up before cleanups were recorded,
// its branch's worktree folder. A thread of a conversation project, or one that works in the main checkout, needs
// none.
func (s *Server) worktreeToRestore(ctx context.Context, proj model.Project, th model.Thread) (model.RetiredWorktree, bool) {
	if proj.Kind == model.ProjectChats || strings.TrimSpace(proj.WorkspacePath) == "" {
		return model.RetiredWorktree{}, false
	}
	branch := strings.TrimSpace(th.Branch)
	if wt := strings.TrimSpace(th.WorktreePath); wt != "" {
		if branch == "" || !isSeparateWorktree(proj, th) || worktreeFolderExists(wt) {
			return model.RetiredWorktree{}, false
		}
		return model.RetiredWorktree{Path: filepath.Clean(wt), Branch: branch}, true
	}
	if rec := th.RetiredWorktree; rec != nil && strings.TrimSpace(rec.Path) != "" {
		return *rec, true
	}
	if branch == "" {
		return model.RetiredWorktree{}, false
	}
	path, err := gitops.DefaultWorktreePath(ctx, proj.WorkspacePath, branch)
	if err != nil {
		return model.RetiredWorktree{}, false
	}
	return model.RetiredWorktree{Path: path, Branch: branch}, true
}

// ensureThreadWorktree gives a thread back its worktree (see worktreeToRestore) and runs the project's worktree
// create scripts in it again, so the thread never falls back to the project's main checkout. A side chat gets its
// parent's worktree. It returns the thread as it now is, and an error when the worktree could not be made.
func (s *Server) ensureThreadWorktree(ctx context.Context, th model.Thread) (model.Thread, error) {
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil || proj.Kind == model.ProjectChats {
		return th, nil
	}
	if _, needs := s.worktreeToRestore(ctx, proj, th); needs && th.IsSide() && th.ParentThreadID != "" {
		// The parent's restore takes the folder's lock, so the side chat takes it only after.
		if parent, err := s.store.GetThread(th.ParentThreadID); err == nil && !parent.IsSide() {
			parent, err = s.ensureThreadWorktree(ctx, parent)
			if err != nil {
				return th, err
			}
			if wt := strings.TrimSpace(parent.WorktreePath); wt != "" && isSeparateWorktree(proj, parent) && worktreeFolderExists(wt) {
				return s.store.MarkThread(th.ID, func(t *model.Thread) {
					t.WorktreePath = wt
					t.RetiredWorktree = nil
				})
			}
		}
	}

	// A thread with its worktree takes the folder's lock too, so it never starts in a folder a cleanup is removing.
	lockPath := ""
	if isSeparateWorktree(proj, th) {
		lockPath = th.WorktreePath
	} else if rec, ok := s.worktreeToRestore(ctx, proj, th); ok {
		lockPath = rec.Path
	}
	if lockPath == "" {
		return th, nil
	}
	unlock := s.lockWorktreePath(lockPath)
	defer unlock()
	// A cleanup or another request may have changed the thread while this one waited.
	if fresh, err := s.store.GetThread(th.ID); err == nil {
		th = fresh
	}
	rec, ok := s.worktreeToRestore(ctx, proj, th)
	if !ok {
		return th, nil
	}
	if filepath.Clean(rec.Path) != filepath.Clean(strings.TrimSpace(lockPath)) {
		return th, fmt.Errorf("restore worktree %s: the thread moved to another folder meanwhile", rec.Path)
	}
	if s.cloudRepoOf(proj) != "" {
		lock, _ := s.repoLocks.LoadOrStore(proj.WorkspacePath, &sync.Mutex{})
		lock.(*sync.Mutex).Lock()
		defer lock.(*sync.Mutex).Unlock()
	}
	mode, err := gitops.RestoreWorktree(ctx, proj.WorkspacePath, rec.Path, rec.Branch, rec.Head, th.BaseBranch)
	if err != nil {
		return th, fmt.Errorf("restore worktree %s: %w", rec.Path, err)
	}
	restored, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
		t.WorktreePath = rec.Path
		t.RetiredWorktree = nil
	})
	if err != nil {
		return th, err
	}
	log.Printf("morph config: restored worktree %s for thread %s (%s)", rec.Path, th.ID, mode)
	if mode == gitops.RestoredExisting {
		return restored, nil
	}
	s.runWorktreeCreateHooks(proj, restored)
	// A thread still put away, such as the parent of a side chat that asked something, has the worktree cleaned up
	// again after the wait.
	if restored.ArchivedAt != "" || restored.SettledAt != "" {
		due := s.worktreeRetireDue()
		if marked, err := s.store.MarkThread(restored.ID, func(t *model.Thread) {
			if t.ArchivedAt != "" || t.SettledAt != "" {
				t.WorktreeRetireAt = due
			}
		}); err == nil && marked.WorktreeRetireAt != "" {
			restored = marked
			s.scheduleWorktreeRetire(restored.ID, due)
		}
	}
	return restored, nil
}

// restoreThreadWorktreeLater gives a thread brought back into the list its worktree in the background, so the folder
// is there again by the time the member looks at it or sends a request, which waits for it otherwise.
func (s *Server) restoreThreadWorktreeLater(th model.Thread) {
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), worktreeRestoreTimeout)
		defer cancel()
		if _, err := s.ensureThreadWorktree(ctx, th); err != nil {
			log.Printf("morph config: restoring the worktree of thread %s: %v", th.ID, err)
		}
	}()
}

// worktreeFolderExists reports whether a worktree folder is there; one that cannot be checked counts as there, so it
// is never made again over a folder that exists.
func worktreeFolderExists(path string) bool {
	_, err := os.Stat(path)
	return !errors.Is(err, fs.ErrNotExist)
}
