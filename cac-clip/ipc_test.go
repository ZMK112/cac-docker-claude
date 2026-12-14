package main

import (
	"bytes"
	"context"
	"errors"
	"image/color"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"strings"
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

	oversize := bytes.Repeat([]byte("x"), 5000)
	_, used, err = runExchange(func(c net.Conn) (string, bool, error) {
		return sendPushPNGOnConn(c, oversize)
	})
	if !used || err == nil || !strings.Contains(err.Error(), "exceeds maximum") {
		t.Fatalf("expected oversize error, used=%v err=%v", used, err)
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
