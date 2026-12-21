package agent

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf8"
)

func TestTrimIncompleteTrailingUTF8(t *testing.T) {
	tests := []struct {
		name string
		in   []byte
		want []byte
	}{
		{
			name: "empty",
			in:   []byte{},
			want: []byte{},
		},
		{
			name: "ascii unchanged",
			in:   []byte("hello world"),
			want: []byte("hello world"),
		},
		{
			name: "complete 2-byte rune unchanged",
			in:   []byte("cafe\xc3\xa9"),
			want: []byte("cafe\xc3\xa9"),
		},
		{
			name: "complete 3-byte korean rune unchanged",
			in:   []byte("abc가"),
			want: []byte("abc가"),
		},
		{
			name: "complete 4-byte emoji unchanged",
			in:   []byte("abc🚀"),
			want: []byte("abc🚀"),
		},
		{
			name: "incomplete 2-byte lead trimmed",
			in:   []byte{'a', 'b', 0xC3},
			want: []byte{'a', 'b'},
		},
		{
			name: "incomplete 3-byte lead trimmed",
			in:   []byte{'a', 'b', 0xEA},
			want: []byte{'a', 'b'},
		},
		{
			name: "incomplete 3-byte two-byte prefix trimmed",
			in:   []byte{'a', 'b', 0xEA, 0xB0},
			want: []byte{'a', 'b'},
		},
		{
			name: "incomplete 4-byte one-byte prefix trimmed",
			in:   []byte{'a', 'b', 0xF0},
			want: []byte{'a', 'b'},
		},
		{
			name: "incomplete 4-byte two-byte prefix trimmed",
			in:   []byte{'a', 'b', 0xF0, 0x9F},
			want: []byte{'a', 'b'},
		},
		{
			name: "incomplete 4-byte three-byte prefix trimmed",
			in:   []byte{'a', 'b', 0xF0, 0x9F, 0x9A},
			want: []byte{'a', 'b'},
		},
		{
			name: "invalid 0xFF not stripped",
			in:   []byte{'a', 'b', 0xFF},
			want: []byte{'a', 'b', 0xFF},
		},
		{
			name: "invalid overlong 2-byte lead 0xC0 not stripped",
			in:   []byte{'a', 'b', 0xC0},
			want: []byte{'a', 'b', 0xC0},
		},
		{
			name: "invalid overlong 3-byte prefix 0xE0 0x80 not stripped",
			in:   []byte{'a', 'b', 0xE0, 0x80},
			want: []byte{'a', 'b', 0xE0, 0x80},
		},
		{
			name: "invalid surrogate prefix 0xED 0xA0 not stripped",
			in:   []byte{'a', 'b', 0xED, 0xA0},
			want: []byte{'a', 'b', 0xED, 0xA0},
		},
		{
			name: "invalid overlong 4-byte prefix 0xF0 0x80 not stripped",
			in:   []byte{'a', 'b', 0xF0, 0x80},
			want: []byte{'a', 'b', 0xF0, 0x80},
		},
		{
			name: "invalid out-of-range 4-byte prefix 0xF4 0x90 not stripped",
			in:   []byte{'a', 'b', 0xF4, 0x90},
			want: []byte{'a', 'b', 0xF4, 0x90},
		},
		{
			name: "stray continuation after ASCII not stripped",
			in:   []byte{'a', 'b', 0x80},
			want: []byte{'a', 'b', 0x80},
		},
		{
			name: "two stray continuations after ASCII not stripped",
			in:   []byte{'a', 'b', 0x80, 0x80},
			want: []byte{'a', 'b', 0x80, 0x80},
		},
		{
			name: "only continuation bytes not stripped",
			in:   []byte{0x80, 0x80},
			want: []byte{0x80, 0x80},
		},
		{
			name: "complete 2-byte rune plus stray continuation not stripped",
			in:   []byte{'a', 0xC2, 0x80, 0x80},
			want: []byte{'a', 0xC2, 0x80, 0x80},
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			got := trimIncompleteTrailingUTF8(tc.in)
			if !bytes.Equal(got, tc.want) {
				t.Fatalf("trimIncompleteTrailingUTF8(%x) = %x, want %x", tc.in, got, tc.want)
			}
		})
	}
}

