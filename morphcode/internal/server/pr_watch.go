package server

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const prWatcherInterval = 45 * time.Second

var (
	prStatusCheckTimeout = 15 * time.Second
	fetchPRStatus        = gitops.PRStatus
)

var githubPRURLRe = regexp.MustCompile(`github\.com/([^/]+/[^/]+)/pull/(\d+)`)

// parsePRRef extracts repo ("owner/repo") and PR number from a GitHub PR URL if not supplied directly.
func parsePRRef(rawURL, repo string, number int) (string, int) {
	repo = strings.TrimSpace(repo)
	if m := githubPRURLRe.FindStringSubmatch(strings.TrimSpace(rawURL)); len(m) == 3 {
		if repo == "" {
			repo = m[1]
		}
		if number == 0 {
			if n, err := strconv.Atoi(m[2]); err == nil {
				number = n
			}
		}
	}
	return repo, number
}

func (s *Server) handleWatchPR(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		URL    string `json:"url"`
		Repo   string `json:"repo"`
		Number int    `json:"number"`
		Title  string `json:"title"`
		Until  string `json:"until"` // "checks" | "merged"
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	repo, number := parsePRRef(body.URL, body.Repo, body.Number)
	url := strings.TrimSpace(body.URL)
	if url == "" && repo != "" && number > 0 {
		url = fmt.Sprintf("https://github.com/%s/pull/%d", repo, number)
	}
	if url == "" && number <= 0 {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "pr_ref_required"})
		return
	}
	until := strings.ToLower(strings.TrimSpace(body.Until))
	if until == "" {
		until = "merged"
	}
	if until != "checks" && until != "merged" {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_watch_until"})
		return
	}

	var savedPR model.ThreadLinkedPR
	updated, err := s.store.MarkThread(id, func(t *model.Thread) {
		list := append([]model.ThreadLinkedPR(nil), t.LinkedPRs...)
		matched := false
		for i := range list {
			if samePRRef(list[i], url, repo, number) {
				if url != "" {
					list[i].URL = url
				}
				if repo != "" {
					list[i].Repo = repo
				}
				if number > 0 {
					list[i].Number = number
				}
				if strings.TrimSpace(body.Title) != "" {
					list[i].Title = strings.TrimSpace(body.Title)
				}
				if list[i].State == "" {
					list[i].State = "open"
				}
				list[i].Watched = true
				list[i].WatchUntil = until
				savedPR = list[i]
				matched = true
				break
			}
		}
		if !matched {
			savedPR = model.ThreadLinkedPR{
				Number:     number,
				Repo:       repo,
				URL:        url,
				Title:      strings.TrimSpace(body.Title),
				State:      "open",
				Watched:    true,
				WatchUntil: until,
			}
			list = append(list, savedPR)
		}
		t.LinkedPRs = list
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": wireThread(updated), "pr": savedPR})
}

func (s *Server) handleUnwatchPR(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if _, ok := s.memberThread(r, id); !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		URL    string `json:"url"`
		Repo   string `json:"repo"`
		Number int    `json:"number"`
	}
	_ = decodeOptionalJSON(w, r, &body)
	url := firstNonEmpty(body.URL, r.URL.Query().Get("url"))
	repo := firstNonEmpty(body.Repo, r.URL.Query().Get("repo"))
	number := body.Number
	if number == 0 {
		if raw := strings.TrimSpace(r.URL.Query().Get("number")); raw != "" {
			number, _ = strconv.Atoi(raw)
		}
	}
	repo, number = parsePRRef(url, repo, number)
	unwatchAll := url == "" && repo == "" && number == 0

	updated, err := s.store.MarkThread(id, func(t *model.Thread) {
		list := append([]model.ThreadLinkedPR(nil), t.LinkedPRs...)
		for i := range list {
			if unwatchAll || samePRRef(list[i], url, repo, number) {
				list[i].Watched = false
				list[i].WatchUntil = ""
			}
		}
		t.LinkedPRs = list
	})
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"thread": wireThread(updated)})
}

func samePRRef(pr model.ThreadLinkedPR, url, repo string, number int) bool {
	if url != "" && strings.EqualFold(strings.TrimSpace(pr.URL), strings.TrimSpace(url)) {
		return true
	}
	if number > 0 && pr.Number == number {
		if repo == "" || pr.Repo == "" || strings.EqualFold(pr.Repo, repo) {
			return true
		}
	}
	return false
}

