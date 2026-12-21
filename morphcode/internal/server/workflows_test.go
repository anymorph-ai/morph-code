package server

import (
	"bytes"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type wfEnv struct {
	t         *testing.T
	tmp       string
	dbPath    string
	st        *store.Store
	pool      *router.ProviderStore
	ts        *httptest.Server
	projectID string
}

func newWorkflowEnv(t *testing.T) *wfEnv {
	t.Helper()
	tmp := t.TempDir()
	env := &wfEnv{t: t, tmp: tmp, dbPath: filepath.Join(tmp, "state.db")}
	st, err := store.NewStore(env.dbPath)
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	env.st = st
	env.pool = router.NewProviderStore()
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "demo", Kind: model.ProjectFolder, WorkspacePath: tmp, DefaultModel: "agy/gemini-4-neon-high"})
	if err != nil {
		t.Fatalf("CreateProject: %v", err)
	}
	env.projectID = proj.ID
	env.startServer()
	return env
}

func (e *wfEnv) startServer() {
	orch := &harness.Orchestrator{Providers: e.pool, Adapters: map[model.Provider]harness.Adapter{model.ProviderAgy: stubAdapter{}}}
	srv := New(e.st, e.pool, Options{DataRoot: e.tmp, APIToken: "test-secret", Orchestrator: orch})
	e.ts = httptest.NewServer(srv.Handler())
}

func (e *wfEnv) close() {
	if e.ts != nil {
		e.ts.Close()
		e.ts = nil
	}
	if e.st != nil {
		_ = e.st.Close()
		e.st = nil
	}
}

func (e *wfEnv) reopen() {
	e.t.Helper()
	e.close()
	st, err := store.NewStore(e.dbPath)
	if err != nil {
		e.t.Fatalf("reopen store: %v", err)
	}
	e.st = st
	e.startServer()
}

// do sends an authenticated request as member.
func (e *wfEnv) do(method, path, member string, body any) (int, map[string]any, http.Header) {
	e.t.Helper()
	headers := map[string]string{"Authorization": "Bearer test-secret", "X-Morph-Org": "org-1"}
	if member != "" {
		headers["X-Morph-Member"] = member
	}
	return e.raw(method, path, headers, body)
}

func (e *wfEnv) raw(method, path string, headers map[string]string, body any) (int, map[string]any, http.Header) {
	e.t.Helper()
	var reader *bytes.Reader
	switch b := body.(type) {
	case nil:
		reader = bytes.NewReader(nil)
	case []byte:
		reader = bytes.NewReader(b)
	default:
		data, err := json.Marshal(b)
		if err != nil {
			e.t.Fatalf("marshal: %v", err)
		}
		reader = bytes.NewReader(data)
	}
	req, err := http.NewRequest(method, e.ts.URL+path, reader)
	if err != nil {
		e.t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		e.t.Fatalf("%s %s: %v", method, path, err)
	}
	defer resp.Body.Close()
	out := map[string]any{}
	_ = json.NewDecoder(resp.Body).Decode(&out)
	return resp.StatusCode, out, resp.Header
}

func (e *wfEnv) hook(token, org, delivery string, body any) (int, map[string]any, http.Header) {
	e.t.Helper()
	headers := map[string]string{}
	if org != "" {
		headers["X-Morph-Org"] = org
	}
	if delivery != "" {
		headers["X-Morph-Delivery"] = delivery
	}
	return e.raw(http.MethodPost, "/v1/code/workflow-hooks/"+token, headers, body)
}

func (e *wfEnv) createWorkflow(member string, body map[string]any) map[string]any {
	e.t.Helper()
	if _, ok := body["projectId"]; !ok {
		body["projectId"] = e.projectID
	}
	code, out, _ := e.do(http.MethodPost, "/v1/code/workflows", member, body)
	if code != http.StatusCreated {
		e.t.Fatalf("create workflow: status %d body %v", code, out)
	}
	return obj(e.t, out, "workflow")
}

func (e *wfEnv) getRun(runID string) map[string]any {
	e.t.Helper()
	code, out, _ := e.do(http.MethodGet, "/v1/code/workflow-runs/"+runID, "aaron", nil)
	if code != http.StatusOK {
		e.t.Fatalf("get run: status %d body %v", code, out)
	}
	return obj(e.t, out, "run")
}

