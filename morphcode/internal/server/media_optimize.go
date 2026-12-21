package server

import (
	"bytes"
	containerList "container/list"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"image"
	"image/gif"
	"image/jpeg"
	"image/png"
	"math"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"sync"

	"golang.org/x/image/draw"
	_ "golang.org/x/image/webp"
)

const (
	defaultPreviewMaxDim   = 1600
	minPreviewMaxDim       = 256
	maxPreviewMaxDim       = 2400
	previewSkipSmallBytes  = 120 * 1024
	previewJPEGQuality     = 82
	rawPreviewCacheMaxItem = 64
	rawPreviewCacheMaxByte = 24 * 1024 * 1024
)

var svgViewBoxRe = regexp.MustCompile(`(?i)viewBox\s*=\s*["']\s*[-\d.]+\s+[-\d.]+\s+([\d.]+)\s+([\d.]+)\s*["']`)

func clampPreviewMaxDim(requested int) int {
	if requested <= 0 {
		return defaultPreviewMaxDim
	}
	if requested < minPreviewMaxDim {
		return minPreviewMaxDim
	}
	if requested > maxPreviewMaxDim {
		return maxPreviewMaxDim
	}
	return requested
}

func shortContentHash(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:8])
}

func isSVGMimeOrBytes(mimeType string, data []byte) bool {
	if strings.Contains(strings.ToLower(mimeType), "svg") {
		return true
	}
	n := len(data)
	if n > 512 {
		n = 512
	}
	prefix := strings.ToLower(string(data[:n]))
	return strings.Contains(prefix, "<svg")
}

// inspectImageDimensions returns oriented (width, height) for PNG, JPEG, GIF, WebP, or SVG bytes.
func inspectImageDimensions(data []byte, mimeType string) (int, int) {
	if len(data) == 0 {
		return 0, 0
	}
	if isSVGMimeOrBytes(mimeType, data) {
		n := len(data)
		if n > 4096 {
			n = 4096
		}
		if m := svgViewBoxRe.FindSubmatch(data[:n]); len(m) == 3 {
			w, errW := strconv.ParseFloat(string(m[1]), 64)
			h, errH := strconv.ParseFloat(string(m[2]), 64)
			if errW == nil && errH == nil && w > 0 && h > 0 {
				return int(math.Round(w)), int(math.Round(h))
			}
		}
		return 0, 0
	}
	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return 0, 0
	}
	w, h := cfg.Width, cfg.Height
	if format == "jpeg" {
		if ori := jpegEXIFOrientation(data); ori >= 5 && ori <= 8 {
			w, h = h, w
		}
	}
	return w, h
}

// jpegEXIFOrientation extracts EXIF Orientation (1..8) from a JPEG APP1 segment. Returns 1 when absent.
func jpegEXIFOrientation(data []byte) int {
	if len(data) < 4 || data[0] != 0xFF || data[1] != 0xD8 {
		return 1
	}
	pos := 2
	for pos+4 <= len(data) {
		if data[pos] != 0xFF {
			return 1
		}
		for pos < len(data) && data[pos] == 0xFF {
			pos++
		}
		if pos >= len(data) {
			return 1
		}
		marker := data[pos]
		pos++
		if marker == 0xD9 || marker == 0xDA { // EOI or SOS
			return 1
		}
		if pos+2 > len(data) {
			return 1
		}
		segLen := int(binary.BigEndian.Uint16(data[pos : pos+2]))
		if segLen < 2 || pos+segLen > len(data) {
			return 1
		}
		if marker == 0xE1 && segLen >= 16 {
			seg := data[pos+2 : pos+segLen]
			if bytes.HasPrefix(seg, []byte("Exif\x00\x00")) {
				tiff := seg[6:]
				if ori := parseTIFFOrientation(tiff); ori >= 1 && ori <= 8 {
					return ori
				}
			}
		}
		pos += segLen
	}
	return 1
}

func parseTIFFOrientation(tiff []byte) int {
	if len(tiff) < 8 {
		return 1
	}
	var bo binary.ByteOrder
	switch string(tiff[:2]) {
	case "II":
		bo = binary.LittleEndian
	case "MM":
		bo = binary.BigEndian
	default:
		return 1
	}
	if bo.Uint16(tiff[2:4]) != 42 {
		return 1
	}
	ifdOff := int(bo.Uint32(tiff[4:8]))
	if ifdOff < 0 || ifdOff+2 > len(tiff) {
		return 1
	}
	count := int(bo.Uint16(tiff[ifdOff : ifdOff+2]))
	off := ifdOff + 2
	for i := 0; i < count; i++ {
		if off+12 > len(tiff) {
			break
		}
		tag := bo.Uint16(tiff[off : off+2])
		typ := bo.Uint16(tiff[off+2 : off+4])
		if tag == 0x0112 && typ == 3 { // Orientation (SHORT)
			return int(bo.Uint16(tiff[off+8 : off+10]))
		}
		off += 12
	}
	return 1
}

