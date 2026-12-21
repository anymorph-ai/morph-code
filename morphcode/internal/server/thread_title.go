package server

import (
	"context"
	"log"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

var (
	// linearIssueURLRe matches Linear issue URLs such as https://linear.app/acme/issue/ENG-1234/...
	linearIssueURLRe = regexp.MustCompile(`(?i)linear\.app/[a-z0-9_-]+/issue/([a-z]{2,10}-\d{1,6})(?:[^a-z0-9]|$)`)
	// issueKeyTokenRe matches issue keys such as ENG-7359 or PRD-456 with at least two digits to avoid HTTP-2 / UTF-8.
	issueKeyTokenRe = regexp.MustCompile(`([A-Z]{2,10})-(\d{2,6})`)
)

// nonIssueKeyPrefixes are common technical standards, protocols, or error prefixes that share the ABC-123 shape.
var nonIssueKeyPrefixes = map[string]bool{
	"AES": true, "ANSI": true, "ARM": true, "ASCII": true, "BASE": true,
	"CLAUDE": true, "CODE": true, "CVE": true, "CWE": true, "DDR": true,
	"ECMA": true, "ERR": true, "EXIT": true, "GPT": true, "HTTP": true,
	"HTTPS": true, "IEEE": true, "IOS": true, "IP": true, "ISO": true,
	"JPEG": true, "JSR": true, "LINE": true, "MACOS": true, "MD": true,
	"MPEG": true, "NODE": true, "PEP": true, "PKCS": true, "PORT": true,
	"RFC": true, "RSA": true, "SHA": true, "SIZE": true, "SSL": true,
	"TCP": true, "TLS": true, "UDP": true, "UTF": true, "WIN": true,
	"XCODE": true,
}

func isASCIIWordOrDash(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '-'
}

func isASCIIWord(b byte) bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_'
}

// extractIssueKeys returns unique issue keys mentioned in text in order of appearance.
// Explicit Linear issue URLs are accepted even with 1-digit numbers; bare tokens require 2-6 digits and filter
// common technical prefixes like UTF-16, SHA-256, ISO-8601, RFC-3339.
func extractIssueKeys(text string) []string {
	if strings.TrimSpace(text) == "" {
		return nil
	}
	var out []string
	seen := map[string]bool{}
	add := func(key string) {
		key = strings.ToUpper(strings.TrimSpace(key))
		if key == "" || seen[key] {
			return
		}
		seen[key] = true
		out = append(out, key)
	}
	for _, m := range linearIssueURLRe.FindAllStringSubmatch(text, -1) {
		if len(m) >= 2 {
			add(m[1])
		}
	}
	for _, loc := range issueKeyTokenRe.FindAllStringSubmatchIndex(text, -1) {
		start, end := loc[0], loc[1]
		if start > 0 && isASCIIWordOrDash(text[start-1]) {
			continue
		}
		if end < len(text) {
			if isASCIIWord(text[end]) {
				continue
			}
			// Reject multi-segment numeric codes such as ABC-123-456.
			if text[end] == '-' && end+1 < len(text) && text[end+1] >= '0' && text[end+1] <= '9' {
				continue
			}
		}
		prefix := text[loc[2]:loc[3]]
		if nonIssueKeyPrefixes[prefix] {
			continue
		}
		add(text[start:end])
	}
	return out
}

func titleHasIssueKey(title, key string) bool {
	key = strings.ToUpper(strings.TrimSpace(key))
	if key == "" || strings.TrimSpace(title) == "" {
		return false
	}
	upper := strings.ToUpper(title)
	for offset := 0; offset < len(upper); {
		idx := strings.Index(upper[offset:], key)
		if idx < 0 {
			return false
		}
		start := offset + idx
		end := start + len(key)
		leftOK := start == 0 || !isASCIIWord(upper[start-1])
		rightOK := end == len(upper) || !isASCIIWord(upper[end])
		if leftOK && rightOK {
			return true
		}
		offset = start + len(key)
	}
	return false
}

func textHasIssueKey(text, key string) bool {
	key = strings.ToUpper(strings.TrimSpace(key))
	if key == "" {
		return false
	}
	return slices.Contains(extractIssueKeys(text), key)
}

func isLinearToolBlock(b model.TurnBlock) bool {
	return strings.Contains(strings.ToLower(b.ToolName), "linear") ||
		strings.Contains(strings.ToLower(b.ToolProvider), "linear")
}

