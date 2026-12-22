package agent

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func mustWriteTestFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", filepath.Dir(path), err)
	}
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestBuildSystemPromptMergesRootInstructionsOverrideAndRules(t *testing.T) {
	ws := t.TempDir()
	mustWriteTestFile(t, filepath.Join(ws, "AGENTS.md"), "# Root AGENTS\n- Always run go test.")
	mustWriteTestFile(t, filepath.Join(ws, "AGENTS.override.md"), "# Root Override\n- Use race detector.")
	mustWriteTestFile(t, filepath.Join(ws, "CLAUDE.md"), "# Root CLAUDE\n- Keep diffs small.")
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "CLAUDE.md"), "# DotClaude\n- Prefer explicit errors.")
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "rules", "general.md"), "Never commit secrets.")
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "rules", "sub", "style.md"), "---\ndescription: Style rules\n---\nUse Conventional Commits.")
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "rules", "server-only.md"), "---\npaths:\n  - \"server/**/*.ts\"\n---\nUse strict TypeScript in server.")

	staticPrompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: ws,
		AccessMode:    model.AccessFullAccess,
	})

	for _, want := range []string{
		"# Root AGENTS",
		"# Root Override",
		"# Root CLAUDE",
		"# DotClaude",
		"Never commit secrets.",
		"Use Conventional Commits.",
	} {
		if !strings.Contains(staticPrompt, want) {
			t.Fatalf("expected static prompt to include %q, got:\n%s", want, staticPrompt)
		}
	}
	// Path-scoped .claude/rules files must stay out of the unconditional static prompt.
	if strings.Contains(staticPrompt, "Use strict TypeScript in server.") {
		t.Fatalf("path-scoped .claude/rules file leaked into static prompt:\n%s", staticPrompt)
	}
	// AGENTS.md must appear before AGENTS.override.md so overrides come later.
	if strings.Index(staticPrompt, "# Root AGENTS") >= strings.Index(staticPrompt, "# Root Override") {
		t.Fatalf("expected AGENTS.md before AGENTS.override.md:\n%s", staticPrompt)
	}
}

func TestBuildSystemPromptDeduplicatesIdenticalAndSymlinkedRootInstructions(t *testing.T) {
	ws := t.TempDir()
	const shared = "# Shared Workspace Rules\n- Follow repo style."
	agentsPath := filepath.Join(ws, "AGENTS.md")
	mustWriteTestFile(t, agentsPath, shared)
	if err := os.Symlink(agentsPath, filepath.Join(ws, "CLAUDE.md")); err != nil {
		t.Fatalf("symlink CLAUDE.md: %v", err)
	}
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "CLAUDE.md"), shared+"\n")

	staticPrompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath: ws,
	})
	if count := strings.Count(staticPrompt, "# Shared Workspace Rules"); count != 1 {
		t.Fatalf("expected deduplicated root instructions count=1, got %d:\n%s", count, staticPrompt)
	}
}

