package server

import (
	"compress/gzip"
	"context"
	"crypto/subtle"
	"encoding/json"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

const (
	// Version is the daemon's release.
	Version = "4.0.0"
	// MinAppVersion is the oldest Morph Code app release this daemon serves fully.
	MinAppVersion = "4.0.0"
	// ProtocolVersion changes when the API changes in a way an app has to know about.
	ProtocolVersion = 4
)

type Options struct {
	ListenAddr   string
	DataRoot     string
	APIToken     string
	HostRuntime  string
	Orchestrator *harness.Orchestrator
	// LocalOnly serves programs on this machine only.
	LocalOnly bool
	// Titler names a new thread from its first request. Nil keeps the request's opening words as the title.
	Titler harness.Titler
}

type Server struct {
	opts      Options
	store     *store.Store
	providers *router.ProviderStore
	orch      *harness.Orchestrator
	// checkpoints records each turn's workspace files, so the files a turn changed can be put back.
	checkpoints *checkpoint.Store
	mux         *http.ServeMux
	subMu       sync.Mutex
	subs        map[string]map[chan model.StreamEvent]struct{}
	// turnMu guards turns and every change that adds to a thread's queue, so a queued request never waits on
	// a thread with no turn running.
	turnMu sync.Mutex
	turns  map[string]*liveTurn
	// stopping is set once the daemon is shutting down; no new turn starts after it.
	stopping         bool
	aprMu            sync.Mutex
	pendingApr       map[string]chan model.ApprovalDecision
	qMu              sync.Mutex
	pendingQ         map[string]chan model.QuestionResponse
	pendingQuestions map[string]model.UserQuestion
	questionOwners   map[string]string
	termMu           sync.Mutex
	termSessions     map[string]*ptySession
	// terminalDetachTTL is how long a terminal session stays open with no client streaming it.
	terminalDetachTTL time.Duration
	startedAt         time.Time
	seq               atomic.Int64
	// repoLocks holds one lock per clone of a GitHub repository.
	repoLocks sync.Map
	// folderReposOnce records the GitHub repository of local folder projects.
	folderReposOnce sync.Once
	// memberLangs remembers the latest Accept-Language seen per member for background tasks.
	langMu      sync.RWMutex
	memberLangs map[string]i18n.Lang
}

// liveTurn is one turn running on the daemon, independent of the request that started it.
// mu orders timeline updates with their broadcasts, so a client that subscribes mid-turn receives a
// snapshot that no later event repeats.
type liveTurn struct {
	ctx       context.Context
	cancel    context.CancelFunc
	startedAt time.Time
	done      chan struct{}

	mu       sync.Mutex
	timeline *harness.TurnTimeline
	finished bool
	// req is the turn's request, which input sent into the turn goes through.
	req harness.TurnRequest
	// interrupt stops the provider call in progress without ending the turn, so input the agent cannot take
	// mid-call restarts it.
	interrupt context.CancelFunc
	// pendingInput waits for the provider call to restart with it.
	pendingInput []model.PromptInput
	// closing is set once the turn takes no more input; input sent after that is queued.
	closing bool
	// pausing is set when the daemon stops the turn to restart. The thread stays running for the next daemon.
	pausing bool
	// priorCheckpointID and priorFileChanges carry workspace changes recorded before a daemon restart so the
	// resumed turn's final reply preserves them.
	priorCheckpointID string
	priorFileChanges  []model.GitFileChange

	// Set before done closes, for a request that waits for the turn.
	reply  model.Message
	thread model.Thread
	err    error
}

// subscriberBuffer is how far a stream client may fall behind before it is dropped to resync.
const subscriberBuffer = 512

func New(st *store.Store, providers *router.ProviderStore, opts Options) *Server {
	home, _ := os.UserHomeDir()
	if opts.DataRoot == "" {
		opts.DataRoot = filepath.Join(home, ".morphcode")
	}
	if providers == nil {
		providers = router.NewProviderStore()
		if err := providers.AttachStore(filepath.Join(opts.DataRoot, "providers.json")); err != nil {
			log.Printf("providers config load warning: %v", err)
		}
	}

	orch := opts.Orchestrator
	if orch == nil {
		if opts.Titler == nil {
			opts.Titler = harness.NewMorphTitler()
		}
		native := harness.NewNativeAdapter()
		orch = &harness.Orchestrator{
			Providers: providers,
			Adapters: map[model.Provider]harness.Adapter{
				model.ProviderClaude:   native,
				model.ProviderCodex:    native,
				model.ProviderDeepSeek: native,
			},
			NativeCLIAdapters: map[model.Provider]harness.Adapter{
				model.ProviderAgy:    harness.NewAgyACPAdapter(""),
				model.ProviderClaude: harness.NewClaudeCLIAdapter(""),
				model.ProviderCodex:  harness.NewCodexAppServerAdapter(""),
			},
		}
	} else if orch.Providers == nil {
		orch.Providers = providers
	}

	s := &Server{
		opts:              opts,
		store:             st,
		providers:         providers,
		orch:              orch,
		checkpoints:       checkpoint.New(filepath.Join(opts.DataRoot, "checkpoints")),
		mux:               http.NewServeMux(),
		subs:              make(map[string]map[chan model.StreamEvent]struct{}),
		turns:             make(map[string]*liveTurn),
		pendingApr:        make(map[string]chan model.ApprovalDecision),
		pendingQ:          make(map[string]chan model.QuestionResponse),
		pendingQuestions:  make(map[string]model.UserQuestion),
		questionOwners:    make(map[string]string),
		termSessions:      make(map[string]*ptySession),
		terminalDetachTTL: defaultTerminalDetachTTL,
		startedAt:         time.Now(),
		memberLangs:       make(map[string]i18n.Lang),
	}
	s.routes()
	return s
}

// Handler serves the daemon's API. The Mac bridge refuses web pages: a page's request carries an Origin
// header, and a DNS-rebinding page arrives under its own host name.
func (s *Server) Handler() http.Handler {
	base := withGzip(s.mux)
	if !s.opts.LocalOnly {
		return base
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Origin") != "" || !isLoopbackHost(r.Host) {
			writeJSON(w, http.StatusForbidden, map[string]any{"error": "local_only"})
			return
		}
		base.ServeHTTP(w, r)
	})
}

