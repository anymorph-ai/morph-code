package harness

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// Loopback MCP server names and paths shared across harnesses.
const (
	WorkerMCPServerName        = "morph-worker"
	WorkerMCPToolName          = "run_worker"
	WorkerListModelsToolName   = "list_worker_models"
	WorkerRenameThreadToolName = agent.RenameThreadToolName
	WorkerReadThreadToolName   = agent.ReadThreadToolName
	WorkerListThreadsToolName  = agent.ListThreadsToolName
	WorkerStartThreadToolName  = agent.StartThreadToolName
	WorkerOpenPreviewToolName  = agent.OpenPreviewToolName
	WorkerMCPPath              = "/v1/worker/mcp"
	workerMCPToolTimeoutSec    = 1800

	MemoryMCPServerName     = "morph-memory"
	MemoryMCPPath           = "/v1/internal/memory-mcp"
	MemoryMCPReadOnlyHeader = "X-Morph-Memory-ReadOnly"
	MemoryMCPTeamOnlyHeader = "X-Morph-Memory-TeamOnly"

	SwarmMCPServerName = "morph-swarm"
	SwarmMCPPath       = "/v1/internal/swarm-mcp"

	FigmaMCPServerName              = "morph-figma"
	FigmaMCPPath                    = "/v1/internal/figma-mcp"
	FigmaMCPReadOnlyHeader          = "X-Morph-Figma-Read-Only"
	figmaMCPToolTimeoutSec          = 300
	PluginsAttachmentDownloadHeader = "X-Morph-Attachment-Download"
	AgyAppDataDir                   = "antigravity-acp"
)

func explicitAgyTier(id string) (model.ReasoningEffort, bool) {
	lower := strings.ToLower(strings.TrimSpace(id))
	for _, tier := range agyTiers {
		if strings.HasSuffix(lower, "-"+string(tier)) {
			return tier, true
		}
	}
	return "", false
}

var figmaReadOnlyTools = []string{
	"figma_status",
	"figma_get_document_info",
	"figma_get_selection",
	"figma_get_node",
	"figma_search_nodes",
	"figma_export_image",
	"figma_get_styles",
	"figma_get_variables",
}

func isWorkerMCPActive(req TurnRequest) bool {
	return !req.IsStaff && !req.IsInternalMemory && req.WorkerMCPURL != "" && req.WorkerMCPToken != ""
}

func isFigmaMCPActive(req TurnRequest) bool {
	return !req.IsStaff && !req.IsInternalMemory && req.FigmaMCPURL != "" && req.FigmaMCPToken != ""
}

func claudeAutoApprovedFigmaTools() string {
	names := make([]string, 0, len(figmaReadOnlyTools))
	for _, tool := range figmaReadOnlyTools {
		names = append(names, "mcp__"+FigmaMCPServerName+"__"+tool)
	}
	return strings.Join(names, ",")
}

var autoApprovedWorkerTools = []string{
	WorkerListModelsToolName,
	WorkerRenameThreadToolName,
	WorkerReadThreadToolName,
	WorkerListThreadsToolName,
	WorkerOpenPreviewToolName,
}

func isAutoApprovedWorkerTool(tool string) bool {
	return slices.Contains(autoApprovedWorkerTools, tool)
}

func claudeAutoApprovedWorkerTools() string {
	names := make([]string, 0, len(autoApprovedWorkerTools))
	for _, tool := range autoApprovedWorkerTools {
		names = append(names, "mcp__"+WorkerMCPServerName+"__"+tool)
	}
	return strings.Join(names, ",")
}

func isMorphWorkerRunCall(title string) bool {
	tool, ok := morphWorkerToolName(title)
	return ok && tool == WorkerMCPToolName
}

const workerRenameThreadHint = "[Morph Code Thread Title]\nWhen the user asks to rename or retitle this chat, call the `morph-worker` MCP tool `" + WorkerRenameThreadToolName + "` with the new `title`.\n"

func workerThreadReadHint(req TurnRequest) string {
	if req.ThreadOps == nil {
		return ""
	}
	return "[Morph Code Threads]\nWhen the request links another Morph Code thread (`morph://code/thread/<id>`), references one with @, or depends on work done in another chat, call the `morph-worker` MCP tool `" + WorkerReadThreadToolName + "` with its `thread_id` (the ID or the link) to read its details, messages and live progress. `" + WorkerListThreadsToolName + "` finds a thread by title, branch or linked issue.\n"
}

