package checkpoint

import (
	"context"
	"fmt"
	"path/filepath"
	"unicode/utf8"

	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

// SnapshotsEqual reports whether two snapshots hold the same trees for the same folders. Roots are sorted by
// Snapshot, so they are compared in order.
func SnapshotsEqual(a, b Snapshot) bool {
	if len(a.Roots) != len(b.Roots) {
		return false
	}
	for i := range a.Roots {
		if a.Roots[i].Path != b.Roots[i].Path || a.Roots[i].Tree != b.Roots[i].Tree {
			return false
		}
	}
	return true
}

// PrimaryTreeSHA is the tree of the snapshot's own folder ("."), or of its first root when it has none.
func PrimaryTreeSHA(s Snapshot) string {
	for _, r := range s.Roots {
		if r.Path == "." {
			return r.Tree
		}
	}
	if len(s.Roots) > 0 {
		return s.Roots[0].Tree
	}
	return ""
}

// DiffSnapshots lists the files that differ from one snapshot to another, with a unified patch capped at
// maxPatchBytes. The patch is read from the private object stores only; a repository's index and refs are
// never touched.
func (s *Store) DiffSnapshots(ctx context.Context, from, to Snapshot, maxPatchBytes int) ([]model.GitFileChange, string, bool, int, int, error) {
	files, err := s.Changes(ctx, Turn{Before: from, After: to})
	if err != nil {
		return nil, "", false, 0, 0, err
	}
	if files == nil {
		files = []model.GitFileChange{}
	}
	insertions, deletions := 0, 0
	for _, f := range files {
		insertions += f.Additions
		deletions += f.Deletions
	}

	var patch []byte
	truncated := false
	before, after := rootsByPath(from.Roots), rootsByPath(to.Roots)
	for _, p := range unionPaths(before, after) {
		b, inBefore := before[p]
		a, inAfter := after[p]
		if !inBefore || !inAfter || b.Tree == a.Tree {
			continue
		}
		if truncated {
			break
		}
		dir := filepath.Join(from.Dir, p)
		g := b.git(dir, filepath.Join(b.Store, "diff-index"))
		args := []string{"diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames"}
		if p != "." {
			args = append(args, "--src-prefix=a/"+filepath.ToSlash(p)+"/", "--dst-prefix=b/"+filepath.ToSlash(p)+"/")
		}
		args = append(args, b.Tree, a.Tree)
		out, err := g.run(ctx, nil, args...)
		if err != nil {
			return nil, "", false, 0, 0, fmt.Errorf("%s: %w", p, err)
		}
		if maxPatchBytes > 0 && len(patch)+len(out) > maxPatchBytes {
			patch = append(patch, truncateUTF8(out, maxPatchBytes-len(patch))...)
			truncated = true
			break
		}
		patch = append(patch, out...)
	}
	return files, string(patch), truncated, insertions, deletions, nil
}

// truncateUTF8 cuts s to at most maxBytes without splitting a multi-byte UTF-8 rune.
func truncateUTF8(s string, maxBytes int) string {
	if maxBytes <= 0 {
		return ""
	}
	if len(s) <= maxBytes {
		return s
	}
	n := maxBytes
	for n > 0 && maxBytes-n < utf8.UTFMax && !utf8.RuneStart(s[n]) {
		n--
	}
	if !utf8.RuneStart(s[n]) {
		return s[:maxBytes]
	}
	return s[:n]
}

// RestoreSnapshot puts the workspace back to target. current must be a snapshot of the workspace taken just
// now: every file that differs between the two is reset to target (files added since are removed, files
// removed since come back). A file changed between taking current and the restore is reported as a conflict
// and left as it is. Repositories created or removed since target are skipped.
func (s *Store) RestoreSnapshot(ctx context.Context, current, target Snapshot) (RevertResult, error) {
	return s.Revert(ctx, Turn{Before: target, After: current})
}
