package model

import (
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

var testPNG = []byte{0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n', 0x00, 0x00, 0x00, 0x0d, 'I', 'H', 'D', 'R', 0xff, 0xfe}

func b64(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

// Valid images and text files decode with accurate sizes, and a spoofed staged path is discarded.
func TestValidateAndDecodeQuestionAttachmentsValid(t *testing.T) {
	text := []byte("hello 안녕\n")
	raw := []QuestionAttachment{
		{Name: " shot.png ", MimeType: "IMAGE/PNG", DataBase64: b64(testPNG), StagedPath: "/etc/shadow"},
		{Name: "shot2.png", MimeType: "image/png", DataBase64: "data:image/png;base64," + b64(testPNG)},
		{Name: "notes.txt", MimeType: "text/plain; charset=utf-8", DataBase64: b64(text)},
		{Name: "raw.txt", MimeType: "text/plain", DataBase64: base64.RawStdEncoding.EncodeToString([]byte("ab"))},
	}
	atts, blobs, err := ValidateAndDecodeQuestionAttachments(raw)
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(atts) != 4 || len(blobs) != 4 {
		t.Fatalf("got %d atts, %d blobs", len(atts), len(blobs))
	}
	if atts[0].Name != "shot.png" || atts[0].MimeType != "image/png" {
		t.Fatalf("metadata not sanitized: %+v", atts[0])
	}
	for i, want := range [][]byte{testPNG, testPNG, text, []byte("ab")} {
		if string(blobs[i]) != string(want) {
			t.Fatalf("blob %d = %q, want %q", i, blobs[i], want)
		}
		if atts[i].SizeBytes != int64(len(want)) {
			t.Fatalf("att %d SizeBytes = %d, want %d", i, atts[i].SizeBytes, len(want))
		}
		if atts[i].StagedPath != "" {
			t.Fatalf("att %d StagedPath leaked: %q", i, atts[i].StagedPath)
		}
	}
}

// Path components are stripped from attachment names.
func TestValidateAndDecodeQuestionAttachmentsStripsTraversal(t *testing.T) {
	for in, want := range map[string]string{
		"../../etc/passwd":   "passwd",
		`..\..\win\evil.txt`: "evil.txt",
		"/abs/path/file.md":  "file.md",
	} {
		atts, _, err := ValidateAndDecodeQuestionAttachments([]QuestionAttachment{{Name: in, MimeType: "text/plain", DataBase64: b64([]byte("x"))}})
		if err != nil {
			t.Fatalf("%q: unexpected error: %v", in, err)
		}
		if atts[0].Name != want {
			t.Fatalf("%q sanitized to %q, want %q", in, atts[0].Name, want)
		}
	}
}

func TestValidateAndDecodeQuestionAttachmentsRejects(t *testing.T) {
	ok := func() QuestionAttachment {
		return QuestionAttachment{Name: "a.txt", MimeType: "text/plain", DataBase64: b64([]byte("x"))}
	}
	tooMany := make([]QuestionAttachment, MaxQuestionAttachments+1)
	for i := range tooMany {
		tooMany[i] = ok()
	}
	big := b64(make([]byte, MaxQuestionAttachmentBytes+1))
	fiveMB := b64(make([]byte, MaxQuestionAttachmentBytes))
	with := func(mut func(*QuestionAttachment)) []QuestionAttachment {
		a := ok()
		mut(&a)
		return []QuestionAttachment{a}
	}
	cases := map[string][]QuestionAttachment{
		"too many":          tooMany,
		"single too large":  with(func(a *QuestionAttachment) { a.DataBase64 = big }),
		"total too large":   {{Name: "1", MimeType: "a/b", DataBase64: fiveMB}, {Name: "2", MimeType: "a/b", DataBase64: fiveMB}, {Name: "3", MimeType: "a/b", DataBase64: fiveMB}},
		"empty data":        with(func(a *QuestionAttachment) { a.DataBase64 = "" }),
		"blank data":        with(func(a *QuestionAttachment) { a.DataBase64 = "   " }),
		"empty data url":    with(func(a *QuestionAttachment) { a.DataBase64 = "data:text/plain;base64," }),
		"non-base64 url":    with(func(a *QuestionAttachment) { a.DataBase64 = "data:text/plain,hello" }),
		"invalid base64":    with(func(a *QuestionAttachment) { a.DataBase64 = "!!!not-base64!!!" }),
		"empty mime":        with(func(a *QuestionAttachment) { a.MimeType = "" }),
		"mime no slash":     with(func(a *QuestionAttachment) { a.MimeType = "png" }),
		"mime with space":   with(func(a *QuestionAttachment) { a.MimeType = "image/ png" }),
		"mime control":      with(func(a *QuestionAttachment) { a.MimeType = "image/png\n" + "x" }),
		"empty name":        with(func(a *QuestionAttachment) { a.Name = "" }),
		"blank name":        with(func(a *QuestionAttachment) { a.Name = "   " }),
		"dot name":          with(func(a *QuestionAttachment) { a.Name = "." }),
		"dotdot name":       with(func(a *QuestionAttachment) { a.Name = ".." }),
		"root name":         with(func(a *QuestionAttachment) { a.Name = "/" }),
		"control char name": with(func(a *QuestionAttachment) { a.Name = "a\x00b.txt" }),
		"newline name":      with(func(a *QuestionAttachment) { a.Name = "a\nb.txt" }),
	}
	for name, in := range cases {
		atts, blobs, err := ValidateAndDecodeQuestionAttachments(in)
		if err == nil {
			t.Errorf("%s: expected error, got %d atts", name, len(atts))
		}
		if atts != nil || blobs != nil {
			t.Errorf("%s: expected nil results on error", name)
		}
	}
}

func TestQuestionAttachmentSummaryStripsPayloadAndPath(t *testing.T) {
	if QuestionAttachmentSummary(nil) != nil {
		t.Fatal("nil input should give nil summary")
	}
	in := []QuestionAttachment{{Name: "a.png", MimeType: "image/png", DataBase64: "AAAA", SizeBytes: 3, StagedPath: "/data/a.png"}}
	got := QuestionAttachmentSummary(in)
	want := QuestionAttachment{Name: "a.png", MimeType: "image/png", SizeBytes: 3}
	if len(got) != 1 || got[0] != want {
		t.Fatalf("summary = %+v, want %+v", got, want)
	}
	if in[0].DataBase64 != "AAAA" || in[0].StagedPath != "/data/a.png" {
		t.Fatal("summary must not mutate its input")
	}
}

func TestFormatQuestionAttachmentsNote(t *testing.T) {
	if FormatQuestionAttachmentsNote(nil) != "" {
		t.Fatal("empty attachments should give empty note")
	}
	dir := t.TempDir()
	longText := strings.Repeat("가", 3000) // 9000 bytes; 8192 falls mid-rune.
	textPath := filepath.Join(dir, "long.txt")
	pngPath := filepath.Join(dir, "shot.png")
	if err := os.WriteFile(textPath, []byte(longText), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(pngPath, testPNG, 0o600); err != nil {
		t.Fatal(err)
	}
	note := FormatQuestionAttachmentsNote([]QuestionAttachment{
		{Name: "long.txt", MimeType: "text/plain", SizeBytes: int64(len(longText)), StagedPath: textPath},
		{Name: "shot.png", MimeType: "image/png", SizeBytes: int64(len(testPNG)), StagedPath: pngPath},
		{Name: "small.json", MimeType: "application/json", SizeBytes: 9, DataBase64: b64([]byte(`{"a":1}`))},
	})
	for _, want := range []string{
		"[Attached files]",
		"1. name: long.txt", "mimeType: text/plain", "sizeBytes: 9000", "path: " + textPath,
		"2. name: shot.png", "mimeType: image/png", "path: " + pngPath,
		"3. name: small.json", `{"a":1}`,
		"(preview truncated to 8192 bytes)",
	} {
		if !strings.Contains(note, want) {
			t.Errorf("note missing %q:\n%s", want, note)
		}
	}
	if !utf8.ValidString(note) {
		t.Fatal("note must stay valid UTF-8 after truncation")
	}
	keep := MaxQuestionTextPreviewBytes / len("가")
	if !strings.Contains(note, strings.Repeat("가", keep)) || strings.Contains(note, strings.Repeat("가", keep+1)) {
		t.Fatalf("preview should keep exactly %d whole runes", keep)
	}
	if strings.Count(note, "preview:") != 2 {
		t.Fatalf("expected previews only for the two text files:\n%s", note)
	}
	if strings.Count(note, "preview truncated") != 1 {
		t.Fatalf("only the long text should be truncated:\n%s", note)
	}
	pngSection := note[strings.Index(note, "2. name: shot.png"):strings.Index(note, "3. name:")]
	if strings.Contains(pngSection, "preview") || strings.Contains(pngSection, "PNG") {
		t.Fatalf("binary PNG must not be previewed:\n%s", pngSection)
	}
}
