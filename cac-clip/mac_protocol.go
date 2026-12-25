package main

import (
	"bytes"
	"crypto/rand"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"path"
	"regexp"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	// MacProtocolMajorVersion is the wire protocol major version for remote macOS clipboard writes.
	MacProtocolMajorVersion = 1

	// MaxMacHeaderBytes bounds incoming request JSON headers (64 KiB).
	MaxMacHeaderBytes = 64 * 1024
	// MaxMacReceiptBytes bounds receiver JSON receipts (8 KiB).
	MaxMacReceiptBytes = 8 * 1024
	// MaxMacDiagStderrBytes bounds diagnostic stderr collected from remote receiver processes.
	MaxMacDiagStderrBytes = 4 * 1024

	// DefaultMaxTextBytes is the default plain-text payload limit for macOS targets (1 MiB).
	DefaultMaxTextBytes = 1024 * 1024
	// DefaultMaxTextBytesSpec is the human-readable default for --max-text-bytes.
	DefaultMaxTextBytesSpec = "1MB"
	// MaxHardTextBytes is the upper bound for --max-text-bytes (4 MiB).
	MaxHardTextBytes = 4 * 1024 * 1024

	// MacInboxRetention is the default retention window for received Finder files.
	MacInboxRetention = 24 * time.Hour
	// MacInboxQuotaBytes is the default total storage quota for the macOS inbox (1 GiB).
	MacInboxQuotaBytes = 1024 * 1024 * 1024
	// MacPreparedBatchTTL bounds short-lived prepare->commit reservations.
	MacPreparedBatchTTL = 5 * time.Minute
	// MacRecentRequestTTL bounds short-term request ID tracking for duplicate detection.
	MacRecentRequestTTL = 10 * time.Minute
	// MacInFlightStaleTTL bounds how long an abandoned .inflight marker protects a batch dir.
	MacInFlightStaleTTL = 15 * time.Minute

	// MacRemoteReceiveCmd is the fixed SSH command invoked on macOS receivers (zero user data interpolated).
	MacRemoteReceiveCmd = `"$HOME/.cac/bin/cac-clip" receive --stdio`
	// MacRemoteDetectOSCmd is the fixed SSH command invoked during --target-os=auto probing.
	MacRemoteDetectOSCmd = "uname -s"
)

// TargetOS selects which remote operating system protocol an SSH sender speaks.
type TargetOS string

const (
	TargetOSAuto  TargetOS = "auto"
	TargetOSLinux TargetOS = "linux"
	TargetOSMacOS TargetOS = "macos"
)

// ParseTargetOS validates a --target-os / CAC_CLIP_TARGET_OS value.
func ParseTargetOS(raw string) (TargetOS, error) {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "", "auto":
		return TargetOSAuto, nil
	case "linux":
		return TargetOSLinux, nil
	case "macos", "darwin":
		return TargetOSMacOS, nil
	default:
		return "", fmt.Errorf("invalid --target-os %q (expected auto, linux, or macos)", raw)
	}
}

// Machine-readable error codes returned in macOS receiver receipts and client errors.
const (
	MacErrOK                   = "OK"
	MacErrSessionUnavailable   = "SESSION_UNAVAILABLE"
	MacErrBusy                 = "BUSY"
	MacErrQuotaExceeded        = "QUOTA_EXCEEDED"
	MacErrResultUnknown        = "RESULT_UNKNOWN"
	MacErrVersionMismatch      = "VERSION_MISMATCH"
	MacErrInvalidFrame         = "INVALID_FRAME"
	MacErrLimitExceeded        = "LIMIT_EXCEEDED"
	MacErrClipboardWriteFailed = "CLIPBOARD_WRITE_FAILED"
	MacErrUnsupportedKind      = "UNSUPPORTED_KIND"
	MacErrIntegrityFailed      = "INTEGRITY_FAILED"
	MacErrInternal             = "INTERNAL_ERROR"
)

// MacProtocolError is a structured error surfaced by the macOS clipboard protocol.
type MacProtocolError struct {
	Code             string
	Message          string
	Hint             string
	ClipboardCleared bool
	Cause            error
}

