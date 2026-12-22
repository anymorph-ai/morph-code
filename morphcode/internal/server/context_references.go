package server

import (
	"errors"
	"net/http"
	"slices"
	"strconv"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// resolvePromptReferences keeps the request's context references the member may use. Thread and project
// references are read back from the store and kept only when the record is the member's, with their title, branch
// and path taken from the store rather than the request. Pull request and model references keep their sanitized
// values.
func (s *Server) resolvePromptReferences(memberID string, refs []model.ContextReference) []model.ContextReference {
	var out []model.ContextReference
	for _, ref := range model.SanitizeReferences(refs) {
		switch ref.Kind {
		case model.RefKindThread:
			th, err := s.store.GetThread(ref.ID)
			if err != nil || !s.recordOwnedBy(th.MemberID, memberID) {
				continue
			}
			out = append(out, model.ContextReference{
				Kind:   model.RefKindThread,
				ID:     th.ID,
				Label:  th.Title,
				Title:  th.Title,
				Branch: th.Branch,
			})
		case model.RefKindProject:
			proj, err := s.store.GetProject(ref.ID)
			if err != nil || !s.recordOwnedBy(proj.MemberID, memberID) {
				continue
			}
			out = append(out, model.ContextReference{
				Kind:          model.RefKindProject,
				ID:            proj.ID,
				Label:         proj.Name,
				Title:         proj.Name,
				WorkspacePath: proj.WorkspacePath,
			})
		case model.RefKindPR, model.RefKindModel:
			out = append(out, ref)
		}
	}
	return out
}

// promptReferences is the request's references the member may use, with the threads its text links to
// (morph://code/thread/<id>, as Copy Thread Link gives) added after them. A link the composer did not turn into a
// mention still reaches the agent as a thread it can read, and shows on the stored request as a chip.
func (s *Server) promptReferences(memberID, prompt string, refs []model.ContextReference) []model.ContextReference {
	linked := model.ThreadLinkIDs(prompt)
	if len(linked) == 0 {
		return s.resolvePromptReferences(memberID, refs)
	}
	all := slices.Clone(refs)
	for _, id := range linked {
		all = append(all, model.ContextReference{Kind: model.RefKindThread, ID: id})
	}
	return s.resolvePromptReferences(memberID, all)
}

// formatPromptWithReferences puts a short block naming the referenced context before prompt, so the agent knows
// what the member's @ and # mentions point at. Without references it returns prompt unchanged.
func formatPromptWithReferences(prompt string, refs []model.ContextReference) string {
	if len(refs) == 0 {
		return prompt
	}
	var b strings.Builder
	b.WriteString("[Referenced context]\n")
	for _, ref := range refs {
		switch ref.Kind {
		case model.RefKindThread:
			title := firstNonEmpty(oneLine(ref.Title), oneLine(ref.Label), ref.ID)
			details := []string{"id: " + ref.ID}
			if ref.Branch != "" {
				details = append(details, "branch: "+oneLine(ref.Branch))
			}
			b.WriteString(`- Thread: "` + title + `" (` + strings.Join(details, ", ") +
				`; read its messages and live progress with the ` + agent.ReadThreadToolName + ` tool, thread_id="` + ref.ID + `")` + "\n")
		case model.RefKindPR:
			number := ref.ID
			if ref.Number > 0 {
				number = strconv.Itoa(ref.Number)
			}
			b.WriteString("- Pull Request #" + oneLine(number))
			if title := firstNonEmpty(oneLine(ref.Title), oneLine(ref.Label)); title != "" {
				b.WriteString(`: "` + title + `"`)
			}
			var details []string
			if ref.URL != "" {
				details = append(details, oneLine(ref.URL))
			}
			if ref.Branch != "" {
				details = append(details, "branch: "+oneLine(ref.Branch))
			}
			if len(details) > 0 {
				b.WriteString(" (" + strings.Join(details, ", ") + ")")
			}
			b.WriteString("\n")
		case model.RefKindProject:
			label := firstNonEmpty(oneLine(ref.Label), oneLine(ref.Title), ref.ID)
			b.WriteString(`- Project: "` + label + `"`)
			if ref.WorkspacePath != "" {
				b.WriteString(" (path: " + oneLine(ref.WorkspacePath) + ")")
			}
			b.WriteString("\n")
		case model.RefKindModel:
			b.WriteString("- Referenced model: " + firstNonEmpty(oneLine(ref.ModelID), oneLine(ref.ID)) + "\n")
		}
	}
	b.WriteString("\n")
	b.WriteString(prompt)
	return b.String()
}

// oneLine keeps a reference value on one line of the context block.
func oneLine(s string) string {
	return strings.Join(strings.Fields(s), " ")
}

// handleGitPRList lists the project's pull requests for the composer's #PR picker, with the thread's own pull
// requests first: GET /v1/code/projects/{id}/git/prs?q=&threadId=&limit=.
func (s *Server) handleGitPRList(w http.ResponseWriter, r *http.Request) {
	target, ok := s.resolveGitTarget(w, r, "")
	if !ok {
		return
	}
	if isMorphRelayOrigin(r.Context(), target.workDir) {
		writeJSON(w, http.StatusOK, map[string]any{
			"available": false,
			"relay":     true,
			"reason":    "origin_is_morph_git_relay",
			"prs":       []model.GitPRSummary{},
		})
		return
	}
	q := strings.TrimSpace(r.URL.Query().Get("q"))
	limit, _ := strconv.Atoi(strings.TrimSpace(r.URL.Query().Get("limit")))
	prs, available, err := gitops.ListPullRequests(r.Context(), target.workDir, q, limit)
	if err != nil {
		if errors.Is(err, gitops.ErrGHUnavailable) {
			writeJSON(w, http.StatusOK, map[string]any{"available": false, "reason": "gh_unavailable", "prs": []model.GitPRSummary{}})
			return
		}
		writeJSON(w, http.StatusBadGateway, map[string]any{"error": err.Error(), "available": available})
		return
	}
	if prs == nil {
		prs = []model.GitPRSummary{}
	}
	if target.thread != nil {
		linked := threadLinkedPR(*target.thread)
		slices.SortStableFunc(prs, func(a, b model.GitPRSummary) int {
			la, lb := linked(a), linked(b)
			switch {
			case la && !lb:
				return -1
			case lb && !la:
				return 1
			}
			return 0
		})
	}
	writeJSON(w, http.StatusOK, map[string]any{"available": available, "prs": prs})
}

// threadLinkedPR reports, for a pull request, whether it is one of the thread's linked pull requests or the pull
// request of the thread's branch.
func threadLinkedPR(th model.Thread) func(model.GitPRSummary) bool {
	numbers := map[int]bool{}
	for _, pr := range th.LinkedPRs {
		if pr.Number > 0 {
			numbers[pr.Number] = true
		}
	}
	if th.PRGuide != nil && th.PRGuide.PRNumber > 0 {
		numbers[th.PRGuide.PRNumber] = true
	}
	branch := strings.TrimSpace(th.Branch)
	return func(pr model.GitPRSummary) bool {
		return numbers[pr.Number] || (branch != "" && pr.HeadRefName == branch)
	}
}
