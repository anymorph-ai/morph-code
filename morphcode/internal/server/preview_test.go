package server

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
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

func newPreviewTestServer(t *testing.T) (*Server, *store.Store, string) {
	t.Helper()
	tmp := t.TempDir()
	st, err := store.NewStore(filepath.Join(tmp, "state.json"))
	if err != nil {
		t.Fatalf("new store: %v", err)
	}
	srv := New(st, router.NewProviderStore(), Options{
		DataRoot:    tmp,
		APIToken:    "tok",
		HostRuntime: "local-mac-bridge",
		LocalOnly:   true,
	})
	t.Cleanup(func() {
		srv.previews.stopAll()
	})
	return srv, st, tmp
}

func doPreviewReq(t *testing.T, h http.Handler, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var r io.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatal(err)
		}
		r = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, r)
	req.Host = "127.0.0.1:4411"
	req.Header.Set("Authorization", "Bearer tok")
	req.Header.Set("X-Morph-Member", "aaron")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestMorphConfigPreviewValidation(t *testing.T) {
	ws := t.TempDir()
	cfgJSON := `{
		"preview": {
			"defaultPreset": "design",
			"idleTimeoutSeconds": 300,
			"presets": [
				{
					"id": "design",
					"name": "Dashboard Design",
					"cwd": "apps/dashboard",
					"command": "pnpm run dev:design -- --port {{port}}",
					"path": "/w/anymorph/visibility?preview=mock",
					"readyPath": "/",
					"mode": "dev",
					"env": {"ANYMORPH_DESIGN_PREVIEW": "1"}
				}
			]
		}
	}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(cfgJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	cfg, exists, err := loadRepoMorphConfig(ws)
	if err != nil || !exists || cfg.Preview == nil {
		t.Fatalf("loadRepoMorphConfig: exists=%v err=%v cfg=%+v", exists, err, cfg)
	}
	if cfg.Preview.DefaultPreset != "design" || len(cfg.Preview.Presets) != 1 {
		t.Fatalf("unexpected preview config: %+v", cfg.Preview)
	}
	if cfg.Preview.Presets[0].Source != morphConfigScriptSource {
		t.Fatalf("source = %q, want %q", cfg.Preview.Presets[0].Source, morphConfigScriptSource)
	}

	// Escaping cwd must be rejected.
	badJSON := `{"preview":{"presets":[{"name":"Bad","cwd":"../escape","command":"echo hi"}]}}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(badJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, _, err := loadRepoMorphConfig(ws); err == nil {
		t.Fatalf("expected error for escaping cwd")
	}
}

func TestAutoDetectPreviewPresetsMonorepoVite(t *testing.T) {
	ws := t.TempDir()
	appDir := filepath.Join(ws, "apps", "dashboard")
	if err := os.MkdirAll(appDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "pnpm-lock.yaml"), []byte("lockfileVersion: '9.0'\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	pkgJSON := `{
		"name": "@anymorph/dashboard",
		"scripts": {"dev:design": "ANYMORPH_DESIGN_PREVIEW=1 vite", "build": "vite build"},
		"devDependencies": {"vite": "^8.0.0"}
	}`
	if err := os.WriteFile(filepath.Join(appDir, "package.json"), []byte(pkgJSON), 0o600); err != nil {
		t.Fatal(err)
	}

	presets := autoDetectPreviewPresets(ws)
	if len(presets) != 1 {
		t.Fatalf("presets = %+v, want 1", presets)
	}
	if presets[0].Cwd != "apps/dashboard" {
		t.Fatalf("cwd = %q, want apps/dashboard", presets[0].Cwd)
	}
	if !strings.Contains(presets[0].Command, "pnpm run dev:design") || !strings.Contains(presets[0].Command, "{{port}}") {
		t.Fatalf("unexpected command: %q", presets[0].Command)
	}
	if presets[0].BuildCommand != "pnpm run build" {
		t.Fatalf("buildCommand = %q, want pnpm run build", presets[0].BuildCommand)
	}
}

func TestManagedPreviewStaticZeroRAMAndSPAFallback(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	ws := t.TempDir()
	distDir := filepath.Join(ws, "dist")
	if err := os.MkdirAll(distDir, 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(distDir, "index.html"), []byte("<!doctype html><html><body>STATIC-SPA-OK</body></html>"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(distDir, "asset.txt"), []byte("ASSET-OK"), 0o600); err != nil {
		t.Fatal(err)
	}
	morphJSON := `{
		"preview": {
			"presets": [
				{
					"id": "static-app",
					"name": "Static App",
					"mode": "static",
					"buildCommand": "printf built-ok > dist/built.txt",
					"distDir": "dist",
					"path": "/w/demo/visibility"
				}
			]
		}
	}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(morphJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "Web", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}

	h := srv.Handler()
	rec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
		"projectId":   proj.ID,
		"presetId":    "static-app",
		"waitReadyMs": 5000,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("start status=%d body=%s", rec.Code, rec.Body.String())
	}
	var resp model.PreviewStatusResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatal(err)
	}
	if resp.Session == nil || resp.Session.State != "ready" {
		t.Fatalf("expected ready static session, got %+v", resp.Session)
	}
	if resp.Session.PID != 0 {
		t.Fatalf("static mode should leave 0 child PID, got %d", resp.Session.PID)
	}
	if !strings.HasSuffix(resp.Session.URL, "/w/demo/visibility") {
		t.Fatalf("unexpected url: %q", resp.Session.URL)
	}
	// Verify SPA fallback serves index.html on client route and real files on asset path.
	httpResp, err := http.Get(resp.Session.URL)
	if err != nil {
		t.Fatalf("GET preview SPA route: %v", err)
	}
	bodyBytes, _ := io.ReadAll(httpResp.Body)
	_ = httpResp.Body.Close()
	if !strings.Contains(string(bodyBytes), "STATIC-SPA-OK") {
		t.Fatalf("SPA fallback body = %q", string(bodyBytes))
	}

	assetResp, err := http.Get(resp.Session.BaseURL + "/built.txt")
	if err != nil {
		t.Fatalf("GET built artifact: %v", err)
	}
	assetBytes, _ := io.ReadAll(assetResp.Body)
	_ = assetResp.Body.Close()
	if string(assetBytes) != "built-ok" {
		t.Fatalf("built artifact = %q, want built-ok", string(assetBytes))
	}

	// Stop cleans up server.
	stopRec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/stop", map[string]any{"sessionId": resp.Session.ID})
	if stopRec.Code != http.StatusOK {
		t.Fatalf("stop status=%d body=%s", stopRec.Code, stopRec.Body.String())
	}
}