var gzipWriterPool = sync.Pool{
	New: func() any {
		gw, _ := gzip.NewWriterLevel(io.Discard, gzip.BestSpeed)
		return gw
	},
}

type gzipResponseWriter struct {
	http.ResponseWriter
	gw          *gzip.Writer
	wroteHeader bool
	compressing bool
}

func (g *gzipResponseWriter) Unwrap() http.ResponseWriter {
	return g.ResponseWriter
}

func (g *gzipResponseWriter) WriteHeader(status int) {
	if g.wroteHeader {
		return
	}
	g.wroteHeader = true
	ct := g.Header().Get("Content-Type")
	if status != http.StatusNoContent && status != http.StatusNotModified &&
		g.Header().Get("Content-Encoding") == "" &&
		strings.HasPrefix(ct, "application/json") {
		g.Header().Del("Content-Length")
		g.Header().Set("Content-Encoding", "gzip")
		g.Header().Add("Vary", "Accept-Encoding")
		gw := gzipWriterPool.Get().(*gzip.Writer)
		gw.Reset(g.ResponseWriter)
		g.gw = gw
		g.compressing = true
	}
	g.ResponseWriter.WriteHeader(status)
}

func (g *gzipResponseWriter) Write(p []byte) (int, error) {
	if !g.wroteHeader {
		g.WriteHeader(http.StatusOK)
	}
	if g.compressing && g.gw != nil {
		return g.gw.Write(p)
	}
	return g.ResponseWriter.Write(p)
}

