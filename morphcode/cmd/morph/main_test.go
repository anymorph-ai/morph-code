package main

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func runCLI(t *testing.T, args ...string) (int, string, string) {
	t.Helper()
	var stdout, stderr bytes.Buffer
	code := run(context.Background(), args, strings.NewReader(""), &stdout, &stderr)
	return code, stdout.String(), stderr.String()
}

func TestMCPConfigReadOnly(t *testing.T) {
	t.Setenv("MORPH_CODE_TOKEN", "live-secret-value")
	code, out, errOut := runCLI(t, "mcp", "config", "--read-only")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if strings.Contains(out, "live-secret-value") || !strings.Contains(out, `"--read-only"`) {
		t.Fatalf("unexpected config: %s", out)
	}
}

func TestOpenPrint(t *testing.T) {
	code, out, errOut := runCLI(t, "open", "--print", "--project", "morph", "--prompt", "hi")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	got := strings.TrimSpace(out)
	if got != "morph://code/new?project=morph&prompt=hi" {
		t.Fatalf("url = %q", got)
	}
}

func TestStatusJSON(t *testing.T) {
	const token = "cli-secret-token"
	t.Setenv("MORPH_CODE_TOKEN", token)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer "+token {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/health":
			_, _ = w.Write([]byte(`{"ok":true}`))
		case "/v1/code/models":
			_, _ = w.Write([]byte(`{"models":[{"id":"m1"}]}`))
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()
	code, out, errOut := runCLI(t, "--url", srv.URL, "--json", "status")
	if code != 0 {
		t.Fatalf("exit %d: %s", code, errOut)
	}
	if strings.Contains(out, token) || strings.Contains(errOut, token) {
		t.Fatal("token leaked")
	}
	var p struct {
		URL    string          `json:"url"`
		Health json.RawMessage `json:"health"`
		Models struct {
			Models []struct{ ID string } `json:"models"`
		} `json:"models"`
	}
	if err := json.Unmarshal([]byte(out), &p); err != nil {
		t.Fatalf("invalid JSON %q: %v", out, err)
	}
	if p.URL != srv.URL || len(p.Models.Models) != 1 || p.Models.Models[0].ID != "m1" {
		t.Fatalf("unexpected status %s", out)
	}
}

func TestUsageErrorExitCode(t *testing.T) {
	if code, _, _ := runCLI(t, "bogus"); code != 2 {
		t.Fatalf("exit = %d, want 2", code)
	}
}
