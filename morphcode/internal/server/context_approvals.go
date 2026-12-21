package server

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"maps"
	"mime"
	"net/http"
	"path/filepath"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

// compactSummaryPrefix opens legacy fallback compaction notes stored before CompactionMeta existed.
// A new agent session reads the conversation from the latest compaction summary on, so the compacted part
// is not replayed.
const (
	compactSummaryPrefix   = "[대화 요약]"
	compactSummaryPrefixEN = "[Conversation Summary]"
)

// compactMarkerContent is the concise display label stored on every compaction system message.
// Detailed fallback handoff summaries live inside Message.Compaction.Summary and are never rendered as chat prose.
const (
	compactMarkerContent   = "컨텍스트 압축됨"
	compactMarkerContentEN = "Context compacted"
)

// legacyNativeCompactContent is the display text older daemons stored for native compaction.
const (
	legacyNativeCompactContent   = "대화 컨텍스트를 압축했습니다."
	legacyNativeCompactContentEN = "Conversation context has been compacted."
)

// Limits of a fallback compaction summary.
const (
	compactRequestLimit  = 12
	compactDecisionLimit = 8
	compactLineChars     = 300
	compactQuoteChars    = 160
	compactFileLimit     = 40
)

// daemonCapabilities are the features this daemon serves, for the apps to turn on matching UI.
func daemonCapabilities() []string {
	caps := []string{
		"session_resume",
		"native_fork",
		"fork_worktree",
		"approval_rules",
		"approval_feedback",
		"approval_previews",
		"compact",
		"token_usage",
		"thread_pinning",
		"attachments",
		"steer",
		"mid_turn_model_switch",
		"claude_interactive_approvals",
		"codex_elicitation",
		"plan_approval",
		"pr_details",
		"ci_logs",
		"commit_log",
		"code_review",
		"cli_sessions",
		"hooks",
		"shared_hooks",
		"auto_compact",
		"native_claude_compact",
		"native_agy_compact",
		"morph_harness",
		"custom_providers",
		"provider_harness_switch",
		"orchestrator_model",
		"pi_harness",
		"loop",
		"cost_breakdown",
		"cloud_env_sync",
		"quotes",
		"references",
		"voice_input",
		"side_chat",
		"workflows",
	}
	return caps
}

// --- Provider sessions and token usage ---

// persistProviderSession keeps a provider session an adapter created for the thread, so the thread continues it
// after a daemon restart. The map is replaced, never changed in place, since threads read earlier share it.
func (s *Server) persistProviderSession(threadID string, provider model.Provider, sessionID, accountID string) {
	if threadID == "" || provider == "" || strings.TrimSpace(sessionID) == "" {
		return
	}
	_, _ = s.store.MarkThread(threadID, func(t *model.Thread) {
		sessions := maps.Clone(t.ProviderSessions)
		if sessions == nil {
			sessions = map[string]string{}
		}
		sessions[string(provider)] = sessionID
		t.ProviderSessions = sessions
		t.ProviderSessionAccountID = accountID
	})
}

// resetThreadSessions makes every adapter forget the thread's provider session and drops the stored ones, so the
// thread's next turn starts a new session from the conversation the server passes.
func (s *Server) resetThreadSessions(threadID string) {
	s.orch.ResetThread(threadID)
	_, _ = s.store.MarkThread(threadID, func(t *model.Thread) {
		t.ProviderSessions = nil
		t.ProviderSessionAccountID = ""
	})
}

const quietUsagePersistInterval = 30 * time.Second

// persistUsage updates the thread's live token usage in memory without waking workspace event
// streams or bumping ETags on every LLM step (live usage already broadcasts via SSE token_usage
// and is persisted atomically at turn completion). During long-running turns (>30s), it flushes
// quietly to SQLite at most once every 30s for crash durability.
func (s *Server) persistUsage(threadID string, usage *model.TokenUsage) {
	if usage == nil {
		return
	}
	cp := *usage
	if usage.Breakdown != nil {
		b := *usage.Breakdown
		cp.Breakdown = &b
	}
	persist := false
	if lt := s.turnFor(threadID); lt != nil {
		now := time.Now()
		lt.mu.Lock()
		if lt.lastUsagePersist.IsZero() {
			lt.lastUsagePersist = lt.startedAt
		}
		if now.Sub(lt.lastUsagePersist) >= quietUsagePersistInterval {
			lt.lastUsagePersist = now
			persist = true
		}
		lt.mu.Unlock()
	}
	_, _ = s.store.MarkThreadQuiet(threadID, persist, func(t *model.Thread) { t.Usage = &cp })
}

// observeTurnEvent keeps what a turn's stream reports about the thread itself, such as its token usage.
func (s *Server) observeTurnEvent(threadID string, ev model.StreamEvent) {
	if ev.Type == "token_usage" && ev.Usage != nil {
		s.persistUsage(threadID, ev.Usage)
	}
}

// --- Attachments ---

var imageExtensions = map[string]bool{".png": true, ".jpg": true, ".jpeg": true, ".gif": true, ".webp": true, ".heic": true}

func isImageAttachment(att model.ImageInput) bool {
	if strings.HasPrefix(strings.ToLower(att.MimeType), "image/") {
		return true
	}
	name := att.Path
	if name == "" {
		name = att.Name
	}
	return imageExtensions[strings.ToLower(filepath.Ext(name))]
}

