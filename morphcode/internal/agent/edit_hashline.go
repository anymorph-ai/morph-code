package agent

import (
	"errors"
	"fmt"
	"hash/fnv"
	"sort"
	"strconv"
	"strings"
)

// HashlineEdit represents one omp-style hash-anchored edit operation on a file.
// Anchors have the form "<line>:<4hex>" (e.g. "42:a3f1") as emitted by `read` and `grep`.
type HashlineEdit struct {
	Op      string `json:"op"`                // replace, insert_before, insert_after, delete
	Start   string `json:"start"`             // "line:hash"
	End     string `json:"end,omitempty"`     // optional inclusive end "line:hash" for replace/delete
	Content string `json:"content,omitempty"` // replacement/inserted text
}

// LineHash computes a short 4-hex content hash for a single line (ignoring trailing \r).
func LineHash(line string) string {
	trimmed := strings.TrimRight(line, "\r")
	h := fnv.New32a()
	_, _ = h.Write([]byte(trimmed))
	v := h.Sum32()
	// Fold 32 bits to 16 bits for a compact, collision-resistant 4-hex tag.
	folded := uint16((v >> 16) ^ (v & 0xffff))
	return fmt.Sprintf("%04x", folded)
}

// FormatHashlines formats a slice of lines with 1-based line numbers and 4-hex content hashes.
func FormatHashlines(lines []string, startLine int) string {
	var b strings.Builder
	for i, line := range lines {
		ln := startLine + i
		fmt.Fprintf(&b, "%d:%s| %s\n", ln, LineHash(line), line)
	}
	return b.String()
}

func parseAnchor(raw string) (int, string, error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, "", errors.New("empty line anchor")
	}
	numStr, hashStr, hasColon := strings.Cut(raw, ":")
	lineNum, err := strconv.Atoi(strings.TrimSpace(numStr))
	if err != nil || lineNum < 1 {
		return 0, "", fmt.Errorf("invalid line anchor %q (expected '<line>:<hash>', e.g. '12:a3f1')", raw)
	}
	if !hasColon {
		return lineNum, "", nil
	}
	return lineNum, strings.ToLower(strings.TrimSpace(hashStr)), nil
}

func splitFileLines(content string) ([]string, bool) {
	if content == "" {
		return nil, false
	}
	hasTrailingNL := strings.HasSuffix(content, "\n")
	trimmed := strings.TrimSuffix(content, "\n")
	lines := strings.Split(trimmed, "\n")
	return lines, hasTrailingNL
}

func joinFileLines(lines []string, trailingNL bool) string {
	if len(lines) == 0 {
		return ""
	}
	out := strings.Join(lines, "\n")
	if trailingNL {
		out += "\n"
	}
	return out
}

