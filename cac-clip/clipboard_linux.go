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
	"sync"
	"time"
	"unicode/utf8"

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

var preferredFileMIMEs = []string{
	"x-special/gnome-copied-files",
	"text/uri-list",
}

var preferredTextMIMEs = []string{
	"UTF8_STRING",
	"text/plain;charset=utf-8",
	"text/plain",
}

func pickPreferredTextMIME(avail []string) string {
	set := make(map[string]struct{}, len(avail))
	for _, t := range avail {
		set[strings.TrimSpace(t)] = struct{}{}
	}
	for _, want := range preferredTextMIMEs {
		if _, ok := set[want]; ok {
			return want
		}
	}
	return ""
}

func pickAvailableFileMIMEs(avail []string) []string {
	set := make(map[string]struct{}, len(avail))
	for _, t := range avail {
		set[strings.TrimSpace(t)] = struct{}{}
	}
	var out []string
	for _, want := range preferredFileMIMEs {
		if _, ok := set[want]; ok {
			out = append(out, want)
		}
	}
	return out
}

func parseLinuxClipboardFilePaths(mime string, raw []byte) []string {
	if mime == "x-special/gnome-copied-files" {
		return parseGnomeCopiedFiles(raw)
	}
	return parseURIListFilePaths(raw)
}

type lookPathCacheEntry struct {
	ok      bool
	expires time.Time
}

var (
	lookPathCacheMu   sync.Mutex
	lookPathCachePATH string
	lookPathCache     = make(map[string]lookPathCacheEntry)
)

func hasClipboardTool(name string) bool {
	curPath := os.Getenv("PATH")
	now := time.Now()
	lookPathCacheMu.Lock()
	if lookPathCachePATH != curPath {
		lookPathCachePATH = curPath
		clear(lookPathCache)
	}
	if entry, found := lookPathCache[name]; found && now.Before(entry.expires) {
		lookPathCacheMu.Unlock()
		return entry.ok
	}
	lookPathCacheMu.Unlock()

	_, err := exec.LookPath(name)
	ok := err == nil
	ttl := 5 * time.Second
	if ok {
		ttl = 60 * time.Second
	}

	lookPathCacheMu.Lock()
	if lookPathCachePATH == curPath {
		lookPathCache[name] = lookPathCacheEntry{ok: ok, expires: time.Now().Add(ttl)}
	}
	lookPathCacheMu.Unlock()
	return ok
}

func invalidateClipboardTool(name string) {
	lookPathCacheMu.Lock()
	delete(lookPathCache, name)
	lookPathCacheMu.Unlock()
}

func ReadClipboardPayload(maxImageBytes int, maxFileBytes int64) (ClipboardPayload, error) {
	return ReadClipboardPayloadWithOptions(ClipboardReadOptions{
		MaxImageBytes:     maxImageBytes,
		MaxFileBytes:      maxFileBytes,
		SingleImageAsFile: false,
		AllowText:         false,
		AllowNetworkPaths: allowNetworkFilePaths(),
	})
}

func ReadClipboardPayloadWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	if os.Getenv("WAYLAND_DISPLAY") != "" {
		if hasClipboardTool("wl-paste") {
			payload, err := readWaylandClipboardPayloadWithOptions(opts)
			if err == nil || !errors.Is(err, ErrNoImage) {
				return payload, err
			}
			if os.Getenv("DISPLAY") == "" {
				return ClipboardPayload{}, ErrNoImage
			}
		} else if os.Getenv("DISPLAY") == "" {
			return ClipboardPayload{}, errors.New("Wayland session requires wl-paste (wl-clipboard) to read clipboard")
		}
	}

	if os.Getenv("DISPLAY") == "" {
		return ClipboardPayload{}, errors.New("no graphical clipboard display found (DISPLAY / WAYLAND_DISPLAY unset)")
	}

	if hasClipboardTool("xclip") {
		payload, err := readXclipClipboardPayloadWithOptions(opts)
		if err != nil && errors.Is(err, exec.ErrNotFound) {
			invalidateClipboardTool("xclip")
			return readX11ClipboardPayloadPureGoWithOptions(opts)
		}
		return payload, err
	}
	return readX11ClipboardPayloadPureGoWithOptions(opts)
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	if os.Getenv("WAYLAND_DISPLAY") != "" {
		if hasClipboardTool("wl-paste") {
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

	if hasClipboardTool("xclip") {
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
	return out.TakeBytes(), nil
}

func readWaylandClipboardPayloadWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	out, err := runBoundedClipboardCmd(context.Background(), 2*time.Second, MaxRemoteOutputBytes, "wl-paste", "--list-types")
	if err != nil {
		return ClipboardPayload{}, ErrNoImage
	}
	avail := strings.Fields(string(out))
	fileMIMEs := pickAvailableFileMIMEs(avail)
	if len(fileMIMEs) > 0 {
		var lastFileErr error
		for _, fmime := range fileMIMEs {
			raw, rerr := runBoundedClipboardCmd(context.Background(), 3*time.Second, MaxFileListClipboardBytes, "wl-paste", "--no-newline", "--type", fmime)
			if rerr != nil {
				if errors.Is(rerr, ErrImageTooLarge) {
					return ClipboardPayload{}, fmt.Errorf("%w (%s)", ErrFileTooLarge, fmime)
				}
				lastFileErr = rerr
				continue
			}
			if paths := parseLinuxClipboardFilePaths(fmime, raw); len(paths) > 0 {
				return preparePayloadFromPathsWithOptions(paths, opts)
			}
		}
		if lastFileErr != nil {
			// File MIME was advertised and reading failed: never fall back to plain text.
			return ClipboardPayload{}, fmt.Errorf("failed reading file list from Wayland clipboard: %w", lastFileErr)
		}
	}
	mime := pickPreferredMIME(avail)
	if mime != "" {
		raw, err := runBoundedClipboardCmd(context.Background(), 5*time.Second, rawInputCapBytes(opts.MaxImageBytes), "wl-paste", "--no-newline", "--type", mime)
		if err != nil {
			if errors.Is(err, ErrImageTooLarge) {
				return ClipboardPayload{}, err
			}
			return ClipboardPayload{}, ErrNoImage
		}
		if len(raw) == 0 {
			return ClipboardPayload{}, ErrNoImage
		}
		pngBytes, err := NormalizeToPNGWithLimit(raw, opts.MaxImageBytes)
		if err != nil {
			return ClipboardPayload{}, err
		}
		return ClipboardPayload{Kind: ClipboardKindImage, PNGData: pngBytes}, nil
	}
	if opts.AllowText {
		if textMIME := pickPreferredTextMIME(avail); textMIME != "" {
			effTextMax := effectiveMaxTextBytes(opts.MaxTextBytes)
			raw, terr := runBoundedClipboardCmd(context.Background(), 3*time.Second, int64(effTextMax), "wl-paste", "--no-newline", "--type", textMIME)
			if terr != nil {
				if errors.Is(terr, ErrImageTooLarge) {
					return ClipboardPayload{}, fmt.Errorf("%w (> %d bytes)", ErrTextTooLarge, effTextMax)
				}
				return ClipboardPayload{}, ErrNoImage
			}
			if len(raw) == 0 {
				return ClipboardPayload{}, ErrNoImage
			}
			if !utf8.Valid(raw) {
				return ClipboardPayload{}, ErrNoImage
			}
			return ClipboardPayload{Kind: ClipboardKindText, Text: string(raw)}, nil
		}
	}
	return ClipboardPayload{}, ErrNoImage
}

func readXclipClipboardPayloadWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	out, err := runBoundedClipboardCmd(context.Background(), 2*time.Second, MaxRemoteOutputBytes, "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o")
	if err != nil {
		return ClipboardPayload{}, ErrNoImage
	}
	avail := strings.Fields(string(out))
	fileMIMEs := pickAvailableFileMIMEs(avail)
	if len(fileMIMEs) > 0 {
		var lastFileErr error
		for _, fmime := range fileMIMEs {
			raw, rerr := runBoundedClipboardCmd(context.Background(), 3*time.Second, MaxFileListClipboardBytes, "xclip", "-selection", "clipboard", "-t", fmime, "-o")
			if rerr != nil {
				if errors.Is(rerr, ErrImageTooLarge) {
					return ClipboardPayload{}, fmt.Errorf("%w (%s)", ErrFileTooLarge, fmime)
				}
				lastFileErr = rerr
				continue
			}
			if paths := parseLinuxClipboardFilePaths(fmime, raw); len(paths) > 0 {
				return preparePayloadFromPathsWithOptions(paths, opts)
			}
		}
		if lastFileErr != nil {
			return ClipboardPayload{}, fmt.Errorf("failed reading file list from X11 clipboard: %w", lastFileErr)
		}
	}
	mime := pickPreferredMIME(avail)
	if mime != "" {
		raw, err := runBoundedClipboardCmd(context.Background(), 5*time.Second, rawInputCapBytes(opts.MaxImageBytes), "xclip", "-selection", "clipboard", "-t", mime, "-o")
		if err != nil {
			if errors.Is(err, ErrImageTooLarge) {
				return ClipboardPayload{}, err
			}
			return ClipboardPayload{}, ErrNoImage
		}
		if len(raw) == 0 {
			return ClipboardPayload{}, ErrNoImage
		}
		pngBytes, err := NormalizeToPNGWithLimit(raw, opts.MaxImageBytes)
		if err != nil {
			return ClipboardPayload{}, err
		}
		return ClipboardPayload{Kind: ClipboardKindImage, PNGData: pngBytes}, nil
	}
	if opts.AllowText {
		if textMIME := pickPreferredTextMIME(avail); textMIME != "" {
			effTextMax := effectiveMaxTextBytes(opts.MaxTextBytes)
			raw, terr := runBoundedClipboardCmd(context.Background(), 3*time.Second, int64(effTextMax), "xclip", "-selection", "clipboard", "-t", textMIME, "-o")
			if terr != nil {
				if errors.Is(terr, ErrImageTooLarge) {
					return ClipboardPayload{}, fmt.Errorf("%w (> %d bytes)", ErrTextTooLarge, effTextMax)
				}
				return ClipboardPayload{}, ErrNoImage
			}
			if len(raw) == 0 {
				return ClipboardPayload{}, ErrNoImage
			}
			if !utf8.Valid(raw) {
				return ClipboardPayload{}, ErrNoImage
			}
			return ClipboardPayload{Kind: ClipboardKindText, Text: string(raw)}, nil
		}
	}
	return ClipboardPayload{}, ErrNoImage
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

func readX11ClipboardRawPureGo(maxImageBytes int, includeFiles bool, allowText bool, maxTextBytes int) (filePaths []string, pngBytes []byte, text string, err error) {
	conn, err := xgb.NewConn()
	if err != nil {
		return nil, nil, "", fmt.Errorf("connect X11 display: %w", err)
	}
	defer conn.Close()

	setup := xproto.Setup(conn)
	root := setup.DefaultScreen(conn).Root

	win, err := xproto.NewWindowId(conn)
	if err != nil {
		return nil, nil, "", err
	}
	if err := xproto.CreateWindowChecked(
		conn, 0, win, root, 0, 0, 1, 1, 0,
		xproto.WindowClassInputOnly, 0 /* CopyFromParent */, 0, nil,
	).Check(); err != nil {
		return nil, nil, "", err
	}
	defer xproto.DestroyWindow(conn, win)

	pumpDone := make(chan struct{})
	defer close(pumpDone)
	evCh := startX11EventPump(conn, pumpDone)

	// Pipeline InternAtom requests for CLIPBOARD, TARGETS, CAC_CLIP_DATA, and INCR into one RTT.
	cClipboard := xproto.InternAtom(conn, false, uint16(len("CLIPBOARD")), "CLIPBOARD")
	cTargets := xproto.InternAtom(conn, false, uint16(len("TARGETS")), "TARGETS")
	cProp := xproto.InternAtom(conn, false, uint16(len("CAC_CLIP_DATA")), "CAC_CLIP_DATA")
	cIncr := xproto.InternAtom(conn, false, uint16(len("INCR")), "INCR")

	repClipboard, err := cClipboard.Reply()
	if err != nil {
		return nil, nil, "", err
	}
	repTargets, err := cTargets.Reply()
	if err != nil {
		return nil, nil, "", err
	}
	repProp, err := cProp.Reply()
	if err != nil {
		return nil, nil, "", err
	}
	var atomIncr xproto.Atom
	if repIncr, ierr := cIncr.Reply(); ierr == nil {
		atomIncr = repIncr.Atom
	}
	atomClipboard := repClipboard.Atom
	atomTargets := repTargets.Atom
	atomProp := repProp.Atom

	targetsRaw, _, err := requestX11Selection(conn, evCh, win, atomClipboard, atomTargets, atomProp, atomIncr, MaxRemoteOutputBytes)
	if err != nil || len(targetsRaw) < 4 {
		return nil, nil, "", ErrNoImage
	}

	// Pipeline GetAtomName cookies so N target atoms resolve in a single X11 round-trip,
	// retaining each atom ID so we never re-intern already-resolved target atoms.
	type atomCookiePair struct {
		id     xproto.Atom
		cookie xproto.GetAtomNameCookie
	}
	cookies := make([]atomCookiePair, 0, len(targetsRaw)/4)
	for i := 0; i+4 <= len(targetsRaw); i += 4 {
		atomID := xproto.Atom(uint32(targetsRaw[i]) | uint32(targetsRaw[i+1])<<8 | uint32(targetsRaw[i+2])<<16 | uint32(targetsRaw[i+3])<<24)
		if atomID == 0 {
			continue
		}
		cookies = append(cookies, atomCookiePair{id: atomID, cookie: xproto.GetAtomName(conn, atomID)})
	}
	availNames := make([]string, 0, len(cookies))
	availAtoms := make(map[string]xproto.Atom, len(cookies))
	for _, pair := range cookies {
		if rep, rerr := pair.cookie.Reply(); rerr == nil {
			availNames = append(availNames, rep.Name)
			if _, exists := availAtoms[rep.Name]; !exists {
				availAtoms[rep.Name] = pair.id
			}
		}
	}

	resolveTargetAtom := func(name string) (xproto.Atom, error) {
		if id, ok := availAtoms[name]; ok && id != 0 {
			return id, nil
		}
		return internAtom(conn, name)
	}

	if includeFiles {
		fileMIMEs := pickAvailableFileMIMEs(availNames)
		if len(fileMIMEs) > 0 {
			var lastFileErr error
			for _, fmime := range fileMIMEs {
				atomFileMime, aerr := resolveTargetAtom(fmime)
				if aerr != nil {
					lastFileErr = aerr
					continue
				}
				raw, _, rerr := requestX11Selection(conn, evCh, win, atomClipboard, atomFileMime, atomProp, atomIncr, MaxFileListClipboardBytes)
				if rerr != nil {
					if errors.Is(rerr, ErrImageTooLarge) {
						return nil, nil, "", fmt.Errorf("%w (%s)", ErrFileTooLarge, fmime)
					}
					lastFileErr = rerr
					continue
				}
				if paths := parseLinuxClipboardFilePaths(fmime, raw); len(paths) > 0 {
					return paths, nil, "", nil
				}
			}
			if lastFileErr != nil {
				return nil, nil, "", fmt.Errorf("failed reading X11 file list: %w", lastFileErr)
			}
		}
	}

	mime := pickPreferredMIME(availNames)
	if mime != "" {
		atomMime, err := resolveTargetAtom(mime)
		if err != nil {
			return nil, nil, "", err
		}
		raw, _, err := requestX11Selection(conn, evCh, win, atomClipboard, atomMime, atomProp, atomIncr, rawInputCapBytes(maxImageBytes))
		if err != nil {
			if errors.Is(err, ErrImageTooLarge) {
				return nil, nil, "", err
			}
			return nil, nil, "", ErrNoImage
		}
		if len(raw) == 0 {
			return nil, nil, "", ErrNoImage
		}
		norm, err := NormalizeToPNGWithLimit(raw, maxImageBytes)
		return nil, norm, "", err
	}

	if allowText {
		if textMIME := pickPreferredTextMIME(availNames); textMIME != "" {
			effTextMax := effectiveMaxTextBytes(maxTextBytes)
			atomText, aerr := resolveTargetAtom(textMIME)
			if aerr != nil {
				return nil, nil, "", ErrNoImage
			}
			raw, _, terr := requestX11Selection(conn, evCh, win, atomClipboard, atomText, atomProp, atomIncr, int64(effTextMax))
			if terr != nil {
				if errors.Is(terr, ErrImageTooLarge) {
					return nil, nil, "", fmt.Errorf("%w (> %d bytes)", ErrTextTooLarge, effTextMax)
				}
				return nil, nil, "", ErrNoImage
			}
			if len(raw) == 0 || !utf8.Valid(raw) {
				return nil, nil, "", ErrNoImage
			}
			return nil, nil, string(raw), nil
		}
	}
	return nil, nil, "", ErrNoImage
}

func readX11ClipboardPayloadPureGoWithOptions(opts ClipboardReadOptions) (ClipboardPayload, error) {
	paths, pngBytes, text, err := readX11ClipboardRawPureGo(opts.MaxImageBytes, true, opts.AllowText, opts.MaxTextBytes)
	if err != nil {
		return ClipboardPayload{}, err
	}
	if len(paths) > 0 {
		return preparePayloadFromPathsWithOptions(paths, opts)
	}
	if len(pngBytes) > 0 {
		return ClipboardPayload{Kind: ClipboardKindImage, PNGData: pngBytes}, nil
	}
	if text != "" {
		return ClipboardPayload{Kind: ClipboardKindText, Text: text}, nil
	}
	return ClipboardPayload{}, ErrNoImage
}

func readX11ClipboardImagePNGPureGo(maxBytes int) ([]byte, error) {
	_, pngBytes, _, err := readX11ClipboardRawPureGo(maxBytes, false, false, 0)
	return pngBytes, err
}

func internAtom(conn *xgb.Conn, name string) (xproto.Atom, error) {
	rep, err := xproto.InternAtom(conn, false, uint16(len(name)), name).Reply()
	if err != nil {
		return 0, err
	}
	return rep.Atom, nil
}

type x11EventMsg struct {
	ev  xgb.Event
	err xgb.Error
}

func startX11EventPump(conn *xgb.Conn, done <-chan struct{}) <-chan x11EventMsg {
	ch := make(chan x11EventMsg, 16)
	go func() {
		defer close(ch)
		for {
			ev, xerr := conn.WaitForEvent()
			if ev == nil && xerr == nil {
				return
			}
			select {
			case ch <- x11EventMsg{ev: ev, err: xerr}:
			case <-done:
				return
			}
		}
	}()
	return ch
}

func requestX11Selection(conn *xgb.Conn, evCh <-chan x11EventMsg, win xproto.Window, selection, target, prop, atomIncr xproto.Atom, maxRawBytes int64) ([]byte, xproto.Atom, error) {
	xproto.DeleteProperty(conn, win, prop)
	if err := xproto.ConvertSelectionChecked(conn, win, selection, target, prop, xproto.TimeCurrentTime).Check(); err != nil {
		return nil, 0, err
	}

	timer := time.NewTimer(2 * time.Second)
	defer timer.Stop()
	for {
		select {
		case <-timer.C:
			return nil, 0, errors.New("X11 selection timeout")
		case msg, ok := <-evCh:
			if !ok {
				return nil, 0, errors.New("X11 connection closed while waiting for selection")
			}
			if msg.err != nil {
				return nil, 0, msg.err
			}
			sn, ok := msg.ev.(xproto.SelectionNotifyEvent)
			if !ok {
				continue
			}
			if sn.Property == xproto.AtomNone {
				return nil, 0, ErrNoImage
			}
			val, propType, rerr := readX11PropertyBounded(conn, win, prop, atomIncr, maxRawBytes, true)
			if rerr != nil {
				return nil, 0, rerr
			}
			if atomIncr != 0 && propType == atomIncr {
				return readX11IncrProperty(conn, evCh, win, prop, maxRawBytes)
			}
			return val, propType, nil
		}
	}
}

// x11PropertyChunkUnits requests 4 MiB (1<<20 32-bit units) per GetProperty round-trip
// and loops over BytesAfter so large properties up to MaxHardRawInputBytes (128 MiB)
// are never silently truncated.
const x11PropertyChunkUnits uint32 = 1 << 20

type x11PropertyChunk struct {
	Type       xproto.Atom
	Value      []byte
	BytesAfter uint32
}

func readX11PropertyLoop(
	getChunk func(offsetUnits, lengthUnits uint32) (x11PropertyChunk, error),
	deleteProp func(),
	stopType xproto.Atom,
	maxRawBytes int64,
	deleteAfter bool,
) ([]byte, xproto.Atom, error) {
	var (
		buf         bytes.Buffer
		propType    xproto.Atom
		offsetUnits uint32
	)
	for {
		rep, err := getChunk(offsetUnits, x11PropertyChunkUnits)
		if err != nil {
			return nil, 0, err
		}
		if offsetUnits == 0 {
			propType = rep.Type
			if stopType != 0 && propType == stopType {
				return nil, propType, nil
			}
		}
		totalExpected := int64(buf.Len()) + int64(len(rep.Value)) + int64(rep.BytesAfter)
		if maxRawBytes >= 0 && totalExpected > maxRawBytes {
			if deleteAfter && deleteProp != nil {
				deleteProp()
			}
			return nil, 0, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, maxRawBytes)
		}
		if len(rep.Value) > 0 {
			buf.Write(rep.Value)
		}
		if rep.BytesAfter == 0 {
			if deleteAfter && deleteProp != nil {
				deleteProp()
			}
			return buf.Bytes(), propType, nil
		}
		if len(rep.Value) == 0 {
			if deleteAfter && deleteProp != nil {
				deleteProp()
			}
			return nil, 0, fmt.Errorf("X11 property read stalled with %d bytes remaining", rep.BytesAfter)
		}
		if len(rep.Value)%4 != 0 {
			if deleteAfter && deleteProp != nil {
				deleteProp()
			}
			return nil, 0, fmt.Errorf("X11 property chunk length %d is not 4-byte aligned with %d bytes remaining", len(rep.Value), rep.BytesAfter)
		}
		stepUnits := uint32(len(rep.Value) / 4)
		if stepUnits > ^uint32(0)-offsetUnits {
			if deleteAfter && deleteProp != nil {
				deleteProp()
			}
			return nil, 0, errors.New("X11 property offset overflow")
		}
		offsetUnits += stepUnits
	}
}

