package store

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestStoreMigratesLegacyJSONIntoSQLiteWAL(t *testing.T) {
	dir := t.TempDir()
	statePath := filepath.Join(dir, "state.json")
	legacy := map[string]any{
		"projects": map[string]any{"p1": map[string]any{"id": "p1", "name": "Repo"}},
		"threads": map[string]any{
			"t1": map[string]any{"id": "t1", "projectId": "p1", "title": "old", "status": "running"},
			"t2": map[string]any{"id": "t2", "projectId": "p1", "title": "approval", "status": "awaiting_approval"},
		},
		"messages": map[string]any{
			"t1": []any{map[string]any{"id": "m1", "threadId": "t1", "role": "user", "content": "hello"}},
		},
	}
	raw, _ := json.Marshal(legacy)
	if err := os.WriteFile(statePath, raw, 0o600); err != nil {
		t.Fatal(err)
	}

	st, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	if got := st.ListMessages("t1"); len(got) != 1 || got[0].Content != "hello" {
		t.Fatalf("legacy messages must survive the migration, got %+v", got)
	}
	if _, err := os.Stat(filepath.Join(dir, "state.db")); err != nil {
		t.Fatalf("expected SQLite state.db created: %v", err)
	}
	if _, err := os.Stat(statePath + ".migrated"); err != nil {
		t.Fatalf("expected legacy state.json preserved as .migrated backup: %v", err)
	}

	if n := st.ResetInterruptedThreads(); n != 1 {
		t.Fatalf("expected only the running thread reset, got %d", n)
	}
	if th, _ := st.GetThread("t1"); th.Status != model.ThreadError || th.UnreadCount != 1 {
		t.Fatalf("expected an unread failed thread after reset, got %+v", th)
	}
	if th, _ := st.GetThread("t2"); th.Status != model.ThreadAwaitingApproval {
		t.Fatalf("a local action waiting on approval runs no turn and must stay actionable, got %+v", th)
	}
	if got := st.ListMessages("t1"); len(got) != 2 || got[1].Role != "assistant" || !strings.Contains(got[1].Content, "중단") {
		t.Fatalf("expected a note explaining the interruption, got %+v", got)
	}

	if _, err := st.AppendMessage(model.Message{ThreadID: "t1", Role: "assistant", Content: "world"}); err != nil {
		t.Fatal(err)
	}
	reopened, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	if got := reopened.ListMessages("t1"); len(got) != 3 || got[2].Content != "world" {
		t.Fatalf("messages must reload from SQLite, got %+v", got)
	}

	if !reopened.DeleteThread("t1") {
		t.Fatal("delete thread failed")
	}
	reopened2, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened2.Close()
	if got := reopened2.ListMessages("t1"); len(got) != 0 {
		t.Fatalf("deleting a thread must remove its persisted messages, got %+v", got)
	}
}

