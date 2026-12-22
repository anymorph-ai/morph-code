package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// RenameThreadToolName is the built-in tool that renames the current Morph Code thread (chat room).
const RenameThreadToolName = "rename_thread"

// MaxThreadTitleRunes caps an agent-chosen thread title so the sidebar row stays readable.
const MaxThreadTitleRunes = 120

// NormalizeThreadTitle trims, collapses whitespace/newlines, drops one pair of wrapping quotes, and clips a title
// to MaxThreadTitleRunes. It returns an error for an empty title.
func NormalizeThreadTitle(raw string) (string, error) {
	title := strings.Join(strings.Fields(raw), " ")
	for _, q := range [][2]string{{`"`, `"`}, {`'`, `'`}, {"“", "”"}, {"「", "」"}} {
		if len(title) >= len(q[0])+len(q[1]) && strings.HasPrefix(title, q[0]) && strings.HasSuffix(title, q[1]) {
			title = strings.TrimSpace(title[len(q[0]) : len(title)-len(q[1])])
			break
		}
	}
	if title == "" {
		return "", errors.New("title is required")
	}
	if utf8.RuneCountInString(title) > MaxThreadTitleRunes {
		title = strings.TrimSpace(string([]rune(title)[:MaxThreadTitleRunes]))
	}
	return title, nil
}

// ReadThreadToolName and ListThreadsToolName are the built-in tools that read the member's other Morph Code
// threads: one thread's details and messages, and the list to find a thread in.
const (
	ReadThreadToolName  = "read_thread"
	ListThreadsToolName = "list_threads"
	StartThreadToolName = "start_thread"
)

// How many messages read_thread returns, and how many threads list_threads returns.
const (
	DefaultThreadReadMessages = 20
	MaxThreadReadMessages     = 100
	DefaultThreadListLimit    = 20
	MaxThreadListLimit        = 50
)

// ThreadStatuses are the statuses list_threads filters by.
var ThreadStatuses = []string{
	string(model.ThreadIdle), string(model.ThreadRunning), string(model.ThreadAwaitingApproval), string(model.ThreadError),
}

// ThreadReadInput is a read_thread call with its arguments checked.
type ThreadReadInput struct {
	ThreadID string
	// Limit is how many messages to return, the latest ones unless Before is set.
	Limit int
	// Before is a message id: the page ends just before it.
	Before string
	// MessageID asks for that one message in full instead of a page.
	MessageID string
	// Query keeps the messages whose text holds it.
	Query string
	// IncludeSteps adds each reply's tool steps.
	IncludeSteps bool
}

// ThreadListInput is a list_threads call with its arguments checked.
type ThreadListInput struct {
	Query           string
	ProjectID       string
	Status          string
	IncludeArchived bool
	Limit           int
}

// ThreadOps reads the member's Morph Code threads for the thread tools. The daemon returns only threads that are
// the member's own, as text for the agent.
type ThreadOps interface {
	Read(ctx context.Context, in ThreadReadInput) (string, error)
	List(ctx context.Context, in ThreadListInput) (string, error)
}

// ReadThreadToolDef describes read_thread, for the built-in registry and the morph-worker MCP alike.
func ReadThreadToolDef() ToolDef {
	return ToolDef{
		Name: ReadThreadToolName,
		Description: "Read another Morph Code thread of this member: its project, status, branch, linked pull requests and " +
			"issues, then its messages (the latest ones by default) and, while it is running, what its turn is doing " +
			"right now. Use it when the request links a thread (morph://code/thread/<id>), mentions one with @, or " +
			"depends on work done in another chat. Do not call it on the current thread (already in context) unless " +
			"passing `query`, `before`, or `message_id` to inspect earlier compacted history. Page back with `before`, " +
			"read one long message in full with `message_id`, or keep only messages holding `query`. Call list_threads " +
			"first when you only know the thread by name.",
		ReadOnly: true,
		Kind:     model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"thread_id":     map[string]any{"type": "string", "description": "Thread ID (e.g. cth-1797062789404866000-76) or its morph://code/thread/<id> link."},
				"limit":         map[string]any{"type": "integer", "description": fmt.Sprintf("Messages to return (default %d, max %d).", DefaultThreadReadMessages, MaxThreadReadMessages)},
				"before":        map[string]any{"type": "string", "description": "Message ID to page back from: returns the messages just before it."},
				"message_id":    map[string]any{"type": "string", "description": "Return this one message in full, with its tool steps, instead of a page."},
				"query":         map[string]any{"type": "string", "description": "Keep only messages whose text contains this (case-insensitive)."},
				"include_steps": map[string]any{"type": "boolean", "description": "Also list each reply's tool steps (commands, edits, searches). Default false."},
			},
			"required": []string{"thread_id"},
		},
	}
}

