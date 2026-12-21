package server

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func TestExpandBuiltinSlashCommand(t *testing.T) {
	t.Run("grill-me and grillme alias", func(t *testing.T) {
		for _, input := range []string{"/grill-me 결제 리팩터링", "/grillme 결제 리팩터링", "/grill-me"} {
			res := expandBuiltinSlashCommand(input)
			if !res.Matched {
				t.Fatalf("expected %q to match", input)
			}
			if res.Command != "grill-me" {
				t.Fatalf("expected canonical command grill-me, got %q", res.Command)
			}
			if res.EnableSwarm {
				t.Fatalf("grill-me should not enable swarm")
			}
			if !strings.Contains(res.ExpandedPrompt, "<morph_workflow command=\"/grill-me\">") {
				t.Fatalf("expected grill-me workflow header, got: %s", res.ExpandedPrompt)
			}
			if strings.Contains(input, "결제") && !strings.Contains(res.ExpandedPrompt, "결제 리팩터링") {
				t.Fatalf("expected user args preserved, got: %s", res.ExpandedPrompt)
			}
		}
	})

	t.Run("learn without args and with args", func(t *testing.T) {
		res := expandBuiltinSlashCommand("/learn")
		if !res.Matched || res.Command != "learn" {
			t.Fatalf("expected /learn to match, got %+v", res)
		}
		if !strings.Contains(res.ExpandedPrompt, "AGENTS.md") || !strings.Contains(res.ExpandedPrompt, "SKILL.md") {
			t.Fatalf("expected AGENTS.md and SKILL.md guidance in /learn prompt")
		}

		res2 := expandBuiltinSlashCommand("/learn 배포 체크리스트 규칙화")
		if !res2.Matched || !strings.Contains(res2.ExpandedPrompt, "배포 체크리스트 규칙화") {
			t.Fatalf("expected /learn args preserved, got %+v", res2)
		}
	})

	t.Run("goal and boost", func(t *testing.T) {
		goal := expandBuiltinSlashCommand("/goal 모든 테스트 통과시켜줘")
		if !goal.Matched || goal.Command != "goal" || goal.EnableSwarm {
			t.Fatalf("unexpected /goal result: %+v", goal)
		}
		if !strings.Contains(goal.ExpandedPrompt, "모든 테스트 통과시켜줘") {
			t.Fatalf("expected /goal args preserved")
		}

		boost := expandBuiltinSlashCommand("/boost 인증 보안 감사")
		if !boost.Matched || boost.Command != "boost" || boost.EnableSwarm {
			t.Fatalf("unexpected /boost result: %+v", boost)
		}
		if !strings.Contains(boost.ExpandedPrompt, "인증 보안 감사") {
			t.Fatalf("expected /boost args preserved")
		}
	})

	t.Run("swarm and teamwork enable swarm", func(t *testing.T) {
		for _, tc := range []struct {
			in   string
			want string
		}{
			{"/swarm 프론트엔드와 백엔드 병렬 구현", "swarm"},
			{"/teamwork 보안·성능·테스트 3관점 리뷰", "teamwork"},
		} {
			res := expandBuiltinSlashCommand(tc.in)
			if !res.Matched || res.Command != tc.want {
				t.Fatalf("expected %q -> %q, got %+v", tc.in, tc.want, res)
			}
			if !res.EnableSwarm {
				t.Fatalf("expected %q to enable swarm", tc.in)
			}
			if !strings.Contains(res.ExpandedPrompt, "swarm_add") || !strings.Contains(res.ExpandedPrompt, "swarm_wait") {
				t.Fatalf("expected swarm tool guidance in expanded prompt: %s", res.ExpandedPrompt)
			}
		}
	})

	t.Run("non-matching prompts untouched", func(t *testing.T) {
		for _, input := range []string{
			"일반 메시지입니다",
			"/tmp/project/demo/main.go 읽어줘",
			"/unknown-cmd hello",
			"중간에 /learn 들어간 문장",
		} {
			res := expandBuiltinSlashCommand(input)
			if res.Matched {
				t.Fatalf("did not expect %q to match, got %+v", input, res)
			}
			if res.ExpandedPrompt != input {
				t.Fatalf("expected untouched prompt for %q, got %q", input, res.ExpandedPrompt)
			}
		}
	})
}

