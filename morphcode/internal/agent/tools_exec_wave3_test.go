package agent

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

var bgJobIDRe = regexp.MustCompile(`Started background job (bg-\d+)`)

func startBgJobWithID(t *testing.T, env ToolEnv, command string) (jobID string, startText string) {
	t.Helper()
	reg := NewDefaultRegistry(false)
	_, bashFn, _ := reg.Get("bash")
	args, err := json.Marshal(map[string]any{"command": command, "run_in_background": true})
	if err != nil {
		t.Fatalf("marshal bash args: %v", err)
	}
	out := bashFn(context.Background(), env, args)
	if out.IsError {
		t.Fatalf("start background job failed: %s", out.Text())
	}
	m := bgJobIDRe.FindStringSubmatch(out.Text())
	if len(m) < 2 {
		t.Fatalf("could not parse background job id from %q", out.Text())
	}
	return m[1], out.Text()
}

func extractSpillPath(t *testing.T, text string) string {
	t.Helper()
	re := regexp.MustCompile(`full output saved to ([^\];\s]+)`)
	m := re.FindStringSubmatch(text)
	if len(m) < 2 {
		t.Fatalf("expected temp spill path in output, got:\n%s", text)
	}
	return m[1]
}

func TestBashStatusIncrementalDeltaAndCompactSummary(t *testing.T) {
	ws := t.TempDir()
	gate := filepath.Join(ws, "proceed")
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	// Build a >3KB multi-line command to verify the header summary stays 1-line and <=120 chars.
	padding := strings.Repeat("# padding comment line to exceed three kilobytes of shell script\n", 55)
	cmd := padding +
		"echo PHASE_1\n" +
		"while [ ! -f \"" + gate + "\" ]; do sleep 0.05; done\n" +
		"echo PHASE_2\n" +
		"echo ERR_PHASE_2 >&2\n" +
		"sleep 30\n"
	if len(cmd) < 3000 {
		t.Fatalf("test command should be >3KB, got %d", len(cmd))
	}

	id, startText := startBgJobWithID(t, env, cmd)
	if !strings.Contains(startText, `wait_seconds=30`) || !strings.Contains(startText, `wait_for="..."`) {
		t.Fatalf("startup message should show wait_seconds=30 and wait_for hint, got:\n%s", startText)
	}
	if len(startText) > 500 {
		t.Fatalf("startup message should summarize huge commands instead of echoing 3KB, got %d bytes", len(startText))
	}

	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	// Poll 1: wait for PHASE_1.
	p1 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":10,"wait_for":"PHASE_1"}`))
	if p1.IsError {
		t.Fatalf("poll 1 failed: %s", p1.Text())
	}
	if !strings.Contains(p1.Text(), "PHASE_1") || strings.Contains(p1.Text(), "PHASE_2") {
		t.Fatalf("poll 1 expected only PHASE_1, got:\n%s", p1.Text())
	}
	// Check compact 1-line Command header <= 120 chars.
	var cmdLine string
	for _, line := range strings.Split(p1.Text(), "\n") {
		if strings.HasPrefix(line, "Command: ") {
			cmdLine = strings.TrimPrefix(line, "Command: ")
			break
		}
	}
	if cmdLine == "" {
		t.Fatalf("missing Command header in:\n%s", p1.Text())
	}
	if utf8.RuneCountInString(cmdLine) > 120 {
		t.Fatalf("command summary must be <=120 chars, got %d: %q", utf8.RuneCountInString(cmdLine), cmdLine)
	}

	// Poll 2: no new output yet.
	p2 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":0}`))
	if p2.IsError {
		t.Fatalf("poll 2 failed: %s", p2.Text())
	}
	if !strings.Contains(p2.Text(), "(no new output since last poll)") {
		t.Fatalf("poll 2 should report no new output, got:\n%s", p2.Text())
	}
	if strings.Contains(p2.Text(), "PHASE_1") {
		t.Fatalf("poll 2 must not repeat already-returned PHASE_1:\n%s", p2.Text())
	}

	// Release gate so job emits PHASE_2 + ERR_PHASE_2.
	if err := os.WriteFile(gate, []byte("go"), 0o644); err != nil {
		t.Fatalf("write gate: %v", err)
	}

	// Poll 3: delta should contain PHASE_2 and ERR_PHASE_2, NOT PHASE_1.
	p3 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":10,"wait_for":"ERR_PHASE_2"}`))
	if p3.IsError {
		t.Fatalf("poll 3 failed: %s", p3.Text())
	}
	if !strings.Contains(p3.Text(), "PHASE_2") || !strings.Contains(p3.Text(), "ERR_PHASE_2") {
		t.Fatalf("poll 3 missing new delta output:\n%s", p3.Text())
	}
	if strings.Contains(p3.Text(), "PHASE_1") {
		t.Fatalf("poll 3 delta must not repeat PHASE_1:\n%s", p3.Text())
	}

	// Poll 4: full_output=true returns everything from the start.
	p4 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","full_output":true}`))
	if p4.IsError {
		t.Fatalf("poll 4 failed: %s", p4.Text())
	}
	if !strings.Contains(p4.Text(), "PHASE_1") || !strings.Contains(p4.Text(), "PHASE_2") || !strings.Contains(p4.Text(), "ERR_PHASE_2") {
		t.Fatalf("full_output=true should include all output, got:\n%s", p4.Text())
	}
}

