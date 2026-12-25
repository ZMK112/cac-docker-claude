//go:build !darwin || !cgo

package main

import "errors"

func cloneFileFast(src, dst string) error {
	return errors.New("clonefile unsupported on this platform")
}