func makeASCIIPrefix(n int) []byte {
	buf := make([]byte, n)
	for i := 0; i < n; i++ {
		if (i+1)%64 == 0 {
			buf[i] = '\n'
		} else {
			buf[i] = 'a'
		}
	}
	return buf
}

func TestReadToolValidUTF8Straddling8KBBoundary(t *testing.T) {
	cases := []struct {
		name       string
		startIndex int
		runeStr    string
	}{
		{name: "korean_3byte_at_8190", startIndex: 8190, runeStr: "가"},
		{name: "korean_3byte_at_8191", startIndex: 8191, runeStr: "한"},
		{name: "emoji_4byte_at_8189", startIndex: 8189, runeStr: "🚀"},
		{name: "emoji_4byte_at_8190", startIndex: 8190, runeStr: "😀"},
		{name: "emoji_4byte_at_8191", startIndex: 8191, runeStr: "🎉"},
		{name: "latin_2byte_at_8191", startIndex: 8191, runeStr: "é"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			env := ToolEnv{WorkspacePath: dir, FileTracker: NewFileReadTracker()}

			var content bytes.Buffer
			content.Write(makeASCIIPrefix(tc.startIndex))
			content.WriteString(tc.runeStr)
			content.WriteString("\n마커_한국어_TAIL_LINE\n")
			data := content.Bytes()

			if !utf8.Valid(data) {
				t.Fatalf("test fixture must be valid UTF-8")
			}
			if utf8.Valid(data[:8192]) {
				t.Fatalf("test fixture did not straddle 8192-byte boundary (start=%d, runeLen=%d)", tc.startIndex, len(tc.runeStr))
			}

			fileName := tc.name + ".md"
			if err := os.WriteFile(filepath.Join(dir, fileName), data, 0o644); err != nil {
				t.Fatalf("write fixture: %v", err)
			}

			args, _ := json.Marshal(map[string]any{"path": fileName, "limit": 500})
			out := execReadTool(context.Background(), env, args)
			if out.IsError {
				t.Fatalf("read rejected valid UTF-8 file straddling 8192B: %s", out.Text())
			}
			if !strings.Contains(out.Text(), "마커_한국어_TAIL_LINE") {
				t.Fatalf("read output missing tail marker; got:\n%s", out.Text())
			}
		})
	}

	// Verify delete_file's isBinaryData call also treats a >8KB boundary-straddling Korean file as text.
	t.Run("delete_file_diff_preview_korean_8190", func(t *testing.T) {
		dir := t.TempDir()
		env := ToolEnv{WorkspacePath: dir, FileTracker: NewFileReadTracker()}
		header := "삭제테스트_HEADER\n"
		var content bytes.Buffer
		content.WriteString(header)
		content.Write(makeASCIIPrefix(8190 - len(header)))
		content.WriteString("가\nTAIL\n")
		data := content.Bytes()
		if !utf8.Valid(data) || utf8.Valid(data[:8192]) {
			t.Fatalf("delete_file fixture must be valid UTF-8 straddling 8192B")
		}
		if err := os.WriteFile(filepath.Join(dir, "korean.md"), data, 0o644); err != nil {
			t.Fatalf("write fixture: %v", err)
		}
		out := execDeleteFileTool(context.Background(), env, json.RawMessage(`{"path":"korean.md"}`))
		if out.IsError {
			t.Fatalf("delete_file failed: %s", out.Text())
		}
		if !strings.Contains(out.DiffPreview, "삭제테스트_HEADER") {
			t.Fatalf("expected text diff preview for Korean file straddling 8192B, got diff=%q", out.DiffPreview)
		}
	})
}

