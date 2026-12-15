//go:build !windows

package main

import (
	"bufio"
	"errors"
	"fmt"
	"net"
	"os"
	"strings"
	"sync"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const triggerSocketProbeTimeout = 1 * time.Second

var triggerSocketProcMu sync.Mutex

// withTriggerSocketLock serializes unix socket startup and teardown across both
// concurrent goroutines in this process and independent cac-clip processes using
// a sibling advisory lock file in the same directory.
func withTriggerSocketLock(sockPath string, fn func() error) error {
	triggerSocketProcMu.Lock()
	defer triggerSocketProcMu.Unlock()

	lockPath := sockPath + ".lock"
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return fmt.Errorf("open trigger socket lock %s: %w", lockPath, err)
	}
	defer f.Close()

	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX); err != nil {
		return fmt.Errorf("acquire trigger socket lock %s: %w", lockPath, err)
	}
	defer func() {
		_ = unix.Flock(int(f.Fd()), unix.LOCK_UN)
	}()

	return fn()
}

// probeTriggerSocketState probes an existing Unix domain socket path using the
// existing "ping" IPC command. It distinguishes a live listener from a verified
// stale socket path (ECONNREFUSED / ENOENT) so live instances are never unlinked.
func probeTriggerSocketState(sockPath string) (alive bool, stale bool, err error) {
	conn, dialErr := net.DialTimeout("unix", sockPath, triggerSocketProbeTimeout)
	if dialErr != nil {
		if errors.Is(dialErr, syscall.ECONNREFUSED) || errors.Is(dialErr, syscall.ENOENT) || os.IsNotExist(dialErr) {
			return false, true, nil
		}
		return false, false, dialErr
	}
	defer conn.Close()

	_ = conn.SetDeadline(time.Now().Add(triggerSocketProbeTimeout))
	if _, werr := fmt.Fprintln(conn, "ping"); werr == nil {
		if line, rerr := bufio.NewReader(conn).ReadString('\n'); rerr == nil {
			reply := strings.TrimSpace(line)
			if reply == "OK pong" || reply != "" {
				return true, false, nil
			}
		}
	}
	// Dial succeeded, meaning the kernel has an active listener bound to sockPath.
	return true, false, nil
}
