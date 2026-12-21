package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSearchSymlinkedRootDirectoryDescendsAndDisplaysCleanPaths(t *testing.T) {
	ws := t.TempDir()
	realExternal := t.TempDir()
	if err := os.MkdirAll(filepath.Join(realExternal, "nested"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realExternal, "nested", "sample.go"), []byte("package nested\nconst SymlinkNeedle = true\n"), 0o644); err != nil {
		t.Fatal(err)
	}

	linkParent := t.TempDir()
	extLink := filepath.Join(linkParent, "tmp_alias")
	if err := os.Symlink(realExternal, extLink); err != nil {
		t.Skipf("symlinks unavailable: %v", err)
	}

	env := ToolEnv{WorkspacePath: ws}

	// find through a symlinked external directory must descend and display paths under extLink.
	findArgs, _ := json.Marshal(map[string]any{"pattern": "**/*.go", "path": extLink})
	fOut := execFindTool(context.Background(), env, findArgs)
	if fOut.IsError {
		t.Fatalf("find on symlink root failed: %s", fOut.Text())
	}
	wantPath := filepath.Join(extLink, "nested", "sample.go")
	if !strings.Contains(fOut.Text(), wantPath) {
		t.Fatalf("expected %q in find output, got:\n%s", wantPath, fOut.Text())
	}
	if strings.Contains(fOut.Text(), realExternal) {
		t.Fatalf("find output should display requested symlink root, not resolved target %q:\n%s", realExternal, fOut.Text())
	}

	// grep through a symlinked external directory must descend and display paths under extLink.
	grepArgs, _ := json.Marshal(map[string]any{"pattern": "SymlinkNeedle", "path": extLink, "literal": true})
	gOut := execGrepTool(context.Background(), env, grepArgs)
	if gOut.IsError {
		t.Fatalf("grep on symlink root failed: %s", gOut.Text())
	}
	if !strings.Contains(gOut.Text(), wantPath+":2:") {
		t.Fatalf("expected %q match in grep output, got:\n%s", wantPath, gOut.Text())
	}
	if strings.Contains(gOut.Text(), realExternal) {
		t.Fatalf("grep output should display requested symlink root, not resolved target %q:\n%s", realExternal, gOut.Text())
	}

	// Symlinked workspace root itself must also work cleanly with relative display paths.
	wsLink := filepath.Join(linkParent, "ws_alias")
	if err := os.Symlink(realExternal, wsLink); err != nil {
		t.Fatal(err)
	}
	wsEnv := ToolEnv{WorkspacePath: wsLink}
	fWS := execFindTool(context.Background(), wsEnv, json.RawMessage(`{"pattern":"*.go"}`))
	if fWS.IsError || strings.TrimSpace(fWS.Text()) != filepath.Join("nested", "sample.go") {
		t.Fatalf("find in symlinked workspace: err=%v out=%q", fWS.IsError, fWS.Text())
	}
	gWS := execGrepTool(context.Background(), wsEnv, json.RawMessage(`{"pattern":"SymlinkNeedle","literal":true}`))
	if gWS.IsError || !strings.Contains(gWS.Text(), filepath.Join("nested", "sample.go")+":2:") {
		t.Fatalf("grep in symlinked workspace: err=%v out=%q", gWS.IsError, gWS.Text())
	}
}

