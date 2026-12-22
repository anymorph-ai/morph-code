package memory

import (
	"math"
	"regexp"
	"strings"
	"unicode/utf8"
)

const (
	// Hard token ceilings enforced at write time (prevents silent truncation on read).
	MaxGlobalSummaryTokens        = 900
	MaxProjectSummaryTokens       = 1400
	MaxGlobalMemoryTokens         = 3500
	MaxProjectMemoryTokens        = 5000
	MaxInjectedTokens             = 2500
	MaxDualInjectedTokens         = 3600
	MaxPrefetchTokens             = 350
	MaxOrgSummaryTokens           = 700
	MaxSharedProjectSummaryTokens = 1100

	// Soft targets passed to Phase 2 consolidation (~12% headroom below hard caps).
	TargetGlobalSummaryTokens  = 800
	TargetProjectSummaryTokens = 1250

	MemoryTagOpen       = "<morph_memory>"
	MemoryTagClose      = "</morph_memory>"
	TurnContextTagOpen  = "<turn_context>"
	TurnContextTagClose = "</turn_context>"
)

var (
	morphMemoryBlockRe        = regexp.MustCompile(`(?s)<morph_memory(?:\s[^>]*)?>.*?</morph_memory>`)
	morphMemoryOpenUnclosedRe = regexp.MustCompile(`(?s)<morph_memory(?:\s[^>]*)?>.*$`)
	turnContextBlockRe        = regexp.MustCompile(`(?s)<turn_context(?:\s[^>]*)?>.*?</turn_context>`)
	turnContextOpenUnclosedRe = regexp.MustCompile(`(?s)<turn_context(?:\s[^>]*)?>.*$`)
)

// EstimateTokens estimates token count for mixed Korean/English text using ceil(runeCount / 2.8).
func EstimateTokens(text string) int {
	n := utf8.RuneCountInString(text)
	if n == 0 {
		return 0
	}
	return int(math.Ceil(float64(n) / 2.8))
}

// WrapMemoryInjection wraps pre-rendered memory summary markdown in <morph_memory> tags.
func WrapMemoryInjection(body string) string {
	body = strings.TrimSpace(body)
	if body == "" {
		return ""
	}
	return MemoryTagOpen + "\n" + body + "\n" + MemoryTagClose
}

// StripMemoryTags removes <morph_memory>...</morph_memory> (including attributes such as version="2")
// and <turn_context>...</turn_context> blocks from prompts or transcripts to prevent extraction feedback loops.
func StripMemoryTags(text string) string {
	out := stripTagRegex(text, morphMemoryBlockRe, morphMemoryOpenUnclosedRe)
	out = stripTagRegex(out, turnContextBlockRe, turnContextOpenUnclosedRe)
	return strings.TrimSpace(out)
}

func stripTagRegex(text string, blockRe, unclosedRe *regexp.Regexp) string {
	out := text
	for {
		loc := blockRe.FindStringIndex(out)
		if loc == nil {
			break
		}
		before := strings.TrimRight(out[:loc[0]], " \t\r\n")
		after := strings.TrimLeft(out[loc[1]:], " \t\r\n")
		switch {
		case before == "":
			out = after
		case after == "":
			out = before
		default:
			out = before + "\n\n" + after
		}
	}
	if loc := unclosedRe.FindStringIndex(out); loc != nil {
		out = strings.TrimSpace(out[:loc[0]])
	}
	return out
}