// RunPRWatcher periodically polls threads with watched PRs and wakes or settles them on state changes.
func (s *Server) RunPRWatcher(ctx context.Context) {
	ticker := time.NewTicker(prWatcherInterval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			s.checkWatchedPRs(ctx)
		}
	}
}

func (s *Server) checkWatchedPRs(ctx context.Context) {
	for _, th := range s.store.ListThreads("", "") {
		hasWatched := false
		for _, pr := range th.LinkedPRs {
			if pr.Watched {
				hasWatched = true
				break
			}
		}
		if !hasWatched {
			continue
		}
		proj, err := s.store.GetProject(th.ProjectID)
		if err != nil {
			continue
		}
		workDir := proj.WorkspacePath
		if strings.TrimSpace(th.WorktreePath) != "" {
			workDir = th.WorktreePath
		}
		if workDir == "" || isMorphRelayOrigin(ctx, workDir) {
			continue
		}
		prCtx, cancel := context.WithTimeout(ctx, prStatusCheckTimeout)
		available, status, err := fetchPRStatus(prCtx, workDir)
		cancel()
		if err != nil || !available || status == nil {
			continue
		}
		checksState := summarizeChecksState(status.Checks)
		ev := prUpdateEvent{
			Repo:           "",
			Number:         status.Number,
			URL:            status.URL,
			Title:          status.Title,
			State:          strings.ToLower(strings.TrimSpace(status.State)),
			ChecksState:    checksState,
			ReviewDecision: strings.TrimSpace(status.ReviewStatus),
			Merged:         strings.EqualFold(status.State, "merged"),
		}
		s.applyPRUpdateToThread(th, ev)
	}
}

type prUpdateEvent struct {
	Event          string
	Repo           string
	Number         int
	URL            string
	Title          string
	State          string
	ChecksState    string
	ReviewDecision string
	HeadSHA        string
	Branch         string
	Merged         bool
	HasConflicts   bool
	Summary        string
}

func summarizeChecksState(checks []model.GitCheckRun) string {
	if len(checks) == 0 {
		return ""
	}
	pending := false
	for _, c := range checks {
		concl := strings.ToLower(strings.TrimSpace(c.Conclusion))
		st := strings.ToLower(strings.TrimSpace(c.Status))
		switch concl {
		case "failure", "failed", "error", "timed_out", "cancelled", "action_required":
			return "failing"
		}
		switch st {
		case "failure", "failed", "error", "timed_out", "cancelled", "action_required":
			return "failing"
		case "pending", "queued", "in_progress", "expected":
			pending = true
		}
	}
	if pending {
		return "pending"
	}
	return "passing"
}

// handleGitHubWebhook accepts normalized or GitHub-formatted PR/check/review webhook events (authenticated
// with the daemon broker/API token) and updates/wakes/settles matching watched threads.
func (s *Server) handleGitHubWebhook(w http.ResponseWriter, r *http.Request) {
	var raw map[string]any
	if err := json.NewDecoder(r.Body).Decode(&raw); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	ev := parseGitHubWebhookEvent(r.Header.Get("X-GitHub-Event"), raw)
	hasPRRef := ev.Number > 0 || ev.URL != ""
	hasCommitRef := ev.Repo != "" && (ev.HeadSHA != "" || ev.Branch != "")
	if !hasPRRef && !hasCommitRef {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "missing_pr_reference"})
		return
	}
	matched := 0
	for _, th := range s.store.ListThreads("", "") {
		for _, pr := range th.LinkedPRs {
			if pr.Watched && matchesWatchedPR(th, pr, ev) {
				s.applyPRUpdateToThread(th, ev)
				matched++
				break
			}
		}
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "matchedThreads": matched})
}

func matchesWatchedPR(th model.Thread, pr model.ThreadLinkedPR, ev prUpdateEvent) bool {
	if samePRRef(pr, ev.URL, ev.Repo, ev.Number) {
		return true
	}
	if ev.Number == 0 && (ev.Repo == "" || pr.Repo == "" || strings.EqualFold(pr.Repo, ev.Repo)) {
		if ev.HeadSHA != "" && pr.HeadSHA != "" && strings.EqualFold(pr.HeadSHA, ev.HeadSHA) {
			return true
		}
		if ev.Branch != "" && th.Branch != "" && strings.EqualFold(th.Branch, ev.Branch) {
			return true
		}
	}
	return false
}