func (g *gzipResponseWriter) Flush() {
	if g.compressing && g.gw != nil {
		_ = g.gw.Flush()
	}
	if f, ok := g.ResponseWriter.(http.Flusher); ok {
		f.Flush()
	}
}

func (g *gzipResponseWriter) close() {
	if g.gw != nil {
		_ = g.gw.Close()
		g.gw.Reset(io.Discard)
		gzipWriterPool.Put(g.gw)
		g.gw = nil
	}
}

func shouldSkipGzip(r *http.Request) bool {
	if !strings.Contains(r.Header.Get("Accept-Encoding"), "gzip") {
		return true
	}
	if r.Header.Get("Upgrade") != "" {
		return true
	}
	p := r.URL.Path
	return strings.HasPrefix(p, "/v1/code/files/raw") ||
		strings.HasSuffix(p, "/stream") ||
		strings.HasSuffix(p, "/content") ||
		p == "/v1/code/events"
}

func withGzip(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if shouldSkipGzip(r) {
			next.ServeHTTP(w, r)
			return
		}
		grw := &gzipResponseWriter{ResponseWriter: w}
		defer grw.close()
		next.ServeHTTP(grw, r)
	})
}

func isLoopbackHost(hostport string) bool {
	host, _, err := net.SplitHostPort(hostport)
	if err != nil {
		host = strings.Trim(hostport, "[]")
	}
	if strings.EqualFold(host, "localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// isDirectLocalCall reports whether a program on this machine sent the request itself. A tunnel or reverse
// proxy that relays a request from elsewhere adds a forwarding header, and a web page adds Origin.
func isDirectLocalCall(r *http.Request) bool {
	host, _, err := net.SplitHostPort(r.RemoteAddr)
	if ip := net.ParseIP(host); err != nil || ip == nil || !ip.IsLoopback() {
		return false
	}
	for _, header := range []string{"Origin", "Forwarded", "X-Forwarded-For", "X-Real-Ip", "Cf-Connecting-Ip"} {
		if r.Header.Get(header) != "" {
			return false
		}
	}
	return true
}

func (s *Server) routes() {
	s.mux.HandleFunc("GET /health", s.handleHealth)

	// Morph Code Workspace API
	s.mux.HandleFunc("GET /v1/code/state", s.auth(s.handleGetState))
	s.mux.HandleFunc("GET /v1/code/models", s.auth(s.handleListModels))
	s.mux.HandleFunc("GET /v1/code/projects", s.auth(s.handleListProjects))
	s.mux.HandleFunc("POST /v1/code/projects", s.auth(s.handleCreateProject))
	s.mux.HandleFunc("DELETE /v1/code/projects/{id}", s.auth(s.handleDeleteProject))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/exec", s.auth(s.handleExecCommand))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/uploads", s.auth(s.handleUploadProjectFile))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/files", s.auth(s.handleSearchProjectFiles))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/status", s.auth(s.handleGitStatus))
	s.mux.HandleFunc("GET /v1/code/projects/{id}/git/diff", s.auth(s.handleGitFileDiff))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/stage", s.auth(s.handleGitStage))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/unstage", s.auth(s.handleGitUnstage))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/discard-hunk", s.auth(s.handleGitDiscardHunk))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/commit", s.auth(s.handleGitCommit))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/worktree", s.auth(s.handleGitCreateWorktree))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/checkout", s.auth(s.handleGitCheckout))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/git/revert", s.auth(s.handleGitRevert))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/terminal/sessions", s.auth(s.handleCreateTerminalSession))
	s.mux.HandleFunc("GET /v1/code/terminal/sessions/{id}/stream", s.auth(s.handleStreamTerminalSession))
	s.mux.HandleFunc("POST /v1/code/terminal/sessions/{id}/input", s.auth(s.handleTerminalInput))
	s.mux.HandleFunc("POST /v1/code/terminal/sessions/{id}/resize", s.auth(s.handleTerminalResize))
	s.mux.HandleFunc("DELETE /v1/code/terminal/sessions/{id}", s.auth(s.handleCloseTerminalSession))
	s.mux.HandleFunc("GET /v1/code/folders", s.auth(s.handleListFolders))

	s.mux.HandleFunc("GET /v1/code/threads", s.auth(s.handleListThreads))
	s.mux.HandleFunc("POST /v1/code/threads", s.auth(s.handleCreateThread))
	s.mux.HandleFunc("PATCH /v1/code/threads/{id}", s.auth(s.handlePatchThread))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}", s.auth(s.handleDeleteThread))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/messages", s.auth(s.handleListMessages))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/messages", s.auth(s.handleSendMessage))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/stream", s.auth(s.handleStreamThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/cancel", s.auth(s.handleCancelThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/plugin-approvals", s.auth(s.handleCreatePluginApproval))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/steer", s.auth(s.handleSteerThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue", s.auth(s.handleQueueAdd))
	s.mux.HandleFunc("PATCH /v1/code/threads/{id}/queue/{itemId}", s.auth(s.handleQueueEdit))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/queue/{itemId}", s.auth(s.handleQueueDelete))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue/reorder", s.auth(s.handleQueueReorder))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue/{itemId}/send", s.auth(s.handleQueueSendNow))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/rewind", s.auth(s.handleRewindThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/revert", s.auth(s.handleRevertTurn))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/fork", s.auth(s.handleForkThreadNative))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/side", s.auth(s.handleCreateSideChat))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/promote", s.auth(s.handlePromoteSideChat))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/compact", s.auth(s.handleCompactThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/visuals", s.auth(s.handleEmitVisual))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/secret-requests", s.auth(s.handleCreateSecretRequest))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/regenerate-title", s.auth(s.handleRegenerateTitle))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/delegate", s.auth(s.handleDelegateThread))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/children", s.auth(s.handleListChildThreads))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/merge-back", s.auth(s.handleMergeBackThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/watch-pr", s.auth(s.handleWatchPR))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/watch-pr", s.auth(s.handleUnwatchPR))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/pr-guide", s.auth(s.handleGeneratePRGuide))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/pr-guide", s.auth(s.handleGetPRGuide))
	s.mux.HandleFunc("POST /v1/code/webhooks/github", s.auth(s.handleGitHubWebhook))
	// Real-time workspace change feed.
	s.mux.HandleFunc("GET /v1/code/events", s.auth(s.handleWorkspaceEvents))

	s.mux.HandleFunc("GET /v1/code/approvals", s.auth(s.handleListApprovals))
	s.mux.HandleFunc("POST /v1/code/approvals/{id}/decide", s.auth(s.handleDecideApproval))
	s.mux.HandleFunc("POST /v1/code/approvals/{id}/wait", s.auth(s.handleWaitApproval))
	s.mux.HandleFunc("GET /v1/code/approval-rules", s.auth(s.handleListApprovalRules))
	s.mux.HandleFunc("POST /v1/code/approval-rules", s.auth(s.handleCreateApprovalRule))
	s.mux.HandleFunc("DELETE /v1/code/approval-rules/{id}", s.auth(s.handleDeleteApprovalRule))

	s.mux.HandleFunc("GET /v1/code/questions", s.auth(s.handleListQuestions))
	s.mux.HandleFunc("POST /v1/code/questions", s.auth(s.handleCreateQuestion))
	s.mux.HandleFunc("POST /v1/code/questions/{id}/answer", s.auth(s.handleAnswerQuestion))
	s.mux.HandleFunc("POST /v1/code/questions/{id}/wait", s.auth(s.handleWaitQuestion))

	s.mux.HandleFunc("GET /v1/code/schedules", s.auth(s.handleListSchedules))
	s.mux.HandleFunc("POST /v1/code/schedules", s.auth(s.handleCreateSchedule))
	s.mux.HandleFunc("PATCH /v1/code/schedules/{id}", s.auth(s.handleUpdateSchedule))
	s.mux.HandleFunc("DELETE /v1/code/schedules/{id}", s.auth(s.handleDeleteSchedule))
	s.mux.HandleFunc("POST /v1/code/schedules/{id}/run", s.auth(s.handleRunSchedule))

	s.mux.HandleFunc("GET /v1/code/artifacts/{id}", s.auth(s.handleGetArtifact))
	s.mux.HandleFunc("GET /v1/code/artifacts/{id}/content", s.auth(s.handleGetArtifactContent))
	s.mux.HandleFunc("GET /v1/code/files/raw", s.auth(s.handleReadRawFile))

	s.mux.HandleFunc("GET /v1/code/providers", s.auth(s.handleListCustomProviders))
	s.mux.HandleFunc("POST /v1/code/providers", s.auth(s.handleUpsertCustomProvider))
	s.mux.HandleFunc("DELETE /v1/code/providers/{id}", s.auth(s.handleDeleteCustomProvider))
	s.mux.HandleFunc("POST /v1/code/providers/{id}/discover", s.auth(s.handleDiscoverCustomProviderModels))
	s.mux.HandleFunc("GET /v1/code/providers/keys", s.auth(s.handleListProviderKeys))
	s.mux.HandleFunc("POST /v1/code/providers/keys", s.auth(s.handleSetProviderKey))

	s.mux.HandleFunc("GET /v1/code/plugins", s.auth(s.handleListPlugins))
	s.mux.HandleFunc("POST /v1/code/plugins", s.auth(s.handleUpsertPlugin))
	s.mux.HandleFunc("POST /v1/code/harness/sync", s.auth(s.handleSyncHarness))

	// Extended Git remote/PR/worktree, workspace tree, skills, harness config, project scripts, and export APIs.
	s.registerExtendedWorkspaceRoutes()
}

