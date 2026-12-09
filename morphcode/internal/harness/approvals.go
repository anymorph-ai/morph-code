package harness

import (
	"context"
	"errors"
	"fmt"
	"path/filepath"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// ApprovalOutcome is a member's decision on a tool approval with the feedback they gave, such as
// "Use pnpm instead of npm" on a denial. Adapters pass Reason back to the agent so it can change course.
// On a plan approval, TargetAccessMode is the mode the member picked for the implementation and ClearContext
// asks for the implementation to start in a new session with only the approved plan.
type ApprovalOutcome struct {
	Decision         model.ApprovalDecision
	Reason           string
	TargetAccessMode model.AccessMode
	ClearContext     bool
}

// Allowed reports whether the outcome lets the tool run.
func (o ApprovalOutcome) Allowed() bool {
	switch o.Decision {
	case model.ApprovalAllowOnce, model.ApprovalAllowThread, model.ApprovalAllowPrefix:
		return true
	}
	return false
}

// ApprovalFeedbackHandlerFunc asks the member to approve a tool call and returns their decision with feedback.
type ApprovalFeedbackHandlerFunc func(ctx context.Context, req ToolApprovalRequest) (ApprovalOutcome, error)

// ErrForkUnsupported reports that the adapter running a thread cannot fork its provider session.
var ErrForkUnsupported = errors.New("adapter cannot fork a provider session")

// ErrCompactUnsupported reports that the adapter has no native compaction for the thread's session.
var ErrCompactUnsupported = errors.New("adapter cannot compact the provider session natively")

// ForkSessionPrefix marks a stored provider session that a thread forks on its first turn instead of resuming,
// for a provider such as Claude Code that forks a session only while running a turn (`--fork-session`).
const ForkSessionPrefix = "fork:"

// Forker is an adapter that copies a provider session into a new thread, so the fork continues the
// conversation natively instead of replaying it as text.
type Forker interface {
	ForkThread(ctx context.Context, req TurnRequest, sourceSessionID string) (newSessionID string, err error)
}

// CompactResult carries token accounting reported by a native provider compaction.
type CompactResult struct {
	PreTokens  int64
	PostTokens int64
	Usage      *model.TokenUsage
}

// Compactor is an adapter that compacts a thread's provider session natively.
type Compactor interface {
	Compact(ctx context.Context, req TurnRequest) (*CompactResult, error)
}

// NativeAutoCompactor marks an adapter whose official CLI runs its own automatic context compaction,
// so Morph delegates thresholds to the CLI instead of resetting the provider session externally.
type NativeAutoCompactor interface {
	HasNativeAutoCompact() bool
}

// hasApprovalHandler reports whether a member can be asked to approve tool calls in this turn.
func (r TurnRequest) hasApprovalHandler() bool {
	return r.ApprovalFeedbackHandler != nil || r.ApprovalHandler != nil
}

// requestApproval asks the member through the richer feedback handler when the server set one, and the
// decision-only handler otherwise. A turn without either runs the tool, as before approvals existed.
func (r TurnRequest) requestApproval(ctx context.Context, tar ToolApprovalRequest) (ApprovalOutcome, error) {
	if r.ApprovalFeedbackHandler != nil {
		return r.ApprovalFeedbackHandler(ctx, tar)
	}
	if r.ApprovalHandler != nil {
		d, err := r.ApprovalHandler(ctx, tar)
		return ApprovalOutcome{Decision: d}, err
	}
	return ApprovalOutcome{Decision: model.ApprovalAllowOnce}, nil
}

// reportSession tells the server about a provider session the adapter created or discovered, so it survives a
// daemon restart.
func (r TurnRequest) reportSession(provider model.Provider, sessionID, accountID string) {
	if r.OnSessionID == nil || strings.TrimSpace(sessionID) == "" {
		return
	}
	r.OnSessionID(provider, sessionID, accountID)
}

// denialMessage is what the agent reads when the member denies a tool call.
func denialMessage(reason string) string {
	return denialMessageCtx(context.Background(), reason)
}

func denialMessageCtx(ctx context.Context, reason string) string {
	if reason = strings.TrimSpace(reason); reason != "" {
		return i18n.Tf(ctx, "사용자가 이 작업을 거절했습니다. 사유: %s", "The user declined this action. Reason: %s", reason)
	}
	return i18n.T(ctx, "사용자가 이 작업을 거절했습니다.", "The user declined this action.")
}

// shellMetaChars are characters that chain, substitute or redirect shell commands. A command holding any of them
// never matches a saved prefix rule, and a prefix holding one is never saved.
const shellMetaChars = ";&|`$()<>\n\r"

// NormalizeCommandPreview is a command as a member reads it: one line with single spaces, and the inner command
// of a `bash -lc "..."` wrapper the CLIs add.
func NormalizeCommandPreview(command string) string {
	fields := strings.Fields(strings.TrimSpace(command))
	if len(fields) >= 3 {
		switch filepath.Base(fields[0]) {
		case "bash", "sh", "zsh":
			if fields[1] == "-lc" || fields[1] == "-c" {
				inner := strings.Join(fields[2:], " ")
				if len(inner) >= 2 && (inner[0] == '\'' || inner[0] == '"') && inner[len(inner)-1] == inner[0] {
					inner = inner[1 : len(inner)-1]
				}
				return strings.Join(strings.Fields(inner), " ")
			}
		}
	}
	return strings.Join(fields, " ")
}

// CommandPrefixOf suggests the reusable prefix of a command for an allowlist rule: the program and its
// subcommand, such as "npm test" for "npm test --watch" or "npm run build" for "npm run build -- --prod".
// It returns "" for a command that chains or redirects, which a prefix rule can never cover safely.
func CommandPrefixOf(command string) string {
	cmd := NormalizeCommandPreview(command)
	if cmd == "" || strings.ContainsAny(cmd, shellMetaChars) {
		return ""
	}
	fields := strings.Fields(cmd)
	prefix := []string{fields[0]}
	limit := 2
	if len(fields) > 1 && (fields[1] == "run" || fields[1] == "exec" || fields[1] == "x") {
		limit = 3
	}
	for _, f := range fields[1:] {
		if len(prefix) >= limit || !isPlainWord(f) {
			break
		}
		prefix = append(prefix, f)
	}
	return strings.Join(prefix, " ")
}

// isPlainWord reports whether a command argument names a subcommand rather than a flag, path or value.
func isPlainWord(s string) bool {
	if s == "" || strings.HasPrefix(s, "-") {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == ':' || r == '.') {
			return false
		}
	}
	return true
}

