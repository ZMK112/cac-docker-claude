package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
	"unicode/utf8"
)

// MacSessionStatus reports whether the target macOS user's foreground GUI session is unlocked and writable.
type MacSessionStatus struct {
	Available bool
	Path      string // "direct" or "agent"
	Reason    string
	Hint      string
}

// MacPasteboardBackend abstracts native macOS NSPasteboard + GUI session operations so
// protocol, inbox, dedup, locking, and GC logic can be tested exhaustively on any OS.
type MacPasteboardBackend interface {
	CheckSession() MacSessionStatus
	CurrentChangeCount() (int64, bool)
	WriteText(text string) (changeCount int64, clipboardCleared bool, err error)
	WritePNG(pngData []byte) (changeCount int64, clipboardCleared bool, err error)
	WriteFiles(absPaths []string) (changeCount int64, clipboardCleared bool, err error)
}

type macInboxFileEntry struct {
	Name   string `json:"name"`
	Size   int64  `json:"size"`
	SHA256 string `json:"sha256"`
}

type macInboxBatchRecord struct {
	BatchID       string              `json:"batch_id"`
	CreatedAtUnix int64               `json:"created_at"`
	TotalBytes    int64               `json:"total_bytes"`
	Files         []macInboxFileEntry `json:"files"`
}

type macInboxState struct {
	CurrentBatchID     string                `json:"current_batch_id,omitempty"`
	CurrentChangeCount int64                 `json:"current_change_count,omitempty"`
	HasChangeCount     bool                  `json:"has_change_count,omitempty"`
	Batches            []macInboxBatchRecord `json:"batches,omitempty"`
}

type macPreparedBatch struct {
	BatchID        string `json:"batch_id"`
	RequestID      string `json:"request_id"`
	UID            int    `json:"uid"`
	ManifestSHA256 string `json:"manifest_sha256"`
	CreatedAtUnix  int64  `json:"created_at"`
}

type macRecentRequest struct {
	RequestID     string `json:"request_id"`
	Kind          string `json:"kind"`
	Count         int    `json:"count"`
	VerifiedBytes int64  `json:"verified_bytes"`
	Committed     bool   `json:"committed"`
	Code          string `json:"code"`
	BatchID       string `json:"batch_id,omitempty"`
	ReusedCount   int    `json:"reused_count,omitempty"`
	UploadedCount int    `json:"uploaded_count,omitempty"`
	CreatedAtUnix int64  `json:"created_at"`
}

type macReceiverConfig struct {
	InboxDir    string
	Limits      MacLimits
	Retention   time.Duration
	QuotaBytes  int64
	Platform    string
	Arch        string
	Version     string
	SessionPath string
	Backend     MacPasteboardBackend
	NowFn       func() time.Time
	LogFn       func(string)
	CloneFileFn func(src, dst string) error
}

// macReceiverEngine implements the remote macOS clipboard receiver protocol, inbox storage,
// atomic staging, APFS clone/copy isolation, GC/quota enforcement, and per-user serialization.
type macReceiverEngine struct {
	cfg      macReceiverConfig
	commitMu sync.Mutex
}

func newMacReceiverEngine(cfg macReceiverConfig) *macReceiverEngine {
	if cfg.Limits.MaxTextBytes <= 0 {
		cfg.Limits = DefaultMacLimits()
	}
	if cfg.Retention <= 0 {
		cfg.Retention = MacInboxRetention
	}
	if cfg.QuotaBytes <= 0 {
		cfg.QuotaBytes = MacInboxQuotaBytes
	}
	if cfg.Platform == "" {
		cfg.Platform = runtime.GOOS
	}
	if cfg.Arch == "" {
		cfg.Arch = runtime.GOARCH
	}
	if cfg.Version == "" {
		cfg.Version = Version
	}
	if cfg.NowFn == nil {
		cfg.NowFn = time.Now
	}
	if cfg.CloneFileFn == nil {
		cfg.CloneFileFn = cloneFileFast
	}
	return &macReceiverEngine{cfg: cfg}
}

func (e *macReceiverEngine) now() time.Time {
	return e.cfg.NowFn()
}

// logEvent emits strictly privacy-safe operational metrics (no payload, filename, path, full hash, or credentials).
func (e *macReceiverEngine) logEvent(reqID, op, kind string, count int, nbytes int64, start time.Time, code string) {
	if e.cfg.LogFn == nil {
		return
	}
	durMs := e.now().Sub(start).Milliseconds()
	if durMs < 0 {
		durMs = 0
	}
	if reqID == "" {
		reqID = "-"
	}
	if kind == "" {
		kind = "-"
	}
	e.cfg.LogFn(fmt.Sprintf("req_id=%s op=%s kind=%s count=%d bytes=%d dur_ms=%d code=%s",
		reqID, op, kind, count, nbytes, durMs, code))
}

func (e *macReceiverEngine) ensureInboxDir() error {
	if strings.TrimSpace(e.cfg.InboxDir) == "" {
		return &MacProtocolError{Code: MacErrInternal, Message: "inbox directory not configured"}
	}
	if err := os.MkdirAll(e.cfg.InboxDir, 0700); err != nil {
		return &MacProtocolError{Code: MacErrInternal, Message: "failed to create inbox directory", Cause: err}
	}
	info, err := os.Lstat(e.cfg.InboxDir)
	if err != nil {
		return &MacProtocolError{Code: MacErrInternal, Message: "failed to inspect inbox directory", Cause: err}
	}
	if info.Mode()&os.ModeSymlink != 0 || !info.IsDir() {
		return &MacProtocolError{Code: MacErrInternal, Message: "inbox path must be a real directory"}
	}
	if err := checkPathOwnedByCurrentUser(info); err != nil {
		return &MacProtocolError{Code: MacErrInternal, Message: "inbox directory ownership check failed", Cause: err}
	}
	_ = os.Chmod(e.cfg.InboxDir, 0700)
	return nil
}

