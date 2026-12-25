package main

import (
	"bytes"
	"encoding/binary"
	"errors"
	"image/color"
	"math"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unicode/utf16"
	"unicode/utf8"
)

func TestMacFrameEncodingDecodingAndMalformedRejections(t *testing.T) {
	req := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "hello",
		ClientVersion:   "0.2.47",
	}
	frame, err := encodeMacFrameHeader(req, MaxMacHeaderBytes)
	if err != nil {
		t.Fatalf("encodeMacFrameHeader: %v", err)
	}
	var got MacRequestHeader
	if err := readMacFrameHeader(bytes.NewReader(frame), &got, MaxMacHeaderBytes); err != nil {
		t.Fatalf("readMacFrameHeader: %v", err)
	}
	if got.Op != "hello" || got.ProtocolVersion != MacProtocolMajorVersion {
		t.Fatalf("unexpected decoded header: %+v", got)
	}

	// Truncated length header (0..3 bytes).
	for n := 0; n < 4; n++ {
		if err := readMacFrameHeader(bytes.NewReader(frame[:n]), &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
			t.Fatalf("expected INVALID_FRAME for %d-byte header, got %v", n, err)
		}
	}

	// Zero length header.
	var zeroLen [4]byte
	if err := readMacFrameHeader(bytes.NewReader(zeroLen[:]), &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for zero length, got %v", err)
	}

	// Oversize length header (> 64 KiB and uint32 max overflow).
	for _, badLen := range []uint32{MaxMacHeaderBytes + 1, math.MaxUint32} {
		var hdr [4]byte
		binary.BigEndian.PutUint32(hdr[:], badLen)
		if err := readMacFrameHeader(bytes.NewReader(hdr[:]), &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
			t.Fatalf("expected INVALID_FRAME for length %d, got %v", badLen, err)
		}
	}

	// Truncated JSON body.
	if err := readMacFrameHeader(bytes.NewReader(frame[:len(frame)-3]), &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for truncated JSON, got %v", err)
	}

	// Unknown JSON field rejected.
	unknownJSON := []byte(`{"protocol_version":1,"op":"hello","evil":true}`)
	var unknownFrame bytes.Buffer
	_ = binary.Write(&unknownFrame, binary.BigEndian, uint32(len(unknownJSON)))
	unknownFrame.Write(unknownJSON)
	if err := readMacFrameHeader(&unknownFrame, &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for unknown JSON field, got %v", err)
	}

	// Trailing JSON tokens rejected.
	trailingJSON := []byte(`{"protocol_version":1,"op":"hello"}{"extra":1}`)
	var trailingFrame bytes.Buffer
	_ = binary.Write(&trailingFrame, binary.BigEndian, uint32(len(trailingJSON)))
	trailingFrame.Write(trailingJSON)
	if err := readMacFrameHeader(&trailingFrame, &got, MaxMacHeaderBytes); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for trailing JSON tokens, got %v", err)
	}

	// Receipt frame bounds: valid, > 8 KiB, trailing bytes.
	rec := MacReceipt{ProtocolVersion: MacProtocolMajorVersion, OK: true, Code: MacErrOK}
	recFrame, err := encodeMacFrameHeader(rec, MaxMacReceiptBytes)
	if err != nil {
		t.Fatalf("encodeMacFrameHeader(receipt): %v", err)
	}
	parsedRec, err := readMacReceiptBytes(recFrame)
	if err != nil || !parsedRec.OK {
		t.Fatalf("readMacReceiptBytes: %+v, %v", parsedRec, err)
	}
	if _, err := readMacReceiptBytes(append(recFrame, 'X')); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for trailing bytes in receipt, got %v", err)
	}
	var hugeRec [8]byte
	binary.BigEndian.PutUint32(hugeRec[:4], MaxMacReceiptBytes+1)
	if _, err := readMacReceiptBytes(hugeRec[:]); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for >8KiB receipt, got %v", err)
	}
}

