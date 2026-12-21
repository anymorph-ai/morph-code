package memory

import (
	"fmt"
	"math"
	"path/filepath"
	"sort"
	"strings"
	"unicode"
)

const maxPrefetchHints = 3

var prefetchStopWords = map[string]bool{
	// Common English stopwords
	"the": true, "and": true, "for": true, "that": true, "this": true, "with": true, "from": true,
	"have": true, "has": true, "had": true, "are": true, "was": true, "were": true, "will": true,
	"would": true, "could": true, "should": true, "can": true, "not": true, "but": true, "what": true,
	"when": true, "where": true, "which": true, "who": true, "how": true, "why": true, "please": true,
	"help": true, "need": true, "want": true, "make": true, "also": true, "into": true, "about": true,
	"just": true, "like": true, "some": true, "more": true, "than": true, "then": true, "them": true,
	"they": true, "their": true, "your": true, "you": true, "our": true, "all": true, "any": true,
	"check": true, "look": true, "show": true, "tell": true, "update": true, "fix": true,
	// Common Korean stopwords / filler
	"그리고": true, "하지만": true, "그런데": true, "그래서": true, "어떻게": true, "무엇": true,
	"해줘": true, "해주세요": true, "알려줘": true, "확인해줘": true, "부탁": true, "지금": true,
	"여기": true, "저기": true, "이거": true, "그거": true, "에서": true, "으로": true, "하는": true,
}

type prefetchCandidate struct {
	layer   string // "team" or "personal"
	id      string
	title   string
	content string
	score   float64
}

// BuildTurnPrefetchHints extracts concise search terms from userPrompt and mentionedPaths basenames,
// queries the local FTS5 index, deduplicates, picks the top 3 matches, and formats a compact
// <turn_context><memory_hints>...</memory_hints></turn_context> block capped at maxTokens (default 350).
func BuildTurnPrefetchHints(
	personal *Store,
	repoKey string,
	mode ThreadMemoryMode,
	userPrompt string,
	mentionedPaths []string,
	maxTokens int,
) string {
	mode = NormalizeThreadMemoryMode(string(mode))
	if mode == MemoryModeOff || personal == nil {
		return ""
	}
	if maxTokens <= 0 || maxTokens > MaxPrefetchTokens {
		maxTokens = MaxPrefetchTokens
	}
	repoKey = strings.TrimSpace(repoKey)

	terms := extractPrefetchTerms(StripMemoryTags(userPrompt), mentionedPaths)
	if len(terms) == 0 {
		return ""
	}
	query := strings.Join(terms, " ")

	var candidates []prefetchCandidate

	if pcfg, err := personal.LoadConfig(); err == nil && pcfg.Enabled {
		scope := Scope("")
		searchRepo := repoKey
		if repoKey != "" && pcfg.IsRepoExcluded(repoKey) {
			scope = ScopeGlobal
			searchRepo = ""
		}
		if hits, err := personal.SearchItems(query, scope, searchRepo, "", false, 6); err == nil {
			for _, h := range hits {
				if h.Item == nil || h.Item.Status != StatusActive {
					continue
				}
				candidates = append(candidates, prefetchCandidate{
					layer:   "personal",
					id:      h.Item.ID,
					title:   strings.TrimSpace(h.Item.Title),
					content: oneLineCompact(h.Item.Content),
					score:   h.Score,
				})
			}
		}
	}

	if len(candidates) == 0 {
		return ""
	}

	// Sort descending by score; prefer team on ties.
	sort.Slice(candidates, func(i, j int) bool {
		if math.Abs(candidates[i].score-candidates[j].score) > 1e-9 {
			return candidates[i].score > candidates[j].score
		}
		if candidates[i].layer != candidates[j].layer {
			return candidates[i].layer == "team"
		}
		return candidates[i].id < candidates[j].id
	})

	// Deduplicate by ID and normalized title+content (preferring team over personal when identical).
	seenID := make(map[string]bool, len(candidates))
	seenBody := make(map[string]int, len(candidates))
	deduped := make([]prefetchCandidate, 0, len(candidates))
	for _, c := range candidates {
		if c.id == "" || seenID[c.id] {
			continue
		}
		bodyKey := strings.ToLower(c.title + "\x00" + c.content)
		if idx, dup := seenBody[bodyKey]; dup {
			if deduped[idx].layer == "personal" && c.layer == "team" {
				deduped[idx] = c
				seenID[c.id] = true
			}
			continue
		}
		seenID[c.id] = true
		seenBody[bodyKey] = len(deduped)
		deduped = append(deduped, c)
	}

	if len(deduped) > maxPrefetchHints {
		deduped = deduped[:maxPrefetchHints]
	}

	const (
		openWrap  = "<turn_context>\n<memory_hints>\n"
		closeWrap = "\n</memory_hints>\n</turn_context>"
	)
	wrapTokens := EstimateTokens(openWrap + closeWrap)
	avail := maxTokens - wrapTokens
	if avail <= 0 {
		return ""
	}

	var lines []string
	used := 0
	for _, c := range deduped {
		title, _ := RedactSecrets(c.title)
		snippet, _ := RedactSecrets(c.content)
		line := formatPrefetchLine(c.layer, c.id, title, truncateRunes(snippet, 180))
		cost := EstimateTokens(line + "\n")
		if used+cost > avail {
			// Retry with a tighter snippet so useful hints still fit cleanly.
			line = formatPrefetchLine(c.layer, c.id, title, truncateRunes(snippet, 80))
			cost = EstimateTokens(line + "\n")
			if used+cost > avail {
				shortLine := fmt.Sprintf("- [%s] `%s` **%s**", c.layer, c.id, title)
				shortCost := EstimateTokens(shortLine + "\n")
				if used+shortCost > avail {
					continue
				}
				line = shortLine
				cost = shortCost
			}
		}
		lines = append(lines, line)
		used += cost
	}
	if len(lines) == 0 {
		return ""
	}

	out := openWrap + strings.Join(lines, "\n") + closeWrap
	// Guard final EstimateTokens against rune-rounding boundary shifts.
	for len(lines) > 0 && EstimateTokens(out) > maxTokens {
		lines = lines[:len(lines)-1]
		if len(lines) == 0 {
			return ""
		}
		out = openWrap + strings.Join(lines, "\n") + closeWrap
	}
	return out
}

