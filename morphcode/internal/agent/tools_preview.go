package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// OpenPreviewToolName is the built-in tool (and morph-worker MCP copy) that boots or reuses
// Morph Code's lightweight single-slot preview runtime and opens the right-hand Preview sidebar.
const OpenPreviewToolName = "open_preview"

// PreviewOpenInput is an open_preview call with validated arguments.
type PreviewOpenInput struct {
	PresetID     string `json:"preset_id,omitempty"`
	Path         string `json:"path,omitempty"`
	Mode         string `json:"mode,omitempty"`
	ForceRestart bool   `json:"force_restart,omitempty"`
}

// PreviewOpener starts or reuses the managed lightweight preview server for the current turn's
// workspace and instructs connected Morph clients to open/focus the right-hand Preview sidebar.
type PreviewOpener func(ctx context.Context, in PreviewOpenInput) (string, error)

// OpenPreviewToolDef describes open_preview for both the built-in registry and morph-worker MCP.
func OpenPreviewToolDef() ToolDef {
	return ToolDef{
		Name: OpenPreviewToolName,
		Description: "Start (or reuse/wake) Morph Code's lightweight multi-session preview pool for this workspace and " +
			"automatically open the live UI in the right-hand Preview sidebar (or update a detached Preview window). " +
			"Up to 3 worktree/thread dev servers run live HMR concurrently; idle or overflow sessions auto-sleep to 0 MB RAM " +
			"behind a stable loopback URL and wake automatically when visited. " +
			"Call this instead of running a dev server in bash whenever the user asks to view, preview, open, " +
			"or inspect the live design/UI, or wants to see a specific route after UI edits.",
		Kind: model.ToolKindOther,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"path": map[string]any{
					"type":        "string",
					"description": "Optional relative URL path and query string to open (e.g. \"/w/anymorph/visibility?preview=mock\" or \"/design-system\"). Omit to use the preset's default path.",
				},
				"preset_id": map[string]any{
					"type":        "string",
					"description": "Optional preview preset ID (or name) from morph.json or auto-detection. Omit to use the project's default lightweight preset.",
				},
				"mode": map[string]any{
					"type":        "string",
					"enum":        []string{"dev", "static"},
					"description": "Optional preview runtime mode: \"dev\" (fast live HMR, default) or \"static\" (zero-Node Go SPA server after build).",
				},
				"force_restart": map[string]any{
					"type":        "boolean",
					"description": "Set true to restart/rebuild the preview server even if the same preset is already running.",
				},
			},
		},
	}
}

// ParsePreviewOpenArgs validates raw JSON arguments for open_preview.
func ParsePreviewOpenArgs(raw json.RawMessage) (PreviewOpenInput, error) {
	var in PreviewOpenInput
	trimmed := strings.TrimSpace(string(raw))
	if trimmed != "" && trimmed != "null" {
		dec := json.NewDecoder(bytes.NewReader(raw))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&in); err != nil {
			return PreviewOpenInput{}, fmt.Errorf("invalid arguments: %w", err)
		}
	}
	in.PresetID = strings.TrimSpace(in.PresetID)
	in.Path = strings.TrimSpace(in.Path)
	in.Mode = strings.ToLower(strings.TrimSpace(in.Mode))
	if in.Mode != "" && in.Mode != "dev" && in.Mode != "static" {
		return PreviewOpenInput{}, fmt.Errorf("invalid mode %q: use \"dev\" or \"static\"", in.Mode)
	}
	return in, nil
}

// Call validates raw JSON arguments and invokes the turn's PreviewOpener.
func (open PreviewOpener) Call(ctx context.Context, raw json.RawMessage) (string, error) {
	if open == nil {
		return "", errors.New("live preview is not available in this turn")
	}
	in, err := ParsePreviewOpenArgs(raw)
	if err != nil {
		return "", err
	}
	return open(ctx, in)
}

func registerPreviewTools(r *ToolRegistry) {
	r.Register(OpenPreviewToolDef(), func(ctx context.Context, env ToolEnv, raw json.RawMessage) ToolOutput {
		text, err := env.OpenPreview.Call(ctx, raw)
		if err != nil {
			return toolErr("open preview: %v", err)
		}
		return toolOK(text)
	})
}
