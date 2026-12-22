package agent

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestNormalizeThreadTitle(t *testing.T) {
	cases := []struct {
		in, want string
		wantErr  bool
	}{
		{in: "  고객사 A 운영  ", want: "고객사 A 운영"},
		{in: "line one\n\tline   two", want: "line one line two"},
		{in: "\"따옴표 제목\"", want: "따옴표 제목"},
		{in: "   ", wantErr: true},
		{in: "", wantErr: true},
	}
	for _, tc := range cases {
		got, err := NormalizeThreadTitle(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("NormalizeThreadTitle(%q) = %q, want error", tc.in, got)
			}
			continue
		}
		if err != nil || got != tc.want {
			t.Errorf("NormalizeThreadTitle(%q) = %q, %v; want %q", tc.in, got, err, tc.want)
		}
	}
	long, err := NormalizeThreadTitle(strings.Repeat("가", MaxThreadTitleRunes+40))
	if err != nil || utf8.RuneCountInString(long) != MaxThreadTitleRunes {
		t.Fatalf("long title should be clipped to %d runes, got %d (%v)", MaxThreadTitleRunes, utf8.RuneCountInString(long), err)
	}
}

func TestStartThreadTool(t *testing.T) {
	reg := NewDefaultRegistry(false)
	def, _, ok := reg.Get("start_thread")
	if !ok || !def.Mutating || def.ReadOnly {
		t.Fatalf("must register as a mutation: %+v", def)
	}
	if _, _, ok := NewStaffRegistry(false).Get(def.Name); ok {
		t.Fatal("staff must not launch code threads")
	}
	var calls int
	env := ToolEnv{StartThread: func(_ context.Context, in ThreadStartInput) (string, error) {
		calls++
		if in.Project != "Morph" || in.Prompt != "fix ENG-42" || in.Model != "" || in.Effort != "" || in.Harness != "" {
			t.Fatalf("unexpected defaults: %+v", in)
		}
		return "started", nil
	}}
	valid := `{"project":" Morph ","prompt":" fix ENG-42 "}`
	if out := execToolForTest(t, reg, env, def.Name, valid); out.IsError || out.Text() != "started" {
		t.Fatal(out.Text())
	}
	for _, raw := range []string{`{}`, `{"project":"Morph","prompt":" "}`, `{"project":"Morph","prompt":"x","effort":"odd"}`, `{"project":"Morph","prompt":"x","harness":"odd"}`, `{"project":"Morph","prompt":"x","access_mode":"full_access"}`} {
		if out := execToolForTest(t, reg, env, def.Name, raw); !out.IsError {
			t.Errorf("accepted %s", raw)
		}
	}
	if out := execToolForTest(t, reg, ToolEnv{}, def.Name, valid); !out.IsError || calls != 1 {
		t.Fatalf("unbound tool: %s, calls: %d", out.Text(), calls)
	}
}

func TestRenameThreadToolRenamesCurrentThread(t *testing.T) {
	reg := NewDefaultRegistry(false)
	def, _, ok := reg.Get(RenameThreadToolName)
	if !ok {
		t.Fatalf("%s must be registered in the default coding registry", RenameThreadToolName)
	}
	if def.Mutating {
		t.Fatalf("%s only edits the thread's own title; it must not require a workspace-mutation approval", RenameThreadToolName)
	}
	var params map[string]any
	raw, _ := json.Marshal(def.Parameters)
	_ = json.Unmarshal(raw, &params)
	if req, _ := params["required"].([]any); len(req) != 1 || req[0] != "title" {
		t.Fatalf("expected required [title], got %v", params["required"])
	}

	var gotTitle string
	env := ToolEnv{
		ThreadID: "th-1",
		RenameThread: func(_ context.Context, title string) (string, error) {
			gotTitle = title
			return title, nil
		},
	}
	out := execToolForTest(t, reg, env, RenameThreadToolName, `{"title":"  [고객사] 무신사 CS 운영\n"}`)
	if out.IsError {
		t.Fatalf("rename failed: %s", out.Text())
	}
	if gotTitle != "[고객사] 무신사 CS 운영" {
		t.Fatalf("callback received %q", gotTitle)
	}
	if !strings.Contains(out.Text(), "[고객사] 무신사 CS 운영") {
		t.Fatalf("tool output should echo new title, got %q", out.Text())
	}

	if out := execToolForTest(t, reg, env, RenameThreadToolName, `{"title":"   "}`); !out.IsError {
		t.Fatalf("empty title must be rejected")
	}
	if out := execToolForTest(t, reg, ToolEnv{}, RenameThreadToolName, `{"title":"x"}`); !out.IsError || !strings.Contains(out.Text(), "not available") {
		t.Fatalf("missing callback must report unavailability, got %q", out.Text())
	}
	if title := ToolDisplayTitle(RenameThreadToolName, json.RawMessage(`{"title":"새 제목"}`)); !strings.Contains(title, "새 제목") {
		t.Fatalf("display title should include the new title, got %q", title)
	}
}

