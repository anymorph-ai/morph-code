package model

import (
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"mime"
	"os"
	"path/filepath"
	"strings"
	"unicode"
	"unicode/utf8"
)

// QuestionAttachment is a file or image the member attached while answering a question card.
type QuestionAttachment struct {
	Name       string `json:"name"`
	MimeType   string `json:"mimeType"`
	DataBase64 string `json:"dataBase64,omitempty"`
	SizeBytes  int64  `json:"sizeBytes,omitempty"`
	// StagedPath is assigned by the server after staging; never accepted from HTTP input.
	StagedPath string `json:"-"`
}

const (
	MaxQuestionAttachments      = 6
	MaxQuestionAttachmentBytes  = 5 * 1024 * 1024
	MaxQuestionTotalBytes       = 12 * 1024 * 1024
	MaxQuestionTextPreviewBytes = 8 * 1024
)

// ValidateAndDecodeQuestionAttachments sanitizes attachment metadata and decodes the base64 payloads.
func ValidateAndDecodeQuestionAttachments(raw []QuestionAttachment) ([]QuestionAttachment, [][]byte, error) {
	if len(raw) > MaxQuestionAttachments {
		return nil, nil, fmt.Errorf("too many attachments: %d > %d", len(raw), MaxQuestionAttachments)
	}
	out := make([]QuestionAttachment, 0, len(raw))
	blobs := make([][]byte, 0, len(raw))
	var total int64
	for i, att := range raw {
		att.StagedPath = ""
		name, err := sanitizeQuestionAttachmentName(att.Name)
		if err != nil {
			return nil, nil, fmt.Errorf("attachment %d: %w", i, err)
		}
		mimeType, err := sanitizeQuestionAttachmentMime(att.MimeType)
		if err != nil {
			return nil, nil, fmt.Errorf("attachment %d: %w", i, err)
		}
		data, err := decodeQuestionAttachmentData(att.DataBase64)
		if err != nil {
			return nil, nil, fmt.Errorf("attachment %d: %w", i, err)
		}
		if len(data) == 0 {
			return nil, nil, fmt.Errorf("attachment %d: empty data", i)
		}
		if len(data) > MaxQuestionAttachmentBytes {
			return nil, nil, fmt.Errorf("attachment %d: exceeds %d bytes", i, MaxQuestionAttachmentBytes)
		}
		total += int64(len(data))
		if total > MaxQuestionTotalBytes {
			return nil, nil, fmt.Errorf("attachments exceed %d total bytes", MaxQuestionTotalBytes)
		}
		att.Name = name
		att.MimeType = mimeType
		att.SizeBytes = int64(len(data))
		out = append(out, att)
		blobs = append(blobs, data)
	}
	return out, blobs, nil
}

func sanitizeQuestionAttachmentName(raw string) (string, error) {
	name := strings.TrimSpace(raw)
	for _, r := range name {
		if unicode.IsControl(r) {
			return "", errors.New("invalid attachment name")
		}
	}
	name = filepath.Base(strings.ReplaceAll(name, "\\", "/"))
	if name == "" || name == "." || name == ".." || name == "/" || strings.ContainsAny(name, "/\\") {
		return "", errors.New("invalid attachment name")
	}
	return name, nil
}

func sanitizeQuestionAttachmentMime(raw string) (string, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("invalid attachment mimeType")
	}
	for _, r := range trimmed {
		if unicode.IsControl(r) {
			return "", errors.New("invalid attachment mimeType")
		}
	}
	mediaType, params, err := mime.ParseMediaType(trimmed)
	if err != nil {
		return "", errors.New("invalid attachment mimeType")
	}
	typ, subtype, hasSlash := strings.Cut(mediaType, "/")
	if !hasSlash || typ == "" || subtype == "" || strings.Contains(subtype, "/") {
		return "", errors.New("invalid attachment mimeType")
	}
	normalized := mime.FormatMediaType(mediaType, params)
	if normalized == "" {
		return "", errors.New("invalid attachment mimeType")
	}
	for _, r := range normalized {
		if unicode.IsControl(r) {
			return "", errors.New("invalid attachment mimeType")
		}
	}
	return normalized, nil
}

