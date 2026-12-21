package server

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
)

const maxUploadBytes = 15 * 1024 * 1024
const maxReadRawFileBytes = 50 * 1024 * 1024

var extraMimeByExt = map[string]string{
	".pdf":  "application/pdf",
	".svg":  "image/svg+xml",
	".md":   "text/markdown; charset=utf-8",
	".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
	".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
	".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
}

var markdownImageRe = regexp.MustCompile(`!\[([^\]]*)\]\(([^)\s]+)(?:\s+"[^"]*")?\)`)

var imageExts = map[string]string{
	".png":  "image/png",
	".jpg":  "image/jpeg",
	".jpeg": "image/jpeg",
	".webp": "image/webp",
	".gif":  "image/gif",
	".svg":  "image/svg+xml",
}

func isImageExt(path string) (string, bool) {
	mt, ok := imageExts[strings.ToLower(filepath.Ext(path))]
	return mt, ok
}

// documentExts and dataExts sort uploaded files into the artifact kinds the apps show differently.
var documentExts = map[string]bool{
	".pdf": true, ".md": true, ".markdown": true, ".txt": true, ".rtf": true, ".doc": true, ".docx": true,
	".ppt": true, ".pptx": true, ".hwp": true, ".hwpx": true, ".html": true, ".htm": true,
}

var dataExts = map[string]bool{
	".csv": true, ".tsv": true, ".json": true, ".jsonl": true, ".ndjson": true, ".xml": true, ".yaml": true,
	".yml": true, ".xls": true, ".xlsx": true, ".parquet": true, ".sqlite": true, ".db": true,
}

// uploadKind is the artifact kind of an uploaded file: image, document, data, or file for code, archives and
// anything else.
func uploadKind(name, mimeType string) string {
	ext := strings.ToLower(filepath.Ext(name))
	switch {
	case strings.HasPrefix(mimeType, "image/"):
		return "image"
	case documentExts[ext] || mimeType == "application/pdf":
		return "document"
	case dataExts[ext] || mimeType == "text/csv" || mimeType == "application/json":
		return "data"
	}
	if _, ok := isImageExt(name); ok {
		return "image"
	}
	return "file"
}

func sanitizeUploadFilename(name string) string {
	base := filepath.Base(strings.TrimSpace(name))
	if base == "" || base == "." || base == "/" {
		return "image.png"
	}
	var b strings.Builder
	for _, r := range base {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '-' || r == '_' {
			b.WriteRune(r)
		} else {
			b.WriteByte('_')
		}
	}
	out := b.String()
	if out == "" {
		return "image.png"
	}
	return out
}

