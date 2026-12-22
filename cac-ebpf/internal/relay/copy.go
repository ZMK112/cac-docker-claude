package relay

import (
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"sync/atomic"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
)

const copyBufSize = 32 * 1024

var copyBufPool = sync.Pool{
	New: func() any {
		b := make([]byte, copyBufSize)
		return &b
	},
}

// CopyEngine implements Mode C0: explicit user-space Read/Write forwarding.
// By reading/writing directly with a pooled buffer (avoiding io.Copy on *net.TCPConn),
// Go's runtime will NOT call Linux splice(2), giving an uncontaminated C0 baseline.
type CopyEngine struct {
	collector *metrics.Collector
}

func NewCopyEngine(collector *metrics.Collector) *CopyEngine {
	return &CopyEngine{collector: collector}
}

func (e *CopyEngine) Mode() Mode { return ModeCopy }
func (e *CopyEngine) Close() error { return nil }

func (e *CopyEngine) Relay(ctx context.Context, client, upstream *net.TCPConn, trailingFromUpstream []byte) error {
	var counter *atomic.Uint64
	if e.collector != nil {
		counter = &e.collector.BytesCopy
	}
	return relayBidirectional(ctx, client, upstream, trailingFromUpstream, e.collector, counter, copyOneWayOnly)
}

func copyOneWayOnly(dst, src *net.TCPConn, collector *metrics.Collector) error {
	bufPtr := copyBufPool.Get().(*[]byte)
	buf := *bufPtr
	defer copyBufPool.Put(bufPtr)

	const flushThreshold = 1 << 20
	var localBytes uint64
	defer func() {
		if collector != nil && localBytes > 0 {
			collector.BytesCopy.Add(localBytes)
		}
	}()

	for {
		nr, rErr := src.Read(buf)
		if nr > 0 {
			nw, wErr := writeAllTCP(dst, buf[:nr])
			if nw > 0 {
				localBytes += uint64(nw)
				if collector != nil && localBytes >= flushThreshold {
					collector.BytesCopy.Add(localBytes)
					localBytes = 0
				}
			}
			if wErr != nil {
				return wErr
			}
		}
		if rErr != nil {
			if errors.Is(rErr, io.EOF) {
				_ = dst.CloseWrite()
				return nil
			}
			return rErr
		}
	}
}