// resolveAttachment fills an uploaded file's path, name and type from its artifact.
func (s *Server) resolveAttachment(att model.ImageInput) model.ImageInput {
	if att.ID != "" && (att.Path == "" || att.Name == "" || att.MimeType == "") {
		if art, err := s.store.GetArtifact(att.ID); err == nil {
			if att.Path == "" {
				att.Path = art.FilePath
			}
			if att.Name == "" {
				att.Name = art.Name
			}
			if att.MimeType == "" {
				att.MimeType = art.MimeType
			}
		}
	}
	if att.Name == "" && att.Path != "" {
		att.Name = filepath.Base(att.Path)
	}
	if att.MimeType == "" && att.Path != "" {
		att.MimeType = mime.TypeByExtension(strings.ToLower(filepath.Ext(att.Path)))
	}
	return att
}

// attachmentInputs splits a request's file attachments: images go to the agent as images, other files (PDF, CSV,
// JSON, code) are named with their paths in front of the request so every CLI can read them. It also returns
// the cards the request shows them with.
func (s *Server) attachmentInputs(atts []model.ImageInput) ([]model.ImageInput, string, []model.TurnBlock) {
	return s.attachmentInputsCtx(context.Background(), atts)
}

func (s *Server) attachmentInputsCtx(ctx context.Context, atts []model.ImageInput) ([]model.ImageInput, string, []model.TurnBlock) {
	var images []model.ImageInput
	var lines []string
	var blocks []model.TurnBlock
	for idx, raw := range atts {
		att := s.resolveAttachment(raw)
		urlStr := att.URL
		if urlStr == "" && att.ID != "" {
			urlStr = "/v1/code/artifacts/" + att.ID + "/content"
		}
		block := model.TurnBlock{
			ID:         fmt.Sprintf("blk-uatt-%d", idx),
			Kind:       model.BlockArtifact,
			Title:      att.Name,
			ArtifactID: att.ID,
			MimeType:   att.MimeType,
			FilePath:   att.Path,
			Status:     "ok",
		}
		if isImageAttachment(att) {
			images = append(images, att)
			block.ArtifactKind = "image"
			block.ImageURL = urlStr
		} else {
			block.ArtifactKind = "file"
			location := att.Path
			if location == "" {
				location = urlStr
			}
			if location != "" {
				label := att.Name
				if att.MimeType != "" {
					label += " (" + att.MimeType + ")"
				}
				lines = append(lines, "- "+label+": "+location)
			}
		}
		blocks = append(blocks, block)
	}
	note := ""
	if len(lines) > 0 {
		note = i18n.T(ctx, "[첨부 파일]\n", "[Attached Files]\n") + strings.Join(lines, "\n")
	}
	return images, note, blocks
}

// imageBlocks is how a request's pasted images show in the conversation.
func imageBlocks(images []model.ImageInput) []model.TurnBlock {
	var blocks []model.TurnBlock
	for idx, img := range images {
		urlStr := img.URL
		if urlStr == "" && img.ID != "" {
			urlStr = "/v1/code/artifacts/" + img.ID + "/content"
		}
		blocks = append(blocks, model.TurnBlock{
			ID:           fmt.Sprintf("blk-uimg-%d", idx),
			Kind:         model.BlockArtifact,
			Title:        img.Name,
			ArtifactID:   img.ID,
			ArtifactKind: "image",
			MimeType:     img.MimeType,
			FilePath:     img.Path,
			ImageURL:     urlStr,
			Status:       "ok",
		})
	}
	return blocks
}

// expandInput is input sent into a running turn with its quotes, references and attachments: the passages it
// quoted, the context it referenced and the request text with the files named, and every image.
func (s *Server) expandInput(in model.PromptInput) (string, []model.ImageInput) {
	return s.expandInputCtx(context.Background(), in)
}

func (s *Server) expandInputCtx(ctx context.Context, in model.PromptInput) (string, []model.ImageInput) {
	return s.expandInputForTurnCtx(ctx, "", "", in)
}

func (s *Server) expandInputForTurnCtx(ctx context.Context, memberID, workspace string, in model.PromptInput) (string, []model.ImageInput) {
	images, note, _ := s.attachmentInputsCtx(ctx, in.Attachments)
	raw := strings.TrimSpace(in.Prompt)
	if memberID != "" || workspace != "" {
		raw = s.expandPromptSlashCommand(memberID, workspace, raw).ExpandedPrompt
	}
	prompt := quotedPromptCtx(ctx, in.Quotes, raw)
	prompt = voiceInputPromptCtx(ctx, in.InputSource, prompt)
	prompt = formatPromptWithReferences(prompt, in.References)
	if note != "" {
		prompt = strings.TrimSpace(prompt + "\n\n" + note)
	}
	return prompt, slices.Concat(in.Images, images)
}

// voiceInputPromptCtx prepends a concise speech-to-text interpretation note for the agent when the member
// composed the request with live microphone dictation, leaving the stored chat message untouched.
func voiceInputPromptCtx(ctx context.Context, inputSource string, prompt string) string {
	if model.SanitizeInputSource(inputSource) != model.InputSourceVoice {
		return prompt
	}
	trimmed := strings.TrimSpace(prompt)
	if trimmed == "" {
		return prompt
	}
	header := i18n.T(ctx,
		"[음성 입력] 이 메시지는 실시간 음성 인식으로 작성되었습니다. 발음이 비슷한 오인식, 고유명사·기술 용어·코드 식별자 오타, 구어체 표현은 대화와 프로젝트 맥락에 맞게 자연스럽게 추론해 이해하세요.",
		"[Voice input] This message was composed via live speech-to-text. Infer the intended meaning from context for phonetic misrecognitions, technical terms, code identifiers, or spoken phrasing.",
	)
	return header + "\n\n" + trimmed
}

