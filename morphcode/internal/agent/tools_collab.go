package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// TodoItem represents one step in the agent's live work checklist.
type TodoItem struct {
	ID     string `json:"id"`
	Title  string `json:"title"`
	Status string `json:"status"` // pending, in_progress, completed, cancelled
}

func registerCollabTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "todo_write",
		Description: "Create or replace the current task checklist for multi-step work so progress stays visible and organized.",
		ReadOnly:    true,
		Kind:        model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"todos": map[string]any{
					"type": "array",
					"items": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"id":     map[string]any{"type": "string"},
							"title":  map[string]any{"type": "string"},
							"status": map[string]any{"type": "string", "enum": []string{"pending", "in_progress", "completed", "cancelled"}},
						},
						"required": []string{"title", "status"},
					},
				},
			},
			"required": []string{"todos"},
		},
	}, execTodoWriteTool)

	r.Register(ToolDef{
		Name:        "todo_read",
		Description: "Read the current task checklist for this thread.",
		ReadOnly:    true,
		Kind:        model.ToolKindOther,
		Parameters: map[string]any{
			"type":       "object",
			"properties": map[string]any{},
		},
	}, execTodoReadTool)

	r.Register(ToolDef{
		Name:        "ask_user",
		Description: "Ask the user one or more concise clarifying questions (with optional choices) when a key product or technical decision is missing.",
		ReadOnly:    true,
		Kind:        model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"title":   map[string]any{"type": "string", "description": "Short heading for the question card."},
				"message": map[string]any{"type": "string", "description": "Optional context explaining why you are asking."},
				"questions": map[string]any{
					"type": "array",
					"items": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"id":       map[string]any{"type": "string"},
							"header":   map[string]any{"type": "string"},
							"question": map[string]any{"type": "string"},
							"options": map[string]any{
								"type": "array",
								"items": map[string]any{
									"type": "object",
									"properties": map[string]any{
										"label":       map[string]any{"type": "string"},
										"description": map[string]any{"type": "string"},
									},
									"required": []string{"label"},
								},
							},
						},
						"required": []string{"question"},
					},
				},
			},
			"required": []string{"questions"},
		},
	}, execAskUserTool)

	r.Register(ToolDef{
		Name:        "submit_plan",
		Description: "In Plan mode, submit your finished Markdown implementation plan for the user to approve before making edits.",
		ReadOnly:    true,
		Kind:        model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"title": map[string]any{"type": "string", "description": "Short plan title."},
				"plan":  map[string]any{"type": "string", "description": "Full Markdown plan."},
			},
			"required": []string{"plan"},
		},
	}, execSubmitPlanTool)

	r.Register(ToolDef{
		Name:        "subagent",
		Description: "Delegate a self-contained research, implementation, review, or test subtask to a focused worker agent running in this workspace and wait for its concise summary. Multiple read_only, parallel_safe, or distinct workspace_path worker calls run in parallel (up to 4 concurrent). Workers can run on either morphcode (fast Go harness) or a provider's official native CLI (claude/codex/agy).",
		ReadOnly:    false,
		Kind:        model.ToolKindAgent,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"role":           map[string]any{"type": "string", "description": "Short role name (e.g. 'Codebase Researcher', 'Implementation Worker', 'Test Runner')."},
				"task":           map[string]any{"type": "string", "description": "Clear instructions, scope, and what to return."},
				"read_only":      map[string]any{"type": "boolean", "description": "Set true to restrict the worker to research. Code workers otherwise run with Bypass permissions outside Plan mode."},
				"parallel_safe":  map[string]any{"type": "boolean", "description": "Set true when a writable worker owns disjoint files or tasks and may safely run in parallel with sibling subagent calls in the same step."},
				"model":          map[string]any{"type": "string", "description": "Optional canonical model ID override (valid built-ins: 'claude/claude-opus-5-5', 'claude/claude-sonnet-5-5', 'claude/claude-fable-5-2', 'codex/gpt-6.3-astra', 'codex/gpt-6.2-sol', 'agy/gemini-4-neon-medium', 'agy/gemini-4-neon-high', 'agy/gemini-4-neon-xhigh', 'agy/gemini-helium-high', 'agy/gemini-3.8-flash-high', 'deepseek/deepseek-v4.1-flash-eco', 'deepseek/deepseek-v4.1-flash-ultrafast', or a registered custom provider '<provider>/<model>'). Omit to inherit the default worker model."},
				"effort":         map[string]any{"type": "string", "enum": []string{"low", "medium", "high", "xhigh", "max"}, "description": "Optional reasoning effort override for this worker turn."},
				"workspace_path": map[string]any{"type": "string", "description": "Optional relative or absolute directory inside the thread workspace or a sibling git worktree of the same repository."},
				"harness":        map[string]any{"type": "string", "enum": []string{"morphcode", "native"}, "description": "Optional worker harness override: 'morphcode' (fast Go Morph Harness for claude/codex) or 'native' (official claude/codex/agy CLI). Antigravity (agy) always runs on native CLI. Omit to use configured workerHarnesses."},
			},
			"required": []string{"task"},
		},
	}, execSubagentTool)
}

