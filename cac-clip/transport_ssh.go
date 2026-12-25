package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/ed25519"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
	"golang.org/x/term"
)

// HostKeyMode defines how remote SSH server host keys are verified.
type HostKeyMode string

const (
	HostKeyAcceptNew HostKeyMode = "accept-new"
	HostKeyStrict    HostKeyMode = "strict"
	HostKeyIgnore    HostKeyMode = "ignore"
)

// SSHConfig configures SSH clipboard synchronization.
type SSHConfig struct {
	Target              string
	User                string
	Port                int
	IdentityFile        string
	SSHConfigPath       string
	Display             string
	HostKeyMode         HostKeyMode
	HostKeyModeExplicit bool
	KnownHostsPath      string
	Password            string
	PasswordStdin       bool
	UseSystemSSH        bool
	SystemSSHBinary     string
	MaxBytes            int
	MaxFileBytes        int64
	MaxTextBytes        int
	TargetOS            TargetOS
}

type sshExecStage int

const (
	sshStageChannelOpen sshExecStage = iota
	sshStageRemoteRunning
)

var knownHostsMu sync.Mutex

// PersistentSSHSender keeps a single multiplexed SSH connection open across
// hotkey triggers and transparently reconnects when idle connections drop.
type PersistentSSHSender struct {
	cfg            SSHConfig
	resolved       ResolvedSSH
	senderCtx      context.Context
	closeCancel    context.CancelFunc
	dialMu         sync.Mutex
	mu             sync.Mutex
	client              *ssh.Client
	connGen             atomic.Uint64
	activeConnID        atomic.Uint64
	keepaliveStop       chan struct{}
	lastActivity        atomic.Int64
	detectedDisplay     string
	detectedDisplayAt   time.Time
	cachedPassword      string
	passwordTried       bool
	encryptedKeysTried  bool
	signersLoaded       bool
	signers             []ssh.Signer
	encryptedKeyPaths   []string
	agentCleanup        func()
	closed              bool

	// Hooks used by unit tests to inject deterministic behaviors without real TTYs.
	dialTCPHook       func(ctx context.Context, addr string) (net.Conn, error)
	agentSignersHook  func() ([]ssh.Signer, error)
	isInteractiveHook func() bool
	promptSecretHook  func(ctx context.Context, prompt string) (string, error)
	defaultHandshakeD time.Duration
	defaultExecD      time.Duration
}

func NewSSHSender(cfg SSHConfig) (Sender, error) {
	resolved, err := ResolveSSHTarget(cfg.Target, cfg.User, cfg.Port, cfg.IdentityFile, cfg.SSHConfigPath)
	if err != nil {
		return nil, err
	}

	if cfg.HostKeyMode == "" {
		cfg.HostKeyMode = HostKeyAcceptNew
	}
	switch cfg.HostKeyMode {
	case HostKeyAcceptNew, HostKeyStrict, HostKeyIgnore:
	default:
		return nil, fmt.Errorf("invalid --host-key-mode %q (expected accept-new, strict, or ignore)", cfg.HostKeyMode)
	}

	if strings.ContainsAny(cfg.KnownHostsPath, "\"\r\n") {
		return nil, fmt.Errorf("invalid --known-hosts path %q", cfg.KnownHostsPath)
	}

	targetOS := cfg.TargetOS
	if targetOS != "" {
		parsedOS, err := ParseTargetOS(string(targetOS))
		if err != nil {
			return nil, err
		}
		targetOS = parsedOS
	}
	cfg.TargetOS = targetOS

	if cfg.UseSystemSSH {
		sys := newSystemSSHSender(cfg, resolved)
		if targetOS == TargetOSAuto || targetOS == TargetOSMacOS {
			return NewAdaptiveSSHSender(sys, sys, cfg), nil
		}
		return sys, nil
	}

	pw := cfg.Password
	if pw == "" {
		pw = os.Getenv("CAC_CLIP_SSH_PASSWORD")
	}
	if cfg.PasswordStdin && pw == "" {
		b, err := io.ReadAll(io.LimitReader(os.Stdin, 4096))
		if err != nil {
			return nil, fmt.Errorf("read password from stdin: %w", err)
		}
		pw = strings.TrimRight(string(b), "\r\n")
	}

	if cfg.KnownHostsPath != "" {
		cfg.KnownHostsPath = expandHomePath(strings.TrimSpace(cfg.KnownHostsPath))
	} else if home, err := os.UserHomeDir(); err == nil && home != "" {
		cfg.KnownHostsPath = filepath.Join(home, ".ssh", "known_hosts")
	}

	if cfg.HostKeyMode != HostKeyIgnore && strings.TrimSpace(cfg.KnownHostsPath) == "" {
		return nil, errors.New("cannot determine known_hosts path for SSH host key verification; pass --known-hosts <path>")
	}

	senderCtx, closeCancel := context.WithCancel(context.Background())
	ps := &PersistentSSHSender{
		cfg:               cfg,
		resolved:          resolved,
		senderCtx:         senderCtx,
		closeCancel:       closeCancel,
		cachedPassword:    pw,
		defaultHandshakeD: 15 * time.Second,
		defaultExecD:      25 * time.Second,
	}
	if targetOS == TargetOSAuto || targetOS == TargetOSMacOS {
		return NewAdaptiveSSHSender(ps, ps, cfg), nil
	}
	return ps, nil
}

func (s *PersistentSSHSender) Name() string {
	return fmt.Sprintf("ssh:%s@%s", s.resolved.User, s.resolved.Addr())
}

func (s *PersistentSSHSender) effectiveContext(ctx context.Context) (context.Context, context.CancelFunc) {
	if ctx == nil {
		ctx = context.Background()
	}
	opCtx, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(s.senderCtx, cancel)
	return opCtx, func() {
		stop()
		cancel()
	}
}

func (s *PersistentSSHSender) effectiveDisplay() string {
	if s.cfg.Display != "" {
		return s.cfg.Display
	}
	s.mu.Lock()
	d := s.detectedDisplay
	if d != "" && time.Since(s.detectedDisplayAt) > displayCacheTTL {
		s.detectedDisplay = ""
		s.detectedDisplayAt = time.Time{}
		d = ""
	}
	s.mu.Unlock()
	return d
}

func (s *PersistentSSHSender) cacheDisplay(disp string) {
	if s.cfg.Display != "" || disp == "" {
		return
	}
	s.mu.Lock()
	s.detectedDisplay = disp
	s.detectedDisplayAt = time.Now()
	s.mu.Unlock()
}

func (s *PersistentSSHSender) clearCachedDisplay() {
	if s.cfg.Display != "" {
		return
	}
	s.mu.Lock()
	s.detectedDisplay = ""
	s.detectedDisplayAt = time.Time{}
	s.mu.Unlock()
}

func (s *PersistentSSHSender) Check(ctx context.Context) (string, error) {
	script, err := BuildRemotePingScript(s.effectiveDisplay())
	if err != nil {
		return "", err
	}
	out, _, err := s.runRemoteScript(ctx, script, nil, true)
	if err != nil {
		s.clearCachedDisplay()
		return "", err
	}
	disp, err := parseRemoteReadyLine(out)
	if err == nil {
		s.cacheDisplay(disp)
	}
	return disp, err
}

func (s *PersistentSSHSender) HasPNG(ctx context.Context, expectedSHA256 string) (string, bool, error) {
	script, err := BuildRemoteHasPNGScript(s.effectiveDisplay(), expectedSHA256)
	if err != nil {
		return "", false, err
	}
	out, _, err := s.runRemoteScript(ctx, script, nil, true)
	if err != nil {
		s.clearCachedDisplay()
		return "", false, err
	}
	disp, hit, err := parseRemoteHasPNGLine(out, expectedSHA256)
	if err == nil {
		s.cacheDisplay(disp)
	}
	return disp, hit, err
}

// HasPNGWithTimeout uses connectCtx for initial SSH connection/interactive auth so
// password/passphrase prompts are never cut off by probeTimeout, then applies
// probeTimeout strictly to the remote clipboard query.
func (s *PersistentSSHSender) HasPNGWithTimeout(connectCtx context.Context, probeTimeout time.Duration, expectedSHA256 string) (string, bool, error) {
	script, err := BuildRemoteHasPNGScript(s.effectiveDisplay(), expectedSHA256)
	if err != nil {
		return "", false, err
	}
	opCtx, cancelOp := s.effectiveContext(connectCtx)
	defer cancelOp()

	if _, _, err := s.getOrDial(opCtx); err != nil {
		return "", false, &fatalConnectError{err: err}
	}
	probeCtx := opCtx
	var cancelProbe context.CancelFunc
	if probeTimeout > 0 {
		probeCtx, cancelProbe = context.WithTimeout(opCtx, probeTimeout)
		defer cancelProbe()
	}
	out, _, err := s.runRemoteScript(probeCtx, script, nil, true)
	if err != nil {
		s.clearCachedDisplay()
		return "", false, err
	}
	disp, hit, err := parseRemoteHasPNGLine(out, expectedSHA256)
	if err == nil {
		s.cacheDisplay(disp)
	}
	return disp, hit, err
}

