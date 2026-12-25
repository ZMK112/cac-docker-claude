//go:build windows

package main

import (
	"errors"
	"os"
)

func checkPathOwnedByCurrentUser(info os.FileInfo) error {
	return nil
}

func openOwnedRegularNoFollow(localPath string) (*os.File, os.FileInfo, error) {
	return openRegularFileNonBlock(localPath)
}

func tryFlockExclusiveNonBlock(lockPath string) (func(), error) {
	return nil, &MacProtocolError{
		Code:    MacErrInternal,
		Message: "macOS receiver commit lock unsupported on Windows",
		Cause:   errors.New("unsupported platform"),
	}
}
