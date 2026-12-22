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

func TestWave3EditCompactLLMOutputAndCappedMultiHunkDiffPreview(t *testing.T) {
	ws := t.TempDir()
	var sb strings.Builder
	for i := 1; i <= 200; i++ {
		fmt.Fprintf(&sb, "line_%03d := %d\n", i, i)
	}
	filePath := filepath.Join(ws, "big.go")
	if err := os.WriteFile(filePath, []byte(sb.String()), 0o644); err != nil {
		t.Fatal(err)
	}

	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, editFn, _ := reg.Get("edit")
	env := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	if out := readFn(context.Background(), env, json.RawMessage(`{"path":"big.go"}`)); out.IsError {
		t.Fatalf("read failed: %s", out.Text())
	}

	lines, _ := splitFileLines(sb.String())
	// Edit two lines far apart: line 5 and line 195.
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "big.go",
		"edits": []HashlineEdit{
			{Op: "replace", Start: anchor(lines, 5), Content: "line_005 := 500"},
			{Op: "replace", Start: anchor(lines, 195), Content: "line_195 := 19500"},
		},
	}))
	if out.IsError {
		t.Fatalf("edit failed: %s", out.Text())
	}

	llmText := out.Text()
	if len(llmText) > 2048 {
		t.Fatalf("expected compact LLM edit output <= 2048 bytes, got %d:\n%s", len(llmText), llmText)
	}
	if !strings.HasPrefix(llmText, "Edited big.go (+2/-2 lines)") {
		t.Fatalf("expected compact summary header, got:\n%s", llmText)
	}
	wantAnchor5 := fmt.Sprintf("5:%s| line_005 := 500", LineHash("line_005 := 500"))
	wantAnchor195 := fmt.Sprintf("195:%s| line_195 := 19500", LineHash("line_195 := 19500"))
	if !strings.Contains(llmText, wantAnchor5) || !strings.Contains(llmText, wantAnchor195) {
		t.Fatalf("expected refreshed hashline anchors in LLM edit text, got:\n%s", llmText)
	}

	// Follow-up edit using refreshed anchor directly without re-reading.
	out2 := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "big.go",
		"edits": []HashlineEdit{
			{Op: "replace", Start: fmt.Sprintf("5:%s", LineHash("line_005 := 500")), Content: "line_005 := 501"},
		},
	}))
	if out2.IsError {
		t.Fatalf("follow-up edit using refreshed anchor failed: %s", out2.Text())
	}

	// UI DiffPreview should emit 2 separate hunks and omit untouched middle lines (e.g. line_100).
	if hunkCount := strings.Count(out.DiffPreview, "@@ "); hunkCount != 2 {
		t.Fatalf("expected 2 separate hunks in DiffPreview for scattered edits, got %d:\n%s", hunkCount, out.DiffPreview)
	}
	if strings.Contains(out.DiffPreview, "line_100") {
		t.Fatalf("multi-hunk DiffPreview must not emit untouched middle line_100:\n%s", out.DiffPreview)
	}
	if !strings.Contains(out.DiffPreview, "+line_005 := 500") || !strings.Contains(out.DiffPreview, "+line_195 := 19500") {
		t.Fatalf("DiffPreview missing edited lines:\n%s", out.DiffPreview)
	}

	// Large edit with 150 long lines (>500B each): LLM text <= 2KB and DiffPreview capped <= 6KB with per-line <= 300B.
	var hugeBefore, hugeAfter strings.Builder
	for i := 1; i <= 150; i++ {
		fmt.Fprintf(&hugeBefore, "old_%03d_%s\n", i, strings.Repeat("a", 500))
		fmt.Fprintf(&hugeAfter, "new_%03d_%s\n", i, strings.Repeat("b", 500))
	}
	hugePath := filepath.Join(ws, "huge.txt")
	if err := os.WriteFile(hugePath, []byte(hugeBefore.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	outHuge := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path":     "huge.txt",
		"old_text": hugeBefore.String(),
		"new_text": hugeAfter.String(),
	}))
	if outHuge.IsError {
		t.Fatalf("huge edit failed: %s", outHuge.Text())
	}
	if len(outHuge.Text()) > 2048 {
		t.Fatalf("huge edit LLM text exceeded 2KB: %d bytes", len(outHuge.Text()))
	}
	if !strings.Contains(outHuge.Text(), "Edited huge.txt (+150/-150 lines)") {
		t.Fatalf("expected huge edit summary counts, got:\n%s", outHuge.Text())
	}
	if len(outHuge.DiffPreview) > 6*1024 {
		t.Fatalf("huge edit DiffPreview exceeded 6KB cap: %d bytes", len(outHuge.DiffPreview))
	}
	if !strings.Contains(outHuge.DiffPreview, "diff preview truncated") {
		t.Fatalf("expected truncation notice in huge DiffPreview:\n%s", outHuge.DiffPreview)
	}
	for _, dl := range strings.Split(outHuge.DiffPreview, "\n") {
		if (strings.HasPrefix(dl, "+") || strings.HasPrefix(dl, "-") || strings.HasPrefix(dl, " ")) &&
			!strings.HasPrefix(dl, "--- ") && !strings.HasPrefix(dl, "+++ ") {
			if len(dl) > unifiedDiffMaxLineBytes+4 {
				t.Fatalf("diff preview line exceeded per-line cap (%d > %d): %q", len(dl), unifiedDiffMaxLineBytes+4, dl)
			}
		}
	}
}