func execTodoWriteTool(_ context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Todos []TodoItem `json:"todos"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	if env.SetTodos != nil {
		env.SetTodos(args.Todos)
	}
	var b strings.Builder
	b.WriteString("Updated checklist:\n")
	for i, it := range args.Todos {
		mark := "[ ]"
		switch it.Status {
		case "in_progress":
			mark = "[~]"
		case "completed":
			mark = "[x]"
		case "cancelled":
			mark = "[-]"
		}
		fmt.Fprintf(&b, "%d. %s %s\n", i+1, mark, it.Title)
	}
	return toolOK(strings.TrimRight(b.String(), "\n"))
}

func execTodoReadTool(_ context.Context, env ToolEnv, _ json.RawMessage) ToolOutput {
	if env.GetTodos == nil {
		return toolOK("Checklist is empty.")
	}
	todos := env.GetTodos()
	if len(todos) == 0 {
		return toolOK("Checklist is empty.")
	}
	var b strings.Builder
	b.WriteString("Current checklist:\n")
	for i, it := range todos {
		mark := "[ ]"
		switch it.Status {
		case "in_progress":
			mark = "[~]"
		case "completed":
			mark = "[x]"
		case "cancelled":
			mark = "[-]"
		}
		fmt.Fprintf(&b, "%d. %s %s\n", i+1, mark, it.Title)
	}
	return toolOK(strings.TrimRight(b.String(), "\n"))
}

func execAskUserTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Title     string               `json:"title"`
		Message   string               `json:"message"`
		Questions []model.QuestionItem `json:"questions"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	if len(args.Questions) == 0 {
		return toolErr("at least one question is required")
	}
	for i := range args.Questions {
		if args.Questions[i].ID == "" {
			args.Questions[i].ID = fmt.Sprintf("q%d", i+1)
		}
		normalizeQuestionOptionValues(args.Questions[i].Options)
	}
	if env.AskUser == nil {
		return toolErr("interactive user questions are not available in this session; proceed with reasonable assumptions")
	}
	resp, err := env.AskUser(ctx, args.Title, args.Message, args.Questions)
	if err != nil {
		return toolErr("ask_user failed: %v", err)
	}
	if strings.EqualFold(resp.Action, "decline") || strings.EqualFold(resp.Action, "cancel") {
		return toolOK("User dismissed the question without answering.")
	}
	raw, _ := json.Marshal(resp.Answers)
	out := "User answers: " + string(raw)
	if note := model.FormatQuestionAttachmentsNote(resp.Attachments); note != "" {
		out += "\n\n" + note
	}
	return toolOK(out)
}

// normalizeQuestionOptionValues gives every option a unique, non-empty value.
// The ask_user schema only exposes labels, and clients key options and answers by value.
func normalizeQuestionOptionValues(opts []model.QuestionOption) {
	seen := make(map[string]bool, len(opts))
	for i := range opts {
		v := strings.TrimSpace(opts[i].Value)
		if v == "" {
			v = strings.TrimSpace(opts[i].Label)
		}
		if v == "" {
			v = fmt.Sprintf("option-%d", i+1)
		}
		if seen[v] {
			base := v
			for n := 2; seen[v]; n++ {
				v = fmt.Sprintf("%s (%d)", base, n)
			}
		}
		seen[v] = true
		opts[i].Value = v
	}
}

func execSubmitPlanTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Title string `json:"title"`
		Plan  string `json:"plan"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	planText := strings.TrimSpace(args.Plan)
	if planText == "" {
		return toolErr("plan content is required")
	}
	if env.SubmitPlan == nil {
		return toolOK("Plan recorded:\n" + planText)
	}
	approved, targetMode, clearCtx, reason, err := env.SubmitPlan(ctx, args.Title, planText)
	if err != nil {
		return toolErr("plan approval error: %v", err)
	}
	if !approved {
		if reason != "" {
			return toolErr("User requested changes to the plan: %s", reason)
		}
		return toolErr("User rejected the plan. Revise it or ask clarifying questions.")
	}
	return ToolOutput{
		Blocks: []ContentBlock{{
			Type: BlockText,
			Text: fmt.Sprintf("Plan approved! Switching access mode to %s (clearContext=%v).", targetMode, clearCtx),
		}},
		PlanApproved:     true,
		ApprovedPlan:     planText,
		TargetAccessMode: targetMode,
		ClearContext:     clearCtx,
	}
}

func execSubagentTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Role          string `json:"role"`
		Task          string `json:"task"`
		ReadOnly      bool   `json:"read_only"`
		ParallelSafe  bool   `json:"parallel_safe"`
		Model         string `json:"model"`
		Effort        string `json:"effort"`
		WorkspacePath string `json:"workspace_path"`
		Harness       string `json:"harness"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	if strings.TrimSpace(args.Task) == "" {
		return toolErr("task is required")
	}
	if env.RunSubagent == nil {
		return toolErr("subagent delegation is not enabled at this recursion depth")
	}
	role := strings.TrimSpace(args.Role)
	if role == "" {
		if args.ReadOnly {
			role = "Researcher"
		} else {
			role = "Worker"
		}
	}
	summary, err := env.RunSubagent(ctx, SubagentRequest{
		ParentToolCallID: env.ToolCallID,
		Role:             role,
		Task:             args.Task,
		ReadOnly:         args.ReadOnly,
		ModelOverride:    strings.TrimSpace(args.Model),
		EffortOverride:   strings.ToLower(strings.TrimSpace(args.Effort)),
		WorkspacePath:    strings.TrimSpace(args.WorkspacePath),
		HarnessOverride:  strings.ToLower(strings.TrimSpace(args.Harness)),
		AccessMode:       env.AccessMode,
	})
	if err != nil {
		return toolErr("subagent (%s) failed: %v", role, err)
	}
	return toolOK(summary)
}
