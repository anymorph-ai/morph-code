package server

import (
	"fmt"
	"net/http"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// BuiltinSlashCommand describes a harness-agnostic Morph workflow slash command.
type BuiltinSlashCommand struct {
	ID          string   `json:"id"`
	Command     string   `json:"command"`
	Aliases     []string `json:"aliases,omitempty"`
	Title       string   `json:"title"`
	Description string   `json:"description"`
	Icon        string   `json:"icon"`
	EnableSwarm bool     `json:"enableSwarm,omitempty"`
}

// slashExpansion is the result of expanding one or more leading built-in slash commands or skills before dispatch.
type slashExpansion struct {
	Matched        bool
	Command        string
	Commands       []string
	Args           string
	ExpandedPrompt string
	EnableSwarm    bool
	IsSkill        bool
	SkillPath      string
}

func (e slashExpansion) HasCommand(id string) bool {
	if strings.EqualFold(e.Command, id) {
		return true
	}
	for _, cmd := range e.Commands {
		if strings.EqualFold(cmd, id) {
			return true
		}
	}
	return false
}

func builtinSlashCommandsForLang(lang i18n.Lang) []BuiltinSlashCommand {
	return []BuiltinSlashCommand{
		{
			ID:          "grill-me",
			Command:     "/grill-me",
			Aliases:     []string{"/grillme"},
			Title:       i18n.Pick(lang, "설계 인터뷰 (Grill Me)", "Design Interview (Grill Me)"),
			Description: i18n.Pick(lang, "구현 전 핵심 설계 결정·트레이드오프를 하나씩 질문해 스펙 확정", "Resolve key design decisions and trade-offs step by step before implementing"),
			Icon:        "questionmark.bubble",
		},
		{
			ID:          "learn",
			Command:     "/learn",
			Title:       i18n.Pick(lang, "학습 반영 (Learn)", "Capture Learnings (Learn)"),
			Description: i18n.Pick(lang, "대화 속 교정·패턴을 AGENTS.md, SKILL.md, 기억 반영 초안으로 제안", "Propose AGENTS.md, SKILL.md, and memory updates from corrections in this thread"),
			Icon:        "sparkles.rectangle.stack",
		},
		{
			ID:          "goal",
			Command:     "/goal",
			Title:       i18n.Pick(lang, "자율 완주 (Goal)", "Autonomous Completion (Goal)"),
			Description: i18n.Pick(lang, "목표 달성·테스트 통과까지 멈추지 않고 검증·수정 반복", "Iterate on fixes and verification until the goal and tests pass"),
			Icon:        "target",
		},
		{
			ID:          "boost",
			Command:     "/boost",
			Title:       i18n.Pick(lang, "심층 분석·검증 (Boost)", "Deep Analysis & Verification (Boost)"),
			Description: i18n.Pick(lang, "다관점 검토·엣지케이스 분석·엄격한 검증 강제", "Enforce multi-angle review, edge-case analysis, and rigorous verification"),
			Icon:        "flame",
		},
		{
			ID:          "swarm",
			Command:     "/swarm",
			Title:       i18n.Pick(lang, "멀티에이전트 스웜 (Swarm)", "Multi-Agent Swarm (Swarm)"),
			Description: i18n.Pick(lang, "격리 worktree·혼합 모델 워커와 공유 보드로 병렬 협업", "Collaborate in parallel with isolated worktrees, mixed-model workers, and a shared board"),
			Icon:        "person.3.sequence",
			EnableSwarm: true,
		},
		{
			ID:          "teamwork",
			Command:     "/teamwork",
			Title:       i18n.Pick(lang, "팀워크 협업 (Teamwork)", "Agent Teamwork (Teamwork)"),
			Description: i18n.Pick(lang, "역할별 에이전트 팀을 꾸려 설계·구현·검증 병렬 수행", "Assemble a role-based agent team to design, implement, and verify in parallel"),
			Icon:        "person.2.wave.2",
			EnableSwarm: true,
		},
	}
}

var builtinSlashCommands = builtinSlashCommandsForLang(i18n.DefaultLang)

func matchBuiltinSlashCommand(token string) *BuiltinSlashCommand {
	low := strings.ToLower(token)
	for i := range builtinSlashCommands {
		c := &builtinSlashCommands[i]
		if strings.EqualFold(c.Command, low) {
			return c
		}
		for _, alias := range c.Aliases {
			if strings.EqualFold(alias, low) {
				return c
			}
		}
	}
	return nil
}

// expandBuiltinSlashCommand detects one or more leading Morph workflow slash commands (e.g. /grill-me, /learn,
// /goal, /boost, /swarm, /teamwork) and returns the expanded provider prompt while keeping the user's original text clean.
func expandBuiltinSlashCommand(prompt string) slashExpansion {
	return expandSlashSequence(prompt, nil)
}

func expandSlashSequence(prompt string, resolveSkill func(token string) (model.SkillItem, string, bool)) slashExpansion {
	rest := strings.TrimSpace(prompt)
	if !strings.HasPrefix(rest, "/") {
		return slashExpansion{ExpandedPrompt: prompt}
	}

	var (
		blocks         []string
		commands       []string
		seenCommands   = make(map[string]struct{})
		enableSwarm    bool
		skillCount     int
		workflowCount  int
		firstSkillPath string
	)

	for strings.HasPrefix(rest, "/") {
		token := rest
		after := ""
		if idx := strings.IndexAny(rest, " \t\n\r"); idx > 0 {
			token = rest[:idx]
			after = strings.TrimSpace(rest[idx+1:])
		}
		slug := token[1:]
		if slug == "" || strings.ContainsAny(slug, "/\\") {
			break
		}

		if matched := matchBuiltinSlashCommand(token); matched != nil {
			key := "workflow:" + strings.ToLower(matched.ID)
			if _, dup := seenCommands[key]; !dup {
				seenCommands[key] = struct{}{}
				directive := workflowDirective(matched.ID)
				blocks = append(blocks, fmt.Sprintf("<morph_workflow command=\"%s\">\n%s\n</morph_workflow>", matched.Command, directive))
				commands = append(commands, matched.ID)
				workflowCount++
				if matched.EnableSwarm {
					enableSwarm = true
				}
			}
			rest = after
			continue
		}

		if resolveSkill != nil {
			if skill, displayPath, ok := resolveSkill(slug); ok {
				body := strings.TrimSpace(skill.Body)
				if body == "" {
					body = strings.TrimSpace(skill.Content)
				}
				if body == "" {
					break
				}
				name := strings.TrimSpace(skill.Name)
				if name == "" {
					name = skill.Slug
				}
				cmd := skill.Slug
				if cmd == "" {
					cmd = name
				}
				key := "skill:" + strings.ToLower(cmd)
				if _, dup := seenCommands[key]; !dup {
					seenCommands[key] = struct{}{}
					blocks = append(blocks, fmt.Sprintf("<morph_skill name=%q path=%q>\n%s\n</morph_skill>", name, displayPath, body))
					commands = append(commands, cmd)
					skillCount++
					if firstSkillPath == "" {
						firstSkillPath = displayPath
					}
				}
				rest = after
				continue
			}
		}

		break
	}

	if len(blocks) == 0 {
		return slashExpansion{ExpandedPrompt: prompt}
	}

	args := strings.TrimSpace(rest)
	var b strings.Builder
	b.WriteString(strings.Join(blocks, "\n\n"))
	if skillCount > 0 {
		blockWord := "block"
		if skillCount > 1 {
			blockWord = "blocks"
		}
		if args != "" {
			fmt.Fprintf(&b, "\n\nFollow the instructions in the <morph_skill> %s above for the user request below.\n\nUser request:\n%s", blockWord, args)
		} else {
			fmt.Fprintf(&b, "\n\nFollow the instructions in the <morph_skill> %s above.", blockWord)
		}
	} else if args != "" {
		b.WriteString("\n\nUser request:\n")
		b.WriteString(args)
	}

	return slashExpansion{
		Matched:        true,
		Command:        commands[0],
		Commands:       commands,
		Args:           args,
		ExpandedPrompt: b.String(),
		EnableSwarm:    enableSwarm,
		IsSkill:        skillCount > 0 && workflowCount == 0,
		SkillPath:      firstSkillPath,
	}
}

func workflowDirective(id string) string {
	switch id {
	case "grill-me":
		return strings.TrimSpace(`
You are running in Morph /grill-me (Design Interview) mode.
- Goal: Stress-test the user's idea, plan, or requirements and resolve every ambiguous architectural, product, or edge-case decision BEFORE implementing.
- Inspect the relevant codebase/files first so you only ask questions that cannot be answered from existing code.
- Ask 1-3 focused, high-leverage questions at a time (use interactive question tools when available, otherwise concise numbered options with a clear recommended default first).
- Do NOT edit files or start implementation until the key decisions are explicitly confirmed by the user.
- Once aligned, present a crisp, concrete implementation specification summarizing the agreed decisions, scope, and verification plan.
`)
	case "learn":
		return strings.TrimSpace(`
You are running in Morph /learn (Behavior & Rule Capture) mode.
- Analyze recent messages, user corrections, overrides, and resolved pitfalls in this conversation to identify reusable behaviors, constraints, or workflows worth persisting.
- If the conversation contains no genuinely reusable learning, say so clearly and stop without proposing noisy edits.
- Classify each finding into the right destination:
  1. Project/workspace rule (AGENTS.md or existing rule file) for universal behavioral guardrails or invariants.
  2. Reusable skill (SKILL.md) for repeatable multi-step tool chains or domain workflows.
  3. Morph memory (memory_save with layer='personal' or layer='team', if available) for durable personal or team facts/preferences.
- Prefer updating an existing rule/skill over creating a duplicate.
- Do NOT modify configuration/rule/skill files immediately: first present a concise proposal with classification, rationale, and exact diff/text additions, and wait for the user's explicit approval before applying.
`)
	case "goal":
		return strings.TrimSpace(`
You are running in Morph /goal (Autonomous Completion) mode.
- Define concrete, objective completion and verification criteria up front (tests, builds, typechecks, runtime checks).
- Work thoroughly and iteratively until EVERY criterion is actually verified and passing—do not stop halfway with unverified edits or "left as an exercise".
- After each change, run the relevant verification commands, inspect real output, and fix every failure or regression.
- Only stop early if you hit a genuine external blocker, missing permission/credential, or irreversible action requiring explicit user approval; in that case, state the exact blocker and verified progress so far.
`)
	case "boost":
		return strings.TrimSpace(`
You are running in Morph /boost (Deep Analysis & Rigorous Verification) mode.
- Slow down and think from multiple angles before acting: architecture, edge cases, failure modes, concurrency/state consistency, security, and performance.
- Verify every assumption directly against source files and real command output—never guess APIs, schemas, or behavior.
- Challenge your own initial solution: identify at least one subtle risk or alternative trade-off and address it cleanly.
- Back your final answer or implementation with thorough automated tests and explicit verification evidence.
`)
	case "swarm", "teamwork":
		return strings.TrimSpace(`
You are running in Morph native /swarm (Multi-Agent Collaboration) mode.
- You are the Coordinator of a harness-agnostic Morph Swarm with access to the 'morph-swarm' MCP tools:
  - swarm_title: set a concise title and goal for the swarm.
  - swarm_add: spawn named worker threads (each can pin any model such as claude/..., codex/..., agy/..., deepseek/..., or omit to inherit your model). Use workspace="worktree" for workers that edit code in parallel so each gets an isolated git worktree/branch; use workspace="inherit" (default) for read-only researchers/reviewers.
  - swarm_status: inspect all workers, their models, worktree branches, live status, and recent shared board posts.
  - swarm_board_post / swarm_board_read: communicate on the shared swarm board; mentioning @<worker-name> wakes a waiting worker with your follow-up.
  - swarm_wait: wait for active workers to finish their current turns and collect their summaries without busy-polling.
  - swarm_kill: terminate a finished or unneeded worker and optionally clean up its worktree.
- Workflow:
  1. Call swarm_title to record the goal.
  2. Partition the work into clean, non-overlapping responsibilities and spawn workers with swarm_add (parallel edits MUST use workspace="worktree").
  3. Call swarm_wait to gather worker results, review/integrate their outputs or branches, run final verification, and report a unified summary to the user.
`)
	default:
		return ""
	}
}

func (s *Server) handleListSlashCommands(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"commands": builtinSlashCommandsForLang(i18n.FromContext(r.Context())),
	})
}

