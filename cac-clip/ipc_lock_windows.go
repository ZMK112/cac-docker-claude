//go:build windows

package main

func withTriggerSocketLock(_ string, fn func() error) error {
	return fn()
}

func probeTriggerSocketState(_ string) (alive bool, stale bool, err error) {
	return false, false, nil
}