func (e *MacProtocolError) Error() string {
	if e == nil {
		return ""
	}
	var b strings.Builder
	if e.Code != "" {
		b.WriteString(e.Code)
		if e.Message != "" {
			b.WriteString(": ")
		}
	}
	b.WriteString(e.Message)
	if e.ClipboardCleared {
		b.WriteString(" (remote clipboard may have been cleared)")
	}
	if e.Hint != "" {
		b.WriteString(" — ")
		b.WriteString(e.Hint)
	}
	if e.Cause != nil && (e.Message == "" || !strings.Contains(e.Message, e.Cause.Error())) {
		b.WriteString(": ")
		b.WriteString(e.Cause.Error())
	}
	return b.String()
}

func (e *MacProtocolError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.Cause
}

// IsMacErrorCode reports whether err wraps a MacProtocolError with the given machine code.
func IsMacErrorCode(err error, code string) bool {
	var me *MacProtocolError
	return errors.As(err, &me) && me.Code == code
}

// MacLimits advertises receiver-enforced limits during the hello handshake.
type MacLimits struct {
	MaxTextBytes      int   `json:"max_text_bytes"`
	MaxImageBytes     int   `json:"max_image_bytes"`
	MaxFileBytes      int64 `json:"max_file_bytes"`
	MaxHardFileBytes  int64 `json:"max_hard_file_bytes"`
	MaxTotalFileBytes int64 `json:"max_total_file_bytes"`
	MaxFiles          int   `json:"max_files"`
}

// DefaultMacLimits returns the baseline limits documented in REMOTE_MACOS_CLIPBOARD.md.
func DefaultMacLimits() MacLimits {
	return MacLimits{
		MaxTextBytes:      DefaultMaxTextBytes,
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		MaxHardFileBytes:  MaxHardFileBytes,
		MaxTotalFileBytes: MaxTotalFileSyncBytes,
		MaxFiles:          MaxFilesPerSync,
	}
}

// EffectiveMacLimits returns the element-wise minimum of client and receiver limits.
func EffectiveMacLimits(client, remote MacLimits) MacLimits {
	out := client
	if out.MaxTextBytes <= 0 || (remote.MaxTextBytes > 0 && remote.MaxTextBytes < out.MaxTextBytes) {
		out.MaxTextBytes = remote.MaxTextBytes
	}
	if out.MaxTextBytes <= 0 {
		out.MaxTextBytes = DefaultMaxTextBytes
	}
	if out.MaxImageBytes <= 0 || (remote.MaxImageBytes > 0 && remote.MaxImageBytes < out.MaxImageBytes) {
		out.MaxImageBytes = remote.MaxImageBytes
	}
	if out.MaxImageBytes <= 0 {
		out.MaxImageBytes = MaxImageBytes
	}
	if out.MaxHardFileBytes <= 0 || (remote.MaxHardFileBytes > 0 && remote.MaxHardFileBytes < out.MaxHardFileBytes) {
		out.MaxHardFileBytes = remote.MaxHardFileBytes
	}
	if out.MaxHardFileBytes <= 0 {
		out.MaxHardFileBytes = MaxHardFileBytes
	}
	if out.MaxFileBytes <= 0 || (remote.MaxFileBytes > 0 && remote.MaxFileBytes < out.MaxFileBytes) {
		out.MaxFileBytes = remote.MaxFileBytes
	}
	if out.MaxFileBytes <= 0 {
		out.MaxFileBytes = DefaultMaxFileBytes
	}
	if out.MaxFileBytes > out.MaxHardFileBytes {
		out.MaxFileBytes = out.MaxHardFileBytes
	}
	if out.MaxTotalFileBytes <= 0 || (remote.MaxTotalFileBytes > 0 && remote.MaxTotalFileBytes < out.MaxTotalFileBytes) {
		out.MaxTotalFileBytes = remote.MaxTotalFileBytes
	}
	if out.MaxTotalFileBytes <= 0 {
		out.MaxTotalFileBytes = MaxTotalFileSyncBytes
	}
	if out.MaxFiles <= 0 || (remote.MaxFiles > 0 && remote.MaxFiles < out.MaxFiles) {
		out.MaxFiles = remote.MaxFiles
	}
	if out.MaxFiles <= 0 {
		out.MaxFiles = MaxFilesPerSync
	}
	return out
}

