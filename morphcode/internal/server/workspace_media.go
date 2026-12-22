package server

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"mime"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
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

var markdownImageRe = regexp.MustCompile(`!\[([^\]]*)\]\((<[^>]+>|[^)\s]+)(?:\s+(?:"[^"]*"|'[^']*'))?\)`)
var markdownLinkRe = regexp.MustCompile(`\[([^\]]*)\]\((<[^>]+>|[^)\s]+)(?:\s+(?:"[^"]*"|'[^']*'))?\)`)
var htmlImgTagRe = regexp.MustCompile(`(?i)<img\b[^>]*>`)
var htmlImgSrcRe = regexp.MustCompile(`(?i)\bsrc\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))`)
var htmlImgAltRe = regexp.MustCompile(`(?i)\balt\s*=\s*(?:"([^"]*)"|'([^']*)')`)

func isMarkdownASCIIPunctuation(b byte) bool {
	return (b >= '!' && b <= '/') || (b >= ':' && b <= '@') || (b >= '[' && b <= '`') || (b >= '{' && b <= '~')
}

func markdownFencePrefix(line string) (byte, int) {
	trimmed := strings.TrimLeft(line, " \t")
	if len(trimmed) < 3 {
		return 0, 0
	}
	ch := trimmed[0]
	if ch != '`' && ch != '~' {
		return 0, 0
	}
	n := 0
	for n < len(trimmed) && trimmed[n] == ch {
		n++
	}
	if n < 3 {
		return 0, 0
	}
	return ch, n
}

func stripInlineCodeSpansAndEscapes(chunk string) string {
	if !strings.ContainsAny(chunk, "`\\") {
		return chunk
	}
	var out strings.Builder
	out.Grow(len(chunk))
	unmatched := map[int]bool{}
	for i := 0; i < len(chunk); {
		b := chunk[i]
		if b == '\\' && i+1 < len(chunk) && isMarkdownASCIIPunctuation(chunk[i+1]) {
			out.WriteString("  ")
			i += 2
			continue
		}
		if b == '`' {
			run := 0
			for i+run < len(chunk) && chunk[i+run] == '`' {
				run++
			}
			closeEnd := -1
			if !unmatched[run] {
				for j := i + run; j < len(chunk); {
					if chunk[j] == '`' {
						crun := 0
						for j+crun < len(chunk) && chunk[j+crun] == '`' {
							crun++
						}
						if crun == run {
							closeEnd = j + crun
							break
						}
						j += crun
						continue
					}
					j++
				}
			}
			if closeEnd > 0 {
				out.WriteByte(' ')
				i = closeEnd
			} else {
				unmatched[run] = true
				out.WriteString(chunk[i : i+run])
				i += run
			}
			continue
		}
		out.WriteByte(b)
		i++
	}
	return out.String()
}

// stripMarkdownCodeForMediaScan removes fenced code blocks, balanced inline code spans, and
// backslash-escaped punctuation so code examples like “ `<img src="...">` “ are not scanned
// as rendered Markdown images or links.
func stripMarkdownCodeForMediaScan(markdown string) string {
	if !strings.ContainsAny(markdown, "`~\\") {
		return markdown
	}
	normalized := strings.ReplaceAll(markdown, "\r\n", "\n")
	lines := strings.Split(normalized, "\n")
	var out strings.Builder
	out.Grow(len(normalized))
	var para []string
	flushPara := func() {
		if len(para) == 0 {
			return
		}
		out.WriteString(stripInlineCodeSpansAndEscapes(strings.Join(para, "\n")))
		out.WriteByte('\n')
		para = para[:0]
	}

	var inFence byte
	fenceLen := 0
	for _, line := range lines {
		if inFence != 0 {
			ch, n := markdownFencePrefix(line)
			if ch == inFence && n >= fenceLen {
				inFence = 0
				fenceLen = 0
			}
			continue
		}
		if ch, n := markdownFencePrefix(line); ch != 0 {
			flushPara()
			inFence = ch
			fenceLen = n
			continue
		}
		if strings.TrimSpace(line) == "" {
			flushPara()
			out.WriteByte('\n')
			continue
		}
		para = append(para, line)
	}
	flushPara()
	return out.String()
}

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

// gitDirtyFiles returns modified, added, and untracked files under workDir when workDir is inside
// a Git repository/worktree. Returning isGitRepo=true with an empty slice means the checkout is
// clean (e.g., right after `git worktree add`), so tracked repository images with fresh checkout
// mtimes are not mistakenly attached as turn outputs.
func gitDirtyFiles(workDir string) ([]string, bool) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return nil, false
	}
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	topCmd := exec.CommandContext(ctx, gitBin, "-C", workDir, "rev-parse", "--show-toplevel")
	topOut, err := topCmd.Output()
	if err != nil {
		return nil, false
	}
	topLevel := filepath.Clean(strings.TrimSpace(string(topOut)))
	if topLevel == "" {
		return nil, false
	}

	statusCmd := exec.CommandContext(ctx, gitBin, "-C", workDir, "status", "--porcelain", "-z", "--untracked-files=all")
	statusOut, err := statusCmd.Output()
	if err != nil {
		return nil, false
	}

	workEval, err := filepath.EvalSymlinks(workDir)
	if err != nil {
		workEval = filepath.Clean(workDir)
	}
	topEval, err := filepath.EvalSymlinks(topLevel)
	if err != nil {
		topEval = topLevel
	}

	entries := bytes.Split(statusOut, []byte{0})
	var files []string
	for i := 0; i < len(entries); i++ {
		entry := string(entries[i])
		if len(entry) < 4 || entry[2] != ' ' {
			continue
		}
		x, y := entry[0], entry[1]
		relPath := entry[3:]
		if x == 'R' || x == 'C' || y == 'R' || y == 'C' {
			// In `-z` porcelain mode, renames and copies emit an extra NUL-terminated source path.
			i++
		}
		if x == 'D' || y == 'D' || x == '!' {
			continue
		}
		abs := filepath.Clean(filepath.Join(topEval, filepath.FromSlash(relPath)))
		if rel, relErr := filepath.Rel(workEval, abs); relErr != nil || rel == ".." || strings.HasPrefix(rel, ".."+string(filepath.Separator)) {
			continue
		}
		files = append(files, abs)
	}
	return files, true
}

func hasSkippedSegment(workDir, absPath string, skip map[string]bool) bool {
	rel, err := filepath.Rel(workDir, absPath)
	if err != nil {
		return false
	}
	for _, seg := range strings.Split(filepath.ToSlash(rel), "/") {
		if skip[seg] {
			return true
		}
	}
	return false
}

func canonicalMediaPath(p string) string {
	clean := filepath.Clean(p)
	if resolved, err := filepath.EvalSymlinks(clean); err == nil {
		return filepath.Clean(resolved)
	}
	return clean
}

func extForImageMime(mimeType string) string {
	low := strings.ToLower(strings.TrimSpace(mimeType))
	if semi := strings.IndexByte(low, ';'); semi >= 0 {
		low = strings.TrimSpace(low[:semi])
	}
	switch low {
	case "image/jpeg", "image/jpg":
		return ".jpg"
	case "image/webp":
		return ".webp"
	case "image/gif":
		return ".gif"
	case "image/svg+xml":
		return ".svg"
	default:
		return ".png"
	}
}

