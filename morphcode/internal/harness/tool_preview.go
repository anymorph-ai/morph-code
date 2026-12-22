package harness

import (
	"encoding/json"
	"fmt"
	"net/url"
	"regexp"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	toolPreviewMaxItems          = 10
	toolPreviewMaxTitleChars     = 160
	toolPreviewMaxURLChars       = 512
	toolPreviewMaxTotalBodyChars = 2000
	toolPreviewMultiItemTextCap  = 280
)

// canonicalPreviewTool normalizes a Morph querying web/code MCP or morph-plugins tool call (including
// calls wrapped in morph_plugin_call) into a single canonical lowercase tool name for preview extraction.
func canonicalPreviewTool(toolName, rawTitle string, inputMap map[string]any) string {
	if pluginTool, _, ok := unwrapMorphPluginCall(toolName, rawTitle, inputMap); ok && pluginTool != "" {
		return strings.ToLower(strings.TrimSpace(pluginTool))
	}
	for _, candidate := range []string{toolName, rawTitle} {
		if t, ok := morphServerToolName("morph-web", candidate); ok {
			return "querying_" + strings.ToLower(strings.TrimSpace(t))
		}
		if t, ok := morphServerToolName("morph-code", candidate); ok {
			return "querying_" + strings.ToLower(strings.TrimSpace(t))
		}
	}
	return ""
}

// extractToolPreview builds a bounded, sanitized preview list from an already-returned successful tool
// output. It never fetches external resources, never reads privileged inputs or secrets, and returns nil
// for failed, running, or non-allowlisted tools.
func extractToolPreview(toolName, rawTitle string, inputMap map[string]any, rawOutputText, status string) []model.ToolPreviewItem {
	return extractToolPreviewByCanonical(canonicalPreviewTool(toolName, rawTitle, inputMap), rawOutputText, status)
}

func extractToolPreviewByCanonical(canonical, rawOutputText, status string) []model.ToolPreviewItem {
	if status != "ok" {
		return nil
	}
	text := strings.TrimSpace(rawOutputText)
	if text == "" || canonical == "" {
		return nil
	}
	var items []model.ToolPreviewItem
	switch canonical {
	case "querying_web_search":
		items = parseWebSearchPreview(text)
	case "querying_web_scrape":
		items = parseWebScrapePreview(text)
	case "querying_code_repos":
		items = parseCodeReposPreview(text)
	case "querying_code_docs":
		items = parseCodeDocsPreview(text)
	case "querying_code_search":
		items = parseCodeSearchPreview(text)
	case "querying_code_context":
		items = parseCodeContextPreview(text)
	case "querying_code_releases":
		items = parseCodeReleasesPreview(text)
	case "space_list", "space_search":
		items = parseSpaceListPreview(text)
	case "space_read":
		items = parseSpaceReadPreview(text)
	case "gmail_search":
		items = parseGmailSearchPreview(text)
	case "gmail_read_thread":
		items = parseGmailThreadPreview(text)
	case "gmail_list_drafts":
		items = parseGmailDraftsPreview(text)
	case "slack_list_conversations":
		items = parseSlackConversationsPreview(text)
	case "slack_read_conversation":
		items = parseSlackMessagesPreview(text)
	case "slack_search_messages":
		items = parseSlackSearchPreview(text)
	case "team_list_rooms":
		items = parseTeamRoomsPreview(text)
	case "team_search":
		items = parseTeamSearchPreview(text)
	case "team_read_messages":
		items = parseTeamMessagesPreview(text)
	case "team_read_thread":
		items = parseTeamThreadPreview(text)
	default:
		return nil
	}
	return boundToolPreview(items)
}