// collectTurnImages discovers images referenced in Markdown (`![alt](path)`) and newly written
// image files inside workDir during the turn, registers them as Artifacts, and returns inline blocks. A zero since
// skips the scan for new files, for a turn that writes none while another thread may write in the same folder.
func (s *Server) collectTurnImages(projectID, threadID, memberID, workDir, markdown string, since time.Time) []model.TurnBlock {
	seen := make(map[string]bool)
	type candidate struct {
		path string
		alt  string
	}
	var candidates []candidate

	// 1. Markdown inline image paths (local absolute, file://, or workspace-relative).
	for _, m := range markdownImageRe.FindAllStringSubmatch(markdown, 12) {
		alt := strings.TrimSpace(m[1])
		src := strings.TrimSpace(m[2])
		if src == "" || strings.HasPrefix(src, "http://") || strings.HasPrefix(src, "https://") || strings.HasPrefix(src, "data:") || strings.HasPrefix(src, "/v1/code/") {
			continue
		}
		p := strings.TrimPrefix(src, "file://")
		if !filepath.IsAbs(p) && workDir != "" {
			p = filepath.Join(workDir, p)
		}
		p = filepath.Clean(p)
		if _, ok := isImageExt(p); ok && !seen[p] {
			seen[p] = true
			candidates = append(candidates, candidate{path: p, alt: alt})
		}
	}

	// 2. Newly created/modified image files inside workDir during this turn (bounded fast scan).
	if workDir != "" && !since.IsZero() {
		skip := map[string]bool{
			".git": true, "node_modules": true, ".build": true, ".derived": true,
			".worktrees": true, ".morph-uploads": true, ".venv": true, "dist": true,
			"DerivedData": true, ".next": true, "target": true,
		}
		scanned := 0
		scanDeadline := time.Now().Add(120 * time.Millisecond)
		errStopScan := errors.New("scan_budget_reached")
		_ = filepath.WalkDir(workDir, func(path string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			scanned++
			if len(candidates) >= 8 || scanned > 400 || time.Now().After(scanDeadline) {
				return errStopScan
			}
			if d.IsDir() {
				if path != workDir && skip[d.Name()] {
					return filepath.SkipDir
				}
				rel, _ := filepath.Rel(workDir, path)
				if strings.Count(rel, string(filepath.Separator)) >= 2 {
					return filepath.SkipDir
				}
				return nil
			}
			if _, ok := isImageExt(path); !ok {
				return nil
			}
			info, statErr := d.Info()
			if statErr != nil || info.Size() == 0 || info.Size() > maxUploadBytes {
				return nil
			}
			if !info.ModTime().Before(since.Add(-1 * time.Second)) {
				clean := filepath.Clean(path)
				if !seen[clean] {
					seen[clean] = true
					candidates = append(candidates, candidate{path: clean, alt: d.Name()})
				}
			}
			return nil
		})
	}

	var blocks []model.TurnBlock
	for _, c := range candidates {
		info, err := os.Stat(c.path)
		if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxUploadBytes {
			continue
		}
		mimeType, _ := isImageExt(c.path)
		name := c.alt
		if name == "" {
			name = filepath.Base(c.path)
		}
		art, err := s.store.SaveArtifact(model.Artifact{
			ProjectID: projectID,
			ThreadID:  threadID,
			MemberID:  memberID,
			Name:      name,
			Kind:      "image",
			MimeType:  mimeType,
			SizeBytes: info.Size(),
			FilePath:  c.path,
		})
		if err != nil {
			continue
		}
		contentURL := "/v1/code/artifacts/" + art.ID + "/content"
		blocks = append(blocks, model.TurnBlock{
			ID:           "blk-img-" + art.ID,
			Kind:         model.BlockArtifact,
			Title:        name,
			ArtifactID:   art.ID,
			ArtifactKind: "image",
			MimeType:     mimeType,
			FilePath:     c.path,
			ImageURL:     contentURL,
			Status:       "ok",
		})
	}
	return blocks
}

