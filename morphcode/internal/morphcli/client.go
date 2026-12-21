// Package morphcli is a small, dependency-free HTTP client for the local
// morphcode daemon (`/v1/code/*`). It backs the `morph` CLI and the external
// stdio MCP server so external agents (Claude Code, Codex, Cursor, ...) can
// drive Morph Code threads.
package morphcli

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"strings"
	"time"
)

// DefaultBaseURL is the local morphcode daemon address.
const DefaultBaseURL = "http://127.0.0.1:4411"

const (
	maxResponseBytes    = 8 << 20
	defaultMessageLimit = 20
	maxMessageLimit     = 200
)

// Config configures a Client.
type Config struct {
	BaseURL    string
	Token      string
	HTTPClient *http.Client
}

// ConfigFromEnv reads MORPH_CODE_URL and MORPH_CODE_TOKEN.
func ConfigFromEnv() Config {
	base := strings.TrimSpace(os.Getenv("MORPH_CODE_URL"))
	if base == "" {
		base = DefaultBaseURL
	}
	return Config{BaseURL: base, Token: strings.TrimSpace(os.Getenv("MORPH_CODE_TOKEN"))}
}

// Client talks to the morphcode HTTP API.
type Client struct {
	baseURL string
	token   string
	http    *http.Client
}

// NewClient validates cfg and returns a Client.
func NewClient(cfg Config) (*Client, error) {
	base := strings.TrimRight(strings.TrimSpace(cfg.BaseURL), "/")
	if base == "" {
		base = DefaultBaseURL
	}
	u, err := url.Parse(base)
	if err != nil {
		return nil, fmt.Errorf("invalid morph code url: %w", err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return nil, fmt.Errorf("invalid morph code url %q: scheme must be http or https", base)
	}
	if u.Host == "" {
		return nil, fmt.Errorf("invalid morph code url %q: missing host", base)
	}
	hc := cfg.HTTPClient
	if hc == nil {
		hc = &http.Client{Timeout: 60 * time.Second}
	}
	return &Client{baseURL: base, token: strings.TrimSpace(cfg.Token), http: hc}, nil
}

// BaseURL returns the normalized daemon URL.
func (c *Client) BaseURL() string { return c.baseURL }

// APIError is a non-2xx response from the daemon.
type APIError struct {
	StatusCode int
	Code       string
	Message    string
}

func (e *APIError) Error() string {
	var b strings.Builder
	fmt.Fprintf(&b, "morph code api: HTTP %d", e.StatusCode)
	if e.Code != "" {
		b.WriteString(" ")
		b.WriteString(e.Code)
	}
	if e.Message != "" && e.Message != e.Code {
		b.WriteString(": ")
		b.WriteString(e.Message)
	}
	return b.String()
}

// IsNotFound reports whether err is a 404 APIError.
func IsNotFound(err error) bool {
	var apiErr *APIError
	return errors.As(err, &apiErr) && apiErr.StatusCode == http.StatusNotFound
}

func (c *Client) scrub(s string) string {
	if c.token == "" {
		return s
	}
	s = strings.ReplaceAll(s, c.token, "[redacted]")
	if qe := url.QueryEscape(c.token); qe != c.token {
		s = strings.ReplaceAll(s, qe, "[redacted]")
	}
	if pe := url.PathEscape(c.token); pe != c.token {
		s = strings.ReplaceAll(s, pe, "[redacted]")
	}
	return s
}

func (c *Client) do(ctx context.Context, method, path string, query url.Values, body any, headers map[string]string) (json.RawMessage, error) {
	target := c.baseURL + path
	if len(query) > 0 {
		target += "?" + query.Encode()
	}
	var reader io.Reader
	if body != nil {
		buf, err := json.Marshal(body)
		if err != nil {
			return nil, fmt.Errorf("encode request: %w", err)
		}
		reader = bytes.NewReader(buf)
	}
	req, err := http.NewRequestWithContext(ctx, method, target, reader)
	if err != nil {
		return nil, errors.New(c.scrub(err.Error()))
	}
	req.Header.Set("Accept", "application/json")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	for k, v := range headers {
		if v != "" {
			req.Header.Set(k, v)
		}
	}
	resp, err := c.http.Do(req)
	if err != nil {
		return nil, errors.New(c.scrub(err.Error()))
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes+1))
	if err != nil {
		return nil, errors.New(c.scrub("read response: " + err.Error()))
	}
	if len(data) > maxResponseBytes {
		return nil, fmt.Errorf("morph code api: response exceeds %d bytes", maxResponseBytes)
	}
	if resp.StatusCode < 200 || resp.StatusCode > 299 {
		return nil, c.apiError(resp.StatusCode, data)
	}
	if len(bytes.TrimSpace(data)) == 0 {
		return json.RawMessage("{}"), nil
	}
	if !json.Valid(data) {
		return nil, errors.New("morph code api: invalid JSON response")
	}
	return json.RawMessage(data), nil
}

