package agent

import (
	"context"
	"encoding/json"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"regexp"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	maxWebFetchBodyBytes   = 2 * 1024 * 1024
	maxWebFetchOutputChars = 32 * 1024
)

var (
	reScriptStyle = regexp.MustCompile(`(?is)<(script|style|noscript|svg)[^>]*>.*?</(script|style|noscript|svg)>`)
	reBlockTags   = regexp.MustCompile(`(?i)</?(p|div|br|li|tr|h[1-6]|section|article|header|footer|pre|blockquote)[^>]*>`)
	reAnyTag      = regexp.MustCompile(`<[^>]+>`)
	reMultiBlank  = regexp.MustCompile(`\n{3,}`)
)

func registerWebTools(r *ToolRegistry) {
	r.Register(ToolDef{
		Name:        "web_fetch",
		Description: "Fetch a public HTTP/HTTPS URL and extract clean readable text (HTML stripped) or raw JSON/text. Useful for reading documentation, APIs, and web pages when no external web MCP is configured.",
		ReadOnly:    true,
		Kind:        model.ToolKindWeb,
		Parameters: map[string]any{
			"type": "object",
			"properties": map[string]any{
				"url":       map[string]any{"type": "string", "description": "HTTP or HTTPS URL to fetch."},
				"max_chars": map[string]any{"type": "integer", "description": "Maximum characters to return (default 24000, max 32768)."},
			},
			"required": []string{"url"},
		},
	}, execWebFetchTool)
}

func execWebFetchTool(ctx context.Context, env ToolEnv, rawArgs json.RawMessage) ToolOutput {
	if env.RestrictedNetwork {
		return toolErr("web_fetch is disabled because network sandbox is restricted")
	}
	var args struct {
		URL      string `json:"url"`
		MaxChars int    `json:"max_chars"`
	}
	if err := json.Unmarshal(rawArgs, &args); err != nil {
		return toolErr("invalid arguments: %v", err)
	}
	rawURL := strings.TrimSpace(args.URL)
	if rawURL == "" {
		return toolErr("url is required")
	}
	if !strings.HasPrefix(rawURL, "http://") && !strings.HasPrefix(rawURL, "https://") {
		rawURL = "https://" + rawURL
	}
	parsed, err := url.Parse(rawURL)
	if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
		return toolErr("invalid URL %q", args.URL)
	}

	maxChars := args.MaxChars
	if maxChars <= 0 {
		maxChars = 24000
	}
	if maxChars > maxWebFetchOutputChars {
		maxChars = maxWebFetchOutputChars
	}

	fetchCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	req, err := http.NewRequestWithContext(fetchCtx, http.MethodGet, parsed.String(), nil)
	if err != nil {
		return toolErr("build request: %v", err)
	}
	req.Header.Set("User-Agent", "MorphCode/4.0.0")
	req.Header.Set("Accept", "text/markdown, text/plain, text/html, application/json;q=0.9, */*;q=0.5")

	resp, err := sharedWebFetchClient.Do(req)
	if err != nil {
		return toolErr("fetch %s: %v", parsed.String(), err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxWebFetchBodyBytes))
	if err != nil {
		return toolErr("read response from %s: %v", parsed.String(), err)
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return toolErr("HTTP %d from %s: %s", resp.StatusCode, parsed.String(), truncateText(strings.TrimSpace(string(body)), 600))
	}

	ct := strings.ToLower(resp.Header.Get("Content-Type"))
	text := string(body)
	if strings.Contains(ct, "text/html") || strings.Contains(strings.ToLower(text[:min(len(text), 512)]), "<html") {
		text = htmlToReadableText(text)
	}
	text = strings.TrimSpace(text)
	if text == "" {
		return toolOK(fmt.Sprintf("Fetched %s (HTTP %d, empty text body)", parsed.String(), resp.StatusCode))
	}
	return toolOK(fmt.Sprintf("URL: %s (HTTP %d)\n\n%s", parsed.String(), resp.StatusCode, truncateText(text, maxChars)))
}

func htmlToReadableText(raw string) string {
	s := reScriptStyle.ReplaceAllString(raw, " ")
	s = reBlockTags.ReplaceAllString(s, "\n")
	s = reAnyTag.ReplaceAllString(s, "")
	s = html.UnescapeString(s)
	lines := strings.Split(s, "\n")
	cleaned := make([]string, 0, len(lines))
	for _, line := range lines {
		t := strings.Join(strings.Fields(line), " ")
		cleaned = append(cleaned, t)
	}
	out := strings.Join(cleaned, "\n")
	return strings.TrimSpace(reMultiBlank.ReplaceAllString(out, "\n\n"))
}
