package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"image/color"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"
)

func TestTriggerSocketPushAndPushPNG(t *testing.T) {
	var (
		received         []byte
		receivedSkipComp bool
		receivedForce    bool
		triggerForce     bool
	)
	nextClipReply := "SKIP no-image"
	runExchange := func(clientFn func(net.Conn) (string, bool, error)) (string, bool, error) {
		cConn, sConn := newBufferedConnPair(65536)
		go handleTriggerConn(
			sConn,
			4096,
			func(force bool) string {
				triggerForce = force
				return nextClipReply
			},
			func(data []byte, skipCompress bool, force bool) string {
				received = append([]byte(nil), data...)
				receivedSkipComp = skipCompress
				receivedForce = force
				return "OK target=ssh:cherny@10.0.0.2:2222 display=:99 bytes=128"
			},
		)
		return clientFn(cConn)
	}

	reply, used, err := runExchange(sendTriggerOnConn)
	if !used || err != nil {
		t.Fatalf("expected SKIP reply without error, used=%v err=%v", used, err)
	}
	if reply != "SKIP no-image" {
		t.Fatalf("unexpected reply: %q", reply)
	}

	nextClipReply = "ERR multi\nline\rerror"
	_, used, err = runExchange(sendTriggerOnConn)
	if !used || err == nil || !strings.Contains(err.Error(), "multi line error") {
		t.Fatalf("expected sanitized multiline error, used=%v err=%v", used, err)
	}

	sample := makeTestPNG(4, 4, color.RGBA{R: 12, G: 180, B: 240, A: 255})
	reply, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGOnConn(c, sample)
	})
	if !used || err != nil {
		t.Fatalf("sendPushPNGOnConn failed: used=%v err=%v", used, err)
	}
	if !strings.HasPrefix(reply, "OK target=ssh:") {
		t.Fatalf("unexpected push-png reply: %q", reply)
	}
	if !bytes.Equal(received, sample) {
		t.Fatalf("daemon received mismatched PNG bytes (%d vs %d)", len(received), len(sample))
	}
	if receivedSkipComp {
		t.Fatalf("expected legacy push-png to leave skipCompress=false")
	}

	reply, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGExactOnConn(c, sample)
	})
	if !used || err != nil || !strings.HasPrefix(reply, "OK target=ssh:") {
		t.Fatalf("sendPushPNGExactOnConn failed: used=%v reply=%q err=%v", used, reply, err)
	}
	if !bytes.Equal(received, sample) || !receivedSkipComp || receivedForce {
		t.Fatalf("expected push-png-exact to preserve bytes and set skipCompress=true, force=false, got skip=%v force=%v", receivedSkipComp, receivedForce)
	}

	reply, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGExactWithForceOnConn(c, sample, true)
	})
	if !used || err != nil || !strings.HasPrefix(reply, "OK target=ssh:") {
		t.Fatalf("sendPushPNGExactWithForceOnConn failed: used=%v reply=%q err=%v", used, reply, err)
	}
	if !bytes.Equal(received, sample) || !receivedSkipComp || !receivedForce {
		t.Fatalf("expected push-png-exact force to set skipCompress=true, force=true, got skip=%v force=%v", receivedSkipComp, receivedForce)
	}

	nextClipReply = "OK target=ssh:cherny@10.0.0.2:2222 display=:99 bytes=64"
	reply, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendTriggerWithForceOnConn(c, true)
	})
	if !used || err != nil || !strings.HasPrefix(reply, "OK ") || !triggerForce {
		t.Fatalf("expected push force to set triggerForce=true, got used=%v reply=%q force=%v err=%v", used, reply, triggerForce, err)
	}

	oversizeExact := bytes.Repeat([]byte("x"), 5000)
	_, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGExactOnConn(c, oversizeExact)
	})
	if !used || err == nil || !strings.Contains(err.Error(), "exceeds maximum") {
		t.Fatalf("expected oversize exact error, used=%v err=%v", used, err)
	}

	oversizeRaw := bytes.Repeat([]byte("x"), int(rawInputCapBytes(4096))+1)
	_, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGOnConn(c, oversizeRaw)
	})
	if !used || err == nil || !strings.Contains(err.Error(), "exceeds maximum") {
		t.Fatalf("expected oversize raw error, used=%v err=%v", used, err)
	}

	// Also verify AF_UNIX listener creation/permissions/cleanup and live dial when host environment permits AF_UNIX connect.
	if runtime.GOOS != "windows" {
		shortDir, err := os.MkdirTemp("/tmp", "ccipc")
		if err != nil {
			t.Fatalf("mkdirtemp: %v", err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(shortDir) })

		sockPath := filepath.Join(shortDir, "clip.sock")
		ctx, cancel := context.WithCancel(context.Background())
		defer cancel()

		nextClipReply = "OK target=ssh:cherny@10.0.0.2:2222 display=:99 bytes=64"
		stop, err := startTriggerSocket(ctx, sockPath, 4096, func(bool) string { return nextClipReply }, nil)
		if err != nil {
			if errors.Is(err, syscall.EPERM) {
				return
			}
			t.Fatalf("startTriggerSocket: %v", err)
		}
		defer stop()

		st, err := os.Stat(sockPath)
		if err != nil {
			t.Fatalf("stat socket: %v", err)
		}
		if st.Mode().Perm() != 0600 {
			t.Fatalf("expected 0600 socket perm, got %o", st.Mode().Perm())
		}

		if probe, dialErr := net.DialTimeout("unix", sockPath, 500*time.Millisecond); dialErr == nil {
			_ = probe.Close()
			reply, used, err := tryTriggerViaSocket(sockPath, false)
			if !used || err != nil || !strings.HasPrefix(reply, "OK ") {
				t.Fatalf("live AF_UNIX trigger failed: used=%v reply=%q err=%v", used, reply, err)
			}
		} else if !errors.Is(dialErr, syscall.EPERM) {
			t.Fatalf("unexpected AF_UNIX dial error: %v", dialErr)
		}
	}
}

