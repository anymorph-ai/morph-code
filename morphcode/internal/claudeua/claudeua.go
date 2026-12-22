package claudeua

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// DefaultVersion is the built-in floor for the Claude Code CLI User-Agent sent on official
	// Anthropic OAuth requests. Keep this at or above Anthropic's minimum supported Claude Code
	// version for current models (e.g. claude-fable-5-2 requires >= 2.1.290).
	DefaultVersion   = "2.1.339"
	DefaultUserAgent = "claude-cli/" + DefaultVersion + " (external, cli)"

	// EnvVersion overrides the Claude Code CLI version sent in User-Agent when set to a valid X.Y.Z.
	EnvVersion = "MORPHCODE_CLAUDE_CLI_VERSION"

	probeCacheTTL = 5 * time.Minute
	probeTimeout  = 2 * time.Second
)

var (
	semverRe = regexp.MustCompile(`(\d+)\.(\d+)\.(\d+)`)

	cacheMu        sync.Mutex
	cachedVersion  string
	cachedAt       time.Time
	nowFunc        = time.Now
	probeCLIFunc   = detectInstalledVersion
)

type semver struct {
	major int
	minor int
	patch int
}

func parseSemver(raw string) (semver, string, bool) {
	m := semverRe.FindStringSubmatch(strings.TrimSpace(raw))
	if len(m) != 4 {
		return semver{}, "", false
	}
	maj, err1 := strconv.Atoi(m[1])
	min, err2 := strconv.Atoi(m[2])
	pat, err3 := strconv.Atoi(m[3])
	if err1 != nil || err2 != nil || err3 != nil {
		return semver{}, "", false
	}
	return semver{major: maj, minor: min, patch: pat}, m[1] + "." + m[2] + "." + m[3], true
}

func compareSemver(a, b semver) int {
	if a.major != b.major {
		if a.major < b.major {
			return -1
		}
		return 1
	}
	if a.minor != b.minor {
		if a.minor < b.minor {
			return -1
		}
		return 1
	}
	if a.patch != b.patch {
		if a.patch < b.patch {
			return -1
		}
		return 1
	}
	return 0
}

// FormatUserAgent returns the Claude Code CLI User-Agent header value for the given X.Y.Z version.
func FormatUserAgent(version string) string {
	v := strings.TrimSpace(version)
	if v == "" {
		v = DefaultVersion
	}
	return "claude-cli/" + v + " (external, cli)"
}

// Version returns the effective Claude Code CLI version to advertise on official Claude OAuth calls.
// Priority:
//  1. MORPHCODE_CLAUDE_CLI_VERSION env var (if valid X.Y.Z)
//  2. max(DefaultVersion, locally installed `claude --version`), cached for 5 minutes
func Version() string {
	if envRaw := strings.TrimSpace(os.Getenv(EnvVersion)); envRaw != "" {
		if _, canonical, ok := parseSemver(envRaw); ok {
			return canonical
		}
	}

	now := nowFunc()
	cacheMu.Lock()
	if cachedVersion != "" && now.Sub(cachedAt) < probeCacheTTL {
		v := cachedVersion
		cacheMu.Unlock()
		return v
	}
	probe := probeCLIFunc
	cacheMu.Unlock()

	resolved := DefaultVersion
	floorSV, _, _ := parseSemver(DefaultVersion)
	if detected := strings.TrimSpace(probe()); detected != "" {
		if detSV, canonical, ok := parseSemver(detected); ok && compareSemver(detSV, floorSV) > 0 {
			resolved = canonical
		}
	}

	cacheMu.Lock()
	cachedVersion = resolved
	cachedAt = nowFunc()
	cacheMu.Unlock()
	return resolved
}

// UserAgent returns the effective Claude Code CLI User-Agent string.
func UserAgent() string {
	return FormatUserAgent(Version())
}

// UpgradeStaleUserAgent upgrades an incoming `claude-cli/<ver> ...` User-Agent header when `<ver>`
// is older than Version(). Newer `claude-cli/` versions and non-claude-cli User-Agents are returned
// unchanged so official CLI traffic and custom clients keep their exact header.
func UpgradeStaleUserAgent(ua string) string {
	trimmed := strings.TrimSpace(ua)
	if !strings.HasPrefix(trimmed, "claude-cli/") {
		return ua
	}
	rest := strings.TrimPrefix(trimmed, "claude-cli/")
	verToken := rest
	suffix := ""
	if idx := strings.IndexAny(rest, " \t"); idx >= 0 {
		verToken = rest[:idx]
		suffix = rest[idx:]
	}
	inSV, _, ok := parseSemver(verToken)
	if !ok {
		return ua
	}
	targetVer := Version()
	targetSV, _, ok := parseSemver(targetVer)
	if !ok || compareSemver(inSV, targetSV) >= 0 {
		return ua
	}
	if suffix == "" {
		return FormatUserAgent(targetVer)
	}
	return "claude-cli/" + targetVer + suffix
}

func detectInstalledVersion() string {
	bin := findClaudeBinary()
	if bin == "" {
		return ""
	}
	ctx, cancel := context.WithTimeout(context.Background(), probeTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, bin, "--version").Output()
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(out))
}

func findClaudeBinary() string {
	if p, err := exec.LookPath("claude"); err == nil && p != "" {
		return p
	}
	candidates := []string{
		"/opt/homebrew/bin/claude",
		"/usr/local/bin/claude",
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		candidates = append([]string{
			filepath.Join(home, ".local", "bin", "claude"),
			filepath.Join(home, ".claude", "local", "claude"),
		}, candidates...)
	}
	for _, c := range candidates {
		if info, err := os.Stat(c); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return c
		}
	}
	return ""
}

func resetCacheForTest() {
	cacheMu.Lock()
	defer cacheMu.Unlock()
	cachedVersion = ""
	cachedAt = time.Time{}
}