func TestRenameThreadToolNotInStaffRegistry(t *testing.T) {
	if _, _, ok := NewStaffRegistry(false).Get(RenameThreadToolName); ok {
		t.Fatalf("%s is a Morph Code thread tool and should not be in the Staff registry", RenameThreadToolName)
	}
}

// fakeThreadOps records what the thread tools asked the daemon for.
type fakeThreadOps struct {
	read      ThreadReadInput
	readCalls int
	list      ThreadListInput
	err       error
}

func (f *fakeThreadOps) Read(_ context.Context, in ThreadReadInput) (string, error) {
	f.read = in
	f.readCalls++
	return "thread " + in.ThreadID, f.err
}

func (f *fakeThreadOps) List(_ context.Context, in ThreadListInput) (string, error) {
	f.list = in
	return "threads", f.err
}

// read_thread and list_threads read the member's other threads: registered for coding turns, never a workspace
// mutation, safe to run beside other reads, and kept in a read-only worker's registry.
func TestThreadReadToolsAreReadOnlyBuiltins(t *testing.T) {
	reg := NewDefaultRegistry(false)
	reg.RemoveMutating()
	for _, name := range []string{ReadThreadToolName, ListThreadsToolName} {
		def, _, ok := reg.Get(name)
		if !ok {
			t.Fatalf("%s must stay registered for a read-only worker", name)
		}
		if def.Mutating || !def.ReadOnly {
			t.Fatalf("%s reads only: mutating=%v readOnly=%v", name, def.Mutating, def.ReadOnly)
		}
		if _, _, ok := NewStaffRegistry(false).Get(name); ok {
			t.Fatalf("%s is a Morph Code thread tool and should not be in the Staff registry", name)
		}
	}
	def, _, _ := reg.Get(ReadThreadToolName)
	raw, _ := json.Marshal(def.Parameters)
	var params map[string]any
	_ = json.Unmarshal(raw, &params)
	if req, _ := params["required"].([]any); len(req) != 1 || req[0] != "thread_id" {
		t.Fatalf("read_thread requires thread_id only, got %v", params["required"])
	}
}

func TestReadThreadToolTakesIDOrLinkAndClampsPaging(t *testing.T) {
	reg := NewDefaultRegistry(false)
	ops := &fakeThreadOps{}
	env := ToolEnv{ThreadID: "cth-self", ThreadOps: ops}

	out := execToolForTest(t, reg, env, ReadThreadToolName,
		`{"thread_id":" morph://code/thread/cth-1797062789404866000-76 ","limit":500,"before":" cmsg-9 ","query":"  예열 ","include_steps":true}`)
	if out.IsError || out.Text() != "thread cth-1797062789404866000-76" {
		t.Fatalf("read_thread by link: error=%v text=%q", out.IsError, out.Text())
	}
	want := ThreadReadInput{ThreadID: "cth-1797062789404866000-76", Limit: MaxThreadReadMessages, Before: "cmsg-9", Query: "예열", IncludeSteps: true}
	if ops.read != want {
		t.Fatalf("read input:\nwant %+v\ngot  %+v", want, ops.read)
	}

	execToolForTest(t, reg, env, ReadThreadToolName, `{"thread_id":"cth-2","message_id":"cmsg-3"}`)
	if want := (ThreadReadInput{ThreadID: "cth-2", Limit: DefaultThreadReadMessages, MessageID: "cmsg-3"}); ops.read != want {
		t.Fatalf("read input with defaults:\nwant %+v\ngot  %+v", want, ops.read)
	}

	for _, bad := range []string{`{}`, `{"thread_id":"  "}`, `{"thread_id":"two words"}`, `{"thread_id":"morph://code/thread/"}`} {
		if out := execToolForTest(t, reg, env, ReadThreadToolName, bad); !out.IsError {
			t.Fatalf("read_thread %s must be rejected, got %q", bad, out.Text())
		}
	}
	if out := execToolForTest(t, reg, ToolEnv{}, ReadThreadToolName, `{"thread_id":"cth-1"}`); !out.IsError || !strings.Contains(out.Text(), "not available") {
		t.Fatalf("missing ThreadOps must report unavailability, got %q", out.Text())
	}
	ops.err = context.DeadlineExceeded
	if out := execToolForTest(t, reg, env, ReadThreadToolName, `{"thread_id":"cth-1"}`); !out.IsError {
		t.Fatal("a failed read must be a tool error")
	}
	if title := ToolDisplayTitle(ReadThreadToolName, json.RawMessage(`{"thread_id":"morph://code/thread/cth-7"}`)); !strings.Contains(title, "cth-7") || strings.Contains(title, "morph://") {
		t.Fatalf("display title should name the thread id, got %q", title)
	}
}

