//go:build linux

package main

import (
	"context"
	"errors"
	"fmt"
	"os"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/xproto"
)

var linuxKeysymMap = map[string]xproto.Keysym{
	"space":    0x0020,
	"home":     0xff50,
	"pageup":   0xff55,
	"pagedown": 0xff56,
	"end":      0xff57,
	"insert":   0xff63,
	"f1":       0xffbe,
	"f2":       0xffbf,
	"f3":       0xffc0,
	"f4":       0xffc1,
	"f5":       0xffc2,
	"f6":       0xffc3,
	"f7":       0xffc4,
	"f8":       0xffc5,
	"f9":       0xffc6,
	"f10":      0xffc7,
	"f11":      0xffc8,
	"f12":      0xffc9,
}

func linuxKeysym(key string) (xproto.Keysym, bool) {
	if len(key) == 1 {
		return xproto.Keysym(key[0]), true
	}
	sym, ok := linuxKeysymMap[key]
	return sym, ok
}

func ListenHotkey(ctx context.Context, spec HotkeySpec, onReady, onTrigger func()) error {
	if os.Getenv("DISPLAY") == "" {
		if os.Getenv("WAYLAND_DISPLAY") != "" {
			return errWaylandNoX11
		}
		return errors.New("DISPLAY is not set (X11 is required for global hotkey listening on Linux)")
	}

	targetSym, ok := linuxKeysym(spec.Key)
	if !ok {
		return fmt.Errorf("unsupported Linux key %q", spec.Key)
	}

	conn, err := xgb.NewConn()
	if err != nil {
		return fmt.Errorf("connect X11 display: %w", err)
	}
	defer conn.Close()

	setup := xproto.Setup(conn)
	root := setup.DefaultScreen(conn).Root

	count := byte(setup.MaxKeycode - setup.MinKeycode + 1)
	kmap, err := xproto.GetKeyboardMapping(conn, setup.MinKeycode, count).Reply()
	if err != nil {
		return fmt.Errorf("query X11 keyboard mapping: %w", err)
	}
	perCode := int(kmap.KeysymsPerKeycode)
	if perCode == 0 {
		return errors.New("X11 keyboard mapping returned zero keysyms per keycode")
	}

	var targetCode xproto.Keycode
	for i := 0; i < int(count); i++ {
		base := i * perCode
		for col := 0; col < perCode && base+col < len(kmap.Keysyms); col++ {
			if kmap.Keysyms[base+col] == targetSym {
				targetCode = setup.MinKeycode + xproto.Keycode(i)
				break
			}
		}
		if targetCode != 0 {
			break
		}
	}
	if targetCode == 0 {
		return fmt.Errorf("could not resolve X11 keycode for key %q", spec.Key)
	}

	var baseMods uint16
	if spec.Mods.Shift {
		baseMods |= xproto.ModMaskShift
	}
	if spec.Mods.Ctrl {
		baseMods |= xproto.ModMaskControl
	}
	if spec.Mods.Alt {
		baseMods |= xproto.ModMask1
	}
	if spec.Mods.Super {
		baseMods |= xproto.ModMask4
	}

	// Grab across CapsLock (Lock) and NumLock (Mod2) combinations so hotkey
	// continues working regardless of toggle-key state.
	lockVariants := []uint16{
		0,
		xproto.ModMaskLock,
		xproto.ModMask2,
		xproto.ModMaskLock | xproto.ModMask2,
	}
	var grabbed []uint16
	for _, extra := range lockVariants {
		m := baseMods | extra
		if err := xproto.GrabKeyChecked(
			conn, true, root, m, targetCode,
			xproto.GrabModeAsync, xproto.GrabModeAsync,
		).Check(); err != nil {
			for _, prev := range grabbed {
				_ = xproto.UngrabKeyChecked(conn, targetCode, root, prev).Check()
			}
			return fmt.Errorf("X11 GrabKey(%s) failed (%v); another app may own this hotkey — customize with --hotkey", spec.FormatForOS("linux"), err)
		}
		grabbed = append(grabbed, m)
	}
	defer func() {
		for _, m := range grabbed {
			_ = xproto.UngrabKeyChecked(conn, targetCode, root, m).Check()
		}
	}()

	stopDone := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			conn.Close()
		case <-stopDone:
		}
	}()
	defer close(stopDone)
	if onReady != nil {
		onReady()
	}

	for {
		ev, xerr := conn.WaitForEvent()
		if ev == nil && xerr == nil {
			if ctx.Err() != nil {
				return nil
			}
			return errors.New("X11 display connection closed")
		}
		if ev == nil {
			continue
		}
		if kp, ok := ev.(xproto.KeyPressEvent); ok && kp.Detail == targetCode {
			onTrigger()
		}
	}
}
