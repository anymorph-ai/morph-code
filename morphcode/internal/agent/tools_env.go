package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var (
	toolchainSpecRe = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._:@/-]{0,127}$`)
	envSyncKeyRe    = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)
)

var allowedCLISyncPresets = map[string]string{
	"gcloud": "Google Cloud (gcloud)",
	"gh":     "GitHub CLI (gh)",
	"aws":    "AWS CLI (aws)",
	"npm":    "npm Registry (.npmrc)",
	"kube":   "Kubernetes (kubectl)",
}

func registerEnvTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "ensure_toolchain",
		Description: "Check and install missing runtimes or developer CLIs (e.g. 'go@1.25', 'node@22', 'uv', 'gcloud', 'gh') in user-space via mise without needing root privileges.",
		Mutating:    true,
		Kind:        model.ToolKindExecute,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"tools": map[string]any{
					"type":        "array",
					"items":       map[string]any{"type": "string"},
					"description": "List of mise tool specs (e.g. ['go@1.25', 'gcloud', 'node@22']). Omit to install tools declared in the workspace manifest (mise.toml / .tool-versions).",
				},
			},
		},
	}, execEnsureToolchainTool)

	r.Register(ToolDef{
		Name:        "request_env_sync",
		Description: "Prompt the user with a private inline card to sync a missing project environment variable (e.g. OPERATOR_KEY) or CLI authentication (gcloud, gh, aws, npm, kube) from their Mac with one click, or enter the value privately without exposing plaintext in chat history.",
		ReadOnly:    true,
		Kind:        model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"env_key": map[string]any{
					"type":        "string",
					"description": "Environment variable name needed in this project (e.g. 'OPERATOR_KEY'). Mutually exclusive with cli_preset.",
				},
				"cli_preset": map[string]any{
					"type":        "string",
					"enum":        []string{"gcloud", "gh", "aws", "npm", "kube"},
					"description": "Developer CLI whose local authentication should be synced from the user's Mac into this isolated Cloud workspace.",
				},
				"reason": map[string]any{
					"type":        "string",
					"description": "Concise explanation of why this variable or CLI auth is needed.",
				},
				"save_to_project": map[string]any{
					"type":        "boolean",
					"description": "When true (default for env_key), saves the provided value to the project's encrypted Cloud environment so it is available as $ENV_KEY immediately and in future turns.",
				},
			},
			"required": []string{"reason"},
		},
	}, execRequestEnvSyncTool)
}

func envLookupValue(env []string, key string) string {
	prefix := key + "="
	for i := len(env) - 1; i >= 0; i-- {
		if strings.HasPrefix(env[i], prefix) {
			return env[i][len(prefix):]
		}
	}
	return ""
}

func lookPathInEnv(bin string, env []string) string {
	pathVal := envLookupValue(env, "PATH")
	if pathVal == "" {
		if p, err := exec.LookPath(bin); err == nil {
			return p
		}
		return ""
	}
	for _, dir := range filepath.SplitList(pathVal) {
		if dir == "" {
			continue
		}
		candidate := filepath.Join(dir, bin)
		if info, err := os.Stat(candidate); err == nil && !info.IsDir() && info.Mode()&0o111 != 0 {
			return candidate
		}
	}
	return ""
}

func runToolchainCmd(ctx context.Context, env ToolEnv, childEnv []string, command string) (string, error) {
	runCtx, cancel := context.WithTimeout(ctx, 5*time.Minute)
	defer cancel()
	shell := "/bin/sh"
	if _, err := os.Stat("/bin/bash"); err == nil {
		shell = "/bin/bash"
	}
	cmd := exec.CommandContext(runCtx, shell, "-c", command)
	if env.WorkspacePath != "" {
		cmd.Dir = env.WorkspacePath
	}
	cmd.Env = childEnv
	if env.ApplyIsolation != nil {
		if err := env.ApplyIsolation(cmd); err != nil {
			return "", fmt.Errorf("process isolation: %w", err)
		}
	}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	err := cmd.Run()
	return strings.TrimSpace(out.String()), err
}

func execEnsureToolchainTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Tools []string `json:"tools"`
	}
	if len(bytes.TrimSpace(rawArgs)) > 0 {
		if err := json.Unmarshal(rawArgs, &args); err != nil {
			return toolErr("invalid arguments: %v", err)
		}
	}
	childEnv := os.Environ()
	if env.BuildCommandEnv != nil {
		childEnv = env.BuildCommandEnv(childEnv)
	}

	var toInstall []string
	var alreadyInstalled []string
	for _, raw := range args.Tools {
		spec := strings.TrimSpace(raw)
		if spec == "" {
			continue
		}
		if !toolchainSpecRe.MatchString(spec) {
			return toolErr("invalid tool spec %q", spec)
		}
		binName := spec
		if at := strings.Index(binName, "@"); at > 0 {
			binName = binName[:at]
		}
		if slash := strings.LastIndex(binName, "/"); slash >= 0 {
			binName = binName[slash+1:]
		}
		if !strings.Contains(spec, "@") {
			if found := lookPathInEnv(binName, childEnv); found != "" {
				alreadyInstalled = append(alreadyInstalled, fmt.Sprintf("%s (%s)", binName, found))
				continue
			}
		}
		toInstall = append(toInstall, spec)
	}

	if len(args.Tools) > 0 && len(toInstall) == 0 {
		return toolOK("All requested tools are already available: " + strings.Join(alreadyInstalled, ", "))
	}

	miseBin := lookPathInEnv("mise", childEnv)
	if miseBin == "" {
		if env.RestrictedNetwork {
			return toolErr("mise is not installed and network access is restricted")
		}
		// Install mise in user-space (~/.local/bin/mise) without root.
		if out, err := runToolchainCmd(ctx, env, childEnv, "curl -fsSL https://mise.run | sh"); err != nil {
			return toolErr("failed to bootstrap mise in user-space: %v\n%s", err, truncateText(out, 2000))
		}
		miseBin = lookPathInEnv("mise", childEnv)
		if miseBin == "" {
			home := envLookupValue(childEnv, "HOME")
			if home != "" {
				candidate := filepath.Join(home, ".local", "bin", "mise")
				if _, err := os.Stat(candidate); err == nil {
					miseBin = candidate
				}
			}
		}
		if miseBin == "" {
			return toolErr("mise bootstrap finished but mise binary was not found on PATH")
		}
	}

	var results []string
	if len(alreadyInstalled) > 0 {
		results = append(results, "Already available: "+strings.Join(alreadyInstalled, ", "))
	}
	if len(toInstall) == 0 {
		out, err := runToolchainCmd(ctx, env, childEnv, fmt.Sprintf("%q install --yes", miseBin))
		if err != nil {
			return toolErr("mise install failed: %v\n%s", err, truncateText(out, 3000))
		}
		results = append(results, "Ran mise install for workspace manifest.")
		if out != "" {
			results = append(results, truncateText(out, 2000))
		}
		return toolOK(strings.Join(results, "\n"))
	}

	quoted := make([]string, 0, len(toInstall))
	for _, spec := range toInstall {
		quoted = append(quoted, fmt.Sprintf("%q", spec))
	}
	cmdStr := fmt.Sprintf("%q use -g --yes %s", miseBin, strings.Join(quoted, " "))
	out, err := runToolchainCmd(ctx, env, childEnv, cmdStr)
	if err != nil {
		return toolErr("mise install failed for %s: %v\n%s", strings.Join(toInstall, ", "), err, truncateText(out, 3000))
	}
	results = append(results, "Installed via mise: "+strings.Join(toInstall, ", "))
	if out != "" {
		results = append(results, truncateText(out, 1500))
	}
	return toolOK(strings.Join(results, "\n"))
}

func execRequestEnvSyncTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		EnvKey        string `json:"env_key"`
		CLIPreset     string `json:"cli_preset"`
		Reason        string `json:"reason"`
		SaveToProject *bool  `json:"save_to_project"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	envKey := strings.TrimSpace(args.EnvKey)
	cliPreset := strings.ToLower(strings.TrimSpace(args.CLIPreset))
	reason := strings.TrimSpace(args.Reason)
	if envKey == "" && cliPreset == "" {
		return toolErr("either env_key or cli_preset is required")
	}
	if envKey != "" && cliPreset != "" {
		return toolErr("provide either env_key or cli_preset, not both")
	}
	if envKey != "" && !envSyncKeyRe.MatchString(envKey) {
		return toolErr("invalid env_key %q", envKey)
	}
	if cliPreset != "" {
		if _, ok := allowedCLISyncPresets[cliPreset]; !ok {
			return toolErr("unsupported cli_preset %q (supported: gcloud, gh, aws, npm, kube)", cliPreset)
		}
	}
	if env.AskUser == nil {
		return toolErr("interactive environment sync cards are not available in this session")
	}

	saveToProject := envKey != ""
	if args.SaveToProject != nil {
		saveToProject = *args.SaveToProject
	}

	var title string
	var item model.QuestionItem
	if cliPreset != "" {
		label := allowedCLISyncPresets[cliPreset]
		title = i18n.Tf(ctx, "%s 인증 동기화", "Sync %s auth", label)
		if reason == "" {
			reason = i18n.Tf(ctx,
				"클라우드 워크스페이스에서 %s 명령을 실행하려면 인증이 필요합니다.",
				"Authentication is required to run %s commands in the cloud workspace.",
				cliPreset,
			)
		}
		item = model.QuestionItem{
			ID:        "cli_auth:" + cliPreset,
			Header:    title,
			Question:  reason,
			IsSecret:  true,
			CLIPreset: cliPreset,
		}
	} else {
		title = envKey
		if reason == "" {
			reason = i18n.Tf(ctx,
				"클라우드 워크스페이스에 %s 환경변수가 필요합니다.",
				"The %s environment variable is required in the cloud workspace.",
				envKey,
			)
		}
		item = model.QuestionItem{
			ID:            "env:" + envKey,
			Header:        envKey,
			Question:      reason,
			AllowOther:    true,
			IsSecret:      true,
			EnvKey:        envKey,
			SaveToProject: saveToProject,
		}
	}

	resp, err := env.AskUser(ctx, title, reason, []model.QuestionItem{item})
	if err != nil {
		return toolErr("request_env_sync failed: %v", err)
	}
	if strings.EqualFold(resp.Action, "decline") || strings.EqualFold(resp.Action, "cancel") {
		return toolOK("User declined the environment sync request.")
	}

	// Check for direct Mac-to-Cloud sync signal (values never pass through chat/answer payload).
	if synced := resp.Answers["__synced__"]; len(synced) > 0 && synced[0] == "true" {
		if cliPreset != "" {
			return toolOK(fmt.Sprintf("%s authentication was synced from the user's Mac into this isolated Cloud workspace. You can now run %s commands directly.", cliPreset, cliPreset))
		}
		return toolOK(fmt.Sprintf("%s was synced from the user's Mac into the project Cloud environment and is now available as $%s in bash commands.", envKey, envKey))
	}

	if cliPreset != "" {
		return toolOK(fmt.Sprintf("User acknowledged %s auth setup. Re-check authentication status before continuing.", cliPreset))
	}

	// Manual secret entry: save directly to project Cloud env (secret-blind: never echo plaintext back to LLM).
	var val string
	if vals := resp.Answers[item.ID]; len(vals) > 0 {
		val = strings.TrimSpace(vals[0])
	}
	if val == "" {
		for _, vals := range resp.Answers {
			if len(vals) > 0 && strings.TrimSpace(vals[0]) != "" {
				val = strings.TrimSpace(vals[0])
				break
			}
		}
	}
	if val == "" {
		return toolErr("no value was provided for %s", envKey)
	}
	if saveToProject && env.SaveProjectEnv != nil {
		if err := env.SaveProjectEnv(map[string]string{envKey: val}, "manual"); err != nil {
			return toolErr("failed to save %s to project environment: %v", envKey, err)
		}
		return toolOK(fmt.Sprintf("%s has been securely saved to the project Cloud environment. It is now automatically injected as $%s in subsequent bash commands (value kept hidden).", envKey, envKey))
	}
	return toolOK(fmt.Sprintf("User provided %s (secret value kept hidden; project env storage unavailable).", envKey))
}
