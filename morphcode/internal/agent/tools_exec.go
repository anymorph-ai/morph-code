package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultBashTimeout   = 120 * time.Second
	maxBashTimeout       = 600 * time.Second
	maxBashHeadBytes     = 4 * 1024
	maxBashTailBytes     = 12 * 1024
	maxCommandSummaryLen = 120
	base64SpillMinBytes  = 2048
	// bashStatusMaxWait bounds one bash_status wait. It returns earlier when the job exits or
	// wait_for matches, so long waits replace foreground `sleep` polling.
	bashStatusMaxWait = 600 * time.Second
)

// zeroWaitAutoDelay is the gentle automatic wait applied when the caller repeatedly polls
// a still-running background job with wait_seconds=0 and no new output. Var so tests can tune it.
var zeroWaitAutoDelay = 15 * time.Second

// BackgroundJob tracks a long-running shell process started with `bash(run_in_background=true)`.
type BackgroundJob struct {
	ID                       string
	Command                  string
	cmd                      *exec.Cmd
	stdout                   *syncedBuffer
	stderr                   *syncedBuffer
	done                     chan struct{}
	mu                       sync.Mutex
	finished                 bool
	exitCode                 int
	startedAt                time.Time
	lastReadStdoutOffset     int
	lastReadStderrOffset     int
	consecutiveZeroWaitPolls int
	spilledLogPath           string
}

// BackgroundProcessManager manages background jobs for a turn/session and kills all of them on Close.
type BackgroundProcessManager struct {
	mu   sync.Mutex
	jobs map[string]*BackgroundJob
	seq  atomic.Int64
}

func NewBackgroundProcessManager() *BackgroundProcessManager {
	return &BackgroundProcessManager{jobs: make(map[string]*BackgroundJob)}
}

func (m *BackgroundProcessManager) Register(command string, cmd *exec.Cmd, stdout, stderr *syncedBuffer, waitCh <-chan error) *BackgroundJob {
	id := fmt.Sprintf("bg-%d", m.seq.Add(1))
	job := &BackgroundJob{
		ID:        id,
		Command:   command,
		cmd:       cmd,
		stdout:    stdout,
		stderr:    stderr,
		done:      make(chan struct{}),
		startedAt: time.Now(),
	}
	m.mu.Lock()
	m.jobs[id] = job
	m.mu.Unlock()

	go func() {
		err := <-waitCh
		code := 0
		if err != nil {
			var exitErr *exec.ExitError
			if errors.As(err, &exitErr) {
				code = exitErr.ExitCode()
			} else {
				code = 1
			}
		}
		job.mu.Lock()
		job.finished = true
		job.exitCode = code
		job.mu.Unlock()
		close(job.done)
	}()
	return job
}