func (e *macReceiverEngine) statePath() string {
	return filepath.Join(e.cfg.InboxDir, ".state.json")
}

func (e *macReceiverEngine) preparedPath() string {
	return filepath.Join(e.cfg.InboxDir, ".prepared.json")
}

func (e *macReceiverEngine) recentPath() string {
	return filepath.Join(e.cfg.InboxDir, ".recent-requests.json")
}

func (e *macReceiverEngine) lockPath() string {
	return filepath.Join(e.cfg.InboxDir, ".commit.lock")
}

// HandleStream processes exactly one framed protocol request from r and writes one framed receipt to w.
func (e *macReceiverEngine) HandleStream(r io.Reader, w io.Writer) error {
	start := e.now()
	br := bufio.NewReaderSize(r, 32*1024)

	var hdr MacRequestHeader
	if err := readMacFrameHeader(br, &hdr, MaxMacHeaderBytes); err != nil {
		receipt := e.errorReceipt("", "", err)
		e.logEvent("", "invalid", "", 0, 0, start, receipt.Code)
		return writeMacFrameHeader(w, receipt, MaxMacReceiptBytes)
	}

	if err := validateMacRequestHeader(&hdr, e.cfg.Limits); err != nil {
		receipt := e.errorReceipt(hdr.RequestID, hdr.Kind, err)
		e.logEvent(hdr.RequestID, hdr.Op, hdr.Kind, 0, 0, start, receipt.Code)
		return writeMacFrameHeader(w, receipt, MaxMacReceiptBytes)
	}

	var receipt MacReceipt
	switch hdr.Op {
	case "hello":
		if err := verifyNoTrailingBytes(br); err != nil {
			receipt = e.errorReceipt(hdr.RequestID, "", err)
		} else {
			receipt = e.handleHello()
		}
	case "prepare":
		if err := verifyNoTrailingBytes(br); err != nil {
			receipt = e.errorReceipt(hdr.RequestID, hdr.Kind, err)
		} else {
			receipt = e.handlePrepare(&hdr)
		}
	case "commit":
		receipt = e.handleCommit(&hdr, br)
	default:
		receipt = e.errorReceipt(hdr.RequestID, hdr.Kind, &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "unsupported operation",
		})
	}

	e.logEvent(hdr.RequestID, hdr.Op, hdr.Kind, receipt.Count, receipt.VerifiedBytes, start, receipt.Code)
	return writeMacFrameHeader(w, receipt, MaxMacReceiptBytes)
}

func (e *macReceiverEngine) errorReceipt(reqID, kind string, err error) MacReceipt {
	code := MacErrInternal
	msg := "receiver error"
	hint := ""
	cleared := false
	var me *MacProtocolError
	if errors.As(err, &me) {
		if me.Code != "" {
			code = me.Code
		}
		if me.Message != "" {
			msg = sanitizeDiagnosticText(me.Message, 256)
		}
		hint = sanitizeDiagnosticText(me.Hint, 256)
		cleared = me.ClipboardCleared
	} else if err != nil {
		msg = sanitizeDiagnosticText(err.Error(), 256)
	}
	return MacReceipt{
		ProtocolVersion:  MacProtocolMajorVersion,
		OK:               false,
		Code:             code,
		Message:          msg,
		Hint:             hint,
		RequestID:        reqID,
		Kind:             kind,
		Committed:        false,
		ClipboardCleared: cleared,
	}
}

func (e *macReceiverEngine) checkSession() MacSessionStatus {
	if e.cfg.Backend == nil {
		return MacSessionStatus{
			Available: false,
			Path:      e.cfg.SessionPath,
			Reason:    "no_backend",
			Hint:      "macOS pasteboard backend unavailable",
		}
	}
	st := e.cfg.Backend.CheckSession()
	if st.Path == "" {
		st.Path = e.cfg.SessionPath
	}
	return st
}

func (e *macReceiverEngine) handleHello() MacReceipt {
	st := e.checkSession()
	sessionState := "unavailable"
	code := MacErrSessionUnavailable
	if st.Available {
		sessionState = "available"
		code = MacErrOK
	}
	return MacReceipt{
		ProtocolVersion: MacProtocolMajorVersion,
		OK:              true,
		Code:            code,
		Message:         sanitizeDiagnosticText(st.Reason, 128),
		Hint:            sanitizeDiagnosticText(st.Hint, 256),
		ReceiverVersion: e.cfg.Version,
		Platform:        e.cfg.Platform,
		Arch:            e.cfg.Arch,
		SessionState:    sessionState,
		SessionPath:     st.Path,
		SupportedKinds:  []string{"text", "image", "files"},
		Limits:          e.cfg.Limits,
	}
}

func manifestDigest(files []MacFileManifestItem) string {
	h := sha256.New()
	for _, f := range files {
		_, _ = fmt.Fprintf(h, "%d|%s|%d|%s\n", f.Index, f.Name, f.Size, f.SHA256)
	}
	return hex.EncodeToString(h.Sum(nil))
}

