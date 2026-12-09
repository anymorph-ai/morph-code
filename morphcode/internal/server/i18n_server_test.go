package server

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type i18nTestAdapter struct {
	run func(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error)
}

func (a *i18nTestAdapter) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	if a.run != nil {
		return a.run(ctx, req, emit)
	}
	return &harness.TurnResult{ResponseText: "ok: " + req.Prompt}, nil
}

func (*i18nTestAdapter) Close() error { return nil }

func newI18nTestServer(t *testing.T, adapter harness.Adapter) (*Server, *store.Store) {
	t.Helper()
	dir := t.TempDir()
	st, err := store.NewStore(filepath.Join(dir, "state.db"))
	if err != nil {
		t.Fatalf("NewStore: %v", err)
	}
	t.Cleanup(func() { _ = st.Close() })

	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(dir, "providers.json")); err != nil {
		t.Fatalf("AttachStore: %v", err)
	}
	if adapter == nil {
		adapter = &i18nTestAdapter{}
	}
	orch := &harness.Orchestrator{
		Providers: providers,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderClaude:   adapter,
			model.ProviderCodex:    adapter,
			model.ProviderDeepSeek: adapter,
		},
	}
	srv := New(st, providers, Options{
		DataRoot:     dir,
		APIToken:     "test-token",
		Orchestrator: orch,
	})
	return srv, st
}

func doI18nReq(t *testing.T, srv *Server, method, path, member, acceptLang string, body any) (int, []byte) {
	t.Helper()
	var rdr io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		rdr = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, rdr)
	req.Header.Set("Authorization", "Bearer test-token")
	if member != "" {
		req.Header.Set("X-Morph-Member", member)
	}
	if acceptLang != "" {
		req.Header.Set("Accept-Language", acceptLang)
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	srv.Handler().ServeHTTP(rec, req)
	return rec.Code, rec.Body.Bytes()
}

