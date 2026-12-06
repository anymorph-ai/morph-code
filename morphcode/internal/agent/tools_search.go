package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"os"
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
	".git":          true,
	"node_modules":  true,
	".next":         true,
	".turbo":        true,
	".build":        true,
	"DerivedData":   true,
	"dist":          true,
	"build":         true,
	"target":        true,
	"__pycache__":   true,
	".venv":         true,
	"venv":          true,
	".morphcode":    true,
	".DS_Store":     true,
}

func registerSearchTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "grep",
		Description: "Search file contents with regex or literal string across the workspace (pure Go, no external tools needed). Returns 'path:line:hash| text' anchors usable directly with edit.",
		ReadOnly:    true,
		Kind:        model.ToolKindSearch,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"pattern":          map[string]any{"type": "string", "description": "Regular expression (or literal string if literal=true) to search for."},
				"path":             map[string]any{"type": "string", "description": "Directory or file to search (default workspace root)."},
				"include":          map[string]any{"type": "string", "description": "Optional filename glob filter (e.g. '*.go', '*.swift')."},
				"case_insensitive": map[string]any{"type": "boolean", "description": "Case-insensitive search."},
				"literal":          map[string]any{"type": "boolean", "description": "Treat pattern as a literal substring rather than regex."},
				"max_results":      map[string]any{"type": "integer", "description": "Maximum matching lines to return (default 80, max 300)."},
			},
			"required": []string{"pattern"},
		},
	}, execGrepTool)

	r.Register(ToolDef{
		Name:        "find",
		Description: "Find files by name/glob pattern in the workspace (pure Go, sorted by most recently modified).",
		ReadOnly:    true,
		Kind:        model.ToolKindSearch,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"pattern":     map[string]any{"type": "string", "description": "Glob or substring pattern to match against relative path or filename (e.g. '*.go', '*Auth*')."},
				"path":        map[string]any{"type": "string", "description": "Root directory to search (default workspace root)."},
				"max_results": map[string]any{"type": "integer", "description": "Maximum files to return (default 100, max 500)."},
			},
			"required": []string{"pattern"},
		},
	}, execFindTool)
}

func execGrepTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	var args struct {
		Pattern         string `json:"pattern"`
		Path            string `json:"path"`
		Include         string `json:"include"`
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

	var (
		mu           sync.Mutex
		matches      []grepMatch
		matchCount   atomic.Int32
		filesScanned atomic.Int64
		truncated    atomic.Bool
		stopFlag     atomic.Bool
	)

	scanFile := func(filePath string) {
		if stopFlag.Load() || ctx.Err() != nil {
			return
		}
		if args.Include != "" {
			ok, _ := filepath.Match(args.Include, filepath.Base(filePath))
			if !ok {
				return
			}
		}
		f, err := os.Open(filePath)
		if err != nil {
			return
		}
		st, err := f.Stat()
		if err != nil || st.IsDir() || st.Size() == 0 || st.Size() > 2*1024*1024 {
			_ = f.Close()
			return
		}

		buf := getFileBuf()
		if need := int(st.Size()); need > buf.Cap() {
			buf.Grow(need)
		}
		_, readErr := buf.ReadFrom(io.LimitReader(f, 2*1024*1024))
		_ = f.Close()
		if readErr != nil {
			putFileBuf(buf)
			return
		}

		data := buf.Bytes()
		probeLen := len(data)
		if probeLen > 1024 {
			probeLen = 1024
		}
		if isBinaryData(data[:probeLen]) {
			putFileBuf(buf)
			return
		}
		filesScanned.Add(1)

		// Fast SIMD whole-file pre-filter before touching individual lines.
		if len(literalNeedle) > 0 && !bytes.Contains(data, literalNeedle) {
			putFileBuf(buf)
			return
		}

		rel := displayRelPath(env.WorkspacePath, filePath)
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
	}

	info, err := os.Stat(root)
	if err != nil {
		return toolErr("stat %s: %v", args.Path, err)
	}
	if !info.IsDir() {
		scanFile(root)
	} else {
		gi := LoadGitIgnoreCached(env.WorkspacePath)
		workers := runtime.GOMAXPROCS(0)
		if workers > 8 {
			workers = 8
		}
		if workers < 2 {
			workers = 2
		}
		pathsCh := make(chan string, 256)
		var wg sync.WaitGroup
		for i := 0; i < workers; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				for p := range pathsCh {
					if stopFlag.Load() {
						continue
					}
					scanFile(p)
				}
			}()
		}

		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if stopFlag.Load() || ctx.Err() != nil {
				return filepath.SkipAll
			}
			rel := displayRelPath(env.WorkspacePath, p)
			if d.IsDir() {
				if p != root && (defaultIgnoredDirs[d.Name()] || gi.Ignored(rel, true)) {
					return filepath.SkipDir
				}
				return nil
			}
			if gi.Ignored(rel, false) {
				return nil
			}
			if args.Include != "" {
				if ok, _ := filepath.Match(args.Include, d.Name()); !ok {
					return nil
				}
			}
			pathsCh <- p
			return nil
		})
		close(pathsCh)
		wg.Wait()
	}

	if len(matches) == 0 {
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
		MaxResults int    `json:"max_results"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	root, err := resolveToolPath(env.WorkspacePath, args.Path)
	if err != nil {
		return toolErr("%v", err)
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

	gi := LoadGitIgnoreCached(env.WorkspacePath)
	_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if ctx.Err() != nil {
			return filepath.SkipAll
		}
		rel := displayRelPath(env.WorkspacePath, p)
		if d.IsDir() {
			if p != root && (defaultIgnoredDirs[d.Name()] || gi.Ignored(rel, true)) {
				return filepath.SkipDir
			}
			return nil
		}
		if gi.Ignored(rel, false) {
			return nil
		}
		name := d.Name()
		matched := false
		if pat == "" || pat == "*" || pat == "**/*" {
			matched = true
		} else if hasGlob {
			basePat := pat
			if strings.HasPrefix(basePat, "**/") {
				basePat = strings.TrimPrefix(basePat, "**/")
			}
			if ok, _ := filepath.Match(basePat, name); ok {
				matched = true
			} else if ok, _ := filepath.Match(pat, rel); ok {
				matched = true
			}
		} else {
			matched = strings.Contains(strings.ToLower(rel), lowerPat)
		}
		if matched {
			var mt time.Time
			if info, err := d.Info(); err == nil {
				mt = info.ModTime()
			}
			found = append(found, entry{rel: rel, mtime: mt})
		}
		return nil
	})

	sort.Slice(found, func(i, j int) bool {
		return found[i].mtime.After(found[j].mtime)
	})
	if len(found) == 0 {
		return toolOK(fmt.Sprintf("No files matching %q.", pat))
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
		fmt.Fprintf(&b, "... [showing first %d files by recent modification]\n", maxRes)
	}
	return toolOK(b.String())
}
