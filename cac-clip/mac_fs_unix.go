//go:build !windows

package main

import (
	"errors"
	"fmt"
	"os"
	"syscall"

	"golang.org/x/sys/unix"
)

func checkPathOwnedByCurrentUser(info os.FileInfo) error {
	st, ok := info.Sys().(*syscall.Stat_t)
	if !ok || st == nil {
		return nil
	}
	if int(st.Uid) != os.Geteuid() {
		return fmt.Errorf("path owned by uid %d (expected %d)", st.Uid, os.Geteuid())
	}
	return nil
}

func openOwnedRegularNoFollow(localPath string) (*os.File, os.FileInfo, error) {
	fd, err := syscall.Open(localPath, syscall.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	f := os.NewFile(uintptr(fd), localPath)
	if f == nil {
		_ = syscall.Close(fd)
		return nil, nil, fmt.Errorf("failed wrapping file descriptor for %q", localPath)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	if !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, nil, fmt.Errorf("non-regular file rejected")
	}
	if err := checkPathOwnedByCurrentUser(info); err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	_ = syscall.SetNonblock(fd, false)
	return f, info, nil
}

func tryFlockExclusiveNonBlock(lockPath string) (func(), error) {
	f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, &MacProtocolError{Code: MacErrInternal, Message: "failed opening commit lock", Cause: err}
	}
	if err := unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		_ = f.Close()
		if errors.Is(err, unix.EWOULDBLOCK) || errors.Is(err, unix.EAGAIN) {
			return nil, &MacProtocolError{
				Code:    MacErrBusy,
				Message: "another clipboard commit is already in progress for this user",
			}
		}
		return nil, &MacProtocolError{Code: MacErrInternal, Message: "failed acquiring commit lock", Cause: err}
	}
	return func() {
		_ = unix.Flock(int(f.Fd()), unix.LOCK_UN)
		_ = f.Close()
	}, nil
}