// ApplyHashlineEdits validates every hash anchor against the current file lines and applies
// all operations bottom-up so earlier edits never shift later line numbers.
func ApplyHashlineEdits(content string, edits []HashlineEdit) (string, error) {
	if len(edits) == 0 {
		return "", errors.New("no edits provided")
	}
	lines, trailingNL := splitFileLines(content)

	type resolvedEdit struct {
		op       string
		startIdx int // 0-based
		endIdx   int // 0-based inclusive
		newLines []string
	}

	resolved := make([]resolvedEdit, 0, len(edits))
	for i, ed := range edits {
		op := strings.ToLower(strings.TrimSpace(ed.Op))
		if op == "" {
			op = "replace"
		}
		startLine, startHash, err := parseAnchor(ed.Start)
		if err != nil {
			return "", fmt.Errorf("edit[%d].start: %w", i, err)
		}
		if startLine > len(lines) {
			return "", fmt.Errorf("edit[%d]: line %d out of range (file has %d lines)", i, startLine, len(lines))
		}
		actualStartHash := LineHash(lines[startLine-1])
		if startHash != "" && startHash != actualStartHash {
			return "", fmt.Errorf("edit[%d]: hash mismatch at line %d (got %s, actual %s) — current lines around %d:\n%s",
				i, startLine, startHash, actualStartHash, startLine, formatSurroundingHashlines(lines, startLine, 3))
		}

		endLine := startLine
		if strings.TrimSpace(ed.End) != "" {
			var endHash string
			endLine, endHash, err = parseAnchor(ed.End)
			if err != nil {
				return "", fmt.Errorf("edit[%d].end: %w", i, err)
			}
			if endLine < startLine || endLine > len(lines) {
				return "", fmt.Errorf("edit[%d]: end line %d invalid for start %d (file has %d lines)", i, endLine, startLine, len(lines))
			}
			actualEndHash := LineHash(lines[endLine-1])
			if endHash != "" && endHash != actualEndHash {
				return "", fmt.Errorf("edit[%d]: hash mismatch at end line %d (got %s, actual %s) — current lines around %d:\n%s",
					i, endLine, endHash, actualEndHash, endLine, formatSurroundingHashlines(lines, endLine, 3))
			}
		}

		var nl []string
		if op != "delete" {
			clean := strings.TrimSuffix(ed.Content, "\n")
			if ed.Content != "" {
				nl = strings.Split(clean, "\n")
			}
		}
		switch op {
		case "replace", "insert_before", "insert_after", "delete":
		default:
			return "", fmt.Errorf("edit[%d]: unknown op %q (use replace, insert_before, insert_after, or delete)", i, op)
		}

		resolved = append(resolved, resolvedEdit{
			op:       op,
			startIdx: startLine - 1,
			endIdx:   endLine - 1,
			newLines: nl,
		})
	}

	// Sort descending by startIdx so bottom edits apply first without shifting upper indices.
	sort.SliceStable(resolved, func(i, j int) bool {
		if resolved[i].startIdx != resolved[j].startIdx {
			return resolved[i].startIdx > resolved[j].startIdx
		}
		return resolved[i].endIdx > resolved[j].endIdx
	})

	// Detect overlapping ranges.
	for i := 0; i < len(resolved)-1; i++ {
		upper := resolved[i+1]
		lower := resolved[i]
		if upper.op != "insert_before" && upper.op != "insert_after" && lower.op != "insert_before" && lower.op != "insert_after" {
			if upper.endIdx >= lower.startIdx {
				return "", fmt.Errorf("overlapping edits around lines %d..%d", upper.startIdx+1, lower.endIdx+1)
			}
		}
	}

	out := append([]string(nil), lines...)
	for _, r := range resolved {
		switch r.op {
		case "replace":
			head := append([]string(nil), out[:r.startIdx]...)
			tail := out[r.endIdx+1:]
			out = append(head, append(r.newLines, tail...)...)
		case "delete":
			head := append([]string(nil), out[:r.startIdx]...)
			out = append(head, out[r.endIdx+1:]...)
		case "insert_before":
			head := append([]string(nil), out[:r.startIdx]...)
			tail := out[r.startIdx:]
			out = append(head, append(r.newLines, tail...)...)
		case "insert_after":
			head := append([]string(nil), out[:r.endIdx+1]...)
			tail := out[r.endIdx+1:]
			out = append(head, append(r.newLines, tail...)...)
		}
	}

	return joinFileLines(out, trailingNL || len(out) > 0), nil
}

