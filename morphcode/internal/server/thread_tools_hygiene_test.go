package server

import (
	"context"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestTurnThreadOpsListOmitsCurrentThreadByDefault(t *testing.T) {
	f := newThreadToolsFixture(t)

	all, err := f.ops.List(context.Background(), agent.ThreadListInput{Limit: agent.DefaultThreadListLimit})
	if err != nil {
		t.Fatalf("list: %v", err)
	}
	mustContain(t, all,
		"Current thread: "+f.current.ID,
		"already in context; omitted from list",
		"- "+f.serp.ID,
		"- "+f.other.ID,
	)
	mustNotContain(t, all, "- "+f.current.ID)

	// Marking the current thread running and filtering status=running must not return a row for self.
	if _, err := f.h.st.MarkThread(f.current.ID, func(th *model.Thread) { th.Status = model.ThreadRunning }); err != nil {
		t.Fatal(err)
	}
	running, err := f.ops.List(context.Background(), agent.ThreadListInput{Status: string(model.ThreadRunning), Limit: agent.DefaultThreadListLimit})
	if err != nil {
		t.Fatalf("list running: %v", err)
	}
	mustContain(t, running, "No other threads match", "Current thread: "+f.current.ID)
	mustNotContain(t, running, "- "+f.current.ID)

	// Explicit query matching the current thread still returns it as a row.
	queried, err := f.ops.List(context.Background(), agent.ThreadListInput{Query: "지금 채팅", Limit: agent.DefaultThreadListLimit})
	if err != nil {
		t.Fatalf("list query self: %v", err)
	}
	mustContain(t, queried, "- "+f.current.ID, "this thread")
	mustNotContain(t, queried, "omitted from list")
}

func TestTurnThreadOpsReadShortCircuitsCurrentThreadDumpUnlessFiltered(t *testing.T) {
	f := newThreadToolsFixture(t)

	bigBody := "BIG_CURRENT_TRANSCRIPT_PAYLOAD " + strings.Repeat("x", 6000)
	var selfMsgIDs []string
	for _, m := range []model.Message{
		{ThreadID: f.current.ID, Role: "user", Content: "이전 논의 COMPACT_ANCHOR_ONE " + bigBody},
		{ThreadID: f.current.ID, Role: "assistant", Content: "답변 기록 " + bigBody},
		{ThreadID: f.current.ID, Role: "user", Content: "후속 질문 " + bigBody},
	} {
		stored, err := f.h.st.AppendMessage(m)
		if err != nil {
			t.Fatal(err)
		}
		selfMsgIDs = append(selfMsgIDs, stored.ID)
	}

	// Unfiltered self-read must return a concise hint instead of dumping transcript bytes.
	plain := f.read(t, agent.ThreadReadInput{ThreadID: f.current.ID})
	mustContain(t, plain, f.current.ID, "already the current thread", "query", "before", "message_id")
	mustNotContain(t, plain, "BIG_CURRENT_TRANSCRIPT_PAYLOAD")
	if len(plain) > 512 {
		t.Fatalf("expected concise self-read response, got %d bytes:\n%s", len(plain), plain)
	}

	// Explicit query on current thread must still search stored messages.
	byQuery := f.read(t, agent.ThreadReadInput{ThreadID: f.current.ID, Query: "COMPACT_ANCHOR_ONE"})
	mustContain(t, byQuery, selfMsgIDs[0], "COMPACT_ANCHOR_ONE")

	// Explicit before cursor on current thread must still page older history.
	byBefore := f.read(t, agent.ThreadReadInput{ThreadID: f.current.ID, Before: selfMsgIDs[2], Limit: 2})
	mustContain(t, byBefore, selfMsgIDs[0], selfMsgIDs[1])
	mustNotContain(t, byBefore, selfMsgIDs[2])

	// Explicit message_id on current thread must still return the full message.
	byID := f.read(t, agent.ThreadReadInput{ThreadID: f.current.ID, MessageID: selfMsgIDs[0]})
	mustContain(t, byID, selfMsgIDs[0], "COMPACT_ANCHOR_ONE", "BIG_CURRENT_TRANSCRIPT_PAYLOAD")
}