func TestBashStatusFinishedLargeOutputSpillsTempFile(t *testing.T) {
	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	// Produce >24KB of stdout so head+tail truncation & temp file spill trigger on completion.
	id, _ := startBgJobWithID(t, env, `awk 'BEGIN { for (i=1; i<=1000; i++) printf("line-%04d: the quick brown fox jumps over the lazy dog\n", i) }'`)
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":15}`))
	if out.IsError {
		t.Fatalf("expected exit 0 not error, got:\n%s", out.Text())
	}
	if out.ExitCode == nil || *out.ExitCode != 0 {
		t.Fatalf("expected ExitCode=0, got %v", out.ExitCode)
	}
	if !strings.Contains(out.Text(), "exited (code 0)") {
		t.Fatalf("expected exited (code 0), got:\n%s", out.Text())
	}
	spillPath := extractSpillPath(t, out.Text())
	defer os.Remove(spillPath)

	data, err := os.ReadFile(spillPath)
	if err != nil {
		t.Fatalf("read spilled log %s: %v", spillPath, err)
	}
	if !strings.Contains(string(data), "line-0500:") || !strings.Contains(string(data), "line-1000:") {
		t.Fatalf("spilled file missing middle/end lines")
	}
}

func TestBashStatusJobIDsWaitAnyReturnsOnFirstFinish(t *testing.T) {
	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	idFast, _ := startBgJobWithID(t, env, "sleep 0.25; echo FAST_JOB_DONE")
	idSlow, _ := startBgJobWithID(t, env, "sleep 60")

	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	args, _ := json.Marshal(map[string]any{
		"job_ids":      []string{idFast, idSlow},
		"wait_seconds": 15,
	})
	start := time.Now()
	out := statusFn(context.Background(), env, args)
	elapsed := time.Since(start)

	if out.IsError {
		t.Fatalf("wait_any unexpected error: %s", out.Text())
	}
	if elapsed > 5*time.Second {
		t.Fatalf("wait_any should return as soon as first job finishes, took %s", elapsed)
	}
	txt := out.Text()
	if !strings.Contains(txt, "Job "+idFast+": exited (code 0)") || !strings.Contains(txt, "FAST_JOB_DONE") {
		t.Fatalf("expected fast job completed in output, got:\n%s", txt)
	}
	if !strings.Contains(txt, "Job "+idSlow+": running") {
		t.Fatalf("expected slow job still running in output, got:\n%s", txt)
	}
}

