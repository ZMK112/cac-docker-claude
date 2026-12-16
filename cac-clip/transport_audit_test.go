package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"encoding/pem"
	"errors"
	"fmt"
	"image/color"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"golang.org/x/crypto/ssh"
	"golang.org/x/crypto/ssh/knownhosts"
)

type memHalf struct {
	mu       sync.Mutex
	buf      bytes.Buffer
	closed   bool
	notifyCh chan struct{}
}

func newMemHalf() *memHalf {
	return &memHalf{notifyCh: make(chan struct{}, 1)}
}

func (h *memHalf) signal() {
	select {
	case h.notifyCh <- struct{}{}:
	default:
	}
}

type bufferedPipeConn struct {
	rx     *memHalf
	tx     *memHalf
	local  net.Addr
	remote net.Addr

	dlMu      sync.Mutex
	readDL    time.Time
	writeDL   time.Time
	dlChanged chan struct{}
}

func newBufferedConnPair(port int) (net.Conn, net.Conn) {
	aToB := newMemHalf()
	bToA := newMemHalf()
	cAddr := &net.TCPAddr{IP: net.ParseIP("127.0.0.1"), Port: 54000}
	sAddr := &net.TCPAddr{IP: net.ParseIP("127.0.0.1"), Port: port}
	c1 := &bufferedPipeConn{rx: bToA, tx: aToB, local: cAddr, remote: sAddr, dlChanged: make(chan struct{}, 1)}
	c2 := &bufferedPipeConn{rx: aToB, tx: bToA, local: sAddr, remote: cAddr, dlChanged: make(chan struct{}, 1)}
	return c1, c2
}

func (c *bufferedPipeConn) LocalAddr() net.Addr  { return c.local }
func (c *bufferedPipeConn) RemoteAddr() net.Addr { return c.remote }

func (c *bufferedPipeConn) notifyDeadline() {
	select {
	case c.dlChanged <- struct{}{}:
	default:
	}
}

func (c *bufferedPipeConn) SetDeadline(t time.Time) error {
	c.dlMu.Lock()
	c.readDL = t
	c.writeDL = t
	c.dlMu.Unlock()
	c.notifyDeadline()
	return nil
}

func (c *bufferedPipeConn) SetReadDeadline(t time.Time) error {
	c.dlMu.Lock()
	c.readDL = t
	c.dlMu.Unlock()
	c.notifyDeadline()
	return nil
}

func (c *bufferedPipeConn) SetWriteDeadline(t time.Time) error {
	c.dlMu.Lock()
	c.writeDL = t
	c.dlMu.Unlock()
	c.notifyDeadline()
	return nil
}

func (c *bufferedPipeConn) Write(p []byte) (int, error) {
	c.dlMu.Lock()
	wdl := c.writeDL
	c.dlMu.Unlock()
	if !wdl.IsZero() && !time.Now().Before(wdl) {
		return 0, os.ErrDeadlineExceeded
	}
	c.tx.mu.Lock()
	defer c.tx.mu.Unlock()
	if c.tx.closed {
		return 0, io.ErrClosedPipe
	}
	n, _ := c.tx.buf.Write(p)
	c.tx.signal()
	return n, nil
}

func (c *bufferedPipeConn) Read(p []byte) (int, error) {
	for {
		c.rx.mu.Lock()
		if c.rx.buf.Len() > 0 {
			n, _ := c.rx.buf.Read(p)
			if c.rx.buf.Len() > 0 {
				c.rx.signal()
			}
			c.rx.mu.Unlock()
			return n, nil
		}
		closed := c.rx.closed
		c.rx.mu.Unlock()
		if closed {
			return 0, io.EOF
		}

		c.dlMu.Lock()
		rdl := c.readDL
		c.dlMu.Unlock()

		var timerCh <-chan time.Time
		var timer *time.Timer
		if !rdl.IsZero() {
			rem := time.Until(rdl)
			if rem <= 0 {
				return 0, os.ErrDeadlineExceeded
			}
			timer = time.NewTimer(rem)
			timerCh = timer.C
		}

		select {
		case <-c.rx.notifyCh:
		case <-c.dlChanged:
		case <-timerCh:
			return 0, os.ErrDeadlineExceeded
		}
		if timer != nil {
			timer.Stop()
		}
	}
}

func (c *bufferedPipeConn) Close() error {
	c.tx.mu.Lock()
	c.tx.closed = true
	c.tx.signal()
	c.tx.mu.Unlock()

	c.rx.mu.Lock()
	c.rx.closed = true
	c.rx.signal()
	c.rx.mu.Unlock()
	return nil
}

func generateTestHostSigner(t *testing.T) ssh.Signer {
	t.Helper()
	_, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("ed25519.GenerateKey: %v", err)
	}
	signer, err := ssh.NewSignerFromKey(priv)
	if err != nil {
		t.Fatalf("ssh.NewSignerFromKey: %v", err)
	}
	return signer
}

type mockSSHServer struct {
	hostSigner        ssh.Signer
	stallHandshake    atomic.Bool
	stallChannelOpen  atomic.Bool
	dropDuringExec    atomic.Bool
	forcedStdout      string
	useForcedResponse atomic.Bool
	execCount         atomic.Int32
	connCount         atomic.Int32

	mu          sync.Mutex
	activeConns []io.Closer
}

func newMockSSHServer(t *testing.T) *mockSSHServer {
	t.Helper()
	return &mockSSHServer{
		hostSigner: generateTestHostSigner(t),
	}
}

func (m *mockSSHServer) trackCloser(c io.Closer) {
	m.mu.Lock()
	m.activeConns = append(m.activeConns, c)
	m.mu.Unlock()
}

func (m *mockSSHServer) closeAllActiveConns() {
	m.mu.Lock()
	conns := append([]io.Closer{}, m.activeConns...)
	m.activeConns = nil
	m.mu.Unlock()
	for _, c := range conns {
		_ = c.Close()
	}
}

