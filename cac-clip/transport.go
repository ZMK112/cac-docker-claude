package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"io"
	"strconv"
	"strings"
	"time"
)

// PushResult describes a verified image transfer to the remote X11 clipboard.
type PushResult struct {
	Display string
	Bytes   int
	SHA256  string
}

// Sender transmits PNG clipboard payloads to a remote Linux X11 display.
type Sender interface {
	Name() string
	Check(ctx context.Context) (display string, err error)
	PushPNG(ctx context.Context, pngData []byte) (PushResult, error)
	Close() error
}

// PrehashedPNGSender is an optional Sender capability that accepts an already-computed
// SHA-256 hex digest for pngData, avoiding a redundant full-buffer hash in the transport.
type PrehashedPNGSender interface {
	PushPNGWithSHA(ctx context.Context, pngData []byte, expectedSHA256 string) (PushResult, error)
}

// ClipboardChecker is an optional Sender capability that verifies whether the
// remote X11 clipboard already holds an image/png matching expectedSHA256.
type ClipboardChecker interface {
	HasPNG(ctx context.Context, expectedSHA256 string) (display string, match bool, err error)
}

// SplitTimeoutClipboardChecker is an optional ClipboardChecker extension that separates
// connection/interactive-auth context from the bounded remote clipboard probe timeout.
type SplitTimeoutClipboardChecker interface {
	HasPNGWithTimeout(connectCtx context.Context, probeTimeout time.Duration, expectedSHA256 string) (display string, match bool, err error)
}

// RemoteFilesStatus describes which remote files already exist with matching SHA-256
// and whether the remote X11 clipboard already advertises the expected text/uri-list.
type RemoteFilesStatus struct {
	Display        string
	Present        []bool
	ClipboardMatch bool
}

// FilePushResult describes a single verified file upload to the remote filesystem.
type FilePushResult struct {
	RemotePath string
	Bytes      int64
	SHA256     string
}

// FilesClipboardResult describes a verified remote X11 text/uri-list update.
type FilesClipboardResult struct {
	Display string
	Bytes   int
	SHA256  string
}

// FileSender is an optional Sender capability for syncing regular files into the
// remote container filesystem and updating the remote X11 text/uri-list clipboard.
type FileSender interface {
	CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error)
	PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error)
	SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error)
}

// SplitTimeoutFileChecker separates SSH connection/interactive auth from the bounded
// remote file/clipboard probe timeout (matching SplitTimeoutClipboardChecker).
type SplitTimeoutFileChecker interface {
	CheckFilesWithTimeout(connectCtx context.Context, probeTimeout time.Duration, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error)
}

// StreamingFileSender is an optional FileSender capability that streams file bytes
// directly from an io.Reader (e.g., *os.File) without loading the file into RAM.
type StreamingFileSender interface {
	PushFileReader(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader) (FilePushResult, error)
}

// BatchFileUpload binds a PreparedFile to its open streaming reader for batched upload.
type BatchFileUpload struct {
	File   PreparedFile
	Reader io.Reader
}

// BatchFileSender is an optional FileSender capability that uploads multiple files
// over a single length-framed remote stream.
type BatchFileSender interface {
	PushFilesBatch(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload) ([]FilePushResult, error)
}

// RawExecResult captures bounded raw stdout/stderr bytes and connection metadata
// from a fixed remote SSH command execution.
type RawExecResult struct {
	Stdout []byte
	Stderr []byte
	Stage  sshExecStage
	ConnID uint64
}

// RawSSHExecutor provides fixed-command SSH execution with exact stdin streaming,
// bounded stdout/stderr, timeout, and cancellation for both Go SSH and system SSH.
type RawSSHExecutor interface {
	ExecRawCommand(
		ctx context.Context,
		command string,
		stdinFactory func() io.Reader,
		maxStdout int,
		maxStderr int,
		allowIdempotentRetry bool,
		timeout time.Duration,
	) (RawExecResult, error)
	CurrentConnID() uint64
}

// TargetInfo summarizes the verified remote OS, display/session status, and limits.
type TargetInfo struct {
	TargetOS       TargetOS
	Platform       string
	Arch           string
	Display        string
	ReceiverVer    string
	SessionState   string
	SessionPath    string
	SessionHint    string
	SupportedKinds []string
	Limits         MacLimits
}

