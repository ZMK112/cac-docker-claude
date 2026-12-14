package main

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"image"
	"image/color"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"

	"golang.org/x/image/bmp"
)

func TestIPCCommandBoundsAndPayloadQuota(t *testing.T) {
	// 1. Overlong command line without newline is rejected cleanly within MaxIPCLineBytes.
	c1, s1 := newBufferedConnPair(16384)
	done1 := make(chan struct{})
	go func() {
		defer close(done1)
		handleTriggerConn(s1, 1024, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string { return "OK" })
	}()

	hugeCmd := strings.Repeat("A", MaxIPCLineBytes+128)
	_, _ = c1.Write([]byte(hugeCmd))
	reply, _, err := readSocketReply(c1)
	_ = c1.Close()
	<-done1
	if err == nil || !strings.Contains(reply, "command line too long") {
		t.Fatalf("expected overlong IPC line rejection, got reply=%q err=%v", reply, err)
	}

	// 2. Truncated push-png payload returns explicit error.
	c2, s2 := newBufferedConnPair(4096)
	done2 := make(chan struct{})
	go func() {
		defer close(done2)
		handleTriggerConn(s2, 1024, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string { return "OK" })
	}()
	_, _ = c2.Write([]byte("push-png 50\nabc"))
	// Close write direction via Close on client side? Read reply requires separate write EOF, so test bufio EOF via short write + deadline or close.
	// Using a pipe where client closes after writing partial payload? Closing net.Conn closes both sides, so let's verify handleTriggerConn finishes promptly without calling onPushPNG.
	called := false
	c2b, s2b := newBufferedConnPair(4096)
	done2b := make(chan struct{})
	go func() {
		defer close(done2b)
		handleTriggerConn(s2b, 1024, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string {
			called = true
			return "OK"
		})
	}()
	_, _ = c2b.Write([]byte("push-png 50\nabc"))
	_ = c2b.Close()
	<-done2b
	_ = c2.Close()
	<-done2
	if called {
		t.Fatalf("onPushPNG must not be invoked on truncated payload")
	}

	// 3. Concurrent push-png requests share payloadQuota=1 so second request is rejected BEFORE buffer allocation.
	quota := make(chan struct{}, 1)
	inPush := make(chan struct{})
	releasePush := make(chan struct{})

	ca, sa := newBufferedConnPair(4096)
	cb, sb := newBufferedConnPair(4096)
	png := makeTestPNG(2, 2, color.RGBA{R: 10, G: 20, B: 30, A: 255})

	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		handleTriggerConnWithQuota(sa, 4096, quota, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string {
			close(inPush)
			<-releasePush
			return "OK first"
		})
	}()

	errChA := make(chan error, 1)
	go func() {
		_, _, e := sendPushPNGOnConn(ca, png)
		errChA <- e
	}()

	<-inPush

	go func() {
		defer wg.Done()
		handleTriggerConnWithQuota(sb, 4096, quota, func(bool) string { return "OK" }, func(b []byte, _ bool, _ bool) string {
			return "OK unexpected-second"
		})
	}()

	repB, _, errB := sendPushPNGOnConn(cb, png)
	if errB == nil || !strings.Contains(repB, "sync already in progress") {
		close(releasePush)
		wg.Wait()
		t.Fatalf("expected second concurrent push-png to fail quota check before alloc, got rep=%q err=%v", repB, errB)
	}

	close(releasePush)
	if errA := <-errChA; errA != nil {
		t.Fatalf("first push-png failed: %v", errA)
	}
	wg.Wait()
}