func (m *mockSSHServer) dialHook(port int) func(ctx context.Context, addr string) (net.Conn, error) {
	return func(ctx context.Context, addr string) (net.Conn, error) {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		clientConn, serverConn := newBufferedConnPair(port)
		m.trackCloser(serverConn)
		m.connCount.Add(1)
		go m.serveConn(serverConn)
		return clientConn, nil
	}
}

func (m *mockSSHServer) serveConn(raw net.Conn) {
	defer raw.Close()
	if m.stallHandshake.Load() {
		buf := make([]byte, 64)
		_, _ = raw.Read(buf)
		// Block until client closes rawConn on deadline/cancellation.
		_, _ = io.Copy(io.Discard, raw)
		return
	}

	cfg := &ssh.ServerConfig{
		PasswordCallback: func(c ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
			if string(pass) == "secret" {
				return nil, nil
			}
			return nil, errors.New("bad password")
		},
	}
	cfg.AddHostKey(m.hostSigner)

	sConn, chans, reqs, err := ssh.NewServerConn(raw, cfg)
	if err != nil {
		return
	}
	m.trackCloser(sConn)
	defer sConn.Close()
	go ssh.DiscardRequests(reqs)

	for newChan := range chans {
		if m.stallChannelOpen.Load() {
			// Hold channel open unacknowledged until underlying raw connection closes.
			_, _ = io.Copy(io.Discard, raw)
			return
		}
		if newChan.ChannelType() != "session" {
			_ = newChan.Reject(ssh.UnknownChannelType, "unsupported")
			continue
		}
		ch, requests, err := newChan.Accept()
		if err != nil {
			return
		}
		go m.handleSession(sConn, ch, requests)
	}
}

func (m *mockSSHServer) handleSession(sConn *ssh.ServerConn, ch ssh.Channel, requests <-chan *ssh.Request) {
	defer ch.Close()
	for req := range requests {
		if req.Type != "exec" {
			if req.WantReply {
				_ = req.Reply(false, nil)
			}
			continue
		}
		if req.WantReply {
			_ = req.Reply(true, nil)
		}
		m.execCount.Add(1)

		var payload bytes.Buffer
		_, _ = io.Copy(&payload, ch)

		if m.dropDuringExec.Load() {
			_ = sConn.Close()
			return
		}

		var out string
		if m.useForcedResponse.Load() {
			out = m.forcedStdout
		} else if payload.Len() == 0 {
			out = "READY :99\n"
		} else {
			out = fmt.Sprintf("OK :99 %d %s\n", payload.Len(), sha256Hex(payload.Bytes()))
		}
		_, _ = io.WriteString(ch, out)
		_, _ = ch.SendRequest("exit-status", false, ssh.Marshal(struct{ Status uint32 }{Status: 0}))
		return
	}
}

func newHookedPersistentSender(t *testing.T, srv *mockSSHServer, port int, mode HostKeyMode, khPath string) *PersistentSSHSender {
	t.Helper()
	senderAny, err := NewSSHSender(SSHConfig{
		Target:         fmt.Sprintf("cherny@127.0.0.1:%d", port),
		SSHConfigPath:  filepath.Join(t.TempDir(), "empty_ssh_config"),
		KnownHostsPath: khPath,
		HostKeyMode:    mode,
		Password:       "secret",
	})
	if err != nil {
		t.Fatalf("NewSSHSender: %v", err)
	}
	ps := senderAny.(*PersistentSSHSender)
	ps.dialTCPHook = srv.dialHook(port)
	return ps
}

func isolateSSHTestEnv(t *testing.T) {
	t.Helper()
	isolatedHome := t.TempDir()
	t.Setenv("HOME", isolatedHome)
	t.Setenv("USERPROFILE", isolatedHome)
	t.Setenv("SSH_AUTH_SOCK", "")
}

// S1: Host key policy tests (unknown host, known host, read-only file, key rotation, concurrency, non-default port).
func TestSSHHostKeyPolicy_AcceptNewStrictReadOnlyAndConcurrent(t *testing.T) {
	isolateSSHTestEnv(t)

	// 0. Empty known_hosts path when HOME is unavailable must fail closed.
	emptyHome := os.Getenv("HOME")
	_ = os.Setenv("HOME", "")
	_ = os.Setenv("USERPROFILE", "")
	if _, err := NewSSHSender(SSHConfig{
		Target:      "cherny@127.0.0.1:2222",
		HostKeyMode: HostKeyAcceptNew,
		Password:    "secret",
	}); err == nil {
		t.Fatalf("expected error when known_hosts path cannot be determined in accept-new mode")
	}
	_ = os.Setenv("HOME", emptyHome)
	_ = os.Setenv("USERPROFILE", emptyHome)

	srv := newMockSSHServer(t)
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")

	// 1. Concurrent first-time TOFU connections on non-default port 2222.
	const workers = 8
	var wg sync.WaitGroup
	errs := make(chan error, workers)
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			s := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
			defer s.Close()
			ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			if _, err := s.Check(ctx); err != nil {
				errs <- err
			}
		}()
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent accept-new Check failed: %v", err)
	}

	khBytes, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read persisted known_hosts: %v", err)
	}
	var nonEmptyLines int
	for _, line := range strings.Split(strings.TrimSpace(string(khBytes)), "\n") {
		if strings.TrimSpace(line) != "" {
			nonEmptyLines++
			if !strings.Contains(line, "[127.0.0.1]:2222") {
				t.Fatalf("expected bracketed non-default port in known_hosts line, got %q", line)
			}
		}
	}
	if nonEmptyLines != 1 {
		t.Fatalf("expected exactly 1 deduplicated known_hosts entry after concurrent TOFU, got %d:\n%s", nonEmptyLines, string(khBytes))
	}

	// 2. Strict mode succeeds against persisted known_hosts.
	strictSender := newHookedPersistentSender(t, srv, 2222, HostKeyStrict, khPath)
	defer strictSender.Close()
	if disp, err := strictSender.Check(context.Background()); err != nil || disp != ":99" {
		t.Fatalf("strict mode Check failed: disp=%q err=%v", disp, err)
	}

	// 3. Read-only known_hosts: known host still succeeds, but unknown port/host MUST fail closed!
	if runtime.GOOS != "windows" && os.Geteuid() != 0 {
		roDir := filepath.Join(tmp, "ro-ssh")
		if err := os.MkdirAll(roDir, 0700); err != nil {
			t.Fatal(err)
		}
		roKH := filepath.Join(roDir, "known_hosts")
		if err := os.WriteFile(roKH, khBytes, 0400); err != nil {
			t.Fatal(err)
		}
		// Known host [127.0.0.1]:2222 succeeds even when file is 0400.
		roKnown := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, roKH)
		if _, err := roKnown.Check(context.Background()); err != nil {
			roKnown.Close()
			t.Fatalf("expected known host on read-only known_hosts to succeed, got: %v", err)
		}
		roKnown.Close()

		// Unknown host [127.0.0.1]:2223 MUST fail closed when known_hosts is 0400!
		roUnknown := newHookedPersistentSender(t, srv, 2223, HostKeyAcceptNew, roKH)
		_, roErr := roUnknown.Check(context.Background())
		roUnknown.Close()
		if roErr == nil {
			t.Fatalf("expected accept-new to fail closed when new host key cannot be written to read-only known_hosts")
		}
	}

	// 4. Changed host key is rejected.
	srv.hostSigner = generateTestHostSigner(t)
	rotatedSender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
	defer rotatedSender.Close()
	if _, err := rotatedSender.Check(context.Background()); err == nil || !strings.Contains(err.Error(), "REMOTE HOST IDENTIFICATION HAS CHANGED") {
		t.Fatalf("expected host key change rejection, got: %v", err)
	}
}