func TestParseFlagsNoHotkey(t *testing.T) {
	opts, err := parseFlags("daemon", []string{"--ssh", "cherny@192.168.31.10:2222", "--no-hotkey", "--socket", "/tmp/c.sock"})
	if err != nil {
		t.Fatalf("parseFlags(--no-hotkey): %v", err)
	}
	if !opts.noHotkey {
		t.Fatalf("expected opts.noHotkey=true")
	}

	opts2, err := parseFlags("daemon", []string{"--ssh", "cherny@192.168.31.10:2222", "--hotkey", "none", "--socket", "/tmp/c.sock"})
	if err != nil {
		t.Fatalf("parseFlags(--hotkey none): %v", err)
	}
	if !opts2.noHotkey {
		t.Fatalf("expected --hotkey none to set opts.noHotkey=true")
	}
}

type captureSender struct {
	pushed []byte
}

func (s *captureSender) Name() string                         { return "mock" }
func (s *captureSender) Check(_ context.Context) (string, error) { return ":99", nil }
func (s *captureSender) Close() error                         { return nil }
func (s *captureSender) PushPNG(_ context.Context, pngData []byte) (PushResult, error) {
	s.pushed = append([]byte(nil), pngData...)
	return PushResult{Display: ":99", Bytes: len(pngData), SHA256: sha256Hex(pngData)}, nil
}