func TestManagedPreviewMultiSessionParallelAndReuse(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)

	makeStaticProject := func(name, marker string) model.Project {
		ws := t.TempDir()
		if err := os.WriteFile(filepath.Join(ws, "index.html"), []byte(marker), 0o600); err != nil {
			t.Fatal(err)
		}
		p, err := st.CreateProject(model.Project{MemberID: "aaron", Name: name, WorkspacePath: ws})
		if err != nil {
			t.Fatal(err)
		}
		return p
	}

	p1 := makeStaticProject("App1", "MARKER-ONE")
	p2 := makeStaticProject("App2", "MARKER-TWO")
	h := srv.Handler()

	// Start p1.
	rec1 := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
		"projectId":   p1.ID,
		"waitReadyMs": 5000,
	})
	if rec1.Code != http.StatusOK {
		t.Fatalf("start p1: %d %s", rec1.Code, rec1.Body.String())
	}
	var r1 model.PreviewStatusResponse
	_ = json.Unmarshal(rec1.Body.Bytes(), &r1)
	if r1.Session == nil || r1.Session.State != "ready" {
		t.Fatalf("p1 not ready: %+v", r1.Session)
	}

	// Re-starting same p1 reuses session id & port (0ms reuse).
	rec1Again := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
		"projectId": p1.ID,
	})
	var r1Again model.PreviewStatusResponse
	_ = json.Unmarshal(rec1Again.Body.Bytes(), &r1Again)
	if r1Again.Session == nil || r1Again.Session.ID != r1.Session.ID || r1Again.Session.Port != r1.Session.Port {
		t.Fatalf("expected reuse of %+v, got %+v", r1.Session, r1Again.Session)
	}

	// Starting p2 runs in parallel alongside p1 (both serve simultaneously with 0 RAM static servers).
	rec2 := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
		"projectId":   p2.ID,
		"waitReadyMs": 5000,
	})
	if rec2.Code != http.StatusOK {
		t.Fatalf("start p2: %d %s", rec2.Code, rec2.Body.String())
	}
	var r2 model.PreviewStatusResponse
	_ = json.Unmarshal(rec2.Body.Bytes(), &r2)
	if r2.Session == nil || r2.Session.State != "ready" || r2.Session.ID == r1.Session.ID {
		t.Fatalf("expected independent session for p2, got %+v", r2.Session)
	}
	if len(r2.Sessions) != 2 {
		t.Fatalf("expected 2 parallel sessions in pool, got %d (%+v)", len(r2.Sessions), r2.Sessions)
	}

	// Both p1 and p2 must serve their own markers concurrently.
	for _, tc := range []struct {
		url, want string
	}{
		{r1.Session.URL, "MARKER-ONE"},
		{r2.Session.URL, "MARKER-TWO"},
	} {
		resp, err := http.Get(tc.url)
		if err != nil {
			t.Fatalf("GET %s: %v", tc.url, err)
		}
		b, _ := io.ReadAll(resp.Body)
		_ = resp.Body.Close()
		if !strings.Contains(string(b), tc.want) {
			t.Fatalf("GET %s = %q, want %q", tc.url, string(b), tc.want)
		}
	}

	// Status for p1 returns p1's own session AND lists both sessions in the pool.
	statusRec := doPreviewReq(t, h, http.MethodGet, fmt.Sprintf("/v1/code/preview/status?projectId=%s", p1.ID), nil)
	var stResp model.PreviewStatusResponse
	_ = json.Unmarshal(statusRec.Body.Bytes(), &stResp)
	if stResp.Session == nil || stResp.Session.ProjectID != p1.ID {
		t.Fatalf("expected p1 Session, got %+v", stResp.Session)
	}
	if len(stResp.Sessions) != 2 {
		t.Fatalf("expected 2 sessions in status, got %d", len(stResp.Sessions))
	}

	// Heartbeat succeeds for each independent session.
	hbRec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/heartbeat", map[string]any{"sessionId": r2.Session.ID, "focused": true})
	if hbRec.Code != http.StatusOK {
		t.Fatalf("heartbeat failed: %d %s", hbRec.Code, hbRec.Body.String())
	}
}

