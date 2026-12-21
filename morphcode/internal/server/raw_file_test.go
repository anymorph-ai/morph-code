package server

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func TestHandleReadRawFilePDFWorktreeAndFileURL(t *testing.T) {
	dataRoot := t.TempDir()
	workspaceDir := t.TempDir()
	worktreeDir := t.TempDir()

	pdfDir := filepath.Join(workspaceDir, "decks", "service", "general")
	if err := os.MkdirAll(pdfDir, 0o755); err != nil {
		t.Fatal(err)
	}
	pdfBytes := []byte("%PDF-1.7\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%EOF\n")
	pdfPath := filepath.Join(pdfDir, "[KR] Service Deck.pdf")
	if err := os.WriteFile(pdfPath, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	wtOnlyPath := filepath.Join(worktreeDir, "worktree-only.pdf")
	if err := os.WriteFile(wtOnlyPath, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}

	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot: dataRoot,
		Orchestrator: &harness.Orchestrator{
			Providers: pool,
			Adapters: map[model.Provider]harness.Adapter{},
		},
	})
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	proj, err := st.CreateProject(model.Project{
		Name:          "docs-repo",
		Kind:          "local",
		WorkspacePath: workspaceDir,
		MemberID:      "aaron",
	})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{
		ProjectID:    proj.ID,
		MemberID:     "aaron",
		Title:        "Deck Thread",
		WorktreePath: worktreeDir,
	})
	if err != nil {
		t.Fatal(err)
	}

	get := func(path string) *http.Response {
		t.Helper()
		req, err := http.NewRequest("GET", ts.URL+path, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("X-Morph-Member", "aaron")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// 1. Relative PDF path with brackets and spaces
	resp := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&path=" + url.QueryEscape("decks/service/general/[KR] Service Deck.pdf"))
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for bracketed PDF, got %d", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/pdf") {
		t.Fatalf("expected application/pdf Content-Type, got %q", ct)
	}
	var got bytes.Buffer
	_, _ = got.ReadFrom(resp.Body)
	if !bytes.Equal(got.Bytes(), pdfBytes) {
		t.Fatalf("unexpected PDF payload length %d", got.Len())
	}

	// 1b. Relative path left half percent-encoded (brackets and spaces escaped, file name decoded)
	respEncoded := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&path=" + url.QueryEscape("decks/service/general/%5BKR%5D%20Service%20Deck.pdf"))
	defer respEncoded.Body.Close()
	if respEncoded.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for half-encoded relative PDF, got %d", respEncoded.StatusCode)
	}

	// 2. Worktree-relative file resolved via threadId
	respWT := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&threadId=" + url.QueryEscape(th.ID) + "&path=worktree-only.pdf")
	defer respWT.Body.Close()
	if respWT.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for worktree-only PDF, got %d", respWT.StatusCode)
	}

	// 3. Relative path in workspace still found when threadId points to worktree without that file
	respFallback := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&threadId=" + url.QueryEscape(th.ID) + "&path=" + url.QueryEscape("decks/service/general/[KR] Service Deck.pdf"))
	defer respFallback.Body.Close()
	if respFallback.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for workspace fallback PDF, got %d", respFallback.StatusCode)
	}

	// 4. Percent-encoded file:// URL with fragment
	fileURL := "file://" + filepath.ToSlash(pdfDir) + "/%5BKR%5D%20Service%20Deck.pdf#page=2"
	respURL := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&path=" + url.QueryEscape(fileURL))
	defer respURL.Body.Close()
	if respURL.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 for encoded file:// URL, got %d", respURL.StatusCode)
	}

	// 5. Security boundary: outside workspace still rejected with 403
	respOut := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&path=/etc/passwd")
	defer respOut.Body.Close()
	if respOut.StatusCode != http.StatusForbidden {
		var body map[string]any
		_ = json.NewDecoder(respOut.Body).Decode(&body)
		t.Fatalf("expected 403 for outside path, got %d (%v)", respOut.StatusCode, body)
	}

	// 6. Percent-encoded traversal stays inside the workspace boundary
	respEncodedOut := get("/v1/code/files/raw?projectId=" + url.QueryEscape(proj.ID) + "&path=" + url.QueryEscape("decks/%2e%2e/%2e%2e/%2e%2e/etc/passwd"))
	defer respEncodedOut.Body.Close()
	if respEncodedOut.StatusCode == http.StatusOK {
		t.Fatalf("expected encoded outside path to stay unreadable, got %d", respEncodedOut.StatusCode)
	}
}