func mapWebhookCheckState(conclusion, state string) string {
	for _, v := range []string{conclusion, state} {
		switch strings.ToLower(strings.TrimSpace(v)) {
		case "failure", "failed", "timed_out", "action_required", "error", "cancelled":
			return "failing"
		case "success", "neutral", "skipped":
			return "passing"
		case "pending", "in_progress", "queued", "expected":
			return "pending"
		}
	}
	return ""
}

func parseGitHubWebhookEvent(headerEvent string, raw map[string]any) prUpdateEvent {
	eventName := strings.ToLower(firstNonEmpty(headerEvent, stringField(raw, "event")))
	rawState := strings.ToLower(stringField(raw, "state"))
	rawConclusion := strings.ToLower(stringField(raw, "conclusion"))
	rawReviewState := stringField(raw, "reviewState")

	ev := prUpdateEvent{
		Event:          eventName,
		Repo:           stringField(raw, "repo"),
		URL:            stringField(raw, "url"),
		Title:          stringField(raw, "title"),
		ChecksState:    strings.ToLower(stringField(raw, "checksState")),
		ReviewDecision: stringField(raw, "reviewDecision"),
		HeadSHA:        stringField(raw, "headSha"),
		Branch:         stringField(raw, "branch"),
		Summary:        stringField(raw, "summary"),
	}
	if n, ok := raw["number"].(float64); ok && n > 0 {
		ev.Number = int(n)
	} else if n, ok := raw["prNumber"].(float64); ok && n > 0 {
		ev.Number = int(n)
	}
	if b, ok := raw["merged"].(bool); ok {
		ev.Merged = b
	}
	if b, ok := raw["hasConflicts"].(bool); ok {
		ev.HasConflicts = b
	}
	if repoObj, ok := raw["repository"].(map[string]any); ok && ev.Repo == "" {
		ev.Repo = stringField(repoObj, "full_name")
	}
	if prObj, ok := raw["pull_request"].(map[string]any); ok {
		if ev.Number == 0 {
			if n, ok := prObj["number"].(float64); ok {
				ev.Number = int(n)
			}
		}
		if ev.URL == "" {
			ev.URL = stringField(prObj, "html_url")
		}
		if ev.Title == "" {
			ev.Title = stringField(prObj, "title")
		}
		if rawState == "" {
			rawState = strings.ToLower(stringField(prObj, "state"))
		}
		if merged, ok := prObj["merged"].(bool); ok && merged {
			ev.Merged = true
		}
		if head, ok := prObj["head"].(map[string]any); ok {
			if ev.HeadSHA == "" {
				ev.HeadSHA = stringField(head, "sha")
			}
			if ev.Branch == "" {
				ev.Branch = stringField(head, "ref")
			}
		}
		if mergeableState := strings.ToLower(stringField(prObj, "mergeable_state")); mergeableState == "dirty" {
			ev.HasConflicts = true
		}
	}
	if reviewObj, ok := raw["review"].(map[string]any); ok {
		st := strings.ToUpper(stringField(reviewObj, "state"))
		if st != "" {
			ev.ReviewDecision = st
		}
		if ev.Summary == "" {
			ev.Summary = stringField(reviewObj, "body")
		}
	}
	if checkRunObj, ok := raw["check_run"].(map[string]any); ok {
		if ev.HeadSHA == "" {
			ev.HeadSHA = stringField(checkRunObj, "head_sha")
		}
		if rawConclusion == "" {
			rawConclusion = strings.ToLower(stringField(checkRunObj, "conclusion"))
		}
		if rawState == "" {
			rawState = strings.ToLower(stringField(checkRunObj, "status"))
		}
	}
	if checkSuiteObj, ok := raw["check_suite"].(map[string]any); ok {
		if ev.HeadSHA == "" {
			ev.HeadSHA = stringField(checkSuiteObj, "head_sha")
		}
		if ev.Branch == "" {
			ev.Branch = stringField(checkSuiteObj, "head_branch")
		}
		if rawConclusion == "" {
			rawConclusion = strings.ToLower(stringField(checkSuiteObj, "conclusion"))
		}
		if rawState == "" {
			rawState = strings.ToLower(stringField(checkSuiteObj, "status"))
		}
	}

	switch eventName {
	case "check_run", "check_suite", "status":
		// Check/status events carry check conclusion/status, never PR open/closed/merged state.
		if ev.ChecksState == "" {
			ev.ChecksState = mapWebhookCheckState(rawConclusion, rawState)
		}
	case "pull_request_review":
		// Review events carry review state, never PR open/closed/merged state.
		if ev.ReviewDecision == "" {
			if rs := firstNonEmpty(rawReviewState, rawState); rs != "" {
				ev.ReviewDecision = strings.ToUpper(rs)
			}
		}
	case "pull_request":
		ev.State = rawState
		if ev.Merged || ev.State == "merged" {
			ev.Merged = true
			ev.State = "merged"
		}
	default:
		ev.State = rawState
		if ev.Merged || ev.State == "merged" {
			ev.Merged = true
			ev.State = "merged"
		}
	}

	ev.Repo, ev.Number = parsePRRef(ev.URL, ev.Repo, ev.Number)
	return ev
}

