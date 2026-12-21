package server

import (
	"bytes"
	"image"
	"image/color"
	"image/gif"
	"image/png"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
	"github.com/anymorph-ai/morph-code/morphcode/internal/store"
)

func makeOpaquePNG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	// Realistic gradient + subtle deterministic noise so PNG doesn't collapse to a tiny periodic pattern,
	// closely matching real Retina UI screenshots and photos.
	var rng uint32 = 0x12345678
	for y := 0; y < h; y++ {
		baseR := uint8((y * 200) / max(1, h))
		for x := 0; x < w; x++ {
			rng = rng*1664525 + 1013904223
			noise := uint8((rng >> 24) & 0x0F)
			baseG := uint8((x * 180) / max(1, w))
			img.SetRGBA(x, y, color.RGBA{
				R: baseR + noise,
				G: baseG + noise,
				B: uint8(100 + ((x+y)/16)%120) + noise,
				A: 255,
			})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func makeTransparentPNG(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewNRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			alpha := uint8(255)
			if x < w/4 {
				alpha = 0
			}
			img.SetNRGBA(x, y, color.NRGBA{R: uint8(x % 256), G: uint8(y % 256), B: 180, A: alpha})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func tinyPNGBytes(t *testing.T, w, h int) []byte {
	t.Helper()
	img := image.NewRGBA(image.Rect(0, 0, w, h))
	for y := 0; y < h; y++ {
		for x := 0; x < w; x++ {
			img.SetRGBA(x, y, color.RGBA{R: 40, G: 120, B: 200, A: 255})
		}
	}
	var buf bytes.Buffer
	if err := png.Encode(&buf, img); err != nil {
		t.Fatal(err)
	}
	return buf.Bytes()
}

func TestGenerateImagePreview_LargeOpaquePNGToJPEG(t *testing.T) {
	raw := makeOpaquePNG(t, 2400, 1500)
	w, h := inspectImageDimensions(raw, "image/png")
	if w != 2400 || h != 1500 {
		t.Fatalf("expected 2400x1500, got %dx%d", w, h)
	}

	preview, pMime, changed := generateImagePreview(raw, "image/png", 1200)
	if !changed {
		t.Fatalf("expected large opaque PNG to be resized & compressed")
	}
	if pMime != "image/jpeg" {
		t.Fatalf("expected image/jpeg preview for opaque screenshot, got %q", pMime)
	}
	if len(preview) >= len(raw) {
		t.Fatalf("expected preview (%d bytes) to be smaller than raw (%d bytes)", len(preview), len(raw))
	}
	pw, ph := inspectImageDimensions(preview, pMime)
	if pw != 1200 || ph != 750 {
		t.Fatalf("expected preview 1200x750, got %dx%d", pw, ph)
	}
}

func TestGenerateImagePreview_TransparentPNGPreservesAlpha(t *testing.T) {
	raw := makeTransparentPNG(t, 2000, 1000)
	preview, pMime, changed := generateImagePreview(raw, "image/png", 1000)
	if !changed {
		t.Fatalf("expected large transparent PNG to be resized")
	}
	if pMime != "image/png" {
		t.Fatalf("expected image/png to preserve transparency, got %q", pMime)
	}
	pw, ph := inspectImageDimensions(preview, pMime)
	if pw != 1000 || ph != 500 {
		t.Fatalf("expected 1000x500, got %dx%d", pw, ph)
	}
}

func TestGenerateImagePreview_PassthroughSmallSVGAndAnimatedGIF(t *testing.T) {
	// 1. Small raster image passes through untouched.
	small := tinyPNGBytes(t, 64, 64)
	out, mime, changed := generateImagePreview(small, "image/png", 1600)
	if changed || !bytes.Equal(out, small) || mime != "image/png" {
		t.Fatalf("expected small image passthrough, got changed=%v mime=%q", changed, mime)
	}

	// 2. SVG passes through untouched and inspects viewBox dimensions.
	svg := []byte(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 450"><rect width="800" height="450"/></svg>`)
	sw, sh := inspectImageDimensions(svg, "image/svg+xml")
	if sw != 800 || sh != 450 {
		t.Fatalf("expected SVG viewBox 800x450, got %dx%d", sw, sh)
	}
	svgOut, svgMime, svgChanged := generateImagePreview(svg, "image/svg+xml", 400)
	if svgChanged || svgMime != "image/svg+xml" || !bytes.Equal(svgOut, svg) {
		t.Fatalf("expected SVG passthrough")
	}

	// 3. Animated GIF passes through untouched even when large.
	pal := color.Palette{color.Black, color.White}
	f1 := image.NewPaletted(image.Rect(0, 0, 20, 20), pal)
	f2 := image.NewPaletted(image.Rect(0, 0, 20, 20), pal)
	var gifBuf bytes.Buffer
	if err := gif.EncodeAll(&gifBuf, &gif.GIF{
		Image: []*image.Paletted{f1, f2},
		Delay: []int{10, 10},
	}); err != nil {
		t.Fatal(err)
	}
	gifOut, gifMime, gifChanged := generateImagePreview(gifBuf.Bytes(), "image/gif", 10)
	if gifChanged || gifMime != "image/gif" || !bytes.Equal(gifOut, gifBuf.Bytes()) {
		t.Fatalf("expected animated GIF passthrough")
	}
}

func TestSnapshotArtifactImage_SurvivesSourceDeletion(t *testing.T) {
	dataRoot := t.TempDir()
	workDir := t.TempDir()
	srcPath := workDir + "/shot.png"
	raw := makeOpaquePNG(t, 2000, 1200)
	if err := os.WriteFile(srcPath, raw, 0o644); err != nil {
		t.Fatal(err)
	}
	snap := snapshotArtifactImage(dataRoot, "cart-snap-1", srcPath, "image/png", raw)
	if snap.SnapshotPath == "" || snap.ThumbPath == "" || snap.ContentHash == "" {
		t.Fatalf("expected snapshot, thumb, and hash, got %+v", snap)
	}
	if snap.ImageWidth != 2000 || snap.ImageHeight != 1200 {
		t.Fatalf("expected 2000x1200, got %dx%d", snap.ImageWidth, snap.ImageHeight)
	}
	// Delete original workspace file and verify snapshot + thumb remain readable.
	_ = os.Remove(srcPath)
	snapBytes, err := os.ReadFile(snap.SnapshotPath)
	if err != nil || !bytes.Equal(snapBytes, raw) {
		t.Fatalf("snapshot missing or corrupted after source removal: err=%v", err)
	}
	thumbBytes, err := os.ReadFile(snap.ThumbPath)
	if err != nil || len(thumbBytes) == 0 || len(thumbBytes) >= len(raw) {
		t.Fatalf("thumb missing or not smaller than raw: err=%v thumb=%d raw=%d", err, len(thumbBytes), len(raw))
	}
}

func TestHandleGetArtifactContent_PreviewOriginalSnapshotAndETag(t *testing.T) {
	dataRoot := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	srv := &Server{store: st, opts: Options{DataRoot: dataRoot}}

	workDir := t.TempDir()
	shotPath := filepath.Join(workDir, "screen.png")
	raw := makeOpaquePNG(t, 2400, 1440)
	if err := os.WriteFile(shotPath, raw, 0o644); err != nil {
		t.Fatal(err)
	}

	blocks := srv.collectTurnImages("proj-1", "thr-1", "aaron", workDir, "![Screen](screen.png)", time.Now().Add(-time.Second), nil)
	if len(blocks) != 1 {
		t.Fatalf("expected 1 block, got %+v", blocks)
	}
	blk := blocks[0]
	if blk.ImageWidth != 2400 || blk.ImageHeight != 1440 {
		t.Fatalf("expected dimensions 2400x1440 on block, got %dx%d", blk.ImageWidth, blk.ImageHeight)
	}
	if !strings.Contains(blk.ImageURL, "?v=") {
		t.Fatalf("expected content-hashed immutable URL, got %q", blk.ImageURL)
	}

	// Remove the original file in workDir to prove snapshot survival.
	_ = os.Remove(shotPath)

	// 1. Default request returns lightweight preview + immutable Cache-Control + ETag.
	req := httptest.NewRequest(http.MethodGet, blk.ImageURL, nil)
	req.SetPathValue("id", blk.ArtifactID)
	req.Header.Set("X-Morph-Member", "aaron")
	rec := httptest.NewRecorder()
	srv.handleGetArtifactContent(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("preview status=%d body=%s", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("X-Morph-Image-Variant") != "preview" {
		t.Fatalf("expected preview variant header, got %q", rec.Header().Get("X-Morph-Image-Variant"))
	}
	if !strings.Contains(rec.Header().Get("Cache-Control"), "immutable") {
		t.Fatalf("expected immutable Cache-Control, got %q", rec.Header().Get("Cache-Control"))
	}
	if rec.Body.Len() >= len(raw) {
		t.Fatalf("expected preview (%d bytes) smaller than raw (%d bytes)", rec.Body.Len(), len(raw))
	}
	etag := rec.Header().Get("ETag")
	if etag == "" {
		t.Fatalf("expected non-empty ETag")
	}

	// 2. Conditional GET with matching ETag returns 304 Not Modified.
	req304 := httptest.NewRequest(http.MethodGet, blk.ImageURL, nil)
	req304.SetPathValue("id", blk.ArtifactID)
	req304.Header.Set("X-Morph-Member", "aaron")
	req304.Header.Set("If-None-Match", etag)
	rec304 := httptest.NewRecorder()
	srv.handleGetArtifactContent(rec304, req304)
	if rec304.Code != http.StatusNotModified {
		t.Fatalf("expected 304 Not Modified, got %d", rec304.Code)
	}

	// 3. `?full=1` returns exact original bytes from snapshot.
	reqFull := httptest.NewRequest(http.MethodGet, blk.ImageURL+"&full=1", nil)
	reqFull.SetPathValue("id", blk.ArtifactID)
	reqFull.Header.Set("X-Morph-Member", "aaron")
	recFull := httptest.NewRecorder()
	srv.handleGetArtifactContent(recFull, reqFull)
	if recFull.Code != http.StatusOK {
		t.Fatalf("full status=%d", recFull.Code)
	}
	if recFull.Header().Get("X-Morph-Image-Variant") != "original" {
		t.Fatalf("expected original variant, got %q", recFull.Header().Get("X-Morph-Image-Variant"))
	}
	if !bytes.Equal(recFull.Body.Bytes(), raw) {
		t.Fatalf("expected exact original bytes (%d), got %d", len(raw), recFull.Body.Len())
	}
}

func TestHandleReadRawFile_GitHubRepoURLFallbackAndPreview(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git required")
	}
	dataRoot := t.TempDir()
	st, err := store.NewStore(filepath.Join(dataRoot, "state.db"))
	if err != nil {
		t.Fatal(err)
	}
	repoDir := t.TempDir()
	runTestGit(t, repoDir, "init")
	runTestGit(t, repoDir, "remote", "add", "origin", "https://github.com/anymorph-ai/sneaky.git")
	imgPath := filepath.Join(repoDir, "apps", "macos", "Preview", "after.png")
	if err := os.MkdirAll(filepath.Dir(imgPath), 0o755); err != nil {
		t.Fatal(err)
	}
	raw := makeOpaquePNG(t, 2200, 1320)
	if err := os.WriteFile(imgPath, raw, 0o644); err != nil {
		t.Fatal(err)
	}
	runTestGit(t, repoDir, "add", ".")
	runTestGit(t, repoDir, "commit", "-m", "add preview")
	shaOut, err := exec.Command("git", "-C", repoDir, "rev-parse", "--short=7", "HEAD").Output()
	if err != nil {
		t.Fatal(err)
	}
	sha := strings.TrimSpace(string(shaOut))

	proj, err := st.CreateProject(model.Project{
		MemberID:      "aaron",
		Name:          "sneaky",
		WorkspacePath: repoDir,
	})
	if err != nil {
		t.Fatal(err)
	}
	srv := &Server{store: st, opts: Options{DataRoot: dataRoot}}

	ghURL := "https://github.com/anymorph-ai/sneaky/blob/" + sha + "/apps/macos/Preview/after.png?raw=true"

	// 1. collectTurnImages discovers and snapshots the GitHub URL image.
	blocks := srv.collectTurnImages(proj.ID, "thr-1", "aaron", repoDir, "![After]("+ghURL+")", time.Now().Add(-time.Second), nil)
	if len(blocks) != 1 || blocks[0].SourceURL != ghURL || blocks[0].ImageWidth != 2200 {
		t.Fatalf("expected GitHub URL image collected with dimensions, got %+v", blocks)
	}

	// 2. handleReadRawFile serves an existing message's GitHub URL with ?w=1200 preview optimization + immutable cache.
	q := url.Values{}
	q.Set("projectId", proj.ID)
	q.Set("path", ghURL)
	q.Set("w", "1200")
	req := httptest.NewRequest(http.MethodGet, "/v1/code/files/raw?"+q.Encode(), nil)
	req.Header.Set("X-Morph-Member", "aaron")
	rec := httptest.NewRecorder()
	srv.handleReadRawFile(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for local GitHub URL fallback, got %d: %s", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("X-Morph-Image-Variant") != "preview" {
		t.Fatalf("expected preview variant, got %q", rec.Header().Get("X-Morph-Image-Variant"))
	}
	if !strings.Contains(rec.Header().Get("Cache-Control"), "immutable") {
		t.Fatalf("expected immutable Cache-Control for SHA GitHub URL, got %q", rec.Header().Get("Cache-Control"))
	}
	if rec.Body.Len() >= len(raw) {
		t.Fatalf("expected optimized preview smaller than raw (%d vs %d)", rec.Body.Len(), len(raw))
	}
}