func (s *PersistentSSHSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	return s.PushPNGWithSHA(ctx, pngData, "")
}

func (s *PersistentSSHSender) PushPNGWithSHA(ctx context.Context, pngData []byte, precomputedSHA string) (PushResult, error) {
	if len(pngData) == 0 {
		return PushResult{}, ErrNoImage
	}
	expectedSHA := strings.ToLower(strings.TrimSpace(precomputedSHA))
	if !validSHA256Re.MatchString(expectedSHA) {
		expectedSHA = sha256Hex(pngData)
	}
	maxBytes := s.cfg.MaxBytes
	if maxBytes <= 0 {
		maxBytes = MaxImageBytes
	}
	script, err := BuildRemotePushScript(s.effectiveDisplay(), len(pngData), expectedSHA, maxBytes)
	if err != nil {
		return PushResult{}, err
	}
	out, stage, err := s.runRemoteScript(ctx, script, pngData, false)
	if err != nil {
		s.clearCachedDisplay()
		var exitErr *ssh.ExitError
		if stage == sshStageRemoteRunning && !errors.As(err, &exitErr) {
			return PushResult{}, fmt.Errorf("remote commit status unknown (connection interrupted before OK receipt): %w", err)
		}
		return PushResult{}, err
	}
	res, err := parseRemoteOKLine(out, len(pngData), expectedSHA)
	if err == nil {
		s.cacheDisplay(res.Display)
	}
	return res, err
}

func (s *PersistentSSHSender) CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	script, err := BuildRemoteCheckFilesScript(s.effectiveDisplay(), files, expectedURIListSHA256)
	if err != nil {
		return RemoteFilesStatus{}, err
	}
	out, _, err := s.runRemoteScript(ctx, script, nil, true)
	if err != nil {
		s.clearCachedDisplay()
		return RemoteFilesStatus{}, err
	}
	st, err := parseRemoteCheckFilesOutput(out, len(files), expectedURIListSHA256)
	if err == nil {
		s.cacheDisplay(st.Display)
	}
	return st, err
}

func (s *PersistentSSHSender) CheckFilesWithTimeout(connectCtx context.Context, probeTimeout time.Duration, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	script, err := BuildRemoteCheckFilesScript(s.effectiveDisplay(), files, expectedURIListSHA256)
	if err != nil {
		return RemoteFilesStatus{}, err
	}
	opCtx, cancelOp := s.effectiveContext(connectCtx)
	defer cancelOp()

	if _, _, err := s.getOrDial(opCtx); err != nil {
		return RemoteFilesStatus{}, &fatalConnectError{err: err}
	}
	probeCtx := opCtx
	var cancelProbe context.CancelFunc
	if probeTimeout > 0 {
		probeCtx, cancelProbe = context.WithTimeout(opCtx, probeTimeout)
		defer cancelProbe()
	}
	out, _, err := s.runRemoteScript(probeCtx, script, nil, true)
	if err != nil {
		s.clearCachedDisplay()
		return RemoteFilesStatus{}, err
	}
	st, err := parseRemoteCheckFilesOutput(out, len(files), expectedURIListSHA256)
	if err == nil {
		s.cacheDisplay(st.Display)
	}
	return st, err
}

func (s *PersistentSSHSender) PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	cleanDir, err := validateRemoteDir(remoteDir)
	if err != nil {
		return FilePushResult{}, err
	}
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	actualSHA := sha256Hex(data)
	safeName := sanitizeRemoteFilename(file.Name)
	script, err := BuildRemotePushFileScript(cleanDir, actualSHA[:16], safeName, int64(len(data)), actualSHA, effMax)
	if err != nil {
		return FilePushResult{}, err
	}
	stdinPayload := data
	if stdinPayload == nil {
		stdinPayload = []byte{}
	}
	execTimeout := fileTransferTimeout(int64(len(data)))
	out, stage, err := s.runRemoteScriptWithTimeout(ctx, script, stdinPayload, false, execTimeout)
	if err != nil {
		var exitErr *ssh.ExitError
		if stage == sshStageRemoteRunning && !errors.As(err, &exitErr) {
			return FilePushResult{}, fmt.Errorf("remote file upload status unknown (connection interrupted before OK_FILE receipt): %w", err)
		}
		return FilePushResult{}, err
	}
	return parseRemoteOKFileLine(out, remoteFilePathFor(cleanDir, actualSHA, safeName), int64(len(data)), actualSHA)
}

func (s *PersistentSSHSender) PushFileReader(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	execTimeout := fileTransferTimeout(file.Size)
	return pushFileReaderWithRunner(ctx, remoteDir, effMax, file, r, func(rctx context.Context, script string, stdin io.Reader) (string, error) {
		out, stage, err := s.runRemoteScriptReaderWithTimeout(rctx, script, stdin, false, execTimeout)
		if err != nil {
			var exitErr *ssh.ExitError
			if stage == sshStageRemoteRunning && !errors.As(err, &exitErr) {
				return "", fmt.Errorf("remote file upload status unknown (connection interrupted before OK_FILE receipt): %w", err)
			}
			return "", err
		}
		return out, nil
	})
}

func (s *PersistentSSHSender) PushFilesBatch(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload) ([]FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	var totalBytes int64
	for _, u := range uploads {
		totalBytes += u.File.Size
	}
	execTimeout := fileTransferTimeout(totalBytes)
	return pushFilesBatchWithRunner(ctx, remoteDir, effMax, uploads, func(rctx context.Context, script string, stdin io.Reader) (string, error) {
		out, stage, err := s.runRemoteScriptReaderWithTimeout(rctx, script, stdin, false, execTimeout)
		if err != nil {
			var exitErr *ssh.ExitError
			if stage == sshStageRemoteRunning && !errors.As(err, &exitErr) {
				return "", fmt.Errorf("remote batch upload status unknown (connection interrupted before OK_FILE receipt): %w", err)
			}
			return "", err
		}
		return out, nil
	})
}

func (s *PersistentSSHSender) SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	uriSHA := sha256Hex(uriList)
	script, err := BuildRemoteSetFilesClipboardScript(s.effectiveDisplay(), remotePaths, len(uriList), uriSHA)
	if err != nil {
		return FilesClipboardResult{}, err
	}
	out, stage, err := s.runRemoteScript(ctx, script, uriList, false)
	if err != nil {
		s.clearCachedDisplay()
		var exitErr *ssh.ExitError
		if stage == sshStageRemoteRunning && !errors.As(err, &exitErr) {
			return FilesClipboardResult{}, fmt.Errorf("remote clipboard commit status unknown (connection interrupted before OK_CLIP receipt): %w", err)
		}
		return FilesClipboardResult{}, err
	}
	res, err := parseRemoteOKClipLine(out, len(uriList), uriSHA)
	if err == nil {
		s.cacheDisplay(res.Display)
	}
	return res, err
}

func (s *PersistentSSHSender) Close() error {
	if s.closeCancel != nil {
		s.closeCancel()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.closed = true
	s.closeClientLocked()
	if s.agentCleanup != nil {
		s.agentCleanup()
		s.agentCleanup = nil
	}
	return nil
}

func (s *PersistentSSHSender) closeClientLocked() {
	s.activeConnID.Store(0)
	if s.keepaliveStop != nil {
		close(s.keepaliveStop)
		s.keepaliveStop = nil
	}
	if s.client != nil {
		_ = s.client.Close()
		s.client = nil
	}
	s.detectedDisplay = ""
}

func (s *PersistentSSHSender) evictClient(client *ssh.Client) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.client == client {
		s.closeClientLocked()
	} else if client != nil {
		_ = client.Close()
	}
}

func (s *PersistentSSHSender) runRemoteScript(ctx context.Context, script string, stdinData []byte, allowIdempotentRetry bool) (string, sshExecStage, error) {
	return s.runRemoteScriptWithTimeout(ctx, script, stdinData, allowIdempotentRetry, 0)
}

func (s *PersistentSSHSender) runRemoteScriptWithTimeout(ctx context.Context, script string, stdinData []byte, allowIdempotentRetry bool, customExecTimeout time.Duration) (string, sshExecStage, error) {
	var stdin io.Reader
	if stdinData != nil {
		stdin = bytes.NewReader(stdinData)
	}
	return s.runRemoteScriptReaderWithTimeout(ctx, script, stdin, allowIdempotentRetry, customExecTimeout)
}