// expandPromptSlashCommand expands one or more leading built-in workflow commands or matching skills (`/<slug> ...`)
// on the execution host by reading the target environment's SKILL.md directly, keeping the stored user
// message clean and avoiding client-side host path leakage across local and cloud targets.
func (s *Server) expandPromptSlashCommand(memberID, workspace, prompt string) slashExpansion {
	return expandSlashSequence(prompt, func(token string) (model.SkillItem, string, bool) {
		return s.resolveSkillForSlash(memberID, workspace, token)
	})
}

func (s *Server) resolveSkillForSlash(memberID, workspace, token string) (model.SkillItem, string, bool) {
	for _, root := range s.skillRoots(memberID, workspace) {
		items := scanSkills(root, true)
		var nameMatch *model.SkillItem
		for i := range items {
			item := &items[i]
			if item.Slug != "" && strings.EqualFold(item.Slug, token) {
				return *item, s.skillDisplayPath(memberID, *item), true
			}
			if nameMatch == nil && item.Name != "" && strings.EqualFold(item.Name, token) {
				nameMatch = item
			}
		}
		if nameMatch != nil {
			return *nameMatch, s.skillDisplayPath(memberID, *nameMatch), true
		}
	}
	return model.SkillItem{}, "", false
}

func (s *Server) skillDisplayPath(_ string, item model.SkillItem) string {
	return item.Path
}
