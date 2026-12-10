//go:build windows

package main

import (
	"context"
	"fmt"
	"runtime"
	"unsafe"
)

const (
	modAlt      = 0x0001
	modControl  = 0x0002
	modShift    = 0x0004
	modWin      = 0x0008
	modNoRepeat = 0x4000

	wmHotkey = 0x0312
	wmQuit   = 0x0012

	hotKeyID = 1
)

var (
	procRegisterHotKey     = user32.NewProc("RegisterHotKey")
	procUnregisterHotKey   = user32.NewProc("UnregisterHotKey")
	procGetMessageW        = user32.NewProc("GetMessageW")
	procPostThreadMessageW = user32.NewProc("PostThreadMessageW")
	procGetCurrentThreadId = kernel32.NewProc("GetCurrentThreadId")
)

type winPoint struct {
	X, Y int32
}

type winMsg struct {
	Hwnd    uintptr
	Message uint32
	WParam  uintptr
	LParam  uintptr
	Time    uint32
	Pt      winPoint
}

var windowsVKMap = map[string]uintptr{
	"space":    0x20,
	"pageup":   0x21,
	"pagedown": 0x22,
	"end":      0x23,
	"home":     0x24,
	"insert":   0x2D,
	"f1":       0x70,
	"f2":       0x71,
	"f3":       0x72,
	"f4":       0x73,
	"f5":       0x74,
	"f6":       0x75,
	"f7":       0x76,
	"f8":       0x77,
	"f9":       0x78,
	"f10":      0x79,
	"f11":      0x7A,
	"f12":      0x7B,
	";":        0xBA,
	"=":        0xBB,
	",":        0xBC,
	"-":        0xBD,
	".":        0xBE,
	"/":        0xBF,
	"`":        0xC0,
	"[":        0xDB,
	"\\":       0xDC,
	"]":        0xDD,
	"'":        0xDE,
}

func windowsVK(key string) (uintptr, bool) {
	if len(key) == 1 {
		ch := key[0]
		if ch >= 'a' && ch <= 'z' {
			return uintptr(ch - 'a' + 'A'), true
		}
		if ch >= '0' && ch <= '9' {
			return uintptr(ch), true
		}
	}
	vk, ok := windowsVKMap[key]
	return vk, ok
}

func ListenHotkey(ctx context.Context, spec HotkeySpec, onReady, onTrigger func()) error {
	vk, ok := windowsVK(spec.Key)
	if !ok {
		return fmt.Errorf("unsupported Windows virtual key %q", spec.Key)
	}
	var mods uintptr = modNoRepeat
	if spec.Mods.Alt {
		mods |= modAlt
	}
	if spec.Mods.Ctrl {
		mods |= modControl
	}
	if spec.Mods.Shift {
		mods |= modShift
	}
	if spec.Mods.Super {
		mods |= modWin
	}

	errCh := make(chan error, 1)
	go func() {
		runtime.LockOSThread()
		defer runtime.UnlockOSThread()

		tid, _, _ := procGetCurrentThreadId.Call()
		r, _, err := procRegisterHotKey.Call(0, hotKeyID, mods, vk)
		if r == 0 {
			errCh <- fmt.Errorf("RegisterHotKey(%s) failed: %w (another program may already own this hotkey; override with --hotkey)", spec.FormatForOS("windows"), err)
			return
		}
		defer procUnregisterHotKey.Call(0, hotKeyID)

		// Notify readiness once RegisterHotKey succeeds; GetMessageW below drains events.
		if onReady != nil {
			onReady()
		}
		stopDone := make(chan struct{})
		go func() {
			select {
			case <-ctx.Done():
				procPostThreadMessageW.Call(tid, wmQuit, 0, 0)
			case <-stopDone:
			}
		}()

		var msg winMsg
		for {
			ret, _, callErr := procGetMessageW.Call(uintptr(unsafe.Pointer(&msg)), 0, 0, 0)
			switch int32(ret) {
			case -1:
				close(stopDone)
				errCh <- fmt.Errorf("GetMessageW failed: %w", callErr)
				return
			case 0:
				close(stopDone)
				errCh <- nil
				return
			default:
				if msg.Message == wmHotkey && msg.WParam == hotKeyID {
					onTrigger()
				}
			}
		}
	}()

	return <-errCh
}
