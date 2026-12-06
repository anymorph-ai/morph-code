package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"
)

const (
	defaultListenAddr = "127.0.0.1:4415"
)

type healthPayload struct {
	OK           bool            `json:"ok"`
	Service      string          `json:"service"`
	Version      string          `json:"version"`
	UptimeSec    int64           `json:"uptimeSec"`
	AllocMB      float64         `json:"allocMB"`
	Goroutines   int             `json:"goroutines"`
	CLIAvailable map[string]bool `json:"cliAvailable"`
	ProviderKeys map[string]bool `json:"providerKeys"`
}

func pidFilePath(dataDir string) string  { return filepath.Join(dataDir, "daemon.pid") }
func addrFilePath(dataDir string) string { return filepath.Join(dataDir, "daemon.addr") }
func logFilePath(dataDir string) string  { return filepath.Join(dataDir, "daemon.log") }

func readRunningLocalDaemon(dataDir string) (pid int, baseURL string, alive bool) {
	rawPID, err := os.ReadFile(pidFilePath(dataDir))
	if err != nil {
		return 0, "", false
	}
	pid, err = strconv.Atoi(strings.TrimSpace(string(rawPID)))
	if err != nil || pid <= 1 {
		return 0, "", false
	}
	if err := syscall.Kill(pid, 0); err != nil {
		return pid, "", false
	}
	addrBytes, _ := os.ReadFile(addrFilePath(dataDir))
	addr := strings.TrimSpace(string(addrBytes))
	if addr == "" {
		addr = defaultListenAddr
	}
	if !strings.HasPrefix(addr, "http://") && !strings.HasPrefix(addr, "https://") {
		addr = "http://" + addr
	}
	return pid, strings.TrimRight(addr, "/"), true
}

func probeHealth(ctx context.Context, baseURL string) (*healthPayload, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/health", nil)
	if err != nil {
		return nil, err
	}
	client := &http.Client{Timeout: 3 * time.Second}
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("health HTTP %d", resp.StatusCode)
	}
	var h healthPayload
	if err := json.NewDecoder(io.LimitReader(resp.Body, 64*1024)).Decode(&h); err != nil {
		return nil, err
	}
	if !h.OK {
		return nil, fmt.Errorf("daemon reported ok=false")
	}
	return &h, nil
}

func startLocalDaemon(listen, dataDir, token string) (string, int, error) {
	if pid, baseURL, alive := readRunningLocalDaemon(dataDir); alive {
		if _, err := probeHealth(context.Background(), baseURL); err == nil {
			return baseURL, pid, nil
		}
	}
	if err := os.MkdirAll(dataDir, 0o700); err != nil {
		return "", 0, err
	}
	exe, err := os.Executable()
	if err != nil {
		return "", 0, fmt.Errorf("locate morphcode binary: %w", err)
	}
	logFile, err := os.OpenFile(logFilePath(dataDir), os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return "", 0, fmt.Errorf("open daemon log: %w", err)
	}

	cmdArgs := []string{"serve", "--listen", listen, "--data-dir", dataDir}
	cmd := exec.Command(exe, cmdArgs...)
	cmd.Stdout = logFile
	cmd.Stderr = logFile
	cmd.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	if token != "" {
		cmd.Env = append(os.Environ(), "MORPHCODE_API_TOKEN="+token)
	}
	if err := cmd.Start(); err != nil {
		_ = logFile.Close()
		return "", 0, fmt.Errorf("start morphcode daemon: %w", err)
	}
	_ = logFile.Close()

	pid := cmd.Process.Pid
	_ = os.WriteFile(pidFilePath(dataDir), []byte(strconv.Itoa(pid)+"\n"), 0o600)
	_ = os.WriteFile(addrFilePath(dataDir), []byte(listen+"\n"), 0o600)

	baseURL := listen
	if !strings.HasPrefix(baseURL, "http://") && !strings.HasPrefix(baseURL, "https://") {
		baseURL = "http://" + baseURL
	}
	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := probeHealth(context.Background(), baseURL); err == nil {
			return baseURL, pid, nil
		}
		time.Sleep(120 * time.Millisecond)
	}
	return "", pid, fmt.Errorf("morphcode daemon (pid %d) did not become healthy on %s; check %s", pid, baseURL, logFilePath(dataDir))
}

