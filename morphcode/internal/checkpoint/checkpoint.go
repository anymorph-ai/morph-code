// Package checkpoint records a workspace's files before and after each Morph Code turn, so the files a turn
// changed can be listed and put back. Snapshots are git trees kept in object stores under the daemon's data
// folder: a repository in the workspace is read, and its index, objects and refs are never written.
package checkpoint

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/anymorph-ai/morph-code/morphcode/internal/gitops"
	"github.com/anymorph-ai/morph-code/morphcode/internal/model"
)

const (
	// DefaultMaxFileBytes leaves untracked files larger than this out of snapshots.
	DefaultMaxFileBytes = 10 << 20
	// DefaultMaxFolderFiles leaves untracked folders holding more files than this out of snapshots, such as
	// caches and downloads.
	DefaultMaxFolderFiles = 2000
	// DefaultMaxNestedRepos treats a non-repo parent folder holding more than this many git repositories
	// (such as ~/project with dozens of repos) as too broad to snapshot on every turn.
	DefaultMaxNestedRepos = 8
	// DefaultMaxRetainedTurns keeps the latest N turn checkpoints per project/workspace on disk.
	DefaultMaxRetainedTurns = 50
	// maxDepth is how many levels of repositories inside repositories a snapshot follows.
	maxDepth = 3
	// nestedParallel is how many repositories inside a folder are snapshotted at once.
	nestedParallel = 8
)

// defaultExcludes keeps dependency and cache folders out of folders that are not repositories, which have no
// .gitignore of their own to do it.
const defaultExcludes = "node_modules/\n.venv/\nvenv/\n__pycache__/\n.DS_Store\n"

// Store keeps snapshots under Dir.
type Store struct {
	Dir              string
	MaxFileBytes     int64
	MaxFolderFiles   int
	MaxNestedRepos   int
	MaxRetainedTurns int

	mu    sync.Mutex
	locks map[string]*sync.Mutex
}

func New(dir string) *Store {
	return &Store{
		Dir:              dir,
		MaxFileBytes:     DefaultMaxFileBytes,
		MaxFolderFiles:   DefaultMaxFolderFiles,
		MaxNestedRepos:   DefaultMaxNestedRepos,
		MaxRetainedTurns: DefaultMaxRetainedTurns,
		locks:            make(map[string]*sync.Mutex),
	}
}

// Snapshot is the state of a workspace's files at one moment: one tree for the workspace and one for each
// repository inside it.
type Snapshot struct {
	// Dir is the folder the snapshot covers: the workspace, or the repository the workspace belongs to.
	Dir   string `json:"dir"`
	Roots []Root `json:"roots"`
	// Skipped lists untracked files and folders left out for their size, relative to Dir.
	Skipped []string `json:"skipped,omitempty"`
}

// Root is one folder of a snapshot with its own index: the workspace itself or a repository inside it.
type Root struct {
	// Path is relative to the snapshot's Dir; "." is Dir itself.
	Path string `json:"path"`
	// GitDir is the repository's git folder, or a private one for a folder outside any repository.
	GitDir string `json:"gitDir"`
	// Store holds this folder's snapshot objects and index.
	Store string `json:"store"`
	// Alternate is the repository's own object folder, which holds the tracked files a turn left alone.
	Alternate string `json:"alternate,omitempty"`
	Tree      string `json:"tree"`
}

// Turn is a workspace before and after one turn, or before and after a revert.
type Turn struct {
	ID        string   `json:"id"`
	ThreadID  string   `json:"threadId,omitempty"`
	Before    Snapshot `json:"before"`
	After     Snapshot `json:"after"`
	CreatedAt string   `json:"createdAt"`
}

// RevertResult reports what a revert did, with paths relative to the snapshot's Dir.
type RevertResult struct {
	Restored []string `json:"restored"`
	// Conflicts were changed again after the turn and are left as they are.
	Conflicts []string `json:"conflicts,omitempty"`
	// Skipped are repositories the turn created or removed, which are left as they are.
	Skipped []string `json:"skipped,omitempty"`
}

var ckpSeq atomic.Uint64

func NewID() string {
	return fmt.Sprintf("ckp-%d-%d", time.Now().UnixNano(), ckpSeq.Add(1))
}