func TestManagedPreviewTieredPoolSleepFocusedProtectionAndAutoWake(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	srv.previews.maxLiveDevSlots = 2

	makeWorktreeThread := func(proj model.Project, title, branch, marker string) model.Thread {
		wt := t.TempDir()
		morphJSON := `{
			"preview": {
				"presets": [
					{
						"id": "py-dev",
						"name": "Tiny Dev",
						"command": "python3 -m http.server {{port}} --bind 127.0.0.1",
						"mode": "dev",
						"readyPath": "/"
					}
				]
			}
		}`
		if err := os.WriteFile(filepath.Join(wt, "morph.json"), []byte(morphJSON), 0o600); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(wt, "index.html"), []byte(marker), 0o600); err != nil {
			t.Fatal(err)
		}
		th, err := st.CreateThread(model.Thread{
			ProjectID:    proj.ID,
			MemberID:     "aaron",
			Title:        title,
			Branch:       branch,
			WorktreePath: wt,
		})
		if err != nil {
			t.Fatal(err)
		}
		return th
	}

	rootWS := t.TempDir()
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "anymorph-monorepo", WorkspacePath: rootWS})
	if err != nil {
		t.Fatal(err)
	}
	thA := makeWorktreeThread(proj, "Site Audit UX", "feat/site-audit", "WORKTREE-A-OK")
	thB := makeWorktreeThread(proj, "Agent Mascot", "feat/agent-mascot", "WORKTREE-B-OK")
	thC := makeWorktreeThread(proj, "Dark Mode Buttons", "feat/dark-buttons", "WORKTREE-C-OK")

	h := srv.Handler()
	startThread := func(th model.Thread) model.PreviewStatusResponse {
		t.Helper()
		rec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
			"projectId":   proj.ID,
			"threadId":    th.ID,
			"presetId":    "py-dev",
			"waitReadyMs": 6000,
		})
		if rec.Code != http.StatusOK {
			t.Fatalf("start %s: %d %s", th.Title, rec.Code, rec.Body.String())
		}
		var out model.PreviewStatusResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
		if out.Session == nil || out.Session.State != "ready" {
			t.Fatalf("%s not ready: %+v", th.Title, out.Session)
		}
		return out
	}

	rA := startThread(thA)
	if rA.Session.Branch != "feat/site-audit" || !rA.Session.Worktree {
		t.Fatalf("expected branch/worktree metadata, got %+v", rA.Session)
	}
	// Mark A as actively focused; B starts then becomes unfocused.
	rB := startThread(thB)
	if rB.LiveDevCount != 2 || rB.MaxLiveDevSlots != 2 {
		t.Fatalf("expected 2/2 live dev slots, got %d/%d", rB.LiveDevCount, rB.MaxLiveDevSlots)
	}
	// Clear B's focused timestamp to simulate a background session while keeping A actively focused.
	if sB := srv.previews.getByID("aaron", rB.Session.ID); sB != nil {
		sB.mu.Lock()
		sB.lastFocusedAt = time.Time{}
		sB.mu.Unlock()
	}
	doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/heartbeat", map[string]any{"sessionId": rA.Session.ID, "focused": true})

	// Starting C (3rd dev server > maxLiveDevSlots=2) must sleep unfocused B (0 MB), NOT focused A!
	rC := startThread(thC)
	if rC.LiveDevCount != 2 {
		t.Fatalf("expected live dev count capped at 2, got %d", rC.LiveDevCount)
	}
	sASnap := srv.previews.getByID("aaron", rA.Session.ID).snapshot(false)
	sBSnap := srv.previews.getByID("aaron", rB.Session.ID).snapshot(false)
	if sASnap.State != "ready" {
		t.Fatalf("focused session A should remain ready, got %+v", sASnap)
	}
	if sBSnap.State != "sleeping" || sBSnap.PID != 0 || sBSnap.RSSBytes != 0 {
		t.Fatalf("unfocused session B should sleep at 0 MB, got %+v", sBSnap)
	}

	// Visiting sleeping B's ORIGINAL stable proxy URL must transparently auto-wake B and return WORKTREE-B-OK!
	respB, err := http.Get(rB.Session.URL)
	if err != nil {
		t.Fatalf("auto-wake GET %s failed: %v", rB.Session.URL, err)
	}
	bodyB, _ := io.ReadAll(respB.Body)
	_ = respB.Body.Close()
	if respB.StatusCode != http.StatusOK || !strings.Contains(string(bodyB), "WORKTREE-B-OK") {
		t.Fatalf("auto-wake response status=%d body=%q", respB.StatusCode, string(bodyB))
	}
	sBSnapAfter := srv.previews.getByID("aaron", rB.Session.ID).snapshot(false)
	if sBSnapAfter.State != "ready" || sBSnapAfter.Port != rB.Session.Port {
		t.Fatalf("woken session B should be ready on original stable port %d, got %+v", rB.Session.Port, sBSnapAfter)
	}

	// Explicit sleepOnly puts C to sleep (0 MB) while leaving B and A untouched.
	sleepRec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/stop", map[string]any{
		"sessionId": rC.Session.ID,
		"sleepOnly": true,
	})
	if sleepRec.Code != http.StatusOK {
		t.Fatalf("sleepOnly failed: %d %s", sleepRec.Code, sleepRec.Body.String())
	}
	if snap := srv.previews.getByID("aaron", rC.Session.ID).snapshot(false); snap.State != "sleeping" || snap.PID != 0 {
		t.Fatalf("expected C sleeping after sleepOnly, got %+v", snap)
	}
}