func initCleanGitRepo(t *testing.T) string {
	t.Helper()
	dir := t.TempDir()
	runGit := func(args ...string) {
		t.Helper()
		cmd := exec.Command("git", append([]string{"-C", dir, "-c", "commit.gpgsign=false"}, args...)...)
		cmd.Env = append(os.Environ(),
			"GIT_CONFIG_NOSYSTEM=1",
			"GIT_CONFIG_GLOBAL=/dev/null",
			"GIT_AUTHOR_NAME=Test",
			"GIT_AUTHOR_EMAIL=test@example.com",
			"GIT_COMMITTER_NAME=Test",
			"GIT_COMMITTER_EMAIL=test@example.com",
		)
		if out, err := cmd.CombinedOutput(); err != nil {
			t.Fatalf("git %v: %v\n%s", args, err, string(out))
		}
	}
	runGit("init")
	if err := os.WriteFile(filepath.Join(dir, "README.md"), []byte("hello\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	runGit("add", "README.md")
	runGit("commit", "-m", "initial")
	return dir
}

func TestI18nCreateUntitledThreadAndFork(t *testing.T) {
	srv, _ := newI18nTestServer(t, nil)
	ws := t.TempDir()

	code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/projects", "alice", "", map[string]any{
		"name": "Demo", "workspacePath": ws,
	})
	if code != http.StatusCreated {
		t.Fatalf("create project %d: %s", code, raw)
	}
	var pOut struct {
		Project model.Project `json:"project"`
	}
	_ = json.Unmarshal(raw, &pOut)

	// Omitted Accept-Language defaults to Korean.
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads", "alice", "", map[string]any{
		"projectId": pOut.Project.ID, "model": "claude/claude-sonnet-5-5",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread default %d: %s", code, raw)
	}
	var thDefault struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &thDefault)
	if thDefault.Thread.Title != "새 작업" {
		t.Fatalf("default untitled thread = %q, want 새 작업", thDefault.Thread.Title)
	}

	// Explicit Accept-Language: ko returns Korean.
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads", "alice", "ko-KR,ko;q=0.9", map[string]any{
		"projectId": pOut.Project.ID, "model": "claude/claude-sonnet-5-5",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread ko %d: %s", code, raw)
	}
	var thKO struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &thKO)
	if thKO.Thread.Title != "새 작업" {
		t.Fatalf("ko untitled thread = %q, want 새 작업", thKO.Thread.Title)
	}

	// Fork in Korean appends (분기).
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thKO.Thread.ID+"/fork", "alice", "ko", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("fork ko %d: %s", code, raw)
	}
	var forkKO struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &forkKO)
	if forkKO.Thread.Title != "새 작업 (분기)" {
		t.Fatalf("ko fork title = %q, want 새 작업 (분기)", forkKO.Thread.Title)
	}

	// Explicit Accept-Language: en returns English.
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads", "alice", "en-US,en;q=0.9", map[string]any{
		"projectId": pOut.Project.ID, "model": "claude/claude-sonnet-5-5",
	})
	if code != http.StatusCreated {
		t.Fatalf("create thread en %d: %s", code, raw)
	}
	var thEN struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &thEN)
	if thEN.Thread.Title != "New Thread" {
		t.Fatalf("en untitled thread = %q, want New Thread", thEN.Thread.Title)
	}

	// Fork in English appends (Fork).
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thEN.Thread.ID+"/fork", "alice", "en", map[string]any{})
	if code != http.StatusCreated {
		t.Fatalf("fork en %d: %s", code, raw)
	}
	var forkEN struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &forkEN)
	if forkEN.Thread.Title != "New Thread (Fork)" {
		t.Fatalf("en fork title = %q, want New Thread (Fork)", forkEN.Thread.Title)
	}

	// First prompt on an English "New Thread" auto-renames it from the prompt.
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thEN.Thread.ID+"/messages", "alice", "en", map[string]any{
		"prompt": "Fix login timeout",
	})
	if code != http.StatusOK {
		t.Fatalf("send message en %d: %s", code, raw)
	}
	var msgOut struct {
		Thread model.Thread `json:"thread"`
	}
	_ = json.Unmarshal(raw, &msgOut)
	if msgOut.Thread.Title != "Fix login timeout" {
		t.Fatalf("en thread title after first prompt = %q, want Fix login timeout", msgOut.Thread.Title)
	}
}

func TestI18nCLIHandoffReasons(t *testing.T) {
	srv, st := newI18nTestServer(t, nil)
	proj, err := st.CreateProject(model.Project{MemberID: "local", Name: "Repo", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	claudeTh, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "c", Model: "claude/claude-sonnet-5-5", Provider: model.ProviderClaude})
	if err != nil {
		t.Fatal(err)
	}
	codexTh, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "x", Model: "codex/gpt-6.2-sol", Provider: model.ProviderCodex})
	if err != nil {
		t.Fatal(err)
	}
	dsTh, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "d", Model: "deepseek/deepseek-v4.1-flash-eco", Provider: model.ProviderDeepSeek})
	if err != nil {
		t.Fatal(err)
	}

	cases := []struct {
		threadID string
		wantKO   string
		wantEN   string
	}{
		{
			threadID: claudeTh.ID,
			wantKO:   "아직 이 작업의 Claude 세션이 없습니다.",
			wantEN:   "No Claude session exists for this thread yet.",
		},
		{
			threadID: codexTh.ID,
			wantKO:   "아직 이 작업의 Codex 세션이 없습니다.",
			wantEN:   "No Codex session exists for this thread yet.",
		},
		{
			threadID: dsTh.ID,
			wantKO:   "터미널 CLI로 이어가기는 Claude 또는 Codex 세션이 있는 작업만 지원합니다.",
			wantEN:   "Continuing in the terminal CLI is only supported for threads with a Claude or Codex session.",
		},
	}

	for _, tc := range cases {
		code, raw := doI18nReq(t, srv, http.MethodGet, "/v1/code/threads/"+tc.threadID+"/cli-handoff", "local", "ko", nil)
		if code != http.StatusOK {
			t.Fatalf("handoff ko %d: %s", code, raw)
		}
		var outKO struct {
			Handoff model.CLISessionHandoff `json:"handoff"`
		}
		_ = json.Unmarshal(raw, &outKO)
		if !strings.Contains(outKO.Handoff.Reason, tc.wantKO) {
			t.Fatalf("ko handoff reason = %q, want substring %q", outKO.Handoff.Reason, tc.wantKO)
		}

		code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/threads/"+tc.threadID+"/cli-handoff", "local", "en", nil)
		if code != http.StatusOK {
			t.Fatalf("handoff en %d: %s", code, raw)
		}
		var outEN struct {
			Handoff model.CLISessionHandoff `json:"handoff"`
		}
		_ = json.Unmarshal(raw, &outEN)
		if !strings.Contains(outEN.Handoff.Reason, tc.wantEN) {
			t.Fatalf("en handoff reason = %q, want substring %q", outEN.Handoff.Reason, tc.wantEN)
		}
	}
}