func runStart(args []string) {
	fs := flag.NewFlagSet("start", flag.ExitOnError)
	listen := fs.String("listen", defaultListenAddr, "listen address")
	dataDir := fs.String("data-dir", defaultDataDir(), "state directory")
	token := fs.String("token", os.Getenv("MORPHCODE_API_TOKEN"), "optional bearer token (or MORPHCODE_API_TOKEN)")
	asJSON := fs.Bool("json", false, "output JSON")
	_ = fs.Parse(args)

	baseURL, pid, err := startLocalDaemon(*listen, *dataDir, *token)
	if err != nil {
		log.Fatalf("start failed: %v", err)
	}
	h, _ := probeHealth(context.Background(), baseURL)
	if *asJSON {
		out, _ := json.MarshalIndent(map[string]any{
			"ok":     true,
			"pid":    pid,
			"url":    baseURL,
			"health": h,
		}, "", "  ")
		fmt.Println(string(out))
		return
	}
	fmt.Printf("morphcode running on %s (pid %d)\n", baseURL, pid)
}

func runStop(args []string) {
	fs := flag.NewFlagSet("stop", flag.ExitOnError)
	dataDir := fs.String("data-dir", defaultDataDir(), "state directory")
	_ = fs.Parse(args)

	pid, _, alive := readRunningLocalDaemon(*dataDir)
	if !alive {
		_ = os.Remove(pidFilePath(*dataDir))
		fmt.Println("morphcode is not running")
		return
	}
	if err := syscall.Kill(pid, syscall.SIGTERM); err != nil {
		log.Fatalf("failed to stop pid %d: %v", pid, err)
	}
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if err := syscall.Kill(pid, 0); err != nil {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	_ = os.Remove(pidFilePath(*dataDir))
	fmt.Printf("morphcode stopped (pid %d)\n", pid)
}

func runStatus(args []string) {
	fs := flag.NewFlagSet("status", flag.ExitOnError)
	dataDir := fs.String("data-dir", defaultDataDir(), "state directory")
	remoteURL := fs.String("url", os.Getenv("MORPHCODE_URL"), "daemon URL (defaults to running local daemon)")
	asJSON := fs.Bool("json", false, "output JSON")
	_ = fs.Parse(args)

	target := strings.TrimSpace(*remoteURL)
	pid := 0
	if target == "" {
		var alive bool
		pid, target, alive = readRunningLocalDaemon(*dataDir)
		if !alive {
			target = "http://" + defaultListenAddr
		}
	}
	h, err := probeHealth(context.Background(), target)
	if err != nil {
		if *asJSON {
			out, _ := json.MarshalIndent(map[string]any{"running": false, "url": target, "error": err.Error()}, "", "  ")
			fmt.Println(string(out))
			os.Exit(1)
		}
		fmt.Fprintf(os.Stderr, "morphcode not reachable at %s (%v)\n", target, err)
		fmt.Fprintln(os.Stderr, "Start locally with: morphcode start")
		os.Exit(1)
	}
	if *asJSON {
		out, _ := json.MarshalIndent(map[string]any{"running": true, "pid": pid, "url": target, "health": h}, "", "  ")
		fmt.Println(string(out))
		return
	}
	pidNote := ""
	if pid > 0 {
		pidNote = fmt.Sprintf(" · pid %d", pid)
	}
	fmt.Printf("morphcode v%s running at %s%s (uptime %ds · %.2f MB RAM)\n", h.Version, target, pidNote, h.UptimeSec, h.AllocMB)
	fmt.Printf("  claude   : cli=%v, apiKey=%v\n", h.CLIAvailable["claude"], h.ProviderKeys["claude"])
	fmt.Printf("  codex    : cli=%v, apiKey=%v\n", h.CLIAvailable["codex"], h.ProviderKeys["codex"])
	fmt.Printf("  deepseek : apiKey=%v\n", h.ProviderKeys["deepseek"])
}
