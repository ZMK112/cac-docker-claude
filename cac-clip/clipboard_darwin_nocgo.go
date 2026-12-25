//go:build darwin && !cgo

package main

import "errors"

func ReadClipboardPayload(maxImageBytes int, maxFileBytes int64) (ClipboardPayload, error) {
	return ClipboardPayload{}, errors.New("macOS clipboard access requires building with CGO_ENABLED=1")
}

func ReadClipboardPayloadWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	return ClipboardPayload{}, errors.New("macOS clipboard access requires building with CGO_ENABLED=1")
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	return nil, errors.New("macOS clipboard access requires building with CGO_ENABLED=1")
}
