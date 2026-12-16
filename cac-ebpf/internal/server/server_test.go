package server

import (
	"bytes"
	"context"
	"encoding/binary"
	"io"
	"log"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/config"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/metrics"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/policy"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/relay"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/socks5"
	"github.com/ZMK112/cac-docker-claude/cac-ebpf/internal/tproxy"
)

// startMockSOCKS5Server implements RFC 1928 + RFC 1929 with half-close support.
func startMockSOCKS5Server(t *testing.T, wantUser, wantPass string) netip.AddrPort {
	t.Helper()
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			c, err := ln.AcceptTCP()
			if err != nil {
				return
			}
			go handleMockSOCKS5(c, wantUser, wantPass)
		}
	}()
	return netip.MustParseAddrPort(ln.Addr().String())
}

func handleMockSOCKS5(c *net.TCPConn, wantUser, wantPass string) {
	defer c.Close()
	var hdr [2]byte
	if _, err := io.ReadFull(c, hdr[:]); err != nil || hdr[0] != 0x05 {
		return
	}
	methods := make([]byte, hdr[1])
	if _, err := io.ReadFull(c, methods); err != nil {
		return
	}
	if wantUser != "" {
		_, _ = c.Write([]byte{0x05, 0x02})
		var ah [2]byte
		if _, err := io.ReadFull(c, ah[:]); err != nil || ah[0] != 0x01 {
			return
		}
		u := make([]byte, ah[1])
		_, _ = io.ReadFull(c, u)
		var pl [1]byte
		_, _ = io.ReadFull(c, pl[:])
		p := make([]byte, pl[0])
		_, _ = io.ReadFull(c, p)
		if string(u) != wantUser || string(p) != wantPass {
			_, _ = c.Write([]byte{0x01, 0x01})
			return
		}
		_, _ = c.Write([]byte{0x01, 0x00})
	} else {
		_, _ = c.Write([]byte{0x05, 0x00})
	}

	var req [4]byte
	if _, err := io.ReadFull(c, req[:]); err != nil || req[0] != 0x05 || req[1] != 0x01 || req[3] != 0x01 {
		return
	}
	var ip4 [4]byte
	var portBuf [2]byte
	_, _ = io.ReadFull(c, ip4[:])
	_, _ = io.ReadFull(c, portBuf[:])
	dst := netip.AddrPortFrom(netip.AddrFrom4(ip4), binary.BigEndian.Uint16(portBuf[:]))

	up, err := net.DialTCP("tcp4", nil, net.TCPAddrFromAddrPort(dst))
	if err != nil {
		_, _ = c.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	defer up.Close()

	_, _ = c.Write([]byte{0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0, 0})

	done := make(chan struct{}, 2)
	go func() {
		_, _ = io.Copy(up, c)
		_ = up.CloseWrite()
		done <- struct{}{}
	}()
	go func() {
		_, _ = io.Copy(c, up)
		_ = c.CloseWrite()
		done <- struct{}{}
	}()
	<-done
	<-done
}

func startEchoServer(t *testing.T) netip.AddrPort {
	t.Helper()
	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = ln.Close() })

	go func() {
		for {
			c, err := ln.AcceptTCP()
			if err != nil {
				return
			}
			go func(conn *net.TCPConn) {
				defer conn.Close()
				data, _ := io.ReadAll(conn)
				_, _ = conn.Write(append([]byte("ECHO:"), data...))
				_ = conn.CloseWrite()
			}(c)
		}
	}()
	return netip.MustParseAddrPort(ln.Addr().String())
}

