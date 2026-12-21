package agent

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
)

// maxPluginAttachmentFileBytes caps one local file read for a morph-plugins attachment (Gmail's message limit).
// The plugin gateway still enforces its own, smaller per-draft budget and reports it to the agent.
const maxPluginAttachmentFileBytes = 25 * 1024 * 1024

// resolvePluginAttachmentPaths replaces `attachments[].path` and `add_attachments[].path` entries in a
// morph-plugins tool call (direct, or wrapped in morph_plugin_call `arguments`) with the file's original bytes
// as `content_base64`.
//
// The plugin gateway runs remotely and cannot read the agent's workspace, and a model cannot reliably type
// a PDF's base64, so without this the agent falls back to attaching extracted text instead of the original
// file. The path is resolved like the read tool (absolute, `~/`, or workspace-relative). The transcript keeps
// the short path; only the outgoing MCP request carries the bytes.
func resolvePluginAttachmentPaths(toolName string, args map[string]any, workspace string) error {
	return ResolvePluginAttachmentPathsInRoots(toolName, args, workspace, "", nil)
}

// ResolvePluginAttachmentPaths resolves local file `path` entries in `attachments` and `add_attachments`
// without extra root restrictions (for local single-user sessions).
func ResolvePluginAttachmentPaths(toolName string, args map[string]any, workspace string) error {
	return ResolvePluginAttachmentPathsInRoots(toolName, args, workspace, "", nil)
}

// ResolvePluginAttachmentPathsInRoots resolves local file `path` entries in `attachments`, `add_attachments`,
// and top-level file upload calls (`slack_upload_file`) for a morph-plugins call. When homeDir is non-empty,
// `~/` expands against homeDir rather than the daemon process's HOME. When allowedRoots is non-empty,
// symlink-resolved target files must reside inside at least one allowed root so multi-tenant cloud daemons
// never read files outside the calling member's directories.
func ResolvePluginAttachmentPathsInRoots(toolName string, args map[string]any, workspace, homeDir string, allowedRoots []string) error {
	if args == nil {
		return nil
	}
	if toolName == "morph_plugin_call" {
		inner, ok := args["arguments"].(map[string]any)
		if !ok {
			raw, isString := args["arguments"].(string)
			if !isString || json.Unmarshal([]byte(raw), &inner) != nil || inner == nil {
				return nil
			}
		}
		targetTool := unwrapMorphPluginCallToolName(args)
		if err := ResolvePluginAttachmentPathsInRoots(targetTool, inner, workspace, homeDir, allowedRoots); err != nil {
			return err
		}
		args["arguments"] = inner
		return nil
	}

	resolvedRoots := resolveAllowedRoots(allowedRoots)
	enforceRoots := len(allowedRoots) > 0
	for _, field := range []string{"attachments", "add_attachments"} {
		if err := resolveAttachmentFieldPaths(args, field, workspace, homeDir, resolvedRoots, enforceRoots); err != nil {
			return err
		}
	}
	if isTopLevelFileUploadTool(toolName) {
		if _, err := resolveSingleAttachmentObject(args, "file", workspace, homeDir, resolvedRoots, enforceRoots); err != nil {
			return err
		}
	}
	return nil
}

func unwrapMorphPluginCallToolName(args map[string]any) string {
	if name, _ := args["name"].(string); strings.TrimSpace(name) != "" {
		return strings.TrimSpace(name)
	}
	prov, _ := args["provider"].(string)
	shortTool, _ := args["tool"].(string)
	prov = strings.ToLower(strings.TrimSpace(prov))
	shortTool = strings.TrimSpace(shortTool)
	if prov != "" && shortTool != "" {
		if strings.HasPrefix(strings.ToLower(shortTool), prov+"_") {
			return shortTool
		}
		return prov + "_" + shortTool
	}
	return ""
}

func isTopLevelFileUploadTool(toolName string) bool {
	return strings.EqualFold(strings.TrimSpace(toolName), "slack_upload_file")
}

func resolveAttachmentFieldPaths(args map[string]any, field, workspace, homeDir string, resolvedRoots []string, enforceRoots bool) error {
	var list []any
	switch v := args[field].(type) {
	case []any:
		list = v
	case string:
		if json.Unmarshal([]byte(v), &list) != nil {
			return nil
		}
	default:
		return nil
	}
	changed := false
	for i, item := range list {
		att, ok := item.(map[string]any)
		if !ok {
			continue
		}
		itemChanged, err := resolveSingleAttachmentObject(att, fmt.Sprintf("%s[%d]", field, i), workspace, homeDir, resolvedRoots, enforceRoots)
		if err != nil {
			return err
		}
		if itemChanged {
			changed = true
		}
	}
	if changed {
		args[field] = list
	}
	return nil
}

