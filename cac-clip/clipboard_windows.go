//go:build windows

package main

import (
	"errors"
	"fmt"
	"math"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"
)

const (
	cfDIB             = 8
	cfUnicodeText     = 13
	cfHDrop           = 15
	cpACP             = 0
	mbErrInvalidChars = 0x00000008
	dragQueryCountIdx = ^uint32(0)
	maxHDropFiles     = 4096
)

var (
	user32                       = syscall.NewLazyDLL("user32.dll")
	kernel32                     = syscall.NewLazyDLL("kernel32.dll")
	shell32                      = syscall.NewLazyDLL("shell32.dll")
	procOpenClipboard            = user32.NewProc("OpenClipboard")
	procCloseClipboard           = user32.NewProc("CloseClipboard")
	procGetClipboardData         = user32.NewProc("GetClipboardData")
	procGetClipboardSeqNumber    = user32.NewProc("GetClipboardSequenceNumber")
	procIsClipboardFormatAvail   = user32.NewProc("IsClipboardFormatAvailable")
	procRegisterClipboardFormatW = user32.NewProc("RegisterClipboardFormatW")
	procGlobalLock               = kernel32.NewProc("GlobalLock")
	procGlobalUnlock             = kernel32.NewProc("GlobalUnlock")
	procGlobalSize               = kernel32.NewProc("GlobalSize")
	procRtlMoveMemory            = kernel32.NewProc("RtlMoveMemory")
	procMultiByteToWideChar      = kernel32.NewProc("MultiByteToWideChar")
	procDragQueryFileW           = shell32.NewProc("DragQueryFileW")
)

func decodeWindowsANSI(raw []byte) (string, error) {
	if len(raw) == 0 {
		return "", nil
	}
	if len(raw) > math.MaxInt32 {
		return "", errors.New("ANSI path exceeds int32 length")
	}
	flags := uintptr(mbErrInvalidChars)
	n, _, err := procMultiByteToWideChar.Call(
		uintptr(cpACP),
		flags,
		uintptr(unsafe.Pointer(&raw[0])),
		uintptr(len(raw)),
		0,
		0,
	)
	const errInvalidFlags = syscall.Errno(1004) // ERROR_INVALID_FLAGS
	if n == 0 && errors.Is(err, errInvalidFlags) {
		flags = 0
		n, _, err = procMultiByteToWideChar.Call(
			uintptr(cpACP),
			flags,
			uintptr(unsafe.Pointer(&raw[0])),
			uintptr(len(raw)),
			0,
			0,
		)
	}
	if n == 0 {
		return "", fmt.Errorf("MultiByteToWideChar(CP_ACP) failed: %w", err)
	}
	buf := make([]uint16, int(n))
	written, _, err := procMultiByteToWideChar.Call(
		uintptr(cpACP),
		flags,
		uintptr(unsafe.Pointer(&raw[0])),
		uintptr(len(raw)),
		uintptr(unsafe.Pointer(&buf[0])),
		n,
	)
	if written == 0 {
		return "", fmt.Errorf("MultiByteToWideChar(CP_ACP) decode failed: %w", err)
	}
	return string(utf16.Decode(buf[:int(written)])), nil
}