func TestBashStatusJobIDsWaitForAndFailedJob(t *testing.T) {
	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	// Missing both job_id and job_ids returns clear error.
	emptyOut := statusFn(context.Background(), env, json.RawMessage(`{}`))
	if !emptyOut.IsError || !strings.Contains(emptyOut.Text(), "job_id or job_ids is required") {
		t.Fatalf("expected missing job_id error, got: %s", emptyOut.Text())
	}

	// wait_any with wait_for returns as soon as any running job matches.
	idA, _ := startBgJobWithID(t, env, "sleep 60")
	idB, _ := startBgJobWithID(t, env, "sleep 0.2; echo SERVICE_B_READY; sleep 60")
	waitForArgs, _ := json.Marshal(map[string]any{
		"job_ids":      []string{idA, idB, idB}, // duplicate ID should deduplicate
		"wait_seconds": 15,
		"wait_for":     "SERVICE_B_READY",
	})
	start := time.Now()
	wfOut := statusFn(context.Background(), env, waitForArgs)
	if wfOut.IsError || time.Since(start) > 5*time.Second {
		t.Fatalf("wait_any wait_for failed or too slow (%s): %s", time.Since(start), wfOut.Text())
	}
	if !strings.Contains(wfOut.Text(), `wait_for "SERVICE_B_READY" matched.`) {
		t.Fatalf("expected wait_for match in output:\n%s", wfOut.Text())
	}
	if strings.Count(wfOut.Text(), "Job "+idB+":") != 1 {
		t.Fatalf("duplicate job_id should be deduplicated, got:\n%s", wfOut.Text())
	}

	// wait_any where one job fails sets IsError=true and ExitCode to the failing exit code.
	idFail, _ := startBgJobWithID(t, env, "sleep 0.2; echo fail-msg >&2; exit 7")
	failArgs, _ := json.Marshal(map[string]any{
		"job_ids":      []string{idA, idFail},
		"wait_seconds": 15,
	})
	failOut := statusFn(context.Background(), env, failArgs)
	if !failOut.IsError {
		t.Fatalf("expected IsError=true when a job in job_ids exits non-zero:\n%s", failOut.Text())
	}
	if failOut.ExitCode == nil || *failOut.ExitCode != 7 {
		t.Fatalf("expected ExitCode=7, got %v", failOut.ExitCode)
	}
}

func TestBashStatusZeroWaitAntiSpinAutoDelayAndHint(t *testing.T) {
	if bashStatusMaxWait != 600*time.Second {
		t.Fatalf("expected bashStatusMaxWait=600s, got %s", bashStatusMaxWait)
	}
	prevDelay := zeroWaitAutoDelay
	zeroWaitAutoDelay = 50 * time.Millisecond
	defer func() { zeroWaitAutoDelay = prevDelay }()

	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	id, _ := startBgJobWithID(t, env, "sleep 30")
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	// 1st zero-wait poll with no output: no auto-wait yet.
	start1 := time.Now()
	p1 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":0}`))
	dur1 := time.Since(start1)
	if p1.IsError {
		t.Fatalf("poll 1 failed: %s", p1.Text())
	}
	if strings.Contains(p1.Text(), "wait_seconds=30") {
		t.Fatalf("first zero-wait poll should not trigger anti-spin hint yet:\n%s", p1.Text())
	}
	if dur1 >= 40*time.Millisecond {
		t.Fatalf("first zero-wait poll should return immediately, took %s", dur1)
	}

	// 2nd consecutive zero-wait poll with no new output: auto-wait triggers + hint appended.
	start2 := time.Now()
	p2 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":0}`))
	dur2 := time.Since(start2)
	if p2.IsError {
		t.Fatalf("poll 2 failed: %s", p2.Text())
	}
	if dur2 < 40*time.Millisecond {
		t.Fatalf("second consecutive zero-wait poll should auto-wait ~%s, only took %s", zeroWaitAutoDelay, dur2)
	}
	if !strings.Contains(p2.Text(), "wait_seconds=30") {
		t.Fatalf("expected wait_seconds=30 hint after consecutive zero-wait polls, got:\n%s", p2.Text())
	}

	// Verify SteerPending cuts even anti-spin auto-wait short immediately.
	zeroWaitAutoDelay = 5 * time.Second
	env.SteerPending = func() bool { return true }
	start3 := time.Now()
	p3 := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":0}`))
	dur3 := time.Since(start3)
	if p3.IsError || dur3 > 1*time.Second {
		t.Fatalf("SteerPending should return early from auto-wait, took %s: %s", dur3, p3.Text())
	}
}