func resolveMarkdownFilePath(rawSrc, workDir string) (string, bool) {
	src := strings.TrimSpace(rawSrc)
	if strings.HasPrefix(src, "<") && strings.HasSuffix(src, ">") && len(src) >= 2 {
		src = strings.TrimSpace(src[1 : len(src)-1])
	}
	low := strings.ToLower(src)
	if src == "" ||
		strings.HasPrefix(low, "http://") ||
		strings.HasPrefix(low, "https://") ||
		strings.HasPrefix(low, "mailto:") ||
		strings.HasPrefix(low, "morph://") ||
		strings.HasPrefix(low, "data:") ||
		strings.HasPrefix(src, "/v1/code/") {
		return "", false
	}
	p := decodeRawFilePath(src)
	if !strings.HasPrefix(low, "file://") {
		if idx := strings.IndexAny(p, "?#"); idx >= 0 {
			p = p[:idx]
		}
	}
	if strings.TrimSpace(p) == "" {
		return "", false
	}
	if !filepath.IsAbs(p) && workDir != "" {
		p = filepath.Join(workDir, p)
	}
	p = filepath.Clean(p)
	if _, err := os.Stat(p); err == nil {
		return p, true
	}
	if unescaped, err := url.PathUnescape(p); err == nil && unescaped != p {
		unescaped = filepath.Clean(unescaped)
		if _, err := os.Stat(unescaped); err == nil {
			return unescaped, true
		}
	}
	return p, true
}

func resolveMarkdownMediaPath(rawSrc, workDir string) (string, bool) {
	src := strings.TrimSpace(rawSrc)
	if strings.HasPrefix(src, "<") && strings.HasSuffix(src, ">") && len(src) >= 2 {
		src = strings.TrimSpace(src[1 : len(src)-1])
	}
	low := strings.ToLower(src)
	if src == "" || strings.HasPrefix(low, "http://") || strings.HasPrefix(low, "https://") || strings.HasPrefix(low, "data:") || strings.HasPrefix(src, "/v1/code/") {
		return "", false
	}
	p := decodeRawFilePath(src)
	if !strings.HasPrefix(low, "file://") {
		if idx := strings.IndexAny(p, "?#"); idx >= 0 {
			p = p[:idx]
		}
	}
	if !filepath.IsAbs(p) && workDir != "" {
		p = filepath.Join(workDir, p)
	}
	p = filepath.Clean(p)
	if _, ok := isImageExt(p); ok {
		if _, err := os.Stat(p); err == nil {
			return p, true
		}
	}
	if unescaped, err := url.PathUnescape(p); err == nil && unescaped != p {
		unescaped = filepath.Clean(unescaped)
		if _, ok := isImageExt(unescaped); ok {
			return unescaped, true
		}
	}
	if _, ok := isImageExt(p); ok {
		return p, true
	}
	return "", false
}

// persistInlineImageBlocks materializes base64 data-URL image blocks emitted during a turn (e.g. MCP tool
// results or ACP image chunks) as durable artifact files so persisted thread history stays compact and
// loads reliably across macOS/iOS reloads.
func (s *Server) persistInlineImageBlocks(projectID, threadID, memberID, workDir string, steps []model.TurnBlock) []model.TurnBlock {
	if len(steps) == 0 || s == nil || s.store == nil {
		return steps
	}
	out := make([]model.TurnBlock, len(steps))
	copy(out, steps)
	var baseDir string
	for i := range out {
		b := &out[i]
		if b.Kind != model.BlockImage && b.ArtifactKind != "image" {
			continue
		}
		trimmed := strings.TrimSpace(b.ImageURL)
		if !strings.HasPrefix(strings.ToLower(trimmed), "data:image/") {
			continue
		}
		comma := strings.IndexByte(trimmed, ',')
		if comma < 0 {
			continue
		}
		header := strings.ToLower(trimmed[len("data:"):comma])
		if !strings.Contains(header, ";base64") {
			continue
		}
		mt := strings.TrimSpace(strings.Split(header, ";")[0])
		if mt == "" {
			mt = b.MimeType
		}
		if mt == "" {
			mt = "image/png"
		}
		raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(trimmed[comma+1:]))
		if err != nil || len(raw) == 0 || len(raw) > maxUploadBytes {
			continue
		}
		if baseDir == "" {
			switch {
			case strings.TrimSpace(s.opts.DataRoot) != "":
				baseDir = filepath.Join(s.opts.DataRoot, "turn-images", sanitizeUploadFilename(threadID))
			case strings.TrimSpace(workDir) != "":
				baseDir = filepath.Join(workDir, ".morph-uploads")
			default:
				baseDir = filepath.Join(os.TempDir(), "morph-turn-images", sanitizeUploadFilename(threadID))
			}
			if err := os.MkdirAll(baseDir, 0o700); err != nil {
				continue
			}
		}
		ext := extForImageMime(mt)
		name := strings.TrimSpace(b.Title)
		if name == "" {
			name = "image" + ext
		}
		safeBase := sanitizeUploadFilename(name)
		if filepath.Ext(safeBase) == "" {
			safeBase += ext
		}
		dstPath := filepath.Join(baseDir, fmt.Sprintf("%d-%d-%s", time.Now().UnixNano(), i, safeBase))
		if err := os.WriteFile(dstPath, raw, 0o600); err != nil {
			continue
		}
		art, err := s.store.SaveArtifact(model.Artifact{
			ProjectID: projectID,
			ThreadID:  threadID,
			MemberID:  memberID,
			Name:      name,
			Kind:      "image",
			MimeType:  mt,
			SizeBytes: int64(len(raw)),
			FilePath:  dstPath,
		})
		if err != nil {
			continue
		}
		art = s.enrichImageArtifact(art, dstPath, mt, raw, "")
		b.ArtifactID = art.ID
		b.ArtifactKind = "image"
		b.MimeType = mt
		b.FilePath = dstPath
		b.ImageURL = artifactContentURL(art)
		b.ImageWidth = art.ImageWidth
		b.ImageHeight = art.ImageHeight
	}
	return out
}

func artifactContentURL(art model.Artifact) string {
	base := "/v1/code/artifacts/" + art.ID + "/content"
	if strings.TrimSpace(art.ContentHash) != "" {
		return base + "?v=" + url.QueryEscape(art.ContentHash)
	}
	return base
}

func (s *Server) enrichImageArtifact(art model.Artifact, existingFilePath, mimeType string, raw []byte, sourceURL string) model.Artifact {
	snap := snapshotArtifactImage(s.opts.DataRoot, art.ID, existingFilePath, mimeType, raw)
	art.SnapshotPath = snap.SnapshotPath
	art.ThumbPath = snap.ThumbPath
	art.ThumbMimeType = snap.ThumbMimeType
	art.ContentHash = snap.ContentHash
	art.ImageWidth = snap.ImageWidth
	art.ImageHeight = snap.ImageHeight
	if sourceURL != "" {
		art.SourceURL = sourceURL
	}
	art.ContentURL = artifactContentURL(art)
	if updated, err := s.store.SaveArtifact(art); err == nil {
		return updated
	}
	return art
}