func TestManagedPreviewWebSocketUpgradePassThrough(t *testing.T) {
	// Spin up a raw loopback upstream server that accepts HTTP 200 on "/" and echoes after Upgrade: websocket.
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	upPort := ln.Addr().(*net.TCPAddr).Port

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				br := bufio.NewReader(c)
				req, err := http.ReadRequest(br)
				if err != nil {
					return
				}
				if isWebSocketUpgrade(req) {
					_, _ = io.WriteString(c, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
					buf := make([]byte, 64)
					if n, err := br.Read(buf); err == nil && n > 0 {
						_, _ = c.Write([]byte("ECHO:" + string(buf[:n])))
					}
					return
				}
				_, _ = io.WriteString(c, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
			}(conn)
		}
	}()

	srv, _, _ := newPreviewTestServer(t)
	proxyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer proxyLn.Close()
	proxyPort := proxyLn.Addr().(*net.TCPAddr).Port

	sess := &managedPreview{
		id:           "prev-ws-test",
		mode:         "dev",
		state:        "ready",
		proxyPort:    proxyPort,
		upstreamPort: upPort,
		baseURL:      fmt.Sprintf("http://127.0.0.1:%d", proxyPort),
		url:          fmt.Sprintf("http://127.0.0.1:%d/", proxyPort),
		idleTimeout:  time.Minute,
	}
	proxySrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			srv.previews.serveProxy(sess, w, r)
		}),
	}
	defer proxySrv.Close()
	go func() { _ = proxySrv.Serve(proxyLn) }()

	// Perform a real WebSocket upgrade handshake and payload round-trip through the stable proxy.
	conn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", proxyPort), 2*time.Second)
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
	_, _ = io.WriteString(conn, fmt.Sprintf("GET /?token=hmr HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n", proxyPort))
	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil || !strings.Contains(statusLine, "101 Switching Protocols") {
		t.Fatalf("expected 101 Switching Protocols, got %q (err=%v)", statusLine, err)
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil || line == "\r\n" {
			break
		}
	}
	_, _ = io.WriteString(conn, "hmr-ping")
	reply := make([]byte, 32)
	n, err := br.Read(reply)
	if err != nil || string(reply[:n]) != "ECHO:hmr-ping" {
		t.Fatalf("expected ECHO:hmr-ping, got %q (err=%v)", string(reply[:n]), err)
	}
}

