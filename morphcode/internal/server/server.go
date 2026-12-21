package server

import (
	"compress/gzip"
	"context"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"hash/fnv"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/figmabridge"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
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
	ProxyBaseURL string
	HostRuntime  string
	Orchestrator *harness.Orchestrator
	// LocalOnly serves programs on this machine only.
	LocalOnly bool
	// Titler names a new thread from its first request. Nil keeps the request's opening words as the title.
	Titler harness.Titler
	// NextPrompter suggests the user's next request after a turn answers. Nil leaves threads without one.
	NextPrompter harness.NextPrompter
	// NextPromptDistiller optionally overrides the per-member tiki-taka profile distiller.
	NextPromptDistiller harness.NextPromptProfileDistiller
	// AutoClassifier optionally overrides the lightweight LLM classifier used by Auto model routing.
	AutoClassifier harness.AutoClassifier
	// ExecutableIdentity optionally overrides the startup executable (dev, ino) tracked on local Mac bridges.
	ExecutableIdentity *ExecutableIdentity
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
	subs        map[string]map[*streamSubscriber]struct{}
	idempotency *idempotencyCache
	// turnMu guards turns and every change that adds to a thread's queue, so a queued request never waits on
	// a thread with no turn running.
	turnMu                 sync.Mutex
	turns                  map[string]*liveTurn
	pendingSnapshots       map[string]chan struct{}
	pendingApprovalResumes map[string][]model.Approval
	consumedApprovals      map[string]time.Time
	// stopping is set once the daemon is shutting down; no new turn starts after it.
	stopping             bool
	aprMu                sync.Mutex
	pendingApr           map[string]chan model.ApprovalDecision
	autoApprovalReceipts *autoApprovalReceiptCache
	qMu                  sync.Mutex
	pendingQ             map[string]chan model.QuestionResponse
	pendingQuestions     map[string]model.UserQuestion
	questionOwners       map[string]string
	termMu               sync.Mutex
	termSessions         map[string]*ptySession
	// terminalDetachTTL is how long a terminal session stays open with no client streaming it.
	terminalDetachTTL time.Duration
	settleScriptMu    sync.Mutex
	startedAt         time.Time
	seq               atomic.Int64
	// previews manages the daemon's managed lightweight preview runtime pool.
	previews *previewManager
	// repoLocks holds one lock per clone of a GitHub repository.
	repoLocks sync.Map
	// worktreeLocks holds one lock per thread worktree folder, which its cleanup and its restore take in turn.
	worktreeLocks sync.Map
	// worktreeRetireDelay is how long a thread's worktree outlives its archive or settle, which leaves time to undo it.
	worktreeRetireDelay time.Duration
	retireMu            sync.Mutex
	retireTimers        map[string]*time.Timer
	// folderReposOnce records the GitHub repository of local folder projects.
	folderReposOnce sync.Once
	// workerTurns tracks active turns so official-CLI orchestrators can invoke the loopback `morph-worker` MCP server.
	workerTurnMu       sync.RWMutex
	workerTurns        map[string]activeWorkerTurn
	workerThreadTokens map[string]string
	subagentMu         sync.RWMutex
	subagentTurns      map[string]*liveSubagentSession
	// Native Morph Swarm runtime (shared board, isolated worktree workers, loopback `morph-swarm` MCP).
	swarms            *swarmManager
	swarmTurnMu       sync.RWMutex
	swarmTurns        map[string]activeSwarmTurn
	swarmThreadTokens map[string]string
	// Native Morph Figma Desktop bridge (WebSocket hub + loopback `morph-figma` MCP).
	figmaHub          *figmabridge.Hub
	figmaTokenMu      sync.RWMutex
	figmaLocalToken   string
	figmaMemberTokens map[string]string
	figmaTurnMu       sync.RWMutex
	figmaTurns        map[string]activeFigmaTurn
	figmaThreadTokens map[string]string
	// Local 2-phase auto-memory manager, loopback `morph-memory` MCP tokens, and SSE fanout.
	memoryMgr          *memory.Manager
	memoryTurnMu       sync.RWMutex
	memoryTurns        map[string]activeMemoryTurn
	memoryThreadTokens map[string]string
	memorySubMu        sync.Mutex
	memorySubs         map[chan memorySSEEvent]struct{}
	// memberLangs remembers the latest Accept-Language seen per member for background tasks.
	langMu      sync.RWMutex
	memberLangs map[string]i18n.Lang
	// workflowMu guards workflow run cancellation handles and per-workflow webhook rate-limit windows.
	workflowMu       sync.Mutex
	workflowCancels  map[string]context.CancelFunc
	workflowRateHits map[string][]time.Time
	// O(1) state ETag generation counters and harness settings stat tracker.
	bootID           uint64
	globalStateGen   atomic.Uint64
	memberStateGens  sync.Map // string -> *atomic.Uint64
	harnessStatMu    sync.Mutex
	harnessStatState map[string]*harnessStatRecord
	// Short-TTL (15s) cache for GET /git/pr and /git/pr/details.
	prCache *prResponseCache
	// Per-member next-prompt profile distillation single-flight and throttle state.
	nextPromptLearnMu                  sync.Mutex
	nextPromptDistilling               map[string]bool
	nextPromptLastDistillAttempt       map[string]time.Time
	nextPromptDistillCooldown          time.Duration
	nextPromptMinBootstrapTransitions  int
	nextPromptMinFeedbackRefresh       int
	nextPromptMinNewTransitionsRefresh int
	// Per-thread next-prompt trigger cooldown and single-flight debounce state.
	nextPromptGuardMu     sync.Mutex
	nextPromptInFlight    map[string]bool
	nextPromptLastTrigger map[string]time.Time
	nextPromptMinInterval time.Duration
	// execID records the local Mac bridge's startup executable (dev, ino) so /health can report stale bundles.
	execID ExecutableIdentity
}

