//go:build darwin && !cgo

package main

import "errors"

const darwinReceiverHasCGO = false

type darwinNoCGOPasteboardBackend struct {
	sessionPath string
}

func newDarwinPasteboardBackend(sessionPath string, _ func(func())) MacPasteboardBackend {
	return &darwinNoCGOPasteboardBackend{sessionPath: sessionPath}
}

func (b *darwinNoCGOPasteboardBackend) CheckSession() MacSessionStatus {
	return MacSessionStatus{
		Available: false,
		Path:      b.sessionPath,
		Reason:    "nocgo",
		Hint:      "macOS clipboard receiver requires a CGO-enabled Darwin binary (install official release or build on macOS with CGO_ENABLED=1)",
	}
}

func (b *darwinNoCGOPasteboardBackend) CurrentChangeCount() (int64, bool) {
	return 0, false
}

func (b *darwinNoCGOPasteboardBackend) WriteText(string) (int64, bool, error) {
	return 0, false, errors.New("macOS clipboard receiver requires building with CGO_ENABLED=1")
}

func (b *darwinNoCGOPasteboardBackend) WritePNG([]byte) (int64, bool, error) {
	return 0, false, errors.New("macOS clipboard receiver requires building with CGO_ENABLED=1")
}

func (b *darwinNoCGOPasteboardBackend) WriteFiles([]string) (int64, bool, error) {
	return 0, false, errors.New("macOS clipboard receiver requires building with CGO_ENABLED=1")
}
