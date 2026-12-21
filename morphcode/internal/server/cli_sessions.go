package server

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// cliSessionHomeDir is the home folder whose .claude and .codex folders hold the terminal CLIs' sessions. Tests
// point it at a fixture folder.
var cliSessionHomeDir = os.UserHomeDir

const (
	// defaultCLISessionLimit and maxCLISessionLimit bound how many sessions the list returns.
	defaultCLISessionLimit = 40
	maxCLISessionLimit     = 200
	// maxImportedTurns is how many of a session's last turns an import copies into the thread.
	maxImportedTurns = 20
	// maxCLISessionTitleRunes is the longest session title the list shows.
	maxCLISessionTitleRunes = 80
	// importedClaudeModel and importedCodexModel are the models an imported session's thread continues on.
	importedClaudeModel = "claude/claude-sonnet-5-5"
	importedCodexModel  = "codex/gpt-6.2-sol"
)

// cliSessionIDPattern is what a Claude or Codex session ID looks like: a UUID or a similar safe name.
var cliSessionIDPattern = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_-]{0,127}$`)

// injectedTagPattern matches the start of text a CLI wraps in a tag of its own, such as Claude's
// <command-name> or <system-reminder> and Codex's <environment_context> or <user_instructions>.
var injectedTagPattern = regexp.MustCompile(`^<([a-z][a-z0-9_-]*)(?:\s[^>]*)?>`)

// injectedPrefixes start user-role text the CLIs add on their own.
var injectedPrefixes = []string{
	"# AGENTS.md instructions",
	"Caveat: The messages below were generated",
	"[Request interrupted by user",
}

// registerCLISessionRoutes adds the routes that list the terminal Claude Code and Codex sessions on this Mac, import
// one into a thread, and give the command that resumes a thread's session in a terminal.
func (s *Server) registerCLISessionRoutes() {
	s.mux.HandleFunc("GET /v1/code/cli-sessions", s.auth(s.handleListCLISessions))
	s.mux.HandleFunc("POST /v1/code/cli-sessions/import", s.auth(s.handleImportCLISession))
	s.mux.HandleFunc("GET /v1/code/threads/{id}/cli-handoff", s.auth(s.handleCLIHandoff))
}

// cliSessionsAvailable reports whether this daemon may read the terminal CLIs' sessions: only the daemon of the
// member's own Mac does. A shared host's home folder holds no member's sessions, and listing it would show one
// member's conversations to another.
func (s *Server) cliSessionsAvailable() bool {
	return s.isLocalMacBridge() || s.opts.LocalOnly
}

// cliTurn is one user or assistant message of a CLI session.
type cliTurn struct {
	role      string
	text      string
	timestamp string
}

// parsedCLISession is a CLI session file read into its summary and its conversation.
type parsedCLISession struct {
	summary model.CLISessionSummary
	turns   []cliTurn
}

// cliSessionFile is a session file found on disk, newest first by modification time.
type cliSessionFile struct {
	provider string
	path     string
	modTime  time.Time
}

func (s *Server) handleListCLISessions(w http.ResponseWriter, r *http.Request) {
	if !s.cliSessionsAvailable() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "cli_sessions_not_available"})
		return
	}
	provider := strings.ToLower(strings.TrimSpace(r.URL.Query().Get("provider")))
	switch provider {
	case "":
		provider = "all"
	case "all", "claude", "codex":
	default:
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported_provider"})
		return
	}
	limit, ok := queryInt(w, r, "limit")
	if !ok {
		return
	}
	switch {
	case limit <= 0:
		limit = defaultCLISessionLimit
	case limit > maxCLISessionLimit:
		limit = maxCLISessionLimit
	}
	home, err := cliSessionHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "home_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"sessions": listCLISessions(r.Context(), filepath.Clean(home), provider, limit)})
}

// listCLISessions reads the newest sessions of provider ("all", "claude" or "codex") under home, newest first.
// Files are read newest first by modification time until each provider has twice limit sessions, so a large history
// does not slow the list down while a file touched after its last message cannot push a newer session out.
func listCLISessions(ctx context.Context, home, provider string, limit int) []model.CLISessionSummary {
	sessions := []model.CLISessionSummary{}
	for _, p := range []string{"claude", "codex"} {
		if provider != "all" && provider != p {
			continue
		}
		found := 0
		for _, f := range cliSessionFiles(home, p) {
			if found >= 2*limit {
				break
			}
			parsed, err := parseCLISession(ctx, f.provider, f.path, false)
			if err != nil || parsed == nil {
				continue
			}
			sessions = append(sessions, parsed.summary)
			found++
		}
	}
	sort.SliceStable(sessions, func(i, j int) bool {
		return parseCLITime(sessions[i].UpdatedAt).After(parseCLITime(sessions[j].UpdatedAt))
	})
	if len(sessions) > limit {
		sessions = sessions[:limit]
	}
	return sessions
}

// cliSessionFiles lists provider's session files under home, newest first: Claude's
// ~/.claude/projects/<project>/<session>.jsonl (subagent transcripts live one folder deeper and stay out) and
// Codex's ~/.codex/sessions/**/*.jsonl.
func cliSessionFiles(home, provider string) []cliSessionFile {
	var paths []string
	switch provider {
	case "claude":
		paths, _ = filepath.Glob(filepath.Join(home, ".claude", "projects", "*", "*.jsonl"))
	case "codex":
		root := filepath.Join(home, ".codex", "sessions")
		_ = filepath.WalkDir(root, func(p string, d fs.DirEntry, err error) error {
			if err != nil {
				return nil
			}
			if !d.IsDir() && strings.HasSuffix(d.Name(), ".jsonl") {
				paths = append(paths, p)
			}
			return nil
		})
	}
	files := make([]cliSessionFile, 0, len(paths))
	for _, p := range paths {
		info, err := os.Lstat(p)
		if err != nil || !info.Mode().IsRegular() {
			continue
		}
		files = append(files, cliSessionFile{provider: provider, path: p, modTime: info.ModTime()})
	}
	sort.SliceStable(files, func(i, j int) bool { return files[i].modTime.After(files[j].modTime) })
	return files
}

// parseCLISession reads a Claude or Codex session file. It returns nil for a file that holds no conversation of
// its own, such as a subagent's sidechain. With keepTurns it keeps the conversation's messages.
func parseCLISession(ctx context.Context, provider, path string, keepTurns bool) (*parsedCLISession, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	var parsed *parsedCLISession
	switch provider {
	case "claude":
		parsed, err = parseClaudeSession(ctx, f, path)
	case "codex":
		parsed, err = parseCodexSession(ctx, f, path)
	default:
		return nil, fmt.Errorf("unsupported provider %q", provider)
	}
	if err != nil || parsed == nil {
		return nil, err
	}
	if parsed.summary.UpdatedAt == "" {
		if info, statErr := f.Stat(); statErr == nil {
			parsed.summary.UpdatedAt = info.ModTime().UTC().Format(time.RFC3339)
		}
	}
	parsed.summary.MessageCount = len(parsed.turns)
	parsed.summary.ProjectName = filepath.Base(parsed.summary.Cwd)
	if parsed.summary.Cwd == "" {
		parsed.summary.ProjectName = ""
	}
	parsed.summary.SourcePath = path
	if !keepTurns {
		parsed.turns = nil
	}
	return parsed, nil
}

// forEachJSONLine calls fn with each line of a JSON Lines file, of any length.
func forEachJSONLine(r io.Reader, fn func(line []byte)) error {
	br := bufio.NewReaderSize(r, 64*1024)
	for {
		line, err := br.ReadBytes('\n')
		if trimmed := strings.TrimSpace(string(line)); trimmed != "" {
			fn([]byte(trimmed))
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

// contentText is the text of a message content that is a string or a list of blocks. Only text blocks count, so a
// tool call or a tool result has no text.
func contentText(raw json.RawMessage) string {
	if len(raw) == 0 {
		return ""
	}
	var s string
	if json.Unmarshal(raw, &s) == nil {
		return strings.TrimSpace(s)
	}
	var blocks []struct {
		Type string `json:"type"`
		Text string `json:"text"`
	}
	if json.Unmarshal(raw, &blocks) != nil {
		return ""
	}
	var parts []string
	for _, b := range blocks {
		switch b.Type {
		case "text", "input_text", "output_text":
			if t := strings.TrimSpace(b.Text); t != "" {
				parts = append(parts, t)
			}
		}
	}
	return strings.Join(parts, "\n\n")
}

// isInjectedUserText reports whether user-role text is something the CLI added, not what the member typed.
func isInjectedUserText(text string) bool {
	for _, prefix := range injectedPrefixes {
		if strings.HasPrefix(text, prefix) {
			return true
		}
	}
	if m := injectedTagPattern.FindStringSubmatch(text); m != nil && strings.Contains(text, "</"+m[1]+">") {
		return true
	}
	return false
}

// appendTurn adds a message to the conversation, joining an assistant message to the one before it, since the CLIs
// write one assistant reply as several entries around its tool calls.
func appendTurn(turns []cliTurn, t cliTurn) []cliTurn {
	if n := len(turns); n > 0 && t.role == "assistant" && turns[n-1].role == "assistant" {
		turns[n-1].text += "\n\n" + t.text
		if t.timestamp != "" {
			turns[n-1].timestamp = t.timestamp
		}
		return turns
	}
	return append(turns, t)
}

// sessionTitle is a one-line title from a session's first request.
func sessionTitle(text string) string {
	runes := []rune(strings.Join(strings.Fields(text), " "))
	if len(runes) > maxCLISessionTitleRunes {
		return string(runes[:maxCLISessionTitleRunes-1]) + "…"
	}
	return string(runes)
}

func parseCLITime(raw string) time.Time {
	if t, err := time.Parse(time.RFC3339Nano, strings.TrimSpace(raw)); err == nil {
		return t
	}
	return time.Time{}
}

// normalizeCLITime is a CLI timestamp as RFC 3339 in UTC, or empty when it is no timestamp.
func normalizeCLITime(raw string) string {
	t := parseCLITime(raw)
	if t.IsZero() {
		return ""
	}
	return t.UTC().Format(time.RFC3339)
}

type claudeLine struct {
	Type        string `json:"type"`
	SessionID   string `json:"sessionId"`
	Cwd         string `json:"cwd"`
	Timestamp   string `json:"timestamp"`
	IsSidechain bool   `json:"isSidechain"`
	IsMeta      bool   `json:"isMeta"`
	Summary     string `json:"summary"`
	Message     *struct {
		Role    string          `json:"role"`
		Content json.RawMessage `json:"content"`
	} `json:"message"`
}

// parseClaudeSession reads a Claude Code transcript: one JSON entry per line, with the session ID, folder and time
// on each entry, and user and assistant messages whose content is a string or a list of blocks.
func parseClaudeSession(ctx context.Context, r io.Reader, path string) (*parsedCLISession, error) {
	out := &parsedCLISession{summary: model.CLISessionSummary{Provider: "claude"}}
	summaryTitle := ""
	latest := time.Time{}
	err := forEachJSONLine(r, func(raw []byte) {
		var line claudeLine
		if json.Unmarshal(raw, &line) != nil {
			return
		}
		if line.Type == "summary" && summaryTitle == "" {
			summaryTitle = strings.TrimSpace(line.Summary)
		}
		if line.IsSidechain {
			return
		}
		if out.summary.ID == "" && line.SessionID != "" {
			out.summary.ID = line.SessionID
		}
		if out.summary.Cwd == "" && line.Cwd != "" {
			out.summary.Cwd = filepath.Clean(line.Cwd)
		}
		if t := parseCLITime(line.Timestamp); t.After(latest) {
			latest = t
		}
		if line.IsMeta || line.Message == nil || (line.Type != "user" && line.Type != "assistant") {
			return
		}
		text := contentText(line.Message.Content)
		if text == "" || (line.Type == "user" && isInjectedUserText(text)) {
			return
		}
		out.turns = appendTurn(out.turns, cliTurn{role: line.Type, text: text, timestamp: normalizeCLITime(line.Timestamp)})
	})
	if err != nil {
		return nil, err
	}
	if len(out.turns) == 0 {
		return nil, nil
	}
	if out.summary.ID == "" {
		out.summary.ID = strings.TrimSuffix(filepath.Base(path), ".jsonl")
	}
	for _, t := range out.turns {
		if t.role == "user" {
			out.summary.Title = sessionTitle(t.text)
			break
		}
	}
	if out.summary.Title == "" {
		out.summary.Title = sessionTitle(summaryTitle)
	}
	if out.summary.Title == "" {
		out.summary.Title = i18n.T(ctx, "Claude 세션", "Claude Session")
	}
	if !latest.IsZero() {
		out.summary.UpdatedAt = latest.UTC().Format(time.RFC3339)
	}
	return out, nil
}

type codexLine struct {
	Timestamp string          `json:"timestamp"`
	Type      string          `json:"type"`
	Payload   json.RawMessage `json:"payload"`
	// ID and Cwd are set on the first line of rollouts older than the session_meta entry.
	ID  string `json:"id"`
	Cwd string `json:"cwd"`
}

type codexPayload struct {
	Type      string          `json:"type"`
	ID        string          `json:"id"`
	Cwd       string          `json:"cwd"`
	Timestamp string          `json:"timestamp"`
	Role      string          `json:"role"`
	Message   string          `json:"message"`
	Content   json.RawMessage `json:"content"`
}

// parseCodexSession reads a Codex rollout: a session_meta entry with the session's ID and folder, then the
// conversation, both as event messages (user_message, agent_message) and as model input items. The event messages
// hold only what the member and the agent wrote, so they are used when the rollout has them.
func parseCodexSession(ctx context.Context, r io.Reader, path string) (*parsedCLISession, error) {
	out := &parsedCLISession{summary: model.CLISessionSummary{Provider: "codex"}}
	var eventTurns, itemTurns []cliTurn
	latest := time.Time{}
	err := forEachJSONLine(r, func(raw []byte) {
		var line codexLine
		if json.Unmarshal(raw, &line) != nil {
			return
		}
		if t := parseCLITime(line.Timestamp); t.After(latest) {
			latest = t
		}
		var p codexPayload
		if len(line.Payload) > 0 {
			_ = json.Unmarshal(line.Payload, &p)
		}
		ts := normalizeCLITime(line.Timestamp)
		switch {
		case line.Type == "session_meta":
			if out.summary.ID == "" {
				out.summary.ID = p.ID
			}
			if out.summary.Cwd == "" && p.Cwd != "" {
				out.summary.Cwd = filepath.Clean(p.Cwd)
			}
			if t := parseCLITime(p.Timestamp); t.After(latest) {
				latest = t
			}
		case line.Type == "" && line.ID != "":
			if out.summary.ID == "" {
				out.summary.ID = line.ID
			}
			if out.summary.Cwd == "" && line.Cwd != "" {
				out.summary.Cwd = filepath.Clean(line.Cwd)
			}
		case line.Type == "event_msg" && (p.Type == "user_message" || p.Type == "agent_message"):
			text := strings.TrimSpace(p.Message)
			if text == "" {
				return
			}
			role := "assistant"
			if p.Type == "user_message" {
				role = "user"
				if isInjectedUserText(text) {
					return
				}
			}
			eventTurns = appendTurn(eventTurns, cliTurn{role: role, text: text, timestamp: ts})
		case line.Type == "response_item" && p.Type == "message" && (p.Role == "user" || p.Role == "assistant"):
			text := contentText(p.Content)
			if text == "" || (p.Role == "user" && isInjectedUserText(text)) {
				return
			}
			itemTurns = appendTurn(itemTurns, cliTurn{role: p.Role, text: text, timestamp: ts})
		}
	})
	if err != nil {
		return nil, err
	}
	out.turns = eventTurns
	if len(out.turns) == 0 {
		out.turns = itemTurns
	}
	if out.summary.ID == "" || len(out.turns) == 0 {
		return nil, nil
	}
	for _, t := range out.turns {
		if t.role == "user" {
			out.summary.Title = sessionTitle(t.text)
			break
		}
	}
	if out.summary.Title == "" {
		out.summary.Title = i18n.T(ctx, "Codex 세션", "Codex Session")
	}
	if !latest.IsZero() {
		out.summary.UpdatedAt = latest.UTC().Format(time.RFC3339)
	}
	return out, nil
}

// resolveCLISessionSource checks that a session file a request names lies inside root (~/.claude or ~/.codex)
// after links are followed, and is a regular .jsonl file.
func resolveCLISessionSource(root, sourcePath string) (string, error) {
	if !filepath.IsAbs(sourcePath) || filepath.Ext(sourcePath) != ".jsonl" {
		return "", errCLISourceOutside
	}
	realRoot, err := filepath.EvalSymlinks(root)
	if err != nil {
		return "", errCLISessionNotFound
	}
	realSource, err := filepath.EvalSymlinks(filepath.Clean(sourcePath))
	if err != nil {
		return "", errCLISessionNotFound
	}
	if !pathWithinRoot(realSource, realRoot) || filepath.Clean(realSource) == filepath.Clean(realRoot) {
		return "", errCLISourceOutside
	}
	info, err := os.Stat(realSource)
	if err != nil || !info.Mode().IsRegular() {
		return "", errCLISessionNotFound
	}
	return realSource, nil
}

var (
	errCLISourceOutside   = errors.New("session file is outside the CLI's folder")
	errCLISessionNotFound = errors.New("session file not found")
)

// findCLISessionFile finds session sessionID of provider under home: Claude names the file after the session, and
// Codex ends its rollout file name with it.
func findCLISessionFile(home, provider, sessionID string) (string, error) {
	switch provider {
	case "claude":
		matches, _ := filepath.Glob(filepath.Join(home, ".claude", "projects", "*", sessionID+".jsonl"))
		if len(matches) > 0 {
			return matches[0], nil
		}
	case "codex":
		for _, f := range cliSessionFiles(home, "codex") {
			if strings.HasSuffix(strings.TrimSuffix(filepath.Base(f.path), ".jsonl"), sessionID) {
				return f.path, nil
			}
		}
	}
	return "", errCLISessionNotFound
}

// memberCLIHome is the folder Morph runs provider's CLI with for the member: the CLAUDE_CONFIG_DIR or CODEX_HOME
// its turns use, and so the folder that holds the sessions Morph resumes.
func (s *Server) memberCLIHome(memberID, provider string) string {
	return filepath.Join(harness.MemberStateRoot(s.opts.DataRoot, memberID), provider)
}

// claudeProjectDirName is the folder name Claude Code keeps a working folder's sessions under: the path with every
// character but letters and digits turned into "-".
func claudeProjectDirName(cwd string) string {
	return strings.Map(func(r rune) rune {
		if (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') {
			return r
		}
		return '-'
	}, cwd)
}

// adoptCLISession copies an imported session's file into the member's Morph CLI folder, where Morph's Claude or
// Codex turns look for the session to resume. A copy that is already newer, as after Morph continued the session,
// is kept.
func (s *Server) adoptCLISession(memberID, provider, home, source string, parsed *parsedCLISession, cwd string) error {
	cliHome := s.memberCLIHome(memberID, provider)
	var dest string
	switch provider {
	case "claude":
		dirName := claudeProjectDirName(cwd)
		// Claude shortens long folder names in its own way, so the source's folder name is kept when the session
		// ran in the same folder.
		if filepath.Clean(parsed.summary.Cwd) == filepath.Clean(cwd) {
			dirName = filepath.Base(filepath.Dir(source))
		}
		dest = filepath.Join(cliHome, "projects", dirName, parsed.summary.ID+".jsonl")
	case "codex":
		rel, err := filepath.Rel(filepath.Join(home, ".codex", "sessions"), source)
		if err != nil || strings.HasPrefix(rel, "..") {
			rel = filepath.Join("imported", filepath.Base(source))
		}
		dest = filepath.Join(cliHome, "sessions", rel)
	default:
		return fmt.Errorf("unsupported provider %q", provider)
	}
	srcInfo, err := os.Stat(source)
	if err != nil {
		return err
	}
	if destInfo, err := os.Stat(dest); err == nil && !destInfo.ModTime().Before(srcInfo.ModTime()) {
		return nil
	}
	if err := os.MkdirAll(filepath.Dir(dest), 0o700); err != nil {
		return err
	}
	data, err := os.ReadFile(source)
	if err != nil {
		return err
	}
	tmp, err := os.CreateTemp(filepath.Dir(dest), ".import-*.jsonl")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	defer os.Remove(tmpName)
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Chmod(tmpName, 0o600); err != nil {
		return err
	}
	return os.Rename(tmpName, dest)
}

func (s *Server) handleImportCLISession(w http.ResponseWriter, r *http.Request) {
	if !s.cliSessionsAvailable() {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "cli_sessions_not_available"})
		return
	}
	var body struct {
		Provider   string `json:"provider"`
		SessionID  string `json:"sessionId"`
		Cwd        string `json:"cwd"`
		SourcePath string `json:"sourcePath"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	provider := strings.ToLower(strings.TrimSpace(body.Provider))
	if provider != "claude" && provider != "codex" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unsupported_provider"})
		return
	}
	sessionID := strings.TrimSpace(body.SessionID)
	if !cliSessionIDPattern.MatchString(sessionID) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_session_id"})
		return
	}
	cwd := strings.TrimSpace(body.Cwd)
	if !filepath.IsAbs(cwd) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "folder_not_found"})
		return
	}
	cwd = filepath.Clean(cwd)
	if info, err := os.Stat(cwd); err != nil || !info.IsDir() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "folder_not_found"})
		return
	}
	home, err := cliSessionHomeDir()
	if err != nil || strings.TrimSpace(home) == "" {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "home_not_found"})
		return
	}
	home = filepath.Clean(home)
	// The session file a request names comes with its links followed, so home does too: on macOS the temporary
	// folders live under /private behind a link, and the session's folder under ~/.codex/sessions is kept on import.
	if realHome, err := filepath.EvalSymlinks(home); err == nil {
		home = realHome
	}
	var source string
	if sp := strings.TrimSpace(body.SourcePath); sp != "" {
		source, err = resolveCLISessionSource(filepath.Join(home, "."+provider), sp)
	} else {
		source, err = findCLISessionFile(home, provider, sessionID)
	}
	switch {
	case errors.Is(err, errCLISourceOutside):
		writeJSON(w, http.StatusForbidden, map[string]any{"error": "source_outside_cli_home"})
		return
	case err != nil:
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "session_not_found"})
		return
	}
	parsed, err := parseCLISession(r.Context(), provider, source, true)
	if err != nil || parsed == nil {
		writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": "session_unreadable"})
		return
	}
	if parsed.summary.ID != sessionID {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "session_mismatch"})
		return
	}

	memberID := memberFromReq(r)
	proj, existed := s.store.FolderProject(memberID, cwd)
	if !existed {
		fresh := model.Project{
			MemberID:      memberID,
			Name:          filepath.Base(cwd),
			WorkspacePath: cwd,
			DefaultTarget: model.TargetLocal,
		}
		if s.isLocalMacBridge() {
			fresh.RepoURL = folderRepoURL(r.Context(), cwd)
		}
		proj, err = s.store.CreateProject(fresh)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
	}
	// The same session imported again opens the thread it was imported into. A side chat's session is the side chat's
	// own, so importing it makes a thread of it.
	for _, th := range s.store.ListThreads(memberID, proj.ID) {
		if th.ProviderSessions[provider] == sessionID && th.ArchivedAt == "" && !th.IsHiddenChild() {
			writeJSON(w, http.StatusOK, map[string]any{"project": proj, "thread": th, "messages": s.store.ListMessages(th.ID), "existing": true})
			return
		}
	}
	if err := s.adoptCLISession(memberID, provider, home, source, parsed, cwd); err != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": "session_copy_failed", "message": err.Error()})
		return
	}

	threadModel, threadProvider := importedClaudeModel, model.ProviderClaude
	if provider == "codex" {
		threadModel, threadProvider = importedCodexModel, model.ProviderCodex
	}
	th, err := s.createThread(r.Context(), proj, model.Thread{
		ProjectID:        proj.ID,
		MemberID:         memberID,
		Title:            parsed.summary.Title,
		Model:            threadModel,
		Provider:         threadProvider,
		ExecutionTarget:  proj.DefaultTarget,
		ProviderSessions: map[string]string{provider: sessionID},
		TitleStyle:       model.TitleStyleRequest,
	}, "")
	if err != nil {
		writeThreadError(w, err)
		return
	}
	turns := parsed.turns
	if len(turns) > maxImportedTurns {
		turns = turns[len(turns)-maxImportedTurns:]
	}
	messages := make([]model.Message, 0, len(turns))
	now := time.Now().UTC().Format(time.RFC3339)
	for i, t := range turns {
		created := t.timestamp
		if created == "" {
			created = now
		}
		msg := model.Message{
			ID:        th.ID + "-import-" + strconv.Itoa(i+1),
			ThreadID:  th.ID,
			Role:      t.role,
			Content:   t.text,
			Provider:  threadProvider,
			CreatedAt: created,
		}
		saved, err := s.store.AppendMessage(msg)
		if err != nil {
			writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
			return
		}
		messages = append(messages, saved)
	}
	// The messages carry the session's own times; the import itself puts the thread at the top of the list.
	if updated, err := s.store.UpdateThread(th.ID, func(*model.Thread) {}); err == nil {
		th = updated
	}
	writeJSON(w, http.StatusCreated, map[string]any{"project": proj, "thread": th, "messages": messages})
}

