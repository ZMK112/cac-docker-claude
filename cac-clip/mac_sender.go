package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"slices"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"golang.org/x/crypto/ssh"
)

const systemSSHCapabilityTTL = 60 * time.Second

// AdaptiveSSHSender routes SSH clipboard operations to either the existing Linux X11
// transport or the remote macOS framed receiver protocol after connection-scoped OS
// detection and capability verification.
type AdaptiveSSHSender struct {
	base Sender
	raw  RawSSHExecutor
	cfg  SSHConfig

	mu           sync.Mutex
	cachedValid  bool
	cachedConnID uint64
	cachedAt     time.Time
	cachedInfo   TargetInfo
}

func NewAdaptiveSSHSender(base Sender, raw RawSSHExecutor, cfg SSHConfig) *AdaptiveSSHSender {
	if cfg.TargetOS == "" {
		cfg.TargetOS = TargetOSAuto
	}
	return &AdaptiveSSHSender{
		base: base,
		raw:  raw,
		cfg:  cfg,
	}
}

func (s *AdaptiveSSHSender) Name() string {
	return s.base.Name()
}

func (s *AdaptiveSSHSender) ConfiguredTargetOS() TargetOS {
	return s.cfg.TargetOS
}

func (s *AdaptiveSSHSender) Close() error {
	s.invalidateCapabilities()
	return s.base.Close()
}

func (s *AdaptiveSSHSender) invalidateCapabilities() {
	s.mu.Lock()
	s.cachedValid = false
	s.cachedConnID = 0
	s.cachedInfo = TargetInfo{}
	s.mu.Unlock()
}

func (s *AdaptiveSSHSender) getCachedTarget() (TargetInfo, bool) {
	curConn := s.raw.CurrentConnID()
	s.mu.Lock()
	defer s.mu.Unlock()
	if !s.cachedValid || curConn == 0 || s.cachedConnID != curConn {
		return TargetInfo{}, false
	}
	if s.cfg.UseSystemSSH && time.Since(s.cachedAt) > systemSSHCapabilityTTL {
		return TargetInfo{}, false
	}
	return s.cachedInfo, true
}

func (s *AdaptiveSSHSender) setCachedTarget(connID uint64, info TargetInfo) {
	if connID == 0 {
		return
	}
	s.mu.Lock()
	s.cachedValid = true
	s.cachedConnID = connID
	s.cachedAt = time.Now()
	s.cachedInfo = info
	s.mu.Unlock()
}

func (s *AdaptiveSSHSender) clientLimits() MacLimits {
	lim := DefaultMacLimits()
	if s.cfg.MaxTextBytes > 0 {
		lim.MaxTextBytes = effectiveMaxTextBytes(s.cfg.MaxTextBytes)
	}
	if s.cfg.MaxBytes > 0 {
		lim.MaxImageBytes = effectiveMaxPNGBytes(s.cfg.MaxBytes)
	}
	if s.cfg.MaxFileBytes > 0 {
		lim.MaxFileBytes = effectiveMaxFileBytes(s.cfg.MaxFileBytes)
	}
	return lim
}

func parseRemoteUnameOutput(raw []byte) (TargetOS, string, error) {
	if !utf8.Valid(raw) {
		return "", "", errors.New("remote 'uname -s' returned invalid UTF-8 output")
	}
	trimmed := strings.TrimRight(string(raw), "\r\n")
	if trimmed == "" {
		return "", "", errors.New("remote 'uname -s' returned empty output")
	}
	if strings.ContainsAny(trimmed, "\r\n\t ") {
		return "", "", fmt.Errorf("anomalous remote 'uname -s' output %q (expected single OS token; check shell startup output or pass --target-os linux/macos)", sanitizeDiagnosticText(trimmed, 80))
	}
	switch trimmed {
	case "Linux":
		return TargetOSLinux, "linux", nil
	case "Darwin":
		return TargetOSMacOS, "darwin", nil
	default:
		return "", trimmed, fmt.Errorf("unsupported remote operating system %q (supported: Linux, Darwin)", sanitizeDiagnosticText(trimmed, 64))
	}
}