type harnessStatRecord struct {
	exists      bool
	modTimeNano int64
	size        int64
	gen         uint64
}

var serverBootSeq atomic.Uint64

type streamSubscriber struct {
	ch      chan model.StreamEvent
	evicted atomic.Bool
}

// midTurnModelSwitch captures a requested model/effort/access-mode change while a turn is running.
type midTurnModelSwitch struct {
	BlockID         string
	FromModel       string
	FromEffort      model.ReasoningEffort
	Model           string
	ReasoningEffort model.ReasoningEffort
	AccessMode      model.AccessMode
}

// liveTurn is one turn running on the daemon, independent of the request that started it.
// mu orders timeline updates with their broadcasts, so a client that subscribes mid-turn receives a
// snapshot that no later event repeats.
type liveTurn struct {
	id        string
	ctx       context.Context
	cancel    context.CancelFunc
	startedAt time.Time
	done      chan struct{}

	mu                   sync.Mutex
	timeline             *harness.TurnTimeline
	pendingSubagentLinks []pendingSubagentLink
	finished             bool
	// req is the turn's request, which input sent into the turn goes through.
	req harness.TurnRequest
	// requestMessageID is the stored message holding the request the turn answers.
	requestMessageID        string
	requestMessage          *model.Message
	requestPrevMessageID    string
	requestMessageCount     int
	memberPrompt            string
	memberQuote             string
	previousRequestID       string
	approvalResumeMessageID string
	// interrupt stops the provider call in progress without ending the turn.
	interrupt context.CancelFunc
	// pendingInput waits for the provider call to restart with it.
	pendingInput []model.PromptInput
	// pendingSwitch waits for the provider call to restart on a new model or reasoning effort.
	pendingSwitch *midTurnModelSwitch
	// closing is set once the turn takes no more input; input sent after that is queued.
	closing bool
	// pausing is set when the daemon stops the turn to restart.
	pausing bool
	// priorCheckpointID and priorFileChanges carry workspace changes recorded before a daemon restart.
	priorCheckpointID string
	priorFileChanges  []model.GitFileChange
	// namedFromPrompt records that this turn auto-named an untitled thread on start.
	namedFromPrompt bool
	namingDone      chan struct{}
	// lastUsagePersist throttles optional quiet SQLite crash-durability writes during long-running turns.
	lastUsagePersist time.Time

	// Set before done closes, for a request that waits for the turn.
	reply  model.Message
	thread model.Thread
	err    error
}

// subscriberBuffer is how far a stream client may fall behind before it is dropped to resync.
const subscriberBuffer = 2048

func New(st *store.Store, providers *router.ProviderStore, opts Options) *Server {
	home, _ := os.UserHomeDir()
	if opts.DataRoot == "" {
		opts.DataRoot = filepath.Join(home, ".morphcode")
	}
	if opts.ProxyBaseURL == "" {
		addr := opts.ListenAddr
		if addr == "" {
			addr = "127.0.0.1:4411"
		}
		if strings.HasPrefix(addr, ":") {
			addr = "127.0.0.1" + addr
		}
		opts.ProxyBaseURL = "http://" + addr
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
		agyAdapter := harness.NewAgyACPAdapter("")
		orch = &harness.Orchestrator{
			Providers: providers,
			Adapters: map[model.Provider]harness.Adapter{
				model.ProviderAgy:      agyAdapter,
				model.ProviderClaude:   native,
				model.ProviderCodex:    native,
				model.ProviderDeepSeek: native,
			},
			NativeCLIAdapters: map[model.Provider]harness.Adapter{
				model.ProviderAgy:    agyAdapter,
				model.ProviderClaude: harness.NewClaudeCLIAdapter(""),
				model.ProviderCodex:  harness.NewCodexAppServerAdapter(""),
			},
		}
	} else if orch.Providers == nil {
		orch.Providers = providers
	}

	var execID ExecutableIdentity
	if opts.ExecutableIdentity != nil {
		execID = *opts.ExecutableIdentity
	} else if opts.HostRuntime == "local-mac-bridge" || opts.HostRuntime == "local-macos" {
		if cur, ok := CurrentExecutableIdentity(); ok {
			execID = cur
		}
	}

	s := &Server{
		opts:                               opts,
		store:                              st,
		providers:                          providers,
		orch:                               orch,
		execID:                             execID,
		checkpoints:                        checkpoint.New(filepath.Join(opts.DataRoot, "checkpoints")),
		mux:                                http.NewServeMux(),
		subs:                               make(map[string]map[*streamSubscriber]struct{}),
		idempotency:                        newIdempotencyCache(),
		turns:                              make(map[string]*liveTurn),
		pendingSnapshots:                   make(map[string]chan struct{}),
		pendingApprovalResumes:             make(map[string][]model.Approval),
		consumedApprovals:                  make(map[string]time.Time),
		pendingApr:                         make(map[string]chan model.ApprovalDecision),
		autoApprovalReceipts:               newAutoApprovalReceiptCache(),
		pendingQ:                           make(map[string]chan model.QuestionResponse),
		pendingQuestions:                   make(map[string]model.UserQuestion),
		questionOwners:                     make(map[string]string),
		termSessions:                       make(map[string]*ptySession),
		terminalDetachTTL:                  defaultTerminalDetachTTL,
		previews:                           newPreviewManager(),
		worktreeRetireDelay:                defaultWorktreeRetireDelay,
		retireTimers:                       make(map[string]*time.Timer),
		workerTurns:                        make(map[string]activeWorkerTurn),
		workerThreadTokens:                 make(map[string]string),
		subagentTurns:                      make(map[string]*liveSubagentSession),
		startedAt:                          time.Now(),
		memberLangs:                        make(map[string]i18n.Lang),
		workflowCancels:                    make(map[string]context.CancelFunc),
		workflowRateHits:                   make(map[string][]time.Time),
		bootID:                             serverBootSeq.Add(1),
		harnessStatState:                   make(map[string]*harnessStatRecord),
		prCache:                            newPRResponseCache(),
		nextPromptDistilling:               make(map[string]bool),
		nextPromptLastDistillAttempt:       make(map[string]time.Time),
		nextPromptDistillCooldown:          defaultNextPromptDistillCooldown,
		nextPromptMinBootstrapTransitions:  defaultNextPromptMinBootstrapTransitions,
		nextPromptMinFeedbackRefresh:       defaultNextPromptMinFeedbackRefresh,
		nextPromptMinNewTransitionsRefresh: defaultNextPromptMinNewTransitionsRefresh,
		nextPromptInFlight:                 make(map[string]bool),
		nextPromptLastTrigger:              make(map[string]time.Time),
		nextPromptMinInterval:              defaultNextPromptMinInterval,
	}
	if s.opts.NextPrompter != nil {
		s.opts.NextPrompter = wrapServerNextPrompter(s, s.opts.NextPrompter)
	}
	s.globalStateGen.Store(1)
	s.initMemoryManager()
	s.initFigmaBridge()
	s.routes()
	return s
}