func TestBuildSystemPromptSkillsUnifiedScanAndCloudIsolation(t *testing.T) {
	ws := t.TempDir()
	dataRoot := t.TempDir()
	fakeHome := t.TempDir()

	// Project skills: plain `skills/` + grouped 2-level folder + folded YAML description + override of home skill.
	mustWriteTestFile(t, filepath.Join(ws, "skills", "alpha", "SKILL.md"), "---\nname: alpha\ndescription: >-\n  Project alpha\n  folded line\n---\nbody")
	mustWriteTestFile(t, filepath.Join(ws, "skills", "team", "beta", "SKILL.md"), "---\nname: beta\ndescription: |\n  Literal line one\n  Literal line two\n---\nbody")

	// Member skills: account skills default to manual-only unless opted into auto-invoke.
	mustWriteTestFile(t, filepath.Join(dataRoot, "members", "aaron", "skills", "member-only", "SKILL.md"), "---\nname: member-only\ndescription: Member scoped skill\nauto-invoke: true\n---\n")
	mustWriteTestFile(t, filepath.Join(dataRoot, "members", "aaron", "skills", "member-manual", "SKILL.md"), "---\nname: member-manual\ndescription: Manual only account skill\n---\n")

	// Ambient home skills (codex, claude, agents) + hidden dirs that must be ignored.
	mustWriteTestFile(t, filepath.Join(fakeHome, ".codex", "skills", "alpha", "SKILL.md"), "---\nname: alpha\ndescription: Home alpha should lose to project\n---\n")
	mustWriteTestFile(t, filepath.Join(fakeHome, ".codex", "skills", "ops", "home-grouped", "SKILL.md"), "---\nname: home-grouped\ndescription: >-\n  Home grouped\n  multiline desc\n---\n")
	mustWriteTestFile(t, filepath.Join(fakeHome, ".codex", "skills", ".system", "hidden-sys", "SKILL.md"), "---\nname: hidden-sys\ndescription: Should be skipped\n---\n")
	mustWriteTestFile(t, filepath.Join(fakeHome, ".claude", "skills", ".trash", "trashed", "SKILL.md"), "---\nname: trashed\ndescription: Should be skipped\n---\n")
	mustWriteTestFile(t, filepath.Join(fakeHome, ".claude", "skills", "claude-home", "SKILL.md"), "---\ndescription: Claude home skill\n---\n")
	mustWriteTestFile(t, filepath.Join(fakeHome, ".agents", "skills", "agents-home", "SKILL.md"), "just plain text")

	// 1. LocalOnly (IncludeAmbientHomeSkills=true): includes project `skills/`, grouped skills, member skills, and home skills.
	localPrompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath:            ws,
		DataRoot:                 dataRoot,
		MemberID:                 "aaron",
		IncludeAmbientHomeSkills: true,
		AmbientHomeDir:           fakeHome,
	})
	for _, want := range []string{
		"- alpha (",
		"Project alpha folded line",
		"- beta (",
		"Literal line one Literal line two",
		"- member-only (",
		"- home-grouped (",
		"Home grouped multiline desc",
		"- claude-home (",
		"Claude home skill",
		"- agents-home (",
	} {
		if !strings.Contains(localPrompt, want) {
			t.Fatalf("expected local prompt skills to contain %q, got:\n%s", want, localPrompt)
		}
	}
	for _, forbidden := range []string{
		"Home alpha should lose to project",
		"hidden-sys",
		"trashed",
		"member-manual",
	} {
		if strings.Contains(localPrompt, forbidden) {
			t.Fatalf("unexpected skill content %q in local prompt:\n%s", forbidden, localPrompt)
		}
	}

	// 2. Cloud isolation (IncludeAmbientHomeSkills=false): MUST NOT read ambient home skills.
	cloudPrompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		WorkspacePath:            ws,
		DataRoot:                 dataRoot,
		MemberID:                 "aaron",
		IncludeAmbientHomeSkills: false,
		AmbientHomeDir:           fakeHome,
	})
	if !strings.Contains(cloudPrompt, "Project alpha folded line") || !strings.Contains(cloudPrompt, "member-only") {
		t.Fatalf("expected project and member skills in cloud prompt:\n%s", cloudPrompt)
	}
	for _, homeSkill := range []string{"home-grouped", "claude-home", "agents-home"} {
		if strings.Contains(cloudPrompt, homeSkill) {
			t.Fatalf("cloud prompt leaked ambient home skill %q:\n%s", homeSkill, cloudPrompt)
		}
	}

	// 3. Staff mode honors IncludeAmbientHomeSkills too.
	staffLocal, _ := BuildSystemPromptParts(SystemPromptOptions{
		IsStaff:                  true,
		DataRoot:                 dataRoot,
		MemberID:                 "aaron",
		IncludeAmbientHomeSkills: true,
		AmbientHomeDir:           fakeHome,
	})
	if !strings.Contains(staffLocal, "home-grouped") || !strings.Contains(staffLocal, "member-only") {
		t.Fatalf("expected staff local prompt to include member and ambient skills:\n%s", staffLocal)
	}
	staffCloud, _ := BuildSystemPromptParts(SystemPromptOptions{
		IsStaff:                  true,
		DataRoot:                 dataRoot,
		MemberID:                 "aaron",
		IncludeAmbientHomeSkills: false,
		AmbientHomeDir:           fakeHome,
	})
	if strings.Contains(staffCloud, "home-grouped") {
		t.Fatalf("staff cloud prompt leaked ambient home skill:\n%s", staffCloud)
	}
}