func (s *PersistentSSHSender) runRemoteScriptReaderWithTimeout(ctx context.Context, script string, stdin io.Reader, allowIdempotentRetry bool, customExecTimeout time.Duration) (string, sshExecStage, error) {
	opCtx, cancel := s.effectiveContext(ctx)
	defer cancel()

	var lastErr error
	var lastStage sshExecStage
	for attempt := 0; attempt < 2; attempt++ {
		if err := opCtx.Err(); err != nil {
			if ctx != nil && ctx.Err() != nil {
				return "", lastStage, ctx.Err()
			}
			return "", lastStage, err
		}

		client, wasPooled, err := s.getOrDial(opCtx)
		if err != nil {
			if ctx != nil && ctx.Err() != nil {
				return "", sshStageChannelOpen, ctx.Err()
			}
			return "", sshStageChannelOpen, err
		}

		execTimeout := customExecTimeout
		if execTimeout <= 0 {
			execTimeout = s.defaultExecD
		}
		if execTimeout <= 0 {
			execTimeout = 25 * time.Second
		}
		execCtx, cancelExec := context.WithTimeout(opCtx, execTimeout)
		out, stage, err := execSSHSession(execCtx, client, "sh -c "+shellSingleQuote(script), stdin)
		cancelExec()
		if err == nil {
			s.lastActivity.Store(time.Now().UnixNano())
			return out, stage, nil
		}
		lastErr = err
		lastStage = stage

		// Remote script ran and returned a concrete non-zero exit code: keep the
		// healthy SSH connection pooled and never retry.
		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) {
			s.lastActivity.Store(time.Now().UnixNano())
			return "", stage, err
		}

		// Transport / channel / timeout error: evict the broken or wedged client.
		s.evictClient(client)

		if ctx != nil && ctx.Err() != nil {
			return "", stage, ctx.Err()
		}
		if opCtx.Err() != nil {
			return "", stage, lastErr
		}
		// Only retry once when an idle pooled connection failed before remote commit
		// (or for read-only idempotent Check probes with no consumed stdin).
		if !wasPooled || (stage != sshStageChannelOpen && (!allowIdempotentRetry || stdin != nil)) {
			return "", stage, lastErr
		}
	}
	return "", lastStage, lastErr
}

func (s *PersistentSSHSender) CurrentConnID() uint64 {
	return s.activeConnID.Load()
}

func (s *PersistentSSHSender) ExecRawCommand(
	ctx context.Context,
	command string,
	stdinFactory func() io.Reader,
	maxStdout int,
	maxStderr int,
	allowIdempotentRetry bool,
	customExecTimeout time.Duration,
) (RawExecResult, error) {
	opCtx, cancel := s.effectiveContext(ctx)
	defer cancel()

	var (
		lastRes RawExecResult
		lastErr error
	)
	for attempt := 0; attempt < 2; attempt++ {
		if err := opCtx.Err(); err != nil {
			if ctx != nil && ctx.Err() != nil {
				return lastRes, ctx.Err()
			}
			return lastRes, err
		}

		client, wasPooled, err := s.getOrDial(opCtx)
		if err != nil {
			if ctx != nil && ctx.Err() != nil {
				return RawExecResult{Stage: sshStageChannelOpen}, ctx.Err()
			}
			return RawExecResult{Stage: sshStageChannelOpen}, err
		}
		connID := s.activeConnID.Load()

		execTimeout := customExecTimeout
		if execTimeout <= 0 {
			execTimeout = s.defaultExecD
		}
		if execTimeout <= 0 {
			execTimeout = 25 * time.Second
		}
		var stdin io.Reader
		if stdinFactory != nil {
			stdin = stdinFactory()
		}
		execCtx, cancelExec := context.WithTimeout(opCtx, execTimeout)
		stdout, stderr, stage, err := execRawSSHSession(execCtx, client, command, stdin, maxStdout, maxStderr)
		cancelExec()

		res := RawExecResult{
			Stdout: stdout,
			Stderr: stderr,
			Stage:  stage,
			ConnID: connID,
		}
		if err == nil {
			s.lastActivity.Store(time.Now().UnixNano())
			return res, nil
		}
		lastRes = res
		lastErr = err

		var exitErr *ssh.ExitError
		if errors.As(err, &exitErr) {
			s.lastActivity.Store(time.Now().UnixNano())
			return res, err
		}

		s.evictClient(client)
		if ctx != nil && ctx.Err() != nil {
			return res, ctx.Err()
		}
		if opCtx.Err() != nil {
			return res, lastErr
		}
		if !wasPooled || (stage != sshStageChannelOpen && !allowIdempotentRetry) {
			return res, lastErr
		}
		if !allowIdempotentRetry {
			// For non-idempotent commands (such as macOS commit), do not silently dial a fresh
			// SSH connection without letting the caller re-verify target capabilities first.
			return res, lastErr
		}
	}
	return lastRes, lastErr
}

func execRawSSHSession(
	ctx context.Context,
	client *ssh.Client,
	command string,
	stdin io.Reader,
	maxStdout int,
	maxStderr int,
) ([]byte, []byte, sshExecStage, error) {
	if maxStdout <= 0 {
		maxStdout = MaxRemoteOutputBytes
	}
	if maxStderr <= 0 {
		maxStderr = MaxRemoteOutputBytes
	}
	type openResult struct {
		session *ssh.Session
		err     error
	}
	openCh := make(chan openResult, 1)
	go func() {
		sess, err := client.NewSession()
		openCh <- openResult{session: sess, err: err}
	}()

	var session *ssh.Session
	select {
	case <-ctx.Done():
		_ = client.Close()
		go func() {
			if res := <-openCh; res.session != nil {
				_ = res.session.Close()
			}
		}()
		return nil, nil, sshStageChannelOpen, ctx.Err()
	case res := <-openCh:
		if res.err != nil {
			return nil, nil, sshStageChannelOpen, res.err
		}
		session = res.session
	}
	defer session.Close()

	if stdin != nil {
		session.Stdin = stdin
	}
	stdout := newLimitedBuffer(maxStdout, func() {
		_ = session.Close()
		_ = client.Close()
	})
	stderr := newLimitedBuffer(maxStderr, func() {
		_ = session.Close()
		_ = client.Close()
	})
	session.Stdout = stdout
	session.Stderr = stderr

	done := make(chan error, 1)
	go func() {
		done <- session.Run(command)
	}()

	select {
	case <-ctx.Done():
		_ = session.Close()
		_ = client.Close()
		return nil, stderr.Bytes(), sshStageRemoteRunning, ctx.Err()
	case err := <-done:
		if stdout.Overflowed() || stderr.Overflowed() {
			_ = client.Close()
			return nil, stderr.Bytes(), sshStageRemoteRunning, fmt.Errorf("%w (SSH output exceeded limit)", ErrOutputOverflow)
		}
		return stdout.TakeBytes(), stderr.TakeBytes(), sshStageRemoteRunning, err
	}
}

func execSSHSession(ctx context.Context, client *ssh.Client, command string, stdin io.Reader) (string, sshExecStage, error) {
	type openResult struct {
		session *ssh.Session
		err     error
	}
	openCh := make(chan openResult, 1)
	go func() {
		sess, err := client.NewSession()
		openCh <- openResult{session: sess, err: err}
	}()

	var session *ssh.Session
	select {
	case <-ctx.Done():
		// Closing the underlying client unblocks a hung NewSession() on a half-open connection.
		_ = client.Close()
		go func() {
			if res := <-openCh; res.session != nil {
				_ = res.session.Close()
			}
		}()
		return "", sshStageChannelOpen, ctx.Err()
	case res := <-openCh:
		if res.err != nil {
			return "", sshStageChannelOpen, res.err
		}
		session = res.session
	}
	defer session.Close()

	if stdin != nil {
		session.Stdin = stdin
	}
	stdout := newLimitedBuffer(MaxRemoteOutputBytes, func() {
		_ = session.Close()
		_ = client.Close()
	})
	stderr := newLimitedBuffer(MaxRemoteOutputBytes, func() {
		_ = session.Close()
		_ = client.Close()
	})
	session.Stdout = stdout
	session.Stderr = stderr

	done := make(chan error, 1)
	go func() {
		done <- session.Run(command)
	}()

	select {
	case <-ctx.Done():
		_ = session.Close()
		_ = client.Close()
		return "", sshStageRemoteRunning, ctx.Err()
	case err := <-done:
		if stdout.Overflowed() || stderr.Overflowed() {
			_ = client.Close()
			return "", sshStageRemoteRunning, fmt.Errorf("%w (SSH output > %d bytes)", ErrOutputOverflow, MaxRemoteOutputBytes)
		}
		if err != nil {
			msg := strings.TrimSpace(stderr.String())
			if msg != "" {
				return "", sshStageRemoteRunning, fmt.Errorf("%w: %s", err, msg)
			}
			return "", sshStageRemoteRunning, err
		}
		return stdout.String(), sshStageRemoteRunning, nil
	}
}