// S2: Handshake timeout, channel open cancellation/eviction, recovery, and safe retry rules.
func TestSSHDeadlinesCancellationAndRetrySafety(t *testing.T) {
	isolateSSHTestEnv(t)
	srv := newMockSSHServer(t)
	khPath := filepath.Join(t.TempDir(), "known_hosts")

	// 1. Stalled SSH handshake obeys context timeout instead of hanging indefinitely.
	srv.stallHandshake.Store(true)
	stalledSender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
	defer stalledSender.Close()

	start := time.Now()
	ctxShort, cancelShort := context.WithTimeout(context.Background(), 200*time.Millisecond)
	_, err := stalledSender.Check(ctxShort)
	cancelShort()
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected context.DeadlineExceeded on stalled handshake, got: %v", err)
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("stalled handshake took too long to abort: %s", elapsed)
	}

	// 2. Active Close() unblocks an in-flight stalled handshake immediately.
	closingSender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
	doneCh := make(chan error, 1)
	go func() {
		_, cerr := closingSender.Check(context.Background())
		doneCh <- cerr
	}()
	time.Sleep(60 * time.Millisecond)
	_ = closingSender.Close()
	select {
	case cerr := <-doneCh:
		if cerr == nil {
			t.Fatalf("expected error after Close() interrupted handshake")
		}
	case <-time.After(2 * time.Second):
		t.Fatalf("Close() failed to interrupt in-flight SSH handshake")
	}

	// 3. Handshake recovers -> pooled connection works -> stalled channel open times out & evicts -> subsequent call recovers!
	srv.stallHandshake.Store(false)
	liveSender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
	defer liveSender.Close()

	if disp, err := liveSender.Check(context.Background()); err != nil || disp != ":99" {
		t.Fatalf("initial Check failed: %v", err)
	}
	png1 := makeTestPNG(3, 3, color.RGBA{R: 10, G: 200, B: 30, A: 255})
	if res, err := liveSender.PushPNG(context.Background(), png1); err != nil || res.Bytes != len(png1) {
		t.Fatalf("first PushPNG on pooled connection failed: res=%+v err=%v", res, err)
	}

	// Stall channel open on the pooled connection.
	srv.stallChannelOpen.Store(true)
	ctxChan, cancelChan := context.WithTimeout(context.Background(), 200*time.Millisecond)
	_, err = liveSender.PushPNG(ctxChan, png1)
	cancelChan()
	if !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("expected DeadlineExceeded on stalled NewSession, got: %v", err)
	}

	// Unstall server: evicted pooled connection must dial a fresh connection and succeed.
	srv.stallChannelOpen.Store(false)
	if res, err := liveSender.PushPNG(context.Background(), png1); err != nil || res.Bytes != len(png1) {
		t.Fatalf("expected PushPNG recovery after channel stall eviction, got: %v", err)
	}

	// 4. Idle pooled connection drop BEFORE exec transparently reconnects once on PushPNG.
	srv.closeAllActiveConns()
	beforeExec := srv.execCount.Load()
	if res, err := liveSender.PushPNG(context.Background(), png1); err != nil || res.Bytes != len(png1) {
		t.Fatalf("expected transparent reconnect on stale idle connection, got: %v", err)
	}
	if got := srv.execCount.Load() - beforeExec; got != 1 {
		t.Fatalf("expected exactly 1 remote exec after idle reconnect, got %d", got)
	}

	// 5. Connection drop AFTER remote exec started (missing receipt) must NOT retry PushPNG!
	srv.dropDuringExec.Store(true)
	beforeDropExec := srv.execCount.Load()
	_, dropErr := liveSender.PushPNG(context.Background(), png1)
	if dropErr == nil || !strings.Contains(dropErr.Error(), "commit status unknown") {
		t.Fatalf("expected unknown commit status error on mid-exec disconnect, got: %v", dropErr)
	}
	if got := srv.execCount.Load() - beforeDropExec; got != 1 {
		t.Fatalf("PushPNG must NOT retry when connection drops after remote exec started (exec count delta=%d)", got)
	}
}

