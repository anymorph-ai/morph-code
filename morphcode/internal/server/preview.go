package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultPreviewMaxLiveDevSlots = 3
	defaultPreviewIdleTimeout     = 5 * time.Minute
	minPreviewIdleTimeout         = 30 * time.Second
	maxPreviewIdleTimeout         = 2 * time.Hour
	maxPreviewLogBytes            = 64 * 1024
	previewReadinessTimeout       = 120 * time.Second
	preview5xxFailThreshold       = 25
	previewBuildTimeout           = 3 * time.Minute
	previewStartWaitDefault       = 1500 * time.Millisecond
	previewAgentStartWait         = 8 * time.Second
	previewStartWaitMax           = 10 * time.Second
	previewWakeTimeout            = 60 * time.Second
	previewFocusWindow            = 90 * time.Second
	previewBodyMaxBytes           = 16 * 1024
)

var (
	ansiEscapePattern = regexp.MustCompile(`\x1b\[[0-9;?]*[ -/]*[@-~]`)
	localURLPattern   = regexp.MustCompile(`https?://(?:localhost|127\.0\.0\.1|0\.0\.0\.0|\[::1\]):(\d+)(/[^\s"'<>)]*)?`)
)

// previewManager runs a lightweight multi-session preview pool:
//   - Each session owns a permanent loopback reverse-proxy listener (~10 KB RAM) so its URL never breaks.
//   - Up to maxLiveDevSlots (default 3) Node/Vite dev servers run concurrently with live HMR.
//   - Idle or overflow dev sessions auto-sleep (killing their child process tree to 0 MB RAM) while
//     keeping their proxy port alive, and transparently wake in ~1s on the next HTTP/WebSocket visit.
//   - Static sessions serve built files directly from Go (~0 MB RAM) and do not consume dev slots.
type previewManager struct {
	opMu            sync.Mutex
	mu              sync.Mutex
	sessions        map[string]*managedPreview
	seq             int64
	maxLiveDevSlots int
	minIdleTimeout  time.Duration
}

type previewRun struct {
	ctx          context.Context
	cancel       context.CancelFunc
	readyCh      chan struct{}
	readyOnce    sync.Once
	doneCh       chan struct{}
	doneOnce     sync.Once
	upstreamPort int
}

func newPreviewRun(upstreamPort int) *previewRun {
	ctx, cancel := context.WithCancel(context.Background())
	return &previewRun{
		ctx:          ctx,
		cancel:       cancel,
		readyCh:      make(chan struct{}),
		doneCh:       make(chan struct{}),
		upstreamPort: upstreamPort,
	}
}

func (r *previewRun) markReadyOnce() {
	r.readyOnce.Do(func() { close(r.readyCh) })
}

func (r *previewRun) markDoneOnce() {
	r.doneOnce.Do(func() { close(r.doneCh) })
}

type managedPreview struct {
	id          string
	memberID    string
	projectID   string
	threadID    string
	branch      string
	worktree    bool
	workDir     string
	cwd         string
	preset      model.PreviewPreset
	presetID    string
	presetName  string
	mode        string // "dev" or "static"
	path        string
	readyPath   string
	idleTimeout time.Duration
	startedAt   time.Time
	proxyPort   int
	proxySrv    *http.Server

	mu             sync.Mutex
	state          string // "starting", "building", "ready", "sleeping", "error", "stopped"
	url            string
	baseURL        string
	upstreamPort   int
	pid            int
	readyAt        time.Time
	lastActivityAt time.Time
	lastFocusedAt  time.Time
	errMsg         string
	logs           *previewLogBuffer
	idleTimer      *time.Timer
	staticHandler  http.Handler
	projectEnv     map[string]string
	activeRun      *previewRun
	stopped        bool
}

type previewLogBuffer struct {
	mu   sync.Mutex
	buf  []byte
	max  int
	onLn func(string)
	tail string
}

func newPreviewLogBuffer(maxBytes int, onLine func(string)) *previewLogBuffer {
	return &previewLogBuffer{max: maxBytes, onLn: onLine}
}

func (b *previewLogBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	b.buf = append(b.buf, p...)
	if len(b.buf) > b.max {
		b.buf = append([]byte(nil), b.buf[len(b.buf)-b.max:]...)
	}
	var lines []string
	if b.onLn != nil {
		combined := b.tail + string(p)
		parts := strings.Split(combined, "\n")
		b.tail = parts[len(parts)-1]
		if len(b.tail) > 4096 {
			b.tail = b.tail[len(b.tail)-4096:]
		}
		lines = parts[:len(parts)-1]
	}
	b.mu.Unlock()
	if b.onLn != nil {
		for _, ln := range lines {
			b.onLn(ln)
		}
	}
	return len(p), nil
}

func (b *previewLogBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return string(b.buf)
}

func newPreviewManager() *previewManager {
	return &previewManager{
		sessions:        make(map[string]*managedPreview),
		maxLiveDevSlots: defaultPreviewMaxLiveDevSlots,
	}
}

func (m *previewManager) maxDevSlots() int {
	if m.maxLiveDevSlots > 0 {
		return m.maxLiveDevSlots
	}
	return defaultPreviewMaxLiveDevSlots
}

func (p *managedPreview) snapshot(includeLogs bool) model.PreviewSession {
	p.mu.Lock()
	snap := model.PreviewSession{
		ID:                 p.id,
		ProjectID:          p.projectID,
		ThreadID:           p.threadID,
		Branch:             p.branch,
		Worktree:           p.worktree,
		Cwd:                p.cwd,
		PresetID:           p.presetID,
		PresetName:         p.presetName,
		Mode:               p.mode,
		State:              p.state,
		URL:                p.url,
		BaseURL:            p.baseURL,
		Path:               p.path,
		Port:               p.proxyPort,
		PID:                p.pid,
		IdleTimeoutSeconds: int(p.idleTimeout.Seconds()),
		StartedAt:          p.startedAt.UTC().Format(time.RFC3339),
		LastActivityAt:     p.lastActivityAt.UTC().Format(time.RFC3339),
		Error:              p.errMsg,
	}
	if !p.readyAt.IsZero() {
		snap.ReadyAt = p.readyAt.UTC().Format(time.RFC3339)
	}
	pid := p.pid
	state := p.state
	p.mu.Unlock()

	if includeLogs && p.logs != nil {
		snap.Logs = p.logs.String()
	}
	if pid > 0 && (state == "starting" || state == "building" || state == "ready") {
		snap.RSSBytes = measureProcessGroupRSSBytes(pid)
	}
	return snap
}

func (p *managedPreview) touch(focused bool) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.stopped {
		return
	}
	now := time.Now()
	p.lastActivityAt = now
	if focused {
		p.lastFocusedAt = now
	}
	if p.idleTimer != nil && p.state != "sleeping" {
		p.idleTimer.Reset(p.idleTimeout)
	}
}

// sleep terminates the child dev process tree (reclaiming 100% of Node/Vite RAM) while keeping
// the session's stable Go proxy port alive so the next HTTP/WebSocket visit wakes it automatically.
func (p *managedPreview) sleep() bool {
	p.mu.Lock()
	if p.stopped || p.mode != "dev" {
		p.mu.Unlock()
		return false
	}
	if p.state == "sleeping" {
		p.mu.Unlock()
		return true
	}
	if p.idleTimer != nil {
		p.idleTimer.Stop()
		p.idleTimer = nil
	}
	run := p.activeRun
	p.activeRun = nil
	pid := p.pid
	p.pid = 0
	p.upstreamPort = 0
	p.state = "sleeping"
	p.errMsg = ""
	p.mu.Unlock()

	if run != nil {
		run.cancel()
		run.markReadyOnce()
		run.markDoneOnce()
	}
	if pid > 0 {
		killPreviewProcessGroup(pid)
	}
	return true
}