func (s *PersistentSSHSender) getOrDial(ctx context.Context) (*ssh.Client, bool, error) {
	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, false, errors.New("SSH sender closed")
	}
	if s.client != nil {
		c := s.client
		s.mu.Unlock()
		return c, true, nil
	}
	s.mu.Unlock()

	s.dialMu.Lock()
	defer s.dialMu.Unlock()

	if err := ctx.Err(); err != nil {
		return nil, false, err
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		return nil, false, errors.New("SSH sender closed")
	}
	if s.client != nil {
		c := s.client
		s.mu.Unlock()
		return c, true, nil
	}
	s.mu.Unlock()

	hkCallback, err := s.hostKeyCallback()
	if err != nil {
		return nil, false, err
	}

	dialAttempt := func() (*ssh.Client, error) {
		handshakeDur := s.defaultHandshakeD
		if handshakeDur <= 0 {
			handshakeDur = 15 * time.Second
		}
		attemptCtx, cancelAttempt := context.WithTimeout(ctx, handshakeDur)
		defer cancelAttempt()
		return s.dialOnce(attemptCtx, hkCallback)
	}

	client, err := dialAttempt()
	if err != nil && ctx.Err() == nil && s.isInteractive() && isSSHAuthError(err) {
		// Step 1: If ssh-agent and unencrypted keys did not authenticate, prompt for
		// passphrases on any encrypted local keys OUTSIDE dialOnce and OUTSIDE s.mu so
		// handshake deadlines and mutexes are never held while waiting on user input.
		s.mu.Lock()
		var encPaths []string
		if !s.encryptedKeysTried && !s.closed && len(s.encryptedKeyPaths) > 0 {
			encPaths = append([]string(nil), s.encryptedKeyPaths...)
		}
		s.mu.Unlock()

		if len(encPaths) > 0 {
			decrypted := s.unlockEncryptedKeysInteractive(ctx, encPaths)
			if ctx.Err() == nil {
				s.mu.Lock()
				s.encryptedKeysTried = true
				if len(decrypted) > 0 {
					s.signers = append(s.signers, decrypted...)
				}
				s.mu.Unlock()
				if len(decrypted) > 0 {
					client, err = dialAttempt()
				}
			}
		}

		// Step 2: If auth still failed, prompt once for an SSH password (again outside dialOnce).
		if err != nil && ctx.Err() == nil && isSSHAuthError(err) {
			s.mu.Lock()
			canPrompt := s.cachedPassword == "" && !s.passwordTried && !s.closed
			s.mu.Unlock()
			if canPrompt {
				pw, perr := s.promptSecret(ctx, fmt.Sprintf("%s@%s password: ", s.resolved.User, s.resolved.Host))
				if perr != nil {
					if ctx.Err() == nil {
						s.mu.Lock()
						s.passwordTried = true
						s.mu.Unlock()
					}
					return nil, false, perr
				}
				s.mu.Lock()
				s.passwordTried = true
				if pw != "" {
					s.cachedPassword = pw
				}
				s.mu.Unlock()
				if pw != "" {
					client, err = dialAttempt()
				}
			}
		}
	}
	if err != nil {
		return nil, false, err
	}

	s.mu.Lock()
	if s.closed {
		s.mu.Unlock()
		_ = client.Close()
		return nil, false, errors.New("SSH sender closed")
	}
	s.client = client
	newID := s.connGen.Add(1)
	s.activeConnID.Store(newID)
	s.lastActivity.Store(time.Now().UnixNano())
	stopCh := make(chan struct{})
	s.keepaliveStop = stopCh
	s.mu.Unlock()

	go s.runKeepalive(client, stopCh)
	return client, false, nil
}

func (s *PersistentSSHSender) isInteractive() bool {
	if s.isInteractiveHook != nil {
		return s.isInteractiveHook()
	}
	return isTerminalInteractive()
}

func (s *PersistentSSHSender) promptSecret(ctx context.Context, prompt string) (string, error) {
	if s.promptSecretHook != nil {
		return s.promptSecretHook(ctx, prompt)
	}
	return promptSecretContext(ctx, prompt)
}

func isHostKeyError(err error) bool {
	if err == nil {
		return false
	}
	var keyErr *knownhosts.KeyError
	if errors.As(err, &keyErr) {
		return true
	}
	return strings.Contains(err.Error(), "known_hosts") || strings.Contains(err.Error(), "HOST IDENTIFICATION")
}

func isSSHAuthError(err error) bool {
	if err == nil || isHostKeyError(err) {
		return false
	}
	msg := strings.ToLower(err.Error())
	return strings.Contains(msg, "unable to authenticate") ||
		strings.Contains(msg, "too many authentication failures") ||
		strings.Contains(msg, "no supported methods remain") ||
		strings.Contains(msg, "no ssh password provided") ||
		strings.Contains(msg, "interactive ssh prompt unsupported")
}

func (s *PersistentSSHSender) dialOnce(ctx context.Context, hkCallback ssh.HostKeyCallback) (*ssh.Client, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}

	s.mu.Lock()
	authMethods, err := s.buildAuthMethodsLocked(ctx)
	s.mu.Unlock()
	if err != nil {
		return nil, err
	}

	handshakeDur := s.defaultHandshakeD
	if handshakeDur <= 0 {
		handshakeDur = 15 * time.Second
	}

	sshCfg := &ssh.ClientConfig{
		User:              s.resolved.User,
		Auth:              authMethods,
		HostKeyCallback:   hkCallback,
		HostKeyAlgorithms: s.preferredKnownHostKeyAlgorithms(),
		Timeout:           handshakeDur,
	}

	addr := s.resolved.Addr()
	var rawConn net.Conn
	if s.dialTCPHook != nil {
		rawConn, err = s.dialTCPHook(ctx, addr)
	} else {
		dialer := &net.Dialer{Timeout: 10 * time.Second, KeepAlive: 30 * time.Second}
		rawConn, err = dialer.DialContext(ctx, "tcp", addr)
	}
	if err != nil {
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		var netErr net.Error
		if errors.As(err, &netErr) && netErr.Timeout() {
			return nil, fmt.Errorf("SSH dial %s: %w (hint: check host/port reachability, bypass local proxy/TUN for LAN IPs, or use --ssh-cmd for ProxyJump/ProxyCommand)", addr, err)
		}
		return nil, fmt.Errorf("SSH dial %s: %w", addr, err)
	}

	// Keep rawConn's socket deadline at handshakeDur rather than shrinking it to ctxDeadline:
	// the ctx.Done() watcher below already unblocks rawConn immediately when ctx expires or
	// is canceled, avoiding a race where netpoller fires "i/o timeout" microseconds before
	// ctx.Err() transitions to context.DeadlineExceeded.
	ctxDeadline, hasCtxDeadline := ctx.Deadline()
	if err := rawConn.SetDeadline(time.Now().Add(handshakeDur)); err != nil {
		_ = rawConn.Close()
		return nil, fmt.Errorf("set SSH handshake deadline: %w", err)
	}

	var connMu sync.Mutex
	handshakeDone := false
	stopWatch := make(chan struct{})
	watchExited := make(chan struct{})
	go func() {
		defer close(watchExited)
		select {
		case <-ctx.Done():
			connMu.Lock()
			if !handshakeDone {
				_ = rawConn.SetDeadline(time.Now())
				_ = rawConn.Close()
			}
			connMu.Unlock()
		case <-stopWatch:
		}
	}()

	sshConn, chans, reqs, err := ssh.NewClientConn(rawConn, addr, sshCfg)

	connMu.Lock()
	handshakeDone = true
	connMu.Unlock()
	close(stopWatch)
	<-watchExited

	if err != nil {
		_ = rawConn.Close()
		if ctxErr := ctx.Err(); ctxErr != nil {
			return nil, ctxErr
		}
		if hasCtxDeadline && !time.Now().Before(ctxDeadline) {
			var netErr net.Error
			if errors.As(err, &netErr) && netErr.Timeout() {
				return nil, context.DeadlineExceeded
			}
		}
		return nil, fmt.Errorf("SSH handshake %s@%s: %w", s.resolved.User, addr, err)
	}

	if err := rawConn.SetDeadline(time.Time{}); err != nil {
		_ = sshConn.Close()
		return nil, fmt.Errorf("clear SSH handshake deadline: %w", err)
	}

	return ssh.NewClient(sshConn, chans, reqs), nil
}

func (s *PersistentSSHSender) runKeepalive(client *ssh.Client, stopCh <-chan struct{}) {
	const (
		idleInterval = 60 * time.Second
		replyTimeout = 10 * time.Second
	)
	idleTimer := time.NewTimer(idleInterval)
	defer idleTimer.Stop()
	replyTimer := time.NewTimer(replyTimeout)
	if !replyTimer.Stop() {
		select {
		case <-replyTimer.C:
		default:
		}
	}
	defer replyTimer.Stop()

	for {
		select {
		case <-stopCh:
			return
		case <-idleTimer.C:
			if last := s.lastActivity.Load(); last > 0 {
				if idle := time.Since(time.Unix(0, last)); idle < idleInterval {
					idleTimer.Reset(idleInterval - idle)
					continue
				}
			}
			done := make(chan error, 1)
			go func() {
				_, _, err := client.SendRequest("keepalive@openssh.com", true, nil)
				done <- err
			}()
			replyTimer.Reset(replyTimeout)
			select {
			case <-stopCh:
				return
			case err := <-done:
				if !replyTimer.Stop() {
					select {
					case <-replyTimer.C:
					default:
					}
				}
				if err != nil {
					s.evictClient(client)
					return
				}
				s.lastActivity.Store(time.Now().UnixNano())
				idleTimer.Reset(idleInterval)
			case <-replyTimer.C:
				s.evictClient(client)
				return
			}
		}
	}
}