// Handler serves the daemon's API. The local bridge refuses web pages except allowed Figma Desktop plugin origins on the bridge WebSocket.
func (s *Server) Handler() http.Handler {
	base := withGzip(s.mux)
	if !s.opts.LocalOnly {
		return base
	}
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !isLoopbackHost(r.Host) {
			writeJSON(w, http.StatusForbidden, map[string]any{"error": "local_only"})
			return
		}
		if origin := r.Header.Get("Origin"); origin != "" {
			if !(r.URL.Path == figmabridge.BridgeWSPath && figmabridge.IsAllowedOrigin(origin)) {
				writeJSON(w, http.StatusForbidden, map[string]any{"error": "local_only"})
				return
			}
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
		strings.Contains(p, "/attachments/") ||
		strings.HasSuffix(p, "/stream") ||
		strings.HasSuffix(p, "/content") ||
		p == "/v1/code/events" ||
		p == "/v1/code/memory/events"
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

// isDirectLocalCall reports whether a program on this machine sent the request itself.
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

	// Loopback MCP & Figma Desktop Bridge routes
	s.mux.HandleFunc(harness.WorkerMCPPath, s.handleWorkerMCP)
	s.mux.HandleFunc(harness.SwarmMCPPath, s.handleSwarmMCP)
	s.mux.HandleFunc(harness.FigmaMCPPath, s.handleFigmaMCP)
	s.mux.HandleFunc(figmabridge.BridgeWSPath, s.handleFigmaBridgeWS)
	s.mux.HandleFunc("GET /v1/code/figma/status", s.auth(s.handleFigmaStatus))
	s.mux.HandleFunc("POST /v1/code/figma/token", s.auth(s.handleFigmaBridgeToken))
	s.mux.HandleFunc("POST /v1/code/figma/call", s.auth(s.handleFigmaCall))
	s.registerMemoryRoutes()

	// Morph Code Workspace API
	s.mux.HandleFunc("GET /v1/code/state", s.auth(s.handleGetState))
	s.mux.HandleFunc("GET /v1/code/models", s.auth(s.handleListModels))
	s.mux.HandleFunc("GET /v1/code/projects", s.auth(s.handleListProjects))
	s.mux.HandleFunc("POST /v1/code/projects", s.auth(s.handleCreateProject))
	s.mux.HandleFunc("DELETE /v1/code/projects/{id}", s.auth(s.handleDeleteProject))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/exec", s.auth(s.handleExecCommand))
	s.mux.HandleFunc("POST /v1/code/projects/{id}/uploads", s.auth(s.withIdempotency(false, s.handleUploadProjectFile)))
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
	s.registerMultiRepoRoutes()

	s.mux.HandleFunc("GET /v1/code/threads", s.auth(s.handleListThreads))
	s.mux.HandleFunc("POST /v1/code/threads", s.auth(s.withIdempotency(false, s.handleCreateThread)))
	s.mux.HandleFunc("PATCH /v1/code/threads/{id}", s.auth(s.handlePatchThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/snooze", s.auth(s.handleSnoozeThread))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/goal", s.auth(s.handleGetThreadGoal))
	s.mux.HandleFunc("PUT /v1/code/threads/{id}/goal", s.auth(s.handlePutThreadGoal))
	s.mux.HandleFunc("PATCH /v1/code/threads/{id}/goal", s.auth(s.handlePatchThreadGoal))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/goal", s.auth(s.handleDeleteThreadGoal))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}", s.auth(s.handleDeleteThread))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/messages", s.auth(s.handleListMessages))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/messages", s.auth(s.withIdempotency(true, s.handleSendMessage)))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/stream", s.auth(s.handleStreamThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/cancel", s.auth(s.handleCancelThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/plugin-approvals", s.auth(s.handleCreatePluginApproval))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/steer", s.auth(s.withIdempotency(true, s.handleSteerThread)))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/switch-model", s.auth(s.withIdempotency(true, s.handleSwitchThreadModel)))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue", s.auth(s.withIdempotency(true, s.handleQueueAdd)))
	s.mux.HandleFunc("PATCH /v1/code/threads/{id}/queue/{itemId}", s.auth(s.handleQueueEdit))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/queue/{itemId}", s.auth(s.handleQueueDelete))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue/reorder", s.auth(s.handleQueueReorder))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/queue/{itemId}/send", s.auth(s.handleQueueSendNow))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/rewind", s.auth(s.handleRewindThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/revert", s.auth(s.handleRevertTurn))
	s.registerSnapshotRoutes()
	s.mux.HandleFunc("POST /v1/code/threads/{id}/fork", s.auth(s.handleForkThreadNative))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/side", s.auth(s.handleCreateSideChat))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/promote", s.auth(s.handlePromoteSideChat))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/compact", s.auth(s.handleCompactThread))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/visuals", s.auth(s.handleEmitVisual))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/secret-requests", s.auth(s.handleCreateSecretRequest))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/regenerate-title", s.auth(s.handleRegenerateTitle))
	s.registerHandoffRoutes()
	s.mux.HandleFunc("GET /v1/code/slash-commands", s.auth(s.handleListSlashCommands))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/delegate", s.auth(s.withIdempotency(true, s.handleDelegateThread)))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/children", s.auth(s.handleListChildThreads))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/merge-back", s.auth(s.handleMergeBackThread))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/swarm", s.auth(s.handleGetThreadSwarm))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/swarm/workers/{name}/kill", s.auth(s.handleKillSwarmWorker))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/watch-pr", s.auth(s.handleWatchPR))
	s.mux.HandleFunc("DELETE /v1/code/threads/{id}/watch-pr", s.auth(s.handleUnwatchPR))
	s.mux.HandleFunc("POST /v1/code/threads/{id}/pr-guide", s.auth(s.handleGeneratePRGuide))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/pr-guide", s.auth(s.handleGetPRGuide))
	s.mux.HandleFunc("POST /v1/code/webhooks/github", s.auth(s.handleGitHubWebhook))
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
	s.registerWorkflowRoutes()
	s.registerThreadGroupRoutes()
	s.registerPreviewRoutes()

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
		return "default"
	}
	return m
}