func TestNestedAgentsAndScopedRulesLoadedOnFileTools(t *testing.T) {
	ws := t.TempDir()
	outside := t.TempDir()

	// Root instructions (already in static prompt; must NOT be re-attached as nested instructions).
	mustWriteTestFile(t, filepath.Join(ws, "AGENTS.md"), "# Root Only\n- Root rule.")

	// Nested instructions under server/ and server/src/.
	serverAgentsPath := filepath.Join(ws, "server", "AGENTS.md")
	mustWriteTestFile(t, serverAgentsPath, "# Server AGENTS\n- Always run npm test.")
	mustWriteTestFile(t, filepath.Join(ws, "server", "AGENTS.override.md"), "# Server Override\n- Prefer vitest.")
	// Identical CLAUDE.md symlink should be deduplicated.
	if err := os.Symlink(serverAgentsPath, filepath.Join(ws, "server", "CLAUDE.md")); err != nil {
		t.Fatalf("symlink server/CLAUDE.md: %v", err)
	}
	mustWriteTestFile(t, filepath.Join(ws, "server", "src", "CLAUDE.md"), "# Src CLAUDE\n- No default exports.")

	// Scoped .claude/rules files.
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "rules", "server-ts.md"), "---\npaths:\n  - \"server/**/*.ts\"\n---\nUse strict TS types in server.")
	mustWriteTestFile(t, filepath.Join(ws, ".claude", "rules", "swift-only.md"), "---\npaths:\n  - \"apple/**/*.swift\"\n---\nUse AnymorphColor in SwiftUI.")

	// Target files.
	mustWriteTestFile(t, filepath.Join(ws, "server", "src", "app.ts"), "export const x = 1;\n")
	mustWriteTestFile(t, filepath.Join(ws, "server", "src", "other.ts"), "export const y = 2;\n")
	mustWriteTestFile(t, filepath.Join(ws, "apple", "App.swift"), "struct App {}\n")
	mustWriteTestFile(t, filepath.Join(outside, "AGENTS.md"), "# Outside AGENTS\n- Must never load.")
	mustWriteTestFile(t, filepath.Join(outside, "note.txt"), "external note\n")

	reg := NewDefaultRegistry(false)
	env := ToolEnv{
		WorkspacePath: ws,
		FileTracker:   NewFileReadTracker(),
	}

	// 1. First read of server/src/app.ts attaches nested server/AGENTS.md, server/AGENTS.override.md, server/src/CLAUDE.md, and matching server-ts.md rule.
	out1 := execToolForTest(t, reg, env, "read", `{"path":"server/src/app.ts"}`)
	if out1.IsError {
		t.Fatalf("read app.ts failed: %s", out1.Text())
	}
	txt1 := out1.Text()
	for _, want := range []string{
		"<workspace_instructions path=\"server/AGENTS.md\">",
		"# Server AGENTS",
		"<workspace_instructions path=\"server/AGENTS.override.md\">",
		"# Server Override",
		"<workspace_instructions path=\"server/src/CLAUDE.md\">",
		"# Src CLAUDE",
		"<workspace_instructions path=\".claude/rules/server-ts.md\">",
		"Use strict TS types in server.",
	} {
		if !strings.Contains(txt1, want) {
			t.Fatalf("expected nested instructions %q on first read, got:\n%s", want, txt1)
		}
	}
	if strings.Contains(txt1, "# Root Only") {
		t.Fatalf("root AGENTS.md must not be re-injected as nested:\n%s", txt1)
	}
	if strings.Contains(txt1, "Use AnymorphColor in SwiftUI.") {
		t.Fatalf("non-matching swift rule must not be attached when reading ts file:\n%s", txt1)
	}
	if strings.Count(txt1, "# Server AGENTS") != 1 {
		t.Fatalf("symlinked server/CLAUDE.md should be deduplicated:\n%s", txt1)
	}

	// 2. Reading another file in the same subtree must NOT re-attach already delivered instructions.
	out2 := execToolForTest(t, reg, env, "read", `{"path":"server/src/other.ts"}`)
	if out2.IsError {
		t.Fatalf("read other.ts failed: %s", out2.Text())
	}
	if strings.Contains(out2.Text(), "<workspace_instructions") {
		t.Fatalf("already-delivered nested instructions should not repeat:\n%s", out2.Text())
	}

	// 3. Updating server/AGENTS.md on disk delivers the updated content on the next read.
	mustWriteTestFile(t, serverAgentsPath, "# Server AGENTS v2\n- Run vitest --run.")
	out3 := execToolForTest(t, reg, env, "read", `{"path":"server/src/other.ts"}`)
	if !strings.Contains(out3.Text(), "# Server AGENTS v2") {
		t.Fatalf("expected updated server/AGENTS.md to re-deliver on content change, got:\n%s", out3.Text())
	}
	if strings.Contains(out3.Text(), "# Src CLAUDE") {
		t.Fatalf("unchanged server/src/CLAUDE.md should not re-deliver:\n%s", out3.Text())
	}

	// 4. Directly reading an AGENTS.md file must not duplicate its own content as an attachment.
	freshEnv := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	outDirect := execToolForTest(t, reg, freshEnv, "read", `{"path":"server/AGENTS.md"}`)
	if strings.Contains(outDirect.Text(), "<workspace_instructions path=\"server/AGENTS.md\">") {
		t.Fatalf("reading server/AGENTS.md directly should not attach itself:\n%s", outDirect.Text())
	}

	// 5. Write and edit tools attach undelivered nested instructions for newly touched subtrees.
	writeEnv := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	outWrite := execToolForTest(t, reg, writeEnv, "write", `{"path":"apple/NewView.swift","content":"struct NewView {}\n"}`)
	if outWrite.IsError {
		t.Fatalf("write failed: %s", outWrite.Text())
	}
	if !strings.Contains(outWrite.Text(), "Use AnymorphColor in SwiftUI.") {
		t.Fatalf("expected write to attach matching apple swift rule, got:\n%s", outWrite.Text())
	}

	editEnv := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	outEdit := execToolForTest(t, reg, editEnv, "edit", `{"path":"apple/App.swift","old_text":"struct App {}","new_text":"struct App { let v = 1 }"}`)
	if outEdit.IsError {
		t.Fatalf("edit failed: %s", outEdit.Text())
	}
	if !strings.Contains(outEdit.Text(), "Use AnymorphColor in SwiftUI.") {
		t.Fatalf("expected edit to attach matching apple swift rule, got:\n%s", outEdit.Text())
	}

	// 6. Files outside workspace must never trigger nested workspace instruction loading.
	outOutside := execToolForTest(t, reg, env, "read", `{"path":"`+filepath.Join(outside, "note.txt")+`"}`)
	if strings.Contains(outOutside.Text(), "# Outside AGENTS") {
		t.Fatalf("outside-workspace AGENTS.md must not load:\n%s", outOutside.Text())
	}
}

