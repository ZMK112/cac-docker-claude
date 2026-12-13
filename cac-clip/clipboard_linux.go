//go:build linux

package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"time"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/xproto"
)

var preferredImageMIMEs = []string{
	"image/png",
	"image/webp",
	"image/jpeg",
	"image/bmp",
	"image/tiff",
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	if os.Getenv("WAYLAND_DISPLAY") != "" {
		if _, err := exec.LookPath("wl-paste"); err == nil {
			pngBytes, err := readWaylandClipboardImagePNG(maxBytes)
			if err == nil || !errors.Is(err, ErrNoImage) {
				return pngBytes, err
			}
			// If Wayland clipboard had no image and X11/XWayland DISPLAY is not set, return ErrNoImage.
			if os.Getenv("DISPLAY") == "" {
				return nil, ErrNoImage
			}
		} else if os.Getenv("DISPLAY") == "" {
			return nil, errors.New("Wayland session requires wl-paste (wl-clipboard) to read clipboard images")
		}
	}

	if os.Getenv("DISPLAY") == "" {
		return nil, errors.New("no graphical clipboard display found (DISPLAY / WAYLAND_DISPLAY unset)")
	}

	if _, err := exec.LookPath("xclip"); err == nil {
		return readXclipImagePNG(maxBytes)
	}
	return readX11ClipboardImagePNGPureGo(maxBytes)
}

func runBoundedClipboardCmd(parentCtx context.Context, timeout time.Duration, limit int64, name string, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(parentCtx, timeout)
	defer cancel()
	if limit <= 0 || limit > MaxHardRawInputBytes {
		limit = MaxHardRawInputBytes
	}
	cmd := exec.CommandContext(ctx, name, args...)
	out := newLimitedBuffer(int(limit), cancel)
	cmd.Stdout = out
	err := cmd.Run()
	if out.Overflowed() {
		return nil, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, limit)
	}
	if err != nil {
		return nil, err
	}
	return out.Bytes(), nil
}

func readWaylandClipboardImagePNG(maxBytes int) ([]byte, error) {
	out, err := runBoundedClipboardCmd(context.Background(), 2*time.Second, MaxRemoteOutputBytes, "wl-paste", "--list-types")
	if err != nil {
		return nil, ErrNoImage
	}
	mime := pickPreferredMIME(strings.Fields(string(out)))
	if mime == "" {
		return nil, ErrNoImage
	}
	raw, err := runBoundedClipboardCmd(context.Background(), 5*time.Second, rawInputCapBytes(maxBytes), "wl-paste", "--no-newline", "--type", mime)
	if err != nil {
		if errors.Is(err, ErrImageTooLarge) {
			return nil, err
		}
		return nil, ErrNoImage
	}
	if len(raw) == 0 {
		return nil, ErrNoImage
	}
	return NormalizeToPNGWithLimit(raw, maxBytes)
}

func readXclipImagePNG(maxBytes int) ([]byte, error) {
	out, err := runBoundedClipboardCmd(context.Background(), 2*time.Second, MaxRemoteOutputBytes, "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o")
	if err != nil {
		return nil, ErrNoImage
	}
	mime := pickPreferredMIME(strings.Fields(string(out)))
	if mime == "" {
		return nil, ErrNoImage
	}
	raw, err := runBoundedClipboardCmd(context.Background(), 5*time.Second, rawInputCapBytes(maxBytes), "xclip", "-selection", "clipboard", "-t", mime, "-o")
	if err != nil {
		if errors.Is(err, ErrImageTooLarge) {
			return nil, err
		}
		return nil, ErrNoImage
	}
	if len(raw) == 0 {
		return nil, ErrNoImage
	}
	return NormalizeToPNGWithLimit(raw, maxBytes)
}

func pickPreferredMIME(avail []string) string {
	set := make(map[string]struct{}, len(avail))
	for _, t := range avail {
		set[strings.TrimSpace(t)] = struct{}{}
	}
	for _, want := range preferredImageMIMEs {
		if _, ok := set[want]; ok {
			return want
		}
	}
	for _, t := range avail {
		t = strings.TrimSpace(t)
		if strings.HasPrefix(t, "image/") {
			return t
		}
	}
	return ""
}