func ownedBy(ownerID, memberID string) bool {
	return ownerID == "" || ownerID == memberID
}

func isStandaloneLocalMember(id string) bool {
	return id == "" || id == "local" || id == "default"
}

func (s *Server) recordOwnedBy(ownerID, memberID string) bool {
	if ownedBy(ownerID, memberID) {
		return true
	}
	return s.opts.LocalOnly && (isStandaloneLocalMember(ownerID) || isStandaloneLocalMember(memberID))
}

func (s *Server) hostRuntime() string {
	hostRuntime := strings.TrimSpace(s.opts.HostRuntime)
	if hostRuntime != "" {
		return hostRuntime
	}
	if runtime.GOOS == "darwin" {
		return "local-macos"
	}
	return "local-daemon"
}

func (s *Server) listMemberProjects(memberID string) []model.Project {
	if !s.opts.LocalOnly {
		return s.store.ListProjects(memberID)
	}
	out := make([]model.Project, 0)
	for _, p := range s.store.ListProjects("") {
		if s.recordOwnedBy(p.MemberID, memberID) {
			out = append(out, p)
		}
	}
	return out
}

func (s *Server) listMemberThreads(memberID, projectID string) []model.Thread {
	if !s.opts.LocalOnly {
		return s.store.ListThreads(memberID, projectID)
	}
	out := make([]model.Thread, 0)
	for _, th := range s.store.ListThreads("", projectID) {
		if s.recordOwnedBy(th.MemberID, memberID) {
			out = append(out, th)
		}
	}
	return out
}

func (s *Server) listMemberApprovals(memberID string, pendingOnly bool) []model.Approval {
	if !s.opts.LocalOnly {
		return s.store.ListApprovals(memberID, pendingOnly)
	}
	out := make([]model.Approval, 0)
	for _, apr := range s.store.ListApprovals("", pendingOnly) {
		if s.recordOwnedBy(apr.MemberID, memberID) {
			out = append(out, apr)
		}
	}
	return out
}

func (s *Server) listThreadApprovals(memberID, threadID string) []model.Approval {
	all := s.store.ListApprovalsByThread(threadID)
	out := make([]model.Approval, 0, len(all))
	for _, apr := range all {
		if s.recordOwnedBy(apr.MemberID, memberID) {
			out = append(out, apr)
		}
	}
	return out
}

