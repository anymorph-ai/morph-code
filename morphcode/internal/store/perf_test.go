package store

import (
	"fmt"
	"path/filepath"
	"slices"
	"sync"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestReadOnlyWALPoolAndConcurrentMessageReads(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "state.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	if !st.HasReadPool() {
		t.Fatal("expected dedicated read-only WAL pool for file-backed SQLite store")
	}

	// Verify read pool enforces query_only = ON.
	var queryOnly int
	if err := st.readDB.QueryRow("PRAGMA query_only;").Scan(&queryOnly); err != nil {
		t.Fatalf("PRAGMA query_only on readDB: %v", err)
	}
	if queryOnly != 1 {
		t.Fatalf("expected readDB PRAGMA query_only=1, got %d", queryOnly)
	}

	// :memory: store must gracefully skip readDB without failing.
	memSt, err := NewStore("")
	if err != nil {
		t.Fatalf("NewStore(:memory:): %v", err)
	}
	if memSt.HasReadPool() {
		t.Fatal("expected :memory: store not to open separate readDB pool")
	}
	_ = memSt.Close()

	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Perf"})
	if err != nil {
		t.Fatal(err)
	}
	const numThreads = 16
	const initialMsgs = 25
	for i := 0; i < numThreads; i++ {
		tid := fmt.Sprintf("th-%02d", i)
		if _, err := st.CreateThread(model.Thread{ID: tid, ProjectID: proj.ID, MemberID: "aaron", Title: tid}); err != nil {
			t.Fatal(err)
		}
		for j := 0; j < initialMsgs; j++ {
			if _, err := st.AppendMessage(model.Message{
				ID:       fmt.Sprintf("%s-m%02d", tid, j),
				ThreadID: tid,
				Role:     "user",
				Content:  fmt.Sprintf("msg %s %d", tid, j),
			}); err != nil {
				t.Fatal(err)
			}
		}
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	// Reopen so all threads start cold (0 cached).
	reopened, err := NewStore(dbPath)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer reopened.Close()
	if !reopened.HasReadPool() {
		t.Fatal("expected read pool active after reopen")
	}
	if got := reopened.CachedMessageThreadCount(); got != 0 {
		t.Fatalf("expected 0 cached threads on cold reopen, got %d", got)
	}

	// Fan out concurrent cold reads (same thread for singleflight + different threads for WAL parallelism)
	// alongside concurrent appends and in-place message updates.
	var wg sync.WaitGroup
	errCh := make(chan error, 64)

	// 24 concurrent readers across cold threads.
	for r := 0; r < 24; r++ {
		r := r
		wg.Add(1)
		go func() {
			defer wg.Done()
			for step := 0; step < 30; step++ {
				tid := fmt.Sprintf("th-%02d", (r+step)%numThreads)
				msgs, hasMore, total, invalidated := reopened.ListMessagesPaginated(tid, "", 10)
				if invalidated {
					errCh <- fmt.Errorf("unexpected cursorInvalidated on %s", tid)
					return
				}
				if total < initialMsgs || len(msgs) != 10 || !hasMore {
					errCh <- fmt.Errorf("thread %s bad window: len=%d hasMore=%v total=%d", tid, len(msgs), hasMore, total)
					return
				}
				count, lastID := reopened.MessageSummary(tid)
				if count < initialMsgs || lastID == "" {
					errCh <- fmt.Errorf("thread %s bad summary: count=%d last=%q", tid, count, lastID)
					return
				}
			}
		}()
	}

	// 4 concurrent writers appending & updating messages while cold reads run.
	for w := 0; w < 4; w++ {
		tid := fmt.Sprintf("th-%02d", w)
		wg.Add(1)
		go func(threadID string) {
			defer wg.Done()
			for k := 0; k < 5; k++ {
				msg, err := reopened.AppendMessage(model.Message{
					ID:       fmt.Sprintf("%s-extra-%d", threadID, k),
					ThreadID: threadID,
					Role:     "assistant",
					Content:  fmt.Sprintf("extra %d", k),
				})
				if err != nil {
					errCh <- fmt.Errorf("append %s: %w", threadID, err)
					return
				}
				if _, err := reopened.UpdateMessage(threadID, msg.ID, func(m *model.Message) {
					m.Content += " (edited)"
				}); err != nil {
					errCh <- fmt.Errorf("update %s: %w", threadID, err)
					return
				}
			}
		}(tid)
	}

	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatal(err)
	}

	// Verify final state of written threads is never overwritten by a stale cold read.
	for w := 0; w < 4; w++ {
		tid := fmt.Sprintf("th-%02d", w)
		all := reopened.ListMessages(tid)
		if len(all) != initialMsgs+5 {
			t.Fatalf("thread %s expected %d messages after concurrent writes, got %d", tid, initialMsgs+5, len(all))
		}
		if last := all[len(all)-1]; last.ID != fmt.Sprintf("%s-extra-4", tid) || last.Content != "extra 4 (edited)" {
			t.Fatalf("thread %s last message mismatch: %+v", tid, last)
		}
	}
}