func TestRuleGlobMatchingAndSymlinkedSkills(t *testing.T) {
	cases := []struct {
		pattern string
		rel     string
		want    bool
	}{
		{"server/**/*.ts", "server/app.ts", true},
		{"server/**/*.ts", "server/src/deep/app.ts", true},
		{"server/**/*.ts", "apple/app.ts", false},
		{"*.swift", "apple/Views/Main.swift", true},
		{"{server,apple}/**/*.{ts,swift}", "apple/App.swift", true},
		{"{server,apple}/**/*.{ts,swift}", "docs/README.md", false},
	}
	for _, tc := range cases {
		if got := matchesAnyRuleGlob([]string{tc.pattern}, tc.rel); got != tc.want {
			t.Fatalf("matchesAnyRuleGlob(%q, %q) = %v, want %v", tc.pattern, tc.rel, got, tc.want)
		}
	}

	// Inline array and globs frontmatter forms.
	paths, body := parseRuleFrontmatter("---\nglobs: [\"morphcode/**/*.go\", \"*.md\"]\n---\nGo rule body.")
	if len(paths) != 2 || paths[0] != "morphcode/**/*.go" || paths[1] != "*.md" || strings.TrimSpace(body) != "Go rule body." {
		t.Fatalf("unexpected parseRuleFrontmatter result: paths=%v body=%q", paths, body)
	}

	// Symlinked skill directory under ambient ~/.codex/skills must be discovered.
	fakeHome := t.TempDir()
	linkedTarget := filepath.Join(t.TempDir(), "linked-skill")
	mustWriteTestFile(t, filepath.Join(linkedTarget, "SKILL.md"), "---\nname: linked-skill\ndescription: Symlinked skill works\n---\n")
	if err := os.MkdirAll(filepath.Join(fakeHome, ".codex", "skills"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(linkedTarget, filepath.Join(fakeHome, ".codex", "skills", "linked-skill")); err != nil {
		t.Fatal(err)
	}
	prompt, _ := BuildSystemPromptParts(SystemPromptOptions{
		IncludeAmbientHomeSkills: true,
		AmbientHomeDir:           fakeHome,
	})
	if !strings.Contains(prompt, "linked-skill") || !strings.Contains(prompt, "Symlinked skill works") {
		t.Fatalf("expected symlinked skill in prompt, got:\n%s", prompt)
	}
}