// S3: Strict receipt validation tests.
func TestParseRemoteOKLine_StrictValidationAndForcedCommandFailure(t *testing.T) {
	pngData := makeTestPNG(2, 2, color.RGBA{R: 1, G: 2, B: 3, A: 255})
	sha := sha256Hex(pngData)
	sz := len(pngData)

	// Valid receipt (even with an SSH login banner line that doesn't start with OK).
	res, err := parseRemoteOKLine(fmt.Sprintf("Welcome banner\nOK :99 %d %s\n", sz, sha), sz, sha)
	if err != nil {
		t.Fatalf("valid receipt failed: %v", err)
	}
	if res.Display != ":99" || res.Bytes != sz || res.SHA256 != sha {
		t.Fatalf("unexpected PushResult: %+v", res)
	}

	badOutputs := []string{
		"",
		"\n",
		"forced-command exited 0 without receipt\n",
		fmt.Sprintf("OK :99 %d\n", sz),                                         // missing sha256
		fmt.Sprintf("OK :99 %d %s\nOK :99 %d %s\n", sz, sha, sz, sha),         // ambiguous duplicate OK
		fmt.Sprintf("OK :99 %d %s\n", sz-1, sha),                              // byte count mismatch
		fmt.Sprintf("OK :99 %d %s\n", sz, strings.Repeat("0", 64)),            // sha256 mismatch
		fmt.Sprintf("OK bad;disp %d %s\n", sz, sha),                           // invalid display characters
	}
	for i, out := range badOutputs {
		if _, err := parseRemoteOKLine(out, sz, sha); err == nil {
			t.Fatalf("case %d (%q): expected parseRemoteOKLine error, got nil", i, out)
		}
	}

	// End-to-end PushPNG against mock SSH server whose forced command exits 0 without OK receipt.
	isolateSSHTestEnv(t)
	srv := newMockSSHServer(t)
	srv.useForcedResponse.Store(true)
	srv.forcedStdout = ""
	khPath := filepath.Join(t.TempDir(), "known_hosts")
	sender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, khPath)
	defer sender.Close()

	if _, err := sender.PushPNG(context.Background(), pngData); err == nil {
		t.Fatalf("expected PushPNG to fail when remote exits 0 without OK receipt")
	}
}

// S5: Remote POSIX sh script integrity, size cap, dimension cap, truncation & rollback preservation.
func TestBuildRemotePushScript_IntegrityLimitsAndPreservesPreviousImage(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("POSIX sh test runs on Unix hosts")
	}
	shBin, err := exec.LookPath("sh")
	if err != nil {
		t.Skip("sh not found")
	}

	tmp := t.TempDir()
	binDir := filepath.Join(tmp, "bin")
	clipFile := filepath.Join(tmp, "x11-clipboard.png")
	if err := os.MkdirAll(binDir, 0755); err != nil {
		t.Fatal(err)
	}

	// Mock xclip reading/writing clipFile so we verify selection preservation on failures.
	mockXclip := filepath.Join(binDir, "xclip")
	xclipScript := `#!/bin/sh
set -eu
mode=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) mode="in"; shift; file="${1:-}"; [ $# -gt 0 ] && shift || true ;;
    -o) mode="out"; shift ;;
    -display|-selection|-t) shift 2 ;;
    *) shift ;;
  esac
done
if [ "$mode" = "in" ]; then
  cp "$file" "$MOCK_XCLIP_STORE"
  exit 0
elif [ "$mode" = "out" ]; then
  [ -f "$MOCK_XCLIP_STORE" ] || exit 1
  cat "$MOCK_XCLIP_STORE"
  exit 0
fi
exit 1
`
	if err := os.WriteFile(mockXclip, []byte(xclipScript), 0755); err != nil {
		t.Fatal(err)
	}

	runRemote := func(script string, stdin []byte) (string, error) {
		cmd := exec.Command(shBin, "-c", script)
		cmd.Stdin = bytes.NewReader(stdin)
		cmd.Env = append(os.Environ(),
			"PATH="+binDir+string(os.PathListSeparator)+os.Getenv("PATH"),
			"MOCK_XCLIP_STORE="+clipFile,
			"XDG_RUNTIME_DIR="+tmp,
		)
		out, err := cmd.CombinedOutput()
		return string(out), err
	}

	initialPNG := makeTestPNG(4, 4, color.RGBA{R: 20, G: 40, B: 220, A: 255})
	initialSHA := sha256Hex(initialPNG)

	// 1. Valid initial write succeeds and populates mock X11 selection.
	validScript, err := BuildRemotePushScript(":99", len(initialPNG), initialSHA, MaxImageBytes)
	if err != nil {
		t.Fatalf("BuildRemotePushScript: %v", err)
	}
	out, err := runRemote(validScript, initialPNG)
	if err != nil {
		t.Fatalf("valid remote push script failed: %v\nout=%s", err, out)
	}
	if _, err := parseRemoteOKLine(out, len(initialPNG), initialSHA); err != nil {
		t.Fatalf("parseRemoteOKLine failed on valid script output: %v (out=%q)", err, out)
	}

	assertOldImagePreserved := func(label string) {
		t.Helper()
		got, rerr := os.ReadFile(clipFile)
		if rerr != nil {
			t.Fatalf("%s: read preserved clipboard failed: %v", label, rerr)
		}
		if !bytes.Equal(got, initialPNG) {
			t.Fatalf("%s: previous clipboard image was clobbered!", label)
		}
		// Ensure no leaked temporary files remain in tmp.
		matches, _ := filepath.Glob(filepath.Join(tmp, "cac-clip.*"))
		if len(matches) != 0 {
			t.Fatalf("%s: leaked temp files: %v", label, matches)
		}
	}

	secondPNG := makeTestPNG(6, 6, color.RGBA{R: 200, G: 30, B: 30, A: 255})
	secondSHA := sha256Hex(secondPNG)
	secondScript, err := BuildRemotePushScript(":99", len(secondPNG), secondSHA, MaxImageBytes)
	if err != nil {
		t.Fatal(err)
	}

	// 2. Empty input fails and preserves old image.
	if _, err := runRemote(secondScript, nil); err == nil {
		t.Fatalf("expected empty input to fail")
	}
	assertOldImagePreserved("empty-input")

	// 3. Truncated PNG stream (retaining 8-byte PNG signature) fails and preserves old image.
	if _, err := runRemote(secondScript, secondPNG[:32]); err == nil {
		t.Fatalf("expected truncated PNG stream to fail")
	}
	assertOldImagePreserved("truncated-stream")

	// 4. Corrupted byte (SHA-256 mismatch) fails and preserves old image.
	corrupted := append([]byte{}, secondPNG...)
	corrupted[len(corrupted)-15] ^= 0xff
	if _, err := runRemote(secondScript, corrupted); err == nil {
		t.Fatalf("expected SHA-256 mismatch to fail")
	}
	assertOldImagePreserved("sha256-mismatch")

	// 5. Payload exceeding remote maxBytes cap fails and preserves old image.
	smallCapScript, err := BuildRemotePushScript(":99", len(secondPNG), secondSHA, len(secondPNG))
	if err != nil {
		t.Fatal(err)
	}
	overCapPayload := append(append([]byte{}, secondPNG...), []byte("extra")...)
	if _, err := runRemote(smallCapScript, overCapPayload); err == nil {
		t.Fatalf("expected over-cap payload to fail")
	}
	assertOldImagePreserved("over-cap")

	// 6. Oversized dimensions in PNG IHDR (20000x20000) rejected on remote even if hash matches!
	hugeHdr := append([]byte{}, secondPNG...)
	hugeHdr[16], hugeHdr[17], hugeHdr[18], hugeHdr[19] = 0x00, 0x00, 0x4e, 0x20
	hugeHdr[20], hugeHdr[21], hugeHdr[22], hugeHdr[23] = 0x00, 0x00, 0x4e, 0x20
	hugeSHA := sha256Hex(hugeHdr)
	hugeScript, err := BuildRemotePushScript(":99", len(hugeHdr), hugeSHA, MaxImageBytes)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := runRemote(hugeScript, hugeHdr); err == nil {
		t.Fatalf("expected remote IHDR dimension check to reject 20000x20000 PNG")
	}
	assertOldImagePreserved("oversized-dimensions")
}

