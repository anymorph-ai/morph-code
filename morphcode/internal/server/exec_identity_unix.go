//go:build unix

package server

import (
	"fmt"
	"os"
	"syscall"
)

func statFileIdentity(path string) (ExecutableIdentity, bool, error) {
	info, err := os.Stat(path)
	if err != nil {
		return ExecutableIdentity{}, false, err
	}
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st == nil {
		return ExecutableIdentity{}, false, nil
	}
	dev := int64(st.Dev)
	ino := uint64(st.Ino)
	isRegularExec := info.Mode().IsRegular() && info.Mode().Perm()&0o111 != 0
	return ExecutableIdentity{
		Path: path,
		ID:   fmt.Sprintf("%d:%d", dev, ino),
		Dev:  dev,
		Ino:  ino,
		Size: info.Size(),
	}, isRegularExec, nil
}