func (m *BackgroundProcessManager) Get(id string) (*BackgroundJob, bool) {
	if m == nil {
		return nil, false
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	j, ok := m.jobs[id]
	return j, ok
}

func (m *BackgroundProcessManager) Kill(id string) bool {
	j, ok := m.Get(id)
	if !ok {
		return false
	}
	killProcessGroup(j.cmd)
	return true
}

func (m *BackgroundProcessManager) Close() {
	if m == nil {
		return
	}
	m.mu.Lock()
	defer m.mu.Unlock()
	for _, j := range m.jobs {
		killProcessGroup(j.cmd)
	}
	m.jobs = make(map[string]*BackgroundJob)
}

func registerExecTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name: "bash",
		Description: "Run a shell command in the workspace directory for builds, tests, git, package managers, and scripts. " +
			"Do not use it to read, search, or edit files: use read (not cat/head/tail/sed -n), grep/find/ls (not grep/rg/find), and edit/write (not sed -i, perl -i, python, or heredoc rewrites; a purely mechanical change across many files may use one script). " +
			"For servers, watchers, benchmarks, or anything slower than about a minute, set run_in_background=true and wait with bash_status(wait_seconds, wait_for) instead of sleep. " +
			"Never stop processes by name or pattern (pkill, killall, kill $(pgrep ...)); stop your jobs with bash_kill or kill specific verified PIDs.",
		Mutating: true,
		Kind:     model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"command":           map[string]any{"type": "string", "description": "Shell command to execute."},
				"cwd":               map[string]any{"type": "string", "description": "Optional working directory (defaults to workspace root)."},
				"timeout_seconds":   map[string]any{"type": "integer", "description": "Timeout in seconds (default 120, max 600)."},
				"run_in_background": map[string]any{"type": "boolean", "description": "Start process in background and immediately return job_id."},
			},
			"required": []string{"command"},
		},
	}, execBashTool)

	r.Register(ToolDef{
		Name:        "bash_status",
		Description: "Check status and incremental output delta of one or more background shell jobs started with bash(run_in_background=true). Optionally wait up to wait_seconds (max 600) for any job to exit or match wait_for; returns as soon as either happens.",
		ReadOnly:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"job_id":       map[string]any{"type": "string", "description": "Background job ID returned by bash."},
				"job_ids":      map[string]any{"type": "array", "items": map[string]any{"type": "string"}, "description": "Optional list of background job IDs to monitor together (wait_any: returns when any job exits or matches wait_for)."},
				"wait_seconds": map[string]any{"type": "integer", "description": "Optional seconds to wait (0-600). Returns early when a job exits or wait_for matches."},
				"wait_for":     map[string]any{"type": "string", "description": "Optional regular expression to wait for in stdout/stderr (e.g. 'READY|listening on')."},
				"full_output":  map[string]any{"type": "boolean", "description": "Return full buffered stdout/stderr instead of only the incremental delta since the last poll."},
			},
		},
	}, execBashStatusTool)

	r.Register(ToolDef{
		Name:        "bash_kill",
		Description: "Terminate a running background shell job by job_id.",
		Mutating:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"job_id": map[string]any{"type": "string", "description": "Background job ID to terminate."},
			},
			"required": []string{"job_id"},
		},
	}, execBashKillTool)
}

func execBashTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Command         string `json:"command"`
		Cwd             string `json:"cwd"`
		TimeoutSeconds  int    `json:"timeout_seconds"`
		Timeout         int    `json:"timeout"`
		RunInBackground bool   `json:"run_in_background"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	command := strings.TrimSpace(args.Command)
	if command == "" {
		return toolErr("command is required")
	}
	if err := checkBashCommandSafety(command); err != nil {
		return toolErr("%v", err)
	}

	cwd := env.WorkspacePath
	if strings.TrimSpace(args.Cwd) != "" {
		resolved, err := resolveToolPath(env.WorkspacePath, args.Cwd)
		if err != nil {
			return toolErr("%v", err)
		}
		cwd = resolved
	}
	if cwd != "" {
		info, err := os.Stat(cwd)
		if err != nil {
			if errors.Is(err, os.ErrNotExist) {
				return toolErr("working directory %q does not exist; pass a valid cwd or workspace root", cwd)
			}
			return toolErr("working directory %q is not accessible: %v", cwd, err)
		}
		if !info.IsDir() {
			return toolErr("working directory %q is not a directory; pass a valid cwd or workspace root", cwd)
		}
	}

	timeoutSec := args.TimeoutSeconds
	if timeoutSec <= 0 && args.Timeout > 0 {
		timeoutSec = args.Timeout
	}
	timeout := defaultBashTimeout
	if timeoutSec > 0 {
		timeout = time.Duration(timeoutSec) * time.Second
		if timeout > maxBashTimeout {
			timeout = maxBashTimeout
		}
	}

	shell := "/bin/sh"
	if _, err := os.Stat("/bin/bash"); err == nil {
		shell = "/bin/bash"
	}
	cmd := exec.Command(shell, "-c", command)
	if cwd != "" {
		cmd.Dir = cwd
	}
	if env.BuildCommandEnv != nil {
		cmd.Env = env.BuildCommandEnv(os.Environ())
	} else {
		cmd.Env = os.Environ()
	}
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	if env.ApplyIsolation != nil {
		if err := env.ApplyIsolation(cmd); err != nil {
			return toolErr("process isolation failed: %v", err)
		}
	}

	stdoutBuf := &syncedBuffer{}
	stderrBuf := &syncedBuffer{}
	cmd.Stdout = stdoutBuf
	cmd.Stderr = stderrBuf

	if err := cmd.Start(); err != nil {
		return toolErr("start command: %v", err)
	}

	done := make(chan error, 1)
	go func() {
		done <- cmd.Wait()
	}()

	if args.RunInBackground {
		if env.BgJobs == nil {
			killProcessGroup(cmd)
			return toolErr("background jobs are not enabled in this session")
		}
		job := env.BgJobs.Register(command, cmd, stdoutBuf, stderrBuf, done)
		return toolOK(fmt.Sprintf("Started background job %s (pid=%d): %s\nUse bash_status(job_id=%q, wait_seconds=30, wait_for=\"...\") to wait for output or completion, or bash_kill(job_id=%q) to stop.", job.ID, cmd.Process.Pid, compactCommandSummary(command, maxCommandSummaryLen), job.ID, job.ID))
	}

	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	var waitErr error
	timedOut := false
	ticker := time.NewTicker(800 * time.Millisecond)
	defer ticker.Stop()
	var lastStdoutLen, lastStderrLen int64

loop:
	for {
		select {
		case waitErr = <-done:
			break loop
		case <-ticker.C:
			if env.OnProgress != nil {
				curOut := stdoutBuf.Written()
				curErr := stderrBuf.Written()
				if curOut != lastStdoutLen || curErr != lastStderrLen {
					lastStdoutLen = curOut
					lastStderrLen = curErr
					env.OnProgress(headTailTruncate(stdoutBuf.String(), maxBashHeadBytes, maxBashTailBytes), headTailTruncate(stderrBuf.String(), 2048, 4096))
				}
			}
		case <-runCtx.Done():
			timedOut = errors.Is(runCtx.Err(), context.DeadlineExceeded)
			killProcessGroup(cmd)
			select {
			case waitErr = <-done:
			case <-time.After(2 * time.Second):
				waitErr = runCtx.Err()
			}
			break loop
		}
	}

	exitCode := 0
	if waitErr != nil {
		var exitErr *exec.ExitError
		if errors.As(waitErr, &exitErr) {
			exitCode = exitErr.ExitCode()
		} else {
			exitCode = 1
		}
	}

	rawStdout := stdoutBuf.String()
	rawStderr := stderrBuf.String()

	var spilledLogPath string
	ensureSpilled := func() string {
		if spilledLogPath == "" {
			spilledLogPath = spillBashOutputToTempFile(command, rawStdout, rawStderr)
		}
		return spilledLogPath
	}

	sanitizedStdout, _ := spillInlineBase64Blobs(rawStdout, ensureSpilled)
	sanitizedStderr, _ := spillInlineBase64Blobs(rawStderr, ensureSpilled)
	stdoutStr := headTailTruncate(sanitizedStdout, maxBashHeadBytes, maxBashTailBytes)
	stderrStr := headTailTruncate(sanitizedStderr, maxBashHeadBytes/2, maxBashTailBytes/2)

	truncated := stdoutStr != sanitizedStdout || stderrStr != sanitizedStderr
	if truncated {
		ensureSpilled()
	}

	var combined strings.Builder
	if stdoutStr != "" {
		combined.WriteString(stdoutStr)
		if !strings.HasSuffix(stdoutStr, "\n") {
			combined.WriteString("\n")
		}
	}
	if stderrStr != "" {
		combined.WriteString("[stderr]\n")
		combined.WriteString(stderrStr)
		if !strings.HasSuffix(stderrStr, "\n") {
			combined.WriteString("\n")
		}
	}
	if truncated && spilledLogPath != "" {
		fmt.Fprintf(&combined, "[full output saved to %s; use read or grep to inspect truncated sections]\n", spilledLogPath)
	}
	if timedOut {
		fmt.Fprintf(&combined, "[command timed out after %ds]\n", int(timeout.Seconds()))
	} else if exitCode != 0 {
		fmt.Fprintf(&combined, "[exit code %d]\n", exitCode)
		if hint := darwinTimeoutHint(runtime.GOOS, exitCode, rawStderr); hint != "" {
			combined.WriteString(hint + "\n")
		}
	} else if combined.Len() == 0 {
		combined.WriteString("(exit 0, no output)")
	}

	return ToolOutput{
		Blocks:   []ContentBlock{{Type: BlockText, Text: strings.TrimRight(combined.String(), "\n")}},
		IsError:  timedOut || exitCode != 0,
		Stdout:   stdoutStr,
		Stderr:   stderrStr,
		ExitCode: &exitCode,
	}
}

func execBashStatusTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		JobID       string   `json:"job_id"`
		JobIDs      []string `json:"job_ids"`
		WaitSeconds int      `json:"wait_seconds"`
		WaitFor     string   `json:"wait_for"`
		FullOutput  bool     `json:"full_output"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}

	var requestedIDs []string
	seenIDs := make(map[string]bool)
	addID := func(raw string) {
		id := strings.TrimSpace(raw)
		if id != "" && !seenIDs[id] {
			seenIDs[id] = true
			requestedIDs = append(requestedIDs, id)
		}
	}
	for _, id := range args.JobIDs {
		addID(id)
	}
	addID(args.JobID)
	if len(requestedIDs) == 0 {
		return toolErr("job_id or job_ids is required")
	}

	jobs := make([]*BackgroundJob, 0, len(requestedIDs))
	for _, id := range requestedIDs {
		job, ok := env.BgJobs.Get(id)
		if !ok {
			return toolErr("unknown background job %q", id)
		}
		jobs = append(jobs, job)
	}

	var waitFor *regexp.Regexp
	if p := strings.TrimSpace(args.WaitFor); p != "" {
		re, err := regexp.Compile(p)
		if err != nil {
			return toolErr("invalid wait_for regular expression %q: %v", p, err)
		}
		waitFor = re
	}

	var waitDuration time.Duration
	autoWaited := false
	wakeOnOutput := false
	initialWritten := make([]int64, len(jobs))

	if args.WaitSeconds > 0 {
		waitDuration = min(time.Duration(args.WaitSeconds)*time.Second, bashStatusMaxWait)
		for i, j := range jobs {
			j.mu.Lock()
			j.consecutiveZeroWaitPolls = 0
			initialWritten[i] = j.stdout.Written() + j.stderr.Written()
			j.mu.Unlock()
		}
	} else {
		allRunningIdle := true
		spinTriggered := false
		for i, j := range jobs {
			j.mu.Lock()
			initialWritten[i] = j.stdout.Written() + j.stderr.Written()
			rawOutLen := j.stdout.Len()
			rawErrLen := j.stderr.Len()
			hasUnread := rawOutLen != j.lastReadStdoutOffset || rawErrLen != j.lastReadStderrOffset
			if j.finished || hasUnread {
				j.consecutiveZeroWaitPolls = 0
				allRunningIdle = false
			} else {
				j.consecutiveZeroWaitPolls++
				if j.consecutiveZeroWaitPolls >= 2 {
					spinTriggered = true
				}
			}
			j.mu.Unlock()
		}
		if allRunningIdle && spinTriggered && zeroWaitAutoDelay > 0 {
			alreadyMatched := false
			if waitFor != nil {
				for _, j := range jobs {
					if jobMatchesWaitFor(j, waitFor) {
						alreadyMatched = true
						break
					}
				}
			}
			if !alreadyMatched {
				autoWaited = true
				wakeOnOutput = true
				waitDuration = min(zeroWaitAutoDelay, bashStatusMaxWait)
			}
		}
	}

	if waitDuration > 0 {
		waitForBackgroundJobs(ctx, env, jobs, waitDuration, waitFor, wakeOnOutput, initialWritten)
	}

	type jobSnap struct {
		text     string
		stdout   string
		stderr   string
		finished bool
		exitCode int
	}
	snaps := make([]jobSnap, len(jobs))
	for i, j := range jobs {
		// Re-check wait_for after waiting so an exit between polls never hides a match.
		matched := waitFor != nil && jobMatchesWaitFor(j, waitFor)
		text, outStr, errStr, finished, exitCode, hadNewOutput := snapshotBackgroundJob(j, waitFor, matched, args.FullOutput)
		if autoWaited && (finished || hadNewOutput) {
			j.mu.Lock()
			j.consecutiveZeroWaitPolls = 0
			j.mu.Unlock()
		}
		snaps[i] = jobSnap{
			text:     text,
			stdout:   outStr,
			stderr:   errStr,
			finished: finished,
			exitCode: exitCode,
		}
	}

	var combined strings.Builder
	for i, s := range snaps {
		if i > 0 {
			combined.WriteString("\n\n---\n\n")
		}
		combined.WriteString(s.text)
	}
	if autoWaited {
		combined.WriteString("\n\nHint: repeated wait_seconds=0 polls with no new output auto-waited; pass wait_seconds=30 (or wait_for) to wait efficiently.")
	}

	out := ToolOutput{
		Blocks: []ContentBlock{{Type: BlockText, Text: strings.TrimRight(combined.String(), "\n")}},
	}
	if len(snaps) == 1 {
		out.Stdout = snaps[0].stdout
		out.Stderr = snaps[0].stderr
		if snaps[0].finished {
			code := snaps[0].exitCode
			out.ExitCode = &code
			out.IsError = code != 0
		}
	} else {
		allFinished := true
		for _, s := range snaps {
			if !s.finished {
				allFinished = false
				continue
			}
			if s.exitCode != 0 && !out.IsError {
				code := s.exitCode
				out.ExitCode = &code
				out.IsError = true
			}
		}
		if allFinished && !out.IsError {
			zero := 0
			out.ExitCode = &zero
		}
	}
	return out
}

