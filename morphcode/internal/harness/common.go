package harness

import (
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// daemonSecretEnvKeys are environment variables belonging to the daemon itself that must never be
// inherited by spawned agent CLIs, hooks, or terminal shells.
var daemonSecretEnvKeys = map[string]bool{
	"MORPHCODE_API_TOKEN":    true,
	"MORPHCODE_BRIDGE_TOKEN": true,
}

// ScrubDaemonSecrets removes daemon bearer tokens from the current process environment once loaded.
func ScrubDaemonSecrets() {
	for k := range daemonSecretEnvKeys {
		_ = os.Unsetenv(k)
	}
}

// SanitizeChildEnv strips daemon-only secret variables from a child process environment slice.
func SanitizeChildEnv(baseEnv []string) []string {
	return filterEnv(baseEnv, daemonSecretEnvKeys)
}

type MCPServerSpec struct {
	Name    string            `json:"name"`
	Type    string            `json:"type"` // http, stdio
	URL     string            `json:"url,omitempty"`
	Command string            `json:"command,omitempty"`
	Args    []string          `json:"args,omitempty"`
	Headers map[string]string `json:"headers,omitempty"`
	Env     map[string]string `json:"env,omitempty"`
}

// BuildClaudeEnv prepares the environment for the official `claude` CLI running directly with
// the user's own local CLI authentication (or an explicitly configured ANTHROPIC_API_KEY).
func BuildClaudeEnv(apiKey, memberID, threadID string, baseEnv []string) []string {
	drop := map[string]bool{}
	if strings.TrimSpace(apiKey) != "" {
		drop["ANTHROPIC_API_KEY"] = true
	}
	out := filterEnv(SanitizeChildEnv(baseEnv), drop)
	if strings.TrimSpace(apiKey) != "" {
		out = append(out, "ANTHROPIC_API_KEY="+strings.TrimSpace(apiKey))
	}
	if memberID != "" {
		out = append(out, "MORPH_MEMBER_ID="+memberID)
	}
	if threadID != "" {
		out = append(out, "MORPH_THREAD_ID="+threadID)
	}
	return out
}

// BuildCodexEnv prepares the environment for the official `codex app-server` running directly with
// the user's own local CLI authentication (or an explicitly configured OPENAI_API_KEY).
func BuildCodexEnv(apiKey, memberID, threadID string, baseEnv []string) []string {
	drop := map[string]bool{}
	if strings.TrimSpace(apiKey) != "" {
		drop["OPENAI_API_KEY"] = true
	}
	out := filterEnv(SanitizeChildEnv(baseEnv), drop)
	if strings.TrimSpace(apiKey) != "" {
		out = append(out, "OPENAI_API_KEY="+strings.TrimSpace(apiKey))
	}
	if memberID != "" {
		out = append(out, "MORPH_MEMBER_ID="+memberID)
	}
	if threadID != "" {
		out = append(out, "MORPH_THREAD_ID="+threadID)
	}
	return out
}

func filterEnv(base []string, drop map[string]bool) []string {
	out := make([]string, 0, len(base))
	for _, entry := range base {
		k, _, ok := strings.Cut(entry, "=")
		if !ok {
			continue
		}
		if drop[k] || drop[strings.ToUpper(k)] {
			continue
		}
		out = append(out, entry)
	}
	return out
}

// NetworkSandboxRestricted is the network mode that keeps an agent off the web: no web tools, no outbound proxy.
const NetworkSandboxRestricted = "restricted"

// networkSandboxEnvKeys are the variables a restricted run drops: outbound proxies and any earlier mode.
var networkSandboxEnvKeys = map[string]bool{
	"HTTP_PROXY":            true,
	"HTTPS_PROXY":           true,
	"ALL_PROXY":             true,
	"MORPH_NETWORK_SANDBOX": true,
}

// ApplyNetworkSandbox prepares a CLI's environment for the member's network mode. A restricted run loses
// outbound proxies and is marked MORPH_NETWORK_SANDBOX=restricted for its tools.
func ApplyNetworkSandbox(env []string, mode string) []string {
	if mode != NetworkSandboxRestricted {
		return env
	}
	return append(filterEnv(env, networkSandboxEnvKeys), "MORPH_NETWORK_SANDBOX="+NetworkSandboxRestricted)
}

// HarnessSyncInput describes the single source of truth for AGENTS.md, skills, and local MCP servers.
type HarnessSyncInput struct {
	MemberID       string
	DataRoot       string
	AgentsMDSource string // absolute path to shared/personal AGENTS.md
	SkillsSource   string // absolute path to shared skills directory
	MCPServers     []MCPServerSpec
}

type HarnessSyncResult struct {
	MemberRoot    string   `json:"memberRoot"`
	ClaudeHome    string   `json:"claudeHome"`
	CodexHome     string   `json:"codexHome"`
	MCPConfigPath string   `json:"mcpConfigPath"`
	SyncedTargets []string `json:"syncedTargets"`
}

func sanitizeIdentifier(raw string) string {
	raw = strings.ToLower(strings.TrimSpace(raw))
	var b strings.Builder
	for _, r := range raw {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') || r == '-' || r == '_' {
			b.WriteRune(r)
		}
	}
	return b.String()
}