// Snapshot records the files of dir and of every repository inside it. A folder inside a repository is
// recorded with its whole repository, since a turn may change files anywhere in it.
func (s *Store) Snapshot(ctx context.Context, dir string) (Snapshot, error) {
	top, err := filepath.Abs(dir)
	if err != nil {
		return Snapshot{}, err
	}
	if resolved, err := filepath.EvalSymlinks(top); err == nil {
		top = resolved
	}
	info, err := os.Stat(top)
	if err != nil {
		return Snapshot{}, err
	}
	if !info.IsDir() {
		return Snapshot{}, fmt.Errorf("%s is not a folder", top)
	}
	home, _ := os.UserHomeDir()
	if resolved, err := filepath.EvalSymlinks(home); err == nil {
		home = resolved
	}
	// The whole home folder or disk holds far more than a turn's work; reading it would hold up every turn.
	if top == "/" || top == home {
		return Snapshot{}, fmt.Errorf("%s is too broad to snapshot", top)
	}
	limit := s.MaxNestedRepos
	if limit <= 0 {
		limit = DefaultMaxNestedRepos
	}
	if exceedsNestedRepos(top, limit) {
		return Snapshot{}, fmt.Errorf("%s holds more than %d repositories and is too broad to snapshot", top, limit)
	}
	if !hasGitDir(top) {
		if repoTop, err := plainGit(ctx, top, "rev-parse", "--show-toplevel"); err == nil && repoTop != "" {
			// A home folder or multi-repo parent folder kept in git would make every turn snapshot everything under it.
			if repoTop != "/" && repoTop != home && !exceedsNestedRepos(repoTop, limit) {
				top = repoTop
			}
		}
	}

	snap := Snapshot{Dir: top}
	var mu sync.Mutex
	if err := s.snapshotTree(ctx, top, ".", 0, &snap, &mu); err != nil {
		return Snapshot{}, err
	}
	sort.Slice(snap.Roots, func(i, j int) bool { return snap.Roots[i].Path < snap.Roots[j].Path })
	sort.Strings(snap.Skipped)
	return snap, nil
}

// snapshotTree records the folder at rel and then the repositories inside it, several at a time. A
// repository inside that cannot be read is listed as skipped rather than failing the snapshot.
func (s *Store) snapshotTree(ctx context.Context, top, rel string, depth int, snap *Snapshot, mu *sync.Mutex) error {
	root, nested, skipped, err := s.snapshotRoot(ctx, filepath.Join(top, rel))
	if err != nil {
		return err
	}
	root.Path = rel
	mu.Lock()
	snap.Roots = append(snap.Roots, root)
	for _, p := range skipped {
		snap.Skipped = append(snap.Skipped, joinRel(rel, p))
	}
	mu.Unlock()
	if depth >= maxDepth {
		return nil
	}

	var wg sync.WaitGroup
	slots := make(chan struct{}, nestedParallel)
	for _, child := range nested {
		wg.Add(1)
		go func(child string) {
			defer wg.Done()
			slots <- struct{}{}
			defer func() { <-slots }()
			if err := s.snapshotTree(ctx, top, joinRel(rel, child), depth+1, snap, mu); err != nil {
				mu.Lock()
				snap.Skipped = append(snap.Skipped, joinRel(rel, child)+"/")
				mu.Unlock()
			}
		}(child)
	}
	wg.Wait()
	return nil
}