func (e *macReceiverEngine) handlePrepare(hdr *MacRequestHeader) MacReceipt {
	st := e.checkSession()
	if !st.Available {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: "foreground unlocked macOS GUI session unavailable",
			Hint:    st.Hint,
		})
	}
	if err := e.ensureInboxDir(); err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}

	unlock, err := e.tryAcquireCommitLock()
	if err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}
	defer unlock()

	state := e.loadInboxState()
	// Estimate bytes required if everything were newly materialized in a fresh batch dir.
	var batchTotal int64
	for _, f := range hdr.Files {
		batchTotal += f.Size
	}
	if err := e.runOpportunisticGC(&state, batchTotal, ""); err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}

	missing := make([]int, 0, len(hdr.Files))
	if hdr.Force {
		for _, f := range hdr.Files {
			missing = append(missing, f.Index)
		}
	} else {
		for _, f := range hdr.Files {
			if _, err := e.verifiedCacheEntry(&state, f, ""); err != nil {
				missing = append(missing, f.Index)
			}
		}
	}

	batchID, err := newMacRandomID()
	if err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}
	prepared := e.loadPreparedBatches()
	nowUnix := e.now().Unix()
	prepared = append(prepared, macPreparedBatch{
		BatchID:        batchID,
		RequestID:      hdr.RequestID,
		UID:            os.Geteuid(),
		ManifestSHA256: manifestDigest(hdr.Files),
		CreatedAtUnix:  nowUnix,
	})
	if err := e.savePreparedBatches(prepared); err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, &MacProtocolError{Code: MacErrInternal, Message: "cannot persist prepared batch", Cause: err})
	}
	_ = e.saveInboxState(&state)

	return MacReceipt{
		ProtocolVersion: MacProtocolMajorVersion,
		OK:              true,
		Code:            MacErrOK,
		RequestID:       hdr.RequestID,
		Kind:            "files",
		Count:           len(hdr.Files),
		BatchID:         batchID,
		MissingIndices:  missing,
	}
}

func (e *macReceiverEngine) handleCommit(hdr *MacRequestHeader, br *bufio.Reader) MacReceipt {
	if err := e.ensureInboxDir(); err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}

	unlock, err := e.tryAcquireCommitLock()
	if err != nil {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, err)
	}
	defer unlock()

	// Duplicate request_id check (short-term idempotency without storing payload).
	if prev, ok := e.lookupRecentRequest(hdr.RequestID); ok {
		return MacReceipt{
			ProtocolVersion: MacProtocolMajorVersion,
			OK:              prev.Code == MacErrOK && prev.Committed,
			Code:            prev.Code,
			RequestID:       prev.RequestID,
			Kind:            prev.Kind,
			Count:           prev.Count,
			VerifiedBytes:   prev.VerifiedBytes,
			Committed:       prev.Committed,
			BatchID:         prev.BatchID,
			ReusedCount:     prev.ReusedCount,
			UploadedCount:   prev.UploadedCount,
			Duplicate:       true,
		}
	}

	st := e.checkSession()
	if !st.Available {
		return e.errorReceipt(hdr.RequestID, hdr.Kind, &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: "foreground unlocked macOS GUI session unavailable",
			Hint:    st.Hint,
		})
	}

	var receipt MacReceipt
	switch hdr.Kind {
	case "text":
		receipt = e.commitText(hdr, br)
	case "image":
		receipt = e.commitImage(hdr, br)
	case "files":
		receipt = e.commitFiles(hdr, br)
	default:
		receipt = e.errorReceipt(hdr.RequestID, hdr.Kind, &MacProtocolError{
			Code:    MacErrUnsupportedKind,
			Message: "unsupported commit kind",
		})
	}

	if receipt.Committed {
		e.recordRecentRequest(macRecentRequest{
			RequestID:     hdr.RequestID,
			Kind:          receipt.Kind,
			Count:         receipt.Count,
			VerifiedBytes: receipt.VerifiedBytes,
			Committed:     receipt.Committed,
			Code:          receipt.Code,
			BatchID:       receipt.BatchID,
			ReusedCount:   receipt.ReusedCount,
			UploadedCount: receipt.UploadedCount,
			CreatedAtUnix: e.now().Unix(),
		})
	}
	return receipt
}

func (e *macReceiverEngine) commitText(hdr *MacRequestHeader, br *bufio.Reader) MacReceipt {
	raw := make([]byte, hdr.Size)
	if _, err := io.ReadFull(br, raw); err != nil {
		return e.errorReceipt(hdr.RequestID, "text", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "truncated text payload",
			Cause:   err,
		})
	}
	if err := verifyNoTrailingBytes(br); err != nil {
		return e.errorReceipt(hdr.RequestID, "text", err)
	}
	if !utf8.Valid(raw) {
		return e.errorReceipt(hdr.RequestID, "text", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "text payload is not valid UTF-8",
		})
	}
	if gotSHA := sha256Hex(raw); gotSHA != hdr.SHA256 {
		return e.errorReceipt(hdr.RequestID, "text", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "text payload SHA-256 mismatch",
		})
	}

	// Re-verify foreground unlocked GUI session right before mutating pasteboard.
	if st := e.checkSession(); !st.Available {
		return e.errorReceipt(hdr.RequestID, "text", &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: "foreground unlocked macOS GUI session became unavailable before commit",
			Hint:    st.Hint,
		})
	}

	if _, cleared, err := e.cfg.Backend.WriteText(string(raw)); err != nil {
		return e.errorReceipt(hdr.RequestID, "text", &MacProtocolError{
			Code:             MacErrClipboardWriteFailed,
			Message:          "failed writing text to macOS pasteboard",
			ClipboardCleared: cleared,
			Cause:            err,
		})
	}

	return MacReceipt{
		ProtocolVersion: MacProtocolMajorVersion,
		OK:              true,
		Code:            MacErrOK,
		RequestID:       hdr.RequestID,
		Kind:            "text",
		Count:           1,
		VerifiedBytes:   int64(len(raw)),
		Committed:       true,
	}
}

