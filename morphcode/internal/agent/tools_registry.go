package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os/exec"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// ToolOutput is the structured result returned by a built-in or MCP tool execution.
type ToolOutput struct {
	Blocks      []ContentBlock
	IsError     bool
	Stdout      string
	Stderr      string
	ExitCode    *int
	DiffPreview string
	// Plan approval propagation when submit_plan is approved by the user.
	PlanApproved     bool
	ApprovedPlan     string
	TargetAccessMode model.AccessMode
	ClearContext     bool
}

// Text returns the concatenated text blocks of the tool output.
func (o ToolOutput) Text() string {
	var b strings.Builder
	for _, blk := range o.Blocks {
		if blk.Type == BlockText && blk.Text != "" {
			if b.Len() > 0 {
				b.WriteString("\n")
			}
			b.WriteString(blk.Text)
		}
	}
	return b.String()
}

func toolOK(text string) ToolOutput {
	return ToolOutput{Blocks: []ContentBlock{{Type: BlockText, Text: text}}}
}

func toolErr(format string, args ...any) ToolOutput {
	return ToolOutput{
		Blocks:  []ContentBlock{{Type: BlockText, Text: "Error: " + fmt.Sprintf(format, args...)}},
		IsError: true,
	}
}

// SubagentRequest configures one delegated worker execution launched by the orchestrator.
type SubagentRequest struct {
	Role            string
	Task            string
	ReadOnly        bool
	ModelOverride   string
	HarnessOverride string // "", "morphcode", or "native"
	// AccessMode is the delegating turn's access mode when it called the subagent tool, which an approved plan
	// may have changed since the turn started. Empty means the turn's starting mode.
	AccessMode model.AccessMode
}

// ToolEnv provides workspace context and interactive callbacks to tool implementations.
type ToolEnv struct {
	WorkspacePath     string
	DataRoot          string
	MemberID          string
	ProjectID         string
	ThreadID          string
	AccessMode        model.AccessMode
	RestrictedNetwork bool
	BgJobs            *BackgroundProcessManager
	FileTracker       *FileReadTracker
	ScheduleOps       ScheduleOps
	BuildCommandEnv   func(base []string) []string
	ApplyIsolation    func(cmd *exec.Cmd) error
	SaveProjectEnv    func(values map[string]string, source string) error
	OnProgress        func(stdout, stderr string)
	SetTodos          func(todos []TodoItem)
	GetTodos          func() []TodoItem
	AskUser           func(ctx context.Context, title, message string, questions []model.QuestionItem) (model.QuestionResponse, error)
	SubmitPlan        func(ctx context.Context, title, plan string) (approved bool, targetMode model.AccessMode, clearContext bool, reason string, err error)
	RunSubagent       func(ctx context.Context, req SubagentRequest) (string, error)
}

// ToolHandler executes one tool call.
type ToolHandler func(ctx context.Context, env ToolEnv, args json.RawMessage) ToolOutput

// ToolRegistry stores all built-in + MCP tools available in a turn.
type ToolRegistry struct {
	order    []string
	defs     map[string]ToolDef
	handlers map[string]ToolHandler
}

// NewDefaultRegistry constructs the complete omp-inspired Go built-in tool suite.
func NewDefaultRegistry(includeSubagent bool) *ToolRegistry {
	r := &ToolRegistry{
		defs:     make(map[string]ToolDef),
		handlers: make(map[string]ToolHandler),
	}
	registerFSTools(r)
	registerSearchTools(r)
	registerExecTools(r)
	registerWebTools(r)
	registerCollabTools(r)
	registerScheduleTools(r)
	registerMemoryTools(r)
	registerEnvTools(r)
	if !includeSubagent {
		r.Remove("subagent")
	}
	return r
}

// Register adds or replaces a tool in the registry.
func (r *ToolRegistry) Register(def ToolDef, handler ToolHandler) {
	if _, exists := r.defs[def.Name]; !exists {
		r.order = append(r.order, def.Name)
	}
	r.defs[def.Name] = def
	r.handlers[def.Name] = handler
}