func TestBashStatusNonZeroExitSetsIsErrorAndExitCode(t *testing.T) {
	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws, BgJobs: NewBackgroundProcessManager()}
	defer env.BgJobs.Close()

	id, _ := startBgJobWithID(t, env, "echo boom >&2; exit 42")
	reg := NewDefaultRegistry(false)
	_, statusFn, _ := reg.Get("bash_status")

	out := statusFn(context.Background(), env, json.RawMessage(`{"job_id":"`+id+`","wait_seconds":10}`))
	if !out.IsError {
		t.Fatalf("expected IsError=true for non-zero exit job, got false:\n%s", out.Text())
	}
	if out.ExitCode == nil || *out.ExitCode != 42 {
		t.Fatalf("expected ExitCode=42, got %v", out.ExitCode)
	}
	if !strings.Contains(out.Text(), "exited (code 42)") || !strings.Contains(out.Text(), "boom") {
		t.Fatalf("expected exit code 42 and stderr in output, got:\n%s", out.Text())
	}
}

func TestExecBashMissingCwdReturnsActionableError(t *testing.T) {
	ws := t.TempDir()
	env := ToolEnv{WorkspacePath: ws}

	// Missing explicit cwd subdir.
	missingSub := filepath.Join(ws, "deleted-worktree")
	raw, _ := json.Marshal(map[string]any{"command": "pwd", "cwd": missingSub})
	out := execBashTool(context.Background(), env, raw)
	if !out.IsError {
		t.Fatalf("expected error for missing cwd")
	}
	if !strings.Contains(out.Text(), "does not exist; pass a valid cwd or workspace root") {
		t.Fatalf("expected actionable missing cwd error, got: %s", out.Text())
	}
	if strings.Contains(out.Text(), "fork/exec") {
		t.Fatalf("should fail pre-flight before fork/exec, got: %s", out.Text())
	}

	// Missing WorkspacePath itself (deleted session workspace).
	envDeleted := ToolEnv{WorkspacePath: missingSub}
	raw2, _ := json.Marshal(map[string]any{"command": "pwd"})
	out2 := execBashTool(context.Background(), envDeleted, raw2)
	if !out2.IsError || !strings.Contains(out2.Text(), "does not exist; pass a valid cwd or workspace root") {
		t.Fatalf("expected actionable missing workspace error, got: %s", out2.Text())
	}

	// File passed as cwd instead of directory.
	filePath := filepath.Join(ws, "not-a-dir.txt")
	if err := os.WriteFile(filePath, []byte("hi"), 0o644); err != nil {
		t.Fatalf("write file: %v", err)
	}
	raw3, _ := json.Marshal(map[string]any{"command": "pwd", "cwd": filePath})
	out3 := execBashTool(context.Background(), env, raw3)
	if !out3.IsError || !strings.Contains(out3.Text(), "not a directory") {
		t.Fatalf("expected not-a-directory error, got: %s", out3.Text())
	}
}