func stringField(m map[string]any, key string) string {
	if s, ok := m[key].(string); ok {
		return strings.TrimSpace(s)
	}
	return ""
}

func applyPRUpdateFields(ctx context.Context, t *model.Thread, ev prUpdateEvent, now string) (mutated bool, settled bool, actionReason string, matchedNumber int) {
	list := append([]model.ThreadLinkedPR(nil), t.LinkedPRs...)
	for i := range list {
		if !matchesWatchedPR(*t, list[i], ev) {
			continue
		}
		matchedNumber = list[i].Number
		before := list[i]
		prevChecks := before.ChecksState
		prevReview := before.ReviewDecision
		prevState := before.State

		if ev.URL != "" && (list[i].URL == "" || githubPRURLRe.MatchString(ev.URL)) {
			list[i].URL = ev.URL
		}
		if ev.Repo != "" {
			list[i].Repo = ev.Repo
		}
		if ev.Title != "" {
			list[i].Title = ev.Title
		}
		if ev.HeadSHA != "" {
			list[i].HeadSHA = ev.HeadSHA
		}
		if ev.State != "" {
			list[i].State = ev.State
		}
		if ev.ChecksState != "" {
			list[i].ChecksState = ev.ChecksState
		}
		if ev.ReviewDecision != "" {
			list[i].ReviewDecision = ev.ReviewDecision
		}

		switch {
		case ev.Merged || strings.EqualFold(list[i].State, "merged"):
			list[i].State = "merged"
			list[i].Watched = false
			if t.SettledAt == "" {
				t.SettledAt = now
				mutated = true
			}
			if t.ArchivedAt == "" {
				t.ArchivedAt = now
				mutated = true
			}
			if t.UnreadCount != 0 {
				t.UnreadCount = 0
				mutated = true
			}
			settled = true
		case ev.HasConflicts:
			actionReason = i18n.Tf(ctx, "PR #%d에 머지 충돌이 발생했습니다. 충돌을 해결해 주세요.", "PR #%d has merge conflicts. Please resolve them.", list[i].Number)
		case ev.ChecksState == "failing" && prevChecks != "failing":
			actionReason = i18n.Tf(ctx, "PR #%d의 CI 체크가 실패했습니다. 로그를 확인하고 수정해 주세요.", "CI checks failed on PR #%d. Please inspect the logs and fix the issue.", list[i].Number)
		case strings.EqualFold(ev.ReviewDecision, "CHANGES_REQUESTED") && !strings.EqualFold(prevReview, "CHANGES_REQUESTED"):
			actionReason = i18n.Tf(ctx, "PR #%d에 리뷰 변경 요청이 등록되었습니다. 코멘트를 확인해 주세요.", "Changes were requested on PR #%d. Please review the comments.", list[i].Number)
		case ev.ChecksState == "passing" && prevChecks != "passing" && list[i].WatchUntil == "checks":
			list[i].Watched = false
			actionReason = i18n.Tf(ctx, "PR #%d의 모든 필수 CI 체크가 통과했습니다.", "All required CI checks passed on PR #%d.", list[i].Number)
		case ev.Summary != "" && prevState == list[i].State:
			actionReason = i18n.Tf(ctx, "PR #%d에 새 업데이트가 있습니다: %s", "PR #%d has a new update: %s", list[i].Number, ev.Summary)
		}
		if list[i] != before {
			mutated = true
		}
		break
	}
	if mutated {
		t.LinkedPRs = list
	}
	return mutated, settled, actionReason, matchedNumber
}