// collectTurnImages discovers images referenced in Markdown (`![alt](path)`), HTML `<img src>`, image file links,
// and image files the turn wrote inside workDir, registers them as Artifacts, and returns inline blocks.
//
// Several sessions can share one checkout, so a changed image newer than the turn's start is not enough: the turn
// must also name the file in a step that can write (an edit, a command, a tool call) or in its answer. Reading,
// searching or browsing a file is no sign of having written it. A side chat (zero since) writes nothing, so its
// workspace is not scanned at all.
func (s *Server) collectTurnImages(projectID, threadID, memberID, workDir, markdown string, since time.Time, steps []model.TurnBlock) []model.TurnBlock {
	seen := make(map[string]bool)
	for _, b := range steps {
		if (b.Kind == model.BlockImage || b.ArtifactKind == "image") && strings.TrimSpace(b.FilePath) != "" {
			seen[canonicalMediaPath(b.FilePath)] = true
		}
	}
	type candidate struct {
		path      string
		alt       string
		sourceURL string
		rawBytes  []byte
	}
	var candidates []candidate
	addCandidate := func(path, alt string) {
		key := canonicalMediaPath(path)
		if !seen[key] {
			seen[key] = true
			candidates = append(candidates, candidate{path: path, alt: alt})
		}
	}
	addGitHubCandidate := func(rawSrc, alt string) {
		if workDir == "" {
			return
		}
		trimmed := strings.TrimSpace(rawSrc)
		if strings.HasPrefix(trimmed, "<") && strings.HasSuffix(trimmed, ">") && len(trimmed) >= 2 {
			trimmed = strings.TrimSpace(trimmed[1 : len(trimmed)-1])
		}
		res, ok := resolveGitHubFileInDirs(trimmed, []string{workDir}, maxUploadBytes)
		if !ok {
			return
		}
		if _, isImg := isImageExt(res.RelPath); !isImg {
			return
		}
		key := "gh:" + trimmed
		if res.OnDiskPath != "" {
			key = canonicalMediaPath(res.OnDiskPath)
		}
		if seen[key] {
			return
		}
		seen[key] = true
		p := res.OnDiskPath
		if p == "" {
			p = res.RelPath
		}
		candidates = append(candidates, candidate{
			path:      p,
			alt:       alt,
			sourceURL: trimmed,
			rawBytes:  res.Data,
		})
	}

	// 1. Markdown inline image paths (local absolute, file://, <...>, workspace-relative, or matching repo GitHub blob/raw URLs) and HTML <img> tags.
	proseMarkdown := stripMarkdownCodeForMediaScan(markdown)
	for _, m := range markdownImageRe.FindAllStringSubmatch(proseMarkdown, 12) {
		alt := strings.TrimSpace(m[1])
		if p, ok := resolveMarkdownMediaPath(m[2], workDir); ok {
			addCandidate(p, alt)
		} else {
			addGitHubCandidate(m[2], alt)
		}
	}
	for _, tag := range htmlImgTagRe.FindAllString(proseMarkdown, 12) {
		sm := htmlImgSrcRe.FindStringSubmatch(tag)
		if len(sm) < 4 {
			continue
		}
		rawSrc := sm[1]
		if rawSrc == "" {
			rawSrc = sm[2]
		}
		if rawSrc == "" {
			rawSrc = sm[3]
		}
		alt := ""
		if am := htmlImgAltRe.FindStringSubmatch(tag); len(am) >= 3 {
			alt = strings.TrimSpace(am[1])
			if alt == "" {
				alt = strings.TrimSpace(am[2])
			}
		}
		if p, ok := resolveMarkdownMediaPath(rawSrc, workDir); ok {
			addCandidate(p, alt)
		} else {
			addGitHubCandidate(rawSrc, alt)
		}
	}

	writeEvidence := turnWriteEvidence(steps, markdown)
	stepOnlyEvidence := turnWriteEvidence(steps, "")

	// 1.5. Plain Markdown links to image files (e.g. `[image.png](file:///.../brain/.../image.png)` from engines
	// that emit clickable file links instead of `![...]`). Links outside workDir are accepted only when the file
	// was written during this turn or referenced by a non-read tool step, and never for side chats (`since` == 0).
	for _, loc := range markdownLinkRe.FindAllStringSubmatchIndex(proseMarkdown, 16) {
		if len(loc) < 6 {
			continue
		}
		if loc[0] > 0 && proseMarkdown[loc[0]-1] == '!' {
			continue
		}
		label := strings.TrimSpace(proseMarkdown[loc[2]:loc[3]])
		rawSrc := proseMarkdown[loc[4]:loc[5]]
		p, ok := resolveMarkdownMediaPath(rawSrc, workDir)
		if !ok {
			continue
		}
		info, statErr := os.Stat(p)
		if statErr != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxUploadBytes {
			continue
		}
		inWorkDir := workDir != "" && pathWithinRoot(p, workDir)
		if !inWorkDir {
			if since.IsZero() {
				continue
			}
			fresh := !info.ModTime().Before(since.Add(-1 * time.Second))
			if !fresh && !mentionsFileName(stepOnlyEvidence, filepath.Base(p)) {
				continue
			}
		}
		addCandidate(p, label)
	}

	// 2. Image files this turn created or modified inside workDir.
	if workDir != "" && !since.IsZero() {
		wroteIt := func(path string) bool { return mentionsFileName(writeEvidence, filepath.Base(path)) }
		skip := map[string]bool{
			".git": true, "node_modules": true, ".build": true, ".derived": true,
			".worktrees": true, ".morph-uploads": true, ".venv": true, "dist": true,
			"DerivedData": true, ".next": true, "target": true,
		}
		if dirtyFiles, isGitRepo := gitDirtyFiles(workDir); isGitRepo {
			workEval, err := filepath.EvalSymlinks(workDir)
			if err != nil {
				workEval = filepath.Clean(workDir)
			}
			for _, clean := range dirtyFiles {
				if len(candidates) >= 8 {
					break
				}
				if hasSkippedSegment(workEval, clean, skip) {
					continue
				}
				if _, ok := isImageExt(clean); !ok {
					continue
				}
				info, statErr := os.Stat(clean)
				if statErr != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxUploadBytes {
					continue
				}
				key := canonicalMediaPath(clean)
				if !info.ModTime().Before(since.Add(-1*time.Second)) && !seen[key] && wroteIt(clean) {
					seen[key] = true
					candidates = append(candidates, candidate{path: clean, alt: filepath.Base(clean)})
				}
			}
		} else {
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
				if !info.ModTime().Before(since.Add(-1*time.Second)) && wroteIt(path) {
					clean := filepath.Clean(path)
					key := canonicalMediaPath(clean)
					if !seen[key] {
						seen[key] = true
						candidates = append(candidates, candidate{path: clean, alt: d.Name()})
					}
				}
				return nil
			})
		}
	}

	var blocks []model.TurnBlock
	for _, c := range candidates {
		var raw []byte
		var sizeBytes int64
		if len(c.rawBytes) > 0 {
			raw = c.rawBytes
			sizeBytes = int64(len(raw))
		} else {
			info, err := os.Stat(c.path)
			if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxUploadBytes {
				continue
			}
			sizeBytes = info.Size()
			var readErr error
			raw, readErr = os.ReadFile(c.path)
			if readErr != nil || len(raw) == 0 {
				continue
			}
		}
		mimeType, _ := isImageExt(c.path)
		if mimeType == "" {
			mimeType = http.DetectContentType(raw)
		}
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
			SizeBytes: sizeBytes,
			FilePath:  c.path,
			SourceURL: c.sourceURL,
		})
		if err != nil {
			continue
		}
		existingPath := c.path
		if len(c.rawBytes) > 0 {
			// Bytes came from git show rather than a guaranteed on-disk checkout file; always persist snapshot in DataRoot.
			existingPath = ""
		}
		art = s.enrichImageArtifact(art, existingPath, mimeType, raw, c.sourceURL)
		contentURL := artifactContentURL(art)
		blocks = append(blocks, model.TurnBlock{
			ID:           "blk-img-" + art.ID,
			Kind:         model.BlockArtifact,
			Title:        name,
			ArtifactID:   art.ID,
			ArtifactKind: "image",
			MimeType:     mimeType,
			FilePath:     c.path,
			ImageURL:     contentURL,
			SourceURL:    c.sourceURL,
			ImageWidth:   art.ImageWidth,
			ImageHeight:  art.ImageHeight,
			Status:       "ok",
		})
	}
	return blocks
}

