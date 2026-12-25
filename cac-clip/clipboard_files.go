package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"unicode/utf16"
	"unicode/utf8"
)

const (
	// DefaultRemoteFileDir is the default directory on the remote target where
	// synced clipboard files are stored content-addressed by SHA-256 prefix.
	DefaultRemoteFileDir = "/tmp/cac-clip/files"
	// DefaultMaxFileBytes is the default per-file upload limit (50 MiB).
	DefaultMaxFileBytes = 50 * 1024 * 1024
	// DefaultMaxFileBytesSpec is the human-readable default for --max-file-bytes.
	DefaultMaxFileBytesSpec = "50MB"
	// MaxHardFileBytes is the non-disableable per-file ceiling (128 MiB).
	MaxHardFileBytes = MaxHardRawInputBytes
	// MaxTotalFileSyncBytes caps total bytes across a multi-file clipboard batch (256 MiB).
	MaxTotalFileSyncBytes = 256 * 1024 * 1024
	// MaxFilesPerSync caps the number of files synced in a single clipboard operation.
	MaxFilesPerSync = 64
	// MaxFileListClipboardBytes caps raw OS clipboard file-list metadata (URI list / CF_HDROP / pasteboard URLs).
	MaxFileListClipboardBytes = 1024 * 1024
	// MaxRemoteFilenameBytes caps sanitized remote basenames safely below Linux NAME_MAX (255).
	MaxRemoteFilenameBytes = 200
)

var (
	ErrFileTooLarge       = errors.New("file exceeds maximum allowed size")
	ErrTooManyFiles       = errors.New("too many files selected for clipboard sync")
	ErrOnlyDirectories    = errors.New("clipboard contains only directories (directories are not supported)")
	ErrNetworkPathBlocked = errors.New("network or device path is blocked (use --allow-network-files to opt in)")
	ErrClipboardChanged   = errors.New("local clipboard changed while reading; canceled")
	ErrTextTooLarge       = errors.New("clipboard text exceeds maximum allowed size")
)

var allowNetworkFilesGlobal atomic.Bool

func setAllowNetworkFilePaths(allow bool) {
	allowNetworkFilesGlobal.Store(allow)
}

func allowNetworkFilePaths() bool {
	return allowNetworkFilesGlobal.Load()
}

func isWindowsReservedDeviceName(segment string) bool {
	name := strings.TrimRight(strings.TrimSpace(segment), ". ")
	if name == "" {
		return false
	}
	if dot := strings.IndexByte(name, '.'); dot >= 0 {
		name = name[:dot]
	}
	switch strings.ToUpper(name) {
	case "CON", "PRN", "AUX", "NUL",
		"COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
		"LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9":
		return true
	default:
		return false
	}
}