func (p *managedPreview) stop() {
	p.mu.Lock()
	if p.stopped {
		p.mu.Unlock()
		return
	}
	p.stopped = true
	if p.state != "error" {
		p.state = "stopped"
	}
	if p.idleTimer != nil {
		p.idleTimer.Stop()
		p.idleTimer = nil
	}
	run := p.activeRun
	p.activeRun = nil
	pid := p.pid
	p.pid = 0
	p.upstreamPort = 0
	p.staticHandler = nil
	proxySrv := p.proxySrv
	p.proxySrv = nil
	p.mu.Unlock()

	if run != nil {
		run.cancel()
		run.markReadyOnce()
		run.markDoneOnce()
	}
	if proxySrv != nil {
		ctx, c := context.WithTimeout(context.Background(), 2*time.Second)
		_ = proxySrv.Shutdown(ctx)
		c()
	}
	if pid > 0 {
		killPreviewProcessGroup(pid)
	}
}

func (m *previewManager) stopSession(memberID, sessionID string) bool {
	m.opMu.Lock()
	defer m.opMu.Unlock()
	return m.stopSessionUnderOpLock(memberID, sessionID)
}

func (m *previewManager) stopSessionUnderOpLock(memberID, sessionID string) bool {
	m.mu.Lock()
	var targets []*managedPreview
	if sessionID != "" {
		if s, ok := m.sessions[sessionID]; ok && (memberID == "" || s.memberID == "" || s.memberID == memberID) {
			delete(m.sessions, sessionID)
			targets = append(targets, s)
		}
	} else {
		for id, s := range m.sessions {
			if memberID == "" || s.memberID == "" || s.memberID == memberID {
				delete(m.sessions, id)
				targets = append(targets, s)
			}
		}
	}
	m.mu.Unlock()

	for _, s := range targets {
		s.stop()
	}
	return len(targets) > 0
}

func (m *previewManager) sleepSession(memberID, sessionID string) bool {
	m.opMu.Lock()
	defer m.opMu.Unlock()
	m.mu.Lock()
	s := m.sessions[sessionID]
	m.mu.Unlock()
	if s == nil || (memberID != "" && s.memberID != "" && s.memberID != memberID) {
		return false
	}
	return s.sleep()
}

func (m *previewManager) stopAll() {
	_ = m.stopSession("", "")
}

func (m *previewManager) stopForThread(threadID string) {
	if strings.TrimSpace(threadID) == "" {
		return
	}
	m.opMu.Lock()
	defer m.opMu.Unlock()
	m.mu.Lock()
	var targets []*managedPreview
	for id, s := range m.sessions {
		s.mu.Lock()
		matches := s.threadID == threadID
		s.mu.Unlock()
		if matches {
			delete(m.sessions, id)
			targets = append(targets, s)
		}
	}
	m.mu.Unlock()
	for _, s := range targets {
		s.stop()
	}
}

func (m *previewManager) stopForWorkDir(workDir string) {
	clean := filepath.Clean(strings.TrimSpace(workDir))
	if clean == "" || clean == "." {
		return
	}
	m.opMu.Lock()
	defer m.opMu.Unlock()
	m.mu.Lock()
	var targets []*managedPreview
	for id, s := range m.sessions {
		if filepath.Clean(s.workDir) == clean {
			delete(m.sessions, id)
			targets = append(targets, s)
		}
	}
	m.mu.Unlock()
	for _, s := range targets {
		s.stop()
	}
}

func (m *previewManager) list(memberID string) []*managedPreview {
	m.mu.Lock()
	out := make([]*managedPreview, 0, len(m.sessions))
	for _, s := range m.sessions {
		if memberID != "" && s.memberID != "" && s.memberID != memberID {
			continue
		}
		out = append(out, s)
	}
	m.mu.Unlock()
	sort.Slice(out, func(i, j int) bool {
		out[i].mu.Lock()
		si, ti := out[i].state, out[i].lastActivityAt
		out[i].mu.Unlock()
		out[j].mu.Lock()
		sj, tj := out[j].state, out[j].lastActivityAt
		out[j].mu.Unlock()
		liveI := si == "ready" || si == "starting" || si == "building"
		liveJ := sj == "ready" || sj == "starting" || sj == "building"
		if liveI != liveJ {
			return liveI
		}
		return ti.After(tj)
	})
	return out
}

func (m *previewManager) getByID(memberID, sessionID string) *managedPreview {
	if sessionID == "" {
		return nil
	}
	m.mu.Lock()
	s := m.sessions[sessionID]
	m.mu.Unlock()
	if s == nil || (memberID != "" && s.memberID != "" && s.memberID != memberID) {
		return nil
	}
	return s
}

func (m *previewManager) current(memberID string) *managedPreview {
	all := m.list(memberID)
	if len(all) == 0 {
		return nil
	}
	return all[0]
}

func (m *previewManager) findForScope(memberID, projectID, threadID, workDir string) *managedPreview {
	all := m.list(memberID)
	cleanWD := ""
	if strings.TrimSpace(workDir) != "" {
		cleanWD = filepath.Clean(workDir)
	}
	if threadID != "" {
		for _, s := range all {
			s.mu.Lock()
			match := s.threadID == threadID && (projectID == "" || s.projectID == projectID)
			s.mu.Unlock()
			if match {
				return s
			}
		}
	}
	if cleanWD != "" {
		for _, s := range all {
			s.mu.Lock()
			match := filepath.Clean(s.workDir) == cleanWD && (projectID == "" || s.projectID == projectID) && (threadID == "" || s.threadID == "" || s.threadID == threadID)
			s.mu.Unlock()
			if match {
				return s
			}
		}
	}
	if projectID != "" && threadID == "" {
		for _, s := range all {
			s.mu.Lock()
			match := s.projectID == projectID
			s.mu.Unlock()
			if match {
				return s
			}
		}
	}
	return nil
}

func (m *previewManager) poolStats(memberID string, includeLogsForID string) (sessions []model.PreviewSession, liveDevCount int, maxSlots int, totalRSS int64) {
	all := m.list(memberID)
	sessions = make([]model.PreviewSession, 0, len(all))
	for _, s := range all {
		snap := s.snapshot(includeLogsForID != "" && s.id == includeLogsForID)
		sessions = append(sessions, snap)
		if snap.Mode == "dev" && (snap.State == "starting" || snap.State == "building" || snap.State == "ready") {
			liveDevCount++
		}
		totalRSS += snap.RSSBytes
	}
	return sessions, liveDevCount, m.maxDevSlots(), totalRSS
}

func (m *previewManager) heartbeat(memberID, sessionID string, focused bool) (*model.PreviewSession, bool) {
	var target *managedPreview
	if sessionID != "" {
		target = m.getByID(memberID, sessionID)
	} else {
		target = m.current(memberID)
	}
	if target == nil {
		return nil, false
	}
	target.touch(focused)
	snap := target.snapshot(false)
	return &snap, true
}

func (m *previewManager) allocatePort() (int, error) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0, err
	}
	port := ln.Addr().(*net.TCPAddr).Port
	_ = ln.Close()
	return port, nil
}

// ensureDevSlotUnderOpLock enforces maxLiveDevSlots by putting the least-recently-used unfocused
// dev session to sleep (0 MB RAM, keeping its stable proxy port alive for instant auto-wake).
func (m *previewManager) ensureDevSlotUnderOpLock(excludeID string) {
	maxSlots := m.maxDevSlots()
	for {
		m.mu.Lock()
		var liveDevs []*managedPreview
		for _, s := range m.sessions {
			if s.id == excludeID || s.mode != "dev" {
				continue
			}
			s.mu.Lock()
			isLive := !s.stopped && (s.state == "starting" || s.state == "building" || s.state == "ready")
			s.mu.Unlock()
			if isLive {
				liveDevs = append(liveDevs, s)
			}
		}
		m.mu.Unlock()

		if len(liveDevs) < maxSlots {
			return
		}

		now := time.Now()
		var victim *managedPreview
		var victimFocused bool
		var victimTime time.Time
		for _, cand := range liveDevs {
			cand.mu.Lock()
			focused := !cand.lastFocusedAt.IsZero() && now.Sub(cand.lastFocusedAt) < previewFocusWindow
			t := cand.lastActivityAt
			if focused && cand.lastFocusedAt.After(t) {
				t = cand.lastFocusedAt
			}
			cand.mu.Unlock()
			if victim == nil {
				victim, victimFocused, victimTime = cand, focused, t
				continue
			}
			// Prefer sleeping an unfocused/background session over an actively viewed one.
			if victimFocused && !focused {
				victim, victimFocused, victimTime = cand, focused, t
				continue
			}
			if victimFocused == focused && t.Before(victimTime) {
				victim, victimFocused, victimTime = cand, focused, t
			}
		}
		if victim == nil {
			return
		}
		victim.sleep()
	}
}

