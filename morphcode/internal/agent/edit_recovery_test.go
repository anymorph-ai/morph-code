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

func anchor(lines []string, n int) string {
	return fmt.Sprintf("%d:%s", n, LineHash(lines[n-1]))
}

// A previous edit inserted lines above; anchors read before that edit must still land on the
// same content when the shift is unambiguous.
func TestHashlineRelocatesAnchorsShiftedByEarlierEdit(t *testing.T) {
	orig := "package p\n\nfunc A() int {\n\treturn 1\n}\n\nfunc B() int {\n\treturn 2\n}\n"
	lines, _ := splitFileLines(orig)
	bReturn := anchor(lines, 8) // "\treturn 2"

	shifted := strings.Replace(orig, "package p\n", "package p\n\n// A doc.\n// More doc.\n", 1)
	out, notes, err := applyHashlineEdits(shifted, []HashlineEdit{{Op: "replace", Start: bReturn, Content: "\treturn 20"}})
	if err != nil {
		t.Fatalf("expected relocation, got %v", err)
	}
	if !strings.Contains(out, "\treturn 20\n") || !strings.Contains(out, "\treturn 1\n") {
		t.Fatalf("edit applied at wrong place:\n%s", out)
	}
	if len(notes) == 0 || !strings.Contains(notes[0], "line 11") {
		t.Fatalf("expected relocation note mentioning new line 11, got %v", notes)
	}
}

func TestHashlineRelocatesRangeUsingBothAnchors(t *testing.T) {
	orig := "a\n}\nfunc X() {\n\tx := 1\n}\n\nb\n"
	lines, _ := splitFileLines(orig)
	start := anchor(lines, 3) // func X() {
	end := anchor(lines, 5)   // }   (not unique on its own)
	shifted := "new1\nnew2\n" + orig
	out, _, err := applyHashlineEdits(shifted, []HashlineEdit{{Op: "replace", Start: start, End: end, Content: "func X() {\n\tx := 2\n}"}})
	if err != nil {
		t.Fatalf("expected range relocation, got %v", err)
	}
	if !strings.Contains(out, "\tx := 2\n") || strings.Contains(out, "\tx := 1") {
		t.Fatalf("unexpected range edit result:\n%s", out)
	}
}

func TestHashlineRefusesAmbiguousOrInconsistentRelocation(t *testing.T) {
	orig := "x\n}\ny\n}\nz\n"
	lines, _ := splitFileLines(orig)
	brace := anchor(lines, 2)
	// Shift by one line: "}" now appears at lines 3 and 5; neither is provably the original.
	_, _, err := applyHashlineEdits("top\n"+orig, []HashlineEdit{{Op: "replace", Start: brace, Content: "}}"}})
	if err == nil || !strings.Contains(err.Error(), "hash mismatch") {
		t.Fatalf("ambiguous relocation must fail with hash mismatch, got %v", err)
	}

	// Range whose start and end moved by different amounts (lines were inserted inside it).
	orig2 := "func F() {\n\ta()\n\tb()\n}\n"
	l2, _ := splitFileLines(orig2)
	inside := "// top\nfunc F() {\n\ta()\n\tinserted()\n\tb()\n}\n"
	_, _, err = applyHashlineEdits(inside, []HashlineEdit{{Op: "replace", Start: anchor(l2, 1), End: anchor(l2, 4), Content: "func F() {}"}})
	if err == nil {
		t.Fatalf("range with inconsistent shift must not be applied")
	}
}

func TestHashlineAnchorFormatsCopiedFromReadOutput(t *testing.T) {
	src := "alpha\nbeta\ngamma\n"
	lines, _ := splitFileLines(src)
	h := LineHash(lines[1])
	for _, a := range []string{"2:" + h, " 2:" + h + " ", "2:" + h + "|", "2:" + h + "| beta", strings.ToUpper("2:" + h)} {
		out, _, err := applyHashlineEdits(src, []HashlineEdit{{Op: "replace", Start: a, Content: "BETA"}})
		if err != nil || !strings.Contains(out, "BETA") {
			t.Fatalf("anchor %q: err=%v out=%q", a, err, out)
		}
	}
	// Hash-only anchor resolves when the hash is unique in the file.
	out, _, err := applyHashlineEdits(src, []HashlineEdit{{Op: "replace", Start: h + "|", Content: "BETA"}})
	if err != nil || !strings.Contains(out, "BETA") {
		t.Fatalf("hash-only anchor: err=%v out=%q", err, out)
	}
	// Hash-only anchor for a line that repeats (blank line) is rejected.
	_, _, err = applyHashlineEdits("a\n\nb\n\nc\n", []HashlineEdit{{Op: "replace", Start: LineHash("") + "|", Content: "x"}})
	if err == nil {
		t.Fatalf("ambiguous hash-only anchor must fail")
	}
}

func setupEditEnv(t *testing.T, content string) (string, ToolEnv, ToolHandler, ToolHandler) {
	t.Helper()
	ws := t.TempDir()
	if err := os.WriteFile(filepath.Join(ws, "f.go"), []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}
	reg := NewDefaultRegistry(false)
	_, readFn, _ := reg.Get("read")
	_, editFn, _ := reg.Get("edit")
	env := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	if out := readFn(context.Background(), env, json.RawMessage(`{"path":"f.go"}`)); out.IsError {
		t.Fatalf("read: %s", out.Text())
	}
	return filepath.Join(ws, "f.go"), env, readFn, editFn
}