func jobMatchesWaitFor(job *BackgroundJob, waitFor *regexp.Regexp) bool {
	if waitFor == nil {
		return false
	}
	return waitFor.MatchString(job.stdout.String()) || waitFor.MatchString(job.stderr.String())
}

func waitForBackgroundJobs(
	ctx context.Context,
	env ToolEnv,
	jobs []*BackgroundJob,
	wait time.Duration,
	waitFor *regexp.Regexp,
	wakeOnOutput bool,
	initialWritten []int64,
) {
	checkReady := func() bool {
		for i, j := range jobs {
			select {
			case <-j.done:
				return true
			default:
			}
			if waitFor != nil && jobMatchesWaitFor(j, waitFor) {
				return true
			}
			if wakeOnOutput && (j.stdout.Written()+j.stderr.Written() > initialWritten[i]) {
				return true
			}
		}
		return false
	}

	if checkReady() {
		return
	}
	if env.SteerPending != nil && env.SteerPending() {
		return
	}

	anyDone := make(chan struct{}, 1)
	stopWatch := make(chan struct{})
	var wg sync.WaitGroup
	for _, j := range jobs {
		wg.Add(1)
		go func(job *BackgroundJob) {
			defer wg.Done()
			select {
			case <-job.done:
				select {
				case anyDone <- struct{}{}:
				default:
				}
			case <-stopWatch:
			}
		}(j)
	}
	defer func() {
		close(stopWatch)
		wg.Wait()
	}()

	deadline := time.NewTimer(wait)
	defer deadline.Stop()
	pollInterval := 250 * time.Millisecond
	if wait/4 < pollInterval {
		pollInterval = max(5*time.Millisecond, wait/4)
	}
	poll := time.NewTicker(pollInterval)
	defer poll.Stop()

	for {
		if checkReady() {
			return
		}
		if env.SteerPending != nil && env.SteerPending() {
			return // the user sent new instructions; let the loop pick them up
		}
		select {
		case <-anyDone:
			return
		case <-ctx.Done():
			return
		case <-deadline.C:
			return
		case <-poll.C:
		}
	}
}