// snapshotRoot writes one folder's tree and returns it with the repositories inside the folder and the
// paths left out for their size.
func (s *Store) snapshotRoot(ctx context.Context, dir string) (Root, []string, []string, error) {
	store := s.storeFor(dir)
	unlock := s.lock(store)
	defer unlock()
	// We hold the exclusive per-store lock for Morph's private checkpoint index; any leftover index.lock
	// belongs to a previously killed or crashed snapshot git process and would otherwise wedge every future turn.
	_ = os.Remove(filepath.Join(store, "index.lock"))

	root, userIndex, err := s.openRoot(ctx, dir, store)
	if err != nil {
		return Root{}, nil, nil, err
	}
	g := root.git(dir, filepath.Join(store, "index"))

	// The size limits apply to files the repository does not track, or to every file outside a repository.
	listing := g
	listing.index = userIndex
	listing.ownedIndex = false
	var (
		untrackedDirs, untrackedFiles string
		dirsErr, filesErr             error
		lsWG                          sync.WaitGroup
	)
	lsWG.Add(2)
	go func() {
		defer lsWG.Done()
		untrackedDirs, dirsErr = listing.run(ctx, nil, "ls-files", "--others", "--exclude-standard", "--directory", "-z")
	}()
	go func() {
		defer lsWG.Done()
		untrackedFiles, filesErr = listing.run(ctx, nil, "ls-files", "--others", "--exclude-standard", "-z")
	}()
	lsWG.Wait()
	if dirsErr != nil {
		return Root{}, nil, nil, dirsErr
	}
	if filesErr != nil {
		return Root{}, nil, nil, filesErr
	}
	plan := s.planExclusions(dir, splitNUL(untrackedDirs), splitNUL(untrackedFiles))

	if len(plan.excluded) > 0 {
		// Entries an earlier snapshot recorded under a path now left out would otherwise stay in the tree.
		var removed bytes.Buffer
		for _, p := range plan.excluded {
			removed.WriteString(":(literal)" + p + "\x00")
		}
		if _, err := g.run(ctx, &removed, "rm", "-r", "--cached", "-f", "-q", "--ignore-unmatch", "--pathspec-from-file=-", "--pathspec-file-nul"); err != nil {
			return Root{}, nil, nil, err
		}
	}
	var spec bytes.Buffer
	spec.WriteString(".\x00")
	for _, p := range plan.excluded {
		spec.WriteString(":(exclude,literal)" + p + "\x00")
	}
	if _, err := g.run(ctx, &spec, "add", "-A", "--pathspec-from-file=-", "--pathspec-file-nul"); err != nil {
		return Root{}, nil, nil, err
	}
	var (
		tree, staged       string
		treeErr, stagedErr error
		postWG             sync.WaitGroup
	)
	postWG.Add(2)
	go func() {
		defer postWG.Done()
		tree, treeErr = g.run(ctx, nil, "write-tree")
	}()
	go func() {
		defer postWG.Done()
		// Submodules the repository tracks are followed as well.
		staged, stagedErr = g.run(ctx, nil, "ls-files", "-s", "-z")
	}()
	postWG.Wait()
	if treeErr != nil {
		return Root{}, nil, nil, treeErr
	}
	if stagedErr != nil {
		return Root{}, nil, nil, stagedErr
	}
	root.Tree = strings.TrimSpace(tree)
	nested := plan.nested
	for _, entry := range splitNUL(staged) {
		meta, path, ok := strings.Cut(entry, "\t")
		if ok && strings.HasPrefix(meta, "160000 ") && hasGitDir(filepath.Join(dir, path)) {
			nested = append(nested, path)
		}
	}
	return root, nested, plan.skipped, nil
}

// openRoot finds where a folder's snapshots are read from: its repository's git folder when it is a
// repository, otherwise a private git folder. The first snapshot of a repository starts from a copy of the
// repository's index, so files git already knows are not read again. It also returns the index whose
// untracked files the size limits apply to.
func (s *Store) openRoot(ctx context.Context, dir, store string) (Root, string, error) {
	if err := os.MkdirAll(filepath.Join(store, "objects"), 0o700); err != nil {
		return Root{}, "", err
	}
	root := Root{Store: store}
	if hasGitDir(dir) {
		raw, err := plainGit(ctx, dir, "rev-parse", "--absolute-git-dir", "--git-common-dir", "--git-path", "index")
		if err != nil {
			return Root{}, "", err
		}
		parts := strings.Split(raw, "\n")
		if len(parts) < 3 {
			return Root{}, "", fmt.Errorf("git rev-parse returned %d lines, want 3", len(parts))
		}
		gitDir := strings.TrimSpace(parts[0])
		common := strings.TrimSpace(parts[1])
		repoIndex := strings.TrimSpace(parts[2])
		root.GitDir = gitDir
		root.Alternate = filepath.Join(absUnder(dir, common), "objects")
		repoIndex = absUnder(dir, repoIndex)
		snapIndex := filepath.Join(store, "index")
		if _, err := os.Stat(snapIndex); errors.Is(err, os.ErrNotExist) {
			if data, err := os.ReadFile(repoIndex); err == nil {
				if err := os.WriteFile(snapIndex, data, 0o600); err != nil {
					return Root{}, "", err
				}
			}
		}
		return root, repoIndex, nil
	}

	root.GitDir = filepath.Join(store, "git")
	if _, err := os.Stat(filepath.Join(root.GitDir, "HEAD")); errors.Is(err, os.ErrNotExist) {
		if _, err := plainGit(ctx, store, "init", "--bare", "-q", root.GitDir); err != nil {
			return Root{}, "", err
		}
		if err := os.MkdirAll(filepath.Join(root.GitDir, "info"), 0o700); err != nil {
			return Root{}, "", err
		}
		if err := os.WriteFile(filepath.Join(root.GitDir, "info", "exclude"), []byte(defaultExcludes), 0o600); err != nil {
			return Root{}, "", err
		}
	}
	// No index file is an empty index: outside a repository every file counts as untracked.
	return root, filepath.Join(store, "untracked-index"), nil
}

