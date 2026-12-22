package server

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultHandoffMessages = 8
	maxHandoffMessages     = 20
	maxHandoffChangedFiles = 50
)

// registerHandoffRoutes wires portable thread handoff export and import (ENG-7637).
func (s *Server) registerHandoffRoutes() {
	s.mux.HandleFunc("POST /v1/code/threads/{id}/handoff", s.auth(s.handleExportHandoff))
	s.mux.HandleFunc("POST /v1/code/threads/from-handoff", s.auth(s.handleImportHandoff))
}

// handleExportHandoff answers a redacted, portable summary of a thread plus a morph://code/new link that opens a
// prefilled (never auto-sent) new thread.
func (s *Server) handleExportHandoff(w http.ResponseWriter, r *http.Request) {
	th, ok := s.memberThread(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		MaxMessages *int   `json:"maxMessages"`
		Title       string `json:"title"`
		Note        string `json:"note"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil && !errors.Is(err, io.EOF) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	maxMessages := defaultHandoffMessages
	if body.MaxMessages != nil {
		maxMessages = min(max(*body.MaxMessages, 1), maxHandoffMessages)
	}
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}

	var recent []model.HandoffMessage
	msgs := s.store.ListMessages(th.ID)
	for i := len(msgs) - 1; i >= 0 && len(recent) < maxMessages; i-- {
		m := msgs[i]
		if m.Role != "user" && m.Role != "assistant" {
			continue
		}
		text := strings.TrimSpace(m.Content)
		if text == "" {
			continue
		}
		recent = append(recent, model.HandoffMessage{
			Role:      m.Role,
			Text:      model.RedactHandoffSecrets(text),
			CreatedAt: m.CreatedAt,
		})
	}
	for i, j := 0, len(recent)-1; i < j; i, j = i+1, j-1 {
		recent[i], recent[j] = recent[j], recent[i]
	}
	if recent == nil {
		recent = []model.HandoffMessage{}
	}

	changed := handoffChangedFiles(r.Context(), th, proj)

	title := strings.TrimSpace(body.Title)
	if title == "" {
		title = th.Title
	}
	h := model.PortableHandoff{
		Version:           model.PortableHandoffVersion,
		SourceThreadID:    th.ID,
		SourceTitle:       model.RedactHandoffSecrets(title),
		SourceProjectID:   proj.ID,
		SourceProjectName: proj.Name,
		SourceModel:       th.Model,
		SourceBranch:      model.RedactHandoffSecrets(th.Branch),
		Note:              model.RedactHandoffSecrets(strings.TrimSpace(body.Note)),
		ChangedFiles:      changed,
		RecentMessages:    recent,
		CreatedAt:         time.Now().UTC().Format(time.RFC3339),
	}
	if th.Goal != nil {
		h.GoalText = model.RedactHandoffSecrets(th.Goal.Text)
		h.GoalStatus = th.Goal.Status
	}
	h.SummaryMarkdown = model.FormatHandoffMarkdown(h)
	h.DeepLinkURL = model.BuildNewThreadDeepLink(
		proj.ID,
		"Handoff: "+h.SourceTitle,
		th.Model,
		string(th.ReasoningEffort),
		string(th.ExecutionTarget),
		h.SourceBranch,
		handoffDeepLinkExcerpt(h),
	)
	writeJSON(w, http.StatusOK, map[string]any{"handoff": h})
}

// handleImportHandoff creates a new idle thread seeded from a handoff. It never starts a turn: the caller gets the
// seed as prefillPrompt for the member to review and send.
func (s *Server) handleImportHandoff(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ProjectID       string                 `json:"projectId"`
		Title           string                 `json:"title"`
		Model           string                 `json:"model"`
		ReasoningEffort model.ReasoningEffort  `json:"reasoningEffort"`
		ExecutionTarget model.ExecutionTarget  `json:"executionTarget"`
		TitleStyle      model.TitleStyle       `json:"titleStyle"`
		TitleFormat     string                 `json:"titleFormat"`
		SummaryMarkdown string                 `json:"summaryMarkdown"`
		Handoff         *model.PortableHandoff `json:"handoff"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	body.TitleFormat = strings.TrimSpace(body.TitleFormat)
	if !body.TitleStyle.Valid() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "unknown_title_style"})
		return
	}
	if body.TitleStyle == model.TitleStyleCustom && body.TitleFormat == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "custom_title_style_needs_a_format"})
		return
	}
	if body.TitleStyle != model.TitleStyleCustom {
		body.TitleFormat = ""
	}
	proj, ok := s.memberProject(r, body.ProjectID)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	seed := strings.TrimSpace(body.SummaryMarkdown)
	sourceTitle := ""
	if body.Handoff != nil {
		sourceTitle = strings.TrimSpace(body.Handoff.SourceTitle)
		if seed == "" {
			seed = strings.TrimSpace(body.Handoff.SummaryMarkdown)
		}
		if seed == "" {
			seed = strings.TrimSpace(model.FormatHandoffMarkdown(*body.Handoff))
		}
	}
	if seed == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_handoff"})
		return
	}
	if len(seed) > model.MaxHandoffMarkdownBytes*2 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "handoff_too_large"})
		return
	}
	seed = model.RedactHandoffSecrets(seed)

	title := strings.TrimSpace(body.Title)
	if title == "" {
		if sourceTitle != "" {
			title = "Handoff: " + sourceTitle
		} else {
			title = "Handoff thread"
		}
	}
	title = model.RedactHandoffSecrets(title)

	provider, _ := s.resolveModelProvider(body.Model, title)
	newThread := model.Thread{
		ProjectID:       body.ProjectID,
		MemberID:        memberFromReq(r),
		Title:           title,
		Model:           body.Model,
		Provider:        provider,
		ExecutionTarget: body.ExecutionTarget,
		AccessMode:      model.AccessMode("").Normalized(),
		ReasoningEffort: body.ReasoningEffort,
		TitleStyle:      body.TitleStyle,
		TitleFormat:     body.TitleFormat,
	}
	th, err := s.createThread(r.Context(), proj, newThread, "")
	if err != nil {
		writeThreadError(w, err)
		return
	}
	if th.WorktreePath != "" {
		s.runWorktreeCreateHooks(proj, th)
	}
	writeJSON(w, http.StatusCreated, map[string]any{"thread": th, "prefillPrompt": seed})
}