// MacFileManifestItem describes one ordered regular file in a prepare or commit request.
type MacFileManifestItem struct {
	Index  int    `json:"index"`
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

// MacRequestHeader is the UTF-8 JSON header carried inside a framed request.
type MacRequestHeader struct {
	ProtocolVersion int                   `json:"protocol_version"`
	Op              string                `json:"op"`
	ClientVersion   string                `json:"client_version,omitempty"`
	RequestID       string                `json:"request_id,omitempty"`
	Kind            string                `json:"kind,omitempty"`
	Mime            string                `json:"mime,omitempty"`
	Size            int64                 `json:"size,omitempty"`
	SHA256          string                `json:"sha256,omitempty"`
	BatchID         string                `json:"batch_id,omitempty"`
	Force           bool                  `json:"force,omitempty"`
	Files           []MacFileManifestItem `json:"files,omitempty"`
	StreamIndices   []int                 `json:"stream_indices,omitempty"`
}

// MacReceipt is the UTF-8 JSON response returned by the macOS receiver.
type MacReceipt struct {
	ProtocolVersion  int       `json:"protocol_version"`
	OK               bool      `json:"ok"`
	Code             string    `json:"code"`
	Message          string    `json:"message,omitempty"`
	Hint             string    `json:"hint,omitempty"`
	ReceiverVersion  string    `json:"receiver_version,omitempty"`
	Platform         string    `json:"platform,omitempty"`
	Arch             string    `json:"arch,omitempty"`
	SessionState     string    `json:"session_state,omitempty"`
	SessionPath      string    `json:"session_path,omitempty"`
	SupportedKinds   []string  `json:"supported_kinds,omitempty"`
	Limits           MacLimits `json:"limits,omitempty"`
	RequestID        string    `json:"request_id,omitempty"`
	Kind             string    `json:"kind,omitempty"`
	Count            int       `json:"count,omitempty"`
	VerifiedBytes    int64     `json:"verified_bytes,omitempty"`
	Committed        bool      `json:"committed,omitempty"`
	ClipboardCleared bool      `json:"clipboard_cleared,omitempty"`
	BatchID          string    `json:"batch_id,omitempty"`
	MissingIndices   []int     `json:"missing_indices,omitempty"`
	ReusedCount      int       `json:"reused_count,omitempty"`
	UploadedCount    int       `json:"uploaded_count,omitempty"`
	Duplicate        bool      `json:"duplicate,omitempty"`
}

var (
	validMacIDRe = regexp.MustCompile(`^[A-Za-z0-9_-]{16,64}$`)
)

func newMacRandomID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", fmt.Errorf("generate random ID: %w", err)
	}
	return hex.EncodeToString(b[:]), nil
}

func parseMaxTextBytesSpec(spec string) (int, error) {
	s := strings.TrimSpace(spec)
	if s == "" {
		return DefaultMaxTextBytes, nil
	}
	n, err := ParseByteSize(s)
	if err != nil {
		return 0, err
	}
	if n <= 0 || n > MaxHardTextBytes {
		return 0, fmt.Errorf("max-text-bytes must be between 1 and %d bytes (got %q)", MaxHardTextBytes, spec)
	}
	return n, nil
}

func effectiveMaxTextBytes(maxTextBytes int) int {
	if maxTextBytes <= 0 || maxTextBytes > MaxHardTextBytes {
		return DefaultMaxTextBytes
	}
	return maxTextBytes
}

func encodeMacFrameHeader(v any, maxBytes int) ([]byte, error) {
	body, err := json.Marshal(v)
	if err != nil {
		return nil, fmt.Errorf("encode frame JSON: %w", err)
	}
	if len(body) == 0 || len(body) > maxBytes {
		return nil, &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: fmt.Sprintf("frame header length %d out of bounds (1..%d)", len(body), maxBytes),
		}
	}
	frame := make([]byte, 4+len(body))
	binary.BigEndian.PutUint32(frame[:4], uint32(len(body)))
	copy(frame[4:], body)
	return frame, nil
}

func writeMacFrameHeader(w io.Writer, v any, maxBytes int) error {
	frame, err := encodeMacFrameHeader(v, maxBytes)
	if err != nil {
		return err
	}
	_, err = w.Write(frame)
	return err
}