func TestI18nGitReviewEmptyAndFindings(t *testing.T) {
	srv, st := newI18nTestServer(t, nil)
	repoDir := initCleanGitRepo(t)
	proj, err := st.CreateProject(model.Project{MemberID: "local", Name: "GitRepo", WorkspacePath: repoDir})
	if err != nil {
		t.Fatal(err)
	}

	// Clean repo HTTP review returns localized empty-diff summary.
	code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/projects/"+proj.ID+"/git/review", "local", "ko", map[string]any{"scope": "working"})
	if code != http.StatusOK {
		t.Fatalf("git review ko %d: %s", code, raw)
	}
	var revKO model.CodeReviewResponse
	_ = json.Unmarshal(raw, &revKO)
	if revKO.Summary != "검토할 변경이 없습니다." {
		t.Fatalf("ko empty review summary = %q, want 검토할 변경이 없습니다.", revKO.Summary)
	}

	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/projects/"+proj.ID+"/git/review", "local", "en", map[string]any{"scope": "working"})
	if code != http.StatusOK {
		t.Fatalf("git review en %d: %s", code, raw)
	}
	var revEN model.CodeReviewResponse
	_ = json.Unmarshal(raw, &revEN)
	if revEN.Summary != "No changes to review." {
		t.Fatalf("en empty review summary = %q, want No changes to review.", revEN.Summary)
	}

	// Static review findings and summary localize cleanly (disable LLM pass for deterministic check).
	prevLLM := reviewLLM
	reviewLLM = func(context.Context, *Server, reviewLLMRequest) (string, string, error) {
		return "", "", errReviewLLMUnavailable
	}
	defer func() { reviewLLM = prevLLM }()

	sampleDiff := strings.Join([]string{
		"diff --git a/app.js b/app.js",
		"new file mode 100644",
		"--- /dev/null",
		"+++ b/app.js",
		"@@ -0,0 +1,2 @@",
		"+console.log('debug')",
		"+// TODO: clean up",
	}, "\n")

	koFindings := srv.reviewDiff(i18n.WithLang(context.Background(), i18n.LangKO), reviewLLMRequest{Scope: "working", Diff: sampleDiff})
	enFindings := srv.reviewDiff(i18n.WithLang(context.Background(), i18n.LangEN), reviewLLMRequest{Scope: "working", Diff: sampleDiff})

	if !strings.Contains(koFindings.Summary, "파일 1개") || !strings.Contains(koFindings.Summary, "문제 2건") {
		t.Fatalf("unexpected ko review summary: %q", koFindings.Summary)
	}
	if !strings.Contains(enFindings.Summary, "Reviewed 1 file") || !strings.Contains(enFindings.Summary, "2 issues") {
		t.Fatalf("unexpected en review summary: %q", enFindings.Summary)
	}
	if len(enFindings.Findings) < 2 || enFindings.Findings[0].Title != "Leftover debug output" {
		t.Fatalf("unexpected en findings: %+v", enFindings.Findings)
	}
	if len(koFindings.Findings) < 2 || koFindings.Findings[0].Title != "디버그 출력 잔존" {
		t.Fatalf("unexpected ko findings: %+v", koFindings.Findings)
	}
}

