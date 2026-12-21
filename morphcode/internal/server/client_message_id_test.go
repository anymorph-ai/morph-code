package server

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
)

type idemCall struct {
	member  string
	path    string
	body    string
	headers map[string]string
}

func newClientMessageIDHandler(t *testing.T) (http.HandlerFunc, *atomic.Int32, *[]string) {
	t.Helper()
	srv := &Server{idempotency: newIdempotencyCache()}
	var count atomic.Int32
	var bodies []string
	handler := srv.withIdempotency(true, func(w http.ResponseWriter, r *http.Request) {
		n := count.Add(1)
		raw, _ := io.ReadAll(r.Body)
		bodies = append(bodies, string(raw))
		writeJSON(w, http.StatusCreated, map[string]any{"attempt": n})
	})
	return handler, &count, &bodies
}

func doIdem(handler http.HandlerFunc, c idemCall) *httptest.ResponseRecorder {
	path := c.path
	if path == "" {
		path = "/v1/code/threads/t1/messages"
	}
	var body io.Reader
	if c.body != "" {
		body = bytes.NewBufferString(c.body)
	}
	req := httptest.NewRequest(http.MethodPost, path, body)
	member := c.member
	if member == "" {
		member = "aaron"
	}
	req.Header.Set("X-Morph-Member", member)
	for k, v := range c.headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	handler(rec, req)
	return rec
}

func errorOf(t *testing.T, rec *httptest.ResponseRecorder) string {
	t.Helper()
	var payload struct {
		Error string `json:"error"`
	}
	if err := json.Unmarshal(rec.Body.Bytes(), &payload); err != nil {
		t.Fatalf("decode error body %q: %v", rec.Body.String(), err)
	}
	return payload.Error
}

func TestClientMessageIDDeduplicatesAndPreservesBody(t *testing.T) {
	handler, count, bodies := newClientMessageIDHandler(t)
	body := `{"prompt":"hi","clientMessageId":"cm-1"}`
	first := doIdem(handler, idemCall{body: body})
	second := doIdem(handler, idemCall{body: body})
	if count.Load() != 1 || first.Code != http.StatusCreated || second.Body.String() != first.Body.String() {
		t.Fatalf("expected single execution, count=%d first=%d %s second=%s", count.Load(), first.Code, first.Body.String(), second.Body.String())
	}
	if len(*bodies) != 1 || (*bodies)[0] != body {
		t.Fatalf("handler must still read the original body, got %v", *bodies)
	}
}

func TestIdempotencyHeadersBothSupported(t *testing.T) {
	for _, header := range []string{"X-Morph-Idempotency-Key", "Idempotency-Key"} {
		t.Run(header, func(t *testing.T) {
			handler, count, _ := newClientMessageIDHandler(t)
			for i := 0; i < 2; i++ {
				rec := doIdem(handler, idemCall{body: `{"prompt":"hi"}`, headers: map[string]string{header: "k-1"}})
				if rec.Code != http.StatusCreated || rec.Body.String() != `{"attempt":1}` {
					t.Fatalf("call %d: code=%d body=%s", i, rec.Code, rec.Body.String())
				}
			}
			if count.Load() != 1 {
				t.Fatalf("expected 1 execution, got %d", count.Load())
			}
		})
	}
}

func TestIdempotencyMatchingHeaderAndBodyAreAccepted(t *testing.T) {
	handler, count, _ := newClientMessageIDHandler(t)
	headers := map[string]string{"X-Morph-Idempotency-Key": " cm-2 ", "Idempotency-Key": "cm-2"}
	for i := 0; i < 2; i++ {
		rec := doIdem(handler, idemCall{body: `{"clientMessageId":"cm-2"}`, headers: headers})
		if rec.Code != http.StatusCreated {
			t.Fatalf("call %d: code=%d body=%s", i, rec.Code, rec.Body.String())
		}
	}
	// The body-only retry shares the same key as the header-carrying attempt.
	if rec := doIdem(handler, idemCall{body: `{"clientMessageId":"cm-2"}`}); rec.Body.String() != `{"attempt":1}` {
		t.Fatalf("body-only retry should replay, got %s", rec.Body.String())
	}
	if count.Load() != 1 {
		t.Fatalf("expected 1 execution, got %d", count.Load())
	}
}