func TestSearchGitIgnoreScopedToWorkspaceOnly(t *testing.T) {
	ws := t.TempDir()
	ext := t.TempDir()

	if err := os.WriteFile(filepath.Join(ws, ".gitignore"), []byte("*.log\nsecret_dir/\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{ws, ext} {
		if err := os.MkdirAll(filepath.Join(dir, "secret_dir"), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "app.log"), []byte("LOG_NEEDLE\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "secret_dir", "note.txt"), []byte("LOG_NEEDLE\n"), 0o644); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(dir, "keep.txt"), []byte("LOG_NEEDLE\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	env := ToolEnv{WorkspacePath: ws}

	// Inside workspace: workspace .gitignore applies.
	gIn := execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"LOG_NEEDLE","literal":true}`))
	if gIn.IsError || !strings.Contains(gIn.Text(), "keep.txt") || strings.Contains(gIn.Text(), "app.log") || strings.Contains(gIn.Text(), "note.txt") {
		t.Fatalf("workspace grep should apply .gitignore, got:\n%s", gIn.Text())
	}
	fIn := execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*"}`))
	if fIn.IsError || !strings.Contains(fIn.Text(), "keep.txt") || strings.Contains(fIn.Text(), "app.log") || strings.Contains(fIn.Text(), "note.txt") {
		t.Fatalf("workspace find should apply .gitignore, got:\n%s", fIn.Text())
	}

	// External directory: workspace .gitignore must NOT skip files.
	gExtArgs, _ := json.Marshal(map[string]any{"pattern": "LOG_NEEDLE", "path": ext, "literal": true})
	gExt := execGrepTool(context.Background(), env, gExtArgs)
	if gExt.IsError || !strings.Contains(gExt.Text(), "app.log") || !strings.Contains(gExt.Text(), "note.txt") || !strings.Contains(gExt.Text(), "keep.txt") {
		t.Fatalf("external grep must not apply workspace .gitignore, got:\n%s", gExt.Text())
	}
	fExtArgs, _ := json.Marshal(map[string]any{"pattern": "*", "path": ext})
	fExt := execFindTool(context.Background(), env, fExtArgs)
	if fExt.IsError || !strings.Contains(fExt.Text(), "app.log") || !strings.Contains(fExt.Text(), "note.txt") || !strings.Contains(fExt.Text(), "keep.txt") {
		t.Fatalf("external find must not apply workspace .gitignore, got:\n%s", fExt.Text())
	}
}

func TestFindDoublestarGlobsAndTypeFilter(t *testing.T) {
	ws := t.TempDir()
	files := []string{
		"main.go",
		"pkg/util.go",
		"pkg/sub/deep.go",
		"src/test_root.ts",
		"src/a/b/test_nested.ts",
		"src/a/b/impl.ts",
		"other/src/test_other.ts",
		"apps/Morph.app/Contents/Info.plist",
		"apps/Helper.app/Contents/Info.plist",
	}
	for _, rel := range files {
		full := filepath.Join(ws, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte("ok\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	env := ToolEnv{WorkspacePath: ws}

	// **/*.go matches root and nested .go files.
	out := execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"**/*.go"}`))
	if out.IsError {
		t.Fatalf("find **/*.go failed: %s", out.Text())
	}
	for _, want := range []string{"main.go", "pkg/util.go", "pkg/sub/deep.go"} {
		if !strings.Contains(out.Text(), want) {
			t.Fatalf("find **/*.go missing %q:\n%s", want, out.Text())
		}
	}
	if strings.Contains(out.Text(), "impl.ts") {
		t.Fatalf("find **/*.go should not match .ts:\n%s", out.Text())
	}

	// src/**/test_*.ts matches zero or more directories under src/ only.
	out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"src/**/test_*.ts"}`))
	if out.IsError {
		t.Fatalf("find src/**/test_*.ts failed: %s", out.Text())
	}
	for _, want := range []string{"src/test_root.ts", "src/a/b/test_nested.ts"} {
		if !strings.Contains(out.Text(), want) {
			t.Fatalf("missing %q:\n%s", want, out.Text())
		}
	}
	for _, ban := range []string{"src/a/b/impl.ts", "other/src/test_other.ts"} {
		if strings.Contains(out.Text(), ban) {
			t.Fatalf("unexpected %q:\n%s", ban, out.Text())
		}
	}

	// Single * in pkg/*.go must not cross directory boundary.
	out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"pkg/*.go"}`))
	if out.IsError || !strings.Contains(out.Text(), "pkg/util.go") || strings.Contains(out.Text(), "pkg/sub/deep.go") {
		t.Fatalf("pkg/*.go should only match direct children:\n%s", out.Text())
	}

	// Default type="file" does not return .app bundle directories.
	out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*.app"}`))
	if out.IsError || !strings.Contains(out.Text(), "No files matching") {
		t.Fatalf("default find should skip dirs, got:\n%s", out.Text())
	}

	// type="dir" finds .app bundles (directories) and excludes regular files and root '.'.
	out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*.app","type":"dir"}`))
	if out.IsError {
		t.Fatalf("find type=dir failed: %s", out.Text())
	}
	for _, want := range []string{"apps/Morph.app", "apps/Helper.app"} {
		if !strings.Contains(out.Text(), want) {
			t.Fatalf("find type=dir missing %q:\n%s", want, out.Text())
		}
	}
	if strings.Contains(out.Text(), "Info.plist") {
		t.Fatalf("find type=dir must not include files:\n%s", out.Text())
	}

	// type="any" returns both directories and files matching pattern.
	out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*","path":"pkg","type":"any"}`))
	if out.IsError {
		t.Fatalf("find type=any failed: %s", out.Text())
	}
	for _, want := range []string{"pkg/sub", "pkg/util.go", "pkg/sub/deep.go"} {
		if !strings.Contains(out.Text(), want) {
			t.Fatalf("find type=any missing %q:\n%s", want, out.Text())
		}
	}

	// Invalid type returns an error.
	bad := execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*","type":"symlink"}`))
	if !bad.IsError {
		t.Fatalf("expected error for invalid type, got %q", bad.Text())
	}
}

