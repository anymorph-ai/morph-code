package server

import (
	"net/http"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// goalThread creates a thread owned by member in a fresh project.
func goalThread(t *testing.T, h *extHarness, member string) model.Thread {
	t.Helper()
	proj := h.project(member, t.TempDir())
	th, err := h.st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: member, Title: "Goal thread"})
	if err != nil {
		t.Fatal(err)
	}
	return th
}

func goalFrom(t *testing.T, out map[string]any) map[string]any {
	t.Helper()
	g, ok := out["goal"].(map[string]any)
	if !ok {
		t.Fatalf("expected a goal object, got %#v", out["goal"])
	}
	return g
}

// The goal routes set, read, patch and clear a thread's persistent goal.
func TestThreadGoalRoundTrip(t *testing.T) {
	h := newExtHarness(t)
	th := goalThread(t, h, "aaron")
	path := "/v1/code/threads/" + th.ID + "/goal"

	if out := h.mustCall(http.StatusOK, "GET", path, nil); out["goal"] != nil {
		t.Fatalf("new thread must have no goal, got %#v", out["goal"])
	}

	g := goalFrom(t, h.mustCall(http.StatusOK, "PUT", path, map[string]any{
		"text":     "  Ship the persistent goal feature  ",
		"criteria": []string{" tests pass ", "", "docs updated"},
	}))
	if g["text"] != "Ship the persistent goal feature" || g["status"] != model.GoalStatusActive {
		t.Fatalf("put goal: %#v", g)
	}
	if crit, _ := g["criteria"].([]any); len(crit) != 2 || crit[0] != "tests pass" || crit[1] != "docs updated" {
		t.Fatalf("criteria must be trimmed and empty items dropped: %#v", g["criteria"])
	}
	if g["createdAt"] == "" || g["updatedAt"] == "" {
		t.Fatalf("timestamps must be set: %#v", g)
	}

	g = goalFrom(t, h.mustCall(http.StatusOK, "GET", path, nil))
	if g["text"] != "Ship the persistent goal feature" {
		t.Fatalf("get goal: %#v", g)
	}

	g = goalFrom(t, h.mustCall(http.StatusOK, "PATCH", path, map[string]any{"status": "Paused"}))
	if g["status"] != model.GoalStatusPaused || g["text"] != "Ship the persistent goal feature" {
		t.Fatalf("patch status must keep text: %#v", g)
	}
	g = goalFrom(t, h.mustCall(http.StatusOK, "PATCH", path, map[string]any{"text": "Ship v2", "criteria": []string{}}))
	if g["text"] != "Ship v2" || g["status"] != model.GoalStatusPaused || g["criteria"] != nil {
		t.Fatalf("patch text/criteria: %#v", g)
	}

	stored, err := h.st.GetThread(th.ID)
	if err != nil || stored.Goal == nil || stored.Goal.Text != "Ship v2" {
		t.Fatalf("store must hold the patched goal: %+v %v", stored.Goal, err)
	}

	if out := h.mustCall(http.StatusOK, "DELETE", path, nil); out["goal"] != nil {
		t.Fatalf("delete must answer a nil goal: %#v", out)
	}
	if out := h.mustCall(http.StatusOK, "GET", path, nil); out["goal"] != nil {
		t.Fatalf("goal must be gone after delete: %#v", out["goal"])
	}
}

func TestThreadGoalValidation(t *testing.T) {
	h := newExtHarness(t)
	th := goalThread(t, h, "aaron")
	path := "/v1/code/threads/" + th.ID + "/goal"

	cases := []struct {
		name   string
		method string
		body   any
		status int
		errMsg string
	}{
		{"patch without goal", "PATCH", map[string]any{"status": "active"}, http.StatusNotFound, "goal_not_found"},
		{"empty text", "PUT", map[string]any{"text": ""}, http.StatusBadRequest, model.ErrGoalTextEmpty.Error()},
		{"blank text", "PUT", map[string]any{"text": "   "}, http.StatusBadRequest, model.ErrGoalTextEmpty.Error()},
		{"too long", "PUT", map[string]any{"text": strings.Repeat("가", model.GoalTextMaxChars+1)}, http.StatusBadRequest, model.ErrGoalTextTooLong.Error()},
		{"invalid status", "PUT", map[string]any{"text": "ok", "status": "running"}, http.StatusBadRequest, model.ErrGoalInvalidStatus.Error()},
	}
	for _, tc := range cases {
		status, out, raw := h.call("aaron", tc.method, path, tc.body)
		if status != tc.status || out["error"] != tc.errMsg {
			t.Fatalf("%s: status %d (want %d), body %s", tc.name, status, tc.status, raw)
		}
	}

	// Exactly the limit is accepted.
	h.mustCall(http.StatusOK, "PUT", path, map[string]any{"text": strings.Repeat("가", model.GoalTextMaxChars)})

	for name, body := range map[string]map[string]any{
		"patch empty text":     {"text": ""},
		"patch invalid status": {"status": "nope"},
	} {
		if status, _, raw := h.call("aaron", "PATCH", path, body); status != http.StatusBadRequest {
			t.Fatalf("%s: status %d, want 400: %s", name, status, raw)
		}
	}
}

