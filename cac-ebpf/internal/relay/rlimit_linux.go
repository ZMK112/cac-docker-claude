//go:build linux

package relay

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// CheckRLimitNoFile verifies that RLIMIT_NOFILE can safely hold maxSessions
// (each active session uses 2 TCP sockets, while sockmap mode shares a single
// reactor epfd+evfd across all sessions; reserveFDs covers listener, reactor,
// BPF maps/progs, and status writes).
func CheckRLimitNoFile(maxSessions int) (effectiveMax int, currentLimit uint64, err error) {
	var rl unix.Rlimit
	if err := unix.Getrlimit(unix.RLIMIT_NOFILE, &rl); err != nil {
		return maxSessions, 0, fmt.Errorf("getrlimit(RLIMIT_NOFILE): %w", err)
	}
	const (
		reserveFDs   = 64
		fdsPerActive = 2
	)
	if rl.Cur <= reserveFDs+fdsPerActive {
		return 0, rl.Cur, fmt.Errorf("RLIMIT_NOFILE (%d) is too small", rl.Cur)
	}
	budget := int((rl.Cur - reserveFDs) / fdsPerActive)
	if maxSessions <= 0 || maxSessions > budget {
		return budget, rl.Cur, nil
	}
	return maxSessions, rl.Cur, nil
}
