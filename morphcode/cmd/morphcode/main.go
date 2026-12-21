package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/http"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strings"
	"syscall"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/server"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func main() {
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(2)
	}
	sub := os.Args[1]
	args := os.Args[2:]

	switch sub {
	case "start":
		runStart(args)
	case "stop":
		runStop(args)
	case "status":
		runStatus(args)
	case "serve":
		runServe(args)
	case "bridge":
		runBridge(args)
	case "doctor":
		runDoctor()
	case "version", "--version", "-v":
		fmt.Printf("morphcode v%s (%s/%s)\n", server.Version, runtime.GOOS, runtime.GOARCH)
	case "help", "--help", "-h":
		printUsage()
	default:
		fmt.Fprintf(os.Stderr, "unknown command: %s\n", sub)
		printUsage()
		os.Exit(2)
	}
}

func configureRuntimeMemory(softLimitMiB int64) {
	if strings.TrimSpace(os.Getenv("GOGC")) == "" {
		debug.SetGCPercent(50)
	}
	if strings.TrimSpace(os.Getenv("GOMEMLIMIT")) == "" && softLimitMiB > 0 {
		debug.SetMemoryLimit(softLimitMiB << 20)
	}
}

func printUsage() {
	fmt.Print(`morphcode — local-first Go coding-agent daemon for Morph Code

Usage:
  morphcode start   [--listen 127.0.0.1:4415] [--data-dir ~/.morph-code]
  morphcode stop    [--data-dir ~/.morph-code]
  morphcode status  [--url <url>] [--json]
  morphcode serve   [--listen 127.0.0.1:4415] [--data-dir ~/.morph-code]
  morphcode bridge  [--listen 127.0.0.1:4415] [--data-dir ~/.morph-code]
  morphcode doctor
  morphcode version
`)
}

func defaultDataDir() string {
	if env := os.Getenv("MORPHCODE_DATA_DIR"); env != "" {
		return env
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".morph-code")
}

func applyDefaultMemoryLimit(bytes int64) {
	if strings.TrimSpace(os.Getenv("GOMEMLIMIT")) != "" {
		return
	}
	debug.SetMemoryLimit(bytes)
}

func runServe(args []string) {
	configureRuntimeMemory(192)
	fs := flag.NewFlagSet("serve", flag.ExitOnError)
	listen := fs.String("listen", defaultListenAddr, "listen address")
	dataDir := fs.String("data-dir", defaultDataDir(), "state and configuration directory")
	token := fs.String("token", os.Getenv("MORPHCODE_API_TOKEN"), "optional bearer token (or MORPHCODE_API_TOKEN)")
	_ = fs.Parse(args)

	st, err := store.NewStore(filepath.Join(*dataDir, "state.db"))
	if err != nil {
		log.Fatalf("init store: %v", err)
	}
	defer st.Close()

	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(*dataDir, "providers.json")); err != nil {
		log.Fatalf("init providers config: %v", err)
	}

	apiToken := strings.TrimSpace(*token)
	harness.ScrubDaemonSecrets()

	srv := server.New(st, providers, server.Options{
		ListenAddr: *listen,
		DataRoot:   *dataDir,
		APIToken:   apiToken,
		LocalOnly:  true,
	})
	httpSrv := &http.Server{
		Addr:              *listen,
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
	}
	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatalf("listen failed: %v", err)
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()

	go srv.WarmUp(ctx)
	go srv.RunScheduler(ctx)
	go srv.RunPRWatcher(ctx)
	go srv.StartIdleWorkerReaper(ctx, 5*time.Minute, 30*time.Minute)
	srv.StartMemoryWorker(ctx)

	go func() {
		log.Printf("morphcode daemon v%s listening on http://%s (data=%s)",
			server.Version, *listen, *dataDir)
		if err := httpSrv.Serve(ln); err != nil && err != http.ErrServerClosed {
			log.Fatalf("listen failed: %v", err)
		}
	}()
	srv.ResumeInterruptedTurns()
	srv.ResumeWorkflowRuns()
	srv.ResumeWorktreeRetires()

	<-ctx.Done()
	drainTimeout := 15 * time.Second
	if raw := strings.TrimSpace(os.Getenv("MORPHCODE_DRAIN_TIMEOUT")); raw != "" {
		if d, err := time.ParseDuration(raw); err == nil && d > 0 {
			drainTimeout = d
		}
	}
	shutDown(srv, httpSrv, drainTimeout)
}

// turnPauseTimeout is how long a stopping daemon waits for its running turns to store their work.
const turnPauseTimeout = 10 * time.Second