func boundToolPreview(items []model.ToolPreviewItem) []model.ToolPreviewItem {
	if len(items) == 0 {
		return nil
	}
	if len(items) > toolPreviewMaxItems {
		items = items[:toolPreviewMaxItems]
	}
	perItemCap := toolPreviewMaxTotalBodyChars
	if len(items) > 1 {
		perItemCap = toolPreviewMultiItemTextCap
	}
	out := make([]model.ToolPreviewItem, 0, len(items))
	remainingBody := toolPreviewMaxTotalBodyChars
	for _, it := range items {
		title := truncateRunes(collapseSingleLine(it.Title), toolPreviewMaxTitleChars)
		u := sanitizePreviewURL(it.URL)
		if title == "" {
			if u != "" {
				title = truncateRunes(u, toolPreviewMaxTitleChars)
			} else {
				continue
			}
		}
		body := strings.TrimSpace(it.Text)
		if body != "" && remainingBody > 0 {
			capChars := perItemCap
			if capChars > remainingBody {
				capChars = remainingBody
			}
			body = truncateRunes(body, capChars)
			remainingBody -= len([]rune(body))
		} else {
			body = ""
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   u,
			Text:  body,
		})
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func sanitizePreviewURL(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > toolPreviewMaxURLChars {
		return ""
	}
	if strings.ContainsAny(s, " \t\r\n") {
		return ""
	}
	u, err := url.Parse(s)
	if err != nil {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	switch scheme {
	case "http", "https":
		if u.Host == "" || u.User != nil {
			return ""
		}
		return s
	case "morph":
		if !strings.EqualFold(u.Host, "space") || len(u.Path) <= 1 || u.User != nil {
			return ""
		}
		return s
	default:
		return ""
	}
}

func collapseSingleLine(s string) string {
	return strings.Join(strings.Fields(strings.TrimSpace(s)), " ")
}

func truncateRunes(s string, maxRunes int) string {
	if maxRunes <= 0 {
		return ""
	}
	r := []rune(strings.TrimSpace(s))
	if len(r) <= maxRunes {
		return string(r)
	}
	if maxRunes <= 1 {
		return string(r[:maxRunes])
	}
	return strings.TrimSpace(string(r[:maxRunes-1])) + "…"
}

func unmarshalJSONMap(raw string) map[string]any {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(trimmed, "{") {
		return nil
	}
	var m map[string]any
	if json.Unmarshal([]byte(trimmed), &m) != nil {
		return nil
	}
	return m
}

func anySlice(v any) []any {
	arr, _ := v.([]any)
	return arr
}

func mapField(v any) map[string]any {
	m, _ := v.(map[string]any)
	return m
}

func tailSlice(items []any, max int) []any {
	if len(items) <= max {
		return items
	}
	return items[len(items)-max:]
}

// parseMarkdownSections parses "## N. Heading" sections produced by morphcode/internal/webtools.
type mdSection struct {
	Heading string
	URL     string
	Body    string
}

func parseMarkdownSections(raw string, urlPrefixes []string, skipPrefixes []string) []mdSection {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	var sections []mdSection
	var cur *mdSection
	var bodyLines []string
	flush := func() {
		if cur == nil {
			return
		}
		cur.Body = strings.TrimSpace(strings.Join(bodyLines, "\n"))
		sections = append(sections, *cur)
		cur = nil
		bodyLines = nil
	}
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if heading, ok := parseNumberedH2(trimmed); ok {
			flush()
			if len(sections) >= toolPreviewMaxItems {
				return sections
			}
			cur = &mdSection{Heading: heading}
			continue
		}
		if cur == nil {
			continue
		}
		if cur.URL == "" {
			if u, ok := cutAnyPrefix(trimmed, urlPrefixes); ok {
				cur.URL = strings.TrimSpace(u)
				continue
			}
		}
		if hasAnyPrefix(trimmed, skipPrefixes) {
			continue
		}
		if trimmed == "" && len(bodyLines) == 0 {
			continue
		}
		if strings.HasPrefix(trimmed, "```") {
			continue
		}
		bodyLines = append(bodyLines, line)
	}
	flush()
	return sections
}

func parseNumberedH2(line string) (string, bool) {
	rest, ok := strings.CutPrefix(line, "## ")
	if !ok {
		return "", false
	}
	dot := strings.IndexByte(rest, '.')
	if dot <= 0 || dot > 3 {
		return "", false
	}
	for i := 0; i < dot; i++ {
		if rest[i] < '0' || rest[i] > '9' {
			return "", false
		}
	}
	heading := strings.TrimSpace(rest[dot+1:])
	return heading, heading != ""
}

func parseSingleMarkdownDoc(raw string, urlPrefixes []string, skipPrefixes []string) (title, link, body string) {
	lines := strings.Split(strings.ReplaceAll(raw, "\r\n", "\n"), "\n")
	inHeader := true
	var bodyLines []string
	for _, line := range lines {
		trimmed := strings.TrimSpace(line)
		if inHeader {
			if title == "" {
				if h, ok := strings.CutPrefix(trimmed, "# "); ok {
					title = strings.TrimSpace(h)
					continue
				}
			}
			if link == "" {
				if u, ok := cutAnyPrefix(trimmed, urlPrefixes); ok {
					link = strings.TrimSpace(u)
					continue
				}
			}
			if hasAnyPrefix(trimmed, skipPrefixes) {
				continue
			}
			if trimmed == "" {
				if title != "" || link != "" {
					inHeader = false
				}
				continue
			}
			// Metadata line like "sha abc · MIT" right under H1 before blank line.
			if title != "" && strings.Contains(trimmed, " · ") {
				continue
			}
			inHeader = false
		}
		if strings.HasPrefix(trimmed, "```") {
			continue
		}
		bodyLines = append(bodyLines, line)
	}
	return title, link, strings.TrimSpace(strings.Join(bodyLines, "\n"))
}

func cutAnyPrefix(s string, prefixes []string) (string, bool) {
	for _, p := range prefixes {
		if rest, ok := strings.CutPrefix(s, p); ok {
			return rest, true
		}
	}
	return "", false
}

func hasAnyPrefix(s string, prefixes []string) bool {
	for _, p := range prefixes {
		if strings.HasPrefix(s, p) {
			return true
		}
	}
	return false
}

func parseWebSearchPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		arr := anySlice(m["results"])
		if len(arr) == 0 {
			arr = anySlice(m["organicResults"])
		}
		var out []model.ToolPreviewItem
		for _, el := range arr {
			rm := mapField(el)
			if rm == nil {
				continue
			}
			u := firstStringField(rm, "url", "link")
			title := firstStringField(rm, "title")
			text := firstStringField(rm, "text", "snippet")
			out = append(out, model.ToolPreviewItem{Title: title, URL: u, Text: text})
		}
		return out
	}
	secs := parseMarkdownSections(raw, []string{"URL:"}, []string{"Site:", "Published:", "Score:"})
	out := make([]model.ToolPreviewItem, 0, len(secs))
	for _, sec := range secs {
		body := strings.TrimSpace(strings.TrimPrefix(sec.Body, "Snippet:"))
		out = append(out, model.ToolPreviewItem{Title: sec.Heading, URL: sec.URL, Text: body})
	}
	return out
}

func parseWebScrapePreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		title := firstStringField(m, "title")
		u := firstStringField(m, "url")
		body := firstStringField(m, "markdown", "text", "content")
		if title == "" && u == "" && body == "" {
			return nil
		}
		return []model.ToolPreviewItem{{Title: title, URL: u, Text: body}}
	}
	title, link, body := parseSingleMarkdownDoc(raw, []string{"URL:"}, []string{"Site:", "Published:", "Author:", "Description:", "HTTP status:"})
	if title == "" && link == "" && body == "" {
		return nil
	}
	return []model.ToolPreviewItem{{Title: title, URL: link, Text: body}}
}

func parseCodeReposPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		var out []model.ToolPreviewItem
		for _, el := range anySlice(m["repos"]) {
			rm := mapField(el)
			if rm == nil {
				continue
			}
			out = append(out, model.ToolPreviewItem{
				Title: firstStringField(rm, "repoId", "repo_id", "name"),
				URL:   firstStringField(rm, "docsUrl", "docs_url", "url"),
				Text:  firstStringField(rm, "description", "whyTrending"),
			})
		}
		return out
	}
	secs := parseMarkdownSections(raw, []string{"Docs:", "URL:"}, []string{"Trending:"})
	out := make([]model.ToolPreviewItem, 0, len(secs))
	for _, sec := range secs {
		out = append(out, model.ToolPreviewItem{Title: sec.Heading, URL: sec.URL, Text: sec.Body})
	}
	return out
}

func parseCodeDocsPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		var out []model.ToolPreviewItem
		for _, el := range anySlice(m["docs"]) {
			dm := mapField(el)
			if dm == nil {
				continue
			}
			out = append(out, model.ToolPreviewItem{
				Title: firstStringField(dm, "title", "path", "repoId"),
				URL:   firstStringField(dm, "sourceUrl", "url"),
				Text:  firstStringField(dm, "markdown", "text"),
			})
		}
		return out
	}
	secs := parseMarkdownSections(raw, []string{"URL:"}, nil)
	out := make([]model.ToolPreviewItem, 0, len(secs))
	for _, sec := range secs {
		out = append(out, model.ToolPreviewItem{Title: sec.Heading, URL: sec.URL, Text: sec.Body})
	}
	return out
}

func parseCodeSearchPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		var out []model.ToolPreviewItem
		for _, el := range anySlice(m["hits"]) {
			hm := mapField(el)
			if hm == nil {
				continue
			}
			repo := firstStringField(hm, "repoId", "repo")
			path := firstStringField(hm, "path")
			title := repo
			if path != "" {
				if title != "" {
					title += " — " + path
				} else {
					title = path
				}
			}
			out = append(out, model.ToolPreviewItem{
				Title: title,
				URL:   firstStringField(hm, "permalink", "url"),
				Text:  firstStringField(hm, "snippet", "content"),
			})
		}
		return out
	}
	secs := parseMarkdownSections(raw, []string{"Permalink:", "URL:"}, []string{"contextToken:"})
	out := make([]model.ToolPreviewItem, 0, len(secs))
	for _, sec := range secs {
		out = append(out, model.ToolPreviewItem{Title: sec.Heading, URL: sec.URL, Text: sec.Body})
	}
	return out
}

func parseCodeContextPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		repo := firstStringField(m, "repoId", "repo")
		path := firstStringField(m, "path")
		title := repo
		if path != "" {
			if title != "" {
				title += " — " + path
			} else {
				title = path
			}
		}
		body := firstStringField(m, "content", "text")
		if title == "" && body == "" {
			return nil
		}
		return []model.ToolPreviewItem{{
			Title: title,
			URL:   firstStringField(m, "permalink", "url"),
			Text:  body,
		}}
	}
	title, link, body := parseSingleMarkdownDoc(raw, []string{"Permalink:", "URL:"}, []string{"Imports:", "Exports:", "queuedRepos:"})
	if title == "" && link == "" && body == "" {
		return nil
	}
	return []model.ToolPreviewItem{{Title: title, URL: link, Text: body}}
}

func parseCodeReleasesPreview(raw string) []model.ToolPreviewItem {
	if m := unmarshalJSONMap(raw); m != nil {
		var out []model.ToolPreviewItem
		for _, el := range anySlice(m["releases"]) {
			rm := mapField(el)
			if rm == nil {
				continue
			}
			repo := firstStringField(rm, "repo_id", "repoId")
			tag := firstStringField(rm, "tag_name", "tagName")
			title := strings.TrimSpace(repo + " " + tag)
			if title == "" {
				title = firstStringField(rm, "title")
			}
			out = append(out, model.ToolPreviewItem{
				Title: title,
				URL:   firstStringField(rm, "release_url", "releaseUrl", "url"),
				Text:  firstStringField(rm, "summary_short", "body_markdown"),
			})
		}
		return out
	}
	secs := parseMarkdownSections(raw, []string{"URL:"}, []string{"Published:"})
	out := make([]model.ToolPreviewItem, 0, len(secs))
	for _, sec := range secs {
		out = append(out, model.ToolPreviewItem{Title: sec.Heading, URL: sec.URL, Text: sec.Body})
	}
	return out
}

func parseSpaceListPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["documents"]) {
		dm := mapField(el)
		if dm == nil {
			continue
		}
		title := firstStringField(dm, "title", "path")
		text := firstStringField(dm, "excerpt")
		if text == "" {
			if p := firstStringField(dm, "path"); p != "" && p != title {
				text = p
			}
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   firstStringField(dm, "url"),
			Text:  text,
		})
	}
	return out
}

func parseSpaceReadPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	title := firstStringField(m, "title", "path")
	u := firstStringField(m, "url")
	body := firstStringField(m, "body")
	if title == "" && u == "" && body == "" {
		return nil
	}
	return []model.ToolPreviewItem{{Title: title, URL: u, Text: body}}
}

// Only construct links from service-issued identifiers. Never guess an account or workspace from a display name.
var gmailThreadID = regexp.MustCompile(`^[0-9a-fA-F]+$`)
var slackChannelID = regexp.MustCompile(`^[CDG][A-Z0-9]+$`)
var slackMessageTS = regexp.MustCompile(`^[0-9]{10}\.[0-9]{6}$`)

func gmailSource(item map[string]any) string {
	account, id := firstStringField(item, "account"), firstStringField(item, "thread_id")
	if account == "" || !gmailThreadID.MatchString(id) {
		return ""
	}
	return "https://mail.google.com/mail/?authuser=" + url.QueryEscape(account) + "#all/" + id
}

func slackSource(room, ts string) string {
	if strings.HasPrefix(room, "p:slack:") {
		room = room[strings.LastIndexByte(room, ':')+1:]
	}
	if !slackChannelID.MatchString(room) || !slackMessageTS.MatchString(ts) {
		return ""
	}
	return "https://slack.com/archives/" + room + "/p" + strings.ReplaceAll(ts, ".", "")
}
func parseGmailSearchPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["results"]) {
		rm := mapField(el)
		if rm == nil {
			continue
		}
		subject := firstStringField(rm, "subject")
		from := firstStringField(rm, "from")
		snippet := firstStringField(rm, "snippet")
		title := subject
		if title == "" {
			title = from
		}
		text := snippet
		if from != "" && from != title {
			if text != "" {
				text = from + " — " + text
			} else {
				text = from
			}
		}
		out = append(out, model.ToolPreviewItem{Title: title, Text: text, URL: gmailSource(rm)})
	}
	return out
}

func parseGmailThreadPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	subject := firstStringField(m, "subject")
	msgs := anySlice(m["messages"])
	if len(msgs) == 0 {
		if subject == "" {
			return nil
		}
		return []model.ToolPreviewItem{{Title: subject}}
	}
	var out []model.ToolPreviewItem
	for i, el := range tailSlice(msgs, toolPreviewMaxItems) {
		mm := mapField(el)
		if mm == nil {
			continue
		}
		from := firstStringField(mm, "from")
		body := firstStringField(mm, "body", "snippet")
		title := from
		if i == 0 && subject != "" {
			title = subject
			if from != "" && body != "" {
				body = from + ": " + body
			} else if from != "" {
				body = from
			}
		}
		if title == "" {
			title = subject
		}
		out = append(out, model.ToolPreviewItem{Title: title, Text: body})
	}
	return out
}

func parseGmailDraftsPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["drafts"]) {
		dm := mapField(el)
		if dm == nil {
			continue
		}
		subject := firstStringField(dm, "subject")
		to := firstStringField(dm, "to")
		snippet := firstStringField(dm, "snippet")
		title := subject
		if title == "" {
			title = to
		}
		text := snippet
		if to != "" && to != title {
			if text != "" {
				text = fmt.Sprintf("To: %s — %s", to, text)
			} else {
				text = "To: " + to
			}
		}
		out = append(out, model.ToolPreviewItem{Title: title, Text: text, URL: gmailSource(dm)})
	}
	return out
}

func parseSlackConversationsPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["conversations"]) {
		cm := mapField(el)
		if cm == nil {
			continue
		}
		out = append(out, model.ToolPreviewItem{
			Title: firstStringField(cm, "name", "id"),
			Text:  firstStringField(cm, "kind"),
		})
	}
	return out
}

func parseSlackMessagesPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	ch := firstStringField(m, "channel")
	var out []model.ToolPreviewItem
	for _, el := range tailSlice(anySlice(m["messages"]), toolPreviewMaxItems) {
		mm := mapField(el)
		if mm == nil {
			continue
		}
		title := firstStringField(mm, "user", "author")
		if title == "" {
			title = ch
		}
		link := firstStringField(mm, "permalink")
		if link == "" {
			link = slackSource(firstStringField(m, "room_id", "channel_id", "channel"), firstStringField(mm, "ts"))
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   link,
			Text:  firstStringField(mm, "text"),
		})
	}
	return out
}

func parseSlackSearchPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	arr := anySlice(m["matches"])
	if len(arr) == 0 {
		arr = anySlice(m["messages"])
	}
	if len(arr) == 0 {
		arr = anySlice(m["hits"])
	}
	var out []model.ToolPreviewItem
	for _, el := range arr {
		mm := mapField(el)
		if mm == nil {
			continue
		}
		title := firstStringField(mm, "channel", "roomTitle", "user", "authorName")
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   firstStringField(mm, "permalink"),
			Text:  firstStringField(mm, "text"),
		})
	}
	return out
}

func parseTeamRoomsPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["rooms"]) {
		rm := mapField(el)
		if rm == nil {
			continue
		}
		text := firstStringField(rm, "preview")
		if author := firstStringField(rm, "lastAuthor"); author != "" && text != "" {
			text = author + ": " + text
		}
		out = append(out, model.ToolPreviewItem{
			Title: firstStringField(rm, "title", "id"),
			Text:  text,
		})
	}
	return out
}

func parseTeamSearchPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	var out []model.ToolPreviewItem
	for _, el := range anySlice(m["hits"]) {
		hm := mapField(el)
		if hm == nil {
			continue
		}
		room := firstStringField(hm, "roomTitle")
		author := firstStringField(hm, "authorName", "author")
		title := room
		if author != "" {
			if title != "" {
				title += " · " + author
			} else {
				title = author
			}
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   slackSource(firstStringField(hm, "roomId"), firstStringField(hm, "messageId")),
			Text:  firstStringField(hm, "text"),
		})
	}
	return out
}

func parseTeamMessagesPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	roomTitle := ""
	if room := mapField(m["room"]); room != nil {
		roomTitle = firstStringField(room, "title")
	}
	var out []model.ToolPreviewItem
	for _, el := range tailSlice(anySlice(m["messages"]), toolPreviewMaxItems) {
		mm := mapField(el)
		if mm == nil {
			continue
		}
		title := firstStringField(mm, "author", "authorName")
		if title == "" {
			title = roomTitle
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   slackSource(firstStringField(mapField(m["room"]), "id"), firstStringField(mm, "externalId", "id")),
			Text:  firstStringField(mm, "text"),
		})
	}
	return out
}

func parseTeamThreadPreview(raw string) []model.ToolPreviewItem {
	m := unmarshalJSONMap(raw)
	if m == nil {
		return nil
	}
	roomID := firstStringField(m, "roomId")
	var out []model.ToolPreviewItem
	for _, el := range tailSlice(anySlice(m["replies"]), toolPreviewMaxItems) {
		mm := mapField(el)
		if mm == nil {
			continue
		}
		title := firstStringField(mm, "author", "authorName")
		if title == "" {
			title = roomID
		}
		out = append(out, model.ToolPreviewItem{
			Title: title,
			URL:   slackSource(roomID, firstStringField(mm, "externalId", "id")),
			Text:  firstStringField(mm, "text"),
		})
	}
	return out
}
