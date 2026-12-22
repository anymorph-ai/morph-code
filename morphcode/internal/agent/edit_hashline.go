package agent

import (
	"errors"
	"fmt"
	"hash/fnv"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"unicode/utf8"
)

const (
	hashlineProximityRadius = 5
	unifiedDiffContextLines = 3
	unifiedDiffMaxLineBytes = 300
	unifiedDiffMaxBytes     = 5 * 1024
	unifiedDiffMaxMyersD    = 512
	maxEditLLMSummaryBytes  = 1900
	maxEditAnchorLineBytes  = 180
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
	return fmt.Sprintf("%04x", lineHash16(line))
}

func lineHash16(line string) uint16 {
	trimmed := strings.TrimRight(line, "\r")
	h := fnv.New32a()
	_, _ = h.Write([]byte(trimmed))
	v := h.Sum32()
	// Fold 32 bits to 16 bits for a compact, collision-resistant 4-hex tag.
	return uint16((v >> 16) ^ (v & 0xffff))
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

var hexHash4 = regexp.MustCompile(`^[0-9a-fA-F]{4}$`)

// parseAnchor parses "<line>:<hash>" and the variants models copy out of read/grep output
// ("12:a3f1|", "12:a3f1| text", "12"). A bare "<hash>" or "<hash>|" returns line 0, meaning the
// line must be located by its hash alone.
func parseAnchor(raw string) (int, string, error) {
	lineNum, hashStr, _, _, err := parseAnchorDetail(raw)
	return lineNum, hashStr, err
}

func parseAnchorDetail(raw string) (lineNum int, hashStr, text string, hasText bool, err error) {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return 0, "", "", false, errors.New("empty line anchor")
	}
	if pipe := strings.IndexByte(raw, '|'); pipe >= 0 {
		if after := strings.TrimSpace(raw[pipe+1:]); after != "" {
			text = after
			hasText = true
		}
		raw = strings.TrimSpace(raw[:pipe])
	}
	numStr, hStr, hasColon := strings.Cut(raw, ":")
	numStr = strings.TrimSpace(numStr)
	hStr = strings.ToLower(strings.TrimSpace(hStr))
	if !hasColon && hexHash4.MatchString(numStr) {
		if _, err := strconv.Atoi(numStr); err != nil {
			return 0, strings.ToLower(numStr), text, hasText, nil
		}
	}
	ln, convErr := strconv.Atoi(numStr)
	if convErr != nil || ln < 1 || (hasColon && !hexHash4.MatchString(hStr)) {
		return 0, "", "", false, fmt.Errorf("invalid line anchor %q (expected '<line>:<hash>', e.g. '12:a3f1')", raw)
	}
	return ln, hStr, text, hasText, nil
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

// resolvedHashlineEdit is one hashline operation mapped onto the current file lines.
type resolvedHashlineEdit struct {
	op       string
	startIdx int // 0-based
	endIdx   int // 0-based inclusive
	newLines []string
	// verified reports that every anchor carried a hash that matched the current content.
	verified bool
}

type hashlineApplyResult struct {
	Content string
	Notes   []string
	Edits   []resolvedHashlineEdit
}

// ApplyHashlineEdits validates every hash anchor against the current file lines and applies
// all operations bottom-up so earlier edits never shift later line numbers.
func ApplyHashlineEdits(content string, edits []HashlineEdit) (string, error) {
	res, err := applyHashlineEditsDetailed(content, edits)
	if err != nil {
		return "", err
	}
	return res.Content, nil
}

func applyHashlineEdits(content string, edits []HashlineEdit) (string, []string, error) {
	res, err := applyHashlineEditsDetailed(content, edits)
	if err != nil {
		return "", nil, err
	}
	return res.Content, res.Notes, nil
}

func applyHashlineEditsDetailed(content string, edits []HashlineEdit) (*hashlineApplyResult, error) {
	if len(edits) == 0 {
		return nil, errors.New("no edits provided")
	}
	lines, trailingNL := splitFileLines(content)
	hashes := make([]string, len(lines))
	for i, l := range lines {
		hashes[i] = LineHash(l)
	}

	res := &hashlineApplyResult{}
	ops := make([]string, len(edits))
	for i, ed := range edits {
		op := strings.ToLower(strings.TrimSpace(ed.Op))
		if op == "" {
			op = "replace"
		}
		switch op {
		case "replace", "insert_before", "insert_after", "delete":
		default:
			return nil, fmt.Errorf("edit[%d]: unknown op %q (use replace, insert_before, insert_after, or delete)", i, op)
		}
		ops[i] = op
	}

	type pendingResolution struct {
		done     bool
		startIdx int
		endIdx   int
		delta    int
		verified bool
		note     string
		err      error
	}
	results := make([]pendingResolution, len(edits))
	confirmedDeltaSet := make(map[int]struct{})
	var confirmedDeltas []int
	recordDelta := func(d int) {
		if d == 0 {
			return
		}
		if _, exists := confirmedDeltaSet[d]; !exists {
			confirmedDeltaSet[d] = struct{}{}
			confirmedDeltas = append(confirmedDeltas, d)
		}
	}

	// Pass 1: exact matches, hash-only unique matches, and globally unique shifted matches.
	unresolved := 0
	for i, ed := range edits {
		s, e, d, verified, note, err := resolveHashlineAnchors(lines, hashes, i, ed, nil, false)
		if err == nil {
			results[i] = pendingResolution{done: true, startIdx: s, endIdx: e, delta: d, verified: verified, note: note}
			if verified {
				recordDelta(d)
			}
			continue
		}
		results[i].err = err
		unresolved++
	}

	// Pass 2: share confirmed batch line-offset deltas across remaining unresolved edits.
	if unresolved > 0 && len(confirmedDeltas) > 0 {
		for i, ed := range edits {
			if results[i].done {
				continue
			}
			s, e, d, verified, note, err := resolveHashlineAnchors(lines, hashes, i, ed, confirmedDeltas, false)
			if err == nil {
				results[i] = pendingResolution{done: true, startIdx: s, endIdx: e, delta: d, verified: verified, note: note}
				unresolved--
			}
		}
	}

	// Pass 3: ±5 neighboring line proximity disambiguation for any still-unresolved edits.
	if unresolved > 0 {
		addedNewDelta := false
		for i, ed := range edits {
			if results[i].done {
				continue
			}
			s, e, d, verified, note, err := resolveHashlineAnchors(lines, hashes, i, ed, confirmedDeltas, true)
			if err == nil {
				results[i] = pendingResolution{done: true, startIdx: s, endIdx: e, delta: d, verified: verified, note: note}
				unresolved--
				if verified && d != 0 {
					if _, exists := confirmedDeltaSet[d]; !exists {
						recordDelta(d)
						addedNewDelta = true
					}
				}
			} else {
				results[i].err = err
			}
		}
		// One more batch-delta sweep if proximity disambiguation confirmed a new shift for the batch.
		if unresolved > 0 && addedNewDelta {
			for i, ed := range edits {
				if results[i].done {
					continue
				}
				s, e, d, verified, note, err := resolveHashlineAnchors(lines, hashes, i, ed, confirmedDeltas, false)
				if err == nil {
					results[i] = pendingResolution{done: true, startIdx: s, endIdx: e, delta: d, verified: verified, note: note}
					unresolved--
				}
			}
		}
	}

	resolved := make([]resolvedHashlineEdit, 0, len(edits))
	for i, ed := range edits {
		if !results[i].done {
			return nil, results[i].err
		}
		if results[i].note != "" {
			res.Notes = append(res.Notes, results[i].note)
		}
		op := ops[i]
		var nl []string
		if op != "delete" {
			clean := strings.TrimSuffix(ed.Content, "\n")
			if ed.Content != "" {
				nl = strings.Split(clean, "\n")
			}
		}
		resolved = append(resolved, resolvedHashlineEdit{
			op:       op,
			startIdx: results[i].startIdx,
			endIdx:   results[i].endIdx,
			newLines: nl,
			verified: results[i].verified,
		})
	}
	res.Edits = append([]resolvedHashlineEdit(nil), resolved...)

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
				return nil, fmt.Errorf("overlapping edits around lines %d..%d", upper.startIdx+1, lower.endIdx+1)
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

	res.Content = joinFileLines(out, trailingNL || len(out) > 0)
	return res, nil
}

// resolveHashlineAnchors maps an edit's start/end anchors onto the current lines. When the
// anchored line moved (an earlier edit or command inserted/removed lines above it), it relocates
// the edit when either (1) exactly one line offset across the file makes every anchor hash match,
// (2) exactly one confirmed batch delta from sibling edits matches, or (3) allowProximity is true
// and exactly one anchor within ±hashlineProximityRadius lines matches.
func resolveHashlineAnchors(lines, hashes []string, i int, ed HashlineEdit, batchDeltas []int, allowProximity bool) (startIdx, endIdx, delta int, verified bool, note string, err error) {
	startLine, startHash, startText, startHasText, err := parseAnchorDetail(ed.Start)
	if err != nil {
		return 0, 0, 0, false, "", fmt.Errorf("edit[%d].start: %w", i, err)
	}
	hasEnd := strings.TrimSpace(ed.End) != ""
	endLine, endHash, endText, endHasText := startLine, startHash, startText, startHasText
	if hasEnd {
		endLine, endHash, endText, endHasText, err = parseAnchorDetail(ed.End)
		if err != nil {
			return 0, 0, 0, false, "", fmt.Errorf("edit[%d].end: %w", i, err)
		}
	}
	verified = startHash != "" && endHash != ""

	// Hash-only anchors: the line must be the unique line with that hash.
	if startLine == 0 || endLine == 0 {
		if startLine != 0 || endLine != 0 && hasEnd {
			return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: mix of hash-only and '<line>:<hash>' anchors; use '<line>:<hash>' anchors from read/grep", i)
		}
		s, ok := uniqueHashLine(hashes, startHash)
		if !ok {
			return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: anchor %q must include its line number ('<line>:<hash>'); that hash matches %d lines", i, ed.Start, countHash(hashes, startHash))
		}
		e := s
		if hasEnd {
			if e, ok = uniqueHashLine(hashes, endHash); !ok || e < s {
				return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: end anchor %q must include its line number ('<line>:<hash>')", i, ed.End)
			}
		}
		return s, e, 0, true, "", nil
	}

	if endLine < startLine {
		return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: end line %d invalid for start %d (file has %d lines)", i, endLine, startLine, len(lines))
	}
	matches := func(line int, hash string) bool {
		return line >= 1 && line <= len(lines) && (hash == "" || hashes[line-1] == hash)
	}
	matchesRelocated := func(line int, hash, text string, hasText bool) bool {
		if !matches(line, hash) {
			return false
		}
		if hasText && strings.TrimSpace(lines[line-1]) != text {
			return false
		}
		return true
	}
	if matches(startLine, startHash) && matches(endLine, endHash) {
		return startLine - 1, endLine - 1, 0, verified, "", nil
	}

	// Line-number-only anchors cannot be relocated.
	if !verified {
		if startLine > len(lines) || endLine > len(lines) {
			return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: line %d out of range (file has %d lines)", i, max(startLine, endLine), len(lines))
		}
	}
	if verified {
		var deltas []int
		for idx, h := range hashes {
			if h != startHash {
				continue
			}
			d := idx - (startLine - 1)
			if matchesRelocated(startLine+d, startHash, startText, startHasText) && matchesRelocated(endLine+d, endHash, endText, endHasText) {
				deltas = append(deltas, d)
			}
		}
		if len(deltas) == 1 {
			d := deltas[0]
			return startLine - 1 + d, endLine - 1 + d, d, true,
				fmt.Sprintf("edit[%d]: anchor %d:%s matched line %d (the file shifted by %+d lines since that anchor was read)", i, startLine, startHash, startLine+d, d), nil
		}
		if len(batchDeltas) > 0 {
			var matchedBatch []int
			for _, d := range batchDeltas {
				if matchesRelocated(startLine+d, startHash, startText, startHasText) && matchesRelocated(endLine+d, endHash, endText, endHasText) {
					matchedBatch = append(matchedBatch, d)
				}
			}
			if len(matchedBatch) == 1 {
				d := matchedBatch[0]
				return startLine - 1 + d, endLine - 1 + d, d, true,
					fmt.Sprintf("edit[%d]: anchor %d:%s matched line %d using batch shift %+d lines", i, startLine, startHash, startLine+d, d), nil
			}
		}
		if allowProximity {
			var nearby []int
			for _, d := range deltas {
				if d >= -hashlineProximityRadius && d <= hashlineProximityRadius {
					nearby = append(nearby, d)
				}
			}
			if len(nearby) == 1 {
				d := nearby[0]
				return startLine - 1 + d, endLine - 1 + d, d, true,
					fmt.Sprintf("edit[%d]: anchor %d:%s matched nearby line %d (%+d lines within ±%d proximity)", i, startLine, startHash, startLine+d, d, hashlineProximityRadius), nil
			}
		}
		ambiguity := ""
		if len(deltas) > 1 {
			ambiguity = fmt.Sprintf("; the anchored content appears at %d places, so it was not relocated", len(deltas))
		}
		// Report the first anchor that does not match in place.
		badLine, badHash, label := startLine, startHash, "line"
		if matches(startLine, startHash) {
			badLine, badHash, label = endLine, endHash, "end line"
		}
		if len(deltas) == 0 && countHash(hashes, badHash) == 0 {
			ambiguity = fmt.Sprintf("; hash %s matches no line in the current file: either that line changed, or the anchor was not copied from read/grep output. Use anchors exactly as 'read' or 'grep' print them, or old_text/new_text", badHash)
		}
		if badLine > len(lines) {
			return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: hash mismatch: %s %d is past the end of the file (%d lines) and its content was not found unambiguously%s. Re-read the file for fresh anchors", i, label, badLine, len(lines), ambiguity)
		}
		return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: hash mismatch at %s %d (got %s, actual %s)%s — current lines around %d:\n%s",
			i, label, badLine, badHash, hashes[badLine-1], ambiguity, badLine, formatSurroundingHashlines(lines, badLine, 3))
	}
	return 0, 0, 0, false, "", fmt.Errorf("edit[%d]: end line %d invalid for start %d (file has %d lines)", i, endLine, startLine, len(lines))
}

