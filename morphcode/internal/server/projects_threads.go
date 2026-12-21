package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"maps"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode"

	"github.com/anymorph-ai/morph-code/morphcode/internal/checkpoint"
	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func (s *Server) handleListProjects(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"projects": s.listMemberProjects(memberFromReq(r))})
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
		if s.opts.LocalOnly {
			for _, p := range s.listMemberProjects(memberID) {
				if p.Kind == model.ProjectFolder && filepath.Clean(p.WorkspacePath) == body.WorkspacePath {
					writeJSON(w, http.StatusOK, map[string]any{"project": p})
					return
				}
			}
		}
		if s.isLocalMacBridge() {
			body.RepoURL = folderRepoURL(r.Context(), body.WorkspacePath)
		}
	} else {
		slug := strings.ReplaceAll(strings.ToLower(strings.TrimSpace(body.Name)), " ", "-")
		if slug == "" {
			slug = "workspace"
		}
		body.WorkspacePath = filepath.Join(s.memberWorkspaceRoot(memberID), slug)
		if existing, ok := s.store.FolderProject(memberID, body.WorkspacePath); ok {
			writeJSON(w, http.StatusOK, map[string]any{"project": existing})
			return
		}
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
	memberID := memberFromReq(r)
	projectID := r.URL.Query().Get("projectId")
	// Side chats belong to their parent's view; a client that shows them asks for them.
	// Subagent threads stay out of regular thread lists unless explicitly requested.
	includeSide := r.URL.Query().Get("includeSide") == "true"
	includeSubagent := r.URL.Query().Get("includeSubagent") == "true"

	etag := s.listThreadsETag(memberID, projectID, includeSide, includeSubagent)
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}

	threads := s.listMemberThreads(memberID, projectID)
	threads = slices.DeleteFunc(threads, func(t model.Thread) bool {
		if t.IsSide() && !includeSide {
			return true
		}
		if t.IsSubagent() && !includeSubagent {
			return true
		}
		return false
	})
	writeJSON(w, http.StatusOK, map[string]any{
		"threads": wireThreads(threads),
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
	provider, _ := s.resolveModelProvider(body.Model, body.Title)
	memberID := memberFromReq(r)
	newThread := model.Thread{
		ProjectID:       body.ProjectID,
		MemberID:        memberID,
		Title:           body.Title,
		Model:           body.Model,
		Provider:        provider,
		ExecutionTarget: body.ExecutionTarget,
		AccessMode:      body.AccessMode.Normalized(),
		ReasoningEffort: body.ReasoningEffort,
		TitleStyle:      body.TitleStyle,
		TitleFormat:     body.TitleFormat,
	}
	if s.cloudRepoOf(proj) != "" {
		// createThread makes the thread's worktree in the server's clone of the repository.
		newThread.Branch = strings.TrimSpace(body.Branch)
	} else if body.Worktree {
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
		writeThreadError(w, err)
		return
	}
	if th.WorktreePath != "" {
		// morph.json runOnWorktreeCreate scripts: sync ones finish before the response, async ones keep running.
		s.runWorktreeCreateHooks(proj, th)
	}
	writeJSON(w, http.StatusCreated, map[string]any{"thread": wireThread(th)})
}

func sanitizeETagToken(s string) string {
	return strings.ReplaceAll(strings.ReplaceAll(s, `"`, ""), "\n", "")
}

func messagesETag(threadID, updatedAt string, count int, lastMsgID, before string, limit int, after string, rev uint64) string {
	return fmt.Sprintf(
		`W/"msg-%s-%s-%d-%s-%s-%d-%s-%d"`,
		sanitizeETagToken(threadID),
		sanitizeETagToken(updatedAt),
		count,
		sanitizeETagToken(lastMsgID),
		sanitizeETagToken(before),
		limit,
		sanitizeETagToken(after),
		rev,
	)
}

func (s *Server) handleListMessages(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	// Snapshot thread revision before reading thread/messages so concurrent mutations during the
	// handler never cause a stale response to be tagged with a newer revision.
	rev := s.store.ThreadRevision(id)
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	before := strings.TrimSpace(r.URL.Query().Get("before"))
	after := strings.TrimSpace(r.URL.Query().Get("after"))
	limit := 0
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		if parsed, err := strconv.Atoi(rawLimit); err == nil && parsed > 0 {
			limit = parsed
		}
	}
	count, lastMsgID := s.store.MessageSummary(id)
	etag := messagesETag(id, th.UpdatedAt, count, lastMsgID, before, limit, after, rev)
	w.Header().Set("ETag", etag)
	if etagMatches(r.Header.Get("If-None-Match"), etag) {
		w.WriteHeader(http.StatusNotModified)
		return
	}

	threadApprovals := s.listThreadApprovals(memberFromReq(r), id)
	wireTh := wireThread(th)
	if after != "" {
		if deltaMsgs, total, found := s.store.ListMessagesAfter(id, after); found {
			writeJSON(w, http.StatusOK, map[string]any{
				"thread":     wireTh,
				"messages":   wireMessages(deltaMsgs),
				"artifacts":  s.store.ListArtifacts(th.ProjectID, id),
				"approvals":  threadApprovals,
				"hasMore":    false,
				"totalCount": total,
				"isDelta":    true,
			})
			return
		}
		msgs, hasMore, total, cursorInvalidated := s.listMessagesPaginated(id, before, limit)
		resp := map[string]any{
			"thread":     wireTh,
			"messages":   wireMessages(msgs),
			"artifacts":  s.store.ListArtifacts(th.ProjectID, id),
			"approvals":  threadApprovals,
			"hasMore":    hasMore,
			"totalCount": total,
			"isDelta":    false,
		}
		if cursorInvalidated {
			resp["cursorInvalidated"] = true
		}
		writeJSON(w, http.StatusOK, resp)
		return
	}

	msgs, hasMore, total, cursorInvalidated := s.listMessagesPaginated(id, before, limit)
	resp := map[string]any{
		"thread":     wireTh,
		"messages":   wireMessages(msgs),
		"artifacts":  s.store.ListArtifacts(th.ProjectID, id),
		"approvals":  threadApprovals,
		"hasMore":    hasMore,
		"totalCount": total,
	}
	if cursorInvalidated {
		resp["cursorInvalidated"] = true
	}
	writeJSON(w, http.StatusOK, resp)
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
		Title                *string                    `json:"title"`
		Model                *string                    `json:"model"`
		AccessMode           *model.AccessMode          `json:"accessMode"`
		ReasoningEffort      *model.ReasoningEffort     `json:"reasoningEffort"`
		Branch               *string                    `json:"branch"`
		WorktreePath         *string                    `json:"worktreePath"`
		UnreadCount          *int                       `json:"unreadCount"`
		Archived             *bool                      `json:"archived"`
		Pinned               *bool                      `json:"pinned"`
		Settled              *bool                      `json:"settled"`
		SnoozedUntil         json.RawMessage            `json:"snoozedUntil"`
		SnoozedScheduleID    json.RawMessage            `json:"snoozedScheduleId"`
		CancelLinkedSchedule *bool                      `json:"cancelLinkedSchedule"`
		Review               *string                    `json:"review"`
		ReviewReason         *string                    `json:"reviewReason"`
		LinkedPRs            *[]model.ThreadLinkedPR    `json:"linkedPrs"`
		LinkedIssues         *[]model.ThreadLinkedIssue `json:"linkedIssues"`
		MemoryMode           *string                    `json:"memoryMode"`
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
	var setSnoozedSchedule bool
	var snoozedScheduleVal string
	var linkedScheduleNextRun string
	if len(body.SnoozedScheduleID) > 0 {
		setSnoozedSchedule = true
		trimmed := strings.TrimSpace(string(body.SnoozedScheduleID))
		if trimmed != "null" && trimmed != `""` {
			var sVal string
			if err := json.Unmarshal(body.SnoozedScheduleID, &sVal); err != nil {
				writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_snoozed_schedule_id"})
				return
			}
			snoozedScheduleVal = strings.TrimSpace(sVal)
			if snoozedScheduleVal != "" {
				sc, err := s.store.GetSchedule(snoozedScheduleVal)
				if err != nil || sc.MemberID != memberFromReq(r) {
					writeJSON(w, http.StatusNotFound, map[string]any{"error": "schedule_not_found"})
					return
				}
				if sc.ThreadID != id {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": "schedule_not_bound_to_thread"})
					return
				}
				if !sc.Enabled || strings.TrimSpace(sc.NextRunAt) == "" {
					writeJSON(w, http.StatusBadRequest, map[string]any{"error": "schedule_has_no_upcoming_run"})
					return
				}
				linkedScheduleNextRun = sc.NextRunAt
			}
		}
	}
	var reviewAction string
	if body.Review != nil {
		reviewAction = strings.ToLower(strings.TrimSpace(*body.Review))
		switch reviewAction {
		case "", "dismiss", "request":
		default:
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_review_action"})
			return
		}
	}
	var titleChanged bool
	var linkedIssuesChanged bool
	var previousLinkedKeys map[string]bool
	var orphanWakeupScheduleID string
	// wasActive records whether the thread was neither settled nor archived before this patch.
	var wasActive bool
	retireDue := s.worktreeRetireDue()
	updated, err := s.store.MarkThread(id, func(t *model.Thread) {
		wasActive = t.ArchivedAt == "" && t.SettledAt == ""
		if body.Title != nil && strings.TrimSpace(*body.Title) != "" {
			t.Title = strings.TrimSpace(*body.Title)
			t.TitleLocked = true
			t.PendingTitleRefine = false
			titleChanged = true
		}
		if body.Model != nil && strings.TrimSpace(*body.Model) != "" {
			t.Model = strings.TrimSpace(*body.Model)
		}
		if body.AccessMode != nil && strings.TrimSpace(string(*body.AccessMode)) != "" {
			t.AccessMode = body.AccessMode.Normalized()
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
			} else {
				if t.ArchivedAt == "" {
					t.ArchivedAt = time.Now().UTC().Format(time.RFC3339)
				}
				if t.SnoozedScheduleID != "" {
					orphanWakeupScheduleID = t.SnoozedScheduleID
				}
				t.SnoozedUntil = ""
				t.SnoozedScheduleID = ""
				clearThreadReview(t)
			}
		}
		if body.Pinned != nil {
			t.Pinned = *body.Pinned
		}
		if body.MemoryMode != nil {
			mode := strings.ToLower(strings.TrimSpace(*body.MemoryMode))
			switch mode {
			case "", "inherit":
				t.MemoryMode = ""
			case "team_only", "read_only", "off":
				t.MemoryMode = mode
			}
		}
		if body.Settled != nil {
			if !*body.Settled {
				t.SettledAt = ""
			} else if t.SettledAt == "" {
				t.SettledAt = time.Now().UTC().Format(time.RFC3339)
			}
		}
		if setSnoozedSchedule {
			if t.SnoozedScheduleID != "" && t.SnoozedScheduleID != snoozedScheduleVal {
				orphanWakeupScheduleID = t.SnoozedScheduleID
			}
			if snoozedScheduleVal == "" {
				t.SnoozedScheduleID = ""
				if !setSnoozed {
					t.SnoozedUntil = ""
				}
			} else {
				t.SnoozedScheduleID = snoozedScheduleVal
				t.SnoozedUntil = linkedScheduleNextRun
				clearThreadReview(t)
			}
		}
		if setSnoozed {
			if snoozedVal == "" {
				if t.SnoozedScheduleID != "" && (!setSnoozedSchedule || snoozedScheduleVal == "") {
					orphanWakeupScheduleID = t.SnoozedScheduleID
					t.SnoozedScheduleID = ""
				}
				t.SnoozedUntil = ""
			} else if !setSnoozedSchedule || snoozedScheduleVal == "" {
				if t.SnoozedScheduleID != "" {
					orphanWakeupScheduleID = t.SnoozedScheduleID
					t.SnoozedScheduleID = ""
				}
				t.SnoozedUntil = snoozedVal
				clearThreadReview(t)
			}
		}
		switch reviewAction {
		case "dismiss":
			clearThreadReview(t)
		case "request":
			t.ReviewRequestedAt = time.Now().UTC().Format(time.RFC3339)
			if body.ReviewReason != nil && strings.TrimSpace(*body.ReviewReason) != "" {
				t.ReviewReason = strings.TrimSpace(*body.ReviewReason)
			} else if t.ReviewReason == "" {
				t.ReviewReason = model.ReviewReasonSnoozeExpired
			}
		}
		if body.LinkedPRs != nil {
			cp := make([]model.ThreadLinkedPR, len(*body.LinkedPRs))
			copy(cp, *body.LinkedPRs)
			t.LinkedPRs = cp
		}
		if body.LinkedIssues != nil {
			previousLinkedKeys = make(map[string]bool, len(t.LinkedIssues))
			for _, iss := range t.LinkedIssues {
				if k := strings.ToUpper(strings.TrimSpace(iss.Key)); k != "" {
					previousLinkedKeys[k] = true
				}
			}
			cp := make([]model.ThreadLinkedIssue, len(*body.LinkedIssues))
			copy(cp, *body.LinkedIssues)
			t.LinkedIssues = cp
			linkedIssuesChanged = true
		}
		// A thread archived or settled now has its worktree cleaned up after a wait that leaves time to undo it; one
		// brought back keeps its worktree, or gets it back.
		if t.ArchivedAt == "" && t.SettledAt == "" {
			t.WorktreeRetireAt = ""
		} else if wasActive && strings.TrimSpace(t.WorktreePath) != "" {
			t.WorktreeRetireAt = retireDue
		}
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if wasActive && updated.WorktreeRetireAt != "" {
		s.scheduleWorktreeRetire(updated.ID, updated.WorktreeRetireAt)
	}
	if !wasActive && updated.ArchivedAt == "" && updated.SettledAt == "" {
		s.cancelWorktreeRetire(updated.ID)
		s.restoreThreadWorktreeLater(updated)
	}
	if orphanWakeupScheduleID != "" && (body.CancelLinkedSchedule == nil || *body.CancelLinkedSchedule) {
		s.cleanupSnoozeWakeupSchedule(orphanWakeupScheduleID)
	}
	if titleChanged {
		s.broadcast(model.StreamEvent{Type: "title", ThreadID: id, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
	} else if linkedIssuesChanged && !updated.TitleLocked && updated.TitleStyle != model.TitleStyleRequest && s.opts.Titler != nil &&
		harness.TitleTakesIssueKey(updated.TitleStyle, updated.TitleFormat) {
		var newIssueKey string
		for i := len(updated.LinkedIssues) - 1; i >= 0; i-- {
			k := strings.ToUpper(strings.TrimSpace(updated.LinkedIssues[i].Key))
			if k != "" && !previousLinkedKeys[k] && !titleHasIssueKey(updated.Title, k) {
				newIssueKey = k
				break
			}
		}
		if newIssueKey != "" {
			go s.refreshThreadTitle(id, memberFromReq(r), newIssueKey)
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": wireThread(updated)})
}

func (s *Server) handleRegenerateTitle(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if th.IsSubagent() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "subagent_read_only"})
		return
	}
	var body struct {
		TitleStyle  model.TitleStyle `json:"titleStyle"`
		TitleFormat string           `json:"titleFormat"`
	}
	if r.Body != nil {
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil && !errors.Is(err, io.EOF) {
			writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
			return
		}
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
	effectiveStyle := th.TitleStyle
	effectiveFormat := th.TitleFormat
	if body.TitleStyle != "" {
		effectiveStyle = body.TitleStyle
		if body.TitleStyle == model.TitleStyleCustom {
			effectiveFormat = body.TitleFormat
		} else {
			effectiveFormat = ""
		}
	}
	msgs := s.store.ListMessages(id)
	takesIssueKey := harness.TitleTakesIssueKey(effectiveStyle, effectiveFormat)
	source, firstUser := buildThreadTitleContext(th, msgs, "", takesIssueKey)
	newTitle := ""
	if s.opts.Titler != nil && source != "" && effectiveStyle != model.TitleStyleRequest {
		ctx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
		defer cancel()
		memberID := memberFromReq(r)
		serviceURL, serviceToken, err := s.morphTextService(memberID, id)
		if err == nil {
			var generated string
			generated, err = s.opts.Titler.GenerateTitle(ctx, harness.TitleRequest{
				MemberID:      memberID,
				ThreadID:      id,
				Request:       source,
				Style:         effectiveStyle,
				Format:        effectiveFormat,
				OmitIssueKeys: !takesIssueKey,
				ServiceURL:    serviceURL,
				ServiceToken:  serviceToken,
			})
			newTitle = strings.TrimSpace(generated)
			if !takesIssueKey {
				newTitle = stripLeadingIssueKey(newTitle)
			}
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
		t.TitleLocked = false
		t.PendingTitleRefine = false
		if body.TitleStyle != "" {
			t.TitleStyle = effectiveStyle
			t.TitleFormat = effectiveFormat
		}
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	s.broadcast(model.StreamEvent{Type: "title", ThreadID: id, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
	writeJSON(w, http.StatusOK, map[string]any{"thread": wireThread(updated), "title": updated.Title})
}

func (s *Server) handleSendMessage(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	if th.IsSubagent() {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "subagent_read_only"})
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
	// /goal status, pause, resume, done and clear change the thread's goal without an agent turn.
	if action, arg, isGoal := model.ParseGoalSlashCommand(body.Prompt); isGoal && action != "set" && !body.Resume && !body.InternalResume {
		if s.applyGoalSlashControl(w, r, &th, action, arg) {
			return
		}
	}
	lt, ok := s.reserveTurnForMember(id, memberFromReq(r))
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	started, err := s.startMemberTurn(lt, th, memberFromReq(r), body.PromptInput)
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
		"thread":      wireThread(lt.thread),
		"userMessage": wireMessage(started.userMessage),
		"reply":       wireMessage(lt.reply),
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
	// Scheduled turns surface the thread into Review when enabled or waking from a schedule-linked snooze;
	// user-initiated turns dismiss Review and cancel any orphaned one-shot snooze-wakeup schedule.
	var orphanWakeupScheduleID string
	if in.ScheduleID != "" {
		wasSnoozedForThis := th.SnoozedScheduleID != "" && th.SnoozedScheduleID == in.ScheduleID
		shouldReview := wasSnoozedForThis
		if sc, err := s.store.GetSchedule(in.ScheduleID); err == nil && sc.EffectiveReviewOnRun() {
			shouldReview = true
		}
		if th.ArchivedAt != "" || th.SettledAt != "" || th.SnoozedUntil != "" || th.SnoozedScheduleID != "" || shouldReview {
			if th.SnoozedScheduleID != "" && th.SnoozedScheduleID != in.ScheduleID {
				orphanWakeupScheduleID = th.SnoozedScheduleID
			}
			nowStr := time.Now().UTC().Format(time.RFC3339)
			if restored, err := s.store.UpdateThread(th.ID, func(t *model.Thread) {
				t.ArchivedAt = ""
				t.SettledAt = ""
				t.SnoozedUntil = ""
				t.SnoozedScheduleID = ""
				if shouldReview {
					t.ReviewRequestedAt = nowStr
					if wasSnoozedForThis {
						t.ReviewReason = model.ReviewReasonSnoozeWakeup
					} else {
						t.ReviewReason = model.ReviewReasonScheduledRun
					}
					t.ReviewScheduleID = in.ScheduleID
					t.ReviewRunID = in.ScheduleRunID
				}
			}); err == nil {
				th = restored
			}
		}
	} else if !in.Resume {
		if th.ArchivedAt != "" || th.SettledAt != "" || th.SnoozedUntil != "" || th.SnoozedScheduleID != "" || th.ReviewRequestedAt != "" {
			orphanWakeupScheduleID = th.SnoozedScheduleID
			if restored, err := s.store.UpdateThread(th.ID, func(t *model.Thread) {
				t.ArchivedAt = ""
				t.SettledAt = ""
				t.SnoozedUntil = ""
				t.SnoozedScheduleID = ""
				clearThreadReview(t)
			}); err == nil {
				th = restored
			}
		}
	}
	if orphanWakeupScheduleID != "" {
		s.cleanupSnoozeWakeupSchedule(orphanWakeupScheduleID)
	}
	if th.ArchivedAt == "" && th.SettledAt == "" && th.WorktreeRetireAt != "" {
		s.cancelWorktreeRetire(th.ID)
		if kept, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
			if t.ArchivedAt == "" && t.SettledAt == "" {
				t.WorktreeRetireAt = ""
			}
		}); err == nil {
			th = kept
		}
	}
	// A thread whose worktree a cleanup removed gets it back before it works, rather than working in the main
	// checkout. A request waits for it, and fails when it cannot be made.
	restoreCtx, cancelRestore := context.WithTimeout(context.Background(), worktreeRestoreTimeout)
	restored, err := s.ensureThreadWorktree(restoreCtx, th)
	cancelRestore()
	if err != nil {
		s.releaseTurn(th.ID, lt)
		return startedTurn{}, fmt.Errorf("worktree_restore_failed: %w", err)
	}
	th = restored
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
	}
	accessMode = accessMode.Normalized()
	effort := in.ReasoningEffort
	if effort == "" {
		effort = th.ReasoningEffort
		if effort == "" {
			effort = model.EffortMedium
		}
	}

	turnCtx := s.langContext(memberID)
	earlier := s.store.ListMessages(th.ID)
	notes, notesFrom := pendingNotesCtx(turnCtx, earlier)
	historyMsgs := compactedHistory(earlier, notesFrom)
	history := historySummaryCtx(turnCtx, historyMsgs)
	historyImages := s.collectMessageImages(historyMsgs, maxHistoryImages)
	sideContext := ""
	if th.IsSide() {
		th, sideContext, history, historyImages = s.sideChatContext(turnCtx, th, modelID, earlier, notesFrom)
	}
	// The passages the member quoted go to the agent in front of the request and stay quote cards on the stored
	// request, apart from its text. Voice-dictated requests carry a brief ASR hint for the agent only. The threads,
	// pull requests, projects and models the member mentioned reach the agent as a short context block and stay
	// references on the stored request; threads and projects are kept only when they are the member's own.
	in.Quotes = model.SanitizeQuotes(in.Quotes)
	in.References = s.promptReferences(memberID, in.Prompt, in.References)
	in.InputSource = model.SanitizeInputSource(in.InputSource)
	workDir := proj.WorkspacePath
	if strings.TrimSpace(th.WorktreePath) != "" {
		workDir = th.WorktreePath
	}
	s.ensureIsolatedMemberSkills(memberID)
	prompt := in.Prompt
	var slashExp slashExpansion
	if !in.Resume && !in.InternalResume {
		slashExp = s.expandPromptSlashCommand(memberID, workDir, in.Prompt)
		expanded := slashExp.ExpandedPrompt
		prompt = quotedPromptCtx(turnCtx, in.Quotes, expanded)
		prompt = voiceInputPromptCtx(turnCtx, in.InputSource, prompt)
		prompt = formatPromptWithReferences(prompt, in.References)
		prompt = formatPromptWithAdditionalRepos(prompt, proj, th)
	}
	if in.Resume {
		expanded := s.expandPromptSlashCommand(memberID, workDir, in.Prompt).ExpandedPrompt
		prompt = resumePromptCtx(turnCtx, formatPromptWithAdditionalRepos(formatPromptWithReferences(voiceInputPromptCtx(turnCtx, in.InputSource, quotedPromptCtx(turnCtx, in.Quotes, expanded)), in.References), proj, th))
	}
	if notes != "" {
		prompt = i18n.T(turnCtx, "[참고] ", "[Note] ") + notes + "\n\n" + prompt
	}
	// A fresh request runs toward the thread's active goal: the agent sees the goal in front of the prompt,
	// while the stored user message keeps the member's own words.
	if !in.Resume && !in.InternalResume && !th.IsSide() {
		th = s.prepareGoalTurn(th, in.Prompt, slashExp)
		prompt = formatPromptWithGoal(prompt, th.Goal)
	}
	// Resolve uploaded image metadata (artifact path, name, mime) so both the active turn and any
	// post-restart resume have disk paths available even when the client sent only an artifact ID.
	if len(in.Images) > 0 {
		resolved := make([]model.ImageInput, len(in.Images))
		for i, img := range in.Images {
			resolved[i] = s.resolveAttachment(img)
		}
		in.Images = resolved
	}
	// Files other than images reach every CLI as paths in the request; images go as images.
	attImages, attNote, attBlocks := s.attachmentInputsCtx(turnCtx, in.Attachments)
	if attNote != "" {
		prompt = strings.TrimSpace(prompt + "\n\n" + attNote)
	}
	if in.Resume || in.InternalResume {
		// Resume continues a stored request after a daemon restart; InternalResume continues after a post-wait
		// approval decision without appending a synthetic user chat bubble.
		if in.Resume {
			var foundResumeUser bool
			for i := len(earlier) - 1; i >= 0; i-- {
				if earlier[i].Role == "user" {
					prevID := ""
					if i > 0 {
						prevID = earlier[i-1].ID
					}
					lt.setRequestMessageRecord(earlier[i], prevID, i+1)
					foundResumeUser = true
					break
				}
			}
			if !foundResumeUser {
				lt.setRequestMessage(lastUserMessageID(earlier))
			}
		} else {
			lt.mu.Lock()
			lt.approvalResumeMessageID = lastUserMessageID(earlier)
			lt.mu.Unlock()
		}
		if th.PendingTitleRefine && !th.IsSide() {
			lt.namedFromPrompt = true
		}
		var autoCtx *harness.AutoRouteContext
		if isAutoModel(modelID) {
			autoCtx = s.buildAutoRouteContext(th, memberID, earlier, in)
		}
		return s.prepareTurn(lt, th, proj, memberID, in, sideChatRequest(turnCtx, sideContext, prompt), slices.Concat(in.Images, attImages), historyImages, modelID, target, accessMode, effort, history, model.Message{}, autoCtx, nil), nil
	}

	userBlocks := slices.Concat(quoteBlocks(in.Quotes), imageBlocks(in.Images), attBlocks)
	_, prevBeforeUser := s.store.MessageSummary(th.ID)
	userMsg, err := s.store.AppendMessage(model.Message{
		ThreadID:        th.ID,
		Role:            "user",
		Content:         strings.TrimSpace(in.Prompt),
		InputSource:     in.InputSource,
		Blocks:          userBlocks,
		Model:           modelID,
		ExecutionTarget: target,
		ReasoningEffort: effort,
		ScheduleID:      in.ScheduleID,
		References:      in.References,
	})
	if err != nil {
		s.releaseTurn(th.ID, lt)
		if errors.Is(err, store.ErrNotFound) {
			return startedTurn{}, errThreadNotFound
		}
		return startedTurn{}, err
	}
	msgCountAfterUser, _ := s.store.MessageSummary(th.ID)
	lt.setRequestMessageRecord(userMsg, prevBeforeUser, msgCountAfterUser)
	userMsgCopy := userMsg
	s.broadcast(model.StreamEvent{
		Type:          "user_message",
		ThreadID:      th.ID,
		TurnID:        lt.id,
		MessageID:     userMsgCopy.ID,
		UserMessage:   &userMsgCopy,
		PrevMessageID: prevBeforeUser,
		MessageCount:  msgCountAfterUser,
		Timestamp:     time.Now().UTC().Format(time.RFC3339),
	})

	promptTitle := titleFromPrompt(in.Prompt)
	namedFromPrompt := false
	pendingRefine := th.PendingTitleRefine
	if _, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
		// Name a new tab from its first request right away, so it reads well while it runs. A side chat keeps that
		// name: it is the question it was opened for.
		if (isUntitledThreadTitle(t.Title) || (t.IsSide() && isSideChatDefaultTitle(t.Title))) && promptTitle != "" {
			t.Title = promptTitle
			namedFromPrompt = true
			if !t.IsSide() && !t.TitleLocked && t.TitleStyle != model.TitleStyleRequest {
				t.PendingTitleRefine = true
			}
		}
		pendingRefine = t.PendingTitleRefine
	}); err == nil && (namedFromPrompt || pendingRefine) && !th.IsSide() {
		lt.namedFromPrompt = true
		if namedFromPrompt && s.opts.Titler != nil && th.TitleStyle != model.TitleStyleRequest {
			namingDone := make(chan struct{})
			lt.namingDone = namingDone
			go func() {
				defer close(namingDone)
				s.nameThread(th, memberID, in.Prompt, promptTitle)
			}()
		}
	}
	promptForProvider := prompt
	var autoCtx *harness.AutoRouteContext
	var preResolvedAuto *harness.AutoRouteSelection
	var targetProvider model.Provider
	harnessSettings := s.threadHarnessSettings(memberID, th)
	if isAutoModel(modelID) {
		autoCtx = s.buildAutoRouteContext(th, memberID, earlier, in)
		if s.orch != nil {
			if sel, selErr := s.orch.ResolveAutoTurn(turnCtx, harness.TurnRequest{
				MemberID:          memberID,
				ProjectID:         th.ProjectID,
				ThreadID:          th.ID,
				Prompt:            prompt,
				Images:            slices.Concat(in.Images, attImages),
				ModelID:           modelID,
				AccessMode:        accessMode,
				ReasoningEffort:   effort,
				AutoContext:       autoCtx,
				ProviderHarnesses: harnessSettings.ProviderHarnesses,
			}); selErr == nil {
				preResolvedAuto = &sel
				targetProvider = sel.Provider
			}
		}
		if targetProvider == "" {
			targetProvider, _ = s.resolveModelProvider(modelID, prompt)
		}
	} else {
		targetProvider, _ = s.resolveModelProvider(modelID, prompt)
	}
	probeReq := harness.TurnRequest{
		MemberID:          memberID,
		ProjectID:         th.ProjectID,
		ThreadID:          th.ID,
		ModelID:           modelID,
		IsOrchestrator:    strings.EqualFold(modelID, model.ModelOrchestrator),
		ProviderHarnesses: harnessSettings.ProviderHarnesses,
		OrchestratorModel: harnessSettings.OrchestratorModel,
	}
	delta, deltaImages := s.providerSwitchDeltaCtx(turnCtx, earlier, targetProvider, probeReq)
	if delta != "" {
		promptForProvider = delta + "\n\n" + promptForProvider
	}
	promptForProvider = sideChatRequest(turnCtx, sideContext, promptForProvider)
	turnImages := harness.MergeTurnImages(deltaImages, slices.Concat(in.Images, attImages))
	return s.prepareTurn(lt, th, proj, memberID, in, promptForProvider, turnImages, historyImages, modelID, target, accessMode, effort, history, userMsg, autoCtx, preResolvedAuto), nil
}

func isAutoModel(modelID string) bool {
	trimmed := strings.TrimSpace(strings.ToLower(modelID))
	return trimmed == "" || trimmed == "auto" || trimmed == "combo/auto"
}

func countThreadCompactions(msgs []model.Message) int {
	n := 0
	for _, m := range msgs {
		if m.Compaction != nil {
			n++
		}
		for _, blk := range m.Blocks {
			if blk.Kind == model.BlockCompaction || blk.Compaction != nil {
				n++
			}
		}
	}
	return n
}

func autoWireModelFromActual(actualModelID, fallbackWire string) string {
	trimmed := strings.TrimSpace(actualModelID)
	if trimmed == "" {
		return strings.TrimSpace(fallbackWire)
	}
	if _, rest, ok := strings.Cut(trimmed, "/"); ok && strings.TrimSpace(rest) != "" {
		// DeepSeek wire IDs keep the "deepseek/" prefix (e.g. deepseek/deepseek-v4.1-flash-eco).
		if strings.HasPrefix(strings.ToLower(trimmed), "deepseek/") {
			return trimmed
		}
		return strings.TrimSpace(rest)
	}
	return trimmed
}

func (s *Server) buildAutoRouteContext(th model.Thread, memberID string, earlier []model.Message, in model.PromptInput) *harness.AutoRouteContext {
	ac := &harness.AutoRouteContext{
		PrevProvider:      th.LastAutoProvider,
		PrevModel:         strings.TrimSpace(th.LastAutoModel),
		PrevTier:          th.LastAutoTier,
		PrevEffort:        th.LastAutoEffort,
		ConsecutiveErrors: th.LastAutoConsecutiveError,
	}
	if ts := strings.TrimSpace(th.LastAutoTurnAt); ts != "" {
		if parsed, err := time.Parse(time.RFC3339, ts); err == nil {
			ac.PrevTurnAt = parsed
		}
	}
	if th.Usage != nil {
		ac.PrevContextTokens = th.Usage.ContextTokens
	}
	if countThreadCompactions(earlier) > th.LastAutoCompactionCount {
		ac.CompactedSincePrev = true
	}
	// Treat non-default composer effort (low / high / xhigh / max) as an explicit user preference.
	// Leaving effort empty or at the default "medium" lets Auto dynamically modulate effort per turn.
	if in.ReasoningEffort.Valid() && in.ReasoningEffort != model.EffortMedium {
		ac.UserExplicitEffort = in.ReasoningEffort
	} else if !in.ReasoningEffort.Valid() && th.ReasoningEffort.Valid() && th.ReasoningEffort != model.EffortMedium {
		ac.UserExplicitEffort = th.ReasoningEffort
	}
	if serviceURL, serviceToken, err := s.morphTextService(memberID, th.ID); err == nil {
		ac.ServiceURL = serviceURL
		ac.ServiceToken = serviceToken
	}
	return ac
}

// resolveModelProvider resolves modelID into its execution provider and wire model, checking registered
// custom providers before built-in provider resolution.
func (s *Server) resolveModelProvider(modelID, prompt string) (model.Provider, string) {
	if s.providers != nil {
		if cp, wire, ok := s.providers.MatchModel(modelID); ok {
			return model.Provider(cp.ID), wire
		}
	}
	return router.ResolveModelProvider(modelID, prompt)
}

// providerSwitchDeltaSummary builds a concise delta summary of turns executed on another provider B
// since targetProvider A's last assistant message, so resuming A's session preserves A->B->A continuity.
func providerSwitchDeltaSummary(msgs []model.Message, targetProvider model.Provider) string {
	return providerSwitchDeltaSummaryCtx(context.Background(), msgs, targetProvider)
}

func providerSwitchDeltaSummaryCtx(ctx context.Context, msgs []model.Message, targetProvider model.Provider) string {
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
		if len([]rune(content)) > 400 {
			content = string([]rune(content)[:400]) + "..."
		}
		if m.Role == "user" {
			content = withUserContextSummaryCtx(ctx, m.Blocks, content)
		}
		if content == "" {
			continue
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
	return i18n.T(ctx, "[이전 세션 이후 다른 모델에서 진행된 대화 요약]\n", "[Summary of conversation with another model since previous session]\n") + strings.Join(lines, "\n")
}

// providerSwitchDeltaCtx returns both the concise delta text summary and any cross-engine user images
// exchanged since targetProvider's last assistant message so resuming targetProvider's session preserves
// A->B->A continuity without duplicating images across providers sharing the same NativeAdapter session.
func (s *Server) providerSwitchDeltaCtx(ctx context.Context, msgs []model.Message, targetProvider model.Provider, probeReq harness.TurnRequest) (string, []model.ImageInput) {
	text := providerSwitchDeltaSummaryCtx(ctx, msgs, targetProvider)
	if targetProvider == "" || len(msgs) == 0 {
		return text, nil
	}
	lastTargetIdx := -1
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" && msgs[i].Provider == targetProvider {
			lastTargetIdx = i
			break
		}
	}
	if lastTargetIdx < 0 || lastTargetIdx >= len(msgs)-1 {
		return text, nil
	}
	hasCrossEngine := false
	for i := lastTargetIdx + 1; i < len(msgs); i++ {
		m := msgs[i]
		if m.Role != "assistant" || m.Provider == "" || m.Provider == targetProvider {
			continue
		}
		if s.orch != nil && s.orch.UsesSameNativeSession(m.Provider, targetProvider, probeReq) {
			continue
		}
		hasCrossEngine = true
		break
	}
	if !hasCrossEngine {
		return text, nil
	}
	return text, s.collectMessageImages(msgs[lastTargetIdx+1:], maxHistoryImages)
}

