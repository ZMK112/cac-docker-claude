//go:build linux

package main

import (
	"context"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/xproto"
)

type fakeX11Conn struct {
	mu           sync.Mutex
	closed       bool
	eventsClosed bool
	closeCount   atomic.Int32
	events       chan xgb.Event
}

func newFakeX11Conn() *fakeX11Conn {
	return &fakeX11Conn{events: make(chan xgb.Event, 4)}
}

func (f *fakeX11Conn) WaitForEvent() (xgb.Event, xgb.Error) {
	ev, ok := <-f.events
	if !ok {
		return nil, nil
	}
	return ev, nil
}

func (f *fakeX11Conn) serverDisconnect() {
	f.mu.Lock()
	defer f.mu.Unlock()
	if !f.eventsClosed {
		f.eventsClosed = true
		close(f.events)
	}
}

func (f *fakeX11Conn) Close() {
	f.mu.Lock()
	defer f.mu.Unlock()
	n := f.closeCount.Add(1)
	if f.closed || n > 1 {
		// Mirror xgb.Conn.Close() panicking on double close of reqChan.
		panic("close of closed channel")
	}
	f.closed = true
	if !f.eventsClosed {
		f.eventsClosed = true
		close(f.events)
	}
}

func TestRunX11EventLoopCleanShutdownAndDisconnectNoPanicOrDeadlock(t *testing.T) {
	// 1. Clean context cancellation closes X11 conn exactly once and never panics.
	conn1 := newFakeX11Conn()
	ctx, cancel := context.WithCancel(context.Background())
	ready := make(chan struct{})
	var triggered atomic.Int32
	done := make(chan error, 1)
	go func() {
		done <- runX11EventLoop(ctx, conn1, xproto.Keycode(55), func() { close(ready) }, func() { triggered.Add(1) })
	}()
	<-ready
	conn1.events <- xproto.KeyPressEvent{Detail: 55}
	deadline := time.Now().Add(500 * time.Millisecond)
	for triggered.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if triggered.Load() != 1 {
		t.Fatalf("expected 1 hotkey trigger, got %d", triggered.Load())
	}
	cancel()
	select {
	case err := <-done:
		if err != nil {
			t.Fatalf("expected nil on clean cancel, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("runX11EventLoop deadlocked on cancel")
	}
	if got := conn1.closeCount.Load(); got != 1 {
		t.Fatalf("expected conn.Close() called once, got %d", got)
	}

	// 2. Unexpected X11 disconnect returns promptly without hanging or double-closing.
	conn2 := newFakeX11Conn()
	ready2 := make(chan struct{})
	done2 := make(chan error, 1)
	go func() {
		done2 <- runX11EventLoop(context.Background(), conn2, xproto.Keycode(55), func() { close(ready2) }, func() {})
	}()
	<-ready2
	// Simulate X server closing the display connection while ctx is still active.
	conn2.serverDisconnect()
	select {
	case err := <-done2:
		if err == nil || !strings.Contains(err.Error(), "X11 display connection closed") {
			t.Fatalf("expected disconnect error, got %v", err)
		}
	case <-time.After(time.Second):
		t.Fatal("runX11EventLoop deadlocked on X11 disconnect")
	}
	if got := conn2.closeCount.Load(); got != 1 {
		t.Fatalf("expected conn2.Close() called once, got %d", got)
	}
}
