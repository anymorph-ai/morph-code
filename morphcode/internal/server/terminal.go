package server

import (
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"os/exec"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	maxTerminalScrollback = 128 * 1024
	maxTerminalSessions   = 24
	terminalIdleTTL       = 30 * time.Minute
	// defaultTerminalDetachTTL is how long a session stays open with no client streaming it. The app streams its
	// session for as long as it shows it, so a session nobody streams was left by an app that quit or lost its
	// connection.
	defaultTerminalDetachTTL = 2 * time.Minute
)

type terminalStreamMsg struct {
	Type     string `json:"type"` // ready, output, exit
	Data     string `json:"data,omitempty"`
	ExitCode *int   `json:"exitCode,omitempty"`
}

// terminalSub is one client streaming a session. Output waits in pending until that client's stream sends it, so a
// client that falls behind gets it in fewer, larger events instead of losing some.
type terminalSub struct {
	pending  []byte
	exited   bool
	exitCode *int
	// wake tells the client's stream that output or the exit arrived.
	wake chan struct{}
}

func (sub *terminalSub) signal() {
	select {
	case sub.wake <- struct{}{}:
	default:
	}
}

type ptySession struct {
	id        string
	memberID  string
	projectID string
	threadID  string
	cwd       string
	shell     string
	createdAt string

	cmd  *exec.Cmd
	ptmx *os.File

	mu         sync.Mutex
	cols       int
	rows       int
	scrollback []byte
	subs       map[*terminalSub]struct{}
	running    bool
	exitCode   *int
	lastActive time.Time
	closed     bool
	// detachTimer closes the session once no client has streamed it for detachTTL. A client that subscribes
	// stops it, and the last one to leave starts it again.
	detachTimer *time.Timer
	detachTTL   time.Duration
}

func (p *ptySession) info() model.TerminalSessionInfo {
	p.mu.Lock()
	defer p.mu.Unlock()
	return model.TerminalSessionInfo{
		ID:        p.id,
		ProjectID: p.projectID,
		ThreadID:  p.threadID,
		Cwd:       p.cwd,
		Shell:     p.shell,
		Cols:      p.cols,
		Rows:      p.rows,
		Running:   p.running,
		ExitCode:  p.exitCode,
		CreatedAt: p.createdAt,
	}
}

func (p *ptySession) readLoop() {
	buf := make([]byte, 4096)
	// The start of a character the last read stopped inside, which goes out with the rest of it.
	var partial []byte
	for {
		n, err := p.ptmx.Read(buf)
		if n > 0 {
			chunk := append(partial, buf[:n]...)
			whole := completeUTF8(chunk)
			partial = append([]byte(nil), chunk[whole:]...)
			if whole > 0 {
				p.appendAndBroadcast(chunk[:whole])
			}
		}
		if err != nil {
			// The PTY closes when the shell exits.
			if len(partial) > 0 {
				p.appendAndBroadcast(partial)
			}
			break
		}
	}
	exitCode := 0
	if waitErr := p.cmd.Wait(); waitErr != nil {
		if exitErr, ok := waitErr.(*exec.ExitError); ok {
			exitCode = exitErr.ExitCode()
		} else {
			exitCode = 1
		}
	}
	p.mu.Lock()
	p.running = false
	p.exitCode = &exitCode
	for sub := range p.subs {
		sub.exited = true
		sub.exitCode = &exitCode
		sub.signal()
	}
	p.mu.Unlock()
}

func (p *ptySession) appendAndBroadcast(chunk []byte) {
	p.mu.Lock()
	p.lastActive = time.Now()
	p.scrollback = keepLast(append(p.scrollback, chunk...), maxTerminalScrollback)
	for sub := range p.subs {
		sub.pending = keepLast(append(sub.pending, chunk...), maxTerminalScrollback)
		sub.signal()
	}
	p.mu.Unlock()
}

// completeUTF8 is the length of b up to the end of the last character it holds whole. A read can stop inside a
// character, and the rest of it comes with the next read.
func completeUTF8(b []byte) int {
	for i := len(b) - 1; i >= 0 && i >= len(b)-utf8.UTFMax; i-- {
		if utf8.RuneStart(b[i]) {
			if utf8.FullRune(b[i:]) {
				return len(b)
			}
			return i
		}
	}
	return len(b)
}

// keepLast is b, or a copy of its last n bytes from the first whole character on when b is longer.
func keepLast(b []byte, n int) []byte {
	if len(b) <= n {
		return b
	}
	cut := len(b) - n
	for cut < len(b) && !utf8.RuneStart(b[cut]) {
		cut++
	}
	return append([]byte(nil), b[cut:]...)
}