// prepareTurn marks the thread running with the turn's settings and builds the turn that runs prompt, with the
// turn's images and historyImages, for the stored request in.Prompt.
func (s *Server) prepareTurn(lt *liveTurn, th model.Thread, proj model.Project, memberID string, in model.PromptInput, prompt string, turnImages []model.ImageInput, historyImages []model.ImageInput, modelID string, target model.ExecutionTarget, accessMode model.AccessMode, effort model.ReasoningEffort, history string, userMsg model.Message, autoCtx *harness.AutoRouteContext, preResolvedAuto *harness.AutoRouteSelection) startedTurn {
	serviceTier := strings.TrimSpace(in.ServiceTier)
	if serviceTier == "" {
		serviceTier = strings.TrimSpace(th.ServiceTier)
	}
	prevSuggested := ""
	runningThread, _ := s.store.UpdateThread(th.ID, func(t *model.Thread) {
		prevSuggested = strings.TrimSpace(t.NextPrompt)
		t.Status = model.ThreadRunning
		t.NextPrompt = ""
		t.Model = modelID
		t.ExecutionTarget = target
		t.AccessMode = accessMode
		t.ReasoningEffort = effort
		if !in.Resume {
			t.UnreadCount = 0
			t.ArchivedAt = ""
			t.SettledAt = ""
			t.SnoozedUntil = ""
			t.SnoozedScheduleID = ""
		}
		if serviceTier != "" {
			t.ServiceTier = serviceTier
		}
	})
	if prevSuggested != "" && !in.Resume {
		s.recordNextPromptFeedback(memberID, th, userMsg.ID, prevSuggested, in.Prompt)
	}

	workDir := proj.WorkspacePath
	if strings.TrimSpace(th.WorktreePath) != "" {
		workDir = th.WorktreePath
	}
	sessions := runningThread
	if sessions.ID == "" {
		sessions = th
	}
	threadID := th.ID
	settings := s.threadHarnessSettings(memberID, th)
	req := harness.TurnRequest{
		MemberID:                memberID,
		ProjectID:               th.ProjectID,
		WorkspacePath:           workDir,
		ThreadID:                th.ID,
		Prompt:                  prompt,
		Images:                  turnImages,
		ModelID:                 modelID,
		ExecutionTarget:         target,
		AccessMode:              accessMode,
		Unattended:              strings.TrimSpace(in.ScheduleRunID) != "" || strings.TrimSpace(in.ScheduleID) != "",
		ReasoningEffort:         effort,
		ServiceTier:             serviceTier,
		DataRoot:                s.opts.DataRoot,
		MCPConfigPath:           filepath.Join(s.memberStateRoot(memberID), "mcp.json"),
		HistorySummary:          history,
		HistoryImages:           historyImages,
		ApprovalHandler:         s.requestToolApprovalDecision,
		ApprovalFeedbackHandler: s.requestToolApproval,
		QuestionHandler:         s.requestInteractiveQuestion,
		ProviderSessions:        maps.Clone(sessions.ProviderSessions),
		SideChat:                th.IsSide(),
		IsSubagent:              th.IsSubagent(),
		OnSessionID: func(provider model.Provider, sessionID, accountID string) {
			s.persistProviderSession(threadID, provider, sessionID, accountID)
		},
		IncludeAmbientHomeSkills: true,
		NetworkSandbox:           settings.NetworkSandbox,
		AutoCompactEnabled:       settings.AutoCompactEnabled,
		AutoCompactTokens:        settings.AutoCompactTokens,
		ProviderHarnesses:        settings.ProviderHarnesses,
		OrchestratorModel:        settings.OrchestratorModel,
		WorkerDefaultModel:       settings.WorkerDefaultModel,
		WorkerEffort:             model.ReasoningEffort(settings.WorkerEffort),
		WorkerHarnesses:          settings.WorkerHarnesses,
		HookRunner:               s.turnHookRunner(memberID, th.ProjectID),
		ScheduleOps:              s.newTurnScheduleOps(memberID, th.ProjectID, th.ID, modelID, effort, accessMode),
		RenameThread:             s.turnRenameThread(th.ID),
		ThreadOps:                s.newTurnThreadOps(memberID, th.ID),
		ProjectEnv:               s.loadProjectEnvValues(memberID, th.ProjectID),
		ProjectEnvProvider:       func() map[string]string { return s.loadProjectEnvValues(memberID, th.ProjectID) },
		SaveProjectEnv: func(values map[string]string, source string) error {
			return s.saveProjectEnvValues(memberID, th.ProjectID, values, source)
		},
		AutoContext: autoCtx,
	}
	if preResolvedAuto != nil {
		dec := preResolvedAuto.Decision
		req.Provider = preResolvedAuto.Provider
		req.WireModel = preResolvedAuto.WireModel
		if preResolvedAuto.Effort.Valid() {
			req.ReasoningEffort = preResolvedAuto.Effort
		}
		req.AutoDecision = &dec
	}
	if (s.isLocalMacBridge() || s.opts.LocalOnly) && !th.IsSubagent() {
		req.OpenPreview = s.turnOpenPreview(memberID, th.ProjectID, th.ID, workDir)
	}
	s.attachPlugins(&req)
	if th.IsSubagent() {
		req.RenameThread = nil
		req.ScheduleOps = nil
		req.OpenPreview = nil
	}
	// Input sent before the turn's first provider call goes through this request.
	lt.mu.Lock()
	lt.req = req
	lt.mu.Unlock()
	turnRequestText := in.Prompt
	if in.InternalResume {
		turnRequestText = ""
	}
	return startedTurn{
		thread:      runningThread,
		userMessage: userMsg,
		run:         func() { s.runTurn(lt, runningThread, turnRequestText, in.Quotes, req) },
	}
}