func (s *Server) buildAvailableModels(ctx context.Context, memberID string) []model.ModelOption {
	cliAvail := harness.DetectNativeCLIAvailability()
	keyAvail := s.providers.BuiltinKeyStatus()
	healthy := map[model.Provider]bool{
		model.ProviderAgy:      cliAvail[string(model.ProviderAgy)],
		model.ProviderClaude:   cliAvail[string(model.ProviderClaude)] || keyAvail[string(model.ProviderClaude)],
		model.ProviderCodex:    cliAvail[string(model.ProviderCodex)] || keyAvail[string(model.ProviderCodex)],
		model.ProviderDeepSeek: keyAvail[string(model.ProviderDeepSeek)],
	}
	anyHealthy := healthy[model.ProviderAgy] || healthy[model.ProviderClaude] || healthy[model.ProviderCodex] || healthy[model.ProviderDeepSeek]
	for _, cp := range s.providers.List() {
		if cp.Enabled && len(cp.Models) > 0 {
			anyHealthy = true
			break
		}
	}
	reasonFor := func(p model.Provider) string {
		if healthy[p] {
			return ""
		}
		switch p {
		case model.ProviderAgy:
			return "Install official agy CLI and sign in locally"
		case model.ProviderClaude:
			return "Install claude CLI or set ANTHROPIC_API_KEY"
		case model.ProviderCodex:
			return "Install codex CLI or set OPENAI_API_KEY"
		case model.ProviderDeepSeek:
			return "Set DEEPSEEK_API_KEY in Settings"
		default:
			return "Provider not configured"
		}
	}

	allEfforts := model.Efforts

	out := []model.ModelOption{
		{ID: "auto", Name: "Auto", Provider: "auto", Detail: "Route to best available model", Available: anyHealthy, Efforts: allEfforts},
	}
	if !anyHealthy {
		out[0].UnavailableReason = "Install Antigravity/Claude/Codex CLI or configure an API key in Settings"
	}

	seen := map[string]bool{"auto": true, model.ModelOrchestrator: true}
	addOpt := func(opt model.ModelOption) {
		if !seen[opt.ID] {
			seen[opt.ID] = true
			out = append(out, opt)
		}
	}

	// Reserve slot 1 for the selectable Orchestrator model; populated below once backing models are collected.
	out = append(out, model.ModelOption{
		ID:       model.ModelOrchestrator,
		Name:     "Orchestrator",
		Provider: "orchestrator",
		Detail:   "Decomposes tasks and delegates to parallel workers",
		Efforts:  allEfforts,
	})

	agyEfforts := []model.ReasoningEffort{model.EffortLow, model.EffortMedium, model.EffortHigh, model.EffortXHigh}
	if agyAd, ok := s.orch.NativeCLIAdapters[model.ProviderAgy].(*harness.AgyACPAdapter); ok {
		if discovered := agyAd.AvailableModels(); len(discovered) > 0 {
			for _, mid := range discovered {
				effs := harness.AgyEfforts(mid, discovered)
				addOpt(model.ModelOption{
					ID:                "agy/" + mid,
					Name:              mid,
					Provider:          "antigravity",
					Detail:            "Official agy CLI (ACP)",
					Available:         healthy[model.ProviderAgy],
					UnavailableReason: reasonFor(model.ProviderAgy),
					Efforts:           effs,
				})
			}
		}
	}
	addOpt(model.ModelOption{ID: "agy/gemini-4-neon-medium", Name: "Gemini 4 Neon", Provider: "antigravity", Detail: "Balanced default · Official agy CLI", Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts})
	addOpt(model.ModelOption{ID: "agy/gemini-helium-high", Name: "Gemini Helium", Provider: "antigravity", Detail: "Standard coding · Official agy CLI", Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts})
	addOpt(model.ModelOption{ID: "agy/gemini-3.8-flash-high", Name: "Gemini 3.8 Flash", Provider: "antigravity", Detail: "Ultra-fast iterations · Official agy CLI", Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-fable-5-2", Name: "Claude Fable 5.2", Provider: "claude", Detail: "Long-horizon autonomous work", Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-opus-5-5", Name: "Claude Opus 5.5", Provider: "claude", Detail: "Deep debugging and architecture", Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-sonnet-5-5", Name: "Claude Sonnet 5.5", Provider: "claude", Detail: "Fast everyday coding", Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "codex/gpt-6.3-astra", Name: "GPT-6.3 Astra", Provider: "codex", Detail: "Deep research and reasoning", Available: healthy[model.ProviderCodex], UnavailableReason: reasonFor(model.ProviderCodex), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "codex/gpt-6.2-sol", Name: "GPT-6.2 Sol", Provider: "codex", Detail: "Fast balanced coding", Available: healthy[model.ProviderCodex], UnavailableReason: reasonFor(model.ProviderCodex), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "deepseek/deepseek-v4.1-flash-ultrafast", Name: "DeepSeek Ultrafast", Provider: "deepseek", Detail: "Ultra-fast low-latency API", Available: healthy[model.ProviderDeepSeek], UnavailableReason: reasonFor(model.ProviderDeepSeek), Efforts: harness.DeepSeekEfforts})
	addOpt(model.ModelOption{ID: "deepseek/deepseek-v4.1-flash-eco", Name: "DeepSeek Eco", Provider: "deepseek", Detail: "Low-cost fast edits", Available: healthy[model.ProviderDeepSeek], UnavailableReason: reasonFor(model.ProviderDeepSeek), Efforts: harness.DeepSeekEfforts})

	// Dynamically include every enabled user-registered custom provider's models.
	if s.providers != nil {
		for _, cp := range s.providers.List() {
			if !cp.Enabled {
				continue
			}
			for _, cm := range cp.Models {
				fullID := cp.ID + "/" + cm.ID
				displayName := strings.TrimSpace(cm.Name)
				if displayName == "" {
					displayName = cp.Name + " · " + cm.ID
				}
				var efforts []model.ReasoningEffort
				if cm.Reasoning {
					efforts = allEfforts
				}
				addOpt(model.ModelOption{
					ID:        fullID,
					Name:      displayName,
					Provider:  cp.ID,
					Detail:    cp.Name + " · Custom Provider",
					Available: true,
					Efforts:   efforts,
				})
			}
		}
	}
	// Fill the Orchestrator model option from the member's configured OrchestratorModel.
	orchModelID := model.DefaultOrchestratorModel
	if strings.TrimSpace(memberID) != "" {
		if cfg := s.LoadHarnessSettings(memberID, ""); strings.TrimSpace(cfg.OrchestratorModel) != "" {
			orchModelID = cfg.OrchestratorModel
		}
	}
	orchOpt := &out[1]
	matchedBacking := false
	workerTag := i18n.T(ctx, "병렬 워커", "Parallel Workers")
	for _, m := range out[2:] {
		if strings.EqualFold(m.ID, orchModelID) {
			orchOpt.Detail = m.Name + " · " + workerTag
			orchOpt.Available = m.Available
			orchOpt.UnavailableReason = m.UnavailableReason
			orchOpt.Efforts = m.Efforts
			matchedBacking = true
			break
		}
	}
	if !matchedBacking {
		p, _ := router.ResolveModelProvider(orchModelID, "")
		orchOpt.Detail = orchModelID + " · " + workerTag
		orchOpt.Available = healthy[p]
		orchOpt.UnavailableReason = reasonFor(p)
	}
	return out
}

func isExposedAgyModel(mid string) bool {
	base := strings.ToLower(strings.TrimSpace(mid))
	for _, tier := range []string{"-xhigh", "-high", "-medium", "-low"} {
		if strings.HasSuffix(base, tier) {
			base = strings.TrimSuffix(base, tier)
			break
		}
	}
	switch base {
	case "gemini-4-neon", "gemini-4-hydrogen", "gemini-3.8-flash", "gemini-pro-orchestrator-neon":
		return true
	default:
		return false
	}
}

func prettyAgyModelName(id string) string {
	parts := strings.Split(id, "-")
	for i, p := range parts {
		if p == "" {
			continue
		}
		switch strings.ToLower(p) {
		case "xhigh":
			parts[i] = "XHigh"
		case "oss":
			parts[i] = "OSS"
		case "gpt":
			parts[i] = "GPT"
		default:
			parts[i] = strings.ToUpper(p[:1]) + p[1:]
		}
	}
	return strings.Join(parts, " ")
}

func (s *Server) handleListModels(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"models": s.buildAvailableModels(r.Context(), memberFromReq(r))})
}