type fakeTimeoutNetErr struct{}

func (fakeTimeoutNetErr) Error() string   { return "dial tcp 192.168.31.163:2222: i/o timeout" }
func (fakeTimeoutNetErr) Timeout() bool   { return true }
func (fakeTimeoutNetErr) Temporary() bool { return true }

func TestSSHInteractivePrompt_SkipsOnTCPDialFailureAndSurvivesSlowPasswordEntry(t *testing.T) {
	isolateSSHTestEnv(t)
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")

	// 1. TCP dial timeout MUST NOT trigger an interactive password prompt.
	senderAny, err := NewSSHSender(SSHConfig{
		Target:         "cherny@192.168.31.163:2222",
		SSHConfigPath:  "/dev/null",
		KnownHostsPath: khPath,
		HostKeyMode:    HostKeyAcceptNew,
	})
	if err != nil {
		t.Fatalf("NewSSHSender(dial-fail): %v", err)
	}
	dialFailSender := senderAny.(*PersistentSSHSender)
	defer dialFailSender.Close()

	var dialPrompts atomic.Int32
	dialFailSender.isInteractiveHook = func() bool { return true }
	dialFailSender.promptSecretHook = func(ctx context.Context, prompt string) (string, error) {
		dialPrompts.Add(1)
		return "should-not-be-asked", nil
	}
	dialFailSender.dialTCPHook = func(ctx context.Context, addr string) (net.Conn, error) {
		return nil, fakeTimeoutNetErr{}
	}

	_, dialErr := dialFailSender.Check(context.Background())
	if dialErr == nil || !strings.Contains(dialErr.Error(), "SSH dial") || !strings.Contains(dialErr.Error(), "--ssh-cmd") {
		t.Fatalf("expected SSH dial timeout error with actionable hint, got: %v", dialErr)
	}
	if dialPrompts.Load() != 0 {
		t.Fatalf("expected zero password prompts when TCP dial failed, got %d", dialPrompts.Load())
	}

	// 2. Slow interactive password entry (> defaultHandshakeD) must still succeed
	// because prompting runs outside dialOnce and retry gets a fresh handshake deadline.
	srv := newMockSSHServer(t)
	slowAny, err := NewSSHSender(SSHConfig{
		Target:         "cherny@127.0.0.1:2222",
		SSHConfigPath:  "/dev/null",
		KnownHostsPath: khPath,
		HostKeyMode:    HostKeyAcceptNew,
	})
	if err != nil {
		t.Fatalf("NewSSHSender(slow-pw): %v", err)
	}
	slowSender := slowAny.(*PersistentSSHSender)
	defer slowSender.Close()
	slowSender.dialTCPHook = srv.dialHook(2222)
	slowSender.defaultHandshakeD = 800 * time.Millisecond
	slowSender.isInteractiveHook = func() bool { return true }

	var slowPrompts atomic.Int32
	slowSender.promptSecretHook = func(ctx context.Context, prompt string) (string, error) {
		slowPrompts.Add(1)
		time.Sleep(1050 * time.Millisecond) // deliberately exceeds defaultHandshakeD (800ms)
		return "secret", nil
	}

	disp, err := slowSender.Check(context.Background())
	if err != nil || disp != ":99" {
		t.Fatalf("expected slow interactive password login to succeed, got disp=%q err=%v", disp, err)
	}
	if slowPrompts.Load() != 1 {
		t.Fatalf("expected exactly 1 password prompt, got %d", slowPrompts.Load())
	}
}

