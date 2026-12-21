package server

import (
	"context"
	"os"
	"path/filepath"
	"time"
)

// ExecutableIdentity captures the filesystem identity (device + inode) of the running bridge executable at startup
// so the daemon and Morph.app can detect when an app update replaces or unlinks the bundle on disk.
type ExecutableIdentity struct {
	Path string
	ID   string
	Dev  int64
	Ino  uint64
	Size int64
}

// ExecutableStatus describes whether the executable on disk at the startup path still matches the running process.
type ExecutableStatus struct {
	Stale      bool
	Replaced   bool
	Missing    bool
	OnDiskID   string
	OnDiskSize int64
}

// CurrentExecutableIdentity returns the resolved path and filesystem identity of the current process binary.
func CurrentExecutableIdentity() (ExecutableIdentity, bool) {
	exe, err := os.Executable()
	if err != nil || exe == "" {
		return ExecutableIdentity{}, false
	}
	return ExecutableIdentityForPath(exe)
}

// ExecutableIdentityForPath resolves symlinks when possible and returns the filesystem identity of path.
func ExecutableIdentityForPath(path string) (ExecutableIdentity, bool) {
	if path == "" {
		return ExecutableIdentity{}, false
	}
	resolved := filepath.Clean(path)
	if eval, err := filepath.EvalSymlinks(resolved); err == nil && eval != "" {
		resolved = eval
	}
	id, ok, err := statFileIdentity(resolved)
	if err != nil || !ok {
		return ExecutableIdentity{}, false
	}
	return id, true
}

// CheckExecutableStatus compares the file currently on disk at initial.Path against initial.
// A replaced regular executable reports Stale=true, Replaced=true; a missing or non-executable path reports
// Stale=true, Missing=true so watchers wait for an atomic swap to finish before restarting.
func CheckExecutableStatus(initial ExecutableIdentity) ExecutableStatus {
	if initial.Path == "" || initial.ID == "" {
		return ExecutableStatus{}
	}
	cur, isRegularExec, err := statFileIdentity(initial.Path)
	if err != nil || !isRegularExec {
		return ExecutableStatus{Stale: true, Missing: true}
	}
	if cur.Dev == initial.Dev && cur.Ino == initial.Ino {
		return ExecutableStatus{
			Stale:      false,
			OnDiskID:   cur.ID,
			OnDiskSize: cur.Size,
		}
	}
	return ExecutableStatus{
		Stale:      true,
		Replaced:   true,
		OnDiskID:   cur.ID,
		OnDiskSize: cur.Size,
	}
}

// WatchExecutableReplacement polls initial.Path until it is replaced on disk by a stable regular executable with a
// different device/inode, then invokes onReplaced once and returns. It ignores transient missing states during
// atomic bundle swaps so launchd never respawns against an absent path.
func WatchExecutableReplacement(
	ctx context.Context,
	initial ExecutableIdentity,
	pollInterval time.Duration,
	settleDelay time.Duration,
	onReplaced func(ExecutableStatus),
) {
	if initial.Path == "" || initial.ID == "" || onReplaced == nil {
		return
	}
	if pollInterval <= 0 {
		pollInterval = 2 * time.Second
	}
	if settleDelay < 0 {
		settleDelay = 0
	}

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()

	for {
		select {
		case <-ctx.Done():
			return
		case <-ticker.C:
			st := CheckExecutableStatus(initial)
			if !st.Replaced || st.OnDiskSize <= 0 {
				continue
			}
			if settleDelay > 0 {
				timer := time.NewTimer(settleDelay)
				select {
				case <-ctx.Done():
					timer.Stop()
					return
				case <-timer.C:
				}
			}
			confirm := CheckExecutableStatus(initial)
			if confirm.Replaced && confirm.OnDiskID == st.OnDiskID && confirm.OnDiskSize == st.OnDiskSize && confirm.OnDiskSize > 0 {
				onReplaced(confirm)
				return
			}
		}
	}
}