type exclusionPlan struct {
	// nested are repositories inside the folder, snapshotted on their own.
	nested []string
	// skipped are untracked files and folders left out for their size; folders end in a slash.
	skipped []string
	// excluded is every path kept out of the folder's own tree.
	excluded []string
}

// planExclusions decides what stays out of a folder's tree: repositories inside it, untracked folders holding
// more than MaxFolderFiles files, untracked files larger than MaxFileBytes, and the store itself.
func (s *Store) planExclusions(dir string, untrackedDirs, untrackedFiles []string) exclusionPlan {
	var plan exclusionPlan
	storeRel, storeInside := within(dir, s.Dir)
	inStore := func(p string) bool {
		return storeInside && (p == storeRel || strings.HasPrefix(p, storeRel+"/"))
	}
	if storeInside {
		plan.excluded = append(plan.excluded, storeRel)
	}

	// git lists a repository inside the folder with a trailing slash and never looks into it.
	nested := make(map[string]bool)
	for _, p := range untrackedFiles {
		trimmed := strings.TrimSuffix(p, "/")
		if trimmed != p && !inStore(trimmed) && hasGitDir(filepath.Join(dir, trimmed)) {
			nested[trimmed] = true
			plan.nested = append(plan.nested, trimmed)
			plan.excluded = append(plan.excluded, trimmed)
		}
	}

	// Folders git lists whole hold no tracked file; count the untracked files in each.
	folderFiles := make(map[string]int)
	for _, p := range untrackedDirs {
		folder := strings.TrimSuffix(p, "/")
		if folder != p && !nested[folder] && !inStore(folder) {
			folderFiles[folder] = 0
		}
	}
	untrackedFolder := func(p string) string {
		for i := 0; i < len(p); i++ {
			if p[i] == '/' {
				if _, ok := folderFiles[p[:i]]; ok {
					return p[:i]
				}
			}
		}
		return ""
	}
	for _, p := range untrackedFiles {
		if folder := untrackedFolder(p); folder != "" && !strings.HasSuffix(p, "/") {
			folderFiles[folder]++
		}
	}
	crowded := make(map[string]bool)
	for folder, count := range folderFiles {
		if count > s.MaxFolderFiles {
			crowded[folder] = true
			plan.skipped = append(plan.skipped, folder+"/")
			plan.excluded = append(plan.excluded, folder)
		}
	}

	for _, p := range untrackedFiles {
		if strings.HasSuffix(p, "/") || inStore(p) || crowded[untrackedFolder(p)] {
			continue
		}
		if info, err := os.Lstat(filepath.Join(dir, p)); err == nil && info.Mode().IsRegular() && info.Size() > s.MaxFileBytes {
			plan.skipped = append(plan.skipped, p)
			plan.excluded = append(plan.excluded, p)
		}
	}
	sort.Strings(plan.skipped)
	return plan
}

// Changes lists the files a turn changed, with lines added and removed. A repository the turn created or
// removed is one entry ending in a slash.
func (s *Store) Changes(ctx context.Context, t Turn) ([]model.GitFileChange, error) {
	var out []model.GitFileChange
	before, after := rootsByPath(t.Before.Roots), rootsByPath(t.After.Roots)
	for _, p := range unionPaths(before, after) {
		b, inBefore := before[p]
		a, inAfter := after[p]
		switch {
		case inBefore && inAfter:
			if b.Tree == a.Tree {
				continue
			}
			entries, err := diffTrees(ctx, b, filepath.Join(t.Before.Dir, p), a.Tree)
			if err != nil {
				return nil, fmt.Errorf("%s: %w", p, err)
			}
			for _, e := range entries {
				out = append(out, model.GitFileChange{
					Path:      joinRel(p, e.path),
					Status:    e.status,
					Additions: e.additions,
					Deletions: e.deletions,
				})
			}
		case inAfter:
			out = append(out, model.GitFileChange{Path: p + "/", Status: "A"})
		default:
			out = append(out, model.GitFileChange{Path: p + "/", Status: "D"})
		}
	}
	return out, nil
}

