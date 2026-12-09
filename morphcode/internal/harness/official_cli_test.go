package harness

import (
	"os"
	"path/filepath"
	"testing"
)

func TestResolveOfficialCLI(t *testing.T) {
	home := t.TempDir()
	localBin := filepath.Join(home, ".local", "bin")
	if err := os.MkdirAll(localBin, 0o755); err != nil {
		t.Fatalf("mkdir local bin: %v", err)
	}
	fakeBin := filepath.Join(localBin, "fake-morph-cli-xyz")
	if err := os.WriteFile(fakeBin, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatalf("write fake bin: %v", err)
	}

	t.Setenv("HOME", home)
	t.Setenv("PATH", "/usr/bin:/bin")

	if got := resolveOfficialCLI("fake-morph-cli-xyz"); got != fakeBin {
		t.Fatalf("resolveOfficialCLI bare name = %q, want %q", got, fakeBin)
	}
	if got := resolveOfficialCLI("/custom/path/agy"); got != "/custom/path/agy" {
		t.Fatalf("resolveOfficialCLI explicit path = %q, want /custom/path/agy", got)
	}
	if got := resolveOfficialCLI("nonexistent-morph-cli-999"); got != "nonexistent-morph-cli-999" {
		t.Fatalf("resolveOfficialCLI missing binary = %q, want unchanged name", got)
	}
}