func decodeStrictJSON(data []byte, dst any) error {
	if !utf8.Valid(data) {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "frame header is not valid UTF-8",
		}
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "malformed JSON frame header",
			Cause:   err,
		}
	}
	var extra any
	if err := dec.Decode(&extra); err != io.EOF {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "trailing tokens after JSON frame header",
		}
	}
	return nil
}

func readMacFrameHeader(r io.Reader, dst any, maxBytes int) error {
	var lenBuf [4]byte
	if _, err := io.ReadFull(r, lenBuf[:]); err != nil {
		if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
			return &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: "truncated frame length header",
				Cause:   err,
			}
		}
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "failed reading frame length header",
			Cause:   err,
		}
	}
	n := binary.BigEndian.Uint32(lenBuf[:])
	if n == 0 || uint64(n) > uint64(maxBytes) {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: fmt.Sprintf("frame header length %d exceeds limit %d", n, maxBytes),
		}
	}
	body := make([]byte, int(n))
	if _, err := io.ReadFull(r, body); err != nil {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "truncated frame JSON header",
			Cause:   err,
		}
	}
	return decodeStrictJSON(body, dst)
}

func readMacReceiptBytes(raw []byte) (MacReceipt, error) {
	if len(raw) < 4 {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: fmt.Sprintf("truncated receiver receipt (%d bytes)", len(raw)),
		}
	}
	n := binary.BigEndian.Uint32(raw[:4])
	if n == 0 || uint64(n) > uint64(MaxMacReceiptBytes) {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: fmt.Sprintf("receiver receipt length %d out of bounds (1..%d)", n, MaxMacReceiptBytes),
		}
	}
	if uint64(len(raw)-4) != uint64(n) {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: fmt.Sprintf("receiver receipt trailing/truncated data (got %d bytes, header declares %d)", len(raw)-4, n),
		}
	}
	var receipt MacReceipt
	if err := decodeStrictJSON(raw[4:], &receipt); err != nil {
		return MacReceipt{}, err
	}
	return receipt, nil
}

func verifyNoTrailingBytes(r io.Reader) error {
	var probe [1]byte
	n, err := r.Read(probe[:])
	if n > 0 {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "unexpected trailing data after declared payload",
		}
	}
	if err != nil && !errors.Is(err, io.EOF) {
		return &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "error checking end of stream",
			Cause:   err,
		}
	}
	return nil
}

