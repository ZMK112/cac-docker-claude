package socks5

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"net"
	"net/netip"
	"testing"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/config"
)

func TestHandshakeFragmentedAndCoalesced(t *testing.T) {
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()

	wantGreeting := []byte("SSH-2.0-CoalescedServerBanner\r\n")
	errCh := make(chan error, 1)

	go func() {
		defer close(errCh)
		// Read method request: 0x05 0x01 0x02
		var mreq [3]byte
		if _, err := io.ReadFull(c2, mreq[:]); err != nil {
			errCh <- err
			return
		}
		if mreq != [3]byte{0x05, 0x01, 0x02} {
			errCh <- io.ErrUnexpectedEOF
			return
		}
		// Drip reply 1 byte at a time
		for _, b := range []byte{0x05, 0x02} {
			_, _ = c2.Write([]byte{b})
			time.Sleep(2 * time.Millisecond)
		}
		// Read RFC 1929 auth
		var hdr [2]byte
		if _, err := io.ReadFull(c2, hdr[:]); err != nil {
			errCh <- err
			return
		}
		u := make([]byte, hdr[1])
		_, _ = io.ReadFull(c2, u)
		var plen [1]byte
		_, _ = io.ReadFull(c2, plen[:])
		p := make([]byte, plen[0])
		_, _ = io.ReadFull(c2, p)
		if string(u) != "alice" || string(p) != "wonder" {
			_, _ = c2.Write([]byte{0x01, 0x01})
			return
		}
		_, _ = c2.Write([]byte{0x01, 0x00})

		// Read CONNECT request (10 bytes for IPv4)
		var creq [10]byte
		if _, err := io.ReadFull(c2, creq[:]); err != nil {
			errCh <- err
			return
		}
		// Reply with ATYP=domain (0x03) + coalesced server banner in the SAME write
		var reply bytes.Buffer
		reply.Write([]byte{0x05, 0x00, 0x00, 0x03, 0x09})
		reply.WriteString("bind.test")
		var port [2]byte
		binary.BigEndian.PutUint16(port[:], 443)
		reply.Write(port[:])
		reply.Write(wantGreeting)
		_, _ = c2.Write(reply.Bytes())
	}()

	up := config.UpstreamSOCKS5{Host: "203.0.113.1", Port: 1080, Username: "alice", Password: "wonder"}
	res, err := Handshake(
		context.Background(),
		c1,
		up,
		netip.MustParseAddrPort("93.184.216.34:443"),
		HandshakeTimeouts{Stage: 2 * time.Second, Total: 5 * time.Second},
	)
	if err != nil {
		t.Fatalf("Handshake failed: %v", err)
	}
	if res.BoundAddr != "bind.test:443" {
		t.Fatalf("unexpected bound addr: %q", res.BoundAddr)
	}
	if !bytes.Equal(res.TrailingBytes, wantGreeting) {
		t.Fatalf("coalesced trailing bytes = %q, want %q", res.TrailingBytes, wantGreeting)
	}
	if err := <-errCh; err != nil {
		t.Fatalf("server side error: %v", err)
	}
}

func TestHandshakeRejectsAuthDowngrade(t *testing.T) {
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()

	go func() {
		var req [3]byte
		_, _ = io.ReadFull(c2, req[:])
		// Maliciously try to downgrade to NO AUTH (0x00)
		_, _ = c2.Write([]byte{0x05, 0x00})
	}()

	up := config.UpstreamSOCKS5{Host: "203.0.113.1", Port: 1080, Username: "alice", Password: "wonder"}
	_, err := Handshake(
		context.Background(),
		c1,
		up,
		netip.MustParseAddrPort("93.184.216.34:443"),
		HandshakeTimeouts{Stage: time.Second, Total: 2 * time.Second},
	)
	if err == nil {
		t.Fatal("expected error when server downgrades auth to 0x00")
	}
}

func TestHandshakeRejectsNonZeroRSV(t *testing.T) {
	c1, c2 := net.Pipe()
	defer c1.Close()
	defer c2.Close()

	go func() {
		var mreq [3]byte
		_, _ = io.ReadFull(c2, mreq[:])
		_, _ = c2.Write([]byte{0x05, 0x00})
		var creq [10]byte
		_, _ = io.ReadFull(c2, creq[:])
		// RSV = 0x01 (protocol violation)
		_, _ = c2.Write([]byte{0x05, 0x00, 0x01, 0x01, 1, 2, 3, 4, 0, 80})
	}()

	up := config.UpstreamSOCKS5{Host: "203.0.113.1", Port: 1080}
	_, err := Handshake(
		context.Background(),
		c1,
		up,
		netip.MustParseAddrPort("93.184.216.34:443"),
		HandshakeTimeouts{Stage: time.Second, Total: 2 * time.Second},
	)
	if err == nil {
		t.Fatal("expected error for non-zero RSV byte")
	}
}