// Revert puts back the files a turn changed: a changed or deleted file gets its content from before the
// turn, and a file the turn added is removed. A file changed again after the turn is left as it is and
// reported, so a revert never undoes work done since, for example in another tab on the same workspace.
func (s *Store) Revert(ctx context.Context, t Turn) (RevertResult, error) {
	res := RevertResult{Restored: []string{}}
	before, after := rootsByPath(t.Before.Roots), rootsByPath(t.After.Roots)
	for _, p := range unionPaths(before, after) {
		b, inBefore := before[p]
		a, inAfter := after[p]
		if !inBefore || !inAfter {
			res.Skipped = append(res.Skipped, p+"/")
			continue
		}
		if b.Tree == a.Tree {
			continue
		}
		restored, conflicts, err := s.revertRoot(ctx, filepath.Join(t.Before.Dir, p), b, a.Tree)
		if err != nil {
			return res, fmt.Errorf("%s: %w", p, err)
		}
		for _, f := range restored {
			res.Restored = append(res.Restored, joinRel(p, f))
		}
		for _, f := range conflicts {
			res.Conflicts = append(res.Conflicts, joinRel(p, f))
		}
	}
	sort.Strings(res.Restored)
	sort.Strings(res.Conflicts)
	return res, nil
}

// revertRoot puts back one folder's files from tree b.Tree where they still match tree after. Files the turn
// added go first, so a folder the turn made in place of a file is gone before the file comes back.
func (s *Store) revertRoot(ctx context.Context, dir string, b Root, after string) ([]string, []string, error) {
	unlock := s.lock(b.Store)
	defer unlock()

	g := b.git(dir, filepath.Join(b.Store, "revert-index"))
	entries, err := diffTrees(ctx, b, dir, after)
	if err != nil {
		return nil, nil, err
	}
	var restored, conflicts []string
	var added, others []treeChange
	for _, e := range entries {
		if e.srcMode == absentMode {
			added = append(added, e)
		} else {
			others = append(others, e)
		}
	}

	current, err := currentStates(ctx, g, dir, added)
	if err != nil {
		return nil, nil, err
	}
	for _, e := range added {
		if current[e.path] != e.afterState() {
			conflicts = append(conflicts, e.path)
			continue
		}
		path := filepath.Join(dir, e.path)
		if err := os.Remove(path); err != nil && !errors.Is(err, os.ErrNotExist) {
			return nil, nil, err
		}
		removeEmptyParents(dir, filepath.Dir(path))
		restored = append(restored, e.path)
	}

	current, err = currentStates(ctx, g, dir, others)
	if err != nil {
		return nil, nil, err
	}
	var restore bytes.Buffer
	for _, e := range others {
		if current[e.path] != e.afterState() {
			conflicts = append(conflicts, e.path)
			continue
		}
		fmt.Fprintf(&restore, "%s %s\t%s\x00", e.srcMode, e.srcOID, e.path)
		restored = append(restored, e.path)
	}
	if restore.Len() > 0 {
		// A scratch index holding just these files lets git write them with their modes, links and filters.
		_ = os.Remove(g.index)
		defer os.Remove(g.index)
		if _, err := g.run(ctx, &restore, "update-index", "-z", "--index-info"); err != nil {
			return nil, nil, err
		}
		if _, err := g.run(ctx, nil, "checkout-index", "-f", "-a"); err != nil {
			return nil, nil, err
		}
	}
	return restored, conflicts, nil
}

const absentMode = "000000"

type treeChange struct {
	path                 string
	status               string
	srcMode, dstMode     string
	srcOID, dstOID       string
	additions, deletions int
}

// afterState is how currentStates describes the file the turn left.
func (e treeChange) afterState() string {
	switch e.dstMode {
	case absentMode:
		return ""
	case "120000":
		return "link " + e.dstOID
	default:
		return "file " + e.dstOID
	}
}

