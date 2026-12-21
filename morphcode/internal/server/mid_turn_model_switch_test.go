package server

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/agent"
	"github.com/anymorph-ai/morph-code/morphcode/internal/harness"
	"github.com/anymorph-ai/morph-code/morphcode/internal/i18n"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/router"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

type switchTestAdapter struct {
	mu          sync.Mutex
	calls       []harness.TurnRequest
	steered     []string
	held        int
	release     chan struct{}
	onStart     func(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc)
	canSteer    bool
	cancelGate  chan struct{} // optional gate before returning after ctx.Done()
	cancelHit   chan struct{}
	returnModel string
}

func newSwitchTestAdapter(canSteer bool) *switchTestAdapter {
	return &switchTestAdapter{
		release:  make(chan struct{}, 4),
		canSteer: canSteer,
	}
}

func (a *switchTestAdapter) RunTurn(ctx context.Context, req harness.TurnRequest, emit harness.EmitFunc) (*harness.TurnResult, error) {
	a.mu.Lock()
	a.calls = append(a.calls, req)
	wait := a.held > 0
	if wait {
		a.held--
	}
	onStart := a.onStart
	cancelGate := a.cancelGate
	cancelHit := a.cancelHit
	retModel := a.returnModel
	a.mu.Unlock()

	if onStart != nil {
		onStart(ctx, req, emit)
	}
	if wait {
		select {
		case <-a.release:
		case <-ctx.Done():
			if cancelHit != nil {
				select {
				case cancelHit <- struct{}{}:
				default:
				}
			}
			if cancelGate != nil {
				<-cancelGate
			}
			return nil, ctx.Err()
		}
	}
	answer := "done-by:" + req.ModelID
	emit(model.StreamEvent{Type: "text_end", ThreadID: req.ThreadID})
	emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: answer})
	actual := req.ModelID
	if retModel != "" {
		actual = retModel
	}
	return &harness.TurnResult{ResponseText: answer, ActualModelID: actual}, nil
}

func (a *switchTestAdapter) Steer(_ context.Context, _ harness.TurnRequest, prompt string, _ []model.ImageInput) error {
	if !a.canSteer {
		return harness.ErrSteerUnsupported
	}
	a.mu.Lock()
	a.steered = append(a.steered, prompt)
	a.mu.Unlock()
	return nil
}

func (a *switchTestAdapter) Close() error { return nil }

func (a *switchTestAdapter) waitCall(t *testing.T, n int) harness.TurnRequest {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		a.mu.Lock()
		if len(a.calls) >= n {
			req := a.calls[n-1]
			a.mu.Unlock()
			return req
		}
		a.mu.Unlock()
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("adapter never received call %d", n)
	return harness.TurnRequest{}
}

type switchHarness struct {
	t        *testing.T
	srv      *Server
	pool     *router.ProviderStore
	threadID string
	deepseek *switchTestAdapter
	agy      *switchTestAdapter
	claude   *switchTestAdapter
}

func newSwitchHarness(t *testing.T, initialModel string, registerAgy bool) *switchHarness {
	t.Helper()
	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()

	if registerAgy {
	}

	ds := newSwitchTestAdapter(true)
	agy := newSwitchTestAdapter(false)
	cl := newSwitchTestAdapter(true)

	adapters := map[model.Provider]harness.Adapter{
		model.ProviderDeepSeek: ds,
		model.ProviderClaude:   cl,
	}
	nativeAdapters := map[model.Provider]harness.Adapter{}
	if registerAgy {
		adapters[model.ProviderAgy] = agy
		nativeAdapters[model.ProviderAgy] = agy
	}
	orch := &harness.Orchestrator{
		Providers:         pool,
		Adapters:          adapters,
		NativeCLIAdapters: nativeAdapters,
	}
	srv := New(st, pool, Options{
		DataRoot:     dataRoot,
		Orchestrator: orch,
	})

	proj, err := st.CreateProject(model.Project{
		MemberID:      "aaron",
		Name:          "switch-proj",
		WorkspacePath: workspace,
		DefaultModel:  initialModel,
	})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{
		ProjectID:       proj.ID,
		MemberID:        "aaron",
		Title:           "switch-thread",
		Model:           initialModel,
		ReasoningEffort: model.EffortMedium,
	})
	if err != nil {
		t.Fatal(err)
	}
	return &switchHarness{
		t:        t,
		srv:      srv,
		pool:     pool,
		threadID: th.ID,
		deepseek: ds,
		agy:      agy,
		claude:   cl,
	}
}