func TestGrepToolValidUTF8Straddling1KBBoundary(t *testing.T) {
	cases := []struct {
		name       string
		startIndex int
		runeStr    string
	}{
		{name: "korean_3byte_at_1022", startIndex: 1022, runeStr: "가"},
		{name: "korean_3byte_at_1023", startIndex: 1023, runeStr: "한"},
		{name: "emoji_4byte_at_1021", startIndex: 1021, runeStr: "🚀"},
		{name: "emoji_4byte_at_1022", startIndex: 1022, runeStr: "😀"},
		{name: "emoji_4byte_at_1023", startIndex: 1023, runeStr: "🎉"},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			env := ToolEnv{WorkspacePath: dir}

			var content bytes.Buffer
			content.Write(makeASCIIPrefix(tc.startIndex))
			content.WriteString(tc.runeStr)
			content.WriteString("\nGREP_NEEDLE_한국어\n")
			data := content.Bytes()

			if !utf8.Valid(data) {
				t.Fatalf("test fixture must be valid UTF-8")
			}
			if utf8.Valid(data[:1024]) {
				t.Fatalf("test fixture did not straddle 1024-byte boundary (start=%d, runeLen=%d)", tc.startIndex, len(tc.runeStr))
			}

			fileName := tc.name + ".md"
			if err := os.WriteFile(filepath.Join(dir, fileName), data, 0o644); err != nil {
				t.Fatalf("write fixture: %v", err)
			}

			// Single-file grep
			singleArgs, _ := json.Marshal(map[string]any{
				"pattern": "GREP_NEEDLE_한국어",
				"path":    fileName,
				"literal": true,
			})
			singleOut := execGrepTool(context.Background(), env, singleArgs)
			if singleOut.IsError {
				t.Fatalf("single-file grep returned error: %s", singleOut.Text())
			}
			if !strings.Contains(singleOut.Text(), fileName+":") || !strings.Contains(singleOut.Text(), "GREP_NEEDLE_한국어") {
				t.Fatalf("single-file grep missed match in valid Korean file straddling 1024B:\n%s", singleOut.Text())
			}

			// Directory-walk grep
			dirArgs, _ := json.Marshal(map[string]any{
				"pattern": "GREP_NEEDLE_한국어",
				"literal": true,
			})
			dirOut := execGrepTool(context.Background(), env, dirArgs)
			if dirOut.IsError {
				t.Fatalf("directory grep returned error: %s", dirOut.Text())
			}
			if !strings.Contains(dirOut.Text(), fileName+":") || !strings.Contains(dirOut.Text(), "GREP_NEEDLE_한국어") {
				t.Fatalf("directory grep missed match in valid Korean file straddling 1024B:\n%s", dirOut.Text())
			}
		})
	}
}