type previewStartOptions struct {
	MemberID     string
	ProjectID    string
	ThreadID     string
	Branch       string
	Worktree     bool
	WorkDir      string
	Preset       model.PreviewPreset
	Mode         string
	PathOverride string
	ForceRestart bool
	IdleTimeout  time.Duration
	WaitReady    time.Duration
	ProjectEnv   map[string]string
	Focused      bool
}

func (m *previewManager) start(opts previewStartOptions) (model.PreviewSession, error) {
	m.opMu.Lock()

	mode := strings.ToLower(strings.TrimSpace(opts.Mode))
	if mode == "" {
		mode = strings.ToLower(strings.TrimSpace(opts.Preset.Mode))
	}
	if mode == "" {
		mode = "dev"
	}
	if mode != "dev" && mode != "static" {
		m.opMu.Unlock()
		return model.PreviewSession{}, fmt.Errorf("invalid preview mode %q", mode)
	}

	cwd := opts.WorkDir
	if rel := strings.TrimSpace(opts.Preset.Cwd); rel != "" {
		cwd = filepath.Join(opts.WorkDir, filepath.FromSlash(rel))
	}
	cleanWorkDir := filepath.Clean(opts.WorkDir)
	cleanCwd := filepath.Clean(cwd)
	if cleanCwd != cleanWorkDir && !strings.HasPrefix(cleanCwd, cleanWorkDir+string(filepath.Separator)) {
		m.opMu.Unlock()
		return model.PreviewSession{}, errors.New("preview cwd escapes workspace")
	}
	if info, err := os.Stat(cleanCwd); err != nil || !info.IsDir() {
		m.opMu.Unlock()
		return model.PreviewSession{}, fmt.Errorf("preview directory not found: %s", cleanCwd)
	}

	routePath := strings.TrimSpace(opts.PathOverride)
	if routePath == "" {
		routePath = strings.TrimSpace(opts.Preset.Path)
	}
	if routePath != "" && !strings.HasPrefix(routePath, "/") {
		routePath = "/" + routePath
	}
	readyPath := strings.TrimSpace(opts.Preset.ReadyPath)
	if readyPath == "" {
		readyPath = "/"
	}

	idleTimeout := opts.IdleTimeout
	if idleTimeout <= 0 && opts.Preset.IdleTimeoutSeconds > 0 {
		idleTimeout = time.Duration(opts.Preset.IdleTimeoutSeconds) * time.Second
	}
	if idleTimeout <= 0 {
		idleTimeout = defaultPreviewIdleTimeout
	}
	minIdle := m.minIdleTimeout
	if minIdle <= 0 {
		minIdle = minPreviewIdleTimeout
	}
	if idleTimeout < minIdle {
		idleTimeout = minIdle
	}
	if idleTimeout > maxPreviewIdleTimeout {
		idleTimeout = maxPreviewIdleTimeout
	}

	// Look for an existing session for this exact workspace/thread/preset/mode (fast reuse or wake on same stable URL).
	var exactMatch *managedPreview
	var sameScopeOthers []*managedPreview
	m.mu.Lock()
	for _, s := range m.sessions {
		if s.memberID != opts.MemberID {
			continue
		}
		sameScope := (opts.ThreadID != "" && s.threadID == opts.ThreadID) ||
			(opts.ThreadID == "" && filepath.Clean(s.workDir) == cleanWorkDir)
		if filepath.Clean(s.cwd) == cleanCwd && s.presetID == opts.Preset.ID && s.mode == mode &&
			(opts.ThreadID == "" || s.threadID == "" || s.threadID == opts.ThreadID) {
			exactMatch = s
		} else if sameScope {
			sameScopeOthers = append(sameScopeOthers, s)
		}
	}
	m.mu.Unlock()

	// Fast reuse when already live, or transparent wake when sleeping on the same stable proxy port.
	if exactMatch != nil && !opts.ForceRestart {
		exactMatch.mu.Lock()
		state := exactMatch.state
		stopped := exactMatch.stopped
		if !stopped && (state == "starting" || state == "building" || state == "ready") {
			if opts.ProjectID != "" {
				exactMatch.projectID = opts.ProjectID
			}
			if opts.ThreadID != "" {
				exactMatch.threadID = opts.ThreadID
			}
			if opts.Branch != "" {
				exactMatch.branch = opts.Branch
			}
			exactMatch.worktree = exactMatch.worktree || opts.Worktree
			if routePath != "" && exactMatch.baseURL != "" {
				exactMatch.path = routePath
				exactMatch.url = exactMatch.baseURL + routePath
			}
			exactMatch.mu.Unlock()
			exactMatch.touch(opts.Focused)
			m.opMu.Unlock()
			return exactMatch.snapshot(false), nil
		}
		if !stopped && state == "sleeping" && mode == "dev" {
			if opts.ProjectID != "" {
				exactMatch.projectID = opts.ProjectID
			}
			if opts.ThreadID != "" {
				exactMatch.threadID = opts.ThreadID
			}
			if opts.Branch != "" {
				exactMatch.branch = opts.Branch
			}
			if routePath != "" && exactMatch.baseURL != "" {
				exactMatch.path = routePath
				exactMatch.url = exactMatch.baseURL + routePath
			}
			exactMatch.projectEnv = opts.ProjectEnv
			exactMatch.preset = opts.Preset
			exactMatch.mu.Unlock()
			run, err := m.launchDevRunUnderOpLock(exactMatch, opts.Focused)
			m.opMu.Unlock()
			if err != nil {
				return model.PreviewSession{}, err
			}
			m.waitForRun(run, opts.WaitReady)
			return exactMatch.snapshot(true), nil
		}
		exactMatch.mu.Unlock()
		// Dead/errored previous session for this exact slot: tear down before creating a clean one.
		m.stopSessionUnderOpLock(opts.MemberID, exactMatch.id)
	} else if exactMatch != nil && opts.ForceRestart {
		m.stopSessionUnderOpLock(opts.MemberID, exactMatch.id)
	}

	// Switching preset or mode within the SAME thread/workspace replaces only that scope's session.
	for _, other := range sameScopeOthers {
		m.stopSessionUnderOpLock(opts.MemberID, other.id)
	}

	// Enforce bounded live dev slots (default 3) by sleeping the LRU unfocused dev session to 0 MB.
	if mode == "dev" {
		m.ensureDevSlotUnderOpLock("")
	}

	proxyLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		m.opMu.Unlock()
		return model.PreviewSession{}, fmt.Errorf("bind preview proxy port: %w", err)
	}
	proxyPort := proxyLn.Addr().(*net.TCPAddr).Port

	m.mu.Lock()
	m.seq++
	id := fmt.Sprintf("prev-%d-%d", time.Now().UnixNano(), m.seq)
	m.mu.Unlock()

	now := time.Now()
	baseURL := fmt.Sprintf("http://127.0.0.1:%d", proxyPort)
	initialURL := baseURL + routePath
	initialState := "starting"
	if mode == "static" && strings.TrimSpace(opts.Preset.BuildCommand) != "" {
		initialState = "building"
	}

	sess := &managedPreview{
		id:             id,
		memberID:       opts.MemberID,
		projectID:      opts.ProjectID,
		threadID:       opts.ThreadID,
		branch:         strings.TrimSpace(opts.Branch),
		worktree:       opts.Worktree,
		workDir:        cleanWorkDir,
		cwd:            cleanCwd,
		preset:         opts.Preset,
		presetID:       opts.Preset.ID,
		presetName:     opts.Preset.Name,
		mode:           mode,
		path:           routePath,
		readyPath:      readyPath,
		idleTimeout:    idleTimeout,
		startedAt:      now,
		proxyPort:      proxyPort,
		state:          initialState,
		url:            initialURL,
		baseURL:        baseURL,
		lastActivityAt: now,
		projectEnv:     opts.ProjectEnv,
	}
	if opts.Focused {
		sess.lastFocusedAt = now
	}

	sess.logs = newPreviewLogBuffer(maxPreviewLogBytes, func(line string) {
		sess.observeLogLine(line)
	})
	sess.proxySrv = &http.Server{
		Handler:           http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) { m.serveProxy(sess, w, r) }),
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func(srv *http.Server, ln net.Listener) {
		_ = srv.Serve(ln)
	}(sess.proxySrv, proxyLn)

	m.mu.Lock()
	m.sessions[id] = sess
	m.mu.Unlock()

	var run *previewRun
	if mode == "static" {
		run = m.launchStaticRunUnderOpLock(sess)
	} else {
		var launchErr error
		run, launchErr = m.launchDevRunUnderOpLock(sess, opts.Focused)
		if launchErr != nil {
			m.stopSessionUnderOpLock(opts.MemberID, id)
			m.opMu.Unlock()
			return model.PreviewSession{}, launchErr
		}
	}
	m.opMu.Unlock()

	m.waitForRun(run, opts.WaitReady)
	return sess.snapshot(true), nil
}

