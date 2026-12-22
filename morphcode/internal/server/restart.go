package server

import (
	"context"
	"log"
	"strconv"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// maxAutoResumes is how many graceful restarts in a row one turn resumes through (e.g. app updates or deploys).
// maxCrashAutoResumes caps ungraceful crashes (SIGKILL, OOM, panic) so a turn that crashes the daemon fails its
// thread instead of crash-looping without end.
const (
	maxAutoResumes      = 10
	maxCrashAutoResumes = 3
)

// resumePrompt asks the agent to finish request, which a restart cut off, without redoing the work already done.
func resumePrompt(request string) string {
	return resumePromptCtx(context.Background(), request)
}

func resumePromptCtx(ctx context.Context, request string) string {
	return i18n.Tf(ctx,
		"[진행 중이던 요청]\n%s\n\n서버가 다시 시작되어 위 요청을 처리하던 작업이 중간에 멈췄습니다. 작업 폴더의 현재 상태를 먼저 확인하고, 이미 끝낸 작업은 반복하지 말고 남은 작업을 이어서 마무리하세요. 사용자에게 서버 재시작을 언급하지 말고 원래 요청에 대한 결과만 자연스럽게 답하세요.",
		"[In-progress request]\n%s\n\nThe server restarted while handling the request above. Check the current state of the workspace first, avoid repeating already-completed work, and finish what remains. Do not mention the server restart to the user—simply reply naturally with the result of their original request.",
		strings.TrimSpace(request),
	)
}

// PauseTurnsForRestart stops every running turn as the daemon shuts down, and waits up to timeout for them to
// store what they did. Their threads stay running, so the member's apps keep following them and the next daemon
// resumes them. No new turn starts afterwards.
func (s *Server) PauseTurnsForRestart(timeout time.Duration) {
	s.turnMu.Lock()
	s.stopping = true
	running := make([]*liveTurn, 0, len(s.turns))
	for _, lt := range s.turns {
		running = append(running, lt)
	}
	s.turnMu.Unlock()
	if len(running) == 0 {
		return
	}
	log.Printf("morphcode: pausing %d running turn(s) for the restart", len(running))
	for _, lt := range running {
		lt.mu.Lock()
		lt.pausing = true
		lt.mu.Unlock()
		lt.cancel()
	}
	// A turn leaves s.turns once it stores its reply; a thread reserved for a turn that never ran leaves as it is
	// released.
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		s.turnMu.Lock()
		left := len(s.turns)
		s.turnMu.Unlock()
		if left == 0 {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	log.Printf("morphcode: some turns did not pause within %s", timeout)
}

// ResumeInterruptedTurns picks up every turn that was running when the daemon last stopped, in its own thread,
// with the request it was working on. Call it once the daemon serves, since the agents reach the model through
// it. A turn that already resumed maxAutoResumes times, or has no request to continue, fails its thread with a
// note. It returns how many turns it resumed.
func (s *Server) ResumeInterruptedTurns() int {
	pendingByThread := make(map[string][]model.Approval)
	for _, apr := range s.store.ListApprovals("", true) {
		pendingByThread[apr.ThreadID] = append(pendingByThread[apr.ThreadID], apr)
	}
	resumed := 0
	for _, th := range s.store.ListThreads("", "") {
		if s.turnFor(th.ID) != nil {
			continue
		}
		if th.IsSubagent() && (th.Status == model.ThreadRunning || th.Status == model.ThreadAwaitingApproval) {
			// Legacy orphaned subagent threads with no stored task have nothing to resume; settle them idle.
			if _, ok := s.resumeInput(th, s.store.ListMessages(th.ID)); !ok {
				if updated, err := s.store.MarkThread(th.ID, func(t *model.Thread) { t.Status = model.ThreadIdle }); err == nil {
					s.broadcast(model.StreamEvent{Type: "ready", ThreadID: th.ID, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
				}
				continue
			}
		}
		pending := pendingByThread[th.ID]
		switch th.Status {
		case model.ThreadRunning:
			// Approvals the stopped turn waited on answer nothing now; the resumed turn asks again.
			for _, apr := range pending {
				_, _ = s.store.DecideApprovalWithOptions(apr.ID, model.ApprovalDenied, "system-restart", store.DecideApprovalOptions{
					KeepRunning: true,
				})
			}
		case model.ThreadAwaitingApproval:
			// Standalone local-action approvals have no backing turn and must stay actionable across restarts.
			// In-turn tool approvals lost their waiting turn process/context, so deny them and resume the turn.
			hasInTurn := false
			hasStandalone := false
			for _, apr := range pending {
				if apr.InTurn {
					hasInTurn = true
				} else {
					hasStandalone = true
				}
			}
			if !hasInTurn {
				continue
			}
			for _, apr := range pending {
				if apr.InTurn {
					_, _ = s.store.DecideApprovalWithOptions(apr.ID, model.ApprovalDenied, "system-restart", store.DecideApprovalOptions{
						KeepRunning: !hasStandalone,
					})
				}
			}
			if hasStandalone {
				continue
			}
			if refreshed, err := s.store.GetThread(th.ID); err == nil {
				th = refreshed
			}
		default:
			continue
		}
		limit := maxCrashAutoResumes
		if th.PausedTurn != nil {
			limit = maxAutoResumes
		}
		if th.ResumeCount < limit && s.resumeTurn(th) {
			resumed++
			continue
		}
		if failed, err := s.store.FailInterruptedThreadCtx(s.langContext(th.MemberID), th.ID); err == nil {
			s.broadcast(model.StreamEvent{Type: "ready", ThreadID: th.ID, Thread: &failed, Timestamp: time.Now().UTC().Format(time.RFC3339)})
		}
	}
	if resumed > 0 {
		log.Printf("morphcode: resumed %d turn(s) the restart stopped", resumed)
	}
	return resumed
}

// resumeTurn starts a turn that continues the thread's last request, and reports whether it started.
func (s *Server) resumeTurn(th model.Thread) bool {
	in, ok := s.resumeInput(th, s.store.ListMessages(th.ID))
	if !ok {
		return false
	}
	lt, ok := s.reserveTurnForMember(th.ID, th.MemberID)
	if !ok {
		return false
	}
	if th.PausedTurn != nil {
		lt.mu.Lock()
		lt.timeline.Seed(th.PausedTurn.Blocks)
		if started, err := time.Parse(time.RFC3339, th.PausedTurn.StartedAt); err == nil && !started.IsZero() {
			lt.startedAt = started
		}
		lt.priorCheckpointID = th.PausedTurn.CheckpointID
		if len(th.PausedTurn.FileChanges) > 0 {
			lt.priorFileChanges = append([]model.GitFileChange(nil), th.PausedTurn.FileChanges...)
		}
		lt.mu.Unlock()
	}
	counted, err := s.store.MarkThread(th.ID, func(t *model.Thread) { t.ResumeCount++ })
	if err != nil {
		s.releaseTurn(th.ID, lt)
		return false
	}
	th = counted
	memberID := th.MemberID
	if memberID == "" {
		memberID = "default"
	}
	started, err := s.startTurn(lt, th, memberID, in)
	if err != nil {
		log.Printf("morphcode: resume thread %s: %v", th.ID, err)
		return false
	}
	go started.run()
	return true
}

// resumeInput reconstructs the last user request together with its quoted passages and attached images and
// files, plus any quotes and images sent via steering or saved inline on PausedTurn, so resuming after a
// restart never drops quoted, visual or file context.
func (s *Server) resumeInput(th model.Thread, msgs []model.Message) (model.PromptInput, bool) {
	var lastUser *model.Message
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			lastUser = &msgs[i]
			break
		}
	}
	if lastUser == nil {
		return model.PromptInput{}, false
	}
	request := strings.TrimSpace(lastUser.Content)
	// The passages the request quoted, and those input sent into the stopped turn quoted, go back to the agent.
	var quotes []model.QuoteInput
	seenQuote := make(map[model.QuoteInput]bool)
	addQuotes := func(blocks []model.TurnBlock) {
		for _, q := range quotesFromBlocks(blocks) {
			if !seenQuote[q] {
				seenQuote[q] = true
				quotes = append(quotes, q)
			}
		}
	}
	addQuotes(lastUser.Blocks)
	if th.PausedTurn != nil {
		for _, blk := range th.PausedTurn.Blocks {
			if blk.Kind == model.BlockUserInput {
				addQuotes(blk.Quotes)
			}
		}
	}
	quotes = model.SanitizeQuotes(quotes)
	if request == "" && len(quotes) == 0 {
		request = i18n.T(s.langContext(th.MemberID), "첨부한 이미지를 보고 요청을 처리해 주세요.", "Please look at the attached image and handle the request.")
	}

	var images []model.ImageInput
	var attachments []model.ImageInput
	seenImage := make(map[string]bool)
	seenFile := make(map[string]bool)

	addImage := func(raw model.ImageInput) {
		resolved := s.resolveAttachment(raw)
		if strings.TrimSpace(resolved.DataBase64) == "" &&
			strings.TrimSpace(resolved.Path) == "" &&
			strings.TrimSpace(resolved.ID) == "" &&
			strings.TrimSpace(resolved.URL) == "" {
			return
		}
		key := imageDedupKey(resolved)
		if key != "" {
			if seenImage[key] {
				return
			}
			seenImage[key] = true
		}
		images = append(images, resolved)
	}
	addFile := func(raw model.ImageInput) {
		resolved := s.resolveAttachment(raw)
		if strings.TrimSpace(resolved.Path) == "" &&
			strings.TrimSpace(resolved.ID) == "" &&
			strings.TrimSpace(resolved.URL) == "" {
			return
		}
		key := imageDedupKey(resolved)
		if key != "" {
			if seenFile[key] {
				return
			}
			seenFile[key] = true
		}
		attachments = append(attachments, resolved)
	}
	collectBlocks := func(blocks []model.TurnBlock) {
		for _, blk := range blocks {
			if blk.Kind != model.BlockArtifact && blk.Kind != model.BlockImage {
				continue
			}
			raw := model.ImageInput{
				ID:       blk.ArtifactID,
				Path:     blk.FilePath,
				Name:     blk.Title,
				MimeType: blk.MimeType,
				URL:      blk.ImageURL,
			}
			resolved := s.resolveAttachment(raw)
			if blk.Kind == model.BlockImage || blk.ArtifactKind == "image" || isImageAttachment(resolved) {
				addImage(resolved)
			} else if blk.ArtifactKind == "file" {
				addFile(resolved)
			}
		}
	}

	collectBlocks(lastUser.Blocks)
	if th.PausedTurn != nil {
		for _, blk := range th.PausedTurn.Blocks {
			if blk.Kind == model.BlockUserInput && len(blk.Images) > 0 {
				collectBlocks(blk.Images)
			}
		}
		for _, img := range th.PausedTurn.Images {
			addImage(img)
		}
	}

	return model.PromptInput{
		Prompt:      request,
		Images:      images,
		Attachments: attachments,
		Quotes:      quotes,
		InputSource: model.SanitizeInputSource(lastUser.InputSource),
		Resume:      true,
	}, true
}

func imageDedupKey(img model.ImageInput) string {
	if id := strings.TrimSpace(img.ID); id != "" {
		return "id:" + id
	}
	if p := strings.TrimSpace(img.Path); p != "" {
		return "path:" + p
	}
	if u := strings.TrimSpace(img.URL); u != "" {
		return "url:" + u
	}
	if b64 := strings.TrimSpace(img.DataBase64); b64 != "" {
		if len(b64) > 64 {
			return "b64:" + b64[:64] + ":" + strconv.Itoa(len(b64))
		}
		return "b64:" + b64
	}
	return ""
}