func loadIdentityPublicKeySet(paths []string) map[string]struct{} {
	allowed := make(map[string]struct{})
	addPub := func(pub ssh.PublicKey) {
		if pub != nil {
			allowed[string(pub.Marshal())] = struct{}{}
		}
	}
	for _, p := range paths {
		p = strings.TrimSpace(p)
		if p == "" {
			continue
		}
		if b, err := os.ReadFile(p + ".pub"); err == nil {
			if pub, _, _, _, perr := ssh.ParseAuthorizedKey(b); perr == nil {
				addPub(pub)
				continue
			}
		}
		if b, err := os.ReadFile(p); err == nil {
			if pub, _, _, _, perr := ssh.ParseAuthorizedKey(b); perr == nil {
				addPub(pub)
				continue
			}
			if signer, perr := ssh.ParsePrivateKey(b); perr == nil {
				addPub(signer.PublicKey())
			}
		}
	}
	return allowed
}

func (s *PersistentSSHSender) buildAuthMethodsLocked(ctx context.Context) ([]ssh.AuthMethod, error) {
	if !s.signersLoaded {
		s.signers, s.encryptedKeyPaths = s.loadKeySignersLocked(ctx)
		s.signersLoaded = true
	}

	var agentSignersFn func() ([]ssh.Signer, error)
	if s.agentSignersHook != nil {
		agentSignersFn = s.agentSignersHook
	} else if ag, cleanup, err := dialSSHAgent(); err == nil && ag != nil {
		if s.agentCleanup != nil {
			s.agentCleanup()
		}
		s.agentCleanup = cleanup
		agentSignersFn = ag.Signers
	}

	localSigners := append([]ssh.Signer(nil), s.signers...)
	explicitAllowedPubs := loadIdentityPublicKeySet(s.resolved.IdentityFiles)
	hasExplicitIdentities := len(s.resolved.IdentityFiles) > 0
	identitiesOnly := s.resolved.IdentitiesOnly
	skipDefaultIdentities := identitiesOnly || strings.TrimSpace(s.cfg.IdentityFile) != ""
	if skipDefaultIdentities {
		for _, ls := range localSigners {
			if ls != nil && ls.PublicKey() != nil {
				explicitAllowedPubs[string(ls.PublicKey().Marshal())] = struct{}{}
			}
		}
	}

	hasExplicitPassword := s.cachedPassword != ""

	collectOrderedSigners := func(includeGeneric bool) ([]ssh.Signer, error) {
		var agentSigners []ssh.Signer
		if agentSignersFn != nil {
			if list, err := agentSignersFn(); err == nil {
				agentSigners = list
			}
		}
		seenPub := make(map[string]struct{})
		var out []ssh.Signer
		addUnique := func(sig ssh.Signer) {
			if sig == nil || sig.PublicKey() == nil {
				return
			}
			key := string(sig.PublicKey().Marshal())
			if _, ok := seenPub[key]; ok {
				return
			}
			seenPub[key] = struct{}{}
			out = append(out, sig)
		}

		// 1. Agent signers matching configured IdentityFile / -i entries (avoids passphrase prompts).
		if hasExplicitIdentities || skipDefaultIdentities {
			for _, sig := range agentSigners {
				if sig != nil && sig.PublicKey() != nil {
					if _, ok := explicitAllowedPubs[string(sig.PublicKey().Marshal())]; ok {
						addUnique(sig)
					}
				}
			}
			// 2. Local signers loaded from configured IdentityFile / -i entries before generic agent keys.
			for _, sig := range localSigners {
				if sig != nil && sig.PublicKey() != nil {
					if skipDefaultIdentities {
						addUnique(sig)
					} else if _, ok := explicitAllowedPubs[string(sig.PublicKey().Marshal())]; ok {
						addUnique(sig)
					}
				}
			}
		}

		if includeGeneric && !identitiesOnly {
			// 3. Remaining ssh-agent keys.
			for _, sig := range agentSigners {
				addUnique(sig)
			}
			// 4. Remaining default local keys (~/.ssh/id_*).
			for _, sig := range localSigners {
				addUnique(sig)
			}
		}
		return out, nil
	}

	passwordMethods := []ssh.AuthMethod{
		ssh.PasswordCallback(func() (string, error) {
			if err := ctx.Err(); err != nil {
				return "", err
			}
			s.mu.Lock()
			cached := s.cachedPassword
			s.mu.Unlock()
			if cached != "" {
				return cached, nil
			}
			return "", errors.New("no SSH password provided (set CAC_CLIP_SSH_PASSWORD or use key auth)")
		}),
		ssh.KeyboardInteractive(func(user, instruction string, questions []string, echos []bool) ([]string, error) {
			if err := ctx.Err(); err != nil {
				return nil, err
			}
			answers := make([]string, len(questions))
			for i, q := range questions {
				if err := ctx.Err(); err != nil {
					return nil, err
				}
				s.mu.Lock()
				cached := s.cachedPassword
				s.mu.Unlock()
				if cached != "" && strings.Contains(strings.ToLower(q), "password") {
					answers[i] = cached
					continue
				}
				if strings.Contains(strings.ToLower(q), "password") {
					return nil, errors.New("no SSH password provided (set CAC_CLIP_SSH_PASSWORD or use key auth)")
				}
				if !s.isInteractive() {
					return nil, errors.New("interactive SSH prompt unsupported without TTY")
				}
				if echos[i] {
					ans, err := promptPlainContext(ctx, q)
					if err != nil {
						return nil, err
					}
					answers[i] = ans
				} else {
					ans, err := s.promptSecret(ctx, q)
					if err != nil {
						return nil, err
					}
					answers[i] = ans
				}
			}
			return answers, nil
		}),
	}

	var methods []ssh.AuthMethod
	if hasExplicitPassword {
		// When a password was explicitly supplied (e.g. --password-stdin / CAC_CLIP_SSH_PASSWORD),
		// try configured explicit identities first, then password auth BEFORE generic agent keys
		// so workstations with 6+ keys in ssh-agent never trip sshd MaxAuthTries before password auth.
		if hasExplicitIdentities || skipDefaultIdentities {
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				return collectOrderedSigners(false)
			}))
		}
		methods = append(methods, passwordMethods...)
		if !identitiesOnly {
			methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
				return collectOrderedSigners(true)
			}))
		}
	} else {
		methods = append(methods, ssh.PublicKeysCallback(func() ([]ssh.Signer, error) {
			return collectOrderedSigners(true)
		}))
		methods = append(methods, passwordMethods...)
	}

	return methods, nil
}

func (s *PersistentSSHSender) loadKeySignersLocked(ctx context.Context) ([]ssh.Signer, []string) {
	candidates := append([]string{}, s.resolved.IdentityFiles...)
	if !s.resolved.IdentitiesOnly && strings.TrimSpace(s.cfg.IdentityFile) == "" {
		if home, err := os.UserHomeDir(); err == nil && home != "" {
			for _, name := range []string{"id_ed25519", "id_ecdsa", "id_rsa"} {
				p := filepath.Join(home, ".ssh", name)
				if !slices.Contains(candidates, p) {
					candidates = append(candidates, p)
				}
			}
		}
	}

	var (
		signers   []ssh.Signer
		encrypted []string
	)
	seen := make(map[string]struct{})
	for _, path := range candidates {
		if path == "" || ctx.Err() != nil {
			continue
		}
		if _, ok := seen[path]; ok {
			continue
		}
		seen[path] = struct{}{}
		pemBytes, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		signer, err := ssh.ParsePrivateKey(pemBytes)
		if err == nil {
			signers = append(signers, signer)
			continue
		}
		var passErr *ssh.PassphraseMissingError
		if errors.As(err, &passErr) {
			encrypted = append(encrypted, path)
		}
	}
	return signers, encrypted
}

func (s *PersistentSSHSender) unlockEncryptedKeysInteractive(ctx context.Context, paths []string) []ssh.Signer {
	var signers []ssh.Signer
	for _, path := range paths {
		if ctx.Err() != nil {
			break
		}
		pemBytes, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		pass, perr := s.promptSecret(ctx, fmt.Sprintf("Enter passphrase for key %s: ", path))
		if perr != nil {
			break
		}
		if pass == "" {
			continue
		}
		if signer, err2 := ssh.ParsePrivateKeyWithPassphrase(pemBytes, []byte(pass)); err2 == nil {
			signers = append(signers, signer)
		}
	}
	return signers
}