func (s *AdaptiveSSHSender) detectRemoteOS(ctx context.Context) (TargetOS, uint64, error) {
	res, err := s.raw.ExecRawCommand(ctx, MacRemoteDetectOSCmd, nil, 128, 1024, true, 15*time.Second)
	if err != nil {
		msg := sanitizeDiagnosticText(string(res.Stderr), 200)
		if msg != "" {
			return "", 0, fmt.Errorf("detect remote OS via 'uname -s': %w (%s)", err, msg)
		}
		return "", 0, fmt.Errorf("detect remote OS via 'uname -s': %w", err)
	}
	detected, _, err := parseRemoteUnameOutput(res.Stdout)
	if err != nil {
		return "", 0, err
	}
	return detected, res.ConnID, nil
}

func isMissingReceiverError(err error, stderr []byte) bool {
	var sshExit *ssh.ExitError
	if errors.As(err, &sshExit) && sshExit.ExitStatus() == 127 {
		return true
	}
	var execExit *exec.ExitError
	if errors.As(err, &execExit) && execExit.ExitCode() == 127 {
		return true
	}
	low := strings.ToLower(string(stderr))
	return strings.Contains(low, "no such file or directory") ||
		strings.Contains(low, "not found") ||
		strings.Contains(low, "cannot execute")
}

func isRemoteExitError(err error) (int, bool) {
	var sshExit *ssh.ExitError
	if errors.As(err, &sshExit) {
		return sshExit.ExitStatus(), true
	}
	var execExit *exec.ExitError
	if errors.As(err, &execExit) {
		return execExit.ExitCode(), true
	}
	return 0, false
}

func isTransportDropOnCommit(stage sshExecStage, err error) bool {
	if err == nil {
		return false
	}
	if stage != sshStageRemoteRunning {
		return false
	}
	if code, ok := isRemoteExitError(err); ok {
		// OpenSSH exits 255 for transport disconnects / broken pipes.
		return code == 255
	}
	return true
}

func (s *AdaptiveSSHSender) execMacRequest(
	ctx context.Context,
	hdr MacRequestHeader,
	payloadFactory func() io.Reader,
	allowRetry bool,
	isCommit bool,
	timeout time.Duration,
) (MacReceipt, uint64, error) {
	hdrBytes, err := encodeMacFrameHeader(hdr, MaxMacHeaderBytes)
	if err != nil {
		return MacReceipt{}, 0, err
	}
	stdinFactory := func() io.Reader {
		if payloadFactory == nil {
			return bytes.NewReader(hdrBytes)
		}
		p := payloadFactory()
		if p == nil {
			return bytes.NewReader(hdrBytes)
		}
		return io.MultiReader(bytes.NewReader(hdrBytes), p)
	}

	res, err := s.raw.ExecRawCommand(
		ctx,
		MacRemoteReceiveCmd,
		stdinFactory,
		4+MaxMacReceiptBytes,
		MaxMacDiagStderrBytes,
		allowRetry,
		timeout,
	)
	if err != nil {
		if isMissingReceiverError(err, res.Stderr) {
			return MacReceipt{}, res.ConnID, &MacProtocolError{
				Code:    MacErrSessionUnavailable,
				Message: "remote macOS receiver binary not found at ~/.cac/bin/cac-clip",
				Hint:    "install the verified Darwin cac-clip binary into ~/.cac/bin/cac-clip on the remote Mac",
				Cause:   err,
			}
		}
		if isCommit && isTransportDropOnCommit(res.Stage, err) {
			s.invalidateCapabilities()
			return MacReceipt{}, res.ConnID, &MacProtocolError{
				Code:    MacErrResultUnknown,
				Message: "connection interrupted after commit started before receiving confirmation receipt (auto-retry disabled to protect remote clipboard)",
				Cause:   err,
			}
		}
		// Some failures still write a structured receipt before exiting non-zero; parse if valid.
		if len(res.Stdout) >= 4 {
			if rec, perr := readMacReceiptBytes(res.Stdout); perr == nil && rec.Code != "" && !rec.OK {
				return rec, res.ConnID, receiptToError(rec)
			}
		}
		diag := sanitizeDiagnosticText(string(res.Stderr), 200)
		if diag != "" {
			return MacReceipt{}, res.ConnID, fmt.Errorf("remote macOS receiver failed: %w (%s)", err, diag)
		}
		return MacReceipt{}, res.ConnID, fmt.Errorf("remote macOS receiver failed: %w", err)
	}

	receipt, perr := readMacReceiptBytes(res.Stdout)
	if perr != nil {
		if isCommit {
			return MacReceipt{}, res.ConnID, &MacProtocolError{
				Code:    MacErrResultUnknown,
				Message: "invalid or truncated receipt after commit",
				Cause:   perr,
			}
		}
		return MacReceipt{}, res.ConnID, perr
	}
	if receipt.ProtocolVersion != MacProtocolMajorVersion {
		return receipt, res.ConnID, &MacProtocolError{
			Code:    MacErrVersionMismatch,
			Message: fmt.Sprintf("macOS receiver protocol version %d does not match sender version %d", receipt.ProtocolVersion, MacProtocolMajorVersion),
			Hint:    "upgrade cac-clip on both sender and remote Mac",
		}
	}
	return receipt, res.ConnID, nil
}