func readX11ClipboardImagePNGPureGo(maxBytes int) ([]byte, error) {
	conn, err := xgb.NewConn()
	if err != nil {
		return nil, fmt.Errorf("connect X11 display: %w", err)
	}
	defer conn.Close()

	setup := xproto.Setup(conn)
	root := setup.DefaultScreen(conn).Root

	win, err := xproto.NewWindowId(conn)
	if err != nil {
		return nil, err
	}
	if err := xproto.CreateWindowChecked(
		conn, 0, win, root, 0, 0, 1, 1, 0,
		xproto.WindowClassInputOnly, 0 /* CopyFromParent */, 0, nil,
	).Check(); err != nil {
		return nil, err
	}
	defer xproto.DestroyWindow(conn, win)

	atomClipboard, err := internAtom(conn, "CLIPBOARD")
	if err != nil {
		return nil, err
	}
	atomTargets, err := internAtom(conn, "TARGETS")
	if err != nil {
		return nil, err
	}
	atomProp, err := internAtom(conn, "CAC_CLIP_DATA")
	if err != nil {
		return nil, err
	}

	targetsRaw, _, err := requestX11Selection(conn, win, atomClipboard, atomTargets, atomProp, MaxRemoteOutputBytes)
	if err != nil || len(targetsRaw) < 4 {
		return nil, ErrNoImage
	}

	var availNames []string
	for i := 0; i+4 <= len(targetsRaw); i += 4 {
		atomID := xproto.Atom(uint32(targetsRaw[i]) | uint32(targetsRaw[i+1])<<8 | uint32(targetsRaw[i+2])<<16 | uint32(targetsRaw[i+3])<<24)
		if atomID == 0 {
			continue
		}
		rep, err := xproto.GetAtomName(conn, atomID).Reply()
		if err == nil {
			availNames = append(availNames, rep.Name)
		}
	}

	mime := pickPreferredMIME(availNames)
	if mime == "" {
		return nil, ErrNoImage
	}
	atomMime, err := internAtom(conn, mime)
	if err != nil {
		return nil, err
	}
	raw, _, err := requestX11Selection(conn, win, atomClipboard, atomMime, atomProp, rawInputCapBytes(maxBytes))
	if err != nil {
		if errors.Is(err, ErrImageTooLarge) {
			return nil, err
		}
		return nil, ErrNoImage
	}
	if len(raw) == 0 {
		return nil, ErrNoImage
	}
	return NormalizeToPNGWithLimit(raw, maxBytes)
}

func internAtom(conn *xgb.Conn, name string) (xproto.Atom, error) {
	rep, err := xproto.InternAtom(conn, false, uint16(len(name)), name).Reply()
	if err != nil {
		return 0, err
	}
	return rep.Atom, nil
}

func requestX11Selection(conn *xgb.Conn, win xproto.Window, selection, target, prop xproto.Atom, maxRawBytes int64) ([]byte, xproto.Atom, error) {
	xproto.DeleteProperty(conn, win, prop)
	if err := xproto.ConvertSelectionChecked(conn, win, selection, target, prop, xproto.TimeCurrentTime).Check(); err != nil {
		return nil, 0, err
	}

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		ev, xerr := conn.PollForEvent()
		if xerr != nil {
			return nil, 0, xerr
		}
		if ev == nil {
			time.Sleep(5 * time.Millisecond)
			continue
		}
		sn, ok := ev.(xproto.SelectionNotifyEvent)
		if !ok {
			continue
		}
		if sn.Property == xproto.AtomNone {
			return nil, 0, ErrNoImage
		}
		atomIncr, _ := internAtom(conn, "INCR")
		rep, err := xproto.GetProperty(conn, false, win, prop, xproto.GetPropertyTypeAny, 0, 1<<24).Reply()
		if err != nil {
			return nil, 0, err
		}
		if rep.Type == atomIncr {
			return readX11IncrProperty(conn, win, prop, maxRawBytes)
		}
		xproto.DeleteProperty(conn, win, prop)
		if maxRawBytes > 0 && int64(len(rep.Value)) > maxRawBytes {
			return nil, 0, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, maxRawBytes)
		}
		return rep.Value, rep.Type, nil
	}
	return nil, 0, errors.New("X11 selection timeout")
}

func readX11IncrProperty(conn *xgb.Conn, win xproto.Window, prop xproto.Atom, maxRawBytes int64) ([]byte, xproto.Atom, error) {
	if err := xproto.ChangeWindowAttributesChecked(conn, win, xproto.CwEventMask, []uint32{xproto.EventMaskPropertyChange}).Check(); err != nil {
		return nil, 0, err
	}
	xproto.DeleteProperty(conn, win, prop)

	if maxRawBytes <= 0 || maxRawBytes > MaxHardRawInputBytes {
		maxRawBytes = rawInputCapBytes(MaxImageBytes)
	}
	var buf bytes.Buffer
	var propType xproto.Atom
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		ev, xerr := conn.PollForEvent()
		if xerr != nil {
			return nil, 0, xerr
		}
		if ev == nil {
			time.Sleep(5 * time.Millisecond)
			continue
		}
		pe, ok := ev.(xproto.PropertyNotifyEvent)
		if !ok || pe.Atom != prop || pe.State != xproto.PropertyNewValue {
			continue
		}
		rep, err := xproto.GetProperty(conn, true, win, prop, xproto.GetPropertyTypeAny, 0, 1<<24).Reply()
		if err != nil {
			return nil, 0, err
		}
		if len(rep.Value) == 0 {
			return buf.Bytes(), propType, nil
		}
		propType = rep.Type
		if int64(buf.Len())+int64(len(rep.Value)) > maxRawBytes {
			return nil, 0, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, maxRawBytes)
		}
		buf.Write(rep.Value)
	}
	return nil, 0, errors.New("X11 INCR clipboard timeout")
}