func TestServerEndToEndModesAndGuard(t *testing.T) {
	echoAddr := startEchoServer(t)
	socksAddr := startMockSOCKS5Server(t, "cacuser", "cacpass")
	upstream := config.UpstreamSOCKS5{
		Host:     socksAddr.Addr().String(),
		Port:     int(socksAddr.Port()),
		Username: "cacuser",
		Password: "cacpass",
	}

	modes := []relay.Mode{relay.ModeCopy, relay.ModeSplice, relay.ModeSockmap}
	for _, mode := range modes {
		t.Run(string(mode), func(t *testing.T) {
			col := metrics.NewCollector(string(mode), string(mode), "", 16)
			eng, _, err := relay.NewEngine(mode, col, false)
			if err != nil {
				if mode == relay.ModeSockmap {
					t.Skipf("sockmap unavailable in current test environment: %v", err)
				}
				t.Fatal(err)
			}
			defer eng.Close()

			ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
			if err != nil {
				t.Fatal(err)
			}

			guard := policy.NewGuard(policy.GuardConfig{
				UpstreamAddrs:        []netip.AddrPort{socksAddr},
				AllowLoopbackForTest: true,
			})

			statusPath := filepath.Join(t.TempDir(), "status.json")
			srv, err := New(Options{
				InterceptMode:    tproxy.InterceptDirect,
				DirectTarget:     echoAddr,
				Upstream:         upstream,
				HandshakeTimeout: socks5.HandshakeTimeouts{Stage: 2 * time.Second, Total: 5 * time.Second},
				MaxSessions:      16,
				Guard:            guard,
				Engine:           eng,
				Collector:        col,
				StatusFile:       statusPath,
			})
			if err != nil {
				t.Fatal(err)
			}

			ctx, cancel := context.WithCancel(context.Background())
			serveDone := make(chan error, 1)
			go func() { serveDone <- srv.Serve(ctx, ln) }()

			conn, err := net.DialTCP("tcp4", nil, ln.Addr().(*net.TCPAddr))
			if err != nil {
				t.Fatal(err)
			}
			payload := []byte("hello-cac-ebpf-end-to-end")
			if _, err := conn.Write(payload); err != nil {
				t.Fatal(err)
			}
			_ = conn.CloseWrite()

			got, err := io.ReadAll(conn)
			_ = conn.Close()
			if err != nil {
				t.Fatal(err)
			}
			want := append([]byte("ECHO:"), payload...)
			if !bytes.Equal(got, want) {
				t.Fatalf("got %q, want %q", got, want)
			}

			cancel()
			if err := <-serveDone; err != nil {
				t.Fatalf("Serve error: %v", err)
			}
			if col.Snapshot().TotalCompleted != 1 {
				t.Fatalf("expected 1 completed session, got %+v", col.Snapshot())
			}
		})
	}
}

func TestServerPostDialLiveAntiLoopAndAcceptExitNoDeadlock(t *testing.T) {
	socksAddr := startMockSOCKS5Server(t, "", "")
	upstream := config.UpstreamSOCKS5{
		Host: socksAddr.Addr().String(),
		Port: int(socksAddr.Port()),
	}

	col := metrics.NewCollector("copy", "copy", "", 8)
	eng := relay.NewCopyEngine(col)
	defer eng.Close()

	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}

	// Intentionally leave UpstreamAddrs empty (simulating startup DNS failure or rotation)
	// while setting DirectTarget == socksAddr; the post-dial check must catch the loop!
	guard := policy.NewGuard(policy.GuardConfig{
		AllowLoopbackForTest: true,
	})
	statusPath := filepath.Join(t.TempDir(), "status.json")
	srv, err := New(Options{
		InterceptMode:    tproxy.InterceptDirect,
		DirectTarget:     socksAddr,
		Upstream:         upstream,
		HandshakeTimeout: socks5.HandshakeTimeouts{Stage: 2 * time.Second, Total: 5 * time.Second},
		MaxSessions:      8,
		Guard:            guard,
		Engine:           eng,
		Collector:        col,
		StatusFile:       statusPath,
	})
	if err != nil {
		t.Fatal(err)
	}

	// Keep parent ctx uncanceled when closing ln externally to verify Serve() cancels
	// its derived context and never deadlocks waiting on statusDone.
	serveDone := make(chan error, 1)
	go func() { serveDone <- srv.Serve(context.Background(), ln) }()

	conn, err := net.DialTCP("tcp4", nil, ln.Addr().(*net.TCPAddr))
	if err != nil {
		t.Fatal(err)
	}
	_ = conn.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, _ = io.ReadAll(conn)
	_ = conn.Close()

	// Closing listener externally without canceling parent ctx must let Serve exit cleanly.
	_ = ln.Close()
	select {
	case err := <-serveDone:
		if err != nil {
			t.Fatalf("expected clean exit on closed listener, got: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve deadlocked waiting on statusDone after listener exit")
	}

	snap := col.Snapshot()
	if snap.RejectReasons[string(policy.RejectUpstreamLoop)] != 1 {
		t.Fatalf("expected 1 post-dial upstream_proxy_loop reject, got %+v", snap.RejectReasons)
	}
	if snap.TotalCompleted != 0 {
		t.Fatalf("expected 0 completed sessions on anti-loop reject, got %d", snap.TotalCompleted)
	}
}

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