func TestHandleListSlashCommands(t *testing.T) {
	st, err := store.NewStore(t.TempDir() + "/morph.db")
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{DataRoot: t.TempDir()})
	req := httptest.NewRequest(http.MethodGet, "/v1/code/slash-commands", nil)
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	var resp struct {
		Commands []BuiltinSlashCommand `json:"commands"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode response: %v", err)
	}
	want := map[string]bool{"grill-me": false, "learn": false, "goal": false, "boost": false, "swarm": false, "teamwork": false}
	for _, c := range resp.Commands {
		if _, ok := want[c.ID]; ok {
			want[c.ID] = true
		}
	}
	for id, found := range want {
		if !found {
			t.Fatalf("missing built-in slash command %q in response", id)
		}
	}
}

func TestExpandPromptSlashCommandSkills(t *testing.T) {
	dataRoot := t.TempDir()
	ws := t.TempDir()
	t.Setenv("HOME", t.TempDir())

	st, err := store.NewStore(filepath.Join(t.TempDir(), "morph.db"))
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()
	pool := router.NewProviderStore()

	srv := New(st, pool, Options{
		DataRoot:  dataRoot,
		LocalOnly: true,
	})

	// Seed a daemon-owned account skill and verify prompt expansion.
	accountSkillPath := filepath.Join(dataRoot, "members", "aaron", "skills", "safe-work", "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(accountSkillPath), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(accountSkillPath, []byte("---\nname: safe-work\ndescription: Safe work checklist\n---\n\nAlways verify before editing.\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	srv.ensureIsolatedMemberSkills("aaron")

	// 1. Account skill expands inline with body.
	got := srv.expandPromptSlashCommand("aaron", ws, "/safe-work 진행 ㄱㄱ")
	if !got.Matched || !got.IsSkill || got.Command != "safe-work" || got.Args != "진행 ㄱㄱ" {
		t.Fatalf("unexpected skill expansion: %+v", got)
	}
	if got.SkillPath != accountSkillPath {
		t.Fatalf("expected account skill path %q, got %q", accountSkillPath, got.SkillPath)
	}
	if !strings.Contains(got.ExpandedPrompt, `<morph_skill name="safe-work" path=`) ||
		!strings.Contains(got.ExpandedPrompt, "Always verify before editing.") ||
		!strings.Contains(got.ExpandedPrompt, "User request:\n진행 ㄱㄱ") {
		t.Fatalf("unexpected expanded skill prompt:\n%s", got.ExpandedPrompt)
	}
	if strings.Contains(got.ExpandedPrompt, "description: Safe work checklist") {
		t.Fatalf("frontmatter should be stripped from injected skill body:\n%s", got.ExpandedPrompt)
	}

	// 2. Skill invoked without trailing args still expands cleanly.
	noArgs := srv.expandPromptSlashCommand("aaron", ws, "/safe-work")
	if !noArgs.Matched || !noArgs.IsSkill || strings.Contains(noArgs.ExpandedPrompt, "User request:") {
		t.Fatalf("unexpected no-arg skill expansion: %+v", noArgs)
	}

	// 3. Project skill overrides account skill with the same slug.
	projSkillPath := filepath.Join(ws, ".agents", "skills", "safe-work", "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(projSkillPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(projSkillPath, []byte("---\nname: safe-work\ndescription: Project override\n---\n\nProject specific rules.\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	overridden := srv.expandPromptSlashCommand("aaron", ws, "/safe-work check diff")
	if !overridden.Matched || overridden.SkillPath != projSkillPath || !strings.Contains(overridden.ExpandedPrompt, "Project specific rules.") {
		t.Fatalf("project skill should override account skill, got: %+v", overridden)
	}

	// 4. Built-in commands take precedence even if a skill uses the same slug.
	boostSkillPath := filepath.Join(ws, ".agents", "skills", "boost", "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(boostSkillPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(boostSkillPath, []byte("---\nname: boost\n---\n\nCustom boost\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	builtin := srv.expandPromptSlashCommand("aaron", ws, "/boost audit")
	if !builtin.Matched || builtin.IsSkill || !strings.Contains(builtin.ExpandedPrompt, `<morph_workflow command="/boost">`) {
		t.Fatalf("built-in workflow must take precedence over skill: %+v", builtin)
	}

	// 5. Paths, unknown slash tokens, and mid-sentence tokens stay untouched.
	for _, raw := range []string{
		"/Users/sy/.morphcode/members/seongyun/skills/safe-work/SKILL.md",
		"/nonexistent-skill hello",
		"please run /safe-work later",
	} {
		untouched := srv.expandPromptSlashCommand("aaron", ws, raw)
		if untouched.Matched || untouched.ExpandedPrompt != raw {
			t.Fatalf("expected untouched prompt for %q, got %+v", raw, untouched)
		}
	}

	// 6. Multiple leading chips (multiple skills, skill + workflow in either order, deduplication, trailing paths).
	deploySkillPath := filepath.Join(ws, ".agents", "skills", "deploy-check", "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(deploySkillPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(deploySkillPath, []byte("---\nname: deploy-check\n---\n\nVerify staging rollout.\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	twoSkills := srv.expandPromptSlashCommand("aaron", ws, "/safe-work /deploy-check 배포 점검")
	if !twoSkills.Matched || !twoSkills.IsSkill || twoSkills.Args != "배포 점검" {
		t.Fatalf("expected two skills to expand, got %+v", twoSkills)
	}
	if len(twoSkills.Commands) != 2 || twoSkills.Commands[0] != "safe-work" || twoSkills.Commands[1] != "deploy-check" {
		t.Fatalf("unexpected commands order: %+v", twoSkills.Commands)
	}
	if !strings.Contains(twoSkills.ExpandedPrompt, "Project specific rules.") ||
		!strings.Contains(twoSkills.ExpandedPrompt, "Verify staging rollout.") ||
		!strings.Contains(twoSkills.ExpandedPrompt, "<morph_skill> blocks above") ||
		!strings.Contains(twoSkills.ExpandedPrompt, "User request:\n배포 점검") {
		t.Fatalf("unexpected multi-skill prompt:\n%s", twoSkills.ExpandedPrompt)
	}

	skillAndSwarm := srv.expandPromptSlashCommand("aaron", ws, "/safe-work /swarm 병렬 구현")
	if !skillAndSwarm.Matched || !skillAndSwarm.EnableSwarm || skillAndSwarm.Args != "병렬 구현" {
		t.Fatalf("expected skill + swarm to enable swarm, got %+v", skillAndSwarm)
	}
	if !skillAndSwarm.HasCommand("safe-work") || !skillAndSwarm.HasCommand("swarm") {
		t.Fatalf("expected HasCommand for both skill and swarm: %+v", skillAndSwarm.Commands)
	}
	if !strings.Contains(skillAndSwarm.ExpandedPrompt, `<morph_skill name="safe-work"`) ||
		!strings.Contains(skillAndSwarm.ExpandedPrompt, `<morph_workflow command="/swarm">`) {
		t.Fatalf("expected both skill and workflow blocks:\n%s", skillAndSwarm.ExpandedPrompt)
	}

	workflowAndSkill := srv.expandPromptSlashCommand("aaron", ws, "/boost /deploy-check 보안 감사")
	if !workflowAndSkill.Matched || workflowAndSkill.Args != "보안 감사" {
		t.Fatalf("expected workflow + skill expansion, got %+v", workflowAndSkill)
	}
	if !workflowAndSkill.HasCommand("boost") || !workflowAndSkill.HasCommand("deploy-check") {
		t.Fatalf("expected HasCommand for boost and deploy-check: %+v", workflowAndSkill.Commands)
	}
	if strings.Index(workflowAndSkill.ExpandedPrompt, `<morph_workflow command="/boost">`) >
		strings.Index(workflowAndSkill.ExpandedPrompt, `<morph_skill name="deploy-check"`) {
		t.Fatalf("expected workflow block before skill block:\n%s", workflowAndSkill.ExpandedPrompt)
	}

	deduped := srv.expandPromptSlashCommand("aaron", ws, "/safe-work /safe-work check once")
	if strings.Count(deduped.ExpandedPrompt, `<morph_skill name="safe-work"`) != 1 || deduped.Args != "check once" {
		t.Fatalf("expected duplicate leading skill deduplicated, got %+v\n%s", deduped, deduped.ExpandedPrompt)
	}

	skillThenPath := srv.expandPromptSlashCommand("aaron", ws, "/safe-work /Users/sy/main.go 읽어줘")
	if !skillThenPath.Matched || skillThenPath.Args != "/Users/sy/main.go 읽어줘" {
		t.Fatalf("expected path after leading skill preserved as args, got %+v", skillThenPath)
	}

	skillThenUnknown := srv.expandPromptSlashCommand("aaron", ws, "/safe-work /not-a-skill hello")
	if !skillThenUnknown.Matched || skillThenUnknown.Args != "/not-a-skill hello" {
		t.Fatalf("expected unknown token after leading skill preserved as args, got %+v", skillThenUnknown)
	}
}

func TestExpandBuiltinSlashCommandChainedWorkflows(t *testing.T) {
	chained := expandBuiltinSlashCommand("/boost /swarm 병렬 감사")
	if !chained.Matched || !chained.EnableSwarm || chained.Args != "병렬 감사" {
		t.Fatalf("unexpected chained builtin expansion: %+v", chained)
	}
	if !chained.HasCommand("boost") || !chained.HasCommand("swarm") {
		t.Fatalf("expected both boost and swarm commands, got %+v", chained.Commands)
	}
	if !strings.Contains(chained.ExpandedPrompt, `<morph_workflow command="/boost">`) ||
		!strings.Contains(chained.ExpandedPrompt, `<morph_workflow command="/swarm">`) {
		t.Fatalf("expected both workflow directives:\n%s", chained.ExpandedPrompt)
	}
}

func TestPrepareGoalTurnWithMultiChipPrompts(t *testing.T) {
	dataRoot := t.TempDir()
	ws := t.TempDir()
	t.Setenv("HOME", t.TempDir())

	st, err := store.NewStore(filepath.Join(t.TempDir(), "morph.db"))
	if err != nil {
		t.Fatalf("store: %v", err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{DataRoot: dataRoot})

	skillPath := filepath.Join(ws, ".agents", "skills", "safe-work", "SKILL.md")
	if err := os.MkdirAll(filepath.Dir(skillPath), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(skillPath, []byte("---\nname: safe-work\n---\n\nAlways verify.\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	proj, err := st.CreateProject(model.Project{Name: "Goal Repo", WorkspacePath: ws, MemberID: "aaron"})
	if err != nil {
		t.Fatalf("create project: %v", err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "Goal test"})
	if err != nil {
		t.Fatalf("create thread: %v", err)
	}

	for _, raw := range []string{
		"/safe-work /goal 모든 테스트 통과",
		"/goal /safe-work 모든 테스트 통과",
	} {
		exp := srv.expandPromptSlashCommand("aaron", ws, raw)
		updated := srv.prepareGoalTurn(th, raw, exp)
		if updated.Goal == nil || updated.Goal.Text != "모든 테스트 통과" {
			t.Fatalf("for %q expected goal text %q, got %+v", raw, "모든 테스트 통과", updated.Goal)
		}
	}
}