// --- Quotes ---

// quoteBlocks is how a request's quoted passages show in the conversation: a quote card each, apart from the
// request's text.
func quoteBlocks(quotes []model.QuoteInput) []model.TurnBlock {
	var blocks []model.TurnBlock
	for idx, q := range quotes {
		blocks = append(blocks, model.TurnBlock{
			ID:                fmt.Sprintf("blk-uquote-%d", idx),
			Kind:              model.BlockQuote,
			Content:           q.Text,
			SourceMessageID:   q.SourceMessageID,
			SourceKind:        q.SourceKind,
			SourceBlockID:     q.SourceBlockID,
			SourceSegmentID:   q.SourceSegmentID,
			SourceUTF16Start:  q.SourceUTF16Start,
			SourceUTF16Length: q.SourceUTF16Length,
			Status:            "ok",
		})
	}
	return blocks
}

// quotesFromBlocks reads a request's quoted passages back from its quote cards.
func quotesFromBlocks(blocks []model.TurnBlock) []model.QuoteInput {
	var quotes []model.QuoteInput
	for _, b := range blocks {
		if b.Kind == model.BlockQuote {
			quotes = append(quotes, model.QuoteInput{
				Text:              b.Content,
				SourceMessageID:   b.SourceMessageID,
				SourceKind:        b.SourceKind,
				SourceBlockID:     b.SourceBlockID,
				SourceSegmentID:   b.SourceSegmentID,
				SourceUTF16Start:  b.SourceUTF16Start,
				SourceUTF16Length: b.SourceUTF16Length,
			})
		}
	}
	return quotes
}

// quotedPromptCtx is prompt as the agent reads it with the passages the member quoted: each passage numbered and
// quoted line by line, then the request. Without quotes it is prompt unchanged, and a request with no text of its
// own is only the passages.
func quotedPromptCtx(ctx context.Context, quotes []model.QuoteInput, prompt string) string {
	quotes = model.SanitizeQuotes(quotes)
	if len(quotes) == 0 {
		return prompt
	}
	sections := []string{i18n.T(ctx,
		"[인용]\n사용자가 이 대화의 앞부분에서 아래 내용을 인용함:",
		"[Quoted]\nThe member quoted these passages from earlier in this conversation:",
	)}
	for i, q := range quotes {
		sections = append(sections, fmt.Sprintf("[%d]\n%s", i+1, blockquoteLines(q.Text)))
	}
	if request := strings.TrimSpace(prompt); request != "" {
		sections = append(sections, i18n.T(ctx, "[요청]\n", "[Request]\n")+request)
	}
	return strings.Join(sections, "\n\n")
}

// blockquoteLines quotes text line by line: "> " in front of every line, and ">" for a blank one.
func blockquoteLines(text string) string {
	lines := strings.Split(text, "\n")
	for i, line := range lines {
		if strings.TrimSpace(line) == "" {
			lines[i] = ">"
		} else {
			lines[i] = "> " + line
		}
	}
	return strings.Join(lines, "\n")
}

// --- Tool approvals ---

// planApprovalKind is the action kind of an agent's implementation plan waiting for the member's approval.
const planApprovalKind = "plan_approval"

// harnessDenyReason is what the agent reads when the member's permission rules block a tool call.
const (
	harnessDenyReason   = "하네스 권한 규칙(deny)에 의해 차단되었습니다."
	harnessDenyReasonEN = "Blocked by harness permission rule (deny)."
)

// planChoices carries the execution mode and context a member picked on a plan approval from the decision to
// the turn waiting on it, keyed by server and approval.
var planChoices sync.Map

type planChoiceKey struct {
	server     *Server
	approvalID string
}

type planChoice struct {
	targetAccessMode model.AccessMode
	clearContext     bool
}