func (s *Server) applyPRUpdateToThread(th model.Thread, ev prUpdateEvent) {
	ctx := s.langContext(th.MemberID)
	now := time.Now().UTC().Format(time.RFC3339)

	// No-op diff guard: skip write-locking SQLite and waking /v1/code/events when a 45s PR poll
	// observes no state change, merge settlement, or actionable event.
	cur, err := s.store.GetThread(th.ID)
	if err != nil {
		return
	}
	probe := cur
	mutated, settled, actionReason, matchedNumber := applyPRUpdateFields(ctx, &probe, ev, now)
	if !mutated && !settled && actionReason == "" {
		return
	}

	updated := cur
	if mutated || settled {
		actionReason = ""
		settled = false
		matchedNumber = 0
		updated, err = s.store.MarkThread(th.ID, func(t *model.Thread) {
			_, settled, actionReason, matchedNumber = applyPRUpdateFields(ctx, t, ev, now)
		})
		if err != nil {
			return
		}
	}
	if settled {
		prNum := matchedNumber
		if prNum == 0 {
			prNum = ev.Number
		}
		msg, mErr := s.store.AppendMessage(model.Message{
			ThreadID: th.ID,
			Role:     "system",
			Content:  i18n.Tf(ctx, "PR #%d가 머지되어 스레드를 자동 보관했습니다.", "PR #%d was merged and the thread was archived automatically.", prNum),
		})
		if mErr == nil {
			s.broadcast(model.StreamEvent{
				Type:      "pr_merged",
				ThreadID:  th.ID,
				Thread:    &updated,
				MessageID: msg.ID,
				Message:   &msg,
				Timestamp: now,
			})
		}
		return
	}
	if actionReason == "" {
		return
	}
	s.broadcast(model.StreamEvent{
		Type:      "pr_watch_event",
		ThreadID:  th.ID,
		Thread:    &updated,
		Delta:     actionReason,
		Timestamp: now,
	})
	lt, ok := s.reserveTurnForMember(th.ID, updated.MemberID)
	if !ok {
		return
	}
	started, err := s.startTurn(lt, updated, updated.MemberID, model.PromptInput{
		Prompt: actionReason,
	})
	if err == nil && started.run != nil {
		go started.run()
	}
}

// handleGetPRGuide returns the stored PR review guide for thread {id}, or null when none exists.
func (s *Server) handleGetPRGuide(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"guide": th.PRGuide})
}