func TestListThreadsToolNormalizesFilters(t *testing.T) {
	reg := NewDefaultRegistry(false)
	ops := &fakeThreadOps{}
	env := ToolEnv{ThreadID: "cth-self", ThreadOps: ops}

	if out := execToolForTest(t, reg, env, ListThreadsToolName, `{}`); out.IsError || out.Text() != "threads" {
		t.Fatalf("list_threads without filters: error=%v text=%q", out.IsError, out.Text())
	}
	if want := (ThreadListInput{Limit: DefaultThreadListLimit}); ops.list != want {
		t.Fatalf("default list input:\nwant %+v\ngot  %+v", want, ops.list)
	}

	execToolForTest(t, reg, env, ListThreadsToolName,
		`{"query":"  SERP  예열 ","project_id":" cpr-1 ","status":" Running ","include_archived":true,"limit":999}`)
	want := ThreadListInput{Query: "SERP 예열", ProjectID: "cpr-1", Status: "running", IncludeArchived: true, Limit: MaxThreadListLimit}
	if ops.list != want {
		t.Fatalf("list input:\nwant %+v\ngot  %+v", want, ops.list)
	}

	if out := execToolForTest(t, reg, env, ListThreadsToolName, `{"status":"sleeping"}`); !out.IsError || !strings.Contains(out.Text(), "awaiting_approval") {
		t.Fatalf("an unknown status must be rejected naming the valid ones, got %q", out.Text())
	}
	if out := execToolForTest(t, reg, ToolEnv{}, ListThreadsToolName, `{}`); !out.IsError || !strings.Contains(out.Text(), "not available") {
		t.Fatalf("missing ThreadOps must report unavailability, got %q", out.Text())
	}
	if title := ToolDisplayTitle(ListThreadsToolName, json.RawMessage(`{"query":"SERP"}`)); !strings.Contains(title, "SERP") {
		t.Fatalf("display title should include the query, got %q", title)
	}
}

func TestReadThreadToolShortCircuitsSelfDumpUnlessFiltered(t *testing.T) {
	reg := NewDefaultRegistry(false)
	ops := &fakeThreadOps{}
	env := ToolEnv{ThreadID: "cth-self", ThreadOps: ops}

	for _, raw := range []string{
		`{"thread_id":"cth-self"}`,
		`{"thread_id":"morph://code/thread/cth-self","limit":50}`,
	} {
		out := execToolForTest(t, reg, env, ReadThreadToolName, raw)
		if out.IsError {
			t.Fatalf("self read %s should return concise guidance, got error: %s", raw, out.Text())
		}
		if !strings.Contains(out.Text(), "cth-self") || !strings.Contains(out.Text(), "already the current thread") || !strings.Contains(out.Text(), "query") {
			t.Fatalf("unexpected self-read guidance for %s: %q", raw, out.Text())
		}
		if ops.readCalls != 0 {
			t.Fatalf("self read %s must not invoke ThreadOps.Read, got %d calls", raw, ops.readCalls)
		}
	}

	// Explicit history lookups on the current thread must still pass through.
	for i, raw := range []string{
		`{"thread_id":"cth-self","query":"compacted note"}`,
		`{"thread_id":"cth-self","before":"cmsg-10"}`,
		`{"thread_id":"cth-self","message_id":"cmsg-1"}`,
	} {
		out := execToolForTest(t, reg, env, ReadThreadToolName, raw)
		if out.IsError || out.Text() != "thread cth-self" {
			t.Fatalf("filtered self read %s failed: err=%v text=%q", raw, out.IsError, out.Text())
		}
		if ops.readCalls != i+1 {
			t.Fatalf("filtered self read %s expected %d calls, got %d", raw, i+1, ops.readCalls)
		}
	}
}