func TestMessageLRUCacheExpandedTo128AndWindowing(t *testing.T) {
	if defaultMaxCachedMessageThreads != 128 {
		t.Fatalf("expected defaultMaxCachedMessageThreads=128, got %d", defaultMaxCachedMessageThreads)
	}
	dbPath := filepath.Join(t.TempDir(), "lru.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Repo"})
	if err != nil {
		t.Fatal(err)
	}

	// Populate 140 threads (exceeding 128 LRU cap).
	const totalThreads = 140
	for i := 0; i < totalThreads; i++ {
		tid := fmt.Sprintf("t-%03d", i)
		if _, err := st.CreateThread(model.Thread{ID: tid, ProjectID: proj.ID, MemberID: "aaron", Title: tid}); err != nil {
			t.Fatal(err)
		}
		if _, err := st.AppendMessage(model.Message{ID: tid + "-m0", ThreadID: tid, Role: "user", Content: "hi"}); err != nil {
			t.Fatal(err)
		}
	}
	if got := st.CachedMessageThreadCount(); got != 128 {
		t.Fatalf("expected LRU cache capped at 128 threads, got %d", got)
	}

	// Build a multi-message thread and verify paginated windowing + ListMessagesAfter.
	for j := 1; j <= 9; j++ {
		if _, err := st.AppendMessage(model.Message{
			ID:       fmt.Sprintf("t-000-m%d", j),
			ThreadID: "t-000",
			Role:     "assistant",
			Content:  fmt.Sprintf("msg %d", j),
		}); err != nil {
			t.Fatal(err)
		}
	}

	page, hasMore, total, invalidated := st.ListMessagesPaginated("t-000", "", 3)
	if invalidated || !hasMore || total != 10 || len(page) != 3 {
		t.Fatalf("tail page mismatch: len=%d hasMore=%v total=%d inv=%v", len(page), hasMore, total, invalidated)
	}
	if page[0].ID != "t-000-m7" || page[2].ID != "t-000-m9" {
		t.Fatalf("unexpected tail page IDs: %+v", page)
	}

	older, hasMore, total, invalidated := st.ListMessagesPaginated("t-000", "t-000-m7", 4)
	if invalidated || !hasMore || total != 10 || len(older) != 4 || older[0].ID != "t-000-m3" || older[3].ID != "t-000-m6" {
		t.Fatalf("older page mismatch: len=%d hasMore=%v total=%d inv=%v ids=%v", len(older), hasMore, total, invalidated, older)
	}

	// Delta cursor: strictly after t-000-m7 -> [m8, m9].
	delta, dTotal, found := st.ListMessagesAfter("t-000", "t-000-m7")
	if !found || dTotal != 10 || len(delta) != 2 || delta[0].ID != "t-000-m8" || delta[1].ID != "t-000-m9" {
		t.Fatalf("after m7 mismatch: found=%v total=%d delta=%+v", found, dTotal, delta)
	}

	// Delta cursor at very end -> non-nil empty slice, found=true.
	tailDelta, dTotal, found := st.ListMessagesAfter("t-000", "t-000-m9")
	if !found || dTotal != 10 || tailDelta == nil || len(tailDelta) != 0 {
		t.Fatalf("after last msg mismatch: found=%v total=%d delta=%#v", found, dTotal, tailDelta)
	}

	// Delta cursor missing -> found=false.
	missingDelta, dTotal, found := st.ListMessagesAfter("t-000", "nonexistent")
	if found || dTotal != 10 || missingDelta != nil {
		t.Fatalf("missing after cursor mismatch: found=%v total=%d delta=%#v", found, dTotal, missingDelta)
	}
}