func TestI18nQuestionsSecretsAndApprovals(t *testing.T) {
	srv, st := newI18nTestServer(t, nil)
	proj, err := st.CreateProject(model.Project{MemberID: "local", Name: "Proj", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "T"})
	if err != nil {
		t.Fatal(err)
	}

	// Default question title.
	code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/questions", "local", "ko", map[string]any{
		"threadId": th.ID, "question": "Proceed?",
	})
	if code != http.StatusCreated {
		t.Fatalf("create question ko %d: %s", code, raw)
	}
	var qKO struct {
		Question model.UserQuestion `json:"question"`
	}
	_ = json.Unmarshal(raw, &qKO)
	if qKO.Question.Title != "확인이 필요합니다" {
		t.Fatalf("ko question title = %q, want 확인이 필요합니다", qKO.Question.Title)
	}

	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/questions", "local", "en", map[string]any{
		"threadId": th.ID, "question": "Proceed?",
	})
	if code != http.StatusCreated {
		t.Fatalf("create question en %d: %s", code, raw)
	}
	var qEN struct {
		Question model.UserQuestion `json:"question"`
	}
	_ = json.Unmarshal(raw, &qEN)
	if qEN.Question.Title != "Confirmation Required" {
		t.Fatalf("en question title = %q, want Confirmation Required", qEN.Question.Title)
	}

	// Default secret request title.
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+th.ID+"/secret-requests", "local", "ko", map[string]any{
		"reason": "Need API key",
	})
	if code != http.StatusCreated {
		t.Fatalf("create secret ko %d: %s", code, raw)
	}
	var secKO struct {
		Question model.UserQuestion `json:"question"`
	}
	_ = json.Unmarshal(raw, &secKO)
	if secKO.Question.Title != "시크릿 입력 요청" {
		t.Fatalf("ko secret title = %q, want 시크릿 입력 요청", secKO.Question.Title)
	}

	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+th.ID+"/secret-requests", "local", "en", map[string]any{
		"reason": "Need API key",
	})
	if code != http.StatusCreated {
		t.Fatalf("create secret en %d: %s", code, raw)
	}
	var secEN struct {
		Question model.UserQuestion `json:"question"`
	}
	_ = json.Unmarshal(raw, &secEN)
	if secEN.Question.Title != "Secret Input Required" {
		t.Fatalf("en secret title = %q, want Secret Input Required", secEN.Question.Title)
	}
}