func (h *switchHarness) do(method, suffix string, body any) (int, []byte) {
	h.t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			h.t.Fatal(err)
		}
	}
	req := httptest.NewRequest(method, "/v1/code/threads/"+h.threadID+suffix, &buf)
	req.RemoteAddr = "127.0.0.1:1234"
	req.Header.Set("X-Morph-Member", "aaron")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	rec := httptest.NewRecorder()
	h.srv.Handler().ServeHTTP(rec, req)
	return rec.Code, rec.Body.Bytes()
}

func (h *switchHarness) waitIdle() []model.Message {
	h.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		code, raw := h.do("GET", "/messages", nil)
		if code != http.StatusOK {
			h.t.Fatalf("GET /messages status=%d body=%s", code, raw)
		}
		var out struct {
			Thread   model.Thread    `json:"thread"`
			Messages []model.Message `json:"messages"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			h.t.Fatal(err)
		}
		if out.Thread.Status == model.ThreadIdle {
			return out.Messages
		}
		time.Sleep(15 * time.Millisecond)
	}
	h.t.Fatal("thread never reached idle")
	return nil
}

func TestMidTurnSwitchModelEndpointCrossEngineHandoff(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	h.deepseek.held = 1
	h.deepseek.onStart = func(_ context.Context, req harness.TurnRequest, emit harness.EmitFunc) {
		emit(model.StreamEvent{
			Type:     "tool_call",
			ThreadID: req.ThreadID,
			Block: &model.TurnBlock{
				ID:       "tc-1",
				Kind:     model.BlockToolCall,
				ToolKind: model.ToolKindWeb,
				ToolName: "web_search",
				Title:    "LTE cell IP allocation",
				Status:   "ok",
				Stdout:   "PGW allocates IP per PDN session",
			},
		})
		emit(model.StreamEvent{Type: "delta", ThreadID: req.ThreadID, Delta: "DeepSeek initial finding"})
	}

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "LTE 셀 IP 할당 구조 조사해줘",
		"model":      "deepseek/deepseek-v4.1-flash-eco",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	code, raw = h.do("POST", "/switch-model", map[string]any{
		"model":           "agy/gemini-4-neon-medium",
		"reasoningEffort": "high",
	})
	if code != http.StatusOK {
		t.Fatalf("switch-model: status=%d body=%s", code, raw)
	}
	var swResp struct {
		Switched bool         `json:"switched"`
		Running  bool         `json:"running"`
		Thread   model.Thread `json:"thread"`
	}
	if err := json.Unmarshal(raw, &swResp); err != nil {
		t.Fatal(err)
	}
	if !swResp.Switched || !swResp.Running {
		t.Fatalf("expected switched=true running=true, got %+v", swResp)
	}
	if swResp.Thread.Model != "agy/gemini-4-neon-medium" || swResp.Thread.ReasoningEffort != model.EffortHigh {
		t.Fatalf("unexpected thread after switch: %+v", swResp.Thread)
	}

	agyReq := h.agy.waitCall(t, 1)
	if agyReq.ModelID != "agy/gemini-4-neon-medium" || agyReq.ReasoningEffort != model.EffortHigh {
		t.Fatalf("unexpected agy req model/effort: %s / %s", agyReq.ModelID, agyReq.ReasoningEffort)
	}
	if !strings.Contains(agyReq.Prompt, "LTE cell IP allocation") || !strings.Contains(agyReq.Prompt, "DeepSeek initial finding") {
		t.Fatalf("expected handoff summary in agy prompt, got:\n%s", agyReq.Prompt)
	}

	msgs := h.waitIdle()
	last := msgs[len(msgs)-1]
	if last.Role != "assistant" || last.Provider != model.ProviderAgy {
		t.Fatalf("expected final reply from agy, got role=%s provider=%s", last.Role, last.Provider)
	}
	foundSwitch := false
	for _, blk := range last.Blocks {
		if blk.Kind == model.BlockModelSwitch && blk.ModelSwitch != nil {
			foundSwitch = true
			if blk.ModelSwitch.FromModel != "deepseek/deepseek-v4.1-flash-eco" || blk.ModelSwitch.ToModel != "agy/gemini-4-neon-medium" {
				t.Fatalf("unexpected model_switch meta: %+v", blk.ModelSwitch)
			}
		}
	}
	if !foundSwitch {
		t.Fatalf("expected BlockModelSwitch in final blocks: %+v", last.Blocks)
	}
}

func TestMidTurnSteerWithNewModelBypassesLiveSteerAndHandsOff(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	h.deepseek.held = 1
	h.deepseek.onStart = func(_ context.Context, req harness.TurnRequest, emit harness.EmitFunc) {
		emit(model.StreamEvent{
			Type:     "tool_call",
			ThreadID: req.ThreadID,
			Block: &model.TurnBlock{
				ID:       "tc-read",
				Kind:     model.BlockToolCall,
				ToolKind: model.ToolKindRead,
				ToolName: "read_file",
				Title:    "read docs/spec.md",
				Status:   "ok",
			},
		})
	}

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "통신 3사 LTE 구조 조사해줘",
		"model":      "deepseek/deepseek-v4.1-flash-eco",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	code, raw = h.do("POST", "/steer", map[string]any{
		"prompt":          "조사좀 더 깊게 해줘",
		"model":           "agy/gemini-4-neon-medium",
		"reasoningEffort": "high",
	})
	if code != http.StatusOK {
		t.Fatalf("steer with model switch: status=%d body=%s", code, raw)
	}
	var steerResp struct {
		Steered  bool `json:"steered"`
		Switched bool `json:"switched"`
	}
	if err := json.Unmarshal(raw, &steerResp); err != nil {
		t.Fatal(err)
	}
	if !steerResp.Steered || !steerResp.Switched {
		t.Fatalf("expected steered=true switched=true, got %+v", steerResp)
	}

	agyReq := h.agy.waitCall(t, 1)
	h.deepseek.mu.Lock()
	dsSteered := append([]string(nil), h.deepseek.steered...)
	h.deepseek.mu.Unlock()
	if len(dsSteered) != 0 {
		t.Fatalf("deepseek live Steer must be bypassed when switching model, got %v", dsSteered)
	}
	if !strings.Contains(agyReq.Prompt, "read docs/spec.md") {
		t.Fatalf("expected handoff tool summary in agy prompt, got:\n%s", agyReq.Prompt)
	}
	if strings.Count(agyReq.Prompt, "조사좀 더 깊게 해줘") != 1 {
		t.Fatalf("expected steered prompt exactly once (no duplication in handoff summary), got:\n%s", agyReq.Prompt)
	}

	msgs := h.waitIdle()
	last := msgs[len(msgs)-1]
	switchIdx, userIdx := -1, -1
	for i, blk := range last.Blocks {
		if blk.Kind == model.BlockModelSwitch && switchIdx < 0 {
			switchIdx = i
		}
		if blk.Kind == model.BlockUserInput && strings.Contains(blk.Content, "조사좀 더 깊게 해줘") {
			userIdx = i
		}
	}
	if switchIdx < 0 || userIdx < 0 || switchIdx >= userIdx {
		t.Fatalf("expected model_switch block before user_input block, switchIdx=%d userIdx=%d blocks=%+v", switchIdx, userIdx, last.Blocks)
	}
}

func TestMidTurnSwitchRejectsUnavailableTargetWithoutInterruptingRunningTurn(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", false) // no agy account registered
	h.deepseek.held = 1

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "계속 실행",
		"model":      "deepseek/deepseek-v4.1-flash-eco",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	// Switch via /switch-model fails 422 without stopping DeepSeek.
	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "agy/gemini-4-neon-medium"})
	if code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 for unavailable agy, got status=%d body=%s", code, raw)
	}
	// Switch via /steer also fails 422 without stopping DeepSeek.
	code, raw = h.do("POST", "/steer", map[string]any{"prompt": "전환해줘", "model": "agy/gemini-4-neon-medium"})
	if code != http.StatusUnprocessableEntity {
		t.Fatalf("expected 422 for steer to unavailable agy, got status=%d body=%s", code, raw)
	}

	// Release the still-running DeepSeek call and confirm it finishes cleanly.
	h.deepseek.release <- struct{}{}
	msgs := h.waitIdle()
	last := msgs[len(msgs)-1]
	if last.Provider != model.ProviderDeepSeek || !strings.Contains(last.Content, "deepseek/deepseek-v4.1-flash-eco") {
		t.Fatalf("expected original deepseek turn to complete untouched, got provider=%s content=%q", last.Provider, last.Content)
	}
}

func TestMidTurnSwitchCoalescesRapidConsecutiveSwitches(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	h.deepseek.held = 1
	h.deepseek.cancelHit = make(chan struct{}, 1)
	h.deepseek.cancelGate = make(chan struct{})

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "빠른 연속 전환 테스트",
		"model":      "deepseek/deepseek-v4.1-flash-eco",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	// Switch 1: DeepSeek -> Claude (blocks in cancelGate before DeepSeek unwinds).
	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "claude/claude-opus-5-5"})
	if code != http.StatusOK {
		t.Fatalf("first switch: status=%d body=%s", code, raw)
	}
	<-h.deepseek.cancelHit

	// Switch 2 while DeepSeek is still unwinding: Claude -> Neon (coalesces into DeepSeek -> Neon).
	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "agy/gemini-4-neon-medium"})
	if code != http.StatusOK {
		t.Fatalf("second switch: status=%d body=%s", code, raw)
	}
	close(h.deepseek.cancelGate)

	h.agy.waitCall(t, 1)
	msgs := h.waitIdle()

	h.claude.mu.Lock()
	claudeCalls := len(h.claude.calls)
	h.claude.mu.Unlock()
	if claudeCalls != 0 {
		t.Fatalf("expected coalesced intermediate Claude switch to be skipped, got %d calls", claudeCalls)
	}

	last := msgs[len(msgs)-1]
	var switches []model.TurnBlock
	for _, blk := range last.Blocks {
		if blk.Kind == model.BlockModelSwitch {
			switches = append(switches, blk)
		}
	}
	if len(switches) != 1 {
		t.Fatalf("expected exactly 1 coalesced model_switch block, got %d: %+v", len(switches), switches)
	}
	if switches[0].ModelSwitch.FromModel != "deepseek/deepseek-v4.1-flash-eco" || switches[0].ModelSwitch.ToModel != "agy/gemini-4-neon-medium" {
		t.Fatalf("unexpected coalesced switch meta: %+v", switches[0].ModelSwitch)
	}
}

func TestMidTurnSwitchWhileAwaitingApprovalCancelsCardAndContinues(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	aprStarted := make(chan struct{}, 1)
	h.deepseek.onStart = func(ctx context.Context, req harness.TurnRequest, _ harness.EmitFunc) {
		aprStarted <- struct{}{}
		_, _ = req.ApprovalHandler(ctx, harness.ToolApprovalRequest{
			ThreadID:   req.ThreadID,
			ProjectID:  req.ProjectID,
			MemberID:   req.MemberID,
			ActionKind: "tool_command",
			ToolName:   "bash",
			Title:      "run ls",
			Summary:    "ls -la",
		})
	}
	h.deepseek.held = 1

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "승인 대기 중 전환",
		"model":      "deepseek/deepseek-v4.1-flash-eco",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	<-aprStarted
	// Wait until approval is recorded as pending.
	deadline := time.Now().Add(3 * time.Second)
	for time.Now().Before(deadline) {
		if len(h.srv.store.ListApprovals("aaron", true)) > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "agy/gemini-4-neon-medium"})
	if code != http.StatusOK {
		t.Fatalf("switch-model during approval: status=%d body=%s", code, raw)
	}

	h.agy.waitCall(t, 1)
	msgs := h.waitIdle()
	if pending := h.srv.store.ListApprovals("aaron", true); len(pending) != 0 {
		t.Fatalf("expected pending approvals to be cleared on switch, got %+v", pending)
	}
	last := msgs[len(msgs)-1]
	if last.Provider != model.ProviderAgy {
		t.Fatalf("expected agy to complete turn after approval cancel, got provider=%s", last.Provider)
	}
}

func TestSteerWithSameModelFamilyDoesNotTriggerSwitch(t *testing.T) {
	h := newSwitchHarness(t, "agy/gemini-4-neon-high", true)
	// Make agy support steer in this test to verify live Steer is still called when family+effort match.
	h.agy.canSteer = true
	h.agy.held = 1

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":          "초기 작업",
		"model":           "agy/gemini-4-neon-high",
		"reasoningEffort": "high",
		"background":      true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.agy.waitCall(t, 1)

	// Composer sends deduplicated menu id agy/gemini-4-neon-medium with same effort=high.
	code, raw = h.do("POST", "/steer", map[string]any{
		"prompt":          "간결하게 써줘",
		"model":           "agy/gemini-4-neon-medium",
		"reasoningEffort": "high",
	})
	if code != http.StatusOK {
		t.Fatalf("steer same model family: status=%d body=%s", code, raw)
	}
	var steerResp struct {
		Steered  bool `json:"steered"`
		Switched bool `json:"switched"`
	}
	if err := json.Unmarshal(raw, &steerResp); err != nil {
		t.Fatal(err)
	}
	if !steerResp.Steered || steerResp.Switched {
		t.Fatalf("expected steered=true switched=false for same model family, got %+v", steerResp)
	}

	h.agy.release <- struct{}{}
	_ = h.waitIdle()

	h.agy.mu.Lock()
	defer h.agy.mu.Unlock()
	if len(h.agy.calls) != 1 || len(h.agy.steered) != 1 {
		t.Fatalf("expected 1 call + 1 live steer, got calls=%d steered=%d", len(h.agy.calls), len(h.agy.steered))
	}
}

func TestSwitchModelOnIdleThreadPersistsSettings(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	code, raw := h.do("POST", "/switch-model", map[string]any{
		"model":           "agy/gemini-4-neon-medium",
		"reasoningEffort": "xhigh",
	})
	if code != http.StatusOK {
		t.Fatalf("idle switch-model: status=%d body=%s", code, raw)
	}
	var out struct {
		Switched bool         `json:"switched"`
		Running  bool         `json:"running"`
		Thread   model.Thread `json:"thread"`
	}
	if err := json.Unmarshal(raw, &out); err != nil {
		t.Fatal(err)
	}
	if out.Switched || out.Running {
		t.Fatalf("expected switched=false running=false on idle thread, got %+v", out)
	}
	if out.Thread.Model != "agy/gemini-4-neon-medium" || out.Thread.ReasoningEffort != model.EffortXHigh {
		t.Fatalf("expected persisted model/effort on idle thread, got %+v", out.Thread)
	}
}

func saveTestImageArtifact(t *testing.T, srv *Server, projectID, threadID, name string, payload []byte) model.Artifact {
	t.Helper()
	dir := t.TempDir()
	p := filepath.Join(dir, name)
	if err := os.WriteFile(p, payload, 0o600); err != nil {
		t.Fatal(err)
	}
	art, err := srv.store.SaveArtifact(model.Artifact{
		ProjectID: projectID,
		ThreadID:  threadID,
		MemberID:  "aaron",
		Name:      name,
		Kind:      "image",
		MimeType:  "image/png",
		SizeBytes: int64(len(payload)),
		FilePath:  p,
	})
	if err != nil {
		t.Fatal(err)
	}
	return art
}

func TestMidTurnSwitchToAgyPreservesPromptAndSteeredImages(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	h.deepseek.held = 1

	th, err := h.srv.store.GetThread(h.threadID)
	if err != nil {
		t.Fatal(err)
	}
	art1 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "initial.png", []byte("png-initial"))
	art2 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "steered.png", []byte("png-steered"))
	inlineB64 := base64.StdEncoding.EncodeToString([]byte("png-inline"))

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt": "이 사진들 확인해줘",
		"model":  "deepseek/deepseek-v4.1-flash-eco",
		"images": []map[string]any{
			{"id": art1.ID, "name": art1.Name, "mimeType": art1.MimeType, "path": art1.FilePath},
			{"name": "inline.png", "mimeType": "image/png", "dataBase64": inlineB64},
		},
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	// Live-steer another image into DeepSeek before switching models.
	code, raw = h.do("POST", "/steer", map[string]any{
		"prompt": "이 사진도 같이 봐줘",
		"images": []map[string]any{
			{"id": art2.ID, "name": art2.Name, "mimeType": art2.MimeType, "path": art2.FilePath},
		},
	})
	if code != http.StatusOK {
		t.Fatalf("live steer image: status=%d body=%s", code, raw)
	}

	code, raw = h.do("POST", "/switch-model", map[string]any{
		"model":           "agy/gemini-4-neon-medium",
		"reasoningEffort": "high",
	})
	if code != http.StatusOK {
		t.Fatalf("switch-model: status=%d body=%s", code, raw)
	}

	agyReq := h.agy.waitCall(t, 1)
	if len(agyReq.Images) != 3 {
		t.Fatalf("expected initial, inline, and steered images handed off to agy, got %d: %+v", len(agyReq.Images), agyReq.Images)
	}
	if agyReq.Images[0].Path != art1.FilePath || agyReq.Images[1].DataBase64 != inlineB64 || agyReq.Images[2].Path != art2.FilePath {
		t.Fatalf("unexpected image order/content handed off to agy: %+v", agyReq.Images)
	}
	if !strings.Contains(agyReq.HistorySummary, "initial.png") {
		t.Fatalf("expected HistorySummary to mention initial image, got %q", agyReq.HistorySummary)
	}
	_ = h.waitIdle()
}

func TestMidTurnSteerWithNewModelToAgyKeepsOriginalAndSteerImages(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	h.deepseek.held = 1

	th, err := h.srv.store.GetThread(h.threadID)
	if err != nil {
		t.Fatal(err)
	}
	art1 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "orig.png", []byte("png-orig"))
	art2 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "followup.png", []byte("png-followup"))

	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt": "원본 사진 분석해줘",
		"model":  "deepseek/deepseek-v4.1-flash-eco",
		"images": []map[string]any{
			{"id": art1.ID, "name": art1.Name, "mimeType": art1.MimeType, "path": art1.FilePath},
		},
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)

	code, raw = h.do("POST", "/steer", map[string]any{
		"prompt": "새 사진이랑 비교해줘",
		"model":  "agy/gemini-4-neon-medium",
		"images": []map[string]any{
			{"id": art2.ID, "name": art2.Name, "mimeType": art2.MimeType, "path": art2.FilePath},
		},
	})
	if code != http.StatusOK {
		t.Fatalf("steer with switch: status=%d body=%s", code, raw)
	}

	agyReq := h.agy.waitCall(t, 1)
	if len(agyReq.Images) != 2 {
		t.Fatalf("expected both original and steered images on agy handoff, got %d: %+v", len(agyReq.Images), agyReq.Images)
	}
	if agyReq.Images[0].Path != art1.FilePath || agyReq.Images[1].Path != art2.FilePath {
		t.Fatalf("unexpected images on agy handoff: %+v", agyReq.Images)
	}
	_ = h.waitIdle()
}

func TestHistorySummaryAndDeltaSummaryPreserveImageOnlyMessages(t *testing.T) {
	imgBlock := model.TurnBlock{
		Kind:         model.BlockArtifact,
		ArtifactKind: "image",
		Title:        "error-screen.png",
		ArtifactID:   "art-img-1",
		FilePath:     "/tmp/error-screen.png",
		MimeType:     "image/png",
	}
	msgs := []model.Message{
		{Role: "user", Content: "첫 질문", Model: "agy/gemini-4-neon-medium"},
		{Role: "assistant", Content: "첫 답변", Provider: model.ProviderAgy},
		{Role: "user", Content: "", Blocks: []model.TurnBlock{imgBlock}, Model: "claude/claude-opus-5-5"},
		{Role: "assistant", Content: "이미지 확인했습니다.", Provider: model.ProviderClaude},
	}

	histKO := historySummaryCtx(i18n.WithLang(context.Background(), i18n.LangKO), msgs)
	if !strings.Contains(histKO, "error-screen.png") {
		t.Fatalf("expected Korean historySummary to preserve image-only user turn, got:\n%s", histKO)
	}
	histEN := historySummaryCtx(i18n.WithLang(context.Background(), i18n.LangEN), msgs)
	if !strings.Contains(histEN, "[Attached image: error-screen.png]") {
		t.Fatalf("expected English historySummary to preserve image-only user turn, got:\n%s", histEN)
	}
	delta := providerSwitchDeltaSummaryCtx(i18n.WithLang(context.Background(), i18n.LangKO), msgs, model.ProviderAgy)
	if !strings.Contains(delta, "error-screen.png") {
		t.Fatalf("expected providerSwitchDeltaSummary to preserve image-only user turn, got:\n%s", delta)
	}
}

func TestTurnToTurnSwitchToAgyCarriesEarlierTurnImagesInHistory(t *testing.T) {
	h := newSwitchHarness(t, "deepseek/deepseek-v4.1-flash-eco", true)
	th, err := h.srv.store.GetThread(h.threadID)
	if err != nil {
		t.Fatal(err)
	}
	art1 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "turn1.png", []byte("png-turn1"))

	// Turn 1: image-only prompt on DeepSeek.
	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt": "",
		"model":  "deepseek/deepseek-v4.1-flash-eco",
		"images": []map[string]any{
			{"id": art1.ID, "name": art1.Name, "mimeType": art1.MimeType, "path": art1.FilePath},
		},
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("turn 1: status=%d body=%s", code, raw)
	}
	h.deepseek.waitCall(t, 1)
	_ = h.waitIdle()

	// Turn 2: switch to agy with text only — must receive turn 1's image in HistoryImages and HistorySummary.
	code, raw = h.do("POST", "/messages", map[string]any{
		"prompt":     "위 사진 다시 분석해줘",
		"model":      "agy/gemini-4-neon-medium",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("turn 2: status=%d body=%s", code, raw)
	}
	agyReq := h.agy.waitCall(t, 1)
	if len(agyReq.HistoryImages) != 1 || agyReq.HistoryImages[0].Path != art1.FilePath {
		t.Fatalf("expected turn 1 image in agy HistoryImages, got %+v", agyReq.HistoryImages)
	}
	if !strings.Contains(agyReq.HistorySummary, "turn1.png") {
		t.Fatalf("expected turn 1 image reference in HistorySummary, got %q", agyReq.HistorySummary)
	}
	_ = h.waitIdle()
}

func TestTurnToTurnRoundTripToAgyCarriesCrossEngineDeltaImages(t *testing.T) {
	h := newSwitchHarness(t, "agy/gemini-4-neon-medium", true)
	th, err := h.srv.store.GetThread(h.threadID)
	if err != nil {
		t.Fatal(err)
	}
	art2 := saveTestImageArtifact(t, h.srv, th.ProjectID, h.threadID, "claude-turn.png", []byte("png-claude"))

	// Turn 1 on agy.
	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt":     "첫 턴 agy",
		"model":      "agy/gemini-4-neon-medium",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("turn 1: status=%d body=%s", code, raw)
	}
	h.agy.waitCall(t, 1)
	_ = h.waitIdle()

	// Turn 2 on Claude with an attached photo.
	code, raw = h.do("POST", "/messages", map[string]any{
		"prompt": "이 사진 봐줘",
		"model":  "claude/claude-opus-5-5",
		"images": []map[string]any{
			{"id": art2.ID, "name": art2.Name, "mimeType": art2.MimeType, "path": art2.FilePath},
		},
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("turn 2: status=%d body=%s", code, raw)
	}
	h.claude.waitCall(t, 1)
	_ = h.waitIdle()

	// Turn 3 switches back to agy (reuses agy session): must carry Claude turn's photo in req.Images and delta text.
	code, raw = h.do("POST", "/messages", map[string]any{
		"prompt":     "방금 준 사진 다시 봐줘",
		"model":      "agy/gemini-4-neon-medium",
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("turn 3: status=%d body=%s", code, raw)
	}
	agyReq := h.agy.waitCall(t, 2)
	if len(agyReq.Images) != 1 || agyReq.Images[0].Path != art2.FilePath {
		t.Fatalf("expected cross-engine delta image in agy Images on A->B->A switch, got %+v", agyReq.Images)
	}
	if !strings.Contains(agyReq.Prompt, "claude-turn.png") {
		t.Fatalf("expected delta summary to mention claude-turn.png, got %q", agyReq.Prompt)
	}
	_ = h.waitIdle()
}

func TestMidTurnSwitchWithinSameNativeSessionAndDoubleSwitchToAgy(t *testing.T) {
	dataRoot := t.TempDir()
	workspace := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.json"))
	if err != nil {
		t.Fatal(err)
	}
	pool := router.NewProviderStore()

	native := harness.NewNativeAdapter()
	dsStarted := make(chan struct{}, 1)
	claudeStarted := make(chan struct{}, 1)
	var mu sync.Mutex
	var claudeImageCount int
	native.StreamOverride = func(ctx context.Context, req agent.LLMRequest, _ agent.StreamCallbacks) (*agent.LLMResponse, error) {
		switch req.Provider {
		case model.ProviderDeepSeek:
			select {
			case dsStarted <- struct{}{}:
			default:
			}
			<-ctx.Done()
			return nil, ctx.Err()
		case model.ProviderClaude:
			count := 0
			for _, m := range req.Messages {
				for _, b := range m.Content {
					if b.Type == agent.BlockImage {
						count++
					}
				}
			}
			mu.Lock()
			claudeImageCount = count
			mu.Unlock()
			select {
			case claudeStarted <- struct{}{}:
			default:
			}
			<-ctx.Done()
			return nil, ctx.Err()
		default:
			return &agent.LLMResponse{
				StopReason: agent.StopEndTurn,
				Message:    agent.Message{Role: agent.RoleAssistant, Content: []agent.ContentBlock{{Type: agent.BlockText, Text: "ok"}}},
			}, nil
		}
	}

	agy := newSwitchTestAdapter(false)
	orch := &harness.Orchestrator{
		Providers: pool,
		Adapters: map[model.Provider]harness.Adapter{
			model.ProviderDeepSeek: native,
			model.ProviderClaude:   native,
			model.ProviderAgy:      agy,
		},
		NativeCLIAdapters: map[model.Provider]harness.Adapter{
			model.ProviderAgy: agy,
		},
	}
	srv := New(st, pool, Options{DataRoot: dataRoot, Orchestrator: orch})
	proj, err := st.CreateProject(model.Project{
		MemberID:      "aaron",
		Name:          "native-double-switch",
		WorkspacePath: workspace,
		DefaultModel:  "deepseek/deepseek-v4.1-flash-eco",
	})
	if err != nil {
		t.Fatal(err)
	}
	th, err := st.CreateThread(model.Thread{
		ProjectID:       proj.ID,
		MemberID:        "aaron",
		Title:           "double-switch-thread",
		Model:           "deepseek/deepseek-v4.1-flash-eco",
		ReasoningEffort: model.EffortMedium,
	})
	if err != nil {
		t.Fatal(err)
	}
	h := &switchHarness{t: t, srv: srv, pool: pool, threadID: th.ID, agy: agy}

	art1 := saveTestImageArtifact(t, srv, proj.ID, th.ID, "persist.png", []byte("png-persist"))
	code, raw := h.do("POST", "/messages", map[string]any{
		"prompt": "사진 분석 시작",
		"model":  "deepseek/deepseek-v4.1-flash-eco",
		"images": []map[string]any{
			{"id": art1.ID, "name": art1.Name, "mimeType": art1.MimeType, "path": art1.FilePath},
		},
		"background": true,
	})
	if code != http.StatusAccepted {
		t.Fatalf("start turn: status=%d body=%s", code, raw)
	}
	<-dsStarted

	// Switch 1: DeepSeek -> Claude (same NativeAdapter session): must NOT duplicate image in sess.Messages.
	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "claude/claude-opus-5-5"})
	if code != http.StatusOK {
		t.Fatalf("switch 1: status=%d body=%s", code, raw)
	}
	<-claudeStarted
	mu.Lock()
	gotClaudeImgs := claudeImageCount
	mu.Unlock()
	if gotClaudeImgs != 1 {
		t.Fatalf("expected exactly 1 image in shared NativeAdapter session after DeepSeek->Claude switch, got %d", gotClaudeImgs)
	}

	// Switch 2: Claude -> Agy (cross-engine): must STILL hand off original image even after Switch 1 cleared req.Images.
	code, raw = h.do("POST", "/switch-model", map[string]any{"model": "agy/gemini-4-neon-medium"})
	if code != http.StatusOK {
		t.Fatalf("switch 2: status=%d body=%s", code, raw)
	}
	agyReq := agy.waitCall(t, 1)
	if len(agyReq.Images) != 1 || agyReq.Images[0].Path != art1.FilePath {
		t.Fatalf("expected original image preserved across double switch to agy, got %+v", agyReq.Images)
	}
	_ = h.waitIdle()
}

func TestCollectMessageImagesCapsToMostRecent(t *testing.T) {
	h := newSwitchHarness(t, "agy/gemini-4-neon-medium", true)
	var msgs []model.Message
	for i := 0; i < 12; i++ {
		name := "img-" + string(rune('a'+i)) + ".png"
		msgs = append(msgs, model.Message{
			Role:    "user",
			Content: "turn",
			Blocks: []model.TurnBlock{{
				Kind:         model.BlockArtifact,
				ArtifactKind: "image",
				Title:        name,
				FilePath:     "/tmp/" + name,
				MimeType:     "image/png",
			}},
		})
	}
	got := h.srv.collectMessageImages(msgs, maxHistoryImages)
	if len(got) != maxHistoryImages {
		t.Fatalf("expected %d capped images, got %d", maxHistoryImages, len(got))
	}
	if got[0].Name != "img-e.png" || got[len(got)-1].Name != "img-l.png" {
		t.Fatalf("expected most recent %d images in chronological order, got first=%q last=%q", maxHistoryImages, got[0].Name, got[len(got)-1].Name)
	}
}