func (e *macReceiverEngine) commitImage(hdr *MacRequestHeader, br *bufio.Reader) MacReceipt {
	raw := make([]byte, hdr.Size)
	if _, err := io.ReadFull(br, raw); err != nil {
		return e.errorReceipt(hdr.RequestID, "image", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "truncated image payload",
			Cause:   err,
		})
	}
	if err := verifyNoTrailingBytes(br); err != nil {
		return e.errorReceipt(hdr.RequestID, "image", err)
	}
	if gotSHA := sha256Hex(raw); gotSHA != hdr.SHA256 {
		return e.errorReceipt(hdr.RequestID, "image", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "image payload SHA-256 mismatch",
		})
	}
	normPNG, err := NormalizeToPNGWithLimit(raw, e.cfg.Limits.MaxImageBytes)
	if err != nil {
		code := MacErrInvalidFrame
		if errors.Is(err, ErrImageTooLarge) || errors.Is(err, ErrImageDimensions) {
			code = MacErrLimitExceeded
		}
		return e.errorReceipt(hdr.RequestID, "image", &MacProtocolError{
			Code:    code,
			Message: "invalid PNG payload",
			Cause:   err,
		})
	}

	if st := e.checkSession(); !st.Available {
		return e.errorReceipt(hdr.RequestID, "image", &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: "foreground unlocked macOS GUI session became unavailable before commit",
			Hint:    st.Hint,
		})
	}

	if _, cleared, err := e.cfg.Backend.WritePNG(normPNG); err != nil {
		return e.errorReceipt(hdr.RequestID, "image", &MacProtocolError{
			Code:             MacErrClipboardWriteFailed,
			Message:          "failed writing PNG to macOS pasteboard",
			ClipboardCleared: cleared,
			Cause:            err,
		})
	}

	return MacReceipt{
		ProtocolVersion: MacProtocolMajorVersion,
		OK:              true,
		Code:            MacErrOK,
		RequestID:       hdr.RequestID,
		Kind:            "image",
		Count:           1,
		VerifiedBytes:   int64(len(raw)),
		Committed:       true,
	}
}

func (e *macReceiverEngine) commitFiles(hdr *MacRequestHeader, br *bufio.Reader) MacReceipt {
	expectedDigest := manifestDigest(hdr.Files)
	batchID := hdr.BatchID

	// Validate batch_id binding when provided from prepare; otherwise generate a fresh receiver-owned ID.
	if batchID != "" {
		if !isMacInboxBatchID(batchID) || !e.consumePreparedBatch(batchID, hdr.RequestID, os.Geteuid(), expectedDigest) {
			return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: "batch_id is invalid, expired, or does not match request/manifest/user",
			})
		}
	} else {
		var err error
		batchID, err = newMacRandomID()
		if err != nil {
			return e.errorReceipt(hdr.RequestID, "files", err)
		}
	}

	streamSet := make(map[int]bool, len(hdr.StreamIndices))
	for _, idx := range hdr.StreamIndices {
		streamSet[idx] = true
	}

	var totalBytes int64
	for _, f := range hdr.Files {
		totalBytes += f.Size
	}

	state := e.loadInboxState()
	if err := e.runOpportunisticGC(&state, totalBytes, batchID); err != nil {
		return e.errorReceipt(hdr.RequestID, "files", err)
	}

	batchDir := filepath.Join(e.cfg.InboxDir, batchID)
	if err := os.Mkdir(batchDir, 0700); err != nil {
		return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
			Code:    MacErrInternal,
			Message: "failed to create batch directory",
			Cause:   err,
		})
	}
	cleanupBatch := true
	defer func() {
		if cleanupBatch {
			_ = os.RemoveAll(batchDir)
		}
	}()

	inflightPath := filepath.Join(batchDir, ".inflight")
	_ = os.WriteFile(inflightPath, []byte(fmt.Sprintf("%d\n", e.now().Unix())), 0600)

	// Stage streamed payloads in strictly ascending stream_indices order first so the stream is
	// consumed cleanly without buffering files in memory.
	stagedPaths := make(map[int]string, len(hdr.Files))
	uploadedCount := 0
	reusedCount := 0

	for _, idx := range hdr.StreamIndices {
		item := hdr.Files[idx]
		tmpPath, err := e.writeStreamToTempFile(batchDir, br, item.Size, item.SHA256)
		if err != nil {
			return e.errorReceipt(hdr.RequestID, "files", err)
		}
		stagedPaths[idx] = tmpPath
		uploadedCount++
	}

	if err := verifyNoTrailingBytes(br); err != nil {
		return e.errorReceipt(hdr.RequestID, "files", err)
	}

	// Materialize non-streamed cached items by cloning/copying into isolated temp files in batchDir
	// and verifying full SHA-256 of the isolated copy so Finder edits cannot corrupt later batches.
	for i, item := range hdr.Files {
		if streamSet[i] {
			continue
		}
		if hdr.Force {
			return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
				Code:    MacErrInvalidFrame,
				Message: "force commit requires streaming all files",
			})
		}
		tmpPath, err := e.verifiedCacheEntry(&state, item, batchDir)
		if err != nil {
			return e.errorReceipt(hdr.RequestID, "files", err)
		}
		stagedPaths[i] = tmpPath
		reusedCount++
	}

	// Atomically move each staged temp file to its final collision-safe filename in manifest order.
	usedKeys := make(map[string]struct{}, len(hdr.Files))
	finalPaths := make([]string, len(hdr.Files))
	batchEntries := make([]macInboxFileEntry, len(hdr.Files))
	for i, item := range hdr.Files {
		finalName, finalPath, err := allocateUniqueBatchFilePath(batchDir, item.Name, usedKeys)
		if err != nil {
			return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
				Code:    MacErrInternal,
				Message: "failed allocating destination filename",
				Cause:   err,
			})
		}
		if err := os.Rename(stagedPaths[i], finalPath); err != nil {
			return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
				Code:    MacErrInternal,
				Message: "failed finalizing received file",
				Cause:   err,
			})
		}
		finalPaths[i] = finalPath
		batchEntries[i] = macInboxFileEntry{
			Name:   finalName,
			Size:   item.Size,
			SHA256: item.SHA256,
		}
	}

	// Re-check foreground unlocked session after all bytes are verified and finalized on disk.
	if st := e.checkSession(); !st.Available {
		return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: "foreground unlocked macOS GUI session became unavailable before commit",
			Hint:    st.Hint,
		})
	}

	changeCount, cleared, err := e.cfg.Backend.WriteFiles(finalPaths)
	if err != nil {
		return e.errorReceipt(hdr.RequestID, "files", &MacProtocolError{
			Code:             MacErrClipboardWriteFailed,
			Message:          "failed writing file URLs to macOS pasteboard",
			ClipboardCleared: cleared,
			Cause:            err,
		})
	}

	_ = os.Remove(inflightPath)
	cleanupBatch = false

	state.CurrentBatchID = batchID
	if changeCount > 0 {
		state.CurrentChangeCount = changeCount
		state.HasChangeCount = true
	} else if cc, ok := e.cfg.Backend.CurrentChangeCount(); ok {
		state.CurrentChangeCount = cc
		state.HasChangeCount = true
	} else {
		state.HasChangeCount = false
	}
	state.Batches = append(state.Batches, macInboxBatchRecord{
		BatchID:       batchID,
		CreatedAtUnix: e.now().Unix(),
		TotalBytes:    totalBytes,
		Files:         batchEntries,
	})
	_ = e.saveInboxState(&state)

	return MacReceipt{
		ProtocolVersion: MacProtocolMajorVersion,
		OK:              true,
		Code:            MacErrOK,
		RequestID:       hdr.RequestID,
		Kind:            "files",
		Count:           len(finalPaths),
		VerifiedBytes:   totalBytes,
		Committed:       true,
		BatchID:         batchID,
		ReusedCount:     reusedCount,
		UploadedCount:   uploadedCount,
	}
}

