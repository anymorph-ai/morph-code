package server

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"sync/atomic"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func TestExecutableIdentityAndStaleDetection(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix inode tracking test")
	}
	dir := t.TempDir()
	appDir := filepath.Join(dir, "Morph.app", "Contents", "Helpers")
	if err := os.MkdirAll(appDir, 0o755); err != nil {
		t.Fatalf("mkdir: %v", err)
	}
	binPath := filepath.Join(appDir, "morphcode")
	if err := os.WriteFile(binPath, []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatalf("write old binary: %v", err)
	}
	// Hold an open fd on the initial binary (mirroring a running process's mapped executable vnode)
	// so Linux filesystems cannot immediately recycle the unlinked inode during the test.
	oldFD, err := os.Open(binPath)
	if err != nil {
		t.Fatalf("open old binary: %v", err)
	}
	defer oldFD.Close()

	initial, ok := ExecutableIdentityForPath(binPath)
	if !ok || initial.ID == "" {
		t.Fatalf("expected valid initial executable identity, got %+v ok=%v", initial, ok)
	}

	// Unchanged executable stays healthy.
	if st := CheckExecutableStatus(initial); st.Stale || st.Replaced || st.Missing || st.OnDiskID != initial.ID {
		t.Fatalf("expected healthy status for unchanged binary, got %+v", st)
	}

	// Simulate an atomic .app bundle swap (like Sparkle or localStagedSwapScript) even with identical bytes.
	newAppRoot := filepath.Join(dir, "Morph.app.new")
	newHelpers := filepath.Join(newAppRoot, "Contents", "Helpers")
	if err := os.MkdirAll(newHelpers, 0o755); err != nil {
		t.Fatalf("mkdir new app: %v", err)
	}
	if err := os.WriteFile(filepath.Join(newHelpers, "morphcode"), []byte("#!/bin/sh\necho old\n"), 0o755); err != nil {
		t.Fatalf("write new binary: %v", err)
	}
	oldBackup := filepath.Join(dir, "Morph.app.old")
	if err := os.Rename(filepath.Join(dir, "Morph.app"), oldBackup); err != nil {
		t.Fatalf("move old app aside: %v", err)
	}
	// Mid-swap: file temporarily missing must report Stale+Missing, NOT Replaced.
	if st := CheckExecutableStatus(initial); !st.Stale || !st.Missing || st.Replaced {
		t.Fatalf("expected stale+missing during mid-swap, got %+v", st)
	}

	if err := os.Rename(newAppRoot, filepath.Join(dir, "Morph.app")); err != nil {
		t.Fatalf("move new app into place: %v", err)
	}
	_ = os.RemoveAll(oldBackup)

	st := CheckExecutableStatus(initial)
	if !st.Stale || !st.Replaced || st.Missing {
		t.Fatalf("expected stale+replaced after bundle swap, got %+v", st)
	}
	if st.OnDiskID == "" || st.OnDiskID == initial.ID {
		t.Fatalf("expected new on-disk identity after bundle swap, initial=%q got=%q", initial.ID, st.OnDiskID)
	}

	// Non-executable replacement must not count as a ready replacement.
	if err := os.Chmod(binPath, 0o644); err != nil {
		t.Fatalf("chmod non-exec: %v", err)
	}
	if st := CheckExecutableStatus(initial); !st.Stale || st.Replaced {
		t.Fatalf("expected non-executable file to not be treated as ready replacement, got %+v", st)
	}
}