func (s *Server) listMemberSchedules(memberID string) []model.Schedule {
	var all []model.Schedule
	if !s.opts.LocalOnly {
		all = s.store.ListSchedules(memberID)
	} else {
		all = s.store.ListSchedules("")
	}
	out := make([]model.Schedule, 0, len(all))
	for _, sc := range all {
		if !s.opts.LocalOnly || s.recordOwnedBy(sc.MemberID, memberID) {
			out = append(out, sc)
		}
	}
	return out
}

func (s *Server) memberThread(r *http.Request, id string) (model.Thread, bool) {
	th, err := s.store.GetThread(id)
	if err != nil || !s.recordOwnedBy(th.MemberID, memberFromReq(r)) {
		return model.Thread{}, false
	}
	return th, true
}

func (s *Server) memberProject(r *http.Request, id string) (model.Project, bool) {
	proj, err := s.store.GetProject(id)
	if err != nil || !s.recordOwnedBy(proj.MemberID, memberFromReq(r)) {
		return model.Project{}, false
	}
	return proj, true
}

func (s *Server) memberArtifact(r *http.Request, id string) (model.Artifact, bool) {
	art, err := s.store.GetArtifact(id)
	if err != nil || !s.recordOwnedBy(art.MemberID, memberFromReq(r)) {
		return model.Artifact{}, false
	}
	return art, true
}