func applyEXIFOrientation(src image.Image, ori int) image.Image {
	if ori <= 1 || ori > 8 {
		return src
	}
	b := src.Bounds()
	w, h := b.Dx(), b.Dy()
	var dst *image.NRGBA
	if ori >= 5 {
		dst = image.NewNRGBA(image.Rect(0, 0, h, w))
	} else {
		dst = image.NewNRGBA(image.Rect(0, 0, w, h))
	}
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			c := src.At(b.Min.X+x, b.Min.Y+y)
			switch ori {
			case 2: // flip horizontal
				dst.Set(w-1-x, y, c)
			case 3: // rotate 180
				dst.Set(w-1-x, h-1-y, c)
			case 4: // flip vertical
				dst.Set(x, h-1-y, c)
			case 5: // transpose
				dst.Set(y, x, c)
			case 6: // rotate 90 CW
				dst.Set(h-1-y, x, c)
			case 7: // transverse
				dst.Set(h-1-y, w-1-x, c)
			case 8: // rotate 270 CW
				dst.Set(y, w-1-x, c)
			}
		}
	}
	return dst
}

func imageHasTransparency(img image.Image) bool {
	if o, ok := img.(interface{ Opaque() bool }); ok {
		return !o.Opaque()
	}
	b := img.Bounds()
	// Stride sample for speed on large images, checking every pixel on smaller ones.
	stepX := max(1, b.Dx()/64)
	stepY := max(1, b.Dy()/64)
	for y := b.Min.Y; y < b.Max.Y; y += stepY {
		for x := b.Min.X; x < b.Max.X; x += stepX {
			_, _, _, a := img.At(x, y).RGBA()
			if a < 0xFFFF {
				return true
			}
		}
	}
	return false
}

// generateImagePreview produces a lightweight inline chat preview (resized to at most maxDim on the
// long edge, JPEG q82 for opaque images, optimized PNG for transparent images).
// Preserves SVGs, animated GIFs, and already-small images without bloating bytes.
func generateImagePreview(data []byte, mimeType string, maxDim int) ([]byte, string, bool) {
	if len(data) == 0 {
		return data, mimeType, false
	}
	maxDim = clampPreviewMaxDim(maxDim)
	if isSVGMimeOrBytes(mimeType, data) {
		return data, "image/svg+xml", false
	}
	// Preserve animated GIFs untouched.
	if strings.EqualFold(mimeType, "image/gif") || bytes.HasPrefix(data, []byte("GIF8")) {
		if g, err := gif.DecodeAll(bytes.NewReader(data)); err == nil && len(g.Image) > 1 {
			return data, "image/gif", false
		}
	}

	cfg, format, err := image.DecodeConfig(bytes.NewReader(data))
	if err != nil || cfg.Width <= 0 || cfg.Height <= 0 {
		return data, mimeType, false
	}
	ori := 1
	if format == "jpeg" {
		ori = jpegEXIFOrientation(data)
	}
	origW, origH := cfg.Width, cfg.Height
	if ori >= 5 && ori <= 8 {
		origW, origH = origH, origW
	}
	needsResize := origW > maxDim || origH > maxDim
	if !needsResize && len(data) <= previewSkipSmallBytes {
		return data, mimeType, false
	}

	img, _, err := image.Decode(bytes.NewReader(data))
	if err != nil {
		return data, mimeType, false
	}
	if ori > 1 {
		img = applyEXIFOrientation(img, ori)
	}

	bounds := img.Bounds()
	w, h := bounds.Dx(), bounds.Dy()
	outImg := img
	if w > maxDim || h > maxDim {
		var dstW, dstH int
		if w >= h {
			dstW = maxDim
			dstH = max(1, int(math.Round(float64(h)*float64(maxDim)/float64(w))))
		} else {
			dstH = maxDim
			dstW = max(1, int(math.Round(float64(w)*float64(maxDim)/float64(h))))
		}
		dst := image.NewNRGBA(image.Rect(0, 0, dstW, dstH))
		if max(w, h) > 4096 {
			draw.ApproxBiLinear.Scale(dst, dst.Bounds(), img, bounds, draw.Over, nil)
		} else {
			draw.CatmullRom.Scale(dst, dst.Bounds(), img, bounds, draw.Over, nil)
		}
		outImg = dst
	}

	transparent := imageHasTransparency(outImg)
	var buf bytes.Buffer
	var outMime string
	if transparent {
		enc := png.Encoder{CompressionLevel: png.BestCompression}
		if err := enc.Encode(&buf, outImg); err != nil {
			return data, mimeType, false
		}
		outMime = "image/png"
	} else {
		if err := jpeg.Encode(&buf, outImg, &jpeg.Options{Quality: previewJPEGQuality}); err != nil {
			return data, mimeType, false
		}
		outMime = "image/jpeg"
	}

	encoded := buf.Bytes()
	if len(encoded) == 0 {
		return data, mimeType, false
	}
	// Never return a larger file if we did not shrink pixel dimensions.
	if !needsResize && len(encoded) >= len(data) {
		return data, mimeType, false
	}
	// Even when resized, if re-encoding somehow bloated a heavily compressed image (e.g. tiny WebP), keep original.
	if len(encoded) >= len(data) && max(origW, origH) <= maxDim*2 {
		return data, mimeType, false
	}
	return encoded, outMime, true
}