// MemberStateRoot returns the local state directory for a profile/member under dataRoot.
func MemberStateRoot(dataRoot, memberID string) string {
	member := sanitizeIdentifier(memberID)
	if member == "" {
		member = "default"
	}
	return filepath.Join(dataRoot, "members", member)
}

// MemberWorkspaceRoot returns the default workspace directory for a profile/member under dataRoot.
func MemberWorkspaceRoot(dataRoot, memberID string) string {
	member := sanitizeIdentifier(memberID)
	if member == "" {
		member = "default"
	}
	return filepath.Join(dataRoot, "workspaces", member)
}

// SyncCommonHarness materializes AGENTS.md, skills symlinks, and local MCP config into member state directories.
func SyncCommonHarness(in HarnessSyncInput) (*HarnessSyncResult, error) {
	member := sanitizeIdentifier(in.MemberID)
	if member == "" {
		return nil, fmt.Errorf("memberId is required")
	}
	memberRoot := MemberStateRoot(in.DataRoot, member)
	claudeHome := filepath.Join(memberRoot, "claude")
	codexHome := filepath.Join(memberRoot, "codex")

	for _, dir := range []string{memberRoot, claudeHome, codexHome} {
		if err := os.MkdirAll(dir, 0o700); err != nil {
			return nil, fmt.Errorf("create harness dir %s: %w", dir, err)
		}
	}

	var synced []string

	// 1. Sync single-source AGENTS.md into CLAUDE.md and AGENTS.md.
	if in.AgentsMDSource != "" {
		if content, err := os.ReadFile(in.AgentsMDSource); err == nil {
			targets := []string{
				filepath.Join(claudeHome, "CLAUDE.md"),
				filepath.Join(codexHome, "AGENTS.md"),
			}
			for _, dst := range targets {
				if err := writeFileAtomic(dst, content, 0o600); err != nil {
					return nil, err
				}
				synced = append(synced, dst)
			}
		}
	}

	// 2. Link shared skills directory.
	if in.SkillsSource != "" {
		if info, err := os.Stat(in.SkillsSource); err == nil && info.IsDir() {
			skillLinks := []string{
				filepath.Join(claudeHome, "skills"),
				filepath.Join(codexHome, "skills"),
			}
			for _, link := range skillLinks {
				if err := ensureSymlink(in.SkillsSource, link); err != nil {
					return nil, err
				}
				synced = append(synced, link)
			}
		}
	}

	// 3. Write local MCP configuration JSON (injectable into claude --mcp-config, codex, and native harness).
	mcpMap := make(map[string]any, len(in.MCPServers))
	for _, srv := range in.MCPServers {
		entry := map[string]any{"type": srv.Type}
		if srv.URL != "" {
			entry["url"] = srv.URL
		}
		if srv.Command != "" {
			entry["command"] = srv.Command
		}
		if len(srv.Args) > 0 {
			entry["args"] = srv.Args
		}
		if len(srv.Headers) > 0 {
			entry["headers"] = srv.Headers
		}
		if len(srv.Env) > 0 {
			entry["env"] = srv.Env
		}
		mcpMap[srv.Name] = entry
	}
	mcpDoc := map[string]any{"mcpServers": mcpMap}
	mcpBytes, err := json.MarshalIndent(mcpDoc, "", "  ")
	if err != nil {
		return nil, err
	}
	mcpPath := filepath.Join(memberRoot, "mcp.json")
	if err := writeFileAtomic(mcpPath, mcpBytes, 0o600); err != nil {
		return nil, err
	}
	synced = append(synced, mcpPath)

	return &HarnessSyncResult{
		MemberRoot:    memberRoot,
		ClaudeHome:    claudeHome,
		CodexHome:     codexHome,
		MCPConfigPath: mcpPath,
		SyncedTargets: synced,
	}, nil
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	f, err := os.CreateTemp(filepath.Dir(path), ".tmp-*")
	if err != nil {
		return err
	}
	tmp := f.Name()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Chmod(perm); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	return os.Rename(tmp, path)
}

func ensureSymlink(target, link string) error {
	if existing, err := os.Readlink(link); err == nil && existing == target {
		return nil
	}
	_ = os.RemoveAll(link)
	return os.Symlink(target, link)
}