func workerPreviewHint(req TurnRequest) string {
	if req.OpenPreview == nil {
		return ""
	}
	return "[Morph Code Live Preview]\nWhen the user asks to view, preview, open, or inspect the live UI/design, or after UI edits when they want to see the live result, call the `morph-worker` MCP tool `" + WorkerOpenPreviewToolName + "` (optionally passing `path`, `preset_id`, `mode`, or `force_restart`) instead of starting a dev server in bash. It boots or wakes Morph Code's lightweight multi-session preview pool and automatically opens the right-hand Preview sidebar.\n"
}

func workerPromptHint(req TurnRequest) string {
	if !isWorkerMCPActive(req) {
		return ""
	}
	threadHint := workerRenameThreadHint + workerThreadReadHint(req)
	if req.StartThread != nil {
		threadHint += "When the user asks to start work in a new thread (including in another project), use `morph-worker`'s `" + WorkerStartThreadToolName + "` instead of run_worker. Return the link and status.\n"
	}
	threadHint += workerPreviewHint(req)
	if req.IsOrchestrator {
		var hdr strings.Builder
		hdr.WriteString("[Morph Code Orchestrator]\n")
		hdr.WriteString("You are the Morph Code Orchestrator. Break complex tasks into clear steps and delegate parallel read-only research or targeted implementation/review subtasks via the `run_worker` MCP tool (`morph-worker`), optionally setting `model`, `effort`, and `workspace_path` (call `list_worker_models` to check available IDs and efforts), then synthesize and verify the final result.\n")
		if strings.TrimSpace(req.WorkerDefaultModel) != "" {
			fmt.Fprintf(&hdr, "- Default worker model (when 'model' is omitted): %s\n", strings.TrimSpace(req.WorkerDefaultModel))
		}
		if req.WorkerEffort != "" {
			fmt.Fprintf(&hdr, "- Default worker effort: %s\n", req.WorkerEffort)
		}
		return hdr.String() + threadHint
	}
	return "[Morph Code Cross-Model Workers]\nWhen asked to delegate a subtask to a specific model, provider, or reasoning effort, call the `morph-worker` MCP tool `run_worker` (with `model`, `effort`, and optional `workspace_path`; call `list_worker_models` if unsure of exact IDs or supported efforts) instead of a built-in subagent tool limited to provider tiers.\n" + threadHint
}

func imageIdentityKeys(img model.ImageInput) []string {
	var keys []string
	if id := strings.TrimSpace(img.ID); id != "" {
		keys = append(keys, "id:"+id)
	}
	if p := strings.TrimSpace(img.Path); p != "" {
		keys = append(keys, "path:"+p)
	}
	if u := strings.TrimSpace(img.URL); u != "" {
		keys = append(keys, "url:"+u)
	}
	if b64 := strings.TrimSpace(img.DataBase64); b64 != "" {
		sum := sha256.Sum256([]byte(b64))
		keys = append(keys, "b64:"+hex.EncodeToString(sum[:]))
	}
	return keys
}

// MergeTurnImages concatenates image slices in chronological order while deduplicating entries that
// share an artifact ID, file path, URL, or base64 payload.
func MergeTurnImages(groups ...[]model.ImageInput) []model.ImageInput {
	var out []model.ImageInput
	keyToIdx := make(map[string]int)
	for _, group := range groups {
		for _, img := range group {
			keys := imageIdentityKeys(img)
			if len(keys) == 0 {
				continue
			}
			dupIdx := -1
			for _, k := range keys {
				if idx, ok := keyToIdx[k]; ok {
					dupIdx = idx
					break
				}
			}
			if dupIdx >= 0 {
				dst := &out[dupIdx]
				if strings.TrimSpace(dst.ID) == "" {
					dst.ID = img.ID
				}
				if strings.TrimSpace(dst.Path) == "" {
					dst.Path = img.Path
				}
				if strings.TrimSpace(dst.Name) == "" {
					dst.Name = img.Name
				}
				if strings.TrimSpace(dst.MimeType) == "" {
					dst.MimeType = img.MimeType
				}
				if dst.SizeBytes == 0 {
					dst.SizeBytes = img.SizeBytes
				}
				if strings.TrimSpace(dst.DataBase64) == "" {
					dst.DataBase64 = img.DataBase64
				}
				if strings.TrimSpace(dst.URL) == "" {
					dst.URL = img.URL
				}
				for _, k := range imageIdentityKeys(*dst) {
					keyToIdx[k] = dupIdx
				}
				continue
			}
			idx := len(out)
			out = append(out, img)
			for _, k := range keys {
				keyToIdx[k] = idx
			}
		}
	}
	return out
}

