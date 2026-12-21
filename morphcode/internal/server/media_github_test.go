package server

import (
	"bytes"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
)

func TestParseGitHubRepoFileURL(t *testing.T) {
	cases := []struct {
		url      string
		wantOK   bool
		owner    string
		repo     string
		firstRef string
		firstRel string
	}{
		{
			url:      "https://github.com/example-org/sample-app/blob/96878c9/apps/macos/Preview/ProfileHome/before.webp?raw=true",
			wantOK:   true,
			owner:    "example-org",
			repo:     "sample-app",
			firstRef: "96878c9",
			firstRel: "apps/macos/Preview/ProfileHome/before.webp",
		},
		{
			url:      "https://github.com/Example-Org/Sample-App/raw/main/docs/img%201.png",
			wantOK:   true,
			owner:    "example-org",
			repo:     "sample-app",
			firstRef: "main",
			firstRel: "docs/img 1.png",
		},
		{
			url:      "https://raw.githubusercontent.com/example-org/morph-code/refs/heads/main/assets/logo.png",
			wantOK:   true,
			owner:    "example-org",
			repo:     "morph-code",
			firstRef: "main",
			firstRel: "assets/logo.png",
		},
		{
			url:      "https://raw.githubusercontent.com/example-org/morph-code/abcdef1234/assets/logo.png",
			wantOK:   true,
			owner:    "example-org",
			repo:     "morph-code",
			firstRef: "abcdef1234",
			firstRel: "assets/logo.png",
		},
		{
			url:    "https://github.com/example-org/sample-app/pull/101",
			wantOK: false,
		},
		{
			url:    "https://github.com/example-org/sample-app/blob/main/../../etc/passwd",
			wantOK: false,
		},
		{
			url:    "https://github.com/example-org/sample-app/blob/--exec=evil/img.png",
			wantOK: false,
		},
		{
			url:    "https://example.com/example-org/sample-app/blob/main/img.png",
			wantOK: false,
		},
	}
	for _, tc := range cases {
		got, ok := parseGitHubRepoFileURL(tc.url)
		if ok != tc.wantOK {
			t.Fatalf("url %q: got ok=%v want %v", tc.url, ok, tc.wantOK)
		}
		if !ok {
			continue
		}
		if got.Owner != tc.owner || got.Repo != tc.repo {
			t.Fatalf("url %q: got %s/%s want %s/%s", tc.url, got.Owner, got.Repo, tc.owner, tc.repo)
		}
		splits := got.candidateRefPaths()
		if len(splits) == 0 || splits[0][0] != tc.firstRef || splits[0][1] != tc.firstRel {
			t.Fatalf("url %q: got splits %+v want first (%q, %q)", tc.url, splits, tc.firstRef, tc.firstRel)
		}
	}
}

func TestResolveGitHubFileInDirs_GitShowAndRepoIsolation(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git binary required")
	}

	repoDir := t.TempDir()
	runGit := func(dir string, args ...string) string {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir}, args...)...)
		out, err := cmd.CombinedOutput()
		if err != nil {
			t.Fatalf("git %v failed: %v\n%s", args, err, string(out))
		}
		return string(bytes.TrimSpace(out))
	}

	runGit(repoDir, "init")
	runGit(repoDir, "config", "user.email", "test@example.com")
	runGit(repoDir, "config", "user.name", "Test")
	runGit(repoDir, "remote", "add", "origin", "git@github.com:example-org/sample-app.git")

	imgRel := filepath.Join("apps", "macos", "Preview", "before.png")
	imgAbs := filepath.Join(repoDir, imgRel)
	if err := os.MkdirAll(filepath.Dir(imgAbs), 0o755); err != nil {
		t.Fatal(err)
	}
	v1Bytes := tinyPNGBytes(t, 16, 12)
	if err := os.WriteFile(imgAbs, v1Bytes, 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "add preview")
	sha1 := runGit(repoDir, "rev-parse", "--short=7", "HEAD")

	// Also create a slash branch commit so we verify multi-segment branch resolution and commit-specific lookup.
	runGit(repoDir, "checkout", "-b", "dev/profile-home")
	v2Bytes := tinyPNGBytes(t, 24, 16)
	if err := os.WriteFile(imgAbs, v2Bytes, 0o644); err != nil {
		t.Fatal(err)
	}
	runGit(repoDir, "add", ".")
	runGit(repoDir, "commit", "-m", "update preview")

	// 1. Resolving sha1 returns exact v1Bytes even though HEAD now has v2Bytes, and marks ImmutableRef=true.
	shaURL := "https://github.com/example-org/sample-app/blob/" + sha1 + "/apps/macos/Preview/before.png?raw=true"
	res, ok := resolveGitHubFileInDirs(shaURL, []string{repoDir}, maxReadRawFileBytes)
	if !ok {
		t.Fatalf("expected sha1 GitHub URL to resolve")
	}
	if !bytes.Equal(res.Data, v1Bytes) {
		t.Fatalf("expected v1Bytes from commit %s, got %d bytes vs %d", sha1, len(res.Data), len(v1Bytes))
	}
	if !res.ImmutableRef {
		t.Fatalf("expected ImmutableRef=true for commit SHA %s", sha1)
	}

	// 2. Resolving a slash branch name (`dev/profile-home`) resolves v2Bytes with ImmutableRef=false.
	branchURL := "https://github.com/example-org/sample-app/blob/dev/profile-home/apps/macos/Preview/before.png?raw=true"
	resBranch, ok := resolveGitHubFileInDirs(branchURL, []string{repoDir}, maxReadRawFileBytes)
	if !ok {
		t.Fatalf("expected slash branch GitHub URL to resolve")
	}
	if !bytes.Equal(resBranch.Data, v2Bytes) {
		t.Fatalf("expected v2Bytes from slash branch")
	}
	if resBranch.ImmutableRef {
		t.Fatalf("expected ImmutableRef=false for branch ref")
	}

	// 3. Different owner/repo must NOT resolve against repoDir.
	otherURL := "https://github.com/other-org/other-repo/blob/" + sha1 + "/apps/macos/Preview/before.png?raw=true"
	if _, ok := resolveGitHubFileInDirs(otherURL, []string{repoDir}, maxReadRawFileBytes); ok {
		t.Fatalf("other repo URL must not resolve against sample-app repo")
	}
}