// Another member never reads or changes a thread goal they do not own.
func TestThreadGoalCrossMemberIsolation(t *testing.T) {
	h := newExtHarness(t)
	th := goalThread(t, h, "aaron")
	path := "/v1/code/threads/" + th.ID + "/goal"
	h.mustCall(http.StatusOK, "PUT", path, map[string]any{"text": "Aaron's secret goal"})

	for _, method := range []string{"GET", "PUT", "PATCH", "DELETE"} {
		status, out, raw := h.call("jenny", method, path, map[string]any{"text": "hijack", "status": "paused"})
		if status != http.StatusNotFound {
			t.Fatalf("jenny %s: status %d, want 404: %s", method, status, raw)
		}
		if strings.Contains(raw, "secret") {
			t.Fatalf("jenny %s leaked the goal: %s %#v", method, raw, out)
		}
	}
	stored, _ := h.st.GetThread(th.ID)
	if stored.Goal == nil || stored.Goal.Text != "Aaron's secret goal" || stored.Goal.Status != model.GoalStatusActive {
		t.Fatalf("aaron's goal must be untouched: %+v", stored.Goal)
	}
}

func TestParseGoalSlashCommand(t *testing.T) {
	cases := []struct {
		in     string
		action string
		arg    string
		ok     bool
	}{
		{"/goal Ship the feature", "set", "Ship the feature", true},
		{"  /GOAL   Fix login bug  ", "set", "Fix login bug", true},
		{"/goal status", "status", "", true},
		{"/goal", "status", "", true},
		{"/goal   ", "status", "", true},
		{"/goal pause", "pause", "", true},
		{"/goal Resume", "resume", "", true},
		{"/goal done", "done", "", true},
		{"/goal complete", "done", "", true},
		{"/goal clear", "clear", "", true},
		{"/goals list", "", "", false},
		{"/goalpause", "", "", false},
		{"hello /goal x", "", "", false},
		{"/go", "", "", false},
		{"", "", "", false},
	}
	for _, tc := range cases {
		action, arg, ok := model.ParseGoalSlashCommand(tc.in)
		if action != tc.action || arg != tc.arg || ok != tc.ok {
			t.Errorf("ParseGoalSlashCommand(%q) = (%q, %q, %v), want (%q, %q, %v)", tc.in, action, arg, ok, tc.action, tc.arg, tc.ok)
		}
	}
}

func TestFormatPromptWithGoal(t *testing.T) {
	active := &model.ThreadGoal{Text: "Ship v2", Status: model.GoalStatusActive, Iteration: 3, Criteria: []string{"tests pass", "docs updated"}}
	got := formatPromptWithGoal("next step", active)
	for _, want := range []string{"[Persistent Thread Goal]", "iteration 3", "Goal: Ship v2", "- tests pass", "- docs updated", "[/Persistent Thread Goal]"} {
		if !strings.Contains(got, want) {
			t.Fatalf("active goal prompt missing %q:\n%s", want, got)
		}
	}
	if !strings.HasSuffix(got, "\n\nnext step") {
		t.Fatalf("prompt must follow the goal block:\n%s", got)
	}

	for name, g := range map[string]*model.ThreadGoal{
		"nil":       nil,
		"paused":    {Text: "Ship v2", Status: model.GoalStatusPaused, Iteration: 1},
		"completed": {Text: "Ship v2", Status: model.GoalStatusCompleted, Iteration: 1},
	} {
		if out := formatPromptWithGoal("next step", g); out != "next step" {
			t.Fatalf("%s goal must leave the prompt untouched, got %q", name, out)
		}
	}
}

