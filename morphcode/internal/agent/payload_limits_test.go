package agent

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/png"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"regexp"
	"strings"
	"sync/atomic"
	"testing"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func noisyPNGBase64(t *testing.T, w, h int, seed uint32) string {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for i := range img.Pix {
		seed = seed*1664525 + 1013904223
		img.Pix[i] = uint8(seed >> 24)
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}

func totalImageBase64Bytes(msgs []Message) int {
	total := 0
	for _, m := range msgs {
		for _, b := range m.Content {
			if b.Type == BlockImage {
				total += len(b.Data)
			}
		}
	}
	return total
}

func TestPrepareRequestImagesCapsTotalBytesInCacheStableBuckets(t *testing.T) {
	// Each 420x420 noisy PNG is roughly ~700 KB base64; 6 of them exceed a 2 MiB test budget.
	const budget = 2 * 1024 * 1024
	const bucket = 1 * 1024 * 1024

	makeSeq := func(n int) []Message {
		msgs := make([]Message, 0, n)
		for i := 0; i < n; i++ {
			msgs = append(msgs, Message{
				Role:       RoleToolResult,
				ToolCallID: "c",
				ToolName:   "read",
				Content: []ContentBlock{
					{Type: BlockText, Text: "slide"},
					{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 420, 420, uint32(i+1))},
				},
			})
		}
		return msgs
	}

	msgs4 := makeSeq(4) // ~2.8 MiB > 2 MiB budget -> over ~0.8 MiB -> dropTarget 1 MiB (drops 2 oldest)
	out4 := prepareRequestImagesWithBudget(msgs4, maxProviderImagesPerRequest, imageDropBatch, budget, bucket)
	if got := totalImageBase64Bytes(out4); got > budget {
		t.Fatalf("expected total image bytes <= %d, got %d", budget, got)
	}
	if out4[0].Content[1].Type != BlockText || !strings.Contains(out4[0].Content[1].Text, "image omitted") {
		t.Fatalf("expected oldest image dropped into text placeholder, got %+v", out4[0].Content[1])
	}
	if out4[len(out4)-1].Content[1].Type != BlockImage {
		t.Fatalf("expected newest image preserved")
	}
	// Original messages must never be mutated.
	if msgs4[0].Content[1].Type != BlockImage {
		t.Fatalf("input messages were mutated")
	}

	// Appending one tiny image within the same drop bucket must keep the exact same dropped prefix.
	msgs5 := append(append([]Message(nil), msgs4...), Message{
		Role:       RoleToolResult,
		ToolCallID: "c",
		ToolName:   "read",
		Content: []ContentBlock{
			{Type: BlockText, Text: "tiny"},
			{Type: BlockImage, MimeType: "image/png", Data: testPNGBase64(t, 8, 8)},
		},
	})
	out5 := prepareRequestImagesWithBudget(msgs5, maxProviderImagesPerRequest, imageDropBatch, budget, bucket)
	for i := 0; i < len(out4); i++ {
		if out5[i].Content[1].Type != out4[i].Content[1].Type {
			t.Fatalf("cache-stable prefix changed at index %d: before=%s after=%s", i, out4[i].Content[1].Type, out5[i].Content[1].Type)
		}
	}
}

func TestPrepareRequestImagesSqueezesSingleTurnOverTotalBudget(t *testing.T) {
	const budget = 1 * 1024 * 1024
	// 3 large noisy PNGs in a single user message (~2.1 MiB total > 1 MiB budget).
	msg := Message{
		Role: RoleUser,
		Content: []ContentBlock{
			{Type: BlockText, Text: "compare these slides"},
			{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 450, 450, 11)},
			{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 450, 450, 22)},
			{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 450, 450, 33)},
		},
	}
	out := prepareRequestImagesWithBudget([]Message{msg}, maxProviderImagesPerRequest, imageDropBatch, budget, 512*1024)
	if got := totalImageBase64Bytes(out); got > budget {
		t.Fatalf("single-turn images exceeded budget: got %d > %d", got, budget)
	}
	if countImages(out) == 0 {
		t.Fatalf("expected squeezed images to remain visible, got 0")
	}
}