// requestToolApproval pauses a live CLI tool call on the member. The member's harness permission rules come
// first: a deny rule blocks the call, an allow rule runs it unless the action is sensitive, and an ask rule
// always shows a card. Otherwise Full access (for non-sensitive actions), a thread-wide approval or a saved
// prefix rule allows it at once, and anything else shows an approval card with the command, diff or plan and
// waits for the decision and the member's feedback.
func (s *Server) requestToolApproval(ctx context.Context, req harness.ToolApprovalRequest) (harness.ApprovalOutcome, error) {
	if req.ActionKind == planApprovalKind && s.isSideChat(req.ThreadID) {
		return harness.ApprovalOutcome{Decision: model.ApprovalDenied, Reason: i18n.T(ctx, sideChatPlanDeniedKO, sideChatPlanDeniedEN)}, nil
	}
	preview := harness.NormalizeCommandPreview(req.CommandPreview)
	alwaysAsk := false
	// A plan approval is the member's review of the agent's plan, never a tool call a rule decides.
	if req.ActionKind != planApprovalKind {
		switch s.harnessPermission(req.MemberID, req.ProjectID, approvalToolNames(req), approvalTarget(req, preview)) {
		case "deny":
			return harness.ApprovalOutcome{Decision: model.ApprovalDenied, Reason: i18n.T(ctx, harnessDenyReason, harnessDenyReasonEN)}, nil
		case "allow":
			if !model.SensitiveActionKinds[req.ActionKind] {
				return harness.ApprovalOutcome{Decision: model.ApprovalAllowOnce}, nil
			}
		case "ask":
			alwaysAsk = true
		}
	}
	if !alwaysAsk && model.AllowsThreadWideApproval(req.ActionKind) {
		if th, err := s.store.GetThread(req.ThreadID); err == nil && th.AccessMode == model.AccessFullAccess {
			return harness.ApprovalOutcome{Decision: model.ApprovalAllowOnce, Reason: "full_access"}, nil
		}
	}
	if !alwaysAsk && s.store.HasThreadWideApproval(req.ThreadID, req.ActionKind) {
		return harness.ApprovalOutcome{Decision: model.ApprovalAllowThread}, nil
	}
	if !alwaysAsk && preview != "" && s.store.MatchesApprovalRule(req.MemberID, req.ProjectID, req.ActionKind, preview) {
		return harness.ApprovalOutcome{Decision: model.ApprovalAllowOnce}, nil
	}
	prefix := strings.TrimSpace(req.CommandPrefix)
	if prefix == "" && preview != "" {
		prefix = harness.CommandPrefixOf(preview)
	}
	aprID := fmt.Sprintf("capr-%d-%d", time.Now().UnixNano(), s.seq.Add(1))
	decisions := s.watchApproval(aprID)
	defer s.unwatchApproval(aprID, decisions)
	apr, err := s.store.CreateApproval(model.Approval{
		ID:                 aprID,
		ThreadID:           req.ThreadID,
		ProjectID:          req.ProjectID,
		MemberID:           req.MemberID,
		Target:             req.Target,
		ActionKind:         req.ActionKind,
		Title:              req.Title,
		Summary:            req.Summary,
		Payload:            req.Payload,
		CommandPreview:     preview,
		DiffPreview:        req.DiffPreview,
		PlanContent:        req.PlanContent,
		CommandPrefix:      prefix,
		AllowPrefixAllowed: model.AllowsPrefixApproval(req.ActionKind) && prefix != "",
		InTurn:             true,
		Source:             model.ApprovalSourceInTurn,
	})
	if err != nil {
		return harness.ApprovalOutcome{Decision: model.ApprovalDenied}, err
	}
	choiceKey := planChoiceKey{server: s, approvalID: apr.ID}
	defer planChoices.Delete(choiceKey)

	block := approvalBlock(apr)
	s.publish(model.StreamEvent{
		Type:      "approval_required",
		ThreadID:  req.ThreadID,
		Block:     &block,
		Approval:  &apr,
		Timestamp: time.Now().UTC().Format(time.RFC3339),
	})
	s.notifyApproval(apr)
	if runner := s.turnHookRunner(req.MemberID, req.ProjectID); runner != nil {
		go runner(s.langContext(req.MemberID), harness.HookInvocation{
			Event:     "Notification",
			ToolName:  req.ToolName,
			Message:   apr.Title + ": " + apr.Summary,
			MemberID:  req.MemberID,
			ProjectID: req.ProjectID,
			ThreadID:  req.ThreadID,
		})
	}

	select {
	case dec := <-decisions:
		outcome := harness.ApprovalOutcome{Decision: dec}
		if decided, err := s.store.GetApproval(apr.ID); err == nil {
			outcome.Reason = decided.DecisionReason
		}
		if choice, ok := planChoices.LoadAndDelete(choiceKey); ok {
			outcome.TargetAccessMode = choice.(planChoice).targetAccessMode
			outcome.ClearContext = choice.(planChoice).clearContext
		}
		// The saved rule covers later calls; this call runs once.
		if outcome.Decision == model.ApprovalAllowPrefix {
			outcome.Decision = model.ApprovalAllowOnce
		}
		return outcome, nil
	case <-ctx.Done():
		lt := s.turnFor(req.ThreadID)
		pausing := s.isShuttingDown() || lt.isPaused()
		continuing := pausing || (lt != nil && lt.ctx.Err() == nil)
		decidedBy := "system-cancel"
		if pausing {
			decidedBy = "system-restart"
		} else if continuing {
			decidedBy = "system-switch"
		}
		updated, decErr := s.store.DecideApprovalWithOptions(apr.ID, model.ApprovalDenied, decidedBy, store.DecideApprovalOptions{
			KeepRunning: continuing,
		})
		if continuing && !pausing && decErr == nil {
			var thread *model.Thread
			if th, tErr := s.store.GetThread(req.ThreadID); tErr == nil {
				thread = &th
			}
			decidedBlock := approvalBlock(updated)
			s.publish(model.StreamEvent{
				Type:      "approval_decided",
				ThreadID:  req.ThreadID,
				Approval:  &updated,
				Block:     &decidedBlock,
				Thread:    thread,
				Timestamp: time.Now().UTC().Format(time.RFC3339),
			})
		}
		return harness.ApprovalOutcome{Decision: model.ApprovalDenied}, errors.New("approval cancelled")
	}
}

// requestToolApprovalDecision is requestToolApproval for an adapter that reads only the decision.
func (s *Server) requestToolApprovalDecision(ctx context.Context, req harness.ToolApprovalRequest) (model.ApprovalDecision, error) {
	outcome, err := s.requestToolApproval(ctx, req)
	return outcome.Decision, err
}