// nameThread replaces a new thread's title, the opening words of its first request, with a short title made from
// the request, unless the member or the agent named the thread meanwhile.
// The thread's title style decides how the title reads.
func (s *Server) nameThread(th model.Thread, memberID, request, promptTitle string) {
	threadID := th.ID
	ctx, cancel := context.WithTimeout(s.langContext(memberID), 60*time.Second)
	defer cancel()
	serviceURL, serviceToken, err := s.morphTextService(memberID, threadID)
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
		if !t.TitleLocked && !s.isReportThread(threadID) && t.Title == promptTitle {
			t.Title = title
			named = true
		}
	})
	if err != nil || !named {
		return
	}
	s.broadcast(model.StreamEvent{Type: "title", ThreadID: threadID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
}

// Keep the member's mid-turn corrections, without tool output or reasoning.
func nextPromptMemberText(request string, steps []model.TurnBlock) string {
	for _, step := range steps {
		if step.Kind == model.BlockUserInput && strings.TrimSpace(step.Content) != "" {
			request += "\nMember update: " + strings.TrimSpace(step.Content)
		}
	}
	return request
}

func nextPromptRequest(th model.Thread, request, reply string, steps []model.TurnBlock) harness.NextPromptRequest {
	req := harness.NextPromptRequest{ThreadID: th.ID, Request: nextPromptMemberText(request, steps), Reply: reply}
	if g := th.Goal; g != nil && g.Status == model.GoalStatusActive {
		req.Goal = strings.Join(append([]string{g.Text}, g.Criteria...), "\n")
	}
	return req
}

// Suggest from this thread and this member's learned tiki-taka profile, and publish only if the reply is still current.
func (s *Server) suggestNextPrompt(memberID, replyID string, req harness.NextPromptRequest) {
	threadID := req.ThreadID
	ctx, cancel := context.WithTimeout(s.langContext(memberID), 20*time.Second)
	defer cancel()
	req.MemberID = memberID
	req.Earlier = s.earlierTurns(threadID, replyID)
	if th, err := s.store.GetThread(threadID); err == nil {
		s.attachNextPromptPersonalization(memberID, th, &req)
	}
	// The Worker token is only needed for Luna. A missing bridge grant must not block Opus.
	if base, token, err := s.morphTextService(memberID, threadID); err == nil {
		req.ServiceURL, req.ServiceToken = base, token
	} else {
		log.Printf("morphcode: next prompt thread=%s Luna credentials unavailable", threadID)
	}
	suggestion, err := s.opts.NextPrompter.SuggestNextPrompt(ctx, req)
	if err != nil {
		log.Printf("morphcode: next prompt for thread %s: %v", threadID, err)
		return
	}
	if suggestion == "" {
		return
	}
	if last, _, _, _ := s.store.ListMessagesPaginated(threadID, "", 1); len(last) != 1 || last[0].ID != replyID {
		return
	}
	set := false
	updated, err := s.store.MarkThread(threadID, func(t *model.Thread) {
		if t.Status == model.ThreadIdle {
			t.NextPrompt = suggestion
			set = true
		}
	})
	if err != nil || !set {
		return
	}
	s.broadcast(model.StreamEvent{Type: "next_prompt", ThreadID: threadID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
}

// earlierTurns is the chat's turns before the one that wrote replyID, oldest first: each request with the agent's
// final reply, without the work between.
func (s *Server) earlierTurns(threadID, replyID string) []harness.NextPromptTurn {
	var turns []harness.NextPromptTurn
	var pending *harness.NextPromptTurn
	for _, m := range s.store.ListMessages(threadID) {
		if m.ID == replyID {
			break
		}
		switch m.Role {
		case "user":
			pending = &harness.NextPromptTurn{Request: m.Content}
		case "assistant":
			if pending != nil && strings.TrimSpace(m.Content) != "" {
				pending.Request = nextPromptMemberText(pending.Request, m.Blocks)
				pending.Reply = m.Content
				turns = append(turns, *pending)
				pending = nil
			}
		}
	}
	return turns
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

func isUntitledThreadTitle(title string) bool {
	t := strings.TrimSpace(title)
	return t == "" || t == "새 스레드" || t == "새 작업" || t == "New Thread"
}

func isForkDefaultTitle(title string) bool {
	t := strings.TrimSpace(title)
	return strings.HasSuffix(t, " (Fork)") || strings.HasSuffix(t, " (분기)")
}

// reserveTurn claims the thread for a new turn, or reports that one is already running.
func (s *Server) reserveTurn(threadID string) (*liveTurn, bool) {
	memberID := ""
	if th, err := s.store.GetThread(threadID); err == nil {
		memberID = th.MemberID
	}
	return s.reserveTurnForMember(threadID, memberID)
}

func (s *Server) reserveTurnForMember(threadID, memberID string) (*liveTurn, bool) {
	lang := s.memberLang(memberID)
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	if _, busy := s.turns[threadID]; busy || s.stopping {
		return nil, false
	}
	lt := newLiveTurnWithLang(lang)
	s.turns[threadID] = lt
	s.bumpMemberStateGen(memberID)
	return lt, true
}

var liveTurnSeq atomic.Int64

func newLiveTurn() *liveTurn {
	return newLiveTurnWithLang(i18n.DefaultLang)
}

func newLiveTurnWithLang(lang i18n.Lang) *liveTurn {
	ctx, cancel := context.WithCancel(i18n.WithLang(context.Background(), lang))
	now := time.Now()
	return &liveTurn{
		id:               fmt.Sprintf("turn-%d-%d", now.UnixNano(), liveTurnSeq.Add(1)),
		ctx:              ctx,
		cancel:           cancel,
		startedAt:        now,
		lastUsagePersist: now,
		done:             make(chan struct{}),
		timeline:         harness.NewTurnTimeline(),
	}
}

func (lt *liveTurn) isPaused() bool {
	if lt == nil {
		return false
	}
	lt.mu.Lock()
	defer lt.mu.Unlock()
	return lt.pausing
}

// setRequestMessage records the stored message holding the request the turn answers.
func (lt *liveTurn) setRequestMessage(id string) {
	lt.mu.Lock()
	lt.requestMessageID = id
	lt.mu.Unlock()
}

// setRequestMessageRecord stores the request message and its predecessor chain metadata for SSE stream sync.
func (lt *liveTurn) setRequestMessageRecord(msg model.Message, prevID string, msgCount int) {
	lt.mu.Lock()
	cp := msg
	lt.requestMessageID = msg.ID
	lt.requestMessage = &cp
	lt.requestPrevMessageID = prevID
	lt.requestMessageCount = msgCount
	lt.mu.Unlock()
}

func (s *Server) appendTurnReply(lt *liveTurn, reply model.Message) (saved model.Message, userMsg *model.Message, prevID string, totalCount int) {
	_, prevBeforeReply := s.store.MessageSummary(reply.ThreadID)
	saved, _ = s.store.AppendMessage(reply)
	totalCount, _ = s.store.MessageSummary(reply.ThreadID)
	lt.mu.Lock()
	reqMsg := lt.requestMessage
	reqPrevID := lt.requestPrevMessageID
	lt.mu.Unlock()
	if reqMsg != nil && prevBeforeReply == reqMsg.ID {
		cp := *reqMsg
		return saved, &cp, reqPrevID, totalCount
	}
	return saved, nil, prevBeforeReply, totalCount
}

func (s *Server) isShuttingDown() bool {
	s.turnMu.Lock()
	defer s.turnMu.Unlock()
	return s.stopping
}

// releaseTurn frees a thread reserved for a turn that does not run. Input sent to it afterwards starts a
// turn of its own.
func (s *Server) releaseTurn(threadID string, lt *liveTurn) {
	s.turnMu.Lock()
	released := false
	if s.turns[threadID] == lt {
		delete(s.turns, threadID)
		released = true
	}
	s.turnMu.Unlock()
	if released {
		s.bumpGlobalStateGen()
	}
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
// thread's next queued request. request is the member's text and quotes the passages it quoted.
// preTurnSnapshotTimeout bounds how long runTurn waits for the pre-turn workspace snapshot
// before cancelling it and skipping checkpoint creation for that turn.
var preTurnSnapshotTimeout = 1500 * time.Millisecond

// postTurnInlineSnapshotWait bounds how long a completed turn waits inline for its post-turn
// filesystem snapshot before emitting `done` and delivering checkpoint/file changes asynchronously
// via `message_updated`. Fast repos finish inline; large monorepos avoid stalling `done`.
var postTurnInlineSnapshotWait = 200 * time.Millisecond

func (s *Server) waitPendingPostTurnSnapshot(ctx context.Context, threadID string) {
	if threadID == "" {
		return
	}
	s.turnMu.Lock()
	ch := s.pendingSnapshots[threadID]
	s.turnMu.Unlock()
	if ch == nil {
		return
	}
	select {
	case <-ch:
	case <-ctx.Done():
	}
}

func (s *Server) registerPendingPostTurnSnapshot(threadID string) func() {
	if threadID == "" {
		return func() {}
	}
	ch := make(chan struct{})
	s.turnMu.Lock()
	if s.pendingSnapshots == nil {
		s.pendingSnapshots = make(map[string]chan struct{})
	}
	s.pendingSnapshots[threadID] = ch
	s.turnMu.Unlock()
	var once sync.Once
	return func() {
		once.Do(func() {
			s.turnMu.Lock()
			if s.pendingSnapshots[threadID] == ch {
				delete(s.pendingSnapshots, threadID)
			}
			s.turnMu.Unlock()
			close(ch)
		})
	}
}

func (s *Server) runTurn(lt *liveTurn, th model.Thread, request string, quotes []model.QuoteInput, req harness.TurnRequest) {
	defer close(lt.done)
	defer lt.cancel()

	// Ensure any async post-turn snapshot from the previous turn completes before taking this turn's before-snapshot.
	s.waitPendingPostTurnSnapshot(lt.ctx, th.ID)

	type snapResult struct {
		snap checkpoint.Snapshot
		err  error
	}
	snapCtx, snapCancel := context.WithTimeout(lt.ctx, preTurnSnapshotTimeout)
	defer snapCancel()
	snapCh := make(chan snapResult, 1)
	isHiddenChild := th.IsHiddenChild()
	snapWorkspacePath := req.WorkspacePath
	go func() {
		// A side chat or subagent child takes no checkpoint: its work belongs to its parent's turn.
		if isHiddenChild {
			snapCh <- snapResult{err: errSideChatNoCheckpoint}
			return
		}
		b, e := s.snapshotWorkspace(snapCtx, snapWorkspacePath)
		snapCh <- snapResult{snap: b, err: e}
	}()
	var (
		before   checkpoint.Snapshot
		snapErr  error
		snapOnce sync.Once
	)
	timer := time.NewTimer(preTurnSnapshotTimeout)
	defer timer.Stop()
	acceptSnap := func(sr snapResult) {
		timer.Stop()
		snapCancel()
		before, snapErr = sr.snap, sr.err
		if snapErr != nil && lt.ctx.Err() == nil && !errors.Is(snapErr, errSideChatNoCheckpoint) {
			if errors.Is(snapErr, context.DeadlineExceeded) {
				snapErr = context.Canceled
				log.Printf("checkpoint: thread %s: snapshot before the turn timed out after %v; skipping checkpoint", th.ID, preTurnSnapshotTimeout)
			} else {
				log.Printf("checkpoint: thread %s: snapshot before the turn: %v", th.ID, snapErr)
			}
		}
	}
	waitSnap := func() {
		snapOnce.Do(func() {
			// Always prefer an already-completed snapshot even if timer.C also fired while the turn waited on LLM TTFT.
			select {
			case sr := <-snapCh:
				acceptSnap(sr)
				return
			default:
			}
			select {
			case sr := <-snapCh:
				acceptSnap(sr)
			case <-timer.C:
				// Never let snapshotWorkspace keep running concurrently while the turn edits files;
				// cancel immediately and skip checkpoint creation for this turn.
				snapCancel()
				snapErr = context.Canceled
				if lt.ctx.Err() == nil {
					log.Printf("checkpoint: thread %s: snapshot before the turn timed out after %v; skipping checkpoint", th.ID, preTurnSnapshotTimeout)
				}
			}
		})
	}
	if s.orch.SupportsDeferredPreTurnSnapshot(req) {
		req.WaitPreTurnSnapshot = waitSnap
	} else {
		waitSnap()
	}

	var res *harness.TurnResult
	var runErr error
	if lt.ctx.Err() != nil {
		runErr = lt.ctx.Err()
	} else {
		turnCtx := s.langContext(req.MemberID)
		turnImages := slices.Clone(req.Images)
		origSlash := s.expandPromptSlashCommand(req.MemberID, req.WorkspacePath, request)
		for first := true; ; first = false {
			callCtx, interrupt := context.WithCancel(lt.ctx)
			lt.mu.Lock()
			pendingSw := lt.pendingSwitch
			lt.pendingSwitch = nil
			pendingIn := lt.pendingInput
			lt.pendingInput = nil
			var timelineSnap []model.TurnBlock
			if pendingSw != nil {
				timelineSnap = lt.timeline.Snapshot()
				lt.timeline.PreservePrefix()
			}
			lt.mu.Unlock()

			if pendingSw != nil {
				req = s.applyMidTurnModelSwitch(&th, req, request, quotes, turnImages, pendingSw, pendingIn, timelineSnap, first)
				turnImages = harness.MergeTurnImages(
					turnImages,
					s.collectTimelineUserImages(timelineSnap, pendingSw.BlockID),
					s.collectPromptInputImages(turnCtx, pendingIn),
				)
				if s.orch.SupportsDeferredPreTurnSnapshot(req) {
					req.WaitPreTurnSnapshot = waitSnap
				} else {
					req.WaitPreTurnSnapshot = nil
					waitSnap()
				}
			} else if len(pendingIn) > 0 {
				req = s.withInput(req, request, quotes, turnImages, pendingIn, first)
				turnImages = harness.MergeTurnImages(turnImages, s.collectPromptInputImages(turnCtx, pendingIn))
			}

			lt.mu.Lock()
			lt.req = req
			lt.interrupt = interrupt
			lt.mu.Unlock()

			s.attachGlobalInstructions(&req)
			if !th.IsSubagent() {
				req.StartThread = s.newThreadStarter(req)
				req.SubagentRecorder = s.newSubagentRecorder(th, req.MemberID)
				req.OnSubagentLinked = func(parentToolCallID, role, _ string, subagentThreadID, modelID string, effort model.ReasoningEffort) {
					s.linkSubagentToParentTurn(th.ID, parentToolCallID, role, subagentThreadID, modelID, effort)
				}
			}
			cleanupWorker := func() {}
			if !th.IsSubagent() {
				cleanupWorker = s.attachWorkerMCP(&req)
			}
			cleanupMemory := s.attachWorkflowMemory(&th, &req, origSlash)
			cleanupSwarm := s.attachSwarmForTurn(&th, &req, origSlash.EnableSwarm && !th.IsSide() && !th.IsSubagent())
			cleanupFigma := s.attachFigmaMCP(&req)
			res, runErr = s.orch.Dispatch(callCtx, req, func(ev model.StreamEvent) {
				s.observeTurnEvent(th.ID, ev)
				s.publishTurn(lt, ev)
			})
			cleanupFigma()
			cleanupSwarm()
			cleanupMemory()
			cleanupWorker()
			interrupt()

			lt.mu.Lock()
			lt.interrupt = nil
			lt.mu.Unlock()

			lt.mu.Lock()
			lt.closing = (len(lt.pendingInput) == 0 && lt.pendingSwitch == nil) || lt.ctx.Err() != nil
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

	type postSnapResult struct {
		checkpointID string
		fileChanges  []model.GitFileChange
	}
	var (
		checkpointID   string
		fileChanges    []model.GitFileChange
		pendingPostCh  chan postSnapResult
		releasePending func()
	)
	if !th.IsHiddenChild() && timelineHasWorkspaceMutation(steps) {
		timeout := checkpointTimeout
		if stopped {
			timeout = 2 * time.Second
		}
		releasePending = s.registerPendingPostTurnSnapshot(th.ID)
		postCh := make(chan postSnapResult, 1)
		go func() {
			waitSnap()
			var ckpID string
			var changes []model.GitFileChange
			if snapErr == nil {
				ckpID, changes = s.recordTurnFilesWithTimeout(th.ID, before, req.WorkspacePath, timeout)
			}
			postCh <- postSnapResult{checkpointID: ckpID, fileChanges: changes}
		}()
		if runErr == nil && !stopped && postTurnInlineSnapshotWait >= 0 {
			inlineTimer := time.NewTimer(postTurnInlineSnapshotWait)
			select {
			case pr := <-postCh:
				inlineTimer.Stop()
				checkpointID, fileChanges = pr.checkpointID, pr.fileChanges
				releasePending()
			case <-inlineTimer.C:
				// Snapshot is still running on a large/dirty workspace: emit `done` without stalling
				// and attach checkpoint/file changes asynchronously via `message_updated`.
				pendingPostCh = postCh
			}
		} else {
			pr := <-postCh
			checkpointID, fileChanges = pr.checkpointID, pr.fileChanges
			releasePending()
		}
	} else {
		snapCancel()
	}
	if checkpointID == "" && lt.priorCheckpointID != "" {
		checkpointID = lt.priorCheckpointID
	}
	fileChanges = mergeTurnFileChanges(lt.priorFileChanges, fileChanges)
	if len(undelivered) > 0 {
		// Input the agent never got, because the turn was stopped first, waits at the front of the queue.
		items := make([]model.QueuedPrompt, 0, len(undelivered))
		for _, in := range undelivered {
			items = append(items, s.newQueuedPrompt(req.MemberID, in))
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
		// Side chat answers do not carry a Plan Review bar, even if the chat is later promoted to a thread.
		reply.AccessMode = ""
	}
	routedID, routedLabel := "", ""

	switch {
	case runErr == nil:
		// Images the answer shows or the turn wrote into the workspace. A side chat writes none, and the images its
		// parent writes meanwhile in the same folder are the parent's; images another session writes into a shared
		// checkout are that session's, so only files this turn's steps or answer name count.
		imagesSince := lt.startedAt
		if th.IsSide() {
			imagesSince = time.Time{}
		}
		steps = s.persistInlineImageBlocks(th.ProjectID, th.ID, req.MemberID, req.WorkspacePath, steps)
		steps = append(steps, s.collectTurnImages(th.ProjectID, th.ID, req.MemberID, req.WorkspacePath, answer, imagesSince, steps)...)
		s.collectTurnLinkedFiles(th.ProjectID, th.ID, req.MemberID, req.WorkspacePath, answer, imagesSince, steps)
		var provider model.Provider
		if res != nil && res.Provider != "" {
			provider = res.Provider
		} else {
			provider, _ = s.resolveModelProvider(req.ModelID, req.Prompt)
		}
		reply.Content = answer
		reply.Blocks = steps
		reply.Provider = provider
		reply.RoutedAccount = routedLabel
		if res.ActualModelID != "" {
			reply.Model = replyModelID(req.ModelID, res.ActualModelID)
		}
		var autoDecision *model.AutoRoutingDecision
		if res.AutoDecision != nil {
			dec := *res.AutoDecision
			autoDecision = &dec
			reply.AutoDecision = autoDecision
			if dec.Effort.Valid() {
				reply.ReasoningEffort = dec.Effort
			}
		}
		var doneUserMsg *model.Message
		var donePrevID string
		var doneMsgCount int
		lt.reply, doneUserMsg, donePrevID, doneMsgCount = s.appendTurnReply(lt, reply)
		compactionCountNow := countThreadCompactions(s.store.ListMessages(th.ID))
		promptTitle := titleFromPrompt(request)
		// The next queued request is taken under the lock that queues requests, so none is left waiting on a
		// thread with no turn. A turn the member stopped leaves the queue as it is.
		var queued *model.QueuedPrompt
		var approvalResumes []model.Approval
		var next *liveTurn
		var clearContextPlanPrompt string
		var clearContextMode model.AccessMode
		if res.PlanApprovedClearContext && strings.TrimSpace(res.ApprovedPlan) != "" && lt.ctx.Err() == nil && !th.IsHiddenChild() {
			clearContextMode = res.TargetAccessMode
			if clearContextMode == "" || clearContextMode == model.AccessPlan {
				clearContextMode = model.AccessDefaultPermissions
			}
			clearContextPlanPrompt = i18n.T(lt.ctx,
				"승인된 구현 계획에 따라 새 컨텍스트에서 바로 구현을 진행해 주세요:\n\n",
				"Please proceed with implementing the approved plan in a new context:\n\n",
			) + strings.TrimSpace(res.ApprovedPlan)
		}
		s.turnMu.Lock()
		if s.turns[th.ID] == lt {
			delete(s.turns, th.ID)
		}
		if clearContextPlanPrompt == "" && lt.ctx.Err() == nil && !s.stopping {
			approvalResumes = s.takePendingApprovalResumesLocked(th.ID)
		}
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadIdle
			t.ResumeCount = 0
			t.PausedTurn = nil
			if strings.TrimSpace(answer) != "" {
				t.PendingTitleRefine = false
			}
			t.Provider = provider
			t.LastActiveProvider = provider
			t.RoutedAccountID = routedID
			t.RoutedAccountLabel = routedLabel
			t.NextPrompt = ""
			if !th.IsHiddenChild() {
				t.UnreadCount++
			}
			if res.Usage != nil {
				usage := *res.Usage
				t.Usage = &usage
			}
			if autoDecision != nil {
				if clearContextPlanPrompt != "" {
					t.LastAutoProvider = ""
					t.LastAutoModel = ""
					t.LastAutoTier = ""
					t.LastAutoEffort = ""
					t.LastAutoTurnAt = ""
					t.LastAutoCompactionCount = compactionCountNow
					t.LastAutoConsecutiveError = 0
				} else {
					t.LastAutoProvider = provider
					t.LastAutoModel = autoWireModelFromActual(autoDecision.ModelID, req.WireModel)
					t.LastAutoTier = autoDecision.Tier
					t.LastAutoEffort = autoDecision.Effort
					t.LastAutoTurnAt = now
					t.LastAutoCompactionCount = compactionCountNow
					t.LastAutoConsecutiveError = 0
				}
			} else if !isAutoModel(req.ModelID) {
				t.LastAutoTurnAt = ""
				t.LastAutoConsecutiveError = 0
			}
			if title := strings.TrimSpace(res.SessionTitle); title != "" && !t.TitleLocked && !s.isReportThread(th.ID) && (t.Title == promptTitle || isUntitledThreadTitle(t.Title)) && sessionTitleFits(title, request) {
				t.Title = title
			}
			if clearContextPlanPrompt != "" {
				t.Status = model.ThreadRunning
				t.AccessMode = clearContextMode
				if len(t.ProviderSessions) > 0 {
					cloned := maps.Clone(t.ProviderSessions)
					delete(cloned, string(provider))
					t.ProviderSessions = cloned
				}
			} else if len(approvalResumes) > 0 {
				t.Status = model.ThreadRunning
			} else if len(t.Queue) > 0 && lt.ctx.Err() == nil {
				head := t.Queue[0]
				queued = &head
				t.Queue = t.Queue[1:]
				t.Status = model.ThreadRunning
			}
		})
		if clearContextPlanPrompt != "" || len(approvalResumes) > 0 || queued != nil {
			next = newLiveTurnWithLang(s.memberLang(req.MemberID))
			s.turns[th.ID] = next
		}
		s.turnMu.Unlock()
		// Emit lt's terminal done event before preparing/starting the next queued turn and before any
		// non-native auto-compaction so boundaries never interleave or stall behind a 90s compaction call.
		doneReply := lt.reply
		doneThread := lt.thread
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "done", ThreadID: th.ID, TurnID: lt.id, MessageID: doneReply.ID, Message: &doneReply, UserMessage: doneUserMsg, PrevMessageID: donePrevID, MessageCount: doneMsgCount, Thread: &doneThread, Account: routedLabel, Timestamp: now})
		resetIfUnstarted := func() {
			if s.turnFor(th.ID) == nil {
				if idle, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
					if t.Status == model.ThreadRunning {
						t.Status = model.ThreadIdle
					}
				}); err == nil {
					lt.thread = idle
				}
			}
		}
		var runNext func()
		if clearContextPlanPrompt != "" {
			started, err := s.startTurn(next, doneThread, req.MemberID, model.PromptInput{
				Prompt:          clearContextPlanPrompt,
				Model:           req.ModelID,
				ExecutionTarget: req.ExecutionTarget,
				AccessMode:      clearContextMode,
				ReasoningEffort: req.ReasoningEffort,
			})
			if err != nil {
				log.Printf("plan_clear_context: thread %s: %v", th.ID, err)
				resetIfUnstarted()
			} else {
				lt.thread = started.thread
				runNext = started.run
			}
		} else if len(approvalResumes) > 0 {
			started, err := s.startTurn(next, doneThread, req.MemberID, model.PromptInput{
				Prompt:          approvalResumePromptCtx(s.langContext(req.MemberID), approvalResumes),
				Model:           req.ModelID,
				ExecutionTarget: req.ExecutionTarget,
				AccessMode:      req.AccessMode,
				ReasoningEffort: req.ReasoningEffort,
				InternalResume:  true,
			})
			if err != nil {
				log.Printf("approval_resume: thread %s: %v", th.ID, err)
				resetIfUnstarted()
			} else {
				lt.thread = started.thread
				runNext = started.run
			}
		} else if queued != nil {
			started, err := s.startMemberTurn(next, doneThread, req.MemberID, queued.PromptInput)
			if err != nil {
				log.Printf("queue: thread %s: start %s: %v", th.ID, queued.ID, err)
				resetIfUnstarted()
			} else {
				lt.thread = started.thread
				runNext = started.run
			}
		}
		// Providers without native CLI auto-compaction (such as DeepSeek) compact asynchronously after `done`
		// so completion delivery is never blocked for up to 90s; MaybeAutoCompact broadcasts `auto_compacted`.
		if runNext == nil && !s.orch.HasNativeAutoCompact(provider) && res.Usage != nil && res.Usage.ContextWindow > 0 {
			memberID := req.MemberID
			threadID := th.ID
			go func() {
				cmpCtx, cmpCancel := context.WithTimeout(s.langContext(memberID), 90*time.Second)
				defer cmpCancel()
				if _, err := s.MaybeAutoCompact(cmpCtx, memberID, threadID); err != nil {
					log.Printf("auto_compact: thread %s: %v", threadID, err)
				}
			}()
		}
		if s.memoryMgr != nil && lt.ctx.Err() == nil && !th.IsHiddenChild() {
			s.memoryMgr.NotifyThreadSettled(req.MemberID)
		}
		if pendingPostCh != nil {
			replyID := lt.reply.ID
			priorCkp := lt.priorCheckpointID
			priorChanges := append([]model.GitFileChange(nil), lt.priorFileChanges...)
			postCh := pendingPostCh
			release := releasePending
			go func() {
				defer release()
				pr := <-postCh
				ckpID := pr.checkpointID
				if ckpID == "" {
					ckpID = priorCkp
				}
				merged := mergeTurnFileChanges(priorChanges, pr.fileChanges)
				if ckpID == "" && len(merged) == 0 {
					return
				}
				updated, uErr := s.store.UpdateMessage(th.ID, replyID, func(m *model.Message) {
					if ckpID != "" {
						m.CheckpointID = ckpID
					}
					if len(merged) > 0 {
						m.FileChanges = merged
					}
				})
				if uErr != nil {
					return
				}
				s.broadcast(model.StreamEvent{
					Type:      "message_updated",
					ThreadID:  th.ID,
					MessageID: updated.ID,
					Message:   &updated,
					Timestamp: time.Now().UTC().Format(time.RFC3339),
				})
			}()
		}
		if lt.ctx.Err() == nil && !th.IsHiddenChild() {
			s.maybeRefreshTitleAfterTurn(lt.thread, req.MemberID, request, answer, promptTitle, steps, lt.namedFromPrompt, clearContextPlanPrompt != "", lt.namingDone)
		}
		if runNext == nil && lt.ctx.Err() == nil && s.opts.NextPrompter != nil && !th.IsHiddenChild() {
			go s.suggestNextPrompt(req.MemberID, doneReply.ID, nextPromptRequest(doneThread, request, answer, steps))
		}
		if runNext == nil && lt.ctx.Err() == nil && s.nextPromptDistiller() != nil && !th.IsHiddenChild() {
			go s.maybeRefreshNextPromptProfile(req.MemberID, doneThread)
		}
		if runNext != nil {
			go runNext()
		} else if !th.IsHiddenChild() {
			if req.HookRunner != nil {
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
		lt.mu.Lock()
		var inlineImages []model.ImageInput
		for _, img := range lt.req.Images {
			if strings.TrimSpace(img.DataBase64) != "" && strings.TrimSpace(img.ID) == "" && strings.TrimSpace(img.Path) == "" {
				inlineImages = append(inlineImages, img)
			}
		}
		lt.mu.Unlock()
		pausedState := &model.PausedTurnState{
			Blocks:       steps,
			StartedAt:    lt.startedAt.UTC().Format(time.RFC3339),
			CheckpointID: checkpointID,
			FileChanges:  fileChanges,
			Images:       inlineImages,
		}
		if updated, err := s.store.MarkThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadRunning
			t.PausedTurn = pausedState
		}); err == nil {
			lt.thread = updated
		} else {
			lt.thread, _ = s.store.GetThread(th.ID)
		}
		s.finishPausedTurn(lt, th.ID)
	case stopped:
		s.turnMu.Lock()
		s.clearPendingApprovalResumesForThreadLocked(th.ID)
		s.turnMu.Unlock()
		reply.Content = i18n.T(lt.ctx, "작업을 중지했습니다.", "Task stopped.")
		reply.Blocks = steps
		var stopUserMsg *model.Message
		var stopPrevID string
		var stopMsgCount int
		lt.reply, stopUserMsg, stopPrevID, stopMsgCount = s.appendTurnReply(lt, reply)
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadIdle
			t.ResumeCount = 0
			t.PausedTurn = nil
		})
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "done", ThreadID: th.ID, TurnID: lt.id, MessageID: lt.reply.ID, Message: &lt.reply, UserMessage: stopUserMsg, PrevMessageID: stopPrevID, MessageCount: stopMsgCount, Thread: &lt.thread, Timestamp: now})
	default:
		s.turnMu.Lock()
		s.clearPendingApprovalResumesForThreadLocked(th.ID)
		s.turnMu.Unlock()
		errText := redactCredentials(runErr.Error())
		if runes := []rune(errText); len(runes) > 600 {
			errText = string(runes[:600]) + "…"
		}
		reply.Content = i18n.T(lt.ctx, "작업이 실패했습니다.\n\n", "Task failed.\n\n") + errText
		reply.Blocks = steps
		lt.err = errors.New(errText)
		var errUserMsg *model.Message
		var errPrevID string
		var errMsgCount int
		lt.reply, errUserMsg, errPrevID, errMsgCount = s.appendTurnReply(lt, reply)
		lt.thread, _ = s.store.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadError
			t.ResumeCount = 0
			t.PausedTurn = nil
			if !th.IsHiddenChild() {
				t.UnreadCount++
			}
			if isAutoModel(req.ModelID) {
				t.LastAutoConsecutiveError++
			}
			// A snoozed thread that fails comes back, so the failure is not left hidden until the wake time.
			t.WakeSnoozeForAttention(now)
		})
		s.finishTurn(lt, th.ID, model.StreamEvent{Type: "error", ThreadID: th.ID, TurnID: lt.id, MessageID: lt.reply.ID, Message: &lt.reply, UserMessage: errUserMsg, PrevMessageID: errPrevID, MessageCount: errMsgCount, Thread: &lt.thread, Error: errText, Timestamp: now})
	}
}

