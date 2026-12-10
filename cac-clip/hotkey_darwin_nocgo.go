//go:build darwin && !cgo

package main

import (
	"context"
	"errors"
)

func ListenHotkey(ctx context.Context, spec HotkeySpec, onReady, onTrigger func()) error {
	return errors.New("macOS hotkey listener requires building with CGO_ENABLED=1")
}
