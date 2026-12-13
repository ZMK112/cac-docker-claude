//go:build linux

package relay

import (
	"context"
	"errors"
	"io"
	"net"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

// SpliceEngine implements Mode C1: zero-privilege Linux splice(2) zero-copy forwarding.
// Go's net.(*TCPConn).ReadFrom invokes internal/poll.Splice with a runtime-managed
// pipe pool when both endpoints are bare *net.TCPConn.
type SpliceEngine struct {
	collector *metrics.Collector
}

func NewSpliceEngine(collector *metrics.Collector) *SpliceEngine {
	return &SpliceEngine{collector: collector}
}

func (e *SpliceEngine) Mode() Mode   { return ModeSplice }
func (e *SpliceEngine) Close() error { return nil }

func (e *SpliceEngine) Relay(ctx context.Context, client, upstream *net.TCPConn, trailingFromUpstream []byte) error {
	stopCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	})
	defer stopCancel()

	// Drain any coalesced bytes buffered during SOCKS5 handshake BEFORE splice.
	if len(trailingFromUpstream) > 0 {
		n, err := writeAllTCP(client, trailingFromUpstream)
		if e.collector != nil && n > 0 {
			e.collector.BytesSplice.Add(uint64(n))
		}
		if err != nil {
			return err
		}
	}

	errCh := make(chan error, 2)
	go func() {
		errCh <- e.spliceOneWay(upstream, client)
	}()
	go func() {
		errCh <- e.spliceOneWay(client, upstream)
	}()

	err1 := <-errCh
	err2 := <-errCh
	return errors.Join(err1, err2)
}

func (e *SpliceEngine) spliceOneWay(dst, src *net.TCPConn) error {
	// Passing bare *net.TCPConn directly to io.Copy triggers net.TCPConn.ReadFrom -> splice(2).
	n, err := io.Copy(dst, src)
	if e.collector != nil && n > 0 {
		e.collector.BytesSplice.Add(uint64(n))
	}
	if err == nil {
		_ = dst.CloseWrite()
		return nil
	}
	return err
}

// spliceOneWayOnly finishes a single half-open direction after sockmap detach.
func spliceOneWayOnly(dst, src *net.TCPConn, collector *metrics.Collector) error {
	n, err := io.Copy(dst, src)
	if collector != nil && n > 0 {
		collector.BytesSplice.Add(uint64(n))
	}
	if err == nil {
		_ = dst.CloseWrite()
		return nil
	}
	return err
}