func isValidSinglePathSegment(seg string) bool {
	if seg == "" || seg == "." || seg == ".." {
		return false
	}
	return !strings.ContainsAny(seg, `/\`)
}

func (s *Server) memberAgySessionIDs(memberID string) map[string]bool {
	sessions := make(map[string]bool)
	if s == nil || s.store == nil {
		return sessions
	}
	for _, th := range s.listMemberThreads(memberID, "") {
		if id := strings.TrimSpace(th.ProviderSessions[string(model.ProviderAgy)]); isValidSinglePathSegment(id) {
			sessions[id] = true
		}
	}
	return sessions
}

// memberAgyBrainDirs returns the Antigravity artifact directories (`<profile>/antigravity-acp/brain/<session>`)
// belonging to threads owned by memberID. Other members' sessions and sensitive daemon files outside `brain/`
// remain excluded.
func (s *Server) memberAgyBrainDirs(memberID string) []string {
	sessions := s.memberAgySessionIDs(memberID)
	if len(sessions) == 0 {
		return nil
	}
	var profileRoots []string
	seenRoots := make(map[string]bool)
	addProfileRoot := func(dir string) {
		clean := filepath.Clean(strings.TrimSpace(dir))
		if clean == "" || clean == "." || seenRoots[clean] {
			return
		}
		seenRoots[clean] = true
		profileRoots = append(profileRoots, clean)
	}
	if dataRoot := strings.TrimSpace(s.opts.DataRoot); dataRoot != "" {
		if matches, err := filepath.Glob(filepath.Join(dataRoot, "profiles", "*", "*")); err == nil {
			for _, m := range matches {
				addProfileRoot(m)
			}
		}
	}
	if home, err := os.UserHomeDir(); err == nil && home != "" {
		addProfileRoot(home)
	}
	var dirs []string
	seenDirs := make(map[string]bool)
	for _, root := range profileRoots {
		brainBase := filepath.Join(root, harness.AgyAppDataDir, "brain")
		if info, err := os.Stat(brainBase); err != nil || !info.IsDir() {
			continue
		}
		for sessID := range sessions {
			dir := filepath.Join(brainBase, sessID)
			if seenDirs[dir] {
				continue
			}
			if info, err := os.Stat(dir); err == nil && info.IsDir() {
				seenDirs[dir] = true
				dirs = append(dirs, dir)
				if realDir, err := filepath.EvalSymlinks(dir); err == nil && realDir != dir && !seenDirs[realDir] {
					seenDirs[realDir] = true
					dirs = append(dirs, realDir)
				}
			}
		}
	}
	return dirs
}

func isSensitiveOutsideArtifactPath(cand, dataRoot, memberRoot string, allowedAgySessions map[string]bool) bool {
	realPath, err := filepath.EvalSymlinks(cand)
	if err != nil {
		return true
	}
	realPath = filepath.Clean(realPath)
	slashPath := filepath.ToSlash(realPath)
	lowSlash := strings.ToLower(slashPath)
	for _, prefix := range []string{"/etc/", "/private/etc/", "/proc/", "/sys/"} {
		if strings.HasPrefix(lowSlash, prefix) {
			return true
		}
	}
	for _, seg := range strings.Split(lowSlash, "/") {
		switch seg {
		case ".ssh", ".gnupg", ".aws":
			return true
		}
	}
	base := strings.ToLower(filepath.Base(realPath))
	if base == ".env" || strings.HasPrefix(base, ".env.") {
		return true
	}
	switch base {
	case "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
		"accounts.json", "cloud-upstream.json", "mac-relay.json", "credentials.json",
		"google_accounts.json", ".netrc", ".npmrc", ".pypirc":
		return true
	}
	switch strings.ToLower(filepath.Ext(base)) {
	case ".pem", ".p12", ".pfx", ".jks":
		return true
	}

	if strings.TrimSpace(dataRoot) != "" {
		realDataRoot, err := filepath.EvalSymlinks(filepath.Clean(dataRoot))
		if err != nil {
			realDataRoot = filepath.Clean(dataRoot)
		}
		if lexicallyWithin(realPath, realDataRoot) {
			if strings.TrimSpace(memberRoot) != "" {
				realMemberRoot, err := filepath.EvalSymlinks(filepath.Clean(memberRoot))
				if err != nil {
					realMemberRoot = filepath.Clean(memberRoot)
				}
				if lexicallyWithin(realPath, realMemberRoot) {
					return false
				}
			}
			rel, err := filepath.Rel(realDataRoot, realPath)
			if err != nil {
				return true
			}
			parts := strings.Split(filepath.ToSlash(rel), "/")
			// Allow only profiles/<kind>/<profileID>/antigravity-acp/brain/<sessionID>/... owned by this member.
			if len(parts) >= 7 &&
				parts[0] == "profiles" &&
				isValidSinglePathSegment(parts[1]) &&
				isValidSinglePathSegment(parts[2]) &&
				parts[3] == harness.AgyAppDataDir &&
				parts[4] == "brain" &&
				isValidSinglePathSegment(parts[5]) &&
				allowedAgySessions[parts[5]] {
				return false
			}
			return true
		}
	}
	return false
}

// collectTurnLinkedFiles registers non-image files linked from outside workDir (such as PDFs or HTML reports
// written to an Antigravity brain folder or temp directory during this turn) as Artifacts so mobile and remote
// clients can open them over `/v1/code/files/raw` and `/v1/code/artifacts/{id}/content`.
func (s *Server) collectTurnLinkedFiles(projectID, threadID, memberID, workDir, markdown string, since time.Time, steps []model.TurnBlock) {
	if s == nil || s.store == nil || since.IsZero() || strings.TrimSpace(markdown) == "" {
		return
	}
	seen := make(map[string]bool)
	for _, existing := range s.store.ListArtifacts(projectID, threadID) {
		if strings.TrimSpace(existing.FilePath) != "" {
			seen[canonicalMediaPath(existing.FilePath)] = true
		}
	}
	stepOnlyEvidence := turnWriteEvidence(steps, "")
	allowedAgySessions := s.memberAgySessionIDs(memberID)
	memberRoot := ""
	if strings.TrimSpace(s.opts.DataRoot) != "" && strings.TrimSpace(memberID) != "" {
		memberRoot = s.memberRoot(memberID)
	}

	proseMarkdown := stripMarkdownCodeForMediaScan(markdown)
	for _, loc := range markdownLinkRe.FindAllStringSubmatchIndex(proseMarkdown, 24) {
		if len(loc) < 6 {
			continue
		}
		if loc[0] > 0 && proseMarkdown[loc[0]-1] == '!' {
			continue
		}
		label := strings.TrimSpace(proseMarkdown[loc[2]:loc[3]])
		rawSrc := proseMarkdown[loc[4]:loc[5]]
		p, ok := resolveMarkdownFilePath(rawSrc, workDir)
		if !ok {
			continue
		}
		if _, isImg := isImageExt(p); isImg {
			continue
		}
		if workDir != "" && pathWithinRoot(p, workDir) {
			continue
		}
		info, statErr := os.Stat(p)
		if statErr != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxReadRawFileBytes {
			continue
		}
		fresh := !info.ModTime().Before(since.Add(-1 * time.Second))
		if !fresh && !mentionsFileName(stepOnlyEvidence, filepath.Base(p)) {
			continue
		}
		if isSensitiveOutsideArtifactPath(p, s.opts.DataRoot, memberRoot, allowedAgySessions) {
			continue
		}
		key := canonicalMediaPath(p)
		if seen[key] {
			continue
		}
		seen[key] = true

		base := filepath.Base(p)
		name := label
		if name == "" {
			name = base
		}
		ext := strings.ToLower(filepath.Ext(base))
		mt := mime.TypeByExtension(ext)
		if mt == "" {
			mt = extraMimeByExt[ext]
		}
		if mt == "" {
			mt = "application/octet-stream"
		}
		kind := uploadKind(base, mt)
		_, _ = s.store.SaveArtifact(model.Artifact{
			ProjectID: projectID,
			ThreadID:  threadID,
			MemberID:  memberID,
			Name:      name,
			Kind:      kind,
			MimeType:  mt,
			SizeBytes: info.Size(),
			FilePath:  p,
		})
	}
}

// turnWriteEvidence is the text of the turn's steps that could have written a file, and its answer. A read, a
// search or a web step only looks at files, so what it names is left out.
func turnWriteEvidence(steps []model.TurnBlock, answer string) []string {
	evidence := []string{answer}
	for _, b := range steps {
		switch b.Kind {
		case model.BlockToolCall, model.BlockTerminal, model.BlockDiff:
		default:
			continue
		}
		switch b.ToolKind {
		case model.ToolKindRead, model.ToolKindSearch, model.ToolKindWeb:
			continue
		}
		evidence = append(evidence, b.Command, b.FilePath, b.Title, b.Diff)
		if b.Kind == model.BlockToolCall && b.ToolKind != model.ToolKindExecute && b.Content != "" {
			evidence = append(evidence, b.Content)
		}
	}
	return evidence
}

// mentionsFileName reports whether any text names the file: its base name standing on its own, not as part of a
// longer name.
func mentionsFileName(texts []string, base string) bool {
	if base == "" {
		return false
	}
	for _, text := range texts {
		for from := 0; ; {
			i := strings.Index(text[from:], base)
			if i < 0 {
				break
			}
			start, end := from+i, from+i+len(base)
			if (start == 0 || !isFileNameByte(text[start-1])) && endsFileName(text, end) {
				return true
			}
			from = start + 1
		}
	}
	return false
}

// endsFileName reports whether a file name that stops at end stands on its own there. A period that closes a
// sentence ("wrote chart.png.") ends it; one that starts a longer name ("chart.png.bak") does not.
func endsFileName(text string, end int) bool {
	if end == len(text) || !isFileNameByte(text[end]) {
		return true
	}
	return text[end] == '.' && (end+1 == len(text) || !isFileNameByte(text[end+1]))
}

// isFileNameByte reports whether c can continue an ASCII file name. Other bytes, such as the Korean particle in
// "chart.png를", end it.
func isFileNameByte(c byte) bool {
	return c == '.' || c == '-' || c == '_' || c == '+' ||
		(c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

func (s *Server) buildAvailableModels(ctx context.Context, memberID string) []model.ModelOption {
	return s.buildAvailableModelsWith(ctx, memberID, nil, nil)
}

func (s *Server) buildAvailableModelsWith(ctx context.Context, memberID string, _ []model.AccountPublicView, harnessSettings *model.HarnessConfig) []model.ModelOption {
	cliAvail := harness.DetectNativeCLIAvailability()
	keyAvail := map[string]bool{}
	if s.providers != nil {
		keyAvail = s.providers.BuiltinKeyStatus()
	}
	healthy := map[model.Provider]bool{
		model.ProviderAgy:      cliAvail[string(model.ProviderAgy)] || (s.orch != nil && s.orch.NativeCLIAvailable(model.ProviderAgy)),
		model.ProviderClaude:   cliAvail[string(model.ProviderClaude)] || keyAvail[string(model.ProviderClaude)] || (s.orch != nil && s.orch.NativeCLIAvailable(model.ProviderClaude)),
		model.ProviderCodex:    cliAvail[string(model.ProviderCodex)] || keyAvail[string(model.ProviderCodex)] || (s.orch != nil && s.orch.NativeCLIAvailable(model.ProviderCodex)),
		model.ProviderDeepSeek: keyAvail[string(model.ProviderDeepSeek)],
	}
	anyHealthy := healthy[model.ProviderAgy] || healthy[model.ProviderClaude] || healthy[model.ProviderCodex] || healthy[model.ProviderDeepSeek]
	if s.providers != nil {
		for _, cp := range s.providers.List() {
			if cp.Enabled && len(cp.Models) > 0 {
				anyHealthy = true
				break
			}
		}
	}
	reasonFor := func(p model.Provider) string {
		if healthy[p] {
			return ""
		}
		switch p {
		case model.ProviderAgy:
			return i18n.T(ctx, "공식 agy CLI를 설치하고 로그인하세요", "Install official agy CLI and sign in locally")
		case model.ProviderClaude:
			return i18n.T(ctx, "claude CLI 설치 또는 ANTHROPIC_API_KEY 설정", "Install claude CLI or set ANTHROPIC_API_KEY")
		case model.ProviderCodex:
			return i18n.T(ctx, "codex CLI 설치 또는 OPENAI_API_KEY 설정", "Install codex CLI or set OPENAI_API_KEY")
		case model.ProviderDeepSeek:
			return i18n.T(ctx, "설정에서 DEEPSEEK_API_KEY 입력", "Set DEEPSEEK_API_KEY in Settings")
		default:
			return i18n.T(ctx, "프로바이더 미설정", "Provider not configured")
		}
	}

	var agyLive []string
	if s.orch != nil {
		if agyAd, ok := s.orch.Adapters[model.ProviderAgy].(*harness.AgyACPAdapter); ok && agyAd != nil {
			agyLive = agyAd.AvailableModels()
		} else if agyAd, ok := s.orch.NativeCLIAdapters[model.ProviderAgy].(*harness.AgyACPAdapter); ok && agyAd != nil {
			agyLive = agyAd.AvailableModels()
		}
	}

	allEfforts := model.Efforts

	out := []model.ModelOption{
		{ID: "auto", Name: "Auto", Provider: "auto", Detail: i18n.T(ctx, "가용 엔진 자동 라우팅", "Auto-route to an available engine"), Available: anyHealthy, Efforts: allEfforts},
	}
	if !anyHealthy {
		out[0].UnavailableReason = i18n.T(ctx, "CLI를 설치하거나 설정에서 API 키를 입력하세요", "Install Antigravity/Claude/Codex CLI or configure an API key in Settings")
	}

	seen := map[string]bool{"auto": true, model.ModelOrchestrator: true}
	addOpt := func(opt model.ModelOption) {
		if !seen[opt.ID] {
			seen[opt.ID] = true
			out = append(out, opt)
		}
	}

	out = append(out, model.ModelOption{
		ID:       model.ModelOrchestrator,
		Name:     "Orchestrator",
		Provider: "orchestrator",
		Detail:   i18n.T(ctx, "작업을 분해해 워커에게 병렬 위임합니다", "Splits tasks and delegates to workers in parallel"),
		Efforts:  allEfforts,
	})

	if len(agyLive) > 0 {
		for _, mid := range agyLive {
			if !isExposedAgyModel(mid) {
				continue
			}
			fullID := "agy/" + mid
			addOpt(model.ModelOption{
				ID:                fullID,
				Name:              prettyAgyModelName(mid),
				Provider:          "antigravity",
				Detail:            i18n.T(ctx, "공식 agy ACP · 실측 가용", "Official agy ACP · Live available"),
				Available:         healthy[model.ProviderAgy],
				UnavailableReason: reasonFor(model.ProviderAgy),
				Efforts:           harness.AgyEfforts(mid, agyLive),
			})
		}
	} else {
		fallback := []string{"gemini-4-neon-medium", "gemini-4-neon-high", "gemini-4-neon-xhigh", "gemini-helium-high", "gemini-3.8-flash-high"}
		agyEfforts := func(id string) []model.ReasoningEffort { return harness.AgyEfforts(id, fallback) }
		addOpt(model.ModelOption{ID: "agy/gemini-4-neon-medium", Name: "Gemini 4 Neon", Provider: "antigravity", Detail: i18n.T(ctx, "공식 agy ACP · 균형 기본", "Official agy ACP · Balanced default"), Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts("gemini-4-neon-medium")})
		addOpt(model.ModelOption{ID: "agy/gemini-4-neon-high", Name: "Gemini 4 Neon High", Provider: "antigravity", Detail: i18n.T(ctx, "공식 agy ACP · 깊은 추론", "Official agy ACP · Deep reasoning"), Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts("gemini-4-neon-high")})
		addOpt(model.ModelOption{ID: "agy/gemini-4-neon-xhigh", Name: "Gemini 4 Neon XHigh", Provider: "antigravity", Detail: i18n.T(ctx, "공식 agy ACP · 최고 추론", "Official agy ACP · Max reasoning"), Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts("gemini-4-neon-xhigh")})
		addOpt(model.ModelOption{ID: "agy/gemini-helium-high", Name: "Gemini Helium", Provider: "antigravity", Detail: i18n.T(ctx, "공식 agy ACP · 표준 코딩", "Official agy ACP · Standard coding"), Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts("gemini-helium-high")})
		addOpt(model.ModelOption{ID: "agy/gemini-3.8-flash-high", Name: "Gemini 3.8 Flash", Provider: "antigravity", Detail: i18n.T(ctx, "공식 agy ACP · 초고속 응답", "Official agy ACP · Ultra-fast response"), Available: healthy[model.ProviderAgy], UnavailableReason: reasonFor(model.ProviderAgy), Efforts: agyEfforts("gemini-3.8-flash-high")})
	}

	addOpt(model.ModelOption{ID: "codex/gpt-6.3-astra", Name: "GPT-6.3 Astra", Provider: "codex", Detail: i18n.T(ctx, "심층 코딩 · 리서치 · 분석", "Deep coding · Research · Analysis"), Available: healthy[model.ProviderCodex], UnavailableReason: reasonFor(model.ProviderCodex), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "codex/gpt-6.2-sol", Name: "GPT-6.2 Sol", Provider: "codex", Detail: i18n.T(ctx, "균형 코딩 · 빠른 실행", "Balanced coding · Fast execution"), Available: healthy[model.ProviderCodex], UnavailableReason: reasonFor(model.ProviderCodex), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-opus-5-5", Name: "Claude Opus 5.5", Provider: "claude", Detail: i18n.T(ctx, "복잡한 디버깅 · 판단", "Complex debugging · Reasoning"), Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-sonnet-5-5", Name: "Claude Sonnet 5.5", Provider: "claude", Detail: i18n.T(ctx, "빠른 읽기 · 요약 · 보고", "Fast reading · Summary · Reporting"), Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "claude/claude-fable-5-2", Name: "Claude Fable 5.2", Provider: "claude", Detail: i18n.T(ctx, "설계 · 장기 자율 작업", "Design · Long autonomous tasks"), Available: healthy[model.ProviderClaude], UnavailableReason: reasonFor(model.ProviderClaude), Efforts: allEfforts})
	addOpt(model.ModelOption{ID: "deepseek/deepseek-v4.1-flash-ultrafast", Name: "DeepSeek Ultrafast", Provider: "deepseek", Detail: i18n.T(ctx, "초고속 응답 · 저지연 API", "Ultra-fast responses · Low-latency API"), Available: healthy[model.ProviderDeepSeek], UnavailableReason: reasonFor(model.ProviderDeepSeek), Efforts: harness.DeepSeekEfforts})
	addOpt(model.ModelOption{ID: "deepseek/deepseek-v4.1-flash-eco", Name: "DeepSeek Eco", Provider: "deepseek", Detail: i18n.T(ctx, "단순 수정 · 저비용 API", "Simple edits · Low-cost API"), Available: healthy[model.ProviderDeepSeek], UnavailableReason: reasonFor(model.ProviderDeepSeek), Efforts: harness.DeepSeekEfforts})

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
					Detail:    cp.Name + i18n.T(ctx, " · 커스텀 프로바이더", " · Custom Provider"),
					Available: true,
					Efforts:   efforts,
				})
			}
		}
	}
	// Fill the Orchestrator model option from the member's configured OrchestratorModel.
	orchModelID := model.DefaultOrchestratorModel
	if harnessSettings != nil {
		if strings.TrimSpace(harnessSettings.OrchestratorModel) != "" {
			orchModelID = harnessSettings.OrchestratorModel
		}
	} else if strings.TrimSpace(memberID) != "" {
		if cfg := s.LoadHarnessSettings(memberID, ""); strings.TrimSpace(cfg.OrchestratorModel) != "" {
			orchModelID = cfg.OrchestratorModel
		}
	}
	orchOpt := &out[1]
	matchedBacking := false
	for _, m := range out[2:] {
		if strings.EqualFold(m.ID, orchModelID) {
			orchOpt.Detail = m.Name + i18n.T(ctx, " · 병렬 워커", " · Parallel Workers")
			orchOpt.Available = m.Available
			orchOpt.UnavailableReason = m.UnavailableReason
			orchOpt.Efforts = m.Efforts
			matchedBacking = true
			break
		}
	}
	if !matchedBacking {
		p, _ := router.ResolveModelProvider(orchModelID, "")
		orchOpt.Detail = orchModelID + i18n.T(ctx, " · 병렬 워커", " · Parallel Workers")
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
	case "gemini-4-neon", "gemini-helium", "gemini-3.8-flash", "gemini-pro-orchestrator-neon":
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
	if !th.IsHiddenChild() {
		s.deleteSideChats(memberFromReq(r), id)
		s.deleteSubagentThreads(memberFromReq(r), id)
	}
	if !s.store.DeleteThread(id) {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if s.previews != nil {
		s.previews.stopForThread(id)
	}
	s.evictMemoryThreadToken(id)
	s.evictWorkerThreadToken(id)
	s.evictFigmaThreadToken(id)
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": id})
}

func isFullImageRequest(r *http.Request) bool {
	q := r.URL.Query()
	if v := strings.ToLower(strings.TrimSpace(q.Get("full"))); v == "1" || v == "true" {
		return true
	}
	if v := strings.ToLower(strings.TrimSpace(q.Get("original"))); v == "1" || v == "true" {
		return true
	}
	return strings.EqualFold(strings.TrimSpace(q.Get("variant")), "original")
}

func parsePreviewWidthParam(r *http.Request) (width int, requested bool) {
	q := r.URL.Query()
	if rawW := strings.TrimSpace(q.Get("w")); rawW != "" {
		if n, err := strconv.Atoi(rawW); err == nil && n > 0 {
			return clampPreviewMaxDim(n), true
		}
	}
	if v := strings.ToLower(strings.TrimSpace(q.Get("preview"))); v == "1" || v == "true" {
		return defaultPreviewMaxDim, true
	}
	return 0, false
}

func writeCacheableMediaResponse(w http.ResponseWriter, r *http.Request, data []byte, contentType, etag, cacheControl, variant string, imgW, imgH int) {
	if etag != "" {
		w.Header().Set("ETag", etag)
		if strings.TrimSpace(r.Header.Get("If-None-Match")) == etag {
			w.Header().Set("Cache-Control", cacheControl)
			w.WriteHeader(http.StatusNotModified)
			return
		}
	}
	w.Header().Set("Content-Type", contentType)
	w.Header().Set("Cache-Control", cacheControl)
	if variant != "" {
		w.Header().Set("X-Morph-Image-Variant", variant)
	}
	if imgW > 0 && imgH > 0 {
		w.Header().Set("X-Morph-Image-Width", strconv.Itoa(imgW))
		w.Header().Set("X-Morph-Image-Height", strconv.Itoa(imgH))
	}
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(data)
}

func (s *Server) handleGetArtifactContent(w http.ResponseWriter, r *http.Request) {
	art, ok := s.memberArtifact(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_not_found"})
		return
	}
	wantOriginal := isFullImageRequest(r)
	reqW, hasReqW := parsePreviewWidthParam(r)
	isImage := art.Kind == "image" || strings.HasPrefix(strings.ToLower(art.MimeType), "image/")

	readOriginal := func() ([]byte, string, error) {
		var data []byte
		var err error
		srcPath := art.FilePath
		if strings.TrimSpace(art.SnapshotPath) != "" {
			if b, readErr := os.ReadFile(art.SnapshotPath); readErr == nil && len(b) > 0 {
				data = b
				srcPath = art.SnapshotPath
			}
		}
		if len(data) == 0 {
			data, err = os.ReadFile(art.FilePath)
			if err != nil {
				return nil, "", err
			}
		}
		ct := art.MimeType
		if ct == "" {
			ct = mime.TypeByExtension(strings.ToLower(filepath.Ext(srcPath)))
		}
		if ct == "" {
			ct = http.DetectContentType(data)
		}
		return data, ct, nil
	}

	var data []byte
	var ct string
	variant := "original"
	if isImage && !wantOriginal {
		if !hasReqW && strings.TrimSpace(art.ThumbPath) != "" {
			if thumbBytes, err := os.ReadFile(art.ThumbPath); err == nil && len(thumbBytes) > 0 {
				data = thumbBytes
				ct = art.ThumbMimeType
				if ct == "" {
					ct = mime.TypeByExtension(strings.ToLower(filepath.Ext(art.ThumbPath)))
				}
				if ct == "" {
					ct = http.DetectContentType(data)
				}
				variant = "preview"
			}
		}
		if len(data) == 0 {
			orig, origCT, err := readOriginal()
			if err != nil {
				writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_file_missing"})
				return
			}
			maxDim := defaultPreviewMaxDim
			if hasReqW {
				maxDim = reqW
			}
			preview, pMime, changed := generateImagePreview(orig, origCT, maxDim)
			if changed {
				data = preview
				ct = pMime
				variant = "preview"
			} else {
				data = orig
				ct = origCT
				variant = "original"
			}
		}
	} else {
		var err error
		data, ct, err = readOriginal()
		if err != nil {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "artifact_file_missing"})
			return
		}
	}

	hash := strings.TrimSpace(art.ContentHash)
	if hash == "" {
		hash = shortContentHash(data)
	}
	wSuffix := ""
	if hasReqW && !wantOriginal {
		wSuffix = "-w" + strconv.Itoa(reqW)
	}
	etag := `"` + hash + "-" + variant + wSuffix + `"`
	cacheControl := "private, max-age=300"
	if art.ContentHash != "" && strings.TrimSpace(r.URL.Query().Get("v")) == art.ContentHash {
		cacheControl = "private, max-age=31536000, immutable"
	}
	writeCacheableMediaResponse(w, r, data, ct, etag, cacheControl, variant, art.ImageWidth, art.ImageHeight)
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

	// A member reads files inside their own workspaces, worktrees, Antigravity brain folders for their own
	// threads, and the images and files their turns showed from elsewhere. The daemon's own folder, with the
	// account vault, is not among them.
	memberID := memberFromReq(r)
	var allowed []string
	var baseDirs []string
	if threadID != "" {
		if th, ok := s.memberThread(r, threadID); ok {
			if strings.TrimSpace(th.WorktreePath) != "" {
				baseDirs = append(baseDirs, th.WorktreePath)
			}
			for _, wt := range th.AdditionalWorktrees {
				if strings.TrimSpace(wt.WorktreePath) != "" {
					baseDirs = append(baseDirs, wt.WorktreePath)
				}
			}
		}
	}
	if proj, ok := s.memberProject(r, projectID); ok {
		if strings.TrimSpace(proj.WorkspacePath) != "" {
			baseDirs = append(baseDirs, proj.WorkspacePath)
		}
		for _, repo := range proj.AdditionalRepos {
			if strings.TrimSpace(repo.Path) != "" {
				baseDirs = append(baseDirs, repo.Path)
			}
		}
	}
	for _, p := range s.listMemberProjects(memberID) {
		allowed = append(allowed, p.WorkspacePath)
		for _, repo := range p.AdditionalRepos {
			allowed = append(allowed, repo.Path)
		}
	}
	for _, th := range s.listMemberThreads(memberID, "") {
		allowed = append(allowed, th.WorktreePath)
		for _, wt := range th.AdditionalWorktrees {
			allowed = append(allowed, wt.WorktreePath)
		}
	}
	for _, art := range s.memberArtifacts(memberID) {
		allowed = append(allowed, art.FilePath)
	}

	var agyBrainDirs []string
	agyBrainLoaded := false
	isPermitted := func(cand string) bool {
		for _, root := range allowed {
			if pathWithinRoot(cand, root) {
				return true
			}
		}
		if !agyBrainLoaded {
			agyBrainDirs = s.memberAgyBrainDirs(memberID)
			agyBrainLoaded = true
		}
		for _, root := range agyBrainDirs {
			if pathWithinRoot(cand, root) {
				return true
			}
		}
		return false
	}

	if _, isGH := parseGitHubRepoFileURL(rawPath); isGH {
		repoDirs := make([]string, 0, len(baseDirs)+len(allowed))
		repoDirs = append(repoDirs, baseDirs...)
		for _, p := range s.listMemberProjects(memberID) {
			repoDirs = append(repoDirs, p.WorkspacePath)
			for _, repo := range p.AdditionalRepos {
				repoDirs = append(repoDirs, repo.Path)
			}
		}
		for _, th := range s.listMemberThreads(memberID, "") {
			repoDirs = append(repoDirs, th.WorktreePath)
			for _, wt := range th.AdditionalWorktrees {
				repoDirs = append(repoDirs, wt.WorktreePath)
			}
		}
		res, ok := resolveGitHubFileInDirs(rawPath, repoDirs, maxReadRawFileBytes)
		if !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "file_not_found"})
			return
		}
		ext := strings.ToLower(filepath.Ext(res.RelPath))
		ct := mime.TypeByExtension(ext)
		if ct == "" {
			ct = extraMimeByExt[ext]
		}
		if ct == "" {
			ct = http.DetectContentType(res.Data)
		}
		data := res.Data
		variant := "original"
		imgW, imgH := 0, 0
		if _, isImg := isImageExt(res.RelPath); isImg || strings.HasPrefix(strings.ToLower(ct), "image/") {
			imgW, imgH = inspectImageDimensions(data, ct)
			if maxDim, wantPreview := parsePreviewWidthParam(r); wantPreview && !isFullImageRequest(r) {
				cacheKey := "gh|" + shortContentHash(data) + "|w" + strconv.Itoa(maxDim)
				if cached, cMime, hit := globalRawPreviewCache.Get(cacheKey); hit {
					data = cached
					ct = cMime
					variant = "preview"
				} else if preview, pMime, changed := generateImagePreview(data, ct, maxDim); changed {
					globalRawPreviewCache.Put(cacheKey, preview, pMime)
					data = preview
					ct = pMime
					variant = "preview"
				}
			}
		}
		cacheControl := "private, max-age=120"
		if res.ImmutableRef {
			cacheControl = "private, max-age=31536000, immutable"
		}
		etag := `"` + shortContentHash(data) + "-" + variant + `"`
		writeCacheableMediaResponse(w, r, data, ct, etag, cacheControl, variant, imgW, imgH)
		return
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
	variant := "original"
	imgW, imgH := 0, 0
	if _, isImg := isImageExt(resolved); isImg || strings.HasPrefix(strings.ToLower(ct), "image/") {
		if maxDim, wantPreview := parsePreviewWidthParam(r); wantPreview && !isFullImageRequest(r) {
			cacheKey := fmt.Sprintf("file|%s|%d|%d|w%d", resolved, info.ModTime().UnixNano(), info.Size(), maxDim)
			if cached, cMime, hit := globalRawPreviewCache.Get(cacheKey); hit {
				data = cached
				ct = cMime
				variant = "preview"
			} else {
				imgW, imgH = inspectImageDimensions(data, ct)
				if preview, pMime, changed := generateImagePreview(data, ct, maxDim); changed {
					globalRawPreviewCache.Put(cacheKey, preview, pMime)
					data = preview
					ct = pMime
					variant = "preview"
				}
			}
		}
	}
	etag := fmt.Sprintf(`"%s-%d-%d-%s"`, shortContentHash([]byte(resolved)), info.ModTime().UnixNano(), info.Size(), variant)
	writeCacheableMediaResponse(w, r, data, ct, etag, "private, max-age=120", variant, imgW, imgH)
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
	q := r.URL.Query().Get("q")
	files, version, err := gitops.SearchFilesWithVersion(r.Context(), workDir, q, 80)
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	qh := sha256.Sum256([]byte(strings.ToLower(strings.TrimSpace(q)) + "\x00" + workDir))
	etag := `W/"files-` + version + `-` + hex.EncodeToString(qh[:4]) + `"`
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"files": files, "workspace": workDir})
}

func (s *Server) handleGitStatus(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	workDir, err := resolveRepoWorkDir(target.project, target.thread, target.workDir, r.URL.Query().Get("repo"))
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "repo_not_found"})
		return
	}
	includeDiff := r.URL.Query().Get("includeDiff") == "1" || strings.EqualFold(r.URL.Query().Get("includeDiff"), "true")
	status, err := gitops.StatusWithOptions(r.Context(), workDir, gitops.StatusOptions{IncludeDiff: includeDiff})
	if err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
		return
	}
	w.Header().Set("Cache-Control", "no-store")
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

// Primary-only endpoints must not silently reinterpret a sibling selection as a primary write.
func primaryGitRepo(w http.ResponseWriter, rawRepo string) bool {
	if repo := strings.TrimSpace(rawRepo); repo != "" && repo != "primary" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "sibling_git_writes_not_supported"})
		return false
	}
	return true
}

func (s *Server) resolvePrimaryGitWrite(w http.ResponseWriter, r *http.Request) (string, bool) {
	for _, repo := range r.URL.Query()["repo"] {
		if !primaryGitRepo(w, repo) {
			return "", false
		}
	}
	target, ok := s.resolveGitTarget(w, r, "")
	return target.workDir, ok
}
func (s *Server) handleGitCheckout(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolvePrimaryGitWrite(w, r)
	if !ok {
		return
	}
	var body struct {
		Branch string `json:"branch"`
		Repo   string `json:"repo"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Branch) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "branch_required"})
		return
	}
	if !primaryGitRepo(w, body.Repo) {
		return
	}
	if err := gitops.Checkout(r.Context(), workDir, body.Branch); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.invalidatePRCache(workDir)
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitRevert(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolvePrimaryGitWrite(w, r)
	if !ok {
		return
	}
	var body struct {
		Path string `json:"path"`
		Repo string `json:"repo"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Path) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "path_required"})
		return
	}
	if !primaryGitRepo(w, body.Repo) {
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
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	workDir, err := resolveRepoWorkDir(target.project, target.thread, target.workDir, r.URL.Query().Get("repo"))
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "repo_not_found"})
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
	w.Header().Set("Cache-Control", "no-store")
	writeJSON(w, http.StatusOK, map[string]any{"diff": diff})
}

func (s *Server) handleGitStage(w http.ResponseWriter, r *http.Request) {
	s.handleGitFileMutation(w, r, "stage")
}

func (s *Server) handleGitUnstage(w http.ResponseWriter, r *http.Request) {
	s.handleGitFileMutation(w, r, "unstage")
}

func (s *Server) handleGitDiscardHunk(w http.ResponseWriter, r *http.Request) {
	s.handleGitFileMutation(w, r, "discard")
}

func (s *Server) handleGitFileMutation(w http.ResponseWriter, r *http.Request, action string) {
	workDir, ok := s.resolvePrimaryGitWrite(w, r)
	if !ok {
		return
	}
	var body struct {
		Path      string `json:"path"`
		Repo      string `json:"repo"`
		All       bool   `json:"all"`
		HunkIndex *int   `json:"hunkIndex"`
		HunkProof string `json:"hunkProof"`
	}
	if !decodeOptionalJSON(w, r, &body) || !primaryGitRepo(w, body.Repo) {
		return
	}
	var err error
	switch {
	case body.HunkIndex != nil:
		if body.All || strings.TrimSpace(body.Path) == "" {
			err = errors.New("hunk operations require a single file path")
		} else {
			err = gitops.ApplyHunk(r.Context(), workDir, body.Path, *body.HunkIndex, action, body.HunkProof)
		}
	case action == "discard" || body.HunkProof != "":
		err = errors.New("hunk index required")
	case action == "stage":
		err = gitops.StageFile(r.Context(), workDir, body.Path, body.All)
	case action == "unstage":
		err = gitops.UnstageFile(r.Context(), workDir, body.Path, body.All)
	}
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	status, _ := gitops.Status(r.Context(), workDir)
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "git": status})
}

func (s *Server) handleGitCommit(w http.ResponseWriter, r *http.Request) {
	workDir, ok := s.resolvePrimaryGitWrite(w, r)
	if !ok {
		return
	}
	var body struct {
		Message string `json:"message"`
		Repo    string `json:"repo"`
		// Amend rewrites the last commit; without a message it keeps the last commit's message.
		Amend bool `json:"amend"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || (strings.TrimSpace(body.Message) == "" && !body.Amend) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "message_required"})
		return
	}
	if !primaryGitRepo(w, body.Repo) {
		return
	}
	sha, err := gitops.CommitWithOptions(r.Context(), workDir, body.Message, body.Amend)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	s.invalidatePRCache(workDir)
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
	s.notifyQuestion(q)

	select {
	case resp := <-ch:
		return resp, nil
	case <-ctx.Done():
		if lt := s.turnFor(req.ThreadID); lt != nil && lt.ctx.Err() == nil && !lt.isPaused() {
			q.Status = "declined"
			q.AnsweredAt = time.Now().UTC().Format(time.RFC3339)
			closedBlk := blk
			closedBlk.Status = "declined"
			s.publish(model.StreamEvent{
				Type:      "question_answered",
				ThreadID:  req.ThreadID,
				Block:     &closedBlk,
				Question:  &q,
				Timestamp: q.AnsweredAt,
			})
		}
		return model.QuestionResponse{Action: "decline"}, errors.New("question cancelled")
	}
}