func TestStoreFailsClosedOnCorruptLegacyJSON(t *testing.T) {
	dir := t.TempDir()
	statePath := filepath.Join(dir, "state.json")
	if err := os.WriteFile(statePath, []byte("{corrupt json"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := NewStore(statePath); err == nil {
		t.Fatal("expected NewStore to fail closed on corrupt legacy state.json instead of wiping state")
	}
}

func TestApprovalsSurfaceOnRunningThreadAndExactActionKindScope(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	proj, _ := st.CreateProject(model.Project{Name: "Repo"})
	idle, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, Title: "local action"})
	running, _ := st.CreateThread(model.Thread{ProjectID: proj.ID, Title: "turn"})
	if _, err := st.UpdateThread(running.ID, func(th *model.Thread) { th.Status = model.ThreadRunning }); err != nil {
		t.Fatal(err)
	}

	local, _ := st.CreateApproval(model.Approval{ThreadID: idle.ID, ActionKind: "send_customer_message", Title: "send"})
	inTurn, _ := st.CreateApproval(model.Approval{ThreadID: running.ID, ActionKind: "command", Title: "rm -rf build"})
	if th, _ := st.GetThread(idle.ID); th.Status != model.ThreadAwaitingApproval {
		t.Fatalf("a local action that waits on approval marks its thread, got %q", th.Status)
	}
	if th, _ := st.GetThread(running.ID); th.Status != model.ThreadAwaitingApproval {
		t.Fatalf("an approval inside a running turn must transition thread to awaiting_approval, got %q", th.Status)
	}

	if _, err := st.DecideApproval(inTurn.ID, model.ApprovalAllowOnce, "aaron"); err != nil {
		t.Fatal(err)
	}
	if th, _ := st.GetThread(running.ID); th.Status != model.ThreadIdle {
		t.Fatalf("deciding an approval clears awaiting_approval to idle in store, got %q", th.Status)
	}
	if _, err := st.DecideApproval(local.ID, model.ApprovalDenied, "aaron"); err != nil {
		t.Fatal(err)
	}
	if th, _ := st.GetThread(idle.ID); th.Status != model.ThreadIdle {
		t.Fatalf("deciding a local action frees its thread, got %q", th.Status)
	}

	// HasThreadWideApproval must match exact actionKind only (tool_execution does not grant other kinds).
	toolApr, _ := st.CreateApproval(model.Approval{ThreadID: running.ID, ActionKind: "tool_execution", Title: "Run tool"})
	if _, err := st.DecideApproval(toolApr.ID, model.ApprovalAllowThread, "aaron"); err != nil {
		t.Fatal(err)
	}
	if !st.HasThreadWideApproval(running.ID, "tool_execution") {
		t.Fatal("expected exact actionKind tool_execution to match")
	}
	if st.HasThreadWideApproval(running.ID, "command") {
		t.Fatal("tool_execution thread-wide approval must not match arbitrary other action kind")
	}

	// Tight-loop ID generation must not collide.
	seen := make(map[string]bool, 500)
	for i := 0; i < 500; i++ {
		id := NewThreadID()
		if seen[id] {
			t.Fatalf("duplicate thread ID generated: %s", id)
		}
		seen[id] = true
	}
}

func TestDecideApprovalUpdatesOnlyAffectedMessageRow(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	proj, _ := st.CreateProject(model.Project{Name: "Repo"})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID})
	apr, _ := st.CreateApproval(model.Approval{ThreadID: th.ID, ActionKind: "command", Title: "ls"})
	m1, _ := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: "first"})
	m2, _ := st.AppendMessage(model.Message{
		ThreadID: th.ID,
		Role:     "assistant",
		Content:  "need approval",
		Blocks: []model.TurnBlock{
			{ID: "blk-1", Kind: model.BlockLocalApproval, ApprovalID: apr.ID, Status: "pending"},
		},
	})
	m3, _ := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: "third"})

	if _, err := st.DecideApproval(apr.ID, model.ApprovalAllowOnce, "aaron"); err != nil {
		t.Fatal(err)
	}
	reloaded, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer reloaded.Close()
	msgs := reloaded.ListMessages(th.ID)
	if len(msgs) != 3 || msgs[0].ID != m1.ID || msgs[1].ID != m2.ID || msgs[2].ID != m3.ID {
		t.Fatalf("unexpected messages after DecideApproval: %+v", msgs)
	}
	if len(msgs[1].Blocks) != 1 || msgs[1].Blocks[0].Status != string(model.ApprovalAllowOnce) {
		t.Fatalf("expected updated block status allow_once, got %+v", msgs[1].Blocks)
	}
}