// handoffChangedFiles lists up to maxHandoffChangedFiles changed paths in the thread's folder. A missing folder or a
// folder that is not a git repository yields none.
func handoffChangedFiles(ctx context.Context, th model.Thread, proj model.Project) []string {
	dir := strings.TrimSpace(th.WorktreePath)
	if dir == "" {
		dir = strings.TrimSpace(proj.WorkspacePath)
	}
	if dir == "" {
		return nil
	}
	if info, err := os.Stat(dir); err != nil || !info.IsDir() {
		return nil
	}
	ctx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	st, err := gitops.Status(ctx, dir)
	if err != nil || st == nil {
		return nil
	}
	var out []string
	seen := map[string]bool{}
	for _, f := range st.Files {
		p := strings.TrimSpace(f.Path)
		if p == "" || seen[p] {
			continue
		}
		seen[p] = true
		out = append(out, model.RedactHandoffSecrets(p))
		if len(out) >= maxHandoffChangedFiles {
			break
		}
	}
	return out
}

// handoffDeepLinkExcerpt is the compact, redacted prompt carried by the deep link: the note and the last user request.
func handoffDeepLinkExcerpt(h model.PortableHandoff) string {
	var b strings.Builder
	b.WriteString("Continue from handoff of \"" + h.SourceTitle + "\".")
	if h.Note != "" {
		b.WriteString("\n\nNote: " + h.Note)
	}
	for i := len(h.RecentMessages) - 1; i >= 0; i-- {
		if h.RecentMessages[i].Role == "user" {
			b.WriteString("\n\nLast request: " + h.RecentMessages[i].Text)
			break
		}
	}
	return model.RedactHandoffSecrets(b.String())
}