func TestI18nCompactSummaryExportModelsAndPresets(t *testing.T) {
	srv, st := newI18nTestServer(t, nil)
	proj, err := st.CreateProject(model.Project{MemberID: "local", Name: "Proj", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}

	makeThreadWithMsgs := func() model.Thread {
		th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "CompactTest", Model: "claude/claude-sonnet-5-5"})
		if err != nil {
			t.Fatal(err)
		}
		_, _ = st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: "Implement login"})
		_, _ = st.AppendMessage(model.Message{ThreadID: th.ID, Role: "assistant", Content: "Added OAuth flow"})
		return th
	}

	// Compact in Korean.
	thKO := makeThreadWithMsgs()
	code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thKO.ID+"/compact", "local", "ko", nil)
	if code != http.StatusOK {
		t.Fatalf("compact ko %d: %s", code, raw)
	}
	var cmpKO struct {
		Summary string        `json:"summary"`
		Message model.Message `json:"message"`
	}
	_ = json.Unmarshal(raw, &cmpKO)
	if cmpKO.Message.Content != "컨텍스트 압축됨" {
		t.Fatalf("ko compact marker = %q, want 컨텍스트 압축됨", cmpKO.Message.Content)
	}
	if !strings.Contains(cmpKO.Summary, "## 요청") || !strings.Contains(cmpKO.Summary, "## 결정과 결과") {
		t.Fatalf("ko compact summary missing Korean sections: %q", cmpKO.Summary)
	}

	// Compact in English.
	thEN := makeThreadWithMsgs()
	code, raw = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thEN.ID+"/compact", "local", "en", nil)
	if code != http.StatusOK {
		t.Fatalf("compact en %d: %s", code, raw)
	}
	var cmpEN struct {
		Summary string        `json:"summary"`
		Message model.Message `json:"message"`
	}
	_ = json.Unmarshal(raw, &cmpEN)
	if cmpEN.Message.Content != "Context compacted" {
		t.Fatalf("en compact marker = %q, want Context compacted", cmpEN.Message.Content)
	}
	if !strings.Contains(cmpEN.Summary, "## Requests") || !strings.Contains(cmpEN.Summary, "## Decisions & Outcomes") {
		t.Fatalf("en compact summary missing English sections: %q", cmpEN.Summary)
	}

	// Legacy and bilingual compaction message detection must match both KO and EN.
	for _, content := range []string{
		"[대화 요약]\n## 요청\n- foo",
		"[Conversation Summary]\n## Requests\n- foo",
		"컨텍스트 압축됨",
		"Context compacted",
		"대화 컨텍스트를 압축했습니다.",
		"Conversation context has been compacted.",
	} {
		msg := model.Message{Role: "system", Content: content}
		if !isCompactionMessage(msg) {
			t.Fatalf("isCompactionMessage(%q) = false, want true", content)
		}
	}
	if got := compactSummaryText(model.Message{Role: "system", Content: "[Conversation Summary]\n## Requests\n- foo"}); got != "## Requests\n- foo" {
		t.Fatalf("compactSummaryText(en) = %q", got)
	}

	// Export reflects request language for compaction divider.
	code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/threads/"+thEN.ID+"/export", "local", "en", nil)
	if code != http.StatusOK {
		t.Fatalf("export en %d: %s", code, raw)
	}
	var expEN struct {
		Markdown string `json:"markdown"`
	}
	_ = json.Unmarshal(raw, &expEN)
	if !strings.Contains(expEN.Markdown, "Context compacted") {
		t.Fatalf("en export missing Context compacted: %q", expEN.Markdown)
	}

	// Models endpoint localizes orchestrator detail.
	code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/models", "local", "en", nil)
	if code != http.StatusOK || !strings.Contains(string(raw), "Parallel Workers") {
		t.Fatalf("en models missing Parallel Workers (%d): %s", code, raw)
	}
	code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/models", "local", "ko", nil)
	if code != http.StatusOK || !strings.Contains(string(raw), "병렬 워커") {
		t.Fatalf("ko models missing 병렬 워커 (%d): %s", code, raw)
	}

	// Custom providers endpoint localizes Ollama preset.
	code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/providers", "local", "en", nil)
	if code != http.StatusOK || !strings.Contains(string(raw), "Ollama (Local)") {
		t.Fatalf("en providers missing Ollama (Local) (%d): %s", code, raw)
	}
	code, raw = doI18nReq(t, srv, http.MethodGet, "/v1/code/providers", "local", "ko", nil)
	if code != http.StatusOK || !strings.Contains(string(raw), "Ollama (로컬)") {
		t.Fatalf("ko providers missing Ollama (로컬) (%d): %s", code, raw)
	}
}

