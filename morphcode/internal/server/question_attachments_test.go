package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

var questionTestPNG = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0x00, 0x00, 0x00, 0x0d, 'I', 'H', 'D', 'R'}

type questionAttachmentEnv struct {
	srv  *Server
	ts   *httptest.Server
	root string
}

func newQuestionAttachmentEnv(t *testing.T) *questionAttachmentEnv {
	t.Helper()
	dir := t.TempDir()
	st, err := store.NewStore(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	srv := New(st, router.NewProviderStore(), Options{DataRoot: dir})
	ts := httptest.NewServer(srv.Handler())
	t.Cleanup(ts.Close)
	return &questionAttachmentEnv{srv: srv, ts: ts, root: dir}
}

// startQuestion parks a QuestionHandler call (the path every harness uses) and returns its id and result channel.
func (e *questionAttachmentEnv) startQuestion(t *testing.T, threadID, memberID string) (string, <-chan model.QuestionResponse) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	got := make(chan model.QuestionResponse, 1)
	go func() {
		resp, err := e.srv.requestInteractiveQuestion(ctx, harness.UserQuestionRequest{
			ThreadID:  threadID,
			MemberID:  memberID,
			Title:     "Need files",
			Questions: []model.QuestionItem{{ID: "q1", Question: "Attach a screenshot"}},
		})
		if err == nil {
			got <- resp
		}
	}()
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		e.srv.qMu.Lock()
		for id, q := range e.srv.pendingQuestions {
			if q.ThreadID == threadID {
				e.srv.qMu.Unlock()
				return id, got
			}
		}
		e.srv.qMu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatal("pending question did not appear")
	return "", nil
}

func (e *questionAttachmentEnv) answer(t *testing.T, qid, memberID string, body any) (int, []byte) {
	t.Helper()
	raw, _ := json.Marshal(body)
	req, _ := http.NewRequest(http.MethodPost, e.ts.URL+"/v1/code/questions/"+qid+"/answer", bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Morph-Member", memberID)
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	out, _ := io.ReadAll(resp.Body)
	return resp.StatusCode, out
}

func (e *questionAttachmentEnv) isPending(qid string) bool {
	e.srv.qMu.Lock()
	defer e.srv.qMu.Unlock()
	_, ok := e.srv.pendingQuestions[qid]
	return ok
}

func (e *questionAttachmentEnv) stagedFiles(t *testing.T) []string {
	t.Helper()
	var files []string
	_ = filepath.WalkDir(filepath.Join(e.root, "question-attachments"), func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() {
			files = append(files, p)
		}
		return nil
	})
	return files
}

func validQuestionAttachments() []map[string]any {
	return []map[string]any{
		{"name": "../../shot.png", "mimeType": "image/png", "dataBase64": "data:image/png;base64," + base64.StdEncoding.EncodeToString(questionTestPNG), "stagedPath": "/etc/passwd"},
		{"name": "notes.txt", "mimeType": "text/plain", "dataBase64": base64.StdEncoding.EncodeToString([]byte("repro steps\n"))},
	}
}

