package harness

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"log"
	"os"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// hookCommandTimeout caps a single harness hook command so a hung script never wedges a turn.
const hookCommandTimeout = 15 * time.Second

// HookInvocation describes one lifecycle event delivered to configured member/project harness hooks.
type HookInvocation struct {
	Event         string         // PreToolUse, PostToolUse, Notification, Stop
	ToolName      string         // CLI tool name (e.g. Bash, Edit, bash, mcp__...)
	ToolInput     map[string]any // Tool arguments when available
	ToolOutput    string         // Tool output summary for PostToolUse
	IsError       bool           // Whether tool or turn ended with an error
	Message       string         // Notification / Stop text summary
	WorkspacePath string
	MemberID      string
	ProjectID     string
	ThreadID      string
	Provider      model.Provider
	OSIsolation   bool
	// ScopeFilter, when non-empty, runs only hooks of that scope (e.g. "project" for Claude turns whose
	// global hooks already run natively via claude/settings.json).
	ScopeFilter string
}

// HookOutcome reports the aggregate result of running matching hooks for one lifecycle event.
type HookOutcome struct {
	Blocked bool
	Reason  string
	Outputs []string
}

// HookRunnerFunc runs configured harness hooks for a turn's lifecycle event.
type HookRunnerFunc func(ctx context.Context, inv HookInvocation) HookOutcome

// runHook executes req.HookRunner when configured, returning an unblocked zero outcome otherwise.
func (req TurnRequest) runHook(ctx context.Context, inv HookInvocation) HookOutcome {
	if req.HookRunner == nil {
		return HookOutcome{}
	}
	if inv.WorkspacePath == "" {
		inv.WorkspacePath = req.WorkspacePath
	}
	if inv.MemberID == "" {
		inv.MemberID = req.MemberID
	}
	if inv.ProjectID == "" {
		inv.ProjectID = req.ProjectID
	}
	if inv.ThreadID == "" {
		inv.ThreadID = req.ThreadID
	}
	if inv.Provider == "" {
		inv.Provider = req.Provider
	}
	return req.HookRunner(ctx, inv)
}

// HookMatcherMatches reports whether a hook's matcher covers toolName. An empty or wildcard matcher matches
// every tool; otherwise it matches as an exact case-insensitive name or a Go regexp (so Claude Code's
// "Bash|Edit" or "mcp__github__.*" patterns work across every engine).
func HookMatcherMatches(matcher, toolName string) bool {
	m := strings.TrimSpace(matcher)
	if m == "" || m == "*" || m == ".*" {
		return true
	}
	target := strings.TrimSpace(toolName)
	if target == "" {
		return false
	}
	if strings.EqualFold(m, target) {
		return true
	}
	re, err := regexp.Compile("(?i)^(?:" + m + ")$")
	if err == nil && re.MatchString(target) {
		return true
	}
	reSub, err := regexp.Compile("(?i)" + m)
	if err == nil && reSub.MatchString(target) {
		return true
	}
	return false
}