func (s *Server) handleDeleteProject(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberProject(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	// The project's threads go with it, and so do the turns running in them.
	for _, th := range s.store.ListThreads("", id) {
		if lt := s.turnFor(th.ID); lt != nil {
			lt.cancel()
		}
	}
	if !s.store.DeleteProject(id) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": id})
}

func (s *Server) handleDeleteThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if lt := s.turnFor(id); lt != nil {
		lt.cancel()
	}
	if !th.IsSide() {
		s.deleteSideChats(memberFromReq(r), id)
	}
	if !s.store.DeleteThread(id) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": id})
}

func (s *Server) handleGetArtifactContent(w http.ResponseWriter, r *http.Request) {
	art, ok := s.memberArtifact(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_not_found"})
		return
	}
	data, err := os.ReadFile(art.FilePath)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_file_missing"})
		return
	}
	ct := art.MimeType
	if ct == "" {
		ct = mime.TypeByExtension(strings.ToLower(filepath.Ext(art.FilePath)))
	}
	if ct == "" {
		ct = http.DetectContentType(data)
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Cache-Control", "private, max-age=300")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func pathWithinRoot(candidate, root string) bool {
	if strings.TrimSpace(root) == "" {
		return false
	}
	cleanRoot := filepath.Clean(root)
	cleanCand := filepath.Clean(candidate)
	if !lexicallyWithin(cleanCand, cleanRoot) {
		return false
	}
	// Resolve symlinks on both root and candidate (or candidate's nearest existing ancestor) so a symlink inside
	// a workspace cannot escape into /var/lib/morphcode (accounts.json, state.db, other members' files).
	realRoot, rootErr := filepath.EvalSymlinks(cleanRoot)
	if rootErr != nil {
		realRoot = cleanRoot
	}
	realCand, candErr := evalSymlinksOrAncestor(cleanCand)
	if candErr != nil {
		return false
	}
	return lexicallyWithin(realCand, realRoot)
}

func lexicallyWithin(cleanCand, cleanRoot string) bool {
	if cleanCand == cleanRoot {
		return true
	}
	rel, err := filepath.Rel(cleanRoot, cleanCand)
	return err == nil && !strings.HasPrefix(rel, "..") && rel != ".."
}