func TestEnsureChatsProjectAndChangedForMemberConcurrentRLockFastPath(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "chats.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	fresh := model.Project{Name: "Chats", WorkspacePath: "/tmp/chats"}
	first, err := st.EnsureChatsProject("aaron", fresh)
	if err != nil {
		t.Fatal(err)
	}

	// Concurrent EnsureChatsProject and ChangedForMember calls should all observe the same chats project
	// cleanly via the RLock fast path.
	var wg sync.WaitGroup
	for i := 0; i < 16; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for j := 0; j < 20; j++ {
				p, err := st.EnsureChatsProject("aaron", fresh)
				if err != nil || p.ID != first.ID {
					t.Errorf("EnsureChatsProject mismatch: got %+v err=%v want %s", p, err, first.ID)
					return
				}
				if ch := st.ChangedForMember("aaron"); ch == nil {
					t.Errorf("ChangedForMember returned nil")
					return
				}
			}
		}()
	}
	wg.Wait()
}

func TestThreadGroupsMemoryMirrorAndInvalidation(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "tg.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Repo"})
	if err != nil {
		t.Fatal(err)
	}
	t1, _ := st.CreateThread(model.Thread{ID: "t1", ProjectID: proj.ID, MemberID: "aaron", Title: "One"})
	t2, _ := st.CreateThread(model.Thread{ID: "t2", ProjectID: proj.ID, MemberID: "aaron", Title: "Two"})
	t3, _ := st.CreateThread(model.Thread{ID: "t3", ProjectID: proj.ID, MemberID: "aaron", Title: "Three"})

	mGen0, gGen0 := st.ThreadGroupsGeneration("aaron")
	gA, err := st.CreateThreadGroup(model.ThreadGroup{MemberID: "aaron", Name: "Alpha", SortOrder: 2, ThreadIDs: []string{t1.ID, t2.ID}})
	if err != nil {
		t.Fatal(err)
	}
	mGen1, _ := st.ThreadGroupsGeneration("aaron")
	if mGen1 <= mGen0 {
		t.Fatalf("expected member thread-group gen to increment on create: %d -> %d", mGen0, mGen1)
	}

	gB, err := st.CreateThreadGroup(model.ThreadGroup{MemberID: "aaron", Name: "Beta", SortOrder: 1})
	if err != nil {
		t.Fatal(err)
	}

	// Move t2 from Alpha -> Beta; verify Alpha drops t2 and Beta gains t2 in memory mirror.
	if _, err := st.AssignThreadToGroup(gB.ID, t2.ID, "2026-01-01T00:00:02Z"); err != nil {
		t.Fatal(err)
	}
	if _, err := st.AssignThreadToGroup(gB.ID, t3.ID, "2026-01-01T00:00:01Z"); err != nil {
		t.Fatal(err)
	}

	list, err := st.ListThreadGroups("aaron")
	if err != nil || len(list) != 2 {
		t.Fatalf("ListThreadGroups: %+v err=%v", list, err)
	}
	// Sorted by SortOrder ASC: Beta (1) before Alpha (2).
	// Beta members sorted by addedAt ASC: t3 (..01Z) before t2 (..02Z).
	if list[0].ID != gB.ID || !slices.Equal(list[0].ThreadIDs, []string{t3.ID, t2.ID}) {
		t.Fatalf("unexpected first group: %+v", list[0])
	}
	if list[1].ID != gA.ID || !slices.Equal(list[1].ThreadIDs, []string{t1.ID}) {
		t.Fatalf("unexpected second group: %+v", list[1])
	}

	// Deleting thread t3 drops it from Beta's mirror and bumps global thread-group gen.
	if !st.DeleteThread(t3.ID) {
		t.Fatal("DeleteThread(t3) failed")
	}
	_, gGen1 := st.ThreadGroupsGeneration("aaron")
	if gGen1 <= gGen0 {
		t.Fatalf("expected global thread-group gen to advance on DeleteThread: %d -> %d", gGen0, gGen1)
	}
	gotB, err := st.GetThreadGroup(gB.ID)
	if err != nil || !slices.Equal(gotB.ThreadIDs, []string{t2.ID}) {
		t.Fatalf("expected t3 dropped from Beta mirror: %+v err=%v", gotB, err)
	}

	// Update metadata and remove remaining thread from Beta.
	if _, err := st.UpdateThreadGroup(model.ThreadGroup{ID: gB.ID, Name: "Beta Renamed", SortOrder: 5, Collapsed: true}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.RemoveThreadFromGroup(gB.ID, t2.ID); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	// Reopen and verify mirror hydrates identically from SQLite.
	reopened, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()
	list2, err := reopened.ListThreadGroups("aaron")
	if err != nil || len(list2) != 2 {
		t.Fatalf("reopened ListThreadGroups: %+v err=%v", list2, err)
	}
	// Now Alpha (sortOrder=2) comes before Beta Renamed (sortOrder=5).
	if list2[0].ID != gA.ID || !slices.Equal(list2[0].ThreadIDs, []string{t1.ID}) {
		t.Fatalf("reopened first group mismatch: %+v", list2[0])
	}
	if list2[1].ID != gB.ID || list2[1].Name != "Beta Renamed" || !list2[1].Collapsed || len(list2[1].ThreadIDs) != 0 {
		t.Fatalf("reopened second group mismatch: %+v", list2[1])
	}
}