func extractBlockIssueKeys(blocks []model.TurnBlock, linearOnly bool) []string {
	var out []string
	seen := map[string]bool{}
	addAll := func(text string) {
		for _, k := range extractIssueKeys(text) {
			if !seen[k] {
				seen[k] = true
				out = append(out, k)
			}
		}
	}
	for _, b := range blocks {
		if linearOnly && !isLinearToolBlock(b) {
			continue
		}
		addAll(b.Title)
		addAll(b.Content)
		addAll(b.Stdout)
		addAll(b.Command)
	}
	return out
}

// extractTurnIssueKey picks the most relevant issue key introduced during a turn, preferring Linear tool outputs,
// then newly linked issues, then keys mentioned in the assistant reply or user request.
func extractTurnIssueKey(request, reply string, blocks []model.TurnBlock, linked []model.ThreadLinkedIssue) string {
	if keys := extractBlockIssueKeys(blocks, true); len(keys) > 0 {
		return keys[len(keys)-1]
	}
	if len(linked) > 0 {
		for i := len(linked) - 1; i >= 0; i-- {
			if k := strings.ToUpper(strings.TrimSpace(linked[i].Key)); k != "" {
				return k
			}
		}
	}
	if keys := extractIssueKeys(reply); len(keys) > 0 {
		return keys[len(keys)-1]
	}
	if keys := extractIssueKeys(request); len(keys) > 0 {
		return keys[len(keys)-1]
	}
	if keys := extractBlockIssueKeys(blocks, false); len(keys) > 0 {
		return keys[len(keys)-1]
	}
	return ""
}

func latestIssueKeyFromThread(th model.Thread, msgs []model.Message) string {
	if len(th.LinkedIssues) > 0 {
		for i := len(th.LinkedIssues) - 1; i >= 0; i-- {
			if k := strings.ToUpper(strings.TrimSpace(th.LinkedIssues[i].Key)); k != "" {
				return k
			}
		}
	}
	for i := len(msgs) - 1; i >= 0; i-- {
		m := msgs[i]
		if keys := extractBlockIssueKeys(m.Blocks, true); len(keys) > 0 {
			return keys[len(keys)-1]
		}
		if m.Compaction != nil && strings.TrimSpace(m.Compaction.Summary) != "" {
			if keys := extractIssueKeys(m.Compaction.Summary); len(keys) > 0 {
				return keys[len(keys)-1]
			}
		}
		if keys := extractIssueKeys(m.Content); len(keys) > 0 {
			return keys[len(keys)-1]
		}
		if keys := extractBlockIssueKeys(m.Blocks, false); len(keys) > 0 {
			return keys[len(keys)-1]
		}
	}
	return ""
}

func timelineHasCompaction(blocks []model.TurnBlock) bool {
	for _, b := range blocks {
		if b.Kind == model.BlockCompaction {
			return true
		}
	}
	return false
}

func clipRunes(s string, max int) string {
	s = strings.TrimSpace(s)
	if max <= 0 {
		return ""
	}
	runes := []rune(s)
	if len(runes) <= max {
		return s
	}
	return strings.TrimRightFunc(string(runes[:max]), unicode.IsSpace) + "..."
}

