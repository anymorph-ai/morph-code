package agent

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestGitIgnoreDeleteMoveBackgroundBashAndWebFetch(t *testing.T) {
	ws := t.TempDir()
	_ = os.WriteFile(filepath.Join(ws, ".gitignore"), []byte("ignored_dir/\n*.secret\n"), 0o644)
	_ = os.MkdirAll(filepath.Join(ws, "ignored_dir"), 0o755)
	_ = os.WriteFile(filepath.Join(ws, "ignored_dir", "skip.txt"), []byte("NEEDLE\n"), 0o644)
	_ = os.WriteFile(filepath.Join(ws, "app.secret"), []byte("NEEDLE\n"), 0o644)
	_ = os.WriteFile(filepath.Join(ws, "keep.go"), []byte("package main\n// NEEDLE\n"), 0o644)

	bg := NewBackgroundProcessManager()
	defer bg.Close()
	env := ToolEnv{WorkspacePath: ws, BgJobs: bg}
	reg := NewDefaultRegistry(false)

	// Grep respects .gitignore
	_, grepH, _ := reg.Get("grep")
	gOut := grepH(context.Background(), env, json.RawMessage(`{"pattern":"NEEDLE"}`))
	if !strings.Contains(gOut.Text(), "keep.go") || strings.Contains(gOut.Text(), "skip.txt") || strings.Contains(gOut.Text(), "app.secret") {
		t.Fatalf("grep did not respect .gitignore:\n%s", gOut.Text())
	}

	// Move file
	_, moveH, _ := reg.Get("move_file")
	mOut := moveH(context.Background(), env, json.RawMessage(`{"from":"keep.go","to":"src/kept.go"}`))
	if mOut.IsError {
		t.Fatalf("move_file failed: %s", mOut.Text())
	}
	if _, err := os.Stat(filepath.Join(ws, "src", "kept.go")); err != nil {
		t.Fatalf("moved file missing: %v", err)
	}

	// Delete file
	_, delH, _ := reg.Get("delete_file")
	dOut := delH(context.Background(), env, json.RawMessage(`{"path":"src/kept.go"}`))
	if dOut.IsError || !strings.Contains(dOut.DiffPreview, "-package main") {
		t.Fatalf("delete_file failed: err=%v text=%s diff=%s", dOut.IsError, dOut.Text(), dOut.DiffPreview)
	}
	if _, err := os.Stat(filepath.Join(ws, "src", "kept.go")); !os.IsNotExist(err) {
		t.Fatalf("file still exists after delete_file")
	}

	// Background bash + status + kill
	_, bashH, _ := reg.Get("bash")
	_, statusH, _ := reg.Get("bash_status")
	_, killH, _ := reg.Get("bash_kill")
	bOut := bashH(context.Background(), env, json.RawMessage(`{"command":"echo bg-started && sleep 30","run_in_background":true}`))
	if bOut.IsError || !strings.Contains(bOut.Text(), "bg-1") {
		t.Fatalf("background bash failed: %s", bOut.Text())
	}
	sOut := statusH(context.Background(), env, json.RawMessage(`{"job_id":"bg-1","wait_seconds":1}`))
	if sOut.IsError || !strings.Contains(sOut.Text(), "bg-started") {
		t.Fatalf("bash_status failed: %s", sOut.Text())
	}
	kOut := killH(context.Background(), env, json.RawMessage(`{"job_id":"bg-1"}`))
	if kOut.IsError {
		t.Fatalf("bash_kill failed: %s", kOut.Text())
	}

	// web_fetch strips HTML and enforces RestrictedNetwork
	htmlSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/html")
		_, _ = w.Write([]byte(`<html><head><script>secret()</script></head><body><h1>Morph Docs</h1><p>Hello &amp; welcome.</p></body></html>`))
	}))
	defer htmlSrv.Close()

	_, fetchH, _ := reg.Get("web_fetch")
	fOut := fetchH(context.Background(), env, json.RawMessage(`{"url":"`+htmlSrv.URL+`"}`))
	if fOut.IsError || !strings.Contains(fOut.Text(), "Morph Docs") || !strings.Contains(fOut.Text(), "Hello & welcome.") || strings.Contains(fOut.Text(), "secret()") {
		t.Fatalf("web_fetch failed: %s", fOut.Text())
	}
	restrictedEnv := env
	restrictedEnv.RestrictedNetwork = true
	rOut := fetchH(context.Background(), restrictedEnv, json.RawMessage(`{"url":"`+htmlSrv.URL+`"}`))
	if !rOut.IsError {
		t.Fatalf("web_fetch must fail when RestrictedNetwork is true")
	}
}
