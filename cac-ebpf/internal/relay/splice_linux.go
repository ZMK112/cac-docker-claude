//go:build linux

package relay

import (
	"context"
	"io"
	"net"
	"sync/atomic"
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
	var counter *atomic.Uint64
	if e.collector != nil {
		counter = &e.collector.BytesSplice
	}
	return relayBidirectional(ctx, client, upstream, trailingFromUpstream, e.collector, counter, spliceOneWay)
}

func spliceOneWay(dst, src *net.TCPConn, collector *metrics.Collector) error {
	// Passing bare *net.TCPConn directly to io.Copy triggers net.TCPConn.ReadFrom -> splice(2).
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

// spliceOneWayOnly finishes a single half-open direction with context cancellation support.
func spliceOneWayOnly(ctx context.Context, dst, src *net.TCPConn, collector *metrics.Collector) error {
	stopCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = dst.SetDeadline(past)
		_ = src.SetDeadline(past)
	})
	defer stopCancel()
	return spliceOneWay(dst, src, collector)
}
