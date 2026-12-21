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
	ParentToolCallID string
	Role             string
	Task             string
	ReadOnly         bool
	ModelOverride    string
	EffortOverride   string // "", "low", "medium", "high", "xhigh", or "max"
	WorkspacePath    string // optional subdir/worktree inside parent workspace
	HarnessOverride  string           // "", "morphcode", or "native"
	AccessMode       model.AccessMode // current effective access mode
}

// ToolEnv provides workspace context and interactive callbacks to tool implementations.
type ToolEnv struct {
	WorkspacePath       string
	DataRoot            string
	MemberID            string
	ProjectID           string
	ThreadID            string
	ToolCallID          string
	AccessMode          model.AccessMode
	RestrictedNetwork   bool
	MemoryDisabled      bool
	MemoryReadOnly      bool
	MemoryTeamOnly      bool
	EnforceMemoryConfig bool
	BgJobs              *BackgroundProcessManager
	FileTracker         *FileReadTracker
	ScheduleOps         ScheduleOps
	BuildCommandEnv     func(base []string) []string
	ApplyIsolation      func(cmd *exec.Cmd) error
	SaveProjectEnv      func(values map[string]string, source string) error
	OnProgress          func(stdout, stderr string)
	// SteerPending reports that the user queued new instructions mid-turn; long waits return early.
	SteerPending func() bool
	SetTodos     func(todos []TodoItem)
	GetTodos     func() []TodoItem
	AskUser      func(ctx context.Context, title, message string, questions []model.QuestionItem) (model.QuestionResponse, error)
	SubmitPlan   func(ctx context.Context, title, plan string) (approved bool, targetMode model.AccessMode, clearContext bool, reason string, err error)
	RunSubagent  func(ctx context.Context, req SubagentRequest) (string, error)
	// RenameThread renames the current thread and returns the stored title (nil outside a thread turn).
	RenameThread func(ctx context.Context, title string) (string, error)
	// ThreadOps reads the member's other threads for read_thread and list_threads (nil outside a thread turn).
	ThreadOps   ThreadOps
	StartThread ThreadStarter
	// OpenPreview starts or reuses the managed lightweight preview runtime and opens Morph's Preview sidebar.
	OpenPreview PreviewOpener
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
	registerThreadTools(r)
	registerPreviewTools(r)
	if !includeSubagent {
		r.Remove("subagent")
	}
	return r
}

// NewStaffRegistry constructs the clean, non-coding built-in tool suite for Morph Staff on HostHatch morphcode.
// Excludes local filesystem/shell/toolchain coding tools; Staff uses morph-plugins MCP (inbox, reply drafts,
// tasks, memories, Space, 1Password, Google, Slack, GitHub, Linear, etc.) and Sneaky cloud browser instead.
func NewStaffRegistry(includeSubagent bool) *ToolRegistry {
	r := &ToolRegistry{
		defs:     make(map[string]ToolDef),
		handlers: make(map[string]ToolHandler),
	}
	registerWebTools(r)
	registerCollabTools(r)
	registerScheduleTools(r)
	r.Remove("submit_plan")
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
	return ToolDisplayTitleForLang(i18n.DefaultLang, name, rawArgs)
}

// ToolDisplayTitleCtx produces a localized human-readable label using the language in ctx.
func ToolDisplayTitleCtx(ctx context.Context, name string, rawArgs json.RawMessage) string {
	return ToolDisplayTitleForLang(i18n.FromContext(ctx), name, rawArgs)
}