func TestGrepExcludeGlobContextLinesAndFilesOnly(t *testing.T) {
	ws := t.TempDir()
	mustWrite := func(rel, content string) {
		t.Helper()
		full := filepath.Join(ws, filepath.FromSlash(rel))
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	mustWrite("src/app.go", strings.Join([]string{
		"line1",
		"line2 beforeA",
		"line3 HIT_ONE",
		"line4 middle",
		"line5 HIT_TWO",
		"line6 afterB",
		"line7 filler",
		"line8 filler",
		"line9 filler",
		"line10 beforeC",
		"line11 HIT_THREE",
		"line12 afterC",
	}, "\n")+"\n")
	mustWrite("src/app_test.go", "package src\n// HIT_ONE in test\n")
	mustWrite("web/bundle.min.js", "var x = 'HIT_ONE';\n")
	mustWrite("generated/out.go", "package generated\n// HIT_ONE\n")

	env := ToolEnv{WorkspacePath: ws}

	// exclude_glob skips *_test.go.
	out := execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"HIT_ONE","exclude_glob":"*_test.go","literal":true}`))
	if out.IsError {
		t.Fatalf("grep exclude_glob failed: %s", out.Text())
	}
	if !strings.Contains(out.Text(), "src/app.go") || strings.Contains(out.Text(), "src/app_test.go") {
		t.Fatalf("exclude_glob *_test.go did not filter properly:\n%s", out.Text())
	}

	// exclude_glob skips path glob generated/**.
	out = execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"HIT_ONE","exclude_glob":"generated/**","literal":true}`))
	if out.IsError || strings.Contains(out.Text(), "generated/out.go") || !strings.Contains(out.Text(), "src/app.go") {
		t.Fatalf("exclude_glob generated/** failed:\n%s", out.Text())
	}

	// files_only returns unique file paths sorted, without line contents.
	out = execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"HIT_","exclude_glob":"*.min.js","files_only":true,"literal":true}`))
	if out.IsError {
		t.Fatalf("grep files_only failed: %s", out.Text())
	}
	lines := strings.Split(strings.TrimSpace(out.Text()), "\n")
	wantFiles := []string{"generated/out.go", "src/app.go", "src/app_test.go"}
	if len(lines) != len(wantFiles) {
		t.Fatalf("files_only want %v, got %v", wantFiles, lines)
	}
	for i := range wantFiles {
		if lines[i] != wantFiles[i] {
			t.Fatalf("files_only[%d] want %q, got %q", i, wantFiles[i], lines[i])
		}
	}

	// context_lines=1 merges overlapping hunks (lines 3 and 5 overlap at line 4) and separates disjoint hunk (line 11) with '--'.
	out = execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"HIT_","path":"src/app.go","context_lines":1,"literal":true}`))
	if out.IsError {
		t.Fatalf("grep context_lines failed: %s", out.Text())
	}
	text := out.Text()
	for _, want := range []string{
		"src/app.go:2:", "- line2 beforeA",
		"src/app.go:3:", "| line3 HIT_ONE",
		"src/app.go:4:", "- line4 middle",
		"src/app.go:5:", "| line5 HIT_TWO",
		"src/app.go:6:", "- line6 afterB",
		"\n--\n",
		"src/app.go:10:", "- line10 beforeC",
		"src/app.go:11:", "| line11 HIT_THREE",
		"src/app.go:12:", "- line12 afterC",
	} {
		if !strings.Contains(text, want) {
			t.Fatalf("context_lines output missing %q:\n%s", want, text)
		}
	}
	// Line 4 must appear exactly once (overlapping context merged, not duplicated).
	if strings.Count(text, "src/app.go:4:") != 1 {
		t.Fatalf("overlapping context line 4 duplicated:\n%s", text)
	}
	if strings.Contains(text, "line7 filler") || strings.Contains(text, "line8 filler") {
		t.Fatalf("non-context filler lines should not appear:\n%s", text)
	}

	// context_lines > 10 is clamped safely without error.
	clamped := execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"HIT_ONE","path":"src/app.go","context_lines":50,"literal":true}`))
	if clamped.IsError || !strings.Contains(clamped.Text(), "line3 HIT_ONE") {
		t.Fatalf("clamped context_lines failed: err=%v out=%s", clamped.IsError, clamped.Text())
	}
}

func TestSearchENOENTProvidesParentSiblingHints(t *testing.T) {
	ws := t.TempDir()
	parent := filepath.Join(ws, "pkg")
	if err := os.MkdirAll(filepath.Join(parent, "alpha_dir"), 0o755); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 18; i++ {
		name := fmt.Sprintf("item_%02d.go", i)
		if err := os.WriteFile(filepath.Join(parent, name), []byte("package pkg\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	emptyDir := filepath.Join(ws, "empty_parent")
	if err := os.MkdirAll(emptyDir, 0o755); err != nil {
		t.Fatal(err)
	}

	env := ToolEnv{WorkspacePath: ws}

	for _, tool := range []string{"grep", "find"} {
		var out ToolOutput
		if tool == "grep" {
			out = execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"x","path":"pkg/typo_dir"}`))
		} else {
			out = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*.go","path":"pkg/typo_dir"}`))
		}
		if !out.IsError {
			t.Fatalf("%s ENOENT must return error", tool)
		}
		txt := out.Text()
		if !strings.Contains(txt, "Siblings in") || !strings.Contains(txt, "alpha_dir/") || !strings.Contains(txt, "item_00.go") {
			t.Fatalf("%s ENOENT missing sibling hints:\n%s", tool, txt)
		}
		// 19 total entries -> capped at 15 with (+4 more).
		if !strings.Contains(txt, "(+4 more)") {
			t.Fatalf("%s ENOENT should cap at 15 siblings and show (+4 more):\n%s", tool, txt)
		}
		if strings.Contains(txt, "item_17.go") {
			t.Fatalf("%s ENOENT should not list entries past cap 15:\n%s", tool, txt)
		}

		// Empty parent directory gives a clear hint.
		var emptyOut ToolOutput
		if tool == "grep" {
			emptyOut = execGrepTool(context.Background(), env, json.RawMessage(`{"pattern":"x","path":"empty_parent/missing"}`))
		} else {
			emptyOut = execFindTool(context.Background(), env, json.RawMessage(`{"pattern":"*","path":"empty_parent/missing"}`))
		}
		if !emptyOut.IsError || !strings.Contains(emptyOut.Text(), "is empty") {
			t.Fatalf("%s ENOENT in empty parent should note emptiness:\n%s", tool, emptyOut.Text())
		}
	}
}
