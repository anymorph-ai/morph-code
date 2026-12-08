package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultBashTimeout = 120 * time.Second
	maxBashTimeout     = 600 * time.Second
	maxBashHeadBytes   = 4 * 1024
	maxBashTailBytes   = 12 * 1024
)

// BackgroundJob tracks a long-running shell process started with `bash(run_in_background=true)`.
type BackgroundJob struct {
	ID        string
	Command   string
	cmd       *exec.Cmd
	stdout    *syncedBuffer
	stderr    *syncedBuffer
	done      chan struct{}
	mu        sync.Mutex
	finished  bool
	exitCode  int
	startedAt time.Time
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
		Name:        "bash",
		Description: "Run a shell command in the workspace directory. Use for running builds, tests, git, scripts, and inspecting system state. Set run_in_background=true for long-running dev servers/watchers and inspect them with bash_status / bash_kill.",
		Mutating:    true,
		Kind:        model.ToolKindExecute,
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
		Description: "Check status and recent output of a background shell job started with bash(run_in_background=true).",
		ReadOnly:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"job_id":       map[string]any{"type": "string", "description": "Background job ID returned by bash."},
				"wait_seconds": map[string]any{"type": "integer", "description": "Optional seconds to wait for output/completion (0-30)."},
			},
			"required": []string{"job_id"},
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
		RunInBackground bool   `json:"run_in_background"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	command := strings.TrimSpace(args.Command)
	if command == "" {
		return toolErr("command is required")
	}

	cwd := env.WorkspacePath
	if strings.TrimSpace(args.Cwd) != "" {
		resolved, err := resolveToolPath(env.WorkspacePath, args.Cwd)
		if err != nil {
			return toolErr("%v", err)
		}
		cwd = resolved
	}

	timeout := defaultBashTimeout
	if args.TimeoutSeconds > 0 {
		timeout = time.Duration(args.TimeoutSeconds) * time.Second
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
		return toolOK(fmt.Sprintf("Started background job %s (pid=%d): %s\nUse bash_status(job_id=%q) to inspect output or bash_kill(job_id=%q) to stop.", job.ID, cmd.Process.Pid, command, job.ID, job.ID))
	}

	runCtx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()

	var waitErr error
	timedOut := false
	ticker := time.NewTicker(800 * time.Millisecond)
	defer ticker.Stop()

loop:
	for {
		select {
		case waitErr = <-done:
			break loop
		case <-ticker.C:
			if env.OnProgress != nil {
				env.OnProgress(headTailTruncate(stdoutBuf.String(), maxBashHeadBytes, maxBashTailBytes), headTailTruncate(stderrBuf.String(), 2048, 4096))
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
	stdoutStr := headTailTruncate(rawStdout, maxBashHeadBytes, maxBashTailBytes)
	stderrStr := headTailTruncate(rawStderr, maxBashHeadBytes/2, maxBashTailBytes/2)

	var spilledLogPath string
	if stdoutStr != rawStdout || stderrStr != rawStderr {
		spilledLogPath = spillBashOutputToTempFile(command, rawStdout, rawStderr)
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
	if spilledLogPath != "" {
		fmt.Fprintf(&combined, "[full output saved to %s; use read or grep to inspect truncated sections]\n", spilledLogPath)
	}
	if timedOut {
		fmt.Fprintf(&combined, "[command timed out after %ds]\n", int(timeout.Seconds()))
	} else if exitCode != 0 {
		fmt.Fprintf(&combined, "[exit code %d]\n", exitCode)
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
		JobID       string `json:"job_id"`
		WaitSeconds int    `json:"wait_seconds"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	job, ok := env.BgJobs.Get(strings.TrimSpace(args.JobID))
	if !ok {
		return toolErr("unknown background job %q", args.JobID)
	}
	if args.WaitSeconds > 0 {
		w := min(args.WaitSeconds, 30)
		select {
		case <-job.done:
		case <-ctx.Done():
		case <-time.After(time.Duration(w) * time.Second):
		}
	}
	job.mu.Lock()
	finished := job.finished
	exitCode := job.exitCode
	job.mu.Unlock()

	status := "running"
	if finished {
		status = fmt.Sprintf("exited (code %d)", exitCode)
	}
	stdoutStr := headTailTruncate(job.stdout.String(), maxBashHeadBytes, maxBashTailBytes)
	stderrStr := headTailTruncate(job.stderr.String(), maxBashHeadBytes/2, maxBashTailBytes/2)
	var b strings.Builder
	fmt.Fprintf(&b, "Job %s: %s (elapsed %.1fs)\nCommand: %s\n", job.ID, status, time.Since(job.startedAt).Seconds(), job.Command)
	if stdoutStr != "" {
		b.WriteString("\n[stdout]\n" + stdoutStr)
	}
	if stderrStr != "" {
		b.WriteString("\n[stderr]\n" + stderrStr)
	}
	return ToolOutput{
		Blocks: []ContentBlock{{Type: BlockText, Text: strings.TrimRight(b.String(), "\n")}},
		Stdout: stdoutStr,
		Stderr: stderrStr,
	}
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

func headTailTruncate(s string, headMax, tailMax int) string {
	if len(s) <= headMax+tailMax+64 {
		return s
	}
	omitted := len(s) - headMax - tailMax
	return s[:headMax] + fmt.Sprintf("\n... [%d bytes truncated] ...\n", omitted) + s[len(s)-tailMax:]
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
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	const capBytes = 2 * 1024 * 1024
	if b.buf.Len() > capBytes {
		cur := b.buf.Bytes()
		keep := make([]byte, 0, maxBashHeadBytes+maxBashTailBytes+len(p)+64)
		keep = append(keep, cur[:maxBashHeadBytes]...)
		keep = append(keep, []byte("\n... [output capped] ...\n")...)
		keep = append(keep, cur[len(cur)-maxBashTailBytes:]...)
		b.buf.Reset()
		b.buf.Write(keep)
	}
	return b.buf.Write(p)
}

func (b *syncedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}