// The goal survives an unrelated thread update and a store reopen.
func TestThreadGoalSQLitePersistence(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state.db")
	st, err := store.NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "p", WorkspacePath: t.TempDir(), DefaultTarget: model.TargetLocal})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "before"})
	if err != nil {
		t.Fatal(err)
	}
	goal := &model.ThreadGoal{Text: "Persist me", Status: model.GoalStatusPaused, Criteria: []string{"a", "b"}, Iteration: 4, CreatedAt: "2026-01-01T00:00:00Z", UpdatedAt: "2026-01-02T00:00:00Z"}
	if _, err := st.UpdateThread(th.ID, func(t *model.Thread) { t.Goal = cloneGoal(goal) }); err != nil {
		t.Fatal(err)
	}
	if _, err := st.UpdateThread(th.ID, func(t *model.Thread) { t.Title = "after" }); err != nil {
		t.Fatal(err)
	}
	if err := st.Close(); err != nil {
		t.Fatal(err)
	}

	reopened, err := store.NewStore(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = reopened.Close() })
	got, err := reopened.GetThread(th.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.Title != "after" {
		t.Fatalf("title update lost: %q", got.Title)
	}
	g := got.Goal
	if g == nil || g.Text != goal.Text || g.Status != goal.Status || g.Iteration != 4 ||
		len(g.Criteria) != 2 || g.Criteria[0] != "a" || g.Criteria[1] != "b" ||
		g.CreatedAt != goal.CreatedAt || g.UpdatedAt != goal.UpdatedAt {
		t.Fatalf("goal not preserved across update and reopen: %+v", g)
	}
}

// /goal status, pause, resume, done and clear answer without starting an agent turn.
func TestGoalSlashControls(t *testing.T) {
	h := newExtHarness(t)
	th := goalThread(t, h, "aaron")
	msgPath := "/v1/code/threads/" + th.ID + "/messages"

	status, out, raw := h.call("aaron", "POST", msgPath, map[string]any{"prompt": "/goal pause"})
	if status != http.StatusNotFound || out["error"] != "goal_not_found" {
		t.Fatalf("pause without goal: status %d: %s", status, raw)
	}

	out = h.mustCall(http.StatusOK, "POST", msgPath, map[string]any{"prompt": "/goal status"})
	if out["goalControl"] != true || out["goal"] != nil || out["notice"] == "" {
		t.Fatalf("status without goal: %#v", out)
	}

	h.mustCall(http.StatusOK, "PUT", "/v1/code/threads/"+th.ID+"/goal", map[string]any{"text": "Ship v2"})

	out = h.mustCall(http.StatusOK, "POST", msgPath, map[string]any{"prompt": "/goal"})
	if out["action"] != "status" || goalFrom(t, out)["text"] != "Ship v2" {
		t.Fatalf("bare /goal must report status: %#v", out)
	}

	for _, step := range []struct {
		prompt string
		want   string
	}{
		{"/goal pause", model.GoalStatusPaused},
		{"/goal resume", model.GoalStatusActive},
		{"/goal done", model.GoalStatusCompleted},
	} {
		out = h.mustCall(http.StatusOK, "POST", msgPath, map[string]any{"prompt": step.prompt})
		if out["goalControl"] != true || goalFrom(t, out)["status"] != step.want {
			t.Fatalf("%s: %#v", step.prompt, out)
		}
		stored, _ := h.st.GetThread(th.ID)
		if stored.Goal == nil || stored.Goal.Status != step.want {
			t.Fatalf("%s: stored goal %+v", step.prompt, stored.Goal)
		}
	}

	out = h.mustCall(http.StatusOK, "POST", msgPath, map[string]any{"prompt": "/goal clear"})
	if out["action"] != "clear" || out["goal"] != nil {
		t.Fatalf("clear: %#v", out)
	}
	if stored, _ := h.st.GetThread(th.ID); stored.Goal != nil {
		t.Fatalf("clear must remove the stored goal: %+v", stored.Goal)
	}
	if msgs := h.st.ListMessages(th.ID); len(msgs) != 0 {
		t.Fatalf("goal controls must not store messages, got %d", len(msgs))
	}
}
