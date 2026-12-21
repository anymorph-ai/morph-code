package model

import (
	"fmt"
	"net/url"
	"regexp"
	"strings"
	"unicode/utf8"
)

// PortableHandoffVersion is the schema version of a PortableHandoff bundle.
const PortableHandoffVersion = 1

// MaxHandoffMarkdownBytes bounds the Markdown summary of a handoff.
const MaxHandoffMarkdownBytes = 16 * 1024

// MaxHandoffDeepLinkLen bounds the full morph://code/new deep link.
const MaxHandoffDeepLinkLen = 2048

// MaxHandoffDeepLinkPromptRunes bounds the prompt excerpt carried in a deep link before URL encoding.
const MaxHandoffDeepLinkPromptRunes = 1200

// HandoffMessage is one recent conversation message carried in a handoff.
type HandoffMessage struct {
	Role      string `json:"role"`
	Text      string `json:"text"`
	CreatedAt string `json:"createdAt,omitempty"`
}

// PortableHandoff is a redacted, self-contained summary of a thread that another thread, app or person can pick up.
type PortableHandoff struct {
	Version           int              `json:"version"`
	SourceThreadID    string           `json:"sourceThreadId,omitempty"`
	SourceTitle       string           `json:"sourceTitle"`
	SourceProjectID   string           `json:"sourceProjectId,omitempty"`
	SourceProjectName string           `json:"sourceProjectName,omitempty"`
	SourceModel       string           `json:"sourceModel,omitempty"`
	SourceBranch      string           `json:"sourceBranch,omitempty"`
	GoalText          string           `json:"goalText,omitempty"`
	GoalStatus        string           `json:"goalStatus,omitempty"`
	Note              string           `json:"note,omitempty"`
	ChangedFiles      []string         `json:"changedFiles,omitempty"`
	RecentMessages    []HandoffMessage `json:"recentMessages"`
	SummaryMarkdown   string           `json:"summaryMarkdown"`
	DeepLinkURL       string           `json:"deepLinkUrl"`
	CreatedAt         string           `json:"createdAt"`
}

const redactedMarker = "[REDACTED]"

var (
	handoffPEMRe        = regexp.MustCompile(`-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----`)
	handoffAuthBearerRe = regexp.MustCompile(`(?i)(authorization\s*:\s*bearer\s+)([^\s"']+)`)
	handoffBearerRe     = regexp.MustCompile(`(?i)\b(bearer\s+)[A-Za-z0-9._~+/=-]{16,}`)
	handoffTokenRes     = []*regexp.Regexp{
		regexp.MustCompile(`sk-ant-[A-Za-z0-9_-]{12,}`),
		regexp.MustCompile(`sk-proj-[A-Za-z0-9_-]{12,}`),
		regexp.MustCompile(`sk-[A-Za-z0-9_-]{20,}`),
		regexp.MustCompile(`gh[pousr]_[A-Za-z0-9_]{20,}`),
		regexp.MustCompile(`github_pat_[A-Za-z0-9_]{20,}`),
		regexp.MustCompile(`lin_api_[A-Za-z0-9_-]{16,}`),
		regexp.MustCompile(`xox[baprs]-[A-Za-z0-9-]{16,}`),
		regexp.MustCompile(`AIza[0-9A-Za-z_-]{35}`),
		regexp.MustCompile(`AKIA[0-9A-Z]{16}`),
		regexp.MustCompile(`morph_sess_v1\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+`),
		regexp.MustCompile(`vt_[A-Za-z0-9_-]{16,}`),
	}
	handoffKVRe = regexp.MustCompile(`(?i)((?:^|[^A-Za-z0-9_]|[A-Za-z0-9_]*_)(?:password|passwd|secret|api[_-]?key|access[_-]?token|refresh[_-]?token|private[_-]?key))(["']?\s*[:=]\s*)(["']?)([^\s"',;]{6,})(["']?)`)
)

func isSecretPointerOrRedacted(value string) bool {
	return strings.HasPrefix(value, "op://") || strings.HasPrefix(value, "${") || value == redactedMarker
}