func TestValidateMacRequestHeaderEdgeCases(t *testing.T) {
	lim := DefaultMacLimits()
	validSHA := strings.Repeat("a", 64)
	validReqID := "0123456789abcdef0123456789abcdef"

	// Version mismatch.
	if err := validateMacRequestHeader(&MacRequestHeader{ProtocolVersion: 2, Op: "hello"}, lim); !IsMacErrorCode(err, MacErrVersionMismatch) {
		t.Fatalf("expected VERSION_MISMATCH, got %v", err)
	}

	// Out-of-order manifest indices.
	badOrder := &MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       validReqID,
		Kind:            "files",
		Files: []MacFileManifestItem{
			{Index: 1, Name: "a.txt", Size: 10, SHA256: validSHA},
			{Index: 0, Name: "b.txt", Size: 10, SHA256: validSHA},
		},
	}
	if err := validateMacRequestHeader(badOrder, lim); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for out-of-order manifest, got %v", err)
	}

	// Duplicate stream_indices.
	dupStream := &MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       validReqID,
		Kind:            "files",
		Files: []MacFileManifestItem{
			{Index: 0, Name: "a.txt", Size: 10, SHA256: validSHA},
			{Index: 1, Name: "b.txt", Size: 10, SHA256: validSHA},
		},
		StreamIndices: []int{0, 0},
	}
	if err := validateMacRequestHeader(dupStream, lim); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for duplicate stream_indices, got %v", err)
	}

	// Unsorted stream_indices.
	unsortedStream := &MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       validReqID,
		Kind:            "files",
		Files: []MacFileManifestItem{
			{Index: 0, Name: "a.txt", Size: 10, SHA256: validSHA},
			{Index: 1, Name: "b.txt", Size: 10, SHA256: validSHA},
		},
		StreamIndices: []int{1, 0},
	}
	if err := validateMacRequestHeader(unsortedStream, lim); !IsMacErrorCode(err, MacErrInvalidFrame) {
		t.Fatalf("expected INVALID_FRAME for unsorted stream_indices, got %v", err)
	}

	// Overflow total size (6 files * 50 MiB > 256 MiB).
	var bigFiles []MacFileManifestItem
	for i := 0; i < 6; i++ {
		bigFiles = append(bigFiles, MacFileManifestItem{
			Index:  i,
			Name:   "big.bin",
			Size:   DefaultMaxFileBytes,
			SHA256: validSHA,
		})
	}
	if err := validateMacRequestHeader(&MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "prepare",
		RequestID:       validReqID,
		Kind:            "files",
		Files:           bigFiles,
	}, lim); !IsMacErrorCode(err, MacErrLimitExceeded) {
		t.Fatalf("expected LIMIT_EXCEEDED for >256MiB batch, got %v", err)
	}

	// Oversize text.
	if err := validateMacRequestHeader(&MacRequestHeader{
		ProtocolVersion: 1,
		Op:              "commit",
		RequestID:       validReqID,
		Kind:            "text",
		Size:            DefaultMaxTextBytes + 1,
		SHA256:          validSHA,
	}, lim); !IsMacErrorCode(err, MacErrLimitExceeded) {
		t.Fatalf("expected LIMIT_EXCEEDED for >1MiB text, got %v", err)
	}

	// Filename sanitization rejections & Unicode preservation.
	for _, bad := range []string{"", ".", "..", "a/b.txt", `a\b.txt`, "bad\x00name", "line\nbreak"} {
		if _, err := sanitizeMacFilename(bad); err == nil {
			t.Fatalf("expected sanitizeMacFilename(%q) to fail", bad)
		}
	}
	if got, err := sanitizeMacFilename("日本語 テスト🎉:v1.pdf"); err != nil || got != "日本語 テスト🎉_v1.pdf" {
		t.Fatalf("sanitizeMacFilename(unicode) = %q, %v", got, err)
	}
	longName := strings.Repeat("漢", 90) + ".png"
	if got, err := sanitizeMacFilename(longName); err != nil || len(got) > MaxRemoteFilenameBytes || !utf8.ValidString(got) || !strings.HasSuffix(got, ".png") {
		t.Fatalf("sanitizeMacFilename(long) = %q (len=%d), %v", got, len(got), err)
	}
}

func TestMacFilenameCollisionAndSuffixing(t *testing.T) {
	if macFilenameCollisionKey("Photo.JPG") != macFilenameCollisionKey("photo.jpg") {
		t.Fatalf("expected case-insensitive collision key match")
	}
	// Japanese NFD (か + U+3099) vs NFC (が)
	nfdJP := "か\u3099.txt"
	nfcJP := "が.txt"
	if macFilenameCollisionKey(nfdJP) != macFilenameCollisionKey(nfcJP) {
		t.Fatalf("expected Japanese NFD/NFC collision key match (%q vs %q)", macFilenameCollisionKey(nfdJP), macFilenameCollisionKey(nfcJP))
	}
	// Latin NFD (e + U+0301) vs NFC (é)
	if macFilenameCollisionKey("cafe\u0301.md") != macFilenameCollisionKey("café.md") {
		t.Fatalf("expected Latin NFD/NFC collision key match")
	}
	if got := appendMacNameSuffix("report.pdf", 2); got != "report (2).pdf" {
		t.Fatalf("appendMacNameSuffix = %q", got)
	}
	if got := appendMacNameSuffix("README", 3); got != "README (3)" {
		t.Fatalf("appendMacNameSuffix(no ext) = %q", got)
	}
}

func TestDecodeUTF16LEText(t *testing.T) {
	encodeUTF16LE := func(s string, trailingNUL bool) []byte {
		units := utf16.Encode([]rune(s))
		if trailingNUL {
			units = append(units, 0)
		}
		out := make([]byte, len(units)*2)
		for i, u := range units {
			binary.LittleEndian.PutUint16(out[i*2:], u)
		}
		return out
	}

	sample := "  Hello 中文 日本語 🎉🚀\r\nLine 2\t  "
	raw := append(encodeUTF16LE(sample, true), 'X', 'Y', 0, 0) // extra bytes after NUL must be ignored
	got, err := decodeUTF16LEText(raw, DefaultMaxTextBytes)
	if err != nil {
		t.Fatalf("decodeUTF16LEText: %v", err)
	}
	if got != sample {
		t.Fatalf("decoded = %q, want %q", got, sample)
	}

	// Empty NUL-only returns ErrNoImage.
	if _, err := decodeUTF16LEText([]byte{0, 0}, DefaultMaxTextBytes); !errors.Is(err, ErrNoImage) {
		t.Fatalf("expected ErrNoImage for NUL-only UTF-16, got %v", err)
	}

	// Exceeding limit returns ErrTextTooLarge.
	big := encodeUTF16LE(strings.Repeat("あ", 500), true) // 1500 UTF-8 bytes
	if _, err := decodeUTF16LEText(big, 1024); !errors.Is(err, ErrTextTooLarge) {
		t.Fatalf("expected ErrTextTooLarge, got %v", err)
	}
}