func snapshotBackgroundJob(job *BackgroundJob, waitFor *regexp.Regexp, matched bool, fullOutput bool) (text, stdoutStr, stderrStr string, finished bool, exitCode int, hadNewOutput bool) {
	job.mu.Lock()
	finished = job.finished
	exitCode = job.exitCode
	rawOut := job.stdout.String()
	rawErr := job.stderr.String()
	prevOutOff := job.lastReadStdoutOffset
	prevErrOff := job.lastReadStderrOffset
	if prevOutOff > len(rawOut) {
		prevOutOff = 0
	}
	if prevErrOff > len(rawErr) {
		prevErrOff = 0
	}
	deltaOut := rawOut[prevOutOff:]
	deltaErr := rawErr[prevErrOff:]
	hadNewOutput = len(deltaOut) > 0 || len(deltaErr) > 0
	job.lastReadStdoutOffset = len(rawOut)
	job.lastReadStderrOffset = len(rawErr)
	cachedSpillPath := job.spilledLogPath
	job.mu.Unlock()

	var callSpillPath string
	ensureSpilled := func() string {
		if callSpillPath != "" {
			return callSpillPath
		}
		if finished && cachedSpillPath != "" {
			callSpillPath = cachedSpillPath
			return callSpillPath
		}
		path := spillBashOutputToTempFile(job.Command, rawOut, rawErr)
		if finished && path != "" {
			job.mu.Lock()
			if job.spilledLogPath == "" {
				job.spilledLogPath = path
			} else {
				_ = os.Remove(path)
				path = job.spilledLogPath
			}
			job.mu.Unlock()
			cachedSpillPath = path
		}
		callSpillPath = path
		return callSpillPath
	}

	viewOut := deltaOut
	viewErr := deltaErr
	isDeltaOut := !fullOutput && prevOutOff > 0
	isDeltaErr := !fullOutput && prevErrOff > 0
	if fullOutput {
		viewOut = rawOut
		viewErr = rawErr
	}

	sanitizedOut, _ := spillInlineBase64Blobs(viewOut, ensureSpilled)
	sanitizedErr, _ := spillInlineBase64Blobs(viewErr, ensureSpilled)
	stdoutStr = headTailTruncate(sanitizedOut, maxBashHeadBytes, maxBashTailBytes)
	stderrStr = headTailTruncate(sanitizedErr, maxBashHeadBytes/2, maxBashTailBytes/2)

	truncated := stdoutStr != sanitizedOut || stderrStr != sanitizedErr
	rawLarge := len(rawOut) > maxBashHeadBytes+maxBashTailBytes+64 || len(rawErr) > maxBashHeadBytes/2+maxBashTailBytes/2+64
	var spillPath string
	if truncated || (finished && rawLarge) {
		spillPath = ensureSpilled()
	}

	status := "running"
	if finished {
		status = fmt.Sprintf("exited (code %d)", exitCode)
	}
	var b strings.Builder
	fmt.Fprintf(&b, "Job %s: %s (elapsed %.1fs)\nCommand: %s\n", job.ID, status, time.Since(job.startedAt).Seconds(), compactCommandSummary(job.Command, maxCommandSummaryLen))
	if waitFor != nil {
		if matched {
			fmt.Fprintf(&b, "wait_for %q matched.\n", waitFor.String())
		} else {
			fmt.Fprintf(&b, "wait_for %q did not match yet.\n", waitFor.String())
		}
	}
	if stdoutStr == "" && stderrStr == "" {
		if fullOutput {
			if finished {
				b.WriteString("(no output)\n")
			} else {
				b.WriteString("(no new output since last poll)\n")
			}
		} else if finished {
			if rawOut != "" || rawErr != "" {
				b.WriteString("(no new output since last poll; pass full_output=true for full output)\n")
			} else {
				b.WriteString("(no output)\n")
			}
		} else {
			b.WriteString("(no new output since last poll)\n")
		}
	} else {
		if stdoutStr != "" {
			if isDeltaOut {
				b.WriteString("\n[stdout delta]\n" + stdoutStr)
			} else {
				b.WriteString("\n[stdout]\n" + stdoutStr)
			}
			if !strings.HasSuffix(stdoutStr, "\n") {
				b.WriteString("\n")
			}
		}
		if stderrStr != "" {
			if isDeltaErr {
				b.WriteString("\n[stderr delta]\n" + stderrStr)
			} else {
				b.WriteString("\n[stderr]\n" + stderrStr)
			}
			if !strings.HasSuffix(stderrStr, "\n") {
				b.WriteString("\n")
			}
		}
	}
	if spillPath != "" {
		fmt.Fprintf(&b, "[full output saved to %s; use read or grep to inspect truncated sections]\n", spillPath)
	}
	if finished && exitCode != 0 {
		if hint := darwinTimeoutHint(runtime.GOOS, exitCode, rawErr); hint != "" {
			b.WriteString(hint + "\n")
		}
	}
	return strings.TrimRight(b.String(), "\n"), stdoutStr, stderrStr, finished, exitCode, hadNewOutput
}

func execBashKillTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		JobID string `json:"job_id"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	if !env.BgJobs.Kill(strings.TrimSpace(args.JobID)) {
		return toolErr("unknown background job %q", args.JobID)
	}
	return toolOK(fmt.Sprintf("Terminated background job %s.", args.JobID))
}

func killProcessGroup(cmd *exec.Cmd) {
	if cmd == nil || cmd.Process == nil {
		return
	}
	pid := cmd.Process.Pid
	if pid <= 0 {
		return
	}
	_ = syscall.Kill(-pid, syscall.SIGTERM)
	time.AfterFunc(500*time.Millisecond, func() {
		_ = syscall.Kill(-pid, syscall.SIGKILL)
	})
}

func compactCommandSummary(command string, maxChars int) string {
	oneLine := strings.Join(strings.Fields(command), " ")
	if maxChars <= 0 {
		return ""
	}
	runes := []rune(oneLine)
	if len(runes) <= maxChars {
		return oneLine
	}
	if maxChars <= 3 {
		return string(runes[:maxChars])
	}
	return string(runes[:maxChars-3]) + "..."
}

func darwinTimeoutHint(goos string, exitCode int, stderr string) string {
	if goos != "darwin" || exitCode != 127 {
		return ""
	}
	lower := strings.ToLower(stderr)
	if strings.Contains(lower, "timeout: command not found") ||
		strings.Contains(lower, "command not found: timeout") ||
		strings.Contains(lower, "timeout: not found") {
		return "(macOS has no GNU timeout; use the bash tool's timeout_seconds parameter instead)"
	}
	return ""
}

func trimUTF8Head(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}

func trimUTF8Tail(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	start := len(s) - maxBytes
	for start < len(s) && !utf8.RuneStart(s[start]) {
		start++
	}
	return s[start:]
}

func headTailTruncate(s string, headMax, tailMax int) string {
	if len(s) <= headMax+tailMax+64 {
		return s
	}
	head := trimUTF8Head(s, headMax)
	tail := trimUTF8Tail(s, tailMax)
	omitted := len(s) - len(head) - len(tail)
	if omitted <= 0 {
		return s
	}
	return head + fmt.Sprintf("\n... [%d bytes truncated] ...\n", omitted) + tail
}

type base64Span struct {
	start  int
	end    int
	prefix string
}

func isBase64BodyByte(c byte) bool {
	return (c >= 'A' && c <= 'Z') ||
		(c >= 'a' && c <= 'z') ||
		(c >= '0' && c <= '9') ||
		c == '+' || c == '/' || c == '-' || c == '_'
}

func parseDataURIHeader(s string, start int) (prefixEnd int, payloadStart int, ok bool) {
	if !strings.HasPrefix(s[start:], "data:") {
		return 0, 0, false
	}
	const maxHeaderLen = 128
	limit := min(len(s), start+maxHeaderLen)
	const marker = ";base64,"
	rel := strings.Index(s[start:limit], marker)
	if rel <= len("data:") {
		return 0, 0, false
	}
	mimeAndParams := s[start+len("data:") : start+rel]
	if !strings.Contains(mimeAndParams, "/") {
		return 0, 0, false
	}
	for i := 0; i < len(mimeAndParams); i++ {
		c := mimeAndParams[i]
		isValid := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
			c == '/' || c == '.' || c == '+' || c == '-' || c == '_' || c == ';' || c == '='
		if !isValid {
			return 0, 0, false
		}
	}
	prefixEnd = start + rel + len(";base64")
	payloadStart = prefixEnd + 1
	return prefixEnd, payloadStart, true
}

func scanBase64PayloadEnd(s string, start int) (end int, validPadding bool) {
	j := start
	for j < len(s) && isBase64BodyByte(s[j]) {
		j++
	}
	eq := 0
	for j < len(s) && s[j] == '=' && eq < 2 {
		j++
		eq++
	}
	if j < len(s) && s[j] == '=' {
		for j < len(s) && s[j] == '=' {
			j++
		}
		return j, false
	}
	return j, true
}

func looksLikeRawBase64(tok string) bool {
	body := tok
	if strings.HasSuffix(body, "==") {
		body = body[:len(body)-2]
	} else if strings.HasSuffix(body, "=") {
		body = body[:len(body)-1]
	}
	if len(body) < base64SpillMinBytes-2 {
		return false
	}
	var hasUpper, hasLower, hasDigit bool
	var seen [128]bool
	distinct := 0
	slashes := 0
	for i := 0; i < len(body); i++ {
		c := body[i]
		if c >= 128 {
			return false
		}
		if !seen[c] {
			seen[c] = true
			distinct++
		}
		switch {
		case c >= 'A' && c <= 'Z':
			hasUpper = true
		case c >= 'a' && c <= 'z':
			hasLower = true
		case c >= '0' && c <= '9':
			hasDigit = true
		case c == '/':
			slashes++
		}
	}
	if slashes*8 > len(body) {
		return false
	}
	classes := 0
	if hasUpper {
		classes++
	}
	if hasLower {
		classes++
	}
	if hasDigit {
		classes++
	}
	return classes >= 2 && distinct >= 4
}

func findInlineBase64Spans(s string) []base64Span {
	if len(s) < base64SpillMinBytes {
		return nil
	}
	var spans []base64Span
	for i := 0; i < len(s); {
		if s[i] == 'd' {
			if prefixEnd, payloadStart, ok := parseDataURIHeader(s, i); ok {
				end, validPad := scanBase64PayloadEnd(s, payloadStart)
				if validPad && end > payloadStart && end-i >= base64SpillMinBytes {
					spans = append(spans, base64Span{
						start:  i,
						end:    end,
						prefix: s[i:prefixEnd],
					})
				}
				if end > i {
					i = end
					continue
				}
			}
		}
		if isBase64BodyByte(s[i]) {
			end, validPad := scanBase64PayloadEnd(s, i)
			if validPad && end-i >= base64SpillMinBytes && looksLikeRawBase64(s[i:end]) {
				spans = append(spans, base64Span{
					start: i,
					end:   end,
				})
			}
			i = end
			continue
		}
		i++
	}
	return spans
}

func spillInlineBase64Blobs(s string, ensureSpilled func() string) (string, bool) {
	spans := findInlineBase64Spans(s)
	if len(spans) == 0 {
		return s, false
	}
	spillPath := ""
	if ensureSpilled != nil {
		spillPath = ensureSpilled()
	}
	var b strings.Builder
	b.Grow(len(s) / 4)
	cursor := 0
	for _, sp := range spans {
		b.WriteString(s[cursor:sp.start])
		label := "base64"
		if sp.prefix != "" {
			label = sp.prefix
		}
		if spillPath != "" {
			fmt.Fprintf(&b, "[inline %s blob (%d bytes) omitted; full output saved to %s]", label, sp.end-sp.start, spillPath)
		} else {
			fmt.Fprintf(&b, "[inline %s blob (%d bytes) omitted]", label, sp.end-sp.start)
		}
		cursor = sp.end
	}
	b.WriteString(s[cursor:])
	return b.String(), true
}

func spillBashOutputToTempFile(command, stdout, stderr string) string {
	f, err := os.CreateTemp("", "morph-bash-*.log")
	if err != nil {
		return ""
	}
	path := f.Name()
	var b strings.Builder
	b.WriteString("$ ")
	b.WriteString(command)
	b.WriteString("\n")
	if stdout != "" {
		b.WriteString("\n=== STDOUT ===\n")
		b.WriteString(stdout)
		if !strings.HasSuffix(stdout, "\n") {
			b.WriteString("\n")
		}
	}
	if stderr != "" {
		b.WriteString("\n=== STDERR ===\n")
		b.WriteString(stderr)
		if !strings.HasSuffix(stderr, "\n") {
			b.WriteString("\n")
		}
	}
	_, wErr := f.WriteString(b.String())
	cErr := f.Close()
	if wErr != nil || cErr != nil {
		_ = os.Remove(path)
		return ""
	}
	return path
}

type syncedBuffer struct {
	mu      sync.Mutex
	buf     bytes.Buffer
	written int64
}

func (b *syncedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.written += int64(len(p))
	const capBytes = 2 * 1024 * 1024
	if b.buf.Len() > capBytes {
		cur := b.buf.Bytes()
		headCut := maxBashHeadBytes
		if headCut > len(cur) {
			headCut = len(cur)
		}
		for headCut > 0 && headCut < len(cur) && !utf8.RuneStart(cur[headCut]) {
			headCut--
		}
		tailStart := len(cur) - maxBashTailBytes
		if tailStart < 0 {
			tailStart = 0
		}
		for tailStart < len(cur) && !utf8.RuneStart(cur[tailStart]) {
			tailStart++
		}
		keep := make([]byte, 0, headCut+(len(cur)-tailStart)+len(p)+64)
		keep = append(keep, cur[:headCut]...)
		keep = append(keep, []byte("\n... [output capped] ...\n")...)
		keep = append(keep, cur[tailStart:]...)
		b.buf.Reset()
		b.buf.Write(keep)
	}
	return b.buf.Write(p)
}

func (b *syncedBuffer) Written() int64 {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.written
}

func (b *syncedBuffer) Len() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Len()
}

func (b *syncedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
