package server

import (
	"context"
	"encoding/json"
	"log"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// registerSnapshotRoutes wires named workspace snapshots (ENG-7638): a thread's working folder saved as
// checkpoint trees under a title, compared with and restored onto the live folder.
func (s *Server) registerSnapshotRoutes() {
	s.mux.HandleFunc("GET /v1/code/threads/{id}/snapshots", s.auth(s.handleListSnapshots))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/snapshots", s.auth(s.handleCreateSnapshot))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/snapshots/{snapId}/diff", s.auth(s.handleSnapshotDiff))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/snapshots/{snapId}/restore", s.auth(s.handleRestoreSnapshot))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/snapshots/{snapId}", s.auth(s.handleDeleteSnapshot))
}

func (s *Server) handleListSnapshots(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"snapshots": s.store.ListWorkspaceSnapshots(th.ID)})
}

func (s *Server) handleCreateSnapshot(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Title string `json:"title"`
		Note  string `json:"note"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_body"})
		return
	}
	title, note, err := model.NormalizeSnapshotInput(body.Title, body.Note)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	dir, ok := s.snapshotDir(w, th)
	if !ok {
		return
	}
	snap, err := s.snapshotWorkspace(r.Context(), dir)
	if err != nil {
		log.Printf("snapshots: thread %s: snapshot_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "snapshot_failed"})
		return
	}
	var prev *checkpoint.Snapshot
	if list := s.store.ListWorkspaceSnapshots(th.ID); len(list) > 0 {
		if stored, ok := s.loadStoredSnapshot(list[0].ID); ok {
			prev = &stored
		}
	}
	meta, err := s.persistSnapshot(r.Context(), th, dir, snap, title, note, false, prev)
	if err != nil {
		log.Printf("snapshots: thread %s: snapshot_save_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "snapshot_save_failed"})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"snapshot": meta})
}

func (s *Server) handleSnapshotDiff(w http.ResponseWriter, r *http.Request) {
	th, meta, stored, ok := s.threadSnapshot(w, r)
	if !ok {
		return
	}
	dir, ok := s.snapshotDir(w, th)
	if !ok {
		return
	}
	current, err := s.snapshotWorkspace(r.Context(), dir)
	if err != nil {
		log.Printf("snapshots: thread %s: snapshot_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "snapshot_failed"})
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), checkpointTimeout)
	defer cancel()
	files, patch, truncated, ins, del, err := s.checkpoints.DiffSnapshots(ctx, stored, current, model.MaxSnapshotPatchBytes)
	if err != nil {
		log.Printf("snapshots: thread %s: diff_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "diff_failed"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"diff": model.WorkspaceSnapshotDiff{
		SnapshotID: meta.ID,
		Files:      files,
		Patch:      patch,
		Truncated:  truncated,
		Insertions: ins,
		Deletions:  del,
	}})
}

func (s *Server) handleRestoreSnapshot(w http.ResponseWriter, r *http.Request) {
	th, meta, stored, ok := s.threadSnapshot(w, r)
	if !ok {
		return
	}
	dir, ok := s.snapshotDir(w, th)
	if !ok {
		return
	}
	// No turn may change the files while they are put back.
	lt, reserved := s.reserveTurn(th.ID)
	if !reserved {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	defer s.releaseTurn(th.ID, lt)
	s.waitPendingPostTurnSnapshot(r.Context(), th.ID)

	current, err := s.snapshotWorkspace(r.Context(), dir)
	if err != nil {
		log.Printf("snapshots: thread %s: snapshot_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "snapshot_failed"})
		return
	}
	if checkpoint.SnapshotsEqual(current, stored) {
		writeJSON(w, http.StatusOK, model.WorkspaceSnapshotRestoreResult{Snapshot: meta, Restored: []string{}, Unchanged: true})
		return
	}
	// The live folder is saved first, so a restore can always be undone.
	backup, err := s.persistSnapshot(r.Context(), th, dir, current, model.TruncateSnapshotTitle("Backup before: "+meta.Title), "", true, &stored)
	if err != nil {
		log.Printf("snapshots: thread %s: backup_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "backup_failed"})
		return
	}
	ctx, cancel := context.WithTimeout(context.WithoutCancel(r.Context()), checkpointTimeout)
	defer cancel()
	res, err := s.checkpoints.RestoreSnapshot(ctx, current, stored)
	if err != nil {
		log.Printf("snapshots: thread %s: restore_failed: %v", th.ID, err)
		restored := res.Restored
		if restored == nil {
			restored = []string{}
		}
		writeJSON(w, http.StatusInternalServerError, map[string]any{
			"error":          "restore_failed",
			"backupSnapshot": backup,
			"restored":       restored,
		})
		return
	}
	if res.Restored == nil {
		res.Restored = []string{}
	}
	writeJSON(w, http.StatusOK, model.WorkspaceSnapshotRestoreResult{
		Snapshot:       meta,
		BackupSnapshot: &backup,
		Restored:       res.Restored,
		Conflicts:      res.Conflicts,
		Skipped:        res.Skipped,
	})
}

func (s *Server) handleDeleteSnapshot(w http.ResponseWriter, r *http.Request) {
	th, meta, _, ok := s.threadSnapshot(w, r)
	if !ok {
		return
	}
	deleted, err := s.store.DeleteWorkspaceSnapshot(meta.ID, th.MemberID)
	if err != nil {
		log.Printf("snapshots: thread %s: delete_failed: %v", th.ID, err)
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "delete_failed"})
		return
	}
	if !deleted {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "snapshot_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": meta.ID})
}

// threadSnapshot loads the member's thread and one of its snapshots, answering 404 for anything else.
func (s *Server) threadSnapshot(w http.ResponseWriter, r *http.Request) (model.Thread, model.WorkspaceSnapshot, checkpoint.Snapshot, bool) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return model.Thread{}, model.WorkspaceSnapshot{}, checkpoint.Snapshot{}, false
	}
	meta, raw, ok := s.store.GetWorkspaceSnapshot(r.PathValue("snapId"))
	if !ok || meta.ThreadID != th.ID {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "snapshot_not_found"})
		return model.Thread{}, model.WorkspaceSnapshot{}, checkpoint.Snapshot{}, false
	}
	var stored checkpoint.Snapshot
	if err := json.Unmarshal([]byte(raw), &stored); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "snapshot_corrupt"})
		return model.Thread{}, model.WorkspaceSnapshot{}, checkpoint.Snapshot{}, false
	}
	return th, meta, stored, true
}

func (s *Server) loadStoredSnapshot(id string) (checkpoint.Snapshot, bool) {
	_, raw, ok := s.store.GetWorkspaceSnapshot(id)
	if !ok {
		return checkpoint.Snapshot{}, false
	}
	var stored checkpoint.Snapshot
	if err := json.Unmarshal([]byte(raw), &stored); err != nil {
		return checkpoint.Snapshot{}, false
	}
	return stored, true
}

// snapshotDir is the thread's working folder: its worktree, or else its project's folder.
func (s *Server) snapshotDir(w http.ResponseWriter, th model.Thread) (string, bool) {
	if s.checkpoints == nil {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{"error": "checkpoints_unavailable"})
		return "", false
	}
	dir := strings.TrimSpace(th.WorktreePath)
	if dir == "" {
		proj, err := s.store.GetProject(th.ProjectID)
		if err != nil {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return "", false
		}
		dir = strings.TrimSpace(proj.WorkspacePath)
	}
	if dir == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "no_workspace"})
		return "", false
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "workspace_missing"})
		return "", false
	}
	return dir, true
}

// persistSnapshot stores snap under title. Its file counts compare it with base when one is given.
func (s *Server) persistSnapshot(ctx context.Context, th model.Thread, dir string, snap checkpoint.Snapshot, title, note string, auto bool, base *checkpoint.Snapshot) (model.WorkspaceSnapshot, error) {
	raw, err := json.Marshal(snap)
	if err != nil {
		return model.WorkspaceSnapshot{}, err
	}
	branch, head := gitHeadInfo(ctx, dir)
	meta := model.WorkspaceSnapshot{
		ID:                store.NewWorkspaceSnapshotID(),
		ProjectID:         th.ProjectID,
		ThreadID:          th.ID,
		MemberID:          th.MemberID,
		Title:             title,
		Note:              note,
		Branch:            branch,
		HeadSHA:           head,
		TreeSHA:           checkpoint.PrimaryTreeSHA(snap),
		AutoBeforeRestore: auto,
		Skipped:           snap.Skipped,
		CreatedAt:         store.NowISO(),
	}
	if base != nil {
		cctx, cancel := context.WithTimeout(ctx, checkpointTimeout)
		files, err := s.checkpoints.Changes(cctx, checkpoint.Turn{Before: *base, After: snap})
		cancel()
		if err != nil {
			log.Printf("snapshots: thread %s: count changes: %v", th.ID, err)
		} else {
			meta.FileCount = len(files)
			for _, f := range files {
				meta.Insertions += f.Additions
				meta.Deletions += f.Deletions
			}
		}
	}
	if err := s.store.CreateWorkspaceSnapshot(meta, string(raw)); err != nil {
		return model.WorkspaceSnapshot{}, err
	}
	return meta, nil
}

// gitHeadInfo reads dir's current branch and HEAD commit, best effort.
func gitHeadInfo(ctx context.Context, dir string) (string, string) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return "", ""
	}
	run := func(args ...string) string {
		cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()
		cmd := exec.CommandContext(cctx, gitBin, append([]string{"-C", dir}, args...)...)
		out, err := cmd.Output()
		if err != nil {
			return ""
		}
		return strings.TrimSpace(string(out))
	}
	branch := run("symbolic-ref", "--quiet", "--short", "HEAD")
	head := run("rev-parse", "--verify", "--quiet", "HEAD")
	return branch, head
}