// Remove unregisters a tool (e.g. subagent at max recursion depth or mutating tools in read-only subagent).
func (r *ToolRegistry) Remove(name string) {
	delete(r.defs, name)
	delete(r.handlers, name)
	out := r.order[:0]
	for _, n := range r.order {
		if n != name {
			out = append(out, n)
		}
	}
	r.order = out
}

// RemoveMutating strips all mutating tools (used for read-only research subagents).
func (r *ToolRegistry) RemoveMutating() {
	var toDrop []string
	for _, name := range r.order {
		if r.defs[name].Mutating {
			toDrop = append(toDrop, name)
		}
	}
	for _, name := range toDrop {
		r.Remove(name)
	}
}

// Definitions returns all registered tool schemas in deterministic registration order.
func (r *ToolRegistry) Definitions() []ToolDef {
	out := make([]ToolDef, 0, len(r.order))
	for _, name := range r.order {
		if def, ok := r.defs[name]; ok {
			out = append(out, def)
		}
	}
	return out
}

// Get looks up a tool definition and handler.
func (r *ToolRegistry) Get(name string) (ToolDef, ToolHandler, bool) {
	def, ok := r.defs[name]
	if !ok {
		return ToolDef{}, nil, false
	}
	return def, r.handlers[name], true
}

// ToolDisplayTitle produces a concise human-readable label for Morph Code's timeline block.
func ToolDisplayTitle(name string, rawArgs json.RawMessage) string {
	return ToolDisplayTitleCtx(context.Background(), name, rawArgs)
}

// ToolDisplayTitleCtx produces a concise localized human-readable label for Morph Code's timeline block.
func ToolDisplayTitleCtx(ctx context.Context, name string, rawArgs json.RawMessage) string {
	var m map[string]any
	_ = json.Unmarshal(rawArgs, &m)
	str := func(k string) string {
		if v, ok := m[k].(string); ok {
			return strings.TrimSpace(v)
		}
		return ""
	}
	switch name {
	case "read":
		if p := str("path"); p != "" {
			return "Read " + p
		}
		return "Read file"
	case "edit":
		if p := str("path"); p != "" {
			return "Edit " + p
		}
		return "Edit file"
	case "write":
		if p := str("path"); p != "" {
			return "Write " + p
		}
		return "Write file"
	case "delete_file":
		if p := str("path"); p != "" {
			return "Delete " + p
		}
		return "Delete file"
	case "move_file":
		if from, to := str("from"), str("to"); from != "" && to != "" {
			return "Move " + from + " -> " + to
		}
		return "Move file"
	case "web_fetch":
		if u := str("url"); u != "" {
			return "Fetch " + truncateText(u, 60)
		}
		return "Fetch URL"
	case "bash_status":
		if id := str("job_id"); id != "" {
			return "Check job " + id
		}
		return "Check background job"
	case "bash_kill":
		if id := str("job_id"); id != "" {
			return "Stop job " + id
		}
		return "Stop background job"
	case "ensure_toolchain":
		return "Install workspace toolchains"
	case "request_env_sync":
		if preset := str("cli_preset"); preset != "" {
			return "Sync " + preset + " auth"
		}
		if key := str("env_key"); key != "" {
			return "Request " + key
		}
		return "Request environment sync"
	case "todo_read":
		return "Read checklist"
	case "bash":
		if c := str("command"); c != "" {
			if len(c) > 80 {
				c = c[:80] + "..."
			}
			return "$ " + c
		}
		return "Run command"
	case "grep":
		if pat := str("pattern"); pat != "" {
			return "Grep " + pat
		}
		return "Search code"
	case "find":
		if pat := str("pattern"); pat != "" {
			return "Find " + pat
		}
		return "Find files"
	case "ls":
		if p := str("path"); p != "" {
			return "List " + p
		}
		return "List directory"
	case "subagent":
		role := str("role")
		if role == "" {
			role = "Worker"
		}
		if h := str("harness"); h != "" {
			return "Worker [" + h + "] · " + role
		}
		return "Worker · " + role
	case "todo_write":
		return "Update checklist"
	case "ask_user":
		return "Ask user"
	case "submit_plan":
		return "Submit plan"
	case "schedule_create":
		if t := str("title"); t != "" {
			return "Schedule · " + t
		}
		if iv := str("interval"); iv != "" {
			return "Schedule loop (" + iv + ")"
		}
		return "Create schedule"
	case "schedule_list":
		return "List schedules"
	case "schedule_delete":
		return "Stop schedule"
	case "memory_read":
		return "Read memory"
	case "memory_write":
		return "Save memory"
	default:
		if strings.HasPrefix(name, "mcp__") {
			parts := strings.SplitN(strings.TrimPrefix(name, "mcp__"), "__", 2)
			if len(parts) == 2 {
				serverName, toolName := parts[0], parts[1]
				if friendly := friendlyMCPToolTitle(ctx, serverName, toolName, str); friendly != "" {
					return friendly
				}
				return serverName + " · " + toolName
			}
		}
		return name
	}
}