func (e *macReceiverEngine) writeStreamToTempFile(batchDir string, r io.Reader, expectedSize int64, expectedSHA string) (string, error) {
	f, err := os.CreateTemp(batchDir, ".tmp-*")
	if err != nil {
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed creating temp file", Cause: err}
	}
	tmpPath := f.Name()
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(tmpPath)
		}
	}()
	if err := f.Chmod(0600); err != nil {
		_ = f.Close()
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed chmod temp file", Cause: err}
	}
	h := sha256.New()
	mw := io.MultiWriter(f, h)
	written, err := io.CopyN(mw, r, expectedSize)
	closeErr := f.Close()
	if err != nil || written != expectedSize {
		return "", &MacProtocolError{
			Code:    MacErrInvalidFrame,
			Message: "truncated file stream payload",
			Cause:   err,
		}
	}
	if closeErr != nil {
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed closing temp file", Cause: closeErr}
	}
	gotSHA := hex.EncodeToString(h.Sum(nil))
	if gotSHA != expectedSHA {
		return "", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "file payload SHA-256 mismatch",
		}
	}
	keep = true
	return tmpPath, nil
}

func (e *macReceiverEngine) cloneOrCopyVerifiedToTemp(batchDir, srcPath string, expectedSize int64, expectedSHA string) (string, error) {
	// Generate an exclusive temp filename inside batchDir on the same filesystem.
	randID, err := newMacRandomID()
	if err != nil {
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed generating temp name", Cause: err}
	}
	tmpPath := filepath.Join(batchDir, ".tmp-clone-"+randID[:12])
	keep := false
	defer func() {
		if !keep {
			_ = os.Remove(tmpPath)
		}
	}()

	srcFile, srcInfo, err := openOwnedRegularNoFollow(srcPath)
	if err != nil {
		return "", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "failed opening cached file",
			Cause:   err,
		}
	}
	defer srcFile.Close()
	if srcInfo.Size() != expectedSize {
		return "", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "cached file size changed",
		}
	}

	// Fast path on macOS APFS: clonefile(2) creates an independent CoW inode first, then we
	// verify the cloned file's full SHA-256 and exact length (eliminating TOCTOU races).
	if e.cfg.CloneFileFn != nil {
		if cerr := e.cfg.CloneFileFn(srcPath, tmpPath); cerr == nil {
			if fi, err := os.Lstat(tmpPath); err != nil || !fi.Mode().IsRegular() || fi.Size() != expectedSize || os.Chmod(tmpPath, 0600) != nil {
				return "", &MacProtocolError{Code: MacErrIntegrityFailed, Message: "invalid cache clone"}
			}
			if sz, gotSHA, verr := verifyRegularFileSHA256(tmpPath, expectedSize); verr == nil && sz == expectedSize && gotSHA == expectedSHA {
				keep = true
				return tmpPath, nil
			}
			_ = os.Remove(tmpPath)
		}
	}

	// Portable fallback hashes the bytes while copying from the checked descriptor.
	dstFile, err := os.OpenFile(tmpPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed creating temp copy", Cause: err}
	}
	h := sha256.New()
	written, copyErr := io.Copy(io.MultiWriter(dstFile, h), io.LimitReader(srcFile, expectedSize+1))
	closeErr := dstFile.Close()
	if copyErr != nil || closeErr != nil {
		return "", &MacProtocolError{Code: MacErrInternal, Message: "failed copying cached file", Cause: copyErr}
	}
	if written != expectedSize || hex.EncodeToString(h.Sum(nil)) != expectedSHA {
		return "", &MacProtocolError{
			Code:    MacErrIntegrityFailed,
			Message: "cached file integrity verification failed",
		}
	}
	keep = true
	return tmpPath, nil
}

func verifyRegularFileSHA256(filePath string, expectedSize int64) (int64, string, error) {
	f, info, err := openOwnedRegularNoFollow(filePath)
	if err != nil {
		return 0, "", err
	}
	defer f.Close()
	if info.Size() != expectedSize {
		return info.Size(), "", errors.New("size mismatch")
	}
	h := sha256.New()
	n, err := io.Copy(h, io.LimitReader(f, expectedSize+1))
	if err != nil {
		return n, "", err
	}
	return n, hex.EncodeToString(h.Sum(nil)), nil
}

