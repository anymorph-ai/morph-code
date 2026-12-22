package agent

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"testing"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

func TestBuildSteerMessageReadsImageFromPathFallback(t *testing.T) {
	imgBytes := []byte{0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a}
	imgPath := filepath.Join(t.TempDir(), "capture.png")
	if err := os.WriteFile(imgPath, imgBytes, 0o600); err != nil {
		t.Fatal(err)
	}
	msg := buildSteerMessage([]SteerInput{{
		Prompt: "check this",
		Images: []model.ImageInput{{Path: imgPath}},
	}})
	if len(msg.Content) != 2 {
		t.Fatalf("expected text + image block, got %+v", msg.Content)
	}
	imgBlock := msg.Content[1]
	wantB64 := base64.StdEncoding.EncodeToString(imgBytes)
	if imgBlock.Type != BlockImage || imgBlock.Data != wantB64 || imgBlock.MimeType != "image/png" {
		t.Fatalf("unexpected image block: %+v", imgBlock)
	}
}