func TestHandleReadRawFileAgyBrainAndAdditionalRepos(t *testing.T) {
	dataRoot := t.TempDir()
	workspaceDir := t.TempDir()
	extraRepoDir := t.TempDir()
	extraWTDir := t.TempDir()

	pdfBytes := []byte("%PDF-1.7\n1 0 obj\n<<>>\nendobj\ntrailer\n<<>>\n%%EOF\n")

	// Shared Antigravity profile with two members' brain dirs and a conversations DB.
	agyAppDir := filepath.Join(dataRoot, "profiles", "agy-cloud", "agy-shared", harness.AgyAppDataDir)
	aaronBrain := filepath.Join(agyAppDir, "brain", "8e3969dc-75c4-446a-8b06-42f429f272f7")
	ethanBrain := filepath.Join(agyAppDir, "brain", "11111111-2222-3333-4444-555555555555")
	convDir := filepath.Join(agyAppDir, "conversations")
	for _, dir := range []string{aaronBrain, ethanBrain, convDir} {
		if err := os.MkdirAll(dir, 0o755); err != nil {
			t.Fatal(err)
		}
	}

	aaronPDF := filepath.Join(aaronBrain, "2026_회고_-_송준혁.pdf")
	if err := os.WriteFile(aaronPDF, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	ethanPDF := filepath.Join(ethanBrain, "secret.pdf")
	if err := os.WriteFile(ethanPDF, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	convDB := filepath.Join(convDir, "8e3969dc-75c4-446a-8b06-42f429f272f7.db")
	if err := os.WriteFile(convDB, []byte("sqlite"), 0o600); err != nil {
		t.Fatal(err)
	}
	accountsFile := filepath.Join(dataRoot, "accounts.json")
	if err := os.WriteFile(accountsFile, []byte(`{"token":"secret"}`), 0o600); err != nil {
		t.Fatal(err)
	}
	leakSymlink := filepath.Join(aaronBrain, "leak.pdf")
	if err := os.Symlink(accountsFile, leakSymlink); err != nil {
		t.Fatal(err)
	}

	extraRepoPDF := filepath.Join(extraRepoDir, "sibling.pdf")
	if err := os.WriteFile(extraRepoPDF, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}
	extraWTPDF := filepath.Join(extraWTDir, "wt-sibling.pdf")
	if err := os.WriteFile(extraWTPDF, pdfBytes, 0o644); err != nil {
		t.Fatal(err)
	}

	st, err := store.NewStore(filepath.Join(dataRoot, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer st.Close()
	pool := router.NewProviderStore()
	srv := New(st, pool, Options{
		DataRoot: dataRoot,
		Orchestrator: &harness.Orchestrator{
			Providers: pool,
			Adapters: map[model.Provider]harness.Adapter{},
		},
	})
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	aaronProj, err := st.CreateProject(model.Project{
		Name:          "project",
		WorkspacePath: workspaceDir,
		MemberID:      "aaron",
		AdditionalRepos: []model.ProjectRepo{
			{ID: "repo-2", Name: "sibling", Path: extraRepoDir},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	aaronThread, err := st.CreateThread(model.Thread{
		ProjectID:        aaronProj.ID,
		MemberID:         "aaron",
		Title:            "회고 장표",
		ProviderSessions: map[string]string{string(model.ProviderAgy): "8e3969dc-75c4-446a-8b06-42f429f272f7"},
		AdditionalWorktrees: []model.ThreadWorktree{
			{RepoID: "repo-2", Name: "sibling", RepoPath: extraRepoDir, WorktreePath: extraWTDir},
		},
	})
	if err != nil {
		t.Fatal(err)
	}
	ethanProj, err := st.CreateProject(model.Project{
		Name:          "ethan-proj",
		WorkspacePath: t.TempDir(),
		MemberID:      "ethan",
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := st.CreateThread(model.Thread{
		ProjectID:        ethanProj.ID,
		MemberID:         "ethan",
		Title:            "Ethan Thread",
		ProviderSessions: map[string]string{string(model.ProviderAgy): "11111111-2222-3333-4444-555555555555"},
	}); err != nil {
		t.Fatal(err)
	}

	getAs := func(member, rawURL string) *http.Response {
		t.Helper()
		req, err := http.NewRequest("GET", ts.URL+rawURL, nil)
		if err != nil {
			t.Fatal(err)
		}
		req.Header.Set("X-Morph-Member", member)
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		return resp
	}

	// 1. Member can read their own Antigravity brain PDF (Korean filename).
	resp := getAs("aaron", "/v1/code/files/raw?projectId="+url.QueryEscape(aaronProj.ID)+"&threadId="+url.QueryEscape(aaronThread.ID)+"&path="+url.QueryEscape(aaronPDF))
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("own agy brain PDF: status %d, want 200", resp.StatusCode)
	}
	if ct := resp.Header.Get("Content-Type"); !strings.HasPrefix(ct, "application/pdf") {
		t.Fatalf("own agy brain PDF: content-type %q, want application/pdf", ct)
	}
	var body bytes.Buffer
	_, _ = body.ReadFrom(resp.Body)
	if !bytes.Equal(body.Bytes(), pdfBytes) {
		t.Fatalf("own agy brain PDF: payload mismatch (%d bytes)", body.Len())
	}

	// 2. AdditionalRepos and AdditionalWorktrees are readable (both absolute and relative).
	for name, p := range map[string]string{
		"additional repo abs": extraRepoPDF,
		"additional repo rel": "sibling.pdf",
		"additional wt abs":   extraWTPDF,
		"additional wt rel":   "wt-sibling.pdf",
	} {
		r := getAs("aaron", "/v1/code/files/raw?projectId="+url.QueryEscape(aaronProj.ID)+"&threadId="+url.QueryEscape(aaronThread.ID)+"&path="+url.QueryEscape(p))
		r.Body.Close()
		if r.StatusCode != http.StatusOK {
			t.Fatalf("%s: status %d, want 200", name, r.StatusCode)
		}
	}

	// 3. Cross-member brain dir, conversations DB, accounts.json, and symlink escape must all stay 403.
	for name, p := range map[string]string{
		"other member brain": ethanPDF,
		"conversations db":   convDB,
		"accounts.json":      accountsFile,
		"brain symlink leak": leakSymlink,
	} {
		r := getAs("aaron", "/v1/code/files/raw?projectId="+url.QueryEscape(aaronProj.ID)+"&threadId="+url.QueryEscape(aaronThread.ID)+"&path="+url.QueryEscape(p))
		r.Body.Close()
		if r.StatusCode != http.StatusForbidden {
			t.Fatalf("%s: status %d, want 403", name, r.StatusCode)
		}
	}
}
