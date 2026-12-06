package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// A PTY read can stop inside a multi-byte character. The stream sends each character whole, so Korean output
// longer than one read arrives without replacement characters.
func TestTerminalStreamKeepsMultiByteCharactersWhole(t *testing.T) {
	dir := t.TempDir()
	st, err := store.NewStore(filepath.Join(dir, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	srv := New(st, router.NewProviderStore(), Options{DataRoot: dir})
	ts := httptest.NewServer(srv.Handler())
	defer ts.Close()

	proj, _ := st.CreateProject(model.Project{Name: "pty", WorkspacePath: dir})
	createResp, err := http.Post(ts.URL+"/v1/code/projects/"+proj.ID+"/terminal/sessions", "application/json", bytes.NewBufferString("{\"cols\":80,\"rows\":24}"))
	if err != nil || createResp.StatusCode != http.StatusCreated {
		t.Fatalf("create terminal session failed: %v %v", createResp, err)
	}
	var created struct {
		Session model.TerminalSessionInfo "json:\"session\""
	}
	_ = json.NewDecoder(createResp.Body).Decode(&created)
	_ = createResp.Body.Close()

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	streamReq, _ := http.NewRequestWithContext(ctx, http.MethodGet, ts.URL+"/v1/code/terminal/sessions/"+created.Session.ID+"/stream", nil)
	streamResp, err := http.DefaultClient.Do(streamReq)
	if err != nil {
		t.Fatal(err)
	}
	defer streamResp.Body.Close()

	// 3,000 Hangul syllables are 9,000 bytes, more than two 4,096-byte reads: first one write each, then all in one
	// write. The shell echoes the command line, so the end marker is one only the command's output has.
	input := "{\"data\":\"s=$(for i in $(seq 1 3000); do printf '한'; done); printf '%s' \\\"$s\\\"; echo; printf '%s\\\\n' \\\"$s\\\"; echo KOREAN_$((40+2))_DONE\\n\"}"
	if _, err := http.Post(ts.URL+"/v1/code/terminal/sessions/"+created.Session.ID+"/input", "application/json", bytes.NewBufferString(input)); err != nil {
		t.Fatal(err)
	}

	var output strings.Builder
	sc := bufio.NewScanner(streamResp.Body)
	sc.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for !strings.Contains(output.String(), "KOREAN_42_DONE") && sc.Scan() {
		line, ok := strings.CutPrefix(sc.Text(), "data: ")
		if !ok {
			continue
		}
		var msg struct {
			Data string "json:\"data\""
		}
		if json.Unmarshal([]byte(line), &msg) == nil {
			output.WriteString(msg.Data)
		}
	}
	got := output.String()
	if !strings.Contains(got, "KOREAN_42_DONE") {
		t.Fatalf("the stream ended before the command finished: %q", got[max(0, len(got)-200):])
	}
	if strings.ContainsRune(got, utf8.RuneError) {
		t.Fatalf("output has replacement characters where a read split a character")
	}
	if n := strings.Count(got, "한"); n < 6000 {
		t.Fatalf("expected 6000 whole characters, got %d", n)
	}

	delReq, _ := http.NewRequest(http.MethodDelete, ts.URL+"/v1/code/terminal/sessions/"+created.Session.ID, nil)
	if delResp, err := http.DefaultClient.Do(delReq); err == nil {
		_ = delResp.Body.Close()
	}
}