// wireEngines are the engines a bare wire model id belongs to, as ResolveModelProvider routes them.
var wireEngines = []struct{ wire, engine string }{
	{"claude-", "claude/"}, {"gpt-", "codex/"}, {"gemini-", "agy/"}, {"deepseek-", "deepseek/"},
}

// replyModelID is the model a reply records: the id the engine reported, in the menu's form. Native turns report the
// wire id the API answered with, claude-opus-5-5, while the request names claude/claude-opus-5-5; storing the two
// forms side by side made the app mark a model switch on every turn. The requested id is kept when the engine ran
// exactly it, and a bare wire id of a known engine gets that engine's prefix.
func replyModelID(requested, actual string) string {
	actual = strings.TrimSpace(actual)
	if actual == "" {
		return actual
	}
	if _, wire := router.ResolveModelProvider(requested, ""); strings.Contains(requested, "/") {
		if strings.EqualFold(wire, actual) {
			return requested
		}
	}
	if strings.Contains(actual, "/") {
		return actual
	}
	lower := strings.ToLower(actual)
	for _, e := range wireEngines {
		if strings.HasPrefix(lower, e.wire) {
			return e.engine + actual
		}
	}
	return actual
}

func accountLabel(acc *model.Account) string {
	label := strings.TrimSpace(acc.Email)
	if label == "" {
		label = acc.ID
	}
	if acc.ProxyLabel != "" {
		label += " · " + acc.ProxyLabel
	}
	return label
}