func editArgs(t *testing.T, v any) json.RawMessage {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// The agent itself (gofmt -w, a script) or the user changed another part of the file after the
// last read. Anchors that still match the current content are safe to apply.
func TestEditAppliesValidAnchorsAfterExternalChangeElsewhere(t *testing.T) {
	orig := "package p\n\nfunc A() int {\n\treturn 1\n}\n\nfunc B() int {\n\treturn 2\n}\n"
	path, env, _, editFn := setupEditEnv(t, orig)
	lines, _ := splitFileLines(orig)

	external := strings.Replace(orig, "\treturn 1\n", "\treturn 100 // changed by formatter\n", 1)
	if err := os.WriteFile(path, []byte(external), 0o644); err != nil {
		t.Fatal(err)
	}
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path":  "f.go",
		"edits": []HashlineEdit{{Op: "replace", Start: anchor(lines, 8), Content: "\treturn 20"}},
	}))
	if out.IsError {
		t.Fatalf("expected edit to apply on current content, got %s", out.Text())
	}
	if !strings.Contains(out.Text(), "changed on disk since your last read") {
		t.Fatalf("expected a note about the external change, got %s", out.Text())
	}
	got, _ := os.ReadFile(path)
	if !strings.Contains(string(got), "return 100 // changed by formatter") || !strings.Contains(string(got), "\treturn 20\n") {
		t.Fatalf("external change must be preserved and edit applied:\n%s", got)
	}

	// old_text that matches the current content also applies.
	out = editFn(context.Background(), env, editArgs(t, map[string]any{"path": "f.go", "old_text": "return 100", "new_text": "return 101"}))
	if out.IsError {
		t.Fatalf("old_text edit should apply after tracker refresh: %s", out.Text())
	}
}

func TestEditRejectsStaleRangeWhoseInteriorChanged(t *testing.T) {
	orig := "func F() {\n\ta()\n\tb()\n\tc()\n}\n"
	path, env, _, editFn := setupEditEnv(t, orig)
	lines, _ := splitFileLines(orig)
	// Someone else changed a line inside the range the model wants to replace.
	if err := os.WriteFile(path, []byte(strings.Replace(orig, "\tb()", "\tUSER_EDIT()", 1)), 0o644); err != nil {
		t.Fatal(err)
	}
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path":  "f.go",
		"edits": []HashlineEdit{{Op: "replace", Start: anchor(lines, 1), End: anchor(lines, 5), Content: "func F() {}"}},
	}))
	if !out.IsError || !strings.Contains(out.Text(), "changed since you last read") {
		t.Fatalf("expected stale-range rejection, got %+v", out)
	}
	got, _ := os.ReadFile(path)
	if !strings.Contains(string(got), "USER_EDIT") {
		t.Fatalf("user change must not be clobbered")
	}
}

func TestEditRejectsLineOnlyAnchorsOnStaleFile(t *testing.T) {
	orig := "a\nb\nc\n"
	path, env, _, editFn := setupEditEnv(t, orig)
	if err := os.WriteFile(path, []byte("inserted\n"+orig), 0o644); err != nil {
		t.Fatal(err)
	}
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path":  "f.go",
		"edits": []HashlineEdit{{Op: "replace", Start: "2", Content: "B"}},
	}))
	if !out.IsError || !strings.Contains(out.Text(), "modified externally") {
		t.Fatalf("line-only anchors on a stale file must be rejected, got %+v", out)
	}
}

func TestEditSequentialHashlineEditsFromOneRead(t *testing.T) {
	var b strings.Builder
	b.WriteString("package p\n\n")
	for i := 0; i < 6; i++ {
		fmt.Fprintf(&b, "func F%d() int {\n\treturn %d\n}\n\n", i, i)
	}
	orig := b.String()
	_, env, _, editFn := setupEditEnv(t, orig)
	lines, _ := splitFileLines(orig)
	// Model inserts a doc comment above each function one call at a time, reusing the anchors
	// from its single read (each insertion shifts the following functions down).
	for i := 0; i < 6; i++ {
		ln := 3 + i*4
		out := editFn(context.Background(), env, editArgs(t, map[string]any{
			"path":  "f.go",
			"edits": []HashlineEdit{{Op: "insert_before", Start: anchor(lines, ln), Content: fmt.Sprintf("// F%d returns %d.", i, i)}},
		}))
		if out.IsError {
			t.Fatalf("edit %d failed: %s", i, out.Text())
		}
	}
	got, _ := os.ReadFile(filepath.Join(env.WorkspacePath, "f.go"))
	for i := 0; i < 6; i++ {
		if !strings.Contains(string(got), fmt.Sprintf("// F%d returns %d.\nfunc F%d() int {", i, i, i)) {
			t.Fatalf("doc %d misplaced:\n%s", i, got)
		}
	}
}

func TestEditExplainsInventedAnchorsOnUnreadFile(t *testing.T) {
	ws := t.TempDir()
	if err := os.WriteFile(filepath.Join(ws, "f.go"), []byte("a\nb\nc\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	reg := NewDefaultRegistry(false)
	_, editFn, _ := reg.Get("edit")
	env := ToolEnv{WorkspacePath: ws, FileTracker: NewFileReadTracker()}
	// The model looked at the file with `cat -n` and made up a hash.
	out := editFn(context.Background(), env, editArgs(t, map[string]any{
		"path":  "f.go",
		"edits": []HashlineEdit{{Op: "replace", Start: "2:0000", Content: "B"}},
	}))
	if !out.IsError || !strings.Contains(out.Text(), "matches no line in the current file") || !strings.Contains(out.Text(), "has not been read with 'read'") {
		t.Fatalf("expected guidance about invented anchors, got %s", out.Text())
	}
	if !strings.Contains(out.Text(), "2:"+LineHash("b")) {
		t.Fatalf("expected the correct anchor in the surrounding lines, got %s", out.Text())
	}
}
