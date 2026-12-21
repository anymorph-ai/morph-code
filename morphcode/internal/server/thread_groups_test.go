package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// newThreadGroupTestServer opens a member-isolated (non LocalOnly) server over the SQLite file at dbPath.
func newThreadGroupTestServer(t *testing.T, dataRoot, dbPath string) (*Server, *store.Store) {
	t.Helper()
	st, err := store.NewStore(dbPath)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot:     dataRoot,
		ProxyBaseURL: "http://127.0.0.1:4411",
		APIToken:     "test-token",
		HostRuntime:  "local-mac-bridge",
	})
	t.Cleanup(func() {
		if srv.memoryMgr != nil {
			srv.memoryMgr.Close()
		}
	})
	return srv, st
}

func groupReq(t *testing.T, h http.Handler, member, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	return doJSONReq(t, h, method, path, body, map[string]string{"X-Morph-Member": member})
}

func decodeGroup(t *testing.T, rec *httptest.ResponseRecorder) model.ThreadGroup {
	t.Helper()
	var out struct {
		Group model.ThreadGroup `json:"group"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode group: %v (%s)", err, rec.Body.String())
	}
	return out.Group
}

func decodeGroups(t *testing.T, rec *httptest.ResponseRecorder) []model.ThreadGroup {
	t.Helper()
	var out struct {
		Groups []model.ThreadGroup `json:"groups"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
		t.Fatalf("decode groups: %v (%s)", err, rec.Body.String())
	}
	return out.Groups
}

func expectStatus(t *testing.T, rec *httptest.ResponseRecorder, want int, what string) {
	t.Helper()
	if rec.Code != want {
		t.Fatalf("%s: status %d, want %d: %s", what, rec.Code, want, rec.Body.String())
	}
}

func createGroupThread(t *testing.T, st *store.Store, member, title string) model.Thread {
	t.Helper()
	proj, err := st.CreateProject(model.Project{Name: "demo-" + member, MemberID: member, WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: member, Title: title})
	if err != nil {
		t.Fatal(err)
	}
	return th
}

func groupByID(groups []model.ThreadGroup, id string) (model.ThreadGroup, bool) {
	for _, g := range groups {
		if g.ID == id {
			return g, true
		}
	}
	return model.ThreadGroup{}, false
}

// Groups support a full create, list, rename, reorder, collapse and delete cycle; deleting a group keeps its threads.
func TestThreadGroupsCRUDRoundTrip(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()
	th := createGroupThread(t, st, "aaron", "Demo")

	rec := groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	expectStatus(t, rec, http.StatusOK, "empty list")
	if got := decodeGroups(t, rec); len(got) != 0 {
		t.Fatalf("want no groups, got %+v", got)
	}

	rec = groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "  Launch  ", "threadIds": []string{th.ID, th.ID}})
	expectStatus(t, rec, http.StatusCreated, "create")
	g := decodeGroup(t, rec)
	if g.ID == "" || g.Name != "Launch" || g.MemberID != "aaron" || g.Collapsed {
		t.Fatalf("unexpected created group %+v", g)
	}
	if !slices.Equal(g.ThreadIDs, []string{th.ID}) {
		t.Fatalf("threadIds must be deduped, got %v", g.ThreadIDs)
	}

	rec = groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+g.ID, map[string]any{"name": "Release", "sortOrder": 7, "collapsed": true})
	expectStatus(t, rec, http.StatusOK, "patch")
	if up := decodeGroup(t, rec); up.Name != "Release" || up.SortOrder != 7 || !up.Collapsed {
		t.Fatalf("patch not applied: %+v", up)
	}

	// A partial patch leaves the other fields alone.
	rec = groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+g.ID, map[string]any{"collapsed": false})
	expectStatus(t, rec, http.StatusOK, "partial patch")
	if up := decodeGroup(t, rec); up.Name != "Release" || up.SortOrder != 7 || up.Collapsed {
		t.Fatalf("partial patch clobbered fields: %+v", up)
	}

	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	expectStatus(t, rec, http.StatusOK, "list")
	listed, ok := groupByID(decodeGroups(t, rec), g.ID)
	if !ok || listed.Name != "Release" || listed.SortOrder != 7 || !slices.Equal(listed.ThreadIDs, []string{th.ID}) {
		t.Fatalf("listed group mismatch: %+v", listed)
	}

	rec = groupReq(t, h, "aaron", http.MethodDelete, "/v1/code/thread-groups/"+g.ID, nil)
	expectStatus(t, rec, http.StatusOK, "delete")

	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	if got := decodeGroups(t, rec); len(got) != 0 {
		t.Fatalf("deleted group still listed: %+v", got)
	}
	if _, err := st.GetThread(th.ID); err != nil {
		t.Fatalf("deleting a group must keep its threads: %v", err)
	}
	rec = groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+g.ID, map[string]any{"name": "x"})
	expectStatus(t, rec, http.StatusNotFound, "patch deleted group")
}