func (e *wfEnv) waitRunStatus(runID, status string) map[string]any {
	e.t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	var run map[string]any
	for time.Now().Before(deadline) {
		run = e.getRun(runID)
		if str(run, "status") == status {
			return run
		}
		time.Sleep(25 * time.Millisecond)
	}
	e.t.Fatalf("run %s did not reach %q; last=%v", runID, status, run)
	return nil
}

func obj(t *testing.T, m map[string]any, key string) map[string]any {
	t.Helper()
	v, ok := m[key].(map[string]any)
	if !ok {
		t.Fatalf("missing object %q in %v", key, m)
	}
	return v
}

func str(m map[string]any, key string) string {
	s, _ := m[key].(string)
	return s
}

func list(m map[string]any, key string) []any {
	v, _ := m[key].([]any)
	return v
}

func hookTokenOf(t *testing.T, wf map[string]any) string {
	t.Helper()
	if tok := str(wf, "webhookToken"); tok != "" {
		return tok
	}
	t.Fatalf("workflow has no webhook token: %v", wf)
	return ""
}

func askStep(title string, choices ...string) map[string]any {
	return map[string]any{"kind": "ask", "questionTitle": title, "choices": choices}
}

func TestWorkflowCRUDAndOwnerIsolation(t *testing.T) {
	env := newWorkflowEnv(t)
	t.Cleanup(env.close)

	manual := env.createWorkflow("aaron", map[string]any{
		"name":    "manual-flow",
		"triggerType": "manual",
		"steps":   []any{map[string]any{"kind": "prompt", "prompt": "Hello {{input}}"}},
	})
	webhook := env.createWorkflow("aaron", map[string]any{
		"name":    "hook-flow",
		"triggerType": "webhook",
		"steps":   []any{askStep("Confirm?", "yes", "no")},
	})
	manualID, hookID := str(manual, "id"), str(webhook, "id")
	if manualID == "" || hookID == "" {
		t.Fatalf("missing ids: %v %v", manual, webhook)
	}
	oldToken := hookTokenOf(t, webhook)

	code, out, _ := env.do(http.MethodGet, "/v1/code/workflows", "aaron", nil)
	if code != http.StatusOK || len(list(out, "workflows")) != 2 {
		t.Fatalf("list: %d %v", code, out)
	}
	code, out, _ = env.do(http.MethodGet, "/v1/code/workflows", "bob", nil)
	if code != http.StatusOK || len(list(out, "workflows")) != 0 {
		t.Fatalf("bob list should be empty: %d %v", code, out)
	}

	code, out, _ = env.do(http.MethodGet, "/v1/code/workflows/"+manualID, "aaron", nil)
	if code != http.StatusOK || str(obj(t, out, "workflow"), "name") != "manual-flow" {
		t.Fatalf("get: %d %v", code, out)
	}
	if _, ok := out["runs"]; !ok {
		t.Fatalf("get should include runs: %v", out)
	}

	code, out, _ = env.do(http.MethodPatch, "/v1/code/workflows/"+manualID, "aaron", map[string]any{"name": "renamed"})
	if code != http.StatusOK || str(obj(t, out, "workflow"), "name") != "renamed" {
		t.Fatalf("patch: %d %v", code, out)
	}

	code, out, _ = env.do(http.MethodPost, "/v1/code/workflows/"+hookID+"/rotate-hook", "aaron", nil)
	if code != http.StatusOK {
		t.Fatalf("rotate: %d %v", code, out)
	}
	if newToken := hookTokenOf(t, obj(t, out, "workflow")); newToken == oldToken {
		t.Fatalf("rotate-hook did not change token")
	}

	// Validation.
	code, _, _ = env.do(http.MethodPost, "/v1/code/workflows", "aaron", map[string]any{
		"projectId": env.projectID, "name": "", "triggerType": "manual",
		"steps": []any{map[string]any{"kind": "prompt", "prompt": "x"}},
	})
	if code != http.StatusBadRequest {
		t.Fatalf("empty name: want 400, got %d", code)
	}
	code, _, _ = env.do(http.MethodPost, "/v1/code/workflows", "aaron", map[string]any{
		"projectId": env.projectID, "name": "no-steps", "triggerType": "manual", "steps": []any{},
	})
	if code != http.StatusBadRequest {
		t.Fatalf("empty steps: want 400, got %d", code)
	}

	// Owner isolation.
	code, out, _ = env.do(http.MethodPost, "/v1/code/workflows/"+hookID+"/runs", "aaron", map[string]any{"input": "x"})
	if code != http.StatusAccepted {
		t.Fatalf("aaron run: %d %v", code, out)
	}
	runID := str(obj(t, out, "run"), "id")
	env.waitRunStatus(runID, "waiting_input")

	bobChecks := []struct {
		method, path string
		body         any
	}{
		{http.MethodGet, "/v1/code/workflows/" + manualID, nil},
		{http.MethodPatch, "/v1/code/workflows/" + manualID, map[string]any{"name": "pwned"}},
		{http.MethodDelete, "/v1/code/workflows/" + manualID, nil},
		{http.MethodPost, "/v1/code/workflows/" + hookID + "/rotate-hook", nil},
		{http.MethodPost, "/v1/code/workflows/" + hookID + "/runs", map[string]any{"input": "x"}},
		{http.MethodGet, "/v1/code/workflow-runs/" + runID, nil},
		{http.MethodPost, "/v1/code/workflow-runs/" + runID + "/signal", map[string]any{"choice": "yes"}},
		{http.MethodPost, "/v1/code/workflow-runs/" + runID + "/cancel", nil},
	}
	for _, c := range bobChecks {
		if code, out, _ := env.do(c.method, c.path, "bob", c.body); code != http.StatusNotFound {
			t.Fatalf("bob %s %s: want 404, got %d %v", c.method, c.path, code, out)
		}
	}
	if run := env.getRun(runID); str(run, "status") != "waiting_input" {
		t.Fatalf("bob mutated run: %v", run)
	}

	code, out, _ = env.do(http.MethodPost, "/v1/code/workflow-runs/"+runID+"/cancel", "aaron", nil)
	if code != http.StatusOK {
		t.Fatalf("cancel: %d %v", code, out)
	}
	for _, id := range []string{manualID, hookID} {
		if code, out, _ := env.do(http.MethodDelete, "/v1/code/workflows/"+id, "aaron", nil); code != http.StatusOK && code != http.StatusNoContent {
			t.Fatalf("delete %s: %d %v", id, code, out)
		}
		if code, _, _ := env.do(http.MethodGet, "/v1/code/workflows/"+id, "aaron", nil); code != http.StatusNotFound {
			t.Fatalf("get after delete: want 404, got %d", code)
		}
	}
}

