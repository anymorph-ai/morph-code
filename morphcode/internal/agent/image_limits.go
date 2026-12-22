package agent

import (
	"bytes"
	"crypto/sha256"
	"encoding/base64"
	"fmt"
	"image"
	"image/color"
	"image/draw"
	_ "image/gif" // register GIF decoder for image.Decode
	"image/jpeg"
	"image/png"
	"math"
	"strings"
	"sync"

	xdraw "golang.org/x/image/draw"
	_ "golang.org/x/image/webp" // register WebP decoder for image.Decode
)

// Provider image limits applied at the wire boundary so long, screenshot-heavy sessions never
// trip upstream validation (e.g. Anthropic's "many-image requests" 3000px rule, which applies
// once a request carries more than 20 images, including ones nested in tool_result content).
const (
	// maxProviderImageLongEdge caps images at 1568px on the long edge (Claude's recommended
	// optimal vision tier) so screenshots stay readable without inflating visual token counts.
	maxProviderImageLongEdge = 1568
	// maxProviderImagePixels matches Claude's 4,784 visual-token cap (28x28 px patches).
	maxProviderImagePixels = 4784 * 28 * 28
	// maxProviderImageBase64Bytes keeps each image under the strictest per-image size limit
	// (5 MB base64 on Amazon Bedrock; 10 MB on the Claude API).
	maxProviderImageBase64Bytes = 5 * 1024 * 1024
	// maxProviderImagesPerRequest bounds visual token and payload overhead in screenshot-heavy
	// sessions while keeping recent screenshots intact.
	maxProviderImagesPerRequest = 16
	// imageDropBatch drops old images in fixed-size batches so the request prefix (and its prompt
	// cache) only changes once per batch instead of on every new screenshot.
	imageDropBatch = 4
	// maxProviderTotalImageBase64Bytes caps aggregate base64 image data per outgoing LLM request so
	// screenshot-heavy threads stay lean on wire bandwidth and visual tokens.
	maxProviderTotalImageBase64Bytes = 4 * 1024 * 1024
	// imageDropByteBucket quantizes byte-budget drops into fixed chunks so newly arriving screenshots
	// keep an identical dropped prefix across multiple turns for prompt-cache stability.
	imageDropByteBucket = 1 * 1024 * 1024
	// minCompressedImageBase64Bytes is the per-image compression floor when squeezing multiple large
	// images attached in the same turn to fit within the aggregate byte budget.
	minCompressedImageBase64Bytes = 256 * 1024

	omittedImageCountText  = "[Earlier image omitted: per-request image limit reached]"
	omittedImageBudgetText = "[Earlier image omitted: per-request image payload budget reached]"
)

// prepareRequestImages returns a request-ready copy of msgs where every image fits provider
// size limits and both image count and total base64 image bytes stay within provider wire budgets.
// Session history is never mutated; only messages that change are copied.
func prepareRequestImages(msgs []Message) []Message {
	return prepareRequestImagesWithBudget(
		msgs,
		maxProviderImagesPerRequest,
		imageDropBatch,
		maxProviderTotalImageBase64Bytes,
		imageDropByteBucket,
	)
}

