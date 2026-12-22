package agent

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"
)

func startBackgroundJob(t *testing.T, env ToolEnv, command string) string {
	t.Helper()
	reg := NewDefaultRegistry(false)
	_, bashFn, _ := reg.Get("bash")
	args, _ := json.Marshal(map[string]any{"command": command, "run_in_background": true})
	out := bashFn(context.Background(), env, args)
	if out.IsError {
		t.Fatalf("start background job: %s", out.Text())
	}
	return "bg-1"
}

func TestBashStatusWaitForReturnsWhenOutputMatches(t *testing.T) {
	env := ToolEnv{WorkspacePath: t.TempDir(), BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()
	id := startBackgroundJob(t, env, "sleep 1; echo 'READY on 8080'; sleep 60")
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	start := time.Now()
	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":120,"wait_for":"READY on \\d+"}`))
	elapsed := time.Since(start)
	if out.IsError || !strings.Contains(out.Text(), "READY on 8080") {
		t.Fatalf("expected matched output, got %s", out.Text())
	}
	if !strings.Contains(out.Text(), "running") {
		t.Fatalf("job should still be running: %s", out.Text())
	}
	if elapsed > 10*time.Second {
		t.Fatalf("wait_for should return as soon as the pattern appears, took %s", elapsed)
	}
}

func TestBashStatusWaitsBeyondThirtySecondsUntilExit(t *testing.T) {
	if testing.Short() {
		t.Skip("slow")
	}
	env := ToolEnv{WorkspacePath: t.TempDir(), BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()
	if bashStatusMaxWait < 300*time.Second {
		t.Fatalf("bash_status max wait should allow multi-minute waits, got %s", bashStatusMaxWait)
	}
	id := startBackgroundJob(t, env, "sleep 2; echo done")
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")
	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":90}`))
	if !strings.Contains(out.Text(), "exited (code 0)") || !strings.Contains(out.Text(), "done") {
		t.Fatalf("expected job exit, got %s", out.Text())
	}
}

func TestBashStatusRejectsInvalidWaitPattern(t *testing.T) {
	env := ToolEnv{WorkspacePath: t.TempDir(), BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()
	id := startBackgroundJob(t, env, "sleep 5")
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")
	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":5,"wait_for":"("}`))
	if !out.IsError || !strings.Contains(out.Text(), "wait_for") {
		t.Fatalf("expected invalid regex error, got %s", out.Text())
	}
}

func TestBashStatusReturnsEarlyWhenUserSteers(t *testing.T) {
	env := ToolEnv{WorkspacePath: t.TempDir(), BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()
	id := startBackgroundJob(t, env, "sleep 60")
	steered := time.Now().Add(500 * time.Millisecond)
	env.SteerPending = func() bool { return time.Now().After(steered) }
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")
	start := time.Now()
	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":120}`))
	if time.Since(start) > 5*time.Second || !strings.Contains(out.Text(), "running") {
		t.Fatalf("expected early return on steering, took %s: %s", time.Since(start), out.Text())
	}
}

// The job prints the awaited text and exits between two polls: the exit must not hide the match.
func TestBashStatusWaitForMatchesOutputOfJobThatJustExited(t *testing.T) {
	for i := 0; i < 5; i++ {
		env := ToolEnv{WorkspacePath: t.TempDir(), BgJobs: NewBackgroundProcessManager()}
		id := startBackgroundJob(t, env, "sleep 0.3; echo SMOKE_READY")
		reg := NewDefaultRegistry(false)
		_, statusFn, _ := reg.Get("bash_status")
		out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":30,"wait_for":"SMOKE_READY"}`))
		env.BgJobs.Close()
		if !strings.Contains(out.Text(), `wait_for "SMOKE_READY" matched.`) {
			t.Fatalf("run %d: expected a match for output already printed, got %s", i, out.Text())
		}
	}
}