// Optional live-container E2E helper triggered by scripts/integration-docker.sh via CAC_CLIP_LIVE_SSH_TARGET.
func TestLiveContainerSSHPersistentMultiPushAndReconnect(t *testing.T) {
	target := os.Getenv("CAC_CLIP_LIVE_SSH_TARGET")
	if target == "" {
		t.Skip("CAC_CLIP_LIVE_SSH_TARGET not set")
	}
	khPath := os.Getenv("CAC_CLIP_LIVE_KNOWN_HOSTS")
	keyPath := os.Getenv("CAC_CLIP_LIVE_IDENTITY")
	dropCmd := os.Getenv("CAC_CLIP_LIVE_DROP_CMD")

	senderAny, err := NewSSHSender(SSHConfig{
		Target:         target,
		IdentityFile:   keyPath,
		SSHConfigPath:  "/dev/null",
		KnownHostsPath: khPath,
		HostKeyMode:    HostKeyStrict,
	})
	if err != nil {
		t.Fatalf("NewSSHSender: %v", err)
	}
	defer senderAny.Close()

	// Multiple pushes over the exact same pooled SSH connection.
	for i := 0; i < 3; i++ {
		img := makeTestPNG(4+i, 4+i, color.RGBA{R: uint8(30 * (i + 1)), G: 120, B: 200, A: 255})
		res, err := senderAny.PushPNG(context.Background(), img)
		if err != nil {
			t.Fatalf("multi-push #%d failed: %v", i+1, err)
		}
		if res.Bytes != len(img) || res.SHA256 != sha256Hex(img) {
			t.Fatalf("multi-push #%d unexpected receipt: %+v", i+1, res)
		}
	}

	// Simulate abrupt server-side SSH connection drop (e.g. gateway hot-restart) and verify transparent reconnect.
	if dropCmd != "" {
		out, err := exec.Command("sh", "-c", dropCmd).CombinedOutput()
		if err != nil {
			t.Fatalf("drop command failed: %v (%s)", err, string(out))
		}
		imgAfter := makeTestPNG(8, 8, color.RGBA{R: 240, G: 90, B: 20, A: 255})
		var lastErr error
		for attempt := 0; attempt < 15; attempt++ {
			res, err := senderAny.PushPNG(context.Background(), imgAfter)
			if err == nil && res.SHA256 == sha256Hex(imgAfter) {
				lastErr = nil
				break
			}
			lastErr = err
			time.Sleep(300 * time.Millisecond)
		}
		if lastErr != nil {
			t.Fatalf("failed to recover and push after gateway restart: %v", lastErr)
		}
	}
}

func TestKnownHostKeyAlgorithmsPrioritizesStoredKeyTypes(t *testing.T) {
	dir := t.TempDir()
	khPath := filepath.Join(dir, "known_hosts")

	rsaPriv, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatalf("rsa key: %v", err)
	}
	rsaPub, err := ssh.NewPublicKey(&rsaPriv.PublicKey)
	if err != nil {
		t.Fatalf("rsa ssh pub: %v", err)
	}
	ecPriv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("ecdsa key: %v", err)
	}
	ecPub, err := ssh.NewPublicKey(&ecPriv.PublicKey)
	if err != nil {
		t.Fatalf("ecdsa ssh pub: %v", err)
	}

	lineRSA := knownhosts.Line([]string{"[10.1.2.3]:2222"}, rsaPub)
	hashedHost := knownhosts.HashHostname("[10.1.2.4]:2222")
	lineEC := knownhosts.Line([]string{hashedHost}, ecPub)
	lineCA := "@cert-authority [10.1.2.5]:2222 " + strings.TrimSpace(string(ssh.MarshalAuthorizedKey(ecPub)))
	if err := os.WriteFile(khPath, []byte(lineRSA+"\n"+lineEC+"\n"+lineCA+"\n"), 0600); err != nil {
		t.Fatalf("write known_hosts: %v", err)
	}

	rsaAlgos := knownHostKeyAlgorithmsForFile(khPath, "10.1.2.3", 2222)
	if !slices.Contains(rsaAlgos, ssh.KeyAlgoRSASHA256) || !slices.Contains(rsaAlgos, ssh.KeyAlgoRSA) {
		t.Fatalf("expected RSA algorithms for RSA known_hosts entry, got %v", rsaAlgos)
	}
	ecAlgos := knownHostKeyAlgorithmsForFile(khPath, "10.1.2.4", 2222)
	if !slices.Contains(ecAlgos, ssh.KeyAlgoECDSA256) {
		t.Fatalf("expected ECDSA-256 algorithm for hashed known_hosts entry, got %v", ecAlgos)
	}
	caAlgos := knownHostKeyAlgorithmsForFile(khPath, "10.1.2.5", 2222)
	if !slices.Contains(caAlgos, ssh.CertAlgoED25519v01) || !slices.Contains(caAlgos, ssh.CertAlgoECDSA256v01) {
		t.Fatalf("expected OpenSSH cert algorithms for @cert-authority entry, got %v", caAlgos)
	}
	t.Setenv("CAC_CLIP_COMPRESS_THRESHOLD", "invalid-threshold")
	if _, err := parseFlags("version", []string{"--short"}); err != nil {
		t.Fatalf("version subcommand must ignore invalid CAC_CLIP_COMPRESS_THRESHOLD: %v", err)
	}
	if unknownAlgos := knownHostKeyAlgorithmsForFile(khPath, "10.1.2.99", 2222); len(unknownAlgos) != 0 {
		t.Fatalf("expected nil/empty algorithms for unknown host, got %v", unknownAlgos)
	}
}

func TestCancelledPasswordPromptDoesNotLatchPasswordTried(t *testing.T) {
	isolateSSHTestEnv(t)
	srv := newMockSSHServer(t)
	defer srv.closeAllActiveConns()

	senderAny, err := NewSSHSender(SSHConfig{
		Target:         "cherny@127.0.0.1:2222",
		SSHConfigPath:  filepath.Join(t.TempDir(), "empty_ssh_config"),
		KnownHostsPath: filepath.Join(t.TempDir(), "known_hosts"),
		HostKeyMode:    HostKeyIgnore,
		Display:        ":99",
	})
	if err != nil {
		t.Fatalf("NewSSHSender: %v", err)
	}
	sender := senderAny.(*PersistentSSHSender)
	defer sender.Close()

	sender.dialTCPHook = srv.dialHook(2222)
	sender.isInteractiveHook = func() bool { return true }
	var promptCalls atomic.Int32
	sender.promptSecretHook = func(ctx context.Context, _ string) (string, error) {
		n := promptCalls.Add(1)
		if n == 1 {
			<-ctx.Done()
			return "", ctx.Err()
		}
		return "secret", nil
	}

	// First attempt cancels while waiting on password prompt: must NOT latch passwordTried.
	shortCtx, cancel := context.WithTimeout(context.Background(), 30*time.Millisecond)
	defer cancel()
	if _, _, err := sender.getOrDial(shortCtx); err == nil {
		t.Fatalf("expected cancelled context error on first prompt")
	}

	// Second attempt must prompt again and authenticate cleanly.
	if _, _, err := sender.getOrDial(context.Background()); err != nil {
		t.Fatalf("expected second attempt to re-prompt and succeed, got: %v", err)
	}
	if promptCalls.Load() != 2 {
		t.Fatalf("expected 2 prompt calls, got %d", promptCalls.Load())
	}
}

