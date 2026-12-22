//go:build !windows

package main

import (
	"fmt"
	"os"
	"syscall"
)

// openRegularFileNonBlock opens a local path with O_NONBLOCK so a FIFO/pipe swapped in
// between Stat and Open never hangs the worker, verifies IsRegular via fstat on the open
// descriptor, then clears O_NONBLOCK for normal blocking reads.
func openRegularFileNonBlock(localPath string) (*os.File, os.FileInfo, error) {
	fd, err := syscall.Open(localPath, syscall.O_RDONLY|syscall.O_NONBLOCK|syscall.O_CLOEXEC, 0)
	if err != nil {
		return nil, nil, err
	}
	f := os.NewFile(uintptr(fd), localPath)
	if f == nil {
		_ = syscall.Close(fd)
		return nil, nil, fmt.Errorf("failed to wrap opened descriptor for %q", localPath)
	}
	info, err := f.Stat()
	if err != nil {
		_ = f.Close()
		return nil, nil, err
	}
	if !info.Mode().IsRegular() {
		_ = f.Close()
		return nil, nil, fmt.Errorf("unsupported non-regular file %q", localPath)
	}
	_ = syscall.SetNonblock(fd, false)
	return f, info, nil
}