func receiptToError(r MacReceipt) error {
	code := r.Code
	if code == "" {
		code = MacErrInternal
	}
	msg := r.Message
	if msg == "" {
		msg = "remote macOS receiver rejected request"
	}
	return &MacProtocolError{
		Code:             code,
		Message:          msg,
		Hint:             r.Hint,
		ClipboardCleared: r.ClipboardCleared,
	}
}

func (s *AdaptiveSSHSender) probeMacHello(ctx context.Context) (TargetInfo, uint64, error) {
	hdr := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "hello",
		ClientVersion:   Version,
	}
	receipt, connID, err := s.execMacRequest(ctx, hdr, nil, true, false, 15*time.Second)
	if err != nil {
		return TargetInfo{}, connID, err
	}
	if !receipt.OK {
		return TargetInfo{}, connID, receiptToError(receipt)
	}
	if receipt.Platform != "darwin" {
		return TargetInfo{}, connID, fmt.Errorf("remote receiver reported platform %q (expected darwin)", sanitizeDiagnosticText(receipt.Platform, 32))
	}
	info := TargetInfo{
		TargetOS:       TargetOSMacOS,
		Platform:       receipt.Platform,
		Arch:           receipt.Arch,
		ReceiverVer:    receipt.ReceiverVersion,
		SessionState:   receipt.SessionState,
		SessionPath:    receipt.SessionPath,
		SessionHint:    receipt.Hint,
		SupportedKinds: append([]string(nil), receipt.SupportedKinds...),
		Limits:         EffectiveMacLimits(s.clientLimits(), receipt.Limits),
	}
	if receipt.SessionState != "available" {
		return info, connID, &MacProtocolError{
			Code:    MacErrSessionUnavailable,
			Message: fmt.Sprintf("remote macOS GUI session unavailable (%s)", sanitizeDiagnosticText(receipt.Message, 80)),
			Hint:    receipt.Hint,
		}
	}
	return info, connID, nil
}

// CheckTarget probes the remote OS, validates explicit --target-os matching, and checks
// either the Linux X11 display or the macOS receiver version, session, and limits.
func (s *AdaptiveSSHSender) CheckTarget(ctx context.Context) (TargetInfo, error) {
	detected, connID, err := s.detectRemoteOS(ctx)
	if err != nil {
		s.invalidateCapabilities()
		return TargetInfo{}, err
	}
	if s.cfg.TargetOS == TargetOSMacOS && detected != TargetOSMacOS {
		s.invalidateCapabilities()
		return TargetInfo{}, fmt.Errorf("target OS mismatch: requested --target-os macos, but remote host reported %s (check SSH host/port; connect to the Mac host rather than a Linux container port)", detected)
	}
	if s.cfg.TargetOS == TargetOSLinux && detected != TargetOSLinux {
		s.invalidateCapabilities()
		return TargetInfo{}, fmt.Errorf("target OS mismatch: requested --target-os linux, but remote host reported %s", detected)
	}

	if detected == TargetOSLinux {
		disp, err := s.base.Check(ctx)
		if err != nil {
			s.invalidateCapabilities()
			return TargetInfo{}, err
		}
		info := TargetInfo{
			TargetOS: TargetOSLinux,
			Platform: "linux",
			Display:  disp,
		}
		s.setCachedTarget(s.raw.CurrentConnID(), info)
		return info, nil
	}

	info, helloConnID, err := s.probeMacHello(ctx)
	if helloConnID != 0 {
		connID = helloConnID
	}
	if err != nil {
		// Return populated TargetInfo alongside session unavailability error so `check` can report diagnostics.
		return info, err
	}
	s.setCachedTarget(connID, info)
	return info, nil
}