func TestWildcardCertAuthorityKnownHostsAllowsPlainHostAcceptNewAndFallbackAlgos(t *testing.T) {
	dir := t.TempDir()
	khPath := filepath.Join(dir, "known_hosts")

	_, caPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caPub, err := ssh.NewPublicKey(caPriv.Public())
	if err != nil {
		t.Fatal(err)
	}
	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostPub, err := ssh.NewPublicKey(hostPriv.Public())
	if err != nil {
		t.Fatal(err)
	}
	_, otherPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	otherPub, err := ssh.NewPublicKey(otherPriv.Public())
	if err != nil {
		t.Fatal(err)
	}

	lineCA := "@cert-authority * " + strings.TrimSpace(string(ssh.MarshalAuthorizedKey(caPub)))
	lineCA2222 := "@cert-authority [*]:2222 " + strings.TrimSpace(string(ssh.MarshalAuthorizedKey(caPub)))
	if err := os.WriteFile(khPath, []byte(lineCA+"\n"+lineCA2222+"\n"), 0600); err != nil {
		t.Fatal(err)
	}

	// 1. knownHostKeyAlgorithmsForFile prioritizes cert algos AND still includes plain fallback algos
	//    for both standard port 22 (`@cert-authority *`) and custom port (`@cert-authority [*]:2222`).
	for _, port := range []int{22, 2222} {
		algos := knownHostKeyAlgorithmsForFile(khPath, "10.9.8.7", port)
		if len(algos) == 0 || !slices.Contains(algos, ssh.CertAlgoED25519v01) || !slices.Contains(algos, ssh.KeyAlgoED25519) {
			t.Fatalf("port %d: expected both cert and plain fallback algos for @cert-authority, got %v", port, algos)
		}
		certIdx := slices.Index(algos, ssh.CertAlgoED25519v01)
		plainIdx := slices.Index(algos, ssh.KeyAlgoED25519)
		if certIdx > plainIdx {
			t.Fatalf("port %d: expected cert algo prioritized before plain fallback, got %v", port, algos)
		}
	}

	// 2. HostKeyAcceptNew accepts & persists a brand-new plain host key alongside `@cert-authority *`.
	s := &PersistentSSHSender{
		cfg: SSHConfig{
			KnownHostsPath: khPath,
			HostKeyMode:    HostKeyAcceptNew,
		},
	}
	cb, err := s.hostKeyCallback()
	if err != nil {
		t.Fatalf("hostKeyCallback: %v", err)
	}
	remote := &net.TCPAddr{IP: net.ParseIP("10.9.8.7"), Port: 22}
	if err := cb("10.9.8.7:22", remote, hostPub); err != nil {
		t.Fatalf("expected HostKeyAcceptNew to accept plain host key with @cert-authority * present, got: %v", err)
	}

	// 3. Subsequent mismatch against the now-persisted plain key MUST fail with REMOTE HOST IDENTIFICATION HAS CHANGED.
	cb2, err := s.hostKeyCallback()
	if err != nil {
		t.Fatalf("hostKeyCallback(2): %v", err)
	}
	if err := cb2("10.9.8.7:22", remote, otherPub); err == nil || !strings.Contains(err.Error(), "REMOTE HOST IDENTIFICATION HAS CHANGED") {
		t.Fatalf("expected REMOTE HOST IDENTIFICATION HAS CHANGED for mismatched plain key, got: %v", err)
	}
}

func TestHostKeyAcceptNew_RejectsUntrustedCertificateWithoutCorruptingKnownHosts(t *testing.T) {
	isolateSSHTestEnv(t)
	tmp := t.TempDir()
	khPath := filepath.Join(tmp, "known_hosts")

	_, caPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	caSigner, err := ssh.NewSignerFromKey(caPriv)
	if err != nil {
		t.Fatal(err)
	}
	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostPub, err := ssh.NewPublicKey(hostPriv.Public())
	if err != nil {
		t.Fatal(err)
	}
	cert := &ssh.Certificate{
		Key:             hostPub,
		CertType:        ssh.HostCert,
		KeyId:           "host-1",
		ValidPrincipals: []string{"10.9.8.9"},
		ValidAfter:      uint64(time.Now().Add(-time.Hour).Unix()),
		ValidBefore:     uint64(time.Now().Add(time.Hour).Unix()),
	}
	if err := cert.SignCert(rand.Reader, caSigner); err != nil {
		t.Fatal(err)
	}

	s := &PersistentSSHSender{
		cfg: SSHConfig{
			KnownHostsPath: khPath,
			HostKeyMode:    HostKeyAcceptNew,
		},
	}
	cb, err := s.hostKeyCallback()
	if err != nil {
		t.Fatalf("hostKeyCallback: %v", err)
	}
	remote := &net.TCPAddr{IP: net.ParseIP("10.9.8.9"), Port: 22}
	err = cb("10.9.8.9:22", remote, cert)
	if err == nil || (!strings.Contains(err.Error(), "@cert-authority") && !strings.Contains(err.Error(), "no authorities for hostname")) {
		t.Fatalf("expected host certificate rejection, got: %v", err)
	}
	// Also verify persistAcceptNewHostKey itself refuses to persist *ssh.Certificate directly.
	if perr := persistAcceptNewHostKey(khPath, "10.9.8.9:22", remote, cert); perr == nil {
		t.Fatalf("expected persistAcceptNewHostKey to reject *ssh.Certificate")
	}
	raw, err := os.ReadFile(khPath)
	if err != nil {
		t.Fatalf("read known_hosts: %v", err)
	}
	if strings.TrimSpace(string(raw)) != "" {
		t.Fatalf("known_hosts was corrupted by untrusted certificate in accept-new mode: %q", string(raw))
	}
}