func (s *PersistentSSHSender) hostKeyCallback() (ssh.HostKeyCallback, error) {
	if s.cfg.HostKeyMode == HostKeyIgnore {
		return ssh.InsecureIgnoreHostKey(), nil
	}

	khPath := strings.TrimSpace(s.cfg.KnownHostsPath)
	if khPath == "" {
		return nil, errors.New("known_hosts path is required for SSH host key verification (pass --known-hosts <path>)")
	}

	if _, err := os.Stat(khPath); os.IsNotExist(err) {
		if s.cfg.HostKeyMode == HostKeyStrict {
			return nil, fmt.Errorf("known_hosts file not found at %s", khPath)
		}
		if mkErr := os.MkdirAll(filepath.Dir(khPath), 0700); mkErr != nil {
			return nil, fmt.Errorf("create known_hosts directory for %s: %w", khPath, mkErr)
		}
		f, openErr := os.OpenFile(khPath, os.O_CREATE|os.O_WRONLY, 0600)
		if openErr != nil {
			return nil, fmt.Errorf("initialize known_hosts at %s: %w", khPath, openErr)
		}
		if closeErr := f.Close(); closeErr != nil {
			return nil, fmt.Errorf("initialize known_hosts at %s: %w", khPath, closeErr)
		}
	} else if err != nil {
		return nil, fmt.Errorf("stat known_hosts (%s): %w", khPath, err)
	}

	cb, err := knownhosts.New(khPath)
	if err != nil {
		return nil, fmt.Errorf("load known_hosts (%s): %w", khPath, err)
	}
	if s.cfg.HostKeyMode == HostKeyStrict {
		return cb, nil
	}

	// HostKeyAcceptNew: verify existing keys strictly; on first use for an unknown host,
	// lock, re-read, persist to known_hosts, and fail closed if persistence fails.
	return func(hostname string, remote net.Addr, key ssh.PublicKey) error {
		err := cb(hostname, remote, key)
		if err == nil {
			return nil
		}
		var keyErr *knownhosts.KeyError
		if !errors.As(err, &keyErr) {
			return err
		}
		if _, isCert := key.(*ssh.Certificate); isCert {
			if len(keyErr.Want) > 0 {
				return formatChangedHostKeyError(hostname, khPath, err)
			}
			return fmt.Errorf("SSH host certificate for %s cannot be saved automatically in accept-new mode (add a @cert-authority entry to %s): %w", hostname, khPath, err)
		}
		if len(keyErr.Want) > 0 && hasNonCertAuthorityWant(khPath, keyErr.Want) {
			return formatChangedHostKeyError(hostname, khPath, err)
		}
		return persistAcceptNewHostKey(khPath, hostname, remote, key)
	}, nil
}

func isCertAuthorityLine(khLines []string, lineNum int) bool {
	if lineNum <= 0 || lineNum > len(khLines) {
		return false
	}
	line := strings.TrimSpace(khLines[lineNum-1])
	return strings.HasPrefix(line, "@cert-authority") &&
		(len(line) == len("@cert-authority") || line[len("@cert-authority")] == ' ' || line[len("@cert-authority")] == '\t')
}

func hasNonCertAuthorityWant(khPath string, wants []knownhosts.KnownKey) bool {
	if len(wants) == 0 {
		return false
	}
	rawKH, err := os.ReadFile(khPath)
	if err != nil {
		// Fail closed if known_hosts cannot be re-read.
		return true
	}
	khLines := strings.Split(string(rawKH), "\n")
	for _, want := range wants {
		if !isCertAuthorityLine(khLines, want.Line) {
			return true
		}
	}
	return false
}

var probeDummyHostPubKey = func() ssh.PublicKey {
	var seed [ed25519.SeedSize]byte
	priv := ed25519.NewKeyFromSeed(seed[:])
	pub, _ := ssh.NewPublicKey(priv.Public())
	return pub
}()

// preferredKnownHostKeyAlgorithms inspects known_hosts for existing host key types
// matching the target host (including hashed |1|... and [host]:port entries) and
// returns matching wire algorithms so multi-key sshd servers negotiate the already
// trusted key type instead of triggering false key-mismatch errors.
func (s *PersistentSSHSender) preferredKnownHostKeyAlgorithms() []string {
	if s.cfg.HostKeyMode == HostKeyIgnore || probeDummyHostPubKey == nil {
		return nil
	}
	khPath := strings.TrimSpace(s.cfg.KnownHostsPath)
	if khPath == "" {
		return nil
	}
	return knownHostKeyAlgorithmsForFile(khPath, s.resolved.Host, s.resolved.Port)
}

func knownHostKeyAlgorithmsForFile(khPath, host string, port int) []string {
	cb, err := knownhosts.New(khPath)
	if err != nil {
		return nil
	}
	addr := net.JoinHostPort(host, strconv.Itoa(port))
	var remote net.Addr = &net.TCPAddr{}
	if ip := net.ParseIP(host); ip != nil {
		remote = &net.TCPAddr{IP: ip, Port: port}
	}
	err = cb(addr, remote, probeDummyHostPubKey)
	var keyErr *knownhosts.KeyError
	if !errors.As(err, &keyErr) || len(keyErr.Want) == 0 {
		return nil
	}
	var khLines []string
	if rawKH, rerr := os.ReadFile(khPath); rerr == nil {
		khLines = strings.Split(string(rawKH), "\n")
	}
	var algos []string
	addAlgo := func(a string) {
		if a != "" && !slices.Contains(algos, a) {
			algos = append(algos, a)
		}
	}
	for _, want := range keyErr.Want {
		if want.Key == nil {
			continue
		}
		if isCertAuthorityLine(khLines, want.Line) {
			// A @cert-authority CA key can sign host certificates of any subject key type.
			for _, certAlgo := range []string{
				ssh.CertAlgoED25519v01,
				ssh.CertAlgoECDSA256v01,
				ssh.CertAlgoECDSA384v01,
				ssh.CertAlgoECDSA521v01,
				ssh.CertAlgoRSASHA512v01,
				ssh.CertAlgoRSASHA256v01,
				ssh.CertAlgoRSAv01,
				ssh.CertAlgoSKED25519v01,
				ssh.CertAlgoSKECDSA256v01,
			} {
				addAlgo(certAlgo)
			}
			continue
		}
		kt := want.Key.Type()
		if kt == ssh.KeyAlgoRSA {
			addAlgo(ssh.KeyAlgoRSASHA512)
			addAlgo(ssh.KeyAlgoRSASHA256)
			addAlgo(ssh.KeyAlgoRSA)
		} else {
			addAlgo(kt)
		}
	}
	if len(algos) > 0 {
		// Append standard plain host-key algorithms as lower-priority fallbacks so wildcard
		// @cert-authority entries never prevent connecting to plain-key hosts and rotated
		// server key types reach HostKeyCallback for an actionable mismatch error.
		for _, fallback := range []string{
			ssh.KeyAlgoED25519,
			ssh.KeyAlgoECDSA256,
			ssh.KeyAlgoECDSA384,
			ssh.KeyAlgoECDSA521,
			ssh.KeyAlgoRSASHA512,
			ssh.KeyAlgoRSASHA256,
			ssh.KeyAlgoRSA,
			ssh.KeyAlgoSKED25519,
			ssh.KeyAlgoSKECDSA256,
		} {
			addAlgo(fallback)
		}
	}
	return algos
}

func formatChangedHostKeyError(hostname, khPath string, cause error) error {
	return fmt.Errorf(
		"REMOTE HOST IDENTIFICATION HAS CHANGED for %s (%s): %w\n"+
			"  Fix with: ssh-keygen -R %s\n"+
			"  Or bypass (container rebuild testing): --insecure-ignore-host-key",
		hostname, khPath, cause, knownhosts.Normalize(hostname),
	)
}