var urlCredentialsRe = regexp.MustCompile(`([A-Za-z][A-Za-z0-9+.-]*://)[^\s/@:]+:[^\s/@]+@`)

// redactCredentials hides user:password pairs inside URLs, such as proxy addresses in CLI errors.
func redactCredentials(s string) string {
	return urlCredentialsRe.ReplaceAllString(s, "${1}***@")
}

func isInlineDataImageBlock(b *model.TurnBlock) bool {
	if b == nil {
		return false
	}
	if b.Kind != model.BlockImage && b.ArtifactKind != "image" {
		return false
	}
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(b.ImageURL)), "data:image/")
}

// publishTurn records ev in the turn's timeline and sends it to the thread's streams in the same order.
func (s *Server) publishTurn(lt *liveTurn, ev model.StreamEvent) {
	// Materialize inline base64 data-URL images to durable artifacts BEFORE storing in lt.timeline or
	// broadcasting SSE so live streams and reconnect snapshots never ship multi-MB base64 strings.
	if isInlineDataImageBlock(ev.Block) {
		lt.mu.Lock()
		projectID := lt.req.ProjectID
		threadID := lt.req.ThreadID
		memberID := lt.req.MemberID
		workDir := lt.req.WorkspacePath
		finished := lt.finished
		lt.mu.Unlock()
		if finished {
			return
		}
		if threadID == "" {
			threadID = ev.ThreadID
		}
		if projectID == "" && threadID != "" && s.store != nil {
			if th, err := s.store.GetThread(threadID); err == nil {
				projectID = th.ProjectID
				if memberID == "" {
					memberID = th.MemberID
				}
				if workDir == "" {
					workDir = th.WorktreePath
				}
			}
		}
		persisted := s.persistInlineImageBlocks(projectID, threadID, memberID, workDir, []model.TurnBlock{*ev.Block})
		if len(persisted) > 0 {
			ev.Block = &persisted[0]
		}
	}
	lt.mu.Lock()
	defer lt.mu.Unlock()
	if lt.finished {
		return
	}
	if ev.Block != nil {
		applyPendingSubagentLink(lt, ev.Block)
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
	projectEnv := s.loadProjectEnvValues(memberFromReq(r), proj.ID)
	stdout, stderr, exitCode, runErr := harness.RunWorkspaceCommandWithEnv(ctx, workDir, body.Command, projectEnv)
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
	w.Header().Set("X-Accel-Buffering", "no")

	sub, snapshot := s.subscribeStream(id)
	defer s.unsubscribeStream(id, sub)

	write := func(ev model.StreamEvent) {
		ev = wireStreamEvent(ev)
		raw, _ := json.Marshal(ev)
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\nid: %d\n\n", ev.Type, string(raw), s.seq.Add(1))
		flusher.Flush()
	}
	// ready tells the client whether a turn is still running; a client that missed the end of a turn
	// learns from it that the reply is already stored.
	ready := model.StreamEvent{Type: "ready", ThreadID: id, Timestamp: time.Now().UTC().Format(time.RFC3339)}
	if th, err := s.store.GetThread(id); err == nil {
		ready.Thread = wireThreadPtr(&th)
	}
	write(ready)
	coalescer := newSSECoalescer(sseCoalesceWindow)
	if snapshot != nil {
		coalescer.SeedFromSnapshot(snapshot)
		write(*snapshot)
	}

	var (
		flushTimer *time.Timer
		flushCh    <-chan time.Time
	)
	defer func() {
		if flushTimer != nil {
			flushTimer.Stop()
		}
	}()
	armFlush := func() {
		if flushCh != nil {
			return
		}
		if flushTimer == nil {
			flushTimer = time.NewTimer(coalescer.window)
		} else {
			flushTimer.Reset(coalescer.window)
		}
		flushCh = flushTimer.C
	}
	disarmFlush := func() {
		if flushTimer != nil {
			if !flushTimer.Stop() {
				select {
				case <-flushTimer.C:
				default:
				}
			}
		}
		flushCh = nil
	}
	flushPending := func() {
		disarmFlush()
		if ev, ok := coalescer.Flush(); ok {
			write(ev)
		}
	}

	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-r.Context().Done():
			return
		case <-flushCh:
			flushCh = nil
			if ev, ok := coalescer.Flush(); ok {
				write(ev)
			}
		case <-ticker.C:
			flushPending()
			_, _ = fmt.Fprintf(w, "event: ping\ndata: {}\nid: %d\n\n", s.seq.Add(1))
			flusher.Flush()
		case ev, open := <-sub.ch:
			if !open {
				flushPending()
				if sub.evicted.Load() {
					_, _ = fmt.Fprintf(w, "event: resync\ndata: {\"reason\":\"lagged\"}\nid: %d\n\n", s.seq.Add(1))
					flusher.Flush()
				}
				return
			}
			toEmit, hasPending := coalescer.Push(ev)
			if !hasPending {
				disarmFlush()
			}
			for _, out := range toEmit {
				write(out)
			}
			if hasPending {
				armFlush()
			}
		}
	}
}

