package server

import (
	"context"
	"log"
	"sort"
	"strings"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/memory"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	defaultNextPromptDistillCooldown          = 5 * time.Minute
	defaultNextPromptMinBootstrapTransitions  = 3
	defaultNextPromptMinBootstrapFeedback     = 2
	defaultNextPromptMinFeedbackRefresh       = 4
	defaultNextPromptMinNewTransitionsRefresh = 8

	maxNextPromptFeedbackStoredRunes = 400
	maxNextPromptTransitionUserRunes = 600
	maxNextPromptScanThreads         = 15
	maxNextPromptLiveFeedback        = 4
	maxNextPromptLiveTransitions     = 5
	maxNextPromptDistillTransitions  = 25
	maxNextPromptDistillFeedback     = 20
)

type memberTransition struct {
	AgentReply     string
	MemberFollowUp string
	CreatedAt      string
	SameProject    bool
}

func isNextPromptLearningEligible(memberID string, th model.Thread) bool {
	member := strings.ToLower(strings.TrimSpace(memberID))
	if member == "" {
		return false
	}
	if th.IsHiddenChild() {
		return false
	}
	if strings.HasPrefix(th.ProjectID, "staff-") {
		return false
	}
	if strings.TrimSpace(th.ScheduleID) != "" {
		return false
	}
	if strings.HasPrefix(th.ID, "imp-") || strings.HasPrefix(th.Title, "[Imported]") {
		return false
	}
	return true
}

func (s *Server) nextPromptDistiller() harness.NextPromptProfileDistiller {
	if s.opts.NextPromptDistiller != nil {
		return s.opts.NextPromptDistiller
	}
	if d, ok := s.opts.NextPrompter.(harness.NextPromptProfileDistiller); ok {
		return d
	}
	return nil
}

func redactAndTrimRunes(s string, limit int) string {
	redacted, _ := memory.RedactSecrets(strings.TrimSpace(s))
	runes := []rune(redacted)
	if limit <= 0 || len(runes) <= limit {
		return redacted
	}
	const gap = "\n…\n"
	keep := limit - len([]rune(gap))
	if keep < 2 {
		return string(runes[:limit])
	}
	head := keep / 2
	tail := keep - head
	return string(runes[:head]) + gap + string(runes[len(runes)-tail:])
}

func (s *Server) lastAssistantReplyBefore(threadID, userMsgID string) string {
	msgs := s.store.ListMessages(threadID)
	end := len(msgs)
	if userMsgID != "" {
		for i := len(msgs) - 1; i >= 0; i-- {
			if msgs[i].ID == userMsgID {
				end = i
				break
			}
		}
	}
	for i := end - 1; i >= 0; i-- {
		if msgs[i].Role == "assistant" && strings.TrimSpace(msgs[i].Content) != "" {
			return msgs[i].Content
		}
	}
	return ""
}

// recordNextPromptFeedback captures how the member reacted to the previous suggestion right before a new
// turn clears NextPrompt. It strictly enforces per-member scoping and redacts secrets before persistence.
func (s *Server) recordNextPromptFeedback(memberID string, th model.Thread, userMsgID, suggested, actual string) {
	if !isNextPromptLearningEligible(memberID, th) {
		return
	}
	sugg := strings.TrimSpace(suggested)
	act := strings.TrimSpace(actual)
	if sugg == "" || act == "" || strings.HasPrefix(act, "/") {
		return
	}
	prevReply := s.lastAssistantReplyBefore(th.ID, userMsgID)
	outcome := harness.ClassifyNextPromptOutcome(sugg, act)
	if _, err := s.store.RecordNextPromptFeedback(model.NextPromptFeedback{
		MemberID:  memberID,
		ThreadID:  th.ID,
		ProjectID: th.ProjectID,
		PrevReply: redactAndTrimRunes(prevReply, maxNextPromptFeedbackStoredRunes),
		Suggested: redactAndTrimRunes(sugg, maxNextPromptFeedbackStoredRunes),
		Actual:    redactAndTrimRunes(act, maxNextPromptFeedbackStoredRunes),
		Outcome:   outcome,
	}); err != nil {
		log.Printf("morphcode: record next prompt feedback thread=%s: %v", th.ID, err)
	}
}