// shellQuote quotes a value for a POSIX shell: inside single quotes, with each single quote closed, escaped and
// reopened.
func shellQuote(v string) string {
	return "'" + strings.ReplaceAll(v, "'", `'"'"'`) + "'"
}

// handleCLIHandoff answers the terminal command that resumes the thread's Claude or Codex session in the thread's
// folder, with the CLI folder Morph runs that session with.
func (s *Server) handleCLIHandoff(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	cwd := strings.TrimSpace(th.WorktreePath)
	if cwd == "" {
		cwd = proj.WorkspacePath
	}
	memberID := th.MemberID
	if memberID == "" {
		memberID = memberFromReq(r)
	}
	writeJSON(w, http.StatusOK, map[string]any{"handoff": s.cliHandoff(r.Context(), th, cwd, memberID)})
}

// cliHandoff picks the thread's own provider when it has a Claude or Codex session, else whichever of the two it has.
func (s *Server) cliHandoff(ctx context.Context, th model.Thread, cwd, memberID string) model.CLISessionHandoff {
	order := []string{"claude", "codex"}
	if th.Provider == model.ProviderCodex {
		order = []string{"codex", "claude"}
	}
	for _, provider := range order {
		sessionID := strings.TrimSpace(th.ProviderSessions[provider])
		if sessionID == "" {
			continue
		}
		home := s.memberCLIHome(memberID, provider)
		var command string
		if provider == "claude" {
			prefix := "CLAUDE_CONFIG_DIR=" + shellQuote(home)
			if base := strings.TrimRight(strings.TrimSpace(s.opts.ProxyBaseURL), "/"); base != "" {
				prefix += " ANTHROPIC_BASE_URL=" + shellQuote(base+"/proxy/anthropic") + " ANTHROPIC_AUTH_TOKEN=morphcode-passthrough"
			}
			command = "cd " + shellQuote(cwd) + " && " + prefix + " claude --resume " + shellQuote(sessionID)
		} else {
			command = "cd " + shellQuote(cwd) + " && CODEX_HOME=" + shellQuote(home) + " codex resume " + shellQuote(sessionID)
		}
		return model.CLISessionHandoff{Provider: provider, SessionID: sessionID, Cwd: cwd, Command: command, Available: true}
	}
	handoff := model.CLISessionHandoff{Provider: string(th.Provider), Cwd: cwd}
	switch th.Provider {
	case model.ProviderClaude:
		handoff.Reason = i18n.T(ctx,
			"아직 이 작업의 Claude 세션이 없습니다. 메시지를 한 번 보낸 뒤 다시 시도하세요.",
			"This thread does not have a Claude session yet. Send a message first and try again.",
		)
	case model.ProviderCodex:
		handoff.Reason = i18n.T(ctx,
			"아직 이 작업의 Codex 세션이 없습니다. 메시지를 한 번 보낸 뒤 다시 시도하세요.",
			"This thread does not have a Codex session yet. Send a message first and try again.",
		)
	default:
		handoff.Reason = i18n.T(ctx,
			"터미널 CLI로 이어가기는 Claude 또는 Codex 세션이 있는 작업만 지원합니다.",
			"Continuing in the terminal CLI is only supported for threads with a Claude or Codex session.",
		)
	}
	return handoff
}