func TestStoreStateGenerationsAdvanceOnMutations(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "gen.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	a0, g0 := st.StateGeneration("alice")
	b0, _ := st.StateGeneration("bob")

	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "alice", Name: "AliceProj"})
	if err != nil {
		t.Fatal(err)
	}
	a1, _ := st.StateGeneration("alice")
	b1, _ := st.StateGeneration("bob")
	if a1 <= a0 {
		t.Fatalf("alice memberGen should advance on CreateProject: %d -> %d", a0, a1)
	}
	if b1 != b0 {
		t.Fatalf("bob memberGen should not change on alice CreateProject: %d -> %d", b0, b1)
	}

	th, err := st.CreateThread(model.Thread{ID: "t1", ProjectID: proj.ID, MemberID: "alice", Title: "T1"})
	if err != nil {
		t.Fatal(err)
	}
	rev0 := st.ThreadRevision(th.ID)
	if _, err := st.MarkThread(th.ID, func(t *model.Thread) { t.Title = "Renamed" }); err != nil {
		t.Fatal(err)
	}
	if rev1 := st.ThreadRevision(th.ID); rev1 <= rev0 {
		t.Fatalf("ThreadRevision must advance on MarkThread: %d -> %d", rev0, rev1)
	}

	// ApprovalRule creation & deletion must advance alice's memberGen.
	aBeforeRule, _ := st.StateGeneration("alice")
	rule, err := st.CreateApprovalRule(model.ApprovalRule{MemberID: "alice", ActionKind: "tool_command", Prefix: "go test"})
	if err != nil {
		t.Fatal(err)
	}
	aAfterCreate, _ := st.StateGeneration("alice")
	if aAfterCreate <= aBeforeRule {
		t.Fatalf("CreateApprovalRule must advance memberGen: %d -> %d", aBeforeRule, aAfterCreate)
	}
	if err := st.DeleteApprovalRule("alice", rule.ID); err != nil {
		t.Fatal(err)
	}
	aAfterDelete, _ := st.StateGeneration("alice")
	if aAfterDelete <= aAfterCreate {
		t.Fatalf("DeleteApprovalRule must advance memberGen: %d -> %d", aAfterCreate, aAfterDelete)
	}

	// NotifyMemberChanged (used by ephemeral questions) must advance memberGen.
	st.NotifyMemberChanged("alice")
	aAfterNotify, _ := st.StateGeneration("alice")
	if aAfterNotify <= aAfterDelete {
		t.Fatalf("NotifyMemberChanged must advance memberGen: %d -> %d", aAfterDelete, aAfterNotify)
	}

	// Global mutation (artifact / delete) advances globalGen.
	if _, err := st.SaveArtifact(model.Artifact{ProjectID: proj.ID, ThreadID: th.ID, MemberID: "alice", Name: "a.png"}); err != nil {
		t.Fatal(err)
	}
	_, g1 := st.StateGeneration("alice")
	if g1 <= g0 {
		t.Fatalf("SaveArtifact must advance globalGen: %d -> %d", g0, g1)
	}
}

