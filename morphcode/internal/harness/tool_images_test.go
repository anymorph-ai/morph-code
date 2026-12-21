package harness

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestExtractToolResultImagesFormats(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\nfake-image-bytes"))
	raw := map[string]any{
		"content": []any{
			map[string]any{"type": "text", "text": "captured"},
			map[string]any{
				"type": "image",
				"source": map[string]any{
					"type":       "base64",
					"media_type": "image/png",
					"data":       b64,
				},
			},
			map[string]any{
				"type":     "image",
				"mimeType": "image/jpeg",
				"data":     b64 + "AA==",
			},
			map[string]any{
				"type": "image_url",
				"image_url": map[string]any{
					"url": "data:image/webp;base64," + b64 + "BB==",
				},
			},
			// Duplicate of first image should deduplicate.
			map[string]any{
				"type":     "image",
				"mimeType": "image/png",
				"data":     b64,
			},
		},
	}

	got := extractToolResultImages(raw)
	if len(got) != 3 {
		t.Fatalf("expected 3 unique images, got %d: %+v", len(got), got)
	}
	if got[0].MimeType != "image/png" || got[1].MimeType != "image/jpeg" || got[2].MimeType != "image/webp" {
		t.Fatalf("unexpected mime types: %+v", got)
	}
}

func TestTurnTimelinePreservesImageEvents(t *testing.T) {
	tl := NewTurnTimeline()
	imgBlk := makeInlineImageBlock("blk-img-1", "Screenshot", "image/png", "iVBORw0KGgoAAAANSUhEUg==")
	ev := model.StreamEvent{Type: "image", ThreadID: "th-1", Block: &imgBlk}
	if !tl.Apply(&ev) {
		t.Fatalf("expected image event to forward")
	}
	delta := model.StreamEvent{Type: "delta", ThreadID: "th-1", Delta: "Done."}
	tl.Apply(&delta)

	ans, steps := tl.Finish("Done.")
	if ans != "Done." {
		t.Fatalf("unexpected answer %q", ans)
	}
	if len(steps) != 1 || steps[0].Kind != model.BlockImage || !strings.HasPrefix(steps[0].ImageURL, "data:image/png;base64,") {
		t.Fatalf("expected persisted image step, got %+v", steps)
	}
}

func TestClaudeStreamEmitsMCPToolResultImagesOnlyForNonReadTools(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\nclaude-mcp-img"))
	var events []model.StreamEvent
	st := &claudeStream{
		ctx:        context.Background(),
		req:        TurnRequest{ThreadID: "th-cl"},
		emit:       func(ev model.StreamEvent) { events = append(events, ev) },
		toolBlocks: make(map[string]*model.TurnBlock),
	}

	// Non-read MCP tool returning an image should emit an "image" block.
	st.handle(map[string]any{
		"type": "assistant",
		"message": map[string]any{
			"content": []any{
				map[string]any{"type": "tool_use", "id": "tu-mcp", "name": "mcp__browser__screenshot", "input": map[string]any{}},
				map[string]any{"type": "tool_use", "id": "tu-read", "name": "Read", "input": map[string]any{"file_path": "a.png"}},
			},
		},
	})
	st.handle(map[string]any{
		"type": "user",
		"message": map[string]any{
			"content": []any{
				map[string]any{
					"type":        "tool_result",
					"tool_use_id": "tu-mcp",
					"content": []any{
						map[string]any{"type": "image", "source": map[string]any{"type": "base64", "media_type": "image/png", "data": b64}},
					},
				},
				map[string]any{
					"type":        "tool_result",
					"tool_use_id": "tu-read",
					"content": []any{
						map[string]any{"type": "image", "source": map[string]any{"type": "base64", "media_type": "image/png", "data": b64}},
					},
				},
			},
		},
	})

	var imgEvents []model.StreamEvent
	for _, ev := range events {
		if ev.Type == "image" {
			imgEvents = append(imgEvents, ev)
		}
	}
	if len(imgEvents) != 1 || imgEvents[0].Block == nil || imgEvents[0].Block.Kind != model.BlockImage {
		t.Fatalf("expected 1 image event (skipping Read tool), got %+v", imgEvents)
	}
}