func (m *previewManager) waitForRun(run *previewRun, wait time.Duration) {
	if run == nil {
		return
	}
	if wait <= 0 {
		wait = previewStartWaitDefault
	}
	if wait > previewStartWaitMax {
		wait = previewStartWaitMax
	}
	select {
	case <-run.readyCh:
	case <-run.doneCh:
	case <-time.After(wait):
	}
}

func (m *previewManager) launchDevRunUnderOpLock(sess *managedPreview, focused bool) (*previewRun, error) {
	m.ensureDevSlotUnderOpLock(sess.id)
	upstreamPort, err := m.allocatePort()
	if err != nil {
		return nil, fmt.Errorf("allocate preview upstream port: %w", err)
	}
	run := newPreviewRun(upstreamPort)
	now := time.Now()

	sess.mu.Lock()
	if sess.stopped {
		sess.mu.Unlock()
		run.cancel()
		return nil, errors.New("preview session was stopped")
	}
	if sess.idleTimer != nil {
		sess.idleTimer.Stop()
	}
	sess.activeRun = run
	sess.upstreamPort = upstreamPort
	sess.pid = 0
	sess.state = "starting"
	sess.errMsg = ""
	sess.lastActivityAt = now
	if focused {
		sess.lastFocusedAt = now
	}
	preset := sess.preset
	projEnv := sess.projectEnv
	idleTimeout := sess.idleTimeout
	id := sess.id
	sess.idleTimer = time.AfterFunc(idleTimeout, func() {
		// Dev sessions auto-sleep on idle (0 MB RAM) while keeping their stable proxy URL alive.
		m.sleepSession("", id)
	})
	sess.mu.Unlock()

	env := buildPreviewEnv(upstreamPort, preset.Env, projEnv)
	go m.runDevPreview(run, sess, preset, env)
	return run, nil
}

func (m *previewManager) launchStaticRunUnderOpLock(sess *managedPreview) *previewRun {
	run := newPreviewRun(0)
	sess.mu.Lock()
	if sess.idleTimer != nil {
		sess.idleTimer.Stop()
	}
	sess.activeRun = run
	preset := sess.preset
	projEnv := sess.projectEnv
	idleTimeout := sess.idleTimeout
	id := sess.id
	sess.idleTimer = time.AfterFunc(idleTimeout, func() {
		m.stopSession("", id)
	})
	sess.mu.Unlock()

	env := buildPreviewEnv(sess.proxyPort, preset.Env, projEnv)
	go m.runStaticPreview(run, sess, preset, env)
	return run
}

// wake transparently brings a sleeping dev session back to ready when a request arrives at its stable proxy port.
func (m *previewManager) wake(ctx context.Context, sess *managedPreview) error {
	m.opMu.Lock()
	sess.mu.Lock()
	if sess.stopped {
		sess.mu.Unlock()
		m.opMu.Unlock()
		return errors.New("preview session stopped")
	}
	if sess.state == "ready" {
		sess.mu.Unlock()
		m.opMu.Unlock()
		return nil
	}
	var run *previewRun
	if sess.state == "sleeping" {
		sess.mu.Unlock()
		var err error
		run, err = m.launchDevRunUnderOpLock(sess, true)
		m.opMu.Unlock()
		if err != nil {
			return err
		}
	} else {
		run = sess.activeRun
		sess.mu.Unlock()
		m.opMu.Unlock()
	}
	if run == nil {
		return nil
	}
	timer := time.NewTimer(previewWakeTimeout)
	defer timer.Stop()
	select {
	case <-run.readyCh:
		return nil
	case <-run.doneCh:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return errors.New("timed out waking preview server")
	}
}

func (m *previewManager) serveProxy(sess *managedPreview, w http.ResponseWriter, r *http.Request) {
	sess.mu.Lock()
	stopped := sess.stopped
	mode := sess.mode
	state := sess.state
	staticH := sess.staticHandler
	upstreamPort := sess.upstreamPort
	errMsg := sess.errMsg
	run := sess.activeRun
	sess.mu.Unlock()

	if stopped {
		http.Error(w, "Preview server is stopped.", http.StatusServiceUnavailable)
		return
	}

	if mode == "static" {
		if (state == "starting" || state == "building") && run != nil {
			timer := time.NewTimer(previewWakeTimeout)
			select {
			case <-run.readyCh:
			case <-run.doneCh:
			case <-r.Context().Done():
				timer.Stop()
				return
			case <-timer.C:
			}
			timer.Stop()
			sess.mu.Lock()
			state = sess.state
			staticH = sess.staticHandler
			errMsg = sess.errMsg
			sess.mu.Unlock()
		}
		if staticH == nil || state != "ready" {
			if errMsg == "" {
				errMsg = "Static preview is not ready."
			}
			http.Error(w, errMsg, http.StatusBadGateway)
			return
		}
		sess.touch(true)
		staticH.ServeHTTP(w, r)
		return
	}

	// Dev mode: transparently wake sleeping sessions or wait for an in-flight startup.
	if state == "sleeping" || state == "starting" || state == "building" {
		if err := m.wake(r.Context(), sess); err != nil {
			http.Error(w, fmt.Sprintf("Preview wake failed: %v", err), http.StatusBadGateway)
			return
		}
		sess.mu.Lock()
		state = sess.state
		upstreamPort = sess.upstreamPort
		errMsg = sess.errMsg
		sess.mu.Unlock()
	}

	if state != "ready" || upstreamPort <= 0 {
		if errMsg == "" {
			errMsg = "Preview dev server is not ready."
		}
		http.Error(w, errMsg, http.StatusBadGateway)
		return
	}

	sess.touch(true)

	if isWebSocketUpgrade(r) {
		proxyWebSocket(w, r, upstreamPort)
		return
	}

	targetURL := &url.URL{
		Scheme: "http",
		Host:   fmt.Sprintf("127.0.0.1:%d", upstreamPort),
	}
	rp := httputil.NewSingleHostReverseProxy(targetURL)
	rp.FlushInterval = -1
	rp.ErrorHandler = func(rw http.ResponseWriter, _ *http.Request, err error) {
		http.Error(rw, fmt.Sprintf("Preview upstream error: %v", err), http.StatusBadGateway)
	}
	rp.ServeHTTP(w, r)
}

func isWebSocketUpgrade(r *http.Request) bool {
	return strings.EqualFold(strings.TrimSpace(r.Header.Get("Upgrade")), "websocket") &&
		strings.Contains(strings.ToLower(r.Header.Get("Connection")), "upgrade")
}