func evalSymlinksOrAncestor(path string) (string, error) {
	if realPath, err := filepath.EvalSymlinks(path); err == nil {
		return realPath, nil
	}
	// If the leaf does not exist yet, resolve its existing parent directory and re-join the tail.
	cur := path
	var tail []string
	for {
		parent := filepath.Dir(cur)
		if parent == cur {
			return filepath.Clean(path), nil
		}
		tail = append([]string{filepath.Base(cur)}, tail...)
		if realParent, err := filepath.EvalSymlinks(parent); err == nil {
			parts := append([]string{realParent}, tail...)
			return filepath.Join(parts...), nil
		}
		cur = parent
	}
}

func decodeRawFilePath(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(strings.ToLower(trimmed), "file://") {
		return trimmed
	}
	if u, err := url.Parse(trimmed); err == nil && u.Path != "" {
		return u.Path
	}
	stripped := trimmed[len("file://"):]
	if idx := strings.IndexByte(stripped, '#'); idx >= 0 {
		stripped = stripped[:idx]
	}
	if unescaped, err := url.PathUnescape(stripped); err == nil {
		return unescaped
	}
	return stripped
}

// rawFilePathVariants returns the path as requested plus, when it still carries percent escapes
// (a link a client did not fully decode), the unescaped variant. Each variant is still confined
// to the member's workspace by the caller.
func rawFilePathVariants(rawPath string) []string {
	if !strings.Contains(rawPath, "%") {
		return []string{rawPath}
	}
	decoded, err := url.PathUnescape(rawPath)
	if err != nil || decoded == rawPath {
		return []string{rawPath}
	}
	return []string{rawPath, decoded}
}

func (s *Server) handleReadRawFile(w http.ResponseWriter, r *http.Request) {
	rawPath := decodeRawFilePath(r.URL.Query().Get("path"))
	projectID := strings.TrimSpace(r.URL.Query().Get("projectId"))
	threadID := strings.TrimSpace(r.URL.Query().Get("threadId"))
	if rawPath == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing_path"})
		return
	}

	// A member reads files inside their own workspaces and worktrees, and the images and files their turns
	// showed from elsewhere. The daemon's own folder, with the account vault, is not among them.
	memberID := memberFromReq(r)
	var allowed []string
	var baseDirs []string
	if threadID != "" {
		if th, ok := s.memberThread(r, threadID); ok && strings.TrimSpace(th.WorktreePath) != "" {
			baseDirs = append(baseDirs, th.WorktreePath)
		}
	}
	if proj, ok := s.memberProject(r, projectID); ok && strings.TrimSpace(proj.WorkspacePath) != "" {
		baseDirs = append(baseDirs, proj.WorkspacePath)
	}
	for _, p := range s.store.ListProjects(memberID) {
		allowed = append(allowed, p.WorkspacePath)
	}
	for _, th := range s.store.ListThreads(memberID, "") {
		allowed = append(allowed, th.WorktreePath)
	}
	for _, art := range s.memberArtifacts(memberID) {
		allowed = append(allowed, art.FilePath)
	}

	isPermitted := func(cand string) bool {
		for _, root := range allowed {
			if pathWithinRoot(cand, root) {
				return true
			}
		}
		return false
	}

	var candidates []string
	pathVariants := rawFilePathVariants(rawPath)
	if filepath.IsAbs(rawPath) {
		for _, variant := range pathVariants {
			candidates = append(candidates, filepath.Clean(variant))
		}
	} else if len(baseDirs) > 0 {
		for _, variant := range pathVariants {
			for _, dir := range baseDirs {
				candidates = append(candidates, filepath.Clean(filepath.Join(dir, variant)))
			}
		}
	} else {
		for _, variant := range pathVariants {
			candidates = append(candidates, filepath.Clean(variant))
		}
	}

	resolved := candidates[0]
	permitted := false
	for _, cand := range candidates {
		if !isPermitted(cand) {
			continue
		}
		if !permitted {
			resolved = cand
			permitted = true
		}
		if info, err := os.Stat(cand); err == nil && !info.IsDir() {
			resolved = cand
			break
		}
	}
	if !permitted {
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "path_outside_workspace"})
		return
	}
	info, err := os.Stat(resolved)
	if err != nil || info.IsDir() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "file_not_found"})
		return
	}
	if info.Size() > maxReadRawFileBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "file_too_large"})
		return
	}
	data, err := os.ReadFile(resolved)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	ext := strings.ToLower(filepath.Ext(resolved))
	ct := mime.TypeByExtension(ext)
	if ct == "" {
		ct = extraMimeByExt[ext]
	}
	if ct == "" {
		ct = http.DetectContentType(data)
	}
	w.Header().Set("Content-Type", ct)
	w.Header().Set("Cache-Control", "private, max-age=120")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleUploadProjectFile(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		ThreadID   string `json:"threadId"`
		Name       string `json:"name"`
		MimeType   string `json:"mimeType"`
		DataBase64 string `json:"dataBase64"`
	}
	if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, maxUploadBytes*2)).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_upload_payload"})
		return
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(body.DataBase64))
	if err != nil || len(raw) == 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_base64_data"})
		return
	}
	if len(raw) > maxUploadBytes {
		writeJSON(w, http.StatusRequestEntityTooLarge, map[string]any{"error": "upload_too_large"})
		return
	}

	uploadDir := filepath.Join(proj.WorkspacePath, ".morph-uploads")
	if err := os.MkdirAll(uploadDir, 0o700); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	_ = os.WriteFile(filepath.Join(uploadDir, ".gitignore"), []byte("*\n"), 0o600)

	safeName := sanitizeUploadFilename(body.Name)
	dstPath := filepath.Join(uploadDir, fmt.Sprintf("%d-%s", time.Now().UnixNano(), safeName))
	if err := os.WriteFile(dstPath, raw, 0o600); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}

	mt := strings.TrimSpace(body.MimeType)
	if mt == "" {
		mt = mime.TypeByExtension(strings.ToLower(filepath.Ext(safeName)))
	}
	if mt == "" {
		mt = http.DetectContentType(raw)
	}
	kind := uploadKind(safeName, mt)
	art, err := s.store.SaveArtifact(model.Artifact{
		ProjectID: proj.ID,
		ThreadID:  body.ThreadID,
		MemberID:  memberFromReq(r),
		Name:      safeName,
		Kind:      kind,
		MimeType:  mt,
		SizeBytes: int64(len(raw)),
		FilePath:  dstPath,
	})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	contentURL := "/v1/code/artifacts/" + art.ID + "/content"
	writeJSON(w, http.StatusCreated, map[string]any{
		"upload": map[string]any{
			"id":        art.ID,
			"path":      dstPath,
			"name":      safeName,
			"mimeType":  mt,
			"kind":      kind,
			"sizeBytes": len(raw),
			"url":       contentURL,
		},
		"artifact": art,
	})
}