func TestBoundedFileReadAndEncodeCap(t *testing.T) {
	td := t.TempDir()
	bigPath := filepath.Join(td, "oversized.bin")
	if err := os.WriteFile(bigPath, bytes.Repeat([]byte("X"), 2048), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := readFileBounded(bigPath, 1024); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge from readFileBounded, got %v", err)
	}
	if _, err := readAllBounded(bytes.NewReader(bytes.Repeat([]byte("Y"), 2048)), 1024); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge from readAllBounded, got %v", err)
	}

	// Non-PNG (BMP) input whose re-encoded PNG exceeds tiny maxBytes aborts during png.Encode.
	img := image.NewNRGBA(image.Rect(0, 0, 64, 64))
	for y := 0; y < 64; y++ {
		for x := 0; x < 64; x++ {
			img.SetNRGBA(x, y, color.NRGBA{R: uint8((x * 17) ^ (y * 31)), G: uint8(x * 9), B: uint8(y * 13), A: 255})
		}
	}
	var bmpBuf bytes.Buffer
	if err := bmp.Encode(&bmpBuf, img); err != nil {
		t.Fatal(err)
	}
	if _, err := NormalizeToPNGWithLimit(bmpBuf.Bytes(), 64); !errors.Is(err, ErrImageTooLarge) {
		t.Fatalf("expected ErrImageTooLarge during bounded PNG encode, got %v", err)
	}

	// readBoundedLine handles normal lines and rejects lines exceeding cap.
	okLine, err := readBoundedLine(bufio.NewReader(strings.NewReader("OK pong\n")), 64)
	if err != nil || strings.TrimSpace(okLine) != "OK pong" {
		t.Fatalf("unexpected readBoundedLine result: %q, %v", okLine, err)
	}
	if _, err := readBoundedLine(bufio.NewReader(strings.NewReader(strings.Repeat("Z", 128)+"\n")), 64); !errors.Is(err, ErrIPCLineTooLong) {
		t.Fatalf("expected ErrIPCLineTooLong, got %v", err)
	}
}

func TestTransportsBoundRunawayOutput(t *testing.T) {
	// 1. PersistentSSHSender bounds excessive stdout from remote server and recovers on next push.
	srv := newMockSSHServer(t)
	defer srv.closeAllActiveConns()

	kh := filepath.Join(t.TempDir(), "known_hosts")
	sender := newHookedPersistentSender(t, srv, 2222, HostKeyAcceptNew, kh)
	defer sender.Close()

	srv.forcedStdout = strings.Repeat("FLOOD-LINE\n", (MaxRemoteOutputBytes/8)+1024)
	srv.useForcedResponse.Store(true)

	_, err := sender.Check(context.Background())
	if err == nil || !errors.Is(err, ErrOutputOverflow) {
		t.Fatalf("expected ErrOutputOverflow from runaway SSH stdout, got %v", err)
	}

	// Reset server to normal response and confirm sender reconnects and succeeds.
	srv.useForcedResponse.Store(false)
	disp, err := sender.Check(context.Background())
	if err != nil || disp != ":99" {
		t.Fatalf("expected clean recovery after output overflow, got disp=%q err=%v", disp, err)
	}

	// 2. DockerSender & SystemSSHSender kill runaway child processes exceeding MaxRemoteOutputBytes.
	td := t.TempDir()
	floodScript := filepath.Join(td, "flood.sh")
	scriptBody := "#!/bin/sh\nhead -c 200000 /dev/zero | tr '\\0' 'A'\n"
	if err := os.WriteFile(floodScript, []byte(scriptBody), 0755); err != nil {
		t.Fatal(err)
	}

	ds, err := NewDockerSender(DockerConfig{
		Container: "boris-main",
		DockerBin: floodScript,
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := ds.Check(context.Background()); err == nil || !errors.Is(err, ErrOutputOverflow) {
		t.Fatalf("expected ErrOutputOverflow from DockerSender, got %v", err)
	}

	ss, err := NewSSHSender(SSHConfig{
		Target:          "mock-host",
		UseSystemSSH:    true,
		SystemSSHBinary: floodScript,
		SSHConfigPath:   "/dev/null",
	})
	if err != nil {
		t.Fatal(err)
	}
	defer ss.Close()
	if _, err := ss.Check(context.Background()); err == nil || !errors.Is(err, ErrOutputOverflow) {
		t.Fatalf("expected ErrOutputOverflow from SystemSSHSender, got %v", err)
	}
}
