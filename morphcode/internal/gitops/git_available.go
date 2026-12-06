package gitops

import (
	"errors"
	"os"
	"os/exec"
	"runtime"
	"strings"
	"sync"
)

// ErrGitUnavailable is returned when git is not actually installed on this machine
// (e.g. a clean macOS machine where /usr/bin/git is only an Xcode CLT stub).
var ErrGitUnavailable = errors.New("git is not installed on this machine")

var (
	gitBinOnce sync.Once
	gitBinPath string
	gitBinErr  error
)

// GitBinary resolves a real, executable git binary without triggering the macOS
// "Install Command Line Developer Tools" system popup on clean Macs.
func GitBinary() (string, error) {
	gitBinOnce.Do(func() {
		gitBinPath, gitBinErr = detectRealGitBinary()
	})
	return gitBinPath, gitBinErr
}

// Available reports whether a real git binary is usable on this host.
func Available() bool {
	_, err := GitBinary()
	return err == nil
}

func detectRealGitBinary() (string, error) {
	if runtime.GOOS != "darwin" {
		p, err := exec.LookPath("git")
		if err != nil {
			return "", ErrGitUnavailable
		}
		return p, nil
	}

	// 1. Check non-stub Homebrew / user-installed git paths first.
	for _, cand := range []string{"/opt/homebrew/bin/git", "/usr/local/bin/git"} {
		if info, err := os.Stat(cand); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return cand, nil
		}
	}

	// 2. Check PATH entries other than /usr/bin (which may be an Apple CLT shim).
	if p, err := exec.LookPath("git"); err == nil && p != "/usr/bin/git" {
		return p, nil
	}

	// 3. Only allow /usr/bin/git when Xcode or Command Line Tools are genuinely installed.
	// `xcode-select -p` prints the active developer dir and exits non-zero WITHOUT triggering
	// any macOS GUI installation prompt.
	out, err := exec.Command("/usr/bin/xcode-select", "-p").Output()
	if err == nil {
		devDir := strings.TrimSpace(string(out))
		if devDir != "" {
			if info, statErr := os.Stat(devDir); statErr == nil && info.IsDir() {
				if _, gErr := os.Stat("/usr/bin/git"); gErr == nil {
					return "/usr/bin/git", nil
				}
			}
		}
	}
	return "", ErrGitUnavailable
}