// MacClipboardSender is an optional Sender capability for SSH transports that can
// probe target OS and push text, PNG images, or Finder files to a remote macOS host.
type MacClipboardSender interface {
	ConfiguredTargetOS() TargetOS
	CheckTarget(ctx context.Context) (TargetInfo, error)
	EnsureTargetResolved(ctx context.Context) (TargetInfo, error)
	PushText(ctx context.Context, text string) (MacReceipt, error)
	PushMacPNG(ctx context.Context, pngData []byte, expectedSHA string) (MacReceipt, error)
	PushMacFiles(ctx context.Context, files []PreparedFile, maxFileBytes int64, force bool) (MacReceipt, error)
}

// strictExactReader yields exactly want bytes from r; if r hits EOF early it returns
// io.ErrUnexpectedEOF so concatenated batch streams never shift into adjacent files.
type strictExactReader struct {
	r    io.Reader
	rem  int64
	name string
}

func (s *strictExactReader) Read(p []byte) (int, error) {
	if s.rem <= 0 {
		return 0, io.EOF
	}
	if int64(len(p)) > s.rem {
		p = p[:s.rem]
	}
	n, err := s.r.Read(p)
	s.rem -= int64(n)
	if err == io.EOF && s.rem > 0 {
		return n, fmt.Errorf("%w: local file %q shrank during upload (%d bytes missing)", io.ErrUnexpectedEOF, s.name, s.rem)
	}
	return n, err
}

func fileTransferTimeout(totalBytes int64) time.Duration {
	// Allow at least 30s, scaling smoothly (~2s per MiB) up to 180s for large files.
	base := 30 * time.Second
	extra := time.Duration(totalBytes/(512*1024)) * time.Second
	d := base + extra
	if d > 180*time.Second {
		d = 180 * time.Second
	}
	return d
}

func sha256Hex(data []byte) string {
	sum := sha256.Sum256(data)
	return hex.EncodeToString(sum[:])
}

func parseRemoteOKLine(out string, expectedBytes int, expectedSHA256 string) (PushResult, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var okLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "OK" {
			okLines = append(okLines, fields)
		}
	}

	if len(okLines) == 0 {
		return PushResult{}, fmt.Errorf("missing remote OK receipt in output: %q", strings.TrimSpace(out))
	}
	if len(okLines) > 1 {
		return PushResult{}, fmt.Errorf("ambiguous remote output: expected single OK receipt, got %d", len(okLines))
	}

	fields := okLines[0]
	if len(fields) != 4 {
		return PushResult{}, fmt.Errorf("malformed remote OK receipt %q (expected: OK <display> <bytes> <sha256>)", strings.Join(fields, " "))
	}

	disp, err := validateDisplayOverride(fields[1])
	if err != nil || disp == "" {
		return PushResult{}, fmt.Errorf("invalid display in remote OK receipt: %q", fields[1])
	}

	gotBytes, err := strconv.Atoi(fields[2])
	if err != nil || gotBytes <= 0 {
		return PushResult{}, fmt.Errorf("invalid byte count in remote OK receipt: %q", fields[2])
	}
	if expectedBytes > 0 && gotBytes != expectedBytes {
		return PushResult{}, fmt.Errorf("remote receipt byte count mismatch: remote received %d bytes, expected %d", gotBytes, expectedBytes)
	}

	gotSHA := strings.ToLower(fields[3])
	if !validSHA256Re.MatchString(gotSHA) {
		return PushResult{}, fmt.Errorf("invalid SHA-256 digest in remote OK receipt: %q", fields[3])
	}
	if expSHA != "" && gotSHA != expSHA {
		return PushResult{}, fmt.Errorf("remote receipt SHA-256 mismatch: remote got %s, expected %s", gotSHA, expSHA)
	}

	return PushResult{
		Display: disp,
		Bytes:   gotBytes,
		SHA256:  gotSHA,
	}, nil
}

func parseRemoteReadyLine(out string) (string, error) {
	var readyLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "READY" {
			readyLines = append(readyLines, fields)
		}
	}
	if len(readyLines) == 0 {
		return "", fmt.Errorf("unexpected remote check output: %q", strings.TrimSpace(out))
	}
	if len(readyLines) > 1 {
		return "", fmt.Errorf("ambiguous remote check output: multiple READY lines")
	}
	fields := readyLines[0]
	if len(fields) != 2 {
		return "", fmt.Errorf("malformed remote READY receipt: %q", strings.Join(fields, " "))
	}
	disp, err := validateDisplayOverride(fields[1])
	if err != nil || disp == "" {
		return "", fmt.Errorf("invalid display in remote READY receipt: %q", fields[1])
	}
	return disp, nil
}