func TestWave3EditArraySupportsOldTextNewTextAndMixed(t *testing.T) {
	ws := t.TempDir()
	orig := "package demo\n\nconst (\n\talpha = \"old_a\"\n\tbeta  = \"old_b\"\n\trep1  = \"dup\"\n\trep2  = \"dup\"\n)\n"
	p := filepath.Join(ws, "demo.go")
	if err := os.WriteFile(p, []byte(orig), 0o644); err != nil {
		t.Fatal(err)
	}

	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, editFn, _ := reg.Get("edit")
	env := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	_ = readFn(context.Background(), env, json.RawMessage(`{"path":"demo.go"}`))

	// 1. Batch old_text/new_text inside edits array (including model quirk op="replace" + per-item replace_all).
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "demo.go",
		"edits": []map[string]any{
			{"old_text": `alpha = "old_a"`, "new_text": `alpha = "new_a"`},
			{"op": "replace", "old_text": `beta  = "old_b"`, "new_text": `beta  = "new_b"`},
			{"old_text": `"dup"`, "new_text": `"dedup"`, "replace_all": true},
		},
	}))
	if out.IsError {
		t.Fatalf("batch old_text edits failed: %s", out.Text())
	}
	gotBytes, _ := os.ReadFile(p)
	got := string(gotBytes)
	for _, want := range []string{`alpha = "new_a"`, `beta  = "new_b"`, `rep1  = "dedup"`, `rep2  = "dedup"`} {
		if !strings.Contains(got, want) {
			t.Fatalf("expected %q in edited file, got:\n%s", want, got)
		}
	}

	// 2. Mixed hashline + old_text in one edits array.
	lines, _ := splitFileLines(got)
	outMix := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "demo.go",
		"edits": []map[string]any{
			{"op": "replace", "start": anchor(lines, 1), "content": "package demo2"},
			{"old_text": `alpha = "new_a"`, "new_text": `alpha = "mixed_a"`},
		},
	}))
	if outMix.IsError {
		t.Fatalf("mixed hashline + old_text edit failed: %s", outMix.Text())
	}
	gotBytes, _ = os.ReadFile(p)
	got = string(gotBytes)
	if !strings.Contains(got, "package demo2") || !strings.Contains(got, `alpha = "mixed_a"`) {
		t.Fatalf("mixed edit result unexpected:\n%s", got)
	}

	// 3. Atomicity: if second item fails, first item must NOT be persisted to disk.
	beforeFail := got
	outFail := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "demo.go",
		"edits": []map[string]any{
			{"old_text": `alpha = "mixed_a"`, "new_text": `alpha = "should_rollback"`},
			{"old_text": `does_not_exist`, "new_text": `boom`},
		},
	}))
	if !outFail.IsError {
		t.Fatalf("expected failure for missing old_text in batch")
	}
	afterFail, _ := os.ReadFile(p)
	if string(afterFail) != beforeFail {
		t.Fatalf("failed batch edit mutated disk:\n%s", afterFail)
	}

	// 4. Reject mixing start anchor and old_text in the same entry.
	outConflict := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path": "demo.go",
		"edits": []map[string]any{
			{"op": "replace", "start": "1:abcd", "old_text": "package demo2", "new_text": "package demo3"},
		},
	}))
	if !outConflict.IsError || !strings.Contains(outConflict.Text(), "cannot mix") {
		t.Fatalf("expected conflict error when mixing start and old_text, got: %+v", outConflict)
	}
}

