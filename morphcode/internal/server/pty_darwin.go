//go:build darwin

package server

import (
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"syscall"
	"unsafe"
)

const (
	iocPTYGrant = 0x20007454 // TIOCPTYGRANT
	iocPTYUnlk  = 0x20007452 // TIOCPTYUNLK
	iocPTYGName = 0x40807453 // TIOCPTYGNAME
)

type winsize struct {
	Rows uint16
	Cols uint16
	X    uint16
	Y    uint16
}

func startCommandWithPTY(cmd *exec.Cmd, cols, rows int) (*os.File, error) {
	ptmx, err := os.OpenFile("/dev/ptmx", os.O_RDWR|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, fmt.Errorf("open /dev/ptmx: %w", err)
	}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), iocPTYGrant, 0); errno != 0 {
		_ = ptmx.Close()
		return nil, fmt.Errorf("TIOCPTYGRANT: %w", errno)
	}
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), iocPTYUnlk, 0); errno != 0 {
		_ = ptmx.Close()
		return nil, fmt.Errorf("TIOCPTYUNLK: %w", errno)
	}
	var nameBuf [128]byte
	if _, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), iocPTYGName, uintptr(unsafe.Pointer(&nameBuf[0]))); errno != 0 {
		_ = ptmx.Close()
		return nil, fmt.Errorf("TIOCPTYGNAME: %w", errno)
	}
	n := bytes.IndexByte(nameBuf[:], 0)
	if n < 0 {
		n = len(nameBuf)
	}
	slaveName := string(nameBuf[:n])
	slave, err := os.OpenFile(slaveName, os.O_RDWR|syscall.O_NOCTTY, 0)
	if err != nil {
		_ = ptmx.Close()
		return nil, fmt.Errorf("open pty slave %s: %w", slaveName, err)
	}
	defer slave.Close()

	_ = setPTYSize(ptmx, cols, rows)

	cmd.Stdin = slave
	cmd.Stdout = slave
	cmd.Stderr = slave
	cmd.SysProcAttr = &syscall.SysProcAttr{
		Setsid:  true,
		Setctty: true,
	}
	if err := cmd.Start(); err != nil {
		_ = ptmx.Close()
		return nil, err
	}
	return ptmx, nil
}

func setPTYSize(ptmx *os.File, cols, rows int) error {
	if cols <= 0 {
		cols = 100
	}
	if rows <= 0 {
		rows = 30
	}
	ws := winsize{Rows: uint16(rows), Cols: uint16(cols)}
	_, _, errno := syscall.Syscall(syscall.SYS_IOCTL, ptmx.Fd(), syscall.TIOCSWINSZ, uintptr(unsafe.Pointer(&ws)))
	if errno != 0 {
		return errno
	}
	return nil
}