type remoteScriptRunner func(ctx context.Context, script string, stdinData []byte) (string, error)

type remoteScriptReaderRunner func(ctx context.Context, script string, stdin io.Reader) (string, error)

func checkWithRunner(ctx context.Context, display string, run remoteScriptRunner) (string, error) {
	script, err := BuildRemotePingScript(display)
	if err != nil {
		return "", err
	}
	out, err := run(ctx, script, nil)
	if err != nil {
		return "", err
	}
	return parseRemoteReadyLine(out)
}

func pushPNGWithRunner(ctx context.Context, display string, maxBytes int, pngData []byte, run remoteScriptRunner) (PushResult, error) {
	return pushPNGWithRunnerAndSHA(ctx, display, maxBytes, pngData, "", run)
}

func pushPNGWithRunnerAndSHA(ctx context.Context, display string, maxBytes int, pngData []byte, precomputedSHA string, run remoteScriptRunner) (PushResult, error) {
	if len(pngData) == 0 {
		return PushResult{}, ErrNoImage
	}
	expectedSHA := strings.ToLower(strings.TrimSpace(precomputedSHA))
	if !validSHA256Re.MatchString(expectedSHA) {
		expectedSHA = sha256Hex(pngData)
	}
	effMax := effectiveMaxPNGBytes(maxBytes)
	script, err := BuildRemotePushScript(display, len(pngData), expectedSHA, effMax)
	if err != nil {
		return PushResult{}, err
	}
	out, err := run(ctx, script, pngData)
	if err != nil {
		return PushResult{}, err
	}
	return parseRemoteOKLine(out, len(pngData), expectedSHA)
}

func parseRemoteHasPNGLine(out string, expectedSHA256 string) (string, bool, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var lines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && (fields[0] == "HIT" || fields[0] == "MISS") {
			lines = append(lines, fields)
		}
	}
	if len(lines) != 1 {
		return "", false, fmt.Errorf("unexpected remote clipboard check output: %q", strings.TrimSpace(out))
	}
	fields := lines[0]
	switch fields[0] {
	case "HIT":
		if len(fields) != 3 {
			return "", false, fmt.Errorf("malformed remote HIT receipt: %q", strings.Join(fields, " "))
		}
		disp, err := validateDisplayOverride(fields[1])
		if err != nil || disp == "" {
			return "", false, fmt.Errorf("invalid display in remote HIT receipt: %q", fields[1])
		}
		gotSHA := strings.ToLower(fields[2])
		if !validSHA256Re.MatchString(gotSHA) || (expSHA != "" && gotSHA != expSHA) {
			return disp, false, nil
		}
		return disp, true, nil
	case "MISS":
		if len(fields) != 2 {
			return "", false, fmt.Errorf("malformed remote MISS receipt: %q", strings.Join(fields, " "))
		}
		disp, err := validateDisplayOverride(fields[1])
		if err != nil || disp == "" {
			return "", false, fmt.Errorf("invalid display in remote MISS receipt: %q", fields[1])
		}
		return disp, false, nil
	default:
		return "", false, fmt.Errorf("unexpected remote clipboard check status: %q", fields[0])
	}
}

func hasPNGWithRunner(ctx context.Context, display string, expectedSHA256 string, run remoteScriptRunner) (string, bool, error) {
	script, err := BuildRemoteHasPNGScript(display, expectedSHA256)
	if err != nil {
		return "", false, err
	}
	out, err := run(ctx, script, nil)
	if err != nil {
		return "", false, err
	}
	return parseRemoteHasPNGLine(out, expectedSHA256)
}