func (s *Server) auth(next http.HandlerFunc) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		expected := strings.TrimSpace(s.opts.APIToken)
		if expected != "" {
			hdr := r.Header.Get("Authorization")
			token := ""
			if strings.HasPrefix(hdr, "Bearer ") {
				token = strings.TrimSpace(strings.TrimPrefix(hdr, "Bearer "))
			}
			if token == "" || subtle.ConstantTimeCompare([]byte(token), []byte(expected)) != 1 {
				writeJSON(w, http.StatusUnauthorized, map[string]any{"error": "unauthorized"})
				return
			}
		}
		memberID := memberFromReq(r)
		fallback := s.memberLang(memberID)
		if lang, ok := i18n.FromRequest(r, fallback); ok {
			s.setMemberLang(memberID, lang)
			r = r.WithContext(i18n.WithLang(r.Context(), lang))
		} else {
			r = r.WithContext(i18n.WithLang(r.Context(), fallback))
		}
		next(w, r)
	}
}

func (s *Server) setMemberLang(memberID string, lang i18n.Lang) {
	if memberID == "" {
		memberID = "local"
	}
	s.langMu.Lock()
	if s.memberLangs == nil {
		s.memberLangs = make(map[string]i18n.Lang)
	}
	s.memberLangs[memberID] = lang
	s.langMu.Unlock()
}