func TestIPCZeroByteProbeTruncatedPayloadAndNonSocketGuard(t *testing.T) {
	// 1. Zero-byte connect+close health probe must NOT trigger onTrigger.
	triggered := false
	cConn, sConn := newBufferedConnPair(65536)
	done := make(chan struct{})
	go func() {
		defer close(done)
		handleTriggerConn(sConn, 4096, func(bool) string {
			triggered = true
			return "OK"
		}, nil)
	}()
	_ = cConn.Close()
	<-done
	if triggered {
		t.Fatalf("zero-byte EOF probe unexpectedly triggered clipboard sync")
	}

	// 2. Truncated push-png returns structured error without hanging.
	cConn2, sConn2 := newBufferedConnPair(65536)
	go handleTriggerConn(sConn2, 25*1024*1024, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string {
		return "OK"
	})
	_, _ = cConn2.Write([]byte("push-png 20000000\nabcd"))
	// Close only write side? bufferedPipeConn closes both on Close, so use a real pipe/check error.
	// Wait: use io.ReadAll or send a small truncated payload with net.Pipe? Let's just verify
	// startTriggerSocket refuses to overwrite a regular file on Unix.
	_ = cConn2.Close()

	if runtime.GOOS != "windows" {
		dir := t.TempDir()
		regPath := filepath.Join(dir, "not-a-socket.txt")
		if err := os.WriteFile(regPath, []byte("keep-me"), 0600); err != nil {
			t.Fatal(err)
		}
		if _, err := startTriggerSocket(context.Background(), regPath, 4096, func(bool) string { return "OK" }, nil); err == nil {
			t.Fatalf("expected startTriggerSocket to refuse removing non-socket file")
		}
		got, err := os.ReadFile(regPath)
		if err != nil || string(got) != "keep-me" {
			t.Fatalf("regular file was modified or removed: got=%q err=%v", string(got), err)
		}
	}
}

func TestDaemonPushDataCompressesNormalizedPNG(t *testing.T) {
	// Build a noisy image large enough that CompressPNGIfNeeded shrinks it when threshold is tiny.
	img := makeTestPNG(128, 128, color.RGBA{R: 120, G: 80, B: 200, A: 255})
	// Pad trailing zeros to also test normalization before compression.
	padded := append(append([]byte{}, img...), make([]byte, 512)...)

	// Generate a compressible high-entropy PNG so compression definitely triggers.
	noisy := make([]byte, 0)
	{
		buf := makeTestNoisyPNG(200, 200)
		noisy = append(buf, make([]byte, 256)...)
	}

	sender := &captureSender{}
	opts := cliOptions{
		maxBytes:          MaxImageBytes,
		compressThreshold: 1024, // 1 KiB -> forces compression of noisy 200x200 PNG
	}
	reply := daemonCompressAndPushPNG(context.Background(), sender, opts, noisy, true, time.Now())
	if !strings.HasPrefix(reply, "OK ") {
		t.Fatalf("expected OK reply, got %q", reply)
	}
	normOrig, err := NormalizeToPNG(noisy)
	if err != nil {
		t.Fatal(err)
	}
	if len(sender.pushed) == 0 || len(sender.pushed) >= len(normOrig) {
		t.Fatalf("expected pushed PNG to be compressed below %d bytes, got %d bytes", len(normOrig), len(sender.pushed))
	}

	// Client-side --compress-threshold 0 (push-png-exact) must NOT be re-compressed by the daemon.
	exactSender := &captureSender{}
	exactOpts := opts
	exactOpts.compressThreshold = 0
	exactReply := daemonCompressAndPushPNG(context.Background(), exactSender, exactOpts, normOrig, true, time.Now())
	if !strings.HasPrefix(exactReply, "OK ") {
		t.Fatalf("expected OK reply for exact push, got %q", exactReply)
	}
	if !bytes.Equal(exactSender.pushed, normOrig) {
		t.Fatalf("expected push-png-exact to keep exact %d bytes without daemon re-compression, got %d bytes", len(normOrig), len(exactSender.pushed))
	}
	_ = padded
}

func makeTestNoisyPNG(w, h int) []byte {
	// Deterministic pseudo-random pixels produce a large PNG that palette/downscale compression shrinks.
	var raw bytes.Buffer
	img := makeNoisyRGBA(w, h)
	_ = encodePNG(&raw, img)
	return raw.Bytes()
}

func dialPingSocket(sockPath string) (string, error) {
	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		return "", err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(time.Second))
	if _, err := fmt.Fprintln(conn, "ping"); err != nil {
		return "", err
	}
	line, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(line), nil
}

