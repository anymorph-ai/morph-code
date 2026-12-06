package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestLoadOrCreateBridgeTokenPersistsAndReusesSecret(t *testing.T) {
	dir := t.TempDir()
	first, err := loadOrCreateBridgeToken(dir)
	if err != nil {
		t.Fatalf("loadOrCreateBridgeToken first: %v", err)
	}
	if len(first) != 64 {
		t.Fatalf("expected 64-char hex token, got %d chars", len(first))
	}
	info, err := os.Stat(filepath.Join(dir, "bridge-token"))
	if err != nil {
		t.Fatalf("stat bridge-token: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions on bridge-token, got %o", perm)
	}
	second, err := loadOrCreateBridgeToken(dir)
	if err != nil || second != first {
		t.Fatalf("expected reused token %q, got %q err=%v", first, second, err)
	}
}

func TestDefaultDataDirRespectsEnv(t *testing.T) {
	t.Setenv("MORPHCODE_DATA_DIR", "/tmp/custom-morphcode-dir")
	if got := defaultDataDir(); got != "/tmp/custom-morphcode-dir" {
		t.Fatalf("expected env override, got %q", got)
	}
	t.Setenv("MORPHCODE_DATA_DIR", "")
	if got := defaultDataDir(); !strings.HasSuffix(got, ".morph-code") {
		t.Fatalf("expected default .morph-code suffix, got %q", got)
	}
}