// RedactHandoffSecrets replaces plaintext secrets (private keys, bearer tokens, known API token formats and
// password-like assignments) with [REDACTED]. Secret references such as op:// and ${VAR} are pointers, not values,
// and are kept.
func RedactHandoffSecrets(input string) string {
	if input == "" {
		return input
	}
	out := handoffPEMRe.ReplaceAllString(input, redactedMarker)
	out = handoffAuthBearerRe.ReplaceAllStringFunc(out, func(m string) string {
		sub := handoffAuthBearerRe.FindStringSubmatch(m)
		if isSecretPointerOrRedacted(sub[2]) {
			return m
		}
		return sub[1] + redactedMarker
	})
	out = handoffBearerRe.ReplaceAllStringFunc(out, func(m string) string {
		sub := handoffBearerRe.FindStringSubmatch(m)
		if strings.HasSuffix(m, redactedMarker) {
			return m
		}
		return sub[1] + redactedMarker
	})
	for _, re := range handoffTokenRes {
		out = re.ReplaceAllString(out, redactedMarker)
	}
	out = handoffKVRe.ReplaceAllStringFunc(out, func(m string) string {
		sub := handoffKVRe.FindStringSubmatch(m)
		if isSecretPointerOrRedacted(sub[4]) {
			return m
		}
		return sub[1] + sub[2] + sub[3] + redactedMarker + sub[5]
	})
	return out
}

// BuildNewThreadDeepLink builds a morph://code/new link that opens a prefilled, unsent new thread. It never carries
// an auto-send or auto-start flag. The prompt is cut on a rune boundary so the link stays within MaxHandoffDeepLinkLen.
func BuildNewThreadDeepLink(project, title, modelID, effort, envMode, branch, prompt string) string {
	base := url.Values{}
	set := func(key, value string) {
		if v := strings.TrimSpace(value); v != "" {
			base.Set(key, v)
		}
	}
	set("project", project)
	set("title", title)
	set("model", modelID)
	set("effort", effort)
	set("envMode", envMode)
	set("branch", branch)
	build := func(p string) string {
		v := url.Values{}
		for k, vals := range base {
			v[k] = vals
		}
		if p != "" {
			v.Set("prompt", p)
		}
		q := v.Encode()
		if q == "" {
			return "morph://code/new"
		}
		return "morph://code/new?" + q
	}
	runes := []rune(strings.TrimSpace(prompt))
	if len(runes) > MaxHandoffDeepLinkPromptRunes {
		runes = runes[:MaxHandoffDeepLinkPromptRunes]
	}
	if link := build(string(runes)); len(link) <= MaxHandoffDeepLinkLen {
		return link
	}
	// Largest rune prefix whose encoded link fits.
	lo, hi := 0, len(runes)
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if len(build(string(runes[:mid]))) <= MaxHandoffDeepLinkLen {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return build(string(runes[:lo]))
}

// FormatHandoffMarkdown renders a concise, redacted Markdown handoff document bounded to MaxHandoffMarkdownBytes.
func FormatHandoffMarkdown(h PortableHandoff) string {
	var b strings.Builder
	title := strings.TrimSpace(h.SourceTitle)
	if title == "" {
		title = "Untitled thread"
	}
	fmt.Fprintf(&b, "# Handoff: %s\n\n", oneLine(title))
	meta := [][2]string{
		{"Project", firstNonEmpty(h.SourceProjectName, h.SourceProjectID)},
		{"Branch", h.SourceBranch},
		{"Model", h.SourceModel},
		{"Goal", h.GoalText},
		{"Goal status", h.GoalStatus},
	}
	wroteMeta := false
	for _, m := range meta {
		if v := strings.TrimSpace(m[1]); v != "" {
			fmt.Fprintf(&b, "- **%s:** %s\n", m[0], oneLine(v))
			wroteMeta = true
		}
	}
	if wroteMeta {
		b.WriteString("\n")
	}
	if note := strings.TrimSpace(h.Note); note != "" {
		b.WriteString("## Note\n\n")
		b.WriteString(note)
		b.WriteString("\n\n")
	}
	if len(h.ChangedFiles) > 0 {
		b.WriteString("## Changed files\n\n")
		for _, f := range h.ChangedFiles {
			if f = strings.TrimSpace(f); f != "" {
				fmt.Fprintf(&b, "- `%s`\n", oneLine(f))
			}
		}
		b.WriteString("\n")
	}
	if len(h.RecentMessages) > 0 {
		b.WriteString("## Recent conversation\n\n")
		for _, m := range h.RecentMessages {
			text := strings.TrimSpace(m.Text)
			if text == "" {
				continue
			}
			role := strings.TrimSpace(m.Role)
			if role == "" {
				role = "message"
			}
			fmt.Fprintf(&b, "**%s:**\n\n%s\n\n", role, handoffClipRunes(text, 2000))
		}
	}
	return truncateUTF8Bytes(strings.TrimRight(RedactHandoffSecrets(b.String()), "\n")+"\n", MaxHandoffMarkdownBytes)
}

func oneLine(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

func handoffClipRunes(s string, max int) string {
	if max <= 0 {
		return ""
	}
	if utf8.RuneCountInString(s) <= max {
		return s
	}
	return string([]rune(s)[:max]) + "…"
}

func truncateUTF8Bytes(s string, max int) string {
	if max <= 0 {
		return ""
	}
	if len(s) <= max {
		return s
	}
	cut := max
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut]
}