func (c *Client) apiError(status int, data []byte) *APIError {
	e := &APIError{StatusCode: status}
	var payload struct {
		Error   any    `json:"error"`
		Code    string `json:"code"`
		Message string `json:"message"`
		Detail  string `json:"detail"`
	}
	if json.Unmarshal(data, &payload) == nil {
		switch v := payload.Error.(type) {
		case string:
			e.Code = v
		case map[string]any:
			if s, ok := v["code"].(string); ok {
				e.Code = s
			}
			if s, ok := v["message"].(string); ok {
				e.Message = s
			}
		}
		if e.Code == "" {
			e.Code = payload.Code
		}
		if e.Message == "" {
			e.Message = firstNonEmpty(payload.Message, payload.Detail)
		}
	} else {
		snippet := strings.TrimSpace(string(data))
		if len(snippet) > 512 {
			snippet = snippet[:512]
		}
		e.Message = snippet
	}
	if e.Code == "" && e.Message == "" {
		e.Message = http.StatusText(status)
	}
	e.Code = c.scrub(e.Code)
	e.Message = c.scrub(e.Message)
	return e
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

func requireID(kind, id string) (string, error) {
	id = strings.TrimSpace(id)
	if id == "" {
		return "", fmt.Errorf("%s id is required", kind)
	}
	return url.PathEscape(id), nil
}

// Health calls GET /health.
func (c *Client) Health(ctx context.Context) (json.RawMessage, error) {
	return c.do(ctx, http.MethodGet, "/health", nil, nil, nil)
}

// ListModels calls GET /v1/code/models.
func (c *Client) ListModels(ctx context.Context) (json.RawMessage, error) {
	return c.do(ctx, http.MethodGet, "/v1/code/models", nil, nil, nil)
}

// ListProjects calls GET /v1/code/projects.
func (c *Client) ListProjects(ctx context.Context) (json.RawMessage, error) {
	return c.do(ctx, http.MethodGet, "/v1/code/projects", nil, nil, nil)
}

func (c *Client) listThreadObjects(ctx context.Context) ([]map[string]any, error) {
	raw, err := c.do(ctx, http.MethodGet, "/v1/code/threads", nil, nil, nil)
	if err != nil {
		return nil, err
	}
	var payload struct {
		Threads []map[string]any `json:"threads"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return nil, fmt.Errorf("decode threads: %w", err)
	}
	return payload.Threads, nil
}

// ListThreads calls GET /v1/code/threads and filters client-side by project
// id and a case-insensitive substring match on title/branch.
func (c *Client) ListThreads(ctx context.Context, projectID, query string) (json.RawMessage, error) {
	threads, err := c.listThreadObjects(ctx)
	if err != nil {
		return nil, err
	}
	projectID = strings.TrimSpace(projectID)
	q := strings.ToLower(strings.TrimSpace(query))
	out := make([]map[string]any, 0, len(threads))
	for _, th := range threads {
		if projectID != "" && stringField(th, "projectId") != projectID {
			continue
		}
		if q != "" &&
			!strings.Contains(strings.ToLower(stringField(th, "title")), q) &&
			!strings.Contains(strings.ToLower(stringField(th, "branch")), q) {
			continue
		}
		out = append(out, th)
	}
	return json.Marshal(map[string]any{"threads": out})
}

func (c *Client) findThread(ctx context.Context, threadID string) (map[string]any, error) {
	threadID = strings.TrimSpace(threadID)
	if threadID == "" {
		return nil, errors.New("thread id is required")
	}
	threads, err := c.listThreadObjects(ctx)
	if err != nil {
		return nil, err
	}
	for _, th := range threads {
		if stringField(th, "id") == threadID {
			return th, nil
		}
	}
	return nil, &APIError{StatusCode: http.StatusNotFound, Code: "thread_not_found", Message: "thread not found"}
}

// GetThread returns {"thread": ..., "messages": [...]} with the trailing
// messageLimit messages (default 20, max 200).
func (c *Client) GetThread(ctx context.Context, threadID string, messageLimit int) (json.RawMessage, error) {
	th, err := c.findThread(ctx, threadID)
	if err != nil {
		return nil, err
	}
	if messageLimit <= 0 {
		messageLimit = defaultMessageLimit
	}
	if messageLimit > maxMessageLimit {
		messageLimit = maxMessageLimit
	}
	id, _ := requireID("thread", threadID)
	raw, err := c.do(ctx, http.MethodGet, "/v1/code/threads/"+id+"/messages", nil, nil, nil)
	if err != nil {
		return nil, err
	}
	var payload struct {
		Messages []json.RawMessage `json:"messages"`
	}
	if err := json.Unmarshal(raw, &payload); err != nil {
		return nil, fmt.Errorf("decode messages: %w", err)
	}
	msgs := payload.Messages
	total := len(msgs)
	if len(msgs) > messageLimit {
		msgs = msgs[len(msgs)-messageLimit:]
	}
	if msgs == nil {
		msgs = []json.RawMessage{}
	}
	return json.Marshal(map[string]any{"thread": th, "messages": msgs, "totalMessages": total})
}

// CreateThread calls POST /v1/code/threads.
func (c *Client) CreateThread(ctx context.Context, req map[string]any) (json.RawMessage, error) {
	if req == nil {
		req = map[string]any{}
	}
	return c.do(ctx, http.MethodPost, "/v1/code/threads", nil, req, nil)
}

// SendMessage calls POST /v1/code/threads/{id}/messages. A clientMessageId
// in req is forwarded as X-Morph-Idempotency-Key.
func (c *Client) SendMessage(ctx context.Context, threadID string, req map[string]any) (json.RawMessage, error) {
	id, err := requireID("thread", threadID)
	if err != nil {
		return nil, err
	}
	if req == nil {
		req = map[string]any{}
	}
	headers := map[string]string{}
	if key, ok := req["clientMessageId"].(string); ok && strings.TrimSpace(key) != "" {
		headers["X-Morph-Idempotency-Key"] = strings.TrimSpace(key)
	}
	return c.do(ctx, http.MethodPost, "/v1/code/threads/"+id+"/messages", nil, req, headers)
}

// CancelThread calls POST /v1/code/threads/{id}/cancel.
func (c *Client) CancelThread(ctx context.Context, threadID string) (json.RawMessage, error) {
	id, err := requireID("thread", threadID)
	if err != nil {
		return nil, err
	}
	return c.do(ctx, http.MethodPost, "/v1/code/threads/"+id+"/cancel", nil, map[string]any{}, nil)
}

// GetProjectDiff calls GET /v1/code/projects/{id}/git/status. The daemon
// resolves a thread's worktree from the `threadId` query parameter, so the
// optional second argument is the thread id whose worktree should be read.
func (c *Client) GetProjectDiff(ctx context.Context, projectID, threadID string) (json.RawMessage, error) {
	id, err := requireID("project", projectID)
	if err != nil {
		return nil, err
	}
	var q url.Values
	if t := strings.TrimSpace(threadID); t != "" {
		q = url.Values{"threadId": {t}}
	}
	return c.do(ctx, http.MethodGet, "/v1/code/projects/"+id+"/git/status", q, nil, nil)
}

// ThreadDiff resolves the thread's project and returns its git status.
func (c *Client) ThreadDiff(ctx context.Context, threadID string) (json.RawMessage, error) {
	th, err := c.findThread(ctx, threadID)
	if err != nil {
		return nil, err
	}
	return c.GetProjectDiff(ctx, stringField(th, "projectId"), strings.TrimSpace(threadID))
}

// ListSnapshots calls GET /v1/code/threads/{id}/snapshots.
func (c *Client) ListSnapshots(ctx context.Context, threadID string) (json.RawMessage, error) {
	id, err := requireID("thread", threadID)
	if err != nil {
		return nil, err
	}
	return c.do(ctx, http.MethodGet, "/v1/code/threads/"+id+"/snapshots", nil, nil, nil)
}

// CreateSnapshot calls POST /v1/code/threads/{id}/snapshots.
func (c *Client) CreateSnapshot(ctx context.Context, threadID, title, note string) (json.RawMessage, error) {
	id, err := requireID("thread", threadID)
	if err != nil {
		return nil, err
	}
	body := map[string]any{"title": strings.TrimSpace(title)}
	if n := strings.TrimSpace(note); n != "" {
		body["note"] = n
	}
	return c.do(ctx, http.MethodPost, "/v1/code/threads/"+id+"/snapshots", nil, body, nil)
}

// CreateHandoff calls POST /v1/code/threads/{id}/handoff.
func (c *Client) CreateHandoff(ctx context.Context, threadID, note string, maxMessages int) (json.RawMessage, error) {
	id, err := requireID("thread", threadID)
	if err != nil {
		return nil, err
	}
	body := map[string]any{}
	if n := strings.TrimSpace(note); n != "" {
		body["note"] = n
	}
	if maxMessages > 0 {
		body["maxMessages"] = maxMessages
	}
	return c.do(ctx, http.MethodPost, "/v1/code/threads/"+id+"/handoff", nil, body, nil)
}

// WaitForThreadIdle polls the thread until it is no longer running/queued.
func (c *Client) WaitForThreadIdle(ctx context.Context, threadID string, pollInterval time.Duration) (json.RawMessage, error) {
	if pollInterval <= 0 {
		pollInterval = time.Second
	}
	for {
		th, err := c.findThread(ctx, threadID)
		if err != nil {
			return nil, err
		}
		if !IsBusyStatus(stringField(th, "status")) {
			return json.Marshal(map[string]any{"thread": th})
		}
		timer := time.NewTimer(pollInterval)
		select {
		case <-ctx.Done():
			timer.Stop()
			return nil, fmt.Errorf("wait for thread %s: %w", threadID, ctx.Err())
		case <-timer.C:
		}
	}
}

// PromptRequest builds a POST /v1/code/threads/{id}/messages body. The turn
// runs in the background so the call returns once it starts.
func PromptRequest(prompt, modelID, effort, idempotencyKey string) map[string]any {
	req := map[string]any{"prompt": prompt, "background": true}
	if v := strings.TrimSpace(modelID); v != "" {
		req["model"] = v
	}
	if v := strings.TrimSpace(effort); v != "" {
		req["reasoningEffort"] = v
	}
	if v := strings.TrimSpace(idempotencyKey); v != "" {
		req["clientMessageId"] = v
	}
	return req
}

// NewThreadRequest describes a thread to create.
type NewThreadRequest struct {
	ProjectID string
	Title     string
	Model     string
	Effort    string
	Target    string // "local" or "cloud"
	Prompt    string
}

// Body returns the POST /v1/code/threads body.
func (r NewThreadRequest) Body() map[string]any {
	body := map[string]any{"projectId": strings.TrimSpace(r.ProjectID)}
	set := func(k, v string) {
		if v = strings.TrimSpace(v); v != "" {
			body[k] = v
		}
	}
	set("title", r.Title)
	set("model", r.Model)
	set("reasoningEffort", r.Effort)
	set("executionTarget", r.Target)
	return body
}

// CreateThreadWithPrompt creates a thread and, when Prompt is set, sends it
// as the first message. It returns {"thread": ..., "message": ...}.
func CreateThreadWithPrompt(ctx context.Context, c *Client, r NewThreadRequest) (json.RawMessage, error) {
	if strings.TrimSpace(r.ProjectID) == "" {
		return nil, errors.New("project id is required")
	}
	created, err := c.CreateThread(ctx, r.Body())
	if err != nil {
		return nil, err
	}
	if strings.TrimSpace(r.Prompt) == "" {
		return created, nil
	}
	var payload struct {
		Thread map[string]any `json:"thread"`
	}
	if err := json.Unmarshal(created, &payload); err != nil || stringField(payload.Thread, "id") == "" {
		return nil, errors.New("create thread: response has no thread id")
	}
	sent, err := c.SendMessage(ctx, stringField(payload.Thread, "id"), PromptRequest(r.Prompt, r.Model, r.Effort, ""))
	if err != nil {
		return nil, fmt.Errorf("thread %s created but prompt failed: %w", stringField(payload.Thread, "id"), err)
	}
	return json.Marshal(map[string]any{"thread": payload.Thread, "send": sent})
}

// IsBusyStatus reports whether a thread status means a turn is in flight.
func IsBusyStatus(status string) bool {
	switch strings.ToLower(strings.TrimSpace(status)) {
	case "running", "queued", "in_progress":
		return true
	}
	return false
}

// BuildOpenURL builds a morph:// deep link. It never sets autoSend/autoStart;
// the user always confirms in the app.
func BuildOpenURL(threadID, project, title, modelID, effort, envMode, branch, prompt string) string {
	if id := strings.TrimSpace(threadID); id != "" {
		return "morph://code/thread/" + url.PathEscape(id)
	}
	q := url.Values{}
	add := func(k, v string) {
		if v = strings.TrimSpace(v); v != "" {
			q.Set(k, v)
		}
	}
	add("project", project)
	add("title", title)
	add("model", modelID)
	add("effort", effort)
	add("env", envMode)
	add("branch", branch)
	if strings.TrimSpace(prompt) != "" {
		q.Set("prompt", prompt)
	}
	if len(q) == 0 {
		return "morph://code/new"
	}
	return "morph://code/new?" + q.Encode()
}

func stringField(m map[string]any, key string) string {
	if v, ok := m[key].(string); ok {
		return v
	}
	return ""
}