func TestMessageSummaryO1ColdMissAndSnapshotReadDB(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "meta.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Meta"})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ID: "t1", ProjectID: proj.ID, MemberID: "aaron", Title: "T1"})
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 12; i++ {
		if _, err := st.AppendMessage(model.Message{
			ID:       fmt.Sprintf("m-%02d", i),
			ThreadID: th.ID,
			Role:     "user",
			Content:  fmt.Sprintf("msg %d", i),
		}); err != nil {
			t.Fatal(err)
		}
	}
	if err := st.CreateWorkspaceSnapshot(model.WorkspaceSnapshot{
		ID:        "snap-1",
		MemberID:  "aaron",
		ProjectID: proj.ID,
		ThreadID:  th.ID,
		Title:     "before",
		CreatedAt: NowISO(),
	}, `{"files":{}}`); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.Close()

	// Verify idx_artifacts_thread exists in SQLite schema.
	var idxName string
	if err := reopened.db.QueryRow("SELECT name FROM sqlite_master WHERE type='index' AND name='idx_artifacts_thread';").Scan(&idxName); err != nil || idxName != "idx_artifacts_thread" {
		t.Fatalf("expected idx_artifacts_thread index, got %q err=%v", idxName, err)
	}

	// Cold MessageSummary must return exact count & lastID via lightweight SQL without loading messages into LRU cache.
	if got := reopened.CachedMessageThreadCount(); got != 0 {
		t.Fatalf("expected 0 cached threads on cold start, got %d", got)
	}
	cnt, lastID := reopened.MessageSummary(th.ID)
	if cnt != 12 || lastID != "m-11" {
		t.Fatalf("cold MessageSummary = (%d, %q), want (12, m-11)", cnt, lastID)
	}
	if got := reopened.CachedMessageThreadCount(); got != 0 {
		t.Fatalf("cold MessageSummary must not unmarshal/populate message cache, got %d cached", got)
	}

	// Mutations keep msgMeta synchronized.
	if _, err := reopened.AppendMessage(model.Message{ID: "m-12", ThreadID: th.ID, Role: "assistant", Content: "next"}); err != nil {
		t.Fatal(err)
	}
	if cnt, lastID = reopened.MessageSummary(th.ID); cnt != 13 || lastID != "m-12" {
		t.Fatalf("after append MessageSummary = (%d, %q), want (13, m-12)", cnt, lastID)
	}
	if _, err := reopened.TruncateMessages(th.ID, "m-10"); err != nil {
		t.Fatal(err)
	}
	if cnt, lastID = reopened.MessageSummary(th.ID); cnt != 10 || lastID != "m-09" {
		t.Fatalf("after truncate MessageSummary = (%d, %q), want (10, m-09)", cnt, lastID)
	}

	// Workspace snapshot reads succeed via readDB pool.
	snaps := reopened.ListWorkspaceSnapshots(th.ID)
	if len(snaps) != 1 || snaps[0].ID != "snap-1" {
		t.Fatalf("ListWorkspaceSnapshots = %+v", snaps)
	}
	gotSnap, ckpJSON, ok := reopened.GetWorkspaceSnapshot("snap-1")
	if !ok || gotSnap.ID != "snap-1" || ckpJSON != `{"files":{}}` {
		t.Fatalf("GetWorkspaceSnapshot = (%+v, %q, %v)", gotSnap, ckpJSON, ok)
	}
}