func proxyWebSocket(w http.ResponseWriter, r *http.Request, upstreamPort int) {
	hj, ok := w.(http.Hijacker)
	if !ok {
		http.Error(w, "WebSocket hijacking unsupported", http.StatusInternalServerError)
		return
	}
	upstreamAddr := fmt.Sprintf("127.0.0.1:%d", upstreamPort)
	upstreamConn, err := net.DialTimeout("tcp", upstreamAddr, 5*time.Second)
	if err != nil {
		http.Error(w, fmt.Sprintf("Preview WebSocket dial failed: %v", err), http.StatusBadGateway)
		return
	}
	clientConn, bufRW, err := hj.Hijack()
	if err != nil {
		_ = upstreamConn.Close()
		return
	}
	defer func() {
		_ = upstreamConn.Close()
		_ = clientConn.Close()
	}()

	outReq := r.Clone(r.Context())
	outReq.Host = upstreamAddr
	if err := outReq.Write(upstreamConn); err != nil {
		return
	}
	if n := bufRW.Reader.Buffered(); n > 0 {
		buffered := make([]byte, n)
		if _, err := io.ReadFull(bufRW.Reader, buffered); err == nil {
			_, _ = upstreamConn.Write(buffered)
		}
	}

	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(upstreamConn, clientConn)
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(clientConn, upstreamConn)
		done <- struct{}{}
	}()
	<-done
}

func (p *managedPreview) observeLogLine(line string) {
	if p.mode != "dev" {
		return
	}
	cleaned := ansiEscapePattern.ReplaceAllString(line, "")
	matches := localURLPattern.FindStringSubmatch(cleaned)
	if len(matches) < 2 {
		return
	}
	detectedPort, err := strconv.Atoi(matches[1])
	if err != nil || detectedPort <= 0 || detectedPort > 65535 {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.stopped || p.state == "sleeping" || p.upstreamPort == detectedPort || detectedPort == p.proxyPort {
		return
	}
	// Update only the internal upstream port; the client-facing proxy URL stays stable forever.
	p.upstreamPort = detectedPort
}

func (m *previewManager) runDevPreview(run *previewRun, sess *managedPreview, preset model.PreviewPreset, env []string) {
	defer run.markDoneOnce()
	defer run.markReadyOnce()

	cmdStr := strings.ReplaceAll(strings.TrimSpace(preset.Command), "{{port}}", strconv.Itoa(run.upstreamPort))
	if cmdStr == "" {
		sess.failRun(run, "preview command is empty")
		return
	}

	cmd := exec.Command("sh", "-c", cmdStr)
	cmd.Dir = sess.cwd
	cmd.Env = env
	cmd.Stdout = sess.logs
	cmd.Stderr = sess.logs
	configurePreviewCmd(cmd)

	if err := cmd.Start(); err != nil {
		sess.failRun(run, fmt.Sprintf("failed to start preview: %v", err))
		return
	}

	sess.mu.Lock()
	if sess.stopped || sess.activeRun != run {
		sess.mu.Unlock()
		killPreviewProcessGroup(cmd.Process.Pid)
		_ = cmd.Wait()
		return
	}
	sess.pid = cmd.Process.Pid
	sess.mu.Unlock()

	waitDone := make(chan error, 1)
	go func() {
		waitDone <- cmd.Wait()
	}()

	go m.pollReadiness(run, sess)

	select {
	case <-run.ctx.Done():
		killPreviewProcessGroup(cmd.Process.Pid)
		<-waitDone
	case err := <-waitDone:
		sess.mu.Lock()
		isCurrent := !sess.stopped && sess.activeRun == run
		if isCurrent {
			sess.pid = 0
			if err != nil {
				sess.state = "error"
				sess.errMsg = fmt.Sprintf("preview server exited: %v", err)
			} else {
				sess.state = "stopped"
			}
		}
		sess.mu.Unlock()
	}
}

func (m *previewManager) runStaticPreview(run *previewRun, sess *managedPreview, preset model.PreviewPreset, env []string) {
	defer run.markDoneOnce()
	defer run.markReadyOnce()

	if buildCmdStr := strings.TrimSpace(preset.BuildCommand); buildCmdStr != "" {
		buildCtx, cancelBuild := context.WithTimeout(run.ctx, previewBuildTimeout)
		cmd := exec.Command("sh", "-c", buildCmdStr)
		cmd.Dir = sess.cwd
		cmd.Env = env
		cmd.Stdout = sess.logs
		cmd.Stderr = sess.logs
		configurePreviewCmd(cmd)

		if err := cmd.Start(); err != nil {
			cancelBuild()
			sess.failRun(run, fmt.Sprintf("failed to start static build: %v", err))
			return
		}
		sess.mu.Lock()
		if sess.stopped || sess.activeRun != run {
			sess.mu.Unlock()
			cancelBuild()
			killPreviewProcessGroup(cmd.Process.Pid)
			_ = cmd.Wait()
			return
		}
		sess.pid = cmd.Process.Pid
		sess.mu.Unlock()

		done := make(chan error, 1)
		go func() { done <- cmd.Wait() }()

		var buildErr error
		select {
		case <-buildCtx.Done():
			killPreviewProcessGroup(cmd.Process.Pid)
			<-done
			buildErr = buildCtx.Err()
		case buildErr = <-done:
		}
		cancelBuild()

		sess.mu.Lock()
		isCurrent := !sess.stopped && sess.activeRun == run
		if isCurrent {
			sess.pid = 0
		}
		sess.mu.Unlock()
		if !isCurrent {
			return
		}
		if buildErr != nil {
			sess.failRun(run, fmt.Sprintf("static build failed: %v", buildErr))
			return
		}
	}

	distRel := strings.TrimSpace(preset.DistDir)
	distDir := sess.cwd
	if distRel != "" {
		distDir = filepath.Join(sess.cwd, filepath.FromSlash(distRel))
	} else if info, err := os.Stat(filepath.Join(sess.cwd, "dist")); err == nil && info.IsDir() {
		distDir = filepath.Join(sess.cwd, "dist")
	}
	cleanDist := filepath.Clean(distDir)
	if cleanDist != sess.workDir && !strings.HasPrefix(cleanDist, sess.workDir+string(filepath.Separator)) {
		sess.failRun(run, "static distDir escapes workspace")
		return
	}
	if info, err := os.Stat(cleanDist); err != nil || !info.IsDir() {
		sess.failRun(run, fmt.Sprintf("static output directory not found: %s", cleanDist))
		return
	}

	handler := newStaticSPAHandler(cleanDist)
	sess.mu.Lock()
	if sess.stopped || sess.activeRun != run {
		sess.mu.Unlock()
		return
	}
	sess.staticHandler = handler
	sess.state = "ready"
	sess.readyAt = time.Now()
	sess.lastActivityAt = sess.readyAt
	sess.mu.Unlock()
	run.markReadyOnce()

	<-run.ctx.Done()
}

func (p *managedPreview) failRun(run *previewRun, msg string) {
	p.mu.Lock()
	if !p.stopped && p.activeRun == run {
		p.state = "error"
		p.errMsg = msg
	}
	p.mu.Unlock()
	run.markReadyOnce()
}

func (m *previewManager) pollReadiness(run *previewRun, sess *managedPreview) {
	client := &http.Client{
		Timeout: 1200 * time.Millisecond,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	deadline := time.Now().Add(previewReadinessTimeout)
	ticker := time.NewTicker(120 * time.Millisecond)
	defer ticker.Stop()
	consecutive5xx := 0

	for {
		select {
		case <-run.ctx.Done():
			return
		case <-run.doneCh:
			return
		case <-ticker.C:
			sess.mu.Lock()
			if sess.stopped || sess.activeRun != run || sess.state != "starting" {
				sess.mu.Unlock()
				return
			}
			probePort := sess.upstreamPort
			readyPath := sess.readyPath
			sess.mu.Unlock()

			if probePort <= 0 {
				continue
			}
			probeURL := fmt.Sprintf("http://127.0.0.1:%d%s", probePort, readyPath)

			req, err := http.NewRequestWithContext(run.ctx, http.MethodGet, probeURL, nil)
			if err == nil {
				resp, reqErr := client.Do(req)
				if reqErr == nil {
					bodyBytes, _ := io.ReadAll(io.LimitReader(resp.Body, 2048))
					_ = resp.Body.Close()
					if resp.StatusCode < 500 {
						sess.mu.Lock()
						if !sess.stopped && sess.activeRun == run && sess.state == "starting" {
							sess.state = "ready"
							sess.readyAt = time.Now()
							sess.lastActivityAt = sess.readyAt
						}
						sess.mu.Unlock()
						run.markReadyOnce()
						return
					}
					consecutive5xx++
					if consecutive5xx >= preview5xxFailThreshold {
						snippet := previewHTTP5xxSnippet(string(bodyBytes))
						if snippet != "" {
							sess.failRun(run, fmt.Sprintf("preview server returned HTTP %d: %s", resp.StatusCode, snippet))
						} else {
							sess.failRun(run, fmt.Sprintf("preview server returned HTTP %d", resp.StatusCode))
						}
						return
					}
				} else {
					consecutive5xx = 0
				}
			}

			if time.Now().After(deadline) {
				sess.failRun(run, fmt.Sprintf("preview server did not become ready within %s", previewReadinessTimeout))
				return
			}
		}
	}
}

func previewHTTP5xxSnippet(body string) string {
	cleaned := ansiEscapePattern.ReplaceAllString(body, "")
	for _, line := range strings.Split(cleaned, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "<!") || strings.HasPrefix(trimmed, "<html") || strings.HasPrefix(trimmed, "<head") {
			continue
		}
		if len(trimmed) > 220 {
			return trimmed[:220] + "..."
		}
		return trimmed
	}
	return ""
}

func newStaticSPAHandler(root string) http.Handler {
	fs := http.FileServer(http.Dir(root))
	indexPath := filepath.Join(root, "index.html")
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		cleaned := filepath.Clean("/" + r.URL.Path)
		target := filepath.Join(root, filepath.FromSlash(strings.TrimPrefix(cleaned, "/")))
		if target == root || strings.HasPrefix(target, root+string(filepath.Separator)) {
			if info, err := os.Stat(target); err == nil {
				if !info.IsDir() {
					fs.ServeHTTP(w, r)
					return
				}
				if idxInfo, err := os.Stat(filepath.Join(target, "index.html")); err == nil && !idxInfo.IsDir() {
					fs.ServeHTTP(w, r)
					return
				}
			}
		}
		if _, err := os.Stat(indexPath); err == nil {
			http.ServeFile(w, r, indexPath)
			return
		}
		http.NotFound(w, r)
	})
}

