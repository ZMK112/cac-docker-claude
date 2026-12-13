//go:build !linux

package relay

import (
	"context"
	"net"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

type SpliceEngine struct {
	inner *CopyEngine
}

func NewSpliceEngine(collector *metrics.Collector) *SpliceEngine {
	return &SpliceEngine{inner: NewCopyEngine(collector)}
}

func (e *SpliceEngine) Mode() Mode   { return ModeSplice }
func (e *SpliceEngine) Close() error { return nil }

func (e *SpliceEngine) Relay(ctx context.Context, client, upstream *net.TCPConn, trailingFromUpstream []byte) error {
	return e.inner.Relay(ctx, client, upstream, trailingFromUpstream)
}