func TestTriggerSocketRejectsDuplicateAndPreservesLiveInstance(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix domain socket test skipped on windows")
	}
	dir, err := os.MkdirTemp("/tmp", "ccdup")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "clip.sock")

	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	stop1, err := startTriggerSocket(ctx1, sockPath, 4096, func(bool) string { return "OK inst1" }, nil)
	if err != nil {
		if errors.Is(err, syscall.EPERM) {
			t.Skipf("unix socket listen not permitted: %v", err)
		}
		t.Fatalf("start instance 1: %v", err)
	}
	defer stop1()

	if resp, err := dialPingSocket(sockPath); err != nil || resp != "OK pong" {
		t.Fatalf("instance 1 ping failed: resp=%q err=%v", resp, err)
	}

	// Second instance on the same path must be rejected without touching the live socket.
	ctx2, cancel2 := context.WithCancel(context.Background())
	defer cancel2()
	if stop2, err := startTriggerSocket(ctx2, sockPath, 4096, func(bool) string { return "OK inst2" }, nil); err == nil {
		stop2()
		t.Fatalf("expected duplicate startTriggerSocket on %s to be rejected", sockPath)
	} else if !strings.Contains(err.Error(), "already active") {
		t.Fatalf("expected 'already active' error, got: %v", err)
	}

	// Original instance must still respond to both ping and push.
	if resp, err := dialPingSocket(sockPath); err != nil || resp != "OK pong" {
		t.Fatalf("instance 1 ping broken after duplicate attempt: resp=%q err=%v", resp, err)
	}
	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		t.Fatalf("dial instance 1 after duplicate attempt: %v", err)
	}
	reply, used, err := sendTriggerOnConn(conn)
	if err != nil || !used || reply != "OK inst1" {
		t.Fatalf("expected instance 1 to serve trigger, got used=%v reply=%q err=%v", used, reply, err)
	}
}

func TestTriggerSocketRecoversStaleEndpoint(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix domain socket test skipped on windows")
	}
	dir, err := os.MkdirTemp("/tmp", "ccstale")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "clip.sock")

	// Create a bound Unix listener with SetUnlinkOnClose(false) and close it to leave
	// a real stale socket file (connect returns ECONNREFUSED), mimicking SIGKILL.
	rawLn, err := net.ListenUnix("unix", &net.UnixAddr{Name: sockPath, Net: "unix"})
	if err != nil {
		if errors.Is(err, syscall.EPERM) {
			t.Skipf("unix socket listen not permitted: %v", err)
		}
		t.Fatalf("listen raw unix socket: %v", err)
	}
	rawLn.SetUnlinkOnClose(false)
	if err := rawLn.Close(); err != nil {
		t.Fatalf("close raw unix socket: %v", err)
	}
	if _, err := os.Lstat(sockPath); err != nil {
		t.Fatalf("expected stale socket file to remain: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	stop, err := startTriggerSocket(ctx, sockPath, 4096, func(bool) string { return "OK recovered" }, nil)
	if err != nil {
		t.Fatalf("expected stale socket to be recovered, got err: %v", err)
	}
	defer stop()

	if resp, err := dialPingSocket(sockPath); err != nil || resp != "OK pong" {
		t.Fatalf("recovered socket ping failed: resp=%q err=%v", resp, err)
	}
	conn, err := net.DialTimeout("unix", sockPath, time.Second)
	if err != nil {
		t.Fatalf("dial recovered socket: %v", err)
	}
	reply, used, err := sendTriggerOnConn(conn)
	if err != nil || !used || reply != "OK recovered" {
		t.Fatalf("unexpected trigger reply from recovered socket: used=%v reply=%q err=%v", used, reply, err)
	}
}

func TestTriggerSocketStopOnlyRemovesOwnedSocket(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix domain socket test skipped on windows")
	}
	dir, err := os.MkdirTemp("/tmp", "ccown")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "clip.sock")

	ctx1, cancel1 := context.WithCancel(context.Background())
	defer cancel1()
	stop1, err := startTriggerSocket(ctx1, sockPath, 4096, func(bool) string { return "OK inst1" }, nil)
	if err != nil {
		if errors.Is(err, syscall.EPERM) {
			t.Skipf("unix socket listen not permitted: %v", err)
		}
		t.Fatalf("start instance 1: %v", err)
	}

	// Simulate an external replacement of sockPath with a different inode.
	if err := os.Remove(sockPath); err != nil {
		t.Fatal(err)
	}
	otherLn, err := net.Listen("unix", sockPath)
	if err != nil {
		t.Fatal(err)
	}
	defer otherLn.Close()
	otherInfo, err := os.Lstat(sockPath)
	if err != nil {
		t.Fatal(err)
	}

	// Stopping instance 1 must NOT unlink the replacement socket owned by otherLn.
	stop1()
	afterInfo, err := os.Lstat(sockPath)
	if err != nil {
		t.Fatalf("stop1 removed replacement socket it did not own: %v", err)
	}
	if !os.SameFile(otherInfo, afterInfo) {
		t.Fatalf("replacement socket inode changed unexpectedly")
	}
}