func TestIdempotencyKeysIsolatedPerThreadAndMember(t *testing.T) {
	handler, count, _ := newClientMessageIDHandler(t)
	body := `{"clientMessageId":"shared"}`
	doIdem(handler, idemCall{body: body, path: "/v1/code/threads/t1/messages"})
	doIdem(handler, idemCall{body: body, path: "/v1/code/threads/t2/messages"})
	doIdem(handler, idemCall{body: body, path: "/v1/code/threads/t1/messages", member: "hyunjae"})
	doIdem(handler, idemCall{body: body, path: "/v1/code/threads/t1/steer"})
	if count.Load() != 4 {
		t.Fatalf("expected per thread/member/route isolation, got %d executions", count.Load())
	}
	doIdem(handler, idemCall{body: body, path: "/v1/code/threads/t2/messages"})
	if count.Load() != 4 {
		t.Fatalf("expected replay within the same thread, got %d executions", count.Load())
	}
}

func TestIdempotencyMismatchFailsExplicitly(t *testing.T) {
	cases := []struct {
		name    string
		body    string
		headers map[string]string
		want    string
	}{
		{"morph header vs body", `{"clientMessageId":"cm-a"}`, map[string]string{"X-Morph-Idempotency-Key": "cm-b"}, errIdempotencyBodyMismatch},
		{"standard header vs body", `{"clientMessageId":"cm-a"}`, map[string]string{"Idempotency-Key": "cm-b"}, errIdempotencyBodyMismatch},
		{"header vs header", `{"prompt":"hi"}`, map[string]string{"X-Morph-Idempotency-Key": "a", "Idempotency-Key": "b"}, errIdempotencyHeadersMismatch},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			handler, count, _ := newClientMessageIDHandler(t)
			rec := doIdem(handler, idemCall{body: tc.body, headers: tc.headers})
			if rec.Code != http.StatusBadRequest || errorOf(t, rec) != tc.want {
				t.Fatalf("code=%d body=%s", rec.Code, rec.Body.String())
			}
			if count.Load() != 0 {
				t.Fatalf("handler must not run on mismatch, got %d", count.Load())
			}
		})
	}
}

func TestIdempotencyRejectsControlCharacters(t *testing.T) {
	cases := []struct {
		name    string
		body    string
		headers map[string]string
	}{
		{"body tab", `{"clientMessageId":"cm\tx"}`, nil},
		{"body newline", `{"clientMessageId":"cm\nx"}`, nil},
		{"body DEL", `{"clientMessageId":"cm\u007fx"}`, nil},
		{"header DEL", `{"prompt":"hi"}`, map[string]string{"Idempotency-Key": "k\x7fx"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			handler, count, _ := newClientMessageIDHandler(t)
			rec := doIdem(handler, idemCall{body: tc.body, headers: tc.headers})
			if rec.Code != http.StatusBadRequest || errorOf(t, rec) != errIdempotencyInvalidKey {
				t.Fatalf("code=%d body=%s", rec.Code, rec.Body.String())
			}
			if count.Load() != 0 {
				t.Fatalf("handler must not run on invalid key, got %d", count.Load())
			}
		})
	}
}

func TestIdempotencyWithoutKeyPassesThrough(t *testing.T) {
	handler, count, _ := newClientMessageIDHandler(t)
	doIdem(handler, idemCall{body: `{"prompt":"hi"}`})
	doIdem(handler, idemCall{body: `not-json`})
	if count.Load() != 2 {
		t.Fatalf("requests without keys must run every time, got %d", count.Load())
	}
}