func (p *ptySession) subscribe() (*terminalSub, string, bool, *int) {
	sub := &terminalSub{wake: make(chan struct{}, 1)}
	p.mu.Lock()
	defer p.mu.Unlock()
	p.lastActive = time.Now()
	p.subs[sub] = struct{}{}
	p.detachTimer.Stop()
	return sub, string(p.scrollback), p.running, p.exitCode
}

// take hands over the output sub has not sent yet, and whether the shell exited with which code.
func (p *ptySession) take(sub *terminalSub) ([]byte, bool, *int) {
	p.mu.Lock()
	defer p.mu.Unlock()
	out := sub.pending
	sub.pending = nil
	return out, sub.exited, sub.exitCode
}

func (p *ptySession) unsubscribe(sub *terminalSub) {
	p.mu.Lock()
	delete(p.subs, sub)
	if len(p.subs) == 0 {
		p.detachTimer.Reset(p.detachTTL)
	}
	p.mu.Unlock()
}

func (p *ptySession) writeInput(data string) error {
	p.mu.Lock()
	p.lastActive = time.Now()
	closed := p.closed || !p.running
	ptmx := p.ptmx
	p.mu.Unlock()
	if closed || ptmx == nil {
		return fmt.Errorf("terminal session closed")
	}
	_, err := ptmx.Write([]byte(data))
	return err
}

func (p *ptySession) resize(cols, rows int) error {
	p.mu.Lock()
	if cols > 0 {
		p.cols = cols
	}
	if rows > 0 {
		p.rows = rows
	}
	p.lastActive = time.Now()
	ptmx := p.ptmx
	closed := p.closed
	p.mu.Unlock()
	if closed || ptmx == nil {
		return nil
	}
	return setPTYSize(ptmx, cols, rows)
}

func (p *ptySession) close() {
	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return
	}
	p.closed = true
	p.running = false
	ptmx := p.ptmx
	cmd := p.cmd
	p.mu.Unlock()
	if cmd != nil && cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
	if ptmx != nil {
		_ = ptmx.Close()
	}
}

func defaultInteractiveShell() string {
	if sh := strings.TrimSpace(os.Getenv("SHELL")); sh != "" {
		if _, err := os.Stat(sh); err == nil {
			return sh
		}
	}
	for _, candidate := range []string{"/bin/zsh", "/bin/bash", "/bin/sh"} {
		if _, err := os.Stat(candidate); err == nil {
			return candidate
		}
	}
	return "/bin/sh"
}

func (s *Server) pruneTerminalSessionsLocked() {
	now := time.Now()
	for id, sess := range s.termSessions {
		sess.mu.Lock()
		stale := !sess.running && now.Sub(sess.lastActive) > 5*time.Minute
		idle := now.Sub(sess.lastActive) > terminalIdleTTL
		sess.mu.Unlock()
		if stale || idle {
			sess.close()
			delete(s.termSessions, id)
		}
	}
}

func (s *Server) handleCreateTerminalSession(w http.ResponseWriter, r *http.Request) {
	projectID := r.PathValue("id")
	var body struct {
		ThreadID string `json:"threadId"`
		Cols     int    `json:"cols"`
		Rows     int    `json:"rows"`
	}
	_ = json.NewDecoder(r.Body).Decode(&body)

	workDir, ok := s.resolveProjectWorkDir(r, projectID, body.ThreadID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	// A project folder moved or deleted on disk would fail the shell's start with a raw chdir error.
	if info, err := os.Stat(workDir); err != nil || !info.IsDir() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "folder_not_found"})
		return
	}
	cols := body.Cols
	if cols <= 0 {
		cols = 100
	}
	rows := body.Rows
	if rows <= 0 {
		rows = 28
	}

	shell := defaultInteractiveShell()
	cmd := exec.Command(shell)
	cmd.Dir = workDir
	env := append(harness.SanitizeChildEnv(os.Environ()),
		"TERM=xterm-256color",
		"COLORTERM=truecolor",
		"CLICOLOR=1",
	)
	hasLocale := false
	for _, kv := range env {
		if strings.HasPrefix(kv, "LANG=") || strings.HasPrefix(kv, "LC_ALL=") || strings.HasPrefix(kv, "LC_CTYPE=") {
			if _, val, ok := strings.Cut(kv, "="); ok && strings.TrimSpace(val) != "" {
				hasLocale = true
				break
			}
		}
	}
	if !hasLocale {
		env = append(env, "LANG=en_US.UTF-8")
	}
	cmd.Env = env
	ptmx, err := startCommandWithPTY(cmd, cols, rows)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	id := fmt.Sprintf("term-%d-%d", time.Now().UnixNano(), s.seq.Add(1))
	sess := &ptySession{
		id:         id,
		memberID:   memberFromReq(r),
		projectID:  projectID,
		threadID:   strings.TrimSpace(body.ThreadID),
		cwd:        workDir,
		shell:      shell,
		createdAt:  time.Now().UTC().Format(time.RFC3339),
		cmd:        cmd,
		ptmx:       ptmx,
		cols:       cols,
		rows:       rows,
		subs:       make(map[*terminalSub]struct{}),
		running:    true,
		lastActive: time.Now(),
		detachTTL:  s.terminalDetachTTL,
	}
	// The app subscribes right after it creates a session. One it never streams closes like a session it left.
	sess.detachTimer = time.AfterFunc(sess.detachTTL, func() { s.closeDetachedTerminalSession(id) })

	s.termMu.Lock()
	s.pruneTerminalSessionsLocked()
	if len(s.termSessions) >= maxTerminalSessions {
		// Evict oldest inactive session to keep memory bounded.
		var oldestID string
		var oldestTime time.Time
		for sid, existing := range s.termSessions {
			existing.mu.Lock()
			t := existing.lastActive
			existing.mu.Unlock()
			if oldestID == "" || t.Before(oldestTime) {
				oldestID = sid
				oldestTime = t
			}
		}
		if oldestID != "" {
			s.termSessions[oldestID].close()
			delete(s.termSessions, oldestID)
		}
	}
	s.termSessions[id] = sess
	s.termMu.Unlock()

	go sess.readLoop()
	writeJSON(w, http.StatusCreated, map[string]any{"session": sess.info()})
}

