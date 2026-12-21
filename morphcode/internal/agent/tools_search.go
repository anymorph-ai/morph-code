package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var defaultIgnoredDirs = map[string]bool{
	".git":         true,
	"node_modules": true,
	".next":        true,
	".turbo":       true,
	".build":       true,
	"DerivedData":  true,
	"dist":         true,
	"build":        true,
	"target":       true,
	"__pycache__":  true,
	".venv":        true,
	"venv":         true,
	".morphcode":   true,
	".DS_Store":    true,
}

func registerSearchTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "grep",
		Description: "Search file contents with regex or literal string across the workspace or a path (pure Go, no external tools needed). Returns 'path:line:hash| text' anchors usable directly with edit.",
		ReadOnly:    true,
		Kind:        model.ToolKindSearch,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"pattern":          map[string]any{"type": "string", "description": "Regular expression (or literal string if literal=true) to search for."},
				"path":             map[string]any{"type": "string", "description": "Directory or file to search (default workspace root)."},
				"include":          map[string]any{"type": "string", "description": "Optional filename or path glob filter (e.g. '*.go', 'src/**/*.ts')."},
				"exclude_glob":     map[string]any{"type": "string", "description": "Optional filename or path glob to exclude (e.g. '*_test.go', '*.min.js', 'vendor/**')."},
				"context_lines":    map[string]any{"type": "integer", "description": "Number of context lines before and after each match (0-10, default 0)."},
				"files_only":       map[string]any{"type": "boolean", "description": "Return matching file paths only (one per line), without line contents."},
				"case_insensitive": map[string]any{"type": "boolean", "description": "Case-insensitive search."},
				"literal":          map[string]any{"type": "boolean", "description": "Treat pattern as a literal substring rather than regex."},
				"max_results":      map[string]any{"type": "integer", "description": "Maximum matching lines (or files when files_only=true) to return (default 80, max 300)."},
			},
			"required": []string{"pattern"},
		},
	}, execGrepTool)

	r.Register(ToolDef{
		Name:        "find",
		Description: "Find files or directories by name/glob pattern (supports '**' doublestar globs; sorted by most recently modified).",
		ReadOnly:    true,
		Kind:        model.ToolKindSearch,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"pattern":     map[string]any{"type": "string", "description": "Glob (including '**' like '**/*.go', 'src/**/test_*.ts') or substring pattern to match against relative path or filename."},
				"path":        map[string]any{"type": "string", "description": "Root directory to search (default workspace root)."},
				"type":        map[string]any{"type": "string", "enum": []string{"file", "dir", "any"}, "description": "Entry type filter: 'file' (default), 'dir' (directories and bundles like *.app), or 'any' (files and directories)."},
				"max_results": map[string]any{"type": "integer", "description": "Maximum entries to return (default 100, max 500)."},
			},
			"required": []string{"pattern"},
		},
	}, execFindTool)
}

// resolveSearchWalkRoot stats root and resolves it via EvalSymlinks when root itself is a symlink
// to a directory (e.g. macOS /tmp -> /private/tmp), so filepath.WalkDir descends into it.
func resolveSearchWalkRoot(root string) (walkRoot string, info os.FileInfo, err error) {
	info, err = os.Stat(root)
	if err != nil {
		return "", nil, err
	}
	walkRoot = root
	if info.IsDir() {
		if linfo, lerr := os.Lstat(root); lerr == nil && linfo.Mode()&os.ModeSymlink != 0 {
			if resolved, rerr := filepath.EvalSymlinks(root); rerr == nil && resolved != "" {
				walkRoot = resolved
			}
		}
	}
	return walkRoot, info, nil
}

// remapWalkPath maps a path visited under walkRoot back onto the caller's requested root so
// displayed paths stay clean and relative to the requested path instead of showing symlink targets.
func remapWalkPath(root, walkRoot, p string) (mapped string, relToRoot string) {
	rel, err := filepath.Rel(walkRoot, p)
	if err != nil {
		return p, p
	}
	if rel == "." {
		return root, "."
	}
	if walkRoot == root {
		return p, rel
	}
	return filepath.Join(root, rel), rel
}

