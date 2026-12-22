package socks5

import (
	"bufio"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strconv"
	"sync"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/config"
)

var handshakeReaderPool = sync.Pool{
	New: func() any {
		return bufio.NewReaderSize(nil, 512)
	},
}

const (
	Version5 = 0x05

	MethodNoAuth   = 0x00
	MethodUserPass = 0x02
	MethodNoAccept = 0xFF

	AuthVersion1  = 0x01
	AuthStatusOK  = 0x00

	CmdConnect = 0x01

	AtypIPv4   = 0x01
	AtypDomain = 0x03
	AtypIPv6   = 0x04

	ReplySucceeded = 0x00
)

// HandshakeTimeouts enforces monotonic per-stage and overall deadlines.
type HandshakeTimeouts struct {
	Stage time.Duration // Per read/write phase (default 3s)
	Total time.Duration // Overall handshake ceiling (default 8s)
}

func (t HandshakeTimeouts) normalized() HandshakeTimeouts {
	if t.Stage <= 0 {
		t.Stage = 3 * time.Second
	}
	if t.Total <= 0 {
		t.Total = 8 * time.Second
	}
	return t
}

// HandshakeResult contains any coalesced server application bytes that arrived
// in the same TCP segment immediately following the SOCKS5 CONNECT reply.
// Callers MUST write TrailingBytes to the client before enabling splice/sockmap.
type HandshakeResult struct {
	BoundAddr     string
	TrailingBytes []byte
}

// Handshake performs a strict RFC 1928 + RFC 1929 CONNECT handshake on an
// already-dialed upstream TCP connection.
//
// It clears the connection deadline on success so subsequent relay loops
// operate without stale handshake deadlines.
func Handshake(
	ctx context.Context,
	conn net.Conn,
	upstream config.UpstreamSOCKS5,
	target netip.AddrPort,
	timeouts HandshakeTimeouts,
) (HandshakeResult, error) {
	return handshake(ctx, conn, upstream, target, timeouts, true)
}

// HandshakeFast performs the same strict RFC 1928 + RFC 1929 handshake as Handshake
// but skips string-formatting BND.ADDR/BND.PORT when the caller only needs TrailingBytes.
func HandshakeFast(
	ctx context.Context,
	conn net.Conn,
	upstream config.UpstreamSOCKS5,
	target netip.AddrPort,
	timeouts HandshakeTimeouts,
) (HandshakeResult, error) {
	return handshake(ctx, conn, upstream, target, timeouts, false)
}