// EnsureTargetResolved returns cached connection-scoped capabilities or re-verifies on reconnect.
func (s *AdaptiveSSHSender) EnsureTargetResolved(ctx context.Context) (TargetInfo, error) {
	if info, ok := s.getCachedTarget(); ok {
		return info, nil
	}
	return s.CheckTarget(ctx)
}

// Check implements Sender.Check for compatibility with existing callers.
func (s *AdaptiveSSHSender) Check(ctx context.Context) (string, error) {
	info, err := s.CheckTarget(ctx)
	if err != nil {
		return "", err
	}
	if info.TargetOS == TargetOSMacOS {
		return "macos:" + info.SessionPath, nil
	}
	return info.Display, nil
}

func (s *AdaptiveSSHSender) requireMacTarget(ctx context.Context) (TargetInfo, error) {
	info, err := s.EnsureTargetResolved(ctx)
	if err != nil {
		return TargetInfo{}, err
	}
	if info.TargetOS != TargetOSMacOS {
		return TargetInfo{}, fmt.Errorf("macOS clipboard operation refused on %s target", info.TargetOS)
	}
	return info, nil
}

func (s *AdaptiveSSHSender) requireLinuxTarget(ctx context.Context) error {
	info, err := s.EnsureTargetResolved(ctx)
	if err != nil {
		return err
	}
	if info.TargetOS != TargetOSLinux {
		return fmt.Errorf("Linux X11 operation refused on %s target", info.TargetOS)
	}
	return nil
}

func (s *AdaptiveSSHSender) PushText(ctx context.Context, text string) (MacReceipt, error) {
	info, err := s.requireMacTarget(ctx)
	if err != nil {
		return MacReceipt{}, err
	}
	if !slices.Contains(info.SupportedKinds, "text") {
		return MacReceipt{}, &MacProtocolError{Code: MacErrUnsupportedKind, Message: "remote macOS receiver does not advertise text support"}
	}
	if len(text) == 0 {
		return MacReceipt{}, ErrNoImage
	}
	if !utf8.ValidString(text) {
		return MacReceipt{}, &MacProtocolError{Code: MacErrInvalidFrame, Message: "plain text is not valid UTF-8"}
	}
	if len(text) > info.Limits.MaxTextBytes {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrLimitExceeded,
			Message: fmt.Sprintf("text size %d exceeds effective limit %d bytes", len(text), info.Limits.MaxTextBytes),
		}
	}

	reqID, err := newMacRandomID()
	if err != nil {
		return MacReceipt{}, err
	}
	raw := []byte(text)
	hdr := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "commit",
		RequestID:       reqID,
		Kind:            "text",
		Size:            int64(len(raw)),
		SHA256:          sha256Hex(raw),
	}
	receipt, _, err := s.execMacRequest(ctx, hdr, func() io.Reader {
		return bytes.NewReader(raw)
	}, false, true, 30*time.Second)
	if err != nil {
		return MacReceipt{}, err
	}
	if err := verifyCommitReceipt(receipt, reqID, "text", 1, int64(len(raw))); err != nil {
		return receipt, err
	}
	return receipt, nil
}