func TestWatchExecutableReplacementWaitsForSettleAndNotifies(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix inode tracking test")
	}
	dir := t.TempDir()
	binPath := filepath.Join(dir, "morphcode")
	if err := os.WriteFile(binPath, []byte("old-binary"), 0o755); err != nil {
		t.Fatalf("write old binary: %v", err)
	}
	// Hold an open fd on the initial binary so Linux filesystems do not recycle its inode after os.Remove.
	oldFD, err := os.Open(binPath)
	if err != nil {
		t.Fatalf("open old binary: %v", err)
	}
	defer oldFD.Close()
	initial, ok := ExecutableIdentityForPath(binPath)
	if !ok {
		t.Fatal("expected initial executable identity")
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	triggered := make(chan ExecutableStatus, 1)
	var calls atomic.Int32
	done := make(chan struct{})
	go func() {
		defer close(done)
		WatchExecutableReplacement(ctx, initial, 15*time.Millisecond, 30*time.Millisecond, func(st ExecutableStatus) {
			calls.Add(1)
			triggered <- st
		})
	}()

	// Deleting the file temporarily (mid-swap) must not trigger a restart before the replacement appears.
	if err := os.Remove(binPath); err != nil {
		t.Fatalf("remove old binary: %v", err)
	}
	select {
	case st := <-triggered:
		t.Fatalf("unexpected trigger while executable is missing: %+v", st)
	case <-time.After(60 * time.Millisecond):
	}

	// Atomically move a replacement executable into place; watcher should settle and notify once.
	tmpNew := filepath.Join(dir, "morphcode.new")
	if err := os.WriteFile(tmpNew, []byte("new-binary-contents"), 0o755); err != nil {
		t.Fatalf("write replacement: %v", err)
	}
	if err := os.Rename(tmpNew, binPath); err != nil {
		t.Fatalf("rename replacement: %v", err)
	}

	select {
	case st := <-triggered:
		if !st.Replaced || st.OnDiskID == initial.ID {
			t.Fatalf("unexpected trigger status: %+v", st)
		}
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for WatchExecutableReplacement callback")
	}

	<-done
	if calls.Load() != 1 {
		t.Fatalf("expected callback once, got %d", calls.Load())
	}
}

func TestHealthReportsExecutableIdentityAndStaleOnLocalMacBridge(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix inode tracking test")
	}
	dir := t.TempDir()
	binPath := filepath.Join(dir, "morphcode")
	if err := os.WriteFile(binPath, []byte("v1"), 0o755); err != nil {
		t.Fatalf("write binary: %v", err)
	}
	oldFD, err := os.Open(binPath)
	if err != nil {
		t.Fatalf("open binary: %v", err)
	}
	defer oldFD.Close()
	initial, ok := ExecutableIdentityForPath(binPath)
	if !ok {
		t.Fatal("expected initial executable identity")
	}

	st, err := store.NewStore(filepath.Join(dir, "state.db"))
	if err != nil {
		t.Fatalf("new store: %v", err)
	}
	defer st.Close()
	pool := router.NewProviderStore()

	srv := New(st, pool, Options{
		DataRoot:           dir,
		HostRuntime:        "local-mac-bridge",
		LocalOnly:          true,
		ExecutableIdentity: &initial,
	})

	fetchHealth := func(h http.Handler) map[string]any {
		t.Helper()
		rec := httptest.NewRecorder()
		req := httptest.NewRequest(http.MethodGet, "http://127.0.0.1/health", nil)
		req.RemoteAddr = "127.0.0.1:12345"
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode health: %v", err)
		}
		return out
	}

	h1 := fetchHealth(srv.Handler())
	if h1["executableIdentity"] != initial.ID {
		t.Fatalf("expected executableIdentity=%q, got %v", initial.ID, h1["executableIdentity"])
	}
	if h1["executableStale"] != false {
		t.Fatalf("expected executableStale=false initially, got %v", h1["executableStale"])
	}

	// Replace the binary on disk (different inode).
	tmp := filepath.Join(dir, "morphcode.new")
	if err := os.WriteFile(tmp, []byte("v1"), 0o755); err != nil {
		t.Fatalf("write replacement: %v", err)
	}
	if err := os.Rename(tmp, binPath); err != nil {
		t.Fatalf("rename replacement: %v", err)
	}

	h2 := fetchHealth(srv.Handler())
	if h2["executableIdentity"] != initial.ID {
		t.Fatalf("expected startup executableIdentity=%q to stay constant, got %v", initial.ID, h2["executableIdentity"])
	}
	if h2["executableStale"] != true {
		t.Fatalf("expected executableStale=true after binary replacement, got %v", h2["executableStale"])
	}

	// Non-bridge (cloud) server omits Mac bridge executable identity fields.
	cloudSrv := New(st, pool, Options{
		DataRoot:    dir,
		HostRuntime: "cloud",
	})
	hCloud := fetchHealth(cloudSrv.Handler())
	if _, exists := hCloud["executableIdentity"]; exists {
		t.Fatalf("expected cloud server to omit executableIdentity, got %v", hCloud["executableIdentity"])
	}
	if _, exists := hCloud["executableStale"]; exists {
		t.Fatalf("expected cloud server to omit executableStale, got %v", hCloud["executableStale"])
	}
}