// ApplySearchReplace applies exact or whitespace-tolerant unique text replacement.
func ApplySearchReplace(content, oldText, newText string, replaceAll bool) (string, int, error) {
	if oldText == "" {
		return "", 0, errors.New("old_text must not be empty")
	}
	count := strings.Count(content, oldText)
	if count == 1 || (count > 1 && replaceAll) {
		if replaceAll {
			return strings.ReplaceAll(content, oldText, newText), count, nil
		}
		return strings.Replace(content, oldText, newText, 1), 1, nil
	}
	if count > 1 {
		return "", 0, fmt.Errorf("old_text matched %d locations; provide more surrounding context, set replace_all=true, or use hashline edits", count)
	}

	// Whitespace-tolerant line-trimmed single match fallback (omp-inspired).
	lines, trailingNL := splitFileLines(content)
	needleLines, _ := splitFileLines(oldText)
	if len(needleLines) == 0 {
		return "", 0, errors.New("old_text not found in file")
	}
	var matches []int
	for i := 0; i <= len(lines)-len(needleLines); i++ {
		matched := true
		for j := 0; j < len(needleLines); j++ {
			if strings.TrimSpace(lines[i+j]) != strings.TrimSpace(needleLines[j]) {
				matched = false
				break
			}
		}
		if matched {
			matches = append(matches, i)
		}
	}
	if len(matches) == 0 {
		if hint := findClosestBlockHint(lines, needleLines); hint != "" {
			return "", 0, fmt.Errorf("old_text not found in file. Closest lines (use these exact lines or hashline anchors):\n%s", hint)
		}
		return "", 0, errors.New("old_text not found in file (re-read the file and check exact lines or use hashline edits)")
	}
	if len(matches) > 1 && !replaceAll {
		oneBased := make([]int, len(matches))
		for idx, m := range matches {
			oneBased[idx] = m + 1
		}
		return "", 0, fmt.Errorf("old_text fuzzily matched %d locations (starting at lines %v); include more context or use hashline edits", len(matches), oneBased)
	}

	replLines, _ := splitFileLines(newText)
	out := append([]string(nil), lines...)
	// Apply bottom-up if replaceAll, preserving the matched block's base indentation delta.
	for k := len(matches) - 1; k >= 0; k-- {
		start := matches[k]
		adjusted := adjustReplacementIndent(out[start], needleLines[0], replLines)
		head := append([]string(nil), out[:start]...)
		tail := out[start+len(needleLines):]
		out = append(head, append(adjusted, tail...)...)
	}
	return joinFileLines(out, trailingNL || len(out) > 0), len(matches), nil
}

func formatSurroundingHashlines(lines []string, centerLine1Based, radius int) string {
	if len(lines) == 0 {
		return ""
	}
	startIdx := max(centerLine1Based-1-radius, 0)
	endIdx := min(centerLine1Based-1+radius, len(lines)-1)
	return strings.TrimRight(FormatHashlines(lines[startIdx:endIdx+1], startIdx+1), "\n")
}

func leadingWhitespace(s string) string {
	i := 0
	for i < len(s) && (s[i] == ' ' || s[i] == '\t') {
		i++
	}
	return s[:i]
}

// adjustReplacementIndent shifts replLines by the indentation difference between actualFirst and
// needleFirst when the whitespace-tolerant fallback matched with a different leading indent.
func adjustReplacementIndent(actualFirst, needleFirst string, replLines []string) []string {
	actualIndent := leadingWhitespace(actualFirst)
	needleIndent := leadingWhitespace(needleFirst)
	if actualIndent == needleIndent || len(replLines) == 0 {
		return replLines
	}
	out := make([]string, len(replLines))
	for i, line := range replLines {
		if strings.TrimSpace(line) == "" {
			out[i] = line
			continue
		}
		if needleIndent != "" && strings.HasPrefix(line, needleIndent) {
			out[i] = actualIndent + strings.TrimPrefix(line, needleIndent)
		} else if needleIndent == "" {
			out[i] = actualIndent + line
		} else {
			out[i] = line
		}
	}
	return out
}