// closeDetachedTerminalSession closes a session and its shell when no client has streamed it for its detach TTL.
// A client that subscribed in the meantime keeps it open.
func (s *Server) closeDetachedTerminalSession(id string) {
	s.termMu.Lock()
	sess, ok := s.termSessions[id]
	if ok {
		sess.mu.Lock()
		ok = len(sess.subs) == 0
		sess.mu.Unlock()
	}
	if ok {
		delete(s.termSessions, id)
	}
	s.termMu.Unlock()
	if ok {
		sess.close()
	}
}

func (s *Server) lookupTerminalSession(r *http.Request, id string) (*ptySession, bool) {
	memberID := memberFromReq(r)
	s.termMu.Lock()
	sess, ok := s.termSessions[id]
	s.termMu.Unlock()
	if !ok || !ownedBy(sess.memberID, memberID) {
		return nil, false
	}
	return sess, true
}

func (s *Server) handleStreamTerminalSession(w http.ResponseWriter, r *http.Request) {
	sess, ok := s.lookupTerminalSession(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "terminal_not_found"})
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")

	sub, scrollback, running, exitCode := sess.subscribe()
	defer sess.unsubscribe(sub)

	send := func(msg terminalStreamMsg) {
		raw, _ := json.Marshal(msg)
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", msg.Type, string(raw))
		flusher.Flush()
	}

	send(terminalStreamMsg{Type: "ready", Data: scrollback, ExitCode: exitCode})
	if !running && exitCode != nil {
		send(terminalStreamMsg{Type: "exit", ExitCode: exitCode})
		return
	}

	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-sub.wake:
			output, exited, code := sess.take(sub)
			if len(output) > 0 {
				send(terminalStreamMsg{Type: "output", Data: string(output)})
			}
			if exited {
				send(terminalStreamMsg{Type: "exit", ExitCode: code})
				return
			}
		case <-ticker.C:
			_, _ = fmt.Fprint(w, "event: ping\ndata: {}\n\n")
			flusher.Flush()
		}
	}
}

func (s *Server) handleTerminalInput(w http.ResponseWriter, r *http.Request) {
	sess, ok := s.lookupTerminalSession(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "terminal_not_found"})
		return
	}
	var body struct {
		Data string `json:"data"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	if err := sess.writeInput(body.Data); err != nil {
		writeJSON(w, http.StatusGone, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) handleTerminalResize(w http.ResponseWriter, r *http.Request) {
	sess, ok := s.lookupTerminalSession(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "terminal_not_found"})
		return
	}
	var body struct {
		Cols int `json:"cols"`
		Rows int `json:"rows"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	_ = sess.resize(body.Cols, body.Rows)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "session": sess.info()})
}

func (s *Server) handleCloseTerminalSession(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	sess, ok := s.lookupTerminalSession(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "terminal_not_found"})
		return
	}
	sess.close()
	s.termMu.Lock()
	delete(s.termSessions, id)
	s.termMu.Unlock()
	writeJSON(w, http.StatusOK, map[string]any{"ok": true})
}

func (s *Server) stopThreadTerminals(threadID string) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return
	}
	s.termMu.Lock()
	var toClose []*ptySession
	for id, sess := range s.termSessions {
		if sess.threadID == threadID {
			toClose = append(toClose, sess)
			delete(s.termSessions, id)
		}
	}
	s.termMu.Unlock()
	for _, sess := range toClose {
		sess.close()
	}
}