func TestCapMCPToolTextSpillsOversizedOutputWithValidUTF8(t *testing.T) {
	// Multibyte Korean content exceeding 256 KB.
	big := strings.Repeat("가나다라마바사아자차카타파하0123456789\n", 12000)
	if len(big) <= maxMCPToolTextBytes {
		t.Fatalf("fixture too small: %d", len(big))
	}
	capped := capMCPToolText("querying", "get_task", big)
	if len(capped) > maxMCPToolTextBytes+1024 {
		t.Fatalf("expected capped MCP text near budget, got %d bytes", len(capped))
	}
	if !utf8.ValidString(capped) {
		t.Fatalf("capped MCP text split a multibyte UTF-8 rune")
	}
	re := regexp.MustCompile(`saved to ([^;\n]+)`)
	m := re.FindStringSubmatch(capped)
	if len(m) < 2 {
		t.Fatalf("expected spilled temp file path hint, got tail: %s", capped[max(0, len(capped)-300):])
	}
	spilledPath := strings.TrimSpace(m[1])
	defer os.Remove(spilledPath)
	raw, err := os.ReadFile(spilledPath)
	if err != nil {
		t.Fatalf("read spilled MCP file %s: %v", spilledPath, err)
	}
	if string(raw) != big {
		t.Fatalf("spilled file content mismatch: got %d bytes want %d", len(raw), len(big))
	}
}

func TestHTTPMCPToolCallCapsOversizedTextResponse(t *testing.T) {
	mcpDiscoveryCacheMu.Lock()
	clear(mcpDiscoveryCache)
	mcpDiscoveryCacheMu.Unlock()

	hugeText := strings.Repeat("<html>huge-querying-evidence-row</html>\n", 12000)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body struct {
			ID     any    `json:"id"`
			Method string `json:"method"`
		}
		_ = json.NewDecoder(r.Body).Decode(&body)
		w.Header().Set("Content-Type", "application/json")
		switch body.Method {
		case "tools/list":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result": map[string]any{
					"tools": []map[string]any{{
						"name":        "huge_fetch",
						"description": "returns huge payload",
						"inputSchema": map[string]any{"type": "object", "properties": map[string]any{}},
					}},
				},
			})
		case "tools/call":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"jsonrpc": "2.0",
				"id":      body.ID,
				"result":  map[string]any{"content": []map[string]any{{"type": "text", "text": hugeText}}},
			})
		}
	}))
	defer srv.Close()

	reg := NewDefaultRegistry(false)
	DiscoverAndRegisterMCPServers(context.Background(), reg, map[string]MCPServerConfig{
		"bigmcp": {URL: srv.URL},
	}, false)
	_, handler, ok := reg.Get("mcp__bigmcp__huge_fetch")
	if !ok {
		t.Fatal("mcp__bigmcp__huge_fetch not registered")
	}
	out := handler(context.Background(), ToolEnv{}, json.RawMessage(`{}`))
	txt := out.Text()
	if len(txt) >= len(hugeText) || !strings.Contains(txt, "saved to ") {
		t.Fatalf("expected oversized HTTP MCP result capped and spilled, got len=%d", len(txt))
	}
	re := regexp.MustCompile(`saved to ([^;\n]+)`)
	if m := re.FindStringSubmatch(txt); len(m) >= 2 {
		_ = os.Remove(strings.TrimSpace(m[1]))
	}
}

func TestMicroCompactMessagesFoldsOldToolResultImages(t *testing.T) {
	imgData := noisyPNGBase64(t, 200, 200, 7)
	msgs := []Message{
		{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "inspect slide 1"}}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c1", Name: "read"}}},
		{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{
			{Type: BlockText, Text: "Read image slide1.png"},
			{Type: BlockImage, MimeType: "image/png", Data: imgData},
		}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockToolCall, ID: "c2", Name: "read"}}},
		{Role: RoleToolResult, ToolCallID: "c2", ToolName: "read", Content: []ContentBlock{
			{Type: BlockText, Text: "Read image slide2.png"},
			{Type: BlockImage, MimeType: "image/png", Data: imgData},
		}},
		{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "looks good"}}},
	}

	pruned, count, saved := MicroCompactMessages(msgs, 3, 2048)
	if count != 1 || saved < int64(len(imgData)/2) {
		t.Fatalf("expected old tool-result image pruned with substantial savings, got count=%d saved=%d imgLen=%d", count, saved, len(imgData))
	}
	if countImages([]Message{pruned[2]}) != 0 {
		t.Fatalf("expected old tool-result image folded into stub, still has image")
	}
	if !strings.Contains(pruned[2].TextContent(), "[pruned earlier read image") {
		t.Fatalf("expected pruned image stub text, got %q", pruned[2].TextContent())
	}
	// Recent tool-result image inside keepRecent=3 must remain intact.
	if countImages([]Message{pruned[4]}) != 1 {
		t.Fatalf("expected recent tool-result image preserved")
	}
	// Second pass must be idempotent.
	_, count2, _ := MicroCompactMessages(pruned, 3, 2048)
	if count2 != 0 {
		t.Fatalf("expected idempotent second pass, got count2=%d", count2)
	}
}