func allocateUniqueBatchFilePath(batchDir, baseName string, usedKeys map[string]struct{}) (string, string, error) {
	candidate := baseName
	for attempt := 1; attempt <= 1000; attempt++ {
		if attempt > 1 {
			candidate = appendMacNameSuffix(baseName, attempt)
		}
		key := macFilenameCollisionKey(candidate)
		if _, exists := usedKeys[key]; exists {
			continue
		}
		fullPath := filepath.Join(batchDir, candidate)
		// Also probe with O_CREATE|O_EXCL to guarantee filesystem-level collision safety
		// on case-insensitive / normalization-insensitive APFS volumes.
		probe, err := os.OpenFile(fullPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err != nil {
			if os.IsExist(err) {
				usedKeys[key] = struct{}{}
				continue
			}
			return "", "", err
		}
		_ = probe.Close()
		usedKeys[key] = struct{}{}
		return candidate, fullPath, nil
	}
	return "", "", errors.New("too many filename collisions in batch")
}

// Only receiver-generated, lowercase hex IDs may become paths, including
// when loading stale or malformed metadata from disk.
func isMacInboxBatchID(id string) bool {
	if len(id) != 32 {
		return false
	}
	for _, c := range id {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {
			return false
		}
	}
	return true
}

// Prepare checks the source. Commit checks the isolated copy instead, so a
// cache hit needs only one full read per phase, even on the copy fallback.
func (e *macReceiverEngine) verifiedCacheEntry(state *macInboxState, item MacFileManifestItem, dstDir string) (string, error) {
	for i := len(state.Batches) - 1; i >= 0; i-- {
		b := state.Batches[i]
		if !isMacInboxBatchID(b.BatchID) {
			continue
		}
		for _, fe := range b.Files {
			if fe.Size != item.Size || fe.SHA256 != item.SHA256 || !filepath.IsLocal(fe.Name) || filepath.Base(fe.Name) != fe.Name || fe.Name == "." {
				continue
			}
			dir := filepath.Join(e.cfg.InboxDir, b.BatchID)
			if info, err := os.Lstat(dir); err != nil || !info.IsDir() || checkPathOwnedByCurrentUser(info) != nil {
				continue
			}
			candidate := filepath.Join(dir, fe.Name)
			if dstDir == "" {
				if size, sha, err := verifyRegularFileSHA256(candidate, item.Size); err == nil && size == item.Size && sha == item.SHA256 {
					return candidate, nil
				}
				continue
			}
			path, err := e.cloneOrCopyVerifiedToTemp(dstDir, candidate, item.Size, item.SHA256)
			if err == nil {
				return path, nil
			}
			var pe *MacProtocolError
			if !errors.As(err, &pe) || pe.Code != MacErrIntegrityFailed {
				return "", err
			}
		}
	}
	return "", &MacProtocolError{Code: MacErrIntegrityFailed, Message: fmt.Sprintf("cached file missing or modified for index %d", item.Index)}
}

func (e *macReceiverEngine) runOpportunisticGC(state *macInboxState, neededBytes int64, inFlightBatchID string) error {
	now := e.now()
	cutoff := now.Add(-e.cfg.Retention).Unix()

	// Determine whether current_batch_id can be confirmed unreferenced.
	// Per spec: protect current active batch & in-flight batches; if cannot confirm, retain most recent successful batch.
	protected := make(map[string]bool)
	if inFlightBatchID != "" {
		protected[inFlightBatchID] = true
	}
	if state.CurrentBatchID != "" {
		// Always protect CurrentBatchID unless we can positively verify pasteboard changed AND it is expired?
		// Better: if changeCount is unavailable or unchanged, definitely protect. Even when changeCount changed,
		// retain CurrentBatchID until expired or strictly needed by quota, and NEVER evict while changeCount is unknown/unchanged.
		canConfirmUnreferenced := false
		if e.cfg.Backend != nil && state.HasChangeCount {
			if curCC, ok := e.cfg.Backend.CurrentChangeCount(); ok && curCC != state.CurrentChangeCount {
				canConfirmUnreferenced = true
			}
		}
		if !canConfirmUnreferenced {
			protected[state.CurrentBatchID] = true
		}
	}

	// Scan inbox directory for live .inflight markers and orphan directories.
	entries, err := os.ReadDir(e.cfg.InboxDir)
	if err == nil {
		tracked := make(map[string]bool, len(state.Batches))
		for _, b := range state.Batches {
			tracked[b.BatchID] = true
		}
		for _, ent := range entries {
			name := ent.Name()
			if !isMacInboxBatchID(name) || !ent.IsDir() || protected[name] {
				continue
			}
			dirPath := filepath.Join(e.cfg.InboxDir, name)
			inflightFile := filepath.Join(dirPath, ".inflight")
			if tracked[name] {
				continue
			}
			if fi, serr := os.Lstat(inflightFile); serr == nil {
				if now.Sub(fi.ModTime()) < MacInFlightStaleTTL {
					protected[name] = true
					continue
				}
				// Stale abandoned in-flight batch directory -> reclaim immediately.
				_ = os.RemoveAll(dirPath)
				continue
			}
			if fi, serr := ent.Info(); serr == nil && now.Sub(fi.ModTime()) > e.cfg.Retention {
				_ = os.RemoveAll(dirPath)
			}
		}
	}

	// Prune records whose directories no longer exist, and remove expired non-protected batches.
	kept := make([]macInboxBatchRecord, 0, len(state.Batches))
	for _, b := range state.Batches {
		if !isMacInboxBatchID(b.BatchID) {
			continue
		}
		dirPath := filepath.Join(e.cfg.InboxDir, b.BatchID)
		if _, serr := os.Stat(dirPath); os.IsNotExist(serr) {
			if state.CurrentBatchID == b.BatchID {
				state.CurrentBatchID = ""
			}
			continue
		}
		if !protected[b.BatchID] && b.CreatedAtUnix < cutoff {
			if err := os.RemoveAll(dirPath); err != nil {
				kept = append(kept, b)
				continue
			}
			if state.CurrentBatchID == b.BatchID {
				state.CurrentBatchID = ""
			}
			continue
		}
		kept = append(kept, b)
	}

	calcTotal := func(batches []macInboxBatchRecord) int64 {
		var sum int64
		for _, b := range batches {
			sum += b.TotalBytes
		}
		return sum
	}

	// Sort oldest-first for deterministic FIFO eviction if over quota.
	sort.SliceStable(kept, func(i, j int) bool {
		return kept[i].CreatedAtUnix < kept[j].CreatedAtUnix
	})

	total := calcTotal(kept)
	if total+neededBytes > e.cfg.QuotaBytes {
		remaining := make([]macInboxBatchRecord, 0, len(kept))
		for _, b := range kept {
			if total+neededBytes > e.cfg.QuotaBytes && !protected[b.BatchID] {
				if err := os.RemoveAll(filepath.Join(e.cfg.InboxDir, b.BatchID)); err != nil {
					remaining = append(remaining, b)
					continue
				}
				total -= b.TotalBytes
				if state.CurrentBatchID == b.BatchID {
					state.CurrentBatchID = ""
				}
				continue
			}
			remaining = append(remaining, b)
		}
		kept = remaining
	}

	state.Batches = kept
	if total+neededBytes > e.cfg.QuotaBytes {
		return &MacProtocolError{
			Code:    MacErrQuotaExceeded,
			Message: fmt.Sprintf("inbox quota exceeded (%d + %d > %d bytes)", total, neededBytes, e.cfg.QuotaBytes),
			Hint:    "wait for older batches to expire or clean unused batches in ~/Library/Application Support/cac-clip/inbox",
		}
	}
	return nil
}

func (e *macReceiverEngine) tryAcquireCommitLock() (func(), error) {
	if !e.commitMu.TryLock() {
		return nil, &MacProtocolError{
			Code:    MacErrBusy,
			Message: "another clipboard commit is already in progress for this user",
		}
	}
	unlockFile, err := tryFlockExclusiveNonBlock(e.lockPath())
	if err != nil {
		e.commitMu.Unlock()
		return nil, err
	}
	return func() {
		unlockFile()
		e.commitMu.Unlock()
	}, nil
}

func (e *macReceiverEngine) loadInboxState() macInboxState {
	raw, err := readFileBounded(e.statePath(), 4*1024*1024)
	if err != nil || len(raw) == 0 {
		return macInboxState{}
	}
	var st macInboxState
	if err := json.Unmarshal(raw, &st); err != nil {
		return macInboxState{}
	}
	return st
}

func (e *macReceiverEngine) saveInboxState(st *macInboxState) error {
	return writeJSONAtomic0600(e.statePath(), st)
}

func (e *macReceiverEngine) loadPreparedBatches() []macPreparedBatch {
	raw, err := readFileBounded(e.preparedPath(), 512*1024)
	if err != nil || len(raw) == 0 {
		return nil
	}
	var list []macPreparedBatch
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil
	}
	cutoff := e.now().Add(-MacPreparedBatchTTL).Unix()
	out := list[:0]
	for _, item := range list {
		if item.CreatedAtUnix >= cutoff {
			out = append(out, item)
		}
	}
	if len(out) > 64 {
		out = out[len(out)-64:]
	}
	return out
}

