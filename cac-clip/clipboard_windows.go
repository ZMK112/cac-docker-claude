//go:build windows

package main

import (
	"errors"
	"fmt"
	"math"
	"syscall"
	"time"
	"unsafe"
)

const cfDIB = 8

var (
	user32                       = syscall.NewLazyDLL("user32.dll")
	kernel32                     = syscall.NewLazyDLL("kernel32.dll")
	procOpenClipboard            = user32.NewProc("OpenClipboard")
	procCloseClipboard           = user32.NewProc("CloseClipboard")
	procGetClipboardData         = user32.NewProc("GetClipboardData")
	procIsClipboardFormatAvail   = user32.NewProc("IsClipboardFormatAvailable")
	procRegisterClipboardFormatW = user32.NewProc("RegisterClipboardFormatW")
	procGlobalLock               = kernel32.NewProc("GlobalLock")
	procGlobalUnlock             = kernel32.NewProc("GlobalUnlock")
	procGlobalSize               = kernel32.NewProc("GlobalSize")
	procRtlMoveMemory            = kernel32.NewProc("RtlMoveMemory")
)

func openClipboardWithRetry() error {
	var lastErr error
	for i := 0; i < 6; i++ {
		r, _, err := procOpenClipboard.Call(0)
		if r != 0 {
			return nil
		}
		lastErr = err
		time.Sleep(15 * time.Millisecond)
	}
	return fmt.Errorf("OpenClipboard failed: %w", lastErr)
}

func registerClipboardFormat(name string) uint32 {
	p, err := syscall.UTF16PtrFromString(name)
	if err != nil {
		return 0
	}
	r, _, _ := procRegisterClipboardFormatW.Call(uintptr(unsafe.Pointer(p)))
	return uint32(r)
}

func readClipboardFormatBytes(format uint32, maxRead int) ([]byte, error) {
	avail, _, _ := procIsClipboardFormatAvail.Call(uintptr(format))
	if avail == 0 {
		return nil, ErrNoImage
	}
	handle, _, err := procGetClipboardData.Call(uintptr(format))
	if handle == 0 {
		return nil, fmt.Errorf("GetClipboardData(%d): %w", format, err)
	}
	size, _, _ := procGlobalSize.Call(handle)
	if size == 0 {
		return nil, ErrNoImage
	}
	limitU64 := uint64(MaxHardRawInputBytes)
	if maxRead > 0 && uint64(maxRead) < limitU64 {
		limitU64 = uint64(maxRead)
	}
	if uint64(size) > limitU64 || uint64(size) > math.MaxInt32 {
		return nil, fmt.Errorf("%w (%d bytes)", ErrImageTooLarge, uint64(size))
	}
	ptr, _, err := procGlobalLock.Call(handle)
	if ptr == 0 {
		return nil, fmt.Errorf("GlobalLock: %w", err)
	}
	defer procGlobalUnlock.Call(handle)

	out := make([]byte, int(uint64(size)))
	procRtlMoveMemory.Call(uintptr(unsafe.Pointer(&out[0])), ptr, size)
	return out, nil
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	if err := openClipboardWithRetry(); err != nil {
		return nil, err
	}
	defer procCloseClipboard.Call()

	effMax := effectiveMaxPNGBytes(maxBytes)
	rawLimit := int(rawInputCapBytes(effMax))

	for _, fmtName := range []string{"PNG", "image/png"} {
		fmtID := registerClipboardFormat(fmtName)
		if fmtID == 0 {
			continue
		}
		raw, err := readClipboardFormatBytes(fmtID, rawLimit)
		if err == nil {
			return NormalizeToPNGWithLimit(raw, effMax)
		}
		if errors.Is(err, ErrImageTooLarge) {
			return nil, err
		}
	}

	dib, err := readClipboardFormatBytes(cfDIB, rawLimit)
	if err != nil {
		if errors.Is(err, ErrImageTooLarge) {
			return nil, err
		}
		return nil, ErrNoImage
	}
	pngBytes, err := DecodeDIBToPNGWithLimit(dib, effMax)
	if err != nil {
		return nil, err
	}
	return NormalizeToPNGWithLimit(pngBytes, effMax)
}
