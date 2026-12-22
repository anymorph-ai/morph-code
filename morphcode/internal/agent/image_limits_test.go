package agent

import (
	"bytes"
	"encoding/base64"
	"image"
	"image/color"
	"image/jpeg"
	"image/png"
	"strings"
	"testing"
)

func testPNGBase64(t *testing.T, w, h int) string {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y += 7 {
		for x := 0; x < w; x += 5 {
			img.Set(x, y, color.RGBA{R: uint8(x), G: uint8(y), B: 90, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}

func decodedSize(t *testing.T, b64 string) (int, int, string) {
	t.Helper()
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		t.Fatalf("invalid base64: %v", err)
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("decode config: %v", err)
	}
	return cfg.Width, cfg.Height, format
}

func TestFitImageForProviderPassesSmallImageThrough(t *testing.T) {
	data := testPNGBase64(t, 800, 600)
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: data})
	if !ok || block.Type != BlockImage || block.Data != data || block.MimeType != "image/png" {
		t.Fatalf("small image must pass through unchanged, got type=%s mime=%s same=%v", block.Type, block.MimeType, block.Data == data)
	}
}

func TestFitImageForProviderDownscalesLongEdge(t *testing.T) {
	data := testPNGBase64(t, 4000, 1000)
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: data})
	if !ok || block.Type != BlockImage {
		t.Fatalf("expected image block, got %+v", block.Type)
	}
	w, h, format := decodedSize(t, block.Data)
	if w > maxProviderImageLongEdge || h > maxProviderImageLongEdge {
		t.Fatalf("long edge not capped: %dx%d", w, h)
	}
	if w != maxProviderImageLongEdge || h != 392 {
		t.Fatalf("aspect ratio not preserved: %dx%d", w, h)
	}
	if format != "png" || block.MimeType != "image/png" {
		t.Fatalf("expected png output, got format=%s mime=%s", format, block.MimeType)
	}
}

func TestFitImageForProviderCapsTotalPixels(t *testing.T) {
	data := testPNGBase64(t, 2500, 2500)
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: data})
	if !ok {
		t.Fatal("expected image block")
	}
	w, h, _ := decodedSize(t, block.Data)
	if w*h > maxProviderImagePixels {
		t.Fatalf("pixel count not capped: %dx%d = %d", w, h, w*h)
	}
}

func TestFitImageForProviderCorrectsMimeType(t *testing.T) {
	data := testPNGBase64(t, 10, 10)
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/jpeg", Data: data})
	if !ok || block.MimeType != "image/png" || block.Data != data {
		t.Fatalf("expected mime corrected to image/png without re-encode, got mime=%s", block.MimeType)
	}
}

func TestFitImageForProviderReencodesOversizedBytesAsJPEG(t *testing.T) {
	// Noisy content compresses poorly as PNG, so a within-dimension image can still exceed the byte budget.
	img := image.NewRGBA(image.Rect(0, 0, 1500, 1500))
	seed := uint32(1)
	for i := range img.Pix {
		seed = seed*1664525 + 1013904223
		img.Pix[i] = uint8(seed >> 24)
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	data := base64.StdEncoding.EncodeToString(buf.Bytes())
	if len(data) <= maxProviderImageBase64Bytes {
		t.Fatalf("fixture too small: %d", len(data))
	}
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: data})
	if !ok {
		t.Fatal("expected image block")
	}
	if len(block.Data) > maxProviderImageBase64Bytes || block.MimeType != "image/jpeg" {
		t.Fatalf("expected jpeg under byte budget, got mime=%s len=%d", block.MimeType, len(block.Data))
	}
	raw, _ := base64.StdEncoding.DecodeString(block.Data)
	if _, err := jpeg.Decode(bytes.NewReader(raw)); err != nil {
		t.Fatalf("output is not valid jpeg: %v", err)
	}
}

