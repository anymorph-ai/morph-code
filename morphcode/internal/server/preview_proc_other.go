//go:build !unix

package server

import (
	"os"
	"os/exec"
)

func configurePreviewCmd(cmd *exec.Cmd) {}

func killPreviewProcessGroup(pid int) {
	if pid <= 0 {
		return
	}
	if proc, err := os.FindProcess(pid); err == nil {
		_ = proc.Kill()
	}
}

func measureProcessGroupRSSBytes(pgid int) int64 {
	return 0
}