func isAgyTransientExecutorError(err error) bool {
	if err == nil {
		return false
	}
	lower := strings.ToLower(err.Error())
	if strings.Contains(lower, "invalid_argument") ||
		strings.Contains(lower, "code 400") ||
		strings.Contains(lower, "http 400") {
		return false
	}
	return strings.Contains(lower, "output retries exhausted") ||
		strings.Contains(lower, "response attempt was discarded") ||
		strings.Contains(lower, "unspecified provider stop reason") ||
		strings.Contains(lower, "agent executor error:")
}

func isAgyWarningContinuationChunk(raw string) bool {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > 300 {
		return false
	}
	return strings.HasPrefix(strings.ToLower(trimmed), "output retries exhausted")
}

func isAgyVerificationRequiredText(raw string) bool {
	lower := strings.ToLower(raw)
	return strings.Contains(lower, "validation_required") ||
		strings.Contains(lower, "verify your account to continue") ||
		strings.Contains(lower, "verification required")
}

func isAgyPlanReadOnlyCall(kind string, rawInput map[string]any, toolHints ...string) bool {
	k := strings.ToLower(strings.TrimSpace(kind))
	if k == "read" || k == "search" || k == "think" || k == "fetch" {
		return true
	}
	for _, h := range toolHints {
		if tool, ok := morphWorkerToolName(h); ok && isAutoApprovedWorkerTool(tool) {
			return true
		}
		lower := strings.ToLower(strings.TrimSpace(h))
		if strings.HasPrefix(lower, "mcp_"+MemoryMCPServerName+"_memory_") &&
			(strings.HasSuffix(lower, "_search") || strings.HasSuffix(lower, "_read") || strings.HasSuffix(lower, "_list")) {
			return true
		}
	}
	if cmd := firstStringField(rawInput, "CommandLine", "command", "cmd"); cmd != "" {
		return agent.IsReadOnlyBashCommand(cmd)
	}
	return false
}

func isAgyMCP400SchemaError(err error) bool {
	if err == nil || errors.Is(err, context.Canceled) {
		return false
	}
	lower := strings.ToLower(err.Error())
	return (strings.Contains(lower, "code 400") || strings.Contains(lower, "http 400") || strings.Contains(lower, "invalid_argument")) &&
		(strings.Contains(lower, "generatecontentrequest.tools") || strings.Contains(lower, "function_declarations") || strings.Contains(lower, "tool declaration") || strings.Contains(lower, "missing field"))
}

func (r TurnRequest) waitPreTurnSnapshot() {
	if r.WaitPreTurnSnapshot != nil {
		r.WaitPreTurnSnapshot()
	}
}

func prependMemoryPrefetchHints(req TurnRequest, promptText string) string {
	if req.MemoryDisabled || req.IsInternalMemory {
		return promptText
	}
	hints := strings.TrimSpace(req.MemoryPrefetchHints)
	if hints == "" {
		return promptText
	}
	if strings.TrimSpace(promptText) == "" {
		return hints
	}
	return hints + "\n\n" + promptText
}

func canonicalPreviewTool(toolName, rawTitle string, inputMap map[string]any) string {
	return ""
}

func extractToolPreviewByCanonical(canonical, rawText, inputJSON string) []model.ToolPreviewItem {
	return nil
}

func extractToolPreview(toolName, rawTitle string, inputMap map[string]any, rawOutText, status string) []model.ToolPreviewItem {
	return nil
}

func boundToolPreview(items []model.ToolPreviewItem) []model.ToolPreviewItem {
	if len(items) > 10 {
		return items[:10]
	}
	return items
}
