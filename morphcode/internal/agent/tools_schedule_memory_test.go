package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type fakeScheduleOps struct {
	items []model.Schedule
	seq   int
}

func (f *fakeScheduleOps) Create(_ context.Context, in ScheduleCreateInput) (model.Schedule, error) {
	f.seq++
	sc := model.Schedule{
		ID:        fmt.Sprintf("sch-%d", f.seq),
		Title:     in.Title,
		Prompt:    in.Prompt,
		RRule:     in.RRule,
		OneShot:   in.AfterSeconds > 0 || in.RunAt != "",
		RunAt:     in.RunAt,
		Enabled:   true,
		NextRunAt: "2026-12-04T22:20:00Z",
	}
	if sc.Title == "" {
		sc.Title = in.Prompt
	}
	if in.BindToThread {
		sc.ThreadID = "th-1"
	}
	f.items = append(f.items, sc)
	return sc, nil
}

func (f *fakeScheduleOps) List(_ context.Context) ([]model.Schedule, error) {
	return append([]model.Schedule(nil), f.items...), nil
}

func (f *fakeScheduleOps) Delete(_ context.Context, id string) error {
	out := f.items[:0]
	found := false
	for _, it := range f.items {
		if it.ID == id {
			found = true
			continue
		}
		out = append(out, it)
	}
	if !found {
		return fmt.Errorf("not found")
	}
	f.items = out
	return nil
}

func execToolForTest(t *testing.T, reg *ToolRegistry, env ToolEnv, name string, rawArgs string) ToolOutput {
	t.Helper()
	_, h, ok := reg.Get(name)
	if !ok {
		t.Fatalf("tool %q not registered", name)
	}
	return h(context.Background(), env, json.RawMessage(rawArgs))
}

func TestScheduleToolsCreateListDeleteAndFriendlyIntervals(t *testing.T) {
	reg := NewDefaultRegistry(false)
	ops := &fakeScheduleOps{}
	env := ToolEnv{
		ThreadID:    "th-1",
		ScheduleOps: ops,
	}

	// 1. Recurring 5m loop
	out := execToolForTest(t, reg, env, "schedule_create", `{"prompt":"check CI","interval":"5m"}`)
	if out.IsError || !strings.Contains(out.Text(), "FREQ=MINUTELY;INTERVAL=5") {
		t.Fatalf("expected 5m recurring schedule, got err=%v text=%q", out.IsError, out.Text())
	}

	// 2. One-shot timer
	out = execToolForTest(t, reg, env, "schedule_create", `{"prompt":"check deploy","interval":"once:2m"}`)
	if out.IsError || len(ops.items) != 2 || !ops.items[1].OneShot {
		t.Fatalf("expected one-shot schedule, got err=%v items=%+v", out.IsError, ops.items)
	}

	// 3. List shows both
	out = execToolForTest(t, reg, env, "schedule_list", `{}`)
	if out.IsError || !strings.Contains(out.Text(), "sch-1") || !strings.Contains(out.Text(), "[this thread]") {
		t.Fatalf("unexpected list output: %q", out.Text())
	}

	// 4. Stop all loops on current_thread
	out = execToolForTest(t, reg, env, "schedule_delete", `{"id":"current_thread"}`)
	if out.IsError || len(ops.items) != 0 {
		t.Fatalf("expected all thread schedules deleted, got err=%v len=%d text=%q", out.IsError, len(ops.items), out.Text())
	}
}

func TestMemoryToolsAndProjectSkillsInjection(t *testing.T) {
	ws := t.TempDir()
	dataRoot := t.TempDir()

	// Create project-local skill in .agents/skills and member-global skill in dataRoot/members/aaron/skills
	projSkillDir := filepath.Join(ws, ".agents", "skills", "deploy-check")
	_ = os.MkdirAll(projSkillDir, 0o755)
	_ = os.WriteFile(filepath.Join(projSkillDir, "SKILL.md"), []byte("---\ndescription: Verify production deploys cleanly\n---\n"), 0o644)

	globalSkillDir := filepath.Join(dataRoot, "members", "aaron", "skills", "team-notes")
	_ = os.MkdirAll(globalSkillDir, 0o755)
	_ = os.WriteFile(filepath.Join(globalSkillDir, "SKILL.md"), []byte("---\nauto-invoke: true\ndescription: Shared team conventions\n---\n"), 0o644)

	reg := NewDefaultRegistry(false)
	env := ToolEnv{
		WorkspacePath: ws,
		DataRoot:      dataRoot,
		MemberID:      "aaron",
		ProjectID:     "proj-morph",
	}

	// Write project & global memory
	out := execToolForTest(t, reg, env, "memory_write", `{"scope":"project","content":"Always run swift test with DEVELOPER_DIR set"}`)
	if out.IsError {
		t.Fatalf("memory_write project failed: %s", out.Text())
	}
	out = execToolForTest(t, reg, env, "memory_write", `{"scope":"global","content":"Prefer concise Korean replies"}`)
	if out.IsError {
		t.Fatalf("memory_write global failed: %s", out.Text())
	}

	readOut := execToolForTest(t, reg, env, "memory_read", `{}`)
	if readOut.IsError || !strings.Contains(readOut.Text(), "DEVELOPER_DIR") || !strings.Contains(readOut.Text(), "concise Korean") {
		t.Fatalf("unexpected memory_read: %s", readOut.Text())
	}

	prompt := BuildSystemPrompt(SystemPromptOptions{
		WorkspacePath: ws,
		DataRoot:      dataRoot,
		MemberID:      "aaron",
		ProjectID:     "proj-morph",
		AccessMode:    model.AccessFullAccess,
	})
	for _, want := range []string{
		"Persistent Member Memory",
		"Prefer concise Korean replies",
		"Persistent Project Memory",
		"Always run swift test with DEVELOPER_DIR set",
		"deploy-check",
		"Verify production deploys cleanly",
		"team-notes",
	} {
		if !strings.Contains(prompt, want) {
			t.Fatalf("expected %q in system prompt:\n%s", want, prompt)
		}
	}
}