func TestTrueLRURecencyAndSubagentIsolation(t *testing.T) {
	dbPath := filepath.Join(t.TempDir(), "lru-iso.db")
	st, err := NewStore(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Repo"})
	if err != nil {
		t.Fatal(err)
	}

	// Fill all 128 user message cache slots.
	for i := 0; i < defaultMaxCachedMessageThreads; i++ {
		tid := fmt.Sprintf("u-%03d", i)
		if _, err := st.CreateThread(model.Thread{ID: tid, ProjectID: proj.ID, MemberID: "aaron", Title: tid}); err != nil {
			t.Fatal(err)
		}
		if _, err := st.AppendMessage(model.Message{ID: tid + "-m0", ThreadID: tid, Role: "user", Content: "hi"}); err != nil {
			t.Fatal(err)
		}
	}

	// Read u-000 so true LRU refreshes its recency under RLock.
	if msgs := st.ListMessages("u-000"); len(msgs) != 1 {
		t.Fatalf("expected u-000 message, got %d", len(msgs))
	}

	// Insert u-128: u-001 (oldest untouched) must be evicted while recently-read u-000 stays cached.
	if _, err := st.CreateThread(model.Thread{ID: "u-128", ProjectID: proj.ID, MemberID: "aaron", Title: "u-128"}); err != nil {
		t.Fatal(err)
	}
	if _, err := st.AppendMessage(model.Message{ID: "u-128-m0", ThreadID: "u-128", Role: "user", Content: "hi"}); err != nil {
		t.Fatal(err)
	}
	st.mu.RLock()
	_, u0Cached := st.messages["u-000"]
	_, u1Cached := st.messages["u-001"]
	st.mu.RUnlock()
	if !u0Cached {
		t.Fatal("expected read-refreshed thread u-000 to remain cached under true LRU")
	}
	if u1Cached {
		t.Fatal("expected untouched oldest thread u-001 to be evicted")
	}

	// Snapshot member/any generations and workspace wake channel before creating 130 subagent threads.
	mGen0, gGen0 := st.StateGeneration("aaron")
	anyGen0 := st.AnyGeneration()
	subM0, _ := st.SubagentGeneration("aaron")
	subAny0 := st.AnySubagentGeneration()
	wakeCh := st.ChangedForMember("aaron")

	for i := 0; i < 130; i++ {
		sid := fmt.Sprintf("sub-%03d", i)
		if _, err := st.CreateThread(model.Thread{
			ID:             sid,
			ProjectID:      proj.ID,
			MemberID:       "aaron",
			ParentThreadID: "u-000",
			Kind:           model.ThreadKindSubagent,
			Title:          sid,
		}); err != nil {
			t.Fatal(err)
		}
		m, err := st.AppendMessage(model.Message{ID: sid + "-m0", ThreadID: sid, Role: "assistant", Content: "work"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.UpdateMessage(sid, m.ID, func(msg *model.Message) { msg.Content = "done" }); err != nil {
			t.Fatal(err)
		}
		if _, err := st.MarkThread(sid, func(th *model.Thread) { th.Status = model.ThreadIdle }); err != nil {
			t.Fatal(err)
		}
	}

	// Subagent cache is bounded at 32 and must never evict active user threads from the 128-slot user cache.
	if got := st.CachedSubagentMessageThreadCount(); got != defaultMaxCachedSubagentThreads {
		t.Fatalf("expected subagent cache capped at %d, got %d", defaultMaxCachedSubagentThreads, got)
	}
	if got := st.CachedUserMessageThreadCount(); got != defaultMaxCachedMessageThreads {
		t.Fatalf("expected user cache intact at %d, got %d", defaultMaxCachedMessageThreads, got)
	}
	st.mu.RLock()
	_, u0StillCached := st.messages["u-000"]
	st.mu.RUnlock()
	if !u0StillCached {
		t.Fatal("130 subagents must never evict active user thread u-000")
	}

	// Subagent writes must NOT bump memberGen/globalGen/anyGen or wake ChangedForMember.
	mGen1, gGen1 := st.StateGeneration("aaron")
	if mGen1 != mGen0 || gGen1 != gGen0 || st.AnyGeneration() != anyGen0 {
		t.Fatalf("subagent writes must not bump main generations: member %d->%d global %d->%d any %d->%d",
			mGen0, mGen1, gGen0, gGen1, anyGen0, st.AnyGeneration())
	}
	select {
	case <-wakeCh:
		t.Fatal("subagent writes must not wake ChangedForMember")
	default:
	}
	subM1, _ := st.SubagentGeneration("aaron")
	if subM1 <= subM0 || st.AnySubagentGeneration() <= subAny0 {
		t.Fatalf("subagent writes must advance subagentGen: member %d->%d any %d->%d", subM0, subM1, subAny0, st.AnySubagentGeneration())
	}

	// MarkThreadQuiet must update in memory (and optionally SQLite) without bumping any generation or waking streams.
	rev0 := st.ThreadRevision("u-000")
	if _, err := st.MarkThreadQuiet("u-000", false, func(th *model.Thread) {
		th.Usage = &model.TokenUsage{InputTokens: 500, ContextTokens: 500}
	}); err != nil {
		t.Fatal(err)
	}
	if th, err := st.GetThread("u-000"); err != nil || th.Usage == nil || th.Usage.ContextTokens != 500 {
		t.Fatalf("MarkThreadQuiet did not update in-memory thread: %+v err=%v", th, err)
	}
	if m, g := st.StateGeneration("aaron"); m != mGen0 || g != gGen0 || st.AnyGeneration() != anyGen0 || st.ThreadRevision("u-000") != rev0 {
		t.Fatal("MarkThreadQuiet must not bump memberGen, globalGen, anyGen, or threadRev")
	}
	select {
	case <-wakeCh:
		t.Fatal("MarkThreadQuiet must not wake ChangedForMember")
	default:
	}
}

func TestSecondaryApprovalAndArtifactIndexes(t *testing.T) {
	st, err := NewStore(filepath.Join(t.TempDir(), "idx.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()

	proj, err := st.CreateProject(model.Project{ID: "p1", MemberID: "aaron", Name: "Idx"})
	if err != nil {
		t.Fatal(err)
	}
	t1, _ := st.CreateThread(model.Thread{ID: "t1", ProjectID: proj.ID, MemberID: "aaron", Title: "T1"})
	t2, _ := st.CreateThread(model.Thread{ID: "t2", ProjectID: proj.ID, MemberID: "aaron", Title: "T2"})

	a1, _ := st.CreateApproval(model.Approval{ID: "apr-1", ThreadID: t1.ID, ProjectID: proj.ID, MemberID: "aaron", ActionKind: "tool_command", Title: "cmd1"})
	_, _ = st.CreateApproval(model.Approval{ID: "apr-2", ThreadID: t2.ID, ProjectID: proj.ID, MemberID: "aaron", ActionKind: "tool_command", Title: "cmd2"})
	_, _ = st.DecideApproval(a1.ID, model.ApprovalAllowThread, "aaron")

	if !st.HasThreadWideApproval(t1.ID, "tool_command") || st.HasThreadWideApproval(t2.ID, "tool_command") {
		t.Fatal("HasThreadWideApproval secondary index mismatch")
	}
	if byT1 := st.ListApprovalsByThread(t1.ID); len(byT1) != 1 || byT1[0].ID != "apr-1" {
		t.Fatalf("ListApprovalsByThread(t1) = %+v", byT1)
	}

	_, _ = st.SaveArtifact(model.Artifact{ID: "art-1", ProjectID: proj.ID, ThreadID: t1.ID, MemberID: "aaron", Name: "one.png"})
	_, _ = st.SaveArtifact(model.Artifact{ID: "art-2", ProjectID: proj.ID, ThreadID: t2.ID, MemberID: "aaron", Name: "two.png"})
	if arts := st.ListArtifacts(proj.ID, t1.ID); len(arts) != 1 || arts[0].ID != "art-1" {
		t.Fatalf("ListArtifacts(t1) = %+v", arts)
	}

	// Delete t1 clears t1's approval index without affecting t2.
	st.DeleteThread(t1.ID)
	if byT1 := st.ListApprovalsByThread(t1.ID); len(byT1) != 0 {
		t.Fatalf("expected t1 approvals cleared on DeleteThread, got %+v", byT1)
	}
	if byT2 := st.ListApprovalsByThread(t2.ID); len(byT2) != 1 || byT2[0].ID != "apr-2" {
		t.Fatalf("expected t2 approvals untouched, got %+v", byT2)
	}
}
