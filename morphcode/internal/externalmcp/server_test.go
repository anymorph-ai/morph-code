package externalmcp

import (
	"bufio"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/morphcli"
)

type rpcLine struct {
	ID     json.RawMessage `json:"id"`
	Result json.RawMessage `json:"result"`
	Error  *rpcError       `json:"error"`
}

func serve(t *testing.T, s *Server, input string) []rpcLine {
	t.Helper()
	var out strings.Builder
	if err := s.Serve(context.Background(), strings.NewReader(input), &out); err != nil {
		t.Fatal(err)
	}
	var lines []rpcLine
	sc := bufio.NewScanner(strings.NewReader(out.String()))
	for sc.Scan() {
		var l rpcLine
		if err := json.Unmarshal(sc.Bytes(), &l); err != nil {
			t.Fatalf("non-JSON output line %q: %v", sc.Text(), err)
		}
		lines = append(lines, l)
	}
	return lines
}

func toolNames(t *testing.T, raw json.RawMessage) []string {
	t.Helper()
	var p struct {
		Tools []struct{ Name string } `json:"tools"`
	}
	if err := json.Unmarshal(raw, &p); err != nil {
		t.Fatal(err)
	}
	var names []string
	for _, tool := range p.Tools {
		names = append(names, tool.Name)
	}
	return names
}

func newClient(t *testing.T, url string) *morphcli.Client {
	t.Helper()
	c, err := morphcli.NewClient(morphcli.Config{BaseURL: url})
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestHandshakeAndToolsList(t *testing.T) {
	input := `{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"ping"}
{"jsonrpc":"2.0","id":3,"method":"tools/list"}
`
	full := serve(t, New(newClient(t, "http://127.0.0.1:1"), Options{}), input)
	if len(full) != 3 {
		t.Fatalf("expected 3 responses (no reply to notification), got %d", len(full))
	}
	if string(full[0].ID) != "1" || !strings.Contains(string(full[0].Result), ProtocolVersion) {
		t.Fatalf("initialize = %s", full[0].Result)
	}
	if string(full[1].ID) != "2" || full[1].Error != nil {
		t.Fatalf("ping = %+v", full[1])
	}
	if names := toolNames(t, full[2].Result); len(names) != 11 {
		t.Fatalf("full tools = %v", names)
	}

	ro := serve(t, New(newClient(t, "http://127.0.0.1:1"), Options{ReadOnly: true}), input)
	names := toolNames(t, ro[2].Result)
	for _, n := range names {
		if def, _ := findTool(n); def.Mutating {
			t.Fatalf("read-only exposes write tool %s", n)
		}
	}
	if len(names) != 6 {
		t.Fatalf("read-only tools = %v", names)
	}
}

func TestReadOnlyBlocksSendPrompt(t *testing.T) {
	var hits int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		atomic.AddInt32(&hits, 1)
		_, _ = w.Write([]byte(`{}`))
	}))
	defer srv.Close()
	input := `{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"morph_send_prompt","arguments":{"threadId":"t","prompt":"hi"}}}` + "\n"
	lines := serve(t, New(newClient(t, srv.URL), Options{ReadOnly: true}), input)
	var res struct {
		IsError bool                    `json:"isError"`
		Content []struct{ Text string } `json:"content"`
	}
	if err := json.Unmarshal(lines[0].Result, &res); err != nil {
		t.Fatal(err)
	}
	if !res.IsError || !strings.Contains(res.Content[0].Text, "read-only") {
		t.Fatalf("expected read-only tool error, got %s", lines[0].Result)
	}
	if atomic.LoadInt32(&hits) != 0 {
		t.Fatalf("HTTP server was called %d times", hits)
	}
}

func TestListProjectsProxies(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/v1/code/projects" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(`{"projects":[{"id":"morph"}]}`))
	}))
	defer srv.Close()
	input := `{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"morph_list_projects","arguments":{}}}` + "\n"
	lines := serve(t, New(newClient(t, srv.URL), Options{}), input)
	var res struct {
		IsError bool                    `json:"isError"`
		Content []struct{ Text string } `json:"content"`
	}
	if err := json.Unmarshal(lines[0].Result, &res); err != nil {
		t.Fatal(err)
	}
	if res.IsError || !strings.Contains(res.Content[0].Text, `"id":"morph"`) {
		t.Fatalf("unexpected result %s", lines[0].Result)
	}
}

func TestRenderMCPConfigJSONNeverEmbedsToken(t *testing.T) {
	t.Setenv("MORPH_CODE_TOKEN", "live-secret-value")
	out, err := RenderMCPConfigJSON("morph", true)
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(out, "live-secret-value") {
		t.Fatalf("config leaks token: %s", out)
	}
	if !strings.Contains(out, `"${MORPH_CODE_TOKEN}"`) || !strings.Contains(out, `"--read-only"`) {
		t.Fatalf("unexpected config: %s", out)
	}
}
