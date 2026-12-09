package server

import (
	"context"
	"log"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// maxAutoResumes is how many graceful restarts in a row one turn resumes through (e.g. app updates or deploys).
// maxCrashAutoResumes caps ungraceful crashes (SIGKILL, OOM, panic) so a turn that crashes the daemon fails its
// thread instead of crash-looping without end.
const (
	maxAutoResumes      = 10
	maxCrashAutoResumes = 3
)

// resumePrompt asks the agent to finish request, which a restart cut off, without redoing the work already done.
func resumePrompt(ctx context.Context, request string) string {
	return i18n.Tf(ctx,
		"[진행 중이던 요청]\n%s\n\n서버가 다시 시작되어 위 요청을 처리하던 작업이 중간에 멈췄습니다. 작업 폴더의 현재 상태를 먼저 확인하고, "+
			"이미 끝낸 작업은 반복하지 말고 남은 작업을 이어서 마무리하세요. 사용자에게 서버 재시작을 언급하지 말고 원래 요청에 대한 결과만 자연스럽게 답하세요.",
		"[In-progress request]\n%s\n\nThis task was interrupted partway through by a server restart. Check the current state of the workspace first, "+
			"avoid repeating work already completed, and finish the remaining work. Do not mention the server restart to the user—just reply naturally with the result for the original request.",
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
	resumed := 0
	for _, th := range s.store.ListThreads("", "") {
		if th.Status != model.ThreadRunning || s.turnFor(th.ID) != nil {
			continue
		}
		// Approvals the stopped turn waited on answer nothing now; the resumed turn asks again.
		for _, apr := range s.store.ListApprovals("", true) {
			if apr.ThreadID == th.ID {
				_, _ = s.store.DecideApproval(apr.ID, model.ApprovalDenied, "system-restart")
			}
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
	memberID := th.MemberID
	if memberID == "" {
		memberID = "local"
	}
	langCtx := s.langContext(memberID)
	request := lastRequest(langCtx, s.store.ListMessages(th.ID))
	if request == "" {
		return false
	}
	lt, ok := s.reserveTurn(th.ID, langCtx)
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
	started, err := s.startTurn(lt, th, memberID, model.PromptInput{Prompt: request, Resume: true})
	if err != nil {
		log.Printf("morphcode: resume thread %s: %v", th.ID, err)
		return false
	}
	go started.run()
	return true
}

// lastRequest is the text of the conversation's last request.
func lastRequest(ctx context.Context, msgs []model.Message) string {
	for i := len(msgs) - 1; i >= 0; i-- {
		if msgs[i].Role == "user" {
			if text := strings.TrimSpace(msgs[i].Content); text != "" {
				return text
			}
			return i18n.T(ctx, "첨부한 이미지를 보고 요청을 처리해 주세요.", "Please review the attached image and handle the request.")
		}
	}
	return ""
}