func TestExecBashTimeoutAliasWorks(t *testing.T) {
	env := ToolEnv{WorkspacePath: t.TempDir()}
	raw, _ := json.Marshal(map[string]any{
		"command": "sleep 15",
		"timeout": 1,
	})
	start := time.Now()
	out := execBashTool(context.Background(), env, raw)
	elapsed := time.Since(start)

	if !out.IsError {
		t.Fatalf("expected timeout error, got: %s", out.Text())
	}
	if !strings.Contains(out.Text(), "[command timed out after 1s]") {
		t.Fatalf("expected timeout message for 1s, got: %s", out.Text())
	}
	if elapsed > 5*time.Second {
		t.Fatalf("timeout alias should cancel after ~1s, took %s", elapsed)
	}
}

func TestExecBashDarwinTimeoutNotFoundHint(t *testing.T) {
	const wantHint = "(macOS has no GNU timeout; use the bash tool's timeout_seconds parameter instead)"

	// Unit checks across OS/exit-code combinations.
	if got := darwinTimeoutHint("darwin", 127, "/bin/bash: timeout: command not found\n"); got != wantHint {
		t.Fatalf("expected hint on darwin exit 127, got %q", got)
	}
	if got := darwinTimeoutHint("darwin", 127, "zsh:1: command not found: timeout\n"); got != wantHint {
		t.Fatalf("expected hint for zsh format on darwin, got %q", got)
	}
	if got := darwinTimeoutHint("linux", 127, "/bin/bash: timeout: command not found\n"); got != "" {
		t.Fatalf("expected no hint on linux, got %q", got)
	}
	if got := darwinTimeoutHint("darwin", 1, "timeout: command not found"); got != "" {
		t.Fatalf("expected no hint on exit 1, got %q", got)
	}

	// Live execution check on macOS when timeout is absent from PATH.
	if runtime.GOOS == "darwin" {
		env := ToolEnv{WorkspacePath: t.TempDir()}
		raw, _ := json.Marshal(map[string]any{
			"command": "PATH=/nonexistent timeout 1 true",
		})
		out := execBashTool(context.Background(), env, raw)
		if !out.IsError || out.ExitCode == nil || *out.ExitCode != 127 {
			t.Fatalf("expected exit 127 error, got isErr=%v exit=%v text=%s", out.IsError, out.ExitCode, out.Text())
		}
		if !strings.Contains(out.Text(), wantHint) {
			t.Fatalf("expected darwin timeout hint in output, got:\n%s", out.Text())
		}
	}
}

func TestHeadTailTruncateUTF8Safe(t *testing.T) {
	// 3-byte Korean runes + 4-byte emoji runes.
	korean := strings.Repeat("가나다라마바사아자차카타파하", 40)
	emoji := strings.Repeat("😀🚀🎉🔥✨", 40)
	combined := korean + emoji

	for _, headMax := range []int{1, 2, 3, 4, 5, 10, 11, 12, 13, 17, 100} {
		for _, tailMax := range []int{1, 2, 3, 4, 5, 10, 11, 12, 13, 17, 100} {
			for name, sample := range map[string]string{"korean": korean, "emoji": emoji, "combined": combined} {
				got := headTailTruncate(sample, headMax, tailMax)
				if !utf8.ValidString(got) {
					t.Fatalf("%s head=%d tail=%d produced invalid UTF-8: %q", name, headMax, tailMax, got)
				}
				if !strings.Contains(got, "bytes truncated") {
					t.Fatalf("%s head=%d tail=%d expected truncation marker, got len=%d", name, headMax, tailMax, len(got))
				}
			}
		}
	}
}