// buildThreadTitleContext summarizes a thread for mid-conversation title refreshes and explicit title regeneration.
// It prioritizes the active issue key, latest compaction summary, recent turns, and the opening user request so
// the most current context fits comfortably within the title model's 2000-rune request budget. A title format with
// no place for an issue key (takesIssueKey false) gets no active issue line.
func buildThreadTitleContext(th model.Thread, msgs []model.Message, activeIssueKey string, takesIssueKey bool) (string, string) {
	issueKey := ""
	if takesIssueKey {
		issueKey = strings.ToUpper(strings.TrimSpace(activeIssueKey))
		if issueKey == "" {
			issueKey = latestIssueKeyFromThread(th, msgs)
		}
	}

	var firstUser string
	var firstUserIdx = -1
	var compactSummary string
	var lastCompactIdx = -1
	for i, m := range msgs {
		if m.Role == "user" && firstUser == "" {
			if c := strings.TrimSpace(m.Content); c != "" {
				firstUser = c
				firstUserIdx = i
			}
		}
		if m.Compaction != nil {
			lastCompactIdx = i
			if s := strings.TrimSpace(m.Compaction.Summary); s != "" {
				compactSummary = s
			}
		}
	}

	// Collect recent user/assistant messages (preferring messages after the latest compaction when present).
	type turnLine struct {
		idx  int
		role string
		text string
	}
	var allTurns []turnLine
	var postCompact []turnLine
	for i, m := range msgs {
		if m.Role != "user" && m.Role != "assistant" {
			continue
		}
		c := strings.TrimSpace(m.Content)
		if c == "" {
			continue
		}
		entry := turnLine{idx: i, role: m.Role, text: c}
		allTurns = append(allTurns, entry)
		if lastCompactIdx >= 0 && i > lastCompactIdx {
			postCompact = append(postCompact, entry)
		}
	}

	recent := postCompact
	if len(recent) == 0 {
		recent = allTurns
	}
	const maxRecentTurns = 4
	if len(recent) > maxRecentTurns {
		recent = recent[len(recent)-maxRecentTurns:]
	}

	var sections []string
	if issueKey != "" {
		sections = append(sections, "Active issue: "+issueKey)
	}
	if compactSummary != "" {
		sections = append(sections, "Compacted summary:\n"+clipRunes(compactSummary, 650))
	}
	firstIncluded := false
	for _, entry := range recent {
		if entry.idx == firstUserIdx {
			firstIncluded = true
		}
	}
	if firstUser != "" && !firstIncluded {
		sections = append(sections, "Initial request: "+clipRunes(firstUser, 220))
	}
	if len(recent) > 0 {
		var lines []string
		for i, entry := range recent {
			limit := 240
			if compactSummary == "" {
				isLatest := i == len(recent)-1
				if len(recent) <= 2 {
					if entry.role == "assistant" {
						limit = 500
					} else {
						limit = 300
					}
				} else if isLatest && entry.role == "assistant" {
					limit = 400
				}
			}
			lines = append(lines, entry.role+": "+clipRunes(entry.text, limit))
		}
		sections = append(sections, strings.Join(lines, "\n"))
	}

	source := strings.Join(sections, "\n\n")
	if source == "" {
		source = strings.TrimSpace(th.Title)
	}
	return source, firstUser
}

// maybeRefreshTitleAfterTurn refreshes a thread's title in the background after its first reply (to refine vague or
// URL-only initial titles once the reply reveals the concrete subject), or when a turn introduced a new issue key
// not yet in the title, ran native compaction, or reset context after plan approval. Ordinary follow-up turns
// leave the existing title alone, and so does every turn when the member turned title auto-refresh off. A new issue
// key does not count for a title format with no place for one.
func (s *Server) maybeRefreshTitleAfterTurn(th model.Thread, memberID, request, reply, promptTitle string, steps []model.TurnBlock, isFirstTurn, clearedContext bool, namingDone <-chan struct{}) {
	if s.opts.Titler == nil || th.TitleLocked || th.TitleStyle == model.TitleStyleRequest || s.isReportThread(th.ID) || !s.titleAutoRefreshEnabled(memberID) {
		return
	}
	compacted := timelineHasCompaction(steps) || clearedContext
	issueKey := ""
	newIssue := false
	if harness.TitleTakesIssueKey(th.TitleStyle, th.TitleFormat) {
		issueKey = extractTurnIssueKey(request, reply, steps, th.LinkedIssues)
		newIssue = issueKey != "" && !titleHasIssueKey(th.Title, issueKey)
	}
	firstTurnRefine := isFirstTurn && strings.TrimSpace(reply) != ""
	if !compacted && !newIssue && !firstTurnRefine {
		return
	}
	keepCurrentIfAccurate := firstTurnRefine && !compacted && !newIssue
	go s.refreshThreadTitleWithOptions(th.ID, memberID, issueKey, keepCurrentIfAccurate, promptTitle, namingDone)
}

// titleAutoRefreshEnabled reports whether the member lets threads be retitled on their own mid-conversation. It is
// on until the member turns it off in settings.
func (s *Server) titleAutoRefreshEnabled(memberID string) bool {
	on := s.LoadHarnessSettings(memberID, "").TitleAutoRefresh
	return on == nil || *on
}

// leadingIssueKeyRe matches an issue key that opens a title, with its brackets and a separator after it.
var leadingIssueKeyRe = regexp.MustCompile(`^[\[(]?([A-Z][A-Z0-9]{1,9})-(\d{1,6})[\])]?(?:\s*[:|·–—-])?\s*`)

// stripLeadingIssueKey takes an issue key off the start of a title, for a title format with no place for one. A
// technical prefix such as SHA-256 stays. A title that is only an issue key becomes empty.
func stripLeadingIssueKey(title string) string {
	title = strings.TrimSpace(title)
	m := leadingIssueKeyRe.FindStringSubmatch(title)
	if m == nil || nonIssueKeyPrefixes[m[1]] {
		return title
	}
	rest := title[len(m[0]):]
	if rest != "" && isASCIIWordOrDash(title[len(m[0])-1]) {
		// The key runs on into a word, such as ENG-12abc: not a key.
		return title
	}
	return strings.TrimSpace(rest)
}