func prepareRequestImagesWithBudget(msgs []Message, maxCount, dropBatch, maxTotalBytes, dropByteBucket int) []Message {
	total := 0
	for _, m := range msgs {
		for _, b := range m.Content {
			if b.Type == BlockImage && b.Data != "" {
				total++
			}
		}
	}
	if total == 0 {
		return msgs
	}
	if maxCount <= 0 {
		maxCount = maxProviderImagesPerRequest
	}
	if dropBatch <= 0 {
		dropBatch = imageDropBatch
	}
	drop := 0
	if over := total - maxCount; over > 0 {
		drop = (over + dropBatch - 1) / dropBatch * dropBatch
	}

	type imageSlot struct {
		mi   int
		bi   int
		orig ContentBlock
		next ContentBlock
	}
	slots := make([]imageSlot, 0, total)
	surviving := make([]int, 0, total)
	totalBytes := 0
	lastImageMsgIdx := -1

	seen := 0
	for mi, m := range msgs {
		for bi, b := range m.Content {
			if b.Type != BlockImage || b.Data == "" {
				continue
			}
			var next ContentBlock
			if seen < drop {
				next = ContentBlock{Type: BlockText, Text: omittedImageCountText}
			} else {
				next, _ = fitImageForProvider(b)
			}
			seen++
			slotIdx := len(slots)
			slots = append(slots, imageSlot{mi: mi, bi: bi, orig: b, next: next})
			if next.Type == BlockImage && next.Data != "" {
				surviving = append(surviving, slotIdx)
				totalBytes += len(next.Data)
				lastImageMsgIdx = mi
			}
		}
	}

	if maxTotalBytes > 0 && totalBytes > maxTotalBytes {
		over := totalBytes - maxTotalBytes
		dropTarget := over
		if dropByteBucket > 0 {
			dropTarget = ((over + dropByteBucket - 1) / dropByteBucket) * dropByteBucket
		}
		droppedBytes := 0
		remaining := surviving[:0]
		for _, idx := range surviving {
			slot := &slots[idx]
			if droppedBytes < dropTarget && slot.mi < lastImageMsgIdx {
				sz := len(slot.next.Data)
				slot.next = ContentBlock{Type: BlockText, Text: omittedImageBudgetText}
				droppedBytes += sz
				totalBytes -= sz
				continue
			}
			remaining = append(remaining, idx)
		}
		surviving = remaining

		// If images in the latest message alone exceed maxTotalBytes, squeeze them to a tighter
		// per-image budget before resorting to dropping images from the current message.
		if totalBytes > maxTotalBytes && len(surviving) > 0 {
			perImageBudget := maxTotalBytes / len(surviving)
			if perImageBudget < minCompressedImageBase64Bytes {
				perImageBudget = minCompressedImageBase64Bytes
			}
			if perImageBudget > maxTotalBytes {
				perImageBudget = maxTotalBytes
			}
			stillSurviving := surviving[:0]
			for _, idx := range surviving {
				slot := &slots[idx]
				if len(slot.next.Data) > perImageBudget {
					oldSz := len(slot.next.Data)
					squeezed, _ := fitImageToBudget(slot.orig, maxProviderImageLongEdge, maxProviderImagePixels, perImageBudget)
					slot.next = squeezed
					totalBytes -= oldSz
					if squeezed.Type == BlockImage && squeezed.Data != "" {
						totalBytes += len(squeezed.Data)
						stillSurviving = append(stillSurviving, idx)
					}
					continue
				}
				stillSurviving = append(stillSurviving, idx)
			}
			surviving = stillSurviving
		}

		// Final hard cap: drop oldest remaining images until totalBytes <= maxTotalBytes.
		for _, idx := range surviving {
			if totalBytes <= maxTotalBytes {
				break
			}
			slot := &slots[idx]
			sz := len(slot.next.Data)
			slot.next = ContentBlock{Type: BlockText, Text: omittedImageBudgetText}
			totalBytes -= sz
		}
	}

	out := msgs
	copied := false
	copiedMsg := map[int]bool{}
	for _, slot := range slots {
		if slot.next.Type == slot.orig.Type && slot.next.Data == slot.orig.Data && slot.next.MimeType == slot.orig.MimeType {
			continue
		}
		if !copied {
			out = append([]Message(nil), msgs...)
			copied = true
		}
		if !copiedMsg[slot.mi] {
			out[slot.mi].Content = append([]ContentBlock(nil), msgs[slot.mi].Content...)
			copiedMsg[slot.mi] = true
		}
		out[slot.mi].Content[slot.bi] = slot.next
	}
	return out
}

type fittedImageCacheKey struct {
	sum         [sha256.Size]byte
	maxLongEdge int
	maxPixels   int
	maxBytes    int
}

var fittedImageCache = struct {
	sync.Mutex
	entries map[fittedImageCacheKey]ContentBlock
}{entries: map[fittedImageCacheKey]ContentBlock{}}