func TestManagedPreviewDevModeProcessAndCleanup(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	ws := t.TempDir()
	// Minimal real HTTP server in python3 (standard on macOS/Linux) bound to {{port}}.
	morphJSON := `{
		"preview": {
			"presets": [
				{
					"id": "py-dev",
					"name": "Tiny Dev",
					"command": "python3 -m http.server {{port}} --bind 127.0.0.1",
					"mode": "dev",
					"readyPath": "/"
				}
			]
		}
	}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(morphJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "index.html"), []byte("DEV-SERVER-OK"), 0o600); err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "DevApp", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Title: "Design"})
	if err != nil {
		t.Fatal(err)
	}

	h := srv.Handler()
	rec := doPreviewReq(t, h, http.MethodPost, "/v1/code/preview/start", map[string]any{
		"projectId":   proj.ID,
		"threadId":    th.ID,
		"presetId":    "py-dev",
		"waitReadyMs": 6000,
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("start dev: %d %s", rec.Code, rec.Body.String())
	}
	var resp model.PreviewStatusResponse
	_ = json.Unmarshal(rec.Body.Bytes(), &resp)
	if resp.Session == nil || resp.Session.State != "ready" || resp.Session.PID <= 0 {
		t.Fatalf("expected ready dev session with pid, got %+v", resp.Session)
	}

	getResp, err := http.Get(resp.Session.URL)
	if err != nil {
		t.Fatalf("GET dev preview: %v", err)
	}
	bodyBytes, _ := io.ReadAll(getResp.Body)
	_ = getResp.Body.Close()
	if !strings.Contains(string(bodyBytes), "DEV-SERVER-OK") {
		t.Fatalf("dev body = %q", string(bodyBytes))
	}

	// Deleting the thread stops its preview process cleanly.
	delRec := doPreviewReq(t, h, http.MethodDelete, "/v1/code/threads/"+th.ID, nil)
	if delRec.Code != http.StatusOK {
		t.Fatalf("delete thread: %d %s", delRec.Code, delRec.Body.String())
	}
	if cur := srv.previews.current("aaron"); cur != nil {
		t.Fatalf("expected preview stopped on thread delete, still have %+v", cur.snapshot(false))
	}
}

func TestManagedPreviewIdleAutoStopAndErrorState(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	srv.previews.minIdleTimeout = 50 * time.Millisecond

	ws := t.TempDir()
	if err := os.WriteFile(filepath.Join(ws, "index.html"), []byte("IDLE-OK"), 0o600); err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "IdleApp", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}

	sess, err := srv.previews.start(previewStartOptions{
		MemberID:    "aaron",
		ProjectID:   proj.ID,
		WorkDir:     ws,
		Preset:      model.PreviewPreset{ID: "auto:static", Name: "Static", Mode: "static"},
		IdleTimeout: 120 * time.Millisecond,
		WaitReady:   2 * time.Second,
	})
	if err != nil || sess.State != "ready" {
		t.Fatalf("start static for idle test: err=%v sess=%+v", err, sess)
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if srv.previews.current("aaron") == nil {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if srv.previews.current("aaron") != nil {
		t.Fatalf("expected preview to auto-stop after idle timeout")
	}

	// Failing dev command transitions cleanly to error with captured logs.
	errSess, err := srv.previews.start(previewStartOptions{
		MemberID:  "aaron",
		ProjectID: proj.ID,
		WorkDir:   ws,
		Preset:    model.PreviewPreset{ID: "bad", Name: "Bad", Mode: "dev", Command: "echo boom >&2; exit 2"},
		WaitReady: 2 * time.Second,
	})
	if err != nil {
		t.Fatalf("unexpected start error: %v", err)
	}
	if errSess.State != "error" || !strings.Contains(errSess.Logs, "boom") {
		t.Fatalf("expected error state with logs containing boom, got %+v", errSess)
	}
}

func TestWorkerMCPOpenPreviewStartsServerAndBroadcastsStreamEvent(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	ws := t.TempDir()
	morphJSON := `{
		"preview": {
			"defaultPreset": "design-main",
			"presets": [
				{
					"id": "design-main",
					"name": "Dashboard (Design Light)",
					"distDir": "dist",
					"path": "/w/anymorph/visibility?preview=mock",
					"mode": "static"
				},
				{
					"id": "design-system",
					"name": "Design System",
					"distDir": "dist",
					"path": "/design-system",
					"mode": "static"
				}
			]
		}
	}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(morphJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(filepath.Join(ws, "dist"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(ws, "dist", "index.html"), []byte("<!doctype html><h1>ANYMORPH-PREVIEW</h1>"), 0o600); err != nil {
		t.Fatal(err)
	}

	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "anymorph-monorepo", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{MemberID: "aaron", ProjectID: proj.ID, Title: "디자인 확인"})
	if err != nil {
		t.Fatal(err)
	}
	events, _ := srv.subscribe(th.ID)
	defer srv.unsubscribe(th.ID, events)

	callMCP := func(token string, body map[string]any) map[string]any {
		t.Helper()
		raw, _ := json.Marshal(body)
		httpReq := httptest.NewRequest(http.MethodPost, harness.WorkerMCPPath, bytes.NewReader(raw))
		httpReq.Host = "127.0.0.1:4411"
		httpReq.RemoteAddr = "127.0.0.1:54321"
		httpReq.Header.Set("Authorization", "Bearer "+token)
		rec := httptest.NewRecorder()
		srv.Handler().ServeHTTP(rec, httpReq)
		if rec.Code != http.StatusOK {
			t.Fatalf("HTTP %d: %s", rec.Code, rec.Body.String())
		}
		var out map[string]any
		if err := json.Unmarshal(rec.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode MCP reply: %v", err)
		}
		return out
	}

	// Local bridge turn advertises open_preview and starts + broadcasts preview_open.
	req := harness.TurnRequest{
		MemberID:    "aaron",
		ProjectID:   proj.ID,
		ThreadID:    th.ID,
		AccessMode:  model.AccessDefaultPermissions,
		OpenPreview: srv.turnOpenPreview("aaron", proj.ID, th.ID, ws),
	}
	cleanup := srv.attachWorkerMCP(&req)
	defer cleanup()

	list := callMCP(req.WorkerMCPToken, map[string]any{"jsonrpc": "2.0", "id": 1, "method": "tools/list"})
	if raw, _ := json.Marshal(list); !strings.Contains(string(raw), `"name":"`+harness.WorkerOpenPreviewToolName+`"`) {
		t.Fatalf("tools/list must advertise %s when OpenPreview is set: %s", harness.WorkerOpenPreviewToolName, raw)
	}

	res := callMCP(req.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 2, "method": "tools/call",
		"params": map[string]any{"name": harness.WorkerOpenPreviewToolName, "arguments": map[string]any{}},
	})
	result, _ := res["result"].(map[string]any)
	if result == nil || result["isError"] == true {
		t.Fatalf("open_preview failed: %+v", res)
	}
	content, _ := result["content"].([]any)
	firstText, _ := content[0].(map[string]any)["text"].(string)
	var toolPayload struct {
		State            string `json:"state"`
		URL              string `json:"url"`
		PresetID         string `json:"presetId"`
		SidebarOpened    bool   `json:"sidebarOpened"`
		AvailablePresets []any  `json:"availablePresets"`
	}
	if err := json.Unmarshal([]byte(firstText), &toolPayload); err != nil {
		t.Fatalf("decode open_preview output %q: %v", firstText, err)
	}
	if toolPayload.State != "ready" || !toolPayload.SidebarOpened || toolPayload.PresetID != "design-main" {
		t.Fatalf("unexpected open_preview payload: %+v", toolPayload)
	}
	if !strings.HasSuffix(toolPayload.URL, "/w/anymorph/visibility?preview=mock") || len(toolPayload.AvailablePresets) != 2 {
		t.Fatalf("unexpected url/presets: %+v", toolPayload)
	}

	var firstEvent model.StreamEvent
	select {
	case firstEvent = <-events:
	case <-time.After(time.Second):
		t.Fatal("open_preview must broadcast a preview_open stream event")
	}
	if firstEvent.Type != "preview_open" || firstEvent.Preview == nil || firstEvent.Preview.URL != toolPayload.URL || firstEvent.Preview.State != "ready" {
		t.Fatalf("unexpected preview_open event: %+v", firstEvent)
	}

	// Re-calling open_preview with a new route path reuses the same session & port and broadcasts the new URL.
	res2 := callMCP(req.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 3, "method": "tools/call",
		"params": map[string]any{
			"name":      harness.WorkerOpenPreviewToolName,
			"arguments": map[string]any{"path": "/w/anymorph/settings?preview=mock"},
		},
	})
	if r2, _ := res2["result"].(map[string]any); r2 == nil || r2["isError"] == true {
		t.Fatalf("second open_preview failed: %+v", res2)
	}
	select {
	case ev2 := <-events:
		if ev2.Type != "preview_open" || ev2.Preview == nil || ev2.Preview.ID != firstEvent.Preview.ID || !strings.HasSuffix(ev2.Preview.URL, "/w/anymorph/settings?preview=mock") {
			t.Fatalf("expected reused session on new route, got %+v", ev2)
		}
	case <-time.After(time.Second):
		t.Fatal("second open_preview must broadcast updated preview_open event")
	}

	// A turn without OpenPreview (Cloud / subagent) neither advertises nor executes open_preview.
	cloudReq := harness.TurnRequest{MemberID: "aaron", ProjectID: proj.ID, ThreadID: th.ID + "-cloud", AccessMode: model.AccessDefaultPermissions}
	cleanupCloud := srv.attachWorkerMCP(&cloudReq)
	defer cleanupCloud()

	cloudList := callMCP(cloudReq.WorkerMCPToken, map[string]any{"jsonrpc": "2.0", "id": 4, "method": "tools/list"})
	if raw, _ := json.Marshal(cloudList); strings.Contains(string(raw), `"name":"`+harness.WorkerOpenPreviewToolName+`"`) {
		t.Fatalf("tools/list must omit %s when OpenPreview is nil: %s", harness.WorkerOpenPreviewToolName, raw)
	}
	cloudCall := callMCP(cloudReq.WorkerMCPToken, map[string]any{
		"jsonrpc": "2.0", "id": 5, "method": "tools/call",
		"params": map[string]any{"name": harness.WorkerOpenPreviewToolName, "arguments": map[string]any{}},
	})
	if cr, _ := cloudCall["result"].(map[string]any); cr == nil || cr["isError"] != true {
		t.Fatalf("open_preview without hook must fail, got %+v", cloudCall)
	}
}