func buildPreviewEnv(port int, presetEnv, projectEnv map[string]string) []string {
	base := harness.SanitizeChildEnv(os.Environ())
	base = ensureDeveloperPATH(base)
	base = harness.MergeProjectEnv(base, projectEnv)
	if len(presetEnv) > 0 {
		base = harness.MergeProjectEnv(base, presetEnv)
	}
	portStr := strconv.Itoa(port)
	overrides := map[string]string{
		"PORT":               portStr,
		"MORPH_PREVIEW_PORT": portStr,
		"MORPH_PREVIEW_HOST": "127.0.0.1",
		"BROWSER":            "none",
		"CI":                 "false",
	}
	return harness.MergeProjectEnv(base, overrides)
}

func ensureDeveloperPATH(env []string) []string {
	home, _ := os.UserHomeDir()
	candidates := []string{
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
	}
	if home != "" {
		candidates = append([]string{
			filepath.Join(home, ".local", "share", "mise", "shims"),
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, ".volta", "bin"),
			filepath.Join(home, ".bun", "bin"),
		}, candidates...)
	}

	idx := -1
	existing := ""
	for i, kv := range env {
		if strings.HasPrefix(kv, "PATH=") {
			idx = i
			existing = strings.TrimPrefix(kv, "PATH=")
			break
		}
	}
	parts := strings.Split(existing, string(os.PathListSeparator))
	seen := make(map[string]bool, len(parts))
	for _, p := range parts {
		if p != "" {
			seen[p] = true
		}
	}
	var prepend []string
	for _, dir := range candidates {
		if seen[dir] {
			continue
		}
		if info, err := os.Stat(dir); err == nil && info.IsDir() {
			prepend = append(prepend, dir)
			seen[dir] = true
		}
	}
	if len(prepend) == 0 {
		return env
	}
	joined := strings.Join(prepend, string(os.PathListSeparator))
	if existing != "" {
		joined += string(os.PathListSeparator) + existing
	}
	out := append([]string(nil), env...)
	if idx >= 0 {
		out[idx] = "PATH=" + joined
	} else {
		out = append(out, "PATH="+joined)
	}
	return out
}

// discoverPreviewPresets resolves managed preview presets from (1) worktree/repo morph.json,
// (2) project dev/preview scripts, and (3) automatic package.json / static index.html detection.
func discoverPreviewPresets(workDir string, proj model.Project) ([]model.PreviewPreset, string) {
	var presets []model.PreviewPreset
	defaultID := ""
	seen := map[string]bool{}

	// Prefer morph.json inside the active workDir (so branch/worktree edits take effect immediately).
	var repoCfg *model.RepoProjectConfig
	if cfg, exists, err := loadRepoMorphConfig(workDir); exists && err == nil {
		repoCfg = cfg
	} else if filepath.Clean(workDir) != filepath.Clean(proj.WorkspacePath) {
		if cfg, exists, err := loadRepoMorphConfig(proj.WorkspacePath); exists && err == nil {
			repoCfg = cfg
		}
	}

	if repoCfg != nil && repoCfg.Preview != nil {
		defaultID = repoCfg.Preview.DefaultPreset
		for _, p := range repoCfg.Preview.Presets {
			if p.IdleTimeoutSeconds == 0 && repoCfg.Preview.IdleTimeoutSeconds > 0 {
				p.IdleTimeoutSeconds = repoCfg.Preview.IdleTimeoutSeconds
			}
			presets = append(presets, p)
			seen[p.ID] = true
		}
	}

	// Include preview/dev scripts configured on the project or morph.json.
	eff := effectiveProjectConfig(proj)
	scripts := eff.Scripts
	if repoCfg != nil && len(repoCfg.Scripts) > 0 && filepath.Clean(workDir) != filepath.Clean(proj.WorkspacePath) {
		scripts = repoCfg.Scripts
	}
	for _, sc := range scripts {
		if sc.Kind != "preview" && sc.Kind != "dev" {
			continue
		}
		id := "script:" + sc.ID
		if seen[id] {
			continue
		}
		seen[id] = true
		routePath := ""
		if u, err := url.Parse(sc.PreviewURL); err == nil && u.Path != "" && u.Path != "/" {
			routePath = u.Path
			if u.RawQuery != "" {
				routePath += "?" + u.RawQuery
			}
		}
		presets = append(presets, model.PreviewPreset{
			ID:      id,
			Name:    sc.Name,
			Command: sc.Command,
			Path:    routePath,
			Mode:    "dev",
			Source:  "script",
		})
	}

	if len(presets) == 0 {
		presets = autoDetectPreviewPresets(workDir)
	}
	if defaultID == "" && len(presets) > 0 {
		defaultID = presets[0].ID
	}
	return presets, defaultID
}

type packageJSONMeta struct {
	Name            string            `json:"name"`
	Scripts         map[string]string `json:"scripts"`
	Dependencies    map[string]string `json:"dependencies"`
	DevDependencies map[string]string `json:"devDependencies"`
}

func autoDetectPreviewPresets(workDir string) []model.PreviewPreset {
	var presets []model.PreviewPreset
	if p := detectPackagePreviewPreset(workDir, ""); p != nil {
		presets = append(presets, *p)
	}

	// Also inspect immediate web apps under apps/* for monorepos without morph.json.
	appsDir := filepath.Join(workDir, "apps")
	if entries, err := os.ReadDir(appsDir); err == nil {
		var names []string
		for _, e := range entries {
			if e.IsDir() && !strings.HasPrefix(e.Name(), ".") {
				names = append(names, e.Name())
			}
		}
		sort.Strings(names)
		for _, name := range names {
			if len(presets) >= 8 {
				break
			}
			rel := filepath.ToSlash(filepath.Join("apps", name))
			if p := detectPackagePreviewPreset(workDir, rel); p != nil {
				presets = append(presets, *p)
			}
		}
	}

	if len(presets) == 0 {
		if info, err := os.Stat(filepath.Join(workDir, "index.html")); err == nil && !info.IsDir() {
			presets = append(presets, model.PreviewPreset{
				ID:     "auto:static",
				Name:   "Static HTML",
				Mode:   "static",
				Source: "auto",
			})
		}
	}
	return presets
}