// validateWindowsLocalFilePath rejects Windows device/namespace paths unconditionally and
// rejects UNC network paths unless allowNetworkPaths is true, BEFORE any os.Stat/os.Open I/O.
func validateWindowsLocalFilePath(raw string, allowNetworkPaths bool) error {
	p := strings.TrimSpace(raw)
	if p == "" {
		return nil
	}
	norm := strings.ReplaceAll(p, "/", `\`)
	low := strings.ToLower(norm)

	// Unconditionally reject NT/Win32 device namespaces (never safe to stat/open).
	if strings.HasPrefix(low, `\\.\`) || strings.HasPrefix(low, `\??\`) {
		return fmt.Errorf("%w (device path %q)", ErrNetworkPathBlocked, raw)
	}
	if strings.HasPrefix(low, `\\?\`) {
		if strings.HasPrefix(low, `\\?\unc\`) {
			if !allowNetworkPaths {
				return fmt.Errorf("%w (UNC path %q)", ErrNetworkPathBlocked, raw)
			}
		} else {
			return fmt.Errorf("%w (extended/device path %q)", ErrNetworkPathBlocked, raw)
		}
	} else if strings.HasPrefix(norm, `\\`) {
		// Standard UNC network share path (\\server\share\... or //server/share/...).
		if !allowNetworkPaths {
			return fmt.Errorf("%w (UNC path %q)", ErrNetworkPathBlocked, raw)
		}
	}

	for _, seg := range strings.Split(norm, `\`) {
		if seg == "" || strings.HasSuffix(seg, ":") {
			continue
		}
		if isWindowsReservedDeviceName(seg) {
			return fmt.Errorf("%w (reserved device name %q in %q)", ErrNetworkPathBlocked, seg, raw)
		}
	}
	return nil
}

func validateLocalFilePathForOS(raw string, allowNetworkPaths bool) error {
	if runtime.GOOS == "windows" {
		return validateWindowsLocalFilePath(raw, allowNetworkPaths)
	}
	return nil
}

// ClipboardKind identifies the resolved kind of local clipboard content.
type ClipboardKind int

const (
	ClipboardKindNone ClipboardKind = iota
	ClipboardKindImage
	ClipboardKindFiles
	ClipboardKindText
)

// ClipboardReadOptions controls how local clipboard content is classified and bounded
// according to the resolved destination target policy.
type ClipboardReadOptions struct {
	MaxImageBytes     int
	MaxFileBytes      int64
	MaxTextBytes      int
	SingleImageAsFile bool
	AllowText         bool
	AllowNetworkPaths bool
}

// PreparedFile describes a verified local regular file ready for dedup check or upload.
type PreparedFile struct {
	LocalPath       string
	Name            string
	Size            int64
	SHA256          string
	ModTimeUnixNano int64
}

// ClipboardPayload holds a normalized PNG image, one or more prepared regular files, or plain UTF-8 text.
type ClipboardPayload struct {
	Kind        ClipboardKind
	PNGData     []byte
	Files       []PreparedFile
	Text        string
	SkippedDirs []string
}

func isSkippableClipboardError(err error) bool {
	return errors.Is(err, ErrNoImage) || errors.Is(err, ErrOnlyDirectories) || errors.Is(err, ErrClipboardChanged)
}

// decodeUTF16LEText decodes a Win32 CF_UNICODETEXT UTF-16LE byte slice into UTF-8,
// terminating at the first NUL code unit while preserving newlines, whitespace, CJK, and Emoji.
func decodeUTF16LEText(raw []byte, maxUTF8Bytes int) (string, error) {
	if len(raw) < 2 {
		return "", ErrNoImage
	}
	effMax := effectiveMaxTextBytes(maxUTF8Bytes)
	units := make([]uint16, 0, len(raw)/2)
	for off := 0; off+2 <= len(raw); off += 2 {
		u := binary.LittleEndian.Uint16(raw[off : off+2])
		if u == 0 {
			break
		}
		units = append(units, u)
	}
	if len(units) == 0 {
		return "", ErrNoImage
	}
	decoded := string(utf16.Decode(units))
	if decoded == "" {
		return "", ErrNoImage
	}
	if len(decoded) > effMax {
		return "", fmt.Errorf("%w (%d > %d bytes)", ErrTextTooLarge, len(decoded), effMax)
	}
	return decoded, nil
}

func effectiveMaxFileBytes(maxFileBytes int64) int64 {
	if maxFileBytes <= 0 || maxFileBytes > MaxHardFileBytes {
		return DefaultMaxFileBytes
	}
	return maxFileBytes
}

func parseMaxFileBytesSpec(spec string) (int64, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return DefaultMaxFileBytes, nil
	}
	n, err := ParseByteSize(s)
	if err != nil {
		return 0, err
	}
	if n <= 0 {
		return 0, fmt.Errorf("max-file-bytes must be > 0 (got %q)", spec)
	}
	return int64(n), nil
}

// validateRemoteDir validates a remote Unix directory path for synced files.
func validateRemoteDir(raw string) (string, error) {
	d := strings.TrimSpace(raw)
	if d == "" {
		return DefaultRemoteFileDir, nil
	}
	if len(d) > 512 {
		return "", fmt.Errorf("remote directory path too long (%d bytes)", len(d))
	}
	if !strings.HasPrefix(d, "/") {
		return "", fmt.Errorf("remote directory must be an absolute Unix path starting with '/': %q", raw)
	}
	for i := 0; i < len(d); i++ {
		if d[i] < 0x20 || d[i] == 0x7f {
			return "", fmt.Errorf("remote directory contains invalid control character: %q", raw)
		}
	}
	for _, seg := range strings.Split(d, "/") {
		if seg == ".." {
			return "", fmt.Errorf("remote directory must not contain '..': %q", raw)
		}
	}
	clean := path.Clean(d)
	if clean == "/" || !strings.HasPrefix(clean, "/") {
		return "", fmt.Errorf("refusing root or invalid remote directory %q", raw)
	}
	return clean, nil
}

// sanitizeRemoteFilename turns any OS file path into a safe single Linux filename component.
func sanitizeRemoteFilename(localPath string) string {
	base := localPath
	if idx := strings.LastIndexAny(base, `/\`); idx >= 0 {
		base = base[idx+1:]
	}

	var b strings.Builder
	b.Grow(len(base))
	for _, r := range base {
		switch {
		case r < 0x20 || r == 0x7f:
			b.WriteByte('_')
		case r == '/' || r == '\\':
			b.WriteByte('_')
		default:
			b.WriteRune(r)
		}
	}
	name := strings.TrimSpace(b.String())
	if name == "" || name == "." || name == ".." {
		return "file"
	}
	if len(name) <= MaxRemoteFilenameBytes {
		return name
	}

	// Preserve extension (up to 32 bytes) when truncating overlong names on a UTF-8 rune boundary.
	ext := path.Ext(name)
	if len(ext) > 32 || len(ext) >= len(name) {
		ext = ""
	}
	stem := name[:len(name)-len(ext)]
	maxStemBytes := MaxRemoteFilenameBytes - len(ext)
	if maxStemBytes < 1 {
		maxStemBytes = MaxRemoteFilenameBytes
		ext = ""
	}
	cut := 0
	for i := range stem {
		if i > maxStemBytes {
			break
		}
		cut = i
	}
	if cut == 0 {
		// Find the longest valid UTF-8 prefix <= maxStemBytes.
		n := maxStemBytes
		for n > 0 && !utf8.ValidString(stem[:n]) {
			n--
		}
		cut = n
	} else {
		// Check whether the rune starting at cut also fits.
		_, sz := utf8.DecodeRuneInString(stem[cut:])
		if cut+sz <= maxStemBytes {
			cut += sz
		}
	}
	truncated := strings.TrimSpace(stem[:cut]) + ext
	if truncated == "" || truncated == "." || truncated == ".." {
		return "file"
	}
	return truncated
}

func remoteFilePathFor(remoteDir, sha256HexStr, safeName string) string {
	prefix := strings.ToLower(strings.TrimSpace(sha256HexStr))
	if len(prefix) > 16 {
		prefix = prefix[:16]
	}
	return path.Join(remoteDir, prefix, safeName)
}

// encodeFileURI formats an absolute Unix path as an RFC 8089 file:/// URI.
func encodeFileURI(absUnixPath string) string {
	u := &url.URL{Path: absUnixPath}
	escaped := u.EscapedPath()
	if !strings.HasPrefix(escaped, "/") {
		escaped = "/" + escaped
	}
	return "file://" + escaped
}

// buildURIList formats ordered remote Unix file paths as an RFC 2483 text/uri-list payload.
func buildURIList(remotePaths []string) []byte {
	var buf bytes.Buffer
	for _, p := range remotePaths {
		buf.WriteString(encodeFileURI(p))
		buf.WriteString("\r\n")
	}
	return buf.Bytes()
}

func hasSupportedImageExt(localPath string) bool {
	ext := strings.ToLower(filepath.Ext(localPath))
	switch ext {
	case ".png", ".jpg", ".jpeg", ".webp", ".bmp", ".tif", ".tiff", ".gif":
		return true
	default:
		return false
	}
}

func decodeFileURI(rawURI string) (string, bool) {
	s := strings.TrimSpace(rawURI)
	if s == "" || strings.HasPrefix(s, "#") {
		return "", false
	}
	u, err := url.Parse(s)
	if err != nil || !strings.EqualFold(u.Scheme, "file") {
		return "", false
	}
	if u.Host != "" && !strings.EqualFold(u.Host, "localhost") {
		return "", false
	}
	p, err := url.PathUnescape(u.EscapedPath())
	if err != nil || p == "" || strings.ContainsRune(p, 0) {
		return "", false
	}
	// On Windows, file:///C:/foo has a leading slash before drive letter.
	if runtime.GOOS == "windows" && len(p) >= 3 && p[0] == '/' && p[2] == ':' {
		p = filepath.FromSlash(p[1:])
	}
	return p, true
}

func parseURIListFilePaths(raw []byte) []string {
	var (
		out  []string
		seen = make(map[string]struct{})
	)
	for _, lineBytes := range bytes.Split(raw, []byte{'\n'}) {
		line := strings.TrimRight(string(lineBytes), "\r")
		if p, ok := decodeFileURI(line); ok {
			if _, dup := seen[p]; !dup {
				seen[p] = struct{}{}
				out = append(out, p)
			}
		}
	}
	return out
}

func parseGnomeCopiedFiles(raw []byte) []string {
	lines := bytes.Split(raw, []byte{'\n'})
	if len(lines) < 2 {
		return nil
	}
	action := strings.ToLower(strings.TrimSpace(strings.TrimRight(string(lines[0]), "\r")))
	if action != "copy" && action != "cut" {
		return nil
	}
	return parseURIListFilePaths(bytes.Join(lines[1:], []byte{'\n'}))
}

func parseNullSeparatedPaths(raw []byte) []string {
	var (
		out  []string
		seen = make(map[string]struct{})
	)
	for _, part := range bytes.Split(raw, []byte{0}) {
		p := string(part)
		if p == "" {
			continue
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}
	return out
}

// parseWindowsHDrop decodes a Win32 CF_HDROP DROPFILES payload into local file paths.
func parseWindowsHDrop(raw []byte) ([]string, error) {
	return parseWindowsHDropWithANSIDecoder(raw, decodeWindowsANSI)
}

func isASCIIBytes(b []byte) bool {
	for _, c := range b {
		if c >= 0x80 {
			return false
		}
	}
	return true
}

func parseWindowsHDropWithANSIDecoder(raw []byte, decodeANSI func([]byte) (string, error)) ([]string, error) {
	const dropFilesHeaderSize = 20
	if len(raw) < dropFilesHeaderSize {
		return nil, errors.New("truncated CF_HDROP header")
	}
	pFiles := binary.LittleEndian.Uint32(raw[0:4])
	fWide := binary.LittleEndian.Uint32(raw[16:20])
	if pFiles < dropFilesHeaderSize || uint64(pFiles) > uint64(len(raw)) {
		return nil, fmt.Errorf("invalid CF_HDROP pFiles offset %d (len %d)", pFiles, len(raw))
	}
	data := raw[pFiles:]
	var (
		out  []string
		seen = make(map[string]struct{})
	)
	addPath := func(p string) {
		if p == "" || strings.ContainsRune(p, 0) {
			return
		}
		if _, dup := seen[p]; !dup {
			seen[p] = struct{}{}
			out = append(out, p)
		}
	}

	if fWide != 0 {
		var cur []uint16
		for off := 0; off+2 <= len(data); off += 2 {
			u := binary.LittleEndian.Uint16(data[off : off+2])
			if u == 0 {
				if len(cur) == 0 {
					break
				}
				addPath(string(utf16.Decode(cur)))
				cur = cur[:0]
				continue
			}
			cur = append(cur, u)
		}
		if len(cur) > 0 {
			addPath(string(utf16.Decode(cur)))
		}
		return out, nil
	}

	decodeSegment := func(seg []byte) (string, error) {
		if len(seg) == 0 {
			return "", nil
		}
		if isASCIIBytes(seg) {
			return string(seg), nil
		}
		if decodeANSI == nil {
			return "", errors.New("ANSI CF_HDROP contains non-ASCII bytes without a code page decoder")
		}
		return decodeANSI(seg)
	}

	start := 0
	for i := 0; i < len(data); i++ {
		if data[i] == 0 {
			if i == start {
				break
			}
			decoded, err := decodeSegment(data[start:i])
			if err != nil {
				return nil, fmt.Errorf("decode ANSI CF_HDROP path: %w", err)
			}
			addPath(decoded)
			start = i + 1
		}
	}
	if start < len(data) && data[start] != 0 {
		decoded, err := decodeSegment(data[start:])
		if err != nil {
			return nil, fmt.Errorf("decode ANSI CF_HDROP path: %w", err)
		}
		addPath(decoded)
	}
	return out, nil
}

// hashRegularFileBounded streams a regular file with a small fixed buffer to
// compute its exact size and SHA-256 without loading large files into RAM.
func hashRegularFileBounded(localPath string, maxFileBytes int64) (int64, string, error) {
	n, sha, _, err := hashRegularFileBoundedWithMeta(localPath, maxFileBytes)
	return n, sha, err
}

func hashRegularFileBoundedWithMeta(localPath string, maxFileBytes int64) (int64, string, int64, error) {
	limit := effectiveMaxFileBytes(maxFileBytes)
	f, info, err := openRegularFileNonBlock(localPath)
	if err != nil {
		return 0, "", 0, err
	}
	defer f.Close()

	if info.Size() > limit {
		return 0, "", 0, fmt.Errorf("%w (%s: %d > %d bytes)", ErrFileTooLarge, filepath.Base(localPath), info.Size(), limit)
	}

	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, limit+1))
	if err != nil {
		return 0, "", 0, err
	}
	if n > limit {
		return 0, "", 0, fmt.Errorf("%w (%s: > %d bytes)", ErrFileTooLarge, filepath.Base(localPath), limit)
	}
	return n, hex.EncodeToString(h.Sum(nil)), info.ModTime().UnixNano(), nil
}

// readRegularFileBounded reads a regular file into memory up to maxFileBytes
// and returns its bytes together with its freshly computed SHA-256.
func readRegularFileBounded(localPath string, maxFileBytes int64) ([]byte, string, error) {
	limit := effectiveMaxFileBytes(maxFileBytes)
	f, info, err := openRegularFileNonBlock(localPath)
	if err != nil {
		return nil, "", err
	}
	defer f.Close()

	if info.Size() > limit {
		return nil, "", fmt.Errorf("%w (%s: %d > %d bytes)", ErrFileTooLarge, filepath.Base(localPath), info.Size(), limit)
	}

	data, err := readAllBoundedWithHint(f, limit, info.Size())
	if err != nil {
		if errors.Is(err, ErrImageTooLarge) {
			return nil, "", fmt.Errorf("%w (%s: > %d bytes)", ErrFileTooLarge, filepath.Base(localPath), limit)
		}
		return nil, "", err
	}
	return data, sha256Hex(data), nil
}

// preparePayloadFromPaths classifies local file paths according to the Linux default policy:
//   - Directories are skipped and reported in SkippedDirs.
//   - If exactly one regular image file remains, it is normalized to PNG (image mode).
//   - Non-image files or multiple files are prepared for file upload & remote text/uri-list sync.
func preparePayloadFromPaths(paths []string, maxImageBytes int, maxFileBytes int64) (ClipboardPayload, error) {
	return preparePayloadFromPathsWithOptions(paths, ClipboardReadOptions{
		MaxImageBytes:     maxImageBytes,
		MaxFileBytes:      maxFileBytes,
		SingleImageAsFile: false,
		AllowNetworkPaths: allowNetworkFilePaths(),
	})
}

func preparePayloadFromPathsWithPolicy(paths []string, maxImageBytes int, maxFileBytes int64, allowNetworkPaths bool) (ClipboardPayload, error) {
	return preparePayloadFromPathsWithOptions(paths, ClipboardReadOptions{
		MaxImageBytes:     maxImageBytes,
		MaxFileBytes:      maxFileBytes,
		SingleImageAsFile: false,
		AllowNetworkPaths: allowNetworkPaths,
	})
}

func preparePayloadFromPathsWithOptions(paths []string, opts ClipboardReadOptions) (ClipboardPayload, error) {
	var (
		regPaths    []string
		skippedDirs []string
		seenLocal   = make(map[string]struct{})
	)
	for _, rawPath := range paths {
		p := strings.Trim(rawPath, "\r\n")
		if strings.TrimSpace(p) == "" {
			continue
		}
		if _, dup := seenLocal[p]; dup {
			continue
		}
		seenLocal[p] = struct{}{}

		if err := validateLocalFilePathForOS(p, opts.AllowNetworkPaths); err != nil {
			return ClipboardPayload{}, err
		}

		info, err := os.Stat(p)
		if err != nil {
			return ClipboardPayload{}, fmt.Errorf("cannot read copied file %q: %w", p, err)
		}
		if info.IsDir() {
			skippedDirs = append(skippedDirs, filepath.Base(p))
			continue
		}
		if !info.Mode().IsRegular() {
			return ClipboardPayload{}, fmt.Errorf("unsupported non-regular file %q", p)
		}
		regPaths = append(regPaths, p)
	}

	if len(regPaths) == 0 {
		if len(skippedDirs) > 0 {
			return ClipboardPayload{SkippedDirs: skippedDirs}, ErrOnlyDirectories
		}
		return ClipboardPayload{}, ErrNoImage
	}

	// Single image file -> normalize to PNG on Linux X11 targets, but keep as original file
	// on macOS targets (SingleImageAsFile=true) so Finder paste preserves original bytes & extension.
	if !opts.SingleImageAsFile && len(regPaths) == 1 && hasSupportedImageExt(regPaths[0]) {
		raw, rerr := readFileBounded(regPaths[0], rawInputCapBytes(opts.MaxImageBytes))
		if rerr != nil {
			return ClipboardPayload{}, rerr
		}
		pngBytes, perr := NormalizeToPNGWithLimit(raw, opts.MaxImageBytes)
		if perr == nil {
			return ClipboardPayload{
				Kind:        ClipboardKindImage,
				PNGData:     pngBytes,
				SkippedDirs: skippedDirs,
			}, nil
		}
		if !errors.Is(perr, ErrNoImage) {
			return ClipboardPayload{}, perr
		}
		// File had an image extension but did not decode as an image: fall back to file upload.
	}

	if len(regPaths) > MaxFilesPerSync {
		return ClipboardPayload{}, fmt.Errorf("%w (%d > %d)", ErrTooManyFiles, len(regPaths), MaxFilesPerSync)
	}

	effMaxFile := effectiveMaxFileBytes(opts.MaxFileBytes)
	var (
		prepared    []PreparedFile
		totalBytes  int64
		seenContent = make(map[string]struct{})
	)
	for _, p := range regPaths {
		sz, sha, modNano, err := hashRegularFileBoundedWithMeta(p, effMaxFile)
		if err != nil {
			return ClipboardPayload{}, err
		}
		safeName := sanitizeRemoteFilename(p)
		if !opts.SingleImageAsFile {
			key := sha[:16] + "/" + safeName
			if _, dup := seenContent[key]; dup {
				continue
			}
			seenContent[key] = struct{}{}
		}

		totalBytes += sz
		if totalBytes > MaxTotalFileSyncBytes {
			return ClipboardPayload{}, fmt.Errorf("%w (total batch %d > %d bytes)", ErrFileTooLarge, totalBytes, MaxTotalFileSyncBytes)
		}
		prepared = append(prepared, PreparedFile{
			LocalPath:       p,
			Name:            safeName,
			Size:            sz,
			SHA256:          sha,
			ModTimeUnixNano: modNano,
		})
	}

	return ClipboardPayload{
		Kind:        ClipboardKindFiles,
		Files:       prepared,
		SkippedDirs: skippedDirs,
	}, nil
}

func formatSkippedDirsHint(skippedDirs []string) string {
	if len(skippedDirs) == 0 {
		return ""
	}
	if len(skippedDirs) <= 3 {
		return fmt.Sprintf("skipped %d dir(s): %s", len(skippedDirs), strings.Join(skippedDirs, ", "))
	}
	return fmt.Sprintf("skipped %d dirs: %s, ...", len(skippedDirs), strings.Join(skippedDirs[:3], ", "))
}