func (s *AdaptiveSSHSender) PushMacPNG(ctx context.Context, pngData []byte, expectedSHA string) (MacReceipt, error) {
	info, err := s.requireMacTarget(ctx)
	if err != nil {
		return MacReceipt{}, err
	}
	if !slices.Contains(info.SupportedKinds, "image") {
		return MacReceipt{}, &MacProtocolError{Code: MacErrUnsupportedKind, Message: "remote macOS receiver does not advertise image support"}
	}
	if len(pngData) == 0 {
		return MacReceipt{}, ErrNoImage
	}
	if len(pngData) > info.Limits.MaxImageBytes {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrLimitExceeded,
			Message: fmt.Sprintf("PNG size %d exceeds effective limit %d bytes", len(pngData), info.Limits.MaxImageBytes),
		}
	}
	sha := strings.ToLower(strings.TrimSpace(expectedSHA))
	if !validSHA256Re.MatchString(sha) {
		sha = sha256Hex(pngData)
	}
	reqID, err := newMacRandomID()
	if err != nil {
		return MacReceipt{}, err
	}
	hdr := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "commit",
		RequestID:       reqID,
		Kind:            "image",
		Mime:            "image/png",
		Size:            int64(len(pngData)),
		SHA256:          sha,
	}
	receipt, _, err := s.execMacRequest(ctx, hdr, func() io.Reader {
		return bytes.NewReader(pngData)
	}, false, true, 30*time.Second)
	if err != nil {
		return MacReceipt{}, err
	}
	if err := verifyCommitReceipt(receipt, reqID, "image", 1, int64(len(pngData))); err != nil {
		return receipt, err
	}
	return receipt, nil
}