// ExecuteHooks runs all enabled hooks matching inv.Event (and inv.ToolName / inv.ScopeFilter).
// Following Claude Code's hook protocol, a PreToolUse hook blocks execution when it exits with code 2
// or emits JSON `{"decision":"block","reason":"..."}` or `{"continue":false}`.
func ExecuteHooks(ctx context.Context, hooks []model.HarnessHook, inv HookInvocation) HookOutcome {
	var outcome HookOutcome
	if len(hooks) == 0 {
		return outcome
	}
	payloadMap := map[string]any{
		"hook_event_name": inv.Event,
		"session_id":      inv.ThreadID,
		"thread_id":       inv.ThreadID,
		"project_id":      inv.ProjectID,
		"cwd":             inv.WorkspacePath,
		"provider":        string(inv.Provider),
	}
	if inv.ToolName != "" {
		payloadMap["tool_name"] = inv.ToolName
	}
	if len(inv.ToolInput) > 0 {
		payloadMap["tool_input"] = inv.ToolInput
	}
	if inv.ToolOutput != "" {
		payloadMap["tool_response"] = truncateStr(inv.ToolOutput, 4000)
	}
	if inv.IsError {
		payloadMap["is_error"] = true
	}
	if inv.Message != "" {
		payloadMap["message"] = truncateStr(inv.Message, 2000)
	}
	stdinBytes, _ := json.Marshal(payloadMap)

	for _, hook := range hooks {
		if !hook.Enabled || strings.TrimSpace(hook.Command) == "" {
			continue
		}
		if !strings.EqualFold(strings.TrimSpace(hook.Event), strings.TrimSpace(inv.Event)) {
			continue
		}
		if inv.ScopeFilter != "" && !strings.EqualFold(strings.TrimSpace(hook.Scope), strings.TrimSpace(inv.ScopeFilter)) {
			continue
		}
		if (inv.Event == "PreToolUse" || inv.Event == "PostToolUse") && !HookMatcherMatches(hook.Matcher, inv.ToolName) {
			continue
		}

		runCtx, cancel := context.WithTimeout(ctx, hookCommandTimeout)
		cmd := exec.CommandContext(runCtx, "sh", "-c", hook.Command)
		if inv.WorkspacePath != "" {
			cmd.Dir = inv.WorkspacePath
		}
		env := append(SanitizeChildEnv(os.Environ()),
			"MORPH_HOOK_EVENT="+inv.Event,
			"MORPH_THREAD_ID="+inv.ThreadID,
			"MORPH_PROJECT_ID="+inv.ProjectID,
			"MORPH_PROVIDER="+string(inv.Provider),
		)
		if inv.ToolName != "" {
			env = append(env, "MORPH_TOOL_NAME="+inv.ToolName)
		}
		cmd.Env = env
		cmd.Stdin = bytes.NewReader(stdinBytes)
		var outBuf, errBuf bytes.Buffer
		cmd.Stdout = &outBuf
		cmd.Stderr = &errBuf

		err := cmd.Run()
		cancel()

		stdoutStr := strings.TrimSpace(outBuf.String())
		stderrStr := strings.TrimSpace(errBuf.String())
		if stdoutStr != "" {
			outcome.Outputs = append(outcome.Outputs, truncateStr(stdoutStr, 1000))
		}

		if inv.Event == "PreToolUse" {
			if blocked, reason := parseHookBlockDecision(ctx, stdoutStr, stderrStr, err); blocked {
				outcome.Blocked = true
				outcome.Reason = reason
				return outcome
			}
		} else if err != nil {
			log.Printf("hook %s (%s) exited with error: %v (%s)", hook.ID, inv.Event, err, truncateStr(stderrStr, 200))
		}
	}
	return outcome
}

func parseHookBlockDecision(ctx context.Context, stdoutStr, stderrStr string, runErr error) (bool, string) {
	if strings.HasPrefix(stdoutStr, "{") {
		var parsed struct {
			Decision string `json:"decision"`
			Reason   string `json:"reason"`
			Continue *bool  `json:"continue"`
		}
		if json.Unmarshal([]byte(stdoutStr), &parsed) == nil {
			if strings.EqualFold(parsed.Decision, "block") || strings.EqualFold(parsed.Decision, "deny") || (parsed.Continue != nil && !*parsed.Continue) {
				reason := strings.TrimSpace(parsed.Reason)
				if reason == "" {
					reason = i18n.T(ctx, "하네스 훅(PreToolUse)에 의해 차단되었습니다.", "Blocked by harness hook (PreToolUse).")
				}
				return true, reason
			}
		}
	}
	if runErr != nil {
		var exitErr *exec.ExitError
		if errors.As(runErr, &exitErr) && exitErr.ExitCode() == 2 {
			reason := stderrStr
			if reason == "" {
				reason = stdoutStr
			}
			if reason == "" {
				reason = i18n.T(ctx, "하네스 훅(PreToolUse)이 실행을 차단했습니다 (exit 2).", "Harness hook (PreToolUse) blocked execution (exit 2).")
			}
			return true, truncateStr(reason, 400)
		}
	}
	return false, ""
}