func TestClassifyHTTPErrorDetects413PayloadTooLarge(t *testing.T) {
	cases := []struct {
		name   string
		status int
		body   string
	}{
		{name: "proxy 413 request_body_too_large", status: http.StatusRequestEntityTooLarge, body: `{"error":"request_body_too_large"}`},
		{name: "anthropic 413 request_too_large", status: http.StatusRequestEntityTooLarge, body: `{"type":"error","error":{"type":"request_too_large","message":"Request exceeds the maximum size"}}`},
		{name: "empty 413", status: http.StatusRequestEntityTooLarge, body: ""},
		{name: "400 payload_too_large", status: http.StatusBadRequest, body: `{"error":"payload_too_large"}`},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			resp := &http.Response{
				StatusCode: tc.status,
				Status:     http.StatusText(tc.status),
				Body:       io.NopCloser(strings.NewReader(tc.body)),
			}
			pErr := classifyHTTPError(model.ProviderCodex, resp)
			if !pErr.PayloadTooLarge || !pErr.ContextOverflow {
				t.Fatalf("expected PayloadTooLarge=true ContextOverflow=true, got %+v", pErr)
			}
		})
	}
}

func TestRunLoopRecoversFromHTTP413AcrossAllTiers(t *testing.T) {
	t.Run("recovers_multi_turn_413_via_micro_compact_and_emergency_shrink", func(t *testing.T) {
		imgData := noisyPNGBase64(t, 360, 360, 42)
		encBlob := strings.Repeat("E", 40_000)
		bigOut := strings.Repeat("tool-output-line\n", 1500)

		var calls atomic.Int32
		stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			if len(req.Tools) == 0 {
				return &LLMResponse{
					StopReason: StopEndTurn,
					Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Compacted summary."}}},
				}, nil
			}
			n := calls.Add(1)
			// Reject with HTTP 413 until encrypted_content is gone and tail tool outputs are shrunk.
			raw, _ := json.Marshal(req.Messages)
			if n <= 3 && (strings.Contains(string(raw), encBlob[:100]) || len(raw) > 250_000) {
				return nil, &ProviderError{
					Provider:        model.ProviderCodex,
					StatusCode:      http.StatusRequestEntityTooLarge,
					Message:         `{"error":"request_body_too_large"}`,
					ContextOverflow: true,
					PayloadTooLarge: true,
				}
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Recovered cleanly"}}},
			}, nil
		}

		sess := &Session{
			ID:       "s-413-all",
			ThreadID: "t-413-all",
			Messages: []Message{
				{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "turn 1"}}},
				{Role: RoleAssistant, Content: []ContentBlock{
					{Type: BlockThinking, Thinking: "thought 1", EncryptedContent: encBlob},
					{Type: BlockToolCall, ID: "c1", Name: "read"},
				}},
				{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{
					{Type: BlockText, Text: bigOut},
					{Type: BlockImage, MimeType: "image/png", Data: imgData},
				}},
				{Role: RoleAssistant, Content: []ContentBlock{
					{Type: BlockThinking, Thinking: "thought 2", EncryptedContent: encBlob},
					{Type: BlockToolCall, ID: "c2", Name: "read"},
				}},
				{Role: RoleToolResult, ToolCallID: "c2", ToolName: "read", Content: []ContentBlock{
					{Type: BlockText, Text: bigOut},
					{Type: BlockImage, MimeType: "image/png", Data: imgData},
				}},
				{Role: RoleAssistant, Content: []ContentBlock{
					{Type: BlockThinking, Thinking: "thought 3", EncryptedContent: encBlob},
					{Type: BlockText, Text: "ready"},
				}},
			},
		}

		res, err := RunLoop(context.Background(), LoopConfig{
			Stream:             stream,
			Registry:           NewDefaultRegistry(false),
			AutoCompactEnabled: true,
		}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "continue"}}}, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("expected RunLoop to recover from HTTP 413, got err: %v", err)
		}
		if res.ResponseText != "Recovered cleanly" {
			t.Fatalf("unexpected response: %q", res.ResponseText)
		}
	})

	t.Run("recovers_single_turn_413_via_emergency_image_shrink", func(t *testing.T) {
		var calls atomic.Int32
		stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
			n := calls.Add(1)
			imgBytes := totalImageBase64Bytes(req.Messages)
			if n == 1 || imgBytes > 600_000 {
				if n == 1 {
					return nil, &ProviderError{
						Provider:        model.ProviderClaude,
						StatusCode:      http.StatusRequestEntityTooLarge,
						Message:         `{"type":"error","error":{"type":"request_too_large"}}`,
						ContextOverflow: true,
						PayloadTooLarge: true,
					}
				}
			}
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Single turn recovered"}}},
			}, nil
		}

		sess := &Session{ID: "s-413-one", ThreadID: "t-413-one"}
		userMsg := Message{
			Role: RoleUser,
			Content: []ContentBlock{
				{Type: BlockText, Text: "review these"},
				{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 460, 460, 101)},
				{Type: BlockImage, MimeType: "image/png", Data: noisyPNGBase64(t, 460, 460, 102)},
			},
		}
		res, err := RunLoop(context.Background(), LoopConfig{
			Stream:   stream,
			Registry: NewDefaultRegistry(false),
		}, sess, userMsg, nil, LoopCallbacks{})
		if err != nil {
			t.Fatalf("expected single-turn HTTP 413 recovery, got err: %v", err)
		}
		if res.ResponseText != "Single turn recovered" {
			t.Fatalf("unexpected response: %q", res.ResponseText)
		}
		if calls.Load() != 2 {
			t.Fatalf("expected 2 calls (413 -> emergency shrink -> 200), got %d", calls.Load())
		}
	})
}