// workspaceChangeDelay gathers changes that land together, such as a turn's reply and its thread, into one event.
const workspaceChangeDelay = 250 * time.Millisecond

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
	w.Header().Set("X-Accel-Buffering", "no")
	writeRaw := func(event string, data []byte) {
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\nid: %d\n\n", event, data, s.seq.Add(1))
		flusher.Flush()
	}
	write := func(kind string) {
		_, _ = fmt.Fprintf(w, "event: %s\ndata: {\"type\":%q}\nid: %d\n\n", kind, kind, s.seq.Add(1))
		flusher.Flush()
	}
	writeResync := func() {
		writeRaw("resync", []byte(`{"reason":"lagged"}`))
	}

	memberID := memberFromReq(r)
	memberKey := memory.CanonicalKey(memberID)
	memEvents := s.subscribeMemoryEvents()
	defer s.unsubscribeMemoryEvents(memEvents)
	changed, changedLocal, changedDefault := s.memberChangedChannels(memberID)
	onChanged := func() bool {
		timer := time.NewTimer(workspaceChangeDelay)
		defer timer.Stop()
		select {
		case <-r.Context().Done():
			return false
		case <-timer.C:
		}
		changed, changedLocal, changedDefault = s.memberChangedChannels(memberID)
		write("changed")
		return true
	}
	write("ready")
	ticker := time.NewTicker(20 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case <-ticker.C:
			write("ping")
		case mev, open := <-memEvents:
			if !open {
				writeResync()
				return
			}
			if memberID != "" && mev.MemberID != "" && !ownedBy(mev.MemberID, memberKey) {
				continue
			}
			if raw, err := json.Marshal(map[string]any{"type": mev.Type, "payload": mev.Payload}); err == nil {
				writeRaw(mev.Type, raw)
			}
		case <-changed:
			if !onChanged() {
				return
			}
		case <-changedLocal:
			if !onChanged() {
				return
			}
		case <-changedDefault:
			if !onChanged() {
				return
			}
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
