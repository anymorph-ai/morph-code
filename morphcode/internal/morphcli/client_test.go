package morphcli

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestNewClientRejectsInvalidScheme(t *testing.T) {
	if _, err := NewClient(Config{BaseURL: "ftp://example.com"}); err == nil {
		t.Fatal("expected error for ftp:// scheme")
	}
}

func TestAPIErrorScrubsToken(t *testing.T) {
	const token = "secret-token-123"
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusUnauthorized)
		_, _ = w.Write([]byte(`{"error":"unauthorized","message":"bad token Bearer ` + token + `"}`))
	}))
	defer srv.Close()
	c, err := NewClient(Config{BaseURL: srv.URL, Token: token})
	if err != nil {
		t.Fatal(err)
	}
	_, err = c.ListProjects(context.Background())
	if err == nil {
		t.Fatal("expected error")
	}
	if strings.Contains(err.Error(), token) {
		t.Fatalf("token leaked in error: %v", err)
	}
	if !strings.Contains(err.Error(), "[redacted]") {
		t.Fatalf("expected redacted marker, got %v", err)
	}
}

func TestSendMessageHeaders(t *testing.T) {
	var gotAuth, gotKey, gotPath string
	var gotBody map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		gotKey = r.Header.Get("X-Morph-Idempotency-Key")
		gotPath = r.URL.Path
		_ = json.NewDecoder(r.Body).Decode(&gotBody)
		_, _ = w.Write([]byte(`{"ok":true}`))
	}))
	defer srv.Close()
	c, err := NewClient(Config{BaseURL: srv.URL, Token: "tok"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := c.SendMessage(context.Background(), "th1", PromptRequest("hi", "m", "high", "key-1")); err != nil {
		t.Fatal(err)
	}
	if gotAuth != "Bearer tok" {
		t.Fatalf("Authorization = %q", gotAuth)
	}
	if gotKey != "key-1" {
		t.Fatalf("X-Morph-Idempotency-Key = %q", gotKey)
	}
	if gotPath != "/v1/code/threads/th1/messages" {
		t.Fatalf("path = %q", gotPath)
	}
	if gotBody["prompt"] != "hi" || gotBody["model"] != "m" || gotBody["reasoningEffort"] != "high" {
		t.Fatalf("body = %v", gotBody)
	}
}

func TestListThreadsFilters(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(`{"threads":[
			{"id":"a","projectId":"p1","title":"Fix Login"},
			{"id":"b","projectId":"p1","title":"Other","branch":"feat/login"},
			{"id":"c","projectId":"p2","title":"Login too"}]}`))
	}))
	defer srv.Close()
	c, _ := NewClient(Config{BaseURL: srv.URL})
	ids := func(projectID, query string) string {
		raw, err := c.ListThreads(context.Background(), projectID, query)
		if err != nil {
			t.Fatal(err)
		}
		var p struct {
			Threads []struct{ ID string } `json:"threads"`
		}
		if err := json.Unmarshal(raw, &p); err != nil {
			t.Fatal(err)
		}
		var out []string
		for _, th := range p.Threads {
			out = append(out, th.ID)
		}
		return strings.Join(out, ",")
	}
	if got := ids("p1", ""); got != "a,b" {
		t.Fatalf("project filter = %q", got)
	}
	if got := ids("", "LOGIN"); got != "a,b,c" {
		t.Fatalf("query filter = %q", got)
	}
	if got := ids("p2", "login"); got != "c" {
		t.Fatalf("combined filter = %q", got)
	}
	if got := ids("p1", "fix"); got != "a" {
		t.Fatalf("title filter = %q", got)
	}
}

func TestBuildOpenURL(t *testing.T) {
	if got := BuildOpenURL("th 1", "", "", "", "", "", "", ""); got != "morph://code/thread/th%201" {
		t.Fatalf("thread url = %q", got)
	}
	got := BuildOpenURL("", "morph", "T", "m", "high", "", "", "hello world")
	if !strings.HasPrefix(got, "morph://code/new?") {
		t.Fatalf("new url = %q", got)
	}
	for _, want := range []string{"project=morph", "title=T", "model=m", "effort=high", "prompt=hello+world"} {
		if !strings.Contains(got, want) {
			t.Fatalf("new url %q missing %q", got, want)
		}
	}
	if strings.Contains(got, "autoSend") || strings.Contains(got, "autoStart") {
		t.Fatalf("new url must not auto-send: %q", got)
	}
	if got := BuildOpenURL("", "", "", "", "", "", "", ""); got != "morph://code/new" {
		t.Fatalf("empty new url = %q", got)
	}
}