// diffPreviewFromInput builds a short unified-style preview of a file edit from a tool's input, covering the
// field names Claude Code (old_string/new_string, content) and structured edit tools (TargetContent/ReplacementContent,
// CodeContent) use.
func diffPreviewFromInput(path string, input map[string]any) string {
	oldText := firstStringField(input, "old_string", "TargetContent", "oldText")
	newText := firstStringField(input, "new_string", "ReplacementContent", "newText")
	if newText == "" && oldText == "" {
		newText = firstStringField(input, "content", "CodeContent", "file_text")
	}
	if edits, ok := input["edits"].([]any); ok && oldText == "" && newText == "" {
		var parts []string
		for _, raw := range edits {
			if e, ok := raw.(map[string]any); ok {
				if p := diffPreviewFromInput(path, e); p != "" {
					parts = append(parts, p)
				}
			}
		}
		return truncateStr(strings.Join(parts, "\n"), 8000)
	}
	if oldText == "" && newText == "" {
		return ""
	}
	var b strings.Builder
	if path != "" {
		fmt.Fprintf(&b, "--- a/%s\n+++ b/%s\n", path, path)
	}
	for _, line := range splitPreviewLines(oldText) {
		b.WriteString("-" + line + "\n")
	}
	for _, line := range splitPreviewLines(newText) {
		b.WriteString("+" + line + "\n")
	}
	return truncateStr(strings.TrimRight(b.String(), "\n"), 8000)
}

func splitPreviewLines(s string) []string {
	if s == "" {
		return nil
	}
	return strings.Split(strings.TrimRight(s, "\n"), "\n")
}
