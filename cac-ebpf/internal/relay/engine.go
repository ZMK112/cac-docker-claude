package relay

import (
	"context"
	"fmt"
	"io"
	"net"
	"strings"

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

// NewEngine constructs the requested relay engine.
// If mode is ModeSockmap and allowFallbackToSplice is true, initialization failures
// (e.g., missing CAP_BPF or unsupported kernel) return a C1 splice engine plus a
// non-empty fallbackReason so callers can record degraded state truthfully.
func NewEngine(mode Mode, collector *metrics.Collector, allowFallbackToSplice bool) (eng Engine, fallbackReason string, err error) {
	switch mode {
	case ModeCopy:
		return NewCopyEngine(collector), "", nil
	case ModeSplice:
		return NewSpliceEngine(collector), "", nil
	case ModeSockmap:
		sm, smErr := NewSockmapEngine(collector)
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
