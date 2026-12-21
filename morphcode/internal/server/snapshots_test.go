package server

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// snapshotRepo makes a git repository with two committed files.
func snapshotRepo(t *testing.T) string {
	t.Helper()
	repo := filepath.Join(t.TempDir(), "repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	gitIn(t, repo, "init", "-q", "-b", "main")
	for _, kv := range [][2]string{{"user.email", "test@example.com"}, {"user.name", "Morph Test"}, {"commit.gpgsign", "false"}} {
		gitIn(t, repo, "config", kv[0], kv[1])
	}
	writeFileIn(t, filepath.Join(repo, "keep.txt"), "original\n")
	writeFileIn(t, filepath.Join(repo, "gone.txt"), "will be deleted\n")
	gitIn(t, repo, "add", ".")
	gitIn(t, repo, "commit", "-q", "-m", "initial")
	return repo
}

func snapshotThread(t *testing.T, h *extHarness, member, repo string) model.Thread {
	t.Helper()
	proj := h.project(member, repo)
	th, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: member})
	if err != nil {
		t.Fatal(err)
	}
	return th
}

func readFileString(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read %s: %v", path, err)
	}
	return string(b)
}

func TestWorkspaceSnapshotLifecycle(t *testing.T) {
	h := newExtHarness(t)
	repo := snapshotRepo(t)
	th := snapshotThread(t, h, "aaron", repo)
	base := "/v1/code/threads/" + th.ID + "/snapshots"

	status, _, raw := h.call("aaron", "GET", base, nil)
	if status != 200 || !strings.Contains(raw, `"snapshots":[]`) {
		t.Fatalf("empty list: status %d body %s", status, raw)
	}

	status, out, raw := h.call("aaron", "POST", base, map[string]any{"title": "  Baseline  ", "note": "first"})
	if status != 201 {
		t.Fatalf("create: status %d body %s", status, raw)
	}
	for _, leak := range []string{filepath.Join(h.root, "data"), "checkpoints", `"store"`, `"roots"`, `"gitDir"`} {
		if strings.Contains(raw, leak) {
			t.Fatalf("create response leaks %q: %s", leak, raw)
		}
	}
	snap, _ := out["snapshot"].(map[string]any)
	snapID, _ := snap["id"].(string)
	if snapID == "" || snap["title"] != "Baseline" || snap["note"] != "first" || snap["autoBeforeRestore"] != false {
		t.Fatalf("created snapshot = %v", snap)
	}
	if snap["branch"] != "main" || snap["headSha"] == "" || snap["treeSha"] == "" {
		t.Fatalf("snapshot git info = %v", snap)
	}

	writeFileIn(t, filepath.Join(repo, "keep.txt"), "changed\n")
	writeFileIn(t, filepath.Join(repo, "added.txt"), "brand new\n")
	if err := os.Remove(filepath.Join(repo, "gone.txt")); err != nil {
		t.Fatal(err)
	}

	out = h.mustCall(200, "GET", base+"/"+snapID+"/diff", nil)
	diff, _ := out["diff"].(map[string]any)
	if diff["snapshotId"] != snapID {
		t.Fatalf("diff snapshotId = %v", diff["snapshotId"])
	}
	files, _ := diff["files"].([]any)
	paths := map[string]bool{}
	for _, f := range files {
		if m, ok := f.(map[string]any); ok {
			p, _ := m["path"].(string)
			paths[p] = true
		}
	}
	for _, want := range []string{"keep.txt", "added.txt", "gone.txt"} {
		if !paths[want] {
			t.Fatalf("diff files %v missing %s", paths, want)
		}
	}
	if len(files) != 3 {
		t.Fatalf("diff files = %v, want 3", paths)
	}
	patch, _ := diff["patch"].(string)
	if !strings.Contains(patch, "diff --git") || !strings.Contains(patch, "+changed") || !strings.Contains(patch, "-original") {
		t.Fatalf("patch = %q", patch)
	}
	if diff["truncated"] != false {
		t.Fatalf("diff truncated = %v", diff["truncated"])
	}

	out = h.mustCall(200, "POST", base+"/"+snapID+"/restore", map[string]any{})
	if out["unchanged"] != false {
		t.Fatalf("restore unchanged = %v", out["unchanged"])
	}
	backup, _ := out["backupSnapshot"].(map[string]any)
	if backup == nil || backup["autoBeforeRestore"] != true || backup["id"] == snapID {
		t.Fatalf("backup snapshot = %v", backup)
	}
	if !strings.Contains(backup["title"].(string), "Baseline") {
		t.Fatalf("backup title = %v", backup["title"])
	}
	if got := readFileString(t, filepath.Join(repo, "keep.txt")); got != "original\n" {
		t.Fatalf("keep.txt = %q", got)
	}
	if got := readFileString(t, filepath.Join(repo, "gone.txt")); got != "will be deleted\n" {
		t.Fatalf("gone.txt = %q", got)
	}
	if _, err := os.Stat(filepath.Join(repo, "added.txt")); !os.IsNotExist(err) {
		t.Fatalf("added.txt should be removed, stat err = %v", err)
	}

	out = h.mustCall(200, "POST", base+"/"+snapID+"/restore", map[string]any{})
	if out["unchanged"] != true {
		t.Fatalf("second restore unchanged = %v", out["unchanged"])
	}
	if _, ok := out["backupSnapshot"]; ok {
		t.Fatalf("second restore made a backup: %v", out["backupSnapshot"])
	}
	if list := h.st.ListWorkspaceSnapshots(th.ID); len(list) != 2 {
		t.Fatalf("snapshots after restores = %d, want 2 (baseline + one backup)", len(list))
	}

	h.mustCall(200, "DELETE", base+"/"+snapID, nil)
	if _, _, ok := h.st.GetWorkspaceSnapshot(snapID); ok {
		t.Fatal("snapshot row still present after delete")
	}
	h.mustCall(404, "GET", base+"/"+snapID+"/diff", nil)
	h.mustCall(404, "DELETE", base+"/"+snapID, nil)
}

