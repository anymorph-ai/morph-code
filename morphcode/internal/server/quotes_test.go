package server

import (
	"context"
	"fmt"
	"net/http"
	"slices"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const quotedHeaderKO = "[인용]\n사용자가 이 대화의 앞부분에서 아래 내용을 인용함:"

// The agent reads the passages a member quoted ahead of the request, numbered and quoted line by line.
func TestQuotedPromptPutsThePassagesBeforeTheRequest(t *testing.T) {
	quotes := []model.QuoteInput{
		{Text: "first line\r\n\r\nsecond line\n", SourceMessageID: "cmsg-1", SourceKind: "answer"},
		{Text: "  \n "},
		{Text: "other passage", SourceKind: "note"},
	}
	en := i18n.WithLang(context.Background(), i18n.LangEN)
	ko := i18n.WithLang(context.Background(), i18n.LangKO)

	wantEN := "[Quoted]\nThe member quoted these passages from earlier in this conversation:\n\n" +
		"[1]\n> first line\n>\n> second line\n\n" +
		"[2]\n> other passage\n\n" +
		"[Request]\nmake it shorter"
	if got := quotedPromptCtx(en, quotes, "  make it shorter\n"); got != wantEN {
		t.Fatalf("English quoted prompt:\nwant %q\ngot  %q", wantEN, got)
	}
	wantKO := quotedHeaderKO + "\n\n" +
		"[1]\n> first line\n>\n> second line\n\n" +
		"[2]\n> other passage\n\n" +
		"[요청]\nmake it shorter"
	if got := quotedPromptCtx(ko, quotes, "make it shorter"); got != wantKO {
		t.Fatalf("Korean quoted prompt:\nwant %q\ngot  %q", wantKO, got)
	}
	if got := quotedPromptCtx(en, quotes, " \n"); got != strings.TrimSuffix(wantEN, "\n\n[Request]\nmake it shorter") {
		t.Fatalf("a request without text must leave the request section out, got %q", got)
	}
	for _, none := range [][]model.QuoteInput{nil, {{Text: " "}}} {
		if got := quotedPromptCtx(ko, none, "  as typed \n"); got != "  as typed \n" {
			t.Fatalf("without quotes the prompt must stay as it is, got %q", got)
		}
	}

	many := make([]model.QuoteInput, model.MaxQuotes+3)
	for i := range many {
		many[i] = model.QuoteInput{Text: fmt.Sprintf("passage %d", i)}
	}
	many[0].Text = strings.Repeat("x", model.MaxQuoteRunes+50)
	got := quotedPromptCtx(en, many, "go")
	if !strings.Contains(got, fmt.Sprintf("[%d]\n", model.MaxQuotes)) || strings.Contains(got, fmt.Sprintf("[%d]\n", model.MaxQuotes+1)) {
		t.Fatalf("at most %d passages reach the agent", model.MaxQuotes)
	}
	if !strings.Contains(got, "[1]\n> "+strings.Repeat("x", model.MaxQuoteRunes)+"…\n\n[2]") {
		t.Fatal("a long passage reaches the agent cut with an ellipsis")
	}
}

func TestDaemonAdvertisesQuotes(t *testing.T) {
	if !slices.Contains(daemonCapabilities(), "quotes") {
		t.Fatalf("the apps turn quoting on from the %q capability, got %v", "quotes", daemonCapabilities())
	}
}

// A request's quotes are quote cards on the stored request, ahead of its images, and never part of its text;
// the agent gets them in front of the request.
func TestStartTurnStoresQuotesAsCardsAndHandsThemToTheAgent(t *testing.T) {
	agent := newTurnScript()
	c := newControlServer(t, agent)
	stream := c.stream()

	var out struct{ UserMessage model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{
		"prompt": "  make it shorter \n",
		"quotes": []map[string]any{
			{"text": "first line\r\nsecond line", "sourceMessageId": "cmsg-src", "sourceKind": "answer", "sourceSegmentId": 1, "sourceUtf16Start": 4, "sourceUtf16Length": 11},
			{"text": "   "},
			{"text": "a note", "sourceKind": "note", "sourceBlockId": "blk-note-1", "sourceSegmentId": 0, "sourceUtf16Start": 0, "sourceUtf16Length": 6},
		},
		"images":     []map[string]any{{"id": "art-1", "name": "shot.png", "mimeType": "image/png", "path": "uploads/shot.png"}},
		"background": true,
	}, &out)
	wantQuotes := []model.TurnBlock{
		{ID: "blk-uquote-0", Kind: model.BlockQuote, Content: "first line\nsecond line", SourceMessageID: "cmsg-src", SourceKind: "answer", SourceSegmentID: 1, SourceUTF16Start: 4, SourceUTF16Length: 11, Status: "ok"},
		{ID: "blk-uquote-1", Kind: model.BlockQuote, Content: "a note", SourceKind: "note", SourceBlockID: "blk-note-1", SourceSegmentID: 0, SourceUTF16Start: 0, SourceUTF16Length: 6, Status: "ok"},
	}
	checkUserMessage := func(label string, msg model.Message) {
		t.Helper()
		if msg.Content != "make it shorter" {
			t.Fatalf("%s: the request keeps only its own text, got %q", label, msg.Content)
		}
		if len(msg.Blocks) != 3 {
			t.Fatalf("%s: expected two quote cards and an image, got %+v", label, msg.Blocks)
		}
		for i, want := range wantQuotes {
			got := msg.Blocks[i]
			if got.ID != want.ID || got.Kind != want.Kind || got.Content != want.Content || got.SourceMessageID != want.SourceMessageID || got.SourceKind != want.SourceKind || got.SourceBlockID != want.SourceBlockID || got.SourceSegmentID != want.SourceSegmentID || got.SourceUTF16Start != want.SourceUTF16Start || got.SourceUTF16Length != want.SourceUTF16Length || got.Status != want.Status {
				t.Fatalf("%s: quote card %d: want %+v, got %+v", label, i, want, got)
			}
		}
		if img := msg.Blocks[2]; img.Kind != model.BlockArtifact || img.ArtifactKind != "image" || img.ArtifactID != "art-1" {
			t.Fatalf("%s: the image card follows the quotes, got %+v", label, img)
		}
	}
	checkUserMessage("response", out.UserMessage)

	wantPrompt := quotedHeaderKO + "\n\n[1]\n> first line\n> second line\n\n[2]\n> a note\n\n[요청]\nmake it shorter"
	if req := agent.call(t, 1); req.Prompt != wantPrompt {
		t.Fatalf("the agent must read the quotes ahead of the request:\nwant %q\ngot  %q", wantPrompt, req.Prompt)
	}
	stream.next("done")
	checkUserMessage("stored", c.messages()[0])
}

func TestQuoteOnlyRequestRunsAndBlankQuotesAreEmpty(t *testing.T) {
	agent := newTurnScript()
	c := newControlServer(t, agent)
	stream := c.stream()

	if code, raw := c.do("POST", c.path("/messages"), map[string]any{"quotes": []map[string]any{{"text": " \n "}}, "background": true}); code != http.StatusBadRequest {
		t.Fatalf("a request of blank quotes is empty, got %d %s", code, raw)
	}
	var out struct{ UserMessage model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{
		"quotes":     []map[string]any{{"text": "only this", "sourceMessageId": "cmsg-x", "sourceKind": "answer"}},
		"background": true,
	}, &out)
	if out.UserMessage.Content != "" || len(out.UserMessage.Blocks) != 1 || out.UserMessage.Blocks[0].Kind != model.BlockQuote {
		t.Fatalf("a quote-only request stores just its quote card, got %+v", out.UserMessage)
	}
	if req := agent.call(t, 1); req.Prompt != quotedHeaderKO+"\n\n[1]\n> only this" {
		t.Fatalf("a quote-only request reaches the agent without a request section, got %q", req.Prompt)
	}
	stream.next("done")
}

// Input sent into a running turn shows its quotes as cards in the work log, and the agent gets them with the
// input; a continued call repeats the original request with its own quotes.
func TestSteerCarriesQuotesIntoTheTurnAndItsWorkLog(t *testing.T) {
	agent := newTurnScript()
	agent.hold(2)
	c := newControlServer(t, agent)
	stream := c.stream()

	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{
		"prompt":     "build the site",
		"quotes":     []map[string]any{{"text": "use the blue theme", "sourceMessageId": "cmsg-a", "sourceKind": "answer"}},
		"background": true,
	}, nil)
	agent.call(t, 1)
	var steered map[string]any
	c.must(http.StatusOK, "POST", c.path("/steer"), map[string]any{
		"prompt": "like this",
		"quotes": []map[string]any{{"text": "step 1\r\nstep 2\n", "sourceMessageId": "cmsg-b", "sourceKind": "answer"}, {"text": " "}},
	}, &steered)
	if steered["steered"] != true {
		t.Fatalf("expected the input to go into the running turn, got %v", steered)
	}
	ev := stream.next("user_input")
	if ev.Block == nil || ev.Block.Content != "like this" || len(ev.Block.Quotes) != 1 {
		t.Fatalf("the steered input must carry its quote card apart from its text, got %+v", ev.Block)
	}
	if q := ev.Block.Quotes[0]; q.ID != "blk-uquote-0" || q.Kind != model.BlockQuote || q.Content != "step 1\nstep 2" || q.SourceMessageID != "cmsg-b" || q.SourceKind != "answer" || q.Status != "ok" {
		t.Fatalf("unexpected steered quote card %+v", q)
	}

	second := agent.call(t, 2)
	for _, want := range []string{
		"[진행 중이던 요청]\n" + quotedHeaderKO + "\n\n[1]\n> use the blue theme\n\n[요청]\nbuild the site",
		"[작업 중 받은 지시]\n" + quotedHeaderKO + "\n\n[1]\n> step 1\n> step 2\n\n[요청]\nlike this",
	} {
		if !strings.Contains(second.Prompt, want) {
			t.Fatalf("the continued call must carry %q, got %q", want, second.Prompt)
		}
	}
	if !strings.Contains(second.HistorySummary, "사용자: > use the blue theme\nbuild the site") {
		t.Fatalf("the history must keep the request's quotes, got %q", second.HistorySummary)
	}
	agent.releaseOne(t)
	done := stream.next("done")
	var input *model.TurnBlock
	for i := range done.Message.Blocks {
		if done.Message.Blocks[i].Kind == model.BlockUserInput {
			input = &done.Message.Blocks[i]
		}
	}
	if input == nil || len(input.Quotes) != 1 || input.Quotes[0].Content != "step 1\nstep 2" {
		t.Fatalf("the stored reply must keep the steered quote card, got %+v", done.Message.Blocks)
	}
}