func TestAgyNotificationEmitsImageChunksAndToolImagesOnce(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\nagy-chunk-img"))
	var events []model.StreamEvent
	state := &agySessionState{
		ctx:        context.Background(),
		threadID:   "th-agy",
		emit:       func(ev model.StreamEvent) { events = append(events, ev) },
		toolBlocks: make(map[string]*model.TurnBlock),
	}
	w := &warmAgyWorker{sessions: map[string]*agySessionState{"sess-1": state}}
	adapter := &AgyACPAdapter{}

	chunkParams, _ := json.Marshal(map[string]any{
		"sessionId": "sess-1",
		"update": map[string]any{
			"sessionUpdate": "agent_message_chunk",
			"content": map[string]any{
				"type":     "image",
				"mimeType": "image/png",
				"data":     b64,
			},
		},
	})
	adapter.handleAgyNotification(w, "session/update", chunkParams)

	toolParams, _ := json.Marshal(map[string]any{
		"sessionId": "sess-1",
		"update": map[string]any{
			"sessionUpdate": "tool_call_update",
			"toolCallId":    "call-1",
			"name":          "mcp_chart_render",
			"title":         "Render chart",
			"status":        "completed",
			"content": []any{
				map[string]any{"type": "image", "mimeType": "image/png", "data": b64},
			},
		},
	})
	adapter.handleAgyNotification(w, "session/update", toolParams)
	// Duplicate completed notification must not emit a second image.
	adapter.handleAgyNotification(w, "session/update", toolParams)

	var imgEvents []model.StreamEvent
	for _, ev := range events {
		if ev.Type == "image" {
			imgEvents = append(imgEvents, ev)
		}
	}
	if len(imgEvents) != 2 {
		t.Fatalf("expected 2 image events (1 chunk + 1 deduplicated tool), got %d: %+v", len(imgEvents), imgEvents)
	}
}

func TestCodexNotificationEmitsMCPToolResultImagesAndContent(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte("\x89PNG\r\n\x1a\ncodex-mcp-img"))
	var events []model.StreamEvent
	state := &codexTurnState{
		ctx:           context.Background(),
		morphThreadID: "th-codex",
		emit:          func(ev model.StreamEvent) { events = append(events, ev) },
		toolBlocks:    make(map[string]*model.TurnBlock),
		itemDiffs:     make(map[string]string),
	}
	w := &warmCodexWorker{turns: map[string]*codexTurnState{"cx-1": state}}
	adapter := &CodexAppServerAdapter{}

	params, _ := json.Marshal(map[string]any{
		"threadId": "cx-1",
		"item": map[string]any{
			"id":     "item-1",
			"type":   "mcpToolCall",
			"server": "playwright",
			"tool":   "screenshot",
			"status": "completed",
			"result": map[string]any{
				"content": []any{
					map[string]any{"type": "text", "text": "Saved shot.png"},
					map[string]any{"type": "image", "mimeType": "image/png", "data": b64},
				},
			},
		},
	})
	adapter.handleCodexNotification(w, "item/completed", params)

	var gotTool, gotImage bool
	for _, ev := range events {
		if ev.Type == "tool_call" && ev.Block != nil && strings.Contains(ev.Block.Content, "Saved shot.png") {
			gotTool = true
		}
		if ev.Type == "image" && ev.Block != nil && ev.Block.Kind == model.BlockImage {
			gotImage = true
		}
	}
	if !gotTool || !gotImage {
		t.Fatalf("expected both tool_call content and image event, got tool=%v image=%v events=%+v", gotTool, gotImage, events)
	}
}