// Names are required after trimming and capped at ThreadGroupMaxNameRunes runes, on create and rename.
func TestThreadGroupsNameValidation(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()

	tooLong := strings.Repeat("가", model.ThreadGroupMaxNameRunes+1)
	for _, name := range []string{"", "   \t\n", tooLong} {
		rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": name})
		expectStatus(t, rec, http.StatusBadRequest, "create name "+name)
	}

	maxName := strings.Repeat("가", model.ThreadGroupMaxNameRunes)
	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": maxName})
	expectStatus(t, rec, http.StatusCreated, "create max-length name")
	g := decodeGroup(t, rec)

	for _, name := range []string{"", "   ", tooLong} {
		rec = groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+g.ID, map[string]any{"name": name})
		expectStatus(t, rec, http.StatusBadRequest, "rename "+name)
	}
}

// An empty group encodes threadIds as [] so clients never decode null.
func TestThreadGroupsEmptyThreadIDsEncodeAsArray(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()

	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "Empty"})
	expectStatus(t, rec, http.StatusCreated, "create")
	if !strings.Contains(rec.Body.String(), `"threadIds":[]`) {
		t.Fatalf("create must encode threadIds as []: %s", rec.Body.String())
	}
	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	if !strings.Contains(rec.Body.String(), `"threadIds":[]`) || strings.Contains(rec.Body.String(), `"threadIds":null`) {
		t.Fatalf("list must encode threadIds as []: %s", rec.Body.String())
	}
}

// PUT moves a thread between groups atomically; DELETE removes membership and is idempotent.
func TestThreadGroupsMoveAndRemoveMembership(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()
	th := createGroupThread(t, st, "aaron", "Mover")

	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "A", "threadIds": []string{th.ID}})
	expectStatus(t, rec, http.StatusCreated, "create A")
	a := decodeGroup(t, rec)
	rec = groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "B"})
	expectStatus(t, rec, http.StatusCreated, "create B")
	b := decodeGroup(t, rec)

	rec = groupReq(t, h, "aaron", http.MethodPut, "/v1/code/thread-groups/"+b.ID+"/threads/"+th.ID, nil)
	expectStatus(t, rec, http.StatusOK, "move to B")
	if got := decodeGroup(t, rec); !slices.Equal(got.ThreadIDs, []string{th.ID}) {
		t.Fatalf("B must hold the thread, got %v", got.ThreadIDs)
	}

	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	groups := decodeGroups(t, rec)
	ga, _ := groupByID(groups, a.ID)
	gb, _ := groupByID(groups, b.ID)
	if len(ga.ThreadIDs) != 0 || !slices.Equal(gb.ThreadIDs, []string{th.ID}) {
		t.Fatalf("move must leave the thread only in B: A=%v B=%v", ga.ThreadIDs, gb.ThreadIDs)
	}

	rec = groupReq(t, h, "aaron", http.MethodDelete, "/v1/code/thread-groups/"+b.ID+"/threads/"+th.ID, nil)
	expectStatus(t, rec, http.StatusOK, "remove from B")
	if got := decodeGroup(t, rec); len(got.ThreadIDs) != 0 {
		t.Fatalf("remove left membership: %v", got.ThreadIDs)
	}

	rec = groupReq(t, h, "aaron", http.MethodDelete, "/v1/code/thread-groups/"+b.ID+"/threads/"+th.ID, nil)
	expectStatus(t, rec, http.StatusOK, "idempotent remove")
	if got := decodeGroup(t, rec); len(got.ThreadIDs) != 0 {
		t.Fatalf("idempotent remove changed membership: %v", got.ThreadIDs)
	}

	rec = groupReq(t, h, "aaron", http.MethodPut, "/v1/code/thread-groups/"+b.ID+"/threads/missing-thread", nil)
	expectStatus(t, rec, http.StatusNotFound, "assign missing thread")
}

// Deleting a thread drops it from its group without touching the group.
func TestThreadGroupsThreadDeletionRemovesMembership(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()
	keep := createGroupThread(t, st, "aaron", "Keep")
	gone := createGroupThread(t, st, "aaron", "Gone")

	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "G", "threadIds": []string{keep.ID, gone.ID}})
	expectStatus(t, rec, http.StatusCreated, "create")
	g := decodeGroup(t, rec)

	rec = groupReq(t, h, "aaron", http.MethodDelete, "/v1/code/threads/"+gone.ID, nil)
	expectStatus(t, rec, http.StatusOK, "delete thread")

	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	got, ok := groupByID(decodeGroups(t, rec), g.ID)
	if !ok || !slices.Equal(got.ThreadIDs, []string{keep.ID}) {
		t.Fatalf("deleted thread must leave the group: %+v", got)
	}
}