// ListThreadsToolDef describes list_threads, for the built-in registry and the morph-worker MCP alike.
func ListThreadsToolDef() ToolDef {
	return ToolDef{
		Name: ListThreadsToolName,
		Description: "List this member's other Morph Code threads, most recently active first, to find the one to read with " +
			"read_thread (omits the current thread by default unless explicitly matched by `query`). `query` matches " +
			"the title, branch, thread ID, project name and linked issues or pull requests (e.g. \"ENG-7735\", \"#6482\").",
		ReadOnly: true,
		Kind:     model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"query":            map[string]any{"type": "string", "description": "Words every listed thread must hold in its title, branch, ID, project name, or linked issue or pull request."},
				"project_id":       map[string]any{"type": "string", "description": "Only threads of this project."},
				"status":           map[string]any{"type": "string", "enum": ThreadStatuses, "description": "Only threads in this status."},
				"include_archived": map[string]any{"type": "boolean", "description": "Also list archived threads. Default false."},
				"limit":            map[string]any{"type": "integer", "description": fmt.Sprintf("Threads to return (default %d, max %d).", DefaultThreadListLimit, MaxThreadListLimit)},
			},
		},
	}
}

// ParseThreadReadArgs checks a read_thread call's arguments: the thread comes as its id or its link, and the page
// size is kept between 1 and MaxThreadReadMessages.
func ParseThreadReadArgs(rawArgs json.RawMessage) (ThreadReadInput, error) {
	var args struct {
		ThreadID     string `json:"thread_id"`
		Limit        int    `json:"limit"`
		Before       string `json:"before"`
		MessageID    string `json:"message_id"`
		Query        string `json:"query"`
		IncludeSteps bool   `json:"include_steps"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return ThreadReadInput{}, fmt.Errorf("invalid arguments: %w", err)
	}
	id := model.ThreadIDFromLinkOrID(args.ThreadID)
	if id == "" {
		return ThreadReadInput{}, errors.New("thread_id is required: a thread ID or a morph://code/thread/<id> link")
	}
	return ThreadReadInput{
		ThreadID:     id,
		Limit:        clampCount(args.Limit, DefaultThreadReadMessages, MaxThreadReadMessages),
		Before:       strings.TrimSpace(args.Before),
		MessageID:    strings.TrimSpace(args.MessageID),
		Query:        strings.TrimSpace(args.Query),
		IncludeSteps: args.IncludeSteps,
	}, nil
}

// ParseThreadListArgs checks a list_threads call's arguments: the status must be one a thread has, and the count
// is kept between 1 and MaxThreadListLimit.
func ParseThreadListArgs(rawArgs json.RawMessage) (ThreadListInput, error) {
	var args struct {
		Query           string `json:"query"`
		ProjectID       string `json:"project_id"`
		Status          string `json:"status"`
		IncludeArchived bool   `json:"include_archived"`
		Limit           int    `json:"limit"`
	}
	if len(strings.TrimSpace(string(rawArgs))) > 0 {
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return ThreadListInput{}, fmt.Errorf("invalid arguments: %w", err)
		}
	}
	status := strings.ToLower(strings.TrimSpace(args.Status))
	if status != "" && !slices.Contains(ThreadStatuses, status) {
		return ThreadListInput{}, fmt.Errorf("unknown status %q: use one of %s", status, strings.Join(ThreadStatuses, ", "))
	}
	return ThreadListInput{
		Query:           strings.Join(strings.Fields(args.Query), " "),
		ProjectID:       strings.TrimSpace(args.ProjectID),
		Status:          status,
		IncludeArchived: args.IncludeArchived,
		Limit:           clampCount(args.Limit, DefaultThreadListLimit, MaxThreadListLimit),
	}, nil
}

// clampCount is n kept between 1 and limit, or def when n is not positive.
func clampCount(n, def, limit int) int {
	if n <= 0 {
		return def
	}
	return min(n, limit)
}

// ThreadStarter is bound to a single coding turn, not passed to subagents. Both
// the built-in registry and official CLIs call it with the same arguments.
type ThreadStarter func(context.Context, ThreadStartInput) (string, error)

type ThreadStartInput struct {
	Project string                `json:"project"`
	Prompt  string                `json:"prompt"`
	Title   string                `json:"title"`
	Model   string                `json:"model"`
	Effort  model.ReasoningEffort `json:"effort"`
	Harness string                `json:"harness"`
}

func StartThreadToolDef() ToolDef {
	return ToolDef{
		Name: StartThreadToolName, Mutating: true, Kind: model.ToolKindOther,
		Description: "Only when the user requests a new independent Morph Code thread, create it in the named project and start its first task. Unlike a subagent this returns immediately; share the link and status. Inherits the current permission mode. Model, effort and harness default to the current turn; pass only requested overrides. No chat history is copied.",
		Parameters: map[string]any{
			"type": "object", "additionalProperties": false, "required": []string{"project", "prompt"},
			"properties": map[string]any{
				"project": map[string]any{"type": "string", "description": "Exact project name or project ID on this Mac or Cloud daemon."},
				"prompt":  map[string]any{"type": "string", "description": "Self-contained first task, including any issue ID. Do not repeat the instruction to start another thread."},
				"title":   map[string]any{"type": "string", "description": "Optional thread title."},
				"model":   map[string]any{"type": "string", "description": "Optional model ID, e.g. codex/gpt-6.2-sol or claude/claude-opus-5-5."},
				"effort":  map[string]any{"type": "string", "enum": model.Efforts},
				"harness": map[string]any{"type": "string", "enum": []string{model.HarnessEngineMorphcode, model.HarnessEngineNative}},
			},
		},
	}
}

func (start ThreadStarter) Call(ctx context.Context, raw json.RawMessage) (string, error) {
	if start == nil {
		return "", errors.New("starting threads is not available in this turn")
	}
	var in ThreadStartInput
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&in); err != nil {
		return "", err
	}
	in.Project, in.Prompt = strings.TrimSpace(in.Project), strings.TrimSpace(in.Prompt)
	in.Model = strings.TrimSpace(in.Model)
	if in.Project == "" || in.Prompt == "" {
		return "", errors.New("project and prompt are required")
	}
	if in.Effort != "" && !in.Effort.Valid() {
		return "", fmt.Errorf("invalid effort: use one of %v", model.Efforts)
	}
	if in.Harness != "" && in.Harness != model.HarnessEngineMorphcode && in.Harness != model.HarnessEngineNative {
		return "", errors.New("harness must be morphcode or native")
	}
	if in.Title != "" {
		title, err := NormalizeThreadTitle(in.Title)
		if err != nil {
			return "", err
		}
		in.Title = title
	}
	return start(ctx, in)
}

func registerThreadTools(r *ToolRegistry) {
	r.Register(ReadThreadToolDef(), execReadThreadTool)
	r.Register(ListThreadsToolDef(), execListThreadsTool)
	r.Register(StartThreadToolDef(), func(ctx context.Context, env ToolEnv, raw json.RawMessage) ToolOutput {
		text, err := env.StartThread.Call(ctx, raw)
		if err != nil {
			return toolErr("start thread: %v", err)
		}
		return toolOK(text)
	})
	r.Register(ToolDef{
		Name: RenameThreadToolName,
		Description: "Rename the current Morph Code thread (this chat room) as shown in the sidebar and header. " +
			"Use it whenever the user asks to change, set, or rename this chat's title. The new title is locked, " +
			"so automatic title refresh will not overwrite it.",
		Kind: model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"title": map[string]any{"type": "string", "description": "New thread title (single line, up to 120 characters)."},
			},
			"required": []string{"title"},
		},
	}, execRenameThreadTool)
}

func execReadThreadTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.ThreadOps == nil {
		return toolErr("reading threads is not available in this runtime")
	}
	in, err := ParseThreadReadArgs(rawArgs)
	if err != nil {
		return toolErr("%v", err)
	}
	if env.ThreadID != "" && in.ThreadID == env.ThreadID && in.Query == "" && in.Before == "" && in.MessageID == "" {
		return toolOK(fmt.Sprintf(
			"Thread %s is already the current thread in your active context; skipping full transcript dump. "+
				"Pass `query`, `before`, or `message_id` only if you need to search earlier compacted history, or call %s to find other threads.",
			in.ThreadID, ListThreadsToolName,
		))
	}
	text, err := env.ThreadOps.Read(ctx, in)
	if err != nil {
		return toolErr("read thread: %v", err)
	}
	return toolOK(text)
}

func execListThreadsTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.ThreadOps == nil {
		return toolErr("listing threads is not available in this runtime")
	}
	in, err := ParseThreadListArgs(rawArgs)
	if err != nil {
		return toolErr("%v", err)
	}
	text, err := env.ThreadOps.List(ctx, in)
	if err != nil {
		return toolErr("list threads: %v", err)
	}
	return toolOK(text)
}

func execRenameThreadTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.RenameThread == nil {
		return toolErr("renaming the thread is not available in this runtime")
	}
	var args struct {
		Title string `json:"title"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	title, err := NormalizeThreadTitle(args.Title)
	if err != nil {
		return toolErr("%v", err)
	}
	renamed, err := env.RenameThread(ctx, title)
	if err != nil {
		return toolErr("rename thread: %v", err)
	}
	return toolOK(fmt.Sprintf("Renamed this thread to %q.", renamed))
}