func TestManagedPreviewFailsFastOnPersistentHTTP500(t *testing.T) {
	srv, st, _ := newPreviewTestServer(t)
	ws := t.TempDir()
	morphJSON := `{
		"preview": {
			"defaultPreset": "broken-500",
			"presets": [
				{
					"id": "broken-500",
					"name": "Broken 500 Server",
					"command": "python3 -c 'import http.server, os\nclass H(http.server.BaseHTTPRequestHandler):\n def do_GET(self):\n  self.send_response(500); self.end_headers(); self.wfile.write(b\"Missing public settings: PUBLIC_API_URL\")\n def log_message(self, *a): pass\nhttp.server.HTTPServer((\"127.0.0.1\", int(os.environ[\"PORT\"])), H).serve_forever()'",
					"mode": "dev"
				}
			]
		}
	}`
	if err := os.WriteFile(filepath.Join(ws, "morph.json"), []byte(morphJSON), 0o600); err != nil {
		t.Fatal(err)
	}
	proj, err := st.CreateProject(model.Project{MemberID: "aaron", Name: "broken", WorkspacePath: ws})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{MemberID: "aaron", ProjectID: proj.ID, Title: "500 test"})
	if err != nil {
		t.Fatal(err)
	}

	start := time.Now()
	open := srv.turnOpenPreview("aaron", proj.ID, th.ID, ws)
	_, err = open.Call(context.Background(), json.RawMessage(`{}`))
	elapsed := time.Since(start)
	if err == nil {
		t.Fatal("expected persistent HTTP 500 server to fail")
	}
	if !strings.Contains(err.Error(), "HTTP 500") || !strings.Contains(err.Error(), "Missing public settings") {
		t.Fatalf("expected HTTP 500 error snippet, got %v", err)
	}
	if elapsed > 10*time.Second {
		t.Fatalf("expected fast fail on persistent HTTP 500, took %s", elapsed)
	}
}