func TestSSHIdentitiesOnlyAndExplicitAuthBeatManyAgentKeys(t *testing.T) {
	isolateSSHTestEnv(t)
	tmp := t.TempDir()

	// Generate host key, target client key, and 8 unrelated dummy agent keys (> OpenSSH MaxAuthTries=6).
	_, hostPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	hostSigner, err := ssh.NewSignerFromKey(hostPriv)
	if err != nil {
		t.Fatal(err)
	}
	_, targetPriv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	targetSigner, err := ssh.NewSignerFromKey(targetPriv)
	if err != nil {
		t.Fatal(err)
	}
	pemBlock, err := ssh.MarshalPrivateKey(targetPriv, "")
	if err != nil {
		t.Fatal(err)
	}
	targetKeyPath := filepath.Join(tmp, "cac_target_key")
	if err := os.WriteFile(targetKeyPath, pem.EncodeToMemory(pemBlock), 0600); err != nil {
		t.Fatal(err)
	}

	var dummyAgentSigners []ssh.Signer
	for i := 0; i < 8; i++ {
		_, priv, gerr := ed25519.GenerateKey(rand.Reader)
		if gerr != nil {
			t.Fatal(gerr)
		}
		sig, serr := ssh.NewSignerFromKey(priv)
		if serr != nil {
			t.Fatal(serr)
		}
		dummyAgentSigners = append(dummyAgentSigners, sig)
	}

	runHandshake := func(t *testing.T, cfg SSHConfig, acceptKey bool, acceptPass string) int {
		t.Helper()
		var keyAttempts atomic.Int32
		srvCfg := &ssh.ServerConfig{
			MaxAuthTries: 6,
			PublicKeyCallback: func(conn ssh.ConnMetadata, key ssh.PublicKey) (*ssh.Permissions, error) {
				keyAttempts.Add(1)
				if acceptKey && bytes.Equal(key.Marshal(), targetSigner.PublicKey().Marshal()) {
					return &ssh.Permissions{}, nil
				}
				return nil, errors.New("key rejected")
			},
			PasswordCallback: func(conn ssh.ConnMetadata, pass []byte) (*ssh.Permissions, error) {
				if acceptPass != "" && string(pass) == acceptPass {
					return &ssh.Permissions{}, nil
				}
				return nil, errors.New("password rejected")
			},
		}
		srvCfg.AddHostKey(hostSigner)

		ln, lerr := net.Listen("tcp", "127.0.0.1:0")
		if lerr != nil {
			t.Fatalf("net.Listen: %v", lerr)
		}
		defer ln.Close()
		go func() {
			for {
				sConn, aerr := ln.Accept()
				if aerr != nil {
					return
				}
				go func(c net.Conn) {
					defer c.Close()
					sc, chans, reqs, serr := ssh.NewServerConn(c, srvCfg)
					if serr != nil {
						return
					}
					defer sc.Close()
					go ssh.DiscardRequests(reqs)
					for nc := range chans {
						_ = nc.Reject(ssh.Prohibited, "test")
					}
				}(sConn)
			}
		}()

		senderAny, err := NewSSHSender(cfg)
		if err != nil {
			t.Fatalf("NewSSHSender: %v", err)
		}
		ps := senderAny.(*PersistentSSHSender)
		ps.agentSignersHook = func() ([]ssh.Signer, error) { return dummyAgentSigners, nil }
		ps.dialTCPHook = func(ctx context.Context, addr string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", ln.Addr().String())
		}
		defer ps.Close()

		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		ps.dialMu.Lock()
		client, err := ps.dialOnce(ctx, ssh.InsecureIgnoreHostKey())
		ps.dialMu.Unlock()
		if err != nil {
			t.Fatalf("dialOnce failed (keyAttempts=%d): %v", keyAttempts.Load(), err)
		}
		_ = client.Close()
		return int(keyAttempts.Load())
	}

	// 1. IdentitiesOnly yes + IdentityFile ignores all 8 unrelated agent keys (1 attempt).
	cfgPath := filepath.Join(tmp, "ssh_config")
	if err := os.WriteFile(cfgPath, []byte(fmt.Sprintf("Host box\n  HostName 127.0.0.1\n  Port 2222\n  IdentitiesOnly yes\n  IdentityFile %s\n", targetKeyPath)), 0600); err != nil {
		t.Fatal(err)
	}
	if n := runHandshake(t, SSHConfig{Target: "box", SSHConfigPath: cfgPath, HostKeyMode: HostKeyIgnore}, true, ""); n != 1 {
		t.Fatalf("IdentitiesOnly+IdentityFile: expected 1 key attempt, got %d", n)
	}

	// 2. Explicit -i identity file is tried BEFORE 8 dummy agent keys (1 attempt).
	emptyCfg := filepath.Join(tmp, "empty_config")
	if err := os.WriteFile(emptyCfg, nil, 0600); err != nil {
		t.Fatal(err)
	}
	if n := runHandshake(t, SSHConfig{Target: "cherny@127.0.0.1:2222", SSHConfigPath: emptyCfg, IdentityFile: targetKeyPath, HostKeyMode: HostKeyIgnore}, true, ""); n != 1 {
		t.Fatalf("explicit -i: expected 1 key attempt before agent keys, got %d", n)
	}

	// 3. Explicit password auth succeeds before 8 dummy agent keys (0 key attempts).
	if n := runHandshake(t, SSHConfig{Target: "cherny@127.0.0.1:2222", SSHConfigPath: emptyCfg, Password: "pw-ok", HostKeyMode: HostKeyIgnore}, false, "pw-ok"); n != 0 {
		t.Fatalf("explicit password: expected 0 agent key attempts before password auth, got %d", n)
	}

	// 4. isSSHAuthError recognizes "too many authentication failures".
	if !isSSHAuthError(errors.New("ssh: disconnect, reason 2: Too many authentication failures")) {
		t.Fatalf("expected isSSHAuthError to match Too many authentication failures")
	}
}