func (s *AdaptiveSSHSender) PushMacFiles(ctx context.Context, files []PreparedFile, maxFileBytes int64, force bool) (MacReceipt, error) {
	info, err := s.requireMacTarget(ctx)
	if err != nil {
		return MacReceipt{}, err
	}
	if !slices.Contains(info.SupportedKinds, "files") {
		return MacReceipt{}, &MacProtocolError{Code: MacErrUnsupportedKind, Message: "remote macOS receiver does not advertise files support"}
	}
	if len(files) == 0 {
		return MacReceipt{}, ErrNoImage
	}
	effLimits := info.Limits
	if maxFileBytes > 0 && maxFileBytes < effLimits.MaxFileBytes {
		effLimits.MaxFileBytes = maxFileBytes
	}
	if len(files) > effLimits.MaxFiles {
		return MacReceipt{}, &MacProtocolError{
			Code:    MacErrLimitExceeded,
			Message: fmt.Sprintf("file count %d exceeds effective limit %d", len(files), effLimits.MaxFiles),
		}
	}

	manifest := make([]MacFileManifestItem, len(files))
	var totalBytes int64
	for i, f := range files {
		cleanName, serr := sanitizeMacFilename(f.Name)
		if serr != nil {
			return MacReceipt{}, serr
		}
		if f.Size < 0 || f.Size > effLimits.MaxFileBytes {
			return MacReceipt{}, &MacProtocolError{
				Code:    MacErrLimitExceeded,
				Message: fmt.Sprintf("file %d size %d exceeds effective limit %d bytes", i, f.Size, effLimits.MaxFileBytes),
			}
		}
		if f.Size > effLimits.MaxTotalFileBytes-totalBytes {
			return MacReceipt{}, &MacProtocolError{
				Code:    MacErrLimitExceeded,
				Message: fmt.Sprintf("total batch size exceeds effective limit %d bytes", effLimits.MaxTotalFileBytes),
			}
		}
		totalBytes += f.Size
		normSHA := strings.ToLower(strings.TrimSpace(f.SHA256))
		if !validSHA256Re.MatchString(normSHA) {
			return MacReceipt{}, &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid local file SHA-256"}
		}
		manifest[i] = MacFileManifestItem{
			Index:  i,
			Name:   cleanName,
			Size:   f.Size,
			SHA256: normSHA,
		}
	}

	reqID, err := newMacRandomID()
	if err != nil {
		return MacReceipt{}, err
	}

	// Step 1: prepare (checks session, quota, and existing per-user inbox cache).
	prepHdr := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "prepare",
		RequestID:       reqID,
		Kind:            "files",
		Force:           force,
		Files:           manifest,
	}
	prepRec, _, err := s.execMacRequest(ctx, prepHdr, nil, true, false, 20*time.Second)
	if err != nil {
		return MacReceipt{}, err
	}
	if !prepRec.OK {
		return prepRec, receiptToError(prepRec)
	}
	if prepRec.RequestID != reqID || !validMacIDRe.MatchString(prepRec.BatchID) {
		return prepRec, &MacProtocolError{Code: MacErrInvalidFrame, Message: "invalid prepare receipt request_id or batch_id"}
	}

	// Validate missing_indices strictly.
	seenMissing := make(map[int]struct{}, len(prepRec.MissingIndices))
	missingIndices := make([]int, 0, len(prepRec.MissingIndices))
	for _, idx := range prepRec.MissingIndices {
		if idx < 0 || idx >= len(files) {
			return prepRec, &MacProtocolError{Code: MacErrInvalidFrame, Message: "prepare returned out-of-range missing index"}
		}
		if _, dup := seenMissing[idx]; dup {
			return prepRec, &MacProtocolError{Code: MacErrInvalidFrame, Message: "prepare returned duplicate missing index"}
		}
		seenMissing[idx] = struct{}{}
		missingIndices = append(missingIndices, idx)
	}
	slices.Sort(missingIndices)
	if force && len(missingIndices) != len(files) {
		// Defensive guard: force must upload all files.
		missingIndices = make([]int, len(files))
		for i := range files {
			missingIndices[i] = i
		}
	}

	// Step 2: open missing files non-blocking for streaming commit without full-file RAM buffering.
	openFiles := make([]*os.File, 0, len(missingIndices))
	defer func() {
		for _, f := range openFiles {
			_ = f.Close()
		}
	}()
	readers := make([]io.Reader, 0, len(missingIndices))
	var uploadBytes int64
	for _, idx := range missingIndices {
		pf := files[idx]
		f, infoStat, oerr := openRegularFileNonBlock(pf.LocalPath)
		if oerr != nil {
			return MacReceipt{}, fmt.Errorf("open file %d for macOS upload: %w", idx, oerr)
		}
		openFiles = append(openFiles, f)
		if infoStat.Size() != pf.Size {
			return MacReceipt{}, fmt.Errorf("local file %d changed size before upload (%d != %d)", idx, infoStat.Size(), pf.Size)
		}
		uploadBytes += pf.Size
		if pf.Size > 0 {
			readers = append(readers, &strictExactReader{r: f, rem: pf.Size, name: manifest[idx].Name})
		}
	}

	commitHdr := MacRequestHeader{
		ProtocolVersion: MacProtocolMajorVersion,
		Op:              "commit",
		RequestID:       reqID,
		Kind:            "files",
		BatchID:         prepRec.BatchID,
		Force:           force,
		Files:           manifest,
		StreamIndices:   missingIndices,
	}
	receipt, _, err := s.execMacRequest(ctx, commitHdr, func() io.Reader {
		if len(readers) == 0 {
			return bytes.NewReader(nil)
		}
		return io.MultiReader(readers...)
	}, false, true, fileTransferTimeout(uploadBytes))
	if err != nil {
		return MacReceipt{}, err
	}
	if err := verifyCommitReceipt(receipt, reqID, "files", len(files), totalBytes); err != nil {
		return receipt, err
	}
	return receipt, nil
}

func verifyCommitReceipt(r MacReceipt, expectedReqID, expectedKind string, expectedCount int, expectedBytes int64) error {
	if !r.OK {
		return receiptToError(r)
	}
	if r.RequestID != expectedReqID {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: "receipt request_id mismatch"}
	}
	if r.Kind != expectedKind {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: fmt.Sprintf("receipt kind mismatch (got %q, expected %q)", r.Kind, expectedKind)}
	}
	if r.Count != expectedCount {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: fmt.Sprintf("receipt count mismatch (got %d, expected %d)", r.Count, expectedCount)}
	}
	if r.VerifiedBytes != expectedBytes {
		return &MacProtocolError{Code: MacErrInvalidFrame, Message: fmt.Sprintf("receipt verified_bytes mismatch (got %d, expected %d)", r.VerifiedBytes, expectedBytes)}
	}
	if !r.Committed {
		return &MacProtocolError{
			Code:             MacErrClipboardWriteFailed,
			Message:          "receiver reported ok without clipboard commit confirmation",
			ClipboardCleared: r.ClipboardCleared,
		}
	}
	return nil
}