func TestWorkflowWebhookSecurityLimitsDedupAndRateLimit(t *testing.T) {
	env := newWorkflowEnv(t)
	t.Cleanup(env.close)

	wf := env.createWorkflow("aaron", map[string]any{
		"name":    "hook-flow",
		"triggerType": "webhook",
		"steps":   []any{askStep("Confirm?", "yes", "no")},
	})
	wfID := str(wf, "id")
	token := hookTokenOf(t, wf)

	code, out, _ := env.hook(token, "org-1", "d1", map[string]any{"input": "event"})
	if code != http.StatusAccepted || out["deduplicated"] != false {
		t.Fatalf("webhook: %d %v", code, out)
	}
	runID := str(obj(t, out, "run"), "id")
	env.waitRunStatus(runID, "waiting_input")

	code, out, _ = env.hook(token, "org-1", "d1", map[string]any{"input": "event"})
	if code != http.StatusOK || out["deduplicated"] != true || str(obj(t, out, "run"), "id") != runID {
		t.Fatalf("dedup: %d %v", code, out)
	}

	if code, _, _ := env.hook("bad-token", "org-1", "d2", map[string]any{}); code != http.StatusNotFound {
		t.Fatalf("bad token: want 404, got %d", code)
	}
	if code, _, _ := env.hook(token, "org-2", "d3", map[string]any{}); code != http.StatusNotFound {
		t.Fatalf("wrong org: want 404, got %d", code)
	}

	big := []byte(`{"input":"` + strings.Repeat("a", (1<<20)+16) + `"}`)
	if code, _, _ := env.hook(token, "org-1", "d4", big); code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized body: want 413, got %d", code)
	}

	if code, out, _ := env.do(http.MethodPatch, "/v1/code/workflows/"+wfID, "aaron", map[string]any{"enabled": false}); code != http.StatusOK {
		t.Fatalf("disable: %d %v", code, out)
	}
	if code, _, _ := env.hook(token, "org-1", "d5", map[string]any{}); code != http.StatusConflict {
		t.Fatalf("disabled: want 409, got %d", code)
	}
	if code, out, _ := env.do(http.MethodPatch, "/v1/code/workflows/"+wfID, "aaron", map[string]any{"enabled": true}); code != http.StatusOK {
		t.Fatalf("enable: %d %v", code, out)
	}

	code, out, _ = env.do(http.MethodPost, "/v1/code/workflows/"+wfID+"/rotate-hook", "aaron", nil)
	if code != http.StatusOK {
		t.Fatalf("rotate: %d %v", code, out)
	}
	newToken := hookTokenOf(t, obj(t, out, "workflow"))
	if code, _, _ := env.hook(token, "org-1", "d6", map[string]any{}); code != http.StatusNotFound {
		t.Fatalf("old token after rotate: want 404, got %d", code)
	}
	code, out, _ = env.hook(newToken, "org-1", "d7", map[string]any{"input": "rotated"})
	if code != http.StatusAccepted {
		t.Fatalf("new token: %d %v", code, out)
	}

	var limited bool
	for i := 0; i < 61; i++ {
		code, _, hdr := env.hook(newToken, "org-1", fmt.Sprintf("rl-%d", i), map[string]any{"input": "burst"})
		if code == http.StatusTooManyRequests {
			if got := hdr.Get("Retry-After"); got != "60" {
				t.Fatalf("Retry-After: want 60, got %q", got)
			}
			limited = true
			break
		}
		if code != http.StatusAccepted {
			t.Fatalf("burst %d: unexpected status %d", i, code)
		}
	}
	if !limited {
		t.Fatalf("expected 429 within 61 distinct deliveries")
	}

	// Let background runs settle (ask steps park in waiting_input) before cleanup.
	code, out, _ = env.do(http.MethodGet, "/v1/code/workflow-runs?workflowId="+wfID, "aaron", nil)
	if code != http.StatusOK {
		t.Fatalf("list runs: %d %v", code, out)
	}
	for _, r := range list(out, "runs") {
		if m, ok := r.(map[string]any); ok {
			env.waitRunStatus(str(m, "id"), "waiting_input")
		}
	}
}