func (s *Server) memberLang(memberID string) i18n.Lang {
	if memberID == "" {
		memberID = "local"
	}
	s.langMu.RLock()
	lang, ok := s.memberLangs[memberID]
	s.langMu.RUnlock()
	if ok && (lang == i18n.LangKO || lang == i18n.LangEN) {
		return lang
	}
	return i18n.DefaultLang
}

func (s *Server) langContext(memberID string) context.Context {
	return i18n.WithLang(context.Background(), s.memberLang(memberID))
}

func memberFromReq(r *http.Request) string {
	m := strings.ToLower(strings.TrimSpace(r.Header.Get("X-Morph-Member")))
	if m == "" {
		return "local"
	}
	return m
}

// ownedBy reports whether a record belongs to the member. Records saved before members existed carry no
// owner and stay reachable, as in the project and thread lists.
func ownedBy(ownerID, memberID string) bool {
	return ownerID == "" || ownerID == memberID
}

// memberThread returns the thread when it belongs to the requesting member. Another member's thread reads
// as missing.
func (s *Server) memberThread(r *http.Request, id string) (model.Thread, bool) {
	th, err := s.store.GetThread(id)
	if err != nil || !ownedBy(th.MemberID, memberFromReq(r)) {
		return model.Thread{}, false
	}
	return th, true
}