const fittedImageCacheMax = 256

// fitImageForProvider returns an image block that satisfies provider dimension and size limits.
// Images already within limits pass through untouched (with the media type corrected to the
// detected format). Undecodable data cannot be sent to any provider, so it becomes a text
// placeholder and ok is false.
func fitImageForProvider(b ContentBlock) (ContentBlock, bool) {
	return fitImageToBudget(b, maxProviderImageLongEdge, maxProviderImagePixels, maxProviderImageBase64Bytes)
}

func fitImageToBudget(b ContentBlock, maxLongEdge, maxPixels, maxBytes int) (ContentBlock, bool) {
	cfg, format, err := image.DecodeConfig(base64.NewDecoder(base64.StdEncoding, strings.NewReader(b.Data)))
	if err != nil {
		return omittedImagePlaceholder(b.MimeType, err), false
	}
	mime := "image/" + format
	if cfg.Width <= maxLongEdge && cfg.Height <= maxLongEdge &&
		cfg.Width*cfg.Height <= maxPixels && len(b.Data) <= maxBytes {
		if b.MimeType != mime {
			b.MimeType = mime
		}
		return b, true
	}

	key := fittedImageCacheKey{
		sum:         sha256.Sum256([]byte(b.Data)),
		maxLongEdge: maxLongEdge,
		maxPixels:   maxPixels,
		maxBytes:    maxBytes,
	}
	fittedImageCache.Lock()
	cached, hit := fittedImageCache.entries[key]
	fittedImageCache.Unlock()
	if hit {
		return cached, cached.Type == BlockImage
	}

	fitted, ok := shrinkImageToBudget(b.Data, format, cfg.Width, cfg.Height, maxLongEdge, maxPixels, maxBytes)
	if !ok {
		fitted = omittedImagePlaceholder(b.MimeType, fmt.Errorf("could not shrink %dx%d %s image", cfg.Width, cfg.Height, format))
	}
	fittedImageCache.Lock()
	if len(fittedImageCache.entries) >= fittedImageCacheMax {
		fittedImageCache.entries = map[fittedImageCacheKey]ContentBlock{}
	}
	fittedImageCache.entries[key] = fitted
	fittedImageCache.Unlock()
	return fitted, ok
}

// shrinkImagesForEmergencyBudget aggressively downscales and re-encodes every image in msgs so the
// entire conversation stays within a strict emergency payload budget (used when recovering from HTTP 413).
func shrinkImagesForEmergencyBudget(msgs []Message, maxLongEdge, maxPerImageBytes, maxTotalBytes int) ([]Message, int, int64) {
	type slot struct {
		mi   int
		bi   int
		orig ContentBlock
		next ContentBlock
	}
	var slots []slot
	var surviving []int
	totalBytes := 0
	for mi, m := range msgs {
		for bi, b := range m.Content {
			if b.Type != BlockImage || b.Data == "" {
				continue
			}
			fitted, _ := fitImageToBudget(b, maxLongEdge, maxLongEdge*maxLongEdge, maxPerImageBytes)
			idx := len(slots)
			slots = append(slots, slot{mi: mi, bi: bi, orig: b, next: fitted})
			if fitted.Type == BlockImage && fitted.Data != "" {
				surviving = append(surviving, idx)
				totalBytes += len(fitted.Data)
			}
		}
	}
	if len(slots) == 0 {
		return msgs, 0, 0
	}
	if maxTotalBytes > 0 && totalBytes > maxTotalBytes {
		for _, idx := range surviving {
			if totalBytes <= maxTotalBytes {
				break
			}
			sz := len(slots[idx].next.Data)
			slots[idx].next = ContentBlock{Type: BlockText, Text: omittedImageBudgetText}
			totalBytes -= sz
		}
	}
	out := msgs
	copied := false
	copiedMsg := map[int]bool{}
	changed := 0
	var saved int64
	for _, s := range slots {
		if s.next.Type == s.orig.Type && s.next.Data == s.orig.Data && s.next.MimeType == s.orig.MimeType {
			continue
		}
		if !copied {
			out = append([]Message(nil), msgs...)
			copied = true
		}
		if !copiedMsg[s.mi] {
			out[s.mi].Content = append([]ContentBlock(nil), msgs[s.mi].Content...)
			copiedMsg[s.mi] = true
		}
		out[s.mi].Content[s.bi] = s.next
		changed++
		if delta := int64(len(s.orig.Data) - len(s.next.Data)); delta > 0 {
			saved += delta
		}
	}
	return out, changed, saved
}