func uniqueHashLine(hashes []string, hash string) (int, bool) {
	found := -1
	for i, h := range hashes {
		if h == hash {
			if found >= 0 {
				return -1, false
			}
			found = i
		}
	}
	return found, found >= 0
}

func countHash(hashes []string, hash string) int {
	n := 0
	for _, h := range hashes {
		if h == hash {
			n++
		}
	}
	return n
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

type diffOpKind uint8

const (
	diffEqual diffOpKind = iota
	diffDelete
	diffInsert
)

type diffOp struct {
	kind   diffOpKind
	oldIdx int
	newIdx int
}

type diffHunk struct {
	oldStart       int // 0-based inclusive
	oldCount       int
	newStart       int // 0-based inclusive
	newCount       int
	changeNewStart int // 0-based inclusive in newLines
	changeNewEnd   int // 0-based exclusive in newLines
	ops            []diffOp
}

func truncateLineBytesUTF8(s string, maxBytes int) string {
	if maxBytes <= 0 || len(s) <= maxBytes {
		return s
	}
	cut := maxBytes
	if cut > 3 {
		cut -= 3
	}
	for cut > 0 && !utf8.RuneStart(s[cut]) {
		cut--
	}
	return s[:cut] + "..."
}

func computeLineDiffOps(oldLines, newLines []string) []diffOp {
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

	midOps := myersLineDiff(oldLines[prefix:oldEnd], newLines[prefix:newEnd], prefix, prefix)
	ops := make([]diffOp, 0, prefix+len(midOps)+(len(oldLines)-oldEnd))
	for i := 0; i < prefix; i++ {
		ops = append(ops, diffOp{kind: diffEqual, oldIdx: i, newIdx: i})
	}
	ops = append(ops, midOps...)
	for i := 0; i < len(oldLines)-oldEnd; i++ {
		ops = append(ops, diffOp{kind: diffEqual, oldIdx: oldEnd + i, newIdx: newEnd + i})
	}
	// Group consecutive deletes before inserts within each contiguous edit run for clean unified hunks.
	for i := 0; i < len(ops); {
		if ops[i].kind == diffEqual {
			i++
			continue
		}
		j := i
		for j < len(ops) && ops[j].kind != diffEqual {
			j++
		}
		var dels, ins []diffOp
		for _, op := range ops[i:j] {
			if op.kind == diffDelete {
				dels = append(dels, op)
			} else {
				ins = append(ins, op)
			}
		}
		copy(ops[i:i+len(dels)], dels)
		copy(ops[i+len(dels):j], ins)
		i = j
	}
	return ops
}

func myersLineDiff(a, b []string, oldBase, newBase int) []diffOp {
	n, m := len(a), len(b)
	if n == 0 && m == 0 {
		return nil
	}
	if n == 0 {
		ops := make([]diffOp, m)
		for j := 0; j < m; j++ {
			ops[j] = diffOp{kind: diffInsert, newIdx: newBase + j}
		}
		return ops
	}
	if m == 0 {
		ops := make([]diffOp, n)
		for i := 0; i < n; i++ {
			ops[i] = diffOp{kind: diffDelete, oldIdx: oldBase + i}
		}
		return ops
	}

	maxD := min(n+m, unifiedDiffMaxMyersD)
	offset := maxD + 1
	v := make([]int32, 2*maxD+3)
	trace := make([][]int32, 0, min(maxD+1, 32))
	foundD := -1

	for d := 0; d <= maxD; d++ {
		if d == 0 {
			trace = append(trace, nil)
		} else {
			prev := make([]int32, 2*(d-1)+1)
			copy(prev, v[offset-(d-1):offset+(d-1)+1])
			trace = append(trace, prev)
		}
		for k := -d; k <= d; k += 2 {
			var x int32
			if k == -d || (k != d && v[offset+k-1] < v[offset+k+1]) {
				x = v[offset+k+1]
			} else {
				x = v[offset+k-1] + 1
			}
			y := x - int32(k)
			for int(x) < n && int(y) < m && a[x] == b[y] {
				x++
				y++
			}
			v[offset+k] = x
			if int(x) >= n && int(y) >= m {
				foundD = d
				break
			}
		}
		if foundD >= 0 {
			break
		}
	}

	if foundD < 0 {
		ops := make([]diffOp, 0, n+m)
		for i := 0; i < n; i++ {
			ops = append(ops, diffOp{kind: diffDelete, oldIdx: oldBase + i})
		}
		for j := 0; j < m; j++ {
			ops = append(ops, diffOp{kind: diffInsert, newIdx: newBase + j})
		}
		return ops
	}

	rev := make([]diffOp, 0, n+m)
	x, y := int32(n), int32(m)
	for d := foundD; d > 0; d-- {
		prev := trace[d]
		k := int(x - y)
		var prevK int
		if k == -d || (k != d && prev[k-1+(d-1)] < prev[k+1+(d-1)]) {
			prevK = k + 1
		} else {
			prevK = k - 1
		}
		prevX := prev[prevK+(d-1)]
		prevY := prevX - int32(prevK)
		for x > prevX && y > prevY {
			x--
			y--
			rev = append(rev, diffOp{kind: diffEqual, oldIdx: oldBase + int(x), newIdx: newBase + int(y)})
		}
		if x > prevX {
			x--
			rev = append(rev, diffOp{kind: diffDelete, oldIdx: oldBase + int(x)})
		} else if y > prevY {
			y--
			rev = append(rev, diffOp{kind: diffInsert, newIdx: newBase + int(y)})
		}
	}
	for x > 0 && y > 0 {
		x--
		y--
		rev = append(rev, diffOp{kind: diffEqual, oldIdx: oldBase + int(x), newIdx: newBase + int(y)})
	}
	for l, r := 0, len(rev)-1; l < r; l, r = l+1, r-1 {
		rev[l], rev[r] = rev[r], rev[l]
	}
	return rev
}

func buildDiffHunks(oldLines, newLines []string, contextLines int) (hunks []diffHunk, added, removed int) {
	ops := computeLineDiffOps(oldLines, newLines)
	if len(ops) == 0 {
		return nil, 0, 0
	}

	type opRange struct{ start, end int }
	var changes []opRange
	for i := 0; i < len(ops); {
		if ops[i].kind == diffEqual {
			i++
			continue
		}
		j := i
		for j < len(ops) && ops[j].kind != diffEqual {
			if ops[j].kind == diffInsert {
				added++
			} else {
				removed++
			}
			j++
		}
		changes = append(changes, opRange{start: i, end: j})
		i = j
	}
	if len(changes) == 0 {
		return nil, 0, 0
	}

	// Merge change runs whose surrounding context windows overlap or touch.
	type hunkRange struct {
		opStart     int
		opEnd       int
		firstChange int
		lastChange  int
	}
	var ranges []hunkRange
	for _, ch := range changes {
		winStart := max(ch.start-contextLines, 0)
		winEnd := min(ch.end+contextLines, len(ops))
		if len(ranges) > 0 && winStart <= ranges[len(ranges)-1].opEnd {
			ranges[len(ranges)-1].opEnd = winEnd
			ranges[len(ranges)-1].lastChange = ch.end
		} else {
			ranges = append(ranges, hunkRange{
				opStart:     winStart,
				opEnd:       winEnd,
				firstChange: ch.start,
				lastChange:  ch.end,
			})
		}
	}

	// Precompute 0-based (oldPos, newPos) before each op so pure-delete hunks know exact new-file positions.
	oldPosAt := make([]int, len(ops)+1)
	newPosAt := make([]int, len(ops)+1)
	oPos, nPos := 0, 0
	for i, op := range ops {
		oldPosAt[i] = oPos
		newPosAt[i] = nPos
		switch op.kind {
		case diffEqual:
			oPos++
			nPos++
		case diffDelete:
			oPos++
		case diffInsert:
			nPos++
		}
	}
	oldPosAt[len(ops)] = oPos
	newPosAt[len(ops)] = nPos

	hunks = make([]diffHunk, 0, len(ranges))
	for _, r := range ranges {
		hOps := ops[r.opStart:r.opEnd]
		h := diffHunk{
			oldStart:       oldPosAt[r.opStart],
			oldCount:       oldPosAt[r.opEnd] - oldPosAt[r.opStart],
			newStart:       newPosAt[r.opStart],
			newCount:       newPosAt[r.opEnd] - newPosAt[r.opStart],
			changeNewStart: newPosAt[r.firstChange],
			changeNewEnd:   newPosAt[r.lastChange],
			ops:            hOps,
		}
		hunks = append(hunks, h)
	}
	return hunks, added, removed
}

// UnifiedDiffPreview builds a multi-hunk unified diff preview between before and after for UI display,
// capping per-line length and total preview bytes so large or scattered edits stay readable and bounded.
func UnifiedDiffPreview(relPath, before, after string) string {
	if before == after {
		return ""
	}
	oldLines, _ := splitFileLines(before)
	newLines, _ := splitFileLines(after)

	hunks, _, _ := buildDiffHunks(oldLines, newLines, unifiedDiffContextLines)
	if len(hunks) == 0 {
		return fmt.Sprintf("--- a/%s\n+++ b/%s\n@@ -%d,0 +%d,0 @@\n\\ Trailing newline updated", relPath, relPath, len(oldLines), len(newLines))
	}

	var b strings.Builder
	fmt.Fprintf(&b, "--- a/%s\n+++ b/%s\n", relPath, relPath)

	truncated := false
	omittedLines := 0
	omittedHunks := 0

	for hi, h := range hunks {
		header := fmt.Sprintf("@@ -%d,%d +%d,%d @@\n", h.oldStart+1, h.oldCount, h.newStart+1, h.newCount)
		if b.Len()+len(header) > unifiedDiffMaxBytes {
			truncated = true
			omittedHunks = len(hunks) - hi
			for _, rem := range hunks[hi:] {
				omittedLines += len(rem.ops)
			}
			break
		}
		b.WriteString(header)
		for oi, op := range h.ops {
			var prefixByte byte
			var lineText string
			switch op.kind {
			case diffEqual:
				prefixByte = ' '
				lineText = oldLines[op.oldIdx]
			case diffDelete:
				prefixByte = '-'
				lineText = oldLines[op.oldIdx]
			case diffInsert:
				prefixByte = '+'
				lineText = newLines[op.newIdx]
			}
			rendered := string(prefixByte) + truncateLineBytesUTF8(lineText, unifiedDiffMaxLineBytes) + "\n"
			if b.Len()+len(rendered) > unifiedDiffMaxBytes {
				truncated = true
				omittedLines += len(h.ops) - oi
				for _, rem := range hunks[hi+1:] {
					omittedHunks++
					omittedLines += len(rem.ops)
				}
				break
			}
			b.WriteString(rendered)
		}
		if truncated {
			break
		}
	}
	if truncated {
		if omittedHunks > 0 {
			fmt.Fprintf(&b, "... (diff preview truncated at %d bytes; %d more lines across %d more hunks omitted)\n", unifiedDiffMaxBytes, omittedLines, omittedHunks)
		} else {
			fmt.Fprintf(&b, "... (diff preview truncated at %d bytes; %d more diff lines omitted)\n", unifiedDiffMaxBytes, omittedLines)
		}
	}
	return strings.TrimRight(b.String(), "\n")
}

// formatCompactEditSummary builds a concise (<2KB) LLM-facing summary of an edit with refreshed
// `line:hash| text` anchors around the edited regions so follow-up edits have fresh hashes immediately.
func formatCompactEditSummary(relPath, before, after string) string {
	oldLines, _ := splitFileLines(before)
	newLines, _ := splitFileLines(after)
	hunks, added, removed := buildDiffHunks(oldLines, newLines, 1)

	var b strings.Builder
	fmt.Fprintf(&b, "Edited %s (+%d/-%d lines)", relPath, added, removed)
	if len(newLines) == 0 {
		b.WriteString(" (file is now empty)")
		return b.String()
	}
	if len(hunks) == 0 {
		return b.String()
	}

	type lineWindow struct{ start, end int } // 0-based [start, end)
	var windows []lineWindow
	for _, h := range hunks {
		s := max(h.changeNewStart-1, 0)
		e := min(h.changeNewEnd+1, len(newLines))
		if e <= s {
			if s < len(newLines) {
				e = s + 1
			} else if len(newLines) > 0 {
				s = len(newLines) - 1
				e = len(newLines)
			}
		}
		if len(windows) > 0 && s <= windows[len(windows)-1].end {
			if e > windows[len(windows)-1].end {
				windows[len(windows)-1].end = e
			}
		} else {
			windows = append(windows, lineWindow{start: s, end: e})
		}
	}

	totalWindowLines := 0
	for _, w := range windows {
		totalWindowLines += w.end - w.start
	}
	if totalWindowLines == 0 {
		return b.String()
	}

	b.WriteString("\nUpdated lines:\n")
	emitted := 0
	nextOffset := 0
	truncated := false
	for wi, w := range windows {
		if wi > 0 {
			if b.Len()+4 > maxEditLLMSummaryBytes {
				truncated = true
				nextOffset = w.start + 1
				break
			}
			b.WriteString("...\n")
		}
		for idx := w.start; idx < w.end; idx++ {
			// Compute LineHash on the original untruncated line so anchors remain exact.
			origLine := newLines[idx]
			entry := fmt.Sprintf("%d:%s| %s\n", idx+1, LineHash(origLine), truncateLineBytesUTF8(origLine, maxEditAnchorLineBytes))
			if emitted > 0 && b.Len()+len(entry) > maxEditLLMSummaryBytes {
				truncated = true
				nextOffset = idx + 1
				break
			}
			b.WriteString(entry)
			emitted++
		}
		if truncated {
			break
		}
	}
	if truncated {
		rem := totalWindowLines - emitted
		if nextOffset > 0 {
			fmt.Fprintf(&b, "... (+%d more updated lines; use read with offset=%d to inspect)", rem, nextOffset)
		} else {
			fmt.Fprintf(&b, "... (+%d more updated lines; use read to inspect)", rem)
		}
	}
	return strings.TrimRight(b.String(), "\n")
}
