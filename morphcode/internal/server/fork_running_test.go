package server

import (
	"net/http"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

type forkOut struct {
	Thread              model.Thread    `json:"thread"`
	Messages            []model.Message `json:"messages"`
	NativeFork          bool            `json:"nativeFork"`
	ExcludedRunningTurn bool            `json:"excludedRunningTurn"`
}

// startLongTurn runs "Run the long task" on the thread until the returned release is called, which waits for the
// turn to end.
func (e *sideChatEnv) startLongTurn(threadID string) (release func()) {
	e.t.Helper()
	done := make(chan struct{})
	go func() {
		defer close(done)
		e.send(threadID, "Run the long task")
	}()
	released := false
	release = func() {
		if released {
			return
		}
		released = true
		close(e.adapter.release)
		select {
		case <-done:
		case <-time.After(5 * time.Second):
			e.t.Fatal("the long turn never finished")
		}
	}
	// A failing check must not leave the turn holding the test server open.
	e.t.Cleanup(release)
	select {
	case <-e.adapter.started:
	case <-time.After(5 * time.Second):
		e.t.Fatal("the long turn never started")
	}
	return release
}

func (e *sideChatEnv) forkCount() int {
	e.adapter.mu.Lock()
	defer e.adapter.mu.Unlock()
	return len(e.adapter.forks)
}

func TestForkWhileTheThreadRunsLeavesTheRunningTurnOut(t *testing.T) {
	e := newSideChatEnv(t)
	src := e.newThread()
	e.send(src.ID, "Remember the codeword PINEAPPLE")
	release := e.startLongTurn(src.ID)

	msgs := e.st.ListMessages(src.ID)
	if len(msgs) != 3 || msgs[2].Role != "user" || msgs[2].Content != "Run the long task" {
		t.Fatalf("source messages = %+v, want the finished exchange and the running request", msgs)
	}
	firstRequest, firstAnswer, running := msgs[0], msgs[1], msgs[2]

	// The whole thread: the finished conversation, without the running request, in a session of its own.
	var whole forkOut
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{}, http.StatusCreated, &whole)
	if len(whole.Messages) != 2 || whole.Messages[0].Content != firstRequest.Content || whole.Messages[1].Content != firstAnswer.Content {
		t.Fatalf("fork of a running thread copied %+v, want only the finished exchange", whole.Messages)
	}
	if !whole.ExcludedRunningTurn || whole.NativeFork {
		t.Fatalf("fork of a running thread: excludedRunningTurn=%v nativeFork=%v", whole.ExcludedRunningTurn, whole.NativeFork)
	}
	if len(whole.Thread.ProviderSessions) != 0 || whole.Thread.Usage != nil || whole.Thread.Status == model.ThreadRunning {
		t.Fatalf("a fork of a running thread must not take the running session: %+v", whole.Thread)
	}
	if n := e.forkCount(); n != 0 {
		t.Fatalf("the running provider session was forked %d time(s)", n)
	}

	// The latest finished answer is the same point.
	var latest forkOut
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{"upToMessageId": firstAnswer.ID}, http.StatusCreated, &latest)
	if len(latest.Messages) != 2 || !latest.ExcludedRunningTurn || latest.NativeFork || e.forkCount() != 0 {
		t.Fatalf("fork at the latest answer: %d message(s) excludedRunningTurn=%v nativeFork=%v", len(latest.Messages), latest.ExcludedRunningTurn, latest.NativeFork)
	}

	// An earlier message forks as it always did.
	var earlier forkOut
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{"messageId": firstRequest.ID}, http.StatusCreated, &earlier)
	if len(earlier.Messages) != 1 || earlier.ExcludedRunningTurn {
		t.Fatalf("fork at an earlier message: %d message(s) excludedRunningTurn=%v", len(earlier.Messages), earlier.ExcludedRunningTurn)
	}

	// The running request is no point to fork at.
	var refused struct{ Error string }
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{"upToMessageId": running.ID}, http.StatusConflict, &refused)
	if refused.Error != "message_in_running_turn" {
		t.Fatalf("fork at the running request: error %q", refused.Error)
	}

	// The source thread keeps running untouched.
	if got := e.st.ListMessages(src.ID); len(got) != 3 {
		t.Fatalf("forking changed the source thread: %d message(s)", len(got))
	}

	// Once the turn ends, the whole thread forks with its session again.
	release()
	var after forkOut
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{}, http.StatusCreated, &after)
	if len(after.Messages) != 4 || !after.NativeFork || after.ExcludedRunningTurn {
		t.Fatalf("fork of the finished thread: %d message(s) nativeFork=%v excludedRunningTurn=%v", len(after.Messages), after.NativeFork, after.ExcludedRunningTurn)
	}
	if n := e.forkCount(); n != 1 {
		t.Fatalf("the finished thread's session was forked %d time(s), want 1", n)
	}
	if last := after.Messages[3]; last.Role != "assistant" || last.Content == "" {
		t.Fatalf("fork of the finished thread misses the long turn's answer: %+v", last)
	}
}

func TestForkOfAThreadRunningItsFirstRequestHasNothingToCopy(t *testing.T) {
	e := newSideChatEnv(t)
	src := e.newThread()
	e.startLongTurn(src.ID)

	var refused struct{ Error string }
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{}, http.StatusConflict, &refused)
	if refused.Error != "nothing_finished_to_fork" {
		t.Fatalf("fork of a thread running its first request: error %q", refused.Error)
	}
	var list struct{ Threads []model.Thread }
	e.call(http.MethodGet, "/v1/code/threads", nil, http.StatusOK, &list)
	if len(list.Threads) != 1 {
		t.Fatalf("a refused fork left %d thread(s), want only the source", len(list.Threads))
	}
}

// A turn the daemon's restart paused is still running: it resumes on the next start, so a fork leaves it out.
func TestForkLeavesATurnPausedForARestartOut(t *testing.T) {
	e := newSideChatEnv(t)
	src := e.newThread()
	e.send(src.ID, "Remember the codeword PINEAPPLE")
	if _, err := e.st.AppendMessage(model.Message{ThreadID: src.ID, Role: "user", Content: "Run the long task"}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.st.MarkThread(src.ID, func(th *model.Thread) {
		th.Status = model.ThreadRunning
		th.PausedTurn = &model.PausedTurnState{StartedAt: time.Now().UTC().Format(time.RFC3339)}
	}); err != nil {
		t.Fatal(err)
	}

	var out forkOut
	e.call(http.MethodPost, "/v1/code/threads/"+src.ID+"/fork", map[string]any{}, http.StatusCreated, &out)
	if len(out.Messages) != 2 || !out.ExcludedRunningTurn || out.NativeFork || e.forkCount() != 0 {
		t.Fatalf("fork of a paused thread: %d message(s) excludedRunningTurn=%v nativeFork=%v", len(out.Messages), out.ExcludedRunningTurn, out.NativeFork)
	}
}
