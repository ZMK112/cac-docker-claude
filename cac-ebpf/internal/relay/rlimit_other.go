//go:build !linux

package relay

func CheckRLimitNoFile(maxSessions int) (int, uint64, error) {
	return CheckRLimitNoFileForMode(maxSessions, ModeSplice)
}

func CheckRLimitNoFileForMode(maxSessions int, _ Mode) (int, uint64, error) {
	if maxSessions <= 0 {
		return 512, 0, nil
	}
	return maxSessions, 0, nil
}