// handleGeneratePRGuide builds and stores a concise natural-language PR walkthrough/review guide cached by headSha.
func (s *Server) handleGeneratePRGuide(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	var body struct {
		HeadSHA string `json:"headSha"`
		Force   bool   `json:"force"`
		Base    string `json:"base"`
	}
	if !decodeOptionalJSON(w, r, &body) {
		return
	}
	proj, err := s.store.GetProject(th.ProjectID)
	if err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
		return
	}
	workDir := proj.WorkspacePath
	if strings.TrimSpace(th.WorktreePath) != "" {
		workDir = th.WorktreePath
	}

	headSHA := strings.TrimSpace(body.HeadSHA)
	if headSHA == "" && workDir != "" {
		if gitBin, gBinErr := gitops.GitBinary(); gBinErr == nil {
			if out, gErr := exec.CommandContext(r.Context(), gitBin, "-C", workDir, "rev-parse", "HEAD").Output(); gErr == nil {
				headSHA = strings.TrimSpace(string(out))
			}
		}
	}
	if th.PRGuide != nil && !body.Force && headSHA != "" && th.PRGuide.HeadSHA == headSHA {
		writeJSON(w, http.StatusOK, map[string]any{"guide": th.PRGuide, "cached": true})
		return
	}

	var keyFiles []string
	var diffText string
	if workDir != "" {
		base := firstNonEmpty(strings.TrimSpace(body.Base), th.BaseBranch)
		if base == "" {
			base = gitops.DefaultBranch(r.Context(), workDir)
		}
		if d, dErr := gitops.BranchDiff(r.Context(), workDir, base); dErr == nil && d != nil {
			diffText = d.Diff
			for _, f := range d.Files {
				keyFiles = append(keyFiles, f.Path)
			}
		}
		if status, sErr := gitops.Status(r.Context(), workDir); sErr == nil {
			for _, f := range status.Files {
				keyFiles = append(keyFiles, f.Path)
			}
		}
		if len(keyFiles) == 0 && base != "" {
			if gitBin, gBinErr := gitops.GitBinary(); gBinErr == nil {
				if out, fErr := exec.CommandContext(r.Context(), gitBin, "-C", workDir, "diff", "--name-only", base+"...HEAD").Output(); fErr == nil {
					for _, line := range strings.Split(strings.TrimSpace(string(out)), "\n") {
						if l := strings.TrimSpace(line); l != "" {
							keyFiles = append(keyFiles, l)
						}
					}
				}
			}
		}
	}

	msgs := s.store.ListMessages(id)
	why := ""
	for _, m := range msgs {
		if m.Role == "user" && strings.TrimSpace(m.Content) != "" {
			why = strings.TrimSpace(m.Content)
			if len([]rune(why)) > 300 {
				why = string([]rune(why)[:300]) + "..."
			}
			break
		}
	}
	ctx := r.Context()
	summary := latestThreadSummary(msgs)
	if summary == "" {
		branch := firstNonEmpty(th.Branch, "HEAD")
		if i18n.FromContext(ctx) == i18n.LangEN {
			summary = fmt.Sprintf("%d file(s) changed on branch %s.", len(keyFiles), branch)
		} else {
			summary = fmt.Sprintf("브랜치 %s에서 %d개 파일이 변경되었습니다.", branch, len(keyFiles))
		}
	}
	var risks []string
	if len(keyFiles) > 10 {
		risks = append(risks, i18n.Tf(ctx,
			"변경 파일 수가 많음(%d개): 회귀 테스트 범위를 확인하세요.",
			"Large number of changed files (%d): verify regression test coverage.",
			len(keyFiles),
		))
	}
	if strings.Contains(strings.ToLower(diffText), "migration") || strings.Contains(strings.ToLower(diffText), "alter table") {
		risks = append(risks, i18n.T(ctx,
			"DB 스키마/마이그레이션 변경 포함: 기존 데이터 호환성을 확인하세요.",
			"Includes DB schema/migration changes: verify compatibility with existing data.",
		))
	}
	verification := i18n.T(ctx,
		"관련 단위 테스트 및 빌드 검증 결과를 PR 코멘트와 CI 체크에서 확인하세요.",
		"Verify relevant unit tests and build checks in the PR comments and CI status.",
	)
	var prNum int
	var prURL string
	if len(th.LinkedPRs) > 0 {
		prNum = th.LinkedPRs[0].Number
		prURL = th.LinkedPRs[0].URL
	}

	var md strings.Builder
	md.WriteString(i18n.Tf(ctx, "## PR 리뷰 가이드: %s\n\n", "## PR Review Guide: %s\n\n", th.Title))
	md.WriteString(i18n.Tf(ctx, "### 변경 요약\n%s\n\n", "### Summary of Changes\n%s\n\n", summary))
	if why != "" {
		md.WriteString(i18n.Tf(ctx, "### 배경 / 요청\n%s\n\n", "### Background / Request\n%s\n\n", why))
	}
	if len(keyFiles) > 0 {
		md.WriteString(i18n.T(ctx, "### 주요 변경 파일\n", "### Key Changed Files\n"))
		for _, f := range keyFiles {
			fmt.Fprintf(&md, "- `%s`\n", f)
		}
		md.WriteString("\n")
	}
	if len(risks) > 0 {
		md.WriteString(i18n.T(ctx, "### 리스크 및 확인 포인트\n", "### Risks & Review Points\n"))
		for _, rk := range risks {
			fmt.Fprintf(&md, "- %s\n", rk)
		}
		md.WriteString("\n")
	}
	md.WriteString(i18n.Tf(ctx, "### 검증 방법\n%s\n", "### Verification\n%s\n", verification))

	guide := &model.ThreadPRGuide{
		HeadSHA:      headSHA,
		PRNumber:     prNum,
		PRURL:        prURL,
		Title:        th.Title,
		Summary:      summary,
		Why:          why,
		KeyFiles:     keyFiles,
		Risks:        risks,
		Verification: verification,
		Markdown:     md.String(),
		UpdatedAt:    time.Now().UTC().Format(time.RFC3339),
	}
	if _, err := s.store.MarkThread(id, func(t *model.Thread) {
		t.PRGuide = guide
	}); err != nil {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"guide": guide, "cached": false})
}

// isMorphRelayOrigin reports whether workDir's origin remote points to a Morph git relay URL rather than GitHub.
func isMorphRelayOrigin(ctx context.Context, workDir string) bool {
	if strings.TrimSpace(workDir) == "" {
		return false
	}
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return false
	}
	out, err := exec.CommandContext(ctx, gitBin, "-C", workDir, "remote", "get-url", "origin").Output()
	if err != nil {
		return false
	}
	u := strings.ToLower(strings.TrimSpace(string(out)))
	return strings.Contains(u, "/git/relay") ||
		strings.Contains(u, "morph-git-relay") ||
		strings.Contains(u, "127.0.0.1") ||
		strings.Contains(u, "localhost")
}