func TestWave3HashlineProximityAndBatchDeltaSharing(t *testing.T) {
	t.Run("proximity_recovers_unique_within_5_lines_despite_distant_duplicate", func(t *testing.T) {
		var lines []string
		for i := 1; i <= 50; i++ {
			lines = append(lines, fmt.Sprintf("stmt_%02d()", i))
		}
		// Identical line at line 12 and line 45 (far away, outside ±5).
		lines[11] = "\treturn nil"
		lines[44] = "\treturn nil"
		src := strings.Join(lines, "\n") + "\n"
		h := LineHash("\treturn nil")

		// Off by +2 (anchor says line 10, actual is line 12; line 45 is +35 away).
		out, notes, err := applyHashlineEdits(src, []HashlineEdit{
			{Op: "replace", Start: fmt.Sprintf("10:%s| return nil", h), Content: "\treturn errClose"},
		})
		if err != nil {
			t.Fatalf("expected ±5 proximity recovery, got error: %v", err)
		}
		outLines, _ := splitFileLines(out)
		if outLines[11] != "\treturn errClose" || outLines[44] != "\treturn nil" {
			t.Fatalf("edited wrong line: line12=%q line45=%q", outLines[11], outLines[44])
		}
		if len(notes) == 0 || !strings.Contains(notes[0], "proximity") {
			t.Fatalf("expected proximity note, got %v", notes)
		}

		// Off by -3 (anchor says line 15, actual is line 12).
		outNeg, _, err := applyHashlineEdits(src, []HashlineEdit{
			{Op: "replace", Start: fmt.Sprintf("15:%s", h), Content: "\treturn errNeg"},
		})
		if err != nil {
			t.Fatalf("expected negative ±5 proximity recovery, got error: %v", err)
		}
		outNegLines, _ := splitFileLines(outNeg)
		if outNegLines[11] != "\treturn errNeg" || outNegLines[44] != "\treturn nil" {
			t.Fatalf("edited wrong line on negative offset: line12=%q line45=%q", outNegLines[11], outNegLines[44])
		}
	})

	t.Run("proximity_refuses_two_matches_within_5_lines", func(t *testing.T) {
		var lines []string
		for i := 1; i <= 25; i++ {
			lines = append(lines, fmt.Sprintf("stmt_%02d()", i))
		}
		lines[10] = "\treturn nil" // line 11 (-1 from 12)
		lines[13] = "\treturn nil" // line 14 (+2 from 12)
		src := strings.Join(lines, "\n") + "\n"
		h := LineHash("\treturn nil")

		_, _, err := applyHashlineEdits(src, []HashlineEdit{
			{Op: "replace", Start: fmt.Sprintf("12:%s", h), Content: "\treturn err"},
		})
		if err == nil || !strings.Contains(err.Error(), "hash mismatch") {
			t.Fatalf("expected hash mismatch when two candidates lie within ±5, got %v", err)
		}
	})

	t.Run("batch_delta_sharing_disambiguates_repeated_anchor_even_before_unique_anchor", func(t *testing.T) {
		var origLines []string
		for i := 1; i <= 40; i++ {
			origLines = append(origLines, fmt.Sprintf("line_%02d()", i))
		}
		origLines[15] = "func UniqueAnchor() {" // orig line 16
		origLines[19] = "\treturn nil"          // orig line 20
		origLines[35] = "\treturn nil"          // orig line 36

		// Insert 12 lines at the top AND place a decoy "\treturn nil" right at line 19 (within ±5 of orig line 20!).
		prefix := make([]string, 12)
		for i := range prefix {
			prefix[i] = fmt.Sprintf("// header %d", i+1)
		}
		shiftedLines := append(prefix, origLines...)
		shiftedLines[18] = "\treturn nil" // decoy at line 19 (d=-1 from 20)
		// Now: UniqueAnchor is at line 28 (orig 16, d=+12), real target "\treturn nil" is at line 32 (orig 20, d=+12).
		shifted := strings.Join(shiftedLines, "\n") + "\n"

		// Put the ambiguous edit FIRST and the unique edit SECOND to verify multi-pass batch delta sharing.
		out, notes, err := applyHashlineEdits(shifted, []HashlineEdit{
			{Op: "replace", Start: anchor(origLines, 20), Content: "\treturn targetValue"},
			{Op: "replace", Start: anchor(origLines, 16), Content: "func UniqueAnchorRenamed() {"},
		})
		if err != nil {
			t.Fatalf("expected batch delta sharing to resolve ambiguous anchor, got %v", err)
		}
		outLines, _ := splitFileLines(out)
		if outLines[27] != "func UniqueAnchorRenamed() {" {
			t.Fatalf("expected line 28 updated, got %q", outLines[27])
		}
		if outLines[31] != "\treturn targetValue" {
			t.Fatalf("expected batch-shifted line 32 updated, got line19=%q line32=%q", outLines[18], outLines[31])
		}
		if outLines[18] != "\treturn nil" {
			t.Fatalf("decoy line 19 must not have been touched, got %q", outLines[18])
		}
		joinedNotes := strings.Join(notes, "\n")
		if !strings.Contains(joinedNotes, "batch shift +12") {
			t.Fatalf("expected batch shift note, got %v", notes)
		}
	})
}

