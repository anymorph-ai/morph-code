package harness

import (
	"encoding/json"
	"fmt"
	"strings"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	maxToolResultInlineImages = 4
	maxInlineImageBase64Len   = 16 * 1024 * 1024
)

type inlineImagePayload struct {
	MimeType string
	Data     string
}

// extractToolResultImages scans Anthropic/MCP/ACP/OpenAI tool result structures for base64 image blocks.
func extractToolResultImages(raw any) []inlineImagePayload {
	if raw == nil {
		return nil
	}
	var out []inlineImagePayload
	seen := make(map[string]bool)
	var walk func(v any, depth int)
	walk = func(v any, depth int) {
		if v == nil || depth > 5 || len(out) >= maxToolResultInlineImages {
			return
		}
		switch t := v.(type) {
		case json.RawMessage:
			if len(t) == 0 {
				return
			}
			var decoded any
			if json.Unmarshal(t, &decoded) == nil {
				walk(decoded, depth+1)
			}
		case []any:
			for _, item := range t {
				walk(item, depth+1)
			}
		case map[string]any:
			if img, ok := parseInlineImageMap(t); ok {
				key := img.MimeType + ":" + img.Data[:min(len(img.Data), 64)] + fmt.Sprintf(":%d", len(img.Data))
				if !seen[key] {
					seen[key] = true
					out = append(out, img)
				}
				return
			}
			for _, k := range []string{"content", "result", "blocks", "parts", "output"} {
				if sub, ok := t[k]; ok {
					walk(sub, depth+1)
				}
			}
		}
	}
	walk(raw, 0)
	return out
}

func parseInlineImageMap(m map[string]any) (inlineImagePayload, bool) {
	typ, _ := m["type"].(string)
	switch strings.ToLower(strings.TrimSpace(typ)) {
	case "image":
		// Anthropic tool_result format: {type:"image", source:{type:"base64", media_type:"image/png", data:"..."}}
		if src, ok := m["source"].(map[string]any); ok {
			srcType, _ := src["type"].(string)
			data, _ := src["data"].(string)
			mt := firstNonEmptyString(src, "media_type", "mimeType", "mime_type")
			if (srcType == "" || strings.EqualFold(srcType, "base64")) && validInlineImage(mt, data) {
				return inlineImagePayload{MimeType: normalizeImageMime(mt), Data: strings.TrimSpace(data)}, true
			}
		}
		// MCP / ACP format: {type:"image", mimeType:"image/png", data:"..."}
		data, _ := m["data"].(string)
		mt := firstNonEmptyString(m, "mimeType", "mime_type", "media_type")
		if validInlineImage(mt, data) {
			return inlineImagePayload{MimeType: normalizeImageMime(mt), Data: strings.TrimSpace(data)}, true
		}
	case "image_url":
		rawURL := ""
		if iu, ok := m["image_url"].(map[string]any); ok {
			rawURL, _ = iu["url"].(string)
		} else if s, ok := m["image_url"].(string); ok {
			rawURL = s
		}
		if mt, data, ok := parseBase64DataImageURL(rawURL); ok {
			return inlineImagePayload{MimeType: mt, Data: data}, true
		}
	}
	return inlineImagePayload{}, false
}

func firstNonEmptyString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if s, ok := m[k].(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s)
		}
	}
	return ""
}

func normalizeImageMime(mt string) string {
	low := strings.ToLower(strings.TrimSpace(mt))
	if semi := strings.IndexByte(low, ';'); semi >= 0 {
		low = strings.TrimSpace(low[:semi])
	}
	if strings.HasPrefix(low, "image/") {
		return low
	}
	return "image/png"
}

func validInlineImage(mt, data string) bool {
	trimmed := strings.TrimSpace(data)
	if len(trimmed) < 8 || len(trimmed) > maxInlineImageBase64Len {
		return false
	}
	low := strings.ToLower(strings.TrimSpace(mt))
	if low != "" && !strings.HasPrefix(low, "image/") {
		return false
	}
	return true
}

func parseBase64DataImageURL(raw string) (mimeType, data string, ok bool) {
	trimmed := strings.TrimSpace(raw)
	if !strings.HasPrefix(strings.ToLower(trimmed), "data:image/") {
		return "", "", false
	}
	comma := strings.IndexByte(trimmed, ',')
	if comma < 0 {
		return "", "", false
	}
	header := strings.ToLower(trimmed[len("data:"):comma])
	if !strings.Contains(header, ";base64") {
		return "", "", false
	}
	mt := strings.TrimSpace(strings.Split(header, ";")[0])
	payload := strings.TrimSpace(trimmed[comma+1:])
	if !validInlineImage(mt, payload) {
		return "", "", false
	}
	return mt, payload, true
}

func makeInlineImageBlock(id, title, mimeType, b64Data string) model.TurnBlock {
	mt := normalizeImageMime(mimeType)
	cleanTitle := strings.TrimSpace(title)
	if cleanTitle == "" {
		cleanTitle = "Image"
	}
	return model.TurnBlock{
		ID:           id,
		Kind:         model.BlockImage,
		Title:        cleanTitle,
		ArtifactKind: "image",
		MimeType:     mt,
		ImageURL:     "data:" + mt + ";base64," + strings.TrimSpace(b64Data),
		Status:       "ok",
	}
}

func extractToolFilePath(rawArgs json.RawMessage) string {
	if len(rawArgs) == 0 {
		return ""
	}
	var m map[string]any
	if json.Unmarshal(rawArgs, &m) != nil || m == nil {
		return ""
	}
	return firstStringField(m, "path", "file_path", "to", "target_file", "Path", "TargetFile", "AbsolutePath")
}