func TestWorkspaceSnapshotDiffTruncatesPatch(t *testing.T) {
	repo := snapshotRepo(t)
	cp := checkpoint.New(t.TempDir())
	ctx := context.Background()
	before, err := cp.Snapshot(ctx, repo)
	if err != nil {
		t.Fatal(err)
	}
	writeFileIn(t, filepath.Join(repo, "keep.txt"), strings.Repeat("a long changed line\n", 50))
	after, err := cp.Snapshot(ctx, repo)
	if err != nil {
		t.Fatal(err)
	}
	const maxPatch = 64
	files, patch, truncated, ins, _, err := cp.DiffSnapshots(ctx, before, after, maxPatch)
	if err != nil {
		t.Fatal(err)
	}
	if !truncated {
		t.Fatal("expected truncated patch")
	}
	if len(patch) > maxPatch || len(patch) == 0 {
		t.Fatalf("patch length = %d, want 1..%d", len(patch), maxPatch)
	}
	if len(files) != 1 || ins == 0 {
		t.Fatalf("files = %v insertions = %d", files, ins)
	}
}

func TestWorkspaceSnapshotTitleValidation(t *testing.T) {
	h := newExtHarness(t)
	th := snapshotThread(t, h, "aaron", snapshotRepo(t))
	base := "/v1/code/threads/" + th.ID + "/snapshots"

	out := h.mustCall(400, "POST", base, map[string]any{"title": "   "})
	if out["error"] != "snapshot_title_required" {
		t.Fatalf("blank title error = %v", out["error"])
	}
	out = h.mustCall(400, "POST", base, map[string]any{"title": strings.Repeat("가", 121)})
	if out["error"] != "snapshot_title_too_long" {
		t.Fatalf("long title error = %v", out["error"])
	}
	h.mustCall(201, "POST", base, map[string]any{"title": strings.Repeat("가", 120)})
}