func omittedImagePlaceholder(mime string, err error) ContentBlock {
	if mime == "" {
		mime = "unknown type"
	}
	return ContentBlock{Type: BlockText, Text: fmt.Sprintf("[image omitted: %s could not be prepared for the model: %v]", mime, err)}
}

func shrinkImageToBudget(data, format string, w, h, maxLongEdge, maxPixels, maxBytes int) (ContentBlock, bool) {
	raw, err := base64.StdEncoding.DecodeString(data)
	if err != nil {
		return ContentBlock{}, false
	}
	src, _, err := image.Decode(bytes.NewReader(raw))
	if err != nil {
		return ContentBlock{}, false
	}
	tw, th := fitDimensionsFor(w, h, maxLongEdge, maxPixels)
	for attempt := 0; attempt < 8 && tw > 0 && th > 0; attempt++ {
		scaled := src
		if tw != w || th != h {
			dst := image.NewRGBA(image.Rect(0, 0, tw, th))
			xdraw.CatmullRom.Scale(dst, dst.Bounds(), src, src.Bounds(), xdraw.Src, nil)
			scaled = dst
		}
		if format != "jpeg" {
			if enc, ok := encodeWithinLimit(func(buf *bytes.Buffer) error { return png.Encode(buf, scaled) }, maxBytes); ok {
				return ContentBlock{Type: BlockImage, MimeType: "image/png", Data: enc}, true
			}
		}
		flat := flattenOnWhite(scaled)
		for _, q := range []int{90, 80, 65, 50} {
			if enc, ok := encodeWithinLimit(func(buf *bytes.Buffer) error { return jpeg.Encode(buf, flat, &jpeg.Options{Quality: q}) }, maxBytes); ok {
				return ContentBlock{Type: BlockImage, MimeType: "image/jpeg", Data: enc}, true
			}
		}
		tw, th = tw*3/4, th*3/4
	}
	return ContentBlock{}, false
}

// fitDimensions scales (w, h) down, preserving aspect ratio, to satisfy the long-edge and
// total-pixel caps.
func fitDimensions(w, h int) (int, int) {
	return fitDimensionsFor(w, h, maxProviderImageLongEdge, maxProviderImagePixels)
}

func fitDimensionsFor(w, h, maxLongEdge, maxPixels int) (int, int) {
	scale := 1.0
	if long := max(w, h); long > maxLongEdge {
		scale = float64(maxLongEdge) / float64(long)
	}
	if px := float64(w) * float64(h) * scale * scale; px > float64(maxPixels) {
		scale *= math.Sqrt(float64(maxPixels) / px)
	}
	if scale >= 1 {
		return w, h
	}
	return max(1, int(float64(w)*scale)), max(1, int(float64(h)*scale))
}

func encodeWithinLimit(encode func(*bytes.Buffer) error, maxBytes int) (string, bool) {
	var buf bytes.Buffer
	if err := encode(&buf); err != nil {
		return "", false
	}
	if base64.StdEncoding.EncodedLen(buf.Len()) > maxBytes {
		return "", false
	}
	return base64.StdEncoding.EncodeToString(buf.Bytes()), true
}

// flattenOnWhite composites transparent pixels onto white before JPEG encoding, which has no alpha.
func flattenOnWhite(src image.Image) image.Image {
	dst := image.NewRGBA(src.Bounds())
	draw.Draw(dst, dst.Bounds(), &image.Uniform{C: color.White}, image.Point{}, draw.Src)
	draw.Draw(dst, dst.Bounds(), src, src.Bounds().Min, draw.Over)
	return dst
}