// An attachment-only answer stages files privately, hands them to the waiting handler, and stores only metadata.
func TestAnswerQuestionWithAttachmentsStagesAndRedacts(t *testing.T) {
	e := newQuestionAttachmentEnv(t)
	qid, got := e.startQuestion(t, "thr-att", "aaron")

	status, body := e.answer(t, qid, "aaron", map[string]any{"action": "accept", "attachments": validQuestionAttachments()})
	if status != http.StatusOK {
		t.Fatalf("status = %d body=%s", status, body)
	}
	for _, leak := range []string{"dataBase64", "stagedPath", e.root, "/etc/passwd", "cmVwcm8"} {
		if strings.Contains(string(body), leak) {
			t.Fatalf("response leaked %q: %s", leak, body)
		}
	}
	var doc struct {
		Question model.UserQuestion `json:"question"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		t.Fatal(err)
	}
	wantSummary := []model.QuestionAttachment{
		{Name: "shot.png", MimeType: "image/png", SizeBytes: int64(len(questionTestPNG))},
		{Name: "notes.txt", MimeType: "text/plain", SizeBytes: int64(len("repro steps\n"))},
	}
	if doc.Question.Status != "answered" || len(doc.Question.Attachments) != 2 {
		t.Fatalf("question = %+v", doc.Question)
	}
	for i, want := range wantSummary {
		if doc.Question.Attachments[i] != want {
			t.Fatalf("summary[%d] = %+v, want %+v", i, doc.Question.Attachments[i], want)
		}
	}

	var resp model.QuestionResponse
	select {
	case resp = <-got:
	case <-time.After(3 * time.Second):
		t.Fatal("QuestionHandler never received the answer")
	}
	if resp.Action != "accept" || len(resp.Attachments) != 2 {
		t.Fatalf("handler response = %+v", resp)
	}
	stageDir := filepath.Join(e.root, "question-attachments")
	for i, want := range [][]byte{questionTestPNG, []byte("repro steps\n")} {
		a := resp.Attachments[i]
		if a.Name != wantSummary[i].Name || a.SizeBytes != wantSummary[i].SizeBytes {
			t.Fatalf("handler attachment %d = %+v", i, a)
		}
		if !strings.HasPrefix(a.StagedPath, stageDir+string(filepath.Separator)) {
			t.Fatalf("staged path %q outside %q", a.StagedPath, stageDir)
		}
		info, err := os.Stat(a.StagedPath)
		if err != nil {
			t.Fatal(err)
		}
		if perm := info.Mode().Perm(); perm != 0o600 {
			t.Fatalf("staged file perm = %o, want 600", perm)
		}
		data, _ := os.ReadFile(a.StagedPath)
		if !bytes.Equal(data, want) {
			t.Fatalf("staged file %d content = %q", i, data)
		}
	}
	if e.isPending(qid) {
		t.Fatal("question should be resolved")
	}
}

func TestAnswerQuestionRejectsInvalidAttachments(t *testing.T) {
	e := newQuestionAttachmentEnv(t)
	qid, got := e.startQuestion(t, "thr-bad", "aaron")

	tooMany := make([]map[string]any, model.MaxQuestionAttachments+1)
	for i := range tooMany {
		tooMany[i] = map[string]any{"name": "a.txt", "mimeType": "text/plain", "dataBase64": "eA=="}
	}
	for name, atts := range map[string]any{
		"bad base64": []map[string]any{{"name": "a.txt", "mimeType": "text/plain", "dataBase64": "!!!nope!!!"}},
		"too many":   tooMany,
	} {
		status, body := e.answer(t, qid, "aaron", map[string]any{"action": "accept", "answers": map[string]any{"q1": []string{"x"}}, "attachments": atts})
		if status != http.StatusBadRequest || !strings.Contains(string(body), `"invalid_attachments"`) {
			t.Fatalf("%s: status=%d body=%s", name, status, body)
		}
		if !e.isPending(qid) {
			t.Fatalf("%s: question must stay pending", name)
		}
	}
	select {
	case resp := <-got:
		t.Fatalf("handler must not be resolved, got %+v", resp)
	case <-time.After(100 * time.Millisecond):
	}
	if files := e.stagedFiles(t); len(files) != 0 {
		t.Fatalf("invalid answers staged files: %v", files)
	}
}

func TestAnswerQuestionCrossMemberLeavesNoStagedFiles(t *testing.T) {
	e := newQuestionAttachmentEnv(t)
	qid, got := e.startQuestion(t, "thr-other", "aaron")

	status, body := e.answer(t, qid, "mallory", map[string]any{"action": "accept", "attachments": validQuestionAttachments()})
	if status != http.StatusNotFound && status != http.StatusForbidden {
		t.Fatalf("status = %d body=%s", status, body)
	}
	if !e.isPending(qid) {
		t.Fatal("question must stay pending for its owner")
	}
	select {
	case resp := <-got:
		t.Fatalf("handler must not be resolved, got %+v", resp)
	case <-time.After(100 * time.Millisecond):
	}
	if files := e.stagedFiles(t); len(files) != 0 {
		t.Fatalf("cross-member answer left staged files: %v", files)
	}
}

// Every harness that returns a QuestionResponse to an agent must forward attachments through the shared note.
func TestQuestionAttachmentsReachAgentConsumers(t *testing.T) {
	for file, needle := range map[string]string{
		"../agent/tools_collab.go":     "model.FormatQuestionAttachmentsNote(resp.Attachments)",
		"../harness/claude_adapter.go": "model.FormatQuestionAttachmentsNote(resp.Attachments)",
		"../harness/adapters.go":       "model.FormatQuestionAttachmentsNote(resp.Attachments)",
		"../harness/agy_acp.go":        "appendAgyAttachmentNote(content, resp.Attachments)",
	} {
		src, err := os.ReadFile(file)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(src), needle) {
			t.Errorf("%s does not serialize attachments via %s", file, needle)
		}
	}
	adaptersSrc, _ := os.ReadFile("../harness/adapters.go")
	agySrc, _ := os.ReadFile("../harness/agy_acp.go")
	if strings.Count(string(adaptersSrc), "appendAgyAttachmentNote(content, resp.Attachments)")+strings.Count(string(agySrc), "appendAgyAttachmentNote(content, resp.Attachments)") < 2 {
		t.Error("agy and codex elicitation answers must both append the attachment note")
	}
}