func friendlyMCPToolTitle(ctx context.Context, serverName, toolName string, str func(string) string) string {
	switch toolName {
	case "staff_list_inbox":
		if ch := str("channel"); ch != "" {
			return i18n.T(ctx, "받은 대화 확인 · ", "Check inbox · ") + ch
		}
		return i18n.T(ctx, "받은 대화 확인", "Check inbox")
	case "staff_read_conversation":
		return i18n.T(ctx, "대화 상세 읽기", "Read conversation")
	case "staff_search_messages":
		if q := str("query"); q != "" {
			return i18n.T(ctx, "메시지 검색 · ", "Search messages · ") + truncateText(q, 36)
		}
		return i18n.T(ctx, "메시지 검색", "Search messages")
	case "staff_sync_channels":
		return i18n.T(ctx, "연동 채널 동기화", "Sync channels")
	case "staff_draft_reply":
		return i18n.T(ctx, "답장 초안 작성", "Draft reply")
	case "staff_mark_thread":
		return i18n.T(ctx, "대화 상태 변경", "Update conversation status")
	case "staff_list_tasks":
		return i18n.T(ctx, "할 일 목록 확인", "List tasks")
	case "staff_create_task":
		if t := str("title"); t != "" {
			return i18n.T(ctx, "할 일 추가 · ", "Add task · ") + truncateText(t, 36)
		}
		return i18n.T(ctx, "할 일 추가", "Add task")
	case "staff_complete_task":
		return i18n.T(ctx, "할 일 완료 처리", "Complete task")
	case "staff_list_approvals":
		return i18n.T(ctx, "승인 대기 확인", "Check pending approvals")
	case "staff_list_memories":
		return i18n.T(ctx, "기억 확인", "Check memory")
	case "staff_save_memory":
		if t := str("title"); t != "" {
			return i18n.T(ctx, "기억 저장 · ", "Save memory · ") + truncateText(t, 36)
		}
		return i18n.T(ctx, "기억 저장", "Save memory")
	case "staff_delete_memory":
		return i18n.T(ctx, "기억 삭제", "Delete memory")
	case "staff_search_space":
		if q := str("query"); q != "" {
			return i18n.T(ctx, "Space 검색 · ", "Search Space · ") + truncateText(q, 36)
		}
		return i18n.T(ctx, "Space 문서 검색", "Search workspace docs")
	}
	if serverName == "morph-browser" {
		switch toolName {
		case "browser_navigate":
			if u := str("url"); u != "" {
				return i18n.T(ctx, "웹 열기 · ", "Open URL · ") + truncateText(u, 42)
			}
			return i18n.T(ctx, "웹 페이지 이동", "Navigate web page")
		case "browser_snapshot":
			return i18n.T(ctx, "화면 읽기", "Read page")
		case "browser_click":
			return i18n.T(ctx, "버튼 클릭", "Click element")
		case "browser_type":
			return i18n.T(ctx, "텍스트 입력", "Type text")
		case "browser_wait_for":
			return i18n.T(ctx, "화면 대기", "Wait for page")
		}
	}
	return ""
}