func TestI18nPRGuideAndBackgroundPropagation(t *testing.T) {
	failAdapter := &i18nTestAdapter{
		run: func(ctx context.Context, _ harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
			return nil, errors.New("boom")
		},
	}
	srv, st := newI18nTestServer(t, failAdapter)
	proj, err := st.CreateProject(model.Project{MemberID: "bob", Name: "Proj", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{
		ProjectID: proj.ID,
		MemberID:  "bob",
		Title:     "PR Thread",
		Branch:    "feat/i18n",
		LinkedPRs: []model.ThreadLinkedPR{{Number: 42, Repo: "acme/app", State: "open", Watched: true}},
	})
	if err != nil {
		t.Fatal(err)
	}

	// PR Guide in English (also remembers member "bob" as LangEN).
	code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+th.ID+"/pr-guide", "bob", "en", map[string]any{"force": true})
	if code != http.StatusOK {
		t.Fatalf("pr-guide en %d: %s", code, raw)
	}
	var guideEN struct {
		Guide model.ThreadPRGuide `json:"guide"`
	}
	_ = json.Unmarshal(raw, &guideEN)
	if !strings.Contains(guideEN.Guide.Markdown, "## PR Review Guide: PR Thread") || !strings.Contains(guideEN.Guide.Markdown, "### Summary of Changes") {
		t.Fatalf("unexpected en PR guide markdown: %q", guideEN.Guide.Markdown)
	}

	// Background PR merge update uses bob's remembered English language.
	srv.applyPRUpdateToThread(th, prUpdateEvent{Repo: "acme/app", Number: 42, Merged: true, State: "merged"})
	msgs := st.ListMessages(th.ID)
	if len(msgs) == 0 || msgs[len(msgs)-1].Content != "PR #42 was merged; thread archived automatically." {
		t.Fatalf("expected English PR merged system note, got %+v", msgs)
	}

	// Failed turn propagates English language into reply content.
	thFail, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "bob", Title: "FailTest", Model: "claude/claude-sonnet-5-5"})
	if err != nil {
		t.Fatal(err)
	}
	code, _ = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+thFail.ID+"/messages", "bob", "en", map[string]any{
		"prompt": "trigger failure",
	})
	if code != http.StatusBadGateway {
		t.Fatalf("expected 502 on failed turn, got %d", code)
	}
	failMsgs := st.ListMessages(thFail.ID)
	if len(failMsgs) < 2 || failMsgs[len(failMsgs)-1].Content != "Task failed.\n\nboom" {
		t.Fatalf("expected English failed turn reply, got %+v", failMsgs)
	}

	// Restart recovery uses member's remembered English language when crash cap is exceeded.
	thCrash, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "bob", Title: "CrashTest", Model: "claude/claude-sonnet-5-5"})
	if err != nil {
		t.Fatal(err)
	}
	_, _ = st.AppendMessage(model.Message{ThreadID: thCrash.ID, Role: "user", Content: "crashed work"})
	_, _ = st.UpdateThread(thCrash.ID, func(t *model.Thread) {
		t.Status = model.ThreadRunning
		t.ResumeCount = maxCrashAutoResumes
	})
	srv.ResumeInterruptedTurns()
	crashMsgs := st.ListMessages(thCrash.ID)
	if len(crashMsgs) < 2 || !strings.Contains(crashMsgs[len(crashMsgs)-1].Content, "server restarted") {
		t.Fatalf("expected English restart interruption notice, got %+v", crashMsgs)
	}

	// Schedule skipped note uses member's remembered English language.
	ltBusy, ok := srv.reserveTurn(thCrash.ID, srv.langContext("bob"))
	if !ok {
		t.Fatal("failed to reserve busy turn")
	}
	defer srv.releaseTurn(thCrash.ID, ltBusy)
	sc, err := st.CreateSchedule(model.Schedule{
		MemberID:  "bob",
		ProjectID: proj.ID,
		ThreadID:  thCrash.ID,
		Title:     "Hourly",
		Prompt:    "check status",
		RRule:     "FREQ=HOURLY;INTERVAL=1",
		Timezone:  "UTC",
		Enabled:   true,
	})
	if err != nil {
		t.Fatal(err)
	}
	run := srv.startScheduledRun(srv.langContext("bob"), sc, "schedule")
	if run.Status != model.ScheduleRunSkipped || !strings.Contains(run.Note, "previous run is still in progress") {
		t.Fatalf("expected English schedule skip note, got %+v", run)
	}
}