// ── Linux X11 Sender delegations ──────────────────────────────────────────────────────────

func (s *AdaptiveSSHSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return PushResult{}, err
	}
	return s.base.PushPNG(ctx, pngData)
}

func (s *AdaptiveSSHSender) PushPNGWithSHA(ctx context.Context, pngData []byte, expectedSHA256 string) (PushResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return PushResult{}, err
	}
	if p, ok := s.base.(PrehashedPNGSender); ok {
		return p.PushPNGWithSHA(ctx, pngData, expectedSHA256)
	}
	return s.base.PushPNG(ctx, pngData)
}

func (s *AdaptiveSSHSender) HasPNG(ctx context.Context, expectedSHA256 string) (string, bool, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return "", false, err
	}
	if c, ok := s.base.(ClipboardChecker); ok {
		return c.HasPNG(ctx, expectedSHA256)
	}
	return "", false, errors.New("underlying sender does not support HasPNG")
}

func (s *AdaptiveSSHSender) HasPNGWithTimeout(connectCtx context.Context, probeTimeout time.Duration, expectedSHA256 string) (string, bool, error) {
	if err := s.requireLinuxTarget(connectCtx); err != nil {
		return "", false, err
	}
	if c, ok := s.base.(SplitTimeoutClipboardChecker); ok {
		return c.HasPNGWithTimeout(connectCtx, probeTimeout, expectedSHA256)
	}
	return s.HasPNG(connectCtx, expectedSHA256)
}

func (s *AdaptiveSSHSender) CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return RemoteFilesStatus{}, err
	}
	if fs, ok := s.base.(FileSender); ok {
		return fs.CheckFiles(ctx, files, expectedURIListSHA256)
	}
	return RemoteFilesStatus{}, errors.New("underlying sender does not support file sync")
}

func (s *AdaptiveSSHSender) CheckFilesWithTimeout(connectCtx context.Context, probeTimeout time.Duration, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	if err := s.requireLinuxTarget(connectCtx); err != nil {
		return RemoteFilesStatus{}, err
	}
	if fs, ok := s.base.(SplitTimeoutFileChecker); ok {
		return fs.CheckFilesWithTimeout(connectCtx, probeTimeout, files, expectedURIListSHA256)
	}
	return s.CheckFiles(connectCtx, files, expectedURIListSHA256)
}

func (s *AdaptiveSSHSender) PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return FilePushResult{}, err
	}
	if fs, ok := s.base.(FileSender); ok {
		return fs.PushFile(ctx, remoteDir, maxFileBytes, file, data)
	}
	return FilePushResult{}, errors.New("underlying sender does not support file sync")
}

func (s *AdaptiveSSHSender) PushFileReader(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader) (FilePushResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return FilePushResult{}, err
	}
	if fs, ok := s.base.(StreamingFileSender); ok {
		return fs.PushFileReader(ctx, remoteDir, maxFileBytes, file, r)
	}
	return FilePushResult{}, errors.New("underlying sender does not support streaming file sync")
}

func (s *AdaptiveSSHSender) PushFilesBatch(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload) ([]FilePushResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return nil, err
	}
	if fs, ok := s.base.(BatchFileSender); ok {
		return fs.PushFilesBatch(ctx, remoteDir, maxFileBytes, uploads)
	}
	return nil, errors.New("underlying sender does not support batch file sync")
}

func (s *AdaptiveSSHSender) SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	if err := s.requireLinuxTarget(ctx); err != nil {
		return FilesClipboardResult{}, err
	}
	if fs, ok := s.base.(FileSender); ok {
		return fs.SetFilesClipboard(ctx, remotePaths, uriList)
	}
	return FilesClipboardResult{}, errors.New("underlying sender does not support file sync")
}