func parseRemoteCheckFilesOutput(out string, count int, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	if count <= 0 || count > MaxFilesPerSync {
		return RemoteFilesStatus{}, fmt.Errorf("invalid expected file count %d", count)
	}
	expSHA := strings.ToLower(strings.TrimSpace(expectedURIListSHA256))
	present := make([]bool, count)
	seenIdx := make([]bool, count)
	var clipLines [][]string

	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		switch fields[0] {
		case "FILE_OK", "FILE_MISS":
			if len(fields) != 2 {
				return RemoteFilesStatus{}, fmt.Errorf("malformed remote file status line: %q", line)
			}
			idx, err := strconv.Atoi(fields[1])
			if err != nil || idx < 0 || idx >= count {
				return RemoteFilesStatus{}, fmt.Errorf("out-of-range file index in remote status: %q", line)
			}
			if seenIdx[idx] {
				return RemoteFilesStatus{}, fmt.Errorf("duplicate file index %d in remote status", idx)
			}
			seenIdx[idx] = true
			present[idx] = fields[0] == "FILE_OK"
		case "CLIP_HIT", "CLIP_MISS":
			clipLines = append(clipLines, fields)
		}
	}

	for i, seen := range seenIdx {
		if !seen {
			return RemoteFilesStatus{}, fmt.Errorf("missing file status for index %d in remote output: %q", i, strings.TrimSpace(out))
		}
	}
	if len(clipLines) != 1 {
		return RemoteFilesStatus{}, fmt.Errorf("unexpected remote file clipboard status output: %q", strings.TrimSpace(out))
	}

	cf := clipLines[0]
	switch cf[0] {
	case "CLIP_HIT":
		if len(cf) != 3 {
			return RemoteFilesStatus{}, fmt.Errorf("malformed remote CLIP_HIT receipt: %q", strings.Join(cf, " "))
		}
		disp, err := validateDisplayOverride(cf[1])
		if err != nil || disp == "" {
			return RemoteFilesStatus{}, fmt.Errorf("invalid display in remote CLIP_HIT receipt: %q", cf[1])
		}
		gotSHA := strings.ToLower(cf[2])
		match := validSHA256Re.MatchString(gotSHA) && (expSHA == "" || gotSHA == expSHA)
		return RemoteFilesStatus{Display: disp, Present: present, ClipboardMatch: match}, nil
	case "CLIP_MISS":
		if len(cf) != 2 {
			return RemoteFilesStatus{}, fmt.Errorf("malformed remote CLIP_MISS receipt: %q", strings.Join(cf, " "))
		}
		disp, err := validateDisplayOverride(cf[1])
		if err != nil || disp == "" {
			return RemoteFilesStatus{}, fmt.Errorf("invalid display in remote CLIP_MISS receipt: %q", cf[1])
		}
		return RemoteFilesStatus{Display: disp, Present: present, ClipboardMatch: false}, nil
	default:
		return RemoteFilesStatus{}, fmt.Errorf("unexpected remote file clipboard status: %q", cf[0])
	}
}

func parseRemoteOKFileLine(out string, remotePath string, expectedBytes int64, expectedSHA256 string) (FilePushResult, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var okLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "OK_FILE" {
			okLines = append(okLines, fields)
		}
	}
	if len(okLines) == 0 {
		return FilePushResult{}, fmt.Errorf("missing remote OK_FILE receipt in output: %q", strings.TrimSpace(out))
	}
	if len(okLines) > 1 {
		return FilePushResult{}, fmt.Errorf("ambiguous remote output: expected single OK_FILE receipt, got %d", len(okLines))
	}
	fields := okLines[0]
	if len(fields) != 3 {
		return FilePushResult{}, fmt.Errorf("malformed remote OK_FILE receipt %q (expected: OK_FILE <bytes> <sha256>)", strings.Join(fields, " "))
	}
	gotBytes, err := strconv.ParseInt(fields[1], 10, 64)
	if err != nil || gotBytes < 0 {
		return FilePushResult{}, fmt.Errorf("invalid byte count in remote OK_FILE receipt: %q", fields[1])
	}
	if gotBytes != expectedBytes {
		return FilePushResult{}, fmt.Errorf("remote file receipt byte count mismatch: remote received %d bytes, expected %d", gotBytes, expectedBytes)
	}
	gotSHA := strings.ToLower(fields[2])
	if !validSHA256Re.MatchString(gotSHA) {
		return FilePushResult{}, fmt.Errorf("invalid SHA-256 digest in remote OK_FILE receipt: %q", fields[2])
	}
	if expSHA != "" && gotSHA != expSHA {
		return FilePushResult{}, fmt.Errorf("remote file receipt SHA-256 mismatch: remote got %s, expected %s", gotSHA, expSHA)
	}
	return FilePushResult{
		RemotePath: remotePath,
		Bytes:      gotBytes,
		SHA256:     gotSHA,
	}, nil
}