func TestBinaryFilesRejectedByReadAndReportedByGrep(t *testing.T) {
	makeInvalidMiddleLarge := func() []byte {
		var b bytes.Buffer
		b.Write(makeASCIIPrefix(200))
		b.Write([]byte{0xFF, 0xFE, 0x80, 0xC0})
		b.Write(makeASCIIPrefix(1022 - b.Len()))
		b.WriteString("가") // straddles 1024
		b.Write(makeASCIIPrefix(8190 - b.Len()))
		b.WriteString("한") // straddles 8192
		b.WriteString("\nTARGET_MATCH\n")
		return b.Bytes()
	}

	makeInvalidAtBoundaries := func() []byte {
		var b bytes.Buffer
		b.Write(makeASCIIPrefix(1022))
		b.Write([]byte{0xE0, 0x80}) // invalid overlong 3-byte prefix right at 1024 boundary
		b.Write(makeASCIIPrefix(8190 - b.Len()))
		b.Write([]byte{0xED, 0xA0}) // invalid surrogate prefix right at 8192 boundary
		b.WriteString("\nTARGET_MATCH\n")
		return b.Bytes()
	}

	cases := []struct {
		name string
		data []byte
	}{
		{
			name: "nul_byte_short",
			data: []byte("TARGET_MATCH\x00binary_payload"),
		},
		{
			name: "nul_byte_large_with_korean_tail",
			data: func() []byte {
				var b bytes.Buffer
				b.Write(makeASCIIPrefix(500))
				b.WriteByte(0x00)
				b.Write(makeASCIIPrefix(8190 - b.Len()))
				b.WriteString("가\nTARGET_MATCH\n")
				return b.Bytes()
			}(),
		},
		{
			name: "invalid_utf8_in_middle_even_with_valid_boundary_splits",
			data: makeInvalidMiddleLarge(),
		},
		{
			name: "invalid_utf8_at_end_of_short_non_truncated_file",
			data: append(append(makeASCIIPrefix(120), []byte("TARGET_MATCH\n")...), 0xFF, 0xFE),
		},
		{
			name: "incomplete_utf8_at_end_of_short_non_truncated_file",
			data: append(append(makeASCIIPrefix(120), []byte("TARGET_MATCH\n")...), 0xEA, 0xB0),
		},
		{
			name: "invalid_utf8_prefixes_at_probe_boundaries",
			data: makeInvalidAtBoundaries(),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			env := ToolEnv{WorkspacePath: dir, FileTracker: NewFileReadTracker()}
			relPath := filepath.Join("sub", tc.name+".bin")
			fullPath := filepath.Join(dir, relPath)
			if err := os.MkdirAll(filepath.Dir(fullPath), 0o755); err != nil {
				t.Fatalf("mkdir: %v", err)
			}
			if err := os.WriteFile(fullPath, tc.data, 0o644); err != nil {
				t.Fatalf("write binary fixture: %v", err)
			}

			// 1. read must reject as binary.
			readArgs, _ := json.Marshal(map[string]any{"path": relPath})
			readOut := execReadTool(context.Background(), env, readArgs)
			if !readOut.IsError || !strings.Contains(readOut.Text(), "appears to be a binary file") {
				t.Fatalf("read should reject %s as binary; got isError=%v text=%q", tc.name, readOut.IsError, readOut.Text())
			}

			// 2. single-file grep must report explicit skipped binary file message.
			grepArgs, _ := json.Marshal(map[string]any{
				"pattern": "TARGET_MATCH",
				"path":    relPath,
				"literal": true,
			})
			grepOut := execGrepTool(context.Background(), env, grepArgs)
			if grepOut.IsError {
				t.Fatalf("single-file grep on binary should not return tool error; got: %s", grepOut.Text())
			}
			wantSnippet := fmt.Sprintf("(skipped binary file: %s)", relPath)
			if !strings.Contains(grepOut.Text(), wantSnippet) {
				t.Fatalf("single-file grep on binary should contain %q; got %q", wantSnippet, grepOut.Text())
			}
			if strings.Contains(grepOut.Text(), "scanned 0 files") {
				t.Fatalf("single-file grep on binary should not report generic 'scanned 0 files'; got %q", grepOut.Text())
			}
		})
	}

	t.Run("directory_grep_skips_binary_and_scans_korean_file", func(t *testing.T) {
		dir := t.TempDir()
		env := ToolEnv{WorkspacePath: dir}

		if err := os.WriteFile(filepath.Join(dir, "app.bin"), []byte("SHARED_NEEDLE\x00bin"), 0o644); err != nil {
			t.Fatalf("write bin: %v", err)
		}
		var korean bytes.Buffer
		korean.Write(makeASCIIPrefix(1022))
		korean.WriteString("가\nSHARED_NEEDLE\n")
		if err := os.WriteFile(filepath.Join(dir, "doc.md"), korean.Bytes(), 0o644); err != nil {
			t.Fatalf("write korean: %v", err)
		}

		grepArgs, _ := json.Marshal(map[string]any{
			"pattern": "SHARED_NEEDLE",
			"literal": true,
		})
		out := execGrepTool(context.Background(), env, grepArgs)
		if out.IsError {
			t.Fatalf("directory grep failed: %s", out.Text())
		}
		if !strings.Contains(out.Text(), "doc.md:") {
			t.Fatalf("expected match in doc.md, got:\n%s", out.Text())
		}
		if strings.Contains(out.Text(), "app.bin") {
			t.Fatalf("binary file app.bin should have been skipped, got:\n%s", out.Text())
		}
	})
}