func acquireKnownHostsLock(khPath string) (func(), error) {
	lockPath := khPath + ".lock"
	deadline := time.Now().Add(5 * time.Second)
	for {
		f, err := os.OpenFile(lockPath, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
		if err == nil {
			_, _ = fmt.Fprintf(f, "%d\n", os.Getpid())
			_ = f.Close()
			return func() {
				_ = os.Remove(lockPath)
			}, nil
		}
		if !os.IsExist(err) {
			return nil, fmt.Errorf("lock known_hosts (%s): %w", lockPath, err)
		}
		if info, serr := os.Stat(lockPath); serr == nil && time.Since(info.ModTime()) > 30*time.Second {
			_ = os.Remove(lockPath)
			continue
		}
		if time.Now().After(deadline) {
			return nil, fmt.Errorf("timed out acquiring known_hosts lock %s", lockPath)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

func persistAcceptNewHostKey(khPath, hostname string, remote net.Addr, key ssh.PublicKey) error {
	knownHostsMu.Lock()
	defer knownHostsMu.Unlock()

	unlockFile, err := acquireKnownHostsLock(khPath)
	if err != nil {
		return fmt.Errorf("accept-new cannot persist host key for %s: %w", hostname, err)
	}
	defer unlockFile()

	// Re-read known_hosts under lock in case a concurrent connection registered this host first.
	freshCB, err := knownhosts.New(khPath)
	if err != nil {
		return fmt.Errorf("reload known_hosts (%s): %w", khPath, err)
	}
	if err := freshCB(hostname, remote, key); err == nil {
		return nil
	} else {
		var freshKeyErr *knownhosts.KeyError
		if !errors.As(err, &freshKeyErr) {
			return err
		}
		if _, isCert := key.(*ssh.Certificate); isCert {
			if len(freshKeyErr.Want) > 0 {
				return formatChangedHostKeyError(hostname, khPath, err)
			}
			return fmt.Errorf("SSH host certificate for %s cannot be saved automatically in accept-new mode (add a @cert-authority entry to %s): %w", hostname, khPath, err)
		}
		if len(freshKeyErr.Want) > 0 && hasNonCertAuthorityWant(khPath, freshKeyErr.Want) {
			return formatChangedHostKeyError(hostname, khPath, err)
		}
	}

	f, err := os.OpenFile(khPath, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return fmt.Errorf("accept-new failed to open known_hosts (%s) for writing: %w", khPath, err)
	}

	writeErr := func() error {
		info, err := f.Stat()
		if err != nil {
			return err
		}
		needsLeadingNewline := false
		if info.Size() > 0 {
			lastByte := make([]byte, 1)
			if _, err := f.ReadAt(lastByte, info.Size()-1); err != nil {
				return err
			}
			if lastByte[0] != '\n' {
				needsLeadingNewline = true
			}
		}
		if _, err := f.Seek(0, io.SeekEnd); err != nil {
			return err
		}
		line := knownhosts.Line([]string{knownhosts.Normalize(hostname)}, key)
		if needsLeadingNewline {
			line = "\n" + line
		}
		if _, err := io.WriteString(f, line+"\n"); err != nil {
			return err
		}
		return f.Sync()
	}()
	closeErr := f.Close()
	if writeErr != nil {
		return fmt.Errorf("accept-new failed to write host key to %s: %w", khPath, writeErr)
	}
	if closeErr != nil {
		return fmt.Errorf("accept-new failed to close %s: %w", khPath, closeErr)
	}

	verifyCB, err := knownhosts.New(khPath)
	if err != nil {
		return fmt.Errorf("verify persisted known_hosts (%s): %w", khPath, err)
	}
	if err := verifyCB(hostname, remote, key); err != nil {
		return fmt.Errorf("persisted host key verification failed for %s: %w", hostname, err)
	}
	return nil
}

func isTerminalInteractive() bool {
	return term.IsTerminal(int(os.Stdin.Fd()))
}

func promptSecretContext(ctx context.Context, prompt string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	fd := int(os.Stdin.Fd())
	oldState, _ := term.GetState(fd)

	type res struct {
		val string
		err error
	}
	ch := make(chan res, 1)
	go func() {
		defer func() {
			if oldState != nil && ctx.Err() != nil {
				_ = term.Restore(fd, oldState)
			}
		}()
		if ctx.Err() != nil {
			ch <- res{err: ctx.Err()}
			return
		}
		fmt.Fprint(os.Stderr, prompt)
		b, err := term.ReadPassword(fd)
		fmt.Fprintln(os.Stderr)
		if err != nil {
			ch <- res{err: err}
			return
		}
		ch <- res{val: strings.TrimRight(string(b), "\r\n")}
	}()

	select {
	case <-ctx.Done():
		if oldState != nil {
			_ = term.Restore(fd, oldState)
		}
		return "", ctx.Err()
	case r := <-ch:
		return r.val, r.err
	}
}

func promptPlainContext(ctx context.Context, prompt string) (string, error) {
	if err := ctx.Err(); err != nil {
		return "", err
	}
	type res struct {
		val string
		err error
	}
	ch := make(chan res, 1)
	go func() {
		fmt.Fprint(os.Stderr, prompt)
		r := bufio.NewReader(os.Stdin)
		line, err := r.ReadString('\n')
		if err != nil && !errors.Is(err, io.EOF) {
			ch <- res{err: err}
			return
		}
		ch <- res{val: strings.TrimRight(line, "\r\n")}
	}()

	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case r := <-ch:
		return r.val, r.err
	}
}

// SystemSSHSender shells out to the user's native `ssh` binary, passing the
// original target alias and `-T` so ProxyJump, Include, Match, IdentityAgent,
// and HostKeyAlias in ~/.ssh/config work identically to OpenSSH.
type SystemSSHSender struct {
	cfg             SSHConfig
	resolved        ResolvedSSH
	mu              sync.Mutex
	detectedDisplay   string
	detectedDisplayAt time.Time
	controlDir        string
	controlPath     string
	controlInit     bool
	connGen         atomic.Uint64
}

func newSystemSSHSender(cfg SSHConfig, resolved ResolvedSSH) *SystemSSHSender {
	if cfg.SystemSSHBinary == "" {
		cfg.SystemSSHBinary = "ssh"
	}
	s := &SystemSSHSender{cfg: cfg, resolved: resolved}
	s.connGen.Store(1)
	return s
}

func (s *SystemSSHSender) CurrentConnID() uint64 {
	return s.connGen.Load()
}

func (s *SystemSSHSender) ExecRawCommand(
	ctx context.Context,
	command string,
	stdinFactory func() io.Reader,
	maxStdout int,
	maxStderr int,
	_ bool,
	customExecTimeout time.Duration,
) (RawExecResult, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx := ctx
	var cancelTimeout context.CancelFunc
	if customExecTimeout > 0 {
		runCtx, cancelTimeout = context.WithTimeout(ctx, customExecTimeout)
		defer cancelTimeout()
	}
	runCtx, cancelRun := context.WithCancel(runCtx)
	defer cancelRun()

	if maxStdout <= 0 {
		maxStdout = MaxRemoteOutputBytes
	}
	if maxStderr <= 0 {
		maxStderr = MaxRemoteOutputBytes
	}

	_ = s.ensureControlPath()
	args := s.sshArgs(command)
	cmd := exec.CommandContext(runCtx, s.cfg.SystemSSHBinary, args...)
	if stdinFactory != nil {
		cmd.Stdin = stdinFactory()
	}
	stdout := newLimitedBuffer(maxStdout, cancelRun)
	stderr := newLimitedBuffer(maxStderr, cancelRun)
	cmd.Stdout = stdout
	cmd.Stderr = stderr

	connID := s.connGen.Load()
	err := cmd.Run()
	if stdout.Overflowed() || stderr.Overflowed() {
		s.connGen.Add(1)
		return RawExecResult{Stderr: stderr.Bytes(), Stage: sshStageRemoteRunning, ConnID: connID},
			fmt.Errorf("system ssh failed: %w", ErrOutputOverflow)
	}
	if err != nil {
		var exitErr *exec.ExitError
		if !errors.As(err, &exitErr) || exitErr.ExitCode() == 255 {
			// Transport drop or OpenSSH error 255: bump connGen so next call re-verifies capabilities.
			s.connGen.Add(1)
		}
		if ctx.Err() != nil {
			return RawExecResult{Stderr: stderr.Bytes(), Stage: sshStageRemoteRunning, ConnID: connID}, ctx.Err()
		}
		return RawExecResult{Stdout: stdout.TakeBytes(), Stderr: stderr.Bytes(), Stage: sshStageRemoteRunning, ConnID: connID}, err
	}
	return RawExecResult{Stdout: stdout.TakeBytes(), Stderr: stderr.Bytes(), Stage: sshStageRemoteRunning, ConnID: connID}, nil
}

func (s *SystemSSHSender) effectiveDisplay() string {
	if s.cfg.Display != "" {
		return s.cfg.Display
	}
	s.mu.Lock()
	d := s.detectedDisplay
	if d != "" && time.Since(s.detectedDisplayAt) > displayCacheTTL {
		s.detectedDisplay = ""
		s.detectedDisplayAt = time.Time{}
		d = ""
	}
	s.mu.Unlock()
	return d
}

func (s *SystemSSHSender) cacheDisplay(disp string) {
	if s.cfg.Display != "" || disp == "" {
		return
	}
	s.mu.Lock()
	s.detectedDisplay = disp
	s.detectedDisplayAt = time.Now()
	s.mu.Unlock()
}

func (s *SystemSSHSender) clearCachedDisplay() {
	if s.cfg.Display != "" {
		return
	}
	s.mu.Lock()
	s.detectedDisplay = ""
	s.detectedDisplayAt = time.Time{}
	s.mu.Unlock()
}

// ensureControlPath lazily allocates a private 0700 socket directory under /tmp
// (keeping Unix socket path lengths safely under macOS's 104-byte SUN_LEN cap)
// so consecutive OpenSSH invocations multiplex over a single persistent TCP+SSH master.
func (s *SystemSSHSender) ensureControlPath() string {
	if runtime.GOOS == "windows" || filepath.Base(s.cfg.SystemSSHBinary) != "ssh" {
		return ""
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.controlInit {
		return s.controlPath
	}
	s.controlInit = true
	dir, err := os.MkdirTemp("/tmp", "cclip-")
	if err != nil {
		return ""
	}
	_ = os.Chmod(dir, 0700)
	s.controlDir = dir
	s.controlPath = filepath.Join(dir, "m-%C")
	return s.controlPath
}

func (s *SystemSSHSender) Name() string {
	target := s.resolved.OriginalAlias
	if s.resolved.ExplicitPort > 0 {
		target = net.JoinHostPort(target, strconv.Itoa(s.resolved.ExplicitPort))
	}
	if s.resolved.ExplicitUser != "" {
		return fmt.Sprintf("ssh-cmd:%s@%s", s.resolved.ExplicitUser, target)
	}
	return fmt.Sprintf("ssh-cmd:%s", target)
}

func (s *SystemSSHSender) sshArgs(remoteCmd string) []string {
	args := []string{"-T"}
	if s.cfg.SSHConfigPath != "" {
		args = append(args, "-F", expandHomePath(s.cfg.SSHConfigPath))
	}
	if s.cfg.IdentityFile != "" {
		args = append(args, "-i", expandHomePath(s.cfg.IdentityFile))
	}
	if s.resolved.ExplicitUser != "" {
		args = append(args, "-l", s.resolved.ExplicitUser)
	}
	if s.resolved.ExplicitPort > 0 {
		args = append(args, "-p", strconv.Itoa(s.resolved.ExplicitPort))
	}
	if s.cfg.HostKeyMode == HostKeyIgnore {
		// Emit UserKnownHostsFile=none ONLY (OpenSSH uses first-match-wins for -o options,
		// and "none" works across Unix and Windows).
		args = append(args, "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=none")
	} else {
		if s.cfg.KnownHostsPath != "" {
			kh := expandHomePath(s.cfg.KnownHostsPath)
			if strings.ContainsAny(kh, " \t") {
				kh = `"` + kh + `"`
			}
			args = append(args, "-o", "UserKnownHostsFile="+kh)
		}
		if s.cfg.HostKeyModeExplicit {
			if s.cfg.HostKeyMode == HostKeyStrict {
				args = append(args, "-o", "StrictHostKeyChecking=yes")
			} else {
				args = append(args, "-o", "StrictHostKeyChecking=accept-new")
			}
		}
	}
	s.mu.Lock()
	cp := s.controlPath
	s.mu.Unlock()
	if cp != "" {
		args = append(args,
			"-o", "ControlMaster=auto",
			"-o", "ControlPersist=120s",
			"-o", "ControlPath="+cp,
		)
	}
	args = append(args, "--", s.resolved.OriginalAlias)
	if remoteCmd != "" {
		args = append(args, remoteCmd)
	}
	return args
}

func (s *SystemSSHSender) runScript(ctx context.Context, script string, stdinData []byte) (string, error) {
	var stdin io.Reader
	if stdinData != nil {
		stdin = bytes.NewReader(stdinData)
	}
	return s.runScriptReader(ctx, script, stdin)
}

func (s *SystemSSHSender) runScriptReader(ctx context.Context, script string, stdin io.Reader) (string, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	runCtx, cancelRun := context.WithCancel(ctx)
	defer cancelRun()

	_ = s.ensureControlPath()
	args := s.sshArgs("sh -c " + shellSingleQuote(script))
	cmd := exec.CommandContext(runCtx, s.cfg.SystemSSHBinary, args...)
	if stdin != nil {
		cmd.Stdin = stdin
	}
	stdout := newLimitedBuffer(MaxRemoteOutputBytes, cancelRun)
	stderr := newLimitedBuffer(MaxRemoteOutputBytes, cancelRun)
	cmd.Stdout = stdout
	cmd.Stderr = stderr
	err := cmd.Run()
	if stdout.Overflowed() || stderr.Overflowed() {
		return "", fmt.Errorf("system ssh failed: %w (> %d bytes)", ErrOutputOverflow, MaxRemoteOutputBytes)
	}
	if err != nil {
		if ctx.Err() != nil {
			return "", ctx.Err()
		}
		msg := strings.TrimSpace(stderr.String())
		if msg == "" {
			msg = err.Error()
		}
		return "", fmt.Errorf("system ssh failed: %s", msg)
	}
	return stdout.String(), nil
}

func (s *SystemSSHSender) Check(ctx context.Context) (string, error) {
	disp, err := checkWithRunner(ctx, s.effectiveDisplay(), s.runScript)
	if err != nil {
		s.clearCachedDisplay()
		return "", err
	}
	s.cacheDisplay(disp)
	return disp, nil
}

func (s *SystemSSHSender) HasPNG(ctx context.Context, expectedSHA256 string) (string, bool, error) {
	disp, hit, err := hasPNGWithRunner(ctx, s.effectiveDisplay(), expectedSHA256, s.runScript)
	if err != nil {
		s.clearCachedDisplay()
		return "", false, err
	}
	s.cacheDisplay(disp)
	return disp, hit, nil
}

func (s *SystemSSHSender) PushPNG(ctx context.Context, pngData []byte) (PushResult, error) {
	return s.PushPNGWithSHA(ctx, pngData, "")
}

func (s *SystemSSHSender) PushPNGWithSHA(ctx context.Context, pngData []byte, expectedSHA256 string) (PushResult, error) {
	res, err := pushPNGWithRunnerAndSHA(ctx, s.effectiveDisplay(), s.cfg.MaxBytes, pngData, expectedSHA256, s.runScript)
	if err != nil {
		s.clearCachedDisplay()
		return PushResult{}, err
	}
	s.cacheDisplay(res.Display)
	return res, nil
}

func (s *SystemSSHSender) CheckFiles(ctx context.Context, files []RemoteFileSpec, expectedURIListSHA256 string) (RemoteFilesStatus, error) {
	st, err := checkFilesWithRunner(ctx, s.effectiveDisplay(), files, expectedURIListSHA256, s.runScript)
	if err != nil {
		s.clearCachedDisplay()
		return RemoteFilesStatus{}, err
	}
	s.cacheDisplay(st.Display)
	return st, nil
}

func (s *SystemSSHSender) PushFile(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, data []byte) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	return pushFileWithRunner(ctx, remoteDir, effMax, file, data, s.runScript)
}

func (s *SystemSSHSender) PushFileReader(ctx context.Context, remoteDir string, maxFileBytes int64, file PreparedFile, r io.Reader) (FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	return pushFileReaderWithRunner(ctx, remoteDir, effMax, file, r, s.runScriptReader)
}

func (s *SystemSSHSender) PushFilesBatch(ctx context.Context, remoteDir string, maxFileBytes int64, uploads []BatchFileUpload) ([]FilePushResult, error) {
	effMax := maxFileBytes
	if effMax <= 0 {
		effMax = s.cfg.MaxFileBytes
	}
	return pushFilesBatchWithRunner(ctx, remoteDir, effMax, uploads, s.runScriptReader)
}

func (s *SystemSSHSender) SetFilesClipboard(ctx context.Context, remotePaths []string, uriList []byte) (FilesClipboardResult, error) {
	res, err := setFilesClipboardWithRunner(ctx, s.effectiveDisplay(), remotePaths, uriList, s.runScript)
	if err != nil {
		s.clearCachedDisplay()
		return FilesClipboardResult{}, err
	}
	s.cacheDisplay(res.Display)
	return res, nil
}

func (s *SystemSSHSender) Close() error {
	s.connGen.Add(1)
	s.mu.Lock()
	cp := s.controlPath
	dir := s.controlDir
	s.controlPath = ""
	s.controlDir = ""
	s.mu.Unlock()
	if cp != "" {
		exitCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		args := []string{"-O", "exit", "-o", "ControlPath=" + cp}
		if s.cfg.SSHConfigPath != "" {
			args = append(args, "-F", expandHomePath(s.cfg.SSHConfigPath))
		}
		if s.resolved.ExplicitUser != "" {
			args = append(args, "-l", s.resolved.ExplicitUser)
		}
		if s.resolved.ExplicitPort > 0 {
			args = append(args, "-p", strconv.Itoa(s.resolved.ExplicitPort))
		}
		args = append(args, "--", s.resolved.OriginalAlias)
		_ = exec.CommandContext(exitCtx, s.cfg.SystemSSHBinary, args...).Run()
		cancel()
	}
	if dir != "" {
		_ = os.RemoveAll(dir)
	}
	return nil
}