// ToolDisplayTitleForLang produces a concise human-readable label localized for lang.
func ToolDisplayTitleForLang(lang i18n.Lang, name string, rawArgs json.RawMessage) string {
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
	case StartThreadToolName:
		return i18n.Pick(lang, "새 스레드 시작 · ", "Start thread · ") + truncateText(str("project"), 48)
	case RenameThreadToolName:
		if t := str("title"); t != "" {
			return i18n.Pick(lang, "채팅방 제목 변경 · ", "Rename thread · ") + truncateText(t, 48)
		}
		return i18n.Pick(lang, "채팅방 제목 변경", "Rename thread")
	case ReadThreadToolName:
		if id := model.ThreadIDFromLinkOrID(str("thread_id")); id != "" {
			return i18n.Pick(lang, "스레드 읽기 · ", "Read thread · ") + truncateText(id, 48)
		}
		return i18n.Pick(lang, "스레드 읽기", "Read thread")
	case ListThreadsToolName:
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "스레드 찾기 · ", "Find threads · ") + truncateText(q, 48)
		}
		return i18n.Pick(lang, "스레드 목록", "List threads")
	case OpenPreviewToolName:
		if p := str("path"); p != "" {
			return i18n.Pick(lang, "프리뷰 열기 · ", "Open preview · ") + truncateText(p, 48)
		}
		return i18n.Pick(lang, "프리뷰 열기", "Open preview")
	case "memory_read":
		return "Read memory"
	case "memory_write":
		return "Save memory"
	default:
		if strings.HasPrefix(name, "mcp__") {
			parts := strings.SplitN(strings.TrimPrefix(name, "mcp__"), "__", 2)
			if len(parts) == 2 {
				serverName, toolName := parts[0], parts[1]
				if friendly := friendlyMCPToolTitle(lang, serverName, toolName, str); friendly != "" {
					return friendly
				}
				return serverName + " · " + toolName
			}
		}
		return name
	}
}