func resolveSingleAttachmentObject(att map[string]any, label, workspace, homeDir string, resolvedRoots []string, enforceRoots bool) (bool, error) {
	rawPath, _ := att["path"].(string)
	if strings.TrimSpace(rawPath) == "" {
		return false, nil
	}
	if s, _ := att["content_base64"].(string); strings.TrimSpace(s) != "" {
		// Explicit bytes win; drop the path so the gateway does not reject it as unread.
		delete(att, "path")
		return true, nil
	}
	absPath, err := resolveAttachmentPath(workspace, homeDir, rawPath)
	if err != nil {
		return false, fmt.Errorf("%s.path: %v", label, err)
	}
	if enforceRoots {
		if err := verifyPathInAllowedRoots(absPath, resolvedRoots); err != nil {
			return false, fmt.Errorf("%s.path %s: %v", label, rawPath, err)
		}
	}
	info, err := os.Stat(absPath)
	if err != nil {
		return false, fmt.Errorf("%s.path %s: %v", label, rawPath, err)
	}
	if !info.Mode().IsRegular() {
		return false, fmt.Errorf("%s.path %s is not a regular file", label, rawPath)
	}
	if info.Size() == 0 {
		return false, fmt.Errorf("%s.path %s is empty", label, rawPath)
	}
	if info.Size() > maxPluginAttachmentFileBytes {
		return false, fmt.Errorf("%s.path %s is %.1f MB, larger than the %d MB attachment limit; share a Drive link instead",
			label, rawPath, float64(info.Size())/(1024*1024), maxPluginAttachmentFileBytes/(1024*1024))
	}
	data, err := os.ReadFile(absPath)
	if err != nil {
		return false, fmt.Errorf("%s.path %s: %v", label, rawPath, err)
	}
	if name, _ := att["filename"].(string); strings.TrimSpace(name) == "" {
		att["filename"] = filepath.Base(absPath)
	}
	// mime_type stays as given; the gateway guesses it from the filename (pdf, hwp, office, images).
	att["content_base64"] = base64.StdEncoding.EncodeToString(data)
	delete(att, "content")
	delete(att, "path")
	return true, nil
}

func resolveAttachmentPath(workspace, homeDir, rawPath string) (string, error) {
	p := strings.TrimSpace(rawPath)
	if p == "" {
		return resolveToolPath(workspace, rawPath)
	}
	if strings.HasPrefix(p, "~/") && strings.TrimSpace(homeDir) != "" {
		p = filepath.Join(strings.TrimSpace(homeDir), p[2:])
		return filepath.Clean(p), nil
	}
	return resolveToolPath(workspace, p)
}

func resolveAllowedRoots(roots []string) []string {
	if len(roots) == 0 {
		return nil
	}
	out := make([]string, 0, len(roots))
	seen := make(map[string]struct{}, len(roots))
	for _, r := range roots {
		r = strings.TrimSpace(r)
		if r == "" {
			continue
		}
		cleaned := filepath.Clean(r)
		if eval, err := filepath.EvalSymlinks(cleaned); err == nil {
			cleaned = eval
		}
		if _, dup := seen[cleaned]; !dup {
			seen[cleaned] = struct{}{}
			out = append(out, cleaned)
		}
	}
	return out
}

func verifyPathInAllowedRoots(absPath string, resolvedRoots []string) error {
	if len(resolvedRoots) == 0 {
		return fmt.Errorf("access denied: no allowed workspace roots")
	}
	target, err := filepath.EvalSymlinks(absPath)
	if err != nil {
		// Preserve normal os.Stat error for non-existent files after checking cleaned parent path.
		if os.IsNotExist(err) {
			if isContainedInAny(filepath.Clean(absPath), resolvedRoots) {
				return nil
			}
			return fmt.Errorf("outside allowed workspace roots")
		}
		return err
	}
	if !isContainedInAny(target, resolvedRoots) {
		return fmt.Errorf("outside allowed workspace roots")
	}
	return nil
}

