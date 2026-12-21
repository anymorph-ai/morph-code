package server

import (
	"context"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// How much of a thread read_thread hands the agent, in characters: one message of a page, a whole page, and one
// message read in full by its id. A page also lists at most threadReadSteps steps and threadReadFiles changed
// files per reply, and the running turn's last threadReadProgressSteps steps.
const (
	threadReadMessageChars  = 3000
	threadReadPageChars     = 40000
	threadReadFullChars     = 60000
	threadReadSteps         = 40
	threadReadFiles         = 15
	threadReadProgressSteps = 8
	threadReadProgressChars = 3000
)

// turnThreadOps reads the member's threads for one turn's read_thread and list_threads tools. Every read goes
// through recordOwnedBy, so a turn reaches the threads its member owns and no one else's.
type turnThreadOps struct {
	s        *Server
	memberID string
	// threadID is the thread the turn runs in, which a list marks and a read does not report as in progress.
	threadID string
}

func (s *Server) newTurnThreadOps(memberID, threadID string) agent.ThreadOps {
	return turnThreadOps{s: s, memberID: memberID, threadID: threadID}
}

// Read returns a thread's details and a page of its messages, oldest first, or one message in full. A thread that
// is not the member's own fails exactly as a missing one does.
func (o turnThreadOps) Read(_ context.Context, in agent.ThreadReadInput) (string, error) {
	th, err := o.s.store.GetThread(in.ThreadID)
	if err != nil || !o.s.recordOwnedBy(th.MemberID, o.memberID) {
		return "", fmt.Errorf("no thread %q among your threads; call %s to find it", in.ThreadID, agent.ListThreadsToolName)
	}
	if o.threadID != "" && th.ID == o.threadID && in.Query == "" && in.Before == "" && in.MessageID == "" {
		return fmt.Sprintf(
			"Thread %q (%s) is already the current thread in your active context; skipping full transcript dump. "+
				"Pass `query`, `before`, or `message_id` only if you need to search earlier compacted history, or call %s to find other threads.",
			threadDisplayTitle(th), th.ID, agent.ListThreadsToolName,
		), nil
	}
	msgs := o.s.store.ListMessages(th.ID)

	var b strings.Builder
	o.writeThreadDetails(&b, th)

	if in.MessageID != "" {
		at := slices.IndexFunc(msgs, func(m model.Message) bool { return m.ID == in.MessageID })
		if at < 0 {
			return "", fmt.Errorf("no message %q in thread %s", in.MessageID, th.ID)
		}
		fmt.Fprintf(&b, "\nMessage %d of %d:\n\n", at+1, len(msgs))
		b.WriteString(threadMessageText(msgs[at], threadReadFullChars, true))
		return strings.TrimRight(b.String(), "\n"), nil
	}

	window := msgs
	if in.Before != "" {
		end := slices.IndexFunc(msgs, func(m model.Message) bool { return m.ID == in.Before })
		if end < 0 {
			return "", fmt.Errorf("no message %q in thread %s", in.Before, th.ID)
		}
		window = msgs[:end]
	}
	matching := window
	if in.Query != "" {
		needle := strings.ToLower(in.Query)
		matching = slices.DeleteFunc(slices.Clone(window), func(m model.Message) bool {
			return !strings.Contains(strings.ToLower(threadMessageSearchText(m)), needle)
		})
	}
	page := matching
	if limit := max(in.Limit, 1); len(page) > limit {
		page = page[len(page)-limit:]
	}
	// The newest messages matter most: fill the page from its end and stop when it is full.
	var rendered []string
	used := 0
	for i := len(page) - 1; i >= 0; i-- {
		text := threadMessageText(page[i], threadReadMessageChars, in.IncludeSteps)
		size := utf8.RuneCountInString(text)
		if len(rendered) > 0 && used+size > threadReadPageChars {
			break
		}
		rendered = append(rendered, text)
		used += size
	}
	slices.Reverse(rendered)
	page = page[len(page)-len(rendered):]

	b.WriteString("\n")
	switch {
	case len(msgs) == 0:
		b.WriteString("Messages: none yet.\n")
	case len(page) == 0 && in.Query != "":
		fmt.Fprintf(&b, "No message matches %q (%d in the thread).\n", in.Query, len(msgs))
	case len(page) == 0:
		fmt.Fprintf(&b, "Messages: none before %s (%d in the thread).\n", in.Before, len(msgs))
	case in.Query != "":
		fmt.Fprintf(&b, "Messages: %d of %d matching %q (%d in the thread), oldest first.\n", len(page), len(matching), in.Query, len(msgs))
	default:
		fmt.Fprintf(&b, "Messages: %d of %d, oldest first.\n", len(page), len(msgs))
	}
	if len(page) > 0 && len(page) < len(matching) {
		fmt.Fprintf(&b, "Older ones: call %s again with before=%q.\n", agent.ReadThreadToolName, page[0].ID)
	}
	for _, text := range rendered {
		b.WriteString("\n" + text)
	}
	// The running turn is not a stored message yet. It belongs with the latest messages, not with an older page,
	// and the turn asking does not need its own progress read back to it.
	if in.Before == "" && th.ID != o.threadID {
		if progress := o.s.threadTurnProgress(th); progress != "" {
			b.WriteString("\n" + progress)
		}
	}
	return strings.TrimRight(b.String(), "\n"), nil
}

// writeThreadDetails writes what a thread is: its title, link, project, status, model, branch and the pull
// requests and issues linked to it.
func (o turnThreadOps) writeThreadDetails(b *strings.Builder, th model.Thread) {
	fmt.Fprintf(b, "Thread %q (%s)\n", threadDisplayTitle(th), th.ID)
	fmt.Fprintf(b, "Link: %s\n", model.ThreadLink(th.ID))
	if proj, err := o.s.store.GetProject(th.ProjectID); err == nil {
		line := fmt.Sprintf("Project: %s (%s)", firstNonEmpty(oneLine(proj.Name), proj.ID), proj.ID)
		if proj.WorkspacePath != "" {
			line += ", " + oneLine(proj.WorkspacePath)
		}
		b.WriteString(line + "\n")
	}
	status := threadStatusLabel(th)
	if th.ID == o.threadID {
		status += " (this is the thread you are running in)"
	}
	b.WriteString("Status: " + status + "\n")
	if th.IsSide() && th.ParentThreadID != "" {
		b.WriteString("Side chat of: " + th.ParentThreadID + "\n")
	} else if th.ParentThreadID != "" {
		b.WriteString("Parent thread: " + th.ParentThreadID + "\n")
	}
	if th.Model != "" {
		b.WriteString("Model: " + th.Model + "\n")
	}
	if th.Branch != "" {
		branch := oneLine(th.Branch)
		if th.BaseBranch != "" {
			branch += " (base " + oneLine(th.BaseBranch) + ")"
		}
		b.WriteString("Branch: " + branch + "\n")
	}
	if th.WorktreePath != "" {
		b.WriteString("Worktree: " + oneLine(th.WorktreePath) + "\n")
	}
	if len(th.LinkedPRs) > 0 {
		b.WriteString("Pull requests:\n")
		for _, pr := range th.LinkedPRs {
			b.WriteString("- " + threadPRLine(pr) + "\n")
		}
	}
	if len(th.LinkedIssues) > 0 {
		b.WriteString("Issues:\n")
		for _, issue := range th.LinkedIssues {
			b.WriteString("- " + threadIssueLine(issue) + "\n")
		}
	}
	fmt.Fprintf(b, "Created: %s\nUpdated: %s\n", th.CreatedAt, th.UpdatedAt)
}

func threadDisplayTitle(th model.Thread) string {
	return firstNonEmpty(oneLine(th.Title), "Untitled")
}

// threadStatusLabel is a thread's status in words: idle, running, awaiting_approval or error, and whether the
// member archived it.
func threadStatusLabel(th model.Thread) string {
	status := firstNonEmpty(string(th.Status), string(model.ThreadIdle))
	if th.ArchivedAt != "" {
		status += ", archived"
	}
	return status
}

func threadPRLine(pr model.ThreadLinkedPR) string {
	line := "#" + strconv.Itoa(pr.Number)
	if title := oneLine(pr.Title); title != "" {
		line += fmt.Sprintf(" %q", title)
	}
	var details []string
	for _, detail := range []string{pr.Repo, pr.State} {
		if detail != "" {
			details = append(details, oneLine(detail))
		}
	}
	if pr.ChecksState != "" {
		details = append(details, "checks "+oneLine(pr.ChecksState))
	}
	if pr.ReviewDecision != "" {
		details = append(details, "review "+strings.ToLower(oneLine(pr.ReviewDecision)))
	}
	if len(details) > 0 {
		line += " (" + strings.Join(details, ", ") + ")"
	}
	if pr.URL != "" {
		line += " " + oneLine(pr.URL)
	}
	return line
}

func threadIssueLine(issue model.ThreadLinkedIssue) string {
	line := oneLine(issue.Key)
	if title := oneLine(issue.Title); title != "" {
		line += fmt.Sprintf(" %q", title)
	}
	if issue.State != "" {
		line += " (" + oneLine(issue.State) + ")"
	}
	if issue.URL != "" {
		line += " " + oneLine(issue.URL)
	}
	return line
}

// threadMessageBody is what a message says: its text, or for a reply stored without one, the text of its steps.
func threadMessageBody(m model.Message) string {
	if text := strings.TrimSpace(m.Content); text != "" {
		return text
	}
	var parts []string
	for _, blk := range m.Blocks {
		if text := strings.TrimSpace(blk.Content); blk.Kind == model.BlockText && text != "" {
			parts = append(parts, text)
		}
	}
	return strings.Join(parts, "\n\n")
}

// threadMessageSearchText is the text read_thread's query looks in: what the message says, and what the member
// sent into the turn while it ran.
func threadMessageSearchText(m model.Message) string {
	text := threadMessageBody(m)
	for _, blk := range m.Blocks {
		if blk.Kind == model.BlockUserInput {
			text += "\n" + blk.Content
		}
	}
	return text
}

// threadMessageText writes one message for the agent: a heading with its id, who said it and when, then its text
// cut to limit characters, the passages and references a request carried, and a reply's changed files. Steps are
// listed when asked for. Thinking is never included.
func threadMessageText(m model.Message, limit int, steps bool) string {
	var b strings.Builder
	if isCompactionMessage(m) {
		fmt.Fprintf(&b, "[%s] Context compacted · %s\n", m.ID, m.CreatedAt)
		return b.String()
	}
	who := map[string]string{"user": "User", "assistant": "Assistant", "system": "System"}[m.Role]
	if who == "" {
		who = firstNonEmpty(m.Role, "Message")
	}
	if m.Role == "assistant" && m.Model != "" {
		who += " · " + m.Model
	}
	fmt.Fprintf(&b, "[%s] %s · %s\n", m.ID, who, m.CreatedAt)

	for _, blk := range m.Blocks {
		if text := strings.TrimSpace(blk.Content); blk.Kind == model.BlockQuote && text != "" {
			b.WriteString("> " + strings.ReplaceAll(clipRunes(text, 600), "\n", "\n> ") + "\n")
		}
	}
	body := threadMessageBody(m)
	if runes := []rune(body); len(runes) > limit {
		body = strings.TrimSpace(string(runes[:limit])) + fmt.Sprintf(
			"\n… [%d more characters; call %s with message_id=%q for the full text]",
			len(runes)-limit, agent.ReadThreadToolName, m.ID)
	}
	if body != "" {
		b.WriteString(body + "\n")
	}
	for _, blk := range m.Blocks {
		if text := strings.TrimSpace(blk.Content); blk.Kind == model.BlockUserInput && text != "" {
			b.WriteString("User, during the turn: " + clipRunes(text, 1000) + "\n")
		}
	}
	if len(m.References) > 0 {
		names := make([]string, 0, len(m.References))
		for _, ref := range m.References {
			names = append(names, threadReferenceName(ref))
		}
		b.WriteString("References: " + strings.Join(names, "; ") + "\n")
	}
	if images := countBlocks(m.Blocks, model.BlockImage); images > 0 {
		fmt.Fprintf(&b, "Attachments: %d\n", images)
	}
	if steps {
		var lines []string
		for _, blk := range m.Blocks {
			switch blk.Kind {
			case model.BlockText, model.BlockThinking, model.BlockUserInput, model.BlockQuote, model.BlockImage:
			default:
				if line := sideStepLine(blk); line != "" {
					lines = append(lines, line)
				}
			}
		}
		if len(lines) > 0 {
			b.WriteString("Steps:\n")
			for _, line := range lines[:min(len(lines), threadReadSteps)] {
				b.WriteString("- " + line + "\n")
			}
			if more := len(lines) - threadReadSteps; more > 0 {
				fmt.Fprintf(&b, "- … %d more steps\n", more)
			}
		}
	}
	if len(m.FileChanges) > 0 {
		b.WriteString("Changed files:\n")
		for _, f := range m.FileChanges[:min(len(m.FileChanges), threadReadFiles)] {
			fmt.Fprintf(&b, "- %s %s (+%d/-%d)\n", f.Status, f.Path, f.Additions, f.Deletions)
		}
		if more := len(m.FileChanges) - threadReadFiles; more > 0 {
			fmt.Fprintf(&b, "- … %d more files\n", more)
		}
	}
	return b.String()
}

func countBlocks(blocks []model.TurnBlock, kind model.TurnBlockKind) int {
	n := 0
	for _, blk := range blocks {
		if blk.Kind == kind {
			n++
		}
	}
	return n
}

// threadReferenceName names a reference a request carried: `#42 "title"` for a pull request, the kind and name
// for the rest, with a thread's id so the agent can read it too.
func threadReferenceName(ref model.ContextReference) string {
	name := firstNonEmpty(oneLine(ref.Title), oneLine(ref.Label), oneLine(ref.ModelID), ref.ID)
	switch ref.Kind {
	case model.RefKindPR:
		number := ref.ID
		if ref.Number > 0 {
			number = strconv.Itoa(ref.Number)
		}
		if title := firstNonEmpty(oneLine(ref.Title), oneLine(ref.Label)); title != "" {
			return fmt.Sprintf("#%s %q", number, title)
		}
		return "#" + number
	case model.RefKindThread:
		return fmt.Sprintf("thread %q (%s)", name, ref.ID)
	default:
		return fmt.Sprintf("%s %q", ref.Kind, name)
	}
}

// threadTurnProgress describes a thread's running turn, which no stored message holds yet: how long it has run,
// its latest steps and what it is saying. It is empty for a thread with no turn running.
func (s *Server) threadTurnProgress(th model.Thread) string {
	lt := s.turnFor(th.ID)
	if lt == nil {
		return ""
	}
	lt.mu.Lock()
	blocks := lt.timeline.Snapshot()
	startedAt := lt.startedAt
	lt.mu.Unlock()

	var b strings.Builder
	fmt.Fprintf(&b, "In progress: a turn has been running for %s", time.Since(startedAt).Round(time.Second))
	if th.Status == model.ThreadAwaitingApproval {
		b.WriteString(" and is waiting for the member's approval")
	}
	b.WriteString(". Its request is the last user message above.\n")
	var steps []string
	latest := ""
	for _, blk := range blocks {
		switch blk.Kind {
		case model.BlockText:
			if text := strings.TrimSpace(blk.Content); text != "" {
				latest = text
			}
		case model.BlockThinking, model.BlockUserInput, model.BlockQuote, model.BlockImage:
		default:
			if line := sideStepLine(blk); line != "" {
				steps = append(steps, line)
			}
		}
	}
	if len(steps) > threadReadProgressSteps {
		fmt.Fprintf(&b, "Steps so far: %d. Latest:\n", len(steps))
		steps = steps[len(steps)-threadReadProgressSteps:]
	} else if len(steps) > 0 {
		b.WriteString("Steps so far:\n")
	}
	for _, step := range steps {
		b.WriteString("- " + step + "\n")
	}
	if latest != "" {
		b.WriteString("Latest reply so far: " + clipRunes(latest, threadReadProgressChars) + "\n")
	}
	return b.String()
}

// List returns the member's threads that match, most recently active first. Side chats stay out, and archived
// threads too unless asked for.
func (o turnThreadOps) List(_ context.Context, in agent.ThreadListInput) (string, error) {
	projectNames := map[string]string{}
	projectName := func(id string) string {
		name, ok := projectNames[id]
		if !ok {
			if proj, err := o.s.store.GetProject(id); err == nil {
				name = oneLine(proj.Name)
			}
			projectNames[id] = name
		}
		return name
	}
	words := strings.Fields(strings.ToLower(in.Query))
	var matched []model.Thread
	omittedCurrent := false
	for _, th := range o.s.listMemberThreads(o.memberID, in.ProjectID) {
		if th.IsHiddenChild() || (th.ArchivedAt != "" && !in.IncludeArchived) {
			continue
		}
		if in.Status != "" && firstNonEmpty(string(th.Status), string(model.ThreadIdle)) != in.Status {
			continue
		}
		if len(words) > 0 {
			hay := []string{th.Title, th.ID, th.Branch, projectName(th.ProjectID)}
			for _, issue := range th.LinkedIssues {
				hay = append(hay, issue.Key, issue.Title)
			}
			for _, pr := range th.LinkedPRs {
				hay = append(hay, "#"+strconv.Itoa(pr.Number), pr.Title)
			}
			text := strings.ToLower(strings.Join(hay, "\n"))
			if slices.ContainsFunc(words, func(word string) bool { return !strings.Contains(text, word) }) {
				continue
			}
		} else if o.threadID != "" && th.ID == o.threadID {
			omittedCurrent = true
			continue
		}
		matched = append(matched, th)
	}
	if len(matched) == 0 {
		if omittedCurrent {
			return fmt.Sprintf("No other threads match these filters.\nCurrent thread: %s (this thread is already in context; omitted from list)", o.threadID), nil
		}
		if in.Query != "" {
			return fmt.Sprintf("No thread matches %q.", in.Query), nil
		}
		return "No thread matches these filters.", nil
	}
	shown := matched[:min(len(matched), max(in.Limit, 1))]
	total := len(matched)
	if omittedCurrent {
		total++
	}
	var b strings.Builder
	fmt.Fprintf(&b, "Threads: %d of %d, most recently active first. Read one with %s (thread_id).\n", len(shown), total, agent.ReadThreadToolName)
	if omittedCurrent {
		fmt.Fprintf(&b, "Current thread: %s (this thread is already in context; omitted from list)\n", o.threadID)
	}
	for _, th := range shown {
		parts := []string{th.ID, fmt.Sprintf("%q", threadDisplayTitle(th))}
		if name := projectName(th.ProjectID); name != "" {
			parts = append(parts, "project "+name)
		}
		parts = append(parts, threadStatusLabel(th))
		if th.Branch != "" {
			parts = append(parts, "branch "+oneLine(th.Branch))
		}
		for _, issue := range th.LinkedIssues {
			parts = append(parts, oneLine(issue.Key))
		}
		for _, pr := range th.LinkedPRs {
			parts = append(parts, "PR #"+strconv.Itoa(pr.Number))
		}
		parts = append(parts, "updated "+th.UpdatedAt)
		if th.ID == o.threadID {
			parts = append(parts, "this thread")
		}
		b.WriteString("- " + strings.Join(parts, " · ") + "\n")
	}
	return strings.TrimRight(b.String(), "\n"), nil
}