func formatPrefetchLine(layer, id, title, snippet string) string {
	if snippet == "" {
		return fmt.Sprintf("- [%s] `%s` **%s**", layer, id, title)
	}
	return fmt.Sprintf("- [%s] `%s` **%s**: %s", layer, id, title, snippet)
}

func extractPrefetchTerms(prompt string, mentionedPaths []string) []string {
	seen := make(map[string]bool)
	var out []string
	add := func(tok string) {
		tok = strings.ToLower(strings.Trim(tok, "-_"))
		if tok == "" || seen[tok] || prefetchStopWords[tok] {
			return
		}
		if len([]rune(tok)) < 2 {
			return
		}
		seen[tok] = true
		out = append(out, tok)
	}

	// Prioritize basenames of explicitly mentioned paths first.
	for _, p := range mentionedPaths {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		base := filepath.Base(p)
		if base == "" || base == "." || base == "/" {
			continue
		}
		stem := strings.TrimSuffix(base, filepath.Ext(base))
		if stem != "" {
			add(stem)
		}
		if len(out) >= 4 {
			break
		}
	}

	var cur strings.Builder
	flush := func() {
		if cur.Len() > 0 {
			add(cur.String())
			cur.Reset()
		}
	}
	for _, r := range prompt {
		if unicode.IsLetter(r) || unicode.IsDigit(r) || r == '_' || r == '-' {
			cur.WriteRune(r)
		} else {
			flush()
			if len(out) >= 8 {
				break
			}
		}
	}
	if len(out) < 8 {
		flush()
	}
	if len(out) > 8 {
		out = out[:8]
	}
	return out
}