func TestTruncateMessagesDropsTheMessageAndEverythingAfter(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	proj, _ := st.CreateProject(model.Project{Name: "Repo"})
	th, _ := st.CreateThread(model.Thread{ProjectID: proj.ID})
	var ids []string
	for _, content := range []string{"first", "reply 1", "second", "reply 2"} {
		role := "user"
		if strings.HasPrefix(content, "reply") {
			role = "assistant"
		}
		msg, err := st.AppendMessage(model.Message{ThreadID: th.ID, Role: role, Content: content})
		if err != nil {
			t.Fatal(err)
		}
		ids = append(ids, msg.ID)
	}

	if got, err := st.GetMessage(th.ID, ids[2]); err != nil || got.Content != "second" {
		t.Fatalf("expected the second request, got %+v %v", got, err)
	}
	removed, err := st.TruncateMessages(th.ID, ids[2])
	if err != nil {
		t.Fatal(err)
	}
	if len(removed) != 2 || removed[0].Content != "second" || removed[1].Content != "reply 2" {
		t.Fatalf("expected the edited request and its reply removed, got %+v", removed)
	}
	if left := st.ListMessages(th.ID); len(left) != 2 || left[1].Content != "reply 1" {
		t.Fatalf("expected the conversation before the edit kept, got %+v", left)
	}
	if _, err := st.TruncateMessages(th.ID, "missing"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("an unknown message must be reported, got %v", err)
	}

	reopened, err := NewStore(st.filePath)
	if err != nil {
		t.Fatal(err)
	}
	if left := reopened.ListMessages(th.ID); len(left) != 2 {
		t.Fatalf("the truncation must be saved, got %+v", left)
	}
	updatedTh, err := reopened.GetThread(th.ID)
	if err != nil {
		t.Fatal(err)
	}
	if updatedTh.MessageRevision == 0 {
		t.Fatalf("expected TruncateMessages to bump MessageRevision, got %d", updatedTh.MessageRevision)
	}
}

// Each change to the workspace closes the channel the store handed out before it, so whoever follows the
// workspace wakes once per change. A change that did not happen wakes no one.
func TestStoreSignalsEachChangeToWhoeverWaits(t *testing.T) {
	st, err := NewStore("")
	if err != nil {
		t.Fatal(err)
	}
	signaled := func(ch <-chan struct{}) bool {
		select {
		case <-ch:
			return true
		default:
			return false
		}
	}

	before := st.Changed()
	if signaled(before) {
		t.Fatal("nothing changed yet")
	}
	project, err := st.CreateProject(model.Project{Name: "Repo"})
	if err != nil {
		t.Fatal(err)
	}
	if !signaled(before) {
		t.Fatal("a new project must signal a change")
	}

	next := st.Changed()
	if signaled(next) {
		t.Fatal("the next channel waits for the next change")
	}
	if _, err := st.MarkThread("missing", func(th *model.Thread) { th.Title = "x" }); err == nil {
		t.Fatal("a missing thread must fail")
	}
	if signaled(next) {
		t.Fatal("a change that did not happen must not signal")
	}
	thread, err := st.CreateThread(model.Thread{ProjectID: project.ID, Title: "작업"})
	if err != nil {
		t.Fatal(err)
	}
	if !signaled(next) {
		t.Fatal("a new thread must signal a change")
	}

	renamed := st.Changed()
	if _, err := st.MarkThread(thread.ID, func(th *model.Thread) { th.Title = "새 이름" }); err != nil {
		t.Fatal(err)
	}
	if !signaled(renamed) {
		t.Fatal("a renamed thread must signal a change")
	}
}

func TestEnsureChatsProjectTakesTheOldestEarlierDefaultOnce(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	fresh := model.Project{MemberID: "aaron", Name: "대화", Kind: model.ProjectChats, WorkspacePath: "/data/workspaces/aaron/chats"}
	newer, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "Local Mac", WorkspacePath: "/w/newer", CreatedAt: "2026-11-20T00:00:00Z"})
	older, _ := st.CreateProject(model.Project{MemberID: "aaron", Name: "Workspace", WorkspacePath: "/w/older", CreatedAt: "2026-11-01T00:00:00Z"})
	_, _ = st.CreateProject(model.Project{MemberID: "aaron", Name: "morph", WorkspacePath: "/w/morph", CreatedAt: "2026-10-01T00:00:00Z"})

	got, err := st.EnsureChatsProject("aaron", fresh)
	if err != nil {
		t.Fatal(err)
	}
	if got.ID != older.ID || got.Kind != model.ProjectChats || got.WorkspacePath != "/w/older" {
		t.Fatalf("the oldest earlier default holds the conversations as it was, got %+v", got)
	}
	again, _ := st.EnsureChatsProject("aaron", fresh)
	if again.ID != older.ID {
		t.Fatalf("a member has one conversations project, got %+v", again)
	}
	if p, _ := st.GetProject(newer.ID); p.Kind != model.ProjectFolder {
		t.Fatal("the newer default stays a folder project")
	}

	made, err := st.EnsureChatsProject("ethan", model.Project{MemberID: "ethan", Name: "대화", Kind: model.ProjectChats, WorkspacePath: "/data/workspaces/ethan/chats"})
	if err != nil || made.ID == "" || made.Kind != model.ProjectChats || made.WorkspacePath != "/data/workspaces/ethan/chats" {
		t.Fatalf("a member without an earlier default gets a new conversations project, got %+v %v", made, err)
	}
	if got := st.ListProjects("ethan"); len(got) != 1 || got[0].ID != made.ID {
		t.Fatalf("ethan's projects are his conversations only, got %+v", got)
	}
}