// refreshThreadTitle asks the title model to re-name an existing thread from its latest context and broadcasts the
// new title unless the member manually renamed the thread meanwhile or turned title auto-refresh off. A title format
// with no place for an issue key gets no active issue, is asked to leave keys out, and loses one the model still
// put first.
func (s *Server) refreshThreadTitle(threadID, memberID, activeIssueKey string) {
	s.refreshThreadTitleWithOptions(threadID, memberID, activeIssueKey, false, "", nil)
}

func (s *Server) refreshThreadTitleWithOptions(threadID, memberID, activeIssueKey string, keepCurrentIfAccurate bool, promptTitle string, namingDone <-chan struct{}) {
	if s.opts.Titler == nil {
		return
	}
	if namingDone != nil {
		timer := time.NewTimer(3 * time.Second)
		select {
		case <-namingDone:
			timer.Stop()
		case <-timer.C:
		}
	}
	th, err := s.store.GetThread(threadID)
	if err != nil || th.TitleLocked || th.TitleStyle == model.TitleStyleRequest || s.isReportThread(threadID) {
		return
	}
	if strings.TrimSpace(memberID) == "" {
		memberID = th.MemberID
	}
	if !s.titleAutoRefreshEnabled(memberID) {
		return
	}
	takesIssueKey := harness.TitleTakesIssueKey(th.TitleStyle, th.TitleFormat)
	msgs := s.store.ListMessages(threadID)
	source, firstUser := buildThreadTitleContext(th, msgs, activeIssueKey, takesIssueKey)
	if strings.TrimSpace(source) == "" {
		return
	}
	currentTitle := ""
	if keepCurrentIfAccurate {
		cur := strings.TrimSpace(th.Title)
		firstPromptTitle := ""
		if firstUser != "" {
			firstPromptTitle = titleFromPrompt(firstUser)
		}
		if cur != "" && cur != promptTitle && cur != firstPromptTitle && !isUntitledThreadTitle(cur) && !isForkDefaultTitle(cur) {
			currentTitle = cur
		}
	}
	ctx, cancel := context.WithTimeout(s.langContext(memberID), 60*time.Second)
	defer cancel()
	serviceURL, serviceToken, err := s.morphTextService(memberID, threadID)
	title := ""
	if err == nil {
		title, err = s.opts.Titler.GenerateTitle(ctx, harness.TitleRequest{
			MemberID:      memberID,
			ThreadID:      threadID,
			Request:       source,
			Style:         th.TitleStyle,
			Format:        th.TitleFormat,
			OmitIssueKeys: !takesIssueKey,
			CurrentTitle:  currentTitle,
			ServiceURL:    serviceURL,
			ServiceToken:  serviceToken,
		})
	}
	if err != nil {
		log.Printf("morphcode: refresh thread title %s: %v", threadID, err)
		return
	}
	title = strings.TrimSpace(title)
	if !takesIssueKey {
		title = stripLeadingIssueKey(title)
	}
	if title == "" {
		return
	}
	changed := false
	updated, err := s.store.MarkThread(threadID, func(t *model.Thread) {
		if t.TitleLocked || t.TitleStyle == model.TitleStyleRequest || t.Title == title {
			return
		}
		t.Title = title
		changed = true
	})
	if err != nil || !changed {
		return
	}
	s.broadcast(model.StreamEvent{Type: "title", ThreadID: threadID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
}

// renameThreadByAgent applies a title the thread's agent chose (built-in `rename_thread` tool or its `morph-worker`
// MCP copy) the way a member's manual rename does: the title is locked against automatic refresh and every client
// receives a "title" event.
func (s *Server) renameThreadByAgent(threadID, title string) (model.Thread, error) {
	normalized, err := agent.NormalizeThreadTitle(title)
	if err != nil {
		return model.Thread{}, err
	}
	changed := false
	updated, err := s.store.MarkThread(threadID, func(t *model.Thread) {
		changed = t.Title != normalized || !t.TitleLocked
		t.Title = normalized
		t.TitleLocked = true
		t.PendingTitleRefine = false
	})
	if err != nil {
		return model.Thread{}, err
	}
	if changed {
		s.broadcast(model.StreamEvent{Type: "title", ThreadID: threadID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
	}
	return updated, nil
}

// turnRenameThread binds renameThreadByAgent to one thread for a turn's tools.
func (s *Server) turnRenameThread(threadID string) func(context.Context, string) (string, error) {
	return func(_ context.Context, title string) (string, error) {
		updated, err := s.renameThreadByAgent(threadID, title)
		if err != nil {
			return "", err
		}
		return updated.Title, nil
	}
}