// sanitizeMacFilename validates and normalizes a client-provided filename component for macOS.
// It preserves valid Unicode while rejecting control chars, NULs, traversal, and path separators.
func sanitizeMacFilename(raw string) (string, error) {
	if !utf8.ValidString(raw) {
		return "", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "filename is not valid UTF-8",
		}
	}
	if strings.ContainsRune(raw, 0) || strings.ContainsAny(raw, `/\`) {
		return "", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "filename contains forbidden path separator or NUL",
		}
	}
	var b strings.Builder
	b.Grow(len(raw))
	for _, r := range raw {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r <= 0x9f) {
			return "", &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: "filename contains control character",
			}
		}
		// Colon maps to '/' in macOS HFS/APFS Finder APIs; neutralize it safely.
		if r == ':' {
			b.WriteByte('_')
			continue
		}
		b.WriteRune(r)
	}
	name := strings.TrimSpace(b.String())
	if name == "" || name == "." || name == ".." {
		return "", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "filename is empty or reserved",
		}
	}
	// Reject leading dot-dot or hidden control-like names that look like internal markers.
	if strings.HasPrefix(name, ".tmp-") || name == ".inflight" || name == ".state.json" {
		name = "_" + name
	}
	if len(name) > MaxRemoteFilenameBytes {
		name = truncateFilenameUTF8(name, MaxRemoteFilenameBytes)
	}
	return name, nil
}

func truncateFilenameUTF8(name string, maxBytes int) string {
	if len(name) <= maxBytes {
		return name
	}
	ext := path.Ext(name)
	if len(ext) > 32 || len(ext) >= len(name) {
		ext = ""
	}
	stem := name[:len(name)-len(ext)]
	maxStem := maxBytes - len(ext)
	if maxStem < 1 {
		maxStem = maxBytes
		ext = ""
	}
	cut := 0
	for i := range stem {
		if i > maxStem {
			break
		}
		cut = i
	}
	if cut < len(stem) {
		_, sz := utf8.DecodeRuneInString(stem[cut:])
		if cut+sz <= maxStem {
			cut += sz
		}
	}
	if cut == 0 {
		n := maxStem
		for n > 0 && !utf8.ValidString(stem[:n]) {
			n--
		}
		cut = n
	}
	res := strings.TrimSpace(stem[:cut]) + ext
	if res == "" || res == "." || res == ".." {
		return "file"
	}
	return res
}

// macFilenameCollisionKey produces a case-folded and combining-mark-canonicalized key
// so filenames that collide on macOS case-insensitive / normalization-insensitive APFS/HFS+
// are detected deterministically before creation (in addition to O_CREATE|O_EXCL checks).
func macFilenameCollisionKey(name string) string {
	folded := foldCommonDecomposedUnicode(name)
	return strings.ToLower(folded)
}

// foldCommonDecomposedUnicode collapses common Latin/Japanese/Korean NFD combining sequences
// (e.g. e + U+0301 -> é, か + U+3099 -> が) into canonical composed runes without external deps.
func foldCommonDecomposedUnicode(s string) string {
	runes := []rune(s)
	if len(runes) < 2 {
		return s
	}
	var out []rune
	out = make([]rune, 0, len(runes))
	for i := 0; i < len(runes); i++ {
		r := runes[i]
		if i+1 < len(runes) {
			next := runes[i+1]
			if composed, ok := composeCommonPair(r, next); ok {
				out = append(out, composed)
				i++
				continue
			}
		}
		out = append(out, r)
	}
	return string(out)
}

func composeCommonPair(base, comb rune) (rune, bool) {
	// Japanese kana dakuten (U+3099) & handakuten (U+309A) — very common on macOS HFS+/APFS NFD.
	if comb == 0x3099 {
		switch base {
		case 'か', 'き', 'く', 'け', 'こ', 'さ', 'し', 'す', 'せ', 'そ',
			'た', 'ち', 'つ', 'て', 'と', 'は', 'ひ', 'ふ', 'へ', 'ほ',
			'カ', 'キ', 'ク', 'ケ', 'コ', 'サ', 'シ', 'ス', 'セ', 'ソ',
			'タ', 'チ', 'ツ', 'テ', 'ト', 'ハ', 'ヒ', 'フ', 'ヘ', 'ホ':
			return base + 1, true
		case 'う':
			return 'ゔ', true
		case 'ウ':
			return 'ヴ', true
		}
	}
	if comb == 0x309A {
		switch base {
		case 'は', 'ひ', 'ふ', 'へ', 'ほ', 'ハ', 'ヒ', 'フ', 'ヘ', 'ホ':
			return base + 2, true
		}
	}
	// Common Latin acute/grave/circumflex/diaeresis/tilde combining marks.
	switch comb {
	case 0x0300: // grave
		switch base {
		case 'A':
			return 'À', true
		case 'E':
			return 'È', true
		case 'I':
			return 'Ì', true
		case 'O':
			return 'Ò', true
		case 'U':
			return 'Ù', true
		case 'a':
			return 'à', true
		case 'e':
			return 'è', true
		case 'i':
			return 'ì', true
		case 'o':
			return 'ò', true
		case 'u':
			return 'ù', true
		}
	case 0x0301: // acute
		switch base {
		case 'A':
			return 'Á', true
		case 'E':
			return 'É', true
		case 'I':
			return 'Í', true
		case 'O':
			return 'Ó', true
		case 'U':
			return 'Ú', true
		case 'a':
			return 'á', true
		case 'e':
			return 'é', true
		case 'i':
			return 'í', true
		case 'o':
			return 'ó', true
		case 'u':
			return 'ú', true
		}
	case 0x0302: // circumflex
		switch base {
		case 'A':
			return 'Â', true
		case 'E':
			return 'Ê', true
		case 'I':
			return 'Î', true
		case 'O':
			return 'Ô', true
		case 'U':
			return 'Û', true
		case 'a':
			return 'â', true
		case 'e':
			return 'ê', true
		case 'i':
			return 'î', true
		case 'o':
			return 'ô', true
		case 'u':
			return 'û', true
		}
	case 0x0303: // tilde
		switch base {
		case 'A':
			return 'Ã', true
		case 'N':
			return 'Ñ', true
		case 'O':
			return 'Õ', true
		case 'a':
			return 'ã', true
		case 'n':
			return 'ñ', true
		case 'o':
			return 'õ', true
		}
	case 0x0308: // diaeresis
		switch base {
		case 'A':
			return 'Ä', true
		case 'E':
			return 'Ë', true
		case 'I':
			return 'Ï', true
		case 'O':
			return 'Ö', true
		case 'U':
			return 'Ü', true
		case 'a':
			return 'ä', true
		case 'e':
			return 'ë', true
		case 'i':
			return 'ï', true
		case 'o':
			return 'ö', true
		case 'u':
			return 'ü', true
		}
	}
	return 0, false
}

// appendMacNameSuffix inserts " (<n>)" before the file extension while keeping length <= MaxRemoteFilenameBytes.
func appendMacNameSuffix(name string, n int) string {
	suffix := fmt.Sprintf(" (%d)", n)
	ext := path.Ext(name)
	if len(ext) > 32 || len(ext) >= len(name) {
		ext = ""
	}
	stem := name[:len(name)-len(ext)]
	maxStem := MaxRemoteFilenameBytes - len(ext) - len(suffix)
	if maxStem < 1 {
		return truncateFilenameUTF8("file"+suffix+ext, MaxRemoteFilenameBytes)
	}
	if len(stem) > maxStem {
		stem = truncateFilenameUTF8(stem, maxStem)
	}
	return stem + suffix + ext
}

// validateMacRequestHeader strictly validates request fields, bounds, ordering, and integer overflow.
func validateMacRequestHeader(h *MacRequestHeader, limits MacLimits) error {
	if h == nil {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: "nil request header"}
	}
	if h.ProtocolVersion != MacProtocolMajorVersion {
		return &MacProtocolError{
			Code:    MacErrVersionMismatch,
			Message: fmt.Sprintf("unsupported protocol major version %d (expected %d)", h.ProtocolVersion, MacProtocolMajorVersion),
			Hint:    "upgrade cac-clip on both sender and macOS receiver to matching versions",
		}
	}
	switch h.Op {
	case "hello":
		return nil
	case "prepare":
		if !validMacIDRe.MatchString(h.RequestID) {
			return &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid or missing request_id"}
		}
		if h.Kind != "files" {
			return &MacProtocolError{Code: MacErrUnsupportedKind, Message: "prepare only supports kind=files"}
		}
		return validateMacFileManifest(h.Files, limits)
	case "commit":
		if !validMacIDRe.MatchString(h.RequestID) {
			return &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid or missing request_id"}
		}
		switch h.Kind {
		case "text":
			if h.Size <= 0 {
				return &MacProtocolError{Code: MacErrInvalidFrame, Message: "text payload size must be > 0"}
			}
			if h.Size > int64(limits.MaxTextBytes) {
				return &MacProtocolError{
					Code:    MacErrLimitExceeded,
					Message: fmt.Sprintf("text size %d exceeds maximum %d bytes", h.Size, limits.MaxTextBytes),
				}
			}
			if !validSHA256Re.MatchString(strings.ToLower(strings.TrimSpace(h.SHA256))) {
				return &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid text sha256"}
			}
			h.SHA256 = strings.ToLower(strings.TrimSpace(h.SHA256))
			return nil
		case "image":
			if h.Size <= 0 {
				return &MacProtocolError{Code: MacErrInvalidFrame, Message: "image payload size must be > 0"}
			}
			if h.Size > int64(limits.MaxImageBytes) {
				return &MacProtocolError{
					Code:    MacErrLimitExceeded,
					Message: fmt.Sprintf("image size %d exceeds maximum %d bytes", h.Size, limits.MaxImageBytes),
				}
			}
			if h.Mime != "" && h.Mime != "image/png" {
				return &MacProtocolError{Code: MacErrUnsupportedKind, Message: "unsupported image mime type"}
			}
			if !validSHA256Re.MatchString(strings.ToLower(strings.TrimSpace(h.SHA256))) {
				return &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid image sha256"}
			}
			h.SHA256 = strings.ToLower(strings.TrimSpace(h.SHA256))
			return nil
		case "files":
			if err := validateMacFileManifest(h.Files, limits); err != nil {
				return err
			}
			if h.BatchID != "" && !validMacIDRe.MatchString(h.BatchID) {
				return &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid batch_id"}
			}
			seen := make(map[int]struct{}, len(h.StreamIndices))
			prev := -1
			for _, idx := range h.StreamIndices {
				if idx < 0 || idx >= len(h.Files) {
					return &MacProtocolError{Code: MacErrInvalidFrame, Message: fmt.Sprintf("stream_index %d out of range", idx)}
				}
				if idx <= prev {
					return &MacProtocolError{Code: MacErrInvalidFrame, Message: "stream_indices must be strictly increasing without duplicates"}
				}
				if _, dup := seen[idx]; dup {
					return &MacProtocolError{Code: MacErrInvalidFrame, Message: fmt.Sprintf("duplicate stream_index %d", idx)}
				}
				seen[idx] = struct{}{}
				prev = idx
			}
			return nil
		default:
			return &MacProtocolError{Code: MacErrUnsupportedKind, Message: "unsupported commit kind"}
		}
	default:
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: "unsupported protocol operation"}
	}
}

func validateMacFileManifest(files []MacFileManifestItem, limits MacLimits) error {
	if len(files) == 0 {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: "empty file manifest"}
	}
	if len(files) > limits.MaxFiles {
		return &MacProtocolError{
			Code:    MacErrLimitExceeded,
			Message: fmt.Sprintf("file count %d exceeds maximum %d", len(files), limits.MaxFiles),
		}
	}
	var total int64
	for i := range files {
		it := &files[i]
		if it.Index != i {
			return &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: fmt.Sprintf("manifest index mismatch at position %d (got %d)", i, it.Index),
			}
		}
		cleanName, err := sanitizeMacFilename(it.Name)
		if err != nil {
			return err
		}
		it.Name = cleanName
		if it.Size < 0 {
			return &MacProtocolError{Code: MacErrInvalidFrame, Message: "negative file size"}
		}
		maxPerFile := limits.MaxHardFileBytes
		if maxPerFile <= 0 || maxPerFile > MaxHardFileBytes {
			maxPerFile = MaxHardFileBytes
		}
		if limits.MaxFileBytes > 0 && limits.MaxFileBytes < maxPerFile {
			// Enforce receiver's effective per-file limit (still capped by hard ceiling).
			maxPerFile = limits.MaxFileBytes
		}
		if it.Size > maxPerFile {
			return &MacProtocolError{
				Code:    MacErrLimitExceeded,
				Message: fmt.Sprintf("file at index %d size %d exceeds maximum %d bytes", i, it.Size, maxPerFile),
			}
		}
		if it.Size > limits.MaxTotalFileBytes-total {
			return &MacProtocolError{
				Code:    MacErrLimitExceeded,
				Message: fmt.Sprintf("total batch size exceeds maximum %d bytes", limits.MaxTotalFileBytes),
			}
		}
		total += it.Size
		normSHA := strings.ToLower(strings.TrimSpace(it.SHA256))
		if !validSHA256Re.MatchString(normSHA) {
			return &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: fmt.Sprintf("invalid file sha256 at index %d", i),
			}
		}
		it.SHA256 = normSHA
	}
	return nil
}

// sanitizeDiagnosticText removes control chars and truncates stderr/hint strings safely.
func sanitizeDiagnosticText(raw string, maxLen int) string {
	if maxLen <= 0 {
		maxLen = 256
	}
	var b strings.Builder
	b.Grow(min(len(raw), maxLen))
	lastSpace := false
	for _, r := range raw {
		if b.Len() >= maxLen {
			break
		}
		if r == '\r' || r == '\n' || r == '\t' || unicode.IsSpace(r) {
			if !lastSpace && b.Len() > 0 {
				b.WriteByte(' ')
				lastSpace = true
			}
			continue
		}
		if r < 0x20 || r == 0x7f || !unicode.IsPrint(r) {
			continue
		}
		b.WriteRune(r)
		lastSpace = false
	}
	return strings.TrimSpace(b.String())
}