// resolveProjectWorkDir is the folder a project request works in: the thread's worktree when it has one,
// else the project's workspace. Another member's project reads as missing.
func (s *Server) resolveProjectWorkDir(r *http.Request, projectID, threadID string) (string, bool) {
	proj, ok := s.memberProject(r, projectID)
	if !ok {
		return "", false
	}
	if th, ok := s.memberThread(r, threadID); ok && strings.TrimSpace(th.WorktreePath) != "" {
		return th.WorktreePath, true
	}
	return proj.WorkspacePath, true
}

func (s *Server) handleSearchProjectFiles(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	files, err := gitops.SearchFiles(r.Context(), workDir, r.URL.Query().Get("q"), 80)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"files": files, "workspace": workDir})
}

func (s *Server) handleGitStatus(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	status, err := gitops.Status(r.Context(), workDir)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"git": status})
}

func (s *Server) handleGitCreateWorktree(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Branch       string `json:"branch"`
		BaseBranch   string `json:"baseBranch"`
		CreateThread bool   `json:"createThread"`
		Model        string `json:"model"`
		// CopyEnv copies the repository's top-level .env files into the new worktree.
		CopyEnv bool `json:"copyEnv"`
		// RunSetup runs the project's scripts marked to run on a new worktree, or the repository's .morph/setup.sh.
		RunSetup bool `json:"runSetup"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Branch) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "branch_required"})
		return
	}
	baseBranch := strings.TrimSpace(body.BaseBranch)
	var wtPath, setupOutput string
	var err error
	if body.RunSetup {
		wtPath, setupOutput, err = gitops.CreateWorktreeWithOptions(r.Context(), proj.WorkspacePath, body.Branch, baseBranch, body.CopyEnv, worktreeSetupCommand(proj))
	} else {
		wtPath, err = gitops.CreateWorktree(r.Context(), proj.WorkspacePath, body.Branch, baseBranch)
		if err == nil && body.CopyEnv {
			_, err = gitops.CopyEnvFiles(proj.WorkspacePath, wtPath)
		}
	}
	// A worktree whose setup failed is kept, and the member sees the script's output and error.
	if err != nil && (wtPath == "" || !errors.Is(err, gitops.ErrSetupFailed)) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	if baseBranch == "" {
		baseBranch = gitops.DefaultBranch(r.Context(), proj.WorkspacePath)
	}
	resp := map[string]any{
		"ok":           true,
		"branch":       strings.TrimSpace(body.Branch),
		"worktreePath": wtPath,
		"baseBranch":   baseBranch,
		"setupOutput":  setupOutput,
	}
	if err != nil {
		resp["setupError"] = err.Error()
	}
	if body.CreateThread {
		m := strings.TrimSpace(body.Model)
		if m == "" {
			m = proj.DefaultModel
		}
		th, tErr := s.store.CreateThread(model.Thread{
			ProjectID:       proj.ID,
			MemberID:        memberFromReq(r),
			Title:           strings.TrimSpace(body.Branch),
			Model:           m,
			ExecutionTarget: proj.DefaultTarget,
			AccessMode:      model.AccessDefaultPermissions,
			ReasoningEffort: model.EffortMedium,
			Branch:          strings.TrimSpace(body.Branch),
			BaseBranch:      baseBranch,
			WorktreePath:    wtPath,
		})
		if tErr == nil {
			resp["thread"] = th
		}
	}
	writeJSON(w, http.StatusCreated, resp)
}

// worktreeSetupCommand joins the project's scripts marked to run on a new worktree, in order, stopping at the first
// that fails. It is empty when the project has none, which runs the repository's .morph/setup.sh instead.
func worktreeSetupCommand(proj model.Project) string {
	var commands []string
	for _, script := range proj.Scripts {
		if script.RunOnWorktree && strings.TrimSpace(script.Command) != "" {
			commands = append(commands, "("+script.Command+")")
		}
	}
	return strings.Join(commands, " && ")
}

func (s *Server) handleGitCheckout(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Branch string `json:"branch"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Branch) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "branch_required"})
		return
	}
	if err := gitops.Checkout(r.Context(), workDir, body.Branch); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitRevert(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Path string `json:"path"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Path) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path_required"})
		return
	}
	if err := gitops.RevertFile(r.Context(), workDir, body.Path); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitFileDiff(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	relPath := strings.TrimSpace(r.URL.Query().Get("path"))
	if relPath == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path_required"})
		return
	}
	staged := r.URL.Query().Get("staged") == "1" || strings.EqualFold(r.URL.Query().Get("staged"), "true")
	diff, err := gitops.FileDiff(r.Context(), workDir, relPath, staged)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"diff": diff})
}

func (s *Server) handleGitStage(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Path      string `json:"path"`
		All       bool   `json:"all"`
		HunkIndex *int   `json:"hunkIndex"`
		HunkProof string `json:"hunkProof"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	var err error
	if body.HunkIndex != nil && strings.TrimSpace(body.Path) != "" {
		err = gitops.ApplyHunk(r.Context(), workDir, body.Path, *body.HunkIndex, "stage", body.HunkProof)
	} else {
		err = gitops.StageFile(r.Context(), workDir, body.Path, body.All)
	}
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitUnstage(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Path      string `json:"path"`
		All       bool   `json:"all"`
		HunkIndex *int   `json:"hunkIndex"`
		HunkProof string `json:"hunkProof"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	var err error
	if body.HunkIndex != nil && strings.TrimSpace(body.Path) != "" {
		err = gitops.ApplyHunk(r.Context(), workDir, body.Path, *body.HunkIndex, "unstage", body.HunkProof)
	} else {
		err = gitops.UnstageFile(r.Context(), workDir, body.Path, body.All)
	}
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitDiscardHunk(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Path      string `json:"path"`
		HunkIndex int    `json:"hunkIndex"`
		HunkProof string `json:"hunkProof"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Path) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path_required"})
		return
	}
	if err := gitops.ApplyHunk(r.Context(), workDir, body.Path, body.HunkIndex, "discard", body.HunkProof); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitCommit(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolveProjectWorkDir(r, r.PathValue("id"), r.URL.Query().Get("threadId"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		Message string `json:"message"`
		// Amend rewrites the last commit; without a message it keeps the last commit's message.
		Amend bool `json:"amend"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || (strings.TrimSpace(body.Message) == "" && !body.Amend) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "message_required"})
		return
	}
	sha, err := gitops.CommitWithOptions(r.Context(), workDir, body.Message, body.Amend)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "commit": sha, "git": status})
}

// requestInteractiveQuestion pauses a live CLI elicitation/user-input request, publishes an inline
// Ask/Answer card over SSE, and blocks until the member submits via `POST /v1/code/questions/{id}/answer`.
func (s *Server) requestInteractiveQuestion(ctx context.Context, req harness.UserQuestionRequest) (model.QuestionResponse, error) {
	now := time.Now().UTC().Format(time.RFC3339)
	id := fmt.Sprintf("q-%d-%d", time.Now().UnixNano(), s.seq.Add(1))
	title := strings.TrimSpace(req.Title)
	if title == "" {
		title = i18n.T(ctx, "확인이 필요합니다", "Confirmation Required")
	}
	q := model.UserQuestion{
		ID:        id,
		ThreadID:  req.ThreadID,
		ProjectID: req.ProjectID,
		MemberID:  req.MemberID,
		Title:     title,
		Message:   strings.TrimSpace(req.Message),
		Questions: req.Questions,
		Status:    "pending",
		CreatedAt: now,
	}

	ch := make(chan model.QuestionResponse, 1)
	s.qMu.Lock()
	s.pendingQ[id] = ch
	s.pendingQuestions[id] = q
	s.qMu.Unlock()
	s.store.NotifyMemberChanged(req.MemberID)
	defer func() {
		s.qMu.Lock()
		_, stillPending := s.pendingQuestions[id]
		delete(s.pendingQ, id)
		delete(s.pendingQuestions, id)
		s.qMu.Unlock()
		if stillPending {
			s.store.NotifyMemberChanged(req.MemberID)
		}
	}()

	blkKind := model.BlockQuestion
	if hasSecretQuestion(q.Questions) {
		blkKind = model.TurnBlockSecretRequest
	}
	blk := model.TurnBlock{
		ID:         "blk-q-" + id,
		Kind:       blkKind,
		Title:      q.Title,
		Content:    q.Message,
		Status:     "pending",
		QuestionID: id,
		Questions:  q.Questions,
	}
	s.publish(model.StreamEvent{
		Type:      "question_required",
		ThreadID:  req.ThreadID,
		Block:     &blk,
		Question:  &q,
		Timestamp: now,
	})

	select {
	case resp := <-ch:
		return resp, nil
	case <-ctx.Done():
		return model.QuestionResponse{Action: "decline"}, errors.New("question cancelled")
	}
}

// WarmUp pre-warms local Codex and Antigravity CLI workers on daemon startup when installed.
func (s *Server) WarmUp(ctx context.Context) {
	avail := harness.DetectNativeCLIAvailability()
	if codexAd, ok := s.orch.NativeCLIAdapters[model.ProviderCodex].(*harness.CodexAppServerAdapter); ok {
		if avail[string(model.ProviderCodex)] {
			go codexAd.WarmUp("local", s.opts.DataRoot)
		}
	}
	if agyAd, ok := s.orch.NativeCLIAdapters[model.ProviderAgy].(*harness.AgyACPAdapter); ok {
		if avail[string(model.ProviderAgy)] {
			go agyAd.WarmUp(ctx, s.opts.DataRoot)
		}
	}
}

func (s *Server) warmupMembers(limit int) []string {
	seen := make(map[string]bool)
	var out []string
	add := func(m string) {
		m = strings.ToLower(strings.TrimSpace(m))
		if m == "" || seen[m] || (limit > 0 && len(out) >= limit) {
			return
		}
		seen[m] = true
		out = append(out, m)
	}
	if raw := strings.TrimSpace(os.Getenv("MORPHCODE_WARMUP_MEMBERS")); raw != "" {
		for _, part := range strings.Split(raw, ",") {
			add(part)
		}
	}
	for _, th := range s.store.ListThreads("", "") {
		add(th.MemberID)
		if limit > 0 && len(out) >= limit {
			break
		}
	}
	for _, proj := range s.store.ListProjects("") {
		add(proj.MemberID)
		if limit > 0 && len(out) >= limit {
			break
		}
	}
	return out
}