// findClosestBlockHint locates the file window with the highest token/line similarity to
// needleLines and formats it with hashline anchors so the model can recover in a single retry.
func findClosestBlockHint(fileLines, needleLines []string) string {
	if len(fileLines) == 0 || len(needleLines) == 0 {
		return ""
	}
	// Collect non-empty trimmed needle lines and significant tokens.
	var trimmedNeedles []string
	needleTokens := make(map[string]struct{})
	for _, nl := range needleLines {
		t := strings.TrimSpace(nl)
		if t == "" {
			continue
		}
		trimmedNeedles = append(trimmedNeedles, strings.ToLower(t))
		for _, tok := range strings.Fields(t) {
			if len(tok) >= 3 {
				needleTokens[strings.ToLower(tok)] = struct{}{}
			}
		}
	}
	if len(trimmedNeedles) == 0 {
		return ""
	}

	winSize := len(needleLines)
	if winSize > 12 {
		winSize = 12
	}
	if winSize > len(fileLines) {
		winSize = len(fileLines)
	}

	bestScore := 0
	bestStart := -1
	for i := 0; i <= len(fileLines)-winSize; i++ {
		score := 0
		for j := 0; j < winSize; j++ {
			fl := strings.ToLower(strings.TrimSpace(fileLines[i+j]))
			if fl == "" {
				continue
			}
			for _, tn := range trimmedNeedles {
				if fl == tn {
					score += 6
					break
				}
				if len(tn) >= 6 && (strings.Contains(fl, tn) || strings.Contains(tn, fl)) {
					score += 3
					break
				}
			}
			for _, tok := range strings.Fields(fl) {
				if _, ok := needleTokens[tok]; ok {
					score++
				}
			}
		}
		if score > bestScore {
			bestScore = score
			bestStart = i
		}
	}
	if bestStart < 0 || bestScore < 3 {
		return ""
	}
	ctxStart := max(bestStart-2, 0)
	ctxEnd := min(bestStart+winSize+2, len(fileLines))
	if ctxEnd-ctxStart > 14 {
		ctxEnd = ctxStart + 14
	}
	return strings.TrimRight(FormatHashlines(fileLines[ctxStart:ctxEnd], ctxStart+1), "\n")
}

// UnifiedDiffPreview builds a compact unified diff preview between before and after for UI display.
func UnifiedDiffPreview(relPath, before, after string) string {
	if before == after {
		return ""
	}
	oldLines, _ := splitFileLines(before)
	newLines, _ := splitFileLines(after)

	// Find common prefix and suffix to emit a focused hunk.
	prefix := 0
	for prefix < len(oldLines) && prefix < len(newLines) && oldLines[prefix] == newLines[prefix] {
		prefix++
	}
	oldEnd := len(oldLines)
	newEnd := len(newLines)
	for oldEnd > prefix && newEnd > prefix && oldLines[oldEnd-1] == newLines[newEnd-1] {
		oldEnd--
		newEnd--
	}

	ctxBefore := max(prefix-3, 0)
	ctxAfterOld := min(oldEnd+3, len(oldLines))
	ctxAfterNew := min(newEnd+3, len(newLines))

	var b strings.Builder
	fmt.Fprintf(&b, "--- a/%s\n+++ b/%s\n", relPath, relPath)
	fmt.Fprintf(&b, "@@ -%d,%d +%d,%d @@\n", ctxBefore+1, ctxAfterOld-ctxBefore, ctxBefore+1, ctxAfterNew-ctxBefore)
	for i := ctxBefore; i < prefix; i++ {
		b.WriteString(" " + oldLines[i] + "\n")
	}
	maxDiffLines := 80
	emitted := 0
	for i := prefix; i < oldEnd; i++ {
		if emitted < maxDiffLines {
			b.WriteString("-" + oldLines[i] + "\n")
		}
		emitted++
	}
	for i := prefix; i < newEnd; i++ {
		if emitted < maxDiffLines {
			b.WriteString("+" + newLines[i] + "\n")
		}
		emitted++
	}
	if emitted >= maxDiffLines {
		fmt.Fprintf(&b, "... (%d more diff lines omitted)\n", emitted-maxDiffLines)
	}
	for i := oldEnd; i < ctxAfterOld; i++ {
		b.WriteString(" " + oldLines[i] + "\n")
	}
	return strings.TrimRight(b.String(), "\n")
}