func (s *Server) memberArtifacts(memberID string) []model.Artifact {
	artifacts := []model.Artifact{}
	for _, art := range s.store.ListArtifacts("", "") {
		if !s.recordOwnedBy(art.MemberID, memberID) {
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
	resp := map[string]any{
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
	}
	if s.isLocalMacBridge() && s.execID.ID != "" {
		st := CheckExecutableStatus(s.execID)
		resp["executableIdentity"] = s.execID.ID
		resp["executableStale"] = st.Stale
	}
	writeJSON(w, http.StatusOK, resp)
}

func (s *Server) activeTurnCount() int {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	return len(s.turns)
}

func (s *Server) bumpGlobalStateGen() {
	if s == nil {
		return
	}
	s.globalStateGen.Add(1)
}

func (s *Server) bumpMemberStateGen(memberID string) {
	if s == nil {
		return
	}
	m := strings.TrimSpace(memberID)
	if m == "" || s.opts.LocalOnly {
		s.globalStateGen.Add(1)
	}
	if m == "" {
		return
	}
	if v, ok := s.memberStateGens.Load(m); ok {
		v.(*atomic.Uint64).Add(1)
		return
	}
	actual, _ := s.memberStateGens.LoadOrStore(m, &atomic.Uint64{})
	actual.(*atomic.Uint64).Add(1)
}

func (s *Server) readMemberStateGen(memberID string) uint64 {
	if s == nil {
		return 0
	}
	if v, ok := s.memberStateGens.Load(strings.TrimSpace(memberID)); ok {
		return v.(*atomic.Uint64).Load()
	}
	return 0
}

func (s *Server) harnessSettingsStatGen(memberID string) uint64 {
	path := s.harnessSettingsPath(memberID, "")
	var exists bool
	var modNano, size int64
	if info, err := os.Stat(path); err == nil {
		exists = true
		modNano = info.ModTime().UnixNano()
		size = info.Size()
	}
	s.harnessStatMu.Lock()
	defer s.harnessStatMu.Unlock()
	rec, ok := s.harnessStatState[memberID]
	if !ok {
		rec = &harnessStatRecord{exists: exists, modTimeNano: modNano, size: size}
		if exists {
			rec.gen = 1
		}
		s.harnessStatState[memberID] = rec
		return rec.gen
	}
	if rec.exists != exists || rec.modTimeNano != modNano || rec.size != size {
		rec.exists = exists
		rec.modTimeNano = modNano
		rec.size = size
		rec.gen++
	}
	return rec.gen
}

func (s *Server) stateScopeHash(memberID string, flags uint8) uint32 {
	h := fnv.New32a()
	var buf [9]byte
	b := s.bootID
	buf[0] = byte(b)
	buf[1] = byte(b >> 8)
	buf[2] = byte(b >> 16)
	buf[3] = byte(b >> 24)
	buf[4] = byte(b >> 32)
	buf[5] = byte(b >> 40)
	buf[6] = byte(b >> 48)
	buf[7] = byte(b >> 56)
	buf[8] = flags
	_, _ = h.Write(buf[:])
	_, _ = h.Write([]byte(memberID))
	return h.Sum32()
}

func (s *Server) stateETag(r *http.Request, memberID string) string {
	includeSide := r.URL.Query().Get("includeSide") == "true"
	includeSubagent := r.URL.Query().Get("includeSubagent") == "true"
	var storeMemberGen, storeGlobalGen uint64
	if s.opts.LocalOnly {
		storeMemberGen = s.store.AnyGeneration()
		if includeSubagent {
			storeMemberGen += s.store.AnySubagentGeneration()
		}
	} else {
		storeMemberGen, storeGlobalGen = s.store.StateGeneration(memberID)
		if includeSubagent {
			subMember, subGlobal := s.store.SubagentGeneration(memberID)
			storeMemberGen += subMember
			storeGlobalGen += subGlobal
		}
	}
	memberGen := storeMemberGen + s.readMemberStateGen(memberID) + s.harnessSettingsStatGen(memberID)
	globalGen := s.globalStateGen.Load() + storeGlobalGen + harness.NativeCLIAvailabilityGen()
	if s.orch != nil {
		if agyAd, ok := s.orch.Adapters[model.ProviderAgy].(*harness.AgyACPAdapter); ok && agyAd != nil {
			globalGen += agyAd.ModelsGeneration()
		}
	}
	lang := i18n.FromContext(r.Context())
	var flags uint8
	if includeSide {
		flags |= 1
	}
	if includeSubagent {
		flags |= 2
	}
	return fmt.Sprintf(`W/"st-%d-%d-%s-%x"`, memberGen, globalGen, lang, s.stateScopeHash(memberID, flags))
}

func (s *Server) listThreadsETag(memberID, projectID string, includeSide, includeSubagent bool) string {
	var storeMemberGen, storeGlobalGen uint64
	if s.opts.LocalOnly {
		storeMemberGen = s.store.AnyGeneration()
		if includeSubagent {
			storeMemberGen += s.store.AnySubagentGeneration()
		}
	} else {
		storeMemberGen, storeGlobalGen = s.store.StateGeneration(memberID)
		if includeSubagent {
			subMember, subGlobal := s.store.SubagentGeneration(memberID)
			storeMemberGen += subMember
			storeGlobalGen += subGlobal
		}
	}
	var flags uint8
	if includeSide {
		flags |= 1
	}
	if includeSubagent {
		flags |= 2
	}
	h := fnv.New32a()
	var buf [9]byte
	b := s.bootID
	buf[0] = byte(b)
	buf[1] = byte(b >> 8)
	buf[2] = byte(b >> 16)
	buf[3] = byte(b >> 24)
	buf[4] = byte(b >> 32)
	buf[5] = byte(b >> 40)
	buf[6] = byte(b >> 48)
	buf[7] = byte(b >> 56)
	buf[8] = flags
	_, _ = h.Write(buf[:])
	_, _ = h.Write([]byte(memberID))
	_, _ = h.Write([]byte{0})
	_, _ = h.Write([]byte(projectID))
	return fmt.Sprintf(`W/"th-%d-%d-%x"`, storeMemberGen, storeGlobalGen, h.Sum32())
}

func (s *Server) handleGetState(w http.ResponseWriter, r *http.Request) {
	memberID := memberFromReq(r)
	if inm := r.Header.Get("If-None-Match"); inm != "" {
		etag := s.stateETag(r, memberID)
		if etagMatches(inm, etag) {
			w.Header().Set("ETag", etag)
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}
	if _, err := s.chatsProject(r.Context(), memberID); err != nil {
		log.Printf("state: conversations project for %s: %v", memberID, err)
	}
	etag := s.stateETag(r, memberID)
	projects := s.listMemberProjects(memberID)
	allThreads := s.listMemberThreads(memberID, "")
	activeThreadIDs := make(map[string]struct{}, len(allThreads))
	for _, t := range allThreads {
		if strings.TrimSpace(t.ArchivedAt) == "" {
			activeThreadIDs[t.ID] = struct{}{}
		}
	}
	threads := allThreads
	includeSide := r.URL.Query().Get("includeSide") == "true"
	includeSubagent := r.URL.Query().Get("includeSubagent") == "true"
	threads = slices.DeleteFunc(threads, func(t model.Thread) bool {
		if t.IsSide() && !includeSide {
			return true
		}
		if t.IsSubagent() && !includeSubagent {
			return true
		}
		return false
	})
	rawApprovals := s.listMemberApprovals(memberID, false)
	approvals := make([]model.Approval, 0, len(rawApprovals))
	for _, apr := range rawApprovals {
		if apr.Status == model.ApprovalPending {
			approvals = append(approvals, apr)
			continue
		}
		if isAutoApprovedStateNoise(apr) {
			continue
		}
		if _, active := activeThreadIDs[apr.ThreadID]; active {
			approvals = append(approvals, apr)
		}
	}
	rawArtifacts := s.memberArtifacts(memberID)
	artifacts := make([]model.Artifact, 0, len(rawArtifacts))
	for _, art := range rawArtifacts {
		if art.ThreadID == "" {
			artifacts = append(artifacts, art)
			continue
		}
		if _, active := activeThreadIDs[art.ThreadID]; active {
			artifacts = append(artifacts, art)
		}
	}
	plugins := s.store.ListPlugins(memberID)
	if plugins == nil {
		plugins = []model.PluginConnection{}
	}
	harnessSettings := s.LoadHarnessSettings(memberID, "")
	var composerDefaults map[string]any
	if harnessSettings.DefaultModel != "" || len(harnessSettings.DefaultEffortByModel) > 0 {
		composerDefaults = map[string]any{
			"defaultModel":  harnessSettings.DefaultModel,
			"effortByModel": harnessSettings.DefaultEffortByModel,
		}
	}
	statePayload := map[string]any{
		"memberId":        memberID,
		"hostRuntime":     s.hostRuntime(),
		"projects":        projects,
		"threads":         wireThreads(threads),
		"approvals":       approvals,
		"questions":       s.listPendingQuestions(memberID, ""),
		"artifacts":       artifacts,
		"plugins":         plugins,
		"accounts":        []model.AccountPublicView{},
		"availableModels": s.buildAvailableModelsWith(r.Context(), memberID, nil, &harnessSettings),
		"schedules":       s.listMemberSchedules(memberID),
		"daemonVersion":   Version,
		"capabilities":    daemonCapabilities(),
		"approvalRules":   s.store.ListApprovalRules(memberID),
		"cliAvailable":    harness.DetectNativeCLIAvailability(),
		"providerKeys":    s.providers.BuiltinKeyStatus(),
	}
	if composerDefaults != nil {
		statePayload["composerDefaults"] = composerDefaults
	}
	if harnessSettings.TitleAutoRefresh != nil {
		statePayload["titleAutoRefresh"] = *harnessSettings.TitleAutoRefresh
	}
	w.Header().Set("ETag", etag)
	writeJSON(w, http.StatusOK, statePayload)
}

func (s *Server) chatsProject(ctx context.Context, memberID string) (model.Project, error) {
	return s.store.EnsureChatsProject(memberID, model.Project{
		Name:          i18n.T(ctx, "대화", "Chats"),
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
	if s.previews != nil {
		s.previews.stopAll()
	}
	if s.memoryMgr != nil {
		s.memoryMgr.Close()
	}
	_ = s.orch.Close()
}

func (s *Server) chatsFolder(memberID string) string {
	return filepath.Join(s.memberWorkspaceRoot(memberID), "chats")
}

func (s *Server) createThread(ctx context.Context, proj model.Project, th model.Thread, _ string) (model.Thread, error) {
	if th.ID == "" {
		th.ID = store.NewThreadID()
	}
	if strings.TrimSpace(th.Title) == "" {
		th.Title = i18n.T(ctx, "새 스레드", "New Thread")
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

func (s *Server) subscribe(threadID string) (chan model.StreamEvent, *model.StreamEvent) {
	sub, snapshot := s.subscribeStream(threadID)
	return sub.ch, snapshot
}

func (s *Server) subscribeStream(threadID string) (*streamSubscriber, *model.StreamEvent) {
	sub := &streamSubscriber{ch: make(chan model.StreamEvent, subscriberBuffer)}
	lt := s.turnFor(threadID)
	var subTurn *liveSubagentSession
	if lt != nil {
		lt.mu.Lock()
		defer lt.mu.Unlock()
	} else if st := s.subagentTurnFor(threadID); st != nil {
		subTurn = st
		subTurn.mu.Lock()
		defer subTurn.mu.Unlock()
	}
	s.subMu.Lock()
	if s.subs[threadID] == nil {
		s.subs[threadID] = make(map[*streamSubscriber]struct{})
	}
	s.subs[threadID][sub] = struct{}{}
	s.subMu.Unlock()
	if subTurn != nil && !subTurn.finished {
		return sub, &model.StreamEvent{
			Type:     "snapshot",
			ThreadID: threadID,
			Message: &model.Message{
				ID:        "live-" + threadID,
				ThreadID:  threadID,
				Role:      "assistant",
				Blocks:    subTurn.timeline.Snapshot(),
				CreatedAt: subTurn.startedAt.UTC().Format(time.RFC3339),
			},
			Timestamp: time.Now().UTC().Format(time.RFC3339),
		}
	}
	if lt == nil || lt.finished || lt.req.ThreadID == "" {
		if th, err := s.store.GetThread(threadID); err == nil && th.Status == model.ThreadRunning && th.PausedTurn != nil {
			started := th.PausedTurn.StartedAt
			if started == "" {
				started = time.Now().UTC().Format(time.RFC3339)
			}
			blocks := make([]model.TurnBlock, len(th.PausedTurn.Blocks))
			copy(blocks, th.PausedTurn.Blocks)
			snap := &model.StreamEvent{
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
			if msgs := s.store.ListMessages(threadID); len(msgs) > 0 && msgs[len(msgs)-1].Role == "user" {
				last := msgs[len(msgs)-1]
				snap.UserMessage = &last
				if len(msgs) >= 2 {
					snap.PrevMessageID = msgs[len(msgs)-2].ID
				}
				snap.MessageCount = len(msgs)
			}
			return sub, snap
		}
		return sub, nil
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
	if lt.requestMessage != nil {
		reqCopy := *lt.requestMessage
		snapshot.UserMessage = &reqCopy
		snapshot.PrevMessageID = lt.requestPrevMessageID
		snapshot.MessageCount = lt.requestMessageCount
	}
	for _, apr := range s.store.ListApprovalsByThread(threadID) {
		if apr.Status == model.ApprovalPending {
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
	return sub, snapshot
}

func (s *Server) unsubscribe(threadID string, ch chan model.StreamEvent) {
	s.subMu.Lock()
	if m := s.subs[threadID]; m != nil {
		for sub := range m {
			if sub.ch == ch {
				delete(m, sub)
				break
			}
		}
		if len(m) == 0 {
			delete(s.subs, threadID)
		}
	}
	s.subMu.Unlock()
}

func (s *Server) unsubscribeStream(threadID string, sub *streamSubscriber) {
	s.subMu.Lock()
	if m := s.subs[threadID]; m != nil {
		delete(m, sub)
		if len(m) == 0 {
			delete(s.subs, threadID)
		}
	}
	s.subMu.Unlock()
}

func (s *Server) broadcast(ev model.StreamEvent) {
	s.subMu.Lock()
	defer s.subMu.Unlock()
	for sub := range s.subs[ev.ThreadID] {
		select {
		case sub.ch <- ev:
		default:
			sub.evicted.Store(true)
			delete(s.subs[ev.ThreadID], sub)
			close(sub.ch)
		}
	}
}

func (s *Server) closeSubscribers(threadID string) {
	s.subMu.Lock()
	defer s.subMu.Unlock()
	for sub := range s.subs[threadID] {
		delete(s.subs[threadID], sub)
		close(sub.ch)
	}
	delete(s.subs, threadID)
}

func writeJSONWithETag(w http.ResponseWriter, r *http.Request, status int, payload any) {
	b, err := json.Marshal(payload)
	if err != nil {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`{"error":"marshal_failed"}`))
		return
	}
	sum := sha256.Sum256(b)
	etag := `W/"` + hex.EncodeToString(sum[:8]) + `"`
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_, _ = w.Write(b)
}

func etagMatches(headerVal, current string) bool {
	headerVal = strings.TrimSpace(headerVal)
	if headerVal == "" {
		return false
	}
	if headerVal == "*" {
		return true
	}
	normCurrent := strings.TrimPrefix(current, "W/")
	for _, part := range strings.Split(headerVal, ",") {
		candidate := strings.TrimSpace(part)
		if candidate == current || strings.TrimPrefix(candidate, "W/") == normCurrent {
			return true
		}
	}
	return false
}

func (s *Server) isTurnActive(threadID string) bool {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	return s.turns[threadID] != nil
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

const (
	defaultNextPromptMinInterval = 15 * time.Second
)

type guardedNextPrompter struct {
	srv  *Server
	base harness.NextPrompter
}

type guardedNextPrompterWithDistiller struct {
	*guardedNextPrompter
	distiller harness.NextPromptProfileDistiller
}

func (g *guardedNextPrompterWithDistiller) DistillNextPromptProfile(ctx context.Context, req harness.NextPromptProfileRequest) (string, error) {
	return g.distiller.DistillNextPromptProfile(ctx, req)
}

func wrapServerNextPrompter(s *Server, base harness.NextPrompter) harness.NextPrompter {
	if base == nil {
		return nil
	}
	g := &guardedNextPrompter{srv: s, base: base}
	if d, ok := base.(harness.NextPromptProfileDistiller); ok {
		return &guardedNextPrompterWithDistiller{guardedNextPrompter: g, distiller: d}
	}
	return g
}

func (g *guardedNextPrompter) SuggestNextPrompt(ctx context.Context, req harness.NextPromptRequest) (string, error) {
	if strings.TrimSpace(req.Reply) == "" {
		return "", nil
	}
	if g.srv != nil {
		if !g.srv.isNextPromptTriggerEligible(req.ThreadID, req.MemberID) {
			return "", nil
		}
		release, ok := g.srv.acquireNextPromptSlot(req.ThreadID)
		if !ok {
			return "", nil
		}
		defer release()
	}
	return g.base.SuggestNextPrompt(ctx, req)
}

func (s *Server) isNextPromptTriggerEligible(threadID, memberID string) bool {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" || s.store == nil {
		return true
	}
	th, err := s.store.GetThread(threadID)
	if err != nil {
		return false
	}
	if th.IsHiddenChild() || strings.TrimSpace(th.ParentThreadID) != "" {
		return false
	}
	if strings.TrimSpace(th.ScheduleID) != "" {
		return false
	}
	msgs := s.store.ListMessages(threadID)
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			if strings.TrimSpace(msgs[i].ScheduleID) != "" {
				return false
			}
			break
		}
	}
	if s.isWorkflowRunThread(threadID, th.MemberID, memberID) {
		return false
	}
	return true
}

func (s *Server) isWorkflowRunThread(threadID, threadMemberID, reqMemberID string) bool {
	checked := ""
	for _, m := range []string{strings.TrimSpace(threadMemberID), strings.TrimSpace(reqMemberID)} {
		if m == "" || m == checked {
			continue
		}
		checked = m
		for _, run := range s.store.ListWorkflowRuns(m, "", "", false, 200) {
			if run.ThreadID == threadID {
				return true
			}
		}
	}
	return false
}

func (s *Server) acquireNextPromptSlot(threadID string) (func(), bool) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return func() {}, true
	}
	now := time.Now()
	s.nextPromptGuardMu.Lock()
	if s.nextPromptInFlight[threadID] {
		s.nextPromptGuardMu.Unlock()
		return nil, false
	}
	minInterval := s.nextPromptMinInterval
	if minInterval > 0 {
		if last, ok := s.nextPromptLastTrigger[threadID]; ok && now.Sub(last) < minInterval {
			s.nextPromptGuardMu.Unlock()
			return nil, false
		}
	}
	s.nextPromptInFlight[threadID] = true
	s.nextPromptLastTrigger[threadID] = now
	if len(s.nextPromptLastTrigger) > 512 {
		cutoff := now.Add(-max(minInterval, time.Minute))
		for id, ts := range s.nextPromptLastTrigger {
			if ts.Before(cutoff) && !s.nextPromptInFlight[id] {
				delete(s.nextPromptLastTrigger, id)
			}
		}
	}
	s.nextPromptGuardMu.Unlock()
	return func() {
		s.nextPromptGuardMu.Lock()
		delete(s.nextPromptInFlight, threadID)
		s.nextPromptGuardMu.Unlock()
	}, true
}
