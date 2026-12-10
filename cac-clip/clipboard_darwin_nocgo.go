//go:build darwin && !cgo

package main

import "errors"

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	return nil, errors.New("macOS clipboard access requires building with CGO_ENABLED=1")
}