// Groups, their order, collapsed state and memberships survive a SQLite reopen.
func TestThreadGroupsPersistAcrossReopen(t *testing.T) {
	root := t.TempDir()
	dbPath := filepath.Join(root, "state.db")
	srv, st := newThreadGroupTestServer(t, root, dbPath)
	h := srv.Handler()
	th1 := createGroupThread(t, st, "aaron", "One")
	th2 := createGroupThread(t, st, "aaron", "Two")

	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "First", "threadIds": []string{th1.ID}})
	expectStatus(t, rec, http.StatusCreated, "create first")
	first := decodeGroup(t, rec)
	rec = groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "Second"})
	expectStatus(t, rec, http.StatusCreated, "create second")
	second := decodeGroup(t, rec)

	expectStatus(t, groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+first.ID, map[string]any{"sortOrder": 5, "collapsed": true}), http.StatusOK, "patch first")
	expectStatus(t, groupReq(t, h, "aaron", http.MethodPatch, "/v1/code/thread-groups/"+second.ID, map[string]any{"sortOrder": 2}), http.StatusOK, "patch second")
	expectStatus(t, groupReq(t, h, "aaron", http.MethodPut, "/v1/code/thread-groups/"+second.ID+"/threads/"+th2.ID, nil), http.StatusOK, "assign second")

	if err := st.Close(); err != nil {
		t.Fatalf("close: %v", err)
	}

	srv2, st2 := newThreadGroupTestServer(t, root, dbPath)
	t.Cleanup(func() { _ = st2.Close() })
	rec = groupReq(t, srv2.Handler(), "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	expectStatus(t, rec, http.StatusOK, "list after reopen")
	groups := decodeGroups(t, rec)
	if len(groups) != 2 {
		t.Fatalf("want 2 groups after reopen, got %+v", groups)
	}
	if groups[0].ID != second.ID || groups[1].ID != first.ID {
		t.Fatalf("groups must be ordered by sortOrder after reopen: %+v", groups)
	}
	if g := groups[1]; g.Name != "First" || g.SortOrder != 5 || !g.Collapsed || !slices.Equal(g.ThreadIDs, []string{th1.ID}) {
		t.Fatalf("first group not persisted: %+v", g)
	}
	if g := groups[0]; g.Name != "Second" || g.SortOrder != 2 || g.Collapsed || !slices.Equal(g.ThreadIDs, []string{th2.ID}) {
		t.Fatalf("second group not persisted: %+v", g)
	}
}

// Another member cannot see, change, delete or populate a group, nor add a thread they do not own.
func TestThreadGroupsCrossMemberIsolation(t *testing.T) {
	root := t.TempDir()
	srv, st := newThreadGroupTestServer(t, root, filepath.Join(root, "state.db"))
	t.Cleanup(func() { _ = st.Close() })
	h := srv.Handler()
	aaronThread := createGroupThread(t, st, "aaron", "Aaron thread")
	bobThread := createGroupThread(t, st, "bob", "Bob thread")

	rec := groupReq(t, h, "aaron", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "Aaron", "threadIds": []string{aaronThread.ID}})
	expectStatus(t, rec, http.StatusCreated, "aaron create")
	ag := decodeGroup(t, rec)

	rec = groupReq(t, h, "bob", http.MethodGet, "/v1/code/thread-groups", nil)
	expectStatus(t, rec, http.StatusOK, "bob list")
	if got := decodeGroups(t, rec); len(got) != 0 {
		t.Fatalf("bob must not see aaron's groups: %+v", got)
	}

	base := "/v1/code/thread-groups/" + ag.ID
	expectStatus(t, groupReq(t, h, "bob", http.MethodPatch, base, map[string]any{"name": "pwned"}), http.StatusNotFound, "bob patch")
	expectStatus(t, groupReq(t, h, "bob", http.MethodPut, base+"/threads/"+bobThread.ID, nil), http.StatusNotFound, "bob assign")
	expectStatus(t, groupReq(t, h, "bob", http.MethodDelete, base+"/threads/"+aaronThread.ID, nil), http.StatusNotFound, "bob remove")
	expectStatus(t, groupReq(t, h, "bob", http.MethodDelete, base, nil), http.StatusNotFound, "bob delete")

	rec = groupReq(t, h, "bob", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "Bob"})
	expectStatus(t, rec, http.StatusCreated, "bob create")
	bg := decodeGroup(t, rec)
	expectStatus(t, groupReq(t, h, "bob", http.MethodPut, "/v1/code/thread-groups/"+bg.ID+"/threads/"+aaronThread.ID, nil), http.StatusNotFound, "bob assign aaron thread")
	expectStatus(t, groupReq(t, h, "bob", http.MethodPost, "/v1/code/thread-groups", map[string]any{"name": "Steal", "threadIds": []string{aaronThread.ID}}), http.StatusNotFound, "bob create with aaron thread")

	rec = groupReq(t, h, "aaron", http.MethodGet, "/v1/code/thread-groups", nil)
	got, ok := groupByID(decodeGroups(t, rec), ag.ID)
	if !ok || got.Name != "Aaron" || !slices.Equal(got.ThreadIDs, []string{aaronThread.ID}) {
		t.Fatalf("aaron's group must be untouched: %+v", got)
	}
}