func TestI18nStoppedTurnAndHelpers(t *testing.T) {
	started := make(chan struct{}, 2)
	blockAdapter := &i18nTestAdapter{
		run: func(ctx context.Context, _ harness.TurnRequest, _ harness.EmitFunc) (*harness.TurnResult, error) {
			started <- struct{}{}
			<-ctx.Done()
			return nil, ctx.Err()
		},
	}
	srv, st := newI18nTestServer(t, blockAdapter)
	proj, err := st.CreateProject(model.Project{MemberID: "local", Name: "Proj", WorkspacePath: t.TempDir()})
	if err != nil {
		t.Fatal(err)
	}

	checkStopped := func(langHeader, want string) {
		t.Helper()
		th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "local", Title: "StopTest", Model: "claude/claude-sonnet-5-5"})
		if err != nil {
			t.Fatal(err)
		}
		code, raw := doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+th.ID+"/messages", "local", langHeader, map[string]any{
			"prompt": "long task", "background": true,
		})
		if code != http.StatusAccepted {
			t.Fatalf("send background (%s) %d: %s", langHeader, code, raw)
		}
		select {
		case <-started:
		case <-time.After(3 * time.Second):
			t.Fatal("timed out waiting for turn start")
		}
		code, _ = doI18nReq(t, srv, http.MethodPost, "/v1/code/threads/"+th.ID+"/cancel", "local", langHeader, nil)
		if code != http.StatusOK {
			t.Fatalf("cancel (%s) status=%d", langHeader, code)
		}
		deadline := time.Now().Add(3 * time.Second)
		for time.Now().Before(deadline) {
			msgs := st.ListMessages(th.ID)
			if len(msgs) >= 2 && msgs[len(msgs)-1].Role == "assistant" {
				if msgs[len(msgs)-1].Content != want {
					t.Fatalf("stopped turn (%s) = %q, want %q", langHeader, msgs[len(msgs)-1].Content, want)
				}
				return
			}
			time.Sleep(15 * time.Millisecond)
		}
		t.Fatalf("timed out waiting for stopped reply (%s)", langHeader)
	}

	checkStopped("ko", "작업을 중지했습니다.")
	checkStopped("en", "Task stopped.")

	// Verify agent & harness helper localization directly.
	enCtx := i18n.WithLang(context.Background(), i18n.LangEN)
	koCtx := i18n.WithLang(context.Background(), i18n.LangKO)

	if got := agent.ToolDisplayTitleCtx(enCtx, "mcp__morph__staff_list_inbox", nil); got != "Check inbox" {
		t.Fatalf("en MCP tool title = %q, want Check inbox", got)
	}
	if got := agent.ToolDisplayTitleCtx(koCtx, "mcp__morph__staff_list_inbox", nil); got != "받은 대화 확인" {
		t.Fatalf("ko MCP tool title = %q, want 받은 대화 확인", got)
	}
	if got := harness.PromptWithHistoryCtx(enCtx, "prev", "now"); !strings.HasPrefix(got, "[Previous Conversation]") {
		t.Fatalf("en PromptWithHistoryCtx = %q", got)
	}
	if got := harness.PromptWithHistoryCtx(koCtx, "prev", "now"); !strings.HasPrefix(got, "[이전 대화]") {
		t.Fatalf("ko PromptWithHistoryCtx = %q", got)
	}
}