func (s *Server) memberProject(r *http.Request, id string) (model.Project, bool) {
	proj, err := s.store.GetProject(id)
	if err != nil || !ownedBy(proj.MemberID, memberFromReq(r)) {
		return model.Project{}, false
	}
	return proj, true
}

func (s *Server) memberArtifact(r *http.Request, id string) (model.Artifact, bool) {
	art, err := s.store.GetArtifact(id)
	if err != nil || !ownedBy(art.MemberID, memberFromReq(r)) {
		return model.Artifact{}, false
	}
	return art, true
}

// memberArtifacts lists the member's images and files, each with the address the apps load it from.
func (s *Server) memberArtifacts(memberID string) []model.Artifact {
	artifacts := []model.Artifact{}
	for _, art := range s.store.ListArtifacts("", "") {
		if !ownedBy(art.MemberID, memberID) {
			continue
		}
		if art.ContentURL == "" {
			art.ContentURL = "/v1/code/artifacts/" + art.ID + "/content"
		}
		artifacts = append(artifacts, art)
	}
	return artifacts
}

func (s *Server) handleHealth(w http.ResponseWriter, _ *http.Request) {
	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)
	writeJSON(w, http.StatusOK, map[string]any{
		"ok":              true,
		"service":         "morphcode",
		"version":         Version,
		"minAppVersion":   MinAppVersion,
		"protocolVersion": ProtocolVersion,
		"capabilities":    daemonCapabilities(),
		"activeTurns":     s.activeTurnCount(),
		"uptimeSec":       int64(time.Since(s.startedAt).Seconds()),
		"allocMB":         float64(mem.Alloc) / (1024 * 1024),
		"goroutines":      runtime.NumGoroutine(),
		"cliAvailable":    harness.DetectNativeCLIAvailability(),
		"providerKeys":    s.providers.BuiltinKeyStatus(),
	})
}

func (s *Server) activeTurnCount() int {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	return len(s.turns)
}

func (s *Server) handleGetState(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	if _, err := s.chatsProject(memberID); err != nil {
		log.Printf("state: conversations project for %s: %v", memberID, err)
	}
	projects := s.store.ListProjects(memberID)
	threads := s.store.ListThreads(memberID, "")
	approvals := s.store.ListApprovals(memberID, false)
	plugins := s.store.ListPlugins(memberID)
	if plugins == nil {
		plugins = []model.PluginConnection{}
	}
	hostRuntime := strings.TrimSpace(s.opts.HostRuntime)
	if hostRuntime == "" {
		if runtime.GOOS == "darwin" {
			hostRuntime = "local-macos"
		} else {
			hostRuntime = "local-daemon"
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"memberId":        memberID,
		"hostRuntime":     hostRuntime,
		"projects":        projects,
		"threads":         threads,
		"approvals":       approvals,
		"questions":       s.listPendingQuestions(memberID, ""),
		"artifacts":       s.memberArtifacts(memberID),
		"plugins":         plugins,
		"accounts":        []model.AccountPublicView{},
		"availableModels": s.buildAvailableModels(r.Context(), memberID),
		"schedules":       s.store.ListSchedules(memberID),
		"daemonVersion":   Version,
		"approvalRules":   s.store.ListApprovalRules(memberID),
		"cliAvailable":    harness.DetectNativeCLIAvailability(),
		"providerKeys":    s.providers.BuiltinKeyStatus(),
	})
}