// approvalToolNames are the names a member's permission rule may give an approval's tool: the CLI's tool name,
// the action kind, and for an adapter that reports no tool name the tools Claude Code calls for that kind.
func approvalToolNames(req harness.ToolApprovalRequest) []string {
	names := []string{req.ToolName, req.ActionKind}
	if req.ToolName == "" {
		switch req.ActionKind {
		case "tool_command":
			names = append(names, "Bash")
		case "tool_file_change":
			names = append(names, "Edit", "Write")
		}
	}
	return names
}

// approvalTarget is what a permission rule's pattern matches for an approval: the command, else the file or
// URL in the tool's input.
func approvalTarget(req harness.ToolApprovalRequest, preview string) string {
	if preview != "" {
		return preview
	}
	var input map[string]any
	if json.Unmarshal([]byte(req.Payload), &input) != nil {
		return ""
	}
	for _, key := range []string{"file_path", "notebook_path", "path", "url"} {
		if value, ok := input[key].(string); ok && strings.TrimSpace(value) != "" {
			return strings.TrimSpace(value)
		}
	}
	return ""
}

// approvalBlock is the inline card for an approval.
func approvalBlock(apr model.Approval) model.TurnBlock {
	return model.TurnBlock{
		ID:                    "blk-apr-" + apr.ID,
		Kind:                  model.BlockLocalApproval,
		Title:                 apr.Title,
		Content:               apr.Summary,
		Status:                string(apr.Status),
		ApprovalID:            apr.ID,
		ActionKind:            apr.ActionKind,
		AllowThreadAllowed:    apr.AllowThreadAllowed,
		RequiresVaultPasscode: apr.RequiresVaultPasscode,
		Command:               apr.CommandPreview,
		Diff:                  apr.DiffPreview,
	}
}

// --- Approval rules ---

func (s *Server) handleListApprovalRules(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{"rules": s.store.ListApprovalRules(memberFromReq(r))})
}

func (s *Server) handleCreateApprovalRule(w http.ResponseWriter, r *http.Request) {
	var body struct {
		Prefix     string `json:"prefix"`
		ActionKind string `json:"actionKind"`
		ProjectID  string `json:"projectId"`
		Scope      string `json:"scope"`
	}
	if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "invalid_json"})
		return
	}
	projectID := strings.TrimSpace(body.ProjectID)
	if strings.EqualFold(strings.TrimSpace(body.Scope), "global") {
		projectID = ""
	}
	if projectID != "" {
		if _, ok := s.memberProject(r, projectID); !ok {
			writeJSON(w, http.StatusNotFound, map[string]any{"error": "project_not_found"})
			return
		}
	}
	rule, err := s.store.CreateApprovalRule(model.ApprovalRule{
		MemberID:   memberFromReq(r),
		ProjectID:  projectID,
		ActionKind: strings.TrimSpace(body.ActionKind),
		Prefix:     body.Prefix,
	})
	if err != nil {
		writeApprovalRuleError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, map[string]any{"rule": rule})
}

func (s *Server) handleDeleteApprovalRule(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	if err := s.store.DeleteApprovalRule(memberFromReq(r), id); err != nil {
		status := http.StatusInternalServerError
		if errors.Is(err, store.ErrNotFound) {
			status = http.StatusNotFound
		}
		writeJSON(w, status, map[string]any{"error": "approval_rule_not_found"})
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"deleted": true, "id": id})
}

// writeApprovalRuleError answers a rule the store refused: 422 for a sensitive action, 400 for a bad prefix.
func writeApprovalRuleError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, store.ErrPrefixApprovalBlock):
		writeJSON(w, http.StatusUnprocessableEntity, map[string]any{"error": err.Error()})
	case errors.Is(err, store.ErrInvalidApprovalRule):
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": err.Error()})
	default:
		writeJSON(w, http.StatusInternalServerError, map[string]any{"error": err.Error()})
	}
}

// --- Compaction ---

// handleCompactThread shrinks a thread's context: natively when its provider can compact the session, otherwise
// by replacing the provider session with a structured summary of the conversation kept in CompactionMeta.Summary.
func (s *Server) handleCompactThread(w http.ResponseWriter, r *http.Request) {
	id := r.PathValue("id")
	th, ok := s.memberThread(r, id)
	if !ok {
		writeJSON(w, http.StatusNotFound, map[string]any{"error": "thread_not_found"})
		return
	}
	lt, ok := s.reserveTurn(id)
	if !ok {
		writeJSON(w, http.StatusConflict, map[string]any{"error": "thread_busy"})
		return
	}
	defer s.releaseTurn(id, lt)
	// Native CLI compaction (Codex, Claude, agy) invokes the model to summarize and can take up to ~60s.
	ctx, cancel := context.WithTimeout(r.Context(), 90*time.Second)
	defer cancel()
	out, err := s.compactThread(ctx, th, memberFromReq(r), "manual")
	if errors.Is(err, errNothingToCompact) {
		writeJSON(w, http.StatusBadRequest, map[string]any{"error": "nothing_to_compact"})
		return
	}
	if err != nil {
		writeTurnError(w, err)
		return
	}
	s.broadcast(model.StreamEvent{
		Type:          "compacted",
		ThreadID:      id,
		Message:       &out.note,
		PrevMessageID: out.prevMessageID,
		MessageCount:  out.messageCount,
		Thread:        &out.thread,
		Usage:         out.usage,
		Timestamp:     time.Now().UTC().Format(time.RFC3339),
	})
	if !out.thread.TitleLocked && out.thread.TitleStyle != model.TitleStyleRequest && !s.isReportThread(out.thread.ID) && s.opts.Titler != nil {
		go s.refreshThreadTitle(id, memberFromReq(r), "")
	}
	writeJSON(w, http.StatusOK, map[string]any{"ok": true, "native": out.native, "summary": out.summary, "message": wireMessage(out.note), "thread": wireThread(out.thread), "usage": out.usage})
}

