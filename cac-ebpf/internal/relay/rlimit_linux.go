//go:build linux

package relay

import (
	"fmt"

	"golang.org/x/sys/unix"
)

// CheckRLimitNoFile verifies that RLIMIT_NOFILE can safely hold maxSessions
// under worst-case splice(2) FD consumption (2 sockets + 2 pipes = 6 FDs/session).
func CheckRLimitNoFile(maxSessions int) (effectiveMax int, currentLimit uint64, err error) {
	return CheckRLimitNoFileForMode(maxSessions, ModeSplice)
}

// CheckRLimitNoFileForMode verifies that RLIMIT_NOFILE can safely hold maxSessions
// for the chosen relay mode:
//   - ModeCopy:    2 FDs/session (client + upstream sockets)
//   - ModeSplice:  6 FDs/session (2 sockets + 2 bidirectional splice pipes)
//   - ModeSockmap: 6 FDs/session (shared reactor uses 2 global FDs, but any session can
//     fall back to splice on prequeued data or attach error, so reserve full splice headroom)
func CheckRLimitNoFileForMode(maxSessions int, mode Mode) (effectiveMax int, currentLimit uint64, err error) {
	var rl unix.Rlimit
	if err := unix.Getrlimit(unix.RLIMIT_NOFILE, &rl); err != nil {
		return maxSessions, 0, fmt.Errorf("getrlimit(RLIMIT_NOFILE): %w", err)
	}
	const reserveFDs = 64
	var fdsPerActive uint64 = 6
	if mode == ModeCopy {
		fdsPerActive = 2
	}
	if rl.Cur <= reserveFDs+fdsPerActive {
		return 0, rl.Cur, fmt.Errorf("RLIMIT_NOFILE (%d) is too small", rl.Cur)
	}
	budget := int((rl.Cur - reserveFDs) / fdsPerActive)
	if maxSessions <= 0 || maxSessions > budget {
		return budget, rl.Cur, nil
	}
	return maxSessions, rl.Cur, nil
}