func TestServerStatusFileWriteFailureThrottleRecoveryAndShutdownWarn(t *testing.T) {
	dir := t.TempDir()
	// Place a regular file where the parent directory should be to trigger ENOTDIR deterministically.
	parentPath := filepath.Join(dir, "status-parent")
	if err := os.WriteFile(parentPath, []byte("blocker"), 0o644); err != nil {
		t.Fatal(err)
	}
	statusPath := filepath.Join(parentPath, "status.json")

	col := metrics.NewCollector("copy", "copy", "", 4)
	eng := relay.NewCopyEngine(col)
	defer eng.Close()

	ln, err := net.ListenTCP("tcp4", &net.TCPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}

	var logBuf syncBuffer
	srv, err := New(Options{
		InterceptMode:         tproxy.InterceptDirect,
		Upstream:              config.UpstreamSOCKS5{Host: "127.0.0.1", Port: 1080},
		MaxSessions:           4,
		Guard:                 policy.NewGuard(policy.GuardConfig{AllowLoopbackForTest: true}),
		Engine:                eng,
		Collector:             col,
		StatusFile:            statusPath,
		StatusRefreshInterval: 40 * time.Millisecond,
		StatusLogInterval:     5 * time.Second,
		Logger:                log.New(&logBuf, "", 0),
	})
	if err != nil {
		t.Fatal(err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	serveDone := make(chan error, 1)
	go func() { serveDone <- srv.Serve(ctx, ln) }()

	// Let startup + several refresh ticks fail under throttling.
	time.Sleep(220 * time.Millisecond)
	duringFailLogs := logBuf.String()
	failCount := strings.Count(duringFailLogs, "WARN status file write failed")
	if failCount != 1 {
		t.Fatalf("expected exactly 1 initial failure warning (throttled), got %d; logs:\n%s", failCount, duringFailLogs)
	}

	// Unblock parent path -> next refresh tick must recover and log recovery once.
	if err := os.Remove(parentPath); err != nil {
		t.Fatal(err)
	}
	if err := os.MkdirAll(parentPath, 0o755); err != nil {
		t.Fatal(err)
	}
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		if strings.Contains(logBuf.String(), "INFO status file write recovered") {
			break
		}
		time.Sleep(25 * time.Millisecond)
	}
	if !strings.Contains(logBuf.String(), "INFO status file write recovered") {
		t.Fatalf("expected status file recovery log, got:\n%s", logBuf.String())
	}
	if _, err := metrics.ReadStatusFile(statusPath); err != nil {
		t.Fatalf("expected valid recovered status file, got: %v", err)
	}

	// Re-break parent path right before cancel so shutdown status write fails and logs a dedicated warning.
	if err := os.RemoveAll(parentPath); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(parentPath, []byte("blocker-again"), 0o644); err != nil {
		t.Fatal(err)
	}

	cancel()
	select {
	case err := <-serveDone:
		if err != nil {
			t.Fatalf("expected Serve to exit cleanly on ctx cancel, got: %v", err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Serve did not exit promptly after context cancel")
	}

	finalLogs := logBuf.String()
	if !strings.Contains(finalLogs, "WARN failed to write shutdown status file") {
		t.Fatalf("expected dedicated shutdown status write warning, got:\n%s", finalLogs)
	}
}

func TestNormalizeDNSServer(t *testing.T) {
	for _, tc := range []struct {
		in   string
		want string
	}{
		{"", ""},
		{"127.0.0.11", "127.0.0.11:53"},
		{"1.1.1.1:5353", "1.1.1.1:5353"},
		{"dns.internal:53", "dns.internal:53"},
	} {
		got, err := NormalizeDNSServer(tc.in)
		if err != nil || got != tc.want {
			t.Fatalf("NormalizeDNSServer(%q) = (%q, %v), want (%q, nil)", tc.in, got, err, tc.want)
		}
	}
	for _, bad := range []string{"dns.internal", ":53", "127.0.0.11:0", "127.0.0.11:99999", "127.0.0.11:abc"} {
		if _, err := NormalizeDNSServer(bad); err == nil {
			t.Fatalf("NormalizeDNSServer(%q) unexpectedly succeeded", bad)
		}
	}
}

func TestServerConfiguresOutboundResolverWithoutCustomUpstreamDNS(t *testing.T) {
	col := metrics.NewCollector("copy", "copy", "", 4)
	eng := relay.NewCopyEngine(col)
	defer eng.Close()

	srv, err := New(Options{
		InterceptMode: tproxy.InterceptDirect,
		Upstream:      config.UpstreamSOCKS5{Host: "127.0.0.1", Port: 1080},
		MaxSessions:   4,
		Guard:         policy.NewGuard(policy.GuardConfig{AllowLoopbackForTest: true}),
		Engine:        eng,
		Collector:     col,
		OutboundMark:  0x2081,
		// Deliberately leave UpstreamDNS empty: system DNS lookups must still inherit SO_MARK/SO_BINDTODEVICE.
	})
	if err != nil {
		t.Fatalf("New: %v", err)
	}
	if srv.dialer.Resolver == nil || !srv.dialer.Resolver.PreferGo || srv.dialer.Resolver.Dial == nil {
		t.Fatalf("expected custom PreferGo resolver when OutboundMark is set even with empty UpstreamDNS")
	}

	// Verify ResolveUpstreamEndpointsWithOutbound resolves literal and loopback hostnames and rejects bad DNS addresses.
	eps, err := ResolveUpstreamEndpointsWithOutbound(context.Background(), config.UpstreamSOCKS5{Host: "127.0.0.1", Port: 1080}, "", 0, "")
	if err != nil || len(eps) != 1 || eps[0].String() != "127.0.0.1:1080" {
		t.Fatalf("ResolveUpstreamEndpointsWithOutbound literal failed: eps=%v err=%v", eps, err)
	}
	if _, err := ResolveUpstreamEndpointsWithOutbound(context.Background(), config.UpstreamSOCKS5{Host: "example.com", Port: 1080}, "bad-dns-no-port", 0x2081, ""); err == nil {
		t.Fatal("expected error for malformed UpstreamDNS")
	}
}

func TestOutboundSocketControlSkipsBindToDeviceOnLoopback(t *testing.T) {
	for _, loopAddr := range []string{"127.0.0.11:53", "127.0.0.53:53", "127.0.0.1:1080", "[::1]:53", "127.0.0.1"} {
		if !isLoopbackDialAddress(loopAddr) {
			t.Fatalf("expected %q to be detected as loopback", loopAddr)
		}
	}
	for _, extAddr := range []string{"1.1.1.1:53", "192.168.188.2:53", "[2606:4700:4700::1111]:53", "example.com:53"} {
		if isLoopbackDialAddress(extAddr) {
			t.Fatalf("expected %q NOT to be detected as loopback", extAddr)
		}
	}

	// Dialing a loopback listener with an invalid OutboundInterface must still succeed because
	// SO_BINDTODEVICE is skipped for loopback targets (preventing ENETUNREACH on 127.0.0.11:53).
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		if c, aerr := ln.Accept(); aerr == nil {
			_ = c.Close()
		}
	}()

	d := net.Dialer{
		Timeout: 2 * time.Second,
		Control: outboundSocketControl(0, "nonexistent-cac-nic99"),
	}
	conn, err := d.Dial("tcp4", ln.Addr().String())
	if err != nil {
		t.Fatalf("expected loopback dial to skip SO_BINDTODEVICE on nonexistent NIC, got: %v", err)
	}
	_ = conn.Close()
}