// chatsProject returns the project for conversations that belong to no folder, and makes it on first use.
func (s *Server) chatsProject(memberID string) (model.Project, error) {
	return s.store.EnsureChatsProject(memberID, model.Project{
		Name:          "Chats",
		WorkspacePath: s.chatsFolder(memberID),
		DefaultTarget: model.TargetLocal,
	})
}

func (s *Server) memberWorkspaceRoot(memberID string) string {
	return filepath.Join(s.opts.DataRoot, "workspaces", sanitizePathPart(memberID))
}

func (s *Server) memberStateRoot(memberID string) string {
	return filepath.Join(s.opts.DataRoot, "members", sanitizePathPart(memberID))
}

func sanitizePathPart(v string) string {
	v = strings.TrimSpace(strings.ToLower(v))
	if v == "" {
		return "local"
	}
	var b strings.Builder
	for _, r := range v {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	if b.Len() == 0 {
		return "local"
	}
	return b.String()
}

// StartIdleWorkerReaper periodically closes warm CLI processes that have been idle longer than maxIdle.
func (s *Server) StartIdleWorkerReaper(ctx context.Context, interval, maxIdle time.Duration) {
	if interval <= 0 {
		interval = 5 * time.Minute
	}
	if maxIdle <= 0 {
		maxIdle = 30 * time.Minute
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			if evicted := s.orch.EvictIdle(maxIdle); evicted > 0 {
				log.Printf("morphcode: evicted %d idle warm CLI worker(s)", evicted)
			}
		}
	}
}

// DrainAndClose waits for running turns to settle until ctx expires, cancels any remaining turns,
// and closes warm CLI workers and active terminal sessions cleanly.
func (s *Server) DrainAndClose(ctx context.Context) {
	ticker := time.NewTicker(100 * time.Millisecond)
	defer ticker.Stop()
	for {
		s.turnMu.Lock()
		active := len(s.turns)
		s.turnMu.Unlock()
		if active == 0 {
			break
		}
		select {
		case <-ctx.Done():
			s.turnMu.Lock()
			for _, lt := range s.turns {
				lt.cancel()
			}
			s.turnMu.Unlock()
			// Give cancelled turns a brief grace period to persist their work logs.
			time.Sleep(300 * time.Millisecond)
			goto closeAll
		case <-ticker.C:
		}
	}
closeAll:
	s.termMu.Lock()
	for id, sess := range s.termSessions {
		sess.close()
		delete(s.termSessions, id)
	}
	s.termMu.Unlock()
	_ = s.orch.Close()
}

// chatsFolder holds the member's conversation folders on this host.
func (s *Server) chatsFolder(memberID string) string {
	return filepath.Join(s.memberWorkspaceRoot(memberID), "chats")
}

// createThread saves a new thread. A conversation gets a folder of its own, so one conversation's files stay out
// of another's. A thread in a GitHub repository's project on this server gets a worktree of its own on a new
// branch, or on th.Branch, made from baseBranch on GitHub or the repository's default branch.
func (s *Server) createThread(ctx context.Context, proj model.Project, th model.Thread, _ string) (model.Thread, error) {
	if th.ID == "" {
		th.ID = store.NewThreadID()
	}
	if strings.TrimSpace(th.Title) == "" {
		th.Title = i18n.T(ctx, "새 작업", "New Thread")
	}
	if th.WorktreePath == "" && proj.Kind == model.ProjectChats {
		dir := filepath.Join(s.chatsFolder(th.MemberID), th.ID)
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return model.Thread{}, err
		}
		th.WorktreePath = dir
	}
	return s.store.CreateThread(th)
}