func (e *macReceiverEngine) savePreparedBatches(list []macPreparedBatch) error {
	if len(list) > 64 {
		list = list[len(list)-64:]
	}
	return writeJSONAtomic0600(e.preparedPath(), list)
}

func (e *macReceiverEngine) consumePreparedBatch(batchID, requestID string, uid int, manifestSHA string) bool {
	list := e.loadPreparedBatches()
	found := false
	remaining := make([]macPreparedBatch, 0, len(list))
	for _, item := range list {
		if !found && item.BatchID == batchID && item.RequestID == requestID && item.UID == uid && item.ManifestSHA256 == manifestSHA {
			found = true
			continue
		}
		remaining = append(remaining, item)
	}
	return found && e.savePreparedBatches(remaining) == nil
}

func (e *macReceiverEngine) loadRecentRequests() []macRecentRequest {
	raw, err := readFileBounded(e.recentPath(), 512*1024)
	if err != nil || len(raw) == 0 {
		return nil
	}
	var list []macRecentRequest
	if err := json.Unmarshal(raw, &list); err != nil {
		return nil
	}
	cutoff := e.now().Add(-MacRecentRequestTTL).Unix()
	out := list[:0]
	for _, item := range list {
		if item.CreatedAtUnix >= cutoff {
			out = append(out, item)
		}
	}
	if len(out) > 64 {
		out = out[len(out)-64:]
	}
	return out
}

func (e *macReceiverEngine) lookupRecentRequest(reqID string) (macRecentRequest, bool) {
	for _, item := range e.loadRecentRequests() {
		if item.RequestID == reqID {
			return item, true
		}
	}
	return macRecentRequest{}, false
}

func (e *macReceiverEngine) recordRecentRequest(rec macRecentRequest) {
	list := e.loadRecentRequests()
	for i := range list {
		if list[i].RequestID == rec.RequestID {
			list[i] = rec
			_ = writeJSONAtomic0600(e.recentPath(), list)
			return
		}
	}
	list = append(list, rec)
	if len(list) > 64 {
		list = list[len(list)-64:]
	}
	_ = writeJSONAtomic0600(e.recentPath(), list)
}

func writeJSONAtomic0600(dstPath string, v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	dir := filepath.Dir(dstPath)
	tmp, err := os.CreateTemp(dir, ".meta-*.tmp")
	if err != nil {
		return err
	}
	tmpName := tmp.Name()
	cleanup := true
	defer func() {
		if cleanup {
			_ = os.Remove(tmpName)
		}
	}()
	if err := tmp.Chmod(0600); err != nil {
		_ = tmp.Close()
		return err
	}
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return err
	}
	if err := tmp.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpName, dstPath); err != nil {
		return err
	}
	cleanup = false
	return nil
}

