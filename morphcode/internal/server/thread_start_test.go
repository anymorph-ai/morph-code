package server

import (
	"context"
	"encoding/json"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestStartThreadInAnotherProject(t *testing.T) {
	h := newInProcessSnoozeHarness(t)
	s := h.srv
	script := newTurnScript()
	s.orch.Adapters[model.ProviderAgy] = script
	s.orch.Adapters[model.ProviderClaude] = script
	native := newTurnScript()
	s.orch.NativeCLIAdapters = map[model.Provider]harness.Adapter{model.ProviderClaude: native}
	create := func(member, name string) model.Project {
		p, err := h.st.CreateProject(model.Project{Name: name, MemberID: member, WorkspacePath: t.TempDir(), DefaultTarget: model.TargetLocal})
		if err != nil {
			t.Fatal(err)
		}
		return p
	}
	source, dest := create("aaron", "Sneaky"), create("aaron", "Morph")
	other := create("other", "Morph")
	th, err := h.st.CreateThread(model.Thread{MemberID: "aaron", ProjectID: source.ID, Model: "agy/gemini-4-neon-high", ReasoningEffort: model.EffortHigh})
	if err != nil {
		t.Fatal(err)
	}
	lt, _ := s.reserveTurnForMember(th.ID, "aaron")
	started, err := s.startTurn(lt, th, "aaron", model.PromptInput{Prompt: "source-only", AccessMode: model.AccessFullAccess})
	if err != nil {
		t.Fatal(err)
	}
	started.run()
	parent := script.call(t, 1)
	if parent.StartThread == nil {
		t.Fatal("no thread starter on a coding turn")
	}
	ctx := context.Background()
	launch := func(raw string) model.Thread {
		t.Helper()
		out, err := parent.StartThread.Call(ctx, json.RawMessage(raw))
		if err != nil {
			t.Fatal(err)
		}
		var reply struct {
			ThreadID string `json:"thread_id"`
			Link     string
			Status   model.ThreadStatus
		}
		if err := json.Unmarshal([]byte(out), &reply); err != nil || reply.Link != model.ThreadLink(reply.ThreadID) {
			t.Fatalf("bad link: %s", out)
		}
		h.waitIdle(reply.ThreadID)
		got, err := h.st.GetThread(reply.ThreadID)
		if err != nil || got.ProjectID != dest.ID || got.MemberID != "aaron" || got.ParentThreadID != "" || got.ExecutionTarget != model.TargetLocal || got.AccessMode != model.AccessFullAccess || (reply.Status != model.ThreadRunning && reply.Status != model.ThreadAwaitingApproval) {
			t.Fatalf("bad thread: %s %+v", out, got)
		}
		t.Log(out)
		return got
	}
	child := launch(`{"project":"morph","prompt":"fix ENG-42"}`)
	call := script.call(t, 2)
	if call.AccessMode != model.AccessFullAccess {
		t.Fatalf("first turn did not inherit full access: %q", call.AccessMode)
	}
	if child.Model != parent.ModelID || call.ReasoningEffort != model.EffortHigh || call.WorkspacePath != dest.WorkspacePath || call.ThreadID != child.ID || !strings.Contains(call.Prompt, "fix ENG-42") || strings.Contains(call.Prompt+call.HistorySummary, "source-only") {
		t.Fatalf("wrong inherited turn: %s %s %s", child.Model, call.ReasoningEffort, call.Prompt)
	}
	create("aaron", "MORPH")
	for _, raw := range []string{`{"project":"Morph","prompt":"x"}`, `{"project":"` + other.ID + `","prompt":"x"}`, `{"project":"missing","prompt":"x"}`, `{"project":"` + dest.ID + `","prompt":"x","model":"unknown"}`, `{"project":"` + dest.ID + `","prompt":"x","harness":"morphcode"}`} {
		if _, err := parent.StartThread.Call(ctx, json.RawMessage(raw)); err == nil {
			t.Fatalf("accepted %s", raw)
		}
	}
	if len(h.st.ListThreads("", "")) != 2 {
		t.Fatal("invalid requests created threads")
	}
	second := launch(`{"project":"` + dest.ID + `","title":"ENG-43","prompt":"fix ENG-43","model":"claude/claude-sonnet-5-5","effort":"max","harness":"morphcode"}`)
	call = script.call(t, 3)
	if second.Title != "ENG-43" || call.ModelID != "claude/claude-sonnet-5-5" || call.ReasoningEffort != model.EffortMax || call.ProviderHarnesses["claude"] != "morphcode" {
		t.Fatalf("wrong override: %s %s %s", second.Title, call.ModelID, call.ReasoningEffort)
	}
	nativeChild := launch(`{"project":"` + dest.ID + `","prompt":"check ENG-44","model":"Claude Sonnet 5.5","harness":"native"}`)
	nativeCall := native.call(t, 1)
	if nativeCall.ThreadID != nativeChild.ID || nativeCall.ReasoningEffort != parent.ReasoningEffort || s.threadHarnessSettings("aaron", nativeChild).ProviderHarnesses["claude"] != "native" || s.LoadHarnessSettings("aaron", dest.ID).ProviderHarnesses["claude"] != "morphcode" {
		t.Fatal("native override was not scoped to the new thread")
	}
	out, err := nativeCall.StartThread.Call(ctx, json.RawMessage(`{"project":"Sneaky","prompt":"check ENG-45","effort":"low"}`))
	if err != nil {
		t.Fatal(err)
	}
	inherited := native.call(t, 2)
	h.waitIdle(inherited.ThreadID)
	if inherited.ProjectID != source.ID || inherited.ModelID != nativeCall.ModelID || inherited.ReasoningEffort != model.EffortLow || !strings.Contains(out, inherited.ThreadID) {
		t.Fatalf("native inheritance failed: %s", out)
	}
}

func TestStartThreadRestrictionsAndAuto(t *testing.T) {
	h := newInProcessSnoozeHarness(t)
	for _, req := range []harness.TurnRequest{{AccessMode: model.AccessPlan}, {Unattended: true}, {IsStaff: true}, {IsInternalMemory: true}} {
		req.MemberID, req.ThreadID = "aaron", "cth-parent"
		if h.srv.newThreadStarter(req) != nil {
			t.Fatal("restricted turn can start work")
		}
	}
	p, err := h.st.CreateProject(model.Project{Name: "Morph", MemberID: "aaron", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	start := h.srv.newThreadStarter(harness.TurnRequest{MemberID: "aaron", ThreadID: "cth-parent", ModelID: "auto", ReasoningEffort: model.EffortXHigh, AutoDecision: &model.AutoRoutingDecision{ModelID: "agy/gemini-4-neon-xhigh"}})
	if _, err := start.Call(context.Background(), json.RawMessage(`{"project":"Morph","prompt":"홈택스"}`)); err != nil {
		t.Fatal(err)
	}
	threads := h.st.ListThreads("aaron", p.ID)
	if len(threads) != 1 || threads[0].AccessMode != model.AccessDefaultPermissions || threads[0].Model != "agy/gemini-4-neon-xhigh" || threads[0].ReasoningEffort != model.EffortXHigh {
		t.Fatalf("did not inherit effective auto model: %+v", threads)
	}
	h.waitIdle(threads[0].ID)
}