func readWindowsHDropPathsUnicode() ([]string, error) {
	avail, _, _ := procIsClipboardFormatAvail.Call(uintptr(cfHDrop))
	if avail == 0 {
		return nil, ErrNoImage
	}
	handle, _, err := procGetClipboardData.Call(uintptr(cfHDrop))
	if handle == 0 {
		return nil, fmt.Errorf("GetClipboardData(CF_HDROP): %w", err)
	}
	size, _, _ := procGlobalSize.Call(handle)
	if size == 0 {
		return nil, ErrNoImage
	}
	if size < 20 {
		return nil, errors.New("truncated CF_HDROP header")
	}
	if uint64(size) > uint64(MaxFileListClipboardBytes) {
		return nil, fmt.Errorf("%w (CF_HDROP list: %d bytes)", ErrFileTooLarge, uint64(size))
	}
	countRaw, _, _ := procDragQueryFileW.Call(handle, uintptr(dragQueryCountIdx), 0, 0)
	count := uint32(countRaw)
	if count == 0 {
		return nil, nil
	}
	if count > maxHDropFiles {
		return nil, fmt.Errorf("%w (CF_HDROP file count %d exceeds limit %d)", ErrFileTooLarge, count, maxHDropFiles)
	}
	var (
		out        []string
		seen       = make(map[string]struct{}, count)
		totalBytes int
	)
	for i := uint32(0); i < count; i++ {
		cchRaw, _, _ := procDragQueryFileW.Call(handle, uintptr(i), 0, 0)
		cch := uint32(cchRaw)
		if cch == 0 {
			continue
		}
		if uint64(cch) > 32768 {
			return nil, fmt.Errorf("%w (CF_HDROP path length %d)", ErrFileTooLarge, cch)
		}
		buf := make([]uint16, int(cch)+1)
		writtenRaw, _, _ := procDragQueryFileW.Call(handle, uintptr(i), uintptr(unsafe.Pointer(&buf[0])), uintptr(len(buf)))
		written := uint32(writtenRaw)
		if written == 0 || int(written) > len(buf) {
			continue
		}
		p := syscall.UTF16ToString(buf[:int(written)])
		if p == "" || strings.ContainsRune(p, 0) {
			continue
		}
		totalBytes += len(p) + 1
		if totalBytes > MaxFileListClipboardBytes {
			return nil, fmt.Errorf("%w (CF_HDROP paths exceed %d bytes)", ErrFileTooLarge, MaxFileListClipboardBytes)
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	return out, nil
}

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

var (
	winPNGFormatOnce sync.Once
	winPNGFormatIDs  []uint32
)

func getWindowsPNGFormatIDs() []uint32 {
	winPNGFormatOnce.Do(func() {
		for _, fmtName := range []string{"PNG", "image/png"} {
			if id := registerClipboardFormat(fmtName); id != 0 {
				winPNGFormatIDs = append(winPNGFormatIDs, id)
			}
		}
	})
	return winPNGFormatIDs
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

func getWindowsClipboardSeqNumber() uint32 {
	r, _, _ := procGetClipboardSeqNumber.Call()
	return uint32(r)
}

// readWindowsClipboardSnapshot copies raw clipboard payloads while holding the
// Win32 clipboard lock on a single pinned OS thread, releasing CloseClipboard
// immediately before any CPU-intensive PNG/DIB decoding runs.
func readWindowsClipboardSnapshot(rawLimit int, includeFiles bool, allowText bool, maxTextBytes int) (hdropPaths []string, hdropRaw []byte, rawPNG []byte, rawDIB []byte, rawUTF16 []byte, seqBefore uint32, err error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()

	seqBefore = getWindowsClipboardSeqNumber()
	if err := openClipboardWithRetry(); err != nil {
		return nil, nil, nil, nil, nil, seqBefore, err
	}
	defer procCloseClipboard.Call()
	seqOpen := getWindowsClipboardSeqNumber()
	if seqBefore != 0 && seqOpen != 0 && seqOpen != seqBefore {
		return nil, nil, nil, nil, nil, seqOpen, ErrClipboardChanged
	}
	seqBefore = seqOpen

	if includeFiles {
		// Prefer Shell32 DragQueryFileW which natively converts both Unicode and ANSI CF_HDROP
		// payloads using Windows' active system code page.
		avail, _, _ := procIsClipboardFormatAvail.Call(uintptr(cfHDrop))
		if avail != 0 {
			if paths, perr := readWindowsHDropPathsUnicode(); perr == nil && len(paths) > 0 {
				return paths, nil, nil, nil, nil, seqBefore, nil
			} else if errors.Is(perr, ErrFileTooLarge) {
				return nil, nil, nil, nil, nil, seqBefore, perr
			}

			hdrop, herr := readClipboardFormatBytes(cfHDrop, MaxFileListClipboardBytes)
			if herr == nil && len(hdrop) > 0 {
				return nil, hdrop, nil, nil, nil, seqBefore, nil
			}
			if errors.Is(herr, ErrImageTooLarge) {
				return nil, nil, nil, nil, nil, seqBefore, fmt.Errorf("%w (CF_HDROP list)", ErrFileTooLarge)
			}
			// CF_HDROP was advertised but failed to read: never fall back to text.
			return nil, nil, nil, nil, nil, seqBefore, fmt.Errorf("failed reading CF_HDROP file list: %w", herr)
		}
	}

	for _, fmtID := range getWindowsPNGFormatIDs() {
		raw, rerr := readClipboardFormatBytes(fmtID, rawLimit)
		if rerr == nil {
			return nil, nil, raw, nil, nil, seqBefore, nil
		}
		if errors.Is(rerr, ErrImageTooLarge) {
			return nil, nil, nil, nil, nil, seqBefore, rerr
		}
	}

	dib, derr := readClipboardFormatBytes(cfDIB, rawLimit)
	if derr == nil {
		return nil, nil, nil, dib, nil, seqBefore, nil
	}
	if errors.Is(derr, ErrImageTooLarge) {
		return nil, nil, nil, nil, nil, seqBefore, derr
	}

	if allowText {
		effTextMax := effectiveMaxTextBytes(maxTextBytes)
		// UTF-16LE can require up to 2 bytes per ASCII char (<= 4 bytes per code point + NUL).
		maxRawUTF16 := effTextMax*2 + 4
		if maxRawUTF16 > MaxHardRawInputBytes {
			maxRawUTF16 = MaxHardRawInputBytes
		}
		txtRaw, terr := readClipboardFormatBytes(cfUnicodeText, maxRawUTF16)
		if terr == nil {
			return nil, nil, nil, nil, txtRaw, seqBefore, nil
		}
		if errors.Is(terr, ErrImageTooLarge) {
			return nil, nil, nil, nil, nil, seqBefore, fmt.Errorf("%w (> %d bytes)", ErrTextTooLarge, effTextMax)
		}
	}
	return nil, nil, nil, nil, nil, seqBefore, ErrNoImage
}

func decodeWindowsClipboardImage(rawPNG, rawDIB []byte, effMax int) ([]byte, error) {
	if rawPNG != nil {
		return NormalizeToPNGWithLimit(rawPNG, effMax)
	}
	if rawDIB != nil {
		return DecodeDIBToPNGWithLimit(rawDIB, effMax)
	}
	return nil, ErrNoImage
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
	effMax := effectiveMaxPNGBytes(opts.MaxImageBytes)
	rawLimit := int(rawInputCapBytes(effMax))

	hdropPaths, hdrop, rawPNG, rawDIB, rawUTF16, seqBefore, err := readWindowsClipboardSnapshot(rawLimit, true, opts.AllowText, opts.MaxTextBytes)
	if err != nil {
		return ClipboardPayload{}, err
	}
	checkSeq := func() error {
		if seqBefore != 0 {
			if cur := getWindowsClipboardSeqNumber(); cur != 0 && cur != seqBefore {
				return ErrClipboardChanged
			}
		}
		return nil
	}

	if len(hdropPaths) > 0 {
		payload, perr := preparePayloadFromPathsWithOptions(hdropPaths, opts)
		if perr != nil {
			return payload, perr
		}
		if cerr := checkSeq(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return payload, nil
	}
	if len(hdrop) > 0 {
		paths, perr := parseWindowsHDrop(hdrop)
		if perr != nil {
			return ClipboardPayload{}, perr
		}
		if len(paths) > 0 {
			payload, ferr := preparePayloadFromPathsWithOptions(paths, opts)
			if ferr != nil {
				return payload, ferr
			}
			if cerr := checkSeq(); cerr != nil {
				return ClipboardPayload{}, cerr
			}
			return payload, nil
		}
		return ClipboardPayload{}, ErrNoImage
	}
	if rawPNG != nil || rawDIB != nil {
		pngBytes, nerr := decodeWindowsClipboardImage(rawPNG, rawDIB, effMax)
		if nerr != nil {
			return ClipboardPayload{}, nerr
		}
		if cerr := checkSeq(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return ClipboardPayload{
			Kind:    ClipboardKindImage,
			PNGData: pngBytes,
		}, nil
	}
	if rawUTF16 != nil && opts.AllowText {
		text, terr := decodeUTF16LEText(rawUTF16, opts.MaxTextBytes)
		if terr != nil {
			return ClipboardPayload{}, terr
		}
		if cerr := checkSeq(); cerr != nil {
			return ClipboardPayload{}, cerr
		}
		return ClipboardPayload{
			Kind: ClipboardKindText,
			Text: text,
		}, nil
	}
	return ClipboardPayload{}, ErrNoImage
}

func ReadClipboardImagePNG(maxBytes int) ([]byte, error) {
	effMax := effectiveMaxPNGBytes(maxBytes)
	rawLimit := int(rawInputCapBytes(effMax))

	_, _, rawPNG, rawDIB, _, _, err := readWindowsClipboardSnapshot(rawLimit, false, false, 0)
	if err != nil {
		return nil, err
	}
	return decodeWindowsClipboardImage(rawPNG, rawDIB, effMax)
}