func memberOr(primary, fallback string) string {
	if s := strings.TrimSpace(primary); s != "" {
		return s
	}
	if s := strings.TrimSpace(fallback); s != "" {
		return s
	}
	return "local"
}

// subscribe registers a stream client for the thread. While a turn runs it also returns a snapshot of
// the turn so far, taken under the turn's lock so no event lands in both the snapshot and the channel.
func (s *Server) subscribe(threadID string) (chan model.StreamEvent, *model.StreamEvent) {
	ch := make(chan model.StreamEvent, subscriberBuffer)
	lt := s.turnFor(threadID)
	if lt != nil {
		lt.mu.Lock()
		defer lt.mu.Unlock()
	}
	s.subMu.Lock()
	if s.subs[threadID] == nil {
		s.subs[threadID] = make(map[chan model.StreamEvent]struct{})
	}
	s.subs[threadID][ch] = struct{}{}
	s.subMu.Unlock()
	// A thread reserved for a revert, or for a turn whose request is not stored yet, has nothing to show,
	// unless it is waiting to resume after a graceful restart and already holds paused work blocks.
	if lt == nil || lt.finished || lt.req.ThreadID == "" {
		if th, err := s.store.GetThread(threadID); err == nil && th.Status == model.ThreadRunning && th.PausedTurn != nil {
			started := th.PausedTurn.StartedAt
			if started == "" {
				started = time.Now().UTC().Format(time.RFC3339)
			}
			blocks := make([]model.TurnBlock, len(th.PausedTurn.Blocks))
			copy(blocks, th.PausedTurn.Blocks)
			return ch, &model.StreamEvent{
				Type:     "snapshot",
				ThreadID: threadID,
				Message: &model.Message{
					ID:        "live-" + threadID,
					ThreadID:  threadID,
					Role:      "assistant",
					Blocks:    blocks,
					CreatedAt: started,
				},
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			}
		}
		return ch, nil
	}
	snapshot := &model.StreamEvent{
		Type:     "snapshot",
		ThreadID: threadID,
		Message: &model.Message{
			ID:        "live-" + threadID,
			ThreadID:  threadID,
			Role:      "assistant",
			Blocks:    lt.timeline.Snapshot(),
			CreatedAt: lt.startedAt.UTC().Format(time.RFC3339),
		},
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	}
	for _, apr := range s.store.ListApprovals("", true) {
		if apr.ThreadID == threadID {
			pending := apr
			snapshot.Approval = &pending
			break
		}
	}
	s.qMu.Lock()
	for _, q := range s.pendingQuestions {
		if q.ThreadID == threadID && q.Status == "pending" {
			pending := q
			snapshot.Question = &pending
			break
		}
	}
	s.qMu.Unlock()
	return ch, snapshot
}

func (s *Server) unsubscribe(threadID string, ch chan model.StreamEvent) {
	s.subMu.Lock()
	if m := s.subs[threadID]; m != nil {
		delete(m, ch)
		if len(m) == 0 {
			delete(s.subs, threadID)
		}
	}
	s.subMu.Unlock()
}

func (s *Server) broadcast(ev model.StreamEvent) {
	s.subMu.Lock()
	defer s.subMu.Unlock()
	for ch := range s.subs[ev.ThreadID] {
		select {
		case ch <- ev:
		default:
			// A client this far behind would show a broken turn; drop it so it reconnects and resyncs.
			delete(s.subs[ev.ThreadID], ch)
			close(ch)
		}
	}
}

// closeSubscribers closes every open SSE stream for threadID without sending a terminal done/error event,
// so connected apps keep their live run open and reconnect once the restarted daemon is back up.
func (s *Server) closeSubscribers(threadID string) {
	s.subMu.Lock()
	defer s.subMu.Unlock()
	for ch := range s.subs[threadID] {
		delete(s.subs[threadID], ch)
		close(ch)
	}
	delete(s.subs, threadID)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	b, err := json.Marshal(payload)
	if err != nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"error":"marshal_failed"}`))
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(b)
}
