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
	var received []byte
	nextClipReply := "SKIP no-image"
	runExchange := func(clientFn func(net.Conn) (string, bool, error)) (string, bool, error) {
		cConn, sConn := newBufferedConnPair(65536)
		go handleTriggerConn(
			sConn,
			4096,
			func() string {
				return nextClipReply
			},
			func(data []byte) string {
				received = append([]byte(nil), data...)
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
		stop, err := startTriggerSocket(ctx, sockPath, 4096, func() string { return nextClipReply }, nil)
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
			reply, used, err := tryTriggerViaSocket(sockPath)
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