func TestWorkspaceSnapshotIsolation(t *testing.T) {
	h := newExtHarness(t)
	repo := snapshotRepo(t)
	th := snapshotThread(t, h, "aaron", repo)
	other, err := h.st.CreateThread(model.Thread{ProjectID: th.ProjectID, MemberID: "aaron"})
	if err != nil {
		t.Fatal(err)
	}
	base := "/v1/code/threads/" + th.ID + "/snapshots"
	out := h.mustCall(201, "POST", base, map[string]any{"title": "Mine"})
	snapID := out["snapshot"].(map[string]any)["id"].(string)

	for _, c := range []struct{ method, path string }{
		{"GET", base},
		{"POST", base},
		{"GET", base + "/" + snapID + "/diff"},
		{"POST", base + "/" + snapID + "/restore"},
		{"DELETE", base + "/" + snapID},
	} {
		if status, _, raw := h.call("dana", c.method, c.path, map[string]any{"title": "x"}); status != 404 {
			t.Fatalf("dana %s %s: status %d body %s", c.method, c.path, status, raw)
		}
	}

	otherBase := "/v1/code/threads/" + other.ID + "/snapshots"
	for _, c := range []struct{ method, path string }{
		{"GET", otherBase + "/" + snapID + "/diff"},
		{"POST", otherBase + "/" + snapID + "/restore"},
		{"DELETE", otherBase + "/" + snapID},
	} {
		if status, _, raw := h.call("aaron", c.method, c.path, map[string]any{}); status != 404 {
			t.Fatalf("other thread %s %s: status %d body %s", c.method, c.path, status, raw)
		}
	}
	status, _, raw := h.call("aaron", "GET", otherBase, nil)
	if status != 200 || !strings.Contains(raw, `"snapshots":[]`) {
		t.Fatalf("other thread list: status %d body %s", status, raw)
	}
	if _, _, ok := h.st.GetWorkspaceSnapshot(snapID); !ok {
		t.Fatal("snapshot was removed by a foreign request")
	}
}

func TestWorkspaceSnapshotPersistsAcrossReopenAndDeletesWithThread(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.json")
	st, err := store.NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "demo", WorkspacePath: t.TempDir(), DefaultTarget: model.TargetLocal})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron"})
	if err != nil {
		t.Fatal(err)
	}
	meta := model.WorkspaceSnapshot{
		ID:        store.NewWorkspaceSnapshotID(),
		ProjectID: proj.ID,
		ThreadID:  th.ID,
		MemberID:  "aaron",
		Title:     "Baseline",
		Note:      "kept",
		TreeSHA:   "abc123",
		FileCount: 2,
		CreatedAt: store.NowISO(),
	}
	if err := st.CreateWorkspaceSnapshot(meta, `{"dir":"/tmp","roots":[]}`); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	st, err = store.NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = st.Close() })
	list := st.ListWorkspaceSnapshots(th.ID)
	if len(list) != 1 || list[0].ID != meta.ID || list[0].Title != "Baseline" || list[0].Note != "kept" || list[0].FileCount != 2 {
		t.Fatalf("reopened snapshots = %+v", list)
	}
	got, raw, ok := st.GetWorkspaceSnapshot(meta.ID)
	if !ok || got.TreeSHA != "abc123" || raw != `{"dir":"/tmp","roots":[]}` {
		t.Fatalf("reopened snapshot = %+v raw %q ok %v", got, raw, ok)
	}

	if !st.DeleteThread(th.ID) {
		t.Fatal("delete thread failed")
	}
	if list := st.ListWorkspaceSnapshots(th.ID); len(list) != 0 {
		t.Fatalf("snapshots after thread delete = %+v", list)
	}
	if _, _, ok := st.GetWorkspaceSnapshot(meta.ID); ok {
		t.Fatal("snapshot row survived thread delete")
	}
}