func readX11PropertyBounded(conn *xgb.Conn, win xproto.Window, prop xproto.Atom, stopType xproto.Atom, maxRawBytes int64, deleteAfter bool) ([]byte, xproto.Atom, error) {
	return readX11PropertyLoop(
		func(offsetUnits, lengthUnits uint32) (x11PropertyChunk, error) {
			rep, err := xproto.GetProperty(conn, false, win, prop, xproto.GetPropertyTypeAny, offsetUnits, lengthUnits).Reply()
			if err != nil {
				return x11PropertyChunk{}, err
			}
			return x11PropertyChunk{
				Type:       rep.Type,
				Value:      rep.Value,
				BytesAfter: rep.BytesAfter,
			}, nil
		},
		func() {
			xproto.DeleteProperty(conn, win, prop)
		},
		stopType,
		maxRawBytes,
		deleteAfter,
	)
}

func readX11IncrProperty(conn *xgb.Conn, evCh <-chan x11EventMsg, win xproto.Window, prop xproto.Atom, maxRawBytes int64) ([]byte, xproto.Atom, error) {
	if err := xproto.ChangeWindowAttributesChecked(conn, win, xproto.CwEventMask, []uint32{xproto.EventMaskPropertyChange}).Check(); err != nil {
		return nil, 0, err
	}
	xproto.DeleteProperty(conn, win, prop)

	if maxRawBytes <= 0 || maxRawBytes > MaxHardRawInputBytes {
		maxRawBytes = rawInputCapBytes(MaxImageBytes)
	}
	var buf bytes.Buffer
	var propType xproto.Atom
	timer := time.NewTimer(5 * time.Second)
	defer timer.Stop()
	for {
		select {
		case <-timer.C:
			return nil, 0, errors.New("X11 INCR clipboard timeout")
		case msg, ok := <-evCh:
			if !ok {
				return nil, 0, errors.New("X11 connection closed during INCR transfer")
			}
			if msg.err != nil {
				return nil, 0, msg.err
			}
			pe, ok := msg.ev.(xproto.PropertyNotifyEvent)
			if !ok || pe.Atom != prop || pe.State != xproto.PropertyNewValue {
				continue
			}
			remaining := maxRawBytes - int64(buf.Len())
			if remaining < 0 {
				remaining = 0
			}
			chunk, chunkType, err := readX11PropertyBounded(conn, win, prop, 0, remaining, true)
			if err != nil {
				return nil, 0, err
			}
			if len(chunk) == 0 {
				return buf.Bytes(), propType, nil
			}
			propType = chunkType
			if int64(buf.Len())+int64(len(chunk)) > maxRawBytes {
				return nil, 0, fmt.Errorf("%w (> %d bytes)", ErrImageTooLarge, maxRawBytes)
			}
			buf.Write(chunk)
		}
	}
}