// currentStates describes each changed path as it is now: "" when missing, "file <oid>" or "link <oid>",
// hashed the way git add would hash it.
func currentStates(ctx context.Context, g gitEnv, dir string, changes []treeChange) (map[string]string, error) {
	states := make(map[string]string, len(changes))
	var regular []string
	for _, e := range changes {
		info, err := os.Lstat(filepath.Join(dir, e.path))
		switch {
		case errors.Is(err, os.ErrNotExist):
			states[e.path] = ""
		case err != nil:
			return nil, err
		case info.Mode()&os.ModeSymlink != 0:
			target, err := os.Readlink(filepath.Join(dir, e.path))
			if err != nil {
				return nil, err
			}
			oid, err := g.run(ctx, strings.NewReader(target), "hash-object", "--stdin", "--no-filters")
			if err != nil {
				return nil, err
			}
			states[e.path] = "link " + strings.TrimSpace(oid)
		case info.Mode().IsRegular() && !strings.Contains(e.path, "\n"):
			regular = append(regular, e.path)
		default:
			states[e.path] = "other"
		}
	}
	if len(regular) == 0 {
		return states, nil
	}
	out, err := g.run(ctx, strings.NewReader(strings.Join(regular, "\n")+"\n"), "hash-object", "--stdin-paths")
	if err != nil {
		return nil, err
	}
	oids := strings.Fields(out)
	if len(oids) != len(regular) {
		return nil, fmt.Errorf("hash-object returned %d ids for %d files", len(oids), len(regular))
	}
	for i, p := range regular {
		states[p] = "file " + oids[i]
	}
	return states, nil
}

// diffTrees lists the files that differ between root's tree and tree after, leaving out repositories inside.
func diffTrees(ctx context.Context, root Root, dir, after string) ([]treeChange, error) {
	g := root.git(dir, filepath.Join(root.Store, "index"))
	out, err := g.run(ctx, nil, "diff-tree", "-r", "-z", "--no-renames", "--raw", "--numstat", root.Tree, after)
	if err != nil {
		return nil, err
	}
	tokens := splitNUL(out)
	var changes []treeChange
	stats := make(map[string][2]int)
	for i := 0; i < len(tokens); i++ {
		token := tokens[i]
		if strings.HasPrefix(token, ":") && i+1 < len(tokens) {
			fields := strings.Fields(strings.TrimPrefix(token, ":"))
			i++
			if len(fields) < 5 || fields[0] == "160000" || fields[1] == "160000" {
				continue
			}
			status := fields[4][:1]
			if status == "T" {
				status = "M"
			}
			changes = append(changes, treeChange{
				path:    tokens[i],
				status:  status,
				srcMode: fields[0], dstMode: fields[1],
				srcOID: fields[2], dstOID: fields[3],
			})
			continue
		}
		if parts := strings.SplitN(token, "\t", 3); len(parts) == 3 {
			added, _ := strconv.Atoi(parts[0])
			deleted, _ := strconv.Atoi(parts[1])
			stats[parts[2]] = [2]int{added, deleted}
		}
	}
	for i := range changes {
		changes[i].additions = stats[changes[i].path][0]
		changes[i].deletions = stats[changes[i].path][1]
	}
	return changes, nil
}

// SaveTurn writes a turn's record under the store.
func (s *Store) SaveTurn(t Turn) error {
	if !validID(t.ID) {
		return fmt.Errorf("invalid checkpoint id %q", t.ID)
	}
	if t.CreatedAt == "" {
		t.CreatedAt = time.Now().UTC().Format(time.RFC3339)
	}
	dir := filepath.Join(s.Dir, "turns")
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return err
	}
	data, err := json.Marshal(t)
	if err != nil {
		return err
	}
	path := filepath.Join(dir, t.ID+".json")
	f, err := os.CreateTemp(dir, ".tmp-*.json")
	if err != nil {
		return err
	}
	tmp := f.Name()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Chmod(0o600); err != nil {
		_ = f.Close()
		_ = os.Remove(tmp)
		return err
	}
	if err := f.Close(); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, path); err != nil {
		_ = os.Remove(tmp)
		return err
	}
	s.pruneRetainedTurns(dir)
	return nil
}