func TestFitImageForProviderReplacesUndecodableImage(t *testing.T) {
	block, ok := fitImageForProvider(ContentBlock{Type: BlockImage, MimeType: "image/png", Data: base64.StdEncoding.EncodeToString([]byte("not an image"))})
	if ok || block.Type != BlockText || !strings.Contains(block.Text, "image omitted") {
		t.Fatalf("expected text placeholder for undecodable image, got %+v", block)
	}
}

func imageMessages(t *testing.T, n int) []Message {
	t.Helper()
	data := testPNGBase64(t, 4, 4)
	msgs := make([]Message, 0, n)
	for i := 0; i < n; i++ {
		msgs = append(msgs, Message{Role: RoleToolResult, ToolCallID: "c", Content: []ContentBlock{
			{Type: BlockText, Text: "shot"},
			{Type: BlockImage, MimeType: "image/png", Data: data},
		}})
	}
	return msgs
}

func countImages(msgs []Message) int {
	n := 0
	for _, m := range msgs {
		for _, b := range m.Content {
			if b.Type == BlockImage {
				n++
			}
		}
	}
	return n
}

func TestPrepareRequestImagesKeepsUnderCountLimit(t *testing.T) {
	msgs := imageMessages(t, maxProviderImagesPerRequest)
	out := prepareRequestImages(msgs)
	if countImages(out) != maxProviderImagesPerRequest {
		t.Fatalf("expected all %d images kept, got %d", maxProviderImagesPerRequest, countImages(out))
	}
}

func TestPrepareRequestImagesDropsOldestInStableBatches(t *testing.T) {
	msgs := imageMessages(t, maxProviderImagesPerRequest+1)
	out := prepareRequestImages(msgs)
	kept := countImages(out)
	if kept > maxProviderImagesPerRequest {
		t.Fatalf("image count not capped: %d", kept)
	}
	if want := maxProviderImagesPerRequest + 1 - imageDropBatch; kept != want {
		t.Fatalf("expected batch drop to keep %d, got %d", want, kept)
	}
	if out[0].Content[1].Type != BlockText || !strings.Contains(out[0].Content[1].Text, "image omitted") {
		t.Fatalf("oldest image should become a placeholder, got %+v", out[0].Content[1])
	}
	if last := out[len(out)-1].Content[1]; last.Type != BlockImage {
		t.Fatalf("newest image must be kept, got %+v", last)
	}
	if countImages(msgs) != maxProviderImagesPerRequest+1 {
		t.Fatal("session messages must not be mutated")
	}

	// The dropped prefix stays identical while more images arrive within the same batch,
	// so the provider prompt cache prefix is not invalidated on every new screenshot.
	more := prepareRequestImages(imageMessages(t, maxProviderImagesPerRequest+imageDropBatch))
	if countImages(more) != maxProviderImagesPerRequest {
		t.Fatalf("expected %d images after a full batch, got %d", maxProviderImagesPerRequest, countImages(more))
	}
}

func TestProviderImageBudgetsUseRealisticDefaults(t *testing.T) {
	if maxProviderImagesPerRequest != 16 {
		t.Fatalf("expected maxProviderImagesPerRequest=16, got %d", maxProviderImagesPerRequest)
	}
	if imageDropBatch != 4 {
		t.Fatalf("expected imageDropBatch=4, got %d", imageDropBatch)
	}
	if maxProviderTotalImageBase64Bytes != 4*1024*1024 {
		t.Fatalf("expected maxProviderTotalImageBase64Bytes=4MiB, got %d", maxProviderTotalImageBase64Bytes)
	}
	if maxProviderImageLongEdge != 1568 {
		t.Fatalf("expected maxProviderImageLongEdge=1568, got %d", maxProviderImageLongEdge)
	}
	if imageDropByteBucket != 1*1024*1024 {
		t.Fatalf("expected imageDropByteBucket=1MiB, got %d", imageDropByteBucket)
	}
}
