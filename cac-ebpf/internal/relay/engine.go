package relay

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"strings"
	"sync/atomic"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

// Mode selects the forwarding data plane.
type Mode string

const (
	// ModeCopy (C0): buffered user-space Read/Write baseline (splice disabled).
	ModeCopy Mode = "copy"
	// ModeSplice (C1): zero-privilege Linux splice(2) zero-copy forwarding.
	ModeSplice Mode = "splice"
	// ModeSockmap (D): experimental cilium/ebpf SOCKHASH + SK_SKB verdict forwarding.
	ModeSockmap Mode = "sockmap"
)

// ParseMode parses a relay mode string.
func ParseMode(s string) (Mode, error) {
	switch strings.ToLower(strings.TrimSpace(s)) {
	case "copy", "c0":
		return ModeCopy, nil
	case "splice", "c1":
		return ModeSplice, nil
	case "sockmap", "ebpf", "d":
		return ModeSockmap, nil
	default:
		return "", fmt.Errorf("unknown relay mode %q (want copy, splice, or sockmap)", s)
	}
}

// Engine relays bytes bidirectionally between an accepted client socket and an
// already-handshaked upstream SOCKS5 socket.
type Engine interface {
	Mode() Mode
	Relay(ctx context.Context, client, upstream *net.TCPConn, trailingFromUpstream []byte) error
	Close() error
}

// NewEngine constructs the requested relay engine with default BPF map capacity.
func NewEngine(mode Mode, collector *metrics.Collector, allowFallbackToSplice bool) (eng Engine, fallbackReason string, err error) {
	return NewEngineWithCapacity(mode, collector, allowFallbackToSplice, 0)
}

// NewEngineWithCapacity constructs the requested relay engine, sizing BPF sockmap
// maps to accommodate maxSessions when mode is ModeSockmap.
func NewEngineWithCapacity(mode Mode, collector *metrics.Collector, allowFallbackToSplice bool, maxSessions int) (eng Engine, fallbackReason string, err error) {
	switch mode {
	case ModeCopy:
		return NewCopyEngine(collector), "", nil
	case ModeSplice:
		return NewSpliceEngine(collector), "", nil
	case ModeSockmap:
		sm, smErr := NewSockmapEngineWithCapacity(collector, maxSessions)
		if smErr == nil {
			return sm, "", nil
		}
		if allowFallbackToSplice {
			return NewSpliceEngine(collector), smErr.Error(), nil
		}
		return nil, "", smErr
	default:
		return nil, "", fmt.Errorf("unsupported relay mode %q", mode)
	}
}

type oneWayRelayFunc func(dst, src *net.TCPConn, collector *metrics.Collector) error

// relayBidirectional manages context cancellation, coalesced handshake tail flush,
// bidirectional goroutine coordination, one-sided error wakeup, and error aggregation
// while preserving bare *net.TCPConn passing for both buffered copy and splice(2).
func relayBidirectional(
	ctx context.Context,
	client, upstream *net.TCPConn,
	trailingFromUpstream []byte,
	collector *metrics.Collector,
	trailingCounter *atomic.Uint64,
	oneWay oneWayRelayFunc,
) error {
	stopCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	})
	defer stopCancel()

	if len(trailingFromUpstream) > 0 {
		n, err := writeAllTCP(client, trailingFromUpstream)
		if trailingCounter != nil && n > 0 {
			trailingCounter.Add(uint64(n))
		}
		if err != nil {
			return err
		}
	}

	errCh := make(chan error, 1)
	go func() {
		err := oneWay(upstream, client, collector)
		if err != nil {
			// Unblock the reverse direction promptly on one-sided RST or write failure
			// so a wedged peer cannot leak goroutines and session slots.
			past := time.Now().Add(-time.Second)
			_ = client.SetDeadline(past)
			_ = upstream.SetDeadline(past)
		}
		errCh <- err
	}()

	err2 := oneWay(client, upstream, collector)
	if err2 != nil {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	}
	err1 := <-errCh
	return errors.Join(err1, err2)
}

func writeAllTCP(conn *net.TCPConn, data []byte) (int64, error) {
	var written int64
	for len(data) > 0 {
		n, err := conn.Write(data)
		written += int64(n)
		if err != nil {
			return written, err
		}
		if n == 0 {
			return written, io.ErrShortWrite
		}
		data = data[n:]
	}
	return written, nil
}