func isContainedInAny(target string, roots []string) bool {
	for _, root := range roots {
		rel, err := filepath.Rel(root, target)
		if err != nil {
			continue
		}
		if rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)) && !filepath.IsAbs(rel)) {
			return true
		}
	}
	return false
}

// verifyWritePathInAllowedRoots checks that writing to absPath cannot escape allowedRoots via `..`
// or via a symlink on either an existing ancestor directory or an existing destination file.
func verifyWritePathInAllowedRoots(absPath string, resolvedRoots []string) error {
	if len(resolvedRoots) == 0 {
		return fmt.Errorf("access denied: no allowed workspace roots")
	}
	cleaned := filepath.Clean(absPath)
	if info, err := os.Lstat(cleaned); err == nil {
		if info.Mode()&os.ModeSymlink != 0 {
			resolved, evalErr := filepath.EvalSymlinks(cleaned)
			if evalErr != nil {
				return fmt.Errorf("outside allowed workspace roots")
			}
			if !isContainedInAny(resolved, resolvedRoots) {
				return fmt.Errorf("outside allowed workspace roots")
			}
			return nil
		}
	}
	var tail []string
	cur := cleaned
	for {
		if _, err := os.Lstat(cur); err == nil {
			resolvedAncestor, evalErr := filepath.EvalSymlinks(cur)
			if evalErr != nil {
				return fmt.Errorf("outside allowed workspace roots")
			}
			target := resolvedAncestor
			for i := len(tail) - 1; i >= 0; i-- {
				target = filepath.Join(target, tail[i])
			}
			if !isContainedInAny(filepath.Clean(target), resolvedRoots) {
				return fmt.Errorf("outside allowed workspace roots")
			}
			return nil
		}
		parent := filepath.Dir(cur)
		if parent == cur {
			return fmt.Errorf("outside allowed workspace roots")
		}
		tail = append(tail, filepath.Base(cur))
		cur = parent
	}
}

func sanitizeDownloadFilename(raw string) string {
	s := strings.TrimSpace(raw)
	s = strings.ReplaceAll(s, "\\", "/")
	s = filepath.Base(s)
	var b strings.Builder
	for _, r := range s {
		if r == 0 || r < 0x20 || r == '/' || r == '\\' {
			b.WriteByte('_')
		} else {
			b.WriteRune(r)
		}
	}
	out := strings.TrimSpace(b.String())
	if out == "" || out == "." || out == ".." {
		return "attachment"
	}
	if len(out) > 160 {
		ext := filepath.Ext(out)
		if len(ext) > 0 && len(ext) <= 16 {
			out = out[:160-len(ext)] + ext
		} else {
			out = out[:160]
		}
	}
	return out
}

func sanitizeDownloadFileID(raw string) string {
	var b strings.Builder
	for _, r := range strings.TrimSpace(raw) {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '_' || r == '-' {
			b.WriteRune(r)
			if b.Len() >= 32 {
				break
			}
		}
	}
	return b.String()
}