// WarmUp pre-warms primary `agy` and `codex` background processes on daemon startup
// so the user's first interactive turn achieves low TTFT and populates real available models.
func (s *Server) WarmUp(ctx context.Context) {
	members := s.warmupMembers(4)
	member := ""
	if len(members) > 0 {
		member = members[0]
	}
	go s.WarmUpAgy(ctx, member)
	go s.WarmUpCodex(ctx, members...)
}

// WarmUpCodex pre-starts warm `codex app-server` workers when the local codex CLI is available.
func (s *Server) WarmUpCodex(_ context.Context, _ ...string) {}

// WarmUpAgy pre-starts the local `agy acp` worker when the local agy CLI is available.
func (s *Server) WarmUpAgy(ctx context.Context, memberID string) {
	if s.orch == nil {
		return
	}
	agyAd, ok := s.orch.Adapters[model.ProviderAgy].(*harness.AgyACPAdapter)
	if !ok || agyAd == nil {
		return
	}
	if !harness.DetectNativeCLIAvailability()[string(model.ProviderAgy)] {
		return
	}
	member := strings.ToLower(strings.TrimSpace(memberID))
	if member == "" {
		member = "local"
	}
	settings := s.LoadHarnessSettings(member, "")
	req := harness.TurnRequest{
		MemberID:           member,
		DataRoot:           s.opts.DataRoot,
		MCPConfigPath:      filepath.Join(s.memberStateRoot(member), "mcp.json"),
		NetworkSandbox:     settings.NetworkSandbox,
		AutoCompactEnabled: settings.AutoCompactEnabled,
		AutoCompactTokens:  settings.AutoCompactTokens,
	}
	agyAd.WarmUpWithRequest(ctx, req)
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