func detectPackagePreviewPreset(workDir, relCwd string) *model.PreviewPreset {
	dir := workDir
	if relCwd != "" {
		dir = filepath.Join(workDir, filepath.FromSlash(relCwd))
	}
	raw, err := os.ReadFile(filepath.Join(dir, "package.json"))
	if err != nil {
		return nil
	}
	var pkg packageJSONMeta
	if err := json.Unmarshal(raw, &pkg); err != nil {
		return nil
	}

	hasDep := func(name string) bool {
		_, ok1 := pkg.Dependencies[name]
		_, ok2 := pkg.DevDependencies[name]
		return ok1 || ok2
	}
	pm := detectPackageManager(workDir, dir)
	runPrefix := pm + " run "
	execPrefix := "npx "
	if pm == "pnpm" {
		execPrefix = "pnpm exec "
	} else if pm == "bun" {
		execPrefix = "bunx "
	}

	label := strings.TrimSpace(relCwd)
	if label == "" {
		label = strings.TrimSpace(pkg.Name)
	}
	if label == "" {
		label = filepath.Base(dir)
	}
	slug := strings.Trim(morphConfigSlugInvalid.ReplaceAllString(strings.ToLower(label), "-"), "-")
	if slug == "" {
		slug = "app"
	}

	buildCmd := ""
	if _, ok := pkg.Scripts["build"]; ok {
		buildCmd = runPrefix + "build"
	}

	if _, ok := pkg.Scripts["dev:design"]; ok {
		argsPrefix := " -- "
		if pm == "pnpm" || pm == "bun" || pm == "yarn" {
			argsPrefix = " "
		}
		return &model.PreviewPreset{
			ID:           "auto:" + slug + "-design",
			Name:         label + " (Design)",
			Cwd:          relCwd,
			Command:      runPrefix + "dev:design" + argsPrefix + "--port {{port}} --host 127.0.0.1 --strictPort",
			BuildCommand: buildCmd,
			DistDir:      "dist",
			Mode:         "dev",
			Source:       "auto",
		}
	}
	if hasDep("vite") {
		return &model.PreviewPreset{
			ID:           "auto:" + slug,
			Name:         label + " (Vite)",
			Cwd:          relCwd,
			Command:      execPrefix + "vite --port {{port}} --host 127.0.0.1 --strictPort",
			BuildCommand: buildCmd,
			DistDir:      "dist",
			Mode:         "dev",
			Source:       "auto",
		}
	}
	if hasDep("next") {
		return &model.PreviewPreset{
			ID:      "auto:" + slug,
			Name:    label + " (Next.js)",
			Cwd:     relCwd,
			Command: execPrefix + "next dev -p {{port}} -H 127.0.0.1",
			Mode:    "dev",
			Source:  "auto",
		}
	}
	if _, ok := pkg.Scripts["dev"]; ok {
		return &model.PreviewPreset{
			ID:           "auto:" + slug,
			Name:         label,
			Cwd:          relCwd,
			Command:      runPrefix + "dev",
			BuildCommand: buildCmd,
			DistDir:      "dist",
			Mode:         "dev",
			Source:       "auto",
		}
	}
	return nil
}

func detectPackageManager(workDir, appDir string) string {
	for _, dir := range []string{appDir, workDir} {
		if _, err := os.Stat(filepath.Join(dir, "pnpm-lock.yaml")); err == nil {
			return "pnpm"
		}
		if _, err := os.Stat(filepath.Join(dir, "bun.lock")); err == nil {
			return "bun"
		}
		if _, err := os.Stat(filepath.Join(dir, "bun.lockb")); err == nil {
			return "bun"
		}
		if _, err := os.Stat(filepath.Join(dir, "yarn.lock")); err == nil {
			return "yarn"
		}
	}
	return "npm"
}

// MARK: - HTTP Handlers

func (s *Server) registerPreviewRoutes() {
	s.mux.HandleFunc("GET /v1/code/preview/status", s.auth(s.handlePreviewStatus))
	s.mux.HandleFunc("POST /v1/code/preview/start", s.auth(s.handlePreviewStart))
	s.mux.HandleFunc("POST /v1/code/preview/stop", s.auth(s.handlePreviewStop))
	s.mux.HandleFunc("POST /v1/code/preview/heartbeat", s.auth(s.handlePreviewHeartbeat))
	s.mux.HandleFunc("GET /v1/code/preview/logs", s.auth(s.handlePreviewLogs))
}

func (s *Server) handlePreviewStatus(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	projectID := strings.TrimSpace(r.URL.Query().Get("projectId"))
	threadID := strings.TrimSpace(r.URL.Query().Get("threadId"))
	includeLogs := r.URL.Query().Get("logs") == "1" || r.URL.Query().Get("logs") == "true"

	resp := model.PreviewStatusResponse{
		Presets: []model.PreviewPreset{},
	}

	var workDir string
	if projectID != "" {
		proj, ok := s.memberProject(r, projectID)
		if !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return
		}
		wd, ok := s.resolveProjectWorkDir(r, projectID, threadID)
		if ok {
			workDir = wd
			presets, def := discoverPreviewPresets(wd, proj)
			if presets != nil {
				resp.Presets = presets
			}
			resp.DefaultPreset = def
		}
	}

	matched := s.previews.findForScope(memberID, projectID, threadID, workDir)
	includeLogsID := ""
	if includeLogs && matched != nil {
		includeLogsID = matched.id
	}
	sessions, liveCount, maxSlots, totalRSS := s.previews.poolStats(memberID, includeLogsID)
	resp.Sessions = sessions
	resp.LiveDevCount = liveCount
	resp.MaxLiveDevSlots = maxSlots
	resp.TotalRSSBytes = totalRSS
	if len(sessions) > 0 {
		first := sessions[0]
		resp.ActiveSession = &first
	}
	if matched != nil {
		for i := range sessions {
			if sessions[i].ID == matched.id {
				mSnap := sessions[i]
				resp.Session = &mSnap
				break
			}
		}
	}

	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) handlePreviewStart(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ProjectID          string `json:"projectId"`
		ThreadID           string `json:"threadId"`
		PresetID           string `json:"presetId"`
		Mode               string `json:"mode"`
		Path               string `json:"path"`
		ForceRestart       bool   `json:"forceRestart"`
		IdleTimeoutSeconds int    `json:"idleTimeoutSeconds"`
		WaitReadyMs        int    `json:"waitReadyMs"`
	}
	if err := json.NewDecoder(io.LimitReader(r.Body, previewBodyMaxBytes)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	projectID := strings.TrimSpace(body.ProjectID)
	threadID := strings.TrimSpace(body.ThreadID)
	if projectID == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "project_id_required"})
		return
	}
	proj, ok := s.memberProject(r, projectID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	workDir, ok := s.resolveProjectWorkDir(r, projectID, threadID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	if info, err := os.Stat(workDir); err != nil || !info.IsDir() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "folder_not_found"})
		return
	}

	presets, defaultID := discoverPreviewPresets(workDir, proj)
	if len(presets) == 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "no_preview_preset"})
		return
	}

	targetID := strings.TrimSpace(body.PresetID)
	if targetID == "" {
		targetID = defaultID
	}
	var chosen *model.PreviewPreset
	for i := range presets {
		if presets[i].ID == targetID {
			chosen = &presets[i]
			break
		}
	}
	if chosen == nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": fmt.Sprintf("unknown_preview_preset: %s", targetID)})
		return
	}

	branch := ""
	isWorktree := false
	if threadID != "" {
		if th, err := s.store.GetThread(threadID); err == nil {
			branch = strings.TrimSpace(th.Branch)
			isWorktree = strings.TrimSpace(th.WorktreePath) != ""
		}
	}

	memberID := memberFromReq(r)
	waitReady := time.Duration(body.WaitReadyMs) * time.Millisecond
	idle := time.Duration(body.IdleTimeoutSeconds) * time.Second
	sess, err := s.previews.start(previewStartOptions{
		MemberID:     memberID,
		ProjectID:    projectID,
		ThreadID:     threadID,
		Branch:       branch,
		Worktree:     isWorktree,
		WorkDir:      workDir,
		Preset:       *chosen,
		Mode:         body.Mode,
		PathOverride: body.Path,
		ForceRestart: body.ForceRestart,
		IdleTimeout:  idle,
		WaitReady:    waitReady,
		ProjectEnv:   s.loadProjectEnvValues(memberID, projectID),
		Focused:      true,
	})
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}

	sessions, liveCount, maxSlots, totalRSS := s.previews.poolStats(memberID, "")
	writeJSON(w, http.StatusOK, model.PreviewStatusResponse{
		Presets:         presets,
		DefaultPreset:   defaultID,
		Session:         &sess,
		ActiveSession:   &sess,
		Sessions:        sessions,
		LiveDevCount:    liveCount,
		MaxLiveDevSlots: maxSlots,
		TotalRSSBytes:   totalRSS,
	})
}