// serveMacReceiverSocket runs the Path B user-level Unix domain socket receiver.
// Parent directory is 0700, socket is 0600, and every connection verifies peer UID == euid.
func serveMacReceiverSocket(ctx context.Context, sockPath string, engine *macReceiverEngine) error {
	if runtime.GOOS == "windows" {
		return errors.New("Unix domain socket receiver unsupported on Windows")
	}
	dir := filepath.Dir(sockPath)
	if err := os.MkdirAll(dir, 0700); err != nil {
		return fmt.Errorf("create receiver socket dir: %w", err)
	}
	if err := os.Chmod(dir, 0700); err != nil {
		return fmt.Errorf("chmod receiver socket dir: %w", err)
	}

	var (
		ln        net.Listener
		ownedInfo os.FileInfo
	)
	if err := withTriggerSocketLock(sockPath, func() error {
		if info, lerr := os.Lstat(sockPath); lerr == nil {
			if info.Mode()&os.ModeSocket == 0 {
				return fmt.Errorf("refusing to remove non-socket path %s", sockPath)
			}
			// Probe whether an agent is already listening.
			if conn, derr := net.DialTimeout("unix", sockPath, 500*time.Millisecond); derr == nil {
				_ = conn.Close()
				return fmt.Errorf("receiver socket %s is already active", sockPath)
			} else if !errors.Is(derr, syscall.ECONNREFUSED) && !errors.Is(derr, syscall.ENOENT) {
				return fmt.Errorf("probe receiver socket %s: %w", sockPath, derr)
			}
			if rerr := os.Remove(sockPath); rerr != nil {
				return fmt.Errorf("remove stale receiver socket %s: %w", sockPath, rerr)
			}
		} else if !os.IsNotExist(lerr) {
			return fmt.Errorf("stat receiver socket %s: %w", sockPath, lerr)
		}

		listener, lerr := net.Listen("unix", sockPath)
		if lerr != nil {
			return fmt.Errorf("listen receiver socket %s: %w", sockPath, lerr)
		}
		if uln, ok := listener.(*net.UnixListener); ok {
			uln.SetUnlinkOnClose(false)
		}
		if cerr := os.Chmod(sockPath, 0600); cerr != nil {
			_ = listener.Close()
			_ = os.Remove(sockPath)
			return fmt.Errorf("chmod receiver socket %s: %w", sockPath, cerr)
		}
		fi, serr := os.Lstat(sockPath)
		if serr != nil {
			_ = listener.Close()
			_ = os.Remove(sockPath)
			return fmt.Errorf("stat receiver socket %s: %w", sockPath, serr)
		}
		ln = listener
		ownedInfo = fi
		return nil
	}); err != nil {
		return err
	}

	defer func() {
		_ = ln.Close()
		_ = withTriggerSocketLock(sockPath, func() error {
			if curInfo, serr := os.Lstat(sockPath); serr == nil && ownedInfo != nil && os.SameFile(ownedInfo, curInfo) {
				_ = os.Remove(sockPath)
			}
			return nil
		})
	}()

	go func() {
		<-ctx.Done()
		_ = ln.Close()
	}()

	sem := make(chan struct{}, MaxConcurrentIPCConns)
	var activeWG sync.WaitGroup
	defer activeWG.Wait()

	for {
		conn, err := ln.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return err
		}
		select {
		case sem <- struct{}{}:
			activeWG.Add(1)
			go func(c net.Conn) {
				defer func() {
					_ = c.Close()
					<-sem
					activeWG.Done()
				}()
				if perr := verifyUnixPeerUID(c); perr != nil {
					_ = writeMacFrameHeader(c, engine.errorReceipt("", "", &MacProtocolError{
						Code:    MacErrSessionUnavailable,
						Message: "unauthorized receiver socket peer UID",
					}), MaxMacReceiptBytes)
					return
				}
				_ = c.SetDeadline(time.Now().Add(200 * time.Second))
				_ = engine.HandleStream(c, c)
			}(conn)
		default:
			_ = conn.SetDeadline(time.Now().Add(2 * time.Second))
			_ = writeMacFrameHeader(conn, engine.errorReceipt("", "", &MacProtocolError{
				Code:    MacErrBusy,
				Message: "too many concurrent receiver socket connections",
			}), MaxMacReceiptBytes)
			_ = conn.Close()
		}
	}
}

// forwardMacStreamToSocket attempts to forward one framed request from stdin to a live Path B
// user-level LaunchAgent Unix socket. Returns (forwarded=true, err) if the socket was active.
func forwardMacStreamToSocket(sockPath string, r io.Reader, w io.Writer) (bool, error) {
	if sockPath == "" || runtime.GOOS == "windows" {
		return false, nil
	}
	info, err := os.Lstat(sockPath)
	if err != nil {
		return false, nil
	}
	if info.Mode()&os.ModeSocket == 0 {
		return false, nil
	}
	if err := checkPathOwnedByCurrentUser(info); err != nil {
		return false, nil
	}
	conn, err := net.DialTimeout("unix", sockPath, 800*time.Millisecond)
	if err != nil {
		return false, nil
	}
	defer conn.Close()

	if err := verifyUnixPeerUID(conn); err != nil {
		return true, err
	}
	_ = conn.SetDeadline(time.Now().Add(200 * time.Second))

	const maxForwardBytes = int64(4 + MaxMacHeaderBytes + MaxTotalFileSyncBytes + 64)
	if _, err := io.Copy(conn, io.LimitReader(r, maxForwardBytes)); err != nil {
		return true, err
	}
	if uc, ok := conn.(*net.UnixConn); ok {
		_ = uc.CloseWrite()
	}
	// Bound receipt forwarding to 4 + MaxMacReceiptBytes.
	respBytes, err := readAllBounded(conn, int64(4+MaxMacReceiptBytes))
	if err != nil {
		return true, err
	}
	if _, err := w.Write(respBytes); err != nil {
		return true, err
	}
	return true, nil
}