func friendlyMCPToolTitle(lang i18n.Lang, serverName, toolName string, str func(string) string) string {
	switch toolName {
	case "team_list_rooms":
		if src := str("source"); src != "" && src != "all" {
			return i18n.Pick(lang, "Morph Team 방 목록 · ", "Morph Team rooms · ") + src
		}
		return i18n.Pick(lang, "Morph Team 방 목록", "List Morph Team rooms")
	case "team_read_messages":
		if r := str("room_id"); r != "" {
			return i18n.Pick(lang, "Morph Team 메시지 읽기 · ", "Read Morph Team · ") + truncateText(r, 28)
		}
		return i18n.Pick(lang, "Morph Team 메시지 읽기", "Read Morph Team messages")
	case "team_read_thread":
		return i18n.Pick(lang, "Morph Team 스레드 읽기", "Read Morph Team thread")
	case "team_read_attachment":
		if f := str("filename"); f != "" {
			return i18n.Pick(lang, "Morph Team 첨부파일 읽기 · ", "Read Morph Team attachment · ") + truncateText(f, 28)
		}
		return i18n.Pick(lang, "Morph Team 첨부파일 읽기", "Read Morph Team attachment")
	case "slack_read_file":
		if f := str("file_id"); f != "" {
			return i18n.Pick(lang, "Slack 파일 읽기 · ", "Read Slack file · ") + truncateText(f, 28)
		}
		return i18n.Pick(lang, "Slack 파일 읽기", "Read Slack file")
	case "slack_upload_file":
		if f := str("filename"); f != "" {
			return i18n.Pick(lang, "Slack 파일 업로드 · ", "Upload Slack file · ") + truncateText(f, 28)
		}
		return i18n.Pick(lang, "Slack 파일 업로드", "Upload Slack file")
	case "team_search":
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "Morph Team 검색 · ", "Search Morph Team · ") + truncateText(q, 32)
		}
		return i18n.Pick(lang, "Morph Team 검색", "Search Morph Team")
	case "team_post_message":
		if r := str("room_id"); r != "" {
			return i18n.Pick(lang, "Morph Team 메시지 전송 · ", "Post to Morph Team · ") + truncateText(r, 28)
		}
		return i18n.Pick(lang, "Morph Team 메시지 전송", "Post Morph Team message")
	case "team_edit_message":
		return i18n.Pick(lang, "Morph Team 메시지 수정", "Edit Morph Team message")
	case "team_delete_message":
		return i18n.Pick(lang, "Morph Team 메시지 삭제", "Delete Morph Team message")
	case "team_react":
		return i18n.Pick(lang, "Morph Team 리액션", "React in Morph Team")
	case "team_manage_channel":
		return i18n.Pick(lang, "Morph Team 채널 관리", "Manage Morph Team channel")
	case "team_list_members":
		return i18n.Pick(lang, "Morph Team 멤버 조회", "List Morph Team members")
	case "staff_list_inbox":
		if ch := str("channel"); ch != "" {
			return i18n.Pick(lang, "받은 대화 확인 · ", "Check inbox · ") + ch
		}
		return i18n.Pick(lang, "받은 대화 확인", "Check inbox")
	case "staff_read_conversation":
		return i18n.Pick(lang, "대화 상세 읽기", "Read conversation")
	case "staff_search_messages":
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "메시지 검색 · ", "Search messages · ") + truncateText(q, 36)
		}
		return i18n.Pick(lang, "메시지 검색", "Search messages")
	case "staff_sync_channels":
		return i18n.Pick(lang, "연동 채널 동기화", "Sync connected channels")
	case "staff_draft_reply":
		return i18n.Pick(lang, "답장 초안 작성", "Draft reply")
	case "staff_mark_thread":
		return i18n.Pick(lang, "대화 상태 변경", "Update conversation status")
	case "staff_list_tasks":
		return i18n.Pick(lang, "할 일 목록 확인", "Check tasks")
	case "staff_create_task":
		if t := str("title"); t != "" {
			return i18n.Pick(lang, "할 일 추가 · ", "Add task · ") + truncateText(t, 36)
		}
		return i18n.Pick(lang, "할 일 추가", "Add task")
	case "staff_complete_task":
		return i18n.Pick(lang, "할 일 완료 처리", "Complete task")
	case "staff_list_approvals":
		return i18n.Pick(lang, "승인 대기 확인", "Check pending approvals")
	case "staff_list_memories":
		return i18n.Pick(lang, "기억 확인", "Check memories")
	case "staff_save_memory":
		if t := str("title"); t != "" {
			return i18n.Pick(lang, "기억 저장 · ", "Save memory · ") + truncateText(t, 36)
		}
		return i18n.Pick(lang, "기억 저장", "Save memory")
	case "staff_delete_memory":
		return i18n.Pick(lang, "기억 삭제", "Delete memory")
	case "staff_search_space":
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "Space 검색 · ", "Search Space · ") + truncateText(q, 36)
		}
		return i18n.Pick(lang, "Space 문서 검색", "Search Space docs")
	case "morph_request_login":
		if svc := str("service"); svc != "" {
			return i18n.Pick(lang, "로그인 요청 · ", "Request login · ") + svc
		}
		return i18n.Pick(lang, "로그인 요청", "Request login")
	case "onepassword_list_vaults":
		return i18n.Pick(lang, "1Password 볼트 조회", "List 1Password vaults")
	case "onepassword_search_items":
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "1Password 검색 · ", "Search 1Password · ") + truncateText(q, 32)
		}
		return i18n.Pick(lang, "1Password 항목 검색", "Search 1Password items")
	case "onepassword_get_item_fields":
		return i18n.Pick(lang, "1Password 필드 확인", "Read 1Password fields")
	case "onepassword_sync_browser_login":
		if u := str("url"); u != "" {
			return i18n.Pick(lang, "브라우저 자동 로그인 · ", "Browser auto-login · ") + truncateText(u, 36)
		}
		return i18n.Pick(lang, "브라우저 자동 로그인", "Browser auto-login")
	case "onepassword_fill_card":
		if q := str("query"); q != "" {
			return i18n.Pick(lang, "결제 카드 자동 입력 · ", "Autofill payment card · ") + truncateText(q, 24)
		}
		return i18n.Pick(lang, "결제 카드 자동 입력", "Autofill payment card")
	case "onepassword_run_with_secrets":
		return i18n.Pick(lang, "1Password 비밀값 실행", "Run with 1Password secrets")
	}
	if serverName == "morph-browser" {
		switch toolName {
		case "browser_navigate":
			if u := str("url"); u != "" {
				return i18n.Pick(lang, "웹 열기 · ", "Open URL · ") + truncateText(u, 42)
			}
			return i18n.Pick(lang, "웹 페이지 이동", "Navigate web page")
		case "browser_snapshot":
			return i18n.Pick(lang, "화면 읽기", "Read page")
		case "browser_click":
			return i18n.Pick(lang, "버튼 클릭", "Click element")
		case "browser_type":
			return i18n.Pick(lang, "텍스트 입력", "Type text")
		case "browser_wait_for":
			return i18n.Pick(lang, "화면 대기", "Wait for page")
		}
	}
	return ""
}