func TestWriteFileAtomicLeavesNoTempFilesAndKeepsPermissions(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "state.json")
	for i := 0; i < 3; i++ {
		if err := writeFileAtomic(path, []byte("{}")); err != nil {
			t.Fatal(err)
		}
	}
	info, err := os.Stat(path)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected a 0600 file, got %v %v", info, err)
	}
	if err := writeFileAtomic(filepath.Join(dir, "missing", "x.json"), []byte("{}")); err == nil {
		t.Fatal("expected an error writing into a missing folder")
	}

	done := make(chan error, 8)
	for i := 0; i < 8; i++ {
		go func(n int) {
			done <- writeFileAtomic(path, []byte(strings.Repeat("x", 1000*(n+1))))
		}(i)
	}
	for i := 0; i < 8; i++ {
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	}
	data, _ := os.ReadFile(path)
	if len(data) == 0 || len(data)%1000 != 0 || strings.Trim(string(data), "x") != "" {
		t.Fatalf("file holds a torn write of %d bytes", len(data))
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 || entries[0].Name() != "state.json" {
		t.Fatalf("temp files left behind: %d entries", len(entries))
	}
}

func TestUpdateProjectStampsTimeAndSavesScripts(t *testing.T) {
	statePath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateProject(model.Project{ID: "p1", Name: "Repo"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.UpdateProject("missing", func(*model.Project) {}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}
	updated, err := st.UpdateProject("p1", func(p *model.Project) {
		p.UpdatedAt = "2000-01-01T00:00:00Z"
		p.Scripts = []model.ProjectScript{{ID: "s1", Name: "Test", Command: "go test ./...", Kind: "test"}}
	})
	if err != nil {
		t.Fatal(err)
	}
	if updated.UpdatedAt == "2000-01-01T00:00:00Z" {
		t.Fatal("UpdateProject must stamp the time")
	}
	_ = st.Close()
	reopened, err := NewStore(statePath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	got, _ := reopened.GetProject("p1")
	if len(got.Scripts) != 1 || got.Scripts[0].Command != "go test ./..." {
		t.Fatalf("scripts must persist, got %+v", got.Scripts)
	}
}

func TestListMessagesPaginated(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	_, _ = st.CreateProject(model.Project{ID: "p1", Name: "Repo"})
	_, _ = st.CreateThread(model.Thread{ID: "t1", ProjectID: "p1"})
	for _, id := range []string{"m1", "m2", "m3", "m4", "m5"} {
		if _, err := st.AppendMessage(model.Message{ID: id, ThreadID: "t1", Role: "user"}); err != nil {
			t.Fatal(err)
		}
	}
	ids := func(msgs []model.Message) string {
		out := []string{}
		for _, m := range msgs {
			out = append(out, m.ID)
		}
		return strings.Join(out, ",")
	}
	cases := []struct {
		before  string
		limit   int
		want    string
		hasMore bool
	}{
		{"", 0, "m1,m2,m3,m4,m5", false},
		{"", 2, "m4,m5", true},
		{"m4", 2, "m2,m3", true},
		{"m3", 2, "m1,m2", false},
		{"m3", 10, "m1,m2", false},
		{"m1", 2, "", false},
		{"unknown", 2, "", false},
		{"", 10, "m1,m2,m3,m4,m5", false},
	}
	for _, c := range cases {
		msgs, hasMore, total, invalidated := st.ListMessagesPaginated("t1", c.before, c.limit)
		wantInvalidated := c.before == "unknown"
		if ids(msgs) != c.want || hasMore != c.hasMore || total != 5 || invalidated != wantInvalidated {
			t.Fatalf("before=%q limit=%d: got %q hasMore=%v total=%d invalidated=%v", c.before, c.limit, ids(msgs), hasMore, total, invalidated)
		}
	}
	if msgs, hasMore, total, invalidated := st.ListMessagesPaginated("none", "", 3); len(msgs) != 0 || hasMore || total != 0 || invalidated {
		t.Fatalf("unknown thread: %v %v %d %v", msgs, hasMore, total, invalidated)
	}
}

func TestUpdateMessagePersistsRevisionWithoutReordering(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		if st != nil {
			st.Close()
		}
	}()
	_, _ = st.CreateProject(model.Project{ID: "p1", MemberID: "member", Name: "Repo"})
	_, _ = st.CreateThread(model.Thread{ID: "t1", ProjectID: "p1", MemberID: "member"})
	for _, id := range []string{"older", "newer"} {
		if _, err := st.AppendMessage(model.Message{ID: id, ThreadID: "t1", Role: "assistant", CreatedAt: "2025-01-01T00:00:00Z"}); err != nil {
			t.Fatal(err)
		}
	}
	before, _ := st.GetThread("t1")
	changed := st.ChangedForMember("member")
	for _, checkpoint := range []string{"first", "second"} {
		if _, err := st.UpdateMessage("t1", "older", func(m *model.Message) {
			m.CheckpointID = checkpoint
			m.FileChanges = []model.GitFileChange{{Path: "edited.txt"}}
		}); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case <-changed:
	default:
		t.Fatal("workspace subscribers were not notified")
	}
	check := func() {
		t.Helper()
		after, err := st.GetThread("t1")
		if err != nil || after.MessageRevision != before.MessageRevision+2 || after.UpdatedAt != before.UpdatedAt {
			t.Fatalf("thread revision = %d, updatedAt = %q, err = %v", after.MessageRevision, after.UpdatedAt, err)
		}
		msgs, hasMore, total, invalidated := st.ListMessagesPaginated("t1", "newer", 1)
		if len(msgs) != 1 || hasMore || total != 2 || invalidated || msgs[0].ID != "older" ||
			msgs[0].CreatedAt != "2025-01-01T00:00:00Z" || msgs[0].CheckpointID != "second" || len(msgs[0].FileChanges) != 1 {
			t.Fatalf("unexpected message page: %+v, %v, %d, %v", msgs, hasMore, total, invalidated)
		}
	}
	check()
	st.Close()
	st, err = NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	check()
}
func TestLazyMessageCacheEvictionAndReload(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Repo"})
	if err != nil {
		t.Fatal(err)
	}
	const totalThreads = 36
	for i := 0; i < totalThreads; i++ {
		tid := fmt.Sprintf("th-%02d", i)
		if _, err := st.CreateThread(model.Thread{ID: tid, ProjectID: proj.ID, MemberID: "aaron", Title: tid}); err != nil {
			t.Fatal(err)
		}
		for j := 0; j < 3; j++ {
			if _, err := st.AppendMessage(model.Message{
				ID:       fmt.Sprintf("%s-m%d", tid, j),
				ThreadID: tid,
				Role:     "user",
				Content:  fmt.Sprintf("payload %s #%d", tid, j),
			}); err != nil {
				t.Fatal(err)
			}
		}
	}
	if cached := st.CachedMessageThreadCount(); cached > defaultMaxCachedMessageThreads {
		t.Fatalf("expected bounded message cache <= %d, got %d", defaultMaxCachedMessageThreads, cached)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()

	// Startup must NOT eagerly load every historical thread's messages into RAM.
	if cached := reopened.CachedMessageThreadCount(); cached != 0 {
		t.Fatalf("expected 0 eagerly loaded message threads on startup, got %d", cached)
	}

	// Appending to a cold thread must preserve sequence numbers and existing messages.
	if _, err := reopened.AppendMessage(model.Message{
		ID:       "th-00-m3",
		ThreadID: "th-00",
		Role:     "assistant",
		Content:  "appended while cold",
	}); err != nil {
		t.Fatal(err)
	}
	got0 := reopened.ListMessages("th-00")
	if len(got0) != 4 || got0[3].ID != "th-00-m3" {
		t.Fatalf("cold append lost messages: got len=%d last=%+v", len(got0), got0)
	}

	// Reading all threads keeps cache bounded while returning accurate data for every thread.
	for i := 0; i < totalThreads; i++ {
		tid := fmt.Sprintf("th-%02d", i)
		msgs, hasMore, total, invalidated := reopened.ListMessagesPaginated(tid, "", 2)
		wantTotal := 3
		if i == 0 {
			wantTotal = 4
		}
		if len(msgs) != 2 || !hasMore || total != wantTotal || invalidated {
			t.Fatalf("thread %s paginated mismatch: len=%d hasMore=%v total=%d", tid, len(msgs), hasMore, total)
		}
	}
	if cached := reopened.CachedMessageThreadCount(); cached > defaultMaxCachedMessageThreads {
		t.Fatalf("cache grew past bound after full scan: %d > %d", cached, defaultMaxCachedMessageThreads)
	}

	// Truncating a cold (evicted) thread works cleanly and persists to SQLite.
	removed, err := reopened.TruncateMessages("th-00", "th-00-m2")
	if err != nil {
		t.Fatalf("truncate cold thread: %v", err)
	}
	if len(removed) != 2 {
		t.Fatalf("expected 2 removed messages, got %d", len(removed))
	}
	if left := reopened.ListMessages("th-00"); len(left) != 2 {
		t.Fatalf("expected 2 remaining messages after truncate, got %d", len(left))
	}
}

func TestStoreNormalizesAccessModeOnWriteAndReload(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "morph"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{
		MemberID:   "aaron",
		ProjectID:  proj.ID,
		Title:      "alias create",
		AccessMode: model.AccessMode("full"),
	})
	if err != nil {
		t.Fatal(err)
	}
	if th.AccessMode != model.AccessFullAccess {
		t.Fatalf("CreateThread accessMode = %q, want %q", th.AccessMode, model.AccessFullAccess)
	}

	patched, err := st.MarkThread(th.ID, func(t *model.Thread) {
		t.AccessMode = model.AccessMode("bogus_mode")
	})
	if err != nil {
		t.Fatal(err)
	}
	if patched.AccessMode != model.AccessDefaultPermissions {
		t.Fatalf("MarkThread accessMode = %q, want %q", patched.AccessMode, model.AccessDefaultPermissions)
	}

	// Simulate an already-persisted legacy row with raw accessMode "full" in SQLite.
	if _, err := st.db.Exec(
		`UPDATE threads SET payload = json_set(payload, '$.accessMode', 'full') WHERE id = ?`,
		th.ID,
	); err != nil {
		t.Fatalf("seed legacy accessMode: %v", err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	loaded, err := reopened.GetThread(th.ID)
	if err != nil {
		t.Fatalf("thread %s missing after reload: %v", th.ID, err)
	}
	if loaded.AccessMode != model.AccessFullAccess {
		t.Fatalf("reloaded accessMode = %q, want %q", loaded.AccessMode, model.AccessFullAccess)
	}
}

func BenchmarkStoreAppendMessageDisk(b *testing.B) {
	st, err := NewStore(filepath.Join(b.TempDir(), "bench.db"))
	if err != nil {
		b.Fatal(err)
	}
	defer st.Close()
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "Bench", WorkspacePath: "/tmp/bench"})
	if err != nil {
		b.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{MemberID: "aaron", ProjectID: proj.ID, Title: "Bench"})
	if err != nil {
		b.Fatal(err)
	}
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if _, err := st.AppendMessage(model.Message{
			ThreadID: th.ID,
			Role:     "assistant",
			Content:  "Benchmark message payload for SQLite WAL durability throughput measurement.",
		}); err != nil {
			b.Fatal(err)
		}
	}
}