func TestWave3ReadMaxBytesCapAndENOENTHints(t *testing.T) {
	ws := t.TempDir()
	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, lsFn, _ := reg.Get("ls")
	env := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}

	// 1. maxReadBytes lowered to 48KB.
	if maxReadBytes != 48*1024 {
		t.Fatalf("expected maxReadBytes == 48KB (49152), got %d", maxReadBytes)
	}
	var big strings.Builder
	for i := 1; i <= 1000; i++ {
		fmt.Fprintf(&big, "row_%04d_%s\n", i, strings.Repeat("x", 64))
	}
	if err := os.WriteFile(filepath.Join(ws, "large.txt"), []byte(big.String()), 0o644); err != nil {
		t.Fatal(err)
	}
	rOut := readFn(context.Background(), env, json.RawMessage(`{"path":"large.txt","limit":2000}`))
	if rOut.IsError {
		t.Fatalf("read large.txt failed: %s", rOut.Text())
	}
	if len(rOut.Text()) > maxReadBytes+256 {
		t.Fatalf("expected read output capped near 48KB, got %d bytes", len(rOut.Text()))
	}
	if !strings.Contains(rOut.Text(), fmt.Sprintf("truncated at %d bytes; use offset=", maxReadBytes)) {
		t.Fatalf("expected 48KB truncation marker, got tail: %q", rOut.Text()[max(0, len(rOut.Text())-200):])
	}
	if strings.Contains(rOut.Text(), "call read with offset=") {
		t.Fatalf("truncated read should not emit a second contradictory offset hint")
	}

	// 2. ENOENT hint for read & ls: parent directory with 20 entries (>15 cap).
	pkgDir := filepath.Join(ws, "pkg")
	if err := os.MkdirAll(filepath.Join(pkgDir, "alpha_dir"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(pkgDir, "beta_dir"), 0o755); err != nil {
		t.Fatal(err)
	}
	for i := 1; i <= 18; i++ {
		name := fmt.Sprintf("file_%02d.go", i)
		if err := os.WriteFile(filepath.Join(pkgDir, name), []byte("package pkg\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	missingRead := readFn(context.Background(), env, json.RawMessage(`{"path":"pkg/typo.go"}`))
	if !missingRead.IsError {
		t.Fatalf("expected error on missing file")
	}
	mrText := missingRead.Text()
	if !strings.Contains(mrText, "Entries in pkg:") || !strings.Contains(mrText, "alpha_dir/") || !strings.Contains(mrText, "beta_dir/") || !strings.Contains(mrText, "(+5 more)") {
		t.Fatalf("expected parent dir sibling hint capped at 15 with trailing '/', got:\n%s", mrText)
	}

	// Missing parent directory walks up to nearest existing ancestor.
	missingDeep := readFn(context.Background(), env, json.RawMessage(`{"path":"pkg/alpha_dr/main.go"}`))
	if !missingDeep.IsError || !strings.Contains(missingDeep.Text(), "alpha_dir/") {
		t.Fatalf("expected ancestor dir hint for typo'd parent dir, got:\n%s", missingDeep.Text())
	}

	// ls ENOENT hint.
	missingLS := lsFn(context.Background(), env, json.RawMessage(`{"path":"pkg/nonexistent_subdir"}`))
	if !missingLS.IsError {
		t.Fatalf("expected error on missing ls dir")
	}
	if !strings.Contains(missingLS.Text(), "Entries in pkg:") || !strings.Contains(missingLS.Text(), "alpha_dir/") || !strings.Contains(missingLS.Text(), "(+5 more)") {
		t.Fatalf("expected ls ENOENT sibling hint, got:\n%s", missingLS.Text())
	}
}

func TestWave3WorktreeAgentsNoDuplicateAndSessionPersistence(t *testing.T) {
	ws := t.TempDir()
	// Use a >8KB root AGENTS.md to verify truncation-safe SHA-256 pre-seeding too!
	rootAgents := "# Root AGENTS\n" + strings.Repeat("- Follow root engineering rules carefully.\n", 250)
	rootClaude := "@AGENTS.md\n"
	mustWriteTestFile(t, filepath.Join(ws, "AGENTS.md"), rootAgents)
	mustWriteTestFile(t, filepath.Join(ws, "CLAUDE.md"), rootClaude)

	// Worktree contains identical copies of root AGENTS.md and CLAUDE.md, plus a genuinely distinct subdir AGENTS.md.
	wtRoot := filepath.Join(ws, ".worktrees", "feat-wave3")
	mustWriteTestFile(t, filepath.Join(wtRoot, "AGENTS.md"), rootAgents)
	mustWriteTestFile(t, filepath.Join(wtRoot, "CLAUDE.md"), rootClaude)
	subAgentsPath := filepath.Join(wtRoot, "server", "AGENTS.md")
	mustWriteTestFile(t, subAgentsPath, "# Server Subdir Rules\n- Run vitest before merging.")
	mustWriteTestFile(t, filepath.Join(wtRoot, "server", "a.ts"), "export const a = 1;\n")
	mustWriteTestFile(t, filepath.Join(wtRoot, "server", "b.ts"), "export const b = 2;\n")

	store := NewSessionStore(t.TempDir())
	sess := &Session{ID: "sess-wt-1", ThreadID: "thread-wt-1"}
	reg := NewDefaultRegistry(false)
	env := ToolEnv{WorkspacePath: ws, FileTracker: sess.EnsureFileTracker()}

	// 1. Reading inside worktree must NOT re-inject root AGENTS.md / CLAUDE.md,
	//    but MUST deliver the distinct nested server/AGENTS.md once.
	out1 := execToolForTest(t, reg, env, "read", `{"path":".worktrees/feat-wave3/server/a.ts"}`)
	if out1.IsError {
		t.Fatalf("read failed: %s", out1.Text())
	}
	if strings.Contains(out1.Text(), "# Root AGENTS") || strings.Contains(out1.Text(), "@AGENTS.md") {
		t.Fatalf("identical worktree root AGENTS.md/CLAUDE.md must NOT be duplicated, got:\n%s", out1.Text())
	}
	if !strings.Contains(out1.Text(), "# Server Subdir Rules") {
		t.Fatalf("distinct nested server/AGENTS.md should be delivered, got:\n%s", out1.Text())
	}

	// 2. Direct JSON marshaling and SessionStore Save/Load persist deliveredInstructionHashes.
	rawJSON, err := json.Marshal(sess)
	if err != nil {
		t.Fatalf("json.Marshal(sess) failed: %v", err)
	}
	if !strings.Contains(string(rawJSON), `"deliveredInstructionHashes"`) {
		t.Fatalf("expected deliveredInstructionHashes in marshaled Session JSON, got: %s", rawJSON)
	}

	if err := store.Save(sess); err != nil {
		t.Fatalf("store.Save failed: %v", err)
	}
	reloaded, err := store.Load(sess.ID)
	if err != nil {
		t.Fatalf("store.Load failed: %v", err)
	}
	if len(reloaded.DeliveredInstructionHashes) == 0 {
		t.Fatalf("expected reloaded session to restore DeliveredInstructionHashes")
	}

	// 3. After reload, reading another file in the same worktree subdir must NOT re-inject server/AGENTS.md.
	envReloaded := ToolEnv{WorkspacePath: ws, FileTracker: reloaded.EnsureFileTracker()}
	out2 := execToolForTest(t, reg, envReloaded, "read", `{"path":".worktrees/feat-wave3/server/b.ts"}`)
	if out2.IsError {
		t.Fatalf("reloaded read failed: %s", out2.Text())
	}
	if strings.Contains(out2.Text(), "<workspace_instructions") {
		t.Fatalf("persisted delivered instruction must NOT re-inject after session reload, got:\n%s", out2.Text())
	}

	// 4. Forked/cloned session also inherits delivered instruction hashes.
	cloned := sess.Clone("sess-wt-clone", "thread-wt-clone")
	envClone := ToolEnv{WorkspacePath: ws, FileTracker: cloned.EnsureFileTracker()}
	outClone := execToolForTest(t, reg, envClone, "read", `{"path":".worktrees/feat-wave3/server/b.ts"}`)
	if strings.Contains(outClone.Text(), "<workspace_instructions") {
		t.Fatalf("cloned session should preserve delivered instruction hashes, got:\n%s", outClone.Text())
	}

	// 5. If server/AGENTS.md changes on disk, reloaded session delivers the updated content.
	mustWriteTestFile(t, subAgentsPath, "# Server Subdir Rules v2\n- Run typecheck too.")
	out3 := execToolForTest(t, reg, envReloaded, "read", `{"path":".worktrees/feat-wave3/server/b.ts"}`)
	if !strings.Contains(out3.Text(), "# Server Subdir Rules v2") {
		t.Fatalf("expected modified nested AGENTS.md to deliver after reload, got:\n%s", out3.Text())
	}
}

func TestWave3MicroCompactReadOnlyVsMutatingAndPluginSearchStub(t *testing.T) {
	bulky := "Header line\n" + strings.Repeat("payload content line\n", 150)

	readOnlyTools := []string{
		"read",
		"grep",
		"find",
		"ls",
		"web_search",
		"web_fetch",
		"read_thread",
		"list_threads",
		"space_read",
		"space_search",
		"memory_read",
		"memory_search",
		"morph_plugin_search",
		"mcp__morph-plugins__gmail_search",
		"mcp__morph-plugins__gmail_read_thread",
		"mcp__morph-plugins__team_read_messages",
		"mcp__morph-plugins__team_search",
	}
	mutatingTools := []string{
		"edit",
		"write",
		"delete_file",
		"bash",
		"bash_kill",
		"morph_plugin_call",
		"mcp__morph-plugins__morph_plugin_call",
		"slack_post_message",
		"mcp__morph-plugins__team_post_message",
		"gmail_send_draft",
		"space_create",
		"linear_update_issue",
		"github_delete_branch",
		"subagent",
	}

	var msgs []Message
	msgs = append(msgs, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "run tools"}}})
	callIdx := 0
	for _, name := range append(append([]string(nil), readOnlyTools...), mutatingTools...) {
		callIdx++
		id := fmt.Sprintf("c-%d", callIdx)
		msgs = append(msgs,
			Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: id, Name: name}}},
			Message{Role: RoleToolResult, ToolCallID: id, ToolName: name, Content: []ContentBlock{{Type: BlockText, Text: bulky}}},
		)
	}
	// Also test image stubs on mutating vs read-only tools.
	imgData := strings.Repeat("I", 8000)
	msgs = append(msgs,
		Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "img-ro", Name: "read"}}},
		Message{Role: RoleToolResult, ToolCallID: "img-ro", ToolName: "read", Content: []ContentBlock{{Type: BlockImage, MimeType: "image/png", Data: imgData}}},
		Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "img-mut", Name: "bash"}}},
		Message{Role: RoleToolResult, ToolCallID: "img-mut", ToolName: "bash", Content: []ContentBlock{{Type: BlockImage, MimeType: "image/png", Data: imgData}}},
	)
	// Recent tail preserved by keepRecent=2.
	msgs = append(msgs,
		Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "latest"}}},
		Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "done"}}},
	)

	pruned, count, _ := MicroCompactMessages(msgs, 2, 1024)
	if count < len(readOnlyTools)+len(mutatingTools)+2 {
		t.Fatalf("expected all old tool results pruned, got count=%d", count)
	}

	byID := make(map[string]string)
	for _, m := range pruned {
		if m.Role == RoleToolResult {
			byID[m.ToolCallID] = m.TextContent()
		}
	}

	for i, name := range readOnlyTools {
		txt := byID[fmt.Sprintf("c-%d", i+1)]
		want := fmt.Sprintf("re-run %s if full content is needed", name)
		if !strings.Contains(txt, want) || strings.Contains(txt, "DO NOT re-run") {
			t.Fatalf("read-only tool %s stub mismatch: %q", name, txt)
		}
	}
	for i, name := range mutatingTools {
		txt := byID[fmt.Sprintf("c-%d", len(readOnlyTools)+i+1)]
		want := fmt.Sprintf("DO NOT re-run %s; inspect current state via read/git diff if needed", name)
		if !strings.Contains(txt, want) {
			t.Fatalf("mutating tool %s stub mismatch: %q", name, txt)
		}
	}
	if !strings.Contains(byID["img-ro"], "re-run read if needed") || strings.Contains(byID["img-ro"], "DO NOT re-run") {
		t.Fatalf("read-only image stub mismatch: %q", byID["img-ro"])
	}
	if !strings.Contains(byID["img-mut"], "DO NOT re-run bash; inspect current state via read/git diff if needed") {
		t.Fatalf("mutating image stub mismatch: %q", byID["img-mut"])
	}

	// Special-case morph_plugin_search: preserve discovered tool names (comma-separated, up to 25 names / 300 chars).
	type pluginTool struct {
		Name        string         `json:"name"`
		Description string         `json:"description"`
		ReadOnly    bool           `json:"readOnly"`
		InputSchema map[string]any `json:"inputSchema"`
	}
	tools := make([]pluginTool, 0, 30)
	for i := 1; i <= 30; i++ {
		tools = append(tools, pluginTool{
			Name:        fmt.Sprintf("linear_tool_%02d", i),
			Description: strings.Repeat("detailed schema description ", 8),
			ReadOnly:    i%2 == 0,
			InputSchema: map[string]any{"type": "object", "properties": map[string]any{"id": map[string]any{"type": "string"}}},
		})
	}
	searchPayload, err := json.Marshal(map[string]any{
		"total_tools": 242,
		"providers":   []string{"linear", "slack"},
		"matched":     30,
		"returned":    30,
		"tools":       tools,
		"hint":        "Invoke any tool via morph_plugin_call",
	})
	if err != nil {
		t.Fatal(err)
	}

	for _, toolName := range []string{"morph_plugin_search", "mcp__morph-plugins__morph_plugin_search", "mcp__morph-plugins_af482d53__morph_plugin_search"} {
		searchMsgs := []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "find linear tools"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "ps1", Name: toolName}}},
			{Role: RoleToolResult, ToolCallID: "ps1", ToolName: toolName, Content: []ContentBlock{{Type: BlockText, Text: string(searchPayload)}}},
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}},
			{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
		}
		outSearch, cSearch, _ := MicroCompactMessages(searchMsgs, 2, 1024)
		if cSearch != 1 {
			t.Fatalf("%s: expected 1 pruned message, got %d", toolName, cSearch)
		}
		stub := outSearch[2].TextContent()
		if strings.Contains(stub, `"total_tools":242`) {
			t.Fatalf("%s: stub should preserve discovered tool names instead of raw total_tools prefix: %q", toolName, stub)
		}
		if !strings.Contains(stub, "linear_tool_01, linear_tool_02") {
			t.Fatalf("%s: stub missing discovered comma-separated tool names: %q", toolName, stub)
		}
		if !strings.Contains(stub, "(+") || !strings.Contains(stub, " more)") {
			t.Fatalf("%s: expected overflow count when 30 tools exceed cap, got: %q", toolName, stub)
		}
		if strings.Contains(stub, "linear_tool_26") {
			t.Fatalf("%s: stub should cap preserved tool names at <= 25 / 300 chars: %q", toolName, stub)
		}
		if !strings.Contains(stub, fmt.Sprintf("re-run %s if full content is needed", toolName)) {
			t.Fatalf("%s: expected read-only re-run suffix, got: %q", toolName, stub)
		}
		// Idempotent on second pass.
		_, cSearch2, _ := MicroCompactMessages(outSearch, 2, 1024)
		if cSearch2 != 0 {
			t.Fatalf("%s: expected idempotent second pass, got count=%d", toolName, cSearch2)
		}
	}

	// Also verify compacted bulleted morph_plugin_search format preserves discovered tool names.
	var bulleted strings.Builder
	bulleted.WriteString("morph_plugin_search: total_tools=242 matched=30 returned=30 (providers: linear=30)")
	for i := 1; i <= 30; i++ {
		fmt.Fprintf(&bulleted, "\n- linear_compact_%02d(id*, team?) — %s", i, strings.Repeat("description ", 8))
	}
	bulleted.WriteString("\nCall via morph_plugin_call with {\"name\":\"<tool_name>\",\"arguments\":{...}}.")
	bulletMsgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "search"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "psb", Name: "mcp__morph-plugins__morph_plugin_search"}}},
		{Role: RoleToolResult, ToolCallID: "psb", ToolName: "mcp__morph-plugins__morph_plugin_search", Content: []ContentBlock{{Type: BlockText, Text: bulleted.String()}}},
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "ok"}}},
	}
	outBulleted, cBulleted, _ := MicroCompactMessages(bulletMsgs, 2, 1024)
	if cBulleted != 1 {
		t.Fatalf("expected bulleted morph_plugin_search pruned, got count=%d", cBulleted)
	}
	bStub := outBulleted[2].TextContent()
	if !strings.Contains(bStub, "linear_compact_01, linear_compact_02") || !strings.Contains(bStub, "re-run mcp__morph-plugins__morph_plugin_search if full content is needed") {
		t.Fatalf("compacted bulleted morph_plugin_search stub missing tool names: %q", bStub)
	}
}