// pruneRetainedTurns keeps the latest MaxRetainedTurns per thread (or workspace dir) so disk does not grow unbounded.
func (s *Store) pruneRetainedTurns(dir string) {
	limit := s.MaxRetainedTurns
	if limit <= 0 {
		limit = DefaultMaxRetainedTurns
	}
	entries, err := os.ReadDir(dir)
	if err != nil || len(entries) <= limit {
		return
	}
	type turnEntry struct {
		path      string
		groupKey  string
		createdAt string
		name      string
	}
	groups := make(map[string][]turnEntry)
	for _, entry := range entries {
		if entry.IsDir() || !strings.HasSuffix(entry.Name(), ".json") || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		full := filepath.Join(dir, entry.Name())
		raw, err := os.ReadFile(full)
		if err != nil {
			continue
		}
		var meta struct {
			ThreadID  string `json:"threadId"`
			CreatedAt string `json:"createdAt"`
			Before    struct {
				Dir string `json:"dir"`
			} `json:"before"`
		}
		if err := json.Unmarshal(raw, &meta); err != nil {
			continue
		}
		key := meta.ThreadID
		if key == "" {
			key = meta.Before.Dir
		}
		groups[key] = append(groups[key], turnEntry{
			path:      full,
			groupKey:  key,
			createdAt: meta.CreatedAt,
			name:      entry.Name(),
		})
	}
	for _, list := range groups {
		if len(list) <= limit {
			continue
		}
		sort.Slice(list, func(i, j int) bool {
			if list[i].createdAt != list[j].createdAt {
				return list[i].createdAt > list[j].createdAt
			}
			return list[i].name > list[j].name
		})
		for _, old := range list[limit:] {
			_ = os.Remove(old.path)
		}
	}
}

// LoadTurn reads a turn's record.
func (s *Store) LoadTurn(id string) (Turn, error) {
	if !validID(id) {
		return Turn{}, fmt.Errorf("invalid checkpoint id %q", id)
	}
	data, err := os.ReadFile(filepath.Join(s.Dir, "turns", id+".json"))
	if err != nil {
		return Turn{}, err
	}
	var t Turn
	if err := json.Unmarshal(data, &t); err != nil {
		return Turn{}, err
	}
	return t, nil
}

func validID(id string) bool {
	if !strings.HasPrefix(id, "ckp-") {
		return false
	}
	for _, r := range id {
		if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-') {
			return false
		}
	}
	return true
}

// storeFor is where a folder's snapshot objects and index live, named after the folder's path.
func (s *Store) storeFor(dir string) string {
	sum := sha256.Sum256([]byte(dir))
	return filepath.Join(s.Dir, "roots", hex.EncodeToString(sum[:12]))
}

// lock serializes work on one folder's index, which tabs sharing a workspace would otherwise race on.
func (s *Store) lock(key string) func() {
	s.mu.Lock()
	m, ok := s.locks[key]
	if !ok {
		m = &sync.Mutex{}
		s.locks[key] = m
	}
	s.mu.Unlock()
	m.Lock()
	return m.Unlock
}

// gitEnv runs git on a folder's work tree with the snapshot's own index and object store.
type gitEnv struct {
	gitDir, workTree, index, objects, alternate string
	// ownedIndex is true only when index is Morph's private checkpoint index file under the store dir,
	// never a user repository's .git/index.
	ownedIndex bool
}

func (r Root) git(workTree, index string) gitEnv {
	return gitEnv{
		gitDir:     r.GitDir,
		workTree:   workTree,
		index:      index,
		objects:    filepath.Join(r.Store, "objects"),
		alternate:  r.Alternate,
		ownedIndex: r.Store != "" && filepath.Clean(filepath.Dir(index)) == filepath.Clean(r.Store),
	}
}