func parseRemoteOKClipLine(out string, expectedBytes int, expectedSHA256 string) (FilesClipboardResult, error) {
	expSHA := strings.ToLower(strings.TrimSpace(expectedSHA256))
	var okLines [][]string
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) > 0 && fields[0] == "OK_CLIP" {
			okLines = append(okLines, fields)
		}
	}
	if len(okLines) == 0 {
		return FilesClipboardResult{}, fmt.Errorf("missing remote OK_CLIP receipt in output: %q", strings.TrimSpace(out))
	}
	if len(okLines) > 1 {
		return FilesClipboardResult{}, fmt.Errorf("ambiguous remote output: expected single OK_CLIP receipt, got %d", len(okLines))
	}
	fields := okLines[0]
	if len(fields) != 4 {
		return FilesClipboardResult{}, fmt.Errorf("malformed remote OK_CLIP receipt %q (expected: OK_CLIP <display> <bytes> <sha256>)", strings.Join(fields, " "))
	}
	disp, err := validateDisplayOverride(fields[1])
	if err != nil || disp == "" {
		return FilesClipboardResult{}, fmt.Errorf("invalid display in remote OK_CLIP receipt: %q", fields[1])
	}
	gotBytes, err := strconv.Atoi(fields[2])
	if err != nil || gotBytes <= 0 {
		return FilesClipboardResult{}, fmt.Errorf("invalid byte count in remote OK_CLIP receipt: %q", fields[2])
	}
	if expectedBytes > 0 && gotBytes != expectedBytes {
		return FilesClipboardResult{}, fmt.Errorf("remote OK_CLIP byte count mismatch: got %d, expected %d", gotBytes, expectedBytes)
	}
	gotSHA := strings.ToLower(fields[3])
	if !validSHA256Re.MatchString(gotSHA) {
		return FilesClipboardResult{}, fmt.Errorf("invalid SHA-256 digest in remote OK_CLIP receipt: %q", fields[3])
	}
	if expSHA != "" && gotSHA != expSHA {
		return FilesClipboardResult{}, fmt.Errorf("remote OK_CLIP SHA-256 mismatch: got %s, expected %s", gotSHA, expSHA)
	}
	return FilesClipboardResult{
		Display: disp,
		Bytes:   gotBytes,
		SHA256:  gotSHA,
	}, nil
}

func checkFilesWithRunner(ctx context.Context, display string, files []RemoteFileSpec, expectedURIListSHA256 string, run remoteScriptRunner) (RemoteFilesStatus, error) {
	script, err := BuildRemoteCheckFilesScript(display, files, expectedURIListSHA256)
	if err != nil {
		return RemoteFilesStatus{}, err
	}
	out, err := run(ctx, script, nil)
	if err != nil {
		return RemoteFilesStatus{}, err
	}
	return parseRemoteCheckFilesOutput(out, len(files), expectedURIListSHA256)
}

func pushFileWithRunner(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte, run remoteScriptRunner) (FilePushResult, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return FilePushResult{}, err
	}
	actualSHA := sha256Hex(data)
	safeName := sanitizeRemoteFilename(file.Name)
	script, err := BuildRemotePushFileScript(cleanDir, actualSHA[:16], safeName, int64(len(data)), actualSHA, maxFileBytes)
	if err != nil {
		return FilePushResult{}, err
	}
	// Pass non-nil slice even for 0-byte files so docker exec / ssh connects empty stdin cleanly.
	stdinPayload := data
	if stdinPayload == nil {
		stdinPayload = []byte{}
	}
	out, err := run(ctx, script, stdinPayload)
	if err != nil {
		return FilePushResult{}, err
	}
	return parseRemoteOKFileLine(out, remoteFilePathFor(cleanDir, actualSHA, safeName), int64(len(data)), actualSHA)
}

