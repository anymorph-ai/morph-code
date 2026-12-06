package harness

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
)

var validProjectEnvKeyRe = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

// ToolchainSearchDirs returns the standard user-space and host-level toolchain bin directories
// that Morph Code prepends to child PATHs so `mise`-managed runtimes, Go, Homebrew, and Google
// Cloud SDK binaries resolve consistently on both Linux warm hosts and macOS bridges.
func ToolchainSearchDirs(homeDir string) []string {
	home := strings.TrimSpace(homeDir)
	if home == "" {
		home, _ = os.UserHomeDir()
	}
	var dirs []string
	if home != "" {
		dirs = append(dirs,
			filepath.Join(home, ".local", "share", "mise", "shims"),
			filepath.Join(home, ".local", "bin"),
			filepath.Join(home, "go", "bin"),
			filepath.Join(home, ".cargo", "bin"),
			filepath.Join(home, "google-cloud-sdk", "bin"),
		)
	}
	dirs = append(dirs,
		"/usr/local/go/bin",
		"/usr/share/google-cloud-sdk/bin",
		"/opt/google-cloud-sdk/bin",
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
	)
	return dirs
}

// AugmentMemberToolchainEnv ensures child processes spawned for a member always have user-space
// mise shims and standard host toolchain directories on PATH, plus non-interactive mise defaults.
func AugmentMemberToolchainEnv(base []string, homeDir string) []string {
	resolvedHome := strings.TrimSpace(homeDir)
	existingPath := ""
	hasMiseYes := false
	out := make([]string, 0, len(base)+2)
	for _, entry := range base {
		k, v, ok := strings.Cut(entry, "=")
		if !ok {
			continue
		}
		switch k {
		case "HOME":
			if resolvedHome == "" && strings.TrimSpace(v) != "" {
				resolvedHome = strings.TrimSpace(v)
			}
			out = append(out, entry)
		case "PATH":
			existingPath = v
		case "MISE_YES":
			hasMiseYes = true
			out = append(out, entry)
		default:
			out = append(out, entry)
		}
	}

	seen := make(map[string]bool)
	parts := make([]string, 0, 16)
	addDir := func(d string) {
		d = strings.TrimSpace(d)
		if d == "" {
			return
		}
		clean := filepath.Clean(d)
		if seen[clean] {
			return
		}
		seen[clean] = true
		parts = append(parts, clean)
	}

	for _, d := range ToolchainSearchDirs(resolvedHome) {
		// Always keep mise shims and ~/.local/bin even before first install so tools installed
		// mid-session become visible immediately; include optional system dirs if present or standard.
		if strings.HasSuffix(d, filepath.Join("mise", "shims")) ||
			strings.HasSuffix(d, filepath.Join(".local", "bin")) ||
			strings.HasSuffix(d, filepath.Join("go", "bin")) ||
			d == "/usr/local/go/bin" ||
			d == "/usr/local/bin" {
			addDir(d)
			continue
		}
		if info, err := os.Stat(d); err == nil && info.IsDir() {
			addDir(d)
		}
	}
	for _, d := range filepath.SplitList(existingPath) {
		addDir(d)
	}
	if len(parts) > 0 {
		out = append(out, "PATH="+strings.Join(parts, string(os.PathListSeparator)))
	}
	if !hasMiseYes {
		out = append(out, "MISE_YES=1")
	}
	return out
}

// MergeProjectEnv overlays validated per-project environment variables onto base while strictly
// refusing any daemon-owned secret keys or malformed env variable names.
func MergeProjectEnv(base []string, projectEnv map[string]string) []string {
	if len(projectEnv) == 0 {
		return base
	}
	clean := make(map[string]string, len(projectEnv))
	for k, v := range projectEnv {
		key := strings.TrimSpace(k)
		if !validProjectEnvKeyRe.MatchString(key) {
			continue
		}
		if daemonSecretEnvKeys[key] || daemonSecretEnvKeys[strings.ToUpper(key)] {
			continue
		}
		clean[key] = v
	}
	if len(clean) == 0 {
		return base
	}
	drop := make(map[string]bool, len(clean))
	for k := range clean {
		drop[k] = true
	}
	out := filterEnv(base, drop)
	keys := make([]string, 0, len(clean))
	for k := range clean {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	for _, k := range keys {
		out = append(out, k+"="+clean[k])
	}
	return out
}