func decodeQuestionAttachmentData(raw string) ([]byte, error) {
	s := strings.TrimSpace(raw)
	if strings.HasPrefix(s, "data:") {
		idx := strings.Index(s, ",")
		if idx < 0 || !strings.HasSuffix(s[:idx], ";base64") {
			return nil, errors.New("invalid data URL")
		}
		s = s[idx+1:]
	}
	s = strings.NewReplacer("\r", "", "\n", "").Replace(s)
	if s == "" {
		return nil, errors.New("empty data")
	}
	if base64.StdEncoding.DecodedLen(len(s)) > MaxQuestionAttachmentBytes+3 {
		return nil, fmt.Errorf("exceeds %d bytes", MaxQuestionAttachmentBytes)
	}
	enc := base64.StdEncoding
	if !strings.HasSuffix(s, "=") && len(s)%4 != 0 {
		enc = base64.RawStdEncoding
	}
	data, err := enc.Strict().DecodeString(s)
	if err != nil {
		return nil, errors.New("invalid base64 data")
	}
	return data, nil
}

// QuestionAttachmentSummary strips payloads and server paths for persistence and history.
func QuestionAttachmentSummary(atts []QuestionAttachment) []QuestionAttachment {
	if len(atts) == 0 {
		return nil
	}
	out := make([]QuestionAttachment, len(atts))
	for i, a := range atts {
		a.DataBase64 = ""
		a.StagedPath = ""
		out[i] = a
	}
	return out
}

func isQuestionTextMime(mimeType string) bool {
	mimeType = strings.ToLower(strings.TrimSpace(mimeType))
	if i := strings.Index(mimeType, ";"); i >= 0 {
		mimeType = mimeType[:i]
	}
	if strings.HasPrefix(mimeType, "text/") {
		return true
	}
	switch mimeType {
	case "application/json", "application/xml", "application/yaml", "application/javascript", "application/x-sh":
		return true
	}
	return false
}

// FormatQuestionAttachmentsNote renders an agent-facing block describing attached files.
func FormatQuestionAttachmentsNote(atts []QuestionAttachment) string {
	if len(atts) == 0 {
		return ""
	}
	var b strings.Builder
	b.WriteString("[Attached files]\n")
	for i, a := range atts {
		fmt.Fprintf(&b, "%d. name: %s\n   mimeType: %s\n   sizeBytes: %d\n", i+1, a.Name, a.MimeType, a.SizeBytes)
		if a.StagedPath != "" {
			fmt.Fprintf(&b, "   path: %s\n", a.StagedPath)
		}
		if !isQuestionTextMime(a.MimeType) {
			continue
		}
		if preview, truncated, ok := questionAttachmentPreview(a); ok {
			fence := "```"
			for strings.Contains(preview, fence) {
				fence += "`"
			}
			b.WriteString("   preview:\n" + fence + "\n")
			b.WriteString(preview)
			if !strings.HasSuffix(preview, "\n") {
				b.WriteString("\n")
			}
			b.WriteString(fence + "\n")
			if truncated {
				fmt.Fprintf(&b, "   (preview truncated to %d bytes)\n", MaxQuestionTextPreviewBytes)
			}
		}
	}
	return strings.TrimRight(b.String(), "\n")
}

func questionAttachmentPreview(a QuestionAttachment) (string, bool, bool) {
	var data []byte
	if a.StagedPath != "" {
		f, err := os.Open(a.StagedPath)
		if err == nil {
			readBytes, _ := io.ReadAll(io.LimitReader(f, MaxQuestionTextPreviewBytes+1))
			_ = f.Close()
			data = readBytes
		}
	}
	if data == nil && a.DataBase64 != "" {
		if d, err := decodeQuestionAttachmentData(a.DataBase64); err == nil {
			data = d
		}
	}
	if len(data) == 0 {
		return "", false, false
	}
	truncated := false
	if len(data) > MaxQuestionTextPreviewBytes {
		data = data[:MaxQuestionTextPreviewBytes]
		truncated = true
		for trimmed := 0; trimmed < utf8.UTFMax-1 && len(data) > 0 && !utf8.Valid(data); trimmed++ {
			data = data[:len(data)-1]
		}
	}
	if !utf8.Valid(data) {
		return "", false, false
	}
	return string(data), truncated, true
}