func (s *Server) eligibleMemberThreads(memberID string) []model.Thread {
	if strings.TrimSpace(memberID) == "" {
		return nil
	}
	all := s.listMemberThreads(memberID, "")
	out := make([]model.Thread, 0, len(all))
	for _, th := range all {
		if !s.recordOwnedBy(th.MemberID, memberID) {
			continue
		}
		if !isNextPromptLearningEligible(memberID, th) {
			continue
		}
		out = append(out, th)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].UpdatedAt != out[j].UpdatedAt {
			return out[i].UpdatedAt > out[j].UpdatedAt
		}
		return out[i].ID > out[j].ID
	})
	return out
}

func extractThreadTransitions(msgs []model.Message, sameProject bool) []memberTransition {
	var out []memberTransition
	prevAssistant := ""
	for _, m := range msgs {
		content := strings.TrimSpace(m.Content)
		switch m.Role {
		case "assistant":
			if content != "" {
				prevAssistant = content
			}
		case "user":
			if prevAssistant != "" && content != "" && !strings.HasPrefix(content, "/") && len([]rune(content)) <= maxNextPromptTransitionUserRunes {
				out = append(out, memberTransition{
					AgentReply:     redactAndTrimRunes(prevAssistant, maxNextPromptFeedbackStoredRunes),
					MemberFollowUp: redactAndTrimRunes(content, maxNextPromptFeedbackStoredRunes),
					CreatedAt:      m.CreatedAt,
					SameProject:    sameProject,
				})
			}
			prevAssistant = ""
		}
	}
	return out
}

func (s *Server) collectMemberTransitions(memberID, excludeThreadID, preferProjectID string, maxThreads int) []memberTransition {
	threads := s.eligibleMemberThreads(memberID)
	if len(threads) == 0 {
		return nil
	}
	if preferProjectID != "" {
		sort.SliceStable(threads, func(i, j int) bool {
			pi := threads[i].ProjectID == preferProjectID
			pj := threads[j].ProjectID == preferProjectID
			if pi != pj {
				return pi
			}
			return false
		})
	}
	scanned := 0
	var out []memberTransition
	for _, th := range threads {
		if excludeThreadID != "" && th.ID == excludeThreadID {
			continue
		}
		if scanned >= maxThreads {
			break
		}
		scanned++
		msgs := s.store.ListMessages(th.ID)
		if len(msgs) < 3 {
			continue
		}
		out = append(out, extractThreadTransitions(msgs, preferProjectID != "" && th.ProjectID == preferProjectID)...)
	}
	return out
}

func timestampAfter(a, b string) bool {
	ta, errA := time.Parse(time.RFC3339Nano, strings.TrimSpace(a))
	tb, errB := time.Parse(time.RFC3339Nano, strings.TrimSpace(b))
	if errA == nil && errB == nil {
		return ta.After(tb)
	}
	return a > b
}

func timestampBefore(a, b string) bool {
	ta, errA := time.Parse(time.RFC3339Nano, strings.TrimSpace(a))
	tb, errB := time.Parse(time.RFC3339Nano, strings.TrimSpace(b))
	if errA == nil && errB == nil {
		return ta.Before(tb)
	}
	return a < b
}

// attachNextPromptPersonalization adds this member's own learned profile, recent suggestion reactions,
// and cross-thread tiki-taka anchors to req. Strictly scoped to memberID.
func (s *Server) attachNextPromptPersonalization(memberID string, th model.Thread, req *harness.NextPromptRequest) {
	if !isNextPromptLearningEligible(memberID, th) {
		return
	}
	if prof, ok := s.store.GetNextPromptProfile(memberID); ok && strings.TrimSpace(prof.Summary) != "" {
		req.MemberProfile = prof.Summary
	}
	if rows := s.store.ListNextPromptFeedback(memberID, maxNextPromptLiveFeedback); len(rows) > 0 {
		samples := make([]harness.NextPromptFeedbackSample, 0, len(rows))
		for _, r := range rows {
			samples = append(samples, harness.NextPromptFeedbackSample{
				PrevReply: r.PrevReply,
				Suggested: r.Suggested,
				Actual:    r.Actual,
				Outcome:   r.Outcome,
			})
		}
		req.RecentFeedback = samples
	}
	transitions := s.collectMemberTransitions(memberID, th.ID, th.ProjectID, maxNextPromptScanThreads)
	if len(transitions) > 0 {
		// Prefer same-project transitions first, then newest overall.
		sort.Slice(transitions, func(i, j int) bool {
			if transitions[i].SameProject != transitions[j].SameProject {
				return transitions[i].SameProject
			}
			return timestampAfter(transitions[i].CreatedAt, transitions[j].CreatedAt)
		})
		if len(transitions) > maxNextPromptLiveTransitions {
			transitions = transitions[:maxNextPromptLiveTransitions]
		}
		examples := make([]harness.NextPromptExample, 0, len(transitions))
		for _, tr := range transitions {
			examples = append(examples, harness.NextPromptExample{
				AgentReply:     tr.AgentReply,
				MemberFollowUp: tr.MemberFollowUp,
			})
		}
		req.RecentTransitions = examples
	}
}