// errNothingToCompact reports a thread with no conversation to compact.
var errNothingToCompact = errors.New("nothing_to_compact")

// compactResult is what compacting a thread left: the note in the conversation, the summary of a fallback
// compaction, and the thread with its new context size.
type compactResult struct {
	native        bool
	summary       string
	note          model.Message
	prevMessageID string
	messageCount  int
	thread        model.Thread
	usage         *model.TokenUsage
}

// compactThread shrinks a thread's context natively when its provider can compact the session, otherwise by
// replacing the provider session with a structured summary stored inside Message.Compaction.Summary.
// The caller holds the thread's turn reservation.
func (s *Server) compactThread(ctx context.Context, th model.Thread, memberID, trigger string) (compactResult, error) {
	id := th.ID
	if trigger == "" {
		trigger = "manual"
	}
	msgs := s.store.ListMessages(id)
	if len(msgs) == 0 {
		return compactResult{}, errNothingToCompact
	}
	var preTokens int64
	if th.Usage != nil {
		preTokens = th.Usage.ContextTokens
	}
	req := s.sessionTurnRequest(th, memberID)
	nativeRes, nativeErr := s.orch.Compact(ctx, req)
	if nativeErr == nil {
		meta := &model.CompactionMeta{
			Trigger:   trigger,
			Native:    true,
			PreTokens: preTokens,
		}
		updated := th
		var updatedUsage *model.TokenUsage
		if nativeRes != nil {
			if nativeRes.PreTokens > 0 {
				meta.PreTokens = nativeRes.PreTokens
			}
			if nativeRes.Usage != nil {
				u := *nativeRes.Usage
				if u.ContextWindow == 0 {
					if th.Usage != nil && th.Usage.ContextWindow > 0 {
						u.ContextWindow = th.Usage.ContextWindow
					} else {
						u.ContextWindow = harness.ContextWindowForModel(th.Model)
					}
				}
				if u.ContextTokens > 0 {
					meta.PostTokens = u.ContextTokens
				}
				updated, _ = s.store.MarkThread(id, func(t *model.Thread) { t.Usage = &u })
				updatedUsage = &u
				s.broadcast(model.StreamEvent{Type: "token_usage", ThreadID: id, Usage: &u, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
			} else if nativeRes.PostTokens > 0 {
				meta.PostTokens = nativeRes.PostTokens
			}
		}
		if updatedUsage == nil {
			if cur, err := s.store.GetThread(id); err == nil {
				updated = cur
				updatedUsage = cur.Usage
			}
		}
		_, prevBeforeNote := s.store.MessageSummary(id)
		note, err := s.store.AppendMessage(model.Message{
			ThreadID:   id,
			Role:       "system",
			Content:    i18n.T(ctx, compactMarkerContent, compactMarkerContentEN),
			Compaction: meta,
		})
		if err != nil {
			return compactResult{}, err
		}
		totalCount, _ := s.store.MessageSummary(id)
		return compactResult{native: true, note: note, prevMessageID: prevBeforeNote, messageCount: totalCount, thread: updated, usage: updatedUsage}, nil
	}
	if !errors.Is(nativeErr, harness.ErrCompactUnsupported) {
		log.Printf("compact: thread %s: native compaction failed, summarizing instead: %v", id, nativeErr)
	}

	summary := buildCompactSummaryCtx(ctx, msgs)
	s.resetThreadSessions(id)
	postTokens := harness.EstimateTokens(summary)
	_, prevBeforeNote := s.store.MessageSummary(id)
	note, err := s.store.AppendMessage(model.Message{
		ThreadID: id,
		Role:     "system",
		Content:  i18n.T(ctx, compactMarkerContent, compactMarkerContentEN),
		Compaction: &model.CompactionMeta{
			Trigger:    trigger,
			Native:     false,
			PreTokens:  preTokens,
			PostTokens: postTokens,
			Summary:    summary,
		},
	})
	if err != nil {
		return compactResult{}, err
	}
	totalCount, _ := s.store.MessageSummary(id)
	usage := model.TokenUsage{}
	if th.Usage != nil {
		usage = *th.Usage
	}
	usage.ContextTokens = postTokens
	if usage.ContextWindow == 0 {
		usage.ContextWindow = harness.ContextWindowForModel(th.Model)
	}
	updated, _ := s.store.MarkThread(id, func(t *model.Thread) { t.Usage = &usage })
	s.broadcast(model.StreamEvent{Type: "token_usage", ThreadID: id, Usage: &usage, Thread: &updated, Timestamp: time.Now().UTC().Format(time.RFC3339)})
	return compactResult{summary: summary, note: note, prevMessageID: prevBeforeNote, messageCount: totalCount, thread: updated, usage: &usage}, nil
}

// MaybeAutoCompact compacts a member's thread whose context has reached the auto-compaction threshold in the
// member's harness settings, for providers without native CLI auto-compaction (such as DeepSeek).
// Providers whose official CLIs compact natively (Codex, Claude, agy) manage auto-compaction inside their own
// sessions, so Morph leaves them alone instead of resetting their sessions.
func (s *Server) MaybeAutoCompact(ctx context.Context, memberID, threadID string) (bool, error) {
	th, err := s.store.GetThread(threadID)
	if err != nil || !s.recordOwnedBy(th.MemberID, memberID) {
		return false, errThreadNotFound
	}
	if s.threadUsesNativeAutoCompact(th) {
		return false, nil
	}
	if !s.autoCompactDue(memberID, th) {
		return false, nil
	}
	lt, ok := s.reserveTurn(threadID)
	if !ok {
		return false, nil
	}
	defer s.releaseTurn(threadID, lt)
	// The turn that just ended may have changed the thread; decide on its latest state.
	if th, err = s.store.GetThread(threadID); err != nil {
		return false, err
	}
	if s.threadUsesNativeAutoCompact(th) || !s.autoCompactDue(memberID, th) {
		return false, nil
	}
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	out, err := s.compactThread(ctx, th, memberID, "auto")
	if errors.Is(err, errNothingToCompact) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	s.broadcast(model.StreamEvent{
		Type:          "auto_compacted",
		ThreadID:      threadID,
		Message:       &out.note,
		PrevMessageID: out.prevMessageID,
		MessageCount:  out.messageCount,
		Thread:        &out.thread,
		Usage:         out.usage,
		Timestamp:     time.Now().UTC().Format(time.RFC3339),
	})
	if !out.thread.TitleLocked && out.thread.TitleStyle != model.TitleStyleRequest && !s.isReportThread(out.thread.ID) && s.opts.Titler != nil {
		go s.refreshThreadTitle(threadID, memberID, "")
	}
	return true, nil
}

// threadUsesNativeAutoCompact reports whether the thread's provider handles auto-compaction inside its own CLI.
func (s *Server) threadUsesNativeAutoCompact(th model.Thread) bool {
	provider := th.Provider
	if provider == "" {
		provider, _ = router.ResolveModelProvider(th.Model, "")
	}
	return s.orch.HasNativeAutoCompact(provider)
}

// autoCompactDue reports whether a thread's context has reached the member's auto-compaction threshold.
func (s *Server) autoCompactDue(memberID string, th model.Thread) bool {
	settings := s.LoadHarnessSettings(memberID, th.ProjectID)
	if settings.AutoCompactEnabled != nil && !*settings.AutoCompactEnabled {
		return false
	}
	if th.Usage == nil || th.Usage.ContextWindow <= 0 {
		return false
	}
	threshold := harness.MorphAutoCompactThreshold(settings.AutoCompactTokens, th.Usage.ContextWindow)
	return threshold > 0 && th.Usage.ContextTokens >= threshold
}

// turnHookRunner builds a HookRunnerFunc that evaluates the member's global + project HarnessHooks.
func (s *Server) turnHookRunner(memberID, projectID string) harness.HookRunnerFunc {
	return func(ctx context.Context, inv harness.HookInvocation) harness.HookOutcome {
		settings := s.LoadHarnessSettings(memberID, projectID)
		if len(settings.Hooks) == 0 {
			return harness.HookOutcome{}
		}
		return harness.ExecuteHooks(ctx, settings.Hooks, inv)
	}
}

// sessionTurnRequest is a request that reaches the thread's provider session outside a turn, to fork or compact it.
func (s *Server) sessionTurnRequest(th model.Thread, memberID string) harness.TurnRequest {
	workDir := th.WorktreePath
	if strings.TrimSpace(workDir) == "" {
		if proj, err := s.store.GetProject(th.ProjectID); err == nil {
			workDir = proj.WorkspacePath
		}
	}
	provider := th.Provider
	if provider == "" {
		provider, _ = router.ResolveModelProvider(th.Model, "")
	}
	settings := s.threadHarnessSettings(memberID, th)
	req := harness.TurnRequest{
		MemberID:                 memberID,
		ProjectID:                th.ProjectID,
		WorkspacePath:            workDir,
		ThreadID:                 th.ID,
		ModelID:                  th.Model,
		Provider:                 provider,
		ExecutionTarget:          th.ExecutionTarget.Normalized(),
		AccessMode:               th.AccessMode,
		ReasoningEffort:          th.ReasoningEffort,
		ServiceTier:              th.ServiceTier,
		DataRoot:                 s.opts.DataRoot,
		MCPConfigPath:            filepath.Join(s.opts.DataRoot, "members", memberID, "mcp.json"),
		ProviderSessions:         maps.Clone(th.ProviderSessions),
		SideChat:                 th.IsSide(),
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
		OnSessionID: func(p model.Provider, sessionID, accountID string) {
			s.persistProviderSession(th.ID, p, sessionID, accountID)
		},
	}
	s.attachGlobalInstructions(&req)
	s.attachPlugins(&req)
	return req
}

// isCompactionMessage reports whether m is a context compaction divider (structured or legacy).
func isCompactionMessage(m model.Message) bool {
	if m.Compaction != nil {
		return true
	}
	if m.Role != "system" {
		return false
	}
	trimmed := strings.TrimSpace(m.Content)
	return strings.HasPrefix(trimmed, compactSummaryPrefix) ||
		strings.HasPrefix(trimmed, compactSummaryPrefixEN) ||
		trimmed == legacyNativeCompactContent ||
		trimmed == legacyNativeCompactContentEN ||
		trimmed == compactMarkerContent ||
		trimmed == compactMarkerContentEN
}

// compactSummaryText returns the internal handoff summary carried by a fallback compaction message,
// or "" for native compaction markers and ordinary messages.
func compactSummaryText(m model.Message) string {
	if m.Compaction != nil {
		return strings.TrimSpace(m.Compaction.Summary)
	}
	if m.Role == "system" {
		trimmed := strings.TrimSpace(m.Content)
		if strings.HasPrefix(trimmed, compactSummaryPrefix) {
			return strings.TrimSpace(strings.TrimPrefix(trimmed, compactSummaryPrefix))
		}
		if strings.HasPrefix(trimmed, compactSummaryPrefixEN) {
			return strings.TrimSpace(strings.TrimPrefix(trimmed, compactSummaryPrefixEN))
		}
	}
	return ""
}

func isCompactSummary(m model.Message) bool {
	return compactSummaryText(m) != ""
}

// compactedHistory is msgs[:end] from the latest compaction summary on, the part of the conversation a new agent
// session still needs. A summary at or after end leaves nothing: it reaches the agent as a note instead.
func compactedHistory(msgs []model.Message, end int) []model.Message {
	start := 0
	for i := len(msgs) - 1; i >= 0; i-- {
		if isCompactSummary(msgs[i]) {
			start = i
			break
		}
	}
	if start > end {
		start = end
	}
	return msgs[start:end]
}

// buildCompactSummary sums up a conversation for a session that starts over: what was asked, what was decided or
// answered, which files changed, and the to-dos the latest plan left open.
func buildCompactSummary(msgs []model.Message) string {
	return buildCompactSummaryCtx(context.Background(), msgs)
}

func buildCompactSummaryCtx(ctx context.Context, msgs []model.Message) string {
	msgs = compactedHistory(msgs, len(msgs))
	var earlier string
	var requests, decisions []string
	files := map[string]bool{}
	var openTodos []string
	for _, m := range msgs {
		text := strings.TrimSpace(m.Content)
		switch {
		case isCompactSummary(m):
			earlier = compactSummaryText(m)
		case m.Role == "user":
			// A request keeps the opening of the passages it quoted, which its text may only point at.
			if request := compactRequestLineCtx(ctx, m, text); request != "" {
				requests = append(requests, request)
			}
		case m.Role == "assistant" && text != "":
			decisions = append(decisions, clipLine(text))
		}
		for _, change := range m.FileChanges {
			files[change.Path] = true
		}
		for _, b := range m.Blocks {
			if b.FilePath != "" && b.ToolKind == model.ToolKindEdit {
				files[b.FilePath] = true
			}
			if b.ToolName == "plan" && b.Content != "" {
				openTodos = openTodos[:0]
				for _, line := range strings.Split(b.Content, "\n") {
					line = strings.TrimSpace(line)
					if strings.HasPrefix(line, "[ ]") || strings.HasPrefix(line, "[~]") {
						openTodos = append(openTodos, strings.TrimSpace(line[3:]))
					}
				}
			}
		}
	}
	var b strings.Builder
	section := func(title string, lines []string) {
		if len(lines) == 0 {
			return
		}
		b.WriteString("## " + title + "\n")
		for _, line := range lines {
			b.WriteString("- " + line + "\n")
		}
		b.WriteString("\n")
	}
	if earlier != "" {
		b.WriteString(i18n.T(ctx, "## 이전 요약\n", "## Previous Summary\n") + earlier + "\n\n")
	}
	section(i18n.T(ctx, "요청", "Requests"), lastN(requests, compactRequestLimit))
	section(i18n.T(ctx, "결정과 결과", "Decisions & Outcomes"), lastN(decisions, compactDecisionLimit))
	paths := make([]string, 0, len(files))
	for p := range files {
		paths = append(paths, p)
	}
	sort.Strings(paths)
	if len(paths) > compactFileLimit {
		paths = append(paths[:compactFileLimit], i18n.Tf(ctx, "외 %d개", "and %d more", len(paths)-compactFileLimit))
	}
	section(i18n.T(ctx, "수정한 파일", "Modified Files"), paths)
	section(i18n.T(ctx, "남은 할 일", "Remaining Tasks"), openTodos)
	return strings.TrimSpace(b.String())
}

func clipLine(text string) string {
	text = strings.Join(strings.Fields(text), " ")
	if runes := []rune(text); len(runes) > compactLineChars {
		text = string(runes[:compactLineChars]) + "…"
	}
	return text
}

// compactRequestLineCtx is a request on one line for a compaction summary: the opening of the passages it
// quoted, clipped to compactQuoteChars so the request's own text keeps its room, then its text.
func compactRequestLineCtx(ctx context.Context, m model.Message, text string) string {
	request := clipLine(text)
	quotes := strings.Join(quoteSummaryLinesCtx(ctx, m.Blocks), " ")
	if quotes == "" {
		return request
	}
	if runes := []rune(quotes); len(runes) > compactQuoteChars {
		quotes = string(runes[:compactQuoteChars]) + "…"
	}
	return strings.TrimSpace(quotes + " " + request)
}

func lastN(items []string, n int) []string {
	if len(items) > n {
		return items[len(items)-n:]
	}
	return items
}