func handshake(
	ctx context.Context,
	conn net.Conn,
	upstream config.UpstreamSOCKS5,
	target netip.AddrPort,
	timeouts HandshakeTimeouts,
	formatBoundAddr bool,
) (HandshakeResult, error) {
	if err := upstream.Validate(); err != nil {
		return HandshakeResult{}, err
	}
	if !target.IsValid() || !target.Addr().Unmap().Is4() || target.Port() == 0 {
		return HandshakeResult{}, fmt.Errorf("invalid IPv4 SOCKS5 target: %v", target)
	}

	to := timeouts.normalized()
	totalDeadline := time.Now().Add(to.Total)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(totalDeadline) {
		totalDeadline = ctxDeadline
	}

	// Cancel blocked socket I/O if context is cancelled mid-handshake.
	stopCancel := context.AfterFunc(ctx, func() {
		_ = conn.SetDeadline(time.Now().Add(-time.Second))
	})
	defer stopCancel()

	stageDeadline := func() error {
		if err := ctx.Err(); err != nil {
			return err
		}
		now := time.Now()
		if !now.Before(totalDeadline) {
			return context.DeadlineExceeded
		}
		d := now.Add(to.Stage)
		if d.After(totalDeadline) {
			d = totalDeadline
		}
		return conn.SetDeadline(d)
	}

	// Use a pooled 512-byte buffered reader so we handle 1-byte fragmented replies cleanly
	// AND preserve any coalesced server welcome bytes that follow the reply.
	br := handshakeReaderPool.Get().(*bufio.Reader)
	br.Reset(conn)
	defer func() {
		br.Reset(nil)
		handshakeReaderPool.Put(br)
	}()

	// 1. Method negotiation (RFC 1928 §3).
	// When credentials are configured, ONLY offer 0x02 (refuse downgrade to 0x00).
	var methodReq [3]byte
	methodReq[0] = Version5
	methodReq[1] = 1
	expectedMethod := byte(MethodNoAuth)
	if upstream.HasAuth() {
		methodReq[2] = MethodUserPass
		expectedMethod = MethodUserPass
	} else {
		methodReq[2] = MethodNoAuth
	}

	if err := stageDeadline(); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 method write deadline: %w", err)
	}
	if err := writeAll(conn, methodReq[:]); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 write method request: %w", err)
	}

	if err := stageDeadline(); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 method read deadline: %w", err)
	}
	var methodResp [2]byte
	if _, err := io.ReadFull(br, methodResp[:]); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 read method reply: %w", err)
	}
	if methodResp[0] != Version5 {
		return HandshakeResult{}, fmt.Errorf("socks5 invalid version in method reply: 0x%02x", methodResp[0])
	}
	if methodResp[1] == MethodNoAccept {
		return HandshakeResult{}, errors.New("socks5 server rejected all authentication methods")
	}
	if methodResp[1] != expectedMethod {
		return HandshakeResult{}, fmt.Errorf("socks5 unexpected/downgraded auth method: got 0x%02x, want 0x%02x", methodResp[1], expectedMethod)
	}

	// 2. Username/Password sub-negotiation (RFC 1929).
	if expectedMethod == MethodUserPass {
		uLen := len(upstream.Username)
		pLen := len(upstream.Password)
		// Already validated 1..255 in upstream.Validate(), re-check defensively.
		if uLen < 1 || uLen > 255 || pLen < 1 || pLen > 255 {
			return HandshakeResult{}, errors.New("socks5 invalid RFC 1929 credential length")
		}
		var authStack [3 + 255 + 255]byte
		authBuf := authStack[:3+uLen+pLen]
		authBuf[0] = AuthVersion1
		authBuf[1] = byte(uLen)
		copy(authBuf[2:], upstream.Username)
		authBuf[2+uLen] = byte(pLen)
		copy(authBuf[3+uLen:], upstream.Password)

		if err := stageDeadline(); err != nil {
			clear(authBuf)
			return HandshakeResult{}, fmt.Errorf("socks5 auth write deadline: %w", err)
		}
		err := writeAll(conn, authBuf)
		// Scrub credential bytes from temporary buffer immediately.
		clear(authBuf)
		if err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 write RFC 1929 auth: %w", err)
		}

		if err := stageDeadline(); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 auth read deadline: %w", err)
		}
		var authResp [2]byte
		if _, err := io.ReadFull(br, authResp[:]); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 read RFC 1929 reply: %w", err)
		}
		if authResp[0] != AuthVersion1 {
			return HandshakeResult{}, fmt.Errorf("socks5 invalid RFC 1929 reply version: 0x%02x", authResp[0])
		}
		if authResp[1] != AuthStatusOK {
			return HandshakeResult{}, fmt.Errorf("socks5 authentication failed (status=0x%02x)", authResp[1])
		}
	}

	// 3. CONNECT request (RFC 1928 §4) for IPv4 target.
	ip4 := target.Addr().Unmap().As4()
	var connectReq [10]byte
	connectReq[0] = Version5
	connectReq[1] = CmdConnect
	connectReq[2] = 0x00 // RSV
	connectReq[3] = AtypIPv4
	copy(connectReq[4:8], ip4[:])
	binary.BigEndian.PutUint16(connectReq[8:10], target.Port())

	if err := stageDeadline(); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 connect write deadline: %w", err)
	}
	if err := writeAll(conn, connectReq[:]); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 write CONNECT request: %w", err)
	}

	// 4. CONNECT reply (RFC 1928 §6).
	if err := stageDeadline(); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 connect read deadline: %w", err)
	}
	var hdr [4]byte
	if _, err := io.ReadFull(br, hdr[:]); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 read CONNECT header: %w", err)
	}
	if hdr[0] != Version5 {
		return HandshakeResult{}, fmt.Errorf("socks5 invalid CONNECT reply version: 0x%02x", hdr[0])
	}
	if hdr[1] != ReplySucceeded {
		return HandshakeResult{}, fmt.Errorf("socks5 CONNECT failed: reply=0x%02x (%s)", hdr[1], replyCodeString(hdr[1]))
	}
	if hdr[2] != 0x00 {
		return HandshakeResult{}, fmt.Errorf("socks5 non-zero RSV byte in CONNECT reply: 0x%02x", hdr[2])
	}

	var boundHost string
	switch hdr[3] {
	case AtypIPv4:
		var addr [4]byte
		if _, err := io.ReadFull(br, addr[:]); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 read IPv4 BND.ADDR: %w", err)
		}
		if formatBoundAddr {
			boundHost = netip.AddrFrom4(addr).String()
		}
	case AtypDomain:
		var lenBuf [1]byte
		if _, err := io.ReadFull(br, lenBuf[:]); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 read domain length: %w", err)
		}
		var domStack [255]byte
		dom := domStack[:int(lenBuf[0])]
		if len(dom) > 0 {
			if _, err := io.ReadFull(br, dom); err != nil {
				return HandshakeResult{}, fmt.Errorf("socks5 read domain BND.ADDR: %w", err)
			}
		}
		if formatBoundAddr {
			boundHost = string(dom)
		}
	case AtypIPv6:
		var addr [16]byte
		if _, err := io.ReadFull(br, addr[:]); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 read IPv6 BND.ADDR: %w", err)
		}
		if formatBoundAddr {
			boundHost = netip.AddrFrom16(addr).String()
		}
	default:
		return HandshakeResult{}, fmt.Errorf("socks5 unsupported ATYP in CONNECT reply: 0x%02x", hdr[3])
	}

	var portBuf [2]byte
	if _, err := io.ReadFull(br, portBuf[:]); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 read BND.PORT: %w", err)
	}
	var boundAddr string
	if formatBoundAddr {
		boundPort := binary.BigEndian.Uint16(portBuf[:])
		boundAddr = net.JoinHostPort(boundHost, strconv.Itoa(int(boundPort)))
	}

	// Extract any coalesced application bytes already buffered in br.
	var trailing []byte
	if n := br.Buffered(); n > 0 {
		trailing = make([]byte, n)
		if _, err := io.ReadFull(br, trailing); err != nil {
			return HandshakeResult{}, fmt.Errorf("socks5 drain coalesced trailing bytes: %w", err)
		}
	}

	// Clear handshake deadline so relay owns the socket cleanly.
	if err := conn.SetDeadline(time.Time{}); err != nil {
		return HandshakeResult{}, fmt.Errorf("socks5 clear deadline: %w", err)
	}

	return HandshakeResult{
		BoundAddr:     boundAddr,
		TrailingBytes: trailing,
	}, nil
}

func writeAll(w io.Writer, buf []byte) error {
	for len(buf) > 0 {
		n, err := w.Write(buf)
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
		buf = buf[n:]
	}
	return nil
}

func replyCodeString(code byte) string {
	switch code {
	case 0x00:
		return "succeeded"
	case 0x01:
		return "general SOCKS server failure"
	case 0x02:
		return "connection not allowed by ruleset"
	case 0x03:
		return "network unreachable"
	case 0x04:
		return "host unreachable"
	case 0x05:
		return "connection refused"
	case 0x06:
		return "TTL expired"
	case 0x07:
		return "command not supported"
	case 0x08:
		return "address type not supported"
	default:
		return "unknown"
	}
}