func (s *Server) handlePreviewStop(w http.ResponseWriter, r *http.Request) {
	var body struct {
		SessionID string `json:"sessionId"`
		SleepOnly bool   `json:"sleepOnly"`
		StopAll   bool   `json:"stopAll"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(io.LimitReader(r.Body, previewBodyMaxBytes)).Decode(&body)
	}
	memberID := memberFromReq(r)
	sessionID := strings.TrimSpace(body.SessionID)
	stopped := false
	if body.SleepOnly && sessionID != "" {
		stopped = s.previews.sleepSession(memberID, sessionID)
	} else if body.StopAll || sessionID == "" {
		stopped = s.previews.stopSession(memberID, "")
	} else {
		stopped = s.previews.stopSession(memberID, sessionID)
	}
	writeJSON(w, http.StatusOK, map[string]any{"stopped": stopped})
}

func (s *Server) handlePreviewHeartbeat(w http.ResponseWriter, r *http.Request) {
	var body struct {
		SessionID string `json:"sessionId"`
		Focused   *bool  `json:"focused"`
	}
	if r.Body != nil {
		_ = json.NewDecoder(io.LimitReader(r.Body, previewBodyMaxBytes)).Decode(&body)
	}
	focused := true
	if body.Focused != nil {
		focused = *body.Focused
	}
	snap, ok := s.previews.heartbeat(memberFromReq(r), strings.TrimSpace(body.SessionID), focused)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "preview_not_running"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"session": snap})
}

func (s *Server) handlePreviewLogs(w http.ResponseWriter, r *http.Request) {
	sessionID := strings.TrimSpace(r.URL.Query().Get("sessionId"))
	memberID := memberFromReq(r)
	var target *managedPreview
	if sessionID != "" {
		target = s.previews.getByID(memberID, sessionID)
	} else {
		target = s.previews.current(memberID)
	}
	if target == nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "preview_not_running"})
		return
	}
	snap := target.snapshot(true)
	writeJSON(w, http.StatusOK, map[string]any{
		"sessionId": snap.ID,
		"state":     snap.State,
		"error":     snap.Error,
		"logs":      snap.Logs,
	})
}

// turnOpenPreview binds Morph Code's lightweight multi-session preview pool to one local thread turn so
// agents (built-in open_preview tool and morph-worker MCP) can start/reuse/wake the preview server and push
// a live preview_open stream event that opens the right-hand Preview sidebar automatically.
func (s *Server) turnOpenPreview(memberID, projectID, threadID, workDir string) agent.PreviewOpener {
	return func(ctx context.Context, in agent.PreviewOpenInput) (string, error) {
		if ctx != nil && ctx.Err() != nil {
			return "", ctx.Err()
		}
		if s.previews == nil {
			return "", errors.New("preview manager is not configured")
		}
		proj, err := s.store.GetProject(projectID)
		if err != nil {
			return "", errors.New("project not found")
		}
		branch := ""
		isWorktree := false
		wd := strings.TrimSpace(workDir)
		if th, err := s.store.GetThread(threadID); err == nil {
			branch = strings.TrimSpace(th.Branch)
			isWorktree = strings.TrimSpace(th.WorktreePath) != ""
			if wd == "" && isWorktree {
				wd = th.WorktreePath
			}
		}
		if wd == "" {
			wd = proj.WorkspacePath
		}
		if info, err := os.Stat(wd); err != nil || !info.IsDir() {
			return "", fmt.Errorf("workspace folder not found: %s", wd)
		}

		presets, defaultID := discoverPreviewPresets(wd, proj)
		if len(presets) == 0 {
			return "", errors.New("no preview preset found in morph.json, package.json, or index.html for this workspace")
		}

		targetID := strings.TrimSpace(in.PresetID)
		if targetID == "" {
			targetID = defaultID
		}
		var chosen *model.PreviewPreset
		for i := range presets {
			if presets[i].ID == targetID || strings.EqualFold(presets[i].Name, targetID) {
				chosen = &presets[i]
				break
			}
		}
		if chosen == nil {
			ids := make([]string, 0, len(presets))
			for _, p := range presets {
				ids = append(ids, fmt.Sprintf("%s (%s)", p.ID, p.Name))
			}
			return "", fmt.Errorf("unknown preview preset %q; available presets: %s", targetID, strings.Join(ids, ", "))
		}

		sess, err := s.previews.start(previewStartOptions{
			MemberID:     memberID,
			ProjectID:    projectID,
			ThreadID:     threadID,
			Branch:       branch,
			Worktree:     isWorktree,
			WorkDir:      wd,
			Preset:       *chosen,
			Mode:         in.Mode,
			PathOverride: in.Path,
			ForceRestart: in.ForceRestart,
			WaitReady:    previewAgentStartWait,
			ProjectEnv:   s.loadProjectEnvValues(memberID, projectID),
			Focused:      false,
		})
		if err != nil {
			return "", err
		}

		if sess.State == "error" {
			msg := strings.TrimSpace(sess.Error)
			if msg == "" {
				msg = "preview server exited with an error"
			}
			if tail := previewLogTail(sess.Logs, 1200); tail != "" {
				return "", fmt.Errorf("%s\n\nRecent preview logs:\n%s", msg, tail)
			}
			return "", errors.New(msg)
		}

		broadcastSess := sess
		broadcastSess.Logs = ""
		s.broadcast(model.StreamEvent{
			Type:      "preview_open",
			ThreadID:  threadID,
			Preview:   &broadcastSess,
			Timestamp: time.Now().UTC().Format(time.RFC3339),
		})

		if sess.State == "starting" || sess.State == "building" {
			if cur := s.previews.getByID(memberID, sess.ID); cur != nil {
				cur.mu.Lock()
				run := cur.activeRun
				cur.mu.Unlock()
				if run != nil {
					go func(p *managedPreview, r *previewRun, tid string) {
						timer := time.NewTimer(previewReadinessTimeout + 5*time.Second)
						defer timer.Stop()
						select {
						case <-r.readyCh:
						case <-r.doneCh:
						case <-timer.C:
							return
						}
						readySnap := p.snapshot(false)
						if readySnap.State == "ready" {
							s.broadcast(model.StreamEvent{
								Type:      "preview_open",
								ThreadID:  tid,
								Preview:   &readySnap,
								Timestamp: time.Now().UTC().Format(time.RFC3339),
							})
						}
					}(cur, run, threadID)
				}
			}
		}

		type presetSummary struct {
			ID   string `json:"id"`
			Name string `json:"name"`
			Path string `json:"path,omitempty"`
			Mode string `json:"mode,omitempty"`
		}
		available := make([]presetSummary, 0, len(presets))
		for _, p := range presets {
			available = append(available, presetSummary{
				ID:   p.ID,
				Name: p.Name,
				Path: p.Path,
				Mode: p.Mode,
			})
		}
		payload := map[string]any{
			"state":            sess.State,
			"url":              sess.URL,
			"presetId":         sess.PresetID,
			"presetName":       sess.PresetName,
			"mode":             sess.Mode,
			"rssBytes":         sess.RSSBytes,
			"sidebarOpened":    true,
			"availablePresets": available,
		}
		raw, _ := json.Marshal(payload)
		return string(raw), nil
	}
}

func previewLogTail(logs string, maxChars int) string {
	trimmed := strings.TrimSpace(logs)
	if len(trimmed) <= maxChars {
		return trimmed
	}
	return trimmed[len(trimmed)-maxChars:]
}
