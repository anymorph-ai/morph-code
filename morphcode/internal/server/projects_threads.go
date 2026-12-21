package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func (s *Server) handleListProjects(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"projects": s.store.ListProjects(memberFromReq(r))})
}

func (s *Server) handleCreateProject(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Name          string                `json:"name"`
		WorkspacePath string                `json:"workspacePath"`
		RepoURL       string                `json:"repoUrl"`
		DefaultTarget model.ExecutionTarget `json:"defaultTarget"`
		DefaultModel  string                `json:"defaultModel"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	memberID := memberFromReq(r)
	if path := strings.TrimSpace(body.WorkspacePath); path != "" {
		// A project is a folder that exists, and the same folder opens the member's project for it.
		if !filepath.IsAbs(path) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "folder_not_found"})
			return
		}
		if info, err := os.Stat(path); err != nil || !info.IsDir() {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "folder_not_found"})
			return
		}
		body.WorkspacePath = filepath.Clean(path)
		if existing, ok := s.store.FolderProject(memberID, body.WorkspacePath); ok {
			writeJSON(w, http.StatusOK, map[string]any{"project": existing})
			return
		}
	} else {
		slug := strings.ReplaceAll(strings.ToLower(strings.TrimSpace(body.Name)), " ", "-")
		if slug == "" {
			slug = "workspace"
		}
		body.WorkspacePath = filepath.Join(s.memberWorkspaceRoot(memberID), slug)
		_ = os.MkdirAll(body.WorkspacePath, 0o700)
	}
	proj, err := s.store.CreateProject(model.Project{
		MemberID:      memberID,
		Name:          body.Name,
		WorkspacePath: body.WorkspacePath,
		RepoURL:       body.RepoURL,
		DefaultTarget: body.DefaultTarget,
		DefaultModel:  body.DefaultModel,
	})
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"project": proj})
}

func (s *Server) handleListThreads(w http.ResponseWriter, r *http.Request) {
	projectID := r.URL.Query().Get("projectId")
	threads := s.store.ListThreads(memberFromReq(r), projectID)
	// Side chats belong to their parent's view; a client that shows them asks for them.
	if r.URL.Query().Get("includeSide") != "true" {
		threads = slices.DeleteFunc(threads, model.Thread.IsSide)
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"threads": threads,
	})
}

func (s *Server) handleCreateThread(w http.ResponseWriter, r *http.Request) {
	var body struct {
		ProjectID       string                `json:"projectId"`
		Title           string                `json:"title"`
		Model           string                `json:"model"`
		ExecutionTarget model.ExecutionTarget `json:"executionTarget"`
		AccessMode      model.AccessMode      `json:"accessMode"`
		ReasoningEffort model.ReasoningEffort `json:"reasoningEffort"`
		// Worktree starts the thread in a new git worktree of the project folder, on Branch or a new morph/ branch
		// made from BaseBranch or the folder's checkout. A thread in a GitHub repository's project on the server
		// always gets one, made from BaseBranch on GitHub or the repository's default branch.
		Worktree   bool   `json:"worktree"`
		Branch     string `json:"branch"`
		BaseBranch string `json:"baseBranch"`
		// TitleStyle is how the thread is named from its first request; TitleFormat is the custom style's format.
		TitleStyle  model.TitleStyle `json:"titleStyle"`
		TitleFormat string           `json:"titleFormat"`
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
	provider, _ := router.ResolveModelProvider(body.Model, body.Title)
	memberID := memberFromReq(r)
	newThread := model.Thread{
		ProjectID:       body.ProjectID,
		MemberID:        memberID,
		Title:           body.Title,
		Model:           body.Model,
		Provider:        provider,
		ExecutionTarget: body.ExecutionTarget,
		AccessMode:      body.AccessMode,
		ReasoningEffort: body.ReasoningEffort,
		TitleStyle:      body.TitleStyle,
		TitleFormat:     body.TitleFormat,
	}
	if body.Worktree {
		if proj.Kind == model.ProjectChats {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "worktree_needs_a_folder_project"})
			return
		}
		branch := strings.TrimSpace(body.Branch)
		if branch == "" {
			branch = "morph/" + time.Now().Format("0102-150405")
		}
		// Checking out a large repository takes longer than one git command's default limit.
		ctx, cancel := context.WithTimeout(r.Context(), 2*time.Minute)
		wtPath, err := gitops.CreateWorktree(ctx, proj.WorkspacePath, branch, body.BaseBranch)
		cancel()
		if err != nil {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
			return
		}
		newThread.Branch = branch
		newThread.WorktreePath = wtPath
	}
	th, err := s.createThread(r.Context(), proj, newThread, body.BaseBranch)
	if err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"thread": th})
}

func (s *Server) handleListMessages(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	before := strings.TrimSpace(r.URL.Query().Get("before"))
	limit := 0
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		if parsed, err := strconv.Atoi(rawLimit); err == nil && parsed > 0 {
			limit = parsed
		}
	}
	msgs, hasMore, total := s.listMessagesPaginated(id, before, limit)
	writeJSON(w, http.StatusOK, map[string]any{
		"thread":     th,
		"messages":   msgs,
		"artifacts":  s.store.ListArtifacts(th.ProjectID, id),
		"hasMore":    hasMore,
		"totalCount": total,
	})
}

// handlePatchThread changes a thread's settings and how the list shows it: title, model, access, reasoning,
// branch, folder, read state, archive and pin.
func (s *Server) handlePatchThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		Title           *string                    `json:"title"`
		Model           *string                    `json:"model"`
		AccessMode      *model.AccessMode          `json:"accessMode"`
		ReasoningEffort *model.ReasoningEffort     `json:"reasoningEffort"`
		Branch          *string                    `json:"branch"`
		WorktreePath    *string                    `json:"worktreePath"`
		UnreadCount     *int                       `json:"unreadCount"`
		Archived        *bool                      `json:"archived"`
		Pinned          *bool                      `json:"pinned"`
		Settled         *bool                      `json:"settled"`
		SnoozedUntil    json.RawMessage            `json:"snoozedUntil"`
		LinkedPRs       *[]model.ThreadLinkedPR    `json:"linkedPrs"`
		LinkedIssues    *[]model.ThreadLinkedIssue `json:"linkedIssues"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	var setSnoozed bool
	var snoozedVal string
	if len(body.SnoozedUntil) > 0 {
		setSnoozed = true
		trimmed := strings.TrimSpace(string(body.SnoozedUntil))
		if trimmed != "null" && trimmed != `""` {
			var sVal string
			if err := json.Unmarshal(body.SnoozedUntil, &sVal); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_snoozed_until"})
				return
			}
			snoozedVal = strings.TrimSpace(sVal)
		}
	}
	updated, err := s.store.MarkThread(id, func(t *model.Thread) {
		if body.Title != nil && strings.TrimSpace(*body.Title) != "" {
			t.Title = strings.TrimSpace(*body.Title)
		}
		if body.Model != nil && strings.TrimSpace(*body.Model) != "" {
			t.Model = strings.TrimSpace(*body.Model)
		}
		if body.AccessMode != nil && *body.AccessMode != "" {
			t.AccessMode = *body.AccessMode
		}
		if body.ReasoningEffort != nil && *body.ReasoningEffort != "" {
			t.ReasoningEffort = *body.ReasoningEffort
		}
		if body.Branch != nil {
			t.Branch = strings.TrimSpace(*body.Branch)
		}
		if body.WorktreePath != nil {
			t.WorktreePath = strings.TrimSpace(*body.WorktreePath)
		}
		if body.UnreadCount != nil && *body.UnreadCount >= 0 {
			t.UnreadCount = *body.UnreadCount
		}
		if body.Archived != nil {
			if !*body.Archived {
				t.ArchivedAt = ""
				t.SettledAt = ""
			} else if t.ArchivedAt == "" {
				t.ArchivedAt = time.Now().UTC().Format(time.RFC3339)
			}
		}
		if body.Pinned != nil {
			t.Pinned = *body.Pinned
		}
		if body.Settled != nil {
			if !*body.Settled {
				t.SettledAt = ""
			} else if t.SettledAt == "" {
				t.SettledAt = time.Now().UTC().Format(time.RFC3339)
			}
		}
		if setSnoozed {
			t.SnoozedUntil = snoozedVal
		}
		if body.LinkedPRs != nil {
			cp := make([]model.ThreadLinkedPR, len(*body.LinkedPRs))
			copy(cp, *body.LinkedPRs)
			t.LinkedPRs = cp
		}
		if body.LinkedIssues != nil {
			cp := make([]model.ThreadLinkedIssue, len(*body.LinkedIssues))
			copy(cp, *body.LinkedIssues)
			t.LinkedIssues = cp
		}
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": updated})
}

func (s *Server) handleRegenerateTitle(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	msgs := s.store.ListMessages(id)
	var parts []string
	var firstUser string
	for _, m := range msgs {
		c := strings.TrimSpace(m.Content)
		if c == "" {
			continue
		}
		if m.Role == "user" && firstUser == "" {
			firstUser = c
		}
		if len(parts) < 6 {
			if len([]rune(c)) > 300 {
				c = string([]rune(c)[:300]) + "..."
			}
			parts = append(parts, m.Role+": "+c)
		}
	}
	source := strings.Join(parts, "\n")
	if source == "" {
		source = th.Title
	}
	newTitle := ""
	if s.opts.Titler != nil && source != "" {
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		memberID := memberFromReq(r)
		serviceURL, serviceToken, err := s.titleService(memberID, id)
		if err == nil {
			var generated string
			generated, err = s.opts.Titler.GenerateTitle(ctx, harness.TitleRequest{
				MemberID:     memberID,
				ThreadID:     id,
				Request:      source,
				Style:        th.TitleStyle,
				Format:       th.TitleFormat,
				ServiceURL:   serviceURL,
				ServiceToken: serviceToken,
			})
			newTitle = strings.TrimSpace(generated)
		}
		if err != nil {
			log.Printf("morphcode: rename thread %s: %v", id, err)
		}
	}
	if newTitle == "" && firstUser != "" {
		newTitle = titleFromPrompt(firstUser)
	}
	if newTitle == "" {
		newTitle = th.Title
	}
	updated, err := s.store.MarkThread(id, func(t *model.Thread) {
		t.Title = newTitle
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": updated, "title": updated.Title})
}

func (s *Server) handleSendMessage(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		model.PromptInput
		// Background answers as soon as the turn starts; the reply then arrives on the thread's stream.
		Background bool `json:"background"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || body.Empty() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_prompt"})
		return
	}
	lt, ok := s.reserveTurn(id, r.Context())
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	started, err := s.startTurn(lt, th, memberFromReq(r), body.PromptInput)
	if err != nil {
		writeTurnError(w, err)
		return
	}
	if started.approval != nil {
		writeJSON(w, http.StatusOK, startedResponse(started))
		return
	}
	go started.run()

	if body.Background {
		writeJSON(w, http.StatusAccepted, startedResponse(started))
		return
	}

	// Older apps wait for the reply. Leaving early does not stop the turn.
	select {
	case <-lt.done:
	case <-r.Context().Done():
		return
	}
	if lt.err != nil {
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": lt.err.Error()})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{
		"thread":      lt.thread,
		"userMessage": started.userMessage,
		"reply":       lt.reply,
	})
}

// startedTurn is a request stored on its thread. run runs its turn; a request that needs a local approval
// first gets an approval and its reply instead.
type startedTurn struct {
	thread      model.Thread
	userMessage model.Message
	reply       model.Message
	approval    *model.Approval
	run         func()
}

var errProjectNotFound = errors.New("project_not_found")

// errThreadNotFound is a request for a thread deleted while the request was on its way.
var errThreadNotFound = errors.New("thread_not_found")

func writeTurnError(w http.ResponseWriter, err error) {
	status := http.StatusInternalServerError
	if errors.Is(err, errProjectNotFound) || errors.Is(err, errThreadNotFound) {
		status = http.StatusNotFound
	}
	writeJSON(w, status, map[string]any{"error": err.Error()})
}

// startTurn stores a request on the thread lt reserved and prepares its turn. The agent gets the earlier
// conversation for a provider session that starts without it, and the notes left since the last reply, such
// as a revert, in front of the request. lt is released when no turn runs.
func (s *Server) startTurn(lt *liveTurn, th model.Thread, memberID string, in model.PromptInput) (startedTurn, error) {
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil {
		s.releaseTurn(th.ID, lt)
		return startedTurn{}, errProjectNotFound
	}
	// A new request brings an archived, settled, or snoozed thread back into the active list.
	if th.ArchivedAt != "" || th.SettledAt != "" || th.SnoozedUntil != "" {
		if restored, err := s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.ArchivedAt = ""
			t.SettledAt = ""
			t.SnoozedUntil = ""
		}); err == nil {
			th = restored
		}
	}
	modelID := in.Model
	if modelID == "" {
		modelID = th.Model
	}
	target := in.ExecutionTarget
	if target == "" {
		target = th.ExecutionTarget
	}
	target = target.Normalized()
	accessMode := in.AccessMode
	if accessMode == "" {
		accessMode = th.AccessMode
		if accessMode == "" {
			accessMode = model.AccessDefaultPermissions
		}
	}
	effort := in.ReasoningEffort
	if effort == "" {
		effort = th.ReasoningEffort
		if effort == "" {
			effort = model.EffortMedium
		}
	}

	earlier := s.store.ListMessages(th.ID)
	notes, notesFrom := pendingNotes(lt.ctx, earlier)
	history := historySummary(lt.ctx, compactedHistory(earlier, notesFrom))
	sideContext := ""
	if th.IsSide() {
		th, sideContext, history = s.sideChatContext(lt.ctx, th, modelID, earlier, notesFrom)
	}
	prompt := in.Prompt
	if in.Resume {
		prompt = resumePrompt(lt.ctx, in.Prompt)
	}
	if notes != "" {
		prompt = i18n.T(lt.ctx, "[참고] ", "[Note] ") + notes + "\n\n" + prompt
	}
	if in.Resume {
		// The stored request and its files are already in the thread; the turn picks up where the restart left it.
		return s.prepareTurn(lt, th, proj, memberID, in, sideChatRequest(lt.ctx, sideContext, prompt), nil, modelID, target, accessMode, effort, history, model.Message{}), nil
	}
	// Files other than images reach every CLI as paths in the request; images go as images.
	attImages, attNote, attBlocks := s.attachmentInputs(lt.ctx, in.Attachments)
	if attNote != "" {
		prompt = strings.TrimSpace(prompt + "\n\n" + attNote)
	}

	userBlocks := imageBlocks(in.Images)
	userBlocks = append(userBlocks, attBlocks...)
	userMsg, err := s.store.AppendMessage(model.Message{
		ThreadID:        th.ID,
		Role:            "user",
		Content:         strings.TrimSpace(in.Prompt),
		Blocks:          userBlocks,
		Model:           modelID,
		ExecutionTarget: target,
		ReasoningEffort: effort,
		ScheduleID:      in.ScheduleID,
	})
	if err != nil {
		s.releaseTurn(th.ID, lt)
		if errors.Is(err, store.ErrNotFound) {
			return startedTurn{}, errThreadNotFound
		}
		return startedTurn{}, err
	}

	promptTitle := titleFromPrompt(in.Prompt)
	namedFromPrompt := false
	if _, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
		// Name a new tab from its first request right away, so it reads well while it runs.
		if (t.Title == "" || isDefaultThreadTitle(t.Title) || (t.IsSide() && isSideChatDefaultTitle(t.Title))) && promptTitle != "" {
			t.Title = promptTitle
			namedFromPrompt = true
		}
	}); err == nil && namedFromPrompt && s.opts.Titler != nil && th.TitleStyle != model.TitleStyleRequest && !th.IsSide() {
		go s.nameThread(th, memberID, in.Prompt, promptTitle)
	}
	promptForProvider := prompt
	targetProvider, _ := router.ResolveModelProvider(modelID, prompt)
	if delta := providerSwitchDeltaSummary(lt.ctx, earlier, targetProvider); delta != "" {
		promptForProvider = delta + "\n\n" + promptForProvider
	}
	promptForProvider = sideChatRequest(lt.ctx, sideContext, promptForProvider)
	return s.prepareTurn(lt, th, proj, memberID, in, promptForProvider, attImages, modelID, target, accessMode, effort, history, userMsg), nil
}

func isDefaultThreadTitle(title string) bool {
	return title == "새 작업" || title == "New Thread"
}

// providerSwitchDeltaSummary builds a concise delta summary of turns executed on another provider B
// since targetProvider A's last assistant message, so resuming A's session preserves A->B->A continuity.
func providerSwitchDeltaSummary(ctx context.Context, msgs []model.Message, targetProvider model.Provider) string {
	if targetProvider == "" || len(msgs) == 0 {
		return ""
	}
	lastTargetIdx := -1
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" && msgs[i].Provider == targetProvider {
			lastTargetIdx = i
			break
		}
	}
	if lastTargetIdx < 0 || lastTargetIdx >= len(msgs)-1 {
		return ""
	}
	hasOtherProvider := false
	for i := lastTargetIdx + 1; i < len(msgs); i++ {
		if msgs[i].Role == "assistant" && msgs[i].Provider != "" && msgs[i].Provider != targetProvider {
			hasOtherProvider = true
			break
		}
	}
	if !hasOtherProvider {
		return ""
	}
	var lines []string
	for i := lastTargetIdx + 1; i < len(msgs); i++ {
		m := msgs[i]
		content := strings.TrimSpace(m.Content)
		if content == "" {
			continue
		}
		if len([]rune(content)) > 400 {
			content = string([]rune(content)[:400]) + "..."
		}
		switch m.Role {
		case "user":
			lines = append(lines, i18n.T(ctx, "사용자: ", "User: ")+content)
		case "assistant":
			label := "Morph"
			if m.Provider != "" {
				label = fmt.Sprintf("Morph(%s)", m.Provider)
			}
			lines = append(lines, label+": "+content)
		}
	}
	if len(lines) == 0 {
		return ""
	}
	return i18n.T(ctx, "[이전 세션 이후 다른 모델에서 진행된 대화 요약]\n", "[Summary of conversation with another model since the previous session]\n") + strings.Join(lines, "\n")
}

// prepareTurn marks the thread running with the turn's settings and builds the turn that runs prompt, with the
// request's images and attachedImages, for the stored request in.Prompt.
func (s *Server) prepareTurn(lt *liveTurn, th model.Thread, proj model.Project, memberID string, in model.PromptInput, prompt string, attachedImages []model.ImageInput, modelID string, target model.ExecutionTarget, accessMode model.AccessMode, effort model.ReasoningEffort, history string, userMsg model.Message) startedTurn {
	serviceTier := strings.TrimSpace(in.ServiceTier)
	if serviceTier == "" {
		serviceTier = strings.TrimSpace(th.ServiceTier)
	}
	runningThread, _ := s.store.UpdateThread(th.ID, func(t *model.Thread) {
		t.Status = model.ThreadRunning
		t.Model = modelID
		t.ExecutionTarget = target
		t.AccessMode = accessMode
		t.ReasoningEffort = effort
		if !in.Resume {
			t.UnreadCount = 0
			t.ArchivedAt = ""
			t.SettledAt = ""
			t.SnoozedUntil = ""
		}
		if serviceTier != "" {
			t.ServiceTier = serviceTier
		}
	})

	workDir := proj.WorkspacePath
	if strings.TrimSpace(th.WorktreePath) != "" {
		workDir = th.WorktreePath
	}
	sessions := runningThread
	if sessions.ID == "" {
		sessions = th
	}
	threadID := th.ID
	settings := s.LoadHarnessSettings(memberID, th.ProjectID)
	globalInstr := harness.ResolveGlobalInstructions(s.opts.DataRoot, memberID, true, "")
	var historyImages []model.ImageInput
	for _, msg := range s.store.ListMessages(th.ID) {
		if msg.Role != "user" || msg.ID == userMsg.ID {
			continue
		}
		for _, blk := range msg.Blocks {
			if blk.Kind != model.BlockImage {
				continue
			}
			if blk.FilePath != "" || blk.ImageURL != "" || blk.ArtifactID != "" {
				historyImages = append(historyImages, model.ImageInput{
					ID:       blk.ArtifactID,
					Path:     blk.FilePath,
					URL:      blk.ImageURL,
					Name:     blk.Title,
					MimeType: blk.MimeType,
				})
			}
		}
	}
	req := harness.TurnRequest{
		MemberID:                 memberID,
		ProjectID:                th.ProjectID,
		WorkspacePath:            workDir,
		ThreadID:                 th.ID,
		Prompt:                   prompt,
		Images:                   slices.Concat(in.Images, attachedImages),
		HistoryImages:            historyImages,
		ModelID:                  modelID,
		ExecutionTarget:          target,
		AccessMode:               accessMode.Normalized(),
		ReasoningEffort:          effort,
		ServiceTier:              serviceTier,
		DataRoot:                 s.opts.DataRoot,
		MCPConfigPath:            filepath.Join(s.memberStateRoot(memberID), "mcp.json"),
		HistorySummary:           history,
		GlobalInstructions:       globalInstr.Content,
		GlobalInstructionsSource: globalInstr.SourcePath,
		IncludeAmbientHomeSkills: true,
		Unattended:               in.ScheduleID != "",
		ApprovalHandler:         s.requestToolApprovalDecision,
		ApprovalFeedbackHandler: s.requestToolApproval,
		QuestionHandler:         s.requestInteractiveQuestion,
		ProviderSessions:        maps.Clone(sessions.ProviderSessions),
		SideChat:                th.IsSide(),
		OnSessionID: func(provider model.Provider, sessionID, accountID string) {
			s.persistProviderSession(threadID, provider, sessionID, accountID)
		},
		NetworkSandbox:     settings.NetworkSandbox,
		AutoCompactEnabled: settings.AutoCompactEnabled,
		AutoCompactTokens:  settings.AutoCompactTokens,
		ProviderHarnesses:  settings.ProviderHarnesses,
		OrchestratorModel:  settings.OrchestratorModel,
		WorkerDefaultModel: settings.WorkerDefaultModel,
		WorkerEffort:       model.ReasoningEffort(settings.WorkerEffort),
		WorkerHarnesses:    settings.WorkerHarnesses,
		HookRunner:         s.turnHookRunner(memberID, th.ProjectID),
		ScheduleOps:        s.newTurnScheduleOps(memberID, th.ProjectID, th.ID, modelID, effort, accessMode),
	}
	s.attachPlugins(&req)
	// Input sent before the turn's first provider call goes through this request.
	lt.mu.Lock()
	lt.req = req
	lt.mu.Unlock()
	return startedTurn{
		thread:      runningThread,
		userMessage: userMsg,
		run:         func() { s.runTurn(lt, runningThread, in.Prompt, req) },
	}
}

// nameThread replaces a new thread's title, the opening words of its first request, with a short title made from
// the request, unless the member or the agent named the thread meanwhile.
// The thread's title style decides how the title reads.
func (s *Server) nameThread(th model.Thread, memberID, request, promptTitle string) {
	threadID := th.ID
	ctx, cancel := context.WithTimeout(s.langContext(memberID), 60*time.Second)
	defer cancel()
	serviceURL, serviceToken, err := s.titleService(memberID, threadID)
	title := ""
	if err == nil {
		title, err = s.opts.Titler.GenerateTitle(ctx, harness.TitleRequest{
			MemberID:     memberID,
			ThreadID:     threadID,
			Request:      request,
			Style:        th.TitleStyle,
			Format:       th.TitleFormat,
			ServiceURL:   serviceURL,
			ServiceToken: serviceToken,
		})
	}
	if err != nil {
		log.Printf("morphcode: name thread %s: %v", threadID, err)
		return
	}
	named := false
	updated, err := s.store.MarkThread(threadID, func(t *model.Thread) {
		if t.Title == promptTitle {
			t.Title = title
			named = true
		}
	})
	if err != nil || !named {
		return
	}
	s.broadcast(model.StreamEvent{Type: "title", ThreadID: threadID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
}

// titleFromPrompt is a tab title from the first request's opening words.
func titleFromPrompt(prompt string) string {
	runes := []rune(strings.Join(strings.Fields(prompt), " "))
	if len(runes) > 36 {
		runes = append(runes[:36], '…')
	}
	return string(runes)
}

// sessionTitleFits reports whether the agent's name for its session can replace the title made from the member's
// request. A request in Korean keeps a Korean title: agy names every session in English.
func sessionTitleFits(title, request string) bool {
	return !containsHangul(request) || containsHangul(title)
}

func containsHangul(s string) bool {
	for _, r := range s {
		if unicode.Is(unicode.Hangul, r) {
			return true
		}
	}
	return false
}

// reserveTurn claims the thread for a new turn, or reports that one is already running.
func (s *Server) reserveTurn(threadID string, base context.Context) (*liveTurn, bool) {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	if _, busy := s.turns[threadID]; busy || s.stopping {
		return nil, false
	}
	lt := newLiveTurn(base)
	s.turns[threadID] = lt
	return lt, true
}

func newLiveTurn(base context.Context) *liveTurn {
	ctx, cancel := context.WithCancel(i18n.WithLang(context.Background(), i18n.FromContext(base)))
	return &liveTurn{
		ctx:       ctx,
		cancel:    cancel,
		startedAt: time.Now(),
		done:      make(chan struct{}),
		timeline:  harness.NewTurnTimeline(),
	}
}

// releaseTurn frees a thread reserved for a turn that does not run. Input sent to it afterwards starts a
// turn of its own.
func (s *Server) releaseTurn(threadID string, lt *liveTurn) {
	s.turnMu.Lock()
	if s.turns[threadID] == lt {
		delete(s.turns, threadID)
	}
	s.turnMu.Unlock()
	lt.mu.Lock()
	lt.finished = true
	lt.mu.Unlock()
	lt.cancel()
}

func (s *Server) turnFor(threadID string) *liveTurn {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	return s.turns[threadID]
}

// runTurn runs one turn to its end, stores the reply with the turn's work log and the files it changed, and
// tells every stream how the turn ended. Input sent into the turn while a provider call runs, when the agent
// cannot take it mid-call, stops that call and continues the turn with the input in the same session. A
// stopped turn keeps the work it did; a failed one keeps it with the error. A turn that answers starts the
// thread's next queued request.
// preTurnSnapshotTimeout bounds how long runTurn waits for the pre-turn workspace snapshot
// before cancelling it and skipping checkpoint creation for that turn.
var preTurnSnapshotTimeout = 1500 * time.Millisecond

// preTurnSnapshot snapshots the turn's folder for its checkpoint, giving up after preTurnSnapshotTimeout. A side
// chat takes none: it changes no files, and its parent may be changing them right now.
func (s *Server) preTurnSnapshot(lt *liveTurn, th model.Thread, dir string) (checkpoint.Snapshot, error) {
	if th.IsSide() {
		return checkpoint.Snapshot{}, errSideChatNoCheckpoint
	}
	type snapResult struct {
		snap checkpoint.Snapshot
		err  error
	}
	snapCtx, snapCancel := context.WithCancel(lt.ctx)
	snapCh := make(chan snapResult, 1)
	go func() {
		b, e := s.snapshotWorkspace(snapCtx, dir)
		snapCh <- snapResult{snap: b, err: e}
	}()
	timer := time.NewTimer(preTurnSnapshotTimeout)
	select {
	case sr := <-snapCh:
		timer.Stop()
		snapCancel()
		if sr.err != nil && lt.ctx.Err() == nil {
			log.Printf("checkpoint: thread %s: snapshot before the turn: %v", th.ID, sr.err)
		}
		return sr.snap, sr.err
	case <-timer.C:
		// Never let snapshotWorkspace keep running concurrently while the turn edits files;
		// cancel immediately and skip checkpoint creation for this turn.
		snapCancel()
		if lt.ctx.Err() == nil {
			log.Printf("checkpoint: thread %s: snapshot before the turn timed out after %v; skipping checkpoint", th.ID, preTurnSnapshotTimeout)
		}
		return checkpoint.Snapshot{}, context.Canceled
	}
}

func (s *Server) runTurn(lt *liveTurn, th model.Thread, request string, req harness.TurnRequest) {
	defer close(lt.done)
	defer lt.cancel()

	before, snapErr := s.preTurnSnapshot(lt, th, req.WorkspacePath)

	var res *harness.TurnResult
	var runErr error
	if lt.ctx.Err() != nil {
		runErr = lt.ctx.Err()
	} else {
		for first := true; ; first = false {
			callCtx, interrupt := context.WithCancel(lt.ctx)
			lt.mu.Lock()
			if len(lt.pendingInput) > 0 {
				req = s.withInput(lt.ctx, req, request, lt.pendingInput, first)
				lt.pendingInput = nil
			}
			lt.req = req
			lt.interrupt = interrupt
			lt.mu.Unlock()

			res, runErr = s.orch.Dispatch(callCtx, req, func(ev model.StreamEvent) {
				s.observeTurnEvent(th.ID, ev)
				s.publishTurn(lt, ev)
			})
			interrupt()

			lt.mu.Lock()
			lt.interrupt = nil
			lt.closing = len(lt.pendingInput) == 0 || lt.ctx.Err() != nil
			closing := lt.closing
			lt.mu.Unlock()
			if closing {
				break
			}
		}
	}
	stopped := runErr != nil && lt.ctx.Err() != nil

	lt.mu.Lock()
	paused := stopped && lt.pausing
	var answer string
	var steps []model.TurnBlock
	if runErr == nil {
		answer, steps = lt.timeline.Finish(res.ResponseText)
	} else {
		steps = lt.timeline.WorkLog()
	}
	undelivered := lt.pendingInput
	lt.pendingInput = nil
	lt.mu.Unlock()

	var checkpointID string
	var fileChanges []model.GitFileChange
	if timelineHasWorkspaceMutation(steps) && snapErr == nil {
		timeout := checkpointTimeout
		if stopped {
			timeout = 2 * time.Second
		}
		checkpointID, fileChanges = s.recordTurnFilesWithTimeout(th.ID, before, req.WorkspacePath, timeout)
	}
	if checkpointID == "" && lt.priorCheckpointID != "" {
		checkpointID = lt.priorCheckpointID
	}
	fileChanges = mergeTurnFileChanges(lt.priorFileChanges, fileChanges)
	if len(undelivered) > 0 {
		// Input the agent never got, because the turn was stopped first, waits at the front of the queue.
		items := make([]model.QueuedPrompt, 0, len(undelivered))
		for _, in := range undelivered {
			items = append(items, s.newQueuedPrompt(in))
		}
		s.turnMu.Lock()
		_, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) { t.Queue = slices.Concat(items, t.Queue) })
		s.turnMu.Unlock()
	}

	now := time.Now().UTC().Format(time.RFC3339)
	reply := model.Message{
		ThreadID:        th.ID,
		Role:            "assistant",
		Model:           req.ModelID,
		ExecutionTarget: req.ExecutionTarget,
		AccessMode:      req.AccessMode,
		ReasoningEffort: req.ReasoningEffort,
		CheckpointID:    checkpointID,
		FileChanges:     fileChanges,
	}
	if th.IsSide() {
		// A side chat runs in Plan mode only to stay read-only: its answers are no plans, even once it is a thread.
		reply.AccessMode = ""
	}
	routedID, routedLabel := "", ""

	switch {
	case runErr == nil:
		// Images the answer shows or the turn wrote into the workspace. A side chat writes none, and the images its
		// parent writes meanwhile in the same folder are the parent's.
		imagesSince := lt.startedAt
		if th.IsSide() {
			imagesSince = time.Time{}
		}
		steps = append(steps, s.collectTurnImages(th.ProjectID, th.ID, req.MemberID, req.WorkspacePath, answer, imagesSince)...)
		provider, _ := router.ResolveModelProvider(req.ModelID, req.Prompt)
		reply.Content = answer
		reply.Blocks = steps
		reply.Provider = provider
		reply.RoutedAccount = routedLabel
		if res.ActualModelID != "" {
			reply.Model = res.ActualModelID
		}
		lt.reply, _ = s.store.AppendMessage(reply)
		promptTitle := titleFromPrompt(request)
		// The next queued request is taken under the lock that queues requests, so none is left waiting on a
		// thread with no turn. A turn the member stopped leaves the queue as it is.
		var queued *model.QueuedPrompt
		var next *liveTurn
		var clearContextPlanPrompt string
		var clearContextMode model.AccessMode
		if res.PlanApprovedClearContext && strings.TrimSpace(res.ApprovedPlan) != "" && lt.ctx.Err() == nil && !th.IsSide() {
			clearContextMode = res.TargetAccessMode
			if clearContextMode == "" || clearContextMode == model.AccessPlan {
				clearContextMode = model.AccessDefaultPermissions
			}
			clearContextPlanPrompt = i18n.T(lt.ctx,
				"승인된 구현 계획에 따라 새 컨텍스트에서 바로 구현을 진행해 주세요:\n\n",
				"Please proceed with implementing the approved plan in a fresh context:\n\n",
			) + strings.TrimSpace(res.ApprovedPlan)
		}
		s.turnMu.Lock()
		if s.turns[th.ID] == lt {
			delete(s.turns, th.ID)
		}
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadIdle
			t.ResumeCount = 0
			t.PausedTurn = nil
			t.Provider = provider
			t.LastActiveProvider = provider
			t.RoutedAccountID = routedID
			t.RoutedAccountLabel = routedLabel
			if !th.IsSide() {
				t.UnreadCount++
			}
			if res.Usage != nil {
				usage := *res.Usage
				t.Usage = &usage
			}
			if title := strings.TrimSpace(res.SessionTitle); title != "" && (t.Title == promptTitle || isDefaultThreadTitle(t.Title)) && sessionTitleFits(title, request) {
				t.Title = title
			}
			if clearContextPlanPrompt != "" {
				t.AccessMode = clearContextMode
				if len(t.ProviderSessions) > 0 {
					cloned := maps.Clone(t.ProviderSessions)
					delete(cloned, string(provider))
					t.ProviderSessions = cloned
				}
			} else if len(t.Queue) > 0 && lt.ctx.Err() == nil {
				head := t.Queue[0]
				queued = &head
				t.Queue = t.Queue[1:]
			}
		})
		if clearContextPlanPrompt != "" {
			next = newLiveTurn(s.langContext(req.MemberID))
			s.turns[th.ID] = next
		} else if queued != nil {
			next = newLiveTurn(s.langContext(req.MemberID))
			s.turns[th.ID] = next
		}
		s.turnMu.Unlock()
		var runNext func()
		if clearContextPlanPrompt != "" {
			started, err := s.startTurn(next, lt.thread, req.MemberID, model.PromptInput{
				Prompt:          clearContextPlanPrompt,
				Model:           req.ModelID,
				ExecutionTarget: req.ExecutionTarget,
				AccessMode:      clearContextMode,
				ReasoningEffort: req.ReasoningEffort,
			})
			if err != nil {
				log.Printf("plan_clear_context: thread %s: %v", th.ID, err)
			} else {
				lt.thread = started.thread
				runNext = started.run
			}
		} else if queued != nil {
			started, err := s.startTurn(next, lt.thread, req.MemberID, queued.PromptInput)
			if err != nil {
				log.Printf("queue: thread %s: start %s: %v", th.ID, queued.ID, err)
			} else {
				lt.thread = started.thread
				runNext = started.run
			}
		}
		// Providers without native CLI auto-compaction (such as DeepSeek) compact before `done` closes
		// the stream so clients receive `auto_compacted` and the reduced context size immediately.
		if runNext == nil && !s.orch.HasNativeAutoCompact(provider) && res.Usage != nil && res.Usage.ContextWindow > 0 {
			cmpCtx, cmpCancel := context.WithTimeout(s.langContext(req.MemberID), 90*time.Second)
			compacted, err := s.MaybeAutoCompact(cmpCtx, req.MemberID, th.ID)
			cmpCancel()
			if err != nil {
				log.Printf("auto_compact: thread %s: %v", th.ID, err)
			} else if compacted {
				if latest, err := s.store.GetThread(th.ID); err == nil {
					lt.thread = latest
				}
			}
		}
		// The done event carries the thread with the queued request already running, so a client follows it.
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "done", ThreadID: th.ID, MessageID: lt.reply.ID, Message: &lt.reply, Thread: &lt.thread, Account: routedLabel, Timestamp: now})
		if runNext != nil {
			go runNext()
		} else {
			if req.HookRunner != nil && !th.IsSide() {
				scopeFilter := ""
				if provider == model.ProviderClaude {
					scopeFilter = "project"
				}
				go req.HookRunner(s.langContext(req.MemberID), harness.HookInvocation{
					Event:         "Stop",
					Message:       answer,
					WorkspacePath: req.WorkspacePath,
					MemberID:      req.MemberID,
					ProjectID:     req.ProjectID,
					ThreadID:      th.ID,
					Provider:      provider,
					ScopeFilter:   scopeFilter,
				})
			}
		}
	case paused:
		// Keep the thread running and persist the work log on the thread itself instead of posting an
		// interruption message. The next daemon seeds its timeline from PausedTurn and resumes seamlessly.
		pausedState := &model.PausedTurnState{
			Blocks:       steps,
			StartedAt:    lt.startedAt.UTC().Format(time.RFC3339),
			CheckpointID: checkpointID,
			FileChanges:  fileChanges,
		}
		if updated, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
			t.PausedTurn = pausedState
		}); err == nil {
			lt.thread = updated
		} else {
			lt.thread, _ = s.store.GetThread(th.ID)
		}
		s.finishPausedTurn(lt, th.ID)
	case stopped:
		reply.Content = i18n.T(lt.ctx, "작업을 중지했습니다.", "Task stopped.")
		reply.Blocks = steps
		lt.reply, _ = s.store.AppendMessage(reply)
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadIdle
			t.ResumeCount = 0
			t.PausedTurn = nil
		})
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "done", ThreadID: th.ID, MessageID: lt.reply.ID, Message: &lt.reply, Thread: &lt.thread, Timestamp: now})
	default:
		errText := redactCredentials(runErr.Error())
		if runes := []rune(errText); len(runes) > 600 {
			errText = string(runes[:600]) + "…"
		}
		if errText == "" {
			reply.Content = i18n.T(lt.ctx, "작업이 실패했습니다.", "Task failed.")
		} else {
			reply.Content = i18n.T(lt.ctx, "작업이 실패했습니다.\n\n", "Task failed.\n\n") + errText
		}
		reply.Blocks = steps
		lt.err = errors.New(errText)
		lt.reply, _ = s.store.AppendMessage(reply)
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadError
			t.ResumeCount = 0
			t.PausedTurn = nil
			if !th.IsSide() {
				t.UnreadCount++
			}
		})
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "error", ThreadID: th.ID, MessageID: lt.reply.ID, Message: &lt.reply, Thread: &lt.thread, Error: errText, Timestamp: now})
	}
}

var urlCredentialsRe = regexp.MustCompile(`([A-Za-z][A-Za-z0-9+.-]*://)[^\s/@:]+:[^\s/@]+@`)

// redactCredentials hides user:password pairs inside URLs, such as proxy addresses in CLI errors.
func redactCredentials(s string) string {
	return urlCredentialsRe.ReplaceAllString(s, "${1}***@")
}

// publishTurn records ev in the turn's timeline and sends it to the thread's streams in the same order.
func (s *Server) publishTurn(lt *liveTurn, ev model.StreamEvent) {
	lt.mu.Lock()
	defer lt.mu.Unlock()
	if lt.finished {
		return
	}
	if lt.timeline.Apply(&ev) {
		s.broadcast(ev)
	}
}

// publish sends ev through the thread's running turn when there is one, so the turn's work log keeps it.
func (s *Server) publish(ev model.StreamEvent) {
	if lt := s.turnFor(ev.ThreadID); lt != nil {
		s.publishTurn(lt, ev)
		return
	}
	s.broadcast(ev)
}

// finishTurn frees the thread for its next turn and sends the turn's last event. The store already holds
// the reply, so a client that subscribes after this sees the thread's final status instead of a snapshot.
func (s *Server) finishTurn(lt *liveTurn, threadID string, ev model.StreamEvent) {
	s.turnMu.Lock()
	if s.turns[threadID] == lt {
		delete(s.turns, threadID)
	}
	s.turnMu.Unlock()
	lt.mu.Lock()
	lt.finished = true
	s.broadcast(ev)
	lt.mu.Unlock()
}

// finishPausedTurn releases a turn paused for a daemon restart and closes open SSE streams without sending a
// terminal done event, so connected clients keep their live run open and reconnect cleanly after restart.
func (s *Server) finishPausedTurn(lt *liveTurn, threadID string) {
	s.turnMu.Lock()
	if s.turns[threadID] == lt {
		delete(s.turns, threadID)
	}
	s.turnMu.Unlock()
	lt.mu.Lock()
	lt.finished = true
	s.closeSubscribers(threadID)
	lt.mu.Unlock()
}

func mergeTurnFileChanges(prior, current []model.GitFileChange) []model.GitFileChange {
	if len(prior) == 0 {
		return current
	}
	if len(current) == 0 {
		return append([]model.GitFileChange(nil), prior...)
	}
	merged := make([]model.GitFileChange, 0, len(prior)+len(current))
	index := make(map[string]int, len(prior)+len(current))
	for _, fc := range prior {
		index[fc.Path] = len(merged)
		merged = append(merged, fc)
	}
	for _, fc := range current {
		if pos, ok := index[fc.Path]; ok {
			merged[pos] = fc
		} else {
			index[fc.Path] = len(merged)
			merged = append(merged, fc)
		}
	}
	return merged
}

func (s *Server) handleExecCommand(w http.ResponseWriter, r *http.Request) {
	proj, ok := s.memberProject(r, r.PathValue("id"))
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	var body struct {
		ThreadID string `json:"threadId"`
		Command  string `json:"command"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil || strings.TrimSpace(body.Command) == "" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "empty_command"})
		return
	}
	if body.ThreadID != "" {
		if _, ok := s.memberThread(r, body.ThreadID); !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
			return
		}
	}
	workDir, ok := s.resolveProjectWorkDir(r, proj.ID, body.ThreadID)
	if !ok {
		workDir = proj.WorkspacePath
	}

	ctx, cancel := context.WithTimeout(r.Context(), 60*time.Second)
	defer cancel()
	stdout, stderr, exitCode, runErr := harness.RunWorkspaceCommandWithEnv(ctx, workDir, body.Command, nil)
	if runErr != nil {
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": runErr.Error()})
		return
	}

	status := "ok"
	if exitCode != 0 {
		status = "error"
	}
	block := model.TurnBlock{
		ID:       fmt.Sprintf("blk-term-%d", time.Now().UnixNano()),
		Kind:     model.BlockTerminal,
		Title:    body.Command,
		Command:  body.Command,
		Stdout:   stdout,
		Stderr:   stderr,
		ExitCode: &exitCode,
		Status:   status,
	}
	if body.ThreadID != "" {
		_, _ = s.store.AppendMessage(model.Message{
			ThreadID: body.ThreadID,
			Role:     "assistant",
			Content:  "",
			Blocks:   []model.TurnBlock{block},
		})
		s.broadcast(model.StreamEvent{
			Type:      "terminal",
			ThreadID:  body.ThreadID,
			Block:     &block,
			Timestamp: time.Now().UTC().Format(time.RFC3339),
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"block": block, "exitCode": exitCode, "stdout": stdout, "stderr": stderr})
}

func (s *Server) handleStreamThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")

	ch, snapshot := s.subscribe(id)
	defer s.unsubscribe(id, ch)

	write := func(ev model.StreamEvent) {
		raw, _ := json.Marshal(ev)
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", ev.Type, string(raw))
		flusher.Flush()
	}
	// ready tells the client whether a turn is still running; a client that missed the end of a turn
	// learns from it that the reply is already stored.
	ready := model.StreamEvent{Type: "ready", ThreadID: id, Timestamp: time.Now().UTC().Format(time.RFC3339)}
	if th, err := s.store.GetThread(id); err == nil {
		ready.Thread = &th
	}
	write(ready)
	if snapshot != nil {
		write(*snapshot)
	}

	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
			_, _ = fmt.Fprint(w, "event: ping\ndata: {}\n\n")
			flusher.Flush()
		case ev, open := <-ch:
			if !open {
				// Dropped for falling behind; the client reconnects and resyncs from a snapshot.
				return
			}
			write(ev)
		}
	}
}

// workspaceChangeDelay gathers changes that land together, such as a turn's reply and its thread, into one event.
const workspaceChangeDelay = 100 * time.Millisecond

// handleWorkspaceEvents tells the Morph app on this Mac each time the workspace changes, so the app and the
// member's listening phones show a thread the moment it starts, ends, moves or is archived. An event only says
// that something changed; the app reads the state itself.
func (s *Server) handleWorkspaceEvents(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		http.Error(w, "streaming unsupported", http.StatusInternalServerError)
		return
	}
	w.Header().Set("Content-Type", "text/event-stream")
	w.Header().Set("Cache-Control", "no-cache")
	w.Header().Set("Connection", "keep-alive")
	write := func(kind string) {
		_, _ = fmt.Fprintf(w, "event: %s\ndata: {\"type\":%q}\n\n", kind, kind)
		flusher.Flush()
	}

	memberID := memberFromReq(r)
	changed := s.store.ChangedForMember(memberID)
	write("ready")
	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
			write("ping")
		case <-changed:
			select {
			case <-r.Context().Done():
				return
			case <-time.After(workspaceChangeDelay):
			}
			// A change from here on wakes the next round. The ones before are in the state the app reads now.
			changed = s.store.ChangedForMember(memberID)
			write("changed")
		}
	}
}

func (s *Server) handleCancelThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if lt := s.turnFor(id); lt != nil {
		// The turn stores what it did and sends done once its adapter stops.
		lt.cancel()
		writeJSON(w, http.StatusOK, map[string]any{"cancelled": true})
		return
	}
	_, _ = s.store.UpdateThread(id, func(t *model.Thread) {
		if t.Status == model.ThreadRunning || t.Status == model.ThreadAwaitingApproval {
			t.Status = model.ThreadIdle
		}
	})
	writeJSON(w, http.StatusOK, map[string]any{"cancelled": false})
}