// maybeRefreshNextPromptProfile asynchronously distills or updates this member's tiki-taka profile
// when enough new transitions or feedback reactions have accumulated.
func (s *Server) maybeRefreshNextPromptProfile(memberID string, th model.Thread) {
	distiller := s.nextPromptDistiller()
	if distiller == nil || !isNextPromptLearningEligible(memberID, th) {
		return
	}
	member := strings.ToLower(strings.TrimSpace(memberID))
	if member == "" {
		return
	}

	prof, hasProfile := s.store.GetNextPromptProfile(member)
	now := time.Now().UTC()

	s.nextPromptLearnMu.Lock()
	if s.nextPromptDistilling[member] {
		s.nextPromptLearnMu.Unlock()
		return
	}
	if last, ok := s.nextPromptLastDistillAttempt[member]; ok && s.nextPromptDistillCooldown > 0 && now.Sub(last) < s.nextPromptDistillCooldown {
		s.nextPromptLearnMu.Unlock()
		return
	}
	s.nextPromptDistilling[member] = true
	s.nextPromptLearnMu.Unlock()

	defer func() {
		s.nextPromptLearnMu.Lock()
		delete(s.nextPromptDistilling, member)
		s.nextPromptLearnMu.Unlock()
	}()

	transitions := s.collectMemberTransitions(memberID, "", "", maxNextPromptScanThreads)
	sort.Slice(transitions, func(i, j int) bool {
		return timestampBefore(transitions[i].CreatedAt, transitions[j].CreatedAt)
	})
	feedbackRows := s.store.ListNextPromptFeedback(member, maxNextPromptDistillFeedback)
	newFeedback := s.store.CountNextPromptFeedbackSince(member, prof.UpdatedAt)

	newTransitions := 0
	for _, tr := range transitions {
		if !hasProfile || prof.UpdatedAt == "" || timestampAfter(tr.CreatedAt, prof.UpdatedAt) {
			newTransitions++
		}
	}

	shouldDistill := false
	if !hasProfile {
		shouldDistill = len(transitions) >= s.nextPromptMinBootstrapTransitions || len(feedbackRows) >= defaultNextPromptMinBootstrapFeedback
	} else {
		shouldDistill = newFeedback >= s.nextPromptMinFeedbackRefresh || newTransitions >= s.nextPromptMinNewTransitionsRefresh
	}
	if !shouldDistill {
		return
	}

	s.nextPromptLearnMu.Lock()
	s.nextPromptLastDistillAttempt[member] = now
	s.nextPromptLearnMu.Unlock()

	if len(transitions) > maxNextPromptDistillTransitions {
		transitions = transitions[len(transitions)-maxNextPromptDistillTransitions:]
	}
	examples := make([]harness.NextPromptExample, 0, len(transitions))
	for _, tr := range transitions {
		examples = append(examples, harness.NextPromptExample{
			AgentReply:     tr.AgentReply,
			MemberFollowUp: tr.MemberFollowUp,
		})
	}
	samples := make([]harness.NextPromptFeedbackSample, 0, len(feedbackRows))
	for _, r := range feedbackRows {
		samples = append(samples, harness.NextPromptFeedbackSample{
			PrevReply: r.PrevReply,
			Suggested: r.Suggested,
			Actual:    r.Actual,
			Outcome:   r.Outcome,
		})
	}

	ctx, cancel := context.WithTimeout(s.langContext(memberID), 25*time.Second)
	defer cancel()

	summary, err := distiller.DistillNextPromptProfile(ctx, harness.NextPromptProfileRequest{
		MemberID:        memberID,
		ExistingProfile: prof.Summary,
		Transitions:     examples,
		Feedback:        samples,
	})
	if err != nil {
		log.Printf("morphcode: next prompt profile member=%s: %v", member, err)
		return
	}
	if strings.TrimSpace(summary) == "" {
		return
	}
	if _, err := s.store.SaveNextPromptProfile(model.NextPromptProfile{
		MemberID:      member,
		Summary:       summary,
		SampleCount:   len(examples),
		FeedbackCount: len(samples),
	}); err != nil {
		log.Printf("morphcode: save next prompt profile member=%s: %v", member, err)
	}
}