func TestSingleImageFilePolicyLinuxVsMacOS(t *testing.T) {
	dir := t.TempDir()
	imgPath := filepath.Join(dir, "photo.png")
	pngBytes := makeTestPNG(8, 8, color.RGBA{R: 10, G: 20, B: 30, A: 255})
	if err := os.WriteFile(imgPath, pngBytes, 0600); err != nil {
		t.Fatalf("write png: %v", err)
	}

	// Linux policy: single image file -> ClipboardKindImage.
	linuxPayload, err := preparePayloadFromPathsWithOptions([]string{imgPath}, ClipboardReadOptions{
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		SingleImageAsFile: false,
	})
	if err != nil {
		t.Fatalf("linux prepare: %v", err)
	}
	if linuxPayload.Kind != ClipboardKindImage {
		t.Fatalf("linux single image file kind = %v, want ClipboardKindImage", linuxPayload.Kind)
	}

	// macOS policy: single image file -> ClipboardKindFiles (original bytes & filename preserved).
	macPayload, err := preparePayloadFromPathsWithOptions([]string{imgPath}, ClipboardReadOptions{
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		SingleImageAsFile: true,
	})
	if err != nil {
		t.Fatalf("mac prepare: %v", err)
	}
	if macPayload.Kind != ClipboardKindFiles || len(macPayload.Files) != 1 || macPayload.Files[0].Name != "photo.png" {
		t.Fatalf("mac single image file payload = %+v, want ClipboardKindFiles[photo.png]", macPayload)
	}

	// macOS policy preserves two identical files with same basename from different directories.
	sub1 := filepath.Join(dir, "d1")
	sub2 := filepath.Join(dir, "d2")
	_ = os.MkdirAll(sub1, 0700)
	_ = os.MkdirAll(sub2, 0700)
	f1 := filepath.Join(sub1, "same.txt")
	f2 := filepath.Join(sub2, "same.txt")
	_ = os.WriteFile(f1, []byte("identical"), 0600)
	_ = os.WriteFile(f2, []byte("identical"), 0600)

	dupMac, err := preparePayloadFromPathsWithOptions([]string{f1, f2}, ClipboardReadOptions{
		MaxImageBytes:     MaxImageBytes,
		MaxFileBytes:      DefaultMaxFileBytes,
		SingleImageAsFile: true,
	})
	if err != nil {
		t.Fatalf("mac dup prepare: %v", err)
	}
	if len(dupMac.Files) != 2 {
		t.Fatalf("expected macOS policy to keep both same-named files, got %d", len(dupMac.Files))
	}
}

func TestParseRemoteUnameAndEffectiveLimits(t *testing.T) {
	if got, _, err := parseRemoteUnameOutput([]byte("Linux\n")); err != nil || got != TargetOSLinux {
		t.Fatalf("parse Linux: %v %v", got, err)
	}
	if got, _, err := parseRemoteUnameOutput([]byte("Darwin\r\n")); err != nil || got != TargetOSMacOS {
		t.Fatalf("parse Darwin: %v %v", got, err)
	}
	for _, bad := range []string{"", "FreeBSD\n", "Welcome MOTD\nDarwin\n", "Darwin extra\n"} {
		if _, _, err := parseRemoteUnameOutput([]byte(bad)); err == nil {
			t.Fatalf("expected parseRemoteUnameOutput(%q) to fail", bad)
		}
	}

	eff := EffectiveMacLimits(
		MacLimits{MaxTextBytes: 2 * 1024 * 1024, MaxImageBytes: 10 * 1024 * 1024, MaxFileBytes: 50 * 1024 * 1024, MaxHardFileBytes: 128 * 1024 * 1024, MaxTotalFileBytes: 256 * 1024 * 1024, MaxFiles: 64},
		MacLimits{MaxTextBytes: 512 * 1024, MaxImageBytes: 25 * 1024 * 1024, MaxFileBytes: 20 * 1024 * 1024, MaxHardFileBytes: 64 * 1024 * 1024, MaxTotalFileBytes: 100 * 1024 * 1024, MaxFiles: 32},
	)
	if eff.MaxTextBytes != 512*1024 || eff.MaxImageBytes != 10*1024*1024 || eff.MaxFileBytes != 20*1024*1024 || eff.MaxTotalFileBytes != 100*1024*1024 || eff.MaxFiles != 32 {
		t.Fatalf("unexpected effective limits: %+v", eff)
	}
}