func TestExecBashAutoSpillsLargeInlineBase64(t *testing.T) {
	env := ToolEnv{WorkspacePath: t.TempDir()}

	// Case 1: data:image/png;base64,... blob > 2KB inside JSON stdout.
	rawData := bytes.Repeat([]byte("MorphPNGSampleData0123456789!@#"), 90) // ~2.8KB raw -> ~3.7KB base64
	b64Payload := base64.StdEncoding.EncodeToString(rawData)
	dataURI := "data:image/png;base64," + b64Payload
	payloadFile := filepath.Join(env.WorkspacePath, "datauri.json")
	fullJSON := `{"status":"ok","image":"` + dataURI + `","footer":"kept"}`
	if err := os.WriteFile(payloadFile, []byte(fullJSON+"\n"), 0o644); err != nil {
		t.Fatalf("write payload: %v", err)
	}

	rawArgs, _ := json.Marshal(map[string]any{"command": "cat " + payloadFile})
	out := execBashTool(context.Background(), env, rawArgs)
	if out.IsError {
		t.Fatalf("unexpected error: %s", out.Text())
	}
	if strings.Contains(out.Text(), b64Payload[:64]) || strings.Contains(out.Stdout, b64Payload[:64]) {
		t.Fatalf("giant data URI base64 should be omitted from tool output:\n%s", out.Text())
	}
	if !strings.Contains(out.Text(), `"status":"ok"`) || !strings.Contains(out.Text(), `"footer":"kept"`) {
		t.Fatalf("surrounding JSON should stay intact, got:\n%s", out.Text())
	}
	if !strings.Contains(out.Text(), "data:image/png;base64") {
		t.Fatalf("placeholder should mention data URI prefix, got:\n%s", out.Text())
	}
	spillPath := extractSpillPath(t, out.Text())
	defer os.Remove(spillPath)
	spilledBytes, err := os.ReadFile(spillPath)
	if err != nil {
		t.Fatalf("read spill file %s: %v", spillPath, err)
	}
	if !strings.Contains(string(spilledBytes), dataURI) {
		t.Fatalf("spilled file must preserve full original base64 payload")
	}

	// Case 2: Raw contiguous base64 (> 2KB) without data URI prefix.
	rawFile := filepath.Join(env.WorkspacePath, "raw.txt")
	if err := os.WriteFile(rawFile, []byte("BEFORE\n"+b64Payload+"\nAFTER\n"), 0o644); err != nil {
		t.Fatalf("write raw file: %v", err)
	}
	rawArgs2, _ := json.Marshal(map[string]any{"command": "cat " + rawFile})
	out2 := execBashTool(context.Background(), env, rawArgs2)
	if out2.IsError {
		t.Fatalf("unexpected error: %s", out2.Text())
	}
	if strings.Contains(out2.Text(), b64Payload[:64]) {
		t.Fatalf("raw base64 blob should be omitted from output:\n%s", out2.Text())
	}
	if !strings.Contains(out2.Text(), "BEFORE") || !strings.Contains(out2.Text(), "AFTER") {
		t.Fatalf("text around raw base64 should stay intact:\n%s", out2.Text())
	}
	spillPath2 := extractSpillPath(t, out2.Text())
	defer os.Remove(spillPath2)
	spilledBytes2, err := os.ReadFile(spillPath2)
	if err != nil {
		t.Fatalf("read spill file 2: %v", err)
	}
	if !strings.Contains(string(spilledBytes2), b64Payload) {
		t.Fatalf("spilled file 2 must preserve full raw base64 payload")
	}

	// Case 3: Small base64 (< 2KB) is NOT spilled.
	smallB64 := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte("small"), 50))
	if outSmall, spilled := spillInlineBase64Blobs("data:image/png;base64,"+smallB64, nil); spilled || !strings.Contains(outSmall, smallB64) {
		t.Fatalf("small base64 (<2KB) should not be spilled: spilled=%v out=%s", spilled, outSmall)
	}

	// Case 4: Repeated single-char/border lines are NOT falsely classified as base64.
	for _, nonB64 := range []string{strings.Repeat("x", 3000), strings.Repeat("=", 3000), strings.Repeat("-", 3000)} {
		if got, spilled := spillInlineBase64Blobs(nonB64, nil); spilled || got != nonB64 {
			t.Fatalf("non-base64 repeated text should not be spilled")
		}
	}
}