// shutDown pauses the running turns, which the next daemon resumes, and then stops serving within drainTimeout.
func shutDown(srv *server.Server, httpSrv *http.Server, drainTimeout time.Duration) {
	srv.PauseTurnsForRestart(turnPauseTimeout)
	shutdownCtx, cancel := context.WithTimeout(context.Background(), drainTimeout)
	defer cancel()
	_ = httpSrv.Shutdown(shutdownCtx)
	srv.DrainAndClose(shutdownCtx)
}

func runBridge(args []string) {
	configureRuntimeMemory(128)
	fs := flag.NewFlagSet("bridge", flag.ExitOnError)
	listen := fs.String("listen", defaultListenAddr, "local daemon listen address")
	dataDir := fs.String("data-dir", defaultDataDir(), "local daemon state directory")
	token := fs.String("token", os.Getenv("MORPHCODE_BRIDGE_TOKEN"), "local bearer token (default: <data-dir>/bridge-token)")
	_ = fs.Parse(args)

	st, err := store.NewStore(filepath.Join(*dataDir, "bridge-state.db"))
	if err != nil {
		log.Fatalf("init store: %v", err)
	}
	defer st.Close()

	providers := router.NewProviderStore()
	if err := providers.AttachStore(filepath.Join(*dataDir, "providers.json")); err != nil {
		log.Fatalf("init providers config: %v", err)
	}

	ln, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatalf("listen failed: %v", err)
	}
	bridgeToken := strings.TrimSpace(*token)
	if bridgeToken == "" {
		if bridgeToken, err = loadOrCreateBridgeToken(*dataDir); err != nil {
			log.Fatalf("bridge token: %v", err)
		}
	}
	harness.ScrubDaemonSecrets()

	srv := server.New(st, providers, server.Options{
		ListenAddr:  *listen,
		DataRoot:    *dataDir,
		APIToken:    bridgeToken,
		HostRuntime: "local-macos",
		LocalOnly:   true,
	})
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	go srv.WarmUp(ctx)
	go srv.RunScheduler(ctx)
	go srv.RunPRWatcher(ctx)
	go srv.StartIdleWorkerReaper(ctx, 5*time.Minute, 30*time.Minute)
	srv.StartMemoryWorker(ctx)

	httpSrv := &http.Server{
		Handler:           srv.Handler(),
		ReadHeaderTimeout: 15 * time.Second,
	}
	go func() {
		log.Printf("morphcode local daemon v%s listening on http://%s", server.Version, *listen)
		if err := httpSrv.Serve(ln); err != nil && err != http.ErrServerClosed {
			log.Fatalf("listen failed: %v", err)
		}
	}()
	srv.ResumeInterruptedTurns()
	srv.ResumeWorkflowRuns()
	srv.ResumeWorktreeRetires()
	<-ctx.Done()
	shutDown(srv, httpSrv, 5*time.Second)
}

// loadOrCreateBridgeToken returns the bearer token the Morph Code desktop app sends to the local daemon.
func loadOrCreateBridgeToken(dataDir string) (string, error) {
	path := filepath.Join(dataDir, "bridge-token")
	if raw, err := os.ReadFile(path); err == nil && strings.TrimSpace(string(raw)) != "" {
		return strings.TrimSpace(string(raw)), nil
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return "", err
	}
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		return "", err
	}
	token := hex.EncodeToString(secret)
	if err := os.WriteFile(path, []byte(token+"\n"), 0o600); err != nil {
		return "", err
	}
	return token, nil
}

func runDoctor() {
	type toolStatus struct {
		Name   string `json:"name"`
		Path   string `json:"path,omitempty"`
		Found  bool   `json:"found"`
		Driver string `json:"driver"`
	}
	checks := []struct {
		name   string
		driver string
	}{
		{"agy", "Antigravity official CLI (ACP)"},
		{"claude", "Claude Code official CLI"},
		{"codex", "OpenAI Codex official CLI (app-server)"},
		{"git", "Git worktrees, diffs, and checkpoints"},
		{"gh", "GitHub CLI (PR status and CI logs)"},
	}
	var results []toolStatus
	for _, c := range checks {
		p, err := exec.LookPath(c.name)
		results = append(results, toolStatus{Name: c.name, Path: p, Found: err == nil, Driver: c.driver})
	}
	providers := router.NewProviderStore()
	_ = providers.AttachStore(filepath.Join(defaultDataDir(), "providers.json"))

	var mem runtime.MemStats
	runtime.ReadMemStats(&mem)
	report := map[string]any{
		"version":      server.Version,
		"platform":     runtime.GOOS + "/" + runtime.GOARCH,
		"dataDir":      defaultDataDir(),
		"allocMB":      float64(mem.Alloc) / (1024 * 1024),
		"tools":        results,
		"providerKeys": providers.BuiltinKeyStatus(),
	}
	out, _ := json.MarshalIndent(report, "", "  ")
	fmt.Println(string(out))
}