func TestSteerHandsQuotesToAnAgentThatTakesInputMidCall(t *testing.T) {
	agent := newTurnScript()
	agent.hold(1)
	c := newControlServer(t, steeringScript{agent})
	stream := c.stream()

	c.send("build the site")
	agent.call(t, 1)
	c.must(http.StatusOK, "POST", c.path("/steer"), map[string]any{"quotes": []map[string]any{{"text": "just this"}}}, nil)
	stream.next("user_input")
	agent.releaseOne(t)
	stream.next("done")
	steered, _ := agent.snapshot()
	if len(steered) != 1 || steered[0] != quotedHeaderKO+"\n\n[1]\n> just this" {
		t.Fatalf("the agent must get the quoted passage mid-call, got %q", steered)
	}
}

// A queued request keeps its quotes when its text is edited or the queue reordered, and runs with them.
func TestQueuedRequestKeepsItsQuotesThroughEditAndRun(t *testing.T) {
	agent := newTurnScript()
	agent.hold(2)
	c := newControlServer(t, agent)
	stream := c.stream()

	c.send("first")
	agent.call(t, 1)
	var queued struct{ Thread model.Thread }
	c.must(http.StatusAccepted, "POST", c.path("/queue"), map[string]any{
		"prompt": "second",
		"quotes": []map[string]any{{"text": "  the passage \r\n", "sourceMessageId": "cmsg-q", "sourceKind": "answer"}, {"text": ""}},
	}, &queued)
	c.must(http.StatusAccepted, "POST", c.path("/queue"), map[string]any{"prompt": "third"}, &queued)
	quotedID, thirdID := queued.Thread.Queue[0].ID, queued.Thread.Queue[1].ID
	wantQuote := model.QuoteInput{Text: "the passage", SourceMessageID: "cmsg-q", SourceKind: "answer"}
	keepsQuote := func(label string, item model.QueuedPrompt) {
		t.Helper()
		if len(item.Quotes) != 1 || item.Quotes[0] != wantQuote {
			t.Fatalf("%s: the queued request must keep its quote, got %+v", label, item.Quotes)
		}
	}
	keepsQuote("queued", queued.Thread.Queue[0])

	var edited struct{ Thread model.Thread }
	c.must(http.StatusOK, "PATCH", c.path("/queue/"+quotedID), map[string]any{"prompt": ""}, &edited)
	if edited.Thread.Queue[0].Prompt != "" {
		t.Fatalf("a quoted request may lose its text, got %+v", edited.Thread.Queue[0])
	}
	keepsQuote("text cleared", edited.Thread.Queue[0])
	if code, _ := c.do("PATCH", c.path("/queue/"+thirdID), map[string]any{"prompt": "  "}); code != http.StatusBadRequest {
		t.Fatalf("a request with nothing but text cannot lose it, got %d", code)
	}
	c.must(http.StatusOK, "PATCH", c.path("/queue/"+quotedID), map[string]any{"prompt": "second, edited"}, &edited)
	keepsQuote("edited", edited.Thread.Queue[0])
	c.must(http.StatusOK, "POST", c.path("/queue/reorder"), map[string]any{"ids": []string{thirdID, quotedID}}, &edited)
	keepsQuote("reordered", edited.Thread.Queue[1])
	c.must(http.StatusOK, "POST", c.path("/queue/reorder"), map[string]any{"ids": []string{quotedID}}, &edited)
	c.must(http.StatusOK, "DELETE", c.path("/queue/"+thirdID), nil, &edited)
	keepsQuote("persisted", edited.Thread.Queue[0])

	agent.releaseOne(t)
	stream.next("done")
	if req := agent.call(t, 2); req.Prompt != quotedHeaderKO+"\n\n[1]\n> the passage\n\n[요청]\nsecond, edited" {
		t.Fatalf("the queued request must run with its quote, got %q", req.Prompt)
	}
	next := c.stream()
	agent.releaseOne(t)
	next.next("done")
	msgs := c.messages()
	if len(msgs) != 4 || msgs[2].Content != "second, edited" || len(msgs[2].Blocks) != 1 || msgs[2].Blocks[0].Kind != model.BlockQuote || msgs[2].Blocks[0].SourceMessageID != "cmsg-q" {
		t.Fatalf("the queued request becomes a user message with its quote card, got %+v", msgs)
	}
}