// formatSearchStatErr returns an actionable tool error; for ENOENT it lists up to 15 sibling
// entries in the parent directory so the model can correct typos without an extra ls call.
func formatSearchStatErr(requestedPath, absPath string, err error) ToolOutput {
	label := strings.TrimSpace(requestedPath)
	if label == "" {
		label = absPath
	}
	if !os.IsNotExist(err) {
		return toolErr("stat %s: %v", label, err)
	}
	parent := filepath.Dir(absPath)
	entries, readErr := os.ReadDir(parent)
	if readErr != nil {
		return toolErr("stat %s: %v", label, err)
	}
	if len(entries) == 0 {
		return toolErr("stat %s: %v (parent directory %s is empty)", label, err, parent)
	}
	const maxSiblings = 15
	names := make([]string, 0, min(len(entries), maxSiblings))
	for i, e := range entries {
		if i >= maxSiblings {
			break
		}
		name := e.Name()
		if e.IsDir() {
			name += "/"
		}
		names = append(names, name)
	}
	suffix := ""
	if len(entries) > maxSiblings {
		suffix = fmt.Sprintf(", ... (+%d more)", len(entries)-maxSiblings)
	}
	return toolErr("stat %s: %v\nSiblings in %s: %s%s", label, err, parent, strings.Join(names, ", "), suffix)
}

// matchDoublestar matches a forward-slashed path against a glob pattern supporting '**' segments
// (matching zero or more directory segments) in O(P*N) time.
func matchDoublestar(pattern, target string) bool {
	pattern = strings.TrimPrefix(filepath.ToSlash(strings.TrimSpace(pattern)), "./")
	target = strings.TrimPrefix(filepath.ToSlash(strings.TrimSpace(target)), "./")
	if pattern == "" {
		return target == ""
	}
	patSegs := strings.Split(pattern, "/")
	pathSegs := strings.Split(target, "/")

	pLen := len(patSegs)
	tLen := len(pathSegs)
	prev := make([]bool, tLen+1)
	curr := make([]bool, tLen+1)
	prev[0] = true

	for i := 1; i <= pLen; i++ {
		for j := range curr {
			curr[j] = false
		}
		seg := patSegs[i-1]
		if seg == "**" {
			curr[0] = prev[0]
			for j := 1; j <= tLen; j++ {
				curr[j] = prev[j] || curr[j-1]
			}
		} else {
			for j := 1; j <= tLen; j++ {
				if prev[j-1] {
					if ok, err := path.Match(seg, pathSegs[j-1]); err == nil && ok {
						curr[j] = true
					}
				}
			}
		}
		prev, curr = curr, prev
	}
	return prev[tLen]
}

// matchSearchGlob matches filename or path globs (including '**' doublestar globs) against a file.
func matchSearchGlob(glob, relToRoot, displayRel, baseName string) bool {
	glob = strings.TrimSpace(glob)
	if glob == "" {
		return false
	}
	globSlash := filepath.ToSlash(glob)
	if strings.Contains(globSlash, "/") {
		relSlash := filepath.ToSlash(relToRoot)
		if matchDoublestar(globSlash, relSlash) {
			return true
		}
		dispSlash := filepath.ToSlash(displayRel)
		if dispSlash != relSlash && matchDoublestar(globSlash, dispSlash) {
			return true
		}
		return false
	}
	if globSlash == "**" {
		return true
	}
	ok, err := path.Match(globSlash, baseName)
	return err == nil && ok
}

func matchFindPattern(pat, lowerPat string, hasGlob bool, relToRoot, displayRel, name string) bool {
	if pat == "" || pat == "*" || pat == "**" || pat == "**/*" {
		return true
	}
	relSlash := filepath.ToSlash(relToRoot)
	dispSlash := filepath.ToSlash(displayRel)
	if hasGlob {
		patSlash := filepath.ToSlash(pat)
		if strings.Contains(patSlash, "/") {
			if matchDoublestar(patSlash, relSlash) {
				return true
			}
			if dispSlash != relSlash && matchDoublestar(patSlash, dispSlash) {
				return true
			}
			return false
		}
		ok, err := path.Match(patSlash, name)
		return err == nil && ok
	}
	return strings.Contains(strings.ToLower(relSlash), lowerPat) ||
		(dispSlash != relSlash && strings.Contains(strings.ToLower(dispSlash), lowerPat))
}

func execGrepTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Pattern         string `json:"pattern"`
		Path            string `json:"path"`
		Include         string `json:"include"`
		ExcludeGlob     string `json:"exclude_glob"`
		ContextLines    int    `json:"context_lines"`
		FilesOnly       bool   `json:"files_only"`
		CaseInsensitive bool   `json:"case_insensitive"`
		Literal         bool   `json:"literal"`
		MaxResults      int    `json:"max_results"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	if args.Pattern == "" {
		return toolErr("pattern is required")
	}
	root, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	maxRes := args.MaxResults
	if maxRes <= 0 {
		maxRes = 80
	}
	if maxRes > 300 {
		maxRes = 300
	}
	ctxLines := args.ContextLines
	if ctxLines < 0 {
		ctxLines = 0
	}
	if ctxLines > 10 {
		ctxLines = 10
	}
	includeGlob := strings.TrimSpace(args.Include)
	excludeGlob := strings.TrimSpace(args.ExcludeGlob)

	var (
		re            *regexp.Regexp
		literalNeedle []byte
		exactLiteral  bool
	)
	if args.Literal && !args.CaseInsensitive {
		literalNeedle = []byte(args.Pattern)
		exactLiteral = true
	} else {
		pat := args.Pattern
		if args.Literal {
			pat = regexp.QuoteMeta(pat)
		}
		if args.CaseInsensitive {
			pat = "(?i)" + pat
		}
		var compileErr error
		re, compileErr = regexp.Compile(pat)
		if compileErr != nil {
			return toolErr("invalid regex %q: %v", args.Pattern, compileErr)
		}
		if !args.CaseInsensitive {
			if prefix, complete := re.LiteralPrefix(); prefix != "" {
				literalNeedle = []byte(prefix)
				if complete {
					exactLiteral = true
				}
			}
		}
	}

	type grepMatch struct {
		rel    string
		lineNo int
		text   string
	}
	type grepContextFile struct {
		rel            string
		totalLines     int
		matchedIndices []int
		lines          map[int]string
	}
	type scanItem struct {
		diskPath  string
		relToRoot string
		display   string
	}

	var (
		mu           sync.Mutex
		matches      []grepMatch
		contextFiles []grepContextFile
		matchCount   atomic.Int32
		filesScanned atomic.Int64
		truncated    atomic.Bool
		stopFlag     atomic.Bool
	)

	useContext := ctxLines > 0 && !args.FilesOnly

	scanFile := func(item scanItem) (skippedBinary bool) {
		if stopFlag.Load() || ctx.Err() != nil {
			return false
		}
		base := filepath.Base(item.display)
		if includeGlob != "" && !matchSearchGlob(includeGlob, item.relToRoot, item.display, base) {
			return false
		}
		if excludeGlob != "" && matchSearchGlob(excludeGlob, item.relToRoot, item.display, base) {
			return false
		}
		f, err := os.Open(item.diskPath)
		if err != nil {
			return false
		}
		st, err := f.Stat()
		if err != nil || st.IsDir() || st.Size() == 0 || st.Size() > 2*1024*1024 {
			_ = f.Close()
			return false
		}

		buf := getFileBuf()
		if need := int(st.Size()); need > buf.Cap() {
			buf.Grow(need)
		}
		_, readErr := buf.ReadFrom(io.LimitReader(f, 2*1024*1024))
		_ = f.Close()
		if readErr != nil {
			putFileBuf(buf)
			return false
		}

		data := buf.Bytes()
		probeLen := len(data)
		probeTruncated := false
		if probeLen > 1024 {
			probeLen = 1024
			probeTruncated = true
		}
		if isBinaryPrefix(data[:probeLen], probeTruncated) {
			putFileBuf(buf)
			return true
		}
		filesScanned.Add(1)

		// Fast SIMD whole-file pre-filter before touching individual lines.
		if len(literalNeedle) > 0 && !bytes.Contains(data, literalNeedle) {
			putFileBuf(buf)
			return false
		}

		rel := item.display

		if useContext {
			var allLines [][]byte
			rem := data
			for len(rem) > 0 {
				var lineBytes []byte
				if nl := bytes.IndexByte(rem, '\n'); nl >= 0 {
					lineBytes = rem[:nl]
					rem = rem[nl+1:]
				} else {
					lineBytes = rem
					rem = nil
				}
				if n := len(lineBytes); n > 0 && lineBytes[n-1] == '\r' {
					lineBytes = lineBytes[:n-1]
				}
				allLines = append(allLines, lineBytes)
			}
			var matchedIndices []int
			for idx, lineBytes := range allLines {
				if stopFlag.Load() {
					break
				}
				matched := false
				if exactLiteral {
					matched = bytes.Contains(lineBytes, literalNeedle)
				} else {
					matched = re.Match(lineBytes)
				}
				if matched {
					matchedIndices = append(matchedIndices, idx)
					if int(matchCount.Add(1)) >= maxRes {
						truncated.Store(true)
						stopFlag.Store(true)
						break
					}
				}
			}
			if len(matchedIndices) > 0 {
				needed := make(map[int]string, len(matchedIndices)*(2*ctxLines+1))
				for _, idx := range matchedIndices {
					lo := max(0, idx-ctxLines)
					hi := min(len(allLines)-1, idx+ctxLines)
					for k := lo; k <= hi; k++ {
						if _, exists := needed[k]; !exists {
							needed[k] = string(allLines[k])
						}
					}
				}
				putFileBuf(buf)
				mu.Lock()
				contextFiles = append(contextFiles, grepContextFile{
					rel:            rel,
					totalLines:     len(allLines),
					matchedIndices: matchedIndices,
					lines:          needed,
				})
				mu.Unlock()
				return false
			}
			putFileBuf(buf)
			return false
		}

		var localMatches []grepMatch
		lineNo := 0
		rem := data
		for len(rem) > 0 {
			if stopFlag.Load() {
				break
			}
			lineNo++
			var lineBytes []byte
			if nl := bytes.IndexByte(rem, '\n'); nl >= 0 {
				lineBytes = rem[:nl]
				rem = rem[nl+1:]
			} else {
				lineBytes = rem
				rem = nil
			}
			if n := len(lineBytes); n > 0 && lineBytes[n-1] == '\r' {
				lineBytes = lineBytes[:n-1]
			}
			matched := false
			if exactLiteral {
				matched = bytes.Contains(lineBytes, literalNeedle)
			} else {
				matched = re.Match(lineBytes)
			}
			if matched {
				if args.FilesOnly {
					localMatches = append(localMatches, grepMatch{
						rel:  rel,
						text: rel,
					})
					if int(matchCount.Add(1)) >= maxRes {
						truncated.Store(true)
						stopFlag.Store(true)
					}
					break
				}
				line := string(lineBytes)
				localMatches = append(localMatches, grepMatch{
					rel:    rel,
					lineNo: lineNo,
					text:   fmt.Sprintf("%s:%d:%s| %s", rel, lineNo, LineHash(line), truncateText(line, 240)),
				})
				if int(matchCount.Add(1)) >= maxRes {
					truncated.Store(true)
					stopFlag.Store(true)
					break
				}
			}
		}
		putFileBuf(buf)

		if len(localMatches) > 0 {
			mu.Lock()
			matches = append(matches, localMatches...)
			mu.Unlock()
		}
		return false
	}

	walkRoot, info, err := resolveSearchWalkRoot(root)
	if err != nil {
		return formatSearchStatErr(args.Path, root, err)
	}
	skippedBinarySingle := false
	if !info.IsDir() {
		skippedBinarySingle = scanFile(scanItem{
			diskPath:  root,
			relToRoot: filepath.Base(root),
			display:   displayRelPath(env.WorkspacePath, root),
		})
	} else {
		var gi *GitIgnoreMatcher
		if isPathWithinWorkspace(env.WorkspacePath, walkRoot) {
			gi = LoadGitIgnoreCached(env.WorkspacePath)
		}
		workers := runtime.GOMAXPROCS(0)
		if workers > 8 {
			workers = 8
		}
		if workers < 2 {
			workers = 2
		}
		pathsCh := make(chan scanItem, 256)
		var wg sync.WaitGroup
		for i := 0; i < workers; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for item := range pathsCh {
					if stopFlag.Load() {
						continue
					}
					scanFile(item)
				}
			}()
		}

		_ = filepath.WalkDir(walkRoot, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if stopFlag.Load() || ctx.Err() != nil {
				return filepath.SkipAll
			}
			mapped, relToRoot := remapWalkPath(root, walkRoot, p)
			rel := displayRelPath(env.WorkspacePath, mapped)
			if d.IsDir() {
				if p != walkRoot && (defaultIgnoredDirs[d.Name()] || gi.Ignored(rel, true)) {
					return filepath.SkipDir
				}
				return nil
			}
			if gi.Ignored(rel, false) {
				return nil
			}
			if includeGlob != "" && !matchSearchGlob(includeGlob, relToRoot, rel, d.Name()) {
				return nil
			}
			if excludeGlob != "" && matchSearchGlob(excludeGlob, relToRoot, rel, d.Name()) {
				return nil
			}
			pathsCh <- scanItem{diskPath: p, relToRoot: relToRoot, display: rel}
			return nil
		})
		close(pathsCh)
		wg.Wait()
	}

	if useContext {
		if len(contextFiles) == 0 {
			if skippedBinarySingle {
				return toolOK(fmt.Sprintf("No matches for %q (skipped binary file: %s).", args.Pattern, displayRelPath(env.WorkspacePath, root)))
			}
			return toolOK(fmt.Sprintf("No matches for %q (scanned %d files).", args.Pattern, filesScanned.Load()))
		}
		sort.Slice(contextFiles, func(i, j int) bool {
			return contextFiles[i].rel < contextFiles[j].rel
		})
		var b strings.Builder
		emittedMatches := 0
		for _, cf := range contextFiles {
			if emittedMatches >= maxRes {
				truncated.Store(true)
				break
			}
			kept := cf.matchedIndices
			if emittedMatches+len(kept) > maxRes {
				kept = kept[:maxRes-emittedMatches]
				truncated.Store(true)
			}
			emittedMatches += len(kept)

			matchedSet := make(map[int]bool, len(kept))
			type lineRange struct{ start, end int }
			var ranges []lineRange
			for _, idx := range kept {
				matchedSet[idx] = true
				lo := max(0, idx-ctxLines)
				hi := min(cf.totalLines-1, idx+ctxLines)
				if len(ranges) > 0 && lo <= ranges[len(ranges)-1].end+1 {
					if hi > ranges[len(ranges)-1].end {
						ranges[len(ranges)-1].end = hi
					}
				} else {
					ranges = append(ranges, lineRange{start: lo, end: hi})
				}
			}
			for ri, rg := range ranges {
				if ri > 0 {
					b.WriteString("--\n")
				}
				for idx := rg.start; idx <= rg.end; idx++ {
					line := cf.lines[idx]
					sep := "-"
					if matchedSet[idx] {
						sep = "|"
					}
					fmt.Fprintf(&b, "%s:%d:%s%s %s\n", cf.rel, idx+1, LineHash(line), sep, truncateText(line, 240))
				}
			}
		}
		if truncated.Load() {
			fmt.Fprintf(&b, "... [reached max_results=%d; narrow path/pattern/include for more]\n", maxRes)
		}
		return toolOK(b.String())
	}

	if len(matches) == 0 {
		if skippedBinarySingle {
			return toolOK(fmt.Sprintf("No matches for %q (skipped binary file: %s).", args.Pattern, displayRelPath(env.WorkspacePath, root)))
		}
		return toolOK(fmt.Sprintf("No matches for %q (scanned %d files).", args.Pattern, filesScanned.Load()))
	}
	sort.Slice(matches, func(i, j int) bool {
		if matches[i].rel != matches[j].rel {
			return matches[i].rel < matches[j].rel
		}
		return matches[i].lineNo < matches[j].lineNo
	})
	if len(matches) > maxRes {
		matches = matches[:maxRes]
		truncated.Store(true)
	}
	var b strings.Builder
	b.Grow(len(matches) * 96)
	for _, m := range matches {
		b.WriteString(m.text)
		b.WriteByte('\n')
	}
	if truncated.Load() {
		fmt.Fprintf(&b, "... [reached max_results=%d; narrow path/pattern/include for more]\n", maxRes)
	}
	return toolOK(b.String())
}

func execFindTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Pattern    string `json:"pattern"`
		Path       string `json:"path"`
		Type       string `json:"type"`
		MaxResults int    `json:"max_results"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	entryType := strings.ToLower(strings.TrimSpace(args.Type))
	if entryType == "" {
		entryType = "file"
	}
	switch entryType {
	case "file", "dir", "any":
	default:
		return toolErr("invalid type %q: use one of file, dir, any", args.Type)
	}

	root, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
	}
	walkRoot, _, err := resolveSearchWalkRoot(root)
	if err != nil {
		return formatSearchStatErr(args.Path, root, err)
	}
	maxRes := args.MaxResults
	if maxRes <= 0 {
		maxRes = 100
	}
	if maxRes > 500 {
		maxRes = 500
	}

	pat := strings.TrimSpace(args.Pattern)
	lowerPat := strings.ToLower(pat)
	hasGlob := strings.ContainsAny(pat, "*?[")

	type entry struct {
		rel   string
		mtime time.Time
	}
	var found []entry

	var gi *GitIgnoreMatcher
	if isPathWithinWorkspace(env.WorkspacePath, walkRoot) {
		gi = LoadGitIgnoreCached(env.WorkspacePath)
	}

	_ = filepath.WalkDir(walkRoot, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if ctx.Err() != nil {
			return filepath.SkipAll
		}
		mapped, relToRoot := remapWalkPath(root, walkRoot, p)
		rel := displayRelPath(env.WorkspacePath, mapped)
		if d.IsDir() {
			if p == walkRoot {
				return nil
			}
			if defaultIgnoredDirs[d.Name()] || gi.Ignored(rel, true) {
				return filepath.SkipDir
			}
			if entryType == "dir" || entryType == "any" {
				if matchFindPattern(pat, lowerPat, hasGlob, relToRoot, rel, d.Name()) {
					var mt time.Time
					if info, infoErr := d.Info(); infoErr == nil {
						mt = info.ModTime()
					}
					found = append(found, entry{rel: rel, mtime: mt})
				}
			}
			return nil
		}
		if entryType == "dir" {
			return nil
		}
		if gi.Ignored(rel, false) {
			return nil
		}
		if matchFindPattern(pat, lowerPat, hasGlob, relToRoot, rel, d.Name()) {
			var mt time.Time
			if info, infoErr := d.Info(); infoErr == nil {
				mt = info.ModTime()
			}
			found = append(found, entry{rel: rel, mtime: mt})
		}
		return nil
	})

	sort.Slice(found, func(i, j int) bool {
		if !found[i].mtime.Equal(found[j].mtime) {
			return found[i].mtime.After(found[j].mtime)
		}
		return found[i].rel < found[j].rel
	})
	if len(found) == 0 {
		switch entryType {
		case "dir":
			return toolOK(fmt.Sprintf("No directories matching %q.", pat))
		case "any":
			return toolOK(fmt.Sprintf("No files or directories matching %q.", pat))
		default:
			return toolOK(fmt.Sprintf("No files matching %q.", pat))
		}
	}
	truncated := len(found) > maxRes
	if truncated {
		found = found[:maxRes]
	}
	var b strings.Builder
	for _, f := range found {
		b.WriteString(f.rel + "\n")
	}
	if truncated {
		fmt.Fprintf(&b, "... [showing first %d entries by recent modification]\n", maxRes)
	}
	return toolOK(b.String())
}