func TestWorkflowCheckpointedMultiStepRestartAndSignal(t *testing.T) {
	env := newWorkflowEnv(t)
	t.Cleanup(env.close)

	wf := env.createWorkflow("aaron", map[string]any{
		"name":    "triage",
		"triggerType": "manual",
		"steps": []any{
			map[string]any{"kind": "prompt", "prompt": "Analyze {{input}} from {{subjectUrl}}"},
			map[string]any{"kind": "ask", "questionTitle": "Ship fix?", "choices": []string{"approve", "reject"}, "requireReason": true},
			map[string]any{"kind": "prompt", "prompt": "Decision={{signalChoice}} Reason={{signalReason}} Prev={{previousOutput}}"},
		},
	})
	wfID := str(wf, "id")

	code, out, _ := env.do(http.MethodPost, "/v1/code/workflows/"+wfID+"/runs", "aaron", map[string]any{
		"input": "sync crash", "subjectUrl": "https://github.com/org/repo/issues/7",
	})
	if code != http.StatusAccepted || out["deduplicated"] != false {
		t.Fatalf("trigger: %d %v", code, out)
	}
	runID := str(obj(t, out, "run"), "id")
	run := env.waitRunStatus(runID, "waiting_input")

	code, out, _ = env.do(http.MethodGet, "/v1/code/workflow-runs?workflowId="+wfID+"&needsInput=true", "aaron", nil)
	if code != http.StatusOK || len(list(out, "runs")) != 1 || str(list(out, "runs")[0].(map[string]any), "id") != runID {
		t.Fatalf("needsInput list: %d %v", code, out)
	}

	steps := list(run, "stepStates")
	if len(steps) < 1 {
		t.Fatalf("missing steps: %v", run)
	}
	step1 := steps[0].(map[string]any)
	step1Output := str(step1, "output")
	threadID := str(run, "threadId")
	if str(step1, "status") != "completed" || !strings.Contains(step1Output, "sync crash") || threadID == "" {
		t.Fatalf("step1 not checkpointed: %v (thread %q)", step1, threadID)
	}
	if st := str(step1, "threadId"); st != "" && st != threadID {
		t.Fatalf("step1 thread %q != run thread %q", st, threadID)
	}

	// Restart: close server + store, reopen from the same SQLite file.
	env.reopen()

	run = env.getRun(runID)
	if str(run, "status") != "waiting_input" || run["pendingAsk"] == nil || str(run, "threadId") != threadID {
		t.Fatalf("run not restored after restart: %v", run)
	}

	signalPath := "/v1/code/workflow-runs/" + runID + "/signal"
	if code, out, _ := env.do(http.MethodPost, signalPath, "aaron", map[string]any{"choice": "approve"}); code != http.StatusBadRequest {
		t.Fatalf("missing reason: want 400, got %d %v", code, out)
	}
	if code, out, _ := env.do(http.MethodPost, signalPath, "aaron", map[string]any{"choice": "maybe", "reason": "x"}); code != http.StatusBadRequest {
		t.Fatalf("invalid choice: want 400, got %d %v", code, out)
	}
	code, out, _ = env.do(http.MethodPost, signalPath, "aaron", map[string]any{"choice": "approve", "reason": "ship it"})
	if code != http.StatusOK {
		t.Fatalf("signal: %d %v", code, out)
	}

	run = env.waitRunStatus(runID, "completed")
	steps = list(run, "stepStates")
	if len(steps) != 3 {
		t.Fatalf("want 3 steps, got %v", run)
	}
	step3 := steps[2].(map[string]any)
	out3 := str(step3, "output")
	for _, want := range []string{"Decision=approve", "Reason=ship it", step1Output} {
		if !strings.Contains(out3, want) {
			t.Fatalf("step3 output %q missing %q", out3, want)
		}
	}
	if str(run, "threadId") != threadID {
		t.Fatalf("thread changed: %q != %q", str(run, "threadId"), threadID)
	}
	if st := str(step3, "threadId"); st != "" && st != threadID {
		t.Fatalf("step3 thread %q != %q", st, threadID)
	}
}