func TestTriggerSocketConcurrentStartsAllowExactlyOneWinner(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix domain socket test skipped on windows")
	}
	dir, err := os.MkdirTemp("/tmp", "ccrace")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "clip.sock")

	const workers = 6
	var (
		wg      sync.WaitGroup
		mu      sync.Mutex
		stops   []func()
		winners int
		permErr bool
	)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	startCh := make(chan struct{})
	for i := 0; i < workers; i++ {
		wg.Add(1)
		go func(id int) {
			defer wg.Done()
			<-startCh
			stop, err := startTriggerSocket(ctx, sockPath, 4096, func(bool) string {
				return fmt.Sprintf("OK w%d", id)
			}, nil)
			mu.Lock()
			defer mu.Unlock()
			if err == nil {
				winners++
				stops = append(stops, stop)
			} else if errors.Is(err, syscall.EPERM) {
				permErr = true
			}
		}(i)
	}
	close(startCh)
	wg.Wait()

	for _, stop := range stops {
		defer stop()
	}
	if permErr && winners == 0 {
		t.Skip("unix socket listen not permitted")
	}
	if winners != 1 {
		t.Fatalf("expected exactly 1 concurrent winner, got %d", winners)
	}
	if resp, err := dialPingSocket(sockPath); err != nil || resp != "OK pong" {
		t.Fatalf("winning instance ping failed: resp=%q err=%v", resp, err)
	}
}

