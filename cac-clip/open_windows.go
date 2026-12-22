//go:build windows

package main

import (
	"fmt"
	"os"
)

func openRegularFileNonBlock(localPath string) (*os.File, os.FileInfo, error) {
	f, err := os.Open(localPath)
	if err != nil {
		return nil, nil, err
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
	return f, info, nil
}
