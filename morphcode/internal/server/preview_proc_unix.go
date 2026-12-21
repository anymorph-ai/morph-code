//go:build unix

package server

import (
	"context"
	"os/exec"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type unixProcRow struct {
	pid   int
	ppid  int
	pgid  int
	rssKB int64
}

func configurePreviewCmd(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

func listUnixProcessTree(rootPID int) []unixProcRow {
	if rootPID <= 0 {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 300*time.Millisecond)
	defer cancel()
	out, err := exec.CommandContext(ctx, "ps", "-eo", "pid=,ppid=,pgid=,rss=").Output()
	if err != nil {
		return nil
	}
	var all []unixProcRow
	children := map[int][]unixProcRow{}
	for _, line := range strings.Split(string(out), "\n") {
		fields := strings.Fields(line)
		if len(fields) < 4 {
			continue
		}
		pid, err1 := strconv.Atoi(fields[0])
		ppid, err2 := strconv.Atoi(fields[1])
		pgid, err3 := strconv.Atoi(fields[2])
		rss, err4 := strconv.ParseInt(fields[3], 10, 64)
		if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
			continue
		}
		row := unixProcRow{pid: pid, ppid: ppid, pgid: pgid, rssKB: rss}
		all = append(all, row)
		children[ppid] = append(children[ppid], row)
	}

	seen := map[int]bool{}
	var result []unixProcRow
	queue := []int{rootPID}
	// Seed with rootPID and any process already sharing rootPID's process group.
	for _, row := range all {
		if row.pid == rootPID || row.pgid == rootPID {
			if !seen[row.pid] {
				seen[row.pid] = true
				result = append(result, row)
				queue = append(queue, row.pid)
			}
		}
	}
	// BFS over ppid edges so tools like pnpm/mise that place children in sub-pgids are included too.
	for len(queue) > 0 {
		cur := queue[0]
		queue = queue[1:]
		for _, child := range children[cur] {
			if !seen[child.pid] {
				seen[child.pid] = true
				result = append(result, child)
				queue = append(queue, child.pid)
			}
		}
	}
	return result
}

func killPreviewProcessGroup(pid int) {
	if pid <= 0 {
		return
	}
	tree := listUnixProcessTree(pid)
	// Signal process groups first (leaf-to-root order), then individual PIDs.
	pgids := map[int]bool{pid: true}
	for _, row := range tree {
		if row.pgid > 0 && row.pgid != 1 {
			pgids[row.pgid] = true
		}
	}
	for pg := range pgids {
		_ = syscall.Kill(-pg, syscall.SIGTERM)
	}
	for _, row := range tree {
		if row.pid > 0 {
			_ = syscall.Kill(row.pid, syscall.SIGTERM)
		}
	}

	deadline := time.Now().Add(1500 * time.Millisecond)
	for time.Now().Before(deadline) {
		alive := false
		if syscall.Kill(-pid, 0) == nil {
			alive = true
		} else {
			for _, row := range tree {
				if row.pid > 0 && syscall.Kill(row.pid, 0) == nil {
					alive = true
					break
				}
			}
		}
		if !alive {
			return
		}
		time.Sleep(40 * time.Millisecond)
	}

	// Escalate to SIGKILL on any surviving descendants.
	for pg := range pgids {
		_ = syscall.Kill(-pg, syscall.SIGKILL)
	}
	for _, row := range tree {
		if row.pid > 0 {
			_ = syscall.Kill(row.pid, syscall.SIGKILL)
		}
	}
}

func measureProcessGroupRSSBytes(pgid int) int64 {
	tree := listUnixProcessTree(pgid)
	var totalKB int64
	for _, row := range tree {
		if row.rssKB > 0 {
			totalKB += row.rssKB
		}
	}
	return totalKB * 1024
}
