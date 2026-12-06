package harness

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAugmentMemberToolchainEnvPrependsShimsAndDeduplicates(t *testing.T) {
	home := t.TempDir()
	base := []string{
		"HOME=" + home,
		"PATH=/usr/bin:/bin:/usr/local/bin",
		"FOO=bar",
	}
	got := AugmentMemberToolchainEnv(base, home)
	envMap := map[string]string{}
	for _, entry := range got {
		k, v, ok := strings.Cut(entry, "=")
		if ok {
			envMap[k] = v
		}
	}
	if envMap["MISE_YES"] != "1" {
		t.Fatalf("expected MISE_YES=1, got %q", envMap["MISE_YES"])
	}
	parts := filepath.SplitList(envMap["PATH"])
	wantShims := filepath.Join(home, ".local", "share", "mise", "shims")
	if len(parts) == 0 || parts[0] != wantShims {
		t.Fatalf("expected mise shims first in PATH, got %v", parts)
	}
	seen := map[string]int{}
	for _, p := range parts {
		seen[p]++
		if seen[p] > 1 {
			t.Fatalf("duplicate PATH entry %q in %v", p, parts)
		}
	}
	if !strings.Contains(envMap["PATH"], "/usr/local/go/bin") {
		t.Fatalf("expected /usr/local/go/bin in PATH, got %q", envMap["PATH"])
	}
	if envMap["FOO"] != "bar" {
		t.Fatalf("expected FOO preserved, got %q", envMap["FOO"])
	}
}

func TestMergeProjectEnvRefusesDaemonSecretsAndInvalidKeys(t *testing.T) {
	base := []string{
		"PATH=/usr/bin",
		"OPERATOR_KEY=old",
		"KEEP=1",
	}
	got := MergeProjectEnv(base, map[string]string{
		"OPERATOR_KEY":         "new-secret",
		"MORPHCODE_API_TOKEN":    "should-not-inject",
		"morphcode_bridge_token": "should-not-inject-ci",
		"BAD-KEY":              "nope",
		"DATABASE_URL":         "postgres://example",
	})
	envMap := map[string]string{}
	for _, entry := range got {
		k, v, ok := strings.Cut(entry, "=")
		if ok {
			envMap[k] = v
		}
	}
	if envMap["OPERATOR_KEY"] != "new-secret" {
		t.Fatalf("expected OPERATOR_KEY overridden, got %q", envMap["OPERATOR_KEY"])
	}
	if envMap["DATABASE_URL"] != "postgres://example" {
		t.Fatalf("expected DATABASE_URL set, got %q", envMap["DATABASE_URL"])
	}
	if _, leaked := envMap["MORPHCODE_API_TOKEN"]; leaked {
		t.Fatalf("daemon secret key must never be merged")
	}
	if _, leaked := envMap["morphcode_bridge_token"]; leaked {
		t.Fatalf("daemon secret key (case-insensitive) must never be merged")
	}
	if _, bad := envMap["BAD-KEY"]; bad {
		t.Fatalf("invalid env key must be ignored")
	}
	if envMap["KEEP"] != "1" {
		t.Fatalf("existing unrelated env var must stay")
	}
}

func TestAugmentMemberToolchainEnvRespectsExistingMiseYesAndOptionalGcloud(t *testing.T) {
	home := t.TempDir()
	gcloudBin := filepath.Join(home, "google-cloud-sdk", "bin")
	if err := os.MkdirAll(gcloudBin, 0o755); err != nil {
		t.Fatal(err)
	}
	got := AugmentMemberToolchainEnv([]string{"HOME=" + home, "MISE_YES=0", "PATH=/bin"}, "")
	envMap := map[string]string{}
	for _, entry := range got {
		k, v, ok := strings.Cut(entry, "=")
		if ok {
			envMap[k] = v
		}
	}
	if envMap["MISE_YES"] != "0" {
		t.Fatalf("expected explicit MISE_YES=0 preserved, got %q", envMap["MISE_YES"])
	}
	if !strings.Contains(envMap["PATH"], gcloudBin) {
		t.Fatalf("expected existing gcloud bin %q in PATH %q", gcloudBin, envMap["PATH"])
	}
}
