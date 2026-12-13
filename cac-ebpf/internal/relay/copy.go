package relay

import (
	"context"
	"errors"
	"io"
	"net"
	"sync"
	"time"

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
	stopCancel := context.AfterFunc(ctx, func() {
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	})
	defer stopCancel()

	if len(trailingFromUpstream) > 0 {
		n, err := writeAllTCP(client, trailingFromUpstream)
		if e.collector != nil && n > 0 {
			e.collector.BytesCopy.Add(uint64(n))
		}
		if err != nil {
			return err
		}
	}

	errCh := make(chan error, 2)
	go func() {
		errCh <- copyOneWayOnly(upstream, client, e.collector)
	}()
	go func() {
		errCh <- copyOneWayOnly(client, upstream, e.collector)
	}()

	err1 := <-errCh
	if err1 != nil {
		// Unblock the reverse goroutine promptly on one-sided RST or write failure
		// so a wedged peer cannot leak goroutines and session slots.
		past := time.Now().Add(-time.Second)
		_ = client.SetDeadline(past)
		_ = upstream.SetDeadline(past)
	}
	err2 := <-errCh
	return errors.Join(err1, err2)
}

func copyOneWayOnly(dst, src *net.TCPConn, collector *metrics.Collector) error {
	bufPtr := copyBufPool.Get().(*[]byte)
	buf := *bufPtr
	defer copyBufPool.Put(bufPtr)

	for {
		nr, rErr := src.Read(buf)
		if nr > 0 {
			nw, wErr := writeAllTCP(dst, buf[:nr])
			if collector != nil && nw > 0 {
				collector.BytesCopy.Add(uint64(nw))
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