func TestSendNowStartsAQueuedRequestWithItsQuotes(t *testing.T) {
	agent := newTurnScript()
	agent.hold(1)
	c := newControlServer(t, agent)
	stream := c.stream()

	c.send("first")
	agent.call(t, 1)
	var queued struct{ Thread model.Thread }
	c.must(http.StatusAccepted, "POST", c.path("/queue"), map[string]any{"prompt": "later", "quotes": []map[string]any{{"text": "keep this"}}}, &queued)
	c.must(http.StatusOK, "POST", c.path("/cancel"), map[string]any{}, nil)
	stream.next("done")

	var sent struct{ UserMessage *model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/queue/"+queued.Thread.Queue[0].ID+"/send"), map[string]any{}, &sent)
	if sent.UserMessage == nil || sent.UserMessage.Content != "later" || len(sent.UserMessage.Blocks) != 1 || sent.UserMessage.Blocks[0].Content != "keep this" {
		t.Fatalf("send now must start the request with its quote card, got %+v", sent.UserMessage)
	}
	if req := agent.call(t, 2); !strings.Contains(req.Prompt, "[1]\n> keep this\n\n[요청]\nlater") {
		t.Fatalf("the agent must read the queued quote, got %q", req.Prompt)
	}
	stream.next("done")
}

func TestRewindRunsTheEditedRequestWithItsQuotes(t *testing.T) {
	agent := newTurnScript()
	c := newControlServer(t, agent)
	stream := c.stream()
	c.send("first")
	stream.next("done")
	second := c.send("second")
	stream.next("done")
	reply := c.messages()[1]

	var out struct{ UserMessage model.Message }
	c.must(http.StatusAccepted, "POST", c.path("/rewind"), map[string]any{
		"messageId": second.ID,
		"prompt":    "second, edited",
		"quotes":    []map[string]any{{"text": reply.Content, "sourceMessageId": reply.ID, "sourceKind": "answer"}},
	}, &out)
	if out.UserMessage.Content != "second, edited" || len(out.UserMessage.Blocks) != 1 || out.UserMessage.Blocks[0].SourceMessageID != reply.ID {
		t.Fatalf("the edited request must keep its quote card, got %+v", out.UserMessage)
	}
	if req := agent.call(t, 3); req.Prompt != quotedHeaderKO+"\n\n[1]\n> "+reply.Content+"\n\n[요청]\nsecond, edited" {
		t.Fatalf("the edited request must run with its quote, got %q", req.Prompt)
	}
	stream.next("done")
	if msgs := c.messages(); len(msgs) != 4 || len(msgs[2].Blocks) != 1 || msgs[2].Blocks[0].Kind != model.BlockQuote {
		t.Fatalf("the stored edited request must keep its quote card, got %+v", msgs)
	}
}

// A turn a restart stopped resumes with the passages its request quoted and those quoted by input sent into it.
func TestRestartResumeRebuildsQuotes(t *testing.T) {
	dir := t.TempDir()
	recorder := &recordingAdapter{}
	_, st := restartTestServer(t, dir, recorder)
	proj, err := st.CreateProject(model.Project{Name: "Repo", WorkspacePath: dir, MemberID: "aaron"})
	if err != nil {
		t.Fatal(err)
	}
	newRunning := func(content string, quotes []model.QuoteInput, paused *model.PausedTurnState) model.Thread {
		t.Helper()
		th, err := st.CreateThread(model.Thread{ProjectID: proj.ID, MemberID: "aaron", Model: "agy/gemini-4-neon-high"})
		if err != nil {
			t.Fatal(err)
		}
		if _, err := st.AppendMessage(model.Message{ThreadID: th.ID, Role: "user", Content: content, Blocks: quoteBlocks(quotes)}); err != nil {
			t.Fatal(err)
		}
		if _, err := st.UpdateThread(th.ID, func(t *model.Thread) {
			t.Status = model.ThreadRunning
			t.PausedTurn = paused
		}); err != nil {
			t.Fatal(err)
		}
		return th
	}
	asked := model.QuoteInput{Text: "the passage", SourceMessageID: "cmsg-a", SourceKind: "answer"}
	paused := newRunning("explain this", []model.QuoteInput{asked}, &model.PausedTurnState{
		Blocks: []model.TurnBlock{{
			ID: "blk-usr-1", Kind: model.BlockUserInput, Content: "and this", Status: "ok",
			Quotes: quoteBlocks([]model.QuoteInput{{Text: "steered passage"}, asked}),
		}},
	})
	crashed := newRunning("", []model.QuoteInput{{Text: "only the passage"}}, nil)

	srv, st := restartTestServer(t, dir, recorder)
	if n := srv.ResumeInterruptedTurns(); n != 2 {
		t.Fatalf("expected two resumed turns, got %d", n)
	}
	waitThreadStatus(t, st, paused.ID, model.ThreadIdle)
	waitThreadStatus(t, st, crashed.ID, model.ThreadIdle)

	prompts := map[string]string{}
	for _, req := range recorder.requests() {
		prompts[req.ThreadID] = req.Prompt
	}
	wantPaused := "[진행 중이던 요청]\n" + quotedHeaderKO + "\n\n[1]\n> the passage\n\n[2]\n> steered passage\n\n[요청]\nexplain this\n\n"
	if got := prompts[paused.ID]; !strings.HasPrefix(got, wantPaused) || !strings.Contains(got, "이어서") {
		t.Fatalf("the resumed turn must carry its quotes once each:\nwant prefix %q\ngot %q", wantPaused, got)
	}
	got := prompts[crashed.ID]
	if !strings.HasPrefix(got, "[진행 중이던 요청]\n"+quotedHeaderKO+"\n\n[1]\n> only the passage\n\n") || strings.Contains(got, "[요청]") || strings.Contains(got, "첨부한 이미지") {
		t.Fatalf("a quote-only request resumes with its quote and no image fallback, got %q", got)
	}
	if msgs := st.ListMessages(paused.ID); len(msgs) != 2 || len(msgs[0].Blocks) != 1 || msgs[0].Content != "explain this" {
		t.Fatalf("resuming stores no new request, got %+v", msgs)
	}
}

// A conversation replayed as text, for a new agent session or a summary, keeps what each request quoted.
func TestConversationSummariesKeepQuotedPassages(t *testing.T) {
	long := strings.Repeat("긴", summaryQuoteChars+20)
	quoted := model.Message{Role: "user", Content: "do B first", Blocks: quoteBlocks([]model.QuoteInput{
		{Text: "Plan:\n\nA then B"}, {Text: long}, {Text: "third"}, {Text: "fourth"}, {Text: "fifth"},
	})}
	history := historySummary([]model.Message{
		{Role: "assistant", Content: "Plan: A then B"},
		quoted,
		{Role: "assistant", Content: "done"},
		{Role: "user", Blocks: quoteBlocks([]model.QuoteInput{{Text: "only a quote"}})},
	})
	wantRequest := "사용자: > Plan: A then B\n> " + strings.Repeat("긴", summaryQuoteChars) + "…\n> third\n> (인용 2개 더)\ndo B first"
	if !strings.Contains(history, wantRequest) {
		t.Fatalf("the history must show the quoted passages ahead of the request:\nwant %q\ngot  %q", wantRequest, history)
	}
	if !strings.Contains(history, "사용자: > only a quote") {
		t.Fatalf("a quote-only request must stay in the history, got %q", history)
	}
	en := historySummaryCtx(i18n.WithLang(context.Background(), i18n.LangEN), []model.Message{quoted})
	if !strings.Contains(en, "User: > Plan: A then B") || !strings.Contains(en, "> (2 more quoted)\ndo B first") {
		t.Fatalf("English history must keep the quotes, got %q", en)
	}

	compact := buildCompactSummary([]model.Message{quoted, {Role: "user", Blocks: quoteBlocks([]model.QuoteInput{{Text: "only a quote"}})}})
	if !strings.Contains(compact, "- > Plan: A then B > ") || !strings.Contains(compact, "do B first") || !strings.Contains(compact, "- > only a quote") {
		t.Fatalf("the compaction summary must keep what each request quoted, got %q", compact)
	}

	delta := providerSwitchDeltaSummary([]model.Message{
		{Role: "assistant", Provider: model.ProviderAgy, Content: "Plan: A then B"},
		{Role: "user", Content: "do B first", Blocks: quoteBlocks([]model.QuoteInput{{Text: "Plan: A then B"}})},
		{Role: "assistant", Provider: model.ProviderClaude, Content: "B is done"},
	}, model.ProviderAgy)
	if !strings.Contains(delta, "사용자: > Plan: A then B\ndo B first") {
		t.Fatalf("the provider switch summary must keep the quote, got %q", delta)
	}

	md := threadMarkdown(model.Thread{Title: "quotes"}, []model.Message{
		{Role: "user", Content: "shorter please", Blocks: quoteBlocks([]model.QuoteInput{{Text: "line one\n\nline two"}})},
		{Role: "assistant", Content: "ok", Blocks: []model.TurnBlock{{
			Kind: model.BlockUserInput, Content: "and this", Quotes: quoteBlocks([]model.QuoteInput{{Text: "steered"}}),
		}}},
	})
	for _, want := range []string{"> line one\n>\n> line two\n\nshorter please\n", "\n> > steered\n>\n> and this\n"} {
		if !strings.Contains(md, want) {
			t.Fatalf("the export must show quotes as block quotes, missing %q in:\n%s", want, md)
		}
	}
}

// A fork's quote cards point at the fork's own copies of the messages they quoted.
func TestForkPointsQuotesAtItsOwnMessages(t *testing.T) {
	agent := newTurnScript()
	c := newControlServer(t, agent)
	stream := c.stream()
	c.send("first")
	stream.next("done")
	reply := c.messages()[1]
	c.must(http.StatusAccepted, "POST", c.path("/messages"), map[string]any{
		"prompt":     "more on this",
		"quotes":     []map[string]any{{"text": reply.Content, "sourceMessageId": reply.ID, "sourceKind": "answer"}, {"text": "elsewhere", "sourceMessageId": "cmsg-other"}},
		"background": true,
	}, nil)
	stream.next("done")

	var out struct {
		Messages []model.Message `json:"messages"`
	}
	c.must(http.StatusCreated, "POST", c.path("/fork"), map[string]any{}, &out)
	if len(out.Messages) != 4 {
		t.Fatalf("the fork copies the conversation, got %d messages", len(out.Messages))
	}
	quotes := out.Messages[2].Blocks
	if len(quotes) != 2 || quotes[0].SourceMessageID != out.Messages[1].ID || quotes[0].SourceMessageID == reply.ID || quotes[1].SourceMessageID != "cmsg-other" {
		t.Fatalf("the fork's quote must point at its copy of the reply, got %+v", quotes)
	}
	if src := c.messages()[2].Blocks; src[0].SourceMessageID != reply.ID {
		t.Fatalf("forking must not change the source thread's quotes, got %+v", src)
	}

	blocks := []model.TurnBlock{{Kind: model.BlockUserInput, Quotes: quoteBlocks([]model.QuoteInput{{Text: "x", SourceMessageID: "old"}})}}
	forked := forkedQuoteBlocks(blocks, map[string]string{"old": "new"})
	if forked[0].Quotes[0].SourceMessageID != "new" || blocks[0].Quotes[0].SourceMessageID != "old" {
		t.Fatalf("steered quotes must point at the fork's copy without changing the source, got %+v / %+v", forked, blocks)
	}
}