func TestRunLoopProactiveWireBudgetPrevents413BeforeSending(t *testing.T) {
	origBudget := proactiveMaxWireBytes
	proactiveMaxWireBytes = 64 * 1024
	t.Cleanup(func() { proactiveMaxWireBytes = origBudget })

	bigOut := strings.Repeat("Z", 50_000)
	encBlob := strings.Repeat("R", 50_000)

	var seenWireBytes int64
	stream := func(_ context.Context, req LLMRequest, _ StreamCallbacks) (*LLMResponse, error) {
		if len(req.Tools) == 0 {
			return &LLMResponse{
				StopReason: StopEndTurn,
				Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Proactive compact summary"}}},
			}, nil
		}
		seenWireBytes = EstimateRequestWireBytes(req.SystemPrompt, req.DynamicContext, req.Messages)
		return &LLMResponse{
			StopReason: StopEndTurn,
			Message:    Message{Role: RoleAssistant, Content: []ContentBlock{{Type: BlockText, Text: "Sent within wire budget"}}},
		}, nil
	}

	sess := &Session{
		ID:       "s-wire-proactive",
		ThreadID: "t-wire-proactive",
		Messages: []Message{
			{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "start"}}},
			{Role: RoleAssistant, Content: []ContentBlock{
				{Type: BlockThinking, EncryptedContent: encBlob},
				{Type: BlockToolCall, ID: "c1", Name: "read"},
			}},
			{Role: RoleToolResult, ToolCallID: "c1", ToolName: "read", Content: []ContentBlock{{Type: BlockText, Text: bigOut}}},
			{Role: RoleAssistant, Content: []ContentBlock{
				{Type: BlockThinking, EncryptedContent: encBlob},
				{Type: BlockText, Text: "done step 1"},
			}},
		},
	}

	res, err := RunLoop(context.Background(), LoopConfig{
		Stream:             stream,
		Registry:           NewDefaultRegistry(false),
		AutoCompactEnabled: false, // Even with token auto-compact off, wire-size guard prevents guaranteed 413!
	}, sess, Message{Role: RoleUser, Content: []ContentBlock{{Type: BlockText, Text: "next"}}}, nil, LoopCallbacks{})
	if err != nil {
		t.Fatalf("RunLoop failed: %v", err)
	}
	if res.ResponseText != "Sent within wire budget" {
		t.Fatalf("unexpected response: %q", res.ResponseText)
	}
	if seenWireBytes >= proactiveMaxWireBytes {
		t.Fatalf("expected proactive wire-budget compaction to reduce request below %d, got %d", proactiveMaxWireBytes, seenWireBytes)
	}
}