func TestWorkflowRunCancel(t *testing.T) {
	env := newWorkflowEnv(t)
	t.Cleanup(env.close)

	wf := env.createWorkflow("aaron", map[string]any{
		"name":    "ask-only",
		"triggerType": "manual",
		"steps":   []any{askStep("Confirm?", "yes", "no")},
	})
	code, out, _ := env.do(http.MethodPost, "/v1/code/workflows/"+str(wf, "id")+"/runs", "aaron", map[string]any{"input": "x"})
	if code != http.StatusAccepted {
		t.Fatalf("trigger: %d %v", code, out)
	}
	runID := str(obj(t, out, "run"), "id")
	env.waitRunStatus(runID, "waiting_input")

	code, out, _ = env.do(http.MethodPost, "/v1/code/workflow-runs/"+runID+"/cancel", "aaron", nil)
	if code != http.StatusOK {
		t.Fatalf("cancel: %d %v", code, out)
	}
	run := obj(t, out, "run")
	if str(run, "status") != "cancelled" || run["pendingAsk"] != nil {
		t.Fatalf("cancelled run: %v", run)
	}

	code, out, _ = env.do(http.MethodPost, "/v1/code/workflow-runs/"+runID+"/signal", "aaron", map[string]any{"choice": "yes"})
	if code != http.StatusConflict {
		t.Fatalf("signal after cancel: want 409, got %d %v", code, out)
	}
}