type artifactMediaSnapshot struct {
	SnapshotPath  string
	ThumbPath     string
	ThumbMimeType string
	ContentHash   string
	ImageWidth    int
	ImageHeight   int
}

// snapshotArtifactImage writes a durable original snapshot and pre-generated lightweight preview
// under `<dataRoot>/artifact-media/<artID>/` so chat images stay intact even after worktrees are deleted
// and load at preview size with zero runtime re-encoding.
func snapshotArtifactImage(dataRoot, artID, existingFilePath, mimeType string, raw []byte) artifactMediaSnapshot {
	w, h := inspectImageDimensions(raw, mimeType)
	hash := shortContentHash(raw)
	snap := artifactMediaSnapshot{
		ContentHash: hash,
		ImageWidth:  w,
		ImageHeight: h,
	}
	root := strings.TrimSpace(dataRoot)
	if root == "" || strings.TrimSpace(artID) == "" || len(raw) == 0 {
		return snap
	}
	mediaDir := filepath.Join(root, "artifact-media", sanitizeUploadFilename(artID))
	if err := os.MkdirAll(mediaDir, 0o700); err != nil {
		return snap
	}
	// Reuse existing file when it already lives inside DataRoot (e.g. turn-images persisted from data: URI);
	// otherwise copy original bytes into DataRoot so deleting the workspace/worktree cannot break chat history.
	if existingFilePath != "" && pathWithinRoot(existingFilePath, root) {
		snap.SnapshotPath = existingFilePath
	} else {
		origPath := filepath.Join(mediaDir, "orig"+extForImageMime(mimeType))
		if err := os.WriteFile(origPath, raw, 0o600); err == nil {
			snap.SnapshotPath = origPath
		}
	}
	if preview, pMime, changed := generateImagePreview(raw, mimeType, defaultPreviewMaxDim); changed && len(preview) > 0 {
		thumbPath := filepath.Join(mediaDir, "preview"+extForImageMime(pMime))
		if err := os.WriteFile(thumbPath, preview, 0o600); err == nil {
			snap.ThumbPath = thumbPath
			snap.ThumbMimeType = pMime
		}
	}
	return snap
}

type rawPreviewCacheEntry struct {
	key  string
	data []byte
	mime string
}

type rawPreviewLRU struct {
	mu       sync.Mutex
	maxItems int
	maxBytes int
	bytes    int
	order    *containerList.List
	entries  map[string]*containerList.Element
}

func newRawPreviewLRU(maxItems, maxBytes int) *rawPreviewLRU {
	return &rawPreviewLRU{
		maxItems: maxItems,
		maxBytes: maxBytes,
		order:    containerList.New(),
		entries:  make(map[string]*containerList.Element, maxItems),
	}
}

func (c *rawPreviewLRU) Get(key string) ([]byte, string, bool) {
	c.mu.Lock()
	defer c.mu.Unlock()
	el, ok := c.entries[key]
	if !ok {
		return nil, "", false
	}
	c.order.MoveToFront(el)
	e := el.Value.(*rawPreviewCacheEntry)
	return e.data, e.mime, true
}

func (c *rawPreviewLRU) Put(key string, data []byte, mimeType string) {
	if len(data) == 0 || len(data) > c.maxBytes/2 {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if el, ok := c.entries[key]; ok {
		old := el.Value.(*rawPreviewCacheEntry)
		c.bytes -= len(old.data)
		old.data = data
		old.mime = mimeType
		c.bytes += len(data)
		c.order.MoveToFront(el)
	} else {
		el := c.order.PushFront(&rawPreviewCacheEntry{key: key, data: data, mime: mimeType})
		c.entries[key] = el
		c.bytes += len(data)
	}
	for (c.order.Len() > c.maxItems || c.bytes > c.maxBytes) && c.order.Len() > 0 {
		back := c.order.Back()
		if back == nil {
			break
		}
		e := back.Value.(*rawPreviewCacheEntry)
		c.bytes -= len(e.data)
		delete(c.entries, e.key)
		c.order.Remove(back)
	}
}

var globalRawPreviewCache = newRawPreviewLRU(rawPreviewCacheMaxItem, rawPreviewCacheMaxByte)