// MaterializePluginAttachmentDownloadsInRoots detects a `_morph_file_download` envelope emitted by the
// Worker plugin gateway (when `X-Morph-Attachment-Download: 1` is set), writes the original binary bytes
// safely to disk (`.morph-uploads/downloads/` or a containment-verified `save_to` path), strips the large
// `_morph_file_download` base64 payload, and injects `local_path` + `saved_bytes` into the JSON response.
func MaterializePluginAttachmentDownloadsInRoots(payloadText, workspace, homeDir string, allowedRoots []string) (string, bool) {
	if !strings.Contains(payloadText, `"_morph_file_download"`) {
		return payloadText, false
	}
	var obj map[string]any
	if err := json.Unmarshal([]byte(payloadText), &obj); err != nil || obj == nil {
		return payloadText, false
	}
	dl, ok := obj["_morph_file_download"].(map[string]any)
	if !ok {
		return payloadText, false
	}
	// Always strip raw base64 so it never leaks into the model context even if saving fails.
	delete(obj, "_morph_file_download")

	rawB64, _ := dl["content_base64"].(string)
	data, err := decodeAttachmentBase64(rawB64)
	if err != nil {
		obj["download_error"] = fmt.Sprintf("invalid attachment bytes: %v", err)
		out, mErr := json.Marshal(obj)
		if mErr != nil {
			return payloadText, false
		}
		return string(out), true
	}
	if int64(len(data)) > maxPluginAttachmentFileBytes {
		obj["download_error"] = fmt.Sprintf("attachment exceeds %d MB download limit", maxPluginAttachmentFileBytes/(1024*1024))
		out, mErr := json.Marshal(obj)
		if mErr != nil {
			return payloadText, false
		}
		return string(out), true
	}

	rawName, _ := dl["filename"].(string)
	if strings.TrimSpace(rawName) == "" {
		rawName, _ = obj["filename"].(string)
	}
	safeName := sanitizeDownloadFilename(rawName)
	rawID, _ := dl["file_id"].(string)
	safeID := sanitizeDownloadFileID(rawID)
	rawSaveTo, _ := dl["save_to"].(string)
	saveTo := strings.TrimSpace(rawSaveTo)

	resolvedRoots := resolveAllowedRoots(allowedRoots)
	enforceRoots := len(allowedRoots) > 0

	var destPath string
	if saveTo != "" {
		resolved, rErr := resolveAttachmentPath(workspace, homeDir, saveTo)
		if rErr != nil {
			obj["download_error"] = fmt.Sprintf("invalid save_to path: %v", rErr)
			out, mErr := json.Marshal(obj)
			if mErr != nil {
				return payloadText, false
			}
			return string(out), true
		}
		if strings.HasSuffix(saveTo, "/") || strings.HasSuffix(saveTo, "\\") {
			resolved = filepath.Join(resolved, safeName)
		} else if info, statErr := os.Stat(resolved); statErr == nil && info.IsDir() {
			resolved = filepath.Join(resolved, safeName)
		}
		destPath = resolved
	} else {
		baseDir := defaultAttachmentDownloadDir(workspace, resolvedRoots, enforceRoots)
		fileName := safeName
		if safeID != "" && !strings.HasPrefix(safeName, safeID+"-") {
			fileName = safeID + "-" + safeName
		}
		destPath = filepath.Join(baseDir, fileName)
	}

	if enforceRoots {
		if err := verifyWritePathInAllowedRoots(destPath, resolvedRoots); err != nil {
			obj["download_error"] = fmt.Sprintf("save_to %q rejected: %v", saveTo, err)
			out, mErr := json.Marshal(obj)
			if mErr != nil {
				return payloadText, false
			}
			return string(out), true
		}
	}

	if err := os.MkdirAll(filepath.Dir(destPath), 0o755); err != nil {
		obj["download_error"] = fmt.Sprintf("create download directory failed: %v", err)
		out, mErr := json.Marshal(obj)
		if mErr != nil {
			return payloadText, false
		}
		return string(out), true
	}
	if err := os.WriteFile(destPath, data, 0o600); err != nil {
		obj["download_error"] = fmt.Sprintf("write downloaded attachment failed: %v", err)
		out, mErr := json.Marshal(obj)
		if mErr != nil {
			return payloadText, false
		}
		return string(out), true
	}

	obj["local_path"] = destPath
	obj["saved_bytes"] = len(data)
	out, mErr := json.Marshal(obj)
	if mErr != nil {
		return payloadText, false
	}
	return string(out), true
}

func defaultAttachmentDownloadDir(workspace string, resolvedRoots []string, enforceRoots bool) string {
	ws := strings.TrimSpace(workspace)
	if ws != "" {
		cand := filepath.Join(ws, ".morph-uploads", "downloads")
		if !enforceRoots || verifyWritePathInAllowedRoots(cand, resolvedRoots) == nil {
			return cand
		}
	}
	if len(resolvedRoots) > 0 {
		return filepath.Join(resolvedRoots[0], ".morph-uploads", "downloads")
	}
	return filepath.Join(os.TempDir(), "morph-downloads")
}

func decodeAttachmentBase64(raw string) ([]byte, error) {
	clean := strings.TrimSpace(raw)
	if idx := strings.Index(strings.ToLower(clean), ";base64,"); strings.HasPrefix(strings.ToLower(clean), "data:") && idx > 0 {
		clean = clean[idx+len(";base64,"):]
	}
	clean = strings.Map(func(r rune) rune {
		if r == ' ' || r == '\t' || r == '\r' || r == '\n' {
			return -1
		}
		return r
	}, clean)
	if clean == "" {
		return nil, fmt.Errorf("empty base64 payload")
	}
	return base64.StdEncoding.DecodeString(clean)
}