func (g gitEnv) run(ctx context.Context, stdin io.Reader, args ...string) (string, error) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return "", err
	}
	full := append([]string{"-c", "core.fsmonitor=false", "-c", "core.quotepath=false", "-c", "advice.addEmbeddedRepo=false", "-c", "gc.auto=0"}, args...)
	cmd := exec.CommandContext(ctx, gitBin, full...)
	cmd.Dir = g.workTree
	cmd.Env = append(baseEnv(),
		"GIT_DIR="+g.gitDir,
		"GIT_WORK_TREE="+g.workTree,
		"GIT_INDEX_FILE="+g.index,
		"GIT_OBJECT_DIRECTORY="+g.objects,
	)
	if g.alternate != "" {
		cmd.Env = append(cmd.Env, "GIT_ALTERNATE_OBJECT_DIRECTORIES="+g.alternate)
	}
	cmd.Stdin = stdin
	var out, errBuf bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &errBuf
	if err := cmd.Run(); err != nil {
		// Context cancellation (such as preTurnSnapshotTimeout) SIGKILLs git mid-write, leaving index.lock
		// behind in our private checkpoint store; remove it immediately once the subprocess has exited.
		if ctx.Err() != nil && g.ownedIndex && g.index != "" {
			_ = os.Remove(g.index + ".lock")
		}
		msg := strings.TrimSpace(errBuf.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("git %s: %s", args[0], msg)
	}
	return out.String(), nil
}

// plainGit runs git in dir as the repository there sees itself.
func plainGit(ctx context.Context, dir string, args ...string) (string, error) {
	gitBin, err := gitops.GitBinary()
	if err != nil {
		return "", err
	}
	cmd := exec.CommandContext(ctx, gitBin, args...)
	cmd.Dir = dir
	cmd.Env = baseEnv()
	out, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(out)), nil
}

// baseEnv is the daemon's environment without git variables that would point commands at another repository.
func baseEnv() []string {
	var env []string
	for _, kv := range os.Environ() {
		if !strings.HasPrefix(kv, "GIT_") {
			env = append(env, kv)
		}
	}
	return append(env, "GIT_TERMINAL_PROMPT=0", "GIT_OPTIONAL_LOCKS=0")
}

func hasGitDir(dir string) bool {
	_, err := os.Lstat(filepath.Join(dir, ".git"))
	return err == nil
}

// exceedsNestedRepos reports whether dir directly holds more than limit child folders with a .git entry.
func exceedsNestedRepos(dir string, limit int) bool {
	if limit <= 0 {
		limit = DefaultMaxNestedRepos
	}
	entries, err := os.ReadDir(dir)
	if err != nil {
		return false
	}
	nestedRepos := 0
	for _, ent := range entries {
		if !ent.IsDir() || strings.HasPrefix(ent.Name(), ".") {
			continue
		}
		if hasGitDir(filepath.Join(dir, ent.Name())) {
			nestedRepos++
			if nestedRepos > limit {
				return true
			}
		}
	}
	return false
}

// absUnder resolves a path git printed relative to dir.
func absUnder(dir, p string) string {
	if filepath.IsAbs(p) {
		return p
	}
	return filepath.Join(dir, p)
}

// within reports target's path relative to dir when target lies inside dir.
func within(dir, target string) (string, bool) {
	abs, err := filepath.Abs(target)
	if err != nil {
		return "", false
	}
	if resolved, err := filepath.EvalSymlinks(abs); err == nil {
		abs = resolved
	}
	rel, err := filepath.Rel(dir, abs)
	if err != nil || rel == "." || rel == ".." || strings.HasPrefix(rel, "../") {
		return "", false
	}
	return filepath.ToSlash(rel), true
}

// removeEmptyParents removes folders left empty from start up to, but not including, root.
func removeEmptyParents(root, start string) {
	for dir := start; dir != root && strings.HasPrefix(dir, root+string(filepath.Separator)); dir = filepath.Dir(dir) {
		if err := os.Remove(dir); err != nil {
			return
		}
	}
}

func rootsByPath(roots []Root) map[string]Root {
	out := make(map[string]Root, len(roots))
	for _, r := range roots {
		out[r.Path] = r
	}
	return out
}

func unionPaths(a, b map[string]Root) []string {
	seen := make(map[string]bool, len(a)+len(b))
	var out []string
	for _, m := range []map[string]Root{a, b} {
		for p := range m {
			if !seen[p] {
				seen[p] = true
				out = append(out, p)
			}
		}
	}
	sort.Strings(out)
	return out
}

func joinRel(base, p string) string {
	if base == "." || base == "" {
		return p
	}
	return base + "/" + p
}

func splitNUL(s string) []string {
	var out []string
	for _, part := range strings.Split(s, "\x00") {
		if part != "" {
			out = append(out, part)
		}
	}
	return out
}