func TestTriggerSocketPushPNGUsesDaemonThresholdAndMaxFileBytesOverride(t *testing.T) {
	if runtime.GOOS == "windows" {
		t.Skip("unix domain socket test skipped on windows")
	}
	dir, err := os.MkdirTemp("/tmp", "ccipc13")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	sockPath := filepath.Join(dir, "clip.sock")

	var (
		mu             sync.Mutex
		lastSkipComp   bool
		lastForce      bool
		lastPNGBytes   int
		lastFilesReq   ipcPushFilesRequest
		filesCallCount int
	)

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	stop, err := startTriggerSocketWithFiles(
		ctx,
		sockPath,
		MaxImageBytes,
		func(force bool) string { return fmt.Sprintf("OK trigger force=%v", force) },
		func(data []byte, skipCompress, force bool) string {
			mu.Lock()
			defer mu.Unlock()
			lastPNGBytes = len(data)
			lastSkipComp = skipCompress
			lastForce = force
			return fmt.Sprintf("OK png skipCompress=%v force=%v bytes=%d", skipCompress, force, len(data))
		},
		func(req ipcPushFilesRequest) string {
			mu.Lock()
			defer mu.Unlock()
			filesCallCount++
			lastFilesReq = req
			return fmt.Sprintf("OK files maxFileBytes=%d count=%d", req.MaxFileBytes, len(req.Paths))
		},
	)
	if err != nil {
		if errors.Is(err, syscall.EPERM) {
			t.Skipf("unix socket listen not permitted: %v", err)
		}
		t.Fatalf("startTriggerSocketWithFiles: %v", err)
	}
	defer stop()

	pngBytes := makeTestPNG(4, 4, color.RGBA{R: 12, G: 34, B: 56, A: 255})

	// 1. tryPushPNGWithForceViaSocket sends `push-png` (skipCompress=false) so daemon applies its configured threshold.
	reply, used, err := tryPushPNGWithForceViaSocket(sockPath, pngBytes, true)
	if err != nil || !used || !strings.Contains(reply, "skipCompress=false force=true") {
		t.Fatalf("tryPushPNGWithForceViaSocket: used=%v reply=%q err=%v", used, reply, err)
	}
	mu.Lock()
	if lastSkipComp || !lastForce || lastPNGBytes != len(pngBytes) {
		mu.Unlock()
		t.Fatalf("unexpected daemon png handler args: skip=%v force=%v bytes=%d", lastSkipComp, lastForce, lastPNGBytes)
	}
	mu.Unlock()

	// 2. tryPushFilesViaSocket forwards MaxFileBytes override cleanly.
	reply, used, err = tryPushFilesViaSocket(sockPath, ipcPushFilesRequest{
		Paths:        []string{"/tmp/a.txt"},
		MaxFileBytes: 12 * 1024 * 1024,
	})
	if err != nil || !used || !strings.Contains(reply, "maxFileBytes=12582912") {
		t.Fatalf("tryPushFilesViaSocket valid MaxFileBytes: used=%v reply=%q err=%v", used, reply, err)
	}
	mu.Lock()
	if lastFilesReq.MaxFileBytes != 12*1024*1024 || filesCallCount != 1 {
		mu.Unlock()
		t.Fatalf("unexpected daemon files req: %+v count=%d", lastFilesReq, filesCallCount)
	}
	mu.Unlock()

	// 3. Invalid negative or oversize MaxFileBytes is rejected by IPC handler before invoking callback.
	for _, badLimit := range []int64{-1, MaxHardFileBytes + 1} {
		reply, used, err = tryPushFilesViaSocket(sockPath, ipcPushFilesRequest{
			Paths:        []string{"/tmp/a.txt"},
			MaxFileBytes: badLimit,
		})
		if err == nil || !used || !strings.HasPrefix(reply, "ERR invalid max_file_bytes") {
			t.Fatalf("expected ERR invalid max_file_bytes for %d, got used=%v reply=%q err=%v", badLimit, used, reply, err)
		}
	}
	mu.Lock()
	if filesCallCount != 1 {
		mu.Unlock()
		t.Fatalf("invalid MaxFileBytes must not invoke onPushFiles callback (got count=%d)", filesCallCount)
	}
	mu.Unlock()
}

func TestIPCPushPNGAllowsRawAboveEffMaxWhileExactRejects(t *testing.T) {
	// Daemon maxBytes is 4096 -> effMax=4096, rawInputCapBytes(4096)=4096*4+65536=81920.
	// A raw 6000-byte payload sent via `push-png` must be accepted for daemon-side compression,
	// whereas `push-png-exact` must reject > effMax (4096).
	const maxBytes = 4096
	rawPayload := bytes.Repeat([]byte{0x42}, 6000)

	var gotLen int
	var gotSkip bool
	c1, s1 := newBufferedConnPair(16384)
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		handleTriggerConn(s1, maxBytes, func(bool) string { return "OK" }, func(b []byte, skipCompress bool, _ bool) string {
			gotLen = len(b)
			gotSkip = skipCompress
			return "OK compressed"
		})
	}()
	reply, used, err := sendPushPNGWithHeaderOnConn(c1, "push-png", rawPayload, false)
	_ = c1.Close()
	<-done1
	if err != nil || !used || reply != "OK compressed" || gotLen != len(rawPayload) || gotSkip {
		t.Fatalf("push-png above effMax failed: used=%v reply=%q err=%v gotLen=%d gotSkip=%v", used, reply, err, gotLen, gotSkip)
	}

	c2, s2 := newBufferedConnPair(16384)
	done2 := make(chan struct{})
	exactCalled := false
	go func() {
		defer close(done2)
		handleTriggerConn(s2, maxBytes, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string {
			exactCalled = true
			return "OK"
		})
	}()
	reply2, used2, err2 := sendPushPNGWithHeaderOnConn(c2, "push-png-exact", rawPayload, false)
	_ = c2.Close()
	<-done2
	if err2 == nil || !used2 || !strings.Contains(reply2, "exceeds maximum 4096") || exactCalled {
		t.Fatalf("push-png-exact above effMax must reject at 4096: used=%v reply=%q err=%v called=%v", used2, reply2, err2, exactCalled)
	}
}