func parseRemoteOKFileBatchLines(out string, cleanDir string, uploads []BatchFileUpload) ([]FilePushResult, error) {
	count := len(uploads)
	if count == 0 {
		return nil, nil
	}
	results := make([]FilePushResult, count)
	seen := make([]bool, count)
	for _, rawLine := range strings.Split(strings.TrimSpace(out), "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" {
			continue
		}
		fields := strings.Fields(line)
		if len(fields) == 0 || fields[0] != "OK_FILE" {
			continue
		}
		if len(fields) != 4 {
			return nil, fmt.Errorf("malformed batch OK_FILE receipt %q", line)
		}
		idx, err := strconv.Atoi(fields[1])
		if err != nil || idx < 0 || idx >= count {
			return nil, fmt.Errorf("out-of-range batch OK_FILE index %q", line)
		}
		if seen[idx] {
			return nil, fmt.Errorf("duplicate batch OK_FILE receipt for index %d", idx)
		}
		gotBytes, err := strconv.ParseInt(fields[2], 10, 64)
		if err != nil || gotBytes != uploads[idx].File.Size {
			return nil, fmt.Errorf("batch file %d byte count mismatch: got %q, expected %d", idx, fields[2], uploads[idx].File.Size)
		}
		expSHA := strings.ToLower(strings.TrimSpace(uploads[idx].File.SHA256))
		gotSHA := strings.ToLower(fields[3])
		if !validSHA256Re.MatchString(gotSHA) || gotSHA != expSHA {
			return nil, fmt.Errorf("batch file %d SHA-256 mismatch: got %s, expected %s", idx, gotSHA, expSHA)
		}
		safeName := sanitizeRemoteFilename(uploads[idx].File.Name)
		seen[idx] = true
		results[idx] = FilePushResult{
			RemotePath: remoteFilePathFor(cleanDir, gotSHA, safeName),
			Bytes:      gotBytes,
			SHA256:     gotSHA,
		}
	}
	for i, ok := range seen {
		if !ok {
			return nil, fmt.Errorf("missing batch OK_FILE receipt for index %d in output: %q", i, strings.TrimSpace(out))
		}
	}
	return results, nil
}

func pushFileReaderWithRunner(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader, run remoteScriptReaderRunner) (FilePushResult, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return FilePushResult{}, err
	}
	shaLower := strings.ToLower(strings.TrimSpace(file.SHA256))
	if !validSHA256Re.MatchString(shaLower) {
		return FilePushResult{}, fmt.Errorf("invalid expected file SHA-256 digest %q", file.SHA256)
	}
	safeName := sanitizeRemoteFilename(file.Name)
	script, err := BuildRemotePushFileScript(cleanDir, shaLower[:16], safeName, file.Size, shaLower, maxFileBytes)
	if err != nil {
		return FilePushResult{}, err
	}
	var stdin io.Reader
	if file.Size == 0 || r == nil {
		stdin = bytes.NewReader(nil)
	} else {
		stdin = &strictExactReader{r: r, rem: file.Size, name: safeName}
	}
	out, err := run(ctx, script, stdin)
	if err != nil {
		return FilePushResult{}, err
	}
	return parseRemoteOKFileLine(out, remoteFilePathFor(cleanDir, shaLower, safeName), file.Size, shaLower)
}

func pushFilesBatchWithRunner(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload, run remoteScriptReaderRunner) ([]FilePushResult, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return nil, err
	}
	if len(uploads) == 0 {
		return nil, nil
	}
	specs := make([]RemoteBatchFileSpec, len(uploads))
	readers := make([]io.Reader, 0, len(uploads))
	for i, u := range uploads {
		shaLower := strings.ToLower(strings.TrimSpace(u.File.SHA256))
		if !validSHA256Re.MatchString(shaLower) {
			return nil, fmt.Errorf("invalid batch file %d SHA-256 %q", i, u.File.SHA256)
		}
		safeName := sanitizeRemoteFilename(u.File.Name)
		specs[i] = RemoteBatchFileSpec{
			SHAPrefix: shaLower[:16],
			SafeName:  safeName,
			Size:      u.File.Size,
			SHA256:    shaLower,
		}
		if u.File.Size > 0 {
			if u.Reader == nil {
				return nil, fmt.Errorf("missing reader for non-empty batch file %d (%s)", i, safeName)
			}
			readers = append(readers, &strictExactReader{r: u.Reader, rem: u.File.Size, name: safeName})
		}
	}
	script, err := BuildRemotePushFilesBatchScript(cleanDir, specs, maxFileBytes)
	if err != nil {
		return nil, err
	}
	var stdin io.Reader
	if len(readers) == 0 {
		stdin = bytes.NewReader(nil)
	} else {
		stdin = io.MultiReader(readers...)
	}
	out, err := run(ctx, script, stdin)
	if err != nil {
		return nil, err
	}
	return parseRemoteOKFileBatchLines(out, cleanDir, uploads)
}

func setFilesClipboardWithRunner(ctx context.Context, display string, remotePaths []string, uriList []byte, run remoteScriptRunner) (FilesClipboardResult, error) {
	uriSHA := sha256Hex(uriList)
	script, err := BuildRemoteSetFilesClipboardScript(display, remotePaths, len(uriList), uriSHA)
	if err != nil {
		return FilesClipboardResult{}, err
	}
	out, err := run(ctx, script, uriList)
	if err != nil {
		return FilesClipboardResult{}, err
	}
	return parseRemoteOKClipLine(out, len(uriList), uriSHA)
}
